#!/usr/bin/env bash
# 发布前检查：install.sh 内嵌 MANIFEST 必须与当前代码树逐文件一致，
# 且 VPSDAZI_PIN_COMMIT 已填真实 commit。内容提交后、推 install.sh 前运行；
# 不一致就重新跑 scripts/gen-manifest.sh 更新清单与 PIN 再提交。
set -eu
REPO_DIR="${1:-.}"
cd "$REPO_DIR"
pin=$(sed -n 's/^VPSDAZI_PIN_COMMIT="\(.*\)"/\1/p' install.sh | head -1)
case "$pin" in
  ????????????????????????????????????????) ;;
  *) echo "PIN 不是完整 commit：$pin" >&2; exit 1 ;;
esac
expected=$(bash scripts/gen-manifest.sh . 2>/dev/null)
actual=$(sed -n '/^__MANIFEST_BEGIN__$/,/^__MANIFEST_END__$/p' install.sh | sed '1d;$d')
if [ "$expected" != "$actual" ]; then
  echo "MANIFEST 与代码树不一致，先更新 install.sh 清单与 PIN 再发布：" >&2
  diff <(printf '%s\n' "$actual") <(printf '%s\n' "$expected") >&2 || true
  exit 1
fi
if command -v git >/dev/null 2>&1 && git rev-parse HEAD >/dev/null 2>&1; then
  head=$(git rev-parse HEAD)
  if [ "$pin" != "$head" ]; then echo "PIN($pin) != HEAD($head)，先更新 PIN 再发布" >&2; exit 1; fi
fi
echo "发布检查通过：MANIFEST 与代码树一致，PIN=$pin"
