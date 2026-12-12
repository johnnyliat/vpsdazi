# shellcheck shell=bash
# 一条龙执行引擎：真正执行修改，但每一步都先备份、后验证；失败按真实能力
# 分三类说明（已恢复并验证 / 部分修改保留需检查 / 恢复结果未确认暂停危险操作），
# 不把装包类失败假称回滚。执行只按 rules.sh 的 plan_actions 状态表走。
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
      echo "Ubuntu 尚未完成实机测试：现在只给方案，不开放写入。等实测通过后会开放。"
      return 1
      ;;
    debian-untested)
      echo "这个 Debian 版本尚未实测：现在只给方案，不开放写入。"
      return 1
      ;;
    *)
      echo "没有识别为受支持的系统（Debian 12/13）：只做只读体检，不执行写入。"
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

# ---------- 普通步：APT 三动作（索引更新 / 补缺失 / 已有包升级） ----------
# 三件事分开做、分开说明：补基础包不等于升级系统；升级单独预览单独确认。
# 装包类失败一律是「部分修改保留」：已装上的包不卸载，不假称回滚。

_EXEC_APT_UPDATED=""
# 普通项整体确认已通过的标记：新机已有包升级随整体确认直接全升级，
# 不再单独问；已有业务（保护模式）仍在 step 内单独确认
_EXEC_BATCH_CONFIRMED=""

# 动作 1：更新软件源索引。失败返回 1（索引可能部分更新，属部分保留）。
step_apt_update() {
  echo "【APT 动作 1/3：更新软件源索引】只刷新软件清单，不安装、不升级任何包。"
  if ! apt-get -o DPkg::Lock::Timeout=60 update; then
    echo "apt-get update 失败：索引可能只更新了一部分（部分修改保留），没有安装任何包。"
    echo "先看上面的报错（常见是网络或软件源问题），修好再重试。"
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_hist "apt-update" "fail" "apt-get update 失败"
    return 1
  fi
  _EXEC_APT_UPDATED="yes"
  _exec_hist "apt-update" "update" "apt-get update 完成"
  return 0
}

# 动作 2：只装检测确认缺失的基础包（先做动作 1）。不升级已有包、不重启。
# 返回 0 完成/已符合，1 失败（部分保留），2 跳过（缺失情况无法确认）。
step_apt_base() {
  local missing pkg
  local -a pkgs=()
  missing=$(_d D_PKG_MISSING unknown)
  case "$missing" in
    none|"")
      _EXEC_STEP_STATE="already_ok"
      echo "基础工具都齐了，不需要补装（已有包升级是单独的动作 3，不在这里混做）。"
      return 0
      ;;
    unknown)
      echo "无法确认缺哪些基础工具，这一步跳过，不盲目安装。"
      return 2
      ;;
  esac
  # 包名逐个校验，只允许发行版包名的合法字符，防止把怪东西传给 apt
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a raw=($missing)
  IFS="$old_ifs"
  for pkg in "${raw[@]}"; do
    pkg=$(printf '%s' "$pkg" | tr -d ' ')
    [ -n "$pkg" ] || continue
    if printf '%s' "$pkg" | grep -Eq '^[a-z0-9][a-z0-9+.-]*$'; then
      pkgs+=("$pkg")
    else
      echo "跳过不合法的包名：$pkg"
    fi
  done
  if [ "${#pkgs[@]}" -eq 0 ]; then
    echo "没有可安装的合法包名，这一步跳过。"
    return 2
  fi
  if [ "$_EXEC_APT_UPDATED" != "yes" ]; then
    step_apt_update || return 1
  fi
  echo "【APT 动作 2/3：补缺失基础包】将安装：${pkgs[*]}（只装缺的，不升级已有包）"
  if ! DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y "${pkgs[@]}"; then
    echo "安装失败：已经装上的包会保留，不会卸载（卸载反而可能影响别的软件）。"
    echo "这是「部分修改保留」，不是回滚；请看上面的报错，修好后重跑会自动补齐剩下的。"
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_hist "apt-base" "fail" "安装失败，部分保留：${pkgs[*]}"
    return 1
  fi
  for pkg in "${pkgs[@]}"; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      echo "验证失败：$pkg 装完后仍查不到。已装上的包保留（部分修改保留），请检查上面的输出。"
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_hist "apt-base" "fail" "验证失败，部分保留：$pkg"
      return 1
    fi
  done
  _EXEC_STEP_STATE="success_verified"
  echo "基础工具补齐完成：${pkgs[*]}"
  _exec_hist "apt-base" "install" "${pkgs[*]}"
  return 0
}

# 动作 3：已有软件包升级。先 apt-get -s upgrade 预览数量与清单摘要；
# 新机（无已有业务）随普通项整体确认直接全部升级，不再单独问；
# 已有业务（保护模式）单独确认并说明可能影响已有服务；
# 直接调用本步（没走整体确认）时仍单独确认。不跨大版本、不自动重启。
# 返回 0 完成/无可升级，1 失败（部分保留），2 用户取消。
# 升级清单预览（整体确认前展示，只模拟不升级）
_exec_apt_upgrade_preview() {
  local preview names count shown
  if ! preview=$(apt-get -s upgrade 2>&1); then
    echo "升级清单预览失败（apt-get -s upgrade），整体确认前无法确认清单。"
    return 1
  fi
  names=$(printf '%s\n' "$preview" | awk '$1=="Inst"{print $2}')
  if [ -n "$names" ]; then count=$(printf '%s\n' "$names" | wc -l | tr -d ' '); else count=0; fi
  shown=$(printf '%s\n' "$names" | head -n 20 | paste -sd' ' -)
  echo "升级清单预览（整体确认前）：${count} 个包可升级${shown:+：$shown}"
  return 0
}

step_apt_upgrade() {
  local preview count names summary shown reboot_file
  echo "【APT 动作 3/3：已有软件包升级】和补基础包分开，先预览数量和清单；新机随整体确认直接全升级，已有业务单独确认。"
  if [ "$_EXEC_APT_UPDATED" != "yes" ]; then
    step_apt_update || return 1
  fi
  if ! preview=$(apt-get -s upgrade 2>&1); then
    echo "升级预览失败（apt-get -s upgrade），没有升级任何包。请看上面的报错。"
    printf '%s\n' "$preview" | tail -n 5
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_hist "apt-upgrade" "fail" "apt-get -s upgrade 预览失败"
    return 1
  fi
  # 预览里每个将升级的包有一行 Inst <包名> ...
  names=$(printf '%s\n' "$preview" | awk '$1=="Inst"{print $2}')
  if [ -n "$names" ]; then
    count=$(printf '%s\n' "$names" | wc -l | tr -d ' ')
  else
    count=0
  fi
  if [ "$count" -eq 0 ]; then
    _EXEC_STEP_STATE="already_ok"
    echo "预览结果：没有可升级的软件包，已有包都是最新，不需要升级。"
    _exec_hist "apt-upgrade" "skip" "无可升级包"
    return 0
  fi
  shown=$(printf '%s\n' "$names" | head -n 10 | paste -sd' ' -)
  summary="$shown"
  if [ "$count" -gt 10 ]; then
    summary="${shown} ……等共 ${count} 个"
  fi
  echo "预览结果：有 ${count} 个已有软件包可以升级：${summary}"
  echo "升级方式：apt-get upgrade（只升已有包，不跨大版本、不自动重启整机；NEEDRESTART_MODE=l 只列需重启服务不自动重启服务；"
  echo "配置文件保留现有版本，不覆盖你的改动）。"
  if [ "$(_d D_PROTECT_MODE no)" = "yes" ]; then
    echo "保护模式提醒：这台机器检测到已有业务，升级可能重启相关服务、短暂影响业务，"
    echo "个别包的新版本也可能和现有配置不完全兼容。建议选业务低峰时再升，并先确认有备份。"
    if ! confirm_danger "仍要现在升级这 ${count} 个包吗？"; then
      echo "已取消升级，没有升级任何包。"
      return 2
    fi
  elif [ "$_EXEC_BATCH_CONFIRMED" = "yes" ]; then
    echo "新机无已有业务：已随普通项整体确认，直接全部升级，不再单独问。"
  else
    if ! confirm_danger "现在升级这 ${count} 个包吗？"; then
      return 2
    fi
  fi
  if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -o DPkg::Lock::Timeout=60 upgrade -y -o Dpkg::Options::=--force-confold; then
    echo "升级失败：已经升好的包会保留在新版本，不会降级卸载（那叫部分修改保留，不叫回滚）。"
    echo "请看上面的报错；常见处理是修好源/网络后重跑本动作，apt 会接着升剩下的。"
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_hist "apt-upgrade" "fail" "apt-get upgrade 失败，部分保留（预览 ${count} 个）"
    return 1
  fi
  _exec_hist "apt-upgrade" "upgrade" "已升级（预览 ${count} 个）：${summary}"
  _EXEC_STEP_STATE="success_verified"
  echo "已有软件包升级完成（预览共 ${count} 个）。"
  # 待重启状态：只提示，不自动重启
  reboot_file=$(sysroot_path /var/run/reboot-required)
  if [ -e "$reboot_file" ] || [ "$(_d D_REBOOT_REQUIRED unknown)" = "yes" ]; then
    echo "注意：系统标记了「待重启」——有更新要重启后才完全生效（比如内核）。"
    echo "搭子不会自动重启；请选你方便的时间手动重启，重启后复查服务是否正常。"
  else
    echo "未发现「待重启」标记；是否需要重启无法确认（无标记不等于不需要），请按更新内容判断。"
  fi
  return 0
}

# ---------- 普通步：时区与时间同步 ----------

# 时区不是 Asia/Shanghai 才改；时间未同步且同步服务是系统自带/没有时开启 NTP。
# 已有 chrony/ntpd 就不动，只报告。返回 0 完成/已符合，1 失败（分类见上），2 跳过。
step_timezone() {
  local tz sync service did=0 skipped=0 current backup
  tz=$(_d D_TIMEZONE unknown)
  sync=$(_d D_TIMESYNC unknown)
  service=$(_d D_TIMESYNC_SERVICE unknown)
  if [ "$tz" = "Asia/Shanghai" ]; then
    echo "时区已经是 Asia/Shanghai，不重复修改。"
  elif [ "$tz" = "unknown" ]; then
    echo "无法确认当前时区，时区这一步跳过，先确认再改。"
    skipped=1
  else
    backup=$(backup_file "$(sysroot_path /etc/localtime)" "timezone") || backup="none"
    echo "把时区从 $tz 改为 Asia/Shanghai（方便看日志对时间；原时区已记录，可改回）。"
    if ! timedatectl set-timezone Asia/Shanghai; then
      echo "改时区失败，没有生效。"
      _EXEC_STEP_FAIL_CLASS="restored"
      _exec_hist "timezone" "fail" "set-timezone 失败（原时区 $tz）"
      return 1
    fi
    current=$(timedatectl show -p Timezone --value 2>/dev/null)
    if [ "$current" != "Asia/Shanghai" ]; then
      echo "验证失败：改完后时区是 ${current:-无法确认}，正在改回 $tz。"
      timedatectl set-timezone "$tz" >/dev/null 2>&1 || true
      current=$(timedatectl show -p Timezone --value 2>/dev/null)
      if [ "$current" = "$tz" ]; then
        echo "已改回原时区 $tz 并验证通过。"
        _EXEC_STEP_FAIL_CLASS="restored"
      else
        echo "改回后时区是 ${current:-无法确认}，恢复结果未确认，请手动核对时区。"
        _EXEC_STEP_FAIL_CLASS="unconfirmed"
      fi
      _exec_hist "timezone" "rollback" "验证失败，改回 $tz 结果：$_EXEC_STEP_FAIL_CLASS（备份：$backup）"
      return 1
    fi
    managed_record "$(sysroot_path /etc/localtime)" "tz:$tz" "tz:Asia/Shanghai" "timezone" || true
    _exec_hist "timezone" "set" "$tz -> Asia/Shanghai（备份：$backup）"
    echo "时区已改为 Asia/Shanghai。"
    did=1
  fi
  if [ "$sync" = "yes" ]; then
    echo "系统时间已同步，保留现有同步服务。"
  elif [ "$sync" = "no" ]; then
    case "$service" in
      systemd-timesyncd|none)
        echo "时间未同步，开启系统自带的时间同步（NTP）。"
        if timedatectl set-ntp true; then
          current=$(timedatectl show -p NTP --value 2>/dev/null)
          if [ "$current" = "yes" ]; then
            echo "时间同步已开启（刚开启时可能需要几分钟才完全对准）。"
            _exec_hist "timezone" "ntp-on" "timedatectl set-ntp true"
            did=1
          else
            echo "时间同步开启后验证未通过（NTP=${current:-无法确认}）：开启动作已保留（部分修改保留），请稍后复查。"
            _EXEC_STEP_FAIL_CLASS="partial"
            _exec_hist "timezone" "fail" "set-ntp 后验证未通过"
            return 1
          fi
        else
          echo "开启时间同步失败，没有生效。"
          _EXEC_STEP_FAIL_CLASS="restored"
          _exec_hist "timezone" "fail" "set-ntp true 失败"
          return 1
        fi
        ;;
      chrony|ntpd)
        echo "已有 $service 在负责时间同步，不动它；未同步请查它的状态。"
        skipped=1
        ;;
      *)
        echo "无法确认现有时间同步服务，不另装一套，这部分跳过。"
        skipped=1
        ;;
    esac
  else
    echo "无法确认时间同步状态，这部分跳过。"
    skipped=1
  fi
  if [ "$did" -eq 1 ]; then _EXEC_STEP_STATE="success_verified"; return 0; fi
  if [ "$skipped" -eq 1 ] && [ "$tz" != "Asia/Shanghai" ] && [ "$sync" != "yes" ]; then
    return 2
  fi
  return 0
}

# ---------- 普通步：系统日志上限 ----------

# 按磁盘总量分档给 journald 设 SystemMaxUse，只写配置片段，不删旧日志。
# 已有同等或更小的限额则跳过。返回 0/1/2 同上。
step_journal() {
  local total_raw total_gb limit_mb limit current_raw current_mb path content backup
  total_raw=$(_d D_DISK_TOTAL unknown)
  total_gb=""
  case "$total_raw" in
    *T) total_gb=$(printf '%s' "$total_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1024}') ;;
    *G) total_gb=$(printf '%s' "$total_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1}') ;;
    *M) total_gb=0 ;;
    *) total_gb="" ;;
  esac
  if [ -z "$total_gb" ] || ! _exec_is_number "$total_gb"; then
    echo "无法确认磁盘大小，日志上限这一步跳过，不套参数。"
    return 2
  fi
  if [ "$total_gb" -lt 20 ]; then limit_mb=64
  elif [ "$total_gb" -lt 50 ]; then limit_mb=128
  elif [ "$total_gb" -lt 100 ]; then limit_mb=256
  else limit_mb=512; fi
  limit="${limit_mb}M"
  current_raw=$(_d D_JOURNAL_LIMIT unset)
  current_mb=""
  case "$current_raw" in
    *G) current_mb=$(printf '%s' "$current_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1024}') ;;
    *M) current_mb=$(printf '%s' "$current_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1}') ;;
    *K) current_mb=0 ;;
  esac
  if [ -n "$current_mb" ] && _exec_is_number "$current_mb" && [ "$current_mb" -le "$limit_mb" ]; then
    _EXEC_STEP_STATE="already_ok"
    echo "系统日志已有上限 ${current_raw}，不比建议的 $limit 大，保持现状。"
    return 0
  fi
  path=$(sysroot_path /etc/systemd/journald.conf.d/99-vpsdazi.conf)
  content="[Journal]
SystemMaxUse=$limit
"
  echo "给系统日志设上限 $limit（磁盘约 ${total_gb}G；只限额，不默认删旧日志）。"
  if ! _exec_write_file "$path" "journal" 644 "$content"; then
    echo "写入日志配置失败，没有生效。"
    _EXEC_STEP_FAIL_CLASS="restored"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! systemctl restart systemd-journald; then
    echo "重启日志服务失败，正在还原配置。"
    _exec_restore_file "$path" "$backup" "journal"
    _exec_class_after_restore
    systemctl restart systemd-journald >/dev/null 2>&1 || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    return 1
  fi
  local eff_ok=0
  if command -v systemd-analyze >/dev/null 2>&1; then
    # 合并后的有效配置：取最后出现的 SystemMaxUse（后读覆盖先读）
    local eff
    eff=$(systemd-analyze cat-config systemd/journald.conf 2>/dev/null | grep -E '^[[:space:]]*SystemMaxUse=' | tail -n 1 | sed 's/.*=//' | tr -d ' ')
    [ "$eff" = "$limit" ] && eff_ok=1
    [ -z "$eff" ] && grep -qx "SystemMaxUse=$limit" "$path" 2>/dev/null && eff_ok=1
  else
    grep -qx "SystemMaxUse=$limit" "$path" 2>/dev/null && eff_ok=1
  fi
  if [ "$eff_ok" -ne 1 ]; then
    echo "验证失败：合并后的 journald 有效配置里上限不是 $limit，正在还原。"
    _exec_restore_file "$path" "$backup" "journal"
    _exec_class_after_restore
    systemctl restart systemd-journald >/dev/null 2>&1 || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    return 1
  fi
  _EXEC_STEP_STATE="success_verified"
  echo "系统日志上限已设为 $limit。"
  return 0
}

# ---------- 普通步：内存兜底（ZRAM / Swap） ----------

_exec_is_container() {
  case "$(_d D_VIRT unknown)" in
    lxc|docker|openvz|podman|container*|systemd-nspawn) return 0 ;;
    *) return 1 ;;
  esac
}

# 证据判断：已有合理 swap/zram 跳过；容器跳过；内存大且无 OOM 跳过。
# 需要兜底时小内存优先 ZRAM，否则 swapfile。swapfile 先查根文件系统
# 兼容（btrfs 不自动建、类型不明不建）、磁盘余量（不明不建、大小不超
# 可用空间四分之一），写 fstab 持久化并逐行验证；重启后是否自动启用
# 本次没重启验证不了，成功文案里明说重启后复查方法。
# 装包失败属部分保留，文件类失败还原并验证。返回 0/1/2。
step_swap() {
  local mem swap_mb oom free_gb size_mb path fstab fstab_backup content
  mem=$(_d D_MEM_MB unknown)
  swap_mb=$(_d D_SWAP_MB 0)
  oom=$(_d D_OOM_COUNT unknown)
  if [ "$(_d D_TCPFIT no)" = "yes" ]; then
    _EXEC_STEP_STATE="blocked"
    echo "检测到 tcpfit 痕迹：Swap 可能由 tcpfit 管理，搭子不自动接管、不重复创建。用 tcpfit 自身状态/快照/回滚管理。"
    _exec_hist "swap" "blocked" "tcpfit 所有权，不接管 Swap"
    return 2
  fi
  if _exec_is_container; then
    echo "这是容器环境（$(_d D_VIRT)），Swap 由宿主机管理，里面改不了，这一步跳过。"
    return 2
  fi
  if [ "$(_d D_ZRAM no)" = "yes" ]; then
    echo "已启用 ZRAM 内存兜底，保留现状，不叠加第二种机制。"
    return 0
  fi
  if ! _exec_is_number "$mem"; then
    echo "无法确认内存大小，内存兜底这一步跳过。"
    return 2
  fi
  if _exec_is_number "$swap_mb" && [ "$swap_mb" -gt 0 ]; then
    # 已有 swap 且不算太小（至少内存一半、上限 1G）就保留
    local reasonable=$((mem / 2))
    [ "$reasonable" -gt 1024 ] && reasonable=1024
    if [ "$swap_mb" -ge "$reasonable" ]; then
      echo "已有 ${swap_mb} MB Swap，大小合理，保留现状。"
      return 0
    fi
    echo "已有 Swap 只有 ${swap_mb} MB，偏小，继续评估补充兜底。"
  fi
  if [ "$mem" -gt 4096 ]; then
    if _exec_is_number "$oom" && [ "$oom" -gt 0 ]; then
      echo "内存不小但有 OOM（内存不够杀进程）记录，继续配置兜底。"
    else
      echo "内存 ${mem} MB 且没有内存不够的证据，保持现状，不硬加 Swap。"
      return 2
    fi
  fi
  # 小内存优先 ZRAM：装得上就用，装不上退回 swapfile
  if [ "$mem" -le 2048 ]; then
    if _step_swap_zram "$mem"; then
      return 0
    fi
    echo "ZRAM 没配成，评估 swapfile 兜底（先查文件系统兼容与磁盘余量）。"
    _EXEC_STEP_FAIL_CLASS=""
  fi
  # swapfile 文件系统兼容：btrfs 上 swapfile 需专用子卷、关压缩与
  # 写时复制，自动创建容易建出不能用或拖慢的文件，不自动建；
  # 类型不明同样不建，先确认再说
  case "$(_d D_ROOT_FS unknown)" in
    btrfs)
      _EXEC_STEP_STATE="blocked"
      echo "暂不处理（已拦截）：根文件系统是 btrfs，swapfile 有额外限制（专用子卷、关压缩与写时复制），不自动创建。"
      echo "可选：改用 ZRAM，或人工按 btrfs 要求建专用子卷后再建 swapfile。fstab 已有 Swap 行：$(_d D_FSTAB_SWAP unknown)。"
      _exec_hist "swap" "blocked" "btrfs 不自动建 swapfile"
      return 2
      ;;
    unknown|'')
      _EXEC_STEP_STATE="unknown"
      echo "无法确认根文件系统类型，swapfile 兼容性不明，这一步先不建。确认文件系统后重跑即可。"
      _exec_hist "swap" "blocked" "根文件系统 unknown，不建 swapfile"
      return 2
      ;;
  esac
  # swapfile 大小：min(内存, 2048MB)，且不超过可用磁盘的 25%
  size_mb="$mem"
  [ "$size_mb" -gt 2048 ] && size_mb=2048
  free_gb=$(_d D_DISK_FREE_GB unknown)
  if ! _exec_is_number "$free_gb"; then
    _EXEC_STEP_STATE="unknown"
    echo "无法确认磁盘余量，不盲目创建 swapfile 占空间。先确认可用空间后重跑。"
    _exec_hist "swap" "blocked" "磁盘余量 unknown，不建 swapfile"
    return 2
  fi
  if [ "$free_gb" -lt 1 ]; then
    echo "可用磁盘不到 1G，先清理空间再考虑 Swap，这一步跳过。"
    return 2
  fi
  # 大小不超过可用空间四分之一，留足余量给系统与业务
  local cap_mb=$((free_gb * 256))
  [ "$size_mb" -gt "$cap_mb" ] && size_mb="$cap_mb"
  echo "磁盘余量检查：可用约 ${free_gb} GB，根文件系统 $(_d D_ROOT_FS unknown)，swapfile 定 ${size_mb} MB（不超过可用空间四分之一）。"
  if [ "$size_mb" -lt 128 ]; then
    echo "算出的 Swap 太小（${size_mb} MB），没有意义，这一步跳过。"
    return 2
  fi
  path=$(sysroot_path /swapfile)
  if [ -e "$path" ]; then
    echo "已存在 /swapfile 文件，为避免覆盖未知文件，这一步跳过，请先人工确认。"
    return 2
  fi
  _exec_guard_write_path "$path" || return 1
  echo "创建 ${size_mb} MB swapfile 作为内存兜底（内存不够时避免程序被系统杀掉）。"
  if ! fallocate -l "${size_mb}M" "$path" 2>/dev/null; then
    echo "fallocate 创建失败，改用 dd 创建（稍慢）。"
    if ! dd if=/dev/zero of="$path" bs=1M count="$size_mb" status=none 2>/dev/null; then
      echo "swapfile 创建失败，正在清理。"
      rm -f "$path"
      [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
      _exec_hist "swap" "fail" "swapfile 创建失败"
      return 1
    fi
  fi
  chmod 600 "$path" 2>/dev/null
  if ! mkswap "$path" >/dev/null 2>&1 || ! swapon "$path" 2>/dev/null; then
    echo "启用 swapfile 失败，正在清理。"
    swapoff "$path" >/dev/null 2>&1 || true
    rm -f "$path"
    [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_hist "swap" "fail" "mkswap/swapon 失败，已清理"
    return 1
  fi
  if ! grep -q "$path" "$(sysroot_path /proc/swaps)" 2>/dev/null; then
    echo "验证失败：系统 Swap 列表里没有新文件，正在关闭并删除。"
    swapoff "$path" >/dev/null 2>&1 || true
    rm -f "$path"
    [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_hist "swap" "rollback" "验证失败，已关闭并删除 swapfile"
    return 1
  fi
  # 写 fstab 让重启后自动启用；带 # vpsdazi 标记，方便以后识别和撤销。
  # 持久化验证到「fstab 行已写入且字段正确」为止；是否真能开机自动
  # 启用要重启后看 swapon --show，本次不重启、不冒充已验证重启。
  fstab=$(sysroot_path /etc/fstab)
  fstab_backup=$(backup_file "$fstab" "swap") || fstab_backup="none"
  if grep -Eq '^/swapfile[[:space:]]+none[[:space:]]+swap[[:space:]]+sw[[:space:]]+0[[:space:]]+0' "$fstab" 2>/dev/null; then
    echo "fstab 里已有 /swapfile 的 Swap 持久化行并已核对字段，不重复添加。"
  else
    content=""
    [ -f "$fstab" ] && content=$(cat "$fstab")
    [ -n "$content" ] && content="${content}
"
    content="${content}/swapfile none swap sw 0 0 # vpsdazi
"
    if ! _exec_write_file "$fstab" "swap" 644 "$content"; then
      echo "写 fstab 失败，正在关闭并删除 swapfile、还原 fstab。"
      swapoff "$path" >/dev/null 2>&1 || true
      rm -f "$path"
      _exec_restore_file "$fstab" "$fstab_backup" "swap"
      _exec_class_after_restore
      [ -e "$path" ] && _EXEC_STEP_FAIL_CLASS="unconfirmed"
      return 1
    fi
    if ! grep -Eq '^/swapfile[[:space:]]+none[[:space:]]+swap[[:space:]]+sw[[:space:]]+0[[:space:]]+0[[:space:]]+# vpsdazi' "$fstab" 2>/dev/null; then
      echo "验证失败：fstab 里没找到预期的 Swap 持久化行，正在关闭并删除 swapfile、还原 fstab。"
      swapoff "$path" >/dev/null 2>&1 || true
      rm -f "$path"
      _exec_restore_file "$fstab" "$fstab_backup" "swap"
      _exec_class_after_restore
      [ -e "$path" ] && _EXEC_STEP_FAIL_CLASS="unconfirmed"
      _exec_hist "swap" "rollback" "fstab 持久化行验证失败"
      return 1
    fi
    echo "fstab 持久化已验证：/swapfile 行字段正确，重启后应自动启用。"
  fi
  managed_record "$path" "none" "size:${size_mb}M" "swap" || true
  _exec_hist "swap" "swapfile" "已启用 ${size_mb} MB /swapfile 并写入 fstab"
  _EXEC_STEP_STATE="success_verified"
  echo "内存兜底已启用：${size_mb} MB swapfile，现在已生效，fstab 持久化行已验证。"
  echo "重启验证说明：这次没有重启，重启后请跑 swapon --show（或看 /proc/swaps）确认 /swapfile 已自动启用；没启用先查 fstab 那行，不要重复建文件。"
  echo "想撤销：swapoff /swapfile，删掉 fstab 里带 # vpsdazi 的那行，再删 /swapfile。"
  return 0
}

# ZRAM 子步：装 systemd-zram-generator、验配置语法与服务存在、启动、验证。
# 各版本配置键以 zram-size/compression-algorithm 为通用写法；装完先确认
# 生成器服务 systemd-zram-setup@zram0 真的存在（systemctl cat 能读到），
# 不存在就不硬启动。装上的包不卸载（部分保留）；配置还原并验证。失败返回 1。
_step_swap_zram() {
  local mem="$1" size_mb path content backup swaps
  size_mb=$((mem / 2))
  [ "$size_mb" -lt 128 ] && size_mb=128
  [ "$size_mb" -gt 2048 ] && size_mb=2048
  echo "内存较小，优先用 ZRAM（压缩内存做兜底，不占硬盘、速度快）。"
  if ! DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y systemd-zram-generator; then
    echo "systemd-zram-generator 安装失败（已装上的部分保留，不卸载）。"
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_hist "swap" "fail" "zram 包安装失败，部分保留"
    return 1
  fi
  path=$(sysroot_path /etc/systemd/zram-generator.conf)
  content="[zram0]
zram-size = $size_mb
compression-algorithm = zstd
"
  if ! _exec_write_file "$path" "swap" 644 "$content"; then
    echo "写 ZRAM 配置失败（包已装上并保留，属部分修改保留）。"
    _EXEC_STEP_FAIL_CLASS="partial"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  # 配置语法自查：两行键值必须原样在文件里（防写入截断/格式漂移）
  if ! grep -qx "zram-size = $size_mb" "$path" 2>/dev/null || \
     ! grep -qx "compression-algorithm = zstd" "$path" 2>/dev/null; then
    echo "ZRAM 配置语法自查失败，正在还原配置（包已装上并保留，属部分修改保留）。"
    _exec_restore_file "$path" "$backup" "swap"
    _EXEC_STEP_FAIL_CLASS="partial"
    [ "$_EXEC_RESTORE_VERIFIED" = "yes" ] || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    return 1
  fi
  systemctl daemon-reload >/dev/null 2>&1 || true
  # 服务存在验证：生成器按配置生成的 unit 必须能被 systemctl 读到；
  # 读不到说明这个版本的包/生成器没就绪，不硬启动、不冒充已启用
  if ! systemctl cat systemd-zram-setup@zram0.service >/dev/null 2>&1; then
    echo "ZRAM 服务不存在或读不到（systemd-zram-setup@zram0），这个版本的生成器未就绪，正在还原配置（包保留，属部分修改保留）。"
    _exec_restore_file "$path" "$backup" "swap"
    systemctl daemon-reload >/dev/null 2>&1 || true
    _EXEC_STEP_FAIL_CLASS="partial"
    [ "$_EXEC_RESTORE_VERIFIED" = "yes" ] || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_hist "swap" "fail" "zram 服务不存在，配置已还原"
    return 1
  fi
  if ! systemctl start systemd-zram-setup@zram0.service; then
    echo "ZRAM 启动失败，正在还原配置（包已装上并保留，属部分修改保留）。"
    _exec_restore_file "$path" "$backup" "swap"
    systemctl daemon-reload >/dev/null 2>&1 || true
    _EXEC_STEP_FAIL_CLASS="partial"
    [ "$_EXEC_RESTORE_VERIFIED" = "yes" ] || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    return 1
  fi
  if ! systemctl is-active systemd-zram-setup@zram0.service >/dev/null 2>&1; then
    echo "验证失败：ZRAM 服务启动后不在运行，正在停掉并还原配置（包保留，属部分修改保留）。"
    systemctl stop systemd-zram-setup@zram0.service >/dev/null 2>&1 || true
    _exec_restore_file "$path" "$backup" "swap"
    systemctl daemon-reload >/dev/null 2>&1 || true
    _EXEC_STEP_FAIL_CLASS="partial"
    [ "$_EXEC_RESTORE_VERIFIED" = "yes" ] || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    return 1
  fi
  swaps=$(sysroot_path /proc/swaps)
  if ! grep -q 'zram' "$swaps" 2>/dev/null; then
    echo "验证失败：Swap 列表里没有 zram，正在停掉并还原配置（包保留，属部分修改保留）。"
    systemctl stop systemd-zram-setup@zram0.service >/dev/null 2>&1 || true
    _exec_restore_file "$path" "$backup" "swap"
    systemctl daemon-reload >/dev/null 2>&1 || true
    _EXEC_STEP_FAIL_CLASS="partial"
    [ "$_EXEC_RESTORE_VERIFIED" = "yes" ] || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    return 1
  fi
  _exec_hist "swap" "zram" "已启用 ${size_mb} MB ZRAM（语法与服务已验证）"
  _EXEC_STEP_STATE="success_verified"
  echo "内存兜底已启用：${size_mb} MB ZRAM（配置语法、服务存在与运行、Swap 列表三处已验证）。"
  echo "重启验证说明：配置在 /etc/systemd/zram-generator.conf，重启后服务应自动生成；重启后跑 swapon --show 确认有 /dev/zram0。"
  echo "想撤销：systemctl stop systemd-zram-setup@zram0，删掉 /etc/systemd/zram-generator.conf。"
  return 0
}

# ---------- 普通步：BBR ----------

# 内核支持才启用原生 BBR（不换内核、不套参数表，只写拥塞控制与队列
# 两项）。常用调优（不保证每条线路都改善）默认直接开、不用单独提示；内核不支持/容器不适用
# 不判失败；不承诺改善跨境延迟或速度。失败删配置并恢复原值。
step_bbr() {
  local path content backup old_cc old_qdisc current
  if [ "$(_d D_TCPFIT no)" = "yes" ]; then
    _EXEC_STEP_STATE="blocked"
    echo "检测到 tcpfit 痕迹：BBR/TCP 参数可能由 tcpfit 管理，搭子不自动接管覆盖。用 tcpfit 自身快照/回滚，搭子只记录验收。"
    _exec_hist "bbr" "blocked" "tcpfit 所有权，不接管 BBR"
    return 2
  fi
  if [ "$(_d D_BBR unknown)" = "bbr" ]; then
    _EXEC_STEP_STATE="already_ok"
    echo "已启用 BBR，保持现状。"
    return 0
  fi
  if _exec_is_container; then
    echo "容器环境改不了宿主机的网络算法，这一步跳过。"
    return 2
  fi
  if [ "$(_d D_BBR_AVAILABLE unknown)" != "yes" ]; then
    echo "无法确认内核支持 BBR（或明确不支持），这一步跳过，不换内核硬上。"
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
  echo "启用 BBR（当前算法：$old_cc，队列：$old_qdisc）。BBR 对很多场景有价值，但不保证每条线路都改善；改拥塞算法和默认队列 fq，不承诺跨境延迟或速度。只写一个配置片段，方便撤销。"
  if ! _exec_write_file "$path" "bbr" 644 "$content"; then
    echo "写 BBR 配置失败，没有生效。"
    _EXEC_STEP_FAIL_CLASS="restored"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  sysctl -p "$path" >/dev/null 2>&1 || true
  current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  if [ "$current" != "bbr" ]; then
    echo "验证失败：当前算法仍是 ${current:-无法确认}，正在还原配置和原算法。"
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
      echo "还原后当前算法是 ${current:-无法确认}（原 $old_cc），恢复结果未确认，请手动核对。"
    fi
    _exec_hist "bbr" "rollback" "验证失败，恢复 $old_cc 结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  _EXEC_STEP_STATE="success_verified"
  local cur_qdisc
  cur_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  if [ "$cur_qdisc" != "fq" ]; then
    echo "注意：BBR 已生效，但默认队列是 ${cur_qdisc:-无法确认}（预期 fq），这一项未验证，不标已完成验证。"
    _EXEC_STEP_STATE="unknown"
    _EXEC_STEP_DETAIL="BBR 已生效，qdisc 未验证（当前 ${cur_qdisc:-unknown}）"
  fi
  _exec_hist "bbr" "enable" "$old_cc -> bbr, qdisc $old_qdisc -> ${cur_qdisc:-unknown}"
  echo "BBR 已启用（实际效果取决于线路，不保证跨境变快）。想撤销：删掉 /etc/sysctl.d/99-vpsdazi-bbr.conf 后重启，或改回原算法 $old_cc。"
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
  unit="vpsdazi-ssh-restore-$(date '+%Y%m%d%H%M%S')"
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
  restore_cmd="$restore_cmd; printf '%s|$module|timed-restore-fired|自动恢复已执行，核验结果：%s\\n' \"\$(date '+%Y-%m-%d %H:%M:%S')\" \"\$_v\" >> '$hist' 2>/dev/null || true; rm -f '$(state_dir)/ssh-restore.state' 2>/dev/null || true"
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
    echo "armed_at=$(date '+%Y-%m-%d %H:%M:%S')"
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
_exec_ssh_port_rollback() {
  local conf="$1" backup="$2" new_port="$3" ufw_added="$4" reload_ok=no
  _exec_ssh_safety_net_cancel "ssh-port" || true
  _exec_restore_file "$conf" "$backup" "ssh-port"
  if _exec_ssh_reload; then reload_ok=yes; fi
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

# ---------- 危险步：改 SSH 端口（双监听，绝不关旧端口） ----------

# 新端口与旧端口同时监听；UFW 已启用时先放行新端口。
# 旧端口保留，验证新端口登录成功后由用户再回来关旧端口，本步绝不关。
step_ssh_port() {
  local old_ports new_port conf content backup p listen_rc ufw_added=no
  _exec_ssh_chain_reset
  old_ports=$(_d D_SSH_PORTS unknown)
  if [ "$old_ports" = "unknown" ] || [ -z "$old_ports" ]; then
    echo "拒绝执行：无法确认 SSH 当前监听端口。不知道旧端口就改，"
    echo "没法保证旧入口保留，可能把自己锁在外面。"
    return 2
  fi
  if [ "$(_d D_SSH_SOCKET unknown)" = "yes" ]; then
    _EXEC_STEP_STATE="blocked"
    echo "暂不支持：这台机器用 ssh.socket 激活 SSH，监听端口由 socket unit 决定，"
    echo "只改 sshd_config 的 Port 不会生效。搭子还没做 socket drop-in 改法，"
    echo "这一步明确不做（安全失败，不假装改了）。要改请人工给 ssh.socket 加"
    echo "ListenStream drop-in 并 daemon-reload 后验证新旧端口，再关旧端口。"
    return 2
  fi
  if ! _exec_is_tty; then
    echo "改 SSH 端口需要交互终端，这一步跳过。"
    return 2
  fi
  echo "当前 SSH 端口：$old_ports。改端口会新旧双监听，旧端口不会关。"
  printf '输入新端口（1024-65535，直接回车=跳过）：'
  IFS= read -r new_port || return 2
  if [ -z "$new_port" ]; then
    echo "已跳过改端口。"
    return 2
  fi
  if ! _exec_is_number "$new_port" || [ "$new_port" -lt 1024 ] || [ "$new_port" -gt 65535 ]; then
    echo "端口不合法：$new_port（要 1024-65535 的数字），没有做任何修改。"
    return 2
  fi
  case ",$old_ports," in
    *",$new_port,"*)
      echo "新端口和现有端口相同，不需要改。"
      return 0
      ;;
  esac
  case ",$(_d D_LISTENERS unknown)," in
    *",$new_port,"*)
      echo "端口 $new_port 已被其他程序监听，换一个再试。没有做任何修改。"
      return 2
      ;;
  esac
  if ! confirm_danger "将让 SSH 同时监听旧端口 $old_ports 和新端口 $new_port，确定吗？"; then
    return 2
  fi
  conf=$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi-port.conf)
  _exec_ssh_snapshot_peers "${old_ports},${new_port}"
  local pre_backup="none" fw_undo_pre=""
  if [ -f "$conf" ]; then pre_backup=$(backup_file "$conf" "ssh-port") || pre_backup="none"; fi
  [ "$(_d D_FW unknown)" = "ufw-active" ] && fw_undo_pre="ufw delete allow $new_port/tcp 2>/dev/null || true"
  if ! _exec_ssh_safety_net_arm "$conf" "$pre_backup" "ssh-port" "$fw_undo_pre"; then
    _EXEC_STEP_STATE="blocked"
    return 2
  fi
  if [ "$(_d D_FW unknown)" = "ufw-active" ]; then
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
  # Port 指令会累积；把旧端口也写进来，保证双监听（只写新端口会关掉默认旧端口）
  content="# vpsdazi：SSH 双监听（旧端口保留，验证新端口后再手动关旧）
"
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a olds=($old_ports)
  IFS="$old_ifs"
  for p in "${olds[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" && content="${content}Port $p
"
  done
  content="${content}Port $new_port
"
  conf=$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi-port.conf)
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
  if ! _exec_ssh_reload; then
    echo "SSH 服务 reload 失败，正在还原配置并再次 reload。"
    _exec_ssh_port_rollback "$conf" "$backup" "$new_port" "$ufw_added"
    if [ "$_EXEC_STEP_FAIL_CLASS" = "restored" ]; then
      echo "配置已还原并验证，旧端口 $old_ports 仍可用。"
    elif [ "$_EXEC_STEP_FAIL_CLASS" != "partial" ]; then
      echo "恢复结果未确认：请不要关这个窗口，先确认旧端口 $old_ports 还能登录。"
    fi
    return 1
  fi
  if ! sshd -T 2>/dev/null | grep -q "^port $new_port\$"; then
    echo "验证失败：有效配置（sshd -T）里没有新端口 $new_port，正在还原配置。"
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
  echo "SSH 现在同时监听旧端口 $old_ports 和新端口 $new_port。"
  echo "请另外开一个终端（第二条独立连接），用新端口试登录：ssh -p $new_port 用户名@服务器地址"
  echo "确认新端口能登录后，再回来关旧端口（删掉配置里的旧 Port 行）；本步没有关旧端口。"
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
  return 0
}

# ---------- 危险步：UFW 防火墙 ----------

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
  echo "暂不处理（已拦截）：$1。只预览不自动接管。"
  echo "人话解释：监听 127.0.0.1 的服务只能本机访问、外面连不进来；监听 0.0.0.0 的服务外面能连，"
  echo "开防火墙前要逐个确认该不该放行。UFW 是这台机器自己的防火墙，云安全组是服务商在机器外面"
  echo "的另一道门，两边都要放行才能连通；只改一边还连不上，不一定是配错了。"
  _exec_ufw_preview
  echo "本次不自动启用 UFW 的「默认拒绝入站」，也不会一句确认就接管："
  echo "先逐个确认这些端口是什么业务、该不该对外、绑定的是仅本机还是所有地址，再决定放行清单。"
  echo "注意 Docker 发布端口可能绕过 UFW 常规规则，开了 UFW 也不等于容器端口已被拦住；"
  echo "确认完业务端口后，可手动用 ufw allow 端口/tcp 逐项放行再启用，或回来重跑一条龙。"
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
  unit="vpsdazi-ufw-restore-$(date '+%Y%m%d%H%M%S')"
  hist="$(state_dir)/history.log"
  restore_cmd="ufw disable; printf '%s|ufw|timed-restore-fired|10 分钟自动关闭 UFW 已执行\\n' \"\$(date '+%Y-%m-%d %H:%M:%S')\" >> '$hist' 2>/dev/null || true"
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

# SSH 入口未确认就拒绝；Docker 发布/未知监听拦截不接管；
# 先放行 SSH，再设默认策略，最后启用。原本已启用则只补 SSH 放行。
step_ufw() {
  local ports confidence p status was_active=0
  ports=$(_d D_SSH_PORTS unknown)
  confidence=$(_d D_SSH_PORTS_CONFIDENCE unknown)
  if [ "$ports" = "unknown" ] || [ -z "$ports" ] || [ "$confidence" != "confirmed" ]; then
    _EXEC_STEP_STATE="blocked"
    echo "拒绝执行：SSH 入口证据不完整（端口：$ports，置信度：$confidence，partial 也不启用）。"
    echo "不知道 SSH 入口就开防火墙，可能把自己锁在外面。先确认端口再来。"
    _exec_ufw_preview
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
      echo "拒绝执行：SSH 端口数据不合法（$ports），先确认再来。"
      return 2
    fi
  done
  if [ "$(_d D_FW unknown)" != "ufw-active" ]; then
    if _exec_ufw_block_reason >/dev/null; then
      _EXEC_STEP_STATE="$_EXEC_UFW_BLOCK_STATE"
      _exec_ufw_blocked_notice "$_EXEC_UFW_BLOCK_REASON"
      return 2
    fi
  fi
  if ! command -v ufw >/dev/null 2>&1; then
    echo "UFW 还没装，先安装（只装 ufw 一个包）。"
    if ! DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y ufw; then
      echo "UFW 安装失败，这一步中止（已装上的部分保留，不卸载）。"
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_hist "ufw" "fail" "apt 安装 ufw 失败，部分保留"
      return 1
    fi
    _exec_hist "ufw" "install" "apt-get install -y ufw"
  fi
  status=$(ufw status 2>/dev/null | head -n 1)
  case "$status" in
    *"Status: inactive"*) was_active=0 ;;
    *"Status: active"*) was_active=1 ;;
    *)
      if [ "$(_d D_FW unknown)" = "ufw-active" ]; then was_active=1; else was_active=0; fi
      ;;
  esac
  if [ "$was_active" -eq 1 ]; then
    echo "UFW 已经启用，只补 SSH 放行规则并验证，不动其他规则、不改默认策略、不接管现有策略。"
    _exec_ufw_preview
    if ! confirm_yes "给 SSH 端口 $ports 补放行规则吗？"; then
      return 2
    fi
  else
    # 状态复核后确认原本未启用，再拦一次（检测字段可能与实际状态不一致）：
    # Docker/未知业务/自定义规则/NAT 不明等任一成立，只预览不接管，
    # 不给「一句确认启用默认拒绝」的机会
    if _exec_ufw_block_reason >/dev/null; then
      _EXEC_STEP_STATE="$_EXEC_UFW_BLOCK_STATE"
      _exec_ufw_blocked_notice "$_EXEC_UFW_BLOCK_REASON"
      return 2
    fi
    _exec_ufw_preview
    if ! confirm_danger "将启用 UFW：先放行 SSH 端口 $ports，再默认拒绝其他入站（不默认开 80/443）。确定吗？"; then
      return 2
    fi
    # 启用前先挂限时回退；没有安全网要再次危险确认，不假装有保护
    _exec_ufw_timed_disable; local timer_rc=$?
    if [ "$timer_rc" -ne 0 ]; then
      _EXEC_STEP_STATE="blocked"
      echo "拒绝启用 UFW：没有可信的限时自动回退安全网。只读建议：先确认云控制台救援可用，再人工启用并新终端验证。"
      return 2
    fi
  fi
  # 顺序不能乱：先放行 SSH，再设默认策略，最后启用。
  # 已启用时不扩大来源：已有该端口放行（含限制来源）就不新增 Anywhere 规则。
  local existing_rules=""
  [ "$was_active" -eq 1 ] && existing_rules=$(ufw status 2>/dev/null)
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    if [ "$was_active" -eq 1 ] && printf '%s\n' "$existing_rules" | grep -Eq "^${p}(/tcp)?[[:space:]].*ALLOW"; then
      echo "SSH 端口 $p 已有放行规则，保持原来源范围，不新增放行、不扩大来源。"
      continue
    fi
    if ! ufw allow "$p/tcp"; then
      echo "放行 SSH 端口 $p 失败，这一步中止：启用状态未改，但先前写入的放行规则保留（部分修改保留，需检查）。"
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_hist "ufw" "fail" "ufw allow $p/tcp 失败，部分保留"
      return 1
    fi
  done
  if [ "$was_active" -eq 0 ]; then
    if ! ufw default deny incoming || ! ufw default allow outgoing; then
      echo "设置默认策略失败，正在关闭 UFW 并验证。"
      _exec_ufw_rollback_disable
      _exec_hist "ufw" "rollback" "默认策略失败，恢复结果：$_EXEC_STEP_FAIL_CLASS"
      return 1
    fi
    if ! ufw --force enable; then
      echo "启用 UFW 失败，正在关闭 UFW 并验证。"
      _exec_ufw_rollback_disable
      _exec_hist "ufw" "rollback" "enable 失败，恢复结果：$_EXEC_STEP_FAIL_CLASS"
      return 1
    fi
  fi
  # 验证：状态 active 且规则里有每个 SSH 端口的放行
  local status_out
  status_out=$(ufw status 2>/dev/null)
  if ! printf '%s\n' "$status_out" | grep -q 'Status: active'; then
    echo "验证失败：UFW 没有处于启用状态。"
    if [ "$was_active" -eq 0 ]; then
      echo "正在关闭 UFW 并验证。"
      _exec_ufw_rollback_disable
    else
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
      echo "恢复结果未确认：UFW 原本已启用但现在状态异常，请先确认 SSH 还能登录。"
    fi
    _exec_hist "ufw" "rollback" "验证未 active，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    if ! printf '%s\n' "$status_out" | grep -Eq "^${p}(/tcp)?[[:space:]].*ALLOW"; then
      echo "验证失败：UFW 规则里没有 SSH 端口 $p 的放行。"
      if [ "$was_active" -eq 0 ]; then
        echo "正在关闭 UFW 并验证，避免锁死 SSH。"
        _exec_ufw_rollback_disable
      else
        _EXEC_STEP_FAIL_CLASS="unconfirmed"
        echo "恢复结果未确认：UFW 已启用但缺 SSH 放行，请不要关这个窗口，先补放行或确认 SSH 入口。"
      fi
      _exec_hist "ufw" "rollback" "规则缺 SSH $p 放行，恢复结果：$_EXEC_STEP_FAIL_CLASS"
      return 1
    fi
  done
  _EXEC_STEP_STATE="success_verified"
  _exec_hist "ufw" "enable" "SSH 放行 $ports，默认拒绝入站"
  if [ "$was_active" -eq 1 ]; then echo "UFW 原本已启用：SSH 放行已核对，默认策略未改（入站默认 $(_d D_FW_DEFAULT_IN unknown)），不宣称默认拒绝。"; else echo "UFW 已启用：SSH 端口 $ports 已放行，其他入站默认拒绝。"; fi
  echo "注意：云厂商安全组是另一层，UFW 开了不等于云端也放行；"
  echo "以后开新服务记得先 ufw allow 端口/tcp。想关闭：ufw disable。"
  if [ "$was_active" -eq 0 ] && [ -n "${_EXEC_UFW_TIMER_UNIT:-}" ]; then
    echo "现在另外开一个终端，新建 SSH 连接验证还能登录（现有连接不断不算验证）。"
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

# ---------- 危险步：Fail2ban ----------

# 与认证方式联动：密码开着建议装、已关可选单独问、已有运行保持现状
# 不覆盖、认证无法确认先查不装。jail 带真实 SSH 端口；ignoreip 只含
# 本机回环，当前会话的动态 IP 不写永久白名单（IP 变了白名单既失效
# 又给陌生人留后门；固定 IP 要白名单请人工确认后自己加）。
# 装上的包不卸载（部分保留），jail 配置还原并验证。
step_fail2ban() {
  local ports p port_csv session_ip ignoreip conf content backup was_active=0 installed_now=0
  ports=$(_d D_SSH_PORTS unknown)
  if [ "$ports" = "unknown" ] || [ -z "$ports" ]; then
    echo "拒绝执行：无法确认 SSH 实际监听端口，Fail2ban 盯错端口没有意义。"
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
    _exec_is_number "$p" || { echo "拒绝执行：SSH 端口数据不合法（$ports）。"; return 2; }
    [ -n "$port_csv" ] && port_csv="${port_csv},"
    port_csv="${port_csv}${p}"
  done
  if [ "$(_d D_FAIL2BAN unknown)" = "active" ]; then
    was_active=1
    # 已有就保持：不重写 jail、不覆盖用户现有配置，只验它在盯 SSH
    if command -v fail2ban-client >/dev/null 2>&1 && fail2ban-client status sshd >/dev/null 2>&1; then
      _EXEC_STEP_STATE="already_ok"
      echo "Fail2ban 已运行且在盯 SSH（端口 $port_csv），已有就保持现状，不覆盖现有配置。"
      _exec_hist "fail2ban" "keep" "已运行，保持现状"
      return 0
    fi
    _EXEC_STEP_STATE="unknown"
    echo "Fail2ban 显示已运行，但无法确认它在盯 SSH jail；先人工查 fail2ban-client status，不覆盖现有配置。"
    _exec_hist "fail2ban" "blocked" "已运行但 jail 状态无法确认"
    return 2
  fi
  if [ "$(_d D_SSH_PASSWORD unknown)" = "unknown" ]; then
    _EXEC_STEP_STATE="unknown"
    echo "无法确认 SSH 认证方式（密码登录开没开），先查清再决定装不装 Fail2ban，这一步不装。"
    _exec_hist "fail2ban" "blocked" "认证方式 unknown，先查再决定"
    return 2
  fi
  if [ "$(_d D_SSH_PASSWORD unknown)" = "yes" ]; then
    echo "SSH 密码登录开着，建议启用 Fail2ban 挡住反复试密码的来源。"
    if ! confirm_danger "安装并启用 Fail2ban 保护 SSH（端口 $port_csv）吗？"; then
      return 2
    fi
  else
    echo "SSH 密码登录已关闭，Fail2ban 只是可选补充，不强装。"
    if ! confirm_danger "仍要安装并启用 Fail2ban（端口 $port_csv）吗？"; then
      return 2
    fi
  fi
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    echo "安装 fail2ban（只装这一个包）。"
    if ! DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y fail2ban; then
      echo "fail2ban 安装失败，这一步中止（已装上的部分保留，不卸载）。"
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_hist "fail2ban" "fail" "apt 安装失败，部分保留"
      return 1
    fi
    installed_now=1
    _exec_hist "fail2ban" "install" "apt-get install -y fail2ban"
  fi
  # 动态 IP 不永久白名单：只白名单本机回环。当前会话 IP 若是动态的，
  # 写进 ignoreip 后 IP 一变，白名单就变成给陌生人的免封后门；
  # 提醒用户用密钥登录、别反复试错，固定 IP 再人工加白名单。
  session_ip=""
  if [ -n "${SSH_CONNECTION:-}" ]; then
    session_ip=$(printf '%s' "$SSH_CONNECTION" | awk '{print $1}')
    if ! printf '%s' "$session_ip" | grep -Eq '^[0-9a-fA-F.:]+$'; then
      session_ip=""
    fi
  fi
  ignoreip="127.0.0.1/8 ::1"
  if [ -n "$session_ip" ]; then
    echo "当前会话来源 IP 是 $session_ip，不写进永久白名单（动态 IP 变了会留后门）。"
    echo "请用密钥登录、不要反复输错密码；来源是固定 IP 且确需白名单时，人工确认后再自己加进 ignoreip。"
  fi
  conf=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  content="# vpsdazi：SSH 防护（5 次失败封 1 小时，白名单只含本机回环，动态 IP 不永久白名单）
[sshd]
enabled = true
port = $port_csv
backend = systemd
maxretry = 5
bantime = 1h
ignoreip = $ignoreip
"
  if ! _exec_write_file "$conf" "fail2ban" 644 "$content"; then
    echo "写入 Fail2ban 配置失败，没有生效。"
    if [ "$installed_now" -eq 1 ]; then _EXEC_STEP_FAIL_CLASS="partial"; else _EXEC_STEP_FAIL_CLASS="restored"; fi
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! systemctl enable --now fail2ban; then
    echo "Fail2ban 启动失败，正在还原配置。"
    _exec_restore_file "$conf" "$backup" "fail2ban"
    if [ "$was_active" -eq 0 ]; then
      systemctl stop fail2ban >/dev/null 2>&1 || true
    fi
    if [ "$_EXEC_RESTORE_VERIFIED" != "yes" ]; then
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
    elif [ "$installed_now" -eq 1 ]; then
      _EXEC_STEP_FAIL_CLASS="partial"
      echo "配置已还原并验证；fail2ban 包已装上并保留（部分修改保留）。"
    else
      _EXEC_STEP_FAIL_CLASS="restored"
    fi
    return 1
  fi
  if ! fail2ban-client status sshd >/dev/null 2>&1; then
    echo "验证失败：Fail2ban 没有在盯 SSH，正在还原配置。"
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
      echo "配置已还原并验证；fail2ban 包已装上并保留（部分修改保留）。"
    else
      _EXEC_STEP_FAIL_CLASS="restored"
    fi
    _exec_hist "fail2ban" "rollback" "fail2ban-client status sshd 验证失败，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  _exec_hist "fail2ban" "enable" "sshd jail 端口 $port_csv，白名单 $ignoreip（动态 IP 未永久白名单）"
  _EXEC_STEP_STATE="success_verified"
  echo "Fail2ban 已启用：SSH 端口 $port_csv，5 次登录失败封 1 小时，白名单只含本机回环。"
  echo "查看状态：fail2ban-client status sshd；想撤销：删掉 /etc/fail2ban/jail.d/vpsdazi-sshd.local 后重启 fail2ban。"
  return 0
}

# ---------- 一条龙编排（计划驱动） ----------
# 唯一事实来源是 rules.sh 的 plan_actions 状态表：
# apply 只跑这些、optional 单独问、keep 保持现状、blocked/unknown 不自动跑并说明原因。
# 展示（五步摘要+三张清单）和执行读同一张表，保证说到做到。

_EXEC_PLAN_STATES=()
_EXEC_PLAN_KEYS=()
_EXEC_PLAN_TITLES=()
_EXEC_PLAN_REASONS=()

_exec_plan_build() {
  _EXEC_PLAN_STATES=(); _EXEC_PLAN_KEYS=(); _EXEC_PLAN_TITLES=(); _EXEC_PLAN_REASONS=()
  local state key title reason
  if command -v plan_actions >/dev/null 2>&1; then
    while IFS='|' read -r state key title reason; do
      [ -n "$key" ] || continue
      _EXEC_PLAN_STATES+=("$state"); _EXEC_PLAN_KEYS+=("$key")
      _EXEC_PLAN_TITLES+=("$title"); _EXEC_PLAN_REASONS+=("$reason")
    done <<EOF
$(plan_actions)
EOF
  elif command -v plan_generate >/dev/null 2>&1; then
    # 兼容兜底：只有 suggest/ok/later 时映射成状态（标题当键，执行时无对应步骤则只记录）
    local cat
    while IFS='|' read -r cat title reason; do
      [ -n "$title" ] || continue
      case "$cat" in
        suggest) state="apply" ;;
        ok) state="keep" ;;
        *) state="unknown" ;;
      esac
      _EXEC_PLAN_STATES+=("$state"); _EXEC_PLAN_KEYS+=("$title")
      _EXEC_PLAN_TITLES+=("$title"); _EXEC_PLAN_REASONS+=("$reason")
    done <<EOF
$(plan_generate)
EOF
  fi
}

_exec_step_fn() {
  case "$1" in
    apt-base) echo step_apt_base ;;
    apt-upgrade) echo step_apt_upgrade ;;
    timezone) echo step_timezone ;;
    journal) echo step_journal ;;
    swap) echo step_swap ;;
    bbr) echo step_bbr ;;
    ssh-pubkey) echo step_ssh_pubkey ;;
    ssh-password-off) echo step_ssh_password_off ;;
    ssh-port) echo step_ssh_port ;;
    ufw) echo step_ufw ;;
    fail2ban) echo step_fail2ban ;;
    *) echo "" ;;
  esac
}

_exec_step_phase() {
  case "$1" in
    ssh-pubkey|ssh-password-off|ssh-port|ufw|fail2ban) echo danger ;;
    *) echo normal ;;
  esac
}

# 步骤没自己分类时的默认失败类（按真实回滚能力）
_exec_step_fail_default() {
  # 无恢复校验证据默认恢复未确认，不按模块名推断回滚成功
  case "$1" in
    apt-base|apt-upgrade) echo partial ;;
    *) echo unconfirmed ;;
  esac
}

_exec_plan_list() { # 状态... 标题
  local want="$1" i found=0
  for i in "${!_EXEC_PLAN_KEYS[@]}"; do
    case " $want " in
      *" ${_EXEC_PLAN_STATES[$i]} "*)
        echo "  - ${_EXEC_PLAN_TITLES[$i]}：${_EXEC_PLAN_REASONS[$i]}"
        found=1
        ;;
    esac
  done
  [ "$found" -eq 1 ] || echo "  （无）"
}

# 五步前台摘要 + 将执行/保持/可选/暂不处理清单
_exec_print_plan() {
  local i normal_titles="" danger_titles=""
  for i in "${!_EXEC_PLAN_KEYS[@]}"; do
    if [ "$(_exec_step_phase "${_EXEC_PLAN_KEYS[$i]}")" = "normal" ]; then
      normal_titles="${normal_titles:+$normal_titles、}${_EXEC_PLAN_TITLES[$i]}"
    else
      danger_titles="${danger_titles:+$danger_titles、}${_EXEC_PLAN_TITLES[$i]}"
    fi
  done
  if declare -F ui_section >/dev/null 2>&1; then ui_section "一条龙五步（真实状态，无假百分比；原始输出见操作记录）"; else echo "---- 一条龙五步 ----"; fi
  echo "进度 [1/5] 检查：${D_OS_PRETTY:-未知系统}，保护模式 $(_d D_PROTECT_MODE no)，SSH 端口 $(_d D_SSH_PORTS)（置信度 $(_d D_SSH_PORTS_CONFIDENCE)），防火墙 $(_d D_FW)"
  echo "进度 [2/5] 方案：下面三张清单就是这次的执行计划，执行只按它走，不临时加项。"
  echo "进度 [3/5] 基础：${normal_titles:-（无）}"
  echo "进度 [4/5] 调优与安全：${danger_titles:-（无）}（危险项逐个确认，默认不做）"
  echo "进度 [5/5] 验收：重新检测一遍，给交接单（改了什么、备份在哪、怎么退）。"
  echo ""
  echo "【将执行】"
  _exec_plan_list "apply"
  echo "【保持现状】"
  _exec_plan_list "keep"
  echo "【可选，单独问你（默认不做）】"
  _exec_plan_list "optional"
  echo "【暂不处理（已拦截或无法确认，不自动执行）】"
  _exec_plan_list "blocked unknown"
  echo "----------------------------------------"
}

# 跑一步并记录结果；$1 显示名 $2 函数名 $3 步骤键 $4 计划状态
# apply+verify 的统一收口：步骤返回码+自报状态 -> 七态。
_EXEC_ANY_FAIL=0
_EXEC_LAST_FAIL_CLASS=""
_EXEC_LAST_STATE=""
_exec_run_step() {
  local name="$1" fn="$2" key="${3:-}" planned="${4:-apply}" rc class state
  echo ""
  echo ">>> $name"
  _EXEC_STEP_FAIL_CLASS=""
  _EXEC_STEP_STATE=""
  _EXEC_STEP_DETAIL=""
  "$fn"
  rc=$?
  case "$rc" in
    0)
      # 步骤自报 unknown（如 SSH 改动生效但六项验证未齐）必须保留，
      # 不许收口成 success_verified
      state="${_EXEC_STEP_STATE:-unknown}"
      case "$state" in success_verified|already_ok|unknown) ;; *) state="unknown" ;; esac
      ;;
    2)
      state="${_EXEC_STEP_STATE:-skipped}"
      case "$state" in skipped|blocked|already_ok|unknown) ;; *) state="skipped" ;; esac
      ;;
    *)
      class="${_EXEC_STEP_FAIL_CLASS:-$(_exec_step_fail_default "$key")}"
      _EXEC_LAST_FAIL_CLASS="$class"
      case "$class" in
        restored) state="failed_restored" ;;
        partial) state="failed_partial" ;;
        *) state="unknown" ;;
      esac
      echo "这一步失败的性质：$(_exec_state_label "$state")。"
      _EXEC_ANY_FAIL=1
      ;;
  esac
  _EXEC_LAST_STATE="$state"
  _exec_record_result "$name" "$state" "$key" "$planned" "$_EXEC_STEP_DETAIL"
  return $rc
}

# 操作前快照（验收对比表用）：关键字段真实检测值，缺失写 unknown
declare -A _EXEC_PRE_SNAPSHOT=()
_exec_snapshot_pre() {
  local key
  _EXEC_PRE_SNAPSHOT=()
  for key in D_TIMEZONE D_TIMESYNC D_JOURNAL_LIMIT D_SWAP_MB D_ZRAM D_BBR \
    D_SSH_PORTS D_SSH_PASSWORD D_SSH_PUBKEY D_FW D_FAIL2BAN D_PKG_MISSING \
    D_DISK_USED_PCT D_FAILED_SERVICES D_REBOOT_REQUIRED; do
    _EXEC_PRE_SNAPSHOT[$key]="${!key:-unknown}"
  done
}

# 操作前/后对比表：前=执行前检测，后=验收重新检测；关键项未验收明确标出
_exec_compare_table() {
  echo "操作前/后对比（真实检测填充，unknown=读不到不猜）："
  local row label key pre post verdict
  for row in "时区|D_TIMEZONE" "时间同步|D_TIMESYNC" "日志上限|D_JOURNAL_LIMIT" \
    "Swap MB|D_SWAP_MB" "ZRAM|D_ZRAM" "拥塞控制|D_BBR" "SSH端口|D_SSH_PORTS" \
    "SSH密码登录|D_SSH_PASSWORD" "SSH公钥登录|D_SSH_PUBKEY" "防火墙|D_FW" \
    "Fail2ban|D_FAIL2BAN" "缺失基础包|D_PKG_MISSING" "磁盘已用%|D_DISK_USED_PCT" \
    "失败服务|D_FAILED_SERVICES" "待重启|D_REBOOT_REQUIRED"; do
    label="${row%%|*}"; key="${row##*|}"
    pre="${_EXEC_PRE_SNAPSHOT[$key]:-unknown}"; post="${!key:-unknown}"
    if [ "$pre" = "unknown" ] || [ "$post" = "unknown" ]; then verdict="未验收（证据不足）"
    elif [ "$pre" = "$post" ]; then verdict="无变化"
    else verdict="已变化"; fi
    echo "  $label：$pre -> $post [$verdict]"
  done
  # 关键项目未验收明确结果
  local i key2 state
  for i in "${!_EXEC_RESULT_STATES[@]}"; do
    key2="${_EXEC_RESULT_KEYS[$i]}"; state="${_EXEC_RESULT_STATES[$i]}"
    case "$key2" in
      ssh-password-off|ssh-port|ufw)
        case "$state" in
          success_verified|already_ok) ;;
          *) echo "  关键项目未验收：$key2 结果为 $(_exec_state_label "$state")，不算验收通过，需按下一步核对。" ;;
        esac ;;
    esac
  done
}

# 一条龙：检测 -> 计划（五步摘要）-> 预检 -> 按计划执行 -> 验收交接。
# 普通 apply 整体确认一次；optional 单独问；危险项逐个确认；
# 失败按三分类决定继续问法，恢复未确认直接暂停后续危险项。
_run_oneclick_locked() {
  local i state key title reason fn phase rc
  local batch_asked=0 batch_ok=0 normal_stopped=0 danger_stopped=0
  exec_banner
  _EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
  _EXEC_ANY_FAIL=0
  _EXEC_APT_UPDATED=""
  _EXEC_BATCH_CONFIRMED=""
  _EXEC_SAFETY_NET_UNVERIFIED=""
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  echo "VPS 搭子一条龙：先备份、后验证；失败如实分三类说明，不假称回滚；危险操作逐个确认，默认不做。"
  _exec_plan_build
  _exec_print_plan
  if ! exec_preflight; then
    echo "预检未通过：上面只是方案预览，没有执行任何修改。"
    return 1
  fi
  _exec_snapshot_pre
  if declare -F baseline_save >/dev/null 2>&1; then
    baseline_save pre >/dev/null 2>&1 || echo "警告：操作前基线保存失败，对比表仍用本次检测快照。"
  fi
  for i in "${!_EXEC_PLAN_KEYS[@]}"; do
    state="${_EXEC_PLAN_STATES[$i]}"; key="${_EXEC_PLAN_KEYS[$i]}"
    title="${_EXEC_PLAN_TITLES[$i]}"; reason="${_EXEC_PLAN_REASONS[$i]}"
    fn=$(_exec_step_fn "$key")
    phase=$(_exec_step_phase "$key")
    case "$state" in
      keep)
        echo ""
        echo ">>> $title：$(_exec_state_label already_ok)（$reason）"
        _exec_record_result "$title" "already_ok" "$key" "$state"
        continue
        ;;
      blocked|unknown)
        echo ""
        echo ">>> $title：$(_exec_state_label "$state")（$reason）"
        _exec_record_result "$title" "$state" "$key" "$state" "$reason"
        continue
        ;;
    esac
    # apply / optional
    if [ "$phase" = "normal" ] && [ "$normal_stopped" -eq 1 ]; then
      _exec_record_result "$title" "skipped" "$key" "$state" "前面的普通项失败后你选择停下"
      continue
    fi
    if [ "$phase" = "danger" ] && [ "$danger_stopped" -eq 1 ]; then
      _exec_record_result "$title" "unknown" "$key" "$state" "已暂停：上一步恢复结果未确认，或你选择停下"
      continue
    fi
    if [ -z "$fn" ]; then
      _exec_record_result "$title" "skipped" "$key" "$state" "没有对应的执行步骤"
      continue
    fi
    if [ "$phase" = "normal" ] && [ "$state" = "apply" ]; then
      if [ "$batch_asked" -eq 0 ]; then
        batch_asked=1
        echo ""
        echo "普通项里「将执行」的整体确认一次，逐个执行（新机已有包升级、BBR 都含在这次整体确认里，不再单独问；已有业务的升级单独问）。"
        _exec_apt_upgrade_preview || true
        if confirm_yes "开始执行上面【将执行】的普通项吗？"; then
          batch_ok=1
          _EXEC_BATCH_CONFIRMED="yes"
        else
          echo "已取消普通项。不会自动联网、不会逐个问可选/危险项。"
          if confirm_danger "还要继续看可选/危险项吗？（默认不继续，整体退出一条龙执行）"; then
            normal_stopped=1
          else
            normal_stopped=1
            danger_stopped=1
            echo "整体退出：可选/危险项也不做。方案预览已在上面，随时重跑一条龙。"
          fi
        fi
      fi
      if [ "$batch_ok" -eq 0 ]; then
        _exec_record_result "$title" "skipped" "$key" "$state" "普通项整体取消"
        continue
      fi
    fi
    if [ "$key" = "ssh-port" ]; then
      echo ""
      echo ">>> $title（可选，默认不改）"
      if ! confirm_danger "要改 SSH 端口吗？（双监听，旧端口保留）"; then
        _exec_record_result "$title" "skipped" "$key" "$state" "默认不改"
        continue
      fi
    fi
    _exec_run_step "$title" "$fn" "$key" "$state"; rc=$?
    if [ "$rc" -eq 1 ]; then
      if [ "$phase" = "danger" ] && [ "$_EXEC_LAST_FAIL_CLASS" = "unconfirmed" ]; then
        echo "恢复结果未确认：暂停后续危险操作。先确认这一步的实际状态（SSH/防火墙还能不能进），"
        echo "处理好再回来重跑一条龙；普通项和验收不受影响。"
        danger_stopped=1
      elif [ "$phase" = "danger" ]; then
        if ! confirm_danger "$title 这步失败了（$(_exec_fail_class_phrase "$_EXEC_LAST_FAIL_CLASS")）。仍要继续后面的危险项吗？"; then
          danger_stopped=1
        fi
      else
        if ! confirm_yes "$title 这步失败了（$(_exec_fail_class_phrase "$_EXEC_LAST_FAIL_CLASS")），继续后面的普通项吗？"; then
          normal_stopped=1
        fi
      fi
    fi
  done
  _exec_oneclick_finish
  if [ "$_EXEC_ANY_FAIL" -eq 1 ]; then
    return 1
  fi
  return 0
}

# 结果驱动完成判定：没装 ZRAM/没开 BBR/没改 SSH 端口不判失败——
# 证据显示已合适（already_ok）、可选跳过（optional skipped）、
# 本机不适用（容器/内核不支持的 blocked）都算完成；
# 真正需要用户动手的是 needs_user，证据不足的是 cannot_judge，两者分开说。
_exec_result_disposition() { # key state planned
  case "$2" in
    success_verified|already_ok) echo complete ;;
    skipped)
      if [ "$3" = "apply" ]; then echo needs_user; else echo complete; fi
      ;;
    blocked)
      case "$1" in
        bbr|swap) echo complete ;;  # 内核不支持/容器改不了：不适用，不是失败
        *) echo needs_user ;;
      esac
      ;;
    failed_restored|failed_partial) echo needs_user ;;
    *) echo cannot_judge ;;
  esac
}

# 交接单下一步推荐：按每项结果给一句人话建议，没有就不刷存在感
_exec_next_steps() {
  local i key state disp printed=0
  for i in "${!_EXEC_RESULT_STATES[@]}"; do
    key="${_EXEC_RESULT_KEYS[$i]}"; state="${_EXEC_RESULT_STATES[$i]}"
    disp=$(_exec_result_disposition "$key" "$state" "${_EXEC_RESULT_PLANNED[$i]:-}")
    case "$key:$state" in
      ufw:blocked|ufw:unknown)
        echo "  - 防火墙：本次只预览未接管。先逐个确认 Docker/未知业务/自定义规则/NAT 与业务端口该不该对外，确认完再回来启用 UFW（需要你处理）。"
        printed=1 ;;
      ssh-password-off:blocked|ssh-password-off:skipped)
        echo "  - SSH：先配公钥并在第二终端验证能登录，再考虑关闭密码登录（需要你处理，不急）。"
        printed=1 ;;
      apt-upgrade:skipped)
        echo "  - 软件包升级：这次没升，选业务低峰时重跑一条龙确认升级即可（新机随整体确认，已有业务单独确认）。"
        printed=1 ;;
      ssh-port:skipped)
        echo "  - SSH 端口：改端口是可选项，不改不影响安全；想改时重跑一条龙选改即可。"
        printed=1 ;;
      *:unknown)
        echo "  - ${_EXEC_RESULT_KEYS[$i]}：证据不足无法判断，先重新体检确认实际状态，再决定要不要处理。"
        printed=1 ;;
      *:failed_restored|*:failed_partial)
        echo "  - ${_EXEC_RESULT_KEYS[$i]}：这步没做成，看上面报错和 history.log，修好原因后重跑一条龙（已完成的项不会重复做）。"
        printed=1 ;;
      *)
        if [ "$disp" = "needs_user" ]; then
          echo "  - ${_EXEC_RESULT_KEYS[$i]}：计划内未执行，需要你处理时重跑一条龙即可。"
          printed=1
        fi
        ;;
    esac
  done
  if [ "${_EXEC_SAFETY_NET_UNVERIFIED:-}" = "yes" ]; then
    echo "  - SSH 安全网未验证：先确认 SSH 能登录、timer 状态正常，再关这个窗口。"
    printed=1
  fi
  if [ "$(_d D_REBOOT_REQUIRED unknown)" = "yes" ]; then
    echo "  - 系统待重启：选方便的时间手动重启，重启后复查服务（搭子不会自动重启）。"
    printed=1
  fi
  [ "$printed" -eq 1 ] || echo "  - 无需处理。以后日常维护跑体检或工具箱即可。"
}

# 验收交接表十项：逐项给状态（已确认/需你处理/无法确认），
# 证据来自验收时重新检测的 D_* 字段；APT 待升级数现场模拟预览数，
# 数不出来写无法确认，不猜。记录可读查状态目录三件套。
_exec_handover_table() {
  local apt_count="unknown" preview dir hist_ok="无法确认" net_state net_detail
  if command -v apt-get >/dev/null 2>&1; then
    if preview=$(apt-get -s upgrade 2>/dev/null); then
      apt_count=$(printf '%s\n' "$preview" | awk '$1=="Inst"{n++} END{print n+0}')
    fi
  fi
  if declare -F ui_section >/dev/null 2>&1; then ui_section "验收交接表（十项逐项状态）"; else echo "验收交接表（十项逐项状态）："; fi
  # 1 APT 待升级/待重启
  if [ "$apt_count" = "unknown" ]; then
    echo "  1. APT 待升级/待重启：[无法确认] 升级预览读不到；待重启标记 $(_d D_REBOOT_REQUIRED unknown)"
  elif [ "$apt_count" -gt 0 ] 2>/dev/null || [ "$(_d D_REBOOT_REQUIRED unknown)" = "yes" ]; then
    echo "  1. APT 待升级/待重启：[需你处理] 待升级 ${apt_count} 个；待重启标记 $(_d D_REBOOT_REQUIRED unknown)（选方便时间处理，不自动重启）"
  else
    echo "  1. APT 待升级/待重启：[已确认] 无待升级包，待重启标记 $(_d D_REBOOT_REQUIRED unknown)"
  fi
  # 2 时间同步
  case "$(_d D_TIMESYNC unknown)" in
    yes) echo "  2. 时间同步：[已确认] 已同步（服务 $(_d D_TIMESYNC_SERVICE unknown)，时区 $(_d D_TIMEZONE unknown)）" ;;
    no) echo "  2. 时间同步：[需你处理] 未同步（服务 $(_d D_TIMESYNC_SERVICE unknown)，时区 $(_d D_TIMEZONE unknown)）" ;;
    *) echo "  2. 时间同步：[无法确认] 同步状态读不到（服务 $(_d D_TIMESYNC_SERVICE unknown)，时区 $(_d D_TIMEZONE unknown)）" ;;
  esac
  # 3 日志有效配置
  case "$(_d D_JOURNAL_LIMIT unknown)" in
    unset) echo "  3. 日志有效配置：[需你处理] journal 未设上限（当前约 $(_d D_JOURNAL_MB unknown) MB）" ;;
    unknown) echo "  3. 日志有效配置：[无法确认] journal 上限读不到（当前约 $(_d D_JOURNAL_MB unknown) MB）" ;;
    *) echo "  3. 日志有效配置：[已确认] journal 上限 $(_d D_JOURNAL_LIMIT unknown)，当前约 $(_d D_JOURNAL_MB unknown) MB" ;;
  esac
  # 4 内存
  if [ "$(_d D_MEM_MB unknown)" = "unknown" ]; then
    echo "  4. 内存：[无法确认] 内存大小读不到（Swap $(_d D_SWAP_MB unknown) MB，ZRAM $(_d D_ZRAM unknown)）"
  elif [ "$(_d D_OOM_COUNT unknown)" != "unknown" ] && [ "$(_d D_OOM_COUNT 0)" -gt 0 ] 2>/dev/null && [ "$(_d D_SWAP_MB 0)" = "0" ] && [ "$(_d D_ZRAM no)" != "yes" ]; then
    echo "  4. 内存：[需你处理] 内存 $(_d D_MEM_MB unknown) MB（可用 $(_d D_MEM_AVAIL_MB unknown) MB），无 Swap/ZRAM 且有 OOM 记录 $(_d D_OOM_COUNT unknown) 次"
  else
    echo "  4. 内存：[已确认] 内存 $(_d D_MEM_MB unknown) MB（可用 $(_d D_MEM_AVAIL_MB unknown) MB），Swap $(_d D_SWAP_MB unknown) MB（$(_d D_SWAP_DETAIL unknown)），ZRAM $(_d D_ZRAM unknown)，OOM 记录 $(_d D_OOM_COUNT unknown)"
  fi
  # 5 网络冲突
  net_state="已确认"; net_detail="监听 $(_d D_LISTENERS unknown)，未知监听 $(_d D_UNKNOWN_LISTENERS unknown)，Docker 发布 $(_d D_DOCKER_PUBLISHED unknown)，IPv6 全局 $(_d D_IPV6_GLOBAL unknown)/路由 $(_d D_IPV6_ROUTE unknown)"
  case "$(_d D_UNKNOWN_LISTENERS unknown)" in
    none) ;;
    unknown) net_state="无法确认" ;;
    *) net_state="需你处理" ;;
  esac
  if [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ] && [ "$(_d D_IPV6_ROUTE unknown)" = "no" ]; then
    [ "$net_state" = "已确认" ] && net_state="需你处理"
    net_detail="${net_detail}；有 IPv6 地址但无默认路由"
  fi
  echo "  5. 网络冲突：[$net_state] $net_detail"
  # 6 SSH
  if [ "$(_d D_SSH_PORTS unknown)" = "unknown" ] || [ "$(_d D_SSH_PORTS_CONFIDENCE unknown)" = "unknown" ]; then
    echo "  6. SSH：[无法确认] 端口 $(_d D_SSH_PORTS unknown)（置信度 $(_d D_SSH_PORTS_CONFIDENCE unknown)），密码登录 $(_d D_SSH_PASSWORD unknown)，公钥登录 $(_d D_SSH_PUBKEY unknown)"
  elif [ "$(_d D_SSH_PASSWORD unknown)" = "yes" ]; then
    echo "  6. SSH：[需你处理] 端口 $(_d D_SSH_PORTS unknown)（置信度 $(_d D_SSH_PORTS_CONFIDENCE unknown)），密码登录还开着，公钥登录 $(_d D_SSH_PUBKEY unknown)；验证公钥后考虑关密码"
  else
    echo "  6. SSH：[已确认] 端口 $(_d D_SSH_PORTS unknown)（置信度 $(_d D_SSH_PORTS_CONFIDENCE unknown)），密码登录 $(_d D_SSH_PASSWORD unknown)，公钥登录 $(_d D_SSH_PUBKEY unknown)，socket $(_d D_SSH_SOCKET unknown)"
  fi
  # 7 防火墙
  case "$(_d D_FW unknown)" in
    ufw-active) echo "  7. 防火墙：[已确认] UFW 已启用（规则 $(_d D_FW_RULES unknown) 条，入站默认 $(_d D_FW_DEFAULT_IN unknown)，NAT $(_d D_NAT_STATE unknown)）；Docker 发布端口仍需单独看" ;;
    ufw-inactive|none-detected) echo "  7. 防火墙：[需你处理] 未启用默认拒绝（状态 $(_d D_FW unknown)，规则 $(_d D_FW_RULES unknown) 条，NAT $(_d D_NAT_STATE unknown)）；保护条件未清时只预览不接管" ;;
    nftables|iptables) echo "  7. 防火墙：[需你处理] 已有 $(_d D_FW unknown) 自定义规则（$(_d D_FW_RULES unknown) 条，入站默认 $(_d D_FW_DEFAULT_IN unknown)，NAT $(_d D_NAT_STATE unknown)），未自动接管" ;;
    *) echo "  7. 防火墙：[无法确认] 状态 $(_d D_FW unknown)，规则 $(_d D_FW_RULES unknown) 条，NAT $(_d D_NAT_STATE unknown)" ;;
  esac
  # 8 失败服务
  case "$(_d D_FAILED_SERVICES unknown)" in
    0) echo "  8. 失败服务：[已确认] 无失败服务" ;;
    unknown|'') echo "  8. 失败服务：[无法确认] 失败服务数读不到" ;;
    *) echo "  8. 失败服务：[需你处理] 有 $(_d D_FAILED_SERVICES unknown) 个服务启动失败，先看日志" ;;
  esac
  # 9 磁盘
  if [ "$(_d D_DISK_USED_PCT unknown)" = "unknown" ]; then
    echo "  9. 磁盘：[无法确认] 已用率读不到（可用约 $(_d D_DISK_FREE_GB unknown) GB，根文件系统 $(_d D_ROOT_FS unknown)）"
  elif [ "$(_d D_DISK_USED_PCT 0)" -ge 85 ] 2>/dev/null || { [ "$(_d D_INODE_USED_PCT unknown)" != "unknown" ] && [ "$(_d D_INODE_USED_PCT 0)" -ge 85 ] 2>/dev/null; }; then
    echo "  9. 磁盘：[需你处理] 已用 $(_d D_DISK_USED_PCT unknown)%（可用约 $(_d D_DISK_FREE_GB unknown) GB），inode 已用 $(_d D_INODE_USED_PCT unknown)%，根文件系统 $(_d D_ROOT_FS unknown)"
  else
    echo "  9. 磁盘：[已确认] 已用 $(_d D_DISK_USED_PCT unknown)%（可用约 $(_d D_DISK_FREE_GB unknown) GB），inode 已用 $(_d D_INODE_USED_PCT unknown)%，根文件系统 $(_d D_ROOT_FS unknown)"
  fi
  # 10 记录可读
  dir=$(state_dir)
  if [ -r "$dir/history.log" ]; then
    hist_ok="history.log 可读"
    [ -r "$dir/managed.tsv" ] && hist_ok="${hist_ok}，managed.tsv 可读" || hist_ok="${hist_ok}，managed.tsv 无记录或不可读"
    [ -r "$dir/backups/manifest.tsv" ] && hist_ok="${hist_ok}，备份清单可读" || hist_ok="${hist_ok}，备份清单无记录或不可读"
    echo "  10. 记录可读：[已确认] $hist_ok（目录 $dir）"
  else
    echo "  10. 记录可读：[无法确认] $dir/history.log 不可读或不存在，先查状态目录权限"
  fi
}

# 验收 + 交接单 + 基线。无论中途停在哪，都要让用户知道改了什么、怎么退。
_exec_oneclick_finish() {
  local dir line i needs_user=0 cannot_judge=0
  local n_ok=0 n_skip=0 n_block=0 n_fail=0 n_unknown=0
  echo ""
  echo "---- 验收：重新检测 ----"
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  echo "系统：$(_d D_OS_PRETTY 未知系统)；时区：$(_d D_TIMEZONE)；时间同步：$(_d D_TIMESYNC)"
  echo "SSH 端口：$(_d D_SSH_PORTS)；密码登录：$(_d D_SSH_PASSWORD)；防火墙：$(_d D_FW)"
  echo "Swap：$(_d D_SWAP_MB 0) MB；ZRAM：$(_d D_ZRAM no)；拥塞控制：$(_d D_BBR)"
  echo ""
  _exec_handover_table
  echo ""
  _exec_compare_table
  echo ""
  if declare -F ui_section >/dev/null 2>&1; then ui_section "---- 交接单 ----"; else echo "---- 交接单 ----"; fi
  echo "这次每一步的结果："
  for line in "${_EXEC_RESULTS[@]}"; do
    echo "  - $line"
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
  echo "结果统计：完成/已符合 ${n_ok} 项，跳过 ${n_skip} 项，已拦截 ${n_block} 项，失败 ${n_fail} 项，未确认 ${n_unknown} 项。"
  if [ "$cannot_judge" -gt 0 ]; then
    echo "结论：不能确认初始化全部完成——有 ${cannot_judge} 项无法判断（证据不足或恢复未确认），"
    echo "这不等于失败；先按下面下一步核对实际状态，再决定要不要处理。"
  elif [ "$needs_user" -gt 0 ]; then
    echo "结论：初始化基本完成，但有 ${needs_user} 项需要你处理（见下面下一步），"
    echo "处理完重跑一条龙即可，已完成的项不会重复做。"
  else
    if declare -F ui_success >/dev/null 2>&1; then ui_success "结论：初始化全部完成（已合适、可选跳过、本机不适用的项都不算未完成）。"; else echo "结论：初始化全部完成（已合适、可选跳过、本机不适用的项都不算未完成）。"; fi
  fi
  if declare -F ui_success >/dev/null 2>&1; then ui_success "下一步推荐："; else echo "下一步推荐："; fi
  _exec_next_steps
  dir=$(state_dir)
  echo "备份都在：$dir/backups（每次修改前的原文件，manifest.tsv 有清单）"
  echo "变更记录：$dir/history.log；受管文件清单：$dir/managed.tsv"
  echo "怎么退：把 backups 里对应的原文件拷回原路径即可；"
  echo "  SSH 相关改动另有 10 分钟自动恢复安全网（确认能登录后按提示取消）；"
  if [ "${_EXEC_SAFETY_NET_UNVERIFIED:-}" = "yes" ]; then
    echo "  警告：本次有 SSH 安全网未验证存在/取消未确认，先确认 SSH 登录与 timer 状态再关窗口；"
  fi
  echo "  每一步完成时也打印了单独的撤销方法，记录在 history.log 里。"
  if baseline_save post && [ -s "$dir/baseline.txt" ]; then
    echo "基线已保存（操作前 pre 与操作后 post 两份带时间戳和校验和），以后对比有据可查。"
  else
    echo "警告：操作后基线保存失败（$dir/baseline.txt 没写成），这次没有 post 基线可对比；"
    echo "上面的交接单和 history.log 仍可查，修好状态目录权限后重跑一条龙即可补上。"
    _exec_hist "oneclick" "warn" "baseline_save 失败，未保存基线"
  fi
  _exec_hist "oneclick" "finish" "一条龙结束：完成/已符合 ${n_ok} 项，跳过 ${n_skip} 项，需要你处理 ${needs_user} 项，无法判断 ${cannot_judge} 项"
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
