#!/usr/bin/env bash
# shellcheck disable=SC2329 # 桩函数由被测流程间接调用
# shellcheck disable=SC2015,SC2030,SC2031,SC2034,SC2317
# 7.0.6 五项小修回归（先红后绿）：
# 1 快照 UFW 包文件 absent：采集记未启用、boot not-found 按
#   disabled（空值须 absent 证据，见第 6 节审阅修复），absent
#   四文件在 ufw 命令存在时保留包配置不删除、恢复未启用。
# 2 Fail2ban 恢复核验用采集口径：未安装 want disabled 通过，
#   want enabled / masked / static 仍失败。
# 3 IPv6 禁用分两类：ipv6.disable=1（/proc/sys/net/ipv6 不
#   存在）落盘/重启类可跳 v6；disable_ipv6=1 sysctl 只当前
#   状态类跳 v6 missing，落盘/重启类不跳（第 6 节）。无公网
#   IPv6 / 读不到不跳过，双栈严格。
# 4 sshd Include 预检指令大小写不敏感（mawk 无 IGNORECASE），
#   路径大小写敏感不误认。
# 5 iptables --tcp-flags 双参（mask comp）与等号形式解析。
# 每项含合法例外反例。假命令隔离，不改真实系统。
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

echo "== 1 快照 UFW 未安装采集 =="
reset_case
mkdir -p "$WORK/caproot/etc" "$WORK/cap-state"
echo not-found > "$FAKE_STATE/enabled-ufw"
cap_out=$(
  PATH="$WORK/bin-noufw:/usr/bin:/bin"; hash -r
  VPSDAZI_SYSROOT="$WORK/caproot"; VPSDAZI_STATE_DIR="$WORK/cap-state"
  export VPSDAZI_SYSROOT VPSDAZI_STATE_DIR
  printf 'state=%s\n' "$(_exec_ufw_enabled_state)"
  if _exec_snapshot_capture cap706; then
    grep -E '^ufw_(enabled|boot_enabled)=' "$_EXEC_SNAPSHOT_DIR/meta.txt"
  else echo "CAPTURE_FAIL $_EXEC_SNAPSHOT_ERROR"; fi
)
assert_contains "$cap_out" "state=no" "706-1 未装 UFW（conf 缺失+无命令）记未启用"
assert_contains "$cap_out" "ufw_enabled=no" "706-1 采集 meta ufw_enabled=no"
assert_contains "$cap_out" "ufw_boot_enabled=disabled" "706-1 采集 boot not-found 归一化 disabled"
# 反例：conf 在但 ENABLED 读不懂 + 无命令 = 真 unknown，不猜 no
mkdir -p "$WORK/caproot/etc/ufw"
printf 'ENABLED=weird\n' > "$WORK/caproot/etc/ufw/ufw.conf"
cap_out=$(
  PATH="$WORK/bin-noufw:/usr/bin:/bin"; hash -r
  VPSDAZI_SYSROOT="$WORK/caproot"; export VPSDAZI_SYSROOT
  _exec_ufw_enabled_state
)
assert_eq "unknown" "$cap_out" "706-1 反例 conf ENABLED 怪值无命令仍 unknown 停手"
printf 'ENABLED=yes\n' > "$WORK/caproot/etc/ufw/ufw.conf"
cap_out=$(
  PATH="$WORK/bin-noufw:/usr/bin:/bin"; hash -r
  VPSDAZI_SYSROOT="$WORK/caproot"; export VPSDAZI_SYSROOT
  _exec_ufw_enabled_state
)
assert_eq "yes" "$cap_out" "706-1 反例 conf ENABLED=yes 无命令仍 yes"
rm -rf "$WORK/caproot/etc/ufw"
# boot not-found 是 unit 确证不存在：UFW 已装时采集同样归一化 disabled
reset_case
echo not-found > "$FAKE_STATE/enabled-ufw"
mkdir -p "$WORK/cap-state2"
cap_out=$(
  VPSDAZI_STATE_DIR="$WORK/cap-state2"; export VPSDAZI_STATE_DIR
  if _exec_snapshot_capture cap706b; then
    grep -E '^ufw_(enabled|boot_enabled)=' "$_EXEC_SNAPSHOT_DIR/meta.txt"
  else echo "CAPTURE_FAIL $_EXEC_SNAPSHOT_ERROR"; fi
)
assert_contains "$cap_out" "ufw_boot_enabled=disabled" "706-1 已装但 boot not-found 采集归一化 disabled"

echo "== 1 旧快照 boot not-found 恢复侧 =="
reset_case
mkdir -p "$WORK/snap-nf" "$WORK/pre-nf"
printf 'ufw_enabled=no\nufw_boot_enabled=not-found\nssh_ports=30804\n' > "$WORK/snap-nf/meta.txt"
printf 'ufw_enabled=no\nufw_boot_enabled=not-found\nssh_ports=30804\n' > "$WORK/pre-nf/meta.txt"
printf '' > "$WORK/pre-nf/manifest.tsv"
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-nf" "$WORK/pre-nf" 2>&1); rc=$?
assert_eq "0" "$rc" "706-1 旧快照 boot not-found 按 disabled 恢复不报部分"
assert_eq "disabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-1 恢复后 boot 真 disabled"
echo enabled > "$FAKE_STATE/enabled-ufw"
if _exec_snapshot_ufw_pre_files_restore "$WORK/pre-nf"; then ok "706-1 pre 恢复 boot not-found 按 disabled 成功"; else bad "706-1 pre 恢复 boot not-found 按 disabled 成功"; fi
assert_eq "disabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-1 pre 恢复后 boot 真 disabled"
# 反例：boot 怪值仍部分完成不猜
mkdir -p "$WORK/snap-weird"
printf 'ufw_enabled=no\nufw_boot_enabled=weird\n' > "$WORK/snap-weird/meta.txt"
echo inactive > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/enabled-ufw"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-weird" "$WORK/pre-nf" 2>&1); rc=$?
assert_eq "3" "$rc" "706-1 反例 boot 怪值仍部分完成不猜"

echo "== 1 absent 四文件 UFW 已装保留包配置 =="
reset_case
mkdir -p "$WORK/snap-absent"
printf 'ufw_enabled=no\nufw_boot_enabled=not-found\nssh_ports=30804\ncreated_at=2026-01-01 00:00:00\nmode=test\n' > "$WORK/snap-absent/meta.txt"
{
  printf '/etc/ufw/user.rules\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/ufw/user6.rules\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/ufw/ufw.conf\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/default/ufw\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/sysctl.d/99-vpsdazi-bbr.conf\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/ssh/sshd_config\tfile\t%s\t644\t-\t-\n' "$(sha256sum "$VPSDAZI_SYSROOT/etc/ssh/sshd_config" | awk '{print $1}')"
} > "$WORK/snap-absent/manifest.tsv"
printf 'pkg-user-rules\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
printf 'pkg-user6-rules\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
printf 'ENABLED=no\n' > "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf"
printf 'IPV6=yes\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf 'bbr\n' > "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf"
out=$(_exec_snapshot_preview "$WORK/snap-absent" 2>&1)
assert_contains "$out" "包配置保留" "706-1 预览明说 absent UFW 包配置保留"
assert_contains "$out" "包不卸载" "706-1 预览明说包不卸载"
assert_not_contains "$out" "删除 /etc/ufw/user.rules" "706-1 预览不说删除 user.rules"
assert_not_contains "$(_exec_snapshot_conflicts "$WORK/snap-absent")" "/etc/ufw/" "706-1 保留的包配置不报冲突"
echo inactive > "$FAKE_STATE/ufw-state"
if _exec_snapshot_entry_will_change "$WORK/snap-absent" 30804; then
  bad "706-1 仅 absent 包配置保留不算入口变化"
else
  ok "706-1 仅 absent 包配置保留不算入口变化"
fi
if _exec_snapshot_apply_files "$WORK/snap-absent"; then ok "706-1 absent 恢复文件成功"; else bad "706-1 absent 恢复文件成功"; fi
assert_eq "pkg-user-rules" "$(cat "$VPSDAZI_SYSROOT/etc/ufw/user.rules")" "706-1 user.rules 包配置保留不删"
assert_eq "pkg-user6-rules" "$(cat "$VPSDAZI_SYSROOT/etc/ufw/user6.rules")" "706-1 user6.rules 包配置保留不删"
assert_eq "ENABLED=no" "$(cat "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf")" "706-1 ufw.conf 包配置保留不删"
assert_file "$VPSDAZI_SYSROOT/etc/default/ufw" "706-1 /etc/default/ufw 包配置保留不删"
assert_no_file "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf" "706-1 反例非 UFW absent 文件照常删除"
# 恢复未启用 + 文案如实（当前 active+自启，恢复后 inactive+disabled）
echo active > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-absent" "$WORK/pre-nf" 2>&1); rc=$?
assert_eq "0" "$rc" "706-1 absent 快照恢复未启用成功"
assert_eq "inactive" "$(cat "$FAKE_STATE/ufw-state")" "706-1 恢复后 UFW 未启用"
assert_eq "disabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-1 恢复后 UFW 未自启"
assert_contains "$out" "包不卸载" "706-1 恢复文案明说包不卸载"
assert_contains "$out" "包配置保留" "706-1 恢复文案明说包配置保留"
# pre 恢复同口径：absent 四文件不删
mkdir -p "$WORK/pre-absent"
cp "$WORK/snap-absent/meta.txt" "$WORK/pre-absent/meta.txt"
grep -E '^/etc/(ufw/|default/ufw)' "$WORK/snap-absent/manifest.tsv" > "$WORK/pre-absent/manifest.tsv"
echo enabled > "$FAKE_STATE/enabled-ufw"
if _exec_snapshot_ufw_pre_files_restore "$WORK/pre-absent"; then ok "706-1 pre absent 恢复成功"; else bad "706-1 pre absent 恢复成功"; fi
assert_eq "pkg-user-rules" "$(cat "$VPSDAZI_SYSROOT/etc/ufw/user.rules")" "706-1 pre 恢复 user.rules 不删"
assert_eq "disabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-1 pre 恢复 boot disabled"
# 安全网片段同口径：pre absent + boot not-found，真执行 restore_cmd
reset_case
printf 'pkg-user-rules\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
mkdir -p "$WORK/pre-safety"
printf 'ufw_enabled=no\nufw_boot_enabled=not-found\nssh_ports=30804\n' > "$WORK/pre-safety/meta.txt"
{
  printf '/etc/ufw/user.rules\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/ufw/user6.rules\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/ufw/ufw.conf\tabsent\tnone\t-\t-\t-\n'
  printf '/etc/default/ufw\tabsent\tnone\t-\t-\t-\n'
} > "$WORK/pre-safety/manifest.tsv"
out=$(_exec_snapshot_safety_arm "$WORK/pre-safety" 30804 2>&1); rc=$?
assert_eq "0" "$rc" "706-1 快照安全网挂载成功"
_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file snapshot)" | head -n1)
echo active > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
sh -c "$_cmd" >/dev/null 2>&1
assert_eq "pkg-user-rules" "$(cat "$VPSDAZI_SYSROOT/etc/ufw/user.rules")" "706-1 安全网回滚 absent 包配置不删"
assert_eq "inactive" "$(cat "$FAKE_STATE/ufw-state")" "706-1 安全网回滚恢复未启用"
assert_eq "disabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-1 安全网回滚 boot not-found 按 disabled"
assert_contains "$(cat "$VPSDAZI_STATE_DIR/history.log" 2>/dev/null)" "核验：verified" "706-1 安全网回滚核验 verified"

echo "== 2 Fail2ban 恢复核验采集口径 =="
reset_case
echo not-found > "$FAKE_STATE/enabled-fail2ban"; echo inactive > "$FAKE_STATE/active-fail2ban"
f2b_out=$(
  PATH="$WORK/bin-nof2b"; hash -r
  if _exec_f2b_restore_service no disabled; then echo ok; else echo fail; fi
  if _exec_f2b_restore_service no enabled; then echo ok-enabled; else echo fail-enabled; fi
)
assert_contains "$f2b_out" "ok" "706-2 未安装 want disabled 恢复通过"
assert_contains "$f2b_out" "fail-enabled" "706-2 反例未安装 want enabled 仍失败"
# 反例：已安装 masked/static 仍失败（disable 不动、核验不冒充 disabled）
for _st in masked static; do
  echo "$_st" > "$FAKE_STATE/enabled-fail2ban"; echo inactive > "$FAKE_STATE/active-fail2ban"
  if _exec_f2b_restore_service no disabled; then bad "706-2 反例 $_st want disabled 仍失败"; else ok "706-2 反例 $_st want disabled 仍失败"; fi
  assert_eq "$_st" "$(cat "$FAKE_STATE/enabled-fail2ban")" "706-2 反例 $_st 不被自动改动"
done
# 反例：已安装 disabled/enabled 正常双维
echo enabled > "$FAKE_STATE/enabled-fail2ban"; echo active > "$FAKE_STATE/active-fail2ban"
if _exec_f2b_restore_service no disabled; then ok "706-2 反例已安装恢复未运行未自启通过"; else bad "706-2 反例已安装恢复未运行未自启通过"; fi
assert_eq "disabled" "$(cat "$FAKE_STATE/enabled-fail2ban")" "706-2 已安装 boot 真 disabled"
assert_eq "inactive" "$(cat "$FAKE_STATE/active-fail2ban")" "706-2 已安装真未运行"

echo "== 3 IPv6 内核不支持 need_v6 =="
reset_case
set_ipv6_disabled sysctl; D_IPV6_GLOBAL=no
assert_eq "no" "$(_exec_ufw_need_v6)" "706-3 disable_ipv6=1 + IPV6=yes 不要求 v6"
set_ipv6_disabled kernel; D_IPV6_GLOBAL=yes
assert_eq "no" "$(_exec_ufw_need_v6)" "706-3 ipv6.disable（/proc 无 ipv6）+ 全局 v6 不要求 v6"
set_ipv6_disabled no; D_IPV6_GLOBAL=no
assert_eq "yes" "$(_exec_ufw_need_v6)" "706-3 反例 IPv6 可用 + IPV6=yes 无公网也严格要求 v6"
set_ipv6_disabled unreadable; D_IPV6_GLOBAL=no
assert_eq "yes" "$(_exec_ufw_need_v6)" "706-3 反例 disable_ipv6 读不到不跳过"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
set_ipv6_disabled no; D_IPV6_GLOBAL=no
assert_eq "no" "$(_exec_ufw_need_v6)" "706-3 反例 IPV6=no 无公网不要求 v6"
D_IPV6_GLOBAL=yes
assert_eq "yes" "$(_exec_ufw_need_v6)" "706-3 反例 IPV6=no 有公网仍要求 v6"
D_IPV6_GLOBAL=unknown
assert_eq "no" "$(_exec_ufw_need_v6)" "706-3 反例全局不明且 IPV6=no need_v6 维持 no（unknown 由上层处理）"

echo "== 3 目标复检 / 落盘双族 =="
reset_case
echo active > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
echo no > "$FAKE_STATE/ipt6-jump"
set_ipv6_disabled kernel
if _exec_step7_target_ok; then ok "706-3 目标复检 IPv6 内核禁用时 v4 齐全通过"; else bad "706-3 目标复检 IPv6 内核禁用时 v4 齐全通过（$_EXEC_TARGET_REASON）"; fi
set_ipv6_disabled no
if _exec_step7_target_ok; then bad "706-3 反例 IPv6 可用目标复检缺 v6 失败"; else ok "706-3 反例 IPv6 可用目标复检缺 v6 失败"; fi
# 落盘：user.rules anywhere、user6 无规则、IPV6=yes
reset_case
set_ipv6_disabled kernel
if _exec_ufw_saved_dual_check 30804 yes enabled; then ok "706-3 落盘双族 IPv6 不支持跳过 v6"; else bad "706-3 落盘双族 IPv6 不支持跳过 v6"; fi
set_ipv6_disabled no
if _exec_ufw_saved_dual_check 30804 yes enabled; then bad "706-3 反例 IPv6 可用落盘缺 v6 未确认"; else ok "706-3 反例 IPv6 可用落盘缺 v6 未确认"; fi
printf '### tuple ### allow tcp 30804 ::/0 any ::/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
if _exec_ufw_saved_dual_check 30804 yes enabled; then ok "706-3 反例 IPv6 可用落盘双族齐全通过"; else bad "706-3 反例 IPv6 可用落盘双族齐全通过"; fi

echo "== 3 安全网片段运行时 =="
reset_case
printf '200123456789abcdef00000000000001 02 40 00 80 eth0\n' > "$VPSDAZI_SYSROOT/proc/net/if_inet6"
run_safety() { # 输出 _fw
  local _cmd
  _cmd=$(_exec_ufw_safety_allow_cmd 30804 _fw fail)
  ( _fw=ok; eval "$_cmd"; printf '%s' "$_fw" )
}
set_ipv6_disabled sysctl
echo no > "$FAKE_STATE/ufw-allow-v6"
printf '[ 1] 30804/tcp                  ALLOW IN    Anywhere\n' > "$FAKE_STATE/ufw-numbered"
echo active > "$FAKE_STATE/ufw-state"
assert_eq "ok" "$(run_safety)" "706-3 安全网 IPv6 不支持 v4 放行通过不验 v6"
set_ipv6_disabled no
assert_eq "fail" "$(run_safety)" "706-3 反例安全网 IPv6 可用缺 v6 失败"
set_ipv6_disabled kernel
printf '[ 1] 30804/tcp                  ALLOW IN    203.0.113.7\n' > "$FAKE_STATE/ufw-numbered"
assert_eq "ok" "$(run_safety)" "706-3 安全网 IPv6 不支持受限 v4 不补放行通过"
printf '[ 1] 22/tcp                     ALLOW IN    Anywhere\n' > "$FAKE_STATE/ufw-numbered"
echo no > "$FAKE_STATE/ufw-allow-v6"
assert_eq "ok" "$(run_safety)" "706-3 安全网 IPv6 不支持无放行补 v4 后通过"
# 反例：已有 v6 受限规则 + v4 无规则，allow 会扩大 v6 来源，仍停手
printf '[ 1] 30804/tcp (v6)             ALLOW IN    2001:db8::7\n' > "$FAKE_STATE/ufw-numbered"
assert_eq "fail" "$(run_safety)" "706-3 反例安全网已有 v6 受限不扩大来源"

echo "== 3 commands V6_NEEDED / jump / v6_missing =="
reset_case
echo active > "$FAKE_STATE/ufw-state"
set_ipv6_disabled sysctl
vpscmd_fw_rule_state 30804 tcp
assert_eq "0" "$VPSCMD_FW_V6_NEEDED" "706-3 commands active IPV6=yes sysctl 当前类 V6_NEEDED=0"
set_ipv6_disabled no
vpscmd_fw_rule_state 30804 tcp
assert_eq "1" "$VPSCMD_FW_V6_NEEDED" "706-3 反例 commands IPv6 可用 V6_NEEDED=1"
echo inactive > "$FAKE_STATE/ufw-state"; set_ipv6_disabled kernel
vpscmd_fw_rule_state 30804 tcp
assert_eq "0" "$VPSCMD_FW_V6_NEEDED" "706-3 commands inactive IPV6=yes kernel 落盘类 V6_NEEDED=0"
# 反例：已有 v6 放行行时 needed 仍为 1（已有规则不因不支持被忽略）
reset_case
echo active > "$FAKE_STATE/ufw-state"; set_ipv6_disabled sysctl
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '[ 1] 30804/tcp                  ALLOW IN    Anywhere\n[ 2] 30804/tcp (v6)             ALLOW IN    Anywhere (v6)\n' > "$FAKE_STATE/ufw-numbered"
vpscmd_fw_rule_state 30804 tcp
assert_eq "1" "$VPSCMD_FW_V6_NEEDED" "706-3 反例 commands 已有 v6 行 V6_NEEDED 仍 1"
# 已启用分支 jump：IPV6=yes + 不支持 + ip6 跳转缺失不警告
reset_case
echo active > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
echo no > "$FAKE_STATE/ipt6-jump"; set_ipv6_disabled sysctl
out=$(vpscmd_fw_ufw_enable 2>&1)
assert_not_contains "$out" "INPUT 跳转链核验未通过" "706-3 commands 已启用 IPv6 不支持不查 ip6 跳转"
set_ipv6_disabled no
out=$(vpscmd_fw_ufw_enable 2>&1)
assert_contains "$out" "INPUT 跳转链核验未通过" "706-3 反例 commands IPv6 可用 ip6 跳转缺失警告"
# 启用流程 v6_missing + jump：inactive -> enable，v4 齐全、v6 缺行、ip6 跳转缺失
enable_case() { # 输出
  (
    vpscmd_ssh_evidence() { VPSCMD_SSH_PORTS=30804; VPSCMD_SSH_CONFIDENCE=confirmed; }
    vpscmd_ssh_port_display() { :; }
    detect_ufw_foreign_policy_state() { DETECT_UFW_POLICY_STATE=ok; DETECT_UFW_POLICY_DETAIL=""; echo ok; }
    detect_has_global_ipv6() { return 1; }
    vpscmd_docker_bypass() { echo no; }
    vpscmd_require_mutation() { return 0; }
    vpscmd_confirm() { return 0; }
    state_mutation_lock() { return 0; }
    state_mutation_unlock() { return 0; }
    vpscmd_safety_gate_block() { return 0; }
    vpscmd_ufw_safety_arm() { return 0; }
    vpscmd_ufw_safety_cancel() { return 0; }
    vpscmd_ufw_second_conn_evidence() { echo yes; }
    _exec_ssh_snapshot_peers() { :; }
    printf '1\n' | vpscmd_fw_ufw_enable 2>&1
  )
}
reset_case
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
echo no > "$FAKE_STATE/ipt6-jump"; echo no > "$FAKE_STATE/ufw-allow-v6"
set_ipv6_disabled kernel
out=$(enable_case)
assert_contains "$out" "操作成功" "706-3 commands 启用 IPv6 内核禁用跳过 v6 成功"
assert_not_contains "$out" "IPv6 放行行缺失" "706-3 commands 启用不报 v6_missing"
reset_case
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
echo no > "$FAKE_STATE/ipt6-jump"; echo no > "$FAKE_STATE/ufw-allow-v6"
set_ipv6_disabled no
out=$(enable_case)
assert_not_contains "$out" "操作成功" "706-3 反例 commands IPv6 可用启用缺 v6 不成功"

echo "== 4 sshd Include 大小写（mawk） =="
reset_case
include_case() { # 内容 -> ok|blocked（mawk 垫片）
  printf '%s\n' "$1" > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
  if [ -e "$MAWKBIN/awk" ]; then
    ( PATH="$MAWKBIN:$PATH"; hash -r; if _exec_sshd_include_ok; then echo ok; else echo blocked; fi )
  else
    if _exec_sshd_include_ok; then echo ok; else echo blocked; fi
  fi
}
assert_eq "ok" "$(include_case 'include /etc/ssh/sshd_config.d/*.conf
Port 30804')" "706-4 mawk 小写 include 认"
assert_eq "ok" "$(include_case 'InClUdE sshd_config.d/*.conf
port 30804')" "706-4 mawk 混合大小写 include 相对路径认"
assert_eq "ok" "$(include_case 'INCLUDE=/etc/ssh/sshd_config.d/*.conf
Port 30804')" "706-4 mawk include 等号形式认"
assert_eq "blocked" "$(include_case 'include /ETC/SSH/SSHD_CONFIG.D/*.conf
Port 30804')" "706-4 反例路径大小写不误认（大写路径）"
assert_eq "blocked" "$(include_case 'Include /etc/ssh/SSHD_CONFIG.D/*.conf
Port 30804')" "706-4 反例路径大小写不误认（目录大写）"
assert_eq "blocked" "$(include_case 'match User root
  include /etc/ssh/sshd_config.d/*.conf')" "706-4 mawk 小写 match 内 include 拦截"
assert_eq "blocked" "$(include_case 'passwordauthentication yes
include /etc/ssh/sshd_config.d/*.conf')" "706-4 mawk 小写冲突指令在 include 前拦截"
assert_eq "blocked" "$(include_case 'PORT=30804
Include /etc/ssh/sshd_config.d/*.conf')" "706-4 mawk 大写 Port 等号在 include 前拦截"
assert_eq "ok" "$(include_case '# include /etc/ssh/sshd_config.d/*.conf
Include /etc/ssh/sshd_config.d/*.conf
PasswordAuthentication no')" "706-4 反例注释不算、冲突指令在 include 后放行"
assert_eq "blocked" "$(include_case 'Includefoo /etc/ssh/sshd_config.d/*.conf
Port 30804')" "706-4 反例 Includefoo 不是 include 指令"

echo "== 5 tcp-flags 双参 =="
reset_case
ipt_case() { # 规则行... -> 分类（mawk 垫片）
  if [ -e "$MAWKBIN/awk" ]; then
    ( PATH="$MAWKBIN:$PATH"; hash -r; printf '%s\n' "$@" | _exec_iptables_first_match 30804 )
  else
    printf '%s\n' "$@" | _exec_iptables_first_match 30804
  fi
}
assert_eq "allowed" "$(ipt_case '-P INPUT DROP' '-A INPUT -p tcp --dport 30804 -m tcp --tcp-flags SYN,ACK SYN -j DROP' '-A INPUT -p tcp --dport 30804 -j ACCEPT')" "706-5 mawk tcp-flags 双参受限 drop 不遮蔽"
assert_eq "restricted-only" "$(ipt_case '-P INPUT DROP' '-A INPUT -p tcp --dport 30804 -m tcp --tcp-flags=SYN,ACK SYN -j ACCEPT')" "706-5 mawk tcp-flags 等号形式 comp 不误判 unknown"
assert_eq "restricted-only" "$(ipt_case '-P INPUT DROP' '-A INPUT -p tcp --dport 30804 -m tcp ! --tcp-flags FIN,SYN,RST,ACK SYN -j ACCEPT')" "706-5 mawk tcp-flags 否定双参"
assert_eq "allowed" "$(ipt_case '-P INPUT DROP' '-A INPUT -p tcp --dport 30804 -m tcp --tcp-flags SYN,ACK SYN --comment "syn only" -j DROP' '-A INPUT -p tcp --dport 30804 -j ACCEPT')" "706-5 tcp-flags 后续选项继续解析"
assert_eq "unknown" "$(ipt_case '-P INPUT DROP' '-A INPUT -p tcp --dport 30804 -m tcp --tcp-flags SYN,ACK SYN --nosuchopt 1 -j ACCEPT')" "706-5 反例未知选项仍 unknown"
assert_eq "blocked" "$(ipt_case '-P INPUT DROP' '-A INPUT -p tcp --dport 30804 -j DROP')" "706-5 反例无 tcp-flags 判定不变"

echo "== 6 审阅 P1-1 boot 空值证据 =="
# 采集：已装读不到记空（真 unknown）；无命令+空记 disabled；
# 无命令但 unit enabled 原样记 enabled，不冒充 disabled。
reset_case
: > "$FAKE_STATE/enabled-ufw"
mkdir -p "$WORK/cap-state3"
cap_out=$(
  VPSDAZI_STATE_DIR="$WORK/cap-state3"; export VPSDAZI_STATE_DIR
  if _exec_snapshot_capture cap706c; then grep '^ufw_boot_enabled=' "$_EXEC_SNAPSHOT_DIR/meta.txt"; else echo CAPTURE_FAIL; fi
)
assert_eq "ufw_boot_enabled=" "$cap_out" "706-6 采集已装 boot 读不到记空 unknown"
echo enabled > "$FAKE_STATE/enabled-ufw"
mkdir -p "$WORK/caproot2/etc" "$WORK/cap-state4"
cap_out=$(
  PATH="$WORK/bin-noufw:/usr/bin:/bin"; hash -r
  VPSDAZI_SYSROOT="$WORK/caproot2"; VPSDAZI_STATE_DIR="$WORK/cap-state4"
  export VPSDAZI_SYSROOT VPSDAZI_STATE_DIR
  if _exec_snapshot_capture cap706d; then grep '^ufw_boot_enabled=' "$_EXEC_SNAPSHOT_DIR/meta.txt"; else echo CAPTURE_FAIL; fi
)
assert_eq "ufw_boot_enabled=enabled" "$cap_out" "706-6 采集无命令但 unit enabled 不冒充 disabled"
# 旧快照空值 + absent 包文件证据 -> disabled 真恢复
reset_case
mkdir -p "$WORK/snap-empty-absent"
printf 'ufw_enabled=no\nufw_boot_enabled=\nssh_ports=30804\n' > "$WORK/snap-empty-absent/meta.txt"
printf '/etc/ufw/ufw.conf\tabsent\tnone\t-\t-\t-\n' > "$WORK/snap-empty-absent/manifest.tsv"
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-empty-absent" "$WORK/pre-nf" 2>&1); rc=$?
assert_eq "0" "$rc" "706-6 旧快照空值有 absent 证据按 disabled 恢复"
assert_eq "disabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-6 absent 证据恢复后 boot 真 disabled"
# 旧快照空值无证据 -> unknown partial，绝不真 disable
mkdir -p "$WORK/snap-empty-noev"
printf 'ufw_enabled=no\nufw_boot_enabled=\nssh_ports=30804\n' > "$WORK/snap-empty-noev/meta.txt"
printf '/etc/ufw/ufw.conf\tfile\tabc\t644\t-\t-\n' > "$WORK/snap-empty-noev/manifest.tsv"
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"; : > "$FAKE_LOG"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-empty-noev" "$WORK/pre-nf" 2>&1); rc=$?
assert_eq "3" "$rc" "706-6 旧快照空值无证据保持 unknown partial"
assert_eq "enabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-6 空值无证据不真 disable"
assert_not_contains "$(cat "$FAKE_LOG")" "systemctl disable ufw" "706-6 空值无证据不执行 disable"
# pre 入口同口径
mkdir -p "$WORK/pre-empty-noev"
printf 'ufw_enabled=no\nufw_boot_enabled=\n' > "$WORK/pre-empty-noev/meta.txt"
: > "$WORK/pre-empty-noev/manifest.tsv"
echo enabled > "$FAKE_STATE/enabled-ufw"; : > "$FAKE_LOG"
if _exec_snapshot_ufw_pre_files_restore "$WORK/pre-empty-noev"; then bad "706-6 pre 空值无证据 partial"; else ok "706-6 pre 空值无证据 partial"; fi
assert_eq "enabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-6 pre 空值无证据不真 disable"
# apply yes 入口：boot unknown 不自动 enable、标 partial
reset_case
printf '### tuple ### allow tcp 30804 ::/0 any ::/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
mkdir -p "$WORK/snap-yes-empty"
printf 'ufw_enabled=yes\nufw_boot_enabled=\nssh_ports=30804\n' > "$WORK/snap-yes-empty/meta.txt"
printf '/etc/ufw/ufw.conf\tfile\tabc\t644\t-\t-\n' > "$WORK/snap-yes-empty/manifest.tsv"
printf '[ 1] 30804/tcp                  ALLOW IN    Anywhere\n[ 2] 30804/tcp (v6)             ALLOW IN    Anywhere (v6)\n' > "$FAKE_STATE/ufw-numbered"
echo inactive > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/enabled-ufw"; : > "$FAKE_LOG"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-yes-empty" "$WORK/pre-nf" 2>&1); rc=$?
assert_eq "3" "$rc" "706-6 apply yes boot 空值无证据 partial"
assert_eq "disabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-6 apply yes boot unknown 不自动 enable"
assert_not_contains "$(cat "$FAKE_LOG")" "systemctl enable ufw" "706-6 apply yes boot unknown 不执行 enable"

echo "== 6 审阅 P2-1 boot 核验三入口无命令 =="
boot_apply_noufw() { # want cur -> rc
  mkdir -p "$WORK/snap-boot-nc"
  printf 'ufw_enabled=no\nufw_boot_enabled=%s\nssh_ports=30804\n' "$1" > "$WORK/snap-boot-nc/meta.txt"
  : > "$WORK/snap-boot-nc/manifest.tsv"
  if [ -n "$2" ]; then echo "$2" > "$FAKE_STATE/enabled-ufw"; else : > "$FAKE_STATE/enabled-ufw"; fi
  (
    PATH="$WORK/bin-noufw:/usr/bin:/bin"; hash -r
    _exec_snapshot_ufw_apply "$WORK/snap-boot-nc" "$WORK/pre-nf" >/dev/null 2>&1; echo $?
  )
}
reset_case
assert_eq "3" "$(boot_apply_noufw enabled enabled)" "706-6 apply 无命令 want enabled 不假通过"
assert_eq "3" "$(boot_apply_noufw masked masked)" "706-6 apply 无命令 want masked 不假通过"
assert_eq "3" "$(boot_apply_noufw unknown unknown)" "706-6 apply 无命令 want unknown partial"
assert_eq "3" "$(boot_apply_noufw disabled enabled)" "706-6 apply 无命令 want disabled 但 unit enabled 不假通过"
assert_eq "0" "$(boot_apply_noufw disabled not-found)" "706-6 apply 无命令 want disabled not-found 确证通过"
assert_eq "0" "$(boot_apply_noufw disabled '')" "706-6 apply 无命令 want disabled 空值采集口径通过"
# 有命令 want disabled 但读不到 -> partial；not-found -> 通过
mkdir -p "$WORK/snap-boot-c"
printf 'ufw_enabled=no\nufw_boot_enabled=disabled\nssh_ports=30804\n' > "$WORK/snap-boot-c/meta.txt"
: > "$WORK/snap-boot-c/manifest.tsv"
echo inactive > "$FAKE_STATE/ufw-state"; : > "$FAKE_STATE/enabled-ufw"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-boot-c" "$WORK/pre-nf" 2>&1); rc=$?
assert_eq "3" "$rc" "706-6 apply 有命令 want disabled 读不到 partial"
echo not-found > "$FAKE_STATE/enabled-ufw"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-boot-c" "$WORK/pre-nf" 2>&1); rc=$?
assert_eq "0" "$rc" "706-6 apply 有命令 want disabled not-found 确证通过"
# pre 入口
boot_pre_noufw() { # want cur -> ok|fail
  mkdir -p "$WORK/pre-boot-nc"
  printf 'ufw_enabled=no\nufw_boot_enabled=%s\n' "$1" > "$WORK/pre-boot-nc/meta.txt"
  : > "$WORK/pre-boot-nc/manifest.tsv"
  if [ -n "$2" ]; then echo "$2" > "$FAKE_STATE/enabled-ufw"; else : > "$FAKE_STATE/enabled-ufw"; fi
  (
    PATH="$WORK/bin-noufw:/usr/bin:/bin"; hash -r
    if _exec_snapshot_ufw_pre_files_restore "$WORK/pre-boot-nc"; then echo ok; else echo fail; fi
  )
}
assert_eq "fail" "$(boot_pre_noufw enabled enabled)" "706-6 pre 无命令 want enabled 不假通过"
assert_eq "fail" "$(boot_pre_noufw masked masked)" "706-6 pre 无命令 want masked 不假通过"
assert_eq "fail" "$(boot_pre_noufw unknown unknown)" "706-6 pre 无命令 want unknown partial"
assert_eq "fail" "$(boot_pre_noufw disabled enabled)" "706-6 pre 无命令 want disabled 但 unit enabled 不假通过"
assert_eq "ok" "$(boot_pre_noufw disabled not-found)" "706-6 pre 无命令 want disabled not-found 通过"
assert_eq "ok" "$(boot_pre_noufw disabled '')" "706-6 pre 无命令 want disabled 空值通过"
# 安全网入口：真执行 restore_cmd
boot_safety_case() { # want cur noufw(yes/no) -> history 核验值
  reset_case
  mkdir -p "$WORK/pre-boot-safety"
  printf 'ufw_enabled=no\nufw_boot_enabled=%s\nssh_ports=30804\n' "$1" > "$WORK/pre-boot-safety/meta.txt"
  : > "$WORK/pre-boot-safety/manifest.tsv"
  if [ -n "$2" ]; then echo "$2" > "$FAKE_STATE/enabled-ufw"; else : > "$FAKE_STATE/enabled-ufw"; fi
  echo inactive > "$FAKE_STATE/ufw-state"
  local _cmd
  if [ "$3" = "yes" ]; then
    _cmd=$(
      PATH="$WORK/bin-noufw:/usr/bin:/bin"; hash -r
      _exec_snapshot_safety_arm "$WORK/pre-boot-safety" 30804 >/dev/null 2>&1
      sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file snapshot)" | head -n1
    )
    PATH="$WORK/bin-noufw:/usr/bin:/bin" sh -c "$_cmd" >/dev/null 2>&1
  else
    _exec_snapshot_safety_arm "$WORK/pre-boot-safety" 30804 >/dev/null 2>&1
    _cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file snapshot)" | head -n1)
    sh -c "$_cmd" >/dev/null 2>&1
  fi
  sed -n 's/.*核验：\([a-z]*\).*/\1/p' "$VPSDAZI_STATE_DIR/history.log" 2>/dev/null | tail -n1
}
assert_eq "unverified" "$(boot_safety_case enabled enabled yes)" "706-6 安全网无命令 want enabled 不假通过"
assert_eq "unverified" "$(boot_safety_case masked masked yes)" "706-6 安全网无命令 want masked 不假通过"
assert_eq "unverified" "$(boot_safety_case unknown unknown yes)" "706-6 安全网无命令 want unknown partial"
assert_eq "unverified" "$(boot_safety_case disabled enabled yes)" "706-6 安全网无命令 want disabled 但 unit enabled 不假通过"
assert_eq "verified" "$(boot_safety_case disabled not-found yes)" "706-6 安全网无命令 want disabled not-found 通过"
assert_eq "verified" "$(boot_safety_case disabled '' yes)" "706-6 安全网无命令 want disabled 空值通过"
assert_eq "unverified" "$(boot_safety_case '' enabled no)" "706-6 安全网 boot 空值无证据不真 disable unverified"
assert_eq "enabled" "$(cat "$FAKE_STATE/enabled-ufw")" "706-6 安全网空值无证据 boot 未被改"

echo "== 6 审阅 P1-2 sysctl 与 kernel 区分（落盘/重启） =="
reset_case
set_ipv6_disabled sysctl; D_IPV6_GLOBAL=no
assert_eq "no" "$(_exec_ufw_need_v6)" "706-6 当前状态 need_v6 sysctl 保留跳过"
assert_eq "yes" "$(_exec_ufw_need_v6_saved)" "706-6 落盘 need_v6_saved sysctl 不跳过"
set_ipv6_disabled kernel
assert_eq "no" "$(_exec_ufw_need_v6_saved)" "706-6 落盘 need_v6_saved kernel 跳过"
set_ipv6_disabled sysctl
printf 'DEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
assert_eq "yes" "$(_exec_ufw_need_v6_saved)" "706-6 落盘 cfg unknown sysctl 不跳过"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
assert_eq "no" "$(_exec_ufw_need_v6_saved)" "706-6 反例落盘 cfg no 无全局不要求 v6"
# saved_dual：sysctl 不跳、kernel 跳、cfg unknown 不跳、cfg no 不查
reset_case
set_ipv6_disabled sysctl
if _exec_ufw_saved_dual_check 30804 yes enabled; then bad "706-6 saved_dual sysctl 缺 v6 未确认"; else ok "706-6 saved_dual sysctl 缺 v6 未确认"; fi
set_ipv6_disabled kernel
if _exec_ufw_saved_dual_check 30804 yes enabled; then ok "706-6 saved_dual kernel 跳过 v6"; else bad "706-6 saved_dual kernel 跳过 v6"; fi
set_ipv6_disabled sysctl
printf 'DEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
if _exec_ufw_saved_dual_check 30804 yes enabled; then bad "706-6 saved_dual cfg unknown 缺 v6 未确认"; else ok "706-6 saved_dual cfg unknown 缺 v6 未确认"; fi
printf '### tuple ### allow tcp 30804 ::/0 any ::/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
if _exec_ufw_saved_dual_check 30804 yes enabled; then ok "706-6 反例 saved_dual cfg unknown 双族齐全通过"; else bad "706-6 反例 saved_dual cfg unknown 双族齐全通过"; fi
# target_ok（already_ok 重启类）：sysctl 缺 v6 不通过、kernel 通过、cfg unknown 不通过
reset_case
echo active > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
echo no > "$FAKE_STATE/ipt6-jump"
set_ipv6_disabled sysctl
if _exec_step7_target_ok; then bad "706-6 target sysctl 缺 v6 不标已符合"; else ok "706-6 target sysctl 缺 v6 不标已符合"; fi
set_ipv6_disabled kernel
if _exec_step7_target_ok; then ok "706-6 target kernel 跳过 v6 已符合"; else bad "706-6 target kernel 跳过 v6 已符合（$_EXEC_TARGET_REASON）"; fi
set_ipv6_disabled no
printf 'DEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '[ 1] 30804/tcp                  ALLOW IN    Anywhere\n[ 2] 30804/tcp (v6)             ALLOW IN    Anywhere (v6)\n' > "$FAKE_STATE/ufw-numbered"
echo yes > "$FAKE_STATE/ipt6-jump"; D_IPV6_GLOBAL=yes
if _exec_step7_target_ok; then bad "706-6 target cfg unknown 不标已符合"; else ok "706-6 target cfg unknown 不标已符合"; fi
assert_contains "$_EXEC_TARGET_REASON" "无法确认" "706-6 target cfg unknown 原因如实"

echo "== 6 审阅 P2-2 commands 口径 =="
# inactive 落盘：sysctl needed=1、kernel=0、cfg unknown=1；active 当前 sysctl=0
reset_case
echo inactive > "$FAKE_STATE/ufw-state"; set_ipv6_disabled sysctl
vpscmd_fw_rule_state 30804 tcp
assert_eq "1" "$VPSCMD_FW_V6_NEEDED" "706-6 commands inactive sysctl 落盘 V6_NEEDED=1"
set_ipv6_disabled kernel
vpscmd_fw_rule_state 30804 tcp
assert_eq "0" "$VPSCMD_FW_V6_NEEDED" "706-6 commands inactive kernel V6_NEEDED=0"
set_ipv6_disabled no
printf 'DEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
vpscmd_fw_rule_state 30804 tcp
assert_eq "1" "$VPSCMD_FW_V6_NEEDED" "706-6 commands inactive cfg unknown V6_NEEDED=1"
echo active > "$FAKE_STATE/ufw-state"
vpscmd_fw_rule_state 30804 tcp
assert_eq "1" "$VPSCMD_FW_V6_NEEDED" "706-6 commands active cfg unknown V6_NEEDED=1"
# v6 DENY：inactive saved DENY 即使 cfg no / kernel 也 needed=1，ensure fail-closed
reset_case
echo inactive > "$FAKE_STATE/ufw-state"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '### tuple ### deny tcp 30804 ::/0 any ::/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
vpscmd_fw_rule_state 30804 tcp
assert_eq "1" "$VPSCMD_FW_V6_NEEDED" "706-6 commands inactive saved v6 DENY cfg no 仍 needed"
assert_eq "3" "$VPSCMD_FW_V6_RC" "706-6 commands inactive saved v6 DENY rc=3"
vpscmd_ufw_ensure_v6 30804 tcp; _rc=$?
assert_eq "3" "$_rc" "706-6 commands ensure_v6 saved DENY fail-closed"
set_ipv6_disabled kernel
vpscmd_fw_rule_state 30804 tcp
assert_eq "1" "$VPSCMD_FW_V6_NEEDED" "706-6 commands inactive saved v6 DENY kernel 仍 needed"
# exec 当前入口 v6 DENY：sysctl 跳过 missing 但 DENY 不跳
reset_case
echo active > "$FAKE_STATE/ufw-state"; set_ipv6_disabled sysctl; D_IPV6_GLOBAL=no
printf '[ 1] 30804/tcp                  ALLOW IN    Anywhere\n[ 2] 30804/tcp (v6)             DENY IN     Anywhere (v6)\n' > "$FAKE_STATE/ufw-numbered"
_exec_ufw_ssh_allow_state 30804; _rc=$?
assert_eq "1" "$_rc" "706-6 exec ssh_allow_state v6 DENY sysctl 仍危险"
if _exec_ufw_ensure_ssh_allow 30804; then bad "706-6 exec ensure v6 DENY sysctl fail-closed"; else ok "706-6 exec ensure v6 DENY sysctl fail-closed"; fi
# 来源限定继承：旧 v6 restricted、新 v6 none，sysctl 不跳
printf '[ 1] 30804/tcp                  ALLOW IN    Anywhere\n[ 2] 30804/tcp (v6)             ALLOW IN    2001:db8::7\n[ 3] 30999/tcp                  ALLOW IN    Anywhere\n' > "$FAKE_STATE/ufw-numbered"
if _exec_ssh_restriction_inherit_check 30804 30999; then bad "706-6 exec 限制继承 v6 restricted sysctl 不跳"; else ok "706-6 exec 限制继承 v6 restricted sysctl 不跳"; fi
# 自动改开 guard：preview / active 两处不改开
reset_case
echo active > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
set_ipv6_disabled sysctl; D_IPV6_GLOBAL=yes
out=$(_exec_ufw_ipv6_preview_text 30804)
assert_not_contains "$out" "将自动改开" "706-6 preview sysctl 不宣称自动改开"
assert_contains "$out" "不自动改开" "706-6 preview sysctl 明说不自动改开"
: > "$FAKE_LOG"
if _exec_ufw_ipv6_enable_active 30804; then ok "706-6 enable_active sysctl guard 返回无需动作"; else bad "706-6 enable_active sysctl guard 返回无需动作"; fi
assert_eq "no" "$(detect_ufw_ipv6_cfg "$VPSDAZI_SYSROOT/etc/default/ufw")" "706-6 enable_active sysctl 不改开 IPV6"
assert_not_contains "$(cat "$FAKE_LOG")" "ufw disable" "706-6 enable_active sysctl 不 disable/enable"
# commands 确认文案：cfg yes sysctl 明说落盘补齐且缺 v6 不成功；kernel 明说只验 IPv4 且成功
enable_case2() { # global yes/no
  (
    vpscmd_ssh_evidence() { VPSCMD_SSH_PORTS=30804; VPSCMD_SSH_CONFIDENCE=confirmed; }
    vpscmd_ssh_port_display() { :; }
    detect_ufw_foreign_policy_state() { DETECT_UFW_POLICY_STATE=ok; DETECT_UFW_POLICY_DETAIL=""; echo ok; }
    if [ "$1" = "yes" ]; then detect_has_global_ipv6() { return 0; }; else detect_has_global_ipv6() { return 1; }; fi
    vpscmd_docker_bypass() { echo no; }
    vpscmd_require_mutation() { return 0; }
    vpscmd_confirm() { echo "CONFIRM:$1"; return 0; }
    state_mutation_lock() { return 0; }
    state_mutation_unlock() { return 0; }
    vpscmd_safety_gate_block() { return 0; }
    vpscmd_ufw_safety_arm() { return 0; }
    vpscmd_ufw_safety_cancel() { return 0; }
    vpscmd_ufw_second_conn_evidence() { echo yes; }
    _exec_ssh_snapshot_peers() { :; }
    printf '1\n' | vpscmd_fw_ufw_enable 2>&1
  )
}
reset_case
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
echo no > "$FAKE_STATE/ipt6-jump"; echo no > "$FAKE_STATE/ufw-allow-v6"
set_ipv6_disabled sysctl
out=$(enable_case2 no)
assert_contains "$out" "disable_ipv6=1" "706-6 commands 确认文案明说 sysctl 禁用"
assert_not_contains "$out" "操作成功" "706-6 commands sysctl 缺已保存 v6 不成功"
reset_case
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
echo no > "$FAKE_STATE/ipt6-jump"; echo no > "$FAKE_STATE/ufw-allow-v6"
set_ipv6_disabled kernel
out=$(enable_case2 no)
assert_contains "$out" "内核" "706-6 commands 确认文案明说 kernel 禁用只验 IPv4"
assert_contains "$out" "操作成功" "706-6 commands kernel 启用成功"
assert_not_contains "$out" "双栈放行行齐全" "706-6 commands kernel 不宣称双栈齐全"
# cfg no + 全局 + sysctl：不改开、确认明说、结果 partial 不冒充 ok
reset_case
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
set_ipv6_disabled sysctl
out=$(enable_case2 yes)
assert_contains "$out" "不改开" "706-6 commands cfg no sysctl 确认明说不改开"
assert_contains "$out" "部分成功" "706-6 commands cfg no sysctl 未改开标 partial"
assert_eq "no" "$(detect_ufw_ipv6_cfg "$VPSDAZI_SYSROOT/etc/default/ufw")" "706-6 commands cfg no sysctl 真不改开"
# rule allow cfg unknown 入口拦截（与 enable 一致）
reset_case
echo inactive > "$FAKE_STATE/ufw-state"
printf 'DEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
out=$(
  vpscmd_require_mutation() { return 0; }
  vpscmd_confirm() { echo CONFIRMED; return 0; }
  state_mutation_lock() { return 0; }
  state_mutation_unlock() { return 0; }
  printf '8080\n' | vpscmd_fw_rule_change allow tcp 2>&1
)
assert_contains "$out" "无法确认" "706-6 commands allow cfg unknown 拦截明说"
assert_not_contains "$out" "CONFIRMED" "706-6 commands allow cfg unknown 不进确认"

echo "== 6 审阅 P2-3 absent 文案 =="
reset_case
mkdir -p "$WORK/snap-absent2"
printf 'ufw_enabled=no\nufw_boot_enabled=disabled\nssh_ports=30804\ncreated_at=2026-01-01 00:00:00\nmode=test\n' > "$WORK/snap-absent2/meta.txt"
printf '/etc/ufw/user.rules\tabsent\tnone\t-\t-\t-\n' > "$WORK/snap-absent2/manifest.tsv"
out=$(_exec_snapshot_preview "$WORK/snap-absent2" 2>&1)
assert_contains "$out" "快照时该文件不存在" "706-6 absent 预览降为文件不存在"
assert_not_contains "$out" "快照时 UFW 未安装" "706-6 absent 预览不断言未安装"
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/enabled-ufw"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-absent2" "$WORK/pre-nf" 2>&1); rc=$?
assert_contains "$out" "快照时 UFW 包文件不存在" "706-6 absent 恢复文案降为包文件不存在"
assert_not_contains "$out" "快照时 UFW 未安装" "706-6 absent 恢复不断言未安装"

echo "test-v706 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
