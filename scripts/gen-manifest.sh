#!/usr/bin/env bash
# 生成 install.sh 内嵌的校验清单（MANIFEST）。
#
# 用法：bash scripts/gen-manifest.sh <repo目录> > manifest.txt
# 输出（stdout）：每行「相对路径 空格 sha256」，确定性排序（LC_ALL=C），
#                 同一份代码每次生成结果完全一致。
# 说明（stderr）：怎么把输出填进 install.sh、发布前还要填什么。
#                 说明走 stderr，所以 stdout 可以直接重定向成清单文件。
#
# 覆盖范围：bin/ core/ catalog/ docs/ scripts/ README.md LICENSE。
# 不含 install.sh 自身：填入清单会改变 install.sh 的哈希，含它就自引用、
# 永远对不上；install.sh 的可信度来自获取它的 HTTPS 通道（见其信任模型注释）。
# 不含 tests/、.github/：那是开发与 CI 文件，不进安装目录，也就不校验。
#
# 注意：清单必须与 install.sh 里 VPSDAZI_PIN_COMMIT 指向的那棵代码树
# 完全对应。任何被覆盖文件改动后都要重新生成并重新填入，否则安装器
# 会（正确地）拒绝安装。
set -eu

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  echo "用法：bash scripts/gen-manifest.sh <repo目录> > manifest.txt"
  echo "生成 install.sh 的 MANIFEST 段（相对路径 + sha256），说明打印到 stderr。"
  exit 0
fi

REPO_DIR="${1:-.}"
if [ ! -d "$REPO_DIR" ]; then
  echo "repo 目录不存在：$REPO_DIR" >&2
  exit 1
fi
if [ ! -f "$REPO_DIR/bin/vpsdazi" ]; then
  echo "$REPO_DIR 里没有 bin/vpsdazi，看起来不是 vpsdazi 仓库目录，停止生成。" >&2
  exit 1
fi
command -v sha256sum >/dev/null 2>&1 || { echo "缺少 sha256sum，无法生成清单。" >&2; exit 1; }

cd "$REPO_DIR"

# 软链接无法用「路径+哈希」可靠表达（指向哪里不在哈希里），发现就停，
# 先把软链接改成普通文件再生成。
for d in bin core catalog docs scripts; do
  if [ -d "$d" ]; then
    link=$(find "$d" -type l -print -quit)
    if [ -n "$link" ]; then
      echo "覆盖范围内有软链接：$link。清单不收软链接，请改成普通文件后重试。" >&2
      exit 1
    fi
  else
    echo "提示：$d/ 不存在，清单里不会有它的文件（若发布版应有此目录，先补齐再生成）。" >&2
  fi
done

# 收集文件：目录递归 + 两个根文件；相对路径、确定性排序。
list_file=$(mktemp)
trap 'rm -f "$list_file"' EXIT
{
  for d in bin core catalog docs scripts; do
    if [ -d "$d" ]; then
      find "$d" -type f -print
    fi
  done
  for f in README.md LICENSE; do
    if [ -f "$f" ]; then
      printf '%s\n' "$f"
    else
      echo "提示：$f 不存在，清单里不会有它。" >&2
    fi
  done
} | LC_ALL=C sort > "$list_file"

count=0
while IFS= read -r rel; do
  # 路径只允许字母数字和 . _ / -：带空格等字符的路径清单格式表达不了，
  # install.sh 解析也会拒绝，生成时就明确报错，不产出装不上的清单。
  case "$rel" in
    *[!A-Za-z0-9._/-]*|/*|*..*)
      echo "路径含清单不支持的字符：$rel，请改名后重试。" >&2
      exit 1 ;;
  esac
  hash=$(sha256sum -- "$rel" | cut -d' ' -f1)
  printf '%s %s\n' "$rel" "$hash"
  count=$((count + 1))
done < "$list_file"

if [ "$count" -eq 0 ]; then
  echo "没有收集到任何文件，停止生成。" >&2
  exit 1
fi

cat >&2 <<'EOF'

---- 怎么填进 install.sh（发布前协调人操作）----
1. 生成清单：
     bash scripts/gen-manifest.sh <repo目录> > /tmp/manifest.txt
2. 把清单填入 install.sh 的 __MANIFEST_BEGIN__ 与 __MANIFEST_END__
   两个标记之间（保留标记行，替换标记之间的旧内容）：
     awk 'BEGIN{while((getline line < "/tmp/manifest.txt")>0) m=m line "\n"}
          $0=="__MANIFEST_BEGIN__"{print; printf "%s", m; skip=1; next}
          $0=="__MANIFEST_END__"{skip=0}
          !skip' install.sh > /tmp/install.sh.new
     mv /tmp/install.sh.new install.sh
3. 把 install.sh 里的 VPSDAZI_PIN_COMMIT="__PIN_COMMIT__" 换成发布
   commit 的完整 40 位 SHA。清单必须对应这个 commit 的代码树：
   先定版提交拿到 commit，再对该 commit 的树生成清单填入；
   填清单只改 install.sh（不在清单内），不会让清单失效。
4. 自检：bash -n install.sh；再用 tests/test-install.sh 跑一遍
   （它在临时副本上模拟填入与安装，不改仓库文件）。
EOF
echo "已生成 $count 个文件的校验清单（install.sh、tests/、.github/ 不在内）。" >&2
