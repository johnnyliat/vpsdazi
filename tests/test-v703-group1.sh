#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2034
# 7.0.3 第一组回归：P0-03 孤儿 timer、P0-02 SSH active+disabled、
# P0-05 历史恢复高风险分类、P0-01 IPV6 切换独立 timer、
# P1-01 新端口继承来源限制、P0-04 持久化规则未加载、
# P1-07 入口绕安全网阻断。假命令隔离，不改真实系统。
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3（期望 [$1] 实际 [$2]）"; fi; }
assert_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3（没找到 [$2]）" ;; esac; }
assert_not_contains() { case "$1" in *"$2"*) bad "$3（不应出现 [$2]）" ;; *) ok "$3" ;; esac; }
assert_file_contains() { if [ -f "$1" ] && grep -qF -- "$2" "$1"; then ok "$3"; else bad "$3（$1 没找到 [$2]）"; fi; }
assert_exists() { if [ -e "$1" ]; then ok "$2"; else bad "$2（$1 不存在）"; fi; }
assert_absent() { if [ ! -e "$1" ]; then ok "$2"; else bad "$2（$1 不该存在）"; fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAKEBIN="$WORK/bin"; FAKE_STATE="$WORK/fake-state"; FAKE_LOG="$WORK/cmd.log"
export VPSDAZI_TEST_MODE=1 VPSDAZI_TEST_ASSUME_TTY=1
export VPSDAZI_SYSROOT="$WORK/sysroot" VPSDAZI_STATE_DIR="$WORK/state"
export FAKE_STATE FAKE_LOG
mkdir -p "$FAKEBIN" "$FAKE_STATE"
PATH="$FAKEBIN:$PATH"; export PATH

make_fake() { cat > "$FAKEBIN/$1"; chmod +x "$FAKEBIN/$1"; }

make_fake systemctl <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
S="$FAKE_STATE"
case "$1" in
  is-enabled)
    case "$2" in
      *.timer) [ -f "$S/timer-enabled-$2" ] && { echo enabled; exit 0; }; echo disabled; exit 1 ;;
      ssh|sshd|ssh.service|sshd.service) v=$(cat "$S/ssh-service-enabled" 2>/dev/null || echo enabled) ;;
      ssh.socket|sshd.socket) v=$(cat "$S/ssh-socket-enabled" 2>/dev/null || echo disabled) ;;
      ufw|ufw.service) v=$(cat "$S/ufw-enabled" 2>/dev/null || echo enabled) ;;
      fail2ban|fail2ban.service) v=$(cat "$S/fail2ban-enabled" 2>/dev/null || echo enabled) ;;
      netfilter-persistent) v=$(cat "$S/netfilter-persistent-enabled" 2>/dev/null || echo disabled) ;;
      nftables) v=$(cat "$S/nftables-enabled" 2>/dev/null || echo disabled) ;;
      vpsdazi-safety-check.service) [ -f "$S/boot-check-enabled" ] && v=enabled || v=disabled ;;
      *) v=enabled ;;
    esac
    echo "$v"; [ "$v" = enabled ] && exit 0; exit 1 ;;
  is-active)
    case "$2" in
      *.timer)
        if [ -f "$S/verify-fail-$2" ]; then rm -f "$S/verify-fail-$2"; echo inactive; exit 3; fi
        [ -f "$S/timer-$2" ] && { echo active; exit 0; }; echo inactive; exit 3 ;;
      ssh|sshd|ssh.service|sshd.service) v=$(cat "$S/ssh-service-state" 2>/dev/null || echo active) ;;
      ssh.socket|sshd.socket) v=$(cat "$S/ssh-socket-state" 2>/dev/null || echo inactive) ;;
      fail2ban|fail2ban.service) [ -f "$S/fail2ban-active" ] && v=active || v=inactive ;;
      vpsdazi-*.service) v=inactive ;;
      *) v=active ;;
    esac
    echo "$v"; [ "$v" = active ] && exit 0; exit 3 ;;
  cat) echo "[Service]"; exit 0 ;;
  show) echo "[::]:22 (Stream)"; exit 0 ;;
  stop)
    case "$2" in
      *.timer) [ -f "$S/fail-stop-timer" ] && exit 1; rm -f "$S/timer-$2"; exit 0 ;;
      ssh|sshd|ssh.service|sshd.service) echo inactive > "$S/ssh-service-state"; exit 0 ;;
      ssh.socket|sshd.socket) echo inactive > "$S/ssh-socket-state"; exit 0 ;;
    esac
    exit 0 ;;
  start|restart)
    case "$2" in
      ssh|sshd|ssh.service|sshd.service) echo active > "$S/ssh-service-state"; exit 0 ;;
      ssh.socket|sshd.socket)
        if [ "$(cat "$S/ssh-service-state" 2>/dev/null || echo active)" = active ]; then exit 1; fi
        echo active > "$S/ssh-socket-state"; exit 0 ;;
      fail2ban|fail2ban.service) touch "$S/fail2ban-active"; exit 0 ;;
    esac
    exit 0 ;;
  reload)
    case "$2" in
      ssh|sshd|ssh.service|sshd.service)
        [ "$(cat "$S/ssh-service-state" 2>/dev/null || echo active)" = active ] && exit 0; exit 1 ;;
    esac
    exit 0 ;;
  enable|disable)
    [ "$1" = enable ] && v=enabled || v=disabled
    case "$2" in
      ufw|ufw.service)
        [ "$1" = enable ] && [ -f "$S/fail-systemctl-enable-ufw" ] && exit 1
        echo "$v" > "$S/ufw-enabled" ;;
      ssh|sshd|ssh.service|sshd.service) echo "$v" > "$S/ssh-service-enabled" ;;
      ssh.socket|sshd.socket) echo "$v" > "$S/ssh-socket-enabled" ;;
      fail2ban|fail2ban.service) echo "$v" > "$S/fail2ban-enabled" ;;
      netfilter-persistent) echo "$v" > "$S/netfilter-persistent-enabled" ;;
      nftables) echo "$v" > "$S/nftables-enabled" ;;
      vpsdazi-safety-check.service)
        if [ "$1" = enable ]; then touch "$S/boot-check-enabled"; else rm -f "$S/boot-check-enabled"; fi ;;
      *.timer)
        if [ "$1" = enable ]; then touch "$S/timer-enabled-$2"; else rm -f "$S/timer-enabled-$2"; fi ;;
    esac
    exit 0 ;;
  daemon-reload) exit 0 ;;
esac
exit 0
EOF

make_fake systemd-run <<'EOF'
#!/bin/sh
echo "systemd-run $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-systemd-run" ] && exit 1
for a in "$@"; do
  case "$a" in
    --unit=*)
      unit="${a#--unit=}"
      if [ -f "$FAKE_STATE/fail-timer-verify-once" ]; then
        touch "$FAKE_STATE/timer-$unit.timer" "$FAKE_STATE/verify-fail-$unit.timer"
      elif [ ! -f "$FAKE_STATE/fail-timer-verify" ]; then
        touch "$FAKE_STATE/timer-$unit.timer"
      fi
      ;;
  esac
done
exit 0
EOF

make_fake ufw <<'EOF'
#!/bin/sh
echo "ufw $*" >> "$FAKE_LOG"
S="$FAKE_STATE"
active=$(cat "$S/ufw-active" 2>/dev/null || echo 0)
case "$1" in
  status)
    if [ "$active" = 1 ]; then echo "Status: active"; else echo "Status: inactive"; fi
    if [ "${2:-}" = verbose ] && [ "$active" = 1 ]; then
      echo "Default: deny (incoming), allow (outgoing), disabled (routed)"
      cat "$S/ufw-rules" 2>/dev/null
    fi
    if [ "${2:-}" = numbered ]; then
      awk '{ printf "[%2d] %s\n", NR, $0 }' "$S/ufw-rules" 2>/dev/null
    elif [ "${2:-}" != verbose ]; then
      cat "$S/ufw-rules" 2>/dev/null
    fi
    ;;
  allow)
    grep -Eq "^$2 (ALLOW|LIMIT)( IN)? Anywhere$" "$S/ufw-rules" 2>/dev/null || \
      echo "$2 ALLOW IN Anywhere" >> "$S/ufw-rules"
    if ! grep -q '^IPV6=no' "$VPSDAZI_SYSROOT/etc/default/ufw" 2>/dev/null; then
      grep -Eq "^$2 \(v6\) (ALLOW|LIMIT)( IN)? Anywhere \(v6\)$" "$S/ufw-rules" 2>/dev/null || \
        echo "$2 (v6) ALLOW IN Anywhere (v6)" >> "$S/ufw-rules"
    fi
    ;;
  disable) echo 0 > "$S/ufw-active" ;;
  --force)
    if [ "$2" = enable ]; then
      [ -f "$S/fail-ufw-enable" ] && exit 1
      echo 1 > "$S/ufw-active"
    elif [ "$2" = delete ]; then
      awk -v n="$3" 'NR != n' "$S/ufw-rules" > "$S/ufw-rules.tmp" 2>/dev/null || true
      mv "$S/ufw-rules.tmp" "$S/ufw-rules"
    fi
    ;;
  show) [ "$2" = added ] && exit 0; exit 1 ;;
  default) exit 0 ;;
esac
exit 0
EOF

make_fake sshd <<'EOF'
#!/bin/sh
echo "sshd $*" >> "$FAKE_LOG"
case "$1" in
  -t) [ -f "$FAKE_STATE/fail-sshd-t" ] && exit 1; exit 0 ;;
  -T)
    for p in $(cat "$FAKE_STATE/sshd-ports" 2>/dev/null || echo 22); do echo "port $p"; done
    echo "passwordauthentication yes"
    echo "kbdinteractiveauthentication yes"
    exit 0 ;;
esac
exit 0
EOF

make_fake ss <<'EOF'
#!/bin/sh
echo "State Recv-Q Send-Q Local Address:Port Peer Address:Port"
cat "$FAKE_STATE/ss-listeners" 2>/dev/null || printf 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:*\nLISTEN 0 128 [::]:22 [::]:*\n'
EOF

make_fake iptables <<'EOF'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/ipt-fail" ] && exit 1
case "$*" in
  "-S INPUT"|"-S")
    if [ -f "$FAKE_STATE/iptables-input" ]; then cat "$FAKE_STATE/iptables-input";
    elif [ "$(cat "$FAKE_STATE/ufw-active" 2>/dev/null)" = 1 ]; then
      echo "-P INPUT DROP"; echo "-A INPUT -j ufw-before-input"
    else echo "-P INPUT ACCEPT"; fi
    exit 0 ;;
  "-I "*) touch "$FAKE_STATE/iptables-inserted"; exit 0 ;;
  "-D "*) exit 0 ;;
esac
exit 0
EOF

make_fake ip6tables <<'EOF'
#!/bin/sh
echo "ip6tables $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/ip6-fail" ] && exit 1
case "$*" in
  "-S INPUT"|"-S")
    if [ -f "$FAKE_STATE/ip6tables-input" ]; then cat "$FAKE_STATE/ip6tables-input";
    elif [ "$(cat "$FAKE_STATE/ufw-active" 2>/dev/null)" = 1 ]; then
      echo "-P INPUT DROP"; echo "-A INPUT -j ufw6-before-input"
    else echo "-P INPUT ACCEPT"; fi
    exit 0 ;;
  "-I "*) touch "$FAKE_STATE/ip6tables-inserted"; exit 0 ;;
  "-D "*) exit 0 ;;
esac
exit 0
EOF

make_fake nft <<'EOF'
#!/bin/sh
echo "nft $*" >> "$FAKE_LOG"
case "$*" in
  "list ruleset") cat "$FAKE_STATE/nft-ruleset" 2>/dev/null || exit 1 ;;
  "list chain "*) cat "$FAKE_STATE/nft-chain" 2>/dev/null || exit 1 ;;
  "list tables"*) echo "table inet filter" ;;
  "insert rule "*) touch "$FAKE_STATE/nft-inserted"; exit 0 ;;
esac
exit 0
EOF

make_fake ip <<'EOF'
#!/bin/sh
case "$*" in
  *"-4"*) echo "2: eth0    inet 192.0.2.10/24 scope global eth0" ;;
  *"-6"*) [ -f "$FAKE_STATE/ipv6-global" ] && echo "2: eth0    inet6 2001:db8::10/64 scope global" ;;
esac
exit 0
EOF

# 生产同序加载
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
    "$VPSDAZI_SYSROOT/etc/ufw" "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all" \
    "$VPSDAZI_STATE_DIR" "$FAKE_STATE"
  printf '0\n' > "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all/disable_ipv6"
  printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
  printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
  echo 0 > "$FAKE_STATE/ufw-active"
  echo active > "$FAKE_STATE/ssh-service-state"
  echo enabled > "$FAKE_STATE/ssh-service-enabled"
  echo inactive > "$FAKE_STATE/ssh-socket-state"
  echo disabled > "$FAKE_STATE/ssh-socket-enabled"
  echo enabled > "$FAKE_STATE/ufw-enabled"
  : > "$FAKE_STATE/ufw-rules"; : > "$FAKE_LOG"
  D_IPV6_GLOBAL=no; D_SSH_PORTS=22; D_SSH_PORTS_CONFIDENCE=confirmed
  D_SSH_SOCKET=no; D_FW=ufw-inactive; D_LISTENERS_TCP=22; D_SSH_PASSWORD=yes
  D_SSH_MATCH=no
  _EXEC_SSH_TIMER_UNIT=""; _EXEC_SSH_TIMER_UNIT_PORT=""; _EXEC_SSH_TIMER_UNIT_PASSWORD=""
  _EXEC_UFW_TIMER_UNIT=""; _EXEC_SAFETY_EXPECT_PORTS=""; _EXEC_SAFETY_FW_VERIFY_CMD=""
  _EXEC_SSH_FW_TYPE=ufw; _EXEC_SSH_FW_PERSIST=""; _EXEC_SSH_SECOND_CONN=""
  _EXEC_SSH_OLD_CLOSED=""; _EXEC_SSH_SOCKET_UNIT=""
  _EXEC_SSH_ENTRY_UNIT=""; _EXEC_SSH_ENTRY_ENABLED=""; _EXEC_SSH_ENTRY_ACTIVE=""
  _EXEC_UFW_IPV6_GUARD_UNIT=""
  _exec_is_tty() { return 0; }
}

# ============ P0-03 孤儿 timer ============
reset_case
printf 'Port 22\n' > "$WORK/conf-a"; printf 'Port 22\n' > "$WORK/conf-a.bak"
_EXEC_SAFETY_EXPECT_PORTS=22
touch "$FAKE_STATE/fail-timer-verify-once"
out=$(_exec_ssh_safety_net_arm "$WORK/conf-a" "$WORK/conf-a.bak" ssh-port 2>&1); rc=$?
assert_eq 1 "$rc" "P0-03 SSH arm 验证失败返回1"
assert_contains "$(cat "$FAKE_LOG")" "systemctl stop vpsdazi-ssh-restore-ssh-port-" "P0-03 SSH arm 验证失败停刚挂timer"
assert_eq "" "$(ls "$FAKE_STATE"/timer-*.timer 2>/dev/null)" "P0-03 SSH arm 验证失败无孤儿timer残留"
assert_absent "$(_exec_ssh_state_file ssh-port)" "P0-03 SSH arm 取消已验证不留状态"
# 取消未验证：保留状态阻断
reset_case
touch "$FAKE_STATE/fail-timer-verify-once" "$FAKE_STATE/fail-stop-timer"
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$WORK/conf-a" "$WORK/conf-a.bak" ssh-port >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "P0-03 SSH arm 取消未验证返回1"
assert_exists "$(_exec_ssh_state_file ssh-port)" "P0-03 取消未验证保留状态文件阻断"
assert_file_contains "$(_exec_ssh_state_file ssh-port)" "unit=vpsdazi-ssh-restore-ssh-port-" "P0-03 保留状态记事务unit"
_exec_safety_net_gate block </dev/null >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "P0-03 保留状态被gate阻断"
# UFW arm
reset_case; echo 0 > "$FAKE_STATE/ufw-active"; _EXEC_UFW_WAS_ACTIVE=no
touch "$FAKE_STATE/fail-timer-verify-once"
_exec_ufw_timed_disable >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "P0-03 UFW arm 验证失败返回1"
assert_contains "$(cat "$FAKE_LOG")" "systemctl stop vpsdazi-ufw-restore-" "P0-03 UFW arm 验证失败停timer"
assert_eq "" "$(ls "$FAKE_STATE"/timer-*.timer 2>/dev/null)" "P0-03 UFW arm 无孤儿timer"
assert_absent "$VPSDAZI_STATE_DIR/ufw-disable.state" "P0-03 UFW arm 取消已验证不留状态"
# 快照 arm
reset_case; echo 1 > "$FAKE_STATE/ufw-active"
mkdir -p "$WORK/pre1"
printf 'ufw_enabled=yes\nssh_ports=22\n' > "$WORK/pre1/meta.txt"
printf '/etc/ssh/sshd_config\tfile\t%s\t644\t-\t-\n' "$(printf 'x\n' | sha256sum | awk '{print $1}')" > "$WORK/pre1/manifest.tsv"
touch "$FAKE_STATE/fail-timer-verify-once"
_exec_snapshot_safety_arm "$WORK/pre1" 22 >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "P0-03 快照 arm 验证失败返回1"
assert_contains "$(cat "$FAKE_LOG")" "systemctl stop vpsdazi-snapshot-restore-" "P0-03 快照 arm 验证失败停timer"
assert_eq "" "$(ls "$FAKE_STATE"/timer-*.timer 2>/dev/null)" "P0-03 快照 arm 无孤儿timer"
# commands 等价实现（exec 不在场子shell）
reset_case
touch "$FAKE_STATE/fail-timer-verify-once"
out=$(bash -c '. core/detect.sh; . core/state.sh; . core/ui.sh; . core/commands.sh; vpscmd_ufw_safety_arm; echo rc=$?' 2>&1)
assert_contains "$out" "rc=1" "P0-03 commands arm 验证失败返回1"
assert_contains "$(cat "$FAKE_LOG")" "systemctl stop vpsdazi-ufw-restore-" "P0-03 commands arm 验证失败停timer"
assert_eq "" "$(ls "$FAKE_STATE"/timer-*.timer 2>/dev/null)" "P0-03 commands arm 无孤儿timer"
reset_case
touch "$FAKE_STATE/fail-timer-verify-once" "$FAKE_STATE/fail-stop-timer"
bash -c '. core/detect.sh; . core/state.sh; . core/ui.sh; . core/commands.sh; vpscmd_ufw_safety_arm' >/dev/null 2>&1
assert_exists "$VPSDAZI_STATE_DIR/ufw-disable.state" "P0-03 commands 取消未验证保留状态阻断"
# 共享状态删前核事务身份
reset_case; mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=other-unit\ndeadline_epoch=9999999999\nrestore_cmd=true\n' > "$VPSDAZI_STATE_DIR/shared.state"
if declare -F _exec_safety_state_remove_if_unit >/dev/null; then
  _exec_safety_state_remove_if_unit "$VPSDAZI_STATE_DIR/shared.state" my-unit; rc=$?
  assert_eq 1 "$rc" "P0-03 身份不符拒绝删共享状态"
  assert_exists "$VPSDAZI_STATE_DIR/shared.state" "P0-03 身份不符状态保留"
  _exec_safety_state_remove_if_unit "$VPSDAZI_STATE_DIR/shared.state" other-unit; rc=$?
  assert_eq 0 "$rc" "P0-03 身份相符可删状态"
  assert_absent "$VPSDAZI_STATE_DIR/shared.state" "P0-03 身份相符状态已删"
else
  bad "P0-03 身份核对helper存在"
fi
# 合法例外：正常 arm 成功不受影响
reset_case; _EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$WORK/conf-a" "$WORK/conf-a.bak" ssh-port >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "P0-03 合法正常arm成功"
assert_exists "$(_exec_ssh_state_file ssh-port)" "P0-03 合法arm状态落盘"

# ============ P0-02 SSH active+disabled ============
reset_case
echo active > "$FAKE_STATE/ssh-service-state"; echo disabled > "$FAKE_STATE/ssh-service-enabled"
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$WORK/conf-a" "$WORK/conf-a.bak" ssh-port >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "P0-02 active+disabled arm成功"
assert_file_contains "$(_exec_ssh_state_file ssh-port)" "ssh_unit=ssh.service" "P0-02 状态记真实unit"
assert_file_contains "$(_exec_ssh_state_file ssh-port)" "ssh_unit_enabled=disabled" "P0-02 状态记原disabled"
# 模拟事务中途停服/重启后 service inactive+disabled，安全网恢复须拉起记录unit
echo inactive > "$FAKE_STATE/ssh-service-state"; : > "$FAKE_LOG"
_restore_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file ssh-port)")
/bin/sh -c "$_restore_cmd" >/dev/null 2>&1
assert_eq active "$(cat "$FAKE_STATE/ssh-service-state")" "P0-02 安全网恢复拉起active+disabled原服务"
assert_eq disabled "$(cat "$FAKE_STATE/ssh-service-enabled")" "P0-02 恢复保留disabled不擅自enable"
assert_not_contains "$(cat "$FAKE_LOG")" "systemctl enable ssh" "P0-02 恢复不enable ssh"
# 回滚 restart_apply 用记录值
reset_case
echo active > "$FAKE_STATE/ssh-service-state"; echo disabled > "$FAKE_STATE/ssh-service-enabled"
_exec_ssh_entry_capture
echo inactive > "$FAKE_STATE/ssh-service-state"; : > "$FAKE_LOG"
_exec_ssh_restart_apply; rc=$?
assert_eq 0 "$rc" "P0-02 回滚restart用记录unit成功"
assert_eq active "$(cat "$FAKE_STATE/ssh-service-state")" "P0-02 回滚后服务active"
assert_eq disabled "$(cat "$FAKE_STATE/ssh-service-enabled")" "P0-02 回滚保留disabled"
echo inactive > "$FAKE_STATE/ssh-service-state"
_exec_ssh_reload; rc=$?
assert_eq 0 "$rc" "P0-02 reload遇停服按记录unit拉起"
assert_eq active "$(cat "$FAKE_STATE/ssh-service-state")" "P0-02 reload后服务active"
# socket active+disabled
reset_case
echo inactive > "$FAKE_STATE/ssh-service-state"; echo disabled > "$FAKE_STATE/ssh-service-enabled"
echo active > "$FAKE_STATE/ssh-socket-state"; echo disabled > "$FAKE_STATE/ssh-socket-enabled"
D_SSH_SOCKET=yes
_exec_ssh_entry_capture
assert_eq "ssh.socket" "${_EXEC_SSH_ENTRY_UNIT:-}" "P0-02 记录真实socket unit"
echo inactive > "$FAKE_STATE/ssh-socket-state"; : > "$FAKE_LOG"
_frag=$(_exec_ssh_apply_cmd "$_EXEC_SSH_ENTRY_UNIT"); _a=fail; eval "$_frag"
assert_eq ok "$_a" "P0-02 socket恢复片段成功"
assert_eq active "$(cat "$FAKE_STATE/ssh-socket-state")" "P0-02 socket恢复后active"
assert_eq disabled "$(cat "$FAKE_STATE/ssh-socket-enabled")" "P0-02 socket保留disabled"
# 合法例外 enabled 服务照常
reset_case
_exec_ssh_entry_capture
assert_eq "ssh.service" "${_EXEC_SSH_ENTRY_UNIT:-}" "P0-02 合法enabled记录service"
_exec_ssh_restart_apply; rc=$?
assert_eq 0 "$rc" "P0-02 合法enabled restart成功"

# ============ P0-05 历史恢复高风险分类 ============
mk_hist() { # dir orig content
  mkdir -p "$1$(dirname "$2")"
  printf '%s\n' "$3" > "$1$2"
  printf '%s\t%s\t%s\t2026-01-01\n' "$2" "$1$2" "$(sha256sum "$1$2" | awk '{print $1}')" > "$1/manifest.tsv"
}
for _p in /etc/ssh/sshd_config.d/00-vpsdazi.conf /etc/ssh/sshd_config \
          /etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf \
          /etc/systemd/system/sshd.socket.d/override.conf \
          /etc/ufw/user.rules /etc/ufw/ufw.conf /etc/default/ufw; do
  reset_case; mk_hist "$WORK/hist1" "$_p" "evil"
  out=$(ui_hist_preview_config "$WORK/hist1" 2>&1); rc=$?
  assert_eq 1 "$rc" "P0-05 预览禁止普通覆盖 $_p"
  assert_contains "$out" "禁止普通覆盖" "P0-05 预览明说禁止普通覆盖 $_p"
done
reset_case; mk_hist "$WORK/hist1" /etc/ssh/sshd_config "evil"
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh"; printf 'orig\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
_ui_hist_restore_config_locked "$WORK/hist1" </dev/null >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "P0-05 执行禁止普通覆盖SSH配置"
assert_eq orig "$(cat "$VPSDAZI_SYSROOT/etc/ssh/sshd_config")" "P0-05 执行未覆盖SSH配置"
# 合法例外普通配置可预览
reset_case; mk_hist "$WORK/hist1" /etc/timezone "Asia/Shanghai"
out=$(ui_hist_preview_config "$WORK/hist1" 2>&1); rc=$?
assert_eq 0 "$rc" "P0-05 合法普通配置预览放行"

# ============ P0-01 IPV6 切换独立 timer ============
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
: > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
_exec_ufw_ipv6_enable_active 22 >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "P0-01 IPV6切换成功"
assert_contains "$(cat "$FAKE_LOG")" "systemd-run --collect --on-active=5min --unit=vpsdazi-ufw-ipv6-guard-" "P0-01 切换前挂独立guard timer"
assert_absent "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" "P0-01 核对后取消guard状态"
assert_eq "" "$(ls "$FAKE_STATE"/timer-vpsdazi-ufw-ipv6-guard-*.timer 2>/dev/null)" "P0-01 核对后guard timer已停"
assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" "IPV6=yes" "P0-01 IPV6=yes生效"
assert_eq 1 "$(cat "$FAKE_STATE/ufw-active")" "P0-01 切换后UFW active"
# guard 恢复命令：模拟 kill 窗口（已 disable、IPV6=yes、自启被改）
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; echo disabled > "$FAKE_STATE/ufw-enabled"
printf 'IPV6=no\n' > "$WORK/ufw-def.bak"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
if declare -F _exec_ufw_ipv6_guard_arm >/dev/null; then
  _exec_ufw_ipv6_guard_arm "$VPSDAZI_SYSROOT/etc/default/ufw" "$WORK/ufw-def.bak" disabled >/dev/null 2>&1; rc=$?
  assert_eq 0 "$rc" "P0-01 guard可挂"
  assert_exists "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" "P0-01 guard状态落盘"
  echo 0 > "$FAKE_STATE/ufw-active"; echo enabled > "$FAKE_STATE/ufw-enabled"
  _gcmd=$(sed -n 's/^restore_cmd=//p' "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state")
  /bin/sh -c "$_gcmd" >/dev/null 2>&1
  assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" "IPV6=no" "P0-01 guard恢复原IPV6配置"
  assert_eq 1 "$(cat "$FAKE_STATE/ufw-active")" "P0-01 guard恢复UFW active"
  assert_eq disabled "$(cat "$FAKE_STATE/ufw-enabled")" "P0-01 guard恢复原自启disabled"
  assert_absent "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" "P0-01 guard恢复核验后清状态"
else
  bad "P0-01 guard helper存在"
fi
# guard 挂不上：不切换、不 disable
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
: > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
touch "$FAKE_STATE/fail-timer-verify"
_exec_ufw_ipv6_enable_active 22 >/dev/null 2>&1; rc=$?
assert_eq 2 "$rc" "P0-01 guard挂不上停手"
assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" "IPV6=no" "P0-01 guard挂不上不改IPV6"
assert_not_contains "$(cat "$FAKE_LOG")" "ufw disable" "P0-01 guard挂不上不disable"
# 合法例外 IPV6 已开不挂 guard
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
_exec_ufw_ipv6_enable_active 22 >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "P0-01 合法IPV6已开直接过"
assert_not_contains "$(cat "$FAKE_LOG")" "ufw-ipv6-guard" "P0-01 合法已开不挂guard"

# ============ P1-01 新端口继承来源限制 ============
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
printf '22/tcp ALLOW IN 203.0.113.0/24\n22/tcp (v6) ALLOW IN 2001:db8::/32\n' > "$FAKE_STATE/ufw-rules"
if declare -F _exec_ssh_restriction_inherit_check >/dev/null; then
  _exec_ssh_restriction_inherit_check 22 2222; rc=$?
  assert_eq 1 "$rc" "P1-01 旧受限新无规则停手"
  assert_contains "${_EXEC_RESTRICTION_DETAIL:-}" "来源限定" "P1-01 停手明说来源限定"
  printf '22/tcp ALLOW IN 203.0.113.0/24\n22/tcp (v6) ALLOW IN 2001:db8::/32\n2222/tcp ALLOW IN 203.0.113.0/24\n2222/tcp (v6) ALLOW IN 2001:db8::/32\n' > "$FAKE_STATE/ufw-rules"
  _exec_ssh_restriction_inherit_check 22 2222; rc=$?
  assert_eq 0 "$rc" "P1-01 旧受限新等效受限放行"
  printf '22/tcp ALLOW IN 203.0.113.0/24\n22/tcp (v6) ALLOW IN 2001:db8::/32\n2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
  _exec_ssh_restriction_inherit_check 22 2222; rc=$?
  assert_eq 1 "$rc" "P1-01 旧受限新全来源停手"
  printf '22/tcp ALLOW IN Anywhere\n22/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
  _exec_ssh_restriction_inherit_check 22 2222; rc=$?
  assert_eq 0 "$rc" "P1-01 合法旧全来源新无规则放行"
  # iptables 路径
  reset_case; echo 0 > "$FAKE_STATE/ufw-active"
  printf -- '-P INPUT DROP\n-A INPUT -s 203.0.113.0/24 -p tcp --dport 22 -j ACCEPT\n' > "$FAKE_STATE/iptables-input"
  printf -- '-P INPUT ACCEPT\n' > "$FAKE_STATE/ip6tables-input"
  _exec_ssh_restriction_inherit_check 22 2222; rc=$?
  assert_eq 1 "$rc" "P1-01 iptables旧受限新被拦停手不补全来源"
  printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 22 -j ACCEPT\n' > "$FAKE_STATE/iptables-input"
  _exec_ssh_restriction_inherit_check 22 2222; rc=$?
  assert_eq 0 "$rc" "P1-01 合法iptables旧全来源放行"
  # nft 路径
  reset_case; echo 0 > "$FAKE_STATE/ufw-active"
  printf -- '-P INPUT ACCEPT\n' > "$FAKE_STATE/iptables-input"
  printf -- '-P INPUT ACCEPT\n' > "$FAKE_STATE/ip6tables-input"
  printf 'table inet filter {\n chain input {\n  type filter hook input priority 0; policy drop;\n  ip saddr 203.0.113.0/24 tcp dport 22 accept\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
  cp "$FAKE_STATE/nft-ruleset" "$FAKE_STATE/nft-chain"
  _exec_ssh_restriction_inherit_check 22 2222; rc=$?
  assert_eq 1 "$rc" "P1-01 nft旧受限新无等效停手"
else
  bad "P1-01 继承检查helper存在"
fi

# ============ P0-04 持久化规则未加载 ============
if declare -F _exec_fw_persisted_new_port_state >/dev/null; then
  reset_case; mkdir -p "$VPSDAZI_SYSROOT/etc/iptables"
  echo enabled > "$FAKE_STATE/netfilter-persistent-enabled"
  printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 22 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/iptables/rules.v4"
  assert_eq unconfirmed "$(_exec_fw_persisted_new_port_state 2222)" "P0-04 落盘规则拦新端口未确认"
  echo disabled > "$FAKE_STATE/netfilter-persistent-enabled"
  assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "P0-04 合法持久化服务未启用不加载落盘"
  echo enabled > "$FAKE_STATE/netfilter-persistent-enabled"
  printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 2222 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/iptables/rules.v4"
  assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "P0-04 合法落盘含新端口放行"
  reset_case; echo enabled > "$FAKE_STATE/nftables-enabled"
  printf 'table inet filter { chain input { type filter hook input priority 0; policy drop; tcp dport 22 accept } }\n' > "$VPSDAZI_SYSROOT/etc/nftables.conf"
  assert_eq unconfirmed "$(_exec_fw_persisted_new_port_state 2222)" "P0-04 nft落盘拦新端口未确认"
  echo disabled > "$FAKE_STATE/nftables-enabled"
  assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "P0-04 合法nftables未启用不加载"
  reset_case; echo 0 > "$FAKE_STATE/ufw-active"; echo enabled > "$FAKE_STATE/ufw-enabled"
  printf 'ENABLED=yes\n' > "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf"
  printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
  assert_eq unconfirmed "$(_exec_fw_persisted_new_port_state 2222)" "P0-04 UFW已保存规则未加载拦新端口"
  printf 'ENABLED=no\n' > "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf"
  assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "P0-04 合法UFW ENABLED=no不加载"
  reset_case
  assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "P0-04 合法无落盘规则放行"
else
  bad "P0-04 落盘检查helper存在"
fi
# 关旧前查落盘：无法确认保留双监听
reset_case; mkdir -p "$VPSDAZI_SYSROOT/etc/iptables" "$VPSDAZI_STATE_DIR"
echo enabled > "$FAKE_STATE/netfilter-persistent-enabled"
printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 22 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/iptables/rules.v4"
printf 'Port 22\nPort 2222\n' > "$WORK/dual.conf"
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
touch "$FAKE_STATE/timer-vpsdazi-ssh-restore-ssh-port-test.timer"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_FW_TYPE=ufw
out=$(_exec_ssh_close_old_offer "$WORK/dual.conf" no 22 2222 2>&1)
assert_contains "$out" "双监听" "P0-04 关旧前落盘未确认保留双监听"
assert_contains "$out" "落盘" "P0-04 关旧停手明说落盘规则"
assert_file_contains "$WORK/dual.conf" "Port 22" "P0-04 未关旧端口配置未改"
assert_eq "" "${_EXEC_SSH_OLD_CLOSED:-}" "P0-04 旧端口未标已关"

# ============ P1-07 入口绕安全网阻断 ============
reset_case; mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
out=$(_exec_safety_net_gate block </dev/null 2>&1); rc=$?
assert_eq 1 "$rc" "P1-07 gate只读阻断版有待恢复返回1"
assert_contains "$out" "history" "P1-07 gate阻断指引history取消入口"
reset_case
_exec_safety_net_gate block </dev/null >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "P1-07 合法无待恢复gate放行"
# commands 防火墙改规则入口
reset_case; echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW IN Anywhere\n22/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
# 接缝7：开放端口自救放行（明说安全网风险）；删除放行仍阻断
out=$(printf '8080\ny\n' | vpscmd_fw_rule_change allow tcp 2>&1)
assert_contains "$(cat "$FAKE_STATE/ufw-rules")" "8080" "接缝7 commands开放端口自救放行已加规则"
assert_contains "$out" "自救放行" "接缝7 commands自救放行明说安全网风险"
printf '8080/tcp ALLOW IN Anywhere\n8080/tcp (v6) ALLOW IN Anywhere (v6)\n' >> "$FAKE_STATE/ufw-rules"
vpscmd_ssh_evidence() { VPSCMD_SSH_PORTS=22; VPSCMD_SSH_CONFIDENCE=confirmed; VPSCMD_SSH_EVIDENCE='生效配置 22；实际监听 22；'; }
out=$(printf '8080\ny\n' | vpscmd_fw_rule_change delete tcp 2>&1)
assert_contains "$(cat "$FAKE_STATE/ufw-rules")" "8080/tcp ALLOW IN Anywhere" "P1-07 commands删除放行被安全网阻断未删规则"
assert_contains "$out" "安全网" "P1-07 commands阻断明说安全网"
# commands 关闭 UFW 入口
reset_case; echo 1 > "$FAKE_STATE/ufw-active"
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
out=$(printf 'y\ny\n' | vpscmd_fw_ufw_disable 2>&1)
assert_eq 1 "$(cat "$FAKE_STATE/ufw-active")" "P1-07 commands关UFW被阻断仍active"
# toolbox 入口（外部/写入工具）
reset_case
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
out=$(tool_run fail2ban </dev/null 2>&1); rc=$?
assert_eq 2 "$rc" "P1-07 toolbox写入工具被阻断返回2"
assert_contains "$out" "安全网" "P1-07 toolbox阻断明说安全网"
# 合法例外只读工具不阻断
out=$(tool_run overview </dev/null 2>&1); rc=$?
assert_not_contains "$out" "安全网待恢复" "P1-07 合法只读工具不被gate阻断"
# ui 历史恢复入口
reset_case; mk_hist "$WORK/hist1" /etc/timezone "Asia/Shanghai"
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
out=$(ui_hist_restore_config "$WORK/hist1" </dev/null 2>&1); rc=$?
assert_eq 2 "$rc" "P1-07 ui历史恢复被阻断返回2"
assert_contains "$out" "安全网" "P1-07 ui阻断明说安全网"

# guard 恢复已执行但残留状态：复检全齐才清，不齐保留
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; echo disabled > "$FAKE_STATE/ufw-enabled"
printf 'IPV6=no\n' > "$WORK/ufw-def.bak"; cp "$WORK/ufw-def.bak" "$VPSDAZI_SYSROOT/etc/default/ufw"
printf 'unit=vpsdazi-ufw-ipv6-guard-test\nmodule=ufw-ipv6\nboot_was=disabled\ndef=%s\nbak=%s\ndeadline_epoch=%s\nrestore_cmd=true\n' \
  "$VPSDAZI_SYSROOT/etc/default/ufw" "$WORK/ufw-def.bak" "$(( $(date +%s) - 10 ))" > "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state"
touch "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state.vpsdazi-ufw-ipv6-guard-test.fired"
_exec_safety_stale_reverify_clear "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "P0-01 guard残留复检通过清理"
assert_absent "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" "P0-01 guard残留状态已清"
printf 'unit=vpsdazi-ufw-ipv6-guard-test\nmodule=ufw-ipv6\nboot_was=disabled\ndef=%s\nbak=%s\ndeadline_epoch=%s\nrestore_cmd=true\n' \
  "$VPSDAZI_SYSROOT/etc/default/ufw" "$WORK/ufw-def.bak" "$(( $(date +%s) - 10 ))" > "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state"
touch "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state.vpsdazi-ufw-ipv6-guard-test.fired"
echo 0 > "$FAKE_STATE/ufw-active"
_exec_safety_stale_reverify_clear "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "P0-01 guard残留UFW未active不清理"
assert_exists "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" "P0-01 guard残留未验证保留"
# commands 入口类服务 gate（停 ssh 被阻断）
reset_case
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
VPSCMD_SERVICE=ssh.service
vpscmd_pick_service() { VPSCMD_SERVICE=ssh.service; return 0; }
out=$(printf 'y\ny\n' | vpscmd_svc_action stop 2>&1)
assert_eq active "$(cat "$FAKE_STATE/ssh-service-state")" "P1-07 commands停SSH服务被安全网阻断"
assert_contains "$out" "安全网" "P1-07 commands服务阻断明说安全网"

echo ""
echo "test-v703-group1：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
