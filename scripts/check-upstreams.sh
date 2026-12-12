#!/usr/bin/env bash
# 上游锁表巡检：覆盖全部锁定来源——二进制 URL 与脚本记录
# （仓库/commit/路径拼 raw 地址，GitLab 同理）逐行确认仍可下载，
# 并报告二进制工具上游最新 Release 与锁定版本是否一致。
# 只报告、不自动改锁表；更新锁表后必须重新验收再发布。
# 用法：bash scripts/check-upstreams.sh [repo目录]
set -u
REPO_DIR="${1:-.}"
LOCKS="$REPO_DIR/catalog/locks.tsv"
[ -f "$LOCKS" ] || { echo "找不到 $LOCKS" >&2; exit 1; }
fail=0
while IFS=$'\t' read -r id kind repo version path_or_url _sha _args _env _impact _arch; do
  case "$id" in ''|'#'*) continue ;; esac
  url=""
  case "$kind" in
    binary) url="$path_or_url" ;;
    script)
      case "$repo" in
        gitlab.com/*) url="https://gitlab.com/${repo#gitlab.com/}/-/raw/$version/$path_or_url" ;;
        */*) url="https://raw.githubusercontent.com/$repo/$version/$path_or_url" ;;
        *) echo "提示 $id 无锁定仓库记录（$repo），跳过下载巡检（官方 apt 源类）"; continue ;;
      esac ;;
    *) echo "提示 $id 未知 kind=$kind，跳过"; continue ;;
  esac
  case "$url" in http*) ;; *) echo "提示 $id 无可巡检 URL，跳过"; continue ;; esac
  # curl 失败时 -w 已输出 000，不要再 echo 000 拼成 000000
  code=$(curl -sIL -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 30 "$url" 2>/dev/null)
  [ -n "$code" ] || code=000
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
