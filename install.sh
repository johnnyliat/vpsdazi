#!/bin/bash
# VPS 搭子 vpsdazi 5.1.0 正式版一行安装入口：用户只敲一行命令，不用克隆仓库。
#   bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)
# 做什么：下载固定版本、逐文件校验、装到版本目录、原子切换、打开中文菜单。
# 好处：不用懂 git 和目录结构。首次安装敲这一行；日常打开只敲 vpsdazi；
#       更新重跑这一行安装命令，日常使用不用重跑；vpsdazi update --check 只查看发行入口。
# 代价：需要联网下载；默认安装必须以 root 运行，装到 /usr/local。
#       只装搭子本身，不改服务器配置；不提供自动回退，修复/更新重跑一行安装重新安装。
#       同版本重跑且校验一致直接报已是当前版本，不重装、不留 .old 副本；
#       同版本内容不一致时备份旧目录并重装修复，如实提示。
#
# 信任模型（说清楚，不夸大）：
#   - 下载地址写死为某个固定 commit 的 tarball。git commit 的内容不可变，
#     同一个 commit 号永远对应同一份代码，不会像浮动分支那样悄悄变化。
#   - 下载后按本文件内嵌的 MANIFEST 逐文件核对 sha256，任一文件对不上、
#     缺失或多出未登记文件，就停止安装且不动现有安装。这能发现下载损坏、
#     传输篡改和内容与发布版本不一致。
#   - 这不能防仓库账号本身被盗：如果攻击者能改仓库，也能改 install.sh 里
#     的 commit 号和 MANIFEST。真正的签名验证（如 minisign/GPG）是后续项，
#     2.0.0 尚未提供，不要把校验和当成签名。
#   - install.sh 自身不在 MANIFEST 内（避免自引用：填入清单会改变自身哈希）。
#     它的可信度来自用户获取它的那条通道（HTTPS 到 GitHub 官方域名）。
set -eu

# ---- 固定版本与校验清单（发布时由协调人填入，不要手改） ----
VPSDAZI_RELEASE_VERSION="5.1.0"
# 协调人推送后把占位符换成发布 commit 的完整 40 位 SHA。
VPSDAZI_PIN_COMMIT="743deeee7a0f5a287c059a6fe75f07447ca745a7"
# MANIFEST 每行格式：相对路径 空格 sha256。由 scripts/gen-manifest.sh 生成，
# 填入下面两个标记之间（保留标记行）。为空或仍是占位时安装器拒绝安装，
# 绝不跳过校验。
MANIFEST_TEXT=$(cat <<'__VPSDAZI_MANIFEST_EOF__'
__MANIFEST_BEGIN__
LICENSE 2fb99e49d877c23706f49c270297f9e3429089c61b93043ef4f4a9cd0cfc7cf7
README.md 992c1a6a5ddcdbb9b97cd58d9aadd1690ddd1fd2795c1998fa1a3f3133aeaab4
bin/vpsdazi 9f2e8cc9de61f1d18cefc564a9a06fb54ff1e2466075e3c2723075fc994b9922
catalog/locks.tsv cf40420c67d4e51fc2222f66eb2c96dd72d6f7e1553b65300deccac600bd223d
catalog/tools.tsv 978ebab7b9f99661367cfc605681f6a5ccdf9fc8610ecc457ce3a974b35306c0
core/commands.sh 3a1d7c13a0359a4c39c9638fb68ba4b8951a8f7b5d9020b46522187986a20dcb
core/detect.sh e9eeac2f41848bab8ec06cda9b5bc610a38016f192f3a4ce4549ba2c6911a6a9
core/diagnostics.sh 9640590102e4558bf5f2009a5aaad0d6ed51565ee6fff53ed6b73f71e726d1da
core/exec.sh 2ecdd8d2c8b335fe03a9df995c25372a35c51e15b28fb096bfb1e8378000489c
core/rules.sh 8f5b240b35018581f7051cb556f5f23cb00245eb9b766dbe34c9fcce9a3d46e3
core/state.sh bee68271b3cc0139a4d20fa9c044b9205a3f2cda8f4308bef9e4edf5f9064769
core/toolbox.sh 7a449c0bcece42782d9fb522557b97b0197911fc192d2a034719eab089ff71b1
core/ui.sh d01838dd0387eeb81f5f8003c1dc25df25b399907321e966175e870dd2c096a9
docs/TEST_MATRIX.md d361254082ab997ded62dae172e6635e23e1d5c28d39b233c47c5e6c03331149
docs/beginner-guide.md d9d990ee15f941f94d5a8b2a992283145e98ad90a5cccfeb9f999b84d643ff60
docs/history/audit-v201.md e245237a8ebeb8de9bf7b578789a37fcc101436834c4e85ef420cd8bafb21a86
docs/history/handoff.md 5907fd3c971ed54b218b67bd0f46b25c38854d682d8a098b416279e0e69d4ef3
docs/history/roadmap.md 487b9570c122c683504dc189c2ad4e8a399b33c07ed9e8d7f8deb8b3ccd9d99f
docs/history/security-model.md 94ce544c338a0e1cd36264e25de0f38c86b1d5824884c6b10a7d0c458427090f
docs/history/tool-selection.md ba389e07fa4e9d371567fbfee31946a22fa8fe45e74e89283d2bf7711de62c97
docs/history/tool-source-audit.md 588612548bf27079a19a6920c7c3895da66ef716edb89ea330fe4ffaf17687fb
docs/recovery-guide.md 50a3a6df936516fd3fd55f74766e957178081780aaf59f8dc6bc31d7f2d12656
scripts/check-release.sh a3ef8d9061dd6c2376b15a272a6920dbf28faf38386fa4b5d222abf7f3535367
scripts/check-upstreams.sh 7da3ec95a06c89852dadf5cbbeb80afde4b837ff0a7bc60584f67e5d411d90be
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
LOCAL_INSTALL=0
ROLLBACK=0
for arg in "$@"; do
  case "$arg" in
    --no-run) NO_RUN=1 ;;
    --local) LOCAL_INSTALL=1 ;;
    --rollback) ROLLBACK=1 ;;
    --help|-h)
      echo "用法：bash install.sh --local [--no-run]"
      echo "  默认下载固定版本 $VPSDAZI_RELEASE_VERSION、校验、安装后直接打开菜单。"
      echo "  --no-run    只安装不打开菜单。"
      echo "  --local     使用已核验的本地发行包，不联网。"
      echo "  --rollback  不提供自动回退：请重跑一行安装命令重新安装修复。"
      echo "安装位置：/usr/local。默认安装必须以 root 运行，请先执行 sudo -i。"
      echo "首次安装：解包并核验来源后 bash install.sh --local。日常启动：vpsdazi。"
      echo "更新方式：重跑一行安装命令，就是你主动更新到固定版本；vpsdazi update --check 只查看发行入口，不会更新。"
      exit 0 ;;
    *) echo "不认识的参数：$arg（只支持 --local、--no-run、--rollback、--help）" >&2; exit 2 ;;
  esac
done

# 默认安装必须以 root 运行：一条龙和多数脚本都要改系统配置，普通用户
# 装完也用不了。不是 root 就在下载、写入任何文件之前直接提示退出，
# 不装到家目录。VPSDAZI_INSTALL_PREFIX 是测试/开发用的自定义目录入口，
# 显式指定时由指定者负责，不走默认系统安装门禁；测试模式同理。
if [ "$TEST_MODE" -ne 1 ] && [ -z "${VPSDAZI_INSTALL_PREFIX:-}" ] && [ "$EUID" -ne 0 ]; then
  echo "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i" >&2
  # bash <(curl ...) 时把管道里剩余脚本读完，避免 curl 因写入失败
  # 再刷一行 Failure writing output，把真正的错误提示淹没。
  case "${BASH_SOURCE[0]:-}" in
    /dev/fd/*) cat "${BASH_SOURCE[0]}" >/dev/null 2>&1 || true ;;
  esac
  exit 1
fi
# 安装位置：默认 /usr/local；VPSDAZI_INSTALL_PREFIX 只改装到哪里，
# 不改下载来源。
if [ -n "${VPSDAZI_INSTALL_PREFIX:-}" ]; then
  PREFIX="$VPSDAZI_INSTALL_PREFIX"
else
  PREFIX="/usr/local"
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
version_label_of() { local b; b=$(basename "$1"); case "$b" in [0-9]*.[0-9]*.[0-9]*) printf 'vpsdazi %s\n' "$b" ;; *) printf '%s\n' "$b" ;; esac; }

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
  if [ "$TEST_MODE" -eq 1 ]; then do_rollback; exit 0; fi
  die "旧版本尚无独立完整性清单，不自动切换；请使用可信的旧发行包重新安装。"
fi

# ---- 校验清单与固定 commit 先行检查（在动任何安装文件之前） ----
command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum，无法校验下载内容，停止安装。Debian/Ubuntu 可先 apt-get install -y coreutils"

# 解析 MANIFEST：占位/为空/格式不对都明确报错，绝不跳过校验继续装。
manifest_count=0
while IFS=' ' read -r rel hash extra; do
  case "$rel" in
    ''|__MANIFEST_BEGIN__|__MANIFEST_END__) continue ;;
    __MANIFEST__)
      die "校验清单（MANIFEST）仍是占位符，尚未填入，停止安装，没有改动现有安装。发布前须用 scripts/gen-manifest.sh 生成并填入。" ;;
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
  die "校验清单（MANIFEST）为空，尚未填入，停止安装，没有改动现有安装。发布前须用 scripts/gen-manifest.sh 生成并填入。"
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
if [ "$LOCAL_INSTALL" -eq 1 ]; then
  USE_SOURCE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || die "无法确定本地发行包目录"
  USE_TARBALL_URL=""
fi
if [ -z "$USE_SOURCE_DIR" ] && [ -z "$USE_TARBALL_URL" ] && [ "$pin_is_valid" -eq 0 ]; then
die "固定提交号尚未填入（VPSDAZI_PIN_COMMIT 仍是占位或格式不对），停止安装，没有改动现有安装。发布前须填入发布 commit 的完整 40 位 SHA。"
fi

# ---- 现有安装状态（只读探测，失败不继续） ----
# Serialise installations; no concurrent current/previous changes.
# root 安装时先查已存在的目录链（软链接/非 root 属主/组或他人可写一律拒绝，
# 不替用户改既有目录权限），再以 umask 022 创建缺失目录：否则 root 的
# umask 为 002/007 时自建目录带组写权限，会被下面的安全检查自己拒绝。
check_root_install_dirs() {
  for d in "$PREFIX" "$PREFIX/lib" "$LIB_DIR" "$LIB_DIR/versions" "$BIN_DIR"; do
    if [ "$1" = "existing" ] && [ ! -e "$d" ] && [ ! -L "$d" ]; then continue; fi
    # 同名程序所有权：已有非搭子的 vpsdazi 命令不覆盖
  if [ -e "$BIN_DIR/vpsdazi" ] && [ ! -L "$BIN_DIR/vpsdazi" ] && ! grep -q 'VPS 搭子' "$BIN_DIR/vpsdazi" 2>/dev/null; then
    echo "拒绝：$BIN_DIR/vpsdazi 已存在且不是搭子程序（所有权不明），不覆盖。" >&2; exit 1
  fi
  # Debian 默认 /usr/local 为 root:staff 2775（组写）是标准布局，放行；
    # other 可写、非 staff 组写、软链接、非 root 属主仍拒绝
    if [ -L "$d" ] || [ ! -d "$d" ] || [ "$(stat -c %u "$d")" != 0 ] || [ -n "$(find "$d" -maxdepth 0 -perm /002 -print)" ] || { [ -n "$(find "$d" -maxdepth 0 -perm /020 -print)" ] && [ "$(stat -c %g "$d")" != 50 ]; }; then die "不安全的安装目录：$d"; fi
  done
}
# 安装锁全程持有：先建最小 LIB_DIR 抢锁，再做目录检查/下载/切换，
# 防两个安装器并发改 current/previous；打开菜单前释放（菜单不是安装）。
command -v flock >/dev/null || die "缺少 flock，停止安装"
(umask 022; mkdir -p "$LIB_DIR") || die "无法创建安装目录"
[ ! -L "$LIB_DIR/.install.lock" ] || die "安装锁路径异常"
exec 9>"$LIB_DIR/.install.lock"
flock -n 9 || die "另一安装正在进行，请等它完成再重跑"
if [ "$TEST_MODE" -eq 0 ] && [ "$(id -u)" -eq 0 ]; then
  check_root_install_dirs existing
  (umask 022; mkdir -p "$LIB_DIR/versions" "$BIN_DIR") || die "无法创建安装目录"
  check_root_install_dirs all
else
  mkdir -p "$LIB_DIR/versions" "$BIN_DIR" || die "无法创建安装目录"
fi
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
  [ -n "$OLD_PREVIOUS_REL" ] && echo "检测到已有版本 $OLD_PREVIOUS_REL，将升级到 $VPSDAZI_RELEASE_VERSION。"
fi

if [ "$OLD_LABEL" = "未安装" ]; then
echo "VPS 搭子 · 首次安装（日常敲 vpsdazi 打开菜单，不用再敲这一行）"
else
echo "VPS 搭子 · 更新安装（只更新搭子本身，不改服务器配置）"
fi
echo "版本：$OLD_LABEL → vpsdazi $VPSDAZI_RELEASE_VERSION"

# ---- 获取源码：固定 commit tarball，或测试模式的本地来源 ----
TMP=$(mktemp -d); chmod 755 "$TMP"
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
echo "下载固定版本：$DOWNLOAD_URL"
curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 \
"$DOWNLOAD_URL" -o "$TMP/vpsdazi.tar.gz" || die "下载失败，停止安装，没有改动现有安装。"
fi
mkdir -p "$TMP/extract"
tar --no-same-owner -xzf "$TMP/vpsdazi.tar.gz" -C "$TMP/extract" || die "下载包解压失败，停止安装，没有改动现有安装。"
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
# 验过才进入版本目录并切换。来源目录里的 tests/ 等未登记
# 内容不会被复制进来。
mkdir -p "$LIB_DIR/versions" "$BIN_DIR"
STAGING=$(mktemp -d "$LIB_DIR/versions/.tmp-$VPSDAZI_RELEASE_VERSION.XXXXXX") || die "无法创建暂存目录"
chmod 755 "$STAGING"  # mktemp 默认 700，非 root 后续友好提示不 Permission denied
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
# 归一化权限：来源压缩包目录可能是 750，非 root 运行会 Permission
# denied 而不是友好的 root 提示。目录 755、文件全局可读（不加写）。
find "$STAGING" -type d -exec chmod 755 {} +
find "$STAGING" -type f -exec chmod a+r {} +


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
      echo "提示：$BIN_DIR 不在 PATH 里，现在敲完整路径 $BIN_LINK；可自行将该目录加入 PATH（搭子不修改 shell 配置）。"
      ;;
  esac
  if [ "$BIN_DIR" != "/usr/local/bin" ]; then
    echo "需要管理员权限时：由管理员核验本地发行包并安装到 /usr/local（不要 sudo 家目录脚本）。"
  fi
}

# 日常启动 / 更新命令说清：日常只敲 vpsdazi（PATH 里没有就敲完整路径），
# 更新才敲 update 或重跑一行安装。首次装完和更新完都打印同一句。
print_daily_command() {
  case ":$PATH:" in
    *":$BIN_DIR:"*)
      echo "日常启动：敲 vpsdazi 打开菜单。查看发行入口：vpsdazi update --check。"
      ;;
    *)
      echo "日常启动：敲完整路径 $BIN_LINK 打开菜单（PATH 设置好后只敲 vpsdazi）。查看发行入口：$BIN_LINK update --check。"
      ;;
  esac
}

if [ "$(id -u)" -eq 0 ]; then chown -hR root:root "$STAGING" || die "无法设置程序属主"; fi
chmod -R go-w "$STAGING" || die "无法设置程序权限"
verify_tree "$STAGING" || exit 1
echo "校验通过：$manifest_count 个文件 sha256 全部对上，版本 $VPSDAZI_RELEASE_VERSION。"

# ---- 进入版本目录并原子切换 ----
# 同版本目录已存在：内容与校验清单一致 -> 已是当前版本，不重装、
# 不生成 .old 副本（current 不是它时只切链接过去，previous 记旧
# current）；内容不一致 -> 备份旧目录后重装修复（REPAIRED），不冒充已是当前版本。
ALREADY_CURRENT=0
REPAIRED=0
PREVIOUS_TARGET=""
if [ -e "$VERSION_DIR" ] || [ -L "$VERSION_DIR" ]; then
  if [ -L "$VERSION_DIR" ] || [ ! -d "$VERSION_DIR" ]; then
    die "$VERSION_DIR 存在但不是普通目录，停止安装，没有改动现有安装。"
  fi
  if ! tree_matches_manifest "$VERSION_DIR"; then
    # 同版本内容已更新：旧目录移走备份，新 staging 顶上，可重复安装更新
    _bak="$VERSION_DIR.bak-$(date +%Y%m%d%H%M%S)"
    mv "$VERSION_DIR" "$_bak" || die "移走旧版本目录失败，现有安装没有改动。"
    mv "$STAGING" "$VERSION_DIR" || { mv "$_bak" "$VERSION_DIR"; die "新版本落位失败，已恢复旧目录。"; }
    STAGING=""
    echo "同版本已更新覆盖，旧目录备份在 $_bak。"
    if [ -n "$OLD_CURRENT_REL" ] && [ "$OLD_CURRENT_REL" != "versions/$VPSDAZI_RELEASE_VERSION" ]; then
      atomic_link "$OLD_CURRENT_REL" "$LIB_DIR/previous" || true
    fi
    atomic_link "versions/$VPSDAZI_RELEASE_VERSION" "$LIB_DIR/current" || die "切换 current 失败。"
    REPAIRED=1
  fi
  [ -n "$STAGING" ] && rm -rf "$STAGING"
  STAGING=""
  if [ "$REPAIRED" -eq 1 ]; then
    : # 已在修复分支切过 previous/current，不再二次切换覆盖 previous
  elif [ "$OLD_CURRENT_REL" = "versions/$VPSDAZI_RELEASE_VERSION" ]; then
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

# 成功后清理历史 .bak-* 备份目录：只保留本次修复刚备份的那一份，
# 更旧的删除（已是当前版本时不动，避免删掉唯一恢复点）。
if [ "$ALREADY_CURRENT" -eq 0 ]; then
  for _old_bak in "$LIB_DIR"/versions/*.bak-*; do
    [ -d "$_old_bak" ] || continue
    [ "${_bak:-}" = "$_old_bak" ] && continue
    rm -rf "$_old_bak"
  done
fi

if [ "$REPAIRED" -eq 1 ]; then
  echo "同版本内容不一致，已备份旧目录并重装修复：vpsdazi $VPSDAZI_RELEASE_VERSION。日常敲 vpsdazi 打开；查看发行入口：vpsdazi update --check。"
elif [ "$ALREADY_CURRENT" -eq 1 ]; then
  echo "已是当前版本：vpsdazi $VPSDAZI_RELEASE_VERSION，校验一致，未重装、没有生成旧副本。日常敲 vpsdazi 打开；查看发行入口：vpsdazi update --check。"
else
  echo "安装完成：vpsdazi $VPSDAZI_RELEASE_VERSION（命令 $BIN_LINK）"
fi

print_path_hints

if [ "$NO_RUN" -eq 1 ]; then
  echo "只安装模式完成。"
  print_daily_command
  exit 0
fi

# 装完有终端才打开菜单；没有终端就只报告，不硬闯。
print_daily_command
exec 9>&-  # 安装结束释放安装锁，菜单运行期间不占锁
if [ -t 0 ]; then
  "$BIN_LINK"
elif (exec </dev/tty) 2>/dev/null; then
  "$BIN_LINK" </dev/tty
else
  echo "安装完成。当前没有可用终端，未打开菜单；按上面日常启动命令打开。"
fi
