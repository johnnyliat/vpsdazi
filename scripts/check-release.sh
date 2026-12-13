#!/usr/bin/env bash
# 发布前本地检查（只推 main、不建 Release 时本地用）：
# - PIN 是完整 commit；MANIFEST 清单覆盖面与代码树一致（只比文件
#   集合不比哈希：PIN 指向功能提交、清单哈希对该提交树生成，
#   本地工作树含 install.sh 自身改动时比哈希必然死锁）；
# - 有 git 时工作树须干净（未提交改动不发布）；浅克隆
#   （fetch-depth 不足）时 PIN 可能不在本地，明说不误判。
set -eu
REPO_DIR="${1:-.}"
cd "$REPO_DIR"
pin=$(sed -n 's/^VPSDAZI_PIN_COMMIT="\(.*\)"/\1/p' install.sh | head -1)
case "$pin" in
  ????????????????????????????????????????) ;;
  *) echo "PIN 不是完整 commit：$pin" >&2; exit 1 ;;
esac
expected=$(bash scripts/gen-manifest.sh . 2>/dev/null | awk '{print $1}' | sort)
actual=$(sed -n '/^__MANIFEST_BEGIN__$/,/^__MANIFEST_END__$/p' install.sh | sed '1d;$d' | awk '{print $1}' | sort)
if [ "$expected" != "$actual" ]; then
  echo "MANIFEST 清单覆盖面与代码树不一致（缺/多文件），先更新清单再发布：" >&2
  diff <(printf '%s\n' "$actual") <(printf '%s\n' "$expected") >&2 || true
  exit 1
fi
if command -v git >/dev/null 2>&1 && git rev-parse HEAD >/dev/null 2>&1; then
  if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    echo "工作树不干净（有未提交改动），先提交或清理再发布。" >&2; exit 1
  fi
  if ! git cat-file -e "$pin^{commit}" 2>/dev/null; then
    echo "提示：PIN 提交不在本地（可能是浅克隆 fetch-depth 不足），无法核对 PIN 与 HEAD；请 git fetch --unshallow 后再查。" >&2
  fi
fi
echo "发布检查通过：MANIFEST 覆盖面一致，PIN=$pin"
