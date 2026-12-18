#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2034,SC2317
# 7.0.4 小修批回归（先红后绿）：
# 1 UFW 回滚改原 iptables 默认策略：启用前 policy 守卫（exec/commands
#   共用 helper）、快照 want=no 已 inactive 跳过 disable、pre=no 安全网/
#   失败回滚仅当前 active 才 disable、回滚文案修正。
# 2 tool_svc_wait 等 inactive 只认 inactive/failed 终态。
# 3 关旧端口写配置前 _exec_safety_fired_or_low 复查；cancel 时 fired
#   返回 rc=2 不冒充取消成功。
# 4 命令集 UFW 启用+本机核验后、提示新连接前重拍连接快照。
# 每项含合法例外反例。假命令隔离，不改真实系统。
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3（期望 [$1] 实际 [$2]）"; fi; }
assert_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3（没找到 [$2]，实际：$1）" ;; esac; }
assert_not_contains() { case "$1" in *"$2"*) bad "$3（不应出现 [$2]）" ;; *) ok "$3" ;; esac; }
assert_log_contains() { if grep -Fq "$2" "$FAKE_LOG" 2>/dev/null; then ok "$1"; else bad "$1（日志无 [$2]）"; fi; }
assert_log_not_contains() { if grep -Fq "$2" "$FAKE_LOG" 2>/dev/null; then bad "$1（日志不应有 [$2]）"; else ok "$1"; fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAKEBIN="$WORK/bin"; FAKE_STATE="$WORK/fake-state"; FAKE_LOG="$WORK/cmd.log"
export VPSDAZI_TEST_MODE=1 VPSDAZI_TEST_ASSUME_TTY=1
export VPSDAZI_SYSROOT="$WORK/sysroot" VPSDAZI_STATE_DIR="$WORK/state"
export FAKE_STATE FAKE_LOG
mkdir -p "$FAKEBIN" "$FAKE_STATE" "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw" "$VPSDAZI_STATE_DIR" "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all"
# 夹具默认 IPv6 可用（缺失 /proc/sys/net/ipv6 = 内核禁用语义）
printf '0\n' > "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all/disable_ipv6"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
PATH="$FAKEBIN:$PATH"; export PATH
make_fake() { cat > "$FAKEBIN/$1"; chmod +x "$FAKEBIN/$1"; }

# --- 假 ufw：状态文件 ufw-state=active|inactive|unknown ---
make_fake ufw <<'EOF'
#!/bin/sh
echo "ufw $*" >> "$FAKE_LOG"
st=$(cat "$FAKE_STATE/ufw-state" 2>/dev/null || echo inactive)
case "$1" in
  status)
    case "$st" in
      active) echo "Status: active"; [ "$2" = "verbose" ] && echo "Default: deny (incoming), allow (outgoing), disabled (routed)" ;;
      inactive) echo "Status: inactive" ;;
      *) echo "ERROR: unreadable"; exit 1 ;;
    esac ;;
  disable) echo inactive > "$FAKE_STATE/ufw-state" ;;
  --force) [ "$2" = "enable" ] && echo active > "$FAKE_STATE/ufw-state" ;;
  show) echo "ufw allow 30804/tcp" ;;
esac
exit 0
EOF
# --- 假 iptables/ip6tables：policy 文件 ipt4-input/forward、ipt6-* ---
for _c in iptables ip6tables; do
  make_fake "$_c" <<'EOF'
#!/bin/sh
cmd=$(basename "$0")
echo "$cmd $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/$cmd-fail" ] && exit 1
case "$cmd" in iptables) p=ipt4 ;; *) p=ipt6 ;; esac
in=$(cat "$FAKE_STATE/$p-input" 2>/dev/null || echo ACCEPT)
fw=$(cat "$FAKE_STATE/$p-forward" 2>/dev/null || echo ACCEPT)
case "$*" in
  "-S")
    [ "$in" = "MISSING" ] || echo "-P INPUT $in"
    [ "$fw" = "MISSING" ] || echo "-P FORWARD $fw"
    echo "-P OUTPUT ACCEPT" ;;
  "-S INPUT")
    echo "-P INPUT $in"
    [ "$(cat "$FAKE_STATE/ufw-state" 2>/dev/null)" = "active" ] && \
      { [ "$cmd" = "iptables" ] && echo "-A INPUT -j ufw-before-input" || echo "-A INPUT -j ufw6-before-input"; } ;;
  "-S FORWARD") echo "-P FORWARD $fw" ;;
esac
exit 0
EOF
done
make_fake systemctl <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
case "$1" in
  is-enabled)
    case "$2" in
      ufw|ufw.service) v=$(cat "$FAKE_STATE/ufw-boot" 2>/dev/null || echo disabled) ;;
      vpsdazi-safety-check.service) v=$(cat "$FAKE_STATE/boot-check" 2>/dev/null || echo disabled) ;;
      *) v=enabled ;;
    esac
    echo "$v"; [ "$v" = "enabled" ] && exit 0; exit 1 ;;
  is-active)
    case "$2" in
      *.timer) v=$(cat "$FAKE_STATE/timer-state" 2>/dev/null || echo inactive) ;;
      *.service) v=$(cat "$FAKE_STATE/svc-state" 2>/dev/null || echo inactive) ;;
      *) v=$(cat "$FAKE_STATE/unit-state" 2>/dev/null || echo inactive) ;;
    esac
    echo "$v"; [ "$v" = "active" ] && exit 0; exit 3 ;;
  enable) [ "$2" = "ufw" ] && echo enabled > "$FAKE_STATE/ufw-boot"; [ "$2" = "vpsdazi-safety-check.service" ] && echo enabled > "$FAKE_STATE/boot-check" ;;
  disable) [ "$2" = "ufw" ] && echo disabled > "$FAKE_STATE/ufw-boot"; [ "$2" = "vpsdazi-safety-check.service" ] && echo disabled > "$FAKE_STATE/boot-check" ;;
esac
exit 0
EOF
make_fake systemd-run <<'EOF'
#!/bin/sh
echo "systemd-run $*" >> "$FAKE_LOG"
echo active > "$FAKE_STATE/timer-state"
exit 0
EOF
make_fake sshd <<'EOF'
#!/bin/sh
echo "port 30804"
exit 0
EOF

# shellcheck disable=SC1091
. core/detect.sh
# shellcheck disable=SC1091
. core/state.sh
# shellcheck disable=SC1091
. core/rules.sh
# shellcheck disable=SC1091
. core/exec.sh
# shellcheck disable=SC1091
. core/toolbox.sh
# shellcheck disable=SC1091
. core/ui.sh
# shellcheck disable=SC1091
. core/commands.sh

reset_policies() {
  echo ACCEPT > "$FAKE_STATE/ipt4-input"; echo ACCEPT > "$FAKE_STATE/ipt4-forward"
  echo ACCEPT > "$FAKE_STATE/ipt6-input"; echo ACCEPT > "$FAKE_STATE/ipt6-forward"
  rm -f "$FAKE_STATE/iptables-fail" "$FAKE_STATE/ip6tables-fail"
  : > "$FAKE_LOG"
}

echo "== 1a policy 守卫 helper =="
reset_policies
echo DROP > "$FAKE_STATE/ipt4-input"
detect_ufw_foreign_policy_state inactive > "$WORK/out.txt"; out=$(cat "$WORK/out.txt")
assert_eq "blocked" "$out" "704-1a inactive+v4 INPUT DROP 拦截"
assert_contains "${DETECT_UFW_POLICY_DETAIL:-}" "iptables INPUT" "704-1a 明说哪条 policy"
assert_contains "${DETECT_UFW_POLICY_DETAIL:-}" "保持现有防火墙不变" "704-1a 保持现有防火墙不变（7.0.5 文案）"
reset_policies; echo REJECT > "$FAKE_STATE/ipt6-forward"
detect_ufw_foreign_policy_state inactive > "$WORK/out.txt"; out=$(cat "$WORK/out.txt")
assert_eq "blocked" "$out" "704-1a inactive+v6 FORWARD REJECT 拦截"
assert_contains "${DETECT_UFW_POLICY_DETAIL:-}" "ip6tables FORWARD" "704-1a 明说 v6 FORWARD"
reset_policies
detect_ufw_foreign_policy_state inactive > "$WORK/out.txt"; out=$(cat "$WORK/out.txt")
assert_eq "ok" "$out" "704-1a 反例 inactive+全 ACCEPT 放行"
echo DROP > "$FAKE_STATE/ipt4-input"; echo DROP > "$FAKE_STATE/ipt6-input"
detect_ufw_foreign_policy_state active > "$WORK/out.txt"; out=$(cat "$WORK/out.txt")
assert_eq "ok" "$out" "704-1a 反例 UFW 原已启用 policy DROP 是自有不拦"
reset_policies; touch "$FAKE_STATE/iptables-fail"
detect_ufw_foreign_policy_state inactive > "$WORK/out.txt"; out=$(cat "$WORK/out.txt")
assert_eq "unknown" "$out" "704-1a iptables 读不到 unknown 停手"
reset_policies; echo MISSING > "$FAKE_STATE/ipt6-forward"
detect_ufw_foreign_policy_state inactive > "$WORK/out.txt"; out=$(cat "$WORK/out.txt")
assert_eq "unknown" "$out" "704-1a 缺 FORWARD policy 行 unknown 停手"
detect_ufw_foreign_policy_state unknown > "$WORK/out.txt"; out=$(cat "$WORK/out.txt")
assert_eq "unknown" "$out" "704-1a UFW 状态 unknown 不放行"

echo "== 1b 一条龙 step_ufw 启用前守卫 =="
# 只测守卫出口：policy DROP 时 step_ufw 必须在选端口/挂网/启用前停手
reset_policies; echo DROP > "$FAKE_STATE/ipt4-input"
echo inactive > "$FAKE_STATE/ufw-state"
D_SSH_PORTS=30804; D_SSH_PORTS_CONFIDENCE=confirmed
_EXEC_UFW_CHOICE=ssh
out=$(step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "704-1b step_ufw policy DROP 返回拦截"
assert_contains "$out" "保持现有防火墙不变" "704-1b step_ufw 保持现有防火墙不变（7.0.5 文案）"
assert_log_not_contains "704-1b 未挂安全网" "systemd-run"
assert_log_not_contains "704-1b 未启用 UFW" "ufw --force enable"
assert_log_not_contains "704-1b 未 disable 改 policy" "ufw disable"

echo "== 1c 回滚仅当前 active 才 disable =="
reset_policies
echo inactive > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/ufw-boot"
_EXEC_UFW_WAS_ACTIVE=no
_EXEC_UFW_RULES_BAK_USER=none; _EXEC_UFW_RULES_BAK_USER6=none; _EXEC_UFW_RULES_BAK_DEF=none
_EXEC_UFW_BOOT_WAS=disabled; _EXEC_UFW_TIMER_UNIT=""
_exec_ufw_rollback_disable > "$WORK/out.txt" 2>&1; out=$(cat "$WORK/out.txt")
assert_log_not_contains "704-1c 已 inactive 回滚不执行 disable" "ufw disable"
assert_eq "restored" "$_EXEC_STEP_FAIL_CLASS" "704-1c 已 inactive 回滚核验 restored"
assert_contains "$out" "未执行 disable" "704-1c 文案明说未执行 disable 不冒充已关闭"
reset_policies
echo active > "$FAKE_STATE/ufw-state"
_EXEC_UFW_WAS_ACTIVE=no
_EXEC_UFW_RULES_BAK_USER=none; _EXEC_UFW_RULES_BAK_USER6=none; _EXEC_UFW_RULES_BAK_DEF=none
_EXEC_UFW_BOOT_WAS=disabled; _EXEC_UFW_TIMER_UNIT=""
_exec_ufw_rollback_disable > "$WORK/out.txt" 2>&1; out=$(cat "$WORK/out.txt")
assert_log_contains "704-1c 反例当前 active 回滚真 disable" "ufw disable"
assert_eq "restored" "$_EXEC_STEP_FAIL_CLASS" "704-1c 反例 active 回滚 restored"
reset_policies
echo unknown > "$FAKE_STATE/ufw-state"
_EXEC_UFW_WAS_ACTIVE=no
_EXEC_UFW_RULES_BAK_USER=none; _EXEC_UFW_RULES_BAK_USER6=none; _EXEC_UFW_RULES_BAK_DEF=none
_EXEC_UFW_BOOT_WAS=disabled; _EXEC_UFW_TIMER_UNIT=""
_exec_ufw_rollback_disable > "$WORK/out.txt" 2>&1; out=$(cat "$WORK/out.txt")
assert_log_not_contains "704-1c 状态 unknown 回滚不 disable" "ufw disable"
assert_eq "unconfirmed" "$_EXEC_STEP_FAIL_CLASS" "704-1c 状态 unknown 回滚 unconfirmed"

echo "== 1d 安全网 restore_cmd 条件 disable =="
reset_policies
echo inactive > "$FAKE_STATE/ufw-state"
_EXEC_UFW_WAS_ACTIVE=no
state_ensure_dir >/dev/null
if _exec_ufw_timed_disable >/dev/null 2>&1; then ok "704-1d 安全网挂上"; else bad "704-1d 安全网挂上"; fi
_cmd=$(sed -n 's/^restore_cmd=//p' "$VPSDAZI_STATE_DIR/ufw-disable.state" | head -n1)
assert_contains "$_cmd" "Status: active" "704-1d restore_cmd 先判 active"
: > "$FAKE_LOG"; echo inactive > "$FAKE_STATE/ufw-state"
eval "$_cmd" >/dev/null 2>&1
assert_log_not_contains "704-1d 安全网触发时已 inactive 不 disable" "ufw disable"
: > "$FAKE_LOG"; echo active > "$FAKE_STATE/ufw-state"
eval "$_cmd" >/dev/null 2>&1
assert_log_contains "704-1d 反例安全网触发时 active 真 disable" "ufw disable"
rm -f "$VPSDAZI_STATE_DIR/ufw-disable.state" "$VPSDAZI_STATE_DIR"/ufw-disable.state.*.fired

echo "== 1e 快照 want=no / pre=no 条件 disable =="
mkdir -p "$WORK/snap-no" "$WORK/pre-no"
printf 'ufw_enabled=no\nufw_boot_enabled=disabled\n' > "$WORK/snap-no/meta.txt"
printf 'ufw_enabled=no\nufw_boot_enabled=disabled\n' > "$WORK/pre-no/meta.txt"
printf '' > "$WORK/pre-no/manifest.tsv"
reset_policies
echo inactive > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/ufw-boot"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-no" "$WORK/pre-no" 2>&1); rc=$?
assert_eq "0" "$rc" "704-1e 快照 want=no 已 inactive 恢复成功"
assert_log_not_contains "704-1e 快照 want=no 已 inactive 跳过 disable" "ufw disable"
assert_contains "$out" "未执行 disable" "704-1e 快照文案明说未执行 disable"
reset_policies
echo active > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/ufw-boot"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-no" "$WORK/pre-no" 2>&1); rc=$?
assert_eq "0" "$rc" "704-1e 反例快照 want=no 当前 active 恢复成功"
assert_log_contains "704-1e 反例快照 want=no 当前 active 真 disable" "ufw disable"
reset_policies
echo inactive > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/ufw-boot"
_EXEC_SNAP_UFW_SEVERE_FAIL=""
out=$(_exec_snapshot_ufw_fail "$WORK/pre-no" no "30804" no "目标失败" 2>&1); rc=$?
assert_log_not_contains "704-1e pre=no 失败回滚已 inactive 不 disable" "ufw disable"
reset_policies
echo active > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/ufw-boot"
out=$(_exec_snapshot_ufw_fail "$WORK/pre-no" no "30804" no "目标失败" 2>&1); rc=$?
assert_log_contains "704-1e 反例 pre=no 失败回滚当前 active 真 disable" "ufw disable"

# 同类：快照 want=yes 当前 inactive + 外来 DROP 不启用
mkdir -p "$WORK/snap-yes"
printf 'ufw_enabled=yes\nssh_ports=30804\nufw_boot_enabled=enabled\n' > "$WORK/snap-yes/meta.txt"
reset_policies; echo DROP > "$FAKE_STATE/ipt4-input"
echo inactive > "$FAKE_STATE/ufw-state"
D_SSH_PORTS=30804
out=$(_exec_snapshot_ufw_apply "$WORK/snap-yes" "$WORK/pre-no" 2>&1); rc=$?
assert_eq "1" "$rc" "704-1e 同类快照 want=yes 外来 DROP 不恢复启用"
assert_contains "$out" "保持现有防火墙不变" "704-1e 同类快照 want=yes 保持现有防火墙不变（7.0.5 文案）"
assert_log_not_contains "704-1e 同类快照 want=yes 未 enable" "ufw --force enable"

echo "== 1f 快照安全网 pre=no 条件 disable（restore_cmd 文本） =="
# 快照安全网 restore_cmd 由 _exec_snapshot_safety_arm 生成并落盘；
# 这里只核生成文本含 active 条件（真机另测触发行为）。
if grep -A2 '_pre_ufw" = "no"' core/exec.sh | grep -q "Status: active"; then
  ok "704-1f 快照安全网 pre=no 先判 active 才 disable"
else
  bad "704-1f 快照安全网 pre=no 先判 active 才 disable"
fi
if grep -A2 'restore_cmd="ufw disable' core/commands.sh >/dev/null; then
  bad "704-1f commands 兜底安全网不得无条件 disable"
else
  ok "704-1f commands 兜底安全网不得无条件 disable"
fi

echo "== 2 tool_svc_wait 只认终态 =="
sleep() { :; }
# 序列假 systemctl：svc-seq 文件逐行吐状态
cat > "$FAKE_STATE/svc-seq" <<'EOF'
deactivating
deactivating
inactive
EOF
tool_svc_state() {
  local v
  v=$(head -n1 "$FAKE_STATE/svc-seq")
  tail -n +2 "$FAKE_STATE/svc-seq" > "$FAKE_STATE/svc-seq.tmp" && mv "$FAKE_STATE/svc-seq.tmp" "$FAKE_STATE/svc-seq"
  echo "${v:-unknown}" >> "$FAKE_STATE/svc-calls"
  printf '%s' "${v:-unknown}"
}
: > "$FAKE_STATE/svc-calls"
if tool_svc_wait demo inactive; then ok "704-2 deactivating 后到 inactive 成功"; else bad "704-2 deactivating 后到 inactive 成功"; fi
assert_eq "3" "$(wc -l < "$FAKE_STATE/svc-calls" | tr -d ' ')" "704-2 deactivating 不算已停（等满 3 次）"
cat > "$FAKE_STATE/svc-seq" <<'EOF'
unknown
inactive
EOF
: > "$FAKE_STATE/svc-calls"
if tool_svc_wait demo inactive; then ok "704-2 unknown 后到 inactive 成功"; else bad "704-2 unknown 后到 inactive 成功"; fi
assert_eq "2" "$(wc -l < "$FAKE_STATE/svc-calls" | tr -d ' ')" "704-2 unknown 不算已停"
printf 'failed\n' > "$FAKE_STATE/svc-seq"; : > "$FAKE_STATE/svc-calls"
if tool_svc_wait demo inactive; then ok "704-2 反例 failed 是终态算已停"; else bad "704-2 反例 failed 是终态算已停"; fi
assert_eq "1" "$(wc -l < "$FAKE_STATE/svc-calls" | tr -d ' ')" "704-2 反例 failed 立即返回"
printf 'inactive\n' > "$FAKE_STATE/svc-seq"
if tool_svc_wait demo inactive; then ok "704-2 反例 inactive 立即成功"; else bad "704-2 反例 inactive 立即成功"; fi
printf 'activating\nactive\n' > "$FAKE_STATE/svc-seq"; : > "$FAKE_STATE/svc-calls"
if tool_svc_wait demo active; then ok "704-2 反例等 active 不受影响"; else bad "704-2 反例等 active 不受影响"; fi
# 一直 deactivating 到超时必须失败，不假成功
printf 'deactivating\n%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 > "$FAKE_STATE/svc-seq"
if tool_svc_wait demo inactive; then bad "704-2 一直 deactivating 超时应失败"; else ok "704-2 一直 deactivating 超时应失败"; fi
unset -f sleep tool_svc_state

echo "== 3 关旧写前复查 + cancel fired rc=2 =="
state_ensure_dir >/dev/null
_sf=$(_exec_ssh_state_file ssh-port)
printf 'unit=vpsdazi-test-unit\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$_sf"
echo active > "$FAKE_STATE/timer-state"; echo inactive > "$FAKE_STATE/svc-state"
rm -f "${_sf}.vpsdazi-test-unit.fired"
_EXEC_SSH_SECOND_CONN=yes
# 存根：早期检查全过，备份阶段模拟安全网刚触发（竞态窗口）
_exec_is_tty() { return 0; }
_exec_ssh_restriction_inherit_check() { return 0; }
_exec_fw_persisted_new_port_state() { echo confirmed; }
_exec_ssh_old_port_guidance() { echo "guidance"; }
_exec_cloud_web_ssh_warn_print() { :; }
_exec_backup_or_stop() {
  _EXEC_BACKUP_RESULT="$WORK/bak"
  [ -f "$FAKE_STATE/fire-during-backup" ] && touch "${_sf}.vpsdazi-test-unit.fired"
  return 0
}
_exec_write_file() { echo "write $1" >> "$FAKE_LOG"; return 0; }
_exec_sshd_syntax_ok() { return 0; }
_exec_ssh_restart_apply() { return 0; }
_exec_ssh_listen_check() { return 0; }
touch "$FAKE_STATE/fire-during-backup"; : > "$FAKE_LOG"
out=$(_exec_ssh_close_old_offer "$WORK/conf" no "22" "30804" 2>&1); rc=$?
assert_log_not_contains "704-3 备份期间安全网触发则不写关旧配置" "write "
assert_contains "$out" "双监听保留" "704-3 触发后保留双监听明说"
rm -f "$FAKE_STATE/fire-during-backup" "${_sf}.vpsdazi-test-unit.fired"
printf 'unit=vpsdazi-test-unit\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$_sf"
# 合法例外：安全网仍挂着且时间够，正常关旧写配置
_exec_ssh_safety_net_cancel() { return 0; }
: > "$FAKE_LOG"
out=$(_exec_ssh_close_old_offer "$WORK/conf" no "22" "30804" 2>&1); rc=$?
assert_log_contains "704-3 反例安全网正常时关旧照常写配置" "write "
# cancel fired：状态文件在 + fired 标记
printf 'unit=vpsdazi-test-unit\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$_sf"
touch "${_sf}.vpsdazi-test-unit.fired"
echo inactive > "$FAKE_STATE/timer-state"; echo inactive > "$FAKE_STATE/svc-state"
# 恢复真 cancel 实现（上面存根覆盖过，重新 source exec 段不可行；
# 用子 shell 重跑取消断言）
cancel_out=$(bash -c '
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$VPSDAZI_SYSROOT"'" VPSDAZI_STATE_DIR="'"$VPSDAZI_STATE_DIR"'" FAKE_STATE="'"$FAKE_STATE"'" FAKE_LOG="'"$FAKE_LOG"'"
  PATH="'"$FAKEBIN"':$PATH"; export PATH
  . core/detect.sh; . core/state.sh; . core/rules.sh; . core/exec.sh
  _exec_ssh_timer_set ssh-port vpsdazi-test-unit
  _exec_ssh_safety_net_cancel ssh-port; echo "rc=$?"
' 2>&1)
assert_contains "$cancel_out" "rc=2" "704-3 cancel 时 fired 返回 rc=2"
if [ -f "$_sf" ] && [ -f "${_sf}.vpsdazi-test-unit.fired" ]; then ok "704-3 fired 时状态与标记保留"; else bad "704-3 fired 时状态与标记保留"; fi
# 状态文件已被回滚自清、只剩 fired：同样 rc=2 不冒充取消成功
rm -f "$_sf"
cancel_out=$(bash -c '
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$VPSDAZI_SYSROOT"'" VPSDAZI_STATE_DIR="'"$VPSDAZI_STATE_DIR"'" FAKE_STATE="'"$FAKE_STATE"'" FAKE_LOG="'"$FAKE_LOG"'"
  PATH="'"$FAKEBIN"':$PATH"; export PATH
  . core/detect.sh; . core/state.sh; . core/rules.sh; . core/exec.sh
  _exec_ssh_timer_set ssh-port vpsdazi-test-unit
  _exec_ssh_safety_net_cancel ssh-port; echo "rc=$?"
' 2>&1)
assert_contains "$cancel_out" "rc=2" "704-3 状态已自清只剩 fired 仍 rc=2"
# 合法例外：无 fired 正常取消 rc=0
rm -f "${_sf}.vpsdazi-test-unit.fired"
printf 'unit=vpsdazi-test-unit\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$_sf"
cancel_out=$(bash -c '
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$VPSDAZI_SYSROOT"'" VPSDAZI_STATE_DIR="'"$VPSDAZI_STATE_DIR"'" FAKE_STATE="'"$FAKE_STATE"'" FAKE_LOG="'"$FAKE_LOG"'"
  PATH="'"$FAKEBIN"':$PATH"; export PATH
  . core/detect.sh; . core/state.sh; . core/rules.sh; . core/exec.sh
  _exec_ssh_timer_set ssh-port vpsdazi-test-unit
  _exec_ssh_safety_net_cancel ssh-port; echo "rc=$?"
' 2>&1)
assert_contains "$cancel_out" "rc=0" "704-3 反例无 fired 正常取消 rc=0"

# 同类：UFW 安全网取消时 fired 同样 rc=2（状态已自清只剩标记）
rm -f "$VPSDAZI_STATE_DIR/ufw-disable.state"
touch "$VPSDAZI_STATE_DIR/ufw-disable.state.vpsdazi-test-unit.fired"
echo inactive > "$FAKE_STATE/timer-state"; echo inactive > "$FAKE_STATE/svc-state"
cancel_out=$(bash -c '
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$VPSDAZI_SYSROOT"'" VPSDAZI_STATE_DIR="'"$VPSDAZI_STATE_DIR"'" FAKE_STATE="'"$FAKE_STATE"'" FAKE_LOG="'"$FAKE_LOG"'"
  PATH="'"$FAKEBIN"':$PATH"; export PATH
  . core/detect.sh; . core/state.sh; . core/rules.sh; . core/exec.sh
  _EXEC_UFW_TIMER_UNIT=vpsdazi-test-unit
  _exec_ufw_timer_cancel; echo "rc=$?"
' 2>&1)
assert_contains "$cancel_out" "rc=2" "704-3 同类 UFW 安全网 cancel fired rc=2"
rm -f "$VPSDAZI_STATE_DIR/ufw-disable.state.vpsdazi-test-unit.fired"

echo "== 4 命令集启用后提示前重拍快照 =="
mkdir -p "$VPSDAZI_SYSROOT/etc/default"; printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
reset_policies
echo inactive > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/ufw-boot"
rm -f "$VPSDAZI_STATE_DIR/ufw-disable.state"
# 存根命令集依赖，只留被测编排
vpscmd_ufw_present() { return 0; }
vpscmd_ssh_evidence() { VPSCMD_SSH_CONFIDENCE=confirmed; VPSCMD_SSH_PORTS=30804; }
vpscmd_ssh_port_display() { :; }
vpscmd_ufw_default_in() { echo deny; }
vpscmd_ufw_rule_exists() { [ -f "$FAKE_STATE/v6-missing" ] && [ "${3:-}" = "v6only" ] && return 1; return 0; }
vpscmd_docker_bypass() { echo no; }
vpscmd_require_mutation() { return 0; }
vpscmd_confirm() { return 0; }
vpscmd_safety_gate_block() { return 0; }
vpscmd_ufw_ensure_v6() { return 0; }
vpscmd_ufw_safety_arm() { echo "arm" >> "$FAKE_LOG"; return 0; }
vpscmd_ufw_safety_cancel() { echo "cancel-arm" >> "$FAKE_LOG"; return 0; }
vpscmd_ufw_second_conn_evidence() { echo "evidence" >> "$FAKE_LOG"; echo yes; }
_exec_ssh_snapshot_peers() { echo "snapshot $1" >> "$FAKE_LOG"; _EXEC_SSH_SNAPSHOT_EPOCH=$(date +%s); }
detect_has_global_ipv6() { return 1; }
out=$(printf '1\n' | vpscmd_fw_ufw_enable 2>&1); rc=$?
snap_count=$(grep -c '^snapshot ' "$FAKE_LOG" || true)
assert_eq "2" "$snap_count" "704-4 启用前后各拍一次连接快照"
# 顺序：第二次 snapshot 必须在 ufw enable 之后、evidence 之前
order=$(grep -nE '^(snapshot |ufw --force enable|evidence)' "$FAKE_LOG" | paste -sd' ' -)
snap2_line=$(grep -n '^snapshot ' "$FAKE_LOG" | tail -n1 | cut -d: -f1)
enable_line=$(grep -n '^ufw --force enable' "$FAKE_LOG" | head -n1 | cut -d: -f1)
ev_line=$(grep -n '^evidence' "$FAKE_LOG" | head -n1 | cut -d: -f1)
if [ -n "$snap2_line" ] && [ -n "$enable_line" ] && [ -n "$ev_line" ] \
   && [ "$snap2_line" -gt "$enable_line" ] && [ "$snap2_line" -lt "$ev_line" ]; then
  ok "704-4 重拍在启用后、核对新连接前（$order）"
else
  bad "704-4 重拍在启用后、核对新连接前（$order）"
fi
# 合法例外：v6 放行缺失走 partial 不提示新连接，不重拍
reset_policies
echo inactive > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/ufw-boot"
touch "$FAKE_STATE/v6-missing"
out=$(printf '1\n' | vpscmd_fw_ufw_enable 2>&1); rc=$?
snap_count=$(grep -c '^snapshot ' "$FAKE_LOG" || true)
assert_eq "1" "$snap_count" "704-4 反例 partial 不提示时不重拍"
assert_contains "$out" "IPv6" "704-4 反例 partial 明说 v6 缺失"
rm -f "$FAKE_STATE/v6-missing"
# 命令集 policy 守卫：DROP 时启用被拦（与一条龙共用 helper）
reset_policies; echo DROP > "$FAKE_STATE/ipt4-input"
echo inactive > "$FAKE_STATE/ufw-state"
out=$(printf '1\n' | vpscmd_fw_ufw_enable 2>&1); rc=$?
assert_contains "$out" "保持现有防火墙不变" "704-4/1 命令集 policy DROP 保持现有防火墙不变（7.0.5 文案）"
assert_log_not_contains "704-4/1 命令集 policy DROP 未启用" "ufw --force enable"
assert_log_not_contains "704-4/1 命令集 policy DROP 未挂网" "arm"

echo "test-v704 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
