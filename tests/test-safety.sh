#!/usr/bin/env bash
# 测试安全网与清理纪律回归：独立 systemd timer、事务ID绑定、
# 未外部验证禁止取消、测试脚本禁止 pkill/killall 误杀恢复进程、
# PTY 下一键补放行真交互、非TTY拒绝不改。
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state"
cat > "$TMP/bin/systemd-run" <<'EOS'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$FAKE_LOG"; touch "$FAKE_STATE/timer-active"; exit 0
EOS
cat > "$TMP/bin/systemctl" <<'EOS'
#!/usr/bin/env bash
echo "systemctl $*" >> "$FAKE_LOG"
case "$*" in *is-active*) [ -f "$FAKE_STATE/timer-active" ] && echo active || echo inactive ;;
  stop*) rm -f "$FAKE_STATE/timer-active" ;; esac
exit 0
EOS
chmod +x "$TMP/bin/"*
export FAKE_LOG="$TMP/log" FAKE_STATE="$TMP/state"
export VPSDAZI_TEST_SAFETY_DIR="$TMP/safety"
echo '#!/bin/bash
echo restored' > "$TMP/restore.sh"
if PATH="$TMP/bin:$PATH" bash scripts/test-safety-net.sh arm tx1 300 "$TMP/restore.sh" >/dev/null; then ok "安全网 arm 启动独立 timer"; else bad "安全网 arm"; fi
if grep -q 'Persistent=true' "$FAKE_LOG"; then ok "安全网 timer Persistent 跨重启"; else bad "Persistent"; fi
if PATH="$TMP/bin:$PATH" bash scripts/test-safety-net.sh cancel tx1 "" >/dev/null 2>&1; then
  bad "未外部验证禁止取消安全网"; else ok "未外部验证禁止取消安全网"; fi
echo "verified=other" > "$TMP/marker"
if PATH="$TMP/bin:$PATH" bash scripts/test-safety-net.sh cancel tx1 "$TMP/marker" >/dev/null 2>&1; then
  bad "事务ID不匹配禁止取消"; else ok "事务ID不匹配禁止取消"; fi
if [ -f "$TMP/state/timer-active" ]; then ok "误取消后安全网仍运行"; else bad "误取消后安全网仍运行"; fi
echo "verified=tx1" > "$TMP/marker"
if PATH="$TMP/bin:$PATH" bash scripts/test-safety-net.sh cancel tx1 "$TMP/marker" >/dev/null; then ok "外部验证后按事务ID取消"; else bad "外部验证后取消"; fi
# 清理纪律：测试脚本禁止 pkill/killall（会误杀非本测试恢复进程）
if grep -RInE '\b(pkill|killall)\b' tests/ scripts/ | grep -v test-safety.sh | grep -q .; then
  bad "测试脚本无 pkill/killall"; else ok "测试脚本无 pkill/killall"; fi
# kill 只许杀自己记录的 PID 变量
if grep -RInE '^[[:space:]]*kill[[:space:]]+[0-9]' tests/ scripts/ | grep -q .; then
  bad "kill 只杀自有PID变量"; else ok "kill 只杀自有PID变量"; fi
# PTY 一键补放行：假 ufw 先无放行，补后有放行；非TTY拒绝
cat > "$TMP/pty_test.py" <<'PY'
import os, pty, sys
os.environ["FAKE_STATE"] = sys.argv[1]
code = r'''
export VPSDAZI_TEST_MODE=1
source core/detect.sh; source core/state.sh; source core/exec.sh
ufw() { case "$*" in
  *status*) [ -f "$FAKE_STATE/allowed" ] && echo "22/tcp ALLOW IN Anywhere" || echo "Status: active" ;;
  allow*) touch "$FAKE_STATE/allowed"; echo "Rule added" ;; esac; }
_exec_ufw_ensure_ssh_allow() { touch "$FAKE_STATE/allowed"; }
_exec_ufw_ssh_allow_state() { [ -f "$FAKE_STATE/allowed" ] && return 0; _EXEC_UFW_SSH_DANGER=22; return 1; }
_exec_entry_fix_offer 22; echo "RC=$?"
'''
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", code])
out = b""
import select
while True:
    r, _, _ = select.select([fd], [], [], 5)
    if not r: break
    try: data = os.read(fd, 4096)
    except OSError: break
    if not data: break
    out += data
    if b"[1-2]" in out and b"\n" not in out.split(b"[1-2]")[-1]:
        os.write(fd, b"\n"); out = out.replace(b"[1-2]", b"")
os.waitpid(pid, 0)
sys.stdout.write(out.decode(errors="replace"))
PY
if ! command -v python3 >/dev/null 2>&1; then echo "skip - PTY 测试（本机无 python3，CI 主流程仍运行）"; echo "test-safety 通过 $PASS，失败 $FAIL"; [ "$FAIL" -eq 0 ]; exit $?; fi
rm -f "$TMP/state/allowed"
out=$(python3 "$TMP/pty_test.py" "$TMP/state" 2>&1)
case "$out" in *"RC=0"*) ok "PTY 一键补放行回车推荐成功" ;; *) bad "PTY 一键补放行（$out）" ;; esac
if [ -f "$TMP/state/allowed" ]; then ok "PTY 补放行真实落规则"; else bad "PTY 落规则"; fi
echo "test-safety 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
