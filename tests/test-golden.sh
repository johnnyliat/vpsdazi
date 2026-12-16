#!/usr/bin/env bash
# 黄金屏测试：关键屏幕渲染基准 diff，防排版/文案退化。
# 五屏：首页 / 方案表 / 步骤选项 / 结果单 / 密钥指引。
# 宽度矩阵：首页/方案表/步骤选项跑 120/80/40 三宽（ui_width 上限
# 100，120 列基准即上限行为），结果单/密钥指引跑 80 列，另加
# 长文本屏（超长选项+长段落+长 URL，80/40 两宽）防折行退化。
# 固定条件：NO_COLOR、debian13-new fixture、固定版本号
# （VPSDAZI_VERSION=9.9.9，升版不误报）、状态/sysroot 全在临时目录、
# 宿主环境相关探针（ufw/apt-config/hostname/uid）用桩或固定值隔离，
# 渲染走 core 真实函数（ui_home/_exec_print_plan/_exec_choose/
# _exec_oneclick_finish/step_ssh_key_optional），不复制文案。
# 基准在 tests/golden/*.txt。更新基准必须显式：
#   VPSDAZI_UPDATE_GOLDEN=1 bash tests/test-golden.sh
# 更新后人工逐行看 diff 再提交，禁止无意识刷新掩盖退化。
# 折行依赖 C.UTF-8 locale：没有时整段跳过并明说（不冒充通过），
# CI 容器 glibc 自带 C.utf8，正常执行。
set -u
unset BASH_ENV ENV
TEST_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=$(cd "$TEST_DIR/.." && pwd)
GOLDEN_DIR="$TEST_DIR/golden"
cd "$REPO_DIR" || exit 1

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }

if ! locale -a 2>/dev/null | grep -qiE 'C\.UTF-?8|en_US\.UTF-?8'; then
  echo "skip - 黄金屏：本机无 C.UTF-8 locale，折行与基准不可比，未验证（CI 容器正常执行）"
  echo "test-golden：通过 0，失败 0（跳过）"
  exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export VPSDAZI_TEST_MODE=1
export VPSDAZI_FIXTURE_DIR="$REPO_DIR/tests/fixtures/debian13-new"
export VPSDAZI_STATE_DIR="$WORK/state"
export VPSDAZI_SYSROOT="$WORK/sysroot"
export VPSDAZI_VERSION="9.9.9"
export VPSDAZI_HOME="$REPO_DIR"
export NO_COLOR=1
export COLUMNS=80
export TERM=dumb
unset SSH_CONNECTION SUDO_USER
mkdir -p "$VPSDAZI_STATE_DIR" "$VPSDAZI_SYSROOT/root"
chmod 755 "$VPSDAZI_SYSROOT/root" # 家目录 StrictModes 夹具：组/其他人不可写

# 假命令：uid 固定 root（首页不出现非 root 提示行）、hostname 无地址
# （密钥指引不出现宿主内网地址行）。其余命令用宿主真实工具。
FAKEBIN="$WORK/fakebin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/id" <<'EOF'
#!/bin/sh
case "$1" in
  -u) echo 0 ;;
  -un|-nu) echo root ;;
  *) echo "uid=0(root)" ;;
esac
EOF
cat > "$FAKEBIN/hostname" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$FAKEBIN/mktemp" <<EOF
#!/bin/sh
# 密钥目录名固定化（随机后缀会折行，归一化不可靠）；其余透传真 mktemp
case "\$*" in
  *vpsdazi-key-*)
    for a in "\$@"; do last="\$a"; done
    dir=\$(printf '%s' "\$last" | sed 's/XXXXXX\$/FIXED1/')
    mkdir -p "\$dir" && printf '%s\n' "\$dir"
    ;;
  *) exec $(command -v mktemp) "\$@" ;;
esac
EOF
cat > "$FAKEBIN/ssh-keygen" <<'EOF'
#!/bin/sh
case "$1" in -lf) printf '256 SHA256:fixture-key vpsdazi (ED25519)\n'; exit 0;; esac
while [ "$#" -gt 0 ] && [ "$1" != "-f" ]; do shift; done
[ "$#" -ge 2 ] || exit 1
printf 'FIXTURE-NOT-A-REAL-PRIVATE-KEY\n' > "$2"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9r1e2e3e4e5e6e7 vpsdazi\n' > "$2.pub"
EOF
chmod +x "$FAKEBIN/ssh-keygen"
chmod +x "$FAKEBIN/id" "$FAKEBIN/hostname" "$FAKEBIN/mktemp"
export PATH="$FAKEBIN:$PATH"

# 每屏在独立子 shell 渲染（source core + 桩），输出经归一化：
# 临时路径、密钥目录随机后缀、版本号统一占位，其余逐字比对。
normalize() {
  sed -e "s|$WORK|<WORK>|g" \
      -e 's|vpsdazi-key-[0-9]*-[A-Za-z0-9]*|vpsdazi-key-<DATE>-<RAND>|g' \
      -e 's|生成时间：[0-9-]* [0-9:]*|生成时间：<TIME>|g' \
      -e 's|FIXED1|<RAND>|g' \
      -e 's|v9\.9\.9|v<VERSION>|g'
}

render_home() {
  COLUMNS="$1" bash -c '
    source core/detect.sh; source core/state.sh; source core/ui.sh
    ui_home
    printf "请选择 [%s]：" "$(ui_home_choice_hint)"
  ' 2>&1 | normalize
}

render_plan() {
  COLUMNS="$1" bash -c '
    source core/detect.sh; source core/state.sh; source core/rules.sh
    source core/exec.sh; source core/ui.sh
    # 夹具隔离：debian13-new 的 ufw 在缺失包名单里，方案屏按
    # command -v ufw 区分未安装/已装没开；CI runner 装有真 ufw
    # 会串入宿主状态，桩定未安装，基准不迁就 runner 环境。
    command() { if [ "$*" = "-v ufw" ]; then return 1; else builtin command "$@"; fi; }
    detect_collect
    _exec_check_base_packages() { _EXEC_PKG_CHECK=ok; _EXEC_MISSING_PKGS=(curl wget ufw); }
    _exec_unattended_effective() { _EXEC_UU_PERIODIC=off; _EXEC_UU_LOCKS=not-ok; }
    _exec_print_plan
    ui_dim "  只读预览，未执行系统修改。"
  ' 2>&1 | normalize
}

render_step_options() {
  # 第 1 步选项屏：真实 _exec_choose，非交互终端按安全项取消，
  # 屏头/选项/提示/取消行全在基准内。
  COLUMNS="$1" bash -c '
    source core/detect.sh; source core/state.sh; source core/rules.sh
    source core/exec.sh; source core/ui.sh
    detect_collect
    _exec_check_base_packages() { _EXEC_PKG_CHECK=ok; _EXEC_MISSING_PKGS=(curl wget ufw); }
    _exec_unattended_effective() { _EXEC_UU_PERIODIC=off; _EXEC_UU_LOCKS=not-ok; }
    _exec_choose 1 "默认极简基础包加整体升级，不想升级可选只装极简包或跳过" 3 \
      "极简基础包 + 整体升级" \
      "全能包 + 整体升级（多装 nano/vim/git/htop/tmux/screen/unzip/tar/lsof/jq/python3/mtr-tiny/gnupg 等常用工具，占盘更多）" \
      "跳过这步，不设置"
    echo "choice=$_EXEC_CHOICE"
  ' </dev/null 2>&1 | normalize
}

render_result() {
  COLUMNS="$1" bash -c '
    source core/detect.sh; source core/state.sh; source core/rules.sh
    source core/exec.sh; source core/ui.sh
    command() { if [ "$*" = "-v ufw" ]; then return 1; else builtin command "$@"; fi; }
    detect_collect
    detect_collect() { :; }
    baseline_save() { return 0; }
    _exec_hist() { :; }
    _exec_unattended_effective() { _EXEC_UU_PERIODIC=off; _EXEC_UU_LOCKS=not-ok; }
    mkdir -p "$VPSDAZI_STATE_DIR"
    printf "saved_at=golden\n" > "$VPSDAZI_STATE_DIR/baseline.txt"
    _EXEC_RESULTS=(
      "3. 软件更新与组件：成功"
      "1. 系统时间与时区：已符合"
      "6. SSH 密钥登录：保持现状"
      "8. 防火墙安全配置：为安全先停下"
      "9. SSH 防爆破保护：待确认"
    )
    _EXEC_RESULT_STATES=(success_verified already_ok keep blocked unknown)
    _EXEC_RESULT_KEYS=(apt-all timezone ssh-key-optional ufw fail2ban)
    _EXEC_RESULT_PLANNED=(apply apply optional apply apply)
    _EXEC_RESULT_DETAILS=(
      "极简基础包已补齐，整体升级完成并独立验证"
      "时区 Asia/Shanghai，时钟已同步，保持现状"
      "你选择跳过这步，密码登录保持原样"
      "SSH 端口证据不足，为安全先停下：先确认实际监听端口"
      "Fail2ban 状态无法确认，先核对实际状态再重跑"
    )
    _EXEC_APT_LOG=""
    _EXEC_SAFETY_NET_UNVERIFIED=""
    _exec_oneclick_finish
  ' </dev/null 2>&1 | normalize
}

render_key_guide() {
  # 第 6 步生成密钥全程在 sysroot 内：真实生成 ed25519、写
  # authorized_keys、渲染下载/导入/验证指引；第二连接证据不成立
  # 按未验证收口（不关密码），rc 与 detail 进基准。
  printf '192.0.2.10\n\n' | COLUMNS="$1" bash -c '
    source core/detect.sh; source core/state.sh; source core/rules.sh
    source core/exec.sh; source core/ui.sh
    detect_collect
    _exec_target_user() { echo root; }
    _exec_target_home() { echo /root; }
    _exec_is_tty() { return 0; }
    _EXEC_LOGIN_HOST=192.0.2.10
    _EXEC_KEY_DEVICE=windows
    _exec_read_line() { _EXEC_READ_ANS=1; return 0; }
    _exec_print_step_header 6 "默认设置：换成密钥登录更安全，验证新连接能登录才关密码，带安全网；不懂可选跳过先学，后面还有防火墙和防爆破两步"
    echo ""
    step_ssh_key_optional
    rc=$?
    echo ""
    echo "rc=$rc state=${_EXEC_STEP_STATE:-} detail=${_EXEC_STEP_DETAIL:-}"
  ' 2>&1 | normalize
}

render_long_text() {
  COLUMNS="$1" bash -c '
    source core/ui.sh; source core/exec.sh
    ui_title "长文本折行"
    _exec_print_option 1 "极简基础包 + 整体升级（推荐，回车选它）：只装 sudo/curl/wget/ca-certificates/ufw 五件并升级已有包，不装多余软件，占盘最少，适合小硬盘和已有业务的机器" recommended
    _exec_print_option 2 "全能包 + 整体升级：多装 nano/vim/git/htop/tmux/screen/unzip/tar/lsof/jq/python3/mtr-tiny/gnupg/bind9-dnsutils 等常用工具，下载和占盘更多，适合新机一次配齐"
    _exec_print_dim "说明：这是一段故意写得很长的说明文字，用来验证窄终端下中文折行、续行缩进和标点处理不会溢出、不会丢字、不会把一句话拆得读不懂；新手读屏时每一行都应该完整、清楚、不啰嗦。" 2
    _exec_command_box "scp -P 30069 root@192.0.2.10:/root/vpsdazi-key-20261214-ABC123/id_ed25519 ~/Desktop/id_ed25519" 2
    ui_wrap_text "长链接 https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh 单独一行放不下时也要完整显示不截断" 2
  ' 2>&1 | normalize
}

check_golden() {
  # $1 屏名 $2 渲染函数 $3 宽度
  local name="$1" fn="$2" width="${3:-80}" actual="$WORK/$1.actual" golden="$GOLDEN_DIR/$1.txt"
  "$fn" "$width" > "$actual"
  if [ "${VPSDAZI_UPDATE_GOLDEN:-}" = "1" ]; then
    mkdir -p "$GOLDEN_DIR"
    cp "$actual" "$golden"
    ok "黄金屏 $name 基准已更新（VPSDAZI_UPDATE_GOLDEN=1，提交前人工看 diff）"
    return 0
  fi
  if [ ! -f "$golden" ]; then
    bad "黄金屏 $name 基准缺失（$golden；确认渲染正确后用 VPSDAZI_UPDATE_GOLDEN=1 生成）"
    return 0
  fi
  if cmp -s "$golden" "$actual"; then
    ok "黄金屏 $name 与基准一致"
  else
    bad "黄金屏 $name 与基准不一致（diff 如下；确属预期改版才用 VPSDAZI_UPDATE_GOLDEN=1 更新基准）"
    diff -u "$golden" "$actual" | head -n 80
  fi
  # 基准本身不许带颜色转义（NO_COLOR 固定条件的一部分）
  if grep -q "$(printf '\033')" "$actual"; then
    bad "黄金屏 $name 无颜色转义"
  else
    ok "黄金屏 $name 无颜色转义"
  fi
}

for w in 120 80 40; do
  check_golden "home-$w" render_home "$w"
  check_golden "plan-$w" render_plan "$w"
  check_golden "step-options-$w" render_step_options "$w"
done
check_golden result render_result 80
check_golden key-guide render_key_guide 80
for w in 80 40; do
  check_golden "long-text-$w" render_long_text "$w"
done
# 首页 Kernel 显示完整 uname -r，不截后缀（7.0.0-1021-aws 截成 7.0.0
# 会与产品版本撞号误导，真机观察项）
mkdir -p "$WORK/fixture-kernel"
cp "$REPO_DIR/tests/fixtures/debian13-new/"* "$WORK/fixture-kernel/"
printf '7.0.0-1021-aws\n' > "$WORK/fixture-kernel/kernel"
export VPSDAZI_FIXTURE_DIR="$WORK/fixture-kernel"
render_home 80 > "$WORK/home-kernel.actual"
if grep -q 'Kernel  : 7\.0\.0-1021-aws' "$WORK/home-kernel.actual"; then
  ok "黄金屏 首页 Kernel 完整显示不截后缀"
else
  bad "黄金屏 首页 Kernel 完整显示不截后缀"
  grep 'Kernel' "$WORK/home-kernel.actual" || true
fi

echo "test-golden：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
