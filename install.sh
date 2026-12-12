#!/usr/bin/env bash
# VPS 搭子一行安装入口：用户只敲一行命令，不用克隆仓库。
#   bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)
# 做什么：下载 vpsdazi、检查文件齐全和脚本语法、装到本机、打开中文菜单。
# 好处：小白不用懂 git 和目录结构；以后敲 vpsdazi 就能打开，更新重跑这一行。
# 代价：需要联网下载；会写入安装目录（root 装到 /usr/local，普通用户装到 ~/.local）。
# 当前 main 是预览通道；稳定版发布后这一行会改成下载固定 Release 并校验校验和。
set -eu

REPO="johnnyliat/vpsdazi"
TARBALL_URL="${VPSDAZI_TARBALL_URL:-https://codeload.github.com/$REPO/tar.gz/refs/heads/main}"
NO_RUN=0
for arg in "$@"; do
  case "$arg" in
    --no-run) NO_RUN=1 ;;
    --help|-h)
      echo "用法：bash install.sh [--no-run]"
      echo "  默认下载、校验、安装后直接打开菜单；--no-run 只安装不打开。"
      exit 0 ;;
    *) echo "不认识的参数：$arg（只支持 --no-run）" >&2; exit 2 ;;
  esac
done

# 安装位置：root 装系统目录，普通用户装自己目录，不强行要 root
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

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "VPS 搭子 · 正在安装（只装搭子本身，不改你的服务器配置）"

# 1 下载：测试可用 VPSDAZI_SOURCE_DIR 指向本地目录，跳过联网
SRC=""
if [ -n "${VPSDAZI_SOURCE_DIR:-}" ]; then
  SRC="$VPSDAZI_SOURCE_DIR"
  echo "使用本地来源：$SRC"
else
  command -v curl >/dev/null 2>&1 || { echo "缺少 curl，无法下载。Debian/Ubuntu 可先 apt-get install -y curl" >&2; exit 1; }
  command -v tar >/dev/null 2>&1 || { echo "缺少 tar，无法解压。" >&2; exit 1; }
  echo "正在下载：$TARBALL_URL"
  curl -fsSL "$TARBALL_URL" -o "$TMP/vpsdazi.tar.gz"
  tar -xzf "$TMP/vpsdazi.tar.gz" -C "$TMP"
  SRC=$(find "$TMP" -maxdepth 1 -type d -name 'vpsdazi-*' | head -n 1)
  [ -n "$SRC" ] || { echo "下载包结构不对，停止安装，没有改动系统配置。" >&2; exit 1; }
fi

# 2 校验完整性：关键文件齐全 + 全部脚本语法正确，缺一就不装
for f in bin/vpsdazi core/detect.sh core/rules.sh core/state.sh core/diagnostics.sh core/ui.sh catalog/tools.tsv README.md; do
  [ -f "$SRC/$f" ] || { echo "文件不齐全，缺少 $f，停止安装。" >&2; exit 1; }
done
for f in "$SRC/bin/vpsdazi" "$SRC"/core/*.sh; do
  bash -n "$f" || { echo "脚本语法检查没过：$f，停止安装。" >&2; exit 1; }
done
echo "校验通过：关键文件齐全，脚本语法正常。"

# 3 安装：复制到 LIB_DIR，命令链接到 BIN_DIR；重跑就是更新，覆盖旧版
mkdir -p "$LIB_DIR" "$BIN_DIR"
# 只复制程序需要的部分，不复制测试 fixture
rm -rf "$LIB_DIR/bin" "$LIB_DIR/core" "$LIB_DIR/catalog" "$LIB_DIR/docs"
cp -r "$SRC/bin" "$SRC/core" "$SRC/catalog" "$LIB_DIR/"
[ -d "$SRC/docs" ] && cp -r "$SRC/docs" "$LIB_DIR/"
cp "$SRC/README.md" "$LIB_DIR/" 2>/dev/null || true
chmod +x "$LIB_DIR/bin/vpsdazi"
ln -sf "$LIB_DIR/bin/vpsdazi" "$BIN_LINK"
echo "已安装到：$LIB_DIR"
echo "命令入口：$BIN_LINK"

case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *) echo "提示：$BIN_DIR 不在 PATH 里，以后请敲完整路径 $BIN_LINK，或把该目录加入 PATH。" ;;
esac

if [ "$NO_RUN" -eq 1 ]; then
  echo "只安装模式完成。以后敲 vpsdazi 打开菜单（V0.1 只读预览，不改系统）。"
  exit 0
fi

echo "正在打开菜单。进入菜单不会修改系统，输入 0 退出。"
# bash <(curl ...) 时 stdin 本来就是终端；若 stdin 被管道占了，改读终端保证菜单能交互
if [ -t 0 ]; then
  exec "$BIN_LINK"
elif (exec </dev/tty) 2>/dev/null; then
  exec "$BIN_LINK" </dev/tty
else
  exec "$BIN_LINK"
fi
