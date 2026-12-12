# shellcheck shell=bash
# 只读检测：只读取系统状态，不修改任何文件、不安装软件、不联网。
# 测试时可用 VPSDAZI_FIXTURE_DIR 指向 fixture 目录，模拟不同机器。

# 读取 fixture 文件第一行；不存在则输出空
fixture_get() {
  local f="${VPSDAZI_FIXTURE_DIR:-}/$1"
  if [ -n "${VPSDAZI_FIXTURE_DIR:-}" ] && [ -f "$f" ]; then
    head -n 1 "$f"
    return 0
  fi
  return 1
}

# 安全运行只读命令，失败输出空
ro() { "$@" 2>/dev/null || true; }

detect_collect() {
  D_OS_ID="unknown"; D_OS_VERSION="unknown"; D_OS_PRETTY="未知系统"
  D_ARCH="unknown"; D_KERNEL="unknown"; D_VIRT="unknown"
  D_CPU="unknown"; D_MEM_MB="unknown"; D_MEM_AVAIL_MB="unknown"
  D_DISK_TOTAL="unknown"; D_DISK_USED_PCT="unknown"; D_INODE_USED_PCT="unknown"
  D_SWAP_MB="0"; D_ZRAM="no"; D_OOM_COUNT="unknown"
  D_SSH_PORTS="unknown"; D_SSH_PASSWORD="unknown"; D_SSH_PUBKEY="unknown"
  D_FW="unknown"; D_IPV6="unknown"; D_BBR="unknown"; D_QDISC="unknown"
  D_DNS="unknown"; D_TIMEZONE="unknown"; D_TIMESYNC="unknown"
  D_FAILED_SERVICES="unknown"; D_REBOOT_REQUIRED="unknown"
  D_HAS_3XUI="no"; D_HAS_DOCKER="no"; D_HAS_NGINX="no"
  D_LISTENERS="unknown"; D_CONFIG_SOURCE="unknown"; D_PROTECT_MODE="no"
  D_JOURNAL_MB="unknown"; D_LOAD="unknown"

  if [ -n "${VPSDAZI_FIXTURE_DIR:-}" ]; then
    detect_from_fixture
    return 0
  fi
  detect_from_system
}

detect_from_fixture() {
  local v
  v=$(fixture_get os_id) && D_OS_ID="$v"
  v=$(fixture_get os_version) && D_OS_VERSION="$v"
  v=$(fixture_get os_pretty) && D_OS_PRETTY="$v"
  v=$(fixture_get arch) && D_ARCH="$v"
  v=$(fixture_get kernel) && D_KERNEL="$v"
  v=$(fixture_get virt) && D_VIRT="$v"
  v=$(fixture_get cpu) && D_CPU="$v"
  v=$(fixture_get mem_mb) && D_MEM_MB="$v"
  v=$(fixture_get mem_avail_mb) && D_MEM_AVAIL_MB="$v"
  v=$(fixture_get disk_total) && D_DISK_TOTAL="$v"
  v=$(fixture_get disk_used_pct) && D_DISK_USED_PCT="$v"
  v=$(fixture_get inode_used_pct) && D_INODE_USED_PCT="$v"
  v=$(fixture_get swap_mb) && D_SWAP_MB="$v"
  v=$(fixture_get zram) && D_ZRAM="$v"
  v=$(fixture_get oom_count) && D_OOM_COUNT="$v"
  v=$(fixture_get ssh_ports) && D_SSH_PORTS="$v"
  v=$(fixture_get ssh_password) && D_SSH_PASSWORD="$v"
  v=$(fixture_get ssh_pubkey) && D_SSH_PUBKEY="$v"
  v=$(fixture_get firewall) && D_FW="$v"
  v=$(fixture_get ipv6) && D_IPV6="$v"
  v=$(fixture_get bbr) && D_BBR="$v"
  v=$(fixture_get qdisc) && D_QDISC="$v"
  v=$(fixture_get dns) && D_DNS="$v"
  v=$(fixture_get timezone) && D_TIMEZONE="$v"
  v=$(fixture_get timesync) && D_TIMESYNC="$v"
  v=$(fixture_get failed_services) && D_FAILED_SERVICES="$v"
  v=$(fixture_get reboot_required) && D_REBOOT_REQUIRED="$v"
  v=$(fixture_get has_3xui) && D_HAS_3XUI="$v"
  v=$(fixture_get has_docker) && D_HAS_DOCKER="$v"
  v=$(fixture_get has_nginx) && D_HAS_NGINX="$v"
  v=$(fixture_get listeners) && D_LISTENERS="$v"
  v=$(fixture_get config_source) && D_CONFIG_SOURCE="$v"
  v=$(fixture_get journal_mb) && D_JOURNAL_MB="$v"
  v=$(fixture_get load) && D_LOAD="$v"
  detect_protect_mode
}

detect_protect_mode() {
  # 发现未知业务迹象就进保护模式：不把“没检测到 3x-ui”当空机器
  D_PROTECT_MODE="no"
  if [ "$D_HAS_DOCKER" = "yes" ] || [ "$D_HAS_NGINX" = "yes" ] || [ "$D_HAS_3XUI" = "yes" ]; then
    D_PROTECT_MODE="yes"
  fi
  case "$D_CONFIG_SOURCE" in
    unknown|other-tool) D_PROTECT_MODE="yes" ;;
  esac
}

detect_from_system() {
  local v
  if [ -r /etc/os-release ]; then
    # 只解析需要的字段，不 source 整个文件
    D_OS_ID=$(ro sed -n 's/^ID=//p' /etc/os-release | tr -d '"' | head -n1)
    D_OS_VERSION=$(ro sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"' | head -n1)
    D_OS_PRETTY=$(ro sed -n 's/^PRETTY_NAME=//p' /etc/os-release | tr -d '"' | head -n1)
    [ -n "$D_OS_ID" ] || D_OS_ID="unknown"
    [ -n "$D_OS_VERSION" ] || D_OS_VERSION="unknown"
    [ -n "$D_OS_PRETTY" ] || D_OS_PRETTY="未知系统"
  fi
  D_ARCH=$(ro uname -m); [ -n "$D_ARCH" ] || D_ARCH="unknown"
  D_KERNEL=$(ro uname -r); [ -n "$D_KERNEL" ] || D_KERNEL="unknown"
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    D_VIRT=$(ro systemd-detect-virt); [ -n "$D_VIRT" ] || D_VIRT="unknown"
  fi
  D_CPU=$(ro nproc); [ -n "$D_CPU" ] || D_CPU="unknown"
  if [ -r /proc/meminfo ]; then
    v=$(ro awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo); [ -n "$v" ] && D_MEM_MB="$v"
    v=$(ro awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo); [ -n "$v" ] && D_MEM_AVAIL_MB="$v"
    v=$(ro awk '/^SwapTotal:/{print int($2/1024)}' /proc/meminfo); [ -n "$v" ] && D_SWAP_MB="$v"
  fi
  if [ -r /proc/swaps ] && grep -q zram /proc/swaps 2>/dev/null; then D_ZRAM="yes"; fi
  v=$(ro df -h / | awk 'NR==2{print $2}'); [ -n "$v" ] && D_DISK_TOTAL="$v"
  v=$(ro df / | awk 'NR==2{gsub(/%/,"",$5); print $5}'); case "$v" in ''|*[!0-9]*) ;; *) D_DISK_USED_PCT="$v" ;; esac
  v=$(ro df -i / | awk 'NR==2{gsub(/%/,"",$5); print $5}'); case "$v" in ''|*[!0-9]*) ;; *) D_INODE_USED_PCT="$v" ;; esac
  v=$(ro cut -d' ' -f1-3 /proc/loadavg); [ -n "$v" ] && D_LOAD="$v"

  # SSH 实际监听端口（只读查看监听表，不改配置）
  if command -v ss >/dev/null 2>&1; then
    v=$(ro ss -tlnp 2>/dev/null | awk '/sshd/{print $4}' | sed 's/.*://' | sort -un | paste -sd, -)
    if [ -z "$v" ]; then
      v=$(ro ss -tln 2>/dev/null | awk 'NR>1{print $4}' | sed -n 's/.*:\(22\)$/\1/p' | sort -un | paste -sd, -)
    fi
    [ -n "$v" ] && D_SSH_PORTS="$v"
  fi
  # SSH 认证方式：能读到有效配置才判断，读不到就说无法确认
  if command -v sshd >/dev/null 2>&1; then
    v=$(ro sshd -T 2>/dev/null | awk '/^passwordauthentication/{print $2}')
    [ -n "$v" ] && D_SSH_PASSWORD="$v"
    v=$(ro sshd -T 2>/dev/null | awk '/^pubkeyauthentication/{print $2}')
    [ -n "$v" ] && D_SSH_PUBKEY="$v"
  fi

  # 防火墙：只判断装了什么、在不在运行，不读改规则细节
  if command -v ufw >/dev/null 2>&1; then
    v=$(ro ufw status 2>/dev/null | head -n1)
    case "$v" in *active*) D_FW="ufw-active" ;; *inactive*) D_FW="ufw-inactive" ;; *) D_FW="ufw-unknown" ;; esac
  elif command -v nft >/dev/null 2>&1; then
    D_FW="nftables"
  elif command -v iptables >/dev/null 2>&1; then
    D_FW="iptables"
  else
    D_FW="none-detected"
  fi
  if [ -r /proc/net/if_inet6 ] && [ -s /proc/net/if_inet6 ]; then D_IPV6="yes"; else D_IPV6="no"; fi

  v=$(ro sysctl -n net.ipv4.tcp_congestion_control); [ -n "$v" ] && D_BBR="$v"
  v=$(ro sysctl -n net.core.default_qdisc); [ -n "$v" ] && D_QDISC="$v"
  if [ -r /etc/resolv.conf ]; then
    v=$(ro awk '/^nameserver/{print $2}' /etc/resolv.conf | paste -sd, -)
    [ -n "$v" ] && D_DNS="$v"
  fi
  if command -v timedatectl >/dev/null 2>&1; then
    v=$(ro timedatectl show -p Timezone --value); [ -n "$v" ] && D_TIMEZONE="$v"
    v=$(ro timedatectl show -p NTPSynchronized --value); [ -n "$v" ] && D_TIMESYNC="$v"
  elif [ -L /etc/localtime ]; then
    v=$(ro readlink /etc/localtime | sed 's|.*/zoneinfo/||'); [ -n "$v" ] && D_TIMEZONE="$v"
  fi
  if command -v systemctl >/dev/null 2>&1; then
    v=$(ro systemctl --failed --no-legend --plain 2>/dev/null | wc -l | tr -d ' ')
    [ -n "$v" ] && D_FAILED_SERVICES="$v"
  fi
  if [ -e /var/run/reboot-required ]; then D_REBOOT_REQUIRED="yes"; else D_REBOOT_REQUIRED="no"; fi

  command -v x-ui >/dev/null 2>&1 && D_HAS_3XUI="yes"
  [ -d /usr/local/x-ui ] && D_HAS_3XUI="yes"
  command -v docker >/dev/null 2>&1 && D_HAS_DOCKER="yes"
  command -v nginx >/dev/null 2>&1 && D_HAS_NGINX="yes"

  if command -v ss >/dev/null 2>&1; then
    v=$(ro ss -tln 2>/dev/null | awk 'NR>1{print $4}' | sed 's/.*://' | sort -un | paste -sd, -)
    [ -n "$v" ] && D_LISTENERS="$v"
  fi
  if command -v journalctl >/dev/null 2>&1; then
    v=$(ro journalctl --disk-usage 2>/dev/null | sed -n 's/.*take up \([0-9.]*\)M.*/\1/p')
    [ -n "$v" ] && D_JOURNAL_MB="$v"
  fi
  # OOM 记录：只数最近日志里有没有，不下结论
  if command -v journalctl >/dev/null 2>&1; then
    v=$(ro journalctl -k --no-pager -n 2000 2>/dev/null | grep -ci 'out of memory' || true)
    [ -n "$v" ] && D_OOM_COUNT="$v"
  fi
  # 配置来源归属：能确认才写，确认不了就是 unknown
  if [ -d /etc/vpsdazi ] || [ -f "${VPSDAZI_STATE_DIR:-/nonexistent}/history.log" ]; then
    D_CONFIG_SOURCE="vpsdazi"
  elif [ -d /var/lib/cloud ]; then
    D_CONFIG_SOURCE="cloud-init"
  else
    D_CONFIG_SOURCE="unknown"
  fi
  detect_protect_mode
}

# 支持等级：debian12/13 优先，ubuntu 待测，其他只体检
detect_support_level() {
  case "$D_OS_ID:$D_OS_VERSION" in
    debian:12|debian:13) echo "supported" ;;
    ubuntu:*) echo "ubuntu-untested" ;;
    debian:*) echo "debian-untested" ;;
    *) echo "unknown-os" ;;
  esac
}
