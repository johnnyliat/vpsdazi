#!/usr/bin/env bash
# 上游工具健康巡检：覆盖 catalog 全部工具的官方链接，只查不改。
# 来源两处（与运行时同一数据源，不另维护名单）：
#   1. catalog/locks.tsv 的官方入口 URL（path_or_url 列）；含
#      {tag}/{version} 模板的二进制资产先按上游 releases/latest
#      解析成当前最新版地址再查，解析不到如实报失败；
#   2. catalog/tools.tsv 的 upstream 列（https 链接或 owner/repo
#      简写）；内置/发行版软件包/仅供参考没有上游链接，跳过并计数。
# Docker 走官方 apt 源（locks 里是 install.sh 标记），入口链接由
# tools.tsv 的 docs.docker.com 覆盖，这里跳过并说明。
# 只报告、不自动改 catalog、不自动升级任何工具；有链接失效退出 1，
# CI 定期巡检时由工作流把失败降为警告提醒人工复核（见
# .github/workflows/upstream-check.yml）。
# 用法：bash scripts/check-upstreams.sh [repo目录] [--list]
#   --list 只列出将检查的 id/来源/URL，不联网（测试与人工核对用）。
set -u
REPO_DIR="."
LIST_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --list) LIST_ONLY=1 ;;
    --help|-h)
      echo "用法：bash scripts/check-upstreams.sh [repo目录] [--list]"
      echo "检查 catalog/locks.tsv 官方入口与 catalog/tools.tsv 上游链接是否可达，只报告不改文件。"
      exit 0 ;;
    *) REPO_DIR="$arg" ;;
  esac
done
LOCKS="$REPO_DIR/catalog/locks.tsv"
TOOLS="$REPO_DIR/catalog/tools.tsv"
[ -f "$LOCKS" ] || { echo "找不到 $LOCKS" >&2; exit 1; }
[ -f "$TOOLS" ] || { echo "找不到 $TOOLS" >&2; exit 1; }
TIMEOUT="${VPSDAZI_UPSTREAM_TIMEOUT:-30}"
case "$TIMEOUT" in ''|*[!0-9]*) TIMEOUT=30 ;; esac

# 收集条目：id|来源|repo（模板解析用，可空）|URL（用 | 分隔：
# tab 是 IFS 空白，连续 tab 的空字段会被 read 折叠丢弃）
entries_file=$(mktemp)
trap 'rm -f "$entries_file"' EXIT
skipped=0
while IFS=$'\t' read -r id _kind repo _version path_or_url _rest; do
  case "$id" in ''|'#'*) continue ;; esac
  case "$path_or_url" in
    https://*)
      printf '%s|locks|%s|%s\n' "$id" "$repo" "$path_or_url" >> "$entries_file" ;;
    *)
      echo "跳过 $id（locks 入口不是 URL：$path_or_url，官方 apt 源类由 tools 链接覆盖）"
      skipped=$((skipped + 1)) ;;
  esac
done < "$LOCKS"
while IFS=$'\t' read -r id _cat _name upstream _rest; do
  case "$id" in ''|'#'*) continue ;; esac
  case "$upstream" in
    https://*)
      printf '%s|tools||%s\n' "$id" "$upstream" >> "$entries_file" ;;
    */*)
      # owner/repo 简写（如 xykt/NetQuality）补成 GitHub 地址；
      # 带空格或中文的不是简写（内置/发行版软件包/仅供参考）
      case "$upstream" in
        *[!A-Za-z0-9_./-]*)
          skipped=$((skipped + 1)) ;;
        *)
          printf '%s|tools|%s|https://github.com/%s\n' "$id" "$upstream" "$upstream" >> "$entries_file" ;;
      esac ;;
    *)
      skipped=$((skipped + 1)) ;;
  esac
done < "$TOOLS"

# 按 URL 去重（同一官方入口被多个工具共用只查一次，报告带全部 id）
declare -A seen_url=()
declare -A url_ids=()
declare -A url_repo=()
ordered_urls=()
while IFS='|' read -r id source repo url; do
  [ -n "$url" ] || continue
  if [ -z "${seen_url[$url]:-}" ]; then
    seen_url["$url"]=1
    ordered_urls+=("$url")
    url_ids["$url"]="$id($source)"
    url_repo["$url"]="$repo"
  else
    case ",${url_ids[$url]}," in
      *",$id($source),"*) ;;
      *) url_ids["$url"]="${url_ids[$url]},$id($source)" ;;
    esac
    [ -n "${url_repo[$url]}" ] || url_repo["$url"]="$repo"
  fi
done < "$entries_file"

if [ "$LIST_ONLY" -eq 1 ]; then
  for url in "${ordered_urls[@]}"; do
    printf '%s\t%s\n' "${url_ids[$url]}" "$url"
  done
  echo "共 ${#ordered_urls[@]} 个去重链接，跳过 $skipped 个无上游链接条目（--list 未联网检查）。"
  exit 0
fi

command -v curl >/dev/null 2>&1 || { echo "缺少 curl，无法巡检上游链接。" >&2; exit 1; }

# {tag}/{version} 模板按上游 GitHub releases/latest 解析；
# 解析不到返回空，调用方报失败，不拿模板地址冒充可达。
resolve_template() {
  # $1 repo(owner/repo) $2 模板 URL
  local repo="$1" url="$2" location tag version
  case "$repo" in */*) ;; *) return 1 ;; esac
  location=$(curl -sI --connect-timeout 10 --max-time "$TIMEOUT" \
    "https://github.com/$repo/releases/latest" 2>/dev/null \
    | sed -n 's#^[Ll]ocation: ##p' | tr -d '\r' | head -n 1)
  tag="${location##*/tag/}"
  case "$tag" in ''|*/*) return 1 ;; esac
  version="${tag#v}"
  url="${url//\{tag\}/$tag}"
  url="${url//\{version\}/$version}"
  printf '%s\n' "$url"
}

check_url() {
  # $1 URL；可达返回 0 并打印 HTTP 码，不可达返回 1
  local url="$1" code
  code=$(curl -sIL -o /dev/null -w '%{http_code}' \
    --connect-timeout 10 --max-time "$TIMEOUT" "$url" 2>/dev/null)
  [ -n "$code" ] || code=000
  case "$code" in
    200|206) printf '%s\n' "$code"; return 0 ;;
    403|405)
      # 个别站点拒绝 HEAD：用 Range GET 复核，不整包下载
      code=$(curl -sL -r 0-0 -o /dev/null -w '%{http_code}' \
        --connect-timeout 10 --max-time "$TIMEOUT" "$url" 2>/dev/null)
      [ -n "$code" ] || code=000
      case "$code" in
        200|206) printf '%s\n' "$code"; return 0 ;;
      esac
      printf '%s\n' "$code"; return 1 ;;
    *) printf '%s\n' "$code"; return 1 ;;
  esac
}

fail=0
checked=0
for url in "${ordered_urls[@]}"; do
  ids="${url_ids[$url]}"
  check_target="$url"
  case "$url" in
    *'{tag}'*|*'{version}'*)
      if resolved=$(resolve_template "${url_repo[$url]}" "$url"); then
        check_target="$resolved"
      else
        echo "FAIL $ids 无法解析最新版模板（repo=${url_repo[$url]}）：$url"
        fail=$((fail + 1))
        checked=$((checked + 1))
        continue
      fi ;;
  esac
  checked=$((checked + 1))
  if code=$(check_url "$check_target"); then
    echo "OK   $ids HTTP $code $check_target"
  else
    echo "FAIL $ids HTTP $code $check_target"
    fail=$((fail + 1))
  fi
done
echo "巡检完成：检查 $checked 个链接，失败 $fail 个，跳过 $skipped 个无上游链接条目。"
echo "只报告不自动改：链接失效或上游出新版时人工复核后再更新 catalog；面板类工具（xui/sui）更新前另查上游安全公告。"
[ "$fail" -eq 0 ]
