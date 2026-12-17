#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2034,SC2317,SC2329
# 7.0.3 第二组回归：P1-09 快照误删业务规则、P1-02 快照回滚漏 UFW 自启、
# P1-08 快照回滚宣称不实、P1-10 历史恢复 3x-ui 绕锁、
# P1-04 3x-ui 部分恢复仍启动、P1-05 3x-ui 恢复丢属主。
# 假命令隔离，不改真实系统。
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3（期望 [$1] 实际 [$2]）"; fi; }
assert_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3（没找到 [$2]）" ;; esac; }
assert_not_contains() { case "$1" in *"$2"*) bad "$3（不应出现 [$2]）" ;; *) ok "$3" ;; esac; }
assert_file_contains() { if [ -f "$1" ] && grep -qF -- "$2" "$1"; then ok "$3"; else bad "$3（$1 没找到 [$2]）"; fi; }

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
      ufw|ufw.service) v=$(cat "$S/ufw-enabled" 2>/dev/null || echo enabled) ;;
      ssh|sshd|ssh.service|sshd.service) v=$(cat "$S/ssh-service-enabled" 2>/dev/null || echo enabled) ;;
      ssh.socket|sshd.socket) v=disabled ;;
      vpsdazi-safety-check.service) [ -f "$S/boot-check-enabled" ] && v=enabled || v=disabled ;;
      *) v=enabled ;;
    esac
    echo "$v"; [ "$v" = enabled ] && exit 0; exit 1 ;;
  is-active)
    case "$2" in
      *.timer) [ -f "$S/timer-$2" ] && { echo active; exit 0; }; echo inactive; exit 3 ;;
      ssh|sshd|ssh.service|sshd.service) v=$(cat "$S/ssh-service-state" 2>/dev/null || echo active) ;;
      ssh.socket|sshd.socket) v=inactive ;;
      *) v=active ;;
    esac
    echo "$v"; [ "$v" = active ] && exit 0; exit 3 ;;
  cat) echo "[Service]"; exit 0 ;;
  show) echo "[::]:2222 (Stream)"; exit 0 ;;
  stop)
    case "$2" in
      *.timer) rm -f "$S/timer-$2" ;;
      ssh|sshd|ssh.service|sshd.service) echo inactive > "$S/ssh-service-state" ;;
    esac
    exit 0 ;;
  start|restart)
    case "$2" in
      ssh|sshd|ssh.service|sshd.service) echo active > "$S/ssh-service-state" ;;
    esac
    exit 0 ;;
  reload) exit 0 ;;
  enable|disable)
    [ "$1" = enable ] && v=enabled || v=disabled
    case "$2" in
      ufw|ufw.service)
        cur=$(cat "$S/ufw-enabled" 2>/dev/null || echo enabled)
        [ "$cur" = masked ] && exit 1
        [ -f "$S/fail-systemctl-$1-ufw" ] && exit 1
        echo "$v" > "$S/ufw-enabled" ;;
      ssh|sshd|ssh.service|sshd.service) echo "$v" > "$S/ssh-service-enabled" ;;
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
for a in "$@"; do
  case "$a" in
    --unit=*) touch "$FAKE_STATE/timer-${a#--unit=}.timer" ;;
  esac
done
# 最后一个参数是 restore_cmd，存下来供测试真执行
for a in "$@"; do last="$a"; done
printf '%s' "$last" > "$FAKE_STATE/restore-cmd"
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
    if [ "${2:-}" = numbered ]; then
      awk '{ printf "[%2d] %s\n", NR, $0 }' "$S/ufw-rules" 2>/dev/null
    elif [ "${2:-}" != verbose ]; then
      cat "$S/ufw-rules" 2>/dev/null
    fi
    ;;
  allow)
    grep -Eq "^$2 (ALLOW|LIMIT)( IN)? Anywhere$" "$S/ufw-rules" 2>/dev/null || \
      echo "$2 ALLOW IN Anywhere" >> "$S/ufw-rules"
    grep -Eq "^$2 \\(v6\\) (ALLOW|LIMIT)( IN)? Anywhere \\(v6\\)$" "$S/ufw-rules" 2>/dev/null || \
      echo "$2 (v6) ALLOW IN Anywhere (v6)" >> "$S/ufw-rules"
    ;;
  disable) echo 0 > "$S/ufw-active" ;;
  --force)
    if [ "$2" = enable ]; then echo 1 > "$S/ufw-active"
    elif [ "$2" = delete ]; then
      awk -v n="$3" 'NR != n' "$S/ufw-rules" > "$S/ufw-rules.tmp" 2>/dev/null || true
      mv "$S/ufw-rules.tmp" "$S/ufw-rules"
    fi
    ;;
  show) [ "$2" = added ] && exit 0; exit 1 ;;
esac
exit 0
EOF

make_fake sshd <<'EOF'
#!/bin/sh
case "$1" in
  -t) exit 0 ;;
  -T) echo "port 2222"; echo "passwordauthentication yes"; exit 0 ;;
esac
exit 0
EOF

make_fake ss <<'EOF'
#!/bin/sh
echo "State Recv-Q Send-Q Local Address:Port Peer Address:Port"
printf 'LISTEN 0 128 0.0.0.0:2222 0.0.0.0:*\nLISTEN 0 128 [::]:2222 [::]:*\n'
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
    "$VPSDAZI_SYSROOT/etc/ufw" "$VPSDAZI_STATE_DIR" "$FAKE_STATE"
  printf 'Port 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
  printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
  echo 1 > "$FAKE_STATE/ufw-active"
  echo active > "$FAKE_STATE/ssh-service-state"
  echo enabled > "$FAKE_STATE/ssh-service-enabled"
  echo enabled > "$FAKE_STATE/ufw-enabled"
  : > "$FAKE_STATE/ufw-rules"; : > "$FAKE_LOG"
  D_SSH_PORTS=2222; D_SSH_PORTS_CONFIDENCE=confirmed; D_SSH_SOCKET=no
  D_FW=ufw-active; D_LISTENERS_TCP=2222; D_SSH_PASSWORD=yes; D_SSH_MATCH=no
  D_IPV6_GLOBAL=no
  _EXEC_SNAP_SAFETY_ARMED=""
}

# ============ P1-09 快照误删业务规则 ============
reset_case
mkdir -p "$WORK/snap-biz/files/etc/ufw"
printf '### tuple ### allow tcp 8443 0.0.0.0/0 any 0.0.0.0/0 in\n' \
  > "$WORK/snap-biz/files/etc/ufw/user.rules"
printf '8443/tcp ALLOW IN Anywhere\n8443/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
out=$(_exec_snapshot_delete_old_port 8443 "$WORK/snap-biz" 2>&1); rc=$?
assert_eq 0 "$rc" "P1-09 目标快照含exact业务规则保留不算partial"
assert_file_contains "$FAKE_STATE/ufw-rules" "8443/tcp ALLOW IN Anywhere" "P1-09 业务exact规则未被删"
assert_contains "$out" "保留" "P1-09 保留明说"
# 合法例外：快照无该 exact（只有别的端口）照常删旧 SSH 放行
printf '### tuple ### allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 in\n' \
  > "$WORK/snap-biz/files/etc/ufw/user.rules"
out=$(_exec_snapshot_delete_old_port 8443 "$WORK/snap-biz" 2>&1); rc=$?
assert_eq 0 "$rc" "P1-09 快照无exact照常删返回0"
if grep -q '^8443/tcp' "$FAKE_STATE/ufw-rules"; then bad "P1-09 快照无exact旧放行已删"; else ok "P1-09 快照无exact旧放行已删"; fi
# 合法例外：快照只有来源限定 exact，不冒充全来源业务规则，exact 照删
printf '### tuple ### allow tcp 8443 0.0.0.0/0 any 203.0.113.5 in\n' \
  > "$WORK/snap-biz/files/etc/ufw/user.rules"
printf '8443/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_exec_snapshot_delete_old_port 8443 "$WORK/snap-biz" >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "P1-09 来源限定不冒充exact保留"
if grep -q '^8443/tcp' "$FAKE_STATE/ufw-rules"; then bad "P1-09 来源限定exact已删"; else ok "P1-09 来源限定exact已删"; fi
# user6.rules 含 exact 同样保留（同根因双族）
printf '### tuple ### allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 in\n' \
  > "$WORK/snap-biz/files/etc/ufw/user.rules"
printf '### tuple ### allow tcp 8443 ::/0 any ::/0 in\n' \
  > "$WORK/snap-biz/files/etc/ufw/user6.rules"
printf '8443/tcp ALLOW IN Anywhere\n8443/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
_exec_snapshot_delete_old_port 8443 "$WORK/snap-biz" >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "P1-09 user6 exact保留返回0"
assert_file_contains "$FAKE_STATE/ufw-rules" "8443/tcp (v6) ALLOW IN Anywhere (v6)" "P1-09 user6 exact业务规则未被删"
if grep -q '^8443/tcp ALLOW' "$FAKE_STATE/ufw-rules"; then bad "P1-09 单族保留另一族IPv4照常删"; else ok "P1-09 单族保留另一族IPv4照常删"; fi

# ============ P1-02/P1-08 安全网回滚自启+宣称 ============
make_pre() { # dir ufw_enabled boot
  mkdir -p "$1/files/etc/ssh" "$1/files/etc/ufw"
  printf 'ufw_enabled=%s\nufw_boot_enabled=%s\nssh_ports=2222\n' "$2" "$3" > "$1/meta.txt"
  printf 'Port 2222\n' > "$1/files/etc/ssh/sshd_config"
  printf 'pre-rules\n' > "$1/files/etc/ufw/user.rules"
  {
    printf '/etc/ssh/sshd_config\tfile\t%s\t644\t-\t-\n' "$(printf 'Port 2222\n' | sha256sum | awk '{print $1}')"
    printf '/etc/ufw/user.rules\tfile\t%s\t644\t-\t-\n' "$(printf 'pre-rules\n' | sha256sum | awk '{print $1}')"
  } > "$1/manifest.tsv"
}
reset_case
make_pre "$WORK/pre-boot" yes disabled
printf '2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
out=$(_exec_snapshot_safety_arm "$WORK/pre-boot" 2222 2>&1); rc=$?
assert_eq 0 "$rc" "P1-02 安全网挂载成功"
assert_not_contains "$out" "自动回滚到恢复前现状" "P1-08 挂载文案不宣称全量回滚"
assert_contains "$out" "部分回滚" "P1-08 挂载文案明说部分回滚"
cmd=$(cat "$FAKE_STATE/restore-cmd")
assert_contains "$cmd" "systemctl disable ufw" "P1-02 restore_cmd恢复pre自启disabled"
assert_contains "$cmd" "is-enabled ufw" "P1-02 restore_cmd核验自启"
assert_contains "$cmd" "部分回滚" "P1-08 restore_cmd历史带部分回滚标记"
assert_contains "$cmd" "$WORK/pre-boot" "P1-08 restore_cmd历史带pre_dir"
# 真执行 restore_cmd：当前自启 enabled、UFW inactive -> 回滚后 active+disabled
echo enabled > "$FAKE_STATE/ufw-enabled"; echo 0 > "$FAKE_STATE/ufw-active"
printf 'target\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
sh -c "$cmd" >/dev/null 2>&1
assert_eq disabled "$(cat "$FAKE_STATE/ufw-enabled")" "P1-02 回滚执行后自启恢复disabled"
assert_eq 1 "$(cat "$FAKE_STATE/ufw-active")" "P1-02 回滚执行后UFW恢复active"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ufw/user.rules" "pre-rules" "P1-02 回滚执行恢复入口规则文件"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "部分回滚" "P1-08 回滚历史明说部分回滚"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "$WORK/pre-boot" "P1-08 回滚历史带pre_dir路径"
# 合法例外：pre 自启 enabled、UFW 未启用 -> 回滚后 inactive+enabled
reset_case
make_pre "$WORK/pre-boot2" no enabled
printf '2222/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_exec_snapshot_safety_arm "$WORK/pre-boot2" 2222 >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "P1-02 pre未启用安全网挂载成功"
cmd=$(cat "$FAKE_STATE/restore-cmd")
echo disabled > "$FAKE_STATE/ufw-enabled"; echo 1 > "$FAKE_STATE/ufw-active"
sh -c "$cmd" >/dev/null 2>&1
assert_eq enabled "$(cat "$FAKE_STATE/ufw-enabled")" "P1-02 回滚执行后自启恢复enabled"
assert_eq 0 "$(cat "$FAKE_STATE/ufw-active")" "P1-02 回滚执行后UFW维持inactive"
# masked：不自动 unmask，核验 masked 本身
reset_case
make_pre "$WORK/pre-boot3" yes masked
printf '2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
_exec_snapshot_safety_arm "$WORK/pre-boot3" 2222 >/dev/null 2>&1
cmd=$(cat "$FAKE_STATE/restore-cmd")
echo masked > "$FAKE_STATE/ufw-enabled"; echo 0 > "$FAKE_STATE/ufw-active"
sh -c "$cmd" >/dev/null 2>&1
assert_eq masked "$(cat "$FAKE_STATE/ufw-enabled")" "P1-02 masked不自动unmask"
assert_not_contains "$(cat "$FAKE_LOG")" "systemctl enable ufw" "P1-02 masked不尝试enable"
# 自启恢复失败（disable 被拒）-> 核验 unverified，状态文件保留不清
reset_case
make_pre "$WORK/pre-boot4" yes disabled
printf '2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
_exec_snapshot_safety_arm "$WORK/pre-boot4" 2222 >/dev/null 2>&1
cmd=$(cat "$FAKE_STATE/restore-cmd")
echo enabled > "$FAKE_STATE/ufw-enabled"; touch "$FAKE_STATE/fail-systemctl-disable-ufw"
sh -c "$cmd" >/dev/null 2>&1
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "unverified" "P1-02 自启恢复失败核验unverified"

# ============ P1-10 历史恢复 3x-ui 绕锁 ============
reset_case
mkdir -p "$WORK/xui-backup/etc-x-ui"
printf 'db\n' > "$WORK/xui-backup/etc-x-ui/x-ui.db"
# 锁被占：另一进程持锁时恢复必须拒绝且不进入验证
state_mutation_lock; rc=$?
assert_eq 0 "$rc" "P1-10 测试先持事务锁"
out=$(
  _MUTATION_LOCK_FD=""; _MUTATION_LOCK_DIR=""
  tool_xui_verify_backup() { echo "VERIFY-RAN"; return 0; }
  tool_xui_restore_dir "$WORK/xui-backup" 2>&1; echo "rc=$?"
)
state_mutation_unlock
assert_contains "$out" "拒绝并发修改" "P1-10 锁被占拒绝恢复"
assert_not_contains "$out" "VERIFY-RAN" "P1-10 锁被占不进入恢复验证"
# 无锁：取锁->执行->释放（计数桩）
out=$(
  _MUTATION_LOCK_FD=""; _MUTATION_LOCK_DIR=""
  state_mutation_lock() { echo "LOCK"; _MUTATION_LOCK_FD=99; return 0; }
  state_mutation_unlock() { echo "UNLOCK"; _MUTATION_LOCK_FD=""; return 0; }
  tool_xui_verify_backup() { echo "VERIFY-RAN"; return 1; }
  tool_history() { :; }
  tool_xui_restore_dir "$WORK/xui-backup" 2>&1; echo "rc=$?"
)
assert_contains "$out" "LOCK" "P1-10 无锁入口先取锁"
assert_contains "$out" "UNLOCK" "P1-10 恢复结束释放锁"
# 重入沿用：已持锁不重复取/放
out=$(
  _MUTATION_LOCK_FD=99; _MUTATION_LOCK_DIR=""
  state_mutation_lock() { echo "LOCK-AGAIN"; return 0; }
  state_mutation_unlock() { echo "UNLOCK-OUTER"; return 0; }
  tool_xui_verify_backup() { echo "VERIFY-RAN"; return 1; }
  tool_history() { :; }
  tool_xui_restore_dir "$WORK/xui-backup" 2>&1; echo "rc=$?"
)
assert_not_contains "$out" "LOCK-AGAIN" "P1-10 已持锁重入不重复取锁"
assert_not_contains "$out" "UNLOCK-OUTER" "P1-10 已持锁重入不释放外层锁"
assert_contains "$out" "VERIFY-RAN" "P1-10 已持锁重入正常执行"

# ============ P1-04 部分恢复仍启动 / P1-05 属主 ============
# 部分恢复：install_db 失败、原在运行 -> 不得 start x-ui
run_xui_restore_case() { # $1=install_db_rc
  local _db_rc="$1"
  (
    unset VPSDAZI_TEST_MODE
    _MUTATION_LOCK_FD=99; _MUTATION_LOCK_DIR=""
    export VPSDAZI_SYSROOT="$WORK/xui-sysroot"
    mkdir -p "$VPSDAZI_SYSROOT/etc/x-ui" "$VPSDAZI_SYSROOT/usr/local/x-ui/bin" \
      "$WORK/xui-pre/etc-x-ui" "$WORK/xui-src/etc-x-ui"
    printf 'cur-db\n' > "$VPSDAZI_SYSROOT/etc/x-ui/x-ui.db"
    printf 'pre-db\n' > "$WORK/xui-pre/etc-x-ui/x-ui.db"
    printf 'src-db\n' > "$WORK/xui-src/etc-x-ui/x-ui.db"
    echo 0 > "$WORK/xui-stop-count"; : > "$WORK/xui-sysctl.log"
    id() { echo 0; }
    # 上面 unset 测试模式是为了走「完整恢复后 start」分支，但
    # tool_sysroot_path 只在测试模式认 VPSDAZI_SYSROOT；不桩它，
    # 目标路径会落到真实 /etc/x-ui、/usr/local/x-ui：root 环境
    # 误过且污染宿主机，非 root（CI）建目录被拒、误判恢复失败。
    # 桩成 sysroot 前缀保持隔离；ensure_sqlite3 同理不真补装。
    tool_sysroot_path() { printf '%s%s\n' "$WORK/xui-sysroot" "$1"; }
    tool_xui_ensure_sqlite3() { return 0; }
    tool_xui_verify_backup() { return 0; }
    tool_require_fn() { return 0; }
    confirm_danger() { return 0; }
    tool_history() { :; }
    tool_xui_service_state() { echo inactive; }
    tool_xui_backup_internal() { TOOL_XUI_LAST_BACKUP="$WORK/xui-pre"; return 0; }
    tool_xui_confirmed_stopped() {
      local n; n=$(cat "$WORK/xui-stop-count"); n=$((n + 1)); echo "$n" > "$WORK/xui-stop-count"
      [ "$n" -ge 2 ] && { echo inactive; return 0; }
      return 1
    }
    tool_systemctl() { echo "tool_systemctl $*" >> "$WORK/xui-sysctl.log"; return 0; }
    systemctl() {
      echo "systemctl $*" >> "$WORK/xui-sysctl.log"
      case "$1" in
        is-active) echo active ;;
        show) echo 123 ;;
      esac
      return 0
    }
    ss() { echo "LISTEN 0 128 0.0.0.0:2053 0.0.0.0:* users:((\"x-ui\",pid=123,fd=3))"; }
    tool_xui_install_db() { return "$_db_rc"; }
    tool_xui_install_file() { return 0; }
    tool_xui_restore_dir "$WORK/xui-src" 2>&1; echo "rc=$?"
  )
}
out=$(run_xui_restore_case 1)
assert_not_contains "$(cat "$WORK/xui-sysctl.log")" "systemctl start x-ui" "P1-04 部分恢复不启动x-ui"
assert_contains "$out" "rc=1" "P1-04 部分恢复返回失败"
# 合法例外：完整恢复+原在运行 -> 正常 start 并验收通过
out=$(run_xui_restore_case 0)
assert_contains "$(cat "$WORK/xui-sysctl.log")" "systemctl start x-ui" "P1-04 完整恢复正常启动x-ui"
assert_contains "$out" "rc=0" "P1-04 完整恢复返回成功"

# 属主保留（root 环境真 chown 验证；非 root 跳过真值、只跑故障注入）
mkdir -p "$WORK/owner-dst"
printf 'new\n' > "$WORK/owner-src"; printf 'old\n' > "$WORK/owner-dst/db"
if [ "$(id -u)" = 0 ]; then
  chown 1000:1000 "$WORK/owner-dst/db" "$WORK/owner-dst"
  tool_xui_install_file "$WORK/owner-src" "$WORK/owner-dst/db" 600; rc=$?
  assert_eq 0 "$rc" "P1-05 覆盖安装成功"
  assert_eq "1000:1000" "$(stat -c '%u:%g' "$WORK/owner-dst/db")" "P1-05 覆盖保留原属主"
  assert_eq "new" "$(cat "$WORK/owner-dst/db")" "P1-05 覆盖内容已更新"
  # 新建文件（wal/cert 形态）：跟随目标目录属主，不变 root
  tool_xui_install_file "$WORK/owner-src" "$WORK/owner-dst/db-wal" 600; rc=$?
  assert_eq 0 "$rc" "P1-05 新建安装成功"
  assert_eq "1000:1000" "$(stat -c '%u:%g' "$WORK/owner-dst/db-wal")" "P1-05 新建跟随目录属主"
  # 合法例外：root 属主保持 root
  mkdir -p "$WORK/owner-root"; printf 'old\n' > "$WORK/owner-root/db"
  tool_xui_install_file "$WORK/owner-src" "$WORK/owner-root/db" 600; rc=$?
  assert_eq "0:0" "$(stat -c '%u:%g' "$WORK/owner-root/db")" "P1-05 root属主保持root"
else
  echo "skip - P1-05 真属主验证需 root（当前非 root，故障注入仍跑）"
fi
# 故障注入：chown 失败不覆盖、不宣称成功
printf 'old\n' > "$WORK/owner-dst/db2"
out=$(
  chown() { return 1; }
  tool_xui_install_file "$WORK/owner-src" "$WORK/owner-dst/db2" 600 2>&1; echo "rc=$?"
)
assert_contains "$out" "rc=1" "P1-05 chown失败返回失败"
assert_eq "old" "$(cat "$WORK/owner-dst/db2")" "P1-05 chown失败未覆盖原文件"

# 真机新抓：x-ui active 后数秒才绑面板端口，验收须有界轮询监听，
# 只查一次会在慢机误判失败并回滚（Ubuntu 412MB 真机复现）。
if grep -q '_xwait.*-lt 30' core/toolbox.sh && grep -q '有界轮询' core/toolbox.sh; then ok "x-ui恢复验收轮询监听30秒"; else bad "x-ui恢复验收轮询监听30秒"; fi

echo ""
echo "test-v703-group2 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
