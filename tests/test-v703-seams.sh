#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2034
# 7.0.3 独立审阅接缝 7 项 + 复审 4 项 P1/P2 回归：
# 1 arm 失败把 timer 不存在写待恢复 2 socket reload 跳过 active
# service 假成功 3 来源限定（v6 判定/ip6 地址族/iptables unknown
# 不被 nft 清零）4 ssh-key 免 gate 恢复 mutation 锁 5 iperf3
# guard listen 占用仍 disable 本次新启 6 落盘 not-found 豁免、
# UFW unknown 先看服务状态 7 gate 放行 svc start/fw allow 自救。
# 另：历史名单补 fail2ban/fstab、限定文案改已有来源限定。
# 假命令隔离，不改真实系统、不推、不真机。
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3（期望 [$1] 实际 [$2]）"; fi; }
assert_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3（没找到 [$2]）" ;; esac; }
assert_not_contains() { case "$1" in *"$2"*) bad "$3（不应出现 [$2]）" ;; *) ok "$3" ;; esac; }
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
  show)
    # systemctl show -p LoadState --value <unit> / -p Listen --value <unit>
    prop=""; unit=""
    for a in "$@"; do
      case "$a" in LoadState|Listen) prop="$a" ;; esac
      unit="$a"
    done
    if [ "$prop" = "LoadState" ]; then
      case "$unit" in
        *.timer) [ -f "$S/timer-$unit" ] && echo loaded || echo not-found ;;
        ssh.service|sshd.service|ssh.socket|sshd.socket|ufw.service|fail2ban.service|vpsdazi-safety-check.service) echo loaded ;;
        vpsdazi-*.service) [ -f "$S/timer-${unit%.service}.timer" ] && echo loaded || echo not-found ;;
        *) echo loaded ;;
      esac
      exit 0
    fi
    echo "[::]:22 (Stream)"; exit 0 ;;
  cat) echo "[Service]"; exit 0 ;;
  stop)
    case "$2" in
      *.timer)
        [ -f "$S/fail-stop-timer" ] && exit 1
        [ -f "$S/timer-$2" ] || exit 1
        rm -f "$S/timer-$2"; exit 0 ;;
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
    [ -f "$S/fail-reload" ] && exit 1
    case "$2" in
      ssh|sshd|ssh.service|sshd.service)
        [ "$(cat "$S/ssh-service-state" 2>/dev/null || echo active)" = active ] && exit 0; exit 1 ;;
    esac
    exit 0 ;;
  enable|disable)
    [ "$1" = enable ] && v=enabled || v=disabled
    case "$2" in
      ufw|ufw.service) echo "$v" > "$S/ufw-enabled" ;;
      ssh|sshd|ssh.service|sshd.service) echo "$v" > "$S/ssh-service-enabled" ;;
      ssh.socket|sshd.socket) echo "$v" > "$S/ssh-socket-enabled" ;;
      fail2ban|fail2ban.service) echo "$v" > "$S/fail2ban-enabled" ;;
      netfilter-persistent) echo "$v" > "$S/netfilter-persistent-enabled" ;;
      nftables) echo "$v" > "$S/nftables-enabled" ;;
      vpsdazi-safety-check.service)
        if [ "$1" = enable ]; then touch "$S/boot-check-enabled"; else rm -f "$S/boot-check-enabled"; fi ;;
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
  allow|limit)
    grep -Eq "^$2 (ALLOW|LIMIT)( IN)? Anywhere$" "$S/ufw-rules" 2>/dev/null || \
      echo "$2 ALLOW IN Anywhere" >> "$S/ufw-rules"
    if ! grep -q '^IPV6=no' "$VPSDAZI_SYSROOT/etc/default/ufw" 2>/dev/null; then
      grep -Eq "^$2 \(v6\) (ALLOW|LIMIT)( IN)? Anywhere \(v6\)$" "$S/ufw-rules" 2>/dev/null || \
        echo "$2 (v6) ALLOW IN Anywhere (v6)" >> "$S/ufw-rules"
    fi
    ;;
  delete)
    awk -v t="$3" '$0 !~ ("^" t " ")' "$S/ufw-rules" > "$S/ufw-rules.tmp" 2>/dev/null || true
    mv "$S/ufw-rules.tmp" "$S/ufw-rules" ;;
  disable) echo 0 > "$S/ufw-active" ;;
  --force)
    if [ "$2" = enable ]; then echo 1 > "$S/ufw-active";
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
  -t) exit 0 ;;
  -T) echo "port 22"; echo "passwordauthentication yes"; exit 0 ;;
esac
exit 0
EOF

make_fake ss <<'EOF'
#!/bin/sh
echo "State Recv-Q Send-Q Local Address:Port Peer Address:Port"
printf 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:*\nLISTEN 0 128 [::]:22 [::]:*\n'
EOF

make_fake iptables <<'EOF'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/ipt-fail" ] && { echo "iptables: Permission denied" >&2; exit 1; }
case "$*" in
  "-S INPUT"|"-S")
    if [ -f "$FAKE_STATE/iptables-input" ]; then cat "$FAKE_STATE/iptables-input";
    elif [ "$(cat "$FAKE_STATE/ufw-active" 2>/dev/null)" = 1 ]; then
      echo "-P INPUT DROP"; echo "-A INPUT -j ufw-before-input"
    else echo "-P INPUT ACCEPT"; fi
    exit 0 ;;
  "-I "*) exit 0 ;;
  "-D "*) exit 0 ;;
esac
exit 0
EOF

make_fake ip6tables <<'EOF'
#!/bin/sh
echo "ip6tables $*" >> "$FAKE_LOG"
if [ -f "$FAKE_STATE/ip6-family-unsupported" ]; then
  echo "ip6tables v1.8.10 (nf_tables): can't initialize ip6tables table \`filter': Address family not supported by protocol" >&2
  exit 1
fi
if [ -f "$FAKE_STATE/ip6-permission-init" ]; then
  echo "ip6tables v1.8.10 (nf_tables): can't initialize ip6tables table \`filter': Permission denied (you must be root)" >&2
  exit 1
fi
if [ -f "$FAKE_STATE/ip6-table-missing" ]; then
  echo "ip6tables v1.8.10 (nf_tables): can't initialize ip6tables table \`filter': Table does not exist (do you need to insmod?)" >&2
  exit 1
fi
if [ -f "$FAKE_STATE/ip6-protocol-unsupported" ]; then
  echo "ip6tables: Protocol not supported" >&2
  exit 1
fi
[ -f "$FAKE_STATE/ip6-fail" ] && { echo "ip6tables: Permission denied" >&2; exit 1; }
case "$*" in
  "-S INPUT"|"-S")
    if [ -f "$FAKE_STATE/ip6tables-input" ]; then cat "$FAKE_STATE/ip6tables-input";
    elif [ "$(cat "$FAKE_STATE/ufw-active" 2>/dev/null)" = 1 ]; then
      echo "-P INPUT DROP"; echo "-A INPUT -j ufw6-before-input"
    else echo "-P INPUT ACCEPT"; fi
    exit 0 ;;
  "-I "*) exit 0 ;;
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
  "insert rule "*) exit 0 ;;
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
  _EXEC_SSH_TIMER_UNIT=""; _EXEC_UFW_TIMER_UNIT=""
  _EXEC_SAFETY_EXPECT_PORTS=""; _EXEC_SAFETY_FW_VERIFY_CMD=""
  _EXEC_SSH_ENTRY_UNIT=""; _EXEC_SSH_ENTRY_ENABLED=""; _EXEC_SSH_ENTRY_ACTIVE=""
  _EXEC_UFW_IPV6_GUARD_UNIT=""
  _exec_is_tty() { return 0; }
}
printf 'Port 22\n' > "$WORK/conf-a"; printf 'Port 22\n' > "$WORK/conf-a.bak"

# ============ 1 arm 失败 timer 不存在不写待恢复 ============
# 调度失败：systemd-run 没建出 unit（LoadState not-found+inactive）
reset_case; touch "$FAKE_STATE/fail-systemd-run"
_EXEC_SAFETY_EXPECT_PORTS=22
out=$(_exec_ssh_safety_net_arm "$WORK/conf-a" "$WORK/conf-a.bak" ssh-port 2>&1); rc=$?
assert_eq 1 "$rc" "接缝1 SSH调度失败返回1"
assert_absent "$(_exec_ssh_state_file ssh-port)" "接缝1 调度失败timer不存在不写待恢复状态"
assert_contains "$out" "未写待恢复状态" "接缝1 调度失败明说未写待恢复"
_exec_safety_net_gate block </dev/null >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "接缝1 调度失败后gate不阻断"
# 验证不存在：systemd-run 成功但 timer 没建出来（gone）
reset_case; touch "$FAKE_STATE/fail-timer-verify"
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$WORK/conf-a" "$WORK/conf-a.bak" ssh-port >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "接缝1 验证不存在返回1"
assert_absent "$(_exec_ssh_state_file ssh-port)" "接缝1 验证不存在gone不写待恢复"
# 合法例外：timer 真存在但取消未验证，状态保留、deadline 真实+600
reset_case; touch "$FAKE_STATE/fail-timer-verify-once" "$FAKE_STATE/fail-stop-timer"
_EXEC_SAFETY_EXPECT_PORTS=22
_before=$(date +%s)
_exec_ssh_safety_net_arm "$WORK/conf-a" "$WORK/conf-a.bak" ssh-port >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "接缝1 取消未验证返回1"
assert_exists "$(_exec_ssh_state_file ssh-port)" "接缝1 取消未验证保留待恢复状态"
_dl=$(sed -n 's/^deadline_epoch=//p' "$(_exec_ssh_state_file ssh-port)")
if [ "$_dl" -ge $((_before + 590)) ] && [ "$_dl" -le $((_before + 615)) ]; then
  ok "接缝1 保留状态deadline为真实+600"
else bad "接缝1 保留状态deadline为真实+600（实际 $_dl，起点 $_before）"; fi
# cancel_state：gone 视为已取消删状态；真存在停不掉保留
reset_case
printf 'unit=vpsdazi-ghost-test\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/ghost.state"
_exec_safety_cancel_state "$VPSDAZI_STATE_DIR/ghost.state"; rc=$?
assert_eq 0 "$rc" "接缝1 cancel_state gone视为已取消"
assert_absent "$VPSDAZI_STATE_DIR/ghost.state" "接缝1 cancel_state gone删状态"
printf 'unit=vpsdazi-live-test\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/live.state"
touch "$FAKE_STATE/timer-vpsdazi-live-test.timer" "$FAKE_STATE/fail-stop-timer"
_exec_safety_cancel_state "$VPSDAZI_STATE_DIR/live.state"; rc=$?
assert_eq 1 "$rc" "接缝1 cancel_state timer真存在停不掉返回1"
assert_exists "$VPSDAZI_STATE_DIR/live.state" "接缝1 cancel_state未验证保留状态"
# abort 不覆盖他人状态
reset_case
printf 'unit=other-unit\ndeadline_epoch=9999999999\nrestore_cmd=true\n' > "$VPSDAZI_STATE_DIR/shared.state"
touch "$FAKE_STATE/timer-my-unit.timer" "$FAKE_STATE/fail-stop-timer"
out=$(_exec_safety_arm_abort my-unit ssh-port "测试失败" "$VPSDAZI_STATE_DIR/shared.state" "true" "$(( $(date +%s) + 600 ))" state "module=ssh-port" 2>&1)
assert_contains "$(cat "$VPSDAZI_STATE_DIR/shared.state")" "unit=other-unit" "接缝1 abort不覆盖他人状态"
assert_contains "$out" "未覆盖" "接缝1 abort明说未覆盖他人状态"
# guard deadline 真实+300；guard cancel gone 同步
reset_case; echo 1 > "$FAKE_STATE/ufw-active"
printf 'IPV6=no\n' > "$WORK/ufw-def.bak"; cp "$WORK/ufw-def.bak" "$VPSDAZI_SYSROOT/etc/default/ufw"
touch "$FAKE_STATE/fail-timer-verify-once" "$FAKE_STATE/fail-stop-timer"
_before=$(date +%s)
_exec_ufw_ipv6_guard_arm "$VPSDAZI_SYSROOT/etc/default/ufw" "$WORK/ufw-def.bak" enabled >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "接缝1 guard取消未验证返回1"
_dl=$(sed -n 's/^deadline_epoch=//p' "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" 2>/dev/null)
if [ -n "$_dl" ] && [ "$_dl" -ge $((_before + 290)) ] && [ "$_dl" -le $((_before + 315)) ]; then
  ok "接缝1 guard保留状态deadline为真实+300"
else bad "接缝1 guard保留状态deadline为真实+300（实际 ${_dl:-无}，起点 $_before）"; fi
reset_case
printf 'unit=vpsdazi-guard-ghost\nmodule=ufw-ipv6\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 300 ))" > "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state"
_EXEC_UFW_IPV6_GUARD_UNIT=vpsdazi-guard-ghost
_exec_ufw_ipv6_guard_cancel; rc=$?
assert_eq 0 "$rc" "接缝1 guard cancel gone视为已取消"
assert_absent "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" "接缝1 guard cancel gone删状态"
# commands 同构（exec 不在场子 shell）
reset_case; touch "$FAKE_STATE/fail-systemd-run"
out=$(bash -c '. core/detect.sh; . core/state.sh; . core/ui.sh; . core/commands.sh; vpscmd_ufw_safety_arm; echo rc=$?' 2>&1)
assert_contains "$out" "rc=1" "接缝1 commands调度失败返回1"
assert_absent "$VPSDAZI_STATE_DIR/ufw-disable.state" "接缝1 commands调度失败不写待恢复"
reset_case
printf 'unit=other-unit\ndeadline_epoch=9999999999\nrestore_cmd=true\n' > "$VPSDAZI_STATE_DIR/ufw-disable.state"
touch "$FAKE_STATE/fail-timer-verify-once" "$FAKE_STATE/fail-stop-timer"
bash -c '. core/detect.sh; . core/state.sh; . core/ui.sh; . core/commands.sh; vpscmd_ufw_safety_arm' >/dev/null 2>&1
assert_contains "$(cat "$VPSDAZI_STATE_DIR/ufw-disable.state")" "unit=other-unit" "接缝1 commands abort不覆盖他人状态"
reset_case
printf 'unit=vpsdazi-ghost-test\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/ufw-disable.state"
out=$(bash -c '. core/detect.sh; . core/state.sh; . core/ui.sh; . core/commands.sh; VPSCMD_UFW_TIMER_UNIT=vpsdazi-ghost-test; vpscmd_ufw_safety_cancel; echo rc=$?' 2>&1)
assert_contains "$out" "rc=0" "接缝1 commands cancel gone视为已取消"
assert_absent "$VPSDAZI_STATE_DIR/ufw-disable.state" "接缝1 commands cancel gone删状态"

# ============ 2 socket reload 有 active service 就 reload 它 ============
reset_case
echo active > "$FAKE_STATE/ssh-socket-state"; echo enabled > "$FAKE_STATE/ssh-socket-enabled"
echo active > "$FAKE_STATE/ssh-service-state"
D_SSH_SOCKET=yes
_exec_ssh_entry_capture
assert_eq "ssh.socket" "${_EXEC_SSH_ENTRY_UNIT:-}" "接缝2 双active记录socket入口"
: > "$FAKE_LOG"
_exec_ssh_reload; rc=$?
assert_eq 0 "$rc" "接缝2 socket+service双active reload成功"
assert_contains "$(cat "$FAKE_LOG")" "systemctl reload ssh.service" "接缝2 reload实际active service不跳过"
touch "$FAKE_STATE/fail-reload"
_exec_ssh_reload; rc=$?
assert_eq 1 "$rc" "接缝2 active service reload失败不如实假成功"
# 合法例外：只有 socket active、service 未激活，新连接读新配置
reset_case
echo active > "$FAKE_STATE/ssh-socket-state"; echo enabled > "$FAKE_STATE/ssh-socket-enabled"
echo inactive > "$FAKE_STATE/ssh-service-state"; D_SSH_SOCKET=yes
_exec_ssh_entry_capture; : > "$FAKE_LOG"
_exec_ssh_reload; rc=$?
assert_eq 0 "$rc" "接缝2 合法仅socket active reload过"
assert_not_contains "$(cat "$FAKE_LOG")" "systemctl reload" "接缝2 合法仅socket不硬拉service reload"
# capture 优先实际 active：socket enabled 未监听、service active
reset_case
echo inactive > "$FAKE_STATE/ssh-socket-state"; echo enabled > "$FAKE_STATE/ssh-socket-enabled"
echo active > "$FAKE_STATE/ssh-service-state"; echo disabled > "$FAKE_STATE/ssh-service-enabled"
D_SSH_SOCKET=yes
_exec_ssh_entry_capture
assert_eq "ssh.service" "${_EXEC_SSH_ENTRY_UNIT:-}" "接缝2 capture优先实际active service"
assert_eq "disabled" "${_EXEC_SSH_ENTRY_ENABLED:-}" "接缝2 capture记录service原disabled"
# 合法例外：两者都不 active 按模式找 enabled socket
reset_case
echo inactive > "$FAKE_STATE/ssh-socket-state"; echo enabled > "$FAKE_STATE/ssh-socket-enabled"
echo inactive > "$FAKE_STATE/ssh-service-state"; echo disabled > "$FAKE_STATE/ssh-service-enabled"
D_SSH_SOCKET=yes
_exec_ssh_entry_capture
assert_eq "ssh.socket" "${_EXEC_SSH_ENTRY_UNIT:-}" "接缝2 合法都不active记录enabled socket"

# ============ 3 来源限定 ============
# v6 用 _exec_ufw_need_v6：IPV6=yes 无全局地址也要比 v6
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=no
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '22/tcp ALLOW IN Anywhere\n22/tcp (v6) ALLOW IN 2001:db8::/32\n' > "$FAKE_STATE/ufw-rules"
_exec_ssh_restriction_inherit_check 22 2222; rc=$?
assert_eq 1 "$rc" "接缝3 IPV6=yes无全局地址仍比v6已有来源限定停手"
assert_contains "${_EXEC_RESTRICTION_DETAIL:-}" "已有来源限定" "接缝3 限定文案改已有来源限定"
assert_not_contains "${_EXEC_RESTRICTION_DETAIL:-}" "只有来源限定" "接缝3 限定文案不再说只有"
# 合法例外：IPV6=no 且无全局地址不比 v6
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
_exec_ssh_restriction_inherit_check 22 2222; rc=$?
assert_eq 0 "$rc" "接缝3 合法IPV6=no无全局不比v6放行"
# ip6tables 地址族不支持按不存在
reset_case; touch "$FAKE_STATE/ip6-family-unsupported"
assert_eq absent "$(_exec_iptables_state ip6tables 22)" "接缝3 ip6地址族不支持判absent"
printf -- '-P INPUT ACCEPT\n' > "$FAKE_STATE/iptables-input"
_exec_ssh_restriction_inherit_check 22 2222; rc=$?
assert_eq 0 "$rc" "接缝3 ip6不存在不阻断来源限定检查"
_fw=ok; eval "$(_exec_iptables_verify_cmd ip6tables 2222 absent _fw)"
assert_eq ok "$_fw" "接缝3 ip6不存在absent核验过"
_fw=ok; eval "$(_exec_iptables_verify_cmd ip6tables 2222 allowed _fw)"
assert_eq fail "$_fw" "接缝3 ip6不存在allowed核验不过"
# 合法例外：ip6 其他失败仍 unknown 停手
reset_case; touch "$FAKE_STATE/ip6-fail"
assert_eq unknown "$(_exec_iptables_state ip6tables 22)" "接缝3 合法ip6其他失败仍unknown"
printf -- '-P INPUT ACCEPT\n' > "$FAKE_STATE/iptables-input"
_exec_ssh_restriction_inherit_check 22 2222; rc=$?
assert_eq 1 "$rc" "接缝3 ip6 unknown来源限定停手"
# iptables unknown 不被 nft 清零：两层分别裁决
reset_case; touch "$FAKE_STATE/ipt-fail"
printf -- '-P INPUT ACCEPT\n' > "$FAKE_STATE/ip6tables-input"
printf 'table inet filter {\n chain input {\n  type filter hook input priority 0; policy drop;\n  tcp dport 22 accept\n  tcp dport 2222 accept\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
cp "$FAKE_STATE/nft-ruleset" "$FAKE_STATE/nft-chain"
_exec_ssh_restriction_inherit_check 22 2222; rc=$?
assert_eq 1 "$rc" "接缝3 iptables unknown不被nft清零停手"
assert_contains "${_EXEC_RESTRICTION_DETAIL:-}" "iptables" "接缝3 明说iptables层无法确认"
# nft 受限 + iptables unknown：两层原因都在
printf 'table inet filter {\n chain input {\n  type filter hook input priority 0; policy drop;\n  ip saddr 203.0.113.0/24 tcp dport 22 accept\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
cp "$FAKE_STATE/nft-ruleset" "$FAKE_STATE/nft-chain"
_exec_ssh_restriction_inherit_check 22 2222; rc=$?
assert_eq 1 "$rc" "接缝3 nft受限加iptables unknown停手"
assert_contains "${_EXEC_RESTRICTION_DETAIL:-}" "iptables" "接缝3 两层裁决保留iptables原因"
assert_contains "${_EXEC_RESTRICTION_DETAIL:-}" "nft" "接缝3 两层裁决保留nft原因"
assert_contains "${_EXEC_RESTRICTION_DETAIL:-}" "已有来源限定" "接缝3 nft限定文案已有来源限定"

# ============ 4 ssh-key 免 gate 恢复 mutation 锁 ============
reset_case
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
_tool_run_inner() {
  if [ -n "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ]; then
    echo locked > "$FAKE_STATE/inner-lock"
  else
    echo unlocked > "$FAKE_STATE/inner-lock"
  fi
  return 0
}
out=$(tool_run ssh-key </dev/null 2>&1); rc=$?
assert_eq 0 "$rc" "接缝4 ssh-key安全网待恢复免gate放行"
assert_eq locked "$(cat "$FAKE_STATE/inner-lock" 2>/dev/null)" "接缝4 ssh-key持mutation锁运行"
if [ -z "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ]; then
  ok "接缝4 ssh-key跑完释放mutation锁"
else bad "接缝4 ssh-key跑完释放mutation锁"; state_mutation_unlock; fi
# 合法例外：其他写入工具仍被 gate 阻断
out=$(tool_run fail2ban </dev/null 2>&1); rc=$?
assert_eq 2 "$rc" "接缝4 合法其他写入工具仍被gate阻断"

# ============ 5 iperf3 guard listen 占用仍 disable 本次新启 ============
iperf_case() { # before_e before_a before_l now_e now_a now_l
  VPSDAZI_TEST_IPERF3_PKG=installed \
  VPSDAZI_TEST_IPERF3_ENABLED="$1" VPSDAZI_TEST_IPERF3_ACTIVE="$2" VPSDAZI_TEST_IPERF3_LISTEN="$3" \
  bash -c '. core/toolbox.sh; tool_iperf3_guard_begin
    VPSDAZI_TEST_IPERF3_ENABLED='"$4"'; VPSDAZI_TEST_IPERF3_ACTIVE='"$5"'; VPSDAZI_TEST_IPERF3_LISTEN='"$6"'
    tool_iperf3_guard_end; echo "rc=$? e=$VPSDAZI_TEST_IPERF3_ENABLED a=$VPSDAZI_TEST_IPERF3_ACTIVE l=$VPSDAZI_TEST_IPERF3_LISTEN"' 2>&1
}
out=$(iperf_case no no yes yes yes yes)
assert_contains "$out" "rc=0" "接缝5 listen占用本次新启关闭成功"
assert_contains "$out" "e=no a=no l=yes" "接缝5 listen占用仍disable本次新启服务"
assert_contains "$out" "已有的监听占用" "接缝5 明说5201仍为已有监听占用"
out=$(iperf_case no no yes no no yes)
assert_contains "$out" "rc=0" "接缝5 合法listen占用未新启放行"
assert_contains "$out" "没有新启" "接缝5 合法未新启明说没动占用者"
out=$(iperf_case no no no yes yes yes)
assert_contains "$out" "e=no a=no l=no" "接缝5 合法无占用新启照常关闭"
out=$(iperf_case yes yes yes no no no)
assert_contains "$out" "原有的服务，没有动它" "接缝5 合法原有服务不动"
out=$(iperf_case unknown unknown unknown yes yes yes)
assert_contains "$out" "rc=1" "接缝5 合法运行前unknown不自动停"

# ============ 6 落盘 not-found 豁免 / UFW unknown 先看服务 ============
reset_case; mkdir -p "$VPSDAZI_SYSROOT/etc/iptables"
printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 22 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/iptables/rules.v4"
echo not-found > "$FAKE_STATE/netfilter-persistent-enabled"
assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "接缝6 netfilter服务not-found落盘豁免"
echo enabled > "$FAKE_STATE/netfilter-persistent-enabled"
assert_eq unconfirmed "$(_exec_fw_persisted_new_port_state 2222)" "接缝6 合法netfilter enabled落盘拦新端口未确认"
reset_case
printf 'table inet filter { chain input { type filter hook input priority 0; policy drop; tcp dport 22 accept } }\n' > "$VPSDAZI_SYSROOT/etc/nftables.conf"
echo not-found > "$FAKE_STATE/nftables-enabled"
assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "接缝6 nftables服务not-found落盘豁免"
echo enabled > "$FAKE_STATE/nftables-enabled"
assert_eq unconfirmed "$(_exec_fw_persisted_new_port_state 2222)" "接缝6 合法nftables enabled落盘未确认"
# UFW ENABLED unknown 先看服务状态
reset_case; echo 0 > "$FAKE_STATE/ufw-active"
printf '# no ENABLED line\n' > "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
echo disabled > "$FAKE_STATE/ufw-enabled"
assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "接缝6 UFW ENABLED unknown服务disabled放行"
echo not-found > "$FAKE_STATE/ufw-enabled"
assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "接缝6 UFW ENABLED unknown服务not-found放行"
echo enabled > "$FAKE_STATE/ufw-enabled"
assert_eq unconfirmed "$(_exec_fw_persisted_new_port_state 2222)" "接缝6 合法UFW ENABLED unknown服务enabled未确认"
printf 'ENABLED=yes\n' > "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf"
echo not-found > "$FAKE_STATE/ufw-enabled"
assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "接缝6 UFW ENABLED=yes服务not-found豁免"

# ============ 7 gate 放行 svc start / fw allow 自救 ============
reset_case
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
echo inactive > "$FAKE_STATE/ssh-service-state"
vpscmd_pick_service() { VPSCMD_SERVICE=ssh.service; return 0; }
out=$(printf 'y\n' | vpscmd_svc_action start 2>&1)
assert_eq active "$(cat "$FAKE_STATE/ssh-service-state")" "接缝7 svc start自救放行已启动"
assert_contains "$out" "自救放行" "接缝7 svc start明说自救放行"
out=$(printf 'y\ny\n' | vpscmd_svc_action stop 2>&1)
assert_eq active "$(cat "$FAKE_STATE/ssh-service-state")" "接缝7 合法svc stop仍被gate阻断"
out=$(printf 'y\ny\n' | vpscmd_svc_action restart 2>&1)
assert_contains "$out" "安全网" "接缝7 合法svc restart仍被gate阻断"
# fw allow 自救 / delete 阻断
reset_case; echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW IN Anywhere\n22/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
printf 'unit=vpsdazi-ssh-restore-ssh-port-test\nmodule=ssh-port\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
out=$(printf '8080\ny\n' | vpscmd_fw_rule_change allow tcp 2>&1)
assert_contains "$(cat "$FAKE_STATE/ufw-rules")" "8080/tcp ALLOW IN Anywhere" "接缝7 fw allow自救放行已加规则"
assert_contains "$out" "自救放行" "接缝7 fw allow明说自救放行"
vpscmd_ssh_evidence() { VPSCMD_SSH_PORTS=22; VPSCMD_SSH_CONFIDENCE=confirmed; VPSCMD_SSH_EVIDENCE='生效配置 22；实际监听 22；'; }
out=$(printf '8080\ny\n' | vpscmd_fw_rule_change delete tcp 2>&1)
assert_contains "$(cat "$FAKE_STATE/ufw-rules")" "8080/tcp ALLOW IN Anywhere" "接缝7 合法fw delete仍被gate阻断未删"
assert_contains "$out" "安全网" "接缝7 fw delete阻断明说安全网"

# ============ 顺手：历史名单补 fail2ban/fstab ============
mk_hist() { # dir orig content
  mkdir -p "$1$(dirname "$2")"
  printf '%s\n' "$3" > "$1$2"
  printf '%s\t%s\t%s\t2026-01-01\n' "$2" "$1$2" "$(sha256sum "$1$2" | awk '{print $1}')" > "$1/manifest.tsv"
}
for _p in /etc/fail2ban/jail.d/vpsdazi-sshd.local /etc/fail2ban/jail.local /etc/fstab; do
  reset_case; mk_hist "$WORK/hist1" "$_p" "evil"
  out=$(ui_hist_preview_config "$WORK/hist1" 2>&1); rc=$?
  assert_eq 1 "$rc" "顺手 历史预览禁止普通覆盖 $_p"
done
reset_case; mk_hist "$WORK/hist1" /etc/timezone "Asia/Shanghai"
out=$(ui_hist_preview_config "$WORK/hist1" 2>&1); rc=$?
assert_eq 0 "$rc" "顺手 合法普通配置预览放行"

# ============ 复审 P1-1 IPV6 guard 重挂覆盖孤儿 ============
# arm 前已有 guard 状态：拒绝重挂，状态/timer 不被覆盖
reset_case; echo 1 > "$FAKE_STATE/ufw-active"
printf 'IPV6=no\n' > "$WORK/ufw-def.bak"; cp "$WORK/ufw-def.bak" "$VPSDAZI_SYSROOT/etc/default/ufw"
_exec_ufw_ipv6_guard_arm "$VPSDAZI_SYSROOT/etc/default/ufw" "$WORK/ufw-def.bak" enabled >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "复审P1-1 guard首次挂载成功"
_guard_unit1=$(sed -n 's/^unit=//p' "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state")
: > "$FAKE_LOG"
out=$(_exec_ufw_ipv6_guard_arm "$VPSDAZI_SYSROOT/etc/default/ufw" "$WORK/ufw-def.bak" enabled 2>&1); rc=$?
assert_eq 1 "$rc" "复审P1-1 已有guard拒绝重挂"
assert_eq "$_guard_unit1" "$(sed -n 's/^unit=//p' "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state")" "复审P1-1 重挂不覆盖原guard状态"
assert_not_contains "$(cat "$FAKE_LOG")" "systemd-run" "复审P1-1 重挂不调度新timer"
assert_contains "$out" "拒绝重挂" "复审P1-1 拒绝重挂明说"
# 孤儿状态（上次进程残留）：arm 同样拒绝
reset_case
printf 'unit=vpsdazi-orphan-guard\nmodule=ufw-ipv6\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 300 ))" > "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state"
out=$(_exec_ufw_ipv6_guard_arm "$VPSDAZI_SYSROOT/etc/default/ufw" "$WORK/ufw-def.bak" enabled 2>&1); rc=$?
assert_eq 1 "$rc" "复审P1-1 孤儿guard状态拒绝重挂"
assert_contains "$(cat "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state")" "unit=vpsdazi-orphan-guard" "复审P1-1 孤儿状态未被覆盖"
# enable_active 两段调用：首段切换成功但 guard 取消未验证，
# 次段 IPV6 已是 yes 也不报无需动作，先查 pending 停手
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
: > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
touch "$FAKE_STATE/fail-stop-timer"
_exec_ufw_ipv6_enable_active 22 >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "复审P1-1 首段guard取消未验证返回1"
assert_exists "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state" "复审P1-1 首段guard状态保留"
_guard_unit1=$(sed -n 's/^unit=//p' "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state")
: > "$FAKE_LOG"
_exec_ufw_ipv6_enable_active 22 >/dev/null 2>&1; rc=$?
assert_eq 2 "$rc" "复审P1-1 次段先查pending停手不报已开"
assert_contains "${_EXEC_UFW_IPV6_ENABLE_DETAIL:-}" "待恢复" "复审P1-1 次段明说guard待恢复"
assert_eq "$_guard_unit1" "$(sed -n 's/^unit=//p' "$VPSDAZI_STATE_DIR/ufw-ipv6-guard.state")" "复审P1-1 次段不覆盖guard状态"
assert_not_contains "$(cat "$FAKE_LOG")" "systemd-run" "复审P1-1 次段不重挂timer"
assert_not_contains "$(cat "$FAKE_LOG")" "ufw disable" "复审P1-1 次段不disable"
# 合法例外：无 pending 且 IPV6 已开仍直接过
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
_exec_ufw_ipv6_enable_active 22 >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "复审P1-1 合法无pending已开直接过"

# ============ 复审 P1-2 ip6 can't initialize 过宽 ============
reset_case; touch "$FAKE_STATE/ip6-permission-init"
assert_eq unknown "$(_exec_iptables_state ip6tables 22)" "复审P1-2 can't initialize加Permission denied判unknown"
_fw=ok; eval "$(_exec_iptables_verify_cmd ip6tables 2222 absent _fw)"
assert_eq fail "$_fw" "复审P1-2 verify片段Permission denied absent不过"
printf -- '-P INPUT ACCEPT\n' > "$FAKE_STATE/iptables-input"
_exec_ssh_restriction_inherit_check 22 2222; rc=$?
assert_eq 1 "$rc" "复审P1-2 Permission denied来源限定停手"
reset_case; touch "$FAKE_STATE/ip6-table-missing"
assert_eq absent "$(_exec_iptables_state ip6tables 22)" "复审P1-2 Table does not exist判absent"
_fw=ok; eval "$(_exec_iptables_verify_cmd ip6tables 2222 absent _fw)"
assert_eq ok "$_fw" "复审P1-2 verify片段Table does not exist absent过"
_fw=ok; eval "$(_exec_iptables_verify_cmd ip6tables 2222 allowed _fw)"
assert_eq fail "$_fw" "复审P1-2 verify片段表不存在allowed不过"
reset_case; touch "$FAKE_STATE/ip6-protocol-unsupported"
assert_eq absent "$(_exec_iptables_state ip6tables 22)" "复审P1-2 Protocol not supported判absent"

# ============ 复审 P1-3 快照删旧单族exact保留双族 ============
snap_case() { # v4_tuple v6_tuple
  reset_case; echo 1 > "$FAKE_STATE/ufw-active"
  mkdir -p "$WORK/snap-fam/files/etc/ufw"
  printf '%s\n' "$1" > "$WORK/snap-fam/files/etc/ufw/user.rules"
  printf '%s\n' "$2" > "$WORK/snap-fam/files/etc/ufw/user6.rules"
  printf '8443/tcp ALLOW IN Anywhere\n8443/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
}
snap_case '### tuple ### allow tcp 8443 0.0.0.0/0 any 0.0.0.0/0 in' '### tuple ### allow tcp 443 ::/0 any ::/0 in'
out=$(_exec_snapshot_delete_old_port 8443 "$WORK/snap-fam" 2>&1); rc=$?
assert_eq 0 "$rc" "复审P1-3 单族IPv4保留另一族删返回0"
assert_contains "$(cat "$FAKE_STATE/ufw-rules")" "8443/tcp ALLOW IN Anywhere" "复审P1-3 IPv4业务exact保留"
assert_not_contains "$(cat "$FAKE_STATE/ufw-rules")" "(v6)" "复审P1-3 IPv6旧放行已删"
assert_contains "$out" "另一族" "复审P1-3 按族裁决明说"
snap_case '### tuple ### allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 in' '### tuple ### allow tcp 8443 ::/0 any ::/0 in'
out=$(_exec_snapshot_delete_old_port 8443 "$WORK/snap-fam" 2>&1); rc=$?
assert_eq 0 "$rc" "复审P1-3 单族IPv6保留另一族删返回0"
assert_contains "$(cat "$FAKE_STATE/ufw-rules")" "8443/tcp (v6) ALLOW IN Anywhere (v6)" "复审P1-3 IPv6业务exact保留"
assert_not_contains "$(cat "$FAKE_STATE/ufw-rules")" "8443/tcp ALLOW" "复审P1-3 IPv4旧放行已删"
snap_case '### tuple ### allow tcp 8443 0.0.0.0/0 any 0.0.0.0/0 in' '### tuple ### allow tcp 8443 ::/0 any ::/0 in'
out=$(_exec_snapshot_delete_old_port 8443 "$WORK/snap-fam" 2>&1); rc=$?
assert_eq 0 "$rc" "复审P1-3 合法双族业务保留返回0"
assert_contains "$(cat "$FAKE_STATE/ufw-rules")" "(v6)" "复审P1-3 合法双族都保留"
# 单族保留但另一族删不掉（inactive 单栈无法规格删）：partial 明说
snap_case '### tuple ### allow tcp 8443 0.0.0.0/0 any 0.0.0.0/0 in' '### tuple ### allow tcp 443 ::/0 any ::/0 in'
echo 0 > "$FAKE_STATE/ufw-active"
out=$(_exec_snapshot_delete_old_port 8443 "$WORK/snap-fam" 2>&1); rc=$?
assert_eq 1 "$rc" "复审P1-3 另一族删不掉partial返回1"
assert_contains "$out" "部分完成" "复审P1-3 另一族删不掉partial明说"
assert_contains "$out" "IPv6" "复审P1-3 明说没删净的是IPv6族"

# ============ 复审 P1-4 ENABLED unknown 漏 v6 ============
reset_case; echo 0 > "$FAKE_STATE/ufw-active"; echo enabled > "$FAKE_STATE/ufw-enabled"
printf '# no ENABLED line\n' > "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '### tuple ### allow tcp 2222 0.0.0.0/0 any 0.0.0.0/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
printf '### tuple ### allow tcp 22 ::/0 any ::/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
_exec_fw_persisted_new_port_state 2222 > "$WORK/persist-out"
assert_eq unconfirmed "$(cat "$WORK/persist-out")" "复审P1-4 ENABLED unknown查v6未确认"
assert_contains "${_EXEC_PERSISTED_DETAIL:-}" "IPv6" "复审P1-4 明说IPv6已保存规则"
printf '### tuple ### allow tcp 2222 ::/0 any ::/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "复审P1-4 合法ENABLED unknown双族齐全放行"
printf '### tuple ### allow tcp 22 ::/0 any ::/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
assert_eq confirmed "$(_exec_fw_persisted_new_port_state 2222)" "复审P1-4 合法IPV6未开不查v6"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf 'ENABLED=yes\n' > "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf"
assert_eq unconfirmed "$(_exec_fw_persisted_new_port_state 2222)" "复审P1-4 ENABLED yes同口径查v6"

# ============ 复审 P2 arm文案中性/abort清入口/Swap当前设备 ============
reset_case
_EXEC_SSH_ENTRY_UNIT=ssh.service; _EXEC_SSH_ENTRY_ENABLED=disabled; _EXEC_SSH_ENTRY_ACTIVE=yes
_exec_safety_arm_abort vpsdazi-ghost-test ssh-port "测试失败" "$VPSDAZI_STATE_DIR/ghost2.state" "true" "$(( $(date +%s) + 600 ))" schedule "module=ssh-port" > "$WORK/abort-out" 2>&1; out=$(cat "$WORK/abort-out")
assert_not_contains "$out" "修改尚未开始" "复审P2 arm文案不宣称修改未开始"
assert_contains "$out" "本次操作未继续" "复审P2 arm文案中性明说未继续"
assert_eq "" "${_EXEC_SSH_ENTRY_UNIT:-}" "复审P2 abort清入口unit记录"
assert_eq "" "${_EXEC_SSH_ENTRY_ENABLED:-}" "复审P2 abort清入口enabled记录"
assert_eq "" "${_EXEC_SSH_ENTRY_ACTIVE:-}" "复审P2 abort清入口active记录"
# 取消未验证分支同样中性+清入口
reset_case
printf 'unit=other-unit\ndeadline_epoch=9999999999\nrestore_cmd=true\n' > "$VPSDAZI_STATE_DIR/shared2.state"
touch "$FAKE_STATE/timer-my-unit2.timer" "$FAKE_STATE/fail-stop-timer"
_EXEC_SSH_ENTRY_UNIT=ssh.socket; _EXEC_SSH_ENTRY_ENABLED=enabled; _EXEC_SSH_ENTRY_ACTIVE=yes
_exec_safety_arm_abort my-unit2 ssh-port "测试失败" "$VPSDAZI_STATE_DIR/shared2.state" "true" "$(( $(date +%s) + 600 ))" state "module=ssh-port" > "$WORK/abort-out" 2>&1; out=$(cat "$WORK/abort-out")
assert_not_contains "$out" "修改尚未开始" "复审P2 abort未验证分支文案中性"
assert_eq "" "${_EXEC_SSH_ENTRY_UNIT:-}" "复审P2 abort未验证分支清入口记录"
# Swap already_ok 核对当前设备
swap_case() {
  reset_case
  D_MEM_MB=1024; D_MEM_EFFECTIVE_MB=1024; D_SWAP_MB=1024; D_ZRAM=no
  D_FSTAB_SWAP=yes; D_TCPFIT_MANAGED=no; D_VIRT=kvm; D_ROOT_FS=ext4; D_DISK_FREE_GB=20
  mkdir -p "$VPSDAZI_SYSROOT/proc" "$VPSDAZI_SYSROOT/etc"
  printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$VPSDAZI_SYSROOT/proc/swaps"
}
swap_case
printf '/swapfile file 1048576 0 -2\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf '/dev/vda2 none swap sw 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "复审P2 Swap当前设备与fstab行对不上partial"
assert_eq partial "${_EXEC_STEP_STATE:-}" "复审P2 Swap对不上不标already_ok"
assert_contains "${_EXEC_STEP_DETAIL:-}" "当前" "复审P2 Swap对不上明说当前设备"
if _exec_swap_target_ok; then bad "复审P2 Swap目标判定对不上不通过"; else ok "复审P2 Swap目标判定对不上不通过"; fi
swap_case
printf '/swapfile file 1048576 0 -2\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf '/swapfile none swap sw 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "复审P2 合法Swap当前设备对应行already_ok"
assert_eq already_ok "${_EXEC_STEP_STATE:-}" "复审P2 合法Swap标already_ok"
swap_case
printf '/dev/vda2 partition 1048576 0 -2\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf 'UUID=abc-123 none swap sw 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
mkdir -p "$VPSDAZI_SYSROOT/dev/disk/by-uuid"
ln -s ../../vda2 "$VPSDAZI_SYSROOT/dev/disk/by-uuid/abc-123"
step_swap >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "复审P2 合法Swap UUID解析到当前设备already_ok"
swap_case
printf '/dev/vda2 partition 1048576 0 -2\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf 'UUID=abc-123 none swap sw 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "复审P2 Swap UUID解析不到当前设备partial"
assert_contains "${_EXEC_STEP_DETAIL:-}" "无法确认" "复审P2 Swap UUID解析不到明说无法确认"
swap_case; D_ZRAM=yes
printf '/swapfile file 1048576 0 -2\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf '/dev/vda2 none swap sw 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "复审P2 ZRAM检测值与当前设备对不上不already_ok"
swap_case; D_ZRAM=yes; D_SWAP_MB=0
printf '/dev/zram0 partition 1048576 0 100\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "复审P2 合法当前ZRAM设备already_ok"
swap_case; D_SWAP_MB=1024
printf '/swapfile file 786432 0 -2\n/dev/vda2 partition 262144 0 -3\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf '/dev/vda2 none swap sw 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap >/dev/null 2>&1; rc=$?
assert_eq 1 "$rc" "复审P2 Swap自动启用合计不够partial"
assert_contains "${_EXEC_STEP_DETAIL:-}" "256" "复审P2 Swap明说自动启用合计256MB"

echo ""
echo "test-v703-seams：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
