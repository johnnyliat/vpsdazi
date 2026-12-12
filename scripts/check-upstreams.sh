#!/usr/bin/env bash
# 上游锁表巡检：逐行确认锁定入口仍可下载（HEAD），并报告二进制工具的
# 上游最新 Release 与锁定版本是否一致。只报告、不自动改锁表；
# 更新锁表后必须重新验收再发布。用法：bash scripts/check-upstreams.sh [repo目录]
set -u
REPO_DIR="${1:-.}"
LOCKS="$REPO_DIR/catalog/locks.tsv"
[ -f "$LOCKS" ] || { echo "找不到 $LOCKS" >&2; exit 1; }
fail=0
while IFS=$'\t' read -r id _kind _repo version url _sha _args _env _impact _arch; do
  case "$id" in ''|'#'*) continue ;; esac
  [ -n "$url" ] || continue
  case "$url" in http*) ;; *) continue ;; esac
  code=$(curl -sIL -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 30 "$url" 2>/dev/null || echo 000)
  if [ "$code" = 200 ]; then
    echo "OK   $id $version 可下载"
  else
    echo "FAIL $id $version HTTP $code $url"; fail=1
  fi
done < "$LOCKS"
# 二进制工具最新版对照（GitHub 官方仓库，失败只提示不判死）
for spec in "ecs oneclickvirt/ecs" "caddy caddyserver/caddy" "nezha nezhahq/agent" "ddns jeessy2/ddns-go" "restic restic/restic" "rclone rclone/rclone" "nexttrace nxtrace/NTrace-core"; do
  # shellcheck disable=SC2086 # spec 是固定的两段常量，按空格拆分
  set -- $spec
  latest=$(curl -sI --connect-timeout 10 --max-time 30 "https://github.com/$2/releases/latest" 2>/dev/null | sed -n 's#^[Ll]ocation: .*/tag/##p' | tr -d '\r' | head -1)
  locked=$(awk -F'\t' -v id="$1" '$1==id{print $4; exit}' "$LOCKS")
  if [ -z "$latest" ]; then echo "提示 $1 最新版查询失败（锁定 $locked）";
  elif [ "$latest" = "$locked" ]; then echo "最新 $1 $locked 已是上游最新";
  else echo "更新 $1 锁定 $locked，上游最新 $latest，更新锁表后重新验收"; fi
done
exit "$fail"
