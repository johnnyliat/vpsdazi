#!/usr/bin/env bash
# vpsdazi 测试：可重复运行。覆盖语法、场景、菜单、CLI、搜索、文案、只读保证。
set -u
cd "$(dirname "$0")/.." || exit 1
BIN="./bin/vpsdazi"
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
assert_contains() { # name haystack needle
  case "$2" in *"$3"*) ok "$1" ;; *) bad "$1（缺少：$3）" ;; esac
}
assert_exit() { # name expected actual
  if [ "$2" -eq "$3" ]; then ok "$1"; else bad "$1（期望退出码 $2，实际 $3）"; fi
}

# 1 语法检查全部脚本
for f in bin/vpsdazi core/*.sh tests/run.sh install.sh; do
  if bash -n "$f" 2>/dev/null; then ok "bash -n $f"; else bad "bash -n $f"; fi
done
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -x bin/vpsdazi core/*.sh tests/run.sh install.sh; then ok "shellcheck"; else bad "shellcheck"; fi
else
  echo "skip - shellcheck 未安装，只做 bash -n"
fi

# 2 文案检查：每个工具卡 14 字段齐全且非空
if awk -F'\t' '!/^#/{ if (NF!=14) exit 1; for(i=1;i<=14;i++) if($i=="") exit 1 }' catalog/tools.tsv; then
  ok "工具卡字段齐全（14字段非空）"
else bad "工具卡字段齐全"; fi
for id in xui ipquality tcpquality nodequality tcpfit; do
  grep -q "^$id	" catalog/tools.tsv && ok "我的常用含 $id" || bad "我的常用含 $id"
done
cats=$(awk -F'\t' '!/^#/{split($2,a,":"); print a[2]}' catalog/tools.tsv | sort -u | wc -l | tr -d ' ')
[ "$cats" -eq 10 ] && ok "工具箱十个子类" || bad "工具箱十个子类（实际 $cats）"
groups=$(awk -F'\t' '!/^#/{split($2,a,":"); print a[1]}' catalog/tools.tsv | sort -u | wc -l | tr -d ' ')
[ "$groups" -eq 3 ] && ok "工具箱三大类" || bad "工具箱三大类（实际 $groups）"
g2=$(awk -F'\t' '!/^#/{split($2,a,":"); if(a[1]=="2") print $1}' catalog/tools.tsv | paste -sd' ' -)
[ "$g2" = "xui dns-cert ipquality tcpquality" ] && ok "第二类只收3x-ui线" || bad "第二类只收3x-ui线（实际 $g2）"
for id in apt-base timezone-sync journal-limit apt-diagnose ecs speedtest ddns; do
  grep -q "^$id	" catalog/tools.tsv && ok "新增工具含 $id" || bad "新增工具含 $id"
done

# 3 CLI 基础
out=$($BIN --version); assert_contains "--version" "$out" "vpsdazi 0.1.0"
out=$($BIN --help); assert_contains "--help 含 toolbox" "$out" "toolbox"
assert_contains "--help 写明只读" "$out" "只读预览"
$BIN nosuchcmd >/dev/null 2>&1; assert_exit "未知命令退出码2" 2 $?
$BIN diagnose nosuch >/dev/null 2>&1; assert_exit "未知症状退出码2" 2 $?
$BIN toolbox nosuchtool >/dev/null 2>&1; assert_exit "未知工具退出码2" 2 $?

# 4 场景：Debian13 新机
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
out=$($BIN status); assert_contains "debian13 status 系统" "$out" "Debian GNU/Linux 13"
out=$($BIN check)
assert_contains "check 只预览不执行" "$out" "只预览不执行"
assert_contains "check 建议时区" "$out" "建议设为 Asia/Shanghai"
assert_contains "check 建议BBR" "$out" "原生 BBR"
assert_contains "check 三栏建议" "$out" "建议修改"
assert_contains "check 三栏已合适" "$out" "已经合适"
assert_contains "check 三栏暂不" "$out" "暂不处理"

# 5 场景：Ubuntu 旧机满盘 OOM
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/ubuntu-old"
out=$($BIN check)
assert_contains "ubuntu 待测不开放写入" "$out" "尚未完成实机测试"
assert_contains "满盘建议" "$out" "系统盘已用 90%"
assert_contains "inode 建议" "$out" "inode 已用 88%"
assert_contains "已有3xui不重装" "$out" "不重复安装"
assert_contains "Docker绕UFW提示" "$out" "绕过 UFW"
out=$($BIN diagnose disk); assert_contains "排查硬盘四段" "$out" "查到了什么"
assert_contains "排查硬盘下一步" "$out" "下一步"
out=$($BIN diagnose oom); assert_contains "排查OOM" "$out" "OOM 记录 3"

# 6 场景：未知业务保护模式
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/unknown-business"
out=$($BIN check)
assert_contains "保护模式" "$out" "保护模式"
assert_contains "SSH端口不猜" "$out" "绝不猜端口"
assert_contains "已有Swap保留" "$out" "已有 2048 MB Swap"

# 7 工具箱与搜索
unset VPSDAZI_FIXTURE_DIR
out=$($BIN toolbox); assert_contains "工具箱我的常用" "$out" "我的常用"
assert_contains "工具箱三大类" "$out" "第一类 开机调优一条路"
assert_contains "工具箱第二类" "$out" "只收 3x-ui"
assert_contains "工具箱第三类" "$out" "第三类 VPS 更好用"
out=$($BIN toolbox 1); assert_contains "toolbox 1 开机调优" "$out" "更新与基础包"
assert_contains "toolbox 1 与首页区别" "$out" "首页 1 是自动按顺序一条龙"
out=$($BIN toolbox 2); assert_contains "toolbox 2 3x-ui线" "$out" "3x-ui 管理"
case "$out" in *WARP*|*Docker*) bad "toolbox 2 不混其他网络工具" ;; *) ok "toolbox 2 不混其他网络工具" ;; esac
out=$($BIN toolbox 3); assert_contains "toolbox 3 更好用" "$out" "融合怪"
assert_contains "toolbox 3 含DDNS" "$out" "动态域名"
out=$($BIN toolbox tcpquality)
for needle in "做什么" "有什么好处" "坏处和代价" "适合" "不适合" "影响" "结果不能说明什么" "来源" "不代执行"; do
  assert_contains "说明卡含$needle" "$out" "$needle"
done
out=$($BIN toolbox search 三网); assert_contains "搜索三网" "$out" "tcpquality"
out=$($BIN toolbox search 硬盘满); assert_contains "搜索硬盘满" "$out" "ncdu"
out=$($BIN toolbox search 不存在的词xyz); assert_contains "搜索无结果给提示" "$out" "换个说法"

# 8 收藏与记录（临时状态目录）
TMP=$(mktemp -d)
export VPSDAZI_STATE_DIR="$TMP/state"
out=$($BIN toolbox fav tcpquality); assert_contains "收藏成功" "$out" "已收藏"
out=$($BIN toolbox fav tcpquality); assert_contains "重复收藏提示" "$out" "已经收藏"
out=$($BIN toolbox); assert_contains "收藏显示" "$out" "我的收藏：tcpquality"
out=$($BIN history); assert_contains "无记录诚实说明" "$out" "尚无变更记录"
assert_contains "无记录不误导" "$out" "不代表机器没配置过"
$BIN toolbox fav nosuch >/dev/null 2>&1; assert_exit "收藏未知工具退出码2" 2 $?

# 9 菜单管道交互
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
out=$(printf '1\n0\n' | $BIN); assert_contains "菜单1一条龙" "$out" "只读体检和本机方案"
out=$(printf '2\n2\ntcpquality\n0\n0\n' | $BIN); assert_contains "菜单2三大类导航" "$out" "第二类 网络搭建"
assert_contains "菜单2工具卡" "$out" "三网回程"
out=$(printf '3\n2\n0\n0\n' | $BIN); assert_contains "菜单3排查" "$out" "硬盘空间不足"
out=$(printf '4\n0\n' | $BIN); assert_contains "菜单4记录" "$out" "变更与恢复"
out=$(printf '9\n0\n' | $BIN); assert_contains "菜单未知输入" "$out" "没看懂"
out=$(printf '0\n' | $BIN); assert_contains "菜单退出" "$out" "再见"
out=$(printf '' | $BIN); assert_contains "EOF立即退出显示首页" "$out" "VPS 搭子"
unset VPSDAZI_FIXTURE_DIR

# 10 全部症状可达
for s in slow disk panel line ssh ipv6 reboot oom; do
  out=$($BIN diagnose "$s"); assert_contains "症状 $s 四段" "$out" "要不要管"
done

# 11 只读保证：运行前后仓库与状态目录外无新增（状态目录除外）
before=$(find . -type f | sort | md5sum)
$BIN status >/dev/null; $BIN check >/dev/null; $BIN toolbox >/dev/null; printf '1\n0\n' | $BIN >/dev/null
after=$(find . -type f | sort | md5sum)
[ "$before" = "$after" ] && ok "只读保证：运行不新增文件" || bad "只读保证"

# 12 README 命令与实际一致
for cmd in "vpsdazi status" "vpsdazi check" "vpsdazi toolbox" "vpsdazi history" "vpsdazi diagnose"; do
  grep -q "$cmd" README.md && ok "README含 $cmd" || bad "README含 $cmd"
done
grep -q "只读" README.md && ok "README写明只读" || bad "README写明只读"
for needle in "第一类 开机调优一条路" "第二类 网络搭建" "只收 3x-ui" "第三类 VPS 更好用" "降低难度、拉高上限" "MIT"; do
  grep -q "$needle" README.md && ok "README含 $needle" || bad "README含 $needle"
done
grep -q "MIT License" LICENSE && ok "LICENSE MIT" || bad "LICENSE MIT"

# 13 一行安装：本地模拟装到临时目录（不联网），装完命令可用、菜单可交互
INST=$(mktemp -d)
out=$(VPSDAZI_SOURCE_DIR="$PWD" VPSDAZI_INSTALL_PREFIX="$INST" bash install.sh --no-run)
assert_contains "install 只安装模式" "$out" "只安装模式完成"
assert_contains "install 校验通过" "$out" "校验通过"
[ -x "$INST/bin/vpsdazi" ] && ok "install 命令入口存在" || bad "install 命令入口存在"
out=$("$INST/bin/vpsdazi" --version); assert_contains "install 后版本" "$out" "vpsdazi 0.1.0"
out=$(printf '0\n' | "$INST/bin/vpsdazi"); assert_contains "install 后菜单交互" "$out" "再见"
out=$(printf '0\n' | VPSDAZI_SOURCE_DIR="$PWD" VPSDAZI_INSTALL_PREFIX="$INST" bash install.sh)
assert_contains "install 装完打开菜单" "$out" "VPS 搭子"
bash install.sh --bad >/dev/null 2>&1; assert_exit "install 未知参数退出码2" 2 $?
rm -rf "$INST"

# 14 新建议落地：四状态/双入口/端口视图/脱敏报告/结论证据
export VPSDAZI_FIXTURE_DIR="$PWD/tests/fixtures/debian13-new"
out=$($BIN check)
for needle in "初始化完成度" "未配置" "已符合要求" "需要检查" "已由搭子管理" "第一次运行不等于没配置过"; do
  assert_contains "check 四状态含$needle" "$out" "$needle"
done
out=$($BIN ports)
for needle in "服务与端口视图" "本机监听不等于防火墙放行" "外部可达 未知" "绕过 UFW"; do
  assert_contains "ports 含$needle" "$out" "$needle"
done
out=$($BIN report)
for needle in "脱敏诊断报告" "允许字段" "不含密码" "结论"; do
  assert_contains "report 含$needle" "$out" "$needle"
done
case "$out" in *subscription*|*BEGIN*PRIVATE*) bad "report 不含敏感内容" ;; *) ok "report 不含敏感内容" ;; esac
unset VPSDAZI_FIXTURE_DIR
out=$($BIN toolbox)
for needle in "我想做什么" "查 IP 质量" "快速直达" "我的常用"; do
  assert_contains "工具箱双入口含$needle" "$out" "$needle"
done
out=$($BIN diagnose disk)
for needle in "结论" "证据" "影响" "下一步"; do
  assert_contains "排查解释含$needle" "$out" "$needle"
done
grep -q "bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)" README.md && ok "README 一行命令置顶" || bad "README 一行命令"
grep -q "克隆仓库是开发者" README.md && ok "README 克隆降为开发者" || bad "README 克隆降为开发者"
grep -q "支持矩阵" README.md && ok "README 支持矩阵" || bad "README 支持矩阵"
grep -q "预览通道" README.md && ok "README 稳定预览分离" || bad "README 稳定预览分离"
[ -f docs/roadmap.md ] && grep -q "中断后重新检测" docs/roadmap.md && ok "路线含中断重检" || bad "路线含中断重检"


rm -rf "$TMP"
echo ""
echo "通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
