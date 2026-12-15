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
  local v="$1"
  v=${v//|/ }; v=${v//$'\n'/ }; v=${v//$'\r'/ }; v=${v//$'\t'/ }
  printf '%s' "$v"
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

# 记录一次最近使用：最近在前、去重、最多留 10 个。只写状态目录，
# 加锁+临时文件原子更新（与收藏同一套）。ID 校验同收藏。
state_record_recent() {
  local id="${1:-}" dir f tmp
  if ! printf '%s' "$id" | grep -Eq '^[a-z0-9][a-z0-9-]*$'; then
    return 2
  fi
  dir=$(state_ensure_dir) || return 1
  f="$dir/recent.txt"
  _state_lock || return 1
  tmp=$(mktemp "$dir/.recent.XXXXXX") || { _state_unlock; return 1; }
  { printf '%s\n' "$id"
    if [ -f "$f" ]; then grep -vx "$id" "$f" 2>/dev/null; fi
  } | head -n 10 > "$tmp"
  chmod 600 "$tmp" 2>/dev/null
  if ! mv "$tmp" "$f"; then
    rm -f "$tmp"
    _state_unlock
    return 1
  fi
  _state_unlock
  return 0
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


# 有没有搭子自己的变更记录（detect 用它判断配置来源是不是 vpsdazi）
state_has_records() {
  local dir
  dir=$(state_dir)
  [ -s "$dir/history.log" ] || [ -s "$dir/managed.tsv" ]
}

# ---------- 原子写状态文件（交接单/进度共用） ----------
# 只允许状态目录下的普通文件名：临时文件写满、600 权限、mv 原子替换，
# 中途断电/被杀只会留临时文件，不会把正式文件写一半。目标是软链接
# 直接拒绝（防写穿到状态目录外）。内容从 stdin 读，成功 echo 目标路径。
state_atomic_write() { # <文件名> < 内容
  local name="${1:-}" dir dest tmp sha_before sha_after mode_after
  case "$name" in ''|*/*|.*) echo "状态文件名不合法：$name" >&2; return 2 ;; esac
  dir=$(state_ensure_dir) || return 1
  dest="$dir/$name"
  if [ -L "$dest" ]; then
    echo "拒绝写入：$dest 是软链接，状态文件不允许软链接。" >&2
    return 1
  fi
  _state_lock || return 1
  tmp=$(mktemp "$dir/.atomic.XXXXXX") || { _state_unlock; return 1; }
  if ! cat > "$tmp"; then
    rm -f "$tmp"; _state_unlock
    echo "状态文件写入失败：$dest（原文件未动）。" >&2
    return 1
  fi
  # 空内容不落盘：生产者截断/失败时空文件冒充成功比失败更危险
  if [ ! -s "$tmp" ]; then
    rm -f "$tmp"; _state_unlock
    echo "状态文件内容为空，拒绝落盘：$dest（原文件未动）。" >&2
    return 1
  fi
  if ! chmod 600 "$tmp" 2>/dev/null; then
    rm -f "$tmp"; _state_unlock
    echo "状态文件权限设置失败：$dest（原文件未动）。" >&2
    return 1
  fi
  sha_before=$(_state_sha256 "$tmp")
  if [ "$sha_before" = "none" ]; then
    rm -f "$tmp"; _state_unlock
    echo "状态文件校验和算不出，拒绝落盘：$dest（原文件未动）。" >&2
    return 1
  fi
  if ! mv "$tmp" "$dest"; then
    rm -f "$tmp"; _state_unlock
    echo "状态文件替换失败：$dest（原文件未动）。" >&2
    return 1
  fi
  sha_after=$(_state_sha256 "$dest")
  mode_after=$(stat -c '%a' "$dest" 2>/dev/null)
  _state_unlock
  if [ ! -f "$dest" ] || [ -L "$dest" ] || [ "$sha_after" != "$sha_before" ] || [ "$mode_after" != "600" ]; then
    echo "状态文件落盘后核对失败：$dest（校验和/权限对不上）。" >&2
    return 1
  fi
  echo "$dest"
}

# 交接单（机器档案）：一条龙结束生成，最新一份固定 handover.txt，
# 原子写；历史版本靠 history.log 的生成记录追溯，不堆文件。
state_write_handover() { # < 交接单全文
  state_atomic_write "handover.txt"
}

# ---------- 一条龙进度（中断续跑） ----------
# 格式版本化：v2 为 key=value 行（version/started_at/updated_at/mode/
# snapshot/biz_listeners/biz_services/step.N.state/step.N.detail）。
# v1（无 version、stepN=状态）读到时迁移成 v2 再用；未来版本或任何
# 校验不过的内容一律按损坏处理：坏文件改名备份保留证据、不假装续跑，
# 调用方按全新一条龙走。写入走临时文件+原子改名（state_atomic_write）。
OC_PROG_STARTED_AT=""
OC_PROG_UPDATED_AT=""
OC_PROG_MODE=""
OC_PROG_SNAPSHOT="none"
OC_PROG_BIZ_LISTENERS="unknown"
OC_PROG_BIZ_SERVICES=""
OC_PROG_BIZ_ENTRIES=""
OC_PROG_MIGRATED=""
OC_PROG_CORRUPT_BACKUP=""
OC_PROG_STEP_STATE=()
OC_PROG_STEP_DETAIL=()

oneclick_progress_path() { echo "$(state_dir)/oneclick-progress.txt"; }

_oc_prog_reset() {
  OC_PROG_STARTED_AT=""; OC_PROG_UPDATED_AT=""; OC_PROG_MODE=""
  OC_PROG_SNAPSHOT="none"; OC_PROG_BIZ_LISTENERS="unknown"
  OC_PROG_BIZ_SERVICES=""; OC_PROG_BIZ_ENTRIES=""; OC_PROG_MIGRATED=""
  OC_PROG_STEP_STATE=(); OC_PROG_STEP_DETAIL=()
}
_oc_prog_state_valid() {
  case "$1" in
    success_verified|already_ok|keep|skipped|unsupported|partial|\
    blocked|unknown|failed_restored|failed_partial) return 0 ;;
    *) return 1 ;;
  esac
}
# 损坏自愈：坏文件改名留证（不删），全局清空，返回 3 让调用方明说。
_oc_prog_quarantine() { # path
  local ts dest n=2
  ts=$(date '+%Y%m%d-%H%M%S')
  dest="$1.corrupt-$ts"
  while [ -e "$dest" ] || [ -L "$dest" ]; do
    dest="$1.corrupt-$ts-$n"; n=$((n + 1))
  done
  if mv "$1" "$dest" 2>/dev/null; then
    OC_PROG_CORRUPT_BACKUP="$dest"
  else
    # shellcheck disable=SC2034 # 全局状态，exec.sh 读取
  OC_PROG_CORRUPT_BACKUP=""
  fi
  _oc_prog_reset
  return 3
}
# 读进度：0=有效（可能刚迁移），1=没有进度，3=损坏已隔离。
oneclick_progress_load() {
  local f line key val n version="" seen=" " bad=0 end_seen=""
  f=$(oneclick_progress_path)
  # shellcheck disable=SC2034 # 全局状态，exec.sh 读取
  OC_PROG_CORRUPT_BACKUP=""
  _oc_prog_reset
  [ -e "$f" ] || [ -L "$f" ] || return 1
  # 软链接/非普通文件/空文件都不信任，按损坏隔离
  if [ -L "$f" ] || [ ! -f "$f" ] || [ ! -s "$f" ]; then
    _oc_prog_quarantine "$f"; return 3
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) bad=1; break ;; esac
    key="${line%%=*}"; val="${line#*=}"
    case "$seen" in *" $key "*) bad=1; break ;; esac
    seen="$seen$key "
    case "$key" in
      version) version="$val" ;;
      started_at) OC_PROG_STARTED_AT="$val" ;;
      updated_at) OC_PROG_UPDATED_AT="$val" ;;
      mode) OC_PROG_MODE="$val" ;;
      snapshot) OC_PROG_SNAPSHOT="$val" ;;
      biz_listeners) OC_PROG_BIZ_LISTENERS="$val" ;;
      biz_services) OC_PROG_BIZ_SERVICES="$val" ;;
      biz_entries) OC_PROG_BIZ_ENTRIES="$val" ;;
      step.[1-9].state)
        n="${key#step.}"; n="${n%.state}"
        _oc_prog_state_valid "$val" || { bad=1; break; }
        OC_PROG_STEP_STATE[n]="$val" ;;
      step.[1-9].detail)
        n="${key#step.}"; n="${n%.detail}"
        OC_PROG_STEP_DETAIL[n]="$val" ;;
      end) end_seen="$val" ;;
      step[1-9]) # v1：stepN=状态，无 detail
        n="${key#step}"
        _oc_prog_state_valid "$val" || { bad=1; break; }
        OC_PROG_STEP_STATE[n]="$val" ;;
      *) bad=1; break ;;
    esac
  done < "$f"
  # 版本判定：无 version 按 v1 迁移；2 正常；其他（未来版本/乱写）隔离，
  # 不拿看不懂的格式假装续跑。
  case "$version" in ''|1|2) ;; *) bad=1 ;; esac
  # v2 必须有 end=1 收尾：缺尾 = 截断（生产者中途失败/断电），
  # 合法前缀也不信任。v1 旧格式无尾标记，按迁移兼容。
  if [ "$version" = "2" ] && [ "$end_seen" != "1" ]; then bad=1; fi
  case "$end_seen" in ''|1) ;; *) bad=1 ;; esac
  case "$OC_PROG_MODE" in new|business) ;; *) bad=1 ;; esac
  [ -n "$OC_PROG_STARTED_AT" ] || bad=1
  case "$OC_PROG_SNAPSHOT" in
    none) ;;
    *[!A-Za-z0-9._-]*|'') bad=1 ;;
  esac
  case "$OC_PROG_BIZ_LISTENERS" in
    unknown|none) ;;
    *[!0-9,]*) bad=1 ;;
  esac
  case "$OC_PROG_BIZ_SERVICES" in
    *[!A-Za-z0-9_.,=-]*) bad=1 ;;
  esac
  case "$OC_PROG_BIZ_ENTRIES" in
    *[!A-Za-z0-9_.,=:/@-]*) bad=1 ;;
  esac
  # detail 必须有对应 state，孤儿 detail 说明文件被改坏
  for n in 1 2 3 4 5 6 7 8 9; do
    if [ -n "${OC_PROG_STEP_DETAIL[n]:-}" ] && [ -z "${OC_PROG_STEP_STATE[n]:-}" ]; then
      bad=1
    fi
  done
  if [ "$bad" -eq 1 ]; then
    _oc_prog_quarantine "$f"; return 3
  fi
  if [ "$version" != "2" ]; then
    OC_PROG_MIGRATED="yes"
    # 迁移落盘失败不假装：内存里能用，但明说下次还会再迁移
    # shellcheck disable=SC2034 # 全局状态，exec.sh 读取
    oneclick_progress_save >/dev/null 2>&1 || OC_PROG_MIGRATED="yes-unsaved"
  fi
  return 0
}
# 落盘当前全局进度（原子写）。started_at/mode 必须先设好。
oneclick_progress_save() {
  local n content="" line
  [ -n "$OC_PROG_STARTED_AT" ] || return 1
  case "$OC_PROG_MODE" in new|business) ;; *) return 1 ;; esac
  OC_PROG_UPDATED_AT=$(_state_now)
  # 先在变量里拼全并逐行检查，再一次性喂原子写：不用管道生产者，
  # 生产者失败/截断不会被管道末端成功掩盖（pipefail 等价防护）。
  for line in \
    "version=2" \
    "started_at=$(_state_clean "$OC_PROG_STARTED_AT")" \
    "updated_at=$OC_PROG_UPDATED_AT" \
    "mode=$OC_PROG_MODE" \
    "snapshot=${OC_PROG_SNAPSHOT:-none}" \
    "biz_listeners=${OC_PROG_BIZ_LISTENERS:-unknown}" \
    "biz_services=${OC_PROG_BIZ_SERVICES:-}" \
    "biz_entries=${OC_PROG_BIZ_ENTRIES:-}"; do
    content="${content}${line}
"
  done
  for n in 1 2 3 4 5 6 7 8 9; do
    [ -n "${OC_PROG_STEP_STATE[n]:-}" ] || continue
    _oc_prog_state_valid "${OC_PROG_STEP_STATE[n]}" || return 1
    content="${content}step.${n}.state=${OC_PROG_STEP_STATE[n]}
step.${n}.detail=$(_state_clean "${OC_PROG_STEP_DETAIL[n]:-}")
"
  done
  content="${content}end=1
"
  # 回读自检：拼出的内容必须以 end=1 收尾且含 version/mode
  case "$content" in *"version=2"*"
mode="*"end=1
") ;; *) return 1 ;; esac
  printf '%s' "$content" | state_atomic_write "oneclick-progress.txt" >/dev/null
  local -a _prc=("${PIPESTATUS[@]}")
  [ "${_prc[0]}" -eq 0 ] && [ "${_prc[1]}" -eq 0 ]
}
oneclick_progress_clear() {
  local f
  f=$(oneclick_progress_path)
  _state_lock || return 1
  rm -f "$f" 2>/dev/null
  local rc=0
  [ -e "$f" ] || [ -L "$f" ] && rc=1
  _state_unlock
  [ "$rc" -eq 0 ] && _oc_prog_reset
  return $rc
}
