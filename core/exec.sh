# shellcheck shell=bash
# 一条龙执行引擎（七模块极简）：先一屏方案表（逐模块 [n/7] 当前/建议/用途），
# 再逐子项顺序执行（提示同样标所属模块），结束 [7/7] 验收结果单停住等回车。
# 七模块：1 更新基础包 2 UFW 3 时间与日志 4 性能（Swap/BBR/tcpfit）
# 5 SSH 6 Fail2ban 7 验收；模块内子项顺序不变，安全网逻辑不变。
# 每一步先备份、后验证；失败按真实能力分三类说明，不把装包类失败假称回滚。
# apt 详细输出只进日志文件，屏幕每步一行结果；日志时间统一 Asia/Shanghai。
# 危险操作默认不选（回车=不做，必须明确输入 y）；无交互终端不执行写入。
# 外部命令一律按名字调用（apt-get/systemctl/ufw/...），方便测试用 PATH 假命令。
# 测试模式：VPSDAZI_TEST_MODE=1 且 VPSDAZI_SYSROOT 是非根绝对路径时，
# 系统文件路径规范化后加 SYSROOT 前缀；否则 SYSROOT 被忽略。
# 边界：文件写入有规范化+符号链接守卫，外部命令靠 PATH 假命令承接，
# 不宣称对任意命令/真实系统的绝对隔离，容器测试不等于真机验证。
# 模块分工（逐步统一，不机械拆文件）：inspect=detect_collect（detect.sh），
# plan=plan_actions（rules.sh），apply=step_*，verify 在各 step 内完成并
# 由 _exec_run_step 统一收口成七态结果（见 _exec_state_label）。
# 系统写入点枚举：_exec_write_file/_exec_restore_file（配置片段、authorized_keys、
# fstab）、swapfile 创建/删除、以及 apt-get/systemctl/ufw/sshd 等外部命令。
# 文件类写入统一过 _exec_guard_write_path；外部命令在测试中由 PATH 假命令承接。

# ---------- 测试模式与路径 ----------

# 路径规范化：优先 realpath -m（解析 . .. 与已存在部分的符号链接），
# 无 realpath 时退回词法规范化。只做字符串处理，不创建文件。
_exec_canonical_path() {
  if command -v realpath >/dev/null 2>&1; then
    realpath -m -- "$1" 2>/dev/null && return 0
  fi
  local p="$1" part out=""
  local old_ifs="$IFS"; IFS='/'
  # shellcheck disable=SC2206
  local -a parts=($p)
  IFS="$old_ifs"
  for part in "${parts[@]}"; do
    case "$part" in
      ''|.) ;;
      ..) out="${out%/*}" ;;
      *) out="$out/$part" ;;
    esac
  done
  printf '%s\n' "${out:-/}"
}

exec_test_mode() {
  [ "${VPSDAZI_TEST_MODE:-}" = "1" ] || return 1
  case "${VPSDAZI_SYSROOT:-}" in
    /*) ;;
    *) return 1 ;;
  esac
  # SYSROOT 不能是根目录本身（规范化后），否则等于没隔离
  [ "$(_exec_canonical_path "$VPSDAZI_SYSROOT")" != "/" ]
}

# 规范化后的 SYSROOT（符号链接已解析）；非测试模式输出空
_exec_sysroot_canonical() {
  exec_test_mode || return 1
  _exec_canonical_path "$VPSDAZI_SYSROOT"
}

# 把系统绝对路径映射到实际写入位置（测试模式加规范化前缀，正式运行原样）。
# 目标含 .. 试图逃逸时钳制到 SYSROOT/.blocked，绝不映射到 SYSROOT 外。
# 注意边界：这只约束文件类写入路径；外部命令（apt/systemctl 等）在测试中
# 靠 PATH 假命令承接，不宣称对任意命令的绝对隔离。
sysroot_path() {
  if exec_test_mode; then
    local root target
    root=$(_exec_sysroot_canonical)
    target=$(_exec_canonical_path "$root$1")
    case "$target" in
      "$root"|"$root"/*) printf '%s\n' "$target" ;;
      *) printf '%s/.blocked\n' "$root" ;;
    esac
  else
    printf '%s\n' "$1"
  fi
}

# 测试模式写入守卫：规范化（含符号链接解析）后只允许写 SYSROOT 内或
# 状态目录内，外部一律拒绝。将来某步漏加 sysroot_path 前缀、或路径里
# 有符号链接指向外部时，这里直接拦下。正式运行（非测试模式）不拦截。
_exec_guard_write_path() {
  exec_test_mode || return 0
  local path root state
  path=$(_exec_canonical_path "$1")
  root=$(_exec_sysroot_canonical)
  case "$path" in
    "$root"|"$root"/*) return 0 ;;
  esac
  if [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
    state=$(_exec_canonical_path "$VPSDAZI_STATE_DIR")
    case "$path" in
      "$state"|"$state"/*) return 0 ;;
    esac
  fi
  echo "测试模式拦截：拒绝写入 SYSROOT 外的路径 $1（隔离保护，没有做任何修改）。"
  return 1
}

_EXEC_BANNER_SHOWN=""
exec_banner() {
  exec_test_mode || return 0
  [ -n "$_EXEC_BANNER_SHOWN" ] && return 0
  _EXEC_BANNER_SHOWN="yes"
  echo "=================================================="
  echo "测试模式：所有系统文件只写到 ${VPSDAZI_SYSROOT} 下面，"
  echo "不会修改这台机器的真实系统配置。"
  echo "=================================================="
}

# ---------- 检测字段安全读取（字段缺失时给默认值，不编造） ----------

# _d <字段名> [默认值]：读 D_* 变量，没检测到就用默认值（默认 unknown）
_d() {
  local name="$1" fallback="${2:-unknown}"
  printf '%s' "${!name:-$fallback}"
}

# 关键步骤历史记录：写失败明确告警，不静默吞掉（不中断已完成的操作）
_exec_hist() {
  if declare -F history_append >/dev/null 2>&1; then
    history_append "$@" || echo "警告：操作记录写入失败（$1/$2），history.log 可能不完整，请查状态目录权限。" >&2
  fi
}

_exec_is_number() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# ---------- 确认（无交互终端一律不执行） ----------

_exec_is_tty() { [ -t 0 ]; }

# 普通确认：回车=yes，输入 n/no 取消；非 tty 直接返回 1
confirm_yes() {
  local prompt="${1:-继续吗？}" ans
  if ! _exec_is_tty; then
    echo "没有交互终端，不执行写入。需要执行时请在终端里手动运行。"
    return 1
  fi
  printf '%s [回车=是，n=取消] ' "$prompt"
  IFS= read -r ans || return 1
  case "$ans" in
    ''|y|Y|yes|YES) return 0 ;;
    *) echo "已取消。"; return 1 ;;
  esac
}

# 危险确认：必须明确输入 y 或 yes；回车/其他一律取消；非 tty 返回 1
confirm_danger() {
  local prompt="${1:-这是危险操作，确定要做吗？}" ans
  if ! _exec_is_tty; then
    echo "没有交互终端，危险操作不执行。"
    return 1
  fi
  printf '%s [输入 y 才执行，回车=取消] ' "$prompt"
  IFS= read -r ans || return 1
  case "$ans" in
    y|Y|yes|YES) return 0 ;;
    *) echo "已取消，没有做任何修改。"; return 1 ;;
  esac
}

# ---------- 写文件助手：备份 -> 临时文件 -> mv -> 记录 ----------

_EXEC_LAST_BACKUP="none"

# _exec_write_file <实际路径> <模块> <权限> <内容>
# 先 backup_file，再同目录临时文件+mv 原子写入，最后 managed_record+history_append。
# 备份路径记在 _EXEC_LAST_BACKUP，供失败时回滚。
_exec_write_file() {
  local path="$1" module="$2" mode="$3" content="$4"
  local dir tmp before after backup
  _exec_guard_write_path "$path" || return 1
  dir=$(dirname "$path")
  mkdir -p "$dir" 2>/dev/null || return 1
  before=$(_state_sha256 "$path")
  backup=$(backup_file "$path" "$module") || return 1
  _EXEC_LAST_BACKUP="$backup"
  tmp=$(mktemp "$dir/.vpsdazi.XXXXXX") || return 1
  if ! printf '%s' "$content" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  chmod "$mode" "$tmp" 2>/dev/null
  if ! mv "$tmp" "$path"; then
    rm -f "$tmp"
    return 1
  fi
  after=$(_state_sha256 "$path")
  managed_record "$path" "$before" "$after" "$module"
  _exec_hist "$module" "write" "$path（备份：$backup）"
  return 0
}

# _exec_restore_file <实际路径> <备份路径|none> <模块>
# 回滚：有备份就还原内容；备份是 none 说明文件原本不存在，直接删掉我们写的。
_EXEC_RESTORE_VERIFIED=""
_exec_restore_file() {
  local path="$1" backup="$2" module="$3" dir tmp
  _EXEC_RESTORE_VERIFIED="no"
  _exec_guard_write_path "$path" || return 1
  if [ "$backup" = "none" ] || [ -z "$backup" ]; then
    rm -f "$path"
    [ ! -e "$path" ] && _EXEC_RESTORE_VERIFIED="yes"
    _exec_hist "$module" "rollback" "删除新建文件 $path"
    return 0
  fi
  dir=$(dirname "$path")
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp=$(mktemp "$dir/.vpsdazi.XXXXXX") || return 1
  if ! cp -a "$backup" "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  if ! mv "$tmp" "$path"; then
    rm -f "$tmp"
    return 1
  fi
  if cmp -s "$backup" "$path"; then
    _EXEC_RESTORE_VERIFIED="yes"
  fi
  _exec_hist "$module" "rollback" "已还原 $path（来自 $backup，验证：$_EXEC_RESTORE_VERIFIED）"
  return 0
}

# 统一执行状态七态：所有结果文案都由状态映射生成，不各写各的。
# success_verified 已完成并验证 / already_ok 已符合保持现状 / skipped 跳过 /
# blocked 已拦截暂不处理 / failed_restored 失败已恢复并验证 /
# failed_partial 失败部分保留需检查 / unknown 恢复或证据未确认
_EXEC_STEP_STATE=""
# 步骤可自报补充说明（如 SSH 六项验证缺哪项），由 _exec_run_step 带进结果记录
_EXEC_STEP_DETAIL=""
_exec_state_label() {
  case "${1:-unknown}" in
    success_verified) printf '已完成并验证' ;;
    already_ok) printf '已符合，保持现状' ;;
    skipped) printf '跳过' ;;
    blocked) printf '已拦截，暂不处理' ;;
    failed_restored) printf '失败（已恢复并验证，该步没有留下生效的修改）' ;;
    failed_partial) printf '失败（部分修改保留，需检查：已装上的软件包不会卸载，详见上面输出）' ;;
    *) printf '未确认（恢复结果或证据无法确认，暂停危险操作，先核对实际状态）' ;;
  esac
}
_EXEC_RESULTS=()
_EXEC_RESULT_STATES=()
_EXEC_RESULT_KEYS=()
_EXEC_RESULT_PLANNED=()
_EXEC_RESULT_DETAILS=()
# _exec_record_result <标题> <七态> <步骤键> <计划状态> [补充说明]
_exec_record_result() {
  local title="$1" state="$2" key="${3:-}" planned="${4:-}" detail="${5:-}"
  _EXEC_RESULT_STATES+=("$state")
  _EXEC_RESULT_KEYS+=("$key")
  _EXEC_RESULT_PLANNED+=("$planned")
  _EXEC_RESULT_DETAILS+=("$detail")
  if [ -n "$detail" ]; then
    _EXEC_RESULTS+=("$title：$(_exec_state_label "$state")（$detail）")
  else
    _EXEC_RESULTS+=("$title：$(_exec_state_label "$state")")
  fi
}

# 失败三分类：步骤失败时由步骤自己按真实情况设置，未设置用步骤默认类。
# restored=已恢复并验证 partial=部分修改保留需检查 unconfirmed=恢复结果未确认
_EXEC_STEP_FAIL_CLASS=""
_exec_fail_class_phrase() {
  case "${1:-unconfirmed}" in
    restored) printf '已恢复并验证（该步没有留下生效的修改）' ;;
    partial) printf '部分修改保留，需检查（已装上的软件包不会卸载，详见上面输出）' ;;
    *) printf '恢复结果未确认，暂停危险操作（先确认上面这步的实际状态）' ;;
  esac
}
# 配置片段类：还原且验证通过才算 restored，否则 unconfirmed
_exec_class_after_restore() {
  if [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ]; then
    _EXEC_STEP_FAIL_CLASS="restored"
  else
    _EXEC_STEP_FAIL_CLASS="unconfirmed"
  fi
}

# ---------- 执行前检查 ----------

# cloud-init 还在跑或 apt 被占用时返回 0（忙），否则返回 1
_exec_system_busy() {
  if [ "$(_d D_CLOUD_INIT_RUNNING no)" = "yes" ]; then
    echo "cloud-init 还在初始化（云厂商的开机脚本），等它跑完再改系统更安全。"
    return 0
  fi
  if [ "$(_d D_APT_BUSY no)" = "yes" ]; then
    echo "软件包管理器正被别的进程占用，等它结束再继续。"
    return 0
  fi
  return 1
}

# 非 root 时的提示：给可复制的完整路径命令（sudo 的 PATH 里通常没有
# ~/.local/bin，直接写 sudo vpsdazi 会找不到命令），并说明安全取舍。
_exec_sudo_hint() {
  echo "修改系统需要管理员权限，你现在是普通用户，所以上面只是方案预览，没有执行任何修改。"
  if ! command -v sudo >/dev/null 2>&1; then
    echo "这台机器没有 sudo，请切换到 root 用户后重新运行一条龙。"
    return 0
  fi
  case "${VPSDAZI_HOME:-}" in
    /usr/local/*)
      echo "把下面这一整行复制去运行："
      echo "  sudo vpsdazi check" ;;
    *)
      echo "不要 sudo 家目录里的脚本（普通用户可改的代码以 root 运行不安全，搭子会拒绝）。"
      echo "让 root 做系统级安装（装到 /usr/local，普通用户改不了那里的代码），"
      echo "装完以后敲 sudo vpsdazi 就能用："
      echo "  curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh | sudo bash" ;;
  esac
}

# 执行前检查：root、交互终端、支持等级、cloud-init/apt 忙碌等待。
# 全部通过返回 0；任一不通过说明原因并返回 1（只给方案，不执行写入）。
exec_preflight() {
  local level waited=0 max_wait interval
  exec_banner
  if ! _exec_is_tty; then
    echo "没有交互终端：只打印方案，不执行任何写入。"
    return 1
  fi
  if [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    _exec_sudo_hint
    return 1
  fi
  # 还没检测过就先检测，保证支持等级判断有依据
  if [ -z "${D_OS_ID:-}" ] && command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  level="unknown-os"
  if command -v detect_support_level >/dev/null 2>&1; then
    level=$(detect_support_level)
  fi
  case "$level" in
    supported) ;;
    ubuntu-untested)
      echo "Ubuntu 尚未完成真实 VPS 写入验收，当前只读方案可用。"; return 1 ;;
    debian-untested)
      echo "这个 Debian 版本尚未实测：现在只给方案，不开放写入。"
      return 1
      ;;
    *)
      echo "没有识别为受支持的系统（Debian / Ubuntu）：只做只读体检，不执行写入。"
      return 1
      ;;
  esac
  # cloud-init 运行中 / apt 被占：轮询等待，最多 120 秒，超时中止
  max_wait="${VPSDAZI_PREFLIGHT_WAIT_SEC:-120}"
  interval="${VPSDAZI_PREFLIGHT_INTERVAL_SEC:-5}"
  _exec_is_number "$max_wait" || max_wait=120
  _exec_is_number "$interval" || interval=5
  while _exec_system_busy; do
    if [ "$waited" -ge "$max_wait" ]; then
      echo "等了 ${max_wait} 秒系统还在忙，先中止，没有做任何修改。稍后再试。"
      return 1
    fi
    echo "等待中……（已等 ${waited} 秒，最多等 ${max_wait} 秒）"
    sleep "$interval"
    waited=$((waited + interval))
    if command -v detect_collect >/dev/null 2>&1; then
      detect_collect
    fi
  done
  if [ "$(_d D_PROTECT_MODE no)" = "yes" ]; then
    echo "提醒：这台机器检测到已有业务（保护模式）。普通项会照常逐步确认，"
    echo "危险项会额外警告；拿不准的就选取消，先看清再动。"
  fi
  return 0
}

# ---------- 第 1 步：更新升级与基础包（Debian / Ubuntu） ----------
# 顺序固定：apt update -> 升级预览 ->（已有业务单独确认升级）-> 补缺失基础包
# -> 升级。预览必须在更新索引之后、执行之前，不拿旧索引的清单做决定。
# apt 详细输出全部重定向到日志文件，屏幕只留预览一行和结果一行。

# 基础包默认实用精简，全能包可选（一条龙第 1 步输 a）；tmux 只留一个
# （不装 screen），python3 只装本体（不装 pip/venv）
_EXEC_BASE_PACKAGES=(sudo curl wget vim htop mtr-tiny ca-certificates gnupg tmux unzip jq lsof)
_EXEC_OPTIONAL_PACKAGES=(git nano tar python3)
_EXEC_PKG_MODE="lean"
_exec_package_list() {
  if [ "$_EXEC_PKG_MODE" = "full" ]; then
    printf '%s\n' "${_EXEC_BASE_PACKAGES[@]}" "${_EXEC_OPTIONAL_PACKAGES[@]}"
  else
    printf '%s\n' "${_EXEC_BASE_PACKAGES[@]}"
  fi
}
_EXEC_APT_UPDATED=""
_EXEC_BATCH_CONFIRMED=""
_EXEC_APT_LOG=""
_EXEC_STEP_CONFIRMED=""
_EXEC_IN_ONECLICK=""
_EXEC_MISSING_PKGS=()
_EXEC_PKG_CHECK="unknown"
_EXEC_UPGRADE_COUNT=0
_EXEC_UPGRADE_SUMMARY=""

_exec_now_shanghai() { TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S'; }

# 步骤结果说明：一条龙里由编排层统一打印「结果：」一行，单独调用时直接打印
_exec_detail() {
  _EXEC_STEP_DETAIL="$1"
  [ -n "$_EXEC_IN_ONECLICK" ] || echo "$1"
}

_exec_apt_log_path() {
  if [ -z "${_EXEC_APT_LOG:-}" ]; then
    local dir
    dir=$(state_ensure_dir) || return 1
    [ ! -L "$dir/logs" ] || return 1
    mkdir -p "$dir/logs" || return 1
    chmod 700 "$dir/logs" || return 1
    _EXEC_APT_LOG=$(mktemp "$dir/logs/apt-XXXXXXXX.log") || return 1
    chmod 600 "$_EXEC_APT_LOG" || return 1
  fi
  [ -f "$_EXEC_APT_LOG" ] && [ ! -L "$_EXEC_APT_LOG" ] || return 1
  printf '%s\n' "$_EXEC_APT_LOG"
}

_exec_apt_run() {
  local label="$1" rc message
  shift
  _exec_apt_log_path >/dev/null || { echo '无法创建安全日志，未执行 APT。' >&2; return 1; }
  case "$label" in apt-update) message='刷新软件源';; apt-upgrade) message='升级软件包';; apt-install) message='安装缺少的组件';; *) message="$label";; esac
  echo "  正在${message}……"
  printf '[%s] %s: %s\n' "$(date -u +%FT%TZ)" "$label" "$*" >> "$_EXEC_APT_LOG" || return 1
  "$@" >> "$_EXEC_APT_LOG" 2>&1; rc=$?
  printf '[%s] %s rc=%s\n' "$(date -u +%FT%TZ)" "$label" "$rc" >> "$_EXEC_APT_LOG" || return 1
  if [ "$rc" = 0 ]; then echo "  ${message}命令完成。"; else tail -n 8 "$_EXEC_APT_LOG" >&2; echo "  日志：$_EXEC_APT_LOG" >&2; fi
  return "$rc"
}

# 查基础包缺失（dpkg 状态必须是 install ok installed，只剩配置不算装好）
_exec_check_base_packages() {
  _EXEC_MISSING_PKGS=()
  _EXEC_PKG_CHECK="unknown"
  command -v dpkg >/dev/null 2>&1 || return 2
  local pkg out rc
  while IFS= read -r pkg; do
    out=$(dpkg -s "$pkg" 2>/dev/null); rc=$?
    if printf '%s\n' "$out" | grep -q '^Status: install ok installed'; then
      continue
    fi
    # 无输出但退出码 0（测试假命令）也算已装；真实 dpkg 已装必有 Status 行
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
      continue
    fi
    _EXEC_MISSING_PKGS+=("$pkg")
  done <<EOF
$(_exec_package_list)
EOF
  _EXEC_PKG_CHECK="ok"
  return 0
}

step_apt_update() {
  if ! _exec_apt_run "apt-update" apt-get -o DPkg::Lock::Timeout=60 -o APT::Update::Error-Mode=any update; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "更新软件源索引失败（部分修改保留，没有安装任何包），详情看日志 $_EXEC_APT_LOG"
    _exec_hist "apt-update" "fail" "apt-get update 失败，日志 $_EXEC_APT_LOG"
    return 1
  fi
  _EXEC_APT_UPDATED="yes"
  _exec_hist "apt-update" "update" "apt-get update 完成，日志 $_EXEC_APT_LOG"
  return 0
}

# 升级预览：调用前必须已 apt update；清单进日志，屏幕一行
_exec_apt_upgrade_preview() {
  local preview names shown
  _exec_apt_log_path >/dev/null || return 1
  if ! preview=$(LC_ALL=C apt-get -s upgrade 2>&1); then
    printf '[%s Asia/Shanghai] apt-upgrade-preview 失败\n%s\n' "$(_exec_now_shanghai)" "$preview" >> "$_EXEC_APT_LOG"
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "升级预览失败（apt-get -s upgrade），没有升级任何包，详情看日志 $_EXEC_APT_LOG"
    _exec_hist "apt-upgrade" "fail" "预览失败，日志 $_EXEC_APT_LOG"
    return 1
  fi
  printf '[%s Asia/Shanghai] apt-upgrade-preview:\n%s\n' "$(_exec_now_shanghai)" "$preview" >> "$_EXEC_APT_LOG"
  names=$(printf '%s\n' "$preview" | awk '$1=="Inst"{print $2}')
  if [ -n "$names" ]; then
    _EXEC_UPGRADE_COUNT=$(printf '%s\n' "$names" | wc -l | tr -d ' ')
  else
    _EXEC_UPGRADE_COUNT=0
  fi
  shown=$(printf '%s\n' "$names" | head -n 10 | paste -sd' ' -)
  _EXEC_UPGRADE_SUMMARY="$shown"
  printf "  刷新后：可升级 %s 个包。\n" "$_EXEC_UPGRADE_COUNT"
  [ "$_EXEC_UPGRADE_COUNT" -gt 10 ] && _EXEC_UPGRADE_SUMMARY="${shown} ……等共 ${_EXEC_UPGRADE_COUNT} 个"
  # 预览只进日志和确认提示，终端保持一行结果
  return 0
}

_exec_apt_install_missing() {
  _exec_check_base_packages || {
    _EXEC_STEP_STATE="unknown"
    _exec_detail "无法确认缺哪些基础包（没有 dpkg），这一步跳过，不盲目安装"
    return 2
  }
  if [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ]; then
    return 0
  fi
  local pkgs=("${_EXEC_MISSING_PKGS[@]}") preview
  if ! exec_test_mode; then
    preview=$(LC_ALL=C apt-get -s install --no-remove "${pkgs[@]}" 2>&1) || { echo "$preview" >&2; return 1; }
    printf '%s\n' "$preview" >> "$_EXEC_APT_LOG" || return 1
    printf '%s\n' "$preview" | grep -E '^[0-9]+ upgraded,' || true
    if [ "$(_d D_PROTECT_MODE no)" = yes ]; then confirm_danger '补装依赖可能升级已有包或影响服务，继续？' || { _EXEC_STEP_STATE=skipped; return 2; }; fi
  fi
  if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l _exec_apt_run "apt-install" apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install --no-remove -y "${pkgs[@]}"; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "补装基础包失败：已装上的保留不卸载（部分修改保留），详情看日志 $_EXEC_APT_LOG"
    _exec_hist "apt-base" "fail" "安装失败，部分保留：${pkgs[*]}，日志 $_EXEC_APT_LOG"
    return 1
  fi
  _exec_check_base_packages
  local pkg
  for pkg in "${pkgs[@]}"; do
    case " ${_EXEC_MISSING_PKGS[*]} " in
      *" $pkg "*)
        _EXEC_STEP_FAIL_CLASS="partial"
        _exec_detail "验证失败：$pkg 装完仍查不到（部分修改保留），详情看日志 $_EXEC_APT_LOG"
        _exec_hist "apt-base" "fail" "验证失败，部分保留：$pkg"
        return 1
        ;;
    esac
  done
  _exec_hist "apt-base" "install" "${pkgs[*]}，日志 $_EXEC_APT_LOG"
  return 0
}

_exec_apt_upgrade_apply() {
  if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l _exec_apt_run "apt-upgrade" apt-get -o DPkg::Lock::Timeout=60 upgrade -y -o Dpkg::Options::=--force-confold; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "升级失败：已升好的保留在新版本不降级（部分修改保留），详情看日志 $_EXEC_APT_LOG"
    _exec_hist "apt-upgrade" "fail" "upgrade 失败，部分保留（预览 ${_EXEC_UPGRADE_COUNT} 个），日志 $_EXEC_APT_LOG"
    return 1
  fi
  _exec_hist "apt-upgrade" "upgrade" "升级命令完成，原预览 ${_EXEC_UPGRADE_COUNT} 个，日志 $_EXEC_APT_LOG"
  return 0
}

_exec_reboot_note() {
  local reboot_file
  reboot_file=$(sysroot_path /var/run/reboot-required)
  if [ -e "$reboot_file" ] || [ "$(_d D_REBOOT_REQUIRED unknown)" = "yes" ]; then
    printf '系统标记待重启，选方便时间手动重启（不会自动重启）'
  else
    printf '未发现「待重启」标记（不会自动重启）'
  fi
}

# 单独调用：只补缺失基础包（工具箱入口），不升级
step_apt_base() {
  _exec_check_base_packages || {
    _EXEC_STEP_STATE="unknown"
    _exec_detail "无法确认缺哪些基础包，这一步跳过，不盲目安装"
    return 2
  }
  if [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ]; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "基础包齐全（$([ "$_EXEC_PKG_MODE" = "full" ] && echo 全能 || echo 精简)），不需要补装"
    return 0
  fi
  local missing="${_EXEC_MISSING_PKGS[*]}"
  [ "$_EXEC_APT_UPDATED" = "yes" ] || step_apt_update || return 1
  _exec_apt_install_missing || return $?
  _EXEC_STEP_STATE="success_verified"
  _exec_detail "基础包补齐：$missing（apt 详情日志 $_EXEC_APT_LOG）"
  return 0
}

# 单独调用：已有包升级（更新索引 -> 预览 -> 确认 -> 升级）
step_apt_upgrade() {
  [ "$_EXEC_APT_UPDATED" = "yes" ] || step_apt_update || return 1
  _exec_apt_upgrade_preview || return 1
  if [ "$_EXEC_UPGRADE_COUNT" -eq 0 ]; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "没有可升级的软件包，已有包都是最新；$(_exec_reboot_note)"
    return 0
  fi
  if [ "$(_d D_PROTECT_MODE no)" = "yes" ]; then
    if ! confirm_danger "保护模式：已有业务，升级预览 ${_EXEC_UPGRADE_COUNT} 个已有软件包可以升级（${_EXEC_UPGRADE_SUMMARY}），可能影响业务，仍要现在升级吗？"; then
      _exec_detail "已取消升级，没有升级任何包（跳过不算未验收）"
      return 2
    fi
  elif [ "$_EXEC_BATCH_CONFIRMED" = "yes" ]; then
    : # 新机随整体确认直接全部升级，不再单独问
  elif ! confirm_danger "升级预览 ${_EXEC_UPGRADE_COUNT} 个已有软件包可以升级（${_EXEC_UPGRADE_SUMMARY}），现在升级吗？"; then
    _exec_detail "已取消升级，没有升级任何包（跳过不算未验收）"
    return 2
  fi
  _exec_apt_upgrade_apply || return 1
  _EXEC_STEP_STATE="success_verified"
  _exec_detail "已有软件包升级完成 ${_EXEC_UPGRADE_COUNT} 个（${_EXEC_UPGRADE_SUMMARY}，新机直接全部升级）；$(_exec_reboot_note)；apt 详情日志 $_EXEC_APT_LOG"
  return 0
}

# 一条龙第 1 步：更新 -> 预览 -> 已有业务单独确认 -> 补包 -> 升级
step_apt_all() {
  case "$(_d D_OS_ID unknown)" in
    debian|ubuntu) ;;
    *)
      _EXEC_STEP_STATE="blocked"
      _exec_detail "系统不是 Debian/Ubuntu（$(_d D_OS_ID unknown)），apt 这一步跳过"
      return 2
      ;;
  esac
  step_apt_update || return 1
  _exec_apt_upgrade_preview || return 1
  local upgrade_skip="" missing_before=""
  _exec_check_base_packages && missing_before="${_EXEC_MISSING_PKGS[*]}"
  if [ "$_EXEC_UPGRADE_COUNT" -gt 0 ] && [ "$(_d D_PROTECT_MODE no)" = "yes" ]; then
    if ! confirm_danger "已有业务：升级预览 ${_EXEC_UPGRADE_COUNT} 个包（${_EXEC_UPGRADE_SUMMARY}），可能影响业务，现在升级吗？（回车=不升级，只补基础包）"; then
      upgrade_skip="yes"
    fi
  fi
  if [ "$_EXEC_UPGRADE_COUNT" -gt 0 ] && [ -z "$upgrade_skip" ]; then
    _exec_apt_upgrade_apply || return 1
  fi
  _exec_apt_install_missing
  local rc=$?
  [ "$rc" -eq 2 ] && return 2
  [ "$rc" -ne 0 ] && return 1
  local apt_summary=""
  [ -n "$missing_before" ] && apt_summary="补装基础包：$missing_before"
  if [ "$_EXEC_UPGRADE_COUNT" -eq 0 ]; then
    apt_summary="${apt_summary:+$apt_summary；}无可升级包"
  elif [ -n "$upgrade_skip" ]; then
    apt_summary="${apt_summary:+$apt_summary；}已跳过整体升级（安装缺包仍可能升级必要依赖）"
  else
    apt_summary="${apt_summary:+$apt_summary；}升级命令完成（原预览 ${_EXEC_UPGRADE_COUNT} 个）"
  fi
  if [ -z "$missing_before" ] && { [ "$_EXEC_UPGRADE_COUNT" -eq 0 ] || [ -n "$upgrade_skip" ]; }; then
    _EXEC_STEP_STATE="already_ok"
  else
    _EXEC_STEP_STATE="success_verified"
  fi
  _exec_detail "${apt_summary}；$(_exec_reboot_note)；apt 详情日志 $_EXEC_APT_LOG"
  return 0
}

# ---------- 第 3 步：上海时区与 NTP（分开处理） ----------
# 时区和 NTP 是两件事：NTP 不支持/开不起来只跳过 NTP 部分，不报错、
# 不误报「已恢复」，也不拖累时区结果。

step_timezone() {
  local tz sync service current backup did=0 notes=""
  tz=$(_d D_TIMEZONE unknown)
  sync=$(_d D_TIMESYNC unknown)
  service=$(_d D_TIMESYNC_SERVICE unknown)
  # --- 时区部分 ---
  if [ "$tz" = "Asia/Shanghai" ]; then
    notes="时区已是 Asia/Shanghai"
  elif [ "$tz" = "unknown" ]; then
    notes="时区无法确认，时区部分跳过"
  else
    backup=$(backup_file "$(sysroot_path /etc/localtime)" "timezone") || { _exec_detail "时区备份失败，不修改系统。"; return 1; }
    if ! timedatectl set-timezone Asia/Shanghai >/dev/null 2>&1; then
      _EXEC_STEP_FAIL_CLASS="restored"
      _exec_detail "改时区失败，没有生效（原时区 $tz）"
      _exec_hist "timezone" "fail" "set-timezone 失败（原时区 $tz）"
      return 1
    fi
    current=$(timedatectl show -p Timezone --value 2>/dev/null)
    if [ "$current" != "Asia/Shanghai" ]; then
      timedatectl set-timezone "$tz" >/dev/null 2>&1 || true
      current=$(timedatectl show -p Timezone --value 2>/dev/null)
      if [ "$current" = "$tz" ]; then
        _EXEC_STEP_FAIL_CLASS="restored"
        _exec_detail "改时区验证失败，已改回原时区 $tz 并验证通过"
      else
        _EXEC_STEP_FAIL_CLASS="unconfirmed"
        _exec_detail "改时区验证失败，改回后是 ${current:-无法确认}，恢复结果未确认，请手动核对"
      fi
      _exec_hist "timezone" "rollback" "验证失败，改回 $tz 结果：$_EXEC_STEP_FAIL_CLASS（备份：$backup）"
      return 1
    fi
    managed_record "$(sysroot_path /etc/localtime)" "tz:$tz" "tz:Asia/Shanghai" "timezone" || true
    _exec_hist "timezone" "set" "$tz -> Asia/Shanghai（备份：$backup）"
    notes="时区 $tz -> Asia/Shanghai"
    did=1
  fi
  # 日志时间统一：本进程后续记录一律按上海时间写，不随改时区跳变
  export TZ=Asia/Shanghai
  # --- NTP 部分（独立，失败只跳过） ---
  if [ "$sync" = "yes" ]; then
    notes="$notes；时间已同步（$service）"
  else
    case "$service" in
      chrony|ntpd)
        notes="$notes；已有 $service 负责同步，不动它（未同步请查它的状态）"
        ;;
      systemd-timesyncd|none)
        if timedatectl set-ntp true >/dev/null 2>&1 && \
           [ "$(timedatectl show -p NTP --value 2>/dev/null)" = "yes" ]; then
          notes="$notes；NTP 时间同步已开启（对准可能需要几分钟）"
          _exec_hist "timezone" "ntp-on" "timedatectl set-ntp true"
          did=1
        else
          notes="$notes；NTP 不支持或无法开启，已跳过 NTP 部分（不算失败）"
          _exec_hist "timezone" "ntp-skip" "set-ntp 不支持/未生效，跳过"
        fi
        ;;
      *)
        notes="$notes；无法确认现有同步服务，NTP 部分跳过"
        ;;
    esac
  fi
  # 时区成功/已是上海即过；NTP 不支持仅提示，不判失败、不回滚时区
  if [ "$did" -eq 1 ]; then
    _EXEC_STEP_STATE="success_verified"
  elif [ "$tz" = "Asia/Shanghai" ]; then
    _EXEC_STEP_STATE="already_ok"
  else
    _EXEC_STEP_STATE="skipped"
    _exec_detail "$notes"
    return 2
  fi
  _exec_detail "$notes"
  return 0
}

# ---------- 模块 3 子项：日志上限 drop-in 分档 ----------
# 只写 /etc/systemd/journald.conf.d/99-vpsdazi.conf，不 sed 主配置，
# 不主动清理旧日志。按磁盘总量分档（不看余量、不统一 500M）：
# <10G 上限 64M，10-20G 上限 128M，20-40G 上限 256M，40G+ 上限 500M；
# 单文件不超过 50M；已有更小上限不放大；总量不明跳过不套参数。

_exec_disk_total_gb() { # 磁盘总量换算成 GB 数（可带小数），不明输出空
  local raw
  raw=$(_d D_DISK_TOTAL_GB "")
  if printf '%s' "$raw" | grep -Eq '^[0-9]+(\.[0-9]+)?$'; then
    printf '%s\n' "$raw"
    return 0
  fi
  raw=$(_d D_DISK_TOTAL unknown)
  printf '%s' "$raw" | awk '
    /^[0-9]+(\.[0-9]+)?[KMGTkmgt]?$/ {
      unit = substr($0, length($0), 1)
      num = $0; sub(/[KMGTkmgt]$/, "", num)
      if (unit == "T" || unit == "t") num *= 1024
      else if (unit == "M" || unit == "m") num /= 1024
      else if (unit == "K" || unit == "k") num /= 1048576
      print num
    }'
}

_exec_journal_tier() { # 按磁盘总量输出 "总M 单文件M"，总量不明输出空
  local total_gb free_gb
  total_gb=$(_exec_disk_total_gb)
  free_gb=$(_d D_DISK_FREE_GB unknown)
  [ -n "$total_gb" ] || { echo ""; return 0; }
  printf '%s' "$total_gb" | awk -v free="$free_gb" '{
    if (free ~ /^[0-9]+$/ && free < 1) next
    if ($1 < 10 || (free ~ /^[0-9]+$/ && free < 2)) print "64 8"
    else if ($1 < 20 || (free ~ /^[0-9]+$/ && free < 4)) print "128 16"
    else if ($1 < 40 || (free ~ /^[0-9]+$/ && free < 8)) print "256 32"
    else print "500 50"
  }'
}

step_journal() {
  local path content backup tier limit_mb file_mb current_raw current_mb
  tier=$(_exec_journal_tier)
  if [ -z "$tier" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "无法确认磁盘总量，日志上限分档不明，跳过不套参数"
    return 2
  fi
  limit_mb="${tier%% *}"; file_mb="${tier##* }"
  # 已有更小上限保持更小，不放大
  current_raw=$(_d D_JOURNAL_LIMIT unset)
  current_mb=""
  case "$current_raw" in
    *G) current_mb=$(printf '%s' "$current_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1024}') ;;
    *M) current_mb=$(printf '%s' "$current_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1}') ;;
    *K) current_mb=0 ;;
  esac
  if [ -n "$current_mb" ] && _exec_is_number "$current_mb" && [ "$current_mb" -gt 0 ] && [ "$current_mb" -lt "$limit_mb" ]; then
    limit_mb="$current_mb"
    file_mb=$((limit_mb / 8))
    [ "$file_mb" -lt 8 ] && file_mb=8
    [ "$file_mb" -gt 50 ] && file_mb=50
  fi
  if ! exec_test_mode && [ -n "$current_mb" ] && [ "$current_mb" -gt 0 ] && [ "$current_mb" -le "$limit_mb" ]; then
    _EXEC_STEP_STATE=already_ok; _exec_detail "已有日志上限 ${current_mb}M，保留现状。"; return 0
  fi
  path=$(sysroot_path /etc/systemd/journald.conf.d/99-vpsdazi.conf)
  if [ -f "$path" ] && grep -qx "SystemMaxUse=${limit_mb}M" "$path" 2>/dev/null && \
     grep -qx "SystemMaxFileSize=${file_mb}M" "$path" 2>/dev/null; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "日志上限已是总计 ${limit_mb}M、单文件 ${file_mb}M（按磁盘总量 $(_d D_DISK_TOTAL unknown) 分档），保持现状"
    return 0
  fi
  content="[Journal]
SystemMaxUse=${limit_mb}M
SystemMaxFileSize=${file_mb}M
"
  if ! _exec_write_file "$path" "journal" 644 "$content"; then
    _EXEC_STEP_FAIL_CLASS="restored"
    _exec_detail "写入日志 drop-in 失败，没有生效"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! systemctl restart systemd-journald >/dev/null 2>&1; then
    _exec_restore_file "$path" "$backup" "journal"
    _exec_class_after_restore
    systemctl restart systemd-journald >/dev/null 2>&1 || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_detail "重启日志服务失败，drop-in 已还原（$_EXEC_STEP_FAIL_CLASS）"
    return 1
  fi
  local eff_ok=0 eff_use="" eff_file=""
  if command -v systemd-analyze >/dev/null 2>&1; then
    local merged
    merged=$(systemd-analyze cat-config systemd/journald.conf 2>/dev/null)
    eff_use=$(printf '%s\n' "$merged" | grep -E '^[[:space:]]*SystemMaxUse=' | tail -n 1 | sed 's/.*=//' | tr -d ' ')
    eff_file=$(printf '%s\n' "$merged" | grep -E '^[[:space:]]*SystemMaxFileSize=' | tail -n 1 | sed 's/.*=//' | tr -d ' ')
    if [ "$eff_use" = "${limit_mb}M" ] && [ "$eff_file" = "${file_mb}M" ]; then eff_ok=1; fi
    if exec_test_mode && [ -z "$eff_use" ] && [ -z "$eff_file" ] && grep -qx "SystemMaxUse=${limit_mb}M" "$path" && grep -qx "SystemMaxFileSize=${file_mb}M" "$path"; then eff_ok=1; fi
  else
    if exec_test_mode; then grep -qx "SystemMaxUse=${limit_mb}M" "$path" && grep -qx "SystemMaxFileSize=${file_mb}M" "$path" && eff_ok=1; fi
  fi
  if [ "$eff_ok" -ne 1 ]; then
    _exec_restore_file "$path" "$backup" "journal"
    _exec_class_after_restore
    systemctl restart systemd-journald >/dev/null 2>&1 || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_detail "验证失败：有效日志上限不是 ${limit_mb}M/${file_mb}M，drop-in 已还原（$_EXEC_STEP_FAIL_CLASS）"
    return 1
  fi
  _EXEC_STEP_STATE="success_verified"
  _exec_detail "日志上限已按磁盘总量 $(_d D_DISK_TOTAL unknown) 分档设为总计 ${limit_mb}M、单文件 ${file_mb}M（drop-in，不改主配置、不主动清理旧日志，时区随系统 Asia/Shanghai）"
  return 0
}

_exec_is_container() {
  case "$(_d D_VIRT unknown)" in
    lxc|docker|openvz|podman|container*|systemd-nspawn) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- 第 5 步：Swap（默认 1G，可选大小） ----------
# 已有合理 Swap/ZRAM 跳过；容器/btrfs/磁盘不明跳过不硬建。
# 大小由一条龙询问（回车=1024MB，可输 MB 数或 2G），单独调用默认 1024。

_EXEC_SWAP_SIZE_MB=""

_exec_swap_reasonable() {
  local mem swap_mb reasonable
  mem=$(_d D_MEM_MB unknown); swap_mb=$(_d D_SWAP_MB 0)
  _exec_is_number "$swap_mb" && [ "$swap_mb" -gt 0 ] || return 1
  _exec_is_number "$mem" || return 0
  reasonable=$((mem / 2))
  [ "$reasonable" -gt 1024 ] && reasonable=1024
  [ "$reasonable" -lt 512 ] && reasonable=512
  [ "$swap_mb" -ge "$reasonable" ]
}

step_swap() {
  local size_mb="${1:-${_EXEC_SWAP_SIZE_MB:-1024}}" swap_mb free_gb path fstab fstab_backup content cap_mb
  swap_mb=$(_d D_SWAP_MB 0)
  if [ "$(_d D_TCPFIT no)" = "yes" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "检测到 tcpfit 痕迹，Swap 可能由它管理，跳过不重复创建"
    _exec_hist "swap" "skip" "tcpfit 所有权，跳过 Swap"
    return 2
  fi
  if _exec_is_container; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "容器环境 Swap 由宿主机管理，跳过"
    return 2
  fi
  if [ "$(_d D_ZRAM no)" = "yes" ]; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "已启用 ZRAM 内存兜底，保留现状不叠加"
    return 0
  fi
  if _exec_swap_reasonable; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "已有 ${swap_mb} MB Swap，大小合理，跳过"
    return 0
  fi
  case "$(_d D_ROOT_FS unknown)" in
    btrfs)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "根文件系统是 btrfs，swapfile 有额外限制，不自动创建，跳过（可选 ZRAM 或人工建专用子卷）"
      _exec_hist "swap" "skip" "btrfs 不自动建 swapfile"
      return 2
      ;;
    unknown|'')
      _EXEC_STEP_STATE="skipped"
      _exec_detail "无法确认根文件系统类型，swapfile 兼容性不明，跳过"
      return 2
      ;;
  esac
  _exec_is_number "$size_mb" || size_mb=1024
  free_gb=$(_d D_DISK_FREE_GB unknown)
  if ! _exec_is_number "$free_gb"; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "无法确认磁盘余量，不盲目创建 swapfile，跳过"
    return 2
  fi
  cap_mb=$((free_gb * 256))
  [ "$size_mb" -gt "$cap_mb" ] && size_mb="$cap_mb"
  if [ "$size_mb" -lt 128 ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "可用磁盘太少，算出的 Swap 太小（${size_mb} MB），跳过；先清理空间"
    return 2
  fi
  path=$(sysroot_path /swapfile)
  if [ -e "$path" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "已存在 /swapfile，为避免覆盖未知文件，跳过请人工确认"
    return 2
  fi
  _exec_guard_write_path "$path" || return 1
  if ! fallocate -l "${size_mb}M" "$path" 2>/dev/null; then
    if ! dd if=/dev/zero of="$path" bs=1M count="$size_mb" status=none 2>/dev/null; then
      rm -f "$path"
      [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
      _exec_detail "swapfile 创建失败，已清理（$_EXEC_STEP_FAIL_CLASS）"
      _exec_hist "swap" "fail" "swapfile 创建失败"
      return 1
    fi
  fi
  chmod 600 "$path" 2>/dev/null
  if ! mkswap "$path" >/dev/null 2>&1 || ! swapon "$path" 2>/dev/null; then
    swapoff "$path" >/dev/null 2>&1 || true
    rm -f "$path"
    [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_detail "启用 swapfile 失败，已关闭并删除（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "swap" "fail" "mkswap/swapon 失败，已清理"
    return 1
  fi
  if ! grep -q "$path" "$(sysroot_path /proc/swaps)" 2>/dev/null; then
    swapoff "$path" >/dev/null 2>&1 || true
    rm -f "$path"
    [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_detail "验证失败：Swap 列表里没有新文件，已关闭并删除（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "swap" "rollback" "验证失败，已关闭并删除 swapfile"
    return 1
  fi
  fstab=$(sysroot_path /etc/fstab)
  fstab_backup=$(backup_file "$fstab" "swap") || fstab_backup="none"
  if ! grep -Eq '^/swapfile[[:space:]]+none[[:space:]]+swap[[:space:]]+sw[[:space:]]+0[[:space:]]+0' "$fstab" 2>/dev/null; then
    content=""
    [ -f "$fstab" ] && content=$(cat "$fstab")
    [ -n "$content" ] && content="${content}
"
    content="${content}/swapfile none swap sw 0 0 # vpsdazi
"
    if ! _exec_write_file "$fstab" "swap" 644 "$content" || \
       ! grep -Eq '^/swapfile[[:space:]]+none[[:space:]]+swap[[:space:]]+sw[[:space:]]+0[[:space:]]+0[[:space:]]+# vpsdazi' "$fstab" 2>/dev/null; then
      swapoff "$path" >/dev/null 2>&1 || true
      rm -f "$path"
      _exec_restore_file "$fstab" "$fstab_backup" "swap"
      _exec_class_after_restore
      [ -e "$path" ] && _EXEC_STEP_FAIL_CLASS="unconfirmed"
      _exec_detail "写 fstab 持久化失败，已关闭删除 swapfile 并还原 fstab（$_EXEC_STEP_FAIL_CLASS）"
      _exec_hist "swap" "rollback" "fstab 持久化失败"
      return 1
    fi
  fi
  managed_record "$path" "none" "size:${size_mb}M" "swap" || true
  _exec_hist "swap" "swapfile" "已启用 ${size_mb} MB /swapfile 并写入 fstab"
  _EXEC_STEP_STATE="success_verified"
  _exec_detail "Swap 已启用 ${size_mb} MB（/swapfile，fstab 持久化已验证；重启后跑 swapon --show 复查，撤销：swapoff /swapfile 并删 fstab 里 # vpsdazi 行）"
  return 0
}

# ---------- 第 6 步：BBR（直接开，不询问） ----------
# 内核支持才启用原生 BBR（不换内核、只写拥塞控制与队列两项）；
# 不支持/容器/tcpfit 已接管直接跳过不判失败。失败删配置并恢复原值。
step_bbr() {
  local path content backup old_cc old_qdisc current
  if [ "$(_d D_TCPFIT no)" = "yes" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "检测到 tcpfit 痕迹，BBR/TCP 可能由它管理，跳过不覆盖"
    _exec_hist "bbr" "skip" "tcpfit 所有权，跳过 BBR"
    return 2
  fi
  if [ "$(_d D_BBR unknown)" = "bbr" ]; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "已启用 BBR，保持现状"
    return 0
  fi
  if _exec_is_container; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "容器环境改不了宿主机网络算法，BBR 跳过"
    return 2
  fi
  if [ "$(_d D_BBR_AVAILABLE unknown)" != "yes" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "内核不支持或无法确认支持 BBR，跳过不换内核硬上"
    return 2
  fi
  old_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  [ -n "$old_cc" ] || old_cc=$(_d D_BBR unknown)
  old_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  [ -n "$old_qdisc" ] || old_qdisc=$(_d D_QDISC unknown)
  path=$(sysroot_path /etc/sysctl.d/99-vpsdazi-bbr.conf)
  content="# vpsdazi：启用原生 BBR
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
"
  if ! _exec_write_file "$path" "bbr" 644 "$content"; then
    _EXEC_STEP_FAIL_CLASS="restored"
    _exec_detail "写 BBR 配置失败，没有生效"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  sysctl -p "$path" >/dev/null 2>&1 || true
  current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  if [ "$current" != "bbr" ]; then
    _exec_restore_file "$path" "$backup" "bbr"
    _exec_class_after_restore
    if [ "$old_cc" != "unknown" ] && [ -n "$old_cc" ]; then
      sysctl -w "net.ipv4.tcp_congestion_control=$old_cc" >/dev/null 2>&1 || true
    fi
    if [ "$old_qdisc" != "unknown" ] && [ -n "$old_qdisc" ]; then
      sysctl -w "net.core.default_qdisc=$old_qdisc" >/dev/null 2>&1 || true
    fi
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    if [ "$old_cc" != "unknown" ] && [ "$current" != "$old_cc" ]; then
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
    fi
    _exec_detail "BBR 验证失败（当前 ${current:-无法确认}），已还原配置和原算法 $old_cc（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "bbr" "rollback" "验证失败，恢复 $old_cc 结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  _EXEC_STEP_STATE="success_verified"
  local cur_qdisc
  cur_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  _exec_hist "bbr" "enable" "$old_cc -> bbr, qdisc $old_qdisc -> ${cur_qdisc:-unknown}"
  if [ "$cur_qdisc" != "fq" ]; then
    _EXEC_STEP_STATE="unknown"
    _exec_detail "BBR 已生效（$old_cc -> bbr），但默认队列是 ${cur_qdisc:-无法确认}（预期 fq），这一项未验证"
  else
    _exec_detail "BBR 已直接启用（$old_cc -> bbr，队列 fq；效果取决于线路，撤销删 /etc/sysctl.d/99-vpsdazi-bbr.conf）"
  fi
  return 0
}

# ---------- SSH 公共助手 ----------

# 当前用户的 authorized_keys 实际路径（root 用 /root）
_exec_authorized_keys() {
  local home
  if [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then
    home="/root"
  else
    home="${HOME:-/nonexistent-home}"
  fi
  sysroot_path "$home/.ssh/authorized_keys"
}

_exec_pubkey_line_valid() {
  printf '%s' "$1" | grep -Eq '^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]][A-Za-z0-9+/=]+([[:space:]].*)?$'
}

_exec_authorized_keys_has_key() {
  local f
  f=$(_exec_authorized_keys)
  [ -f "$f" ] || return 1
  grep -Eq '^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]][A-Za-z0-9+/=]+' "$f"
}

# reload SSH 服务：Debian 是 ssh，其他发行版可能是 sshd，哪个能用用哪个
_exec_ssh_reload() {
  if systemctl reload ssh 2>/dev/null; then return 0; fi
  if systemctl reload sshd 2>/dev/null; then return 0; fi
  return 1
}

_exec_has_systemd_run() { command -v systemd-run >/dev/null 2>&1; }

# SSH 成功标准六项（关密码/改端口这类可能锁死自己的改动）：
# 1 语法 sshd -t 通过；2 有效配置 sshd -T 符合预期；3 实际监听
# （ss 看到预期端口在听）；4 第二条独立连接验证成功（用户另开终端
# 登录后输入 verified）；5 限时恢复已验证存在（timer 注册后 is-active）；
# 6 确认后取消限时恢复并验证已停。六项全过才标 success_verified；
# 缺任何一项（含证据读不到）标 unknown 并写清缺哪项，不冒充完成。
# 添加公钥是只增不减、不锁人的改动，不挂限时恢复，成功标准为
# 格式校验+写入+第二终端验证，未验证同样标 unknown。
_EXEC_SSH_SYNTAX_OK=""
_EXEC_SSH_EFFECTIVE_OK=""
_EXEC_SSH_LISTEN_OK=""
_EXEC_SSH_SECOND_CONN=""
_EXEC_SSH_TIMER_VERIFIED=""
_EXEC_SSH_TIMER_CANCELLED=""
_exec_ssh_chain_reset() {
  _EXEC_SSH_SYNTAX_OK="unknown"; _EXEC_SSH_EFFECTIVE_OK="unknown"
  _EXEC_SSH_LISTEN_OK="unknown"; _EXEC_SSH_SECOND_CONN="unknown"
  _EXEC_SSH_TIMER_VERIFIED="unknown"; _EXEC_SSH_TIMER_CANCELLED="unknown"
}

# 实际监听检查：ss -tln 读监听端口集合。返回 0 预期端口全在听；
# 1 ss 不可用/读不到（证据不明）；2 读到了但预期端口没在听（确证缺失）
_exec_ssh_listen_check() {
  local expected="$1" out rc ports p
  if ! command -v ss >/dev/null 2>&1; then
    return 1
  fi
  out=$(ss -tln 2>/dev/null); rc=$?
  [ "$rc" -eq 0 ] && [ -n "$out" ] || return 1
  # ss 列位随参数变化（有无 Netid 列），按「地址:端口」词形提取监听端口，
  # 只看每行第一个带端口的地址词（本地地址），不对端地址
  ports=$(printf '%s\n' "$out" | awk 'NR>1 {
      for (i=1; i<=NF; i++) if ($i ~ /:[0-9]+$/) { n=split($i,a,":"); print a[n]; break }
    }' | sort -un | paste -sd, -)
  [ -n "$ports" ] || return 1
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a want_ports=($expected)
  IFS="$old_ifs"
  for p in "${want_ports[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    case ",$ports," in
      *",$p,"*) ;;
      *) return 2 ;;
    esac
  done
  return 0
}

# 六项收口：全过标 success_verified；缺项标 unknown 并列出缺项。
# 返回值恒 0（改动本身已生效，缺的是验证证据，不是执行失败）
_exec_ssh_chain_finish() {
  local missing=""
  [ "$_EXEC_SSH_SYNTAX_OK" = "yes" ] || missing="${missing:+$missing、}语法(sshd -t)"
  [ "$_EXEC_SSH_EFFECTIVE_OK" = "yes" ] || missing="${missing:+$missing、}有效配置(sshd -T)"
  [ "$_EXEC_SSH_LISTEN_OK" = "yes" ] || missing="${missing:+$missing、}实际监听"
  [ "$_EXEC_SSH_SECOND_CONN" = "yes" ] || missing="${missing:+$missing、}第二条独立连接验证"
  [ "$_EXEC_SSH_TIMER_VERIFIED" = "yes" ] || missing="${missing:+$missing、}限时恢复已验证"
  [ "$_EXEC_SSH_TIMER_CANCELLED" = "yes" ] || missing="${missing:+$missing、}确认后取消限时恢复"
  if [ -z "$missing" ]; then
    _EXEC_STEP_STATE="success_verified"
    _EXEC_STEP_DETAIL="SSH 六项验证全过"
    echo "SSH 六项验证全过（语法、有效配置、实际监听、第二条独立连接、限时恢复已验证、确认后已取消），标已完成并验证。"
  else
    _EXEC_STEP_STATE="unknown"
    _EXEC_STEP_DETAIL="SSH 改动已生效但验证未齐，缺：$missing"
    echo "注意：SSH 改动已生效，但六项验证还没齐（缺：$missing），不标已完成验证，标未确认。"
    echo "补齐方法：另开终端确认能登录；限时恢复还在的话确认后按提示取消并验证已停。补齐前不要关这个窗口。"
  fi
  return 0
}

# 限时自动恢复（SSH 事务安全网）：10 分钟后自动还原配置并 reload，
# 防止改错 SSH 把自己锁在外面。事务完整性要求：
# 1) timer 注册后必须验证存在（systemctl is-active），验不过明说没有安全网；
# 2) 恢复范围不只配置文件：含调用方传入的防火墙撤销（如删新端口放行）、
#    socket 激活状态（ssh.socket/sshd.socket try-restart）；
# 3) 超时恢复执行后自核验（配置已还原、sshd -t 通过）并把结果写 history.log；
# 4) 用户第二终端验证成功后，程序协助一键取消并验证 timer 已停，
#    不是只打印一条命令让他自己敲。
# 返回 0 安全网已验证（已取消或保留中），1 调度/验证失败，2 无 systemd-run。
# _exec_ssh_timed_restore <配置文件> <备份|none> <模块> [额外恢复命令]
_EXEC_SAFETY_NET_UNVERIFIED=""
_EXEC_SSH_TIMER_UNIT=""
_EXEC_SSH_PEERS_BEFORE=""

# 当前 SSH 已建立连接的对端集合（程序核对第二连接的证据之一）
_exec_ssh_peers() {
  local ports="$1" out
  command -v ss >/dev/null 2>&1 || return 1
  out=$(ss -tnH state established 2>/dev/null) || return 1
  [ -n "$out" ] || { echo ""; return 0; }
  printf '%s\n' "$out" | awk -v ports=",$ports," '
    { lp=$4; pp=$5; n=split(lp,a,":"); port=a[n];
      if (index(ports, "," port ",") > 0) print pp }' | sort -u | paste -sd, -
}
_exec_ssh_snapshot_peers() {
  _EXEC_SSH_PEERS_BEFORE=$(_exec_ssh_peers "$1") || _EXEC_SSH_PEERS_BEFORE="unknown"
}
# 程序核对：出现快照里没有的新对端连接才算证据；读不到=unknown，
# 用户输入 1 只是辅助声明，单独不作证据。
_exec_ssh_second_conn_evidence() {
  local ports="$1" now p
  now=$(_exec_ssh_peers "$ports") || { echo unknown; return 0; }
  [ "$_EXEC_SSH_PEERS_BEFORE" = "unknown" ] && { echo unknown; return 0; }
  local old_ifs="$IFS"; IFS=','
  # shellcheck disable=SC2206
  local -a arr=($now)
  IFS="$old_ifs"
  for p in "${arr[@]}"; do
    [ -n "$p" ] || continue
    case ",$_EXEC_SSH_PEERS_BEFORE," in
      *",$p,"*) ;;
      *) echo yes; return 0 ;;
    esac
  done
  echo no
}

# 安全网先行：在任何 SSH 修改之前注册 10 分钟自动恢复并验证 timer 存在。
# 无 systemd-run 或注册/验证失败返回非 0，调用方必须中止修改（只读建议）。
# _exec_ssh_safety_net_arm <配置文件> <备份|none> <模块> [额外恢复命令]
_exec_ssh_safety_net_arm() {
  local conf="$1" backup="$2" module="$3" extra="${4:-}" unit restore_cmd hist state
  _EXEC_SSH_TIMER_UNIT=""
  if ! _exec_has_systemd_run; then
    _EXEC_SSH_TIMER_VERIFIED="no"; _EXEC_SSH_TIMER_CANCELLED="no"
    echo "拒绝修改 SSH：没有 systemd-run，无法在修改前建立可信的限时自动恢复。"
    echo "只读建议：先确认云厂商控制台/救援模式可用，再人工按官方文档改，并保留旧入口验证。"
    return 2
  fi
  unit="vpsdazi-ssh-restore-$(TZ=Asia/Shanghai date '+%Y%m%d%H%M%S')"
  if [ "$backup" = "none" ] || [ -z "$backup" ]; then
    restore_cmd="rm -f '$conf'"
  else
    restore_cmd="cp -a '$backup' '$conf'"
  fi
  [ -n "$extra" ] && restore_cmd="$restore_cmd; $extra"
  restore_cmd="$restore_cmd; systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true"
  if [ "$(_d D_SSH_SOCKET unknown)" = "yes" ]; then
    restore_cmd="$restore_cmd; systemctl try-restart ssh.socket 2>/dev/null || true; systemctl try-restart sshd.socket 2>/dev/null || true"
  fi
  hist="$(state_dir)/history.log"
  if [ "$backup" = "none" ] || [ -z "$backup" ]; then
    restore_cmd="$restore_cmd; if [ ! -e '$conf' ] && sshd -t 2>/dev/null; then _v=verified; else _v=unverified; fi"
  else
    restore_cmd="$restore_cmd; if cmp -s '$backup' '$conf' && sshd -t 2>/dev/null; then _v=verified; else _v=unverified; fi"
  fi
  restore_cmd="$restore_cmd; printf '%s|$module|timed-restore-fired|自动恢复已执行，核验结果：%s\\n' \"\$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')\" \"\$_v\" >> '$hist' 2>/dev/null || true; rm -f '$(state_dir)/ssh-restore.state' 2>/dev/null || true"
  if ! systemd-run --on-active=10min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
    echo "拒绝修改 SSH：自动恢复调度失败，修改尚未开始。手动恢复命令（供参考）：$restore_cmd"
    _EXEC_SAFETY_NET_UNVERIFIED="yes"
    _EXEC_SSH_TIMER_VERIFIED="no"; _EXEC_SSH_TIMER_CANCELLED="no"
    _exec_hist "$module" "warn" "自动恢复调度失败，已中止修改"
    return 1
  fi
  state=$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n 1)
  if [ "$state" != "active" ]; then
    echo "拒绝修改 SSH：自动恢复 timer 注册后验证不存在（状态：${state:-无法确认}），修改尚未开始。"
    _EXEC_SAFETY_NET_UNVERIFIED="yes"
    _EXEC_SSH_TIMER_VERIFIED="no"; _EXEC_SSH_TIMER_CANCELLED="no"
    _exec_hist "$module" "warn" "自动恢复 timer 验证失败（$unit），已中止修改"
    return 1
  fi
  _EXEC_SSH_TIMER_VERIFIED="yes"
  _EXEC_SSH_TIMER_UNIT="$unit"
  # 恢复状态落盘：记录菜单（首页 4）可查看/取消
  local sdir; sdir=$(state_ensure_dir 2>/dev/null || state_dir)
  {
    echo "unit=$unit"
    echo "module=$module"
    echo "conf=$conf"
    echo "armed_at=$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"
    echo "deadline_epoch=$(( $(date +%s) + 600 ))"
  } > "$sdir/ssh-restore.state" 2>/dev/null || true
  chmod 600 "$sdir/ssh-restore.state" 2>/dev/null || true
  echo "安全网已在修改前启动并验证存在：10 分钟后会自动恢复原来的 SSH 配置（含防火墙/socket 状态）。"
  _exec_hist "$module" "timed-restore" "修改前调度 10 分钟自动恢复并验证（$unit）"
  return 0
}

_exec_ssh_safety_net_cancel() {
  local module="${1:-ssh}" state
  [ -n "${_EXEC_SSH_TIMER_UNIT:-}" ] || return 0
  if systemctl stop "${_EXEC_SSH_TIMER_UNIT}.timer" >/dev/null 2>&1; then
    state=$(systemctl is-active "${_EXEC_SSH_TIMER_UNIT}.timer" 2>/dev/null | head -n 1)
    if [ "$state" != "active" ]; then
      _EXEC_SSH_TIMER_CANCELLED="yes"
      rm -f "$(state_dir)/ssh-restore.state" 2>/dev/null || true
      _exec_hist "$module" "timed-restore-cancelled" "取消自动恢复并验证已停（$_EXEC_SSH_TIMER_UNIT）"
      _EXEC_SSH_TIMER_UNIT=""
      return 0
    fi
  fi
  _EXEC_SSH_TIMER_CANCELLED="no"
  _EXEC_SAFETY_NET_UNVERIFIED="yes"
  echo "警告：取消自动恢复失败或验证未通过，timer 可能还在；可在首页 4 记录菜单查看/取消，或手动 systemctl stop ${_EXEC_SSH_TIMER_UNIT}.timer"
  return 1
}

# 修改后等第二连接：用户输入 1 声明 + 程序核对新会话证据，两者齐才取消安全网
_exec_ssh_safety_net_wait() {
  local module="$1" ports="$2" ans ev
  if ! _exec_is_tty; then
    _EXEC_SSH_SECOND_CONN="unknown"; _EXEC_SSH_TIMER_CANCELLED="no"
    echo "非交互：安全网保留，10 分钟后自动恢复；确认新登录后在首页 4 记录菜单取消。"
    return 0
  fi
  echo "现在另外开一个终端，用新方式登录（不要关当前窗口）；登录后回来输入 1，"
  echo "程序会核对是否出现新的 SSH 会话，核对通过才取消自动恢复。直接回车=保留安全网，10 分钟后自动恢复。"
  printf '第二终端已登录请输入 1（回车=不确认）：'
  IFS= read -r ans || ans=""
  if [ "$ans" = "1" ] || [ "$ans" = "verified" ]; then
    ev=$(_exec_ssh_second_conn_evidence "$ports")
    if [ "$ev" = "yes" ]; then
      _EXEC_SSH_SECOND_CONN="yes"
      echo "程序已核对到新的 SSH 会话，第二条独立连接验证通过。"
      if _exec_ssh_safety_net_cancel "$module"; then
        echo "自动恢复已取消并验证 timer 已停，新配置正式保留。"
      fi
      return 0
    fi
    _EXEC_SSH_SECOND_CONN="unknown"; _EXEC_SSH_TIMER_CANCELLED="no"
    echo "你已声明登录成功，但程序没核对到新会话证据（结果：$ev），输入本身不作证据。"
    echo "安全网保留：保持第二终端连着，在首页 4 记录菜单查看恢复状态并取消，或等 10 分钟自动恢复。"
    return 0
  fi
  _EXEC_SSH_SECOND_CONN="no"; _EXEC_SSH_TIMER_CANCELLED="no"
  echo "保留安全网：10 分钟后自动恢复。确认能登录后在首页 4 记录菜单取消。"
  return 0
}

# 兼容旧调用：先 arm 再 wait（新代码应分开调用，arm 在修改前）
_exec_ssh_timed_restore() {
  _exec_ssh_snapshot_peers "$(_d D_SSH_PORTS 22)"
  _exec_ssh_safety_net_arm "$1" "$2" "$3" "${4:-}" || return $?
  _exec_ssh_safety_net_wait "$3" "$(_d D_SSH_PORTS 22)"
}

# ---------- 危险步：添加 SSH 公钥 ----------

# 用户粘贴公钥（不是私钥！），校验格式后写入 authorized_keys。
# 空输入=跳过返回 2；格式不对返回 2 不写入。
step_ssh_pubkey() {
  local key f dir content
  if ! _exec_is_tty; then
    echo "添加公钥需要交互终端粘贴，这一步跳过。"
    return 2
  fi
  echo "先在你自己的电脑上生成/查看公钥（不要在服务器上生成）："
  echo "  Windows（PowerShell）/ Mac（终端）都一样：ssh-keygen -t ed25519"
  echo "  然后显示公钥整行复制：Windows 用 type \$env:USERPROFILE\.ssh\id_ed25519.pub，Mac 用 cat ~/.ssh/id_ed25519.pub"
  echo "把公钥整行粘贴进来（以 ssh-ed25519 或 ssh-rsa 开头的那一行）。"
  echo "注意：是公钥，不是私钥；私钥永远不要发到服务器上。直接回车=跳过这一步。"
  printf '公钥：'
  IFS= read -r key || return 2
  if [ -z "$key" ]; then
    echo "已跳过添加公钥。"
    return 2
  fi
  if ! _exec_pubkey_line_valid "$key"; then
    echo "这行不像合法的 SSH 公钥（应以 ssh-ed25519/ssh-rsa/ecdsa 开头），没有写入。"
    return 2
  fi
  f=$(_exec_authorized_keys)
  dir=$(dirname "$f")
  mkdir -p "$dir" 2>/dev/null || return 1
  chmod 700 "$dir" 2>/dev/null
  if [ -f "$f" ] && grep -Fxq "$key" "$f"; then
    _EXEC_STEP_STATE="already_ok"
    echo "这把公钥已经在 authorized_keys 里了，不重复添加。"
    return 0
  fi
  _exec_ssh_snapshot_peers "$(_d D_SSH_PORTS 22)"
  content=""
  [ -f "$f" ] && content=$(cat "$f")
  [ -n "$content" ] && content="${content}
"
  content="${content}${key}
"
  if ! _exec_write_file "$f" "ssh-pubkey" 600 "$content"; then
    echo "写入 authorized_keys 失败，没有生效。"
    _EXEC_STEP_FAIL_CLASS="restored"
    return 1
  fi
  chmod 700 "$dir" 2>/dev/null
  echo "公钥已添加（格式已校验、文件已写入）。现在不要关这个窗口，"
  echo "另外开一个终端（第二条独立连接）试着用这把密钥登录一次。"
  printf '第二终端用密钥登录成功请输入 1（回车=稍后验证，不标已完成验证）：'
  local ans=""
  IFS= read -r ans || ans=""
  if { [ "$ans" = "1" ] || [ "$ans" = "verified" ]; } && [ "$(_exec_ssh_second_conn_evidence "$(_d D_SSH_PORTS 22)")" = "yes" ]; then
    _EXEC_STEP_STATE="success_verified"
    _EXEC_STEP_DETAIL="公钥格式、写入、第二终端登录验证全过"
    echo "第二终端验证成功，公钥添加标已完成并验证。可以再回来考虑关闭密码登录。"
    _exec_hist "ssh-pubkey" "verified" "第二终端密钥登录验证成功"
  else
    _EXEC_STEP_STATE="unknown"
    _EXEC_STEP_DETAIL="公钥已写入，待第二终端登录验证"
    echo "公钥已写入但还没验证能登录，不标已完成验证（标未确认）。"
    echo "验证成功前不要关闭密码登录；验证后重跑一条龙或直接进入关密码步骤再确认。"
    _exec_hist "ssh-pubkey" "unverified" "公钥已写入，待第二终端验证"
  fi
  return 0
}

# ---------- 危险步：关闭 SSH 密码登录 ----------

# 前置：authorized_keys 有有效公钥且检测确认公钥登录开启；
# 用户必须危险确认 + 输入 verified 表示已用新方式登录成功；
# sshd -t 校验、reload、sshd -T 验证，任一失败还原并验证（验不过标未确认）；
# 成功后挂 10 分钟自动恢复。
step_ssh_password_off() {
  if ! exec_test_mode; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail '远程登录变更尚未通过独立 SSH / 救援恢复验收，本候选版仅保留现状。'
    return 2
  fi
  local conf content backup other ans listen_rc
  _exec_ssh_chain_reset
  if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
    _EXEC_STEP_STATE="already_ok"
    echo "密码登录已经关闭，保持现状。"
    return 0
  fi
  if ! _exec_authorized_keys_has_key; then
    _EXEC_STEP_STATE="blocked"
    echo "拒绝执行：authorized_keys 里没有有效公钥。先添加公钥并验证能登录，"
    echo "否则关掉密码就把自己锁在服务器外面了。"
    return 2
  fi
  if [ "$(_d D_SSH_MATCH unknown)" = "yes" ]; then
    _EXEC_STEP_STATE="blocked"
    echo "拒绝执行：SSH 配置有 Match 块且块内改了认证项，全局 sshd -T 评估不了"
    echo "每个用户/地址的实际认证方式，关密码可能假报已关闭。先人工核对 Match 块"
    echo "（可用 sshd -T -C user=用户,addr=地址,host=主机 逐个评估），再决定。"
    return 2
  fi
  if [ "$(_d D_SSH_PUBKEY unknown)" != "yes" ]; then
    _EXEC_STEP_STATE="blocked"
    echo "拒绝执行：无法确认 SSH 公钥登录已开启（检测值：$(_d D_SSH_PUBKEY unknown)）。"
    echo "先确认公钥能登录，再来关密码。"
    return 2
  fi
  # sshd 以先读到的值为准，我们的片段用 00- 前缀排最前，优先于
  # 50-cloud-init.conf 等其他片段；主配置里若在 Include 之前写了
  # PasswordAuthentication yes 仍可能覆盖，最终以 sshd -T 验证兜底回滚。
  other=$(grep -rls '^[[:space:]]*PasswordAuthentication[[:space:]]\+yes' \
    "$(sysroot_path /etc/ssh/sshd_config.d)" "$(sysroot_path /etc/ssh/sshd_config)" 2>/dev/null | head -n 1)
  if [ -n "$other" ]; then
    echo "提醒：$other 里写了允许密码登录。我们的设置排在最前、优先于其他片段，"
    echo "但最终以验证结果为准；验证没通过会自动回滚，届时需要先改那个文件。"
  fi
  if ! confirm_danger "关闭 SSH 密码登录后，只能用密钥登录。确定要关吗？"; then
    return 2
  fi
  echo "请确认：你已经另外开一个终端，用密钥成功登录过这台机器（保持那个终端连着）。"
  printf '确认无误请输入 1（其他输入=取消）：'
  IFS= read -r ans || return 2
  if [ "$ans" != "1" ] && [ "$ans" != "verified" ]; then
    echo "没有确认，已取消，没有做任何修改。先验证密钥登录再来。"
    return 2
  fi
  conf=$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi.conf)
  _exec_ssh_snapshot_peers "$(_d D_SSH_PORTS 22)"
  # 安全网先行：修改前注册并验证；无可信恢复直接禁止（只读建议）
  local pre_backup="none"
  if [ -f "$conf" ]; then pre_backup=$(backup_file "$conf" "ssh-password-off") || pre_backup="none"; fi
  if ! _exec_ssh_safety_net_arm "$conf" "$pre_backup" "ssh-password-off"; then
    _EXEC_STEP_STATE="blocked"
    return 2
  fi
  content="# vpsdazi：关闭 SSH 密码登录，只允许密钥
PasswordAuthentication no
KbdInteractiveAuthentication no
"
  if ! _exec_write_file "$conf" "ssh-password-off" 644 "$content"; then
    echo "写入 SSH 配置失败，没有生效。"
    _exec_ssh_safety_net_cancel "ssh-password-off" || true
    _EXEC_STEP_FAIL_CLASS="restored"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! sshd -t 2>/dev/null; then
    echo "sshd 配置校验（语法 sshd -t）失败，正在还原配置，没有生效。"
    _exec_restore_file "$conf" "$backup" "ssh-password-off"
    _exec_class_after_restore
    return 1
  fi
  _EXEC_SSH_SYNTAX_OK="yes"
  if ! _exec_ssh_reload; then
    echo "SSH 服务 reload 失败，正在还原配置并再次 reload。"
    _exec_restore_file "$conf" "$backup" "ssh-password-off"
    if _exec_ssh_reload && [ "$_EXEC_RESTORE_VERIFIED" = "yes" ]; then
      _EXEC_STEP_FAIL_CLASS="restored"
      echo "配置已还原并验证、SSH 已 reload 成功。"
    else
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
      echo "恢复结果未确认：请不要关这个窗口，先确认 SSH 还能登录，必要时用云控制台救援。"
    fi
    return 1
  fi
  if ! sshd -T 2>/dev/null | grep -qi '^passwordauthentication no'; then
    echo "验证失败：有效配置（sshd -T）里密码登录仍未关闭（可能被主配置覆盖），正在还原配置。"
    _exec_restore_file "$conf" "$backup" "ssh-password-off"
    if _exec_ssh_reload && [ "$_EXEC_RESTORE_VERIFIED" = "yes" ] && \
       ! sshd -T 2>/dev/null | grep -qi '^passwordauthentication no'; then
      _EXEC_STEP_FAIL_CLASS="restored"
      echo "配置已还原并验证：密码登录状态回到改之前。"
    else
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
      echo "恢复结果未确认：请不要关这个窗口，先确认 SSH 还能登录。"
    fi
    _exec_hist "ssh-password-off" "rollback" "sshd -T 验证未通过，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  _EXEC_SSH_EFFECTIVE_OK="yes"
  # 实际监听：预期 SSH 端口必须还在听；确证没在听就回滚，读不到标不明
  _exec_ssh_listen_check "$(_d D_SSH_PORTS unknown)"; listen_rc=$?
  if [ "$listen_rc" -eq 0 ]; then
    _EXEC_SSH_LISTEN_OK="yes"
    echo "实际监听已验证：SSH 端口 $(_d D_SSH_PORTS unknown) 正在监听。"
  elif [ "$listen_rc" -eq 2 ]; then
    echo "验证失败：实际监听里没有 SSH 端口 $(_d D_SSH_PORTS unknown)，正在还原配置。"
    _exec_restore_file "$conf" "$backup" "ssh-password-off"
    if _exec_ssh_reload && [ "$_EXEC_RESTORE_VERIFIED" = "yes" ]; then
      _EXEC_STEP_FAIL_CLASS="restored"
      echo "配置已还原并验证、SSH 已 reload 成功。"
    else
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
      echo "恢复结果未确认：请不要关这个窗口，先确认 SSH 还能登录。"
    fi
    _exec_hist "ssh-password-off" "rollback" "实际监听缺失，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  else
    _EXEC_SSH_LISTEN_OK="unknown"
    echo "无法确认实际监听（ss 读不到），这一项验证缺失，不冒充已验证。"
  fi
  echo "密码登录已关闭，现在只能用密钥登录。"
  _exec_ssh_safety_net_wait "ssh-password-off" "$(_d D_SSH_PORTS 22)"
  _exec_ssh_chain_finish
  echo "想恢复密码登录：删掉 /etc/ssh/sshd_config.d/00-vpsdazi.conf，再 systemctl reload ssh。"
  return 0
}


# 改端口失败回滚：还原配置+reload；此前 ufw allow 过新端口的，同步
# ufw delete allow 撤销，删不掉标 partial（不标 restored）。
# $1=conf $2=backup $3=new_port $4=ufw_added(yes/no)；设 _EXEC_STEP_FAIL_CLASS
_EXEC_SSH_SOCKET_UNIT=""
_exec_ssh_port_rollback() {
  local conf="$1" backup="$2" new_port="$3" ufw_added="$4" reload_ok=no
  _exec_ssh_safety_net_cancel "ssh-port" || true
  _exec_restore_file "$conf" "$backup" "ssh-port"
  if [ -n "${_EXEC_SSH_SOCKET_UNIT:-}" ]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    if systemctl restart "$_EXEC_SSH_SOCKET_UNIT" >/dev/null 2>&1; then reload_ok=yes; fi
  elif _exec_ssh_reload; then
    reload_ok=yes
  fi
  if [ "$ufw_added" = "yes" ]; then
    if ufw delete allow "$new_port/tcp" >/dev/null 2>&1; then
      _exec_hist "ssh-port" "ufw-delete" "$new_port/tcp 回滚已撤销放行"
    else
      _EXEC_STEP_FAIL_CLASS="partial"
      echo "回滚未完全：UFW 新端口 $new_port 放行规则删不掉，请手动执行 ufw delete allow $new_port/tcp。"
      _exec_hist "ssh-port" "rollback-partial" "ufw delete allow $new_port 失败"
      return 0
    fi
  fi
  if [ "$reload_ok" = "yes" ] && [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ]; then
    _EXEC_STEP_FAIL_CLASS="restored"
  else
    _exec_class_after_restore
    [ "$reload_ok" = "yes" ] || _EXEC_STEP_FAIL_CLASS="unconfirmed"
  fi
}

# ---------- 第 8 步：SSH 端口（默认 2718，可自选，双监听） ----------
# 询问是否改：默认不改（回车不改），选改默认 2718（y），输数字自选。新旧双监听绝不关旧端口；
# ssh.socket 激活时写 socket override 的 ListenStream 双监听；NAT 在场提示别改；
# UFW 已启用时同步 ufw allow 新端口；10 分钟安全网先行，防失联。
_EXEC_SSH_NEW_PORT=""
_EXEC_PERF_CHOICE=""
step_ssh_port() {
  if ! exec_test_mode; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail '远程登录变更尚未通过独立 SSH / 救援恢复验收，本候选版仅保留现状。'
    return 2
  fi
  local old_ports new_port conf content backup p listen_rc ufw_added=no fw_active=no socket_mode=no
  new_port="${1:-${_EXEC_SSH_NEW_PORT:-}}"
  _EXEC_SSH_SOCKET_UNIT=""
  _exec_ssh_chain_reset
  old_ports=$(_d D_SSH_PORTS unknown)
  if [ "$old_ports" = "unknown" ] || [ -z "$old_ports" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "无法确认 SSH 当前监听端口，不知道旧入口就不改，跳过防失联"
    return 2
  fi
  if [ "$(_d D_NAT_STATE unknown)" = "present" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "检测到 NAT：改 SSH 端口还要同步改转发/映射，别改，先确认映射再人工处理，跳过"
    return 2
  fi
  if [ "$(_d D_SSH_SOCKET unknown)" = "yes" ]; then
    socket_mode=yes
    if systemctl cat ssh.socket >/dev/null 2>&1; then
      _EXEC_SSH_SOCKET_UNIT="ssh.socket"
    elif systemctl cat sshd.socket >/dev/null 2>&1; then
      _EXEC_SSH_SOCKET_UNIT="sshd.socket"
    else
      _EXEC_SSH_SOCKET_UNIT="ssh.socket"
    fi
  fi
  if [ -z "$new_port" ]; then
    if ! _exec_is_tty; then
      _exec_detail "改 SSH 端口需要交互终端，跳过"
      return 2
    fi
    printf '改 SSH 端口吗？回车=不改（默认），y=改到 2718，输入端口号=自选（当前 %s）：' "$old_ports"
    IFS= read -r new_port || return 2
    case "$new_port" in
      '') new_port="n" ;;
      y|Y|yes|YES) new_port=2718 ;;
    esac
  fi
  case "$new_port" in
    n|N|no|NO)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "SSH 端口不改，保持 $old_ports（跳过不算未验收）"
      return 2
      ;;
  esac
  if ! _exec_is_number "$new_port" || [ "$new_port" -lt 1024 ] || [ "$new_port" -gt 65535 ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "端口不合法：$new_port（要 1024-65535），没有做任何修改"
    return 2
  fi
  case ",$old_ports," in
    *",$new_port,"*)
      _EXEC_STEP_STATE="already_ok"
      _exec_detail "SSH 已在监听 $new_port，不需要改"
      return 0
      ;;
  esac
  case ",$(_d D_LISTENERS unknown)," in
    *",$new_port,"*)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "端口 $new_port 已被其他程序监听，没有做任何修改，换一个再试"
      return 2
      ;;
  esac
  if [ "$_EXEC_STEP_CONFIRMED" != "yes" ] && ! confirm_danger "将让 SSH 同时监听旧端口 $old_ports 和新端口 $new_port，确定吗？"; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "SSH 端口不改，保持 $old_ports（跳过不算未验收）"
    return 2
  fi
  echo "防失联注释：旧端口 $old_ports 保留双监听，不要关当前窗口；新终端验证 $new_port 能登录后，再手动关旧端口；10 分钟安全网会自动恢复。"
  if [ "$(_d D_FW unknown)" = "ufw-active" ] || { command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; }; then
    fw_active=yes
  fi
  if [ "$socket_mode" = "yes" ]; then
    conf=$(sysroot_path "/etc/systemd/system/${_EXEC_SSH_SOCKET_UNIT}.d/override.conf")
  else
    conf=$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi-port.conf)
  fi
  _exec_ssh_snapshot_peers "${old_ports},${new_port}"
  local pre_backup="none" fw_undo_pre=""
  if [ -f "$conf" ]; then pre_backup=$(backup_file "$conf" "ssh-port") || pre_backup="none"; fi
  [ "$fw_active" = "yes" ] && fw_undo_pre="ufw delete allow $new_port/tcp 2>/dev/null || true"
  if [ "$socket_mode" = "yes" ]; then
    fw_undo_pre="${fw_undo_pre:+$fw_undo_pre; }systemctl daemon-reload 2>/dev/null || true; systemctl restart $_EXEC_SSH_SOCKET_UNIT 2>/dev/null || true"
  fi
  if ! _exec_ssh_safety_net_arm "$conf" "$pre_backup" "ssh-port" "$fw_undo_pre"; then
    _EXEC_STEP_STATE="blocked"
    return 2
  fi
  if [ "$fw_active" = "yes" ]; then
    echo "UFW 已启用，先放行新端口 $new_port，避免改完连不上。"
    if ! ufw allow "$new_port/tcp"; then
      echo "UFW 放行新端口失败，这一步中止，SSH 配置未改（放行规则可能已部分写入，需检查）。"
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_hist "ssh-port" "fail" "ufw allow $new_port 失败，部分保留"
      return 1
    fi
    ufw_added=yes
    _exec_hist "ssh-port" "ufw-allow" "$new_port/tcp"
  fi
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a olds=($old_ports)
  IFS="$old_ifs"
  if [ "$socket_mode" = "yes" ]; then
    # socket override：先空 ListenStream= 清掉默认，再逐个写新旧端口双监听
    content="# vpsdazi：ssh.socket 双监听防失联（旧端口保留，不要关当前窗口；新终端验证新端口后再手动关旧）
[Socket]
ListenStream=
"
    for p in "${olds[@]}"; do
      p=$(printf '%s' "$p" | tr -d ' ')
      _exec_is_number "$p" && content="${content}ListenStream=$p
"
    done
    content="${content}ListenStream=$new_port
"
  else
    # Port 指令会累积；把旧端口也写进来，保证双监听（只写新端口会关掉默认旧端口）
    content="# vpsdazi：SSH 双监听防失联（旧端口保留，不要关当前窗口；新终端验证新端口后再手动关旧）
"
    for p in "${olds[@]}"; do
      p=$(printf '%s' "$p" | tr -d ' ')
      _exec_is_number "$p" && content="${content}Port $p
"
    done
    content="${content}Port $new_port
"
  fi
  if ! _exec_write_file "$conf" "ssh-port" 644 "$content"; then
    echo "写入 SSH 端口配置失败，没有生效。"
    _exec_ssh_safety_net_cancel "ssh-port" || true
    if [ "$ufw_added" = "yes" ] && ! ufw delete allow "$new_port/tcp" >/dev/null 2>&1; then
      _EXEC_STEP_FAIL_CLASS="partial"
      echo "UFW 新端口放行删不掉，请手动执行 ufw delete allow $new_port/tcp。"
    else
      _EXEC_STEP_FAIL_CLASS="restored"
    fi
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! sshd -t 2>/dev/null; then
    echo "sshd 配置校验（语法 sshd -t）失败，正在还原配置，没有生效。"
    _exec_ssh_port_rollback "$conf" "$backup" "$new_port" "$ufw_added"
    return 1
  fi
  _EXEC_SSH_SYNTAX_OK="yes"
  local apply_ok=yes
  if [ "$socket_mode" = "yes" ]; then
    systemctl daemon-reload >/dev/null 2>&1 || apply_ok=no
    systemctl restart "$_EXEC_SSH_SOCKET_UNIT" >/dev/null 2>&1 || apply_ok=no
  else
    _exec_ssh_reload || apply_ok=no
  fi
  if [ "$apply_ok" != "yes" ]; then
    echo "SSH 服务 reload/restart 失败，正在还原配置并再次 reload。"
    _exec_ssh_port_rollback "$conf" "$backup" "$new_port" "$ufw_added"
    if [ "$_EXEC_STEP_FAIL_CLASS" = "restored" ]; then
      echo "配置已还原并验证，旧端口 $old_ports 仍可用。"
    elif [ "$_EXEC_STEP_FAIL_CLASS" != "partial" ]; then
      echo "恢复结果未确认：请不要关这个窗口，先确认旧端口 $old_ports 还能登录。"
    fi
    return 1
  fi
  local effective_ok=yes
  if [ "$socket_mode" = "yes" ]; then
    grep -qx "ListenStream=$new_port" "$conf" 2>/dev/null || effective_ok=no
    for p in "${olds[@]}"; do
      p=$(printf '%s' "$p" | tr -d ' ')
      _exec_is_number "$p" && { grep -qx "ListenStream=$p" "$conf" 2>/dev/null || effective_ok=no; }
    done
  else
    sshd -T 2>/dev/null | grep -q "^port $new_port\$" || effective_ok=no
  fi
  if [ "$effective_ok" != "yes" ]; then
    echo "验证失败：有效配置里没有新旧双监听端口，正在还原配置。"
    _exec_ssh_port_rollback "$conf" "$backup" "$new_port" "$ufw_added"
    if [ "$_EXEC_STEP_FAIL_CLASS" = "restored" ]; then
      echo "配置已还原并验证，旧端口 $old_ports 仍可用。"
    elif [ "$_EXEC_STEP_FAIL_CLASS" != "partial" ]; then
      echo "恢复结果未确认：请不要关这个窗口，先确认旧端口 $old_ports 还能登录。"
    fi
    _exec_hist "ssh-port" "rollback" "新端口 $new_port 未监听，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  _EXEC_SSH_EFFECTIVE_OK="yes"
  # 实际监听：新旧端口都要真在听；确证缺失回滚，读不到标不明
  _exec_ssh_listen_check "${old_ports},${new_port}"; listen_rc=$?
  if [ "$listen_rc" -eq 0 ]; then
    _EXEC_SSH_LISTEN_OK="yes"
    echo "实际监听已验证：旧端口 $old_ports 与新端口 $new_port 都在监听。"
  elif [ "$listen_rc" -eq 2 ]; then
    echo "验证失败：实际监听里新旧端口不齐（旧 $old_ports、新 $new_port），正在还原配置。"
    _exec_ssh_port_rollback "$conf" "$backup" "$new_port" "$ufw_added"
    if [ "$_EXEC_STEP_FAIL_CLASS" = "restored" ]; then
      echo "配置已还原并验证，旧端口 $old_ports 仍可用。"
    elif [ "$_EXEC_STEP_FAIL_CLASS" != "partial" ]; then
      echo "恢复结果未确认：请不要关这个窗口，先确认旧端口 $old_ports 还能登录。"
    fi
    _exec_hist "ssh-port" "rollback" "实际监听不齐，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  else
    _EXEC_SSH_LISTEN_OK="unknown"
    echo "无法确认实际监听（ss 读不到），这一项验证缺失，不冒充已验证。"
  fi
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_SSH_PORTS="${old_ports},${new_port}"
  echo "SSH 现在同时监听旧端口 $old_ports 和新端口 $new_port；另开终端试登录：ssh -p $new_port 用户名@服务器地址（本步没有关旧端口）。"
  # 同步 Fail2ban jail 的 SSH 端口（已装才同步），重载生效
  local jail jail_content
  jail=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  if [ -f "$jail" ]; then
    jail_content=$(sed "s/^port = .*/port = ${old_ports},${new_port}/" "$jail")
    if _exec_write_file "$jail" "ssh-port" 644 "$jail_content"; then
      if fail2ban-client reload >/dev/null 2>&1 || systemctl reload fail2ban >/dev/null 2>&1; then
        echo "Fail2ban jail 端口已同步为 ${old_ports},${new_port} 并重载。"
        _exec_hist "ssh-port" "fail2ban-sync" "jail port=${old_ports},${new_port} 已重载"
      else
        echo "Fail2ban jail 端口已更新为 ${old_ports},${new_port}，但重载未确认，请手动 fail2ban-client reload。"
        _exec_hist "ssh-port" "warn" "fail2ban jail 已更新重载未确认"
      fi
    fi
  fi
  _exec_ssh_safety_net_wait "ssh-port" "${old_ports},${new_port}"
  _exec_ssh_chain_finish
  if [ "$socket_mode" = "yes" ]; then
    _EXEC_STEP_DETAIL="${_EXEC_STEP_DETAIL}；ssh.socket override 双监听（$_EXEC_SSH_SOCKET_UNIT）"
    [ -n "$_EXEC_IN_ONECLICK" ] || echo "ssh.socket override 双监听已写（$_EXEC_SSH_SOCKET_UNIT）。"
  fi
  return 0
}

# ---------- 第 2 步：UFW 防火墙 ----------

# 不自动接管的拦截理由（保护模式更严，执行层第二道拦截，与 rules.sh
# 计划层同一套条件）：Docker 在场、未知业务（保护模式/3x-ui/nginx）、
# 自定义规则（nft/iptables/已有规则条数）、NAT 不明或有 NAT、SSH 之外
# 还有监听、监听全貌不明时，只给预览，不一句确认就启用默认拒绝。
# 有理由时设 _EXEC_UFW_BLOCK_REASON/_STATE 并返回 0；无拦截返回 1。
# UFW 已启用时不拦截（那时只补 SSH 放行，不接管现有策略）。
_EXEC_UFW_BLOCK_REASON=""
_EXEC_UFW_BLOCK_STATE=""
_exec_ufw_extra_listeners() {
  local listeners p out=""
  listeners=$(_d D_LISTENERS unknown)
  case "$listeners" in
    unknown|'') echo "unknown"; return 0 ;;
    none) echo "none"; return 0 ;;
  esac
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a arr=($listeners)
  IFS="$old_ifs"
  for p in "${arr[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    [ -n "$p" ] || continue
    case ",$(_d D_SSH_PORTS unknown)," in
      *",$p,"*) ;;
      *) out="${out:+$out,}$p" ;;
    esac
  done
  if [ -n "$out" ]; then echo "$out"; else echo "none"; fi
}
_exec_ufw_block_reason() {
  local known="" unknown="" extra docker_pub unknown_listeners fw_rules
  docker_pub=$(_d D_DOCKER_PUBLISHED unknown)
  unknown_listeners=$(_d D_UNKNOWN_LISTENERS unknown)
  fw_rules=$(_d D_FW_RULES unknown)
  extra=$(_exec_ufw_extra_listeners)
  [ "$(_d D_HAS_DOCKER unknown)" = "yes" ] && known="${known:+$known；}检测到 Docker（发布端口 ${docker_pub}，可能绕过 UFW）"
  case "$docker_pub" in
    none) ;;
    unknown) [ "$(_d D_HAS_DOCKER unknown)" = "yes" ] && unknown="${unknown:+$unknown；}无法确认 Docker 发布端口" ;;
    *) known="${known:+$known；}Docker 已发布端口 ${docker_pub}" ;;
  esac
  if [ "$(_d D_PROTECT_MODE no)" = "yes" ]; then
    known="${known:+$known；}已有未知业务（保护模式 $(_d D_PROTECT_REASONS unknown)）"
  fi
  [ "$(_d D_HAS_3XUI unknown)" = "yes" ] && known="${known:+$known；}检测到 3x-ui 业务"
  [ "$(_d D_HAS_NGINX unknown)" = "yes" ] && known="${known:+$known；}检测到 nginx 业务"
  case "$unknown_listeners" in
    none) ;;
    unknown) unknown="${unknown:+$unknown；}无法确认监听端口全貌" ;;
    *) known="${known:+$known；}有无法识别进程的监听端口 ${unknown_listeners}" ;;
  esac
  case "$(_d D_FW unknown)" in
    nftables|iptables) known="${known:+$known；}已有 $(_d D_FW unknown) 自定义规则（${fw_rules} 条）" ;;
    ufw-unknown|unknown) unknown="${unknown:+$unknown；}防火墙状态无法确认" ;;
  esac
  case "$fw_rules" in
    ''|*[!0-9]*) unknown="${unknown:+$unknown；}现有规则条数无法确认" ;;
    0) ;;
    *) known="${known:+$known；}已有 ${fw_rules} 条防火墙规则" ;;
  esac
  case "$(_d D_NAT_STATE unknown)" in
    present) known="${known:+$known；}检测到 NAT 转发规则" ;;
    none) ;;
    *) unknown="${unknown:+$unknown；}NAT 状态无法确认" ;;
  esac
  case "$extra" in
    none) ;;
    unknown) unknown="${unknown:+$unknown；}无法确认 SSH 之外是否还有监听" ;;
    *) known="${known:+$known；}SSH 之外还有监听端口 ${extra}" ;;
  esac
  _EXEC_UFW_BLOCK_REASON=""; _EXEC_UFW_BLOCK_STATE=""
  if [ -n "$known" ]; then
    _EXEC_UFW_BLOCK_STATE="blocked"
    _EXEC_UFW_BLOCK_REASON="${known}${unknown:+；另外 $unknown}"
    printf '%s' "$_EXEC_UFW_BLOCK_REASON"
    return 0
  fi
  if [ -n "$unknown" ]; then
    _EXEC_UFW_BLOCK_STATE="unknown"
    _EXEC_UFW_BLOCK_REASON="$unknown"
    printf '%s' "$_EXEC_UFW_BLOCK_REASON"
    return 0
  fi
  return 1
}

# 预览：将保留的端口清单。只预览不接管时也展示，让用户逐个核对业务
_exec_ufw_preview() {
  echo "预览（只看不动）：将保留 SSH 端口 $(_d D_SSH_PORTS unknown)；现有监听 $(_d D_LISTENERS unknown)；"
  echo "  Docker 发布 $(_d D_DOCKER_PUBLISHED unknown)；未知监听 $(_d D_UNKNOWN_LISTENERS unknown)；NAT $(_d D_NAT_STATE unknown)；"
  echo "  现有防火墙 $(_d D_FW unknown)（规则 $(_d D_FW_RULES unknown) 条，入站默认 $(_d D_FW_DEFAULT_IN unknown)）。"
  echo "  若将来启用默认拒绝，上面这些端口除 SSH 外都可能被拦（Docker 发布还可能绕过 UFW），所以先逐个确认。"
}

_exec_ufw_blocked_notice() {
  _EXEC_STEP_STATE="${_EXEC_UFW_BLOCK_STATE:-blocked}"
  _exec_detail "UFW 跳过只提示，不自动接管：$1。将保留 SSH 端口 $(_d D_SSH_PORTS unknown)；监听 127.0.0.1 的服务只能本机访问，监听 0.0.0.0 的外面能连，先逐个确认业务端口再启用（Docker 发布可能绕过 UFW，云安全组是另一道门）"
  _exec_hist "ufw" "blocked" "$1"
}

# 失败时关闭 UFW 并验证确实 inactive；放行规则已写入属部分保留，
# 关不掉/验不过属恢复未确认（上层会暂停危险操作）。
_exec_ufw_rollback_disable() {
  _exec_ufw_timer_cancel || true
  ufw disable >/dev/null 2>&1 || true
  if ufw status 2>/dev/null | grep -q 'Status: inactive'; then
    _EXEC_STEP_FAIL_CLASS="partial"
    echo "UFW 已关闭并验证未启用；但已写入的 SSH 放行规则保留在配置里（部分修改保留），下次启用时会生效。"
  else
    _EXEC_STEP_FAIL_CLASS="unconfirmed"
    echo "恢复结果未确认：UFW 状态无法确认已关闭，请不要关这个窗口，先确认 SSH 还能登录。"
  fi
}

# UFW 限时回退：启用前挂 10 分钟 ufw disable timer（复用 SSH 安全网
# 的注册后验证机制）。现有连接靠 conntrack 不会立刻断，锁死会在下一次
# 新连接暴露，所以必须新终端验证后才取消。返回 0 已验证，1 调度/验证
# 失败，2 无 systemd-run。unit 名记在 _EXEC_UFW_TIMER_UNIT。
_EXEC_UFW_TIMER_UNIT=""
_exec_ufw_timed_disable() {
  local unit state hist restore_cmd
  _EXEC_UFW_TIMER_UNIT=""
  if ! _exec_has_systemd_run; then return 2; fi
  unit="vpsdazi-ufw-restore-$(TZ=Asia/Shanghai date '+%Y%m%d%H%M%S')"
  hist="$(state_dir)/history.log"
  restore_cmd="ufw disable; printf '%s|ufw|timed-restore-fired|10 分钟自动关闭 UFW 已执行\\n' \"\$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')\" >> '$hist' 2>/dev/null || true"
  if ! systemd-run --on-active=10min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
    echo "警告：UFW 自动回退调度失败，没有安全网。"
    _exec_hist "ufw" "warn" "自动回退调度失败"
    return 1
  fi
  state=$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n 1)
  if [ "$state" != "active" ]; then
    echo "警告：UFW 自动回退 timer 注册后验证不存在（状态：${state:-无法确认}），等于没有安全网。"
    _exec_hist "ufw" "warn" "自动回退 timer 验证失败（$unit）"
    return 1
  fi
  _EXEC_UFW_TIMER_UNIT="$unit"
  echo "安全网已启动并验证存在：10 分钟后会自动关闭 UFW（ufw disable）。"
  _exec_hist "ufw" "timed-restore" "10 分钟自动关闭 UFW 已调度并验证（$unit）"
  return 0
}

_exec_ufw_timer_cancel() {
  local state
  [ -n "${_EXEC_UFW_TIMER_UNIT:-}" ] || return 0
  if systemctl stop "${_EXEC_UFW_TIMER_UNIT}.timer" >/dev/null 2>&1; then
    state=$(systemctl is-active "${_EXEC_UFW_TIMER_UNIT}.timer" 2>/dev/null | head -n 1)
    if [ "$state" != "active" ]; then
      _exec_hist "ufw" "timed-restore-cancelled" "新终端验证后取消自动回退（$_EXEC_UFW_TIMER_UNIT）"
      _EXEC_UFW_TIMER_UNIT=""
      return 0
    fi
  fi
  echo "警告：取消 UFW 自动回退失败或验证未通过，timer 可能还在；手动取消：systemctl stop ${_EXEC_UFW_TIMER_UNIT}.timer"
  _EXEC_SAFETY_NET_UNVERIFIED="yes"
  return 1
}

# 第 2 步 UFW：已开不关、只提示放行必要关不必要（不动规则）；
# 没开则先挂 timer 安全网，再默认拒绝入站，只放行 SSH 实际端口后启用（不默认开放 80/443，业务需要再手动放行）。
step_ufw() {
  local ports confidence p status was_active=0
  ports=$(_d D_SSH_PORTS unknown)
  confidence=$(_d D_SSH_PORTS_CONFIDENCE unknown)
  if [ "$ports" = "unknown" ] || [ -z "$ports" ] || [ "$confidence" != "confirmed" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "SSH 入口证据不完整（端口 $ports，置信度 $confidence），不开防火墙防锁死，跳过"
    return 2
  fi
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a port_list=($ports)
  IFS="$old_ifs"
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    if ! _exec_is_number "$p"; then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "SSH 端口数据不合法（$ports），跳过 UFW"
      return 2
    fi
  done
  status=""
  command -v ufw >/dev/null 2>&1 && status=$(ufw status 2>/dev/null | head -n 1)
  case "$status" in
    *"Status: active"*) was_active=1 ;;
    *"Status: inactive"*) was_active=0 ;;
    *) [ "$(_d D_FW unknown)" = "ufw-active" ] && was_active=1 ;;
  esac
  if [ "$was_active" -eq 1 ]; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "UFW 已开，保持不关、不动现有规则；请确认只放行实际需要的端口（SSH $ports），关掉不必要端口（80/443 不默认开放）"
    _exec_hist "ufw" "keep" "已启用只提示，不动规则"
    return 0
  fi
  if ! exec_test_mode; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail '自动启用防火墙尚未通过外部连接及完整规则恢复验收；本次保留现有规则。'
    return 2
  fi
  if _exec_ufw_block_reason >/dev/null; then
    _exec_ufw_blocked_notice "$_EXEC_UFW_BLOCK_REASON"
    return 2
  fi
  if ! command -v ufw >/dev/null 2>&1; then
    [ "$_EXEC_APT_UPDATED" = "yes" ] || step_apt_update || return 1
    if ! DEBIAN_FRONTEND=noninteractive _exec_apt_run "apt-install-ufw" apt-get -o DPkg::Lock::Timeout=60 install -y ufw; then
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_detail "UFW 安装失败（已装上的部分保留），详情看日志 $_EXEC_APT_LOG"
      _exec_hist "ufw" "fail" "apt 安装 ufw 失败，部分保留"
      return 1
    fi
    _exec_hist "ufw" "install" "apt-get install -y ufw，日志 $_EXEC_APT_LOG"
  fi
  if [ "$_EXEC_STEP_CONFIRMED" != "yes" ] && ! confirm_danger "将启用 UFW：默认拒绝入站，只放行 SSH $ports（不默认开放 80/443），确定吗？"; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "UFW 不启用，跳过（跳过不算未验收）"
    return 2
  fi
  _exec_ufw_timed_disable
  local timer_rc=$?
  if [ "$timer_rc" -ne 0 ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "没有可信的限时自动回退安全网，拒绝启用 UFW；先确认云控制台救援可用再人工启用"
    return 2
  fi
  # 顺序：先只放行 SSH 实际端口，再默认策略，最后启用（不默认开放 80/443）
  local -a allow_list=()
  for p in "${port_list[@]}"; do allow_list+=("$(printf '%s' "$p" | tr -d ' ')"); done
  for p in "${allow_list[@]}"; do
    if ! ufw allow "$p/tcp" >/dev/null 2>&1; then
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_detail "放行 $p/tcp 失败，UFW 未启用，先前规则保留（部分修改保留）"
      _exec_hist "ufw" "fail" "ufw allow $p/tcp 失败，部分保留"
      _exec_ufw_timer_cancel || true
      return 1
    fi
  done
  if ! ufw default deny incoming >/dev/null 2>&1 || ! ufw default allow outgoing >/dev/null 2>&1; then
    _exec_ufw_rollback_disable
    _exec_detail "设置默认策略失败，已关闭 UFW 并验证（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "ufw" "rollback" "默认策略失败，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  if ! ufw --force enable >/dev/null 2>&1; then
    _exec_ufw_rollback_disable
    _exec_detail "启用 UFW 失败，已关闭并验证（$_EXEC_STEP_FAIL_CLASS，规则保留属部分修改保留）"
    _exec_hist "ufw" "rollback" "enable 失败，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  local status_out
  status_out=$(ufw status 2>/dev/null)
  if ! printf '%s\n' "$status_out" | grep -q 'Status: active'; then
    _exec_ufw_rollback_disable
    _exec_detail "验证失败：UFW 没有处于启用状态，已关闭并验证（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "ufw" "rollback" "验证未 active，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  for p in "${allow_list[@]}"; do
    if ! printf '%s\n' "$status_out" | grep -Eq "^${p}(/tcp)?[[:space:]].*ALLOW"; then
      _exec_ufw_rollback_disable
      _exec_detail "验证失败：UFW 规则里没有 $p 的放行，已关闭并验证防锁死（$_EXEC_STEP_FAIL_CLASS）"
      _exec_hist "ufw" "rollback" "规则缺 $p 放行，恢复结果：$_EXEC_STEP_FAIL_CLASS"
      return 1
    fi
  done
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_FW="ufw-active"
  _EXEC_STEP_STATE="success_verified"
  _exec_hist "ufw" "enable" "只放行 SSH $ports，默认拒绝入站（不默认开放 80/443）"
  _exec_detail "UFW 已启用：默认拒绝入站，只放行 SSH $ports，不默认开放 80/443（业务需要再 ufw allow 端口/tcp，云安全组是另一层）"
  if [ -n "${_EXEC_UFW_TIMER_UNIT:-}" ]; then
    echo "另外开一个终端新建 SSH 连接验证还能登录（现有连接不断不算验证）。"
    printf '新终端验证成功请输入 1（回车=不确认，10 分钟后自动关闭 UFW 还原）：'
    local ans=""
    IFS= read -r ans || ans=""
    if [ "$ans" = "1" ] || [ "$ans" = "verified" ]; then
      if _exec_ufw_timer_cancel; then
        echo "自动回退已取消并验证 timer 已停，UFW 正式保留。"
      else
        _EXEC_STEP_STATE="unknown"
        _EXEC_STEP_DETAIL="UFW 已启用且新连接已验证，但取消自动回退未确认"
      fi
    else
      _EXEC_STEP_STATE="unknown"
      _EXEC_STEP_DETAIL="UFW 已启用但未做新终端验证，10 分钟后自动关闭"
      echo "保留安全网：10 分钟后自动关闭 UFW。确认新连接能登录后手动取消：systemctl stop ${_EXEC_UFW_TIMER_UNIT}.timer"
    fi
  fi
  return 0
}

# ---------- 模块 6：Fail2ban（按 SSH 实际端口自动配） ----------
# 温和档：10 分钟内 5 次失败封 1 小时（maxretry=5 findtime=600 bantime=3600），
# 不用更严的长封，避免自己输错几次被关太久；已有 vpsdazi 旧 jail 会更新到此档，
# 用户自有 jail 不覆盖。端口取模块 5 改完后的实际监听并匹配 jail；backend=systemd 按需装
# python3-systemd；banaction 按防火墙选 ufw / nftables-multiport /
# iptables-multiport。ignoreip 只含回环，动态 IP 不永久白名单。
step_fail2ban() {
  local ports p port_csv session_ip conf content backup was_active=0 installed_now=0 jail_port="" jail_action="" banaction=""
  local jail_ours=0 jail_maxretry="" jail_findtime="" jail_bantime=""
  ports=$(_d D_SSH_PORTS unknown)
  if ! exec_test_mode && [ "$(_d D_FAIL2BAN unknown)" != active ]; then
    _EXEC_STEP_STATE=blocked; _exec_detail "Fail2ban 新安装待远程验收，保留现状。"; return 2
  fi
  if ! exec_test_mode && [ "$(_d D_SSH_PORTS_CONFIDENCE unknown)" != confirmed ]; then
    _EXEC_STEP_STATE=blocked; _exec_detail 'SSH 入口证据不足，不配置 Fail2ban。'; return 2
  fi
  if ! exec_test_mode && [ "$(_d D_SSH_PASSWORD unknown)" = no ]; then
    _EXEC_STEP_STATE=skipped; _exec_detail '密码登录已关闭，保留现有防护。'; return 2
  fi
  if [ "$ports" = "unknown" ] || [ -z "$ports" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "无法确认 SSH 实际监听端口，Fail2ban 盯错端口没有意义，跳过"
    return 2
  fi
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a port_list=($ports)
  IFS="$old_ifs"
  port_csv=""
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" || { _EXEC_STEP_STATE="blocked"; _exec_detail "SSH 端口数据不合法（$ports），跳过 Fail2ban"; return 2; }
    [ -n "$port_csv" ] && port_csv="${port_csv},"
    port_csv="${port_csv}${p}"
  done
  conf=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  if [ -f "$conf" ]; then
    jail_port=$(sed -n 's/^port = //p' "$conf" | head -n 1 | tr -d ' ')
    jail_action=$(sed -n 's/^banaction = //p' "$conf" | head -n 1 | tr -d ' ')
    if grep -q '^# vpsdazi' "$conf" 2>/dev/null; then
      jail_ours=1
      jail_maxretry=$(sed -n 's/^maxretry = //p' "$conf" | head -n 1 | tr -d ' ')
      jail_findtime=$(sed -n 's/^findtime = //p' "$conf" | head -n 1 | tr -d ' ')
      jail_bantime=$(sed -n 's/^bantime = //p' "$conf" | head -n 1 | tr -d ' ')
    fi
  fi
  if [ "$(_d D_FW unknown)" = "ufw-active" ] || { command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; }; then
    banaction="ufw"
  elif [ "$(_d D_FW unknown)" = "nftables" ] || command -v nft >/dev/null 2>&1; then
    banaction="nftables-multiport"
  else
    banaction="iptables-multiport"
  fi
  if [ "$(_d D_FAIL2BAN unknown)" = "active" ]; then
    was_active=1
    if command -v fail2ban-client >/dev/null 2>&1 && fail2ban-client status sshd >/dev/null 2>&1 && \
       { [ -z "$jail_port" ] || [ "$jail_port" = "$port_csv" ]; } && \
       { [ -z "$jail_action" ] || [ "$jail_action" = "$banaction" ]; } && \
       { [ "$jail_ours" != "1" ] || { [ "$jail_maxretry" = "5" ] && [ "$jail_findtime" = "600" ] && [ "$jail_bantime" = "3600" ]; }; }; then
      _EXEC_STEP_STATE="already_ok"
      _exec_detail "Fail2ban 已运行且在盯 SSH 实际端口 $port_csv（banaction ${jail_action:-$banaction}，10 分钟内 5 次失败封 1 小时），保持现状不覆盖"
      _exec_hist "fail2ban" "keep" "已运行，端口 $port_csv，保持现状"
      return 0
    fi
  fi
  if [ "$_EXEC_STEP_CONFIRMED" != "yes" ] && ! confirm_danger "安装并启用 Fail2ban 保护 SSH（实际端口 $port_csv，10 分钟内 5 次失败封 1 小时）吗？"; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "Fail2ban 不装，跳过（跳过不算未验收）"
    return 2
  fi
  local -a f2b_pkgs=()
  command -v fail2ban-client >/dev/null 2>&1 || f2b_pkgs+=(fail2ban)
  # backend=systemd 读 journal 需要 python3-systemd，缺才装
  if ! dpkg -s python3-systemd >/dev/null 2>&1; then
    f2b_pkgs+=(python3-systemd)
  fi
  if [ "${#f2b_pkgs[@]}" -gt 0 ]; then
    [ "$_EXEC_APT_UPDATED" = "yes" ] || step_apt_update || return 1
    if ! DEBIAN_FRONTEND=noninteractive _exec_apt_run "apt-install-fail2ban" apt-get -o DPkg::Lock::Timeout=60 install -y "${f2b_pkgs[@]}"; then
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_detail "fail2ban 依赖安装失败（${f2b_pkgs[*]}，已装上的部分保留），详情看日志 $_EXEC_APT_LOG"
      _exec_hist "fail2ban" "fail" "apt 安装失败，部分保留：${f2b_pkgs[*]}"
      return 1
    fi
    installed_now=1
    _exec_hist "fail2ban" "install" "apt-get install -y ${f2b_pkgs[*]}，日志 $_EXEC_APT_LOG"
  fi
  session_ip=""
  if [ -n "${SSH_CONNECTION:-}" ]; then
    session_ip=$(printf '%s' "$SSH_CONNECTION" | awk '{print $1}')
    printf '%s' "$session_ip" | grep -Eq '^[0-9a-fA-F.:]+$' || session_ip=""
  fi
  content="# vpsdazi：SSH 防护（温和档：10 分钟内 5 次失败封 1 小时，白名单只含本机回环，动态 IP 不永久白名单）
[sshd]
enabled = true
port = $port_csv
backend = systemd
banaction = $banaction
maxretry = 5
findtime = 600
bantime = 3600
ignoreip = 127.0.0.1/8 ::1
"
  if ! _exec_write_file "$conf" "fail2ban" 644 "$content"; then
    if [ "$installed_now" -eq 1 ]; then _EXEC_STEP_FAIL_CLASS="partial"; else _EXEC_STEP_FAIL_CLASS="restored"; fi
    _exec_detail "写入 Fail2ban 配置失败，没有生效（$_EXEC_STEP_FAIL_CLASS）"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! systemctl enable --now fail2ban >/dev/null 2>&1 || ! fail2ban-client status sshd >/dev/null 2>&1; then
    _exec_restore_file "$conf" "$backup" "fail2ban"
    if [ "$was_active" -eq 0 ]; then
      systemctl stop fail2ban >/dev/null 2>&1 || true
    else
      systemctl restart fail2ban >/dev/null 2>&1 || true
    fi
    if [ "$_EXEC_RESTORE_VERIFIED" != "yes" ]; then
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
    elif [ "$installed_now" -eq 1 ]; then
      _EXEC_STEP_FAIL_CLASS="partial"
    else
      _EXEC_STEP_FAIL_CLASS="restored"
    fi
    _exec_detail "Fail2ban 启动/验证失败，配置已还原（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "fail2ban" "rollback" "启动或 status 验证失败，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_FAIL2BAN="active"
  _EXEC_STEP_STATE="success_verified"
  _exec_hist "fail2ban" "enable" "sshd jail 实际端口 $port_csv，backend=systemd，banaction=$banaction，maxretry=5 findtime=600 bantime=3600，白名单回环"
  if [ -n "$session_ip" ]; then
    _exec_detail "Fail2ban 已启用：盯 SSH 实际端口 $port_csv，backend=systemd，banaction=$banaction，10 分钟内 5 次失败封 1 小时；当前会话 IP $session_ip 不写进永久白名单（动态 IP 变了会留后门），白名单只含回环"
  else
    _exec_detail "Fail2ban 已启用：盯 SSH 实际端口 $port_csv，backend=systemd，banaction=$banaction，10 分钟内 5 次失败封 1 小时，白名单只含回环（查看 fail2ban-client status sshd）"
  fi
  return 0
}

# ---------- 一条龙编排（七模块极简） ----------
# 先一屏方案表：七模块逐项 [n/7] 当前 / 建议 / 用途。
# 再逐子项顺序执行，提示标所属模块 [n/7]（BBR 直接开不询问，
# tcpfit 选了才运行原代码，SSH 回车不改、y 改 2718 可自选）。
# 结束 [7/7] 验收结果单停住等回车。跳过是用户选择，不算未验收、不算需要处理。

_EXEC_ANY_FAIL=0
_EXEC_LAST_FAIL_CLASS=""
_EXEC_LAST_STATE=""

# 跑一步并记录；一条龙里只打印一行结果，单独调用保留标题行
_exec_run_step() {
  local name="$1" fn="$2" key="${3:-}" planned="${4:-apply}" rc class state
  [ -n "$_EXEC_IN_ONECLICK" ] || { echo ""; echo ">>> $name"; }
  _EXEC_STEP_FAIL_CLASS=""
  _EXEC_STEP_STATE=""
  _EXEC_STEP_DETAIL=""
  "$fn"
  rc=$?
  case "$rc" in
    0)
      state="${_EXEC_STEP_STATE:-unknown}"
      case "$state" in success_verified|already_ok|unknown) ;; *) state="unknown" ;; esac
      ;;
    2)
      state="${_EXEC_STEP_STATE:-skipped}"
      case "$state" in skipped|blocked|already_ok|unknown) ;; *) state="skipped" ;; esac
      ;;
    *)
      class="${_EXEC_STEP_FAIL_CLASS:-unconfirmed}"
      case "$key" in apt-all|apt-base|apt-upgrade) [ -z "$_EXEC_STEP_FAIL_CLASS" ] && class="partial" ;; esac
      _EXEC_LAST_FAIL_CLASS="$class"
      case "$class" in
        restored) state="failed_restored" ;;
        partial) state="failed_partial" ;;
        *) state="unknown" ;;
      esac
      _EXEC_ANY_FAIL=1
      ;;
  esac
  [ "$rc" -ne 1 ] && _EXEC_LAST_FAIL_CLASS=""
  _EXEC_LAST_STATE="$state"
  _exec_record_result "$name" "$state" "$key" "$planned" "$_EXEC_STEP_DETAIL"
  if [ -n "$_EXEC_IN_ONECLICK" ]; then
    if [ -n "$_EXEC_STEP_DETAIL" ]; then
      _exec_print_line "结果：$(_exec_state_label "$state") · $_EXEC_STEP_DETAIL" 2
    else
      echo "结果：$(_exec_state_label "$state")"
    fi
  fi
  return $rc
}

# 结果判定：跳过（用户选 n / 可选项不做）算完成，不算未验收；
# 不适用（容器/内核不支持/tcpfit 接管）算完成；拦截需处理；证据不足无法判断
_exec_result_disposition() { # key state planned
  case "$2" in
    success_verified|already_ok|skipped) echo complete ;;
    blocked)
      case "$1" in
        bbr|swap) echo complete ;;
        *) echo needs_user ;;
      esac
      ;;
    failed_restored|failed_partial) echo needs_user ;;
    *) echo cannot_judge ;;
  esac
}

_exec_result_state_of() { # key -> 最近一次结果状态
  local i found=""
  for i in "${!_EXEC_RESULT_KEYS[@]}"; do
    [ "${_EXEC_RESULT_KEYS[$i]}" = "$1" ] && found="${_EXEC_RESULT_STATES[$i]}"
  done
  printf '%s' "${found:-未执行}"
}

# 每步现状一句话（方案屏与逐项提示共用，动态读当前 D_*）
_exec_step_current() {
  case "$1" in
    1)
      _exec_check_base_packages >/dev/null 2>&1
      if [ "$_EXEC_PKG_CHECK" != "ok" ]; then
        echo "系统 $(_d D_OS_PRETTY 未知)，无法确认基础包缺失"
      elif [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ]; then
        echo "系统 $(_d D_OS_PRETTY 未知)，基础包齐全$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '，有已有业务')"
      else
        echo "系统 $(_d D_OS_PRETTY 未知)，缺基础包：${_EXEC_MISSING_PKGS[*]}$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '，有已有业务')"
      fi
      ;;
    2)
      if [ "$(_d D_FW unknown)" = "ufw-active" ]; then
        echo "UFW 已开（规则 $(_d D_FW_RULES unknown) 条），SSH 实际端口 $(_d D_SSH_PORTS unknown)"
      else
        echo "UFW 未开（$(_d D_FW unknown)），SSH 实际端口 $(_d D_SSH_PORTS unknown)"
      fi
      ;;
    3) echo "时区 $(_d D_TIMEZONE unknown)，时间同步 $(_d D_TIMESYNC unknown)（$(_d D_TIMESYNC_SERVICE unknown)）" ;;
    4) echo "日志上限 $(_d D_JOURNAL_LIMIT unknown)，当前约 $(_d D_JOURNAL_MB unknown) MB，磁盘总量 $(_d D_DISK_TOTAL unknown)（余量约 $(_d D_DISK_FREE_GB unknown) GB）" ;;
    5)
      if [ "$(_d D_ZRAM no)" = "yes" ]; then echo "已启用 ZRAM"
      elif _exec_swap_reasonable; then echo "已有 Swap $(_d D_SWAP_MB 0) MB，大小合理"
      else echo "内存 $(_d D_MEM_MB unknown) MB，Swap $(_d D_SWAP_MB 0) MB，磁盘可用约 $(_d D_DISK_FREE_GB unknown) GB"; fi
      ;;
    6) echo "拥塞控制 $(_d D_BBR unknown)，内核支持 BBR：$(_d D_BBR_AVAILABLE unknown)$([ "$(_d D_TCPFIT no)" = "yes" ] && echo '，有 tcpfit 痕迹')" ;;
    7) echo "Swap 结果 $(_exec_result_state_of swap)，BBR 结果 $(_exec_result_state_of bbr)$([ "$(_d D_TCPFIT no)" = "yes" ] && echo '，已有 tcpfit 痕迹')" ;;
    8) echo "SSH 实际端口 $(_d D_SSH_PORTS unknown)$([ "$(_d D_SSH_SOCKET unknown)" = "yes" ] && echo '，ssh.socket 激活（override 兼容）')$([ "$(_d D_NAT_STATE unknown)" = "present" ] && echo '，检测到 NAT 别改端口')" ;;
    9) echo "Fail2ban $(_d D_FAIL2BAN unknown)，SSH 实际端口 $(_d D_SSH_PORTS unknown)" ;;
  esac
}

_exec_step_what() {
  case "$1" in
    1) echo "更新升级与基础包（更新索引→预览升级→补缺包→升级，apt 详情进日志）" ;;
    2) echo "UFW 防火墙（已开不关只提示；没开默认拒绝入站，只放行 SSH 实际端口，timer 安全网）" ;;
    3) echo "上海时区与 NTP（分开处理，NTP 不支持只跳过不报错）" ;;
    4) echo "系统日志上限（按磁盘总量分档：<10G 64M、10-20G 128M、20-40G 256M、40G+ 500M，不主动清理）" ;;
    5) echo "性能三选一之 Swap（搭子 Swap+BBR / tcpfit / 都不做；Swap 默认 1G 可选大小）" ;;
    6) echo "BBR（直接开不询问，不支持跳过）" ;;
    7) echo "tcpfit 进阶调优（性能三选一选它才运行原代码，否则跳过）" ;;
    8) echo "SSH 端口（默认不改；选改默认 2718 可自选，双监听+安全网防失联）" ;;
    9) echo "Fail2ban（按 SSH 实际端口自动配，10 分钟内 5 次失败封 1 小时）" ;;
  esac
}

_exec_step_next() {
  case "$1" in
    1)
      if [ "$(_d D_PROTECT_MODE no)" = "yes" ]; then
        echo "回车精简包/a全能包，更新后预览，升级单独确认"
      else
        echo "回车精简包/a全能包，更新后预览并全部升级"
      fi
      ;;
    2)
      if [ "$(_d D_FW unknown)" = "ufw-active" ]; then
        echo "跳过启用：已开不关，只提示放行必要、关不必要"
      else
        echo "挂 timer 安全网后启用，只放行 SSH $(_d D_SSH_PORTS unknown)（不默认开放 80/443）"
      fi
      ;;
    3) echo "改 Asia/Shanghai，NTP 单独开（不支持跳过）" ;;
    4)
      local tier
      tier=$(_exec_journal_tier)
      if [ -z "$tier" ]; then
        echo "跳过日志上限：无法确认磁盘总量，不套分档参数"
      else
        echo "按磁盘总量 $(_d D_DISK_TOTAL unknown) 分档写上限 ${tier%% *}M 的 drop-in 并重启日志服务验证"
      fi
      ;;
    5)
      if [ "$(_d D_ZRAM no)" = "yes" ] || _exec_swap_reasonable; then
        echo "跳过 Swap：已有合理内存兜底"
      else
        echo "性能三选一（回车搭子 Swap 1G+BBR，t 选 tcpfit，n 都不做）"
      fi
      ;;
    6)
      if [ "$(_d D_BBR unknown)" = "bbr" ]; then echo "跳过 BBR：已启用"
      elif [ "$(_d D_BBR_AVAILABLE unknown)" != "yes" ] || _exec_is_container || [ "$(_d D_TCPFIT no)" = "yes" ]; then echo "跳过 BBR：不支持/不适用"
      else echo "直接开启 BBR，不询问"; fi
      ;;
    7) echo "回车跳过 tcpfit（推荐），y 运行 tcpfit 原代码" ;;
    8)
      if [ "$(_d D_NAT_STATE unknown)" = "present" ]; then echo "跳过改端口：NAT 在场提示别改，先确认转发映射"
      else echo "回车不改，y 改 2718，输数字自选"; fi
      ;;
    9) echo "按改完后的实际端口自动配并验证（10 分钟内 5 次失败封 1 小时）" ;;
  esac
}

# 七模块与内部子项的对应：1 更新基础包=子项1，2 UFW=2，3 时间与日志=3+4，
# 4 性能=5 Swap+6 BBR+7 tcpfit，5 SSH=8，6 Fail2ban=9，7 验收=结果单。
_exec_module_of_step() {
  case "$1" in 1|2|3|4) echo "$1" ;; 5|6|7) echo 5 ;; 8) echo 6 ;; 9) echo 7 ;; esac
}
_exec_module_title() {
  case "$1" in
    1) echo '系统更新与基础组件';; 2) echo 'UFW 防火墙';;
    3) echo '上海时区与时间同步';; 4) echo '系统日志限制';;
    5) echo '内存与网络性能优化';; 6) echo 'SSH 登录端口';;
    7) echo 'Fail2ban 登录防护';;
  esac
}
_exec_module_purpose() {
  case "$1" in
    1) echo '补齐系统更新和常用命令';; 2) echo '仅保留必要的网络入口';;
    3) echo '方便看日志，并检查系统时钟';; 4) echo '避免系统日志占满磁盘';;
    5) echo '内存不足时提供缓冲，按需优化 TCP';;
    6) echo '可选调整登录端口，减少扫描骚扰';; 7) echo '按实际登录方式防护反复尝试登录';;
  esac
}
_exec_module_current() {
  case "$1" in
    1) _exec_step_current 1 ;;
    2) _exec_step_current 2 ;;
    3) echo "$(_exec_step_current 3)；$(_exec_step_current 4)" ;;
    4) echo "$(_exec_step_current 5)；$(_exec_step_current 6)；tcpfit $([ "$(_d D_TCPFIT no)" = "yes" ] && echo '已有痕迹' || echo '尚未运行（可选）')" ;;
    5) _exec_step_current 8 ;;
    6) _exec_step_current 9 ;;
    7) echo "前六个模块尚未跑完，暂无验收结果" ;;
  esac
}

_exec_module_suggest() {
  case "$1" in
    1) _exec_step_next 1 ;;
    2) _exec_step_next 2 ;;
    3) echo "$(_exec_step_next 3)；$(_exec_step_next 4)" ;;
    4) echo "性能三选一：回车搭子 Swap 1G+BBR，t 选 tcpfit，n 都不做（已有合理 Swap/ZRAM、BBR 已开的对应子项自动跳过）" ;;
    5) _exec_step_next 8 ;;
    6) _exec_step_next 9 ;;
    7) echo "前面跑完后逐项核对结果单，跳过不算未验收，需要处理/无法判断会单独标出" ;;
  esac
}

_exec_print_line() {
  if declare -F ui_wrap_text >/dev/null; then ui_wrap_text "$1" "${2:-0}"; else printf '%s\n' "$1"; fi
}
_exec_print_plan() {
  local tier fw performance ssh f2b current
  tier=$(_exec_journal_tier); tier=${tier%% *}
  fw='保留原规则（远程防失联验收前不启用）'
  [ "$(_d D_FW unknown)" != ufw-active ] || fw='已启用，保留原规则'
  performance='原生 Swap/BBR 或保持；tcpfit 待审核'
  ssh="当前 $(_d D_SSH_PORTS unknown)；保留原端口"
  f2b='按实际认证方式和已有服务判断'
  [ "$(_d D_SSH_PASSWORD unknown)" != no ] || f2b='密码登录已关闭，默认保留现状'
  if declare -F ui_title >/dev/null; then ui_title '新机一条龙优化 · 本机方案'; else echo '一条龙方案（7 个模块）'; fi
  _exec_print_line "$(_d D_OS_PRETTY 未知系统) · $(_d D_CPU '?') 核 / $(_d D_MEM_MB '?') MB" 2
  echo ''
  _exec_print_line "1. 系统更新：刷新索引后预览升级；补齐缺包" 2
  _exec_print_line "2. UFW：$fw" 2
  _exec_print_line "3. 系统时间：$(_d D_TIMEZONE unknown) → Asia/Shanghai；独立检查同步" 2
  _exec_print_line "4. 系统日志：当前 $(_d D_JOURNAL_LIMIT unknown)，建议 ${tier:-待确认} MB" 2
  _exec_print_line "5. 性能：Swap $(_d D_SWAP_MB unknown) MB / $(_d D_BBR unknown)；$performance" 2
  _exec_print_line "6. SSH：$ssh" 2
  _exec_print_line "7. Fail2ban：$f2b" 2
  # 风险线索不能被一屏方案吞掉：满盘/保护模式/已有业务单独一行提醒
  local _pct
  _pct=$(_d D_DISK_USED_PCT unknown)
  case "$_pct" in ''|*[!0-9]*) ;; *) [ "$_pct" -ge 85 ] && _exec_print_line "注意：磁盘已用 ${_pct}%，先清理或扩容再升级。" 2 ;; esac
  _pct=$(_d D_INODE_USED_PCT unknown)
  case "$_pct" in ''|*[!0-9]*) ;; *) [ "$_pct" -ge 85 ] && _exec_print_line "注意：inode 已用 ${_pct}%，小文件可能写不进去。" 2 ;; esac
  [ "$(_d D_PROTECT_MODE no)" = yes ] && _exec_print_line "保护模式：检测到已有业务，升级与防火墙变更单独确认，不自动接管。" 2
  [ "$(_d D_HAS_3XUI no)" = yes ] && _exec_print_line "已有 3x-ui：不重复安装，保留现有面板与配置。" 2
  case "$(_d D_DOCKER_PUBLISHED unknown)" in ''|none|unknown) ;; *) _exec_print_line "Docker 已发布端口可能绕过 UFW 常规规则，启用防火墙前逐个确认。" 2 ;; esac
  [ "$(_d D_SSH_PORTS unknown)" = unknown ] && _exec_print_line "SSH 实际端口无法确认：不猜端口，相关变更暂停。" 2
  echo ''
}
# 兼容旧函数名（方案表已改七模块呈现）
_exec_print_nine_plan() { _exec_print_plan; }

# 逐子项提示：标所属模块 [n/7]，当前/建议/用途，读一行选择到 _EXEC_ANSWER
_EXEC_ANSWER=""
_exec_print_step_header() {
  local module
  module=$(_exec_module_of_step "$1")
  echo ''
  if declare -F ui_section >/dev/null; then ui_section "[$module/7] $(_exec_module_title "$module")"; else echo "[$module/7] $(_exec_module_title "$module")"; fi
  _exec_print_line "当前：$(_exec_step_current "$1")" 2
  _exec_print_line "用途：$(_exec_module_purpose "$module")" 2
}
_exec_step_prompt() { # 子项号 选择行文案
  _exec_print_step_header "$1"
  _exec_print_line "建议：$2" 2
  if declare -F ui_prompt >/dev/null; then ui_prompt "  请选择："; fi
  IFS= read -r _EXEC_ANSWER || _EXEC_ANSWER="n"
}

# 模块 4 子项 tcpfit：直接调用工具箱原入口，菜单/选择由 tcpfit 自己带
step_tcpfit() {
  if ! declare -F tool_run >/dev/null 2>&1; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "tool_run 不可用，tcpfit 跳过"
    return 2
  fi
  echo "运行 tcpfit 原代码（自带菜单和选择，Swap/BBR 可能被它接管，之后以它自身快照/回滚为准）。"
  tool_run tcpfit
  local rc=$?
  case "$rc" in
    0)
      # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_TCPFIT="unknown"
      _EXEC_STEP_STATE="unknown"
      _exec_detail "tcpfit 已退出，实际调优状态需重新检测"
      _exec_hist "tcpfit" "run" "一条龙模块 4 运行 tcpfit 原代码"
      return 0
      ;;
    2)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "tcpfit 已跳过"
      return 2
      ;;
    *)
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
      _exec_detail "tcpfit 运行未成功（退出码 $rc），它可能已改动参数，请用它自身状态/回滚核对"
      _exec_hist "tcpfit" "fail" "tool_run tcpfit 退出码 $rc"
      return 1
      ;;
  esac
}

_exec_skip_record() { # n title key detail
  _EXEC_STEP_DETAIL="$4"
  _exec_record_result "$2" "skipped" "$3" "optional" "$4"
  _exec_print_line "$2：保持 / 跳过 · $4" 2
}

# 验收结果单：逐项结果、结论、备份/日志位置，停住等回车
_exec_oneclick_finish() {
  local dir line i needs_user=0 cannot_judge=0
  local n_ok=0 n_skip=0 n_block=0 n_fail=0 n_unknown=0
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  dir=$(state_dir)
  echo ""
  if declare -F ui_title >/dev/null; then ui_title "本次优化结果"; else echo "本次优化结果"; fi
  
  for line in "${_EXEC_RESULTS[@]}"; do
    _exec_print_line "$line" 2
  done
  for i in "${!_EXEC_RESULT_STATES[@]}"; do
    case "${_EXEC_RESULT_STATES[$i]}" in
      success_verified|already_ok) n_ok=$((n_ok + 1)) ;;
      skipped) n_skip=$((n_skip + 1)) ;;
      blocked) n_block=$((n_block + 1)) ;;
      failed_restored|failed_partial) n_fail=$((n_fail + 1)) ;;
      unknown) n_unknown=$((n_unknown + 1)) ;;
    esac
    case "$(_exec_result_disposition "${_EXEC_RESULT_KEYS[$i]}" "${_EXEC_RESULT_STATES[$i]}" "${_EXEC_RESULT_PLANNED[$i]:-}")" in
      needs_user) needs_user=$((needs_user + 1)) ;;
      cannot_judge) cannot_judge=$((cannot_judge + 1)) ;;
    esac
  done
  echo "统计：完成/已符合 ${n_ok} 项，跳过 ${n_skip} 项（不算未验收），拦截 ${n_block} 项，失败 ${n_fail} 项，未确认 ${n_unknown} 项。"
  if [ "$cannot_judge" -gt 0 ]; then
    echo "结论：不能确认全部完成——有 ${cannot_judge} 项无法判断（证据不足或恢复未确认），先按结果单核对实际状态。"
  elif [ "$needs_user" -gt 0 ]; then
    echo "结论：基本完成，有 ${needs_user} 项需要你处理（见结果单），处理完重跑一条龙即可，已完成的不会重复做。"
  else
    echo "本次流程已结束；跳过项未执行。"
  fi
  if [ "${_EXEC_SAFETY_NET_UNVERIFIED:-}" = "yes" ]; then
    echo "警告：有安全网未验证存在/取消未确认，先确认 SSH 能登录、timer 状态正常，再关这个窗口。"
  fi
  _exec_print_line "完整记录：$dir/history.log" 2
  [ -z "$_EXEC_APT_LOG" ] || _exec_print_line "APT 日志：$_EXEC_APT_LOG" 2
  if declare -F baseline_save >/dev/null 2>&1; then
    if baseline_save post >/dev/null 2>&1 && [ -s "$dir/baseline.txt" ]; then
      echo "基线已保存，以后对比有据可查。"
    else
      echo "警告：基线保存失败（$dir/baseline.txt 没写成），结果单和 history.log 仍可查。"
      _exec_hist "oneclick" "warn" "baseline_save 失败，未保存基线"
    fi
  fi
  _exec_hist "oneclick" "finish" "一条龙结束：完成/已符合 ${n_ok} 项，跳过 ${n_skip} 项，需要你处理 ${needs_user} 项，无法判断 ${cannot_judge} 项"
  if _exec_is_tty; then
    printf '按回车结束：'
    local _pause=""
    IFS= read -r _pause || true
  fi
}

_run_oneclick_locked() {
  local n title key fn rc danger_stopped=0
  exec_banner
  # 日志时间统一上海：从一开始就固定，改时区前后记录不跳变
  export TZ=Asia/Shanghai
  _EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
  _EXEC_ANY_FAIL=0
  _EXEC_APT_UPDATED=""
  _EXEC_BATCH_CONFIRMED="yes"
  _EXEC_APT_LOG=""
  _EXEC_SAFETY_NET_UNVERIFIED=""
  _EXEC_SWAP_SIZE_MB=""
  _EXEC_SSH_NEW_PORT=""
  _EXEC_PKG_MODE="lean"
  _EXEC_PERF_CHOICE=""
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  _exec_print_plan
  if ! exec_preflight; then
    echo "预检未通过：上面只是方案，没有执行任何修改。"
    return 1
  fi
  if ! exec_test_mode; then
    if declare -F ui_prompt >/dev/null; then ui_prompt '开始逐项优化？[Y/n]：'; else printf '开始逐项优化？[Y/n]：'; fi
    local start_answer; IFS= read -r start_answer || return 2
    case "$start_answer" in ''|y|Y) ;; *) echo '已取消，未修改系统。'; return 2;; esac
  fi
  if declare -F baseline_save >/dev/null 2>&1; then
    baseline_save pre >/dev/null 2>&1 || echo "警告：操作前基线保存失败，结果单不受影响。"
  fi
  _EXEC_IN_ONECLICK="yes"
  for n in 1 2 3 4 5 6 7 8 9; do
    case "$n" in
      1) title="系统更新与基础组件"; key="apt-all"; fn="step_apt_all" ;;
      2) title="UFW 防火墙"; key="ufw"; fn="step_ufw" ;;
      3) title="上海时区与 NTP"; key="timezone"; fn="step_timezone" ;;
      4) title="系统日志限制"; key="journal"; fn="step_journal" ;;
      5) title="虚拟内存 Swap"; key="swap"; fn="step_swap" ;;
      6) title="原生 BBR"; key="bbr"; fn="step_bbr" ;;
      7) title="tcpfit"; key="tcpfit"; fn="step_tcpfit" ;;
      8) title="SSH 登录端口"; key="ssh-port"; fn="step_ssh_port" ;;
      9) title="Fail2ban"; key="fail2ban"; fn="step_fail2ban" ;;
    esac
    _EXEC_STEP_CONFIRMED=""
    if ! exec_test_mode && declare -F detect_collect >/dev/null; then detect_collect; fi
    if ! exec_test_mode; then
      case "$n" in
        2)
          _exec_run_step "$title" "$fn" "$key" apply || true; continue ;;
        8)
          _exec_run_step "$title" "$fn" "$key" optional || true; continue ;;
        3)
          if [ "$(_d D_TIMEZONE unknown)" = Asia/Shanghai ] && [ "$(_d D_TIMESYNC unknown)" = yes ]; then _exec_skip_record "$n" "$title" "$key" '上海时区且已同步，保持现状'; continue; fi ;;
        4)
          local jcur jrec jmb
          jcur=$(_d D_JOURNAL_LIMIT unknown); jrec=$(_exec_journal_tier); jrec=${jrec%% *}
          if [[ "$jcur" =~ ^([0-9]+)M$ ]] && [[ "$jrec" =~ ^[0-9]+$ ]]; then
            jmb=${BASH_REMATCH[1]:-0}
            jmb=${jcur%M}
            if [ "$jmb" -gt 0 ] && [ "$jmb" -le "$jrec" ]; then _exec_skip_record "$n" "$title" "$key" '现有日志上限合理，保持现状'; continue; fi
          fi ;;
        5)
          if { _exec_swap_reasonable || [ "$(_d D_ZRAM unknown)" = yes ]; } && [ "$(_d D_BBR unknown)" = bbr ]; then
            _EXEC_PERF_CHOICE=none; _exec_skip_record "$n" "$title" "$key" '现有 Swap/ZRAM 与 BBR 已合适，保持现状'; continue
          fi ;;
        9)
          if [ "$(_d D_SSH_PASSWORD unknown)" = no ] || [ "$(_d D_FAIL2BAN unknown)" = active ]; then
            _exec_skip_record "$n" "$title" "$key" '现有认证或防护无需自动修改'; continue
          fi
          _exec_run_step "$title" "$fn" "$key" apply || true; continue ;;
      esac
    fi
    if [ "$danger_stopped" -eq 1 ] && [ "$n" -ge 8 ]; then
      _exec_step_prompt "$n" "回车=推荐（安全暂停，跳过这步），n=同样跳过："
      _exec_skip_record "$n" "$title" "$key" "前一步恢复结果未确认，暂停危险操作"
      continue
    fi
    case "$n" in
      1)
        while true; do
          _exec_step_prompt "$n" "回车=推荐（精简基础包+升级），a=全能包+升级，n=跳过："
          case "$_EXEC_ANSWER" in
            ''|y|Y) _EXEC_PKG_MODE="lean"; _EXEC_ANSWER="y"; break ;;
            a|A|all) _EXEC_PKG_MODE="full"; _EXEC_ANSWER="y"; break ;;
            n|N|no|NO) _EXEC_ANSWER="n"; break ;;
            *) echo "请输入回车（精简）、a（全能）或 n（跳过）。" ;;
          esac
        done
        if [ "$_EXEC_ANSWER" = "n" ]; then
          _exec_skip_record "$n" "$title" "$key" "用户跳过"
          rc=2
        else
          _EXEC_STEP_CONFIRMED="yes"
          _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        fi
        ;;
      6)
        _exec_print_step_header 6
        if [ "$_EXEC_PERF_CHOICE" = "tcpfit" ] || [ "$_EXEC_PERF_CHOICE" = "none" ]; then
          echo "推荐：跳过（性能已三选一选了 $([ "$_EXEC_PERF_CHOICE" = "tcpfit" ] && echo tcpfit || echo 都不做)）。"
          _exec_skip_record "$n" "$title" "$key" "性能三选一已选 $_EXEC_PERF_CHOICE，BBR 跳过"
          rc=2
        else
          # BBR 直接开不询问：三行打完直接执行
          echo "推荐：直接开启，不询问（不支持自动跳过）。"
          _EXEC_STEP_CONFIRMED="yes"
          _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        fi
        ;;
      7)
        if [ "$_EXEC_PERF_CHOICE" = tcpfit ]; then
          _EXEC_STEP_CONFIRMED=yes
          _exec_run_step "$title" "$fn" "$key" optional; rc=$?
        else
          _exec_skip_record "$n" "$title" "$key" '未选择 tcpfit，不重复优化'; rc=2
        fi
        ;;
      5)
        while true; do
          _exec_step_prompt "$n" "回车：原生 Swap 1G + BBR；输入 2G 等自选大小；n：保持。tcpfit 待审核，t 暂不可用："
          case "$_EXEC_ANSWER" in
            '') _EXEC_PERF_CHOICE="builtin"; _EXEC_SWAP_SIZE_MB=1024; break ;;
            t|T|tcpfit)
              if ! exec_test_mode && ! tool_release_gate tcpfit; then echo "tcpfit 尚未完成审核，请选原生或保持。"; continue; fi
              _EXEC_PERF_CHOICE="tcpfit"; _EXEC_SWAP_SIZE_MB="skip"; break ;;
            n|N|no|NO) _EXEC_PERF_CHOICE="none"; _EXEC_SWAP_SIZE_MB="skip"; break ;;
            *G|*g)
              local num="${_EXEC_ANSWER%[Gg]}"
              if _exec_is_number "$num" && [ "$num" -ge 1 ] && [ "$num" -le 16 ]; then
                _EXEC_PERF_CHOICE="builtin"; _EXEC_SWAP_SIZE_MB=$((10#$num * 1024)); break
              fi
              echo "大小不合法，请输入如 2048、2G，或回车用 1G、n 跳过。"
              ;;
            *)
              if _exec_is_number "$_EXEC_ANSWER" && [ "$_EXEC_ANSWER" -ge 128 ] && [ "$_EXEC_ANSWER" -le 16384 ]; then
                _EXEC_PERF_CHOICE="builtin"; _EXEC_SWAP_SIZE_MB="$_EXEC_ANSWER"; break
              fi
              echo "大小不合法，请输入 MB 数（128-16384）、如 2G，或回车用 1G、n 跳过。"
              ;;
          esac
        done
        if [ "$_EXEC_SWAP_SIZE_MB" = "skip" ]; then
          _exec_skip_record "$n" "$title" "$key" "性能三选一选了 $_EXEC_PERF_CHOICE，Swap 跳过"
          rc=2
        else
          _EXEC_STEP_CONFIRMED="yes"
          _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        fi
        ;;
      8)
        while true; do
          _exec_step_prompt "$n" "回车=推荐（不改），y=改到 2718（双监听），输入端口号=自选，n=不改："
          case "$_EXEC_ANSWER" in
            ''|n|N|no|NO) _EXEC_SSH_NEW_PORT="n"; break ;;
            y|Y|yes|YES) _EXEC_SSH_NEW_PORT=2718; break ;;
            *)
              if _exec_is_number "$_EXEC_ANSWER" && [ "$_EXEC_ANSWER" -ge 1024 ] && [ "$_EXEC_ANSWER" -le 65535 ]; then
                _EXEC_SSH_NEW_PORT="$_EXEC_ANSWER"; break
              fi
              echo "端口不合法，请输入 1024-65535、y 用 2718，或回车不改。"
              ;;
          esac
        done
        if [ "$_EXEC_SSH_NEW_PORT" = "n" ]; then
          _exec_skip_record "$n" "$title" "$key" "SSH 端口不改，保持 $(_d D_SSH_PORTS unknown)"
          rc=2
        else
          _EXEC_STEP_CONFIRMED="yes"
          _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
        fi
        ;;
      2)
        _exec_step_prompt "$n" 'y 启用防火墙；回车保留现状。'
        case "$_EXEC_ANSWER" in y|Y|yes|YES) _EXEC_STEP_CONFIRMED=yes; _exec_run_step "$title" "$fn" "$key" apply; rc=$? ;; *) _exec_skip_record "$n" "$title" "$key" '保留防火墙现状'; rc=2 ;; esac ;;
      *)
        while true; do
          _exec_step_prompt "$n" "回车=推荐（执行这步），n=跳过："
          case "$_EXEC_ANSWER" in
            ''|y|Y|yes|YES) _EXEC_ANSWER="y"; break ;;
            n|N|no|NO) _EXEC_ANSWER="n"; break ;;
            *) echo "请输入回车执行，或 n 跳过。" ;;
          esac
        done
        if [ "$_EXEC_ANSWER" = "n" ]; then
          _exec_skip_record "$n" "$title" "$key" "用户跳过"
          rc=2
        else
          _EXEC_STEP_CONFIRMED="yes"
          _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        fi
        ;;
    esac
    _EXEC_STEP_CONFIRMED=""
    if [ "$rc" -eq 1 ] && [ "$_EXEC_LAST_FAIL_CLASS" = "unconfirmed" ]; then
      case "$key" in
        ufw|ssh-port)
          echo "恢复结果未确认：暂停后面的 SSH/Fail2ban 危险操作，先确认还能登录再重跑。"
          danger_stopped=1
          ;;
      esac
    fi
  done
  _exec_oneclick_finish
  _EXEC_IN_ONECLICK=""
  if [ "$_EXEC_ANY_FAIL" -eq 1 ]; then
    return 1
  fi
  return 0
}

run_oneclick() {
  if declare -F state_mutation_lock >/dev/null 2>&1; then
    state_mutation_lock || return 1
    _run_oneclick_locked
    local rc=$?
    state_mutation_unlock
    return $rc
  fi
  _run_oneclick_locked
}
