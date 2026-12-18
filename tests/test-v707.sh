#!/usr/bin/env bash
# shellcheck disable=SC2329 # 桩函数由被测流程间接调用
# shellcheck disable=SC2015,SC2030,SC2031,SC2034,SC2317
# 7.0.7 两项小修回归（先红后绿）：
# 1 commands ensure_v6 v6 restricted-only 不补全、保留受限规则。
# 2 旧快照 unknown+not-found+四 absent 确证未装按未启用恢复。
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3（期望 [$1] 实际 [$2]）"; fi; }
assert_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3（没找到 [$2]，实际：$1）" ;; esac; }
assert_not_contains() { case "$1" in *"$2"*) bad "$3（不应出现 [$2]）" ;; *) ok "$3" ;; esac; }
assert_file() { if [ -f "$1" ]; then ok "$2"; else bad "$2（文件不存在：$1）"; fi; }
assert_no_file() { if [ -e "$1" ] || [ -L "$1" ]; then bad "$2（文件仍在：$1）"; else ok "$2"; fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAKEBIN="$WORK/bin"; FAKE_STATE="$WORK/fake-state"; FAKE_LOG="$WORK/cmd.log"
export VPSDAZI_TEST_MODE=1 VPSDAZI_TEST_ASSUME_TTY=1
export VPSDAZI_SYSROOT="$WORK/sysroot" VPSDAZI_STATE_DIR="$WORK/state"
export FAKE_STATE FAKE_LOG
mkdir -p "$FAKEBIN" "$FAKE_STATE" "$VPSDAZI_STATE_DIR"
PATH="$FAKEBIN:$PATH"; export PATH
make_fake() { cat > "$FAKEBIN/$1"; chmod +x "$FAKEBIN/$1"; }

make_fake ufw <<'EOF'
#!/bin/sh
echo "ufw $*" >> "$FAKE_LOG"
st=$(cat "$FAKE_STATE/ufw-state" 2>/dev/null || echo inactive)
case "$*" in
  "status numbered")
    echo "Status: $st"; echo ""
    echo "     To                         Action      From"
    echo "     --                         ------      ----"
    cat "$FAKE_STATE/ufw-numbered" 2>/dev/null ;;
  "status verbose")
    echo "Status: $st"
    echo "Default: deny (incoming), allow (outgoing), disabled (routed)"
    cat "$FAKE_STATE/ufw-numbered" 2>/dev/null ;;
  status) echo "Status: $st" ;;
  disable) echo inactive > "$FAKE_STATE/ufw-state" ;;
  "--force enable"|enable) echo active > "$FAKE_STATE/ufw-state" ;;
  "show added") cat "$FAKE_STATE/ufw-show-added" 2>/dev/null || echo "ufw allow 30804/tcp" ;;
  allow\ *)
    p=${2%/tcp}
    grep -q "$p/tcp.*ALLOW IN.*Anywhere$" "$FAKE_STATE/ufw-numbered" 2>/dev/null || \
      echo "[ 9] $p/tcp                  ALLOW IN    Anywhere" >> "$FAKE_STATE/ufw-numbered"
    if [ "$(cat "$FAKE_STATE/ufw-allow-v6" 2>/dev/null || echo yes)" = "yes" ]; then
      grep -q "$p/tcp (v6).*ALLOW IN" "$FAKE_STATE/ufw-numbered" 2>/dev/null || \
        echo "[10] $p/tcp (v6)             ALLOW IN    Anywhere (v6)" >> "$FAKE_STATE/ufw-numbered"
    fi ;;
esac
exit 0
EOF
make_fake systemctl <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
cmd=$1; unit=${2:-}
case "$cmd" in
  is-enabled)
    v=$(cat "$FAKE_STATE/enabled-$unit" 2>/dev/null || echo not-found)
    echo "$v"; [ "$v" = "enabled" ] && exit 0; exit 1 ;;
  is-active)
    v=$(cat "$FAKE_STATE/active-$unit" 2>/dev/null || echo inactive)
    echo "$v"; [ "$v" = "active" ] && exit 0; exit 3 ;;
  enable|disable)
    cur=$(cat "$FAKE_STATE/enabled-$unit" 2>/dev/null || echo not-found)
    case "$cur" in
      enabled|disabled) ;;
      not-found)
        [ -f "$VPSDAZI_SYSROOT/etc/systemd/system/$unit" ] || exit 1 ;;
      *) exit 1 ;;
    esac
    if [ "$cmd" = "enable" ]; then echo enabled > "$FAKE_STATE/enabled-$unit";
    else echo disabled > "$FAKE_STATE/enabled-$unit"; fi ;;
  restart|start)
    cur=$(cat "$FAKE_STATE/enabled-$unit" 2>/dev/null || echo not-found)
    [ "$cur" = "not-found" ] && [ "$unit" = "fail2ban" ] && exit 1
    echo active > "$FAKE_STATE/active-$unit" ;;
  stop) echo inactive > "$FAKE_STATE/active-$unit" ;;
  daemon-reload) ;;
  show) echo "0.0.0.0:30804 (Stream)" ;;
esac
exit 0
EOF
for _c in iptables ip6tables; do
  make_fake "$_c" <<'EOF'
#!/bin/sh
cmd=$(basename "$0")
echo "$cmd $*" >> "$FAKE_LOG"
p=ipt4; chain=ufw-before-input
[ "$cmd" = "ip6tables" ] && { p=ipt6; chain=ufw6-before-input; }
case "$*" in
  "-S INPUT")
    echo "-P INPUT ACCEPT"
    [ "$(cat "$FAKE_STATE/$p-jump" 2>/dev/null || echo yes)" = "yes" ] && echo "-A INPUT -j $chain" ;;
  "-S")
    echo "-P INPUT ACCEPT"; echo "-P FORWARD ACCEPT"; echo "-P OUTPUT ACCEPT" ;;
esac
exit 0
EOF
done
make_fake systemd-run <<'EOF'
#!/bin/sh
echo "systemd-run $*" >> "$FAKE_LOG"
for a in "$@"; do
  case "$a" in --unit=*) echo active > "$FAKE_STATE/active-${a#--unit=}.timer" ;; esac
done
exit 0
EOF
make_fake sshd <<'EOF'
#!/bin/sh
case "$1" in
  -t) exit 0 ;;
  -T) echo "port 30804"; echo "passwordauthentication no" ;;
esac
exit 0
EOF
make_fake ss <<'EOF'
#!/bin/sh
echo "State Recv-Q Send-Q Local Address:Port Peer Address:Port"
echo "LISTEN 0 128 0.0.0.0:30804 0.0.0.0:*"
echo "LISTEN 0 128 [::]:30804 [::]:*"
exit 0
EOF
make_fake fail2ban-client <<'EOF'
#!/bin/sh
echo "fail2ban-client $*" >> "$FAKE_LOG"
exit 0
EOF

# 无 ufw / 无 fail2ban-client 的 PATH（其余假命令照常）
mkdir -p "$WORK/bin-noufw" "$WORK/bin-nof2b"
for _c in systemctl iptables ip6tables systemd-run sshd ss fail2ban-client; do
  ln -s "$FAKEBIN/$_c" "$WORK/bin-noufw/$_c"
done
for _c in ufw systemctl iptables ip6tables systemd-run sshd ss; do
  ln -s "$FAKEBIN/$_c" "$WORK/bin-nof2b/$_c"
done
# 真机 /usr/bin 有 fail2ban-client：最小 PATH 只链常用工具，确保未安装场景真隔离
for _c in grep sed awk cat head tail cut tr sort uniq wc ls mkdir rm cp mv chmod touch date id uname hostname env basename dirname readlink stat; do
  _p=$(command -v "$_c" 2>/dev/null) && ln -s "$_p" "$WORK/bin-nof2b/$_c"
done
MAWKBIN="$WORK/mawkbin"; mkdir -p "$MAWKBIN"
command -v mawk >/dev/null 2>&1 && ln -s "$(command -v mawk)" "$MAWKBIN/awk"

# shellcheck source=/dev/null
. core/detect.sh
# shellcheck source=/dev/null
. core/state.sh
# shellcheck source=/dev/null
. core/rules.sh
# shellcheck source=/dev/null
. core/diagnostics.sh
# shellcheck source=/dev/null
. core/exec.sh
# shellcheck source=/dev/null
. core/toolbox.sh
# shellcheck source=/dev/null
. core/ui.sh
# shellcheck source=/dev/null
. core/commands.sh

reset_case() {
  rm -rf "$VPSDAZI_SYSROOT" "$VPSDAZI_STATE_DIR" "$FAKE_STATE"
  mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d" "$VPSDAZI_SYSROOT/etc/default" \
    "$VPSDAZI_SYSROOT/etc/ufw" "$VPSDAZI_SYSROOT/etc/sysctl.d" \
    "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all" "$VPSDAZI_SYSROOT/proc/net" \
    "$VPSDAZI_STATE_DIR" "$FAKE_STATE"
  printf '0\n' > "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all/disable_ipv6"
  printf 'IPV6=yes\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
  printf 'ENABLED=no\n' > "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf"
  printf '### tuple ### allow tcp 30804 0.0.0.0/0 any 0.0.0.0/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
  : > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
  printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 30804\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
  echo inactive > "$FAKE_STATE/ufw-state"
  printf '[ 1] 30804/tcp                  ALLOW IN    Anywhere\n' > "$FAKE_STATE/ufw-numbered"
  echo disabled > "$FAKE_STATE/enabled-ufw"
  echo enabled > "$FAKE_STATE/enabled-ssh.service"
  echo active > "$FAKE_STATE/active-ssh.service"
  echo disabled > "$FAKE_STATE/enabled-fail2ban"
  echo inactive > "$FAKE_STATE/active-fail2ban"
  echo yes > "$FAKE_STATE/ipt4-jump"; echo yes > "$FAKE_STATE/ipt6-jump"
  : > "$FAKE_LOG"
  D_SSH_PORTS=30804; D_SSH_PORTS_CONFIDENCE=confirmed; D_SSH_SOCKET=no
  D_FW=ufw-active; D_IPV6_GLOBAL=no; D_DOCKER_PUBLISHED=none
  _EXEC_SNAP_SAFETY_ARMED=""
  state_ensure_dir >/dev/null 2>&1 || true
}
set_ipv6_disabled() { # sysctl|kernel|no|unreadable
  mkdir -p "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all"
  case "$1" in
    sysctl) printf '1\n' > "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all/disable_ipv6" ;;
    kernel) rm -rf "$VPSDAZI_SYSROOT/proc/sys/net/ipv6" ;;
    unreadable) rm -f "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all/disable_ipv6" ;;
    no) printf '0\n' > "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all/disable_ipv6" ;;
  esac
}


echo "== 1 commands ensure_v6 restricted-only 不扩大 =="
reset_case
echo inactive > "$FAKE_STATE/ufw-state"
printf '### tuple ### allow tcp 30804 ::/0 any 2001:db8::/32 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
out=$(vpscmd_ufw_ensure_v6 30804 tcp 2>&1); rc=$?
assert_eq "0" "$rc" "707-1 v6 restricted-only ensure 视为满足"
assert_not_contains "$(cat "$FAKE_LOG")" "ufw allow" "707-1 v6 restricted-only 不补全来源 allow"
assert_contains "$out" "受限规则" "707-1 文案明说保留 v6 来源限定"
# 反例 v6 真 none 仍补齐
reset_case
echo inactive > "$FAKE_STATE/ufw-state"
: > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
out=$(vpscmd_ufw_ensure_v6 30804 tcp 2>&1); rc=$?
assert_contains "$(cat "$FAKE_LOG")" "ufw allow" "707-1 反例 v6 none 仍补齐 allow"
# 反例 restricted deny-only 不扩大
reset_case
echo inactive > "$FAKE_STATE/ufw-state"
printf '### tuple ### deny tcp 30804 ::/0 any 2001:db8::/32 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
out=$(vpscmd_ufw_ensure_v6 30804 tcp 2>&1); rc=$?
assert_not_contains "$(cat "$FAKE_LOG")" "ufw allow" "707-1 反例 v6 restricted deny 不扩大"

echo "== 2 旧快照 unknown 确证未装恢复 =="
reset_case
mkdir -p "$WORK/snap-old" "$WORK/pre-old"
printf 'ufw_enabled=unknown\nufw_boot_enabled=not-found\nssh_ports=30804\n' > "$WORK/snap-old/meta.txt"
printf 'ufw_enabled=yes\nufw_boot_enabled=enabled\nssh_ports=30804\n' > "$WORK/pre-old/meta.txt"
printf '' > "$WORK/pre-old/manifest.tsv"
{
  printf '/etc/ufw/user.rules\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/ufw/user6.rules\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/ufw/ufw.conf\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/default/ufw\tabsent\tnone\t-\t-\t-\n'
} > "$WORK/snap-old/manifest.tsv"
echo active > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-old" "$WORK/pre-old" 2>&1); rc=$?
assert_eq "0" "$rc" "707-2 旧快照 unknown+not-found+四absent 按未启用恢复成功"
assert_eq "inactive" "$(cat "$FAKE_STATE/ufw-state")" "707-2 恢复后 UFW 未启用"
assert_eq "disabled" "$(cat "$FAKE_STATE/enabled-ufw")" "707-2 恢复后 UFW 未自启"
# 反例 证据不足：文件 present 仍停手
reset_case
mkdir -p "$WORK/snap-old2"
printf 'ufw_enabled=unknown\nufw_boot_enabled=not-found\nssh_ports=30804\n' > "$WORK/snap-old2/meta.txt"
printf '/etc/ufw/user.rules\tfile\tabc\t644\t-\t-\n' > "$WORK/snap-old2/manifest.tsv"
echo active > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-old2" "$WORK/pre-old" 2>&1); rc=$?
assert_eq "1" "$rc" "707-2 反例 unknown 证据不足仍停手"
assert_eq "active" "$(cat "$FAKE_STATE/ufw-state")" "707-2 反例不停手改状态"
# 反例 boot 不是 not-found 仍停手
mkdir -p "$WORK/snap-old3"
printf 'ufw_enabled=unknown\nufw_boot_enabled=disabled\nssh_ports=30804\n' > "$WORK/snap-old3/meta.txt"
cp "$WORK/snap-old/manifest.tsv" "$WORK/snap-old3/manifest.tsv"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-old3" "$WORK/pre-old" 2>&1); rc=$?
assert_eq "1" "$rc" "707-2 反例 boot 非 not-found 仍停手"
# pre 同口径：pre unknown 确证未装，目标失败退回 pre 未启用
reset_case
mkdir -p "$WORK/snap-yes" "$WORK/pre-unknown"
printf 'ufw_enabled=yes\nufw_boot_enabled=enabled\nssh_ports=30804\n' > "$WORK/snap-yes/meta.txt"
printf 'ufw_enabled=unknown\nufw_boot_enabled=not-found\nssh_ports=30804\n' > "$WORK/pre-unknown/meta.txt"
cp "$WORK/snap-old/manifest.tsv" "$WORK/pre-unknown/manifest.tsv"
echo active > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
# 直接验 pre_want 归一化入口：fail 退回 pre
out=$(_exec_snapshot_ufw_fail "$WORK/pre-unknown" unknown 30804 no "test fail" 2>&1); rc=$?
assert_contains "$out" "恢复前 UFW 为未启用" "707-2 pre unknown 确证未装按未启用退回"

out=$(_exec_snapshot_preview "$WORK/snap-old" 2>&1)
assert_contains "$out" "未启用（旧快照确证未安装）" "707-2 预览同口径显示未启用"
echo "test-v707 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
