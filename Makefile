# mqemu：基于 QEMU/KVM + libvirt 的嵌套虚拟化与热迁移调试环境
# 直接执行 `make` 或 `make help` 可查看全部目标及说明。
# 全部目标的实现均位于本 Makefile，libvirt 域 XML 模板位于 template/。
#
# 三层模型与节点词表：
#   Host 层（L0）：host（宿主机）
#   L1 层（Host 启动的 VM）：l1（单节点嵌套）、l1-src / l1-dst（热迁移源/目的端）、l1-mig（迁移 L1 组）
#   L2 层（L1 内嵌套启动的 VM）：l2（运行在 l1 内）、l2-mig（在 l1-src 启动并迁移至 l1-dst）
#
# 双分隔符约定：
#   目标、libvirt 域名、hostname、文件名、网卡名中：
#     `_` 仅用于分隔语法槽位，`-` 仅用于连接复合节点名内部（l1-src / l1-dst / l1-mig / l2-mig）
#   Make 变量名保持全大写下划线惯例（L1_SRC_* / L1_DST_* / L1_MIG / L2_MIG）
#
# 变量命名约定：
#   跨层分配/监听/启动资源：<所在或执行层>_<资源类型>_FOR_<服务对象>[_<用途>]
#     示例：HOST_TAP_FOR_L1（Host 为 l1 创建的 tap）、
#           L1_TAP_FOR_L2 / L1_BRIDGE_FOR_L2（l1 内为 l2 创建的 tap / 网桥）、
#           L1_PORT_FOR_L2_MIG_QEMU_GDB（l1-src/l1-dst 上监听、用于调试 l2-mig QEMU 的端口）
#   节点自身固有属性：<节点>_<属性>（如 L1_MAC、L1_SRC_IP、L2_MIG_ROOTFS_NAME）
#   项目级共享路径与构建常量：无层前缀（在 Host 编译，并通过 9p 挂载至 L1 同路径共享）
#
# 目标命名约定：<动作>_<对象>[_<子对象>]（help 为通用默认入口）
#   执行层：Host 层默认省略执行层前缀 / l1（L1 内部执行）保留 l1_ 前缀
#   跨层对象需标注所在层与服务对象（如 gdb_host_qemu_for_l1）
#   示例：init_l1、l1_run_l2、ssh_l2、gdb_l1_kernel、gdb_host_qemu_for_l1、
#         build_l1-src_rootfs、console_l2-mig_on_l1-src
#
# 窗口标题约定：<动作> <对象>，明确标注所在层与服务对象
#   示例：ssh to l1-src vm、open l2-mig serial console (on l1-src)、
#         attach gdb to l1-src qemu (for l2-mig)

# =============================================================================
# 基础路径与共享构建产物（Host 编译，经 9p 在同路径共享给 L1）
# =============================================================================
ROOT_DIR     := $(CURDIR)
RUNTIME_DIR  := $(ROOT_DIR)/runtime
TEMPLATE_DIR := $(ROOT_DIR)/template
LOG_DIR      := $(ROOT_DIR)/log
BUILD_JOBS   := $(shell nproc)
HOST_USER    := $(shell whoami)

KERNEL_BZIMAGE              := $(ROOT_DIR)/kernel/arch/x86_64/boot/bzImage
KERNEL_VMLINUX              := $(ROOT_DIR)/kernel/vmlinux
QEMU_BIN                    := $(ROOT_DIR)/qemu/build/qemu-system-x86_64
VIRSH_BIN                   := $(ROOT_DIR)/libvirt/build/tools/virsh
LIBVIRTD_BIN                := $(ROOT_DIR)/libvirt/build/src/libvirtd
LIBVIRTD_CONFIG             := $(ROOT_DIR)/libvirt/build/src/libvirtd.conf
QEMU_GDB_SCRIPT             := $(ROOT_DIR)/qemu/scripts/qemu-gdb.py
KERNEL_GDB_SCRIPT           := $(ROOT_DIR)/kernel/scripts/gdb/vmlinux-gdb.py
# 在 L1（l1-src/l1-dst）中由 libvirtd 调用以启动 l2-mig 的 QEMU 包装脚本；
# 保留文件名 qemu-system-x86_64，避免影响 libvirt 对 <emulator> 名称与架构的探测
L1_QEMU_WRAPPER_FOR_L2_MIG  := $(RUNTIME_DIR)/qemu-system-x86_64
SHARE_MOUNT_TAG             := share9p
SSH_CONNECTION_ATTEMPTS     := 5

# =============================================================================
# 构建参数
# =============================================================================
BUSYBOX_SRC            := busybox-1.37.0
DROPBEAR_SRC           := dropbear-2024.85
DEBOOTSTRAP_MIRROR_URL := https://mirrors.ustc.edu.cn/debian/

# =============================================================================
# Host 网络与 NAT（Linux 网卡名上限为 15 字符 IFNAMSIZ-1）
# =============================================================================
HOST_NFT_TABLE             := mqemu
HOST_NET_PREFIX_FOR_L1_L2  := 172.192.168
HOST_NET_MASK_FOR_L1_L2    := 24
HOST_NET_PREFIX_FOR_L1_MIG := 172.192.169
HOST_NET_MASK_FOR_L1_MIG   := 24

# =============================================================================
# 节点配置与跨层网络资源
# =============================================================================
# 单节点嵌套：L1（由 Host 创建 tap）
L1_ROOTFS_NAME  := rootfs_l1
HOST_TAP_FOR_L1 := tap_l1
L1_MAC          := aa:bb:cc:cc:bb:aa
L1_IP           := $(HOST_NET_PREFIX_FOR_L1_L2).128

# 单节点嵌套：L2（运行在 L1 内部，由 L1 创建 tap 与网桥，共享 Host 的 L1/L2 子网）
L2_ROOTFS_NAME   := rootfs_l2
L1_TAP_FOR_L2    := tap_l2
L1_BRIDGE_FOR_L2 := br_l2
L2_MAC           := cc:bb:aa:aa:bb:cc
L2_IP            := $(HOST_NET_PREFIX_FOR_L1_L2).129

# 热迁移：源端 L1（l1-src，由 Host 创建 tap 并接入迁移网桥）
L1_SRC_ROOTFS_NAME  := rootfs_l1-src
HOST_TAP_FOR_L1_SRC := tap_l1-src
L1_SRC_MAC          := aa:aa:cc:cc:aa:aa
L1_SRC_IP           := $(HOST_NET_PREFIX_FOR_L1_MIG).130

# 热迁移：目的端 L1（l1-dst，由 Host 创建 tap 并接入迁移网桥）
L1_DST_ROOTFS_NAME  := rootfs_l1-dst
HOST_TAP_FOR_L1_DST := tap_l1-dst
L1_DST_MAC          := cc:aa:aa:aa:aa:cc
L1_DST_IP           := $(HOST_NET_PREFIX_FOR_L1_MIG).131

# 热迁移：Host 侧迁移网桥（连接 l1-src / l1-dst，承载 l2-mig 热迁移流量）
HOST_BRIDGE_FOR_L1_MIG := br_l1-mig
L2_MIG_ROOTFS_NAME     := rootfs_l2-mig

# =============================================================================
# 端口分配（集中定义，避免链式自增）
# 命名：<监听层>_PORT_FOR_<服务对象>_<用途>
#   HOST_PORT_FOR_*：Host 上监听（QEMU/libvirt 绑定），供 Host 侧连接对应 L1 节点的串口控制台 / 内核 gdbstub
#   L1_PORT_FOR_*：L1（l1-src/l1-dst）上监听（QEMU/gdbserver 绑定），供访问运行在 L1 上的 L2 节点的串口控制台 / QEMU gdb
# =============================================================================
HOST_PORT_FOR_L1_CONSOLE        := 1234
HOST_PORT_FOR_L1_KERNEL_GDB     := 1235
HOST_PORT_FOR_L1_SRC_CONSOLE    := 1236
HOST_PORT_FOR_L1_SRC_KERNEL_GDB := 1237
HOST_PORT_FOR_L1_DST_CONSOLE    := 1238
HOST_PORT_FOR_L1_DST_KERNEL_GDB := 1239
L1_PORT_FOR_L2_MIG_QEMU_GDB     := 1240
L1_PORT_FOR_L2_MIG_CONSOLE      := 1241

# =============================================================================
# QEMU 启动参数（<执行层>_QEMU_OPTS_FOR_<目标节点>）
# =============================================================================
define HOST_QEMU_OPTS_FOR_L1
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
endef # HOST_QEMU_OPTS_FOR_L1

define L1_QEMU_OPTS_FOR_L2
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
endef # L1_QEMU_OPTS_FOR_L2

# =============================================================================
# 公共命令片段与调试进程清理标记
# =============================================================================
GDB_COMMON_OPTS     := -iex "set confirm on" -iex "set pagination off"
SSH_COMMON_OPTS     := -o "StrictHostKeyChecking=no" -o "ConnectionAttempts=$(SSH_CONNECTION_ATTEMPTS)"
SSH_TTY_COMMON_OPTS := -o "StrictHostKeyChecking no" -o "ConnectionAttempts=$(SSH_CONNECTION_ATTEMPTS)" -t

HOST_PGREP_TAG_ENV    := mqemu_pgrep_host_env=1
HOST_PGREP_TAG_L1     := mqemu_pgrep_host_l1=1
HOST_PGREP_TAG_L1_MIG := mqemu_pgrep_host_l1_mig=1

# =============================================================================
# 可复用宏
# =============================================================================
# 构建基于 debootstrap 的 Debian rootfs（rootfs_l1-src / rootfs_l1-dst 共用）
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
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-34s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# 打印指定变量值，供外部脚本查询（如 virsh.sh）
print_var:
	@echo $($(VAR))

# =============================================================================
# Host 构建：内核 / libvirt / QEMU / 子模块
# =============================================================================
build_all: build_kernel build_libvirt build_qemu build_l1_rootfs build_l2_rootfs build_l1-src_rootfs build_l1-dst_rootfs build_l2-mig_rootfs ## [Host] 构建全部组件与 rootfs
	@printf '\033[0;32m[*]\033[0m%s\n' 'build the mqemu environment'

build_kernel: ## [Host] 编译 Linux 内核（含 KVM/TUN/BRIDGE 配置）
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

build_libvirt: ## [Host] 编译 libvirt（qemu driver + libvirtd）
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

build_qemu: ## [Host] 编译 QEMU（x86_64-softmmu，启用 debug/kvm/virtfs）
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

update_submodules: ## [Host] 初始化并更新 kernel/qemu/libvirt 子模块
	git submodule \
		update \
		--init \
		--progress \
		--jobs 4

# =============================================================================
# Host 构建：rootfs（L1 / L2）
# =============================================================================
prepare_busybox: ## [Host] 准备 busybox 源码与静态编译产物（l2 与 l2-mig 共用）
	if [ ! -d $(RUNTIME_DIR)/$(BUSYBOX_SRC) ]; then \
		wget --directory-prefix=$(RUNTIME_DIR) https://busybox.net/downloads/$(BUSYBOX_SRC).tar.bz2; \
		tar -C $(RUNTIME_DIR) -jxvf $(RUNTIME_DIR)/$(BUSYBOX_SRC).tar.bz2; \
		make -C $(RUNTIME_DIR)/$(BUSYBOX_SRC) defconfig; \
		sed -i 's|^# \(CONFIG_STATIC\).*$$|\1=y|' $(RUNTIME_DIR)/$(BUSYBOX_SRC)/.config; \
		sed -i 's|^\(CONFIG_TC\).*$$|#\1 is not set|' $(RUNTIME_DIR)/$(BUSYBOX_SRC)/.config; \
		yes "n" | make -C $(RUNTIME_DIR)/$(BUSYBOX_SRC) oldconfig; \
		make -C $(RUNTIME_DIR)/$(BUSYBOX_SRC) -j $(BUILD_JOBS); \
	fi

prepare_dropbear: ## [Host] 准备 dropbear 源码与静态编译产物（l2 与 l2-mig 共用）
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

build_l1_rootfs: ## [Host] 构建 l1 Debian rootfs（9p 共享、ssh、内置 l2 网桥/tap）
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
		# 设置 tap（供 L1 内启动 L2 使用） \
		printf '%s\n' \
			"iface $(L1_TAP_FOR_L2) inet manual" \
			"pre-up ip tuntap add name $(L1_TAP_FOR_L2) mode tap" \
			"up ip link set dev $(L1_TAP_FOR_L2) up" \
			"down ip link set dev $(L1_TAP_FOR_L2) down" \
			"post-down ip tuntap del $(L1_TAP_FOR_L2) mode tap" \
			| sudo tee $(RUNTIME_DIR)/$(L1_ROOTFS_NAME)/etc/network/interfaces.d/$(L1_TAP_FOR_L2).interface >/dev/null; \
		\
		# 设置 bridge（桥接 L1 网卡与 L2 tap） \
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

build_l2_rootfs: prepare_busybox prepare_dropbear ## [Host] 构建 l2 busybox rootfs（内置 dropbear/ssh）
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

build_l1-src_rootfs: ## [Host] 构建热迁移源端 L1（l1-src）Debian rootfs
	$(call build_debian_rootfs,$(L1_SRC_ROOTFS_NAME),l1-src,libvirtd_l1-src.conf)

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the rootfs for l1-src'

build_l1-dst_rootfs: ## [Host] 构建热迁移目的端 L1（l1-dst）Debian rootfs
	$(call build_debian_rootfs,$(L1_DST_ROOTFS_NAME),l1-dst,libvirtd_l1-dst.conf)

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the rootfs for l1-dst'

build_l2-mig_rootfs: prepare_busybox prepare_dropbear ## [Host] 构建热迁移测试用 L2（l2-mig）busybox rootfs
	if [ ! -d $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME) ]; then \
		mkdir -p $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/dev/pts \
			$(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/etc/init.d \
			$(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/home/root \
			$(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/proc \
			$(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/sys; \
		\
		touch $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/etc/passwd \
			$(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/etc/group; \
		\
		make -C $(RUNTIME_DIR)/$(BUSYBOX_SRC) CONFIG_PREFIX=$(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME) install; \
		make -C $(RUNTIME_DIR)/$(DROPBEAR_SRC) install DESTDIR=$(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME); \
		\
		# 设置 inittab 文件 \
		printf '%s\n' \
			"::sysinit:/etc/init.d/rcS" \
			"ttyS0::respawn:/bin/sh" \
			| sudo tee $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/etc/inittab >/dev/null; \
		\
		# 设置初始化脚本 \
		printf '%s\n' \
			"#!/bin/sh" \
			"mount -a" \
			"/sbin/mdev -s" \
			"/usr/sbin/addgroup -S -g 0 root" \
			"/usr/sbin/adduser -S -u 0 -G root -s /bin/sh -D root" \
			"/usr/bin/passwd -d root" \
			| sudo tee $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/etc/init.d/rcS >/dev/null; \
		sudo chmod +x $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/etc/init.d/rcS; \
		\
		# 设置挂载文件信息 \
		printf '%s\n' \
			"devpts /dev/pts devpts defaults 0 0" \
			"proc /proc proc defaults 0 0" \
			"sysfs /sys sysfs defaults 0 0" \
			| sudo tee $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME)/etc/fstab >/dev/null; \
	fi

	cd $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME) && \
	sudo find . | sudo cpio -o --format=newc -F $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME).cpio >/dev/null
	sudo chown $(HOST_USER):$(HOST_USER) $(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME).cpio

	@printf '\033[0;32m[*]\033[0m%s\n' 'build the rootfs for l2-mig'

# =============================================================================
# Host 环境：网桥 / tap / dnsmasq / nft / libvirtd
# =============================================================================
init_env: fini_env ## [Host] 初始化宿主机网络、NAT、dnsmasq 与 libvirtd
	# 开启 ip 转发
	sudo sysctl -w net.ipv4.ip_forward=1

	# 创建 bridge（供热迁移 L1 节点 l1-src / l1-dst 互通）
	sudo ip link add $(HOST_BRIDGE_FOR_L1_MIG) type bridge

	# 创建 tap（供 Host 启动各 L1 节点）
	sudo ip tuntap add name $(HOST_TAP_FOR_L1) mode tap user $(HOST_USER)
	sudo ip tuntap add name $(HOST_TAP_FOR_L1_SRC) mode tap user $(HOST_USER)
	sudo ip tuntap add name $(HOST_TAP_FOR_L1_DST) mode tap user $(HOST_USER)

	# 添加子网
	sudo ip addr add $(HOST_NET_PREFIX_FOR_L1_L2).1/$(HOST_NET_MASK_FOR_L1_L2) dev $(HOST_TAP_FOR_L1)
	sudo ip addr add $(HOST_NET_PREFIX_FOR_L1_MIG).1/$(HOST_NET_MASK_FOR_L1_MIG) dev $(HOST_BRIDGE_FOR_L1_MIG)

	# 启动 dhcp 服务
	sudo dnsmasq \
		--interface=$(HOST_TAP_FOR_L1),$(HOST_BRIDGE_FOR_L1_MIG) \
		--bind-interfaces \
		--dhcp-range=$(HOST_NET_PREFIX_FOR_L1_L2).2,$(HOST_NET_PREFIX_FOR_L1_L2).254 \
		--dhcp-range=$(HOST_NET_PREFIX_FOR_L1_MIG).2,$(HOST_NET_PREFIX_FOR_L1_MIG).254 \
		--dhcp-host=$(L1_MAC),$(L1_IP) \
		--dhcp-host=$(L2_MAC),$(L2_IP) \
		--dhcp-host=$(L1_SRC_MAC),$(L1_SRC_IP) \
		--dhcp-host=$(L1_DST_MAC),$(L1_DST_IP) \
		-x $(RUNTIME_DIR)/dnsmasq.pid

	# 启动 tap
	sudo ip link set dev $(HOST_TAP_FOR_L1) up
	sudo ip link set dev $(HOST_TAP_FOR_L1_SRC) up
	sudo ip link set dev $(HOST_TAP_FOR_L1_DST) up

	# 启动 bridge
	sudo ip link set dev $(HOST_BRIDGE_FOR_L1_MIG) up

	# 添加 tap 到 bridge
	sudo ip link set dev $(HOST_TAP_FOR_L1_SRC) master $(HOST_BRIDGE_FOR_L1_MIG)
	sudo ip link set dev $(HOST_TAP_FOR_L1_DST) master $(HOST_BRIDGE_FOR_L1_MIG)

	# 设置 nft 表与 NAT/FORWARD 规则（网卡名加双引号，避免含 `-` 时解析异常）
	sudo nft add table $(HOST_NFT_TABLE); \
	default_dev=$$(ip route show default | grep -oP 'dev \K[^\s]+' || true); \
	sudo nft add chain $(HOST_NFT_TABLE) postrouting { type nat hook postrouting priority 100 \; }; \
	sudo nft add rule $(HOST_NFT_TABLE) postrouting ip saddr $(HOST_NET_PREFIX_FOR_L1_L2).0/$(HOST_NET_MASK_FOR_L1_L2) oifname "$$default_dev" masquerade; \
	sudo nft add rule $(HOST_NFT_TABLE) postrouting ip saddr $(HOST_NET_PREFIX_FOR_L1_MIG).0/$(HOST_NET_MASK_FOR_L1_MIG) oifname "$$default_dev" masquerade; \
	sudo nft add chain $(HOST_NFT_TABLE) forward { type filter hook forward priority 100\; policy drop \; }; \
	sudo nft insert rule $(HOST_NFT_TABLE) forward iifname "$(HOST_TAP_FOR_L1)" oifname "$$default_dev" accept; \
	sudo nft insert rule $(HOST_NFT_TABLE) forward iifname "$$default_dev" oifname "$(HOST_TAP_FOR_L1)" accept; \
	sudo nft insert rule $(HOST_NFT_TABLE) forward iifname "$(HOST_BRIDGE_FOR_L1_MIG)" oifname "$$default_dev" accept; \
	sudo nft insert rule $(HOST_NFT_TABLE) forward iifname "$$default_dev" oifname "$(HOST_BRIDGE_FOR_L1_MIG)" accept

	# 启动 Host libvirtd
	cp $(LIBVIRTD_CONFIG) $(RUNTIME_DIR)/libvirtd_host.conf
	sed -i "s|^#\(log_filters\).*$$|\1=\"1:qemu 2:libvirt\"|" $(RUNTIME_DIR)/libvirtd_host.conf
	mkdir -p $(LOG_DIR)
	sed -i "s|^#\(log_outputs\).*$$|\1=\"1:file:$(LOG_DIR)/libvirtd_host.log\"|" $(RUNTIME_DIR)/libvirtd_host.conf
	$(LIBVIRTD_BIN) -d -f $(RUNTIME_DIR)/libvirtd_host.conf

	@printf '\033[0;32m[*]\033[0m%s\n' 'init the host environment'

fini_env: fini_l1 fini_mig ## [Host] 清理宿主机网络、NAT、dnsmasq、libvirtd 与 Host 场景调试 gdb（含销毁 l1 / l1-mig 场景）
	# 结束 Host libvirtd
	for pidfile in "$${XDG_RUNTIME_DIR:-}/libvirt/virtqemud.pid" "$${XDG_RUNTIME_DIR:-}/libvirt/libvirtd.pid"; do \
		if [ -f "$$pidfile" ]; then \
			kill -s TERM "$$(cat "$$pidfile")" 2>/dev/null || true; \
		fi; \
	done
	rm -rf $(LOG_DIR)/libvirtd_host.log

	pgrep -f "env $(HOST_PGREP_TAG_ENV)" | grep -v $$$$ | xargs kill -9 || true

	# 删除所有 nft 规则
	sudo nft delete table $(HOST_NFT_TABLE) || true

	# 从 bridge 删除 tap
	sudo ip link set dev $(HOST_TAP_FOR_L1_DST) nomaster || true
	sudo ip link set dev $(HOST_TAP_FOR_L1_SRC) nomaster || true

	# 关闭 bridge
	sudo ip link set dev $(HOST_BRIDGE_FOR_L1_MIG) down || true

	# 关闭 tap
	sudo ip link set dev $(HOST_TAP_FOR_L1_DST) down || true
	sudo ip link set dev $(HOST_TAP_FOR_L1_SRC) down || true
	sudo ip link set dev $(HOST_TAP_FOR_L1) down || true

	# 关闭 dhcp 服务
	if [ -f "$(RUNTIME_DIR)/dnsmasq.pid" ]; then \
		sudo kill -TERM "$$(cat $(RUNTIME_DIR)/dnsmasq.pid)" || true; \
	fi

	# 删除 tap
	sudo ip tuntap del $(HOST_TAP_FOR_L1_DST) mode tap || true
	sudo ip tuntap del $(HOST_TAP_FOR_L1_SRC) mode tap || true
	sudo ip tuntap del $(HOST_TAP_FOR_L1) mode tap || true

	# 删除 bridge
	sudo ip link del name $(HOST_BRIDGE_FOR_L1_MIG) type bridge || true

	# 关闭 ip 转发
	sudo sysctl -w net.ipv4.ip_forward=0 || true

	@printf '\033[0;32m[*]\033[0m%s\n' 'fini the host environment'

debug_host_libvirtd: ## [Host] 以 gdb 调试方式启动 Host libvirtd
	gnome-terminal \
		--title "debug host libvirtd with gdb (launch)" \
		-- \
		gdb \
			-iex "set confirm on" \
			-iex "env $(HOST_PGREP_TAG_ENV)" \
			-ex "set follow-fork-mode parent" \
			--args $(LIBVIRTD_BIN)

gdb_host_libvirtd: ## [Host] 在已运行的 Host libvirtd 上 attach gdb
	gnome-terminal \
		--title "attach gdb to host libvirtd" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env $(HOST_PGREP_TAG_ENV)" \
			-ex "set follow-fork-mode parent" \
			-p $$(cat $$XDG_RUNTIME_DIR/libvirt/libvirtd.pid)

# =============================================================================
# 单节点嵌套场景（l1 / l2）：运行、控制台与调试
# =============================================================================
init_l1: fini_l1 ## [Host] 定义并启动 l1 虚拟机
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

fini_l1: ## [Host] 销毁并取消定义 l1 虚拟机，并结束 l1 场景调试进程
	$(VIRSH_BIN) destroy l1 || true
	$(VIRSH_BIN) undefine l1 || true

	for pid in $$(pgrep -f "env $(HOST_PGREP_TAG_L1)" | grep -v $$$$); do \
		pkill -9 -P "$$pid" || true; \
		kill -9 "$$pid" || true; \
	done

l1_run_l2: ## [L1] 在 L1 内部前台启动 l2 虚拟机（直接使用 QEMU）
	$(QEMU_BIN) \
		$(L1_QEMU_OPTS_FOR_L2)

console_l1: ## [Host] 打开 l1 串口控制台
	gnome-terminal \
		--title "open l1 vm serial console" \
		-- \
		telnet localhost $(HOST_PORT_FOR_L1_CONSOLE)

ssh_l1: ## [Host] ssh 登录 l1
	gnome-terminal \
		--title "ssh to l1 vm" \
		-- \
		ssh \
			$(SSH_COMMON_OPTS) \
			root@$(L1_IP)

ssh_l2: ## [Host] ssh 登录 l2（经 l1 网桥直连）
	gnome-terminal \
		--title "ssh to l2 vm" \
		-- \
		ssh \
			$(SSH_COMMON_OPTS) \
			root@$(L2_IP)

debug_l1: ## [Host] 以 gdb 方式启动运行 l1 的 Host QEMU，并连接 l1 内核调试
	gnome-terminal \
		--title "debug host qemu with gdb (launch for l1)" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env $(HOST_PGREP_TAG_L1)" \
			-ex "handle SIGUSR1 noprint" \
			--init-eval-command="source $(QEMU_GDB_SCRIPT)" \
			--args \
				$(QEMU_BIN) \
				$(HOST_QEMU_OPTS_FOR_L1) \
				-monitor none \
				-serial telnet::$(HOST_PORT_FOR_L1_CONSOLE),server,nowait \
				-gdb tcp::$(HOST_PORT_FOR_L1_KERNEL_GDB) -S

	gnome-terminal \
		--title "debug l1 kernel with gdb (launch, hbreak start_kernel)" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env $(HOST_PGREP_TAG_L1)" \
			--init-eval-command="add-auto-load-safe-path $(KERNEL_GDB_SCRIPT)" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:$(HOST_PORT_FOR_L1_KERNEL_GDB)" \
			--eval-command="hbreak start_kernel" \
			--eval-command="continue" \
			$(KERNEL_VMLINUX)

gdb_l1_kernel: ## [Host] attach gdb 到已运行 l1 的内核（经 Host 侧 QEMU gdbstub）
	gnome-terminal \
		--title "attach gdb to l1 kernel" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env $(HOST_PGREP_TAG_L1)" \
			--init-eval-command="add-auto-load-safe-path $(KERNEL_GDB_SCRIPT)" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:$(HOST_PORT_FOR_L1_KERNEL_GDB)" \
			$(KERNEL_VMLINUX)

gdb_host_qemu_for_l1: ## [Host] attach gdb 到运行 l1 的 Host QEMU 进程
	gnome-terminal \
		--title "attach gdb to host qemu (for l1)" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env $(HOST_PGREP_TAG_L1)" \
			-ex "handle SIGUSR1 noprint" \
			--init-eval-command="source $(QEMU_GDB_SCRIPT)" \
			-p $$(cat $$XDG_RUNTIME_DIR/libvirt/qemu/run/l1.pid)

# =============================================================================
# 热迁移场景（l1-src / l1-dst / l2-mig）
# =============================================================================
init_mig: fini_mig ## [Host] 定义并启动迁移用 L1 节点（l1-src 与 l1-dst）
	mkdir -p $(LOG_DIR)

	cp $(LIBVIRTD_CONFIG) $(RUNTIME_DIR)/libvirtd_l1-src.conf
	sed -i "s|^#\(log_filters\).*$$|\1=\"1:qemu 2:libvirt\"|" $(RUNTIME_DIR)/libvirtd_l1-src.conf
	sed -i "s|^#\(log_outputs\).*$$|\1=\"1:file:$(LOG_DIR)/libvirtd_l1-src.log\"|" $(RUNTIME_DIR)/libvirtd_l1-src.conf

	cp $(TEMPLATE_DIR)/l1-mig.example.xml $(RUNTIME_DIR)/l1-src.xml
	sed -i \
		-e 's|{NAME}|l1-src|' \
		-e "s|{KERNEL}|$(KERNEL_BZIMAGE)|" \
		-e "s|{INITRD}|$(RUNTIME_DIR)/$(L1_SRC_ROOTFS_NAME).cpio|" \
		-e "s|{QEMU}|$(QEMU_BIN)|" \
		-e "s|{TAP}|$(HOST_TAP_FOR_L1_SRC)|" \
		-e "s|{MACADDRESS}|$(L1_SRC_MAC)|" \
		-e "s|{SHARE_HOST}|$(ROOT_DIR)|" \
		-e "s|{SHARE_TAG}|$(SHARE_MOUNT_TAG)|" \
		-e "s|{CONSOLE_PORT}|$(HOST_PORT_FOR_L1_SRC_CONSOLE)|" \
		-e "s|{GDB_PORT}|$(HOST_PORT_FOR_L1_SRC_KERNEL_GDB)|" \
		$(RUNTIME_DIR)/l1-src.xml
	$(VIRSH_BIN) define $(RUNTIME_DIR)/l1-src.xml
	$(VIRSH_BIN) start l1-src

	cp $(LIBVIRTD_CONFIG) $(RUNTIME_DIR)/libvirtd_l1-dst.conf
	sed -i "s|^#\(log_filters\).*$$|\1=\"1:qemu 2:libvirt\"|" $(RUNTIME_DIR)/libvirtd_l1-dst.conf
	sed -i "s|^#\(log_outputs\).*$$|\1=\"1:file:$(LOG_DIR)/libvirtd_l1-dst.log\"|" $(RUNTIME_DIR)/libvirtd_l1-dst.conf

	cp $(TEMPLATE_DIR)/l1-mig.example.xml $(RUNTIME_DIR)/l1-dst.xml
	sed -i \
		-e 's|{NAME}|l1-dst|' \
		-e "s|{KERNEL}|$(KERNEL_BZIMAGE)|" \
		-e "s|{INITRD}|$(RUNTIME_DIR)/$(L1_DST_ROOTFS_NAME).cpio|" \
		-e "s|{QEMU}|$(QEMU_BIN)|" \
		-e "s|{TAP}|$(HOST_TAP_FOR_L1_DST)|" \
		-e "s|{MACADDRESS}|$(L1_DST_MAC)|" \
		-e "s|{SHARE_HOST}|$(ROOT_DIR)|" \
		-e "s|{SHARE_TAG}|$(SHARE_MOUNT_TAG)|" \
		-e "s|{CONSOLE_PORT}|$(HOST_PORT_FOR_L1_DST_CONSOLE)|" \
		-e "s|{GDB_PORT}|$(HOST_PORT_FOR_L1_DST_KERNEL_GDB)|" \
		$(RUNTIME_DIR)/l1-dst.xml
	$(VIRSH_BIN) define $(RUNTIME_DIR)/l1-dst.xml
	$(VIRSH_BIN) start l1-dst

fini_mig: ## [Host] 销毁并清理 l1-src / l1-dst 虚拟机、日志与调试 gdb
	$(VIRSH_BIN) destroy l1-src || true
	$(VIRSH_BIN) undefine l1-src || true
	rm -rf $(LOG_DIR)/libvirtd_l1-src.log

	$(VIRSH_BIN) destroy l1-dst || true
	$(VIRSH_BIN) undefine l1-dst || true
	rm -rf $(LOG_DIR)/libvirtd_l1-dst.log

	pgrep -f "env $(HOST_PGREP_TAG_L1_MIG)" | grep -v $$$$ | xargs kill -9 || true

run_mig: ## [Host] 启动 gdb 调试窗口并执行 l2-mig 热迁移（l1-src -> l1-dst）
	# 生成供 L1（l1-src/l1-dst）启动 l2-mig 的 QEMU gdbserver 包装脚本
	printf '%s\n' \
		'#!/bin/sh' \
		'guest=$$(echo "$$@" | sed -n "s|.* guest=\([^,]*\).*|\1|p")' \
		'if [ "$$guest" = "" ]; then' \
		'exec $(QEMU_BIN) "$$@"' \
		'else' \
		'exec gdbserver 0.0.0.0:$(L1_PORT_FOR_L2_MIG_QEMU_GDB) $(QEMU_BIN) "$$@"' \
		'fi' \
		> $(L1_QEMU_WRAPPER_FOR_L2_MIG)
	chmod +x $(L1_QEMU_WRAPPER_FOR_L2_MIG)

	# 生成 l2-mig 域 XML
	cp $(TEMPLATE_DIR)/l2-mig.example.xml $(RUNTIME_DIR)/l2-mig.xml
	sed -i \
		-e 's|{NAME}|l2-mig|' \
		-e "s|{KERNEL}|$(KERNEL_BZIMAGE)|" \
		-e "s|{INITRD}|$(RUNTIME_DIR)/$(L2_MIG_ROOTFS_NAME).cpio|" \
		-e "s|{QEMU}|$(L1_QEMU_WRAPPER_FOR_L2_MIG)|" \
		-e "s|{CONSOLE_PORT}|$(L1_PORT_FOR_L2_MIG_CONSOLE)|" \
		$(RUNTIME_DIR)/l2-mig.xml

	# 启动 l1-src 上 libvirtd 的 gdb
	gnome-terminal \
		--title "attach gdb to l1-src libvirtd" \
		-- \
		ssh \
			$(SSH_TTY_COMMON_OPTS) \
			$(HOST_USER)@$(L1_SRC_IP) \
			'gdb -iex "env $(HOST_PGREP_TAG_L1_MIG)" -iex "set confirm on" -iex "set pagination off" -ex "set follow-fork-mode parent" -p $$(cat /home/$(HOST_USER)/.cache/libvirt/libvirtd.pid)'

	# 启动 l1-src 上运行 l2-mig 的 QEMU gdb
	gnome-terminal \
		--title "attach gdb to l1-src qemu (for l2-mig)" \
		-- \
		ssh \
			$(SSH_TTY_COMMON_OPTS) \
			$(HOST_USER)@$(L1_SRC_IP) \
			'gdb -iex "set confirm on" -iex "set pagination off" -iex "env $(HOST_PGREP_TAG_L1_MIG)" -ex "handle SIGUSR1 noprint" -ex "set tcp connect-timeout unlimited" -ex "target remote localhost:$(L1_PORT_FOR_L2_MIG_QEMU_GDB)" --init-eval-command="source $(QEMU_GDB_SCRIPT)"'

	# 启动 l1-src 内核的 gdb
	gnome-terminal \
		--title "attach gdb to l1-src kernel" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env $(HOST_PGREP_TAG_L1_MIG)" \
			--init-eval-command="add-auto-load-safe-path $(KERNEL_GDB_SCRIPT)" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:$(HOST_PORT_FOR_L1_SRC_KERNEL_GDB)" \
			--eval-command="continue" \
			$(KERNEL_VMLINUX)

	# 启动 l1-dst 上 libvirtd 的 gdb
	gnome-terminal \
		--title "attach gdb to l1-dst libvirtd" \
		-- \
		ssh \
			$(SSH_TTY_COMMON_OPTS) \
			$(HOST_USER)@$(L1_DST_IP) \
			'gdb -iex "env $(HOST_PGREP_TAG_L1_MIG)" -iex "set confirm on" -iex "set pagination off" -ex "set follow-fork-mode parent" -p $$(cat /home/$(HOST_USER)/.cache/libvirt/libvirtd.pid)'

	# 启动 l1-dst 上运行 l2-mig 的 QEMU gdb
	gnome-terminal \
		--title "attach gdb to l1-dst qemu (for l2-mig)" \
		-- \
		ssh \
			$(SSH_TTY_COMMON_OPTS) \
			$(HOST_USER)@$(L1_DST_IP) \
			'gdb -iex "set confirm on" -iex "set pagination off" -iex "env $(HOST_PGREP_TAG_L1_MIG)" -ex "handle SIGUSR1 noprint" -ex "set tcp connect-timeout unlimited" -ex "target remote localhost:$(L1_PORT_FOR_L2_MIG_QEMU_GDB)" --init-eval-command="source $(QEMU_GDB_SCRIPT)"'

	# 启动 l1-dst 内核的 gdb
	gnome-terminal \
		--title "attach gdb to l1-dst kernel" \
		-- \
		gdb \
			$(GDB_COMMON_OPTS) \
			-iex "env $(HOST_PGREP_TAG_L1_MIG)" \
			--init-eval-command="add-auto-load-safe-path $(KERNEL_GDB_SCRIPT)" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:$(HOST_PORT_FOR_L1_DST_KERNEL_GDB)" \
			--eval-command="continue" \
			$(KERNEL_VMLINUX)

	# 在 l1-src 上定义并启动 l2-mig
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(L1_SRC_IP)/session?no_verify=1 destroy l2-mig || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(L1_SRC_IP)/session?no_verify=1 undefine l2-mig || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(L1_SRC_IP)/session?no_verify=1 define $(RUNTIME_DIR)/l2-mig.xml || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(L1_SRC_IP)/session?no_verify=1 start l2-mig || true

	# 热迁移 l2-mig（l1-src -> l1-dst）
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(L1_DST_IP)/session?no_verify=1 destroy l2-mig || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(L1_DST_IP)/session?no_verify=1 undefine l2-mig || true
	$(VIRSH_BIN) -c qemu+ssh://$(HOST_USER)@$(L1_SRC_IP)/session?no_verify=1 migrate --domain l2-mig --desturi qemu+ssh://$(HOST_USER)@$(L1_DST_IP)/session?no_verify=1 --live --migrateuri tcp://$(L1_DST_IP) --parallel || true

console_l1-src: ## [Host] 打开 l1-src 串口控制台
	gnome-terminal \
		--title "open l1-src vm serial console" \
		-- \
		telnet localhost $(HOST_PORT_FOR_L1_SRC_CONSOLE)

console_l1-dst: ## [Host] 打开 l1-dst 串口控制台
	gnome-terminal \
		--title "open l1-dst vm serial console" \
		-- \
		telnet localhost $(HOST_PORT_FOR_L1_DST_CONSOLE)

console_l2-mig_on_l1-src: ## [Host] 打开 l1-src 上 l2-mig 的串口控制台
	gnome-terminal \
		--title "open l2-mig serial console (on l1-src)" \
		-- \
		telnet $(L1_SRC_IP) $(L1_PORT_FOR_L2_MIG_CONSOLE)

console_l2-mig_on_l1-dst: ## [Host] 打开 l1-dst 上 l2-mig 的串口控制台
	gnome-terminal \
		--title "open l2-mig serial console (on l1-dst)" \
		-- \
		telnet $(L1_DST_IP) $(L1_PORT_FOR_L2_MIG_CONSOLE)

ssh_l1-src: ## [Host] ssh 登录 l1-src
	gnome-terminal \
		--title "ssh to l1-src vm" \
		-- \
		ssh \
			$(SSH_COMMON_OPTS) \
			root@$(L1_SRC_IP)

ssh_l1-dst: ## [Host] ssh 登录 l1-dst
	gnome-terminal \
		--title "ssh to l1-dst vm" \
		-- \
		ssh \
			$(SSH_COMMON_OPTS) \
			root@$(L1_DST_IP)

# =============================================================================
# .PHONY
# =============================================================================
.PHONY: help build_all build_kernel build_libvirt build_qemu \
	update_submodules prepare_busybox prepare_dropbear \
	build_l1_rootfs build_l2_rootfs build_l1-src_rootfs build_l1-dst_rootfs build_l2-mig_rootfs \
	init_env fini_env debug_host_libvirtd gdb_host_libvirtd \
	init_l1 fini_l1 l1_run_l2 console_l1 ssh_l1 ssh_l2 \
	debug_l1 gdb_l1_kernel gdb_host_qemu_for_l1 \
	init_mig fini_mig run_mig \
	console_l1-src console_l1-dst console_l2-mig_on_l1-src console_l2-mig_on_l1-dst \
	ssh_l1-src ssh_l1-dst print_var
