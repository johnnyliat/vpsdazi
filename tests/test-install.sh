#!/usr/bin/env bash
# install.sh 独立测试：全在临时目录，不联网、不改仓库、不碰真实安装。
# 做法：复制仓库到临时来源目录，用 gen-manifest.sh 生成清单并填入
# 临时 install.sh 副本（仓库里的占位符不动），再用测试模式模拟
# 首次安装 / 同版本升级 / 校验失败 / 回滚 / 非测试模式来源不可覆盖。
# 用法：bash tests/test-install.sh（退出码 0 全过，1 有失败）
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
PIN="0123456789abcdef0123456789abcdef01234567"

PASS=0
FAIL=0
ok() {
  PASS=$((PASS + 1))
  echo "通过：$1"
}
bad() {
  FAIL=$((FAIL + 1))
  echo "失败：$1"
}
assert_eq() {
  # $1 说明 $2 期望 $3 实际
  if [ "$2" = "$3" ]; then
    ok "$1"
  else
    bad "$1（期望 [$2]，实际 [$3]）"
  fi
}
assert_contains() {
  # $1 说明 $2 全文 $3 应含片段
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1（输出里没有 [$3]）" ;;
  esac
}
assert_not_contains() {
  case "$2" in
    *"$3"*) bad "$1（输出里不该有 [$3]）" ;;
    *) ok "$1" ;;
  esac
}
assert_file_contains() {
  # $1 说明 $2 文件 $3 应含片段
  if [ -f "$2" ] && grep -qF "$3" "$2"; then
    ok "$1"
  else
    bad "$1（$2 里没有 [$3]）"
  fi
}
assert_file_not_contains() {
  if [ -f "$2" ] && ! grep -qF "$3" "$2"; then
    ok "$1"
  else
    bad "$1（$2 里不该有 [$3]）"
  fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME"
unset VPSDAZI_TEST_MODE VPSDAZI_SOURCE_DIR VPSDAZI_TARBALL_URL VPSDAZI_INSTALL_PREFIX

# 复制一份可安装的来源树；版本号统一成 1.0.0（协调人定版前 bin
# 可能还是旧版本号，测试副本里改，不动仓库）。
make_source() {
  dest="$1"
  mkdir -p "$dest"
  for d in bin core catalog docs scripts; do
    if [ -d "$REPO_DIR/$d" ]; then
      cp -a "$REPO_DIR/$d" "$dest/"
    fi
  done
  for f in README.md LICENSE install.sh; do
    cp -a "$REPO_DIR/$f" "$dest/"
  done
  sed -i 's/VPSDAZI_VERSION="[^"]*"/VPSDAZI_VERSION="1.0.0"/' "$dest/bin/vpsdazi"
  chmod +x "$dest/bin/vpsdazi"
}

# 用 gen-manifest.sh 对来源树生成清单，填入临时 install.sh 副本，
# 并把 PIN 占位换成假的 40 位 commit（非测试模式用例靠它拼下载地址）。
make_installer() {
  # $1 来源树 $2 输出的 install.sh 副本路径
  bash "$REPO_DIR/scripts/gen-manifest.sh" "$1" > "$2.manifest" 2> "$2.gen.log"
  awk -v mf="$2.manifest" '
    BEGIN { while ((getline line < mf) > 0) m = m line "\n" }
    $0 == "__MANIFEST_BEGIN__" { print; printf "%s", m; skip = 1; next }
    $0 == "__MANIFEST_END__" { skip = 0 }
    !skip
  ' "$REPO_DIR/install.sh" > "$2.filled"
  sed "s/^VPSDAZI_PIN_COMMIT=.*/VPSDAZI_PIN_COMMIT=\"$PIN\"/" "$2.filled" > "$2"
  # 安装器版本与来源树 bin 版本对齐（仓库升版时测试不用改）
  src_ver=$(sed -n 's/^VPSDAZI_VERSION="\(.*\)"/\1/p' "$1/bin/vpsdazi" | head -n 1)
  if [ -n "$src_ver" ]; then
    sed -i "s/^VPSDAZI_RELEASE_VERSION=.*/VPSDAZI_RELEASE_VERSION=\"$src_ver\"/" "$2"
  fi
  chmod +x "$2"
}

# ---------- gen-manifest 本身 ----------
SRC1="$TMP/src1"
make_source "$SRC1"
INST1="$TMP/install1.sh"
make_installer "$SRC1" "$INST1"
assert_contains "gen-manifest 清单含 bin/vpsdazi" "$(cat "$INST1.manifest")" "bin/vpsdazi "
assert_not_contains "gen-manifest 清单不含 install.sh 自身" "$(cat "$INST1.manifest")" "install.sh "
assert_not_contains "gen-manifest 清单不含 tests/" "$(cat "$INST1.manifest")" "tests/"
if cut -d' ' -f1 "$INST1.manifest" | LC_ALL=C sort -c 2>/dev/null; then
ok "gen-manifest 清单确定性排序"
else
bad "gen-manifest 清单确定性排序"
fi
if bash -n "$INST1"; then
ok "填入清单后的 install.sh 语法正常"
else
bad "填入清单后的 install.sh 语法正常"
fi

# ---------- 首次安装 ----------
PREFIX="$TMP/prefix"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC1" \
VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST1" --no-run 2>&1)
RC=$?
assert_eq "首次安装退出码 0" "0" "$RC"
assert_contains "首次安装打印测试模式横幅" "$OUT" ""
assert_contains "首次安装打印未安装到目标版本" "$OUT" "未安装 → vpsdazi 1.0.0"
assert_contains "首次安装文案区分首次" "$OUT" "首次安装"
assert_contains "首次安装说明日常启动不用重跑" "$OUT" "日常敲 vpsdazi 打开菜单，不用再敲这一行"
assert_contains "只安装模式打印日常启动命令" "$OUT" "日常启动："
assert_contains "只安装模式打印更新命令" "$OUT" "update"
assert_contains "首次安装打印校验通过" "$OUT" "校验通过"
assert_eq "current 指向 versions/1.0.0" "versions/1.0.0" \
"$(readlink "$PREFIX/lib/vpsdazi/current")"
assert_eq "bin 链接是相对链接指向 current" "../lib/vpsdazi/current/bin/vpsdazi" \
"$(readlink "$PREFIX/bin/vpsdazi")"
if [ -x "$PREFIX/lib/vpsdazi/versions/1.0.0/bin/vpsdazi" ]; then
ok "版本目录里命令可执行"
else
bad "版本目录里命令可执行"
fi
if [ ! -e "$PREFIX/lib/vpsdazi/previous" ] && [ ! -L "$PREFIX/lib/vpsdazi/previous" ]; then
ok "首次安装没有 previous"
else
bad "首次安装没有 previous"
fi
assert_file_contains "首次安装登记版本校验清单" "$PREFIX/lib/vpsdazi/manifests/1.0.0.manifest" "bin/vpsdazi "
assert_file_contains "安装状态文件 format=1" "$PREFIX/lib/vpsdazi/install-state" "format=1"
assert_file_contains "安装状态文件记 current" "$PREFIX/lib/vpsdazi/install-state" "current=versions/1.0.0"
VER=$("$PREFIX/bin/vpsdazi" --version 2>/dev/null)
RC=$?
assert_eq "装好的命令 --version 退出码 0" "0" "$RC"
assert_contains "装好的命令报 1.0.0" "$VER" "1.0.0"
assert_contains "PATH 不在时给完整路径" "$OUT" "$PREFIX/bin/vpsdazi"
assert_contains "PATH 不在时给加入 PATH 提示" "$OUT" "可自行将该目录加入 PATH"
assert_contains "PATH 提示不擅改 shell 配置" "$OUT" "搭子不修改 shell 配置"
case "$OUT" in *"不要 sudo 家目录"*) ok "sudo 不推荐家目录脚本" ;; *) bad "sudo 不推荐家目录脚本" ;; esac
(cd "$PREFIX/lib/vpsdazi/versions/1.0.0" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort) > "$TMP/installed-files.txt"
cut -d' ' -f1 "$INST1.manifest" > "$TMP/manifest-files.txt"
if cmp -s "$TMP/manifest-files.txt" "$TMP/installed-files.txt"; then
ok "安装文件集合与清单完全一致"
else
bad "安装文件集合与清单完全一致"
fi

# ---------- 同版本重装：校验一致报已是当前版本，不生成 .old ----------
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC1" \
VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST1" --no-run 2>&1)
RC=$?
assert_eq "同版本重装退出码 0" "0" "$RC"
assert_contains "同版本重装报已是当前版本" "$OUT" "已是当前版本"
assert_contains "同版本重装区分日常与更新" "$OUT" "日常敲 vpsdazi 打开；查看发行入口：vpsdazi update --check"
OLD_DIRS=$(find "$PREFIX/lib/vpsdazi/versions" -maxdepth 1 -name '*.old-*' -print)
assert_eq "同版本重装不生成 .old 副本" "" "$OLD_DIRS"
assert_eq "同版本重装 current 不变" "versions/1.0.0" \
"$(readlink "$PREFIX/lib/vpsdazi/current")"
if [ ! -e "$PREFIX/lib/vpsdazi/previous" ] && [ ! -L "$PREFIX/lib/vpsdazi/previous" ]; then
ok "同版本重装不造 previous"
else
bad "同版本重装不造 previous"
fi

# ---------- 同版本内容已更新：独立修复目录切换，旧目录保留为 previous ----------
SRC2="$TMP/src2"
make_source "$SRC2"
echo "same-version-marker" >> "$SRC2/README.md"
INST2="$TMP/install2.sh"
make_installer "$SRC2" "$INST2"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC2" \
VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST2" --no-run 2>&1)
RC=$?
assert_eq "同版本内容更新安装退出码 0" "0" "$RC"
assert_contains "同版本更新明确说明独立目录" "$OUT" "同版本内容不一致，已装入独立目录并切换修复"
CUR_REL=$(readlink "$PREFIX/lib/vpsdazi/current")
case "$CUR_REL" in
  versions/1.0.0.repair-*) ok "同版本更新 current 指向独立修复目录" ;;
  *) bad "同版本更新 current 指向独立修复目录（实际 $CUR_REL）" ;;
esac
assert_eq "同版本更新 previous 保留旧目录" "versions/1.0.0" \
"$(readlink "$PREFIX/lib/vpsdazi/previous")"
assert_file_contains "同版本更新后 current 是新内容" \
"$PREFIX/lib/vpsdazi/current/README.md" "same-version-marker"
assert_file_not_contains "previous 旧目录原样保留旧内容" \
"$PREFIX/lib/vpsdazi/versions/1.0.0/README.md" "same-version-marker"
assert_file_contains "修复目录登记了校验清单" \
"$PREFIX/lib/vpsdazi/manifests/$(basename "$CUR_REL").manifest" "bin/vpsdazi "
OLD_DIRS=$(find "$PREFIX/lib/vpsdazi/versions" -maxdepth 1 -name '*.old-*' -print)
assert_eq "同版本更新不生成 .old 副本" "" "$OLD_DIRS"
# 同版本修复后回滚：回到旧内容，再回滚切回修复版
OUT=$(env VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST2" --rollback 2>&1)
RC=$?
assert_eq "同版本修复后回滚退出码 0" "0" "$RC"
assert_eq "回滚后 current 回旧目录" "versions/1.0.0" "$(readlink "$PREFIX/lib/vpsdazi/current")"
assert_file_not_contains "回滚后内容是旧版" "$PREFIX/lib/vpsdazi/current/README.md" "same-version-marker"
OUT=$(env VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST2" --rollback 2>&1)
RC=$?
assert_eq "再次回滚退出码 0" "0" "$RC"
assert_file_contains "再次回滚后内容是修复版" "$PREFIX/lib/vpsdazi/current/README.md" "same-version-marker"

# ---------- 真升级（版本号变）：previous 保留旧版 ----------
SRC_UP="$TMP/src-up"
make_source "$SRC_UP"
echo "upgrade-marker-v2" >> "$SRC_UP/README.md"
sed -i 's/VPSDAZI_VERSION="1.0.0"/VPSDAZI_VERSION="1.0.1"/' "$SRC_UP/bin/vpsdazi"
INST_UP="$TMP/install-up.sh"
make_installer "$SRC_UP" "$INST_UP"
sed -i 's/^VPSDAZI_RELEASE_VERSION=.*/VPSDAZI_RELEASE_VERSION="1.0.1"/' "$INST_UP"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC_UP" \
VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST_UP" --no-run 2>&1)
RC=$?
assert_eq "升级安装退出码 0" "0" "$RC"
assert_contains "升级打印旧版本到新版本" "$OUT" "vpsdazi 1.0.0 → vpsdazi 1.0.1"
assert_contains "升级说明旧版保留可回滚" "$OUT" "保留为上一版本"
assert_contains "升级文案区分更新安装" "$OUT" "更新安装"
assert_contains "升级后打印日常启动命令" "$OUT" "日常启动："
assert_eq "升级后 current 指向 versions/1.0.1" "versions/1.0.1" \
"$(readlink "$PREFIX/lib/vpsdazi/current")"
PREV_TARGET=$(readlink "$PREFIX/lib/vpsdazi/previous")
case "$PREV_TARGET" in
  versions/1.0.0.repair-*) ok "升级后 previous 指向旧版目录（修复目录）" ;;
  *) bad "升级后 previous 指向旧版目录（实际 $PREV_TARGET）" ;;
esac
assert_file_contains "升级后 current 是新内容" \
"$PREFIX/lib/vpsdazi/current/README.md" "upgrade-marker-v2"
assert_file_not_contains "previous 保留旧内容" \
"$PREFIX/lib/vpsdazi/$PREV_TARGET/README.md" "upgrade-marker-v2"
VER=$("$PREFIX/bin/vpsdazi" --version 2>/dev/null)
assert_contains "升级后命令仍可运行" "$VER" "1.0.1"
OLD_DIRS=$(find "$PREFIX/lib/vpsdazi/versions" -maxdepth 1 -name '*.old-*' -print)
assert_eq "真升级也不生成 .old 副本" "" "$OLD_DIRS"

# ---------- 校验失败：中止且旧版不动 ----------
SRC3="$TMP/src3"
make_source "$SRC3"
echo "upgrade-marker-v2" >> "$SRC3/README.md"
sed -i 's/VPSDAZI_VERSION="1.0.0"/VPSDAZI_VERSION="1.0.1"/' "$SRC3/bin/vpsdazi"
INST3="$TMP/install3.sh"
make_installer "$SRC3" "$INST3"
sed -i 's/^VPSDAZI_RELEASE_VERSION=.*/VPSDAZI_RELEASE_VERSION="1.0.1"/' "$INST3"
# 清单生成之后篡改来源文件，哈希必然对不上
echo "tampered-content" >> "$SRC3/README.md"
CUR_BEFORE=$(readlink "$PREFIX/lib/vpsdazi/current")
PREV_BEFORE=$(readlink "$PREFIX/lib/vpsdazi/previous")
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC3" \
  VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST3" --no-run 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then
  ok "校验失败退出码非 0"
else
  bad "校验失败退出码非 0"
fi
assert_contains "校验失败明确报错" "$OUT" "校验失败"
assert_eq "校验失败后 current 不变" "$CUR_BEFORE" \
  "$(readlink "$PREFIX/lib/vpsdazi/current")"
assert_eq "校验失败后 previous 不变" "$PREV_BEFORE" \
  "$(readlink "$PREFIX/lib/vpsdazi/previous")"
assert_file_contains "校验失败后旧版内容还在" \
  "$PREFIX/lib/vpsdazi/current/README.md" "upgrade-marker-v2"
assert_file_not_contains "篡改内容没有装进去" \
  "$PREFIX/lib/vpsdazi/current/README.md" "tampered-content"
LEFTOVER=$(find "$PREFIX/lib/vpsdazi/versions" -maxdepth 1 -name '.tmp-*' -print)
assert_eq "校验失败后无 staging 残留" "" "$LEFTOVER"
VER=$("$PREFIX/bin/vpsdazi" --version 2>/dev/null)
assert_contains "校验失败后旧命令仍可运行" "$VER" "1.0.1"

# MANIFEST 占位/为空：拒绝安装，绝不跳过校验
awk '
  $0 == "__MANIFEST_BEGIN__" { print; skip = 1; next }
  $0 == "__MANIFEST_END__" { skip = 0 }
  !skip
' "$INST1" > "$TMP/install-placeholder.sh"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC1" \
  VPSDAZI_INSTALL_PREFIX="$TMP/prefix-placeholder" \
  bash "$TMP/install-placeholder.sh" --no-run 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then
  ok "MANIFEST 为空时拒绝安装"
else
  bad "MANIFEST 为空时拒绝安装"
fi
assert_contains "MANIFEST 为空时说明原因" "$OUT" "校验清单（MANIFEST）为空"
if [ ! -e "$TMP/prefix-placeholder/lib/vpsdazi/current" ]; then
  ok "MANIFEST 为空时没有装出 current"
else
  bad "MANIFEST 为空时没有装出 current"
fi

# ---------- --rollback：非测试模式可用，校验旧版完整性后互换 ----------
OUT=$(env VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST_UP" --rollback 2>&1)
RC=$?
assert_eq "非测试模式回滚退出码 0" "0" "$RC"
assert_contains "回滚说明校验与自检通过" "$OUT" "完整性校验与自检均通过"
assert_eq "回滚后 current 指向旧版" "$PREV_BEFORE" \
  "$(readlink "$PREFIX/lib/vpsdazi/current")"
assert_eq "回滚后 previous 指向被换下的版本" "versions/1.0.1" \
  "$(readlink "$PREFIX/lib/vpsdazi/previous")"
assert_file_not_contains "回滚后内容是旧版" \
  "$PREFIX/lib/vpsdazi/current/README.md" "upgrade-marker-v2"
VER=$("$PREFIX/bin/vpsdazi" --version 2>/dev/null)
assert_contains "回滚后命令可运行" "$VER" "1.0.0"
OUT=$(env VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST_UP" --rollback 2>&1)
RC=$?
assert_eq "再次回滚退出码 0（互换回来）" "0" "$RC"
assert_file_contains "再次回滚后内容是新版" \
  "$PREFIX/lib/vpsdazi/current/README.md" "upgrade-marker-v2"

# 外部篡改 previous 后回滚必须拒绝，current 不变
echo "externally-tampered" >> "$PREFIX/lib/vpsdazi/$PREV_BEFORE/README.md"
OUT=$(env VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST_UP" --rollback 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then ok "篡改 previous 后回滚拒绝"; else bad "篡改 previous 后回滚拒绝"; fi
assert_contains "篡改回滚拒绝说明完整性" "$OUT" "完整性校验没过"
assert_eq "篡改回滚拒绝后 current 不变" "versions/1.0.1" "$(readlink "$PREFIX/lib/vpsdazi/current")"
# 还原篡改（删掉追加行），后续用例继续用这棵 previous
sed -i '$d' "$PREFIX/lib/vpsdazi/$PREV_BEFORE/README.md"

# 没有登记清单的旧版（本功能之前的安装）拒绝自动回滚
mv "$PREFIX/lib/vpsdazi/manifests/$(basename "$PREV_BEFORE").manifest" "$TMP/saved-manifest"
OUT=$(env VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST_UP" --rollback 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then ok "无登记清单回滚拒绝"; else bad "无登记清单回滚拒绝"; fi
assert_contains "无登记清单说明原因" "$OUT" "没有登记的校验清单"
assert_eq "无登记清单拒绝后 current 不变" "versions/1.0.1" "$(readlink "$PREFIX/lib/vpsdazi/current")"
mv "$TMP/saved-manifest" "$PREFIX/lib/vpsdazi/manifests/$(basename "$PREV_BEFORE").manifest"

# ---------- 自检失败：自动切回旧版并报告，不假成功 ----------
SRC_BAD="$TMP/src-bad"
make_source "$SRC_BAD"
sed -i 's/VPSDAZI_VERSION="1.0.0"/VPSDAZI_VERSION="1.0.2"/' "$SRC_BAD/bin/vpsdazi"
# doctor 模拟失败：--version 正常、清单校验能过，切换后自检必须拦下
sed -i 's/echo "自检完成：以上只读，没有改动。"/echo "自检模拟失败"; return 1/' "$SRC_BAD/bin/vpsdazi"
INST_BAD="$TMP/install-bad.sh"
make_installer "$SRC_BAD" "$INST_BAD"
sed -i 's/^VPSDAZI_RELEASE_VERSION=.*/VPSDAZI_RELEASE_VERSION="1.0.2"/' "$INST_BAD"
CUR_BEFORE=$(readlink "$PREFIX/lib/vpsdazi/current")
PREV_BEFORE2=$(readlink "$PREFIX/lib/vpsdazi/previous")
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC_BAD" \
  VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST_BAD" --no-run 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then ok "自检失败安装退出码非 0"; else bad "自检失败安装退出码非 0"; fi
assert_contains "自检失败明确报告" "$OUT" "自检失败"
assert_contains "自检失败报告已自动切回" "$OUT" "已自动切回旧版"
assert_eq "自检失败后 current 切回旧版" "$CUR_BEFORE" "$(readlink "$PREFIX/lib/vpsdazi/current")"
assert_eq "自检失败后 previous 恢复" "$PREV_BEFORE2" "$(readlink "$PREFIX/lib/vpsdazi/previous")"
VER=$("$PREFIX/bin/vpsdazi" --version 2>/dev/null)
assert_contains "自检失败后旧命令仍可运行" "$VER" "1.0.1"
if [ -d "$PREFIX/lib/vpsdazi/versions/1.0.2" ]; then ok "自检失败新版本目录保留未启用"; else bad "自检失败新版本目录保留未启用"; fi
assert_file_contains "自检失败后安装状态仍记旧版" "$PREFIX/lib/vpsdazi/install-state" "current=$CUR_BEFORE"

# 首次安装自检失败：撤销 current/命令链接，不留半成品
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC_BAD" \
  VPSDAZI_INSTALL_PREFIX="$TMP/prefix-bad-first" bash "$INST_BAD" --no-run 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then ok "首次自检失败退出码非 0"; else bad "首次自检失败退出码非 0"; fi
assert_contains "首次自检失败报告撤销" "$OUT" "已撤销 current 与命令链接"
if [ ! -e "$TMP/prefix-bad-first/lib/vpsdazi/current" ] && [ ! -L "$TMP/prefix-bad-first/lib/vpsdazi/current" ]; then
  ok "首次自检失败无 current 残留"
else
  bad "首次自检失败无 current 残留"
fi
if [ ! -e "$TMP/prefix-bad-first/bin/vpsdazi" ] && [ ! -L "$TMP/prefix-bad-first/bin/vpsdazi" ]; then
  ok "首次自检失败无命令链接残留"
else
  bad "首次自检失败无命令链接残留"
fi

# ---------- 状态格式协调：不兼容拒绝切换不丢，兼容原样保留 ----------
STATE_TMP="$TMP/state-fmt"
mkdir -p "$STATE_TMP"
printf 'version=99\nstarted_at=2026-01-01T00:00:00Z\nmode=new\nstep.1.state=success_verified\n' > "$STATE_TMP/oneclick-progress.txt"
cp "$STATE_TMP/oneclick-progress.txt" "$TMP/progress-before.txt"
CUR_BEFORE=$(readlink "$PREFIX/lib/vpsdazi/current")
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC_UP" VPSDAZI_STATE_DIR="$STATE_TMP" \
  VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST_UP" --no-run 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then ok "未来状态格式拒绝切换"; else bad "未来状态格式拒绝切换"; fi
assert_contains "未来状态格式说明不兼容" "$OUT" "状态格式不兼容"
assert_eq "未来状态格式 current 不变" "$CUR_BEFORE" "$(readlink "$PREFIX/lib/vpsdazi/current")"
if cmp -s "$TMP/progress-before.txt" "$STATE_TMP/oneclick-progress.txt"; then
  ok "未来状态格式进度文件原样保留不丢"
else
  bad "未来状态格式进度文件原样保留不丢"
fi
# 回滚同样受状态格式协调约束（上一版本登记支持到 v2，v99 拒绝）
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_STATE_DIR="$STATE_TMP" \
  VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST_UP" --rollback 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then ok "未来状态格式回滚拒绝"; else bad "未来状态格式回滚拒绝"; fi
assert_eq "未来状态格式回滚拒绝 current 不变" "$CUR_BEFORE" "$(readlink "$PREFIX/lib/vpsdazi/current")"
# v2 兼容：切换成功且进度原样保留，切换前快照留存
printf 'version=2\nstarted_at=2026-01-01T00:00:00Z\nmode=new\nsnapshot=none\nbiz_listeners=unknown\nbiz_services=\nstep.1.state=success_verified\nend=1\n' > "$STATE_TMP/oneclick-progress.txt"
cp "$STATE_TMP/oneclick-progress.txt" "$TMP/progress-v2.txt"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC_UP" VPSDAZI_STATE_DIR="$STATE_TMP" \
  VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST_UP" --no-run 2>&1)
RC=$?
assert_eq "v2 状态格式切换成功" "0" "$RC"
if cmp -s "$TMP/progress-v2.txt" "$STATE_TMP/oneclick-progress.txt"; then
  ok "v2 进度切换后原样保留"
else
  bad "v2 进度切换后原样保留"
fi
SNAP=$(find "$PREFIX/lib/vpsdazi/state-snapshots" -name oneclick-progress.txt -print 2>/dev/null | head -n 1)
if [ -n "$SNAP" ] && cmp -s "$SNAP" "$TMP/progress-v2.txt"; then
  ok "切换前状态快照留存且内容一致"
else
  bad "切换前状态快照留存且内容一致"
fi
assert_file_contains "版本登记状态格式支持" \
  "$PREFIX/lib/vpsdazi/manifests/1.0.1.state-format" "state_format_max=2"

# 没有 previous 时回滚报错
OUT=$(env VPSDAZI_INSTALL_PREFIX="$TMP/prefix-empty" bash "$INST_UP" --rollback 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then
  ok "无 previous 时回滚报错"
else
  bad "无 previous 时回滚报错"
fi
assert_contains "无 previous 时说明原因" "$OUT" "没有可回滚的上一版本"

# ---------- 测试模式 tarball 来源 ----------
mkdir -p "$TMP/pkg/vpsdazi-1.0.1"
cp -a "$SRC_UP"/. "$TMP/pkg/vpsdazi-1.0.1/"
tar -czf "$TMP/pkg.tar.gz" -C "$TMP/pkg" vpsdazi-1.0.1
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_TARBALL_URL="file://$TMP/pkg.tar.gz" \
VPSDAZI_INSTALL_PREFIX="$TMP/prefix-tarball" bash "$INST_UP" --no-run 2>&1)
RC=$?
assert_eq "测试模式 tarball 安装退出码 0" "0" "$RC"
assert_eq "tarball 安装 current 正确" "versions/1.0.1" \
"$(readlink "$TMP/prefix-tarball/lib/vpsdazi/current")"

# ---------- 非测试模式：环境变量不能覆盖下载来源 ----------
# 用 PATH 里的假 curl 记录参数并立即失败：既不真联网，
# 又能证明安装器用的是写死的固定 commit 地址而不是环境变量。
STUB="$TMP/stubbin"
mkdir -p "$STUB"
cat > "$STUB/curl" <<'STUB_EOF'
#!/usr/bin/env bash
echo "$@" >> "$CURL_LOG"
exit 22
STUB_EOF
chmod +x "$STUB/curl"
CUR_BEFORE=$(readlink "$PREFIX/lib/vpsdazi/current")
chmod go-w "$PREFIX" "$PREFIX/lib" "$PREFIX/lib/vpsdazi" "$PREFIX/lib/vpsdazi/versions" "$PREFIX/bin"
OUT=$(env -u VPSDAZI_TEST_MODE \
VPSDAZI_SOURCE_DIR="$SRC_UP" \
VPSDAZI_TARBALL_URL="https://example.invalid/evil.tar.gz" \
VPSDAZI_INSTALL_PREFIX="$PREFIX" \
CURL_LOG="$TMP/curl.log" PATH="$STUB:$PATH" \
bash "$INST_UP" --no-run 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then
ok "非测试模式假 curl 失败时安装中止"
else
bad "非测试模式假 curl 失败时安装中止"
fi
assert_contains "非测试模式打印写死的固定地址" "$OUT" \
"https://codeload.github.com/johnnyliat/vpsdazi/tar.gz/$PIN"
assert_contains "非测试模式说明已忽略 SOURCE_DIR" "$OUT" \
"已忽略 VPSDAZI_SOURCE_DIR"
assert_not_contains "非测试模式不打印测试横幅" "$OUT" "【测试模式】"
assert_contains "curl 实际收到固定地址" "$(cat "$TMP/curl.log")" \
"https://codeload.github.com/johnnyliat/vpsdazi/tar.gz/$PIN"
assert_not_contains "curl 没收到环境变量里的地址" "$(cat "$TMP/curl.log")" \
"example.invalid"
assert_eq "下载失败后 current 不变" "$CUR_BEFORE" \
"$(readlink "$PREFIX/lib/vpsdazi/current")"

# PIN 仍是占位时非测试模式直接拒绝，连下载都不尝试
sed "s/$PIN/__PIN_COMMIT__/" "$INST1" > "$TMP/install-nopin.sh"
OUT=$(env -u VPSDAZI_TEST_MODE \
VPSDAZI_INSTALL_PREFIX="$TMP/prefix-nopin" \
CURL_LOG="$TMP/curl-nopin.log" PATH="$STUB:$PATH" \
bash "$TMP/install-nopin.sh" --no-run 2>&1)
RC=$?
if [ "$RC" -ne 0 ]; then
ok "PIN 占位时非测试模式拒绝安装"
else
bad "PIN 占位时非测试模式拒绝安装"
fi
assert_contains "PIN 占位时说明原因" "$OUT" "固定提交号尚未填入"
if [ ! -e "$TMP/curl-nopin.log" ]; then
ok "PIN 占位时没有尝试下载"
else
bad "PIN 占位时没有尝试下载"
fi

# ---------- 默认安装必须 root：非 root 直接提示，不下载不写入 ----------
# CI 本身是非 root 直接跑；本地以 root 跑测试时用 runuser 切 nobody。
# 仓库路径对 nobody 不可读时跳过真实运行，只保留下方文案断言。
ROOT_GATE_OUT=""; ROOT_GATE_RC=""
if [ "$(id -u)" -ne 0 ]; then
  ROOT_GATE_OUT=$(env -u VPSDAZI_TEST_MODE -u VPSDAZI_INSTALL_PREFIX HOME="$TMP/home" bash "$REPO_DIR/install.sh" --no-run 2>&1); ROOT_GATE_RC=$?
elif command -v runuser >/dev/null 2>&1 && runuser -u nobody -- test -r "$REPO_DIR/install.sh" 2>/dev/null; then
  ROOT_GATE_OUT=$(runuser -u nobody -- env -u VPSDAZI_TEST_MODE -u VPSDAZI_INSTALL_PREFIX HOME="$TMP/home" bash "$REPO_DIR/install.sh" --no-run 2>&1); ROOT_GATE_RC=$?
fi
if [ -n "$ROOT_GATE_RC" ]; then
  assert_eq "非 root 默认安装退出码 1" "1" "$ROOT_GATE_RC"
  assert_contains "非 root 默认安装直接提示 sudo -i" "$ROOT_GATE_OUT" "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i"
  assert_not_contains "非 root 默认安装不下载" "$ROOT_GATE_OUT" "下载固定版本"
else
  echo "跳过：当前环境无法以非 root 身份运行安装器，root 门禁只查文案"
fi
assert_file_contains "安装器含 root 门禁文案" "$REPO_DIR/install.sh" "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i"
assert_file_contains "主菜单含 root 门禁文案" "$REPO_DIR/bin/vpsdazi" "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i"

# ---------- --help ----------
OUT=$(bash "$REPO_DIR/install.sh" --help 2>&1)
RC=$?
assert_eq "--help 退出码 0" "0" "$RC"
assert_contains "--help 说明 --local" "$OUT" "--local"
assert_contains "--help 说明 --no-run" "$OUT" "--no-run"
assert_contains "--help 说明 --rollback" "$OUT" "--rollback"


# 对抗审阅：5.1.1 首升无登记清单——与已知清单完全一致补登记可回滚，
# 对不上明说不可自动回滚。旧树从 pin commit 取（仓库内可达才测 exact）。
LEGACY_PREFIX="$TMP/prefix-legacy"
mkdir -p "$LEGACY_PREFIX/lib/vpsdazi/versions/5.2.0/bin" "$LEGACY_PREFIX/lib/vpsdazi/versions/5.1.1/bin" "$LEGACY_PREFIX/bin"
printf '#!/bin/sh\necho vpsdazi 5.2.0\n' > "$LEGACY_PREFIX/lib/vpsdazi/versions/5.2.0/bin/vpsdazi"
printf '#!/bin/sh\necho vpsdazi 5.1.1\n' > "$LEGACY_PREFIX/lib/vpsdazi/versions/5.1.1/bin/vpsdazi"
chmod +x "$LEGACY_PREFIX/lib/vpsdazi/versions/5.2.0/bin/vpsdazi" "$LEGACY_PREFIX/lib/vpsdazi/versions/5.1.1/bin/vpsdazi"
ln -s versions/5.2.0 "$LEGACY_PREFIX/lib/vpsdazi/current"
ln -s versions/5.1.1 "$LEGACY_PREFIX/lib/vpsdazi/previous"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_STATE_DIR="$TMP/legacy-state" VPSDAZI_INSTALL_PREFIX="$LEGACY_PREFIX" bash "$REPO_DIR/install.sh" --rollback 2>&1); RC=$?
if [ "$RC" -ne 0 ]; then ok "审阅 5.1.1对不上清单拒绝回滚"; else bad "审阅 5.1.1对不上清单拒绝回滚"; fi
assert_contains "审阅 5.1.1首升不可回滚明说" "$OUT" "不可自动回滚"
if git -C "$REPO_DIR" cat-file -e "aeb0068fb38e8b5f14a13155f7732f2e83aae1ac^{commit}" 2>/dev/null; then
  rm -rf "$LEGACY_PREFIX/lib/vpsdazi/versions/5.1.1"
  mkdir -p "$LEGACY_PREFIX/lib/vpsdazi/versions/5.1.1"
  sed -n '/^__LEGACY_511_MANIFEST_BEGIN__$/,/^__LEGACY_511_MANIFEST_END__$/p' "$REPO_DIR/install.sh" | sed '1d;$d' | while IFS=' ' read -r _rel _hash; do
    mkdir -p "$LEGACY_PREFIX/lib/vpsdazi/versions/5.1.1/$(dirname "$_rel")"
    git -C "$REPO_DIR" show "aeb0068fb38e8b5f14a13155f7732f2e83aae1ac:$_rel" > "$LEGACY_PREFIX/lib/vpsdazi/versions/5.1.1/$_rel"
  done
  chmod +x "$LEGACY_PREFIX/lib/vpsdazi/versions/5.1.1/bin/vpsdazi"
  chmod -R go-w "$LEGACY_PREFIX"
  OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_STATE_DIR="$TMP/legacy-state" VPSDAZI_INSTALL_PREFIX="$LEGACY_PREFIX" bash "$REPO_DIR/install.sh" --rollback 2>&1); RC=$?
  assert_eq "审阅 5.1.1 exact补登记回滚成功" "0" "$RC"
  assert_contains "审阅 5.1.1补登记明说" "$OUT" "已补登记"
  if [ -f "$LEGACY_PREFIX/lib/vpsdazi/manifests/5.1.1.manifest" ]; then ok "审阅 5.1.1清单已登记"; else bad "审阅 5.1.1清单已登记"; fi
  assert_eq "审阅 回滚后current为5.1.1" "versions/5.1.1" "$(readlink "$LEGACY_PREFIX/lib/vpsdazi/current")"
fi

# 安装锁并发：持锁时第二安装器应被拒（flock 全程）
LOCK_TMP=$(mktemp -d)
mkdir -p "$LOCK_TMP/lib/vpsdazi"
( exec 9>"$LOCK_TMP/lib/vpsdazi/.install.lock"; flock -n 9; sleep 3 ) &
LOCK_PID=$!
sleep 1
OUT=$(VPSDAZI_TEST_MODE=1 VPSDAZI_INSTALL_PREFIX="$LOCK_TMP" bash "$REPO_DIR/install.sh" --local --no-run 2>&1); RC=$?
if [ "$RC" -ne 0 ]; then assert_contains "安装锁并发拒绝" "$OUT" "另一安装正在进行"; else bad "安装锁并发拒绝"; fi
wait "$LOCK_PID" 2>/dev/null || true
rm -rf "$LOCK_TMP"

# ---------- 7.0.1 回归：F1 执行权限 / C9 清理规范化 / C10 锁软链接 ----------
# F1：入口丢 +x 后同版本重装应恢复执行权限并直接执行自检
V701_PREFIX="$TMP/prefix-v701"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC1" \
  VPSDAZI_INSTALL_PREFIX="$V701_PREFIX" bash "$INST1" --no-run 2>&1); RC=$?
assert_eq "F1 首次安装退出码 0" "0" "$RC"
chmod -x "$V701_PREFIX/lib/vpsdazi/versions/1.0.0/bin/vpsdazi"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC1" \
  VPSDAZI_INSTALL_PREFIX="$V701_PREFIX" bash "$INST1" --no-run 2>&1); RC=$?
assert_eq "F1 丢+x同版本重装退出码 0" "0" "$RC"
if [ -x "$V701_PREFIX/lib/vpsdazi/versions/1.0.0/bin/vpsdazi" ]; then
  ok "F1 内容验过后恢复执行权限"
else bad "F1 内容验过后恢复执行权限"; fi
VER=$("$V701_PREFIX/bin/vpsdazi" --version 2>/dev/null); RC=$?
assert_eq "F1 装好命令可直接执行" "0" "$RC"
assert_contains "F1 直接执行报版本" "$VER" "1.0.0"
# 自检不用 bash 绕执行权限（静态断言：self_check/verify 无 bash 入口）
# shellcheck disable=SC2016,SC2154 # 字面匹配源码
if sed -n '/^verify_tree()/,/^self_check_dir()/p' "$REPO_DIR/install.sh" | grep -q 'bash "$vdir/bin/vpsdazi"' \
   || sed -n '/^self_check_dir()/,/^switch_current()/p' "$REPO_DIR/install.sh" | grep -q 'bash "$dir/bin/vpsdazi"'; then
  bad "F1 自检直接执行不绕+x"
else ok "F1 自检直接执行不绕+x"; fi
# C9：清理前规范化 current/previous，失败跳过删除（静态断言）
# shellcheck disable=SC2016 # 字面匹配源码
if sed -n '/成功后清理既不是 current/,/^if \[ "$REPAIRED"/p' "$REPO_DIR/install.sh" | grep -q 'normalize_version_target' \
   && sed -n '/成功后清理既不是 current/,/^if \[ "$REPAIRED"/p' "$REPO_DIR/install.sh" | grep -q '_cleanup_ok'; then
  ok "C9 清理规范化后比失败跳过"
else bad "C9 清理规范化后比失败跳过"; fi
# 审阅16 清理规范化处理 versions/./x/：current 带 ./ 与尾斜杠指向
# repair 目录，升级后它成为 previous，清理不能误删；真历史目录仍清
cp -a "$V701_PREFIX/lib/vpsdazi/versions/1.0.0" "$V701_PREFIX/lib/vpsdazi/versions/1.0.0.repair-keep"
mkdir -p "$V701_PREFIX/lib/vpsdazi/versions/0.9.0.repair-old"
printf 'old\n' > "$V701_PREFIX/lib/vpsdazi/versions/0.9.0.repair-old/marker"
ln -sfn 'versions/./1.0.0.repair-keep/' "$V701_PREFIX/lib/vpsdazi/current"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC_UP" \
  VPSDAZI_INSTALL_PREFIX="$V701_PREFIX" bash "$INST_UP" --no-run 2>&1); RC=$?
assert_eq "审阅16 versions/./x/升级退出码 0" "0" "$RC"
assert_eq "审阅16 previous规范化为versions/x" "versions/1.0.0.repair-keep" \
  "$(readlink "$V701_PREFIX/lib/vpsdazi/previous")"
if [ -d "$V701_PREFIX/lib/vpsdazi/versions/1.0.0.repair-keep" ]; then
  ok "审阅16 清理不误删previous repair目录"
else bad "审阅16 清理不误删previous repair目录"; fi
if [ -e "$V701_PREFIX/lib/vpsdazi/versions/0.9.0.repair-old" ]; then
  bad "审阅16 清理仍删真历史repair目录"
else ok "审阅16 清理仍删真历史repair目录"; fi
# C10：安装目录链软链接抢锁前拒绝，不在链接目标建锁（安装+回滚）
V701_LINK_PREFIX="$TMP/prefix-v701-link"
V701_LINK_TARGET="$TMP/prefix-v701-target"
mkdir -p "$V701_LINK_PREFIX" "$V701_LINK_TARGET"
ln -s "$V701_LINK_TARGET" "$V701_LINK_PREFIX/lib"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC1" \
  VPSDAZI_INSTALL_PREFIX="$V701_LINK_PREFIX" bash "$INST1" --no-run 2>&1); RC=$?
if [ "$RC" -ne 0 ]; then ok "C10 目录链软链接拒绝安装"; else bad "C10 目录链软链接拒绝安装"; fi
assert_contains "C10 软链接拒绝明说" "$OUT" "软链接"
if [ -e "$V701_LINK_TARGET/vpsdazi/.install.lock" ]; then
  bad "C10 不穿透软链接建锁"
else ok "C10 不穿透软链接建锁"; fi
OUT=$(env VPSDAZI_INSTALL_PREFIX="$V701_LINK_PREFIX" bash "$INST1" --rollback 2>&1); RC=$?
if [ "$RC" -ne 0 ]; then ok "C10 回滚路径软链接拒绝"; else bad "C10 回滚路径软链接拒绝"; fi
if [ -e "$V701_LINK_TARGET/vpsdazi/.install.lock" ]; then
  bad "C10 回滚不穿透软链接建锁"
else ok "C10 回滚不穿透软链接建锁"; fi
# C10：锁文件本身是软链接拒绝且不写穿目标
V701_LOCK_PREFIX="$TMP/prefix-v701-locklink"
mkdir -p "$V701_LOCK_PREFIX/lib/vpsdazi"
printf 'victim\n' > "$TMP/v701-victim.txt"
ln -s "$TMP/v701-victim.txt" "$V701_LOCK_PREFIX/lib/vpsdazi/.install.lock"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC1" \
  VPSDAZI_INSTALL_PREFIX="$V701_LOCK_PREFIX" bash "$INST1" --no-run 2>&1); RC=$?
if [ "$RC" -ne 0 ]; then ok "C10 锁软链接拒绝"; else bad "C10 锁软链接拒绝"; fi
assert_eq "C10 锁软链接不写穿目标" "victim" "$(cat "$TMP/v701-victim.txt")"

echo "----------------------------------------"
echo "test-install：通过 $PASS，失败 $FAIL"
if [ "$FAIL" -eq 0 ]; then
exit 0
fi
exit 1
