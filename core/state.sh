# shellcheck shell=bash
# 本地状态：收藏、最近使用、变更记录、备份、基线。
# 只写状态目录，绝不写系统配置。VPSDAZI_STATE_DIR 仅 VPSDAZI_TEST_MODE=1 时生效
# （测试临时目录）；生产忽略该变量，防把状态/备份引到任意路径。
# 所有写入都加锁（flock 优先，无 flock 用 mkdir 锁），文件更新走临时文件+mv 原子替换。

# 状态目录位置：环境变量优先；root 无覆盖用 /var/lib/vpsdazi；
# 普通用户用 XDG_STATE_HOME/vpsdazi 或 ~/.local/state/vpsdazi。
# 这里只算路径不建目录，真正写入前由 state_ensure_dir 建好并设 700。
state_dir() {
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
    echo "$VPSDAZI_STATE_DIR"
  elif [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then
    echo "/var/lib/vpsdazi"
  elif [ -n "${XDG_STATE_HOME:-}" ]; then
    echo "$XDG_STATE_HOME/vpsdazi"
  else
    echo "${HOME:-/nonexistent-home}/.local/state/vpsdazi"
  fi
}

# 建好状态目录并保证权限 700（里面有备份和变更记录，不给其他用户看）
state_ensure_dir() {
  local dir
  dir=$(state_dir)
  [ ! -L "$dir" ] || return 1
  mkdir -p "$dir" 2>/dev/null || return 1
  [ "$(stat -c %u "$dir")" = "$EUID" ] || return 1
  chmod 700 "$dir" 2>/dev/null || return 1
  echo "$dir"
}

_state_has_flock() { command -v flock >/dev/null 2>&1; }

# 加锁：成功返回 0。flock 优先；没有 flock 时用 mkdir 抢锁，带超时。
# 锁状态记在全局变量里，_state_unlock 负责释放。不要嵌套加锁。
_STATE_LOCK_MODE=""
_STATE_LOCK_FD=""
_STATE_LOCK_DIR=""

# mkdir 锁 pid 复用防护：pid 文件写 "pid starttime"（/proc/<pid>/stat
# 第 22 字段），陈旧判断核对 starttime 一致才算同一进程；pid 被复用
# （starttime 不同）按陈旧清理，不永久锁死也不误删活锁。
_state_proc_start() { awk '{print $22}' "/proc/$1/stat" 2>/dev/null; }
_state_mkdir_write_pid() {
  printf '%s %s\n' "$$" "$(_state_proc_start $$)" > "$1/pid" 2>/dev/null || true
}
_state_mkdir_stale_clear() { # lockdir
  [ -f "$1/pid" ] || return 0
  local _pid _start _now
  read -r _pid _start < "$1/pid" 2>/dev/null || return 0
  case "$_pid" in ''|*[!0-9]*) rm -rf "$1"; return 0 ;; esac
  if ! kill -0 "$_pid" 2>/dev/null; then rm -rf "$1"; return 0; fi
  _now=$(_state_proc_start "$_pid")
  if [ -n "$_start" ] && [ -n "$_now" ] && [ "$_start" != "$_now" ]; then rm -rf "$1"; fi
  return 0
}

# EXIT trap 共用安装：state 锁与 mutation 锁同一套，不互相覆盖；
# 保存调用方原 trap 并链式执行，但只在安装它的那个 shell 退出时
# 执行原 trap（子 shell 继承 trap 时不得提前触发调用方清理）。
_state_install_exit_trap() {
  # 子 shell 不装 EXIT trap（会提前触发调用方清理）；锁靠显式 unlock
  [ "${BASHPID:-$$}" = "$$" ] || return 0
  if [ -z "${_STATE_TRAP_INSTALLED:-}" ]; then
    _STATE_PREV_EXIT_TRAP=$(trap -p EXIT 2>/dev/null | sed "s/^trap -- '//;s/' EXIT$//")
    _STATE_TRAP_OWNER="${BASHPID:-$$}"
    _STATE_TRAP_INSTALLED=yes
    trap '_state_unlock; state_mutation_unlock; if [ "${BASHPID:-$$}" = "${_STATE_TRAP_OWNER:-}" ] && [ -n "${_STATE_PREV_EXIT_TRAP:-}" ]; then eval "$_STATE_PREV_EXIT_TRAP"; fi' EXIT
  fi
}
_state_lock() {
  local dir waited=0 _fd
  # 重入保护：已持有直接返回，不覆盖原 FD（嵌套 flock 会与自己冲突）
  [ -n "${_STATE_LOCK_MODE:-}" ] && return 0
  dir=$(state_ensure_dir) || { echo "无法使用状态目录（可能属主不是当前用户）：先 sudo -i 切管理员再运行，或检查状态目录权限。没有做任何修改。" >&2; return 1; }
  if _state_has_flock; then
    exec {_fd}>"$dir/.lock" || return 1
    if ! flock -w 15 "$_fd"; then
      exec {_fd}>&-
      echo "状态目录正被另一个 vpsdazi 进程占用，稍后再试。" >&2
      return 1
    fi
    _STATE_LOCK_FD="$_fd"
    _STATE_LOCK_MODE="flock"
    return 0
  fi
  _STATE_LOCK_DIR="$dir/.lock.d"
  _state_mkdir_stale_clear "$_STATE_LOCK_DIR"
  while ! mkdir "$_STATE_LOCK_DIR" 2>/dev/null; do
    waited=$((waited + 1))
    if [ "$waited" -ge 150 ]; then
      echo "状态目录正被另一个 vpsdazi 进程占用，稍后再试。" >&2
      _STATE_LOCK_DIR=""
      return 1
    fi
    sleep 0.1
  done
  _state_mkdir_write_pid "$_STATE_LOCK_DIR"
  _STATE_LOCK_MODE="mkdir"
  _state_install_exit_trap
  return 0
}

_state_unlock() {
  case "${_STATE_LOCK_MODE:-}" in
    flock)
      flock -u "$_STATE_LOCK_FD" 2>/dev/null || true
      exec {_STATE_LOCK_FD}>&-
      _STATE_LOCK_FD=""
      ;;
    mkdir)
      # 锁目录内有 pid 文件，必须先删 pid 再 rmdir，否则必然失败残留
      if [ -n "${_STATE_LOCK_DIR:-}" ]; then
        rm -f "$_STATE_LOCK_DIR/pid" 2>/dev/null
        rmdir "$_STATE_LOCK_DIR" 2>/dev/null || rm -rf "$_STATE_LOCK_DIR" 2>/dev/null
      fi
      _STATE_LOCK_DIR=""
      ;;
  esac
  _STATE_LOCK_MODE=""
  return 0
}

# 系统修改全局事务锁：一条龙/工具改系统前抢锁，防两个搭子并发写。
# 非阻塞：抢不到直接拒绝并说明，不排队偷偷改。只读查看不加此锁。
_MUTATION_LOCK_FD=""
_MUTATION_LOCK_DIR=""
state_mutation_lock() {
  local dir
  [ -n "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ] && return 0
  dir=$(state_ensure_dir) || return 1
  if _state_has_flock; then
    exec {_MUTATION_LOCK_FD}>"$dir/.mutation.lock" || return 1
    if ! flock -n "$_MUTATION_LOCK_FD"; then
      exec {_MUTATION_LOCK_FD}>&-
      _MUTATION_LOCK_FD=""
      echo "拒绝并发修改：另一个 vpsdazi 正在改这台机器，等它结束再跑。" >&2
      return 1
    fi
    return 0
  fi
  _MUTATION_LOCK_DIR="$dir/.mutation.lock.d"
  _state_mkdir_stale_clear "$_MUTATION_LOCK_DIR"
  if ! mkdir "$_MUTATION_LOCK_DIR" 2>/dev/null; then
    _MUTATION_LOCK_DIR=""
    echo "拒绝并发修改：另一个 vpsdazi 正在改这台机器，等它结束再跑。" >&2
    return 1
  fi
  _state_mkdir_write_pid "$_MUTATION_LOCK_DIR"
  _state_install_exit_trap
  return 0
}
state_mutation_unlock() {
  if [ -n "${_MUTATION_LOCK_FD:-}" ]; then
    flock -u "$_MUTATION_LOCK_FD" 2>/dev/null || true
    exec {_MUTATION_LOCK_FD}>&-
    _MUTATION_LOCK_FD=""
  fi
  if [ -n "${_MUTATION_LOCK_DIR:-}" ]; then
    rm -f "$_MUTATION_LOCK_DIR/pid" 2>/dev/null
    rmdir "$_MUTATION_LOCK_DIR" 2>/dev/null || rm -rf "$_MUTATION_LOCK_DIR" 2>/dev/null || true
    _MUTATION_LOCK_DIR=""
  fi
  return 0
}

_state_now() { TZ=UTC date '+%Y-%m-%dT%H:%M:%SZ'; }

# 记录字段里不许出现分隔符和换行，避免把一行记录拆坏
_state_clean() {
  printf '%s' "$1" | tr '|\n\r\t' '    '
}

# 文件的 sha256；文件不存在或算不出时输出 none
_state_sha256() {
  local sum
  [ -f "$1" ] || { echo "none"; return 0; }
  sum=$(sha256sum "$1" 2>/dev/null | awk '{print $1}')
  if [ -n "$sum" ]; then echo "$sum"; else echo "none"; fi
}

state_favorites() {
  local f
  f="$(state_dir)/favorites.txt"
  if [ -f "$f" ]; then cat "$f"; fi
}

# 收藏是用户主动操作，只写状态目录；按稳定工具 ID 记录，不记菜单数字。
# ID 必须是小写字母/数字/连字符，非法返回 2。加锁+临时文件原子更新+去重。
state_add_favorite() {
  local id="${1:-}" dir f tmp
  if ! printf '%s' "$id" | grep -Eq '^[a-z0-9][a-z0-9-]*$'; then
    echo "工具 ID 不合法：$id（只能是小写字母、数字和连字符）" >&2
    return 2
  fi
  dir=$(state_ensure_dir) || return 1
  f="$dir/favorites.txt"
  _state_lock || return 1
  touch "$f" 2>/dev/null
  if grep -qx "$id" "$f" 2>/dev/null; then
    _state_unlock
    echo "已经收藏过了：$id"
    return 0
  fi
  tmp=$(mktemp "$dir/.favorites.XXXXXX") || { _state_unlock; return 1; }
  cat "$f" > "$tmp" 2>/dev/null
  printf '%s\n' "$id" >> "$tmp"
  chmod 600 "$tmp" 2>/dev/null
  if ! mv "$tmp" "$f"; then
    rm -f "$tmp"
    _state_unlock
    return 1
  fi
  _state_unlock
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

# 追加一条变更历史：时间|module|action|detail。加锁追加，不改旧记录。
history_append() {
  local module action detail dir
  module=$(_state_clean "${1:-unknown}")
  action=$(_state_clean "${2:-unknown}")
  detail=$(_state_clean "${3:-}")
  dir=$(state_ensure_dir) || return 1
  _state_lock || return 1
  printf '%s|%s|%s|%s\n' "$(_state_now)" "$module" "$action" "$detail" >> "$dir/history.log"
  local rc=$?
  _state_unlock
  return $rc
}

# 记录一次受管文件的修改：时间、路径、修改前 sha256、修改后 sha256、模块。
# 恢复时靠这份清单知道改过什么、原文件长什么样。
managed_record() {
  local path before after module dir
  path=$(_state_clean "${1:-}")
  before=$(_state_clean "${2:-none}")
  after=$(_state_clean "${3:-none}")
  module=$(_state_clean "${4:-unknown}")
  dir=$(state_ensure_dir) || return 1
  _state_lock || return 1
  printf '%s\t%s\t%s\t%s\t%s\n' "$(_state_now)" "$path" "$before" "$after" "$module" >> "$dir/managed.tsv"
  local rc=$?
  _state_unlock
  return $rc
}

# 备份一个文件到 state_dir/backups/<时间戳>-<module>/，保留原路径结构，
# 并在该目录和 backups/ 总目录各写一份 manifest.tsv 记录。
# 成功 echo 备份文件路径；原文件不存在 echo "none" 并返回 0（新建文件没有可备份的）。
backup_file() {
  local path="${1:-}" module="${2:-unknown}" dir ts bdir dest manifest_line sha n
  if [ -z "$path" ] || { [ ! -e "$path" ] && [ ! -L "$path" ]; }; then
    echo "none"
    return 0
  fi
  module=$(printf '%s' "$module" | tr -cd 'a-zA-Z0-9-')
  [ -n "$module" ] || module="unknown"
  dir=$(state_ensure_dir) || return 1
  _state_lock || return 1
  ts=$(date '+%Y%m%d-%H%M%S')
  bdir="$dir/backups/${ts}-${module}"
  n=2
  while [ -e "$bdir" ]; do
    bdir="$dir/backups/${ts}-${module}-${n}"
    n=$((n + 1))
  done
  case "$path" in
    /*) dest="${bdir}${path}" ;;
    *) dest="${bdir}/${path}" ;;
  esac
  if ! mkdir -p "$(dirname "$dest")" 2>/dev/null; then
    _state_unlock
    return 1
  fi
  chmod 700 "$dir/backups" "$bdir" 2>/dev/null
  sha=$(_state_sha256 "$path")
  # 类型指纹：软链接/普通文件、链接目标、权限、属主都参与去重，
  # 同内容不同类型（链接 vs 文件）绝不复用同一份备份。
  local link_target="" _type="file" _meta=""
  if [ -L "$path" ]; then _type="symlink"; link_target=$(readlink "$path" 2>/dev/null || echo unknown); fi
  _meta="$_type|$(stat -c '%a:%u:%g' "$path" 2>/dev/null || echo unknown)|$link_target"
  if [ "$sha" != "none" ] && [ -f "$dir/backups/manifest.tsv" ]; then
    local _exist
    _exist=$(awk -F'\t' -v p="$path" -v h="$sha" -v m="$_meta" '$1==p && $3==h && $6==m {d=$2} END{print d}' "$dir/backups/manifest.tsv")
    # 软链接去重只认链接目标本身：相对链接（如 /etc/localtime ->
    # ../usr/share/zoneinfo/UTC）复制到备份目录后相对目标失效，
    # 按内容校验和比必然对不上，不能据此判备份坏/重复备份。
    if [ -n "$_exist" ] && { [ -f "$_exist" ] || [ -L "$_exist" ]; } \
       && { { [ "$_type" = "symlink" ] && [ -L "$_exist" ] && [ "$(readlink "$_exist" 2>/dev/null)" = "$link_target" ]; } \
            || { [ "$_type" != "symlink" ] && [ "$(_state_sha256 "$_exist")" = "$sha" ]; }; }; then
      _state_unlock; echo "$_exist"; return 0
    fi
  fi
  if [ -L "$path" ]; then
    # 软链接原样备份为同目标链接（含悬空），恢复时重建链接本身，
    # 不解引用成普通文件丢掉链接语义。
    ln -s "$link_target" "$dest" 2>/dev/null || { _state_unlock; return 1; }
    [ ! -e "$path" ] && sha="none"
  elif ! cp -a "$path" "$dest" 2>/dev/null; then
    _state_unlock
    return 1
  fi
  manifest_line=$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$path" "$dest" "$sha" "$(_state_now)" "${link_target:-}" "$_meta")
  if ! printf '%s\n' "$manifest_line" >> "$bdir/manifest.tsv" \
     || ! printf '%s\n' "$manifest_line" >> "$dir/backups/manifest.tsv"; then
    echo "备份清单写入失败，备份未完整登记：$dest" >&2
    _state_unlock
    return 1
  fi
  # 登记后复核：普通文件比校验和；软链接比链接目标（相对链接在
  # 备份目录里解引用不到原目标，按内容比会误报校验失败）。
  if [ "$_type" = "symlink" ]; then
    if [ ! -L "$dest" ] || [ "$(readlink "$dest" 2>/dev/null)" != "$link_target" ]; then
      echo "备份校验失败：备份的软链接目标与原链接不一致：$dest" >&2
      _state_unlock
      return 1
    fi
  elif [ "$sha" != "none" ] && [ "$(_state_sha256 "$dest")" != "$sha" ]; then
    echo "备份校验失败：备份文件与原文件校验和不一致：$dest" >&2
    _state_unlock
    return 1
  fi
  chmod 600 "$bdir/manifest.tsv" "$dir/backups/manifest.tsv" 2>/dev/null
  _state_unlock
  echo "$dest"
}

# 把当前检测结果的关键字段存成基线。$1=pre|post（默认 post）：
# 存 baseline-<label>-<时间戳>.txt + 同名 .sha256 校验和，并更新
# baseline.txt 为最近一份（兼容旧读取）。保存后复算校验和验证。
# 调用方要先跑过 detect_collect；没检测到的字段写 unknown，不编造。
baseline_save() {
  local label="${1:-post}" dir tmp key ts dest sha
  case "$label" in pre|post) ;; *) label="post" ;; esac
  dir=$(state_ensure_dir) || return 1
  tmp=$(mktemp "$dir/.baseline.XXXXXX") || return 1
  {
    printf 'saved_at=%s\n' "$(_state_now)"
    printf 'label=%s\n' "$label"
    for key in D_OS_ID D_OS_VERSION D_OS_PRETTY D_ARCH D_KERNEL D_VIRT \
      D_CPU D_MEM_MB D_DISK_TOTAL D_DISK_USED_PCT D_SWAP_MB D_ZRAM \
      D_SSH_PORTS D_SSH_PORTS_CONFIDENCE D_SSH_PASSWORD D_SSH_PUBKEY \
      D_FW D_IPV6 D_BBR D_QDISC D_TIMEZONE D_TIMESYNC D_PROTECT_MODE \
      D_HAS_3XUI D_HAS_DOCKER D_HAS_NGINX D_LISTENERS D_FAILED_SERVICES; do
      printf '%s=%s\n' "$key" "${!key:-unknown}"
    done
  } > "$tmp"
  chmod 600 "$tmp" 2>/dev/null
  ts=$(date '+%Y%m%d-%H%M%S')
  dest="$dir/baseline-${label}-${ts}.txt"
  [ -e "$dest" ] && dest="$dir/baseline-${label}-${ts}-$$.txt"
  _state_lock || { rm -f "$tmp"; return 1; }
  if ! mv "$tmp" "$dest"; then
    rm -f "$tmp"; _state_unlock; return 1
  fi
  sha=$(_state_sha256 "$dest")
  if [ "$sha" = "none" ] || ! printf '%s  %s\n' "$sha" "$(basename "$dest")" > "$dest.sha256"; then
    _state_unlock; return 1
  fi
  chmod 600 "$dest.sha256" 2>/dev/null
  if [ "$sha" != "none" ] && [ "$(_state_sha256 "$dest")" != "$sha" ]; then
    _state_unlock; return 1
  fi
  if ! cp "$dest" "$dir/.baseline-latest.$$" || ! mv "$dir/.baseline-latest.$$" "$dir/baseline.txt"; then
    rm -f "$dir/.baseline-latest.$$"; _state_unlock; return 1
  fi
  chmod 600 "$dir/baseline.txt" 2>/dev/null
  _state_unlock
  echo "基线已保存（$label）：$dest（sha256 $sha）"
}

baseline_show() {
  local f
  f="$(state_dir)/baseline.txt"
  if [ -f "$f" ]; then
    cat "$f"
    return 0
  fi
  echo "还没有保存过基线。跑完一次一条龙或体检后会自动保存。"
  return 1
}

# 有没有搭子自己的变更记录（detect 用它判断配置来源是不是 vpsdazi）
state_has_records() {
  local dir
  dir=$(state_dir)
  [ -s "$dir/history.log" ] || [ -s "$dir/managed.tsv" ]
}
