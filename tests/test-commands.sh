#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2181
# vpsdazi 3.0.0「VPS 日常运维命令集」(core/commands.sh) 专项行为测试。
# 独立可跑：bash tests/test-commands.sh，退出码反映成败。
#
# 隔离方式（绝不真改系统）：
# - PATH 最前面放假命令目录：systemctl/ufw/sshd/ss/apt-get/dpkg-query/
#   timedatectl/journalctl/curl/wget/ping/dig/nslookup/getent/ip/fuser/
#   pgrep/who/last/lastb/iptables/reboot/df/free/ps/uptime/dmesg 全部是
#   假命令，状态存临时目录文件，每次调用记入调用日志供断言。
# - VPSDAZI_SYSROOT 指向临时 sysroot（etc/os-release、proc/*、
#   usr/share/zoneinfo/*、etc/default/ufw、var/log/auth.log 等按需造）。
# - VPSDAZI_STATE_DIR 指向临时状态目录（修改锁落在这里）。
# - VPSDAZI_TEST_MODE=1 + VPSDAZI_TEST_ASSUME_TTY=1 让修改确认可走管道
#   输入；非交互拒绝场景单独取消 ASSUME_TTY 验证。
# - 「命令未安装」场景用受限 PATH（假命令副本删掉目标命令 + 只含
#   coreutils 软链的目录），避免真实 /usr/bin 里的命令漏进来。
# - 唯一真实网络动作是连本机 127.0.0.1 临时监听端口测 TCP（不外联）。
# 行为断言只看函数输出、调用日志与状态文件，不 grep 源码代替行为。
# Debian 12 / Ubuntu 差异为 sysroot os-release 假文件模拟，只验基本
# 信息显示，不冒充真机发行版验证。
set -u
cd "$(dirname "$0")/.." || exit 1

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_contains() { # name haystack needle
  case "$2" in *"$3"*) ok "$1" ;; *) bad "$1（缺少：$3）" ;; esac
}
assert_not_contains() { # name haystack needle
  case "$2" in *"$3"*) bad "$1（不应出现：$3）" ;; *) ok "$1" ;; esac
}
assert_log_contains() { # name needle
  if grep -qF -- "$2" "$FAKE_LOG"; then ok "$1"; else bad "$1（调用日志缺少：$2）"; fi
}
assert_log_not_contains() { # name needle
  if grep -qF -- "$2" "$FAKE_LOG"; then bad "$1（调用日志不应出现：$2）"; else ok "$1"; fi
}
assert_file_contains() { # name file needle
  if [ -f "$2" ] && grep -qF -- "$3" "$2"; then ok "$1"; else bad "$1（文件 $2 缺少：$3）"; fi
}
assert_file_not_contains() { # name file needle
  if [ -f "$2" ] && grep -qF -- "$3" "$2"; then bad "$1（文件 $2 不应出现：$3）"; else ok "$1"; fi
}

TMPROOT=$(mktemp -d)
FAKEBIN="$TMPROOT/fakebin"
FAKE_STATE="$TMPROOT/fake-state"
FAKE_LOG="$TMPROOT/calls.log"
SYSROOT="$TMPROOT/sysroot"
MINBIN="$TMPROOT/minbin"
mkdir -p "$FAKEBIN" "$FAKE_STATE" "$MINBIN"
: > "$FAKE_LOG"
LISTENER_PID=""
cleanup() {
  [ -n "$LISTENER_PID" ] && kill "$LISTENER_PID" 2>/dev/null
  rm -rf "$TMPROOT"
}
trap cleanup EXIT

export FAKE_STATE FAKE_LOG
export VPSDAZI_TEST_MODE=1
export VPSDAZI_TEST_ASSUME_TTY=1
export VPSDAZI_STATE_DIR="$TMPROOT/state"
export VPSDAZI_SYSROOT="$SYSROOT"
# 夹具默认 IPv6 可用：/proc/sys/net/ipv6 缺失在 7.0.6 语义是
# 内核 ipv6.disable 确证不支持，会跳过 IPV6=yes 的 v6 核验。
mkdir -p "$SYSROOT/proc/sys/net/ipv6/conf/all"
printf '0\n' > "$SYSROOT/proc/sys/net/ipv6/conf/all/disable_ipv6"
export VPSCMD_TRAFFIC_INTERVAL=0.5
export NO_COLOR=1 TERM=dumb COLUMNS=80
unset SSH_CONNECTION VPSDAZI_FIXTURE_DIR SUDO_USER

# 受限 PATH 用的 coreutils 软链集（只读工具 + 锁/状态需要的命令）
for c in bash env cat grep sed awk head tail tr sort paste wc mktemp rm \
         mkdir chmod stat id flock timeout sleep date uname hostname nproc \
         locale readlink ls cp mv touch basename dirname cut uniq sha256sum; do
  src=$(command -v "$c" 2>/dev/null) && ln -s "$src" "$MINBIN/$c"
done

# ---------- 假命令 ----------
# 每个假命令先把调用记入 $FAKE_LOG，再按 $FAKE_STATE 里的状态文件作答。

cat > "$FAKEBIN/systemctl" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'systemctl %s\n' "$*" >> "${FAKE_LOG:?}"
cmd="${1:-}"; [ $# -gt 0 ] && shift
svc_state() { if [ -f "$S/svc/$1" ]; then cat "$S/svc/$1"; else echo not-found; fi; }
case "$cmd" in
  list-units) cat "$S/svc_running" 2>/dev/null; exit 0 ;;
  --failed) cat "$S/svc_failed" 2>/dev/null; exit 0 ;;
  show)
    prop=""; unit=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -p) prop="$2"; shift 2 ;;
        --value) shift ;;
        *) unit="$1"; shift ;;
      esac
    done
    case "$prop" in
      LoadState)
        if [ "$(svc_state "$unit")" = "not-found" ]; then echo not-found; else echo loaded; fi ;;
      Listen) cat "$S/listen_$unit" 2>/dev/null || true ;;
      *) echo "" ;;
    esac
    exit 0 ;;
  is-active)
    st=$(svc_state "$1")
    if [ "$st" = "not-found" ]; then echo inactive; exit 3; fi
    echo "$st"
    [ "$st" = "active" ] && exit 0
    exit 3 ;;
  status)
    st=$(svc_state "$1")
    if [ "$st" = "not-found" ]; then echo "Unit $1 could not be found." >&2; exit 4; fi
    printf '%s - fake service\n   Active: %s (fake)\n' "$1" "$st"
    exit 0 ;;
  start|stop|restart)
    unit="$1"; mkdir -p "$S/svc"
    if [ -f "$S/action_result_$unit" ]; then
      cat "$S/action_result_$unit" > "$S/svc/$unit"
      exit "$(cat "$S/action_rc_$unit" 2>/dev/null || echo 0)"
    fi
    if [ -f "$S/action_fail_$unit" ]; then exit 1; fi
    case "$cmd" in
      stop) echo inactive > "$S/svc/$unit" ;;
      *) echo active > "$S/svc/$unit" ;;
    esac
    exit 0 ;;
  reboot) exit "$(cat "$S/reboot_rc" 2>/dev/null || echo 0)" ;;
  enable)
    for u in "$@"; do case "$u" in --*) ;; *) [ -f "$S/enable_fail_$u" ] && exit 1; mkdir -p "$S/enabled"; echo enabled > "$S/enabled/$u" ;; esac; done
    exit 0 ;;
  disable)
    for u in "$@"; do case "$u" in --*) ;; *) rm -f "$S/enabled/$u" ;; esac; done
    exit 0 ;;
  is-enabled)
    if [ -f "$S/enabled/$1" ]; then cat "$S/enabled/$1"; exit 0; fi
    echo disabled; exit 1 ;;
  daemon-reload) exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$FAKEBIN/sshd" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'sshd %s\n' "$*" >> "${FAKE_LOG:?}"
[ -f "$S/sshd_fail" ] && exit 1
for p in $(cat "$S/sshd_ports" 2>/dev/null); do echo "port $p"; done
echo "permitrootlogin prohibit-password"
exit 0
EOF

cat > "$FAKEBIN/ss" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'ss %s\n' "$*" >> "${FAKE_LOG:?}"
[ -f "$S/ss_fail" ] && exit 1
case "$*" in
  *established*)
    _lp=$(head -n1 "$S/sshd_ports" 2>/dev/null); [ -n "$_lp" ] || _lp=27182
    # 新连接在「启用后提示前重拍快照」之后才出现：UFW active 后
    # 第一次 established 查询是重拍（只有旧连接），之后才有新连接
    if [ "$(cat "$S/ufw_state" 2>/dev/null)" = "active" ] && [ -f "$S/peer_resnap" ]; then
      echo "ESTAB 0 0 10.0.0.2:$_lp 203.0.113.99:54321"
      echo "ESTAB 0 0 10.0.0.2:$_lp 203.0.113.99:5555"
    else
      [ "$(cat "$S/ufw_state" 2>/dev/null)" = "active" ] && touch "$S/peer_resnap"
      echo "ESTAB 0 0 10.0.0.2:$_lp 203.0.113.99:54321"
    fi
    exit 0 ;;
esac
cat "$S/ss_listen" 2>/dev/null
exit 0
EOF

# 假 UFW：状态/规则/默认策略全在状态文件里。
# 与真实 ufw 一致（AWS 真机实证）：inactive 时 status 只输出一行，
# 已保存规则走 show added，默认策略读 /etc/default/ufw。
cat > "$FAKEBIN/ufw" <<'EOF'
#!/usr/bin/env bash
# 假 UFW 按真机语义：IPV6=yes 时 allow/limit 同时写 v4+v6 行与
# user6.rules tuple；IPV6=no 只写 v4；已存在 v4 缺 v6 时重跑同规则
# 补 v6；delete 规格不存在返回非 0；show added 列全部已保存规则
# （含 deny/limit/OpenSSH/ssh，v6 行不重复列）。
S="${FAKE_STATE:?}"
printf 'ufw %s\n' "$*" >> "${FAKE_LOG:?}"
state=$(cat "$S/ufw_state" 2>/dev/null || echo inactive)
rules="$S/ufw_rules"; touch "$rules"
tuple_file="${VPSDAZI_SYSROOT:-}/etc/ufw/user6.rules"
ipv6_cfg=no
if [ -n "${VPSDAZI_SYSROOT:-}" ] && grep -Eq '^[[:space:]]*IPV6[[:space:]]*=[[:space:]]*"?yes"?' "$VPSDAZI_SYSROOT/etc/default/ufw" 2>/dev/null; then ipv6_cfg=yes; fi
spec_proto() { case "$1" in OpenSSH|ssh) echo tcp ;; */*) echo "${1##*/}" ;; *) echo any ;; esac; }
spec_port() { case "$1" in OpenSSH|ssh) echo 22 ;; */*) echo "${1%%/*}" ;; *) echo "$1" ;; esac; }
tuple_line() { # verb spec：真机 tuple 形，应用名在 src 后 dir 前
  case "$2" in
    OpenSSH|ssh) printf '### tuple ### %s tcp 22 ::/0 any ::/0 %s - in' "$1" "$2" ;;
    *) printf '### tuple ### %s %s %s ::/0 any ::/0 in' "$1" "$(spec_proto "$2")" "$(spec_port "$2")" ;;
  esac
}
tuple_add() { # verb spec
  [ "$ipv6_cfg" = yes ] || return 0
  [ -f "$S/ufw_no_v6" ] && return 0
  mkdir -p "$(dirname "$tuple_file")" 2>/dev/null || return 0
  touch "$tuple_file"
  local line; line=$(tuple_line "$1" "$2")
  grep -Fxq "$line" "$tuple_file" 2>/dev/null || printf '%s\n' "$line" >> "$tuple_file"
}
tuple_del() { # verb spec
  [ -f "$tuple_file" ] || return 0
  local line; line=$(tuple_line "$1" "$2")
  grep -Fxv "$line" "$tuple_file" > "$tuple_file.tmp" || true
  mv "$tuple_file.tmp" "$tuple_file"
}
case "${1:-}" in
  show)
    echo "Added user rules (see 'ufw status' for running firewall):"
    awk '$2=="ALLOW"||$2=="LIMIT"||$2=="DENY"||$2=="REJECT" {print "ufw " tolower($2) " " $1}' "$rules" | sort -u
    exit 0 ;;
  status)
    if [ "$state" != "active" ]; then echo "Status: $state"; exit 0; fi
    [ -f "$S/ufw_status_fail" ] && exit 1
    case "${2:-}" in
      verbose)
        [ -f "$S/ufw_verbose_fail" ] && exit 1
        echo "Status: $state"
        echo "Logging: on (low)"
        din=$(cat "$S/ufw_default_in" 2>/dev/null)
        [ -n "$din" ] && echo "Default: $din (incoming), allow (outgoing), disabled (routed)"
        echo ""
        echo "To                         Action      From"
        echo "--                         ------      ----"
        awk '{for(i=1;i<=NF;i++) if($i=="ALLOW"||$i=="LIMIT"||$i=="DENY"||$i=="REJECT") $i=$i" IN"; print}' "$rules"
        ;;
      numbered)
        echo "Status: $state"
        echo ""
        awk '{printf "[ %d] %s\n", NR, $0}' "$rules"
        ;;
      *)
        echo "Status: $state"
        echo ""
        echo "To                         Action      From"
        echo "--                         ------      ----"
        cat "$rules"
        ;;
    esac
    exit 0 ;;
  allow|limit)
    verb="$1"; spec="$2"; proto="$(spec_proto "$spec")"
    if [ -f "$S/ufw_fail_allow" ] && [ "$(cat "$S/ufw_fail_allow")" = "$proto" ]; then
      echo "ERROR: fake allow failure" >&2; exit 1
    fi
    upper=$(printf '%s' "$verb" | tr '[:lower:]' '[:upper:]')
    added=0
    if ! grep -q "^${spec} ${upper} " "$rules"; then
      printf '%s %s Anywhere\n' "$spec" "$upper" >> "$rules"; added=1
    fi
    if [ "$ipv6_cfg" = yes ] && [ ! -f "$S/ufw_no_v6" ] && ! grep -q "^${spec} (v6) ${upper} " "$rules"; then
      printf '%s (v6) %s Anywhere (v6)\n' "$spec" "$upper" >> "$rules"; added=1
    fi
    tuple_add "$verb" "$spec"
    if [ "$added" -eq 1 ]; then echo "Rule added"; else echo "Skipping adding existing rule"; fi
    exit 0 ;;
  --force)
    case "${2:-}" in
      delete)
        # --force delete allow|limit SPEC；规格不存在真机报错非 0
        verb="$3"; spec="$4"; proto="$(spec_proto "$spec")"
        if [ -f "$S/ufw_fail_delete" ] && [ "$(cat "$S/ufw_fail_delete")" = "$proto" ]; then
          echo "ERROR: fake delete failure" >&2; exit 1
        fi
        upper=$(printf '%s' "$verb" | tr '[:lower:]' '[:upper:]')
        if ! grep -q "^${spec} ${upper} " "$rules" && ! grep -q "^${spec} (v6) ${upper} " "$rules"; then
          echo "ERROR: Could not delete non-existent rule" >&2; exit 1
        fi
        grep -v "^${spec} ${upper} " "$rules" | grep -v "^${spec} (v6) ${upper} " > "$rules.tmp" || true
        mv "$rules.tmp" "$rules"
        [ "$ipv6_cfg" = yes ] && tuple_del "$verb" "$spec"
        echo "Rule deleted"
        exit 0 ;;
      enable)
        [ -f "$S/ufw_enable_fail" ] && exit 1
        echo active > "$S/ufw_state"
        echo "Firewall is active and enabled on system startup"
        exit 0 ;;
    esac
    exit 1 ;;
  disable)
    echo inactive > "$S/ufw_state"
    echo "Firewall stopped and disabled on system startup"
    exit 0 ;;
  *) exit 1 ;;
esac
EOF

cat > "$FAKEBIN/apt-get" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'apt-get %s\n' "$*" >> "${FAKE_LOG:?}"
args=" $* "
case "$args" in
  *" update "*|*" update")
    rc=$(cat "$S/apt_update_rc" 2>/dev/null || echo 0)
    echo "Hit:1 http://deb.debian.org/debian bookworm InRelease"
    [ "$rc" -ne 0 ] && echo "E: fake update failure" >&2
    exit "$rc" ;;
  *" -s upgrade "*)
    if [ -s "$S/apt_upgradable" ]; then
      while read -r p; do [ -n "$p" ] && echo "Inst $p [1.0] (1.1 Debian:12/stable [amd64])"; done < "$S/apt_upgradable"
    else
      echo "0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded."
    fi
    exit 0 ;;
  *" upgrade -y "*)
    rc=$(cat "$S/apt_upgrade_rc" 2>/dev/null || echo 0)
    if [ "$rc" -eq 0 ] && [ ! -f "$S/apt_upgrade_keep" ]; then : > "$S/apt_upgradable"; fi
    echo "fake upgrade done"
    exit "$rc" ;;
  *" -s install "*)
    pkg="${@: -1}"
    if grep -qx "$pkg" "$S/apt_known" 2>/dev/null || [ -f "$S/apt_installed/$pkg" ] || [ -f "$S/apt_install_extra" ]; then
      echo "Inst $pkg (1.1 Debian:12/stable [amd64])"
      if [ -f "$S/apt_install_extra" ]; then
        while read -r extra; do [ -n "$extra" ] && echo "Remv $extra [1.0]"; done < "$S/apt_install_extra"
      fi
      echo "1 newly installed"
      exit 0
    fi
    echo "E: Unable to locate package $pkg" >&2
    exit 100 ;;
  *" install -y "*)
    pkg="${@: -1}"
    rc=$(cat "$S/apt_install_rc" 2>/dev/null || echo 0)
    if [ "$rc" -eq 0 ]; then mkdir -p "$S/apt_installed"; touch "$S/apt_installed/$pkg"; fi
    echo "fake install $pkg"
    exit "$rc" ;;
  *" -s remove "*)
    pkg="${@: -1}"
    echo "Remv $pkg [1.0]"
    if [ -f "$S/apt_remove_extra" ]; then
      while read -r extra; do [ -n "$extra" ] && echo "Remv $extra [1.0]"; done < "$S/apt_remove_extra"
    fi
    echo "0 upgraded, 0 newly installed, 1 to remove and 0 not upgraded."
    exit 0 ;;
  *" remove -y "*)
    pkg="${@: -1}"
    rc=$(cat "$S/apt_remove_rc" 2>/dev/null || echo 0)
    [ "$rc" -eq 0 ] && rm -f "$S/apt_installed/$pkg"
    echo "fake remove $pkg"
    exit "$rc" ;;
  *) exit 0 ;;
esac
EOF

cat > "$FAKEBIN/dpkg-query" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'dpkg-query %s\n' "$*" >> "${FAKE_LOG:?}"
pkg="${@: -1}"
if [ -f "$S/apt_installed/$pkg" ]; then
  printf 'install ok installed'
  exit 0
fi
echo "dpkg-query: no packages found matching $pkg" >&2
exit 1
EOF

cat > "$FAKEBIN/timedatectl" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'timedatectl %s\n' "$*" >> "${FAKE_LOG:?}"
case "${1:-}" in
  show)
    prop=""
    while [ $# -gt 0 ]; do
      case "$1" in -p) prop="$2"; shift 2 ;; *) shift ;; esac
    done
    case "$prop" in
      Timezone) cat "$S/tz" 2>/dev/null ;;
      NTPSynchronized) cat "$S/ntp_synced" 2>/dev/null ;;
      NTP) cat "$S/ntp" 2>/dev/null ;;
      *) echo "" ;;
    esac
    exit 0 ;;
  set-timezone)
    [ -f "$S/tz_fail" ] && exit 1
    printf '%s\n' "$2" > "$S/tz"
    exit 0 ;;
  *)
    echo "               Local time: fake"
    echo "           Universal time: fake"
    echo "                Time zone: $(cat "$S/tz" 2>/dev/null)"
    echo "System clock synchronized: $(cat "$S/ntp_synced" 2>/dev/null)"
    exit 0 ;;
esac
EOF

cat > "$FAKEBIN/journalctl" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'journalctl %s\n' "$*" >> "${FAKE_LOG:?}"
mode=$(cat "$S/journal_mode" 2>/dev/null || echo normal)
case "$mode" in
  permission) echo "Failed to open journal files: Permission denied" >&2; exit 1 ;;
  fail) echo "journalctl fake failure" >&2; exit 1 ;;
  empty) echo "-- No entries --"; exit 0 ;;
esac
has_k=0; has_err=0; has_ssh=0; has_follow=0
prev=""
for a in "$@"; do
  [ "$a" = "-k" ] && has_k=1
  [ "$a" = "-f" ] && has_follow=1
  if [ "$prev" = "-p" ] && [ "$a" = "err" ]; then has_err=1; fi
  if [ "$prev" = "-u" ] && { [ "$a" = "ssh.service" ] || [ "$a" = "sshd.service" ]; }; then has_ssh=1; fi
  case "$a" in _SYSTEMD_UNIT=ssh.service|_SYSTEMD_UNIT=sshd.service|_SYSTEMD_UNIT=ssh.socket|_SYSTEMD_UNIT=sshd.socket|SYSLOG_IDENTIFIER=sshd-session|SYSLOG_IDENTIFIER=sshd-auth|SYSLOG_IDENTIFIER=sshd) has_ssh=1 ;; esac
  prev="$a"
done
if [ "$has_k" -eq 1 ]; then f="$S/journal_kernel"
elif [ "$has_ssh" -eq 1 ]; then f="$S/journal_ssh"
elif [ "$has_err" -eq 1 ]; then f="$S/journal_err"
else f="$S/journal_all"; fi
if [ -s "$f" ]; then cat "$f"; else echo "-- No entries --"; fi
[ "$has_follow" -eq 1 ] && echo "fake following stopped"
exit 0
EOF

cat > "$FAKEBIN/systemd-run" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'systemd-run %s\n' "$*" >> "${FAKE_LOG:?}"
[ -f "$S/fail-systemd-run" ] && exit 1
for a in "$@"; do
  case "$a" in
    --unit=*)
      unit="${a#--unit=}"
      mkdir -p "$S/svc"
      [ -f "$S/fail-timer-verify" ] || echo active > "$S/svc/$unit.timer"
      echo inactive > "$S/svc/$unit.service"
      ;;
  esac
done
exit 0
EOF

cat > "$FAKEBIN/curl" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'curl %s\n' "$*" >> "${FAKE_LOG:?}"
fam=4; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -4) fam=4; shift ;;
    -6) fam=6; shift ;;
    -o|-m|-w|--connect-timeout) shift 2 ;;
    --) shift ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  *cloudflare.com/cdn-cgi/trace*)
    f="$S/curl_cf$fam"
    if [ -f "$f" ] && [ "$(cat "$f")" != "FAIL" ]; then cat "$f"; exit 0; fi
    exit 7 ;;
  *api.ipify.org*|*api6.ipify.org*)
    f="$S/curl_ipify$fam"
    if [ -f "$f" ] && [ "$(cat "$f")" != "FAIL" ]; then cat "$f"; exit 0; fi
    exit 7 ;;
  *)
    rc=$(cat "$S/website_rc" 2>/dev/null || echo 0)
    if [ "$rc" -eq 0 ]; then
      printf '200 0.012'
      exit 0
    fi
    echo "curl: (7) Failed to connect to host" >&2
    exit 7 ;;
esac
EOF

cat > "$FAKEBIN/wget" <<'EOF'
#!/usr/bin/env bash
printf 'wget %s\n' "$*" >> "${FAKE_LOG:?}"
exit "$(cat "${FAKE_STATE:?}/wget_rc" 2>/dev/null || echo 1)"
EOF

cat > "$FAKEBIN/ping" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'ping %s\n' "$*" >> "${FAKE_LOG:?}"
target="${@: -1}"
case "$target" in
  1.1.1.1) rc=$(cat "$S/ping4_rc" 2>/dev/null || echo 0) ;;
  2606:4700:4700::1111) rc=$(cat "$S/ping6_rc" 2>/dev/null || echo 0) ;;
  *) rc=$(cat "$S/ping_rc" 2>/dev/null || echo 0) ;;
esac
if [ "$rc" -eq 0 ]; then
  echo "64 bytes from $target: icmp_seq=1 ttl=64 time=1.0 ms"
else
  echo "ping: $target: Destination unreachable" >&2
fi
exit "$rc"
EOF

cat > "$FAKEBIN/dig" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'dig %s\n' "$*" >> "${FAKE_LOG:?}"
case " $* " in
  *" AAAA "*) cat "$S/dig_aaaa" 2>/dev/null ;;
  *) cat "$S/dig_a" 2>/dev/null ;;
esac
exit 0
EOF

cat > "$FAKEBIN/nslookup" <<'EOF'
#!/usr/bin/env bash
printf 'nslookup %s\n' "$*" >> "${FAKE_LOG:?}"
echo "Server: 1.1.1.1"
echo "Name: ${@: -1}"
echo "Address: 93.184.216.34"
exit 0
EOF

cat > "$FAKEBIN/getent" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'getent %s\n' "$*" >> "${FAKE_LOG:?}"
if [ -s "$S/getent_out" ]; then cat "$S/getent_out"; exit 0; fi
exit 2
EOF

cat > "$FAKEBIN/ip" <<'EOF'
#!/usr/bin/env bash
S="${FAKE_STATE:?}"
printf 'ip %s\n' "$*" >> "${FAKE_LOG:?}"
case " $* " in
  *" -brief "*) cat "$S/ip_brief" 2>/dev/null ;;
  *" -6 "*) cat "$S/ip6_addr" 2>/dev/null ;;
  *) cat "$S/ip4_addr" 2>/dev/null ;;
esac
exit 0
EOF

cat > "$FAKEBIN/fuser" <<'EOF'
#!/usr/bin/env bash
printf 'fuser %s\n' "$*" >> "${FAKE_LOG:?}"
exit "$(cat "${FAKE_STATE:?}/fuser_rc" 2>/dev/null || echo 1)"
EOF

cat > "$FAKEBIN/pgrep" <<'EOF'
#!/usr/bin/env bash
printf 'pgrep %s\n' "$*" >> "${FAKE_LOG:?}"
exit 1
EOF

cat > "$FAKEBIN/who" <<'EOF'
#!/usr/bin/env bash
printf 'who %s\n' "$*" >> "${FAKE_LOG:?}"
cat "${FAKE_STATE:?}/who_out" 2>/dev/null
exit 0
EOF

cat > "$FAKEBIN/last" <<'EOF'
#!/usr/bin/env bash
printf 'last %s\n' "$*" >> "${FAKE_LOG:?}"
echo "root pts/0 203.0.113.99 fake-login"
exit 0
EOF

cat > "$FAKEBIN/lastb" <<'EOF'
#!/usr/bin/env bash
printf 'lastb %s\n' "$*" >> "${FAKE_LOG:?}"
echo "admin ssh:notty 198.51.100.7 fake-fail"
exit 0
EOF

cat > "$FAKEBIN/iptables" <<'EOF'
#!/usr/bin/env bash
printf 'iptables %s\n' "$*" >> "${FAKE_LOG:?}"
if [ "$*" = "-S INPUT" ] || [ "$*" = "-S" ]; then
  if [ "$(cat "${FAKE_STATE:?}/ufw_state" 2>/dev/null)" = "active" ]; then
    echo "-P INPUT DROP"
    [ -f "${FAKE_STATE:?}/ipt_no_jump" ] || echo "-A INPUT -j ufw-before-input"
  else
    echo "-P INPUT $(cat "${FAKE_STATE:?}/ipt_input_policy" 2>/dev/null || echo ACCEPT)"
  fi
  if [ "$*" = "-S" ]; then
    echo "-P FORWARD $(cat "${FAKE_STATE:?}/ipt_forward_policy" 2>/dev/null || echo ACCEPT)"
    echo "-P OUTPUT $(cat "${FAKE_STATE:?}/ipt_output_policy" 2>/dev/null || echo ACCEPT)"
  fi
  exit 0
fi
exit "$(cat "${FAKE_STATE:?}/iptables_rc" 2>/dev/null || echo 1)"
EOF
cat > "$FAKEBIN/ip6tables" <<'EOF'
#!/usr/bin/env bash
printf 'ip6tables %s\n' "$*" >> "${FAKE_LOG:?}"
if [ "$*" = "-S INPUT" ] || [ "$*" = "-S" ]; then
  if [ "$(cat "${FAKE_STATE:?}/ufw_state" 2>/dev/null)" = "active" ]; then
    echo "-P INPUT DROP"
    [ -f "${FAKE_STATE:?}/ip6_no_jump" ] || echo "-A INPUT -j ufw6-before-input"
  else
    echo "-P INPUT $(cat "${FAKE_STATE:?}/ip6_input_policy" 2>/dev/null || echo ACCEPT)"
  fi
  if [ "$*" = "-S" ]; then
    echo "-P FORWARD $(cat "${FAKE_STATE:?}/ip6_forward_policy" 2>/dev/null || echo ACCEPT)"
    echo "-P OUTPUT $(cat "${FAKE_STATE:?}/ip6_output_policy" 2>/dev/null || echo ACCEPT)"
  fi
  exit 0
fi
exit 1
EOF

# 假 reboot：只记日志，绝不真重启（systemctl 缺席时命令模块会走它）
cat > "$FAKEBIN/reboot" <<'EOF'
#!/usr/bin/env bash
printf 'reboot %s\n' "$*" >> "${FAKE_LOG:?}"
exit 0
EOF

cat > "$FAKEBIN/df" <<'EOF'
#!/usr/bin/env bash
printf 'df %s\n' "$*" >> "${FAKE_LOG:?}"
case " $* " in
  *" -hT "*)
    echo "Filesystem     Type  Size  Used Avail Use% Mounted on"
    echo "/dev/vda1      ext4   40G   12G   26G  32% /" ;;
  *)
    echo "Filesystem      Size  Used Avail Use% Mounted on"
    echo "/dev/vda1        40G   12G   26G  32% /" ;;
esac
exit 0
EOF

cat > "$FAKEBIN/free" <<'EOF'
#!/usr/bin/env bash
printf 'free %s\n' "$*" >> "${FAKE_LOG:?}"
echo "               total        used        free      shared  buff/cache   available"
echo "Mem:           3.8Gi       1.2Gi       1.0Gi       10Mi       1.6Gi       2.4Gi"
echo "Swap:          2.0Gi          0B       2.0Gi"
exit 0
EOF

cat > "$FAKEBIN/ps" <<'EOF'
#!/usr/bin/env bash
printf 'ps %s\n' "$*" >> "${FAKE_LOG:?}"
echo "USER         PID %CPU %MEM    VSZ   RSS TTY      STAT START   TIME COMMAND"
case " $* " in
  *%mem*) echo "root        2002  1.0 42.0 999999 800000 ?       Ssl  Jan01   1:00 fake-mem-hog" ;;
  *) echo "root        1001 88.0  2.0 999999  40000 ?       Ssl  Jan01   9:00 fake-cpu-hog" ;;
esac
exit 0
EOF

cat > "$FAKEBIN/uptime" <<'EOF'
#!/usr/bin/env bash
printf 'uptime %s\n' "$*" >> "${FAKE_LOG:?}"
echo " 10:00:00 up 3 days,  2:15,  1 user,  load average: 0.10, 0.20, 0.30"
exit 0
EOF

cat > "$FAKEBIN/dmesg" <<'EOF'
#!/usr/bin/env bash
printf 'dmesg %s\n' "$*" >> "${FAKE_LOG:?}"
cat "${FAKE_STATE:?}/dmesg_out" 2>/dev/null
exit 0
EOF

chmod +x "$FAKEBIN"/*

# 假 id（root）：CI runner 是普通用户，继承宿主 id 会让目标用户与
# journal 桩的 Accepted root 记录对不上（同 test-exec CI #106）。
# FAKEBIN 与受限 PATH 的 MINBIN 都放，删命令场景副本自然带上。
cat > "$FAKEBIN/id" <<'EOF'
#!/bin/sh
case "$1" in
  -u) echo 0 ;;
  -un|-nu) echo root ;;
  *) echo "uid=0(root) gid=0(root) groups=0(root)" ;;
esac
EOF
chmod +x "$FAKEBIN/id"
rm -f "$MINBIN/id"; cp "$FAKEBIN/id" "$MINBIN/id"; chmod +x "$MINBIN/id"

# 「命令未安装」场景的假命令副本：删掉目标命令，其余照常
make_bin_without() { # <目录名> <要删的命令...>
  local dir="$TMPROOT/$1"; shift
  rm -rf "$dir"; cp -a "$FAKEBIN" "$dir"
  local c
  for c in "$@"; do rm -f "$dir/$c"; done
  printf '%s\n' "$dir"
}
BIN_NO_UFW=$(make_bin_without bin-noufw ufw)
BIN_NO_DNS=$(make_bin_without bin-nodns dig nslookup)
BIN_NO_DIG=$(make_bin_without bin-nodig dig)
BIN_NO_JOURNAL=$(make_bin_without bin-nojournal journalctl)

# PATH：假命令最优先，真实命令只作 coreutils 兜底
export PATH="$FAKEBIN:$PATH"
hash -r

# ---------- 状态重置 ----------
put() { # <文件> <内容(\n 转义)>
  printf '%b' "$2" > "$1"
}
set_svc() { mkdir -p "$FAKE_STATE/svc"; printf '%s\n' "$2" > "$FAKE_STATE/svc/$1"; }
del_svc() { rm -f "$FAKE_STATE/svc/$1"; }

set_os_debian12() {
  put "$SYSROOT/etc/os-release" 'PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"\nNAME="Debian GNU/Linux"\nVERSION_ID="12"\nID=debian\n'
}
# Ubuntu 差异仅为 os-release 假文件模拟（基本信息显示），非真机验证
set_os_ubuntu2404() {
  put "$SYSROOT/etc/os-release" 'PRETTY_NAME="Ubuntu 24.04.1 LTS"\nNAME="Ubuntu"\nVERSION_ID="24.04"\nID=ubuntu\nID_LIKE=debian\n'
}

reset_state() {
  rm -rf "$FAKE_STATE" "$SYSROOT" "$VPSDAZI_STATE_DIR"
  mkdir -p "$FAKE_STATE/svc" "$FAKE_STATE/apt_installed"
  mkdir -p "$SYSROOT/etc/default" "$SYSROOT/etc/ufw" "$SYSROOT/proc/net" "$SYSROOT/var/log" \
           "$SYSROOT/proc/sys/net/ipv6/conf/all" \
           "$SYSROOT/var/run" "$SYSROOT/var/lib/dpkg" \
           "$SYSROOT/var/cache/apt/archives" \
           "$SYSROOT/usr/share/zoneinfo/Asia" \
           "$SYSROOT/usr/share/zoneinfo/America" \
           "$SYSROOT/usr/share/zoneinfo/Europe"
  : > "$FAKE_LOG"
  unset SSH_CONNECTION

  # 服务：ssh/nginx 在跑，cron 停着，bad 失败，docker 未激活，socket 未激活
  set_svc ssh.service active
  set_svc nginx.service active
  set_svc cron.service inactive
  set_svc bad.service failed
  set_svc docker.service inactive
  set_svc ssh.socket inactive
  set_svc sshd.socket inactive
  put "$FAKE_STATE/svc_running" 'ssh.service loaded active running OpenSSH server\nnginx.service loaded active running nginx\n'
  put "$FAKE_STATE/svc_failed" 'bad.service loaded failed failed Bad fake service\n'

  # SSH 证据默认：sshd -T 与 ss 监听一致（27182）=> confirmed
  put "$FAKE_STATE/sshd_ports" '27182\n'
  put "$FAKE_STATE/ss_listen" 'Netid State  Recv-Q Send-Q Local Address:Port  Peer Address:Port Process\ntcp   LISTEN 0      4096       0.0.0.0:27182      0.0.0.0:*     users:(("sshd",pid=100,fd=3))\ntcp   LISTEN 0      511        0.0.0.0:80         0.0.0.0:*     users:(("nginx",pid=200,fd=6))\ntcp   LISTEN 0      511           [::]:443           [::]:*     users:(("nginx",pid=200,fd=7))\nudp   UNCONN 0      0          0.0.0.0:53         0.0.0.0:*     users:(("systemd-resolve",pid=300,fd=12))\n'

  # UFW 默认：未启用，SSH 与 80 已放行（含 v6），默认入站 deny，IPV6=yes
  put "$FAKE_STATE/ufw_state" 'inactive\n'
  put "$FAKE_STATE/ufw_rules" '27182/tcp ALLOW Anywhere\n27182/tcp (v6) ALLOW Anywhere (v6)\n80/tcp ALLOW Anywhere\n80/tcp (v6) ALLOW Anywhere (v6)\n'
  put "$FAKE_STATE/ufw_default_in" 'deny\n'
  put "$SYSROOT/etc/default/ufw" 'IPV6=yes\nDEFAULT_INPUT_POLICY="DROP"\n'
  put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 27182 ::/0 any ::/0 in\n### tuple ### allow tcp 80 ::/0 any ::/0 in\n'
  # 夹具默认 IPv6 可用（缺失 /proc/sys/net/ipv6 = 内核禁用语义）
  printf '0\n' > "$SYSROOT/proc/sys/net/ipv6/conf/all/disable_ipv6"

  # APT 默认：vim/openssl 已装，htop 可装未装，openssl/libssl3 可更新，锁空闲
  touch "$FAKE_STATE/apt_installed/vim" "$FAKE_STATE/apt_installed/openssl"
  put "$FAKE_STATE/apt_known" 'htop\nvim\ncurl\nopenssl\nlibssl3\n'
  put "$FAKE_STATE/apt_upgradable" 'openssl\nlibssl3\n'
  put "$FAKE_STATE/fuser_rc" '1\n'
  touch "$SYSROOT/var/lib/dpkg/lock-frontend" "$SYSROOT/var/lib/dpkg/lock" \
        "$SYSROOT/var/cache/apt/archives/lock"

  # 日志默认：各分类都有内容，内核无 OOM，SSH 有成功+失败记录
  put "$FAKE_STATE/journal_mode" 'normal\n'
  put "$FAKE_STATE/journal_all" 'Jan 01 10:00:00 fakehost nginx[200]: started fake\nJan 01 10:01:00 fakehost nginx[200]: reload fake\n'
  put "$FAKE_STATE/journal_err" 'Jan 01 10:02:00 fakehost nginx[200]: error fake upstream failed\n'
  put "$FAKE_STATE/journal_kernel" 'Jan 01 09:00:00 fakehost kernel: fake kernel warning\n'
  put "$FAKE_STATE/journal_ssh" 'Jan 01 08:00:00 fakehost sshd[100]: Accepted publickey for root from 203.0.113.99 port 5555 ssh2\nJan 01 08:05:00 fakehost sshd[100]: Failed password for admin from 198.51.100.7 port 4444 ssh2\n'

  # 时间默认：UTC，已同步
  put "$FAKE_STATE/tz" 'UTC\n'
  put "$FAKE_STATE/ntp_synced" 'yes\n'
  put "$FAKE_STATE/ntp" 'yes\n'
  touch "$SYSROOT/usr/share/zoneinfo/Asia/Shanghai" \
        "$SYSROOT/usr/share/zoneinfo/Asia/Tokyo" \
        "$SYSROOT/usr/share/zoneinfo/America/Los_Angeles" \
        "$SYSROOT/usr/share/zoneinfo/America/New_York" \
        "$SYSROOT/usr/share/zoneinfo/Europe/London" \
        "$SYSROOT/usr/share/zoneinfo/Europe/Paris"

  # 网络默认：Ping 通，dig 有 A/AAAA，Cloudflare 公网 IP 成功，双栈地址齐
  put "$FAKE_STATE/ping_rc" '0\n'
  put "$FAKE_STATE/ping4_rc" '0\n'
  put "$FAKE_STATE/ping6_rc" '0\n'
  put "$FAKE_STATE/dig_a" '93.184.216.34\n'
  put "$FAKE_STATE/dig_aaaa" '2606:2800:220:1:248:1893:25c8:1946\n'
  put "$FAKE_STATE/getent_out" '93.184.216.34   example.com\n'
  put "$FAKE_STATE/website_rc" '0\n'
  put "$FAKE_STATE/curl_cf4" 'fl=1\nip=203.0.113.10\nloc=US\n'
  put "$FAKE_STATE/curl_cf6" 'fl=1\nip=2001:db8::10\nloc=US\n'
  put "$FAKE_STATE/curl_ipify4" '203.0.113.20'
  put "$FAKE_STATE/curl_ipify6" '2001:db8::20'
  put "$FAKE_STATE/ip4_addr" '    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0\n'
  put "$FAKE_STATE/ip6_addr" '    inet6 2001:db8::10/64 scope global dynamic\n'
  put "$FAKE_STATE/ip_brief" 'eth0             UP             192.0.2.10/24 2001:db8::10/64\n'
  put "$FAKE_STATE/who_out" 'root     pts/0        2026-01-01 10:00 (203.0.113.99)\n'
  put "$FAKE_STATE/iptables_rc" '1\n'

  # sysroot /proc 与系统文件默认
  set_os_debian12
  put "$SYSROOT/proc/cpuinfo" 'processor\t: 0\nmodel name\t: Fake CPU X1\n'
  put "$SYSROOT/proc/meminfo" 'MemTotal:        4194304 kB\nMemFree:         1048576 kB\nMemAvailable:    2621440 kB\nSwapTotal:       2097152 kB\nSwapFree:        2097152 kB\n'
  put "$SYSROOT/proc/loadavg" '0.10 0.20 0.30 1/100 1234\n'
  put "$SYSROOT/proc/uptime" '259200.00 500000.00\n'
  put "$SYSROOT/proc/swaps" 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n/swapfile                               file\t\t2097152\t\t0\t\t-2\n'
  put "$SYSROOT/proc/net/dev" 'Inter-|   Receive                                                |  Transmit\n face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n  eth0: 104857600 100000 0 0 0 0 0 0 52428800 50000 0 0 0 0 0 0\n'
}

# ---------- 加载被测模块 ----------
# shellcheck disable=SC1091
. core/detect.sh
# shellcheck disable=SC1091
. core/state.sh
# shellcheck disable=SC1091
. core/ui.sh
# shellcheck disable=SC1091
. core/commands.sh

OUT=""
run_case() { # <stdin(\n转义)> <函数> [参数...]
  local input="$1"; shift
  OUT=$(printf '%b' "$input" | "$@" 2>&1)
}
run_case_path() { # <PATH> <stdin> <函数> [参数...]
  local path="$1" input="$2"; shift 2
  # shellcheck disable=SC2030 # 子shell内改PATH正是目的
  OUT=$(printf '%b' "$input" | ( PATH="$path"; export PATH; hash -r; "$@" ) 2>&1)
  : "$?"  # 退出码不作断言依据，只看输出
}
run_case_notty() { # <stdin> <函数> [参数...]（取消假终端，模拟管道）
  local input="$1"; shift
  OUT=$(printf '%b' "$input" | ( unset VPSDAZI_TEST_ASSUME_TTY; "$@" ) 2>&1)
}

reset_state

# =====================================================================
# 菜单导航：七分类进出 / 非法输入 / 0 返回 / EOF
# =====================================================================
reset_state
run_case '1\n0\n2\n0\n3\n0\n4\n0\n5\n0\n6\n0\n7\n0\n0\n' vpscmd_menu
for needle in 'VPS 日常运维命令集' '01 服务管理' '02 端口与防火墙' \
              '03 服务器状态' '04 网络检测' '05 软件管理' '06 日志排查' \
              '07 SSH、安全与时间' '查看正在运行的服务' '开放 TCP 端口' \
              '查看服务器基本信息' 'Ping 指定 IP 或域名' '更新软件包列表' \
              '查看指定服务最近日志' '重启 VPS'; do
  assert_contains "菜单七分类进出含 $needle" "$OUT" "$needle"
done

run_case '99\nabc\n\n0\n' vpscmd_menu
assert_contains "主菜单非法输入重问" "$OUT" '请输入 0-7'
run_case '1\n99\nxyz\n0\n0\n' vpscmd_menu
assert_contains "分类菜单非法输入重问" "$OUT" '请输入 0-6'
run_case '01\n00\n0\n' vpscmd_menu
assert_contains "菜单 01 与 1 等价进服务分类" "$OUT" '查看正在运行的服务'
run_case '' vpscmd_menu
assert_contains "主菜单 EOF 立即返回" "$OUT" 'VPS 日常运维命令集'
run_case '2\n' vpscmd_menu
assert_contains "分类菜单 EOF 返回上一级再退出" "$OUT" '02 端口与防火墙'
# 经菜单选只读项：服务列表（分类1 项1），暂停在管道下不吃输入
reset_state
run_case '1\n1\n0\n0\n' vpscmd_menu
assert_contains "经菜单查看运行服务" "$OUT" 'nginx.service'

# =====================================================================
# 01 服务管理
# =====================================================================
reset_state
run_case '' vpscmd_svc_list_running
assert_contains "服务列表含 ssh" "$OUT" 'ssh.service'
assert_contains "服务列表含 nginx" "$OUT" 'nginx.service'
assert_log_contains "服务列表调用 systemctl list-units" 'systemctl list-units'

run_case 'nginx\n' vpscmd_svc_status
assert_contains "服务状态显示 active" "$OUT" '当前状态：运行中'
run_case 'nosuchsvc\n' vpscmd_svc_status
assert_contains "服务不存在如实说明" "$OUT" '不存在'
# 回车先看列表再输入
run_case '\nssh\n' vpscmd_svc_status
assert_contains "回车看列表后选服务" "$OUT" '正在运行的服务'
assert_contains "列表后选 ssh 状态" "$OUT" '当前状态：运行中'
# 非法/注入服务名
reset_state
run_case 'nginx;reboot\n' vpscmd_svc_status
assert_contains "服务名带分号拒绝" "$OUT" '服务名不合法'
assert_log_not_contains "注入服务名未执行 systemctl status" 'systemctl status'
run_case '-evil\n' vpscmd_svc_status
assert_contains "服务名以横线开头拒绝" "$OUT" '服务名不合法'

reset_state
run_case 'cron\ny\n' vpscmd_svc_action start
assert_contains "启动服务成功" "$OUT" '操作成功'
assert_log_contains "启动调用 systemctl start" 'systemctl start cron.service'
assert_file_contains "启动后状态文件 active" "$FAKE_STATE/svc/cron.service" 'active'

reset_state
run_case 'nginx\ny\n' vpscmd_svc_action stop
assert_contains "停止服务成功" "$OUT" '操作成功'
assert_file_contains "停止后状态文件 inactive" "$FAKE_STATE/svc/nginx.service" 'inactive'

reset_state
run_case 'nginx\ny\n' vpscmd_svc_action restart
assert_contains "重启服务成功" "$OUT" '操作成功'
assert_log_contains "重启调用 systemctl restart" 'systemctl restart nginx.service'

reset_state
run_case 'cron\nn\n' vpscmd_svc_action start
assert_contains "启动取消未执行" "$OUT" '未执行'
assert_log_not_contains "取消后未调用 systemctl start" 'systemctl start'
assert_file_contains "取消后状态不变" "$FAKE_STATE/svc/cron.service" 'inactive'

reset_state
run_case 'nosuchsvc\ny\n' vpscmd_svc_action start
assert_contains "启动不存在服务未执行" "$OUT" '未执行'
assert_log_not_contains "不存在服务未调用 start" 'systemctl start'

reset_state
touch "$FAKE_STATE/action_fail_cron.service"
run_case 'cron\ny\n' vpscmd_svc_action start
assert_contains "启动失败如实报告" "$OUT" '操作失败'

reset_state
put "$FAKE_STATE/action_result_nginx.service" 'failed\n'
put "$FAKE_STATE/action_rc_nginx.service" '1\n'
run_case 'nginx\ny\n' vpscmd_svc_action restart
assert_contains "重启后 failed 如实报告" "$OUT" '操作失败'
assert_contains "重启失败给出日志排查" "$OUT" 'journalctl -u nginx.service'

reset_state
run_case '' vpscmd_svc_failed
assert_contains "失败服务列表含 bad" "$OUT" 'bad.service'
: > "$FAKE_STATE/svc_failed"
run_case '' vpscmd_svc_failed
assert_contains "无失败服务如实说明" "$OUT" '没有记录启动失败'

# =====================================================================
# 02 端口与防火墙：监听/占用
# =====================================================================
reset_state
run_case '' vpscmd_fw_listening
assert_contains "监听列表含 SSH 端口" "$OUT" '27182'
assert_contains "监听列表含进程名" "$OUT" 'sshd'
assert_contains "监听不等于公网可访问提醒" "$OUT" '不等于公网能访问'

run_case '27182\n' vpscmd_fw_port_check
assert_contains "指定端口被占用" "$OUT" '有程序在监听'
run_case '12345\n' vpscmd_fw_port_check
assert_contains "指定端口未监听" "$OUT" '没有程序监听'
for badport in 0 65536 abc '22;id' ''; do
  run_case "$badport\n" vpscmd_fw_port_check
  assert_contains "非法端口 [$badport] 拒绝" "$OUT" '端口不合法'
done

# UFW 状态/规则显示：未启用与已启用
reset_state
run_case '' vpscmd_fw_ufw_status
assert_contains "UFW 未启用状态显示" "$OUT" 'Status: inactive'
run_case '' vpscmd_fw_ufw_rules
assert_contains "UFW 规则列表含 SSH 放行" "$OUT" '27182/tcp'
put "$FAKE_STATE/ufw_state" 'active\n'
run_case '' vpscmd_fw_ufw_status
assert_contains "UFW 已启用状态显示" "$OUT" 'Status: active'
assert_contains "UFW 默认策略显示" "$OUT" 'Default: deny'

# UFW 未安装（受限 PATH，无真实 ufw 漏入）
reset_state
run_case_path "$BIN_NO_UFW:$MINBIN" '' vpscmd_fw_ufw_status
assert_contains "UFW 未装状态功能不可用" "$OUT" '没有安装 UFW'
run_case_path "$BIN_NO_UFW:$MINBIN" '8080\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "UFW 未装增删规则不可用" "$OUT" '没有安装 UFW'
run_case_path "$BIN_NO_UFW:$MINBIN" '' vpscmd_fw_ufw_enable
assert_contains "UFW 未装启用不可用" "$OUT" '没有安装 UFW'
run_case_path "$BIN_NO_UFW:$MINBIN" '' vpscmd_fw_ufw_disable
assert_contains "UFW 未装关闭无需操作" "$OUT" '没有安装 UFW'

# 规则增删：TCP/UDP/双协议/重复/不存在/取消
reset_state
run_case '8080\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "开放 TCP 成功" "$OUT" '操作成功'
assert_log_contains "开放 TCP 调用 ufw allow" 'ufw allow 8080/tcp'
assert_file_contains "开放 TCP 规则落盘" "$FAKE_STATE/ufw_rules" '8080/tcp ALLOW'

reset_state
run_case '51820\ny\n' vpscmd_fw_rule_change allow udp
assert_contains "开放 UDP 成功" "$OUT" '操作成功'
assert_file_contains "开放 UDP 规则落盘" "$FAKE_STATE/ufw_rules" '51820/udp ALLOW'

reset_state
run_case '9000\ny\n' vpscmd_fw_rule_change allow both
assert_contains "同时开放双协议成功" "$OUT" '操作成功'
assert_file_contains "双协议 TCP 落盘" "$FAKE_STATE/ufw_rules" '9000/tcp ALLOW'
assert_file_contains "双协议 UDP 落盘" "$FAKE_STATE/ufw_rules" '9000/udp ALLOW'

reset_state
run_case '80\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "重复添加提示已存在" "$OUT" '已经存在'
assert_contains "重复添加未执行修改" "$OUT" '未执行'
assert_log_not_contains "重复添加未调用 ufw allow" 'ufw allow 80/tcp'

reset_state
run_case '8080\nn\n' vpscmd_fw_rule_change allow tcp
assert_contains "开放端口取消未执行" "$OUT" '未执行'
assert_log_not_contains "取消后未调用 ufw allow" 'ufw allow'

reset_state
run_case '80\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "删除 TCP 规则成功" "$OUT" '操作成功'
assert_file_not_contains "删除后规则消失" "$FAKE_STATE/ufw_rules" '80/tcp ALLOW'

reset_state
run_case '12345\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "删除不存在规则提示" "$OUT" '没有全来源放行规则'
assert_contains "删除不存在未执行" "$OUT" '未执行'
assert_log_not_contains "删除不存在未调用 delete" 'delete allow'

# 删除双协议部分成功：UDP 造一个删不掉
reset_state
printf '9000/tcp ALLOW Anywhere\n9000/tcp (v6) ALLOW Anywhere (v6)\n9000/udp ALLOW Anywhere\n9000/udp (v6) ALLOW Anywhere (v6)\n' >> "$FAKE_STATE/ufw_rules"
put "$FAKE_STATE/ufw_fail_delete" 'udp\n'
run_case '9000\ny\n' vpscmd_fw_rule_change delete both
assert_contains "删除双协议部分成功" "$OUT" '部分成功'
assert_file_not_contains "部分成功 TCP 已删" "$FAKE_STATE/ufw_rules" '9000/tcp ALLOW'
assert_file_contains "部分成功 UDP 仍在" "$FAKE_STATE/ufw_rules" '9000/udp ALLOW'

# 非法端口增删规则
reset_state
run_case '99999\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "开放非法端口拒绝" "$OUT" '端口不合法'
assert_log_not_contains "非法端口未调用 ufw allow" 'ufw allow'

# 启用 UFW：成功（SSH 证据 confirmed + 放行完整 + 默认策略可读；
# 安全网先行，启用后输入 1 且 journal 有新登录证据才取消安全网保留）
reset_state
run_case 'y\n1\n' vpscmd_fw_ufw_enable
assert_contains "启用 UFW 成功" "$OUT" '操作成功'
assert_log_contains "启用调用 ufw --force enable" 'ufw --force enable'
assert_log_contains "启用前挂 systemd-run 安全网" 'systemd-run --collect --on-active=10min'
assert_file_contains "启用后状态 active" "$FAKE_STATE/ufw_state" 'active'
# 提醒经语义换行可能在词间断行，分段核对实质：云安全组另一道门+另开终端验证+不关当前窗口
assert_contains "启用后提醒云安全组另一道门" "$OUT" '云厂商安全组是另一道门'
assert_contains "启用后提醒另开终端" "$OUT" '另开一个终端'
assert_contains "启用后提醒验证新SSH登录" "$OUT" 'SSH 登录'
assert_contains "启用后提醒不关当前窗口" "$OUT" '不要关当前窗口'
if [ ! -f "$VPSDAZI_STATE_DIR/ufw-disable.state" ]; then ok "验证后安全网状态已清"; else bad "验证后安全网状态已清"; fi

# 启用后 INPUT 跳转缺失：status allow 不算生效，partial+保留安全网
reset_state
put "$FAKE_STATE/ipt_no_jump" '1\n'
run_case 'y\n1\n' vpscmd_fw_ufw_enable
assert_contains "跳转缺失启用标部分成功" "$OUT" '部分成功'
assert_contains "跳转缺失点名跳转链" "$OUT" 'INPUT 跳转链核验未通过'
if [ -f "$VPSDAZI_STATE_DIR/ufw-disable.state" ]; then ok "跳转缺失保留安全网状态"; else bad "跳转缺失保留安全网状态"; fi

# 启用拒绝：SSH 证据不足（只有 sshd -T 一类 => partial）
reset_state
put "$FAKE_STATE/ss_listen" 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\ntcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=200,fd=6))\n'
run_case 'y\n' vpscmd_fw_ufw_enable
assert_contains "SSH 证据不足拒绝启用" "$OUT" '禁止启用'
assert_log_not_contains "证据不足未调用 enable" '--force enable'

# 启用拒绝：SSH 放行缺失
reset_state
put "$FAKE_STATE/ufw_rules" '80/tcp ALLOW Anywhere\n80/tcp (v6) ALLOW Anywhere (v6)\n'
run_case 'y\n' vpscmd_fw_ufw_enable
assert_contains "SSH 放行缺失拒绝启用" "$OUT" '放行规则不完整'
assert_log_not_contains "放行缺失未调用 enable" '--force enable'

# 启用拒绝：默认策略读不到（/etc/default/ufw 无 DEFAULT_INPUT_POLICY）
reset_state
put "$SYSROOT/etc/default/ufw" 'IPV6=yes\n' 
run_case 'y\n' vpscmd_fw_ufw_enable
assert_contains "默认策略读不到拒绝启用" "$OUT" '默认入站策略'
assert_log_not_contains "默认策略不明未调用 enable" '--force enable'

# 启用拒绝：IPv6 开关读不到（双栈无法核对）
reset_state
put "$SYSROOT/etc/default/ufw" 'DEFAULT_INPUT_POLICY="DROP"\n' 
run_case 'y\n' vpscmd_fw_ufw_enable
assert_contains "IPv6 开关不明拒绝启用" "$OUT" 'IPv6'
assert_log_not_contains "双栈不明未调用 enable" '--force enable'

# 启用：已启用不重复；状态读不到不启用；取消不启用
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
run_case '' vpscmd_fw_ufw_enable
assert_contains "UFW 已启用不重复启用" "$OUT" '已经启用'
assert_log_not_contains "已启用未调用 enable" '--force enable'

reset_state
put "$FAKE_STATE/ufw_state" 'garbage\n'
run_case 'y\n' vpscmd_fw_ufw_enable
assert_contains "UFW 状态不明拒绝启用" "$OUT" '无法确认'
assert_log_not_contains "状态不明未调用 enable" '--force enable'

reset_state
run_case 'n\n' vpscmd_fw_ufw_enable
assert_contains "启用取消未执行" "$OUT" '未执行'
assert_log_not_contains "取消后未调用 enable" '--force enable'

# Docker 在跑时启用：提醒绕过但不误判为锁 SSH
reset_state
set_svc docker.service active
run_case 'y\n1\n' vpscmd_fw_ufw_enable
assert_contains "Docker 绕过提醒" "$OUT" '绕过 UFW'
assert_contains "Docker 在跑仍可启用" "$OUT" '操作成功'

# 关闭 UFW：双确认成功 / 一次取消 / 二次取消 / 已关闭
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
run_case 'y\ny\n' vpscmd_fw_ufw_disable
assert_contains "关闭 UFW 成功" "$OUT" '操作成功'
assert_log_contains "关闭调用 ufw disable" 'ufw disable'
assert_file_contains "关闭后状态 inactive" "$FAKE_STATE/ufw_state" 'inactive'

reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
run_case 'n\n' vpscmd_fw_ufw_disable
assert_contains "关闭一次取消未执行" "$OUT" '未执行'
assert_log_not_contains "一次取消未调用 disable" 'ufw disable'

reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
run_case 'y\nn\n' vpscmd_fw_ufw_disable
assert_contains "关闭二次取消未执行" "$OUT" '未执行'
assert_log_not_contains "二次取消未调用 disable" 'ufw disable'

reset_state
run_case '' vpscmd_fw_ufw_disable
assert_contains "UFW 已关闭不重复关闭" "$OUT" '已经是关闭状态'

# =====================================================================
# 03 服务器状态（八项）
# =====================================================================
reset_state
run_case '' vpscmd_sys_basic
assert_contains "基本信息 Debian12 模拟显示" "$OUT" 'Debian GNU/Linux 12'
assert_contains "基本信息 CPU 型号" "$OUT" 'Fake CPU X1'
assert_contains "基本信息内存" "$OUT" '内存：4.0 GB'
assert_contains "基本信息 Swap" "$OUT" 'Swap：2.0 GB'
assert_contains "基本信息磁盘" "$OUT" '磁盘（根分区）'
assert_contains "基本信息运行时间" "$OUT" '3 天 0 小时 0 分'
# Ubuntu 差异：os-release 假文件模拟，仅验基本信息显示
set_os_ubuntu2404
run_case '' vpscmd_sys_basic
assert_contains "基本信息 Ubuntu 模拟显示" "$OUT" 'Ubuntu 24.04.1 LTS'
set_os_debian12

run_case '' vpscmd_sys_cpu_load
assert_contains "CPU 负载显示" "$OUT" '负载（1/5/15 分钟）：0.10 / 0.20 / 0.30'
run_case '' vpscmd_sys_memory
assert_contains "内存使用显示" "$OUT" 'Mem:'
assert_contains "内存可用显示" "$OUT" '2.4Gi'
run_case '' vpscmd_sys_swap
assert_contains "Swap 使用显示" "$OUT" '/swapfile'
put "$SYSROOT/proc/swaps" 'Filename Type Size Used Priority\n'
run_case '' vpscmd_sys_swap
assert_contains "无 Swap 如实说明" "$OUT" '没有启用 Swap'
run_case '' vpscmd_sys_disk
assert_contains "磁盘空间显示" "$OUT" 'ext4'
assert_contains "磁盘使用率显示" "$OUT" '32%'
run_case '' vpscmd_sys_top_cpu
assert_contains "CPU 高占用进程显示" "$OUT" 'fake-cpu-hog'
run_case '' vpscmd_sys_top_mem
assert_contains "内存高占用进程显示" "$OUT" 'fake-mem-hog'

# 流量采样：后台在采样间隔内改写假 /proc/net/dev，模拟计数增长。
# 间隔 0.5s：接收 +512000B => 1000.0 KB/s，发送 +256000B => 500.0 KB/s。
traffic_case() { # <第二次 net/dev 内容>；结果在 OUT
  local dev2="$TMPROOT/net-dev-2"
  printf '%b' "$1" > "$dev2"
  ( sleep 0.1; cp "$dev2" "$SYSROOT/proc/net/dev" ) &
  local bg=$!
  run_case '' vpscmd_traffic_once
  wait "$bg" 2>/dev/null
}
reset_state
traffic_case 'Inter-| Receive | Transmit\n face |bytes packets|bytes packets\n  eth0: 105369600 101000 0 0 0 0 0 0 52684800 50500 0 0 0 0 0 0\n'
assert_contains "流量采样下载速率" "$OUT" '下载 1000.0 KB/s'
assert_contains "流量采样上传速率" "$OUT" '上传 500.0 KB/s'
assert_contains "流量累计与速率分开" "$OUT" '累计接收'

# 计数器回绕：第二次计数比第一次小
reset_state
traffic_case 'Inter-| Receive | Transmit\n face |bytes packets|bytes packets\n  eth0: 1024 10 0 0 0 0 0 0 2048 20 0 0 0 0 0 0\n'
assert_contains "流量计数器回绕无法确认" "$OUT" '计数器回绕'
assert_not_contains "回绕不报假速率" "$OUT" 'KB/s'

# 接口消失 + 新接口出现
reset_state
printf '  eth1: 2097152 100 0 0 0 0 0 0 1048576 50 0 0 0 0 0 0\n' >> "$SYSROOT/proc/net/dev"
traffic_case 'Inter-| Receive | Transmit\n face |bytes packets|bytes packets\n  eth0: 105369600 101000 0 0 0 0 0 0 52684800 50500 0 0 0 0 0 0\n  eth2: 4096 10 0 0 0 0 0 0 4096 10 0 0 0 0 0 0\n'
assert_contains "流量接口消失无法确认" "$OUT" 'eth1：采样期间消失'
assert_contains "流量新接口无法确认" "$OUT" 'eth2：采样期间新出现'
# 非交互下 sys_traffic 只采样一次不循环（ASSUME_TTY 取消）
reset_state
run_case_notty '' vpscmd_sys_traffic
assert_contains "非交互流量单次采样" "$OUT" '实时网络流量'

# =====================================================================
# 04 网络检测
# =====================================================================
reset_state
run_case 'example.com\n' vpscmd_net_ping
assert_contains "Ping 成功" "$OUT" 'Ping 通'
assert_log_contains "Ping 调用假 ping" 'ping -c 4'
put "$FAKE_STATE/ping_rc" '1\n'
run_case 'example.com\n' vpscmd_net_ping
assert_contains "Ping 失败说明不等于网站打不开" "$OUT" '禁用 Ping'
reset_state
run_case 'example.com;id\n' vpscmd_net_ping
assert_contains "Ping 注入地址拒绝" "$OUT" '地址不合法'
assert_log_not_contains "Ping 注入未执行" 'ping -c'

reset_state
run_case 'example.com\n' vpscmd_net_dns
assert_contains "DNS dig A 记录" "$OUT" '93.184.216.34'
assert_contains "DNS dig AAAA 记录" "$OUT" '2606:2800'
: > "$FAKE_STATE/dig_a"; : > "$FAKE_STATE/dig_aaaa"
run_case 'example.com\n' vpscmd_net_dns
assert_contains "DNS 无记录如实说明" "$OUT" '没有查到'
# 无 dig 走 nslookup
reset_state
run_case_path "$BIN_NO_DIG:$MINBIN" 'example.com\n' vpscmd_net_dns
assert_contains "DNS nslookup 兜底" "$OUT" 'nslookup'
# 无 dig/nslookup 走 getent，必须标注系统解析不是 DNS 记录
run_case_path "$BIN_NO_DNS:$MINBIN" 'example.com\n' vpscmd_net_dns
assert_contains "DNS getent 标注系统解析" "$OUT" '系统解析结果'
assert_contains "DNS getent 不是 DNS 记录说明" "$OUT" '不是 DNS 记录查询'
assert_contains "DNS getent 结果显示" "$OUT" '93.184.216.34'
run_case 'bad_domain!\n' vpscmd_net_dns
assert_contains "DNS 非法域名拒绝" "$OUT" '域名不合法'

reset_state
run_case 'https://example.com/\n' vpscmd_net_website
assert_contains "网站访问成功" "$OUT" '网站可以访问'
assert_contains "网站状态码显示" "$OUT" 'HTTP 200'
put "$FAKE_STATE/website_rc" '7\n'
run_case 'https://example.com/\n' vpscmd_net_website
assert_contains "网站访问失败" "$OUT" '访问失败'
reset_state
run_case 'https://example.com;id\n' vpscmd_net_website
assert_contains "URL 带分号拒绝" "$OUT" '网址不合法'
assert_log_not_contains "URL 注入未调用 curl" 'curl -sS'
run_case 'ftp://example.com/\n' vpscmd_net_website
assert_contains "非 http URL 拒绝" "$OUT" '网址不合法'

# TCP：本机临时监听（只连 127.0.0.1，不外联）
reset_state
if command -v python3 >/dev/null 2>&1; then
  put "$TMPROOT/listener.py" 'import socket,sys,time\ns=socket.socket()\ns.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)\ns.bind(("127.0.0.1",0))\ns.listen(5)\nopen(sys.argv[1],"w").write(str(s.getsockname()[1]))\nend=time.time()+30\ns.settimeout(1)\nwhile time.time()<end:\n    try:\n        c,_=s.accept(); c.close()\n    except socket.timeout:\n        pass\n'
  python3 "$TMPROOT/listener.py" "$TMPROOT/listener.port" &
  LISTENER_PID=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMPROOT/listener.port" ] && break; sleep 0.2; done
  LISTEN_PORT=$(cat "$TMPROOT/listener.port" 2>/dev/null)
  run_case "127.0.0.1\n$LISTEN_PORT\n" vpscmd_net_tcp
  assert_contains "TCP 端口通" "$OUT" 'TCP 端口通'
  kill "$LISTENER_PID" 2>/dev/null; LISTENER_PID=""
  sleep 0.2
  run_case "127.0.0.1\n$LISTEN_PORT\n" vpscmd_net_tcp
  assert_contains "TCP 端口不通" "$OUT" 'TCP 连接失败'
else
  echo "skip - 无 python3，TCP 本机监听测试跳过"
fi
run_case '127.0.0.1\n99999\n' vpscmd_net_tcp
assert_contains "TCP 非法端口拒绝" "$OUT" '端口不合法'
run_case 'bad;host\n80\n' vpscmd_net_tcp
assert_contains "TCP 非法主机拒绝" "$OUT" '地址不合法'

# 双栈检查
reset_state
run_case '' vpscmd_net_ip_stack
assert_contains "双栈 IPv4 地址" "$OUT" '192.0.2.10/24'
assert_contains "双栈 IPv4 连通" "$OUT" 'IPv4 连通'
assert_contains "双栈 IPv6 地址" "$OUT" '2001:db8::10/64'
assert_contains "双栈 IPv6 连通" "$OUT" 'IPv6 连通'
: > "$FAKE_STATE/ip6_addr"
run_case '' vpscmd_net_ip_stack
assert_contains "无 IPv6 不算故障说明" "$OUT" '不算网络故障'
reset_state
put "$FAKE_STATE/ping4_rc" '1\n'
run_case '' vpscmd_net_ip_stack
assert_contains "IPv4 Ping 失败无法确认" "$OUT" 'IPv4 连通无法确认'

# 公网 IP：Cloudflare 成功 / 主失败 ipify 备选 / 非法返回 / 族不匹配 / 双失败
reset_state
run_case '' vpscmd_net_public_ip
assert_contains "公网 IPv4 Cloudflare 成功" "$OUT" '公网 IPv4：203.0.113.10（来源 Cloudflare）'
assert_contains "公网 IPv6 Cloudflare 成功" "$OUT" '公网 IPv6：2001:db8::10（来源 Cloudflare）'
assert_contains "本机地址不等于公网 IP 说明" "$OUT" '不等于公网 IP'

reset_state
put "$FAKE_STATE/curl_cf4" 'FAIL'
put "$FAKE_STATE/curl_cf6" 'FAIL'
run_case '' vpscmd_net_public_ip
assert_contains "Cloudflare 失败 ipify 备选 v4" "$OUT" '公网 IPv4：203.0.113.20（来源 ipify）'
assert_contains "Cloudflare 失败 ipify 备选 v6" "$OUT" '公网 IPv6：2001:db8::20（来源 ipify）'

reset_state
put "$FAKE_STATE/curl_cf4" 'fl=1\nip=not-an-ip\n'
put "$FAKE_STATE/curl_cf6" 'fl=1\nip=garbage\n'
run_case '' vpscmd_net_public_ip
assert_contains "Cloudflare 非法返回转 ipify" "$OUT" '来源 ipify'
assert_not_contains "非法 IP 不展示" "$OUT" 'not-an-ip'

reset_state
put "$FAKE_STATE/curl_cf4" 'fl=1\nip=2001:db8::99\n'
put "$FAKE_STATE/curl_cf6" 'fl=1\nip=203.0.113.99\n'
run_case '' vpscmd_net_public_ip
assert_contains "族不匹配 v4 转 ipify" "$OUT" '公网 IPv4：203.0.113.20'
assert_contains "族不匹配 v6 转 ipify" "$OUT" '公网 IPv6：2001:db8::20'
assert_not_contains "族不匹配地址不展示" "$OUT" '2001:db8::99'

reset_state
put "$FAKE_STATE/curl_cf4" 'FAIL'; put "$FAKE_STATE/curl_ipify4" 'FAIL'
put "$FAKE_STATE/curl_cf6" 'FAIL'; put "$FAKE_STATE/curl_ipify6" 'FAIL'
run_case '' vpscmd_net_public_ip
assert_contains "公网 IPv4 双失败无法获取" "$OUT" '公网 IPv4 无法获取'
assert_contains "公网 IPv6 双失败无法获取" "$OUT" '公网 IPv6：无法获取'
assert_not_contains "双失败不拿本机地址冒充" "$OUT" '公网 IPv4：192.0.2.10'

# =====================================================================
# 05 软件管理（APT/dpkg）
# =====================================================================
reset_state
run_case '' vpscmd_pkg_update_list
assert_contains "更新软件包列表成功" "$OUT" '操作成功'
assert_log_contains "更新列表调用 apt-get update 带 Error-Mode=any" 'apt-get -o APT::Update::Error-Mode=any update'
put "$FAKE_STATE/apt_update_rc" '100\n'
run_case '' vpscmd_pkg_update_list
assert_contains "更新软件包列表失败" "$OUT" '操作失败'

reset_state
run_case '' vpscmd_pkg_list_upgradable
assert_contains "可更新软件列表" "$OUT" 'openssl'
assert_contains "可更新数量" "$OUT" '共 2 个可更新'
: > "$FAKE_STATE/apt_upgradable"
run_case '' vpscmd_pkg_list_upgradable
assert_contains "无可更新如实说明" "$OUT" '没有可更新'

reset_state
run_case 'n\n' vpscmd_pkg_upgrade
assert_contains "升级预览显示包" "$OUT" 'openssl'
assert_contains "升级取消未执行" "$OUT" '未执行'
assert_log_not_contains "升级取消未真升级" 'apt-get upgrade -y'

reset_state
run_case 'y\n' vpscmd_pkg_upgrade
assert_contains "升级成功" "$OUT" '操作成功'
assert_log_contains "升级带--no-remove+force-confold" 'apt-get upgrade -y --no-remove -o Dpkg::Options::=--force-confold'

reset_state
touch "$FAKE_STATE/apt_upgrade_keep"
run_case 'y\n' vpscmd_pkg_upgrade
assert_contains "升级后仍有可升级为部分成功" "$OUT" '部分成功'

reset_state
: > "$FAKE_STATE/apt_upgradable"
run_case 'y\n' vpscmd_pkg_upgrade
assert_contains "无可升级不操作" "$OUT" '没有可升级'
assert_log_not_contains "无可升级未调用真升级" 'apt-get upgrade -y'

reset_state
run_case 'htop\ny\n' vpscmd_pkg_install
assert_contains "安装软件成功" "$OUT" '操作成功'
assert_log_contains "安装调用 apt-get install" 'apt-get -o Dpkg::Options::=--force-confold install -y --no-remove -- htop'
if [ -f "$FAKE_STATE/apt_installed/htop" ]; then ok "安装后 dpkg 状态落盘"; else bad "安装后 dpkg 状态落盘"; fi

reset_state
run_case 'vim\ny\n' vpscmd_pkg_install
assert_contains "已安装不重复装" "$OUT" '已经安装'
assert_log_not_contains "已安装未调用 install" 'apt-get install -y'

reset_state
run_case 'nosuchpkg\ny\n' vpscmd_pkg_install
assert_contains "包不存在如实报告" "$OUT" '找不到软件包'
assert_log_not_contains "包不存在未真安装" 'apt-get install -y'

reset_state
run_case 'htop\nn\n' vpscmd_pkg_install
assert_contains "安装取消未执行" "$OUT" '未执行'
assert_log_not_contains "安装取消未真安装" 'apt-get install -y'

reset_state
run_case 'vim\ny\ny\n' vpscmd_pkg_remove
assert_contains "卸载软件成功" "$OUT" '操作成功'
assert_log_contains "卸载调用 apt-get remove" 'apt-get remove -y -- vim'
if [ ! -f "$FAKE_STATE/apt_installed/vim" ]; then ok "卸载后 dpkg 状态消失"; else bad "卸载后 dpkg 状态消失"; fi

reset_state
run_case 'htop\ny\ny\n' vpscmd_pkg_remove
assert_contains "未安装不用卸载" "$OUT" '没有安装'
assert_log_not_contains "未安装未调用 remove" 'apt-get remove -y'

reset_state
run_case 'vim\ny\nn\n' vpscmd_pkg_remove
assert_contains "卸载二次取消未执行" "$OUT" '未执行'
assert_log_not_contains "卸载取消未真卸载" 'apt-get remove -y'

# APT 锁占用（假 fuser 返回占用）
reset_state
put "$FAKE_STATE/fuser_rc" '0\n'
run_case 'htop\ny\n' vpscmd_pkg_install
assert_contains "APT 锁占用拒绝安装" "$OUT" '正被别的进程占用'
assert_log_not_contains "锁占用未调用 install" 'apt-get install'
run_case '' vpscmd_pkg_update_list
assert_contains "APT 锁占用拒绝更新列表" "$OUT" '正被别的进程占用'
assert_log_not_contains "锁占用未调用 update" 'apt-get update'

# 非法包名/注入
reset_state
for badpkg in 'htop;id' 'htop vim' 'HTOP' '-htop' 'a'; do
  run_case "$badpkg\ny\n" vpscmd_pkg_install
  assert_contains "非法包名 [$badpkg] 拒绝" "$OUT" '包名不合法'
done
assert_log_not_contains "非法包名未调用 install" 'apt-get install -y'

# =====================================================================
# 06 日志排查
# =====================================================================
reset_state
run_case 'nginx\n' vpscmd_log_service recent
assert_contains "服务最近日志" "$OUT" 'started fake'
run_case 'nginx\n' vpscmd_log_service error
assert_contains "服务错误日志" "$OUT" 'error fake'
run_case 'nginx\n' vpscmd_log_service follow
assert_contains "服务实时日志" "$OUT" '实时日志'
run_case 'bad\n' vpscmd_log_service failed
assert_contains "服务启动失败原因含状态" "$OUT" '当前状态：启动失败'
assert_contains "服务启动失败原因含错误日志" "$OUT" 'error fake'
run_case 'nosuchsvc\n' vpscmd_log_service recent
assert_contains "日志服务不存在" "$OUT" '不存在'

reset_state
put "$FAKE_STATE/journal_mode" 'empty\n'
run_case 'nginx\n' vpscmd_log_service recent
assert_contains "日志无记录如实说明" "$OUT" '没有相关日志记录'
put "$FAKE_STATE/journal_mode" 'permission\n'
run_case 'nginx\n' vpscmd_log_service recent
assert_contains "日志权限不足如实说明" "$OUT" '权限不足'
assert_contains "权限不足不等于没错误" "$OUT" '不代表没有错误'
put "$FAKE_STATE/journal_mode" 'fail\n'
run_case '' vpscmd_log_system_error
assert_contains "日志获取失败如实说明" "$OUT" '日志无法获取'

reset_state
run_case '' vpscmd_log_system_error
assert_contains "系统错误日志" "$OUT" 'error fake'
run_case '' vpscmd_log_kernel
assert_contains "内核日志" "$OUT" 'fake kernel warning'
run_case '' vpscmd_log_oom
assert_contains "OOM 无记录如实说明" "$OUT" '没有查到 OOM 记录'
printf 'Jan 01 07:00:00 fakehost kernel: Out of memory: Killed process 4242 (fakehog)\n' >> "$FAKE_STATE/journal_kernel"
run_case '' vpscmd_log_oom
assert_contains "OOM 有记录展示" "$OUT" 'Killed process 4242'
# 无 journalctl 时 OOM 走 dmesg 兜底
reset_state
put "$FAKE_STATE/dmesg_out" 'kernel: oom-kill fake event\n'
run_case_path "$BIN_NO_JOURNAL:$MINBIN" '' vpscmd_log_oom
assert_contains "OOM dmesg 兜底" "$OUT" 'oom-kill fake'
run_case_path "$BIN_NO_JOURNAL:$MINBIN" '' vpscmd_log_system_error
assert_contains "无 journalctl 日志无法获取" "$OUT" '缺少 journalctl'

# =====================================================================
# 07 SSH、安全与时间
# =====================================================================
reset_state
run_case '' vpscmd_ssh_status
assert_contains "SSH 服务状态 active" "$OUT" 'ssh.service：active'
assert_contains "SSH 状态结论先行" "$OUT" 'SSH 实际监听端口：27182'
run_case '' vpscmd_ssh_ports
assert_contains "SSH 端口 confirmed" "$OUT" 'SSH 实际监听端口：27182'
assert_contains "SSH 端口已确认说明" "$OUT" '已确认'

# 改端口后旧窗口（li 实测）：配置+监听=30069，旧窗口会话仍是 22，
# 结论必须显示实际监听 30069 并解释会话记录，不再无法确认
reset_state
put "$FAKE_STATE/sshd_ports" '30069\n'
put "$FAKE_STATE/ss_listen" 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\ntcp LISTEN 0 4096 0.0.0.0:30069 0.0.0.0:* users:(("sshd",pid=100,fd=3))\n'
export SSH_CONNECTION='203.0.113.99 5555 192.0.2.10 22'
run_case '' vpscmd_ssh_ports
assert_contains "SSH 旧窗口结论实际监听30069" "$OUT" 'SSH 实际监听端口：30069'
assert_contains "SSH 旧窗口已确认人话" "$OUT" '已确认：配置与实际监听一致'
assert_contains "SSH 旧窗口证据分行配置" "$OUT" '生效配置：30069'
assert_contains "SSH 旧窗口证据分行监听" "$OUT" '实际监听：30069'
assert_contains "SSH 旧窗口会话解释" "$OUT" '你这个窗口是改端口前从旧端口 22 连进来的'
assert_contains "SSH 旧窗口新登录提示" "$OUT" '新登录请用 30069'
case "$OUT" in *无法确认*|*置信度*|*互相冲突*) bad "SSH 旧窗口无无法确认/置信度/冲突词" ;; *) ok "SSH 旧窗口无无法确认/置信度/冲突词" ;; esac
# 新窗口从 30069 登录：简洁显示当前会话也是 30069
export SSH_CONNECTION='203.0.113.99 5555 192.0.2.10 30069'
run_case '' vpscmd_ssh_ports
assert_contains "SSH 新窗口结论30069" "$OUT" 'SSH 实际监听端口：30069'
assert_contains "SSH 新窗口会话简写" "$OUT" '当前会话也是 30069'
case "$OUT" in *改端口前*) bad "SSH 新窗口无旧窗口解释" ;; *) ok "SSH 新窗口无旧窗口解释" ;; esac
unset SSH_CONNECTION

# partial：只有 sshd -T 一类证据
reset_state
put "$FAKE_STATE/ss_listen" 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\ntcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=200,fd=6))\n'
run_case '' vpscmd_ssh_ports
assert_contains "SSH 端口 partial" "$OUT" '部分确认'
assert_contains "SSH partial 端口值" "$OUT" 'SSH 实际监听端口：27182'

# unknown 冲突：sshd -T 27182 与 ss 监听 22 不一致
reset_state
put "$FAKE_STATE/ss_listen" 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\ntcp LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=100,fd=3))\n'
run_case '' vpscmd_ssh_ports
assert_contains "SSH 真冲突无法确认" "$OUT" 'SSH 实际监听端口：无法确认'
assert_contains "SSH 真冲突讲清不一致" "$OUT" '生效配置与实际监听不一致'
assert_contains "SSH 真冲突不猜端口" "$OUT" '不猜端口'
assert_contains "SSH 真冲突手动核对命令1" "$OUT" 'sshd -T | grep -i ^port'
assert_contains "SSH 真冲突手动核对命令2" "$OUT" 'ss -nltp | grep sshd'

# unknown 无证据
reset_state
touch "$FAKE_STATE/sshd_fail"
put "$FAKE_STATE/ss_listen" 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\n'
run_case '' vpscmd_ssh_ports
assert_contains "SSH 无证据 unknown" "$OUT" '无法确认'

# socket 激活证据 + sshd -T 一致 => confirmed
reset_state
set_svc ssh.socket active
put "$FAKE_STATE/listen_ssh.socket" '0.0.0.0:27182 (Stream)\n'
put "$FAKE_STATE/ss_listen" 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\ntcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=200,fd=6))\n'
run_case '' vpscmd_ssh_ports
assert_contains "SSH socket 证据 confirmed" "$OUT" '已确认'
assert_contains "SSH socket 证据端口" "$OUT" 'SSH 实际监听端口：27182'

# 当前会话证据单独一类 => partial，且会话列表显示
reset_state
touch "$FAKE_STATE/sshd_fail"
put "$FAKE_STATE/ss_listen" 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\n'
export SSH_CONNECTION='203.0.113.99 5555 192.0.2.10 27182'
run_case '' vpscmd_ssh_ports
assert_contains "SSH 会话证据 partial" "$OUT" '部分确认'
run_case '' vpscmd_ssh_sessions
assert_contains "登录会话 who 显示" "$OUT" 'pts/0'
assert_contains "当前 SSH 连接显示" "$OUT" '当前 SSH 连接'
unset SSH_CONNECTION

# 登录记录：journald 优先
reset_state
run_case '' vpscmd_ssh_login_history success
assert_contains "SSH 成功登录记录" "$OUT" 'Accepted publickey'
assert_contains "登录记录来源 journald" "$OUT" '数据来源：journald'
run_case '' vpscmd_ssh_login_history fail
assert_contains "SSH 失败登录记录" "$OUT" 'Failed password'
assert_contains "失败记录不全是爆破提醒" "$OUT" '不全是爆破'

# 登录记录：journald 无记录时 auth.log 兜底（sysroot 假文件）
reset_state
: > "$FAKE_STATE/journal_ssh"
put "$SYSROOT/var/log/auth.log" 'Jan 01 06:00:00 fakehost sshd[100]: Accepted password for root from 203.0.113.50 port 1111 ssh2\nJan 01 06:05:00 fakehost sshd[100]: Failed password for root from 198.51.100.9 port 2222 ssh2\n'
run_case '' vpscmd_ssh_login_history success
assert_contains "登录记录 auth.log 兜底" "$OUT" 'Accepted password'
assert_contains "登录记录来源 auth.log" "$OUT" '数据来源：/var/log/auth.log'
run_case '' vpscmd_ssh_login_history fail
assert_contains "失败记录 auth.log 兜底" "$OUT" '198.51.100.9'

# 时间显示/同步
reset_state
run_case '' vpscmd_time_show
assert_contains "时区显示 UTC" "$OUT" '时区：UTC'
assert_contains "本地时间显示" "$OUT" '本地时间：'
run_case '' vpscmd_time_sync
assert_contains "时间已同步" "$OUT" '时间已同步'
put "$FAKE_STATE/ntp_synced" 'no\n'
run_case '' vpscmd_time_sync
assert_contains "时间未同步提醒" "$OUT" '时间未同步'
: > "$FAKE_STATE/ntp_synced"
run_case '' vpscmd_time_sync
assert_contains "同步状态无法获取" "$OUT" '同步状态无法获取'

# 改时区：预设成功 / 自定义成功 / 不存在 / 已是目标 / 取消
reset_state
run_case '1\ny\n' vpscmd_time_set_timezone
assert_contains "改时区上海成功" "$OUT" '操作成功'
assert_log_contains "改时区调用 timedatectl" 'timedatectl set-timezone Asia/Shanghai'
assert_file_contains "时区状态落盘" "$FAKE_STATE/tz" 'Asia/Shanghai'

reset_state
run_case '6\nEurope/Paris\ny\n' vpscmd_time_set_timezone
assert_contains "改时区自定义成功" "$OUT" '操作成功'
assert_file_contains "自定义时区落盘" "$FAKE_STATE/tz" 'Europe/Paris'

reset_state
run_case '6\nAtlantis/Nowhere\ny\n' vpscmd_time_set_timezone
assert_contains "时区不存在拒绝" "$OUT" '不存在'
assert_log_not_contains "时区不存在未调用 set-timezone" 'set-timezone'

reset_state
put "$FAKE_STATE/tz" 'Asia/Shanghai\n'
run_case '1\ny\n' vpscmd_time_set_timezone
assert_contains "已是目标时区不修改" "$OUT" '不用修改'
assert_log_not_contains "已是目标未调用 set-timezone" 'set-timezone'

reset_state
run_case '1\nn\n' vpscmd_time_set_timezone
assert_contains "改时区取消未执行" "$OUT" '未执行'
assert_log_not_contains "取消未调用 set-timezone" 'set-timezone'

reset_state
run_case '0\n' vpscmd_time_set_timezone
assert_contains "改时区菜单取消" "$OUT" '未执行'
run_case '99\n' vpscmd_time_set_timezone
assert_contains "改时区非法选择拒绝" "$OUT" '输入不合法'

# 重启提示有/无
reset_state
run_case '' vpscmd_reboot_required
assert_contains "无重启提示如实说明" "$OUT" '没有给出重启提示'
touch "$SYSROOT/var/run/reboot-required"
put "$SYSROOT/var/run/reboot-required.pkgs" 'linux-image-fake\n'
run_case '' vpscmd_reboot_required
assert_contains "有重启提示展示" "$OUT" '系统提示需要重启'
assert_contains "重启提示相关包" "$OUT" 'linux-image-fake'

# 重启：取消 / 二次确认不通过 / 确认（假 systemctl 记录，不真重启）/ 失败
reset_state
run_case 'n\n' vpscmd_reboot
assert_contains "重启取消未执行" "$OUT" '未执行'
assert_log_not_contains "重启取消未调用 reboot" 'systemctl reboot'

reset_state
run_case 'y\nreboot\n' vpscmd_reboot
assert_contains "重启二次确认不通过" "$OUT" '二次确认未通过'
assert_log_not_contains "二次确认不通过未调用 reboot" 'systemctl reboot'

reset_state
run_case 'y\nREBOOT\n' vpscmd_reboot
assert_log_contains "重启确认调用假 systemctl reboot" 'systemctl reboot'
assert_contains "重启结果无法本会话验证" "$OUT" '无法在本会话验证'

reset_state
put "$FAKE_STATE/reboot_rc" '1\n'
run_case 'y\nREBOOT\n' vpscmd_reboot
assert_contains "重启命令失败如实报告" "$OUT" '操作失败'

# =====================================================================
# 安全边界：非交互拒绝 / 并发锁 / 注入汇总
# =====================================================================
# 非交互（管道、无假终端）：修改一律拒绝，假命令日志无执行
reset_state
run_case_notty 'cron\ny\n' vpscmd_svc_action start
assert_contains "非交互启动服务拒绝" "$OUT" '没有交互终端'
assert_log_not_contains "非交互未调用 systemctl start" 'systemctl start'

reset_state
run_case_notty '8080\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "非交互开放端口拒绝" "$OUT" '没有交互终端'
assert_log_not_contains "非交互未调用 ufw allow" 'ufw allow'

reset_state
run_case_notty 'htop\ny\n' vpscmd_pkg_install
assert_contains "非交互安装拒绝" "$OUT" '没有交互终端'
assert_log_not_contains "非交互未调用 apt install" 'apt-get install -y'

reset_state
run_case_notty 'y\nREBOOT\n' vpscmd_reboot
assert_contains "非交互重启拒绝" "$OUT" '没有交互终端'
assert_log_not_contains "非交互未调用 reboot" 'systemctl reboot'

reset_state
run_case_notty 'y\n' vpscmd_fw_ufw_enable
assert_contains "非交互启用 UFW 拒绝" "$OUT" '没有交互终端'
assert_log_not_contains "非交互未调用 enable" '--force enable'

# 并发锁：主进程先占修改锁，独立进程的修改应被拒（真实跨进程 flock）
reset_state
if state_mutation_lock; then
  OUT=$(printf 'cron\ny\n' | bash -c '
    . core/detect.sh; . core/state.sh; . core/ui.sh; . core/commands.sh
    vpscmd_svc_action start' 2>&1)
  state_mutation_unlock
  assert_contains "并发锁占用时修改被拒" "$OUT" '正在改这台机器'
  assert_log_not_contains "并发被拒未调用 systemctl start" 'systemctl start'
else
  bad "并发锁测试前置加锁"
fi
# 释放后同一修改可正常执行
run_case 'cron\ny\n' vpscmd_svc_action start
assert_contains "锁释放后修改可执行" "$OUT" '操作成功'

# 注入汇总：服务名分号 / 包名空格 / URL 分号均拒绝且无执行记录
reset_state
run_case 'nginx;systemctl reboot\n' vpscmd_svc_action restart
assert_contains "服务名注入拒绝（动作）" "$OUT" '服务名不合法'
run_case 'htop;reboot\ny\n' vpscmd_pkg_remove
assert_contains "包名注入拒绝（卸载）" "$OUT" '包名不合法'
# shellcheck disable=SC2016 # 注入用例，故意单引号字面量
run_case 'https://example.com/$(reboot)\n' vpscmd_net_website
assert_contains "URL 命令替换注入拒绝" "$OUT" '网址不合法'
assert_log_not_contains "注入汇总无 systemctl restart" 'systemctl restart'
assert_log_not_contains "注入汇总无 apt remove" 'apt-get remove'
assert_log_not_contains "注入汇总无 curl 执行" 'curl -sS'
assert_log_not_contains "全程无真 reboot 假命令外调用" 'reboot '



# ---------- 对抗审阅回归 ----------
# active 状态增删规则（verbose 格式）
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
run_case '8080\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "active开放端口成功" "$OUT" '操作成功'
run_case '8080\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "active删除规则成功" "$OUT" '操作成功'
# SSH 证据 unknown + active 删 TCP 拒绝
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/sshd_ports" ''
put "$FAKE_STATE/ss_listen" 'tcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=200,fd=6))\n'
run_case '8080\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "SSH证据unknown删规则拒绝" "$OUT" '拒绝删除'
# target 单元拒绝启停
reset_state
run_case 'poweroff.target\ny\n' vpscmd_svc_action start
assert_contains "poweroff.target拒绝" "$OUT" '拒绝操作'
assert_log_not_contains "poweroff未执行" 'systemctl start poweroff'
run_case 'multi-user.target\ny\n' vpscmd_svc_action stop
assert_contains "multi-user.target拒绝" "$OUT" '拒绝操作'
# 安装连带关键包拒绝
reset_state
put "$FAKE_STATE/apt_install_extra" 'systemd\n'
run_case 'somepkg2\n' vpscmd_pkg_install
assert_contains "安装连带关键包拒绝" "$OUT" '连带卸载关键包'

# ---------- 防误操作保护分级 ----------
# 删 SSH 放行规则：UFW 启用中直接拒绝
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
run_case '27182\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "删SSH规则启用中拒绝" "$OUT" '拒绝删除'
assert_log_not_contains "删SSH规则未调用delete" 'delete allow'
# 删 SSH 规则未启用：警告+二次确认，取消不删
reset_state
run_case '27182\nn\n' vpscmd_fw_rule_change delete tcp
assert_contains "删SSH规则未启用警告" "$OUT" 'SSH 登录端口'
assert_log_not_contains "删SSH规则取消未delete" 'delete allow'
# 开放端口明说所有来源
reset_state
run_case '8081\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "开放端口明说所有来源" "$OUT" '所有来源都能连'
# 停关键服务 ssh：红色警告+二次确认，一次确认后取消不执行
reset_state
run_case 'ssh\ny\nn\n' vpscmd_svc_action stop
assert_contains "停ssh关键警告" "$OUT" '关键服务'
assert_log_not_contains "停ssh二次取消未执行" 'systemctl stop'
# 重启 ssh 二次确认后执行
reset_state
run_case 'ssh\ny\ny\n' vpscmd_svc_action restart
assert_contains "重启ssh成功" "$OUT" '操作成功'
# 卸关键包直接拒绝并给正规路径
reset_state
touch "$FAKE_STATE/apt_installed/openssh-server"
run_case 'openssh-server\n' vpscmd_pkg_remove
assert_contains "卸关键包拒绝" "$OUT" '拒绝卸载'
assert_contains "卸关键包给正规路径" "$OUT" '救援模式'
assert_log_not_contains "卸关键包未调用remove" 'apt-get remove'
# 连带关键包拒绝（模拟预览 Remv 含 systemd）
reset_state
touch "$FAKE_STATE/apt_installed/somepkg"
put "$FAKE_STATE/apt_remove_extra" 'systemd\n'
run_case 'somepkg\n' vpscmd_pkg_remove
assert_contains "连带关键包拒绝" "$OUT" '连带'
assert_log_not_contains "连带关键包未remove" 'apt-get remove -y'


# shellcheck disable=SC2015,SC2181
# --- 3.0.1 回归：UFW 裸规则首匹配 / 网站状态码 / NEEDRESTART / 关键包分档 ---
printf '22 DENY IN Anywhere\n22/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_rules 22 tcp active >/dev/null; [ $? -eq 3 ] && ok "裸DENY在前遮蔽同端口" || bad "裸DENY在前遮蔽同端口"
printf '22 ALLOW IN Anywhere\n' | vpscmd_ufw_parse_rules 22 udp active >/dev/null; [ $? -eq 0 ] && ok "裸端口覆盖udp" || bad "裸端口覆盖udp"
printf 'OpenSSH ALLOW IN Anywhere\n' | vpscmd_ufw_parse_rules 22 tcp active >/dev/null; [ $? -eq 0 ] && ok "OpenSSH应用名识别" || bad "OpenSSH应用名识别"
printf '22 (v6) ALLOW IN Anywhere (v6)\n' | vpscmd_ufw_parse_rules 22 tcp active v6only >/dev/null; [ $? -eq 0 ] && ok "裸v6放行识别" || bad "裸v6放行识别"
printf 'ufw deny 22\nufw allow 22/tcp\n' | vpscmd_ufw_parse_rules 22 tcp inactive >/dev/null; [ $? -eq 3 ] && ok "inactive裸deny遮蔽" || bad "inactive裸deny遮蔽"
printf '22/tcp (v6) ALLOW IN Anywhere (v6)\n' | vpscmd_ufw_parse_rules 22 tcp active >/dev/null; [ $? -eq 1 ] && ok "B7 默认排除IPv6行" || bad "B7 默认排除IPv6行"
printf '22/tcp (v6) DENY IN Anywhere (v6)\n22/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_rules 22 tcp active >/dev/null; [ $? -eq 0 ] && ok "B7 v6拒绝不遮蔽v4放行" || bad "B7 v6拒绝不遮蔽v4放行"
printf '22/tcp DENY IN Anywhere\n22/tcp (v6) ALLOW IN Anywhere (v6)\n' | vpscmd_ufw_parse_rules 22 tcp active v6only >/dev/null; [ $? -eq 0 ] && ok "B7 v4拒绝不遮蔽v6放行" || bad "B7 v4拒绝不遮蔽v6放行"
printf '22/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_rules 22 tcp active v6only >/dev/null; [ $? -eq 1 ] && ok "B7 v6only不认v4行" || bad "B7 v6only不认v4行"
out=$(vpscmd_http_classify 404 ""); case "$out" in *"页面不存在"*) ok "网站404分类" ;; *) bad "网站404分类" ;; esac
out=$(vpscmd_http_classify 503 ""); case "$out" in *"对方出故障"*) ok "网站5xx分类" ;; *) bad "网站5xx分类" ;; esac
out=$(vpscmd_http_classify 200 ""); case "$out" in *"可以访问"*) ok "网站2xx分类" ;; *) bad "网站2xx分类" ;; esac
if grep -q 'NEEDRESTART_MODE=a' core/commands.sh; then bad "commands NEEDRESTART=l"; else ok "commands NEEDRESTART=l"; fi
out=$(vpscmd_pkg_remove_refuse ufw "" 2>&1); case "$out" in *"无法开机"*) bad "ufw拒绝文案不吓唬" ;; *"手动卸载"*) ok "ufw拒绝文案分档给手动法" ;; *) bad "ufw拒绝文案分档给手动法" ;; esac

# --- 批次C 回归：装包尾随+/-拒绝、--no-remove、预览Remv拒绝、UFW IPV6确认后才改 ---
for badpkg in 'htop-' 'htop+' 'g++' 'vim.'; do
  if vpscmd_valid_package "$badpkg"; then bad "C2 尾随符号包名拒绝 [$badpkg]"; else ok "C2 尾随符号包名拒绝 [$badpkg]"; fi
done
for goodpkg in 'htop' 'bind9-dnsutils' 'libstdc++6' 'python3.11'; do
  if vpscmd_valid_package "$goodpkg"; then ok "C2 正常包名放行 [$goodpkg]"; else bad "C2 正常包名放行 [$goodpkg]"; fi
done
reset_state
run_case 'htop-\ny\n' vpscmd_pkg_install
assert_contains "C2 尾随减号人话拒绝" "$OUT" '包名不合法'
assert_log_not_contains "C2 尾随减号未调用install" 'apt-get install'
# 预览出现 Remv（非关键包也拒）：安装菜单永不卸载
reset_state
put "$FAKE_STATE/apt_install_extra" 'someoldpkg\n'
run_case 'htop\ny\n' vpscmd_pkg_install
assert_contains "C2 预览Remv拒绝安装" "$OUT" '永不卸载'
assert_log_not_contains "C2 预览Remv未真安装" 'apt-get install -y'
# 正常安装带 --no-remove（模拟与正式）
reset_state
run_case 'htop\ny\n' vpscmd_pkg_install
assert_log_contains "C2 模拟带--no-remove" 'apt-get -s install --no-remove'
assert_log_contains "C2 正式安装带--no-remove+force-confold" 'apt-get -o Dpkg::Options::=--force-confold install -y --no-remove -- htop'

# C6 UFW：IPV6=no+有全局IPv6，取消确认真不改配置
reset_state
put "$SYSROOT/etc/default/ufw" 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n'
run_case 'n\n' vpscmd_fw_ufw_enable
assert_file_contains "C6 取消后IPV6仍为no" "$SYSROOT/etc/default/ufw" 'IPV6=no'
assert_file_not_contains "C6 取消后IPV6未改yes" "$SYSROOT/etc/default/ufw" 'IPV6=yes'
# C6 启用失败恢复 IPV6 原配置
reset_state
put "$SYSROOT/etc/default/ufw" 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n'
touch "$FAKE_STATE/ufw_enable_fail"
run_case 'y\n' vpscmd_fw_ufw_enable
assert_file_contains "C6 启用失败IPV6恢复no" "$SYSROOT/etc/default/ufw" 'IPV6=no'
assert_contains "C6 启用失败说明已恢复" "$OUT" '已恢复'
# C6 启用成功才改开 IPV6（IPV6=no 时期规则只有 v4、无 v6 tuple）
reset_state
put "$SYSROOT/etc/default/ufw" 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n'
put "$FAKE_STATE/ufw_rules" '27182/tcp ALLOW Anywhere\n80/tcp ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
run_case 'y\n1\n' vpscmd_fw_ufw_enable
assert_file_contains "C6 启用成功IPV6改yes" "$SYSROOT/etc/default/ufw" 'IPV6=yes'



# --- 5.2.0 Fail2ban 白名单拼接核查 + SSH 生效展示 ---
out=$(printf 'The jail sshd has the following IP addresses in ignoreip list:\n127.0.0.1/8\n::1\n' | vpscmd_f2b_ignoreip_parse)
[ "$out" = "127.0.0.1/8 ::1" ] && ok "白名单逐行拼接带空格" || bad "白名单逐行拼接带空格（$out）"
out=$(printf '127.0.0.1/8::1\n' | vpscmd_f2b_ignoreip_parse)
[ "$out" = "127.0.0.1/8 ::1" ] && ok "白名单粘连文本拆开不粘连" || bad "白名单粘连文本拆开不粘连（$out）"
out=$(printf 'ignoreip = 127.0.0.1/8, ::1, 10.0.0.0/8, 127.0.0.1/8\n' | vpscmd_f2b_ignoreip_parse)
[ "$out" = "127.0.0.1/8 ::1 10.0.0.0/8" ] && ok "白名单逗号分隔去重" || bad "白名单逗号分隔去重（$out）"
# 实际生效值优先：假 fail2ban-client 逐行输出
reset_state
cat > "$FAKEBIN/fail2ban-client" <<'EOF'
#!/bin/sh
if [ "$1" = "get" ] && [ "$3" = "ignoreip" ]; then
  printf 'The jail sshd has the following IP addresses in ignoreip list:\n127.0.0.1/8\n::1\n'
  exit 0
fi
exit 1
EOF
chmod +x "$FAKEBIN/fail2ban-client"
run_case '' vpscmd_f2b_whitelist_display
assert_contains "白名单展示实际生效值" "$OUT" 'Fail2ban 白名单（实际生效，不会被封）：127.0.0.1/8 ::1'
assert_not_contains "白名单展示不粘连" "$OUT" '127.0.0.1/8::1'
# 服务没运行：读 jail 配置并标明配置值
cat > "$FAKEBIN/fail2ban-client" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$FAKEBIN/fail2ban-client"
mkdir -p "$SYSROOT/etc/fail2ban/jail.d"
put "$SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" '[sshd]\nignoreip = 127.0.0.1/8 ::1\n'
run_case '' vpscmd_f2b_whitelist_display
assert_contains "白名单展示配置值标明未生效" "$OUT" '配置值，服务未运行不算生效）：127.0.0.1/8 ::1'
rm -f "$FAKEBIN/fail2ban-client"
# SSH 状态页：最终生效密码登录 + 白名单 + 术语只解释一次
# shellcheck disable=SC1091
. core/toolbox.sh
reset_state
mkdir -p "$SYSROOT/etc/ssh" "$SYSROOT/etc/fail2ban/jail.d"
put "$SYSROOT/etc/ssh/sshd_config" 'Port 27182\n'
put "$SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" '[sshd]\nignoreip = 127.0.0.1/8 ::1\n'
run_case '' vpscmd_ssh_status
assert_contains "SSH状态页白名单与配置一致" "$OUT" '127.0.0.1/8 ::1'
assert_not_contains "SSH状态页白名单不粘连" "$OUT" '127.0.0.1/8::1'
assert_contains "SSH状态页密码登录最终生效行" "$OUT" '密码登录（最终生效'
assert_contains "SSH状态页 Fail2ban 术语首次解释" "$OUT" 'Fail2ban 是防爆破的'
run_case '' vpscmd_ssh_status
assert_not_contains "SSH状态页术语不重复刷屏" "$OUT" 'Fail2ban 是防爆破的'

# 对抗审阅：show added 成功为空=确证无规则(rc1)，读不到=rc2；遗留 state 任意 timer 状态阻断启用
reset_state
put "$FAKE_STATE/ufw_state" 'inactive\n'
put "$FAKE_STATE/ufw_rules" ''
OUT=$(vpscmd_ufw_rule_exists 27182 tcp; echo "rc=$?")
assert_contains "审阅 show added空确证无规则" "$OUT" "rc=1"
reset_state
mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=vpsdazi-ufw-restore-old\ndeadline_epoch=%s\n' "$(( $(date +%s) - 60 ))" > "$VPSDAZI_STATE_DIR/ufw-disable.state"
run_case 'y\n' vpscmd_fw_ufw_enable
assert_contains "审阅 遗留UFW state过期仍阻断启用" "$OUT" "仍待恢复"
assert_log_not_contains "审阅 遗留state未调用enable" '--force enable'
if [ -f "$VPSDAZI_STATE_DIR/ufw-disable.state" ]; then ok "审阅 遗留state不删"; else bad "审阅 遗留state不删"; fi
assert_not_contains "审阅 遗留提示不给裸停timer" "$OUT" "systemctl stop"

# --- 7.0.0 分工B：一#1/#3/#7 UFW v6 启用前补齐/删除规则名/原子 sed ---
# 一#1a IPV6=no->yes：SSH 只有 v4，启用前先补 v6 再 enable（日志顺序）
reset_state
put "$SYSROOT/etc/default/ufw" 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n'
put "$FAKE_STATE/ufw_rules" '27182/tcp ALLOW Anywhere\n80/tcp ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
run_case 'y\n1\n' vpscmd_fw_ufw_enable
assert_contains "B一#1 IPV6=no补v6后启用成功" "$OUT" '操作成功'
assert_file_contains "B一#1 补出SSH v6行" "$FAKE_STATE/ufw_rules" '27182/tcp (v6) ALLOW Anywhere (v6)'
assert_file_contains "B一#1 user6 tuple落盘" "$SYSROOT/etc/ufw/user6.rules" 'allow tcp 27182'
_allow_ln=$(grep -n '^ufw allow 27182/tcp$' "$FAKE_LOG" | head -n1 | cut -d: -f1)
_enable_ln=$(grep -n '^ufw --force enable$' "$FAKE_LOG" | head -n1 | cut -d: -f1)
if [ -n "$_allow_ln" ] && [ -n "$_enable_ln" ] && [ "$_allow_ln" -lt "$_enable_ln" ]; then ok "B一#1 补v6在enable之前"; else bad "B一#1 补v6在enable之前（allow=$_allow_ln enable=$_enable_ln）"; fi
# 一#1b IPV6 已 yes 缺 v6：同样启用前补齐
reset_state
put "$FAKE_STATE/ufw_rules" '27182/tcp ALLOW Anywhere\n80/tcp ALLOW Anywhere\n80/tcp (v6) ALLOW Anywhere (v6)\n'
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 80 ::/0 any ::/0 in\n'
run_case 'y\n1\n' vpscmd_fw_ufw_enable
assert_contains "B一#1 IPV6=yes缺v6补齐启用成功" "$OUT" '操作成功'
assert_log_contains "B一#1 已yes也先补规则" 'ufw allow 27182/tcp'
assert_file_contains "B一#1 已yes补出v6行" "$FAKE_STATE/ufw_rules" '27182/tcp (v6) ALLOW'
# 一#1c 补齐命令失败：中止、不 enable、IPV6 恢复 no、不挂安全网
reset_state
put "$SYSROOT/etc/default/ufw" 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n'
put "$FAKE_STATE/ufw_rules" '27182/tcp ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
put "$FAKE_STATE/ufw_fail_allow" 'tcp\n'
run_case 'y\n' vpscmd_fw_ufw_enable
assert_contains "B一#1 补v6失败中止说明" "$OUT" '没有启用'
assert_log_not_contains "B一#1 补v6失败未enable" '--force enable'
assert_log_not_contains "B一#1 补v6失败未挂安全网" 'systemd-run --collect'
assert_file_contains "B一#1 补v6失败IPV6恢复no" "$SYSROOT/etc/default/ufw" 'IPV6=no'
assert_file_not_contains "B一#1 补v6失败IPV6未留yes" "$SYSROOT/etc/default/ufw" 'IPV6=yes'
assert_file_contains "B一#1 补v6失败状态仍inactive" "$FAKE_STATE/ufw_state" 'inactive'
# 一#1d 补齐命令成功但复验不到 v6 tuple：同样中止恢复（不假通过）
reset_state
put "$SYSROOT/etc/default/ufw" 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n'
put "$FAKE_STATE/ufw_rules" '27182/tcp ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
touch "$FAKE_STATE/ufw_no_v6"
run_case 'y\n' vpscmd_fw_ufw_enable
assert_contains "B一#1 复验不到v6中止" "$OUT" '没有启用'
assert_log_not_contains "B一#1 复验失败未enable" '--force enable'
assert_file_contains "B一#1 复验失败IPV6恢复no" "$SYSROOT/etc/default/ufw" 'IPV6=no'
# 一#1e SSH 规则是 OpenSSH 应用名：按原形式补 v6，不另加 22/tcp
reset_state
put "$FAKE_STATE/sshd_ports" '22\n'
put "$FAKE_STATE/ss_listen" 'tcp LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=100,fd=3))\n'
put "$FAKE_STATE/ufw_rules" 'OpenSSH ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
run_case 'y\n1\n' vpscmd_fw_ufw_enable
assert_contains "B一#1 OpenSSH补v6启用成功" "$OUT" '操作成功'
assert_log_contains "B一#1 按OpenSSH形式补" 'ufw allow OpenSSH'
assert_log_not_contains "B一#1 不另加22/tcp" 'ufw allow 22/tcp'
assert_file_contains "B一#1 OpenSSH v6行" "$FAKE_STATE/ufw_rules" 'OpenSSH (v6) ALLOW Anywhere (v6)'
# 一#1f fw_rule_change 横扫：已有 v4 缺 v6 时 allow 补齐（inactive+active）
reset_state
put "$FAKE_STATE/ufw_rules" '8080/tcp ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
run_case '8080\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "B一#1 增删入口补v6成功" "$OUT" '操作成功'
assert_file_contains "B一#1 增删入口补出v6" "$FAKE_STATE/ufw_rules" '8080/tcp (v6) ALLOW'
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/ufw_rules" '8080/tcp ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
run_case '8080\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "B一#1 active缺v6补齐成功" "$OUT" '操作成功'
assert_file_contains "B一#1 active补出v6" "$FAKE_STATE/ufw_rules" '8080/tcp (v6) ALLOW'
# 一#1g IPV6=no 开放端口：只加 v4 并明说，不假装双栈
reset_state
put "$SYSROOT/etc/default/ufw" 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n'
run_case '8080\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "B一#1 IPV6=no开放成功" "$OUT" '操作成功'
assert_contains "B一#1 IPV6=no明说只加IPv4" "$OUT" '只加 IPv4 规则'
assert_file_not_contains "B一#1 IPV6=no不加v6行" "$FAKE_STATE/ufw_rules" '8080/tcp (v6)'
# 一#3 删除漏 ssh/OpenSSH/裸端口/limit 形式
reset_state
put "$FAKE_STATE/ufw_rules" 'OpenSSH ALLOW Anywhere\nOpenSSH (v6) ALLOW Anywhere (v6)\n'
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 22 ::/0 any ::/0 OpenSSH - in\n'
run_case '22\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "B一#3 删OpenSSH成功" "$OUT" '操作成功'
assert_log_contains "B一#3 按OpenSSH删" 'ufw --force delete allow OpenSSH'
assert_file_not_contains "B一#3 OpenSSH规则已删净" "$FAKE_STATE/ufw_rules" 'OpenSSH'
reset_state
put "$FAKE_STATE/ufw_rules" 'ssh LIMIT Anywhere\nssh (v6) LIMIT Anywhere (v6)\n'
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### limit tcp 22 ::/0 any ::/0 ssh - in\n'
run_case '22\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "B一#3 删ssh limit成功" "$OUT" '操作成功'
assert_log_contains "B一#3 按ssh limit删" 'ufw --force delete limit ssh'
assert_file_not_contains "B一#3 ssh规则已删净" "$FAKE_STATE/ufw_rules" 'ssh LIMIT'
reset_state
put "$FAKE_STATE/ufw_rules" '8080 ALLOW Anywhere\n8080 (v6) ALLOW Anywhere (v6)\n'
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow any 8080 ::/0 any ::/0 in\n'
run_case '8080\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "B一#3 删裸端口成功" "$OUT" '操作成功'
assert_file_not_contains "B一#3 裸端口规则已删净" "$FAKE_STATE/ufw_rules" '8080'
# 一#3b 只有 v6 行时 delete 也要删（active）
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/ufw_rules" '8080/tcp (v6) ALLOW Anywhere (v6)\n'
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 8080 ::/0 any ::/0 in\n'
run_case '8080\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "B一#3 只有v6行删除成功" "$OUT" '操作成功'
assert_file_not_contains "B一#3 v6行已删净" "$FAKE_STATE/ufw_rules" '8080'
# 一#1h tuple 复验：来源限定不算全放行、deny 首条遮蔽
reset_state
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 27182 ::/0 any 2001:db8::/32 in\n'
vpscmd_ufw_v6_tuple_state 27182 tcp; [ $? -eq 1 ] && ok "B一#1 来源限定tuple不算全放行" || bad "B一#1 来源限定tuple不算全放行"
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### deny tcp 27182 ::/0 any ::/0 in\n### tuple ### allow tcp 27182 ::/0 any ::/0 in\n'
vpscmd_ufw_v6_tuple_state 27182 tcp; [ $? -eq 3 ] && ok "B一#1 tuple deny首条遮蔽" || bad "B一#1 tuple deny首条遮蔽"
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### limit any 8080 ::/0 any ::/0 in\n'
vpscmd_ufw_v6_tuple_state 8080 udp; [ $? -eq 0 ] && [ "$VPSCMD_V6_TUPLE_KIND" = "limit" ] && ok "B一#1 裸端口tuple覆盖udp" || bad "B一#1 裸端口tuple覆盖udp"
# 一#7 原子 sed：软链接不顶掉、权限保留、失败不改原文件无残留
reset_state
mkdir -p "$TMPROOT/atomic"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$TMPROOT/atomic/real-ufw"
chmod 640 "$TMPROOT/atomic/real-ufw"
ln -s "$TMPROOT/atomic/real-ufw" "$TMPROOT/atomic/link-ufw"
_owner_before=$(stat -c %u:%g "$TMPROOT/atomic/real-ufw")
if vpscmd_atomic_sed "$TMPROOT/atomic/link-ufw" -E 's/^[[:space:]]*IPV6[[:space:]]*=.*/IPV6=yes/'; then ok "B一#7 原子sed执行成功"; else bad "B一#7 原子sed执行成功"; fi
if [ -L "$TMPROOT/atomic/link-ufw" ]; then ok "B一#7 软链接未被顶掉"; else bad "B一#7 软链接未被顶掉"; fi
assert_file_contains "B一#7 链接目标已改" "$TMPROOT/atomic/real-ufw" 'IPV6=yes'
if [ "$(stat -c %a "$TMPROOT/atomic/real-ufw")" = "640" ]; then ok "B一#7 权限640保留"; else bad "B一#7 权限640保留（$(stat -c %a "$TMPROOT/atomic/real-ufw")）"; fi
if [ "$(stat -c %u:%g "$TMPROOT/atomic/real-ufw")" = "$_owner_before" ]; then ok "B一#7 owner保留"; else bad "B一#7 owner保留"; fi
printf 'IPV6=no\n' > "$TMPROOT/atomic/fail-ufw"; chmod 600 "$TMPROOT/atomic/fail-ufw"
if vpscmd_atomic_sed "$TMPROOT/atomic/fail-ufw" -E 's/[/x/' 2>/dev/null; then bad "B一#7 坏sed应失败"; else ok "B一#7 坏sed应失败"; fi
assert_file_contains "B一#7 坏sed原文件不变" "$TMPROOT/atomic/fail-ufw" 'IPV6=no'
if ls "$TMPROOT/atomic"/.vpsdazi-sed.* >/dev/null 2>&1; then bad "B一#7 失败无临时残留"; else ok "B一#7 失败无临时残留"; fi
# 一#7b 启用翻 IPV6 走原子写：/etc/default/ufw 是软链接时链接保留
reset_state
put "$SYSROOT/etc/default/real-ufw" 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n'
chmod 640 "$SYSROOT/etc/default/real-ufw"
rm -f "$SYSROOT/etc/default/ufw"
ln -s "$SYSROOT/etc/default/real-ufw" "$SYSROOT/etc/default/ufw"
put "$FAKE_STATE/ufw_rules" '27182/tcp ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
run_case 'y\n1\n' vpscmd_fw_ufw_enable
assert_contains "B一#7 软链接配置启用成功" "$OUT" '操作成功'
if [ -L "$SYSROOT/etc/default/ufw" ]; then ok "B一#7 启用后软链接保留"; else bad "B一#7 启用后软链接保留"; fi
assert_file_contains "B一#7 链接目标IPV6=yes" "$SYSROOT/etc/default/real-ufw" 'IPV6=yes'
if [ "$(stat -c %a "$SYSROOT/etc/default/real-ufw")" = "640" ]; then ok "B一#7 启用后权限保留"; else bad "B一#7 启用后权限保留"; fi

# 一#6 横扫：commands 侧 safety-check After 同含 ufw/ssh.socket/sshd.socket
reset_state
if vpscmd_ufw_safety_boot_install; then ok "一#6 commands safety-check boot install成功"; else bad "一#6 commands safety-check boot install成功"; fi
assert_file_contains "一#6 commands safety-check After含ufw" "$SYSROOT/etc/systemd/system/vpsdazi-safety-check.service" 'ufw.service'
assert_file_contains "一#6 commands safety-check After含ssh.socket" "$SYSROOT/etc/systemd/system/vpsdazi-safety-check.service" 'ssh.socket'
assert_file_contains "一#6 commands safety-check After含sshd.socket" "$SYSROOT/etc/systemd/system/vpsdazi-safety-check.service" 'sshd.socket'

# 对抗审阅 P1-3/P2-5/P2-10 commands 回归
reset_state
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 22 ::/0 any ::/0 OpenSSH - in\n'
vpscmd_ufw_v6_tuple_state 22 tcp; [ $? -eq 0 ] && ok "P1-3 commands真机OpenSSH tuple算全来源" || bad "P1-3 commands真机OpenSSH tuple算全来源"
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 22 ::/0 any ::/0 OpenSSH - in_eth0\n'
vpscmd_ufw_v6_tuple_state 22 tcp; [ $? -eq 1 ] && ok "P1-3 commands tuple带接口不算全来源" || bad "P1-3 commands tuple带接口不算全来源"
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 22 ::/0 1234 ::/0 in\n'
vpscmd_ufw_v6_tuple_state 22 tcp; [ $? -eq 1 ] && ok "P1-3 commands tuple sport非any不算" || bad "P1-3 commands tuple sport非any不算"
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 22 ::/0 any ::/0 out\n### tuple ### allow tcp 22 ::/0 any ::/0 in\n'
vpscmd_ufw_v6_tuple_state 22 tcp; [ $? -eq 0 ] && ok "P1-3 commands out tuple跳过后in算" || bad "P1-3 commands out tuple跳过后in算"
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/ufw_rules" '22/tcp on eth0 ALLOW IN Anywhere\n'
vpscmd_ufw_parse_rules 22 tcp active < "$FAKE_STATE/ufw_rules"; [ $? -eq 1 ] && ok "P2-5 commands on接口不算全来源" || bad "P2-5 commands on接口不算全来源"
put "$FAKE_STATE/ufw_rules" '22/tcp on eth0 DENY IN Anywhere\n22/tcp ALLOW IN Anywhere\n'
vpscmd_ufw_parse_rules 22 tcp active < "$FAKE_STATE/ufw_rules"; [ $? -eq 0 ] && ok "P2-5 commands on接口DENY不遮蔽全来源" || bad "P2-5 commands on接口DENY不遮蔽全来源"
# P2-10 IPV6=no 删除后 user6 残留不报成功
reset_state
put "$SYSROOT/etc/default/ufw" 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n'
put "$FAKE_STATE/ufw_rules" '8080/tcp ALLOW Anywhere\n'
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 8080 ::/0 any ::/0 in\n'
run_case '8080\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "P2-10 user6残留明说" "$OUT" 'user6.rules'
case "$OUT" in *"操作成功"*) bad "P2-10 user6残留不报成功" ;; *) ok "P2-10 user6残留不报成功" ;; esac
# P2-10 裸规则删单协议明说连带另一协议
reset_state
put "$FAKE_STATE/ufw_rules" '8080 ALLOW Anywhere\n8080 (v6) ALLOW Anywhere (v6)\n'
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow any 8080 ::/0 any ::/0 in\n'
run_case '8080\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "P2-10 裸规则删tcp明说连带UDP" "$OUT" '同时覆盖 TCP 和 UDP'
assert_contains "P2-10 删除成功文案" "$OUT" '放行规则已删除'


# --- 7.0.1 B2/B7/D1/D3/A2/D2/F2 回归 ---
# B2 分类器：anywhere/restricted-only/none/blocked/unknown
out=$(printf '22/tcp ALLOW IN 203.0.113.0/24\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "B2 来源限定判 restricted-only" "$out" 'restricted-only allow 22/tcp exact'
out=$(printf '22/tcp ALLOW IN 203.0.113.0/24\n22/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "B2 限定后全来源判 anywhere" "$out" 'anywhere allow 22/tcp exact'
out=$(printf 'ufw allow from 203.0.113.0/24 to any port 22 proto tcp\n' | vpscmd_ufw_parse_classify 22 tcp inactive)
assert_contains "B2 inactive 扩展语法限定" "$out" 'restricted-only'
out=$(printf 'ufw allow from any to any port 22 proto tcp\n' | vpscmd_ufw_parse_classify 22 tcp inactive)
assert_contains "B2 inactive from any 判 anywhere" "$out" 'anywhere'
out=$(printf '80/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "B2 无相关判 none" "$out" 'none'
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/ufw_rules" '27182/tcp ALLOW 203.0.113.0/24\n'
out=$(vpscmd_ufw_rule_classify 27182 tcp)
assert_contains "B2 活查询 restricted-only" "$out" 'restricted-only'
put "$FAKE_STATE/ufw_state" 'weird\n'
out=$(vpscmd_ufw_rule_classify 27182 tcp)
assert_contains "B2 活查询读不到判 unknown" "$out" 'unknown'
# B2 开放已有来源限定规则：明示扩大来源（确认前可见，取消不改）
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/ufw_rules" '8080/tcp ALLOW 203.0.113.0/24\n8080/tcp (v6) ALLOW 2001:db8::/32\n'
run_case '8080\nn\n' vpscmd_fw_rule_change allow tcp
assert_contains "B2 开放限定规则明示扩大" "$OUT" '扩大到所有 IP'
assert_log_not_contains "B2 取消后未新增全来源" 'ufw allow 8080/tcp'
# B7 范围/多端口首匹配 covering
out=$(printf '8000:8010/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_classify 8005 tcp active)
assert_contains "B7 范围放行 covering" "$out" 'anywhere allow 8000:8010/tcp covering'
out=$(printf '22,80/tcp DENY IN Anywhere\n22/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "B7 多端口 DENY 首匹配 blocked" "$out" 'blocked deny 22,80/tcp covering'
printf '8000:8010/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_rules 8005 tcp active >/dev/null; [ $? -eq 0 ] && ok "B7 范围首匹配 rc0" || bad "B7 范围首匹配 rc0"
out=$(printf 'ufw allow 8000:8010/tcp\n' | vpscmd_ufw_parse_classify 8005 tcp inactive)
assert_contains "B7 inactive 范围 covering" "$out" 'covering'
# D3 FWD/OUT 不是入站
printf '22/tcp ALLOW FWD Anywhere\n' | vpscmd_ufw_parse_rules 22 tcp active >/dev/null; [ $? -eq 1 ] && ok "D3 FWD 不算入站放行" || bad "D3 FWD 不算入站放行"
out=$(printf '22/tcp DENY FWD Anywhere\n22/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "D3 FWD DENY 不遮蔽入站" "$out" 'anywhere'
out=$(printf 'ufw route allow 22/tcp\n' | vpscmd_ufw_parse_classify 22 tcp inactive)
assert_contains "D3 route 规则不算入站" "$out" 'none'
# 全表扫描：exact 之后藏着裸规则/covering 也查到
out=$(printf '8080/udp ALLOW IN Anywhere\n8080 ALLOW IN Anywhere\n' | vpscmd_ufw_parse_scan 8080 udp active)
assert_contains "D1 全表扫描查到 exact 后裸规则" "$out" 'bare=yes'
out=$(printf '8080/tcp ALLOW IN Anywhere\n8000:9000/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_scan 8080 tcp active)
assert_contains "B7 全表扫描查到 exact 后 covering" "$out" 'covering=8000:9000/tcp'
# B7 删除 covering 拒绝自动删（首匹配即 covering / exact 后藏 covering）
reset_state
put "$FAKE_STATE/ufw_rules" '8000:8010/tcp ALLOW Anywhere\n8000:8010/tcp (v6) ALLOW Anywhere (v6)\n'
run_case '8005\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "B7 删除 covering 拒绝自动删" "$OUT" '拒绝自动删'
assert_contains "B7 删除 covering 明说手动" "$OUT" '手动'
assert_log_not_contains "B7 covering 未调用 delete" 'delete allow'
assert_file_contains "B7 covering 规则仍在" "$FAKE_STATE/ufw_rules" '8000:8010/tcp ALLOW'
reset_state
put "$FAKE_STATE/ufw_rules" '8080/tcp ALLOW Anywhere\n8000:9000/tcp ALLOW Anywhere\n'
run_case '8080\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "B7 exact 后藏 covering 同样拒绝" "$OUT" '拒绝自动删'
assert_file_contains "B7 exact 未被先删" "$FAKE_STATE/ufw_rules" '8080/tcp ALLOW'
# D1 删 UDP 裸规则：SSH 无法确认 + UFW 启用中拒绝（无 UDP 豁免）
reset_state
touch "$FAKE_STATE/sshd_fail" "$FAKE_STATE/ss_fail"
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/ufw_rules" '27182 ALLOW Anywhere\n27182 (v6) ALLOW Anywhere (v6)\n'
run_case '27182\ny\ny\n' vpscmd_fw_rule_change delete udp
assert_contains "D1 SSH未知删UDP裸规则拒绝" "$OUT" '拒绝删除'
assert_log_not_contains "D1 拒绝后未调用 delete" 'delete allow'
assert_file_contains "D1 裸规则仍在" "$FAKE_STATE/ufw_rules" '27182 ALLOW'
# D1 裸规则确认文案复述含 TCP
reset_state
put "$FAKE_STATE/ufw_rules" '8080 ALLOW Anywhere\n8080 (v6) ALLOW Anywhere (v6)\n'
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow any 8080 ::/0 any ::/0 in\n'
run_case '8080\ny\n' vpscmd_fw_rule_change delete udp
assert_contains "D1 裸规则删UDP确认复述TCP" "$OUT" '一并删掉 TCP 放行'
assert_contains "D1 裸规则删UDP成功" "$OUT" '放行规则已删除'
# A2 状态字段含换行拒绝写入/挂网
reset_state
if vpscmd_field_no_newline 'abc'; then ok "A2 无换行字段放行"; else bad "A2 无换行字段放行"; fi
if vpscmd_field_no_newline "$(printf 'a\nb')"; then bad "A2 含换行字段拒绝"; else ok "A2 含换行字段拒绝"; fi
OUT=$(state_dir() { printf '/tmp/a\nb'; }; vpscmd_ufw_safety_arm 2>&1; echo "rc=$?")
assert_contains "A2 含换行拒绝挂安全网" "$OUT" '含换行，拒绝写入'
assert_contains "A2 含换行返回失败" "$OUT" 'rc=1'
assert_log_not_contains "A2 含换行未调用 systemd-run" 'systemd-run --collect'
# D2 锁内复查：确认期间 UFW 被启用 / 遗留 state 出现，都不挂网不叠加
reset_state
_orig_confirm=$(declare -f vpscmd_confirm)
# shellcheck disable=SC2317 # 测试桩间接调用
# shellcheck disable=SC2329 # 测试桩间接调用
vpscmd_confirm() { printf 'active\n' > "$FAKE_STATE/ufw_state"; return 0; }
run_case '' vpscmd_fw_ufw_enable
eval "$_orig_confirm"
assert_contains "D2 确认期间已启用锁内拒绝" "$OUT" '已不是未启用状态'
assert_log_not_contains "D2 已启用未挂安全网" 'systemd-run --collect'
assert_log_not_contains "D2 已启用未重复 enable" '--force enable'
reset_state
_orig_confirm=$(declare -f vpscmd_confirm)
# shellcheck disable=SC2329 # 测试桩间接调用
vpscmd_confirm() { mkdir -p "$VPSDAZI_STATE_DIR"; printf 'unit=old\n' > "$VPSDAZI_STATE_DIR/ufw-disable.state"; return 0; }
run_case '' vpscmd_fw_ufw_enable
eval "$_orig_confirm"
assert_contains "D2 确认期间遗留state锁内拒绝" "$OUT" '遗留的 10 分钟安全网'
assert_log_not_contains "D2 遗留state未挂新网" 'systemd-run --collect'
assert_log_not_contains "D2 遗留state未 enable" '--force enable'
# F2 自启 masked：只验如实报告、降 partial、绝不自动 unmask、安全网不保留
reset_state
mkdir -p "$FAKE_STATE/enabled"
put "$FAKE_STATE/enabled/ufw" 'masked\n'
touch "$FAKE_STATE/enable_fail_ufw"
run_case 'y\n1\n' vpscmd_fw_ufw_enable
assert_contains "F2 自启masked降partial" "$OUT" '部分成功'
assert_contains "F2 自启masked明说未验证" "$OUT" '开机自启未验证通过'
assert_contains "F2 自启masked报状态" "$OUT" 'masked'
assert_contains "F2 明说不自动unmask" "$OUT" '不会自动 unmask'
assert_log_not_contains "F2 未调用 unmask" 'unmask'
case "$OUT" in *"操作成功"*) bad "F2 自启失败不报成功" ;; *) ok "F2 自启失败不报成功" ;; esac
if [ ! -f "$VPSDAZI_STATE_DIR/ufw-disable.state" ]; then ok "F2 验证后安全网不保留"; else bad "F2 验证后安全网不保留"; fi
# F2 已启用快速返回也警告自启
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
mkdir -p "$FAKE_STATE/enabled"
put "$FAKE_STATE/enabled/ufw" 'masked\n'
run_case '' vpscmd_fw_ufw_enable
assert_contains "F2 已启用自启警告" "$OUT" '开机自启未验证通过'
assert_log_not_contains "F2 已启用未重复 enable" '--force enable'
assert_log_not_contains "F2 已启用未 unmask" 'unmask'

# --- 对抗审阅 4/6/7/11：目标限定 / covering 补 v6 / 挂网原状态 / 受限文案 ---
# 4 To 列含目标 IP：判 restricted-only，不判 anywhere/none
out=$(printf '192.0.2.10 22/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "审阅4 目标IP限定判restricted-only" "$out" 'restricted-only allow 22/tcp exact'
out=$(printf '192.0.2.10 22,80/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "审阅4 目标IP多端口受限判restricted-only" "$out" 'restricted-only allow 22,80/tcp covering'
out=$(printf '192.0.2.10 ALLOW IN Anywhere\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "审阅4 目标IP无端口判restricted-only covering" "$out" 'restricted-only allow (all) covering'
out=$(printf 'Anywhere ALLOW IN 203.0.113.0/24\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "审阅4 Anywhere目标受限判restricted-only" "$out" 'restricted-only allow Anywhere covering'
out=$(printf '(all) ALLOW IN 203.0.113.0/24\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "审阅4 (all)目标受限判restricted-only" "$out" 'restricted-only allow (all) covering'
out=$(printf '22,80/tcp ALLOW IN 203.0.113.0/24\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "审阅4 多端口来源受限判restricted-only" "$out" 'restricted-only allow 22,80/tcp covering'
out=$(printf '2001:db8::10 22/tcp ALLOW IN Anywhere (v6)\n' | vpscmd_ufw_parse_classify 22 tcp active v6only)
assert_contains "审阅4 IPv6目标限定判restricted-only" "$out" 'restricted-only allow 22/tcp exact'
out=$(printf '2001:db8::10 22/tcp ALLOW IN Anywhere (v6)\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "审阅4 IPv6目标行不算v4" "$out" 'none'
out=$(printf '192.0.2.10 22/tcp DENY IN Anywhere\n22/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_classify 22 tcp active)
assert_contains "审阅4 目标限定DENY不遮蔽全来源" "$out" 'anywhere allow 22/tcp exact'
out=$(printf 'ufw allow to 192.0.2.10 port 22,80 proto tcp\n' | vpscmd_ufw_parse_classify 22 tcp inactive)
assert_contains "审阅4 inactive目标IP多端口受限" "$out" 'restricted-only allow 22,80 covering'
out=$(printf 'ufw allow from 203.0.113.0/24 to any\n' | vpscmd_ufw_parse_classify 22 tcp inactive)
assert_contains "审阅4 inactive无端口受限判restricted-only" "$out" 'restricted-only allow (all) covering'
out=$(printf '192.0.2.10 8000:9000/tcp ALLOW IN Anywhere\n' | vpscmd_ufw_parse_scan 8080 tcp active)
assert_contains "审阅4 受限covering不算全来源covering扫描" "$out" 'covering=-'
# 6 covering 补齐 IPv6 只补单端口，不补整个范围/多端口
reset_state
put "$FAKE_STATE/ufw_rules" '27180:27190/tcp ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
if vpscmd_ufw_ensure_v6 27182 tcp; then ok "审阅6 covering补v6成功"; else bad "审阅6 covering补v6成功"; fi
assert_log_contains "审阅6 ensure只补单端口" 'ufw allow 27182/tcp'
assert_log_not_contains "审阅6 ensure不补整个范围" 'ufw allow 27180:27190/tcp'
assert_file_contains "审阅6 单端口v6行已补" "$FAKE_STATE/ufw_rules" '27182/tcp (v6) ALLOW Anywhere (v6)'
assert_file_not_contains "审阅6 范围v6行未补" "$FAKE_STATE/ufw_rules" '27180:27190/tcp (v6)'
reset_state
put "$FAKE_STATE/ufw_rules" '8000,8080/tcp ALLOW Anywhere\n'
rm -f "$SYSROOT/etc/ufw/user6.rules"
run_case '8080\ny\n' vpscmd_fw_rule_change allow tcp
assert_contains "审阅6 多端口covering开放补v6成功" "$OUT" '操作成功'
assert_log_contains "审阅6 开放入口只补单端口" 'ufw allow 8080/tcp'
assert_log_not_contains "审阅6 开放入口不补多端口" 'ufw allow 8000,8080/tcp'
assert_file_not_contains "审阅6 多端口v6行未补" "$FAKE_STATE/ufw_rules" '8000,8080/tcp (v6)'
# 7 锁内复查 inactive 后挂网：残留 _EXEC_UFW_WAS_ACTIVE=yes 必须先置 no
reset_state
put "$FAKE_STATE/ufw_rules" '27182/tcp ALLOW Anywhere\n27182/tcp (v6) ALLOW Anywhere (v6)\n'
_EXEC_UFW_WAS_ACTIVE=yes
# shellcheck disable=SC2317 # 测试桩间接调用
# shellcheck disable=SC2329 # 测试桩间接调用
_exec_ufw_timed_disable() {
  printf '%s\n' "${_EXEC_UFW_WAS_ACTIVE:-unset}" > "$FAKE_STATE/arm_was_active"
  _EXEC_UFW_TIMER_UNIT="vpsdazi-ufw-restore-test"
  return 0
}
# shellcheck disable=SC2317 # 测试桩间接调用
# shellcheck disable=SC2329 # 测试桩间接调用
_exec_ufw_timer_cancel() { return 0; }
run_case 'y\n1\n' vpscmd_fw_ufw_enable
unset -f _exec_ufw_timed_disable _exec_ufw_timer_cancel
assert_contains "审阅7 挂网启用成功" "$OUT" '操作成功'
assert_file_contains "审阅7 挂网时原状态已置no" "$FAKE_STATE/arm_was_active" 'no'
assert_file_not_contains "审阅7 挂网时不残留yes" "$FAKE_STATE/arm_was_active" 'yes'
# 11 restricted-only 是受限 DENY：文案区分受限拒绝，不说受限放行
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/ufw_rules" '8080/tcp DENY 203.0.113.0/24\n8080/tcp (v6) DENY 2001:db8::/32\n'
run_case '8080\nn\n' vpscmd_fw_rule_change allow tcp
assert_contains "审阅11 受限DENY文案明说受限拒绝" "$OUT" '受限拒绝'
assert_not_contains "审阅11 受限DENY不说只有受限放行" "$OUT" '只有受限放行'
assert_not_contains "审阅11 受限DENY不说来源限定放行" "$OUT" '来源限定的放行规则'
assert_log_not_contains "审阅11 取消后未新增全来源" 'ufw allow 8080/tcp'
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/ufw_rules" '8080/tcp DENY 203.0.113.0/24\n8080/tcp (v6) DENY 2001:db8::/32\n'
run_case '8080\n' vpscmd_fw_rule_change delete tcp
assert_contains "审阅11 删受限DENY明说不是放行" "$OUT" '受限拒绝'
assert_not_contains "审阅11 删受限DENY不报已删除" "$OUT" '放行规则已删除'
# 11 删除 exact 后受限放行残留：成功文案提醒仍对限定来源开放
reset_state
put "$FAKE_STATE/ufw_state" 'active\n'
put "$FAKE_STATE/ufw_rules" '8080/tcp ALLOW Anywhere\n8080/tcp (v6) ALLOW Anywhere (v6)\n192.0.2.10 8080/tcp ALLOW Anywhere\n'
put "$SYSROOT/etc/ufw/user6.rules" '### tuple ### allow tcp 8080 ::/0 any ::/0 in\n'
run_case '8080\ny\n' vpscmd_fw_rule_change delete tcp
assert_contains "审阅11 删exact成功" "$OUT" '操作成功'
assert_contains "审阅11 成功文案提醒受限放行残留" "$OUT" '受限放行'
assert_contains "审阅11 成功文案提醒仍对限定来源开放" "$OUT" '仍对限定来源开放'
assert_file_contains "审阅11 受限放行规则仍在" "$FAKE_STATE/ufw_rules" '192.0.2.10 8080/tcp ALLOW'
if grep -q '^8080/tcp ALLOW Anywhere$' "$FAKE_STATE/ufw_rules"; then bad "审阅11 全来源exact已删"; else ok "审阅11 全来源exact已删"; fi

# 审阅R P0-2 分类器首匹配重叠（与 exec 安全核验同口径）
assert_contains "审阅R 分类同来源DENY遮蔽ALLOW" "$(printf '2222/tcp DENY IN 203.0.113.5\n2222/tcp ALLOW IN 203.0.113.5\n' | vpscmd_ufw_parse_classify 2222 tcp active | cut -d' ' -f1-2)" "restricted-only deny"
assert_contains "审阅R 分类拒坏网段放行我的IP" "$(printf '2222/tcp DENY IN 198.51.100.0/24\n2222/tcp ALLOW IN 203.0.113.5\n' | vpscmd_ufw_parse_classify 2222 tcp active | cut -d' ' -f1-2)" "restricted-only allow"
assert_contains "审阅R 分类受限放行在全来源DENY前" "$(printf '2222/tcp ALLOW IN 203.0.113.5\n2222/tcp DENY IN Anywhere\n' | vpscmd_ufw_parse_classify 2222 tcp active | cut -d' ' -f1-2)" "restricted-only allow"
assert_contains "审阅R 分类部分重叠仍存活" "$(printf '2222/tcp DENY IN 203.0.113.5\n2222/tcp ALLOW IN 203.0.113.0/24\n' | vpscmd_ufw_parse_classify 2222 tcp active | cut -d' ' -f1-2)" "restricted-only allow"

echo ""
echo "test-commands 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
