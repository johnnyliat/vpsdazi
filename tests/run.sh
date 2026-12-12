#!/usr/bin/env bash
# vpsdazi 测试总入口：可重复运行。
# 覆盖语法、目录、CLI、场景、菜单、搜索、只读保证、README 一致性，
# 并串联检测/执行/安装器/工具箱四个子测试。全部在临时目录和假命令下跑，
# 不改真实系统、不联网下载第三方脚本。
set -u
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

# 2 工具目录：18 列、ID 唯一、执行状态合法、五工具与分类
if awk -F'\t' '!/^#/{ if (NF!=18) exit 1; for(i=1;i<=18;i++) if($i=="") exit 1 }' catalog/tools.tsv; then
  ok "工具卡字段齐全（18字段非空）"
else bad "工具卡字段齐全"; fi
dup=$(awk -F'\t' '!/^#/{print $1}' catalog/tools.tsv | sort | uniq -d | wc -l | tr -d ' ')
if [ "$dup" -eq 0 ]; then ok "工具 ID 唯一"; else bad "工具 ID 唯一（重复 $dup）"; fi
if awk -F'\t' '!/^#/{ if ($16!="enabled" && $16!="reviewed" && $16!="reference" && $16!="disabled") exit 1 }' catalog/tools.tsv; then
  ok "execution_status 合法值"
else bad "execution_status 合法值"; fi
for id in xui ipquality tcpquality nodequality tcpfit; do
  st=$(awk -F'\t' -v id="$id" '$1==id{print $16}' catalog/tools.tsv)
  if [ "$st" = "reviewed" ]; then ok "我的常用 $id 已审核可执行"; else bad "我的常用 $id 状态（实际 $st）"; fi
done
cats=$(awk -F'\t' '!/^#/{split($2,a,":"); print a[2]}' catalog/tools.tsv | sort -u | wc -l | tr -d ' ')
if [ "$cats" -eq 10 ]; then ok "工具箱十个子类"; else bad "工具箱十个子类（实际 $cats）"; fi
groups=$(awk -F'\t' '!/^#/{split($2,a,":"); print a[1]}' catalog/tools.tsv | sort -u | wc -l | tr -d ' ')
if [ "$groups" -eq 3 ]; then ok "工具箱三大类"; else bad "工具箱三大类（实际 $groups）"; fi
g2=$(awk -F'\t' '!/^#/{split($2,a,":"); if(a[1]=="2") print $1}' catalog/tools.tsv | paste -sd' ' -)
if [ "$g2" = "xui dns-cert ipquality tcpquality" ]; then ok "第二类只收3x-ui线"; else bad "第二类只收3x-ui线（实际 $g2）"; fi
if grep -q "V0\.1" catalog/tools.tsv; then bad "目录无 V0.1 字样"; else ok "目录无 V0.1 字样"; fi

# 3 CLI 基础
out=$("${BIN[@]}" --version); assert_contains "--version" "$out" "vpsdazi 1.0.0"
out=$("${BIN[@]}" --help); assert_contains "--help 含 toolbox" "$out" "toolbox"
assert_contains "--help 含 run" "$out" "vpsdazi run"
assert_contains "--help 含 check --plan" "$out" "check --plan"
assert_not_contains "--help 无只读预览" "$out" "只读预览"
"${BIN[@]}" nosuchcmd >/dev/null 2>&1; assert_exit "未知命令退出码2" 2 $?
"${BIN[@]}" diagnose nosuch >/dev/null 2>&1; assert_exit "未知症状退出码2" 2 $?
"${BIN[@]}" toolbox nosuchtool >/dev/null 2>&1; assert_exit "未知工具退出码2" 2 $?
"${BIN[@]}" run >/dev/null 2>&1; assert_exit "run 缺参数退出码2" 2 $?
out=$("${BIN[@]}" run warp 2>&1); rc=$?; assert_exit "run 计划接入工具拒绝执行" 2 "$rc"
assert_contains "run 计划接入说明" "$out" "计划接入"
out=$("${BIN[@]}" run dd-reinstall 2>&1); rc=$?; assert_exit "run 高风险工具拒绝执行" 2 "$rc"
assert_contains "run 高风险隔离说明" "$out" "高风险隔离"
out=$("${BIN[@]}" run dns-cert 'bad_domain!' 2>&1); rc=$?; assert_exit "run 额外参数透传（域名校验）" 2 "$rc"
assert_contains "run 参数透传到工具" "$out" "域名格式不对"

# 4 场景：Debian13 新机（方案预览 + 管道执行被拒）
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
out=$("${BIN[@]}" status); assert_contains "debian13 status 系统" "$out" "Debian GNU/Linux 13"
out=$("${BIN[@]}" check --plan)
assert_contains "check --plan 建议进一步处理" "$out" "建议进一步处理"
assert_not_contains "check --plan 无未配置旧词" "$out" "未配置"
assert_contains "check --plan 建议时区" "$out" "Asia/Shanghai"
assert_contains "check --plan 三栏已合适" "$out" "已符合要求"
assert_contains "check --plan 三栏需要检查" "$out" "需要检查"
out=$(printf '' | "${BIN[@]}" check); assert_contains "check 管道只给方案不执行" "$out" "没有交互终端"

# 5 场景：Ubuntu 旧机满盘 OOM
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/ubuntu-old"
out=$("${BIN[@]}" check --plan)
assert_contains "ubuntu 写入待实测" "$out" "待"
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
out=$("${BIN[@]}" toolbox); assert_contains "工具箱我的常用" "$out" "我的常用"
assert_contains "工具箱第一类单项" "$out" "开机调优（单项入口）"
assert_contains "工具箱第二类" "$out" "只收 3x-ui"
assert_contains "工具箱第三类" "$out" "第三类 VPS 更好用"
assert_contains "工具箱计划接入标注" "$out" "计划接入"
out=$("${BIN[@]}" toolbox 1); assert_contains "toolbox 1 开机调优" "$out" "更新与基础包"
out=$("${BIN[@]}" toolbox 2); assert_contains "toolbox 2 3x-ui线" "$out" "3x-ui 管理"
case "$out" in *WARP*|*Docker*) bad "toolbox 2 不混其他网络工具" ;; *) ok "toolbox 2 不混其他网络工具" ;; esac
out=$("${BIN[@]}" toolbox 3); assert_contains "toolbox 3 更好用" "$out" "融合怪"
out=$("${BIN[@]}" toolbox tcpquality)
for needle in "做什么" "有什么好处" "坏处和代价" "适合" "不适合" "影响" "结果不能说明什么" "已审核固定版本可执行" "vpsdazi run tcpquality"; do
  assert_contains "说明卡含$needle" "$out" "$needle"
done
assert_not_contains "说明卡无B级误导" "$out" "B 已审核"
out=$("${BIN[@]}" toolbox warp); assert_contains "计划接入卡明说不能执行" "$out" "计划接入，尚未开放执行"
out=$("${BIN[@]}" toolbox search 三网); assert_contains "搜索三网" "$out" "tcpquality"
out=$("${BIN[@]}" toolbox search 硬盘满); assert_contains "搜索硬盘满" "$out" "ncdu"
out=$("${BIN[@]}" toolbox search 不存在的词xyz); assert_contains "搜索无结果给提示" "$out" "换个说法"

# 8 收藏与记录（临时状态目录）
TMP=$(mktemp -d)
export VPSDAZI_STATE_DIR="$TMP/state"
out=$("${BIN[@]}" toolbox fav tcpquality); assert_contains "收藏成功" "$out" "已收藏"
out=$("${BIN[@]}" toolbox fav tcpquality); assert_contains "重复收藏提示" "$out" "已经收藏"
out=$("${BIN[@]}" toolbox); assert_contains "收藏显示" "$out" "tcpquality"
out=$("${BIN[@]}" history); assert_contains "无记录诚实说明" "$out" "尚无变更记录"
"${BIN[@]}" toolbox fav nosuch >/dev/null 2>&1; assert_exit "收藏未知工具退出码2" 2 $?
"${BIN[@]}" toolbox fav 'bad;id' >/dev/null 2>&1; assert_exit "收藏非法ID退出码2" 2 $?

# 9 菜单管道交互（只读导航；执行入口在管道下只给方案）
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
out=$(printf '1\n0\n' | "${BIN[@]}"); assert_contains "菜单1一条龙方案" "$out" "方案"
assert_contains "菜单1管道不执行" "$out" "没有交互终端"
out=$(printf '2\nb\ntcpquality\n0\n0\n' | "${BIN[@]}"); assert_contains "菜单2三大类导航" "$out" "第二类"
assert_contains "菜单2工具卡" "$out" "三网回程"
out=$(printf '3\n2\n0\n0\n' | "${BIN[@]}"); assert_contains "菜单3排查" "$out" "硬盘"
out=$(printf '4\n0\n' | "${BIN[@]}"); assert_contains "菜单4记录" "$out" "变更与恢复"
out=$(printf 'h\n0\n' | "${BIN[@]}"); assert_contains "菜单h详细说明" "$out" "详细"
out=$(printf '9\n0\n' | "${BIN[@]}"); assert_contains "菜单未知输入" "$out" "没看懂"
out=$(printf '0\n' | "${BIN[@]}"); assert_contains "菜单退出" "$out" "再见"
out=$(printf '' | "${BIN[@]}"); assert_contains "EOF立即退出显示首页" "$out" "VPS 搭子"
unset VPSDAZI_FIXTURE_DIR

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
if grep -q "bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)" README.md; then ok "README 一行命令置顶"; else bad "README 一行命令"; fi
if grep -q "支持矩阵" README.md; then ok "README 支持矩阵"; else bad "README 支持矩阵"; fi
if grep -q -- "--rollback" README.md; then ok "README 回滚说明"; else bad "README 回滚说明"; fi
if grep -q "MIT" README.md; then ok "README MIT"; else bad "README MIT"; fi
if grep -q "只读预览" README.md; then bad "README 无只读预览旧表述"; else ok "README 无只读预览旧表述"; fi
if grep -q "MIT License" LICENSE; then ok "LICENSE MIT"; else bad "LICENSE MIT"; fi
for wf in ci integration upstream-check release; do
  if [ -f ".github/workflows/$wf.yml" ]; then ok "工作流 $wf 存在"; else bad "工作流 $wf 存在"; fi
done

rm -rf "$TMP"
unset VPSDAZI_STATE_DIR

# 14 子测试串联：检测 / 执行 / 安装器 / 工具箱
for sub in test-detect test-exec test-install test-toolbox; do
  echo ""
  echo "== 子测试 $sub =="
  if bash "tests/$sub.sh"; then ok "子测试 $sub"; else bad "子测试 $sub"; fi
done

echo ""
echo "总入口通过 $PASS，失败 $FAIL（子测试数字见上方各段）"
[ "$FAIL" -eq 0 ]
