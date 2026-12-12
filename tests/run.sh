#!/usr/bin/env bash
# vpsdazi 测试总入口：可重复运行。
# 覆盖语法、目录、CLI、场景、菜单、搜索、只读保证、README 一致性，
# 并串联检测/执行/安装器/工具箱四个子测试。全部在临时目录和假命令下跑，
# 不改真实系统、不联网下载第三方脚本。
set -u
export VPSDAZI_TEST_MODE=1
cd "$(dirname "$0")/.." || exit 1
# 用 bash 调用入口，不依赖 bin/vpsdazi 的执行位：
# 仓库经 API 推送时执行位可能丢失（GitHub 上为 100644），
# 测试不应因此失败；用户实际安装时 install.sh 会 chmod +x。
BIN=(bash ./bin/vpsdazi)
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
assert_contains() { # name haystack needle
  case "$2" in *"$3"*) ok "$1" ;; *) bad "$1（缺少：$3）" ;; esac
}
assert_not_contains() { # name haystack needle
  case "$2" in *"$3"*) bad "$1（不应出现：$3）" ;; *) ok "$1" ;; esac
}
assert_exit() { # name expected actual
  if [ "$2" -eq "$3" ]; then ok "$1"; else bad "$1（期望退出码 $2，实际 $3）"; fi
}

# 1 语法与静态检查全部脚本
SCRIPTS=(bin/vpsdazi core/detect.sh core/state.sh core/rules.sh core/diagnostics.sh core/exec.sh core/toolbox.sh core/ui.sh install.sh scripts/gen-manifest.sh tests/run.sh tests/test-detect.sh tests/test-exec.sh tests/test-install.sh tests/test-toolbox.sh)
for f in "${SCRIPTS[@]}"; do
  if bash -n "$f" 2>/dev/null; then ok "bash -n $f"; else bad "bash -n $f"; fi
done
if command -v shellcheck >/dev/null 2>&1; then
  # 静态检查跟随 source 一起查
  if shellcheck -x "${SCRIPTS[@]}"; then ok "shellcheck 全部脚本"; else bad "shellcheck 全部脚本"; fi
else
  echo "skip - shellcheck 未安装，只做 bash -n"
fi

# 2 工具目录：22 列、ID 唯一、执行状态合法、五工具与分类
if awk -F'\t' '!/^#/{ if (NF!=22) exit 1; for(i=1;i<=22;i++) if($i=="") exit 1 }' catalog/tools.tsv; then
  ok "工具卡字段齐全（22字段非空）"
else bad "工具卡字段齐全"; fi
dup=$(awk -F'\t' '!/^#/{print $1}' catalog/tools.tsv | sort | uniq -d | wc -l | tr -d ' ')
if [ "$dup" -eq 0 ]; then ok "工具 ID 唯一"; else bad "工具 ID 唯一（重复 $dup）"; fi
if awk -F'\t' '!/^#/{ if ($16!="enabled" && $16!="reviewed" && $16!="restricted" && $16!="reviewed-closed" && $16!="reference" && $16!="disabled") exit 1 }' catalog/tools.tsv; then
  ok "execution_status 合法值"
else bad "execution_status 合法值"; fi
for id in xui ipquality; do
  st=$(awk -F'\t' -v id="$id" '$1==id{print $16}' catalog/tools.tsv)
  if [ "$st" = "reviewed" ]; then ok "我的常用 $id 完整审核可执行"; else bad "我的常用 $id 状态（实际 $st）"; fi
done
for id in tcpquality nodequality tcpfit warp unlock-media; do
  st=$(awk -F'\t' -v id="$id" '$1==id{print $16}' catalog/tools.tsv)
  if [ "$st" = "reviewed-closed" ]; then ok "待验收关闭 $id"; else bad "待验收关闭 $id（实际 $st）"; fi
done
cats=$(awk -F'\t' '!/^#/{print $2}' catalog/tools.tsv | sort -u | wc -l | tr -d ' ')
if [ "$cats" -eq 10 ]; then ok "工具箱九大分类加高风险共十个编号"; else bad "工具箱分类编号数（实际 $cats）"; fi
if awk -F'\t' '!/^#/ && $2 !~ /^(0[1-9]|10)$/ {exit 1}' catalog/tools.tsv; then
  ok "category 只存 01-10 编号"
else bad "category 只存 01-10 编号"; fi
for pair in overview:01 apt-base:01 ipquality:02 tcpquality:03 iperf3:03 vnstat:03 speedtest:03 nodequality:04 ssh-key:05 xui:06 warp:07 dns-cert:08 backup-local:09 dd-reinstall:10; do
  id="${pair%%:*}"; want="${pair##*:}"
  got=$(awk -F'\t' -v id="$id" '$1==id{print $2}' catalog/tools.tsv)
  if [ "$got" = "$want" ]; then ok "分类映射 $id=$want"; else bad "分类映射 $id=$want（实际 $got）"; fi
done
if grep -q "V0\.1" catalog/tools.tsv; then bad "目录无 V0.1 字样"; else ok "目录无 V0.1 字样"; fi

# 3 CLI 基础
bin_ver=$(sed -n 's/^VPSDAZI_VERSION="\(.*\)"/\1/p' bin/vpsdazi | head -n1)
out=$("${BIN[@]}" --version); assert_contains "--version 与 bin 版本一致" "$out" "vpsdazi $bin_ver"
out=$("${BIN[@]}" --help); assert_contains "--help 含 toolbox" "$out" "toolbox"
assert_contains "--help 含 run" "$out" "vpsdazi run"
assert_contains "--help 含 check --plan" "$out" "check --plan"
assert_not_contains "--help 无只读预览" "$out" "只读预览"
"${BIN[@]}" nosuchcmd >/dev/null 2>&1; assert_exit "未知命令退出码2" 2 $?
"${BIN[@]}" diagnose nosuch >/dev/null 2>&1; assert_exit "未知症状退出码2" 2 $?
"${BIN[@]}" toolbox nosuchtool >/dev/null 2>&1; assert_exit "未知工具退出码2" 2 $?
"${BIN[@]}" run >/dev/null 2>&1; assert_exit "run 缺参数退出码2" 2 $?
RUN_TMP=$(mktemp -d)
out=$(VPSDAZI_SYSROOT="$RUN_TMP/sysroot" VPSDAZI_STATE_DIR="$RUN_TMP/state" "${BIN[@]}" run warp </dev/null 2>&1); rc=$?; assert_exit "run warp 待验收拒绝" 2 "$rc"
assert_contains "run warp 待验收说明" "$out" "尚未完成安全验收"
out=$(VPSDAZI_SYSROOT="$RUN_TMP/sysroot" VPSDAZI_STATE_DIR="$RUN_TMP/state" "${BIN[@]}" run unlock-media </dev/null 2>&1); rc=$?; assert_exit "run unlock-media 待验收拒绝" 2 "$rc"
assert_contains "run unlock-media 待验收说明" "$out" "尚未完成安全验收"
out=$("${BIN[@]}" run dd-reinstall 2>&1); rc=$?; assert_exit "run 高风险工具拒绝执行" 2 "$rc"
assert_contains "run 高风险隔离说明" "$out" "高风险隔离"
out=$("${BIN[@]}" run dns-cert 'bad_domain!' 2>&1); rc=$?; assert_exit "run 额外参数透传（域名校验）" 2 "$rc"
assert_contains "run 参数透传到工具" "$out" "域名格式不对"

# 4 场景：Debian13 新机（方案预览 + 管道执行被拒）
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
out=$("${BIN[@]}" status); assert_contains "debian13 status 系统" "$out" "Debian GNU/Linux 13"
out=$("${BIN[@]}" check --plan)
assert_contains "check --plan 七模块方案" "$out" "新机一条龙优化 · 本机方案"
assert_not_contains "check --plan 无未配置旧词" "$out" "未配置"
assert_contains "check --plan 建议时区" "$out" "Asia/Shanghai"
assert_contains "check --plan 只读预览" "$out" "只读预览，未执行系统修改"
assert_contains "check --plan UFW保留" "$out" "保留原规则"
out=$(printf '' | "${BIN[@]}" check); assert_contains "check 管道只给方案不执行" "$out" "没有交互终端"

# 5 场景：Ubuntu 旧机满盘 OOM
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/ubuntu-old"
out=$("${BIN[@]}" check --plan)
assert_contains "ubuntu 方案保留现状" "$out" "保留"
assert_contains "满盘建议" "$out" "90%"
assert_contains "inode 建议" "$out" "88%"
assert_contains "已有3xui不重装" "$out" "不重复安装"
assert_contains "Docker绕UFW提示" "$out" "绕过 UFW"
out=$("${BIN[@]}" diagnose disk); assert_contains "排查硬盘线索" "$out" "发现的线索"
assert_contains "排查硬盘下一步" "$out" "下一步"
out=$("${BIN[@]}" diagnose oom); assert_contains "排查OOM" "$out" "OOM"

# 6 场景：未知业务保护模式
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/unknown-business"
out=$("${BIN[@]}" check --plan)
assert_contains "保护模式" "$out" "保护模式"
assert_contains "SSH端口不猜" "$out" "猜"
assert_contains "已有Swap保留" "$out" "2048"

# 7 工具箱与搜索
unset VPSDAZI_FIXTURE_DIR
out=$("${BIN[@]}" toolbox); assert_contains "工具箱常用精选" "$out" "常用精选"
for name in "[11] 系统状态与磁盘" "[12] 网络检测与测速" "[13] 整机与硬件测评" "[14] SSH 与安全防护" "[15] 面板与应用安装" "[16] 内存与网络调优" "[17] 域名与 TLS 证书" "[18] 备份与数据迁移" "[10] 预留" "待验收"; do
  assert_contains "工具箱总览含 $name" "$out" "$name"
done
assert_not_contains "工具箱总览无三大类" "$out" "三大类"
assert_not_contains "工具箱总览无子类" "$out" "子类"
assert_not_contains "工具箱总览无 a/b/c" "$out" "a/b/c"
assert_contains "工具箱待验收标注" "$out" "待验收"
out=$("${BIN[@]}" toolbox 11); assert_contains "toolbox 11 状态与磁盘" "$out" "本机概览"
assert_contains "toolbox 11 含基础组件" "$out" "基础组件安装"
out=$("${BIN[@]}" toolbox 12); assert_contains "toolbox 12 网络检测" "$out" "IPQuality"
assert_contains "toolbox 12 含待验收流媒体" "$out" "RegionRestrictionCheck"
out=$("${BIN[@]}" toolbox 12); assert_contains "toolbox 12 含iperf3" "$out" "iperf3"
case "$out" in *backtrace*|*AutoTrace*) bad "toolbox 12 不混排计划接入" ;; *) ok "toolbox 12 不混排计划接入" ;; esac
out=$("${BIN[@]}" toolbox 15); assert_contains "toolbox 15 面板管理" "$out" "3x-ui"
out=$("${BIN[@]}" toolbox 10); assert_contains "toolbox 10 预留" "$out" "预留"
# 收尾五项：标题2行、60列双列、分类页常用只提示、10预留acme、NextTrace需root
out=$(COLUMNS=60 NO_COLOR=1 "${BIN[@]}" toolbox)
title_lines=$(printf '%s\n' "$out" | sed -n '1,3p')
assert_contains "工具箱标题第1行" "$title_lines" "常用 VPS 工具箱"
assert_contains "工具箱标题压2行后接常用精选" "$(printf '%s\n' "$out" | sed -n '3p')" "常用精选"
if printf '%s\n' "$out" | grep -q '\[11\] 系统状态与磁盘.*\[12\] 网络检测与测速'; then ok "60列分类双列"; else bad "60列分类双列"; fi
assert_contains "常用10标注acme建议未验收" "$out" "[10] 预留 — acme.sh 建议，未验收，不执行"
assert_contains "常用8 NextTrace标注需root" "$out" "NextTrace — 查看数据经过哪些网络节点（需root）"
out=$("${BIN[@]}" toolbox 12)
assert_contains "分类12常用02灰色提示" "$out" "IPQuality — 常用02"
assert_contains "分类12常用08灰色提示" "$out" "NextTrace — 常用08"
assert_contains "分类12提示不可重复执行" "$out" "不在此重复执行"
assert_not_contains "分类12常用不编号执行 IPQuality" "$out" "[1] IPQuality"
assert_not_contains "分类12常用不编号执行 NextTrace" "$out" "] NextTrace"
out=$("${BIN[@]}" toolbox 15); assert_contains "分类15常用01灰色提示" "$out" "3x-ui — 常用01"
out=$("${BIN[@]}" toolbox 10); assert_contains "toolbox 10 acme未验收" "$out" "建议 acme.sh，未验收"
out=$("${BIN[@]}" toolbox detail nexttrace); assert_contains "NextTrace详细卡需root" "$out" "权限：需要 root"
out=$("${BIN[@]}" toolbox 21); assert_contains "toolbox 21 高风险" "$out" "DD 重装系统"
out=$("${BIN[@]}" toolbox candidates); assert_contains "候选库含计划接入" "$out" "yabs"
assert_contains "候选库含待验收 unlock-media" "$out" "unlock-media"
assert_contains "候选库含待验收 warp" "$out" "（warp）"
assert_contains "候选库含高风险" "$out" "dd-reinstall"
out=$("${BIN[@]}" toolbox tcpquality)
for needle in "干什么" "何时用" "影响" "执行状态" "开始提示" "已审核但不开放执行"; do
  assert_contains "短版卡含$needle" "$out" "$needle"
done
assert_not_contains "短版卡无子类编号" "$out" "子类"
out=$("${BIN[@]}" toolbox detail tcpquality)
for needle in "做什么" "有什么好处" "坏处和代价" "适合" "不适合" "影响" "结果不能说明什么" "已审核但决定不开放执行"; do
  assert_contains "详细卡含$needle" "$out" "$needle"
done
assert_not_contains "说明卡无B级误导" "$out" "B 已审核"
out=$("${BIN[@]}" toolbox warp); assert_contains "warp 卡待验收关闭" "$out" "已审核但不开放执行"
out=$("${BIN[@]}" toolbox unlock-media); assert_contains "unlock-media 卡待验收关闭" "$out" "已审核但不开放执行"
out=$("${BIN[@]}" toolbox search 三网); assert_contains "搜索三网" "$out" "tcpquality"
out=$("${BIN[@]}" toolbox search 硬盘满); assert_contains "搜索硬盘满" "$out" "ncdu"
out=$("${BIN[@]}" toolbox search 不存在的词xyz); assert_contains "搜索无结果给提示" "$out" "换个说法"

# 8 收藏与记录（临时状态目录）
TMP=$(mktemp -d)
export VPSDAZI_STATE_DIR="$TMP/state"
out=$("${BIN[@]}" toolbox fav tcpquality); assert_contains "收藏成功" "$out" "已收藏"
out=$("${BIN[@]}" toolbox fav tcpquality); assert_contains "重复收藏提示" "$out" "已经收藏"
out=$("${BIN[@]}" toolbox); out=$("${BIN[@]}" toolbox fav); assert_contains "收藏计数显示" "$out" "tcpquality"
out=$("${BIN[@]}" toolbox fav); assert_contains "收藏列表显示" "$out" "tcpquality"
out=$("${BIN[@]}" history); assert_contains "无记录诚实说明" "$out" "尚无变更记录"
"${BIN[@]}" toolbox fav nosuch >/dev/null 2>&1; assert_exit "收藏未知工具退出码2" 2 $?
"${BIN[@]}" toolbox fav 'bad;id' >/dev/null 2>&1; assert_exit "收藏非法ID退出码2" 2 $?

# 9 菜单管道交互（只读导航；执行入口在管道下只给方案）
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
out=$(printf '1\n0\n' | "${BIN[@]}"); assert_contains "菜单1一条龙方案" "$out" "方案"
assert_contains "菜单1管道不执行" "$out" "没有交互终端"
out=$(printf '2\n0\n0\n' | "${BIN[@]}")
for name in "[1] 3x-ui" "[2] IPQuality" "[3] TcpQuality" "[4] NodeQuality" "[5] tcpfit" "[6] Cloudflare WARP" "[7] RegionRestrictionCheck" "[8] NextTrace" "[9] Speedtest" "[10] 预留" "[11] 系统状态与磁盘" "[12] 网络检测与测速" "[13] 整机与硬件测评" "[14] SSH 与安全防护" "[15] 面板与应用" "[16] 内存与网络调优" "[17] 域名与 TLS 证书" "[18] 备份与数据迁移" "[0] 返回"; do
  assert_contains "菜单2工具箱含 $name" "$out" "$name"
done
assert_not_contains "菜单2无三大类" "$out" "三大类"
assert_not_contains "菜单2无子类" "$out" "子类"
out=$(printf '2\n12\n0\n0\n0\n' | "${BIN[@]}"); assert_contains "菜单2分类12网络检测" "$out" "IPQuality"
out=$(printf '3\n0\n' | "${BIN[@]}"); assert_contains "菜单3非入口给提示" "$out" "输入 1 一条龙、2 工具箱、0 退出"
out=$(printf '4\n0\n' | "${BIN[@]}"); assert_contains "菜单4非入口给提示" "$out" "输入 1 一条龙、2 工具箱、0 退出"
out=$(printf 'h\n0\n' | "${BIN[@]}"); assert_contains "菜单h非入口给提示" "$out" "输入 1 一条龙、2 工具箱、0 退出"
out=$(printf '9\n0\n' | "${BIN[@]}"); assert_contains "菜单未知输入" "$out" "输入 1 一条龙、2 工具箱、0 退出"
out=$(printf '0\n' | "${BIN[@]}"); assert_contains "菜单退出" "$out" "再见"
out=$(printf '' | "${BIN[@]}"); assert_contains "EOF立即退出显示首页" "$out" "VPS 搭子"
unset VPSDAZI_FIXTURE_DIR

# 9b 首页 v2：只 1 一条龙 / 2 工具箱 / 0 退出，一行系统，无状态/提醒/推荐
HOME_TMP=$(mktemp -d)
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
export VPSDAZI_STATE_DIR="$HOME_TMP/first"
out=$(printf '0\n' | COLUMNS=80 NO_COLOR=1 "${BIN[@]}")
for name in "[1] 新机一条龙优化" "[2] 常用 VPS 工具箱" "[0] 退出" "Debian GNU/Linux 13" "请选择 [0-2]"; do
  assert_contains "首页含 $name" "$out" "$name"
done
for absent in "[3]" "[4]" "[h]" "状态：" "提醒：" "推荐：" "故障排查" "操作记录与恢复" "详细说明"; do
  assert_not_contains "首页无 $absent" "$out" "$absent"
done
case "$out" in *$'\033'*) bad "首页无颜色转义（NO_COLOR）" ;; *) ok "首页无颜色转义（NO_COLOR）" ;; esac
# 顺序：名称版本 → 一行系统 → [1] → [2] → [0]
order=$(printf '%s\n' "$out" | awk '
  /VPS 搭子 · vpsdazi/ && !a {a=NR}
  /Debian GNU\/Linux 13/ && !b {b=NR}
  /^  \[1\] 新机一条龙优化/ && !c {c=NR}
  /^  \[2\] 常用 VPS 工具箱/ && !d {d=NR}
  /^  \[0\] 退出/ && !e {e=NR}
  END {print (a<b && b<c && c<d && d<e) ? "ok" : "bad"}')
if [ "$order" = "ok" ]; then ok "首页顺序 名称→系统→1→2→0"; else bad "首页顺序"; fi
# 已完成/未完成/已有业务：首页不变，仍无状态提醒推荐
mkdir -p "$HOME_TMP/done"
printf 'saved_at=2026-01-01 00:00:00\n' > "$HOME_TMP/done/baseline.txt"
printf '2026-01-01 00:00:00|oneclick|finish|一条龙结束\n' > "$HOME_TMP/done/history.log"
out=$(printf '0\n' | VPSDAZI_STATE_DIR="$HOME_TMP/done" "${BIN[@]}")
assert_contains "首页已完成仍两入口" "$out" "[2] 常用 VPS 工具箱"
assert_not_contains "首页已完成无推荐" "$out" "推荐："
mkdir -p "$HOME_TMP/half"
printf '2026-01-01 00:00:00|timezone|write|test\n' > "$HOME_TMP/half/history.log"
out=$(printf '0\n' | VPSDAZI_STATE_DIR="$HOME_TMP/half" "${BIN[@]}")
assert_not_contains "首页未完成无推荐" "$out" "推荐："
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/unknown-business"
out=$(printf '0\n' | COLUMNS=80 NO_COLOR=1 VPSDAZI_STATE_DIR="$HOME_TMP/protect" "${BIN[@]}")
assert_contains "首页已有业务仍两入口" "$out" "[1] 新机一条龙优化"
assert_not_contains "首页已有业务无提醒" "$out" "提醒："
assert_not_contains "首页已有业务无状态" "$out" "状态："
rm -rf "$HOME_TMP"
unset VPSDAZI_FIXTURE_DIR VPSDAZI_STATE_DIR

# 10 全部症状可达
for s in slow disk panel line ssh ipv6 reboot oom; do
  out=$("${BIN[@]}" diagnose "$s"); assert_contains "症状 $s 四段" "$out" "要不要管"
done

# 11 只读保证：只读入口运行前后仓库文件不变（收藏只写状态目录）
before=$(find . -type f -not -path './.github/*' | sort | md5sum)
"${BIN[@]}" status >/dev/null; "${BIN[@]}" check --plan >/dev/null; "${BIN[@]}" toolbox >/dev/null
"${BIN[@]}" ports >/dev/null; "${BIN[@]}" report >/dev/null; printf '3\n2\n0\n0\n' | "${BIN[@]}" >/dev/null
after=$(find . -type f -not -path './.github/*' | sort | md5sum)
if [ "$before" = "$after" ]; then ok "只读保证：只读入口不新增仓库文件"; else bad "只读保证"; fi

# 12 端口视图与脱敏报告
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
out=$("${BIN[@]}" ports)
for needle in "服务与端口视图" "外部可达" "未知"; do
  assert_contains "ports 含$needle" "$out" "$needle"
done
out=$("${BIN[@]}" report)
for needle in "脱敏诊断报告" "不含密码"; do
  assert_contains "report 含$needle" "$out" "$needle"
done
case "$out" in *subscription*|*"BEGIN "*"PRIVATE"*) bad "report 不含敏感内容" ;; *) ok "report 不含敏感内容" ;; esac
unset VPSDAZI_FIXTURE_DIR

# 13 README 与正式版一致
for cmd in "vpsdazi status" "vpsdazi check" "vpsdazi toolbox" "vpsdazi run" "vpsdazi history" "vpsdazi diagnose" "vpsdazi update"; do
  if grep -q "$cmd" README.md; then ok "README含 $cmd"; else bad "README含 $cmd"; fi
done
if grep -q "bash install.sh --local" README.md && ! grep -q "raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh" README.md; then ok "README 本地发行包安装且无浮动main一行命令"; else bad "README 本地安装说明"; fi
if grep -q "支持版本" README.md; then ok "README 支持版本"; else bad "README 支持版本"; fi
if grep -q -- "--rollback" README.md; then ok "README 回滚说明"; else bad "README 回滚说明"; fi
if grep -q "MIT" README.md; then ok "README MIT"; else bad "README MIT"; fi
if grep -q "只读预览" README.md; then bad "README 无只读预览旧表述"; else ok "README 无只读预览旧表述"; fi
for name in "[1] 新机一条龙优化" "[2] 常用 VPS 工具箱" "vpsdazi update --check" "3x-ui" "Speedtest CLI"; do
  if grep -qF "$name" README.md; then ok "README含 $name"; else bad "README含 $name"; fi
done
for absent in "[3] VPS故障排查" "[4] 操作记录与恢复" "[h] 详细说明"; do
  if grep -qF "$absent" README.md; then bad "README无旧入口 $absent"; else ok "README无旧入口 $absent"; fi
done
# README 收尾：首页预览提前（安装之前；真实截图待验收后补入，不引用不存在的图片）、分类编号表、候选警告只首屏一处（一个引用块）
shot_line=$(grep -n '^\[1\] 新机一条龙优化' README.md | head -n1 | cut -d: -f1)
install_line=$(grep -n '^## 安装与启动' README.md | head -n1 | cut -d: -f1)
if [ -n "$shot_line" ] && [ -n "$install_line" ] && [ "$shot_line" -lt "$install_line" ]; then ok "README首页预览在安装之前"; else bad "README首页预览提前（预览$shot_line 安装$install_line）"; fi
for row in '| 11 | 系统状态与磁盘 |' '| 12 | 网络检测与测速 |' '| 18 | 备份与数据迁移 |' '| 10 | 预留 | 建议 acme.sh，未验收，不执行 |' 'NextTrace | 路由追踪，需 root'; do
  if grep -qF "$row" README.md; then ok "README分类编号表含 $row"; else bad "README分类编号表含 $row"; fi
done
warn_blocks=$(grep -c '^> ' README.md || true)
if [ "$warn_blocks" -eq 1 ]; then ok "README警告只首屏一处"; else bad "README警告只首屏一处（引用块 $warn_blocks 处）"; fi
if grep -q "MIT License" LICENSE; then ok "LICENSE MIT"; else bad "LICENSE MIT"; fi
for wf in ci integration upstream-check release; do
  if [ -f ".github/workflows/$wf.yml" ]; then ok "工作流 $wf 存在"; else bad "工作流 $wf 存在"; fi
done

# 13b 版本一致性：以 bin VPSDAZI_VERSION 为基准，install/README/CHANGELOG 顶部必须一致。
# 升版期间四处未同步时本段会失败（预期，逼四处一起升）；确需临时跳过用
# VPSDAZI_SKIP_VERSION_CHECK=1 并在报告注明，不得长期跳过。
install_ver=$(sed -n 's/^VPSDAZI_RELEASE_VERSION="\(.*\)"/\1/p' install.sh | head -n1)
readme_ver=$(sed -n '1s/.*vpsdazi \([0-9][0-9.]*\).*/\1/p' README.md)
changelog_ver=$(sed -n 's/^## \([0-9][0-9.]*\).*/\1/p' CHANGELOG.md | head -n1)
if [ "${VPSDAZI_SKIP_VERSION_CHECK:-}" = "1" ]; then
  echo "skip - 版本一致性检查被 VPSDAZI_SKIP_VERSION_CHECK=1 跳过（bin=$bin_ver install=$install_ver README=$readme_ver CHANGELOG=$changelog_ver，升版后必须去掉跳过重跑）"
else
  if [ -n "$bin_ver" ] && [ "$install_ver" = "$bin_ver" ]; then ok "版本一致 install=$bin_ver"; else bad "版本一致 install（bin=$bin_ver install=$install_ver）"; fi
  if [ -n "$bin_ver" ] && [ "$readme_ver" = "$bin_ver" ]; then ok "版本一致 README=$bin_ver"; else bad "版本一致 README（bin=$bin_ver README=$readme_ver）"; fi
  if [ -n "$bin_ver" ] && [ "$changelog_ver" = "$bin_ver" ]; then ok "版本一致 CHANGELOG 顶部=$bin_ver"; else bad "版本一致 CHANGELOG 顶部（bin=$bin_ver CHANGELOG=$changelog_ver）"; fi
fi
if grep -q 'V0\.1' README.md; then bad "README 无 V0.1 旧文案"; else ok "README 无 V0.1 旧文案"; fi

# UI Logo 宽度降级与无色
for w in 80 60 40; do
  out=$(COLUMNS=$w NO_COLOR=1 bash -c 'source core/ui.sh; ui_logo')
  assert_contains "Logo ${w}列含品牌" "$out" "VPS 搭子"
done
out=$(COLUMNS=30 NO_COLOR=1 bash -c 'source core/ui.sh; ui_logo')
assert_contains "Logo 窄屏纯文本" "$out" "VPSDAZI"
case "$out" in *$'\033'*) bad "Logo 无色无转义" ;; *) ok "Logo 无色无转义" ;; esac
# Logo 行宽不超终端列数（按字符数计，中文副标题行除外只查字符画行）
for w in 80 60 52 51 40; do
  over=$(COLUMNS=$w NO_COLOR=1 bash -c 'source core/ui.sh; ui_logo' | LC_ALL=C.UTF-8 awk -v w="$w" 'length($0)>w && $0 !~ /搭子|工具箱|─/ {c++} END{print c+0}')
  if [ "$over" = "0" ]; then ok "Logo ${w}列不溢出"; else bad "Logo ${w}列不溢出（$over 行超宽）"; fi
done
out=$(COLUMNS=80 NO_COLOR=1 bash -c 'source core/ui.sh; ui_logo')
assert_contains "Logo 副标题分行" "$out" "VPS 搭子 · vpsdazi"
assert_contains "Logo 说明行含版本" "$out" "公共预览"

rm -rf "$TMP"
unset VPSDAZI_STATE_DIR


# 首页一屏约 16 行、80/60/40 无超宽（显示宽：中文双宽）
for w in 80 60 40; do
  out=$(printf '0\n' | COLUMNS=$w NO_COLOR=1 VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new" VPSDAZI_STATE_DIR="$(mktemp -d)" "${BIN[@]}")
  home_lines=$(printf '%s\n' "$out" | sed -n '1,/\[0\] 退出/p' | wc -l)
  over=$(printf '%s\n' "$out" | sed -n '1,/\[0\] 退出/p' | LC_ALL=C.UTF-8 awk -v w="$w" '{n=0; for(i=1;i<=length($0);i++){c=substr($0,i,1); n+=(c ~ /[ -~]/ || c=="─" || c=="●" || c=="○")?1:2} if(n>w) c2++} END{print c2+0}')
  if [ "$over" = "0" ]; then ok "首页 ${w}列无超宽"; else bad "首页 ${w}列无超宽（$over 行）"; fi
  if [ "$w" = "80" ]; then
    if [ "$home_lines" -ge 14 ] && [ "$home_lines" -le 20 ]; then ok "首页一屏行数 $home_lines"; else bad "首页一屏行数 $home_lines"; fi
    assert_contains "首页一行系统" "$out" "Debian GNU/Linux 13"
    for lbl in "状态：" "提醒：" "推荐："; do assert_not_contains "首页无摘要 $lbl" "$out" "$lbl"; done
  fi
done
# 已开放条目不含计划接入；只读确认分流；SSH 回滚同步 ufw delete
if awk -F'\t' '!/^#/ && ($16=="reviewed"||$16=="restricted"||$16=="enabled") && $0 ~ /计划接入/{f=1} END{exit f}' catalog/tools.tsv; then ok "已开放条目无计划接入字样"; else bad "已开放条目无计划接入字样"; fi
if grep -q 'xui|tcpfit|nodequality|netquality|hardwarequality|warp|unlock-media) danger=1' core/toolbox.sh && grep -q '测速耗流量，这是危险确认' core/toolbox.sh && grep -q '普通工具选了就直接运行' core/toolbox.sh; then ok "普通直跑/受限与耗流量危险确认"; else bad "确认分流"; fi
if grep -q '_exec_ssh_port_rollback' core/exec.sh && grep -q 'ufw delete allow'  core/exec.sh; then ok "SSH回滚同步ufw delete"; else bad "SSH回滚ufw"; fi

if grep -q -- '--rsh' core/toolbox.sh && grep -q '不透传' core/toolbox.sh; then ok "rsync危险参数不透传"; else bad "rsync危险参数"; fi
if grep -q '不要在重要业务机上运行' core/toolbox.sh && grep -q '二次下载的内容无法校验' core/toolbox.sh; then ok "受限工具直白确认文案"; else bad "受限确认文案"; fi
if grep -q 'CVE' .github/workflows/upstream-check.yml; then ok "upstream xui CVE提醒"; else bad "upstream CVE"; fi
if [ -f catalog/locks.tsv ] && grep -q 'locks.tsv' core/toolbox.sh; then ok "locks.tsv单一数据源"; else bad "locks.tsv"; fi

if grep -q 'DPkg::Lock::Timeout=60' core/exec.sh; then ok "apt锁等待60秒"; else bad "apt锁"; fi
if grep -q 'Fail2ban jail 端口已同步' core/exec.sh; then ok "改端口同步fail2ban"; else bad "fail2ban同步"; fi
if grep -q 'gai.conf' core/diagnostics.sh && grep -q 'D_GAI_IPV4_PREF' core/detect.sh; then ok "双栈IPv6线索"; else bad "gai线索"; fi
if grep -q '查 IP、测线路、跑分、安装应用' core/ui.sh bin/vpsdazi; then ok "首页工具箱直达文案"; else bad "场景直达"; fi
if grep -q 'tool_interpret' core/toolbox.sh; then ok "工具判读模板"; else bad "判读模板"; fi
if grep -q 'curl -fsI' .github/workflows/upstream-check.yml; then ok "upstream锁定URL可达"; else bad "upstream URL"; fi
if grep -q 'ssh-keygen -t ed25519' core/exec.sh; then ok "公钥电脑端命令"; else bad "公钥命令"; fi
if grep -q '127.0.0.1 的服务只能本机' core/exec.sh; then ok "UFW人话解释"; else bad "UFW人话"; fi
# swap 在 apt-upgrade 前（plan_actions 顺序）
swap_line=$(grep -n '内存兜底' core/rules.sh | tail -1 | cut -d: -f1)
apt_line=$(grep -n 'apt-upgrade|' core/rules.sh | head -1 | cut -d: -f1)
if [ "$swap_line" -lt "$apt_line" ]; then ok "Swap提前到apt-upgrade前"; else bad "Swap顺序 $swap_line/$apt_line"; fi

# 14 子测试串联：检测 / 执行 / 安装器 / 工具箱
for sub in test-detect test-exec test-install test-toolbox; do
  echo ""
  echo "== 子测试 $sub =="
  if bash "tests/$sub.sh"; then ok "子测试 $sub"; else bad "子测试 $sub"; fi
done

echo ""
echo "总入口通过 $PASS，失败 $FAIL（子测试数字见上方各段）"
[ "$FAIL" -eq 0 ]
