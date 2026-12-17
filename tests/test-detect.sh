#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2181
# detect.sh 独立测试：假命令注入 PATH + SYSROOT 临时目录，不真改系统、不联网。
# PATH 必须受控：只放假命令目录 + 核心工具白名单（软链接），绝不把宿主机的
# /usr/bin:/bin 整个放进来——CI runner 装有 docker 时，command -v docker 会探到
# 宿主机真 docker，把「干净新机」误判成 has-docker 保护模式（CI #5 实测）。
# detect 在真机上探 docker/nginx/x-ui 是正确行为，错的是测试隔离。
# 运行：bash tests/test-detect.sh；打印通过/失败数，失败退出码非 0。
set -u
export VPSDAZI_TEST_MODE=1
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=core/detect.sh disable=SC1091
. core/detect.sh

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_eq() { # 名称 期望 实际
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 [$2]，实际 [$3]）"; fi
}
assert_contains() { # 名称 全文 片段
  case "$2" in *"$3"*) ok "$1" ;; *) bad "$1（缺少：$3）" ;; esac
}
assert_not_contains() {
  case "$2" in *"$3"*) bad "$1（不应包含：$3）" ;; *) ok "$1" ;; esac
}

TMP=""; FAKEBIN=""; SYSROOT=""
cleanup() { [ -n "$TMP" ] && rm -rf "$TMP"; }
# 核心工具白名单：在收紧 PATH 之前从宿主机解析真实路径做软链接。
# 只放 detect 与测试框架用到的无状态小工具；docker/ufw/nginx/x-ui/sshd/ss
# 等被探测的服务命令一律不在名单里，只能由场景假命令提供，删掉假命令即真不存在。
REALBIN=$(mktemp -d)
for _cmd in awk basename cat chmod cut df dirname grep head ln mkdir mktemp \
            paste readlink rm sed sort tail tr uname wc; do
  _src=$(command -v "$_cmd" 2>/dev/null) && ln -s "$_src" "$REALBIN/$_cmd"
done
unset _cmd _src
trap 'cleanup; rm -rf "$REALBIN"' EXIT

# state.sh 的接口桩：FAKE_STATE_RECORDS=1 时表示有搭子记录（被 detect.sh 间接调用）
# shellcheck disable=SC2317
state_has_records() { [ "${FAKE_STATE_RECORDS:-0}" = "1" ]; }

write_fakes() {
  cat > "$FAKEBIN/id" <<'EOF'
#!/bin/sh
echo "${FAKE_UID:-0}"
EOF
  cat > "$FAKEBIN/sudo" <<'EOF'
#!/bin/sh
exit 0
EOF
  cat > "$FAKEBIN/uname" <<'EOF'
#!/bin/sh
case "$1" in -m) echo x86_64 ;; -r) echo 6.12.0 ;; *) echo Linux ;; esac
EOF
  cat > "$FAKEBIN/nproc" <<'EOF'
#!/bin/sh
echo 2
EOF
  cat > "$FAKEBIN/systemd-detect-virt" <<'EOF'
#!/bin/sh
echo kvm
EOF
  cat > "$FAKEBIN/df" <<'EOF'
#!/bin/sh
case "$1" in
  -Pk) printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 41943040 8388608 33554432 20%% /\n' ;;
  -Pi) printf 'Filesystem Inodes IUsed IFree IUse%% Mounted on\n/dev/vda1 1000000 50000 950000 5%% /\n' ;;
  -PT) printf 'Filesystem Type 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 %s 41943040 8388608 33554432 20%% /\n' "${FAKE_ROOT_FS:-ext4}" ;;
  -Ph) printf 'Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 40G 8G 32G 20%% /\n' ;;
  *) printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\n/dev/vda1 41943040 8388608 33554432 20%% /\n' ;;
esac
EOF
  cat > "$FAKEBIN/sshd" <<'EOF'
#!/bin/sh
[ "${FAKE_SSHD_RC:-0}" != "0" ] && exit "$FAKE_SSHD_RC"
printf '%b' "${FAKE_SSHD_T:-}"
EOF
  cat > "$FAKEBIN/ss" <<'EOF'
#!/bin/sh
[ "${FAKE_SS_RC:-0}" != "0" ] && exit "$FAKE_SS_RC"
case "$*" in
  *-ulnp*|*-uln*) printf '%b' "${FAKE_SS_UDP:-}" ;;
  *) printf '%b' "${FAKE_SS_TCP:-}" ;;
esac
EOF
  cat > "$FAKEBIN/systemctl" <<'EOF'
#!/bin/sh
[ "${FAKE_SYSTEMCTL_RC:-0}" != "0" ] && exit "$FAKE_SYSTEMCTL_RC"
case "$1" in
  --failed) printf '%b' "${FAKE_FAILED:-}" ;;
  is-enabled)
    case "$2" in
      ssh.socket|sshd.socket) state="${FAKE_SSH_SOCKET_ENABLED:-disabled}" ;;
      ssh|sshd|ssh.service|sshd.service) state="${FAKE_SSH_SERVICE_ENABLED:-enabled}" ;;
      *) state="enabled" ;;
    esac
    echo "$state"
    [ "$state" = "enabled" ] && exit 0
    exit 1
    ;;
  is-active)
    case "$2" in
      ssh|sshd|ssh.service|sshd.service) state="${FAKE_SSH_SERVICE_STATE:-active}" ;;
      ssh.socket) state="${FAKE_SSH_SOCKET_STATE:-inactive}" ;;
      sshd.socket) state="${FAKE_SSHD_SOCKET_STATE:-inactive}" ;;
      fail2ban) state="${FAKE_FAIL2BAN_STATE:-inactive}" ;;
      systemd-timesyncd) state="${FAKE_TIMESYNCD_STATE:-active}" ;;
      chrony) state="${FAKE_CHRONY_STATE:-inactive}" ;;
      *) state="inactive" ;;
    esac
    echo "$state"
    [ "$state" = "active" ] && exit 0
    exit 3
    ;;
  show)
    case "$3" in
      Listen) printf '%b' "${FAKE_SOCKET_LISTEN:-}" ;;
      LoadState) echo "${FAKE_FAIL2BAN_LOADSTATE:-not-found}" ;;
    esac
    ;;
  list-units) printf '%b' "${FAKE_RUNNING_SERVICES:-}" ;;
esac
exit 0
EOF
  cat > "$FAKEBIN/ufw" <<'EOF'
#!/bin/sh
[ "${FAKE_UFW_RC:-0}" != "0" ] && exit "$FAKE_UFW_RC"
case "$*" in
  "status numbered") printf '%b' "${FAKE_UFW_NUMBERED:-}" ;;
  "status verbose") printf '%b' "${FAKE_UFW_VERBOSE:-}" ;;
  status) printf '%b' "${FAKE_UFW_STATUS:-}" ;;
esac
EOF
  cat > "$FAKEBIN/nft" <<'EOF'
#!/bin/sh
printf '%b' "${FAKE_NFT_OUT:-}"
exit "${FAKE_NFT_RC:-0}"
EOF
  cat > "$FAKEBIN/iptables" <<'EOF'
#!/bin/sh
printf '%b' "${FAKE_IPTABLES_OUT:-}"
exit "${FAKE_IPTABLES_RC:-0}"
EOF
  cat > "$FAKEBIN/ip" <<'EOF'
#!/bin/sh
case "$*" in
  *addr*) printf '%b' "${FAKE_IP6_ADDR:-}" ;;
  *route*) printf '%b' "${FAKE_IP6_ROUTE:-}" ;;
esac
exit "${FAKE_IP_RC:-0}"
EOF
  cat > "$FAKEBIN/sysctl" <<'EOF'
#!/bin/sh
case "$2" in
  *available*) echo "${FAKE_SYSCTL_AVAIL:-reno cubic bbr}" ;;
  *tcp_congestion*) echo "${FAKE_SYSCTL_CC:-cubic}" ;;
  *qdisc*) echo "${FAKE_SYSCTL_QDISC:-fq_codel}" ;;
esac
exit "${FAKE_SYSCTL_RC:-0}"
EOF
  cat > "$FAKEBIN/timedatectl" <<'EOF'
#!/bin/sh
case "$*" in
  *Timezone*) echo UTC ;;
  *NTPSynchronized*) echo yes ;;
esac
EOF
  cat > "$FAKEBIN/journalctl" <<'EOF'
#!/bin/sh
case "$*" in
  *--disk-usage*) echo 'Archived and active journals take up 50.0M in the file system.' ;;
esac
exit 0
EOF
  cat > "$FAKEBIN/cloud-init" <<'EOF'
#!/bin/sh
printf '%b' "${FAKE_CLOUD_INIT_OUT:-}"
exit "${FAKE_CLOUD_INIT_RC:-0}"
EOF
  cat > "$FAKEBIN/dpkg" <<'EOF'
#!/bin/sh
case " ${FAKE_PKG_INSTALLED:-} " in
  *" $2 "*) echo "Package: $2"; echo 'Status: install ok installed' ;;
  *) exit 1 ;;
esac
EOF
  cat > "$FAKEBIN/fuser" <<'EOF'
#!/bin/sh
exit "${FAKE_FUSER_RC:-1}"
EOF
  chmod +x "$FAKEBIN"/*
}

add_fake() { # 名称：补一个存在即可的假命令（docker/nginx/x-ui）
  if [ "$1" = "docker" ]; then
    cat > "$FAKEBIN/docker" <<'EOF'
#!/bin/sh
printf '%b' "${FAKE_DOCKER_PS:-}"
exit "${FAKE_DOCKER_RC:-0}"
EOF
  else
    printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/$1"
  fi
  chmod +x "$FAKEBIN/$1"
}

# 每个场景重建假命令目录与 SYSROOT，互不污染
new_scenario() {
  cleanup
  TMP=$(mktemp -d); FAKEBIN="$TMP/bin"; SYSROOT="$TMP/sysroot"
  mkdir -p "$FAKEBIN" "$SYSROOT/etc/systemd" "$SYSROOT/proc" \
    "$SYSROOT/var/lib/dpkg" "$TMP/state"
  printf 'ID=debian\nVERSION_ID="13"\nPRETTY_NAME="Debian GNU/Linux 13"\n' > "$SYSROOT/etc/os-release"
  printf 'MemTotal:        2097152 kB\nMemAvailable:    1536000 kB\nSwapTotal:             0 kB\n' > "$SYSROOT/proc/meminfo"
  printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n' > "$SYSROOT/proc/swaps"
  printf '0.10 0.05 0.01 1/100 123\n' > "$SYSROOT/proc/loadavg"
  printf 'nameserver 1.1.1.1\n' > "$SYSROOT/etc/resolv.conf"
  printf '[Journal]\n#SystemMaxUse=\n' > "$SYSROOT/etc/systemd/journald.conf"
  : > "$SYSROOT/var/lib/dpkg/lock-frontend"
  write_fakes
  export PATH="$FAKEBIN:$REALBIN"
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="$SYSROOT" VPSDAZI_STATE_DIR="$TMP/state"
  unset VPSDAZI_FIXTURE_DIR SSH_CONNECTION
  # 默认场景：一台干净新机（UFW 未启用、SSH 22、IPv6 通、无业务）
  export FAKE_UID=0 FAKE_SSHD_RC=0
  export FAKE_SSHD_T='port 22\npasswordauthentication yes\npubkeyauthentication yes\n'
  export FAKE_SS_RC=0
  export FAKE_SS_TCP='State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\nLISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=100,fd=3))\n'
  export FAKE_SS_UDP='State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\n'
  export FAKE_SYSTEMCTL_RC=0 FAKE_SSH_SOCKET_STATE=inactive FAKE_SSHD_SOCKET_STATE=inactive
  export FAKE_SSH_SOCKET_ENABLED=disabled FAKE_SSH_SERVICE_ENABLED=enabled FAKE_SSH_SERVICE_STATE=active
  export FAKE_SOCKET_LISTEN='' FAKE_FAIL2BAN_STATE=inactive FAKE_FAIL2BAN_LOADSTATE=not-found
  export FAKE_TIMESYNCD_STATE=active FAKE_CHRONY_STATE=inactive
  export FAKE_RUNNING_SERVICES='' FAKE_FAILED=''
  export FAKE_UFW_RC=0 FAKE_UFW_STATUS='Status: inactive\n'
  export FAKE_UFW_NUMBERED='Status: inactive\n' FAKE_UFW_VERBOSE='Status: inactive\n'
  export FAKE_NFT_OUT='' FAKE_NFT_RC=0
  export FAKE_IPTABLES_OUT='-P INPUT ACCEPT\n-P FORWARD DROP\n-P OUTPUT ACCEPT\n' FAKE_IPTABLES_RC=0
  export FAKE_IP_RC=0
  export FAKE_IP6_ADDR='2: eth0: <BROADCAST,MULTICAST,UP> mtu 1500\n    inet6 2001:db8::1/64 scope global\n       valid_lft forever preferred_lft forever\n'
  export FAKE_IP6_ROUTE='default via fe80::1 dev eth0 proto ra metric 1024\n'
  export FAKE_SYSCTL_RC=0 FAKE_SYSCTL_CC=cubic FAKE_SYSCTL_QDISC=fq_codel
  export FAKE_SYSCTL_AVAIL='reno cubic bbr'
  export FAKE_CLOUD_INIT_OUT='status: done\n' FAKE_CLOUD_INIT_RC=0
  # 5.1.0 极简包只有五件：没装 vim/htop/tmux 等全能包也不算缺包
  export FAKE_PKG_INSTALLED='sudo curl wget ca-certificates ufw'
  export FAKE_FUSER_RC=1 FAKE_DOCKER_PS='' FAKE_DOCKER_RC=0 FAKE_STATE_RECORDS=0
  export FAKE_ROOT_FS=ext4
}

SS_HEADER='State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\n'

# ---------- 1 默认新机 + UFW inactive 不误判 ----------
new_scenario; detect_collect
assert_eq "UFW inactive 不误判 active" "ufw-inactive" "$D_FW"
assert_eq "UFW inactive 规则 0" "0" "$D_FW_RULES"
assert_eq "UFW inactive 默认入站 unknown" "unknown" "$D_FW_DEFAULT_IN"
assert_eq "新机不进保护模式" "no" "$D_PROTECT_MODE"
assert_eq "新机保护原因 none" "none" "$D_PROTECT_REASONS"
assert_eq "SSH 配置+监听一致 confirmed" "22/confirmed" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "无会话证据 session unknown" "unknown" "$D_SSH_SESSION_PORT"
assert_eq "socket 未启用写 no" "no" "$D_SSH_SOCKET"
assert_eq "is_root" "yes" "$D_IS_ROOT"
assert_eq "has_sudo" "yes" "$D_HAS_SUDO"
assert_eq "IPv6 全局+路由" "yes/yes/yes" "$D_IPV6/$D_IPV6_GLOBAL/$D_IPV6_ROUTE"
assert_eq "监听端口" "22" "$D_LISTENERS"
assert_eq "监听详情" "tcp 0.0.0.0:22 sshd" "$D_LISTENER_DETAIL"
assert_eq "未知监听 none" "none" "$D_UNKNOWN_LISTENERS"
assert_eq "cloud-init 存在且跑完" "yes/no" "$D_CLOUD_INIT/$D_CLOUD_INIT_RUNNING"
assert_eq "cloud-init 不当配置来源" "unknown" "$D_CONFIG_SOURCE"
assert_eq "apt 未被占" "no" "$D_APT_BUSY"
assert_eq "极简基础包齐全（全能包未装不算缺）" "none" "$D_PKG_MISSING"
assert_eq "fail2ban absent" "absent" "$D_FAIL2BAN"
assert_eq "bbr 可用但未启用" "yes/cubic" "$D_BBR_AVAILABLE/$D_BBR"
assert_eq "磁盘可用 GB" "32" "$D_DISK_FREE_GB"
assert_eq "journal 未设限额" "unset" "$D_JOURNAL_LIMIT"
assert_eq "时间同步服务" "systemd-timesyncd" "$D_TIMESYNC_SERVICE"
assert_eq "swap 形态 none" "none" "$D_SWAP_DETAIL"
assert_eq "docker 不在发布端口 unknown" "unknown" "$D_DOCKER_PUBLISHED"
assert_eq "宿主机 docker 不污染检测" "no" "$D_HAS_DOCKER"
assert_eq "支持等级" "supported" "$(detect_support_level)"
assert_eq "干净新机 NAT none" "none" "$D_NAT_STATE"
assert_eq "根文件系统 ext4" "ext4" "$D_ROOT_FS"
assert_eq "无 fstab 时 Swap 持久化 unknown" "unknown" "$D_FSTAB_SWAP"

new_scenario
printf '/dev/sda1 / ext4 defaults 0 1\n/swapfile none swap sw 0 0\n' > "$SYSROOT/etc/fstab"
export FAKE_ROOT_FS=btrfs
detect_collect
assert_eq "fstab 有 Swap 行写 yes" "yes" "$D_FSTAB_SWAP"
assert_eq "根文件系统 btrfs" "btrfs" "$D_ROOT_FS"
new_scenario
printf '/dev/sda1 / ext4 defaults 0 1\n' > "$SYSROOT/etc/fstab"
detect_collect
assert_eq "fstab 无 Swap 行写 no" "no" "$D_FSTAB_SWAP"
new_scenario
export FAKE_IPTABLES_OUT='-P INPUT ACCEPT\n-A POSTROUTING -o eth0 -j MASQUERADE\n'
detect_collect
assert_eq "iptables NAT 规则写 present" "present" "$D_NAT_STATE"
new_scenario
export FAKE_NFT_RC=1
detect_collect
assert_eq "NAT 来源读不到写 unknown" "unknown" "$D_NAT_STATE"

# ---------- 2 UFW active / 异常输出 ----------
new_scenario
export FAKE_UFW_STATUS='Status: active\n'
export FAKE_UFW_NUMBERED='Status: active\n\n     To                         Action      From\n     --                         ------      ----\n[ 1] 22/tcp                     ALLOW IN    Anywhere\n[ 2] 80/tcp                     ALLOW IN    Anywhere\n[10] 22/tcp (v6)                ALLOW IN    Anywhere (v6)\n'
export FAKE_UFW_VERBOSE='Status: active\nLogging: on (low)\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n'
detect_collect
assert_eq "UFW active" "ufw-active" "$D_FW"
assert_eq "UFW 规则条数" "3" "$D_FW_RULES"
assert_eq "UFW 默认入站 deny" "deny" "$D_FW_DEFAULT_IN"
assert_contains "现有防火墙规则触发保护" "$D_PROTECT_REASONS" "firewall-rules"
assert_eq "B五#4 detail内容([ 1]/[10]/(v6)不错位)" "22/tcp:ALLOW:Anywhere,80/tcp:ALLOW:Anywhere,22/tcp:ALLOW:Anywhere (v6)" "$D_FW_RULE_DETAIL"

new_scenario
export FAKE_UFW_STATUS='Status: active\n'
export FAKE_UFW_NUMBERED='Status: active\n'
export FAKE_UFW_VERBOSE='Status: active\nDefault: allow (incoming), allow (outgoing)\n'
detect_collect
assert_eq "UFW active 无规则" "0" "$D_FW_RULES"
assert_eq "UFW 默认入站 allow" "allow" "$D_FW_DEFAULT_IN"
assert_eq "无规则不触发保护" "no" "$D_PROTECT_MODE"

new_scenario
export FAKE_UFW_STATUS='ERROR: something broke\n'
detect_collect
assert_eq "UFW 输出异常写 ufw-unknown" "ufw-unknown" "$D_FW"
assert_eq "UFW 异常规则 unknown" "unknown" "$D_FW_RULES"

new_scenario
export FAKE_UFW_RC=1
detect_collect
assert_eq "UFW 命令失败写 ufw-unknown" "ufw-unknown" "$D_FW"

# B五#4 真机 numbered 原始形态：[ 1] 编号、(OpenSSH) 括号应用名、
# (v6) 目标与来源、LIMIT/DENY、来源限定、OUT 不算入站明细
new_scenario
export FAKE_UFW_STATUS='Status: active\n'
export FAKE_UFW_NUMBERED='Status: active\n\n     To                         Action      From\n     --                         ------      ----\n[ 1] 22/tcp (OpenSSH)           ALLOW IN    Anywhere\n[ 2] 22/tcp (v6)                ALLOW IN    Anywhere (v6)\n[ 3] OpenSSH                    LIMIT IN    Anywhere\n[10] 8080/tcp                   DENY IN     203.0.113.0/24\n[11] 53/udp                     ALLOW OUT   Anywhere\n[12] 443/tcp                    ALLOW IN    Anywhere # https\n'
export FAKE_UFW_VERBOSE='Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n'
detect_collect
assert_eq "B五#4 detail剥编号/括号/定位动作来源" "22/tcp:ALLOW:Anywhere,22/tcp:ALLOW:Anywhere (v6),OpenSSH:LIMIT:Anywhere,8080/tcp:DENY:203.0.113.0/24,443/tcp:ALLOW:Anywhere" "$D_FW_RULE_DETAIL"
assert_eq "B五#4 规则条数仍数全部编号行" "6" "$D_FW_RULES"

# ---------- 3 nft / iptables 真读规则集 ----------
NFT_RULES='table inet filter {\n\tchain input {\n\t\ttype filter hook input priority filter; policy drop;\n\t\tct state established,related accept\n\t\ttcp dport 22 accept\n\t}\n}\n'
new_scenario; rm -f "$FAKEBIN/ufw"
export FAKE_NFT_OUT="$NFT_RULES"
detect_collect
assert_eq "nft 有规则写 nftables" "nftables" "$D_FW"
assert_eq "nft 规则条数" "2" "$D_FW_RULES"
assert_eq "nft 默认入站 deny" "deny" "$D_FW_DEFAULT_IN"

new_scenario; rm -f "$FAKEBIN/ufw"
export FAKE_IPTABLES_OUT='-P INPUT DROP\n-P FORWARD DROP\n-P OUTPUT ACCEPT\n-A INPUT -m conntrack --ctstate ESTABLISHED -j ACCEPT\n-A INPUT -p tcp --dport 22 -j ACCEPT\n'
detect_collect
assert_eq "iptables 有规则" "iptables" "$D_FW"
assert_eq "iptables 规则条数只数 -A" "2" "$D_FW_RULES"
assert_eq "iptables 默认入站 deny" "deny" "$D_FW_DEFAULT_IN"

new_scenario; rm -f "$FAKEBIN/ufw"
export FAKE_NFT_RC=1
detect_collect
assert_eq "nft 读不到不下结论" "unknown" "$D_FW"
assert_eq "nft 读不到规则 unknown" "unknown" "$D_FW_RULES"

new_scenario; rm -f "$FAKEBIN/ufw"
detect_collect
assert_eq "nft/iptables 都空写 none-detected" "none-detected" "$D_FW"
assert_eq "空规则集条数 0" "0" "$D_FW_RULES"
assert_eq "空规则集默认入站 allow" "allow" "$D_FW_DEFAULT_IN"

new_scenario
export FAKE_NFT_OUT="$NFT_RULES"
detect_collect
assert_eq "UFW 未启用但 nft 有规则以 nft 为准" "nftables" "$D_FW"
assert_eq "nft 规则触发保护" "yes" "$D_PROTECT_MODE"

# ---------- 4 SSH 四类证据组合与冲突 ----------
new_scenario; export FAKE_SS_TCP="$SS_HEADER"; detect_collect
assert_eq "只有 sshd -T 是 partial" "22/partial" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"

new_scenario; export FAKE_SSHD_RC=1; detect_collect
assert_eq "只有 ss 监听是 partial" "22/partial" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "读不到 sshd -T 密码 unknown" "unknown" "$D_SSH_PASSWORD"

new_scenario; export FAKE_SSHD_RC=1 FAKE_SS_TCP="$SS_HEADER"
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 2222'
detect_collect
assert_eq "只有会话证据是 partial" "2222/partial" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "会话端口" "2222" "$D_SSH_SESSION_PORT"

new_scenario; export FAKE_SS_TCP="$SS_HEADER" FAKE_SSH_SOCKET_STATE=active
export FAKE_SSHD_T='port 2222\npasswordauthentication no\npubkeyauthentication yes\n'
export FAKE_SOCKET_LISTEN='0.0.0.0:2222 (Stream)\n[::]:2222 (Stream)\n'
detect_collect
assert_eq "配置+socket 一致 confirmed" "2222/confirmed" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "socket 启用写 yes" "yes" "$D_SSH_SOCKET"

new_scenario; export FAKE_SSHD_RC=1 FAKE_SS_TCP="$SS_HEADER"
export FAKE_SOCKET_LISTEN='0.0.0.0:22 (Stream)\n'
detect_collect
assert_eq "socket 未启用 Listen 不算证据" "unknown/unknown" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "socket 未启用写 no" "no" "$D_SSH_SOCKET"

new_scenario
export FAKE_SSHD_T='port 2222\npasswordauthentication yes\npubkeyauthentication yes\n'
detect_collect
assert_eq "配置与监听冲突 unknown" "unknown/unknown" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"

new_scenario; export FAKE_SSHD_RC=1 FAKE_SS_TCP="$SS_HEADER"; detect_collect
assert_eq "无证据绝不猜 22" "unknown/unknown" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"

new_scenario
export FAKE_SSHD_T='port 22\nport 2222\npasswordauthentication yes\npubkeyauthentication yes\n'
detect_collect
assert_eq "双端口取并集 confirmed" "22,2222/confirmed" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"

new_scenario
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 2222'
detect_collect
# SSH_CONNECTION 是建连时的历史证据：旧窗口会话端口与当前配置+监听
# 不一致时不得否决当前一致证据，也不得把历史端口并入当前端口集。
assert_eq "历史会话不否决配置+监听一致" "22/confirmed" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "历史会话端口仍保留" "2222" "$D_SSH_SESSION_PORT"

# 实测回归：改端口 22->30069 并关旧 22 后，旧窗口会话服务端端口仍是 22，
# 配置与实际监听已一致为 30069，必须 confirmed（否则 Fail2ban 被误阻断）
new_scenario
export FAKE_SSHD_T='port 30069\npasswordauthentication yes\npubkeyauthentication yes\n'
export FAKE_SS_TCP="${SS_HEADER}LISTEN 0 128 0.0.0.0:30069 0.0.0.0:* users:((\"sshd\",pid=100,fd=3))\n"
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 22'
detect_collect
assert_eq "改端口后旧会话不否决新端口" "30069/confirmed" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "改端口后旧会话端口保留 22" "22" "$D_SSH_SESSION_PORT"

new_scenario
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 22'
detect_collect
assert_eq "配置+监听+会话一致 confirmed" "22/confirmed" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "一致时会话端口保留" "22" "$D_SSH_SESSION_PORT"

# socket 模式：Listen+实际监听=30069，sshd -T 默认 22 按 socket 例外排除，
# 旧会话 22 同样不得否决
new_scenario
export FAKE_SSH_SOCKET_STATE=active FAKE_SSH_SOCKET_ENABLED=enabled FAKE_SSH_SERVICE_ENABLED=disabled
export FAKE_SOCKET_LISTEN='[::]:30069 (Stream)\n'
export FAKE_SSHD_T='port 22\npasswordauthentication yes\npubkeyauthentication yes\n'
export FAKE_SS_TCP="${SS_HEADER}LISTEN 0 8192 *:30069 *:* users:((\"systemd\",pid=1,fd=77))\n"
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 22'
detect_collect
assert_eq "socket Listen+实际监听不被旧会话否决" "30069/confirmed" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "socket 模式旧会话端口保留 22" "22" "$D_SSH_SESSION_PORT"

# 配置与实际监听真冲突：会话无论站哪边都不能救回，仍 unknown
new_scenario
export FAKE_SSHD_T='port 2222\npasswordauthentication yes\npubkeyauthentication yes\n'
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 2222'
detect_collect
assert_eq "配置监听真冲突会话站配置侧仍 unknown" "unknown/unknown" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "真冲突时会话端口保留" "2222" "$D_SSH_SESSION_PORT"
new_scenario
export FAKE_SSHD_T='port 2222\npasswordauthentication yes\npubkeyauthentication yes\n'
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 22'
detect_collect
assert_eq "配置监听真冲突会话站监听侧仍 unknown" "unknown/unknown" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"

# 单类当前证据 + 会话佐证的置信度：历史会话证明不了当前仍在监听，
# config / socket Listen 单类即使与会话一致也保持 partial；
# 只有 ss 实际监听（本身证明当前在听）+ 会话交集才升 confirmed。
new_scenario; export FAKE_SS_TCP="$SS_HEADER"
export FAKE_SSHD_T='port 2222\npasswordauthentication yes\npubkeyauthentication yes\n'
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 2222'
detect_collect
assert_eq "config 单类+会话一致仍 partial" "2222/partial" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"

new_scenario; export FAKE_SS_TCP="$SS_HEADER"
export FAKE_SSHD_T='port 30069\npasswordauthentication yes\npubkeyauthentication yes\n'
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 22'
detect_collect
assert_eq "config 单类+旧会话不一致 partial 不并入旧端口" "30069/partial" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "config 单类时旧会话端口保留" "22" "$D_SSH_SESSION_PORT"

new_scenario; export FAKE_SSHD_RC=1
export FAKE_SS_TCP="${SS_HEADER}LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:((\"sshd\",pid=100,fd=3))\n"
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 2222'
detect_collect
assert_eq "实际监听单类+会话交集 confirmed" "2222/confirmed" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"

new_scenario; export FAKE_SSHD_RC=1
export FAKE_SS_TCP="${SS_HEADER}LISTEN 0 128 0.0.0.0:30069 0.0.0.0:* users:((\"sshd\",pid=100,fd=3))\n"
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 22'
detect_collect
assert_eq "实际监听单类+旧会话不一致 partial" "30069/partial" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"

new_scenario; export FAKE_SSHD_RC=1 FAKE_SS_TCP="$SS_HEADER"
export FAKE_SSH_SOCKET_STATE=active FAKE_SSH_SOCKET_ENABLED=enabled FAKE_SSH_SERVICE_ENABLED=disabled
export FAKE_SOCKET_LISTEN='[::]:2222 (Stream)\n'
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 2222'
detect_collect
assert_eq "socket Listen 单类+会话一致仍 partial" "2222/partial" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"

# ---------- 5 IPv6 分开判 ----------
new_scenario
export FAKE_IP6_ADDR='1: lo: <LOOPBACK,UP> mtu 65536\n    inet6 ::1/128 scope host\n2: eth0: <BROADCAST,UP> mtu 1500\n    inet6 fe80::1/64 scope link\n'
export FAKE_IP6_ROUTE=''
detect_collect
assert_eq "只有链路本地不算 global" "no" "$D_IPV6_GLOBAL"
assert_eq "无全局地址兼容字段 no" "no" "$D_IPV6"
assert_eq "无默认路由" "no" "$D_IPV6_ROUTE"

new_scenario; export FAKE_IP6_ROUTE=''; detect_collect
assert_eq "有全局地址没路由分开写" "yes/no/yes" "$D_IPV6_GLOBAL/$D_IPV6_ROUTE/$D_IPV6"

new_scenario; export FAKE_IP_RC=1; detect_collect
assert_eq "ip 命令失败 IPv6 unknown" "unknown/unknown/unknown" "$D_IPV6/$D_IPV6_GLOBAL/$D_IPV6_ROUTE"

# ---------- 6 保护模式证据扩展 ----------
new_scenario
export FAKE_SS_TCP="${SS_HEADER}LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:((\"sshd\",pid=100,fd=3))\nLISTEN 0 511 0.0.0.0:80 0.0.0.0:*\nLISTEN 0 511 0.0.0.0:9000 0.0.0.0:*\n"
export FAKE_SS_UDP="${SS_HEADER}UNCONN 0 0 127.0.0.53:53 0.0.0.0:*\n"
detect_collect
assert_eq "未知监听只报 9000" "9000" "$D_UNKNOWN_LISTENERS"
assert_contains "未知监听触发保护" "$D_PROTECT_REASONS" "unknown-listeners"
assert_contains "监听详情含 udp 53" "$D_LISTENER_DETAIL" "udp 127.0.0.53:53 unknown"
assert_eq "TCP 监听端口列表" "22,80,9000" "$D_LISTENERS"

new_scenario; add_fake docker
export FAKE_DOCKER_PS='0.0.0.0:8080->80/tcp, :::8080->80/tcp\n127.0.0.1:9000->9000/tcp, 443/tcp\n'
detect_collect
assert_eq "Docker 发布端口解析" "0.0.0.0:8080,127.0.0.1:9000,[::]:8080" "$D_DOCKER_PUBLISHED"
assert_contains "容器发布触发保护" "$D_PROTECT_REASONS" "docker-published"
assert_contains "装了 Docker 触发保护" "$D_PROTECT_REASONS" "has-docker"

new_scenario; add_fake docker; detect_collect
assert_eq "docker 在但无发布写 none" "none" "$D_DOCKER_PUBLISHED"

new_scenario; add_fake docker; export FAKE_DOCKER_RC=1; detect_collect
assert_eq "docker 查不到写 unknown" "unknown" "$D_DOCKER_PUBLISHED"
assert_not_contains "查不到不冒充发布端口" "$D_PROTECT_REASONS" "docker-published"

new_scenario; add_fake nginx; detect_collect
assert_contains "Nginx 触发保护" "$D_PROTECT_REASONS" "has-nginx"

new_scenario
export FAKE_RUNNING_SERVICES='xray.service loaded active running Xray\nssh.service loaded active running OpenBSD Secure Shell server\n'
detect_collect
assert_contains "非系统服务触发保护" "$D_PROTECT_REASONS" "non-system-service"

new_scenario
export FAKE_RUNNING_SERVICES='ssh.service loaded active running OpenBSD Secure Shell server\ncron.service loaded active running Regular background program processing daemon\n'
detect_collect
assert_eq "只有系统服务不触发保护" "no" "$D_PROTECT_MODE"

# ---------- 7 其余新字段 ----------
new_scenario; export FAKE_UID=1000; detect_collect
assert_eq "非 root" "no" "$D_IS_ROOT"

new_scenario; export FAKE_FUSER_RC=0; detect_collect
assert_eq "apt 锁被占" "yes" "$D_APT_BUSY"

new_scenario; export FAKE_PKG_INSTALLED='vim ca-certificates gnupg'; detect_collect
# 只报极简五件的缺失；已装的 vim/gnupg 是全能包，不抵极简缺失
assert_eq "缺失极简基础包" "sudo,curl,wget,ufw" "$D_PKG_MISSING"
assert_eq "极简包清单" "sudo curl wget ca-certificates ufw" "${VPSDAZI_BASE_PACKAGES[*]}"
assert_eq "全能包多装清单" "nano vim git htop tmux screen unzip tar lsof jq python3 mtr-tiny gnupg bind9-dnsutils bc netcat-openbsd iproute2" "${VPSDAZI_OPTIONAL_PACKAGES[*]}"
case " ${VPSDAZI_BASE_PACKAGES[*]} ${VPSDAZI_OPTIONAL_PACKAGES[*]} " in
  *" python3-pip "*|*" python3-venv "*) bad "全能包不装 pip/venv" ;;
  *) ok "全能包不装 pip/venv（python3 只装本体）" ;;
esac
# 主机名回环绑定检测：没绑写 no、127.0.1.1 绑好写 yes、读不到写 unknown 不猜
new_scenario
printf 'myvps\n' > "$SYSROOT/etc/hostname"
printf '127.0.0.1 localhost\n' > "$SYSROOT/etc/hosts"
detect_collect
assert_eq "主机名未绑定回环" "myvps/no" "$D_HOSTNAME/$D_HOSTNAME_IN_HOSTS"
printf '127.0.0.1 localhost\n127.0.1.1 myvps\n' > "$SYSROOT/etc/hosts"
detect_collect
assert_eq "主机名已绑定回环" "myvps/yes" "$D_HOSTNAME/$D_HOSTNAME_IN_HOSTS"
printf '# 127.0.1.1 myvps\n127.0.0.1 localhost\n' > "$SYSROOT/etc/hosts"
detect_collect
assert_eq "主机名注释行不算绑定" "no" "$D_HOSTNAME_IN_HOSTS"

new_scenario; export FAKE_FAIL2BAN_STATE=active FAKE_FAIL2BAN_LOADSTATE=loaded; detect_collect
assert_eq "fail2ban active" "active" "$D_FAIL2BAN"
export FAKE_FAIL2BAN_STATE=inactive; detect_collect
assert_eq "fail2ban inactive" "inactive" "$D_FAIL2BAN"

new_scenario; export FAKE_SYSCTL_AVAIL='reno cubic'; detect_collect
assert_eq "bbr 不可用" "no" "$D_BBR_AVAILABLE"

new_scenario
mkdir -p "$SYSROOT/etc/systemd/journald.conf.d"
printf '[Journal]\nSystemMaxUse=128M\n' > "$SYSROOT/etc/systemd/journald.conf.d/99-test.conf"
detect_collect
assert_eq "journal 限额读 drop-in" "128M" "$D_JOURNAL_LIMIT"

new_scenario; export FAKE_TIMESYNCD_STATE=inactive FAKE_CHRONY_STATE=active; detect_collect
assert_eq "时间同步 chrony" "chrony" "$D_TIMESYNC_SERVICE"
export FAKE_CHRONY_STATE=inactive; detect_collect
assert_eq "时间同步无服务" "none" "$D_TIMESYNC_SERVICE"
export FAKE_SYSTEMCTL_RC=1; detect_collect
assert_eq "systemctl 读不到时间同步 unknown" "unknown" "$D_TIMESYNC_SERVICE"
assert_eq "systemctl 读不到 socket unknown" "unknown" "$D_SSH_SOCKET"

new_scenario
printf 'Filename Type Size Used Priority\n/swapfile file 1048572 0 -2\n' > "$SYSROOT/proc/swaps"
detect_collect
assert_eq "swap 文件形态" "file" "$D_SWAP_DETAIL"
printf 'Filename Type Size Used Priority\n/dev/zram0 partition 1048572 0 100\n' > "$SYSROOT/proc/swaps"
detect_collect
assert_eq "zram 形态" "zram/yes" "$D_SWAP_DETAIL/$D_ZRAM"
printf 'Filename Type Size Used Priority\n/swapfile file 1048572 0 -2\n/dev/vda2 partition 1048572 0 -3\n' > "$SYSROOT/proc/swaps"
detect_collect
assert_eq "swap 混合形态" "mixed" "$D_SWAP_DETAIL"

new_scenario; export FAKE_CLOUD_INIT_OUT='status: running\n'; detect_collect
assert_eq "cloud-init 运行中" "yes/yes" "$D_CLOUD_INIT/$D_CLOUD_INIT_RUNNING"
assert_eq "cloud-init 运行中仍不当配置来源" "unknown" "$D_CONFIG_SOURCE"

new_scenario; export FAKE_STATE_RECORDS=1; detect_collect
assert_eq "有搭子记录配置来源 vpsdazi" "vpsdazi" "$D_CONFIG_SOURCE"

new_scenario
unset -f state_has_records
printf '2026-12-12|test|init|done\n' > "$VPSDAZI_STATE_DIR/history.log"
detect_collect
assert_eq "无 state 函数时看状态目录记录" "vpsdazi" "$D_CONFIG_SOURCE"
rm -f "$VPSDAZI_STATE_DIR/history.log"
detect_collect
assert_eq "无记录配置来源 unknown" "unknown" "$D_CONFIG_SOURCE"
# shellcheck disable=SC2317
state_has_records() { [ "${FAKE_STATE_RECORDS:-0}" = "1" ]; }

# ---------- 8 fixture 三场景 ----------
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"; detect_collect
assert_eq "fixture 新机 UFW" "ufw-inactive/0" "$D_FW/$D_FW_RULES"
assert_eq "fixture 新机 SSH" "22/confirmed/22/no" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE/$D_SSH_SESSION_PORT/$D_SSH_SOCKET"
assert_eq "fixture 新机 IPv6" "yes/yes/yes" "$D_IPV6/$D_IPV6_GLOBAL/$D_IPV6_ROUTE"
assert_eq "fixture 新机保护" "no/none" "$D_PROTECT_MODE/$D_PROTECT_REASONS"
assert_eq "fixture 新机 cloud-init" "yes/no/unknown" "$D_CLOUD_INIT/$D_CLOUD_INIT_RUNNING/$D_CONFIG_SOURCE"
assert_eq "fixture 新机缺极简包" "curl,wget,ufw" "$D_PKG_MISSING"
assert_eq "fixture 新机其余字段" "yes/yes/none/no/absent/yes/32/unset/systemd-timesyncd/none" \
  "$D_IS_ROOT/$D_HAS_SUDO/$D_DOCKER_PUBLISHED/$D_APT_BUSY/$D_FAIL2BAN/$D_BBR_AVAILABLE/$D_DISK_FREE_GB/$D_JOURNAL_LIMIT/$D_TIMESYNC_SERVICE/$D_SWAP_DETAIL"
assert_contains "fixture 新机监听详情" "$D_LISTENER_DETAIL" "tcp [::]:22 sshd"
assert_eq "fixture 新机 NAT 推导 none" "none" "$D_NAT_STATE"

export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/ubuntu-old"; detect_collect
assert_eq "fixture 旧机防火墙" "iptables/12/deny" "$D_FW/$D_FW_RULES/$D_FW_DEFAULT_IN"
assert_eq "fixture 旧机 SSH" "2222/confirmed/yes" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE/$D_SSH_SOCKET"
assert_eq "fixture 旧机 IPv6" "no/no/no" "$D_IPV6/$D_IPV6_GLOBAL/$D_IPV6_ROUTE"
assert_eq "fixture 旧机保护" "yes" "$D_PROTECT_MODE"
assert_contains "fixture 旧机保护原因" "$D_PROTECT_REASONS" "docker-published"
assert_eq "fixture 旧机 fail2ban" "active" "$D_FAIL2BAN"
assert_eq "fixture Ubuntu 22.04 支持等级" "supported" "$(detect_support_level)"
D_OS_ID=ubuntu; D_OS_VERSION=24.04
assert_eq "Ubuntu 24.04 支持等级" "supported" "$(detect_support_level)"
D_OS_VERSION=20.04
assert_eq "Ubuntu 全版本可用" "supported" "$(detect_support_level)"
D_OS_ID=debian; D_OS_VERSION=9
assert_eq "Debian 9 全版本可用" "supported" "$(detect_support_level)"
D_OS_ID=linuxmint; D_OS_ID_LIKE="ubuntu debian"
assert_eq "衍生版放行标注" "supported-derivative" "$(detect_support_level)"
D_OS_ID_LIKE=unknown

export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/unknown-business"; detect_collect
assert_eq "fixture 未知业务 SSH 不猜" "unknown/unknown" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "fixture 未知业务防火墙" "nftables/25/deny" "$D_FW/$D_FW_RULES/$D_FW_DEFAULT_IN"
assert_eq "fixture 未知业务 IPv6 有址无路由" "yes/yes/no" "$D_IPV6/$D_IPV6_GLOBAL/$D_IPV6_ROUTE"
assert_eq "fixture 未知业务未知监听" "8080" "$D_UNKNOWN_LISTENERS"
assert_eq "fixture 未知业务保护" "yes" "$D_PROTECT_MODE"
assert_eq "fixture 未知业务配置来源" "unknown" "$D_CONFIG_SOURCE"
assert_eq "fixture 未知业务 swap" "file" "$D_SWAP_DETAIL"
assert_eq "fixture 未知业务 NAT 推导 unknown" "unknown" "$D_NAT_STATE"

# ---------- 9 fixture 缺键默认值 / 旧键兼容 ----------
new_scenario
mkdir -p "$TMP/mini-fixture"
printf 'debian\n' > "$TMP/mini-fixture/os_id"
printf '12\n' > "$TMP/mini-fixture/os_version"
printf '2222\n' > "$TMP/mini-fixture/ssh_ports"
printf 'yes\n' > "$TMP/mini-fixture/ipv6"
printf 'cloud-init\n' > "$TMP/mini-fixture/config_source"
export VPSDAZI_FIXTURE_DIR="$TMP/mini-fixture"; detect_collect
assert_eq "缺键不报错且给默认值" "unknown/unknown/unknown" "$D_FW_RULES/$D_PKG_MISSING/$D_FAIL2BAN"
assert_eq "旧 fixture 有端口推导 partial" "2222/partial" "$D_SSH_PORTS/$D_SSH_PORTS_CONFIDENCE"
assert_eq "旧 ipv6 推导 global" "yes/yes" "$D_IPV6/$D_IPV6_GLOBAL"
assert_eq "旧 config_source=cloud-init 归一" "yes/unknown" "$D_CLOUD_INIT/$D_CONFIG_SOURCE"
assert_eq "缺键证据不完整保护 unknown（不当空机器）" "unknown" "$D_PROTECT_MODE"
assert_eq "缺 docker_published 键默认 unknown" "unknown" "$D_DOCKER_PUBLISHED"
unset VPSDAZI_FIXTURE_DIR


# shellcheck disable=SC2015,SC2181
# --- 3.0.1 回归：监听 TCP+UDP 非回环 / Match 跨文件 ---
detect_parse_listeners 'tcp LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))
tcp LISTEN 0 4096 127.0.0.1:8080 0.0.0.0:* users:(("x",pid=2,fd=3))' tcp
assert_eq "回环监听不进非回环集" " 22" "$_detect_listener_nonloop_ports"
detect_parse_listeners 'udp UNCONN 0 0 0.0.0.0:53 0.0.0.0:* users:(("named",pid=3,fd=3))' udp
assert_eq "UDP公网监听计入" " 53" "$_detect_listener_nonloop_ports"


# shellcheck disable=SC2015,SC2181
# --- 第二批：NAT Docker误报 / Provides精确 / OOM关键词 ---
printf 'table inet filter {\n chain DOCKER {\n  type nat hook prerouting priority -100; policy accept;\n  iifname "docker0" masquerade\n }\n chain input {\n  type filter hook input priority 0; policy drop;\n }\n}\n' | detect_nat_nft_parse; [ $? -ne 0 ] && ok "Docker nat链不误报NAT" || bad "Docker nat链不误报NAT"
printf 'table inet nat {\n chain postrouting {\n  type nat hook postrouting priority 100; policy accept;\n  oifname "eth0" masquerade\n }\n}\n' | detect_nat_nft_parse && ok "真masquerade判NAT" || bad "真masquerade判NAT"
printf 'bind9-dnsutils install ok installed dnsutils-extra, bind9-host\n' | detect_provides_match dnsutils; [ $? -ne 0 ] && ok "Provides子串不算" || bad "Provides子串不算"
printf 'bind9-dnsutils install ok installed dnsutils (= 1:9.18), bind9-host\n' | detect_provides_match dnsutils && ok "Provides带版本精确命中" || bad "Provides带版本精确命中"
out=$(printf 'memory cgroup out of memory: Killed process 1\ninvoked oom-killer\n' | detect_oom_parse | grep -c .)
assert_eq "OOM关键词扩展" "2" "$out"


# --- 4.0.0 深挖回归 ---
printf "ID='debian'\nPRETTY_NAME='Debian 13 (trixie)'\nVERSION_ID='13'\n" > "$SYSROOT/etc/os-release"
assert_eq "os-release单引号" "Debian 13 (trixie)" "$(detect_os_release_value "$SYSROOT/etc/os-release" PRETTY_NAME)"
assert_eq "os-release单引号ID" "debian" "$(detect_os_release_value "$SYSROOT/etc/os-release" ID)"
printf 'IPV6="no" # x\nIPV6 = yes\n' > "$SYSROOT/ufw-default"
assert_eq "IPV6引号空格最后胜出" "yes" "$(detect_ufw_ipv6_cfg "$SYSROOT/ufw-default")"
printf "IPV6='no'\n" > "$SYSROOT/ufw-default"
assert_eq "IPV6单引号no" "no" "$(detect_ufw_ipv6_cfg "$SYSROOT/ufw-default")"
detect_is_container_virt podman && ok "容器列表含podman" || bad "容器列表含podman"
detect_is_container_virt kvm && bad "kvm非容器" || ok "kvm非容器"
assert_eq "Swap下限512" "512" "$(detect_swap_reasonable_mb 442)"
assert_eq "Swap上限1024" "1024" "$(detect_swap_reasonable_mb 8192)"
detect_parse_listeners 'tcp LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3),("other",pid=2,fd=4))' tcp
assert_contains "ss进程名取第一个不贪婪" "$_detect_listener_detail" "sshd"
# docker 范围标注（假 docker 输出范围）
mkdir -p "$SYSROOT/etc/systemd/journald.conf.d" "$SYSROOT/run/systemd/journald.conf.d"
printf '[Journal]\nSystemMaxUse=1G\n' > "$SYSROOT/etc/systemd/journald.conf"
printf '[Journal]\nSystemMaxUse=128M\n' > "$SYSROOT/etc/systemd/journald.conf.d/10-a.conf"
printf '[Journal]\nSystemMaxUse=256M\n' > "$SYSROOT/run/systemd/journald.conf.d/20-b.conf"
detect_collect
assert_eq "journal全来源后序覆盖" "256M" "$D_JOURNAL_LIMIT"
printf '[Journal]\nSystemMaxUse=\n' > "$SYSROOT/etc/systemd/journald.conf.d/99-z.conf"
detect_collect
assert_eq "journal空赋值重置" "unset" "$D_JOURNAL_LIMIT"

echo ""

# B1 socket 模式：Listen+实际监听为主证据，sshd -T Port 不一致不判 unknown
new_scenario
export FAKE_SSH_SOCKET_STATE=active FAKE_SSH_SOCKET_ENABLED=enabled FAKE_SSH_SERVICE_ENABLED=disabled
export FAKE_SOCKET_LISTEN='[::]:2222 (Stream)\n'
export FAKE_SSHD_T='port 22\npasswordauthentication yes\npubkeyauthentication yes\n'
export FAKE_SS_TCP='State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\nLISTEN 0 8192 *:2222 *:* users:(("systemd",pid=1,fd=77))\n'
detect_collect
assert_eq "B1 socket Listen为主证据端口" "2222" "$D_SSH_PORTS"
assert_eq "B1 socket模式识别" "yes" "$D_SSH_SOCKET"
# B1 socket 已激活 service 后 socket inactive：enabled 口径仍认 socket 模式
new_scenario
export FAKE_SSH_SOCKET_STATE=inactive FAKE_SSH_SOCKET_ENABLED=enabled
export FAKE_SSH_SERVICE_ENABLED=disabled FAKE_SSH_SERVICE_STATE=active
export FAKE_SOCKET_LISTEN='[::]:2222 (Stream)\n'
export FAKE_SSHD_T='port 22\npasswordauthentication yes\npubkeyauthentication yes\n'
export FAKE_SS_TCP='State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\nLISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:(("sshd",pid=100,fd=3))\n'
detect_collect
assert_eq "B1 socket激活后仍认socket模式" "yes" "$D_SSH_SOCKET"
assert_eq "B1 socket激活后端口以Listen/监听为准" "2222" "$D_SSH_PORTS"


# 5.2.0 Accepted 记录解析：账户/来源/客户端端口全匹配才认，取最后一条
assert_eq "Accepted publickey 全匹配" "publickey" "$(printf 'Dec 14 20:00:00 h sshd[1]: Accepted publickey for root from 203.0.113.7 port 51000 ssh2\n' | detect_ssh_accepted_method_parse root 203.0.113.7 51000)"
assert_eq "Accepted 密码会话" "password" "$(printf 'Dec 14 20:00:00 h sshd[1]: Accepted password for root from 203.0.113.7 port 51000 ssh2\n' | detect_ssh_accepted_method_parse root 203.0.113.7 51000)"
assert_eq "Accepted keyboard-interactive 按密码类" "password" "$(printf 'Dec 14 20:00:00 h sshd[1]: Accepted keyboard-interactive/pam for root from 203.0.113.7 port 51000 ssh2\n' | detect_ssh_accepted_method_parse root 203.0.113.7 51000)"
assert_eq "Accepted 端口不匹配 unknown" "unknown" "$(printf 'Dec 14 20:00:00 h sshd[1]: Accepted publickey for root from 203.0.113.7 port 51001 ssh2\n' | detect_ssh_accepted_method_parse root 203.0.113.7 51000)"
assert_eq "Accepted 账户不匹配 unknown" "unknown" "$(printf 'Dec 14 20:00:00 h sshd[1]: Accepted publickey for alice from 203.0.113.7 port 51000 ssh2\n' | detect_ssh_accepted_method_parse root 203.0.113.7 51000)"
assert_eq "Accepted 来源不匹配 unknown" "unknown" "$(printf 'Dec 14 20:00:00 h sshd[1]: Accepted publickey for root from 203.0.113.8 port 51000 ssh2\n' | detect_ssh_accepted_method_parse root 203.0.113.7 51000)"
assert_eq "Accepted 取最后一条" "password" "$(printf 'Dec 14 20:00:00 h sshd[1]: Accepted publickey for root from 203.0.113.7 port 51000 ssh2\nDec 14 20:01:00 h sshd[2]: Accepted password for root from 203.0.113.7 port 51000 ssh2\n' | detect_ssh_accepted_method_parse root 203.0.113.7 51000)"
assert_eq "Accepted ::ffff 前缀归一" "publickey" "$(printf 'Dec 14 20:00:00 h sshd[1]: Accepted publickey for root from ::ffff:203.0.113.7 port 51000 ssh2\n' | detect_ssh_accepted_method_parse root 203.0.113.7 51000)"
assert_eq "Accepted 无记录 unknown" "unknown" "$(printf 'Dec 14 20:00:00 h sshd[1]: Failed password for root from 203.0.113.7 port 51000 ssh2\n' | detect_ssh_accepted_method_parse root 203.0.113.7 51000)"


# ---------- 5.2.0 云厂商识别与安全组指引 ----------
new_scenario
mkdir -p "$SYSROOT/sys/class/dmi/id"
printf 'Alibaba Cloud\n' > "$SYSROOT/sys/class/dmi/id/sys_vendor"
printf 'Alibaba Cloud ECS\n' > "$SYSROOT/sys/class/dmi/id/product_name"
assert_eq "云厂商 阿里云 DMI" "aliyun" "$(detect_cloud_provider)"
printf 'Tencent Cloud\n' > "$SYSROOT/sys/class/dmi/id/sys_vendor"
printf 'CVM\n' > "$SYSROOT/sys/class/dmi/id/product_name"
assert_eq "云厂商 腾讯云 DMI" "tencent" "$(detect_cloud_provider)"
printf 'OracleCloud.com\n' > "$SYSROOT/sys/class/dmi/id/sys_vendor"
printf 'VM.Standard\n' > "$SYSROOT/sys/class/dmi/id/product_name"
assert_eq "云厂商 甲骨文 DMI" "oracle" "$(detect_cloud_provider)"
printf 'Amazon EC2\n' > "$SYSROOT/sys/class/dmi/id/sys_vendor"
printf 't3.micro\n' > "$SYSROOT/sys/class/dmi/id/product_name"
assert_eq "云厂商 AWS DMI 不猜 Lightsail" "aws" "$(detect_cloud_provider)"
mkdir -p "$SYSROOT/run/cloud-init"
printf 'datasource: lightsail\n' > "$SYSROOT/run/cloud-init/cloud.cfg"
assert_eq "云厂商 Lightsail 本地元数据明确才报" "aws-lightsail" "$(detect_cloud_provider)"
rm -f "$SYSROOT/run/cloud-init/cloud.cfg"
printf 'QEMU\n' > "$SYSROOT/sys/class/dmi/id/sys_vendor"
printf 'Standard PC\n' > "$SYSROOT/sys/class/dmi/id/product_name"
assert_eq "云厂商 无特征 unknown 不猜" "unknown" "$(detect_cloud_provider)"
detect_collect
assert_eq "云厂商 collect 写入 D_CLOUD_PROVIDER" "unknown" "$D_CLOUD_PROVIDER"
guide=$(detect_cloud_security_group_guide aliyun 2718)
assert_contains "安全组指引 阿里云路径" "$guide" "云服务器 ECS"
assert_contains "安全组指引 写清端口" "$guide" "2718"
assert_contains "安全组指引 成功标准" "$guide" "算放行成功"
assert_contains "安全组指引 回来按什么" "$guide" "输入 y"
guide=$(detect_cloud_security_group_guide aws-lightsail 2718)
assert_contains "安全组指引 Lightsail Networking" "$guide" "Networking"
guide=$(detect_cloud_security_group_guide unknown 2718)
assert_contains "安全组指引 unknown 不装懂" "$guide" "没认出是哪家云"
warn=$(detect_cloud_web_ssh_warning aws-lightsail 2718)
assert_contains "Lightsail 网页SSH依赖22强提醒" "$warn" "固定连 22 端口"
warn=$(detect_cloud_web_ssh_warning aws 2718)
assert_contains "AWS 网页SSH提醒核对 Lightsail" "$warn" "Lightsail"
if detect_cloud_web_ssh_warning aliyun 2718 >/dev/null; then bad "非 Lightsail 不刷网页SSH警告"; else ok "非 Lightsail 不刷网页SSH警告"; fi
# fixture 云厂商
mkdir -p "$TMP/fixture-cloud"; printf 'tencent\n' > "$TMP/fixture-cloud/cloud_provider"
export VPSDAZI_FIXTURE_DIR="$TMP/fixture-cloud"; detect_collect
assert_eq "fixture cloud_provider" "tencent" "$D_CLOUD_PROVIDER"
unset VPSDAZI_FIXTURE_DIR

# ---------- 5.2.0 SSH 最终生效配置 ----------
new_scenario
mkdir -p "$SYSROOT/etc/ssh/sshd_config.d"
printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 2718\n' > "$SYSROOT/etc/ssh/sshd_config"
export FAKE_SSHD_T='port 2718\npasswordauthentication no\nkbdinteractiveauthentication no\npubkeyauthentication yes\npermitrootlogin prohibit-password\n'
out=$(detect_ssh_effective)
assert_contains "SSH生效 密码关" "$out" "password=no"
assert_contains "SSH生效 密码登录总判定关" "$out" "password_login=no"
assert_contains "SSH生效 Include covered" "$out" "include=covered"
assert_contains "SSH生效 socket no" "$out" "socket=no"
export FAKE_SSHD_T='port 2718\npasswordauthentication no\nkbdinteractiveauthentication yes\npubkeyauthentication yes\n'
out=$(detect_ssh_effective)
assert_contains "SSH生效 kbd开=密码登录开" "$out" "password_login=yes"
printf 'Match User alice\n  PasswordAuthentication yes\n' > "$SYSROOT/etc/ssh/sshd_config.d/50-match.conf"
export FAKE_SSHD_T='port 2718\npasswordauthentication no\nkbdinteractiveauthentication no\npubkeyauthentication yes\n'
out=$(detect_ssh_effective)
assert_contains "SSH生效 Match无上下文认证 unknown" "$out" "password_login=unknown"
assert_contains "SSH生效 Match 标 yes" "$out" "match=yes"
out=$(detect_ssh_effective alice 203.0.113.7)
assert_contains "SSH生效 Match有上下文按 sshd -T -C" "$out" "password_login=no"
assert_contains "SSH生效 context 记录" "$out" "context=user=alice,addr=203.0.113.7"
rm -f "$SYSROOT/etc/ssh/sshd_config.d/50-match.conf"
printf 'Include /etc/ssh/extra/*.conf\nPort 2718\n' > "$SYSROOT/etc/ssh/sshd_config"
out=$(detect_ssh_effective)
assert_contains "SSH生效 Include指向别处标 outside" "$out" "include=outside"
export FAKE_SSH_SOCKET_STATE=active FAKE_SSH_SOCKET_ENABLED=enabled
out=$(detect_ssh_effective)
assert_contains "SSH生效 socket模式 yes" "$out" "socket=yes"
export FAKE_SSHD_RC=1
if detect_ssh_effective >/dev/null; then bad "SSH生效 sshd-T失败返回非0"; else ok "SSH生效 sshd-T失败返回非0"; fi
out=$(detect_ssh_effective || true)
assert_contains "SSH生效 失败全 unknown" "$out" "password_login=unknown"
export FAKE_SSHD_RC=0

# ---------- 5.2.0 术语一句话 ----------
assert_contains "术语 UFW" "$(detect_term_explain ufw)" "防火墙"
assert_contains "术语 安全组" "$(detect_term_explain security-group)" "云控制台"
assert_contains "术语 Fail2ban" "$(detect_term_explain fail2ban)" "防爆破"
if detect_term_explain no-such-term >/dev/null; then bad "术语 未知不打印返回非0"; else ok "术语 未知不打印返回非0"; fi

# 对抗审阅 P2-8 毒丸条目 / P2-5 on接口明细
new_scenario
export FAKE_UFW_STATUS='Status: active\n'
export FAKE_UFW_NUMBERED='Status: active\n\n[ 1] 22/tcp on eth0             ALLOW IN    Anywhere\n[ 2] 80,443/tcp                 ALLOW IN    Anywhere\n'
export FAKE_UFW_VERBOSE='Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n'
detect_collect
assert_eq "P2-8 on接口保留在明细" "22/tcp on eth0:ALLOW:Anywhere,80%2C443/tcp:ALLOW:Anywhere" "$D_FW_RULE_DETAIL"
new_scenario
export FAKE_STATE_RECORDS=1
export FAKE_UFW_STATUS='Status: active\n'
export FAKE_UFW_NUMBERED='Status: active\n\n[ 1] 22/tcp                     ALLOW IN    Anywhere\n[ 2] 80/tcp                     ALLOW IN    Anywhere\n[ 3] 443/tcp                    ALLOW IN    Anywhere\n[ 4] 25/tcp                     ALLOW OUT   Anywhere\n'
export FAKE_UFW_VERBOSE='Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n'
detect_collect
assert_contains "P2-8 OUT毒丸条目不冒充全自建" "$D_PROTECT_REASONS" "firewall-rules"
new_scenario
export FAKE_STATE_RECORDS=1
export FAKE_UFW_STATUS='Status: active\n'
export FAKE_UFW_NUMBERED='Status: active\n\n[ 1] 22/tcp                     ALLOW IN    Anywhere\n[ 2] 80/tcp                     ALLOW IN    Anywhere\n[ 3] 443/tcp                    ALLOW IN    Anywhere\n'
export FAKE_UFW_VERBOSE='Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n'
detect_collect
case "$D_PROTECT_REASONS" in *firewall-rules*) bad "P2-8 纯自建规则不触发防火墙保护" ;; *) ok "P2-8 纯自建规则不触发防火墙保护" ;; esac


# --- 7.0.1 A3/C8/C12/C7/C11 回归 ---
# A3+C8 drop-in 里再 Include 外部文件：全扫查到，认证降 unknown
new_scenario
mkdir -p "$SYSROOT/etc/ssh/sshd_config.d"
printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n' > "$SYSROOT/etc/ssh/sshd_config"
printf 'Include /etc/ssh/extra/*.conf\n' > "$SYSROOT/etc/ssh/sshd_config.d/50-extra.conf"
detect_collect
assert_eq "A3 drop-in外部Include标outside" "outside" "$D_SSH_INCLUDE_STATE"
assert_eq "A3 drop-in外部Include match unknown" "unknown" "$D_SSH_MATCH"
assert_eq "C8 外部Include密码降unknown" "unknown" "$D_SSH_PASSWORD"
assert_eq "C8 外部Include公钥降unknown" "unknown" "$D_SSH_PUBKEY"
out=$(detect_ssh_effective)
assert_contains "C8 effective外部Include标outside" "$out" "include=outside"
assert_contains "C8 effective外部Include认证unknown" "$out" "password_login=unknown"
assert_contains "C8 effective外部Include match unknown" "$out" "match=unknown"
# C8 主配置外部 Include 同样降级（有上下文时按 sshd -T -C 评估不降）
printf 'Include /etc/ssh/extra/*.conf\nPort 22\n' > "$SYSROOT/etc/ssh/sshd_config"
rm -f "$SYSROOT/etc/ssh/sshd_config.d/50-extra.conf"
out=$(detect_ssh_effective)
assert_contains "C8 主配置外部Include认证unknown" "$out" "password_login=unknown"
out=$(detect_ssh_effective alice 203.0.113.7)
assert_contains "C8 有上下文按连接评估" "$out" "password_login=yes"
# C12 nft 多表 policy：任一 drop 即 deny，全部 accept 才 allow，无 policy unknown
new_scenario; rm -f "$FAKEBIN/ufw"
export FAKE_NFT_OUT='table inet a {\n chain input {\n  type filter hook input priority 0; policy accept;\n  tcp dport 22 accept\n }\n}\ntable inet b {\n chain input {\n  type filter hook input priority 10; policy drop;\n  tcp dport 80 accept\n }\n}\n'
detect_collect
assert_eq "C12 nft多表任一drop判deny" "deny" "$D_FW_DEFAULT_IN"
new_scenario; rm -f "$FAKEBIN/ufw"
export FAKE_NFT_OUT='table inet a {\n chain input {\n  type filter hook input priority 0; policy accept;\n  tcp dport 22 accept\n }\n}\ntable ip b {\n chain input {\n  type filter hook input priority 10; policy accept;\n  tcp dport 80 accept\n }\n}\n'
detect_collect
assert_eq "C12 nft多表全部accept判allow" "allow" "$D_FW_DEFAULT_IN"
new_scenario; rm -f "$FAKEBIN/ufw"
export FAKE_NFT_OUT='table inet a {\n chain input {\n  type filter hook input priority 0;\n  tcp dport 22 accept\n }\n}\n'
detect_collect
assert_eq "C12 nft无policy判unknown" "unknown" "$D_FW_DEFAULT_IN"
# C7/C11 rules 文案与 journal 小写单位
# shellcheck disable=SC1091
. core/rules.sh
D_SSH_PASSWORD=yes; D_SSH_PUBKEY=yes
out=$(plan_generate)
assert_contains "C7 服务端已允许公钥未确认可用" "$out" '服务端已允许公钥登录，但未确认已有可用公钥'
assert_not_contains "C7 不再误报已有公钥" "$out" '且已有公钥'
D_JOURNAL_LIMIT=500m; D_DISK_TOTAL=40G; D_JOURNAL_MB=10
out=$(plan_actions)
assert_contains "C11 journal小写单位unknown" "$out" 'unknown|journal'
assert_not_contains "C11 journal小写不apply" "$out" 'apply|journal'
assert_not_contains "C11 journal小写不keep" "$out" 'keep|journal'
out=$(plan_generate)
assert_contains "C11 plan_generate小写无法确认" "$out" '无法确认（systemd 只认大写单位）'
D_JOURNAL_LIMIT=500M
out=$(plan_actions)
assert_contains "C11 journal大写单位正常keep" "$out" 'keep|journal'

# --- 对抗审阅 16：Include 同行多路径 / 路径含 sshd_config.d 子串不豁免 ---
new_scenario
mkdir -p "$SYSROOT/etc/ssh/sshd_config.d"
printf 'Include /etc/ssh/sshd_config.d/*.conf /etc/ssh/extra.conf\nPort 22\n' > "$SYSROOT/etc/ssh/sshd_config"
detect_collect
assert_eq "审阅16 Include同行多路径含外部标outside" "outside" "$D_SSH_INCLUDE_STATE"
new_scenario
mkdir -p "$SYSROOT/etc/ssh/sshd_config.d"
printf 'Include /tmp/sshd_config.d/evil.conf\nPort 22\n' > "$SYSROOT/etc/ssh/sshd_config"
detect_collect
assert_eq "审阅16 路径含sshd_config.d子串不豁免" "outside" "$D_SSH_INCLUDE_STATE"
new_scenario
mkdir -p "$SYSROOT/etc/ssh/sshd_config.d"
printf 'Include /etc/ssh/sshd_config.d/../extra.conf\nPort 22\n' > "$SYSROOT/etc/ssh/sshd_config"
detect_collect
assert_eq "审阅16 sshd_config.d后..逃逸标outside" "outside" "$D_SSH_INCLUDE_STATE"
new_scenario
mkdir -p "$SYSROOT/etc/ssh/sshd_config.d"
printf 'Include /etc/ssh/sshd_config.d/*.conf sshd_config.d/50-extra.conf\nPort 22\n' > "$SYSROOT/etc/ssh/sshd_config"
detect_collect
assert_eq "审阅16 Include同行全covered不误报" "covered" "$D_SSH_INCLUDE_STATE"
new_scenario
mkdir -p "$SYSROOT/etc/ssh/sshd_config.d"
printf 'Include=/etc/ssh/sshd_config.d/*.conf\nPort 22\n' > "$SYSROOT/etc/ssh/sshd_config"
detect_collect
assert_eq "审阅16 Include等号形式covered" "covered" "$D_SSH_INCLUDE_STATE"

echo "通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
