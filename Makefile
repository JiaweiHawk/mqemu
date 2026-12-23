# mqemu：基于 QEMU/KVM + libvirt 的嵌套虚拟化与热迁移调试环境
# 直接执行 `make` 或 `make help` 可查看全部目标及说明。
# 全部目标的实现均位于本 Makefile，libvirt 域 XML 模板位于 template/。
#
# 变量命名约定：<所在层>_<资源>[_FOR_<服务层>]
#   所在层：HOST（宿主机）/ L1 / L2 / SRC / DST / MIGRATE_GUEST
#   示例：HOST_TAP_FOR_L1（宿主机上为 L1 创建的 tap）、
#         L1_TAP_FOR_L2 / L1_BRIDGE_FOR_L2（L1 内部为 L2 创建的 tap / 网桥）
#
# 目标命名约定：<用途>_for_<服务层>（宿主机自身用途省略 _for_host）
#   服务层：l1 / l2 / src / dst / src_guest / dst_guest / migrate_guest；热迁移整体使用 migrate_ 前缀
#   示例：ssh_for_dst、build_rootfs_for_l1、init_for_l1、console_for_src、console_for_src_guest
#
# 窗口标题约定：<动作> <对象>，使用完整的操作描述
#   示例：ssh to src vm、open l1 vm serial console、attach gdb to dst kernel

# =============================================================================
# 基础路径（宿主机）
# =============================================================================
ROOT_DIR     := $(CURDIR)
RUNTIME_DIR  := $(ROOT_DIR)/runtime
TEMPLATE_DIR := $(ROOT_DIR)/template
LOG_DIR      := $(ROOT_DIR)/log
BUILD_JOBS   := $(shell nproc)
HOST_USER    := $(shell whoami)

# 宿主机上的工具与构建产物路径
KERNEL_BZIMAGE             := $(ROOT_DIR)/kernel/arch/x86_64/boot/bzImage
KERNEL_VMLINUX             := $(ROOT_DIR)/kernel/vmlinux
QEMU_BIN                   := $(ROOT_DIR)/qemu/build/qemu-system-x86_64
VIRSH_BIN                  := $(ROOT_DIR)/libvirt/build/tools/virsh
LIBVIRTD_BIN               := $(ROOT_DIR)/libvirt/build/src/libvirtd
LIBVIRTD_CONFIG            := $(ROOT_DIR)/libvirt/build/src/libvirtd.conf
QEMU_GDB_SCRIPT            := $(ROOT_DIR)/qemu/scripts/qemu-gdb.py
KERNEL_GDB_SCRIPT          := $(ROOT_DIR)/kernel/scripts/gdb/vmlinux-gdb.py
MIGRATE_GUEST_QEMU_WRAPPER := $(RUNTIME_DIR)/qemu-system-x86_64
SHARE_MOUNT_TAG            := share9p
SSH_CONNECTION_ATTEMPTS    := 5

# =============================================================================
# 构建参数
# =============================================================================
BUSYBOX_SRC            := busybox-1.37.0
DROPBEAR_SRC           := dropbear-2024.85
DEBOOTSTRAP_MIRROR_URL := https://mirrors.ustc.edu.cn/debian/

# =============================================================================
# 宿主机网络与 NAT
# =============================================================================
HOST_NFT_TABLE              := mqemu
HOST_NET_PREFIX_FOR_L1      := 172.192.168
HOST_NET_MASK_FOR_L1        := 24
HOST_NET_PREFIX_FOR_MIGRATE := 172.192.169
HOST_NET_MASK_FOR_MIGRATE   := 24

# =============================================================================
# 节点配置
# =============================================================================
# L1（宿主机侧）
L1_ROOTFS_NAME  := rootfs_for_l1
HOST_TAP_FOR_L1 := tap_for_l1
L1_MAC          := aa:bb:cc:cc:bb:aa
L1_IP           := $(HOST_NET_PREFIX_FOR_L1).128

# L2（运行在 L1 内部，由 L1 为其创建 tap 与网桥）
L2_ROOTFS_NAME   := rootfs_for_l2
L1_TAP_FOR_L2    := tap_for_l2
L1_BRIDGE_FOR_L2 := br_l1
L2_MAC           := cc:bb:aa:aa:bb:cc
L2_IP            := $(HOST_NET_PREFIX_FOR_L1).129

# 热迁移：源端 src（宿主机侧）
SRC_ROOTFS_NAME  := rootfs_for_src
HOST_TAP_FOR_SRC := tap_for_src
SRC_MAC          := aa:aa:cc:cc:aa:aa
SRC_IP           := $(HOST_NET_PREFIX_FOR_MIGRATE).130

# 热迁移：目的端 dst（宿主机侧）
DST_ROOTFS_NAME  := rootfs_for_dst
HOST_TAP_FOR_DST := tap_for_dst
DST_MAC          := cc:aa:aa:aa:aa:cc
DST_IP           := $(HOST_NET_PREFIX_FOR_MIGRATE).131

# 热迁移：宿主机迁移网桥与迁移测试 guest
HOST_BRIDGE_FOR_MIGRATE   := br_migrate
MIGRATE_GUEST_ROOTFS_NAME := rootfs_for_migrate_guest

# =============================================================================
# 端口分配（集中定义，避免链式自增）
# 命名：<所在层>_PORT_FOR_<服务层>_<用途>
#   HOST_PORT_FOR_*：宿主机上监听，供对应节点连接 / 调试
#   MIGRATE_GUEST_PORT_FOR_*：迁移 guest 域内监听
# =============================================================================
HOST_PORT_FOR_L1_CONSOLE            := 1234
HOST_PORT_FOR_L1_KERNEL_GDB         := 1235
HOST_PORT_FOR_SRC_CONSOLE           := 1236
HOST_PORT_FOR_SRC_KERNEL_GDB        := 1237
HOST_PORT_FOR_DST_CONSOLE           := 1238
HOST_PORT_FOR_DST_KERNEL_GDB        := 1239
MIGRATE_GUEST_PORT_FOR_QEMU_GDB     := 1240
MIGRATE_GUEST_PORT_FOR_CONSOLE      := 1241

# =============================================================================
# QEMU 启动参数
# =============================================================================
define L1_QEMU_OPTIONS
       -cpu host \
       -smp 4 \
       -m 4G \
       -kernel $(KERNEL_BZIMAGE) \
       -append "rdinit=/sbin/init panic=-1 console=ttyS0 nokaslr" \
       -initrd $(RUNTIME_DIR)/$(L1_ROOTFS_NAME).cpio \
       \
       -machine pc-q35-5.1 \
       -nodefaults \
       \
       -device pcie-root-port,port=8,chassis=1,id=pci.1,bus=pcie.0,multifunction=true,addr=0x1 \
       -fsdev local,id=share,path=$(ROOT_DIR),security_model=none \
       -device virtio-9p-pci,fsdev=share,mount_tag=$(SHARE_MOUNT_TAG),bus=pci.1,addr=0x0 \
       \
       -device pcie-root-port,port=9,chassis=2,id=pci.2,bus=pcie.0,addr=0x1.0x1 \
       -netdev tap,id=net,ifname=$(HOST_TAP_FOR_L1),script=no,downscript=no \
       -device virtio-net-pci,netdev=net,bus=pci.2,addr=0x0 \
       \
       -enable-kvm \
       -nographic -no-reboot
endef # L1_QEMU_OPTIONS

define L2_QEMU_OPTIONS
	-cpu host \
	-smp 2 \
	-m 2G \
	-kernel $(KERNEL_BZIMAGE) \
	-append "rdinit=/sbin/init panic=-1 console=ttyS0 nokaslr" \
	-initrd $(RUNTIME_DIR)/$(L2_ROOTFS_NAME).cpio \
	-netdev tap,id=net,ifname=$(L1_TAP_FOR_L2),script=no,downscript=no \
	-device virtio-net-pci,mac=$(L2_MAC),netdev=net \
	-enable-kvm \
	-nographic -no-reboot
endef # L2_QEMU_OPTIONS

# =============================================================================
# 公共命令片段
# =============================================================================
GDB_COMMON_OPTS     := -iex "set confirm on" -iex "set pagination off"
SSH_COMMON_OPTS     := -o "StrictHostKeyChecking=no" -o "ConnectionAttempts=$(SSH_CONNECTION_ATTEMPTS)"
SSH_TTY_COMMON_OPTS := -o "StrictHostKeyChecking no" -o "ConnectionAttempts=$(SSH_CONNECTION_ATTEMPTS)" -t

# =============================================================================
# 可复用宏
# =============================================================================
# 构建基于 debootstrap 的 Debian rootfs（rootfs_for_src / rootfs_for_dst 共用）
# 参数：1=rootfs 目录名，2=hostname，3=libvirtd 配置文件名
define build_debian_rootfs
	if [ ! -d $(RUNTIME_DIR)/$1 ]; then \
		sudo apt update && \
		sudo apt install -y \
			debootstrap; \
		\
		mkdir -p $(RUNTIME_DIR); \
		\
		sudo debootstrap \
			--components=main,contrib,non-free,non-free-firmware \
			--include=bash-completion,gdb,gdbserver,isc-dhcp-client,libfdt1,libglib2.0-dev,libpixman-1-0,libxml2,locales,make,netcat-openbsd,openssh-server \
			stable \
			$(RUNTIME_DIR)/$1 \
			$(DEBOOTSTRAP_MIRROR_URL); \
		\
		sudo sed -i 's|# \(en_US.UTF-8 UTF-8\)|\1|' $(RUNTIME_DIR)/$1/etc/locale.gen; \
		sudo chroot $(RUNTIME_DIR)/$1 /bin/bash -c "locale-gen"; \
		\
		printf '%s\n' \
			"auto enp0s3" \
			"iface enp0s3 inet manual" \
			"up ip link set dev enp0s3 up" \
			"post-up dhclient -i enp0s3" \
			"pre-down dhclient -r enp0s3" \
			"down ip link set dev enp0s3 down" \
			| sudo tee $(RUNTIME_DIR)/$1/etc/network/interfaces.d/enp0s3.interface >/dev/null; \
		\
		sudo sed -i "s|^#PermitEmptyPasswords no|PermitEmptyPasswords yes|" $(RUNTIME_DIR)/$1/etc/ssh/sshd_config; \
		sudo sed -i "s|^#PermitRootLogin prohibit-password|PermitRootLogin yes|" $(RUNTIME_DIR)/$1/etc/ssh/sshd_config; \
		\
		sudo chroot $(RUNTIME_DIR)/$1 /bin/bash -c "useradd -m -G kvm -s /bin/bash $(HOST_USER) && passwd -d $(HOST_USER)"; \
		sudo chroot $(RUNTIME_DIR)/$1 su $(HOST_USER) -c "mkdir -p $(ROOT_DIR)"; \
		echo "$(SHARE_MOUNT_TAG) $(ROOT_DIR) 9p trans=virtio 0 0" | sudo tee -a $(RUNTIME_DIR)/$1/etc/fstab; \
		\
		echo "$2" | sudo tee $(RUNTIME_DIR)/$1/etc/hostname; \
		\
		sudo chroot $(RUNTIME_DIR)/$1 /bin/bash -c "passwd -d root"; \
		\
		sudo sed -i "4i export PATH=$(ROOT_DIR)/libvirt/build/src:\$$PATH" $(RUNTIME_DIR)/$1/home/$(HOST_USER)/.bashrc; \
		printf '%s\n' \
			"[Unit]" \
			"Description=libvirtd daemon" \
			"[Service]" \
			"User=$(HOST_USER)" \
			"PAMName=login" \
			"ExecStart=$(LIBVIRTD_BIN) -f $(RUNTIME_DIR)/$3" \
			"[Install]" \
			"WantedBy=multi-user.target" \
			| sudo tee $(RUNTIME_DIR)/$1/etc/systemd/system/libvirtd.service >/dev/null; \
		sudo chroot $(RUNTIME_DIR)/$1 /bin/bash -c "systemctl enable libvirtd"; \
	fi

	cd $(RUNTIME_DIR)/$1 && \
	sudo find . | sudo cpio -o --format=newc -F $(RUNTIME_DIR)/$1.cpio >/dev/null
endef # build_debian_rootfs

# =============================================================================
# 帮助
# =============================================================================
.DEFAULT_GOAL := help

help: ## 显示全部目标及说明
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-30s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# =============================================================================
# 构建：内核 / libvirt / QEMU
# =============================================================================
build: build_kernel build_libvirt build_qemu build_rootfs_for_dst build_rootfs_for_l1 build_rootfs_for_l2 build_rootfs_for_migrate_guest build_rootfs_for_src ## 构建全部组件与 rootfs
	@printf '\033[0;32m[*]\033[0m%s\n' 'build the mqemu environment'

build_kernel: ## 编译 Linux 内核（含 KVM/TUN/BRIDGE 配置）
	if [ $(shell lsmod | grep "^kvm_" | wc -l) -eq 0 ]; then \
		echo "Error: No KVM modules are loaded" && exit 1; \
	fi

	if [ ! -f "$(KERNEL_VMLINUX)" ]; then \
		sudo sed -i -E 's|# (deb-src)|\1|g' /etc/apt/sources.list && \
		sudo apt update && \
		sudo apt build-dep -y linux && \
		sudo apt install -y bear; \
		\
		make \
			-C $(ROOT_DIR)/kernel \
			defconfig; \
		\
		$(ROOT_DIR)/kernel/scripts/config \
			--file $(ROOT_DIR)/kernel/.config \
			-e CONFIG_DEBUG_INFO_DWARF5 \
			-e CONFIG_GDB_SCRIPTS \
			-e CONFIG_X86_X2APIC \
			-e CONFIG_KVM \
			-e CONFIG_$(shell lsmod | grep "^kvm_" | awk '{print $$1}') \
			-e CONFIG_TUN \
			-e CONFIG_BRIDGE; \
		\
		yes "" | make \
			-C $(ROOT_DIR)/kernel \
			oldconfig; \
	fi

	bear \
		--append \
		--output $(ROOT_DIR)/compile_commands.json \
		-- make \
			-C $(ROOT_DIR)/kernel \
			-j $(BUILD_JOBS)

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the linux kernel'

build_libvirt: ## 编译 libvirt（qemu driver + libvirtd）
	if [ ! -d $(ROOT_DIR)/libvirt/build ]; then \
		sudo sed -i -E 's|# (deb-src)|\1|g' /etc/apt/sources.list && \
		sudo apt update && \
		sudo apt build-dep -y libvirt && \
		sudo apt install -y bear libjson-c-dev; \
		\
		meson setup $(ROOT_DIR)/libvirt/build $(ROOT_DIR)/libvirt; \
		meson configure $(ROOT_DIR)/libvirt/build --auto-features disabled -Ddriver_remote=enabled -Ddriver_libvirtd=enabled -Ddriver_qemu=enabled -Djson_c=enabled; \
		\
	fi

	bear \
		--append \
		--output $(ROOT_DIR)/compile_commands.json \
		-- ninja -C $(ROOT_DIR)/libvirt/build

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the libvirt'

build_qemu: ## 编译 QEMU（x86_64-softmmu，启用 debug/kvm/virtfs）
	if [ ! -d "$(ROOT_DIR)/qemu/build" ]; then \
		sudo sed -i -E 's|# (deb-src)|\1|g' /etc/apt/sources.list && \
		sudo apt update && \
		sudo apt build-dep -y qemu && \
		sudo apt install -y bear python3-pip; \
		\
		cd $(ROOT_DIR)/qemu && \
		./configure \
			--target-list=x86_64-softmmu \
			--without-default-features \
			--disable-docs \
			--enable-debug \
			--enable-kvm \
			--enable-attr \
			--enable-virtfs; \
	fi

	bear \
		--append \
		--output $(ROOT_DIR)/compile_commands.json \
		-- make \
			-C $(ROOT_DIR)/qemu \
			-j $(BUILD_JOBS)

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the qemu'

update_submodules: ## 初始化并更新 kernel/qemu/libvirt 子模块
	git submodule \
		update \
		--init \
		--progress \
		--jobs 4

# =============================================================================
# 构建：rootfs
# =============================================================================
prepare_busybox: ## 准备 busybox 源码与静态编译产物（L2 与迁移 guest 共用）
	if [ ! -d $(RUNTIME_DIR)/$(BUSYBOX_SRC) ]; then \
		wget --directory-prefix=$(RUNTIME_DIR) https://busybox.net/downloads/$(BUSYBOX_SRC).tar.bz2; \
		tar -C $(RUNTIME_DIR) -jxvf $(RUNTIME_DIR)/$(BUSYBOX_SRC).tar.bz2; \
		make -C $(RUNTIME_DIR)/$(BUSYBOX_SRC) defconfig; \
		sed -i 's|^# \(CONFIG_STATIC\).*$$|\1=y|' $(RUNTIME_DIR)/$(BUSYBOX_SRC)/.config; \
		sed -i 's|^\(CONFIG_TC\).*$$|#\1 is not set|' $(RUNTIME_DIR)/$(BUSYBOX_SRC)/.config; \
		yes "n" | make -C $(RUNTIME_DIR)/$(BUSYBOX_SRC) oldconfig; \
		make -C $(RUNTIME_DIR)/$(BUSYBOX_SRC) -j $(BUILD_JOBS); \
	fi

prepare_dropbear: ## 准备 dropbear 源码与静态编译产物（L2 与迁移 guest 共用）
	if [ ! -d $(RUNTIME_DIR)/$(DROPBEAR_SRC) ]; then \
		sudo apt update && \
			sudo apt install -y autoconf; \
		wget --directory-prefix=$(RUNTIME_DIR) https://dropbear.nl/mirror/releases/$(DROPBEAR_SRC).tar.bz2; \
		tar -C $(RUNTIME_DIR) -jxvf $(RUNTIME_DIR)/$(DROPBEAR_SRC).tar.bz2; \
		cd $(RUNTIME_DIR)/$(DROPBEAR_SRC) && \
			autoconf && \
			autoheader && \
			./configure \
				--disable-zlib --disable-harden \
				--enable-static && \
			make PROGRAMS="dropbear scp" && \
			make strip; \
	fi

build_rootfs_for_l1: ## 构建 L1 Debian rootfs（9p 共享、ssh、内置 L2 网桥/tap）
	if [ ! -d $(RUNTIME_DIR)/$(L1_ROOTFS_NAME) ]; then \
		sudo apt update && \
		sudo apt install -y \
			debootstrap; \
		\
		mkdir -p $(RUNTIME_DIR); \
		\
		sudo debootstrap \
			--components=main,contrib,non-free,non-free-firmware \
			--include=bash-completion,gdb,git,isc-dhcp-client,libfdt-dev,libglib2.0-dev,libpixman-1-dev,locales,make,openssh-server,pciutils,strace,wget \
			stable \
			$(RUNTIME_DIR)/$(L1_ROOTFS_NAME) \
			$(DEBOOTSTRAP_MIRROR_URL); \
		\
		# 设置 locales \
		sudo sed -i 's|# \(en_US.UTF-8 UTF-8\)|\1|' $(RUNTIME_DIR)/$(L1_ROOTFS_NAME)/etc/locale.gen; \
		sudo chroot $(RUNTIME_DIR)/$(L1_ROOTFS_NAME) /bin/bash -c "locale-gen"; \
		\
		# 设置网卡 \
		printf '%s\n' \
			"iface enp2s0 inet manual" \
			"up ip link set dev enp2s0 up" \
			"down ip link set dev enp2s0 down" \
			| sudo tee $(RUNTIME_DIR)/$(L1_ROOTFS_NAME)/etc/network/interfaces.d/enp2s0.interface >/dev/null; \
		\
		# 设置 tap \
		printf '%s\n' \
			"iface $(L1_TAP_FOR_L2) inet manual" \
			"pre-up ip tuntap add name $(L1_TAP_FOR_L2) mode tap" \
			"up ip link set dev $(L1_TAP_FOR_L2) up" \
			"down ip link set dev $(L1_TAP_FOR_L2) down" \
			"post-down ip tuntap del $(L1_TAP_FOR_L2) mode tap" \
			| sudo tee $(RUNTIME_DIR)/$(L1_ROOTFS_NAME)/etc/network/interfaces.d/$(L1_TAP_FOR_L2).interface >/dev/null; \
		\
		# 设置 bridge \
		printf '%s\n' \
			"auto $(L1_BRIDGE_FOR_L2)" \
			"iface $(L1_BRIDGE_FOR_L2) inet manual" \
			"pre-up ip link add name $(L1_BRIDGE_FOR_L2) type bridge" \
			"pre-up ip link set dev $(L1_BRIDGE_FOR_L2) address $(L1_MAC)" \
			"up ifup enp2s0" \
			"up ip link set dev enp2s0 master $(L1_BRIDGE_FOR_L2)" \
			"up ifup $(L1_TAP_FOR_L2)" \
			"up ip link set dev $(L1_TAP_FOR_L2) master $(L1_BRIDGE_FOR_L2)" \
			"up ip link set dev $(L1_BRIDGE_FOR_L2) up" \
			"post-up dhclient -i $(L1_BRIDGE_FOR_L2)" \
			"pre-down dhclient -r $(L1_BRIDGE_FOR_L2)" \
			"down ip link set dev $(L1_BRIDGE_FOR_L2) down" \
			"down ip link set dev $(L1_TAP_FOR_L2) nomaster" \
			"down ifdown $(L1_TAP_FOR_L2)" \
			"down ip link set dev enp2s0 nomaster" \
			"down ifdown enp2s0" \
			"post-down ip link del $(L1_BRIDGE_FOR_L2) type bridge" \
			| sudo tee $(RUNTIME_DIR)/$(L1_ROOTFS_NAME)/etc/network/interfaces.d/$(L1_BRIDGE_FOR_L2).interface >/dev/null; \
		\
		# 设置 ssh 服务器 \
		sudo sed -i "s|^#PermitEmptyPasswords no|PermitEmptyPasswords yes|" $(RUNTIME_DIR)/$(L1_ROOTFS_NAME)/etc/ssh/sshd_config; \
		sudo sed -i "s|^#PermitRootLogin prohibit-password|PermitRootLogin yes|" $(RUNTIME_DIR)/$(L1_ROOTFS_NAME)/etc/ssh/sshd_config; \
		\
		# 设置 mqemu 文件夹 \
		sudo chroot $(RUNTIME_DIR)/$(L1_ROOTFS_NAME) /bin/bash -c "mkdir -p $(ROOT_DIR)"; \
		echo "$(SHARE_MOUNT_TAG) $(ROOT_DIR) 9p trans=virtio 0 0" | sudo tee -a $(RUNTIME_DIR)/$(L1_ROOTFS_NAME)/etc/fstab; \
		sudo chroot $(RUNTIME_DIR)/$(L1_ROOTFS_NAME) /bin/bash -c "usermod -d $(ROOT_DIR) root"; \
		\
		# 设置主机名称 \
		echo "l1" | sudo tee $(RUNTIME_DIR)/$(L1_ROOTFS_NAME)/etc/hostname; \
		\
		# 设置密码 \
		sudo chroot $(RUNTIME_DIR)/$(L1_ROOTFS_NAME) /bin/bash -c "passwd -d root"; \
	fi

	cd $(RUNTIME_DIR)/$(L1_ROOTFS_NAME) && \
	sudo find . | sudo cpio -o --format=newc -F $(RUNTIME_DIR)/$(L1_ROOTFS_NAME).cpio >/dev/null

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the rootfs for l1'

build_rootfs_for_l2: prepare_busybox prepare_dropbear ## 构建 L2 busybox rootfs（内置 dropbear/ssh）
	if [ ! -d $(RUNTIME_DIR)/$(L2_ROOTFS_NAME) ]; then \
		mkdir -p $(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/dev/pts \
			$(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/etc/dropbear \
			$(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/etc/init.d \
			$(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/home/root \
			$(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/proc \
			$(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/sys \
			$(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/usr/share/udhcp; \
		\
		touch $(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/etc/passwd \
			$(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/etc/group; \
		\
		make -C $(RUNTIME_DIR)/$(BUSYBOX_SRC) CONFIG_PREFIX=$(RUNTIME_DIR)/$(L2_ROOTFS_NAME) install; \
		make -C $(RUNTIME_DIR)/$(DROPBEAR_SRC) install DESTDIR=$(RUNTIME_DIR)/$(L2_ROOTFS_NAME); \
		\
		# 设置 udhcpc \
		cp $(RUNTIME_DIR)/$(BUSYBOX_SRC)/examples/udhcp/simple.script $(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/usr/share/udhcp/default.script; \
		\
		# 设置 inittab 文件 \
		printf '%s\n' \
			"::sysinit:/etc/init.d/rcS" \
			"ttyS0::respawn:/bin/sh" \
			| sudo tee $(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/etc/inittab >/dev/null; \
		\
		# 设置初始化脚本 \
		printf '%s\n' \
			"#!/bin/sh" \
			"mount -a" \
			"/sbin/mdev -s" \
			"/sbin/ip link set dev eth0 address $(L2_MAC)" \
			"/sbin/syslogd -K" \
			"/sbin/udhcpc -i eth0 -s /usr/share/udhcp/default.script -S" \
			"/usr/sbin/addgroup -S -g 0 root" \
			"/usr/sbin/adduser -S -u 0 -G root -s /bin/sh -D root" \
			"/usr/bin/passwd -d root" \
			"/usr/local/sbin/dropbear -BRp 22" \
			| sudo tee $(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/etc/init.d/rcS >/dev/null; \
		sudo chmod +x $(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/etc/init.d/rcS; \
		\
		# 设置挂载文件信息 \
		printf '%s\n' \
			"devpts /dev/pts devpts defaults 0 0" \
			"proc /proc proc defaults 0 0" \
			"sysfs /sys sysfs defaults 0 0" \
			| sudo tee $(RUNTIME_DIR)/$(L2_ROOTFS_NAME)/etc/fstab >/dev/null; \
	fi

	cd $(RUNTIME_DIR)/$(L2_ROOTFS_NAME) && \
	sudo find . | sudo cpio -o --format=newc -F $(RUNTIME_DIR)/$(L2_ROOTFS_NAME).cpio >/dev/null

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the rootfs for l2'

build_rootfs_for_src: ## 构建热迁移源端 Debian rootfs
	$(call build_debian_rootfs,$(SRC_ROOTFS_NAME),src,libvirtd_src.conf)

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the rootfs for src'

build_rootfs_for_dst: ## 构建热迁移目的端 Debian rootfs
	$(call build_debian_rootfs,$(DST_ROOTFS_NAME),dst,libvirtd_dst.conf)

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the rootfs for dst'

build_rootfs_for_migrate_guest: prepare_busybox prepare_dropbear ## 构建热迁移测试用 busybox guest rootfs
	if [ ! -d $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME) ]; then \
		mkdir -p $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/dev/pts \
			$(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/etc/init.d \
			$(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/home/root \
			$(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/proc \
			$(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/sys; \
		\
		touch $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/etc/passwd \
			$(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/etc/group; \
		\
		make -C $(RUNTIME_DIR)/$(BUSYBOX_SRC) CONFIG_PREFIX=$(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME) install; \
		make -C $(RUNTIME_DIR)/$(DROPBEAR_SRC) install DESTDIR=$(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME); \
		\
		# 设置 inittab 文件 \
		printf '%s\n' \
			"::sysinit:/etc/init.d/rcS" \
			"ttyS0::respawn:/bin/sh" \
			| sudo tee $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/etc/inittab >/dev/null; \
		\
		# 设置初始化脚本 \
		printf '%s\n' \
			"#!/bin/sh" \
			"mount -a" \
			"/sbin/mdev -s" \
			"/usr/sbin/addgroup -S -g 0 root" \
			"/usr/sbin/adduser -S -u 0 -G root -s /bin/sh -D root" \
			"/usr/bin/passwd -d root" \
			| sudo tee $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/etc/init.d/rcS >/dev/null; \
		sudo chmod +x $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/etc/init.d/rcS; \
		\
		# 设置挂载文件信息 \
		printf '%s\n' \
			"devpts /dev/pts devpts defaults 0 0" \
			"proc /proc proc defaults 0 0" \
			"sysfs /sys sysfs defaults 0 0" \
			| sudo tee $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME)/etc/fstab >/dev/null; \
	fi

	cd $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME) && \
	sudo find . | sudo cpio -o --format=newc -F $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME).cpio >/dev/null
	sudo chown $(HOST_USER):$(HOST_USER) $(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME).cpio

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the rootfs for migrate guest'

# =============================================================================
# 宿主机环境：网桥 / tap / dnsmasq / nft / libvirtd
# =============================================================================
init_env: fini_env ## 初始化宿主机网络、NAT、dnsmasq 与 libvirtd
	# 开启 ip 转发
	sudo sysctl -w net.ipv4.ip_forward=1

	# 创建 bridge
	sudo ip link add $(HOST_BRIDGE_FOR_MIGRATE) type bridge

	# 创建 tap
	sudo ip tuntap add name $(HOST_TAP_FOR_L1) mode tap user $(HOST_USER)
	sudo ip tuntap add name $(HOST_TAP_FOR_SRC) mode tap user $(HOST_USER)
	sudo ip tuntap add name $(HOST_TAP_FOR_DST) mode tap user $(HOST_USER)

	# 添加子网
	sudo ip addr add $(HOST_NET_PREFIX_FOR_L1).1/$(HOST_NET_MASK_FOR_L1) dev $(HOST_TAP_FOR_L1)
	sudo ip addr add $(HOST_NET_PREFIX_FOR_MIGRATE).1/$(HOST_NET_MASK_FOR_MIGRATE) dev $(HOST_BRIDGE_FOR_MIGRATE)

	# 启动 dhcp 服务
	sudo dnsmasq \
		--interface=$(HOST_TAP_FOR_L1),$(HOST_BRIDGE_FOR_MIGRATE) \
		--bind-interfaces \
		--dhcp-range=$(HOST_NET_PREFIX_FOR_L1).2,$(HOST_NET_PREFIX_FOR_L1).254 \
		--dhcp-range=$(HOST_NET_PREFIX_FOR_MIGRATE).2,$(HOST_NET_PREFIX_FOR_MIGRATE).254 \
		--dhcp-host=$(L1_MAC),$(L1_IP) \
		--dhcp-host=$(L2_MAC),$(L2_IP) \
		--dhcp-host=$(SRC_MAC),$(SRC_IP) \
		--dhcp-host=$(DST_MAC),$(DST_IP) \
		-x $(RUNTIME_DIR)/dnsmasq.pid

	# 启动 tap
	sudo ip link set dev $(HOST_TAP_FOR_L1) up
	sudo ip link set dev $(HOST_TAP_FOR_SRC) up
	sudo ip link set dev $(HOST_TAP_FOR_DST) up

	# 启动 bridge
	sudo ip link set dev $(HOST_BRIDGE_FOR_MIGRATE) up

	# 添加 tap 到 bridge
	sudo ip link set dev $(HOST_TAP_FOR_SRC) master $(HOST_BRIDGE_FOR_MIGRATE)
	sudo ip link set dev $(HOST_TAP_FOR_DST) master $(HOST_BRIDGE_FOR_MIGRATE)

	# 设置 nft 表与 NAT/FORWARD 规则
	sudo nft add table $(HOST_NFT_TABLE); \
	default_dev=$$(ip route show default | grep -oP 'dev \K[^\s]+' || true); \
	sudo nft add chain $(HOST_NFT_TABLE) postrouting { type nat hook postrouting priority 100 \; }; \
	sudo nft add rule $(HOST_NFT_TABLE) postrouting ip saddr $(HOST_NET_PREFIX_FOR_L1).0/$(HOST_NET_MASK_FOR_L1) oifname "$$default_dev" masquerade; \
	sudo nft add rule $(HOST_NFT_TABLE) postrouting ip saddr $(HOST_NET_PREFIX_FOR_MIGRATE).0/$(HOST_NET_MASK_FOR_MIGRATE) oifname "$$default_dev" masquerade; \
	sudo nft add chain $(HOST_NFT_TABLE) forward { type filter hook forward priority 100\; policy drop \; }; \
	sudo nft insert rule $(HOST_NFT_TABLE) forward iifname $(HOST_TAP_FOR_L1) oifname "$$default_dev" accept; \
	sudo nft insert rule $(HOST_NFT_TABLE) forward iifname "$$default_dev" oifname $(HOST_TAP_FOR_L1) accept; \
	sudo nft insert rule $(HOST_NFT_TABLE) forward iifname $(HOST_BRIDGE_FOR_MIGRATE) oifname "$$default_dev" accept; \
	sudo nft insert rule $(HOST_NFT_TABLE) forward iifname "$$default_dev" oifname $(HOST_BRIDGE_FOR_MIGRATE) accept

	# 启动 libvirtd
	cp $(LIBVIRTD_CONFIG) $(RUNTIME_DIR)/libvirtd.conf
	sed -i "s|^#\(log_filters\).*$$|\1=\"1:qemu 2:libvirt\"|" $(RUNTIME_DIR)/libvirtd.conf
	mkdir -p $(LOG_DIR)
	sed -i "s|^#\(log_outputs\).*$$|\1=\"1:file:$(LOG_DIR)/libvirtd.log\"|" $(RUNTIME_DIR)/libvirtd.conf
	$(LIBVIRTD_BIN) -d -f $(RUNTIME_DIR)/libvirtd.conf

	@printf '\033[0;32m[*]\033[0m%s\n' 'init the environment'

fini_env: fini_for_l1 migrate_fini ## 清理宿主机网络、NAT、dnsmasq 与 libvirtd
	# 结束 libvirtd
	for pidfile in "$${XDG_RUNTIME_DIR:-}/libvirt/virtqemud.pid" "$${XDG_RUNTIME_DIR:-}/libvirt/libvirtd.pid"; do \
		if [ -f "$$pidfile" ]; then \
			kill -s TERM "$$(cat "$$pidfile")" 2>/dev/null || true; \
		fi; \
	done
	rm -rf $(LOG_DIR)/libvirtd.log

	pgrep -f "env used_for_fini_env_pgrep=1" | grep -v $$$$ | xargs kill -9 || true

	# 删除所有 nft 规则
	sudo nft delete table $(HOST_NFT_TABLE) || true

	# 从 bridge 删除 tap
	sudo ip link set dev $(HOST_TAP_FOR_DST) nomaster || true
	sudo ip link set dev $(HOST_TAP_FOR_SRC) nomaster || true

	# 关闭 bridge
	sudo ip link set dev $(HOST_BRIDGE_FOR_MIGRATE) down || true

	# 关闭 tap
	sudo ip link set dev $(HOST_TAP_FOR_DST) down || true
	sudo ip link set dev $(HOST_TAP_FOR_SRC) down || true
	sudo ip link set dev $(HOST_TAP_FOR_L1) down || true

	# 关闭 dhcp 服务
	if [ -f "$(RUNTIME_DIR)/dnsmasq.pid" ]; then \
		sudo kill -TERM "$$(cat $(RUNTIME_DIR)/dnsmasq.pid)" || true; \
	fi

	# 删除 tap
	sudo ip tuntap del $(HOST_TAP_FOR_DST) mode tap || true
	sudo ip tuntap del $(HOST_TAP_FOR_SRC) mode tap || true
	sudo ip tuntap del $(HOST_TAP_FOR_L1) mode tap || true

	# 删除 bridge
	sudo ip link del name $(HOST_BRIDGE_FOR_MIGRATE) type bridge || true

	# 关闭 ip 转发
	sudo sysctl -w net.ipv4.ip_forward=0 || true

	@printf '\033[0;32m[*]\033[0m%s\n' 'fini the environment'

# =============================================================================
# L1 / L2：运行、控制台与调试
# =============================================================================
init_for_l1: fini_for_l1 ## 定义并启动 L1 虚拟机
	cp $(TEMPLATE_DIR)/l1.example.xml $(RUNTIME_DIR)/l1.xml
	sed -i \
		-e 's|{NAME}|l1|' \
		-e "s|{KERNEL}|$(KERNEL_BZIMAGE)|" \
		-e "s|{INITRD}|$(RUNTIME_DIR)/$(L1_ROOTFS_NAME).cpio|" \
		-e "s|{QEMU}|$(QEMU_BIN)|" \
		-e "s|{TAP}|$(HOST_TAP_FOR_L1)|" \
		-e "s|{SHARE_HOST}|$(ROOT_DIR)|" \
		-e "s|{SHARE_TAG}|$(SHARE_MOUNT_TAG)|" \
		-e "s|{CONSOLE_PORT}|$(HOST_PORT_FOR_L1_CONSOLE)|" \
		-e "s|{GDB_PORT}|$(HOST_PORT_FOR_L1_KERNEL_GDB)|" \
		$(RUNTIME_DIR)/l1.xml
	$(VIRSH_BIN) define $(RUNTIME_DIR)/l1.xml

	$(VIRSH_BIN) start l1

fini_for_l1: ## 销毁并取消定义 L1 虚拟机
	$(VIRSH_BIN) destroy l1 || true
	$(VIRSH_BIN) undefine l1 || true

	pgrep -f "env used_for_fini_l1_pgrep=1" | grep -v $$$$ | xargs kill -9 || true

run_for_l2: ## 在前台运行 L2 虚拟机（直接使用 QEMU）
	$(QEMU_BIN) \
		$(L2_QEMU_OPTIONS)

console_for_l1: ## 打开 L1 串口控制台
	gnome-terminal \
		--title "open l1 vm serial console" \
		-- \
		telnet localhost $(HOST_PORT_FOR_L1_CONSOLE)

ssh_for_l1: ## ssh 登录 L1
	gnome-terminal \
		--title "ssh to l1 vm" \
		-- \
		ssh \
			$(SSH_COMMON_OPTS) \
			root@$(L1_IP)

ssh_for_l2: ## ssh 登录 L2
	gnome-terminal \
		--title "ssh to l2 vm" \
		-- \
		ssh \
			$(SSH_COMMON_OPTS) \
			root@$(L2_IP)

debug_for_l1: ## 以 gdb 调试方式启动 L1 的 QEMU 与内核
	gnome-terminal \
		--title "debug l1 qemu with gdb (launch)" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-ex "handle SIGUSR1 noprint" \
			--init-eval-command="source $(QEMU_GDB_SCRIPT)" \
			--args \
				$(QEMU_BIN) \
				$(L1_QEMU_OPTIONS) \
				-monitor none \
				-serial telnet::$(HOST_PORT_FOR_L1_CONSOLE),server,nowait \
				-gdb tcp::$(HOST_PORT_FOR_L1_KERNEL_GDB) -S

	gnome-terminal \
		--title "debug l1 kernel with gdb (launch, hbreak start_kernel)" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			--init-eval-command="add-auto-load-safe-path $(KERNEL_GDB_SCRIPT)" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:$(HOST_PORT_FOR_L1_KERNEL_GDB)" \
			--eval-command="hbreak start_kernel" \
			--eval-command="continue" \
			$(KERNEL_VMLINUX)

gdb_kernel_for_l1: ## 在已运行的 L1 上 attach 内核 gdb
	gnome-terminal \
		--title "attach gdb to l1 kernel" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env used_for_fini_l1_pgrep=1" \
			--init-eval-command="add-auto-load-safe-path $(KERNEL_GDB_SCRIPT)" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:$(HOST_PORT_FOR_L1_KERNEL_GDB)" \
			$(KERNEL_VMLINUX)

gdb_qemu_for_l1: ## 在已运行的 L1 上 attach QEMU gdb
	gnome-terminal \
		--title "attach gdb to l1 qemu" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env used_for_fini_l1_pgrep=1" \
			-ex "handle SIGUSR1 noprint" \
			--init-eval-command="source $(QEMU_GDB_SCRIPT)" \
			-p $$(cat $$XDG_RUNTIME_DIR/libvirt/qemu/run/l1.pid)

debug_libvirt: ## 以 gdb 调试方式启动 libvirtd
	gnome-terminal \
		--title "debug libvirtd with gdb (launch)" \
		-- \
		gdb \
			-iex "set confirm on" \
			-ex "set follow-fork-mode parent" \
			--args $(LIBVIRTD_BIN)

gdb_libvirtd: ## 在已运行的 libvirtd 上 attach gdb
	gnome-terminal \
		--title "attach gdb to libvirtd" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env used_for_fini_env_pgrep=1" \
			-ex "set follow-fork-mode parent" \
			-p $$(cat $$XDG_RUNTIME_DIR/libvirt/libvirtd.pid)

# =============================================================================
# 热迁移：src / dst / guest
# =============================================================================
migrate_init: migrate_fini ## 启动迁移源端 src 与目的端 dst 虚拟机
	mkdir -p $(LOG_DIR)

	cp $(LIBVIRTD_CONFIG) $(RUNTIME_DIR)/libvirtd_src.conf
	sed -i "s|^#\(log_filters\).*$$|\1=\"1:qemu 2:libvirt\"|" $(RUNTIME_DIR)/libvirtd_src.conf
	sed -i "s|^#\(log_outputs\).*$$|\1=\"1:file:$(LOG_DIR)/libvirtd_src.log\"|" $(RUNTIME_DIR)/libvirtd_src.conf

	cp $(TEMPLATE_DIR)/migrate.example.xml $(RUNTIME_DIR)/src.xml
	sed -i \
		-e 's|{NAME}|src|' \
		-e "s|{KERNEL}|$(KERNEL_BZIMAGE)|" \
		-e "s|{INITRD}|$(RUNTIME_DIR)/$(SRC_ROOTFS_NAME).cpio|" \
		-e "s|{QEMU}|$(QEMU_BIN)|" \
		-e "s|{TAP}|$(HOST_TAP_FOR_SRC)|" \
		-e "s|{MACADDRESS}|$(SRC_MAC)|" \
		-e "s|{SHARE_HOST}|$(ROOT_DIR)|" \
		-e "s|{SHARE_TAG}|$(SHARE_MOUNT_TAG)|" \
		-e "s|{CONSOLE_PORT}|$(HOST_PORT_FOR_SRC_CONSOLE)|" \
		-e "s|{GDB_PORT}|$(HOST_PORT_FOR_SRC_KERNEL_GDB)|" \
		$(RUNTIME_DIR)/src.xml
	$(VIRSH_BIN) define $(RUNTIME_DIR)/src.xml
	$(VIRSH_BIN) start src

	cp $(LIBVIRTD_CONFIG) $(RUNTIME_DIR)/libvirtd_dst.conf
	sed -i "s|^#\(log_filters\).*$$|\1=\"1:qemu 2:libvirt\"|" $(RUNTIME_DIR)/libvirtd_dst.conf
	sed -i "s|^#\(log_outputs\).*$$|\1=\"1:file:$(LOG_DIR)/libvirtd_dst.log\"|" $(RUNTIME_DIR)/libvirtd_dst.conf

	cp $(TEMPLATE_DIR)/migrate.example.xml $(RUNTIME_DIR)/dst.xml
	sed -i \
		-e 's|{NAME}|dst|' \
		-e "s|{KERNEL}|$(KERNEL_BZIMAGE)|" \
		-e "s|{INITRD}|$(RUNTIME_DIR)/$(DST_ROOTFS_NAME).cpio|" \
		-e "s|{QEMU}|$(QEMU_BIN)|" \
		-e "s|{TAP}|$(HOST_TAP_FOR_DST)|" \
		-e "s|{MACADDRESS}|$(DST_MAC)|" \
		-e "s|{SHARE_HOST}|$(ROOT_DIR)|" \
		-e "s|{SHARE_TAG}|$(SHARE_MOUNT_TAG)|" \
		-e "s|{CONSOLE_PORT}|$(HOST_PORT_FOR_DST_CONSOLE)|" \
		-e "s|{GDB_PORT}|$(HOST_PORT_FOR_DST_KERNEL_GDB)|" \
		$(RUNTIME_DIR)/dst.xml
	$(VIRSH_BIN) define $(RUNTIME_DIR)/dst.xml
	$(VIRSH_BIN) start dst

migrate_fini: ## 销毁并清理 src / dst 虚拟机与日志
	$(VIRSH_BIN) destroy src || true
	$(VIRSH_BIN) undefine src || true
	rm -rf $(LOG_DIR)/libvirtd_src.log

	$(VIRSH_BIN) destroy dst || true
	$(VIRSH_BIN) undefine dst || true
	rm -rf $(LOG_DIR)/libvirtd_dst.log

	pgrep -f "env used_for_fini_migrate_pgrep=1" | grep -v $$$$ | xargs kill -9 || true

migrate_run: ## 启动 gdb 调试窗口并执行 guest 热迁移（src -> dst）
	# 设置 qemu 的 gdbserver 包装脚本
	printf '%s\n' \
		'#!/bin/sh' \
		'guest=$$(echo "$$@" | sed -n "s|.* guest=\([^,]*\).*|\1|p")' \
		'if [ "$$guest" = "" ]; then' \
		'exec $(QEMU_BIN) "$$@"' \
		'else' \
		'exec gdbserver 0.0.0.0:$(MIGRATE_GUEST_PORT_FOR_QEMU_GDB) $(QEMU_BIN) "$$@"' \
		'fi' \
		> $(MIGRATE_GUEST_QEMU_WRAPPER)
	chmod +x $(MIGRATE_GUEST_QEMU_WRAPPER)

	# 设置 guest 的 xml
	cp $(TEMPLATE_DIR)/migrate_guest.example.xml $(RUNTIME_DIR)/migrate_guest.xml
	sed -i \
		-e 's|{NAME}|migrate_guest|' \
		-e "s|{KERNEL}|$(KERNEL_BZIMAGE)|" \
		-e "s|{INITRD}|$(RUNTIME_DIR)/$(MIGRATE_GUEST_ROOTFS_NAME).cpio|" \
		-e "s|{QEMU}|$(MIGRATE_GUEST_QEMU_WRAPPER)|" \
		-e "s|{CONSOLE_PORT}|$(MIGRATE_GUEST_PORT_FOR_CONSOLE)|" \
		$(RUNTIME_DIR)/migrate_guest.xml

	# 启动 src 上 libvirtd 的 gdb
	gnome-terminal \
		--title "attach gdb to src libvirtd" \
		-- \
		ssh \
			$(SSH_TTY_COMMON_OPTS) \
			$(HOST_USER)@$(SRC_IP) \
			'gdb -iex "env used_for_fini_migrate_pgrep=1" -iex "set confirm on" -iex "set pagination off" -ex "set follow-fork-mode parent" -p $$(cat /home/$(HOST_USER)/.cache/libvirt/libvirtd.pid)'

	# 启动 src 上 qemu 的 gdb
	gnome-terminal \
		--title "attach gdb to src qemu" \
		-- \
		ssh \
			$(SSH_TTY_COMMON_OPTS) \
			$(HOST_USER)@$(SRC_IP) \
			'gdb -iex "set confirm on" -iex "set pagination off" -iex "env used_for_fini_migrate_pgrep=1" -ex "handle SIGUSR1 noprint" -ex "set tcp connect-timeout unlimited" -ex "target remote localhost:$(MIGRATE_GUEST_PORT_FOR_QEMU_GDB)" --init-eval-command="source $(QEMU_GDB_SCRIPT)"'

	# 启动 src 上 kernel 的 gdb
	gnome-terminal \
		--title "attach gdb to src kernel" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env used_for_fini_migrate_pgrep=1" \
			--init-eval-command="add-auto-load-safe-path $(KERNEL_GDB_SCRIPT)" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:$(HOST_PORT_FOR_SRC_KERNEL_GDB)" \
			--eval-command="continue" \
			$(KERNEL_VMLINUX)

	# 启动 dst 上 libvirtd 的 gdb
	gnome-terminal \
		--title "attach gdb to dst libvirtd" \
		-- \
		ssh \
			$(SSH_TTY_COMMON_OPTS) \
			$(HOST_USER)@$(DST_IP) \
			'gdb -iex "env used_for_fini_migrate_pgrep=1" -iex "set confirm on" -iex "set pagination off" -ex "set follow-fork-mode parent" -p $$(cat /home/$(HOST_USER)/.cache/libvirt/libvirtd.pid)'

	# 启动 dst 上 qemu 的 gdb
	gnome-terminal \
		--title "attach gdb to dst qemu" \
		-- \
		ssh \
			$(SSH_TTY_COMMON_OPTS) \
			$(HOST_USER)@$(DST_IP) \
			'gdb -iex "set confirm on" -iex "set pagination off" -iex "env used_for_fini_migrate_pgrep=1" -ex "handle SIGUSR1 noprint" -ex "set tcp connect-timeout unlimited" -ex "target remote localhost:$(MIGRATE_GUEST_PORT_FOR_QEMU_GDB)" --init-eval-command="source $(QEMU_GDB_SCRIPT)"'

	# 启动 dst 上 kernel 的 gdb
	gnome-terminal \
		--title "attach gdb to dst kernel" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env used_for_fini_migrate_pgrep=1" \
			--init-eval-command="add-auto-load-safe-path $(KERNEL_GDB_SCRIPT)" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:$(HOST_PORT_FOR_DST_KERNEL_GDB)" \
			--eval-command="continue" \
			$(KERNEL_VMLINUX)

	# 启动 src 的 guest
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(SRC_IP)/session?no_verify=1 destroy migrate_guest || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(SRC_IP)/session?no_verify=1 undefine migrate_guest || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(SRC_IP)/session?no_verify=1 define $(RUNTIME_DIR)/migrate_guest.xml || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(SRC_IP)/session?no_verify=1 start migrate_guest || true

	# 热迁移
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(DST_IP)/session?no_verify=1 destroy migrate_guest || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(DST_IP)/session?no_verify=1 undefine migrate_guest || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(SRC_IP)/session?no_verify=1 migrate --domain migrate_guest --desturi qemu+ssh://$(HOST_USER)@$(DST_IP)/session?no_verify=1 --live --migrateuri tcp://$(DST_IP) --parallel || true

console_for_src: ## 打开 src 串口控制台
	gnome-terminal \
		--title "open src vm serial console" \
		-- \
		telnet localhost $(HOST_PORT_FOR_SRC_CONSOLE)

console_for_dst: ## 打开 dst 串口控制台
	gnome-terminal \
		--title "open dst vm serial console" \
		-- \
		telnet localhost $(HOST_PORT_FOR_DST_CONSOLE)

console_for_src_guest: ## 打开 src 上迁移 guest 的串口控制台
	gnome-terminal \
		--title "open src migrate guest serial console" \
		-- \
		telnet $(SRC_IP) $(MIGRATE_GUEST_PORT_FOR_CONSOLE)

console_for_dst_guest: ## 打开 dst 上迁移 guest 的串口控制台
	gnome-terminal \
		--title "open dst migrate guest serial console" \
		-- \
		telnet $(DST_IP) $(MIGRATE_GUEST_PORT_FOR_CONSOLE)

ssh_for_src: ## ssh 登录 src
	gnome-terminal \
		--title "ssh to src vm" \
		-- \
		ssh \
			$(SSH_COMMON_OPTS) \
			root@$(SRC_IP)

ssh_for_dst: ## ssh 登录 dst
	gnome-terminal \
		--title "ssh to dst vm" \
		-- \
		ssh \
			$(SSH_COMMON_OPTS) \
			root@$(DST_IP)

# =============================================================================
# .PHONY
# =============================================================================
.PHONY: help build build_kernel build_libvirt build_qemu prepare_busybox prepare_dropbear \
	build_rootfs_for_l1 build_rootfs_for_l2 build_rootfs_for_src build_rootfs_for_dst build_rootfs_for_migrate_guest \
	update_submodules init_env fini_env \
	init_for_l1 fini_for_l1 debug_for_l1 gdb_kernel_for_l1 gdb_qemu_for_l1 gdb_libvirtd debug_libvirt \
	console_for_l1 ssh_for_l1 run_for_l2 ssh_for_l2 \
	migrate_init migrate_fini console_for_src console_for_dst console_for_src_guest console_for_dst_guest \
	ssh_for_src ssh_for_dst migrate_run
