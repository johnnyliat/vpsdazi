#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2181
# 桩函数与 D_* 字段由被测脚本间接消费，shellcheck 看不到调用点
# shellcheck disable=SC2034,SC2317,SC2013,SC2016,SC2059,SC2030,SC2031
# 工具箱测试：catalog 22 列 schema、官方入口登记表（latest 不锁版本）、
# tool_run 分发、官方入口原样运行、非 tty 拒绝。独立可运行，不真跑工具本身。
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
if [ "$rows" -eq 44 ]; then ok "catalog 共 44 个工具"; else bad "catalog 共 44 个工具（实际 $rows）"; fi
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
          firewall-check apt-diagnose overview failed-services listeners nat-ipv6 \
          dns-cert backup-local htop ncdu mtr iperf3 rsync vnstat; do
  if awk -F'\t' -v id="$id" '$1==id && $15=="internal" && $16=="enabled" {f=1} END{exit !f}' "$CATALOG"; then
    ok "enabled 内置：$id"
  else
    bad "enabled 内置：$id"
  fi
done
# 2.2.0 全部开放：除高风险隔离外无 reference/reviewed-closed 存量
if awk -F'\t' '!/^#/ && ($16=="reference" || $16=="reviewed-closed") {exit 1}' "$CATALOG"; then
  ok "无待验收关闭存量（reference/reviewed-closed 为空）"
else
  bad "无待验收关闭存量"
fi
for id in dd-reinstall kernel-change; do
  if awk -F'\t' -v id="$id" '$1==id && $16=="disabled" {f=1} END{exit !f}' "$CATALOG"; then
    ok "高风险隔离：$id"
  else
    bad "高风险隔离：$id"
  fi
done

# ---------- 官方入口登记表（5.1.0：latest 不锁版本、不加参数） ----------
# shellcheck source=/dev/null
. "$ROOT/core/toolbox.sh"
export VPSDAZI_HOME="$ROOT"
export CATALOG_FILE="$CATALOG"

# 每个 reviewed/restricted 外部工具必须登记官方入口：version=latest、
# sha256/env 留空（无锁定校验、无环境注入）、args 只许官方交互选择符。
for id in $(awk -F'\t' '!/^#/ && $15=="external" && ($16=="reviewed" || $16=="restricted"){print $1}' "$CATALOG"); do
  ver=$(tool_lock_field "$id" commit); sha=$(tool_lock_field "$id" sha256)
  envv=$(tool_lock_field "$id" env); args=$(tool_lock_field "$id" args)
  url=$(tool_lock_field "$id" path)
  if [ "$ver" = "latest" ] && [ -z "$sha" ] && [ -z "$envv" ]; then
    ok "官方最新版无锁定sha/env：$id"
  else
    bad "官方最新版无锁定sha/env：$id（ver=$ver sha=$sha env=$envv）"
  fi
  case "$args" in
    ''|-I|-N|-H) ok "无受限参数（只许官方选择符）：$id [$args]" ;;
    *) bad "无受限参数：$id [$args]" ;;
  esac
  case "$id" in
    docker)
      if [ "$(tool_lock_field docker repo)" = "docker" ]; then
        case "$(tool_lock_field docker impact)" in *UFW*) ok "官方入口登记：docker（官方apt源）" ;; *) bad "官方入口登记：docker impact" ;; esac
      else bad "官方入口登记：docker"; fi ;;
    nexttrace|speedtest|ecs|caddy|nezha|ddns|restic|rclone)
      nbin=$(awk -F'\t' -v id="$id" '!/^#/ && $1==id && $2=="binary" && ($10=="x86_64" || $10=="aarch64") {n++} END{print n+0}' "$ROOT/catalog/locks.tsv")
      if [ "$nbin" -eq 2 ]; then ok "官方入口登记双架构：$id"; else bad "官方入口登记双架构：$id（$nbin）"; fi ;;
    *)
      case "$url" in
        https://*) ok "官方入口登记 https：$id" ;;
        *) bad "官方入口登记 https：$id（$url）" ;;
      esac ;;
  esac
done
# 官方入口与参数逐项核对（IPQuality -I 交互、其余无参；入口按域名/路径片段核对）
case "$(tool_lock_field ipquality path)" in *Check.Place*) ipq_url=ok ;; *) ipq_url=bad ;; esac
[ "$(tool_lock_field ipquality args)" = "-I" ] && [ "$ipq_url" = ok ] \
  && ok "ipquality 官方交互入口 Check.Place -I" || bad "ipquality 官方交互入口 -I"
[ "$(tool_lock_field netquality args)" = "-N" ] && ok "netquality 官方交互入口 -N" || bad "netquality -N"
[ "$(tool_lock_field hardwarequality args)" = "-H" ] && ok "hardwarequality 官方交互入口 -H" || bad "hardwarequality -H"
case "$(tool_lock_field tcpquality path)" in *ibsgss/TcpQuality/main/runTcpQuality.sh) tq_url=ok ;; *) tq_url=bad ;; esac
[ -z "$(tool_lock_field tcpquality args)" ] && [ "$tq_url" = ok ] \
  && ok "tcpquality 官方 runTcpQuality.sh 无参" || bad "tcpquality 官方无参"
case "$(tool_lock_field nodequality path)" in *run.NodeQuality.com) nq_url=ok ;; *) nq_url=bad ;; esac
[ -z "$(tool_lock_field nodequality args)" ] && [ "$nq_url" = ok ] \
  && ok "nodequality 官方入口无参" || bad "nodequality 官方无参"
case "$(tool_lock_field xui path)" in *mhsanaei/3x-ui/master/install.sh) xui_url=ok ;; *) xui_url=bad ;; esac
[ -z "$(tool_lock_field xui args)" ] && [ "$xui_url" = ok ] \
  && ok "3x-ui 官方 install.sh 无参" || bad "3x-ui 官方无参"
case "$(tool_lock_field sui path)" in *alireza0/s-ui/master/install.sh) sui_url=ok ;; *) sui_url=bad ;; esac
[ -z "$(tool_lock_field sui args)" ] && [ "$sui_url" = ok ] \
  && ok "s-ui 官方 install.sh 无参" || bad "s-ui 官方无参"
case "$(tool_lock_field tcpfit path)" in *Kylin010/tcpfit/main/tcpfit.sh) tf_url=ok ;; *) tf_url=bad ;; esac
[ -z "$(tool_lock_field tcpfit args)" ] && [ "$tf_url" = ok ] \
  && ok "tcpfit 官方无参（去日志直跑）" || bad "tcpfit 官方无参"
for id in warp unlock-media yabs acme; do
  if [ -z "$(tool_lock_field "$id" args)" ]; then ok "$id 官方入口无参"; else bad "$id 官方入口无参"; fi
done
if grep -Eq -- '-p -y|-p -L|--no-rank-upload|--speedtest|-F -p|隐私模式' "$ROOT/catalog/locks.tsv" "$ROOT/catalog/tools.tsv"; then
  bad "目录无隐私/受限参数残留"
else
  ok "目录无隐私/受限参数残留"
fi
if grep -q 'tool_netquality_shim\|VPSDAZI_NT_SPIN\|retry-all-errors' "$ROOT/core/toolbox.sh"; then
  bad "无 netquality/nodequality shim 注入（官方原样）"
else
  ok "无 netquality/nodequality shim 注入（官方原样）"
fi
if grep -Eq 'tcpfit[^#]*\| *tee|tee[^#]*tcpfit' "$ROOT/core/toolbox.sh" "$ROOT/core/exec.sh"; then
  bad "tcpfit 无 tee 日志"
else
  ok "tcpfit 无 tee 日志"
fi
for id in warp unlock-media sui; do
  st=$(awk -F'\t' -v id="$id" '$1==id{print $16}' "$CATALOG")
  if [ "$st" = "restricted" ]; then ok "$id 单独确认 restricted"; else bad "$id 单独确认 restricted（实际 $st）"; fi
done
if [ "$(tool_lock_field warp repo)" = "gitlab.com/fscarmen/warp" ]; then ok "warp 官方源 GitLab fscarmen/warp"; else bad "warp 官方源 GitLab"; fi
case "$(tool_dep_spec ipquality)" in *jq:jq*bc:bc*nc:netcat-openbsd*dig:bind9-dnsutils*ip:iproute2*) ok "ipquality 依赖表 jq/curl/bc/netcat/bind9-dnsutils/iproute" ;; *) bad "ipquality 依赖表" ;; esac
case "$(tool_dep_spec hardwarequality)" in *fio:fio*) ok "hardwarequality 依赖含 fio（官方跑分）" ;; *) bad "hardwarequality 依赖 fio" ;; esac
case "$(tool_dep_spec netquality)" in *flock*) bad "netquality 依赖无 flock" ;; *) ok "netquality 依赖无 flock" ;; esac
for id in tcpquality nodequality tcpfit xui sui yabs; do
  if [ "$(tool_dep_spec "$id")" = "curl:curl" ]; then ok "$id 依赖只补 curl（官方自带处理）"; else bad "$id 依赖只补 curl（实际 $(tool_dep_spec "$id")）"; fi
done

# ---------- tool_run 分发（桩函数，不真执行） ----------
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
confirm_yes() { echo "confirm_yes:$1"; return 0; }
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
confirm_danger() { echo "confirm_danger:$1"; return 0; }
step_apt_base() { echo "STEP apt-base"; return 0; }
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2034,SC2329  # 测试桩：D_* 由 toolbox.sh 只读函数消费，函数间接调用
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
if [ "$rc" -eq 2 ]; then ok "docker 非tty拒绝返回 2"; else bad "docker 非tty拒绝返回 2（实际 $rc）"; fi
case "$out" in
  *"需要交互终端"*) ok "docker 非tty说明原因" ;;
  *) bad "docker 非tty说明原因" ;;
esac
# reference/reviewed-closed 分支仍须拒绝执行（合成目录验证，存量已无此状态）
REF_TMP=$(mktemp -d)
awk -F'\t' -v OFS='\t' '$1=="docker"{$16="reference"} $1=="caddy"{$16="reviewed-closed"} {print}' "$CATALOG" > "$REF_TMP/tools.tsv"
out=$(CATALOG_FILE="$REF_TMP/tools.tsv" tool_run docker </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "reference 返回 2"; else bad "reference 返回 2（实际 $rc）"; fi
case "$out" in
  *"未审候选"*) ok "reference 说明未审候选" ;;
  *) bad "reference 说明未审候选" ;;
esac
out=$(CATALOG_FILE="$REF_TMP/tools.tsv" tool_run caddy </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "reviewed-closed 返回 2"; else bad "reviewed-closed 返回 2（实际 $rc）"; fi
case "$out" in
  *"已审核但决定不开放执行"*) ok "reviewed-closed 说明不开放" ;;
  *) bad "reviewed-closed 说明不开放" ;;
esac
rm -rf "$REF_TMP"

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

# ---------- 官方入口原样运行（假 curl 给上游脚本，pty 里跑） ----------
TMP=$(mktemp -d "${TMPDIR:-/tmp}/vpsdazi-test-toolbox.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<FAKE
#!/usr/bin/env bash
# 假 curl：记录调用参数，把假上游脚本写到 -o 指定的文件
echo "CURL-ARGS:\$*" >> "$TMP/curl.log"
out=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s\n' '#!/usr/bin/env bash' 'echo "UPSTREAM-RAN args=[\$*]"' > "\$out"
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
# shellcheck disable=SC2329 # 测试桩间接调用
confirm_danger() { return 0; }
tool_run ipquality
echo "ADAPTER_RC=\$?"
EOF
chmod +x "$TMP/run-adapter.sh"
if command -v script >/dev/null 2>&1; then
  out=$(printf '\n' | script -qec "bash $TMP/run-adapter.sh" /dev/null 2>&1)
  case "$out" in
    *"UPSTREAM-RAN args=[-I]"*) ok "ipquality 官方入口原样运行只带 -I" ;;
    *) bad "ipquality 官方入口原样运行只带 -I" ;;
  esac
  case "$out" in
    *"-p"*|*"--no-rank"*) bad "ipquality 无隐私/受限参数注入" ;;
    *) ok "ipquality 无隐私/受限参数注入" ;;
  esac
  if grep -q 'Check.Place' "$TMP/curl.log"; then ok "ipquality 下载官方 Check.Place 入口"; else bad "ipquality 下载官方 Check.Place 入口"; fi
  case "$out" in
    *"ADAPTER_RC=0"*) ok "官方入口运行返回 0" ;;
    *) bad "官方入口运行返回 0" ;;
  esac
  case "$out" in
    *"按回车返回"*) ok "跑完停住等回车不闪退" ;;
    *) bad "跑完停住等回车不闪退" ;;
  esac
else
  echo "跳过：没有 script 命令，无法在 pty 里测官方入口运行"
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
# shellcheck disable=SC2329 # 测试桩间接调用
confirm_danger() { echo SHOULD-NOT-CONFIRM-INSTALL; return 0; }
tool_run xui
echo "XUI_RC=\$?"
EOF
out=$(bash "$TMP/run-xui.sh" </dev/null 2>&1)
case "$out" in
  *"已安装：状态检查摘要"*) ok "xui 已安装走检查不重装" ;;
  *) bad "xui 已安装走检查不重装" ;;
esac
case "$out" in
  *SHOULD-NOT-CONFIRM-INSTALL*) bad "xui 已安装不走安装确认" ;;
  *) ok "xui 已安装不走安装确认" ;;
esac
case "$out" in
  *"非交互终端，只打印不进菜单"*) ok "xui 非 tty 只读摘要不进菜单" ;;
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
# shellcheck disable=SC2329 # 测试桩间接调用
confirm_danger() { return 0; }
tool_run xui
echo "XUI_MENU_RC=\$?"
EOF
if command -v script >/dev/null 2>&1; then
  out=$(printf '6\n0\n\n' | script -qec "bash $TMP/run-xui-menu.sh" /dev/null 2>&1)
  case "$out" in
    *"原生管理命令不可用"*"退回搭子管理中心"*) ok "xui 原生缺失拒绝且不重装" ;;
    *) bad "xui 原生缺失拒绝且不重装" ;;
  esac
  if find "$TMP/state/backups" -path '*xui-*' -name 'x-ui.db' 2>/dev/null | grep -q .; then
    ok "xui 原生缺失菜单6备份可达"
  else
    bad "xui 原生缺失菜单6备份可达"
  fi
  case "$out" in
    *"== 3x-ui 管理中心 =="*) ok "xui 原生缺失进搭子管理中心" ;;
    *) bad "xui 原生缺失进搭子管理中心" ;;
  esac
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
            nodequality:04 yabs:04 ecs:04 ssh-key:05 fail2ban:05 xui:06 sui:06 docker:06 \
            swap-zram:07 tcpfit:07 warp:07 dns-cert:08 acme:08 ddns:08 backup-local:09 rsync:09 \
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
for name in "常用精选" "[1] 3x-ui" "[9] Speedtest CLI" "[10] acme.sh" \
            "[11] 系统状态与磁盘" "[12] 网络检测与测速" "[13] 整机与硬件测评" \
            "[14] SSH 与安全防护" "[15] 面板与应用安装" "[16] 内存与网络调优" \
            "[17] 域名与 TLS 证书" "[18] 备份与数据迁移" "[0] 返回首页"; do
  case "$out" in *"$name"*) ok "工具箱总览含：$name" ;; *) bad "工具箱总览含：$name" ;; esac
done
for gone in 三大类 第一类 第二类 第三类 子类 "a/b/c" "a 开机调优"; do
  case "$out" in *"$gone"*) bad "工具箱总览无旧分类词：$gone" ;; *) ok "工具箱总览无旧分类词：$gone" ;; esac
done

out=$("${BIN[@]}" toolbox 12)
case "$out" in *"NetQuality"*) ok "分类12列可执行 netquality" ;; *) bad "分类12列可执行 netquality" ;; esac
case "$out" in *IPQuality*|*TcpQuality*|*NextTrace*|*Speedtest*) bad "分类12常用不重复出现" ;; *) ok "分类12常用不重复出现" ;; esac
case "$out" in *vnStat*iperf3*) ok "分类12含 iperf3/vnStat" ;; *) bad "分类12含 iperf3/vnStat" ;; esac
case "$out" in *backtrace*|*AutoTrace*) bad "分类12不混排计划接入" ;; *) ok "分类12不混排计划接入" ;; esac
out=$("${BIN[@]}" toolbox 13)
case "$out" in *"整机与硬件测评"*"YABS"*"融合怪 ECS"*) ok "toolbox 13 列 YABS/ECS" ;; *) bad "toolbox 13 列 YABS/ECS" ;; esac
case "$out" in *NodeQuality*) bad "分类13常用不重复 NodeQuality" ;; *) ok "分类13常用不重复 NodeQuality" ;; esac
case "$out" in *HardwareQuality*) ok "分类13含 HardwareQuality" ;; *) bad "分类13含 HardwareQuality" ;; esac
out=$("${BIN[@]}" toolbox 15)
case "$out" in *"Caddy"*"Docker"*"哪吒监控"*) ok "分类15列 Docker/Caddy/哪吒" ;; *) bad "分类15列 Docker/Caddy/哪吒" ;; esac
case "$out" in *3x-ui*) bad "分类15常用不重复 3x-ui" ;; *) ok "分类15常用不重复 3x-ui" ;; esac
case "$out" in *s-ui*) ok "分类15含 s-ui" ;; *) bad "分类15含 s-ui" ;; esac
out=$("${BIN[@]}" toolbox 16)
case "$out" in *tcpfit*|*WARP*) bad "分类16常用不重复 tcpfit/WARP" ;; *) ok "分类16常用不重复 tcpfit/WARP" ;; esac
out=$("${BIN[@]}" toolbox 17)
case "$out" in *acme.sh*) bad "分类17常用不重复 acme.sh" ;; *) ok "分类17常用不重复 acme.sh" ;; esac
out=$("${BIN[@]}" toolbox candidates)
case "$out" in *dd-reinstall*kernel-change*高风险隔离*) ok "候选库只剩高风险隔离" ;; *) bad "候选库只剩高风险隔离" ;; esac
case "$out" in *yabs*|*unlock-media*|*warp*) bad "候选库不含已开放工具" ;; *) ok "候选库不含已开放工具" ;; esac
out=$("${BIN[@]}" toolbox 20)
case "$out" in *dd-reinstall*) bad "toolbox 20 只列计划接入" ;; *) ok "toolbox 20 只列计划接入" ;; esac
out=$("${BIN[@]}" toolbox 21)
case "$out" in *dd-reinstall*kernel-change*) ok "toolbox 21 高风险专区" ;; *) bad "toolbox 21 高风险专区" ;; esac

# 短版卡与详细卡
out=$("${BIN[@]}" toolbox tcpquality)
for needle in 干什么 何时用 影响 执行状态 开始提示 网络检测与测速; do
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
case "$out" in *tcpquality*单独确认*) ok "搜索三网带状态标注" ;; *) bad "搜索三网带状态标注" ;; esac
out=$("${BIN[@]}" toolbox search 硬盘满)
case "$out" in *ncdu*) ok "搜索硬盘满命中 ncdu" ;; *) bad "搜索硬盘满命中 ncdu" ;; esac

# 菜单数字路径由 bin 菜单层负责（常用直达运行、无说明卡）；此处只测 tool_run 分发
# SYSROOT 隔离模式下能力检查不因 CI 非 root 先拦 warp，才能测到非 tty 拒绝本身
out=$(VPSDAZI_SYSROOT="$TMP/sysroot" "${BIN[@]}" run warp </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "run warp 非tty拒绝"; else bad "run warp 非tty拒绝（实际 $rc）"; fi
case "$out" in *"不是交互终端"*) ok "run warp 非tty说明原因" ;; *) bad "run warp 非tty说明原因" ;; esac
# 新增开放工具非 tty 一律拒绝，不下载不执行
for nid in yabs ecs docker caddy nezha ddns restic rclone acme sui; do
  out=$(VPSDAZI_SYSROOT="$TMP/sysroot" "${BIN[@]}" run "$nid" </dev/null 2>&1); rc=$?
  if [ "$rc" -eq 2 ]; then ok "run $nid 非tty拒绝"; else bad "run $nid 非tty拒绝（实际 $rc）"; fi
  case "$out" in *"交互终端"*) ok "run $nid 非tty说明" ;; *) bad "run $nid 非tty说明" ;; esac
done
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
# 回归（2026-12-12 实测）：tool_cap_running 不能把自己/祖先命令行里的
# 工具名误判为同类在跑（vpsdazi run rsync 曾永远被禁止）；真有同类要检出；
# iperf3 服务端是对端不算冲突。speedtest 解包须 --no-same-owner（root 下
# tar 保留属主 uid 10000 会失败）；上游 Ctrl-C 不能连搭子一起杀（trap INT）。
if bash -c '. "$1/core/toolbox.sh"; tool_cap_running rsync' _ "$ROOT" rsync; then
  bad "同类检查不误判自己命令行"
else
  ok "同类检查不误判自己命令行"
fi
bash -c 'exec -a rsync sleep 5' &
_fake_rsync_pid=$!
sleep 1
if tool_cap_running rsync; then ok "同类检查检出真在跑的 rsync"; else bad "同类检查检出真在跑的 rsync"; fi
kill "$_fake_rsync_pid" 2>/dev/null || true
bash -c 'exec -a "iperf3 -s -p 15201" sleep 5' &
_fake_iperf_pid=$!
sleep 1
if tool_cap_running iperf3; then bad "iperf3 服务端不算同类冲突"; else ok "iperf3 服务端不算同类冲突"; fi
kill "$_fake_iperf_pid" 2>/dev/null || true
check "speedtest 解包 --no-same-owner" grep -q 'tar --no-same-owner' "$ROOT/core/toolbox.sh"
check "上游运行父进程捕获 INT" grep -q "trap ':' INT" "$ROOT/core/toolbox.sh"
# 桩：root、资源充足、同类未在跑；逐项改字段测禁止路径
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_cap_uid() { echo 0; }
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_cap_running() { return 1; }
D_ARCH="x86_64"; D_MEM_AVAIL_MB="4096"; D_DISK_FREE_GB="20"; D_DISK_USED_PCT="20"
D_APT_BUSY="no"; D_PROTECT_MODE="no"; D_HAS_3XUI="no"; D_HAS_DOCKER="no"; D_HAS_NGINX="no"
out=$(VPSDAZI_VERBOSE=1 tool_capability_check overview </dev/null 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "能力检查只读工具放行"; else bad "能力检查只读工具放行（实际 $rc）"; fi
case "$out" in *"运行前检查"*"恢复路径"*) ok "能力检查打印检查与恢复路径" ;; *) bad "能力检查打印检查与恢复路径" ;; esac

D_ARCH="riscv64"
out=$(tool_capability_check nodequality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "能力检查架构未测提示继续"; else bad "能力检查架构未测提示继续（实际 $rc）"; fi
case "$out" in *"未实测继续尝试"*) ok "架构提示说明原因" ;; *) bad "架构提示说明原因" ;; esac
D_ARCH="x86_64"

# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_cap_uid() { echo 1000; }
out=$(tool_capability_check tcpquality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "能力检查非 root 禁止需 root 工具"; else bad "能力检查非 root 禁止需 root 工具（实际 $rc）"; fi
case "$out" in *"需要 root"*) ok "非 root 禁止说明原因" ;; *) bad "非 root 禁止说明原因" ;; esac
tool_cap_uid() { echo 0; }

D_MEM_AVAIL_MB="128"
out=$(tool_capability_check nodequality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "能力检查内存低提示继续"; else bad "能力检查内存低提示继续（实际 $rc）"; fi
D_MEM_AVAIL_MB="4096"; D_DISK_FREE_GB="0"
out=$(tool_capability_check tcpquality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "能力检查磁盘低提示继续"; else bad "能力检查磁盘低提示继续（实际 $rc）"; fi
D_DISK_FREE_GB="20"; D_APT_BUSY="yes"
out=$(tool_capability_check apt-base </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "能力检查 apt 占用禁止"; else bad "能力检查 apt 占用禁止（实际 $rc）"; fi
D_APT_BUSY="no"
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_cap_running() { return 0; }
out=$(tool_capability_check nodequality </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "能力检查同类在跑禁止"; else bad "能力检查同类在跑禁止（实际 $rc）"; fi
tool_cap_running() { return 1; }

# NodeQuality 降级标签 + 单独危险确认：拒绝则取消，放行才继续
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
tool_is_tty() { return 0; }
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
confirm_danger() { echo "DANGER-CONFIRM:$1"; return 1; }
out=$(tool_capability_check nodequality 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "NodeQuality 能力检查只提示不重复确认（危险确认在执行层）"; else bad "NodeQuality 能力检查（实际 $rc）"; fi
case "$out" in *"会下载后续内容"*) ok "NodeQuality 提醒文案" ;; *) bad "NodeQuality 提醒文案" ;; esac
if grep -q '重要业务机先快照' "$ROOT/core/toolbox.sh"; then ok "NodeQuality 执行层单独危险确认文案"; else bad "NodeQuality 单独危险确认"; fi
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
confirm_danger() { return 0; }
out=$(tool_capability_check nodequality 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "NodeQuality 能力检查放行到执行层确认"; else bad "NodeQuality 能力检查放行（实际 $rc）"; fi
# 已有业务冲突只提示不重复确认（确认只在执行层一次）
D_PROTECT_MODE="yes"
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329  # 测试桩：覆盖同名函数供 toolbox.sh 间接调用，静态分析看不到调用点
confirm_danger() { return 1; }
out=$(tool_capability_check bbr 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "已有业务冲突只提示不重复确认"; else bad "已有业务冲突只提示不重复确认（实际 $rc）"; fi
case "$out" in *"已有业务"*) ok "已有业务冲突说明" ;; *) bad "已有业务冲突说明" ;; esac
D_PROTECT_MODE="no"
# shellcheck disable=SC2329 # 测试桩间接调用
tool_is_tty() { [ -t 0 ] && [ -t 1 ]; }
confirm_yes() { echo "confirm_yes:$1"; return 0; }
# shellcheck disable=SC2329 # 测试桩间接调用
confirm_danger() { echo "confirm_danger:$1"; return 0; }

# ---------- 任务向导 25-27 与 NodeQuality 卡片 ----------
export VPSDAZI_FIXTURE_DIR="$ROOT/tests/fixtures/debian13-new"
export VPSDAZI_STATE_DIR="$TMP/wizard-state"
mkdir -p "$VPSDAZI_STATE_DIR"
out=$("${BIN[@]}" toolbox)
for needle in "[11] 系统状态与磁盘" "[18] 备份与数据迁移" "常用精选" "[10] acme.sh"; do
  case "$out" in *"$needle"*) ok "工具箱总览含：$needle" ;; *) bad "工具箱总览含：$needle" ;; esac
done
out=$("${BIN[@]}" toolbox nodequality)
case "$out" in *"官方入口（run.NodeQuality.com）"*"官方最新版，运行前单独确认"*) ok "NodeQuality 短版卡官方入口" ;; *) bad "NodeQuality 短版卡官方入口" ;; esac
case "$out" in *"完整审核可执行"*|*锁定*) bad "NodeQuality 短版卡无完整审核/锁定旧口径" ;; *) ok "NodeQuality 短版卡无完整审核/锁定旧口径" ;; esac
out=$("${BIN[@]}" toolbox detail nodequality)
case "$out" in *"运行前单独危险确认"*"二次下载：有，官方入口无参原样运行"*) ok "NodeQuality 详细卡官方无参" ;; *) bad "NodeQuality 详细卡官方无参" ;; esac
case "$out" in *"完整审核可执行"*|*锁定*|*未完整审核*) bad "NodeQuality 详细卡无旧审核口径" ;; *) ok "NodeQuality 详细卡无旧审核口径" ;; esac

# 向导逐步跳过（管道回车跳过每步，不执行工具）
out=$(printf '\n\n\n\n' | "${BIN[@]}" wizard new)
case "$out" in *"新机验收"*"已跳过这一步"*"向导走完"*) ok "新机验收向导可逐步跳过" ;; *) bad "新机验收向导可逐步跳过" ;; esac
out=$(printf 'q\n' | "${BIN[@]}" wizard network)
case "$out" in *"网络排查"*"向导结束"*) ok "网络排查向导可中途结束" ;; *) bad "网络排查向导可中途结束" ;; esac
# 向导执行只读步（状态），其余跳过
out=$(printf 'y\n\n\n\n' | "${BIN[@]}" wizard new)
case "$out" in *"本机概览（只读）"*) ok "新机验收向导执行只读状态步" ;; *) bad "新机验收向导执行只读状态步" ;; esac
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
  case "$out" in *"系统状态与磁盘"*) ok "诊断 $sym 用九分类措辞" ;; *) bad "诊断 $sym 用九分类措辞" ;; esac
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
fav_order=$(printf '%s\n' "$out" | sed -n 's/^  \[[1-5]\] \([^ ]*\).*/\1/p' | head -5 | paste -sd, -)
if [ "$fav_order" = "3x-ui,IPQuality,TcpQuality,NodeQuality,tcpfit" ]; then
  ok "常用固定顺序 xui/ipquality/tcpquality/nodequality/tcpfit"
else
  bad "常用固定顺序（实际 $fav_order）"
fi
# 首选置顶 + 更多选择（分类3 tcpquality 首选，netquality 次之）
out=$(CATALOG_FILE="$CATALOG" VPSDAZI_HOME="$ROOT" bash -c '. "$1/core/ui.sh"; ui_category_tool_ids 03' _ "$ROOT" | paste -sd, -)
case "$out" in "tcpquality,netquality,"*) ok "分类首选置顶其余更多选择（生产 menu_render_group 同源排序）" ;; *) bad "分类首选置顶其余更多选择（实际 $out）" ;; esac
if grep -q 'menu_render_group()' bin/vpsdazi && ! grep -q 'ui_toolbox_group' core/ui.sh; then ok "分类页唯一生产渲染入口"; else bad "分类页唯一生产渲染入口"; fi
# 稳定排序不依赖 TSV 行序：打乱 catalog 行，类内顺序不变
grep '^#' "$CATALOG" > "$TMP/shuffled.tsv"
grep -v '^#' "$CATALOG" | sort -r >> "$TMP/shuffled.tsv"
ids_orig=$(CATALOG_FILE="$CATALOG" VPSDAZI_HOME="$ROOT" bash -c '. "$1/core/ui.sh"; ui_category_tool_ids 3' _ "$ROOT" | paste -sd, -)
ids_shuf=$(CATALOG_FILE="$TMP/shuffled.tsv" VPSDAZI_HOME="$ROOT" bash -c '. "$1/core/ui.sh"; ui_category_tool_ids 3' _ "$ROOT" | paste -sd, -)
if [ "$ids_orig" = "tcpquality,netquality,mtr,vnstat,iperf3,nexttrace,nat-ipv6,speedtest" ] && [ "$ids_shuf" = "$ids_orig" ]; then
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
case "$out" in *"1 IPQuality（ipquality）"*) ok "搜索精确ID置顶" ;; *) bad "搜索精确ID置顶" ;; esac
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
case "$out" in *"[11] 系统状态与磁盘"*"[18] 备份与数据迁移"*) ok "窄终端工具箱编号齐全" ;; *) bad "窄终端工具箱编号齐全" ;; esac
out=$(COLUMNS=40 "${BIN[@]}" toolbox tcpquality)
case "$out" in *"干什么："*"何时用："*"影响："*) ok "窄终端卡片三问齐全" ;; *) bad "窄终端卡片三问齐全" ;; esac
# 跑完不做无意义总结（只读 overview 真跑）
out=$("${BIN[@]}" run overview)
case "$out" in *"中文总结"*|*"检测了什么："*) bad "跑完无无意义总结" ;; *) ok "跑完无无意义总结" ;; esac
unset VPSDAZI_FIXTURE_DIR VPSDAZI_STATE_DIR

# 操作记录菜单入口已随首页改版移除，不在此测 bin 菜单层
# 2.0.0 CLI
out=$("${BIN[@]}" doctor)
case "$out" in *"自检（只读）"*"没有改动"*) ok "CLI doctor 只读自检" ;; *) bad "CLI doctor 只读自检" ;; esac
out=$("${BIN[@]}" rollback 2>&1)
case "$out" in *"不是安装版"*"没有上一版本可回滚"*) ok "CLI rollback 源码运行说明" ;; *) bad "CLI rollback 源码运行说明（$out）" ;; esac
out=$(printf '' | "${BIN[@]}" uninstall 2>&1)
case "$out" in *"不是安装版"*|*"交互终端"*) ok "CLI uninstall 非交互拒绝" ;; *) bad "CLI uninstall 非交互拒绝" ;; esac
out=$("${BIN[@]}" toolbox search 晚上慢)
case "$out" in *tcpquality*|*netquality*) ok "搜索别名晚上慢命中三网" ;; *) bad "搜索别名晚上慢命中三网" ;; esac



# ---------- 依赖静默补齐 / 原生 x-ui / 上游 /dev/tty 与退出码 ----------
# 依赖：假 apt-get 记录参数，缺 jq/bc/nc 时静默 -y -qq 装对应包，不读 stdin 确认
mkdir -p "$TMP/depbin"
cat > "$TMP/depbin/apt-get" <<EOF
#!/usr/bin/env bash
echo "APT:\$* DEBIAN_FRONTEND=\$DEBIAN_FRONTEND" >> "$TMP/apt.log"
case "\$*" in *install*) touch "$TMP/dep-installed" ;; esac
EOF
chmod +x "$TMP/depbin/apt-get"
cat > "$TMP/depbin/sudo" <<'EOS'
#!/usr/bin/env bash
exec "$@"
EOS
chmod +x "$TMP/depbin/sudo"
cat > "$TMP/run-deps.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT" CATALOG_FILE="$CATALOG" VPSDAZI_TEST_MODE=0 VPSDAZI_STATE_DIR="$TMP/dep-state"
export PATH="$TMP/depbin:\$PATH"
. "$ROOT/core/toolbox.sh"
tool_cap_uid() { echo 0; }
tool_dep_present() { case "\$1" in jq|bc|nc) [ -f "$TMP/dep-installed" ] ;; *) return 0 ;; esac; }
tool_ensure_deps ipquality
echo "DEPS_RC=\$?"
EOF
if command -v script >/dev/null 2>&1; then
out=$(printf '\n' | script -qec "bash $TMP/run-deps.sh" /dev/null 2>&1)
case "$out" in *"依赖已补齐"*"DEPS_RC=0"*) ok "缺依赖自动补齐成功（回车不取消）" ;; *) bad "缺依赖自动补齐成功（回车不取消）" ;; esac
case "$out" in *"安装这些依赖及其必要依赖"*) bad "缺依赖不再弹 y 确认" ;; *) ok "缺依赖不再弹 y 确认" ;; esac
if grep -q 'DPkg::Lock::Timeout=60' "$TMP/apt.log" \
   && grep -q 'APT::Update::Error-Mode=any update' "$TMP/apt.log" \
   && grep -Eq 'install --no-remove --no-install-recommends -y .*jq.*bc.*netcat-openbsd' "$TMP/apt.log" \
   && grep -q 'DEBIAN_FRONTEND=noninteractive' "$TMP/apt.log"; then
  ok "apt 自动安装 --no-remove noninteractive"
else
  bad "apt 自动安装 --no-remove noninteractive"
fi
else
  echo "跳过：没有 script 命令，无法在 pty 里测缺依赖补齐（Integration 容器应由 bsdextrautils/util-linux 提供）"
fi

if command -v script >/dev/null 2>&1; then
  # 上游成功路径：假 curl 给校验对得上的脚本，脚本从 /dev/tty 读输入、退出 7，
  # 搭子捕获退出码、总结并停住等回车（喂上游输入 + 回车）
  printf '#!/usr/bin/env bash\nIFS= read -r line; echo "UPSTREAM-GOT:$line args=[$*]"; exit 7\n' > "$TMP/fake-upstream.sh"
  cp "$ROOT/catalog/locks.tsv" "$TMP/locks-fake.tsv"
  cat > "$TMP/bin/curl-ok" <<EOF
#!/usr/bin/env bash
out=""
while [ "\$#" -gt 0 ]; do case "\$1" in -o) out="\$2"; shift 2 ;; *) shift ;; esac; done
cp "$TMP/fake-upstream.sh" "\$out"
EOF
  chmod +x "$TMP/bin/curl-ok"
  mkdir -p "$TMP/okbin"; cp "$TMP/bin/curl-ok" "$TMP/okbin/curl"
  cat > "$TMP/run-upstream.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT" CATALOG_FILE="$CATALOG" LOCKS_FILE="$TMP/locks-fake.tsv"
export PATH="$TMP/okbin:\$PATH"
. "$ROOT/core/toolbox.sh"
confirm_yes() { return 0; }
# shellcheck disable=SC2329 # 测试桩间接调用
confirm_danger() { return 0; }
tool_run ipquality
echo "UPSTREAM_RC=\$?"
EOF
  out=$(printf 'hello-tty\n\n' | script -qec "bash $TMP/run-upstream.sh" /dev/null 2>&1)
  case "$out" in *"UPSTREAM-GOT:hello-tty args=[-I]"*) ok "上游原生交互读到终端输入且只带-I" ;; *) bad "上游原生交互读到终端输入且只带-I" ;; esac
  case "$out" in *"UPSTREAM_RC=7"*) ok "上游退出码7被捕获不闪退" ;; *) bad "上游退出码7被捕获不闪退" ;; esac
  case "$out" in *"已结束，退出码 7"*"按回车返回"*) ok "上游跑完报退出码并停住回车" ;; *) bad "上游跑完报退出码并停住回车" ;; esac
  case "$out" in *"中文总结"*) bad "上游跑完无无意义总结" ;; *) ok "上游跑完无无意义总结" ;; esac

  # xui 已装：直接进原生菜单（假 /usr/bin/x-ui 读终端输入），不进搭子管理中心
  mkdir -p "$TMP/sysroot-native/usr/local/x-ui" "$TMP/sysroot-native/etc/x-ui" "$TMP/sysroot-native/usr/bin"
  printf 'fake-db' > "$TMP/sysroot-native/etc/x-ui/x-ui.db"
  cat > "$TMP/sysroot-native/usr/bin/x-ui" <<'FAKE'
#!/usr/bin/env bash
IFS= read -r line; echo "NATIVE-XUI-MENU:$line"; exit 0
FAKE
  chmod +x "$TMP/sysroot-native/usr/bin/x-ui"
  cat > "$TMP/run-xui-native.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT" CATALOG_FILE="$CATALOG" VPSDAZI_TEST_MODE=1
export VPSDAZI_SYSROOT="$TMP/sysroot-native" VPSDAZI_STATE_DIR="$TMP/state"
. "$ROOT/core/toolbox.sh"
tool_run xui
echo "XUI_NATIVE_RC=\$?"
EOF
  out=$(printf '\nnative-choice\n\n' | script -qec "bash $TMP/run-xui-native.sh" /dev/null 2>&1)
  case "$out" in *"搭子管理中心（备份菜单 6"*"NATIVE-XUI-MENU:native-choice"*) ok "xui已装回车进原生菜单" ;; *) bad "xui已装回车进原生菜单" ;; esac
  case "$out" in *"== 3x-ui 管理中心 =="*) bad "xui已装回车不进搭子管理中心" ;; *) ok "xui已装回车不进搭子管理中心" ;; esac
  case "$out" in *"XUI_NATIVE_RC=0"*) ok "xui原生菜单退出码捕获" ;; *) bad "xui原生菜单退出码捕获" ;; esac

  # xui 未装：官方安装（桩）装完直接进原生菜单
  mkdir -p "$TMP/sysroot-fresh"
  cat > "$TMP/run-xui-fresh.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT" CATALOG_FILE="$CATALOG" VPSDAZI_TEST_MODE=1
export VPSDAZI_SYSROOT="$TMP/sysroot-fresh" VPSDAZI_STATE_DIR="$TMP/state"
. "$ROOT/core/toolbox.sh"
tool_run_external() { echo "OFFICIAL-INSTALL:\$1"
  mkdir -p "$TMP/sysroot-fresh/usr/local/x-ui" "$TMP/sysroot-fresh/usr/bin"
  printf '#!/usr/bin/env bash\necho NATIVE-AFTER-INSTALL\n' > "$TMP/sysroot-fresh/usr/bin/x-ui"
  chmod +x "$TMP/sysroot-fresh/usr/bin/x-ui"; return 0; }
tool_run xui
echo "XUI_FRESH_RC=\$?"
EOF
  out=$(printf '\n' | script -qec "bash $TMP/run-xui-fresh.sh" /dev/null 2>&1)
  case "$out" in *"OFFICIAL-INSTALL:xui"*) ok "xui未装走官方安装" ;; *) bad "xui未装走官方安装" ;; esac
  case "$out" in *"NATIVE-AFTER-INSTALL"*"XUI_FRESH_RC=0"*) ok "xui装完进原生菜单" ;; *) bad "xui装完进原生菜单" ;; esac
  # 每个展示的脚本类工具实际启动一遍：假上游回显参数，逐个 tool_run
  printf '#!/usr/bin/env bash\necho "STARTED:args=[$*]"\n' > "$TMP/fake-start.sh"
  cp "$ROOT/catalog/locks.tsv" "$TMP/locks-start.tsv"
  mkdir -p "$TMP/startbin"
  cat > "$TMP/startbin/curl" <<EOF
#!/usr/bin/env bash
out=""
while [ "\$#" -gt 0 ]; do case "\$1" in -o) out="\$2"; shift 2 ;; *) shift ;; esac; done
cp "$TMP/fake-start.sh" "\$out"
EOF
  chmod +x "$TMP/startbin/curl"
  for tid in ipquality tcpquality nodequality tcpfit netquality hardwarequality warp unlock-media yabs sui; do
    cat > "$TMP/run-start.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT" CATALOG_FILE="$CATALOG" LOCKS_FILE="$TMP/locks-start.tsv" VPSDAZI_TEST_MODE=1
export PATH="$TMP/startbin:\$PATH"
. "$ROOT/core/toolbox.sh"
confirm_yes() { return 0; }
# shellcheck disable=SC2329 # 测试桩间接调用
confirm_danger() { return 0; }
tool_cap_uid() { echo 0; }
D_ARCH="x86_64"; D_MEM_AVAIL_MB="8192"; D_DISK_FREE_GB="50"; D_DISK_USED_PCT="10"
tool_run $tid
echo "START_RC=\$?"
EOF
    out=$(printf '\n' | script -qec "bash $TMP/run-start.sh" /dev/null 2>&1)
    case "$tid" in
      ipquality) want_args='-I' ;; netquality) want_args='-N' ;; hardwarequality) want_args='-H' ;; *) want_args='' ;;
    esac
    if [ "$tid" = sui ]; then want_rc=1; else want_rc=0; fi
    case "$out" in *"STARTED:args=[$want_args]"*"START_RC=$want_rc"*) ok "实际启动官方参数：$tid [$want_args]" ;; *) bad "实际启动官方参数：$tid [$want_args]" ;; esac
  done
  # 危险确认取消：受限脚本/归档工具确认不过，绝不下载启动
  for tid in warp yabs ecs; do
    cat > "$TMP/run-cancel.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT" CATALOG_FILE="$CATALOG" LOCKS_FILE="$TMP/locks-start.tsv" VPSDAZI_TEST_MODE=1
export PATH="$TMP/startbin:\$PATH"
. "$ROOT/core/toolbox.sh"
confirm_yes() { return 0; }
# shellcheck disable=SC2329 # 测试桩间接调用
confirm_danger() { echo "DANGER-CONFIRM:\$1"; return 1; }
tool_cap_uid() { echo 0; }
D_ARCH="x86_64"; D_MEM_AVAIL_MB="8192"; D_DISK_FREE_GB="50"; D_DISK_USED_PCT="10"
tool_run $tid
echo "CANCEL_RC=\$?"
EOF
    out=$(printf '\n' | script -qec "bash $TMP/run-cancel.sh" /dev/null 2>&1)
    case "$out" in *"DANGER-CONFIRM:"*"已取消"*"CANCEL_RC=2"*) ok "危险确认取消：$tid" ;; *) bad "危险确认取消：$tid" ;; esac
    case "$out" in *STARTED:*) bad "危险确认取消绝不启动：$tid" ;; *) ok "危险确认取消绝不启动：$tid" ;; esac
  done
  # 二进制工具实际启动：nexttrace 假资产 + speedtest 假 tar 包（官方最新版无 sha 校验）
  printf '#!/usr/bin/env bash\necho "STARTED:nexttrace $*"\n' > "$TMP/fake-nexttrace"
  mkdir -p "$TMP/stpkg"; printf '#!/usr/bin/env bash\necho "STARTED:speedtest $*"\n' > "$TMP/stpkg/speedtest"
  chmod +x "$TMP/stpkg/speedtest"; tar -czf "$TMP/fake-speedtest.tgz" -C "$TMP/stpkg" speedtest
  cp "$ROOT/catalog/locks.tsv" "$TMP/locks-bin.tsv"
  for tid in nexttrace speedtest; do
    if [ "$tid" = "nexttrace" ]; then asset="$TMP/fake-nexttrace"; feed='example.com\n\n'; else asset="$TMP/fake-speedtest.tgz"; feed='y\n\n'; fi
    mkdir -p "$TMP/binbin"
    cat > "$TMP/binbin/curl" <<EOF
#!/usr/bin/env bash
out=""
while [ "\$#" -gt 0 ]; do case "\$1" in -o) out="\$2"; shift 2 ;; *) shift ;; esac; done
cp "$asset" "\$out"
EOF
    chmod +x "$TMP/binbin/curl"
    cat > "$TMP/run-bin.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT" CATALOG_FILE="$CATALOG" LOCKS_FILE="$TMP/locks-bin.tsv" VPSDAZI_TEST_MODE=1
export PATH="$TMP/binbin:\$PATH"
. "$ROOT/core/toolbox.sh"
# shellcheck disable=SC2329 # 测试桩间接调用
confirm_danger() { return 0; }
tool_cap_uid() { echo 0; }
D_ARCH="x86_64"; D_MEM_AVAIL_MB="8192"; D_DISK_FREE_GB="50"; D_DISK_USED_PCT="10"
tool_run $tid
echo "BIN_RC=\$?"
EOF
    out=$(printf "$feed" | script -qec "bash $TMP/run-bin.sh" /dev/null 2>&1)
    case "$out" in *"STARTED:$tid"*"BIN_RC=0"*) ok "实际启动：$tid" ;; *) bad "实际启动：$tid" ;; esac
  done
  # 发行版包工具实际启动：假命令在 PATH，pty 里逐个 tool_run
  mkdir -p "$TMP/pkgbin"
  for c in htop ncdu mtr iperf3 vnstat rsync; do
    printf '#!/usr/bin/env bash\necho "STARTED:%s $*"\n' "$c" > "$TMP/pkgbin/$c"; chmod +x "$TMP/pkgbin/$c"
  done
  cat > "$TMP/run-pkg.sh" <<EOF
#!/usr/bin/env bash
set -u
export VPSDAZI_HOME="$ROOT" CATALOG_FILE="$CATALOG" VPSDAZI_TEST_MODE=1
export PATH="$TMP/pkgbin:\$PATH"
. "$ROOT/core/toolbox.sh"
D_ARCH="x86_64"; D_MEM_AVAIL_MB="8192"; D_DISK_FREE_GB="50"; D_DISK_USED_PCT="10"
tool_run htop; tool_run ncdu; tool_run mtr example.com
tool_run iperf3 -c 127.0.0.1; tool_run vnstat; tool_run rsync -av /tmp/ /tmp/
echo PKG_DONE
EOF
  out=$(printf '\n\n\n\n\n\n' | script -qec "bash $TMP/run-pkg.sh" /dev/null 2>&1)
  for c in htop ncdu mtr iperf3 vnstat rsync; do
    case "$out" in *"STARTED:$c"*) ok "实际启动：$c" ;; *) bad "实际启动：$c" ;; esac
  done
else
  echo "跳过：没有 script 命令，无法在 pty 里测上游交互/原生 x-ui"
fi
# 内置只读工具实际启动（非 tty 可跑）
for tid in overview firewall-check listeners failed-services apt-diagnose backup-local nat-ipv6; do
  out=$(tool_run "$tid" </dev/null 2>&1); rc=$?
  if [ "$rc" -eq 0 ]; then ok "实际启动只读：$tid"; else bad "实际启动只读：$tid（rc=$rc）"; fi
done


# ---------- P1 acme 假成功 / 只读先显示后问装包 ----------
ACME_TMP=$(mktemp -d "${TMPDIR:-/tmp}/vpsdazi-acme-test.XXXXXX")
mkdir -p "$ACME_TMP/sysroot/root/.acme.sh" "$ACME_TMP/sysroot/etc/ssl"
cat > "$ACME_TMP/sysroot/root/.acme.sh/acme.sh" <<'FAKEACME'
#!/bin/sh
for a in "$@"; do
  case "$a" in
    --renew-all) echo "renew failed"; exit 1 ;;
    --install-cert) echo "install failed"; exit 1 ;;
    --issue) echo "issued"; exit 0 ;;
    --list) echo "cert list"; exit 0 ;;
  esac
done
exit 0
FAKEACME
chmod +x "$ACME_TMP/sysroot/root/.acme.sh/acme.sh"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_is_tty() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  id() { echo 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  systemctl() { return 1; }
  VPSDAZI_SYSROOT="$ACME_TMP/sysroot" tool_acme 2>&1 <<'INPUT'
3
1
example.com

1
0
INPUT
)
case "$out" in *"续期没有全部成功"*) ok "P1 acme 续期失败不报完成" ;; *) bad "P1 acme 续期失败不报完成" ;; esac
case "$out" in *"部署到 $ACME_TMP/sysroot/etc/ssl/example.com 失败"*) ok "P1 acme 部署失败分开报告" ;; *) bad "P1 acme 部署失败分开报告（$out）" ;; esac
case "$out" in *"证书已签发并部署"*) bad "P1 acme 部署失败不报已部署" ;; *) ok "P1 acme 部署失败不报已部署" ;; esac
rm -rf "$ACME_TMP"
# 只读缺 ss：先显示、回车不装
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_is_tty() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_cap_uid() { echo 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_ensure_deps() { echo "DEPS_INSTALL_CALLED"; return 0; }
  # shellcheck disable=SC2123 # 子 shell 里故意清空 PATH 模拟缺 ss
  PATH="/nonexistent-vpsdazi"
  printf '\n' | tool_readonly_offer_ss listeners
  type tool_readonly_offer_ss >/dev/null && echo OFFER_HELPER_OK
)
case "$out" in *"上面是已有信息"*"不装包"*"OFFER_HELPER_OK"*) ok "P2 只读先显示后问装包 helper" ;; *) bad "P2 只读先显示后问装包 helper" ;; esac
if grep -q "自动补 iproute2，选了就能看全" "$ROOT/core/toolbox.sh"; then bad "P2 只读不再先自动装包"; else ok "P2 只读不再先自动装包"; fi

# 第二批：ddns 后台服务/acme 首次确认与泛域名提示
if grep -q -- '-s install' "$ROOT/core/toolbox.sh" && grep -q '断开 SSH 就会停' "$ROOT/core/toolbox.sh" && grep -q 'ssh -L 9876' "$ROOT/core/toolbox.sh"; then ok "ddns后台服务与前台提示隧道"; else bad "ddns后台服务与前台提示隧道"; fi
if grep -q '首次使用 acme.sh' "$ROOT/core/toolbox.sh" && grep -q '泛域名必须选 Cloudflare DNS' "$ROOT/core/toolbox.sh"; then ok "acme首次确认与泛域名提示"; else bad "acme首次确认与泛域名提示"; fi


# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2015,SC2181,SC2329 # 子 shell 内定义的桩函数由 tool_args_confirm 间接调用
# --- 3.0.1 回归 ---
out=$(printf 'y\n' | { confirm_yes() { return 0; }; confirm_danger() { return 0; }; tool_require_fn() { return 0; }; tool_args_confirm restic "$(printf 'forget\t--keep-daily 7 *')" forget prune; printf '%s|' "${TOOL_USER_ARGS[@]}"; })
case "$out" in *"forget|--keep-daily|7|*|"*) ok "参数Tab归一+通配不展开" ;; *) bad "参数Tab归一+通配不展开" ;; esac
if grep -q 'AUTO_UPGRADE=0' "$ROOT/core/toolbox.sh" && ! grep -qE 'acme.sh --upgrade|"--upgrade"' "$ROOT/core/toolbox.sh"; then ok "acme关自动升级不用--upgrade"; else bad "acme关自动升级不用--upgrade"; fi
if grep -q '已安装.*不重复下载覆盖' "$ROOT/core/toolbox.sh"; then ok "nezha/ddns已存在跳过install"; else bad "nezha/ddns已存在跳过install"; fi


# shellcheck disable=SC2015,SC2181
# --- 第二/四批 ---
if grep -q 'retry-all-errors\|tool_netquality_shim\|VPSDAZI_NT_SPIN' "$ROOT/core/toolbox.sh"; then bad "无curl/netquality shim注入"; else ok "无curl/netquality shim注入（官方原样）"; fi
if grep -q '官方最推荐命令原样' "$ROOT/core/toolbox.sh"; then ok "官方命令原样口径在源码"; else bad "官方命令原样口径"; fi
if grep -q 'stat 掩码判定' "$ROOT/core/toolbox.sh"; then ok "xui权限stat掩码"; else bad "xui权限stat掩码"; fi
if grep -q '有界轮询等 active' "$ROOT/core/toolbox.sh"; then ok "xui恢复有界轮询"; else bad "xui恢复有界轮询"; fi
if tool_release_gate dd-reinstall; then bad "disabled工具门禁拒绝"; else ok "disabled工具门禁拒绝"; fi
if tool_release_gate no-such-tool-xyz; then bad "未知工具门禁拒绝"; else ok "未知工具门禁拒绝"; fi
if tool_release_gate xui; then ok "已开放工具不封禁"; else bad "已开放工具不封禁"; fi
if grep -q 'masked' "$ROOT/core/toolbox.sh" && grep -q '9876 端口已被占用' "$ROOT/core/toolbox.sh"; then ok "ddns mask/9876出口"; else bad "ddns mask/9876出口"; fi


# --- 4.0.0 深挖回归 ---
if grep -q 'tool_unit_execstart_path' "$ROOT/core/toolbox.sh" && ! grep -q "ExecStart=\.\*/usr/local/bin" "$ROOT/core/toolbox.sh"; then ok "ExecStart用systemctl show精确解析"; else bad "ExecStart用systemctl show精确解析"; fi
if grep -q '现有容器不继承新日志' "$ROOT/core/toolbox.sh" && grep -q '现在重启 Docker' "$ROOT/core/toolbox.sh"; then ok "daemon.json重启确认+容器说明"; else bad "daemon.json重启确认+容器说明"; fi
if grep -q 'IP 端口' "$ROOT/core/toolbox.sh"; then ok "iperf空格分隔地址"; else bad "iperf空格分隔地址"; fi
if grep -q 'vnstat 刚启用时历史为空' "$ROOT/core/toolbox.sh"; then ok "vnstat首次提示"; else bad "vnstat首次提示"; fi
out=$(tool_acme_home 2>&1); case "$out" in *"必须以 root"*|*"/root/.acme.sh"*|*"acme"*) ok "acme root定版文案" ;; *) bad "acme root定版文案" ;; esac

# --- 批次C 回归：Docker --no-remove/模拟 Remv、磁盘97%只读、acme分目录、参数引号 ---
# C1 Docker：安装命令带 --no-remove，模拟发现 Remv 中止（helper 行为）
if grep -q -- '-o Dpkg::Options::=--force-confold install -y --no-remove ca-certificates curl gnupg' "$ROOT/core/toolbox.sh" \
   && grep -q -- '-o Dpkg::Options::=--force-confold install -y --no-remove docker-ce' "$ROOT/core/toolbox.sh" \
   && grep -q -- '-s install --no-remove -o Dpkg::Options::=--force-confold' "$ROOT/core/toolbox.sh"; then ok "B四#3 Docker三处--no-remove+force-confold"; else bad "B四#3 Docker三处--no-remove+force-confold"; fi
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  apt-get() { echo "Inst docker-ce (1.0)"; echo "Remv containerd [1.0]"; echo "Remv runc [1.0]"; }
  tool_apt_sim_removals docker-ce docker-ce-cli; echo "rc=$?"
)
case "$out" in *"containerd"*"runc"*"rc=1"*) ok "C1 模拟Remv列出并返回1" ;; *) bad "C1 模拟Remv列出并返回1（$out）" ;; esac
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  apt-get() { echo "Inst docker-ce (1.0)"; }
  tool_apt_sim_removals docker-ce; echo "rc=$?"
)
case "$out" in *"rc=0"*) ok "C1 模拟无Remv返回0" ;; *) bad "C1 模拟无Remv返回0（$out）" ;; esac
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  apt-get() { echo "E: Packages need to be removed but Remove is disabled." >&2; return 100; }
  tool_apt_sim_removals docker-ce; echo "rc=$?"
)
case "$out" in *"rc=2"*) ok "C1 模拟失败返回2不硬装" ;; *) bad "C1 模拟失败返回2不硬装（$out）" ;; esac
if grep -q '不自动卸载已有' "$ROOT/core/toolbox.sh"; then ok "C1 Remv中止人话说明不自动卸载"; else bad "C1 Remv中止人话说明不自动卸载"; fi

# C3 磁盘>=97%：已装只读 ncdu/htop 警告可进；未装需安装仍拦；vnstat 写盘按实际
D_DISK_USED_PCT="98"; D_DISK_FREE_GB="1"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  command() { if [ "$*" = "-v ncdu" ]; then echo /usr/bin/ncdu; elif [ "$*" = "-v htop" ]; then echo /usr/bin/htop; else builtin command "$@"; fi; }
  tool_capability_check ncdu </dev/null 2>&1; echo "rc=$?"
)
case "$out" in *"rc=0"*) ok "C3 磁盘98%已装ncdu可进" ;; *) bad "C3 磁盘98%已装ncdu可进（$out）" ;; esac
case "$out" in *"只读查看"*|*"只看不写"*) ok "C3 已装只读放行带警告说明" ;; *) bad "C3 已装只读放行带警告说明" ;; esac
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  command() { if [ "$*" = "-v ncdu" ] || [ "$*" = "-v htop" ]; then return 1; else builtin command "$@"; fi; }
  tool_capability_check ncdu </dev/null 2>&1; echo "rc=$?"
)
case "$out" in *"rc=2"*) ok "C3 磁盘98%未装ncdu需安装仍拦" ;; *) bad "C3 磁盘98%未装ncdu需安装仍拦（$out）" ;; esac
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  command() { if [ "$*" = "-v vnstat" ]; then echo /usr/bin/vnstat; else builtin command "$@"; fi; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  systemctl() { echo inactive; }
  tool_capability_check vnstat </dev/null 2>&1; echo "rc=$?"
)
case "$out" in *"rc=2"*) ok "C3 磁盘98%vnstat未记账需写盘仍拦" ;; *) bad "C3 磁盘98%vnstat未记账需写盘仍拦（$out）" ;; esac
D_DISK_USED_PCT="20"; D_DISK_FREE_GB="20"

# C4 acme 普通/泛域名分目录（泛域名用 _. 目录，与普通域名
# wildcard.example.com 不撞；含根域的泛域名也进 _. 目录）
out=$(tool_acme_certdir_name example.com); [ "$out" = "example.com" ] && ok "C4 普通域名目录" || bad "C4 普通域名目录（$out）"
out=$(tool_acme_certdir_name '*.example.com'); [ "$out" = "_.example.com" ] && ok "C4 泛域名下划线目录" || bad "C4 泛域名下划线目录（$out）"
if grep -q 'wildcard\.' "$ROOT/core/toolbox.sh" && grep -q '覆盖.*已有证书\|已有证书.*覆盖' "$ROOT/core/toolbox.sh"; then ok "C4 同目录覆盖前确认文案"; else bad "C4 同目录覆盖前确认文案"; fi

# C5 参数引号感知解析：单双引号/转义/未闭合拒绝/%q回显/删除词逐词
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  confirm_yes() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  confirm_danger() { echo DANGER; return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  tool_require_fn() { return 0; }
  tool_args_confirm rclone "copy '/tmp/my dir' \"remote:a b\" --exclude \\*.tmp" sync purge
  printf 'rc=%s|' "$?"; printf '%s|' "${TOOL_USER_ARGS[@]}"
)
case "$out" in *"/tmp/my dir|remote:a b|--exclude|*.tmp|"*) ok "C5 引号与转义正确分词" ;; *) bad "C5 引号与转义正确分词（$out）" ;; esac
case "$out" in *"DANGER"*) bad "C5 引号内无删除词不误报" ;; *) ok "C5 引号内无删除词不误报" ;; esac
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  confirm_yes() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  confirm_danger() { echo DANGER; return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  tool_require_fn() { return 0; }
  tool_args_confirm rclone "sync 'a b' remote:x" sync purge; printf 'rc=%s' "$?"
)
case "$out" in *"DANGER"*) ok "C5 解析后删除词逐词判定" ;; *) bad "C5 解析后删除词逐词判定（$out）" ;; esac
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  confirm_yes() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  confirm_danger() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  tool_require_fn() { return 0; }
  tool_args_confirm restic "backup '/tmp/unclosed" forget 2>&1; printf 'rc=%s' "$?"
)
case "$out" in *"引号没有闭合"*"rc=2"*) ok "C5 未闭合引号拒绝" ;; *) bad "C5 未闭合引号拒绝（$out）" ;; esac
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  confirm_yes() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  confirm_danger() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  tool_require_fn() { return 0; }
  tool_args_confirm caddy "run --config '/tmp/a b/Caddyfile'" stop
)
case "$out" in *"/tmp/a\\ b/Caddyfile"*) ok "C5 回显%q转义空格路径" ;; *) bad "C5 回显%q转义空格路径（$out）" ;; esac
# 参数解析函数体内不得用 eval（文件别处内部 FD/trap 的 eval 与用户参数无关）
if sed -n '/^tool_args_parse()/,/^}/p;/^tool_args_confirm()/,/^}/p' "$ROOT/core/toolbox.sh" | grep -vE '^[[:space:]]*#' | grep -qE '(^|[;|&[:space:]])eval[[:space:]]'; then bad "C5 参数解析不用eval"; else ok "C5 参数解析不用eval"; fi


# C6 工具箱显式选 Fail2ban 须传 confirmed 真复核（密码已关不自动跳过）
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  tool_capability_check() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  tool_write_gate() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  step_fail2ban() { echo "confirmed=${_EXEC_STEP_CONFIRMED:-}"; return 0; }
  _EXEC_STEP_CONFIRMED=""
  tool_run_dispatch fail2ban
  echo "after=${_EXEC_STEP_CONFIRMED:-}"
)
case "$out" in *"confirmed=yes"*"after="*) ok "C6 工具箱Fail2ban显式复核传confirmed且用后清" ;; *) bad "C6 工具箱Fail2ban显式复核传confirmed且用后清（$out）" ;; esac

# C7 xui 备份缺 sqlite3 自动补装（不挡用户）
if sed -n '/^tool_xui_backup_internal()/,/^tool_xui_backup()/p' "$ROOT/core/toolbox.sh" | grep -q 'tool_xui_ensure_sqlite3' \
   && sed -n '/^tool_xui_ensure_sqlite3()/,/^}/p' "$ROOT/core/toolbox.sh" | grep -q 'tool_apt_install_silent sqlite3'; then ok "C7 xui备份缺sqlite3自动补装"; else bad "C7 xui备份缺sqlite3自动补装"; fi

# C8 restic/rclone 已装不重复下载；restic 版本参数为 version 子命令
if sed -n '/^tool_run_archive()/,/^# apt 模拟安装/p' "$ROOT/core/toolbox.sh" | grep -q 'skip_dl=1'; then ok "C8 restic/rclone已装跳过重复下载"; else bad "C8 restic/rclone已装跳过重复下载"; fi
out=$(tool_archive_ver_arg restic); [ "$out" = "version" ] && ok "C8 restic版本参数version" || bad "C8 restic版本参数version（$out）"


# ---------- 5.2.0 首次三句话 / 术语一次 / 自更新 / 日志封顶 ----------
# state.sh 未 source 时 toolbox 按同一约定推导状态目录（测试目录）
. "$ROOT/core/detect.sh"
B_TMP=$(mktemp -d)
export VPSDAZI_TEST_MODE=1 VPSDAZI_STATE_DIR="$B_TMP/state" VPSDAZI_VERSION="5.1.1"
unset VPSDAZI_NO_UPDATE_CHECK VPSDAZI_UPDATE_FIXTURE_FILE VPSDAZI_UPDATE_FIXTURE_FAIL VPSDAZI_TEST_TODAY
out=$(tool_first_use_intro)
case "$out" in *"检测到你是首次运行 VPS搭子"*"直接回车即可选用"*"选择「保持现状」即可"*) ok "首次三句话内容齐" ;; *) bad "首次三句话内容齐（$out）" ;; esac
out=$(tool_first_use_intro)
[ -z "$out" ] && ok "首次三句话只显示一次" || bad "首次三句话只显示一次（$out）"
# 老用户：已有 history 记录、没有标记，升级后不重复显示
rm -rf "$B_TMP/state"; mkdir -p "$B_TMP/state"
printf '2026-12-01|exec|step|done\n' > "$B_TMP/state/history.log"
out=$(tool_first_use_intro)
[ -z "$out" ] && ok "老用户不重复首次三句话" || bad "老用户不重复首次三句话（$out）"
# 术语每词只解释一次
out=$(tool_term_explain_once ufw)
case "$out" in *防火墙*) ok "术语首次解释" ;; *) bad "术语首次解释（$out）" ;; esac
out=$(tool_term_explain_once ufw || true)
[ -z "$out" ] && ok "术语不重复刷屏" || bad "术语不重复刷屏（$out）"
out=$(tool_term_explain_once swap)
case "$out" in *应急内存*) ok "术语不同词各解释一次" ;; *) bad "术语不同词各解释一次（$out）" ;; esac
# 自更新：fixture 假 install.sh，不真联网；有新版一行提示含联网说明
printf 'VPSDAZI_RELEASE_VERSION="5.2.0"\n' > "$B_TMP/install-new.sh"
printf 'VPSDAZI_RELEASE_VERSION="5.1.1"\n' > "$B_TMP/install-same.sh"
rm -rf "$B_TMP/state"
out=$(VPSDAZI_TEST_TODAY=2026-12-15 VPSDAZI_UPDATE_FIXTURE_FILE="$B_TMP/install-new.sh" tool_self_update_notice)
case "$out" in *"联网查版本发现新版 v5.2.0"*"不会自动更新"*) ok "自更新有新版一行提示" ;; *) bad "自更新有新版一行提示（$out）" ;; esac
# 同一天不重复请求：fixture 换成同版本，仍读缓存提示新版
out=$(VPSDAZI_TEST_TODAY=2026-12-15 VPSDAZI_UPDATE_FIXTURE_FILE="$B_TMP/install-same.sh" tool_self_update_notice)
case "$out" in *"新版 v5.2.0"*) ok "自更新当天不重复请求读缓存" ;; *) bad "自更新当天不重复请求读缓存（$out）" ;; esac
# 第二天重新查：同版本静默
out=$(VPSDAZI_TEST_TODAY=2026-12-16 VPSDAZI_UPDATE_FIXTURE_FILE="$B_TMP/install-same.sh" tool_self_update_notice)
[ -z "$out" ] && ok "自更新无新版静默" || bad "自更新无新版静默（$out）"
# 失败静默且当天不重试
out=$(VPSDAZI_TEST_TODAY=2026-12-17 VPSDAZI_UPDATE_FIXTURE_FAIL=1 tool_self_update_notice)
[ -z "$out" ] && ok "自更新失败静默" || bad "自更新失败静默（$out）"
out=$(VPSDAZI_TEST_TODAY=2026-12-17 VPSDAZI_UPDATE_FIXTURE_FILE="$B_TMP/install-new.sh" tool_self_update_notice)
[ -z "$out" ] && ok "自更新失败当天不重试" || bad "自更新失败当天不重试（$out）"
# 关掉开关不查
rm -rf "$B_TMP/state"
out=$(VPSDAZI_NO_UPDATE_CHECK=1 VPSDAZI_TEST_TODAY=2026-12-18 VPSDAZI_UPDATE_FIXTURE_FILE="$B_TMP/install-new.sh" tool_self_update_notice)
[ -z "$out" ] && [ ! -e "$B_TMP/state/update-check.txt" ] && ok "自更新可关且不写缓存" || bad "自更新可关且不写缓存（$out）"
# 版本比较
if tool_version_newer 5.2.0 5.1.1 && ! tool_version_newer 5.1.1 5.1.1 && ! tool_version_newer 5.1.0 5.1.1; then ok "版本比较"; else bad "版本比较"; fi
# 日志封顶：history/apt 日志超限保留最近一段，备份不碰，软链接不碰
rm -rf "$B_TMP/state"; mkdir -p "$B_TMP/state/logs" "$B_TMP/state/backups/keep"
awk 'BEGIN{for(i=1;i<=200;i++) printf "line-%04d-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n", i}' > "$B_TMP/state/history.log"
cp "$B_TMP/state/history.log" "$B_TMP/state/logs/apt-test.log"
printf 'backup-data\n' > "$B_TMP/state/backups/keep/manifest.tsv"
printf 'outside\n' > "$B_TMP/outside.log"
ln -s "$B_TMP/outside.log" "$B_TMP/state/logs/link.log"
VPSDAZI_TEST_LOG_CAP_BYTES=2048 tool_state_logs_trim
_hsize=$(stat -c %s "$B_TMP/state/history.log")
[ "$_hsize" -le 2048 ] && ok "history 超限封顶（$_hsize）" || bad "history 超限封顶（$_hsize）"
case "$(tail -n1 "$B_TMP/state/history.log")" in *line-0200*) ok "history 保留最近记录" ;; *) bad "history 保留最近记录" ;; esac
case "$(head -n1 "$B_TMP/state/history.log")" in line-*) ok "history 截断按行对齐" ;; *) bad "history 截断按行对齐" ;; esac
_lsize=$(stat -c %s "$B_TMP/state/logs/apt-test.log")
[ "$_lsize" -le 2048 ] && ok "apt 日志超限封顶（$_lsize）" || bad "apt 日志超限封顶（$_lsize）"
[ "$(cat "$B_TMP/state/backups/keep/manifest.tsv")" = "backup-data" ] && ok "日志封顶不碰配置备份" || bad "日志封顶不碰配置备份"
[ "$(cat "$B_TMP/outside.log")" = "outside" ] && [ -L "$B_TMP/state/logs/link.log" ] && ok "日志封顶不碰软链接" || bad "日志封顶不碰软链接"
# logs 文件数封顶：25 个留最新 20 个
for i in $(seq 1 25); do printf 'x\n' > "$B_TMP/state/logs/f$i.log"; touch -d "@$((1700000000 + i))" "$B_TMP/state/logs/f$i.log"; done
tool_state_logs_trim
  # shellcheck disable=SC2012 # 测试临时目录文件名可控
_n=$(ls "$B_TMP/state/logs"/f*.log 2>/dev/null | wc -l)
[ "$_n" -le 20 ] && ok "logs 文件数封顶 20（实际 $_n）" || bad "logs 文件数封顶 20（实际 $_n）"
[ -f "$B_TMP/state/logs/f25.log" ] && ok "logs 保留最新文件" || bad "logs 保留最新文件"
rm -rf "$B_TMP"
unset VPSDAZI_STATE_DIR

# ---------- 5.2.0 C2 外部审计回归（P1-03/04/06/08、分类双列配色） ----------
C2_TMP=$(mktemp -d "${TMPDIR:-/tmp}/vpsdazi-c2-test.XXXXXX")
if command -v sqlite3 >/dev/null 2>&1 && command -v sha256sum >/dev/null 2>&1; then
  # P1-04：带 WAL 的备份验证后原文件逐字节不变（验证走临时副本）
  mkdir -p "$C2_TMP/wal-src" "$C2_TMP/backup/etc-x-ui"
  mkfifo "$C2_TMP/wal.fifo"
  sqlite3 "$C2_TMP/wal-src/x-ui.db" < "$C2_TMP/wal.fifo" &
  _wal_pid=$!
  exec 3>"$C2_TMP/wal.fifo"
  printf 'PRAGMA journal_mode=WAL;\nCREATE TABLE t(x);\nINSERT INTO t VALUES(1);\n' >&3
  for _i in $(seq 1 50); do [ -s "$C2_TMP/wal-src/x-ui.db-wal" ] && break; sleep 0.1; done
  cp "$C2_TMP/wal-src/x-ui.db" "$C2_TMP/backup/etc-x-ui/x-ui.db"
  cp "$C2_TMP/wal-src/x-ui.db-wal" "$C2_TMP/backup/etc-x-ui/x-ui.db-wal"
  [ -f "$C2_TMP/wal-src/x-ui.db-shm" ] && cp "$C2_TMP/wal-src/x-ui.db-shm" "$C2_TMP/backup/etc-x-ui/x-ui.db-shm"
  exec 3>&-
  kill "$_wal_pid" 2>/dev/null; wait "$_wal_pid" 2>/dev/null
  printf 'xui_version=v9.9.9\n' > "$C2_TMP/backup/backup-info.txt"
  (cd "$C2_TMP/backup" && sha256sum etc-x-ui/* > manifest.sha256)
  _c2_before=$(cd "$C2_TMP/backup" && sha256sum etc-x-ui/*)
  out=$(
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    tool_xui_version() { echo v9.9.9; }
    tool_xui_verify_backup "$C2_TMP/backup" 2>&1; echo "rc=$?"
  )
  _c2_after=$(cd "$C2_TMP/backup" && sha256sum etc-x-ui/*)
  case "$out" in *"完整性检查：ok"*"rc=0"*) ok "P1-04 WAL备份验证通过" ;; *) bad "P1-04 WAL备份验证通过（$out）" ;; esac
  if [ "$_c2_before" = "$_c2_after" ] && [ -s "$C2_TMP/backup/etc-x-ui/x-ui.db-wal" ]; then
    ok "P1-04 验证不改原备份文件（含WAL）"
  else
    bad "P1-04 验证不改原备份文件（含WAL）"
  fi

  # P1-03：恢复入口缺 sqlite3 先补装再验证，不直接挡回
  mkdir -p "$C2_TMP/backup2/etc-x-ui"
  sqlite3 "$C2_TMP/backup2/etc-x-ui/x-ui.db" 'CREATE TABLE t(x); INSERT INTO t VALUES(1);'
  printf 'xui_version=v9.9.9\n' > "$C2_TMP/backup2/backup-info.txt"
  (cd "$C2_TMP/backup2" && sha256sum etc-x-ui/x-ui.db > manifest.sha256)
  out=$(
    unset VPSDAZI_TEST_MODE
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    command() { if [ "$*" = "-v sqlite3" ] && [ ! -f "$C2_TMP/sqlite-installed" ]; then return 1; else builtin command "$@"; fi; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    tool_apt_install_silent() { echo "APT_INSTALL:$*"; : > "$C2_TMP/sqlite-installed"; return 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    tool_xui_version() { echo v9.9.9; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    tool_history() { :; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    tool_require_fn() { return 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    confirm_danger() { return 1; }
    tool_xui_restore_dir "$C2_TMP/backup2" 2>&1; echo "rc=$?"
  )
  case "$out" in *"APT_INSTALL:sqlite3"*"验证通过"*"已取消"*) ok "P1-03 恢复入口缺sqlite3先补装" ;; *) bad "P1-03 恢复入口缺sqlite3先补装（$out）" ;; esac
else
  echo "跳过：本机缺 sqlite3/sha256sum，P1-03/04 在此环境无法测（CI 主环境覆盖；Integration workflow 补 sqlite3 后此处自动恢复覆盖）"
fi

# P1-06：acme 覆盖确认前不改证书目录权限；拒绝=原样，确认后才收紧
mkdir -p "$C2_TMP/sysroot/root/.acme.sh" "$C2_TMP/sysroot/etc/ssl/example.com"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes \
  -keyout "$C2_TMP/new-key.pem" -out "$C2_TMP/new-chain.pem" -days 30 \
  -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" >/dev/null 2>&1
cat > "$C2_TMP/sysroot/root/.acme.sh/acme.sh" <<'FAKEACME2'
#!/bin/sh
prev=""
for a in "$@"; do
  case "$prev" in
    --key-file) cp "$(dirname "$0")/../../../new-key.pem" "$a" ;;
    --fullchain-file) cp "$(dirname "$0")/../../../new-chain.pem" "$a" ;;
  esac
  case "$a" in
    --issue) echo issued; exit 0 ;;
    --list) echo "cert list"; exit 0 ;;
  esac
  prev="$a"
done
exit 0
FAKEACME2
chmod +x "$C2_TMP/sysroot/root/.acme.sh/acme.sh"
mkdir -p "$C2_TMP/sysroot/root/.acme.sh/example.com_ecc"
cp "$C2_TMP/new-chain.pem" "$C2_TMP/sysroot/root/.acme.sh/example.com_ecc/example.com.cer"
cp "$C2_TMP/new-key.pem" "$C2_TMP/sysroot/root/.acme.sh/example.com_ecc/example.com.key"
printf 'old-chain\n' > "$C2_TMP/sysroot/etc/ssl/example.com/fullchain.pem"
printf 'old-key\n' > "$C2_TMP/sysroot/etc/ssl/example.com/key.pem"
chmod 755 "$C2_TMP/sysroot/etc/ssl/example.com"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_is_tty() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  id() { echo 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  systemctl() { return 1; }
  VPSDAZI_SYSROOT="$C2_TMP/sysroot" tool_acme <<'INPUT'
1
example.com

1

0
INPUT
)
_c2_mode=$(stat -c %a "$C2_TMP/sysroot/etc/ssl/example.com")
if [ "$_c2_mode" = "755" ] && [ "$(cat "$C2_TMP/sysroot/etc/ssl/example.com/fullchain.pem")" = "old-chain" ]; then
  ok "P1-06 拒绝覆盖时目录权限与证书原样"
else
  bad "P1-06 拒绝覆盖时目录权限与证书原样（mode=$_c2_mode）"
fi
case "$out" in *"不覆盖"*) ok "P1-06 拒绝覆盖有说明" ;; *) bad "P1-06 拒绝覆盖有说明" ;; esac
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_is_tty() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  id() { echo 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  systemctl() { return 1; }
  VPSDAZI_SYSROOT="$C2_TMP/sysroot" tool_acme <<'INPUT'
1
example.com

1
y
0
INPUT
)
_c2_mode=$(stat -c %a "$C2_TMP/sysroot/etc/ssl/example.com")
if [ "$_c2_mode" = "700" ] && cmp -s "$C2_TMP/new-chain.pem" "$C2_TMP/sysroot/etc/ssl/example.com/fullchain.pem"; then
  ok "P1-06 确认覆盖后部署并收紧权限"
else
  bad "P1-06 确认覆盖后部署并收紧权限（mode=$_c2_mode）"
fi

# P1-08：Docker 仅客户端（无服务单元）落入完整安装确认，不再死循环提示重跑
out=$(
  unset VPSDAZI_TEST_MODE
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_is_tty() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  docker() {
    case "${1:-}" in
      --version) echo "Docker version fake" ;;
      ps) return 1 ;;
    esac
  }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_systemctl() { return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  service() { return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  systemctl() { return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  id() { echo 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_history() { :; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_require_fn() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  confirm_danger() { echo "DOCKER_INSTALL_CONFIRM"; return 1; }
  tool_docker 2>&1; echo "rc=$?"
)
case "$out" in *"只装了"*"客户端"*"DOCKER_INSTALL_CONFIRM"*"rc=2"*) ok "P1-08 Docker仅客户端补装完整版" ;; *) bad "P1-08 Docker仅客户端补装完整版（$out）" ;; esac
out=$(
  unset VPSDAZI_TEST_MODE
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_is_tty() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  docker() { case "${1:-}" in (--version) echo "Docker version fake" ;; (ps) return 1 ;; esac; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_systemctl() { return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  service() { return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  systemctl() { [ "${1:-}" = "cat" ] && return 0; return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  id() { echo 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_history() { :; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_require_fn() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  confirm_danger() { echo "DOCKER_INSTALL_CONFIRM"; return 1; }
  tool_docker 2>&1; echo "rc=$?"
)
case "$out" in *"启动失败"*"rc=1"*) ok "P1-08 Docker服务起不来不误装" ;; *) bad "P1-08 Docker服务起不来不误装（$out）" ;; esac
case "$out" in *DOCKER_INSTALL_CONFIRM*) bad "P1-08 服务存在时不进安装确认" ;; *) ok "P1-08 服务存在时不进安装确认" ;; esac

# 分类双列配色走 ui_option 同色逻辑，不硬编码 truecolor
_c2_home=$(sed -n '/^menu_toolbox_home()/,/^}/p' "$ROOT/bin/vpsdazi")
if printf '%s' "$_c2_home" | grep -q 'ui_menu_item_pair' \
   && ! printf '%s' "$_c2_home" | grep -q '38;2;' \
   && sed -n '/^ui_menu_item_pair()/,/^}/p' "$ROOT/core/ui.sh" | grep -q '_ui_option_styles'; then
  ok "分类双列配色走ui_menu_item_pair无硬编码"
else
  bad "分类双列配色走ui_menu_item_pair无硬编码"
fi
# 对抗审阅 P1-04：恢复带 WAL 内容、cfg/cert 软链接拒绝
if command -v sqlite3 >/dev/null 2>&1; then
  mkdir -p "$C2_TMP/wal-restore-src" "$C2_TMP/wal-restore-dst"
  mkfifo "$C2_TMP/wal2.fifo"
  sqlite3 "$C2_TMP/wal-restore-src/x-ui.db" < "$C2_TMP/wal2.fifo" &
  _wal2_pid=$!
  exec 3>"$C2_TMP/wal2.fifo"
  printf 'PRAGMA journal_mode=WAL;\nCREATE TABLE t(x);\nINSERT INTO t VALUES(42);\n' >&3
  for _i in $(seq 1 50); do [ -s "$C2_TMP/wal-restore-src/x-ui.db-wal" ] && break; sleep 0.1; done
  cp "$C2_TMP/wal-restore-src/x-ui.db" "$C2_TMP/wal-backup.db"
  cp "$C2_TMP/wal-restore-src/x-ui.db-wal" "$C2_TMP/wal-backup.db-wal"
  [ -f "$C2_TMP/wal-restore-src/x-ui.db-shm" ] && cp "$C2_TMP/wal-restore-src/x-ui.db-shm" "$C2_TMP/wal-backup.db-shm"
  exec 3>&-
  kill "$_wal2_pid" 2>/dev/null; wait "$_wal2_pid" 2>/dev/null
  if tool_xui_install_db "$C2_TMP/wal-backup.db" "$C2_TMP/wal-restore-dst/x-ui.db" \
     && [ "$(sqlite3 "$C2_TMP/wal-restore-dst/x-ui.db" 'SELECT x FROM t;' 2>/dev/null)" = "42" ]; then
    ok "审阅 P1-04 恢复带WAL内容不丢"
  else bad "审阅 P1-04 恢复带WAL内容不丢"; fi
  printf 'cfg\n' > "$C2_TMP/real-config.json"; ln -s "$C2_TMP/real-config.json" "$C2_TMP/link-config.json"
  if tool_xui_install_file "$C2_TMP/link-config.json" "$C2_TMP/wal-restore-dst/config.json" 600 2>/dev/null; then
    bad "审阅 P1-04 cfg软链接拒绝"
  else ok "审阅 P1-04 cfg软链接拒绝"; fi
  printf 'old\n' > "$C2_TMP/dst-cert.pem"; ln -s "$C2_TMP/dst-cert.pem" "$C2_TMP/link-cert.pem"
  printf 'new\n' > "$C2_TMP/src-cert.pem"
  if tool_xui_install_file "$C2_TMP/src-cert.pem" "$C2_TMP/link-cert.pem" 600 2>/dev/null; then
    bad "审阅 P1-04 cert目标软链接拒绝"
  else ok "审阅 P1-04 cert目标软链接拒绝"; fi
  [ "$(cat "$C2_TMP/dst-cert.pem")" = "old" ] && ok "审阅 P1-04 cert不写穿" || bad "审阅 P1-04 cert不写穿"
fi


# --- 7.0.0 分工B：一#9 菜单编号动态化 / 七#1 iperf3 守卫嵌套 ---
_B_TMP=$(mktemp -d)
mkdir -p "$_B_TMP/sysroot/usr/local/bin" "$_B_TMP/sysroot/etc"
for _b in nezha-agent ddns-go caddy; do
  printf '#!/bin/sh\necho "%s 1.0"\n' "$_b" > "$_B_TMP/sysroot/usr/local/bin/$_b"
  chmod +x "$_B_TMP/sysroot/usr/local/bin/$_b"
done
_b_menu() { # $1=id $2=unit(yes/no)；systemctl 等为测试桩，由被测菜单间接调用
  (
    export VPSDAZI_SYSROOT="$_B_TMP/sysroot"
    if [ "$2" = yes ]; then
      # shellcheck disable=SC2329 # 测试桩间接调用
      # shellcheck disable=SC2329 # 测试桩，由被测代码间接调用
      systemctl() { case "$1" in cat) return 0 ;; is-active) echo active ;; is-enabled) echo enabled ;; *) return 0 ;; esac; }
      # shellcheck disable=SC2329 # 测试桩间接调用
      # shellcheck disable=SC2329 # 测试桩，由被测代码间接调用
      tool_unit_is_ours() { return 0; }
    else
      # shellcheck disable=SC2329 # 测试桩间接调用
      # shellcheck disable=SC2329 # 测试桩，由被测代码间接调用
      systemctl() { case "$1" in cat) return 1 ;; is-active) echo inactive ;; is-enabled) echo disabled ;; *) return 0 ;; esac; }
    fi
    printf '0\n' | tool_archive_installed_menu "$1" 2>&1
  )
}
out=$(_b_menu nezha no)
case "$out" in *'请选择 [0-4]'*) ok "B一#9 nezha菜单[0-4]" ;; *) bad "B一#9 nezha菜单[0-4]（$out）" ;; esac
case "$out" in *'[0-5]'*) bad "B一#9 nezha不报[0-5]" ;; *) ok "B一#9 nezha不报[0-5]" ;; esac
out=$(_b_menu ddns no)
case "$out" in *'请选择 [0-5]'*) ok "B一#9 ddns无服务菜单[0-5]" ;; *) bad "B一#9 ddns无服务菜单[0-5]" ;; esac
out=$(_b_menu ddns yes)
case "$out" in *'请选择 [0-4]'*) ok "B一#9 ddns有服务菜单[0-4]" ;; *) bad "B一#9 ddns有服务菜单[0-4]" ;; esac
out=$(_b_menu caddy no)
case "$out" in *'请选择 [0-5]'*) ok "B一#9 caddy菜单[0-5]" ;; *) bad "B一#9 caddy菜单[0-5]" ;; esac
rm -rf "$_B_TMP"
# 七#1 嵌套：外层(step_tcpfit) begin -> 内层(tool_run) begin/end 不收尾
# 不输出 -> 外层 end 才收尾并输出平安句（供 exec 捕获进结果单）
out=$(
  export VPSDAZI_TEST_MODE=1
  unset VPSDAZI_TEST_IPERF3_ENABLED VPSDAZI_TEST_IPERF3_ACTIVE VPSDAZI_TEST_IPERF3_LISTEN
  tool_iperf3_guard_begin
  tool_iperf3_guard_begin
  VPSDAZI_TEST_IPERF3_ENABLED=yes; VPSDAZI_TEST_IPERF3_ACTIVE=yes; VPSDAZI_TEST_IPERF3_LISTEN=yes
  _inner=$(tool_iperf3_guard_end)
  echo "inner=[$_inner] listen_after_inner=$VPSDAZI_TEST_IPERF3_LISTEN"
  _outer=$(tool_iperf3_guard_end)
  echo "outer=[$_outer] listen_after_outer=$VPSDAZI_TEST_IPERF3_LISTEN"
  _again=$(tool_iperf3_guard_end)
  echo "again=[$_again]"
  # 同一 shell 第二轮嵌套：计数不泄漏，外层捕获仍有平安句
  unset VPSDAZI_TEST_IPERF3_ENABLED VPSDAZI_TEST_IPERF3_ACTIVE VPSDAZI_TEST_IPERF3_LISTEN
  tool_iperf3_guard_begin; tool_iperf3_guard_begin
  VPSDAZI_TEST_IPERF3_ENABLED=yes; VPSDAZI_TEST_IPERF3_ACTIVE=yes; VPSDAZI_TEST_IPERF3_LISTEN=yes
  _inner2=$(tool_iperf3_guard_end)
  _outer2=$(tool_iperf3_guard_end)
  echo "inner2=[$_inner2] outer2=[$_outer2]"
)
case "$out" in *'inner=[] listen_after_inner=yes'*) ok "B七#1 内层end不收尾不输出" ;; *) bad "B七#1 内层end不收尾不输出（$out）" ;; esac
# 外层 end 在 $() 子 shell 里改测试变量传不回父 shell，只断言平安句本身
case "$out" in *'outer=[iperf3 测速服务：已检查，本次新启的已关闭，5201 未监听、不常驻。]'*) ok "B七#1 外层end收尾输出平安句" ;; *) bad "B七#1 外层end收尾输出平安句（$out）" ;; esac
case "$out" in *'again=[]'*) ok "B七#1 多余end无副作用" ;; *) bad "B七#1 多余end无副作用" ;; esac
case "$out" in *'inner2=[] outer2=['*'本次新启的已关闭'*) ok "B七#1 第二轮嵌套计数不泄漏" ;; *) bad "B七#1 第二轮嵌套计数不泄漏（$out）" ;; esac
# 七#1 原有服务嵌套：外层 end 输出原有说明且不动服务
out=$(
  export VPSDAZI_TEST_MODE=1 VPSDAZI_TEST_IPERF3_ENABLED=yes VPSDAZI_TEST_IPERF3_ACTIVE=yes VPSDAZI_TEST_IPERF3_LISTEN=yes
  tool_iperf3_guard_begin; tool_iperf3_guard_begin
  _inner=$(tool_iperf3_guard_end); echo "inner=[$_inner]"
  tool_iperf3_guard_end
)
case "$out" in *'inner=[]'*'是你原有的服务，没有动它'*) ok "B七#1 原有服务外层end才说明" ;; *) bad "B七#1 原有服务外层end才说明（$out）" ;; esac

rm -rf "$C2_TMP"

# ---------- 7.0.1 回归（toolbox/install/ui 分工） ----------
V701_TMP=$(mktemp -d "${TMPDIR:-/tmp}/vpsdazi-v701-test.XXXXXX")
# 小瑕疵1：env -i 两条路径都带 DEBIAN_FRONTEND/NEEDRESTART_MODE
_n=$(sed -n '/^tool_run_external()/,/^}/p' "$ROOT/core/toolbox.sh" | grep -c 'DEBIAN_FRONTEND=noninteractive')
[ "$_n" -ge 2 ] && ok "7.0.1 env-i两路径带DEBIAN_FRONTEND" || bad "7.0.1 env-i两路径带DEBIAN_FRONTEND（$_n）"
_n=$(sed -n '/^tool_run_external()/,/^}/p' "$ROOT/core/toolbox.sh" | grep -c 'NEEDRESTART_MODE=l')
[ "$_n" -ge 2 ] && ok "7.0.1 env-i两路径带NEEDRESTART_MODE" || bad "7.0.1 env-i两路径带NEEDRESTART_MODE（$_n）"
# B9：运行前 unknown 不自动停；停后 unknown 不报成功
out=$(
  export VPSDAZI_TEST_MODE=1 VPSDAZI_TEST_IPERF3_ENABLED=unknown VPSDAZI_TEST_IPERF3_ACTIVE=unknown VPSDAZI_TEST_IPERF3_LISTEN=unknown
  tool_iperf3_guard_begin
  VPSDAZI_TEST_IPERF3_ENABLED=yes; VPSDAZI_TEST_IPERF3_ACTIVE=yes; VPSDAZI_TEST_IPERF3_LISTEN=yes
  tool_iperf3_guard_end; echo "rc=$? state=$VPSDAZI_TEST_IPERF3_LISTEN"
)
case "$out" in *"没有自动停止"*"rc=1"*"state=yes"*) ok "B9 运行前unknown不自动停明说警告" ;; *) bad "B9 运行前unknown不自动停（$out）" ;; esac
out=$(
  export VPSDAZI_TEST_MODE=1 VPSDAZI_TEST_IPERF3_STOP_RESULT=unknown
  unset VPSDAZI_TEST_IPERF3_ENABLED VPSDAZI_TEST_IPERF3_ACTIVE VPSDAZI_TEST_IPERF3_LISTEN
  tool_iperf3_guard_begin
  VPSDAZI_TEST_IPERF3_ENABLED=yes; VPSDAZI_TEST_IPERF3_ACTIVE=yes; VPSDAZI_TEST_IPERF3_LISTEN=yes
  tool_iperf3_guard_end; echo "rc=$?"
)
case "$out" in *"无法确认"*"rc=1"*) ok "B9 停后unknown不假报成功" ;; *) bad "B9 停后unknown不假报成功（$out）" ;; esac
case "$out" in *"本次新启的已关闭"*) bad "B9 停后unknown不报已关闭" ;; *) ok "B9 停后unknown不报已关闭" ;; esac
# C16：POSIX 单引号转义 dash 可解析（含空格/单引号/美元符）
if command -v dash >/dev/null 2>&1; then
  _q=$(_tool_posix_quote "a b'c\$d")
  _v=$(dash -c "printf %s $_q")
  [ "$_v" = "a b'c\$d" ] && ok "C16 POSIX引号dash可解析" || bad "C16 POSIX引号dash可解析（$_q -> $_v）"
fi
# B6：空清单/缺DB/集合不一致的旧备份拒绝验证
if command -v sqlite3 >/dev/null 2>&1 && command -v sha256sum >/dev/null 2>&1; then
  mkdir -p "$V701_TMP/b6/etc-x-ui"
  sqlite3 "$V701_TMP/b6/etc-x-ui/x-ui.db" 'CREATE TABLE t(x); INSERT INTO t VALUES(1);'
  printf 'xui_version=v9.9.9\n' > "$V701_TMP/b6/backup-info.txt"
  : > "$V701_TMP/b6/manifest.sha256"
  # shellcheck disable=SC2329 # 测试桩间接调用
  out=$(tool_xui_version() { echo v9.9.9; }; tool_xui_verify_backup "$V701_TMP/b6" 2>&1; echo "rc=$?")
  case "$out" in *"备份不完整"*"rc=1"*) ok "B6 空清单旧备份拒绝" ;; *) bad "B6 空清单旧备份拒绝（$out）" ;; esac
  printf 'extra\n' > "$V701_TMP/b6/etc-x-ui/extra.pem"
  (cd "$V701_TMP/b6" && sha256sum etc-x-ui/x-ui.db > manifest.sha256)
  # shellcheck disable=SC2329 # 测试桩间接调用
  out=$(tool_xui_version() { echo v9.9.9; }; tool_xui_verify_backup "$V701_TMP/b6" 2>&1; echo "rc=$?")
  case "$out" in *"集合不一致"*"rc=1"*) ok "B6 清单与实际集合不一致拒绝" ;; *) bad "B6 清单与实际集合不一致拒绝（$out）" ;; esac
  rm "$V701_TMP/b6/etc-x-ui/extra.pem"
  # 审阅16 清单外软链接额外文件：find -type f 看不见也不能标完整
  (cd "$V701_TMP/b6" && sha256sum etc-x-ui/x-ui.db > manifest.sha256)
  ln -s /etc/passwd "$V701_TMP/b6/etc-x-ui/evil-link"
  # shellcheck disable=SC2329 # 测试桩间接调用
  out=$(tool_xui_version() { echo v9.9.9; }; tool_xui_verify_backup "$V701_TMP/b6" 2>&1; echo "rc=$?")
  case "$out" in *"软链接"*"rc=1"*) ok "审阅16 xui清单外软链接额外文件拒绝" ;; *) bad "审阅16 xui清单外软链接额外文件拒绝（$out）" ;; esac
  case "$out" in *"集合一致"*) bad "审阅16 软链接额外不报集合一致" ;; *) ok "审阅16 软链接额外不报集合一致" ;; esac
  rm "$V701_TMP/b6/etc-x-ui/evil-link"
  (cd "$V701_TMP/b6" && sha256sum backup-info.txt > manifest.sha256)
  # shellcheck disable=SC2329 # 测试桩间接调用
  out=$(tool_xui_version() { echo v9.9.9; }; tool_xui_verify_backup "$V701_TMP/b6" 2>&1; echo "rc=$?")
  case "$out" in *"不含数据库"*"rc=1"*) ok "B6 清单不含DB拒绝" ;; *) bad "B6 清单不含DB拒绝（$out）" ;; esac
fi
# C15：备份中途失败清理残缺目录；清理守卫拒绝形态不对的路径
mkdir -p "$V701_TMP/c15-sysroot/etc/x-ui" "$V701_TMP/c15-state"
sqlite3 "$V701_TMP/c15-sysroot/etc/x-ui/x-ui.db" 'CREATE TABLE t(x);' 2>/dev/null || printf 'db\n' > "$V701_TMP/c15-sysroot/etc/x-ui/x-ui.db"
printf 'cert\n' > "$V701_TMP/c15-sysroot/etc/x-ui/cert.pem"
out=$(
  export VPSDAZI_SYSROOT="$V701_TMP/c15-sysroot" VPSDAZI_STATE_DIR="$V701_TMP/c15-state"
  unset VPSDAZI_TEST_XUI_STATE
  # shellcheck disable=SC2329 # 测试桩间接调用
  cp() {
    case "$*" in
      *cert.pem*) return 1 ;;
      *) command cp "$@" ;;
    esac
  }
  # shellcheck disable=SC2329 # 测试桩间接调用
  tool_history() { :; }
  tool_xui_backup_internal 2>&1; echo "rc=$?"
)
case "$out" in *"残缺备份已清理"*"rc=1"*) ok "C15 备份失败清理残缺" ;; *) bad "C15 备份失败清理残缺（$out）" ;; esac
if find "$V701_TMP/c15-state" -maxdepth 2 -name 'xui-*' 2>/dev/null | grep -q .; then
  bad "C15 残缺备份目录不留存"
else ok "C15 残缺备份目录不留存"; fi
mkdir -p "$V701_TMP/not-a-backup"
if _tool_xui_backup_cleanup "$V701_TMP/not-a-backup" 2>/dev/null; then
  bad "C15 清理守卫拒绝非backups路径"
else ok "C15 清理守卫拒绝非backups路径"; fi
[ -d "$V701_TMP/not-a-backup" ] && ok "C15 守卫拒绝后目录原样" || bad "C15 守卫拒绝后目录原样"
# 审阅16 清理失败不报已清理：残缺目录保留并明说清理失败
mkdir -p "$V701_TMP/c15b-sysroot/etc/x-ui" "$V701_TMP/c15b-state"
sqlite3 "$V701_TMP/c15b-sysroot/etc/x-ui/x-ui.db" 'CREATE TABLE t(x);' 2>/dev/null || printf 'db\n' > "$V701_TMP/c15b-sysroot/etc/x-ui/x-ui.db"
printf 'cert\n' > "$V701_TMP/c15b-sysroot/etc/x-ui/cert.pem"
out=$(
  export VPSDAZI_SYSROOT="$V701_TMP/c15b-sysroot" VPSDAZI_STATE_DIR="$V701_TMP/c15b-state"
  unset VPSDAZI_TEST_XUI_STATE
  # shellcheck disable=SC2329 # 测试桩间接调用
  cp() {
    case "$*" in
      *cert.pem*) return 1 ;;
      *) command cp "$@" ;;
    esac
  }
  # shellcheck disable=SC2329 # 测试桩间接调用
  _tool_xui_backup_cleanup() { echo "拒绝清理（测试模拟清理失败）：$1" >&2; return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  tool_history() { :; }
  tool_xui_backup_internal 2>&1; echo "rc=$?"
)
case "$out" in *"清理失败"*"残缺目录保留"*"rc=1"*) ok "审阅16 xui清理失败明说保留" ;; *) bad "审阅16 xui清理失败明说保留（$out）" ;; esac
case "$out" in *"残缺备份已清理"*) bad "审阅16 xui清理失败不报已清理" ;; *) ok "审阅16 xui清理失败不报已清理" ;; esac
if find "$V701_TMP/c15b-state" -maxdepth 2 -name 'xui-*' 2>/dev/null | grep -q .; then
  ok "审阅16 xui清理失败残缺目录确实保留"
else bad "审阅16 xui清理失败残缺目录确实保留"; fi
# D11/C14：确认停服判定 + 停服确认不了不覆盖DB、按原状态拉回
out=$(VPSDAZI_TEST_XUI_STATE=inactive VPSDAZI_TEST_XUI_MAINPID=0 tool_xui_confirmed_stopped; echo "rc=$?")
case "$out" in *inactive*"rc=0"*) ok "D11 inactive+MainPID0确认停服" ;; *) bad "D11 inactive+MainPID0确认停服（$out）" ;; esac
if VPSDAZI_TEST_XUI_STATE=inactive VPSDAZI_TEST_XUI_MAINPID=123 tool_xui_confirmed_stopped >/dev/null 2>&1; then
  bad "D11 MainPID非0不放行"
else ok "D11 MainPID非0不放行"; fi
if VPSDAZI_TEST_XUI_STATE=deactivating VPSDAZI_TEST_XUI_MAINPID=0 tool_xui_confirmed_stopped >/dev/null 2>&1; then
  bad "D11 deactivating不放行"
else ok "D11 deactivating不放行"; fi
if command -v sqlite3 >/dev/null 2>&1 && command -v sha256sum >/dev/null 2>&1; then
  mkdir -p "$V701_TMP/d11-backup/etc-x-ui" "$V701_TMP/d11-sysroot/etc/x-ui" "$V701_TMP/d11-state"
  sqlite3 "$V701_TMP/d11-backup/etc-x-ui/x-ui.db" 'CREATE TABLE t(x); INSERT INTO t VALUES(99);'
  sqlite3 "$V701_TMP/d11-sysroot/etc/x-ui/x-ui.db" 'CREATE TABLE t(x); INSERT INTO t VALUES(7);'
  printf 'xui_version=v9.9.9\n' > "$V701_TMP/d11-backup/backup-info.txt"
  (cd "$V701_TMP/d11-backup" && sha256sum etc-x-ui/x-ui.db > manifest.sha256)
  out=$(
    export VPSDAZI_SYSROOT="$V701_TMP/d11-sysroot" VPSDAZI_STATE_DIR="$V701_TMP/d11-state" VPSDAZI_TEST_XUI_STATE=unknown
    # shellcheck disable=SC2329 # 测试桩间接调用
    tool_xui_version() { echo v9.9.9; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    tool_history() { :; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    tool_require_fn() { return 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    confirm_danger() { return 0; }
    tool_xui_restore_dir "$V701_TMP/d11-backup" 2>&1; echo "rc=$?"
  )
  _v=$(sqlite3 "$V701_TMP/d11-sysroot/etc/x-ui/x-ui.db" 'SELECT x FROM t;' 2>/dev/null)
  case "$out" in *"无法确认已停"*"没有覆盖数据库"*"rc=1"*) ok "D11 停服确认不了不覆盖" ;; *) bad "D11 停服确认不了不覆盖（$out）" ;; esac
  [ "$_v" = "7" ] && ok "D11 现有DB原样未覆盖" || bad "D11 现有DB原样未覆盖（x=$_v）"
  case "$out" in *"按原状态拉回"*) ok "C14 中止按原状态拉回" ;; *) bad "C14 中止按原状态拉回（$out）" ;; esac
fi
# D12：所有权加 config 路径（caddy/nezha/ddns 横扫）
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  systemctl() { echo "{ path=/usr/local/bin/caddy ; argv[]=/usr/local/bin/caddy run --config /home/u/Caddyfile ; }"; }
  tool_unit_is_ours caddy caddy && echo ours || echo self
  # shellcheck disable=SC2329 # 测试桩间接调用
  systemctl() { echo "{ path=/usr/local/bin/caddy ; argv[]=/usr/local/bin/caddy run --environ --config /etc/caddy/Caddyfile ; }"; }
  tool_unit_is_ours caddy caddy && echo ours || echo self
  # shellcheck disable=SC2329 # 测试桩间接调用
  systemctl() { echo "{ path=/usr/local/bin/nezha-agent ; argv[]=/usr/local/bin/nezha-agent -c /opt/nz.yml ; }"; }
  tool_unit_is_ours nezha-agent nezha-agent && echo ours || echo self
  # shellcheck disable=SC2329 # 测试桩间接调用
  systemctl() { echo "{ path=/usr/local/bin/ddns-go ; argv[]=/usr/local/bin/ddns-go -l 0.0.0.0:9876 ; }"; }
  tool_unit_is_ours ddns-go ddns-go && echo ours || echo self
  # shellcheck disable=SC2329 # 测试桩间接调用
  systemctl() { echo "{ path=/usr/local/bin/ddns-go ; argv[]=/usr/local/bin/ddns-go -l 127.0.0.1:9876 ; }"; }
  tool_unit_is_ours ddns-go ddns-go && echo ours || echo self
  # shellcheck disable=SC2329 # 测试桩间接调用
  systemctl() { return 1; }
  tool_unit_is_ours caddy caddy && echo ours || echo self
)
[ "$out" = "self
ours
self
self
ours
self" ] && ok "D12 所有权config路径判定" || bad "D12 所有权config路径判定（$out）"
# C13：已有 docker 源异 Signed-By 拒绝点名；回滚源文件
mkdir -p "$V701_TMP/docker-src"
printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/other.gpg] https://download.docker.com/linux/debian bookworm stable\n' > "$V701_TMP/docker-src/docker.list"
out=$(tool_docker_scan_sources "$V701_TMP/docker-src" "/etc/apt/keyrings/docker.asc" 2>&1; echo "rc=$?")
case "$out" in *"docker.list"*"other.gpg"*"rc=1"*) ok "C13 异Signed-By拒绝点名" ;; *) bad "C13 异Signed-By拒绝点名（$out）" ;; esac
printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian bookworm stable\n' > "$V701_TMP/docker-src/docker.list"
cat > "$V701_TMP/docker-src/docker.sources" <<'EOF'
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: bookworm
Signed-By: /usr/share/keyrings/docker.gpg
EOF
out=$(tool_docker_scan_sources "$V701_TMP/docker-src" "/etc/apt/keyrings/docker.asc" 2>&1; echo "rc=$?")
case "$out" in *"docker.sources"*"rc=1"*) ok "C13 .sources异Signed-By拒绝" ;; *) bad "C13 .sources异Signed-By拒绝（$out）" ;; esac
rm "$V701_TMP/docker-src/docker.sources"
if tool_docker_scan_sources "$V701_TMP/docker-src" "/etc/apt/keyrings/docker.asc" 2>/dev/null; then
  ok "C13 一致Signed-By放行"
else bad "C13 一致Signed-By放行"; fi
# 审阅16 Docker 扫描补 /etc/apt/sources.list 主文件 + deb822 续行 URIs
mkdir -p "$V701_TMP/apt-scan/sources.list.d"
printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/other.gpg] https://download.docker.com/linux/debian bookworm stable\n' > "$V701_TMP/apt-scan/sources.list"
out=$(tool_docker_scan_sources "$V701_TMP/apt-scan/sources.list.d" "/etc/apt/keyrings/docker.asc" 2>&1; echo "rc=$?")
case "$out" in *"apt-scan/sources.list"*"other.gpg"*"rc=1"*) ok "审阅16 sources.list主文件异Signed-By拒绝" ;; *) bad "审阅16 sources.list主文件异Signed-By拒绝（$out）" ;; esac
printf '# deb [signed-by=/etc/apt/keyrings/other.gpg] https://download.docker.com/linux/debian bookworm stable\ndeb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian bookworm stable\n' > "$V701_TMP/apt-scan/sources.list"
if tool_docker_scan_sources "$V701_TMP/apt-scan/sources.list.d" "/etc/apt/keyrings/docker.asc" 2>/dev/null; then
  ok "审阅16 sources.list主文件一致放行注释不误报"
else bad "审阅16 sources.list主文件一致放行注释不误报"; fi
rm "$V701_TMP/apt-scan/sources.list"
cat > "$V701_TMP/apt-scan/sources.list.d/docker.sources" <<'EOF'
Types: deb
URIs: https://deb.debian.org/debian
 https://download.docker.com/linux/debian
Suites: bookworm
Signed-By: /usr/share/keyrings/docker.gpg
EOF
out=$(tool_docker_scan_sources "$V701_TMP/apt-scan/sources.list.d" "/etc/apt/keyrings/docker.asc" 2>&1; echo "rc=$?")
case "$out" in *"docker.sources"*"rc=1"*) ok "审阅16 deb822续行URIs异Signed-By拒绝" ;; *) bad "审阅16 deb822续行URIs异Signed-By拒绝（$out）" ;; esac
cat > "$V701_TMP/apt-scan/sources.list.d/docker.sources" <<'EOF'
Types: deb
URIs:
 https://download.docker.com/linux/debian
Suites: bookworm
Signed-By: /etc/apt/keyrings/docker.asc
EOF
if tool_docker_scan_sources "$V701_TMP/apt-scan/sources.list.d" "/etc/apt/keyrings/docker.asc" 2>/dev/null; then
  ok "审阅16 deb822续行URIs一致放行"
else bad "审阅16 deb822续行URIs一致放行"; fi
cat > "$V701_TMP/apt-scan/sources.list.d/docker.sources" <<'EOF'
Types: deb
URIs: https://deb.debian.org/debian
 https://ftp.debian.org/debian
Suites: bookworm
Signed-By: /usr/share/keyrings/other.gpg
EOF
if tool_docker_scan_sources "$V701_TMP/apt-scan/sources.list.d" "/etc/apt/keyrings/docker.asc" 2>/dev/null; then
  ok "审阅16 deb822续行非Docker不误报"
else bad "审阅16 deb822续行非Docker不误报"; fi
rm -rf "$V701_TMP/apt-scan"
printf 'old-list\n' > "$V701_TMP/docker-src/docker.list"
printf 'old-key\n' > "$V701_TMP/docker-src/docker.asc"
_lb=$(_tool_docker_backup_one "$V701_TMP/docker-src/docker.list")
_kb=$(_tool_docker_backup_one "$V701_TMP/docker-src/docker.asc")
printf 'new-list\n' > "$V701_TMP/docker-src/docker.list"
printf 'new-key\n' > "$V701_TMP/docker-src/docker.asc"
if _tool_docker_rollback_sources "$V701_TMP/docker-src/docker.list" "$_lb" "$V701_TMP/docker-src/docker.asc" "$_kb" \
   && [ "$(cat "$V701_TMP/docker-src/docker.list")" = "old-list" ] \
   && [ "$(cat "$V701_TMP/docker-src/docker.asc")" = "old-key" ]; then
  ok "C13 失败回滚源文件"
else bad "C13 失败回滚源文件"; fi
printf 'new-list\n' > "$V701_TMP/docker-src/docker.list"
if _tool_docker_rollback_sources "$V701_TMP/docker-src/docker.list" "" "$V701_TMP/docker-src/docker.asc" "" \
   && [ ! -e "$V701_TMP/docker-src/docker.list" ] && [ ! -e "$V701_TMP/docker-src/docker.asc" ]; then
  ok "C13 原不存在源回滚删除本次写入"
else bad "C13 原不存在源回滚删除本次写入"; fi
if grep -q "已回滚 Docker 源文件" "$ROOT/core/toolbox.sh" && grep -q "不自动卸载" "$ROOT/core/toolbox.sh"; then
  ok "C13 回滚不卸载包明说"
else bad "C13 回滚不卸载包明说"; fi
# F3/D13/F4：acme 已有证书验证、多候选选择、部署失败恢复旧对
if command -v openssl >/dev/null 2>&1; then
  mkdir -p "$V701_TMP/acme-home/example.com_ecc"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes \
    -keyout "$V701_TMP/acme-home/example.com_ecc/example.com.key" \
    -out "$V701_TMP/acme-home/example.com_ecc/example.com.cer" -days 30 \
    -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" >/dev/null 2>&1
  if tool_acme_verify_existing "$V701_TMP/acme-home" example.com example.com 2>/dev/null; then
    ok "F3 已有证书SAN/过期/配对验过"
  else bad "F3 已有证书SAN/过期/配对验过"; fi
  if tool_acme_verify_existing "$V701_TMP/acme-home" example.com other.example.com 2>/dev/null; then
    bad "F3 SAN不精确拒绝"
  else ok "F3 SAN不精确拒绝"; fi
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes \
    -keyout "$V701_TMP/other-key.pem" -out "$V701_TMP/other-cert.pem" -days 30 \
    -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" >/dev/null 2>&1
  cp "$V701_TMP/other-key.pem" "$V701_TMP/acme-home/example.com_ecc/example.com.key"
  if tool_acme_verify_existing "$V701_TMP/acme-home" example.com example.com 2>/dev/null; then
    bad "F3 配对不对拒绝"
  else ok "F3 配对不对拒绝"; fi
  # F3 集成：--issue 返回 2，验过已有证书后重新部署
  mkdir -p "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc" "$V701_TMP/f3-sysroot/etc/ssl"
  cp "$V701_TMP/acme-home/example.com_ecc/example.com.cer" "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes \
    -keyout "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.key" \
    -out "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" -days 30 \
    -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" >/dev/null 2>&1
  cat > "$V701_TMP/f3-sysroot/root/.acme.sh/acme.sh" <<'FAKEF3'
#!/bin/sh
prev=""
for a in "$@"; do
  case "$prev" in
    --key-file) cp "$(dirname "$0")/example.com_ecc/example.com.key" "$a" ;;
    --fullchain-file) cp "$(dirname "$0")/example.com_ecc/example.com.cer" "$a" ;;
  esac
  case "$a" in
    --issue) echo "already issued, skip"; exit 2 ;;
    --list) echo "cert list"; exit 0 ;;
  esac
  prev="$a"
done
exit 0
FAKEF3
  chmod +x "$V701_TMP/f3-sysroot/root/.acme.sh/acme.sh"
  out=$(
    # shellcheck disable=SC2329 # 测试桩间接调用
    tool_is_tty() { return 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    id() { echo 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    systemctl() { return 1; }
    VPSDAZI_SYSROOT="$V701_TMP/f3-sysroot" tool_acme 2>&1 <<'INPUT'
1
example.com

1
0
INPUT
  )
  case "$out" in *"已有证书已重新部署"*) ok "F3 rc2验过重新部署" ;; *) bad "F3 rc2验过重新部署（$out）" ;; esac
  if tool_acme_cert_key_pair_ok "$V701_TMP/f3-sysroot/etc/ssl/example.com/fullchain.pem" "$V701_TMP/f3-sysroot/etc/ssl/example.com/key.pem"; then
    ok "F3 重部署证书对配对"
  else bad "F3 重部署证书对配对"; fi
  # D13 多候选 + F4 部署失败恢复旧对 + 覆盖保留原组
  mkdir -p "$V701_TMP/f4-sysroot/root/.acme.sh" "$V701_TMP/f4-sysroot/etc/ssl/example.com"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" "$V701_TMP/f4-sysroot/etc/ssl/example.com/fullchain.pem"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.key" "$V701_TMP/f4-sysroot/etc/ssl/example.com/key.pem"
  chmod 640 "$V701_TMP/f4-sysroot/etc/ssl/example.com/key.pem"
  chgrp daemon "$V701_TMP/f4-sysroot/etc/ssl/example.com/key.pem" 2>/dev/null || true
  mkdir -p "$V701_TMP/f4-sysroot/root/.acme.sh/example.com_ecc"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" "$V701_TMP/f4-sysroot/root/.acme.sh/example.com_ecc/example.com.cer"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.key" "$V701_TMP/f4-sysroot/root/.acme.sh/example.com_ecc/example.com.key"
  cp "$V701_TMP/other-key.pem" "$V701_TMP/f4-sysroot/root/.acme.sh/bad-key.pem"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" "$V701_TMP/f4-sysroot/root/.acme.sh/new-cert.pem"
  cat > "$V701_TMP/f4-sysroot/root/.acme.sh/acme.sh" <<'FAKEF4'
#!/bin/sh
prev=""
for a in "$@"; do
  case "$prev" in
    --key-file) cp "$(dirname "$0")/bad-key.pem" "$a" ;;
    --fullchain-file) cp "$(dirname "$0")/new-cert.pem" "$a" ;;
  esac
  case "$a" in
    --issue) echo issued; exit 0 ;;
    --list) echo "cert list"; exit 0 ;;
  esac
  prev="$a"
done
exit 0
FAKEF4
  chmod +x "$V701_TMP/f4-sysroot/root/.acme.sh/acme.sh"
  out=$(
    # shellcheck disable=SC2329 # 测试桩间接调用
    tool_is_tty() { return 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    id() { echo 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    systemctl() {
      case "$*" in
        "is-active nginx"|"is-active caddy") echo active ;;
        "is-active x-ui") echo inactive ;;
        "show -p User --value caddy") echo caddy ;;
        "show -p Group --value caddy") echo daemon ;;
        *) return 1 ;;
      esac
    }
    VPSDAZI_SYSROOT="$V701_TMP/f4-sysroot" tool_acme 2>&1 <<'INPUT'
1
example.com

1
2
y
0
INPUT
  )
  case "$out" in *"多个可能用证书的服务"*"systemctl reload caddy"*) ok "D13 多候选让用户选" ;; *) bad "D13 多候选让用户选（$out）" ;; esac
  case "$out" in *"覆盖默认保留原组"*) ok "D13 覆盖保留原组" ;; *) bad "D13 覆盖保留原组（$out）" ;; esac
  case "$out" in *"已恢复部署前的旧证书对"*) ok "F4 部署验不过恢复旧对" ;; *) bad "F4 部署验不过恢复旧对（$out）" ;; esac
  case "$out" in *"证书已签发并部署"*) bad "F4 失败不宣称已部署" ;; *) ok "F4 失败不宣称已部署" ;; esac
  if cmp -s "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" "$V701_TMP/f4-sysroot/etc/ssl/example.com/fullchain.pem" \
     && cmp -s "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.key" "$V701_TMP/f4-sysroot/etc/ssl/example.com/key.pem"; then
    ok "F4 旧证书对逐字节恢复"
  else bad "F4 旧证书对逐字节恢复"; fi
  # 审阅12 reused_existing 同对部署 + install-cert rc≠0（重载失败）：
  # 按已部署、重载未确认报告，不报部署失败/恢复旧对
  mkdir -p "$V701_TMP/f3b-sysroot/root/.acme.sh/example.com_ecc" "$V701_TMP/f3b-sysroot/etc/ssl/example.com"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" "$V701_TMP/f3b-sysroot/root/.acme.sh/example.com_ecc/example.com.cer"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.key" "$V701_TMP/f3b-sysroot/root/.acme.sh/example.com_ecc/example.com.key"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" "$V701_TMP/f3b-sysroot/etc/ssl/example.com/fullchain.pem"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.key" "$V701_TMP/f3b-sysroot/etc/ssl/example.com/key.pem"
  cat > "$V701_TMP/f3b-sysroot/root/.acme.sh/acme.sh" <<'FAKEF3B'
#!/bin/sh
prev=""; install=0
for a in "$@"; do
  case "$prev" in
    --key-file) cp "$(dirname "$0")/example.com_ecc/example.com.key" "$a" ;;
    --fullchain-file) cp "$(dirname "$0")/example.com_ecc/example.com.cer" "$a" ;;
  esac
  case "$a" in
    --issue) echo "already issued, skip"; exit 2 ;;
    --install-cert) install=1 ;;
    --list) echo "cert list"; exit 0 ;;
  esac
  prev="$a"
done
[ "$install" -eq 1 ] && { echo "reload failed" >&2; exit 1; }
exit 0
FAKEF3B
  chmod +x "$V701_TMP/f3b-sysroot/root/.acme.sh/acme.sh"
  out=$(
    # shellcheck disable=SC2329 # 测试桩间接调用
    tool_is_tty() { return 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    id() { echo 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    systemctl() { return 1; }
    VPSDAZI_SYSROOT="$V701_TMP/f3b-sysroot" tool_acme 2>&1 <<'INPUT'
1
example.com

1
y
0
INPUT
  )
  case "$out" in *"证书已部署"*"无法确认"*) ok "审阅12 reused同对rc非0报已部署重载未确认" ;; *) bad "审阅12 reused同对rc非0报已部署重载未确认（$out）" ;; esac
  case "$out" in *"证书部署到"*"失败（退出码"*) bad "审阅12 reused同对不报部署失败" ;; *) ok "审阅12 reused同对不报部署失败" ;; esac
  case "$out" in *"已恢复部署前的旧证书对"*) bad "审阅12 reused同对不恢复旧对冒充失败" ;; *) ok "审阅12 reused同对不恢复旧对冒充失败" ;; esac
  # 7.0.2 P1-9 异对：acme 内部是 A、部署复制出有效配对的 B -> 指纹不一致失败恢复旧对
  mkdir -p "$V701_TMP/f5-sysroot/root/.acme.sh/example.com_ecc" "$V701_TMP/f5-sysroot/etc/ssl/example.com"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" "$V701_TMP/f5-sysroot/root/.acme.sh/example.com_ecc/example.com.cer"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.key" "$V701_TMP/f5-sysroot/root/.acme.sh/example.com_ecc/example.com.key"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" "$V701_TMP/f5-sysroot/etc/ssl/example.com/fullchain.pem"
  cp "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.key" "$V701_TMP/f5-sysroot/etc/ssl/example.com/key.pem"
  cp "$V701_TMP/other-cert.pem" "$V701_TMP/f5-sysroot/root/.acme.sh/other-cert.pem"
  cp "$V701_TMP/other-key.pem" "$V701_TMP/f5-sysroot/root/.acme.sh/other-key.pem"
  cat > "$V701_TMP/f5-sysroot/root/.acme.sh/acme.sh" <<'FAKEF5'
#!/bin/sh
prev=""
for a in "$@"; do
  case "$prev" in
    --key-file) cp "$(dirname "$0")/other-key.pem" "$a" ;;
    --fullchain-file) cp "$(dirname "$0")/other-cert.pem" "$a" ;;
  esac
  case "$a" in
    --issue) echo issued; exit 0 ;;
    --list) echo "cert list"; exit 0 ;;
  esac
  prev="$a"
done
exit 0
FAKEF5
  chmod +x "$V701_TMP/f5-sysroot/root/.acme.sh/acme.sh"
  out=$(
    # shellcheck disable=SC2329 # 测试桩间接调用
    tool_is_tty() { return 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    id() { echo 0; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    systemctl() { return 1; }
    VPSDAZI_SYSROOT="$V701_TMP/f5-sysroot" tool_acme 2>&1 <<'INPUT'
1
example.com

1
y
0
INPUT
  )
  case "$out" in *"已恢复部署前的旧证书对"*) ok "7.0.2 P1-9 异对指纹不一致恢复旧对" ;; *) bad "7.0.2 P1-9 异对指纹不一致恢复旧对（$out）" ;; esac
  case "$out" in *"证书已签发并部署"*) bad "7.0.2 P1-9 异对不宣称已部署" ;; *) ok "7.0.2 P1-9 异对不宣称已部署" ;; esac
  if cmp -s "$V701_TMP/f3-sysroot/root/.acme.sh/example.com_ecc/example.com.cer" "$V701_TMP/f5-sysroot/etc/ssl/example.com/fullchain.pem"; then
    ok "7.0.2 P1-9 异对旧证书逐字节恢复"
  else bad "7.0.2 P1-9 异对旧证书逐字节恢复"; fi

fi
# E3：history 菜单选项 1/7 入口各刷新 detect
out=$(
  . "$ROOT/core/ui.sh"
  _detect_n=0
  detect_collect() { _detect_n=$((_detect_n + 1)); }
  ui_hist_last_init() { echo "last-init detect=$_detect_n"; }
  ui_hist_ssh_restore() { echo "ssh-restore detect=$_detect_n"; }
  printf '1\n7\n0\n' | ui_history_menu 2>&1
)
case "$out" in *"last-init detect=2"*"ssh-restore detect=3"*) ok "E3 选项1/7入口各detect一次" ;; *) bad "E3 选项1/7入口各detect一次（$out）" ;; esac
rm -rf "$V701_TMP"

echo ""
echo "test-toolbox：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
