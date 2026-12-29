#!/usr/bin/env bash
# =============================================================================
# tools/find_board.sh —— 在局域网里定位 WeakNet 开发板（不需要密钥）
#
# 原理：只对 22 端口做 TCP 连接并读取 SSH banner，不登录、不验证指纹，
# 因此板子换了密钥、没配 authorized_keys 也能认出来。
#
# 用法：
#   ./tools/find_board.sh                    # 扫默认网段（Windows 热点 + 当前 WLAN）
#   ./tools/find_board.sh 192.168.137        # 只扫某个 /24 前缀
#   ./tools/find_board.sh 192.168.137 10.45.39
#
# 找到后用 `ssh-keygen -R <IP>` 清旧指纹，再 `ssh-copy-id` 装公钥。
# =============================================================================
set -uo pipefail

DEFAULT_NETS=("192.168.137" "10.45.39")

probe_one() {
    local ip="$1"
    local line=""
    # 只读一行 banner：sshd 连上就发 `SSH-2.0-xxx\r\n`，读到行尾即可断开
    exec 9<>/dev/tcp/"${ip}"/22 2>/dev/null || return 0
    IFS= read -r -t 1 line <&9
    exec 9<&- 9>&-
    case "${line}" in
        SSH-2.0-*) printf '%-16s %s\n' "${ip}" "${line}" ;;
    esac
}
export -f probe_one

main() {
    local nets=("$@")
    if [ ${#nets[@]} -eq 0 ]; then
        nets=("${DEFAULT_NETS[@]}")
    fi

    echo "扫描网段：${nets[*]}（每个 /24，只探 22 端口的 banner）"
    echo "-------------------------------------------------------------"

    local found=0
    for net in "${nets[@]}"; do
        while read -r line; do
            [ -n "${line}" ] || continue
            echo "${line}"
            found=$((found + 1))
        done < <(seq 1 254 | xargs -P 64 -I{} timeout 2 bash -c "probe_one ${net}.{}" 2>/dev/null | sort -t. -k4 -n)
    done

    echo "-------------------------------------------------------------"
    if [ "${found}" -eq 0 ]; then
        echo "没有找到任何 SSH 服务。常见原因："
        echo "  1. 板子没上电，或没连到这台机器所在的网络；"
        echo "  2. Windows 移动热点没开（板子连热点时 IP 在 192.168.137.0/24）；"
        echo "  3. 网段不是默认的那两个，手动传前缀重试。"
        return 1
    fi

    echo "共 ${found} 个 SSH 端点。开发板的 banner 通常是 Debian 11 的"
    echo "OpenSSH_8.4p1，且 uname -m 为 aarch64："
    echo "  ssh -o BatchMode=yes radxa@<上面的 IP> 'uname -m; cat /etc/debian_version'"
}

main "$@"