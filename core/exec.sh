# shellcheck shell=bash
# 一条龙执行引擎（七模块极简）：先一屏方案表（逐模块 [n/9] 当前/建议/用途），
# 再逐子项顺序执行（提示同样标所属模块），结束 [7/9] 验收结果单停住等回车。
# 七模块：1 更新软件源与组件 2 配置防火墙保安全 3 校正上海时间同步
# 4 限制日志防撑爆盘 5 内存网络性能优化 6 登录端口安全设置 7 防爆破守护登录口；
# 另有可选自动安全更新与公钥关闭密码（默认跳过）。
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
  local old_ifs="${IFS-$' \t\n'}"; IFS='/'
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
  local val="${!name:-}"
  # 检测字段常初始化为字符串 unknown（非空）：给了非 unknown 回退值时，
  # unknown 视为没检测到，用回退值，不拿 unknown 当真实值用。
  if [ -z "$val" ] || { [ "$val" = "unknown" ] && [ "$fallback" != "unknown" ]; }; then
    printf '%s' "$fallback"
  else
    printf '%s' "$val"
  fi
}
# SSH 端口证据：unknown/空时明确返回空，调用方提示无法核对，不猜 22
_exec_ssh_ports_known() {
  local v="${D_SSH_PORTS:-unknown}"
  case "$v" in ''|unknown) echo "" ;; *) printf '%s' "$v" ;; esac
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

# SSH 自选新端口合法性：1024-65535，或明确输入 22 改回标准端口
# （改走后要能改回来；其他特权端口仍拒绝，避免与系统服务冲突）。
_exec_ssh_new_port_valid() {
  _exec_is_number "${1:-}" || return 1
  [ "${#1}" -le 5 ] || return 1
  [ "$1" = "22" ] && return 0
  [ "$1" -ge 1024 ] && [ "$1" -le 65535 ]
}

# ---------- 确认（无交互终端一律不执行） ----------

_exec_is_tty() { [ -t 0 ]; }

# 内部标记转人话：界面不外露 has-3xui/unknown/none/unset 等代码词
_exec_zh() {
  case "${1:-unknown}" in
    yes) printf '是' ;; no) printf '否' ;;
    unknown|'') printf '无法确认' ;;
    none) printf '无' ;;
    unset) printf '没设上限' ;;
    active) printf '运行中' ;; inactive) printf '未运行' ;;
    absent) printf '未安装' ;;
    ufw-active) printf 'UFW 已启用' ;; ufw-inactive) printf 'UFW 未启用' ;;
    ufw-unknown) printf 'UFW 状态无法确认' ;;
    nftables) printf '已有 nftables 规则' ;; iptables) printf '已有 iptables 规则' ;;
    none-detected) printf '未检测到防火墙' ;;
    deny) printf '默认拒绝' ;; allow) printf '默认放行' ;;
    verified) printf '已验证' ;; enabled) printf '已设开机自启' ;;
    disabled) printf '未设开机自启' ;; confirmed) printf '已确认' ;;
    partial) printf '部分确认' ;;
    *) printf '%s' "$1" ;;
  esac
}
_exec_protect_reasons_zh() {
  local raw="${1:-}" out="" part
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a parts=($raw)
  IFS="$old_ifs"
  for part in "${parts[@]}"; do
    case "$part" in
      has-3xui) part="有 3x-ui 面板" ;;
      has-docker) part="有 Docker" ;;
      has-nginx) part="有 Nginx 网站服务" ;;
      unknown-listeners) part="有认不出进程的监听端口" ;;
      firewall-rules) part="已有防火墙规则" ;;
      docker-published) part="Docker 发布了端口" ;;
      non-system-service) part="有业务服务在跑" ;;
      unknown-evidence) part="证据不完整" ;;
      none|'') continue ;;
    esac
    out="${out:+$out、}$part"
  done
  printf '%s' "${out:-无}"
}
_exec_accel_zh() { # BBR 只说已开/未开
  case "${1:-unknown}" in
    bbr) printf '已开' ;; unknown|'') printf '无法确认' ;; *) printf '未开' ;;
  esac
}

# 界面值转换：内部 unknown/空一律显示「无法确认」，内部状态值不变。
_exec_val() {
  case "${1:-unknown}" in unknown|'') printf '无法确认' ;; *) printf '%s' "$1" ;; esac
}
# 视觉层级（5.1.1）：主标题加粗绿色、说明灰蓝不加粗、危险红字克制。
# ui.sh 未加载时（独立测试）退回纯文本，语义不变；ANSI 不计宽度由
# ui_paint 先折行后上色保证，NO_COLOR/非 TTY 由 ui_color_ok 把关。
_exec_paint() { # 样式 文本 [缩进]
  if declare -F ui_paint >/dev/null 2>&1; then ui_paint "$1" "$2" "${3:-2}";
  else _exec_print_line "$2" "${3:-2}"; fi
}
_exec_print_title() { _exec_paint '1;32' "$1" "${2:-2}"; }
_exec_print_dim() { _exec_paint '2' "$1" "${2:-2}"; }
_exec_print_subhead() { _exec_paint '1;36' "$1" "${2:-2}"; }
_exec_print_danger() { _exec_paint '1;31' "$1" "${2:-2}"; }
_exec_print_notice() { _exec_paint '1;33' "$1" "${2:-2}"; }
_exec_print_success() { _exec_paint '1;32' "$1" "${2:-2}"; }
# 重要命令上下分隔线框出、无侧边框，整行可复制。
_exec_command_box() { # 命令 [缩进]
  if declare -F ui_command_box >/dev/null 2>&1; then ui_command_box "$1" "${2:-2}";
  else
    echo "  ────────────────────────────────"
    _exec_print_line "$1" 4
    echo "  ────────────────────────────────"
  fi
}
# 标签一行加粗主色、内容下一行灰蓝缩进（现状/作用/建议/风险共用）。
_exec_print_labeled() { # 标签 内容
  _exec_print_title "$1" 2
  _exec_print_dim "$2" 4
}
# 数字选项：编号黄色、推荐项加粗绿色、其余亮白，续行灰蓝。
_exec_print_option() { # 编号 文本 [recommended]
  local _text="[$1] $2"
  if declare -F ui_wrap_text >/dev/null 2>&1 && declare -F ui_color_ok >/dev/null 2>&1 && ui_color_ok; then
    local _line _first=1 _style='1;38;2;240;248;255'
    [ "${3:-}" = "recommended" ] && _style='1;38;2;84;212;148'
    while IFS= read -r _line; do
      if [ "$_first" = 1 ]; then
        printf '  \033[1;38;2;255;210;40m[%s]\033[0m \033[%sm%s\033[0m\n' "$1" "$_style" "${_line#"  [$1] "}"
      else
        printf '\033[38;2;185;205;230m%s\033[0m\n' "$_line"
      fi
      _first=0
    done < <(ui_wrap_text "$_text" 2)
  else
    _exec_print_line "$_text" 2
  fi
}
# 结果行：标题按状态上色，详情灰蓝缩进续行。
_exec_print_result() { # 状态标签 详情 [状态码]
  local _style='1;37'
  case "${3:-}" in
    success_verified|already_ok) _style='1;32' ;;
    blocked|failed_restored|failed_partial) _style='1;31' ;;
    unknown|partial) _style='1;33' ;;
  esac
  _exec_paint "$_style" "结果：$1" 2
  [ -n "${2:-}" ] && _exec_print_dim "$2" 5
  return 0
}

# 带 Ctrl+C 保护的读一行：确认/选择提示处按 Ctrl+C 只取消这一次
# 输入、回上一级菜单，不杀整个会话（真机实证：无 trap 时连接直接
# 关闭）。结果放 _EXEC_READ_ANS；返回 0 读到一行，1 EOF，2 Ctrl+C。
_EXEC_READ_ANS=""
_EXEC_READ_INT=""
_exec_read_line() {
  local prior_int rc
  prior_int=$(trap -p INT)
  _EXEC_READ_INT=""
  _EXEC_READ_ANS=""
  trap '_EXEC_READ_INT=1' INT
  # 普通 read 被 Ctrl+C 打断后 bash 会继续等输入（trap 不生效），
  # 必须 read -t 短轮询：超时返回 >128 继续等，Ctrl+C 置标记后
  # 下一轮立刻退出。终端行缓冲保证打一半的字不会丢。
  while [ -z "$_EXEC_READ_INT" ]; do
    IFS= read -r -t 0.2 _EXEC_READ_ANS; rc=$?
    [ "$rc" -eq 0 ] && break
    [ "$rc" -gt 128 ] && continue
    break
  done
  if [ -n "$prior_int" ]; then eval "$prior_int"; else trap - INT; fi
  if [ -n "$_EXEC_READ_INT" ]; then
    echo ""
    _EXEC_READ_ANS=""
    return 2
  fi
  [ "$rc" -eq 0 ] && return 0
  return 1
}

# 普通确认：回车=yes，n/Ctrl+C 取消，打错字重问不误取消；非 tty 返回 1。
# 取消文案由调用方说具体（取消了什么），这里不再刷一句通用已取消，
# 免得与调用方的具体取消连刷两句。
confirm_yes() {
  local prompt="${1:-继续吗？}" ans
  if ! _exec_is_tty; then
    echo "没有交互终端，不执行写入。需要执行时请在终端里手动运行。"
    return 1
  fi
  while true; do
    _exec_print_line "$prompt" 2
    printf '  [回车=是，n=取消] '
    _exec_read_line || return 1
    ans="$_EXEC_READ_ANS"
    case "$ans" in
      ''|y|Y|yes|YES) return 0 ;;
      n|N|no|NO) return 1 ;;
      *) echo "没看懂「$ans」：回车继续，n 取消。" ;;
    esac
  done
}

# 危险确认：必须明确输入 y 或 yes；回车/n/Ctrl+C 一律取消（Ctrl+C
# 只取消这一次、回菜单，不杀会话）；非 tty 返回 1。取消文案同上
# 由调用方说具体，这里不重复刷。
confirm_danger() {
  local prompt="${1:-这是危险操作，确定要做吗？}" ans
  if ! _exec_is_tty; then
    echo "没有交互终端，危险操作不执行。"
    return 1
  fi
  while true; do
    _exec_print_line "$prompt" 2
    printf '  [输入 y 才执行，回车=取消] '
    _exec_read_line || return 1
    ans="$_EXEC_READ_ANS"
    case "$ans" in
      y|Y|yes|YES) return 0 ;;
      ''|n|N|no|NO) return 1 ;;
      *) echo "没看懂「$ans」：输入 y 执行，回车取消。打错字不会当成同意，也不会直接取消。" ;;
    esac
  done
}

# ---------- 写文件助手：备份 -> 临时文件 -> mv -> 记录 ----------

_EXEC_LAST_BACKUP="none"
_EXEC_BACKUP_RESULT=""
# 三态备份：原本不存在 -> none；已备份并核验 -> 备份路径；备份失败 -> 返回 1。
# 绝不能把备份失败降级成 none，否则恢复路径会误删原文件。
_exec_backup_or_stop() { # <路径> <模块>
  local path="$1" module="$2" backup
  _EXEC_BACKUP_RESULT=""
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    _EXEC_BACKUP_RESULT="none"; return 0
  fi
  backup=$(backup_file "$path" "$module") || return 1
  if [ -z "$backup" ] || [ "$backup" = "none" ]; then return 1; fi
  if [ -L "$path" ]; then
    [ -L "$backup" ] && [ "$(readlink "$path" 2>/dev/null)" = "$(readlink "$backup" 2>/dev/null)" ] || return 1
  elif [ ! -f "$backup" ] || ! cmp -s "$path" "$backup"; then
    return 1
  fi
  _EXEC_BACKUP_RESULT="$backup"
  return 0
}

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
  _exec_backup_or_stop "$path" "$module" || return 1
  backup="$_EXEC_BACKUP_RESULT"
  _EXEC_LAST_BACKUP="$backup"
  tmp=$(mktemp "$dir/.vpsdazi.XXXXXX") || return 1
  if ! printf '%s' "$content" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! chmod "$mode" "$tmp" 2>/dev/null; then rm -f "$tmp"; echo "设置权限 $mode 失败，未写入 $path。" >&2; return 1; fi
  # 软链接不直接替换成普通文件（会丢链接语义、改错目标）：拒绝并明说
  if [ -L "$path" ]; then
    rm -f "$tmp"
    echo "拒绝写入：$path 是软链接（指向 $(readlink "$path" 2>/dev/null || echo 未知)），搭子不替换链接本身；请先确认目标文件再处理。" >&2
    return 1
  fi
  # 保留原文件属主并回读验证：chown 失败不能吞（authorized_keys 变
  # root 属主会被 sshd StrictModes 拒绝，等于锁死密钥登录）。
  if [ -e "$path" ]; then
    local _own; _own=$(stat -c '%u:%g' "$path" 2>/dev/null)
    if [ -n "$_own" ] && [ "$(stat -c '%u:%g' "$tmp" 2>/dev/null)" != "$_own" ]; then
      chown --reference="$path" "$tmp" 2>/dev/null || { rm -f "$tmp"; echo "保留属主失败，未写入 $path。" >&2; return 1; }
      [ "$(stat -c '%u:%g' "$tmp" 2>/dev/null)" = "$_own" ] || { rm -f "$tmp"; echo "属主回读核验失败，未写入 $path。" >&2; return 1; }
    fi
  fi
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
  if [ -z "$backup" ] || [ "$backup" = "failed" ]; then
    echo "拒绝恢复：备份状态不明（备份失败不能当成原本不存在），不删除 $path。" >&2
    return 1
  fi
  if [ "$backup" = "none" ]; then
    rm -f "$path"
    [ ! -e "$path" ] && _EXEC_RESTORE_VERIFIED="yes"
    _exec_hist "$module" "rollback" "删除新建文件 $path"
    return 0
  fi
  dir=$(dirname "$path")
  mkdir -p "$dir" 2>/dev/null || return 1
  if [ -L "$backup" ]; then
    # 恢复软链接本身：临时链接 + mv -T 原子替换，验证目标一致
    local _tgt; _tgt=$(readlink "$backup" 2>/dev/null)
    tmp="$dir/.vpsdazi-link.$$"
    rm -f "$tmp"
    if ! ln -s "$_tgt" "$tmp" 2>/dev/null || ! mv -T "$tmp" "$path" 2>/dev/null; then
      rm -f "$tmp"; return 1
    fi
    [ -L "$path" ] && [ "$(readlink "$path" 2>/dev/null)" = "$_tgt" ] && _EXEC_RESTORE_VERIFIED="yes"
    _exec_hist "$module" "rollback" "已还原软链接 $path -> $_tgt（验证：$_EXEC_RESTORE_VERIFIED）"
    return 0
  fi
  tmp=$(mktemp "$dir/.vpsdazi.XXXXXX") || return 1
  # 中断清理：INT/TERM 时删临时文件再退出，不留 .vpsdazi.* 残留
  trap 'rm -f "$tmp"; trap - INT TERM; kill -INT $$' INT
  trap 'rm -f "$tmp"; trap - INT TERM; kill -TERM $$' TERM
  if ! cp -a "$backup" "$tmp" 2>/dev/null; then
    trap - INT TERM; rm -f "$tmp"
    return 1
  fi
  if ! mv "$tmp" "$path"; then
    trap - INT TERM; rm -f "$tmp"
    return 1
  fi
  trap - INT TERM
  if cmp -s "$backup" "$path" && [ "$(stat -c '%a:%u:%g' "$backup" 2>/dev/null)" = "$(stat -c '%a:%u:%g' "$path" 2>/dev/null)" ]; then
    _EXEC_RESTORE_VERIFIED="yes"
  fi
  _exec_hist "$module" "rollback" "已还原 $path（来自 $backup，验证：$_EXEC_RESTORE_VERIFIED）"
  return 0
}

# 统一执行状态八分：所有结果文案都由状态映射生成，不各写各的。
# success_verified 成功 / already_ok 已符合 / keep|skipped 保持现状 /
# partial 部分完成 / unknown 待确认 / failed_restored 失败 /
# unsupported 暂不支持 / blocked 安全阻断。
# failed_partial 为旧内部名，映射同 partial（部分完成）。
_EXEC_STEP_STATE=""
# 步骤可自报补充说明（如 SSH 六项验证缺哪项），由 _exec_run_step 带进结果记录
_EXEC_STEP_DETAIL=""
_exec_state_label() {
  case "${1:-unknown}" in
    success_verified) printf '成功' ;;
    already_ok) printf '已符合' ;;
    keep|skipped) printf '保持现状' ;;
    partial|failed_partial) printf '部分完成' ;;
    blocked) printf '安全阻断' ;;
    unsupported) printf '暂不支持' ;;
    failed_restored) printf '失败' ;;
    *) printf '待确认' ;;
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
    _EXEC_RESULTS+=("$title：$(_exec_state_label "$state")"$'\n'"   $detail")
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
# ~/.local/bin，直接写 sudo -i 后运行 vpsdazi 会找不到命令），并说明安全取舍。
_exec_sudo_hint() {
  echo "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i"
  echo "上面只是方案预览，没有执行任何修改。切到 root 后再运行 vpsdazi；还没安装的，切到 root 后重跑一行安装命令。"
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
    supported-derivative) echo "提示：衍生发行版（ID_LIKE 含 Debian/Ubuntu）未实测，按 Debian/Ubuntu 方式继续，失败会如实报错。" ;;
    *)
      echo "没有识别为 Debian/Ubuntu 或其衍生版：只做只读体检，不执行写入。"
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
  return 0
}

# ---------- 模块 1：更新升级与基础包（Debian / Ubuntu） ----------
# 顺序固定：apt update -> 升级预览 ->（已有业务单独确认升级）-> 补缺失基础包
# -> 升级。预览必须在更新索引之后、执行之前，不拿旧索引的清单做决定。
# apt 详细输出全部重定向到日志文件，屏幕只留预览一行和结果一行。

# 包方案两档（第 1 步选）：极简默认只装 sudo/curl/wget/
# ca-certificates/ufw 五件必需；全能再多装 nano/vim/git/htop/
# tmux/screen/unzip/tar/lsof/jq/python3 等常用工具（python3 只装
# 本体不装 pip/venv）。与 detect.sh 共用单一来源（detect 先加载）。
if declare -p VPSDAZI_BASE_PACKAGES >/dev/null 2>&1; then
  _EXEC_BASE_PACKAGES=("${VPSDAZI_BASE_PACKAGES[@]}")
else
  _EXEC_BASE_PACKAGES=(sudo curl wget ca-certificates ufw)
fi
if declare -p VPSDAZI_OPTIONAL_PACKAGES >/dev/null 2>&1; then
  _EXEC_OPTIONAL_PACKAGES=("${VPSDAZI_OPTIONAL_PACKAGES[@]}")
else
  _EXEC_OPTIONAL_PACKAGES=(nano vim git htop tmux screen unzip tar lsof jq python3 mtr-tiny gnupg bind9-dnsutils bc netcat-openbsd iproute2)
fi
_EXEC_PKG_MODE="lean"
_exec_package_list() {
  if [ "$_EXEC_PKG_MODE" = "full" ]; then
    printf '%s\n' "${_EXEC_BASE_PACKAGES[@]}" "${_EXEC_OPTIONAL_PACKAGES[@]}"
  else
    printf '%s\n' "${_EXEC_BASE_PACKAGES[@]}"
  fi
}
_EXEC_APT_UPDATED=""
_EXEC_APT_UPDATED_AT=0
# apt 索引缓存 10 分钟 TTL：菜单久留后单步工具不沿用旧索引
_exec_mono_sec() { # 单调秒（/proc/uptime），墙钟跳变不影响 TTL/等待判定
  local _u; _u=$(awk '{print int($1)}' "$(sysroot_path /proc/uptime)" 2>/dev/null)
  case "$_u" in ''|*[!0-9]*) date +%s ;; *) printf '%s' "$_u" ;; esac
}
_exec_apt_updated_fresh() {
  [ "${_EXEC_APT_UPDATED:-}" = "yes" ] || return 1
  [ "${_EXEC_APT_UPDATED_AT:-0}" -gt 0 ] 2>/dev/null || return 0
  local _d=$(( $(_exec_mono_sec) - _EXEC_APT_UPDATED_AT ))
  [ "$_d" -ge 0 ] && [ "$_d" -lt 600 ]
}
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
  [ -n "$_EXEC_IN_ONECLICK" ] || _exec_print_line "$1" 2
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
  case "$label" in apt-update) message='刷新软件源';; apt-update-degraded) message='降级刷新软件源';; apt-upgrade) message='升级软件包';; apt-install|apt-install-*) message='安装缺少的组件';; *) message='执行软件包操作';; esac
  echo "  正在${message}……（详细输出写入日志，屏幕只显示结果）"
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
  # 测试 fixture 场景以检测字段为准，不查宿主机 dpkg（隔离，防 CI 环境污染）
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_FIXTURE_DIR:-}" ] && [ -n "${D_PKG_MISSING:-}" ]; then
    case "$D_PKG_MISSING" in
      none) _EXEC_PKG_CHECK="ok"; return 0 ;;
      unknown) return 2 ;;
      *)
        local _p _old_ifs="${IFS:- }"; IFS=','
        for _p in $D_PKG_MISSING; do _EXEC_MISSING_PKGS+=("$_p"); done
        IFS="$_old_ifs"
        _EXEC_PKG_CHECK="ok"; return 0 ;;
    esac
  fi
  command -v dpkg >/dev/null 2>&1 || return 2
  local pkg out rc
  while IFS= read -r pkg; do
    out=$(LC_ALL=C dpkg -s "$pkg" 2>/dev/null); rc=$?
    if printf '%s\n' "$out" | grep -q '^Status: install ok installed'; then
      continue
    fi
    # 虚拟包 Provides / dig 命令兜底（Debian13 dnsutils 根因）
    if declare -F detect_pkg_installed >/dev/null 2>&1 && detect_pkg_installed "$pkg"; then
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
    # 第三方源报错降级：默认模式重试，主源可用则继续并指出坏源，
    # 不因一个第三方源整体失败；主源也坏才失败如实。
    echo "有软件源更新报错，降级重试（有源能成功刷新就继续）……"
    local _log_before=0
    [ -f "$_EXEC_APT_LOG" ] && _log_before=$(wc -l < "$_EXEC_APT_LOG" | tr -d ' ')
    if _exec_apt_run "apt-update-degraded" apt-get -o DPkg::Lock::Timeout=60 update; then
      # 降级成功必须核对真有源刷新成功（Hit/Get 行），全源失败时
      # apt 默认模式也可能退出 0，不能洗成主源可用/无可升级（实机证实）。
      local _new_log
      _new_log=$(tail -n +"$((_log_before + 1))" "$_EXEC_APT_LOG" 2>/dev/null)
      if ! printf '%s\n' "$_new_log" | grep -Eq '^(Hit|Get):[0-9]+ '; then
        _EXEC_STEP_FAIL_CLASS="partial"
        _exec_detail "所有软件源都刷新失败（常见原因：DNS 解析不了或网络不通），没有安装或升级任何包；先修 DNS/网络再重跑，详情看日志 $_EXEC_APT_LOG"
        _exec_hist "apt-update" "fail" "降级重试无成功源（Hit/Get 为零），日志 $_EXEC_APT_LOG"
        return 1
      fi
      local bad_src=""
      bad_src=$(printf '%s\n' "$_new_log" | grep -E '^Err:' | grep -Eo 'https?://[^ ]+' | sort -u | head -3 | paste -sd' ' -)
      echo "提示：部分软件源有问题${bad_src:+（$bad_src）}，其余源刷新成功，已降级继续；建议检查/移除坏源，详情看日志 $_EXEC_APT_LOG"
      _exec_hist "apt-update" "degraded" "第三方源报错降级继续，坏源：${bad_src:-见日志}"
      _EXEC_APT_UPDATED="yes"; _EXEC_APT_UPDATED_AT=$(_exec_mono_sec)
      return 0
    fi
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "更新软件源索引失败（主源也不可用，部分修改保留，没有安装任何包），详情看日志 $_EXEC_APT_LOG"
    _exec_hist "apt-update" "fail" "apt-get update 失败，日志 $_EXEC_APT_LOG"
    return 1
  fi
  _EXEC_APT_UPDATED="yes"; _EXEC_APT_UPDATED_AT=$(_exec_mono_sec)
  _exec_hist "apt-update" "update" "apt-get update 完成，日志 $_EXEC_APT_LOG"
  return 0
}

# 升级预览：调用前必须已 apt update；清单进日志，屏幕一行
_exec_apt_upgrade_preview() {
  local preview names shown preview_rc
  _exec_apt_log_path >/dev/null || return 1
  preview=$(LC_ALL=C apt-get -s upgrade --no-remove 2>&1); preview_rc=$?
  if [ "$preview_rc" -ne 0 ]; then
    printf '[%s Asia/Shanghai] apt-upgrade-preview 失败\n%s\n' "$(_exec_now_shanghai)" "$preview" >> "$_EXEC_APT_LOG"
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "升级预览失败（apt-get -s upgrade），没有升级任何包，详情看日志 $_EXEC_APT_LOG"
    _exec_hist "apt-upgrade" "fail" "预览失败，日志 $_EXEC_APT_LOG"
    return 1
  fi
  printf '[%s Asia/Shanghai] apt-upgrade-preview:\n%s\n' "$(_exec_now_shanghai)" "$preview" >> "$_EXEC_APT_LOG"
  names=$(printf '%s\n' "$preview" | awk '$1=="Inst"{print $2}' | LC_ALL=C sort -u)
  _EXEC_UPGRADE_NAMES="$names"
  if printf '%s\n' "$preview" | grep -q '^Remv '; then
    _exec_detail "升级预览出现卸载包（Remv），拒绝自动升级，先人工核对，详情看日志 $_EXEC_APT_LOG"
    return 1
  fi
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
    local preview_rc; preview=$(LC_ALL=C apt-get -s install --no-remove "${pkgs[@]}" 2>&1); preview_rc=$?
    [ "$preview_rc" -eq 0 ] || { echo "$preview" >&2; return 1; }
    printf '%s\n' "$preview" >> "$_EXEC_APT_LOG" || return 1
    printf '%s\n' "$preview" | grep -E '^[0-9]+ upgraded,' || true
    # step_apt_all 已合并确认过（升级/低内存/补包风险一次问清）不重复问；
    # 单独调用补包时仍单独确认。protect 用原值判，unknown 不洗成 no。
    if [ "${D_PROTECT_MODE:-unknown}" != no ] && [ "${_EXEC_APT_MERGED_CONFIRMED:-}" != "yes" ]; then confirm_danger '已有业务或证据不完整：补装依赖可能升级已有包或影响服务，继续？' || { _EXEC_STEP_STATE=skipped; _exec_detail "补装已取消，没有安装任何包"; return 2; }; fi
    _EXEC_APT_MERGED_CONFIRMED=""  # 合并确认只管这一次补包，用后即清
    # 竞态：确认后重新模拟比对 Inst/Remv，变了停手
    local _re2; _re2=$(LC_ALL=C apt-get -s install --no-remove "${pkgs[@]}" 2>&1) || { echo "$_re2" >&2; return 1; }
    if [ "$(printf '%s\n' "$preview" | awk '$1=="Inst"||$1=="Remv"{print $1" "$2}' | LC_ALL=C sort -u)" != "$(printf '%s\n' "$_re2" | awk '$1=="Inst"||$1=="Remv"{print $1" "$2}' | LC_ALL=C sort -u)" ] \
       || printf '%s\n' "$_re2" | grep -q '^Remv '; then
      _exec_detail "补包清单在确认后变了或出现卸载包，没有按旧确认安装；请重跑本步重新预览"
      return 1
    fi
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

_EXEC_UPGRADE_REMAIN=""
_EXEC_UPGRADE_NAMES=""
_exec_apt_upgrade_apply() {
  # 竞态防护：确认后、执行前重新模拟并与预览清单比对；清单变了
  # （别人/自动更新动过）就停手重预览，不按旧确认升级新清单。
  if ! exec_test_mode; then
    local _re _renames
    _re=$(LC_ALL=C apt-get -s upgrade --no-remove 2>&1) || { _exec_detail "执行前重新模拟失败，没有升级，详情看日志 $_EXEC_APT_LOG"; return 1; }
    printf '%s\n' "$_re" >> "$_EXEC_APT_LOG" 2>/dev/null || true
    if printf '%s\n' "$_re" | grep -q '^Remv '; then
      _exec_detail "重新模拟出现卸载包（Remv），拒绝自动升级，先人工核对"; return 1
    fi
    _renames=$(printf '%s\n' "$_re" | awk '$1=="Inst"{print $2}' | LC_ALL=C sort -u)
    if [ "$_renames" != "${_EXEC_UPGRADE_NAMES:-}" ]; then
      _exec_detail "可升级清单在确认后变了（预览 ${_EXEC_UPGRADE_COUNT} 个，现在 $(printf '%s' "$_renames" | grep -c . || true) 个），没有按旧确认升级；请重跑本步重新预览确认"
      _exec_hist "apt-upgrade" "race-abort" "清单变化中止升级"
      return 1
    fi
  fi
  if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l _exec_apt_run "apt-upgrade" apt-get -o DPkg::Lock::Timeout=60 upgrade --no-remove -y -o Dpkg::Options::=--force-confold; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "升级失败：已升好的保留在新版本不降级（部分修改保留），详情看日志 $_EXEC_APT_LOG"
    _exec_hist "apt-upgrade" "fail" "upgrade 失败，部分保留（预览 ${_EXEC_UPGRADE_COUNT} 个），日志 $_EXEC_APT_LOG"
    return 1
  fi
  # 不只验退出码：复查还剩多少可升级（被保留的包如实说，不冒充全升完）
  local _remain_preview
  _remain_preview=$(LC_ALL=C apt-get -s upgrade 2>/dev/null | awk '$1=="Inst"{n++} END{print n+0}')
  case "$_remain_preview" in ''|*[!0-9]*) _EXEC_UPGRADE_REMAIN="unknown" ;; *) _EXEC_UPGRADE_REMAIN="$_remain_preview" ;; esac
  _exec_hist "apt-upgrade" "upgrade" "升级命令完成，原预览 ${_EXEC_UPGRADE_COUNT} 个，复查剩余 ${_EXEC_UPGRADE_REMAIN} 个，日志 $_EXEC_APT_LOG"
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

# 主机名回环绑定修复：hostname 没写进 /etc/hosts 的 127.0.0.1/
# 127.0.1.1 行时，sudo 等命令报 unable to resolve host。只在确证
# 未绑定（detect 判 no、且主机名合法）时补一行 127.0.1.1；
# 已绑定/读不到一律不动。写前备份、写后回读验证，结果进
# _EXEC_HOSTNAME_NOTE 由调用方并入步骤说明。返回 0 已处理/无需
# 处理，1 修复失败（调用方如实标注，不冒充修好）。
_EXEC_HOSTNAME_NOTE=""
_EXEC_HOSTNAME_CHANGED=""
_exec_fix_hostname_hosts() {
  _EXEC_HOSTNAME_NOTE=""
  _EXEC_HOSTNAME_CHANGED=""
  local hn="${D_HOSTNAME:-unknown}" hosts content
  if [ "${D_HOSTNAME_IN_HOSTS:-unknown}" != "no" ]; then
    [ "${D_HOSTNAME_IN_HOSTS:-unknown}" = "yes" ] && _EXEC_HOSTNAME_NOTE="主机名 $hn 已绑定回环地址"
    return 0
  fi
  case "$hn" in
    ''|unknown|*[!A-Za-z0-9.-]*|.*|*..*|*-|*.)
      _EXEC_HOSTNAME_NOTE="主机名无法确认，没改 /etc/hosts"
      return 1 ;;
  esac
  hosts=$(sysroot_path /etc/hosts)
  if [ -L "$hosts" ] || [ ! -f "$hosts" ] || [ ! -r "$hosts" ]; then
    _EXEC_HOSTNAME_NOTE="/etc/hosts 不是可读普通文件，没改主机名绑定，请手动加一行 127.0.1.1 $hn"
    return 1
  fi
  # 主机名已绑在其他地址（如公网 IP）行上：能解析就不重复加，
  # 避免两行同名谁先生效说不清。
  if awk -v h="$hn" '{ line=$0; sub(/#.*/, "", line); sub(/^[ \t]+/, "", line);
      n=split(line, f, /[ \t]+/); for (i=2;i<=n;i++) if (f[i]==h) found=1 }
      END { exit !found }' "$hosts" 2>/dev/null; then
    _EXEC_HOSTNAME_NOTE="主机名 $hn 已在 /etc/hosts 里绑定（非回环行），保持现状"
    return 0
  fi
  content=$(cat "$hosts")
  [ -n "$content" ] && content="${content}"$'\n'
  content="${content}127.0.1.1"$'\t'"${hn}"$'\n'
  if ! _exec_write_file "$hosts" "hostname-hosts" 644 "$content"; then
    _EXEC_HOSTNAME_NOTE="补主机名绑定写入 /etc/hosts 失败，没有生效"
    _exec_hist "hostname" "fail" "127.0.1.1 $hn 写入失败"
    return 1
  fi
  if awk -v h="$hn" '{ line=$0; sub(/#.*/, "", line); sub(/^[ \t]+/, "", line);
      n=split(line, f, /[ \t]+/);
      if (f[1]=="127.0.0.1" || f[1]=="127.0.1.1")
        for (i=2;i<=n;i++) if (f[i]==h) found=1 }
      END { exit !found }' "$hosts" 2>/dev/null; then
    # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
    D_HOSTNAME_IN_HOSTS="yes"
    _EXEC_HOSTNAME_CHANGED="yes"
    _EXEC_HOSTNAME_NOTE="主机名 $hn 原来没绑定回环，已补 127.0.1.1 一行（/etc/hosts 已备份）"
    _exec_hist "hostname" "fix" "127.0.1.1 $hn"
    return 0
  fi
  _EXEC_HOSTNAME_NOTE="补主机名绑定后回读没核对到 127.0.1.1 $hn，请手动核对 /etc/hosts"
  _exec_hist "hostname" "unverified" "127.0.1.1 $hn 回读未核对到"
  return 1
}

# 单独调用：只补缺失基础包（工具箱入口），不升级
step_apt_base() {
  _exec_check_base_packages || {
    _EXEC_STEP_STATE="unknown"
    _exec_detail "无法确认缺哪些基础包，这一步跳过，不盲目安装"
    return 2
  }
  if [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ]; then
    if _exec_fix_hostname_hosts && [ "${D_HOSTNAME_IN_HOSTS:-unknown}" != "no" ]; then
      # 真改了 /etc/hosts 是成功不是已符合
      if [ "${_EXEC_HOSTNAME_CHANGED:-}" = "yes" ]; then
        _EXEC_STEP_STATE="success_verified"
      else
        _EXEC_STEP_STATE="already_ok"
      fi
    else
      _EXEC_STEP_STATE="partial"
    fi
    local _pkg_total; _pkg_total=$(_exec_package_list | grep -c .)
    _exec_detail "$([ "$_EXEC_PKG_MODE" = "full" ] && echo "全能包已齐全（极简+常用工具共 ${_pkg_total} 件）" || echo "极简基础包已齐全（共 ${_pkg_total} 件）")，不需要补装${_EXEC_HOSTNAME_NOTE:+；$_EXEC_HOSTNAME_NOTE}"
    [ "$_EXEC_STEP_STATE" != "partial" ] && return 0 || return 1
  fi
  local missing="${_EXEC_MISSING_PKGS[*]}"
  _exec_apt_updated_fresh || step_apt_update || return 1
  _exec_apt_install_missing || return $?
  _EXEC_STEP_STATE="success_verified"
  _exec_detail "基础包补齐：$missing（apt 详情日志 $_EXEC_APT_LOG）"
  return 0
}

# 单独调用：已有包升级（更新索引 -> 预览 -> 确认 -> 升级）
step_apt_upgrade() {
  _exec_apt_updated_fresh || step_apt_update || return 1
  _exec_apt_upgrade_preview || return 1
  if [ "$_EXEC_UPGRADE_COUNT" -eq 0 ]; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "没有可升级的软件包，已有包都是最新；$(_exec_reboot_note)"
    return 0
  fi
  if [ "${D_PROTECT_MODE:-unknown}" != "no" ]; then
    if ! confirm_danger "已有业务或业务证据不完整（保护模式 ${D_PROTECT_MODE:-unknown}），谨慎修改：升级预览 ${_EXEC_UPGRADE_COUNT} 个已有软件包可以升级（${_EXEC_UPGRADE_SUMMARY}），可能影响业务，仍要现在升级吗？"; then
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

# 一条龙模块 1：更新 -> 预览 -> 已有业务单独确认 -> 补包 -> 升级
step_apt_all() {
  case "$(_d D_OS_ID unknown)" in
    debian|ubuntu) ;;
    *)
      _EXEC_STEP_STATE="blocked"
      _exec_detail "系统不是 Debian/Ubuntu（$(_exec_val "$(_d D_OS_ID unknown)")），apt 这一步跳过"
      return 2
      ;;
  esac
  local _hostname_note="" _hostname_rc=0 _hostname_changed=""
  _exec_fix_hostname_hosts || _hostname_rc=1
  _hostname_note="$_EXEC_HOSTNAME_NOTE"
  _hostname_changed="${_EXEC_HOSTNAME_CHANGED:-}"
  step_apt_update || return 1
  _exec_apt_upgrade_preview || return 1
  local upgrade_skip="" missing_before="" install_skip=""
  _EXEC_APT_MERGED_CONFIRMED=""
  _exec_check_base_packages && missing_before="${_EXEC_MISSING_PKGS[*]}"
  # 合并确认：已有业务/证据不完整、小内存无 Swap 的 OOM 风险、补包
  # 依赖可能升级已有包——三件风险一次问清，不连环弹确认。回车拒绝
  # 的含义在同一句里写明：有升级时=不升级只补基础包（补包风险已
  # 明示）；无升级只有补包时=不补包。
  local _apt_risks=""
  if [ "${D_PROTECT_MODE:-unknown}" != "no" ] && { [ "$_EXEC_UPGRADE_COUNT" -gt 0 ] || [ -n "$missing_before" ]; }; then
    _apt_risks="${_apt_risks:+$_apt_risks；}已有业务或证据不完整，升级/补包依赖可能影响业务"
  fi
  # 小内存无 Swap 的 OOM 风险并入合并确认（不改模块顺序，Swap 在模块5）
  if [ "$_EXEC_UPGRADE_COUNT" -gt 0 ] && _exec_is_number "$(_d D_MEM_EFFECTIVE_MB unknown)" && [ "$(_d D_MEM_EFFECTIVE_MB 0)" -lt 1024 ] && [ "$(_d D_SWAP_MB 0)" = "0" ] && [ "$(_d D_ZRAM no)" != "yes" ]; then
    _apt_risks="${_apt_risks:+$_apt_risks；}内存小于 1GB 且没有 Swap，升级大包可能内存不够被系统杀掉（OOM），可到模块 5 配好 Swap 后重跑再升级"
  fi
  if [ -n "$_apt_risks" ] && ! _exec_is_tty && ! exec_test_mode; then
    # 非交互不能把合并确认的失败当成「只补包」继续装：整步停手
    _EXEC_STEP_STATE="skipped"
    _exec_detail "没有交互终端，风险确认无法完成（$_apt_risks），未升级也未补包；索引已刷新，请在终端里手动运行"
    return 2
  fi
  if [ -n "$_apt_risks" ] && [ "${_EXEC_STEP_CONFIRMED:-}" = "yes" ]; then
    # 用户已在步选项里明确选了精简/全能包+升级，那就是确认；
    # 不能再弹一次合并确认、用回车把已选的缺失组件取消掉（0 升级时
    # 全能组件被跳过的实机根因）。风险照样明示，只是不重问。
    echo "风险提示：${_apt_risks}。按你刚才的选择执行${missing_before:+，补装：$missing_before}。"
    _EXEC_APT_MERGED_CONFIRMED="yes"
  elif [ -n "$_apt_risks" ]; then
    local _apt_ask
    if [ "$_EXEC_UPGRADE_COUNT" -gt 0 ]; then
      _apt_ask="风险：${_apt_risks}。升级预览 ${_EXEC_UPGRADE_COUNT} 个包（${_EXEC_UPGRADE_SUMMARY}）${missing_before:+，并补基础包：$missing_before}。现在一起做吗？（回车=不升级，只补基础包，补包依赖仍可能升级必要依赖）"
    else
      _apt_ask="风险：${_apt_risks}。无可升级包，只补基础包：$missing_before。现在补吗？（回车=不补）"
    fi
    if confirm_danger "$_apt_ask"; then
      _EXEC_APT_MERGED_CONFIRMED="yes"
    elif [ "$_EXEC_UPGRADE_COUNT" -gt 0 ]; then
      upgrade_skip="yes"
      _EXEC_APT_MERGED_CONFIRMED="yes"
      echo "已跳过整体升级，只补基础包（风险已在上面明示）。"
    else
      install_skip="yes"
      echo "已取消补基础包，没有安装任何包。"
    fi
  fi
  if [ -n "$install_skip" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "基础包未安装（合并确认已取消）：$missing_before；索引已刷新，无可升级包"
    return 2
  fi
  if [ "${_EXEC_APT_SKIP_UPGRADE:-}" = "yes" ] && [ "$_EXEC_UPGRADE_COUNT" -gt 0 ]; then
    upgrade_skip="yes"
    echo "按你的选择只补缺失组件，不整体升级（可升级 ${_EXEC_UPGRADE_COUNT} 个先留着）。"
  fi
  if [ "$_EXEC_UPGRADE_COUNT" -gt 0 ] && [ -z "$upgrade_skip" ]; then
    _exec_apt_upgrade_apply || return 1
  fi
  _exec_apt_install_missing
  local rc=$?
  if [ "$rc" -eq 2 ]; then
    if [ "$_EXEC_UPGRADE_COUNT" -gt 0 ] && [ -z "$upgrade_skip" ]; then
      # 升级已完成、补包是用户主动取消：如实记完成（附注跳过），不误判 unknown
      _EXEC_STEP_STATE="success_verified"
      _exec_detail "系统已升级（原预览 ${_EXEC_UPGRADE_COUNT} 个），基础包补装已按你的选择跳过；已升级的包不会降级，需要时重跑补装"
      return 0
    fi
    if [ -n "$missing_before" ]; then
      _exec_detail "基础包未安装（补装已取消/无法确认）：$missing_before；索引已刷新，未升级软件包"
    elif [ -n "$upgrade_skip" ]; then
      _exec_detail "已按你的选择跳过整体升级，基础包补装也未完成（已取消/无法确认）；索引已刷新"
    else
      _exec_detail "基础包补装未完成（已取消/无法确认）；索引已刷新，未升级软件包"
    fi
    return 2
  fi
  [ "$rc" -ne 0 ] && return 1
  local apt_summary=""
  # 包状态如实报齐全与否：选了全能包只说无可升级不够，要说清
  # 全能包本身齐不齐（补装后复检，不拿补装前清单冒充结果）。
  _exec_check_base_packages >/dev/null 2>&1
  local _pkg_name _pkg_total
  _pkg_total=$(_exec_package_list | grep -c .)
  if [ "$_EXEC_PKG_MODE" = "full" ]; then _pkg_name="全能包"; else _pkg_name="极简基础包"; fi
  if [ "$_EXEC_PKG_CHECK" = "ok" ] && [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ]; then
    if [ -n "$missing_before" ]; then
      apt_summary="补装基础包：$missing_before；${_pkg_name}已齐全（共 ${_pkg_total} 件）"
    else
      apt_summary="${_pkg_name}已齐全（共 ${_pkg_total} 件），不需要补装"
    fi
  elif [ -n "$missing_before" ]; then
    apt_summary="补装基础包：$missing_before；复检仍缺：${_EXEC_MISSING_PKGS[*]:-无法确认}"
  else
    apt_summary="${_pkg_name}齐全状态无法确认"
  fi
  if [ "$_EXEC_UPGRADE_COUNT" -eq 0 ]; then
    apt_summary="${apt_summary:+$apt_summary；}无可升级包"
  elif [ -n "$upgrade_skip" ]; then
    apt_summary="${apt_summary:+$apt_summary；}已跳过整体升级（安装缺包仍可能升级必要依赖）"
  else
    apt_summary="${apt_summary:+$apt_summary；}升级命令完成（原预览 ${_EXEC_UPGRADE_COUNT} 个）"
  fi
  if [ -z "$missing_before" ] && [ "$_EXEC_UPGRADE_COUNT" -eq 0 ] && [ "$_hostname_changed" != "yes" ]; then
    _EXEC_STEP_STATE="already_ok"
  elif [ -n "$upgrade_skip" ] && [ -z "$missing_before" ]; then
    # 有待升级包被主动跳过，不是已符合
    _EXEC_STEP_STATE="skipped"
  else
    _EXEC_STEP_STATE="success_verified"
  fi
  if [ "$_hostname_rc" -ne 0 ] && [ "$_EXEC_STEP_STATE" = "success_verified" ]; then
    _EXEC_STEP_STATE="partial"
  fi
  _exec_detail "${apt_summary}${_hostname_note:+；$_hostname_note}；$(_exec_reboot_note)；apt 详情日志 $_EXEC_APT_LOG"
  [ "$_hostname_rc" -eq 0 ] && return 0 || return 1
}

# ---------- 模块 3：上海时区与 NTP（分开处理） ----------
# 时区和 NTP 是两件事：NTP 不支持/开不起来只跳过 NTP 部分，不报错、
# 不误报「已恢复」，也不拖累时区结果。

step_timezone() {
  if ! command -v timedatectl >/dev/null 2>&1; then
    # 兜底：无 timedatectl 时用 zoneinfo 链接法（备份+验证+可回滚），
    # 只动 /etc/localtime 链接与 /etc/timezone，不硬写二进制文件。
    local _tz0; _tz0=$(detect_timezone_fallback 2>/dev/null || echo unknown)
    if [ "$_tz0" = "Asia/Shanghai" ]; then
      _EXEC_STEP_STATE="unknown"; _exec_detail "时区已是 Asia/Shanghai（/etc/localtime 兜底读取），但时间同步无法确认，不能算已符合；下一步：装 systemd-timesyncd 或 chrony 后 timedatectl 核对"; return 2
    fi
    local _zone; _zone=$(sysroot_path /usr/share/zoneinfo/Asia/Shanghai)
    if [ ! -f "$_zone" ]; then
      _EXEC_STEP_STATE="unsupported"; _exec_detail "缺少 timedatectl 且无 tzdata（$_zone 不存在），暂不支持自动校正；下一步：先装 tzdata 再重跑这步"; return 2
    fi
    local _lt _bak2; _lt=$(sysroot_path /etc/localtime)
    _bak2=$(backup_file "$_lt" "timezone") || { _exec_detail "时区备份失败，不修改"; return 1; }
    if ln -sf /usr/share/zoneinfo/Asia/Shanghai "$_lt" 2>/dev/null \
       && { [ ! -e "$(sysroot_path /etc/timezone)" ] || printf 'Asia/Shanghai\n' > "$(sysroot_path /etc/timezone)" 2>/dev/null; } \
       && [ "$(detect_timezone_fallback 2>/dev/null)" = "Asia/Shanghai" ]; then
      _EXEC_STEP_STATE="unknown"
      _exec_detail "时区 ${_tz0} -> Asia/Shanghai（无 timedatectl，zoneinfo 链接兜底已验证；但时间同步待确认，不算全部完成，备份 $_bak2）"
      _exec_hist "timezone" "set-fallback" "$_tz0 -> Asia/Shanghai，同步待确认"
      return 2
    fi
    _exec_restore_file "$_lt" "$_bak2" "timezone" || true
    _EXEC_STEP_STATE="unknown"; _exec_detail "时区兜底设置未验证，已尝试还原（备份 $_bak2），请手动核对 /etc/localtime"
    return 1
  fi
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
    if ls "$(sysroot_path /etc/cron.d)"/* "$(sysroot_path /var/spool/cron/crontabs)"/* >/dev/null 2>&1 || systemctl list-timers --no-pager 2>/dev/null | grep -q timer; then
      echo "提示：本机有 cron/timer 定时任务，改时区后调度时刻会随本地时间变化，请核对任务时间。"
    fi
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
  # --- NTP 部分：时区与同步分开判定。同步没真对准（NTPSynchronized
  # 不是 yes）就不能标已符合/成功，时区改对了也不回滚、如实待确认。
  local sync_state="unknown"
  if [ "$(timedatectl show -p NTP --value 2>/dev/null)" = "yes" ] && \
     [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
    sync_state="synced"
    notes="$notes；时间已同步"
  else
    case "$service" in
      chrony|ntpd)
        if [ "$sync" = "yes" ]; then
          sync_state="synced"
          notes="$notes；已有 $service 负责同步且已对准，不动它"
        else
          notes="$notes；已有 $service 负责同步但还没对准，不动它；下一步：查 $service 状态（chronyc tracking 或 systemctl status $service）"
        fi
        ;;
      systemd-timesyncd|none|unknown)
        if timedatectl set-ntp true >/dev/null 2>&1 && \
           [ "$(timedatectl show -p NTP --value 2>/dev/null)" = "yes" ]; then
          did=1
          if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
            sync_state="synced"
            notes="$notes；NTP 时间同步已开启且已对准"
          else
            sync_state="pending"
            notes="$notes；NTP 时间同步已开启但还没对准（对准可能需要几分钟），现在不能算已同步；下一步：几分钟后 timedatectl 看 NTPSynchronized 是否 yes"
          fi
          _exec_hist "timezone" "ntp-on" "timedatectl set-ntp true，同步状态 $sync_state"
        else
          notes="$notes；NTP 不支持或无法开启（容器/虚拟化里通常由宿主机同步时间）；下一步：确认宿主机时间准，或装 chrony 后重跑这步"
          _exec_hist "timezone" "ntp-skip" "set-ntp 不支持/未生效"
        fi
        ;;
      *)
        notes="$notes；无法确认现有同步服务（$service），同步状态待确认"
        ;;
    esac
  fi
  # 时区与同步分开报：时区已设但同步未确认时明说，不整项冒充验证通过；
  # NTP 不支持仅提示，不判失败、不回滚时区（li 定版：时区成功即过）
  if [ "$tz" = "unknown" ]; then
    # 时区无法确认不能被 NTP 成功洗成已验证
    _EXEC_STEP_STATE="unknown"
    _exec_detail "$notes"
    return 2
  fi
  if [ "$sync_state" != "synced" ]; then
    _EXEC_STEP_STATE="unknown"
    _exec_detail "$notes；上海时区已设置，时钟同步待确认"
    return 2
  fi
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
  # 分档与预览共用 rules.sh 的 journal_limit_mb_for_disk_gb；可用空间太小时降档。
  local limit_mb file_mb
  if declare -F journal_limit_mb_for_disk_gb >/dev/null 2>&1; then
    limit_mb=$(journal_limit_mb_for_disk_gb "$total_gb")
  else
    limit_mb=$(awk -v gb="$total_gb" 'BEGIN{if(gb<10)print 64; else if(gb<20)print 128; else if(gb<40)print 256; else print 500}')
  fi
  [ -n "$limit_mb" ] || { echo ""; return 0; }
  case "$free_gb" in
    ''|*[!0-9]*) ;;
    *) if [ "$free_gb" -lt 1 ]; then echo ""; return 0
       elif [ "$free_gb" -lt 2 ] && [ "$limit_mb" -gt 64 ]; then limit_mb=64
       elif [ "$free_gb" -lt 4 ] && [ "$limit_mb" -gt 128 ]; then limit_mb=128
       elif [ "$free_gb" -lt 8 ] && [ "$limit_mb" -gt 256 ]; then limit_mb=256; fi ;;
  esac
  case "$limit_mb" in 64) file_mb=8 ;; 128) file_mb=16 ;; 256) file_mb=32 ;; *) file_mb=50 ;; esac
  echo "$limit_mb $file_mb"
}

# 日志超限清理选项：当前占用超过上限时问用户（默认不清理、只限额
# 等 journald 自己轮转；选清理才 journalctl --vacuum-size 到上限，
# 只清已归档日志、正在写的活动文件不动）。清理后复查占用，
# 验不过如实标注。结果进 _EXEC_JOURNAL_CLEAN_NOTE，返回 0 无需/
# 已清理/用户不清理，1 清理失败或复查未达标。
_EXEC_JOURNAL_CLEAN_NOTE=""
_exec_journal_current_mb() {
  local mb="${D_JOURNAL_MB:-unknown}" out
  case "$mb" in ''|*[!0-9]*) ;; *) printf '%s' "$mb"; return 0 ;; esac
  if command -v journalctl >/dev/null 2>&1 && declare -F detect_journal_mb_parse >/dev/null 2>&1; then
    out=$(journalctl --disk-usage 2>/dev/null | detect_journal_mb_parse)
    case "$out" in ''|*[!0-9]*) ;; *) printf '%s' "$out"; return 0 ;; esac
  fi
  printf 'unknown'
}
_exec_journal_offer_cleanup() { # limit_mb
  local limit_mb="$1" cur ans after
  _EXEC_JOURNAL_CLEAN_NOTE=""
  cur=$(_exec_journal_current_mb)
  case "$cur" in ''|*[!0-9]*) _EXEC_JOURNAL_CLEAN_NOTE="当前日志占用无法确认，不主动清理旧日志"; return 0 ;; esac
  if [ "$cur" -le "$limit_mb" ]; then
    _EXEC_JOURNAL_CLEAN_NOTE="当前日志约 ${cur} MB，在上限 ${limit_mb}M 内，不主动清理"
    return 0
  fi
  if ! _exec_is_tty; then
    _EXEC_JOURNAL_CLEAN_NOTE="当前日志约 ${cur} MB 已超过上限 ${limit_mb}M，没有交互终端不主动清理，journald 会按上限逐步轮转"
    return 0
  fi
  _exec_print_line "当前系统日志约 ${cur} MB，已超过上限 ${limit_mb}M。清理只删已归档的旧日志，正在写的最新日志不动；不清理也会随轮转慢慢降下来。" 2
  while true; do
    printf '  [1] 不清理，只设上限等它自己轮转（推荐，回车选它）\n  [2] 现在清理到 %sM 以内\n  请选择 [1-2]：' "$limit_mb"
    IFS= read -r ans || ans="1"
    case "$ans" in
      ''|1|n|N|no|NO)
        _EXEC_JOURNAL_CLEAN_NOTE="当前日志约 ${cur} MB 超过上限 ${limit_mb}M，你选择不清理、不主动清理旧日志，等 journald 按上限轮转"
        return 0 ;;
      2|y|Y|yes|YES) break ;;
      *) echo "  没看懂「$ans」：回车不清理，输入 2 清理。" ;;
    esac
  done
  if ! journalctl --vacuum-size="${limit_mb}M" >/dev/null 2>&1; then
    _EXEC_JOURNAL_CLEAN_NOTE="清理日志命令失败（journalctl --vacuum-size=${limit_mb}M），上限已设，旧日志没清掉"
    _exec_hist "journal" "vacuum-fail" "cur=${cur}M limit=${limit_mb}M"
    return 1
  fi
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_JOURNAL_MB="unknown"
  after=$(_exec_journal_current_mb)
  case "$after" in
    ''|*[!0-9]*)
      _EXEC_JOURNAL_CLEAN_NOTE="已执行清理到 ${limit_mb}M（原约 ${cur} MB），清理后占用读不到、无法复查"
      _exec_hist "journal" "vacuum-unverified" "cur=${cur}M limit=${limit_mb}M"
      return 1 ;;
  esac
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_JOURNAL_MB="$after"
  if [ "$after" -le "$limit_mb" ]; then
    _EXEC_JOURNAL_CLEAN_NOTE="已清理日志：约 ${cur} MB 降到约 ${after} MB，在上限 ${limit_mb}M 内并已复查"
    _exec_hist "journal" "vacuum" "${cur}M->${after}M limit=${limit_mb}M"
    return 0
  fi
  _EXEC_JOURNAL_CLEAN_NOTE="已执行清理但复查仍约 ${after} MB、超过上限 ${limit_mb}M（活动日志文件可能占大头），上限已设，后续轮转会继续降"
  _exec_hist "journal" "vacuum-partial" "${cur}M->${after}M limit=${limit_mb}M"
  return 1
}

step_journal() {
  if [ ! -d /run/systemd/system ] && [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    _EXEC_STEP_STATE="unsupported"; _exec_detail "非 systemd 环境，journald 日志上限暂不支持（不算失败）"; return 2
  fi
  local path content backup tier limit_mb file_mb current_raw current_mb current_bytes limit_bytes
  tier=$(_exec_journal_tier)
  if [ -z "$tier" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "无法确认磁盘总量，日志上限分档不明，跳过不套参数"
    return 2
  fi
  limit_mb="${tier%% *}"; file_mb="${tier##* }"
  # 已有更小上限保持更小，不放大
  current_raw=$(_d D_JOURNAL_LIMIT unset)
  current_mb=""; current_bytes=""
  case "$current_raw" in
    *G) current_bytes=$(printf '%s' "$current_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1073741824}') ;;
    *M) current_bytes=$(printf '%s' "$current_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1048576}') ;;
    *K) current_bytes=$(printf '%s' "$current_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1024}') ;;
  esac
  limit_bytes=$((limit_mb * 1048576))
  if [ -n "$current_bytes" ] && _exec_is_number "$current_bytes" && [ "$current_bytes" -gt 0 ]; then
    current_mb=$((current_bytes / 1048576))
    if [ "$current_bytes" -le "$limit_bytes" ]; then
      # 已有上限（含 K 级小上限）不放大：原样保留，不写更大的 drop-in 覆盖。
      # 例外：我们的 drop-in 已存在且与分档一致时走下面 already_ok；测试里
      # 已有更小 M 级上限仍按旧行为写同值 drop-in 以便验证持久化。
      if [ "$current_bytes" -lt 1048576 ] || ! exec_test_mode; then
        local _keep_mb="$current_mb"; [ "$_keep_mb" -lt 1 ] && _keep_mb=1
        if _exec_journal_offer_cleanup "$_keep_mb"; then
          _EXEC_STEP_STATE=already_ok
        else
          _EXEC_STEP_STATE=partial
        fi
        _exec_detail "已有日志上限 $current_raw，保留现状不放大；$_EXEC_JOURNAL_CLEAN_NOTE"
        [ "$_EXEC_STEP_STATE" = "already_ok" ] && return 0 || return 1
      fi
      limit_mb="$current_mb"
      file_mb=$((limit_mb / 8))
      [ "$file_mb" -lt 8 ] && file_mb=8
      [ "$file_mb" -gt 50 ] && file_mb=50
    fi
  fi
  path=$(sysroot_path /etc/systemd/journald.conf.d/99-vpsdazi.conf)
  # 后置 drop-in（字母序在 99 之后）会覆盖我们的上限：先算有效值，
  # 被覆盖时明说哪份文件说了算，不写了又回滚删掉原有正确配置。
  # 只有排序晚于 99-vpsdazi.conf 的 drop-in 能覆盖我们（主配置与
  # 排序更早的 drop-in 都被 99 覆盖，不拦）；同名 etc>run>usr/lib。
  local _eff_use="" _eff_src="" _jf _jv _jd _jb _jlist=""
  for _jd in /usr/lib/systemd/journald.conf.d /run/systemd/journald.conf.d /etc/systemd/journald.conf.d; do
    for _jf in "$(sysroot_path "$_jd")"/*.conf; do
      [ -f "$_jf" ] || continue; _jb=$(basename "$_jf")
      case "$_jb" in 99-vpsdazi.conf) continue ;; esac
      # LC_ALL=C 字典序比较文件名
      if [ "$(printf '%s\n%s\n' "99-vpsdazi.conf" "$_jb" | LC_ALL=C sort | head -n1)" = "$_jb" ]; then continue; fi
      _jlist=$(printf '%s\n' "$_jlist" | awk -F'\t' -v b="$_jb" '$1!=b')
      _jlist="${_jlist:+$_jlist
}$_jb	$_jf"
    done
  done
  if [ -n "$_jlist" ]; then
    while IFS="$(printf '\t')" read -r _jb _jf; do
      [ -n "$_jf" ] || continue
      if grep -Eq '^[[:space:]]*SystemMaxUse[[:space:]]*=' "$_jf" 2>/dev/null; then
        _eff_use=$(sed -n 's/^[[:space:]]*SystemMaxUse[[:space:]]*=\([^#]*\).*/\1/p' "$_jf" | tail -n1 | tr -d ' \t'); _eff_src="$_jf"
      fi
    done <<EOF
$(printf '%s\n' "$_jlist" | LC_ALL=C sort)
EOF
  fi
  if [ -n "$_eff_use" ] && [ "$_eff_src" != "$path" ]; then
    local _eff_bytes=""
    case "$_eff_use" in
      *G) _eff_bytes=$(printf '%s' "$_eff_use" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1073741824}') ;;
      *M) _eff_bytes=$(printf '%s' "$_eff_use" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1048576}') ;;
      *K) _eff_bytes=$(printf '%s' "$_eff_use" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1024}') ;;
    esac
    if [ -n "$_eff_bytes" ] && [ "$_eff_bytes" -gt "$limit_bytes" ]; then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "日志上限被另一份配置覆盖：$_eff_src 设了 $_eff_use，比建议的 ${limit_mb}M 大，它说了算；搭子不覆盖你的配置，先确认那份配置再决定"
      return 2
    fi
  fi
  if [ -f "$path" ] && grep -qx "SystemMaxUse=${limit_mb}M" "$path" 2>/dev/null && \
     grep -qx "SystemMaxFileSize=${file_mb}M" "$path" 2>/dev/null; then
    if _exec_journal_offer_cleanup "$limit_mb"; then
      _EXEC_STEP_STATE="already_ok"
    else
      _EXEC_STEP_STATE="partial"
    fi
    _exec_detail "日志上限已是总计 ${limit_mb}M、单文件 ${file_mb}M（按磁盘总量 $(_exec_val "$(_d D_DISK_TOTAL unknown)") 分档），保持现状；$_EXEC_JOURNAL_CLEAN_NOTE"
    [ "$_EXEC_STEP_STATE" = "already_ok" ] && return 0 || return 1
  fi
  content="[Journal]
SystemMaxUse=${limit_mb}M
SystemMaxFileSize=${file_mb}M
"
  if ! _exec_write_file "$path" "journal" 644 "$content"; then
    _EXEC_STEP_FAIL_CLASS="restored"
    _exec_detail "写入日志上限配置失败，没有生效"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! systemctl restart systemd-journald >/dev/null 2>&1; then
    _exec_restore_file "$path" "$backup" "journal"
    _exec_class_after_restore
    systemctl restart systemd-journald >/dev/null 2>&1 || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_detail "重启日志服务失败，配置已还原（$_EXEC_STEP_FAIL_CLASS）"
    return 1
  fi
  local eff_ok=0 eff_use="" eff_file="" eff_degraded=""
  # cat-config 需 systemd>=239；不可用/失败时手工合并解析（主配置+
  # journald.conf.d 按序，后写覆盖），降级验证标注，不因验证工具
  # 缺失回滚已生效配置；手工解析也拿不到才判验证失败。
  local merged=""
  if command -v systemd-analyze >/dev/null 2>&1; then
    merged=$(systemd-analyze cat-config systemd/journald.conf 2>/dev/null) || merged=""
  fi
  if [ -z "$merged" ]; then
    eff_degraded="（cat-config 不可用，手工合并解析降级验证）"
    local _jf
    for _jf in "$(sysroot_path /etc/systemd/journald.conf)" "$(sysroot_path /etc/systemd/journald.conf.d)"/*.conf; do
      [ -f "$_jf" ] && merged="${merged}
$(cat "$_jf" 2>/dev/null)"
    done
  fi
  eff_use=$(printf '%s\n' "$merged" | grep -E '^[[:space:]]*SystemMaxUse=' | tail -n 1 | sed 's/.*=//' | tr -d ' ')
  eff_file=$(printf '%s\n' "$merged" | grep -E '^[[:space:]]*SystemMaxFileSize=' | tail -n 1 | sed 's/.*=//' | tr -d ' ')
  if [ "$eff_use" = "${limit_mb}M" ] && [ "$eff_file" = "${file_mb}M" ]; then eff_ok=1; fi
  if [ "$eff_ok" -ne 1 ] && grep -qx "SystemMaxUse=${limit_mb}M" "$path" && grep -qx "SystemMaxFileSize=${file_mb}M" "$path" && [ -n "$eff_degraded" ]; then
    # 降级且主配置有更大值覆盖时手工解析会如实显示覆盖值，不误判；
    # 只有解析结果为空（读不到）才以 drop-in 本身为准保留不回滚
    if [ -z "$eff_use" ] && [ -z "$eff_file" ]; then eff_ok=1; fi
  fi
  if [ "$eff_ok" -ne 1 ]; then
    _exec_restore_file "$path" "$backup" "journal"
    _exec_class_after_restore
    systemctl restart systemd-journald >/dev/null 2>&1 || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_detail "验证失败：有效日志上限不是 ${limit_mb}M/${file_mb}M，配置已还原（$_EXEC_STEP_FAIL_CLASS）"
    return 1
  fi
  if _exec_journal_offer_cleanup "$limit_mb"; then
    _EXEC_STEP_STATE="success_verified"
  else
    _EXEC_STEP_STATE="partial"
  fi
  _exec_detail "日志上限已按磁盘总量 $(_exec_val "$(_d D_DISK_TOTAL unknown)") 分档设为总计 ${limit_mb}M、单文件 ${file_mb}M（只写配置片段，不改主配置）；$_EXEC_JOURNAL_CLEAN_NOTE$eff_degraded"
  [ "$_EXEC_STEP_STATE" = "success_verified" ] && return 0 || return 1
}

_exec_is_container() {
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && command -v systemd-detect-virt >/dev/null 2>&1; then
    systemd-detect-virt --container >/dev/null 2>&1 && return 0
  fi
  if declare -F detect_is_container_virt >/dev/null 2>&1; then
    detect_is_container_virt "$(_d D_VIRT unknown)"
  else return 1; fi
}
_exec_has_cap() { # NET_ADMIN/SYS_ADMIN 检查（CapEff 位，纯 bash 不依赖 python3）
  local cap eff low
  case "$1" in NET_ADMIN) cap=12 ;; SYS_ADMIN) cap=21 ;; *) return 1 ;; esac
  eff=$(awk '/^CapEff:/{print $2}' "$(sysroot_path /proc/self/status)" 2>/dev/null)
  case "$eff" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
  low="${eff: -8}"  # cap<32 只看低 32 位，避免 64 位溢出
  [ $(( (16#$low >> cap) & 1 )) -eq 1 ]
}

# sysctl 全来源有效值：/run、/etc、/usr/local/lib、/usr/lib 的 sysctl.d
# 按文件名序（同名高优先级遮蔽），最后 /etc/sysctl.conf。输出 值<TAB>来源。
_exec_sysctl_effective() { # key
  local key="$1" list="" d f b val="" src=""
  for d in /usr/lib/sysctl.d /usr/local/lib/sysctl.d /run/sysctl.d /etc/sysctl.d; do
    for f in "$(sysroot_path "$d")"/*.conf; do
      [ -f "$f" ] || continue; b=$(basename "$f")
      list=$(printf '%s\n' "$list" | awk -F'\t' -v b="$b" '$1!=b')
      list="${list:+$list
}$b	$f"
    done
  done
  if [ -n "$list" ]; then
    while IFS="$(printf '\t')" read -r b f; do
      [ -n "$f" ] || continue
      if grep -Eq "^[[:space:]]*-?${key}[[:space:]]*=" "$f" 2>/dev/null; then
        val=$(sed -n "s/^[[:space:]]*-\{0,1\}${key}[[:space:]]*=[[:space:]]*\([^#;]*\).*/\1/p" "$f" | tail -n1 | sed 's/[[:space:]]*$//'); src="$f"
      fi
    done <<EOF
$(printf '%s\n' "$list" | LC_ALL=C sort)
EOF
  fi
  f=$(sysroot_path /etc/sysctl.conf)
  if [ -f "$f" ] && grep -Eq "^[[:space:]]*-?${key}[[:space:]]*=" "$f" 2>/dev/null; then
    val=$(sed -n "s/^[[:space:]]*-\{0,1\}${key}[[:space:]]*=[[:space:]]*\([^#;]*\).*/\1/p" "$f" | tail -n1 | sed 's/[[:space:]]*$//'); src="$f"
  fi
  [ -n "$src" ] && printf '%s\t%s' "$val" "$src"
}
# ---------- 模块 5 子项：Swap（默认 1G，可选大小） ----------
# 已有合理 Swap/ZRAM 跳过；容器/btrfs/磁盘不明跳过不硬建。
# 大小由一条龙询问（回车=1024MB，可输 MB 数或 2G），单独调用默认 1024。

_EXEC_SWAP_SIZE_MB=""

_exec_swap_reasonable() {
  local mem swap_mb reasonable
  mem=$(_d D_MEM_EFFECTIVE_MB unknown); [ "$mem" = "unknown" ] && mem=$(_d D_MEM_MB unknown); swap_mb=$(_d D_SWAP_MB 0)
  _exec_is_number "$swap_mb" && [ "$swap_mb" -gt 0 ] || return 1
  _exec_is_number "$mem" || return 0
  reasonable=$(detect_swap_reasonable_mb "$mem")
  [ "$swap_mb" -ge "$reasonable" ]
}

step_swap() {
  local size_mb="${1:-${_EXEC_SWAP_SIZE_MB:-1024}}" swap_mb free_gb path fstab fstab_backup content cap_mb
  swap_mb=$(_d D_SWAP_MB 0)
  if [ "$(_d D_TCPFIT_MANAGED no)" = "yes" ] && [ "${_EXEC_PERF_FALLBACK:-}" != "yes" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "检测到 tcpfit 调优记录，Swap 可能由它管理，跳过不重复创建"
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
  cap_mb=$((free_gb * 1024 - 500))  # 按 MB 算留 500MB 余量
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
  fstab=$(sysroot_path /etc/fstab)
  if ! _exec_backup_or_stop "$fstab" "swap"; then
    _EXEC_STEP_FAIL_CLASS="restored"
    _exec_detail "fstab 备份失败，已停止：没有创建 swapfile，也没有修改 fstab"
    _exec_hist "swap" "fail" "fstab 备份失败，中止，未修改"
    return 1
  fi
  fstab_backup="$_EXEC_BACKUP_RESULT"
  if ! (umask 077; fallocate -l "${size_mb}M" "$path" 2>/dev/null); then
    rm -f "$path"
    if ! (umask 077; dd if=/dev/zero of="$path" bs=1M count="$size_mb" status=none 2>/dev/null); then
      rm -f "$path"
      [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
      _exec_detail "swapfile 创建失败，已清理（$_EXEC_STEP_FAIL_CLASS）"
      _exec_hist "swap" "fail" "swapfile 创建失败"
      return 1
    fi
  fi
  if ! chmod 600 "$path" 2>/dev/null || [ "$(stat -c %a "$path" 2>/dev/null)" != "600" ]; then
    rm -f "$path"; _EXEC_STEP_FAIL_CLASS="restored"
    _exec_detail "swapfile 权限收紧到 600 失败，已删除不启用（私钥级文件不能全局可读）"
    return 1
  fi
  if ! mkswap "$path" >/dev/null 2>&1 || ! swapon "$path" 2>/dev/null; then
    # fallocate 稀疏文件在部分文件系统 swapon 失败：dd 重建重试一次
    swapoff "$path" >/dev/null 2>&1 || true
    if dd if=/dev/zero of="$path" bs=1M count="$size_mb" status=none 2>/dev/null; then
      if ! chmod 600 "$path" 2>/dev/null || [ "$(stat -c %a "$path" 2>/dev/null)" != "600" ]; then rm -f "$path"; _EXEC_STEP_FAIL_CLASS="restored"; _exec_detail "swapfile 权限 600 核验失败，已删除"; return 1; fi
      if mkswap "$path" >/dev/null 2>&1 && swapon "$path" 2>/dev/null; then
        echo "swapfile 已用 dd 重建并启用（fallocate 方式不被此文件系统接受）。"
      else
        swapoff "$path" >/dev/null 2>&1 || true; rm -f "$path"
        [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
        _exec_detail "启用 swapfile 失败（dd 重建重试仍失败），已关闭并删除（$_EXEC_STEP_FAIL_CLASS）"
        _exec_hist "swap" "fail" "mkswap/swapon dd重试失败，已清理"
        return 1
      fi
    else
    swapoff "$path" >/dev/null 2>&1 || true
    rm -f "$path"
    [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_detail "启用 swapfile 失败，已关闭并删除（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "swap" "fail" "mkswap/swapon 失败，已清理"
    return 1
    fi
  fi
  if ! grep -q "$path" "$(sysroot_path /proc/swaps)" 2>/dev/null; then
    swapoff "$path" >/dev/null 2>&1 || true
    rm -f "$path"
    [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_detail "验证失败：Swap 列表里没有新文件，已关闭并删除（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "swap" "rollback" "验证失败，已关闭并删除 swapfile"
    return 1
  fi
  # fstab 去重：已有 /swapfile swap 行（任意选项）只保留第一条，
  # 重复行删掉；没有才追加。避免每次重跑叠加重复挂载行。
  local _fstab_count=0
  [ -f "$fstab" ] && _fstab_count=$(grep -cE '^[[:space:]]*/swapfile[[:space:]]+[^[:space:]]+[[:space:]]+swap([[:space:]]|$)' "$fstab" 2>/dev/null || true); _fstab_count=${_fstab_count:-0}
  if [ "${_fstab_count:-0}" != "1" ]; then
    content=""
    if [ -f "$fstab" ]; then
      content=$(awk '/^[[:space:]]*\/swapfile[[:space:]]+[^[:space:]]+[[:space:]]+swap([[:space:]]|$)/{ if(seen) next; seen=1 } {print}' "$fstab")
    fi
    [ "${_fstab_count:-0}" = "0" ] && content="${content:+$content
}/swapfile none swap sw 0 0 # vpsdazi"
    content="${content}
"
    if ! _exec_write_file "$fstab" "swap" 644 "$content" || \
       [ "$(grep -cE '^[[:space:]]*/swapfile[[:space:]]+[^[:space:]]+[[:space:]]+swap([[:space:]]|$)' "$fstab" 2>/dev/null)" != "1" ]; then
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
  # C：搭子自建 Swap 才写 swappiness=10（少用 Swap 兜底、不拖慢）；已有用户设定不覆盖
  local _swap_note=""
  local _sw_eff; _sw_eff=$(_exec_sysctl_effective 'vm\.swappiness')
  if [ -n "$_sw_eff" ] && [ "${_sw_eff##*	}" != "$(sysroot_path /etc/sysctl.d/99-vpsdazi-swappiness.conf)" ]; then
    _swap_note="；已有 swappiness 设定（${_sw_eff%%	*}，来源 ${_sw_eff##*	}），保留不覆盖"
  elif _exec_write_file "$(sysroot_path /etc/sysctl.d/99-vpsdazi-swappiness.conf)" "swap" 644 "# vpsdazi：自建 Swap 兜底，swappiness=10
vm.swappiness = 10
"; then
    sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
    _swap_note="；swappiness=10 已写（sysctl.d drop-in，可删该文件恢复）"
  fi
  managed_record "$path" "none" "size:${size_mb}M" "swap" || true
  _exec_hist "swap" "swapfile" "已启用 ${size_mb} MB /swapfile 并写入 fstab"
  _EXEC_STEP_STATE="success_verified"
  _exec_detail "Swap 已启用 ${size_mb} MB（/swapfile，fstab 持久化已验证；重启后跑 swapon --show 复查，撤销：swapoff /swapfile 并删 fstab 里 # vpsdazi 行）${_swap_note}"
  return 0
}

# ---------- 模块 5 子项：BBR（直接开，不询问） ----------
# 内核支持才启用原生 BBR（不换内核、只写拥塞控制与队列两项）；
# 不支持/容器/tcpfit 已接管直接跳过不判失败。失败删配置并恢复原值。
step_bbr() {
  local path content backup old_cc old_qdisc current
  if [ "$(_d D_TCPFIT_MANAGED no)" = "yes" ] && [ "${_EXEC_PERF_FALLBACK:-}" != "yes" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "检测到 tcpfit 调优记录，BBR/TCP 可能由它管理，跳过不覆盖"
    _exec_hist "bbr" "skip" "tcpfit 所有权，跳过 BBR"
    return 2
  fi
  if [ "$(_d D_BBR unknown)" = "bbr" ]; then
    # 合并覆盖查：BBR+队列一起看，cake/fq_codel 同样算已验证
    case "$(_d D_QDISC unknown)" in
      fq|cake|fq_codel)
        _EXEC_STEP_STATE="already_ok"
        _exec_detail "已启用 BBR 并验证（队列 $(_exec_val "$(_d D_QDISC unknown)")），保持现状" ;;
      *)
        _EXEC_STEP_STATE="unknown"
        _exec_detail "网络加速（BBR）已启用，但队列是 $(_exec_val "$(_d D_QDISC unknown)")（预期 fq/cake/fq_codel），未验证不冒充已完成" ;;
    esac
    return 0
  fi
  if _exec_is_container; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "容器环境改不了宿主机网络算法，BBR 跳过"
    return 2
  fi
  if [ "$(_d D_BBR_AVAILABLE unknown)" != "yes" ]; then
    # cubic 只是当前算法，不等于内核不支持：可用列表没 bbr 可能只是
    # 模块没加载。modinfo 查不到（不在 PATH/查法差异）不能当不支持，
    # 直接尝试加载模块再重查可用列表，加载失败才判不支持。
    local _modprobe=""
    if command -v modprobe >/dev/null 2>&1; then _modprobe="modprobe"
    elif [ -x "$(sysroot_path /usr/sbin/modprobe)" ]; then _modprobe="$(sysroot_path /usr/sbin/modprobe)"
    elif [ -x "$(sysroot_path /sbin/modprobe)" ]; then _modprobe="$(sysroot_path /sbin/modprobe)"; fi
    if [ -n "$_modprobe" ]; then
      "$_modprobe" tcp_bbr >/dev/null 2>&1 || true
    fi
    # shellcheck disable=SC2034 # D_* 检测字段供后续读取
    if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
      D_BBR_AVAILABLE="yes"
    fi
  fi
  if [ "$(_d D_BBR_AVAILABLE unknown)" != "yes" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "内核不支持或无法确认支持 BBR（modprobe tcp_bbr 后仍无），跳过不换内核硬上"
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
    _exec_detail "网络加速（BBR）验证失败（当前 ${current:-无法确认}），已还原配置和原算法 $old_cc（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "bbr" "rollback" "验证失败，恢复 $old_cc 结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  # 持久化覆盖查：排序更晚的 sysctl 来源（zz-*.conf、/etc/sysctl.conf）
  # 会在重启后覆盖 99，当前生效不等于重启后生效，明说不冒充。
  local _cc_eff _qd_eff
  _cc_eff=$(_exec_sysctl_effective 'net\.ipv4\.tcp_congestion_control')
  _qd_eff=$(_exec_sysctl_effective 'net\.core\.default_qdisc')
  if { [ -n "$_cc_eff" ] && [ "${_cc_eff%%	*}" != "bbr" ]; } || { [ -n "$_qd_eff" ] && [ "${_qd_eff%%	*}" != "fq" ]; }; then
    _EXEC_STEP_STATE="unknown"
    _exec_detail "BBR 当前已生效，但 sysctl 全来源有效值会被覆盖（拥塞 ${_cc_eff:-无}；队列 ${_qd_eff:-无}），重启后可能变回；先处理那份配置再确认持久化"
    _exec_hist "bbr" "override-warn" "cc=${_cc_eff} qdisc=${_qd_eff}"
    return 0
  fi
  _EXEC_STEP_STATE="success_verified"
  local cur_qdisc
  cur_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  _exec_hist "bbr" "enable" "$old_cc -> bbr, qdisc $old_qdisc -> ${cur_qdisc:-unknown}"
  case "$cur_qdisc" in
    fq|cake|fq_codel)
      _exec_detail "网络加速（BBR）已生效并验证（$old_cc -> bbr，队列 $cur_qdisc）" ;;
    *)
    _EXEC_STEP_STATE="unknown"
    _exec_detail "网络加速（BBR）已生效（$old_cc -> bbr），但默认队列是 ${cur_qdisc:-无法确认}（预期 fq/cake/fq_codel），这一项未验证" ;;
  esac
  return 0
}

# ---------- SSH 公共助手 ----------

# 当前用户的 authorized_keys 实际路径（root 用 /root）
_exec_target_user() {
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then echo "$SUDO_USER";
  elif [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then echo "root";
  else id -un 2>/dev/null || echo unknown; fi
}
# 目标用户家目录（逻辑路径，不含 sysroot 前缀）：密钥/公钥都放这里，
# 不写死 /root——目标是普通用户时 /root 下的私钥他 scp 不下来。
_exec_target_home() {
  local tu home
  tu=$(_exec_target_user)
  if [ "$tu" != "root" ] && [ "$tu" != "unknown" ]; then
    home=$(getent passwd "$tu" 2>/dev/null | cut -d: -f6)
    [ -n "$home" ] || home="/home/$tu"
    printf '%s' "$home"
  elif [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then
    printf '%s' "/root"
  else
    printf '%s' "${HOME:-/nonexistent-home}"
  fi
}
_exec_authorized_keys() {
  sysroot_path "$(_exec_target_home)/.ssh/authorized_keys"
}

_exec_fix_ak_owner() { # 属主必须是目标用户并回读验证，失败返回 1 不吞
  local f tu; f=$(_exec_authorized_keys); tu=$(_exec_target_user)
  case "$tu" in root|unknown|'') return 0 ;; esac
  chown "$tu" "$(dirname "$f")" "$f" 2>/dev/null || return 1
  [ "$(stat -c %U "$(dirname "$f")" 2>/dev/null)" = "$tu" ] && [ "$(stat -c %U "$f" 2>/dev/null)" = "$tu" ]
}
_exec_pubkey_line_valid() {
  printf '%s' "$1" | grep -Eq '^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]][A-Za-z0-9+/=]+([[:space:]].*)?$'
}

# 某 authorized_keys 是否有可用无限制公钥：注释行/空行不算；
# command= 只看选项区（钥前字段），注释里写 command= 不误杀；
# 受限钥（command=）与损坏行不算有钥。逐行复用同一格式校验。
_exec_ak_file_has_key() { # file
  local f="$1" line opts keypart
  [ -f "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    # 找钥类型起始位置：行首即钥=无选项；否则选项区在钥类型之前
    keypart=$(printf '%s' "$line" | grep -oE '(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa[^[:space:]]*)[[:space:]][A-Za-z0-9+/=]+.*' | head -n1)
    [ -n "$keypart" ] || continue
    opts="${line%%"$keypart"*}"
    case "$opts" in *command=*) continue ;; esac
    if _exec_pubkey_line_valid "$keypart"; then return 0; fi
  done < "$f"
  return 1
}
_exec_authorized_keys_has_key() {
  local f
  f=$(_exec_authorized_keys)
  [ -n "${SUDO_USER:-}" ] && echo "提示：经 sudo 运行，公钥可能在 $SUDO_USER 的 ~/.ssh/authorized_keys。" >&2
  _exec_ak_file_has_key "$f"
}

# SSH 服务/socket 统一辅助（AWS Debian 13 真机实测定版）：
# - 停 ssh.service 不断当前会话（KillMode=process，会话是独立进程）；
# - socket 模式（Accept=no）新连接激活 ssh.service，service 已激活时
#   单独 restart ssh.socket 被拒（Socket service already active）；
# - 改监听端口的正确顺序：daemon-reload -> 停 service -> restart
#   socket -> 验证 socket active + Listen/实际监听。
_exec_ssh_unit_active() { # unit
  [ "$(systemctl is-active "$1" 2>/dev/null | head -n1)" = "active" ]
}
_exec_ssh_active_socket_unit() {
  local u
  for u in ssh.socket sshd.socket; do
    if _exec_ssh_unit_active "$u"; then printf '%s' "$u"; return 0; fi
  done
  return 1
}
_exec_ssh_active_service_unit() {
  local u
  for u in ssh.service sshd.service; do
    if _exec_ssh_unit_active "$u"; then printf '%s' "$u"; return 0; fi
  done
  return 1
}
_exec_ssh_socket_unit_known() {
  local u
  u=$(_exec_ssh_active_socket_unit) && { printf '%s' "$u"; return 0; }
  for u in ssh.socket sshd.socket; do
    if systemctl cat "$u" >/dev/null 2>&1; then printf '%s' "$u"; return 0; fi
  done
  return 1
}
_exec_ssh_socket_mode() { # echo yes/no
  if [ "$(_d D_SSH_SOCKET unknown)" = "yes" ]; then echo yes; return 0; fi
  if _exec_ssh_active_socket_unit >/dev/null; then echo yes; return 0; fi
  local u sock_en="" svc_en=""
  for u in ssh.socket sshd.socket; do
    [ "$(systemctl is-enabled "$u" 2>/dev/null | head -n1)" = "enabled" ] && sock_en=yes
  done
  for u in ssh.service sshd.service; do
    [ "$(systemctl is-enabled "$u" 2>/dev/null | head -n1)" = "enabled" ] && svc_en=yes
  done
  if [ "$sock_en" = "yes" ] && [ "$svc_en" != "yes" ]; then echo yes; else echo no; fi
}
# reload 分模式：service active 才 reload 它；socket 监听中新连接
# 直接读新配置，不硬拉 service；两者都不 active 如实失败不擅自启动。
_exec_ssh_reload() {
  local svc
  svc=$(_exec_ssh_active_service_unit) && { systemctl reload "$svc" 2>/dev/null; return $?; }
  _exec_ssh_active_socket_unit >/dev/null && return 0
  return 1
}
# 改监听（端口/ListenStream）统一生效：socket 模式先停 service
# 再 restart socket 并验证 active；service 模式必须 restart service
# 不能 reload：sshd reload(HUP) 不新增/不撤销监听端口（AWS 真机实证：
# 双监听 reload 后新端口不监听、回滚 reload 后旧端口也读不到）。
# restart 不断现有会话（KillMode=process）。
_exec_ssh_restart_apply() {
  if [ "$(_exec_ssh_socket_mode)" = "yes" ]; then
    local unit svc
    unit="${_EXEC_SSH_SOCKET_UNIT:-}"
    [ -n "$unit" ] || unit=$(_exec_ssh_socket_unit_known) || return 1
    systemctl daemon-reload >/dev/null 2>&1 || return 1
    svc=$(_exec_ssh_active_service_unit) && { systemctl stop "$svc" >/dev/null 2>&1 || return 1; }
    systemctl restart "$unit" >/dev/null 2>&1 || return 1
    _exec_ssh_unit_active "$unit"
    return $?
  fi
  local svc u
  svc=$(_exec_ssh_active_service_unit) || {
    # service 已停但开机自启：恢复场景须拉起来，否则恢复等于没恢复
    for u in ssh.service sshd.service; do
      if [ "$(systemctl is-enabled "$u" 2>/dev/null | head -n1)" = "enabled" ]; then svc="$u"; break; fi
    done
  }
  [ -n "${svc:-}" ] || return 1
  systemctl restart "$svc" >/dev/null 2>&1 || return 1
  _exec_ssh_unit_active "$svc"
}
# 安全网恢复命令里的同口径生效片段（独立 sh 执行，设 _a=ok/fail）
_exec_ssh_apply_cmd() {
  # shellcheck disable=SC2016 # 字面片段在恢复时由独立 sh 执行，此处不展开
  printf '%s' '_a=fail; _sock=""; for _u in ssh.socket sshd.socket; do if [ "$(systemctl is-active "$_u" 2>/dev/null)" = active ]; then _sock="$_u"; fi; done; if [ -n "$_sock" ]; then systemctl daemon-reload 2>/dev/null; systemctl stop ssh.service 2>/dev/null; systemctl stop sshd.service 2>/dev/null; if systemctl restart "$_sock" 2>/dev/null && [ "$(systemctl is-active "$_sock" 2>/dev/null)" = active ]; then _a=ok; fi; elif [ "$(systemctl is-active ssh.service 2>/dev/null)" = active ] || [ "$(systemctl is-enabled ssh.service 2>/dev/null)" = enabled ]; then systemctl restart ssh.service 2>/dev/null && [ "$(systemctl is-active ssh.service 2>/dev/null)" = active ] && _a=ok; elif [ "$(systemctl is-active sshd.service 2>/dev/null)" = active ] || [ "$(systemctl is-enabled sshd.service 2>/dev/null)" = enabled ]; then systemctl restart sshd.service 2>/dev/null && [ "$(systemctl is-active sshd.service 2>/dev/null)" = active ] && _a=ok; elif [ "$(systemctl is-enabled ssh.socket 2>/dev/null)" = enabled ] && [ "$(systemctl is-enabled ssh.service 2>/dev/null)" != enabled ]; then systemctl daemon-reload 2>/dev/null; if systemctl restart ssh.socket 2>/dev/null && [ "$(systemctl is-active ssh.socket 2>/dev/null)" = active ]; then _a=ok; fi; fi'
}

# kbd/challenge 两别名任一 yes 即密码类登录还开着；全部出现的值
# 都 no 且至少一个才算关（同 detect 口径，不 grep 到一行 no 就过）。
_exec_kbd_disabled() {
  local vals
  vals=$(sshd -T 2>/dev/null | awk '$1=="kbdinteractiveauthentication"||$1=="challengeresponseauthentication"{print tolower($2)}')
  [ -n "$vals" ] || return 1
  ! printf '%s\n' "$vals" | grep -qvx 'no'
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
  _EXEC_SSH_SNAPSHOT_EPOCH=""
  _EXEC_SSH_SYNTAX_OK="unknown"; _EXEC_SSH_EFFECTIVE_OK="unknown"
  _EXEC_SSH_LISTEN_OK="unknown"; _EXEC_SSH_SECOND_CONN="unknown"
  _EXEC_SSH_TIMER_VERIFIED="unknown"; _EXEC_SSH_TIMER_CANCELLED="unknown"
  _EXEC_SSH_PEERS_BEFORE=""
  _EXEC_ROLLBACK_VERIFIED=""
}

# 实际监听检查：ss -tln 读监听端口集合。返回 0 预期端口全在听；
# 1 ss 不可用/读不到（证据不明）；2 读到了但预期端口没在听（确证缺失）
_exec_ssh_listen_check() {
  local expected="$1" out rc ports p
  # 端口未知/不合法：无法核对，返回 1（unknown）不回滚，不拿 unknown 当端口匹配
  case ",$expected," in
    *",unknown,"*|",," ) return 1 ;;
  esac
  case "$expected" in *[!0-9,]*) return 1 ;; esac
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
  local old_ifs="${IFS-$' \t\n'}"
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
#    socket 激活状态（停 service + restart socket 统一生效）；
# 3) 超时恢复执行后自核验（配置已还原、sshd -t 通过）并把结果写 history.log；
# 4) 用户第二终端验证成功后，程序协助一键取消并验证 timer 已停，
#    不是只打印一条命令让他自己敲。
# 返回 0 安全网已验证（已取消或保留中），1 调度/验证失败，2 无 systemd-run。
# _exec_ssh_timed_restore <配置文件> <备份|none> <模块> [额外恢复命令]
_EXEC_SAFETY_NET_UNVERIFIED=""
_EXEC_SSH_TIMER_UNIT=""
_EXEC_SSH_PEERS_BEFORE=""

# UFW 精确放行核对：必须是入站 ALLOW 且来源 Anywhere（v4 或 v6），
# ALLOW OUT / 指定来源 / LIMIT / 子串端口都不算新 SSH 入口已放行
_exec_ufw_allow_in_anywhere() { # port [proto] [v6only]：默认只认 IPv4 行
  local _proto="${2:-tcp}" _v6="${3:-}" _st
  _st=$(LC_ALL=C ufw status numbered 2>/dev/null)
  [ -n "$_st" ] || _st=$(LC_ALL=C ufw status 2>/dev/null)
  [ -n "$_st" ] || return 1
  # 与 commands.sh 共用首匹配解析（双栈分别验证，口径一致）
  if declare -F vpscmd_ufw_parse_rules >/dev/null 2>&1; then
    printf '%s\n' "$_st" | vpscmd_ufw_parse_rules "$1" "$_proto" active "$_v6" >/dev/null
    return $?
  fi
  if [ "$_v6" = "v6only" ]; then
    printf '%s\n' "$_st" | grep -Eq "(^|\][[:space:]]*)($1(/$_proto)?|OpenSSH)[[:space:]]+\(v6\)[[:space:]]+ALLOW( IN)?[[:space:]]+Anywhere \(v6\)([[:space:]]+#.*)?[[:space:]]*$"
  elif [ "$_proto" = "tcp" ]; then
    printf '%s\n' "$_st" | grep -Eq "(^|\][[:space:]]*)($1(/tcp)?|OpenSSH)[[:space:]]+ALLOW( IN)?[[:space:]]+Anywhere([[:space:]]+#.*)?[[:space:]]*$"
  else
    printf '%s\n' "$_st" | grep -Eq "(^|\][[:space:]]*)($1(/$_proto)?)[[:space:]]+ALLOW( IN)?[[:space:]]+Anywhere([[:space:]]+#.*)?[[:space:]]*$"
  fi
}

# 当前 SSH 已建立连接的对端集合（程序核对第二连接的证据之一）
_exec_ssh_peers() {
  local ports="$1" out
  command -v ss >/dev/null 2>&1 || return 1
  out=$(ss -tnH state established 2>/dev/null) || return 1
  [ -n "$out" ] || { echo ""; return 0; }
  # ss -tnH state established 无 State 列，按地址模式取最后两个地址字段
  printf '%s\n' "$out" | awk -v ports=",$ports," '
    { lp=""; pp=""; for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/){lp=pp; pp=$i}
      n=split(lp,a,":"); port=a[n];
      if (lp!="" && index(ports, "," port ",") > 0) print pp }' | sort -u | paste -sd, -
}
_EXEC_SSH_SNAPSHOT_EPOCH=""
_exec_ssh_snapshot_peers() {
  # 每独立事务新快照：旧事务的连接/证据不复用（关旧是新事务，
  # 必须以关旧前的连接为基线，不能拿改端口时的新连接充数）
  _EXEC_SSH_SNAPSHOT_EPOCH=$(date +%s)
  case "${1:-}" in ''|unknown) _EXEC_SSH_PEERS_BEFORE="unknown"; return 0 ;; esac
  _EXEC_SSH_PEERS_BEFORE=$(_exec_ssh_peers "$1") || _EXEC_SSH_PEERS_BEFORE="unknown"
}
# 第二终端登录命令示例：照抄就能用。服务器地址取当前会话的
# SSH_CONNECTION 第 3 字段（本机侧地址），拿不到用占位符明说替换。
# 当前会话的真实服务器地址（SSH_CONNECTION 本机侧）；取不到输出空，
# 调用方如实说占位要替换，绝不拿占位符冒充已填真实地址。
_EXEC_PUBLIC_HOST=""
_exec_ssh_session_host() {
  local _host=""
  [ -n "${SSH_CONNECTION:-}" ] && _host=$(printf '%s' "$SSH_CONNECTION" | awk '{print $3}')
  case "$_host" in ''|*[!0-9A-Fa-f.:-]*) _host="" ;; esac
  # sudo 常清掉 SSH_CONNECTION；云机器 SSH_CONNECTION 本机侧也常是
  # 私网地址，外网照抄连不上。私网或取不到时查一次公网出口地址
  # （只在要给用户照抄命令时查，Cloudflare trace，严格校验 IPv4）。
  case "$_host" in
    ''|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|127.*)
      if [ -z "$_EXEC_PUBLIC_HOST" ] && command -v curl >/dev/null 2>&1; then
        _EXEC_PUBLIC_HOST=$(curl -4 -fsS --max-time 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' | head -1)
        case "$_EXEC_PUBLIC_HOST" in *[!0-9.]*|'') _EXEC_PUBLIC_HOST="" ;; esac
      fi
      [ -n "$_EXEC_PUBLIC_HOST" ] && _host="$_EXEC_PUBLIC_HOST" ;;
  esac
  printf '%s' "$_host"
}
_exec_ssh_login_example() { # ports
  local _port="${1%%,*}" _host _user
  _user=$(_exec_target_user); [ "$_user" = unknown ] && _user="你的用户名"
  _host=$(_exec_ssh_session_host)
  [ -n "$_host" ] || _host="你的服务器IP"
  case "$_host" in *:*) _host="[$_host]" ;; esac
  printf 'ssh -p %s %s@%s' "${_port:-22}" "$_user" "$_host"
}

# 第二终端验证指引（通用，不假设你用什么终端软件）：命令里已填
# 真实地址（SSH_CONNECTION 本机侧）/用户名/端口，照抄即可；
# 讲清首次 yes、私钥、sudo -i、只验一次与连不上时的救援路径。
# $1=端口（逗号串取第一个） $2=key 时按密钥登录讲，默认通用。
_exec_ssh_login_guide() {
  local ports="$1" mode="${2:-any}" user
  user=$(_exec_target_user)
  echo ""
  _exec_print_subhead "新开一个连接验证（不要关当前窗口）" 2
  echo ""
  _exec_print_danger "不要关当前窗口，也不要在当前窗口里输下面这行。" 2
  _exec_print_dim "在你自己电脑上另外开一个终端窗口或标签页。用什么终端软件都行，用你现在连接这台机器的同一个客户端新开连接也可以。" 2
  echo ""
  _exec_command_box "$(_exec_ssh_login_example "$ports")" 2
  echo ""
  if [ -n "$(_exec_ssh_session_host)" ] && [ "$user" != "unknown" ]; then
    case "$(_exec_ssh_session_host)" in
      10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|127.*)
        _exec_print_dim "上面填的是这台机器的内网地址：和它在同一内网时可照抄；从外网登录请把地址换成你平时用的公网 IP 或域名。" 2 ;;
      *)
        _exec_print_dim "上面已填好这台机器的真实地址、用户名和端口，照抄整行回车。" 2 ;;
    esac
  else
    _exec_print_dim "上面命令里的地址/用户名没能自动取到，是占位符：把「你的服务器IP」换成你平时登录这台机器用的公网 IP 或域名（用户名不对也换成你的），再回车，不要照抄占位符。" 2
  fi
  echo ""
  _exec_print_dim "第一次连这个地址/端口时，它会问 Are you sure you want to continue connecting，输入 yes 回车（只第一次问；以后再问说明服务器指纹变了，先核对再决定，不要习惯性 yes）。" 2
  echo ""
  if [ "$mode" = "key" ]; then
    _exec_print_dim "密钥登录：私钥在你自己电脑上，放在默认位置会被自动找到；不在默认位置就在命令里加 -i 私钥路径。问私钥口令时输入不显示是正常的。私钥不要传到服务器、不要发给任何人。" 2
  else
    _exec_print_dim "输密码时屏幕不显示任何字符是正常的，输完回车。用密钥登录的，私钥在你自己电脑上自动找到，不在默认位置加 -i 私钥路径；私钥不要传到服务器。" 2
  fi
  if [ "$user" != "root" ] && [ "$user" != "unknown" ]; then
    echo ""
    # sudo 密码提示与实际状态一致：密码登录已关的机器多半免密 sudo
    # 或根本没有登录密码可输，不能一律说要输登录密码。
    if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
      _exec_print_dim "登录成功后如果需要管理员权限，执行 sudo -i 切到 root（这台机器密码登录已关闭，sudo 多半免密；若它问密码，输的是这个账户自己的 sudo 密码，不是 SSH 登录密码）。" 2
    else
      _exec_print_dim "登录成功后如果需要管理员权限，执行 sudo -i 切到 root（问密码时输你自己的账户密码；配了免密 sudo 就不会问）。" 2
    fi
  fi
  echo ""
  _exec_print_success "登录成功后保持第二终端连着不要关，回来输入 1。只验这一次，后面不会让你重复登录验证。" 2
  echo ""
  _exec_print_dim "连不上也不要关当前窗口：先看报错（端口/地址/云安全组有没有放行这个端口），安全网会在 10 分钟后自动恢复原配置；实在进不去，用云厂商控制台的救援/VNC/串口登录进去改回，或等安全网恢复后再试。" 2
}

# 组合证据：快照后出现落目标端口的新 TCP 连接，且同来源 IP 在
# 系统日志有 Accepted 记录；密钥场景只认 Accepted publickey
# 且目标账户。缺一不算，读不到 unknown，用户输入 1 本身不作证据。
# _exec_ssh_second_conn_evidence <ports> [any|publickey] [user]
_exec_ssh_second_conn_evidence() {
  local ports="$1" require="${2:-any}" user="${3:-}" existing_ok="${4:-}" now p ip new_ips=""
  case "$ports" in ''|unknown) echo unknown; return 0 ;; esac
  [ -n "$user" ] || user=$(_exec_target_user)
  now=$(_exec_ssh_peers "$ports") || { echo unknown; return 0; }
  [ "${_EXEC_SSH_PEERS_BEFORE-unknown}" = "unknown" ] && { echo unknown; return 0; }
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a arr=($now)
  IFS="$old_ifs"
  for p in "${arr[@]}"; do
    [ -n "$p" ] || continue
    case ",$_EXEC_SSH_PEERS_BEFORE," in
      *",$p,"*) ;;
      *) ip=$(printf '%s' "$p" | sed 's/:[0-9]*$//;s/^\[//;s/\]$//;s/^::ffff:\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/')
         [ -n "$ip" ] && new_ips="${new_ips:+$new_ips,}$ip" ;;
    esac
  done
  local _since="${_EXEC_SSH_SNAPSHOT_EPOCH:-}"
  if [ -z "$new_ips" ] && [ "$existing_ok" = "existing" ]; then
    # 关旧端口事务专用：第二终端在双监听阶段已用新端口登录并保持
    # 连接，关旧后它仍在新端口上——这本身就是新端口能登录的证据，
    # 不要求再产生一条新登录（旧逻辑因此永远核对不过，li 实测）。
    # 仍须同来源 Accepted 记录佐证账户/认证方式，窗口放宽到 1 小时；
    # 当前会话本身（SSH_CONNECTION 对端）不算第二连接。
    local _self=""
    [ -n "${SSH_CONNECTION:-}" ] && _self="$(printf '%s' "$SSH_CONNECTION" | awk '{print $1}')":$(printf '%s' "$SSH_CONNECTION" | awk '{print $2}')
    for p in "${arr[@]}"; do
      [ -n "$p" ] || continue
      [ "$p" = "$_self" ] && continue
      ip=$(printf '%s' "$p" | sed 's/:[0-9]*$//;s/^\[//;s/\]$//;s/^::ffff:\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/')
      [ -n "$ip" ] && new_ips="${new_ips:+$new_ips,}$ip"
    done
    [ -n "$_since" ] && _since=$((_since - 3600))
  fi
  [ -n "$new_ips" ] || { echo no; return 0; }
  if [ -z "$_since" ] || ! command -v journalctl >/dev/null 2>&1; then
    echo unknown; return 0
  fi
  # socket 激活时登录日志在 ssh@*.service 实例/sshd-session 标识下，
  # 用 _SYSTEMD_UNIT/SYSLOG_IDENTIFIER 的 OR 匹配（+ 分组）一并覆盖。
  if journalctl --since "@$_since" --no-pager \
      _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service \
      + _SYSTEMD_UNIT=ssh.socket + _SYSTEMD_UNIT=sshd.socket \
      + SYSLOG_IDENTIFIER=sshd-session + SYSLOG_IDENTIFIER=sshd-auth \
      + SYSLOG_IDENTIFIER=sshd 2>/dev/null | awk -v ips=",$new_ips," -v req="$require" -v user="$user" '
      { for(i=1;i<=NF;i++) if($i=="Accepted" && $(i+2)=="for" && $(i+3)==user && $(i+4)=="from" && index(ips, "," $(i+5) ",")>0) {
          if (req!="publickey" || $(i+1)=="publickey") found=1 } }
      END { exit !found }'; then
    echo yes
  else
    echo no
  fi
}


# 安全网先行：在任何 SSH 修改之前注册 10 分钟自动恢复并验证 timer 存在。
# 无 systemd-run 或注册/验证失败返回非 0，调用方必须中止修改（只读建议）。
# 安全网状态按模块拆分：改端口与关密码两网并存互不覆盖；旧单文件兼容读取/清理
_exec_ssh_state_file() { # module
  case "$1" in
    ssh-port) echo "$(state_dir)/ssh-restore-port.state" ;;
    ssh-password-off) echo "$(state_dir)/ssh-restore-password.state" ;;
    *) echo "$(state_dir)/ssh-restore-$(printf '%s' "$1" | tr -cd 'a-z0-9-').state" ;;
  esac
}
_EXEC_SSH_TIMER_UNIT_PORT=""; _EXEC_SSH_TIMER_UNIT_PASSWORD=""
_exec_ssh_timer_set() { # module unit
  case "$1" in
    ssh-port) _EXEC_SSH_TIMER_UNIT_PORT="$2" ;;
    ssh-password-off) _EXEC_SSH_TIMER_UNIT_PASSWORD="$2" ;;
  esac
  _EXEC_SSH_TIMER_UNIT="$2"
}
_exec_ssh_timer_get() { # module -> unit (回退当前全局，兼容旧调用)
  case "$1" in
    ssh-port) printf '%s' "${_EXEC_SSH_TIMER_UNIT_PORT:-$_EXEC_SSH_TIMER_UNIT}" ;;
    ssh-password-off) printf '%s' "${_EXEC_SSH_TIMER_UNIT_PASSWORD:-$_EXEC_SSH_TIMER_UNIT}" ;;
    *) printf '%s' "$_EXEC_SSH_TIMER_UNIT" ;;
  esac
}
# 安全网状态落盘+回读核验：写失败/回读不一致返回 1，调用方必须停手
# （取消已挂 timer、不做修改），不许 || true 吞掉——状态丢了 doctor/
# 开机检查/遗留检查全瞎，等于安全网不可见不可取消。
# _exec_safety_state_write <文件> <unit> <deadline_epoch> <restore_cmd> [额外行...]
_exec_safety_state_write() {
  local file="$1" unit="$2" deadline="$3" restore_cmd="$4"; shift 4
  state_ensure_dir >/dev/null 2>&1 || return 1
  [ ! -L "$file" ] || return 1
  local tmp
  tmp=$(mktemp "$(dirname "$file")/.safety-state.XXXXXX" 2>/dev/null) || return 1
  {
    printf 'unit=%s\n' "$unit"
    local _extra
    for _extra in "$@"; do printf '%s\n' "$_extra"; done
    printf 'deadline_epoch=%s\n' "$deadline"
    printf 'restore_cmd=%s\n' "$restore_cmd"
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$file" 2>/dev/null || { rm -f "$tmp"; return 1; }
  # 回读核验：关键三行逐字一致、权限 600，才算落盘成功
  grep -Fxq "unit=$unit" "$file" 2>/dev/null || return 1
  grep -Fxq "deadline_epoch=$deadline" "$file" 2>/dev/null || return 1
  grep -Fxq "restore_cmd=$restore_cmd" "$file" 2>/dev/null || return 1
  [ "$(stat -c %a "$file" 2>/dev/null)" = "600" ] || return 1
  return 0
}
# 状态写失败时取消刚挂的 timer 并验证已停；取消也失败明说 timer 还在
_exec_safety_arm_abort() { # unit module
  _EXEC_SAFETY_NET_UNVERIFIED="yes"
  _EXEC_SSH_TIMER_VERIFIED="no"; _EXEC_SSH_TIMER_CANCELLED="no"
  if systemctl stop "$1.timer" >/dev/null 2>&1 \
     && [ "$(systemctl is-active "$1.timer" 2>/dev/null | head -n1)" != "active" ]; then
    _EXEC_SSH_TIMER_CANCELLED="yes"
    echo "安全网状态写入/回读核验失败，已取消刚挂的自动恢复 timer 并验证已停，修改尚未开始，先查状态目录权限/磁盘再重跑。"
  else
    echo "安全网状态写入/回读核验失败，修改尚未开始；但取消 timer 未验证，10 分钟后它可能自动还原一次，不要关窗口，先手动 systemctl stop $1.timer 并核对。"
  fi
  _exec_hist "$2" "warn" "安全网状态落盘/回读失败，已停手未修改（$1）"
}

# 安全网持久化：状态文件含 restore_cmd，开机检查服务在重启后若已过
# deadline 或 timer 丢失则执行恢复并核验，验证后才删状态（取消失败保留）
_exec_safety_boot_install() {
  local dir script unit_file
  dir=$(state_dir); script="$dir/safety-boot-check.sh"
  unit_file="$(sysroot_path /etc/systemd/system/vpsdazi-safety-check.service)"
  mkdir -p "$dir" "$(dirname "$unit_file")" 2>/dev/null || return 1
  # 状态目录按实际 state_dir 写进脚本，不硬编码 /var/lib/vpsdazi
  cat > "$script" <<EOS
#!/bin/sh
for st in "$dir"/ssh-restore-*.state "$dir"/ufw-disable.state; do
  [ -f "\$st" ] || continue
  deadline=\$(sed -n 's/^deadline_epoch=//p' "\$st" | head -1)
  cmd=\$(sed -n 's/^restore_cmd=//p' "\$st" | head -1)
  unit=\$(sed -n 's/^unit=//p' "\$st" | head -1)
  now=\$(date +%s)
  case "\$deadline" in ''|*[!0-9]*) continue ;; esac
  if [ "\$now" -ge "\$deadline" ] && [ -n "\$cmd" ]; then
    sh -c "\$cmd"
  elif [ -n "\$unit" ] && [ -n "\$cmd" ] && command -v systemd-run >/dev/null 2>&1; then
    # 10 分钟内重启 timer 丢失：剩余时间内重挂 timer，不等 deadline 裸奔
    if [ "\$(systemctl is-active "\$unit.timer" 2>/dev/null)" != "active" ]; then
      remain=\$((deadline - now))
      [ "\$remain" -gt 0 ] && systemd-run --collect --on-active="\${remain}s" --unit="\$unit" /bin/sh -c "\$cmd" >/dev/null 2>&1 || true
    fi
  fi
done
EOS
  chmod 700 "$script" 2>/dev/null || true
  local _boot_ok=yes
  [ -s "$script" ] || _boot_ok=no
  [ "$(stat -c %a "$script" 2>/dev/null)" = "700" ] || _boot_ok=no
  cat > "$unit_file" <<EOF
[Unit]
Description=vpsdazi safety-net boot check
After=network.target ssh.service sshd.service
[Service]
Type=oneshot
ExecStart=$script
[Install]
WantedBy=multi-user.target
EOF
  [ -s "$unit_file" ] || _boot_ok=no
  grep -q "^ExecStart=$script\$" "$unit_file" 2>/dev/null || _boot_ok=no
  systemctl daemon-reload >/dev/null 2>&1 || _boot_ok=no
  systemctl enable vpsdazi-safety-check.service >/dev/null 2>&1 || _boot_ok=no
  [ "$(systemctl is-enabled vpsdazi-safety-check.service 2>/dev/null)" = "enabled" ] || _boot_ok=no
  _EXEC_SAFETY_BOOT_VERIFIED="$_boot_ok"
  [ "$_boot_ok" = "yes" ]
}
_exec_safety_boot_maybe_remove() {
  local st found=0
  for st in "$(state_dir)"/ssh-restore-*.state "$(state_dir)/ufw-disable.state"; do
    [ -f "$st" ] && found=1
  done
  if [ "$found" -eq 0 ]; then
    systemctl disable vpsdazi-safety-check.service >/dev/null 2>&1 || true
    rm -f "$(sysroot_path /etc/systemd/system/vpsdazi-safety-check.service)" "$(state_dir)/safety-boot-check.sh" 2>/dev/null || true
    systemctl daemon-reload >/dev/null 2>&1 || true
    # 验证真清掉：unit 文件与脚本都不在、is-enabled 非 enabled
    [ ! -e "$(sysroot_path /etc/systemd/system/vpsdazi-safety-check.service)" ] \
      && [ ! -e "$(state_dir)/safety-boot-check.sh" ] \
      && [ "$(systemctl is-enabled vpsdazi-safety-check.service 2>/dev/null | head -n1)" != "enabled" ]
    return $?
  fi
  return 0
}
# 调用方 arm 前设置：恢复后应真监听的原端口集合、防火墙恢复核验片段
# （片段须设 _fw=ok/fail）。arm 捕获后清零，不跨事务复用。
_EXEC_SAFETY_EXPECT_PORTS=""
_EXEC_SAFETY_FW_VERIFY_CMD=""
_EXEC_ROLLBACK_VERIFIED=""
# _exec_ssh_safety_net_arm <配置文件> <备份|none> <模块> [额外恢复命令]
_exec_ssh_safety_net_arm() {
  local conf="$1" backup="$2" module="$3" extra="${4:-}" unit restore_cmd hist state
  local expect_ports="${_EXEC_SAFETY_EXPECT_PORTS:-}" fw_verify="${_EXEC_SAFETY_FW_VERIFY_CMD:-}"
  _EXEC_SAFETY_EXPECT_PORTS=""; _EXEC_SAFETY_FW_VERIFY_CMD=""
  _EXEC_SSH_TIMER_UNIT=""
  if ! _exec_has_systemd_run; then
    _EXEC_SSH_TIMER_VERIFIED="no"; _EXEC_SSH_TIMER_CANCELLED="no"
    echo "拒绝修改 SSH：没有 systemd-run，无法在修改前建立可信的限时自动恢复。"
    echo "只读建议：先确认云厂商控制台/救援模式可用，再人工按官方文档改，并保留旧入口验证。"
    return 2
  fi
  if [ -z "$backup" ] || [ "$backup" = "failed" ]; then
    echo "拒绝修改 SSH：旧配置备份失败，不注册删除型恢复任务，没有做任何修改。"
    _EXEC_SAFETY_NET_UNVERIFIED="yes"
    _EXEC_SSH_TIMER_VERIFIED="no"; _EXEC_SSH_TIMER_CANCELLED="no"
    _exec_hist "$module" "warn" "备份失败，中止修改，未注册恢复任务"
    return 1
  fi
  unit="vpsdazi-ssh-restore-${module}-$(TZ=Asia/Shanghai date '+%Y%m%d%H%M%S')-$$"
  local statefile fired
  statefile=$(_exec_ssh_state_file "$module")
  fired="${statefile}.${unit}.fired"
  # fired 绑定唯一 timer/事务：新事务先清理已结束旧事务的残留标记，
  # 残留不阻断本事务取消；本事务标记只认 ${unit} 这一份。
  rm -f "${statefile}.fired" "${statefile}".*.fired 2>/dev/null || true
  if [ "$backup" = "none" ]; then
    restore_cmd="rm -f '$conf'"
  else
    restore_cmd="cp -a '$backup' '$conf'"
  fi
  [ -n "$extra" ] && restore_cmd="$restore_cmd; $extra"
  restore_cmd="$restore_cmd; $(_exec_ssh_apply_cmd)"
  hist="$(state_dir)/history.log"
  # 定时恢复真验证：文件恢复 + sshd -t + service/socket 生效 +
  # 原端口真监听 + 防火墙状态，全过才清状态；缺一保留状态供核查。
  local listen_cmd="_l=fail" _p
  case "$expect_ports" in
    ''|unknown) ;;
    *)
      listen_cmd="_l=ok"
      local _old_ifs="${IFS-$' \t\n'}"; IFS=','
      # shellcheck disable=SC2206
      local -a _exp_arr=($expect_ports)
      IFS="$_old_ifs"
      for _p in "${_exp_arr[@]}"; do
        _p=$(printf '%s' "$_p" | tr -d ' ')
        case "$_p" in ''|*[!0-9]*) listen_cmd="_l=fail" ;;
          *) listen_cmd="$listen_cmd; ss -tln 2>/dev/null | grep -Eq ':${_p}[[:space:]]' || _l=fail" ;;
        esac
      done
      ;;
  esac
  [ -n "$fw_verify" ] || fw_verify="_fw=ok"
  if [ "$backup" = "none" ]; then
    restore_cmd="$restore_cmd; $listen_cmd; $fw_verify; if [ ! -e '$conf' ] && sshd -t 2>/dev/null && [ \"\$_a\" = ok ] && [ \"\$_l\" = ok ] && [ \"\$_fw\" = ok ]; then _v=verified; else _v=unverified; fi"
  else
    restore_cmd="$restore_cmd; $listen_cmd; $fw_verify; if cmp -s '$backup' '$conf' && sshd -t 2>/dev/null && [ \"\$_a\" = ok ] && [ \"\$_l\" = ok ] && [ \"\$_fw\" = ok ]; then _v=verified; else _v=unverified; fi"
  fi
  restore_cmd="touch '$fired' 2>/dev/null; $restore_cmd; printf '%s|$module|timed-restore-fired|自动恢复已执行，核验结果：%s\\n' \"\$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')\" \"\$_v\" >> '$hist' 2>/dev/null || true; if [ \"\$_v\" = verified ]; then rm -f '$statefile' 2>/dev/null; fi"
  if ! systemd-run --collect --on-active=10min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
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
  # 恢复状态落盘+回读核验：失败停手（取消 timer、不修改），不吞错
  if ! _exec_safety_state_write "$(_exec_ssh_state_file "$module")" "$unit" \
      "$(( $(date +%s) + 600 ))" "$restore_cmd" \
      "module=$module" "conf=$conf" "expect_ports=$expect_ports" \
      "armed_at=$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"; then
    _exec_safety_arm_abort "$unit" "$module"
    return 1
  fi
  _EXEC_SSH_TIMER_VERIFIED="yes"
  _exec_ssh_timer_set "$module" "$unit"
  _exec_safety_boot_install || true
  if [ "${_EXEC_SAFETY_BOOT_VERIFIED:-no}" = "yes" ]; then
    echo "安全网已在修改前启动并验证存在（含开机检查服务已启用）：10 分钟后会自动恢复原来的 SSH 配置（含防火墙/socket 状态）。"
  else
    _EXEC_SAFETY_NET_UNVERIFIED="yes"
    echo "安全网 timer 已启动并验证存在；但开机检查服务未验证（重启后可能不自动恢复），10 分钟内不要重启机器。"
  fi
  _exec_hist "$module" "timed-restore" "修改前调度 10 分钟自动恢复并验证（$unit）"
  return 0
}

# 回滚后取消安全网：恢复验证通过才取消；没验证就留着 timer 兜底再还原一次
_exec_cancel_safety_after_restore() { # module
  if [ "${_EXEC_ROLLBACK_VERIFIED:-${_EXEC_RESTORE_VERIFIED:-}}" = "yes" ]; then
    _exec_ssh_safety_net_cancel "$1" || true
  else
    echo "恢复未验证，安全网保留：10 分钟后会自动再还原一次，不要关这个窗口。"
  fi
}
_exec_ssh_safety_net_cancel() {
  local module="${1:-ssh}" state unit
  unit=$(_exec_ssh_timer_get "$module")
  [ -n "$unit" ] || return 0
  # 竞态：恢复 service 已在执行、或本事务 fired 且 timer 已不在
  # （已触发）时取消无效，不能删状态假装取消。fired 残留但 timer
  # 还在倒计时、service 未执行 = 旧残留，不阻断取消。
  local _fired
  _fired="$(_exec_ssh_state_file "$module").${unit}.fired"
  if [ "$(systemctl is-active "${unit}.service" 2>/dev/null | head -n1)" = "active" ] \
     || { [ -e "$_fired" ] && [ "$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n1)" != "active" ]; }; then
    _EXEC_SSH_TIMER_CANCELLED="no"; _EXEC_SAFETY_NET_UNVERIFIED="yes"
    echo "警告：自动恢复已经触发/执行，取消来不及，新配置未保留；状态保留，恢复结果看 vpsdazi doctor / history。"
    return 1
  fi
  if systemctl stop "${unit}.timer" >/dev/null 2>&1; then
    if [ "$(systemctl is-active "${unit}.service" 2>/dev/null | head -n1)" = "active" ]; then
      _EXEC_SSH_TIMER_CANCELLED="no"; _EXEC_SAFETY_NET_UNVERIFIED="yes"
      echo "警告：取消时自动恢复已触发，状态保留，恢复结果看 vpsdazi doctor / history。"
      return 1
    fi
    state=$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n 1)
    if [ "$state" != "active" ]; then
      _EXEC_SSH_TIMER_CANCELLED="yes"
      rm -f "$(_exec_ssh_state_file "$module")" "$(_exec_ssh_state_file "$module").fired" "$(_exec_ssh_state_file "$module")".*.fired 2>/dev/null || true
      _exec_safety_boot_maybe_remove
      _exec_hist "$module" "timed-restore-cancelled" "取消自动恢复并验证已停（$unit）"
      _exec_ssh_timer_set "$module" ""
      return 0
    fi
  fi
  _EXEC_SSH_TIMER_CANCELLED="no"
  _EXEC_SAFETY_NET_UNVERIFIED="yes"
  echo "警告：取消自动恢复失败或验证未通过，timer 可能还在；可先敲 vpsdazi doctor 查看状态，确认新登录后手动取消：systemctl stop ${unit:-$_EXEC_SSH_TIMER_UNIT}.timer"
  return 1
}

# 第 9 步刚在本步内验证过密钥登录的标记：关密码后不重复第二验证
_EXEC_KEY_PREVERIFIED=""
# 修改后等第二连接：用户输入 1 声明 + 程序核对新会话证据，两者齐才取消安全网
_exec_ssh_safety_net_wait() {
  local module="$1" ports="$2" ans ev
  _EXEC_SSH_TIMER_UNIT=$(_exec_ssh_timer_get "$module")
  if [ "$module" = "ssh-password-off" ] && [ "${_EXEC_KEY_PREVERIFIED:-}" = "yes" ]; then
    # 本步内已用密钥在第二终端登录成功且程序核对到证据，关密码只改
    # 密码类认证、sshd -T/监听已验，不再让用户重复登录验证一次。
    _EXEC_KEY_PREVERIFIED=""
    _EXEC_SSH_SECOND_CONN="yes"
    echo "密钥登录已在本步验证通过，不重复第二验证；取消自动恢复并验证 timer 已停。"
    if _exec_ssh_safety_net_cancel "$module"; then
      echo "自动恢复已取消并验证 timer 已停，新配置正式保留。"
    fi
    return 0
  fi
  if ! _exec_is_tty; then
    _EXEC_SSH_SECOND_CONN="unknown"; _EXEC_SSH_TIMER_CANCELLED="no"
    echo "非交互：安全网保留，10 分钟后自动恢复；确认新登录后手动取消自动恢复：systemctl stop ${_EXEC_SSH_TIMER_UNIT}.timer（状态可敲 vpsdazi doctor 查看）。"
    return 0
  fi
  if [ "$module" = "ssh-port-close" ] && [ "${_EXEC_SSH_SECOND_CONN:-}" = "yes" ]; then
    # 只验一次：双监听阶段已用新端口在第二终端验证过，关旧后
    # 只做程序侧核对（那条连接还在新端口上），不再让用户重登。
    ev=$(_exec_ssh_second_conn_evidence "$ports" any "$(_exec_target_user)" existing)
    if [ "$ev" = "yes" ]; then
      echo "刚才第二终端的新端口登录还连着，程序核对通过，不用再登录验证一次。"
      if _exec_ssh_safety_net_cancel "$module"; then
        echo "自动恢复已取消并验证 timer 已停，新配置正式保留。"
      fi
      return 0
    fi
    echo "刚才验证的第二终端好像已经断开（程序没核对到它还在新端口上），需要再确认一次："
  fi
  local _guide_mode=any
  [ "$module" = "ssh-password-off" ] && _guide_mode=key
  _exec_ssh_login_guide "$ports" "$_guide_mode"
  echo "  程序会核对第二条连接，核对通过才取消自动恢复。直接回车=保留安全网，10 分钟后自动恢复。"
  local _try=0
  while [ "$_try" -lt 3 ]; do
  _try=$((_try + 1))
  printf '第二终端已登录请输入 1（回车=不确认）：'
  IFS= read -r ans || ans=""
  if [ "$ans" = "1" ] || [ "$ans" = "verified" ]; then
    local _ev_existing=""
    [ "$module" = "ssh-port-close" ] && _ev_existing="existing"
    if [ "$module" = "ssh-password-off" ] || [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
      ev=$(_exec_ssh_second_conn_evidence "$ports" publickey "$(_exec_target_user)" "$_ev_existing")
    else
      ev=$(_exec_ssh_second_conn_evidence "$ports" any "$(_exec_target_user)" "$_ev_existing")
    fi
    if [ "$ev" = "yes" ]; then
      _EXEC_SSH_SECOND_CONN="yes"
      echo "程序已核对到新的成功登录，第二条独立连接验证通过。"
      if _exec_ssh_safety_net_cancel "$module"; then
        echo "自动恢复已取消并验证 timer 已停，新配置正式保留。"
      fi
      return 0
    fi
    _EXEC_SSH_SECOND_CONN="unknown"; _EXEC_SSH_TIMER_CANCELLED="no"
    echo "你已声明登录成功，但程序没核对到新的成功登录记录，输入本身不作证据。"
    if [ "$_try" -lt 3 ]; then
      echo "请确认第二终端是照抄上面那行命令新登录的、且还连着；没连上就先登录成功再回来输入 1 重试（第 $_try/3 次）。"
      continue
    fi
    echo "安全网保留：保持第二终端连着，敲 vpsdazi doctor 查看恢复状态；确认新端口能登录后手动取消：systemctl stop ${_EXEC_SSH_TIMER_UNIT}.timer，或等 10 分钟自动恢复。"
    return 0
  fi
  break
  done
  _EXEC_SSH_SECOND_CONN="no"; _EXEC_SSH_TIMER_CANCELLED="no"
  echo "保留安全网：10 分钟后自动恢复。确认能登录后手动取消自动恢复：systemctl stop ${_EXEC_SSH_TIMER_UNIT}.timer（状态可敲 vpsdazi doctor 查看）。"
  return 0
}

# 兼容旧调用：先 arm 再 wait（新代码应分开调用，arm 在修改前）
_exec_ssh_timed_restore() {
  _exec_ssh_snapshot_peers "$(_exec_ssh_ports_known)"
  _EXEC_SAFETY_EXPECT_PORTS="$(_exec_ssh_ports_known)"
  _exec_ssh_safety_net_arm "$1" "$2" "$3" "${4:-}" || return $?
  _exec_ssh_safety_net_wait "$3" "$(_exec_ssh_ports_known)"
}

# 写 sshd drop-in 前预检 Include：主配置没有 Include sshd_config.d
# 时 drop-in 根本不会被读，写了也白写。缺失 blocked 明说给手动补法，
# 不自动改主配置补 Include（主配置归用户/发行版管）。
_exec_sshd_include_ok() {
  local main; main=$(sysroot_path /etc/ssh/sshd_config)
  [ -f "$main" ] || return 1
  grep -qiE '^[[:space:]]*Include[[:space:]]+(/etc/ssh/)?sshd_config\.d/' "$main" 2>/dev/null
}
_exec_sshd_include_blocked() {
  _EXEC_STEP_STATE="blocked"
  _exec_detail "SSH 主配置 /etc/ssh/sshd_config 里没有 Include sshd_config.d，drop-in 不会被 sshd 读取，写了不生效，已停止没有修改。手动补法：在主配置顶部加一行 Include /etc/ssh/sshd_config.d/*.conf，sshd -t 校验后 systemctl reload ssh（socket 模式新连接自动读新配置，不用 reload），再重跑本步；搭子不自动改主配置。"
}

# 遗留安全网：上次改 SSH/UFW 后安全网还在倒计时就重跑，不能叠新改动，
# 否则旧 timer 到点会把新配置也还原。先确认能登录、取消旧网再继续。
_exec_leftover_safety_check() { # module statefile label
  local module="$1" statefile="$2" label="$3" unit deadline now ans
  [ -f "$statefile" ] || return 0
  unit=$(sed -n 's/^unit=//p' "$statefile" | head -n1)
  deadline=$(sed -n 's/^deadline_epoch=//p' "$statefile" | head -n1)
  now=$(date +%s)
  case "$deadline" in ''|*[!0-9]*) deadline=0 ;; esac
  if [ -n "$unit" ] && [ "$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n1)" = "active" ]; then
    echo "提醒：上次的${label}安全网还在倒计时（约 $(( (deadline - now + 59) / 60 )) 分钟后自动还原），现在叠加新改动会被它一起还原。"
    if ! _exec_is_tty; then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "遗留安全网还在倒计时，非交互不叠加新改动；确认能登录后手动取消：systemctl stop ${unit}.timer"
      return 2
    fi
    printf '你已确认现在能正常登录吗？输入 y 取消旧安全网并继续，回车=这步先跳过：'
    IFS= read -r ans || ans=""
    case "$ans" in
      y|Y|yes|YES)
        if systemctl stop "${unit}.timer" >/dev/null 2>&1 && [ "$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n1)" != "active" ]; then
          rm -f "$statefile" "${statefile}.fired" "${statefile}".*.fired 2>/dev/null || true
          _exec_safety_boot_maybe_remove
          echo "旧安全网已取消并验证已停，继续。"
          _exec_hist "$module" "leftover-cancelled" "重跑前取消遗留安全网 $unit"
          return 0
        fi
        _EXEC_STEP_STATE="blocked"
        _exec_detail "旧安全网取消未验证，这步先不改；手动 systemctl stop ${unit}.timer 后重跑"
        return 2 ;;
      *)
        _EXEC_STEP_STATE="skipped"
        _exec_detail "遗留安全网还在倒计时，这步先跳过；确认能登录后取消旧网或等它自动还原再重跑"
        return 2 ;;
    esac
  fi
  # timer 已不在：可能已触发还原或已取消，状态文件是残留，清理并说明
  echo "提醒：发现上次${label}的安全网状态残留（timer 已不在，可能已自动还原），已清理残留状态，请核对当前配置。"
  rm -f "$statefile" "${statefile}.fired" "${statefile}".*.fired 2>/dev/null || true
  _exec_hist "$module" "leftover-stale" "清理残留安全网状态 $statefile"
  return 0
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
  while true; do
    printf '公钥（回车跳过）：'
    IFS= read -r key || return 2
    if [ -z "$key" ]; then
      echo "已跳过添加公钥。"
      return 2
    fi
    if _exec_pubkey_line_valid "$key"; then break; fi
    echo "这行不像合法的 SSH 公钥（应以 ssh-ed25519/ssh-rsa/ecdsa 开头、整行复制），没有写入。重新粘贴，或回车跳过。"
  done
  f=$(_exec_authorized_keys)
  dir=$(dirname "$f")
  mkdir -p "$dir" 2>/dev/null || return 1
  chmod 700 "$dir" 2>/dev/null
  if [ -f "$f" ] && grep -Fxq "$key" "$f"; then
    _EXEC_STEP_STATE="already_ok"
    echo "这把公钥已经在 authorized_keys 里了，不重复添加。"
    return 0
  fi
  _exec_ssh_snapshot_peers "$(_exec_ssh_ports_known)"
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
  _exec_fix_ak_owner
  chmod 700 "$dir" 2>/dev/null
  echo "公钥已添加（格式已校验、文件已写入）。现在验证密钥能登录："
  _exec_ssh_login_guide "$(_exec_ssh_ports_known)" key
  printf '第二终端用密钥登录成功请输入 1（回车=稍后验证，不标已完成验证）：'
  local ans=""
  IFS= read -r ans || ans=""
  if { [ "$ans" = "1" ] || [ "$ans" = "verified" ]; } && [ "$(_exec_ssh_second_conn_evidence "$(_exec_ssh_ports_known)" publickey "$(_exec_target_user)")" = "yes" ]; then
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
  _exec_leftover_safety_check "ssh-password-off" "$(_exec_ssh_state_file ssh-password-off)" "关密码" || return 2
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
  # PermitRootLogin no 且目标是 root：关密码后 root 根本登不进来，
  # 第二连接证据不绑账户也证明不了 root 能登。只拦截说明，不自动改。
  if [ "$(_exec_target_user)" = "root" ] && sshd -T 2>/dev/null | grep -qi '^permitrootlogin no'; then
    _EXEC_STEP_STATE="blocked"
    echo "拒绝执行：sshd 有效配置 PermitRootLogin=no，root 无法 SSH 登录；关掉密码登录后 root 入口不存在。"
    echo "先确认你用哪个普通账户登录并给它加公钥、验证能 sudo，再手动处理 PermitRootLogin（搭子不自动改它）。"
    return 2
  fi
  if [ "$(_d D_SSH_PUBKEY unknown)" != "yes" ]; then
    _EXEC_STEP_STATE="blocked"
    echo "拒绝执行：无法确认 SSH 公钥登录已开启（检测值：$(_exec_zh "$(_d D_SSH_PUBKEY unknown)")）。"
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
    echo "已取消，没有关闭密码登录，也没有做任何修改。"
    return 2
  fi
  if [ "${_EXEC_KEY_PREVERIFIED:-}" = "yes" ]; then
    echo "密钥登录已在本步第二终端验证通过，不重复确认；保持那个终端连着。"
  else
    echo "请确认：你已经另外开一个终端，用密钥成功登录过这台机器（保持那个终端连着）。"
    printf '确认无误请输入 1（其他输入=取消）：'
    IFS= read -r ans || return 2
    if [ "$ans" != "1" ] && [ "$ans" != "verified" ]; then
      echo "没有确认，已取消，没有做任何修改。先验证密钥登录再来。"
      return 2
    fi
  fi
  # 全部管理账户公钥核查：任一 sudo 账户无公钥则禁止全局关密码
  local _adm _adm_home _adm_missing=""
  local _permit_root
  _permit_root=$(sshd -T 2>/dev/null | sed -n 's/^permitrootlogin //p' | head -n1)
  for _adm in "$(_exec_target_user)" root; do
    [ -n "$_adm" ] || continue
    # 本来就不能密码登录的账户不拦：root 被 PermitRootLogin 禁止/只许密钥，
    # 或账户密码已锁定——关密码不会把他们锁在外面（实机误拦证实）。
    if [ "$_adm" = "root" ]; then
      case "$_permit_root" in no|prohibit-password|without-password|forced-commands-only) continue ;; esac
    fi
    if [ "$(passwd -S "$_adm" 2>/dev/null | awk '{print $2}')" = "L" ]; then
      continue
    fi
    _adm_home=$(getent passwd "$_adm" 2>/dev/null | cut -d: -f6)
    if [ -z "$_adm_home" ] || ! _exec_ak_file_has_key "$(sysroot_path "$_adm_home/.ssh/authorized_keys")"; then
      _adm_missing="$_adm_missing $_adm"
    fi
  done
  if [ -n "$_adm_missing" ] && [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "当前/目标管理账户$_adm_missing 无有效公钥，禁止全局关闭密码登录（防锁死）；先给它加公钥并验证"
    return 2
  fi
  if ! _exec_sshd_include_ok; then _exec_sshd_include_blocked; return 2; fi
  echo "目标用户：$(_exec_target_user)（公钥文件 $(_exec_authorized_keys)）"
  conf=$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi.conf)
  _exec_ssh_snapshot_peers "$(_exec_ssh_ports_known)"
  # 安全网先行：修改前注册并验证；无可信恢复直接禁止（只读建议）
  local pre_backup="none"
  if ! _exec_backup_or_stop "$conf" "ssh-password-off"; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "旧 SSH 配置备份失败，已停止：没有修改配置，也没有注册恢复任务"
    return 2
  fi
  pre_backup="$_EXEC_BACKUP_RESULT"
  _EXEC_SAFETY_EXPECT_PORTS="$(_exec_ssh_ports_known)"
  if ! _exec_ssh_safety_net_arm "$conf" "$pre_backup" "ssh-password-off"; then
    _EXEC_STEP_STATE="blocked"
    return 2
  fi
  content="# vpsdazi：关闭 SSH 密码登录，只允许密钥
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
"
  if ! _exec_write_file "$conf" "ssh-password-off" 644 "$content"; then
    echo "写入 SSH 配置失败，没有生效。"
    _EXEC_RESTORE_VERIFIED="yes"; _EXEC_ROLLBACK_VERIFIED="yes"; _exec_cancel_safety_after_restore "ssh-password-off"
    _EXEC_STEP_FAIL_CLASS="restored"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! sshd -t 2>/dev/null; then
    echo "sshd 配置校验（语法 sshd -t）失败，正在还原配置，没有生效。"
    _exec_ssh_restore_verify "$conf" "$backup" "ssh-password-off" "$(_exec_ssh_ports_known)" reload
    if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ]; then _EXEC_STEP_FAIL_CLASS="restored"; else _EXEC_STEP_FAIL_CLASS="unconfirmed"; fi
    _exec_cancel_safety_after_restore "ssh-password-off"
    return 1
  fi
  _EXEC_SSH_SYNTAX_OK="yes"
  if ! _exec_ssh_reload; then
    echo "SSH 服务 reload 失败，正在还原配置并再次 reload。"
    _exec_ssh_restore_verify "$conf" "$backup" "ssh-password-off" "$(_exec_ssh_ports_known)" reload
    if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ]; then
      _EXEC_STEP_FAIL_CLASS="restored"
      echo "配置已还原并验证、SSH 已 reload 成功。"
    else
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
      echo "恢复结果未确认：请不要关这个窗口，先确认 SSH 还能登录，必要时用云控制台救援。"
    fi
    _exec_cancel_safety_after_restore "ssh-password-off"
    return 1
  fi
  if ! sshd -T 2>/dev/null | grep -qi '^passwordauthentication no' || ! _exec_kbd_disabled; then
    echo "验证失败：有效配置（sshd -T）里密码登录仍未关闭（可能被主配置覆盖），正在还原配置。"
    _exec_ssh_restore_verify "$conf" "$backup" "ssh-password-off" "$(_exec_ssh_ports_known)" reload
    if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ] && \
       ! sshd -T 2>/dev/null | grep -qi '^passwordauthentication no'; then
      _EXEC_ROLLBACK_VERIFIED="yes"
      _EXEC_STEP_FAIL_CLASS="restored"
      echo "配置已还原并验证：密码登录状态回到改之前。"
    else
      _EXEC_ROLLBACK_VERIFIED="no"
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
      echo "恢复结果未确认：请不要关这个窗口，先确认 SSH 还能登录。"
    fi
    _exec_hist "ssh-password-off" "rollback" "sshd -T 验证未通过，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    _exec_cancel_safety_after_restore "ssh-password-off"
    return 1
  fi
  _EXEC_SSH_EFFECTIVE_OK="yes"
  # 实际监听：预期 SSH 端口必须还在听；确证没在听就回滚，读不到标不明
  _exec_ssh_listen_check "$(_d D_SSH_PORTS unknown)"; listen_rc=$?
  if [ "$listen_rc" -eq 0 ]; then
    _EXEC_SSH_LISTEN_OK="yes"
    echo "实际监听已验证：SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)") 正在监听。"
  elif [ "$listen_rc" -eq 2 ]; then
    echo "验证失败：实际监听里没有 SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")，正在还原配置。"
    _exec_ssh_restore_verify "$conf" "$backup" "ssh-password-off" "$(_exec_ssh_ports_known)" reload
    if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ]; then
      _EXEC_STEP_FAIL_CLASS="restored"
      echo "配置已还原并验证、SSH 已 reload 成功。"
    else
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
      echo "恢复结果未确认：请不要关这个窗口，先确认 SSH 还能登录。"
    fi
    _exec_hist "ssh-password-off" "rollback" "实际监听缺失，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    _exec_cancel_safety_after_restore "ssh-password-off"
    return 1
  else
    _EXEC_SSH_LISTEN_OK="unknown"
    echo "无法确认实际监听（ss 读不到），这一项验证缺失，不冒充已验证。"
  fi
  echo "密码登录已关闭，现在只能用密钥登录。"
  _exec_ssh_safety_net_wait "ssh-password-off" "$(_exec_ssh_ports_known)"
  _exec_ssh_chain_finish
  echo "想恢复密码登录：删掉 /etc/ssh/sshd_config.d/00-vpsdazi.conf，再 systemctl reload ssh（socket 模式新连接自动读新配置，不用 reload）。"
  return 0
}


# 改端口失败回滚：还原配置+reload；此前 ufw allow 过新端口的，同步
# ufw delete allow 撤销，删不掉标 partial（不标 restored）。
# $1=conf $2=backup $3=new_port $4=ufw_added(yes/no)；设 _EXEC_STEP_FAIL_CLASS
_EXEC_SSH_SOCKET_UNIT=""
# 回滚真验证：文件恢复 + sshd -t + service/socket 生效 + 原端口
# 真监听，全过才 _EXEC_ROLLBACK_VERIFIED=yes（之后才可取消安全网）。
# _exec_ssh_restore_verify <conf> <backup> <module> <expect_ports> <reload|restart>
_exec_ssh_restore_verify() {
  local conf="$1" backup="$2" module="$3" expect="$4" mode="${5:-reload}" listen_rc
  _EXEC_ROLLBACK_VERIFIED="no"
  _exec_restore_file "$conf" "$backup" "$module"
  [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ] || return 1
  sshd -t 2>/dev/null || return 1
  if [ "$mode" = "restart" ]; then
    _exec_ssh_restart_apply || return 1
  else
    _exec_ssh_reload || return 1
  fi
  _exec_ssh_listen_check "$expect"; listen_rc=$?
  [ "$listen_rc" -eq 0 ] || return 1
  _EXEC_ROLLBACK_VERIFIED="yes"
  return 0
}
# iptables/nft 运行时放行持久化判定：有持久化管理器且落盘文件含
# 该端口放行才 confirmed，否则 unconfirmed（重启可能失效）。
_exec_fw_persistence_check() { # type port -> confirmed|unconfirmed
  local type="$1" port="$2" f
  case "$type" in
    iptables)
      for f in /etc/iptables/rules.v4 /etc/iptables/rules.v6; do
        if [ -f "$(sysroot_path "$f")" ] && grep -Eq -- "--dport[ =]${port}([[:space:]]|$).*-j ACCEPT" "$(sysroot_path "$f")" 2>/dev/null; then
          if systemctl is-enabled netfilter-persistent >/dev/null 2>&1 \
             || [ -e "$(sysroot_path /etc/iptables/rules.v4)" ]; then
            echo confirmed; return 0
          fi
        fi
      done
      echo unconfirmed ;;
    nft)
      f=$(sysroot_path /etc/nftables.conf)
      if [ -f "$f" ] && grep -Eq "dport[[:space:]]+${port}([[:space:]]|$)|vpsdazi-ssh-${port}" "$f" 2>/dev/null \
         && systemctl is-enabled nftables >/dev/null 2>&1; then
        echo confirmed
      else
        echo unconfirmed
      fi ;;
    *) echo confirmed ;;
  esac
}
_EXEC_SSH_FW_PERSIST=""
_exec_ssh_port_rollback() { # conf backup new_port ufw_added old_ports
  local conf="$1" backup="$2" new_port="$3" ufw_added="$4" old_ports="${5:-}"
  local fw_ok=yes
  _EXEC_ROLLBACK_VERIFIED="no"
  if [ "$ufw_added" = "yes" ]; then
    if [ "${_EXEC_SSH_FW_TYPE:-ufw}" = "iptables" ]; then
      iptables -D INPUT -p tcp --dport "$new_port" -j ACCEPT >/dev/null 2>&1 || true
      if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -D INPUT -p tcp --dport "$new_port" -j ACCEPT >/dev/null 2>&1 || true
      fi
      if iptables -C INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null \
         || { command -v ip6tables >/dev/null 2>&1 && ip6tables -C INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null; }; then
        fw_ok=no
        echo "回滚未完全：iptables 新端口 $new_port 放行删不掉，请手动 iptables -D INPUT -p tcp --dport $new_port -j ACCEPT（IPv6 同理 ip6tables）。"
        _exec_hist "ssh-port" "rollback-partial" "iptables delete $new_port 失败"
      else
        _exec_hist "ssh-port" "iptables-delete" "$new_port/tcp 回滚已撤销并验证"
      fi
    elif [ "${_EXEC_SSH_FW_TYPE:-ufw}" = "nft" ]; then
      # shellcheck disable=SC2086 # 链清单是空格分隔三元组
      if _exec_nft_delete_ssh_rules "$new_port" ${_EXEC_SSH_NFT_CHAINS:-}; then
        _exec_hist "ssh-port" "nft-delete" "$new_port/tcp 回滚已撤销并验证"
      else
        fw_ok=no
        echo "回滚未完全：nft 新端口 $new_port 放行规则删不掉，请手动 nft list ruleset 找到 comment vpsdazi-ssh-$new_port 删除。"
        _exec_hist "ssh-port" "rollback-partial" "nft 放行规则删除失败"
      fi
    else
      local _del_try=0
      while { _exec_ufw_allow_in_anywhere "$new_port" || _exec_ufw_allow_in_anywhere "$new_port" tcp v6only; } && [ "$_del_try" -lt 4 ]; do
        _del_try=$((_del_try + 1))
        ufw delete allow "$new_port/tcp" >/dev/null 2>&1 || break
      done
      if _exec_ufw_allow_in_anywhere "$new_port" || _exec_ufw_allow_in_anywhere "$new_port" tcp v6only; then
        fw_ok=no
        echo "回滚未完全：UFW 新端口 $new_port 放行规则删不掉（双栈复查仍在），请手动执行 ufw delete allow $new_port/tcp 并核对 ufw status。"
        _exec_hist "ssh-port" "rollback-partial" "ufw delete allow $new_port 失败"
      else
        _exec_hist "ssh-port" "ufw-delete" "$new_port/tcp 回滚已撤销放行并双栈验证"
      fi
    fi
  fi
  _exec_ssh_restore_verify "$conf" "$backup" "ssh-port" "$old_ports" restart
  if [ "$fw_ok" != "yes" ]; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _EXEC_ROLLBACK_VERIFIED="no"
  elif [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ]; then
    _EXEC_STEP_FAIL_CLASS="restored"
  else
    _EXEC_STEP_FAIL_CLASS="unconfirmed"
  fi
  # 全过才取消安全网；partial/unconfirmed 保留 timer 兜底再还原一次
  if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ]; then
    _exec_ssh_safety_net_cancel "ssh-port" || true
  else
    echo "恢复未完全验证，安全网保留：10 分钟后会自动再还原一次，不要关这个窗口。"
  fi
}

# ---------- 模块 6：SSH 端口（y=随机高位，可自选，双监听） ----------
# 询问是否改：默认不改（回车不改），y=随机高位端口（避占用/常用，先显示再确认），
# 输数字自选（如 2718）。随机避免所有人共用同一默认端口被批量扫描。
# 全链路：生成避占用→显示记录→云提示→防火墙先放行→双监听→验证→切换→结果单/Fail2ban 同步。
_exec_pick_ssh_port() {
  local cand tries=0 raw
  while [ "$tries" -lt 100 ]; do
    tries=$((tries+1))
    raw=$(od -An -tu2 -N2 /dev/urandom 2>/dev/null | tr -d ' ')
    case "$raw" in ''|*[!0-9]*) continue ;; esac
    cand=$((20000 + raw % 40000))
    case ",$(_d D_LISTENERS_TCP unknown),$(_d D_SSH_PORTS unknown)," in *",$cand,"*) continue ;; esac
    case "$cand" in 2096|2222|3000|3306|3389|5432|5900|6379|8000|8080|8443|8888|9000|9090|10000|27017) continue ;; esac
    printf '%s' "$cand"; return 0
  done
  return 1
}

# 改端口收尾指引：双监听验证后关旧端口的完整手动步骤（不自动关时给全，
# 不只说一句「手动关旧」让人自己猜改哪个文件、删哪条规则）。
_exec_ssh_old_port_guidance() { # conf socket_mode old_ports new_port
  local conf="$1" socket_mode="$2" old_ports="$3" new_port="$4" p
  echo ""
  _exec_print_subhead "关旧端口收尾指引" 2
  echo ""
  _exec_print_danger "不要关当前窗口。新端口 $new_port 已验证能登录后再做下面几步。" 2
  echo ""
  if [ "$socket_mode" = "yes" ]; then
    _exec_print_dim "1) 编辑 $conf：删掉旧端口的 ListenStream=$old_ports 行，保留空的 ListenStream= 和 ListenStream=$new_port。" 2
    echo ""
    _exec_print_dim "2) 依次执行下面命令（停 service 不断当前会话；service 还活着时 restart socket 会被拒），再确认只有 $new_port 在听、旧端口 $old_ports 已不在。" 2
    _exec_command_box "systemctl daemon-reload && systemctl stop ssh.service && systemctl restart ${_EXEC_SSH_SOCKET_UNIT:-ssh.socket}" 2
    _exec_command_box "ss -tln" 2
  else
    _exec_print_dim "1) 编辑 $conf：删掉旧端口的 Port $old_ports 行，只保留 Port $new_port；若主配置 /etc/ssh/sshd_config 或其他 drop-in 里也有 Port $old_ports，一并删掉，否则旧端口还会听。" 2
    echo ""
    _exec_print_dim "2) 校验通过后重载，再确认只有 $new_port 在听、旧端口 $old_ports 已不在。" 2
    _exec_command_box "sshd -t && systemctl reload ssh" 2
    _exec_command_box "ss -tln" 2
  fi
  echo ""
  _exec_print_dim "3) 另开终端用新端口登录确认（已填真实地址/用户名/端口）。首次问 Are you sure 输入 yes；私钥不在默认位置加 -i 私钥路径；需要管理员执行 sudo -i。连不上先用旧端口进，或云控制台救援/VNC 登录改回。" 2
  _exec_command_box "$(_exec_ssh_login_example "$new_port")" 2
  echo ""
  _exec_print_dim "4) 本机防火墙删旧放行（删后 ufw status 核对 IPv4+IPv6 两行都已删除；iptables/nft 同理删旧端口放行，且先确认新端口放行已持久化再删旧）；云服务器再去云控制台安全组删掉旧端口 $old_ports 的放行。" 2
  _exec_command_box "ufw delete allow $old_ports/tcp" 2
  echo ""
  _exec_print_dim "5) Fail2ban jail 的 port 改成只剩 $new_port 后重启。" 2
  _exec_command_box "systemctl restart fail2ban" 2
}

# 安全收尾：双监听第二连接已验证后关旧端口。旧端口含 22 时
# 回车默认现在关，非 22 默认保留；关闭走独立事务：备份双监听配置 ->
# 10 分钟安全网（超时自动恢复双监听）-> 只留新端口 -> 语法/有效配置/
# 实际监听（新在听、旧不在）核对 -> 第二终端再验证 -> 取消安全网 ->
# 删 UFW 旧放行、同步 Fail2ban。任一步失败还原双监听，不硬关。
_exec_ssh_close_old_offer() { # conf socket_mode old_ports new_port
  local conf="$1" socket_mode="$2" old_ports="$3" new_port="$4"
  local ans="" backup="" content="" extra="" p rc_new rc_old apply_ok eff_ok
  local old_ifs="${IFS-$' \t\n'}"
  IFS=','
  # shellcheck disable=SC2206
  local -a olds=($old_ports)
  IFS="$old_ifs"
  # 双门：第二连接成功且安全网 timer 已确认取消，缺一安全阻断保留双监听
  if [ "$_EXEC_SSH_SECOND_CONN" != "yes" ] || [ "${_EXEC_SSH_TIMER_CANCELLED:-}" != "yes" ]; then
    echo "安全阻断：旧端口 $old_ports 先保留双监听——关旧前必须第二终端验证通过、且安全网 timer 已确认取消（现在第二连接：$(_exec_zh "${_EXEC_SSH_SECOND_CONN:-unknown}")，安全网取消：$(_exec_zh "${_EXEC_SSH_TIMER_CANCELLED:-unknown}")）。两项齐了再关旧端口。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  if ! _exec_is_tty; then
    echo "旧端口 $old_ports 先保留双监听：非交互不关旧端口。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  # iptables/nft 运行时放行持久化未确认：重启后新端口放行可能失效，
  # 禁关旧端口，保持双监听并给手动持久化指引
  case "${_EXEC_SSH_FW_TYPE:-ufw}" in
    iptables|nft)
      if [ "${_EXEC_SSH_FW_PERSIST:-}" != "confirmed" ]; then
        _EXEC_SSH_FW_PERSIST=$(_exec_fw_persistence_check "$_EXEC_SSH_FW_TYPE" "$new_port")
      fi
      if [ "$_EXEC_SSH_FW_PERSIST" != "confirmed" ]; then
        echo "安全阻断：新端口 $new_port 的 ${_EXEC_SSH_FW_TYPE} 放行是运行时规则，持久化未确认，重启后可能失效；现在关旧端口有失联风险，先保留双监听。"
        if [ "$_EXEC_SSH_FW_TYPE" = "iptables" ]; then
          echo "手动持久化：装 iptables-persistent 后执行 netfilter-persistent save，并核对 /etc/iptables/rules.v4 里有 $new_port 的 ACCEPT；确认后重跑再关旧。"
        else
          echo "手动持久化：把含 $new_port 放行的规则写进 /etc/nftables.conf 并 systemctl enable nftables，核对重启后仍生效；确认后重跑再关旧。"
        fi
        _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
        return 0
      fi
      ;;
  esac
  # 默认关旧 22：22 是扫描重灾区，新端口已验证、第二终端还连着，
  # 回车就安全关闭收尾（带安全网、只验一次）；旧端口不是 22 时
  # 默认保留双监听，由用户明确选 y 才关。不要关当前窗口。
  local _close_default=no
  case ",$old_ports," in *,22,*) _close_default=yes ;; esac
  echo ""
  _exec_print_success "新端口 $new_port 已验证能登录。" 2
  echo ""
  _exec_print_dim "关掉旧端口 $old_ports 后只剩新端口，扫描骚扰少很多。关闭过程带 10 分钟安全网，第二终端不用再登录验证。" 2
  echo ""
  _exec_print_danger "不要关当前窗口。万一异常，安全网自动恢复双监听，也可用云控制台救援/VNC 登录改回。" 2
  echo ""
  if [ "$_close_default" = "yes" ]; then
    _exec_print_option 1 "现在关掉旧端口 $old_ports（推荐，回车选它）" recommended
    _exec_print_option 2 "先保留双监听"
  else
    _exec_print_option 1 "先保留双监听（推荐，回车选它）" recommended
    _exec_print_option 2 "现在关掉旧端口 $old_ports"
  fi
  printf '  请选择 [1-2]：'
  IFS= read -r ans || ans=""
  local _do_close=no
  if [ "$_close_default" = "yes" ]; then
    case "$ans" in ''|1|y|Y|yes|YES) _do_close=yes ;; esac
  else
    case "$ans" in 2|y|Y|yes|YES) _do_close=yes ;; esac
  fi
  if [ "$_do_close" != "yes" ]; then
    echo "保留双监听：旧端口 $old_ports 还能登录，确认新端口用顺手后再关。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  _exec_ssh_snapshot_peers "$new_port"
  if ! _exec_backup_or_stop "$conf" "ssh-port-close"; then
    echo "双监听配置备份失败，已停止关旧端口：双监听保持不变。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  backup="$_EXEC_BACKUP_RESULT"
  _EXEC_SAFETY_EXPECT_PORTS="${old_ports},${new_port}"
  if ! _exec_ssh_safety_net_arm "$conf" "$backup" "ssh-port-close" "$extra"; then
    echo "安全网没建立，已停止关旧端口：双监听保持不变。"
    return 0
  fi
  if [ "$socket_mode" = "yes" ]; then
    content="# vpsdazi：ssh.socket 只监听新端口（旧端口已关闭收尾）
[Socket]
ListenStream=
ListenStream=$new_port
"
  else
    content="# vpsdazi：SSH 只监听新端口（旧端口已关闭收尾）
Port $new_port
"
  fi
  apply_ok=yes; eff_ok=yes
  _exec_write_file "$conf" "ssh-port-close" 644 "$content" || apply_ok=no
  if [ "$apply_ok" = "yes" ] && ! sshd -t 2>/dev/null; then apply_ok=no; fi
  if [ "$apply_ok" = "yes" ]; then
    _EXEC_SSH_SYNTAX_OK="yes"
    _exec_ssh_restart_apply || apply_ok=no
  fi
  if [ "$apply_ok" = "yes" ]; then
    if [ "$socket_mode" = "yes" ]; then
      grep -qx "ListenStream=$new_port" "$conf" 2>/dev/null || eff_ok=no
      for p in "${olds[@]}"; do
        p=$(printf '%s' "$p" | tr -d ' ')
        _exec_is_number "$p" && grep -qx "ListenStream=$p" "$conf" 2>/dev/null && eff_ok=no
      done
      local _lo; _lo=$(systemctl show -p Listen --value "${_EXEC_SSH_SOCKET_UNIT:-ssh.socket}" 2>/dev/null)
      if [ -n "$_lo" ]; then
        printf '%s\n' "$_lo" | grep -Eq "[: ]$new_port([[:space:]]|$)" || eff_ok=no
        for p in "${olds[@]}"; do
          p=$(printf '%s' "$p" | tr -d ' ')
          _exec_is_number "$p" && printf '%s\n' "$_lo" | grep -Eq "[: ]$p([[:space:]]|$)" && eff_ok=no
        done
      fi
    else
      local _t; _t=$(sshd -T 2>/dev/null)
      printf '%s\n' "$_t" | grep -q "^port $new_port\$" || eff_ok=no
      for p in "${olds[@]}"; do
        p=$(printf '%s' "$p" | tr -d ' ')
        _exec_is_number "$p" && printf '%s\n' "$_t" | grep -q "^port $p\$" && eff_ok=no
      done
      if [ "$eff_ok" != "yes" ] && [ "$(_d D_SSH_MATCH unknown)" != "no" ]; then
        echo "提示：SSH 配置有 Match 块或证据不完整，sshd -T 不作关旧端口的唯一依据，只靠 ss 实际监听核对新旧端口。"
        eff_ok="match-unverifiable"
      fi
    fi
  fi
  _exec_ssh_listen_check "$new_port"; rc_new=$?
  _exec_ssh_listen_check "$old_ports"; rc_old=$?
  if [ "$apply_ok" != "yes" ] || [ "$eff_ok" = "no" ] || [ "$rc_new" -eq 2 ] || [ "$rc_old" -eq 0 ]; then
    echo "关旧端口验证没过（新端口监听/旧端口关闭没核对齐），正在还原双监听，旧端口 $old_ports 恢复可用。"
    if [ "$eff_ok" = "no" ] && [ "$socket_mode" != "yes" ]; then
      echo "常见原因：主配置或其他 drop-in 里还写着 Port $old_ports，只改搭子片段关不掉。"
    fi
    _exec_ssh_restore_verify "$conf" "$backup" "ssh-port-close" "${old_ports},${new_port}" restart
    if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ]; then
      _exec_ssh_safety_net_cancel "ssh-port-close" || true
      _EXEC_SSH_SECOND_CONN="yes"
      _EXEC_SSH_LISTEN_OK="yes"
      echo "双监听已还原并真验证（文件、语法、生效、新旧端口都真在听），旧端口 $old_ports 与新端口 $new_port 都保留。"
    else
      _EXEC_SSH_SECOND_CONN="unknown"; _EXEC_SSH_TIMER_CANCELLED="no"
      echo "双监听还原未完全确认，安全网保留：10 分钟后自动再还原一次，不要关这个窗口。"
    fi
    _exec_hist "ssh-port-close" "rollback" "关旧端口 $old_ports 验证没过，还原双监听"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  if [ "$eff_ok" = "match-unverifiable" ]; then _EXEC_SSH_EFFECTIVE_OK="unknown"; else _EXEC_SSH_EFFECTIVE_OK="yes"; fi
  if [ "$rc_new" -eq 0 ] && [ "$rc_old" -eq 2 ]; then
    _EXEC_SSH_LISTEN_OK="yes"
    echo "实际监听已验证：新端口 $new_port 在听，旧端口 $old_ports 已关闭。"
  else
    _EXEC_SSH_LISTEN_OK="unknown"
    echo "无法完全确认实际监听（ss 读不到），这一项标未确认，不冒充已验证。"
  fi
  _exec_ssh_safety_net_wait "ssh-port-close" "$new_port"
  if [ "$_EXEC_SSH_SECOND_CONN" != "yes" ] || [ "${_EXEC_SSH_TIMER_CANCELLED:-}" != "yes" ]; then
    echo "安全阻断：关旧后的第二连接/取消安全网还没双齐（第二连接：$(_exec_zh "${_EXEC_SSH_SECOND_CONN:-unknown}")，安全网取消：$(_exec_zh "${_EXEC_SSH_TIMER_CANCELLED:-unknown}")），不删旧放行，安全网保留。确认新端口能登录并取消安全网后，再删旧放行。"
    return 0
  fi
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_SSH_PORTS="$new_port"
  # 删 UFW 旧放行（验证通过后才删，安全网恢复双监听时旧入口不被防火墙挡）
  if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then
    for p in "${olds[@]}"; do
      p=$(printf '%s' "$p" | tr -d ' ')
      _exec_is_number "$p" || continue
      local _del_try=0
      while { _exec_ufw_allow_in_anywhere "$p" || _exec_ufw_allow_in_anywhere "$p" tcp v6only; } && [ "$_del_try" -lt 4 ]; do
        _del_try=$((_del_try + 1))
        ufw delete allow "$p/tcp" >/dev/null 2>&1 || break
      done
      if _exec_ufw_allow_in_anywhere "$p" || _exec_ufw_allow_in_anywhere "$p" tcp v6only; then
        echo "提醒：UFW 旧端口 $p 放行没删干净（双栈复查仍在），请手动 ufw delete allow $p/tcp 并核对 ufw status 的 IPv4+IPv6 两行。"
        _exec_hist "ssh-port-close" "warn" "ufw delete allow $p 未删干净"
      elif [ "$_del_try" -gt 0 ]; then
        echo "UFW 旧端口 $p 放行已删除并双栈验证（IPv4+IPv6 都已删除）。"
        _exec_hist "ssh-port-close" "ufw-delete" "$p/tcp 旧放行已删"
      fi
    done
  fi
  local jail; jail=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  if [ -f "$jail" ]; then
    local jail_content; jail_content=$(sed "s/^port = .*/port = $new_port/" "$jail")
    if _exec_write_file "$jail" "ssh-port-close" 644 "$jail_content"; then
      if systemctl restart fail2ban >/dev/null 2>&1; then
        echo "Fail2ban jail 端口已同步为只剩 $new_port 并重启生效。"
      else
        echo "Fail2ban jail 端口已更新为 $new_port，但重启未确认，请手动 systemctl restart fail2ban。"
      fi
    fi
  fi
  echo "旧端口 $old_ports 已关闭收尾完成。云服务器别忘了去云控制台安全组删掉旧端口 $old_ports 的放行（机器内删不了那一层）。"
  _exec_hist "ssh-port-close" "done" "旧端口 $old_ports 已关，只留 $new_port"
  return 0
}

# 新旧双监听绝不关旧端口；
# ssh.socket 激活时写 socket override 的 ListenStream 双监听；NAT 在场提示别改；
# UFW 已启用时同步 ufw allow 新端口；10 分钟安全网先行，防失联。
_EXEC_SSH_NEW_PORT=""
_EXEC_PERF_CHOICE=""
# step_ssh_port 早期失败清理：尝试删本次新增规则→复查→删不掉标
# partial 明说端口；cancel 失败保留状态不强删。
_exec_ssh_port_early_cleanup() { # new_port kind ufw_preexisting
  local new_port="$1" kind="$2" pre="${3:-no}" still=no
  case "$kind" in
    ufw)
      if [ "$pre" != "yes" ]; then
        local _ct=0
        while { _exec_ufw_allow_in_anywhere "$new_port" || _exec_ufw_allow_in_anywhere "$new_port" tcp v6only; } && [ "$_ct" -lt 4 ]; do
          _ct=$((_ct + 1))
          ufw delete allow "$new_port/tcp" >/dev/null 2>&1 || break
        done
        if _exec_ufw_allow_in_anywhere "$new_port" || _exec_ufw_allow_in_anywhere "$new_port" tcp v6only; then still=yes; fi
      fi ;;
    iptables)
      iptables -D INPUT -p tcp --dport "$new_port" -j ACCEPT >/dev/null 2>&1 || true
      iptables -C INPUT -p tcp --dport "$new_port" -j ACCEPT >/dev/null 2>&1 && still=yes ;;
    nft)
      # shellcheck disable=SC2086
      _exec_nft_delete_ssh_rules "$new_port" ${_EXEC_SSH_NFT_CHAINS:-} || still=yes
      nft list ruleset 2>/dev/null | grep -Fq "\"vpsdazi-ssh-$new_port\"" && still=yes ;;
  esac
  if [ "$still" = "yes" ]; then
    _EXEC_STEP_FAIL_CLASS="partial"
    echo "本次为端口 $new_port 新增的 $kind 放行规则没删掉（复查仍在），已标 partial；SSH 配置未改，请手动删除该规则。" >&2
  else
    _EXEC_STEP_FAIL_CLASS="restored"
    echo "已清理本次为端口 $new_port 新增的放行规则并复查不存在。"
  fi
  if [ "$still" = "yes" ]; then
    echo "清理未完成，安全网保留兜底，状态文件不删；敲 vpsdazi doctor 查看。" >&2
  elif ! _exec_ssh_safety_net_cancel "ssh-port"; then
    echo "安全网取消未验证，状态文件保留（不强删），10 分钟后自动恢复或敲 vpsdazi doctor 查看。" >&2
  fi
}
step_ssh_port() {
  local old_ports new_port conf content backup p listen_rc ufw_added=no fw_active=no socket_mode=no
  new_port="${1:-${_EXEC_SSH_NEW_PORT:-}}"
  _EXEC_SSH_SOCKET_UNIT=""; _EXEC_SSH_FW_TYPE=ufw; _EXEC_SSH_NFT_CHAINS=""; _EXEC_SSH_FW_PERSIST=""
  _exec_ssh_chain_reset
  _exec_leftover_safety_check "ssh-port" "$(_exec_ssh_state_file ssh-port)" "改端口" || return 2
  old_ports=$(_d D_SSH_PORTS unknown)
  if [ "$old_ports" = "unknown" ] || [ -z "$old_ports" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "无法确认 SSH 当前监听端口，不知道旧入口就不改，跳过防失联"
    return 2
  fi
  if [ "$(_exec_ssh_socket_mode)" = "yes" ]; then
    socket_mode=yes
    _EXEC_SSH_SOCKET_UNIT=$(_exec_ssh_socket_unit_known) || _EXEC_SSH_SOCKET_UNIT="ssh.socket"
  fi
  if [ -z "$new_port" ]; then
    if ! _exec_is_tty; then
      _exec_detail "改 SSH 端口需要交互终端，跳过"
      return 2
    fi
    local pick_port; pick_port=$(_exec_pick_ssh_port) || pick_port=""
    while true; do
      echo "  当前 SSH 端口 $old_ports，怎么改？"
      echo "  [1] 不改，保持 $old_ports（推荐，回车选它）"
      [ -n "$pick_port" ] && echo "  [2] 随机高位端口 $pick_port（结果单和 Fail2ban 会同步）"
      echo "  [3] 自选端口（下一步输入端口号，如 2718）"
      printf '  请选择 [1-3]：'
      IFS= read -r new_port || return 2
      case "$new_port" in
        ''|1|n|N|no|NO) new_port="n"; break ;;
        2|y|Y|yes|YES)
          if [ -n "$pick_port" ]; then new_port="$pick_port"; echo "已选随机新端口：$new_port"; break;
          else echo "随机端口生成失败，选 [3] 自选，或回车不改。"; continue; fi ;;
        3)
          printf '  输入自选端口号（1024-65535，改回标准端口输 22）：'
          IFS= read -r new_port || return 2
          [ -n "$new_port" ] || { new_port="n"; break; } ;;
      esac
      if ! _exec_ssh_new_port_valid "$new_port"; then
        echo "「$new_port」不是合法端口：要 1024-65535 的数字（改回标准端口可输 22）。重新输入，或回车不改。"
        continue
      fi
      case ",$old_ports," in
        *",$new_port,"*) echo "$new_port 就是当前端口，不用改。换一个，或回车不改。"; continue ;;
      esac
      case ",$(_d D_LISTENERS_TCP unknown)," in
        *",$new_port,"*) echo "端口 $new_port 已被其他程序占用。换一个，或回车不改。"; continue ;;
      esac
      break
    done
    # 本步交互已明确选择（y/端口号）即完成确认，不再二次 confirm_danger
    # 陷阱：新手输过 y 再回车会误取消。只问一次。
    [ "$new_port" != "n" ] && _EXEC_STEP_CONFIRMED="yes"
  fi
  case "$new_port" in
    n|N|no|NO)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "SSH 端口不改，保持 $old_ports（跳过不算未验收）"
      return 2
      ;;
  esac
  if [ "$(_d D_NAT_STATE unknown)" = "present" ]; then
    # NAT/云厂商映射下改端口要同步改映射；双监听保旧端口不锁死，
    # 用户确认映射层已放行新端口才继续（Lightsail 等云防火墙同理）。
    echo "检测到 NAT/云厂商地址映射：新端口 $new_port 还要在映射/云防火墙层放行，旧端口 $old_ports 会保留双监听不会锁死。"
    printf '映射层已放行 %s 吗？输入 y 继续，回车取消不改：' "$new_port"
    local _nat_ans; IFS= read -r _nat_ans || _nat_ans=""
    case "$_nat_ans" in
      y|Y) ;;
      *) _EXEC_STEP_STATE="skipped"; _exec_detail "NAT 映射未确认放行 $new_port，未切换，SSH 保持 $old_ports"; return 2 ;;
    esac
  fi
  if ! _exec_ssh_new_port_valid "$new_port"; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "端口不合法：$new_port（要 1024-65535，或 22），没有做任何修改"
    return 2
  fi
  case ",$old_ports," in
    *",$new_port,"*)
      _EXEC_STEP_STATE="already_ok"
      _exec_detail "SSH 已在监听 $new_port，不需要改"
      return 0
      ;;
  esac
  case ",$(_d D_LISTENERS_TCP unknown)," in
    *",$new_port,"*)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "端口 $new_port 已被其他程序 TCP 监听，没有做任何修改，换一个再试"
      return 2
      ;;
  esac
  if [ "$_EXEC_STEP_CONFIRMED" != "yes" ] && ! confirm_danger "将让 SSH 同时监听旧端口 $old_ports 和新端口 $new_port，确定吗？"; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "SSH 端口不改，保持 $old_ports（跳过不算未验收）"
    return 2
  fi
  # 云安全组在机器外，代码改不了：改前明确确认，未确认不切换。
  # 本机防火墙放行在下面自动做并验证；云层没放行时新端口外面连不上。
  if _exec_is_tty; then
    echo "先放行，再切换：本机防火墙（UFW/iptables/nft）会自动放行 $new_port 并验证。"
    echo "云服务器（阿里云/腾讯云/AWS/甲骨文等）还要先去云控制台安全组放行 $new_port，机器内改不了那一层；不是云服务器可直接确认。"
    printf '云安全组已放行 %s 吗？输入 y 继续，回车取消不改：' "$new_port"
    local cloud_ok=""; IFS= read -r cloud_ok || cloud_ok=""
    case "$cloud_ok" in
      y|Y|yes|YES) ;;
      *) _EXEC_STEP_STATE="skipped"; _exec_detail "云安全组未确认放行 $new_port，未切换，SSH 保持 $old_ports"; return 2 ;;
    esac
  fi
  echo "防失联注释：旧端口 $old_ports 保留双监听，不要关当前窗口；新终端验证 $new_port 能登录后，可选择安全关闭旧端口收尾；10 分钟安全网会自动恢复。"
  if [ "$(_d D_FW unknown)" = "ufw-active" ] || { command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; }; then
    fw_active=yes
  fi
  if [ "$socket_mode" = "yes" ]; then
    conf=$(sysroot_path "/etc/systemd/system/${_EXEC_SSH_SOCKET_UNIT}.d/override.conf")
  else
    conf=$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi-port.conf)
  fi
  if [ "$socket_mode" != "yes" ] && ! _exec_sshd_include_ok; then _exec_sshd_include_blocked; return 2; fi
  _exec_ssh_snapshot_peers "${old_ports},${new_port}"
  local pre_backup="none" fw_undo_pre="" ufw_preexisting=no
  if ! _exec_backup_or_stop "$conf" "ssh-port"; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "旧 SSH 配置备份失败，已停止：没有修改配置，也没有注册恢复任务"
    return 2
  fi
  pre_backup="$_EXEC_BACKUP_RESULT"
  # 原有同端口放行规则不是本次新增，回退时绝不能删
  if [ "$fw_active" = "yes" ] && _exec_ufw_allow_in_anywhere "$new_port"; then
    ufw_preexisting=yes
  fi
  if [ "$fw_active" = "yes" ] && [ "$ufw_preexisting" != "yes" ]; then
    fw_undo_pre="ufw delete allow $new_port/tcp 2>/dev/null || true"
  fi
  # iptables/nft 放行在安全网之后才加，撤销命令必须预先编进恢复任务
  if [ "$fw_active" != "yes" ] && command -v iptables >/dev/null 2>&1 && LC_ALL=C iptables -S INPUT 2>/dev/null | grep -q '^-P INPUT DROP' \
     && ! iptables -C INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null; then
    fw_undo_pre="${fw_undo_pre:+$fw_undo_pre; }iptables -D INPUT -p tcp --dport $new_port -j ACCEPT 2>/dev/null || true"
  elif [ "$fw_active" != "yes" ] && command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then
    fw_undo_pre="${fw_undo_pre:+$fw_undo_pre; }for _f in inet ip ip6 bridge arp netdev; do for _t in \$(nft list tables \$_f 2>/dev/null | awk '{print \$3}'); do for _c in \$(nft list table \$_f \$_t 2>/dev/null | awk '/^[[:space:]]*chain /{print \$2}'); do for _h in \$(nft -a list chain \$_f \$_t \$_c 2>/dev/null | awk -v c='\"vpsdazi-ssh-$new_port\"' 'index(\$0,c){print \$NF}'); do nft delete rule \$_f \$_t \$_c handle \$_h 2>/dev/null; done; done; done; done"
  fi
  _EXEC_SAFETY_EXPECT_PORTS="$old_ports"
  if [ "$fw_active" = "yes" ] && [ "$ufw_preexisting" != "yes" ]; then
    _EXEC_SAFETY_FW_VERIFY_CMD="_fw=ok; if ufw status 2>/dev/null | grep -Eq '^${new_port}(/tcp)?( \\(v6\\))? +ALLOW'; then _fw=fail; fi"
  elif [ "$fw_active" != "yes" ] && command -v iptables >/dev/null 2>&1 && LC_ALL=C iptables -S INPUT 2>/dev/null | grep -q '^-P INPUT DROP'; then
    _EXEC_SSH_FW_TYPE=iptables
    _EXEC_SAFETY_FW_VERIFY_CMD="_fw=ok; iptables -C INPUT -p tcp --dport $new_port -j ACCEPT 2>/dev/null && _fw=fail; true"
  elif [ "$fw_active" != "yes" ] && command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then
    _EXEC_SSH_FW_TYPE=nft
    _EXEC_SAFETY_FW_VERIFY_CMD="_fw=ok; nft list ruleset 2>/dev/null | grep -Fq '\"vpsdazi-ssh-$new_port\"' && _fw=fail; true"
  fi
  if ! _exec_ssh_safety_net_arm "$conf" "$pre_backup" "ssh-port" "$fw_undo_pre"; then
    _EXEC_STEP_STATE="blocked"
    return 2
  fi
  if [ "$fw_active" = "yes" ]; then
    echo "UFW 已启用，先放行新端口 $new_port，避免改完连不上。"
    if ! ufw allow "$new_port/tcp"; then
      echo "UFW 放行新端口失败，这一步中止，SSH 配置未改。"
      _exec_ssh_port_early_cleanup "$new_port" ufw "$ufw_preexisting"
      _exec_hist "ssh-port" "fail" "ufw allow $new_port 失败，部分保留"
      return 1
    fi
    if [ "$ufw_preexisting" = "yes" ]; then
      _exec_hist "ssh-port" "ufw-allow" "$new_port/tcp 原有放行规则，保留不算本次新增"
    else
      ufw_added=yes
      _exec_hist "ssh-port" "ufw-allow" "$new_port/tcp"
    fi
    # 验证规则真生效（状态里有 ALLOW 行），不只看命令退出码
    if _exec_ufw_allow_in_anywhere "$new_port"; then
      echo "本机防火墙已放行并验证：UFW $new_port/tcp ALLOW。"
    else
      echo "UFW 放行后验证不到 $new_port 的 ALLOW 规则，这一步中止，SSH 配置未改。"
      _exec_ssh_port_early_cleanup "$new_port" ufw "$ufw_preexisting"
      return 1
    fi
  elif command -v iptables >/dev/null 2>&1 && LC_ALL=C iptables -S INPUT 2>/dev/null | grep -q '^-P INPUT DROP'; then
    # 无 UFW 但 iptables 默认 DROP：先放行新端口并验证，再切换
    echo "检测到 iptables 默认拒绝入站，先放行新端口 $new_port。"
    echo "警告：iptables/nft 运行时放行重启后可能失效（无持久化管理器时）；验证新端口前不要关旧端口、不要重启，持久化请用 netfilter-persistent/nftables 服务落盘。"
    if iptables -C INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null; then
      _EXEC_SSH_FW_TYPE=iptables
      _EXEC_SSH_FW_PERSIST=$(_exec_fw_persistence_check iptables "$new_port")
      echo "iptables 已有 $new_port 放行规则，保留（持久化：$_EXEC_SSH_FW_PERSIST）。"
    elif iptables -I INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null \
      && iptables -C INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null; then
      ufw_added=yes; _EXEC_SSH_FW_TYPE=iptables
      if command -v ip6tables >/dev/null 2>&1 && LC_ALL=C ip6tables -S INPUT 2>/dev/null | grep -q '^-P INPUT DROP'; then
        ip6tables -C INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null || echo "警告：ip6tables 放行 $new_port 失败，IPv6 新端口可能连不上，旧端口保留。" >&2
      fi
      _EXEC_SSH_FW_PERSIST=$(_exec_fw_persistence_check iptables "$new_port")
      echo "本机防火墙已放行并验证：iptables $new_port/tcp ACCEPT（回退时同步删除，持久化：$_EXEC_SSH_FW_PERSIST）。"
      _exec_hist "ssh-port" "iptables-allow" "$new_port/tcp persist=$_EXEC_SSH_FW_PERSIST"
    else
      echo "iptables 放行 $new_port 失败，这一步中止，SSH 配置未改。"
      _exec_ssh_port_early_cleanup "$new_port" iptables no
      return 1
    fi
  elif command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then
    echo "检测到 nftables 入站默认拒绝，先在全部 input drop/reject 链放行新端口 $new_port。"
    echo "警告：nft 运行时放行重启后可能失效（未写入 nftables.conf 时）；验证新端口前不要关旧端口、不要重启。"
    local _nft_ok=1 _nf _nt _nc
    _EXEC_SSH_NFT_CHAINS=""
    while read -r _nf _nt _nc; do
      [ -n "$_nf" ] || continue
      if _exec_nft_rule_before_drop "$_nf" "$_nt" "$_nc" "$new_port"; then
        echo "nft $_nf $_nt $_nc 已有 $new_port 放行，保留。"
      elif nft insert rule "$_nf" "$_nt" "$_nc" tcp dport "$new_port" accept comment "\"vpsdazi-ssh-$new_port\"" 2>/dev/null \
           && _exec_nft_rule_before_drop "$_nf" "$_nt" "$_nc" "$new_port"; then
        _EXEC_SSH_NFT_CHAINS="${_EXEC_SSH_NFT_CHAINS:+$_EXEC_SSH_NFT_CHAINS }$_nf $_nt $_nc"
      else
        _nft_ok=0; echo "nft $_nf $_nt $_nc 放行 $new_port 失败或验证不到。" >&2
      fi
    done <<EOF
$(_exec_nft_drop_chains)
EOF
    if [ "$_nft_ok" -eq 1 ]; then
      ufw_added=yes; _EXEC_SSH_FW_TYPE=nft
      _EXEC_SSH_FW_PERSIST=$(_exec_fw_persistence_check nft "$new_port")
      echo "本机防火墙已放行并验证：nft 全部入站拒绝链 $new_port/tcp accept（回退时自动删本次规则，持久化：$_EXEC_SSH_FW_PERSIST）。"
      _exec_hist "ssh-port" "nft-allow" "$new_port/tcp chains=${_EXEC_SSH_NFT_CHAINS:-existing} persist=$_EXEC_SSH_FW_PERSIST"
    else
      echo "nft 放行 $new_port 未全链成功，这一步中止，SSH 配置未改。"
      _exec_ssh_port_early_cleanup "$new_port" nft no
      return 1
    fi
  else
    echo "本机防火墙未启用默认拒绝，无需额外放行 $new_port（云安全组已在上面确认）。"
  fi
  local old_ifs="${IFS-$' \t\n'}"
  IFS=','
  # shellcheck disable=SC2206
  local -a olds=($old_ports)
  IFS="$old_ifs"
  if [ "$socket_mode" = "yes" ]; then
    # socket override：先空 ListenStream= 清掉默认，再逐个写新旧端口双监听
    content="# vpsdazi：ssh.socket 双监听防失联（旧端口保留，不要关当前窗口；新终端验证新端口后按收尾提示关旧）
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
    content="# vpsdazi：SSH 双监听防失联（旧端口保留，不要关当前窗口；新终端验证新端口后按收尾提示关旧）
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
    _exec_ssh_port_rollback "$conf" "$pre_backup" "$new_port" "$ufw_added" "$old_ports"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! sshd -t 2>/dev/null; then
    echo "sshd 配置校验（语法 sshd -t）失败，正在还原配置，没有生效。"
    _exec_ssh_port_rollback "$conf" "$backup" "$new_port" "$ufw_added" "$old_ports"
    return 1
  fi
  _EXEC_SSH_SYNTAX_OK="yes"
  local apply_ok=yes
  _exec_ssh_restart_apply || apply_ok=no
  if [ "$apply_ok" != "yes" ]; then
    echo "SSH 服务 reload/restart 失败，正在还原配置并再次 reload。"
    _exec_ssh_port_rollback "$conf" "$backup" "$new_port" "$ufw_added" "$old_ports"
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
    # 合并验证：systemctl show -p Listen 实际生效监听含新旧端口
    local _listen_out; _listen_out=$(systemctl show -p Listen --value "$_EXEC_SSH_SOCKET_UNIT" 2>/dev/null)
    if [ -n "$_listen_out" ]; then
      printf '%s\n' "$_listen_out" | grep -Eq "[: ]$new_port([[:space:]]|$)" || effective_ok=no
    fi
    for p in "${olds[@]}"; do
      p=$(printf '%s' "$p" | tr -d ' ')
      _exec_is_number "$p" && { grep -qx "ListenStream=$p" "$conf" 2>/dev/null || effective_ok=no; }
    done
  else
    # sshd -T 双监听：旧+新端口都须在有效配置里
    local sshd_t_out; sshd_t_out=$(sshd -T 2>/dev/null)
    printf '%s\n' "$sshd_t_out" | grep -q "^port $new_port\$" || effective_ok=no
    for p in "${olds[@]}"; do
      p=$(printf '%s' "$p" | tr -d ' ')
      _exec_is_number "$p" && { printf '%s\n' "$sshd_t_out" | grep -q "^port $p\$" || effective_ok=no; }
    done
    # Match 块无 -C 评估不了：sshd -T 不全时只靠 ss 实际监听裁决，
    # 不因 -T 缺项误回滚（监听确证缺失仍在下面回滚）
    if [ "$effective_ok" != "yes" ] && [ "$(_d D_SSH_MATCH unknown)" != "no" ] && [ "$(_d D_SSH_MATCH unknown)" != "unknown" ]; then
      echo "提示：SSH 配置有 Match 块，sshd -T 无 -C 上下文评估不全，有效配置项不作回滚依据，只靠 ss 实际监听核对双端口。"
      effective_ok="match-unverifiable"
    fi
  fi
  if [ "$effective_ok" = "no" ]; then
    echo "验证失败：有效配置里没有新旧双监听端口，正在还原配置。"
    _exec_ssh_port_rollback "$conf" "$backup" "$new_port" "$ufw_added" "$old_ports"
    if [ "$_EXEC_STEP_FAIL_CLASS" = "restored" ]; then
      echo "配置已还原并验证，旧端口 $old_ports 仍可用。"
    elif [ "$_EXEC_STEP_FAIL_CLASS" != "partial" ]; then
      echo "恢复结果未确认：请不要关这个窗口，先确认旧端口 $old_ports 还能登录。"
    fi
    _exec_hist "ssh-port" "rollback" "新端口 $new_port 未监听，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  if [ "$effective_ok" = "match-unverifiable" ]; then _EXEC_SSH_EFFECTIVE_OK="unknown"; else _EXEC_SSH_EFFECTIVE_OK="yes"; fi
  # 实际监听：新旧端口都要真在听；确证缺失回滚，读不到标不明
  _exec_ssh_listen_check "${old_ports},${new_port}"; listen_rc=$?
  if [ "$listen_rc" -eq 0 ]; then
    _EXEC_SSH_LISTEN_OK="yes"
    echo "实际监听已验证：旧端口 $old_ports 与新端口 $new_port 都在监听。"
  elif [ "$listen_rc" -eq 2 ]; then
    echo "验证失败：实际监听里新旧端口不齐（旧 $old_ports、新 $new_port），正在还原配置。"
    _exec_ssh_port_rollback "$conf" "$backup" "$new_port" "$ufw_added" "$old_ports"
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
  echo ""
  _exec_print_success "SSH 现在同时监听旧端口 $old_ports 和新端口 $new_port。" 2
  echo ""
  _exec_print_danger "不要关当前窗口。下面用第二终端验证新端口（只验这一次），验证后默认关掉旧端口收尾。" 2
  echo "提醒：云服务器还要去云后台安全组放行新端口 $new_port，本机防火墙放行不等于云安全组放行。"
  # 同步 Fail2ban jail 的 SSH 端口（已装才同步），重载生效
  local jail jail_content
  jail=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  if [ -f "$jail" ]; then
    jail_content=$(sed "s/^port = .*/port = ${old_ports},${new_port}/" "$jail")
    if _exec_write_file "$jail" "ssh-port" 644 "$jail_content"; then
      if systemctl restart fail2ban >/dev/null 2>&1; then
        echo "Fail2ban jail 端口已同步为 ${old_ports},${new_port} 并重启生效。"
        _exec_hist "ssh-port" "fail2ban-sync" "jail port=${old_ports},${new_port} 已重载"
      else
        echo "Fail2ban jail 端口已更新为 ${old_ports},${new_port}，但重启未确认，请手动 systemctl restart fail2ban。"
        _exec_hist "ssh-port" "warn" "fail2ban jail 已更新重载未确认"
      fi
    fi
  fi
  _exec_ssh_safety_net_wait "ssh-port" "$new_port"
  _exec_ssh_close_old_offer "$conf" "$socket_mode" "$old_ports" "$new_port"
  _exec_ssh_chain_finish
  if [ "$socket_mode" = "yes" ]; then
    _EXEC_STEP_DETAIL="${_EXEC_STEP_DETAIL}；ssh.socket override 双监听（$_EXEC_SSH_SOCKET_UNIT）"
    [ -n "$_EXEC_IN_ONECLICK" ] || echo "ssh.socket override 双监听已写（$_EXEC_SSH_SOCKET_UNIT）。"
  fi
  return 0
}

# nft 规则位置验证：我们的 accept 必须排在终结 drop/reject 之前，
# 只 grep 存在不算（add 追加到 drop 后永远匹配不到，假成功）。
# 解析 nft ruleset（stdin）里全部 hook input 且 policy drop/reject 的
# base chain，输出 fam table chain 每行一条。全链都要放行，只放第一条
# 其余链仍会 drop（inet+ip+ip6 多链并存时假成功）。
_exec_nft_drop_chains_parse() {
  awk '
    /^table / { fam=$2; tbl=$3; chain="" }
    /^[[:space:]]*chain / { chain=$2 }
    /hook input/ && /policy (drop|reject)/ { if (fam!="" && tbl!="" && chain!="") print fam, tbl, chain }
  '
}
_exec_nft_drop_chains() { LC_ALL=C nft list ruleset 2>/dev/null | _exec_nft_drop_chains_parse; }
# 精确删除带 comment 标记的规则（全部 handle，不子串误伤 220 等端口）
_exec_nft_delete_ssh_rules() { # port [fam table chain]...
  local port="$1"; shift
  local fam tbl chain h ok=0
  if [ "$#" -eq 0 ]; then
    local _chains; _chains=$(_exec_nft_drop_chains)
    # shellcheck disable=SC2086 # 链三元组按空白拆分是协议格式
    set -- $_chains
  fi
  while [ "$#" -ge 3 ]; do
    fam="$1"; tbl="$2"; chain="$3"; shift 3
    for h in $(LC_ALL=C nft -a list chain "$fam" "$tbl" "$chain" 2>/dev/null | awk -v c="\"vpsdazi-ssh-$port\"" 'index($0,c){print $NF}'); do
      nft delete rule "$fam" "$tbl" "$chain" handle "$h" >/dev/null 2>&1 || ok=1
    done
    if LC_ALL=C nft list chain "$fam" "$tbl" "$chain" 2>/dev/null | grep -Fq "\"vpsdazi-ssh-$port\""; then ok=1; fi
  done
  return "$ok"
}
_exec_nft_rule_before_drop() { # fam table chain port：精确 token 匹配
  LC_ALL=C nft list chain "$1" "$2" "$3" 2>/dev/null | awk -v p="$4" '
    { line=$0; sub(/comment "[^"]*"/,"",line)
      if (!seen && line ~ ("(^|[[:space:]])tcp dport " p " accept([[:space:]]|$)")) seen=NR
      if (!seen && line ~ /tcp dport \{[^}]*\} accept/) { s=line; gsub(/[{,}]/," ",s); n=split(s,a," "); for(i=1;i<n;i++) if(a[i]=="dport"){ for(j=i+1;j<n;j++){ if(a[j]=="accept") break; if(a[j]==p) seen=NR } } }
      if (!drop && line ~ /(^|[[:space:]])(drop|reject)([[:space:]]|$)/) drop=NR }
    END { exit !(seen && (!drop || seen < drop)) }'
}

# ---------- 模块 2：UFW 防火墙 ----------

# 不自动接管的拦截理由（保护模式更严，执行层第二道拦截，与 rules.sh
# 计划层同一套条件）：Docker 在场、未知业务（保护模式/3x-ui/nginx）、
# 自定义规则（nft/iptables/已有规则条数）、NAT 不明或有 NAT、SSH 之外
# 还有监听、监听全貌不明时，只给预览，不一句确认就启用默认拒绝。
# 有理由时设 _EXEC_UFW_BLOCK_REASON/_STATE 并返回 0；无拦截返回 1。
# UFW 已启用时不拦截（那时只补 SSH 放行，不接管现有策略）。
_EXEC_UFW_BLOCK_REASON=""
_EXEC_UFW_BLOCK_STATE=""
# SSH 之外对外监听的保留清单：按协议逐条 "端口/tcp|udp" 逗号串，
# 没有写 none，证据不全（明细缺失/对不上）写 unknown 不猜协议。
# 同端口 tcp+udp 都在听就都保留；SSH 只占 tcp，同端口 udp 是别的业务。
# 系统豁免保持：DHCP 68/546 不算业务；53/5355 纯回环不算、对外才保留。
_exec_ufw_extra_listeners() {
  local listeners detail seen p out
  listeners=$(_d D_LISTENERS unknown)
  case "$listeners" in
    unknown|'') echo "unknown"; return 0 ;;
    none) echo "none"; return 0 ;;
  esac
  detail=$(_d D_LISTENER_DETAIL unknown)
  case "$detail" in
    unknown|''|none) echo "unknown"; return 0 ;;
  esac
  # 明细必须能解释每个监听端口，解释不了说明证据不全
  seen=$(printf '%s\n' "$detail" | awk '
    ($1=="tcp" || $1=="udp") { n=split($2,a,":"); if (a[n] ~ /^[0-9]+$/) print a[n] }' | sort -un | paste -sd, -)
  local old_ifs="${IFS-$' \t\n'}"
  IFS=','
  # shellcheck disable=SC2206
  local -a arr=($listeners)
  IFS="$old_ifs"
  for p in "${arr[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    [ -n "$p" ] || continue
    case ",$seen," in *",$p,"*) ;; *) echo "unknown"; return 0 ;; esac
  done
  out=$(printf '%s\n' "$detail" | awk -v ssh=",$(_d D_SSH_PORTS unknown)," '
    ($1=="tcp" || $1=="udp") {
      proto=$1; n=split($2,a,":"); port=a[n]
      if (port !~ /^[0-9]+$/) next
      addr=substr($2, 1, length($2)-length(port)-1)
      # 特定 IP 监听同样对外；纯回环（127./8、[::1]）不算对外业务，
      # 53/5355 的回环豁免由此自然成立，对外监听照样保留
      if (addr ~ /^127\./ || addr == "[::1]") next
      if (port == 68 || port == 546) next
      # 5355 LLMNR / 5353 mDNS 是 systemd-resolved/avahi 系统监听，
      # 不是业务，不建议保留放行（li 新机实测被当业务端口）
      if (port == 5355 || port == 5353) next
      if (proto == "tcp" && index(ssh, "," port ",") > 0) next
      print port, proto
    }' | sort -k1,1n -k2,2 -u | awk '{printf "%s%s/%s", (NR>1?",":""), $1, $2}')
  if [ -n "$out" ]; then echo "$out"; else echo "none"; fi
}
_exec_ufw_block_reason() {
  local known="" unknown="" extra docker_pub unknown_listeners fw_rules
  docker_pub=$(_d D_DOCKER_PUBLISHED unknown)
  unknown_listeners=$(_d D_UNKNOWN_LISTENERS unknown)
  fw_rules=$(_d D_FW_RULES unknown)
  extra=$(_exec_ufw_extra_listeners)
  case "$docker_pub" in
    none) [ "$(_d D_HAS_DOCKER unknown)" = "yes" ] && known="${known:+$known；}有 Docker（没发布端口，启用后容器端口仍可能绕过 UFW）" ;;
    unknown) [ "$(_d D_HAS_DOCKER unknown)" = "yes" ] && unknown="${unknown:+$unknown；}无法确认 Docker 发布端口" ;;
    *) known="${known:+$known；}Docker 已发布端口 ${docker_pub}（可能绕过 UFW）" ;;
  esac
  if [ "${D_PROTECT_MODE:-unknown}" = "yes" ]; then
    known="${known:+$known；}这台机器已有业务（$(_exec_protect_reasons_zh "$(_d D_PROTECT_REASONS unknown)")），不是空机器"
  elif [ "${D_PROTECT_MODE:-unknown}" = "unknown" ]; then
    unknown="${unknown:+$unknown；}业务证据不完整，无法确认是空机器"
  fi
  case "$unknown_listeners" in
    none) ;;
    unknown) unknown="${unknown:+$unknown；}无法确认监听端口全貌" ;;
    *) known="${known:+$known；}有无法识别进程的监听端口 ${unknown_listeners}" ;;
  esac
  case "$(_d D_FW unknown)" in
    nftables|iptables) known="${known:+$known；}已有 $(_d D_FW unknown) 防火墙规则（${fw_rules} 条），启用 UFW 会和它叠加" ;;
    ufw-unknown|unknown) unknown="${unknown:+$unknown；}防火墙状态无法确认" ;;
    *)
      case "$fw_rules" in
        ''|*[!0-9]*) unknown="${unknown:+$unknown；}现有规则条数无法确认" ;;
        0) ;;
        *) known="${known:+$known；}已保存 ${fw_rules} 条 UFW 规则，启用后会一并生效" ;;
      esac ;;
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
  echo "  将放行保留：SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")"
  local _extra; _extra=$(_exec_ufw_extra_listeners)
  case "$_extra" in
    none) echo "  SSH 之外没有其他对外监听端口。" ;;
    unknown) echo "  SSH 之外是否还有监听：无法确认。" ;;
    *) echo "  其他正在监听的端口：$_extra（选 [3] 保留全部时按各自协议一并放行；选 [1] 只 SSH 或 [2] SSH+80/443 时，没选上的这些端口会被拦在外面）" ;;
  esac
  case "$(_d D_DOCKER_PUBLISHED unknown)" in
    none) ;;
    unknown) echo "  Docker 发布端口：无法确认（可能绕过 UFW）。" ;;
    *) echo "  Docker 发布端口：$(_exec_val "$(_d D_DOCKER_PUBLISHED unknown)")（可能绕过 UFW，UFW 管不住它）。" ;;
  esac
  echo "  启用后：没放行的入站连接会被拒绝；出站默认放行（机器往外连不受影响）。"
}

_exec_ufw_blocked_notice() {
  _EXEC_STEP_STATE="${_EXEC_UFW_BLOCK_STATE:-blocked}"
  _exec_detail "证据不足，防火墙这步先不启用：$1。先把这些确认清楚再重跑，免得把自己或业务关在门外（云安全组是另一道门，机器里改不了）"
  _exec_hist "ufw" "blocked" "$1"
}

# 失败时关闭 UFW 并验证确实 inactive；放行规则已写入属部分保留，
# 关不掉/验不过属恢复未确认（上层会暂停危险操作）。
# 本步改开过 IPV6 时，启用失败要恢复原配置（备份回拷+回读验证）。
# 全局 _EXEC_UFW_IPV6_DEF/_BAK 由 step_ufw 改开时登记，恢复/成功后清除。
_EXEC_UFW_IPV6_DEF=""; _EXEC_UFW_IPV6_BAK=""
_exec_ufw_ipv6_restore() {
  [ -n "${_EXEC_UFW_IPV6_DEF:-}" ] || return 0
  local def="$_EXEC_UFW_IPV6_DEF" bak="${_EXEC_UFW_IPV6_BAK:-}"
  _EXEC_UFW_IPV6_DEF=""; _EXEC_UFW_IPV6_BAK=""
  if [ -n "$bak" ] && [ "$bak" != "none" ] && _exec_restore_file "$def" "$bak" "ufw-ipv6" \
     && [ "$(detect_ufw_ipv6_cfg "$def")" = "no" ]; then
    echo "IPV6 配置已恢复原样（IPV6=no）。"
    _exec_hist "ufw" "ipv6-restore" "启用失败恢复 IPV6 原配置"
    return 0
  fi
  echo "警告：IPV6 配置恢复未验证（备份 ${bak:-无}），请手动核对 /etc/default/ufw 的 IPV6 设置。" >&2
  return 1
}
_exec_ufw_rollback_disable() {
  # 先真关闭并验证，再取消安全网；关闭没验证前安全网必须留着兜底
  ufw disable >/dev/null 2>&1 || true
  if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then
    _exec_ufw_timer_cancel || true
    _exec_ufw_ipv6_restore || true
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
  unit="vpsdazi-ufw-restore-$(TZ=Asia/Shanghai date '+%Y%m%d%H%M%S')-$$"
  hist="$(state_dir)/history.log"
  restore_cmd="ufw disable; if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then _v=verified; rm -f '$(state_dir)/ufw-disable.state'; else _v=unverified; fi; printf '%s|ufw|timed-restore-fired|自动关闭 UFW 核验：%s\\n' \"\$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')\" \"\$_v\" >> '$hist' 2>/dev/null || true"
  if ! systemd-run --collect --on-active=10min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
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
  # 落盘 state+回读核验（同 SSH 安全网）：失败停手取消 timer、不启用
  if ! _exec_safety_state_write "$(state_dir)/ufw-disable.state" "$unit" \
      "$(( $(date +%s) + 600 ))" "$restore_cmd" "action=ufw disable"; then
    _EXEC_UFW_TIMER_UNIT=""
    _exec_safety_arm_abort "$unit" "ufw"
    return 1
  fi
  _EXEC_UFW_TIMER_UNIT="$unit"
  if _exec_safety_boot_install; then
    echo "安全网已启动并验证存在（含开机检查）：10 分钟后会自动关闭 UFW。"
  else
    _EXEC_SAFETY_NET_UNVERIFIED="yes"
    echo "安全网已启动并验证存在，但开机检查未验证：10 分钟内不要重启机器，重启后自动关闭可能不执行。"
  fi
  _exec_hist "ufw" "timed-restore" "10 分钟自动关闭 UFW 已调度并验证（$unit）"
  return 0
}

_exec_ufw_timer_cancel() {
  local state
  [ -n "${_EXEC_UFW_TIMER_UNIT:-}" ] || return 0
  if [ "$(systemctl is-active "${_EXEC_UFW_TIMER_UNIT}.service" 2>/dev/null | head -n1)" = "active" ]; then
    echo "警告：自动关闭 UFW 已经触发，取消来不及；状态保留，看 vpsdazi doctor / history。"
    _EXEC_SAFETY_NET_UNVERIFIED="yes"
    return 1
  fi
  if systemctl stop "${_EXEC_UFW_TIMER_UNIT}.timer" >/dev/null 2>&1; then
    state=$(systemctl is-active "${_EXEC_UFW_TIMER_UNIT}.timer" 2>/dev/null | head -n 1)
    if [ "$state" != "active" ]; then
      _exec_hist "ufw" "timed-restore-cancelled" "新终端验证后取消自动回退（$_EXEC_UFW_TIMER_UNIT）"
      rm -f "$(state_dir)/ufw-disable.state" 2>/dev/null || true
      _EXEC_UFW_TIMER_UNIT=""
      # 取消漏清 boot：无其他安全网状态时一并清开机检查服务+脚本
      _exec_safety_boot_maybe_remove || echo "提醒：开机检查服务清理未验证，请手动 systemctl disable vpsdazi-safety-check.service 并删 unit。" >&2
      return 0
    fi
  fi
  echo "警告：取消 UFW 自动回退失败或验证未通过，timer 可能还在；手动取消：systemctl stop ${_EXEC_UFW_TIMER_UNIT}.timer"
  _EXEC_SAFETY_NET_UNVERIFIED="yes"
  return 1
}


# 逐文件读 UFW 已保存规则（before/user/after 及 IPv6 版）：ufw status 只显示
# user 规则，before/after 自定义规则与未启用时保存的放行在 enable 后同样生效。
# 输出每文件 tuple/-A 规则行；文件存在但不可读返回 1（证据不完整，不自动启用）。
_exec_ufw_saved_rules() {
  local f p lines
  for f in before.rules user.rules after.rules before6.rules user6.rules after6.rules; do
    p=$(sysroot_path "/etc/ufw/$f")
    [ -e "$p" ] || continue
    if [ ! -r "$p" ]; then echo "$f 存在但不可读"; return 1; fi
    lines=$(grep -E '^### tuple|^-A ' "$p" 2>/dev/null | head -40)
    if [ -n "$lines" ]; then
      echo "[$f]"; printf '%s\n' "$lines"
    else
      echo "[$f] 无 tuple/-A 规则行"
    fi
  done
  return 0
}


# 已保存规则只报条数不刷屏：原始 -A 行几十上百行刷到屏幕没法看，
# 核对证据在内部已读过；要看原文手动 cat /etc/ufw/*.rules。
_exec_ufw_saved_rules_summary() { # $1=_exec_ufw_saved_rules 输出
  local n
  n=$(printf '%s\n' "$1" | grep -cE '^(### tuple|-A )' || true)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  echo "  已保存的 UFW 规则共 ${n} 条（before/user/after 含 IPv6，启用后一并生效；原始规则不刷屏，手动看 /etc/ufw/*.rules）。"
}

# 防火墙三层说明（第 7 步屏与单独调用共用）：云安全组最外、
# UFW 机器内、Fail2ban 盯日志；大厂云防火墙够用时 UFW 可不开。
_exec_ufw_layers_text() {
  echo ""
  _exec_print_subhead "防火墙分三层，先分清再选" 2
  echo ""
  _exec_print_title "第一层云安全组（最外层）" 4
  _exec_print_dim "在云厂商控制台里管，流量进机器之前先过它，机器里面改不了它。阿里云/腾讯云/AWS/甲骨文等大厂的云防火墙本身就很好用，只用它管端口也可以，UFW 可以不开；两边都开的话，每个端口要在两边都放行，麻烦也容易漏。" 4
  echo ""
  _exec_print_title "第二层 UFW（机器里面）" 4
  _exec_print_dim "这一步管的就是它。入站默认拒绝，只放行你选的端口；云安全组没放行的端口，就算 UFW 放行了外面也连不进来。" 4
  echo ""
  _exec_print_title "第三层 Fail2ban（盯日志）" 4
  _exec_print_dim "不拦端口，盯着登录日志，有人反复试密码就封他一段时间，第 9 步装。" 4
  echo ""
  _exec_print_dim "搞不懂这三层怎么配、该开哪层，把你的云厂商和要开的端口发给你常用的 AI 问一句，再回来选也不迟。" 2
}

# 放行四选一：[1]只 SSH [2]SSH+80/443 [3]再加已开全部端口
# [4]暂不启用。新机默认 [2]，已有业务默认 [3] 保留全部。
# 结果写 _EXEC_UFW_CHOICE=ssh|web|all|skip；EOF 按暂不启用。
# $1=SSH 端口 $2=其他监听清单 $3=business yes/no
_EXEC_UFW_CHOICE=""
_exec_ufw_prompt_choice() {
  local ports="$1" extra="$2" business="$3" ans def=2
  [ "$business" = "yes" ] && def=3
  _exec_ufw_layers_text
  echo ""
  case "$extra" in
    none) _exec_print_dim "现在对外监听的只有 SSH $ports，没有其他业务端口。" 2 ;;
    unknown) _exec_print_notice "SSH 之外是否还有监听无法确认。" 2 ;;
    *) _exec_print_dim "现在已开的端口：SSH $ports，其他监听 $extra。选 [1]/[2] 时没选上的端口会被拦在外面，选 [3] 全部保留。" 2 ;;
  esac
  if ! command -v ufw >/dev/null 2>&1; then
    echo ""
    _exec_print_dim "本机还没装 UFW，选启用会先自动安装再启用。" 2
  fi
  echo ""
  _exec_print_dim "启用后入站默认拒绝、出站默认放行，带 10 分钟安全网；规则核对全通过就直接生效，有异常才要你第二终端验证登录。" 2
  echo ""
  _exec_print_notice "云服务器别忘了：云安全组也要放行所选端口。" 2
  echo ""
  while true; do
    if [ "$def" = 1 ]; then _exec_print_option 1 "只放行 SSH $ports/tcp（推荐，回车选它）" recommended; else _exec_print_option 1 "只放行 SSH $ports/tcp"; fi
    if [ "$def" = 2 ]; then _exec_print_option 2 "放行 SSH + 80/443（网站端口）（新机推荐，回车选它）" recommended; else _exec_print_option 2 "放行 SSH + 80/443（网站端口）"; fi
    if [ "$def" = 3 ]; then _exec_print_option 3 "再加已开全部端口（保留现有业务）（已有业务推荐，回车选它）" recommended; else _exec_print_option 3 "再加已开全部端口（保留现有业务）"; fi
    _exec_print_option 4 "暂不启用，保持现状"
    printf '  请选择 [1-4]：'
    if ! _exec_read_line; then _EXEC_UFW_CHOICE="skip"; echo "（已取消，按暂不启用处理）"; return 0; fi
    ans="$_EXEC_READ_ANS"
    case "$ans" in
      '') ans="$def" ;;
      y|Y|yes|YES) ans="$def" ;;
      n|N|no|NO) ans="4" ;;
    esac
    case "$ans" in
      1) _EXEC_UFW_CHOICE="ssh"; return 0 ;;
      2) _EXEC_UFW_CHOICE="web"; return 0 ;;
      3) _EXEC_UFW_CHOICE="all"; return 0 ;;
      4) _EXEC_UFW_CHOICE="skip"; return 0 ;;
      *) echo "  没看懂「$ans」：输入 1-4，或回车选推荐。" ;;
    esac
  done
}

# 模块 2 UFW：已开不关、只提示放行必要关不必要（不动规则）；
# 没开则讲清三层后四选一放行（新机默认 SSH+80/443，有业务默认保留全部），挂安全网启用，规则核对全过直接生效、异常才第二连接验证。
step_ufw() {
  local ports confidence p status was_active=0
  _exec_leftover_safety_check "ufw" "$(state_dir)/ufw-disable.state" "防火墙" || return 2
  ports=$(_d D_SSH_PORTS unknown)
  confidence=$(_d D_SSH_PORTS_CONFIDENCE unknown)
  if [ "$ports" = "unknown" ] || [ -z "$ports" ] || [ "$confidence" != "confirmed" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "SSH 入口证据不完整（端口 $(_exec_val "$ports")，证据 $(_exec_zh "$confidence")），不开防火墙防锁死，跳过"
    return 2
  fi
  local old_ifs="${IFS-$' \t\n'}"
  IFS=','
  # shellcheck disable=SC2206
  local -a port_list=($ports)
  IFS="$old_ifs"
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    if ! _exec_is_number "$p"; then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "SSH 端口数据不合法（$(_exec_val "$ports")），跳过 UFW"
      return 2
    fi
  done
  _exec_ssh_snapshot_peers "$ports"
  status=""
  command -v ufw >/dev/null 2>&1 && status=$(LC_ALL=C ufw status 2>/dev/null | head -n 1)
  case "$status" in
    *"Status: active"*) was_active=1 ;;
    *"Status: inactive"*) was_active=0 ;;
    *) [ "$(_d D_FW unknown)" = "ufw-active" ] && was_active=1 ;;
  esac
  if [ "$was_active" -eq 1 ]; then
    local _rules _ipv6
    _rules=$(LC_ALL=C ufw status 2>/dev/null | grep -E 'ALLOW|DENY|LIMIT')
    _ipv6=$(detect_ufw_ipv6_cfg "$(sysroot_path /etc/default/ufw)")
    _exec_ufw_layers_text
    echo "现有 UFW 规则（保留入口）："; printf '%s\n' "${_rules:-无法读取}"
    local _saved_active
    if _saved_active=$(_exec_ufw_saved_rules); then
      _exec_ufw_saved_rules_summary "$_saved_active"
    else
      echo "警告：有规则文件不可读，规则证据不完整。"
    fi
    local _default_in
    _default_in=$(LC_ALL=C ufw status verbose 2>/dev/null | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' | head -n1)
    case "$_default_in" in deny|reject) _default_in="deny" ;; allow) _default_in="allow" ;; *) _default_in="$(_d D_FW_DEFAULT_IN unknown)" ;; esac
    if [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ] && [ "$_ipv6" = "no" ]; then
      _EXEC_STEP_STATE="unknown"
      _exec_detail "UFW 已启用但 IPv6 开关关着且本机有全局 IPv6：IPv6 入站可能没被 UFW 管住，需人工改 /etc/default/ufw 里 IPV6=yes 后重载"
    elif [ "$_default_in" = "allow" ]; then
      _EXEC_STEP_STATE="unknown"
      _exec_detail "UFW 开着，但入站默认是放行——等于没拦。先确认 SSH 已放行，再手动改默认拒绝：ufw default deny incoming；搭子不替你改现有策略"
    elif [ "$_default_in" != "deny" ]; then
      _EXEC_STEP_STATE="unknown"
      _exec_detail "UFW 已启用，但入站默认策略无法确认，不冒充已验收；手动看 ufw status verbose 的 Default 行"
    else
      # 精确核对每个 SSH 端口都有入站 ALLOW Anywhere；子串/OUT/指定来源不算
      local _all_allow=1 _pp
      for _pp in "${port_list[@]}"; do
        _pp=$(printf '%s' "$_pp" | tr -d ' ')
        _exec_ufw_allow_in_anywhere "$_pp" || _all_allow=0
      done
      if [ "$_all_allow" -eq 1 ]; then
        _EXEC_STEP_STATE="already_ok"
        _exec_detail "UFW 已开、入站默认拒绝，SSH $ports 放行已核对，保持现状不动现有规则；只放行实际需要的端口（80/443 不默认开放）"
      else
        _EXEC_STEP_STATE="unknown"
        _exec_detail "UFW 已启用、入站默认拒绝，但 SSH $ports 的入站放行没核对通过（可能只有出站/指定来源规则），需人工核对，不当安全"
      fi
    fi
    _exec_hist "ufw" "keep" "已启用只提示，不动规则"
    return 0
  fi
  local _ufw_extra _ufw_business=no _ufw_choice="${_EXEC_UFW_CHOICE:-}"
  _ufw_extra=$(_exec_ufw_extra_listeners)
  if _exec_ufw_block_reason >/dev/null; then
    if [ "${_EXEC_UFW_BLOCK_STATE:-}" = "unknown" ]; then
      # 证据不足（认不出监听/防火墙状态不明）：保留拦截，防锁死
      _exec_ufw_layers_text
      _exec_print_line "风险：$_EXEC_UFW_BLOCK_REASON" 2
      _exec_ufw_preview
      _exec_ufw_blocked_notice "$_EXEC_UFW_BLOCK_REASON"
      return 2
    fi
    # 已知业务：默认保留全部已开端口，四选一由用户定，不封死
    _ufw_business=yes
    echo "  这台机器不是空机器，启用防火墙要先想清楚："
    _exec_print_line "情况：$_EXEC_UFW_BLOCK_REASON" 2
    _exec_ufw_preview
    _exec_print_line "风险：没放行的业务端口会被拦在外面；Docker 发布的端口可能绕过 UFW、照样对外。" 2
  fi
  # 已保存规则先核对可读，再让用户选，免得选完才被拦
  local _saved_rules_out
  if ! _saved_rules_out=$(_exec_ufw_saved_rules); then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "UFW 规则文件存在但不可读，无法确认启用后生效的全部规则，不自动启用"
    return 2
  fi
  if [ -z "$_ufw_choice" ]; then
    if ! _exec_is_tty; then
      _EXEC_STEP_STATE="skipped"
      _exec_detail "没有交互终端，防火墙不启用，保持现状"
      return 2
    fi
    _exec_ufw_prompt_choice "$ports" "$_ufw_extra" "$_ufw_business"
    _ufw_choice="$_EXEC_UFW_CHOICE"
  fi
  case "$_ufw_choice" in
    ssh|web|all) ;;
    skip)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "你选择暂不启用 UFW，保持现状（云安全组那层照常管端口，想开机器内这层重跑本步再选）"
      _exec_hist "ufw" "skip" "用户选暂不启用"
      return 2 ;;
    *)
      _EXEC_STEP_STATE="blocked"
      _exec_detail "放行选项不合法（$_ufw_choice），防火墙不启用"
      return 2 ;;
  esac
  if [ "$_ufw_choice" = "all" ] && [ "$_ufw_extra" = "unknown" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "已开端口清单无法确认，保留全部无从下手，防火墙不启用"
    return 2
  fi
  echo "启用前已保存的规则（enable 后将一并生效，不只本次放行）："
  _exec_ufw_saved_rules_summary "$_saved_rules_out"
  local ufw_missing=no
  command -v ufw >/dev/null 2>&1 || ufw_missing=yes
  if [ "$ufw_missing" = "yes" ]; then
    _exec_apt_updated_fresh || step_apt_update || return 1
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l _exec_apt_run "apt-install-ufw" apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install --no-remove -y ufw; then
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_detail "UFW 安装失败（已装上的部分保留），详情看日志 $_EXEC_APT_LOG"
      _exec_hist "ufw" "fail" "apt 安装 ufw 失败，部分保留"
      return 1
    fi
    _exec_hist "ufw" "install" "apt-get install -y ufw，日志 $_EXEC_APT_LOG"
  fi
  # IPV6=no + 本机有全局 IPv6：自动改开（备份 /etc/default/ufw），
  # 改失败拦截不启用；启用后下面核对双栈规则。
  if [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ]; then
    local _ufw_def; _ufw_def=$(sysroot_path /etc/default/ufw)
    if [ -f "$_ufw_def" ] && [ "$(detect_ufw_ipv6_cfg "$_ufw_def")" = "no" ]; then
      if ! _exec_backup_or_stop "$_ufw_def" "ufw-ipv6"; then
        _EXEC_STEP_STATE="blocked"; _exec_detail "/etc/default/ufw 备份失败，不改 IPV6 开关、不启用 UFW"; return 2
      fi
      local _def_content; _def_content=$(sed -E 's/^[[:space:]]*IPV6[[:space:]]*=.*/IPV6=yes/' "$_ufw_def")
      if ! _exec_write_file "$_ufw_def" "ufw-ipv6" 644 "$_def_content" || [ "$(detect_ufw_ipv6_cfg "$_ufw_def")" != "yes" ]; then
        # 改一半失败：恢复原配置再拦截，不留半改状态
        _EXEC_UFW_IPV6_DEF="$_ufw_def"; _EXEC_UFW_IPV6_BAK="${_EXEC_LAST_BACKUP:-}"
        _exec_ufw_ipv6_restore || true
        _EXEC_STEP_STATE="blocked"; _exec_detail "IPV6 开关改开失败（已备份并尝试恢复原配置），拦截不启用 UFW 防 IPv6 裸奔"; return 2
      fi
      # 登记待恢复信息：后面任一启用失败路径都要恢复 IPV6 原配置
      _EXEC_UFW_IPV6_DEF="$_ufw_def"; _EXEC_UFW_IPV6_BAK="${_EXEC_LAST_BACKUP:-}"
      echo "已把 UFW 的 IPV6 开关改开（IPV6=yes，旧文件已备份），启用后核对双栈规则。"
      _exec_hist "ufw" "ipv6-on" "IPV6=no 改 yes（有全局 IPv6）"
    fi
  fi
  _exec_ufw_timed_disable
  local timer_rc=$?
  if [ "$timer_rc" -ne 0 ]; then
    _exec_ufw_ipv6_restore || true
    _EXEC_STEP_STATE="blocked"
    _exec_detail "没有可信的限时自动回退安全网，拒绝启用 UFW（IPV6 配置已恢复原样）；先确认云控制台救援可用再人工启用"
    return 2
  fi
  # 顺序：先放行所选清单，再默认策略，最后启用。
  # allow_list 每条带协议 "端口/tcp|udp"：SSH 只 tcp，80/443 只
  # tcp，保留业务按各自协议；重复项去重（如 SSH 本身在 443）。
  local -a allow_list=()
  local _allow_seen="," _allow_summary=""
  for p in "${port_list[@]}"; do
    p="$(printf '%s' "$p" | tr -d ' ')/tcp"
    case "$_allow_seen" in *",$p,"*) ;; *) allow_list+=("$p"); _allow_seen="${_allow_seen}$p," ;; esac
  done
  if [ "$_ufw_choice" = "web" ] || [ "$_ufw_choice" = "all" ]; then
    for p in 80/tcp 443/tcp; do
      case "$_allow_seen" in *",$p,"*) ;; *) allow_list+=("$p"); _allow_seen="${_allow_seen}$p," ;; esac
    done
  fi
  if [ "$_ufw_choice" = "all" ]; then
    case "$_ufw_extra" in
      none|'') ;;
      *)
        local _rp
        local _old_ifs2="${IFS-$' \t\n'}"; IFS=','
        # shellcheck disable=SC2206
        local -a _retain_arr=($_ufw_extra)
        IFS="$_old_ifs2"
        for _rp in "${_retain_arr[@]}"; do
          _rp=$(printf '%s' "$_rp" | tr -d ' ')
          case "$_rp" in
            */tcp|*/udp)
              if _exec_is_number "${_rp%/*}"; then
                case "$_allow_seen" in *",$_rp,"*) ;; *) allow_list+=("$_rp"); _allow_seen="${_allow_seen}$_rp," ;; esac
              fi ;;
          esac
        done
        echo "将一并放行已开全部端口：$_ufw_extra（按各自协议放行）。"
        ;;
    esac
  fi
  _allow_summary=$(printf '%s,' "${allow_list[@]}"); _allow_summary="${_allow_summary%,}"
  _exec_print_line "本次放行清单：$_allow_summary。没列出的入站会被拒绝；云安全组也要放行这些端口。" 2
  for p in "${allow_list[@]}"; do
    local _ufw_err=""
    if ! _ufw_err=$(ufw allow "$p" 2>&1 >/dev/null); then
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_detail "放行 $p 失败，UFW 未启用，先前规则保留（部分修改保留）。UFW 原始报错：${_ufw_err:-无输出}。下一步：先按报错修好再重跑这步"
      _exec_hist "ufw" "fail" "ufw allow $p 失败，部分保留，stderr：$_ufw_err"
      _exec_ufw_timer_cancel || true
      _exec_ufw_ipv6_restore || true
      return 1
    fi
  done
  local _ufw_err=""
  if ! _ufw_err=$(ufw default deny incoming 2>&1 >/dev/null) || ! _ufw_err=$(ufw default allow outgoing 2>&1 >/dev/null); then
    _exec_ufw_rollback_disable
    _exec_detail "设置默认策略失败，已关闭 UFW 并验证（$_EXEC_STEP_FAIL_CLASS）。UFW 原始报错：${_ufw_err:-无输出}。下一步：先按报错修好再重跑这步"
    _exec_hist "ufw" "rollback" "默认策略失败，恢复结果：$_EXEC_STEP_FAIL_CLASS，stderr：$_ufw_err"
    return 1
  fi
  if ! _ufw_err=$(ufw --force enable 2>&1 >/dev/null); then
    _exec_ufw_rollback_disable
    _exec_detail "启用 UFW 失败，已关闭并验证（已写入的放行规则保留在配置里）。UFW 原始报错：${_ufw_err:-无输出}。下一步：常见是规则文件损坏或内核模块缺失，先按报错修好再重跑这步，不要反复强开"
    _exec_hist "ufw" "rollback" "enable 失败，恢复结果：$_EXEC_STEP_FAIL_CLASS，stderr：$_ufw_err"
    return 1
  fi
  local status_out
  status_out=$(LC_ALL=C ufw status 2>/dev/null)
  if ! printf '%s\n' "$status_out" | grep -q 'Status: active'; then
    _exec_ufw_rollback_disable
    _exec_detail "验证失败：UFW 没有处于启用状态，已关闭并验证（$_EXEC_STEP_FAIL_CLASS）"
    _exec_hist "ufw" "rollback" "验证未 active，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  for p in "${allow_list[@]}"; do
    if ! _exec_ufw_allow_in_anywhere "${p%/*}" "${p#*/}"; then
      _exec_ufw_rollback_disable
      _exec_detail "验证失败：UFW 规则里没有 $p 的放行，已关闭并验证防锁死（$_EXEC_STEP_FAIL_CLASS）"
      _exec_hist "ufw" "rollback" "规则缺 $p 放行，恢复结果：$_EXEC_STEP_FAIL_CLASS"
      return 1
    fi
  done
  if [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ]; then
    for p in "${allow_list[@]}"; do
      if declare -F vpscmd_ufw_parse_rules >/dev/null 2>&1; then
        printf '%s\n' "$status_out" | vpscmd_ufw_parse_rules "${p%/*}" "${p#*/}" active v6only >/dev/null || {
          _exec_ufw_rollback_disable
          _exec_detail "验证失败：$p 的 IPv6 放行行缺失/被遮蔽，已关闭 UFW 防 IPv6 失联（$_EXEC_STEP_FAIL_CLASS）"
          return 1
        }
      fi
    done
    echo "双栈核对通过：SSH IPv4+IPv6 放行行齐全。"
  fi
  # 规则核对：状态/默认策略/放行清单/双栈/实际监听全过才直接
  # 生效（取消安全网，不用第二终端验证）；确证错误已在上面回滚，
  # 这里只收集「读不到」类异常，有异常才保留安全网走第二连接。
  local _anomalies="" _verbose _def_in _def_out _listen_rc
  _verbose=$(LC_ALL=C ufw status verbose 2>/dev/null)
  _def_in=$(printf '%s\n' "$_verbose" | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' | head -n1)
  _def_out=$(printf '%s\n' "$_verbose" | sed -n 's/^Default: [a-z]* (incoming), \([a-z]*\) (outgoing).*/\1/p' | head -n1)
  case "$_def_in" in
    deny|reject) ;;
    allow)
      _exec_ufw_rollback_disable
      _exec_detail "验证失败：UFW 入站默认仍是放行，等于没拦，已关闭并验证（$_EXEC_STEP_FAIL_CLASS）"
      _exec_hist "ufw" "rollback" "入站默认 allow，恢复结果：$_EXEC_STEP_FAIL_CLASS"
      return 1 ;;
    *) _anomalies="${_anomalies:+$_anomalies、}入站默认策略读不到" ;;
  esac
  case "$_def_out" in
    allow) ;;
    deny|reject) _anomalies="${_anomalies:+$_anomalies、}出站默认不是放行（$_def_out），机器往外连可能受影响" ;;
    *) _anomalies="${_anomalies:+$_anomalies、}出站默认策略读不到" ;;
  esac
  if [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ] && ! declare -F vpscmd_ufw_parse_rules >/dev/null 2>&1; then
    _anomalies="${_anomalies:+$_anomalies、}IPv6 放行行无法核对"
  fi
  _exec_ssh_listen_check "$ports"; _listen_rc=$?
  if [ "$_listen_rc" -eq 2 ]; then
    _exec_ufw_rollback_disable
    _exec_detail "验证失败：SSH 端口 $ports 实际没在监听，已关闭 UFW 并验证防锁死"
    _exec_hist "ufw" "rollback" "SSH 监听缺失，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  elif [ "$_listen_rc" -ne 0 ]; then
    _anomalies="${_anomalies:+$_anomalies、}SSH 实际监听读不到"
  fi
  _EXEC_UFW_IPV6_DEF=""; _EXEC_UFW_IPV6_BAK=""  # 启用成功，IPV6=yes 保留
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_FW="ufw-active"
  local _choice_zh
  case "$_ufw_choice" in
    ssh) _choice_zh="只放行 SSH" ;;
    web) _choice_zh="放行 SSH+80/443" ;;
    all) _choice_zh="放行 SSH+80/443+已开全部端口" ;;
    *) _choice_zh="$_ufw_choice" ;;
  esac
  _exec_hist "ufw" "enable" "$_choice_zh：$_allow_summary，默认拒绝入站"
  if [ -z "$_anomalies" ]; then
    # 核对全通过：直接生效，取消安全网，不要求第二终端验证
    if _exec_ufw_timer_cancel; then
      _EXEC_STEP_STATE="success_verified"
      _exec_detail "UFW 已启用并直接生效：$_choice_zh（$_allow_summary），入站默认拒绝、出站默认放行；规则核对全通过（启用状态、默认策略、放行清单、实际监听），不用第二终端验证。启用前已保存的规则一并生效；云安全组是另一层，也要放行这些端口"
    else
      _EXEC_STEP_STATE="unknown"
      _exec_detail "UFW 已启用、规则核对全通过（$_choice_zh：$_allow_summary），但取消自动回退未确认，10 分钟后可能自动关闭；确认能登录后手动取消：systemctl stop ${_EXEC_UFW_TIMER_UNIT}.timer"
    fi
    return 0
  fi
  # 有异常：保留安全网，第二终端验证登录后才取消
  _EXEC_STEP_STATE="unknown"
  _exec_print_line "UFW 已启用（$_choice_zh：$_allow_summary），但规则核对有异常：$_anomalies。安全网保留，先用第二终端验证还能登录，验证通过才取消自动回退。" 2
  _exec_ssh_login_guide "$ports" any
  local ans="" _ufw_try=0 _ufw_ev=""
  while [ "$_ufw_try" -lt 3 ]; do
    _ufw_try=$((_ufw_try + 1))
    printf '  第二终端登录成功请输入 1（回车=不确认，10 分钟后自动关闭 UFW 还原）：'
    IFS= read -r ans || ans=""
    if [ "$ans" = "1" ] || [ "$ans" = "verified" ]; then
      _ufw_ev=$(_exec_ssh_second_conn_evidence "$ports" any "$(_exec_target_user)")
      if [ "$_ufw_ev" != "yes" ]; then
        echo "  程序没核对到新 SSH 会话证据（结果：$_ufw_ev），输入 1 本身不作证据，不取消自动关闭。保持第二终端连着再输入 1 重试（第 $_ufw_try/3 次）。"
        ans="retry"; continue
      fi
      if _exec_ufw_timer_cancel; then
        echo "  第二终端验证通过，自动回退已取消并验证 timer 已停，UFW 正式保留。"
        _exec_detail "UFW 已启用（$_choice_zh：$_allow_summary），规则核对异常（$_anomalies），第二终端登录已验证并取消自动回退；异常项请按上面提示人工核对"
      else
        _exec_detail "UFW 已启用且第二终端已验证，但取消自动回退未确认，10 分钟后可能自动关闭"
      fi
    else
      _exec_detail "UFW 已启用但规则核对异常（$_anomalies）且第二终端验证未齐，10 分钟后自动关闭 UFW 还原；确认能登录后手动取消：systemctl stop ${_EXEC_UFW_TIMER_UNIT}.timer"
      echo "  保留安全网：10 分钟后自动关闭 UFW。不要关当前窗口；确认新连接能登录后手动取消：systemctl stop ${_EXEC_UFW_TIMER_UNIT}.timer，或用云控制台救援/VNC 登录处理。"
    fi
    break
  done
  if [ "$ans" = "retry" ]; then
    _exec_detail "UFW 已启用但规则核对异常（$_anomalies），程序未核对到第二终端证据，自动关闭保留，10 分钟后自动关闭"
    echo "  保留安全网：10 分钟后自动关闭 UFW。不要关当前窗口。"
  fi
  return 0
}

# ---------- 模块 6：Fail2ban（按 SSH 实际端口自动配） ----------
# 温和档：10 分钟内 5 次失败封 1 小时（maxretry=5 findtime=600 bantime=3600），
# 不用更严的长封，避免自己输错几次被关太久；已有 vpsdazi 旧 jail 会更新到此档，
# 用户自有 jail 不覆盖。端口取模块 5 改完后的实际监听并匹配 jail；backend=systemd 按需装
# python3-systemd；banaction 按防火墙选 ufw / nftables-multiport /
# iptables-multiport。ignoreip 只含回环，动态 IP 不永久白名单。

# banaction 实际验证：jail 文件写了不算，进程加载的 action 与底层
# 防火墙都要核对。输出 verified / contradicted / unknown：
# - fail2ban-client get sshd actions 非空且不含预期 action = contradicted
# - ufw action 但 UFW 没启用、nft/iptables action 但工具缺失或规则集里
#   没有 f2b 链 = contradicted（封禁落不了地）
# - 查不到（空输出/规则集读不到）= unknown，不冒充已验证
# fail2ban-client 真实接口：没有 get sshd port 这种查法（真机返回非 0）。
# 正确查法：get sshd actions 列出动作，再逐个 get sshd action <动作> port。
# 真实输出带标题行，如：
#   The jail sshd has the following actions:
#   nftables-multiport
#   The jail sshd has the following action nftables-multiport with port:
#   22,2222
# 解析时先丢标题行，再按逗号/空格拆 token（兼容旧版 Python 列表写法）。
_exec_f2b_list_parse() {
  grep -v '^The jail ' | tr -d "[]'" | tr ',' '\n' | tr ' ' '\n' | sed '/^$/d'
}
# sshd jail 当前加载的动作名（每行一个）；查不到输出空
_exec_f2b_actions() {
  fail2ban-client get sshd actions 2>/dev/null | _exec_f2b_list_parse
}
# sshd jail 有效覆盖端口（逗号串）：逐动作查 port 取并集，服务名 ssh 映射 22。
# 全部查不到输出空，调用方按无法确认处理，不猜。
_exec_f2b_effective_ports() {
  local act ports="" out
  while IFS= read -r act; do
    [ -n "$act" ] || continue
    out=$(fail2ban-client get sshd action "$act" port 2>/dev/null | _exec_f2b_list_parse | sed 's/^ssh$/22/' | grep -E '^[0-9]+$' || true)
    [ -n "$out" ] && ports="${ports:+$ports
}$out"
  done <<EOF
$(_exec_f2b_actions)
EOF
  [ -n "$ports" ] || return 0
  printf '%s\n' "$ports" | sort -un | paste -sd, -
}
_exec_f2b_banaction_state() { # banaction
  local banaction="$1" actions="" state="verified" rules=""
  actions=$(_exec_f2b_actions)
  if [ -n "$actions" ]; then
    printf '%s\n' "$actions" | grep -qx "$banaction" || state="contradicted"
  else
    state="unknown"
  fi
  case "$banaction" in
    ufw)
      if ! command -v ufw >/dev/null 2>&1 || ! LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then
        [ "$state" = "contradicted" ] || state="contradicted"
      fi ;;
    nftables-multiport)
      if ! command -v nft >/dev/null 2>&1; then
        exec_test_mode && { [ "$state" = "contradicted" ] || state="unknown"; } || state="contradicted"
      else
        rules=$(LC_ALL=C nft list ruleset 2>/dev/null)
        if [ -z "$rules" ]; then
          [ "$state" = "contradicted" ] || state="unknown"
        elif ! printf '%s\n' "$rules" | grep -Eq '(^|[[:space:]])chain f2b-|jump f2b-|f2b-sshd'; then
          state="contradicted"
        fi
      fi ;;
    iptables-multiport)
      if ! command -v iptables >/dev/null 2>&1; then
        exec_test_mode && { [ "$state" = "contradicted" ] || state="unknown"; } || state="contradicted"
      else
        rules=$(LC_ALL=C iptables -S INPUT 2>/dev/null)
        if [ -z "$rules" ]; then
          [ "$state" = "contradicted" ] || state="unknown"
        elif ! printf '%s\n' "$rules" | grep -Eq '(^|[[:space:]])chain f2b-|jump f2b-|f2b-sshd'; then
          state="contradicted"
        fi
      fi ;;
    *) [ "$state" = "contradicted" ] || state="unknown" ;;
  esac
  printf '%s' "$state"
}

step_fail2ban() {
  local jail_ours=0 jail_maxretry="" jail_findtime="" jail_bantime="" jail_port="" was_active=0 installed_now=0 ports="" p="" port_csv="" conf="" banaction="" backup="" content="" session_ip=""
  ports=$(_d D_SSH_PORTS unknown)
  if ! exec_test_mode && [ "$(_d D_SSH_PORTS_CONFIDENCE unknown)" != confirmed ]; then
    _EXEC_STEP_STATE=blocked; _exec_detail 'SSH 入口证据不足，不配置 Fail2ban。'; return 2
  fi
  # 用户在步选项里明确选了安装/重新核对时真执行，不被"密码已关"自动跳过
  if ! exec_test_mode && [ "${_EXEC_STEP_CONFIRMED:-}" != "yes" ] && [ "$(_d D_SSH_PASSWORD unknown)" = no ] && _exec_kbd_disabled; then
    if [ "$(_d D_FAIL2BAN unknown)" = active ]; then
      _EXEC_STEP_STATE=already_ok; _exec_detail 'Fail2ban 运行中，密码与键盘交互登录均已关闭。'; return 0
    fi
    _EXEC_STEP_STATE=skipped; _exec_detail '密码与键盘交互登录均已关闭，保留现有防护。'; return 2
  fi
  if [ "$ports" = "unknown" ] || [ -z "$ports" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "无法确认 SSH 实际监听端口，Fail2ban 盯错端口没有意义，跳过"
    return 2
  fi
  local old_ifs="${IFS-$' \t\n'}"
  IFS=','
  # shellcheck disable=SC2206
  local -a port_list=($ports)
  IFS="$old_ifs"
  port_csv=""
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" || { _EXEC_STEP_STATE="blocked"; _exec_detail "SSH 端口数据不合法（$(_exec_val "$ports")），跳过 Fail2ban"; return 2; }
    [ -n "$port_csv" ] && port_csv="${port_csv},"
    port_csv="${port_csv}${p}"
  done
  conf=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  if [ -f "$conf" ]; then
    jail_port=$(sed -n 's/^port = //p' "$conf" | head -n 1 | tr -d ' ' | sed 's/^ssh$/22/;s/,ssh,/,22,/g;s/^ssh,/22,/;s/,ssh$/,22/')
    if grep -q '^# vpsdazi' "$conf" 2>/dev/null; then
      jail_ours=1
      jail_maxretry=$(sed -n 's/^maxretry = //p' "$conf" | head -n 1 | tr -d ' ')
      jail_findtime=$(sed -n 's/^findtime = //p' "$conf" | head -n 1 | tr -d ' ')
      jail_bantime=$(sed -n 's/^bantime = //p' "$conf" | head -n 1 | tr -d ' ')
    fi
  fi
  if [ "$(_d D_FW unknown)" = "ufw-active" ] || { command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; }; then
    banaction="ufw"  # D_FW=ufw-active 为主判
  elif [ "$(_d D_FW unknown)" = "nftables" ]; then
    banaction="nftables-multiport"
  elif [ "$(_d D_FW unknown)" = "iptables" ]; then
    banaction="iptables-multiport"
  elif command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then
    banaction="nftables-multiport"  # 真有 nft 入站拒绝链才用 nft 封禁
  elif command -v iptables >/dev/null 2>&1 && LC_ALL=C iptables -S INPUT 2>/dev/null | grep -q '^-P INPUT DROP'; then
    banaction="iptables-multiport"
  elif command -v iptables >/dev/null 2>&1; then
    banaction="iptables-multiport"
  else
    # 全新机器 nft/iptables 都还没装：选 nft 并在下面把 nftables 一并
    # 装上。旧逻辑默认 iptables，但 apt 装 fail2ban 的 Recommends 给的
    # 是 nftables，jail 指向不存在的 iptables 命令，启动必失败（li 实测）。
    banaction="nftables-multiport"
  fi
  if [ "$(_d D_FAIL2BAN unknown)" = "active" ]; then
    was_active=1
    local jail_status_ok=no effective_port="" covers=yes pp
    if command -v fail2ban-client >/dev/null 2>&1 && fail2ban-client status sshd >/dev/null 2>&1; then
      jail_status_ok=yes
      # 逐动作查有效端口（默认 jail 写 port = ssh，映射为 22 再校验覆盖）
      effective_port=$(_exec_f2b_effective_ports)
    fi
    [ -n "$effective_port" ] || effective_port="$jail_port"
    if [ -z "$effective_port" ]; then
      covers=unknown
    else
      for pp in "${port_list[@]}"; do
        pp=$(printf '%s' "$pp" | tr -d ' ')
        case ",$effective_port," in *",$pp,"*) ;; *) covers=no ;; esac
      done
    fi
    # 已符合要验全：运行中 + 开机自启 + 有效参数（不只看配置文件）
    local _f2b_enabled _eff_maxretry _eff_findtime _eff_bantime _eff_ignoreip _params_ok=yes
    _f2b_enabled=$(systemctl is-enabled fail2ban 2>/dev/null | head -n1)
    _eff_maxretry=$(fail2ban-client get sshd maxretry 2>/dev/null | tr -dc '0-9')
    _eff_findtime=$(fail2ban-client get sshd findtime 2>/dev/null | tr -dc '0-9')
    _eff_bantime=$(fail2ban-client get sshd bantime 2>/dev/null | tr -dc '0-9')
    _eff_ignoreip=$(fail2ban-client get sshd ignoreip 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?|::1(/[0-9]{1,3})?' | tr '\n' ' ' | sed 's/ $//')
    if [ "$jail_ours" = "1" ]; then
      [ "$_eff_maxretry" = "5" ] && [ "$_eff_findtime" = "600" ] && [ "$_eff_bantime" = "3600" ] || _params_ok=no
    fi
    local _f2b_ba_state="unknown"
    [ "$jail_ours" = "1" ] && _f2b_ba_state=$(_exec_f2b_banaction_state "$banaction")
    if [ "$jail_status_ok" = "yes" ] && [ "$covers" = "yes" ] && [ "$_params_ok" = "yes" ] && [ "$_f2b_ba_state" != "contradicted" ] && \
       { [ "$jail_ours" != "1" ] || { [ "$jail_port" = "$port_csv" ] && [ "$jail_maxretry" = "5" ] && [ "$jail_findtime" = "600" ] && [ "$jail_bantime" = "3600" ]; }; }; then
      if [ "$_f2b_enabled" != "enabled" ] && [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
        # 在跑但没设开机自启：补上自启并验证，不冒充已符合
        systemctl enable fail2ban >/dev/null 2>&1 || true
        _f2b_enabled=$(systemctl is-enabled fail2ban 2>/dev/null | head -n1)
        if [ "$_f2b_enabled" != "enabled" ]; then
          _EXEC_STEP_STATE="unknown"
          _exec_detail "Fail2ban 在运行、盯着 SSH 端口 $port_csv，但开机自启没设上（当前 ${_f2b_enabled:-无法确认}），重启后可能不防护；手动 systemctl enable fail2ban"
          return 2
        fi
        _EXEC_STEP_STATE="success_verified"
        _exec_detail "Fail2ban 已运行且盯着 SSH 端口 $port_csv，已补上开机自启并验证（10 分钟内 5 次失败封 1 小时，白名单 ${_eff_ignoreip:-回环}）"
        _exec_hist "fail2ban" "enable-boot" "补开机自启并验证"
        return 0
      fi
      _EXEC_STEP_STATE="already_ok"
      _exec_detail "Fail2ban 已运行、开机自启，盯着 SSH 实际端口 $port_csv（10 分钟内 5 次失败封 1 小时，白名单 ${_eff_ignoreip:-回环}），保持现状"
      _exec_hist "fail2ban" "keep" "已运行且覆盖端口 $port_csv，保持现状"
      return 0
    fi
    if [ "$jail_ours" != "1" ]; then
      # 自管/来源不明的 jail：覆盖不了或查不清都不覆盖，明说不确定
      _EXEC_STEP_STATE="unknown"
      if [ "$jail_status_ok" != "yes" ]; then
        _exec_detail "Fail2ban 服务在运行，但查不到 sshd 防护状态，无法确认是否覆盖 SSH 端口 $port_csv；现有配置不是搭子写的，不覆盖，请手动 fail2ban-client status sshd 核对"
      elif [ "$covers" = "unknown" ]; then
        _exec_detail "Fail2ban 已运行且 sshd 防护存在，但无法确认它盯的端口是否覆盖 SSH 实际端口 $port_csv；现有配置不是搭子写的，不覆盖，请手动核对"
      else
        _exec_detail "Fail2ban 已运行，但 sshd 防护有效端口 $effective_port 没有覆盖 SSH 实际端口 $port_csv；现有配置不是搭子写的，不覆盖，请手动调整 jail 端口"
      fi
      _exec_hist "fail2ban" "unknown" "active 但覆盖未确认（status=$jail_status_ok effective=${effective_port:-unknown}），自管不覆盖"
      return 2
    fi
    # 搭子自己的旧 jail 覆盖不全/参数旧：走下面更新流程
  fi
  if [ "$_EXEC_STEP_CONFIRMED" != "yes" ] && ! confirm_danger "安装并启用 Fail2ban 保护 SSH（实际端口 $port_csv，10 分钟内 5 次失败封 1 小时）吗？"; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "Fail2ban 不装，跳过（跳过不算未验收）"
    return 2
  fi
  local -a f2b_pkgs=() f2b_backend="auto"
  command -v fail2ban-client >/dev/null 2>&1 || f2b_pkgs+=(fail2ban)
  # 封禁后端工具必须真在机器上：banaction 选了哪套就补哪套的包，
  # 不靠 apt Recommends 碰运气（它给的可能和 jail 写的不一致）。
  case "$banaction" in
    nftables-multiport) command -v nft >/dev/null 2>&1 || f2b_pkgs+=(nftables) ;;
    iptables-multiport) command -v iptables >/dev/null 2>&1 || f2b_pkgs+=(iptables) ;;
    ufw) command -v ufw >/dev/null 2>&1 || f2b_pkgs+=(ufw) ;;
  esac
  # backend=systemd 只在 systemd 真在跑时用（容器/无 systemd 回退 auto，
  # 否则 fail2ban 启动失败）；读 journal 需要 python3-systemd，缺才装
  if [ -d /run/systemd/system ] || [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    f2b_backend="systemd"
    if ! dpkg -s python3-systemd 2>/dev/null | grep -q '^Status: install ok installed'; then
      f2b_pkgs+=(python3-systemd)
    fi
  fi
  if [ "${#f2b_pkgs[@]}" -gt 0 ]; then
    _exec_apt_updated_fresh || step_apt_update || return 1
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l _exec_apt_run "apt-install-fail2ban" apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install --no-remove -y "${f2b_pkgs[@]}"; then
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_detail "fail2ban 依赖安装失败（${f2b_pkgs[*]}，已装上的部分保留），详情看日志 $_EXEC_APT_LOG"
      _exec_hist "fail2ban" "fail" "apt 安装失败，部分保留：${f2b_pkgs[*]}"
      return 1
    fi
    installed_now=1
    _exec_hist "fail2ban" "install" "apt-get install -y ${f2b_pkgs[*]}，日志 $_EXEC_APT_LOG"
  fi
  # 保留已有 ignoreip 白名单（用户原有配置不丢）：允许逗号分隔、
  # 主机名、行尾注释；逐 token 校验，丢弃的出声不静默清空整行。
  local f2b_ignoreip="" f2b_raw="" f2b_tok f2b_dropped=""
  # 全来源按 fail2ban 覆盖序读 ignoreip（*.conf 也算，漏读会丢白名单）
  f2b_raw=""
  local _f2bf
  for _f2bf in "$(sysroot_path /etc/fail2ban/jail.conf)" "$(sysroot_path /etc/fail2ban/jail.d)"/*.conf "$(sysroot_path /etc/fail2ban/jail.local)" "$(sysroot_path /etc/fail2ban/jail.d)"/*.local; do
    [ -f "$_f2bf" ] || continue
    local _v; _v=$(grep -E '^[[:space:]]*ignoreip[[:space:]]*=' "$_f2bf" 2>/dev/null | tail -1 | sed 's/^[^=]*=[[:space:]]*//;s/[[:space:]]*[#;].*$//')
    [ -n "$_v" ] && f2b_raw="$_v"
  done
  for f2b_tok in $(printf '%s' "$f2b_raw" | tr ',' ' '); do
    case "$f2b_tok" in
      *[!A-Za-z0-9.:/_-]*|'') f2b_dropped="$f2b_dropped $f2b_tok" ;;
      *) f2b_ignoreip="${f2b_ignoreip:+$f2b_ignoreip }$f2b_tok" ;;
    esac
  done
  if [ -n "$f2b_dropped" ]; then
    echo "提醒：原有 ignoreip 里有无法识别的项已丢弃：$f2b_dropped（其余白名单保留：${f2b_ignoreip:-回环默认}）。请核对 jail 配置。"
    _exec_hist "fail2ban" "warn" "ignoreip 丢弃无法识别项：$f2b_dropped"
  fi
  session_ip=""
  if [ -n "${SSH_CONNECTION:-}" ]; then
    session_ip=$(printf '%s' "$SSH_CONNECTION" | awk '{print $1}')
    printf '%s' "$session_ip" | grep -Eq '^[0-9a-fA-F.:]+$' || session_ip=""
  fi
  # nft/iptables 动作默认按需建链（actionstart_on_demand），没封过人时链
  # 不存在、验证无从下手；关掉按需，启动即建链，封禁与验证都落到实处。
  local banaction_line="$banaction"
  case "$banaction" in
    nftables-multiport|iptables-multiport) banaction_line="${banaction}[actionstart_on_demand=false]" ;;
  esac
  content="# vpsdazi：SSH 防护（温和档：10 分钟内 5 次失败封 1 小时，白名单见 ignoreip，动态 IP 不永久白名单）
[sshd]
enabled = true
port = $port_csv
backend = $f2b_backend
banaction = $banaction_line
maxretry = 5
findtime = 600
bantime = 3600
ignoreip = ${f2b_ignoreip:-127.0.0.1/8 ::1}
"
  if ! _exec_write_file "$conf" "fail2ban" 644 "$content"; then
    if [ "$installed_now" -eq 1 ]; then _EXEC_STEP_FAIL_CLASS="partial"; else _EXEC_STEP_FAIL_CLASS="restored"; fi
    _exec_detail "写入 Fail2ban 配置失败，没有生效。下一步：看上面输出查磁盘/权限，修好后重跑这步"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  # 已运行服务 enable --now 不会 reload 新 jail，必须显式 reload/restart 并验 status
  local _f2b_reload_ok=yes
  if [ "$was_active" -eq 1 ]; then
    systemctl enable fail2ban >/dev/null 2>&1 || true
    # 必须 restart 不能只 reload：reload 不重建 banaction，
    # actionstart_on_demand=false 的链不会出现（AWS 真机实证），
    # 后面链验证必失败并误回滚。restart 失败记下，核对不过就回滚。
    if ! systemctl restart fail2ban >/dev/null 2>&1; then
      _f2b_reload_ok=no
    fi
  else
    # 全新安装时包的 postinst 可能已把服务拉起（跑的是发行版默认
    # jail：banaction=nftables、bantime=600），enable --now 对已运行
    # 服务是空操作、新 jail 不生效，验证必失败误回滚（li 新机实测）。
    # 一律 enable + restart，确保加载的是刚写的配置。
    systemctl enable fail2ban >/dev/null 2>&1 || true
    systemctl restart fail2ban >/dev/null 2>&1 || _f2b_reload_ok=no
  fi
  # enable --now 后服务可能还在启动：探活重试约 8 秒再判定，不一次定生死
  local _f2b_try=0 _f2b_ok=no
  while [ "$_f2b_try" -lt 8 ]; do
    if [ "$(systemctl is-active fail2ban 2>/dev/null)" = "active" ] && fail2ban-client status sshd >/dev/null 2>&1; then _f2b_ok=yes; break; fi
    _f2b_try=$((_f2b_try + 1)); sleep 1
  done
  # 有效参数核对：进程活着不算，新配置真生效才算
  if [ "$_f2b_ok" = "yes" ]; then
    local _v_port _v_maxretry _vp
    _v_port=$(_exec_f2b_effective_ports)
    _v_maxretry=$(fail2ban-client get sshd maxretry 2>/dev/null | tr -dc '0-9')
    for _vp in "${port_list[@]}"; do
      _vp=$(printf '%s' "$_vp" | tr -d ' ')
      case ",$_v_port," in *",$_vp,"*) ;; *) _f2b_ok=no ;; esac
    done
    [ "$_v_maxretry" = "5" ] || _f2b_ok=no
    [ "$_f2b_reload_ok" = "yes" ] || _f2b_ok=no
  fi
  local _f2b_ba_state2="unknown"
  if [ "$_f2b_ok" = "yes" ]; then
    _f2b_ba_state2=$(_exec_f2b_banaction_state "$banaction")
    if [ "$_f2b_ba_state2" = "contradicted" ]; then
      echo "Fail2ban 封禁动作（banaction=$banaction）实际验证没过：进程加载的动作或底层防火墙链对不上，封禁落不了地，正在还原配置。"
      _f2b_ok=no
    fi
  fi
  if [ "$_f2b_ok" != "yes" ]; then
    _exec_restore_file "$conf" "$backup" "fail2ban"
    local _f2b_restore_svc=no
    if [ "$was_active" -eq 0 ]; then
      systemctl stop fail2ban >/dev/null 2>&1 || true
      [ "$(systemctl is-active fail2ban 2>/dev/null)" != "active" ] && _f2b_restore_svc=yes
    else
      systemctl restart fail2ban >/dev/null 2>&1 || true
      local _rt=0
      while [ "$_rt" -lt 8 ]; do
        if [ "$(systemctl is-active fail2ban 2>/dev/null)" = "active" ] && fail2ban-client status sshd >/dev/null 2>&1; then _f2b_restore_svc=yes; break; fi
        _rt=$((_rt + 1)); sleep 1
      done
    fi
    if [ "$_EXEC_RESTORE_VERIFIED" != "yes" ] || [ "$_f2b_restore_svc" != "yes" ]; then
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
    elif [ "$installed_now" -eq 1 ]; then
      _EXEC_STEP_FAIL_CLASS="partial"
    else
      _EXEC_STEP_FAIL_CLASS="restored"
    fi
    _exec_detail "Fail2ban 没能启动或验证没过，配置已还原（已装上的软件包保留）。下一步：journalctl -u fail2ban -n 50 看原因，修好后重跑这步选安装"
    _exec_hist "fail2ban" "rollback" "启动或 status 验证失败，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  local _f2b_enabled2="enabled"
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    if [ "$(systemctl is-enabled fail2ban 2>/dev/null | head -n1)" != "enabled" ]; then
      systemctl enable fail2ban >/dev/null 2>&1 || true
    fi
    _f2b_enabled2=$(systemctl is-enabled fail2ban 2>/dev/null | head -n1)
  fi
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_FAIL2BAN="active"
  if [ "$_f2b_ba_state2" = "verified" ] && [ "$_f2b_enabled2" = "enabled" ]; then
    _EXEC_STEP_STATE="success_verified"
  else
    _EXEC_STEP_STATE="unknown"
  fi
  _exec_hist "fail2ban" "enable" "sshd jail 实际端口 $port_csv，backend=$f2b_backend，banaction=$banaction（实际验证：$_f2b_ba_state2），maxretry=5 findtime=600 bantime=3600，白名单=${f2b_ignoreip:-127.0.0.1/8 ::1}"
  if [ -n "$session_ip" ]; then
    _exec_detail "Fail2ban 已启用：盯 SSH 实际端口 $port_csv，10 分钟内 5 次失败封 1 小时，封禁动作 $banaction 实际验证：$(_exec_zh "$_f2b_ba_state2")；当前会话 IP $session_ip 不写进永久白名单（动态 IP 变了会留后门），白名单 ${f2b_ignoreip:-127.0.0.1/8 ::1}"
  else
    _exec_detail "Fail2ban 已启用（开机自启：$(_exec_zh "$_f2b_enabled2")）：盯 SSH 实际端口 $port_csv，10 分钟内 5 次失败封 1 小时，封禁动作 $banaction 实际验证：$(_exec_zh "$_f2b_ba_state2")，白名单 ${f2b_ignoreip:-127.0.0.1/8 ::1}（查看 fail2ban-client status sshd / get sshd actions）"
  fi
  return 0
}

# ---------- 一条龙编排（七模块极简） ----------
# 先一屏方案表：七模块逐项 [n/9] 当前 / 建议 / 用途。
# 再逐子项顺序执行，提示标所属模块 [n/9]（BBR 直接开不询问，
# tcpfit 选了才运行原代码，SSH 回车不改、y 随机高位可自选）。
# 结束 [7/9] 验收结果单停住等回车。跳过是用户选择，不算未验收、不算需要处理。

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
      case "$state" in success_verified|already_ok|unknown|skipped|keep|unsupported|partial) ;; *) state="unknown" ;; esac
      ;;
    2)
      state="${_EXEC_STEP_STATE:-skipped}"
      case "$state" in skipped|blocked|already_ok|unknown|keep|unsupported|partial) ;; *) state="skipped" ;; esac
      ;;
    *)
      class="${_EXEC_STEP_FAIL_CLASS:-unconfirmed}"
      case "$key" in apt-all|apt-base|apt-upgrade) [ -z "$_EXEC_STEP_FAIL_CLASS" ] && class="partial" ;; esac
      _EXEC_LAST_FAIL_CLASS="$class"
      case "$class" in
        restored) state="failed_restored" ;;
        partial) state="partial" ;;
        *) state="unknown" ;;
      esac
      _EXEC_ANY_FAIL=1
      ;;
  esac
  [ "$rc" -ne 1 ] && _EXEC_LAST_FAIL_CLASS=""
  # 无法确认/被拦截不是完成：结论屏说需要处理，退出码也必须非 0，
  # 不能让脚本化调用误判成功（用户主动跳过 skipped 不算）。
  case "$state" in unknown|blocked|partial|failed_restored|failed_partial) _EXEC_ANY_FAIL=1 ;; esac
  _EXEC_LAST_STATE="$state"
  _exec_record_result "$name" "$state" "$key" "$planned" "$_EXEC_STEP_DETAIL"
  if [ -n "$_EXEC_IN_ONECLICK" ]; then
    _exec_print_result "$(_exec_state_label "$state")" "$_EXEC_STEP_DETAIL" "$state"
  fi
  return $rc
}

# 结果判定：跳过（用户选 n / 可选项不做）算完成，不算未验收；
# 不适用（容器/内核不支持/tcpfit 接管）算完成；拦截需处理；证据不足无法判断
_exec_result_disposition() { # key state planned
  case "$2" in
    success_verified|already_ok|skipped|keep|unsupported) echo complete ;;
    blocked)
      case "$1" in
        bbr|swap) echo complete ;;
        *) echo needs_user ;;
      esac
      ;;
    partial|failed_restored|failed_partial) echo needs_user ;;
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

# 新顺序九步：1软件源 2时区 3日志 4性能 5自动安全更新
# 6密钥关密码 7 UFW 8 SSH端口 9 Fail2ban。
# 依赖：关密码在前，改端口第二连接用密钥证据；UFW 放行当前 SSH 端口；
# 改端口双监听新旧都放行、关旧删旧放行；Fail2ban 最后按最终端口装/更新。
_exec_step_title() {
  case "$1" in
    1) echo '更新软件源与组件';; 2) echo '校正上海时间同步';;
    3) echo '限制日志防撑爆盘';; 4) echo '内存网络性能优化';;
    5) echo '自动安全更新';; 6) echo '密钥登录关闭密码';;
    7) echo '配置防火墙保安全';; 8) echo '登录端口安全设置';;
    9) echo '防爆破守护登录口';;
  esac
}
_exec_step_purpose() {
  case "$1" in
    1) echo '刷新软件索引，补齐常用命令和安全补丁' ;;
    2) echo '时区对上、时钟走准，日志和证书不出错' ;;
    3) echo '给系统日志设上限，避免占满磁盘；已超限时可选清理到上限内' ;;
    4) echo '内存不够时有缓冲，网络更稳；确认调优时顺带提高同时打开文件数上限' ;;
    5) echo '系统每天自己安装安全补丁，不自动重启、不删旧内核' ;;
    6) echo '用钥匙文件登录代替密码，猜密码的爆破直接失效' ;;
    7) echo '分清云安全组/UFW/Fail2ban 三层，只保留必要的网络入口' ;;
    8) echo '可选改 SSH 端口减少扫描骚扰，不改也安全' ;;
    9) echo '有人反复试登录时自动封他一段时间' ;;
  esac
}
_exec_step_risk() {
  case "$1" in
    1) echo '升级可能重启服务；已有业务时默认只补缺失、不整体升级' ;;
    2) echo '改时区会影响定时任务的执行时刻，改完请核对 cron/timer' ;;
    3) echo '只设上限不删历史；上限太小会少留排障日志' ;;
    4) echo 'tcpfit 会改网络参数，一键调优测速耗流量；已有业务默认保持' ;;
    5) echo '后台偶尔占用软件包管理几分钟，装包时可能要等' ;;
    6) echo '私钥丢了要靠云控制台救援；验证新终端能登录才关密码' ;;
    7) echo '放行清单漏了业务端口会断业务；先放行 SSH 并带安全网验证' ;;
    8) echo '要记好新端口，云安全组也要放行；第二终端只验一次，验证后默认关旧 22' ;;
    9) echo '封错会把自己挡在门外一段时间；只盯最终 SSH 端口' ;;
  esac
}
# 每步现状一句话（方案屏与逐项提示共用，动态读当前 D_*）
_exec_step_current() {
  case "$1" in
    1)
      _exec_check_base_packages >/dev/null 2>&1
      if [ "$_EXEC_PKG_CHECK" != "ok" ]; then
        echo "系统 $(_d D_OS_PRETTY 未知)，无法确认基础包缺失"
      elif [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ]; then
        echo "系统 $(_d D_OS_PRETTY 未知)，极简基础包齐全$([ "$(_d D_HOSTNAME_IN_HOSTS unknown)" = "no" ] && echo "，主机名 $(_d D_HOSTNAME 未知) 没绑定回环")$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '，有已有业务')"
      else
        echo "系统 $(_d D_OS_PRETTY 未知)，极简基础包缺：${_EXEC_MISSING_PKGS[*]}$([ "$(_d D_HOSTNAME_IN_HOSTS unknown)" = "no" ] && echo "，主机名没绑定回环")$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '，有已有业务')"
      fi
      ;;
    2) echo "时区 $(_exec_val "$(_d D_TIMEZONE unknown)")，时间同步 $(case "$(_d D_TIMESYNC unknown)" in yes) echo 已同步 ;; no) echo 未同步 ;; *) echo 无法确认 ;; esac)" ;;
    3) echo "日志上限 $(_exec_zh "$(_d D_JOURNAL_LIMIT unknown)")，当前约 $(_exec_val "$(_d D_JOURNAL_MB unknown)") MB，磁盘 $(_exec_val "$(_d D_DISK_TOTAL unknown)")（可用约 $(_exec_val "$(_d D_DISK_FREE_GB unknown)") GB）" ;;
    4) if [ "$(_d D_TCPFIT_MANAGED no)" = yes ] && [ "$(_d D_BBR unknown)" != bbr ]; then
         echo "Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB，已由 tcpfit 调优（当前算法 $(_exec_val "$(_d D_BBR unknown)")，非 BBR）"
       else
         echo "Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB$([ "$(_d D_ZRAM no)" = "yes" ] && echo '（含 ZRAM）')，BBR $(_exec_accel_zh "$(_d D_BBR unknown)")$([ "$(_d D_TCPFIT_MANAGED no)" = "yes" ] && echo '，已由 tcpfit 调优')"
       fi ;;
    5)
      _exec_unattended_effective
      case "$_EXEC_UU_PERIODIC" in
        on) echo "周期更新已开启（有效值），安全锁 $([ "$_EXEC_UU_LOCKS" = ok ] && echo 正确 || echo 待核对)" ;;
        off) echo "周期更新没开启（有效值关着，配置文件在不在不算）" ;;
        *) echo "周期更新状态无法确认（读不到有效值）" ;;
      esac ;;
    6) echo "SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")，密码登录 $(case "$(_d D_SSH_PASSWORD unknown)" in yes) echo 开着 ;; no) echo 已关闭 ;; *) echo 无法确认 ;; esac)" ;;
    7)
      if [ "$(_d D_FW unknown)" = "ufw-active" ]; then
        echo "防火墙已开（$(_exec_val "$(_d D_FW_RULES unknown)") 条规则），SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")"
      elif command -v ufw >/dev/null 2>&1; then
        echo "防火墙未启用（UFW 已装、没开），SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '，这台机器已有业务')"
      else
        echo "防火墙未启用（UFW 未安装，启用时自动装），SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '，这台机器已有业务')"
      fi
      ;;
    8) echo "SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")，密码登录 $(case "$(_d D_SSH_PASSWORD unknown)" in yes) echo 开着 ;; no) echo 已关闭 ;; *) echo 无法确认 ;; esac)$([ "$(_d D_NAT_STATE unknown)" = "present" ] && echo '，有 NAT 转发，改端口要同步商家面板')" ;;
    9) echo "Fail2ban $(_exec_zh "$(_d D_FAIL2BAN unknown)")，SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")" ;;
  esac
}
# 兼容旧名
_exec_module_of_step() { echo "$1"; }
_exec_module_title() { _exec_step_title "$1"; }
_exec_module_purpose() { _exec_step_purpose "$1"; }

_exec_print_line() {
  if declare -F ui_wrap_text >/dev/null; then ui_wrap_text "$1" "${2:-0}"; else printf '%*s%s\n' "${2:-0}" '' "$1"; fi
}
_exec_print_plan() {
  if declare -F ui_title >/dev/null; then ui_title 'VPS新开机一条龙优化 · 本机方案'; else echo '一条龙方案（9 步）'; fi
  _exec_print_dim "$(_d D_OS_PRETTY 未知系统) · $(_d D_CPU '?') 核 / $(_d D_MEM_MB '?') MB" 2
  echo ''
  local _n
  for _n in 1 2 3 4 5 6 7 8 9; do
    _exec_print_title "$_n. $(_exec_step_title "$_n")" 2
    _exec_print_dim "$(_exec_step_current "$_n")" 5
  done
  echo ''
  _exec_print_dim "目标：时区 Asia/Shanghai 并同步时钟；防火墙按你选的放行清单启用（新机默认 SSH+80/443，有业务默认保留全部已开端口）；已符合的步保留现状。" 2
  local _pct
  _pct=$(_d D_DISK_USED_PCT unknown)
  case "$_pct" in ''|*[!0-9]*) ;; *) [ "$_pct" -ge 85 ] && _exec_print_danger "注意：磁盘已用 ${_pct}%，先清理或扩容再升级。" 2 ;; esac
  _pct=$(_d D_INODE_USED_PCT unknown)
  case "$_pct" in ''|*[!0-9]*) ;; *) [ "$_pct" -ge 85 ] && _exec_print_danger "注意：inode 已用 ${_pct}%，小文件可能写不进去。" 2 ;; esac
  if [ "${D_PROTECT_MODE:-unknown}" = yes ]; then
    _exec_print_notice "注意：这台机器已有业务（$(_exec_protect_reasons_zh "$(_d D_PROTECT_REASONS unknown)")），谨慎修改。每步按风险单独推荐：低风险步照常建议，高风险步默认谨慎，都由你选。" 2
  elif [ "${D_PROTECT_MODE:-unknown}" = unknown ]; then
    _exec_print_notice "注意：业务证据不完整，无法确认是空机器。每步按风险单独推荐，高风险步默认谨慎，都由你选。" 2
  fi
  case "$(_d D_DOCKER_PUBLISHED unknown)" in ''|none|unknown) ;; *) _exec_print_notice "Docker 已发布端口可能绕过 UFW 常规规则，启用防火墙前逐个确认。" 2 ;; esac
  [ "$(_d D_SSH_PORTS unknown)" = unknown ] && _exec_print_danger "SSH 实际端口无法确认：不猜端口，相关变更暂停。" 2
  echo ''
}
# 逐屏统一呈现：现状/作用/建议/风险分开行，数字选项分行，
# [1] 永远是推荐项（回车选它），EOF 选安全项（保持/跳过）不误执行。
_EXEC_CHOICE=1
_EXEC_ANSWER=""
_exec_print_step_header() { # n [建议文案]
  echo ''
  if declare -F ui_section >/dev/null; then ui_section "[$1/9] $(_exec_step_title "$1")"; else echo "[$1/9] $(_exec_step_title "$1")"; fi
  _exec_print_labeled "现状：" "$(_exec_step_current "$1")"
  echo ''
  _exec_print_labeled "作用：" "$(_exec_step_purpose "$1")"
  echo ''
  if [ -n "${2:-}" ]; then
    _exec_print_labeled "建议：" "$2"
    echo ''
  fi
  _exec_print_labeled "风险：" "$(_exec_step_risk "$1")"
}
# _exec_choose n 建议 安全选项序号 选项1 选项2 [选项3...]
_exec_choose() {
  local n="$1" rec="$2" safe="$3"; shift 3
  _exec_print_step_header "$n" "$rec"
  echo ''
  local i=1 opt ans
  for opt in "$@"; do
    if [ "$i" -eq 1 ]; then _exec_print_option "$i" "$opt（推荐，回车选它）" recommended
    else _exec_print_option "$i" "$opt"; fi
    i=$((i + 1))
  done
  while true; do
    if declare -F ui_prompt >/dev/null; then ui_prompt "  请选择 [1-$#]："; else printf '  请选择 [1-%s]：' "$#"; fi
    if ! _exec_read_line; then _EXEC_CHOICE="$safe"; echo "（已取消，按保持现状处理）"; return 0; fi
    ans="$_EXEC_READ_ANS"
    case "$ans" in
      '') _EXEC_CHOICE=1; return 0 ;;
      *[!0-9]*) echo "  没看懂「$ans」：输入选项数字，或回车选推荐。" ;;
      *)
        if [ "$ans" -ge 1 ] && [ "$ans" -le "$#" ]; then _EXEC_CHOICE="$ans"; return 0; fi
        echo "  没有 [$ans] 这个选项：输入 1-$#，或回车选推荐。" ;;
    esac
  done
}
_exec_step_prompt() { # 兼容旧调用：只打印屏头与文案读一行
  _exec_print_step_header "$1"
  _exec_print_line "$2" 2
  if declare -F ui_prompt >/dev/null; then ui_prompt "  请选择："; fi
  IFS= read -r _EXEC_ANSWER || _EXEC_ANSWER="n"
}
# 已符合但用户选保持：记 keep（保持现状），与已符合本身分开
_exec_keep_record() { # n title key detail
  _EXEC_STEP_DETAIL="$4"
  _exec_record_result "$2" "keep" "$3" "apply" "$4"
  _exec_print_result "保持现状" "$4" keep
  _EXEC_LAST_STATE="keep"
}
_exec_blocked_record() { # n title key detail
  _EXEC_STEP_DETAIL="$4"
  _exec_record_result "$2" "blocked" "$3" "apply" "$4"
  _exec_print_result "安全阻断" "$4" blocked
  _EXEC_LAST_STATE="blocked"
}
_exec_already_record() { # n title key detail
  _EXEC_STEP_DETAIL="$4"
  _exec_record_result "$2" "already_ok" "$3" "apply" "$4"
  _exec_print_result "已符合" "$4" already_ok
  _EXEC_LAST_STATE="already_ok"
}
# 已有业务(yes)与证据不完整(unknown)：只影响每步推荐方向，不一刀切跳过。
_exec_is_business() {
  case "${D_PROTECT_MODE:-unknown}" in yes|unknown) return 0 ;; *) return 1 ;; esac
}

# B：nofile 上限并入模块5（性能步顺带，连接数上限属性能兜底）。
# 稳妥档 65535：远高于默认 1024、足够面板/代理/网站并发，又不像百万级
# 那样让失控进程吃光内存。已有更高值不降低；容器由宿主机管，跳过。
_EXEC_NOFILE_NOTE=""
_EXEC_NOFILE_PAM=0
_EXEC_NOFILE_SYSD=0
# 只读当前文件数上限（PAM limits 与 systemd 分开），不写任何文件
_exec_nofile_read() {
  _EXEC_NOFILE_PAM=0; _EXEC_NOFILE_SYSD=0
  local pam=0 sysd=0 v f
  for f in "$(sysroot_path /etc/security/limits.conf)" "$(sysroot_path /etc/security/limits.d)"/*.conf; do
    [ -f "$f" ] || continue
    v=$(awk '$2=="hard" && $3=="nofile" && $4 ~ /^[0-9]+$/ {if($4>m)m=$4} END{print m+0}' "$f" 2>/dev/null)
    [ "${v:-0}" -gt "$pam" ] 2>/dev/null && pam="$v"
    # unlimited/infinity 是最高档，绝不能当 0 去写 65535 把它降低
    grep -Eq '^[[:space:]]*[^#].*[[:space:]]hard[[:space:]]+nofile[[:space:]]+(unlimited|infinity)' "$f" 2>/dev/null && pam=999999999
  done
  for f in "$(sysroot_path /etc/systemd/system.conf)" "$(sysroot_path /etc/systemd/system.conf.d)"/*.conf; do
    [ -f "$f" ] || continue
    if sed -n 's/^[[:space:]]*DefaultLimitNOFILE=//p' "$f" | tail -n1 | grep -qiE 'infinity|unlimited'; then sysd=999999999; continue; fi
    v=$(sed -n 's/^[[:space:]]*DefaultLimitNOFILE=//p' "$f" | tail -n1 | cut -d: -f1 | tr -dc '0-9')
    [ "${v:-0}" -gt "$sysd" ] 2>/dev/null && sysd="$v"
  done
  _EXEC_NOFILE_PAM="$pam"; _EXEC_NOFILE_SYSD="$sysd"
}
# 已符合分支只报告不修改：无确认时不偷改全局文件数上限。
_exec_nofile_report_only() {
  if _exec_is_container; then
    _EXEC_NOFILE_NOTE="同时打开文件数上限由宿主机管理，这步没有顺带修改"
    return 0
  fi
  _exec_nofile_read
  if [ "$_EXEC_NOFILE_PAM" -ge 65535 ] && [ "$_EXEC_NOFILE_SYSD" -ge 65535 ]; then
    _EXEC_NOFILE_NOTE="文件数上限已够用（≥65535），保持现状，这步没有顺带修改"
  else
    _EXEC_NOFILE_NOTE="同时打开文件数上限还偏低，这步已符合、没有顺带修改"
  fi
}
_exec_nofile_apply() {
  _EXEC_NOFILE_NOTE=""
  if _exec_is_container; then
    _EXEC_NOFILE_NOTE="同时打开文件数上限由宿主机管理，跳过"
    return 0
  fi
  # 分别判断 PAM(limits) 与 systemd：已有更高不降；systemd 写 65535:524288（软:硬）
  _exec_nofile_read
  local pam="$_EXEC_NOFILE_PAM" sysd="$_EXEC_NOFILE_SYSD"
  local wrote="" failed=""
  if [ "$pam" -lt 65535 ]; then
    if _exec_write_file "$(sysroot_path /etc/security/limits.d/99-vpsdazi-nofile.conf)" "nofile" 644 "# vpsdazi：文件打开数上限（新登录会话生效）
* soft nofile 65535
* hard nofile 524288
root soft nofile 65535
root hard nofile 524288
"; then wrote="PAM 65535:524288"; else failed="登录会话上限"; fi
  fi
  if [ "$sysd" -lt 65535 ]; then
    if _exec_write_file "$(sysroot_path /etc/systemd/system.conf.d/99-vpsdazi-nofile.conf)" "nofile" 644 "# vpsdazi：systemd 服务文件打开数上限（重启或 daemon-reexec 后生效）
[Manager]
DefaultLimitNOFILE=65535:524288
"; then wrote="${wrote:+$wrote + }systemd 65535:524288"; else failed="${failed:+$failed、}服务上限"; fi
  fi
  if [ -n "$failed" ]; then
    _EXEC_NOFILE_NOTE="同时打开文件数上限：$failed 写入失败，没有生效${wrote:+（已写好 $wrote）}，请检查磁盘/权限"
    _exec_hist "nofile" "fail" "$failed 写入失败"
    return 1
  fi
  if [ -z "$wrote" ]; then
    _EXEC_NOFILE_NOTE="文件数上限已够用（≥65535），保持现状"
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl daemon-reexec >/dev/null 2>&1 || { _exec_hist "nofile" "warn" "daemon-reexec 失败仅提示，重启后生效"; }
  fi
  _EXEC_NOFILE_NOTE="同时打开文件数上限已设为 65535（新登录/新服务生效，已有更高不降低）"
  _exec_hist "nofile" "set" "$wrote"
}

# F：unattended-upgrades 可选默认关。是否已开只看 apt-config dump 的
# 有效值，不看某个文件存在不存在：20auto-upgrades 写着 "0" 是关着，
# 文件在不等于开着。用户选开才写搭子 drop-in 真开启周期更新，沿用
# 现有软件源策略（不手写来源清单、不覆盖原有文件），锁不自动重启、
# 不自动删旧内核，写后回读有效值并验证两个 apt timer 都在跑。
_EXEC_UU_PERIODIC="unknown"
_EXEC_UU_LOCKS="unknown"
_exec_unattended_effective() {
  _EXEC_UU_PERIODIC="unknown"; _EXEC_UU_LOCKS="unknown"
  command -v apt-config >/dev/null 2>&1 || return 1
  local dump upd="" uu="" reboot="" rmk=""
  dump=$(apt-config dump 2>/dev/null) || return 1
  upd=$(printf '%s\n' "$dump" | sed -n 's/^APT::Periodic::Update-Package-Lists "\([^"]*\)";/\1/p' | tail -n1)
  uu=$(printf '%s\n' "$dump" | sed -n 's/^APT::Periodic::Unattended-Upgrade "\([^"]*\)";/\1/p' | tail -n1)
  reboot=$(printf '%s\n' "$dump" | sed -n 's/^Unattended-Upgrade::Automatic-Reboot "\([^"]*\)";/\1/p' | tail -n1)
  rmk=$(printf '%s\n' "$dump" | sed -n 's/^Unattended-Upgrade::Remove-Unused-Kernel-Packages "\([^"]*\)";/\1/p' | tail -n1)
  # dump 成功但键缺失 = 没有配置开启它，按关着算（证据成立，不是猜）
  if _exec_is_number "$upd" && [ "$upd" -ge 1 ] && _exec_is_number "$uu" && [ "$uu" -ge 1 ]; then
    _EXEC_UU_PERIODIC="on"
  else
    _EXEC_UU_PERIODIC="off"
  fi
  case "$(printf '%s' "$reboot" | tr '[:upper:]' '[:lower:]')" in
    false|no|0)
      case "$(printf '%s' "$rmk" | tr '[:upper:]' '[:lower:]')" in
        false|no|0) _EXEC_UU_LOCKS="ok" ;;
        *) _EXEC_UU_LOCKS="not-ok" ;;
      esac ;;
    *) _EXEC_UU_LOCKS="not-ok" ;;
  esac
  return 0
}
_exec_unattended_timers_active() {
  [ "$(systemctl is-active apt-daily.timer 2>/dev/null | head -n1)" = "active" ] && \
  [ "$(systemctl is-active apt-daily-upgrade.timer 2>/dev/null | head -n1)" = "active" ] && \
  [ "$(systemctl is-enabled apt-daily.timer 2>/dev/null | head -n1)" = "enabled" ] && \
  [ "$(systemctl is-enabled apt-daily-upgrade.timer 2>/dev/null | head -n1)" = "enabled" ]
}
step_unattended_optional() {
  if [ ! -d /run/systemd/system ] && [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    _EXEC_STEP_STATE="unsupported"; _exec_detail "非 systemd 环境，自动安全更新定时器暂不支持（不算失败）"; return 2
  fi
  local conf52
  conf52=$(sysroot_path /etc/apt/apt.conf.d/52vpsdazi-unattended.conf)
  _exec_unattended_effective
  if [ "${_EXEC_FORCE_RECONFIG:-}" != "yes" ] && [ "$_EXEC_UU_PERIODIC" = "on" ] && [ "$_EXEC_UU_LOCKS" = "ok" ] && \
     command -v unattended-upgrade >/dev/null 2>&1 && _exec_unattended_timers_active; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "自动安全更新已经开启（有效值核对：周期更新开着、不自动重启、不删旧内核，两个定时器都在跑），保持现状"
    return 0
  fi
  if ! command -v unattended-upgrade >/dev/null 2>&1; then
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l _exec_apt_run "apt-install-unattended" apt-get -o DPkg::Lock::Timeout=60 install -y unattended-upgrades; then
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_detail "unattended-upgrades 安装失败，未开启自动更新（不影响其他项），详情看日志 $_EXEC_APT_LOG"
      return 1
    fi
  fi
  # 只写搭子自己的 drop-in：原有 20/50 等文件一字不改，软件源策略沿用现有
  if ! _exec_write_file "$conf52" "unattended" 644 '// vpsdazi：开启周期安全更新，沿用现有软件源策略，只锁不自动重启、不自动删旧内核
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
'; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "自动安全更新配置写入失败，未开启"
    return 1
  fi
  if ! systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "自动安全更新配置已写，但启用 apt-daily/apt-daily-upgrade 定时器失败，可能不按时跑；手动 systemctl enable --now apt-daily.timer apt-daily-upgrade.timer"
    _exec_hist "unattended" "fail" "timer enable 失败"
    return 1
  fi
  _exec_unattended_effective
  if [ "$_EXEC_UU_PERIODIC" = "unknown" ]; then
    _EXEC_STEP_STATE="unknown"
    _exec_detail "自动安全更新配置已写，但读不到 apt 有效值（apt-config 不可用），无法确认真开启，请 apt-config dump 核对 Periodic 两项"
    _exec_hist "unattended" "unknown" "apt-config 有效值读不到"
    return 0
  fi
  if [ "$_EXEC_UU_PERIODIC" != "on" ] || [ "$_EXEC_UU_LOCKS" != "ok" ]; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "自动安全更新没真开启：写完后有效值仍不对（周期更新 $_EXEC_UU_PERIODIC、安全锁 $_EXEC_UU_LOCKS），多半有排在后面的 apt 配置把它覆盖了；apt-config dump 看 Periodic 与 Automatic-Reboot 两项"
    _exec_hist "unattended" "fail" "有效值未开启 periodic=$_EXEC_UU_PERIODIC locks=$_EXEC_UU_LOCKS"
    return 1
  fi
  if _exec_unattended_timers_active; then
    _EXEC_STEP_STATE="success_verified"
    _exec_detail "自动安全更新已开启：每天检查并安装安全补丁（沿用现有软件源策略），不自动重启、不删旧内核；后台偶尔短暂占用软件包管理属正常；apt-daily 与 apt-daily-upgrade 定时器都已验证运行中且开机自启"
    _exec_hist "unattended" "enable" "periodic=$_EXEC_UU_PERIODIC locks=$_EXEC_UU_LOCKS timers=active+enabled"
    return 0
  fi
  # timer inactive 是真问题不是待确认：配置生效但不会按时跑，部分完成
  _EXEC_STEP_FAIL_CLASS="partial"
  _exec_detail "自动安全更新配置已生效，但 timer 没都跑起来（apt-daily.timer $(systemctl is-active apt-daily.timer 2>/dev/null | head -n1)/$(systemctl is-enabled apt-daily.timer 2>/dev/null | head -n1)，apt-daily-upgrade.timer $(systemctl is-active apt-daily-upgrade.timer 2>/dev/null | head -n1)/$(systemctl is-enabled apt-daily-upgrade.timer 2>/dev/null | head -n1)），不会按时更新。下一步：systemctl enable --now apt-daily.timer apt-daily-upgrade.timer 后 systemctl status apt-daily-upgrade.timer 核对"
  _exec_hist "unattended" "fail" "timer 未 active/enabled，部分完成"
  return 1
}

# 密钥目录内部文件拒软链接：任一是软链接就拒绝（防私钥写穿/属主改穿）。
_exec_key_dir_refuse_symlinks() { # $1=key_dir
  local f
  for f in "$1" "$1/id_ed25519" "$1/id_ed25519.pub" "$1/说明.txt"; do
    if [ -L "$f" ]; then
      echo "拒绝：$f 是软链接，密钥目录内部不允许软链接，密码登录保持原样。" >&2
      return 1
    fi
  done
  return 0
}
# E：可选加固「公钥登录关闭密码」。默认跳过由编排层保证；进入后
# 先加公钥（粘贴或生成）-> 第二终端验证 -> 单独确认才关密码。
step_ssh_key_optional() {
  local choice key_dir pub ip port ans
  local _ak _akn=0
  _EXEC_KEY_PREVERIFIED=""
  _ak=$(_exec_authorized_keys)
  # grep -c 无匹配时打印 0 且退出 1：失败分支不能再打印一个 0，
  # 否则拼出两行 0，整数比较报错刷屏（li 实测）。
  [ -f "$_ak" ] && _akn=$(grep -cE '^(ssh-|ecdsa-|sk-)' "$_ak" 2>/dev/null || true)
  case "${_akn:-}" in ''|*[!0-9]*) _akn=0 ;; esac
  local _key_default=1
  if [ "${_akn:-0}" -gt 0 ]; then
    # 已有公钥时回车默认验证已有密钥，绝不默认再生成一把塞进
    # authorized_keys（多一把没人管的钥匙是风险不是方便）。
    _key_default=3
    _exec_print_dim "这台机器上已经有 $_akn 把公钥。回车直接验证已有密钥能登录，不生成新的。" 2
    echo ""
  fi
  if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
    _exec_print_dim "密码登录已经关闭，这一步只是重新验证/补一把密钥，不会再关一次密码。" 2
    echo ""
  fi
  _exec_print_dim "密钥登录是什么：一把钥匙文件代替密码，别人猜不到、爆破不了，比密码登录更安全。" 2
  echo ""
  if [ "${_akn:-0}" -gt 0 ]; then
    _exec_print_option 3 "已有公钥，直接验证登录（推荐，回车选它）" recommended
    _exec_print_option 1 "自动生成新密钥：搭子生成好，你把私钥下载到自己电脑，以后登录带上这个文件；Windows/Mac/Linux 都能用（ed25519 格式）"
  else
    _exec_print_option 1 "自动生成新密钥（推荐，回车选它）：搭子生成好，你把私钥下载到自己电脑，以后登录带上这个文件；Windows/Mac/Linux 都能用（ed25519 格式）" recommended
  fi
  _exec_print_option 2 "粘贴你已有的公钥：私钥只在你自己电脑上，不经过服务器"
  echo ""
  while true; do
    if [ "$_key_default" = "3" ]; then
      printf '请选择 [回车=3 验证已有密钥]：'
    else
      printf '请选择 [回车=1 自动生成]：'
    fi
    _exec_read_line || return 2
    choice="$_EXEC_READ_ANS"
    case "${choice:-$_key_default}" in
      1|2) break ;;
      3) [ "${_akn:-0}" -gt 0 ] && break; echo "没有已有公钥，选 1 生成或 2 粘贴。" ;;
      *) echo "没看懂「$choice」：回车选推荐项，或输入上面选项的数字。" ;;
    esac
  done
  case "${choice:-$_key_default}" in
    2)
      step_ssh_pubkey; local rc=$?
      if [ "$rc" -ne 0 ] || [ "$_EXEC_STEP_STATE" != "success_verified" ]; then
        _EXEC_STEP_STATE="skipped"
        _exec_detail "公钥未验证能登录，密码登录保持原样，没有关闭"
        return 2
      fi
      _EXEC_KEY_PREVERIFIED="yes"
      ;;
    3)
      _exec_ssh_snapshot_peers "$(_exec_ssh_ports_known)"
      _exec_ssh_login_guide "$(_exec_ssh_ports_known)" key
      printf '第二终端用已有密钥登录成功请输入 1（回车=未验证，不关密码）：'
      IFS= read -r ans || ans=""
      if { [ "$ans" != "1" ] && [ "$ans" != "verified" ]; } || [ "$(_exec_ssh_second_conn_evidence "$(_exec_ssh_ports_known)" publickey "$(_exec_target_user)")" != "yes" ]; then
        _EXEC_STEP_STATE="skipped"
        _exec_detail "已有密钥登录未验证通过，密码登录保持原样，没有关闭"
        return 2
      fi
      _EXEC_KEY_PREVERIFIED="yes"
      ;;
    1)
      local _kdate _khome _kuser _kdir_logical _khome_sys
      _kdate=$(TZ=Asia/Shanghai date '+%Y%m%d')
      _kuser=$(_exec_target_user); _khome=$(_exec_target_home)
      _khome_sys=$(sysroot_path "$_khome")
      mkdir -p "$_khome_sys" 2>/dev/null || { _exec_detail "家目录 $_khome 不存在或建不了，密码登录保持原样"; return 1; }
      # 随机后缀新目录、永不复用旧目录：旧目录可能被预置软链接或
      # 残留旧私钥，复用等于把新私钥写进别人能猜到的路径。
      key_dir=$(mktemp -d "$_khome_sys/vpsdazi-key-$_kdate-XXXXXX") || { _exec_detail "建密钥目录失败，密码登录保持原样"; return 1; }
      _kdir_logical="$_khome/$(basename "$key_dir")"
      chmod 700 "$key_dir" 2>/dev/null || { _exec_detail "密钥目录权限设置失败，密码登录保持原样"; return 1; }
      _exec_key_dir_refuse_symlinks "$key_dir" || { _exec_detail "密钥目录内部有软链接，拒绝使用，密码登录保持原样"; return 1; }
      if ! ssh-keygen -t ed25519 -f "$key_dir/id_ed25519" -N '' -C "vpsdazi" >/dev/null 2>&1; then
        _exec_detail "生成密钥失败，密码登录保持原样"
        return 1
      fi
      _exec_key_dir_refuse_symlinks "$key_dir" || { _exec_detail "生成的密钥文件是软链接，拒绝使用，密码登录保持原样"; return 1; }
      chmod 600 "$key_dir/id_ed25519" "$key_dir/id_ed25519.pub" 2>/dev/null || { _exec_detail "私钥权限设置失败，密码登录保持原样"; return 1; }
      [ ! -L "$key_dir/说明.txt" ] || { _exec_detail "密钥说明路径是软链接，拒绝写入，密码登录保持原样"; return 1; }
      printf '%s\n' "下载哪个文件：id_ed25519（无扩展名）是私钥，下载它、以后用它登录；id_ed25519.pub 是公钥，不用下载；本说明可下可不下。下载到自己电脑并验证能登录后，务必删除服务器上这份临时副本（rm -rf $_kdir_logical）。私钥不要发给任何人，不要上传公开链接。" > "$key_dir/说明.txt" || { _exec_detail "写密钥说明失败，密码登录保持原样"; return 1; }
      chmod 600 "$key_dir/说明.txt" 2>/dev/null || { _exec_detail "密钥说明权限设置失败，密码登录保持原样"; return 1; }
      # 属主必须是目标用户（普通用户要能 scp 下来），设完回读核验
      _exec_key_dir_refuse_symlinks "$key_dir" || { _exec_detail "密钥目录内部有软链接，拒绝改属主，密码登录保持原样"; return 1; }
      case "$_kuser" in
        root|unknown|'') ;;
        # 逐个文件 chown -h（不跟随软链接），不用 -R 递归
        *) chown -h "$_kuser" "$key_dir" "$key_dir/id_ed25519" "$key_dir/id_ed25519.pub" "$key_dir/说明.txt" 2>/dev/null || { _exec_detail "密钥目录属主设置失败（应为 $_kuser），密码登录保持原样"; return 1; } ;;
      esac
      if [ "$(stat -c %a "$key_dir" 2>/dev/null)" != "700" ] \
         || [ "$(stat -c %a "$key_dir/id_ed25519" 2>/dev/null)" != "600" ] \
         || { [ "$_kuser" != "root" ] && [ "$_kuser" != "unknown" ] && [ "$(stat -c %U "$key_dir/id_ed25519" 2>/dev/null)" != "$_kuser" ]; }; then
        _exec_detail "密钥目录属主/权限回读核验失败（目录应 700、私钥应 600 且属主 $_kuser），密码登录保持原样"
        return 1
      fi
      pub=$(cat "$key_dir/id_ed25519.pub" 2>/dev/null)
      if ! _exec_pubkey_line_valid "$pub"; then
        _exec_detail "生成的公钥不合法，密码登录保持原样"
        return 1
      fi
      local f content
      f=$(_exec_authorized_keys); mkdir -p "$(dirname "$f")" 2>/dev/null; chmod 700 "$(dirname "$f")" 2>/dev/null
      if ! { [ -f "$f" ] && grep -Fxq "$pub" "$f"; }; then
        content=""; [ -f "$f" ] && content=$(cat "$f"); [ -n "$content" ] && content="${content}"$'\n'
        if ! _exec_write_file "$f" "ssh-pubkey" 600 "${content}${pub}"$'\n'; then
          _exec_detail "写入 authorized_keys 失败，密码登录保持原样"
          return 1
        fi
      fi
      if ! _exec_fix_ak_owner; then
        _exec_detail "authorized_keys 属主设置/核验失败（应为 $_kuser），密码登录保持原样"; return 1
      fi
      # 家目录须目标用户可穿越（scp 登录进来要能进家目录到密钥目录）：
      # 属主不是他且 others 无 x 时 scp 必失败，提前明说不假装可下载。
      local _home_sys; _home_sys=$(sysroot_path "$_khome")
      if [ "$_kuser" != "root" ] && [ "$_kuser" != "unknown" ] && [ -d "$_home_sys" ]; then
        local _hmode _hown; _hmode=$(stat -c %a "$_home_sys" 2>/dev/null); _hown=$(stat -c %U "$_home_sys" 2>/dev/null)
        if [ "$_hown" != "$_kuser" ] && [ $((8#${_hmode:-0} & 8#001)) -eq 0 ]; then
          _exec_detail "家目录 $_khome 属主是 ${_hown:-未知} 且 $_kuser 无穿越权限，scp 下载不了私钥；先 chown $_kuser $_khome 或 chmod o+x $_khome，密码登录保持原样"
          return 1
        fi
      fi
      # 下载/登录命令的地址优先填当前会话的真实地址
      # （SSH_CONNECTION 本机侧，就是你正在连的那个地址）；
      # 拿不到才问用户，hostname -I 本机地址不冒充公网。
      local _local_addrs _sess_host=""
      [ -n "${SSH_CONNECTION:-}" ] && _sess_host=$(printf '%s' "$SSH_CONNECTION" | awk '{print $3}')
      case "$_sess_host" in ''|*[!0-9A-Fa-f.:-]*) _sess_host="" ;; esac
      _local_addrs=$(hostname -I 2>/dev/null | tr -s ' ' ' ' | sed 's/^ //;s/ $//')
      echo ""
      _exec_print_success "密钥已生成（放在 $_kuser 的家目录 $_kdir_logical，属主/权限已核验）。" 2
      [ -n "$_local_addrs" ] && _exec_print_dim "本机地址（仅供参考，可能是内网/NAT，不一定是公网）：$_local_addrs" 2
      if [ -n "$_sess_host" ]; then
        ip="$_sess_host"
        _exec_print_dim "下载命令里的地址已填你当前连接的真实地址：$ip" 2
      fi
      while [ -z "${ip:-}" ]; do
        printf '请输入你平时登录这台机器用的公网 IP 或域名（回车=先用占位符，命令里自己替换）：'
        IFS= read -r ip || ip=""
        if [ -z "$ip" ]; then ip="你的VPS公网地址"; break; fi
        # IPv6 字面量也接受（可带或不带方括号），scp 时自动加括号
        ip=$(printf '%s' "$ip" | sed 's/^\[//;s/\]$//')
        if printf '%s' "$ip" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$' && ! printf '%s' "$ip" | grep -q '\.\.'; then break; fi
        if printf '%s' "$ip" | grep -Eq '^[0-9A-Fa-f:]+$' && case "$ip" in *:*) true ;; *) false ;; esac; then break; fi
        echo "「$ip」不像 IP 或域名，重新输入，或回车用占位符。"
      done
      port=$(_exec_ssh_ports_known); port="${port%%,*}"; [ -n "$port" ] || port="你的SSH端口（端口无法确认，先核对）"
      local _scp_host="$ip"; case "$ip" in *:*) _scp_host="[$ip]" ;; esac
      local _scp_path="$_kdir_logical/id_ed25519"
      case "$_scp_path" in *[[:space:]]*) _scp_path="'$_scp_path'" ;; esac
      echo ""
      _exec_print_subhead "① 下载哪个文件" 2
      echo ""
      _exec_print_dim "服务器不能直接把文件送到你的电脑桌面，要由你这边的客户端把它下载下来。目录里有三个文件，只下载第一个：" 2
      echo ""
      _exec_print_title "id_ed25519（无扩展名）——私钥，要下载，以后用它登录" 4
      _exec_print_dim "完整路径：$_kdir_logical/id_ed25519" 4
      echo ""
      _exec_print_dim "id_ed25519.pub——公钥，不用下载（服务器上留着它验你的身份）。" 4
      _exec_print_dim "说明.txt——可下可不下。" 4
      echo ""
      _exec_print_danger "私钥就是钥匙本身：不要发给任何人，不要上传网盘公开链接。" 2
      echo ""
      _exec_print_subhead "② 按你用的客户端选下载方法" 2
      echo ""
      _exec_print_dim "用你现在连接这台机器的同一个客户端下载就行，下面按类型选一种。" 2
      if [ "$ip" = "你的VPS公网地址" ]; then
        echo ""
        _exec_print_notice "下面命令里的地址是占位符，先换成你平时登录用的公网 IP 或域名再执行，不要照抄占位符。" 2
      else
        echo ""
        _exec_print_dim "下面命令里已填真实地址、用户名和端口。" 2
      fi
      echo ""
      _exec_print_title "方法 A：系统自带终端（Mac/Linux 终端、Windows PowerShell）" 4
      echo ""
      _exec_print_dim "在你自己电脑上另开一个终端窗口，Mac/Linux 依次执行这三行（下载到桌面、收紧权限、用密钥新开连接验证）：" 4
      _exec_command_box "scp -P $port $_kuser@$_scp_host:$_scp_path ~/Desktop/id_ed25519" 4
      _exec_command_box "chmod 600 ~/Desktop/id_ed25519" 4
      _exec_command_box "ssh -i ~/Desktop/id_ed25519 -p $port $_kuser@$ip" 4
      echo ""
      _exec_print_dim "Windows 打开 PowerShell，依次执行这两行（下载到桌面、用密钥新开连接验证）：" 4
      _exec_command_box "scp -P $port $_kuser@$_scp_host:$_scp_path \$env:USERPROFILE\\Desktop\\id_ed25519" 4
      _exec_command_box "ssh -i \$env:USERPROFILE\\Desktop\\id_ed25519 -p $port $_kuser@$ip" 4
      echo ""
      _exec_print_title "方法 B：Termius 等第三方客户端（不是系统自带终端）" 4
      echo ""
      _exec_print_dim "这类客户端一般自带文件传输（SFTP）：先在客户端里打开这台主机的文件传输，进入服务器目录 $_kdir_logical，把 id_ed25519 下载到你自己电脑。" 4
      echo ""
      _exec_print_dim "然后把私钥导入客户端的密钥管理，再到这台主机的登录设置里选择这把密钥登录。以 Termius 为例：先把私钥上传/导入到 Keychain，再在主机登录设置里选择这把密钥登录。菜单名字各版本可能不同，原理就是这两步。" 4
      echo ""
      _exec_print_dim "你用的客户端具体怎么导入密钥、怎么选密钥登录，可以自己问 AI 或联网查询该客户端的官方说明；密钥登录比密码更安全，值得配好。" 4
      echo ""
      _exec_print_title "方法 C：手机" 4
      echo ""
      _exec_print_dim "手机没有桌面：在客户端的文件传输里进入 $_kdir_logical，把 id_ed25519 保存到手机的「文件」或「下载」里，再按方法 B 导入客户端并选择这把密钥登录。" 4
      echo ""
      _exec_print_subhead "③ 新开连接验证（不关当前窗口）" 2
      echo ""
      _exec_print_danger "不要关当前窗口。用下载好的私钥新开一个连接登录这台机器，成功后再回来。" 2
      echo ""
      _exec_print_dim "第一次连时问 Are you sure you want to continue connecting，输入 yes 回车（只第一次问）。登录成功后保持那个新连接连着，回来输入 1，只验这一次；需要管理员权限时在新连接里执行 sudo -i。" 2
      echo ""
      if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
        _exec_print_dim "连不上也不要关当前窗口：密码登录已经关闭，只能用你原来的密钥方式进，先别关现有连接。" 2
      else
        _exec_print_dim "连不上也不要关当前窗口：密码登录还没关，原方式照样能进。" 2
      fi
      echo ""
      _exec_print_dim "没验证成功或中途退出时，临时私钥会留在服务器的 $_kdir_logical 目录里；下载好之后务必自己删整个目录。" 2
      _exec_command_box "rm -rf $_kdir_logical" 2
      echo ""
      _exec_ssh_snapshot_peers "$(_exec_ssh_ports_known)"
      printf '  新连接用这把密钥登录成功请输入 1（回车=未验证，不关密码）：'
      IFS= read -r ans || ans=""
      if { [ "$ans" != "1" ] && [ "$ans" != "verified" ]; } || [ "$(_exec_ssh_second_conn_evidence "$(_exec_ssh_ports_known)" publickey "$(_exec_target_user)")" != "yes" ]; then
        _EXEC_STEP_STATE="skipped"
        _exec_detail "密钥登录未验证通过，密码登录保持原样，没有关闭（临时私钥保留在 $_kdir_logical，下载后删整个目录：rm -rf $_kdir_logical）"
        return 2
      fi
      _EXEC_KEY_PREVERIFIED="yes"
      echo ""
      _exec_print_subhead "④ 验证成功：删除还是保留服务器临时私钥" 2
      echo ""
      _exec_print_success "程序已核对到你的新连接登录成功。" 2
      echo ""
      _exec_print_danger "删之前先确认：私钥 id_ed25519 已经下载到你自己电脑上。没下载就先选保留，下载好再删。" 2
      echo ""
      _exec_print_option 1 "删除服务器临时私钥（推荐，回车选它）" recommended
      _exec_print_option 2 "保留备份（服务器上留一份，下载后务必自己删）"
      while true; do
        printf '  请选择 [1-2]：'
        if ! _exec_read_line; then
          echo "（已取消，按保留处理）"
          _exec_print_notice "服务器临时私钥保留在 $_kdir_logical，下载后务必删整个目录：rm -rf $_kdir_logical" 2
          break
        fi
        ans="$_EXEC_READ_ANS"
        case "$ans" in
          ''|1)
            if rm -rf "$key_dir" && [ ! -e "$key_dir" ]; then
              _exec_print_success "已删除服务器临时私钥目录 $_kdir_logical（已验证目录不存在，不留空文件夹）。" 2
            else
              _exec_print_danger "删除服务器临时私钥失败：目录可能还在 $_kdir_logical，请手动删除：rm -rf $_kdir_logical" 2
            fi
            break ;;
          2|n|N)
            _exec_print_notice "保留服务器临时私钥备份：$_kdir_logical。下载后务必删整个目录：rm -rf $_kdir_logical" 2
            break ;;
          *) echo "  没看懂「$ans」：输入 1 删除，或 2 保留。" ;;
        esac
      done
      ;;
    *)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "已取消，密码登录保持原样"
      return 2
      ;;
  esac
  if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
    echo "密钥登录已验证。密码登录本来就已经关闭，不重复关，保持现状。"
  else
    echo "密钥登录已验证。现在单独确认是否关闭密码登录（写 drop-in 不改主配置，"
    echo "带 10 分钟限时安全网，vpsdazi history 可看备份恢复）。"
  fi
  step_ssh_password_off
  local rc2=$?
  _EXEC_KEY_PREVERIFIED=""  # 只管这一次关密码，失败/取消后不留标记
  if [ "$rc2" -ne 0 ]; then
    _exec_detail "未关闭密码登录（已取消或未通过），密码登录保持原样。${_EXEC_STEP_DETAIL}"
  fi
  return "$rc2"
}

# 模块 4 子项 tcpfit：直接调用工具箱原入口，菜单/选择由 tcpfit 自己带
step_tcpfit() {
  if _exec_is_container; then
    _EXEC_STEP_STATE="unsupported"
    _exec_detail "容器环境性能调优由宿主机管理，暂不支持本机调优，不拉取 tcpfit"
    return 2
  fi
  if ! declare -F tool_run >/dev/null 2>&1; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "tool_run 不可用，tcpfit 跳过"
    return 2
  fi
  echo "进入 tcpfit 前先看懂怎么选（它自带中文菜单，按数字选就行）："
  echo "  当前：Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB，BBR $(_exec_accel_zh "$(_d D_BBR unknown)")。tcpfit 会清屏，之前的记录在 $(state_dir)/history.log，退出后也能看。"
  echo "  [1] 一键调优（菜单默认回车，约 10 分钟）：自动测速找最佳参数，含基础调优、"
  echo "      网络加速（BBR）和流量整形；小内存没 Swap 时结尾会问要不要建（回车=建 2GB，0=不建）。"
  echo "      新机器推荐选这个，一路回车用默认即可；中途会问带宽/用途，回车=自动测/默认。"
  echo "  [2] 基础调优（约 1-2 分钟）：开网络加速（BBR）+ 基础网络参数，不建 Swap；"
  echo "      会自动探测带宽并做短测速（耗流量）。已有业务选这个；问用途和带宽时回车=自动探测。"
  echo "  [0] 退出 tcpfit 菜单，回到一条龙。调优跑完按任意键回菜单，再输 0 退出；"
  echo "      菜单里直接回车默认是一键调优，不要用回车退出。"
  if _exec_is_business; then
    echo "  建议：这台机器已有业务或证据不完整，选 [2] 基础调优更稳妥；一键调优会测速耗流量、改动更多。"
  else
    echo "  建议：新机器选 [1] 一键调优，按机器情况自动配 Swap 和 BBR。"
  fi
  echo "  说明：tcpfit 会改网络参数、常驻一个命令并可能装开机服务，退出后仍在；测速会耗流量，流量计费的机器慎选一键。你已确认调优，跑完搭子会顺带提高同时打开文件数上限，并独立复检 Swap/BBR，缺了会问你要不要兜底补上。"
  if _exec_is_tty; then
    local _guide_ans=""
    while true; do
      printf '  [1] 进入 tcpfit 菜单（推荐，回车选它）\n  [2] 不运行，保持现状\n  请选择 [1-2]：'
      IFS= read -r _guide_ans || _guide_ans="2"
      case "$_guide_ans" in
        ''|1|y|Y) break ;;
        2|n|N|no|NO)
          _EXEC_STEP_STATE="keep"
          _exec_detail "你选择不运行 tcpfit，性能保持现状"
          return 2 ;;
        *) echo "没看懂「$_guide_ans」：回车进入，输入 2 保持。" ;;
      esac
    done
  fi
  # 测速服务守护：记录原状态，跑后只停本次新启的（静默处理，
  # 不在界面加额外文案；只有停不掉的残留才用通用说法提醒）
  if declare -F tool_iperf3_guard_begin >/dev/null 2>&1; then tool_iperf3_guard_begin; fi
  # 进入前快照：tcpfit 退出码 0 不等于调了优——进菜单直接选 0 退出
  # 也是 0。跑后与快照比（拥塞算法/Swap/tcpfit 配置文件），没变化
  # 就如实记保持现状，不冒充调优成功。
  local _pre_cc _pre_swap _pre_conf
  _pre_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)
  _pre_swap=$(_d D_SWAP_MB unknown)
  _pre_conf=$(stat -c '%Y:%s' "$(sysroot_path /etc/sysctl.d/99-tcpfit.conf)" 2>/dev/null || echo none)
  # 一条龙第 4 步已确认过，跳过工具层二次确认，避免回车误取消
  _VPSDAZI_INTERNAL_SKIP_DANGER=1 tool_run tcpfit
  local rc=$?
  local _iperf_note="" _guard_note=""
  if declare -F tool_iperf3_guard_end >/dev/null 2>&1; then _iperf_note=$(tool_iperf3_guard_end); fi
  case "$_iperf_note" in
    *残留*|*仍在监听*|*没停掉*) _guard_note="提醒：调优带起的测速服务还没停掉、仍在监听，不用时请手动关闭它" ;;
  esac
  case "$rc" in
    0)
      # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_TCPFIT="unknown"
      if command -v detect_collect >/dev/null 2>&1; then detect_collect; fi
      # A：跑完重读，仍缺 Swap/BBR 时询问搭子兜底（不接管 tcpfit 已设好的）。
      # Swap/BBR 各自记结果：兜底失败就是失败（部分完成、返回非零），
      # 绝不被后面的成功文案覆盖成 skipped；只有用户拒绝才算 skipped。
      local _missing="" _fb_note=""
      local _cc_now _swap_now _tcpfit_changed=yes _post_conf
      _post_conf=$(stat -c '%Y:%s' "$(sysroot_path /etc/sysctl.d/99-tcpfit.conf)" 2>/dev/null || echo none)
      if [ "$_pre_conf" = "$_post_conf" ] \
         && [ "$_pre_swap" = "$(_d D_SWAP_MB unknown)" ] \
         && [ "$_pre_cc" = "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)" ]; then
        _tcpfit_changed=no
      fi
      local _fb_declined="" _fb_swap_rc="" _fb_bbr_rc="" _fb_swap_detail="" _fb_bbr_detail=""
      _cc_now=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)
      _swap_now=$(awk 'NR>1{s+=$3} END{printf "%d", s/1024}' "$(sysroot_path /proc/swaps)" 2>/dev/null || echo 0)
      if [ "$(_d D_ZRAM no)" != "yes" ] && ! _exec_swap_reasonable; then _missing="Swap（现有 ${_swap_now:-0} MB 偏小或没有）"; fi
      # 内核不支持 BBR（available 无 bbr）：不问兜底，如实写保持现状
      local _bbr_unsupported=""
      if [ "$_cc_now" != "bbr" ] && [ "$(_d D_BBR_AVAILABLE unknown)" = "no" ]; then
        _bbr_unsupported="yes"
        _fb_note="；内核不支持 BBR（可用算法无 bbr），保持 $_cc_now 不换内核硬上"
      elif [ "$_cc_now" != "bbr" ]; then _missing="${_missing:+$_missing/}BBR"; fi
      if [ -n "$_missing" ] && _exec_is_tty; then
        while true; do
          printf '检测到还未启用 %s。\n  [1] 由搭子按推荐兜底补上（推荐，回车选它）\n  [2] 不补，保持现状\n  请选择 [1-2]：' "$_missing"
          local _ans; IFS= read -r _ans || _ans="2"
          case "$_ans" in
            ''|1|y|Y)
              _EXEC_PERF_FALLBACK=yes
              case "$_missing" in
                *Swap*)
                  step_swap "${_EXEC_SWAP_SIZE_MB:-1024}"; _fb_swap_rc=$?
                  _fb_swap_detail="$_EXEC_STEP_DETAIL" ;;
              esac
              case "$_missing" in
                *BBR*)
                  step_bbr; _fb_bbr_rc=$?
                  _fb_bbr_detail="$_EXEC_STEP_DETAIL" ;;
              esac
              _EXEC_PERF_FALLBACK=""
              if command -v detect_collect >/dev/null 2>&1; then detect_collect; fi
              break ;;
            2|n|N|no|NO)
              _fb_declined="yes"
              _fb_note="；$_missing 未启用（你选择不由搭子兜底补上）"
              break ;;
            *) echo "没看懂：回车补上，或输入 2 不补。" ;;
          esac
        done
      elif [ -n "$_missing" ]; then
        _fb_note="；$_missing 未启用（没有交互终端，没问兜底）"
      fi
      echo "tcpfit 结果核对：BBR $(_exec_accel_zh "$(_d D_BBR unknown)")，Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB，基础参数 $( [ -f "$(sysroot_path /etc/sysctl.d/99-tcpfit.conf)" ] && echo 已写入 || echo 未见 tcpfit 配置 )"
      if [ "$_tcpfit_changed" = "no" ] && [ -z "$_missing" ]; then
        # 进菜单直接退出（或没做任何调优）：Swap/BBR 本来就合适也
        # 只是保持现状，不记调优成功，也不顺带改 nofile。
        _EXEC_STEP_STATE="keep"
        _exec_detail "tcpfit 已退出，未检测到调优改动（Swap/BBR/tcpfit 配置与进入前一致），保持现状，不算调优成功；同时打开文件数上限也未顺带修改"
        _exec_hist "tcpfit" "no-change" "进入菜单后退出，未检测到改动，保持现状"
        return 2
      fi
      local _nofile_rc=0
      _exec_nofile_apply || _nofile_rc=1
      local _swap_ok=no _bbr_ok=no
      if [ "$(_d D_ZRAM no)" = "yes" ] || _exec_swap_reasonable; then _swap_ok=yes; fi
      [ "$(_d D_BBR unknown)" = "bbr" ] && _bbr_ok=yes
      # 兜底各自结果如实汇总；说完成但核对没到位也算失败，不冒充成功
      local _fb_failed="" _fb_blocked=""
      if [ -n "$_fb_swap_rc" ]; then
        if [ "$_fb_swap_rc" -eq 0 ] && [ "$_swap_ok" = "yes" ]; then
          _fb_note="$_fb_note；Swap 兜底已补上并核对到位"
        elif [ "$_fb_swap_rc" -eq 2 ]; then
          _fb_blocked="$_fb_blocked Swap"
          _fb_note="$_fb_note；Swap 兜底没做成：${_fb_swap_detail:-条件不具备}"
        else
          _fb_failed="$_fb_failed Swap"
          _fb_note="$_fb_note；Swap 兜底失败：${_fb_swap_detail:-核对仍未到位}"
        fi
      fi
      if [ -n "$_fb_bbr_rc" ]; then
        if [ "$_fb_bbr_rc" -eq 0 ] && [ "$_bbr_ok" = "yes" ]; then
          _fb_note="$_fb_note；BBR 兜底已补上并核对到位"
        elif [ "$_fb_bbr_rc" -eq 2 ]; then
          _fb_blocked="$_fb_blocked BBR"
          _fb_note="$_fb_note；BBR 兜底没做成：${_fb_bbr_detail:-条件不具备}"
        else
          _fb_failed="$_fb_failed BBR"
          _fb_note="$_fb_note；BBR 兜底失败：${_fb_bbr_detail:-核对仍未到位}"
        fi
      fi
      if [ "$_tcpfit_changed" = "no" ]; then
        _exec_detail "tcpfit 已退出，未检测到它做调优改动；当前 Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB / BBR $(_exec_accel_zh "$(_d D_BBR unknown)")${_fb_note}；$_EXEC_NOFILE_NOTE${_guard_note:+；$_guard_note}"
      else
        _exec_detail "tcpfit 已退出，当前 Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB / BBR $(_exec_accel_zh "$(_d D_BBR unknown)")${_fb_note}；$_EXEC_NOFILE_NOTE${_guard_note:+；$_guard_note}"
      fi
      _exec_hist "tcpfit" "run" "一条龙第4步运行 tcpfit 原代码"
      if [ -n "$_fb_failed" ] || [ "$_nofile_rc" -ne 0 ]; then
        # tcpfit 本身已改动参数，兜底/nofile 失败属部分完成，需检查
        _EXEC_STEP_FAIL_CLASS="partial"
        _EXEC_STEP_STATE="failed_partial"
        [ -n "$_fb_failed" ] && _exec_hist "tcpfit" "fallback-fail" "兜底失败项：$_fb_failed"
        [ "$_nofile_rc" -ne 0 ] && _exec_hist "tcpfit" "nofile-fail" "$_EXEC_NOFILE_NOTE"
        return 1
      fi
      if [ -n "$_fb_blocked" ]; then
        _EXEC_STEP_STATE="blocked"
        return 2
      fi
      if [ -n "$_fb_declined" ]; then
        _EXEC_STEP_STATE="skipped"
        return 2
      fi
      if [ "$_swap_ok" = yes ] && [ "$_bbr_ok" = yes ] && [ -z "$_guard_note" ]; then
        _EXEC_STEP_STATE="success_verified"
      elif [ "$_swap_ok" = yes ] && [ "$_bbr_ok" = yes ]; then
        _EXEC_STEP_STATE="unknown"
      elif [ -n "$_bbr_unsupported" ] && [ "$_swap_ok" = yes ]; then
        _EXEC_STEP_STATE="skipped"
      elif [ "$(_d D_SWAP_MB unknown)" = unknown ] || [ "$(_d D_BBR unknown)" = unknown ]; then
        _EXEC_STEP_STATE="unknown"
        return 2
      else
        _EXEC_STEP_STATE="unknown"
        return 2
      fi
      return 0
      ;;
    2)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "tcpfit 已跳过"
      return 2
      ;;
    *)
      # tcpfit 失败/中途退出：先独立复检，缺 Swap/BBR 问要不要兜底；
      # 兜底补上也只是部分完成（tcpfit 本身没跑完），不冒充成功。
      if command -v detect_collect >/dev/null 2>&1; then detect_collect; fi
      local _miss2="" _fb2_note=""
      if [ "$(_d D_ZRAM no)" != "yes" ] && ! _exec_swap_reasonable; then _miss2="Swap"; fi
      if [ "$(_d D_BBR unknown)" != "bbr" ] && [ "$(_d D_BBR_AVAILABLE unknown)" != "no" ]; then _miss2="${_miss2:+$_miss2/}BBR"; fi
      echo "tcpfit 没有跑完（退出码 $rc）。复检：Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB / BBR $(_exec_accel_zh "$(_d D_BBR unknown)")。"
      if [ -n "$_miss2" ] && _exec_is_tty; then
        local _ans2=""
        while true; do
          printf '  [1] 由搭子兜底补 %s（推荐，回车选它）\n  [2] 不补，保持现状\n  请选择 [1-2]：' "$_miss2"
          IFS= read -r _ans2 || _ans2="2"
          case "$_ans2" in
            ''|1|y|Y)
              _EXEC_PERF_FALLBACK=yes
              case "$_miss2" in *Swap*) step_swap "${_EXEC_SWAP_SIZE_MB:-1024}" || _fb2_note="$_fb2_note；Swap 兜底失败：$_EXEC_STEP_DETAIL" ;; esac
              case "$_miss2" in *BBR*) step_bbr || _fb2_note="$_fb2_note；BBR 兜底失败：$_EXEC_STEP_DETAIL" ;; esac
              _EXEC_PERF_FALLBACK=""
              if command -v detect_collect >/dev/null 2>&1; then detect_collect; fi
              _fb2_note="$_fb2_note；兜底后复检 Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB / BBR $(_exec_accel_zh "$(_d D_BBR unknown)")"
              break ;;
            2|n|N|no|NO) _fb2_note="；你选择不兜底，$_miss2 保持现状"; break ;;
            *) echo "没看懂：回车兜底，或输入 2 不补。" ;;
          esac
        done
      fi
      _EXEC_STEP_FAIL_CLASS="partial"
      _EXEC_STEP_STATE="partial"
      _exec_detail "tcpfit 运行未成功（退出码 $rc），它可能已改动参数，请用它自身状态/回滚核对${_fb2_note}${_guard_note:+；$_guard_note}"
      _exec_hist "tcpfit" "fail" "tool_run tcpfit 退出码 $rc${_fb2_note}"
      return 1
      ;;
  esac
}

_exec_skip_record() { # n title key detail
  _EXEC_STEP_DETAIL="$4"
  _exec_record_result "$2" "skipped" "$3" "optional" "$4"
  _exec_print_result "保持现状" "$4" keep
}

# 验收结果单：逐项结果、结论、备份/日志位置，停住等回车
_exec_oneclick_finish() {
  local dir i needs_user=0 cannot_judge=0
  local n_ok=0 n_already=0 n_keep=0 n_partial=0 n_unknown=0 n_fail=0 n_unsupported=0 n_block=0
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  dir=$(state_dir)
  echo ""
  if declare -F ui_title >/dev/null; then ui_title "本次优化结果"; else echo "本次优化结果"; fi
  for i in "${!_EXEC_RESULTS[@]}"; do
    # 标题一行按状态上色、详情灰蓝缩进续行，项间空一行，方便逐项扫读
    case "${_EXEC_RESULT_STATES[$i]:-}" in
      success_verified|already_ok) _exec_print_title "${_EXEC_RESULTS[$i]%%$'\n'*}" 2 ;;
      blocked|failed_restored|failed_partial) _exec_print_danger "${_EXEC_RESULTS[$i]%%$'\n'*}" 2 ;;
      unknown|partial) _exec_print_notice "${_EXEC_RESULTS[$i]%%$'\n'*}" 2 ;;
      *) _exec_paint '1;37' "${_EXEC_RESULTS[$i]%%$'\n'*}" 2 ;;
    esac
    if [ -n "${_EXEC_RESULT_DETAILS[$i]:-}" ]; then
      _exec_print_dim "${_EXEC_RESULT_DETAILS[$i]}" 5
    fi
    echo ""
  done
  _exec_print_dim "性能现状：Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB / BBR $(_exec_accel_zh "$(_d D_BBR unknown)")" 2
  local _redo=""
  for i in "${!_EXEC_RESULT_STATES[@]}"; do
    case "${_EXEC_RESULT_STATES[$i]}" in
      success_verified) n_ok=$((n_ok + 1)) ;;
      already_ok) n_already=$((n_already + 1)) ;;
      keep|skipped) n_keep=$((n_keep + 1)) ;;
      partial|failed_partial) n_partial=$((n_partial + 1)) ;;
      unknown) n_unknown=$((n_unknown + 1)) ;;
      failed_restored) n_fail=$((n_fail + 1)) ;;
      unsupported) n_unsupported=$((n_unsupported + 1)) ;;
      blocked) n_block=$((n_block + 1)) ;;
    esac
    case "$(_exec_result_disposition "${_EXEC_RESULT_KEYS[$i]}" "${_EXEC_RESULT_STATES[$i]}" "${_EXEC_RESULT_PLANNED[$i]:-}")" in
      needs_user) needs_user=$((needs_user + 1)); _redo="$_redo ${_EXEC_RESULTS[$i]%%：*}" ;;
      cannot_judge) cannot_judge=$((cannot_judge + 1)); _redo="$_redo ${_EXEC_RESULTS[$i]%%：*}" ;;
    esac
  done
  _exec_print_title "统计（共 ${#_EXEC_RESULT_STATES[@]} 项）：" 2
  _exec_print_dim "成功 ${n_ok} · 已符合 ${n_already} · 保持现状 ${n_keep}" 5
  _exec_print_dim "部分完成 ${n_partial} · 待确认 ${n_unknown} · 失败 ${n_fail}" 5
  _exec_print_dim "暂不支持 ${n_unsupported} · 安全阻断 ${n_block}" 5
  if [ "$cannot_judge" -gt 0 ]; then
    _exec_print_danger "结论：不能确认全部完成——有 ${cannot_judge} 项待确认，先按结果单核对实际状态。" 2
  elif [ "$needs_user" -gt 0 ]; then
    _exec_print_notice "结论：基本完成，有 ${needs_user} 项需要你处理（见结果单）。" 2
  else
    echo "  本次流程已结束；保持现状的步没有改动。"
  fi
  if [ -n "$_redo" ]; then
    _exec_print_line "单独重处理：$_redo 。重新运行一条龙，走到该步选执行/重新配置即可；已符合的步回车保持，不会重复改。" 2
  fi
  if [ "${_EXEC_SAFETY_NET_UNVERIFIED:-}" = "yes" ]; then
    _exec_print_danger "警告：有安全网未验证存在/取消未确认，先确认 SSH 能登录、timer 状态正常，再关这个窗口。" 2
  fi
  if [ "$(_d D_NAT_STATE unknown)" = "present" ] || _exec_is_container; then
    _exec_print_line "NAT/容器提示：内部 SSH 端口和 UFW 不要乱改（可能与商家转发冲突）；需要对外端口去商家面板配端口转发。" 2
  fi
  _exec_print_line "完整记录：$dir/history.log" 2
  echo "  随时检查/回滚：运行 vpsdazi history（看记录与备份恢复）"
  [ -z "$_EXEC_APT_LOG" ] || _exec_print_line "APT 日志：$_EXEC_APT_LOG" 2
  if declare -F baseline_save >/dev/null 2>&1; then
    if baseline_save post >/dev/null 2>&1 && [ -s "$dir/baseline.txt" ]; then
      echo "  基线已保存，以后对比有据可查。"
    else
      echo "  警告：基线保存失败（$dir/baseline.txt 没写成），结果单和 history.log 仍可查。"
      _exec_hist "oneclick" "warn" "baseline_save 失败，未保存基线"
    fi
  fi
  _exec_hist "oneclick" "finish" "一条龙结束：成功 ${n_ok}，已符合 ${n_already}，保持 ${n_keep}，需要你处理 ${needs_user} 项，待确认 ${cannot_judge} 项"
  if _exec_is_tty; then
    printf '  按回车结束：'
    local _pause=""
    IFS= read -r _pause || true
  fi
}

# 危险暂停统一出口：恢复未确认或危险步结果 unknown 后，后续危险步只跳过。
_EXEC_DANGER_STOPPED=0
_exec_maybe_danger_stop() { # key rc
  local key="$1" rc="$2"
  # 新顺序危险链：密钥关密码(6) -> UFW(7) -> 改端口(8) -> Fail2ban(9)。
  # 待确认只拦防火墙/改端口（真碰登录通道）；Fail2ban 只盯最终端口
  # 封爆破、不碰登录通道，端口已确定就能装，不再连带阻断（li 实测）。
  case "$key" in ssh-key-optional|ufw|ssh-port|fail2ban) ;; *) return 0 ;; esac
  if [ "$rc" -eq 1 ] && [ "${_EXEC_LAST_FAIL_CLASS:-}" = "unconfirmed" ]; then
    _EXEC_DANGER_STOPPED=1
    echo "恢复结果未确认：暂停后面的防火墙/改端口危险操作（Fail2ban 不受影响），先确认还能登录再重跑。"
    return 0
  fi
  if [ "${_EXEC_LAST_STATE:-}" = "unknown" ]; then
    _EXEC_DANGER_STOPPED=1
    echo "这一步状态待确认：暂停后面的防火墙/改端口危险操作（Fail2ban 不受影响），先核对实际状态再重跑。"
  fi
}

_run_oneclick_locked() {
  local n title key fn rc
  _EXEC_DANGER_STOPPED=0
  exec_banner
  export TZ=Asia/Shanghai
  _EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
  _EXEC_ANY_FAIL=0
  _EXEC_APT_UPDATED=""; _EXEC_APT_UPDATED_AT=0
  _EXEC_BATCH_CONFIRMED="yes"
  _EXEC_APT_LOG=""
  _EXEC_SAFETY_NET_UNVERIFIED=""
  _EXEC_SWAP_SIZE_MB=""
  _EXEC_SSH_NEW_PORT=""
  _EXEC_PKG_MODE="lean"
  _EXEC_PERF_CHOICE=""
  _EXEC_SSH_SNAPSHOT_EPOCH=""
  _EXEC_SSH_PEERS_BEFORE=""
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  _exec_print_plan
  if ! exec_preflight; then
    echo "预检未通过：上面只是方案，没有执行任何修改。"
    return 1
  fi
  if ! exec_test_mode; then
    echo "  接下来逐项走完 9 步：每步先看现状和建议，数字选项分行，回车=推荐选择。"
    echo "  已符合的步默认保持，也能选重新配置；没有一步会静默跳过。"
    local start_answer=""
    while true; do
      if declare -F ui_prompt >/dev/null; then ui_prompt '  开始逐项优化？[回车开始，n 取消]：'; else printf '  开始逐项优化？[回车开始，n 取消]：'; fi
      _exec_read_line || { echo '已取消，未修改系统。'; return 2; }
      start_answer="$_EXEC_READ_ANS"
      case "$start_answer" in
        ''|y|Y|yes|YES) break ;;
        n|N|no|NO) echo '已取消，未修改系统。'; return 2 ;;
        *) echo "没看懂「$start_answer」：回车开始，n 取消。" ;;
      esac
    done
  fi
  if declare -F baseline_save >/dev/null 2>&1; then
    baseline_save pre >/dev/null 2>&1 || echo "警告：操作前基线保存失败，结果单不受影响。"
  fi
  _EXEC_IN_ONECLICK="yes"
  for n in 1 2 3 4 5 6 7 8 9; do
    title=$(_exec_step_title "$n")
    case "$n" in
      1) key="apt-all"; fn="step_apt_all" ;;
      2) key="timezone"; fn="step_timezone" ;;
      3) key="journal"; fn="step_journal" ;;
      4) key="tcpfit"; fn="step_tcpfit" ;;
      5) key="unattended"; fn="step_unattended_optional" ;;
      6) key="ssh-key-optional"; fn="step_ssh_key_optional" ;;
      7) key="ufw"; fn="step_ufw" ;;
      8) key="ssh-port"; fn="step_ssh_port" ;;
      9) key="fail2ban"; fn="step_fail2ban" ;;
    esac
    _EXEC_STEP_CONFIRMED=""; _EXEC_FORCE_RECONFIG=""; _EXEC_APT_SKIP_UPGRADE=""; _EXEC_UFW_CHOICE=""
    rc=0
    if ! exec_test_mode && declare -F detect_collect >/dev/null; then detect_collect; fi
    # 危险链熔断：密钥/UFW/改端口任一待确认，后面危险步安全阻断（仍进屏说明）
    if [ "$_EXEC_DANGER_STOPPED" -eq 1 ] && { [ "$n" -eq 7 ] || [ "$n" -eq 8 ]; }; then
      _exec_print_step_header "$n" "前面危险步状态待确认，这步先不做"
      _exec_blocked_record "$n" "$title" "$key" "前一步恢复/状态待确认，安全阻断：先确认还能登录、核对实际状态，再重跑一条龙处理这步"
      _EXEC_ANY_FAIL=1
      continue
    fi
    case "$n" in
      1)
        _exec_check_base_packages >/dev/null 2>&1
        if [ "$_EXEC_PKG_CHECK" = "ok" ] && [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ] && [ "$(_d D_HOSTNAME_IN_HOSTS unknown)" != "no" ]; then
          # 已优化机器：极简包齐全就推荐保持，不再默认整体升级刷新
          _exec_choose "$n" "极简基础包（sudo/curl/wget/ca-certificates/ufw）已齐全，保持即可；想多装工具（全能包多装 nano/vim/git/htop/mtr-tiny/gnupg 等）或更新可选下面；详细输出写入日志，屏幕只显示结果" 3 \
            "保持现状" "只刷新软件源看看有没有更新" "极简包 + 整体升级" "全能包 + 整体升级（多装 nano/vim/git/htop/tmux/screen/unzip/tar/lsof/jq/python3/mtr-tiny/gnupg 等常用工具，占盘更多）"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "基础包齐全，保持现状"; rc=2 ;;
            2) _EXEC_PKG_MODE="lean"; _EXEC_APT_SKIP_UPGRADE="yes" ;;
            3) _EXEC_PKG_MODE="lean" ;;
            4) _EXEC_PKG_MODE="full" ;;
          esac
        elif _exec_is_business; then
          _exec_choose "$n" "已有业务：先只补极简包缺失（sudo/curl/wget/ca-certificates/ufw 五件），不整体升级更稳；详细输出写入日志，屏幕只显示结果" 4 \
            "只补极简包缺失，不整体升级" "极简包 + 整体升级" "全能包 + 整体升级（多装 nano/vim/git/htop/tmux/screen/unzip/tar/lsof/jq/python3/mtr-tiny/gnupg 等常用工具）" "保持现状"
          case "$_EXEC_CHOICE" in
            1) _EXEC_PKG_MODE="lean"; _EXEC_APT_SKIP_UPGRADE="yes" ;;
            2) _EXEC_PKG_MODE="lean" ;;
            3) _EXEC_PKG_MODE="full" ;;
            4) _exec_skip_record "$n" "$title" "$key" "你选择保持现状，软件源和组件不改"; rc=2 ;;
          esac
        else
          _exec_choose "$n" "新机器先更新再装东西更稳；极简包只有 sudo/curl/wget/ca-certificates/ufw 五件必需，全能包再多装 nano/vim/git/htop/mtr-tiny/gnupg 等常用工具；详细输出写入日志，屏幕只显示结果" 4 \
            "极简包 + 整体升级（推荐，机器干净）" "全能包 + 整体升级（多装 nano/vim/git/htop/tmux/screen/unzip/tar/lsof/jq/python3/mtr-tiny/gnupg 等常用工具）" "只补极简包缺失，不整体升级" "保持现状"
          case "$_EXEC_CHOICE" in
            1) _EXEC_PKG_MODE="lean" ;;
            2) _EXEC_PKG_MODE="full" ;;
            3) _EXEC_PKG_MODE="lean"; _EXEC_APT_SKIP_UPGRADE="yes" ;;
            4) _exec_skip_record "$n" "$title" "$key" "你选择保持现状，软件源和组件不改"; rc=2 ;;
          esac
        fi
        if [ "$rc" -ne 2 ]; then
          _EXEC_STEP_CONFIRMED="yes"
          _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        fi
        ;;
      2)
        if [ "$(_d D_TIMEZONE unknown)" = Asia/Shanghai ] && [ "$(_d D_TIMESYNC unknown)" = yes ]; then
          _exec_choose "$n" "已经对了，保持即可；想复检可选重新校正" 2 \
            "保持现状" "重新校正（再设一次并复检同步）"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "上海时区且时间已同步，保持现状" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$? ;;
          esac
        else
          _exec_choose "$n" "低风险步，已有业务也建议校正，日志时间才对得上" 2 \
            "设为上海时区并开启时间同步" "保持现状"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
          else
            _exec_skip_record "$n" "$title" "$key" "你选择保持现状，时区和同步不改"; rc=2
          fi
        fi
        ;;
      3)
        local jcur jrec jmb jdone=""
        jcur=$(_d D_JOURNAL_LIMIT unknown); jrec=$(_exec_journal_tier); jrec=${jrec%% *}
        if [[ "$jcur" =~ ^([0-9]+)M$ ]] && [[ "$jrec" =~ ^[0-9]+$ ]]; then
          jmb=${jcur%M}
          # 上限合理且当前占用没超限才算已符合；超限要进屏给清理选项
          if [ "$jmb" -gt 0 ] && [ "$jmb" -le "$jrec" ]; then
            case "$(_d D_JOURNAL_MB unknown)" in
              ''|*[!0-9]*) jdone="yes" ;;
              *) [ "$(_d D_JOURNAL_MB 0)" -le "$jmb" ] && jdone="yes" ;;
            esac
          fi
        fi
        if [ -n "$jdone" ]; then
          _exec_choose "$n" "上限已合理，保持即可；想复检可选重新核对" 2 \
            "保持现状" "重新核对（再查一遍上限）"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "日志上限 ${jcur} 已合理（按磁盘建议不超过 ${jrec}M），保持现状" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$? ;;
          esac
        else
          _exec_choose "$n" "低风险步，已有业务也建议设上限；当前占用超限时下一步可选清理到上限内，不默认删旧日志" 2 \
            "按磁盘大小设日志上限（超限可选清理）" "保持现状"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
          else
            _exec_skip_record "$n" "$title" "$key" "你选择保持现状，日志上限不改"; rc=2
          fi
        fi
        ;;
      4)
        if { _exec_swap_reasonable || [ "$(_d D_ZRAM unknown)" = yes ]; } && \
           { [ "$(_d D_BBR unknown)" = bbr ] || [ "$(_d D_BBR_AVAILABLE unknown)" = no ] || _exec_is_container; }; then
          _exec_nofile_report_only
          local _perf_ok_detail
          if [ "$(_d D_BBR unknown)" = bbr ]; then
            _perf_ok_detail="Swap 已合适、网络加速已开，已经调好。"
          elif _exec_is_container; then
            _perf_ok_detail="Swap 已合适；容器里网络加速由宿主机管，本机不改。"
          else
            _perf_ok_detail="Swap 已合适；内核不支持网络加速（BBR），保持现状不换内核硬上。"
          fi
          _exec_choose "$n" "${_perf_ok_detail}${_EXEC_NOFILE_NOTE}。默认保持现状，想再调可选重新进入 tcpfit" 2 \
            "保持现状" "重新进入 tcpfit 调优（确认后顺带提高同时打开文件数上限）"
          case "$_EXEC_CHOICE" in
            1) _EXEC_PERF_CHOICE="none"; _exec_keep_record "$n" "$title" "$key" "${_perf_ok_detail}${_EXEC_NOFILE_NOTE}" ;;
            2) _EXEC_PERF_CHOICE="tcpfit"; _EXEC_STEP_CONFIRMED="yes"
               _exec_run_step "$title" "$fn" "$key" "optional"; rc=$? ;;
          esac
        elif _exec_is_business; then
          _exec_choose "$n" "已有业务默认保持，调优会改网络参数，确认没影响再进" 2 \
            "保持现状，不调优" "进入 tcpfit 调优（确认后顺带提高同时打开文件数上限）"
          if [ "$_EXEC_CHOICE" = "2" ]; then
            _EXEC_PERF_CHOICE="tcpfit"; _EXEC_STEP_CONFIRMED="yes"
            _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
          else
            _EXEC_PERF_CHOICE="none"; _exec_keep_record "$n" "$title" "$key" "已有业务，保持现状不调优"; rc=2
          fi
        else
          _exec_choose "$n" "新机器建议调优，内存有缓冲、网络更稳" 2 \
            "进入 tcpfit 调优（确认后顺带提高同时打开文件数上限）" "保持现状，不调优"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_PERF_CHOICE="tcpfit"; _EXEC_STEP_CONFIRMED="yes"
            _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
          else
            _EXEC_PERF_CHOICE="none"; _exec_keep_record "$n" "$title" "$key" "你选择保持现状，不调优"; rc=2
          fi
        fi
        ;;
      5)
        _exec_unattended_effective
        if [ "$_EXEC_UU_PERIODIC" = "on" ] && [ "$_EXEC_UU_LOCKS" = "ok" ] && \
           command -v unattended-upgrade >/dev/null 2>&1 && _exec_unattended_timers_active; then
          _exec_choose "$n" "已经开启且定时器在跑，保持即可" 2 \
            "保持现状" "重新配置（重写搭子配置并复检定时器）"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "自动安全更新已经开启，保持现状（只装安全补丁、不自动重启）" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"
               _exec_run_step "$title" "$fn" "$key" "optional"; rc=$? ;;
          esac
        else
          _exec_choose "$n" "建议开启：安全补丁不用惦记，不自动重启、不删旧内核" 2 \
            "开启自动安全更新" "不开启，保持现状"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
          else
            _exec_skip_record "$n" "$title" "$key" "你选择不开启，系统不会自动装安全补丁，记得定期手动更新"; rc=2
          fi
        fi
        ;;
      6)
        if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
          _exec_choose "$n" "已经是密钥登录、密码已关闭，安全性很好" 2 \
            "保持现状" "重新验证/配置密钥登录"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "恭喜：已经是密钥登录、密码已关闭，保持现状" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "optional"; rc=$? ;;
          esac
        else
          _exec_choose "$n" "建议设置，但先备好私钥备份；不确定就先保持密码，后面还有防火墙和防爆破两步" 1 \
            "暂不设置，保持密码登录" "设置密钥登录并关闭密码（验证能登录才关，带安全网）"
          if [ "$_EXEC_CHOICE" = "2" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
          else
            _exec_keep_record "$n" "$title" "$key" "你选择暂不设置，密码登录保持原样"; rc=2
          fi
        fi
        ;;
      7)
        if [ "$(_d D_FW unknown)" = "ufw-active" ]; then
          _exec_choose "$n" "防火墙已开（机器内 UFW 这一层），保持即可；云安全组在最外层、Fail2ban 盯日志是另外两层。改过端口后可选重新核对" 2 \
            "保持现状" "重新核对放行清单"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "防火墙已启用，保持原规则" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$? ;;
          esac
        elif _exec_ufw_block_reason >/dev/null && [ "${_EXEC_UFW_BLOCK_STATE:-}" = "unknown" ]; then
          # 证据不足：进 step_ufw 走拦截说明，不给选项误导
          _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        else
          local _extra_now _biz_now=no
          _extra_now=$(_exec_ufw_extra_listeners)
          if _exec_is_business || [ "$_extra_now" != "none" ]; then _biz_now=yes; fi
          _exec_print_step_header "$n" "$([ "$_biz_now" = "yes" ] && echo '已有业务默认保留全部已开端口' || echo '新机默认放行 SSH+80/443')"
          _exec_ufw_prompt_choice "$(_d D_SSH_PORTS unknown)" "$_extra_now" "$_biz_now"
          if [ "$_EXEC_UFW_CHOICE" = "skip" ]; then
            _exec_keep_record "$n" "$title" "$key" "你选择暂不启用 UFW，保持现状（云安全组那层照常管端口）"; rc=2
          else
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
          fi
        fi
        ;;
      8)
        local _guard_note=""
        if [ "$(_d D_FW unknown)" = "ufw-active" ] && [ "$(_d D_FAIL2BAN unknown)" = active ]; then
          _guard_note="不改也安全（防火墙和防爆破都在守）"
        elif [ "$(_d D_FW unknown)" = "ufw-active" ]; then
          _guard_note="不改也可以（防火墙在守；防爆破还没装，第 9 步可装）"
        elif [ "$(_d D_FAIL2BAN unknown)" = active ]; then
          _guard_note="不改也可以（防爆破在守；防火墙还没开，第 7 步可开）"
        else
          _guard_note="改端口只是减少扫描骚扰，不是必需；防火墙和防爆破都还没开，建议先把那两步做了"
        fi
        _exec_choose "$n" "${_guard_note}；改了要记好新端口、云安全组也要放行" 1 \
          "保持当前端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")" "改端口（下一步选随机高位或自选；第二终端只验一次，验证后默认关旧 22）"
        case "$_EXEC_CHOICE" in
          1) _exec_keep_record "$n" "$title" "$key" "SSH 端口不改，保持 $(_exec_val "$(_d D_SSH_PORTS unknown)")"; rc=2 ;;
          2) _exec_run_step "$title" "$fn" "$key" "optional"; rc=$? ;;
        esac
        ;;
      9)
        [ "$_EXEC_DANGER_STOPPED" -eq 1 ] && echo "  提醒：前面有一步状态待确认，先确认新端口能登录；Fail2ban 只盯最终端口封爆破，不影响登录，这步可正常做。"
        if [ "$(_d D_FAIL2BAN unknown)" = active ]; then
          _exec_choose "$n" "已在运行；端口刚改过的话选重新核对，盯最终端口" 2 \
            "保持现状" "重新核对/更新到最终 SSH 端口"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "Fail2ban 已启用，保持现状" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$? ;;
          esac
        else
          # 密码开或关都默认推荐安装（li 定版）；EOF 按保持现状，不误装。
          local _f2b_rec
          if [ "$(_d D_SSH_PASSWORD unknown)" = no ]; then
            _f2b_rec="密码登录已关闭，仍建议安装并启用多一层防护，盯最终 SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")：10 分钟内 5 次失败封 1 小时；白名单只含回环与已有 ignoreip，当前 IP 不写永久白名单；封错会把自己挡在门外一段时间"
          else
            _f2b_rec="建议安装并启用，盯最终 SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")：10 分钟内 5 次失败封 1 小时；白名单只含回环与已有 ignoreip，当前 IP 不写永久白名单；封错会把自己挡在门外一段时间"
          fi
          _exec_choose "$n" "$_f2b_rec" 2 \
            "安装并启用" "保持现状，不安装"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
          else
            _exec_keep_record "$n" "$title" "$key" "你选择不安装 Fail2ban，保持现状"; rc=2
          fi
        fi
        ;;
    esac
    _EXEC_STEP_CONFIRMED=""; _EXEC_FORCE_RECONFIG=""; _EXEC_APT_SKIP_UPGRADE=""
    _exec_maybe_danger_stop "$key" "$rc"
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
