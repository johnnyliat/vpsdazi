#!/usr/bin/env bash
# vpsdazi 测试总入口：可重复运行。
# 覆盖语法、目录、CLI、场景、菜单、搜索、只读保证、README 一致性，
# 并串联检测/执行/安装器/工具箱/命令/黄金屏/故障注入/兼容矩阵子测试。
# 全部在临时目录和假命令下跑，不改真实系统、不联网下载第三方脚本。
#
# 测试统计口径（避免数字混淆，汇报时按此引用）：
# - 「总入口通过 N」只数本文件自己的断言，子测试整体各计 1 项
#   （子测试全过记 1 通过、任一失败记 1 失败）；
# - 每个子测试另有自己的「通过 M」内部计数，只在该子测试段内有效；
# - 两者不能相加冒充总断言数，也不能只报总入口数掩盖子测试内部失败：
#   汇报须同时给总入口数与失败子测试的内部数（如总入口 549/7 时
#   须说明 7 里含哪几个子测试整体失败、其内部各失败几项）。
set -u
# BASH_ENV/ENV 会被每个子 bash 启动时自动 source，污染被测程序与
# 子测试的环境（甚至改函数/变量）；入口先清掉，不向子进程传播。
unset BASH_ENV ENV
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
SCRIPTS=(bin/vpsdazi core/detect.sh core/state.sh core/rules.sh core/diagnostics.sh core/exec.sh core/toolbox.sh core/ui.sh core/commands.sh install.sh scripts/gen-manifest.sh scripts/check-release.sh scripts/check-upstreams.sh scripts/test-safety-net.sh tests/run.sh tests/test-detect.sh tests/test-exec.sh tests/test-install.sh tests/test-toolbox.sh tests/test-commands.sh tests/test-golden.sh tests/test-fault.sh tests/test-compat.sh tests/test-safety.sh tests/test-v6-regression.sh tests/test-v61-regression.sh tests/test-v703-group1.sh tests/test-v703-group2.sh tests/test-v703-group3.sh tests/test-v703-seams.sh tests/test-v704.sh tests/test-v705.sh tests/test-v706.sh tests/test-v707.sh)
for f in "${SCRIPTS[@]}"; do
  if bash -n "$f" 2>/dev/null; then ok "bash -n $f"; else bad "bash -n $f"; fi
done
if [ -n "${CI:-}" ]; then
  echo "skip - CI 已有独立 shellcheck 步骤，总入口不重复跑（覆盖不变）"
elif command -v shellcheck >/dev/null 2>&1; then
  # 静态检查跟随 source 一起查；逐文件跑降低峰值内存（全量一次跑
  # 在小内存机器上会被 OOM 杀掉，覆盖范围不变）
  _sc_ok=1
  for f in "${SCRIPTS[@]}"; do
    # bin/vpsdazi 跟随全部 core 一起查峰值内存过高（小内存机器 OOM）；
    # core 已逐文件 -x 查过，入口只豁免未跟随提示 SC1091
    if [ "$f" = "bin/vpsdazi" ]; then shellcheck --exclude=SC1091 "$f" || _sc_ok=0
    else shellcheck -x "$f" || _sc_ok=0; fi
  done
  if [ "$_sc_ok" = 1 ]; then ok "shellcheck 全部脚本"; else bad "shellcheck 全部脚本"; fi
else
  echo "skip - shellcheck 未安装，只做 bash -n"
fi

# 2 工具目录：22 列、ID 唯一、执行状态合法、常用工具与分类（5.1.0 共 44 个，含 s-ui）
if awk -F'\t' '!/^#/{ if (NF!=22) exit 1; for(i=1;i<=22;i++) if($i=="") exit 1 }' catalog/tools.tsv; then
  ok "工具卡字段齐全（22字段非空）"
else bad "工具卡字段齐全"; fi
dup=$(awk -F'\t' '!/^#/{print $1}' catalog/tools.tsv | sort | uniq -d | wc -l | tr -d ' ')
if [ "$dup" -eq 0 ]; then ok "工具 ID 唯一"; else bad "工具 ID 唯一（重复 $dup）"; fi
if awk -F'\t' '!/^#/{ if ($16!="enabled" && $16!="reviewed" && $16!="restricted" && $16!="reviewed-closed" && $16!="reference" && $16!="disabled") exit 1 }' catalog/tools.tsv; then
  ok "execution_status 合法值"
else bad "execution_status 合法值"; fi
for id in xui ipquality acme; do
  st=$(awk -F'\t' -v id="$id" '$1==id{print $16}' catalog/tools.tsv)
  if [ "$st" = "reviewed" ]; then ok "我的常用 $id 官方最新版可执行"; else bad "我的常用 $id 状态（实际 $st）"; fi
done
# 5.1.0：全部工具开放（restricted 单独确认 + 内置 enabled，含新增 s-ui），
# 只有高风险 DD/换内核仍隔离 disabled；不再有待验收关闭状态。
for id in tcpquality nodequality tcpfit warp unlock-media netquality hardwarequality yabs ecs docker caddy nezha ddns restic rclone sui; do
  st=$(awk -F'\t' -v id="$id" '$1==id{print $16}' catalog/tools.tsv)
  if [ "$st" = "restricted" ]; then ok "单独确认 $id"; else bad "单独确认 $id（实际 $st）"; fi
done
for id in ssh-key fail2ban; do
  st=$(awk -F'\t' -v id="$id" '$1==id{print $16}' catalog/tools.tsv)
  if [ "$st" = "enabled" ]; then ok "内置开放 $id"; else bad "内置开放 $id（实际 $st）"; fi
done
for id in dd-reinstall kernel-change; do
  st=$(awk -F'\t' -v id="$id" '$1==id{print $16}' catalog/tools.tsv)
  if [ "$st" = "disabled" ]; then ok "高风险仍隔离 $id"; else bad "高风险仍隔离 $id（实际 $st）"; fi
done
rows=$(awk '!/^#/' catalog/tools.tsv | wc -l | tr -d ' ')
if [ "$rows" -eq 44 ]; then ok "catalog 共 44 个工具"; else bad "catalog 共 44 个工具（实际 $rows）"; fi
cats=$(awk -F'\t' '!/^#/{print $2}' catalog/tools.tsv | sort -u | wc -l | tr -d ' ')
if [ "$cats" -eq 10 ]; then ok "工具箱九大分类加高风险共十个编号"; else bad "工具箱分类编号数（实际 $cats）"; fi
if awk -F'\t' '!/^#/ && $2 !~ /^(0[1-9]|10)$/ {exit 1}' catalog/tools.tsv; then
  ok "category 只存 01-10 编号"
else bad "category 只存 01-10 编号"; fi
for pair in overview:01 apt-base:01 ipquality:02 tcpquality:03 iperf3:03 vnstat:03 speedtest:03 nodequality:04 ssh-key:05 xui:06 sui:06 warp:07 dns-cert:08 backup-local:09 dd-reinstall:10; do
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
# 受限工具已开放，但非交互终端仍拒绝（危险确认不能被管道绕过）
for id in warp unlock-media tcpquality nodequality tcpfit yabs ecs docker caddy nezha ddns restic rclone acme sui; do
  out=$(VPSDAZI_SYSROOT="$RUN_TMP/sysroot" VPSDAZI_STATE_DIR="$RUN_TMP/state" "${BIN[@]}" run "$id" </dev/null 2>&1); rc=$?
  assert_exit "run $id 非tty拒绝" 2 "$rc"
  assert_contains "run $id 非tty说明" "$out" "交互终端"
done
out=$(VPSDAZI_SYSROOT="$RUN_TMP/sysroot" VPSDAZI_STATE_DIR="$RUN_TMP/state" "${BIN[@]}" run warp </dev/null 2>&1)
assert_contains "run warp 二次下载如实标注" "$out" "会下载后续内容"
out=$("${BIN[@]}" run dd-reinstall 2>&1); rc=$?; assert_exit "run 高风险工具拒绝执行" 2 "$rc"
assert_contains "run 高风险隔离说明" "$out" "高风险隔离"
out=$("${BIN[@]}" run dns-cert 'bad_domain!' 2>&1); rc=$?; assert_exit "run 额外参数透传（域名校验）" 2 "$rc"
assert_contains "run 参数透传到工具" "$out" "域名格式不对"

# 4 场景：Debian13 新机（方案预览 + 管道执行被拒）
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
out=$("${BIN[@]}" status); assert_contains "debian13 status 系统" "$out" "Debian GNU/Linux 13"
out=$("${BIN[@]}" check --plan)
assert_contains "check --plan 七模块方案" "$out" "VPS 新机一条龙优化 · 本机方案"
assert_not_contains "check --plan 无未配置旧词" "$out" "未配置"
assert_contains "check --plan 建议时区" "$out" "Asia/Shanghai"
assert_contains "check --plan 只读预览" "$out" "只读预览，未执行系统修改"
assert_contains "check --plan 规则一句" "$out" "每步回车选推荐"
assert_not_contains "check --plan 不剧透防火墙放行" "$out" "防火墙默认放行"
assert_not_contains "check --plan 不剧透 SSH 端口" "$out" "不猜 22"
assert_not_contains "check --plan 无只放行SSH旧口径" "$out" "只放行 SSH 实际端口"
assert_contains "check --plan 极简基础包" "$out" "极简基础包缺：curl wget ufw"
out=$(printf '' | "${BIN[@]}" check); assert_contains "check 管道只给方案不执行" "$out" "没有交互终端"

# 5 场景：Ubuntu 旧机满盘 OOM
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/ubuntu-old"
out=$("${BIN[@]}" check --plan)
assert_contains "ubuntu 方案规则一句" "$out" "每步回车选推荐"
assert_contains "满盘建议" "$out" "90%"
assert_contains "inode 建议" "$out" "88%"
assert_not_contains "方案表头无无关3x-ui句" "$out" "已有 3x-ui"
assert_contains "Docker绕UFW提示" "$out" "绕过 UFW"
out=$("${BIN[@]}" diagnose disk); assert_contains "排查硬盘线索" "$out" "发现的线索"
assert_contains "排查硬盘下一步" "$out" "下一步"
out=$("${BIN[@]}" diagnose oom); assert_contains "排查OOM" "$out" "OOM"

# 6 场景：未知业务保护模式
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/unknown-business"
out=$("${BIN[@]}" check --plan)
assert_contains "已有业务判定依据与模式" "$out" "当前推荐模式：已有业务"
assert_contains "已有业务判定依据列明" "$out" "这台机器已有业务"
assert_contains "SSH端口不猜" "$out" "猜"
assert_contains "已有Swap保留" "$out" "2048"

# 7 工具箱与搜索
unset VPSDAZI_FIXTURE_DIR
out=$("${BIN[@]}" toolbox); assert_contains "工具箱常用精选" "$out" "常用精选"
_tb_lines=$(NO_COLOR=1 COLUMNS=80 VPSDAZI_TEST_MODE=1 bash bin/vpsdazi toolbox | wc -l)
if [ "$_tb_lines" -le 28 ]; then ok "工具箱列表80列不超过28行（实际 $_tb_lines）"; else bad "工具箱列表80列不超过28行（实际 $_tb_lines）"; fi
for name in "[11] 系统状态与磁盘" "[12] 网络检测与测速" "[13] 整机与硬件测评" "[14] SSH 与安全防护" "[15] 面板与应用安装" "[16] 内存与网络调优" "[17] 域名与 TLS 证书" "[18] 备份与数据迁移" "[10] acme.sh"; do
  assert_contains "工具箱总览含 $name" "$out" "$name"
done
assert_not_contains "工具箱总览无三大类" "$out" "三大类"
assert_not_contains "工具箱总览无子类" "$out" "子类"
assert_not_contains "工具箱总览无 a/b/c" "$out" "a/b/c"
assert_not_contains "工具箱总览无待验收" "$out" "待验收"
assert_not_contains "工具箱总览无预留" "$out" "预留"
out=$("${BIN[@]}" toolbox 11); assert_contains "toolbox 11 状态与磁盘" "$out" "本机概览"
assert_contains "toolbox 11 含基础组件" "$out" "基础组件安装"
# 菜单去重：常用精选已有工具不在分类里再列，每个工具只有一个入口
out=$("${BIN[@]}" toolbox 12); assert_contains "toolbox 12 网络检测" "$out" "NetQuality"
assert_contains "toolbox 12 含iperf3" "$out" "iperf3"
assert_contains "toolbox 12 含MTR" "$out" "MTR"
for dup in IPQuality NextTrace Speedtest TcpQuality 流媒体解锁检测; do
  assert_not_contains "toolbox 12 常用不在分类重复 $dup" "$out" "$dup"
done
case "$out" in *backtrace*|*AutoTrace*) bad "toolbox 12 不混排计划接入" ;; *) ok "toolbox 12 不混排计划接入" ;; esac
out=$("${BIN[@]}" toolbox 15); assert_contains "toolbox 15 面板与应用" "$out" "Docker"
assert_contains "toolbox 15 含Caddy" "$out" "Caddy"
assert_contains "toolbox 15 含哪吒" "$out" "哪吒监控"
assert_contains "toolbox 15 含s-ui" "$out" "s-ui"
assert_not_contains "toolbox 15 常用不在分类重复 3x-ui" "$out" "3x-ui"
out=$("${BIN[@]}" toolbox 13); assert_contains "toolbox 13 含YABS" "$out" "YABS"
assert_contains "toolbox 13 含ECS" "$out" "融合怪 ECS"
assert_contains "toolbox 13 含HardwareQuality" "$out" "HardwareQuality"
assert_not_contains "toolbox 13 常用不在分类重复 NodeQuality" "$out" "NodeQuality"
out=$("${BIN[@]}" toolbox 16); assert_contains "toolbox 16 含BBR" "$out" "BBR"
assert_not_contains "toolbox 16 常用不在分类重复 tcpfit" "$out" "tcpfit"
assert_not_contains "toolbox 16 常用不在分类重复 WARP" "$out" "WARP"
out=$("${BIN[@]}" toolbox 17); assert_contains "toolbox 17 含ddns-go" "$out" "ddns-go"
assert_not_contains "toolbox 17 常用不在分类重复 acme.sh" "$out" "acme.sh"
out=$("${BIN[@]}" toolbox 18); assert_contains "toolbox 18 含restic" "$out" "restic"
assert_contains "toolbox 18 含rclone" "$out" "rclone"
out=$("${BIN[@]}" toolbox 10); assert_contains "toolbox 10 常用acme" "$out" "[10] acme.sh"
# 收尾：标题2行、60列双列、分类不重复常用、常用10 acme、NextTrace需root
out=$(COLUMNS=60 NO_COLOR=1 "${BIN[@]}" toolbox)
title_lines=$(printf '%s\n' "$out" | sed -n '1,3p')
assert_contains "工具箱标题第1行" "$title_lines" "VPS 常用脚本大合集"
assert_contains "工具箱标题压2行后接常用精选" "$(printf '%s\n' "$out" | sed -n '3p')" "常用精选"
if printf '%s\n' "$out" | grep -q '\[11\] 系统状态与磁盘.*\[12\] 网络检测与测速'; then ok "60列分类双列"; else bad "60列分类双列"; fi
assert_contains "常用10 acme" "$out" "[10] acme.sh"
assert_contains "常用8 NextTrace" "$out" "[8] NextTrace"
out=$("${BIN[@]}" toolbox 12)
assert_not_contains "分类12常用不重复 IPQuality" "$out" "IPQuality"
assert_not_contains "分类12常用不重复 NextTrace" "$out" "NextTrace"
out=$("${BIN[@]}" toolbox 15); assert_not_contains "分类15常用不重复 3x-ui" "$out" "3x-ui"
assert_contains "分类15含s-ui唯一入口" "$out" "s-ui"
out=$("${BIN[@]}" toolbox 10); assert_contains "toolbox 10 acme证书" "$out" "申请和自动续期 HTTPS 证书"
out=$("${BIN[@]}" toolbox detail nexttrace); assert_contains "NextTrace详细卡需root" "$out" "权限：需要 root"
out=$("${BIN[@]}" toolbox 21); assert_contains "toolbox 21 高风险" "$out" "DD 重装系统"
out=$("${BIN[@]}" toolbox candidates); assert_contains "候选库含高风险" "$out" "dd-reinstall"
assert_contains "候选库含换内核" "$out" "kernel-change"
assert_contains "候选库高风险隔离标注" "$out" "高风险隔离"
for opened in yabs warp unlock-media; do
  assert_not_contains "候选库不含已开放 $opened" "$out" "$opened"
done
out=$("${BIN[@]}" toolbox tcpquality)
for needle in "干什么" "何时用" "影响" "执行状态" "开始提示" "官方命令原样" "测速与报告当场询问" "官方最新版，运行前单独确认"; do
  assert_contains "短版卡含$needle" "$out" "$needle"
done
assert_not_contains "短版卡无子类编号" "$out" "子类"
assert_not_contains "短版卡无锁定旧口径" "$out" "锁定"
assert_not_contains "短版卡无不上传报告旧口径" "$out" "不上传报告"
out=$("${BIN[@]}" toolbox detail tcpquality)
for needle in "做什么" "有什么好处" "坏处和代价" "适合" "不适合" "影响" "结果不能说明什么" "官方 runTcpQuality.sh 无参原样运行" "测速与报告以原生流程当场询问为准"; do
  assert_contains "详细卡含$needle" "$out" "$needle"
done
assert_not_contains "说明卡无B级误导" "$out" "B 已审核"
assert_not_contains "详细卡无锁定旧口径" "$out" "锁定"
assert_not_contains "详细卡无测速模式旧口径" "$out" "测速模式"
out=$("${BIN[@]}" toolbox sui); assert_contains "sui 卡官方install无参最新版" "$out" "官方 install.sh 无参装最新版"
assert_contains "sui 卡sing-box面板" "$out" "sing-box"
out=$("${BIN[@]}" toolbox detail ipquality); assert_contains "ipquality详细卡官方交互入口-I" "$out" "Check.Place -I 原样运行"
assert_not_contains "ipquality详细卡无隐私模式旧口径" "$out" "隐私模式"
out=$("${BIN[@]}" toolbox warp); assert_contains "warp 卡单独确认" "$out" "单独确认"
out=$("${BIN[@]}" toolbox unlock-media); assert_contains "unlock-media 卡直接运行" "$out" "直接运行"
out=$("${BIN[@]}" toolbox acme); assert_contains "acme 卡证书" "$out" "acme.sh"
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
for name in "[1] 3x-ui" "[2] IPQuality" "[3] TcpQuality" "[4] NodeQuality" "[5] tcpfit" "[6] Cloudflare WARP" "[7] 流媒体解锁检测 (RegionRestrictionCheck)" "[8] NextTrace" "[9] Speedtest" "[10] acme.sh" "[11] 系统状态与磁盘" "[12] 网络检测与测速" "[13] 整机与硬件测评" "[14] SSH 与安全防护" "[15] 面板与应用" "[16] 内存与网络调优" "[17] 域名与 TLS 证书" "[18] 备份与数据迁移" "[0] 返回"; do
  assert_contains "菜单2工具箱含 $name" "$out" "$name"
done
assert_not_contains "菜单2无三大类" "$out" "三大类"
assert_not_contains "菜单2无子类" "$out" "子类"
out=$(printf '2\n12\n0\n0\n0\n' | "${BIN[@]}"); assert_contains "菜单2分类12网络检测" "$out" "NetQuality"
out=$(printf '3\n0\n0\n' | "${BIN[@]}"); assert_contains "菜单3命令合集" "$out" "VPS 日常运维命令集"
assert_contains "菜单3七分类" "$out" "07 SSH、安全与时间"
out=$(printf '4\n0\n' | "${BIN[@]}"); assert_contains "菜单4非入口给提示" "$out" "输入 1 VPS 新机一条龙优化"
assert_contains "菜单4提示含U/h/0" "$out" "U 卸载、h 详细说明、0 退出"
out=$(printf 'h\n\n0\n' | "${BIN[@]}"); assert_contains "菜单h详细说明入口" "$out" "详细说明（vpsdazi"
out=$(printf '9\n0\n' | "${BIN[@]}"); assert_contains "菜单未知输入" "$out" "输入 1 VPS 新机一条龙优化"
assert_contains "菜单未知提示含U/h/0" "$out" "U 卸载、h 详细说明、0 退出"
out=$(printf '0\n' | "${BIN[@]}"); assert_contains "菜单退出" "$out" "再见"
out=$(printf '' | "${BIN[@]}"); assert_contains "EOF立即退出显示首页" "$out" "VPS搭子"
unset VPSDAZI_FIXTURE_DIR

# 9b 首页 v2：只 1 一条龙 / 2 工具箱 / 0 退出，一行系统，无状态/提醒/推荐
HOME_TMP=$(mktemp -d)
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
export VPSDAZI_STATE_DIR="$HOME_TMP/first"
out=$(printf '0\n' | COLUMNS=80 NO_COLOR=1 "${BIN[@]}")
for name in "[1]  VPS 新机一条龙优化" "[2]  VPS 常用脚本大合集" "[3]  VPS 日常运维命令集" "[0] 退出" "[U] 卸载" "Debian GNU/Linux 13"; do
  assert_contains "首页含 $name" "$out" "$name"
done
for info in "OS      : Debian GNU/Linux 13" "Kernel  : 6.12     BBR : 未开" "Memory  : 2.0 GB   Disk: 40 GB（已用 20%）" "SSH     : 端口 22" "GitHub  : https://github.com/johnnyliat/vpsdazi" "TG      : https://t.me/JohnnyMsgBot" "从 新 机 开 箱"; do
  assert_contains "首页信息区 $info" "$out" "$info"
done
assert_not_contains "首页无急救行" "$out" "急救"
if printf '%s' "$out" | grep -Eq '请选择 \[0-[0-9]+/U\]'; then ok "首页提示行含 U"; else bad "首页提示行含 U"; fi
_u_line=$(printf '%s\n' "$out" | grep -n '\[U\] 卸载' | cut -d: -f1)
_0_line=$(printf '%s\n' "$out" | grep -n '\[0\] 退出' | cut -d: -f1)
if [ -n "$_u_line" ] && [ -n "$_0_line" ] && [ "$_u_line" -eq "$_0_line" ]; then ok "卸载U与退出同一行最底下"; else bad "卸载U位置 $_0_line/$_u_line"; fi
for absent in "[4]" "[h]" "状态：" "提醒：" "推荐：" "故障排查" "操作记录与恢复" "详细说明"; do
  assert_not_contains "首页无 $absent" "$out" "$absent"
done
case "$out" in *$'\033'*) bad "首页无颜色转义（NO_COLOR）" ;; *) ok "首页无颜色转义（NO_COLOR）" ;; esac
# 顺序：名称版本 → 一行系统 → [1] → [2] → [3] → [0]
order=$(printf '%s\n' "$out" | awk '
  /VPS搭子/ && !a {a=NR}
  /Debian GNU\/Linux 13/ && !b {b=NR}
  /^  \[1\]  VPS 新机一条龙优化/ && !c {c=NR}
  /^  \[2\]  VPS 常用脚本大合集/ && !d {d=NR}
  /^  \[3\]  VPS 日常运维命令集/ && !e {e=NR}
  /^  \[0\] 退出/ && !f {f=NR}
  END {print (a<b && b<c && c<d && d<e && e<f) ? "ok" : "bad"}')
if [ "$order" = "ok" ]; then ok "首页顺序 名称→系统→1→2→3→0"; else bad "首页顺序"; fi
# 已完成/未完成/已有业务：首页不变，仍无状态提醒推荐
mkdir -p "$HOME_TMP/done"
printf 'saved_at=2026-01-01 00:00:00\n' > "$HOME_TMP/done/baseline.txt"
printf '2026-01-01 00:00:00|oneclick|finish|一条龙结束\n' > "$HOME_TMP/done/history.log"
out=$(printf '0\n' | VPSDAZI_STATE_DIR="$HOME_TMP/done" "${BIN[@]}")
assert_contains "首页已完成仍三入口" "$out" "[2]  VPS 常用脚本大合集"
assert_not_contains "首页已完成无推荐" "$out" "推荐："
mkdir -p "$HOME_TMP/half"
printf '2026-01-01 00:00:00|timezone|write|test\n' > "$HOME_TMP/half/history.log"
out=$(printf '0\n' | VPSDAZI_STATE_DIR="$HOME_TMP/half" "${BIN[@]}")
assert_not_contains "首页未完成无推荐" "$out" "推荐："
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/unknown-business"
out=$(printf '0\n' | COLUMNS=80 NO_COLOR=1 VPSDAZI_STATE_DIR="$HOME_TMP/protect" "${BIN[@]}")
assert_contains "首页已有业务仍三入口" "$out" "[1]  VPS 新机一条龙优化"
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

# 13 README 与公开文档一致：结构/链接/安装命令/实际 CLI/安全边界语义检查，
# 不绑定固定版本号与旧排版措辞（版本只在程序与 CHANGELOG 维护）。
for cmd in "vpsdazi check --plan" "vpsdazi toolbox" "vpsdazi commands" "vpsdazi run" "vpsdazi wizard" "vpsdazi diagnose" "vpsdazi history" "vpsdazi doctor" "vpsdazi uninstall" "vpsdazi --version"; do
  if grep -qF "$cmd" README.md; then ok "README含 $cmd"; else bad "README含 $cmd"; fi
done
if grep -qF "bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)" README.md; then ok "README 一行安装命令"; else bad "README 一行安装命令"; fi
if grep -qF "面向 Debian / Ubuntu" README.md; then ok "README 支持 Debian/Ubuntu 版本"; else bad "README 支持版本"; fi
if grep -q "MIT" README.md; then ok "README MIT"; else bad "README MIT"; fi
for absent in "只读预览" "公共预览" "待验收" "预留" "未验收" "候选" "UNPUBLISHED" "P0" "P1" "file://"; do
  if grep -qF "$absent" README.md docs/beginner-guide.md docs/recovery-guide.md SECURITY.md; then bad "公开文档无旧表述 $absent"; else ok "公开文档无旧表述 $absent"; fi
done
for name in "actions/workflows/ci.yml/badge.svg?branch=main" "actions/workflows/integration.yml/badge.svg?branch=main" "docs/beginner-guide.md" "docs/recovery-guide.md" "SECURITY.md" "CHANGELOG.md" "assets/terminal-preview.svg" "系统时间与时区" "内存与网络优化" "软件更新与组件" "日志与磁盘保护" "自动安全更新" "SSH 密钥登录" "SSH 登录端口" "防火墙安全配置" "SSH 防爆破保护" "服务管理" "SSH、安全与时间" "root" "sudo -i" "3x-ui" "Speedtest CLI" "acme.sh" "s-ui" "原生菜单" "Fork" "交接单"; do
  if grep -qF "$name" README.md; then ok "README含 $name"; else bad "README含 $name"; fi
done
for name in "上海时区" "tcpfit" "关闭密码后只验一次新连接" "随机高位端口" "SSH 实际端口+80/443" "已有规则保留" "封禁该 IP 访问本机全部端口 1 小时" "每天最多联网查一次" "不会自动更新" "不锁版本、不额外加参数" "云安全组" "配置备份不是整机快照"; do
  if grep -qF "$name" README.md; then ok "README默认语义含 $name"; else bad "README默认语义含 $name"; fi
done
for absent in "[3] VPS故障排查" "[4] 操作记录与恢复" "[h] 详细说明" "在分类里也会重复出现" "锁定审核版本" "隐私模式不生成" "只放行 SSH 实际端口" "默认暂不设置" "SSH 端口**默认不改**" "先讲清三层" "已有业务默认保持" "暂不启用"; do
  if grep -qF "$absent" README.md; then bad "README无旧入口 $absent"; else ok "README无旧入口 $absent"; fi
done
# README 结构：快速开始 → 三大功能 → 常用命令 → 更新与卸载
install_line=$(grep -n '^## 快速开始' README.md | head -n1 | cut -d: -f1)
usage_line=$(grep -n '^## 三大功能' README.md | head -n1 | cut -d: -f1)
cmds_line=$(grep -n '^## 常用命令' README.md | head -n1 | cut -d: -f1)
upd_line=$(grep -n '^## 更新与卸载' README.md | head -n1 | cut -d: -f1)
if [ -n "$install_line" ] && [ -n "$usage_line" ] && [ -n "$cmds_line" ] && [ -n "$upd_line" ] && [ "$install_line" -lt "$usage_line" ] && [ "$usage_line" -lt "$cmds_line" ] && [ "$cmds_line" -lt "$upd_line" ]; then ok "README 结构快速开始→三大功能→常用命令→更新卸载"; else bad "README 结构顺序（$install_line/$usage_line/$cmds_line/$upd_line）"; fi
for row in "| 01 | [3x-ui](https://github.com/MHSanaei/3x-ui) |" "| 10 | [acme.sh](https://github.com/acmesh-official/acme.sh) |" "| 11 系统状态与磁盘 |" "| 12 网络检测与测速 |" "| 18 备份与数据迁移 |" "| 01 | 系统时间与时区 |" "| 09 | SSH 防爆破保护 |"; do
  if grep -qF "$row" README.md; then ok "README编号表含 $row"; else bad "README编号表含 $row"; fi
done
for doc in docs/beginner-guide.md docs/recovery-guide.md SECURITY.md CHANGELOG.md LICENSE; do
  if [ -f "$doc" ]; then ok "公开文档存在 $doc"; else bad "公开文档存在 $doc"; fi
done
if grep -qF "vpsdazi history" docs/recovery-guide.md && grep -qF -- "--rollback" docs/recovery-guide.md && grep -qF "A 窗口" docs/beginner-guide.md && grep -qF "B 窗口" docs/beginner-guide.md; then ok "指南含恢复入口与 A/B 窗口"; else bad "指南恢复/A-B窗口"; fi
if grep -q "MIT License" LICENSE; then ok "LICENSE MIT"; else bad "LICENSE MIT"; fi
for wf in ci integration upstream-check; do
  if [ -f ".github/workflows/$wf.yml" ]; then ok "工作流 $wf 存在"; else bad "工作流 $wf 存在"; fi
done
if [ ! -f ".github/workflows/release.yml" ]; then ok "release工作流已删（只推main不建Release）"; else bad "release工作流应删除"; fi
# sudo -i 提示：需要管理员时先切管理员再运行，不 sudo 家目录脚本
if grep -q 'sudo -i' core/ui.sh && grep -q 'sudo -i' core/exec.sh && grep -q 'sudo -i' core/toolbox.sh; then ok "sudo -i 切管理员提示"; else bad "sudo -i 提示"; fi
# Ubuntu 22.04/24.04 supported，未测版本仍只读
if grep -q 'debian|ubuntu) echo "supported"' core/detect.sh; then ok "Debian/Ubuntu全版本supported"; else bad "全版本supported"; fi

# 13b 版本一致性：bin/install/CHANGELOG 顶部一致；README 固定版版本号须与 bin 一致，
# 只查无预览旧表述（上段已查）。确需临时跳过用 VPSDAZI_SKIP_VERSION_CHECK=1
# 并在报告注明，不得长期跳过。
install_ver=$(sed -n 's/^VPSDAZI_RELEASE_VERSION="\(.*\)"/\1/p' install.sh | head -n1)
changelog_ver=$(sed -n 's/^## \([0-9][0-9.]*\).*/\1/p' CHANGELOG.md | head -n1)
if [ "${VPSDAZI_SKIP_VERSION_CHECK:-}" = "1" ]; then
  echo "skip - 版本一致性检查被 VPSDAZI_SKIP_VERSION_CHECK=1 跳过（bin=$bin_ver install=$install_ver CHANGELOG=$changelog_ver，升版后必须去掉跳过重跑）"
else
  if [ -n "$bin_ver" ] && [ "$install_ver" = "$bin_ver" ]; then ok "版本一致 install=$bin_ver"; else bad "版本一致 install（bin=$bin_ver install=$install_ver）"; fi
  if [ -n "$bin_ver" ] && [ "$changelog_ver" = "$bin_ver" ]; then ok "版本一致 CHANGELOG 顶部=$bin_ver"; else bad "版本一致 CHANGELOG 顶部（bin=$bin_ver CHANGELOG=$changelog_ver）"; fi
  if [ "$bin_ver" = "7.0.7" ]; then ok "版本 7.0.7"; else bad "版本 7.0.7（实际 $bin_ver）"; fi
fi
if grep -q 'V0\.1' README.md; then bad "README 无 V0.1 旧文案"; else ok "README 无 V0.1 旧文案"; fi
if [ -n "$bin_ver" ] && grep -qF "固定版本安装（推荐 $bin_ver）" README.md; then ok "README 固定版版本号=$bin_ver"; else bad "README 固定版版本号与 bin 不一致 $bin_ver"; fi

# UI Logo 宽度降级与无色（参考源码字形）
for w in 80 60 40; do
  out=$(COLUMNS=$w NO_COLOR=1 bash -c 'source core/ui.sh; ui_logo')
  assert_contains "Logo ${w}列含品牌" "$out" "VPS搭子"
done
out=$(COLUMNS=30 NO_COLOR=1 bash -c 'source core/ui.sh; ui_logo')
assert_contains "Logo 窄屏纯文本" "$out" "VPSDAZI"
case "$out" in *$'\033'*) bad "Logo 无色无转义" ;; *) ok "Logo 无色无转义" ;; esac
for w in 80 60 52 51 40; do
  over=$(COLUMNS=$w NO_COLOR=1 bash -c 'source core/ui.sh; ui_logo' | perl -CS -e '$w=$ARGV[0]; $skip=$ARGV[1]//0; $n=0; while(<STDIN>){chomp; next if $skip && (/搭子/||/工具箱/||/─/); $d=0; for $c (split //){ $d += ($c =~ /[\x{1100}-\x{115F}\x{2E80}-\x{A4CF}\x{AC00}-\x{D7A3}\x{F900}-\x{FAFF}\x{FE30}-\x{FE6F}\x{FF00}-\x{FF60}\x{20000}-\x{3FFFD}]/) ? 2 : 1 } $n++ if $d>$w } print $n' "$w" 1)
  if [ "$over" = "0" ]; then ok "Logo ${w}列不溢出"; else bad "Logo ${w}列不溢出（$over 行超宽）"; fi
done
out=$(COLUMNS=80 NO_COLOR=1 bash -c 'source core/ui.sh; ui_logo')
assert_contains "Logo 副标题一行含版本" "$out" "VPS搭子 · 从 新 机 开 箱 到 日 常 运 维 陪 你 把 VPS 用 得 更 省 心 · v$bin_ver"
assert_not_contains "Logo 版本不单独一行" "$out" "$(printf '\n  v%s\n' "$bin_ver")"
assert_not_contains "Logo 无公共预览" "$out" "公共预览"
assert_not_contains "副标题无旧文案" "$out" "陪您从新机"
case "$out" in *$'\n\n  VPS搭子'*) ok "Logo 与副标题间有空行" ;; *) bad "Logo 与副标题间有空行" ;; esac
case "$out" in *"更 省 心 · v$bin_ver"$'\n  ─'*) ok "副标题紧跟分隔线无空行" ;; *) bad "副标题紧跟分隔线无空行" ;; esac
case "$out" in *$'\n\n  ─'*) bad "副标题与分隔线间无旧空行" ;; *) ok "副标题与分隔线间无旧空行" ;; esac
if grep -q '48;2;0;70;45' core/ui.sh bin/vpsdazi; then bad "菜单编号无方框背景"; else ok "菜单编号无方框背景"; fi
if grep -q '1;38;2;255;255;255' core/ui.sh; then ok "菜单推荐纯白粗体无背景"; else bad "菜单推荐纯白粗体无背景"; fi
# 5.2.0 选项模型统一（黄金屏基准的选项段，协调人可按此结构扩屏）：
# 用例维度 = 宽度(80/40) × 类型(recommended/普通/danger) ×
# 格式([编号]/plain) × 颜色(truecolor/16色/NO_COLOR)；每例只断言
# 纯文本、续行缩进、颜色码与不溢出，整屏 diff 在此段后另加。
# 渲染唯一实现是 ui.sh 的 ui_option：commands 经 ui_menu_item、
# toolbox 经 _tool_option、exec 经 _exec_print_option 委托到它。
_opt_long='全能包 + 整体升级（多装 nano/vim/git/htop/tmux/screen/unzip/tar/lsof/jq/python3/mtr-tiny/gnupg 等常用工具，占盘更多）'
for w in 80 40; do
  out=$(COLUMNS=$w NO_COLOR=1 bash -c 'source core/ui.sh; ui_option 2 "$1"' _ "$_opt_long")
  case "$out" in *$'\033'*) bad "ui_option NO_COLOR ${w}列无转义" ;; *) ok "ui_option NO_COLOR ${w}列无转义" ;; esac
  # 续行对齐文本起始列（6 空格），不再顶格续排包名
  if printf '%s\n' "$out" | sed -n '2p' | grep -q '^      [^ ]'; then ok "ui_option ${w}列续行悬挂缩进"; else bad "ui_option ${w}列续行悬挂缩进"; fi
  over=$(printf '%s\n' "$out" | perl -CS -e '$w=$ARGV[0]; $n=0; while(<STDIN>){chomp; $d=0; for $c (split //){ $d += ($c =~ /[\x{1100}-\x{115F}\x{2E80}-\x{A4CF}\x{AC00}-\x{D7A3}\x{F900}-\x{FAFF}\x{FE30}-\x{FE6F}\x{FF00}-\x{FF60}\x{20000}-\x{3FFFD}]/) ? 2 : 1 } $n++ if $d>$w } print $n' "$w")
  if [ "$over" = "0" ]; then ok "ui_option ${w}列不溢出"; else bad "ui_option ${w}列不溢出（$over 行）"; fi
done
out=$(COLUMNS=80 NO_COLOR=1 bash -c 'source core/ui.sh; ui_option 1 "安装" "" plain; ui_menu_item 11 "分类标题" "分类说明"')
assert_contains "ui_option plain 格式文本不变" "$out" "  1 安装"
assert_contains "ui_menu_item 两位编号说明对齐" "$out" "$(printf '\n       分类说明')"
# 上色路径：强制 ui_color_ok 只验渲染码（TTY/NO_COLOR 门禁另测）
out=$(COLUMNS=80 COLORTERM=truecolor bash -c '
  source core/ui.sh; ui_color_ok() { return 0; }
  ui_option 1 "推荐项（推荐，回车选它）" recommended
  ui_option 2 "$1"
  ui_option 3 "停止服务（站点会打不开）" danger' _ "$_opt_long")
assert_contains "ui_option 编号与推荐同为纯白粗体" "$out" "$(printf '\033[1;38;2;255;255;255m[1]\033[0m')"
assert_contains "ui_option 推荐白色加粗" "$out" "$(printf '\033[1;38;2;255;255;255m推荐项')"
assert_contains "ui_option 普通正文中灰" "$out" "$(printf '\033[38;2;154;165;177m全能包')"
assert_contains "ui_option 危险亮红粗体" "$out" "$(printf '\033[1;38;2;255;123;114m停止服务')"
# 续行颜色延续：普通项续行以绿色码开头且带悬挂缩进
if printf '%s\n' "$out" | sed -n '3p' | grep -q "$(printf '^\033\\[38;2;154;165;177m      ')"; then ok "ui_option 续行同色悬挂"; else bad "ui_option 续行同色悬挂"; fi
out=$(COLUMNS=80 COLORTERM='' TERM=xterm bash -c '
  source core/ui.sh; ui_color_ok() { return 0; }
  ui_option 1 "推荐项" recommended; ui_option 2 "普通项"; ui_option 3 "危险项" danger')
assert_contains "ui_option 16色编号与推荐同为白粗" "$out" "$(printf '\033[1;37m[1]\033[0m')"
assert_contains "ui_option 16色推荐白粗" "$out" "$(printf '\033[1;37m推荐项')"
assert_contains "ui_option 16色普通中灰" "$out" "$(printf '\033[90m普通项')"
assert_contains "ui_option 16色危险红粗体" "$out" "$(printf '\033[1;31m危险项')"
# NO_COLOR 在真 TTY 下也无转义、文本不变（script 提供 pty）
if command -v script >/dev/null 2>&1; then
  out=$(NO_COLOR=1 COLUMNS=80 script -qec "bash -c 'source core/ui.sh; ui_option 1 \"推荐项\" recommended'" /dev/null 2>&1 | tr -d '\r')
  case "$out" in *$'\033'*) bad "ui_option NO_COLOR TTY 无转义" ;; *) ok "ui_option NO_COLOR TTY 无转义" ;; esac
  assert_contains "ui_option NO_COLOR TTY 文本不变" "$out" "  [1] 推荐项"
fi
# 委托守卫：commands/toolbox 不再自绘编号选项，exec 选项入口走 ui_option
if grep -Eq '(echo|printf) +"  (\[[0-9A-Za-z]+\]|[0-9]+ )' core/commands.sh core/toolbox.sh; then
  bad "commands/toolbox 无自绘编号选项"
else
  ok "commands/toolbox 无自绘编号选项"
fi
# shellcheck disable=SC2016 # 字面匹配源码
if grep -q 'ui_option "\$1" "\$2"' core/exec.sh && grep -q 'ui_option "\$@"' core/toolbox.sh \
   && grep -q 'ui_option "\$n" "\$label"' core/ui.sh; then
  ok "exec/toolbox/commands 选项委托 ui_option"
else
  bad "exec/toolbox/commands 选项委托 ui_option"
fi

rm -rf "$TMP"
unset VPSDAZI_STATE_DIR


# 首页一屏约 16 行、80/60/40 无超宽（显示宽：中文双宽）
for w in 80 60 40; do
  out=$(printf '0\n' | COLUMNS=$w NO_COLOR=1 VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new" VPSDAZI_STATE_DIR="$(mktemp -d)" "${BIN[@]}")
  home_lines=$(printf '%s\n' "$out" | sed -n '1,/\[U\] 卸载/p' | wc -l)
  # 首页间距定版：副标题紧跟分隔线、信息区紧随、信息线后1空行进菜单、
  # 菜单组间1空行、[0]/[U]前1空行；不出现连续两个空行
  if printf '%s\n' "$out" | sed -n '1,/请选择/p' | grep -q '^$' && \
     ! printf '%s\n' "$out" | sed -n '1,/请选择/p' | awk 'prev=="" && $0=="" {f=1} {prev=$0} END{exit !f}'; then
    ok "首页 ${w}列无连续空行"
  else
    bad "首页 ${w}列无连续空行"
  fi
  case "$out" in *$'─\n  OS'*) ok "首页 ${w}列信息区紧随分隔线" ;; *) bad "首页 ${w}列信息区紧随分隔线" ;; esac
  case "$out" in *$'─\n\n  [1]'*) ok "首页 ${w}列信息线后1空行进菜单" ;; *) bad "首页 ${w}列信息线后1空行进菜单" ;; esac
  over=$(printf '%s\n' "$out" | sed -n '1,/请选择/p' | perl -CS -e '$w=$ARGV[0]; $skip=$ARGV[1]//0; $n=0; while(<STDIN>){chomp; next if $skip && (/搭子/||/工具箱/||/─/); $d=0; for $c (split //){ $d += ($c =~ /[\x{1100}-\x{115F}\x{2E80}-\x{A4CF}\x{AC00}-\x{D7A3}\x{F900}-\x{FAFF}\x{FE30}-\x{FE6F}\x{FF00}-\x{FF60}\x{20000}-\x{3FFFD}]/) ? 2 : 1 } $n++ if $d>$w } print $n' "$w")
  if [ "$over" = "0" ]; then ok "首页 ${w}列无超宽"; else bad "首页 ${w}列无超宽（$over 行）"; fi
  if [ "$w" = "80" ]; then
    if [ "$home_lines" -ge 20 ] && [ "$home_lines" -le 30 ]; then ok "首页一屏行数 $home_lines"; else bad "首页一屏行数 $home_lines"; fi
    assert_contains "首页一行系统" "$out" "Debian GNU/Linux 13"
    for lbl in "状态：" "提醒：" "推荐："; do assert_not_contains "首页无摘要 $lbl" "$out" "$lbl"; done
  fi
done
# 非 root 提示行 40 列不溢出（CI #85：闭合标点曾把首行撑到 42 列）
over=$(COLUMNS=40 NO_COLOR=1 bash -c "source core/ui.sh; ui_paint '1;33' '需要管理员时先 sudo -i 切管理员，再运行 vpsdazi。' 2" | perl -CS -e '$n=0; while(<STDIN>){chomp; $d=0; for $c (split //){ $d += ($c =~ /[\x{1100}-\x{115F}\x{2E80}-\x{A4CF}\x{AC00}-\x{D7A3}\x{F900}-\x{FAFF}\x{FE30}-\x{FE6F}\x{FF00}-\x{FF60}\x{20000}-\x{3FFFD}]/) ? 2 : 1 } $n++ if $d>40 } print $n')
if [ "$over" = "0" ]; then ok "非root提示 40列无超宽"; else bad "非root提示 40列无超宽（$over 行）"; fi
# 5.1.1 视觉层级：方案表标题/说明、步骤头标签、命令框，80/40 列 NO_COLOR 语义不变
for w in 80 40; do
  out=$(COLUMNS=$w NO_COLOR=1 bash -c '
    source core/detect.sh; source core/state.sh; source core/rules.sh; source core/exec.sh; source core/ui.sh
    D_OS_PRETTY="Debian 13"; D_CPU=2; D_MEM_MB=442; D_TIMEZONE=Asia/Shanghai; D_TIMESYNC=yes
    D_JOURNAL_LIMIT=100M; D_JOURNAL_MB=50; D_DISK_TOTAL=20G; D_DISK_FREE_GB=15; D_SWAP_MB=2047; D_BBR=bbr
    D_SSH_PORTS=30069; D_SSH_PASSWORD=no; D_FW=ufw-active; D_FW_RULES=6; D_FAIL2BAN=absent
    D_PROTECT_MODE=no; D_DOCKER_PUBLISHED=none; D_NAT_STATE=none; D_HOSTNAME_IN_HOSTS=yes
    _exec_check_base_packages() { _EXEC_PKG_CHECK=ok; _EXEC_MISSING_PKGS=(); }
    _exec_unattended_effective() { _EXEC_UU_PERIODIC=on; _EXEC_UU_LOCKS=ok; }
    _exec_print_plan
    _exec_print_step_header 9 "仍建议安装并启用"
    _exec_print_option 1 "安装并启用（推荐，回车选它）" recommended
    _exec_command_box "ssh -p 30069 admin@192.0.2.10" 2
  ')
  assert_contains "5.1.1 方案表 ${w}列标题" "$out" "9. SSH 防爆破保护"
  assert_contains "5.1.1 方案表 ${w}列现状" "$out" "Fail2ban 未安装，SSH 端口 30069"
  assert_contains "5.1.1 步骤头 ${w}列现状标签" "$out" "当前"
  assert_contains "5.1.1 命令框 ${w}列命令" "$out" "ssh -p 30069 admin@192.0.2.10"
  case "$out" in *$'\033'*) bad "5.1.1 NO_COLOR ${w}列无转义" ;; *) ok "5.1.1 NO_COLOR ${w}列无转义" ;; esac
  case "$out" in *unknown*) bad "5.1.1 方案表 ${w}列无 unknown" ;; *) ok "5.1.1 方案表 ${w}列无 unknown" ;; esac
done
if grep -q "38;2;86;211;100" core/ui.sh && grep -q "38;2;154;165;177" core/ui.sh && grep -q "1;38;2;255;211;61" core/ui.sh; then ok "6.1.1 定版配色（成功亮绿/正文中灰/提示亮黄）"; else bad "6.1.1 定版配色"; fi
# 5.1.1 首页旧窗口：实际监听 30069、会话 22，首页显示 30069
out=$(COLUMNS=80 NO_COLOR=1 bash -c '
  source core/detect.sh; source core/state.sh; source core/ui.sh
  detect_listeners() { :; }
  detect_ssh() { D_SSH_PORTS=30069; D_SSH_PORTS_CONFIDENCE=confirmed; D_SSH_SESSION_PORT=22; D_SSH_PASSWORD=no; }
  ui_home')
assert_contains "5.1.1 首页旧窗口显示实际端口" "$out" "SSH     : 端口 30069"
assert_not_contains "5.1.1 首页旧窗口不报无法确认" "$out" "端口无法确认"

# 已开放条目不含计划接入；只读确认分流；SSH 回滚同步 ufw delete
if awk -F'\t' '!/^#/ && ($16=="reviewed"||$16=="restricted"||$16=="enabled") && $0 ~ /计划接入/{f=1} END{exit f}' catalog/tools.tsv; then ok "已开放条目无计划接入字样"; else bad "已开放条目无计划接入字样"; fi
# shellcheck disable=SC2016 # 字面匹配源码里的 $id
if grep -q 'xui|sui|tcpfit|tcpquality|nodequality|netquality|warp|yabs|hardwarequality|unlock-media) danger=1' core/toolbox.sh && grep -q '测速耗流量，这是危险确认' core/toolbox.sh && grep -q '选了就直接运行' core/toolbox.sh && grep -qF 'confirm_danger "确认运行 $id 吗？这是危险确认，输入 y 才继续。"' core/toolbox.sh && grep -q 'confirm_danger "确认用官方 apt 源安装 Docker 吗？' core/toolbox.sh; then ok "普通直跑/受限与耗流量危险确认（含sui）"; else bad "确认分流"; fi
# confirm 括号单独一行：提示句先整行打印，[输入 y...] 另起一行等输入
if grep -qF "_exec_prompt '  [输入 y 才执行，回车=取消] '" core/exec.sh && grep -qF "printf '  [回车=是，n=取消] '" core/exec.sh; then ok "confirm括号单独一行"; else bad "confirm括号单独一行"; fi
# shellcheck disable=SC2016 # 字面匹配源码里的 $prompt
if grep -Eq '_exec_print_line "\$prompt".*\[输入 y|printf.*\$prompt.*\[输入 y' core/exec.sh; then bad "confirm提示与括号不同行"; else ok "confirm提示与括号不同行"; fi
if grep -q '_exec_ssh_port_rollback' core/exec.sh && grep -q 'ufw delete allow'  core/exec.sh; then ok "SSH回滚同步ufw delete"; else bad "SSH回滚ufw"; fi

if grep -q -- '--rsh' core/toolbox.sh && grep -q '不透传' core/toolbox.sh; then ok "rsync危险参数不透传"; else bad "rsync危险参数"; fi
if grep -q '重要业务机先快照' core/toolbox.sh && grep -q '会下载后续内容' core/toolbox.sh; then ok "受限工具直白确认文案"; else bad "受限确认文案"; fi
if grep -q 'CVE' .github/workflows/upstream-check.yml; then ok "upstream xui CVE提醒"; else bad "upstream CVE"; fi
if [ -f catalog/locks.tsv ] && grep -q 'locks.tsv' core/toolbox.sh; then ok "locks.tsv官方入口单一数据源"; else bad "locks.tsv"; fi
# 无锁定 sha 参数：全部 latest、sha256/env 留空、args 只许官方交互选择符
if awk -F'\t' '!/^#/{ if ($4!="latest" || $6!="" || $8!="") exit 1; if ($7!="" && $7!="-I" && $7!="-N" && $7!="-H") exit 1 }' catalog/locks.tsv; then ok "locks无锁定sha/env/受限参数（全latest）"; else bad "locks无锁定sha/env/受限参数"; fi
if awk -F'\t' '!/^#/ && $5 !~ /^https:\/\// && $1!="docker" {exit 1}' catalog/locks.tsv; then ok "locks官方入口均为https"; else bad "locks官方入口https"; fi
# tcpfit 无 tee 日志：直跑原生菜单不存输出日志（nodequality 临时提取报告链接不在此列）
if grep -Eq 'tcpfit[^#]*\| *tee|tee[^#]*tcpfit' core/toolbox.sh core/exec.sh; then bad "tcpfit无tee日志"; else ok "tcpfit无tee日志"; fi
if grep -q 'tcpfit 同样直跑原生菜单，不存输出日志' core/toolbox.sh; then ok "tcpfit直跑不存日志标注"; else bad "tcpfit直跑不存日志标注"; fi

if grep -q 'DPkg::Lock::Timeout=60' core/exec.sh; then ok "apt锁等待60秒"; else bad "apt锁"; fi
if grep -q 'Fail2ban jail 端口已同步' core/exec.sh; then ok "改端口同步fail2ban"; else bad "fail2ban同步"; fi
if grep -q 'gai.conf' core/diagnostics.sh && grep -q 'D_GAI_IPV4_PREF' core/detect.sh; then ok "双栈IPv6线索"; else bad "gai线索"; fi
if grep -q '选编号即可运行' core/ui.sh; then ok "首页工具箱直达文案"; else bad "场景直达"; fi
if grep -q 'tool_interpret' core/toolbox.sh; then bad "工具判读死代码已删"; else ok "工具判读死代码已删"; fi
if grep -q 'scripts/check-upstreams.sh' .github/workflows/upstream-check.yml && grep -q 'schedule:' .github/workflows/upstream-check.yml; then ok "upstream定期巡检走check-upstreams脚本"; else bad "upstream URL"; fi
if grep -q 'ssh-keygen -t ed25519' core/exec.sh; then ok "公钥电脑端命令"; else bad "公钥命令"; fi
if grep -q '防火墙分两层，先分清再选' core/exec.sh && grep -q '第一层云安全组（最外层）' core/exec.sh && grep -q '第二层 UFW（机器里面）' core/exec.sh && grep -q '开启防火墙，放行 SSH ' core/exec.sh && grep -qF "放行 SSH \$ports + 80/443" core/exec.sh && grep -qF "SSH \$ports + 自定义端口" core/exec.sh && grep -q '_exec_ufw_layers_text' core/exec.sh && grep -q '跳过这步，不设置' core/exec.sh; then ok "UFW两层+四选一（推荐[1]、跳过最后）"; else bad "UFW两层四选一"; fi
# swap 在 apt-upgrade 前（plan_actions 顺序）
swap_line=$(grep -n '内存兜底' core/rules.sh | tail -1 | cut -d: -f1)
apt_line=$(grep -n 'apt-upgrade|' core/rules.sh | head -1 | cut -d: -f1)
if [ "$swap_line" -lt "$apt_line" ]; then ok "Swap提前到apt-upgrade前"; else bad "Swap顺序 $swap_line/$apt_line"; fi

# 2.2.2 模拟断言：dnsutils 虚拟包 / iperf3 守护 / 编排统一 / BBR 如实
if grep -q 'bind9-dnsutils' core/detect.sh && grep -q 'detect_pkg_installed' core/exec.sh; then ok "dnsutils改bind9-dnsutils验证"; else bad "dnsutils包名"; fi
if grep -q 'tool_iperf3_guard_begin' core/toolbox.sh && grep -q 'tool_iperf3_guard_end' core/exec.sh; then ok "iperf3守护两入口"; else bad "iperf3守护"; fi
iperf_out=$(VPSDAZI_TEST_MODE=1 VPSDAZI_TEST_IPERF3_ENABLED=yes VPSDAZI_TEST_IPERF3_ACTIVE=yes VPSDAZI_TEST_IPERF3_LISTEN=yes bash -c '. core/toolbox.sh; tool_iperf3_guard_begin; VPSDAZI_TEST_IPERF3_ENABLED=no; tool_iperf3_guard_end')
case "$iperf_out" in *"是你原有的服务，没有动它"*) ok "iperf3原有服务不动" ;; *) bad "iperf3原有 $iperf_out" ;; esac
iperf_out2=$(VPSDAZI_TEST_MODE=1 bash -c '. core/toolbox.sh; tool_iperf3_guard_begin; VPSDAZI_TEST_IPERF3_ENABLED=yes VPSDAZI_TEST_IPERF3_ACTIVE=yes VPSDAZI_TEST_IPERF3_LISTEN=yes; tool_iperf3_guard_end; echo "after=$VPSDAZI_TEST_IPERF3_LISTEN"')
# 5.1.0 收尾静默清理：不刷屏，但状态必须真清掉且不报警告
case "$iperf_out2" in *"after=no"*) case "$iperf_out2" in *警告*) bad "iperf3新启清理无警告 $iperf_out2" ;; *) ok "iperf3新启已清理验证（静默）" ;; esac ;; *) bad "iperf3新启 $iperf_out2" ;; esac
if grep -q '内核不支持 BBR（可用算法无 bbr）' core/exec.sh; then ok "BBR内核不支持如实"; else bad "BBR如实"; fi
if ! grep -q '_exec_already_record' core/exec.sh && ! grep -q '_exec_print_nine_plan' core/exec.sh; then ok "编排统一死代码清理"; else bad "编排统一"; fi
if grep -q '已经是密钥登录、密码与键盘交互已关闭，保持现状' core/exec.sh; then ok "公钥步识别密码已关"; else bad "公钥已关"; fi

# 2.2.2 追加断言：隔离/xui/deps/acme/archive/upstreams/danger_stop/sshd-session
iso_tmp=$(mktemp -d); mkdir -p "$iso_tmp/root/etc" "$iso_tmp/outside"; ln -s "$iso_tmp/outside" "$iso_tmp/root/etc/link"
iso_out=$(VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="$iso_tmp/root" bash -c '. core/toolbox.sh; tool_sysroot_path /; tool_sysroot_path /etc/../etc/passwd; tool_sysroot_path /etc/link/passwd; tool_sysroot_path /var/lib/vnstat')
case "$iso_out" in *".blocked"*".blocked"*".blocked"*"/var/lib/vnstat"*) ok "sysroot严格校验拒/..软链接" ;; *) bad "sysroot校验 $iso_out" ;; esac
if [ -z "$(ls -A "$iso_tmp/outside")" ]; then ok "隔离外无副作用"; else bad "隔离外副作用"; fi
if grep -q 'tool_sysroot_path /var/lib/vnstat' core/toolbox.sh && grep -q 'tool_sysroot_path /root/.acme.sh' core/toolbox.sh; then ok "vnstat/acme走sysroot"; else bad "vnstat/acme sysroot"; fi
if grep -q '明确已停止（inactive）' core/toolbox.sh && grep -q '已确认停服' core/toolbox.sh; then ok "xui备份inactive/恢复确认停服"; else bad "xui备份恢复"; fi
dep_out=$(bash -c '. core/toolbox.sh; tool_dep_spec caddy; tool_dep_spec nezha; tool_dep_spec restic; tool_dep_spec hardwarequality')
# hardwarequality 官方交互入口会跑分，依赖含 fio；其余按格式精简
case "$dep_out" in *"tar:tar"*"unzip:unzip"*"bunzip2:bzip2"*"fio:fio"*) ok "依赖按格式精简且hardware含fio" ;; *) bad "deps $dep_out" ;; esac
if bash -c '. core/toolbox.sh; tool_dep_spec netquality' | grep -q flock; then bad "netquality依赖无flock（shim已移除）"; else ok "netquality依赖无flock（shim已移除）"; fi
if grep -q '泛域名只能用 Cloudflare DNS' core/toolbox.sh && grep -q '不会默认独立模式' core/toolbox.sh; then ok "acme泛域名/无效重问"; else bad "acme泛域名"; fi
if grep -q '覆盖替换吗？回车=不覆盖' core/toolbox.sh; then ok "archive默认不覆盖"; else bad "archive覆盖"; fi
# shellcheck disable=SC2016 # 字面匹配脚本源码
if grep -q 'catalog/locks.tsv' scripts/check-upstreams.sh && grep -q 'catalog/tools.tsv' scripts/check-upstreams.sh && grep -q '{tag}' scripts/check-upstreams.sh; then ok "check-upstreams覆盖locks+tools全目录"; else bad "check-upstreams"; fi
# shellcheck disable=SC2016 # 字面匹配源码
if grep -q 'case "$key" in ssh-key-optional|ssh-port|ufw) ;; \*) return 0 ;; esac' core/exec.sh && grep -q 'Fail2ban 步仍进入' core/exec.sh; then ok "tcpfit不触发danger_stop且Fail2ban仍进入自检"; else bad "danger_stop"; fi
if grep -q 'sshd-session' core/detect.sh; then ok "sshd-session进程匹配"; else bad "sshd-session"; fi
if grep -q 'iperf3/start_daemon boolean false' core/toolbox.sh && grep -q '5201 端口正在监听' bin/vpsdazi; then ok "iperf3 debconf预设+doctor告警"; else bad "iperf3加强"; fi
if grep -qF 'VPSDAZI_BASE_PACKAGES=(sudo curl wget ca-certificates ufw)' core/detect.sh && grep -q 'VPSDAZI_BASE_PACKAGES' core/exec.sh && grep -q 'VPSDAZI_OPTIONAL_PACKAGES=(nano vim git htop tmux screen' core/detect.sh; then ok "极简五件+全能多装单一来源"; else bad "基础包来源"; fi
if grep -E '^VPSDAZI_(BASE|OPTIONAL)_PACKAGES=' core/detect.sh | grep -q 'python3-pip\|python3-venv'; then bad "包清单无pip/venv"; else ok "包清单无pip/venv"; fi

if grep -q 'sshd -T 双监听' core/exec.sh; then ok "ssh双监听验旧新"; else bad "ssh双监听"; fi
if grep -q "Status: install ok installed'.*python3-systemd\|python3-systemd.*Status" core/exec.sh; then ok "python3-systemd状态校验"; else bad "python3-systemd校验"; fi
if grep -q 'detect_journal_mb_parse' core/detect.sh; then ok "journal单位换算"; else bad "journal换算"; fi
if grep -q 'tool_run_tty rsync -av -n --' core/toolbox.sh && grep -q 'tool_run_tty rsync -av --' core/toolbox.sh; then ok "rsync向导先预览再同步走tty"; else bad "rsync tty"; fi

# shellcheck disable=SC2016 # 字面匹配源码
if grep -q 'chmod 755 "$STAGING"' install.sh; then ok "staging非root友好"; else bad "staging权限"; fi
if grep -q 'apt-update-degraded' core/exec.sh; then ok "apt坏源降级"; else bad "apt降级"; fi
if grep -q 'supported-derivative' core/detect.sh && grep -q '面向 Debian / Ubuntu' README.md; then ok "DebianUbuntu全版本"; else bad "全版本"; fi
if grep -q '未实测继续尝试' core/toolbox.sh; then ok "门禁放宽提示继续"; else bad "门禁放宽"; fi

if grep -q 'D_TCPFIT_MANAGED' core/detect.sh; then ok "tcpfit所有权拆分"; else bad "tcpfit所有权"; fi
if grep -q 'is-active ddns-go' core/toolbox.sh && grep -q 'is-active vnstat' core/toolbox.sh; then ok "服务启动验证"; else bad "服务验证"; fi
if grep -q '无 sha256 校验' core/toolbox.sh; then ok "xui备份无校验标注"; else bad "xui校验"; fi
if grep -q '官方最新版，运行前单独确认' core/ui.sh && grep -q '不锁版本、不额外加参数' README.md && ! grep -q '入口锁定校验不等于整链审核' core/ui.sh README.md; then ok "restricted官方最新版文案"; else bad "restricted文案"; fi

# 13c 界面/入口一致性回归：无 locale 展开 \n、双回车不取消、
# 向导只走命令行、卸载 root 门禁+全局锁、check-release 比 PIN 树哈希
out=$(bash -c 'source core/ui.sh; _UI_LOCALE_OK=no; ui_wrap_text "甲\n乙" 2')
assert_contains "无locale ui_wrap展开字面换行" "$out" "$(printf '  甲\n  乙')"
assert_not_contains "无locale ui_wrap不留字面反斜杠n" "$out" '\\n'
out=$(printf '\n\n0\n' | VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new" "${BIN[@]}")
assert_contains "主菜单双回车后仍可退出" "$out" "再见"
assert_not_contains "主菜单空回车不刷提醒" "$out" "输入 1 VPS 新机一条龙优化、2"
out=$(printf '2\n\n0\n0\n' | VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new" "${BIN[@]}")
assert_not_contains "脚本合集空回车不刷提醒" "$out" "请输入列表中的数字"
if grep -qF '[19]' README.md docs/beginner-guide.md; then bad "文档无向导[19]残留"; else ok "文档无向导[19]残留"; fi
if grep -qF '任务向导（仅命令行' bin/vpsdazi && grep -qF 'vpsdazi wizard new' README.md && ! grep -qF "| 19 |" README.md; then ok "向导只走命令行无19菜单"; else bad "文档向导口径"; fi
# shellcheck disable=SC2016 # 字面匹配源码
if grep -q 'cmd_uninstall()' bin/vpsdazi && awk '/^cmd_uninstall\(\)/,/^}/' bin/vpsdazi | grep -q '必须以 root 用户运行此脚本' && awk '/^cmd_uninstall\(\)/,/^}/' bin/vpsdazi | grep -q 'state_mutation_lock'; then ok "卸载root门禁+全局锁"; else bad "卸载root门禁+全局锁"; fi
# shellcheck disable=SC2016 # 字面匹配源码
if grep -qF 'git show "$pin:$path"' scripts/check-release.sh && grep -q 'sha256sum' scripts/check-release.sh; then ok "check-release比MANIFEST哈希与PIN树"; else bad "check-release哈希比对"; fi
if grep -q '普通用户装到' core/ui.sh; then bad "ui_home_detail无过时普通用户PATH文案"; else ok "ui_home_detail无过时普通用户PATH文案"; fi

# 13d 上游巡检脚本：--list 覆盖 catalog 全部官方链接（不联网），
# 假 curl 验证模板解析/失效报告/退出码，只查不改 catalog。
_up_list=$(bash scripts/check-upstreams.sh . --list 2>&1)
for _id in xui sui ipquality tcpquality nodequality tcpfit warp unlock-media acme yabs ecs caddy nezha ddns restic rclone docker nexttrace speedtest netquality hardwarequality; do
  assert_contains "巡检清单含 $_id" "$_up_list" "$_id("
done
assert_contains "巡检清单含模板资产" "$_up_list" "{tag}"
_up_tmp=$(mktemp -d)
mkdir -p "$_up_tmp/repo/catalog" "$_up_tmp/bin"
printf 'good\tscript\towner/good\tlatest\thttps://example.com/good.sh\t\t\t\timpact\tany\nbad\tscript\towner/bad\tlatest\thttps://bad.example.com/bad.sh\t\t\t\timpact\tany\ntempl\tbinary\towner/templ\tlatest\thttps://example.com/releases/download/{tag}/templ_{version}_linux_amd64.tar.gz\t\t\t\timpact\tx86_64\ndocker\tscript\tdocker\tlatest\tinstall.sh\t\t\t\timpact\tany\n' > "$_up_tmp/repo/catalog/locks.tsv"
printf 'good\t01\tGood\thttps://github.com/owner/good\tA\tx\td\tc\tk\tb\td\ts\tn\te\texternal\treviewed\t低\t2026-01-01\t10\tbasis\tx\tx\ninner\t01\tInner\t内置\tA\tx\td\tc\tk\tb\td\ts\tn\te\tinternal\tenabled\t低\t2026-01-01\t10\tbasis\tx\tx\n' > "$_up_tmp/repo/catalog/tools.tsv"
cat > "$_up_tmp/bin/curl" <<'CURL_EOF'
#!/bin/sh
for a in "$@"; do last="$a"; done
case "$last" in
  *releases/latest) printf 'HTTP/2 302\r\nlocation: https://github.com/owner/templ/releases/tag/v1.2.3\r\n\r\n' ;;
  *bad.example.com*) printf '404' ;;
  *) printf '200' ;;
esac
CURL_EOF
chmod +x "$_up_tmp/bin/curl"
_up_out=$(PATH="$_up_tmp/bin:$PATH" bash scripts/check-upstreams.sh "$_up_tmp/repo" 2>&1); _up_rc=$?
assert_exit "巡检有失效链接退出码1" 1 "$_up_rc"
assert_contains "巡检报告失效链接" "$_up_out" "FAIL bad(locks) HTTP 404"
assert_contains "巡检模板解析最新版" "$_up_out" "templ_1.2.3_linux_amd64.tar.gz"
assert_contains "巡检跳过docker apt源并说明" "$_up_out" "跳过 docker"
assert_contains "巡检只报告不自动改" "$_up_out" "只报告不自动改"
rm -rf "$_up_tmp"

# 14 子测试串联：检测 / 执行 / 安装器 / 工具箱 / 黄金屏 / 故障注入 / 兼容矩阵
for sub in test-detect test-exec test-install test-toolbox test-commands test-golden test-fault test-compat test-safety test-v6-regression test-v61-regression test-v703-group1 test-v703-group2 test-v703-group3 test-v703-seams test-v704 test-v705 test-v706 test-v707; do
  echo ""
  echo "== 子测试 $sub =="
  if bash "tests/$sub.sh"; then ok "子测试 $sub"; else bad "子测试 $sub"; fi
done

echo ""
echo "== 子测试 test-v201.py =="
if command -v python3 >/dev/null 2>&1; then
  if python3 tests/test-v201.py; then ok "子测试 test-v201.py"; else bad "子测试 test-v201.py"; fi
else
  echo "skip - 子测试 test-v201.py（本机无 python3，CI 主流程仍运行该子测试）"
fi

echo ""
echo "总入口通过 $PASS，失败 $FAIL（口径：只数本文件断言，子测试整体各计 1 项；子测试内部通过/失败数见上方各段，两者不相加）"
[ "$FAIL" -eq 0 ]
