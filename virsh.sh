#!/bin/sh
# virsh.sh：按节点选择 libvirt 连接 URI 的 virsh 包装脚本

SCRIPT_PATH=$(readlink -f "$0")
SCRIPT_DIR=$(dirname "$SCRIPT_PATH")
VIRSH_BIN="${SCRIPT_DIR}/libvirt/build/tools/virsh"

# 节点地址与用户名以 Makefile 为单一数据源，经 print_var 查询
get_make_var() {
	make -s --no-print-directory -C "$SCRIPT_DIR" print_var VAR="$1"
}

# 节点名 -> Makefile 中定义该节点 IP 的变量名
ip_var_for() {
	case "$1" in
		l1)     echo L1_IP ;;
		l1-src) echo L1_SRC_IP ;;
		l1-dst) echo L1_DST_IP ;;
		*)      return 1 ;;
	esac
}

usage() {
	cat <<EOF
用法: $(basename "$0") [节点] <virsh 参数...>

按节点选择 libvirt 连接 URI 并执行 virsh。
省略节点时默认访问 Host 会话（等价于节点 host），其余参数原样传给 virsh。

节点:
  host     Host 会话（qemu:///session），管理 Host 上的 l1 / l1-src / l1-dst
  l1       l1 内部 libvirtd（经 ssh），管理 l2
  l1-src   l1-src 内部 libvirtd（经 ssh），管理 l2-mig（热迁移源端）
  l1-dst   l1-dst 内部 libvirtd（经 ssh），管理 l2-mig（热迁移目的端）

选项:
  -h, --help, help    显示本帮助并退出

示例:
  $(basename "$0") list --all             # 列出 Host 上的域
  $(basename "$0") host list --all        # 同上（显式指定节点）
  $(basename "$0") l1-src list --all      # 列出 l1-src 内部的域
  $(basename "$0") l1-src console l2-mig  # 打开 l1-src 上 l2-mig 的控制台
  $(basename "$0") host help              # 查看 virsh 自身帮助

节点地址与用户名取自 Makefile 的 L1_IP / L1_SRC_IP / L1_DST_IP / HOST_USER。
EOF
}

case "${1:-}" in
	-h|--help|help)
		usage
		exit 0
		;;
esac

TARGET="host"
case "${1:-}" in
	host|l1|l1-src|l1-dst)
		TARGET="$1"
		shift
		;;
esac

case "$TARGET" in
	host)
		URI="qemu:///session"
		;;
	*)
		IP_VAR=$(ip_var_for "$TARGET")
		HOST_USER=$(get_make_var HOST_USER)
		NODE_IP=$(get_make_var "$IP_VAR")
		if [ -z "$HOST_USER" ] || [ -z "$NODE_IP" ]; then
			echo "virsh.sh: failed to resolve address for ${TARGET} from Makefile" >&2
			exit 1
		fi

		URI="qemu+ssh://${HOST_USER}@${NODE_IP}/session?no_verify=1"
		;;
esac

exec "$VIRSH_BIN" -c "$URI" "$@"
