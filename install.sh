#!/usr/bin/env bash
# VPS 搭子 vpsdazi 1.1.0 一行安装入口：用户只敲一行命令，不用克隆仓库。
#   bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)
# 做什么：下载固定版本、逐文件校验、装到版本目录、原子切换、打开中文菜单。
# 好处：小白不用懂 git 和目录结构。首次安装敲这一行；日常打开只敲 vpsdazi；
#       更新敲 vpsdazi update（或重跑这一行），日常使用不用重跑安装命令。
# 代价：需要联网下载；会写入安装目录（root 装到 /usr/local，普通用户装到 ~/.local）。
#       只装搭子本身，不改服务器配置；旧版本保留，可用 --rollback 切回。
#       同版本重跑且校验一致直接报已是当前版本，不重装、不留 .old 副本；
#       同版本内容不一致拒绝悄悄覆盖并报错。
#
# 信任模型（说清楚，不夸大）：
#   - 下载地址写死为某个固定 commit 的 tarball。git commit 的内容不可变，
#     同一个 commit 号永远对应同一份代码，不会像浮动分支那样悄悄变化。
#   - 下载后按本文件内嵌的 MANIFEST 逐文件核对 sha256，任一文件对不上、
#     缺失或多出未登记文件，就停止安装且不动现有安装。这能发现下载损坏、
#     传输篡改和内容与发布版本不一致。
#   - 这不能防仓库账号本身被盗：如果攻击者能改仓库，也能改 install.sh 里
#     的 commit 号和 MANIFEST。真正的签名验证（如 minisign/GPG）是后续项，
#     1.1.0 尚未提供，不要把校验和当成签名。
#   - install.sh 自身不在 MANIFEST 内（避免自引用：填入清单会改变自身哈希）。
#     它的可信度来自用户获取它的那条通道（HTTPS 到 GitHub 官方域名）。
set -eu

# ---- 固定版本与校验清单（发布时由协调人填入，不要手改） ----
VPSDAZI_RELEASE_VERSION="1.1.0"
# 协调人推送后把占位符换成发布 commit 的完整 40 位 SHA。
VPSDAZI_PIN_COMMIT="2c211b5319994bf2cee1d749d5a05091fcd5d5d8"
# MANIFEST 每行格式：相对路径 空格 sha256。由 scripts/gen-manifest.sh 生成，
# 填入下面两个标记之间（保留标记行）。为空或仍是占位时安装器拒绝安装，
# 绝不跳过校验。
MANIFEST_TEXT=$(cat <<'__VPSDAZI_MANIFEST_EOF__'
__MANIFEST_BEGIN__
LICENSE 2fb99e49d877c23706f49c270297f9e3429089c61b93043ef4f4a9cd0cfc7cf7
README.md 05f3a15bd4efc8979ad6a80b999f17578a26b1605abb0c4c1b2992383dcad197
bin/vpsdazi 8860648eaacf3acd8502a751e56b6695932729a0656993b04687096b16a83a64
catalog/tools.tsv ddb6ea8e9d1a3a89500657ac667d30090119814bfeffd599a78c056ee7a92c88
core/detect.sh 7681e727f2cb02e34b36a5099cb60cec8233c42bc01c623f6c8523d04c627dcf
core/diagnostics.sh b4f99ba1faf1d3e5a81ad9ce0c226650f5e383594ed036d762d660760dca6594
core/exec.sh 357cb4e55d5a7091161177e793ed271174c0c7c40e8b4326af48f377b049c05c
core/rules.sh 1959eabdd785b86c75cd7ef94224885f18acf214e529ea852f9dabc9275cc4ea
core/state.sh 049d9c5576c55172f8429fe5d01fc33efcfb8d02993b05fe1fc81d7146e2ba12
core/toolbox.sh e6533c692c0f6c26d1af8184199dcd62de366c82f9c4abd48da0e45448232275
core/ui.sh ce38544c8b08be58735ef6b42e0270d808670eda3c9d4f9ec255b13989dfa1c2
docs/beginner-guide.md d9c5cce346c390a5503ee44f6e470fd8f1a443d5eb547d54800edd1dbc129b6f
docs/recovery-guide.md 3a99b0e75fcfa64b3cdc915f608c0c1c210d41d3011abedbdd2dda0bacf0e328
docs/roadmap.md 0b96ca120d73a784d0d752673f272c6768fe77f168274014418a185f9db2aee0
docs/security-model.md 4b2e1730bba0b3e48e7fe112c7e949a3cf77ed89704c8d8f5aecffa0f2c52f57
docs/tool-selection.md 8d6b6390a5f00dcaa82068e228ea258af8655bf7c48f1a4f340ab44b5839a82e
docs/tool-source-audit.md bbb9f3d4e267ed75af431901e6abda39b620ee9796c1c7df1bb21cc4c28563ee
scripts/gen-manifest.sh 40dd56d58e66e3f01f7ce795251880fb7bc24a609c280eadea05cf5dbad129ae
__MANIFEST_END__
__VPSDAZI_MANIFEST_EOF__
)

# 下载地址写死，不接受任何环境变量覆盖。仅测试模式
# （VPSDAZI_TEST_MODE=1）才允许用本地目录或测试 tarball 地址代替，
# 且会打印醒目横幅；正式安装请勿设置测试模式。
DOWNLOAD_URL="https://codeload.github.com/johnnyliat/vpsdazi/tar.gz/$VPSDAZI_PIN_COMMIT"
TEST_MODE=0
if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
  TEST_MODE=1
fi

NO_RUN=0
ROLLBACK=0
for arg in "$@"; do
  case "$arg" in
    --no-run) NO_RUN=1 ;;
    --rollback) ROLLBACK=1 ;;
    --help|-h)
      echo "用法：bash install.sh [--no-run] [--rollback]"
      echo "  默认下载固定版本 $VPSDAZI_RELEASE_VERSION、校验、安装后直接打开菜单。"
      echo "  --no-run    只安装不打开菜单。"
      echo "  --rollback  不下载，把 current 切回上一个版本（previous），两者互换。"
      echo "安装位置：root 装到 /usr/local，普通用户装到 ~/.local。"
      echo "首次安装：敲一行安装命令。日常启动：敲 vpsdazi 打开菜单，不用重跑安装。"
      echo "更新方式：敲 vpsdazi update，或重跑一行安装命令，就是你主动更新到固定版本。"
      exit 0 ;;
    *) echo "不认识的参数：$arg（只支持 --no-run、--rollback、--help）" >&2; exit 2 ;;
  esac
done

# 安装位置：root 装系统目录，普通用户装自己目录，不强行要 root。
# VPSDAZI_INSTALL_PREFIX 只改装到哪里，不改下载来源。
if [ -n "${VPSDAZI_INSTALL_PREFIX:-}" ]; then
  PREFIX="$VPSDAZI_INSTALL_PREFIX"
elif [ "$(id -u)" -eq 0 ]; then
  PREFIX="/usr/local"
else
  PREFIX="$HOME/.local"
fi
LIB_DIR="$PREFIX/lib/vpsdazi"
BIN_DIR="$PREFIX/bin"
BIN_LINK="$BIN_DIR/vpsdazi"
VERSION_DIR="$LIB_DIR/versions/$VPSDAZI_RELEASE_VERSION"

# ---- 清理与失败恢复 ----
# 任何一步失败都保持旧 current 可用：新版本先在临时目录校验通过才进
# 版本目录；同版本目录已存在时不挪、不覆盖——内容与校验清单一致就
# 直接报已是当前版本（不生成 .old 副本），不一致就报错拒绝悄悄覆盖。
TMP=""
STAGING=""
cleanup() {
  rc=$?
  if [ -n "$STAGING" ] && [ -d "$STAGING" ]; then
    rm -rf "$STAGING"
  fi
  if [ -n "$TMP" ] && [ -d "$TMP" ]; then
    rm -rf "$TMP"
  fi
  exit "$rc"
}
trap cleanup EXIT

die() {
  echo "$1" >&2
  exit 1
}

# 原子切换软链接：先建临时链接再 mv -T 覆盖，任何时刻链接都指向
# 一个完整目标，不会出现链接缺失的窗口。
atomic_link() {
  # $1 链接目标 $2 链接路径
  tmp_link="$2.tmp.$$"
  rm -f "$tmp_link"
  ln -s "$1" "$tmp_link" || return 1
  mv -T "$tmp_link" "$2" || { rm -f "$tmp_link"; return 1; }
}

# 把 current/previous 的链接目标规范成相对 LIB_DIR 的 versions/... 形式。
# 只接受版本目录布局内的目标，其他一律拒绝，避免误删或误切。
normalize_version_target() {
  # $1 readlink 原始目标；成功时打印 versions/...，失败返回 1
  case "$1" in
    versions/*) rel="$1" ;;
    "$LIB_DIR"/versions/*) rel="${1#"$LIB_DIR"/}" ;;
    *) return 1 ;;
  esac
  case "/$rel/" in
    */../*) return 1 ;;
  esac
  printf '%s\n' "$rel"
}

# 读某个版本目录的版本显示（跑它的 --version），跑不起来就退回目录名。
version_label_of() {
  # $1 版本目录绝对路径
  if [ -f "$1/bin/vpsdazi" ]; then
    label=$(bash "$1/bin/vpsdazi" --version 2>/dev/null | head -n 1) || label=""
    if [ -n "$label" ]; then
      printf '%s\n' "$label"
      return 0
    fi
  fi
  basename "$1"
}

# ---- --rollback：current 与 previous 互换，不下载、不校验 MANIFEST ----
do_rollback() {
  if [ ! -L "$LIB_DIR/previous" ]; then
    die "没有可回滚的上一版本（$LIB_DIR/previous 不存在）。先正常安装一次，之后更新才有上一版本可回。"
  fi
  if [ ! -L "$LIB_DIR/current" ]; then
    die "当前版本链接不存在（$LIB_DIR/current），无法互换回滚。没有改动任何文件。"
  fi
  prev_raw=$(readlink "$LIB_DIR/previous")
  cur_raw=$(readlink "$LIB_DIR/current")
  prev_rel=$(normalize_version_target "$prev_raw") || die "previous 指向不认识的位置（$prev_raw），拒绝回滚，没有改动任何文件。"
  cur_rel=$(normalize_version_target "$cur_raw") || die "current 指向不认识的位置（$cur_raw），拒绝回滚，没有改动任何文件。"
  if [ ! -f "$LIB_DIR/$prev_rel/bin/vpsdazi" ]; then
    die "上一版本目录不完整（缺 $prev_rel/bin/vpsdazi），拒绝回滚，没有改动任何文件。"
  fi
  # 先确认上一版本能跑，再切换；跑不起来就不动现有安装。
  if ! bash "$LIB_DIR/$prev_rel/bin/vpsdazi" --version >/dev/null 2>&1; then
    die "上一版本（$prev_rel）运行 --version 失败，拒绝回滚，没有改动任何文件。"
  fi
  old_label=$(version_label_of "$LIB_DIR/$cur_rel")
  new_label=$(version_label_of "$LIB_DIR/$prev_rel")
  mkdir -p "$BIN_DIR"
  atomic_link "$prev_rel" "$LIB_DIR/current" || die "回滚切换 current 失败，现有安装未改动。"
  if ! atomic_link "$cur_rel" "$LIB_DIR/previous"; then
    # current 已切过去，尽力把 previous 也补上；补不上要明说。
    echo "警告：已切回 $new_label，但 previous 链接更新失败，再次 --rollback 可能不可用。" >&2
  fi
  atomic_link "../lib/vpsdazi/current/bin/vpsdazi" "$BIN_LINK" || die "已切回 $new_label，但命令链接 $BIN_LINK 更新失败，请手动检查。"
  echo "已回滚：$old_label → $new_label"
  echo "命令入口：$BIN_LINK（再跑一次 --rollback 可切回 $old_label）"
}

if [ "$ROLLBACK" -eq 1 ]; then
  do_rollback
  exit 0
fi

# ---- 校验清单与固定 commit 先行检查（在动任何安装文件之前） ----
command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum，无法校验下载内容，停止安装。Debian/Ubuntu 可先 apt-get install -y coreutils"

# 解析 MANIFEST：占位/为空/格式不对都明确报错，绝不跳过校验继续装。
manifest_count=0
while IFS=' ' read -r rel hash extra; do
  case "$rel" in
    ''|__MANIFEST_BEGIN__|__MANIFEST_END__) continue ;;
    __MANIFEST__)
      die "校验清单（MANIFEST）仍是占位符，尚未填入，停止安装，没有改动现有安装。正式版发布前须用 scripts/gen-manifest.sh 生成并填入。" ;;
  esac
  if [ -n "${extra:-}" ] || [ -z "${hash:-}" ]; then
    die "校验清单（MANIFEST）有一行格式不对：$rel，停止安装，没有改动现有安装。"
  fi
  case "$rel" in
    /*|*..*)
      die "校验清单（MANIFEST）含不安全路径：$rel，停止安装，没有改动现有安装。" ;;
  esac
  case "$hash" in
    *[!0-9a-f]*)
      die "校验清单（MANIFEST）中 $rel 的 sha256 不是小写十六进制，停止安装。" ;;
  esac
  if [ "${#hash}" -ne 64 ]; then
    die "校验清单（MANIFEST）中 $rel 的 sha256 长度不对，停止安装。"
  fi
  manifest_count=$((manifest_count + 1))
done <<EOF
$MANIFEST_TEXT
EOF
if [ "$manifest_count" -eq 0 ]; then
  die "校验清单（MANIFEST）为空，尚未填入，停止安装，没有改动现有安装。正式版发布前须用 scripts/gen-manifest.sh 生成并填入。"
fi

pin_is_valid=0
case "$VPSDAZI_PIN_COMMIT" in
  *[!0-9a-f]*) pin_is_valid=0 ;;
  *) [ "${#VPSDAZI_PIN_COMMIT}" -eq 40 ] && pin_is_valid=1 ;;
esac

# 测试模式横幅与来源覆盖规则：非测试模式下环境变量一律不能改下载来源。
USE_SOURCE_DIR=""
USE_TARBALL_URL=""
if [ "$TEST_MODE" -eq 1 ]; then
echo "VPSDAZI_TEST_MODE=1：允许用本地目录/测试地址代替固定版本下载。"
echo "这不是正式安装通道，校验仍照常执行；正式使用请勿设置该变量。"
if [ -n "${VPSDAZI_SOURCE_DIR:-}" ]; then
USE_SOURCE_DIR="$VPSDAZI_SOURCE_DIR"
elif [ -n "${VPSDAZI_TARBALL_URL:-}" ]; then
USE_TARBALL_URL="$VPSDAZI_TARBALL_URL"
fi
else
if [ -n "${VPSDAZI_SOURCE_DIR:-}" ]; then
echo "提示：已忽略 VPSDAZI_SOURCE_DIR（非测试模式不接受环境变量改下载来源）。"
fi
if [ -n "${VPSDAZI_TARBALL_URL:-}" ]; then
echo "提示：已忽略 VPSDAZI_TARBALL_URL（非测试模式不接受环境变量改下载来源）。"
fi
fi
if [ -z "$USE_SOURCE_DIR" ] && [ -z "$USE_TARBALL_URL" ] && [ "$pin_is_valid" -eq 0 ]; then
die "固定提交号尚未填入（VPSDAZI_PIN_COMMIT 仍是占位或格式不对），停止安装，没有改动现有安装。正式版发布前须填入发布 commit 的完整 40 位 SHA。"
fi

# ---- 现有安装状态（只读探测，失败不继续） ----
OLD_CURRENT_REL=""
OLD_PREVIOUS_REL=""
OLD_LABEL="未安装"
if [ -L "$LIB_DIR/current" ]; then
cur_raw=$(readlink "$LIB_DIR/current")
OLD_CURRENT_REL=$(normalize_version_target "$cur_raw") || die "现有 current 指向不认识的位置（$cur_raw），停止安装，没有改动现有安装。"
if [ -d "$LIB_DIR/$OLD_CURRENT_REL" ]; then
OLD_LABEL=$(version_label_of "$LIB_DIR/$OLD_CURRENT_REL")
else
OLD_LABEL="未知（current 指向的目录不存在）"
fi
elif [ -e "$LIB_DIR/current" ]; then
die "$LIB_DIR/current 存在但不是软链接，布局不认识，停止安装，没有改动现有安装。"
elif [ -f "$LIB_DIR/bin/vpsdazi" ]; then
# 旧版布局（无版本目录）：文件原样保留不动，本次装入版本目录后
# 命令入口切到新版；旧布局没有 previous，--rollback 只对版本目录布局有效。
OLD_LABEL="旧版（无版本目录）"
fi
if [ -L "$LIB_DIR/previous" ]; then
prev_raw=$(readlink "$LIB_DIR/previous")
OLD_PREVIOUS_REL=$(normalize_version_target "$prev_raw") || OLD_PREVIOUS_REL=""
fi

if [ "$OLD_LABEL" = "未安装" ]; then
echo "VPS 搭子 · 首次安装（只装搭子本身，不改你的服务器配置）"
echo "装完以后日常敲 vpsdazi 打开菜单，不用再敲这一行；更新时敲 vpsdazi update。"
else
echo "VPS 搭子 · 更新安装（只更新搭子本身，不改你的服务器配置；日常打开只敲 vpsdazi）"
fi
echo "版本：$OLD_LABEL → vpsdazi $VPSDAZI_RELEASE_VERSION"

# ---- 获取源码：固定 commit tarball，或测试模式的本地来源 ----
TMP=$(mktemp -d)
SRC=""
if [ -n "$USE_SOURCE_DIR" ]; then
[ -d "$USE_SOURCE_DIR" ] || die "测试来源目录不存在：$USE_SOURCE_DIR，停止安装，没有改动现有安装。"
SRC="$USE_SOURCE_DIR"
echo "使用本地来源：$SRC"
else
command -v curl >/dev/null 2>&1 || die "缺少 curl，无法下载。Debian/Ubuntu 可先 apt-get install -y curl"
command -v tar >/dev/null 2>&1 || die "缺少 tar，无法解压。Debian/Ubuntu 可先 apt-get install -y tar"
if [ -n "$USE_TARBALL_URL" ]; then
echo "正在下载测试包：$USE_TARBALL_URL"
curl -fsSL --connect-timeout 15 "$USE_TARBALL_URL" -o "$TMP/vpsdazi.tar.gz" || die "下载失败，停止安装，没有改动现有安装。"
else
echo "正在下载固定版本：$DOWNLOAD_URL"
curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 \
"$DOWNLOAD_URL" -o "$TMP/vpsdazi.tar.gz" || die "下载失败，停止安装，没有改动现有安装。"
fi
mkdir -p "$TMP/extract"
tar -xzf "$TMP/vpsdazi.tar.gz" -C "$TMP/extract" || die "下载包解压失败，停止安装，没有改动现有安装。"
if [ -f "$TMP/extract/bin/vpsdazi" ]; then
SRC="$TMP/extract"
else
# GitHub tarball 顶层是 vpsdazi-<commit>/ 一个目录
for d in "$TMP/extract"/*/; do
if [ -f "${d}bin/vpsdazi" ]; then
SRC="${d%/}"
break
fi
done
fi
[ -n "$SRC" ] || die "下载包结构不对（找不到 bin/vpsdazi），停止安装，没有改动现有安装。"
fi

# ---- 校验一个目录树与 MANIFEST 完全一致 ----
# 逐文件 sha256、文件集合不多不少、无软链接、全部脚本 bash -n、
# bin/vpsdazi --version 含目标版本。任一失败返回 1，调用方中止，
# 现有安装不动。
verify_tree() {
  vdir="$1"
  expected="$TMP/expected.txt"
  actual_list="$TMP/actual.txt"
  : > "$expected"
  while IFS=' ' read -r rel hash extra; do
    case "$rel" in
      ''|__MANIFEST_BEGIN__|__MANIFEST_END__) continue ;;
    esac
    vfile="$vdir/$rel"
    if [ -L "$vfile" ] || [ ! -f "$vfile" ]; then
      echo "校验失败：缺少文件 $rel，停止安装，没有改动现有安装。" >&2
      return 1
    fi
    actual_hash=$(sha256sum -- "$vfile" | cut -d' ' -f1)
    if [ "$actual_hash" != "$hash" ]; then
      echo "校验失败：$rel 的 sha256 对不上（期望 $hash，实际 $actual_hash），停止安装，没有改动现有安装。" >&2
      return 1
    fi
    printf '%s\n' "$rel" >> "$expected"
  done <<EOF
$MANIFEST_TEXT
EOF
  # 文件集合必须与清单完全一致：多出未登记文件同样拒绝。
  if [ -n "$(find "$vdir" -type l -print -quit)" ]; then
    echo "校验失败：安装内容里有软链接，拒绝安装，没有改动现有安装。" >&2
    return 1
  fi
  (cd "$vdir" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort) > "$actual_list"
  LC_ALL=C sort -o "$expected" "$expected"
  if ! cmp -s "$expected" "$actual_list"; then
    echo "校验失败：文件集合与校验清单不一致（多出或缺少未登记文件），停止安装，没有改动现有安装。" >&2
    if command -v diff >/dev/null 2>&1; then
      diff "$expected" "$actual_list" >&2 || true
    fi
    return 1
  fi
  # 全部脚本语法检查
  while IFS= read -r -d '' script; do
    if ! bash -n "$script"; then
      echo "校验失败：脚本语法检查没过：${script#"$vdir"/}，停止安装，没有改动现有安装。" >&2
      return 1
    fi
  done < <(find "$vdir" -type f \( -name '*.sh' -o -path '*/bin/vpsdazi' \) -print0)
  # 版本自检：必须能跑且报出目标版本
  if [ ! -f "$vdir/bin/vpsdazi" ]; then
    echo "校验失败：缺少 bin/vpsdazi，停止安装，没有改动现有安装。" >&2
    return 1
  fi
  version_out=$(bash "$vdir/bin/vpsdazi" --version 2>/dev/null) || {
    echo "校验失败：bin/vpsdazi --version 运行失败，停止安装，没有改动现有安装。" >&2
    return 1
  }
  case "$version_out" in
    *"$VPSDAZI_RELEASE_VERSION"*) ;;
    *)
      echo "校验失败：bin/vpsdazi --version 输出「$version_out」不含 $VPSDAZI_RELEASE_VERSION，停止安装，没有改动现有安装。" >&2
      return 1 ;;
  esac
  return 0
}

# 复制清单覆盖范围到版本目录下的临时 staging 再验：staging 与
# current 完全隔离，校验失败只删 staging，旧版不受影响；
# 验过才进入正式版本目录并切换。来源目录里的 tests/ 等未登记
# 内容不会被复制进来。
mkdir -p "$LIB_DIR/versions" "$BIN_DIR"
STAGING="$LIB_DIR/versions/.tmp-$VPSDAZI_RELEASE_VERSION.$$"
if [ -e "$STAGING" ]; then
  rm -rf "$STAGING"
fi
mkdir -p "$STAGING"
# 只复制程序需要的部分（与 MANIFEST 覆盖范围一致），不复制
# tests/、.github/ 和 install.sh 自身。
for d in bin core catalog docs scripts; do
  if [ -d "$SRC/$d" ]; then
    cp -a "$SRC/$d" "$STAGING/"
  fi
done
for f in README.md LICENSE; do
  if [ -f "$SRC/$f" ]; then
    cp -a "$SRC/$f" "$STAGING/"
  fi
done
if [ -f "$STAGING/bin/vpsdazi" ]; then
  chmod +x "$STAGING/bin/vpsdazi"
fi
for f in "$STAGING"/scripts/*.sh; do
  [ -e "$f" ] || continue
  chmod +x "$f"
done


# 静默判断一个已存在的版本目录是否与 MANIFEST 完全一致
# （逐文件 sha256 + 文件集合不多不少 + 无软链接）。只判断不报错，
# 调用方决定报「已是当前版本」还是拒绝覆盖。
tree_matches_manifest() {
  tdir="$1"
  [ -d "$tdir" ] || return 1
  [ -n "$(find "$tdir" -type l -print -quit)" ] && return 1
  texpected="$TMP/existing-expected.txt"
  tactual="$TMP/existing-actual.txt"
  : > "$texpected"
  while IFS=' ' read -r rel hash extra; do
    case "$rel" in
      ''|__MANIFEST_BEGIN__|__MANIFEST_END__) continue ;;
    esac
    [ -f "$tdir/$rel" ] || return 1
    [ "$(sha256sum -- "$tdir/$rel" | cut -d' ' -f1)" = "$hash" ] || return 1
    printf '%s\n' "$rel" >> "$texpected"
  done <<EOF
$MANIFEST_TEXT
EOF
  (cd "$tdir" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort) > "$tactual"
  LC_ALL=C sort -o "$texpected" "$texpected"
  cmp -s "$texpected" "$tactual"
}

# PATH / sudo 提示：普通用户装到 ~/.local 时，当前 shell 的 PATH 和
# sudo 的 PATH 都可能不含 ~/.local/bin，直接敲 vpsdazi / sudo vpsdazi
# 会找不到命令。只给完整路径和可复制命令，绝不擅自改 shell 配置文件；
# 设置说明带备份与验证步骤，用户确认后自己粘贴。
print_path_hints() {
  case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *)
      echo "提示：$BIN_DIR 不在 PATH 里，现在请敲完整路径：$BIN_LINK"
      echo "想以后直接敲 vpsdazi，可自己把 $BIN_DIR 加进 PATH（搭子不替你改 shell 配置）："
      case "${SHELL:-}" in
        */zsh)
          echo "  1 先备份：cp ~/.zshrc ~/.zshrc.bak-vpsdazi（文件不存在可跳过）"
          echo "  2 把这一行加到 ~/.zshrc 末尾：export PATH=\"$BIN_DIR:\$PATH\""
          echo "  3 新开一个终端，敲 command -v vpsdazi 验证能找到，再敲 vpsdazi 打开"
          ;;
        */fish)
          echo "  1 先备份：cp ~/.config/fish/config.fish ~/.config/fish/config.fish.bak-vpsdazi（文件不存在可跳过）"
          echo "  2 运行这一行：fish_add_path $BIN_DIR"
          echo "  3 新开一个终端，敲 command -v vpsdazi 验证能找到，再敲 vpsdazi 打开"
          ;;
        *)
          echo "  1 先备份：cp ~/.bashrc ~/.bashrc.bak-vpsdazi（文件不存在可跳过）"
          echo "  2 把这一行加到 ~/.bashrc 末尾：export PATH=\"$BIN_DIR:\$PATH\""
          echo "  3 新开一个终端，敲 command -v vpsdazi 验证能找到，再敲 vpsdazi 打开"
          echo "  当前窗口立刻生效可先运行：export PATH=\"$BIN_DIR:\$PATH\"（只影响当前窗口）"
          ;;
      esac
      echo "  改错了把备份拷回去即可；不想改配置就一直敲完整路径 $BIN_LINK，功能一样。"
      ;;
  esac
  if [ "$BIN_DIR" != "/usr/local/bin" ]; then
    echo "需要管理员权限时请敲完整路径：sudo $BIN_LINK"
    echo "（sudo 的 PATH 通常不含普通用户的 ~/.local/bin，直接 sudo vpsdazi 可能找不到命令；"
    echo "  推荐用 root 重新运行一行安装装到 /usr/local，之后 sudo vpsdazi 就能直接用。）"
  fi
}

# 日常启动 / 更新命令说清：日常只敲 vpsdazi（PATH 里没有就敲完整路径），
# 更新才敲 update 或重跑一行安装。首次装完和更新完都打印同一句。
print_daily_command() {
  case ":$PATH:" in
    *":$BIN_DIR:"*)
      echo "日常启动：敲 vpsdazi 打开菜单。更新：敲 vpsdazi update（确认后才替换）。"
      ;;
    *)
      echo "日常启动：敲完整路径 $BIN_LINK 打开菜单（PATH 设置好后只敲 vpsdazi）。更新：敲 $BIN_LINK update。"
      ;;
  esac
}

verify_tree "$STAGING" || exit 1
echo "校验通过：$manifest_count 个文件 sha256 全部对上，脚本语法正常，版本为 $VPSDAZI_RELEASE_VERSION。"

# ---- 进入版本目录并原子切换 ----
# 同版本目录已存在：内容与校验清单一致 -> 已是当前版本，不重装、
# 不生成 .old 副本（current 不是它时只切链接过去，previous 记旧
# current）；内容不一致 -> 拒绝悄悄覆盖，报错且现有安装不动。
ALREADY_CURRENT=0
PREVIOUS_TARGET=""
if [ -e "$VERSION_DIR" ] || [ -L "$VERSION_DIR" ]; then
  if [ -L "$VERSION_DIR" ] || [ ! -d "$VERSION_DIR" ]; then
    die "$VERSION_DIR 存在但不是普通目录，停止安装，没有改动现有安装。"
  fi
  if ! tree_matches_manifest "$VERSION_DIR"; then
    die "同版本 $VPSDAZI_RELEASE_VERSION 已存在，但内容与校验清单不一致，拒绝悄悄覆盖，现有安装没有改动。可能是装到一半损坏或手动改过文件；请先自行备份/移走 $VERSION_DIR 再重跑安装，不要直接删 current 指向的目录。"
  fi
  rm -rf "$STAGING"
  STAGING=""
  if [ "$OLD_CURRENT_REL" = "versions/$VPSDAZI_RELEASE_VERSION" ]; then
    ALREADY_CURRENT=1
  else
    # 版本目录已就绪且校验一致，只切链接；旧 current 记为 previous。
    if [ -n "$OLD_CURRENT_REL" ]; then
      PREVIOUS_TARGET="$OLD_CURRENT_REL"
      atomic_link "$PREVIOUS_TARGET" "$LIB_DIR/previous" || die "更新 previous 链接失败，停止安装，旧版本仍可用。"
    fi
    atomic_link "versions/$VPSDAZI_RELEASE_VERSION" "$LIB_DIR/current" || die "切换 current 失败，旧版本仍可用。"
  fi
else
  mv "$STAGING" "$VERSION_DIR" || die "新版本进入版本目录失败，停止安装，现有安装未改动。"
  STAGING=""
  if [ -n "$OLD_CURRENT_REL" ] && [ "$OLD_CURRENT_REL" != "versions/$VPSDAZI_RELEASE_VERSION" ]; then
    PREVIOUS_TARGET="$OLD_CURRENT_REL"
    atomic_link "$PREVIOUS_TARGET" "$LIB_DIR/previous" || die "更新 previous 链接失败，停止安装，旧版本仍可用。"
  fi
  atomic_link "versions/$VPSDAZI_RELEASE_VERSION" "$LIB_DIR/current" || die "切换 current 失败，旧版本仍可用。"
fi
if ! atomic_link "../lib/vpsdazi/current/bin/vpsdazi" "$BIN_LINK"; then
  die "新版本已切换到 current，但命令链接 $BIN_LINK 更新失败。请手动执行：ln -sf ../lib/vpsdazi/current/bin/vpsdazi $BIN_LINK"
fi

# 成功后清理：被新 previous 取代的旧 .old 副本删除（只删本安装器
# 命名的 .old-* 目录；已是当前版本时 previous 不动，也不删它指向的）。
if [ "$ALREADY_CURRENT" -eq 0 ]; then
  case "$OLD_PREVIOUS_REL" in
    versions/"$VPSDAZI_RELEASE_VERSION".old-*)
      if [ "$OLD_PREVIOUS_REL" != "$PREVIOUS_TARGET" ] && [ "$OLD_PREVIOUS_REL" != "versions/$VPSDAZI_RELEASE_VERSION" ]; then
        rm -rf "$LIB_DIR/${OLD_PREVIOUS_REL:?}"
      fi
      ;;
  esac
fi

if [ "$ALREADY_CURRENT" -eq 1 ]; then
  echo "已是当前版本：vpsdazi $VPSDAZI_RELEASE_VERSION，校验一致，不重装、没有生成旧副本。日常敲 vpsdazi 打开；想查有没有更新敲 vpsdazi update。"
else
  echo "已安装到：$VERSION_DIR"
fi
echo "当前版本链接：$LIB_DIR/current → versions/$VPSDAZI_RELEASE_VERSION"
if [ -n "$PREVIOUS_TARGET" ]; then
  echo "上一版本保留在：$LIB_DIR/$PREVIOUS_TARGET（bash install.sh --rollback 可切回）"
fi
echo "命令入口：$BIN_LINK"

print_path_hints

if [ "$NO_RUN" -eq 1 ]; then
  echo "只安装模式完成。"
  print_daily_command
  exit 0
fi

# 装完有终端才打开菜单；没有终端就只报告，不硬闯。
print_daily_command
if [ -t 0 ]; then
  echo "正在打开菜单。进入菜单不会修改系统，输入 0 退出。"
  "$BIN_LINK"
elif (exec </dev/tty) 2>/dev/null; then
  echo "正在打开菜单。进入菜单不会修改系统，输入 0 退出。"
  "$BIN_LINK" </dev/tty
else
  echo "安装完成。当前没有可用终端，未打开菜单；按上面日常启动命令打开。"
fi
