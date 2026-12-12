#!/usr/bin/env bash
# 工具箱测试：catalog 18 列 schema、五工具锁定表、tool_run 分发、
# 适配器校验不符中止、非 tty 拒绝。独立可运行，不真跑五工具本身。
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CATALOG="$ROOT/catalog/tools.tsv"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); echo "通过：$1"; }
bad() { FAIL=$((FAIL + 1)); echo "失败：$1"; }
check() { # $1=说明 $2...=命令
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}

# ---------- catalog schema ----------
check "catalog 文件存在" test -f "$CATALOG"
if awk -F'\t' '!/^#/ && NF!=18 {exit 1} END{}' "$CATALOG" \
   && awk -F'\t' '/^#/ {exit (NF==18 ? 0 : 1)}' "$CATALOG"; then
  ok "catalog 表头与每行都是 18 列"
else
  bad "catalog 表头与每行都是 18 列"
fi
rows=$(awk '!/^#/' "$CATALOG" | wc -l | tr -d ' ')
if [ "$rows" -eq 39 ]; then ok "catalog 共 39 个工具"; else bad "catalog 共 39 个工具（实际 $rows）"; fi
if awk -F'\t' '!/^#/ {if (seen[$1]++) exit 1}' "$CATALOG"; then
  ok "工具 ID 唯一"
else
  bad "工具 ID 唯一"
fi
if awk -F'\t' '!/^#/ && $16!="enabled" && $16!="reviewed" && $16!="reference" && $16!="disabled" {exit 1}' "$CATALOG"; then
  ok "execution_status 全部合法"
else
  bad "execution_status 全部合法"
fi
if awk -F'\t' '!/^#/ && $15!="internal" && $15!="external" {exit 1}' "$CATALOG"; then
  ok "type 全部合法"
else
  bad "type 全部合法"
fi
if grep -q 'V0\.1' "$CATALOG"; then
  bad "catalog 无 V0.1 字样"
else
  ok "catalog 无 V0.1 字样"
fi
# enabled 清单与契约一致
for id in apt-base timezone-sync journal-limit swap-zram bbr ssh-key fail2ban \
          firewall-check apt-diagnose overview failed-services listeners \
          dns-cert backup-local htop ncdu mtr iperf3 rsync vnstat; do
  if awk -F'\t' -v id="$id" '$1==id && $15=="internal" && $16=="enabled" {f=1} END{exit !f}' "$CATALOG"; then
    ok "enabled 内置：$id"
  else
    bad "enabled 内置：$id"
  fi
done
for id in dd-reinstall kernel-change; do
  if awk -F'\t' -v id="$id" '$1==id && $16=="disabled" {f=1} END{exit !f}' "$CATALOG"; then
    ok "高风险隔离：$id"
  else
    bad "高风险隔离：$id"
  fi
done

# ---------- 锁定表 ----------
# shellcheck source=/dev/null
. "$ROOT/core/toolbox.sh"
export VPSDAZI_HOME="$ROOT"
export CATALOG_FILE="$CATALOG"

for id in xui ipquality tcpquality nodequality tcpfit; do
  status=$(awk -F'\t' -v id="$id" '$1==id {print $16}' "$CATALOG")
  commit=$(tool_lock_field "$id" commit)
  sha=$(tool_lock_field "$id" sha256)
  if [ "$status" = "reviewed" ]; then
    case "$commit" in
      *[!0-9a-f]*|'') bad "五工具锁定 commit：$id" ;;
      *) if [ "${#commit}" -eq 40 ]; then ok "五工具锁定 commit：$id"; else bad "五工具锁定 commit：$id"; fi ;;
    esac
    case "$sha" in
      *[!0-9a-f]*|'') bad "五工具锁定 sha256：$id" ;;
      *) if [ "${#sha}" -eq 64 ]; then ok "五工具锁定 sha256：$id"; else bad "五工具锁定 sha256：$id"; fi ;;
    esac
  elif [ "$status" = "reference" ]; then
    ok "五工具如实降级 reference：$id"
  else
    bad "五工具状态应为 reviewed 或 reference：$id（实际 $status）"
  fi
done
# 参数依据断言：ipquality 隐私是 -p 不是 -I；tcpquality 默认不测速不上传
if [ "$(tool_lock_field ipquality args)" = "-p" ]; then ok "ipquality 默认参数 -p 隐私模式"; else bad "ipquality 默认参数 -p 隐私模式"; fi
case "$(tool_lock_field tcpquality args)" in
  *--speedtest*) bad "tcpquality 默认不测速" ;;
  *--no-rank-upload*) ok "tcpquality 默认不测速不上传" ;;
  *) bad "tcpquality 默认不测速不上传" ;;
esac
case "$(tool_lock_field xui args)" in
  v[0-9]*) ok "xui 传锁定版本参数" ;;
  *) bad "xui 传锁定版本参数" ;;
esac

# ---------- tool_run 分发（桩函数，不真执行） ----------
confirm_yes() { echo "confirm_yes:$1"; return 0; }
confirm_danger() { echo "confirm_danger:$1"; return 0; }
step_apt_base() { echo "STEP apt-base"; return 0; }
# shellcheck disable=SC2034  # D_* 由 toolbox.sh 的只读函数消费
detect_collect() {
  D_OS_PRETTY="Debian GNU/Linux 13"; D_OS_ID="debian"; D_OS_VERSION="13"
  D_ARCH="x86_64"; D_KERNEL="test"; D_VIRT="kvm"; D_CPU="2"; D_LOAD="0.1"
  D_MEM_MB="2048"; D_MEM_AVAIL_MB="1024"; D_SWAP_MB="0"; D_ZRAM="no"
  D_DISK_TOTAL="20G"; D_DISK_USED_PCT="10"; D_INODE_USED_PCT="5"
  D_TIMEZONE="Asia/Shanghai"; D_TIMESYNC="yes"; D_DNS="1.1.1.1"
  D_BBR="bbr"; D_QDISC="fq"; D_IPV6="no"; D_FAILED_SERVICES="0"
  D_REBOOT_REQUIRED="no"; D_FW="ufw-active"; D_SSH_PORTS="22"
  D_LISTENERS="22,443"
}

out=$(tool_run docker </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "reference 返回 2"; else bad "reference 返回 2（实际 $rc）"; fi
case "$out" in
  *"计划接入，尚未开放执行"*) ok "reference 说明计划接入" ;;
  *) bad "reference 说明计划接入" ;;
esac

out=$(tool_run dd-reinstall </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "disabled 返回 2"; else bad "disabled 返回 2（实际 $rc）"; fi
case "$out" in
  *"高风险隔离，不提供执行"*) ok "disabled 说明高风险隔离" ;;
  *) bad "disabled 说明高风险隔离" ;;
esac

out=$(tool_run no-such-tool </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "未知 ID 返回 2"; else bad "未知 ID 返回 2（实际 $rc）"; fi

out=$(tool_run apt-base </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "写入类单项非 tty 把关拒绝"; else bad "写入类单项非 tty 把关拒绝（实际 $rc）"; fi
VPSDAZI_SYSROOT="$(mktemp -d)"; export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT
out=$(tool_run apt-base </dev/null 2>&1); rc=$?
unset VPSDAZI_TEST_MODE VPSDAZI_SYSROOT
if [ "$rc" -eq 0 ]; then ok "enabled 分发 step 返回 0"; else bad "enabled 分发 step 返回 0（实际 $rc）"; fi
case "$out" in
  *"STEP apt-base"*) ok "apt-base 分发到 step_apt_base" ;;
  *) bad "apt-base 分发到 step_apt_base" ;;
esac

out=$(tool_run overview </dev/null 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "overview 只读返回 0"; else bad "overview 只读返回 0（实际 $rc）"; fi
case "$out" in
  *"Debian GNU/Linux 13"*) ok "overview 用 D_* 字段输出" ;;
  *) bad "overview 用 D_* 字段输出" ;;
esac

# 非 tty：外部适配器与交互包工具都拒绝，且不下载
out=$(tool_run ipquality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "非 tty 外部适配器返回 2"; else bad "非 tty 外部适配器返回 2（实际 $rc）"; fi
case "$out" in
  *"不是交互终端"*) ok "非 tty 说明拒绝原因" ;;
  *) bad "非 tty 说明拒绝原因" ;;
esac
out=$(tool_run htop </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "非 tty 交互包工具返回 2"; else bad "非 tty 交互包工具返回 2（实际 $rc）"; fi

# ---------- 适配器校验不符中止（假 curl 返回篡改内容，pty 里跑） ----------
TMP=$(mktemp -d "${TMPDIR:-/tmp}/vpsdazi-test-toolbox.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'FAKE'
#!/usr/bin/env bash
# 假 curl：把篡改内容写到 -o 指定的文件
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '#!/usr/bin/env bash\necho TAMPERED-SCRIPT-RAN\n' > "$out"
FAKE
chmod +x "$TMP/bin/curl"
cat > "$TMP/run-adapter.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT"
export CATALOG_FILE="$CATALOG"
export PATH="$TMP/bin:\$PATH"
. "$ROOT/core/toolbox.sh"
confirm_yes() { return 0; }
confirm_danger() { return 0; }
tool_run ipquality
echo "ADAPTER_RC=\$?"
EOF
chmod +x "$TMP/run-adapter.sh"
if command -v script >/dev/null 2>&1; then
  out=$(script -qec "bash $TMP/run-adapter.sh" /dev/null </dev/null 2>&1)
  case "$out" in
    *"校验不符，已中止，未执行"*) ok "hash 不符中止" ;;
    *) bad "hash 不符中止" ;;
  esac
  case "$out" in
    *TAMPERED-SCRIPT-RAN*) bad "篡改脚本绝不执行" ;;
    *) ok "篡改脚本绝不执行" ;;
  esac
  case "$out" in
    *"ADAPTER_RC=1"*) ok "hash 不符返回 1" ;;
    *) bad "hash 不符返回 1" ;;
  esac
else
  echo "跳过：没有 script 命令，无法在 pty 里测适配器校验"
fi

# ---------- xui 已安装只检查备份（SYSROOT 模拟，不重装） ----------
mkdir -p "$TMP/sysroot/usr/local/x-ui" "$TMP/sysroot/etc/x-ui" "$TMP/state"
printf 'fake-db' > "$TMP/sysroot/etc/x-ui/x-ui.db"
cat > "$TMP/run-xui.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT"
export CATALOG_FILE="$CATALOG"
export VPSDAZI_TEST_MODE=1
export VPSDAZI_SYSROOT="$TMP/sysroot"
export VPSDAZI_STATE_DIR="$TMP/state"
. "$ROOT/core/toolbox.sh"
confirm_danger() { echo SHOULD-NOT-CONFIRM-INSTALL; return 0; }
tool_run xui
echo "XUI_RC=\$?"
EOF
out=$(bash "$TMP/run-xui.sh" </dev/null 2>&1)
case "$out" in
  *"已安装：状态检查"*) ok "xui 已安装走检查不重装" ;;
  *) bad "xui 已安装走检查不重装" ;;
esac
case "$out" in
  *SHOULD-NOT-CONFIRM-INSTALL*) bad "xui 已安装不走安装确认" ;;
  *) ok "xui 已安装不走安装确认" ;;
esac
if find "$TMP/state/backups" -name 'x-ui.db' 2>/dev/null | grep -q .; then
  ok "xui 数据库备份到状态目录"
else
  bad "xui 数据库备份到状态目录"
fi

echo ""
echo "test-toolbox：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
