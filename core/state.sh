# shellcheck shell=bash
# 本地状态：收藏、最近使用、变更记录。只写用户自己的状态目录，
# 绝不写系统目录。可用 VPSDAZI_STATE_DIR 指定（测试时用临时目录）。

state_dir() {
  if [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
    echo "$VPSDAZI_STATE_DIR"
  elif [ -n "${XDG_STATE_HOME:-}" ]; then
    echo "$XDG_STATE_HOME/vpsdazi"
  else
    echo "$HOME/.local/state/vpsdazi"
  fi
}

state_favorites() {
  local f
  f="$(state_dir)/favorites.txt"
  if [ -f "$f" ]; then cat "$f"; fi
}

# 收藏是用户主动操作，只写状态目录；按稳定工具 ID 记录，不记菜单数字
state_add_favorite() {
  local id="$1" dir f
  dir=$(state_dir); f="$dir/favorites.txt"
  mkdir -p "$dir" || return 1
  touch "$f" || return 1
  if grep -qx "$id" "$f" 2>/dev/null; then
    echo "已经收藏过了：$id"
    return 0
  fi
  echo "$id" >> "$f"
  echo "已收藏：$id（记录在 $f）"
}

state_recent() {
  local f
  f="$(state_dir)/recent.txt"
  if [ -f "$f" ]; then cat "$f"; fi
}

state_history() {
  local f
  f="$(state_dir)/history.log"
  if [ -f "$f" ]; then cat "$f"; return 0; fi
  return 1
}
