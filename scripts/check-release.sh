#!/usr/bin/env bash
# 发布前本地检查（只推 main、不建 Release 时本地用）：
# - PIN 是完整 commit；
# - MANIFEST 与 PIN 指向的那棵代码树逐文件比对：文件集合和
#   sha256 哈希都比（只比文件集合会漏掉「文件都在、内容已改、
#   清单哈希过期」，安装器到用户机器上才拒绝）；
# - 有 git 时工作树须干净（未提交改动不发布）；
# - PIN 不在本地（浅克隆 fetch-depth 不足、无 git 导出包）时
#   哈希无从核对，明说未验证并失败，不拿文件集合冒充通过。
set -eu
set -o pipefail
REPO_DIR="${1:-.}"
cd "$REPO_DIR"
pin=$(sed -n 's/^VPSDAZI_PIN_COMMIT="\(.*\)"/\1/p' install.sh | head -1)
case "$pin" in
  ????????????????????????????????????????) ;;
  *) echo "PIN 不是完整 commit：$pin" >&2; exit 1 ;;
esac
case "$pin" in
  *[!0-9a-f]*) echo "PIN 不是完整 commit（非小写十六进制）：$pin" >&2; exit 1 ;;
esac
# MANIFEST 实际内容（install.sh 内嵌段），逐行校验格式后排序
actual=$(sed -n '/^__MANIFEST_BEGIN__$/,/^__MANIFEST_END__$/p' install.sh | sed '1d;$d')
if [ -z "$actual" ]; then
  echo "MANIFEST 为空，尚未填入，先生成清单再发布。" >&2; exit 1
fi
if ! printf '%s\n' "$actual" | awk '
  NF != 2 { bad = 1 }
  $1 ~ /[^A-Za-z0-9._\/-]/ || $1 ~ /^\// || $1 ~ /\.\./ { bad = 1 }
  length($2) != 64 || $2 ~ /[^0-9a-f]/ { bad = 1 }
  seen[$1]++ { bad = 1 }
  END { exit bad }'; then
  echo "MANIFEST 格式不对（路径/哈希/重复行），先重新生成清单再发布。" >&2; exit 1
fi
actual_sorted=$(printf '%s\n' "$actual" | LC_ALL=C sort)
# PIN 树必须在本地，否则哈希没法比：失败并给补救命令，不放行
if ! command -v git >/dev/null 2>&1 || ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "无法核对 MANIFEST 哈希与 PIN 树：当前目录不是 git 仓库（导出包无 PIN 树）。" >&2
  echo "请在完整克隆里跑发布检查；本次未验证哈希，不算通过。" >&2
  exit 1
fi
if ! git cat-file -e "$pin^{commit}" 2>/dev/null; then
  echo "无法核对 MANIFEST 哈希与 PIN 树：PIN 提交 $pin 不在本地（可能是浅克隆 fetch-depth 不足）。" >&2
  echo "请 git fetch --unshallow（或 git fetch origin $pin）后重跑；本次未验证哈希，不算通过。" >&2
  exit 1
fi
# 期望清单：PIN 树里清单覆盖面（与 gen-manifest.sh 一致：
# bin/ core/ catalog/ docs/ scripts/ + README.md LICENSE，
# 不含 install.sh 自身、tests/、.github/）逐文件算 sha256。
# 软链接在 PIN 树里直接拒绝（清单表达不了指向）。
expected=$(
  git ls-tree -r "$pin" -- bin core catalog docs scripts README.md LICENSE |
  while read -r mode type _oid path; do
    case "$mode" in
      100644|100755) ;;
      *) echo "PIN 树覆盖范围内有非常规文件（mode=$mode）：$path，清单不收，先处理再发布。" >&2; exit 1 ;;
    esac
    [ "$type" = "blob" ] || { echo "PIN 树覆盖范围内有非常规对象（type=$type）：$path" >&2; exit 1; }
    hash=$(git show "$pin:$path" | sha256sum | cut -d' ' -f1)
    printf '%s %s\n' "$path" "$hash"
  done | LC_ALL=C sort
)
if [ -z "$expected" ]; then
  echo "PIN 树覆盖范围内没有文件，PIN 指错了提交？先核对再发布。" >&2; exit 1
fi
if [ "$expected" != "$actual_sorted" ]; then
  echo "MANIFEST 与 PIN 树不一致（缺/多文件或哈希过期），对 PIN 树重新生成清单填入 install.sh 再发布：" >&2
  diff <(printf '%s\n' "$actual_sorted") <(printf '%s\n' "$expected") >&2 || true
  exit 1
fi
if git rev-parse HEAD >/dev/null 2>&1; then
  if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    echo "工作树不干净（有未提交改动），先提交或清理再发布。" >&2; exit 1
  fi
fi
echo "发布检查通过：MANIFEST 文件集合与哈希均与 PIN 树一致，PIN=$pin"
