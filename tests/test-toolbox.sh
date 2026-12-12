#!/usr/bin/env bash
# 桩函数与 D_* 字段由被测脚本间接消费，shellcheck 看不到调用点
# shellcheck disable=SC2034,SC2317,SC2013
# 工具箱测试：catalog 22 列 schema、五工具锁定表、tool_run 分发、
# 适配器校验不符中止、非 tty 拒绝。独立可运行，不真跑五工具本身。
set -u
export VPSDAZI_TEST_MODE=1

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
if awk -F'\t' '!/^#/ && NF!=22 {exit 1} END{}' "$CATALOG" \
   && awk -F'\t' '/^# id\t/ {exit (NF==22 ? 0 : 1)}' "$CATALOG"; then
  ok "catalog 表头与每行都是 22 列"
else
  bad "catalog 表头与每行都是 22 列"
fi
rows=$(awk '!/^#/' "$CATALOG" | wc -l | tr -d ' ')
if [ "$rows" -eq 42 ]; then ok "catalog 共 42 个工具"; else bad "catalog 共 42 个工具（实际 $rows）"; fi
if awk -F'\t' '!/^#/ {if (seen[$1]++) exit 1}' "$CATALOG"; then
  ok "工具 ID 唯一"
else
  bad "工具 ID 唯一"
fi
if awk -F'\t' '!/^#/ && $16!="enabled" && $16!="reviewed" && $16!="restricted" && $16!="reviewed-closed" && $16!="reference" && $16!="disabled" {exit 1}' "$CATALOG"; then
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

for id in xui ipquality tcpquality nodequality tcpfit netquality hardwarequality; do
  status=$(awk -F'\t' -v id="$id" '$1==id {print $16}' "$CATALOG")
  commit=$(tool_lock_field "$id" commit)
  sha=$(tool_lock_field "$id" sha256)
  if [ "$status" = "reviewed" ] || [ "$status" = "restricted" ]; then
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
    bad "工具状态应为 reviewed/restricted/reference：$id（实际 $status）"
  fi
done
# A1 断言：每个 reviewed/restricted 外部工具必须有锁定条目
# （脚本类查 tool_lock_field；nexttrace/speedtest 二进制查 tool_run_binary 锁定表）
for id in $(awk -F'\t' '!/^#/ && $15=="external" && ($16=="reviewed" || $16=="restricted"){print $1}' "$CATALOG"); do
  case "$id" in
    nexttrace|speedtest)
      if [ -n "$(tool_lock_binary "$id" x86_64)" ] && [ -n "$(tool_lock_binary "$id" aarch64)" ]; then ok "锁定条目齐全：$id"; else bad "锁定条目缺失：$id"; fi ;;
    *)
      if [ -n "$(tool_lock_field "$id" commit)" ] && [ -n "$(tool_lock_field "$id" sha256)" ]; then
        ok "锁定条目齐全：$id"
      else bad "锁定条目缺失：$id"; fi ;;
  esac
done
if [ "$(tool_lock_field netquality args)" = "-p -L -n" ]; then ok "netquality 受限参数 -p -L -n"; else bad "netquality 受限参数"; fi
if [ "$(tool_lock_field hardwarequality args)" = "-F -p -n" ]; then ok "hardwarequality 受限参数 -F -p -n"; else bad "hardwarequality 受限参数"; fi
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
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
confirm_yes() { echo "confirm_yes:$1"; return 0; }
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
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
  *"未审候选"*) ok "reference 说明未审候选" ;;
  *) bad "reference 说明未审候选" ;;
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
unset VPSDAZI_SYSROOT; export VPSDAZI_TEST_MODE=1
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
case "$out" in
  *"只打印不进菜单"*|*"非交互终端，只打印"*) ok "xui 非 tty 只读摘要不进菜单" ;;
  *) bad "xui 非 tty 只读摘要不进菜单" ;;
esac
if find "$TMP/state/backups" -name 'x-ui.db' 2>/dev/null | grep -q .; then
  bad "xui 非 tty 不自动备份"
else
  ok "xui 非 tty 不自动备份"
fi
# 菜单备份路径：pty 里进管理中心选 6 备份（confirm 桩放行），再选 0 返回
cat > "$TMP/run-xui-menu.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT"
export CATALOG_FILE="$CATALOG"
export VPSDAZI_TEST_MODE=1
export VPSDAZI_SYSROOT="$TMP/sysroot"
export VPSDAZI_STATE_DIR="$TMP/state"
. "$ROOT/core/toolbox.sh"
confirm_yes() { return 0; }
confirm_danger() { return 0; }
tool_run xui
echo "XUI_MENU_RC=\$?"
EOF
if command -v script >/dev/null 2>&1; then
  out=$(printf '6\n0\n' | script -qec "bash $TMP/run-xui-menu.sh" /dev/null 2>&1)
  case "$out" in
    *"3x-ui 管理中心"*"备份完成并校验通过"*) ok "xui 菜单选6备份并校验" ;;
    *) bad "xui 菜单选6备份并校验" ;;
  esac
  if find "$TMP/state/backups" -path '*xui-*' -name 'x-ui.db' 2>/dev/null | grep -q .; then
    ok "xui 菜单备份数据库落状态目录"
  else
    bad "xui 菜单备份数据库落状态目录"
  fi
  if find "$TMP/state/backups" -name 'manifest.sha256' 2>/dev/null | grep -q .; then
    ok "xui 菜单备份带校验清单"
  else
    bad "xui 菜单备份带校验清单"
  fi
else
  echo "跳过：没有 script 命令，无法在 pty 里测 xui 菜单备份"
fi

# ---------- 九大用途分类与数字菜单（v1.1） ----------
# category 列只存 01-10，无两段式旧格式；映射与九分类口径一致
if awk -F'\t' '!/^#/ && $2 !~ /^(0[1-9]|10)$/ {exit 1}' "$CATALOG"; then
  ok "category 只存 01-10 编号"
else
  bad "category 只存 01-10 编号"
fi
for pair in overview:01 apt-base:01 apt-diagnose:01 timezone-sync:01 journal-limit:01 \
            ipquality:02 unlock-media:02 tcpquality:03 iperf3:03 vnstat:03 speedtest:03 \
            nodequality:04 yabs:04 ecs:04 ssh-key:05 fail2ban:05 xui:06 docker:06 \
            swap-zram:07 warp:07 dns-cert:08 ddns:08 backup-local:09 rsync:09 \
            dd-reinstall:10 kernel-change:10; do
  id="${pair%%:*}"; want="${pair##*:}"
  got=$(awk -F'\t' -v id="$id" '$1==id{print $2}' "$CATALOG")
  if [ "$got" = "$want" ]; then ok "分类映射 $id=$want"; else bad "分类映射 $id=$want（实际 $got）"; fi
done
ncats=$(awk -F'\t' '!/^#/{print $2}' "$CATALOG" | sort -u | wc -l | tr -d ' ')
if [ "$ncats" -eq 10 ]; then ok "九大分类加高风险共十个编号"; else bad "九大分类加高风险共十个编号（实际 $ncats）"; fi

# CLI 与菜单管道（取消路径，不真执行工具）
export VPSDAZI_FIXTURE_DIR="$ROOT/tests/fixtures/debian13-new"
export VPSDAZI_STATE_DIR="$TMP/menu-state"
mkdir -p "$VPSDAZI_STATE_DIR"
BIN=(bash "$ROOT/bin/vpsdazi")

out=$("${BIN[@]}" toolbox)
for name in 服务器状态与磁盘 "IP 信息与解锁" 线路延迟与测速 整机跑分与测评 "SSH 与安全防护" \
            面板与应用管理 内存与网络调优 "域名 DNS 与证书" 备份恢复与迁移 \
            "11 服务器状态与磁盘" "19 备份恢复与迁移" "20 候选库" "21 高风险" \
            "22 搜索" "23 我的收藏" "24 最近使用" "我的常用"; do
  case "$out" in *"$name"*) ok "工具箱总览含：$name" ;; *) bad "工具箱总览含：$name" ;; esac
done
for gone in 三大类 第一类 第二类 第三类 子类 "a/b/c" "a 开机调优"; do
  case "$out" in *"$gone"*) bad "工具箱总览无旧分类词：$gone" ;; *) ok "工具箱总览无旧分类词：$gone" ;; esac
done

out=$("${BIN[@]}" toolbox 2)
case "$out" in *"IP 信誉"*) ok "分类2列可执行 ipquality" ;; *) bad "分类2列可执行 ipquality" ;; esac
case "$out" in *流媒体解锁检查*) bad "分类2不混排计划接入" ;; *) ok "分类2不混排计划接入" ;; esac
out=$("${BIN[@]}" toolbox 3)
case "$out" in *vnstat*iperf3*) ok "分类3含 iperf3/vnstat" ;; *) bad "分类3含 iperf3/vnstat" ;; esac
case "$out" in *backtrace*|*AutoTrace*) bad "分类3不混排计划接入" ;; *) ok "分类3不混排计划接入" ;; esac
out=$("${BIN[@]}" toolbox 13)
case "$out" in *线路延迟与测速*) ok "toolbox 13 与菜单编号一致" ;; *) bad "toolbox 13 与菜单编号一致" ;; esac
out=$("${BIN[@]}" toolbox candidates)
case "$out" in *unlock-media*dd-reinstall*) ok "候选库含计划接入与高风险" ;; *) bad "候选库含计划接入与高风险" ;; esac
case "$out" in *未审候选*高风险隔离*) ok "候选库状态标注齐全" ;; *) bad "候选库状态标注齐全" ;; esac
out=$("${BIN[@]}" toolbox 20)
case "$out" in *dd-reinstall*) bad "toolbox 20 只列计划接入" ;; *) ok "toolbox 20 只列计划接入" ;; esac
out=$("${BIN[@]}" toolbox 21)
case "$out" in *dd-reinstall*kernel-change*) ok "toolbox 21 高风险专区" ;; *) bad "toolbox 21 高风险专区" ;; esac

# 短版卡与详细卡
out=$("${BIN[@]}" toolbox tcpquality)
for needle in 干什么 何时用 影响 执行状态 开始提示 线路延迟与测速; do
  case "$out" in *"$needle"*) ok "短版卡含：$needle" ;; *) bad "短版卡含：$needle" ;; esac
done
case "$out" in *有什么好处*) bad "短版卡不堆详细字段" ;; *) ok "短版卡不堆详细字段" ;; esac
case "$out" in *子类*) bad "短版卡无子类编号" ;; *) ok "短版卡无子类编号" ;; esac
out=$("${BIN[@]}" toolbox detail tcpquality)
for needle in 做什么 有什么好处 坏处和代价 不适合 影响 结果不能说明什么 来源; do
  case "$out" in *"$needle"*) ok "详细卡含：$needle" ;; *) bad "详细卡含：$needle" ;; esac
done

# 中文搜索保留状态标注
out=$("${BIN[@]}" toolbox search 三网)
case "$out" in *tcpquality*完整审核可执行*) ok "搜索三网带状态标注" ;; *) bad "搜索三网带状态标注" ;; esac
out=$("${BIN[@]}" toolbox search 硬盘满)
case "$out" in *ncdu*) ok "搜索硬盘满命中 ncdu" ;; *) bad "搜索硬盘满命中 ncdu" ;; esac

# 菜单数字路径：分类 -> 工具 -> 卡片取消 -> 逐层返回
out=$(printf '2\n11\n1\n0\n0\n0\n0\n' | "${BIN[@]}")
case "$out" in *服务器状态与磁盘*本机概览*干什么*) ok "菜单分类数字路径到卡片" ;; *) bad "菜单分类数字路径到卡片" ;; esac
case "$out" in *子类*|*三大类*) bad "菜单无旧分类词" ;; *) ok "菜单无旧分类词" ;; esac
# 常用固定顺序：1=xui 直达管理中心，2=ipquality 进卡片取消不执行
mkdir -p "$TMP/empty-sysroot2"
out=$(printf '2\n1\n0\n0\n' | VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="$TMP/empty-sysroot2" "${BIN[@]}" 2>&1)
case "$out" in *"[1] 安装/管理 3x-ui"*"未检测到 3x-ui"*) ok "常用1是xui管理中心" ;; *) bad "常用1是xui管理中心" ;; esac
out=$(printf '2\n2\n0\n0\n0\n' | "${BIN[@]}")
case "$out" in *"IP 信誉"*开始提示*) ok "常用2进ipquality卡片" ;; *) bad "常用2进ipquality卡片" ;; esac
case "$out" in *不是交互终端*) bad "常用2取消不执行" ;; *) ok "常用2取消不执行" ;; esac
# 搜索数字路径 + 详细说明
out=$(printf '2\n22\n三网\n1\n2\n0\n0\n0\n0\n' | "${BIN[@]}")
case "$out" in *搜索「三网」*详细说明*有什么好处*) ok "菜单搜索数字路径与详细卡" ;; *) bad "菜单搜索数字路径与详细卡" ;; esac
# 候选库看卡但不能执行（选 1 被拒绝）
out=$(printf '2\n20\n1\n1\n0\n0\n0\n0\n' | "${BIN[@]}")
case "$out" in *候选库*流媒体解锁检查*尚未开放执行*) ok "候选库数字看卡" ;; *) bad "候选库数字看卡" ;; esac
case "$out" in *"这个工具尚未开放执行，只能看说明"*) ok "候选工具选开始被拒绝" ;; *) bad "候选工具选开始被拒绝" ;; esac
# 高风险专区看卡但不能执行
out=$(printf '2\n21\n1\n1\n0\n0\n0\n0\n' | "${BIN[@]}")
case "$out" in *高风险专区*"DD 重装系统"*高风险隔离*) ok "高风险数字看卡" ;; *) bad "高风险数字看卡" ;; esac
case "$out" in *"这个工具尚未开放执行，只能看说明"*) ok "高风险工具选开始被拒绝" ;; *) bad "高风险工具选开始被拒绝" ;; esac
# 收藏 / 最近数字选择
"${BIN[@]}" toolbox fav tcpquality >/dev/null
printf 'overview\n' > "$VPSDAZI_STATE_DIR/recent.txt"
out=$(printf '2\n23\n1\n0\n0\n0\n0\n' | "${BIN[@]}")
case "$out" in *我的收藏*三网回程*干什么*) ok "收藏数字选择到卡片" ;; *) bad "收藏数字选择到卡片" ;; esac
out=$(printf '2\n24\n1\n0\n0\n0\n0\n' | "${BIN[@]}")
case "$out" in *最近使用*本机概览*干什么*) ok "最近数字选择到卡片" ;; *) bad "最近数字选择到卡片" ;; esac
# ID 直达与 run 拒绝计划接入
out=$(printf '2\ntcpquality\n0\n0\n0\n' | "${BIN[@]}")
case "$out" in *三网回程*开始提示*) ok "菜单 ID 直达卡片" ;; *) bad "菜单 ID 直达卡片" ;; esac
"${BIN[@]}" run warp >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "run 计划接入拒绝执行"; else bad "run 计划接入拒绝执行（实际 $rc）"; fi
unset VPSDAZI_FIXTURE_DIR VPSDAZI_STATE_DIR

# ---------- 运行前能力检查（表驱动，禁止/危险确认路径） ----------
# 每个可执行工具都有检查表行且恢复路径不是无法确认
for id in $(awk -F'\t' '!/^#/ && ($16=="enabled" || $16=="reviewed" || $16=="restricted"){print $1}' "$CATALOG"); do
  row=$(tool_cap_table "$id")
  case "$row" in
    *"|无法确认") bad "能力检查表覆盖：$id" ;;
    *"|"*"|"*"|"*"|"*"|"*"|"*) ok "能力检查表覆盖：$id" ;;
    *) bad "能力检查表覆盖：$id" ;;
  esac
done
# 桩：root、资源充足、同类未在跑；逐项改字段测禁止路径
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_cap_uid() { echo 0; }
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_cap_running() { return 1; }
D_ARCH="x86_64"; D_MEM_AVAIL_MB="4096"; D_DISK_FREE_GB="20"; D_DISK_USED_PCT="20"
D_APT_BUSY="no"; D_PROTECT_MODE="no"; D_HAS_3XUI="no"; D_HAS_DOCKER="no"; D_HAS_NGINX="no"
out=$(tool_capability_check overview </dev/null 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "能力检查只读工具放行"; else bad "能力检查只读工具放行（实际 $rc）"; fi
case "$out" in *"运行前检查"*"恢复路径"*) ok "能力检查打印检查与恢复路径" ;; *) bad "能力检查打印检查与恢复路径" ;; esac

D_ARCH="riscv64"
out=$(tool_capability_check nodequality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "能力检查架构不支持禁止"; else bad "能力检查架构不支持禁止（实际 $rc）"; fi
case "$out" in *"已禁止"*"架构"*) ok "架构禁止说明原因" ;; *) bad "架构禁止说明原因" ;; esac
D_ARCH="x86_64"

# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_cap_uid() { echo 1000; }
out=$(tool_capability_check tcpquality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "能力检查非 root 禁止需 root 工具"; else bad "能力检查非 root 禁止需 root 工具（实际 $rc）"; fi
case "$out" in *"需要 root"*) ok "非 root 禁止说明原因" ;; *) bad "非 root 禁止说明原因" ;; esac
tool_cap_uid() { echo 0; }

D_MEM_AVAIL_MB="128"
out=$(tool_capability_check nodequality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "能力检查内存低于下限禁止"; else bad "能力检查内存低于下限禁止（实际 $rc）"; fi
D_MEM_AVAIL_MB="4096"; D_DISK_FREE_GB="0"
out=$(tool_capability_check tcpquality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "能力检查磁盘低于下限禁止"; else bad "能力检查磁盘低于下限禁止（实际 $rc）"; fi
D_DISK_FREE_GB="20"; D_APT_BUSY="yes"
out=$(tool_capability_check apt-base </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "能力检查 apt 占用禁止"; else bad "能力检查 apt 占用禁止（实际 $rc）"; fi
D_APT_BUSY="no"
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_cap_running() { return 0; }
out=$(tool_capability_check nodequality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "能力检查同类在跑禁止"; else bad "能力检查同类在跑禁止（实际 $rc）"; fi
tool_cap_running() { return 1; }

# NodeQuality 降级标签 + 单独危险确认：拒绝则取消，放行才继续
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_is_tty() { return 0; }
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
confirm_danger() { echo "DANGER-CONFIRM:$1"; return 1; }
out=$(tool_capability_check nodequality 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "NodeQuality 能力检查只提示不重复确认（危险确认在执行层）"; else bad "NodeQuality 能力检查（实际 $rc）"; fi
case "$out" in *"二次下载动态代码未完整审核"*) ok "NodeQuality 降级标签文案" ;; *) bad "NodeQuality 降级标签文案" ;; esac
if grep -q '不要在重要业务机上运行' "$ROOT/core/toolbox.sh"; then ok "NodeQuality 执行层单独危险确认文案"; else bad "NodeQuality 单独危险确认"; fi
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
confirm_danger() { return 0; }
out=$(tool_capability_check nodequality 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "NodeQuality 能力检查放行到执行层确认"; else bad "NodeQuality 能力检查放行（实际 $rc）"; fi
# 已有业务冲突警告走危险确认
D_PROTECT_MODE="yes"
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
confirm_danger() { return 1; }
out=$(tool_capability_check bbr 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "已有业务冲突危险确认拒绝则取消"; else bad "已有业务冲突危险确认拒绝则取消（实际 $rc）"; fi
case "$out" in *"已有业务"*) ok "已有业务冲突说明" ;; *) bad "已有业务冲突说明" ;; esac
D_PROTECT_MODE="no"
tool_is_tty() { [ -t 0 ] && [ -t 1 ]; }
confirm_yes() { echo "confirm_yes:$1"; return 0; }
confirm_danger() { echo "confirm_danger:$1"; return 0; }

# ---------- 任务向导 25-27 与 NodeQuality 卡片 ----------
export VPSDAZI_FIXTURE_DIR="$ROOT/tests/fixtures/debian13-new"
export VPSDAZI_STATE_DIR="$TMP/wizard-state"
mkdir -p "$VPSDAZI_STATE_DIR"
out=$("${BIN[@]}" toolbox)
for needle in "25 新机验收" "26 网络排查" "27 3x-ui 安装后检查" "二次下载动态代码未完整审核"; do
  case "$out" in *"$needle"*) ok "工具箱总览含：$needle" ;; *) bad "工具箱总览含：$needle" ;; esac
done
out=$("${BIN[@]}" toolbox nodequality)
case "$out" in *"二次下载动态代码未完整审核"*) ok "NodeQuality 短版卡降级标签" ;; *) bad "NodeQuality 短版卡降级标签" ;; esac
case "$out" in *"完整审核可执行"*) bad "NodeQuality 短版卡不称完整审核" ;; *) ok "NodeQuality 短版卡不称完整审核" ;; esac
out=$("${BIN[@]}" toolbox detail nodequality)
case "$out" in *"二次下载动态代码未完整审核"*"单独危险确认"*) ok "NodeQuality 详细卡降级标签" ;; *) bad "NodeQuality 详细卡降级标签" ;; esac
case "$out" in *"完整审核可执行"*) bad "NodeQuality 详细卡不称完整审核" ;; *) ok "NodeQuality 详细卡不称完整审核" ;; esac

# 向导逐步跳过（管道回车跳过每步，不执行工具）
out=$(printf '\n\n\n\n' | "${BIN[@]}" wizard new)
case "$out" in *"新机验收"*"已跳过这一步"*"向导走完"*) ok "新机验收向导可逐步跳过" ;; *) bad "新机验收向导可逐步跳过" ;; esac
out=$(printf 'q\n' | "${BIN[@]}" wizard network)
case "$out" in *"网络排查"*"向导结束"*) ok "网络排查向导可中途结束" ;; *) bad "网络排查向导可中途结束" ;; esac
# 向导执行只读步（状态），其余跳过
out=$(printf 'y\n\n\n\n' | "${BIN[@]}" wizard new)
case "$out" in *"运行前检查"*"本机概览"*) ok "新机验收向导执行只读状态步" ;; *) bad "新机验收向导执行只读状态步" ;; esac
# 菜单数字 25 进向导、跳过、返回
out=$(printf '2\n25\n\n\n\n\n0\n0\n' | "${BIN[@]}")
case "$out" in *"25 新机验收"*"新机验收"*"已跳过"*) ok "菜单25新机验收向导" ;; *) bad "菜单25新机验收向导" ;; esac
out=$(printf '2\n26\nq\n0\n0\n' | "${BIN[@]}")
case "$out" in *"26 网络排查"*"网络排查"*) ok "菜单26网络排查向导" ;; *) bad "菜单26网络排查向导" ;; esac
# 27 未装 3x-ui 时如实说明（SYSROOT 隔离，不看真实机器）
mkdir -p "$TMP/empty-sysroot"
out=$(VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="$TMP/empty-sysroot" "${BIN[@]}" wizard xui </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "xui 向导未装返回2"; else bad "xui 向导未装返回2（实际 $rc）"; fi
case "$out" in *"未检测到 3x-ui"*) ok "xui 向导未装说明" ;; *) bad "xui 向导未装说明" ;; esac
# 27 已装：逐步跳过只读步、备份步跳过不产生备份
out=$(printf '\n\n\n\n' | VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="$TMP/sysroot" VPSDAZI_STATE_DIR="$TMP/wizard-state" "${BIN[@]}" wizard xui)
case "$out" in *"安装后检查"*"运行状态"*"备份提醒"*"检查走完"*) ok "xui 向导已装逐步跳过" ;; *) bad "xui 向导已装逐步跳过" ;; esac
# 诊断旧三大类措辞已改九分类
for sym in slow disk reboot oom; do
  out=$("${BIN[@]}" diagnose "$sym")
  case "$out" in *第三类*|*第一类*) bad "诊断 $sym 无旧三大类措辞" ;; *) ok "诊断 $sym 无旧三大类措辞" ;; esac
  case "$out" in *"服务器状态与磁盘"*) ok "诊断 $sym 用九分类措辞" ;; *) bad "诊断 $sym 用九分类措辞" ;; esac
done
unset VPSDAZI_FIXTURE_DIR VPSDAZI_STATE_DIR


# ---------- 推荐排序：priority/display_order/首选/搜索/收藏/无stars/窄终端 ----------
# priority 类内唯一且为正整数；stars/社区无可靠查询日标资料不足不编造
if awk -F'\t' '!/^#/ {if ($19 !~ /^[0-9]+$/ || $19+0<=0) exit 1; k=$2":"$19; if (seen[k]++) exit 1}' "$CATALOG"; then
  ok "priority 类内唯一正整数"
else
  bad "priority 类内唯一正整数"
fi
if awk -F'\t' '!/^#/ && ($20=="" || $21=="" || $22=="") {exit 1}' "$CATALOG"; then
  ok "sort_basis/stars_checked_at/community_checked_at 齐全"
else
  bad "sort_basis/stars_checked_at/community_checked_at 齐全"
fi
if awk -F'\t' '!/^#/ && $21!="资料不足" && $21 !~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/ {exit 1}' "$CATALOG"; then
  ok "stars 查询日或资料不足或真实日期"
else
  bad "stars 查询日或资料不足或真实日期"
fi
export VPSDAZI_FIXTURE_DIR="$ROOT/tests/fixtures/debian13-new"
export VPSDAZI_STATE_DIR="$TMP/sort-state"
mkdir -p "$VPSDAZI_STATE_DIR"
# 常用固定顺序不被 priority/stars 调位
out=$("${BIN[@]}" toolbox)
fav_order=$(printf '%s\n' "$out" | sed -n 's/^  \([1-5]\) .*（\([a-z0-9-]*\)）.*/\2/p' | head -5 | paste -sd, -)
if [ "$fav_order" = "xui,ipquality,tcpquality,nodequality,tcpfit" ]; then
  ok "常用固定顺序 xui/ipquality/tcpquality/nodequality/tcpfit"
else
  bad "常用固定顺序（实际 $fav_order）"
fi
# 首选置顶 + 更多选择（分类3 tcpquality 首选，mtr 次之）
out=$("${BIN[@]}" toolbox 3)
case "$out" in *"首选推荐"*"1 三网回程"*"更多选择"*"2 网络体检"*) ok "分类首选置顶其余更多选择" ;; *) bad "分类首选置顶其余更多选择" ;; esac
# 稳定排序不依赖 TSV 行序：打乱 catalog 行，类内顺序不变
grep '^#' "$CATALOG" > "$TMP/shuffled.tsv"
grep -v '^#' "$CATALOG" | sort -r >> "$TMP/shuffled.tsv"
ids_orig=$(CATALOG_FILE="$CATALOG" VPSDAZI_HOME="$ROOT" bash -c '. "$1/core/ui.sh"; ui_category_tool_ids 3' _ "$ROOT" | paste -sd, -)
ids_shuf=$(CATALOG_FILE="$TMP/shuffled.tsv" VPSDAZI_HOME="$ROOT" bash -c '. "$1/core/ui.sh"; ui_category_tool_ids 3' _ "$ROOT" | paste -sd, -)
if [ "$ids_orig" = "tcpquality,netquality,mtr,vnstat,iperf3,nexttrace,speedtest" ] && [ "$ids_shuf" = "$ids_orig" ]; then
  ok "类内排序稳定不依赖TSV行序"
else
  bad "类内排序稳定不依赖TSV行序（orig=$ids_orig shuf=$ids_shuf）"
fi
# 类别 display_order 来自 catalog 元数据
cats_order=$(CATALOG_FILE="$CATALOG" VPSDAZI_HOME="$ROOT" bash -c '. "$1/core/ui.sh"; ui_categories_sorted' _ "$ROOT" | paste -sd, -)
if [ "$cats_order" = "01,02,03,04,05,06,07,08,09" ]; then ok "类别display_order排序"; else bad "类别display_order排序（实际 $cats_order）"; fi
# 搜索先匹配度再推荐度：搜测速，名称命中里 priority 高的 iperf3 在 speedtest 前
out=$("${BIN[@]}" toolbox search 测速)
first_hit=$(printf '%s\n' "$out" | sed -n 's/^  1 .*（\([a-z0-9-]*\)）.*/\1/p' | head -1)
if [ "$first_hit" = "iperf3" ]; then ok "搜索匹配度后按推荐度"; else bad "搜索匹配度后按推荐度（首个 $first_hit）"; fi
out=$("${BIN[@]}" toolbox search ipquality)
case "$out" in *"1 IP 信誉"*) ok "搜索精确ID置顶" ;; *) bad "搜索精确ID置顶" ;; esac
# 收藏手动序独立：收藏文件顺序 tcpquality 在 overview 前，列表保持手动序
printf 'tcpquality\noverview\n' > "$VPSDAZI_STATE_DIR/favorites.txt"
fav_ids=$(CATALOG_FILE="$CATALOG" VPSDAZI_HOME="$ROOT" VPSDAZI_STATE_DIR="$VPSDAZI_STATE_DIR" bash -c '. "$1/core/state.sh"; . "$1/core/ui.sh"; ui_saved_tool_ids fav' _ "$ROOT" | paste -sd, -)
if [ "$fav_ids" = "tcpquality,overview" ]; then ok "收藏手动序不受推荐排序影响"; else bad "收藏手动序不受推荐排序影响（实际 $fav_ids）"; fi
# 无 stars 降级：详细卡标资料不足且不出现编造 stars 数
out=$("${BIN[@]}" toolbox detail tcpquality)
case "$out" in *"stars 查询日：资料不足"*"社区口碑查询日：资料不足"*) ok "无stars数据标资料不足" ;; *) bad "无stars数据标资料不足" ;; esac
case "$out" in *"局限"*"权限："*"流量风险："*"二次下载："*"上传："*) ok "详细卡展开权限二次下载上传流量局限" ;; *) bad "详细卡展开权限二次下载上传流量局限" ;; esac
# 窄终端：COLUMNS=40 总览与卡片仍可用、编号齐全
out=$(COLUMNS=40 "${BIN[@]}" toolbox)
case "$out" in *"11 服务器状态与磁盘"*"25 新机验收"*) ok "窄终端工具箱编号齐全" ;; *) bad "窄终端工具箱编号齐全" ;; esac
out=$(COLUMNS=40 "${BIN[@]}" toolbox tcpquality)
case "$out" in *"干什么："*"何时用："*"影响："*) ok "窄终端卡片三问齐全" ;; *) bad "窄终端卡片三问齐全" ;; esac
# 执行后中文总结（只读 overview 真跑）
out=$("${BIN[@]}" run overview)
case "$out" in *"中文总结"*"检测了什么："*"发现什么："*"意义："*"下一步："*) ok "执行后中文总结框架" ;; *) bad "执行后中文总结框架" ;; esac
unset VPSDAZI_FIXTURE_DIR VPSDAZI_STATE_DIR

# ---------- 操作记录与恢复数字菜单（首页4） ----------
HIST_TMP="$TMP/history-menu"
mkdir -p "$HIST_TMP/state/backups/20261212-100000-testmod/etc" "$HIST_TMP/sysroot/etc"
printf 'old-content\n' > "$HIST_TMP/state/backups/20261212-100000-testmod/etc/demo.conf"
printf 'new-content\n' > "$HIST_TMP/sysroot/etc/demo.conf"
hist_sha=$(tool_sha256_of "$HIST_TMP/state/backups/20261212-100000-testmod/etc/demo.conf")
printf '/etc/demo.conf\t%s\t%s\t2026-12-12 10:00:00\n' "$HIST_TMP/state/backups/20261212-100000-testmod/etc/demo.conf" "$hist_sha" \
  > "$HIST_TMP/state/backups/20261212-100000-testmod/manifest.tsv"
printf 'saved_at=2026-12-12 10:00:00\nD_OS_PRETTY=Debian GNU/Linux 13\nD_SSH_PORTS=22\nD_FW=ufw-active\nD_BBR=bbr\nD_SWAP_MB=1024\nD_TIMEZONE=Asia/Shanghai\nD_FAILED_SERVICES=0\nD_LISTENERS=22\n' > "$HIST_TMP/state/baseline.txt"
printf '2026-12-12 10:00:00|oneclick|finish|一条龙结束，失败标记：0\n' > "$HIST_TMP/state/history.log"
hist_new_sha=$(tool_sha256_of "$HIST_TMP/sysroot/etc/demo.conf")
printf '2026-12-12 10:00:00\t/etc/demo.conf\t%s\t%s\ttestmod\n' "$hist_sha" "$hist_new_sha" > "$HIST_TMP/state/managed.tsv"
export VPSDAZI_FIXTURE_DIR="$ROOT/tests/fixtures/debian13-new"
# 数字路径 1-6 + 恢复选0取消 + 导出报告
out=$(printf '4\n1\n2\n3\n4\n5\n0\n6\n0\n0\n' | VPSDAZI_STATE_DIR="$HIST_TMP/state" VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="$HIST_TMP/sysroot" "${BIN[@]}")
for needle in "1 看上次初始化结果" "上次初始化结果" "历史记录" "备份列表" "配置备份" "配置变化" "选备份恢复" "已返回，没有恢复" "已导出脱敏报告"; do
  case "$out" in *"$needle"*) ok "变更恢复菜单含：$needle" ;; *) bad "变更恢复菜单含：$needle" ;; esac
done
if ls "$HIST_TMP/state"/report-*.txt >/dev/null 2>&1; then ok "脱敏报告导出到状态目录"; else bad "脱敏报告导出到状态目录"; fi
# 非 tty 选备份只预览不覆盖
out=$(printf '4\n5\n1\n0\n0\n' | VPSDAZI_STATE_DIR="$HIST_TMP/state" VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="$HIST_TMP/sysroot" "${BIN[@]}" 2>&1)
case "$out" in *"恢复预览"*"覆盖下面文件"*"只做了预览"*) ok "恢复前预览且非tty不覆盖" ;; *) bad "恢复前预览且非tty不覆盖" ;; esac
if grep -q 'new-content' "$HIST_TMP/sysroot/etc/demo.conf"; then ok "非tty恢复未覆盖文件"; else bad "非tty恢复未覆盖文件"; fi
if command -v script >/dev/null 2>&1; then
  # pty 危险确认取消：文件不变
  out=$(printf '4\n5\n1\nn\n0\n0\n' | VPSDAZI_STATE_DIR="$HIST_TMP/state" VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="$HIST_TMP/sysroot" script -qec "bash $ROOT/bin/vpsdazi" /dev/null 2>&1)
  case "$out" in *"已取消恢复，没有覆盖任何文件"*) ok "恢复危险确认取消" ;; *) bad "恢复危险确认取消" ;; esac
  if grep -q 'new-content' "$HIST_TMP/sysroot/etc/demo.conf"; then ok "取消恢复文件不变"; else bad "取消恢复文件不变"; fi
  # pty 危险确认执行：先备份现状、覆盖、验证
  out=$(printf '4\n5\n1\ny\n0\n0\n' | VPSDAZI_STATE_DIR="$HIST_TMP/state" VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="$HIST_TMP/sysroot" script -qec "bash $ROOT/bin/vpsdazi" /dev/null 2>&1)
  case "$out" in *"现状已备份"*"已恢复并验证"*"恢复完成并逐文件验证通过"*) ok "恢复先备份现状并验证" ;; *) bad "恢复先备份现状并验证" ;; esac
  if grep -q 'old-content' "$HIST_TMP/sysroot/etc/demo.conf"; then ok "恢复后文件为备份内容"; else bad "恢复后文件为备份内容"; fi
  if find "$HIST_TMP/state/backups" -maxdepth 1 -type d -name '*pre-restore*' | grep -q .; then
    ok "恢复前现状备份保留"
  else
    bad "恢复前现状备份保留"
  fi
else
  echo "跳过：没有 script 命令，无法在 pty 里测恢复确认/取消"
fi
# CLI history 只读兼容保留
out=$(VPSDAZI_STATE_DIR="$HIST_TMP/state" "${BIN[@]}" history)
case "$out" in *"操作记录与恢复"*) ok "CLI history 只读兼容" ;; *) bad "CLI history 只读兼容" ;; esac
unset VPSDAZI_FIXTURE_DIR

# 1.3.1 CLI
out=$("${BIN[@]}" doctor)
case "$out" in *"自检（只读）"*"没有改动"*) ok "CLI doctor 只读自检" ;; *) bad "CLI doctor 只读自检" ;; esac
out=$("${BIN[@]}" rollback 2>&1)
case "$out" in *"没有可回退"*) ok "CLI rollback 无上一版说明" ;; *) bad "CLI rollback 无上一版说明" ;; esac
out=$(printf '' | "${BIN[@]}" uninstall 2>&1)
case "$out" in *"交互确认"*) ok "CLI uninstall 非交互拒绝" ;; *) bad "CLI uninstall 非交互拒绝" ;; esac
out=$("${BIN[@]}" toolbox search 晚上慢)
case "$out" in *tcpquality*|*netquality*) ok "搜索别名晚上慢命中三网" ;; *) bad "搜索别名晚上慢命中三网" ;; esac



echo ""
echo "test-toolbox：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
