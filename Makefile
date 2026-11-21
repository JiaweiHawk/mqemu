PWD						:= $(shell pwd)
RUNTIME 				:= $(PWD)/runtime
TOOL 					:= $(PWD)/tool
LOG 					:= $(PWD)/log
NPROC					:= $(shell nproc)
NFT_TABLE				:= mqemu
NET_PREFIX				:= 172.192.168
NET_MASK				:= 24
BUSYBOX 				:= busybox-1.37.0
DROPBEAR				:= dropbear-2024.85
SHARE_TAG 				:= share9p
USER 					:= $(shell whoami)
SSH_CONNECTION_ATTEMPTS := 5
DEBOOTSTRAP_MIRROR		:= https://mirrors.ustc.edu.cn/debian/
PORT_L0 				:= 1234

ROOTFS_FOR_L1 			:= rootfs_for_l1
TAP_FOR_L1				:= tap_for_l1
MAC_FOR_L1				:= aa:bb:cc:cc:bb:aa
IP_FOR_L1				:= ${NET_PREFIX}.128
CONSOLE_PORT_FOR_L1		:= ${PORT_L0}
PORT_L0 				:= $(shell echo $$(( ${PORT_L0}+1 )))
GDB_KERNEL_PORT_FOR_L1	:= ${PORT_L0}
PORT_L0 				:= $(shell echo $$(( ${PORT_L0}+1 )))
define QEMU_OPTIONS_FOR_L1
       -cpu host \
       -smp 4 \
       -m 4G \
       -kernel ${PWD}/kernel/arch/x86_64/boot/bzImage \
       -append "rdinit=/sbin/init panic=-1 console=ttyS0 nokaslr" \
       -initrd ${RUNTIME}/${ROOTFS_FOR_L1}.cpio \
       \
       -machine pc-q35-5.1 \
       -nodefaults \
       \
       -device pcie-root-port,port=8,chassis=1,id=pci.1,bus=pcie.0,multifunction=true,addr=0x1 \
       -fsdev local,id=share,path=${PWD},security_model=none \
       -device virtio-9p-pci,fsdev=share,mount_tag=${SHARE_TAG},bus=pci.1,addr=0x0 \
       \
       -device pcie-root-port,port=9,chassis=2,id=pci.2,bus=pcie.0,addr=0x1.0x1 \
       -netdev tap,id=net,ifname=${TAP_FOR_L1},script=no,downscript=no \
       -device virtio-net-pci,netdev=net,bus=pci.2,addr=0x0 \
       \
       -enable-kvm \
       -nographic -no-reboot
endef #define QEMU_OPTIONS_FOR_L1

ROOTFS_FOR_L2 			:= rootfs_for_l2
BRIDGE_L1				:= br_l1
TAP_FOR_L2				:= tap_for_l2
MAC_FOR_L2				:= cc:bb:aa:aa:bb:cc
IP_FOR_L2				:= ${NET_PREFIX}.129
define QEMU_OPTIONS_FOR_L2
	-cpu host \
	-smp 2 \
	-m 2G \
	-kernel ${PWD}/kernel/arch/x86_64/boot/bzImage \
	-append "rdinit=/sbin/init panic=-1 console=ttyS0 nokaslr" \
	-initrd ${RUNTIME}/${ROOTFS_FOR_L2}.cpio \
	-netdev tap,id=net,ifname=${TAP_FOR_L2},script=no,downscript=no \
	-device virtio-net-pci,mac=${MAC_FOR_L2},netdev=net \
	-enable-kvm \
	-nographic -no-reboot
endef #define QEMU_OPTIONS_FOR_L2

BRIDGE_MIGRATE 			:= br_migrate
NET_MIGRATE_PREFIX		:= 172.192.169
NET_MIGRATE_MASK		:= 24
PORT_MIGRATE 			:= 1234

ROOTFS_FOR_SRC			:= rootfs_for_src
TAP_FOR_SRC				:= tap_for_src
MAC_FOR_SRC				:= aa:aa:cc:cc:aa:aa
IP_FOR_SRC				:= ${NET_MIGRATE_PREFIX}.130
CONSOLE_PORT_FOR_SRC	:= ${PORT_L0}
PORT_L0 				:= $(shell echo $$(( ${PORT_L0}+1 )))
GDB_KERNEL_PORT_FOR_SRC	:= ${PORT_L0}
PORT_L0 				:= $(shell echo $$(( ${PORT_L0}+1 )))

ROOTFS_FOR_DST			:= rootfs_for_dst
TAP_FOR_DST				:= tap_for_dst
MAC_FOR_DST				:= cc:aa:aa:aa:aa:cc
IP_FOR_DST				:= ${NET_MIGRATE_PREFIX}.131
CONSOLE_PORT_FOR_DST	:= ${PORT_L0}
PORT_L0 				:= $(shell echo $$(( ${PORT_L0}+1 )))
GDB_KERNEL_PORT_FOR_DST	:= ${PORT_L0}
PORT_L0 				:= $(shell echo $$(( ${PORT_L0}+1 )))

QEMU_MIGRATE_GUEST_PATH := ${RUNTIME}/qemu-system-x86_64

ROOTFS_FOR_MIGRATE_GUEST:= rootfs_for_migrate_guest
GDB_QEMU_PORT_FOR_MIGRATE_GUEST   := ${PORT_MIGRATE}
PORT_MIGRATE 				:= $(shell echo $$(( ${PORT_MIGRATE}+1 )))
CONSOLE_PORT_FOR_MIGRATE_GUEST	  := ${PORT_MIGRATE}
PORT_MIGRATE 				:= $(shell echo $$(( ${PORT_MIGRATE}+1 )))

.PHONY: build kernel libvirt qemu rootfs_for_dst rootfs_for_l1 rootfs_for_l2 rootfs_for_migrate_guest rootfs_for_src submodules \
		debug_libvirt fini_env gdb_libvirtd init_env \
		console_l1 debug_l1 fini_l1 gdb_kernel_l1 gdb_qemu_l1 init_l1 ssh_l1 \
		run_l2 ssh_l2 \
		console_src console_dst fini_migrate init_migrate ssh_src ssh_dst \
		console_src_guest console_dst_guest migrate

init_env: fini_env
	#开启ip转发
	sudo sysctl -w net.ipv4.ip_forward=1

	#创建bridge
	sudo ip link add ${BRIDGE_MIGRATE} type bridge

	#创建tap
	sudo ip tuntap add name ${TAP_FOR_L1} mode tap user ${USER}
	sudo ip tuntap add name ${TAP_FOR_SRC} mode tap user ${USER}
	sudo ip tuntap add name ${TAP_FOR_DST} mode tap user ${USER}

	#添加子网
	sudo ip addr add ${NET_PREFIX}.1/${NET_MASK} dev ${TAP_FOR_L1}
	sudo ip addr add ${NET_MIGRATE_PREFIX}.1/${NET_MIGRATE_MASK} dev ${BRIDGE_MIGRATE}

	#启动dhcp服务
	sudo dnsmasq \
		--interface=${TAP_FOR_L1},${BRIDGE_MIGRATE} \
		--bind-interfaces \
		--dhcp-range=${NET_PREFIX}.2,${NET_PREFIX}.254 \
		--dhcp-range=${NET_MIGRATE_PREFIX}.2,${NET_MIGRATE_PREFIX}.254 \
		--dhcp-host=${MAC_FOR_L1},${IP_FOR_L1} \
		--dhcp-host=${MAC_FOR_L2},${IP_FOR_L2} \
		--dhcp-host=${MAC_FOR_SRC},${IP_FOR_SRC} \
		--dhcp-host=${MAC_FOR_DST},${IP_FOR_DST} \
		-x ${RUNTIME}/dnsmasq.pid

	#启动tap
	sudo ip link set dev ${TAP_FOR_L1} up
	sudo ip link set dev ${TAP_FOR_SRC} up
	sudo ip link set dev ${TAP_FOR_DST} up

	#启动bridge
	sudo ip link set dev ${BRIDGE_MIGRATE} up

	#添加tap到bridge
	sudo ip link set dev ${TAP_FOR_SRC} master ${BRIDGE_MIGRATE}
	sudo ip link set dev ${TAP_FOR_DST} master ${BRIDGE_MIGRATE}

	#设置nft表
	sudo nft add table ${NFT_TABLE}

	#添加NAT规则
	sudo nft add chain ${NFT_TABLE} postrouting { type nat hook postrouting priority 100 \; }
	sudo nft add rule ${NFT_TABLE} postrouting ip saddr ${NET_PREFIX}.0/${NET_MASK} oifname $$(ip route show default | grep -oP 'dev \K[^\s]+') masquerade
	sudo nft add rule ${NFT_TABLE} postrouting ip saddr ${NET_MIGRATE_PREFIX}.0/${NET_MIGRATE_MASK} oifname $$(ip route show default | grep -oP 'dev \K[^\s]+') masquerade

	#添加FORWARD规则
	sudo nft add chain ${NFT_TABLE} forward { type filter hook forward priority 100\; policy drop \; }
	sudo nft insert rule ${NFT_TABLE} forward iifname ${TAP_FOR_L1} oifname $$(ip route show default | grep -oP 'dev \K[^\s]+') accept
	sudo nft insert rule ${NFT_TABLE} forward iifname $$(ip route show default | grep -oP 'dev \K[^\s]+') oifname ${TAP_FOR_L1} accept
	sudo nft insert rule ${NFT_TABLE} forward iifname ${BRIDGE_MIGRATE} oifname $$(ip route show default | grep -oP 'dev \K[^\s]+') accept
	sudo nft insert rule ${NFT_TABLE} forward iifname $$(ip route show default | grep -oP 'dev \K[^\s]+') oifname ${BRIDGE_MIGRATE} accept

	#启动libvirtd
	cp ${PWD}/libvirt/build/src/libvirtd.conf ${RUNTIME}/libvirtd.conf
	sed -i "s|^#\(log_filters\).*$$|\1=\"1:qemu 2:libvirt\"|" ${RUNTIME}/libvirtd.conf
	mkdir -p ${LOG}
	sed -i "s|^#\(log_outputs\).*$$|\1=\"1:file:${LOG}/libvirtd.log\"|" ${RUNTIME}/libvirtd.conf
	${PWD}/libvirt/build/src/libvirtd -d -f ${RUNTIME}/libvirtd.conf

	@echo -e '\033[0;32m[*]\033[0minit the environment'

fini_env: fini_l1 fini_migrate
	#结束libvirtd
	kill -s TERM $$(cat $$XDG_RUNTIME_DIR/libvirt/virtqemud.pid) || exit 0
	kill -s TERM $$(cat $$XDG_RUNTIME_DIR/libvirt/libvirtd.pid) || exit 0
	rm -rf ${LOG}/libvirtd.log

	pgrep -f "env used_for_fini_env_pgrep=1" | grep -v $$$$ | xargs kill -9 || exit 0

	#删除所有nft规则
	sudo nft delete table ${NFT_TABLE} || exit 0

	#从bridge删除tap
	sudo ip link set dev ${TAP_FOR_DST} nomaster || exit 0
	sudo ip link set dev ${TAP_FOR_SRC} nomaster || exit 0

	#关闭bridge
	sudo ip link set dev ${BRIDGE_MIGRATE} down || exit 0

	#关闭tap
	sudo ip link set dev ${TAP_FOR_DST} down || exit 0
	sudo ip link set dev ${TAP_FOR_SRC} down || exit 0
	sudo ip link set dev ${TAP_FOR_L1} down || exit 0

	#关闭dhcp服务
	sudo kill -TERM $$(cat ${RUNTIME}/dnsmasq.pid) || exit 0

	#删除tap
	sudo ip tuntap del ${TAP_FOR_DST} mode tap || exit 0
	sudo ip tuntap del ${TAP_FOR_SRC} mode tap || exit 0
	sudo ip tuntap del ${TAP_FOR_L1} mode tap || exit 0

	#删除bridge
	sudo ip link del name ${BRIDGE_MIGRATE} type bridge || exit 0

	#关闭ip转发
	sudo sysctl -w net.ipv4.ip_forward=0 || exit 0

	@echo -e '\033[0;32m[*]\033[0mfini the environment'

debug_l1:
	gnome-terminal \
		--title "gdb for l1 qemu" \
		-- \
		gdb \
			-iex "set confirm on" \
			-iex "set pagination off" \
			-ex "handle SIGUSR1 noprint" \
			--init-eval-command="source ${PWD}/qemu/scripts/qemu-gdb.py" \
			--args \
				${PWD}/qemu/build/qemu-system-x86_64 \
				${QEMU_OPTIONS_FOR_L1} \
				-monitor none \
				-serial telnet::${CONSOLE_PORT_FOR_L1},server,nowait \
				-gdb tcp::${GDB_KERNEL_PORT_FOR_L1} -S

	gnome-terminal \
		--title "gdb for l1 kernel" \
		-- \
		gdb \
			-iex "set confirm on" \
			-iex "set pagination off" \
			--init-eval-command="add-auto-load-safe-path ${PWD}/kernel/scripts/gdb/vmlinux-gdb.py" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:${GDB_KERNEL_PORT_FOR_L1}" \
			--eval-command="hbreak start_kernel" \
			--eval-command="continue" \
			${PWD}/kernel/vmlinux

init_l1: fini_l1
	cp ${TOOL}/l1.example.xml ${RUNTIME}/l1.xml
	sed -i "s|{NAME}|l1|" ${RUNTIME}/l1.xml
	sed -i "s|{KERNEL}|${PWD}/kernel/arch/x86_64/boot/bzImage|" ${RUNTIME}/l1.xml
	sed -i "s|{INITRD}|${RUNTIME}/${ROOTFS_FOR_L1}.cpio|" ${RUNTIME}/l1.xml
	sed -i "s|{QEMU}|${PWD}/qemu/build/qemu-system-x86_64|" ${RUNTIME}/l1.xml
	sed -i "s|{TAP}|${TAP_FOR_L1}|" ${RUNTIME}/l1.xml
	sed -i "s|{SHARE_HOST}|${PWD}|" ${RUNTIME}/l1.xml
	sed -i "s|{SHARE_TAG}|${SHARE_TAG}|" ${RUNTIME}/l1.xml
	sed -i "s|{CONSOLE_PORT}|${CONSOLE_PORT_FOR_L1}|" ${RUNTIME}/l1.xml
	sed -i "s|{GDB_PORT}|${GDB_KERNEL_PORT_FOR_L1}|" ${RUNTIME}/l1.xml
	${PWD}/libvirt/build/tools/virsh define ${RUNTIME}/l1.xml

	${PWD}/libvirt/build/tools/virsh start l1

fini_l1:
	${PWD}/libvirt/build/tools/virsh destroy l1 || exit 0
	${PWD}/libvirt/build/tools/virsh undefine l1 || exit 0

	pgrep -f "env used_for_fini_l1_pgrep=1" | grep -v $$$$ | xargs kill -9 || exit 0

run_l2:
	${PWD}/qemu/build/qemu-system-x86_64 \
		${QEMU_OPTIONS_FOR_L2}

gdb_kernel_l1:
	gnome-terminal \
		--title "gdb for l1 kernel" \
		-- \
		gdb \
			-iex "set confirm on" \
			-iex "set pagination off" \
			-iex "env used_for_fini_l1_pgrep=1" \
			--init-eval-command="add-auto-load-safe-path ${PWD}/kernel/scripts/gdb/vmlinux-gdb.py" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:${GDB_KERNEL_PORT_FOR_L1}" \
			${PWD}/kernel/vmlinux

debug_libvirt:
	gnome-terminal \
		--title "gdb for libvirt" \
		-- \
		gdb \
			-iex "set confirm on" \
			-ex "set follow-fork-mode parent" \
			--args ${PWD}/libvirt/build/src/libvirtd

gdb_libvirtd:
	gnome-terminal \
		--title "gdb for libvirtd" \
		-- \
		gdb \
			-iex "set confirm on" \
			-iex "set pagination off" \
			-iex "env used_for_fini_env=1" \
			-ex "set follow-fork-mode parent" \
			-p $$(cat $$XDG_RUNTIME_DIR/libvirt/libvirtd.pid)

gdb_qemu_l1:
	gnome-terminal \
		--title "gdb for l1 qemu" \
		-- \
		gdb \
			-iex "set confirm on" \
			-iex "set pagination off" \
			-iex "env used_for_fini_l1_pgrep=1" \
			-ex "handle SIGUSR1 noprint" \
			--init-eval-command="source ${PWD}/qemu/scripts/qemu-gdb.py" \
			-p $$(cat $$XDG_RUNTIME_DIR/libvirt/qemu/run/l1.pid)

console_l1:
	gnome-terminal \
		--title "console for l1" \
		-- \
		telnet localhost ${CONSOLE_PORT_FOR_L1}

ssh_l1:
	gnome-terminal \
		--title "ssh for l1" \
		-- \
		ssh \
			-o "StrictHostKeyChecking=no" \
			-o "ConnectionAttempts=${SSH_CONNECTION_ATTEMPTS}" \
			root@${IP_FOR_L1}

ssh_l2:
	gnome-terminal \
		--title "ssh for l2" \
		-- \
		ssh \
			-o "StrictHostKeyChecking=no" \
			-o "ConnectionAttempts=${SSH_CONNECTION_ATTEMPTS}" \
			root@${IP_FOR_L2}

build: kernel libvirt qemu rootfs_for_dst rootfs_for_l1 rootfs_for_l2 rootfs_for_migrate_guest rootfs_for_src
	@echo -e '\033[0;32m[*]\033[0mbuild the mqemu environment'

kernel:
	if [ $(shell lsmod | grep "^kvm_" | wc -l) -eq 0 ]; then \
		echo "Error: No KVM modules are loaded" && exit 1; \
	fi

	if [ ! -f "${PWD}/kernel/vmlinux" ]; then \
		sudo sed -i -E 's|# (deb-src)|\1|g' /etc/apt/sources.list && \
		sudo apt update && \
		sudo apt build-dep -y linux && \
		sudo apt install -y bear; \
		\
		make \
			-C ${PWD}/kernel \
			defconfig; \
		\
		${PWD}/kernel/scripts/config \
			--file ${PWD}/kernel/.config \
			-e CONFIG_DEBUG_INFO_DWARF5 \
			-e CONFIG_GDB_SCRIPTS \
			-e CONFIG_X86_X2APIC \
			-e CONFIG_KVM \
			-e CONFIG_$(shell lsmod | grep "^kvm_" | awk '{print $$1}') \
			-e CONFIG_TUN \
			-e CONFIG_BRIDGE; \
		\
		yes "" | make \
			-C ${PWD}/kernel \
			oldconfig; \
	fi

	bear \
		--append \
		--output ${PWD}/compile_commands.json \
		-- make \
			-C ${PWD}/kernel \
			-j ${NPROC}

	@echo -e '\033[0;32m[*]\033[0mbuild the linux kernel'

libvirt:
	if [ ! -d ${PWD}/libvirt/build ]; then \
		sudo sed -i -E 's|# (deb-src)|\1|g' /etc/apt/sources.list && \
		sudo apt update && \
		sudo apt build-dep -y libvirt && \
		sudo apt install -y bear libjson-c-dev; \
		\
		meson setup ${PWD}/libvirt/build ${PWD}/libvirt; \
		meson configure ${PWD}/libvirt/build --auto-features disabled -Ddriver_remote=enabled -Ddriver_libvirtd=enabled -Ddriver_qemu=enabled -Djson_c=enabled; \
		\
	fi

	bear \
		--append \
		--output ${PWD}/compile_commands.json \
		-- ninja -C ${PWD}/libvirt/build

	@echo -e '\033[0;32m[*]\033[0mbuild the libvirt'

qemu:
	if [ ! -d "${PWD}/qemu/build" ]; then \
		sudo sed -i -E 's|# (deb-src)|\1|g' /etc/apt/sources.list && \
		sudo apt update && \
		sudo apt build-dep -y qemu && \
		sudo apt install -y bear python3-pip; \
		\
		cd ${PWD}/qemu && \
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
		--output ${PWD}/compile_commands.json \
		-- make \
			-C ${PWD}/qemu \
			-j ${NPROC}

	@echo -e '\033[0;32m[*]\033[0mbuild the qemu'

rootfs_for_l1:
	if [ ! -d ${RUNTIME}/${ROOTFS_FOR_L1} ]; then \
		sudo apt update && \
		sudo apt install -y \
			debootstrap; \
		\
		mkdir -p ${RUNTIME}; \
		\
		sudo debootstrap \
			--components=main,contrib,non-free,non-free-firmware \
			--include=bash-completion,gdb,git,isc-dhcp-client,libfdt-dev,libglib2.0-dev,libpixman-1-dev,locales,make,openssh-server,pciutils,strace,wget \
			stable \
			${RUNTIME}/${ROOTFS_FOR_L1} \
			${DEBOOTSTRAP_MIRROR}; \
		\
		#设置locales \
		sudo sed -i 's|# \(en_US.UTF-8 UTF-8\)|\1|' ${RUNTIME}/${ROOTFS_FOR_L1}/etc/locale.gen; \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_L1} /bin/bash -c "locale-gen"; \
		\
		#设置网卡 \
		echo "iface enp2s0 inet manual" | sudo tee ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/enp2s0.interface; \
		echo "up ip link set dev enp2s0 up" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/enp2s0.interface; \
		echo "down ip link set dev enp2s0 down" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/enp2s0.interface; \
		\
		#设置tap \
		echo "iface ${TAP_FOR_L2} inet manual" | sudo tee ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${TAP_FOR_L2}.interface; \
		echo "pre-up ip tuntap add name ${TAP_FOR_L2} mode tap" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${TAP_FOR_L2}.interface; \
		echo "up ip link set dev ${TAP_FOR_L2} up" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${TAP_FOR_L2}.interface; \
		echo "down ip link set dev ${TAP_FOR_L2} down" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${TAP_FOR_L2}.interface; \
		echo "post-down ip tuntap del ${TAP_FOR_L2} mode tap" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${TAP_FOR_L2}.interface; \
		\
		#设置bridge \
		echo "auto ${BRIDGE_L1}" | sudo tee ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "iface ${BRIDGE_L1} inet manual" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "pre-up ip link add name ${BRIDGE_L1} type bridge" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "pre-up ip link set dev ${BRIDGE_L1} address ${MAC_FOR_L1}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "up ifup enp2s0" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "up ip link set dev enp2s0 master ${BRIDGE_L1}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "up ifup ${TAP_FOR_L2}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "up ip link set dev ${TAP_FOR_L2} master ${BRIDGE_L1}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "up ip link set dev ${BRIDGE_L1} up" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "post-up dhclient -i ${BRIDGE_L1}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "pre-down dhclient -r ${BRIDGE_L1}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "down ip link set dev ${BRIDGE_L1} down" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "down ip link set dev ${TAP_FOR_L2} nomaster" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "down ifdown ${TAP_FOR_L2}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "down ip link set dev enp2s0 nomaster" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "down ifdown enp2s0" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		echo "post-down ip link del ${BRIDGE_L1} type bridge" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/network/interfaces.d/${BRIDGE_L1}.interface; \
		\
		#设置ssh服务器 \
		sudo sed -i "s|^#PermitEmptyPasswords no|PermitEmptyPasswords yes|" ${RUNTIME}/${ROOTFS_FOR_L1}/etc/ssh/sshd_config; \
		sudo sed -i "s|^#PermitRootLogin prohibit-password|PermitRootLogin yes|" ${RUNTIME}/${ROOTFS_FOR_L1}/etc/ssh/sshd_config; \
		\
		#设置mqemu文件夹 \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_L1} /bin/bash -c "mkdir -p ${PWD}"; \
		echo "${SHARE_TAG} ${PWD} 9p trans=virtio 0 0" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L1}/etc/fstab; \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_L1} /bin/bash -c "usermod -d ${PWD} root"; \
		\
		#设置主机名称 \
		echo "l1" | sudo tee ${RUNTIME}/${ROOTFS_FOR_L1}/etc/hostname; \
		\
		#设置密码 \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_L1} /bin/bash -c "passwd -d root"; \
	fi

	cd ${RUNTIME}/${ROOTFS_FOR_L1} && \
	sudo find . | sudo cpio -o --format=newc -F ${RUNTIME}/${ROOTFS_FOR_L1}.cpio >/dev/null

	@echo -e '\033[0;32m[*]\033[0mbuild the rootfs for l1'

rootfs_for_l2:
	if [ ! -d ${RUNTIME}/${BUSYBOX} ]; then \
		wget --directory-prefix=${RUNTIME} https://busybox.net/downloads/${BUSYBOX}.tar.bz2; \
		tar -C ${RUNTIME} -jxvf ${RUNTIME}/${BUSYBOX}.tar.bz2; \
		make -C ${RUNTIME}/${BUSYBOX} defconfig; \
		sed -i 's|^# \(CONFIG_STATIC\).*$$|\1=y|' ${RUNTIME}/${BUSYBOX}/.config; \
		sed -i 's|^\(CONFIG_TC\).*$$|#\1 is not set|' ${RUNTIME}/${BUSYBOX}/.config; \
		yes "n" | make -C ${RUNTIME}/${BUSYBOX} oldconfig; \
		make -C ${RUNTIME}/${BUSYBOX} -j ${NPROC}; \
	fi

	if [ ! -d ${RUNTIME}/${DROPBEAR} ]; then \
		sudo apt update && \
			sudo apt install -y autoconf; \
		wget --directory-prefix=${RUNTIME} https://dropbear.nl/mirror/releases/${DROPBEAR}.tar.bz2; \
		tar -C ${RUNTIME} -jxvf ${RUNTIME}/${DROPBEAR}.tar.bz2; \
		cd ${RUNTIME}/${DROPBEAR} && \
			autoconf && \
			autoheader && \
			./configure \
				--disable-zlib --disable-harden \
				--enable-static && \
			make PROGRAMS="dropbear scp" && \
			make strip; \
	fi

	if [ ! -d ${RUNTIME}/${ROOTFS_FOR_L2} ]; then \
		mkdir -p ${RUNTIME}/${ROOTFS_FOR_L2}/dev/pts \
			${RUNTIME}/${ROOTFS_FOR_L2}/etc/dropbear \
			${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d \
			${RUNTIME}/${ROOTFS_FOR_L2}/home/root \
			${RUNTIME}/${ROOTFS_FOR_L2}/proc \
			${RUNTIME}/${ROOTFS_FOR_L2}/sys \
			${RUNTIME}/${ROOTFS_FOR_L2}/usr/share/udhcp; \
		\
		touch ${RUNTIME}/${ROOTFS_FOR_L2}/etc/passwd \
			${RUNTIME}/${ROOTFS_FOR_L2}/etc/group; \
		\
		make -C ${RUNTIME}/${BUSYBOX} CONFIG_PREFIX=${RUNTIME}/${ROOTFS_FOR_L2} install; \
		make -C ${RUNTIME}/${DROPBEAR} install DESTDIR=${RUNTIME}/${ROOTFS_FOR_L2}; \
		\
		#设置udhcpc \
		cp ${RUNTIME}/${BUSYBOX}/examples/udhcp/simple.script ${RUNTIME}/${ROOTFS_FOR_L2}/usr/share/udhcp/default.script; \
		\
		#设置inittab文件 \
		echo "::sysinit:/etc/init.d/rcS" | sudo tee ${RUNTIME}/${ROOTFS_FOR_L2}/etc/inittab; \
		echo "ttyS0::respawn:/bin/sh" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/inittab; \
		\
		#设置初始化脚本 \
		echo "#!/bin/sh" | sudo tee ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		echo "mount -a" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		echo "/sbin/mdev -s" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		echo "/sbin/ip link set dev eth0 address ${MAC_FOR_L2}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		echo "/sbin/syslogd -K" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		echo "/sbin/udhcpc -i eth0 -s /usr/share/udhcp/default.script -S" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		echo "/usr/sbin/addgroup -S -g 0 root" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		echo "/usr/sbin/adduser -S -u 0 -G root -s /bin/sh -D root" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		echo "/usr/bin/passwd -d root" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		echo "/usr/local/sbin/dropbear -BRp 22" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		sudo chmod +x ${RUNTIME}/${ROOTFS_FOR_L2}/etc/init.d/rcS; \
		\
		#设置挂载文件信息 \
		echo "devpts /dev/pts devpts defaults 0 0" | sudo tee ${RUNTIME}/${ROOTFS_FOR_L2}/etc/fstab; \
		echo "proc /proc proc defaults 0 0" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/fstab; \
		echo "sysfs /sys sysfs defaults 0 0" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_L2}/etc/fstab; \
	fi

	cd ${RUNTIME}/${ROOTFS_FOR_L2} && \
	sudo find . | sudo cpio -o --format=newc -F ${RUNTIME}/${ROOTFS_FOR_L2}.cpio >/dev/null

	@echo -e '\033[0;32m[*]\033[0mbuild the rootfs for l2'

rootfs_for_src:
	if [ ! -d ${RUNTIME}/${ROOTFS_FOR_SRC} ]; then \
		sudo apt update && \
		sudo apt install -y \
			debootstrap; \
		\
		mkdir -p ${RUNTIME}; \
		\
		sudo debootstrap \
			--components=main,contrib,non-free,non-free-firmware \
			--include=bash-completion,gdb,gdbserver,isc-dhcp-client,libfdt1,libglib2.0-dev,libpixman-1-0,libxml2,locales,make,netcat-openbsd,openssh-server \
			stable \
			${RUNTIME}/${ROOTFS_FOR_SRC} \
			${DEBOOTSTRAP_MIRROR}; \
		\
		#设置locales \
		sudo sed -i 's|# \(en_US.UTF-8 UTF-8\)|\1|' ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/locale.gen; \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_SRC} /bin/bash -c "locale-gen"; \
		\
		#设置网卡 \
		echo "auto enp0s3" | sudo tee ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/network/interfaces.d/enp0s3.interface; \
		echo "iface enp0s3 inet manual" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/network/interfaces.d/enp0s3.interface; \
		echo "up ip link set dev enp0s3 up" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/network/interfaces.d/enp0s3.interface; \
		echo "post-up dhclient -i enp0s3" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/network/interfaces.d/enp0s3.interface; \
		echo "pre-down dhclient -r enp0s3" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/network/interfaces.d/enp0s3.interface; \
		echo "down ip link set dev enp0s3 down" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/network/interfaces.d/enp0s3.interface; \
		\
		#设置ssh服务器 \
		sudo sed -i "s|^#PermitEmptyPasswords no|PermitEmptyPasswords yes|" ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/ssh/sshd_config; \
		sudo sed -i "s|^#PermitRootLogin prohibit-password|PermitRootLogin yes|" ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/ssh/sshd_config; \
		\
		#设置mqemu文件夹 \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_SRC} /bin/bash -c "useradd -m -G kvm -s /bin/bash ${USER} && passwd -d ${USER}"; \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_SRC} su ${USER} -c "mkdir -p ${PWD}"; \
		echo "${SHARE_TAG} ${PWD} 9p trans=virtio 0 0" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/fstab; \
		\
		#设置主机名称 \
		echo "src" | sudo tee ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/hostname; \
		\
		#设置root密码 \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_SRC} /bin/bash -c "passwd -d root"; \
		\
		#设置libvirtd \
		sudo sed -i "4i export PATH=${PWD}/libvirt/build/src:\$$PATH" ${RUNTIME}/${ROOTFS_FOR_SRC}/home/${USER}/.bashrc; \
		echo "[Unit]" | sudo tee ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/systemd/system/libvirtd.service; \
		echo "Description=libvirt daemon" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/systemd/system/libvirtd.service; \
		echo "[Service]" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/systemd/system/libvirtd.service; \
		echo "User=${USER}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/systemd/system/libvirtd.service; \
		echo "PAMName=login" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/systemd/system/libvirtd.service; \
		echo "ExecStart=${PWD}/libvirt/build/src/libvirtd -f ${RUNTIME}/libvirtd_src.conf" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/systemd/system/libvirtd.service; \
		echo "[Install]" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/systemd/system/libvirtd.service; \
		echo "WantedBy=multi-user.target" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_SRC}/etc/systemd/system/libvirtd.service; \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_SRC} /bin/bash -c "systemctl enable libvirtd"; \
	fi

	cd ${RUNTIME}/${ROOTFS_FOR_SRC} && \
	sudo find . | sudo cpio -o --format=newc -F ${RUNTIME}/${ROOTFS_FOR_SRC}.cpio >/dev/null

	@echo -e '\033[0;32m[*]\033[0mbuild the rootfs for src'

rootfs_for_dst:
	if [ ! -d ${RUNTIME}/${ROOTFS_FOR_DST} ]; then \
		sudo apt update && \
		sudo apt install -y \
			debootstrap; \
		\
		mkdir -p ${RUNTIME}; \
		\
		sudo debootstrap \
			--components=main,contrib,non-free,non-free-firmware \
			--include=bash-completion,gdb,gdbserver,isc-dhcp-client,libfdt1,libglib2.0-dev,libpixman-1-0,libxml2,locales,make,netcat-openbsd,openssh-server \
			stable \
			${RUNTIME}/${ROOTFS_FOR_DST} \
			${DEBOOTSTRAP_MIRROR}; \
		\
		#设置locales \
		sudo sed -i 's|# \(en_US.UTF-8 UTF-8\)|\1|' ${RUNTIME}/${ROOTFS_FOR_DST}/etc/locale.gen; \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_DST} /bin/bash -c "locale-gen"; \
		\
		#设置网卡 \
		echo "auto enp0s3" | sudo tee ${RUNTIME}/${ROOTFS_FOR_DST}/etc/network/interfaces.d/enp0s3.interface; \
		echo "iface enp0s3 inet manual" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/network/interfaces.d/enp0s3.interface; \
		echo "up ip link set dev enp0s3 up" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/network/interfaces.d/enp0s3.interface; \
		echo "post-up dhclient -i enp0s3" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/network/interfaces.d/enp0s3.interface; \
		echo "pre-down dhclient -r enp0s3" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/network/interfaces.d/enp0s3.interface; \
		echo "down ip link set dev enp0s3 down" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/network/interfaces.d/enp0s3.interface; \
		\
		#设置ssh服务器 \
		sudo sed -i "s|^#PermitEmptyPasswords no|PermitEmptyPasswords yes|" ${RUNTIME}/${ROOTFS_FOR_DST}/etc/ssh/sshd_config; \
		sudo sed -i "s|^#PermitRootLogin prohibit-password|PermitRootLogin yes|" ${RUNTIME}/${ROOTFS_FOR_DST}/etc/ssh/sshd_config; \
		\
		#设置mqemu文件夹 \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_DST} /bin/bash -c "useradd -m -G kvm -s /bin/bash ${USER} && passwd -d ${USER}"; \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_DST} su ${USER} -c "mkdir -p ${PWD}"; \
		echo "${SHARE_TAG} ${PWD} 9p trans=virtio 0 0" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/fstab; \
		\
		#设置主机名称 \
		echo "dst" | sudo tee ${RUNTIME}/${ROOTFS_FOR_DST}/etc/hostname; \
		\
		#设置root密码 \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_DST} /bin/bash -c "passwd -d root"; \
		\
		#设置libvirtd \
		sudo sed -i "4i export PATH=${PWD}/libvirt/build/src:\$$PATH" ${RUNTIME}/${ROOTFS_FOR_DST}/home/${USER}/.bashrc; \
		echo "[Unit]" | sudo tee ${RUNTIME}/${ROOTFS_FOR_DST}/etc/systemd/system/libvirtd.service; \
		echo "Description=libvirt daemon" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/systemd/system/libvirtd.service; \
		echo "[Service]" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/systemd/system/libvirtd.service; \
		echo "User=${USER}" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/systemd/system/libvirtd.service; \
		echo "PAMName=login" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/systemd/system/libvirtd.service; \
		echo "ExecStart=${PWD}/libvirt/build/src/libvirtd -f ${RUNTIME}/libvirtd_dst.conf" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/systemd/system/libvirtd.service; \
		echo "[Install]" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/systemd/system/libvirtd.service; \
		echo "WantedBy=multi-user.target" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_DST}/etc/systemd/system/libvirtd.service; \
		sudo chroot ${RUNTIME}/${ROOTFS_FOR_DST} /bin/bash -c "systemctl enable libvirtd"; \
	fi

	cd ${RUNTIME}/${ROOTFS_FOR_DST} && \
	sudo find . | sudo cpio -o --format=newc -F ${RUNTIME}/${ROOTFS_FOR_DST}.cpio >/dev/null

	@echo -e '\033[0;32m[*]\033[0mbuild the rootfs for dst'

init_migrate: fini_migrate
	mkdir -p ${LOG}

	cp ${PWD}/libvirt/build/src/libvirtd.conf ${RUNTIME}/libvirtd_src.conf
	sed -i "s|^#\(log_filters\).*$$|\1=\"1:qemu 2:libvirt\"|" ${RUNTIME}/libvirtd_src.conf
	sed -i "s|^#\(log_outputs\).*$$|\1=\"1:file:${LOG}/libvirtd_src.log\"|" ${RUNTIME}/libvirtd_src.conf
	cp ${TOOL}/migrate.example.xml ${RUNTIME}/src.xml
	sed -i "s|{NAME}|src|" ${RUNTIME}/src.xml
	sed -i "s|{KERNEL}|${PWD}/kernel/arch/x86_64/boot/bzImage|" ${RUNTIME}/src.xml
	sed -i "s|{INITRD}|${RUNTIME}/${ROOTFS_FOR_SRC}.cpio|" ${RUNTIME}/src.xml
	sed -i "s|{QEMU}|${PWD}/qemu/build/qemu-system-x86_64|" ${RUNTIME}/src.xml
	sed -i "s|{TAP}|${TAP_FOR_SRC}|" ${RUNTIME}/src.xml
	sed -i "s|{MACADDRESS}|${MAC_FOR_SRC}|" ${RUNTIME}/src.xml
	sed -i "s|{SHARE_HOST}|${PWD}|" ${RUNTIME}/src.xml
	sed -i "s|{SHARE_TAG}|${SHARE_TAG}|" ${RUNTIME}/src.xml
	sed -i "s|{CONSOLE_PORT}|${CONSOLE_PORT_FOR_SRC}|" ${RUNTIME}/src.xml
	sed -i "s|{GDB_PORT}|${GDB_KERNEL_PORT_FOR_SRC}|" ${RUNTIME}/src.xml
	${PWD}/libvirt/build/tools/virsh define ${RUNTIME}/src.xml
	${PWD}/libvirt/build/tools/virsh start src

	cp ${PWD}/libvirt/build/src/libvirtd.conf ${RUNTIME}/libvirtd_dst.conf
	sed -i "s|^#\(log_filters\).*$$|\1=\"1:qemu 2:libvirt\"|" ${RUNTIME}/libvirtd_dst.conf
	sed -i "s|^#\(log_outputs\).*$$|\1=\"1:file:${LOG}/libvirtd_dst.log\"|" ${RUNTIME}/libvirtd_dst.conf
	cp ${TOOL}/migrate.example.xml ${RUNTIME}/dst.xml
	sed -i "s|{NAME}|dst|" ${RUNTIME}/dst.xml
	sed -i "s|{KERNEL}|${PWD}/kernel/arch/x86_64/boot/bzImage|" ${RUNTIME}/dst.xml
	sed -i "s|{INITRD}|${RUNTIME}/${ROOTFS_FOR_DST}.cpio|" ${RUNTIME}/dst.xml
	sed -i "s|{QEMU}|${PWD}/qemu/build/qemu-system-x86_64|" ${RUNTIME}/dst.xml
	sed -i "s|{TAP}|${TAP_FOR_DST}|" ${RUNTIME}/dst.xml
	sed -i "s|{MACADDRESS}|${MAC_FOR_DST}|" ${RUNTIME}/dst.xml
	sed -i "s|{SHARE_HOST}|${PWD}|" ${RUNTIME}/dst.xml
	sed -i "s|{SHARE_TAG}|${SHARE_TAG}|" ${RUNTIME}/dst.xml
	sed -i "s|{CONSOLE_PORT}|${CONSOLE_PORT_FOR_DST}|" ${RUNTIME}/dst.xml
	sed -i "s|{GDB_PORT}|${GDB_KERNEL_PORT_FOR_DST}|" ${RUNTIME}/dst.xml
	${PWD}/libvirt/build/tools/virsh define ${RUNTIME}/dst.xml
	${PWD}/libvirt/build/tools/virsh start dst

console_src:
	gnome-terminal \
		--title "console for src" \
		-- \
		telnet localhost ${CONSOLE_PORT_FOR_SRC}

ssh_src:
	gnome-terminal \
		--title "ssh for src" \
		-- \
		ssh \
			-o "StrictHostKeyChecking=no" \
			-o "ConnectionAttempts=${SSH_CONNECTION_ATTEMPTS}" \
			root@${IP_FOR_SRC}

console_dst:
	gnome-terminal \
		--title "console for dst" \
		-- \
		telnet localhost ${CONSOLE_PORT_FOR_DST}

ssh_dst:
	gnome-terminal \
		--title "ssh for dst" \
		-- \
		ssh \
			-o "StrictHostKeyChecking=no" \
			-o "ConnectionAttempts=${SSH_CONNECTION_ATTEMPTS}" \
			root@${IP_FOR_DST}

fini_migrate:
	${PWD}/libvirt/build/tools/virsh destroy src || exit 0
	${PWD}/libvirt/build/tools/virsh undefine src || exit 0
	rm -rf ${LOG}/libvirtd_src.log

	${PWD}/libvirt/build/tools/virsh destroy dst || exit 0
	${PWD}/libvirt/build/tools/virsh undefine dst || exit 0
	rm -rf ${LOG}/libvirtd_dst.log

	pgrep -f "env used_for_fini_migrate_pgrep=1" | grep -v $$$$ | xargs kill -9 || exit 0

rootfs_for_migrate_guest:
	if [ ! -d ${RUNTIME}/${BUSYBOX} ]; then \
		wget --directory-prefix=${RUNTIME} https://busybox.net/downloads/${BUSYBOX}.tar.bz2; \
		tar -C ${RUNTIME} -jxvf ${RUNTIME}/${BUSYBOX}.tar.bz2; \
		make -C ${RUNTIME}/${BUSYBOX} defconfig; \
		sed -i 's|^# \(CONFIG_STATIC\).*$$|\1=y|' ${RUNTIME}/${BUSYBOX}/.config; \
		sed -i 's|^\(CONFIG_TC\).*$$|#\1 is not set|' ${RUNTIME}/${BUSYBOX}/.config; \
		yes "n" | make -C ${RUNTIME}/${BUSYBOX} oldconfig; \
		make -C ${RUNTIME}/${BUSYBOX} -j ${NPROC}; \
	fi

	if [ ! -d ${RUNTIME}/${DROPBEAR} ]; then \
		sudo apt update && \
			sudo apt install -y autoconf; \
		wget --directory-prefix=${RUNTIME} https://dropbear.nl/mirror/releases/${DROPBEAR}.tar.bz2; \
		tar -C ${RUNTIME} -jxvf ${RUNTIME}/${DROPBEAR}.tar.bz2; \
		cd ${RUNTIME}/${DROPBEAR} && \
			autoconf && \
			autoheader && \
			./configure \
				--disable-zlib --disable-harden \
				--enable-static && \
			make PROGRAMS="dropbear scp" && \
			make strip; \
	fi

	if [ ! -d ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST} ]; then \
		mkdir -p ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/dev/pts \
			${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/init.d \
			${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/home/root \
			${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/proc \
			${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/sys; \
		\
		touch ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/passwd \
			${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/group; \
		\
		make -C ${RUNTIME}/${BUSYBOX} CONFIG_PREFIX=${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST} install; \
		make -C ${RUNTIME}/${DROPBEAR} install DESTDIR=${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}; \
		\
		#设置inittab文件 \
		echo "::sysinit:/etc/init.d/rcS" | sudo tee ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/inittab; \
		echo "ttyS0::respawn:/bin/sh" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/inittab; \
		\
		#设置初始化脚本 \
		echo "#!/bin/sh" | sudo tee ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/init.d/rcS; \
		echo "mount -a" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/init.d/rcS; \
		echo "/sbin/mdev -s" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/init.d/rcS; \
		echo "/usr/sbin/addgroup -S -g 0 root" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/init.d/rcS; \
		echo "/usr/sbin/adduser -S -u 0 -G root -s /bin/sh -D root" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/init.d/rcS; \
		echo "/usr/bin/passwd -d root" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/init.d/rcS; \
		sudo chmod +x ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/init.d/rcS; \
		\
		#设置挂载文件信息 \
		echo "devpts /dev/pts devpts defaults 0 0" | sudo tee ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/fstab; \
		echo "proc /proc proc defaults 0 0" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/fstab; \
		echo "sysfs /sys sysfs defaults 0 0" | sudo tee -a ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}/etc/fstab; \
	fi

	cd ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST} && \
	sudo find . | sudo cpio -o --format=newc -F ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}.cpio >/dev/null
	sudo chown $$USER:$$USER ${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}.cpio

	@echo -e '\033[0;32m[*]\033[0mbuild the rootfs for migrate guest'

console_src_guest:
	gnome-terminal \
		--title "console for src guest" \
		-- \
		telnet ${IP_FOR_SRC} ${CONSOLE_PORT_FOR_MIGRATE_GUEST}

console_dst_guest:
	gnome-terminal \
		--title "console for dst guest" \
		-- \
		telnet ${IP_FOR_DST} ${CONSOLE_PORT_FOR_MIGRATE_GUEST}

migrate:
	#设置qemu的gdbserver
	echo '#!/bin/sh' | tee ${QEMU_MIGRATE_GUEST_PATH}
	echo 'guest=$$(echo "$$@" | sed -n "s|.* guest=\([^,]*\).*|\\1|p")' | tee -a ${QEMU_MIGRATE_GUEST_PATH}
	echo 'if [ "$$guest" = "" ]; then' | tee -a ${QEMU_MIGRATE_GUEST_PATH}
	echo 'exec ${PWD}/qemu/build/qemu-system-x86_64 "$$@"' | tee -a ${QEMU_MIGRATE_GUEST_PATH}
	echo 'else' | tee -a ${QEMU_MIGRATE_GUEST_PATH}
	echo 'exec gdbserver 0.0.0.0:${GDB_QEMU_PORT_FOR_MIGRATE_GUEST} ${PWD}/qemu/build/qemu-system-x86_64 "$$@"' | tee -a ${QEMU_MIGRATE_GUEST_PATH}
	echo 'fi' | tee -a ${QEMU_MIGRATE_GUEST_PATH}
	chmod +x ${QEMU_MIGRATE_GUEST_PATH}

	#设置guest的xml
	cp ${TOOL}/migrate_guest.example.xml ${RUNTIME}/migrate_guest.xml
	sed -i "s|{NAME}|migrate_guest|" ${RUNTIME}/migrate_guest.xml
	sed -i "s|{KERNEL}|${PWD}/kernel/arch/x86_64/boot/bzImage|" ${RUNTIME}/migrate_guest.xml
	sed -i "s|{INITRD}|${RUNTIME}/${ROOTFS_FOR_MIGRATE_GUEST}.cpio|" ${RUNTIME}/migrate_guest.xml
	sed -i "s|{QEMU}|${QEMU_MIGRATE_GUEST_PATH}|" ${RUNTIME}/migrate_guest.xml
	sed -i "s|{CONSOLE_PORT}|${CONSOLE_PORT_FOR_MIGRATE_GUEST}|" ${RUNTIME}/migrate_guest.xml

	#启动src上libvirtd的gdb
	gnome-terminal \
		--title "gdb for src libvirtd" \
		-- \
		ssh \
			-o "StrictHostKeyChecking no" \
			-o "ConnectionAttempts=${SSH_CONNECTION_ATTEMPTS}" \
			-t \
			${USER}@${IP_FOR_SRC} \
			'gdb \
				-iex "env used_for_fini_migrate_pgrep=1" \
				-iex "set confirm on" \
				-iex "set pagination off" \
				-ex "set follow-fork-mode parent" \
				-p $$(cat /home/${USER}/.cache/libvirt/libvirtd.pid)'

	#启动src上qemu的gdb
	gnome-terminal \
		--title "gdb for src qemu" \
		-- \
		ssh \
			-o "StrictHostKeyChecking no" \
			-o "ConnectionAttempts=${SSH_CONNECTION_ATTEMPTS}" \
			-t \
			${USER}@${IP_FOR_SRC} \
			'gdb \
				-iex "set confirm on" \
				-iex "set pagination off" \
				-iex "env used_for_fini_migrate_pgrep=1" \
				-ex "handle SIGUSR1 noprint" \
				-ex "set tcp connect-timeout unlimited" \
				-ex "target remote localhost:${GDB_QEMU_PORT_FOR_MIGRATE_GUEST}" \
				--init-eval-command="source ${PWD}/qemu/scripts/qemu-gdb.py"'

	#启动src上kernel的gdb
	gnome-terminal \
		--title "gdb for src kernel" \
		-- \
		gdb \
			-iex "set confirm on" \
			-iex "set pagination off" \
			-iex "env used_for_fini_migrate_pgrep=1" \
			--init-eval-command="add-auto-load-safe-path ${PWD}/kernel/scripts/gdb/vmlinux-gdb.py" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:${GDB_KERNEL_PORT_FOR_SRC}" \
			--eval-command="continue" \
			${PWD}/kernel/vmlinux

	#启动dst上libvirtd的gdb
	gnome-terminal \
		--title "gdb for dst libvirtd" \
		-- \
		ssh \
			-o "StrictHostKeyChecking no" \
			-o "ConnectionAttempts=${SSH_CONNECTION_ATTEMPTS}" \
			-t \
			${USER}@${IP_FOR_DST} \
			'gdb \
				-iex "set confirm on" \
				-iex "set pagination off" \
				-iex "env used_for_fini_migrate_pgrep=1" \
				-ex "set follow-fork-mode parent" \
				-p $$(cat /home/${USER}/.cache/libvirt/libvirtd.pid)'

	#启动dst上qemu的gdb
	gnome-terminal \
		--title "gdb for dst qemu" \
		-- \
		ssh \
			-o "StrictHostKeyChecking no" \
			-o "ConnectionAttempts=${SSH_CONNECTION_ATTEMPTS}" \
			-t \
			${USER}@${IP_FOR_DST} \
			'gdb \
				-iex "set confirm on" \
				-iex "set pagination off" \
				-iex "env used_for_fini_migrate_pgrep=1" \
				-ex "handle SIGUSR1 noprint" \
				-ex "set tcp connect-timeout unlimited" \
				-ex "target remote localhost:${GDB_QEMU_PORT_FOR_MIGRATE_GUEST}" \
				--init-eval-command="source ${PWD}/qemu/scripts/qemu-gdb.py"'

	#启动dst上kernel的gdb
	gnome-terminal \
		--title "gdb for src kernel" \
		-- \
		gdb \
			-iex "set confirm on" \
			-iex "set pagination off" \
			-iex "env used_for_fini_migrate_pgrep=1" \
			--init-eval-command="add-auto-load-safe-path ${PWD}/kernel/scripts/gdb/vmlinux-gdb.py" \
			--eval-command="set tcp connect-timeout unlimited" \
			--eval-command="target remote localhost:${GDB_KERNEL_PORT_FOR_DST}" \
			--eval-command="continue" \
			${PWD}/kernel/vmlinux

	#启动src的guest
	${PWD}/libvirt/build/tools/virsh -c qemu+ssh://${USER}@${IP_FOR_SRC}/session?no_verify=1 destroy migrate_guest || exit 0
	${PWD}/libvirt/build/tools/virsh -c qemu+ssh://${USER}@${IP_FOR_SRC}/session?no_verify=1 undefine migrate_guest || exit 0
	${PWD}/libvirt/build/tools/virsh -c qemu+ssh://${USER}@${IP_FOR_SRC}/session?no_verify=1 define ${RUNTIME}/migrate_guest.xml || exit 0
	${PWD}/libvirt/build/tools/virsh -c qemu+ssh://${USER}@${IP_FOR_SRC}/session?no_verify=1 start migrate_guest || exit 0

	#热迁移
	${PWD}/libvirt/build/tools/virsh -c qemu+ssh://${USER}@${IP_FOR_DST}/session?no_verify=1 destroy migrate_guest || exit 0
	${PWD}/libvirt/build/tools/virsh -c qemu+ssh://${USER}@${IP_FOR_DST}/session?no_verify=1 undefine migrate_guest || exit 0
	${PWD}/libvirt/build/tools/virsh -c qemu+ssh://${USER}@${IP_FOR_SRC}/session?no_verify=1 migrate --domain migrate_guest --desturi qemu+ssh://${USER}@${IP_FOR_DST}/session?no_verify=1 --live --migrateuri tcp://${IP_FOR_DST} --parallel || exit 0

submodules:
	git submodule \
		update \
		--init \
		--progress \
		--jobs 4
