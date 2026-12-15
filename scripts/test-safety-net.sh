#!/usr/bin/env bash
# 测试专用独立安全网：破坏性真机测试前必须先 arm，外部新连接
# 验证成功后才可 cancel。独立 systemd timer，不依赖测试进程存活；
# 事务 ID 绑定，错误 ID 或未验证一律拒绝取消。仅供开发测试，
# 不进正式产品流程，不给真实用户增加常驻服务。
set -u
STATE_DIR="${VPSDAZI_TEST_SAFETY_DIR:-/var/lib/vpsdazi-test-safety}"
cmd="${1:-}"; txid="${2:-}"
case "$txid" in ''|*[!A-Za-z0-9_-]*) echo "事务ID不合法" >&2; exit 2 ;; esac
unit="vpsdazi-test-safety-$txid"
state="$STATE_DIR/$txid.state"
case "$cmd" in
  arm) # arm <txid> <seconds> <restore-script>
    secs="${3:-}"; restore="${4:-}"
    case "$secs" in ''|*[!0-9]*) echo "秒数不合法" >&2; exit 2 ;; esac
    [ -f "$restore" ] || { echo "恢复脚本不存在" >&2; exit 2; }
    mkdir -p "$STATE_DIR" || exit 1
    printf 'txid=%s\nunit=%s\ndeadline=%s\nrestore=%s\n' "$txid" "$unit" "$(( $(date +%s) + secs ))" "$restore" > "$state" || exit 1
    # 独立 systemd timer：测试进程被 kill/断连/清理都不影响触发
    systemd-run --unit="$unit" --on-active="${secs}s" --timer-property=Persistent=true \
      /bin/bash "$restore" "$txid" >/dev/null 2>&1 || { echo "安全网启动失败，禁止继续破坏性测试" >&2; rm -f "$state"; exit 1; }
    systemctl is-active "$unit.timer" >/dev/null 2>&1 || { echo "安全网 timer 未激活，禁止继续" >&2; exit 1; }
    echo "安全网已启动 unit=$unit.timer deadline=+${secs}s" ;;
  cancel) # cancel <txid> <verified-marker>：外部新连接验证成功才取消
    marker="${3:-}"
    [ -f "$state" ] || { echo "无此事务状态，拒绝取消" >&2; exit 1; }
    grep -qx "txid=$txid" "$state" || { echo "事务ID不匹配，拒绝取消" >&2; exit 1; }
    if [ -z "$marker" ] || [ ! -f "$marker" ] || ! grep -qx "verified=$txid" "$marker"; then
      echo "外部新连接未验证，禁止取消安全网" >&2; exit 1
    fi
    systemctl stop "$unit.timer" >/dev/null 2>&1 || { echo "停 timer 失败，状态保留" >&2; exit 1; }
    rm -f "$state"
    echo "安全网已取消 txid=$txid" ;;
  status)
    if [ -f "$state" ]; then cat "$state"; systemctl is-active "$unit.timer" 2>/dev/null; else echo "无安全网事务 $txid"; exit 1; fi ;;
  *) echo "用法: $0 arm|cancel|status <txid> ..." >&2; exit 2 ;;
esac
