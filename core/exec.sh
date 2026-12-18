# shellcheck shell=bash
# 一条龙执行引擎（七模块极简）：先一屏方案表（逐模块 [n/9] 当前/建议/用途），
# 再逐子项顺序执行（提示同样标所属模块），结束 [7/9] 验收结果单停住等回车。
# 七模块：1 软件更新与组件 2 防火墙安全配置 3 系统时间与时区
# 4 日志与磁盘保护 5 内存与网络优化 6 SSH 登录端口 7 SSH 防爆破保护；
# 5.2.0 默认哲学：新机为主、已有业务兼容，默认开启最佳调优，
# 不想改选每步最后一项「跳过这步，不设置」；推荐永远 [1]、回车选它，
# 已符合步 [1] 保持现状。方案页可按 s 切换新机/已有业务推荐模式，
# 只改默认推荐、不改检测事实；证据不完整默认按已有业务保守推荐。
# 每一步先备份、后验证；失败按真实能力分三类说明，不把装包类失败假称回滚。
# apt 详细输出只进日志文件，屏幕每步一行结果；日志时间统一 Asia/Shanghai。
# 非交互/EOF/管道一律跳过不执行（_exec_choose 安全项指向跳过/保持）；
# 危险子确认（关密码/云安全组/清理日志等）仍须单独明确确认。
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
  # 只规范化父目录再拼文件名：最终组件是软链接时写入是 mv 替换
  # 链接本身（如 /etc/localtime -> zoneinfo），不能按链接目标判逃逸；
  # 父目录软链接逃逸仍被 canonical 解析后拦截。
  path="$(_exec_canonical_path "$(dirname "$1")")/$(basename "$1")"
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
      unknown-evidence|unknown) part="证据不完整" ;;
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
# 视觉层级（6.1.1 定版）：标题纯白粗体、正文中灰、提示亮黄、成功亮绿、危险亮红。
# ui.sh 未加载时（独立测试）退回纯文本，语义不变；ANSI 不计宽度由
# ui_paint 先折行后上色保证，NO_COLOR/非 TTY 由 ui_color_ok 把关。
_exec_paint() { # 样式 文本 [缩进]
  if declare -F ui_paint >/dev/null 2>&1; then ui_paint "$1" "$2" "${3:-2}";
  else _exec_print_line "$2" "${3:-2}"; fi
}
_exec_print_title() { _exec_paint '1;36' "$1" "${2:-2}"; }
_exec_print_dim() { _exec_paint '2' "$1" "${2:-2}"; }
_exec_print_subhead() { _exec_paint '1;36' "$1" "${2:-2}"; }
_exec_print_danger() { _exec_paint '1;31' "$1" "${2:-2}"; }
_exec_print_notice() { _exec_paint '1;33' "$1" "${2:-2}"; }
_exec_print_success() { _exec_paint '1;32' "$1" "${2:-2}"; }
# 输入提示行亮黄粗体（定版重点层级）：ui.sh 未加载时纯文本同字。
_exec_prompt() { # 提示文本（已格式化）
  if declare -F ui_prompt >/dev/null 2>&1; then ui_prompt "$1"; else printf '%s' "$1"; fi
}
# 重要命令上下分隔线框出、无侧边框，整行可复制。
_exec_command_box() { # 命令 [缩进]
  if declare -F ui_command_box >/dev/null 2>&1; then ui_command_box "$1" "${2:-2}";
  else
    echo "  ────────────────────────────────"
    printf '%s\n' "$1"
    echo "  ────────────────────────────────"
  fi
}
# 分类标签正文中灰加粗、内容同色常规（只加粗不换色），内容下一行缩进。
_exec_print_labeled() { # 标签 内容
  _exec_paint label "$1" 2
  _exec_print_dim "$2" 4
}
# 行内分类标签（如方案页「当前：…」）：标签加粗、内容常规，同色中灰。
_exec_print_label_line() { # 标签 内容 [缩进]
  if declare -F ui_paint_label_line >/dev/null 2>&1; then
    ui_paint_label_line "$1" "$2" "${3:-2}"
  else
    _exec_print_dim "$1$2" "${3:-2}"
  fi
}
# 数字选项：统一走 ui.sh 的 ui_option（编号与文字同色、推荐白色加粗、
# 普通正文中灰、危险红色），选项模型唯一实现；ui.sh 未加载（独立
# 测试）退回纯文本同格式（「  [编号] 文本」+ 悬挂缩进），不上色。
_exec_print_option() { # 编号 文本 [recommended|danger]
  if declare -F ui_option >/dev/null 2>&1; then
    ui_option "$1" "$2" "${3:-}"
    return 0
  fi
  local _prefix="[$1]" _hang=$((5 + ${#1})) _pad _line _first=1
  printf -v _pad '%*s' "$_hang" ''
  if declare -F ui_wrap_text >/dev/null 2>&1; then
    while IFS= read -r _line; do
      if [ "$_first" = 1 ]; then
        printf '  %s %s\n' "$_prefix" "${_line#"$_pad"}"
      else
        printf '%s\n' "$_line"
      fi
      _first=0
    done < <(ui_wrap_text "$2" "$_hang")
  else
    printf '  %s %s\n' "$_prefix" "$2"
  fi
}
# 结果行：标题按状态上色，详情正文中灰缩进续行。
_exec_print_result() { # 状态标签 详情 [状态码]
  local _style='1;37'
  case "${3:-}" in
    success_verified|already_ok) _style='1;32' ;;
    blocked|failed_restored|failed_partial) _style='1;31' ;;
    unknown|partial) _style='notice' ;;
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
    _exec_print_notice "$prompt" 2
    _exec_prompt '  [输入 y 才执行，回车=取消] '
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
# 权限：已存在文件保留原 mode（fstab 原本 600 不能被写成 644 降级），
# 传入 mode 只用于新建文件；原 mode 读不到就停手，不猜。
_exec_write_file() {
  local path="$1" module="$2" mode="$3" content="$4"
  local dir tmp before after backup
  _exec_guard_write_path "$path" || return 1
  dir=$(dirname "$path")
  mkdir -p "$dir" 2>/dev/null || return 1
  if [ -e "$path" ] && [ ! -L "$path" ]; then
    local _orig_mode; _orig_mode=$(stat -c %a "$path" 2>/dev/null)
    case "$_orig_mode" in
      ''|*[!0-7]*) echo "读不到 $path 的原权限，拒绝写入，免得把权限改错。" >&2; return 1 ;;
      *) mode="$_orig_mode" ;;
    esac
  fi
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
  if [ "$(stat -c %a "$tmp" 2>/dev/null)" != "$mode" ]; then
    rm -f "$tmp"; echo "权限回读核验失败（应为 $mode），未写入 $path。" >&2; return 1
  fi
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
# unsupported 暂不支持 / blocked 为安全先停下。
# failed_partial 为旧内部名，映射同 partial（部分完成）。
_EXEC_STEP_STATE=""
# 步骤可自报补充说明（如 SSH 六项验证缺哪项），由 _exec_run_step 带进结果记录
_EXEC_STEP_DETAIL=""
# 结果状态模型统一：成功/已符合/跳过/验证未通过/部分/已恢复/失败/为安全先停下
# （keep=保持现状、unsupported=暂不支持为附带态，不冒充成功）
_exec_state_label() {
  case "${1:-unknown}" in
    success_verified) printf '成功' ;;
    already_ok) printf '已符合' ;;
    skipped) printf '跳过' ;;
    keep) printf '保持现状' ;;
    unknown) printf '验证未通过' ;;
    partial) printf '部分完成' ;;
    failed_restored) printf '已恢复' ;;
    failed_partial) printf '失败' ;;
    blocked) printf '为安全先停下' ;;
    unsupported) printf '暂不支持' ;;
    *) printf '验证未通过' ;;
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
_EXEC_APT_UPDATE_DEGRADED=""
_EXEC_APT_INSTALL_UNKNOWN=""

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
  # update 日志要按 Hit/Get/Err 英文行解析，强制 LC_ALL=C 不随系统语言变
  case "$label" in
    apt-update*) LC_ALL=C "$@" >> "$_EXEC_APT_LOG" 2>&1; rc=$? ;;
    *) "$@" >> "$_EXEC_APT_LOG" 2>&1; rc=$? ;;
  esac
  printf '[%s] %s rc=%s\n' "$(date -u +%FT%TZ)" "$label" "$rc" >> "$_EXEC_APT_LOG" || return 1
  if [ "$rc" = 0 ]; then echo "  ${message}命令完成。"; else echo "  ${message}失败，英文报错已写入日志，完整日志：$_EXEC_APT_LOG" >&2; fi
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
        local _p _old_ifs="${IFS-$' \t\n'}"; IFS=','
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

# 主源判定：indextargets 里 Origin 以 Debian/Ubuntu 开头的才是主源
# （Debian-Security 等同属主源）；第三方源成功不能洗白主源全挂。
# 真机 indextargets 的 URI 是 Packages 全路径，与 update 日志的
# Hit/Get 行（仓库根 URI + suite）对不上；必须取 Repo-URI 去尾
# 斜杠，并带 suite 粒度（同一仓库 trixie 好、trixie-updates 挂
# 是 partial，不能按 URI 合并洗成全好）。输出每行
# RepoURI<TAB>Suite<TAB>Codename（suite 与 codename 任一与日志
# 里的 suite 名对上即算同一目标，sources 写 stable/bookworm 都认）。
_exec_apt_main_uris() {
  LC_ALL=C apt-get indextargets 2>/dev/null | awk '
    function norm(u) { sub(/\/+$/, "", u); return u }
    function flush(   uri, key) {
      uri = repo
      if (uri == "" && full != "") {
        # 老 apt 无 Repo-URI：从 Packages 全路径剥 /dists/<suite>/…
        uri = full; sub(/\/dists\/.*$/, "", uri)
        if (suite == "" && full ~ /\/dists\//) {
          suite = full; sub(/^.*\/dists\//, "", suite); sub(/\/.*$/, "", suite)
        }
      }
      if (uri != "" && origin ~ /^(Debian|Ubuntu)/) {
        key = norm(uri) "\t" suite "\t" codename
        if (!seen[key]++) print key
      }
      repo=""; full=""; origin=""; suite=""; codename=""
    }
    /^URI:/ { full=$2 }
    /^Repo-URI:/ { repo=$2 }
    /^Origin:/ { origin=$2 }
    /^Suite:/ { suite=$2 }
    /^Codename:/ { codename=$2 }
    /^$/ { flush() }
    END { flush() }'
}
# 对照降级 update 日志逐主源目标（URI+suite）判 Hit/Get 成功、
# Err/Ign 失败：ok=主源全成功 partial=部分主源挂 fail=主源全挂
# unknown=判不了。日志行形如 Hit:1 <URI> <suite> InRelease 或
# Get:2 <URI> <suite>/main amd64 Packages。
_exec_apt_update_classify() { # log_text
  local _main _log="$1"
  _main=$(_exec_apt_main_uris)
  [ -n "$_main" ] || { echo unknown; return 0; }
  printf '%s\n' "$_log" | awk -v main="$_main" '
    function norm(u) { sub(/\/+$/, "", u); return u }
    function suite_of(tok,   s) { s=tok; sub(/\/.*$/, "", s); return s }
    BEGIN {
      n=split(main, m, "\n")
      for (i=1;i<=n;i++) {
        if (m[i] == "") continue
        split(m[i], f, "\t"); total++
        want_uri[total]=norm(f[1]); want_suite[total]=f[2]; want_code[total]=f[3]
      }
    }
    function target_is(   i) { for (i=4;i<=NF;i++) if ($i=="InRelease" || $i=="Release") return 1; return 0 }
    function target_bad_ign(   i) { for (i=4;i<=NF;i++) if ($i=="InRelease" || $i=="Release" || $i=="Packages") return 1; return 0 }
    /^(Hit|Get):[0-9]+ / { if (target_is()) ok[norm($2) "\t" suite_of($3)]=1 }
    /^Err:[0-9]+ / { bad[norm($2) "\t" suite_of($3)]=1 }
    /^Ign:[0-9]+ / { if (target_bad_ign()) bad[norm($2) "\t" suite_of($3)]=1 }
    END {
      good=0; failed=0
      for (i=1;i<=total;i++) {
        is_ok = ((want_uri[i] "\t" want_suite[i]) in ok) || (want_code[i] != "" && (want_uri[i] "\t" want_code[i]) in ok)
        is_bad = ((want_uri[i] "\t" want_suite[i]) in bad) || (want_code[i] != "" && (want_uri[i] "\t" want_code[i]) in bad)
        if (is_ok && !is_bad) good++
        else if (is_bad) failed++
      }
      if (total == 0) print "unknown"
      else if (good == total) print "ok"
      else if (good > 0) print "partial"
      else if (failed > 0) print "fail"
      else print "unknown"
    }'
}
step_apt_update() {
  _EXEC_APT_UPDATE_DEGRADED=""
  if ! _exec_apt_run "apt-update" apt-get -o DPkg::Lock::Timeout=60 -o APT::Update::Error-Mode=any update; then
    # 有源报错降级重试，再按主源两级判据定性：主源全挂诚实失败，
    # 部分主源挂降级继续但标 partial，仅第三方挂降级继续不标。
    echo "有软件源更新报错，降级重试（主源能刷新才继续）……"
    local _log_before=0
    [ -f "$_EXEC_APT_LOG" ] && _log_before=$(wc -l < "$_EXEC_APT_LOG" | tr -d ' ')
    if _exec_apt_run "apt-update-degraded" apt-get -o DPkg::Lock::Timeout=60 update; then
      local _new_log _class
      _new_log=$(tail -n +"$((_log_before + 1))" "$_EXEC_APT_LOG" 2>/dev/null)
      _class=$(_exec_apt_update_classify "$_new_log")
      local bad_src=""
      bad_src=$(printf '%s\n' "$_new_log" | grep -E '^Err:' | grep -Eo 'https?://[^ ]+' | sort -u | head -3 | paste -sd' ' -)
      case "$_class" in
        ok)
          echo "提示：部分软件源有问题${bad_src:+（$bad_src）}，主源刷新成功，已降级继续；建议检查/移除坏源，详情看日志 $_EXEC_APT_LOG"
          _exec_hist "apt-update" "degraded" "第三方源报错降级继续，主源全成功，坏源：${bad_src:-见日志}"
          ;;
        partial)
          _EXEC_APT_UPDATE_DEGRADED="partial"
          echo "提示：部分主源刷新失败${bad_src:+（$bad_src）}，其余主源成功，已降级继续但这步记部分完成；建议检查主源，详情看日志 $_EXEC_APT_LOG"
          _exec_hist "apt-update" "degraded-partial" "部分主源失败降级继续，坏源：${bad_src:-见日志}"
          ;;
        *)
          _EXEC_STEP_FAIL_CLASS="partial"
          _exec_detail "主源刷新失败（主源全挂或无法确认主源状态，第三方源成功不算刷新成功），没有安装或升级任何包；先修主源/DNS/网络再重跑，详情看日志 $_EXEC_APT_LOG"
          _exec_hist "apt-update" "fail" "主源判定 $_class，日志 $_EXEC_APT_LOG"
          return 1
          ;;
      esac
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
  _EXEC_APT_INSTALL_UNKNOWN=""
  _exec_check_base_packages || {
    _EXEC_APT_INSTALL_UNKNOWN="yes"
    _EXEC_STEP_STATE="unknown"
    _exec_detail "无法确认缺哪些基础包（没有 dpkg），不盲目安装（这是无法确认，不是你取消）"
    return 2
  }
  if [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ]; then
    return 0
  fi
  local pkgs=("${_EXEC_MISSING_PKGS[@]}") preview
  if ! exec_test_mode; then
    local preview_rc; preview=$(LC_ALL=C apt-get -s install --no-remove "${pkgs[@]}" 2>&1); preview_rc=$?
    [ "$preview_rc" -eq 0 ] || { printf '%s\n' "$preview" >> "$_EXEC_APT_LOG"; echo "  补装预览失败，英文报错已写入日志：$_EXEC_APT_LOG" >&2; return 1; }
    printf '%s\n' "$preview" >> "$_EXEC_APT_LOG" || return 1
    # step_apt_all 已合并确认过（升级/低内存/补包风险一次问清）不重复问；
    # 单独调用补包时仍单独确认。protect 用原值判，unknown 不洗成 no。
    if [ "${D_PROTECT_MODE:-unknown}" != no ] && [ "${_EXEC_APT_MERGED_CONFIRMED:-}" != "yes" ]; then confirm_danger '已有业务或情况没核对完整：补装依赖可能升级已有包或影响服务，继续？' || { _EXEC_STEP_STATE=skipped; _exec_detail "补装已取消，没有安装任何包"; return 2; }; fi
    _EXEC_APT_MERGED_CONFIRMED=""  # 合并确认只管这一次补包，用后即清
    # 竞态：确认后重新模拟比对 Inst/Remv，变了停手
    local _re2; _re2=$(LC_ALL=C apt-get -s install --no-remove "${pkgs[@]}" 2>&1) || { printf '%s\n' "$_re2" >> "$_EXEC_APT_LOG"; echo "  补装复查失败，英文报错已写入日志：$_EXEC_APT_LOG" >&2; return 1; }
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
  if ! _exec_check_base_packages; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "补装后复检无法确认基础包状态（部分修改保留），详情看日志 $_EXEC_APT_LOG"
    _exec_hist "apt-base" "fail" "补装后复检 unknown"
    return 1
  fi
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
  # 不只验退出码：复查还剩多少可升级。复查命令失败必须看退出码，
  # 不能被管道末端 awk 洗成 0；unknown 由调用方降 partial。
  local _remain_preview _remain_rc
  _remain_preview=$(LC_ALL=C apt-get -s upgrade --no-remove 2>&1); _remain_rc=$?
  printf '%s\n' "$_remain_preview" >> "$_EXEC_APT_LOG" 2>/dev/null || true
  if [ "$_remain_rc" -ne 0 ]; then
    _EXEC_UPGRADE_REMAIN="unknown"
  else
    _EXEC_UPGRADE_REMAIN=$(printf '%s\n' "$_remain_preview" | awk '$1=="Inst"{n++} END{print n+0}')
    case "$_EXEC_UPGRADE_REMAIN" in ''|*[!0-9]*) _EXEC_UPGRADE_REMAIN="unknown" ;; esac
  fi
  _exec_hist "apt-upgrade" "upgrade" "升级命令完成，原预览 ${_EXEC_UPGRADE_COUNT} 个，复查剩余 ${_EXEC_UPGRADE_REMAIN} 个，日志 $_EXEC_APT_LOG"
  return 0
}

# 剩余实测一句话：hold/保留包算成功如实说；unknown 明说复查失败。
_exec_apt_remain_note() {
  case "${_EXEC_UPGRADE_REMAIN:-}" in
    ''|*[!0-9]*) printf '复查还剩多少无法确认（复查命令失败），这步记部分完成' ;;
    0) printf '复查还剩 0 个' ;;
    *) printf '复查还剩 %s 个，还剩 %s 个系统暂未升级属正常（多为系统保留/hold），自动更新会后续处理' "$_EXEC_UPGRADE_REMAIN" "$_EXEC_UPGRADE_REMAIN" ;;
  esac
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
  if ! content=$(cat "$hosts"); then
    _EXEC_HOSTNAME_NOTE="/etc/hosts 读取失败，没改主机名绑定（原内容未动），请手动核对 /etc/hosts"
    _exec_hist "hostname" "fail" "/etc/hosts 读取失败，未写入"
    return 1
  fi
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
    _EXEC_HOSTNAME_NOTE="主机名 $hn 原来没被本机认出，已补 127.0.1.1 一行（/etc/hosts 已备份）"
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
  if [ "${_EXEC_APT_UPDATE_DEGRADED:-}" = "partial" ]; then
    _EXEC_STEP_STATE="partial"
    _exec_detail "基础包补齐：$missing，但部分主源刷新失败，这步记部分完成（apt 详情日志 $_EXEC_APT_LOG）"
    return 1
  fi
  _EXEC_STEP_STATE="success_verified"
  _exec_detail "基础包补齐：$missing（apt 详情日志 $_EXEC_APT_LOG）"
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
  local _apt_partial=""
  [ "${_EXEC_APT_UPDATE_DEGRADED:-}" = "partial" ] && _apt_partial="部分主源刷新失败"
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
    _apt_risks="${_apt_risks:+$_apt_risks；}已有业务或情况没核对完整，升级/补包依赖可能影响业务"
  fi
  # 小内存无 Swap 的 OOM 风险并入合并确认（不改模块顺序，Swap 在模块5）
  if [ "$_EXEC_UPGRADE_COUNT" -gt 0 ] && _exec_is_number "$(_d D_MEM_EFFECTIVE_MB unknown)" && [ "$(_d D_MEM_EFFECTIVE_MB 0)" -lt 1024 ] && [ "$(_d D_SWAP_MB 0)" = "0" ] && [ "$(_d D_ZRAM no)" != "yes" ]; then
    _apt_risks="${_apt_risks:+$_apt_risks；}内存小于 1GB 且没有 Swap，升级大包可能内存不够被系统杀掉（OOM），可先完成第 2 步 Swap 配置，再重跑升级"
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
    case "${_EXEC_UPGRADE_REMAIN:-}" in ''|*[!0-9]*) _apt_partial="${_apt_partial:+$_apt_partial；}升级复查失败、剩余无法确认" ;; esac
  fi
  _exec_apt_install_missing
  local rc=$?
  if [ "$rc" -eq 2 ]; then
    if [ "${_EXEC_APT_INSTALL_UNKNOWN:-}" = "yes" ]; then
      # 无法确认不是用户取消：升级做没做都记 partial，不洗成成功/跳过
      _EXEC_STEP_STATE="partial"
      _exec_detail "基础包状态无法确认，补装未执行（不是你取消）${_apt_partial:+；$_apt_partial}；索引已刷新，修好 dpkg/检测后重跑这步"
      return 1
    fi
    if [ "$_EXEC_UPGRADE_COUNT" -gt 0 ] && [ -z "$upgrade_skip" ]; then
      # 升级已完成、补包是用户主动取消：如实记完成（附注跳过），不误判 unknown
      if [ -n "$_apt_partial" ]; then _EXEC_STEP_STATE="partial"; else _EXEC_STEP_STATE="success_verified"; fi
      _exec_detail "系统升级已执行（预览 ${_EXEC_UPGRADE_COUNT} 个，$(_exec_apt_remain_note)），基础包补装已按你的选择跳过；已升级的包不会降级，需要时重跑补装${_apt_partial:+；$_apt_partial}"
      [ -n "$_apt_partial" ] && return 1 || return 0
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
  # 最终复检参与成功判定：复检 unknown/仍缺不能标成功（六#17）
  _exec_check_base_packages >/dev/null 2>&1
  local _pkg_name _pkg_total
  _pkg_total=$(_exec_package_list | grep -c .)
  if [ "$_EXEC_PKG_MODE" = "full" ]; then _pkg_name="全能包"; else _pkg_name="极简基础包"; fi
  if [ "$_EXEC_PKG_CHECK" = "ok" ] && [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ]; then
    if [ -n "$missing_before" ]; then
      apt_summary="已补装 $(printf '%s' "$missing_before" | awk '{print NF}') 件：$missing_before；${_pkg_name}已齐全（共 ${_pkg_total} 件）"
    else
      apt_summary="${_pkg_name}已齐全（共 ${_pkg_total} 件），不需要补装"
    fi
  elif [ -n "$missing_before" ]; then
    apt_summary="补装基础包：$missing_before；复检仍缺：${_EXEC_MISSING_PKGS[*]:-无法确认}"
    _apt_partial="${_apt_partial:+$_apt_partial；}最终复检仍缺基础包"
  else
    apt_summary="${_pkg_name}齐全状态无法确认"
    _apt_partial="${_apt_partial:+$_apt_partial；}最终复检无法确认基础包齐全"
  fi
  if [ "$_EXEC_UPGRADE_COUNT" -eq 0 ]; then
    apt_summary="${apt_summary:+$apt_summary；}无可升级包"
  elif [ -n "$upgrade_skip" ]; then
    apt_summary="${apt_summary:+$apt_summary；}已跳过整体升级（安装缺包仍可能升级必要依赖）"
  else
    # H02：只报预览/剩余实测，不派生「已升级 N 个」
    apt_summary="${apt_summary:+$apt_summary；}系统升级已执行（预览 ${_EXEC_UPGRADE_COUNT} 个，$(_exec_apt_remain_note)）"
  fi
  if [ -z "$missing_before" ] && [ "$_EXEC_UPGRADE_COUNT" -eq 0 ] && [ "$_hostname_changed" != "yes" ]; then
    _EXEC_STEP_STATE="already_ok"
  elif [ -n "$upgrade_skip" ] && [ -z "$missing_before" ]; then
    _EXEC_STEP_STATE="skipped"
  else
    _EXEC_STEP_STATE="success_verified"
  fi
  # 跳过升级不掩盖其它 partial：主源部分挂/主机名修复失败照样
  # 记 partial，不能被 skipped 状态吞掉
  if [ -n "$_apt_partial" ]; then
    _EXEC_STEP_STATE="partial"
  fi
  if [ "$_hostname_rc" -ne 0 ]; then
    _EXEC_STEP_STATE="partial"
  fi
  _exec_detail "${apt_summary}${_apt_partial:+；$_apt_partial}${_hostname_note:+；$_hostname_note}；$(_exec_reboot_note)；apt 详情日志 $_EXEC_APT_LOG"
  if [ "$_EXEC_STEP_STATE" = "partial" ] || [ "$_hostname_rc" -ne 0 ]; then return 1; fi
  return 0
}

# ---------- 模块 3：上海时区与 NTP（分开处理） ----------
# 时区和 NTP 是两件事：NTP 不支持/开不起来只跳过 NTP 部分，不报错、
# 不误报「已恢复」，也不拖累时区结果。

# 时区双文件（/etc/localtime + /etc/timezone）备份/回滚：只备一个
# 回滚会留另一个不一致。备份失败停手；回滚双验才算 restored。
_EXEC_TZ_BAK_LT=""; _EXEC_TZ_BAK_FILE=""
_exec_tz_backup_both() {
  _EXEC_TZ_BAK_LT=""; _EXEC_TZ_BAK_FILE=""
  _exec_backup_or_stop "$(sysroot_path /etc/localtime)" "timezone" || return 1
  _EXEC_TZ_BAK_LT="$_EXEC_BACKUP_RESULT"
  _exec_backup_or_stop "$(sysroot_path /etc/timezone)" "timezone" || return 1
  _EXEC_TZ_BAK_FILE="$_EXEC_BACKUP_RESULT"
  return 0
}
_exec_tz_restore_both() {
  local _ok=yes
  _exec_restore_file "$(sysroot_path /etc/localtime)" "$_EXEC_TZ_BAK_LT" "timezone" || _ok=no
  [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ] || _ok=no
  _exec_restore_file "$(sysroot_path /etc/timezone)" "$_EXEC_TZ_BAK_FILE" "timezone" || _ok=no
  [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ] || _ok=no
  [ "$_ok" = "yes" ]
}
_exec_tz_file_matches_backup() {
  local _f; _f=$(sysroot_path /etc/timezone)
  if [ "$_EXEC_TZ_BAK_FILE" = "none" ]; then [ ! -e "$_f" ] && [ ! -L "$_f" ]; return $?; fi
  [ -f "$_f" ] && [ ! -L "$_f" ] && cmp -s "$_EXEC_TZ_BAK_FILE" "$_f"
}
# 原子换 localtime 链接：临时链接 + mv -T，不用 ln -sf 直接覆盖
_exec_tz_set_localtime_link() { # zone_name
  local _lt _tmp
  _lt=$(sysroot_path /etc/localtime)
  _exec_guard_write_path "$_lt" || return 1
  mkdir -p "$(dirname "$_lt")" 2>/dev/null || return 1
  _tmp="$(dirname "$_lt")/.vpsdazi-localtime.$$"
  rm -f "$_tmp"
  if ! ln -s "/usr/share/zoneinfo/$1" "$_tmp" 2>/dev/null || ! mv -T "$_tmp" "$_lt" 2>/dev/null; then
    rm -f "$_tmp"; return 1
  fi
  [ -L "$_lt" ] && [ "$(readlink "$_lt" 2>/dev/null)" = "/usr/share/zoneinfo/$1" ]
}

step_timezone() {
  if ! command -v timedatectl >/dev/null 2>&1; then
    # 兜底：无 timedatectl 时用 zoneinfo 链接法（双文件备份+原子写+
    # 验证+双回滚），只动 /etc/localtime 链接与 /etc/timezone。
    local _tz0; _tz0=$(detect_timezone_fallback 2>/dev/null || echo unknown)
    if [ "$_tz0" = "Asia/Shanghai" ]; then
      _EXEC_STEP_STATE="unknown"; _exec_detail "时区已是 Asia/Shanghai（/etc/localtime 兜底读取），但时间同步无法确认，不能算已符合；下一步：装 systemd-timesyncd 或 chrony 后 timedatectl 核对"; return 2
    fi
    local _zone; _zone=$(sysroot_path /usr/share/zoneinfo/Asia/Shanghai)
    if [ ! -f "$_zone" ]; then
      _EXEC_STEP_STATE="unsupported"; _exec_detail "缺少 timedatectl 且无 tzdata（$_zone 不存在），暂不支持自动校正；下一步：先装 tzdata 再重跑这步"; return 2
    fi
    if ! _exec_tz_backup_both; then
      _EXEC_STEP_FAIL_CLASS="restored"; _exec_detail "时区双文件备份失败，不修改"; return 1
    fi
    local _tzfile; _tzfile=$(sysroot_path /etc/timezone)
    if _exec_tz_set_localtime_link "Asia/Shanghai" \
       && { [ ! -e "$_tzfile" ] && [ ! -L "$_tzfile" ] || _exec_write_file "$_tzfile" "timezone" 644 "Asia/Shanghai
"; } \
       && [ "$(detect_timezone_fallback 2>/dev/null)" = "Asia/Shanghai" ] \
       && { [ ! -e "$_tzfile" ] || [ "$(cat "$_tzfile" 2>/dev/null)" = "Asia/Shanghai" ]; }; then
      _EXEC_STEP_STATE="unknown"
      _exec_detail "时区 ${_tz0} -> Asia/Shanghai（无 timedatectl，zoneinfo 链接兜底已验证；但时间同步待确认，不算全部完成，备份 $_EXEC_TZ_BAK_LT / $_EXEC_TZ_BAK_FILE）"
      _exec_hist "timezone" "set-fallback" "$_tz0 -> Asia/Shanghai，同步待确认"
      return 2
    fi
    if _exec_tz_restore_both; then _EXEC_STEP_FAIL_CLASS="restored"; else _EXEC_STEP_FAIL_CLASS="unconfirmed"; fi
    _EXEC_STEP_STATE="unknown"; _exec_detail "时区兜底设置未验证，已双文件还原 /etc/localtime 与 /etc/timezone（$_EXEC_STEP_FAIL_CLASS），请手动核对"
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
    if ! _exec_tz_backup_both; then
      _EXEC_STEP_FAIL_CLASS="restored"; _exec_detail "时区双文件备份失败，不修改系统。"; return 1
    fi
    backup="$_EXEC_TZ_BAK_LT"
    local _set_rc=0
    timedatectl set-timezone Asia/Shanghai >/dev/null 2>&1 || _set_rc=$?
    current=$(timedatectl show -p Timezone --value 2>/dev/null)
    if [ "$current" != "Asia/Shanghai" ]; then
      # H03：set-timezone 失败/验证失败都先复读再定性；已回到原时区
      # 且 /etc/timezone 未变才标 restored，否则双文件回滚再复读。
      if [ "$_set_rc" -ne 0 ] && [ "$current" = "$tz" ] && _exec_tz_file_matches_backup; then
        _EXEC_STEP_FAIL_CLASS="restored"
        _exec_detail "改时区失败，复读仍是原时区 $tz 且 /etc/timezone 未变，没有生效"
        _exec_hist "timezone" "fail" "set-timezone 失败复读原时区（原时区 $tz）"
        return 1
      fi
      timedatectl set-timezone "$tz" >/dev/null 2>&1 || true
      local _rb_ok=no
      if _exec_tz_restore_both; then
        current=$(timedatectl show -p Timezone --value 2>/dev/null)
        if [ "$current" = "$tz" ] && _exec_tz_file_matches_backup; then _rb_ok=yes; fi
      fi
      if [ "$_rb_ok" = "yes" ]; then
        _EXEC_STEP_FAIL_CLASS="restored"
        _exec_detail "改时区验证失败，已双文件改回原时区 $tz 并复读验证通过"
      else
        _EXEC_STEP_FAIL_CLASS="unconfirmed"
        _exec_detail "改时区验证失败，双文件改回后复读是 ${current:-无法确认}，恢复结果未确认，请手动核对 /etc/localtime 与 /etc/timezone"
      fi
      _exec_hist "timezone" "rollback" "验证失败，改回 $tz 结果：$_EXEC_STEP_FAIL_CLASS（备份：$backup / $_EXEC_TZ_BAK_FILE）"
      return 1
    fi
    # 复读已是目标：set-timezone 报错但实际生效也按证据走，不假报恢复
    managed_record "$(sysroot_path /etc/localtime)" "tz:$tz" "tz:Asia/Shanghai" "timezone" || true
    _exec_hist "timezone" "set" "$tz -> Asia/Shanghai（备份：$backup / $_EXEC_TZ_BAK_FILE）"
    notes="时区 $tz -> Asia/Shanghai"
    [ "$_set_rc" -ne 0 ] && notes="$notes（set-timezone 报错但复读已生效）"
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
  if [ "$tz" = "unknown" ]; then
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
    _exec_print_option 1 "不清理，只设上限等它自己轮转（推荐，回车选它）" recommended
    _exec_print_option 2 "现在清理到 ${limit_mb}M 以内"
    _exec_prompt '  请选择 [1-2]（回车默认 1）：'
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

# 共享容量解析器：纯数字=字节，B/K/M/G/T/P/E（1024 进制）可带
# 小数；其余写法不可换算返回 1，调用方 fail-closed，绝不把读不
# 懂的已有上限当未设去放大。百分比（如 SystemMaxUse=10%）是
# systemd 合法写法，但换算取决于文件系统/内存总量，本解析器
# 无法换算，按 unknown 明说，不冒充非法值、也不猜字节数。
_exec_journal_unparseable_note() { # raw
  if [[ "${1:-}" =~ ^[0-9]+(\.[0-9]+)?%$ ]]; then
    printf '%s' "是 systemd 合法的百分比写法，但搭子无法换算成字节（取决于文件系统/内存总量），按 unknown 处理不猜、不放大；手动改成具体容量（如 500M）再重跑"
  else
    printf '%s' "无法解析，不猜、不放大，先手动核对这份配置"
  fi
}
_exec_journal_size_bytes() { # value -> bytes
  printf '%s' "${1:-}" | awk '
    {
      v=$0; gsub(/^[ \t]+|[ \t]+$/, "", v)
      if (v !~ /^([0-9]+(\.[0-9]+)?|\.[0-9]+)[BKMGTPE]?$/) exit 1
      suffix=substr(v, length(v), 1)
      num=v
      if (suffix ~ /[BKMGTPE]/) sub(/[BKMGTPE]$/, "", num); else suffix="B"
      u=toupper(suffix)
      mult=1
      if (u == "K") mult=1024
      else if (u == "M") mult=1048576
      else if (u == "G") mult=1073741824
      else if (u == "T") mult=1099511627776
      else if (u == "P") mult=1125899906842624
      else if (u == "E") mult=1152921504606846976
      printf "%.0f", num * mult
    }'
}
# 有效配置助手：合并全部来源（主配置 etc>run>usr/lib 只取最高优先
# 一份，drop-in 同名 etc>run>usr/lib 遮蔽、按文件名序后写覆盖），
# [Journal] 段内末赋值生效，空赋值=重置为未设。输出 值<TAB>来源，
# 有赋值（含空重置）返回 0，从未赋值返回 1，读文件失败返回 2。
# mode=after-ours 只看排序晚于 99-vpsdazi.conf 的 drop-in。
_exec_journal_effective() { # key [all|after-ours]
  local key="$1" mode="${2:-all}" list="" d f b main=""
  local val="" src="" seen=0 out rc
  if [ "$mode" = "all" ]; then
    for d in /etc/systemd /run/systemd /usr/lib/systemd; do
      f=$(sysroot_path "$d/journald.conf")
      if [ -f "$f" ] || [ -L "$f" ]; then main="$f"; break; fi
    done
    [ -n "$main" ] && list="$main"
  fi
  local drops=""
  for d in /usr/lib/systemd/journald.conf.d /run/systemd/journald.conf.d /etc/systemd/journald.conf.d; do
    for f in "$(sysroot_path "$d")"/*.conf; do
      [ -f "$f" ] || [ -L "$f" ] || continue
      b=$(basename "$f")
      if [ "$mode" = "after-ours" ]; then
        [ "$b" = "99-vpsdazi.conf" ] && continue
        if [ "$(printf '%s\n%s\n' "99-vpsdazi.conf" "$b" | LC_ALL=C sort | head -n1)" = "$b" ]; then continue; fi
      fi
      drops=$(printf '%s\n' "$drops" | awk -F'\t' -v b="$b" '$1!=b')
      drops="${drops:+$drops
}$b	$f"
    done
  done
  if [ -n "$drops" ]; then
    local sorted
    sorted=$(printf '%s\n' "$drops" | LC_ALL=C sort | cut -f2-)
    list="${list:+$list
}$sorted"
  fi
  [ -n "$list" ] || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    out=$(awk -v key="$key" '
      /^[ \t]*[#;]/ { next }
      /^[ \t]*\[[^]]+\]/ {
        sec=$0; sub(/^[ \t]*\[/, "", sec); sub(/\].*$/, "", sec)
        gsub(/[ \t]/, "", sec); next
      }
      sec == "Journal" {
        line=$0
        eq=index(line, "=")
        if (eq == 0) next
        k=substr(line, 1, eq-1); gsub(/^[ \t]+|[ \t]+$/, "", k)
        if (k != key) next
        v=substr(line, eq+1)
        sub(/[ \t]+[#;].*$/, "", v)
        gsub(/^[ \t]+|[ \t]+$/, "", v)
        print "seen\t" v
      }' "$f" 2>/dev/null); rc=$?
    [ "$rc" -eq 0 ] || return 2
    if [ -n "$out" ]; then
      seen=1
      val=$(printf '%s\n' "$out" | tail -n1 | cut -f2-)
      src="$f"
    fi
  done <<EOF
$list
EOF
  [ "$seen" -eq 1 ] || return 1
  printf '%s\t%s' "$val" "$src"
  return 0
}
# 目标计算：Storage=volatile 写 Runtime 键（内存日志取硬盘档与
# 内存 10% 较小），其余写 System 键；不改 Storage 本身。
# 成功设 _EXEC_J_* 全局返回 0；分档不明返回 1；不可解析/模式
# 不明 fail-closed 返回 2（原因在 _EXEC_J_REASON）。
_EXEC_J_MODE=""; _EXEC_J_LIMIT_MB=""; _EXEC_J_FILE_MB=""
_EXEC_J_LIMIT_BYTES=""; _EXEC_J_FILE_BYTES=""; _EXEC_J_REASON=""
_EXEC_J_CUR_USE_RAW=""; _EXEC_J_CUR_USE_SRC=""; _EXEC_J_CUR_USE_BYTES=""
_EXEC_J_CUR_FILE_RAW=""; _EXEC_J_CUR_FILE_SRC=""; _EXEC_J_CUR_FILE_BYTES=""
_EXEC_J_USE_KEY=""; _EXEC_J_FILE_KEY=""; _EXEC_J_STORAGE=""
_exec_journal_target() {
  _EXEC_J_MODE=""; _EXEC_J_LIMIT_MB=""; _EXEC_J_FILE_MB=""
  _EXEC_J_LIMIT_BYTES=""; _EXEC_J_FILE_BYTES=""; _EXEC_J_REASON=""
  _EXEC_J_CUR_USE_RAW=""; _EXEC_J_CUR_USE_SRC=""; _EXEC_J_CUR_USE_BYTES=""
  _EXEC_J_CUR_FILE_RAW=""; _EXEC_J_CUR_FILE_SRC=""; _EXEC_J_CUR_FILE_BYTES=""
  _EXEC_J_USE_KEY=""; _EXEC_J_FILE_KEY=""; _EXEC_J_STORAGE=""
  local tier limit_mb file_mb eff rc storage
  tier=$(_exec_journal_tier)
  [ -n "$tier" ] || return 1
  limit_mb="${tier%% *}"; file_mb="${tier##* }"
  eff=$(_exec_journal_effective Storage); rc=$?
  if [ "$rc" -eq 2 ]; then _EXEC_J_REASON="journald 配置文件读取失败，无法确认 Storage 模式"; return 2; fi
  storage=""
  [ "$rc" -eq 0 ] && storage=$(printf '%s' "${eff%%	*}" | tr '[:upper:]' '[:lower:]')
  _EXEC_J_STORAGE="$storage"
  # Storage=auto/未设：/var/log/journal 存在才落盘（System 键），
  # 不存在是内存日志（Runtime 键）；写错键等于没设上限。
  if [ "$storage" = "auto" ] || [ -z "$storage" ]; then
    if [ -d "$(sysroot_path /var/log/journal)" ]; then storage="persistent"; else storage="volatile"; fi
    _EXEC_J_STORAGE="auto:$storage"
  fi
  case "$storage" in
    volatile)
      _EXEC_J_MODE="runtime"; _EXEC_J_USE_KEY="RuntimeMaxUse"; _EXEC_J_FILE_KEY="RuntimeMaxFileSize"
      local mem cap_mb
      mem=$(_d D_MEM_EFFECTIVE_MB unknown); [ "$mem" = "unknown" ] && mem=$(_d D_MEM_MB unknown)
      if ! _exec_is_number "$mem" || [ "$mem" -le 0 ]; then
        _EXEC_J_REASON="Storage=volatile 是内存日志，但内存大小无法确认，算不出内存 10% 封顶"
        return 2
      fi
      cap_mb=$((mem / 10)); [ "$cap_mb" -lt 1 ] && cap_mb=1
      if [ "$cap_mb" -lt "$limit_mb" ]; then
        limit_mb="$cap_mb"
        file_mb=$((limit_mb / 8)); [ "$file_mb" -lt 1 ] && file_mb=1; [ "$file_mb" -gt 50 ] && file_mb=50
      fi
      ;;
    persistent)
      _EXEC_J_MODE="system"; _EXEC_J_USE_KEY="SystemMaxUse"; _EXEC_J_FILE_KEY="SystemMaxFileSize"
      ;;
    none)
      _EXEC_J_REASON="Storage=none 表示不保存日志，设上限没有意义，搭子不改 Storage"
      return 2
      ;;
    *)
      _EXEC_J_REASON="Storage=$storage 无法识别，不猜日志模式"
      return 2
      ;;
  esac
  _EXEC_J_LIMIT_MB="$limit_mb"; _EXEC_J_FILE_MB="$file_mb"
  _EXEC_J_LIMIT_BYTES=$((limit_mb * 1048576)); _EXEC_J_FILE_BYTES=$((file_mb * 1048576))
  eff=$(_exec_journal_effective "$_EXEC_J_USE_KEY"); rc=$?
  if [ "$rc" -eq 2 ]; then _EXEC_J_REASON="journald 配置文件读取失败，无法确认现有 $_EXEC_J_USE_KEY"; return 2; fi
  if [ "$rc" -eq 0 ]; then
    _EXEC_J_CUR_USE_RAW="${eff%%	*}"; _EXEC_J_CUR_USE_SRC="${eff##*	}"
  elif [ "$_EXEC_J_MODE" = "system" ]; then
    # 文件里从未赋值但检测字段有值（fixture/检测口径差异）：按已有
    # 上限对待防放大；空重置 seen 时不走这里，重置就是未设。
    case "$(_d D_JOURNAL_LIMIT unset)" in
      unset|unknown|'') ;;
      *) _EXEC_J_CUR_USE_RAW="$(_d D_JOURNAL_LIMIT unset)"; _EXEC_J_CUR_USE_SRC="detect" ;;
    esac
  fi
  if [ -n "$_EXEC_J_CUR_USE_RAW" ]; then
    _EXEC_J_CUR_USE_BYTES=$(_exec_journal_size_bytes "$_EXEC_J_CUR_USE_RAW") || {
      _EXEC_J_REASON="已有 $_EXEC_J_USE_KEY=$_EXEC_J_CUR_USE_RAW（来源 $_EXEC_J_CUR_USE_SRC）$(_exec_journal_unparseable_note "$_EXEC_J_CUR_USE_RAW")"
      return 2
    }
  fi
  # 已有总量更小时单文件上限随总量收紧（总量/8），不按大档放宽
  if [ -n "$_EXEC_J_CUR_USE_BYTES" ] && [ "$_EXEC_J_CUR_USE_BYTES" -lt "$_EXEC_J_LIMIT_BYTES" ]; then
    local _file_cap=$((_EXEC_J_CUR_USE_BYTES / 8))
    if [ "$_file_cap" -lt "$_EXEC_J_FILE_BYTES" ]; then
      _EXEC_J_FILE_BYTES="$_file_cap"
      _EXEC_J_FILE_MB=$((_file_cap / 1048576)); [ "$_EXEC_J_FILE_MB" -lt 1 ] && _EXEC_J_FILE_MB=1
    fi
  fi
  eff=$(_exec_journal_effective "$_EXEC_J_FILE_KEY"); rc=$?
  if [ "$rc" -eq 2 ]; then _EXEC_J_REASON="journald 配置文件读取失败，无法确认现有 $_EXEC_J_FILE_KEY"; return 2; fi
  if [ "$rc" -eq 0 ]; then
    _EXEC_J_CUR_FILE_RAW="${eff%%	*}"; _EXEC_J_CUR_FILE_SRC="${eff##*	}"
  fi
  if [ -n "$_EXEC_J_CUR_FILE_RAW" ]; then
    _EXEC_J_CUR_FILE_BYTES=$(_exec_journal_size_bytes "$_EXEC_J_CUR_FILE_RAW") || {
      _EXEC_J_REASON="已有 $_EXEC_J_FILE_KEY=$_EXEC_J_CUR_FILE_RAW（来源 $_EXEC_J_CUR_FILE_SRC）$(_exec_journal_unparseable_note "$_EXEC_J_CUR_FILE_RAW")"
      return 2
    }
  fi
  return 0
}
# 当前是否已达目标：总量已设且不超档、单文件未设（默认随总量）或不超
_exec_journal_within_target() {
  [ -n "$_EXEC_J_CUR_USE_BYTES" ] || return 1
  [ "$_EXEC_J_CUR_USE_BYTES" -le "$_EXEC_J_LIMIT_BYTES" ] || return 1
  if [ -n "$_EXEC_J_CUR_FILE_BYTES" ] && [ "$_EXEC_J_CUR_FILE_BYTES" -gt "$_EXEC_J_FILE_BYTES" ]; then return 1; fi
  return 0
}

step_journal() {
  if [ ! -d /run/systemd/system ] && [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    _EXEC_STEP_STATE="unsupported"; _exec_detail "非 systemd 环境，journald 日志上限暂不支持（不算失败）"; return 2
  fi
  local path content backup rc
  _exec_journal_target; rc=$?
  if [ "$rc" -eq 1 ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "无法确认磁盘总量，日志上限分档不明，跳过不套参数"
    return 2
  fi
  if [ "$rc" -ne 0 ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "日志上限先停下：$_EXEC_J_REASON"
    return 2
  fi
  local limit_mb="$_EXEC_J_LIMIT_MB" file_mb="$_EXEC_J_FILE_MB"
  local mode_note=""
  if [ "$_EXEC_J_MODE" = "runtime" ]; then
    case "${_EXEC_J_STORAGE:-}" in
      auto:*) mode_note="（Storage=auto 且 /var/log/journal 不存在，实际是内存日志，按硬盘档与内存 10% 取较小，不改 Storage）" ;;
      *) mode_note="（Storage=volatile 内存日志，按硬盘档与内存 10% 取较小，不改 Storage）" ;;
    esac
  fi
  # 已有更小/达标不放大、不写同值（生产与测试同一路径，无分叉）
  if _exec_journal_within_target; then
    local _keep_mb=$((_EXEC_J_CUR_USE_BYTES / 1048576)); [ "$_keep_mb" -lt 1 ] && _keep_mb=1
    if [ "$_EXEC_J_MODE" = "runtime" ]; then
      _EXEC_JOURNAL_CLEAN_NOTE="内存日志不主动清理，重启即释放"
      _EXEC_STEP_STATE=already_ok
    elif _exec_journal_offer_cleanup "$_keep_mb"; then
      _EXEC_STEP_STATE=already_ok
    else
      _EXEC_STEP_STATE=partial
    fi
    _exec_detail "已有日志上限 ${_EXEC_J_USE_KEY}=${_EXEC_J_CUR_USE_RAW}，保留现状不放大${mode_note}；$_EXEC_JOURNAL_CLEAN_NOTE"
    [ "$_EXEC_STEP_STATE" = "already_ok" ] && return 0 || return 1
  fi
  # 后置 drop-in 会覆盖我们：它设的值若超档/空重置/不可解析，写了
  # 也不生效，阻断明说来源，不写无效配置再回滚。
  local _after _arc _aval _asrc _abytes
  for _after in "$_EXEC_J_USE_KEY" "$_EXEC_J_FILE_KEY"; do
    _aval=""; _asrc=""
    local _eff_after; _eff_after=$(_exec_journal_effective "$_after" after-ours); _arc=$?
    if [ "$_arc" -eq 2 ]; then
      _EXEC_STEP_STATE="blocked"; _exec_detail "日志上限先停下：journald 配置文件读取失败，无法确认后置配置是否覆盖"; return 2
    fi
    [ "$_arc" -eq 0 ] || continue
    _aval="${_eff_after%%	*}"; _asrc="${_eff_after##*	}"
    local _cap_bytes="$_EXEC_J_LIMIT_BYTES"
    [ "$_after" = "$_EXEC_J_FILE_KEY" ] && _cap_bytes="$_EXEC_J_FILE_BYTES"
    if [ -z "$_aval" ]; then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "日志上限被另一份配置覆盖：$_asrc 把 $_after 空重置，搭子写了也不生效；不覆盖你的配置，先确认那份配置再决定"
      return 2
    fi
    _abytes=$(_exec_journal_size_bytes "$_aval") || {
      _EXEC_STEP_STATE="blocked"
      _exec_detail "日志上限被另一份配置覆盖：$_asrc 设了 $_after=$_aval 且$(_exec_journal_unparseable_note "$_aval")，它说了算；搭子不覆盖你的配置，先确认那份配置再决定"
      return 2
    }
    if [ "$_abytes" -gt "$_cap_bytes" ]; then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "日志上限被另一份配置覆盖：$_asrc 设了 $_after=$_aval，比建议的上限大，它说了算；搭子不覆盖你的配置，先确认那份配置再决定"
      return 2
    fi
  done
  # 写值：已有更小总量/单文件原样保留，只收紧超档的那一项
  local write_use="${limit_mb}M" write_file="${file_mb}M"
  if [ -n "$_EXEC_J_CUR_USE_BYTES" ] && [ "$_EXEC_J_CUR_USE_BYTES" -lt "$_EXEC_J_LIMIT_BYTES" ]; then
    write_use="$_EXEC_J_CUR_USE_RAW"
  fi
  if [ -n "$_EXEC_J_CUR_FILE_BYTES" ] && [ "$_EXEC_J_CUR_FILE_BYTES" -lt "$_EXEC_J_FILE_BYTES" ]; then
    write_file="$_EXEC_J_CUR_FILE_RAW"
  fi
  path=$(sysroot_path /etc/systemd/journald.conf.d/99-vpsdazi.conf)
  content="[Journal]
${_EXEC_J_USE_KEY}=${write_use}
${_EXEC_J_FILE_KEY}=${write_file}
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
  # 有效值验证走同一助手合并全部来源（含后置覆盖），字节比较
  local _vrc
  _exec_journal_target; _vrc=$?
  if [ "$_vrc" -ne 0 ] || ! _exec_journal_within_target || [ -z "$_EXEC_J_CUR_FILE_BYTES" ]; then
    _exec_restore_file "$path" "$backup" "journal"
    _exec_class_after_restore
    systemctl restart systemd-journald >/dev/null 2>&1 || _EXEC_STEP_FAIL_CLASS="unconfirmed"
    _exec_detail "验证失败：有效日志上限不是总计 ${limit_mb}M/单文件 ${file_mb}M 以内，配置已还原（$_EXEC_STEP_FAIL_CLASS）"
    return 1
  fi
  local _eff_mb=$((_EXEC_J_CUR_USE_BYTES / 1048576)); [ "$_eff_mb" -lt 1 ] && _eff_mb=1
  if [ "$_EXEC_J_MODE" = "runtime" ]; then
    _EXEC_JOURNAL_CLEAN_NOTE="内存日志不主动清理，重启即释放"
    _EXEC_STEP_STATE="success_verified"
  elif _exec_journal_offer_cleanup "$_eff_mb"; then
    _EXEC_STEP_STATE="success_verified"
  else
    _EXEC_STEP_STATE="partial"
  fi
  _exec_detail "日志上限已按磁盘总量 $(_exec_val "$(_d D_DISK_TOTAL unknown)") 分档设为总计 ${limit_mb}M、单文件 ${file_mb}M${mode_note}（只写配置片段，不改主配置）；$_EXEC_JOURNAL_CLEAN_NOTE"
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

# 当前设备核对：fstab 里任意一条自动 swap 行不算数，必须是
# /proc/swaps 里当前正在用的设备自己的自动行（UUID/LABEL 等
# 经 /dev/disk/by-* 解析到当前设备才算），且这些当前设备合计
# 大小合理。当前手动 swapon 的设备没 fstab 行、fstab 行指向
# 另一个未启用设备，重启后当前 Swap 会消失，不算已符合。
# 结果记全局：CURRENT_MB=当前总量，PERSIST_MB=当前且自动启用
# 合计，ZRAM_CURRENT=yes/no/unknown，STATE=ok/unknown。
_EXEC_SWAP_CURRENT_MB=""; _EXEC_SWAP_PERSIST_MB=""
_EXEC_SWAP_ZRAM_CURRENT=""; _EXEC_SWAP_CURRENT_STATE=""
_exec_swap_resolve_spec() { # fstab 设备规格 -> 逻辑设备路径；解析不了返回 1
  local spec="$1" kind id link target
  spec=$(printf '%s' "$spec" | sed 's/\\040/ /g; s/\\011/\t/g')
  case "$spec" in
    UUID=*) kind=by-uuid; id="${spec#UUID=}" ;;
    LABEL=*) kind=by-label; id="${spec#LABEL=}" ;;
    PARTUUID=*) kind=by-partuuid; id="${spec#PARTUUID=}" ;;
    PARTLABEL=*) kind=by-partlabel; id="${spec#PARTLABEL=}" ;;
    /dev/disk/by-uuid/*|/dev/disk/by-label/*|/dev/disk/by-partuuid/*|/dev/disk/by-partlabel/*)
      kind=$(printf '%s' "$spec" | cut -d/ -f4); id="${spec##*/}" ;;
    /*) printf '%s' "$spec"; return 0 ;;
    *) return 1 ;;
  esac
  case "$id" in ''|*/*) return 1 ;; esac
  # 不走 sysroot_path：它规范化会解析掉 by-* 软链接本身
  if exec_test_mode; then link="$(_exec_sysroot_canonical)/dev/disk/$kind/$id"
  else link="/dev/disk/$kind/$id"; fi
  [ -L "$link" ] || return 1
  target=$(readlink "$link" 2>/dev/null) || return 1
  [ -n "$target" ] || return 1
  case "$target" in
    /*) printf '%s' "$target" ;;
    *) _exec_canonical_path "/dev/disk/$kind/$target" ;;
  esac
}
_exec_swap_current_check() {
  local swaps fstab root active specs spec dev size_kb resolved
  local unresolved=no unmatched=no
  _EXEC_SWAP_CURRENT_MB=0; _EXEC_SWAP_PERSIST_MB=0
  _EXEC_SWAP_ZRAM_CURRENT=unknown; _EXEC_SWAP_CURRENT_STATE=unknown
  swaps=$(sysroot_path /proc/swaps); fstab=$(sysroot_path /etc/fstab)
  [ -r "$swaps" ] || return 1
  active=$(awk 'NR==1 { if ($1 != "Filename") exit 2; next }
    NF >= 3 { if ($3 !~ /^[0-9]+$/) exit 2; print $1 "\t" $3 }' "$swaps" 2>/dev/null) || return 1
  _EXEC_SWAP_ZRAM_CURRENT=no
  root=""; exec_test_mode && root=$(_exec_sysroot_canonical)
  # 先算当前总量与 ZRAM 当前设备（fstab 读不到时这两项仍可信）
  while IFS="$(printf '\t')" read -r dev size_kb; do
    [ -n "$dev" ] || continue
    case "$dev" in *zram*) _EXEC_SWAP_ZRAM_CURRENT=yes ;; esac
    _EXEC_SWAP_CURRENT_MB=$((_EXEC_SWAP_CURRENT_MB + size_kb / 1024))
  done <<EOF_ACTIVE
$active
EOF_ACTIVE
  [ -r "$fstab" ] || return 1
  specs=$(awk '$1 ~ /^#/ { next }
    NF >= 3 && $3 == "swap" {
      opts = (NF >= 4 ? $4 : ""); n = split(opts, a, ","); noauto = 0
      for (i = 1; i <= n; i++) if (a[i] == "noauto") noauto = 1
      if (!noauto) print $1
    }' "$fstab" 2>/dev/null) || return 1
  resolved=""
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    if dev=$(_exec_swap_resolve_spec "$spec"); then
      resolved="${resolved:+$resolved
}$dev"
    else
      unresolved=yes
    fi
  done <<EOF_SPECS
$specs
EOF_SPECS
  while IFS="$(printf '\t')" read -r dev size_kb; do
    [ -n "$dev" ] || continue
    # 测试模式假 swapon 把 SYSROOT 前缀写进 /proc/swaps，剥掉再比
    case "$dev" in "$root"/*) [ -n "$root" ] && dev="${dev#"$root"}" ;; esac
    if printf '%s\n' "$resolved" | grep -Fxq "$dev"; then
      _EXEC_SWAP_PERSIST_MB=$((_EXEC_SWAP_PERSIST_MB + size_kb / 1024))
    else
      unmatched=yes
    fi
  done <<EOF_ACTIVE2
$active
EOF_ACTIVE2
  _EXEC_SWAP_CURRENT_STATE=ok
  # 有解析不了的自动行且有当前设备没对上：那行可能正是它，
  # 判 unknown 不猜；全对上或无当前设备未对上则结论确定。
  if [ "$unresolved" = "yes" ] && [ "$unmatched" = "yes" ]; then
    _EXEC_SWAP_CURRENT_STATE=unknown
  fi
  [ "$_EXEC_SWAP_CURRENT_STATE" = "ok" ]
}
# 当前且重启自动启用的 Swap 合计是否合理：0 合理 / 1 不合理 /
# 2 无法确认（读不到或设备对不上无法解析）。
_exec_swap_persistent_reasonable() {
  local mem reasonable
  _exec_swap_current_check
  mem=$(_d D_MEM_EFFECTIVE_MB unknown); [ "$mem" = "unknown" ] && mem=$(_d D_MEM_MB unknown)
  if _exec_is_number "$mem"; then
    reasonable=$(detect_swap_reasonable_mb "$mem")
  else
    reasonable=1
  fi
  [ "${_EXEC_SWAP_PERSIST_MB:-0}" -ge "$reasonable" ] && return 0
  [ "${_EXEC_SWAP_CURRENT_STATE:-unknown}" = "ok" ] && return 1
  return 2
}

# Swap 已符合的完整目标：当前设备大小合理且重启会自动启用
# （见上当前设备核对），或当前确有 ZRAM 设备在用。只在当前
# 运行、重启会消失的 Swap 不算已符合；检测值与当前设备对不
# 上时以当前设备为准。步内 already_ok / 已符合判定 / 续跑
# 复核 / tcpfit 兜底共用此口径。
_exec_swap_target_ok() {
  _exec_swap_current_check >/dev/null 2>&1
  [ "${_EXEC_SWAP_ZRAM_CURRENT:-unknown}" = "yes" ] && return 0
  _exec_swap_persistent_reasonable
}

step_swap() {
  local size_mb="${1:-${_EXEC_SWAP_SIZE_MB:-1024}}" swap_mb free_gb path fstab fstab_backup content cap_mb
  swap_mb=$(_d D_SWAP_MB 0)
  if [ "$(_d D_TCPFIT_MANAGED no)" = "yes" ] && [ "${_EXEC_PERF_FALLBACK:-}" != "yes" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "检测到 tcpfit 调优配置，Swap 可能由它管理，跳过不重复创建（搭子兜底只在未见 tcpfit 调优配置时补）"
    _exec_hist "swap" "skip" "tcpfit 所有权，跳过 Swap"
    return 2
  fi
  if _exec_is_container; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "容器环境 Swap 由宿主机管理，跳过"
    return 2
  fi
  _exec_swap_current_check >/dev/null 2>&1
  if [ "${_EXEC_SWAP_ZRAM_CURRENT:-unknown}" = "yes" ]; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "已启用 ZRAM 内存兜底（当前设备核对通过），保留现状不叠加"
    return 0
  fi
  local _persist_rc=0
  _exec_swap_persistent_reasonable || _persist_rc=$?
  if [ "$_persist_rc" -eq 0 ]; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "已有 ${_EXEC_SWAP_PERSIST_MB} MB Swap，大小合理且当前设备在 fstab 有重启自动启用的对应行，跳过"
    return 0
  fi
  local _mem_now _need_mb
  _mem_now=$(_d D_MEM_EFFECTIVE_MB unknown); [ "$_mem_now" = "unknown" ] && _mem_now=$(_d D_MEM_MB unknown)
  if _exec_is_number "$_mem_now"; then _need_mb=$(detect_swap_reasonable_mb "$_mem_now"); else _need_mb=1; fi
  if _exec_swap_reasonable || [ "${_EXEC_SWAP_CURRENT_MB:-0}" -ge "$_need_mb" ]; then
    # 当前有 Swap 但当前设备持久化没确认（无对应自动行、自动行
    # 指向其他设备、或读不到/解析不了）：重启后可能消失，不标
    # 已符合，也不擅自改现有配置，标部分完成请人工确认。
    # 当前总量以 /proc/swaps 为准，检测值只作兜底展示。
    local _cur_mb="${_EXEC_SWAP_CURRENT_MB:-0}"
    _exec_is_number "$_cur_mb" && [ "$_cur_mb" -gt 0 ] || _cur_mb="$swap_mb"
    _EXEC_STEP_STATE="partial"; _EXEC_STEP_FAIL_CLASS="partial"
    if [ "$_persist_rc" -eq 2 ]; then
      _exec_detail "已有 ${_cur_mb} MB Swap，但无法确认当前正在用的设备在 fstab 有重启自动启用的对应行（fstab//proc/swaps 读不到，或 UUID 等设备规格解析不到当前设备），重启后是否还在不能确认，不能算已符合；请核对 /proc/swaps 的当前设备与 /etc/fstab 对应 swap 行（不要带 noauto）再重跑这步，本次没有改动现有 Swap"
    elif [ "${_EXEC_SWAP_PERSIST_MB:-0}" -gt 0 ]; then
      _exec_detail "已有 ${_cur_mb} MB Swap，但当前设备中重启会自动启用的只有 ${_EXEC_SWAP_PERSIST_MB} MB，大小不够合理，重启后可能只剩这一部分，不能算已符合；确认后给当前设备在 /etc/fstab 加上对应的 swap 行（或去掉 noauto）再重跑这步，本次没有改动现有 Swap"
    else
      _exec_detail "已有 ${_cur_mb} MB Swap，但当前正在用的设备在 fstab 没有重启自动启用的对应行（没有对应 swap 行、只有带 noauto 的行，或自动行指向其他未启用设备），重启后可能消失，不能算已符合；确认后在 /etc/fstab 加上当前设备对应的 swap 行（或去掉 noauto）再重跑这步，本次没有改动现有 Swap"
    fi
    _exec_hist "swap" "partial" "已有 Swap 当前设备持久化未确认 current_mb=${_EXEC_SWAP_CURRENT_MB:-unknown} persist_mb=${_EXEC_SWAP_PERSIST_MB:-unknown} state=${_EXEC_SWAP_CURRENT_STATE:-unknown}"
    return 1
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
  # fstab 去重：已有 /swapfile swap 行只保留一条，重复行删掉；
  # 没有才追加。避免每次重跑叠加重复挂载行。重复行里优先保留
  # 无 noauto 的那条（不把能自动启用的好行删掉只剩 noauto）；
  # 只有 noauto 行时保留它，语义验证标部分完成，不拿「有一行」
  # 冒充持久化已验证，也不擅自改掉用户的 noauto。
  local _fstab_count=0
  [ -f "$fstab" ] && _fstab_count=$(grep -cE '^[[:space:]]*/swapfile[[:space:]]+[^[:space:]]+[[:space:]]+swap([[:space:]]|$)' "$fstab" 2>/dev/null || true); _fstab_count=${_fstab_count:-0}
  if [ "${_fstab_count:-0}" != "1" ]; then
    content=""
    if [ -f "$fstab" ]; then
      if ! content=$(awk '
        { lines[NR] = $0 }
        $1 == "/swapfile" && $3 == "swap" {
          if (!first) first = NR
          opts = (NF >= 4 ? $4 : ""); n = split(opts, a, ","); noauto = 0
          for (i = 1; i <= n; i++) if (a[i] == "noauto") noauto = 1
          if (!noauto && !keep) keep = NR
        }
        END {
          if (!keep) keep = first
          for (i = 1; i <= NR; i++)
            if (i == keep || lines[i] !~ /^[[:space:]]*\/swapfile[[:space:]]+[^[:space:]]+[[:space:]]+swap([[:space:]]|$)/)
              print lines[i]
        }' "$fstab"); then
        # 读取失败不能拿空内容覆盖 fstab：关删 swapfile、原文件未动
        swapoff "$path" >/dev/null 2>&1 || true
        rm -f "$path"
        [ ! -e "$path" ] && _EXEC_STEP_FAIL_CLASS="restored" || _EXEC_STEP_FAIL_CLASS="unconfirmed"
        _exec_detail "读取 fstab 失败，没有写入（原内容未动），已关闭删除 swapfile（$_EXEC_STEP_FAIL_CLASS）"
        _exec_hist "swap" "rollback" "fstab 读取失败，未覆盖"
        return 1
      fi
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
  # 持久化语义验证：fstab 里须有 /swapfile 的 swap 行且不带
  # noauto，才算重启会自动启用；只有 noauto 行/读不到都标部分
  # 完成（Swap 当前可用，不回滚删掉，也不宣称持久化已验证）。
  if declare -F detect_fstab_swap_persistent >/dev/null 2>&1 \
     && detect_fstab_swap_persistent "$fstab" /swapfile; then
    _exec_hist "swap" "swapfile" "已启用 ${size_mb} MB /swapfile 并写入 fstab（无 noauto，重启自动启用）"
    _EXEC_STEP_STATE="success_verified"
    _exec_detail "Swap 已启用 ${size_mb} MB（/swapfile，fstab 持久化已验证；重启后跑 swapon --show 复查，撤销：swapoff /swapfile 并删 fstab 里 # vpsdazi 行）${_swap_note}"
    return 0
  fi
  _EXEC_STEP_STATE="partial"; _EXEC_STEP_FAIL_CLASS="partial"
  _exec_hist "swap" "partial" "已启用 ${size_mb} MB /swapfile，但 fstab 无确认的自动启用行（noauto 或读不到）"
  _exec_detail "Swap 已启用 ${size_mb} MB（/swapfile 当前可用），但 fstab 里没有确认到重启会自动启用的 /swapfile 行（原有行可能带 noauto，或 fstab 读不到），重启后可能不会自动启用，不能算全部完成；检查 /etc/fstab 里 /swapfile 那行、去掉 noauto 后重跑这步复核${_swap_note}"
  return 1
}

# ---------- 模块 5 子项：BBR（直接开，不询问） ----------
# 内核支持才启用原生 BBR（不换内核、只写拥塞控制与队列两项）；
# 不支持/容器/tcpfit 已接管直接跳过不判失败。失败删配置并恢复原值。
step_bbr() {
  local path content backup old_cc old_qdisc current
  if [ "$(_d D_TCPFIT_MANAGED no)" = "yes" ] && [ "${_EXEC_PERF_FALLBACK:-}" != "yes" ]; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "检测到 tcpfit 调优配置，BBR/TCP 可能由它管理，跳过不覆盖（搭子兜底只在未见 tcpfit 调优配置时补）"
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
    _exec_detail "BBR 当前已生效，但其他系统配置会覆盖它（拥塞 ${_cc_eff:-无}；队列 ${_qd_eff:-无}），重启后可能变回；先处理那份配置再确认持久化"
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

# 写 authorized_keys 前的路径核查：家目录、.ssh、authorized_keys
# 任一是软链接都拒绝写（root 跟随软链接会把公钥写到链接目标，
# 目标可能归别人控制，等于给别人开门）。不做 runuser 改造，
# 廉价版先堵住软链接写穿；拒绝时明说哪一层、怎么处理。
_exec_ak_write_path_safe() {
  local home ssh_dir f
  home=$(sysroot_path "$(_exec_target_home)")
  ssh_dir="$home/.ssh"
  f="$ssh_dir/authorized_keys"
  if [ -L "$home" ]; then
    echo "拒绝写入：家目录 $(_exec_target_home) 是软链接（指向 $(readlink "$home" 2>/dev/null || echo 未知)），搭子不跟随软链接写 authorized_keys。先把家目录恢复成真实目录，再重跑这步；密码登录保持原样。" >&2
    return 1
  fi
  if [ -L "$ssh_dir" ]; then
    echo "拒绝写入：$(_exec_target_home)/.ssh 是软链接（指向 $(readlink "$ssh_dir" 2>/dev/null || echo 未知)），搭子不跟随软链接写 authorized_keys。先把 .ssh 恢复成真实目录（权限 700），再重跑这步；密码登录保持原样。" >&2
    return 1
  fi
  if [ -L "$f" ]; then
    echo "拒绝写入：$(_exec_target_home)/.ssh/authorized_keys 是软链接（指向 $(readlink "$f" 2>/dev/null || echo 未知)），搭子不替换链接本身。先确认目标文件并恢复成普通文件（权限 600），再重跑这步；密码登录保持原样。" >&2
    return 1
  fi
  return 0
}

_exec_fix_ak_owner() { # 属主必须是目标用户并回读验证，失败返回 1 不吞
  _exec_ak_write_path_safe || return 1
  local f tu; f=$(_exec_authorized_keys); tu=$(_exec_target_user)
  case "$tu" in root|unknown|'') return 0 ;; esac
  chown "$tu" "$(dirname "$f")" "$f" 2>/dev/null || return 1
  [ "$(stat -c %U "$(dirname "$f")" 2>/dev/null)" = "$tu" ] && [ "$(stat -c %U "$f" 2>/dev/null)" = "$tu" ]
}
_exec_pubkey_line_valid() {
  printf '%s' "$1" | grep -Eq '^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]][A-Za-z0-9+/=]+([[:space:]].*)?$'
}

# 一行 authorized_keys 是否为可正常交互登录的公钥：注释/空行、
# 损坏行不算；选项区（钥前字段）带 command=/no-pty/cert-authority/
# principals=/tunnel=/expiry-time=，或 restrict 且未重新允许 pty，
# 都不能当普通登录钥匙（如云厂商网页 SSH 的受限行），不算可用。
# 只看选项区，注释里写 command= 不误杀。计数与有无判定共用此函数。
_exec_ak_line_usable() { # line
  local line="$1" opts keypart
  case "$line" in ''|'#'*) return 1 ;; esac
  # 找钥类型起始位置：行首即钥=无选项；否则选项区在钥类型之前
  keypart=$(printf '%s' "$line" | grep -oE '(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa[^[:space:]]*)[[:space:]][A-Za-z0-9+/=]+.*' | head -n1)
  [ -n "$keypart" ] || return 1
  opts="${line%%"$keypart"*}"
  case "$opts" in
    *command=*|*no-pty*|*cert-authority*|*principals=*|*tunnel=*|*expiry-time=*) return 1 ;;
  esac
  # restrict 等无值选项在选项首字段的逗号清单里（其后是空格分隔钥）
  local opts_field="${line%% *}"
  case ",$opts_field," in
    *,restrict,*)
      case ",$opts_field," in *,pty,*) ;; *) return 1 ;; esac ;;
  esac
  _exec_pubkey_line_valid "$keypart"
}
# 某 authorized_keys 可用公钥数（受限行不计入）；文件不存在输出 0
_exec_ak_file_count_usable() { # file
  local f="$1" line n=0
  [ -f "$f" ] || { printf '0'; return 0; }
  while IFS= read -r line || [ -n "$line" ]; do
    if _exec_ak_line_usable "$line"; then n=$((n + 1)); fi
  done < "$f"
  printf '%s' "$n"
}
_exec_ak_file_has_key() { # file
  [ "$(_exec_ak_file_count_usable "$1")" -gt 0 ]
}
_exec_authorized_keys_has_key() {
  local f
  f=$(_exec_authorized_keys)
  [ -n "${SUDO_USER:-}" ] && echo "提示：经 sudo 运行，公钥可能在 $SUDO_USER 的 ~/.ssh/authorized_keys。" >&2
  _exec_ak_file_has_key "$f"
}

# StrictModes：家目录组/其他人可写（g+w/o+w）时 sshd 会拒绝公钥登录，
# 写了钥也登不上。只阻断引导、绝不自动改家目录权限（可能有共享目录
# 的正当理由，改不改归用户决定）。家目录不存在时后续 mkdir 按默认
# umask 建（755），不阻断；权限读不到按无法确认阻断，不猜。
_EXEC_HOME_MODE=""
_exec_home_strictmodes_ok() {
  local home mode
  home=$(sysroot_path "$(_exec_target_home)")
  _EXEC_HOME_MODE=""
  [ -e "$home" ] || return 0
  mode=$(stat -c %a "$home" 2>/dev/null) || return 1
  case "$mode" in ''|*[!0-7]*) return 1 ;; esac
  _EXEC_HOME_MODE="$mode"
  [ $((8#$mode & 8#022)) -eq 0 ]
}
_exec_home_strictmodes_blocked() { # 调用方已确认不通过；设 blocked 并打印引导
  _EXEC_STEP_STATE="blocked"
  _exec_detail "家目录 $(_exec_target_home) 权限 ${_EXEC_HOME_MODE:-无法确认} 对组/其他人可写，SSH 的 StrictModes 会拒绝公钥登录，写了钥也登不上。搭子不自动改家目录权限；请先手动执行 chmod go-w $(_exec_target_home)（或 chmod 755 $(_exec_target_home)），确认无误后重跑这步。密码登录保持原样，没有做任何修改"
  echo "拒绝继续：家目录 $(_exec_target_home) 权限 ${_EXEC_HOME_MODE:-无法确认} 对组/其他人可写（g+w/o+w），sshd StrictModes 会拒绝公钥登录。"
  echo "搭子不自动改家目录权限。请手动执行：chmod go-w $(_exec_target_home)"
  echo "改完确认权限不再组/其他人可写后重跑这步；密码登录保持原样。"
}

# 追加一把公钥到 authorized_keys（粘贴/生成两条路径共用）：
# 读旧内容必须查 cat 状态——读失败当空文件覆盖会丢掉全部旧钥；
# 写后回读计数：可用公钥数须恰为旧数+1 且新钥整行在文件里，
# 对不上返回 1（调用方标未确认、保留密码登录，不冒充成功）。
# 返回 0 已追加并核对；3 新钥已在文件里未重复添加；1 失败。
_EXEC_AK_APPEND_STAGE=""
_exec_ak_append_key() { # file key
  local f="$1" key="$2" content="" old_n new_n
  _EXEC_AK_APPEND_STAGE="read"
  _exec_ak_write_path_safe || return 1
  if [ -f "$f" ] && grep -Fxq "$key" "$f" 2>/dev/null; then return 3; fi
  old_n=$(_exec_ak_file_count_usable "$f")
  case "$old_n" in ''|*[!0-9]*) return 1 ;; esac
  if [ -f "$f" ]; then
    content=$(cat "$f" 2>/dev/null) || return 1
  fi
  [ -n "$content" ] && content="${content}"$'\n'
  content="${content}${key}"$'\n'
  _EXEC_AK_APPEND_STAGE="write"
  _exec_write_file "$f" "ssh-pubkey" 600 "$content" || return 1
  _EXEC_AK_APPEND_STAGE="verify"
  grep -Fxq "$key" "$f" 2>/dev/null || return 1
  new_n=$(_exec_ak_file_count_usable "$f")
  [ "$new_n" = "$((old_n + 1))" ] || return 1
  return 0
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
# 改前记录真实入口 unit 与原状态（active/enabled 两维）：active+
# disabled 的服务/socket 中途被停或重启后，既不 active 也不 enabled，
# 只按当时状态找恢复目标会找不到、入口拉不起来。回滚与安全网一律
# 用记录值 restart 该 unit，只恢复运行状态，绝不 enable/disable，
# 原 disabled 保持 disabled。挂安全网前捕获，状态文件同步落盘。
_EXEC_SSH_ENTRY_UNIT=""; _EXEC_SSH_ENTRY_ENABLED=""; _EXEC_SSH_ENTRY_ACTIVE=""
_exec_ssh_unit_enabled_state() { # unit -> enabled|disabled|其他原值|unknown
  local v
  v=$(systemctl is-enabled "$1" 2>/dev/null | head -n1 | tr -d ' \r')
  case "$v" in
    enabled|disabled|masked|static|indirect|generated|transient|alias) printf '%s' "$v" ;;
    *) printf '%s' unknown ;;
  esac
}
_exec_ssh_entry_capture() {
  local unit="" u
  _EXEC_SSH_ENTRY_UNIT=""; _EXEC_SSH_ENTRY_ENABLED=""; _EXEC_SSH_ENTRY_ACTIVE=""
  # 优先实际 active 的 unit，不按模式猜：socket enabled 但没在
  # 监听、service 实际 active（手动拉起）时入口是 service，记
  # socket 会在恢复时停掉真入口；socket 实际 active 时入口是
  # socket（service 是它激活的，恢复停 service 重启 socket）。
  # 两者都不 active 才按模式/enabled 找恢复目标。
  unit=$(_exec_ssh_active_socket_unit) || unit=""
  if [ -z "$unit" ]; then
    unit=$(_exec_ssh_active_service_unit) || unit=""
  fi
  if [ -z "$unit" ] && [ "$(_exec_ssh_socket_mode)" = "yes" ]; then
    for u in ssh.socket sshd.socket; do
      if [ "$(_exec_ssh_unit_enabled_state "$u")" = "enabled" ]; then unit="$u"; break; fi
    done
    [ -n "$unit" ] || unit=$(_exec_ssh_socket_unit_known) || unit=""
  elif [ -z "$unit" ]; then
    for u in ssh.service sshd.service; do
      if [ "$(_exec_ssh_unit_enabled_state "$u")" = "enabled" ]; then unit="$u"; break; fi
    done
  fi
  case "$unit" in
    ssh.service|sshd.service|ssh.socket|sshd.socket) ;;
    *) return 1 ;;
  esac
  _EXEC_SSH_ENTRY_UNIT="$unit"
  _EXEC_SSH_ENTRY_ENABLED=$(_exec_ssh_unit_enabled_state "$unit")
  if _exec_ssh_unit_active "$unit"; then _EXEC_SSH_ENTRY_ACTIVE=yes; else _EXEC_SSH_ENTRY_ACTIVE=no; fi
  return 0
}
_exec_ssh_entry_recorded() { # 有改前记录的真实 unit 才真
  case "${_EXEC_SSH_ENTRY_UNIT:-}" in
    ssh.service|sshd.service|ssh.socket|sshd.socket) return 0 ;;
    *) return 1 ;;
  esac
}
# 按记录 unit 生效：socket 先停 service 再 restart socket；service
# 直接 restart。只动运行状态，不碰开机自启（保留原 disabled）。
_exec_ssh_entry_apply() {
  _exec_ssh_entry_recorded || return 1
  local unit="$_EXEC_SSH_ENTRY_UNIT" svc
  systemctl daemon-reload >/dev/null 2>&1 || return 1
  case "$unit" in
    *.socket)
      svc=$(_exec_ssh_active_service_unit) && { systemctl stop "$svc" >/dev/null 2>&1 || return 1; }
      ;;
  esac
  systemctl restart "$unit" >/dev/null 2>&1 || return 1
  _exec_ssh_unit_active "$unit"
}
# reload 分模式：有 active service 就 reload 它——socket 模式下
# service 已被激活时新连接由它处理，只看 socket active 就报成功
# 是假成功（新配置没生效）；只有 socket active、service 没被
# 激活时新连接才直接读新配置，不硬拉 service；两者都不 active
# 如实失败不擅自启动。有改前记录时例外：记录 unit 已被停
# （回滚场景）且无 active service 时按记录拉起，否则
# active+disabled 原入口恢复等于没恢复。
_exec_ssh_reload() {
  local svc
  svc=$(_exec_ssh_active_service_unit) && { systemctl reload "$svc" 2>/dev/null; return $?; }
  if _exec_ssh_entry_recorded; then
    case "$_EXEC_SSH_ENTRY_UNIT" in
      *.socket)
        _exec_ssh_unit_active "$_EXEC_SSH_ENTRY_UNIT" && return 0
        _exec_ssh_entry_apply; return $? ;;
      *)
        _exec_ssh_entry_apply; return $? ;;
    esac
  fi
  _exec_ssh_active_socket_unit >/dev/null && return 0
  return 1
}
# 改监听（端口/ListenStream）统一生效：socket 模式先停 service
# 再 restart socket 并验证 active；service 模式必须 restart service
# 不能 reload：sshd reload(HUP) 不新增/不撤销监听端口（AWS 真机实证：
# 双监听 reload 后新端口不监听、回滚 reload 后旧端口也读不到）。
# restart 不断现有会话（KillMode=process）。
_exec_ssh_restart_apply() {
  # 有改前记录先按记录 unit 生效（active+disabled 中途停服也拉得起，
  # 且不改开机自启）；无记录才按当时 active/enabled 猜模式。
  if _exec_ssh_entry_recorded; then
    _exec_ssh_entry_apply; return $?
  fi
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
# 安全网恢复命令里的同口径生效片段（独立 sh 执行，设 _a=ok/fail）。
# 模式判定与 _exec_ssh_socket_mode 同口径：任一 socket active，或
# socket enabled 且 service 未 enabled，即 socket 模式（socket 当前
# inactive 也走 socket 分支，先 daemon-reload、停两个 service、
# restart socket）；只看 is-active 会在 socket 停着时误走 service。
# 两 socket 都 active 时只取第一个（与 _exec_ssh_active_socket_unit
# 同口径），后一个不覆盖先取的。
_exec_ssh_apply_cmd() { # [记录unit]：传记录才只 restart 记录 unit（保留原自启）
  local _unit="${1:-}"
  case "$_unit" in
    ssh.socket|sshd.socket)
      printf '%s' "_a=fail; systemctl daemon-reload 2>/dev/null; systemctl stop ssh.service 2>/dev/null; systemctl stop sshd.service 2>/dev/null; if systemctl restart $_unit 2>/dev/null && [ \"\$(systemctl is-active $_unit 2>/dev/null)\" = active ]; then _a=ok; fi"
      return 0 ;;
    ssh.service|sshd.service)
      printf '%s' "_a=fail; systemctl daemon-reload 2>/dev/null; if systemctl restart $_unit 2>/dev/null && [ \"\$(systemctl is-active $_unit 2>/dev/null)\" = active ]; then _a=ok; fi"
      return 0 ;;
  esac
  # 无记录（旧状态/未知入口）：按恢复当时 active/enabled 判定兜底
  # shellcheck disable=SC2016 # 字面片段在恢复时由独立 sh 执行，此处不展开
  printf '%s' '_a=fail; _sock=""; _sock_act=""; _sock_en=""; _svc_en=""; for _u in ssh.socket sshd.socket; do if [ "$_sock_act" != yes ] && [ "$(systemctl is-active "$_u" 2>/dev/null)" = active ]; then _sock="$_u"; _sock_act=yes; elif [ "$_sock_act" != yes ] && [ "$(systemctl is-enabled "$_u" 2>/dev/null)" = enabled ]; then _sock_en=yes; [ -n "$_sock" ] || _sock="$_u"; fi; done; for _u in ssh.service sshd.service; do [ "$(systemctl is-enabled "$_u" 2>/dev/null)" = enabled ] && _svc_en=yes; done; if [ -n "$_sock" ] && { [ "$_sock_act" = yes ] || { [ "$_sock_en" = yes ] && [ "$_svc_en" != yes ]; }; }; then systemctl daemon-reload 2>/dev/null; systemctl stop ssh.service 2>/dev/null; systemctl stop sshd.service 2>/dev/null; if systemctl restart "$_sock" 2>/dev/null && [ "$(systemctl is-active "$_sock" 2>/dev/null)" = active ]; then _a=ok; fi; elif [ "$(systemctl is-active ssh.service 2>/dev/null)" = active ] || [ "$(systemctl is-enabled ssh.service 2>/dev/null)" = enabled ]; then systemctl restart ssh.service 2>/dev/null && [ "$(systemctl is-active ssh.service 2>/dev/null)" = active ] && _a=ok; elif [ "$(systemctl is-active sshd.service 2>/dev/null)" = active ] || [ "$(systemctl is-enabled sshd.service 2>/dev/null)" = enabled ]; then systemctl restart sshd.service 2>/dev/null && [ "$(systemctl is-active sshd.service 2>/dev/null)" = active ] && _a=ok; fi'
}

# sshd -t 语法核验统一入口：Ubuntu/Debian 的 ssh.service 带
# RuntimeDirectory=sshd，停 service 时 systemd 会清掉 /run/sshd；
# socket 模式恢复先停 service 再 restart socket，service 未被新连接
# 拉起前 sshd -t 会因缺 privilege separation 目录失败（7.0.0 真机
# 恢复实际成功却判 unverified 的根因）。核验前补回该运行目录
# （与 service 启动时 systemd 建的同路径同权限）再验，验的仍是
# 配置本身，不放宽判定。目录已在而 -t 仍失败则如实失败。
_exec_sshd_syntax_ok() {
  local sshd_bin privsep
  sshd_bin=$(command -v sshd 2>/dev/null || printf '%s' /usr/sbin/sshd)
  "$sshd_bin" -t 2>/dev/null && return 0
  privsep=$(sysroot_path /run/sshd)
  [ -d "$privsep" ] && return 1
  mkdir -p "$privsep" 2>/dev/null && chmod 755 "$privsep" 2>/dev/null || return 1
  "$sshd_bin" -t 2>/dev/null
}
# 安全网恢复命令里的同口径 sshd -t 片段（独立 sh 执行，设 _t=ok/fail）
_exec_sshd_syntax_cmd() {
  local privsep
  privsep=$(sysroot_path /run/sshd)
  # shellcheck disable=SC2016 # 字面片段在恢复时由独立 sh 执行，此处不展开
  printf '%s' "_t=fail; _sshd=\$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd); if \"\$_sshd\" -t 2>/dev/null; then _t=ok; elif [ ! -d '$privsep' ] && mkdir -p '$privsep' 2>/dev/null && chmod 755 '$privsep' 2>/dev/null && \"\$_sshd\" -t 2>/dev/null; then _t=ok; fi"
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
  _EXEC_SSH_ENTRY_UNIT=""; _EXEC_SSH_ENTRY_ENABLED=""; _EXEC_SSH_ENTRY_ACTIVE=""
  _EXEC_ROLLBACK_VERIFIED=""
  _EXEC_CHAIN_EXTRA_MISSING=""
}

# 本机是否有全局 IPv4：纯 IPv6 机器只要求 IPv6 监听，不误杀；
# 读不到证据时按有 IPv4 处理（宁可回滚，不放行 IPv4 连不上的假成功）
_exec_has_global_ipv4() {
  local out
  out=$(ip -4 -o addr show scope global 2>/dev/null) || return 0
  [ -n "$out" ]
}
# IPv6 两种禁用不是一回事，必须分开判：
# - ipv6.disable=1 内核启动参数：协议栈整个不存在
#   （/proc/sys/net/ipv6 缺失、ip6tables 地址族不支持），重启
#   后仍禁用，落盘/重启类判定可跳过 v6 要求。
# - disable_ipv6=1 运行时 sysctl：协议栈在、只是各接口当前
#   禁用，可再打开且未必落盘；当前状态类判定可跳过 v6
#   missing，落盘/重启类判定（已保存规则、already_ok、启用
#   成功、快照恢复）不得只凭它跳过，只认内核缺失。
# 读不到（目录在但文件缺失/不可读）不算禁用，不跳过。
_exec_ipv6_kernel_disabled() {
  [ ! -d "$(sysroot_path /proc/sys/net/ipv6)" ]
}
_exec_ipv6_disabled() { # 当前不可用：内核缺失或 sysctl 禁用
  local base v
  base=$(sysroot_path /proc/sys/net/ipv6)
  [ -d "$base" ] || return 0
  v=$(tr -d ' \r' 2>/dev/null < "$base/conf/all/disable_ipv6")
  [ "$v" = "1" ]
}
# 实际监听检查：ss -tln 按地址族核对，回环监听一律不算对外可达。
# 模式 $2：auto（默认，有全局 IPv4 须非回环 v4；纯 v6 须非回环 v6）、
# both（双栈：v4 同 auto，另在有全局 IPv6 且未禁用时须非回环 v6）、
# any（任一非回环族在听即可）、absent（全部端口都无非回环监听
# 才通过，多旧端口逐个查关净，任一还在听返回 2）。
# [::] 单独不算 v4（Ubuntu ssh.socket BindIPv6Only=ipv6-only 下
# IPv4 会 refused，li 真机实锤）。返回 0 通过；1 ss 读不到；2 确证缺失。
_exec_ssh_listen_check() {
  local expected="$1" mode="${2:-auto}" out rc addrs p need_v4=yes need_v6=no
  case ",$expected," in
    *",unknown,"*|",," ) return 1 ;;
  esac
  case "$expected" in *[!0-9,]*) return 1 ;; esac
  command -v ss >/dev/null 2>&1 || return 1
  out=$(ss -tln 2>/dev/null); rc=$?
  [ "$rc" -eq 0 ] && [ -n "$out" ] || return 1
  _exec_has_global_ipv4 || need_v4=no
  if [ "$mode" = "both" ] && [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ] && ! _exec_ipv6_disabled; then
    need_v6=yes
  fi
  addrs=$(printf '%s\n' "$out" | awk 'NR>1 {
      for (i=1; i<=NF; i++) if ($i ~ /:[0-9]+$/) { print $i; break }
    }')
  [ -n "$addrs" ] || return 1
  local old_ifs="${IFS-$' \t\n'}"
  IFS=','
  # shellcheck disable=SC2206
  local want_ports=($expected)
  IFS="$old_ifs"
  for p in "${want_ports[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    # 每端口分类：v4=非回环 IPv4 在听，v6=非回环 IPv6 在听
    local _cls
    _cls=$(printf '%s\n' "$addrs" | awk -v p=":$p" '
      substr($0, length($0)-length(p)+1) == p {
        a=substr($0,1,length($0)-length(p))
        if (a=="0.0.0.0" || a=="*") v4=1
        else if (a ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && a !~ /^127\./) v4=1
        else if (a=="[::]") v6=1
        else if (a ~ /^\[.*\]$/ && a!="[::1]" && a !~ /^\[fe[89ab]/) v6=1
      } END { printf "%s%s", (v4?"4":""), (v6?"6":"") }')
    case "$mode" in
      absent)
        [ -z "$_cls" ] || return 2 ;;
      any)
        [ -n "$_cls" ] || return 2 ;;
      both)
        if [ "$need_v4" = "yes" ]; then case "$_cls" in *4*) ;; *) return 2 ;; esac; fi
        if [ "$need_v6" = "yes" ]; then case "$_cls" in *6*) ;; *) return 2 ;; esac; fi
        if [ "$need_v4" != "yes" ] && [ "$need_v6" != "yes" ]; then
          [ -n "$_cls" ] || return 2
        fi ;;
      *)
        if [ "$need_v4" = "yes" ]; then
          case "$_cls" in *4*) ;; *) return 2 ;; esac
        else
          case "$_cls" in *6*) ;; *) return 2 ;; esac
        fi ;;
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
  [ "$_EXEC_SSH_SECOND_CONN" = "yes" ] || missing="${missing:+$missing、}新连接验证"
  [ "$_EXEC_SSH_TIMER_VERIFIED" = "yes" ] || missing="${missing:+$missing、}限时恢复已验证"
  [ "$_EXEC_SSH_TIMER_CANCELLED" = "yes" ] || missing="${missing:+$missing、}确认后取消限时恢复"
  [ -n "${_EXEC_CHAIN_EXTRA_MISSING:-}" ] && missing="${missing:+$missing、}$_EXEC_CHAIN_EXTRA_MISSING"
  if [ -z "$missing" ]; then
    _EXEC_STEP_STATE="success_verified"
    _EXEC_STEP_DETAIL="SSH 验证全过（语法、实际配置、实际监听、新连接、安全网）"
    echo "SSH 验证全过（语法、实际配置、实际监听、新连接、安全网已取消），标已完成并验证。"
  else
    _EXEC_STEP_STATE="unknown"
    _EXEC_STEP_DETAIL="SSH 改动已生效但验证未齐，缺：$missing"
    echo "注意：SSH 改动已生效，但验证还没齐（缺：$missing），不标已完成验证，标未确认。"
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

# 来源/目标重叠判定（与 commands.sh VPSCMD_UFW_OVERLAP_AWK 同逻辑，改一处须同步另一处）：
# ov_overlap 1=重叠 0=不重叠 -1=无法判定；ov_covers 1=完全覆盖。
_EXEC_UFW_OVERLAP_AWK='function ov_any(s) { return (s=="" || s=="any" || s=="Anywhere" || s=="Anywhere (v6)" || s=="0.0.0.0/0" || s=="::/0") }
function ov_is4(s) { return (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) }
function ov_is6(s) { return (index(s,":")>0 && s ~ /^[0-9A-Fa-f:.]+(\/[0-9]+)?$/) }
function ov4_range(s,   n,a,p,o,i,addr,blk,lo) {
  n=split(s,a,"/"); p=(n==2 ? a[2]+0 : 32)
  if (p<0 || p>32) return ""
  if (split(a[1],o,".")!=4) return ""
  addr=0
  for (i=1;i<=4;i++) { if (o[i] !~ /^[0-9]+$/ || o[i]+0>255) return ""; addr=addr*256+o[i] }
  blk=2^(32-p); lo=int(addr/blk)*blk
  return lo " " (lo+blk-1) " " p
}
function ov6_parse(s,   n,a,p,addr,halves,nh,lg,rg,nl,nr,i,g,gn,hex,part,v4o) {
  n=split(s,a,"/"); p=(n==2 ? a[2]+0 : 128)
  if (p<0 || p>128) return ""
  addr=tolower(a[1])
  if (addr ~ /\./) {
    n=split(addr,halves,":")
    if (split(halves[n],v4o,".")!=4) return ""
    for (i=1;i<=4;i++) if (v4o[i] !~ /^[0-9]+$/ || v4o[i]+0>255) return ""
    halves[n]=sprintf("%x:%x", v4o[1]*256+v4o[2], v4o[3]*256+v4o[4])
    addr=halves[1]; for (i=2;i<=n;i++) addr=addr ":" halves[i]
  }
  nh=split(addr,halves,"::")
  if (nh>2) return ""
  nl=0; nr=0; gn=0
  if (nh==2) {
    if (halves[1]!="") nl=split(halves[1],lg,":")
    if (halves[2]!="") nr=split(halves[2],rg,":")
    if (nl+nr>8) return ""
    for (i=1;i<=nl;i++) g[++gn]=lg[i]
    for (i=nl+nr+1;i<=8;i++) g[++gn]="0"
    for (i=1;i<=nr;i++) g[++gn]=rg[i]
  } else {
    gn=split(addr,g,":")
  }
  if (gn!=8) return ""
  hex=""
  for (i=1;i<=8;i++) {
    if (g[i] !~ /^[0-9a-f]{1,4}$/) return ""
    part=g[i]; while (length(part)<4) part="0" part
    hex=hex part
  }
  return hex " " p
}
function ov6_bitcmp(h1,h2,bits,   full,rem,i,d1,d2,div) {
  full=int(bits/4); rem=bits%4
  if (substr(h1,1,full)!=substr(h2,1,full)) return 0
  if (rem==0) return 1
  d1=index("0123456789abcdef",substr(h1,full+1,1))-1
  d2=index("0123456789abcdef",substr(h2,full+1,1))-1
  div=2^(4-rem)
  return (int(d1/div)==int(d2/div))
}
function ov_overlap(a,b,   ra,rb,x,y) {
  if (a==b) return 1
  if (ov_is4(a) && ov_is4(b)) {
    ra=ov4_range(a); rb=ov4_range(b); if (ra=="" || rb=="") return -1
    split(ra,x," "); split(rb,y," ")
    return (x[1]<=y[2] && y[1]<=x[2]) ? 1 : 0
  }
  if (ov_is6(a) && ov_is6(b)) {
    ra=ov6_parse(a); rb=ov6_parse(b); if (ra=="" || rb=="") return -1
    split(ra,x," "); split(rb,y," ")
    return ov6_bitcmp(x[1],y[1],(x[2]<y[2]?x[2]:y[2]))
  }
  if ((ov_is4(a) && ov_is6(b)) || (ov_is6(a) && ov_is4(b))) return 0
  return -1
}
function ov_covers(a,b,   ra,rb,x,y) {
  if (a==b) return 1
  if (ov_is4(a) && ov_is4(b)) {
    ra=ov4_range(a); rb=ov4_range(b); if (ra=="" || rb=="") return -1
    split(ra,x," "); split(rb,y," ")
    return (x[1]<=y[1] && y[2]<=x[2]) ? 1 : 0
  }
  if (ov_is6(a) && ov_is6(b)) {
    ra=ov6_parse(a); rb=ov6_parse(b); if (ra=="" || rb=="") return -1
    split(ra,x," "); split(rb,y," ")
    if (x[2]>y[2]) return 0
    return ov6_bitcmp(x[1],y[1],x[2])
  }
  if ((ov_is4(a) && ov_is6(b)) || (ov_is6(a) && ov_is4(b))) return 0
  return -1
}
function ov_dims_overlap(s1,d1,i1,s2,d2,i2,   r,unk) {
  if (i1!="" && i2!="" && i1!=i2) return 0
  unk=0
  if (!ov_any(s1) && !ov_any(s2)) { r=ov_overlap(s1,s2); if (r==0) return 0; if (r<0) unk=1 }
  if (!ov_any(d1) && !ov_any(d2)) { r=ov_overlap(d1,d2); if (r==0) return 0; if (r<0) unk=1 }
  return unk ? -1 : 1
}
function ov_dims_covers(s1,d1,i1,s2,d2,i2,   r,unk) {
  if (i1!="" && i1!=i2) return 0
  unk=0
  if (!ov_any(s1)) { if (ov_any(s2)) return 0; r=ov_covers(s1,s2); if (r==0) return 0; if (r<0) unk=1 }
  if (!ov_any(d1)) { if (ov_any(d2)) return 0; r=ov_covers(d1,d2); if (r==0) return 0; if (r<0) unk=1 }
  return unk ? -1 : 1
}'
# 多行 awk 程序压成单行（安全网 restore_cmd 逐行存储，片段必须单行）：
# 每行补分号再折叠，函数/块结构不变；else 前的分号在 awk 里恒为
# 语法错，折叠时去掉（被压程序的字符串/正则里不得含 ;else）。
_exec_awk_oneline() { # awk_program
  printf '%s' "$1" | awk '{ gsub(/^[ \t]+|[ \t]+$/, ""); if ($0 != "") printf "%s;", $0 }' | sed 's/{;/{/g; s/;;*/;/g; s/;else/ else/g'
}
# UFW 精确放行核对：必须是入站 ALLOW/LIMIT 且来源 Anywhere（v4 或 v6），
# ALLOW OUT / 指定来源 / 子串端口都不算新 SSH 入口已放行
# 返回 0=首条相关规则 ALLOW/LIMIT，1=确证无相关规则，
# 2=UFW 状态读不到（命令失败/无 Status 行，绝不当无规则），
# 3=被更靠前 DENY/REJECT 遮蔽。调用方须区分 1 与 2/3。
_exec_ufw_allow_in_anywhere() { # port [proto] [v6only]：默认只认 IPv4 行
  local _proto="${2:-tcp}" _v6="${3:-}" _st _rc
  command -v ufw >/dev/null 2>&1 || return 2
  _st=$(LC_ALL=C ufw status numbered 2>/dev/null); _rc=$?
  if [ "$_rc" -ne 0 ] || ! printf '%s\n' "$_st" | grep -q '^Status: '; then
    _st=$(LC_ALL=C ufw status 2>/dev/null); _rc=$?
  fi
  if [ "$_rc" -ne 0 ] || ! printf '%s\n' "$_st" | grep -q '^Status: '; then
    return 2
  fi
  # 与 commands.sh 共用首匹配解析（IPv4和IPv6两边分别验证，口径一致）
  if declare -F vpscmd_ufw_parse_rules >/dev/null 2>&1; then
    printf '%s\n' "$_st" | vpscmd_ufw_parse_rules "$1" "$_proto" active "$_v6" >/dev/null
    return $?
  fi
  local _tgt="$1(/$_proto)?"
  [ "$1" = "22" ] && [ "$_proto" = "tcp" ] && _tgt="($1(/tcp)?|OpenSSH|ssh)"
  if [ "$_v6" = "v6only" ]; then
    if printf '%s\n' "$_st" | grep -Eq "(^|\][[:space:]]*)${_tgt}[[:space:]]+\(v6\)[[:space:]]+(DENY|REJECT)( IN)?[[:space:]]+Anywhere \(v6\)([[:space:]]+#.*)?[[:space:]]*$"; then return 3; fi
    printf '%s\n' "$_st" | grep -Eq "(^|\][[:space:]]*)${_tgt}[[:space:]]+\(v6\)[[:space:]]+(ALLOW|LIMIT)( IN)?[[:space:]]+Anywhere \(v6\)([[:space:]]+#.*)?[[:space:]]*$"
  else
    if printf '%s\n' "$_st" | grep -Eq "(^|\][[:space:]]*)${_tgt}[[:space:]]+(DENY|REJECT)( IN)?[[:space:]]+Anywhere([[:space:]]+#.*)?[[:space:]]*$"; then return 3; fi
    printf '%s\n' "$_st" | grep -Eq "(^|\][[:space:]]*)${_tgt}[[:space:]]+(ALLOW|LIMIT)( IN)?[[:space:]]+Anywhere([[:space:]]+#.*)?[[:space:]]*$"
  fi
}

# 共享分类（B2）：anywhere|restricted-only|none|blocked|unknown。
# 来源限定放行是 restricted-only，绝不据此补全来源 allow 扩大访问；
# 保留限制、靠新连接验证。直接用 commands.sh 的共享分类器
# vpscmd_ufw_parse_classify（同一首匹配口径），exec 侧不再二次
# awk 重扫；分类器不可用时判 unknown，绝不判 none 去补 anywhere。
# commands 分类器暂不认「目标限定」形式（To 列带目标地址，如
# 10.0.0.5 22/tcp ALLOW IN Anywhere），分类为 none 时 exec 侧
# 补判这一形式为 restricted-only，同样不得补 anywhere 扩大。
_exec_ufw_target_limited_scan() { # port proto v6only；stdin=status 输出
  awk -v port="$1" -v proto="$2" -v v6="$3" '
    function covers(tgt,   base,pp,n,parts,rp,i,seg) {
      if ((tgt=="OpenSSH" || tgt=="ssh") && port==22 && proto=="tcp") return 1
      base=tgt; pp=""
      if (base ~ /\/(tcp|udp)$/) { pp=substr(base, length(base)-2, 3); base=substr(base, 1, length(base)-4) }
      else if (base ~ /\//) return 0
      if (pp!="" && pp!=proto) return 0
      if (base ~ /^[0-9]+$/) return (base+0==port+0)
      if (base ~ /^[0-9]+:[0-9]+$/) { split(base, parts, ":"); return (parts[1]+0<=port+0 && port+0<=parts[2]+0) }
      if (base ~ /,/) {
        n=split(base, parts, ",")
        for (i=1;i<=n;i++) {
          seg=parts[i]
          if (seg ~ /^[0-9]+$/ && seg+0==port+0) return 1
          if (seg ~ /^[0-9]+:[0-9]+$/) { split(seg, rp, ":"); if (rp[1]+0<=port+0 && port+0<=rp[2]+0) return 1 }
        }
      }
      return 0
    }
    {
      line=$0; sub(/[[:space:]]#.*$/, "", line)
      sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", line); $0=line
      ai=0
      for (i=1;i<=NF;i++) if ($i=="ALLOW"||$i=="LIMIT"||$i=="DENY"||$i=="REJECT") { ai=i; break }
      if (ai==0) next
      if ($ai!="ALLOW" && $ai!="LIMIT") next
      if ($(ai+1)=="OUT" || $(ai+1)=="FWD") next
      src=""; ss=ai+1; if ($(ai+1)=="IN") ss=ai+2
      for (i=ss;i<=NF;i++) src=src (src==""?"":" ") $i
      isv6=(src=="Anywhere (v6)")
      cov=0; dest=0
      for (i=1;i<ai;i++) {
        if ($i=="on") { i++; continue }
        if ($i=="(v6)") { isv6=1; continue }
        if ($i ~ /^\(.*\)$/) continue
        if (covers($i)) { cov=1; continue }
        dest=1; if ($i ~ /:/) isv6=1
      }
      if (!cov || !dest) next
      if (v6=="v6only" && !isv6) next
      if (v6!="v6only" && isv6) next
      found=1; exit
    }
    END { exit(found?0:1) }'
}
_exec_ufw_allow_class() { # port [proto] [v6only]
  local _port="$1" _proto="${2:-tcp}" _v6="${3:-}" _st _cls _rest
  command -v ufw >/dev/null 2>&1 || { echo unknown; return 0; }
  _st=$(LC_ALL=C ufw status numbered 2>/dev/null)
  if ! printf '%s\n' "$_st" | grep -q '^Status: '; then
    _st=$(LC_ALL=C ufw status 2>/dev/null)
  fi
  printf '%s\n' "$_st" | grep -q '^Status: ' || { echo unknown; return 0; }
  if ! declare -F vpscmd_ufw_parse_classify >/dev/null 2>&1; then
    echo unknown; return 0
  fi
  read -r _cls _rest <<< "$(printf '%s\n' "$_st" | vpscmd_ufw_parse_classify "$_port" "$_proto" active "$_v6")"
  case "$_cls" in
    anywhere|blocked) echo "$_cls"; return 0 ;;
    restricted-only)
      # 只有受限 DENY/REJECT（无存活放行）：默认入站 deny/reject 时
      # 入口等于封死判 blocked；默认 allow 时除被拒来源外仍可达，
      # 与 commands 分类器口径一致判 restricted-only，不误拦；
      # 默认策略读不到 unknown 停手。commands 界面仍用 kind 区分文案。
      case "$_rest" in
        deny*|reject*)
          local _def_in
          _def_in=$(LC_ALL=C ufw status verbose 2>/dev/null | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' | head -n1)
          case "$_def_in" in
            allow) echo restricted-only ;;
            deny|reject) echo blocked ;;
            *) echo unknown ;;
          esac ;;
        *) echo restricted-only ;;
      esac
      return 0 ;;
    none) ;;
    *) echo unknown; return 0 ;;
  esac
  if printf '%s\n' "$_st" | _exec_ufw_target_limited_scan "$_port" "$_proto" "$_v6"; then
    echo restricted-only
  else
    echo none
  fi
}

# UFW 已启用但当前 SSH 端口无有效放行 = 失联级危险（原机事故根因：
# sshd 监听 22、UFW 无 SSH 放行、默认 DROP）。doctor/首页/第7步共用。
# 返回 0=未启用或 anywhere 放行齐全，1=确证缺放行/被遮蔽（端口在
# _EXEC_UFW_SSH_DANGER），2=无法确认（绝不当正常），3=只有来源
# 限定放行（端口在 _EXEC_UFW_SSH_RESTRICTED，保留限制不补全来源，
# 须新连接验证，不当 anywhere 齐全也不当封死）。
_EXEC_UFW_SSH_DANGER=""; _EXEC_UFW_SSH_RESTRICTED=""; _EXEC_UFW_JUMP_STATE=""
_exec_ufw_jump_state() { # need_v6 yes/no -> ok|missing|unknown（detect 共用口径）
  if [ "${1:-no}" = "yes" ]; then detect_ufw_input_jump_state both
  else detect_ufw_input_jump_state v4; fi
}
_exec_ufw_ssh_allow_state() { # ports
  local ports="$1" p rc danger="" unknown=no need_v6=no st restricted="" cls
  _EXEC_UFW_SSH_DANGER=""; _EXEC_UFW_SSH_RESTRICTED=""; _EXEC_UFW_JUMP_STATE=""
  case "$ports" in ''|unknown|*[!0-9,]*) return 2 ;; esac
  command -v ufw >/dev/null 2>&1 || return 0
  st=$(LC_ALL=C ufw status 2>/dev/null | head -n1)
  case "$st" in
    'Status: inactive') return 0 ;;
    'Status: active') ;;
    *) return 2 ;;
  esac
  need_v6=$(_exec_ufw_need_v6)
  # INPUT 跳转缺失时 status 的 ALLOW 行不被遍历，不算有效放行
  _EXEC_UFW_JUMP_STATE=$(_exec_ufw_jump_state "$need_v6")
  case "$_EXEC_UFW_JUMP_STATE" in
    missing) danger="$ports" ;;
    unknown) unknown=yes ;;
  esac
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a plist=($ports)
  IFS="$old_ifs"
  for p in "${plist[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" || { unknown=yes; continue; }
    cls=$(_exec_ufw_allow_class "$p" tcp)
    case "$cls" in
      anywhere) ;;
      restricted-only) restricted="${restricted:+$restricted,}$p" ;;
      none|blocked) danger="${danger:+$danger,}$p" ;;
      *) unknown=yes ;;
    esac
    # 已有 v6 规则恒查：need_v6=no（sysctl 禁用/IPV6=no）只跳过
    # v6 missing，已有 DENY 遮蔽/受限/读不到仍 fail-closed，
    # sysctl 恢复后它们会真实生效。
    cls=$(_exec_ufw_allow_class "$p" tcp v6only)
    case "$cls" in
      anywhere) ;;
      restricted-only) case ",$restricted," in *",$p,"*) ;; *) restricted="${restricted:+$restricted,}$p" ;; esac ;;
      blocked) case ",$danger," in *",$p,"*) ;; *) danger="${danger:+$danger,}$p" ;; esac ;;
      none) if [ "$need_v6" = "yes" ]; then case ",$danger," in *",$p,"*) ;; *) danger="${danger:+$danger,}$p" ;; esac; fi ;;
      *) unknown=yes ;;
    esac
  done
  _EXEC_UFW_SSH_RESTRICTED="$restricted"
  if [ -n "$danger" ]; then _EXEC_UFW_SSH_DANGER="$danger"; return 1; fi
  [ "$unknown" = "yes" ] && return 2
  [ -n "$restricted" ] && return 3
  return 0
}
# 恢复/回滚顺序铁律：先加恢复后端口放行并逐条验证，才允许删旧放行。
# UFW 未启用时不写规则；已启用时任一端口加/验失败返回1，
# 调用方必须保留旧放行、不删。
_EXEC_UFW_ENSURE_RESTRICTED=""
_exec_ufw_ensure_ssh_allow() { # ports
  local ports="$1" p rc need_v6=no st fail=no cls4 cls6
  _EXEC_UFW_ENSURE_RESTRICTED=""
  case "$ports" in ''|unknown|*[!0-9,]*) return 2 ;; esac
  command -v ufw >/dev/null 2>&1 || return 0
  st=$(LC_ALL=C ufw status 2>/dev/null | head -n1)
  case "$st" in 'Status: inactive') return 0 ;; 'Status: active') ;; *) return 2 ;; esac
  need_v6=$(_exec_ufw_need_v6)
  _EXEC_UFW_JUMP_STATE=$(_exec_ufw_jump_state "$need_v6")
  if [ "$_EXEC_UFW_JUMP_STATE" != "ok" ]; then
    echo "警告：UFW 已启用但 INPUT 跳转链核验未通过（$_EXEC_UFW_JUMP_STATE），status 的 ALLOW 行可能不被遍历；补放行也证明不了入口通，停手保留原放行。手动核对 iptables -S INPUT（须有 -j ufw-before-input）与 ip6tables -S INPUT（须有 -j ufw6-before-input），不要关当前窗口。"
    return 1
  fi
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a plist=($ports)
  IFS="$old_ifs"
  for p in "${plist[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" || { fail=yes; continue; }
    # 已有 v6 规则恒查（DENY/受限不因 sysctl 禁用跳过，allow
    # 会扩大受限族）；need_v6=no 只跳过 v6 missing 的补齐。
    cls4=$(_exec_ufw_allow_class "$p" tcp)
    cls6=$(_exec_ufw_allow_class "$p" tcp v6only)
    case "$cls4/$cls6" in
      *blocked*|*unknown*) fail=yes; continue ;;
    esac
    if [ "$cls4" = "restricted-only" ] || [ "$cls6" = "restricted-only" ]; then
      # 来源限定：保留限制，绝不补全来源 allow；另一族确证无规则时
      # ufw allow 会同时扩大受限族，fail-closed 交人工按族处理。
      if [ "$cls4" = "none" ] || { [ "$cls6" = "none" ] && [ "$need_v6" = "yes" ]; }; then
        echo "警告：SSH $p/tcp 一族已有来源限定放行、另一族无放行，自动补放行会扩大受限族来源，已停手不补；请手动按族核对 ufw status numbered。"
        fail=yes; continue
      fi
      _EXEC_UFW_ENSURE_RESTRICTED="${_EXEC_UFW_ENSURE_RESTRICTED:+$_EXEC_UFW_ENSURE_RESTRICTED,}$p"
      continue
    fi
    if [ "$cls4" = "anywhere" ] && [ "$cls6" = "anywhere" ]; then continue; fi
    if [ "$cls4" = "anywhere" ] && [ "$need_v6" != "yes" ]; then continue; fi
    ufw allow "$p/tcp" >/dev/null 2>&1 || fail=yes
    _exec_ufw_allow_in_anywhere "$p" tcp; rc=$?; [ "$rc" -eq 0 ] || fail=yes
    if [ "$need_v6" = "yes" ]; then
      _exec_ufw_allow_in_anywhere "$p" tcp v6only; rc=$?; [ "$rc" -eq 0 ] || fail=yes
    fi
  done
  [ "$fail" = "no" ]
}
# 统一入口不变式守卫（全部路径共用）：UFW 已启用时，当前/恢复后
# SSH 端口必须有有效入站放行；缺放行/被遮蔽=封死（rc1），读不到=
# 无法确认（rc2，绝不当正常）。Docker 已发布端口可能绕过 UFW，
# 明示但不算 SSH 放行证据。
_EXEC_ENTRY_DOCKER_NOTE=""
_exec_entry_invariant_check() { # ports
  local rc; _EXEC_ENTRY_DOCKER_NOTE=""
  _exec_ufw_ssh_allow_state "$1"; rc=$?
  case ",${D_DOCKER_PUBLISHED:-}," in
    *",${1%%,*},"*|*":${1%%,*},"*|*":${1%%,*} "*)
      _EXEC_ENTRY_DOCKER_NOTE="Docker 已发布端口含 ${1%%,*}，可能绕过 UFW 常规规则；这不算 SSH 放行证据，仍须 UFW ALLOW 行。" ;;
    *)
      case "${D_DOCKER_PUBLISHED:-}" in ''|none|unknown) ;;
        *) _EXEC_ENTRY_DOCKER_NOTE="Docker 已发布端口 ${D_DOCKER_PUBLISHED} 可能绕过 UFW 常规规则，逐个确认来源限制；不算 SSH 放行证据。" ;;
      esac ;;
  esac
  return $rc
}
# 一键补放行：交互确认后加放行、逐条验证、再过不变式；非交互不改。
_exec_entry_fix_offer() { # ports
  local ports="$1" ans rc
  _exec_entry_invariant_check "$ports"; rc=$?
  [ "$rc" -eq 0 ] && { echo "SSH 入口放行已核对齐全。"; return 0; }
  if [ "$rc" -eq 2 ]; then
    echo "SSH 入口放行无法确认，不自动改；手动 ufw status numbered 核对 $ports 有 ALLOW 行。"
    return 2
  fi
  if [ "$rc" -eq 3 ]; then
    echo "SSH 端口 ${_EXEC_UFW_SSH_RESTRICTED} 已有来源限定放行：保留原有限制，不补全来源放行扩大访问；请从被允许的来源另开终端验证能登录。"
    return 3
  fi
  if [ "${_EXEC_UFW_JUMP_STATE:-}" = "missing" ]; then
    _exec_print_danger "严重警告：UFW 显示已启用且 status 有放行行，但 INPUT 没有 ufw-before-input 跳转，规则不被遍历，新连接会被 INPUT 策略拦，有失联风险。不要关当前窗口。" 2
    echo "补放行修不了跳转缺失。手动核对 iptables -S INPUT 与 ip6tables -S INPUT（须分别有 -j ufw-before-input / -j ufw6-before-input 跳转）；恢复跳转前不要关当前窗口，必要时用云控制台救援。"
    return 1
  fi
  _exec_print_danger "严重警告：UFW 已启用，但 SSH 端口 ${_EXEC_UFW_SSH_DANGER} 无有效放行，新连接会被拦，有失联风险。不要关当前窗口。" 2
  [ -n "$_EXEC_ENTRY_DOCKER_NOTE" ] && echo "  $_EXEC_ENTRY_DOCKER_NOTE"
  if ! _exec_is_tty; then
    echo "非交互不自动补放行。手动执行：ufw allow ${_EXEC_UFW_SSH_DANGER%%,*}/tcp，再另开终端验证能登录。"
    return 1
  fi
  _exec_print_option 1 "一键补放行 ${_EXEC_UFW_SSH_DANGER} 并验证（推荐，回车选它）" recommended
  _exec_print_option 2 "先不处理（保留警告，不要关当前窗口）"
  _exec_prompt '  请选择 [1-2]（回车默认 1）：'
  _exec_read_line || return 1
  ans="$_EXEC_READ_ANS"
  case "$ans" in ''|1) ;; *) echo "未补放行，严重警告保留。"; return 1 ;; esac
  if ! _exec_ufw_ensure_ssh_allow "$ports"; then
    _exec_print_danger "补放行加/验失败，警告保留；不要关当前窗口，手动 ufw status numbered 核对。" 2
    return 1
  fi
  _exec_entry_invariant_check "$ports"; rc=$?
  if [ "$rc" -ne 0 ]; then
    _exec_print_danger "补放行后不变式仍未通过（rc=$rc），警告保留；不要关当前窗口。" 2
    return 1
  fi
  _exec_print_success "已补放行并验证：SSH $ports 的 UFW ALLOW 行齐全。请另开终端登录一次确认，再关旧窗口。" 2
  _exec_hist "entry-invariant" "fix" "补放行 $ports 并验证"
  return 0
}

# 删 UFW 放行规则：按 status numbered 的编号逐条删原始规则，
# 不用 ufw delete allow <裸端口>——原规则可能是 allow 22（tcp+udp）、
# OpenSSH 应用名或带注释，裸端口规格对不上会删错/删不掉。
# 只删入站 ALLOW/LIMIT、来源 Anywhere 的 exact 端口/proto 规则；
# 裸端口/应用名/covering 归属不明保留明说，来源限定不动。
_exec_ufw_allow_rule_number() { # port [proto] [v4only|v6only] -> 第一条匹配规则编号
  LC_ALL=C ufw status numbered 2>/dev/null | awk -v port="$1" -v proto="${2:-tcp}" -v stack="${3:-}" '
    /^\[[[:space:]]*[0-9]+\]/ {
      line=$0; sub(/[[:space:]]#.*$/, "", line)
      num=line; sub(/^\[[[:space:]]*/, "", num); sub(/\].*$/, "", num)
      rest=line; sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", rest)
      n=split(rest, f, /[[:space:]]+/)
      tgt=f[1]; act=""
      for (i=1;i<=n;i++) if (f[i]=="ALLOW" || f[i]=="LIMIT") { act=f[i]; if (f[i+1]=="OUT" || f[i+1]=="FWD") act=""; break }
      if (act=="") next
      if (rest ~ /(^|[[:space:]])on[[:space:]]+[^[:space:]]+[[:space:]]+(ALLOW|LIMIT)([[:space:]]|$)/) next
      if (rest !~ / Anywhere( \(v6\))?[[:space:]]*$/) next
      isv6 = (f[2]=="(v6)" || rest ~ / Anywhere \(v6\)[[:space:]]*$/)
      if (stack=="v6only" && !isv6) next
      if (stack=="v4only" && isv6) next
      if (tgt==port"/"proto) { print num; exit }
    }'
}
# stack 空=IPv4和IPv6两边都删；v4only/v6only 只删该栈（改端口回滚只删本次新增栈，
# 原有栈绝不误删）。删后复查：目标栈确证无 ALLOW（rc=1）才算删净，
# 读不到（rc=2）/被遮蔽（rc=3）都不算删净。
# 保留扫描：exact 之外仍可能放行该端口的规则形式（裸端口/应用名/
# covering 范围多端口/全端口 Anywhere/来源或目标或接口限定 exact）。
# 只删 exact，保留的逐项明说，调用方据此标 partial 不宣称已删净。
_EXEC_UFW_DELETE_RETAINED=""
_EXEC_UFW_DELETE_DETAIL=""
_exec_ufw_delete_retained_scan() { # port proto stack -> 输出保留形式（active numbered）
  LC_ALL=C ufw status numbered 2>/dev/null | awk -v port="$1" -v proto="$2" -v stack="$3" '
    function covering(tgt,   base,pp,n,parts,rp,i,seg) {
      if ((tgt=="OpenSSH" || tgt=="ssh") && port==22 && proto=="tcp") return 1
      if (tgt=="Anywhere" || tgt=="(all)") return 1
      base=tgt; pp=""
      if (base ~ /\/(tcp|udp)$/) { pp=substr(base,length(base)-2,3); base=substr(base,1,length(base)-4) }
      else if (base ~ /\//) return 0
      if (pp!="" && pp!=proto) return 0
      if (base ~ /^[0-9]+$/) return (base+0==port+0)
      if (base ~ /^[0-9]+:[0-9]+$/) { split(base,parts,":"); return (parts[1]+0<=port+0 && port+0<=parts[2]+0) }
      if (base ~ /,/) { n=split(base,parts,","); for(i=1;i<=n;i++){seg=parts[i]; if(seg ~ /^[0-9]+$/ && seg+0==port+0) return 1; if(seg ~ /^[0-9]+:[0-9]+$/){split(seg,rp,":"); if(rp[1]+0<=port+0 && port+0<=rp[2]+0) return 1}} }
      return 0
    }
    function is_ip(t,   n,parts) {
      if (t ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) return 1
      if (t !~ /^[0-9A-Fa-f:.]+(\/[0-9]+)?$/) return 0
      n=split(t,parts,":"); return n>=3
    }
    /^\[[[:space:]]*[0-9]+\]/ {
      line=$0; sub(/[[:space:]]#.*$/, "", line)
      rest=line; sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", rest); $0=rest
      ai=0; act=""
      for (i=1;i<=NF;i++) if ($i=="ALLOW" || $i=="LIMIT") { act=$i; ai=i; break }
      if (ai==0) next
      if ($(ai+1)=="OUT" || $(ai+1)=="FWD") next
      src=""; ss=ai+1; if ($(ai+1)=="IN") ss=ai+2
      for (i=ss;i<=NF;i++) src=src (src==""?"":" ") $i
      isv6=0; cov=0; app=""; dest=""; iface=""; tgt=""
      for (i=1;i<ai;i++) {
        if ($i=="on") { iface=$(i+1); i++; continue }
        if ($i=="(v6)") { isv6=1; continue }
        if (is_ip($i)) { dest=$i; if ($i ~ /:/) isv6=1; continue }
        if (covering($i)) { cov=1; tgt=tgt (tgt==""?"":" ") $i; continue }
        if ($i ~ /^[0-9,:]+(\/(tcp|udp))?$/) continue
        app=app (app==""?"":" ") $i
      }
      if (src ~ /\(v6\)/ || src ~ /:/) isv6=1
      if (stack=="v6only" && !isv6) next
      if (stack=="v4only" && isv6) next
      anywhere_src=(src=="Anywhere" || src=="Anywhere (v6)")
      # exact 全来源规则是删除对象本身，不算保留
      if (tgt==port"/"proto && anywhere_src && iface=="" && dest=="" && app=="") next
      if (cov || app!="" || (dest!="" && tgt=="")) {
        form=tgt; if (app!="") form=form (form==""?"":" ") app
        if (form=="") form="(all)"
        if (!anywhere_src) form=form " 来源 " src
        if (dest!="") form=form " 目标 " dest
        if (iface!="") form=form " 接口 " iface
        print form
      }
    }'
}
# inactive 保留扫描：ufw show added 已保存规则（inactive 也列）
_exec_ufw_delete_retained_scan_added() { # port proto -> 输出保留形式
  LC_ALL=C ufw show added 2>/dev/null | awk -v port="$1" -v proto="$2" '
    function covering(tgt,   base,pp,n,parts,rp,i,seg) {
      if ((tgt=="OpenSSH" || tgt=="ssh") && port==22 && proto=="tcp") return 1
      base=tgt; pp=""
      if (base ~ /\/(tcp|udp)$/) { pp=substr(base,length(base)-2,3); base=substr(base,1,length(base)-4) }
      else if (base ~ /\//) return 0
      if (pp!="" && pp!=proto) return 0
      if (base ~ /^[0-9]+$/) return (base+0==port+0)
      if (base ~ /^[0-9]+:[0-9]+$/) { split(base,parts,":"); return (parts[1]+0<=port+0 && port+0<=parts[2]+0) }
      if (base ~ /,/) { n=split(base,parts,","); for(i=1;i<=n;i++){seg=parts[i]; if(seg ~ /^[0-9]+$/ && seg+0==port+0) return 1; if(seg ~ /^[0-9]+:[0-9]+$/){split(seg,rp,":"); if(rp[1]+0<=port+0 && port+0<=rp[2]+0) return 1}} }
      return 0
    }
    $1=="ufw" && ($2=="allow" || $2=="limit") {
      src="any"; dest="any"; tgt=""; pspec=""; app=""
      for (i=3;i<=NF;i++) {
        if ($i=="comment") break
        else if ($i=="from") { src=$(i+1); i++ }
        else if ($i=="to") { dest=$(i+1); i++ }
        else if ($i=="port") { tgt=$(i+1); i++ }
        else if ($i=="proto") { pspec=$(i+1); i++ }
        else if ($i=="app") { app=$(i+1); for (j=i+2;j<=NF;j++) app=app " " $j; break }
        else if ($i=="on") { iface=$(i+1); i++ }
        else if ($i=="in" || $i=="log" || $i=="log-all") continue
        else if (tgt=="" && app=="") tgt=$i
      }
      gsub(/^\x27|\x27$/, "", tgt); gsub(/^\x27|\x27$/, "", app)
      if (pspec!="" && pspec!=proto) next
      anywhere_src=(src=="any")
      if (tgt==port"/"proto && anywhere_src && dest=="any" && app=="") next
      if (tgt==port && pspec==proto && anywhere_src && dest=="any") next
      cov=(tgt!="" && covering(tgt))
      allports=(tgt=="" && app=="")
      if (cov || app!="" || allports) {
        form=(app!="" ? app : (allports ? "(all)" : tgt))
        if (!anywhere_src) form=form " 来源 " src
        if (dest!="any") form=form " 目标 " dest
        print form
      }
    }'
}
# inactive exact 已保存形式：输出 allow|limit（每行一个，去重）
_exec_ufw_exact_added_forms() { # port proto
  LC_ALL=C ufw show added 2>/dev/null | awk -v port="$1" -v proto="$2" '
    $1=="ufw" && ($2=="allow" || $2=="limit") {
      act=$2; src="any"; dest="any"; tgt=""; pspec=""
      for (i=3;i<=NF;i++) {
        if ($i=="comment") break
        else if ($i=="from") { src=$(i+1); i++ }
        else if ($i=="to") { dest=$(i+1); i++ }
        else if ($i=="port") { tgt=$(i+1); i++ }
        else if ($i=="proto") { pspec=$(i+1); i++ }
        else if ($i=="in" || $i=="log" || $i=="log-all") continue
        else if (tgt=="") tgt=$i
      }
      if (src!="any" || dest!="any") next
      if (tgt==port"/"proto || (tgt==port && pspec==proto)) print act
    }' | sort -u
}
_exec_ufw_delete_allow_rules() { # port [proto] [v4only|v6only]；只删 exact port/proto
  # rc 0=exact 已删净（retained 可能非空） 1=删除/复验失败
  #    2=状态读不到未删 3=inactive 单栈无法规格删未删
  local port="$1" proto="${2:-tcp}" stack="${3:-}" try=0 num st rc retained _form
  _EXEC_UFW_DELETE_RETAINED=""
  _EXEC_UFW_DELETE_DETAIL=""
  st=$(LC_ALL=C ufw status numbered 2>/dev/null); rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s\n' "$st" | grep -q '^Status: '; then
    _EXEC_UFW_DELETE_DETAIL="UFW 状态读不到，端口 $port/$proto exact 放行未删"
    echo "提醒：$_EXEC_UFW_DELETE_DETAIL；手动 ufw status numbered 核对删除。" >&2
    return 2
  fi
  if printf '%s\n' "$st" | grep -q '^Status: inactive'; then
    if [ -n "$stack" ]; then
      _EXEC_UFW_DELETE_DETAIL="UFW 未启用时规格删除无法只删 $stack 单栈，端口 $port/$proto exact 放行未删"
      echo "提醒：$_EXEC_UFW_DELETE_DETAIL。" >&2
      return 3
    fi
    if ! LC_ALL=C ufw show added >/dev/null 2>&1; then
      _EXEC_UFW_DELETE_DETAIL="UFW 已保存规则读不到（show added 失败），端口 $port/$proto exact 放行未删"
      echo "提醒：$_EXEC_UFW_DELETE_DETAIL。" >&2
      return 2
    fi
    for _form in $(_exec_ufw_exact_added_forms "$port" "$proto"); do
      if ! ufw --force delete "$_form" "$port/$proto" >/dev/null 2>&1; then
        _EXEC_UFW_DELETE_DETAIL="UFW 未启用时规格删除 $port/$proto（$_form）失败，exact 放行未删净"
        echo "提醒：$_EXEC_UFW_DELETE_DETAIL。" >&2
        return 1
      fi
    done
    if [ -n "$(_exec_ufw_exact_added_forms "$port" "$proto")" ]; then
      _EXEC_UFW_DELETE_DETAIL="UFW 未启用时 $port/$proto exact 已保存规则复验仍在，未删净"
      echo "提醒：$_EXEC_UFW_DELETE_DETAIL。" >&2
      return 1
    fi
    # 沉睡 v6 tuple 可能不在 show added 里（IPV6=no），逐文件复验 exact
    local _f _acl
    for _f in user.rules user6.rules; do
      if _exec_ufw_saved_tuples "$(sysroot_path "/etc/ufw/$_f")" 2>/dev/null \
           | awk -F'|' -v p="$port" -v pr="$proto" \
             '($1=="allow"||$1=="limit") && $2==pr && $3==p && ($4=="0.0.0.0/0"||$4=="::/0") && ($6=="0.0.0.0/0"||$6=="::/0") && $7=="in" {found=1} END{exit(found?0:1)}'; then
        _EXEC_UFW_DELETE_DETAIL="$_f 里 $port/$proto exact 已保存规则仍在（沉睡规则未删净）"
        echo "提醒：$_EXEC_UFW_DELETE_DETAIL。" >&2
        return 1
      fi
    done
    retained=$(_exec_ufw_delete_retained_scan_added "$port" "$proto" | sort -u | paste -sd, -)
    if [ -n "$retained" ]; then
      _EXEC_UFW_DELETE_RETAINED="$port/$proto 保留非exact规则:$retained"
      echo "提醒：端口 $port 的非 exact 放行规则（$retained，裸端口/应用名/范围多端口/全端口/限定形式）归属不明，保留未删；确认不要了手动 ufw show added 核对删除。"
    fi
    _EXEC_UFW_DELETE_DETAIL="端口 $port/$proto exact 已保存放行已删并复验"
    return 0
  fi
  while [ "$try" -lt 6 ]; do
    num=$(_exec_ufw_allow_rule_number "$port" "$proto" "$stack")
    [ -n "$num" ] || break
    try=$((try + 1))
    if ! ufw --force delete "$num" >/dev/null 2>&1; then
      _EXEC_UFW_DELETE_DETAIL="端口 $port/$proto exact 放行按编号删除失败，未删净"
      return 1
    fi
  done
  st=$(LC_ALL=C ufw status numbered 2>/dev/null); rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s\n' "$st" | grep -q '^Status: '; then
    _EXEC_UFW_DELETE_DETAIL="删除后 UFW 状态读不到，端口 $port/$proto exact 是否删净无法确认"
    return 2
  fi
  if [ -n "$(_exec_ufw_allow_rule_number "$port" "$proto" "$stack")" ]; then
    _EXEC_UFW_DELETE_DETAIL="端口 $port/$proto exact 放行复验仍在，未删净"
    return 1
  fi
  retained=$(_exec_ufw_delete_retained_scan "$port" "$proto" "$stack" | sort -u | paste -sd, -)
  if [ -n "$retained" ]; then
    _EXEC_UFW_DELETE_RETAINED="$port/$proto 保留非exact规则:$retained"
    echo "提醒：端口 $port 的非 exact 放行规则（$retained，裸端口/应用名/范围多端口/全端口/限定形式）归属不明，保留未删；确认不要了手动 ufw status numbered 核对删除。"
  fi
  _EXEC_UFW_DELETE_DETAIL="端口 $port/$proto exact 放行已删并复验"
  return 0
}
# 快照完成门删恢复前独有端口放行：exact 删净且无 retained 才宣称
# 已删除并返回 0；retained 非空/未删/读不到一律 partial 返回 1。
# P1-09 按族裁决：目标快照某族（user.rules=IPv4、user6.rules=
# IPv6）本就含该端口全来源 exact 放行时，那族是快照要保留的
# 业务规则不删；另一族不是业务规则照常删单族（删不掉/单栈
# 无法规格删就 partial 明说），不因单族保留放过双族。来源
# 限定形式不冒充 exact，照常删。快照某族读不到只保留该族、
# 另一族照常裁决，整体 partial。
_exec_snapshot_delete_old_port() { # port [target_dir]
  local p="$1" target_dir="${2:-}" rc _f _snap_file _stack
  local keep_v4=no keep_v6=no unknown_v4=no unknown_v6=no unknown_fam="" keep_note=""
  if [ -n "$target_dir" ]; then
    for _f in user.rules user6.rules; do
      _snap_file="$target_dir/files/etc/ufw/$_f"
      [ -e "$_snap_file" ] || continue
      if [ "$_f" = "user6.rules" ]; then _stack=v6only; else _stack=v4only; fi
      if [ ! -r "$_snap_file" ]; then
        unknown_fam="${unknown_fam:+$unknown_fam、}$_f"
        if [ "$_stack" = "v6only" ]; then unknown_v6=yes; else unknown_v4=yes; fi
        continue
      fi
      if _exec_ufw_saved_tuples "$_snap_file" 2>/dev/null \
           | awk -F'|' -v p="$p" \
             '($1=="allow"||$1=="limit") && $2=="tcp" && $3==p && ($4=="0.0.0.0/0"||$4=="::/0") && $5=="any" && ($6=="0.0.0.0/0"||$6=="::/0") && $7=="in" {found=1} END{exit(found?0:1)}'; then
        if [ "$_stack" = "v6only" ]; then keep_v6=yes; else keep_v4=yes; fi
        keep_note="${keep_note:+$keep_note、}$_f"
      fi
    done
  fi
  if [ "$keep_v4" = "yes" ] && [ "$keep_v6" = "yes" ] && [ -z "$unknown_fam" ]; then
    echo "目标快照 user.rules 与 user6.rules 本就含端口 $p 的全来源 exact 放行（业务规则），双族保留不删。"
    return 0
  fi
  if ! command -v ufw >/dev/null 2>&1; then
    if [ -n "$unknown_fam" ]; then
      echo "提醒：目标快照 $unknown_fam 读不到，无法确认端口 $p 该族是否为业务规则，保留不删，标部分完成；手动核对。" >&2
      return 1
    fi
    echo "UFW 未安装，恢复前独有端口 $p 无 UFW 放行可删。"
    return 0
  fi
  # 要删的族：既未保留业务规则、也未读不到的族；双族都删走
  # 无 stack 原路径；一族保留一族读不到时无族可删，partial。
  local del_stack="" del_label="IPv4和IPv6两边" del_v4=no del_v6=no
  [ "$keep_v4" = "no" ] && [ "$unknown_v4" = "no" ] && del_v4=yes
  [ "$keep_v6" = "no" ] && [ "$unknown_v6" = "no" ] && del_v6=yes
  if [ "$del_v4" = "no" ] && [ "$del_v6" = "no" ]; then
    echo "提醒：目标快照 $unknown_fam 读不到，无法确认端口 $p 该族是否为业务规则，该族保留不删${keep_note:+，$keep_note 业务规则已保留}，标部分完成；手动核对。" >&2
    return 1
  fi
  if [ "$del_v4" = "yes" ] && [ "$del_v6" = "no" ]; then
    del_stack=v4only; del_label="IPv4"
  elif [ "$del_v6" = "yes" ] && [ "$del_v4" = "no" ]; then
    del_stack=v6only; del_label="IPv6"
  fi
  if [ -n "$keep_note" ]; then
    echo "目标快照 $keep_note 本就含端口 $p 的全来源 exact 放行（业务规则），该族保留不删；另一族（$del_label）照常删恢复前独有放行。"
  fi
  _exec_ufw_delete_allow_rules "$p" tcp "$del_stack"; rc=$?
  if [ "$rc" -eq 0 ] && [ -z "${_EXEC_UFW_DELETE_RETAINED:-}" ] && [ -z "$unknown_fam" ]; then
    echo "已删除恢复前独有端口 $p 的 UFW 放行（$del_label，新连接验证后才删）${keep_note:+；$keep_note 业务规则已保留}。"
    return 0
  fi
  if [ -n "$unknown_fam" ]; then
    echo "提醒：目标快照 $unknown_fam 读不到，无法确认端口 $p 该族是否为业务规则，该族保留不删；另一族（$del_label）删除结果：${_EXEC_UFW_DELETE_DETAIL:-rc=$rc}${_EXEC_UFW_DELETE_RETAINED:+，保留规则仍可能放行（$_EXEC_UFW_DELETE_RETAINED）}。标部分完成，手动核对删除。" >&2
  elif [ "$rc" -eq 0 ]; then
    echo "提醒：恢复前独有端口 $p 的 $del_label exact 放行已删，但保留规则仍可能放行（$_EXEC_UFW_DELETE_RETAINED），不宣称已删净，标部分完成；手动核对删除。"
  else
    echo "提醒：恢复前独有端口 $p 的 $del_label 放行没删干净（${_EXEC_UFW_DELETE_DETAIL:-rc=$rc}）${keep_note:+，$keep_note 业务规则已保留}，保留不影响登录，标部分完成；手动核对删除。"
  fi
  return 1
}
# 安全网恢复命令里的同口径 UFW 撤销片段（独立 sh 执行）：
# 按编号逐条删原始规则，与 _exec_ufw_delete_allow_rules 同判定。
# OUT/FWD 都不是入站一律跳过；只删 exact 端口/tcp，裸端口/
# 应用名/范围多端口 covering 归属不明，保留不自动删。
_exec_ufw_delete_allow_cmd() { # port [v4only|v6only]；空=IPv4和IPv6两边
  local _stack="${2:-}"
  printf '%s' "while _n=\$(ufw status numbered 2>/dev/null | awk -v port=$1 -v stack=$_stack 'BEGIN{proto=\"tcp\"} /^\\[[[:space:]]*[0-9]+\\]/ { line=\$0; sub(/[[:space:]]#.*\$/, \"\", line); num=line; sub(/^\\[[[:space:]]*/, \"\", num); sub(/\\].*\$/, \"\", num); rest=line; sub(/^\\[[[:space:]]*[0-9]+\\][[:space:]]*/, \"\", rest); n=split(rest, f, /[[:space:]]+/); tgt=f[1]; act=\"\"; for (i=1;i<=n;i++) if (f[i]==\"ALLOW\" || f[i]==\"LIMIT\") { act=f[i]; if (f[i+1]==\"OUT\" || f[i+1]==\"FWD\") act=\"\"; break } if (act==\"\") next; if (rest ~ /(^|[[:space:]])on[[:space:]]+[^[:space:]]+[[:space:]]+(ALLOW|LIMIT)([[:space:]]|$)/) next; if (rest !~ / Anywhere( \\(v6\\))?[[:space:]]*\$/) next; isv6=(f[2]==\"(v6)\" || rest ~ / Anywhere \\(v6\\)[[:space:]]*\$/); if (stack==\"v6only\" && !isv6) next; if (stack==\"v4only\" && isv6) next; if (tgt==port\"/tcp\") { print num; exit } }'); [ -n \"\$_n\" ]; do ufw --force delete \"\$_n\" >/dev/null 2>&1 || break; done"
}


# 安全网恢复命令里的 UFW 核验片段（独立 sh 执行，失败置 $4=fail）：
# 按族（v4/v6 分开）+ 首匹配（靠前 DENY/REJECT 遮蔽后续 ALLOW）
# + 来源必须是 Anywhere（注释/来源限定冒充不算）+ ALLOW/LIMIT 与
# OpenSSH/ssh 规则名都认。expect=allow 须首条全来源相关规则为
# ALLOW/LIMIT；expect=absent 须无任何全来源 ALLOW/LIMIT 残留
# （被遮蔽的 ALLOW 也算残留，不算撤销干净）。OUT/FWD 跳过；
# covering（范围/多端口/Anywhere 目标）与 commands 分类器同口径
# 算相关规则：allow 时算放行、absent 时算残留、DENY 时算遮蔽。
_exec_ufw_verify_cmd() { # port v4|v6 allow|absent|allow-restricted varname [shared]
  # shared=调用方片段已定义 $_uv_ov（overlap awk），本片段只引用不
  # 再嵌一份；allow/absent 不用 overlap，一律不嵌（片段膨胀防线）。
  local _port="$1" _fam="$2" _expect="$3" _var="$4" _shared="${5:-}" _ov _awk _rest
  case "$_port" in ''|*[!0-9]*) return 1 ;; esac
  case "$_fam" in v4|v6) ;; *) return 1 ;; esac
  case "$_expect" in allow|absent|allow-restricted) ;; *) return 1 ;; esac
  case "$_var" in _fw|_af|_l|_v) ;; *) return 1 ;; esac
  # allow-restricted 首匹配：受限 DENY/REJECT 在受限 ALLOW 前且来源/目标/
  # 接口任一维度重叠或无法判重叠，该 ALLOW 不算干净放行（安全网不知道
  # 恢复者来源，部分重叠也失败）；拒坏网段+放行我的 IP 不重叠不误拦。
  # shellcheck disable=SC2016 # awk 程序本体，$ 是 awk 字段不是 shell 变量
  _rest='function covers(tgt,base,pp,n,parts,rp,i,seg){ if((tgt=="OpenSSH"||tgt=="ssh")&&port==22) return 1; if(tgt=="Anywhere"||tgt=="(all)") return 1; base=tgt; pp=""; if(base ~ /\/(tcp|udp)$/){pp=substr(base,length(base)-2,3); base=substr(base,1,length(base)-4)} else if(base ~ /\//) return 0; if(pp!=""&&pp!="tcp") return 0; if(base ~ /^[0-9]+$/) return (base+0==port+0); if(base ~ /^[0-9]+:[0-9]+$/){split(base,parts,":"); return (parts[1]+0<=port+0&&port+0<=parts[2]+0)} if(base ~ /,/) { n=split(base,parts,","); for(i=1;i<=n;i++){seg=parts[i]; if(seg ~ /^[0-9]+$/&&seg+0==port+0) return 1; if(seg ~ /^[0-9]+:[0-9]+$/){split(seg,rp,":"); if(rp[1]+0<=port+0&&port+0<=rp[2]+0) return 1}} } return 0 } function is_ip(t,n,parts){ if(t ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) return 1; if(t !~ /^[0-9A-Fa-f:.]+(\/[0-9]+)?$/) return 0; n=split(t,parts,":"); return n>=3 } BEGIN{result=(expect=="absent"?0:1)} { line=$0; sub(/[[:space:]]#.*$/, "", line); $0=line; sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", line); $0=line; act=""; ai=0; for(i=1;i<=NF;i++) if($i=="ALLOW"||$i=="LIMIT"||$i=="DENY"||$i=="REJECT"){act=$i; ai=i; break} if(act=="") next; if($(ai+1)=="OUT"||$(ai+1)=="FWD") next; src=""; ss=ai+1; if($(ai+1)=="IN") ss=ai+2; for(i=ss;i<=NF;i++) src=src (src==""?"":" ") $i; iface=""; dest=""; for(i=1;i<ai;i++){ if($i=="on"){iface=$(i+1); i++; continue} if(is_ip($i)) dest=$i } anywhere_src=(src=="Anywhere" || src=="Anywhere (v6)"); tgt=$1; tlim=0; if(!covers(tgt) && covers($2)){tgt=$2; tlim=1} if(!covers(tgt)) next; isv6=($2=="(v6)" || src ~ /\(v6\)/ || src ~ /:[^ ]*:/ || $1 ~ /:[^ ]*:/); if(fam=="v6" && !isv6) next; if(fam=="v4" && isv6) next; if(iface=="lo") next; restricted=(!anywhere_src || iface!="" || tlim || dest!=""); if(expect!="allow-restricted" && restricted) next; if(expect=="absent"){ if(act=="ALLOW" || act=="LIMIT") result=1; next } if(expect=="allow-restricted"){ if(act=="ALLOW" || act=="LIMIT"){ if(!restricted){result=0; exit} clean=1; for(di=1;di<=nd;di++) if(ov_dims_overlap(deny_src[di],deny_dst[di],deny_if[di],src,dest,iface)!=0) clean=0; if(clean) r_allow=1; next } if(!restricted){result=(r_allow?0:1); exit} nd++; deny_src[nd]=src; deny_dst[nd]=dest; deny_if[nd]=iface; next } result=(act=="ALLOW" || act=="LIMIT") ? 0 : 1; exit } END{if(expect=="allow-restricted" && result!=0) result=(r_allow?0:1); exit result}'
  if [ "$_expect" != "allow-restricted" ]; then
    # allow/absent 分支永不调用 ov_dims_overlap，但 _rest 文本含该
    # 调用，mawk 解析期就因未定义函数报错使核验恒失败；前置桩
    # 定义只为过解析，返回值永不被用。allow-restricted 用真定义。
    _awk="function ov_dims_overlap(a,b,c,d,e,f){return 0} $_rest"
  elif [ "$_shared" = "shared" ]; then
    # shellcheck disable=SC2016 # $_uv_ov 是片段运行时变量字面量，不在此展开
    _awk=$(printf "'\"%s\"'%s" '$_uv_ov' "$_rest")
  else
    _ov=$(_exec_awk_oneline "$_EXEC_UFW_OVERLAP_AWK")
    _awk="$_ov$_rest"
  fi
  # 工具失败/空输出/非 active 一律核验失败：absent 不能靠读不到假通过
  printf '%s' "_uv_o=\$(ufw status numbered 2>/dev/null); _uv_r=\$?; if [ \"\$_uv_r\" -ne 0 ] || [ -z \"\$_uv_o\" ] || ! printf '%s\n' \"\$_uv_o\" | grep -q '^Status: active'; then $_var=fail; else printf '%s\n' \"\$_uv_o\" | awk -v port=$_port -v fam=$_fam -v expect=$_expect '$_awk' || $_var=fail; fi"
}
# 安全网恢复决策片段（决策移到 restore 执行时，单行）：
# arm 时分类会冻结：inactive 时误判 none、restore 时沉睡受限规则
# 已生效还 allow 扩大来源。片段运行时按当时规则双族分类：
# restricted 干净不 allow 只核验；none 才 allow；blocked/unknown
# 或 restricted+none 不 allow 且核验失败；inactive 只核验失败
# 绝不 allow。need_v6 运行时判：IPV6=yes 或有全局 IPv6 或已有
# 相关 v6 规则，任一成立就要核 v6 族。
# 当前状态类：sysctl 禁用时 v6 当前不可达，missing 可跳过
# （已有 v6 DENY/受限规则由各入口单独 fail-closed，不靠这里）。
_exec_ufw_need_v6() {
  if _exec_ipv6_disabled; then echo no; return 0; fi
  if { declare -F detect_ufw_ipv6_cfg >/dev/null 2>&1 && [ "$(detect_ufw_ipv6_cfg "$(sysroot_path /etc/default/ufw)")" = "yes" ]; } \
     || [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ]; then echo yes; else echo no; fi
}
# 落盘/重启类：只认内核缺失才跳过；sysctl 禁用重启后可能恢复，
# IPV6=yes/unknown 或有全局 IPv6 时已保存 v6 必须齐全，
# cfg unknown 不当 no（fail-closed）。
_exec_ufw_need_v6_saved() {
  if _exec_ipv6_kernel_disabled; then echo no; return 0; fi
  local _cfg="unknown"
  if declare -F detect_ufw_ipv6_cfg >/dev/null 2>&1; then
    _cfg=$(detect_ufw_ipv6_cfg "$(sysroot_path /etc/default/ufw)" 2>/dev/null)
  fi
  case "$_cfg" in yes|unknown) echo yes; return 0 ;; esac
  if [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ]; then echo yes; else echo no; fi
}
_exec_ufw_safety_allow_cmd() { # port varname failvalue
  local _port="$1" _var="$2" _fail="${3:-fail}" _ov _awk _v4r _v6r _v4a _v6a _def _inet6 _v6dir
  case "$_port" in ''|*[!0-9]*) printf '%s=%s' "$_var" "$_fail"; return 0 ;; esac
  case "$_var" in _fw|_af|_l|_v) ;; *) printf '%s=%s' "$_var" "$_fail"; return 0 ;; esac
  _def=$(sysroot_path /etc/default/ufw)
  _inet6=$(sysroot_path /proc/net/if_inet6)
  _v6dir=$(sysroot_path /proc/sys/net/ipv6)
  _ov=$(_exec_awk_oneline "$_EXEC_UFW_OVERLAP_AWK")
  # 运行时双族分类 awk：输出 "cls4 cls6 needv6"，cls=anywhere|restricted|none|blocked
  # restricted 须干净（无重叠/无法判定的先行受限 deny）；只有受限 deny 记 none
  # （allow 后该来源仍被拒，不扩大受限放行）；受限 allow 被遮蔽记 blocked。
  # shellcheck disable=SC2016 # awk 程序本体，$ 是 awk 字段不是 shell 变量
  _awk=$(printf "'\"%s\"'%s" '$_uv_ov' 'function covers(tgt,base,pp,n,parts,rp,i,seg){ if((tgt=="OpenSSH"||tgt=="ssh")&&port==22) return 1; if(tgt=="Anywhere"||tgt=="(all)") return 1; base=tgt; pp=""; if(base ~ /\/(tcp|udp)$/){pp=substr(base,length(base)-2,3); base=substr(base,1,length(base)-4)} else if(base ~ /\//) return 0; if(pp!=""&&pp!="tcp") return 0; if(base ~ /^[0-9]+$/) return (base+0==port+0); if(base ~ /^[0-9]+:[0-9]+$/){split(base,parts,":"); return (parts[1]+0<=port+0&&port+0<=parts[2]+0)} if(base ~ /,/) { n=split(base,parts,","); for(i=1;i<=n;i++){seg=parts[i]; if(seg ~ /^[0-9]+$/&&seg+0==port+0) return 1; if(seg ~ /^[0-9]+:[0-9]+$/){split(seg,rp,":"); if(rp[1]+0<=port+0&&port+0<=rp[2]+0) return 1}} } return 0 } function is_ip(t,n,parts){ if(t ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) return 1; if(t !~ /^[0-9A-Fa-f:.]+(\/[0-9]+)?$/) return 0; n=split(t,parts,":"); return n>=3 } function fam_cls(f,   nd,di,clean) { if(decided[f]!="") return decided[f]; if(r_allow[f]) return "restricted"; return "none" } { line=$0; sub(/[[:space:]]#.*$/, "", line); $0=line; sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", line); $0=line; act=""; ai=0; for(i=1;i<=NF;i++) if($i=="ALLOW"||$i=="LIMIT"||$i=="DENY"||$i=="REJECT"){act=$i; ai=i; break} if(act=="") next; if($(ai+1)=="OUT"||$(ai+1)=="FWD") next; src=""; ss=ai+1; if($(ai+1)=="IN") ss=ai+2; for(i=ss;i<=NF;i++) src=src (src==""?"":" ") $i; iface=""; dest=""; for(i=1;i<ai;i++){ if($i=="on"){iface=$(i+1); i++; continue} if(is_ip($i)) dest=$i } anywhere_src=(src=="Anywhere" || src=="Anywhere (v6)"); tgt=$1; tlim=0; if(!covers(tgt) && covers($2)){tgt=$2; tlim=1} if(!covers(tgt)) next; isv6=($2=="(v6)" || src ~ /\(v6\)/ || src ~ /:[^ ]*:/ || $1 ~ /:[^ ]*:/); f=isv6?6:4; if(f==6) needv6=1; if(decided[f]!="") next; if(iface=="lo") next; restricted=(!anywhere_src || iface!="" || tlim || dest!=""); if(act=="ALLOW"||act=="LIMIT"){ if(!restricted){decided[f]="anywhere"; next} clean=1; for(di=1;di<=nd[f];di++) if(ov_dims_overlap(deny_src[f,di],deny_dst[f,di],deny_if[f,di],src,dest,iface)!=0) clean=0; if(clean) r_allow[f]=1; else if(!r_allow[f]) shadowed[f]=1; next } if(!restricted){ decided[f]=(r_allow[f]?"restricted":"blocked"); next } nd[f]++; deny_src[f,nd[f]]=src; deny_dst[f,nd[f]]=dest; deny_if[f,nd[f]]=iface } END{ c4=fam_cls(4); c6=fam_cls(6); if(c4=="none" && shadowed[4]) c4="blocked"; if(c6=="none" && shadowed[6]) c6="blocked"; print c4 " " c6 " " (needv6?1:0) }')
  _v4r=$(_exec_ufw_verify_cmd "$_port" v4 allow-restricted "$_var" shared)
  _v6r=$(_exec_ufw_verify_cmd "$_port" v6 allow-restricted "$_var" shared)
  _v4a=$(_exec_ufw_verify_cmd "$_port" v4 allow "$_var")
  _v6a=$(_exec_ufw_verify_cmd "$_port" v6 allow "$_var")
  # overlap awk 只嵌一份进片段变量，分类与核验共用；双端口双阶段
  # restore_cmd 不再因重复嵌入超过单参数上限 MAX_ARG_STRLEN。
  printf '%s' "_uv_ov='$_ov'; _uv_o=\$(ufw status numbered 2>/dev/null); _uv_r=\$?; if [ \"\$_uv_r\" -ne 0 ] || [ -z \"\$_uv_o\" ] || ! printf '%s\n' \"\$_uv_o\" | grep -q '^Status: active'; then $_var=fail; else _uv_c=\$(printf '%s\n' \"\$_uv_o\" | awk -v port=$_port '$_awk'); if [ -d '$_v6dir' ] && [ \"\$(tr -d ' \r' 2>/dev/null < '$_v6dir/conf/all/disable_ipv6')\" != 1 ] && { $(_exec_ufw_ipv6_yes_cmd "$_def") || awk '\$4==\"00\"{f=1} END{exit(f?0:1)}' '$_inet6' 2>/dev/null; }; then case \"\$_uv_c\" in *' 0') _uv_c=\"\${_uv_c% 0} 1\" ;; esac; fi; case \"\$_uv_c\" in 'anywhere anywhere 1'|'anywhere anywhere 0'|'anywhere restricted 1'|'restricted anywhere 1'|'restricted restricted 1'|'anywhere none 0'|'restricted none 0') $_v4r; case \"\$_uv_c\" in *' 1') $_v6r ;; esac ;; 'none anywhere 1'|'anywhere none 1'|'none none 1'|'none anywhere 0'|'none none 0') ufw allow $_port/tcp >/dev/null 2>&1 || $_var=fail; $_v4a; case \"\$_uv_c\" in *' 1') $_v6a ;; esac ;; *) $_var=fail ;; esac; fi; [ \"\$$_var\" = fail ] && $_var=$_fail; true"
}
# 安全网片段里的 IPV6 开关判定，与 detect_ufw_ipv6_cfg 同口径：
# 最后赋值胜出，认引号/空格/行尾注释/大小写；只 grep 任一
# IPV6=yes 行会被后写的 IPV6=no 或带引号的 yes 骗过/漏掉。
_exec_ufw_ipv6_yes_cmd() { # [path]
  local _p="${1:-/etc/default/ufw}"
  printf '%s' "awk '{ line=\$0; sub(/[[:space:]]#.*\$/, \"\", line); if (line ~ /^[[:space:]]*IPV6[[:space:]]*=/) { sub(/^[[:space:]]*IPV6[[:space:]]*=[[:space:]]*/, \"\", line); gsub(/^[[:space:]\"'\"'\"']+|[[:space:]\"'\"'\"']+\$/, \"\", line); v=tolower(line) } } END { exit(v==\"yes\" ? 0 : 1) }' '$_p' 2>/dev/null"
}
# 安全网恢复命令里的监听核验片段：非回环监听才算恢复可达，
# 纯 127.0.0.1/[::1] 监听不算（外面连不进来）。
_exec_listen_verify_cmd() { # port varname
  local _port="$1" _var="$2"
  case "$_port" in ''|*[!0-9]*) return 1 ;; esac
  case "$_var" in _fw|_af|_l|_v) ;; *) return 1 ;; esac
  printf '%s' "ss -tln 2>/dev/null | awk -v port=$_port 'NR>1 { addr=\"\"; for(i=1;i<=NF;i++) if(\$i ~ /:[0-9]+\$/){addr=\$i; break} if(addr==\"\") next; suf=\":\" port; if(substr(addr, length(addr)-length(suf)+1) != suf) next; a=substr(addr, 1, length(addr)-length(suf)); if(a==\"0.0.0.0\" || a==\"*\") ok=1; else if(a ~ /^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\$/ && a !~ /^127\\./) ok=1; else if(a==\"[::]\") ok=1; else if(a ~ /^\\[.*\\]\$/ && a != \"[::1]\" && a !~ /^\\[fe[89ab]/) ok=1 } END{exit(ok?0:1)}' || $_var=fail"
}

# 云厂商具体指引（detect.sh B 阶段函数）：改端口/开防火墙前
# 按识别到的厂商打印控制台路径，不泛泛说「去安全组放行」。
# provider 没识别过就先只读识别一次（DMI/本地元数据，不联网）。
_exec_cloud_provider() {
  if [ -z "${D_CLOUD_PROVIDER:-}" ] && declare -F detect_cloud_provider >/dev/null 2>&1; then
    detect_cloud_provider >/dev/null 2>&1 || true
  fi
  printf '%s' "${D_CLOUD_PROVIDER:-unknown}"
}
_exec_cloud_guide_print() { # port [strip-return]
  local port="$1" strip="${2:-}" provider line
  declare -F detect_cloud_security_group_guide >/dev/null 2>&1 || return 0
  provider=$(_exec_cloud_provider)
  if declare -F detect_cloud_provider_zh >/dev/null 2>&1; then
    _exec_print_dim "识别到的云厂商：$(detect_cloud_provider_zh "$provider")。云安全组在机器外面，机器内改不了那一层，按下面路径放行 $port：" 2
  fi
  detect_cloud_security_group_guide "$provider" "$port" | while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ "$strip" = "strip-return" ]; then
      line=$(printf '%s' "$line" | sed 's/，回到这里按提示输入 y 继续//; s/，确认后回到这里按提示输入 y 继续//; s/，直接按提示输入 y//')
    fi
    _exec_print_dim "$line" 2
  done
}
# Lightsail 等网页 SSH 依赖 22 的风险提示（detect.sh 判定适用才打印）
_exec_cloud_web_ssh_warn_print() { # new_port
  declare -F detect_cloud_web_ssh_warning >/dev/null 2>&1 || return 0
  [ "${_EXEC_WEB_SSH_WARNED:-}" = yes ] && return 0
  local _w; _w=$(detect_cloud_web_ssh_warning "$(_exec_cloud_provider)" "$1" 2>/dev/null) || return 0
  if [ -n "$_w" ]; then _exec_print_notice "$_w" 2; _EXEC_WEB_SSH_WARNED=yes; fi
  return 0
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
_EXEC_LOGIN_HOST=""
_EXEC_KEY_DEVICE=""
_EXEC_KEY_NAME=""
_EXEC_KEY_EXPECT_FP=""
_EXEC_LOGIN_EXTERNAL_PORT=""
_exec_ssh_session_host() {
  if [ -n "${_EXEC_LOGIN_HOST:-}" ]; then printf '%s' "$_EXEC_LOGIN_HOST"; return; fi
  local host="" public=""
  read -r _ _ host _ <<< "${SSH_CONNECTION:-}"
  case "$host" in ''|*[!0-9A-Fa-f.:-]*) host="" ;; esac
  case "$host" in
    ''|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|127.*|100.*|169.254.*|::1|fc*|fd*|fe80:*)
      if ! exec_test_mode && command -v curl >/dev/null 2>&1; then
        public=$(curl -4 -fsS --max-time 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' | head -1)
        if [[ "$public" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then host="$public"; fi
      fi ;;
  esac
  printf '%s' "$host"
}
# External address may differ from local listen address: show candidate and permit correction.
_exec_ssh_endpoint_choose() {
  local candidate ans
  [ -z "${_EXEC_LOGIN_HOST:-}" ] || return 0
  candidate=$(_exec_ssh_session_host)
  _exec_print_dim '连接地址用于你自己的电脑。公网出口不一定是登录入口；如果使用域名、内网、跳板机或端口映射，请以原客户端为准。' 2
  while true; do
    _exec_prompt "$(printf '  平时登录的地址%s（输入 n 暂不设置）：' "${candidate:+，回车采用 $candidate}")"
    _exec_read_line || return 2
    ans=${_EXEC_READ_ANS:-$candidate}
    [ "$ans" != n ] || return 2
    ans=${ans#[}; ans=${ans%]}
    if [[ "$ans" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$ans" != *..* ]] || [[ "$ans" =~ ^[0-9a-fA-F:]+$ && "$ans" == *:* ]]; then
      _EXEC_LOGIN_HOST="$ans"; return 0
    fi
    echo '  请输入实际登录地址（IP 或域名，不含用户名和端口）。'
  done
}
_exec_ssh_key_flags() { printf '%s' '-o IdentitiesOnly=yes -o PreferredAuthentications=publickey -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o ControlMaster=no -o ControlPath=none'; }
# Self-contained path expressions: no dependency on variables from an earlier local terminal.
# shellcheck disable=SC2016 # 打印给用户设备执行的字面 $HOME，不在本机展开
_exec_key_local_expr() {
  case "${_EXEC_KEY_DEVICE:-}" in
    windows) printf '(Join-Path ([Environment]::GetFolderPath('"'DesktopDirectory'"')) '"'%s'"')' "$_EXEC_KEY_NAME" ;;
    mac) printf '"$HOME/Desktop/%s"' "$_EXEC_KEY_NAME" ;;
    linux) printf '"${HOME}/.ssh/%s"' "$_EXEC_KEY_NAME" ;;
    *) return 1 ;;
  esac
}
_exec_ssh_login_example() { # ports [key|any]
  local port="${1%%,*}" host user expr flags='-o ControlMaster=no -o ControlPath=none' identity=""
  user=$(_exec_target_user); host=$(_exec_ssh_session_host)
  [ -n "$host" ] && [ "$user" != unknown ] && [[ "$port" =~ ^[0-9]+$ ]] || return 1
  if [ "${2:-any}" = key ] || [ -n "${_EXEC_KEY_NAME:-}" ]; then
    flags=$(_exec_ssh_key_flags)
    if expr=$(_exec_key_local_expr) && [ -n "${_EXEC_KEY_NAME:-}" ]; then identity="-i $expr "; fi
  fi
  # OpenSSH accepts bare IPv6 with -p; bracket only SCP remote syntax.
  printf 'ssh %s%s -p %s %s@%s' "$identity" "$flags" "$port" "$user" "$host"
}
_EXEC_FP_SHOWN=""
_exec_ssh_host_fingerprints() {
  # 只显示一行：优先 ed25519 主机密钥；同一流程只显示一次，不刷屏。
  [ "${_EXEC_FP_SHOWN:-}" = "yes" ] && return 0
  local f fp=""
  for f in "$(sysroot_path /etc/ssh)/ssh_host_ed25519_key.pub" "$(sysroot_path /etc/ssh)"/ssh_host_*_key.pub; do
    [ -f "$f" ] || continue
    fp=$(ssh-keygen -lf "$f" 2>/dev/null | awk 'NR==1 {print $2}')
    [ -n "$fp" ] && break
  done
  _EXEC_FP_SHOWN="yes"
  if [ -n "$fp" ]; then
    _exec_print_dim "服务器身份指纹（ed25519）：$fp（若客户端显示的是 ed25519 指纹，应与此一致再接受；不一致请停止）" 2
  fi
  return 0
}
_exec_key_device_guide() { # username server_file port
  local user="$1" remote="$2" port="$3" ans host scph
  _exec_ssh_endpoint_choose || return 2
  host="$_EXEC_LOGIN_HOST"; scph="$host"; case "$host" in *:*) scph="[$host]" ;; esac
  # Names and remote path must be shell-safe. Unsupported custom paths use SFTP instead.
  _EXEC_KEY_NAME="$(basename "$(dirname "$remote")")-ed25519"
  if [ -z "${_EXEC_KEY_DEVICE:-}" ]; then
    echo '  你现在使用什么方式连接服务器？'
    _exec_print_option 1 '第三方图形客户端（Termius、FinalShell、Xshell 等）——用这个下载请输 1'
    _exec_print_option 2 'Windows 电脑（PowerShell）'
    _exec_print_option 3 'macOS 电脑（终端）'
    _exec_print_option 4 'Linux 电脑（终端）'
    _exec_print_option 5 '手机或平板'
    _exec_print_option 6 '暂不下载，保留原登录方式（回车选它）' recommended
    while true; do
      _exec_prompt '  请选择 [1-6]（回车选 6，暂不下载）：'; _exec_read_line || return 2
      ans="$_EXEC_READ_ANS"
      case "$ans" in 1) _EXEC_KEY_DEVICE=sftp;; 2) _EXEC_KEY_DEVICE=windows;; 3) _EXEC_KEY_DEVICE=mac;; 4) _EXEC_KEY_DEVICE=linux;; 5) _EXEC_KEY_DEVICE=mobile;; ''|6) return 2;; *) echo '  请输入 1-6。'; continue;; esac
      break
    done
  fi
  if [[ ! "$remote" =~ ^/[A-Za-z0-9_./-]+$ ]]; then _EXEC_KEY_DEVICE=sftp; fi
  echo ''
  _exec_print_subhead '下载私钥 · 在自己的设备上操作' 2
  _exec_print_notice 'A 窗口：当前服务器窗口，保持打开，不要退出。' 2
  _exec_print_dim "服务器私钥路径：$remote" 2
  _exec_print_dim "本地建议文件名：$_EXEC_KEY_NAME（请勿覆盖其他密钥）。" 2
  _exec_ssh_host_fingerprints
  case "$_EXEC_KEY_DEVICE" in
    windows)
      _exec_print_dim 'B 窗口：打开自己电脑的 PowerShell（开始菜单搜索 PowerShell），不要先连接服务器。逐行执行下面命令。' 2
      _exec_command_box "\$key = Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) '$_EXEC_KEY_NAME'"
      _exec_command_box "if (!(Get-Command scp -ErrorAction SilentlyContinue)) { throw 'OpenSSH client missing; use a graphical SSH client' }; if (Test-Path -LiteralPath \$key) { throw 'Key already exists; do not overwrite' } else { scp -P $port ${user}@${scph}:$remote \$key }"
      # shellcheck disable=SC2016 # PowerShell 字面命令，不在本机展开
      _exec_command_box 'if (Test-Path -LiteralPath $key) { $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name; icacls $key /inheritance:r /grant:r "${me}:(R)" }'
      _exec_print_dim '若提示权限过宽或桌面不可用，请使用客户端文件传输。桌面若同步到云盘，请避免将私钥同步给其他人。' 2 ;;
    mac)
      _exec_print_dim 'B 窗口：打开自己 Mac 的终端应用，逐行执行；桌面不可用时改用图形客户端下载。' 2
      _exec_command_box "key=\"\$HOME/Desktop/$_EXEC_KEY_NAME\"; (umask 077; [ ! -e \"\$key\" ] && [ ! -L \"\$key\" ] && scp -P $port ${user}@${scph}:$remote \"\$key\" && chmod 600 \"\$key\")" ;;
    linux)
      _exec_print_dim 'B 窗口：自己电脑的终端。私钥保存到用户专用 .ssh 目录，避免桌面不存在。' 2
      _exec_command_box "mkdir -p \"\$HOME/.ssh\"; key=\"\$HOME/.ssh/$_EXEC_KEY_NAME\"; (umask 077; [ ! -e \"\$key\" ] && [ ! -L \"\$key\" ] && scp -P $port ${user}@${scph}:$remote \"\$key\" && chmod 600 \"\$key\")" ;;
    sftp|mobile)
      _exec_print_dim "在客户端打开文件传输，用原连接的账号、地址、端口进入上面的完整路径，下载私钥文件 $(basename "$remote")（不带 .pub 的那个），保存为建议文件名。" 2
      _exec_print_dim '再打开客户端的密钥管理，导入刚下载的私钥；复制当前主机连接，选这把密钥登录，不要断开原连接。' 2 ;;
  esac
  _exec_print_notice '私钥是秘密文件，请不要分享、上传公开链接或复制内容到聊天。' 2
  return 0
}

# 第二终端验证指引（通用，不假设你用什么终端软件）：命令里已填
# 真实地址（SSH_CONNECTION 本机侧）/用户名/端口，照抄即可；
# 讲清首次 yes、私钥、sudo -i、只验一次与连不上时的救援路径。
# $1=端口（逗号串取第一个） $2=key 时按密钥登录讲，默认通用。
_exec_ssh_login_guide() {
  local ports="$1" mode="${2:-any}" user host cmd port
  user=$(_exec_target_user); host=$(_exec_ssh_session_host); port=${ports%%,*}
  [ "${_EXEC_LOGIN_EXTERNAL_PORT:-}" = "" ] || port="$_EXEC_LOGIN_EXTERNAL_PORT"
  [ "$(_d D_SSH_PASSWORD unknown)" != no ] || mode=key
  echo ''
  _exec_print_subhead '新连接验证' 2
  _exec_print_notice 'A 窗口：当前搭子窗口，保持打开。' 2
  _exec_print_dim 'B 窗口：自己电脑或 SSH 客户端，新建一个连接，不要在 A 窗口连接本机。' 2
  if [ -n "$host" ]; then
    _exec_print_dim "登录地址候选：$host；用户：$user；端口：$port。若原连接使用端口映射或跳板机，需沿用正确的外部入口。" 2
  else
    _exec_print_dim "沿用你当前客户端中保存的登录地址与用户，目标服务器监听端口：$port。未能识别入口，不生成占位命令。" 2
  fi
  case "${_EXEC_KEY_DEVICE:-}" in
    sftp|mobile) _exec_print_dim "新建主机连接，选择已保存的私钥 ${_EXEC_KEY_NAME:-（原密钥）}，不要复用原会话。" 2 ;;
    *) _exec_print_dim 'B 窗口执行下面这条命令登录（只用密钥、不用密码）：在自己电脑的终端粘贴运行，地址和端口已带好；图形客户端则新建连接选私钥，效果一样。' 2
       if cmd=$(_exec_ssh_login_example "$port" "$mode"); then _exec_command_box "$cmd"; fi ;;
  esac
  _exec_ssh_host_fingerprints
  if [ "$mode" = key ] || [ -n "${_EXEC_KEY_NAME:-}" ]; then
    _exec_print_dim '请用自己的私钥登录；如果提示私钥口令，按实际口令输入。服务器密码提示不是密钥验证成功。使用已有非默认位置密钥时，在客户端选择它。' 2
  fi
  _exec_print_success '登录成功后保持 B 窗口打开，再回到 A 窗口请求检查。' 2
  _exec_print_dim '失败时保留 A 窗口，检查地址、端口及外部访问规则。若无法恢复，使用可用的救援、串口或物理控制台。' 2
}

# 组合证据：快照后出现落目标端口的新 TCP 连接，且同来源 IP 在
# 系统日志有 Accepted 记录；密钥场景只认 Accepted publickey
# 且目标账户。缺一不算，读不到 unknown，用户光输入 1 不算验证通过。
# _exec_ssh_second_conn_evidence <ports> [any|publickey] [user]
_exec_ssh_second_conn_evidence() {
  local ports="$1" require="${2:-any}" user="${3:-}" existing_ok="${4:-}" now p peers="" ip client_port
  case "$ports" in ''|unknown) echo unknown; return 0 ;; esac
  [ -n "$user" ] || user=$(_exec_target_user)
  now=$(_exec_ssh_peers "$ports") || { echo unknown; return 0; }
  [ "${_EXEC_SSH_PEERS_BEFORE-unknown}" != unknown ] || { echo unknown; return 0; }
  local -a arr=()
  IFS=, read -r -a arr <<< "$now"
  local _since="${_EXEC_SSH_SNAPSHOT_EPOCH:-}" self_ip self_port local_ips
  local_ips=$(hostname -I 2>/dev/null || true)
  read -r self_ip self_port _ <<< "${SSH_CONNECTION:-}"
  for p in "${arr[@]}"; do
    [ -n "$p" ] || continue
    case ",$_EXEC_SSH_PEERS_BEFORE," in *",$p,"*) [ "$existing_ok" = existing ] || continue ;; esac
    client_port=${p##*:}
    ip=${p%:*}; ip=${ip#[}; ip=${ip%]}; ip=${ip#::ffff:}
    # existing（恢复旧入口）单会话就是当前会话本身，不排除 self；
    # 非 existing 提交新配置才排除当前会话防拿旧连接充新连接。
    if [ "$existing_ok" != "existing" ]; then
      [ "$ip:$client_port" != "$self_ip:$self_port" ] || continue
    fi
    case "$ip" in 127.*|::1|0.0.0.0|'') continue ;; esac
    case " $local_ips " in *" $ip "*) continue ;; esac
    peers="${peers:+$peers,}$ip:$client_port"
  done
  [ -n "$peers" ] || { echo no; return 0; }
  [ -n "$_since" ] || { echo unknown; return 0; }
  # Existing connections are allowed ONLY for restoring an old route, not committing new settings.
  [ "$existing_ok" != existing ] || _since=$((_since - 3600))
  local logs
  logs=$(journalctl --since "@$_since" --no-pager \
      _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service \
      + _SYSTEMD_UNIT=ssh.socket + _SYSTEMD_UNIT=sshd.socket \
      + SYSLOG_IDENTIFIER=sshd-session + SYSLOG_IDENTIFIER=sshd-auth \
      + SYSLOG_IDENTIFIER=sshd 2>/dev/null) || { echo unknown; return 0; }
  if printf '%s\n' "$logs" | awk -v peers=",$peers," -v req="$require" -v user="$user" -v fp="${_EXEC_KEY_EXPECT_FP:-}" '
    { for(i=1;i<=NF;i++) if($i=="Accepted" && $(i+2)=="for" && $(i+3)==user && $(i+4)=="from" && $(i+6)=="port" && index(peers, "," $(i+5) ":" $(i+7) ",")>0) {
      if(req=="publickey" && $(i+1)!="publickey") continue;
      if(fp!="") { matchfp=0; for(j=i+8;j<=NF;j++) if($j==fp) matchfp=1; if(!matchfp) continue }
      found=1 } }
    END { exit !found }'; then echo yes; else echo no; fi
}



# 当前会话认证方式证据：登录日志 Accepted 记录须匹配当前会话的
# 来源 IP + 客户端端口 + 目标账户（SSH_CONNECTION 前两字段），
# 且在最近 24 小时窗口内（会话更久/日志轮转则证据不足、不猜）。
# 云后台 SSH 同样走 sshd、日志里有 Accepted 记录，来源是云网关
# 地址时与 SSH_CONNECTION 对得上即可；SSH_CONNECTION 被 sudo/tmux
# 清掉时，只在 SSH 端口上恰好只有一条已建立连接时才拿它对日志，
# 多条连接分不清哪条是当前会话，一律 unknown 走正常验证。
# 输出 publickey|password|unknown；解析在 detect.sh 纯函数。
_exec_ssh_session_auth() {
  local user ip cport peers peer since method
  user=$(_exec_target_user)
  case "$user" in ''|unknown) echo unknown; return 0 ;; esac
  command -v journalctl >/dev/null 2>&1 || { echo unknown; return 0; }
  declare -F detect_ssh_accepted_method_parse >/dev/null 2>&1 || { echo unknown; return 0; }
  ip=""; cport=""
  if [ -n "${SSH_CONNECTION:-}" ]; then
    ip=$(printf '%s' "$SSH_CONNECTION" | awk '{print $1}')
    cport=$(printf '%s' "$SSH_CONNECTION" | awk '{print $2}')
  fi
  case "$cport" in ''|*[!0-9]*)
    # 无会话环境：恰好一条已建立 SSH 连接才可对日志（云后台常见）
    peers=$(_exec_ssh_peers "$(_exec_ssh_ports_known)") || { echo unknown; return 0; }
    case "$peers" in ''|*,*) echo unknown; return 0 ;; esac
    peer="$peers"
    cport="${peer##*:}"
    ip=$(printf '%s' "$peer" | sed 's/:[0-9]*$//;s/^\[//;s/\]$//')
    ;;
  esac
  ip=$(printf '%s' "$ip" | sed 's/^::ffff://')
  case "$ip" in ''|*[!0-9A-Fa-f.:-]*) echo unknown; return 0 ;; esac
  case "$cport" in ''|*[!0-9]*) echo unknown; return 0 ;; esac
  since=$(( $(date +%s) - 86400 ))
  method=$(journalctl --since "@$since" --no-pager \
      _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service \
      + _SYSTEMD_UNIT=ssh.socket + _SYSTEMD_UNIT=sshd.socket \
      + SYSLOG_IDENTIFIER=sshd-session + SYSLOG_IDENTIFIER=sshd-auth \
      + SYSLOG_IDENTIFIER=sshd 2>/dev/null \
    | detect_ssh_accepted_method_parse "$user" "$ip" "$cport")
  case "$method" in publickey|password) printf '%s' "$method" ;; *) echo unknown ;; esac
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
# 手动取消安全网的统一提示：只指程序内取消入口，不给裸
# systemctl stop——裸停 timer 会留下状态文件，开机检查可能误判
# 或重挂，doctor/遗留检查也对不上。程序内入口停 timer、验证
# 已停、删状态文件、清开机检查，一套做完。
_exec_safety_cancel_hint() { # [ssh|ufw]
  case "${1:-ssh}" in
    ufw) printf '%s' "请保留当前窗口；确认新连接能登录后重新运行一条龙，由程序核对新连接再取消，或等待自动恢复并复检。不要单独停止 timer" ;;
    *) printf '%s' "运行 vpsdazi history 选 7 或 vpsdazi doctor 查看自动恢复状态；迁移未确认时保留保护，等待恢复后重试。不要单独停止 timer" ;;
  esac
}
# unit 实际状态：只认 systemctl is-active 的明确输出；命令缺失、
# 失败或输出不认识一律 unknown，绝不把读不到当已停/未执行。
_exec_safety_unit_state() { # unit.timer|unit.service
  local v
  command -v systemctl >/dev/null 2>&1 || { echo unknown; return 0; }
  v=$(systemctl is-active "$1" 2>/dev/null | head -n1 | tr -d ' \r')
  case "$v" in
    active|inactive|failed|activating|deactivating|reloading) echo "$v" ;;
    *) echo unknown ;;
  esac
}
# unit 确证不存在：LoadState=not-found 且 ActiveState=inactive 两条
# 都成立才算。调度失败（systemd-run 没建出 unit）时 stop 必然失败、
# is-active 只报 inactive，只认 stop 成功会把「timer 根本不存在」
# 写成待恢复状态长期阻断；反过来只看 not-found 不看 active 也
# 不行（读不到/竞态不算不存在）。读不到 LoadState 一律不算 gone。
_exec_safety_unit_gone() { # unit.timer|unit.service
  local load
  command -v systemctl >/dev/null 2>&1 || return 1
  load=$(systemctl show -p LoadState --value "$1" 2>/dev/null | head -n1 | tr -d ' \r')
  [ "$load" = "not-found" ] || return 1
  [ "$(_exec_safety_unit_state "$1")" = "inactive" ]
}
# 停 timer 并验证已取消：stop 成功，或 timer 确证不存在（gone，
# stop 对不存在 unit 必然失败不算未取消）；随后 timer 与恢复
# service 都须 inactive/failed/gone。任一 active/unknown 不算取消。
_exec_safety_timer_cancelled_verified() { # unit（不带后缀）
  local _unit="$1" _stop_ok=no _st
  if systemctl stop "${_unit}.timer" >/dev/null 2>&1; then _stop_ok=yes; fi
  if [ "$_stop_ok" != "yes" ] && ! _exec_safety_unit_gone "${_unit}.timer"; then
    return 1
  fi
  _st=$(_exec_safety_unit_state "${_unit}.timer")
  case "$_st" in
    inactive|failed) ;;
    *) _exec_safety_unit_gone "${_unit}.timer" || return 1 ;;
  esac
  _st=$(_exec_safety_unit_state "${_unit}.service")
  case "$_st" in
    inactive|failed) ;;
    *) _exec_safety_unit_gone "${_unit}.service" || return 1 ;;
  esac
  return 0
}
# 统一取消入口：按状态文件取消一网。停 timer -> 验证 timer 与
# 恢复 service 都确证不在执行 -> 删状态文件/fired -> 清开机检查。
# 返回 0 已取消并删状态；1 取消/验证失败（状态保留）；
# 2 恢复已触发/执行中（状态保留，看 doctor/history）。
# timer/service 状态读不到（unknown）不算已停，状态保留；
# 但 LoadState=not-found+inactive 确证不存在视为已取消（调度失败
# 没建出 unit 的状态不该永远取消不掉、长期阻断）。
_exec_safety_cancel_state() { # statefile
  local statefile="$1" unit svc timer
  [ -f "$statefile" ] && [ ! -L "$statefile" ] || return 1
  unit=$(sed -n 's/^unit=//p' "$statefile" 2>/dev/null | head -n1)
  case "$unit" in ''|*[!A-Za-z0-9_.@-]*) return 1 ;; esac
  svc=$(_exec_safety_unit_state "${unit}.service")
  timer=$(_exec_safety_unit_state "${unit}.timer")
  if [ "$svc" = "active" ] || [ "$svc" = "activating" ] || [ "$svc" = "reloading" ] \
     || { [ -e "${statefile}.${unit}.fired" ] && [ "$timer" != "active" ]; }; then
    return 2
  fi
  if ! _exec_safety_timer_cancelled_verified "$unit"; then
    svc=$(_exec_safety_unit_state "${unit}.service")
    case "$svc" in active|activating|reloading) return 2 ;; esac
    return 1
  fi
  rm -f "$statefile" "${statefile}.fired" "${statefile}".*.fired 2>/dev/null || return 1
  [ ! -e "$statefile" ] && [ ! -L "$statefile" ] || return 1
  # fired 标记必须真删净（glob 未展开时 -e 为假，展开后逐个核对）
  local _f
  for _f in "${statefile}.fired" "${statefile}".*.fired; do
    [ -e "$_f" ] || [ -L "$_f" ] && return 1
  done
  _EXEC_SAFETY_BOOT_CLEANUP="yes"
  _exec_safety_boot_maybe_remove || _EXEC_SAFETY_BOOT_CLEANUP="no"
  [ "$_EXEC_SAFETY_BOOT_CLEANUP" = "yes" ] || return 1
  return 0
}
# 安全网状态落盘+回读核验：写失败/回读不一致返回 1，调用方必须停手
# （取消已挂 timer、不做修改），不许 || true 吞掉——状态丢了 doctor/
# 开机检查/遗留检查全瞎，等于安全网不可见不可取消。
# _exec_safety_state_write <文件> <unit> <deadline_epoch> <restore_cmd> [额外行...]
_exec_safety_state_write() {
  local file="$1" unit="$2" deadline="$3" restore_cmd="$4"; shift 4
  # 字段含换行一律拒绝：状态文件逐行 key=value，开机脚本 sed 只取
  # restore_cmd 第一行，多行会被截断；grep -Fxq 多行模式还会假通过。
  local _fld
  for _fld in "$unit" "$deadline" "$restore_cmd" "$@"; do
    case "$_fld" in *$'\n'*|*$'\r'*) return 1 ;; esac
  done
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
  # 行数必须恰为字段数：多一行都说明有字段被换行拆开
  [ "$(wc -l < "$file" 2>/dev/null | tr -d ' ')" = "$((3 + $#))" ] || return 1
  [ "$(stat -c %a "$file" 2>/dev/null)" = "600" ] || return 1
  return 0
}
# 写入前复核安全网仍挂着：timer 真 active 且剩余 >=120 秒。
# 竞态（timer 已触发/被停/deadline 已过）下绝不继续写。
_exec_safety_still_armed() { # statefile [min_seconds]
  local _sf="$1" _min="${2:-120}" _unit _dl _now
  [ -f "$_sf" ] || return 1
  _unit=$(sed -n 's/^unit=//p' "$_sf" 2>/dev/null | head -n1)
  _dl=$(sed -n 's/^deadline_epoch=//p' "$_sf" 2>/dev/null | head -n1)
  [ -n "$_unit" ] || return 1
  case "$_dl" in ''|*[!0-9]*) return 1 ;; esac
  _now=$(date +%s)
  [ $((_dl - _now)) -ge "$_min" ] || return 1
  [ "$(systemctl is-active "${_unit}.timer" 2>/dev/null | head -n1)" = "active" ]
}
# 删旧放行/取消安全网前的竞态复查：本事务 fired 标记已出现、状态
# 文件已消失（回滚核验后自清）或剩余时间不足，都视为自动回滚已
# 触发/即将触发，调用方必须停手不删、不取消。返回 0=已触发或
# 剩余不足（停手），1=仍挂着且时间够（可继续）。
_exec_safety_fired_or_low() { # statefile [min_seconds]
  local _sf="$1" _min="${2:-30}" _unit
  [ -f "$_sf" ] || return 0
  _unit=$(sed -n 's/^unit=//p' "$_sf" 2>/dev/null | head -n1)
  [ -n "$_unit" ] || return 0
  [ -e "${_sf}.${_unit}.fired" ] && return 0
  _exec_safety_still_armed "$_sf" "$_min" || return 0
  return 1
}
# 删共享状态文件前核事务身份：文件里的 unit 必须与本事务一致才删，
# 别的事务（或遗留网）的状态绝不顺手删掉，否则那张网变孤儿。
# 返回 0 已删/本来就没有，1 身份不符或删除未验证（状态保留）。
_exec_safety_state_remove_if_unit() { # statefile unit
  local _sf="$1" _unit="$2" _cur _f
  [ -e "$_sf" ] || [ -L "$_sf" ] || return 0
  [ -f "$_sf" ] && [ ! -L "$_sf" ] || return 1
  _cur=$(sed -n 's/^unit=//p' "$_sf" 2>/dev/null | head -n1)
  [ "$_cur" = "$_unit" ] || return 1
  rm -f "$_sf" "${_sf}.fired" "${_sf}".*.fired 2>/dev/null || return 1
  [ ! -e "$_sf" ] && [ ! -L "$_sf" ] || return 1
  for _f in "${_sf}.fired" "${_sf}".*.fired; do
    [ -e "$_f" ] || [ -L "$_f" ] && return 1
  done
  return 0
}
# arm 任一失败出口统一走这里（调度失败/注册后验证不存在/状态落盘
# 失败/开机检查未验证）：停刚挂的 timer 并验证 timer 与恢复 service
# 都确证未执行。调度失败与验证不存在分开裁决：调度失败时 unit
# 可能根本没建出来，LoadState=not-found+inactive 确证不存在即
# 已取消、不写待恢复状态；验证不存在时 timer 可能已建出，须
# stop+验证（gone 同样算已取消）。取消已验证才删本事务状态
# （核身份）；取消未验证必须把状态落盘保留（unit/deadline/
# restore_cmd 齐全，deadline 用调用方真实到期时刻：10 分钟网
# +600、IPV6 guard +300，不在此另算），让 gate、doctor、开机
# 检查都看得见并阻断叠加，绝不留无状态的孤儿 timer 到点裸还原。
# 状态文件已有其他事务待恢复时绝不覆盖他人状态。状态也写不
# 进去时明说，不要关窗口。
# _exec_safety_arm_abort <unit> <module> [原因] [statefile]
#   [restore_cmd] [deadline_epoch] [schedule|verify|state|boot]
#   [额外状态行...]
_exec_safety_arm_abort() {
  local _unit="$1" _module="$2" _reason="${3:-安全网状态写入/回读核验失败}"
  local _statefile="${4:-}" _restore_cmd="${5:-}" _deadline="${6:-}" _mode="${7:-state}"
  if [ "$#" -ge 7 ]; then shift 7; else shift "$#"; fi
  case "$_deadline" in ''|*[!0-9]*) _deadline=$(( $(date +%s) + 600 )) ;; esac
  _EXEC_SAFETY_NET_UNVERIFIED="yes"
  _EXEC_SSH_TIMER_VERIFIED="no"; _EXEC_SSH_TIMER_CANCELLED="no"
  if _exec_safety_timer_cancelled_verified "$_unit"; then
    _EXEC_SSH_TIMER_CANCELLED="yes"
    if [ -n "$_statefile" ]; then
      _exec_safety_state_remove_if_unit "$_statefile" "$_unit" || true
      _exec_safety_boot_maybe_remove >/dev/null 2>&1 || true
    fi
    if [ "$_mode" = "schedule" ]; then
      echo "$_reason，已验证自动恢复 timer 不存在/已停、未写待恢复状态，安全网未挂上、本次操作未继续，先查 systemd 状态再重跑。"
    else
      echo "$_reason，已取消刚挂的自动恢复 timer 并验证已停，安全网未挂上、本次操作未继续，先查 systemd 与状态目录再重跑。"
    fi
  else
    local _kept=no
    if [ -n "$_statefile" ] && [ -n "$_restore_cmd" ]; then
      if [ -f "$_statefile" ] && grep -Fxq "unit=$_unit" "$_statefile" 2>/dev/null; then
        _kept=yes
      elif [ -e "$_statefile" ] || [ -L "$_statefile" ]; then
        # 已有其他事务待恢复状态：不覆盖他人状态（覆盖会让那张
        # 网变孤儿）；gate 已被它阻断，本次 timer 明说未验证。
        _kept=other
      elif _exec_safety_state_write "$_statefile" "$_unit" \
          "$_deadline" "$_restore_cmd" "$@"; then
        _kept=yes
      fi
      # 状态保留时尽量补开机检查：重启后也能恢复/重挂，不裸奔
      [ "$_kept" = "yes" ] && { _exec_safety_boot_install >/dev/null 2>&1 || true; }
    fi
    if [ "$_kept" = "yes" ]; then
      echo "$_reason，安全网未挂上、本次操作未继续；但取消 timer 未验证，状态已保留并阻断叠加改动，它到点可能自动还原一次，不要关窗口，等它还原或确认无误后再重跑（timer：$_unit.timer，状态可敲 vpsdazi doctor 查看）。"
    elif [ "$_kept" = "other" ]; then
      echo "$_reason，安全网未挂上、本次操作未继续；但取消 timer 未验证，且状态文件已有其他待恢复事务、未覆盖它，它到点可能自动还原一次，不要关窗口，等它还原或确认无误后再重跑（timer：$_unit.timer，状态可敲 vpsdazi doctor 查看）。"
    else
      echo "$_reason，安全网未挂上、本次操作未继续；但取消 timer 未验证且状态未能落盘，它到点可能自动还原一次，不要关窗口，等它还原或确认无误后再重跑（timer：$_unit.timer，状态可敲 vpsdazi doctor 查看）。"
    fi
  fi
  # 事务未成立：清入口记录，防陈旧记录影响后续独立 reload/restart
  # （恢复命令与状态文件里的入口信息已在挂网时嵌入/落盘，不受影响）
  _EXEC_SSH_ENTRY_UNIT=""; _EXEC_SSH_ENTRY_ENABLED=""; _EXEC_SSH_ENTRY_ACTIVE=""
  _exec_hist "$_module" "warn" "$_reason，已停手未继续后续操作（$_unit）"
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
for st in "$dir"/ssh-restore-*.state "$dir"/ufw-disable.state "$dir"/ufw-ipv6-guard.state; do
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
      if [ "\$remain" -gt 0 ]; then systemd-run --collect --on-active="\${remain}s" --unit="\$unit" /bin/sh -c "\$cmd" >/dev/null 2>&1 || sh -c "\$cmd"; fi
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
After=network.target ufw.service ssh.service sshd.service ssh.socket sshd.socket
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
  for st in "$(state_dir)"/ssh-restore-*.state "$(state_dir)/ufw-disable.state" "$(state_dir)/ufw-ipv6-guard.state"; do
    [ -f "$st" ] && found=1
  done
  if [ "$found" -eq 0 ]; then
    local _unit_file _script _en
    _unit_file=$(sysroot_path /etc/systemd/system/vpsdazi-safety-check.service)
    _script="$(state_dir)/safety-boot-check.sh"
    # 本来就没有开机检查（没装过/已清掉）直接算清净，不因
    # is-enabled 对不存在 unit 的含糊输出误判未清。
    if [ ! -e "$_unit_file" ] && [ ! -L "$_unit_file" ] && [ ! -e "$_script" ] && [ ! -L "$_script" ]; then
      _en=$(systemctl is-enabled vpsdazi-safety-check.service 2>/dev/null | head -n1 | tr -d ' \r')
      [ "$_en" != "enabled" ]
      return $?
    fi
    systemctl disable vpsdazi-safety-check.service >/dev/null 2>&1 || return 1
    rm -f "$_unit_file" "$_script" 2>/dev/null || return 1
    systemctl daemon-reload >/dev/null 2>&1 || return 1
    _en=$(systemctl is-enabled vpsdazi-safety-check.service 2>/dev/null | head -n1 | tr -d ' \r')
    [ ! -e "$_unit_file" ] && [ ! -L "$_unit_file" ] \
      && [ ! -e "$_script" ] && [ ! -L "$_script" ] \
      && [ "$_en" != "enabled" ]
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
  # 改前捕获真实入口 unit+原自启状态：恢复片段按记录 restart，
  # active+disabled 中途停服/重启后也拉得起且不擅自 enable。
  _exec_ssh_entry_capture || true
  unit="vpsdazi-ssh-restore-${module}-$(TZ=Asia/Shanghai date '+%Y%m%d%H%M%S')-$$"
  hist="$(state_dir)/history.log"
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
  if true; then
    # 恢复顺序铁律：先给恢复后端口加放行并验证，才删旧/新端口放行；
    # 关旧端口安全网 extra 为空时同样重加旧+新放行，防恢复双监听被拦。
    # 加/验失败保留全部放行（宁多一条，不锁死），核验标 unverified。
    local _allow_first="" _ep
    case "$expect_ports" in ''|unknown|*[!0-9,]*) ;;
      *)
        _allow_first="_af=ok; if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then"
        local _oifs="${IFS-$' \t\n'}"; IFS=','
        # shellcheck disable=SC2206
        local -a _eparr=($expect_ports)
        IFS="$_oifs"
        for _ep in "${_eparr[@]}"; do
          _ep=$(printf '%s' "$_ep" | tr -d ' ')
          case "$_ep" in ''|*[!0-9]*) continue ;; esac
          _allow_first="$_allow_first $(_exec_ufw_safety_allow_cmd "$_ep" _af fail);"
        done
        if [ -n "$extra" ]; then
          _allow_first="$_allow_first fi; if [ \"\$_af\" = ok ]; then $extra; else echo vpsdazi-restore-allow-failed-retain-all >> '$hist' 2>/dev/null || true; fi"
        else
          _allow_first="$_allow_first fi; [ \"\$_af\" = ok ] || echo vpsdazi-restore-allow-failed-retain-all >> '$hist' 2>/dev/null || true"
        fi
        ;;
    esac
    if [ -n "$_allow_first" ]; then restore_cmd="$restore_cmd; $_allow_first"; else restore_cmd="$restore_cmd; $extra"; fi
  fi
  restore_cmd="$restore_cmd; $(_exec_ssh_apply_cmd "${_EXEC_SSH_ENTRY_UNIT:-}")"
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
          *) listen_cmd="$listen_cmd; $(_exec_listen_verify_cmd "$_p" _l)" ;;
        esac
      done
      ;;
  esac
  [ -n "$fw_verify" ] || fw_verify="_fw=ok"
  # fw_verify 增旧/恢复后端口放行校验：UFW 已启用时每个 expect 端口
  # 必须有 ALLOW 行，缺一 _fw=fail，不清安全网状态。
  case "$expect_ports" in ''|unknown|*[!0-9,]*) ;;
    *)
      fw_verify="$fw_verify; if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then"
      fw_verify="$fw_verify if command -v iptables >/dev/null 2>&1 && iptables -S INPUT 2>/dev/null | grep -Eq '^-A INPUT -j ufw-before-input( |\$)'; then :; else _fw=fail; fi;"
      fw_verify="$fw_verify _i6=\$(ip6tables -S INPUT 2>/dev/null); case \"\$_i6\" in *ufw6-*|*'-P INPUT DROP'*) printf '%s' \"\$_i6\" | grep -Eq '^-A INPUT -j ufw6-before-input( |\$)' || _fw=fail ;; esac;"
      _oifs2="${IFS-$' \t\n'}"; IFS=','
      # shellcheck disable=SC2206
      _eparr2=($expect_ports)
      IFS="$_oifs2"
      for _ep in "${_eparr2[@]}"; do
        _ep=$(printf '%s' "$_ep" | tr -d ' ')
        case "$_ep" in ''|*[!0-9]*) continue ;; esac
        fw_verify="$fw_verify $(_exec_ufw_safety_allow_cmd "$_ep" _fw fail);"
      done
      fw_verify="$fw_verify fi; true"
      ;;
  esac
  # jail 双端口残留清理（ssh-port）：双监听同步过旧+新，定时恢复
  # 后 jail port 须同步回 expect 旧端口（真机残留 30804,30814）；
  # 只改自管 jail、已是旧端口不无谓重启、原已停不拉起、失败 _j=fail
  # 保留状态。片段自包含单行。
  local jail_cmd="_j=ok"
  if [ "$module" = "ssh-port" ]; then
    case "$expect_ports" in ''|unknown|*[!0-9,]*) ;;
      *)
        local _jail_path; _jail_path=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
        jail_cmd="_j=ok; _jf='$_jail_path'; if [ -f \"\$_jf\" ] && grep -q '^# vpsdazi' \"\$_jf\" 2>/dev/null; then _jp=\$(sed -n 's/^port[[:space:]]*=[[:space:]]*//p' \"\$_jf\" | head -n1 | tr -d ' '); if [ -n \"\$_jp\" ] && [ \"\$_jp\" != '$expect_ports' ]; then _ja=\$(systemctl is-active fail2ban 2>/dev/null | head -n1); sed -i 's/^port[[:space:]]*=.*/port = $expect_ports/' \"\$_jf\" 2>/dev/null || _j=fail; grep -Eq '^port[[:space:]]*=[[:space:]]*${expect_ports}[[:space:]]*\$' \"\$_jf\" 2>/dev/null || _j=fail; if command -v fail2ban-client >/dev/null 2>&1; then fail2ban-client -t >/dev/null 2>&1 || _j=fail; fi; if [ \"\$_ja\" = active ]; then systemctl restart fail2ban >/dev/null 2>&1 && [ \"\$(systemctl is-active fail2ban 2>/dev/null | head -n1)\" = active ] || _j=fail; fi; fi; fi"
        ;;
    esac
  fi
  # 分项核验各自记 ok/fail 并写进 history：只写总结果 unverified
  # 时事后无从定位是哪项误判（7.0.0 真机教训）。
  if [ "$backup" = "none" ]; then
    restore_cmd="$restore_cmd; $jail_cmd; $listen_cmd; $fw_verify; $(_exec_sshd_syntax_cmd); _c=fail; [ ! -e '$conf' ] && _c=ok; if [ \"\$_c\" = ok ] && [ \"\$_t\" = ok ] && [ \"\$_a\" = ok ] && [ \"\$_l\" = ok ] && [ \"\$_fw\" = ok ] && [ \"\$_j\" = ok ]; then _v=verified; else _v=unverified; fi"
  else
    restore_cmd="$restore_cmd; $jail_cmd; $listen_cmd; $fw_verify; $(_exec_sshd_syntax_cmd); _c=fail; cmp -s '$backup' '$conf' && _c=ok; if [ \"\$_c\" = ok ] && [ \"\$_t\" = ok ] && [ \"\$_a\" = ok ] && [ \"\$_l\" = ok ] && [ \"\$_fw\" = ok ] && [ \"\$_j\" = ok ]; then _v=verified; else _v=unverified; fi"
  fi
  restore_cmd="touch '$fired' 2>/dev/null; $restore_cmd; printf '%s|$module|timed-restore-fired|自动恢复已执行，核验结果：%s（conf=%s sshd-t=%s apply=%s listen=%s fw=%s jail=%s）\\n' \"\$(TZ=UTC date '+%Y-%m-%dT%H:%M:%SZ')\" \"\$_v\" \"\$_c\" \"\$_t\" \"\$_a\" \"\$_l\" \"\$_fw\" \"\$_j\" >> '$hist' 2>/dev/null || true; if [ \"\$_v\" = verified ]; then rm -f '$statefile' 2>/dev/null; fi"
  local deadline=$(( $(date +%s) + 600 ))
  if ! systemd-run --collect --on-active=10min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
    echo "拒绝继续修改 SSH：自动恢复调度失败，安全网未挂上。手动恢复命令（供参考）：$restore_cmd"
    _exec_safety_arm_abort "$unit" "$module" "自动恢复调度失败" \
      "$statefile" "$restore_cmd" "$deadline" "schedule" "module=$module" "conf=$conf" "backup=$backup" \
      "expect_ports=$expect_ports" "ssh_unit=${_EXEC_SSH_ENTRY_UNIT:-unknown}" \
      "ssh_unit_enabled=${_EXEC_SSH_ENTRY_ENABLED:-unknown}"
    return 1
  fi
  state=$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n 1)
  if [ "$state" != "active" ]; then
    echo "拒绝继续修改 SSH：自动恢复 timer 注册后验证不存在（状态：${state:-无法确认}），安全网未挂上。"
    _exec_safety_arm_abort "$unit" "$module" "自动恢复 timer 注册后验证不存在（状态：${state:-无法确认}）" \
      "$statefile" "$restore_cmd" "$deadline" "verify" "module=$module" "conf=$conf" "backup=$backup" \
      "expect_ports=$expect_ports" "ssh_unit=${_EXEC_SSH_ENTRY_UNIT:-unknown}" \
      "ssh_unit_enabled=${_EXEC_SSH_ENTRY_ENABLED:-unknown}"
    return 1
  fi
  # 恢复状态落盘+回读核验：失败停手（取消 timer、不修改），不吞错
  if ! _exec_safety_state_write "$(_exec_ssh_state_file "$module")" "$unit" \
      "$deadline" "$restore_cmd" \
      "module=$module" "conf=$conf" "backup=$backup" "expect_ports=$expect_ports" \
      "ssh_unit=${_EXEC_SSH_ENTRY_UNIT:-unknown}" \
      "ssh_unit_enabled=${_EXEC_SSH_ENTRY_ENABLED:-unknown}" \
      "armed_at=$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"; then
    _exec_safety_arm_abort "$unit" "$module" "安全网状态写入/回读核验失败" \
      "$statefile" "$restore_cmd" "$deadline" "state" "module=$module" "conf=$conf" "backup=$backup" \
      "expect_ports=$expect_ports" "ssh_unit=${_EXEC_SSH_ENTRY_UNIT:-unknown}" \
      "ssh_unit_enabled=${_EXEC_SSH_ENTRY_ENABLED:-unknown}"
    return 1
  fi
  # 开机检查装不上 = 安全网不完整（重启即裸奔）：fail-closed，
  # 取消刚挂 timer 并停手，绝不带着未验证安全网继续修改。
  if ! _exec_safety_boot_install; then
    _exec_safety_arm_abort "$unit" "$module" "安全网开机检查服务未验证（重启后可能不自动恢复）" \
      "$statefile" "$restore_cmd" "$deadline" "boot" "module=$module"
    return 1
  fi
  _EXEC_SSH_TIMER_VERIFIED="yes"
  _exec_ssh_timer_set "$module" "$unit"
  echo "安全网已在修改前启动并验证存在（含开机检查服务已启用）：10 分钟后会自动恢复原来的 SSH 配置（含防火墙/socket 状态）。"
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
  local module="${1:-ssh}" unit statefile rc
  unit=$(_exec_ssh_timer_get "$module")
  [ -n "$unit" ] || return 0
  statefile=$(_exec_ssh_state_file "$module")
  # 统一走程序内取消入口：停 timer+验证+删状态+清开机检查。
  # 状态文件已不在时只停 timer 并验证（无状态可删）；但 fired 标记
  # 还在说明自动恢复已触发（状态文件可能已被回滚自清），返回 2
  # 不冒充取消成功，标记保留供 doctor/history 核查。
  if [ -e "${statefile}.${unit}.fired" ]; then
    rc=2
  elif [ -f "$statefile" ]; then
    _exec_safety_cancel_state "$statefile"; rc=$?
  elif _exec_safety_timer_cancelled_verified "$unit"; then
    rc=0
  elif [ "$(_exec_safety_unit_state "${unit}.service")" = "active" ]; then
    rc=2
  else
    rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    _EXEC_SSH_TIMER_CANCELLED="yes"
    _exec_hist "$module" "timed-restore-cancelled" "取消自动恢复并验证已停、状态已删（$unit）"
    _exec_ssh_timer_set "$module" ""
    # 事务结束清入口记录，防陈旧记录影响后续独立 reload/restart
    _EXEC_SSH_ENTRY_UNIT=""; _EXEC_SSH_ENTRY_ENABLED=""; _EXEC_SSH_ENTRY_ACTIVE=""
    return 0
  fi
  _EXEC_SSH_TIMER_CANCELLED="no"
  _EXEC_SAFETY_NET_UNVERIFIED="yes"
  if [ "$rc" -eq 2 ]; then
    echo "警告：自动恢复已经触发/执行，取消来不及，新配置未保留；状态保留，恢复结果看 vpsdazi doctor / history。"
  else
    echo "警告：取消自动恢复失败或验证未通过，timer 可能还在。$(_exec_safety_cancel_hint ssh)。"
  fi
  # fired 返回 2 与取消失败 1 分开，调用方不得把已触发当取消成功
  [ "$rc" -eq 2 ] && return 2
  return 1
}

_EXEC_TEMP_KEY_DIR=""; _EXEC_TEMP_KEY_LOGICAL=""
_EXEC_SSH_KEY_VERIFIED=""
# 修改后等第二连接：用户输入 1 声明 + 程序核对新会话证据，两者齐才取消安全网
_exec_ssh_safety_net_wait() { # module ports [keep-net]
  local module="$1" ports="$2" keep_net="${3:-}" ans ev
  _EXEC_SSH_TIMER_UNIT=$(_exec_ssh_timer_get "$module")
  _EXEC_SSH_SECOND_CONN="unknown"
  if ! _exec_is_tty; then
    _EXEC_SSH_SECOND_CONN="unknown"; _EXEC_SSH_TIMER_CANCELLED="no"
    echo "非交互：安全网保留，10 分钟后自动恢复。$(_exec_safety_cancel_hint ssh)。"
    return 0
  fi
  _exec_ssh_snapshot_peers "$ports"
  local _guide_mode=any
  [ "$module" = "ssh-password-off" ] && _guide_mode=key
  _exec_ssh_login_guide "$ports" "$_guide_mode"
  echo "  程序会核对第二条连接，核对通过才取消自动恢复。直接回车=保留安全网，10 分钟后自动恢复。"
  local _try=0
  while [ "$_try" -lt 3 ]; do
  _try=$((_try + 1))
  _exec_prompt '新连接已登录成功请输入 1（回车=不确认）：'
  IFS= read -r ans || ans=""
  if [ "$ans" = "1" ] || [ "$ans" = "verified" ]; then
    local _ev_existing=""
    # Commit requires a new connection, never the previous verified session.
    if [ "$module" = "ssh-password-off" ] || [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
      ev=$(_exec_ssh_second_conn_evidence "$ports" publickey "$(_exec_target_user)" "$_ev_existing")
    else
      ev=$(_exec_ssh_second_conn_evidence "$ports" any "$(_exec_target_user)" "$_ev_existing")
    fi
    local _ev_retry=0
    while [ "$ev" = "no" ] && [ "$_ev_retry" -lt 2 ]; do
      _ev_retry=$((_ev_retry + 1)); sleep 1
      if [ "$module" = "ssh-password-off" ] || [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
        ev=$(_exec_ssh_second_conn_evidence "$ports" publickey "$(_exec_target_user)" "$_ev_existing")
      else
        ev=$(_exec_ssh_second_conn_evidence "$ports" any "$(_exec_target_user)" "$_ev_existing")
      fi
    done
    if [ "$ev" = "yes" ]; then
      _EXEC_SSH_SECOND_CONN="yes"
      [ "$module" = "ssh-password-off" ] && _EXEC_SSH_KEY_VERIFIED=yes
      echo "程序已核对到新的成功登录，新连接验证通过。"
      if [ "${_EXEC_SSH_SYNTAX_OK:-}" != yes ] || [ "${_EXEC_SSH_EFFECTIVE_OK:-}" != yes ] || [ "${_EXEC_SSH_LISTEN_OK:-}" != yes ]; then
        _EXEC_SSH_TIMER_CANCELLED=no
        echo "本机配置核对尚未完成，保留自动恢复保护。"
      elif [ "$keep_net" = "keep-net" ]; then
        _EXEC_SSH_TIMER_CANCELLED="pending"
        echo "新连接验证通过。安全网先不取消：自动关闭旧端口并本机复检后，再取消。"
      elif _exec_ssh_safety_net_cancel "$module"; then
        echo "自动恢复已取消并验证 timer 已停，新配置正式保留。"
      fi
      return 0
    fi
    _EXEC_SSH_SECOND_CONN="unknown"; _EXEC_SSH_TIMER_CANCELLED="no"
    echo "你已声明登录成功，但程序没核对到新的成功登录记录，输入本身不作证据。"
    if [ "$_try" -lt 3 ]; then
      echo "请确认新连接是照上面那行命令新登录的、且还连着；没连上就先登录成功再回来输入 1 重试（第 $_try/3 次）。"
      continue
    fi
    echo "安全网保留：保持新连接连着。$(_exec_safety_cancel_hint ssh)。"
    return 0
  fi
  break
  done
  _EXEC_SSH_SECOND_CONN="no"; _EXEC_SSH_TIMER_CANCELLED="no"
  echo "保留安全网：10 分钟后自动恢复。$(_exec_safety_cancel_hint ssh)。"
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
  # Include must be effective for the global section: an Include inside
  # Match, or relevant first-obtained directives before Include, can make
  # our drop-in ineffective. Block instead of overwriting user config.
  # 指令名大小写不敏感（sshd 关键字不分大小写），但 mawk 没有
  # gawk 的 IGNORECASE：只把指令名 tolower 比对，路径保持原样
  # 大小写敏感比对（/ETC/SSH/... 不是我们的 drop-in 目录）。
  # 指令与值可空白或单个 = 分隔（sshd_config 语法）。
  awk '
    BEGIN { seen=0; bad=0; inmatch=0 }
    {
      line=$0
      sub(/^[[:space:]]+/, "", line)
      if (line == "" || substr(line, 1, 1) == "#") next
      if (!match(line, /^[A-Za-z][A-Za-z0-9]*/)) next
      kw=tolower(substr(line, RSTART, RLENGTH))
      rest=substr(line, RLENGTH + 1)
      sub(/^[[:space:]]+/, "", rest)
      if (substr(rest, 1, 1) == "=") {
        rest=substr(rest, 2)
        sub(/^[[:space:]]+/, "", rest)
      } else if (rest != "" && substr(line, RLENGTH + 1, 1) !~ /[[:space:]]/) next
      if (kw == "match") { inmatch=1; next }
      if (kw == "include") {
        split(rest, parts, /[[:space:]]+/)
        if (parts[1] ~ /^(\/etc\/ssh\/)?sshd_config\.d\//) {
          if (inmatch) bad=1; else seen=1
        }
        next
      }
      if (!seen && (kw == "passwordauthentication" || kw == "kbdinteractiveauthentication" || kw == "challengeresponseauthentication" || kw == "pubkeyauthentication" || kw == "authenticationmethods" || kw == "authorizedkeysfile" || kw == "permitrootlogin" || kw == "port")) bad=1
    }
    END { exit !(seen && !bad) }
  ' "$main" 2>/dev/null
}
_exec_sshd_include_blocked() {
  _EXEC_STEP_STATE="blocked"
  _exec_detail "SSH 主配置 /etc/ssh/sshd_config 的 Include 位置或前置认证/端口指令会使 drop-in 不生效（Include 须在 Match 之前，且相关指令不能写在 Include 之前），已停止没有修改。手动补法：把 Include /etc/ssh/sshd_config.d/*.conf 放在主配置顶部、Match 之前，并移走 Include 前的冲突指令，sshd -t 校验后 systemctl reload ssh（socket 模式新连接自动读新配置，不用 reload），再重跑本步；搭子不自动改主配置。"
}


# 自动恢复已执行但核验误判/未清状态时的复检清理：这不是取消
# 保护提交新配置，而是证明回滚已经完成、残留记录可以清掉。
# 全部证据齐才清：已过恢复时刻 + 本事务 fired 标记 + timer 与
# 恢复 service 均确证已结束（inactive/failed，unknown 不算）+
# 配置已回到恢复前状态（backup=none/旧格式无 backup 时片段须
# 不在；有备份须与备份逐字一致）+ sshd -t 过 + 原端口真监听
# （双栈口径）+ UFW 启用时原端口放行齐全。缺一保留 state，
# 原因记 _EXEC_SAFETY_STALE_REASON 供上层明说，不再永久死锁
# 也绝不凭过期/声明盲删（7.0.0 真机：恢复成功、state 残留、
# 一条龙被永久阻断、history 无清理路径）。
_EXEC_SAFETY_STALE_REASON=""
_exec_safety_stale_reverify_clear() { # statefile
  local statefile="$1" unit module conf backup expect deadline now
  local timer_state svc_state listen_rc
  _EXEC_SAFETY_STALE_REASON=""
  if [ ! -f "$statefile" ] || [ -L "$statefile" ]; then
    _EXEC_SAFETY_STALE_REASON="状态文件无法确认"; return 1
  fi
  unit=$(sed -n 's/^unit=//p' "$statefile" 2>/dev/null | head -n1)
  module=$(sed -n 's/^module=//p' "$statefile" 2>/dev/null | head -n1)
  conf=$(sed -n 's/^conf=//p' "$statefile" 2>/dev/null | head -n1)
  backup=$(sed -n 's/^backup=//p' "$statefile" 2>/dev/null | head -n1)
  expect=$(sed -n 's/^expect_ports=//p' "$statefile" 2>/dev/null | head -n1)
  deadline=$(sed -n 's/^deadline_epoch=//p' "$statefile" 2>/dev/null | head -n1)
  if [ "$module" = "ufw-ipv6" ]; then
    # IPV6 切换保护残留复检：已过时刻+已触发+timer/service 已结束
    # + 配置与切换前备份一致 + UFW active + 自启恢复原值，全齐才清。
    local _gdef _gbak _gboot
    _gdef=$(sed -n 's/^def=//p' "$statefile" 2>/dev/null | head -n1)
    _gbak=$(sed -n 's/^bak=//p' "$statefile" 2>/dev/null | head -n1)
    _gboot=$(sed -n 's/^boot_was=//p' "$statefile" 2>/dev/null | head -n1)
    case "$unit" in ''|*[!A-Za-z0-9_.@-]*) _EXEC_SAFETY_STALE_REASON="定时器名无法确认"; return 1 ;; esac
    case "$deadline" in ''|*[!0-9]*) _EXEC_SAFETY_STALE_REASON="恢复时刻无法确认"; return 1 ;; esac
    now=$(date +%s)
    [ "$now" -ge "$deadline" ] || { _EXEC_SAFETY_STALE_REASON="还没到自动恢复时刻"; return 1; }
    [ -e "${statefile}.${unit}.fired" ] || { _EXEC_SAFETY_STALE_REASON="没有恢复已触发标记，不能证明自动恢复已执行"; return 1; }
    timer_state=$(_exec_safety_unit_state "${unit}.timer")
    svc_state=$(_exec_safety_unit_state "${unit}.service")
    case "$timer_state/$svc_state" in inactive/inactive|inactive/failed|failed/inactive|failed/failed) ;; *)
      _EXEC_SAFETY_STALE_REASON="timer/service 状态为 $timer_state/$svc_state，不能证明恢复已结束"; return 1 ;;
    esac
    case "$_gdef" in /*) ;; *) _EXEC_SAFETY_STALE_REASON="切换配置路径无法确认"; return 1 ;; esac
    if [ -z "$_gbak" ] || ! cmp -s "$_gbak" "$_gdef" 2>/dev/null; then
      _EXEC_SAFETY_STALE_REASON="IPV6 配置与切换前备份不一致，不能证明已恢复原样"; return 1
    fi
    if ! command -v ufw >/dev/null 2>&1 || ! LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
      _EXEC_SAFETY_STALE_REASON="UFW 未确认 active"; return 1
    fi
    case "$_gboot" in
      enabled|disabled)
        [ "$(systemctl is-enabled ufw 2>/dev/null | head -n1)" = "$_gboot" ] || {
          _EXEC_SAFETY_STALE_REASON="UFW 开机自启未恢复原值 $_gboot"; return 1; } ;;
      *) _EXEC_SAFETY_STALE_REASON="UFW 原自启状态无法确认"; return 1 ;;
    esac
    rm -f "$statefile" "${statefile}.fired" "${statefile}".*.fired 2>/dev/null
    if [ -e "$statefile" ] || [ -L "$statefile" ]; then _EXEC_SAFETY_STALE_REASON="清理残留状态文件失败"; return 1; fi
    _exec_safety_boot_maybe_remove >/dev/null 2>&1 || true
    _exec_hist "ufw-ipv6" "timed-restore-stale-cleared" "IPV6 切换保护自动恢复已完成并复检通过，残留状态已清理（$unit）"
    echo "IPV6 切换保护自动恢复已完成并复检通过：配置已恢复原样、UFW active、自启恢复原值。残留状态已清理，可以继续。"
    return 0
  fi
  case "$module" in
    ssh-port|ssh-port-close|ssh-password-off) ;;
    *) _EXEC_SAFETY_STALE_REASON="事务类型无法确认（${module:-未知}）"; return 1 ;;
  esac
  case "$unit" in ''|*[!A-Za-z0-9_.@-]*)
    _EXEC_SAFETY_STALE_REASON="定时器名无法确认"; return 1 ;;
  esac
  case "$deadline" in ''|*[!0-9]*)
    _EXEC_SAFETY_STALE_REASON="恢复时刻无法确认"; return 1 ;;
  esac
  now=$(date +%s)
  if [ "$now" -lt "$deadline" ]; then
    _EXEC_SAFETY_STALE_REASON="还没到自动恢复时刻"; return 1
  fi
  if [ ! -e "${statefile}.${unit}.fired" ]; then
    _EXEC_SAFETY_STALE_REASON="没有恢复已触发标记，不能证明自动恢复已执行"; return 1
  fi
  timer_state=$(_exec_safety_unit_state "${unit}.timer")
  svc_state=$(_exec_safety_unit_state "${unit}.service")
  case "$timer_state" in inactive|failed) ;; *)
    _EXEC_SAFETY_STALE_REASON="timer 状态为 $timer_state，不能证明恢复已结束"; return 1 ;;
  esac
  case "$svc_state" in inactive|failed) ;; *)
    _EXEC_SAFETY_STALE_REASON="恢复 service 状态为 $svc_state，不能证明恢复已结束"; return 1 ;;
  esac
  case "$expect" in ''|unknown|*[!0-9,]*)
    _EXEC_SAFETY_STALE_REASON="原端口记录无法确认"; return 1 ;;
  esac
  case "$conf" in /*) ;; *)
    _EXEC_SAFETY_STALE_REASON="恢复配置路径无法确认"; return 1 ;;
  esac
  if [ -n "$backup" ] && [ "$backup" != "none" ]; then
    if ! cmp -s "$backup" "$conf" 2>/dev/null; then
      _EXEC_SAFETY_STALE_REASON="配置与恢复前备份不一致，不能证明已恢复原配置"; return 1
    fi
  elif [ -e "$conf" ] || [ -L "$conf" ]; then
    _EXEC_SAFETY_STALE_REASON="搭子配置片段仍在（$conf），不能证明已恢复原配置"; return 1
  fi
  if ! _exec_sshd_syntax_ok; then
    _EXEC_SAFETY_STALE_REASON="sshd -t 未通过"; return 1
  fi
  _exec_ssh_listen_check "$expect" both; listen_rc=$?
  if [ "$listen_rc" -ne 0 ]; then
    _EXEC_SAFETY_STALE_REASON="原端口 $expect 未确认真监听"; return 1
  fi
  if ! _exec_ufw_ssh_allow_state "$expect"; then
    _EXEC_SAFETY_STALE_REASON="UFW 对原端口 $expect 的放行未确认齐全"; return 1
  fi
  # 清理前再核一次 timer/service，防复检期间恢复被重新拉起
  timer_state=$(_exec_safety_unit_state "${unit}.timer")
  svc_state=$(_exec_safety_unit_state "${unit}.service")
  case "$timer_state/$svc_state" in inactive/inactive|inactive/failed|failed/inactive|failed/failed) ;; *)
    _EXEC_SAFETY_STALE_REASON="timer/service 状态变为 $timer_state/$svc_state，不能证明恢复已结束"; return 1 ;;
  esac
  rm -f "$statefile" "${statefile}.fired" "${statefile}".*.fired 2>/dev/null
  if [ -e "$statefile" ] || [ -L "$statefile" ]; then
    _EXEC_SAFETY_STALE_REASON="清理残留状态文件失败"; return 1
  fi
  local _f
  for _f in "${statefile}.fired" "${statefile}".*.fired; do
    if [ -e "$_f" ] || [ -L "$_f" ]; then
      _EXEC_SAFETY_STALE_REASON="清理恢复触发标记失败"; return 1
    fi
  done
  if ! _exec_safety_boot_maybe_remove; then
    echo "提醒：残留状态已清理，但开机检查清理未验证；它没有状态文件可执行，不影响当前入口，下次挂安全网时会重新核对。"
  fi
  _exec_hist "$module" "timed-restore-stale-cleared" "自动恢复已完成并复检通过，残留状态已清理（$unit，原端口 $expect）"
  echo "自动恢复已完成并复检通过：已过恢复时刻、恢复已触发、timer 与恢复 service 均已结束、原配置已恢复、sshd -t 通过、原端口 $expect 真监听、防火墙放行核对齐全。残留状态已清理，可以重新迁移或继续。"
  return 0
}

# 遗留安全网程序内取消：只有能证明“当前要保留的入口”时才取消。
# ssh-port/ssh-port-close 的旧状态只记恢复端口、不记迁移目标，
# 新连接连旧端口不能证明新端口可达，一律保留保护等自动恢复；
# 但自动恢复已执行完的残留状态走复检清理（证明回滚完成，
# 不是提交迁移），复检不过明说原因、继续保留。
# ssh-password-off 须新连接 publickey 证据；UFW 须新连接证据。
# 光输入 1 不算验证通过。返回 0 已取消/已清理，2 保留/阻断。
_exec_safety_cancel_offer() { # statefile label
  local statefile="$1" label="${2:-安全网}" module ports auth ans ev
  module=$(sed -n 's/^module=//p' "$statefile" 2>/dev/null | head -n1)
  case "$statefile" in */ufw-disable.state) module="${module:-ufw}" ;; esac
  if _exec_safety_stale_reverify_clear "$statefile"; then
    return 0
  fi
  case "$module" in
    ufw-ipv6)
      echo "${label}是 UFW IPV6 切换保护：它到点会把 UFW 恢复到切换前状态，不能凭登录证据提前取消。等它自动恢复完成、状态清掉后再继续；不要单独停止 timer。"
      return 2 ;;
    ssh-port|ssh-port-close)
      echo "端口迁移事务尚未结束，现有记录不能证明最终目标入口。自动恢复完成复检未通过（${_EXEC_SAFETY_STALE_REASON:-原因无法确认}），保留自动恢复；等恢复完成并复检通过后重新迁移。不要单独停止 timer。"
      return 2 ;;
    ssh-password-off|ufw) ;;
    *)
      echo "${label}的事务类型无法确认（${module:-未知}），保留自动恢复，不凭声明取消。"
      return 2 ;;
  esac
  if ! _exec_is_tty; then
    echo "非交互不取消${label}。$(_exec_safety_cancel_hint "$([ "$module" = ufw ] && echo ufw || echo ssh)")"
    return 2
  fi
  ports=$(_exec_ssh_ports_known)
  case "$ports" in ''|unknown|*[!0-9,]*) echo "SSH 入口无法确认，保留${label}自动恢复。"; return 2 ;; esac
  auth=any
  if [ "$module" = "ssh-password-off" ] || [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then auth=publickey; fi
  echo "取消${label}前必须重新验证独立登录。当前窗口保持打开，不要关。"
  _exec_ssh_snapshot_peers "$ports"
  _exec_ssh_login_guide "$ports" "$([ "$auth" = publickey ] && echo key || echo any)"
  _exec_prompt '新连接登录成功后输入 1 请求检查（回车=保留自动恢复）：'
  if ! _exec_read_line; then echo "保留${label}自动恢复。"; return 2; fi
  ans="$_EXEC_READ_ANS"
  if [ "$ans" != "1" ] && [ "$ans" != "verified" ]; then
    echo "保留${label}自动恢复。"
    return 2
  fi
  ev=$(_exec_ssh_second_conn_evidence "$ports" "$auth" "$(_exec_target_user)")
  if [ "$ev" != "yes" ]; then
    echo "新连接证据不足（结果：$ev），光输入 1 不算验证通过，保留${label}自动恢复。"
    return 2
  fi
  if _exec_safety_cancel_state "$statefile"; then
    echo "${label}自动恢复已取消并验证 timer 已停、状态已删。"
    _exec_hist "$module" "timed-restore-cancelled" "遗留安全网经新连接证据取消（$statefile）"
    return 0
  fi
  echo "${label}取消未验证，状态保留。$(_exec_safety_cancel_hint "$([ "$module" = ufw ] && echo ufw || echo ssh)")"
  return 2
}

# 遗留安全网：上次改 SSH/UFW 后安全网还在倒计时就重跑，不能叠新改动，
# 否则旧 timer 到点会把新配置也还原。先确认能登录、取消旧网再继续。
_exec_leftover_safety_check() { # module statefile label
  local module="$1" statefile="$2" label="$3" unit deadline now timer_state svc_state when
  [ -f "$statefile" ] || [ -L "$statefile" ] || return 0
  unit=$(sed -n 's/^unit=//p' "$statefile" 2>/dev/null | head -n1)
  deadline=$(sed -n 's/^deadline_epoch=//p' "$statefile" 2>/dev/null | head -n1)
  now=$(date +%s)
  timer_state="unknown"; svc_state="unknown"
  if [ -n "$unit" ]; then
    timer_state=$(_exec_safety_unit_state "${unit}.timer")
    svc_state=$(_exec_safety_unit_state "${unit}.service")
  fi
  case "$deadline" in
    ''|*[!0-9]*) when="恢复时刻无法确认" ;;
    *) if [ "$now" -ge "$deadline" ]; then
         when="已过恢复时刻，可能已自动恢复或正在恢复"
       else
         when="约 $(( (deadline - now + 59) / 60 )) 分钟后自动还原"
       fi ;;
  esac
  # state 存在即待恢复：timer 查不到/inactive/unknown、deadline
  # 过期或损坏都不删 state、不叠加新改动。timer 不在可能是已触发、
  # 被裸停或 systemd 读不到，删状态会让开机检查与 doctor 全瞎。
  echo "提醒：上次的${label}安全网仍待处理（$when；timer 状态：$timer_state，恢复 service 状态：$svc_state），现在叠加新改动可能被它一起还原，或与待恢复状态打架。"
  if [ "$svc_state" = "active" ] || [ "$svc_state" = "activating" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "遗留安全网的恢复正在执行，这步先不改；等恢复完成并确认能登录后重跑。状态可敲 vpsdazi doctor 查看"
    return 2
  fi
  if _exec_safety_cancel_offer "$statefile" "${label}安全网"; then
    return 0
  fi
  _EXEC_STEP_STATE=blocked
  _exec_detail '上次恢复事务仍未结束；本次不叠加修改。请保留当前窗口，等待恢复后复检，或确认新连接能登录后重新运行一条龙由程序核对新连接再取消。'
  return 2
}

# ---------- 危险步：添加 SSH 公钥 ----------

# 用户粘贴公钥（不是私钥！），校验格式后写入 authorized_keys。
# 空输入=跳过返回 2；格式不对返回 2 不写入。
step_ssh_pubkey() { # [no-verify]：一条龙第6步调用时只写入，最终状态统一验证一次
  local key f dir _no_verify="${1:-}"
  if ! _exec_is_tty; then
    echo "添加公钥需要交互终端粘贴，这一步跳过。"
    return 2
  fi
  if ! _exec_ak_write_path_safe; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "authorized_keys 写入路径有软链接，已拒绝写入，没有做任何修改"
    return 2
  fi
  if ! _exec_home_strictmodes_ok; then
    _exec_home_strictmodes_blocked
    return 2
  fi
  echo "在你自己的电脑上准备好公钥整行（以 ssh-ed25519 或 ssh-rsa 开头的那一行），粘贴进来。"
  echo "还没有密钥的，先在自己电脑终端执行 ssh-keygen -t ed25519 生成，再把 .pub 公钥文件整行复制；"
  echo "具体怎么显示/复制不懂就问 AI 或查你客户端的官方说明。不要在服务器上生成，也不要粘私钥："
  echo "私钥只留在你自己电脑上，永远不要发到服务器。直接回车=跳过这一步。"
  while true; do
    _exec_prompt '公钥（回车跳过）：'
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
    _EXEC_KEY_EXPECT_FP=$(printf '%s\n' "$key" | ssh-keygen -lf /dev/stdin 2>/dev/null | awk 'NR==1 {print $2}')
    if [[ ! "$_EXEC_KEY_EXPECT_FP" =~ ^SHA256: ]]; then
      _EXEC_STEP_STATE=unknown; _exec_detail '公钥已在 authorized_keys，但指纹无法确认，保留原登录方式。'; return 2
    fi
    _EXEC_STEP_STATE="already_ok"
    echo "这把公钥已经在 authorized_keys 里了，不重复添加。"
    return 0
  fi
  _exec_ssh_snapshot_peers "$(_exec_ssh_ports_known)"
  _exec_ak_append_key "$f" "$key"; local _ak_rc=$?
  if [ "$_ak_rc" -ne 0 ] && [ "$_ak_rc" -ne 3 ]; then
    if [ "${_EXEC_AK_APPEND_STAGE:-}" = "verify" ]; then
      _EXEC_STEP_STATE="unknown"
      _exec_detail "公钥写入后回读计数对不上（应为旧可用数+1），无法确认旧公钥完整保留；保留原登录方式，不要关密码，先手动核对 authorized_keys"
      echo "写入后回读核对失败：可用公钥数不是旧数+1，无法确认旧公钥完整。保留原登录方式，不要关密码。"
      _EXEC_STEP_FAIL_CLASS="partial"
    else
      echo "读取/写入 authorized_keys 失败，没有生效，旧公钥未被覆盖。"
      _EXEC_STEP_FAIL_CLASS="restored"
    fi
    return 1
  fi
  _exec_fix_ak_owner
  chmod 700 "$dir" 2>/dev/null
  _EXEC_KEY_EXPECT_FP=$(printf '%s\n' "$key" | ssh-keygen -lf /dev/stdin 2>/dev/null | awk 'NR==1 {print $2}')
  if [[ ! "$_EXEC_KEY_EXPECT_FP" =~ ^SHA256: ]]; then
    _EXEC_STEP_STATE=unknown; _exec_detail '公钥已添加，但指纹无法确认，保留原登录方式。'; return 2
  fi
  if [ "$_no_verify" = "no-verify" ]; then
    _EXEC_STEP_STATE="success_verified"
    _EXEC_STEP_DETAIL="公钥已写入，关密码后统一验证最终状态"
    echo "公钥已添加。下一步关闭密码登录，然后只验一次新连接（验的就是最终状态）。"
    return 0
  fi
  echo "公钥已添加。现在验证这把密钥能否登录："
  _exec_ssh_login_guide "$(_exec_ssh_ports_known)" key
  _exec_prompt '新连接用密钥登录成功请输入 1（回车=稍后验证，不标已完成验证）：'
  local ans=""
  IFS= read -r ans || ans=""
  if { [ "$ans" = "1" ] || [ "$ans" = "verified" ]; } && [ "$(_exec_ssh_second_conn_evidence "$(_exec_ssh_ports_known)" publickey "$(_exec_target_user)")" = "yes" ]; then
    _EXEC_STEP_STATE="success_verified"
    _EXEC_STEP_DETAIL="公钥格式、写入、新连接登录验证全过"
    echo "新连接验证成功，公钥添加标已完成并验证。可以再回来考虑关闭密码登录。"
    _exec_hist "ssh-pubkey" "verified" "新连接密钥登录验证成功"
  else
    _EXEC_STEP_STATE="unknown"
    _EXEC_STEP_DETAIL="公钥已写入，待新连接登录验证"
    echo "公钥已写入但还没验证能登录，不标已完成验证（标未确认）。"
    echo "验证成功前不要关闭密码登录；验证后重跑一条龙或直接进入关密码步骤再确认。"
    _exec_hist "ssh-pubkey" "unverified" "公钥已写入，待新连接验证"
  fi
  return 0
}

# ---------- 危险步：关闭 SSH 密码登录 ----------

# 前置：已保存的公钥有有效公钥且检测确认公钥登录开启；
# 用户必须危险确认 + 输入 verified 表示已用新方式登录成功；
# sshd -t 校验、reload、sshd -T 验证，任一失败还原并验证（验不过标未确认）；
# 成功后挂 10 分钟自动恢复。
# 管理账户枚举（B8）：目标用户+root+sudo/wheel 补充成员+主组为
# sudo/wheel 者+sudoers/sudoers.d 直接授权用户与 %组展开。枚举不
# 可信（getent 读不到、sudoers 不可读、ALL 授权、别名/外部 include
# 解析不了）置 _EXEC_ADMIN_ENUM_UNKNOWN=yes，调用方 fail-closed；
# 只查管理账户，不扩大到全部用户。结果走全局变量输出
# （_EXEC_ADMIN_USERS 每行一个 + _EXEC_ADMIN_ENUM_UNKNOWN），
# 调用方必须直接调用、不能用 $()——子 shell 里置的标志回不来。
# @includedir /etc/sudoers.d 是发行版存量写法且该目录已被本函数
# 逐文件扫过，豁免不判 unknown；指向别处的 include 仍 unknown。
_EXEC_ADMIN_ENUM_UNKNOWN=""
_EXEC_ADMIN_USERS=""
_exec_admin_users() {
  _EXEC_ADMIN_ENUM_UNKNOWN=""
  _EXEC_ADMIN_USERS=""
  local _users="" _groups="" _g _line _gid _members _passwd_all _f _spec
  _users="$(_exec_target_user)
root"
  for _g in sudo wheel; do
    _line=$(getent group "$_g" 2>/dev/null)
    if [ -n "$_line" ]; then
      _gid=$(printf '%s' "$_line" | cut -d: -f3)
      _members=$(printf '%s' "$_line" | cut -d: -f4 | tr ',' '\n')
      _users="$_users
$_members"
      [ -n "$_gid" ] && _groups="$_groups $_gid"
    fi
  done
  _passwd_all=$(getent passwd 2>/dev/null)
  if [ -z "$_passwd_all" ]; then
    _EXEC_ADMIN_ENUM_UNKNOWN=yes
  elif [ -n "$_groups" ]; then
    _users="$_users
$(printf '%s\n' "$_passwd_all" | awk -F: -v gids="$_groups" 'BEGIN{n=split(gids,a," "); for(i=1;i<=n;i++) g[a[i]]=1} $4 in g {print $1}')"
  fi
  # sudoers 直接授权
  local _sudo_files="" _d
  [ -e "$(sysroot_path /etc/sudoers)" ] && _sudo_files="$(sysroot_path /etc/sudoers)"
  _d=$(sysroot_path /etc/sudoers.d)
  if [ -e "$_d" ] && [ ! -d "$_d" ]; then _EXEC_ADMIN_ENUM_UNKNOWN=yes; fi
  if [ -d "$_d" ]; then
    for _f in "$_d"/*; do
      if [ -L "$_f" ] && [ ! -e "$_f" ]; then _EXEC_ADMIN_ENUM_UNKNOWN=yes; continue; fi
      [ -f "$_f" ] || continue
      case "${_f##*/}" in *.*|*~) continue ;; esac
      _sudo_files="$_sudo_files $_f"
    done
  fi
  for _f in $_sudo_files; do
    if [ ! -r "$_f" ]; then _EXEC_ADMIN_ENUM_UNKNOWN=yes; continue; fi
    _spec=$(awk '
      function process(raw,   _l,_t,line,eq,head,n,f,spec,m,u,i) {
        _l=raw; sub(/^[[:space:]]+/, "", _l)
        if (_l ~ /^[#@]includedir[[:space:]]+/) {
          _t=_l; sub(/^[#@]includedir[[:space:]]+/, "", _t)
          sub(/[[:space:]].*$/, "", _t)
          if (_t != "/etc/sudoers.d" && _t != "/etc/sudoers.d/") print "UNKNOWN"
          return
        }
        if (_l ~ /^[#@]include[[:space:]]+/) { print "UNKNOWN"; return }
        if (_l ~ /^(#|$)/) return
        if (_l ~ /^(Defaults|Cmnd_Alias|Runas_Alias|Host_Alias)/) return
        if (_l ~ /^User_Alias/) { print "UNKNOWN"; return }
        line=_l; sub(/#.*$/, "", line)
        eq=index(line, "="); head=(eq>0?substr(line,1,eq-1):line)
        gsub(/[[:space:]]*,[[:space:]]*/, ",", head)
        sub(/^[[:space:]]+/, "", head)
        n=split(head, f, /[[:space:]]+/)
        spec=f[1]
        m=split(spec, u, ",")
        for (i=1;i<=m;i++) {
          if (u[i]=="ALL") print "UNKNOWN"
          else if (u[i] ~ /^%/) print "GROUP:" substr(u[i],2)
          else if (u[i] ~ /^[A-Za-z_][A-Za-z0-9_.-]*$/) print "USER:" u[i]
          else if (u[i]!="") print "UNKNOWN"
        }
      }
      {
        line=$0
        trimmed=line; sub(/^[[:space:]]+/, "", trimmed)
        # 注释行不续行拼接（#includedir/#include 指令除外，走 process）
        if (trimmed ~ /^#/ && trimmed !~ /^#[[:space:]]*include/) next
        # 行尾注释里的反斜杠不是续行，先剥注释再判续行
        if (trimmed !~ /^#/) sub(/[[:space:]]#.*$/, "", line)
        if (line ~ /\\[[:space:]]*$/) { sub(/\\[[:space:]]*$/, "", line); buf=buf line; next }
        process(buf line); buf=""
      }
      END { if (buf != "") process(buf) }' "$_f" 2>/dev/null) || { _EXEC_ADMIN_ENUM_UNKNOWN=yes; continue; }
    local _tok
    for _tok in $_spec; do
      case "$_tok" in
        UNKNOWN) _EXEC_ADMIN_ENUM_UNKNOWN=yes ;;
        USER:*) _users="$_users
${_tok#USER:}" ;;
        GROUP:*)
          _g="${_tok#GROUP:}"
          _line=$(getent group "$_g" 2>/dev/null)
          if [ -z "$_line" ]; then _EXEC_ADMIN_ENUM_UNKNOWN=yes; continue; fi
          _gid=$(printf '%s' "$_line" | cut -d: -f3)
          _users="$_users
$(printf '%s' "$_line" | cut -d: -f4 | tr ',' '\n')"
          if [ -n "$_passwd_all" ] && [ -n "$_gid" ]; then
            _users="$_users
$(printf '%s\n' "$_passwd_all" | awk -F: -v gid="$_gid" '$4==gid {print $1}')"
          elif [ -z "$_passwd_all" ]; then
            _EXEC_ADMIN_ENUM_UNKNOWN=yes
          fi
          ;;
      esac
    done
  done
  _EXEC_ADMIN_USERS=$(printf '%s\n' "$_users" | grep -v '^$' | sort -u)
}
# sshd 有效认证值快照（E1）：echo "password kbd"，读不到 echo unknown
_exec_sshd_auth_values() {
  local _t _pw _kbd
  _t=$(sshd -T 2>/dev/null) || { echo unknown; return 0; }
  _pw=$(printf '%s\n' "$_t" | awk '$1=="passwordauthentication"{print tolower($2)}' | head -n1)
  _kbd=$(printf '%s\n' "$_t" | awk '$1=="kbdinteractiveauthentication"||$1=="challengeresponseauthentication"{print tolower($2)}' | sort -u | tr '\n' ',' )
  case "$_pw" in yes|no) ;; *) echo unknown; return 0 ;; esac
  case "$_kbd" in yes,|no,) ;; *) echo unknown; return 0 ;; esac
  printf '%s %s\n' "$_pw" "${_kbd%,}"
}

step_ssh_password_off() {
  local conf content backup other ans listen_rc
  _exec_ssh_chain_reset
  _exec_leftover_safety_check "ssh-password-off" "$(_exec_ssh_state_file ssh-password-off)" "关密码" || return 2
  if _exec_step6_target_ok; then
    _EXEC_STEP_STATE="already_ok"
    echo "密码与键盘交互登录已关闭、公钥登录开启且有有效公钥，保持现状。"
    return 0
  fi
  if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
    echo "提醒：密码登录检测为已关闭，但检查没通过：$_EXEC_TARGET_REASON。继续前先核对这一项，不当已符合。"
  fi
  if ! _exec_authorized_keys_has_key; then
    _EXEC_STEP_STATE="blocked"
    echo "拒绝执行：authorized_keys 里没有有效公钥。先添加公钥并验证能登录，"
    echo "否则关掉密码就把自己锁在服务器外面了。"
    return 2
  fi
  if ! _exec_home_strictmodes_ok; then
    _exec_home_strictmodes_blocked
    return 2
  fi
  if [ "$(_d D_SSH_MATCH unknown)" = "yes" ] || [ "$(_d D_SSH_MATCH unknown)" = "unknown" ]; then
    _EXEC_STEP_STATE="blocked"
    if [ "$(_d D_SSH_MATCH unknown)" = "yes" ]; then
      echo "拒绝执行：SSH 配置有 Match 块且块内改了认证项，全局 sshd -T 评估不了"
    else
      echo "拒绝执行：SSH Match/外部 Include 证据不完整，无法确认没有 Match 块改认证项，全局 sshd -T 评估不了"
    fi
    echo "每个用户/地址的实际认证方式，关密码可能假报已关闭。先人工核对 Match 块与 Include"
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
    echo "提醒：$other 里写了允许密码登录。该文件可能优先于搭子配置，"
    echo "但最终以验证结果为准；验证未通过将尝试恢复原配置，不会覆盖整个文件。"
  fi
  # 关前本机核对：实际监听读不到/端口没在听就不关（不拿未知冒险）
  _exec_ssh_listen_check "$(_exec_ssh_ports_known)"; listen_rc=$?
  if [ "$listen_rc" -ne 0 ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "SSH 实际监听无法确认（端口 $(_exec_val "$(_exec_ssh_ports_known)")），先不关密码。确认 SSH 正在监听后再重跑这步。"
    echo "拒绝执行：SSH 实际监听无法确认，先不关密码。"
    return 2
  fi
  if ! confirm_danger "关闭 SSH 密码登录后，只能用密钥登录；关后只验一次新连接，失败可恢复。确定要关吗？"; then
    echo "已取消，没有关闭密码登录，也没有做任何修改。"
    return 2
  fi
  echo "接下来关闭密码登录，然后只验一次新连接：用你的私钥新开一个连接，"
  echo "能登录就正式保留；登不上不要关当前窗口，可在当前窗口立即恢复，"
  echo "或等 10 分钟安全网自动恢复。不要关当前窗口。"
  # 全部管理账户公钥核查：任一 sudo 账户无公钥则禁止全局关密码
  local _adm _adm_home _adm_missing=""
  local _permit_root
  _permit_root=$(sshd -T 2>/dev/null | sed -n 's/^permitrootlogin //p' | head -n1)
  local _adm_list
  _exec_admin_users
  _adm_list="$_EXEC_ADMIN_USERS"
  if [ "${_EXEC_ADMIN_ENUM_UNKNOWN:-}" = "yes" ] && [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "管理账户枚举无法确认完整（sudoers/用户组证据不完整），禁止全局关闭密码登录防锁死；先人工核对 sudo 账户清单并确认都有公钥"
    return 2
  fi
  for _adm in $_adm_list; do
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
  local _orig_auth
  _orig_auth=$(_exec_sshd_auth_values)
  _EXEC_SAFETY_EXPECT_PORTS="$(_exec_ssh_ports_known)"
  if ! _exec_ssh_safety_net_arm "$conf" "$pre_backup" "ssh-password-off"; then
    _EXEC_STEP_STATE="blocked"
    return 2
  fi
  if ! _exec_safety_still_armed "$(_exec_ssh_state_file ssh-password-off)" 120; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "安全网 timer 未确认仍挂着或剩余时间不足，写入前已停手，没有修改配置"
    _exec_ssh_safety_net_cancel "ssh-password-off" || true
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
  if ! _exec_sshd_syntax_ok; then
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
    # E1：与写入前记录的原值逐项比对；原值读不到保持 unconfirmed，
    # 不拿「不再是 no」冒充回到原状态（原状态可能本就部分关闭）。
    if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ] && [ "$_orig_auth" != "unknown" ] && \
       [ "$(_exec_sshd_auth_values)" = "$_orig_auth" ]; then
      _EXEC_ROLLBACK_VERIFIED="yes"
      _EXEC_STEP_FAIL_CLASS="restored"
      echo "配置已还原并验证：密码登录状态回到改之前（$_orig_auth）。"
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
  echo "密码登录已关闭，现在只能用密钥登录。下面只验一次新连接（最终状态）。"
  _exec_ssh_safety_net_wait "ssh-password-off" "$(_exec_ssh_ports_known)"
  if [ "${_EXEC_SSH_SECOND_CONN:-}" != "yes" ] && _exec_is_tty; then
    echo "新连接还没验证通过。登不上就输入 r 立即恢复密码登录；"
    _exec_prompt '输入 r 立即恢复，回车保留安全网（10 分钟后自动恢复）：'
    local _restore_ans=""; IFS= read -r _restore_ans || _restore_ans=""
    if [ "$_restore_ans" = "r" ] || [ "$_restore_ans" = "R" ]; then
      _exec_ssh_restore_verify "$conf" "$pre_backup" "ssh-password-off" "$(_exec_ssh_ports_known)" reload
      if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ]; then
        _exec_ssh_safety_net_cancel "ssh-password-off" || true
        _EXEC_STEP_STATE="skipped"
        _exec_detail "新连接未验证通过，已在当前窗口立即恢复密码登录并验证；先确认私钥能登录再重跑这步"
        _exec_hist "ssh-password-off" "rollback" "用户选择立即恢复，恢复已验证"
        return 2
      fi
      echo "立即恢复未完全确认，安全网保留：10 分钟后自动再恢复一次，不要关这个窗口。"
    fi
  fi
  [ "${_EXEC_SSH_TIMER_CANCELLED:-}" = "yes" ] && _EXEC_NEXT_PASSWORD_OFF="yes"
  _exec_ssh_chain_finish
  echo "想恢复密码登录：删掉 /etc/ssh/sshd_config.d/00-vpsdazi.conf，再 systemctl reload ssh（socket 模式新连接自动读新配置，不用 reload）。"
  return 0
}


# 改端口失败回滚：还原配置+reload；此前 ufw allow 过新端口的，同步
# 按编号删原始规则撤销，删不掉标 partial（不标 restored）。
# $1=conf $2=backup $3=new_port $4=ufw_added(yes/no)；设 _EXEC_STEP_FAIL_CLASS
_EXEC_SSH_SOCKET_UNIT=""
# 回滚真验证：文件恢复 + sshd -t + service/socket 生效 + 原端口
# 真监听，全过才 _EXEC_ROLLBACK_VERIFIED=yes（之后才可取消安全网）。
# _exec_ssh_restore_verify <conf> <backup> <module> <expect_ports> <reload|restart> [listen_mode]
# listen_mode 与正向路径同口径（socket 用 socket 模式、service 用
# both），不无条件 both 也不默认 auto 漏验一族；reload 可 auto。
_exec_ssh_restore_verify() {
  local conf="$1" backup="$2" module="$3" expect="$4" mode="${5:-reload}" listen_mode="${6:-auto}" listen_rc
  _EXEC_ROLLBACK_VERIFIED="no"
  _EXEC_SSH_KEY_VERIFIED=""  # 回滚清零：旧验证结论不再代表当前状态
  _exec_restore_file "$conf" "$backup" "$module"
  [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ] || return 1
  _exec_sshd_syntax_ok || return 1
  if [ "$mode" = "restart" ]; then
    _exec_ssh_restart_apply || return 1
  else
    _exec_ssh_reload || return 1
  fi
  _exec_ssh_listen_check "$expect" "$listen_mode"; listen_rc=$?
  [ "$listen_rc" -eq 0 ] || return 1
  _EXEC_ROLLBACK_VERIFIED="yes"
  return 0
}
# iptables INPUT 首匹配模拟（stdin 读 iptables -S INPUT 或 rules 文件）：
# 按规则顺序找第一条能决定新 TCP 连接去向的无限制规则——Oracle 等
# 布局策略 ACCEPT 但末尾一条无条件 REJECT，同样挡新端口，只看
# 策略 DROP 会漏检。来源/接口/limit 等受限 accept 不算全放行（记
# restricted-only，绝不据此补全来源放行），受限 drop 也不遮蔽。
# 回环限定（-i lo、-s/-d 回环地址）不决定外部新连接：无 dport 的
# lo ACCEPT 是标准布局必带项，计 restricted 会让新端口永远不
# insert（真机实测）；-i eth0/-s 来源无 dport 确实覆盖目标端口，
# 仍 restricted；! -i lo 覆盖全部外部接口，不构成限制。
# 否定形态按实际覆盖解析：! --ctstate ESTABLISHED 含 NEW、
# ! --ctstate NEW 不含 NEW、! --dport 22 覆盖其他端口；RETURN 按
# INPUT policy 裁决（policy 读不到 unknown）。认不出的相关选项
# unknown 停手，绝不误判 blocked 后 insert 扩大来源。
# 输出 allowed|restricted-only|blocked|open|unknown。
# awk 程序进安全网 restore_cmd 必须单行（状态文件逐行存储、开机
# 脚本 sed 只取一行），源码多行、加载时压成单行（A1）；程序内
# 不写 # 注释，压单行后注释会吞掉后面全部代码。--tcp-flags 是
# 双参 mask comp：非等号先跳 mask（可带 !），等号形式 val 已是
# mask，两种都还要再跳 comp 一参，漏跳会把 comp 当未知选项判
# unknown；comp 不是选项，不吞 -j。
# shellcheck disable=SC2016 # awk 程序字面量，恢复片段里同样单引号嵌入
_EXEC_IPT_AWK_SRC='function dmatch(v,   n,a,i,r) {
  n=split(v,a,",")
  for(i=1;i<=n;i++) {
    if(a[i]==port) return 1
    if(split(a[i],r,":")==2 && port>=r[1] && port<=r[2]) return 1
  }
  return 0
}
function has_new(v) { return (v ~ /(^|,)NEW(,|$)/) }
$1=="-P" && $2=="INPUT" { policy=$3; next }
/^:INPUT[[:space:]]/ { policy=$2; next }
$1=="-A" && $2=="INPUT" {
  proto=""; proto_neg=0; dport=""; dport_neg=0; target=""
  restricted=0; unknown_opt=0; skip_rule=0; neg=0
  for(i=3;i<=NF;i++) {
    t=$i; eq=index(t,"="); val=""
    if(eq>0 && substr(t,1,2)=="--") { val=substr(t,eq+1); t=substr(t,1,eq-1) }
    if(t=="!") { neg=1; continue }
    if(t=="-p" || t=="-s" || t=="-d" || t=="--ctstate" || t=="--state" || t=="-i" || t=="-o" || t=="--sport" || t=="--sports" || t=="--dport" || t=="--dports" || t=="-m") {
      if(val=="") { i++; val=$i; if(val=="!") { neg=1; i++; val=$i } }
    }
    if(t=="-p") { proto=val; proto_neg=neg }
    else if(t=="-s" || t=="-d") {
      if(val=="0.0.0.0/0" || val=="::/0") { if(neg) skip_rule=1 }
      else if(val=="127.0.0.0/8" || val=="127.0.0.1" || val=="127.0.0.1/32" || val=="::1" || val=="::1/128") { if(!neg) skip_rule=1 }
      else { restricted=1 }
    }
    else if(t=="--ctstate" || t=="--state") {
      if(neg) { if(has_new(val)) skip_rule=1 }
      else if(!has_new(val)) { skip_rule=1 }
    }
    else if(t=="-i") {
      if((val=="lo" || val=="lo+") && !neg) { skip_rule=1 }
      else if(!((val=="lo" || val=="lo+") && neg)) { restricted=1 }
    }
    else if(t=="-o" || t=="--sport" || t=="--sports" || t=="--tcp-flags" || t=="--limit" || t=="--limit-burst" || t=="--hashlimit" || t=="--hashlimit-burst" || t=="--hashlimit-mode" || t=="--hashlimit-name" || t=="--seconds" || t=="--hitcount" || t=="--name" || t=="--mask" || t=="--tcp-option" || t=="--mss" || t=="--length" || t=="--ttl-eq" || t=="--ttl-gt" || t=="--ttl-lt") {
      if(t=="-o" && (val=="lo" || val=="lo+") && !neg) { skip_rule=1 }
      else { restricted=1 }
      if(t=="--tcp-flags") {
        if(val=="") { i++; if($i=="!") { i++ } }
        if(i<NF && substr($(i+1),1,1)!="-") { i++ }
      }
      else if(val=="" && t!="-o" && t!="--sport" && t!="--sports") { i++; if($i=="!") { i++ } }
    }
    else if(t=="--dport" || t=="--dports") { dport=val; dport_neg=neg }
    else if(t=="-m") {
      if(val!="tcp" && val!="udp" && val!="multiport" && val!="comment" && val!="conntrack" && val!="state") restricted=1
    }
    else if(t=="--comment") {
      if(val=="") {
        i++
        if(substr($i,1,1)=="\"" && substr($i,length($i),1)!="\"") {
          while(i<NF && substr($(i+1),length($(i+1)),1)!="\"") i++
          i++
        }
      }
    }
    else if(t=="--syn" || t=="-f" || t=="--fragment" || t=="--rsource" || t=="--rdest" || t=="--set" || t=="--rcheck" || t=="--update" || t=="--remove" || t=="--reap" || t=="--rttl") { restricted=1 }
    else if(t=="-j" || t=="-g") {
      target=val
      if(target=="") { i++; target=$i }
      if(t=="-g") unknown_opt=1
    }
    else if(t=="--reject-with" || t=="--log-prefix" || t=="--log-level") {
      if(val=="") {
        i++
        if(substr($i,1,1)=="\"" && substr($i,length($i),1)!="\"") {
          while(i<NF && substr($(i+1),length($(i+1)),1)!="\"") i++
          i++
        }
      }
    }
    else if(t=="--log-tcp-options" || t=="--log-ip-options" || t=="--log-uid") { }
    else { unknown_opt=1 }
    neg=0
  }
  if(skip_rule) next
  if(proto!="") {
    if(proto_neg) { if(proto=="tcp" || proto=="all" || proto=="6") next }
    else if(proto!="tcp" && proto!="all" && proto!="6") { next }
  }
  if(dport!="") {
    if(dport_neg) { if(dmatch(dport)) next }
    else if(!dmatch(dport)) { next }
  }
  if(target=="LOG" || target=="NFLOG" || target=="ULOG" || target=="MARK" || target=="CONNMARK" || target=="SET" || target=="TEE" || target=="TRACE" || target=="AUDIT" || target=="CHECKSUM" || target=="DSCP" || target=="ECN" || target=="HL" || target=="RATEEST" || target=="SECMARK" || target=="SYNPROXY" || target=="TCPMSS" || target=="TOS" || target=="TTL") next
  if(unknown_opt) { print "unknown"; decided=1; exit }
  if(target!="ACCEPT" && target!="DROP" && target!="REJECT" && target!="RETURN" && target!="") { print "unknown"; decided=1; exit }
  if(target=="") next
  if(target=="RETURN") {
    if(policy=="") { print "unknown"; decided=1; exit }
    if(restricted) {
      if(policy=="ACCEPT") restricted_accept=1
      next
    }
    if(policy=="ACCEPT") { print "allowed"; decided=1; exit }
    print (restricted_accept ? "restricted-only" : "blocked"); decided=1; exit
  }
  if(restricted) {
    if(target=="ACCEPT") restricted_accept=1
    next
  }
  if(target=="ACCEPT") { print "allowed"; decided=1; exit }
  print (restricted_accept ? "restricted-only" : "blocked"); decided=1; exit
}
END {
  if(decided) exit
  if(policy=="DROP" || policy=="REJECT") { print (restricted_accept ? "restricted-only" : "blocked") }
  else if(policy=="ACCEPT") { print "open" }
  else { print "unknown" }
}'
_EXEC_IPT_AWK=$(_exec_awk_oneline "$_EXEC_IPT_AWK_SRC")
_exec_iptables_first_match() { # port；stdin=-S INPUT 输出
  awk -v port="$1" "$_EXEC_IPT_AWK"
}
# ip6tables 地址族不支持（内核关 IPv6）按不存在处理：这一族
# 没有规则层、没有来源限定可扩大，不是读不到。只认明确的
# 地址族/协议不支持与表不存在报错；"can't initialize" 是
# 通用前缀，Permission denied 等也带它，绝不能认，其他
# 失败一律 unknown。
_exec_ip6_family_unsupported() { # stderr 文本
  case "$1" in
    *"Address family not supported"*|*"Protocol not supported"*|*"Table does not exist"*) return 0 ;;
    *) return 1 ;;
  esac
}
_exec_iptables_state() { # iptables|ip6tables port -> allowed|restricted-only|blocked|open|absent|unknown
  local _cmd="$1" _port="$2" _out _err _rc
  command -v "$_cmd" >/dev/null 2>&1 || { echo unknown; return 0; }
  _err=$(mktemp 2>/dev/null) || _err=""
  _out=$(LC_ALL=C "$_cmd" -S INPUT 2>"${_err:-/dev/null}"); _rc=$?
  if [ "$_rc" -ne 0 ]; then
    if [ "$_cmd" = "ip6tables" ] && [ -n "$_err" ] \
       && _exec_ip6_family_unsupported "$(cat "$_err" 2>/dev/null)"; then
      rm -f "$_err"; echo absent; return 0
    fi
    [ -n "$_err" ] && rm -f "$_err"
    echo unknown; return 0
  fi
  [ -n "$_err" ] && rm -f "$_err"
  [ -n "$_out" ] || { echo unknown; return 0; }
  printf '%s\n' "$_out" | _exec_iptables_first_match "$_port"
}
# 安全网恢复片段：按首匹配有效状态核验（不是 -C 存在性——被末尾
# REJECT 遮蔽的 accept 存在也不算放行，删掉本次新增后旧遮蔽规则
# 还在也不算没删净）。
_exec_iptables_verify_cmd() { # iptables|ip6tables port allowed|absent varname
  local _cmd="$1" _port="$2" _expect="$3" _var="$4"
  case "$_cmd" in iptables|ip6tables) ;; *) return 1 ;; esac
  case "$_port" in ''|*[!0-9]*) return 1 ;; esac
  case "$_expect" in allowed|absent) ;; *) return 1 ;; esac
  case "$_var" in _fw|_af|_l|_v) ;; *) return 1 ;; esac
  # 工具失败/空输出/判定 unknown 一律失败，absent 不靠读不到假
  # 通过；唯一例外 ip6tables 地址族不支持按不存在：absent 过、
  # allowed 不过（与 _exec_iptables_state 同口径）。
  printf '%s' "_iv_e=\$(mktemp 2>/dev/null); _iv_o=\$($_cmd -S INPUT 2>\"\${_iv_e:-/dev/null}\"); _iv_r=\$?; _iv_s=\$(printf '%s\n' \"\$_iv_o\" | awk -v port=$_port '$_EXEC_IPT_AWK'); if [ \"\$_iv_r\" -ne 0 ] && [ \"$_cmd\" = ip6tables ] && [ -n \"\$_iv_e\" ] && grep -Eq 'Address family not supported|Protocol not supported|Table does not exist' \"\$_iv_e\" 2>/dev/null; then [ $_expect = absent ] || $_var=fail; elif [ \"\$_iv_r\" -ne 0 ] || [ -z \"\$_iv_o\" ]; then $_var=fail; else case \"\$_iv_s\" in allowed) [ $_expect = allowed ] || $_var=fail ;; blocked|open|restricted-only) [ $_expect = absent ] || $_var=fail ;; *) $_var=fail ;; esac; fi; [ -n \"\$_iv_e\" ] && rm -f \"\$_iv_e\"; true"
}
# iptables/nft 运行时放行持久化判定：分族核对——需要哪族就哪族的
# 落盘文件含无限制放行（首匹配模拟，来源限定不算）且持久化服务
# 已启用，才 confirmed；只有 rules.v4 不能冒充双族已落盘（P0）。
_exec_fw_persistence_check() { # type port [v4|v6|both] -> confirmed|unconfirmed
  local type="$1" port="$2" need="${3:-both}" f fam
  case "$need" in v4|v6|both) ;; *) echo unconfirmed; return 0 ;; esac
  case "$type" in
    iptables)
      [ "$(systemctl is-enabled netfilter-persistent 2>/dev/null | head -n1)" = "enabled" ] || { echo unconfirmed; return 0; }
      for fam in v4 v6; do
        case "$need" in both|"$fam") ;; *) continue ;; esac
        f=$(sysroot_path "/etc/iptables/rules.$fam")
        if [ ! -f "$f" ] || [ "$(_exec_iptables_first_match "$port" < "$f" 2>/dev/null)" != "allowed" ]; then
          echo unconfirmed; return 0
        fi
      done
      echo confirmed ;;
    nft)
      f=$(sysroot_path /etc/nftables.conf)
      if [ -f "$f" ] && _exec_nft_persist_verdict "$port" < "$f" 2>/dev/null \
         && [ "$(systemctl is-enabled nftables 2>/dev/null | head -n1)" = "enabled" ]; then
        echo confirmed
      else
        echo unconfirmed
      fi ;;
    ufw) echo confirmed ;;
    *) echo unconfirmed ;;
  esac
}
# 新端口继承旧端口来源限制：旧端口 restricted-only（只对限定来源
# 开放）时，新端口必须已有等效 restricted-only 放行才继续；新端口
# 无规则（程序会自动补 anywhere）或已是 anywhere，都会把来源限定
# 扩大成全网开放，停手让用户先给新端口加等效来源限定、或明确决定
# 放宽后手动处理。旧分类 unknown 停手（读不到不等于无限制）；
# 旧 anywhere/allowed/open/blocked 不设限（blocked 入口本已封死，
# 迁移是修复）。UFW/iptables 按族比，nft 按每条 drop 链比。
# 返回 0 可继续，1 停手（原因在 _EXEC_RESTRICTION_DETAIL）。
_EXEC_RESTRICTION_DETAIL=""
_exec_ssh_restriction_inherit_check() { # old_ports_csv new_port
  local old_ports="$1" new_port="$2" _op _old _new _fam _cmd _chain
  _EXEC_RESTRICTION_DETAIL=""
  case "$new_port" in ''|*[!0-9]*) _EXEC_RESTRICTION_DETAIL="新端口数据不合法，无法核对来源限定继承"; return 1 ;; esac
  # UFW 已启用：按族比对；v6 已有来源限定在 IPV6=yes/unknown
  # 时恒比（sysctl 禁用也不跳，allow 会写 v6 tuple 扩大来源），
  # IPV6=no 时 allow 只写 v4、不扩大 v6 受限，合法跳过
  if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
    local _oifs="${IFS-$' \t\n'}"; IFS=','
    # shellcheck disable=SC2206
    local -a _oplist=($old_ports)
    IFS="$_oifs"
    for _op in "${_oplist[@]}"; do
      _op=$(printf '%s' "$_op" | tr -d ' ')
      case "$_op" in ''|*[!0-9]*) continue ;; esac
      [ "$_op" = "$new_port" ] && continue
      for _fam in v4 v6; do
        if [ "$_fam" = "v6" ]; then
          _old=$(_exec_ufw_allow_class "$_op" tcp v6only)
          _new=$(_exec_ufw_allow_class "$new_port" tcp v6only)
        else
          _old=$(_exec_ufw_allow_class "$_op" tcp)
          _new=$(_exec_ufw_allow_class "$new_port" tcp)
        fi
        case "$_old" in
          restricted-only)
            if [ "$_fam" = "v6" ] && [ "$(detect_ufw_ipv6_cfg "$(sysroot_path /etc/default/ufw)" 2>/dev/null)" = "no" ]; then
              :
            elif [ "$_new" != "restricted-only" ]; then
              _EXEC_RESTRICTION_DETAIL="旧端口 $_op/tcp（$_fam）已有来源限定放行，新端口 $new_port/tcp（$_fam）当前是 ${_new}，继续迁移会自动补全来源放行、把来源限定扩大成全网开放。先手动给新端口加与旧端口等效的来源限定规则（如 ufw allow from <来源网段> to any port $new_port proto tcp）再重跑；或明确决定放宽时手动放行新端口并自行验证后再迁移"
              return 1
            fi ;;
          unknown)
            _EXEC_RESTRICTION_DETAIL="旧端口 $_op/tcp（$_fam）放行分类无法确认，无法核对来源限定是否会被扩大，停手不迁移；先手动核对 ufw status numbered"
            return 1 ;;
        esac
      done
    done
    return 0
  fi
  # UFW 未启用：iptables 两族 + nft 每条 drop 链
  local _oifs2="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a _oplist2=($old_ports)
  IFS="$_oifs2"
  for _op in "${_oplist2[@]}"; do
    _op=$(printf '%s' "$_op" | tr -d ' ')
    case "$_op" in ''|*[!0-9]*) continue ;; esac
    [ "$_op" = "$new_port" ] && continue
    for _cmd in iptables ip6tables; do
      command -v "$_cmd" >/dev/null 2>&1 || continue
      _old=$(_exec_iptables_state "$_cmd" "$_op")
      _new=$(_exec_iptables_state "$_cmd" "$new_port")
      case "$_old" in
        restricted-only)
          if [ "$_new" != "restricted-only" ]; then
            _EXEC_RESTRICTION_DETAIL="旧端口 $_op/tcp（$_cmd）已有来源限定放行，新端口 $new_port/tcp 当前是 ${_new}，继续迁移会自动补全来源放行、把来源限定扩大成全网开放。先手动给新端口加与旧端口等效的来源限定规则再重跑；或明确决定放宽时手动放行新端口并自行验证后再迁移"
            return 1
          fi ;;
        unknown)
          # iptables 与 nft 是两层分别裁决：这一层读不到就记下
          # 停手，nft 段查得再清也不清零这一层 unknown。
          _EXEC_RESTRICTION_DETAIL="旧端口 $_op/tcp（$_cmd）放行分类无法确认，无法核对来源限定是否会被扩大，停手不迁移；先手动核对 $_cmd -S INPUT"
          ;;
      esac
    done
    if command -v nft >/dev/null 2>&1; then
      local _chains; _chains=$(_exec_nft_drop_chains 2>/dev/null)
      if [ -n "$_chains" ]; then
        # nft 层单独裁决：只追加 nft 自己的停手原因，
        # 不清零 iptables 层已记的 unknown（两层分别裁决）
        while IFS= read -r _chain; do
          [ -n "$_chain" ] || continue
          # shellcheck disable=SC2086
          _old=$(_exec_nft_rule_state $_chain "$_op")
          # shellcheck disable=SC2086
          _new=$(_exec_nft_rule_state $_chain "$new_port")
          case "$_old" in
            restricted-only)
              if [ "$_new" != "restricted-only" ]; then
                _EXEC_RESTRICTION_DETAIL="${_EXEC_RESTRICTION_DETAIL:+$_EXEC_RESTRICTION_DETAIL；}旧端口 $_op/tcp（nft 链 $_chain）已有来源限定放行，新端口 $new_port/tcp 当前是 ${_new}，继续迁移会自动补全来源放行、把来源限定扩大成全网开放。先手动给新端口加与旧端口等效的来源限定规则再重跑；或明确决定放宽时手动放行新端口并自行验证后再迁移"
                return 1
              fi ;;
            unknown)
              _EXEC_RESTRICTION_DETAIL="${_EXEC_RESTRICTION_DETAIL:+$_EXEC_RESTRICTION_DETAIL；}旧端口 $_op/tcp（nft 链 $_chain）放行分类无法确认，无法核对来源限定是否会被扩大，停手不迁移；先手动核对 nft list ruleset"
              return 1 ;;
          esac
        done <<EOF_CHAINS
$_chains
EOF_CHAINS
      fi
    fi
    [ -n "$_EXEC_RESTRICTION_DETAIL" ] && return 1
  done
  return 0
}
# 落盘未加载规则检查（关旧前，全部防火墙类型都查）：运行时看着
# 开放、但重启会加载的落盘规则只放旧端口时，关旧后重启新端口被
# 拦、旧已关=失联。netfilter-persistent/nftables 已启用且落盘
# 文件存在时，新端口在落盘规则里必须 allowed/open（nft 含
# include 看不全=未确认）；服务 disabled/masked/not-found
# （服务根本不存在）文件不会加载、文件不存在=无落盘规则，均
# 放行；状态读不到且文件拦截=未确认。UFW ENABLED 读不到时
# 先看服务状态：服务 disabled/masked/not-found 重启不会加载，
# 不因 ENABLED unknown 误拦。
# UFW 运行时 inactive 但 ufw.conf ENABLED=yes 且服务 enabled 时，
# 已保存规则重启会加载，新端口须 anywhere。
# 输出 confirmed|unconfirmed，明细在 _EXEC_PERSISTED_DETAIL。
_EXEC_PERSISTED_DETAIL=""
# UFW 已保存规则双族检查（ENABLED=yes 与 ENABLED 读不到共用
# 同一口径：读不到时服务 enabled/不明同样可能重启加载，只查
# v4 会漏 v6 已保存规则关旧后重启拦截）。$1=port $2=yes|unknown
# $3=服务状态；0=双族 anywhere（IPV6 未开不查 v6），1=未确认
# 明细在 _EXEC_PERSISTED_DETAIL。
_exec_ufw_saved_dual_check() {
  local port="$1" mode="$2" svc="$3" st
  st=$(_exec_ufw_saved_acl_state "$(sysroot_path /etc/ufw/user.rules)" "$port" tcp)
  if [ "$st" != "anywhere" ]; then
    if [ "$mode" = "yes" ]; then
      _EXEC_PERSISTED_DETAIL="UFW 已保存规则（ufw.conf ENABLED=yes、服务 ${svc:-状态无法确认}，重启会加载）对新端口 $port/tcp 是 ${st:-无法确认}，关旧后重启可能被拦"
    else
      _EXEC_PERSISTED_DETAIL="UFW 配置 ENABLED 读不到、服务 ${svc:-状态无法确认} 且已保存规则对新端口 $port/tcp 是 ${st:-无法确认}，无法确认重启后是否加载拦截"
    fi
    return 1
  fi
  # 落盘/重启类：sysctl 禁用不跳 v6（重启后可能恢复），只认
  # 内核缺失；cfg unknown 不当 no，一并查已保存 v6。
  local _cfg6; _cfg6=$(detect_ufw_ipv6_cfg "$(sysroot_path /etc/default/ufw)" 2>/dev/null)
  if { [ "$_cfg6" = "yes" ] || [ "$_cfg6" = "unknown" ]; } && ! _exec_ipv6_kernel_disabled; then
    st=$(_exec_ufw_saved_acl_state "$(sysroot_path /etc/ufw/user6.rules)" "$port" tcp)
    if [ "$st" != "anywhere" ]; then
      if [ "$mode" = "yes" ]; then
        _EXEC_PERSISTED_DETAIL="UFW 已保存 IPv6 规则（重启会加载）对新端口 $port/tcp 是 ${st:-无法确认}，关旧后重启可能被拦"
      else
        _EXEC_PERSISTED_DETAIL="UFW 配置 ENABLED 读不到、服务 ${svc:-状态无法确认} 且已保存 IPv6 规则对新端口 $port/tcp 是 ${st:-无法确认}，无法确认重启后是否加载拦截"
      fi
      return 1
    fi
  fi
  return 0
}
_exec_fw_persisted_new_port_state() { # port
  local port="$1" f fam st en
  _EXEC_PERSISTED_DETAIL=""
  # netfilter-persistent 落盘
  en=$(systemctl is-enabled netfilter-persistent 2>/dev/null | head -n1)
  for fam in v4 v6; do
    f=$(sysroot_path "/etc/iptables/rules.$fam")
    [ -f "$f" ] || continue
    case "$en" in disabled|masked|not-found) continue ;; esac
    st=$(_exec_iptables_first_match "$port" < "$f" 2>/dev/null)
    case "$st" in
      allowed|open) ;;
      *)
        _EXEC_PERSISTED_DETAIL="落盘规则 $f（netfilter-persistent ${en:-状态无法确认}，重启会加载）对新端口 $port/tcp 是 ${st:-无法确认}，关旧后重启可能被拦"
        echo unconfirmed; return 0 ;;
    esac
  done
  # nftables 落盘
  en=$(systemctl is-enabled nftables 2>/dev/null | head -n1)
  f=$(sysroot_path /etc/nftables.conf)
  if [ -f "$f" ]; then
    case "$en" in
      disabled|masked|not-found) ;;
      *)
        if grep -Eq '^[[:space:]]*include[[:space:]]' "$f" 2>/dev/null; then
          _EXEC_PERSISTED_DETAIL="落盘规则 $f 含 include 指令、看不全（nftables ${en:-状态无法确认}，重启会加载），无法确认新端口 $port/tcp 重启后放行"
          echo unconfirmed; return 0
        fi
        if grep -q 'hook input' "$f" 2>/dev/null && ! _exec_nft_persist_verdict "$port" < "$f" 2>/dev/null; then
          _EXEC_PERSISTED_DETAIL="落盘规则 $f（nftables ${en:-状态无法确认}，重启会加载）未放行新端口 $port/tcp，关旧后重启可能被拦"
          echo unconfirmed; return 0
        fi ;;
    esac
  fi
  # UFW 已保存未加载
  if command -v ufw >/dev/null 2>&1 && ! LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
    local _conf _enabled _svc
    _conf=$(sysroot_path /etc/ufw/ufw.conf)
    if [ -f "$_conf" ]; then
      _enabled=$(sed -n 's/^[[:space:]]*ENABLED[[:space:]]*=[[:space:]]*//p' "$_conf" 2>/dev/null | head -n1 | tr -d ' \r')
      _svc=$(systemctl is-enabled ufw 2>/dev/null | head -n1)
      case "$_enabled" in
        no) ;;
        yes)
          case "$_svc" in
            disabled|masked|not-found) ;;
            *) _exec_ufw_saved_dual_check "$port" yes "$_svc" || { echo unconfirmed; return 0; } ;;
          esac ;;
        *)
          # ENABLED 读不到先看服务状态：服务未启用/不存在重启
          # 不会加载已保存规则，放行；服务 enabled/状态不明才查，
          # 且与 ENABLED=yes 共用双族检查（只查 v4 会漏 v6）
          case "$_svc" in
            disabled|masked|not-found) ;;
            *) _exec_ufw_saved_dual_check "$port" unknown "$_svc" || { echo unconfirmed; return 0; } ;;
          esac ;;
      esac
    fi
  fi
  echo confirmed
}
_EXEC_SSH_FW_PERSIST=""
# iptables IPv4和IPv6两边分别记录：每栈改前是否已有效放行（PRE=yes
# 只认首匹配 allowed）、本次有没有新增（ADDED，插入即置）。回滚只删
# 本次新增的那栈，原有规则绝不删；验证按有效状态：新增的删后须
# 不再 allowed（旧遮蔽规则还在也算回到原状态），原有的须仍 allowed。
_EXEC_SSH_IPT_V4_PRE=""; _EXEC_SSH_IPT_V6_PRE=""
_EXEC_SSH_IPT_V4_ADDED=""; _EXEC_SSH_IPT_V6_ADDED=""
_exec_iptables_rollback_new_port() { # port；0=IPv4和IPv6两边都回到原状态并验证
  local port="$1" ok=yes _st
  if [ "${_EXEC_SSH_IPT_V4_ADDED:-}" = "yes" ]; then
    iptables -D INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
    _st=$(_exec_iptables_state iptables "$port")
    [ "$_st" != "allowed" ] && [ "$_st" != "unknown" ] || ok=no
  elif [ "${_EXEC_SSH_IPT_V4_PRE:-}" = "yes" ]; then
    [ "$(_exec_iptables_state iptables "$port")" = "allowed" ] || ok=no
  elif [ "${_EXEC_SSH_IPT_V4_PRE:-}" = "restricted" ]; then
    [ "$(_exec_iptables_state iptables "$port")" = "restricted-only" ] || ok=no
  fi
  if [ "${_EXEC_SSH_IPT_V6_ADDED:-}" = "yes" ]; then
    if command -v ip6tables >/dev/null 2>&1; then
      ip6tables -D INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
      _st=$(_exec_iptables_state ip6tables "$port")
      [ "$_st" != "allowed" ] && [ "$_st" != "unknown" ] || ok=no
    else
      ok=no
    fi
  elif [ "${_EXEC_SSH_IPT_V6_PRE:-}" = "yes" ]; then
    [ "$(_exec_iptables_state ip6tables "$port")" = "allowed" ] || ok=no
  elif [ "${_EXEC_SSH_IPT_V6_PRE:-}" = "restricted" ]; then
    [ "$(_exec_iptables_state ip6tables "$port")" = "restricted-only" ] || ok=no
  fi
  [ "$ok" = "yes" ]
}
_exec_ssh_port_rollback() { # conf backup new_port ufw_added old_ports
  local conf="$1" backup="$2" new_port="$3" ufw_added="$4" old_ports="${5:-}"
  local fw_ok=yes
  _EXEC_ROLLBACK_VERIFIED="no"
  # 顺序铁律：先给恢复后端口加放行并验证，再删新端口放行；
  # 加/验失败或新连接证据不足，保留全部放行不删、不算恢复完成。
  if [ "$ufw_added" = "yes" ] && [ "${_EXEC_SSH_FW_TYPE:-ufw}" = "ufw" ]; then
    if ! _exec_ufw_ensure_ssh_allow "$old_ports"; then
      echo "严重警告：恢复后端口 $old_ports 的 UFW 放行加/验失败，保留新端口 $new_port 放行不删，避免锁死；不要关当前窗口，手动 ufw allow ${old_ports%%,*}/tcp 并核对 ALLOW 行。"
      _exec_hist "ssh-port" "rollback-retain" "旧端口放行加/验失败，保留 $new_port 放行"
      ufw_added="retain"; fw_ok=no
    elif [ "$(_exec_ssh_second_conn_evidence "$old_ports" any "$(_exec_target_user)" existing)" != "yes" ]; then
      echo "恢复后端口 $old_ports 放行已加并验证，但还没核对到新连接登录证据，保留新端口 $new_port 放行不删，恢复不算完成；另开终端用 $old_ports 登录成功后再清理 $new_port 放行。"
      _exec_hist "ssh-port" "rollback-retain" "新连接未验证，保留 $new_port 放行"
      ufw_added="retain"; fw_ok=no
    fi
  fi
  if [ "${_EXEC_SSH_FW_TYPE:-ufw}" = "iptables" ] \
     && { [ "$ufw_added" = "yes" ] || [ -n "${_EXEC_SSH_IPT_V4_PRE:-}${_EXEC_SSH_IPT_V6_PRE:-}" ]; }; then
    # IPv4和IPv6两边分别处理：只删本次新增，原有放行保留并验证还在
    if _exec_iptables_rollback_new_port "$new_port"; then
      _exec_hist "ssh-port" "iptables-delete" "$new_port/tcp 回滚IPv4和IPv6两边回到原状态并验证（v4新增=${_EXEC_SSH_IPT_V4_ADDED:-no} v6新增=${_EXEC_SSH_IPT_V6_ADDED:-no}）"
    else
      fw_ok=no
      echo "回滚未完全：iptables 新端口 $new_port IPv4和IPv6两边没回到原状态（本次新增的可能没删掉，或原有放行不见了）。手动核对 iptables -S INPUT 与 ip6tables -S INPUT 里 $new_port 的规则，只删本次新增的那条。"
      _exec_hist "ssh-port" "rollback-partial" "iptables IPv4和IPv6两边回滚未回到原状态 $new_port"
    fi
  elif [ "$ufw_added" = "yes" ]; then
    if [ "${_EXEC_SSH_FW_TYPE:-ufw}" = "nft" ]; then
      # shellcheck disable=SC2086 # 链清单是空格分隔三元组
      if _exec_nft_delete_ssh_rules "$new_port" "${_EXEC_SSH_NFT_MARKER:-}" ${_EXEC_SSH_NFT_CHAINS:-}; then
        _exec_hist "ssh-port" "nft-delete" "$new_port/tcp 回滚已撤销并验证"
      else
        fw_ok=no
        echo "回滚未完全：nft 新端口 $new_port 放行规则删不掉，请手动 nft list ruleset 找到 comment ${_EXEC_SSH_NFT_MARKER:-vpsdazi-ssh-$new_port} 删除。"
        _exec_hist "ssh-port" "rollback-partial" "nft 放行规则删除失败"
      fi
    else
      # 只删本次新增栈，原有栈保留并验证还在
      local _ufw_rb_ok=yes _rc
      if [ "${_EXEC_SSH_UFW_V4_ADDED:-}" = "yes" ]; then
        _exec_ufw_delete_allow_rules "$new_port" tcp v4only || _ufw_rb_ok=no
      elif [ "${_EXEC_SSH_UFW_V4_PRE:-}" = "yes" ]; then
        _exec_ufw_allow_in_anywhere "$new_port" tcp; _rc=$?; [ "$_rc" -eq 0 ] || _ufw_rb_ok=no
      fi
      if [ "${_EXEC_SSH_UFW_V6_ADDED:-}" = "yes" ]; then
        _exec_ufw_delete_allow_rules "$new_port" tcp v6only || _ufw_rb_ok=no
      elif [ "${_EXEC_SSH_UFW_V6_PRE:-}" = "yes" ]; then
        _exec_ufw_allow_in_anywhere "$new_port" tcp v6only; _rc=$?; [ "$_rc" -eq 0 ] || _ufw_rb_ok=no
      fi
      # 无栈记录的旧调用路径：IPv4和IPv6两边都删（兼容直接调用 rollback 的测试/旧状态）
      if [ -z "${_EXEC_SSH_UFW_V4_PRE:-}${_EXEC_SSH_UFW_V6_PRE:-}${_EXEC_SSH_UFW_V4_ADDED:-}${_EXEC_SSH_UFW_V6_ADDED:-}" ]; then
        _exec_ufw_delete_allow_rules "$new_port" || _ufw_rb_ok=no
      fi
      if [ "$_ufw_rb_ok" = "yes" ]; then
        _exec_hist "ssh-port" "ufw-delete" "$new_port/tcp 回滚只删本次新增栈并验证原有栈保留（v4原有=${_EXEC_SSH_UFW_V4_PRE:-na} v4新增=${_EXEC_SSH_UFW_V4_ADDED:-no} v6原有=${_EXEC_SSH_UFW_V6_PRE:-na} v6新增=${_EXEC_SSH_UFW_V6_ADDED:-no}）"
      else
        fw_ok=no
        echo "回滚未完全：UFW 新端口 $new_port IPv4和IPv6两边没回到原状态（本次新增的可能没删掉，或原有放行不见了/读不到）。手动核对 ufw status numbered 里 $new_port 两行，只删本次新增的那行。"
        _exec_hist "ssh-port" "rollback-partial" "ufw IPv4和IPv6两边回滚未回到原状态 $new_port"
      fi
    fi
  fi
  if [ "$(_exec_ssh_socket_mode)" = "yes" ]; then
    _exec_ssh_restore_verify "$conf" "$backup" "ssh-port" "$old_ports" restart "$(_exec_ssh_socket_listen_mode)"
  else
    _exec_ssh_restore_verify "$conf" "$backup" "ssh-port" "$old_ports" restart both
  fi
  # jail 双端口残留清理：双监听时 jail 同步过旧+新，回滚验证后
  # 同步回旧端口（真机回滚后 port 残留 30804,30814 不干净）；
  # jail 本来就是旧端口不无谓重启，非自管 jail 不动（sync rc2）。
  if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ]; then
    local _jail_file _jail_cur _jail_rc
    _jail_file=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
    if [ -f "$_jail_file" ] && grep -q '^# vpsdazi' "$_jail_file" 2>/dev/null; then
      _jail_cur=$(sed -n 's/^port[[:space:]]*=[[:space:]]*//p' "$_jail_file" | head -n1 | tr -d ' ')
      case ",$_jail_cur," in
        *",$new_port,"*)
          _exec_f2b_sync_jail_ports "$old_ports"; _jail_rc=$?
          if [ "$_jail_rc" -eq 0 ]; then
            _exec_hist "ssh-port" "f2b-jail-rollback" "jail port 已同步回 $old_ports 并验证"
          elif [ "$_jail_rc" -ne 2 ]; then
            fw_ok=no
            echo "回滚未完全：Fail2ban jail port 残留双端口（$_jail_cur）没同步回 $old_ports，手动核对 $_jail_file 的 port 行。"
            _exec_hist "ssh-port" "rollback-partial" "jail port 同步回 $old_ports 失败（原 $_jail_cur）"
          fi
          ;;
      esac
    fi
  fi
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

# ---------- 模块 6：SSH 端口（默认随机高位，可自选/保持，双监听） ----------
# 一条龙第 8 步只问一次：[1] 默认改到随机高位端口（避占用/常用），
# 也可自选（如 2718）、保持现状或跳过。随机避免所有人共用同一默认端口被批量扫描。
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
  _exec_print_notice "旧端口 $3 暂时保留；请保持 A 窗口打开。" 2
  _exec_print_dim "只有新端口 $4 的登录已验证且恢复保护结束后，才能清理旧入口。不要现在手动删规则或重启 SSH。" 2
  _exec_print_dim '若迁移未确认，等待原配置恢复并重新检测；必要时使用已有救援控制台。' 2
}


# ssh.socket 原端点保留：改端口只换端口号、不扩大监听范围。
# 原来只听特定 IP 就新端口也只听该 IP；原单 [::] 端点原样保留不展开（展开会扩大监听面）；
# ipv6.disable 时不写 [::]。端点读不到/解析不了 fail-closed，
# 绝不猜通配地址扩大暴露面。自有 drop-in 用 zz-vpsdazi.conf
# （排序晚于用户 override.conf），不覆盖用户 override。
_EXEC_SSH_OLD_CLOSED=""; _EXEC_SSH_OLD_CLOSE_UNVERIFIED=""
_EXEC_SSH_SOCKET_ENDPOINTS=""
_EXEC_SSH_SOCKET_NEW_ADDRS=""
_exec_ssh_socket_parse_endpoints() { # unit old_ports [new_port]
  local unit="$1" old_ports="$2" new_port="${3:-}" out ep proto port addr
  local endpoints="" new_addrs="" union="" p
  out=$(systemctl show -p Listen --value "$unit" 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  while read -r ep proto _rest; do
    [ -n "$ep" ] || continue
    case "$proto" in ''|'(Stream)') ;; *) return 1 ;; esac
    port="${ep##*:}"; addr="${ep%:*}"
    case "$port" in ''|*[!0-9]*) return 1 ;; esac
    case ",$old_ports,$new_port," in *",$port,"*) ;; *) return 1 ;; esac
    if ! printf '%s' "$addr" | grep -Eq '^(0\.0\.0\.0|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|\[[0-9A-Fa-f:.%]+\])$'; then
      return 1
    fi
    case " $endpoints " in *" $port|$addr "*) ;; *) endpoints="${endpoints:+$endpoints }$port|$addr" ;; esac
  done <<EOF
$out
EOF
  [ -n "$endpoints" ] || return 1
  # 每个旧端口都必须有端点证据，缺一说明读到的不是完整监听面
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a _olds=($old_ports)
  IFS="$old_ifs"
  for p in "${_olds[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    case " $endpoints " in *" $p|"*) ;; *) return 1 ;; esac
  done
  # 新端口端点：已在监听面里（关旧阶段）用它自己的；否则用旧端点并集
  local _e _ep_port _ep_addr
  for _e in $endpoints; do
    _ep_port="${_e%%|*}"; _ep_addr="${_e#*|}"
    case " $union " in *" $_ep_addr "*) ;; *) union="${union:+$union }$_ep_addr" ;; esac
    if [ -n "$new_port" ] && [ "$_ep_port" = "$new_port" ]; then
      case " $new_addrs " in *" $_ep_addr "*) ;; *) new_addrs="${new_addrs:+$new_addrs }$_ep_addr" ;; esac
    fi
  done
  [ -n "$new_addrs" ] || new_addrs="$union"
  if _exec_ipv6_disabled; then
    case " $union " in *' ['*) return 1 ;; esac
  fi
  # 原单 [::] 端点原样保留：BindIPv6Only 下它可能只听 IPv6，
  # 展开成 0.0.0.0+[::] 会扩大监听面，绝不展开（D4）。
  _EXEC_SSH_SOCKET_ENDPOINTS="$endpoints"
  _EXEC_SSH_SOCKET_NEW_ADDRS="$new_addrs"
  return 0
}
# 某端口在已解析端点里的地址清单（空格分隔）
_exec_ssh_socket_addrs_for() { # port
  local _e out=""
  for _e in $_EXEC_SSH_SOCKET_ENDPOINTS; do
    if [ "${_e%%|*}" = "$1" ]; then out="${out:+$out }${_e#*|}"; fi
  done
  printf '%s' "$out"
}
# 生成 socket drop-in 内容：dual=旧端口各自原端点+新端口同端点；
# newonly=只新端口。ListenStream= 空行先清掉继承的监听清单。
_exec_ssh_socket_content() { # dual|newonly old_ports new_port
  local mode="$1" old_ports="$2" new_port="$3" content p addr addrs
  if [ "$mode" = "dual" ]; then
    content="# vpsdazi：ssh.socket 双监听防失联（保留原监听地址，旧端口保留；新终端验证新端口后自动关旧）"$'\n'"[Socket]"$'\n'"ListenStream="$'\n'
    local old_ifs="${IFS-$' \t\n'}"; IFS=','
    # shellcheck disable=SC2206
    local -a _olds=($old_ports)
    IFS="$old_ifs"
    for p in "${_olds[@]}"; do
      p=$(printf '%s' "$p" | tr -d ' ')
      addrs=$(_exec_ssh_socket_addrs_for "$p")
      for addr in $addrs; do content="${content}ListenStream=$addr:$p"$'\n'; done
    done
  else
    content="# vpsdazi：ssh.socket 只监听新端口（保留原监听地址，旧端口已关闭）"$'\n'"[Socket]"$'\n'"ListenStream="$'\n'
  fi
  for addr in $_EXEC_SSH_SOCKET_NEW_ADDRS; do
    content="${content}ListenStream=$addr:$new_port"$'\n'
  done
  printf '%s' "$content"
}
# socket 生效核验：drop-in 文件含期望行且 systemctl show Listen
# 实际含期望端点；dual 还须旧端点在，newonly 还须旧端口不在。
_exec_ssh_socket_verify() { # conf unit dual|newonly old_ports new_port
  local conf="$1" unit="$2" mode="$3" old_ports="$4" new_port="$5" p addr addrs lo
  lo=$(systemctl show -p Listen --value "$unit" 2>/dev/null)
  [ -n "$lo" ] || return 1
  for addr in $_EXEC_SSH_SOCKET_NEW_ADDRS; do
    grep -qFx "ListenStream=$addr:$new_port" "$conf" 2>/dev/null || return 1
    # 整字段比对：0.0.0.0:2222 不能冒充 0.0.0.0:222（子串假通过）
    printf '%s\n' "$lo" | awk -v ep="$addr:$new_port" '$1==ep {found=1} END{exit(found?0:1)}' || return 1
  done
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a _olds=($old_ports)
  IFS="$old_ifs"
  for p in "${_olds[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" || continue
    if [ "$mode" = "dual" ]; then
      addrs=$(_exec_ssh_socket_addrs_for "$p")
      for addr in $addrs; do
        grep -qFx "ListenStream=$addr:$p" "$conf" 2>/dev/null || return 1
        printf '%s\n' "$lo" | awk -v ep="$addr:$p" '$1==ep {found=1} END{exit(found?0:1)}' || return 1
      done
    else
      if grep -Eq "^ListenStream=.*:$p\$" "$conf" 2>/dev/null; then return 1; fi
      if printf '%s\n' "$lo" | awk -v suf=":$p" 'substr($1, length($1)-length(suf)+1)==suf {found=1} END{exit(found?0:1)}'; then return 1; fi
    fi
  done
  return 0
}
# 新端口监听核验模式：双通配才 both（分族验），特定端点 any
_exec_ssh_socket_listen_mode() {
  case " $_EXEC_SSH_SOCKET_NEW_ADDRS " in
    *' 0.0.0.0 '*)
      case " $_EXEC_SSH_SOCKET_NEW_ADDRS " in *' [::] '*) echo both; return 0 ;; esac ;;
  esac
  echo any
}

# 安全收尾：双监听新连接已验证后自动关旧端口（只验这一次）。
# 同一安全网事务：改端口时挂的安全网不取消，关旧+本机复检全过
# 才取消，中间无保护空档；关旧失败还原双监听并验证。
# 历史 ssh-port-close 遗留状态的恢复兼容保留在安全网层。
_exec_ssh_close_old_offer() { # conf socket_mode old_ports new_port
  local conf="$1" socket_mode="$2" old_ports="$3" new_port="$4"
  local backup="" content="" p rc_new rc_old apply_ok eff_ok
  local old_ifs="${IFS-$' \t\n'}"
  IFS=','
  # shellcheck disable=SC2206
  local -a olds=($old_ports)
  IFS="$old_ifs"
  if [ "$_EXEC_SSH_SECOND_CONN" != "yes" ]; then
    echo "新端口 $new_port 还没验证能登录，旧端口 $old_ports 先保留双监听，不关旧入口。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  local _dl _now
  _dl=$(sed -n 's/^deadline_epoch=//p' "$(_exec_ssh_state_file ssh-port)" 2>/dev/null | head -n1)
  _now=$(date +%s)
  case "$_dl" in ''|*[!0-9]*) _dl="" ;; esac
  if [ -z "$_dl" ]; then
    _EXEC_CHAIN_EXTRA_MISSING="旧端口未关闭（安全网 deadline 无法确认）"
    echo "安全网 deadline 无法确认（状态文件缺失或损坏），不关闭旧端口以免与自动恢复冲突。双监听保留，确认安全网状态后重跑这步。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  if [ $((_dl - _now)) -lt 120 ] || ! _exec_safety_still_armed "$(_exec_ssh_state_file ssh-port)" 120; then
    _EXEC_CHAIN_EXTRA_MISSING="旧端口未关闭（安全网剩余时间不足或 timer 未确认仍在）"
    echo "安全网剩余时间不足 2 分钟或 timer 未确认仍挂着，不关闭旧端口以免与自动恢复冲突。双监听保留，确认安全网状态后重跑这步。"
    return 0
  fi
  if ! _exec_is_tty; then
    echo "旧端口 $old_ports 先保留双监听：非交互不关旧端口。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  # 关旧前复查来源限定继承（双监听期间规则可能被改）：旧受限、
  # 新无等效受限时保留双监听，不关旧把入口扩大成全网开放。
  if ! _exec_ssh_restriction_inherit_check "$old_ports" "$new_port"; then
    _EXEC_CHAIN_EXTRA_MISSING="旧端口未关闭（来源限定继承未确认）"
    echo "为安全先停下：$_EXEC_RESTRICTION_DETAIL。现在关旧端口会扩大入口开放范围，先保留双监听。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  # 关旧前查落盘未加载规则（全部防火墙类型）：重启会加载的落盘
  # 规则拦新端口时保留双监听，防关旧后重启失联。
  if [ "$(_exec_fw_persisted_new_port_state "$new_port")" != "confirmed" ]; then
    _EXEC_CHAIN_EXTRA_MISSING="旧端口未关闭（落盘规则未确认新端口放行）"
    echo "为安全先停下：$_EXEC_PERSISTED_DETAIL。现在关旧端口，重启加载落盘规则后可能失联，先保留双监听。手动把新端口放行写进落盘规则并核对持久化服务已启用，确认后重跑再关旧。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  # iptables/nft 运行时放行持久化未确认：重启后新端口放行可能失效，
  # 禁关旧端口，保持双监听并给手动持久化指引
  case "${_EXEC_SSH_FW_TYPE:-ufw}" in
    iptables|nft)
      if [ "${_EXEC_SSH_FW_PERSIST:-}" != "confirmed" ]; then
        local _persist_need=both
        if [ "$_EXEC_SSH_FW_TYPE" = "iptables" ]; then
          # 只认 PRE yes/no 的族需要落盘核对；na=该族无拦截，
          # 不要求落盘文件（否则只有 v4 拦截时误判未持久化）
          _persist_need=""
          case "${_EXEC_SSH_IPT_V4_PRE:-}" in yes|no) _persist_need="v4" ;; esac
          case "${_EXEC_SSH_IPT_V6_PRE:-}" in
            yes|no) if [ "$_persist_need" = "v4" ]; then _persist_need="both"; else _persist_need="v6"; fi ;;
          esac
          [ -n "$_persist_need" ] || _persist_need="both"
        fi
        _EXEC_SSH_FW_PERSIST=$(_exec_fw_persistence_check "$_EXEC_SSH_FW_TYPE" "$new_port" "$_persist_need")
      fi
      if [ "$_EXEC_SSH_FW_PERSIST" != "confirmed" ]; then
        echo "为安全先停下：新端口 $new_port 的 ${_EXEC_SSH_FW_TYPE} 放行是运行时规则，持久化未确认，重启后可能失效；现在关旧端口有失联风险，先保留双监听。"
        if [ "$_EXEC_SSH_FW_TYPE" = "iptables" ]; then
          echo "手动持久化：装 iptables-persistent 后执行 netfilter-persistent save，并核对需要的每一族落盘文件（/etc/iptables/rules.v4 与 rules.v6）里都有 $new_port 的无限制 ACCEPT、且 netfilter-persistent 已启用；确认后重跑再关旧。"
        else
          echo "手动持久化：把含 $new_port 放行的规则写进 /etc/nftables.conf 并 systemctl enable nftables，核对重启后仍生效；确认后重跑再关旧。"
        fi
        _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
        return 0
      fi
      ;;
  esac
  _exec_print_success "新端口 $new_port 登录已验证，现在自动关闭旧端口 $old_ports（不用再验一次）。" 2
  _exec_cloud_web_ssh_warn_print "$new_port"
  if ! _exec_backup_or_stop "$conf" "ssh-port-close"; then
    echo "双监听配置备份失败，已停止关旧端口：双监听保持不变，安全网保留。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  backup="$_EXEC_BACKUP_RESULT"
  if [ "$socket_mode" = "yes" ]; then
    if [ -z "${_EXEC_SSH_SOCKET_NEW_ADDRS:-}" ] && ! _exec_ssh_socket_parse_endpoints "${_EXEC_SSH_SOCKET_UNIT:-ssh.socket}" "$old_ports" "$new_port"; then
      _EXEC_CHAIN_EXTRA_MISSING="旧端口未关闭（socket 原端点无法解析）"
      echo "ssh.socket 原监听端点无法解析，不猜通配地址关旧端口。双监听保留，手动核对 systemctl show -p Listen ssh.socket 后重跑。"
      _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
      return 0
    fi
    content=$(_exec_ssh_socket_content newonly "$old_ports" "$new_port")
  else
    content="# vpsdazi：SSH 只监听新端口（旧端口已关闭）
Port $new_port
"
  fi
  # 写配置前最后一刻复查安全网：早期检查后到现在（来源限定/落盘/
  # 备份/socket 解析）可能已触发或剩余不足，此时写关旧会与自动
  # 恢复竞态，停手保留双监听。
  if _exec_safety_fired_or_low "$(_exec_ssh_state_file ssh-port)" 120; then
    _EXEC_CHAIN_EXTRA_MISSING="旧端口未关闭（写配置前复查安全网已触发或剩余不足）"
    echo "写关旧配置前复查发现安全网已触发或剩余时间不足，不关闭旧端口以免与自动恢复冲突。双监听保留，确认安全网状态后重跑这步。"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  apply_ok=yes; eff_ok=yes
  _exec_write_file "$conf" "ssh-port-close" 644 "$content" || apply_ok=no
  if [ "$apply_ok" = "yes" ] && ! _exec_sshd_syntax_ok; then apply_ok=no; fi
  if [ "$apply_ok" = "yes" ]; then
    _EXEC_SSH_SYNTAX_OK="yes"
    _exec_ssh_restart_apply || apply_ok=no
  fi
  if [ "$apply_ok" = "yes" ]; then
    if [ "$socket_mode" = "yes" ]; then
      _exec_ssh_socket_verify "$conf" "${_EXEC_SSH_SOCKET_UNIT:-ssh.socket}" newonly "$old_ports" "$new_port" || eff_ok=no
    else
      local _t; _t=$(sshd -T 2>/dev/null)
      printf '%s\n' "$_t" | grep -q "^port $new_port\$" || eff_ok=no
      for p in "${olds[@]}"; do
        p=$(printf '%s' "$p" | tr -d ' ')
        _exec_is_number "$p" && printf '%s\n' "$_t" | grep -q "^port $p\$" && eff_ok=no
      done
      if [ "$eff_ok" != "yes" ] && [ "$(_d D_SSH_MATCH unknown)" != "no" ]; then
        echo "提示：SSH 配置有 Match 块或证据不完整，实际配置不作关旧端口的唯一依据，只靠实际监听核对新旧端口。"
        eff_ok="match-unverifiable"
      fi
    fi
  fi
  if [ "$socket_mode" = "yes" ]; then
    _exec_ssh_listen_check "$new_port" "$(_exec_ssh_socket_listen_mode)"; rc_new=$?
  else
    _exec_ssh_listen_check "$new_port" both; rc_new=$?
  fi
  _exec_ssh_listen_check "$old_ports" absent; rc_old=$?
  if [ "$apply_ok" != "yes" ] || [ "$eff_ok" = "no" ] || [ "$rc_new" -eq 2 ] || [ "$rc_old" -eq 2 ]; then
    echo "关旧端口本机复检没过（新端口监听/旧端口关闭没核对齐），正在还原双监听，旧端口 $old_ports 恢复可用。"
    if [ "$eff_ok" = "no" ] && [ "$socket_mode" != "yes" ]; then
      echo "常见原因：主配置或其他 drop-in 里还写着 Port $old_ports，只改搭子片段关不掉。"
    fi
    if [ "$socket_mode" = "yes" ]; then
      _exec_ssh_restore_verify "$conf" "$backup" "ssh-port-close" "${old_ports},${new_port}" restart "$(_exec_ssh_socket_listen_mode)"
    else
      _exec_ssh_restore_verify "$conf" "$backup" "ssh-port-close" "${old_ports},${new_port}" restart both
    fi
    if [ "${_EXEC_ROLLBACK_VERIFIED:-}" = "yes" ]; then
      _EXEC_SSH_LISTEN_OK="yes"
      echo "双监听已还原并验证（新旧端口都真在听），旧端口 $old_ports 与新端口 $new_port 都保留。"
      # 入口已由新连接验证、双监听已还原验证：可取消原安全网
      _exec_ssh_safety_net_cancel "ssh-port" || true
    else
      _EXEC_SSH_TIMER_CANCELLED="no"
      echo "双监听还原未完全确认，安全网保留：10 分钟后自动恢复原配置，不要关这个窗口。"
    fi
    _exec_hist "ssh-port-close" "rollback" "关旧端口 $old_ports 复检没过，还原双监听"
    _exec_ssh_old_port_guidance "$conf" "$socket_mode" "$old_ports" "$new_port"
    return 0
  fi
  if [ "$eff_ok" = "match-unverifiable" ]; then _EXEC_SSH_EFFECTIVE_OK="unknown"; else _EXEC_SSH_EFFECTIVE_OK="yes"; fi
  if [ "$rc_new" -eq 0 ] && [ "$rc_old" -eq 0 ]; then
    _EXEC_SSH_LISTEN_OK="yes"
    echo "本机复检通过：新端口 $new_port 在听，旧端口 $old_ports 已关闭。"
  else
    _EXEC_SSH_LISTEN_OK="unknown"
    _EXEC_SSH_OLD_CLOSE_UNVERIFIED="yes"
    _EXEC_CHAIN_EXTRA_MISSING="${_EXEC_CHAIN_EXTRA_MISSING:+$_EXEC_CHAIN_EXTRA_MISSING、}关旧后监听无法确认（旧端口是否已关未确认）"
    echo "无法完全确认实际监听（读不到）：关旧配置已写入，但旧端口是否真已关闭、新端口是否真在听都没确认，这一项标未确认，安全网保留，不冒充已验证、也不说双监听保留。"
    _exec_hist "ssh-port-close" "unverified" "关旧后监听读不到，安全网保留"
    return 0
  fi
  # 本机复检全过才取消原安全网（同一事务收口）
  if ! _exec_ssh_safety_net_cancel "ssh-port"; then
    _EXEC_SSH_OLD_CLOSE_UNVERIFIED="yes"
    _EXEC_CHAIN_EXTRA_MISSING="${_EXEC_CHAIN_EXTRA_MISSING:+$_EXEC_CHAIN_EXTRA_MISSING、}旧端口已关但取消安全网未确认"
    echo "旧端口已关且本机复检通过，但取消安全网未确认：10 分钟后可能自动恢复原配置，不要关这个窗口，先确认新端口能登录。"
    return 0
  fi
  _EXEC_SSH_OLD_CLOSED="yes"
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_SSH_PORTS="$new_port"
  if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then
    echo "已关闭旧 SSH 监听；原有防火墙规则保留，避免误删共享业务规则。"
  fi
  echo "旧 SSH 监听 $old_ports 已关闭，只留新端口 $new_port。若有外部防火墙，确认不再需要旧端口后再清理规则；防爆破由第 9 步核对。"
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
_exec_ssh_port_early_cleanup() { # new_port kind ufw_preexisting(yes=IPv4和IPv6两边原有)
  local new_port="$1" kind="$2" pre="${3:-no}" still=no
  case "$kind" in
    ufw)
      if [ -n "${_EXEC_SSH_UFW_V4_PRE:-}${_EXEC_SSH_UFW_V6_PRE:-}" ]; then
        # 只删非原有栈（本次可能新增的），原有栈绝不误删
        if [ "${_EXEC_SSH_UFW_V4_PRE:-}" = "no" ]; then
          _exec_ufw_delete_allow_rules "$new_port" tcp v4only || still=yes
        fi
        if [ "${_EXEC_SSH_UFW_V6_PRE:-}" = "no" ]; then
          _exec_ufw_delete_allow_rules "$new_port" tcp v6only || still=yes
        fi
      elif [ "$pre" != "yes" ]; then
        _exec_ufw_delete_allow_rules "$new_port" || still=yes
      fi ;;
    iptables)
      _exec_iptables_rollback_new_port "$new_port" || still=yes ;;
    nft)
      # shellcheck disable=SC2086
      _exec_nft_delete_ssh_rules "$new_port" "${_EXEC_SSH_NFT_MARKER:-}" ${_EXEC_SSH_NFT_CHAINS:-} || still=yes
      nft list ruleset 2>/dev/null | grep -Fq "\"${_EXEC_SSH_NFT_MARKER:-vpsdazi-ssh-$new_port}\"" && still=yes ;;
  esac
  if [ "$still" = "yes" ]; then
    _EXEC_STEP_FAIL_CLASS="partial"
    echo "本次为端口 $new_port 新增的 $kind 放行规则没删掉（复查仍在），已标 partial；SSH 配置未改，请手动删除该规则。" >&2
  else
    _EXEC_STEP_FAIL_CLASS="restored"
    if [ -n "${_EXEC_UFW_DELETE_RETAINED:-}" ]; then
      echo "已清理本次为端口 $new_port 新增的 exact 放行规则并复查；原有非 exact 保留规则仍在（$_EXEC_UFW_DELETE_RETAINED），回到原状态。"
    else
      echo "已清理本次为端口 $new_port 新增的放行规则并复查不存在。"
    fi
  fi
  if [ "$still" = "yes" ]; then
    echo "清理未完成，安全网保留兜底，状态文件不删；敲 vpsdazi doctor 查看。" >&2
  elif ! _exec_ssh_safety_net_cancel "ssh-port"; then
    echo "安全网取消未验证，状态文件保留（不强删），10 分钟后自动恢复或敲 vpsdazi doctor 查看。" >&2
  fi
}
# Fail2ban jail 端口同步并验生效：写文件不算数——回读 port 行、
# 重启后服务 active、且进程生效端口（逐 action 查）与期望恰好一致，
# 才算同步成功；任一对不上返回 1，调用方明说未确认不冒充生效。
_exec_f2b_sync_jail_ports() { # ports_csv；0 已验证 1 未确认 2 无 jail/非自管
  local ports="$1" jail content eff want orig was_active_state was_enabled
  jail=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  [ -f "$jail" ] || return 2
  # D7：只改自管 jail（归属标记），别人的 jail 不动
  grep -q '^# vpsdazi' "$jail" 2>/dev/null || return 2
  orig=$(cat "$jail" 2>/dev/null) || return 1
  was_active_state=$(_exec_service_active_state fail2ban)
  was_enabled=$(_exec_f2b_enabled_snapshot_state)
  if grep -q '^port = ' "$jail" 2>/dev/null; then
    content=$(sed "s/^port = .*/port = $ports/" "$jail" 2>/dev/null) || return 1
  else
    content="${orig}"$'\n'"port = $ports"
  fi
  [ -n "$content" ] || return 1
  # 失败统一恢复：原配置 + 原服务双维状态，恢复也失败明说
  _f2b_sync_restore() {
    _exec_write_file "$jail" "ssh-port" 644 "$orig" >/dev/null 2>&1 \
      && _exec_f2b_restore_service "$was_active_state" "$was_enabled" "$([ "$was_active_state" = "yes" ] && echo yes)" >/dev/null 2>&1
  }
  if ! _exec_write_file "$jail" "ssh-port" 644 "$content" || ! grep -qFx "port = $ports" "$jail" 2>/dev/null; then
    _f2b_sync_restore || echo "警告：Fail2ban jail 端口同步失败且原配置/服务状态恢复未确认，请手动核对 $jail 与 fail2ban 服务。" >&2
    return 1
  fi
  # 预检：配置语法不过不重启，恢复原样
  if command -v fail2ban-client >/dev/null 2>&1 && ! fail2ban-client -t >/dev/null 2>&1; then
    _f2b_sync_restore || echo "警告：Fail2ban 配置预检失败且原配置/服务状态恢复未确认，请手动核对 $jail 与 fail2ban 服务。" >&2
    return 1
  fi
  # D7：原服务已停时成功路径不拉起——只验文件回读+语法预检+
  # 仍确证已停，端口同步落盘即成功，下次启动自然加载新端口。
  # 原状态 unknown 不猜：恢复原样返回未确认，绝不 restart 试探。
  case "$was_active_state" in
    no)
      if ! command -v fail2ban-client >/dev/null 2>&1; then
        _f2b_sync_restore || echo "警告：Fail2ban 客户端缺失无法预检且原配置/服务状态恢复未确认，请手动核对 $jail。" >&2
        return 1
      fi
      if [ "$(_exec_service_active_state fail2ban)" != "no" ]; then
        _f2b_sync_restore || echo "警告：Fail2ban 原已停但同步后状态变化且恢复未确认，请手动核对 fail2ban 服务。" >&2
        return 1
      fi
      return 0 ;;
    yes) ;;
    *)
      _f2b_sync_restore || echo "警告：Fail2ban 原运行状态无法确认且原配置/服务状态恢复未确认，请手动核对 $jail 与 fail2ban 服务。" >&2
      return 1 ;;
  esac
  if ! systemctl restart fail2ban >/dev/null 2>&1; then
    _f2b_sync_restore || echo "警告：Fail2ban 重启失败且原配置/服务状态恢复未确认，请手动核对 $jail 与 fail2ban 服务。" >&2
    return 1
  fi
  command -v fail2ban-client >/dev/null 2>&1 || { _f2b_sync_restore; return 1; }
  want=$(printf '%s' "$ports" | tr ',' '\n' | sort -un | paste -sd, -)
  # restart 返回时服务已 active，但 fail2ban.sock 尚未就绪，
  # 立即查询必失败（Ubuntu 24.04 真机复现：首查 socket 不存在、
  # 约 1 秒后正常）。轮询等生效端口对上，超时才判未确认。
  local _try=0
  while [ "$_try" -lt 15 ]; do
    _try=$((_try + 1))
    if [ "$(systemctl is-active fail2ban 2>/dev/null | head -n1)" = "active" ]; then
      eff=$(_exec_f2b_effective_ports)
      [ -n "$eff" ] && [ "$eff" = "$want" ] && return 0
    fi
    [ "$_try" -lt 15 ] && sleep 1
  done
  _f2b_sync_restore || echo "警告：Fail2ban jail 端口同步未验证且原配置/服务状态恢复未确认，请手动核对 $jail 与 fail2ban 服务。" >&2
  return 1
}

step_ssh_port() {
  local old_ports new_port conf content backup p listen_rc ufw_added=no fw_active=no socket_mode=no
  new_port="${1:-${_EXEC_SSH_NEW_PORT:-}}"
  _EXEC_SSH_SOCKET_UNIT=""; _EXEC_SSH_FW_TYPE=ufw; _EXEC_SSH_NFT_CHAINS=""; _EXEC_SSH_FW_PERSIST=""
  _EXEC_SSH_OLD_CLOSED=""; _EXEC_SSH_OLD_CLOSE_UNVERIFIED=""; _EXEC_SSH_SOCKET_ENDPOINTS=""; _EXEC_SSH_SOCKET_NEW_ADDRS=""; _EXEC_SSH_NFT_MARKER=""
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
    # 单独调用时与一条龙第 8 步同一问：已是非 22 端口 [1] 保持现状
    # 不重复改；还在 22 时 [1] 改随机高位（显示具体号）[2] 自选
    # [3] 跳过这步。EOF 一律跳过不改；直接输端口号/y 仍接受。
    local _port_done=yes
    case ",$old_ports," in *,22,*) _port_done=no ;; esac
    while true; do
      echo "  当前 SSH 端口 $old_ports，怎么改？"
      if [ "$_port_done" = "yes" ]; then
        _exec_print_option 1 "保持现状（已是非 22 端口，不重复改）（推荐，回车选它）" recommended
        if [ -n "$pick_port" ]; then
          _exec_print_option 2 "改到随机高位端口 $pick_port"
          _exec_print_option 3 "自选端口（下一步输入端口号，如 2718）"
          _exec_prompt '  请选择 [1-3]（回车默认 1）：'
        else
          # 随机生成失败编号连续：自选是 [2]，不留 [2] 空号
          _exec_print_option 2 "自选端口（下一步输入端口号，如 2718）"
          _exec_prompt '  请选择 [1-2]（回车默认 1）：'
        fi
      else
        if [ -n "$pick_port" ]; then
          _exec_print_option 1 "改到随机高位端口 $pick_port（推荐，回车选它）" recommended
          _exec_print_option 2 "自选端口（下一步输入端口号，如 2718）"
          _exec_print_option 3 "跳过这步，不设置"
          _exec_prompt '  请选择 [1-3]（回车默认 1）：'
        else
          _exec_print_option 1 "自选端口（下一步输入端口号，如 2718）（推荐，回车选它）" recommended
          _exec_print_option 2 "跳过这步，不设置"
          _exec_prompt '  请选择 [1-2]（回车默认 1）：'
        fi
      fi
      if ! _exec_read_line; then new_port="n"; break; fi
      new_port="$_EXEC_READ_ANS"
      if [ "$_port_done" = "yes" ]; then
        case "$new_port" in
          ''|1|n|N|no|NO) new_port="n"; break ;;
          2)
            if [ -n "$pick_port" ]; then new_port="$pick_port"; echo "已选随机新端口：$new_port"; break; fi
            _exec_prompt '  输入自选端口号（1024-65535，改回标准端口输 22）：'
            if ! _exec_read_line; then new_port="n"; break; fi
            new_port="$_EXEC_READ_ANS"
            [ -n "$new_port" ] || { new_port="n"; break; } ;;
          y|Y|yes|YES)
            if [ -n "$pick_port" ]; then new_port="$pick_port"; echo "已选随机新端口：$new_port"; break;
            else echo "随机端口生成失败，选 [2] 自选，或回车保持。"; continue; fi ;;
          3)
            if [ -z "$pick_port" ]; then echo "没有 [3] 这个选项：输入 1-2，或回车保持。"; continue; fi
            _exec_prompt '  输入自选端口号（1024-65535，改回标准端口输 22）：'
            if ! _exec_read_line; then new_port="n"; break; fi
            new_port="$_EXEC_READ_ANS"
            [ -n "$new_port" ] || { new_port="n"; break; } ;;
        esac
      elif [ -n "$pick_port" ]; then
        case "$new_port" in
          ''|1|y|Y|yes|YES) new_port="$pick_port"; echo "已选随机新端口：$new_port"; break ;;
          3|n|N|no|NO) new_port="n"; break ;;
          2)
            _exec_prompt '  输入自选端口号（1024-65535，改回标准端口输 22）：'
            if ! _exec_read_line; then new_port="n"; break; fi
            new_port="$_EXEC_READ_ANS"
            [ -n "$new_port" ] || { new_port="n"; break; } ;;
        esac
      else
        case "$new_port" in
          ''|1)
            _exec_prompt '  输入自选端口号（1024-65535，改回标准端口输 22）：'
            if ! _exec_read_line; then new_port="n"; break; fi
            new_port="$_EXEC_READ_ANS"
            [ -n "$new_port" ] || { new_port="n"; break; } ;;
          2|n|N|no|NO) new_port="n"; break ;;
        esac
      fi
      if ! _exec_ssh_new_port_valid "$new_port"; then
        echo "「$new_port」不是合法端口：要 1024-65535 的数字（改回标准端口可输 22）。重新输入，或选跳过。"
        continue
      fi
      case ",$old_ports," in
        *",$new_port,"*) echo "$new_port 就是当前端口，不用改。换一个，或选跳过。"; continue ;;
      esac
      case ",$(_d D_LISTENERS_TCP unknown)," in
        *",$new_port,"*) echo "端口 $new_port 已被其他程序占用。换一个，或选跳过。"; continue ;;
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
    _exec_prompt "$(printf '映射层已放行 %s 吗？输入 y 继续，回车取消不改：' "$new_port")"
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
    local _ipv6_note; _ipv6_note=$(_exec_ufw_ipv6_preview_text "$old_ports")
    [ -n "$_ipv6_note" ] && echo "$_ipv6_note"
    _exec_cloud_guide_print "$new_port"
    case ",$old_ports," in
      *,22,*) [ "$new_port" != "22" ] && _exec_cloud_web_ssh_warn_print "$new_port" ;;
    esac
    _exec_prompt "$(printf '如有云安全组、外部防火墙或端口映射，请允许 TCP %s。输入 y 继续受保护的测试，回车保持原设置：' "$new_port")"
    local cloud_ok=""; IFS= read -r cloud_ok || cloud_ok=""
    case "$cloud_ok" in
      y|Y|yes|YES) _EXEC_CLOUD_SSH_CONFIRMED_PORT="$new_port" ;;
      *) _EXEC_STEP_STATE="skipped"; _exec_detail "用户暂不测试新端口 $new_port，未切换，SSH 保持 $old_ports"; return 2 ;;
    esac
  fi
  echo "旧端口 $old_ports 先保留双监听，不要关当前窗口；新连接验证 $new_port 能登录后，自动关闭旧端口；10 分钟安全网会自动恢复。"
  if [ "$(_d D_FW unknown)" = "ufw-active" ] || { command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; }; then
    fw_active=yes
  fi
  if [ "$fw_active" = "yes" ]; then
    local _ipv6_rc=0
    _exec_ufw_ipv6_enable_active "$old_ports" || _ipv6_rc=$?
    if [ "$_ipv6_rc" -ne 0 ]; then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "IPV6 自动打开未完成（${_EXEC_UFW_IPV6_ENABLE_DETAIL:-原因见上}），已停止改端口，SSH 配置未改"
      return 2
    fi
  fi
  # 新端口继承旧端口来源限制：旧受限、新无等效受限时停手，
  # 绝不自动补 anywhere 把来源限定扩大成全网开放。
  if ! _exec_ssh_restriction_inherit_check "$old_ports" "$new_port"; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "$_EXEC_RESTRICTION_DETAIL。已停止改端口，SSH 配置未改"
    return 2
  fi
  if [ "$socket_mode" = "yes" ]; then
    conf=$(sysroot_path "/etc/systemd/system/${_EXEC_SSH_SOCKET_UNIT}.d/zz-vpsdazi.conf")
  else
    conf=$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi-port.conf)
  fi
  if [ "$socket_mode" != "yes" ] && ! _exec_sshd_include_ok; then _exec_sshd_include_blocked; return 2; fi
  if [ "$socket_mode" = "yes" ] && ! _exec_ssh_socket_parse_endpoints "$_EXEC_SSH_SOCKET_UNIT" "$old_ports" "$new_port"; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "ssh.socket 原监听端点读不到或无法解析（systemctl show -p Listen $_EXEC_SSH_SOCKET_UNIT），不猜通配地址扩大监听范围，已停止没有修改。手动核对原端点后重跑"
    return 2
  fi
  _exec_ssh_snapshot_peers "${old_ports},${new_port}"
  local pre_backup="none" fw_undo_pre="" ufw_preexisting=no ufw_need_v6=no
  _EXEC_SSH_UFW_V4_PRE=""; _EXEC_SSH_UFW_V6_PRE=""; _EXEC_SSH_UFW_V4_ADDED=""; _EXEC_SSH_UFW_V6_ADDED=""
  if ! _exec_backup_or_stop "$conf" "ssh-port"; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "旧 SSH 配置备份失败，已停止：没有修改配置，也没有注册恢复任务"
    return 2
  fi
  pre_backup="$_EXEC_BACKUP_RESULT"
  # 原有同端口放行IPv4和IPv6两边分别记录：不是本次新增的栈回退时绝不能删；
  # 读不到（2）/被 DENY 遮蔽（3）不猜、不改端口，先拦截。
  if [ "$fw_active" = "yes" ]; then
    local _pre_rc
    # 端口迁移是落盘类：sysctl 禁用不跳 v6，只认内核缺失；
    # 已有 v6 规则（DENY/受限/放行/读不到）恒查不跳。
    ufw_need_v6=$(_exec_ufw_need_v6_saved)
    if [ "$ufw_need_v6" != "yes" ]; then
      case "$(_exec_ufw_allow_class "$new_port" tcp v6only)" in
        anywhere|restricted-only|blocked|unknown) ufw_need_v6=yes ;;
      esac
    fi
    case "$(_exec_ufw_allow_class "$new_port" tcp)" in
      anywhere) _EXEC_SSH_UFW_V4_PRE=yes ;;
      restricted-only) _EXEC_SSH_UFW_V4_PRE=restricted ;;
      none) _EXEC_SSH_UFW_V4_PRE=no ;;
      blocked) _EXEC_STEP_STATE="blocked"; _exec_detail "新端口 $new_port/tcp IPv4 被更靠前 DENY/REJECT 遮蔽，改过去也连不上，已停止未改配置。先处理那条拒绝规则。"; return 2 ;;
      *) _EXEC_STEP_STATE="blocked"; _exec_detail "新端口 $new_port/tcp IPv4 放行规则读不到（UFW 状态无法确认），读不到不等于无规则，已停止未改配置。先手动 ufw status numbered 核对。"; return 2 ;;
    esac
    if [ "$ufw_need_v6" = "yes" ]; then
      case "$(_exec_ufw_allow_class "$new_port" tcp v6only)" in
        anywhere) _EXEC_SSH_UFW_V6_PRE=yes ;;
        restricted-only) _EXEC_SSH_UFW_V6_PRE=restricted ;;
        none) _EXEC_SSH_UFW_V6_PRE=no ;;
        blocked) _EXEC_STEP_STATE="blocked"; _exec_detail "新端口 $new_port/tcp IPv6 被更靠前 DENY/REJECT 遮蔽，改过去 IPv6 连不上，已停止未改配置。先处理那条拒绝规则。"; return 2 ;;
        *) _EXEC_STEP_STATE="blocked"; _exec_detail "新端口 $new_port/tcp IPv6 放行规则读不到，已停止未改配置。先手动 ufw status numbered 核对。"; return 2 ;;
      esac
    else
      _EXEC_SSH_UFW_V6_PRE="na"
    fi
    # 一族来源限定、另一族无规则：ufw allow 会同时扩大受限族，停手
    if { [ "$_EXEC_SSH_UFW_V4_PRE" = "restricted" ] && [ "$_EXEC_SSH_UFW_V6_PRE" = "no" ]; } \
       || { [ "$_EXEC_SSH_UFW_V6_PRE" = "restricted" ] && [ "$_EXEC_SSH_UFW_V4_PRE" = "no" ]; }; then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "新端口 $new_port/tcp 一族已有来源限定放行、另一族无放行，自动补放行会扩大受限族来源，已停止未改配置。先手动按族核对 ufw status numbered，保留限制或自行决定放宽。"
      return 2
    fi
    if [ "$_EXEC_SSH_UFW_V4_PRE" != "no" ] && [ "$_EXEC_SSH_UFW_V6_PRE" != "no" ]; then
      ufw_preexisting=yes
    fi
    # 安全网撤销只删本次将新增的栈
    if [ "$_EXEC_SSH_UFW_V4_PRE" = "no" ] && [ "$_EXEC_SSH_UFW_V6_PRE" = "no" ]; then
      fw_undo_pre="$(_exec_ufw_delete_allow_cmd "$new_port")"
    elif [ "$_EXEC_SSH_UFW_V4_PRE" = "no" ]; then
      fw_undo_pre="$(_exec_ufw_delete_allow_cmd "$new_port" v4only)"
    elif [ "$_EXEC_SSH_UFW_V6_PRE" = "no" ]; then
      fw_undo_pre="$(_exec_ufw_delete_allow_cmd "$new_port" v6only)"
    fi
  fi
  # iptables IPv4和IPv6两边分别记录原状态（安全网撤销/验证要预先编好）：
  # 按首匹配模拟判定（策略 DROP 与 Oracle 末尾 REJECT 都算挡新端口）：
  # blocked=需要本次新增放行，allowed=原已有效放行，open=无拦截不需
  # 放行，unknown=读不到不猜。撤销只删新增栈，验证按有效状态。
  local ipt_v4_drop=no ipt_v6_drop=no _ipt_st
  _EXEC_SSH_IPT_V4_PRE=""; _EXEC_SSH_IPT_V6_PRE=""
  _EXEC_SSH_IPT_V4_ADDED=""; _EXEC_SSH_IPT_V6_ADDED=""
  if [ "$fw_active" != "yes" ]; then
    if command -v iptables >/dev/null 2>&1; then
      _ipt_st=$(_exec_iptables_state iptables "$new_port")
      case "$_ipt_st" in
        blocked) ipt_v4_drop=yes; _EXEC_SSH_IPT_V4_PRE=no ;;
        restricted-only) ipt_v4_drop=yes; _EXEC_SSH_IPT_V4_PRE=restricted ;;
        allowed) ipt_v4_drop=yes; _EXEC_SSH_IPT_V4_PRE=yes ;;
        open) _EXEC_SSH_IPT_V4_PRE=na ;;
        *) if command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then _EXEC_SSH_IPT_V4_PRE=na;
           else _EXEC_STEP_STATE="blocked"; _exec_detail "iptables INPUT 规则读不到，无法确认新端口 $new_port 是否被拦，读不到不等于无拦截，已停止未改配置。先手动 iptables -S INPUT 核对。"; return 2; fi ;;
      esac
    fi
    # ip6tables 恒查（sysctl 禁用时规则仍在、恢复后生效，
    # DENY 不跳过）；只认内核缺失跳过
    if command -v ip6tables >/dev/null 2>&1 && ! _exec_ipv6_kernel_disabled; then
      _ipt_st=$(_exec_iptables_state ip6tables "$new_port")
      case "$_ipt_st" in
        blocked) ipt_v6_drop=yes; _EXEC_SSH_IPT_V6_PRE=no ;;
        restricted-only) ipt_v6_drop=yes; _EXEC_SSH_IPT_V6_PRE=restricted ;;
        allowed) ipt_v6_drop=yes; _EXEC_SSH_IPT_V6_PRE=yes ;;
        open|absent) _EXEC_SSH_IPT_V6_PRE=na ;;
        *) if command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then _EXEC_SSH_IPT_V6_PRE=na;
           else _EXEC_STEP_STATE="blocked"; _exec_detail "ip6tables INPUT 规则读不到，无法确认新端口 $new_port IPv6 是否被拦，已停止未改配置。先手动 ip6tables -S INPUT 核对。"; return 2; fi ;;
      esac
    fi
  fi
  if [ "$ipt_v4_drop" = "yes" ] || [ "$ipt_v6_drop" = "yes" ]; then
    _EXEC_SSH_FW_TYPE=iptables
    [ "$ipt_v4_drop" = "yes" ] && [ "$_EXEC_SSH_IPT_V4_PRE" = "no" ] && \
      fw_undo_pre="${fw_undo_pre:+$fw_undo_pre; }iptables -D INPUT -p tcp --dport $new_port -j ACCEPT 2>/dev/null || true"
    [ "$ipt_v6_drop" = "yes" ] && [ "$_EXEC_SSH_IPT_V6_PRE" = "no" ] && \
      fw_undo_pre="${fw_undo_pre:+$fw_undo_pre; }ip6tables -D INPUT -p tcp --dport $new_port -j ACCEPT 2>/dev/null || true"
  elif [ "$fw_active" != "yes" ] && command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then
    _EXEC_SSH_NFT_MARKER=$(_exec_nft_txn_marker "$new_port")
    fw_undo_pre="${fw_undo_pre:+$fw_undo_pre; }for _f in inet ip ip6 bridge arp netdev; do for _t in \$(nft list tables \$_f 2>/dev/null | awk '{print \$3}'); do for _c in \$(nft list table \$_f \$_t 2>/dev/null | awk '/^[[:space:]]*chain /{print \$2}'); do for _h in \$(nft -a list chain \$_f \$_t \$_c 2>/dev/null | awk -v c='\"$_EXEC_SSH_NFT_MARKER\"' 'index(\$0,c){print \$NF}'); do nft delete rule \$_f \$_t \$_c handle \$_h 2>/dev/null; done; done; done; done"
  fi
  _EXEC_SAFETY_EXPECT_PORTS="$old_ports"
  if [ "$fw_active" = "yes" ]; then
    _EXEC_SAFETY_FW_VERIFY_CMD="_fw=ok"
    if [ "${_EXEC_SSH_UFW_V4_PRE:-}" = "yes" ]; then
      _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_ufw_verify_cmd "$new_port" v4 allow _fw)"
    elif [ "${_EXEC_SSH_UFW_V4_PRE:-}" = "restricted" ]; then
      _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_ufw_verify_cmd "$new_port" v4 allow-restricted _fw)"
    elif [ "${_EXEC_SSH_UFW_V4_PRE:-}" = "no" ]; then
      _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_ufw_verify_cmd "$new_port" v4 absent _fw)"
    fi
    if [ "${_EXEC_SSH_UFW_V6_PRE:-}" = "yes" ]; then
      _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_ufw_verify_cmd "$new_port" v6 allow _fw)"
    elif [ "${_EXEC_SSH_UFW_V6_PRE:-}" = "restricted" ]; then
      _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_ufw_verify_cmd "$new_port" v6 allow-restricted _fw)"
    elif [ "${_EXEC_SSH_UFW_V6_PRE:-}" = "no" ]; then
      _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_ufw_verify_cmd "$new_port" v6 absent _fw)"
    fi
    _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; true"
  elif [ "$ipt_v4_drop" = "yes" ] || [ "$ipt_v6_drop" = "yes" ]; then
    _EXEC_SAFETY_FW_VERIFY_CMD="_fw=ok"
    if [ "$ipt_v4_drop" = "yes" ]; then
      if [ "$_EXEC_SSH_IPT_V4_PRE" = "yes" ]; then
        _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_iptables_verify_cmd iptables "$new_port" allowed _fw)"
      elif [ "$_EXEC_SSH_IPT_V4_PRE" = "no" ]; then
        _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_iptables_verify_cmd iptables "$new_port" absent _fw)"
      fi
    fi
    if [ "$ipt_v6_drop" = "yes" ]; then
      if [ "$_EXEC_SSH_IPT_V6_PRE" = "yes" ]; then
        _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_iptables_verify_cmd ip6tables "$new_port" allowed _fw)"
      elif [ "$_EXEC_SSH_IPT_V6_PRE" = "no" ]; then
        _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; $(_exec_iptables_verify_cmd ip6tables "$new_port" absent _fw)"
      fi
    fi
    _EXEC_SAFETY_FW_VERIFY_CMD="$_EXEC_SAFETY_FW_VERIFY_CMD; true"
  elif [ "$fw_active" != "yes" ] && command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then
    _EXEC_SSH_FW_TYPE=nft
    _EXEC_SAFETY_FW_VERIFY_CMD="_fw=ok; _nv_o=\$(nft list ruleset 2>/dev/null); if [ \$? -ne 0 ]; then _fw=fail; elif printf '%s\n' \"\$_nv_o\" | grep -Fq '\"$_EXEC_SSH_NFT_MARKER\"'; then _fw=fail; fi; true"
  fi
  if ! _exec_ssh_safety_net_arm "$conf" "$pre_backup" "ssh-port" "$fw_undo_pre"; then
    _EXEC_STEP_STATE="blocked"
    return 2
  fi
  if ! _exec_safety_still_armed "$(_exec_ssh_state_file ssh-port)" 120; then
    _EXEC_STEP_STATE="blocked"
    _exec_detail "安全网 timer 未确认仍挂着或剩余时间不足，写入前已停手，没有修改配置"
    _exec_ssh_safety_net_cancel "ssh-port" || true
    return 2
  fi
  if [ "$fw_active" = "yes" ] && [ "$ufw_preexisting" = "yes" ]; then
    if [ "${_EXEC_SSH_UFW_V4_PRE:-}" = "restricted" ] || [ "${_EXEC_SSH_UFW_V6_PRE:-}" = "restricted" ]; then
      echo "新端口 $new_port 已有来源限定放行，保留原有限制，不补全来源放行扩大访问；新连接须从被允许来源验证。"
    else
      echo "新端口 $new_port 已有 UFW 放行，保留不算本次新增。"
    fi
    _exec_hist "ssh-port" "ufw-allow" "$new_port/tcp 原有放行保留（v4=${_EXEC_SSH_UFW_V4_PRE} v6=${_EXEC_SSH_UFW_V6_PRE}），未补全来源"
  elif [ "$fw_active" = "yes" ]; then
    echo "UFW 已启用，先放行新端口 $new_port，避免改完连不上。"
    if ! ufw allow "$new_port/tcp"; then
      echo "UFW 放行新端口失败，这一步中止，SSH 配置未改。"
      _exec_ssh_port_early_cleanup "$new_port" ufw "$ufw_preexisting"
      _exec_hist "ssh-port" "fail" "ufw allow $new_port 失败，部分保留"
      return 1
    fi
    [ "${_EXEC_SSH_UFW_V4_PRE:-}" = "no" ] && _EXEC_SSH_UFW_V4_ADDED=yes
    [ "${_EXEC_SSH_UFW_V6_PRE:-}" = "no" ] && _EXEC_SSH_UFW_V6_ADDED=yes
    if [ "$ufw_preexisting" = "yes" ]; then
      _exec_hist "ssh-port" "ufw-allow" "$new_port/tcp IPv4和IPv6两边原有放行，保留不算本次新增"
    else
      ufw_added=yes
      _exec_hist "ssh-port" "ufw-allow" "$new_port/tcp v4原有=${_EXEC_SSH_UFW_V4_PRE} v6原有=${_EXEC_SSH_UFW_V6_PRE}"
    fi
    # allow 后IPv4和IPv6两边逐条验 ALLOW 行，不只看命令退出码/IPv4
    local _allow_rc _allow_ok=yes
    _exec_ufw_allow_in_anywhere "$new_port" tcp; _allow_rc=$?
    [ "$_allow_rc" -eq 0 ] || _allow_ok=no
    if [ "$ufw_need_v6" = "yes" ]; then
      _exec_ufw_allow_in_anywhere "$new_port" tcp v6only; _allow_rc=$?
      [ "$_allow_rc" -eq 0 ] || _allow_ok=no
    fi
    if [ "$_allow_ok" = "yes" ]; then
      if [ "$ufw_need_v6" = "yes" ]; then
        echo "本机防火墙已放行并验证（IPv4+IPv6）：UFW $new_port/tcp ALLOW。"
      else
        echo "本机防火墙已放行并验证（IPv4）：UFW $new_port/tcp ALLOW。本机无全局 IPv6 或 UFW IPV6 未开，未验 IPv6。"
      fi
    else
      echo "UFW 放行后验证不到 $new_port 的 ALLOW 规则（$([ "$ufw_need_v6" = yes ] && echo 'IPv4/IPv6 任一族缺失' || echo 'IPv4 缺失')、被遮蔽或读不到），这一步中止，SSH 配置未改；只清理本次新增栈。"
      _exec_ssh_port_early_cleanup "$new_port" ufw "$ufw_preexisting"
      return 1
    fi
  elif [ "$ipt_v4_drop" = "yes" ] || [ "$ipt_v6_drop" = "yes" ]; then
    # 无 UFW 但 iptables/ip6tables 挡新端口（策略 DROP 或末尾 REJECT）：
    # 按族分别先放行并按首匹配验证有效
    echo "检测到 iptables 入站拦截新端口，先放行 $new_port（按族分别核对）。"
    echo "警告：iptables/nft 运行时放行重启后可能失效（无持久化管理器时）；验证新端口前不要关旧端口、不要重启，持久化请用 netfilter-persistent/nftables 服务落盘。"
    _EXEC_SSH_FW_TYPE=iptables
    local _ipt_ok=yes
    if [ "$ipt_v4_drop" = "yes" ]; then
      if [ "$_EXEC_SSH_IPT_V4_PRE" = "restricted" ]; then
        echo "iptables（IPv4）新端口 $new_port 已有来源限定放行，保留限制不补全来源 ACCEPT；新连接须从被允许来源验证。"
      elif [ "$_EXEC_SSH_IPT_V4_PRE" = "yes" ]; then
        echo "iptables（IPv4）已有 $new_port 放行规则，保留不算本次新增。"
      elif iptables -I INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null; then
        # 插入即置标志：验证失败清理时也要删掉这条，不能漏清理
        _EXEC_SSH_IPT_V4_ADDED=yes; ufw_added=yes
        if [ "$(_exec_iptables_state iptables "$new_port")" = "allowed" ]; then
          echo "iptables（IPv4）已放行并验证：$new_port/tcp ACCEPT。"
        else
          _ipt_ok=no; echo "iptables（IPv4）插入后首匹配验证不到有效放行 $new_port。" >&2
        fi
      else
        _ipt_ok=no; echo "iptables（IPv4）放行 $new_port 失败。" >&2
      fi
    fi
    if [ "$_ipt_ok" = "yes" ] && [ "$ipt_v6_drop" = "yes" ]; then
      if [ "$_EXEC_SSH_IPT_V6_PRE" = "restricted" ]; then
        echo "ip6tables（IPv6）新端口 $new_port 已有来源限定放行，保留限制不补全来源 ACCEPT；新连接须从被允许来源验证。"
      elif [ "$_EXEC_SSH_IPT_V6_PRE" = "yes" ]; then
        echo "ip6tables（IPv6）已有 $new_port 放行规则，保留不算本次新增。"
      elif ip6tables -I INPUT -p tcp --dport "$new_port" -j ACCEPT 2>/dev/null; then
        _EXEC_SSH_IPT_V6_ADDED=yes; ufw_added=yes
        if [ "$(_exec_iptables_state ip6tables "$new_port")" = "allowed" ]; then
          echo "ip6tables（IPv6）已放行并验证：$new_port/tcp ACCEPT。"
        else
          _ipt_ok=no; echo "ip6tables（IPv6）插入后首匹配验证不到有效放行 $new_port，IPv6 新端口可能连不上。" >&2
        fi
      else
        _ipt_ok=no; echo "ip6tables（IPv6）放行 $new_port 失败，IPv6 新端口可能连不上。" >&2
      fi
    fi
    if [ "$_ipt_ok" != "yes" ]; then
      echo "iptables 放行 $new_port 未全部成功，这一步中止，SSH 配置未改；本次新增的规则同步撤销、原有保留。"
      _exec_ssh_port_early_cleanup "$new_port" iptables no
      _exec_hist "ssh-port" "fail" "iptables 放行 $new_port 失败"
      return 1
    fi
    local _ipt_need=both
    if [ "$ipt_v4_drop" = "yes" ] && [ "$ipt_v6_drop" != "yes" ]; then _ipt_need=v4;
    elif [ "$ipt_v6_drop" = "yes" ] && [ "$ipt_v4_drop" != "yes" ]; then _ipt_need=v6; fi
    _EXEC_SSH_FW_PERSIST=$(_exec_fw_persistence_check iptables "$new_port" "$_ipt_need")
    echo "本机防火墙已放行并验证：iptables $new_port/tcp（回退只删本次新增栈，持久化：$_EXEC_SSH_FW_PERSIST）。"
    _exec_hist "ssh-port" "iptables-allow" "$new_port/tcp v4原有=${_EXEC_SSH_IPT_V4_PRE:-na} v4新增=${_EXEC_SSH_IPT_V4_ADDED:-no} v6原有=${_EXEC_SSH_IPT_V6_PRE:-na} v6新增=${_EXEC_SSH_IPT_V6_ADDED:-no} persist=$_EXEC_SSH_FW_PERSIST"
  elif command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then
    echo "检测到 nftables 入站默认拒绝，先在全部 input drop/reject 链放行新端口 $new_port。"
    echo "警告：nft 运行时放行重启后可能失效（未写入 nftables.conf 时）；验证新端口前不要关旧端口、不要重启。"
    local _nft_ok=1 _nf _nt _nc _nft_state _nft_detail
    _EXEC_SSH_NFT_CHAINS=""
    while read -r _nf _nt _nc; do
      [ -n "$_nf" ] || continue
      _nft_detail=$(_exec_nft_rule_state_detail "$_nf" "$_nt" "$_nc" "$new_port")
      _nft_state=$(printf '%s' "$_nft_detail" | cut -f1)
      if [ "$_nft_state" = "allowed" ]; then
        echo "nft $_nf $_nt $_nc 已有 $new_port 放行，保留。"
      elif [ "$_nft_state" = "restricted-only" ]; then
        echo "nft $_nf $_nt $_nc 新端口 $new_port 已有来源限定放行，保留限制不补全来源 accept；新连接须从被允许来源验证。"
      elif [ "$_nft_state" = "unknown" ]; then
        _nft_ok=0; echo "nft $_nf $_nt $_nc 规则状态无法确认（$(printf '%s' "$_nft_detail" | cut -f2)），停手不 insert，避免扩大来源限定。" >&2
      elif nft insert rule "$_nf" "$_nt" "$_nc" tcp dport "$new_port" accept comment "\"$_EXEC_SSH_NFT_MARKER\"" 2>/dev/null; then
        # 插入即登记链：验证失败清理时也要删掉这条
        _EXEC_SSH_NFT_CHAINS="${_EXEC_SSH_NFT_CHAINS:+$_EXEC_SSH_NFT_CHAINS }$_nf $_nt $_nc"
        ufw_added=yes
        if ! _exec_nft_rule_before_drop "$_nf" "$_nt" "$_nc" "$new_port"; then
          _nft_ok=0; echo "nft $_nf $_nt $_nc 插入后验证不到有效放行 $new_port。" >&2
        fi
      else
        _nft_ok=0; echo "nft $_nf $_nt $_nc 放行 $new_port 失败。" >&2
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
    # 自有 drop-in：保留原端点地址，只换端口号双监听
    content=$(_exec_ssh_socket_content dual "$old_ports" "$new_port")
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
  if ! _exec_sshd_syntax_ok; then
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
    _exec_ssh_socket_verify "$conf" "$_EXEC_SSH_SOCKET_UNIT" dual "$old_ports" "$new_port" || effective_ok=no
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
  if [ "$socket_mode" = "yes" ]; then
    _exec_ssh_listen_check "${old_ports},${new_port}" "$(_exec_ssh_socket_listen_mode)"; listen_rc=$?
  else
    _exec_ssh_listen_check "${old_ports},${new_port}" both; listen_rc=$?
  fi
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
  if [ "$listen_rc" -eq 0 ]; then
    _exec_print_success "SSH 现在同时监听旧端口 $old_ports 和新端口 $new_port。" 2
  else
    _exec_print_notice "SSH 配置已写入旧端口 $old_ports 与新端口 $new_port，但实际监听无法确认，不标已验证。" 2
  fi
  echo ""
  _exec_print_danger "不要关当前窗口。下面用新连接验证新端口（只验这一次），验证成功后自动关闭旧端口。" 2
  # 同步 Fail2ban jail 的 SSH 端口（已装才同步），回读+生效端口验过才报成功
  local _f2b_sync_bad=""
  _exec_f2b_sync_jail_ports "${old_ports},${new_port}"; local _f2b_rc=$?
  if [ "$_f2b_rc" -eq 0 ]; then
    echo "Fail2ban jail 端口已同步为 ${old_ports},${new_port} 并重启生效（生效端口已核对）。"
    _exec_hist "ssh-port" "fail2ban-sync" "jail port=${old_ports},${new_port} 已重载并核对生效"
  elif [ "$_f2b_rc" -eq 1 ]; then
    _f2b_sync_bad="yes"
    echo "Fail2ban jail 端口同步未确认（回读/重启/生效端口任一对不上），不冒充已生效；请手动核对 fail2ban-client get sshd action 的 port 并 systemctl restart fail2ban。"
    _exec_hist "ssh-port" "warn" "fail2ban jail 同步未确认"
  fi
  _exec_ssh_safety_net_wait "ssh-port" "$new_port" keep-net
  _exec_ssh_close_old_offer "$conf" "$socket_mode" "$old_ports" "$new_port"
  if [ "${_EXEC_SSH_OLD_CLOSED:-}" = "yes" ]; then
    _exec_f2b_sync_jail_ports "$new_port"; _f2b_rc=$?
    if [ "$_f2b_rc" -eq 0 ]; then
      echo "Fail2ban jail 端口已同步为 $new_port 并重启生效（生效端口已核对）。"
      _exec_hist "ssh-port" "fail2ban-sync" "关旧后 jail port=$new_port 已重载并核对生效"
    elif [ "$_f2b_rc" -eq 1 ]; then
      _f2b_sync_bad="yes"
      echo "Fail2ban jail 关旧后端口同步未确认，不冒充已生效；请手动核对生效端口并 systemctl restart fail2ban。"
      _exec_hist "ssh-port" "warn" "fail2ban jail 关旧后同步未确认"
    fi
  fi
  if [ "${_EXEC_SSH_SECOND_CONN:-}" = "yes" ] && [ "${_EXEC_SSH_TIMER_CANCELLED:-}" = "yes" ]; then
    _EXEC_NEXT_SSH_NEW="$new_port"
    _EXEC_NEXT_SSH_PORTS="$(_d D_SSH_PORTS unknown)"
  fi
  _exec_ssh_chain_finish
  if [ -n "$_f2b_sync_bad" ]; then
    # jail 同步未确认：防爆破可能盯错端口，成功状态降 partial
    if [ "$_EXEC_STEP_STATE" = "success_verified" ] || [ "$_EXEC_STEP_STATE" = "already_ok" ]; then
      _EXEC_STEP_STATE="partial"
    fi
    _EXEC_STEP_DETAIL="${_EXEC_STEP_DETAIL}；Fail2ban jail 端口同步未确认，防爆破可能盯错端口"
  fi
  if [ "${_EXEC_SSH_OLD_CLOSED:-}" = "yes" ]; then
    _EXEC_STEP_DETAIL="${_EXEC_STEP_DETAIL}；旧端口 $old_ports 已关闭，只留新端口 $new_port"
  elif [ "${_EXEC_SSH_OLD_CLOSE_UNVERIFIED:-}" = "yes" ]; then
    _EXEC_STEP_DETAIL="${_EXEC_STEP_DETAIL}；关旧配置已写入但未确认（旧端口 $old_ports 是否已关未确认，安全网保留）"
  else
    _EXEC_STEP_DETAIL="${_EXEC_STEP_DETAIL}；新旧双监听保留（旧 $old_ports、新 $new_port）"
  fi
  if [ "$socket_mode" = "yes" ]; then
    if [ "${_EXEC_SSH_OLD_CLOSED:-}" = "yes" ]; then
      _EXEC_STEP_DETAIL="${_EXEC_STEP_DETAIL}；ssh.socket 自有 drop-in 只监听新端口（$_EXEC_SSH_SOCKET_UNIT）"
      [ -n "$_EXEC_IN_ONECLICK" ] || echo "ssh.socket 自有 drop-in 只监听新端口 $new_port（$_EXEC_SSH_SOCKET_UNIT）。"
    else
      _EXEC_STEP_DETAIL="${_EXEC_STEP_DETAIL}；ssh.socket 自有 drop-in 双监听（$_EXEC_SSH_SOCKET_UNIT）"
      [ -n "$_EXEC_IN_ONECLICK" ] || echo "ssh.socket 自有 drop-in 双监听已写（$_EXEC_SSH_SOCKET_UNIT）。"
    fi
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
    /^table / { fam=$2; tbl=$3; chain=""; hook=""; pol="" }
    /^[[:space:]]*chain / { chain=$2; hook=""; pol="" }
    /hook input/ { hook="input" }
    /policy (drop|reject)/ { pol="drop" }
    /^[[:space:]]*}/ {
      if (hook=="input" && pol=="drop" && fam!="" && tbl!="" && chain!="") print fam, tbl, chain
      chain=""; hook=""; pol=""
    }
  '
}
_exec_nft_drop_chains() { LC_ALL=C nft list ruleset 2>/dev/null | _exec_nft_drop_chains_parse; }
# nft 事务唯一标记：同端口旧事务/用户规则可能带同名 comment，
# 只用端口命名会误删别人的规则、也会把旧规则当本次放行验证。
# 每事务生成唯一标记，插入/撤销/验证全程只认这一份。
_EXEC_NFT_MARKER_SEQ=0
_EXEC_SSH_NFT_MARKER=""
_exec_nft_txn_marker() { # port
  _EXEC_NFT_MARKER_SEQ=$((_EXEC_NFT_MARKER_SEQ + 1))
  printf 'vpsdazi-ssh-%s-%s-%s-%s-%s' "$1" "$(date +%s 2>/dev/null || echo 0)" "$$" "$_EXEC_NFT_MARKER_SEQ" "${RANDOM:-0}"
}
# 精确删除带本事务 comment 标记的规则（全部 handle，不子串误伤；
# 旧事务同端口标记不动）。marker 为空时退回旧式端口标记（兼容旧状态）。
_exec_nft_delete_ssh_rules() { # port marker [fam table chain]...
  local port="$1" marker="${2:-}"; shift; [ "$#" -gt 0 ] && shift
  [ -n "$marker" ] || marker="vpsdazi-ssh-$port"
  local fam tbl chain h ok=0
  if [ "$#" -eq 0 ]; then
    local _chains; _chains=$(_exec_nft_drop_chains)
    # shellcheck disable=SC2086 # 链三元组按空白拆分是协议格式
    set -- $_chains
  fi
  while [ "$#" -ge 3 ]; do
    fam="$1"; tbl="$2"; chain="$3"; shift 3
    for h in $(LC_ALL=C nft -a list chain "$fam" "$tbl" "$chain" 2>/dev/null | awk -v c="\"$marker\"" 'index($0,c){print $NF}'); do
      nft delete rule "$fam" "$tbl" "$chain" handle "$h" >/dev/null 2>&1 || ok=1
    done
    if LC_ALL=C nft list chain "$fam" "$tbl" "$chain" 2>/dev/null | grep -Fq "\"$marker\""; then ok=1; fi
  done
  return "$ok"
}
# 链内首匹配判定：无限制 accept（tcp/th dport 端口/集合，或无条件
# accept）排在无限制 drop/reject 之前才算全放行。带 saddr/daddr/
# iif/oif/集合来源/limit/meta 等限制条件的 accept 只放行一部分来源，
# 不算 SSH 全放行；来源限定的 drop 也不遮蔽后续无限制 accept。
# ct state 否定、dport 否定/比较按实际覆盖解析；base chain return
# 按 chain policy 裁决（policy 读不到 unknown）；queue/NAT 类相关
# 判决去向认不出 unknown 停手，绝不误判 blocked 后 insert 扩大。
_exec_nft_chain_state_detail() { # port；stdin -> state 或 "unknown<TAB>原因"
  awk -v p="$1" '
    function elem_match(e,   r) {
      gsub(/[{},"]/, "", e)
      if(e==p) return 1
      if(split(e,r,"-")==2 && r[1] ~ /^[0-9]+$/ && r[2] ~ /^[0-9]+$/ && p>=r[1] && p<=r[2]) return 1
      return 0
    }
    function dport_match(line,   n,a,i,j,e,parts,k,x,op,idx,hit) {
      # 1=含目标端口 0=有 dport 不含 -1=无 dport -2=命名集合（set_name 点名）
      # 否定/比较形态（dport != 22、dport < 10000）按实际覆盖判，
      # 不认会把受限 accept 漏成 blocked、insert 扩大来源。
      n=split(line,a,/[[:space:]]+/)
      for(i=1;i<=n;i++) if(a[i]=="dport") {
        op=""; idx=i+1
        if(a[idx]=="!="||a[idx]=="=="||a[idx]=="<"||a[idx]==">"||a[idx]=="<="||a[idx]==">=") { op=a[idx]; idx++ }
        e=a[idx]
        if(e ~ /^@/) { set_name=e; sub(/[,}].*$/, "", set_name); return -2 }
        hit=0
        if(e=="{") {
          for(j=idx+1;j<=n;j++){ if(a[j]=="}") break; if(elem_match(a[j])) hit=1 }
        } else if(substr(e,1,1)=="{") {
          for(j=idx;j<=n;j++) {
            k=split(a[j],parts,",")
            for(x=1;x<=k;x++) if(elem_match(parts[x])) hit=1
            if(a[j] ~ /}/) break
          }
        } else hit=elem_match(e)
        if(op=="!=") return hit ? 0 : 1
        if(op=="<") return (p+0 < e+0) ? 1 : 0
        if(op==">") return (p+0 > e+0) ? 1 : 0
        if(op=="<=") return (p+0 <= e+0) ? 1 : 0
        if(op==">=") return (p+0 >= e+0) ? 1 : 0
        return hit ? 1 : 0
      }
      return -1
    }
    function ct_new_only(line,   n,a,i,j,v,vals,neg,has_new) {
      # ct state 含 new 返回 1；ct state 无 new 返回 2（不决定新连接）；
      # 否定形态 ct state != established 含 new、!= new 不含 new；
      # 花括号集合 { new, established } / {new,established} 都解析。
      n=split(line,a,/[[:space:]]+/)
      for(i=1;i<=n;i++) if(a[i]=="ct" && a[i+1]=="state") {
        vals=""; neg=0; j=i+2
        if(a[j]=="!=") { neg=1; j++ } else if(a[j]=="==") j++
        for(;j<=n;j++) {
          v=a[j]
          if(v=="vmap") return 3
          vals=vals v
          if(v ~ /}/) break
          if(v !~ /[{,]$/) break
        }
        gsub(/[{}" ]/, "", vals)
        has_new=(vals ~ /(^|,)new(,|$)/)
        if(neg) return has_new ? 2 : 1
        return has_new ? 1 : 2
      }
      return 0
    }
    function proto_state(line,   n,a,i,t,v,neg,has_tcp,explicit,head_tcp,head_other,j,elem) {
      # tcp=明确含 tcp other=明确不含 tcp（ipv6-icmp/icmp/udp 等
      # 非 tcp 协议不决定 tcp dport，真机 meta l4proto ipv6-icmp
      # accept 曾误判 allowed）any=未限定协议 unknown=命名集合等
      # 无法判定。认 meta l4proto/ip protocol/ip6 nexthdr 的单值、
      # 集合与否定，及 tcp/th/udp/icmpv6 等报头表达式。
      n=split(line,a,/[[:space:]]+/)
      explicit=""; head_tcp=0; head_other=0
      for(i=1;i<=n;i++) {
        t=a[i]; gsub(/[{}," ]/, "", t)
        if((a[i]=="meta" && a[i+1]=="l4proto") || (a[i]=="ip" && a[i+1]=="protocol") || (a[i]=="ip6" && a[i+1]=="nexthdr")) {
          j=i+2; neg=0
          if(a[j]=="!=") { neg=1; j++ } else if(a[j]=="==") j++
          if(a[j] ~ /^@/) {
            if(explicit!="other") explicit="unknown"
          } else if(a[j]=="{" || substr(a[j],1,1)=="{") {
            has_tcp=0
            for(;j<=n;j++) {
              elem=a[j]; gsub(/[{}" ]/, "", elem)
              if(elem ~ /(^|,)tcp(,|$)/ || elem ~ /(^|,)6(,|$)/) has_tcp=1
              if(a[j] ~ /}/) break
            }
            if(neg ? !has_tcp : has_tcp) { if(explicit=="") explicit="tcp" }
            else explicit="other"
            i=j
          } else {
            v=a[j]; gsub(/[{}," ]/, "", v)
            if(neg ? !(v=="tcp" || v=="6") : (v=="tcp" || v=="6")) { if(explicit=="") explicit="tcp" }
            else explicit="other"
            i=j
          }
          continue
        }
        if(t=="tcp" || t=="th") head_tcp=1
        else if(t=="udp"||t=="icmp"||t=="icmpv6"||t=="ipv6-icmp"||t=="sctp"||t=="dccp"||t=="gre"||t=="esp"||t=="ah") head_other=1
      }
      if(explicit!="") return explicit
      if(head_tcp) return "tcp"
      if(head_other) return "other"
      return "any"
    }
    function lo_only(line,   n,a,i,v) {
      # iif/iifname lo 或回环来源只决定回环流量，不证明外部新连接
      # （与 iptables -i lo 同口径）；否定形态覆盖外部，不算 lo-only
      n=split(line,a,/[[:space:]]+/)
      for(i=1;i<=n;i++) {
        if((a[i]=="iif" || a[i]=="iifname") && a[i+1]!="!=") {
          v=a[i+1]; gsub(/"/, "", v)
          if(v=="lo") return 1
        }
        if(a[i]=="saddr" && a[i+1]!="!=") {
          v=a[i+1]
          if(v=="127.0.0.0/8" || v=="127.0.0.1" || v=="::1") return 1
        }
      }
      return 0
    }
    function restricted(line,   n,a,i,ct) {
      ct=ct_new_only(line)
      n=split(line,a,/[[:space:]]+/)
      for(i=1;i<=n;i++) {
        if(a[i]=="saddr"||a[i]=="daddr"||a[i]=="iif"||a[i]=="iifname"||a[i]=="oif"||a[i]=="oifname") return 1
        # dport/ct state/协议的否定已按覆盖解析，不本身构成来源限制
        if(a[i]=="!=" && a[i-1]!="dport" && a[i-1]!="state" && a[i-1]!="l4proto" && a[i-1]!="protocol" && a[i-1]!="nexthdr") return 1
        if(a[i]=="limit"||a[i]=="ether"||a[i]=="vlan") return 1
        if(a[i]=="meta" && a[i+1]!="l4proto" && a[i+1]!="protocol") return 1
        if(a[i]=="flags"||a[i]=="sport"||a[i]=="length"||a[i]=="mark"||a[i]=="skuid"||a[i]=="skgid") return 1
        if(a[i]=="fib"||a[i]=="socket"||a[i]=="rt"||a[i]=="quota"||a[i]=="meter"||a[i]=="dynset"||a[i]=="osf") return 1
        if(a[i] ~ /^@/ && a[i-1]!="dport") return 1
        if(a[i]=="ct" && a[i+1]!="state" && a[i+1]!="direction") return 1
        if(a[i]=="ct" && ct!=1) return 1
      }
      return 0
    }
    {
      if($0 ~ /[^[:space:]]/) seen=1
      ns=split($0,segs,";")
      for(si=1;si<=ns;si++) {
        line=segs[si]; sub(/comment "[^"]*"/,"",line)
        if(line ~ /(^|[[:space:]])chain[[:space:]]/) chain_policy=""
        if(match(line, /policy[[:space:]]+(drop|reject|accept)/)) {
          chain_policy=substr(line,RSTART,RLENGTH); sub(/policy[[:space:]]+/,"",chain_policy)
          continue
        }
        verdict=""; jump_target=""
        n=split(line,tok,/[[:space:]]+/)
        for(i=1;i<=n;i++) {
          if(tok[i]=="accept"||tok[i]=="drop"||tok[i]=="reject"||tok[i]=="return"||tok[i]=="queue"||tok[i]=="continue"||tok[i]=="masquerade"||tok[i]=="snat"||tok[i]=="dnat"||tok[i]=="redirect"||tok[i]=="tproxy"||tok[i]=="fwd"||tok[i]=="dup") verdict=tok[i]
          if(tok[i]=="jump"||tok[i]=="goto") { verdict=tok[i]; jump_target=tok[i+1] }
        }
        if(verdict=="" || verdict=="continue") continue
        ct=ct_new_only(line)
        if(ct==2) continue
        if(lo_only(line)) continue
        dm=dport_match(line)
        proto=proto_state(line)
        is_other = (proto=="other")
        if(dm==-2) {
          if(!is_other) { print "unknown\tdport 命名集合 " set_name " 无法确认是否含端口 " p; decided=1; exit }
          continue
        }
        if(verdict=="jump" || verdict=="goto") {
          # 相关 jump/goto（dport 命中或无 dport）去向在别的链，无法判定 -> unknown 停手
          if((dm==1 || dm==-1) && !is_other) {
            print "unknown\t" verdict " " jump_target " 相关规则去向无法判定"; decided=1; exit
          }
          continue
        }
        if(ct==3) {
          if((dm==1 || dm==-1) && !is_other) { print "unknown\tct state vmap 去向无法判定"; decided=1; exit }
          continue
        }
        relevant = ((dm==1 || dm==-1) && (proto=="tcp" || proto=="unknown")) || (dm==-1 && proto=="any")
        if(!relevant) continue
        if(verdict=="queue"||verdict=="masquerade"||verdict=="snat"||verdict=="dnat"||verdict=="redirect"||verdict=="tproxy"||verdict=="fwd"||verdict=="dup") {
          print "unknown\t" verdict " 相关规则去向无法判定"; decided=1; exit
        }
        if(verdict=="return") {
          # base chain return = 交给 chain policy 裁决；policy 读不到
          # 不猜，unknown 停手不 insert。
          if(chain_policy=="") { print "unknown\treturn 相关规则但 chain policy 读不到"; decided=1; exit }
          if(restricted(line)) {
            if(chain_policy=="accept") r_allow=1
            continue
          }
          if(chain_policy=="accept") { print "allowed"; decided=1; exit }
          print (r_allow ? "restricted-only" : "blocked"); decided=1; exit
        }
        if(restricted(line)) {
          if(verdict=="accept") r_allow=1
          continue
        }
        if(verdict=="accept") { print "allowed"; decided=1; exit }
        print (r_allow ? "restricted-only" : "blocked"); decided=1; exit
      }
    }
    END {
      if(decided) exit
      if(!seen) print "unknown\t规则文本为空/读不到"
      else if(r_allow) print "restricted-only"
      else print "blocked"
    }'
}
_exec_nft_chain_state() { # port；stdin=chain/ruleset 文本 -> allowed|restricted-only|blocked|unknown
  _exec_nft_chain_state_detail "$1" | cut -f1
}
_exec_nft_chain_verdict() { # port；stdin；布尔包装：仅 allowed 为真
  [ "$(_exec_nft_chain_state "$1")" = "allowed" ]
}
_exec_nft_rule_state_detail() { # fam table chain port -> state 或 unknown<TAB>原因
  local _out _rc
  _out=$(LC_ALL=C nft list chain "$1" "$2" "$3" 2>/dev/null); _rc=$?
  if [ "$_rc" -ne 0 ] || [ -z "$_out" ]; then printf 'unknown\t规则读不到'; return 0; fi
  printf '%s\n' "$_out" | _exec_nft_chain_state_detail "$4"
}
_exec_nft_rule_state() { # fam table chain port
  _exec_nft_rule_state_detail "$@" | cut -f1
}
# nftables.conf 持久化判定：只认 hook input 的 base chain，全部
# input 链都要过（policy accept 的链天然放行；policy drop/reject
# 的链须有无限制 accept 在终结 drop 前）。accept 写在 output/
# forward/普通链里不算入站落盘；文件里一条 input 链都没有也
# 不算（运行时 drop 链不是这份文件落的盘）。
_exec_nft_persist_verdict() { # port；stdin=nftables.conf 文本
  local _port="$1" _chains _chain _policy _ok=1 _seen=0
  _chains=$(awk '
    function flush() { if (inchain) print "CHAIN\t" policy "\t" body; inchain=0; policy=""; body="" }
    {
      line=$0
      if (!inchain && match(line, /chain[[:space:]]+[A-Za-z0-9_.-]+[[:space:]]*\{/)) line=substr(line, RSTART)
      if (line ~ /^[[:space:]]*chain[[:space:]]/) {
        flush(); inchain=1; depth=0
        # chain 头同行可能带 { 与 type/policy
        if (line ~ /hook[[:space:]]+input/) isinput=1; else isinput=0
        if (match(line, /policy[[:space:]]+(drop|reject|accept)/)) {
          policy=substr(line, RSTART, RLENGTH); sub(/policy[[:space:]]+/, "", policy)
        }
        body=line
        tmp=line; depth += gsub(/\{/, "{", tmp); tmp=line; depth -= gsub(/\}/, "}", tmp)
        if (depth<=0 && line ~ /\{/) { if (isinput) print "CHAIN\t" policy "\t" body; inchain=0 }
        next
      }
      if (!inchain) next
      if (line ~ /hook[[:space:]]+input/) isinput=1
      if (line ~ /hook[[:space:]]+(output|forward|prerouting|postrouting|ingress|egress)/) isinput=0
      if (match(line, /policy[[:space:]]+(drop|reject|accept)/)) {
        policy=substr(line, RSTART, RLENGTH); sub(/policy[[:space:]]+/, "", policy)
      }
      body=body "\\n" line
      tmp=line; depth += gsub(/\{/, "{", tmp); tmp=line; depth -= gsub(/\}/, "}", tmp)
      if (depth<=0) { if (isinput) print "CHAIN\t" policy "\t" body; inchain=0; policy=""; body="" }
    }
    END { if (inchain && isinput) print "CHAIN\t" policy "\t" body }
  ')
  [ -n "$_chains" ] || return 1
  while IFS="$(printf '\t')" read -r _tag _policy _body; do
    [ "$_tag" = "CHAIN" ] || continue
    _seen=1
    case "$_policy" in
      accept|'') ;;
      drop|reject)
        printf '%b\n' "$_body" | _exec_nft_chain_verdict "$_port" || _ok=0 ;;
      *) _ok=0 ;;
    esac
  done <<EOF
$_chains
EOF
  [ "$_seen" -eq 1 ] && [ "$_ok" -eq 1 ]
}
_exec_nft_rule_before_drop() { # fam table chain port
  [ "$(_exec_nft_rule_state "$1" "$2" "$3" "$4")" = "allowed" ]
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
    unknown="${unknown:+$unknown；}业务情况没核对完整，无法确认是空机器"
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

# IPV6=no 自动打开：系统事实（有全局 IPv6）与软件开关
# （/etc/default/ufw IPV6）拆开建模。保护：沉睡 v6 规则逐项预览
# （user6 全部 allow/deny、before6/after6 自定义 ACCEPT）+ v4/v6
# 差集明说哪些 v6 端口打开后被拦（业务端口不擅自补齐，SSH 除外）+
# 异常拦截、备份、disable/enable 窗口短暂无 UFW 防护明说、核对
# 双栈放行+默认拒绝+active+开机自启、失败删本次新增 exact 规则
# 复验并恢复原自启状态。返回 0 成功/无需动作，2 异常拦截停手，
# 1 失败已恢复原样（恢复未验明说严重）。
_EXEC_UFW_IPV6_ENABLE_DETAIL=""
# 已保存 tuple 清单：act|proto|dport|dst|sport|src|dir|app
_exec_ufw_saved_tuples() { # file
  [ -r "$1" ] || return 1
  awk '
    $1=="###" && $2=="tuple" && $3=="###" {
      act=$4
      if ($5=="OpenSSH" || $5=="ssh") {
        printf "%s|tcp|22|%s|%s|%s|%s|%s\n", act, $6, $7, $8, $9, $5
      } else {
        dir=$NF; app=""
        if (dir !~ /^(in|out|fwd)(_|$)/) { dir="in"; app="-" }
        else if (NF>10) { app=$10; for (i=11;i<NF;i++) app=app " " $i }
        printf "%s|%s|%s|%s|%s|%s|%s|%s\n", act, $5, $6, $7, $8, $9, dir, app
      }
    }' "$1" 2>/dev/null
}
# before6/after6 自定义 ACCEPT 逐项（发行版存量 ACCEPT 只计数汇总）
_exec_ufw_ipv6_is_stock_accept() { # line
  case "$1" in
    *" -i lo "*|*" -o lo "*|*"--ctstate RELATED,ESTABLISHED"*|*"--ctstate ESTABLISHED,RELATED"*|\
    *"ipv6-icmp"*|*"icmp6"*|*"-p icmpv6 "*|*"-p icmpv6"|*"--icmpv6-type"*|*"--dport 546"*|*"ff02::fb"*|*"ff02::f "*) return 0 ;;
  esac
  return 1
}
_exec_ufw_ipv6_custom_accepts() { # file -> 自定义 ACCEPT 行
  [ -r "$1" ] || return 1
  local _line
  while IFS= read -r _line; do
    case "$_line" in
      "-A "*" -j ACCEPT"|"-A "*" -j ACCEPT "*)
        _exec_ufw_ipv6_is_stock_accept "$_line" || printf '%s\n' "$_line" ;;
    esac
  done < "$1"
}
_exec_ufw_ipv6_stock_accept_count() { # file -> 发行版存量 ACCEPT 条数
  [ -r "$1" ] || { echo 0; return 0; }
  local _line _n=0
  while IFS= read -r _line; do
    case "$_line" in
      "-A "*" -j ACCEPT"|"-A "*" -j ACCEPT "*)
        _exec_ufw_ipv6_is_stock_accept "$_line" && _n=$((_n + 1)) ;;
    esac
  done < "$1"
  echo "$_n"
}
_exec_ufw_ipv6_preview_text() { # [ssh_ports_csv]
  local def cfg ports="${1:-$(_d D_SSH_PORTS unknown)}" boot
  def=$(sysroot_path /etc/default/ufw)
  cfg=$(detect_ufw_ipv6_cfg "$def" 2>/dev/null)
  [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ] && [ "$cfg" = "no" ] || return 0
  if _exec_ipv6_disabled; then
    if _exec_ipv6_kernel_disabled; then
      printf '%s' "本机 IPv6 被内核参数禁用（ipv6.disable），UFW 的 IPV6 开关是关的（IPV6=no）：不自动改开，只按 IPv4 核对；去掉内核禁用后须重新核对 IPv6 放行。"
    else
      printf '%s' "本机 IPv6 当前被 disable_ipv6=1 禁用，UFW 的 IPV6 开关是关的（IPV6=no）：不自动改开、不 disable/enable；disable_ipv6 恢复后 IPv6 可能裸奔，须重新运行并改开 IPV6 核对双栈。"
    fi
    return 0
  fi
  boot=$(systemctl is-enabled ufw 2>/dev/null | head -n1)
  printf '%s' "本机有全局 IPv6 但 UFW 的 IPV6 开关是关的（IPV6=no）：将自动改开为 IPV6=yes（先扫描沉睡的 IPv6 规则、备份原文件，再 disable/enable 使其生效并核对 SSH 双栈放行与默认拒绝；disable/enable 窗口短暂无 UFW 防护，任一步失败恢复原样并中止）。"
  case "$boot" in
    enabled) printf '%s' "开机自启当前 enabled，打开后保持 enabled。" ;;
    disabled) printf '%s' "开机自启当前 disabled，打开成功后将改为 enabled（systemctl enable ufw）。" ;;
    masked) printf '%s' "开机自启当前 masked：不自动 unmask，将停手不改，先手动 systemctl unmask ufw。" ;;
    *) printf '%s' "开机自启当前 ${boot:-无法确认}：无法确认将停手不改，先手动核对 systemctl is-enabled ufw。" ;;
  esac
  local _u6 _u4 _act _proto _dport _dst _sport _src _dir _app _spec _list _deny_list
  _u6=$(_exec_ufw_saved_tuples "$(sysroot_path /etc/ufw/user6.rules)" 2>/dev/null)
  _list=""; _deny_list=""
  while IFS='|' read -r _act _proto _dport _dst _sport _src _dir _app; do
    [ -n "$_act" ] || continue
    case "$_dir" in out*|fwd*) continue ;; esac
    if [ "$_dport" = "any" ]; then _spec="全部端口"; elif [ "$_proto" = "any" ]; then _spec="$_dport/tcp+udp"; else _spec="$_dport/$_proto"; fi
    [ -n "$_app" ] && [ "$_app" != "-" ] && _spec="$_spec（应用 $_app）"
    case "$_dir" in in_*) _spec="$_spec 接口 ${_dir#in_}" ;; esac
    case "$_dst" in ::/0|'') ;; *) _spec="$_spec 目标 $_dst" ;; esac
    case "$_src" in ::/0) _src="Anywhere(v6)" ;; esac
    case "$_act" in
      allow|limit) _list="${_list:+$_list、}$_spec 来源 $_src" ;;
      deny|reject) _deny_list="${_deny_list:+$_deny_list、}$_spec 来源 $_src（$_act）" ;;
    esac
  done <<EOF
$_u6
EOF
  printf '%s' "沉睡 IPv6 规则打开后生效：user6.rules 放行：${_list:-无}；拒绝：${_deny_list:-无}。"
  local _f _custom _stock_total=0
  for _f in before6.rules after6.rules; do
    _custom=$(_exec_ufw_ipv6_custom_accepts "$(sysroot_path "/etc/ufw/$_f")" 2>/dev/null)
    _stock_total=$((_stock_total + $(_exec_ufw_ipv6_stock_accept_count "$(sysroot_path "/etc/ufw/$_f")")))
    if [ -n "$_custom" ]; then
      printf '%s' "$_f 自定义 ACCEPT（打开后生效）：$(printf '%s' "$_custom" | paste -sd'、' -)。"
    else
      printf '%s' "$_f 无自定义 ACCEPT。"
    fi
  done
  [ "$_stock_total" -gt 0 ] && printf '%s' "before6/after6 发行版存量 ACCEPT $_stock_total 条（回环/已建立连接/ICMPv6/DHCPv6 等）一并生效。"
  # v4 放行与 user6 差集：打开后哪些 v6 端口被拦/只对限定来源
  _u4=$(_exec_ufw_saved_tuples "$(sysroot_path /etc/ufw/user.rules)" 2>/dev/null)
  local _v6_specs="" _v6_restricted="" _diff="" _p
  while IFS='|' read -r _act _proto _dport _dst _sport _src _dir _app; do
    case "$_act" in allow|limit) ;; *) continue ;; esac
    case "$_dir" in out*|fwd*) continue ;; esac
    local _protos="$_proto"
    [ "$_proto" = "any" ] && _protos="tcp udp"
    for _p in $_protos; do
      if [ "$_src" = "::/0" ] && [ "$_dst" = "::/0" ] && [ "$_dir" = "in" ]; then
        _v6_specs="$_v6_specs $_dport/$_p"
      else
        _v6_restricted="$_v6_restricted $_dport/$_p"
      fi
    done
  done <<EOF
$_u6
EOF
  while IFS='|' read -r _act _proto _dport _dst _sport _src _dir _app; do
    case "$_act" in allow|limit) ;; *) continue ;; esac
    case "$_dir" in out*|fwd*) continue ;; esac
    local _protos2="$_proto"
    [ "$_proto" = "any" ] && _protos2="tcp udp"
    for _p in $_protos2; do
      _spec="$_dport/$_p"
      case ",$ports," in *",$_dport,"*) [ "$_p" = "tcp" ] && continue ;; esac
      case " $_v6_specs " in *" $_spec "*) continue ;; esac
      case " $_v6_restricted " in
        *" $_spec "*) _diff="${_diff:+$_diff、}$_spec 只对限定来源/接口开放（IPv4 全来源）" ;;
        *) _diff="${_diff:+$_diff、}$_spec 将被拦（IPv6 无放行）" ;;
      esac
    done
  done <<EOF
$_u4
EOF
  if [ -n "$_diff" ]; then
    printf '%s' "IPv4 已放行但 IPv6 差集：$_diff。业务端口不擅自补齐业务端口（SSH $ports 除外将补齐双栈）；需要 IPv6 也通的业务端口请手动 ufw allow 对应端口。"
  else
    printf '%s' "IPv4 放行端口在 IPv6 都有对应放行（SSH $ports 将核对补齐双栈），业务端口不擅自补齐业务端口。"
  fi
}
_exec_ufw_ipv6_dormant_anomaly() { # ports_csv -> 输出异常说明，空=无异常
  local ports="$1" p acl f out=""
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a plist=($ports)
  IFS="$old_ifs"
  for f in user.rules user6.rules before6.rules after6.rules; do
    local _fp; _fp=$(sysroot_path "/etc/ufw/$f")
    if [ -e "$_fp" ] && [ ! -r "$_fp" ]; then
      out="${out:+$out、}$f 存在但读不到"
    fi
  done
  for p in "${plist[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" || continue
    acl=$(_exec_ufw_saved_acl_state "$(sysroot_path /etc/ufw/user6.rules)" "$p" tcp)
    case "$acl" in
      blocked|unknown) out="${out:+$out、}SSH $p/tcp 沉睡 IPv6 规则状态 $acl" ;;
    esac
  done
  for f in before6.rules after6.rules; do
    local fp; fp=$(sysroot_path "/etc/ufw/$f")
    if [ -r "$fp" ] && grep -E '^-A .* -j (DROP|REJECT)( |$)' "$fp" 2>/dev/null \
         | grep -v -- '--ctstate INVALID' \
         | grep -v '^-A ufw-not-local ' \
         | grep -vq -- '--rt-type 0'; then
      out="${out:+$out、}$f 有自定义拦截规则（DROP/REJECT）"
    fi
  done
  printf '%s' "$out"
}
# IPV6 切换独立 guard timer：切换须 ufw disable 后再 enable，
# 窗口内 kill -9/断电会让 UFW 一直关着。切换前挂 5 分钟独立
# timer（不复用 ufw-disable 安全网，那套方向相反是自动关闭）：
# 到点恢复原 /etc/default/ufw、重新 enable UFW、恢复原开机自启，
# 逐项核验全过才清状态。核对全过/回滚验证后立即取消并验证已停。
# 挂不上（无 systemd-run/注册后验证不存在/状态落盘失败/开机检查
# 未验证）一律停手不切换，绝不裸奔 disable。
_EXEC_UFW_IPV6_GUARD_UNIT=""
_exec_ufw_ipv6_guard_statefile() { printf '%s/ufw-ipv6-guard.state' "$(state_dir)"; }
# 已有 guard 待恢复（状态文件在，或本进程已挂未取消）：重挂会
# 覆盖状态、让先挂的 timer 变孤儿（到点裸还原且无状态可查），
# 一律拒绝。状态残留但恢复已完成验证的先走复检清理，清掉才
# 不算 pending。
_exec_ufw_ipv6_guard_pending() {
  local statefile; statefile=$(_exec_ufw_ipv6_guard_statefile)
  if [ -e "$statefile" ] || [ -L "$statefile" ]; then
    _exec_safety_stale_reverify_clear "$statefile" >/dev/null 2>&1 && return 1
    return 0
  fi
  [ -n "${_EXEC_UFW_IPV6_GUARD_UNIT:-}" ]
}
_exec_ufw_ipv6_guard_arm() { # def bak boot_was
  local def="$1" bak="$2" boot_was="$3" unit statefile fired hist restore_cmd
  if _exec_ufw_ipv6_guard_pending; then
    echo "已有 IPV6 切换保护待恢复，拒绝重挂覆盖原状态（先挂的 timer 到点会恢复原样）；等它自动恢复完成、状态清掉后再继续，不要单独停止 timer。" >&2
    _exec_hist "ufw" "warn" "已有 IPV6 切换保护待恢复，拒绝重挂覆盖"
    return 1
  fi
  _EXEC_UFW_IPV6_GUARD_UNIT=""
  _exec_has_systemd_run || return 1
  unit="vpsdazi-ufw-ipv6-guard-$(TZ=Asia/Shanghai date '+%Y%m%d%H%M%S')-$$"
  statefile=$(_exec_ufw_ipv6_guard_statefile)
  fired="${statefile}.${unit}.fired"
  hist="$(state_dir)/history.log"
  rm -f "${statefile}.fired" "${statefile}".*.fired 2>/dev/null || true
  restore_cmd="touch '$fired' 2>/dev/null; _v=verified; cp -a '$bak' '$def' 2>/dev/null || _v=unverified; cmp -s '$bak' '$def' || _v=unverified; ufw --force enable >/dev/null 2>&1; LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active' || _v=unverified"
  case "$boot_was" in
    enabled) restore_cmd="$restore_cmd; systemctl enable ufw >/dev/null 2>&1; [ \"\$(systemctl is-enabled ufw 2>/dev/null | head -n1)\" = enabled ] || _v=unverified" ;;
    disabled) restore_cmd="$restore_cmd; systemctl disable ufw >/dev/null 2>&1; [ \"\$(systemctl is-enabled ufw 2>/dev/null | head -n1)\" = disabled ] || _v=unverified" ;;
    *) restore_cmd="$restore_cmd; _v=unverified" ;;
  esac
  restore_cmd="$restore_cmd; printf '%s|ufw|ipv6-guard-fired|IPV6 切换保护自动恢复核验：%s\\n' \"\$(TZ=UTC date '+%Y-%m-%dT%H:%M:%SZ')\" \"\$_v\" >> '$hist' 2>/dev/null || true; if [ \"\$_v\" = verified ]; then rm -f '$statefile' 2>/dev/null; fi"
  local deadline=$(( $(date +%s) + 300 ))
  if ! systemd-run --collect --on-active=5min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
    _exec_safety_arm_abort "$unit" "ufw-ipv6" "IPV6 切换保护 timer 调度失败" \
      "$statefile" "$restore_cmd" "$deadline" "schedule" "module=ufw-ipv6" "boot_was=$boot_was" "def=$def" "bak=$bak"
    return 1
  fi
  if [ "$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n1)" != "active" ]; then
    _exec_safety_arm_abort "$unit" "ufw-ipv6" "IPV6 切换保护 timer 注册后验证不存在" \
      "$statefile" "$restore_cmd" "$deadline" "verify" "module=ufw-ipv6" "boot_was=$boot_was" "def=$def" "bak=$bak"
    return 1
  fi
  if ! _exec_safety_state_write "$statefile" "$unit" "$deadline" \
      "$restore_cmd" "module=ufw-ipv6" "boot_was=$boot_was" "def=$def" "bak=$bak"; then
    _exec_safety_arm_abort "$unit" "ufw-ipv6" "IPV6 切换保护状态写入/回读核验失败" \
      "$statefile" "$restore_cmd" "$deadline" "state" "module=ufw-ipv6" "boot_was=$boot_was" "def=$def" "bak=$bak"
    return 1
  fi
  if ! _exec_safety_boot_install; then
    _exec_safety_arm_abort "$unit" "ufw-ipv6" "IPV6 切换保护开机检查未验证" \
      "$statefile" "$restore_cmd" "$deadline" "boot" "module=ufw-ipv6" "boot_was=$boot_was" "def=$def" "bak=$bak"
    return 1
  fi
  _EXEC_UFW_IPV6_GUARD_UNIT="$unit"
  _exec_hist "ufw" "ipv6-guard" "IPV6 切换前挂 5 分钟保护 timer 并验证（$unit）"
  return 0
}
# 取消 guard 并验证 timer 已停、状态已删（核事务身份）。
# 返回 0 已取消验证，1 未验证（状态保留，guard 到点会恢复原样）。
_exec_ufw_ipv6_guard_cancel() {
  local unit="${_EXEC_UFW_IPV6_GUARD_UNIT:-}" statefile
  statefile=$(_exec_ufw_ipv6_guard_statefile)
  [ -n "$unit" ] || return 0
  if _exec_safety_timer_cancelled_verified "$unit" \
     && _exec_safety_state_remove_if_unit "$statefile" "$unit"; then
    _EXEC_UFW_IPV6_GUARD_UNIT=""
    _exec_safety_boot_maybe_remove >/dev/null 2>&1 || true
    return 0
  fi
  return 1
}
_exec_ufw_ipv6_enable_active() { # ports_csv
  local ports="$1" def cfg anomaly content bak p cls4 cls6 default_in ok=yes
  local boot_was fail_reasons="" added="" _stack
  _EXEC_UFW_IPV6_ENABLE_DETAIL=""
  # 先查 pending guard：上次切换取消未验证时 IPV6 可能已是 yes，
  # 但 guard 到点会恢复原样，此时报无需动作是假成功；上次恢复
  # 未验证时重跑会重挂覆盖孤儿。两种都先停手等它完成。
  if _exec_ufw_ipv6_guard_pending; then
    _EXEC_UFW_IPV6_ENABLE_DETAIL="已有 IPV6 切换保护待恢复（到点会把 UFW 恢复到切换前状态），本次不改 IPV6、不 disable/enable；等它自动恢复完成、状态清掉后再重跑，不要单独停止 timer"
    echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
    return 2
  fi
  def=$(sysroot_path /etc/default/ufw)
  cfg=$(detect_ufw_ipv6_cfg "$def" 2>/dev/null)
  if [ "$(_d D_IPV6_GLOBAL unknown)" != "yes" ]; then
    return 0
  fi
  # disabled guard：IPv6 当前禁用时不自动改开、不 disable/enable
  # （改开后双栈核验必败/回滚）；sysctl 恢复后由 target 复核拦截。
  if _exec_ipv6_disabled; then
    _EXEC_UFW_IPV6_ENABLE_DETAIL="本机 IPv6 当前禁用（$(_exec_ipv6_kernel_disabled && echo 内核参数 ipv6.disable || echo disable_ipv6=1)），不自动改开 IPV6"
    return 0
  fi
  if [ "$cfg" = "yes" ]; then return 0; fi
  if [ "$cfg" != "no" ]; then
    _EXEC_UFW_IPV6_ENABLE_DETAIL="UFW IPV6 开关状态无法确认（$cfg），不猜不改"
    echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
    return 2
  fi
  if ! LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
    _EXEC_UFW_IPV6_ENABLE_DETAIL="UFW 未确认 active，不走 active 自动打开路径"
    echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
    return 2
  fi
  boot_was=$(systemctl is-enabled ufw 2>/dev/null | head -n1)
  case "$boot_was" in
    enabled|disabled) ;;
    masked)
      _EXEC_UFW_IPV6_ENABLE_DETAIL="UFW 开机自启被 masked，不自动 unmask，停手不改 IPV6；手动 systemctl unmask ufw 后重跑"
      echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
      return 2 ;;
    *)
      _EXEC_UFW_IPV6_ENABLE_DETAIL="UFW 开机自启状态无法确认（${boot_was:-读不到}），停手不改 IPV6；手动 systemctl is-enabled ufw 核对"
      echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
      return 2 ;;
  esac
  default_in=$(LC_ALL=C ufw status verbose 2>/dev/null | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' | head -n1)
  case "$default_in" in
    deny|reject) ;;
    allow)
      _EXEC_UFW_IPV6_ENABLE_DETAIL="入站默认策略是 allow，打开 IPV6 等于 IPv6 不设防，停手不改；先 ufw default deny incoming 并核对业务放行"
      echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
      return 2 ;;
    *)
      _EXEC_UFW_IPV6_ENABLE_DETAIL="入站默认策略无法确认（${default_in:-读不到}），停手不改 IPV6"
      echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
      return 2 ;;
  esac
  anomaly=$(_exec_ufw_ipv6_dormant_anomaly "$ports")
  if [ -n "$anomaly" ]; then
    _EXEC_UFW_IPV6_ENABLE_DETAIL="沉睡 IPv6 规则异常（$anomaly），打开 IPV6 会让它生效，已停手不改"
    echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。先手动核对 /etc/ufw/user6.rules、before6.rules、after6.rules。" >&2
    return 2
  fi
  if ! _exec_backup_or_stop "$def" "ufw-ipv6"; then
    _EXEC_UFW_IPV6_ENABLE_DETAIL="/etc/default/ufw 备份失败，不改 IPV6 开关"
    echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
    return 2
  fi
  bak="$_EXEC_BACKUP_RESULT"
  # 写 IPV6=yes 与 disable/enable 窗口全程有独立 guard timer 兜底：
  # 挂不上就停手，绝不裸奔切换（窗口内进程被杀 UFW 会一直关）。
  if ! _exec_ufw_ipv6_guard_arm "$def" "$bak" "$boot_was"; then
    _EXEC_UFW_IPV6_ENABLE_DETAIL="IPV6 切换保护 timer 未验证（调度/注册/落盘/开机检查任一没过），停手不改 IPV6、不 disable UFW"
    echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
    return 2
  fi
  content=$(sed -E 's/^[[:space:]]*IPV6[[:space:]]*=.*/IPV6=yes/' "$def")
  case "$content" in *IPV6=yes*) ;; *) content="${content}
IPV6=yes" ;; esac
  if ! _exec_write_file "$def" "ufw-ipv6" 644 "$content" || [ "$(detect_ufw_ipv6_cfg "$def")" != "yes" ]; then
    _exec_restore_file "$def" "$bak" "ufw-ipv6" >/dev/null 2>&1
    if [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ]; then
      _exec_ufw_ipv6_guard_cancel || true
    fi
    _EXEC_UFW_IPV6_ENABLE_DETAIL="IPV6=yes 写入/回读失败，已尝试恢复原样（验证：${_EXEC_RESTORE_VERIFIED:-no}）"
    echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
    return 1
  fi
  echo "正在 disable/enable 使 IPV6 开关生效：窗口短暂无 UFW 防护，不要关当前窗口。"
  ufw disable >/dev/null 2>&1
  if ! LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: inactive'; then
    ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}ufw disable 后未确认 inactive"
  fi
  if [ "$ok" = "yes" ]; then
    ufw --force enable >/dev/null 2>&1
    if ! LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
      ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}ufw enable 后未确认 active"
    fi
  fi
  if [ "$ok" = "yes" ]; then
    # disable/enable 后 INPUT 跳转须真接回（status allow 不算数）
    local _jump_st; _jump_st=$(detect_ufw_input_jump_state both)
    if [ "$_jump_st" != "ok" ]; then
      ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}INPUT 跳转链核验没过（$_jump_st，iptables/ip6tables -S INPUT 须有 ufw-before-input/ufw6-before-input 跳转）"
    fi
  fi
  if [ "$ok" = "yes" ]; then
    default_in=$(LC_ALL=C ufw status verbose 2>/dev/null | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' | head -n1)
    case "$default_in" in
      deny|reject) ;;
      *) ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}入站默认策略核对没过（当前 ${default_in:-读不到}，应 deny/reject）" ;;
    esac
  fi
  if [ "$ok" = "yes" ]; then
    local old_ifs="${IFS-$' \t\n'}"; IFS=','
    # shellcheck disable=SC2206
    local -a plist=($ports)
    IFS="$old_ifs"
    for p in "${plist[@]}"; do
      p=$(printf '%s' "$p" | tr -d ' ')
      _exec_is_number "$p" || { ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}SSH 端口数据不合法（$p）"; continue; }
      cls4=$(_exec_ufw_allow_class "$p" tcp)
      cls6=$(_exec_ufw_allow_class "$p" tcp v6only)
      case "$cls4/$cls6" in
        anywhere/anywhere|anywhere/restricted-only|restricted-only/anywhere|restricted-only/restricted-only) ;;
        none/anywhere|anywhere/none|none/none)
          [ "$cls4" = "none" ] && added="$added $p:v4only"
          [ "$cls6" = "none" ] && added="$added $p:v6only"
          if ! ufw allow "$p/tcp" >/dev/null 2>&1; then
            ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}SSH $p/tcp allow 命令失败"
          fi
          if [ "$(_exec_ufw_allow_class "$p" tcp)" != "anywhere" ]; then
            ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}SSH $p/tcp IPv4 放行核对没过（$(_exec_ufw_allow_class "$p" tcp)）"
          fi
          if [ "$(_exec_ufw_allow_class "$p" tcp v6only)" != "anywhere" ]; then
            ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}SSH $p/tcp IPv6 放行核对没过（$(_exec_ufw_allow_class "$p" tcp v6only)）"
          fi ;;
        *)
          ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}SSH $p/tcp 双栈放行核对没过（IPv4=$cls4 IPv6=$cls6，不补放行扩大来源限定）" ;;
      esac
    done
  fi
  if [ "$ok" = "yes" ]; then
    systemctl enable ufw >/dev/null 2>&1
    if [ "$(systemctl is-enabled ufw 2>/dev/null | head -n1)" != "enabled" ]; then
      ok=no; fail_reasons="${fail_reasons:+$fail_reasons、}开机自启核对没过（systemctl enable ufw 后仍是 $(systemctl is-enabled ufw 2>/dev/null | head -n1)）"
    fi
  fi
  if [ "$ok" != "yes" ]; then
    # 失败恢复原样：先删本次新增 exact 规则复验，再退文件+
    # disable/enable 回到 active+IPV6=no+原自启状态，逐项复验。
    local _rok=yes _residue=""
    for _stack in $added; do
      p="${_stack%%:*}"; _stack="${_stack##*:}"
      if LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
        _exec_ufw_delete_allow_rules "$p" tcp "$_stack" >/dev/null 2>&1
        if [ -n "$(_exec_ufw_allow_rule_number "$p" tcp "$_stack")" ]; then
          _rok=no; _residue="${_residue:+$_residue、}$p/tcp $_stack exact 规则未删净"
        fi
      else
        _rok=no; _residue="${_residue:+$_residue、}$p/tcp $_stack UFW 非 active 无法删本次新增 exact"
      fi
    done
    _exec_restore_file "$def" "$bak" "ufw-ipv6" >/dev/null 2>&1
    [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ] && [ "$(detect_ufw_ipv6_cfg "$def")" = "no" ] || _rok=no
    ufw disable >/dev/null 2>&1
    ufw --force enable >/dev/null 2>&1
    LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active' || _rok=no
    [ "$(detect_ufw_input_jump_state v4)" = "ok" ] || _rok=no
    case "$boot_was" in
      enabled) systemctl enable ufw >/dev/null 2>&1 ;;
      disabled) systemctl disable ufw >/dev/null 2>&1 ;;
    esac
    [ "$(systemctl is-enabled ufw 2>/dev/null | head -n1)" = "$boot_was" ] || _rok=no
    local old_ifs2="${IFS-$' \t\n'}"; IFS=','
    # shellcheck disable=SC2206
    local -a plist2=($ports)
    IFS="$old_ifs2"
    for p in "${plist2[@]}"; do
      p=$(printf '%s' "$p" | tr -d ' ')
      _exec_is_number "$p" || continue
      case "$(_exec_ufw_allow_class "$p" tcp)" in anywhere|restricted-only) ;; *) _rok=no ;; esac
    done
    if [ "$_rok" = "yes" ]; then
      _exec_ufw_ipv6_guard_cancel || _rok=no
    fi
    if [ "$_rok" = "yes" ]; then
      _EXEC_UFW_IPV6_ENABLE_DETAIL="IPV6 自动打开核对没过（$fail_reasons），已恢复原样（本次新增 exact 规则已删并复验、IPV6=no、UFW active、SSH IPv4 放行已复验、开机自启恢复 $boot_was），中止本步"
    else
      _EXEC_UFW_IPV6_ENABLE_DETAIL="严重：IPV6 自动打开核对没过（$fail_reasons）且恢复原样未完全验证${_residue:+（残留：$_residue）}，切换保护 timer 保留、到点会再恢复原样，不要关当前窗口，手动核对 ufw status numbered 与 /etc/default/ufw"
    fi
    echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
    return 1
  fi
  if ! _exec_ufw_ipv6_guard_cancel; then
    _EXEC_UFW_IPV6_ENABLE_DETAIL="IPV6=yes 已生效且核对通过，但切换保护 timer 取消未验证：它到点会把 IPV6 恢复成原样并重新 enable UFW，不要关当前窗口，等它恢复后重跑本步"
    echo "$_EXEC_UFW_IPV6_ENABLE_DETAIL。" >&2
    _exec_hist "ufw" "warn" "IPV6 已改开但 guard 取消未验证，保留状态"
    return 1
  fi
  _EXEC_UFW_IPV6_ENABLE_DETAIL="IPV6=yes 已生效，disable/enable 后核对通过：UFW active、入站默认拒绝、SSH $ports 双栈放行、开机自启由 $boot_was 变为 enabled"
  echo "已自动改开 UFW IPV6 开关（IPV6=yes，旧文件已备份），$_EXEC_UFW_IPV6_ENABLE_DETAIL。"
  _exec_hist "ufw" "ipv6-on" "active 路径 IPV6=no 自动改开并核对双栈 $ports，自启 $boot_was->enabled"
  return 0
}

# 预览：将保留的端口清单。只预览不接管时也展示，让用户逐个核对业务
_exec_ufw_preview() {
  local _ipv6_note; _ipv6_note=$(_exec_ufw_ipv6_preview_text "$(_d D_SSH_PORTS unknown)")
  [ -n "$_ipv6_note" ] && echo "  $_ipv6_note"
  echo "  将放行保留：SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")"
  local _extra; _extra=$(_exec_ufw_extra_listeners)
  case "$_extra" in
    none) echo "  SSH 之外没有其他对外监听端口。" ;;
    unknown) echo "  SSH 之外是否还有监听：无法确认。" ;;
    *) echo "  其他正在监听的端口：$_extra（监听不等于要公开；没选上的端口会被拦在外面，需要公开的在自定义里逐个写明）" ;;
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
  _exec_detail "情况没核对清楚，防火墙这步先不启用：$1。先把这些确认清楚再重跑，免得把自己或业务关在门外（云安全组是另一道门，机器里改不了）"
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
_EXEC_UFW_RULES_BAK_USER=""; _EXEC_UFW_RULES_BAK_USER6=""; _EXEC_UFW_RULES_BAK_DEF=""
_EXEC_UFW_BOOT_WAS=""; _EXEC_UFW_WAS_ACTIVE=""
_exec_ufw_rules_snapshot() {
  # 启用前快照 user/user6 规则文件+/etc/default/ufw（默认策略在
  # 这里，D9）+开机自启原状，回滚时精确恢复（不留本次新增规则）
  _EXEC_UFW_RULES_BAK_USER=""; _EXEC_UFW_RULES_BAK_USER6=""; _EXEC_UFW_RULES_BAK_DEF=""
  _EXEC_UFW_BOOT_WAS=$(systemctl is-enabled ufw 2>/dev/null | head -n1)
  case "$_EXEC_UFW_BOOT_WAS" in enabled|disabled|masked) ;; *) _EXEC_UFW_BOOT_WAS=unknown ;; esac
  if [ -f "$(sysroot_path /etc/default/ufw)" ]; then
    _exec_backup_or_stop "$(sysroot_path /etc/default/ufw)" "ufw-rules" || return 1
    _EXEC_UFW_RULES_BAK_DEF="$_EXEC_BACKUP_RESULT"
  else
    _EXEC_UFW_RULES_BAK_DEF="none"
  fi
  local f
  for f in user.rules user6.rules; do
    if [ -f "$(sysroot_path "/etc/ufw/$f")" ]; then
      _exec_backup_or_stop "$(sysroot_path "/etc/ufw/$f")" "ufw-rules" || return 1
      if [ "$f" = "user.rules" ]; then _EXEC_UFW_RULES_BAK_USER="$_EXEC_BACKUP_RESULT"; else _EXEC_UFW_RULES_BAK_USER6="$_EXEC_BACKUP_RESULT"; fi
    else
      if [ "$f" = "user.rules" ]; then _EXEC_UFW_RULES_BAK_USER="none"; else _EXEC_UFW_RULES_BAK_USER6="none"; fi
    fi
  done
  return 0
}
_exec_ufw_rules_restore() {
  local ok=yes f bak
  for f in user.rules user6.rules; do
    if [ "$f" = "user.rules" ]; then bak="$_EXEC_UFW_RULES_BAK_USER"; else bak="$_EXEC_UFW_RULES_BAK_USER6"; fi
    [ -n "$bak" ] || continue
    if [ "$bak" = "none" ]; then
      rm -f "$(sysroot_path "/etc/ufw/$f")" 2>/dev/null
      [ ! -e "$(sysroot_path "/etc/ufw/$f")" ] || ok=no
    elif _exec_restore_file "$(sysroot_path "/etc/ufw/$f")" "$bak" "ufw-rules"; then
      [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ] || ok=no
    else
      ok=no
    fi
  done
  if [ -n "${_EXEC_UFW_RULES_BAK_DEF:-}" ]; then
    if [ "$_EXEC_UFW_RULES_BAK_DEF" = "none" ]; then
      rm -f "$(sysroot_path /etc/default/ufw)" 2>/dev/null
      [ ! -e "$(sysroot_path /etc/default/ufw)" ] || ok=no
    elif _exec_restore_file "$(sysroot_path /etc/default/ufw)" "$_EXEC_UFW_RULES_BAK_DEF" "ufw-rules"; then
      [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ] || ok=no
    else
      ok=no
    fi
  fi
  # 恢复开机自启原状；masked 不自动 unmask，unknown 不猜
  case "${_EXEC_UFW_BOOT_WAS:-}" in
    enabled) systemctl enable ufw >/dev/null 2>&1; [ "$(systemctl is-enabled ufw 2>/dev/null | head -n1)" = "enabled" ] || ok=no ;;
    disabled) systemctl disable ufw >/dev/null 2>&1; [ "$(systemctl is-enabled ufw 2>/dev/null | head -n1)" = "disabled" ] || ok=no ;;
    masked) [ "$(systemctl is-enabled ufw 2>/dev/null | head -n1)" = "masked" ] || ok=no ;;
  esac
  _EXEC_UFW_RULES_BAK_USER=""; _EXEC_UFW_RULES_BAK_USER6=""; _EXEC_UFW_RULES_BAK_DEF=""
  [ "$ok" = "yes" ]
}
_exec_ufw_rollback_disable() {
  # D2：原 UFW 已启用/状态 unknown 时绝不 disable（会关掉用户原有
  # 防火墙）；只恢复规则文件并明说。确证原未启用才关闭并验证。
  if [ "${_EXEC_UFW_WAS_ACTIVE:-}" = "yes" ] || [ "${_EXEC_UFW_WAS_ACTIVE:-}" = "unknown" ]; then
    if _exec_ufw_rules_restore; then
      _EXEC_STEP_FAIL_CLASS="partial"
      echo "UFW 原状态为 $([ "$_EXEC_UFW_WAS_ACTIVE" = yes ] && echo 已启用 || echo 无法确认)，未关闭 UFW，规则已恢复启用前原样；请手动核对 ufw status。"
    else
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
      echo "UFW 原状态为 $([ "$_EXEC_UFW_WAS_ACTIVE" = yes ] && echo 已启用 || echo 无法确认)，未关闭 UFW，规则恢复未完全确认；不要关当前窗口，手动核对 ufw status。"
    fi
    _exec_ufw_timer_cancel || true
    _exec_ufw_ipv6_restore || true
    return 0
  fi
  # 仅当前确证 active 才 disable：已 inactive 时再 disable 会把
  # 外来默认策略改回 ACCEPT（拆掉原有防护），跳过只核验；状态
  # unknown 同样不 disable（读不到不等于 active），标未确认。
  local _rb_cur=unknown _rb_disabled=no
  if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then _rb_cur=active
  elif LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then _rb_cur=inactive; fi
  if [ "$_rb_cur" = "active" ]; then
    ufw disable >/dev/null 2>&1 || true
    _rb_disabled=yes
  fi
  if [ "$_rb_cur" != "unknown" ] && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then
    if _exec_ufw_rules_restore; then
      local _rb_ok=yes
      _exec_ufw_timer_cancel || _rb_ok=no
      _exec_ufw_ipv6_restore || _rb_ok=no
      if [ "$_rb_ok" = "yes" ]; then
        _EXEC_STEP_FAIL_CLASS="restored"
        if [ "$_rb_disabled" = "yes" ]; then
          echo "UFW 已关闭并验证未启用，规则已恢复到启用前原样并核对。"
        else
          echo "UFW 本来就未启用，未执行 disable（避免改动原有默认策略），已验证未启用，规则已恢复到启用前原样并核对。"
        fi
      else
        _EXEC_STEP_FAIL_CLASS="partial"
        echo "UFW 已验证未启用（$([ "$_rb_disabled" = "yes" ] && echo 已关闭 || echo 本来就未启用、未执行 disable)）、规则已恢复；但安全网取消或 IPV6 配置恢复未完全确认（部分修改保留），请核对。"
      fi
    else
      _EXEC_STEP_FAIL_CLASS="partial"
      echo "UFW 已验证未启用（$([ "$_rb_disabled" = "yes" ] && echo 已关闭 || echo 本来就未启用、未执行 disable)）；但规则恢复未完全确认，本次写入的规则可能还留在配置里（部分修改保留），下次启用前请核对 ufw status。"
    fi
  else
    _EXEC_STEP_FAIL_CLASS="unconfirmed"
    echo "恢复结果未确认：UFW 当前状态无法确认（未执行 disable，避免误改原有默认策略），请不要关这个窗口，先确认 SSH 还能登录并手动 ufw status 核对。"
  fi
}

# UFW 限时回退：启用前挂 10 分钟 ufw disable timer（复用 SSH 安全网
# 的注册后验证机制）。现有连接靠 conntrack 不会立刻断，锁死会在下一次
# 新连接暴露，所以必须新终端验证后才取消。返回 0 已验证，1 调度/验证
# 失败，2 无 systemd-run。unit 名记在 _EXEC_UFW_TIMER_UNIT。
_EXEC_UFW_TIMER_UNIT=""
_exec_ufw_timed_disable() {
  # 口径：调用方挂网前必须按实际 ufw status 写 _EXEC_UFW_WAS_ACTIVE
  # （yes=原已启用/no=确证原未启用/unknown=读不到）。本函数只读
  # 这一个值裁决：只有显式 no 才自动 disable；yes 不关闭；
  # unknown/空/其他陈旧值一律按 unknown 不关闭，绝不把没写过
  # 或上次事务残留的值当 no。
  local unit state hist restore_cmd was_active="${_EXEC_UFW_WAS_ACTIVE:-unknown}"
  case "$was_active" in yes|no|unknown) ;; *) was_active=unknown ;; esac
  _EXEC_UFW_TIMER_UNIT=""
  if ! _exec_has_systemd_run; then return 2; fi
  unit="vpsdazi-ufw-restore-$(TZ=Asia/Shanghai date '+%Y%m%d%H%M%S')-$$"
  hist="$(state_dir)/history.log"
  local _fired; _fired="$(state_dir)/ufw-disable.state.${unit}.fired"
  rm -f "$(state_dir)/ufw-disable.state".*.fired 2>/dev/null || true
  # D2：原已启用/unknown 不 disable；确证原未启用才自动关闭。
  # B3：触发先落 fired 标记，取消/核查能分辨已触发与未触发。
  if [ "$was_active" = "yes" ]; then
    restore_cmd="touch '$_fired' 2>/dev/null; if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then _v=verified; rm -f '$(state_dir)/ufw-disable.state'; else _v=unverified; fi; printf '%s|ufw|timed-restore-fired|自动回退核验（原已启用不关闭）：%s\\n' \"\$(TZ=UTC date '+%Y-%m-%dT%H:%M:%SZ')\" \"\$_v\" >> '$hist' 2>/dev/null || true"
  elif [ "$was_active" = "unknown" ]; then
    restore_cmd="touch '$_fired' 2>/dev/null; _v=unverified; printf '%s|ufw|timed-restore-fired|自动回退未执行：UFW 原状态无法确认，不关闭\\n' \"\$(TZ=UTC date '+%Y-%m-%dT%H:%M:%SZ')\" >> '$hist' 2>/dev/null || true"
  else
    # 仅触发时确证 active 才 disable：已 inactive 再 disable 会把
    # 外来默认策略改回 ACCEPT；unknown 不 disable 且核验 unverified。
    restore_cmd="touch '$_fired' 2>/dev/null; if LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then ufw disable; fi; if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then _v=verified; rm -f '$(state_dir)/ufw-disable.state'; else _v=unverified; fi; printf '%s|ufw|timed-restore-fired|自动关闭 UFW 核验：%s\\n' \"\$(TZ=UTC date '+%Y-%m-%dT%H:%M:%SZ')\" \"\$_v\" >> '$hist' 2>/dev/null || true"
  fi
  local deadline=$(( $(date +%s) + 600 ))
  if ! systemd-run --collect --on-active=10min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
    echo "警告：UFW 自动回退调度失败，没有安全网。"
    _exec_safety_arm_abort "$unit" "ufw" "UFW 自动回退调度失败" \
      "$(state_dir)/ufw-disable.state" "$restore_cmd" "$deadline" "schedule" "action=ufw-restore" "was_active=$was_active"
    return 1
  fi
  state=$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n 1)
  if [ "$state" != "active" ]; then
    echo "警告：UFW 自动回退 timer 注册后验证不存在（状态：${state:-无法确认}），等于没有安全网。"
    _exec_safety_arm_abort "$unit" "ufw" "UFW 自动回退 timer 注册后验证不存在（状态：${state:-无法确认}）" \
      "$(state_dir)/ufw-disable.state" "$restore_cmd" "$deadline" "verify" "action=ufw-restore" "was_active=$was_active"
    return 1
  fi
  # 落盘 state+回读核验（同 SSH 安全网）：失败停手取消 timer、不启用
  if ! _exec_safety_state_write "$(state_dir)/ufw-disable.state" "$unit" \
      "$deadline" "$restore_cmd" "action=ufw-restore" "was_active=$was_active"; then
    _EXEC_UFW_TIMER_UNIT=""
    _exec_safety_arm_abort "$unit" "ufw" "安全网状态写入/回读核验失败" \
      "$(state_dir)/ufw-disable.state" "$restore_cmd" "$deadline" "state" "action=ufw-restore" "was_active=$was_active"
    return 1
  fi
  if ! _exec_safety_boot_install; then
    _EXEC_UFW_TIMER_UNIT=""
    _exec_safety_arm_abort "$unit" "ufw" "安全网开机检查未验证（重启后自动关闭可能不执行）" \
      "$(state_dir)/ufw-disable.state" "$restore_cmd" "$deadline" "boot" "action=ufw-restore" "was_active=$was_active"
    return 1
  fi
  _EXEC_UFW_TIMER_UNIT="$unit"
  case "$was_active" in
    yes) echo "安全网已启动并验证存在（含开机检查）：UFW 原已启用，10 分钟后只核验仍启用、不关闭。" ;;
    no) echo "安全网已启动并验证存在（含开机检查）：10 分钟后会自动关闭 UFW。" ;;
    *) echo "安全网已启动并验证存在（含开机检查）：UFW 原状态无法确认，10 分钟后不自动关闭，只记录未执行。" ;;
  esac
  _exec_hist "ufw" "timed-restore" "UFW 限时回退已调度并验证（$unit，原状态 $was_active）"
  return 0
}

_exec_ufw_timer_cancel() {
  local rc statefile
  [ -n "${_EXEC_UFW_TIMER_UNIT:-}" ] || return 0
  statefile="$(state_dir)/ufw-disable.state"
  # fired 标记在 = 自动关闭已触发（状态文件可能已自清），返回 2
  # 不冒充取消成功（同 SSH 安全网取消口径）
  if [ -e "${statefile}.${_EXEC_UFW_TIMER_UNIT}.fired" ]; then
    rc=2
  elif [ -f "$statefile" ]; then
    _exec_safety_cancel_state "$statefile"; rc=$?
  elif _exec_safety_timer_cancelled_verified "$_EXEC_UFW_TIMER_UNIT"; then
    rc=0
  elif [ "$(_exec_safety_unit_state "${_EXEC_UFW_TIMER_UNIT}.service")" = "active" ]; then
    rc=2
  else
    rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    _exec_hist "ufw" "timed-restore-cancelled" "取消自动回退并验证已停、状态已删（$_EXEC_UFW_TIMER_UNIT）"
    _EXEC_UFW_TIMER_UNIT=""
    [ "${_EXEC_SAFETY_BOOT_CLEANUP:-yes}" = "yes" ] \
      || echo "提醒：开机检查服务清理未验证，状态可敲 vpsdazi doctor 查看。" >&2
    return 0
  fi
  _EXEC_SAFETY_NET_UNVERIFIED="yes"
  if [ "$rc" -eq 2 ]; then
    echo "警告：自动关闭 UFW 已经触发，取消来不及；状态保留，看 vpsdazi doctor / history。"
  else
    echo "警告：取消 UFW 自动回退失败或验证未通过，timer 可能还在。$(_exec_safety_cancel_hint ufw)。"
  fi
  [ "$rc" -eq 2 ] && return 2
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
    lines=$(grep -E '^### tuple|^-A ' "$p" 2>/dev/null)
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
  echo "  已保存的 UFW 规则共 ${n} 条（含系统默认规则和 IPv6，启用后一并生效；不是业务端口数，原始规则手动看 /etc/ufw/*.rules）。"
}

# 已保存规则异常扫描（启用后一并生效，规则核对不能只看本次放行）：
# 1) user/user6 已保存 DENY/REJECT 规则；2) before/after 自定义
# DROP/REJECT 拦截（库存 INVALID 包 DROP 不算）；3) 来源限定拒绝
# 覆盖 SSH 端口（status 的 DENY/REJECT 行、保存的 -s ... -j DROP）。
# 命中任一输出异常说明（调用方保留安全网走第二连接验证）；
# 简单场景（只有放行+库存规则）输出空，仍自动生效不验证。
_exec_ufw_saved_anomalies() { # ssh_ports_csv [status_out]
  local ports="$1" status_out="${2:-}" out="" f p
  for f in user.rules user6.rules; do
    p=$(sysroot_path "/etc/ufw/$f")
    if [ -r "$p" ] && grep -Eq '^### tuple ### (deny|reject) ' "$p" 2>/dev/null; then
      out="${out:+$out、}已保存规则含 DENY/REJECT（$f，启用后一并生效）"
      break
    fi
  done
  for f in before.rules after.rules before6.rules after6.rules; do
    p=$(sysroot_path "/etc/ufw/$f")
    # 库存默认拦截不算自定义（真机 Debian 13 实测）：INVALID 丢弃、
    # ufw-not-local 链、IPv6 rt-type 0 源路由丢弃，都是 UFW 出厂规则。
    if [ -r "$p" ] && grep -E '^-A .* -j (DROP|REJECT)( |$)' "$p" 2>/dev/null \
         | grep -v -- '--ctstate INVALID' \
         | grep -v '^-A ufw-not-local ' \
         | grep -vq -- '--rt-type 0'; then
      out="${out:+$out、}$f 有自定义拦截规则（DROP/REJECT，排在用户规则前后）"
      break
    fi
  done
  local _ssh_deny=""
  if [ -n "$status_out" ]; then
    _ssh_deny=$(printf '%s\n' "$status_out" | awk -v ports=",$ports," '
      { line=$0; sub(/[[:space:]]#.*$/, "", line); $0=line
        sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", line); $0=line
        act=""; for (i=1;i<=NF;i++) if ($i=="DENY" || $i=="REJECT") { act=$i; if ($(i+1)=="OUT" || $(i+1)=="FWD") act=""; break }
        if (act=="") next
        tgt=$1; sub(/\/(tcp|udp)$/, "", tgt)
        if (tgt=="OpenSSH" || tgt=="ssh") tgt="22"
        if (index(ports, "," tgt ",") > 0) { print "yes"; exit } }')
  fi
  if [ -z "$_ssh_deny" ]; then
    for f in user.rules user6.rules before.rules after.rules before6.rules after6.rules; do
      p=$(sysroot_path "/etc/ufw/$f")
      [ -r "$p" ] || continue
      if awk -v ports=",$ports," '
        /^-A / && / -s / && / -j (DROP|REJECT)( |$)/ {
          if (match($0, /--dports? [0-9,]+/)) {
            d=substr($0, RSTART, RLENGTH); sub(/--dports? /, "", d)
            n=split(d, a, ","); for (i=1;i<=n;i++) if (index(ports, "," a[i] ",") > 0) { found=1 }
          }
        }
        END { exit !found }' "$p" 2>/dev/null; then
        _ssh_deny="yes"; break
      fi
    done
  fi
  [ -n "$_ssh_deny" ] && out="${out:+$out、}有拒绝规则覆盖 SSH 端口 $ports（可能只拦某些来源，当前连接没事不代表新连接能进）"
  printf '%s' "$out"
}

# 防火墙两层说明（第 7 步屏与单独调用共用）：云安全组在最外层、
# UFW 在机器里面；Fail2ban 是第 9 步盯登录日志的，不在这步讲。
_exec_ufw_layers_text() {
  echo ""
  _exec_print_subhead "防火墙分两层，先分清再选" 2
  echo ""
  _exec_print_title "第一层云安全组（最外层）" 4
  _exec_print_dim "在云厂商控制台里管，流量进机器之前先过它，机器里面改不了它。大厂云防火墙本身就很好用，只用它管端口也可以；两边都开的话，每个端口要在两边都放行。搞不懂选哪层，先问一句你常用的 AI 再选。" 4
  echo ""
  _exec_print_title "第二层 UFW（机器里面）" 4
  _exec_print_dim "这一步管的就是它。若还使用外部防火墙或路由器，外网访问的端口也需要在对应位置允许；不修改外部设备，已有访问限制应保留。" 4
}

# 放行四选一（6.1.0 定版）：[1]SSH实际端口+80/443 推荐回车
# [2]只SSH [3]SSH+自定义TCP/UDP [4]跳过。不自动放行扫描到的
# 监听端口；已有业务不设回车默认、明确选才执行。
# 结果写 _EXEC_UFW_CHOICE=web|ssh|custom|skip，
# 自定义清单写 _EXEC_UFW_CUSTOM（逗号分隔 端口/tcp|udp，已校验去重）。
# EOF/非交互按跳过。
# $1=SSH 端口 $2=其他监听清单 $3=business yes/no
_EXEC_UFW_CHOICE=""
_EXEC_UFW_CUSTOM=""
_exec_ufw_parse_custom() { # 输入串 -> 输出规范清单，非法返回1
  local raw="$1" tok port proto out="" seen=","
  raw=$(printf '%s' "$raw" | sed 's/，/,/g' | tr -d ' ')
  [ -n "$raw" ] || return 1
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  set -f
  # shellcheck disable=SC2206
  local -a toks=($raw)
  set +f
  IFS="$old_ifs"
  for tok in "${toks[@]}"; do
    case "$tok" in
      */tcp) port=${tok%/tcp}; proto=tcp ;;
      */udp) port=${tok%/udp}; proto=udp ;;
      */*) return 1 ;;
      *) port=$tok; proto=tcp ;;
    esac
    case "$port" in ''|*[!0-9]*) return 1 ;; esac
    # 去前导零后校验范围
    port=$(printf '%s' "$port" | sed 's/^0*//'); [ -n "$port" ] || port=0
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    case "$seen" in *",$port/$proto,"*) continue ;; esac
    seen="$seen$port/$proto,"
    out="${out:+$out,}$port/$proto"
  done
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}
_exec_ufw_prompt_choice() {
  local ports="$1" extra="$2" business="${3:-no}" ans
  _EXEC_UFW_CUSTOM=""
  _exec_ufw_layers_text
  local _ipv6_note; _ipv6_note=$(_exec_ufw_ipv6_preview_text "$ports")
  [ -n "$_ipv6_note" ] && { echo ""; _exec_print_notice "$_ipv6_note" 2; }
  echo ""
  case "$extra" in
    none) _exec_print_dim "现在对外监听的只有 SSH $ports，没有其他业务端口。" 2 ;;
    unknown) _exec_print_notice "SSH 之外是否还有监听无法确认。" 2 ;;
    *) _exec_print_dim "现在正在监听的端口：SSH $ports，其他 $extra。监听不等于要公开；本次没选上、且没有已保存放行规则的端口会被拦在外面，已保存的规则启用后一并生效。需要公开的在自定义里逐个写明。" 2 ;;
  esac
  if ! command -v ufw >/dev/null 2>&1; then
    echo ""
    _exec_print_dim "本机还没装 UFW，选启用会先自动安装再启用。" 2
  fi
  echo ""
  _exec_print_dim "启用后入站默认拒绝、出站默认放行。程序会先写放行规则、启用后逐项核对，核对全过才正式生效（不用再开新连接验证）；核对有异常会保留 10 分钟安全网。" 2
  echo ""
  if [ -n "${_EXEC_CLOUD_SSH_CONFIRMED_PORT:-}" ] && case ",$ports," in *",$_EXEC_CLOUD_SSH_CONFIRMED_PORT,"*) true ;; *) false ;; esac; then
    _exec_print_notice "SSH 端口 $_EXEC_CLOUD_SSH_CONFIRMED_PORT 已在上一步确认云端放行；选带 80/443 或自定义时，在同一处新增放行这些端口。" 2
  else
    _exec_print_notice "云安全组也要放行所选端口（SSH $ports；选带 80/443 或自定义时，那些端口在同一处一并放行）。云安全组程序查不到，需你在控制台核对。" 2
    _exec_cloud_guide_print "${ports%%,*}" strip-return
  fi
  case ",$ports," in
    *,22,*) ;;
    *) _exec_cloud_web_ssh_warn_print "${ports%%,*}" ;;
  esac
  echo ""
  local -a _opts=() _vals=()
  _opts=("开启防火墙，放行 SSH $ports + 80/443（网站端口）" "开启防火墙，只放行 SSH $ports" "开启防火墙，放行 SSH $ports + 自定义端口" "跳过这步，不设置")
  _vals=(web ssh custom skip)
  while true; do
    local i
    for i in 0 1 2 3; do
      if [ "$business" = "yes" ]; then
        _exec_print_option $((i + 1)) "${_opts[$i]}"
      elif [ "$i" -eq 0 ]; then
        _exec_print_option 1 "${_opts[$i]}（推荐，回车选它）" recommended
      else
        _exec_print_option $((i + 1)) "${_opts[$i]}"
      fi
    done
    if [ "$business" = "yes" ]; then
      _exec_prompt '  这台机器已有业务，请明确输入选项数字 [1-4]（回车不默认启用，d 查看详情）：'
    else
      _exec_prompt '  请选择 [1-4]（回车默认 1，d 查看详情）：'
    fi
    if ! _exec_is_tty || ! _exec_read_line; then _EXEC_UFW_CHOICE="skip"; echo "（已取消，按跳过这步处理）"; return 0; fi
    ans="$_EXEC_READ_ANS"
    case "$ans" in
      '')
        if [ "$business" = "yes" ]; then
          echo "  已有业务不设回车默认：请明确输入 1、2、3 或 4。"
          continue
        fi
        _EXEC_UFW_CHOICE="web"; return 0 ;;
      d|D) _exec_print_labeled "检测详情" "$(_exec_step_evidence 7)"; _exec_print_labeled '作用' "$(_exec_step_purpose 7)"; _exec_print_labeled '提醒' "$(_exec_step_risk 7)" ;;
      n|N|no|NO) _EXEC_UFW_CHOICE="skip"; return 0 ;;
      1|2|4) _EXEC_UFW_CHOICE="${_vals[$((ans - 1))]}"; return 0 ;;
      3)
        while true; do
          echo "  输入要额外放行的端口，逗号分隔，可带协议：如 8080,53/udp,8443/tcp（不带协议按 tcp）。"
          echo "  这些端口将对所有来源开放。SSH $ports 会自动放行，不用重复写。回车=返回重选。"
          _exec_prompt '  自定义端口：'
          if ! _exec_read_line; then _EXEC_UFW_CHOICE="skip"; echo "（已取消，按跳过这步处理）"; return 0; fi
          ans="$_EXEC_READ_ANS"
          [ -n "$ans" ] || break
          local _parsed
          if _parsed=$(_exec_ufw_parse_custom "$ans"); then
            echo "  本次新增放行清单：SSH $ports/tcp + $_parsed（所有来源可连）；此前已保存的规则启用后一并生效，不在这份清单里不等于被拒绝。"
            _exec_prompt '  输入 y 确认启用，回车返回重选：'
            if ! _exec_read_line; then _EXEC_UFW_CHOICE="skip"; return 0; fi
            case "$_EXEC_READ_ANS" in
              y|Y|yes|YES) _EXEC_UFW_CUSTOM="$_parsed"; _EXEC_UFW_CHOICE="custom"; return 0 ;;
              *) break ;;
            esac
          else
            echo "  没看懂「$ans」：端口要是 1-65535 的数字，可带 /tcp 或 /udp，逗号分隔。重新输入，或回车返回。"
          fi
        done ;;
      *) if [ "$business" = "yes" ]; then echo "  没看懂「$ans」：已有业务请明确输入 1-4。"; else echo "  没看懂「$ans」：输入 1-4，或回车选 1。"; fi ;;
    esac
  done
}

# 已符合目标核对（编排 keep / 步内 already_ok / 续跑复核共用同一标准）：
# 只看检测缓存值不算，必须核对目标本身；unknown/读不到一律不通过。
# 失败原因写 _EXEC_TARGET_REASON，供文案明说缺哪项。
_EXEC_TARGET_REASON=""
_exec_step6_target_ok() {
  _EXEC_TARGET_REASON=""
  if [ "$(_d D_SSH_MATCH unknown)" = "yes" ]; then
    _EXEC_TARGET_REASON="SSH 有 Match 块改认证项，全局值评估不了每用户实际方式"; return 1
  fi
  if [ "$(_d D_SSH_MATCH unknown)" = "unknown" ]; then
    _EXEC_TARGET_REASON="SSH Match/外部 Include 证据不完整，无法确认没有 Match 改认证项，不当已符合"; return 1
  fi
  if [ "$(_d D_SSH_PASSWORD unknown)" != "no" ]; then
    _EXEC_TARGET_REASON="密码登录未确认关闭（检测 $(_exec_zh "$(_d D_SSH_PASSWORD unknown)")）"; return 1
  fi
  if ! sshd -T 2>/dev/null | grep -qi '^passwordauthentication no'; then
    _EXEC_TARGET_REASON="有效配置 passwordauthentication 不是 no 或读不到"; return 1
  fi
  if ! _exec_kbd_disabled; then
    _EXEC_TARGET_REASON="键盘交互/挑战应答登录未确认关闭"; return 1
  fi
  if [ "$(_d D_SSH_PUBKEY unknown)" != "yes" ]; then
    _EXEC_TARGET_REASON="公钥登录未确认开启（检测 $(_exec_zh "$(_d D_SSH_PUBKEY unknown)")）"; return 1
  fi
  if ! sshd -T 2>/dev/null | grep -qi '^pubkeyauthentication yes'; then
    _EXEC_TARGET_REASON="有效配置 pubkeyauthentication 不是 yes 或读不到"; return 1
  fi
  if ! _exec_authorized_keys_has_key; then
    _EXEC_TARGET_REASON="authorized_keys 无有效公钥"; return 1
  fi
  if ! _exec_home_strictmodes_ok; then
    _EXEC_TARGET_REASON="家目录 $(_exec_target_home) 权限 ${_EXEC_HOME_MODE:-无法确认} 对组/其他人可写，StrictModes 会拒绝公钥登录（手动 chmod go-w $(_exec_target_home)）"; return 1
  fi
  return 0
}
_exec_step7_target_ok() {
  _EXEC_TARGET_REASON=""
  local ports p rc default_in ipv6_cfg anomalies
  ports=$(_d D_SSH_PORTS unknown)
  case "$ports" in ''|unknown|*[!0-9,]*) _EXEC_TARGET_REASON="SSH 端口无法确认"; return 1 ;; esac
  if [ "$(_d D_SSH_PORTS_CONFIDENCE unknown)" != "confirmed" ]; then
    _EXEC_TARGET_REASON="SSH 入口证据不完整"; return 1
  fi
  if [ "$(_d D_FW unknown)" != "ufw-active" ]; then
    _EXEC_TARGET_REASON="UFW 未确认启用（检测 $(_exec_zh "$(_d D_FW unknown)")）"; return 1
  fi
  if ! command -v ufw >/dev/null 2>&1 || ! LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
    _EXEC_TARGET_REASON="UFW 实际状态读不到或不是 active"; return 1
  fi
  # 服务被 disable 时 ufw enable 只当次生效、重启即失效（真机实测）
  if command -v systemctl >/dev/null 2>&1 && [ "$(systemctl is-enabled ufw 2>/dev/null | head -n1)" != "enabled" ]; then
    _EXEC_TARGET_REASON="UFW 服务未设开机自启，重启后防火墙会失效"; return 1
  fi
  default_in=$(LC_ALL=C ufw status verbose 2>/dev/null | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' | head -n1)
  case "$default_in" in deny|reject) ;; allow) _EXEC_TARGET_REASON="入站默认策略是 allow，等于没拦"; return 1 ;;
    *) _EXEC_TARGET_REASON="入站默认策略无法确认"; return 1 ;; esac
  ipv6_cfg=$(detect_ufw_ipv6_cfg "$(sysroot_path /etc/default/ufw)" 2>/dev/null)
  _exec_entry_invariant_check "$ports"; rc=$?
  if [ "$rc" -eq 1 ]; then
    _EXEC_TARGET_REASON="严重警告：UFW 已启用但 SSH ${_EXEC_UFW_SSH_DANGER}/tcp 无有效放行（或被 DENY/REJECT 遮蔽），新连接会被拦，有失联风险${_EXEC_ENTRY_DOCKER_NOTE:+。$_EXEC_ENTRY_DOCKER_NOTE}"
    return 1
  elif [ "$rc" -eq 2 ]; then
    _EXEC_TARGET_REASON="SSH 放行无法确认，不当已符合${_EXEC_ENTRY_DOCKER_NOTE:+。$_EXEC_ENTRY_DOCKER_NOTE}"
    return 1
  elif [ "$rc" -eq 3 ]; then
    _EXEC_TARGET_REASON="SSH ${_EXEC_UFW_SSH_RESTRICTED}/tcp 已有来源限定放行，保留限制不补全来源；不当 anywhere 已符合，须从被允许来源新连接验证${_EXEC_ENTRY_DOCKER_NOTE:+。$_EXEC_ENTRY_DOCKER_NOTE}"
    return 1
  fi
  # already_ok 是重启类判定：sysctl 禁用不跳 v6，只认内核缺失；
  # cfg unknown 在有/不明全局 IPv6 时不当已符合（无全局 IPv6
  # 时 v6 不相关，已有 v6 DENY 已由上方恒查覆盖）。
  if [ "$ipv6_cfg" = "unknown" ] && [ "$(_d D_IPV6_GLOBAL unknown)" != "no" ] && ! _exec_ipv6_kernel_disabled; then
    _EXEC_TARGET_REASON="UFW IPV6 开关无法确认（/etc/default/ufw 读不到 IPV6 设置），不当已符合"; return 1
  fi
  if [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ] && [ "$ipv6_cfg" != "yes" ] && ! _exec_ipv6_kernel_disabled; then
    _EXEC_TARGET_REASON="本机有全局 IPv6 但 UFW IPV6 开关未确认开启"; return 1
  fi
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a plist=($ports)
  IFS="$old_ifs"
  for p in "${plist[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_ufw_allow_in_anywhere "$p" tcp; rc=$?
    case "$rc" in
      0) ;;
      3) _EXEC_TARGET_REASON="严重警告：UFW 已启用但 SSH $p/tcp 被更靠前 DENY/REJECT 遮蔽，新连接会被拦，有失联风险"; return 1 ;;
      2) _EXEC_TARGET_REASON="SSH $p/tcp 放行规则读不到"; return 1 ;;
      *) if [ "$(_exec_ufw_allow_class "$p" tcp)" = "restricted-only" ]; then
           _EXEC_TARGET_REASON="SSH $p/tcp 已有来源限定放行，保留限制不补全来源；须从被允许来源新连接验证"; return 1
         fi
         _EXEC_TARGET_REASON="严重警告：UFW 已启用但 SSH $p/tcp 无入站 ALLOW Anywhere，新连接会被拦，有失联风险"; return 1 ;;
    esac
    if { [ "$ipv6_cfg" = "yes" ] || [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ]; } && ! _exec_ipv6_kernel_disabled; then
      _exec_ufw_allow_in_anywhere "$p" tcp v6only; rc=$?
      case "$rc" in
        0) ;;
        3) _EXEC_TARGET_REASON="严重警告：UFW 已启用但 SSH $p/tcp IPv6 被 DENY/REJECT 遮蔽，新连接会被拦，有失联风险"; return 1 ;;
        2) _EXEC_TARGET_REASON="SSH $p/tcp IPv6 放行读不到"; return 1 ;;
        *) _EXEC_TARGET_REASON="严重警告：UFW 已启用但 SSH $p/tcp 无 IPv6 ALLOW Anywhere，新连接会被拦，有失联风险"; return 1 ;;
      esac
    fi
  done
  if ! _exec_ufw_saved_rules >/dev/null; then
    _EXEC_TARGET_REASON="UFW 已保存规则文件不可读"; return 1
  fi
  anomalies=$(_exec_ufw_saved_anomalies "$ports" "$(LC_ALL=C ufw status numbered 2>/dev/null)")
  if [ -n "$anomalies" ]; then
    _EXEC_TARGET_REASON="规则异常：$anomalies"; return 1
  fi
  return 0
}
# effective ignoreip 核对：期望 token 必须逐个出现在进程生效值里。
# 主机名 token 可能被 Fail2ban 解析成 IP：解析后 IP 在生效值里也算；
# 解析不了/生效值读不到 = 未确认，不冒充已验证。
_exec_f2b_effective_ignoreip() {
  command -v fail2ban-client >/dev/null 2>&1 || return 1
  local out
  out=$(fail2ban-client get sshd ignoreip 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  # 表头行「These IP addresses/networks are ignored:」不是地址，必须整行去掉，
  # 否则英文单词会漏进交接单ignoreip（真机实测）。
  printf '%s\n' "$out" | grep -v '^The jail' | grep -v '^These IP addresses' | tr -d "[]'" | tr ',' ' ' | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[A-Za-z0-9:][A-Za-z0-9.:_\/-]*$/) print $i}'
}
# IPv4 CIDR 规范化到网络地址：Fail2ban 生效值把 127.0.0.0/8 显示为
# 127.0.0.0/8（真机实测），逐字比对会误判未生效。非 IPv4 CIDR 原样返回。
_exec_cidr_network() {
  local ip=${1%/*} bits=${1##*/} o1 o2 o3 o4 n mask
  case "$1" in */*) ;; *) printf '%s\n' "$1"; return 0 ;; esac
  case "$bits" in ''|*[!0-9]*) printf '%s\n' "$1"; return 0 ;; esac
  [ "$bits" -le 32 ] || { printf '%s\n' "$1"; return 0; }
  IFS=. read -r o1 o2 o3 o4 <<EOF
$ip
EOF
  case "$o1$o2$o3$o4" in ''|*[!0-9]*) printf '%s\n' "$1"; return 0 ;; esac
  n=$(( (o1<<24) + (o2<<16) + (o3<<8) + o4 ))
  if [ "$bits" -eq 0 ]; then mask=0; else mask=$(( (0xFFFFFFFF << (32-bits)) & 0xFFFFFFFF )); fi
  n=$(( n & mask ))
  printf '%d.%d.%d.%d/%d\n' $(( (n>>24)&255 )) $(( (n>>16)&255 )) $(( (n>>8)&255 )) $(( n&255 )) "$bits"
}
_exec_f2b_ignoreip_verified() { # expected_tokens...；集合相等才过（D6）
  local eff tok resolved eff_norm e matched_norm="" 
  eff=$(_exec_f2b_effective_ignoreip) || return 1
  [ -n "$eff" ] || return 1
  eff_norm=""
  for e in $eff; do
    e=$(_exec_cidr_network "$e")
    case "
$eff_norm
" in *"
$e
"*) ;; *) eff_norm="${eff_norm:+$eff_norm
}$e" ;; esac
  done
  for tok in "$@"; do
    [ -n "$tok" ] || continue
    local _norm
    _norm=$(_exec_cidr_network "$tok")
    case "
$matched_norm
" in *"
$_norm
"*) continue ;; esac
    if printf '%s\n' "$eff_norm" | grep -Fxq "$_norm"; then
      eff_norm=$(printf '%s\n' "$eff_norm" | grep -Fxv "$_norm")
      matched_norm="${matched_norm:+$matched_norm
}$_norm"
      continue
    fi
    case "$tok" in
      *[!A-Za-z0-9._-]*|'') return 1 ;;
      *)
        resolved=$(getent hosts "$tok" 2>/dev/null | awk '{print $1}')
        [ -n "$resolved" ] || return 1
        local _found=0 _ip
        while IFS= read -r _ip; do
          [ -n "$_ip" ] || continue
          case "
$matched_norm
" in *"
$(_exec_cidr_network "$_ip")
"*) _found=1; continue ;; esac
          if printf '%s\n' "$eff_norm" | grep -Fxq "$(_exec_cidr_network "$_ip")"; then
            eff_norm=$(printf '%s\n' "$eff_norm" | grep -Fxv "$(_exec_cidr_network "$_ip")")
            matched_norm="${matched_norm:+$matched_norm
}$(_exec_cidr_network "$_ip")"
            _found=1
          fi
        done <<EOF2
$resolved
EOF2
        [ "$_found" -eq 1 ] || return 1 ;;
    esac
  done
  # 生效值多出期望之外的白名单 = 扩大，集合不等不过
  [ -z "$(printf '%s' "$eff_norm" | tr -d '[:space:]')" ]
}
_exec_step9_target_ok() {
  _EXEC_TARGET_REASON=""
  local ports p eff conf jail_ours=0
  ports=$(_d D_SSH_PORTS unknown)
  case "$ports" in ''|unknown|*[!0-9,]*) _EXEC_TARGET_REASON="SSH 端口无法确认"; return 1 ;; esac
  if [ "$(_d D_FAIL2BAN unknown)" != "active" ]; then
    _EXEC_TARGET_REASON="Fail2ban 未确认运行（检测 $(_exec_zh "$(_d D_FAIL2BAN unknown)")）"; return 1
  fi
  if [ "$(systemctl is-active fail2ban 2>/dev/null | head -n1)" != "active" ]; then
    _EXEC_TARGET_REASON="Fail2ban 服务实际状态不是 active 或读不到"; return 1
  fi
  if [ "$(systemctl is-enabled fail2ban 2>/dev/null | head -n1)" != "enabled" ]; then
    _EXEC_TARGET_REASON="Fail2ban 开机自启未确认"; return 1
  fi
  if ! command -v fail2ban-client >/dev/null 2>&1 || ! fail2ban-client status sshd >/dev/null 2>&1; then
    _EXEC_TARGET_REASON="查不到 sshd jail 状态"; return 1
  fi
  eff=$(_exec_f2b_effective_ports)
  if [ -z "$eff" ]; then
    _EXEC_TARGET_REASON="jail 有效覆盖端口读不到"; return 1
  fi
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a plist=($ports)
  IFS="$old_ifs"
  for p in "${plist[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    case ",$eff," in *",$p,"*) ;; *) _EXEC_TARGET_REASON="jail 有效端口 $eff 没盯当前 SSH 端口 $p"; return 1 ;; esac
  done
  conf=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  if [ -f "$conf" ] && grep -q '^# vpsdazi' "$conf" 2>/dev/null; then
    jail_ours=1
    local mr ft bt ig
    mr=$(fail2ban-client get sshd maxretry 2>/dev/null | tr -dc '0-9')
    ft=$(fail2ban-client get sshd findtime 2>/dev/null | tr -dc '0-9')
    bt=$(fail2ban-client get sshd bantime 2>/dev/null | tr -dc '0-9')
    if [ "$mr" != "10" ] || [ "$ft" != "600" ] || [ "$bt" != "3600" ]; then
      _EXEC_TARGET_REASON="防爆破参数不是温和档（${ft:-未知} 秒内 ${mr:-未知} 次失败封 ${bt:-未知} 秒）"; return 1
    fi
    ig=$(sed -n 's/^ignoreip = //p' "$conf" | head -n1)
    # shellcheck disable=SC2086
    if [ -n "$ig" ] && ! _exec_f2b_ignoreip_verified $ig; then
      _EXEC_TARGET_REASON="ignoreip与生效值集合不一致（配置 $ig）"; return 1
    fi
  fi
  # B5：封禁后端必须真验证能生效，unknown/contradicted 不当已符合
  local _ba="" _ba_state
  if [ "$jail_ours" = "1" ]; then
    _ba=$(sed -n 's/^[[:space:]]*banaction[[:space:]]*=[[:space:]]*//p' "$conf" | head -n1 | sed 's/[[:space:]]*$//')
    if [ "$(_exec_f2b_banaction_kind "$_ba")" = "multiport" ]; then
      _EXEC_TARGET_REASON="自管 jail banaction=$_ba 只封 SSH 端口，需迁移 allports 直接封 IP 全部端口"; return 1
    fi
  fi
  [ -n "$_ba" ] || _ba=$(_exec_f2b_actions | head -n1)
  if [ -z "$_ba" ]; then
    _EXEC_TARGET_REASON="Fail2ban 封禁动作读不到，无法确认封禁能生效"; return 1
  fi
  _ba_state=$(_exec_f2b_banaction_state "$_ba" "$ports")
  if [ "$_ba_state" != "verified" ]; then
    _EXEC_TARGET_REASON="Fail2ban 封禁方式 $_ba 未验证能生效（状态 $(_exec_zh "$_ba_state")），不当已符合"; return 1
  fi
  return 0
}

# 已保存 UFW 规则单族状态（user.rules/user6.rules 的 tuple 行）：
# anywhere=全来源放行，restricted=来源/目标限定放行，
# blocked=全来源拒绝在前，none=无相关规则。首条相关 tuple 裁决。
# covering 判定与 commands 分类器同口径：范围（8000:8010）、
# 多端口（22,80）、dport=any 都覆盖目标端口——范围/多端口的
# 受限规则判 restricted，绝不判 none 后补全来源 anywhere。
_exec_ufw_saved_acl_state() { # file port proto
  local f="$1"
  [ -f "$f" ] || { echo none; return 0; }
  [ -r "$f" ] || { echo unknown; return 0; }
  # 真机 tuple：### tuple ### allow tcp 22 ::/0 any ::/0 OpenSSH - in
  # （应用名在 src 后、dir 前，dir 可带 _接口 后缀如 in_eth0）；
  # 普通规则无应用字段 dir 紧跟 src。旧式 allow OpenSSH ::/0 any
  # ::/0 in 一并认。全来源须 dst/src 都是 any、sport=any、dir 恰
  # 为 in（带接口=受限，out/fwd 与入站无关跳过）。首匹配重叠与
  # 分类器同口径：受限 deny 完全覆盖/无法判定的后续受限 allow
  # 不算存活；只有受限 deny 无存活 allow 判 blocked（入口封死）。
  awk -v port="$2" -v proto="$3" "$_EXEC_UFW_OVERLAP_AWK"'
    function covers(dport,   n,parts,rp,i,seg) {
      if (dport=="any") return 1
      if (dport ~ /^[0-9]+$/) return (dport+0==port+0)
      if (dport ~ /^[0-9]+:[0-9]+$/) { split(dport, parts, ":"); return (parts[1]+0<=port+0 && port+0<=parts[2]+0) }
      if (dport ~ /,/) {
        n=split(dport, parts, ",")
        for (i=1;i<=n;i++) {
          seg=parts[i]
          if (seg ~ /^[0-9]+$/ && seg+0==port+0) return 1
          if (seg ~ /^[0-9]+:[0-9]+$/) { split(seg, rp, ":"); if (rp[1]+0<=port+0 && port+0<=rp[2]+0) return 1 }
        }
      }
      return 0
    }
    $1=="###" && $2=="tuple" && $3=="###" {
      act=$4; dst=""; src=""; dir=""; sport=""
      if (($5=="OpenSSH" || $5=="ssh") && port==22 && proto=="tcp") {
        dst=$6; sport=$7; src=$8; dir=$9
      } else if (($5==proto || $5=="any") && covers($6)) {
        dst=$7; sport=$8; src=$9
        if ($10=="in" || $10=="out" || $10=="fwd" || $10 ~ /^(in|out|fwd)_/) dir=$10
        else dir=$NF
      } else next
      if (dir=="out" || dir=="fwd" || dir ~ /^(out|fwd)_/) next
      iface=""; if (dir ~ /^in_/) { iface=substr(dir,4) }
      if (iface=="lo") next
      anywhere = (dir=="in") && (sport=="any") && \
        (src=="0.0.0.0/0" || src=="::/0") && (dst=="0.0.0.0/0" || dst=="::/0")
      if (act=="allow" || act=="limit") {
        if (anywhere) { print "anywhere"; found=1; exit }
        alive=1
        for (di=1;di<=nd;di++) if (ov_dims_covers(deny_src[di],deny_dst[di],deny_if[di],src,dst,iface)!=0) alive=0
        if (alive) { print "restricted"; found=1; exit }
        next
      }
      if (act=="deny" || act=="reject") {
        if (anywhere) { print "blocked"; found=1; exit }
        nd++; deny_src[nd]=src; deny_dst[nd]=dst; deny_if[nd]=iface
        seen_deny=1
      }
    }
    END { if (!found) print (seen_deny ? "blocked" : "none") }' "$f" 2>/dev/null || echo unknown
}

# 模块 2 UFW：已开不关、只提示放行必要关不必要（不动规则）；
# 没开则讲清两层后四选一放行（推荐 [1]：新机 SSH+80/443，有业务保留全部，跳过最后），挂安全网启用，规则核对全过直接生效、异常才第二连接验证。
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
  # D2 三态：实际 status 裁决，读不到=unknown 不被检测值降级；
  # ufw 未安装确证未启用。unknown 不启用不关闭，fail-closed。
  case "$status" in
    *"Status: active"*) was_active=1; _EXEC_UFW_WAS_ACTIVE=yes ;;
    *"Status: inactive"*) was_active=0; _EXEC_UFW_WAS_ACTIVE=no ;;
    *)
      if command -v ufw >/dev/null 2>&1; then
        _EXEC_UFW_WAS_ACTIVE=unknown
        _EXEC_STEP_STATE="blocked"
        _exec_detail "UFW 实际状态读不到（检测 $(_exec_zh "$(_d D_FW unknown)")），无法确认原状态，不启用也不关闭防误关原有防火墙；手动 ufw status 核对后再重跑"
        return 2
      fi
      was_active=0; _EXEC_UFW_WAS_ACTIVE=no ;;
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
    local _ipv6_note; _ipv6_note=$(_exec_ufw_ipv6_preview_text "$ports")
    [ -n "$_ipv6_note" ] && echo "$_ipv6_note"
    local _ipv6_rc=0
    _exec_ufw_ipv6_enable_active "$ports" || _ipv6_rc=$?
    if [ "$_ipv6_rc" -ne 0 ]; then
      _EXEC_STEP_STATE="unknown"
      _exec_detail "UFW 已启用，但 IPV6 自动打开未完成：${_EXEC_UFW_IPV6_ENABLE_DETAIL:-原因见上}。不冒充已验收，手动核对后重跑"
      _exec_hist "ufw" "ipv6-blocked" "${_EXEC_UFW_IPV6_ENABLE_DETAIL:-}"
      return 0
    fi
    _ipv6=$(detect_ufw_ipv6_cfg "$(sysroot_path /etc/default/ufw)")
    # active 路径同样全量异常收集：默认策略、SSH IPv4和IPv6两边 ALLOW、
    # DENY 遮蔽、已保存规则异常、IPv6 开关——任一异常不标已符合。
    if _exec_step7_target_ok; then
      _EXEC_STEP_STATE="already_ok"
      if { [ "$_ipv6" = "yes" ] || [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ]; } && ! _exec_ipv6_kernel_disabled; then
        _exec_detail "UFW 已开、入站默认拒绝，SSH $ports IPv4+IPv6 放行与规则异常已核对$(_exec_ipv6_disabled && echo '（当前 disable_ipv6=1，已保存 IPv6 规则一并核对，恢复后生效）')，保持现状，只放行实际需要的端口，不擅自扩大已有访问限制"
      elif _exec_ipv6_kernel_disabled; then
        _exec_detail "UFW 已开、入站默认拒绝，SSH $ports IPv4 放行与规则异常已核对（本机 IPv6 被内核参数禁用，未验 IPv6），保持现状，只放行实际需要的端口，不擅自扩大已有访问限制"
      else
        _exec_detail "UFW 已开、入站默认拒绝，SSH $ports IPv4 放行与规则异常已核对（本机无全局 IPv6 且 UFW IPV6 未开，未验 IPv6），保持现状，只放行实际需要的端口，不擅自扩大已有访问限制"
      fi
    else
      _EXEC_STEP_STATE="unknown"
      case "$_EXEC_TARGET_REASON" in
        严重警告*)
          # SSH 入口被封死：走一键补放行（交互确认、加后逐条验证、
          # 再过入口不变式）；补好也不标已验收，仍须新连接登录验证。
          if _exec_entry_fix_offer "$ports"; then
            _exec_detail "UFW 已启用，SSH 入口放行已补齐并核对规则；请另开终端真实登录一次确认，确认前不要关当前窗口。原目标核对：$_EXEC_TARGET_REASON"
          else
            _exec_detail "UFW 已启用，但 SSH 入口无有效放行且未补齐：$_EXEC_TARGET_REASON。不要关当前窗口，先放行当前 SSH 端口并另开终端验证能登录"
          fi
          ;;
        *)
          _exec_detail "UFW 已启用，但检查没通过：$_EXEC_TARGET_REASON。不冒充已验收、不擅自改现有规则，请按上面原因人工核对（ufw status verbose / ufw status numbered）"
          ;;
      esac
    fi
    _exec_hist "ufw" "keep" "已启用只提示，不动规则（目标核对：${_EXEC_TARGET_REASON:-通过}）"
    return 0
  fi
  # 外来默认策略守卫：UFW 未启用但 iptables/ip6tables INPUT/FORWARD/OUTPUT
  # 已是 DROP/REJECT（或读不到）时停手。回滚/安全网的 ufw disable 会
  # 把默认策略改回 ACCEPT，拆掉原有防护；不给四选一绕过，保持现有防火墙不变。
  # ufw 还没装时先不查：全新机可能连 iptables 命令都没有，装 ufw
  # 会带上它，挂网前复查仍会守卫；已装 ufw 时这里先拦免得白选。
  if command -v ufw >/dev/null 2>&1; then
    detect_ufw_foreign_policy_state inactive >/dev/null
    if [ "$DETECT_UFW_POLICY_STATE" != "ok" ]; then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "$DETECT_UFW_POLICY_DETAIL"
      _exec_hist "ufw" "blocked" "外来默认策略守卫拦截（$DETECT_UFW_POLICY_STATE）"
      return 2
    fi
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
    # 已知业务：四选一由用户明确选（不设回车默认），不自动放行监听端口
    _ufw_business=yes
    echo "  这台机器不是空机器，启用防火墙要先想清楚（下面需明确输入数字，不设回车默认）："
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
    ssh|web|custom) ;;
    skip)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "你选择跳过这步，UFW 不启用、保持现状（云安全组那层照常管端口，想开机器内这层重跑本步再选）"
      _exec_hist "ufw" "skip" "用户选暂不启用"
      return 2 ;;
    *)
      _EXEC_STEP_STATE="blocked"
      _exec_detail "放行选项不合法（$_ufw_choice），防火墙不启用"
      return 2 ;;
  esac
  if [ "$_ufw_choice" = "custom" ]; then
    local _custom_parsed
    if ! _custom_parsed=$(_exec_ufw_parse_custom "${_EXEC_UFW_CUSTOM:-}"); then
      _EXEC_STEP_STATE="blocked"
      _exec_detail "自定义端口清单不合法（${_EXEC_UFW_CUSTOM:-空}），防火墙不启用"
      return 2
    fi
    _EXEC_UFW_CUSTOM="$_custom_parsed"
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
  # 改失败拦截不启用；启用后下面核对IPv4和IPv6两边规则。
  # disabled guard：IPv6 当前禁用时不自动改开；sysctl 禁用时
  # 恢复后可能裸奔，下面 need_v6 记 unknown 走异常不冒充全过。
  local _ipv6_fix_skipped=no
  if [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ] && _exec_ipv6_disabled \
     && ! _exec_ipv6_kernel_disabled \
     && [ "$(detect_ufw_ipv6_cfg "$(sysroot_path /etc/default/ufw)" 2>/dev/null)" = "no" ]; then
    _ipv6_fix_skipped=yes
    echo "本机 IPv6 当前被 disable_ipv6=1 禁用，不自动改开 IPV6 开关；disable_ipv6 恢复后须重新运行改开并核对双栈，本次不标全通过。"
  fi
  if [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ] && ! _exec_ipv6_disabled; then
    local _ufw_def; _ufw_def=$(sysroot_path /etc/default/ufw)
    if [ -f "$_ufw_def" ] && [ "$(detect_ufw_ipv6_cfg "$_ufw_def")" = "no" ]; then
      local _dormant; _dormant=$(_exec_ufw_ipv6_dormant_anomaly "$ports")
      if [ -n "$_dormant" ]; then
        _EXEC_STEP_STATE="blocked"
        _exec_detail "沉睡 IPv6 规则异常（$_dormant），自动改开 IPV6 会让它生效，已停手不改开关、不启用 UFW；先手动核对 /etc/ufw/user6.rules、before6.rules、after6.rules"
        return 2
      fi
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
      echo "已把 UFW 的 IPV6 开关改开（IPV6=yes，旧文件已备份），启用后核对IPv4和IPv6两边规则。"
      _exec_hist "ufw" "ipv6-on" "IPV6=no 改 yes（有全局 IPv6）"
    fi
  fi
  # 挂网前复查外来默认策略：选端口/装包/改 IPV6 期间外部可能刚
  # 把 policy 改成 DROP，此时启用后回滚仍会拆掉它，停手并恢复 IPV6。
  detect_ufw_foreign_policy_state inactive >/dev/null
  if [ "$DETECT_UFW_POLICY_STATE" != "ok" ]; then
    _exec_ufw_ipv6_restore || true
    _EXEC_STEP_STATE="blocked"
    _exec_detail "$DETECT_UFW_POLICY_DETAIL"
    _exec_hist "ufw" "blocked" "挂网前外来默认策略守卫拦截（$DETECT_UFW_POLICY_STATE）"
    return 2
  fi
  if ! _exec_ufw_rules_snapshot; then
    _exec_ufw_ipv6_restore || true
    _EXEC_STEP_STATE="blocked"
    _exec_detail "UFW 规则文件备份失败，不启用（回滚无保障）"
    return 2
  fi
  _exec_ufw_timed_disable
  local timer_rc=$?
  if [ "$timer_rc" -ne 0 ]; then
    _exec_ufw_ipv6_restore || true
    _EXEC_STEP_STATE="blocked"
    _exec_detail "没有可信的限时自动回退安全网，拒绝启用 UFW（已尝试恢复 IPV6 原配置，恢复结果以上面输出为准，未验证时按警告手动核对）；先确认云控制台救援可用再人工启用"
    return 2
  fi
  if ! _exec_safety_still_armed "$(state_dir)/ufw-disable.state" 120; then
    _exec_ufw_ipv6_restore || true
    _EXEC_STEP_STATE="blocked"
    _exec_detail "安全网 timer 未确认仍挂着或剩余时间不足，写入前已停手，没有启用 UFW"
    _exec_ufw_timer_cancel || true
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
  if [ "$_ufw_choice" = "web" ]; then
    for p in 80/tcp 443/tcp; do
      case "$_allow_seen" in *",$p,"*) ;; *) allow_list+=("$p"); _allow_seen="${_allow_seen}$p," ;; esac
    done
  fi
  if [ "$_ufw_choice" = "custom" ]; then
    local _cp
    local _old_ifs2="${IFS-$' \t\n'}"; IFS=','
    # shellcheck disable=SC2206
    local -a _custom_arr=($_EXEC_UFW_CUSTOM)
    IFS="$_old_ifs2"
    for _cp in "${_custom_arr[@]}"; do
      _cp=$(printf '%s' "$_cp" | tr -d ' ')
      case "$_allow_seen" in *",$_cp,"*) ;; *) allow_list+=("$_cp"); _allow_seen="${_allow_seen}$_cp," ;; esac
    done
    echo "将一并放行自定义端口：$_EXEC_UFW_CUSTOM（所有来源可连）。"
  fi
  # 已有规则按族裁决（真 P0：已有 v4 缺 v6 时剔除端口会让 v6
  # 启用后被默认拒绝且核验被跳过）：任一族来源限定/拒绝在前，
  # 不扩大来源、不新增，走异常路径；缺族且另一族全来源放行时
  # 补放行（ufw allow 双族添加、已有族自动跳过不扩大）。
  local _saved_port _saved_proto _acl_v4 _acl_v6 _ufw_need_v6=no _ufw_v6_cfg
  local -a _filtered_allow=() _orig_allow=("${allow_list[@]}") _acl_states=()
  local _acl_anomalies=""
  _ufw_v6_cfg=$(detect_ufw_ipv6_cfg "$(sysroot_path /etc/default/ufw)" 2>/dev/null)
  # 落盘/启用成功类：只认内核缺失跳 v6，sysctl 禁用不跳；
  # cfg unknown 与全局不明记 unknown 走异常，不当不需要。
  if [ "${_ipv6_fix_skipped:-no}" = "yes" ]; then
    _ufw_need_v6=unknown
  elif { [ "$_ufw_v6_cfg" = "yes" ] \
       || [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ]; } && ! _exec_ipv6_kernel_disabled; then
    _ufw_need_v6=yes
  elif ! _exec_ipv6_kernel_disabled \
       && { [ "$(_d D_IPV6_GLOBAL unknown)" = "unknown" ] \
            || { [ "$_ufw_v6_cfg" = "unknown" ] && [ "$(_d D_IPV6_GLOBAL unknown)" = "yes" ]; }; }; then
    _ufw_need_v6=unknown
  fi
  for p in "${allow_list[@]}"; do
    _saved_port=${p%/*}; _saved_proto=${p#*/}
    _acl_v4=$(_exec_ufw_saved_acl_state "$(sysroot_path /etc/ufw/user.rules)" "$_saved_port" "$_saved_proto")
    _acl_v6=$(_exec_ufw_saved_acl_state "$(sysroot_path /etc/ufw/user6.rules)" "$_saved_port" "$_saved_proto")
    _acl_states+=("$_acl_v4/$_acl_v6")
    case "$_acl_v4/$_acl_v6" in
      *unknown*)
        _acl_anomalies="${_acl_anomalies:+$_acl_anomalies、}$p 已保存规则读不到（IPv4:$_acl_v4 IPv6:$_acl_v6），未补放行，须新连接验证"
        ;;
      *restricted*|*blocked*)
        _exec_print_dim "端口 $p 已有来源限制或拒绝规则（IPv4:$_acl_v4 IPv6:$_acl_v6），保留原访问限制，不扩大来源范围。" 2
        _acl_anomalies="${_acl_anomalies:+$_acl_anomalies、}$p 保留来源限制（IPv4:$_acl_v4 IPv6:$_acl_v6），未补全来源放行，须新连接验证"
        ;;
      anywhere/anywhere)
        _exec_print_dim "端口 $p IPv4+IPv6 已有全来源放行，保留不重复添加。" 2 ;;
      anywhere/*)
        if [ "$_ufw_need_v6" = "yes" ]; then
          _exec_print_dim "端口 $p 已有 IPv4 放行但缺 IPv6，补放行 IPv6（已有 IPv4 不扩大）。" 2
          _filtered_allow+=("$p")
        else
          _exec_print_dim "端口 $p 已有 IPv4 放行，本机不需 IPv6，保留不重复添加。" 2
        fi ;;
      */anywhere)
        _exec_print_dim "端口 $p 已有 IPv6 放行但缺 IPv4，补放行 IPv4（已有 IPv6 不扩大）。" 2
        _filtered_allow+=("$p") ;;
      *)
        _filtered_allow+=("$p") ;;
    esac
  done
  allow_list=("${_filtered_allow[@]}")
  if [ "${#allow_list[@]}" -eq 0 ]; then _allow_summary="保留已有规则（不新增、不扩大来源）"; else _allow_summary=$(printf '%s,' "${allow_list[@]}"); _allow_summary="${_allow_summary%,}"; fi
  _exec_print_line "本次放行清单：$_allow_summary。此前已保存的规则启用后一并生效，不在本清单不等于被拒绝；其余未放行的入站默认拒绝。云安全组也要放行这些端口。" 2
  for p in "${allow_list[@]}"; do
    local _ufw_err=""
    if ! _ufw_err=$(ufw allow "$p" 2>&1 >/dev/null); then
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_detail "放行 $p 失败，UFW 未启用，规则已尝试恢复启用前原样。UFW 原始报错：${_ufw_err:-无输出}。下一步：先按报错修好再重跑这步"
      _exec_hist "ufw" "fail" "ufw allow $p 失败，stderr：$_ufw_err"
      _exec_ufw_rules_restore || true
      _exec_ufw_timer_cancel || true
      _exec_ufw_ipv6_restore || true
      return 1
    fi
  done
  local _ufw_err=""
  if ! _ufw_err=$(ufw default deny incoming 2>&1 >/dev/null) || ! _ufw_err=$(ufw default allow outgoing 2>&1 >/dev/null); then
    _exec_ufw_rollback_disable
    _exec_detail "设置默认策略失败，已回滚并核验（结果 $_EXEC_STEP_FAIL_CLASS，以上面回滚输出为准）。UFW 原始报错：${_ufw_err:-无输出}。下一步：先按报错修好再重跑这步"
    _exec_hist "ufw" "rollback" "默认策略失败，恢复结果：$_EXEC_STEP_FAIL_CLASS，stderr：$_ufw_err"
    return 1
  fi
  local _boot_enable_ok=yes
  systemctl enable ufw >/dev/null 2>&1 || _boot_enable_ok=no
  if ! _ufw_err=$(ufw --force enable 2>&1 >/dev/null); then
    _exec_ufw_rollback_disable
    _exec_detail "启用 UFW 失败，已回滚并核验（结果 $_EXEC_STEP_FAIL_CLASS，以上面回滚输出为准）。UFW 原始报错：${_ufw_err:-无输出}。下一步：常见是规则文件损坏或内核模块缺失，先按报错修好再重跑这步，不要反复强开"
    _exec_hist "ufw" "rollback" "enable 失败，恢复结果：$_EXEC_STEP_FAIL_CLASS，stderr：$_ufw_err"
    return 1
  fi
  local status_out
  status_out=$(LC_ALL=C ufw status 2>/dev/null)
  if ! printf '%s\n' "$status_out" | grep -q 'Status: active'; then
    _exec_ufw_rollback_disable
    _exec_detail "验证失败：UFW 没有处于启用状态，已回滚并核验（结果 $_EXEC_STEP_FAIL_CLASS，以上面回滚输出为准）"
    _exec_hist "ufw" "rollback" "验证未 active，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  # INPUT 跳转核验：status active+ALLOW 行不证明规则被遍历
  # （手动删跳转后 enable 不补跳转，policy DROP 全断，真机实测）；
  # 缺失/读不到都回滚关闭，不靠新连接门假验证（跳转缺失时新连接
  # 可能因不设防而通、或因 policy DROP 全断，两种都不算生效）。
  local _jump_state; _jump_state=$(_exec_ufw_jump_state "$([ "$_ufw_need_v6" = "yes" ] && echo yes || echo no)")
  if [ "$_jump_state" != "ok" ]; then
    _exec_ufw_rollback_disable
    _exec_detail "验证失败：UFW 显示已启用，但 INPUT 跳转链核验未通过（$_jump_state，iptables -S INPUT 须有 -j ufw-before-input、ip6tables 须有 -j ufw6-before-input），status 的 ALLOW 行不被遍历，已回滚并核验防锁死（结果 $_EXEC_STEP_FAIL_CLASS，以上面回滚输出为准）。先手动核对 iptables/ip6tables -S INPUT 的跳转再重跑，不要反复强开"
    _exec_hist "ufw" "rollback" "INPUT跳转核验$_jump_state，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  # 启用后按族逐条核验全部所选端口（含已有规则端口，不因剔除
  # 清单跳过核验）：来源限定/拒绝的走异常不回滚，其余任一族
  # 缺失/被遮蔽立即回滚关闭防失联。
  local _acl_idx=0
  for p in "${_orig_allow[@]}"; do
    case "${_acl_states[$_acl_idx]:-}" in
      *restricted*|*blocked*|*unknown*) ;;
      *)
        if ! _exec_ufw_allow_in_anywhere "${p%/*}" "${p#*/}"; then
          _exec_ufw_rollback_disable
          _exec_detail "验证失败：UFW 规则里没有 $p 的 IPv4 放行，已回滚并核验防锁死（结果 $_EXEC_STEP_FAIL_CLASS，以上面回滚输出为准）"
          _exec_hist "ufw" "rollback" "规则缺 $p IPv4 放行，恢复结果：$_EXEC_STEP_FAIL_CLASS"
          return 1
        fi
        if [ "$_ufw_need_v6" = "yes" ] && ! _exec_ufw_allow_in_anywhere "${p%/*}" "${p#*/}" v6only; then
          _exec_ufw_rollback_disable
          _exec_detail "验证失败：$p 的 IPv6 放行行缺失/被遮蔽，已回滚防 IPv6 失联（结果 $_EXEC_STEP_FAIL_CLASS，以上面回滚输出为准）"
          _exec_hist "ufw" "rollback" "规则缺 $p IPv6 放行，恢复结果：$_EXEC_STEP_FAIL_CLASS"
          return 1
        fi
        ;;
    esac
    _acl_idx=$((_acl_idx + 1))
  done
  if [ "$_ufw_need_v6" = "yes" ] && [ -z "$_acl_anomalies" ]; then
    echo "IPv4+IPv6 核对通过：所选端口双族放行行齐全。"
  fi
  # 规则核对：状态/默认策略/放行清单/IPv4和IPv6两边/实际监听全过才直接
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
      _exec_detail "验证失败：UFW 入站默认仍是放行，等于没拦，已回滚并核验（结果 $_EXEC_STEP_FAIL_CLASS，以上面回滚输出为准）"
      _exec_hist "ufw" "rollback" "入站默认 allow，恢复结果：$_EXEC_STEP_FAIL_CLASS"
      return 1 ;;
    *) _anomalies="${_anomalies:+$_anomalies、}入站默认策略读不到" ;;
  esac
  case "$_def_out" in
    allow) ;;
    deny|reject) _anomalies="${_anomalies:+$_anomalies、}出站默认不是放行（$_def_out），机器往外连可能受影响" ;;
    *) _anomalies="${_anomalies:+$_anomalies、}出站默认策略读不到" ;;
  esac
  local _boot_anomaly=""
  if [ "$_boot_enable_ok" != "yes" ] || [ "$(systemctl is-enabled ufw 2>/dev/null | head -n1)" != "enabled" ]; then
    _boot_anomaly="UFW 开机自启未设上（当前 $(systemctl is-enabled ufw 2>/dev/null | head -n1)，重启后可能不启用；搭子不自动 unmask，如被 mask 请手动 systemctl unmask ufw 后再 systemctl enable ufw）"
  fi
  # 已保存规则异常（DENY/REJECT、before/after 自定义拦截、来源
  # 限定拒绝覆盖 SSH）：命中保留安全网走第二连接，不自动生效
  local _saved_anom; _saved_anom=$(_exec_ufw_saved_anomalies "$ports" "$status_out")
  [ -n "$_saved_anom" ] && _anomalies="${_anomalies:+$_anomalies、}$_saved_anom"
  # 来源限定/拒绝的已有规则保留不扩大：异常路径保留安全网，
  # 须新连接验证后才取消（分族状态已在启用前逐条记录）。
  [ -n "$_acl_anomalies" ] && _anomalies="${_anomalies:+$_anomalies、}$_acl_anomalies"
  [ "$_ufw_need_v6" = "unknown" ] && _anomalies="${_anomalies:+$_anomalies、}是否需要 IPv6 放行无法确认（IPV6 开关/全局 IPv6 读不到，或 disable_ipv6=1 时未自动改开 IPV6），未验 IPv6"
  _exec_ssh_listen_check "$ports"; _listen_rc=$?
  if [ "$_listen_rc" -eq 2 ]; then
    _exec_ufw_rollback_disable
    _exec_detail "验证失败：SSH 端口 $ports 实际没在监听，已回滚并核验防锁死（结果 $_EXEC_STEP_FAIL_CLASS，以上面回滚输出为准）"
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
    custom) _choice_zh="放行 SSH+自定义端口 $_EXEC_UFW_CUSTOM" ;;
    *) _choice_zh="$_ufw_choice" ;;
  esac
  _exec_hist "ufw" "enable" "$_choice_zh：$_allow_summary，默认拒绝入站"
  if [ -z "$_anomalies" ] && [ -n "$_boot_anomaly" ]; then
    # F2：只有开机自启没设上——降 partial、如实警告、取消安全网
    # 快速返回，不为自启问题保留安全网拖住入口验证。取消失败
    # 必须明说警告：timer 还在，10 分钟后可能自动关闭 UFW。
    local _timer_cancel_note=""
    _exec_ufw_timer_cancel || _timer_cancel_note="；警告：取消安全网未确认，10 分钟后可能自动关闭 UFW，不要关当前窗口，先确认 SSH 能登录"
    _EXEC_STEP_STATE="unknown"; _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "UFW 已启用且本机规则核验通过，但$_boot_anomaly$_timer_cancel_note。本次标部分完成，不冒充全通过。"
    _EXEC_UFW_RULES_BAK_USER=""; _EXEC_UFW_RULES_BAK_USER6=""; _EXEC_UFW_RULES_BAK_DEF=""
    return 0
  fi
  [ -n "$_boot_anomaly" ] && _anomalies="${_anomalies:+$_anomalies、}$_boot_anomaly"
  if [ -z "$_anomalies" ]; then
    # 正常路径零次新登录：本机规则核验全过即取消安全网正式生效
    if _exec_ufw_timer_cancel; then
      _EXEC_STEP_STATE=success_verified
      if [ "$_ufw_need_v6" = "yes" ]; then
        _exec_print_success "规则核对全通过（启用状态、默认策略、放行清单、IPv4+IPv6、实际监听），安全网已取消，防火墙正式生效。" 2
      else
        _exec_print_success "规则核对全通过（启用状态、默认策略、放行清单、IPv4、实际监听；本机不需 IPv6 未验），安全网已取消，防火墙正式生效。" 2
      fi
      _exec_detail "UFW 已启用（$_choice_zh：$_allow_summary）；本机规则核验通过。${_EXEC_CLOUD_SSH_CONFIRMED_PORT:+SSH 已确认云端放行，}新增端口请在云控制台确认放行。"
    else
      _EXEC_STEP_STATE="unknown"
      _exec_detail "UFW 已启用且本机规则核验通过，但取消安全网未确认，10 分钟后可能自动关闭；不要关当前窗口，确认 SSH 能登录。"
    fi
    _EXEC_UFW_RULES_BAK_USER=""; _EXEC_UFW_RULES_BAK_USER6=""
    return 0
  fi
  # 异常路径：保留安全网，新连接验证登录后才取消
  _exec_ssh_snapshot_peers "$ports"
  _EXEC_STEP_STATE="unknown"
  _exec_print_notice "规则核对有异常：$_anomalies。安全网保留，先用新连接验证还能登录，验证通过才取消自动回退。请保持当前窗口。" 2
  _exec_ssh_login_guide "$ports" any
  local ans="" _ufw_try=0 _ufw_ev=""
  while [ "$_ufw_try" -lt 3 ]; do
    _ufw_try=$((_ufw_try + 1))
    _exec_prompt '  新连接登录成功请输入 1（回车=不确认，10 分钟后自动关闭 UFW 还原）：'
    IFS= read -r ans || ans=""
    if [ "$ans" = "1" ] || [ "$ans" = "verified" ]; then
      _ufw_ev=$(_exec_ssh_second_conn_evidence "$ports" any "$(_exec_target_user)")
      if [ "$_ufw_ev" != "yes" ]; then
        echo "  程序没核对到新 SSH 会话（结果：$_ufw_ev），光输入 1 不算验证通过，不取消自动关闭。保持新连接连着再输入 1 重试（第 $_ufw_try/3 次）。"
        ans="retry"; continue
      fi
      if _exec_ufw_timer_cancel; then
        echo "  新连接验证通过，自动回退已取消并验证，UFW 正式保留。"
        _exec_detail "UFW 已启用且 SSH 登录已验证；其余规则待核对：$_anomalies"
      else
        _exec_detail "UFW 已启用且新连接已验证，但取消自动回退未确认，10 分钟后可能自动关闭"
      fi
    else
      _exec_detail "UFW 已启用，规则核对有异常（$_anomalies），新连接验证未齐，10 分钟后自动关闭 UFW 还原。$(_exec_safety_cancel_hint ufw)"
      echo "  保留安全网：10 分钟后自动关闭 UFW。不要关当前窗口。$(_exec_safety_cancel_hint ufw)。"
    fi
    break
  done
  if [ "$ans" = "retry" ]; then
    _exec_detail "UFW 已启用，规则核对有异常（$_anomalies），程序未核对到新连接，自动关闭保留，10 分钟后自动关闭"
    echo "  保留安全网：10 分钟后自动关闭 UFW。不要关当前窗口。"
  fi
  return 0
}

# ---------- 模块 6：Fail2ban（按 SSH 实际端口自动配） ----------
# 温和档：10 分钟内 10 次失败封禁该 IP 访问本机全部端口 1 小时（maxretry=10 findtime=600 bantime=3600），
# 不用更严的长封，避免自己输错几次被关太久；已有 vpsdazi 旧 jail 会更新到此档，
# 用户自有 jail 不覆盖。端口取模块 5 改完后的实际监听并匹配 jail；backend=systemd 按需装
# python3-systemd；banaction 按防火墙选 ufw / nftables-allports /
# iptables-allports（直接封 IP 全部端口，老自管 multiport jail 迁移）。
# ignoreip 只含回环，动态 IP 不永久ignoreip。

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
#   nftables-allports
#   The jail sshd has the following action nftables-allports with port:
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
_exec_f2b_ports_cover() { # spec_csv_or_range ports_csv -> 0 全覆盖
  local spec="$1" ports="$2" p
  [ -n "$ports" ] || return 1
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a plist=($ports)
  IFS="$old_ifs"
  for p in "${plist[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" || return 1
    printf '%s' "$spec" | awk -v p="$p" '
      { n=split($0,a,","); for(i=1;i<=n;i++){ gsub(/[{ }]/,"",a[i]); if(a[i]==p) found=1; if(split(a[i],r,"-")==2 && r[1] ~ /^[0-9]+$/ && r[2] ~ /^[0-9]+$/ && p>=r[1] && p<=r[2]) found=1; if(split(a[i],r,":")==2 && r[1] ~ /^[0-9]+$/ && r[2] ~ /^[0-9]+$/ && p>=r[1] && p<=r[2]) found=1 } }
      END{exit(found?0:1)}' || return 1
  done
  return 0
}
# banaction 归一：封禁范围与实际 action 一致（li 决定直接封 IP 全部端口）。
# 自管 jail 用 allports 形式：nftables-allports / iptables-allports /
# ufw（ufw 封禁本身无端口限制即全部端口）。等价写法
# nftables[type=allports]、iptables[type=allports] 同认；裸
# nftables/iptables 默认 type=multiport，只封 SSH 端口。
_exec_f2b_banaction_base() { # banaction -> 去参数的 action 名
  printf '%s' "$1" | sed 's/\[.*$//;s/[[:space:]]*$//'
}
_exec_f2b_banaction_kind() { # banaction -> allports|multiport|ufw|unknown
  local _ba="$1" _base
  _base=$(_exec_f2b_banaction_base "$_ba")
  case "$_ba" in
    *type=allports*) case "$_base" in nftables|iptables|ufw) echo allports; return 0 ;; esac ;;
    *type=multiport*) case "$_base" in nftables|iptables) echo multiport; return 0 ;; esac ;;
  esac
  case "$_base" in
    nftables-allports|iptables-allports) echo allports ;;
    nftables-multiport|iptables-multiport|nftables|iptables) echo multiport ;;
    ufw) echo ufw ;;
    *) echo unknown ;;
  esac
}
_exec_f2b_banaction_family() { # banaction -> nftables|iptables|ufw|unknown
  case "$(_exec_f2b_banaction_base "$1")" in
    nftables*) echo nftables ;;
    iptables*) echo iptables ;;
    ufw) echo ufw ;;
    *) echo unknown ;;
  esac
}
# 计划/推荐文案的实际封禁范围：Fail2ban 已运行且非自管 jail 是
# multiport 时只封 SSH 端口、保持不覆盖，文案不得宣称全部端口；
# 自管 multiport 将迁移 allports；未运行按将装 allports 写。
_exec_f2b_plan_scope_text() {
  local _conf _ba=""
  if [ "$(_d D_FAIL2BAN unknown)" != "active" ]; then
    printf '%s' "封禁该 IP 访问本机全部端口"; return 0
  fi
  _conf=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  if [ -f "$_conf" ] && grep -q '^# vpsdazi' "$_conf" 2>/dev/null; then
    _ba=$(sed -n 's/^[[:space:]]*banaction[[:space:]]*=[[:space:]]*//p' "$_conf" | head -n1 | sed 's/[[:space:]]*$//')
    if [ "$(_exec_f2b_banaction_kind "$_ba")" = "multiport" ]; then
      printf '%s' "封禁该 IP 访问本机全部端口（自管配置将迁移 allports）"; return 0
    fi
    _exec_f2b_ban_scope_text "$_ba"; return 0
  fi
  _ba=$(_exec_f2b_actions | head -n1)
  case "$(_exec_f2b_banaction_kind "$_ba")" in
    multiport) printf '%s' "只封 SSH 端口（现有非自管 banaction=$_ba，保持不覆盖，不封其他端口）" ;;
    allports|ufw) printf '%s' "封禁该 IP 访问本机全部端口" ;;
    *) printf '%s' "封禁该 IP（现有 banaction=${_ba:-读不到}，封禁范围无法确认）" ;;
  esac
}
_exec_f2b_ban_scope_text() { # banaction -> 封禁范围文案（与实际 action 一致）
  case "$(_exec_f2b_banaction_kind "$1")" in
    allports|ufw) printf '%s' "封禁该 IP 访问本机全部端口" ;;
    multiport) printf '%s' "封禁该 IP 访问 SSH 端口" ;;
    *) printf '%s' "封禁该 IP（现有 banaction=$1，封禁范围无法确认是否全部端口）" ;;
  esac
}
# 生效配置里的 actionstart_on_demand：按 fail2ban 覆盖序
# jail.conf -> jail.d/*.conf -> jail.local -> jail.d/*.local，
# [sshd] 覆盖 [DEFAULT]，注释行不算；banaction[...] 参数优先，
# 其次 jail 级键，再 action.d/<base>.local 覆盖 .conf 的
# [Definition]。输出 false|true|unknown。
_exec_f2b_on_demand_state() { # banaction
  local _ba="$1" _base _f _pair _sec _key _val
  local _def_ba="" _sshd_ba="" _def_od="" _sshd_od="" _eff_ba="" _eff_od=""
  _base=$(_exec_f2b_banaction_base "$_ba")
  for _f in "$(sysroot_path /etc/fail2ban/jail.conf)" \
            "$(sysroot_path /etc/fail2ban/jail.d)"/*.conf \
            "$(sysroot_path /etc/fail2ban/jail.local)" \
            "$(sysroot_path /etc/fail2ban/jail.d)"/*.local; do
    [ -f "$_f" ] || continue
    while IFS='|' read -r _sec _key _val; do
      case "$_sec/$_key" in
        DEFAULT/banaction) _def_ba="$_val" ;;
        sshd/banaction) _sshd_ba="$_val" ;;
        DEFAULT/actionstart_on_demand) _def_od="$_val" ;;
        sshd/actionstart_on_demand) _sshd_od="$_val" ;;
      esac
    done <<EOF
$(awk '
  /^[[:space:]]*[#;]/ { next }
  /^[[:space:]]*\[[^]]+\]/ {
    sec=$0; sub(/^[[:space:]]*\[/, "", sec); sub(/\].*$/, "", sec)
    gsub(/[[:space:]]/, "", sec); next
  }
  (sec=="DEFAULT" || sec=="sshd") && /^[[:space:]]*(banaction|actionstart_on_demand)[[:space:]]*=/ {
    line=$0; sub(/[[:space:]]*[#;].*$/, "", line)
    key=line; sub(/^[[:space:]]*/, "", key); sub(/[[:space:]]*=.*$/, "", key)
    val=line; sub(/^[^=]*=[[:space:]]*/, "", val); sub(/[[:space:]]+$/, "", val)
    print sec "|" key "|" val
  }' "$_f" 2>/dev/null)
EOF
  done
  _eff_ba="$_sshd_ba"; [ -n "$_eff_ba" ] || _eff_ba="$_def_ba"
  # 参数带空格（actionstart_on_demand = false）同样认：去空白小写后判；
  # 传入 banaction 自带参数优先于 jail 生效 banaction 参数。
  local _ba_norm _eff_norm
  _ba_norm=$(printf '%s' "$_ba" | tr -d ' \t' | tr '[:upper:]' '[:lower:]')
  case "$_ba_norm" in
    *actionstart_on_demand=false*) echo false; return 0 ;;
    *actionstart_on_demand=true*) echo true; return 0 ;;
  esac
  _eff_norm=$(printf '%s' "$_eff_ba" | tr -d ' \t' | tr '[:upper:]' '[:lower:]')
  case "$_eff_norm" in
    *actionstart_on_demand=false*) echo false; return 0 ;;
    *actionstart_on_demand=true*) echo true; return 0 ;;
  esac
  _eff_od="$_sshd_od"; [ -n "$_eff_od" ] || _eff_od="$_def_od"
  case "$_eff_od" in
    false|true) echo "$_eff_od"; return 0 ;;
  esac
  local _af
  for _af in "$(sysroot_path "/etc/fail2ban/action.d/${_base}.local")" \
             "$(sysroot_path "/etc/fail2ban/action.d/${_base}.conf")"; do
    [ -f "$_af" ] || continue
    _val=$(awk '
      /^[[:space:]]*[#;]/ { next }
      /^[[:space:]]*\[[^]]+\]/ {
        sec=$0; sub(/^[[:space:]]*\[/, "", sec); sub(/\].*$/, "", sec)
        gsub(/[[:space:]]/, "", sec); next
      }
      sec=="Definition" && /^[[:space:]]*actionstart_on_demand[[:space:]]*=/ {
        line=$0; sub(/[[:space:]]*[#;].*$/, "", line)
        sub(/^[^=]*=[[:space:]]*/, "", line); sub(/[[:space:]]+$/, "", line)
        val=line
      }
      END { print val }' "$_af" 2>/dev/null)
    case "$_val" in false|true) echo "$_val"; return 0 ;; esac
  done
  case "$(_exec_f2b_banaction_family "$_ba")" in
    nftables|iptables) echo true ;;
    *) echo unknown ;;
  esac
}

# Fail2ban nft 封禁结构核验（stdin=ruleset）：引用 @addr-set-sshd 的
# reject/drop 必须位于 hook input 且 priority 合理（-1000..1000，
# 含 filter - 1 等表达式）的 base chain 中；output/未挂 hook 的
# 引用不算。同链或更早 priority 的无限制 accept/drop 覆盖 SSH
# 端口且排在 reject 前，封禁落不了地，不 verified。established
# accept、来源限定 accept 不误拦。allports 须无 dport 限制，
# multiport 须 spec 覆盖全部 SSH 端口。输出 yes|no。
_exec_f2b_nft_ban_verified() { # kind ports_csv
  awk -v kind="$1" -v ports="$2" '
    function spec_match(spec,port,   n,a,i,r) {
      if(spec=="") return 1
      n=split(spec,a,",")
      for(i=1;i<=n;i++) {
        if(a[i]==port) return 1
        if(split(a[i],r,"-")==2 && port>=r[1] && port<=r[2]) return 1
      }
      return 0
    }
    function spec_covers(spec,neg,port) {
      if(spec=="") return 1
      return neg ? !spec_match(spec,port) : spec_match(spec,port)
    }
    function prio_value(expr,   n,a,i,v,sign) {
      n=split(expr,a,/[[:space:]]+/)
      v=0; sign=1
      for(i=1;i<=n;i++) {
        if(a[i]=="+") sign=1
        else if(a[i]=="-") sign=-1
        else if(a[i] ~ /^[+-]?[0-9]+$/) v+=sign*a[i]
        else if(a[i]=="raw") v+=sign*(-300)
        else if(a[i]=="mangle") v+=sign*(-150)
        else if(a[i]=="dstnat") v+=sign*(-100)
        else if(a[i]=="filter") v+=sign*0
        else if(a[i]=="security") v+=sign*50
        else if(a[i]=="srcnat") v+=sign*100
        else if(a[i]=="out") v+=sign*300
        else return 999999
      }
      return v
    }
    BEGIN { np=split(ports,plist,","); seq=0; ev=0; in_chain=0 }
    {
      line=$0
      sub(/comment "[^"]*"/,"",line)
      if(line ~ /(^|[[:space:]])chain[[:space:]]+[^[:space:]]+[[:space:]]*\{/) {
        in_chain=1; hook=""; prio=999999; policy=""; next
      }
      if(line ~ /(^|[[:space:]])(table|set)[[:space:]]/) { in_chain=0; next }
      if(!in_chain) next
      if(line ~ /^[[:space:]]*}[[:space:]]*$/) { in_chain=0; next }
      if(line ~ /type[[:space:]]+filter[[:space:]]+hook[[:space:]]+/) {
        tmp=line
        sub(/.*hook[[:space:]]+/,"",tmp); split(tmp,a,/[[:space:];]+/); hook=a[1]
        tmp=line
        if(match(tmp,/priority[[:space:]]+[^;]+/)) {
          expr=substr(tmp,RSTART,RLENGTH); sub(/priority[[:space:]]+/,"",expr)
          prio=prio_value(expr)
        }
        if(match(line,/policy[[:space:]]+(drop|reject|accept)/)) {
          policy=substr(line,RSTART,RLENGTH); sub(/policy[[:space:]]+/,"",policy)
        }
        next
      }
      if(line ~ /^[[:space:]]*policy[[:space:]]+(drop|reject|accept)/) {
        match(line,/policy[[:space:]]+(drop|reject|accept)/)
        policy=substr(line,RSTART,RLENGTH); sub(/policy[[:space:]]+/,"",policy); next
      }
      n=split(line,tok,/[[:space:];]+/)
      verdict=""; spec=""; spec_neg=0; is_tcp=0; is_other=0; restricted=0; f2b_ref=0; ref_neg=0; ct_new=1
      for(i=1;i<=n;i++) {
        t=tok[i]
        if(t=="accept"||t=="drop"||t=="reject"||t=="return"||t=="queue"||t=="jump"||t=="goto") verdict=t
        _pt=t; gsub(/[{}," ]/, "", _pt)
        if((_pt=="tcp"||_pt=="th") && tok[i-1]!="!=") is_tcp=1
        if(_pt=="tcp" && tok[i-1]=="!=") is_other=1
        if(_pt=="udp"||_pt=="icmp"||_pt=="icmpv6"||_pt=="ipv6-icmp"||_pt=="sctp"||_pt=="dccp"||_pt=="gre"||_pt=="esp"||_pt=="ah") is_other=1
        if(t=="@addr-set-sshd") { f2b_ref=1; if(tok[i-1]=="!=") ref_neg=1 }
        if(t=="dport") {
          j=i+1
          if(tok[j]=="!=") { spec_neg=1; j++ } else if(tok[j]=="==") j++
          if(tok[j]=="{") {
            spec=""
            for(j=j+1;j<=n && tok[j]!="}";j++) spec=spec tok[j]
            gsub(/[{}"]/, "", spec)
          } else {
            spec=tok[j]; gsub(/[{}",]/, "", spec)
            if(spec ~ /^@/) spec="@set"
          }
        }
        if(t=="ct" && tok[i+1]=="state") {
          j=i+2; neg=0; vals=""
          if(tok[j]=="!=") { neg=1; j++ } else if(tok[j]=="==") j++
          for(;j<=n;j++) {
            vals=vals tok[j]
            if(tok[j] ~ /}/) break
            if(tok[j] !~ /[{,]$/) break
          }
          gsub(/[{}" ]/, "", vals)
          has_new=(vals ~ /(^|,)new(,|$)/)
          ct_new=neg ? !has_new : has_new
          if(!ct_new) restricted=1
        }
        if(t=="saddr" && tok[i+1]!="@addr-set-sshd") restricted=1
        if(t=="daddr"||t=="iif"||t=="iifname"||t=="oif"||t=="oifname"||t=="sport"||t=="limit"||t=="ether"||t=="vlan"||t=="flags"||t=="length"||t=="mark"||t=="skuid"||t=="skgid"||t=="fib"||t=="socket"||t=="rt"||t=="quota"||t=="meter"||t=="dynset"||t=="osf") restricted=1
        if(t=="meta" && tok[i+1]!="l4proto" && tok[i+1]!="protocol") restricted=1
        if(t ~ /^@/ && t!="@addr-set-sshd" && tok[i-1]!="dport") restricted=1
        if(t=="!=" && tok[i-1]!="dport" && tok[i-1]!="state" && tok[i-1]!="saddr") restricted=1
      }
      if(verdict=="") next
      seq++
      if(verdict=="return") {
        if(policy=="") next
        verdict=(policy=="accept" ? "accept" : "drop")
      }
      if(verdict!="accept" && verdict!="drop" && verdict!="reject") next
      if(is_other && !is_tcp) next
      if(f2b_ref && (verdict=="drop" || verdict=="reject")) {
        # 封禁 reject：须 hook input、priority 合理、tcp 匹配、非否定
        # 引用、无接口/目标等额外限制、ct 含 new
        if(hook!="input" || prio<-1000 || prio>1000) next
        if(!is_tcp || ref_neg || restricted || !ct_new) next
        if(kind=="allports" && spec!="") next
        ev++; ev_kind[ev]="ban"; ev_prio[ev]=prio; ev_seq[ev]=seq; ev_spec[ev]=spec; ev_neg[ev]=spec_neg
        next
      }
      if(restricted || !ct_new) next
      if(hook!="input") next
      # 无限制 accept/drop 覆盖端口：可能遮蔽后续封禁
      ev++; ev_kind[ev]="block"; ev_prio[ev]=(prio==999999 ? -1000000 : prio); ev_seq[ev]=seq; ev_spec[ev]=spec; ev_neg[ev]=spec_neg
    }
    END {
      for(pi=1;pi<=np;pi++) {
        port=plist[pi]; ok=0
        for(e=1;e<=ev;e++) {
          if(ev_kind[e]!="ban") continue
          if(!spec_covers(ev_spec[e],ev_neg[e],port)) continue
          blocked=0
          for(b=1;b<=ev;b++) {
            if(ev_kind[b]!="block") continue
            if(!spec_covers(ev_spec[b],ev_neg[b],port)) continue
            if(ev_prio[b]<ev_prio[e] || (ev_prio[b]==ev_prio[e] && ev_seq[b]<ev_seq[e])) blocked=1
          }
          if(!blocked) ok=1
        }
        if(!ok) { print "no"; exit }
      }
      print "yes"
    }'
}
# Fail2ban iptables 封禁结构核验（stdin=INPUT 规则 + @@CHAIN@@ +
# f2b-sshd 链规则）：INPUT 中有效跳转须覆盖全部 SSH 端口且不被
# 来源/接口/状态限定到子集；跳转前无限制 accept/drop 覆盖端口
# 则封禁落不了地。f2b 链内 RETURN 前的全放行 ACCEPT 形态
# （-s 0.0.0.0/0、--ctstate NEW、-i eth0、-p tcp、! ESTABLISHED
# 等）同样不 verified；回环/lo/established/具体来源不误拦，
# RETURN 后不可达 ACCEPT 不算。输出 yes|no。
_exec_f2b_ipt_ban_verified() { # kind ports_csv
  awk -v kind="$1" -v ports="$2" '
    function spec_match(spec,port,   n,a,i,r) {
      if(spec=="") return 1
      n=split(spec,a,",")
      for(i=1;i<=n;i++) {
        if(a[i]==port) return 1
        if(split(a[i],r,":")==2 && port>=r[1] && port<=r[2]) return 1
      }
      return 0
    }
    function spec_covers(spec,neg,port) {
      if(spec=="") return 1
      return neg ? !spec_match(spec,port) : spec_match(spec,port)
    }
    function src_any() { return (src=="" || ((src=="0.0.0.0/0" || src=="::/0") && !src_neg)) }
    function ct_new() {
      if(ctstate=="") return 1
      has_new=(ctstate ~ /(^|,)NEW(,|$)/)
      return ct_neg ? !has_new : has_new
    }
    function proto_tcp() {
      if(proto=="") return 1
      if(proto_neg) return !(proto=="tcp" || proto=="all" || proto=="6")
      return (proto=="tcp" || proto=="all" || proto=="6")
    }
    BEGIN { np=split(ports,plist,","); mode="input"; seq=0; ev=0; chain_bad=0; chain_done=0 }
    /^@@CHAIN@@$/ { mode="chain"; next }
    $1=="-P" && $2=="INPUT" { policy=$3; next }
    $1=="-A" && ($2=="INPUT" || $2=="f2b-sshd") {
      proto=""; proto_neg=0; src=""; src_neg=0; dst=""; iface=""; iface_neg=0
      dport=""; dport_neg=0; ctstate=""; ct_neg=0; target=""; restricted=0; unknown_opt=0; neg=0
      for(i=3;i<=NF;i++) {
        t=$i; eq=index(t,"="); val=""
        if(eq>0 && substr(t,1,2)=="--") { val=substr(t,eq+1); t=substr(t,1,eq-1) }
        if(t=="!") { neg=1; continue }
        if(t=="-p" || t=="-s" || t=="-d" || t=="--ctstate" || t=="--state" || t=="-i" || t=="-o" || t=="--sport" || t=="--sports" || t=="--dport" || t=="--dports" || t=="-m" || t=="--comment" || t=="--reject-with" || t=="--log-prefix" || t=="--log-level") {
          if(val=="") { i++; val=$i; if(val=="!") { neg=1; i++; val=$i } }
        }
        if(t=="-p") { proto=val; proto_neg=neg }
        else if(t=="-s") { src=val; src_neg=neg }
        else if(t=="-d") { dst=val; if(!(val=="0.0.0.0/0" || val=="::/0") || neg) restricted=1 }
        else if(t=="--ctstate" || t=="--state") { ctstate=val; ct_neg=neg }
        else if(t=="-i") { iface=val; iface_neg=neg }
        else if(t=="-o" || t=="--sport" || t=="--sports") restricted=1
        else if(t=="--dport" || t=="--dports") { dport=val; dport_neg=neg }
        else if(t=="-m") {
          if(val!="tcp" && val!="udp" && val!="multiport" && val!="comment" && val!="conntrack" && val!="state") unknown_opt=1
        }
        else if(t=="--comment" || t=="--reject-with" || t=="--log-prefix" || t=="--log-level") { }
        else if(t=="--syn") { }
        else if(t=="-j" || t=="-g") {
          target=val
          if(target=="") { i++; target=$i }
          if(t=="-g") unknown_opt=1
        }
        else if(t=="--log-tcp-options" || t=="--log-ip-options" || t=="--log-uid") { }
        else unknown_opt=1
        neg=0
      }
      if(mode=="chain") {
        if(chain_done) next
        if(target=="ACCEPT") {
          # 全放行形态：来源全、接口非 lo、tcp、dport 覆盖任一 SSH
          # 端口、ct 含 new；具体来源/lo/established/不覆盖 dport
          # 的 accept 只放行子集，不误拦。未知匹配按全放行保守判。
          if(!ct_new()) next
          if(!proto_tcp()) next
          if(!src_any() && !src_neg) next
          if(iface=="lo" && !iface_neg) next
          covers=0
          for(pi=1;pi<=np;pi++) if(spec_covers(dport,dport_neg,plist[pi])) covers=1
          if(covers) chain_bad=1
          next
        }
        if(target=="RETURN" || target=="DROP" || target=="REJECT") {
          if(src_any() && iface=="" && dport=="" && ct_new() && !restricted && !unknown_opt) chain_done=1
          next
        }
        next
      }
      seq++
      if(target=="f2b-sshd") {
        if(!proto_tcp() || !ct_new()) next
        if(!src_any() || iface!="" || restricted || unknown_opt) next
        if(kind=="allports" && dport!="") next
        ev++; ev_kind[ev]="jump"; ev_seq[ev]=seq; ev_spec[ev]=dport; ev_neg[ev]=dport_neg
        next
      }
      if(target=="RETURN") {
        if(policy=="") next
        target=(policy=="ACCEPT" ? "ACCEPT" : "DROP")
      }
      if(target!="ACCEPT" && target!="DROP" && target!="REJECT") next
      if(!proto_tcp() || !ct_new()) next
      if(!src_any() && !src_neg) next
      if(iface=="lo" && !iface_neg) next
      if(restricted) next
      ev++; ev_kind[ev]="block"; ev_seq[ev]=seq; ev_spec[ev]=dport; ev_neg[ev]=dport_neg
    }
    END {
      if(chain_bad) { print "no"; exit }
      for(pi=1;pi<=np;pi++) {
        port=plist[pi]; ok=0
        for(e=1;e<=ev;e++) {
          if(ev_kind[e]!="jump") continue
          if(!spec_covers(ev_spec[e],ev_neg[e],port)) continue
          blocked=0
          for(b=1;b<=ev;b++) {
            if(ev_kind[b]!="block") continue
            if(ev_seq[b]<ev_seq[e] && spec_covers(ev_spec[b],ev_neg[b],port)) blocked=1
          }
          if(!blocked) ok=1
        }
        if(!ok) { print "no"; exit }
      }
      print "yes"
    }'
}
_exec_f2b_banaction_state() { # banaction [ports_csv]
  # verified 须结构真能封：nft 引用须在 hook input 且 priority
  # 合理的链中、tcp 匹配 + reject/drop + 范围覆盖，且无更早的
  # 无限制 accept/drop 遮蔽；iptables INPUT 有效跳转不被来源/
  # 接口/状态限定、无更早无限制 accept/drop 遮蔽，且 f2b-sshd
  # 链 RETURN 前无全放行 ACCEPT 形态。
  # allports 实际带 dport 限制 = 范围比宣称窄，contradicted。
  # actionstart_on_demand 生效为 true 时结构缺失是正常 -> unknown；
  # 生效 false 时缺失 = contradicted。其他 jail 结构不冒充。
  local banaction="$1" ports="${2:-}" actions="" state="verified" rules="" rc
  local _kind _family _on_demand
  _kind=$(_exec_f2b_banaction_kind "$banaction")
  _family=$(_exec_f2b_banaction_family "$banaction")
  _on_demand=$(_exec_f2b_on_demand_state "$banaction")
  [ -n "$ports" ] || ports=$(_exec_f2b_effective_ports)
  [ -n "$ports" ] || ports=$(_d D_SSH_PORTS unknown)
  case "$ports" in ''|unknown|*[!0-9,]*) ports="" ;; esac
  actions=$(_exec_f2b_actions)
  if [ -n "$actions" ]; then
    # 加载名可能是等价写法（nftables[type=allports] 加载名为 nftables），
    # 按族认，范围由下面结构判定裁决，不靠名字冒充。
    local _act _found=no
    while IFS= read -r _act; do
      [ -n "$_act" ] || continue
      if [ "$_act" = "$(_exec_f2b_banaction_base "$banaction")" ] \
         || [ "$(_exec_f2b_banaction_family "$_act")" = "$_family" ]; then
        _found=yes
      fi
    done <<EOF
$actions
EOF
    [ "$_found" = "yes" ] || state="contradicted"
  else
    state="unknown"
  fi
  case "$_family" in
    ufw)
      if ! command -v ufw >/dev/null 2>&1 || ! LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then
        state="contradicted"
      fi ;;
    nftables)
      if ! command -v nft >/dev/null 2>&1; then
        if exec_test_mode; then [ "$state" = "contradicted" ] || state="unknown"; else state="contradicted"; fi
      else
        rules=$(LC_ALL=C nft list ruleset 2>/dev/null); rc=$?
        if [ "$rc" -ne 0 ] || [ -z "$rules" ]; then
          [ "$state" = "contradicted" ] || state="unknown"
        elif ! printf '%s\n' "$rules" | grep -Eq '(^|[[:space:]])set addr-set-sshd([[:space:]]|\{|$)'; then
          if [ "$_on_demand" = "false" ]; then state="contradicted"; elif [ "$state" != "contradicted" ]; then state="unknown"; fi
        elif [ -z "$ports" ]; then
          [ "$state" = "contradicted" ] || state="unknown"
        else
          if ! printf '%s\n' "$rules" | grep -Fq '@addr-set-sshd'; then
            state="contradicted"
          elif [ "$(printf '%s\n' "$rules" | _exec_f2b_nft_ban_verified "$_kind" "$ports")" != "yes" ]; then
            state="contradicted"
          fi
        fi
      fi ;;
    iptables)
      if ! command -v iptables >/dev/null 2>&1; then
        if exec_test_mode; then [ "$state" = "contradicted" ] || state="unknown"; else state="contradicted"; fi
      else
        rules=$(LC_ALL=C iptables -S INPUT 2>/dev/null); rc=$?
        if [ "$rc" -ne 0 ] || [ -z "$rules" ]; then
          [ "$state" = "contradicted" ] || state="unknown"
        elif ! printf '%s\n' "$rules" | grep -Eq '(^|[[:space:]])-j f2b-sshd([[:space:]]|$)'; then
          if [ "$_on_demand" = "false" ]; then state="contradicted"; elif [ "$state" != "contradicted" ]; then state="unknown"; fi
        elif [ -z "$ports" ]; then
          [ "$state" = "contradicted" ] || state="unknown"
        else
          local _chain _crc
          _chain=$(LC_ALL=C iptables -S f2b-sshd 2>/dev/null); _crc=$?
          if [ "$_crc" -ne 0 ] || [ -z "$_chain" ]; then
            [ "$state" = "contradicted" ] || state="unknown"
          elif [ "$({ printf '%s\n' "$rules"; printf '@@CHAIN@@\n'; printf '%s\n' "$_chain"; } | _exec_f2b_ipt_ban_verified "$_kind" "$ports")" != "yes" ]; then
            state="contradicted"
          fi
        fi
      fi ;;
    *) [ "$state" = "contradicted" ] || state="unknown" ;;
  esac
  printf '%s' "$state"
}
# 已有 ignoreip 有效值：按段解析，只认 [DEFAULT] 与 [sshd] 两段
# （其他 jail 的 ignoreip 不串进来），按 fail2ban 覆盖序
# （jail.conf -> jail.d/*.conf -> jail.local -> jail.d/*.local）
# 每段后写覆盖先写；[sshd] 有值时它覆盖 [DEFAULT]，取有效值
# 本身，绝不两段取并集——并集会把已被覆盖掉的白名单重新加回，
# 扩大白名单（D6）。支持逗号分隔、行尾注释、缩进续行。
_exec_f2b_ignoreip_merged() {
  local _f _def="" _sshd="" _pair _sec _val
  for _f in "$(sysroot_path /etc/fail2ban/jail.conf)" \
            "$(sysroot_path /etc/fail2ban/jail.d)"/*.conf \
            "$(sysroot_path /etc/fail2ban/jail.local)" \
            "$(sysroot_path /etc/fail2ban/jail.d)"/*.local; do
    [ -f "$_f" ] || continue
    while IFS= read -r _pair; do
      _sec="${_pair%%|*}"; _val="${_pair#*|}"
      case "$_sec" in
        DEFAULT) _def="$_val" ;;
        sshd) _sshd="$_val" ;;
      esac
    done <<EOF
$(awk '
  /^[[:space:]]*[#;]/ { next }
  /^[[:space:]]*\[[^]]+\]/ {
    if (cont) { print sec "|" val; cont=0 }
    sec=$0; sub(/^[[:space:]]*\[/, "", sec); sub(/\].*$/, "", sec)
    next
  }
  cont && /^[[:space:]]+[^[:space:]#;=]/ {
    v=$0; sub(/[[:space:]]*[#;].*$/, "", v); gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
    if (v != "") val=val " " v
    next
  }
  /^[[:space:]]*ignoreip[[:space:]]*=/ {
    if (cont) print sec "|" val
    v=$0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]*[#;].*$/, "", v)
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
    val=v; cont=1; next
  }
  { if (cont) { print sec "|" val; cont=0 } }
  END { if (cont) print sec "|" val }
' "$_f" 2>/dev/null)
EOF
  done
  local _eff="$_sshd"
  [ -n "$_eff" ] || _eff="$_def"
  printf '%s' "$_eff" | tr ',' ' ' | awk '
    { for (i=1;i<=NF;i++) if (!seen[$i]++) out=out (out ? " " : "") $i }
    END { printf "%s", out }'
}
# 其他 jail 文件里 [DEFAULT]/[sshd] 段的非空 ignorecommand 才算用户
# 自定义防误封策略。stock jail.conf 在 [apache-fakegooglebot] 等无关
# jail 段自带 ignorecommand（Debian 13 真机实证），按全文 grep 会误判
# 为自定义、临时保护永远写不进去，故必须按段判定。
_exec_f2b_custom_ignorecommand() { # file -> 0 有自定义 / 1 无
  awk '
    /^[[:space:]]*\[[^]]+\]/ {
      sec = $0
      sub(/^[[:space:]]*\[/, "", sec); sub(/\].*$/, "", sec)
      gsub(/[[:space:]]/, "", sec)
      next
    }
    (sec == "DEFAULT" || sec == "sshd") &&
    /^[[:space:]]*ignorecommand[[:space:]]*=[[:space:]]*[^[:space:]#;]/ { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$1" 2>/dev/null
}
_exec_f2b_temp_cmd_state() { # conf -> none|active|expired|custom|unknown ; prints expiry if ours
  local conf="$1" line expiry now
  [ -f "$conf" ] || { echo none; return 0; }
  line=$(sed -n 's/^[[:space:]]*ignorecommand[[:space:]]*=[[:space:]]*//p' "$conf" | head -n1)
  [ -n "$line" ] || { echo none; return 0; }
  expiry=$(printf '%s' "$line" | sed -n 's/.*-lt[[:space:]]*\([0-9][0-9]*\).*/\1/p')
  case "$line" in *'<ip>'*'date +%%s'*"-lt $expiry"*) ;; *) echo custom; return 0 ;; esac
  case "$expiry" in ''|*[!0-9]*) echo unknown; return 0 ;; esac
  now=$(date +%s)
  if [ "$expiry" -gt "$now" ] && [ "$expiry" -le $((now + 3660)) ]; then echo "active $expiry"; else echo "expired $expiry"; fi
}
step_fail2ban() {
  if ! _exec_safety_net_gate ""; then
    _EXEC_STEP_STATE=blocked; _exec_detail '登录恢复事务尚未结束，暂不启用封禁。'; return 2
  fi
  local jail_ours=0 jail_maxretry="" jail_findtime="" jail_bantime="" jail_port="" was_active=0 installed_now=0 ports="" p="" port_csv="" conf="" banaction="" backup="" content="" session_ip=""
  ports=$(_d D_SSH_PORTS unknown)
  if ! exec_test_mode && [ "$(_d D_SSH_PORTS_CONFIDENCE unknown)" != confirmed ]; then
    _EXEC_STEP_STATE=blocked; _exec_detail 'SSH 入口证据不足，不配置 Fail2ban。'; return 2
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
  # 动手前记录双维原状，回滚四象限还原（只 stop 不 disable 会留自启）
  local was_enabled was_active_state
  was_enabled=$(_exec_f2b_enabled_snapshot_state)
  was_active_state=$(_exec_service_active_state fail2ban)
  # 实时状态为准，检测字段只补 unknown：旧检测 active 不能覆盖
  # 现在已停的事实（回滚会把停着的服务误拉起）
  if [ "$was_active_state" = "unknown" ] && [ "$(_d D_FAIL2BAN unknown)" = "active" ]; then
    was_active_state="yes"
  fi
  [ "$was_active_state" = "yes" ] && was_active=1
  # F5 前置门（确认前、已符合判定前）：fail2ban 已被 mask（运行时/
  # 持久/符号链接三来源）时不自动 unmask、不建归属事务，明说手动
  # 解除命令后重跑。active+masked 也拦：正在跑不等于重启/自启
  # 能过，文案同样给 unmask 命令，不标已符合蒙混。
  local _f2b_masked_pre=no
  [ "$(systemctl is-enabled fail2ban 2>/dev/null | head -n1)" = "masked" ] && _f2b_masked_pre=yes
  [ "$(readlink "$(sysroot_path /etc/systemd/system/fail2ban.service)" 2>/dev/null)" = "/dev/null" ] && _f2b_masked_pre=yes
  [ "$(readlink "$(sysroot_path /run/systemd/system/fail2ban.service)" 2>/dev/null)" = "/dev/null" ] && _f2b_masked_pre=yes
  if [ "$_f2b_masked_pre" = "yes" ]; then
    _EXEC_STEP_STATE="blocked"
    if [ "$was_active_state" = "yes" ]; then
      _exec_detail "Fail2ban 正在运行但服务已被 mask（屏蔽）：重启和开机自启会被拦，搭子不自动解除、不标已符合。确认要继续后手动执行：systemctl unmask fail2ban.service，再重跑这步"
    else
      _exec_detail "Fail2ban 服务已被 mask（屏蔽），搭子不自动解除。确认要启用后手动执行：systemctl unmask fail2ban.service，再重跑这步"
    fi
    return 2
  fi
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
  # C6：D_FW 与实际 ufw status 互验，检测说 ufw-active 但实际没
  # 启用时不选 ufw 后端（封禁落不了地），按实际重新判。
  local _ufw_actual=no
  if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then
    _ufw_actual=yes
  fi
  if [ "$_ufw_actual" = "yes" ]; then
    banaction="ufw"
  elif [ "$(_d D_FW unknown)" = "nftables" ]; then
    banaction="nftables-allports"
  elif [ "$(_d D_FW unknown)" = "iptables" ]; then
    banaction="iptables-allports"
  elif command -v nft >/dev/null 2>&1 && [ -n "$(_exec_nft_drop_chains)" ]; then
    banaction="nftables-allports"  # 真有 nft 入站拒绝链才用 nft 封禁
  elif command -v iptables >/dev/null 2>&1 && LC_ALL=C iptables -S INPUT 2>/dev/null | grep -q '^-P INPUT DROP'; then
    banaction="iptables-allports"
  elif command -v iptables >/dev/null 2>&1; then
    banaction="iptables-allports"
  else
    # 全新机器 nft/iptables 都还没装：选 nft 并在下面把 nftables 一并
    # 装上。旧逻辑默认 iptables，但 apt 装 fail2ban 的 Recommends 给的
    # 是 nftables，jail 指向不存在的 iptables 命令，启动必失败（li 实测）。
    banaction="nftables-allports"
  fi
  # 已有自管 jail 的 banaction 是实际封禁后端，不按全新机器重新猜，
  # 否则已符合判定会因后端对不上误报、还可能改掉正在工作的后端。
  # 例外（C6 死局）：旧值 ufw 但 UFW 实际未启用时后端落不了地，
  # 用上面按实际状态新判的 banaction，不拿 contradicted 当通用门。
  if [ "$jail_ours" = "1" ]; then
    local _jail_ba; _jail_ba=$(sed -n 's/^[[:space:]]*banaction[[:space:]]*=[[:space:]]*//p' "$conf" | head -n1 | sed 's/[[:space:]]*$//')
    if [ -n "$_jail_ba" ] && ! { [ "$(_exec_f2b_banaction_base "$_jail_ba")" = "ufw" ] && [ "$_ufw_actual" != "yes" ]; }; then
      # 老自管 multiport jail 迁移 allports（直接封 IP 全部端口），后端不变；
      # 自定义 banaction 保留不覆盖，文案按实际范围条件口径。
      case "$(_exec_f2b_banaction_kind "$_jail_ba")" in
        multiport) banaction="$(_exec_f2b_banaction_family "$_jail_ba")-allports" ;;
        allports) banaction="$(_exec_f2b_banaction_family "$_jail_ba")-allports" ;;
        ufw) banaction="ufw" ;;
        *) banaction="$(_exec_f2b_banaction_base "$_jail_ba")" ;;
      esac
    fi
  fi
  if [ "$(_d D_FAIL2BAN unknown)" = "active" ]; then
    local jail_status_ok=no effective_port="" covers=yes pp
    if command -v fail2ban-client >/dev/null 2>&1 && fail2ban-client status sshd >/dev/null 2>&1; then
      jail_status_ok=yes
      # 逐动作查有效端口（默认 jail 写 port = ssh，映射为 22 再校验覆盖）
      effective_port=$(_exec_f2b_effective_ports)
    fi
    # B5：有效端口读不到就是 unknown，不回退到 jail 文件值冒充生效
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
      [ "$_eff_maxretry" = "10" ] && [ "$_eff_findtime" = "600" ] && [ "$_eff_bantime" = "3600" ] || _params_ok=no
      local _conf_ig
      _conf_ig=$(sed -n 's/^ignoreip = //p' "$conf" | head -n1)
      # shellcheck disable=SC2086
      if [ -n "$_conf_ig" ] && ! _exec_f2b_ignoreip_verified $_conf_ig; then _params_ok=no; fi
    fi
    local _f2b_ba_state="unknown" _f2b_scope_ok=yes
    if [ "$jail_ours" != "1" ]; then
      # 非自管 jail 按实际加载的 action 核验/明说范围，不拿将装的
      # allports 猜测冒充现有 multiport 结构（也不覆盖它）。
      local _actual_ba; _actual_ba=$(_exec_f2b_actions | head -n1)
      [ -n "$_actual_ba" ] && banaction="$_actual_ba"
    fi
    _f2b_ba_state=$(_exec_f2b_banaction_state "$banaction" "$port_csv")
    if [ "$jail_ours" = "1" ]; then
      local _cur_ba; _cur_ba=$(sed -n 's/^[[:space:]]*banaction[[:space:]]*=[[:space:]]*//p' "$conf" | head -n1)
      case "$(_exec_f2b_banaction_kind "$_cur_ba")" in
        allports|ufw) ;;
        multiport) _f2b_scope_ok=no ;;
      esac
    fi
    if [ "$jail_status_ok" = "yes" ] && [ "$covers" = "yes" ] && [ "$_params_ok" = "yes" ] && [ "$_f2b_ba_state" = "verified" ] && [ "$_f2b_scope_ok" = "yes" ] && \
       { [ "$jail_ours" != "1" ] || { [ "$jail_port" = "$port_csv" ] && [ "$jail_maxretry" = "10" ] && [ "$jail_findtime" = "600" ] && [ "$jail_bantime" = "3600" ]; }; }; then
      if [ "$_f2b_enabled" != "enabled" ]; then
        # 在跑但没设开机自启：补上自启并验证，不冒充已符合
        systemctl enable fail2ban >/dev/null 2>&1 || true
        _f2b_enabled=$(systemctl is-enabled fail2ban 2>/dev/null | head -n1)
        if [ "$_f2b_enabled" != "enabled" ]; then
          _EXEC_STEP_STATE="unknown"
          _exec_detail "Fail2ban 在运行、盯着 SSH 端口 $port_csv，但开机自启没设上（当前 ${_f2b_enabled:-无法确认}），重启后可能不防护；手动 systemctl enable fail2ban"
          return 2
        fi
        _EXEC_STEP_STATE="success_verified"
        _exec_detail "Fail2ban 已运行且盯着 SSH 端口 $port_csv，已补上开机自启并验证（${_eff_findtime:-未知} 秒内 ${_eff_maxretry:-未知} 次失败封 ${_eff_bantime:-未知} 秒，白名单 ${_eff_ignoreip:-本机回环}）"
        _exec_hist "fail2ban" "enable-boot" "补开机自启并验证"
        return 0
      fi
      # Expired temporary protection must not accumulate a stale IP.
      # Only rewrite our own jail, restart, and verify before keep.
      if [ "$jail_ours" = "1" ]; then
        local _temp_state; _temp_state=$(_exec_f2b_temp_cmd_state "$conf")
        case "$_temp_state" in
          expired*)
            local _clean_content
            _clean_content=$(grep -vE '^[[:space:]]*(ignorecommand|ignorecache)[[:space:]]*=' "$conf")
            # restart 后 fail2ban-client 可能短暂连不上（真机实测竞态），探活重试约 8 秒再判定，
            # 与下方新装路径同一口径，不一次定生死。
            local _clean_ok=no _clean_try=0
            if _exec_write_file "$conf" "fail2ban" 644 "$_clean_content" && systemctl restart fail2ban >/dev/null 2>&1; then
              while [ "$_clean_try" -lt 8 ]; do
                if [ "$(systemctl is-active fail2ban 2>/dev/null)" = "active" ] && fail2ban-client status sshd >/dev/null 2>&1; then _clean_ok=yes; break; fi
                _clean_try=$((_clean_try + 1)); sleep 1
              done
            fi
            if [ "$_clean_ok" != "yes" ]; then
              _EXEC_STEP_STATE="unknown"; _exec_detail "Fail2ban 已运行，但过期临时保护清理未验证，未标已符合；请核对防爆破配置。"; return 2
            fi
            _exec_hist "fail2ban" "temp-expired-clean" "已清理过期临时 ignorecommand 并重启验证"
            ;;
        esac
      fi
      _EXEC_STEP_STATE="already_ok"
      _exec_detail "Fail2ban 已运行、开机自启，盯着 SSH 实际端口 $port_csv（${_eff_findtime:-未知} 秒内 ${_eff_maxretry:-未知} 次失败封 ${_eff_bantime:-未知} 秒，白名单 ${_eff_ignoreip:-本机回环}），保持现状"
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
  if [ "$_EXEC_STEP_CONFIRMED" != "yes" ] && ! confirm_danger "安装并启用 Fail2ban 保护 SSH（实际端口 $port_csv，10 分钟内 10 次失败，$(_exec_f2b_ban_scope_text "$banaction") 1 小时）吗？"; then
    _EXEC_STEP_STATE="skipped"
    _exec_detail "Fail2ban 不装，跳过（跳过不算未验收）"
    return 2
  fi
  local -a f2b_pkgs=() f2b_backend="auto"
  command -v fail2ban-client >/dev/null 2>&1 || f2b_pkgs+=(fail2ban)
  # 封禁后端工具必须真在机器上：banaction 选了哪套就补哪套的包，
  # 不靠 apt Recommends 碰运气（它给的可能和 jail 写的不一致）。
  case "$banaction" in
    nftables-*) command -v nft >/dev/null 2>&1 || f2b_pkgs+=(nftables) ;;
    iptables-*) command -v iptables >/dev/null 2>&1 || f2b_pkgs+=(iptables) ;;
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
    local _f2b_masked=no
    if ! command -v fail2ban-client >/dev/null 2>&1 && ! exec_test_mode; then
      if ! systemctl mask --runtime fail2ban.service >/dev/null 2>&1; then
        _EXEC_STEP_STATE=blocked; _exec_detail '无法阻止安装时自动启动封禁，暂不安装。'; return 2
      fi
      _f2b_masked=yes
    fi
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l _exec_apt_run "apt-install-fail2ban" apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install --no-remove -y "${f2b_pkgs[@]}"; then
      [ "$_f2b_masked" != yes ] || systemctl unmask --runtime fail2ban.service >/dev/null 2>&1 || true
      # 早期出口横扫：安装脚本可能已启用/拉起服务，双维还原原状
      if _exec_f2b_restore_service "$was_active_state" "$was_enabled"; then
        _EXEC_STEP_FAIL_CLASS="partial"
      else
        _EXEC_STEP_FAIL_CLASS="unconfirmed"
      fi
      _exec_detail "fail2ban 依赖安装失败（${f2b_pkgs[*]}，已装上的部分保留），详情看日志 $_EXEC_APT_LOG"
      _exec_hist "fail2ban" "fail" "apt 安装失败，部分保留：${f2b_pkgs[*]}"
      return 1
    fi
    if [ "$_f2b_masked" = yes ] && ! systemctl unmask --runtime fail2ban.service >/dev/null 2>&1; then
      _exec_f2b_restore_service "$was_active_state" "$was_enabled" || true
      _EXEC_STEP_STATE=unknown; _exec_detail "软件包已安装，服务运行时屏蔽未解除，未启用封禁，服务状态已尝试双维还原。"; return 2
    fi
    installed_now=1
    _exec_hist "fail2ban" "install" "apt-get install -y ${f2b_pkgs[*]}，日志 $_EXEC_APT_LOG"
  fi
  # 保留已有 ignoreip ignoreip（用户原有配置不丢）：允许逗号分隔、
  # 主机名、行尾注释；逐 token 校验，丢弃的出声不静默清空整行。
  local f2b_ignoreip="" f2b_raw="" f2b_tok f2b_dropped=""
  # DEFAULT+sshd 两段合并（*.conf 也算，漏读/只读一段会丢ignoreip）
  f2b_raw=$(_exec_f2b_ignoreip_merged)
  for f2b_tok in $(printf '%s' "$f2b_raw" | tr ',' ' '); do
    case "$f2b_tok" in
      *[!A-Za-z0-9.:/_-]*|'') f2b_dropped="$f2b_dropped $f2b_tok" ;;
      *) f2b_ignoreip="${f2b_ignoreip:+$f2b_ignoreip }$f2b_tok" ;;
    esac
  done
  if [ -n "$f2b_dropped" ]; then
    echo "提醒：原有白名单里有无法识别的项已丢弃：$f2b_dropped（其余白名单保留：${f2b_ignoreip:-回环默认}）。请核对防爆破配置。"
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
    nftables-*|iptables-*) banaction_line="${banaction}[actionstart_on_demand=false]" ;;
  esac
  content="# vpsdazi：SSH 防护（温和档：10 分钟内 10 次失败，封禁该 IP 访问本机全部端口 1 小时，白名单见 ignoreip，动态 IP 不进永久白名单）
[sshd]
enabled = true
port = $port_csv
backend = $f2b_backend
banaction = $banaction_line
maxretry = 10
findtime = 600
bantime = 3600
ignoreip = ${f2b_ignoreip:-127.0.0.1/8 ::1}
"
  local _f2b_temp_cmd="" _f2b_expiry="" _f2b_igfile="" _f2b_custom_ignore=no
  if [ -n "$session_ip" ]; then
    for _f2b_igfile in "$(sysroot_path /etc/fail2ban)"/jail.{conf,local} "$(sysroot_path /etc/fail2ban/jail.d)"/*.{conf,local}; do
      if [ ! -f "$_f2b_igfile" ] || [ "$_f2b_igfile" = "$conf" ]; then continue; fi
      if _exec_f2b_custom_ignorecommand "$_f2b_igfile"; then _f2b_custom_ignore=yes; fi
    done
    if [ "$_f2b_custom_ignore" = no ]; then
      _f2b_expiry=$(( $(date +%s) + 3600 ))
      # Fail2ban expands <ip>; %% is ConfigParser escaping, not a shell format.
      _f2b_temp_cmd="test \"<ip>\" = \"$session_ip\" && test \"\$(date +%%s)\" -lt $_f2b_expiry"
      content="$content
ignorecommand = $_f2b_temp_cmd
ignorecache =
"
    fi
  fi
  if ! _exec_write_file "$conf" "fail2ban" 644 "$content"; then
    if ! _exec_f2b_restore_service "$was_active_state" "$was_enabled"; then
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
    elif [ "$installed_now" -eq 1 ]; then _EXEC_STEP_FAIL_CLASS="partial"; else _EXEC_STEP_FAIL_CLASS="restored"; fi
    _exec_detail "写入 Fail2ban 配置失败，没有生效，服务已双维还原原状。下一步：看上面输出查磁盘/权限，修好后重跑这步"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! exec_test_mode && ! fail2ban-client -t >/dev/null 2>&1; then
    _exec_restore_file "$conf" "$backup" "fail2ban"
    if [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ] && _exec_f2b_restore_service "$was_active_state" "$was_enabled"; then
      _EXEC_STEP_FAIL_CLASS=partial
    else
      _EXEC_STEP_FAIL_CLASS=unconfirmed
    fi
    _exec_detail 'Fail2ban 配置检查失败，已恢复原配置并双维还原服务状态。详情可用 fail2ban-client -t 核对。'
    return 1
  fi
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
    [ "$_v_maxretry" = "10" ] || _f2b_ok=no
    [ "$(fail2ban-client get sshd findtime 2>/dev/null | tr -dc '0-9')" = 600 ] || _f2b_ok=no
    [ "$(fail2ban-client get sshd bantime 2>/dev/null | tr -dc '0-9')" = 3600 ] || _f2b_ok=no
    # effective ignoreip 逐 token 核对：写进文件不算，进程生效值
    # 必须含全部期望ignoreip，读不到/缺项都回滚不报成功。
    # shellcheck disable=SC2086
    if ! _exec_f2b_ignoreip_verified ${f2b_ignoreip:-127.0.0.0/8 ::1}; then
      echo "Fail2ban effective ignoreip 核对未通过（期望 ${f2b_ignoreip:-127.0.0.0/8 ::1}，实际 $(_exec_f2b_effective_ignoreip 2>/dev/null | paste -sd' ' - || echo 读不到)），正在还原配置。"
      _f2b_ok=no
    fi
    [ "$_f2b_reload_ok" = "yes" ] || _f2b_ok=no
  fi
  local _f2b_ba_state2="unknown"
  if [ "$_f2b_ok" = "yes" ]; then
    _f2b_ba_state2=$(_exec_f2b_banaction_state "$banaction" "$port_csv")
    if [ "$_f2b_ba_state2" = "contradicted" ]; then
      echo "Fail2ban 封禁动作（banaction=$banaction）实际验证没过：进程加载的动作或底层防火墙链对不上，封禁落不了地，正在还原配置。"
      _f2b_ok=no
    fi
  fi
  if [ "$_f2b_ok" != "yes" ]; then
    _exec_restore_file "$conf" "$backup" "fail2ban"
    local _f2b_restore_svc=no
    if _exec_f2b_restore_service "$was_active_state" "$was_enabled" "$([ "$was_active_state" = "yes" ] && echo yes)"; then
      _f2b_restore_svc=yes
      # 原本运行中还要验 jail 真加载，不只进程 active
      if [ "$was_active_state" = "yes" ] && ! fail2ban-client status sshd >/dev/null 2>&1; then
        _f2b_restore_svc=no
      fi
    fi
    if [ "$_EXEC_RESTORE_VERIFIED" != "yes" ] || [ "$_f2b_restore_svc" != "yes" ]; then
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
    elif [ "$installed_now" -eq 1 ]; then
      _EXEC_STEP_FAIL_CLASS="partial"
    else
      _EXEC_STEP_FAIL_CLASS="restored"
    fi
    _exec_detail "Fail2ban 没能启动或验证没过，配置与服务双维状态已还原（已装上的软件包保留）。下一步：journalctl -u fail2ban -n 50 看原因，修好后重跑这步选安装"
    _exec_hist "fail2ban" "rollback" "启动或 status 验证失败，恢复结果：$_EXEC_STEP_FAIL_CLASS"
    return 1
  fi
  local _f2b_enabled2
  if [ "$(_exec_service_enabled_state fail2ban)" != "enabled" ]; then
    systemctl enable fail2ban >/dev/null 2>&1 || true
  fi
  _f2b_enabled2=$(_exec_service_enabled_state fail2ban)
  # shellcheck disable=SC2034 # D_* 检测字段供后续步骤读取
  D_FAIL2BAN="active"
  if [ "$_f2b_ba_state2" = "verified" ] && [ "$_f2b_enabled2" = "enabled" ]; then
    _EXEC_STEP_STATE="success_verified"
  else
    _EXEC_STEP_STATE="unknown"
  fi
  _exec_hist "fail2ban" "enable" "sshd jail 实际端口 $port_csv，backend=$f2b_backend，banaction=$banaction（实际验证：$_f2b_ba_state2），maxretry=10 findtime=600 bantime=3600，ignoreip=${f2b_ignoreip:-127.0.0.0/8 ::1}"
  if [ -n "$_f2b_temp_cmd" ]; then
    local _temp_effective
    _temp_effective=$(fail2ban-client get sshd ignorecommand 2>/dev/null || true)
    if [[ "$_temp_effective" == *"<ip>"* && "$_temp_effective" == *"$session_ip"* && "$_temp_effective" == *"date +%s"* && "$_temp_effective" != *"%%s"* && "$_temp_effective" == *"-lt $_f2b_expiry"* ]]; then
      fail2ban-client set sshd unbanip "$session_ip" >/dev/null 2>&1 || true
      echo "当前管理来源临时保护已加载，1 小时后自动失效（不加入永久白名单）。"
    else
      _EXEC_STEP_STATE=unknown; echo '临时防误封策略未能核对，保留当前窗口。'
    fi
  elif [ -n "$session_ip" ]; then
    echo '存在已有自定义防误封策略或未能设置临时保护，未覆盖原策略。'
  fi
  if [ -n "$session_ip" ]; then
    if [ "$_f2b_ba_state2" = "verified" ]; then
      _exec_detail "Fail2ban 已启用：保护 SSH 实际端口 $port_csv，10 分钟内 10 次失败，$(_exec_f2b_ban_scope_text "$banaction") 1 小时，封禁方式 $banaction 已验证能生效；当前会话 IP $session_ip 不写进永久白名单，白名单 ${f2b_ignoreip:-127.0.0.0/8 ::1}"
    else
      _exec_detail "Fail2ban 已启用但封禁方式 $banaction 未能验证能生效（状态 $(_exec_zh "$_f2b_ba_state2")）：保护 SSH 实际端口 $port_csv，10 分钟内 10 次失败，$(_exec_f2b_ban_scope_text "$banaction") 1 小时；当前会话 IP $session_ip 不写进永久白名单，白名单 ${f2b_ignoreip:-127.0.0.0/8 ::1}"
    fi
  else
    if [ "$_f2b_ba_state2" = "verified" ]; then
      _exec_detail "Fail2ban 已启用（开机自启：$(_exec_zh "$_f2b_enabled2")）：保护 SSH 实际端口 $port_csv，10 分钟内 10 次失败，$(_exec_f2b_ban_scope_text "$banaction") 1 小时，封禁方式 $banaction 已验证能生效，ignoreip ${f2b_ignoreip:-127.0.0.0/8 ::1}（查看 fail2ban-client status sshd / get sshd actions）"
    else
      _exec_detail "Fail2ban 已启用（开机自启：$(_exec_zh "$_f2b_enabled2")）但封禁方式 $banaction 未能验证能生效（状态 $(_exec_zh "$_f2b_ba_state2")），ignoreip ${f2b_ignoreip:-127.0.0.0/8 ::1}（查看 fail2ban-client status sshd / get sshd actions）"
    fi
  fi
  return 0
}

# ---------- 5.2.0 一条龙新功能：快照/续跑/交接单/业务复检 ----------
# 架构：状态文件（进度/交接单）走 state.sh 原子写；快照只拍搭子实际
# 会改的配置类文件（含不存在状态），存 state_dir/snapshots/<时间>-<标签>，
# manifest.tsv 记类型/sha256/权限/链接目标，恢复前逐项验完整；
# 业务复检只比开始前记录的监听与面板服务，不猜业务健康。
# 范围克制：回滚不卸载包、不删数据、不动 authorized_keys（密钥不回滚），
# Swap 只恢复 fstab 文件不关正在用的 Swap。

_EXEC_SNAPSHOT_DIR=""
_EXEC_SNAPSHOT_ID=""
_EXEC_SNAPSHOT_ERROR=""
_EXEC_BIZ_CAPTURED=""
_EXEC_BIZ_LISTENERS=""
_EXEC_BIZ_SERVICES=""
_EXEC_BIZ_ENTRIES=""
_EXEC_BIZ_VERDICT=""
_EXEC_BIZ_DETAIL=""
_EXEC_RESUME=""
_EXEC_HANDOVER_PATH=""

# Stable legacy slot IDs are NOT display ordinals. Keeping these IDs preserves v5 progress.
_exec_step_order() { printf '%s\n' '2 4 1 3 5 6 8 7 9'; }
_exec_step_number() {
  case "$1" in 2) echo 1;; 4) echo 2;; 1) echo 3;; 3) echo 4;; 5|6|9) echo "$1";; 8) echo 7;; 7) echo 8;; esac
}
_exec_step_key() {
  case "$1" in
    1) echo apt-all ;; 2) echo timezone ;; 3) echo journal ;;
    4) echo tcpfit ;; 5) echo unattended ;; 6) echo ssh-key-optional ;;
    7) echo ufw ;; 8) echo ssh-port ;; 9) echo fail2ban ;;
  esac
}
# 快照文件清单：一条龙九步实际会改的配置类文件，一处定义，
# 拍快照与恢复校验共用（恢复只认这份清单，清单外路径一律拒绝）。
_exec_snapshot_files() {
  cat <<'EOF'
/etc/hosts
/etc/localtime
/etc/timezone
/etc/systemd/journald.conf.d/99-vpsdazi.conf
/etc/apt/apt.conf.d/52vpsdazi-unattended.conf
/etc/security/limits.d/99-vpsdazi-nofile.conf
/etc/systemd/system.conf.d/99-vpsdazi-nofile.conf
/etc/sysctl.d/99-vpsdazi-bbr.conf
/etc/sysctl.d/99-vpsdazi-swappiness.conf
/etc/sysctl.d/99-tcpfit.conf
/etc/fstab
/etc/ufw/user.rules
/etc/ufw/user6.rules
/etc/ufw/ufw.conf
/etc/default/ufw
/etc/fail2ban/jail.d/vpsdazi-sshd.local
/etc/ssh/sshd_config
/etc/ssh/sshd_config.d/00-vpsdazi.conf
/etc/ssh/sshd_config.d/00-vpsdazi-port.conf
/etc/systemd/system/ssh.socket.d/override.conf
/etc/systemd/system/sshd.socket.d/override.conf
/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf
/etc/systemd/system/sshd.socket.d/zz-vpsdazi.conf
EOF
}
_exec_snapshot_path_allowed() {
  local p
  while IFS= read -r p; do
    [ "$p" = "$1" ] && return 0
  done <<EOF
$(_exec_snapshot_files)
EOF
  return 1
}
_exec_snapshot_root() { echo "$(state_dir)/snapshots"; }
_exec_snapshot_dirs() { # 按时间升序，每行一个快照目录（只认带 manifest 的）
  local root
  root=$(_exec_snapshot_root)
  [ -d "$root" ] || return 0
  find "$root" -mindepth 1 -maxdepth 1 -type d ! -name '.tmp.*' \
    -printf '%T@\t%p\n' 2>/dev/null | sort -n -k1,1 | cut -f2- | \
    while IFS= read -r d; do [ -f "$d/manifest.tsv" ] && printf '%s\n' "$d"; done
}
_exec_sha256_of() {
  [ -f "$1" ] || { echo none; return 0; }
  sha256sum "$1" 2>/dev/null | awk '{print $1}'
}
# 快照 absent 的 UFW 包配置文件：absent 只证明快照时该文件
# 不存在，不断言当时未安装。恢复时 ufw 命令存在则保留现包
# 配置不删除（删掉会让已装的包配置残缺），包不卸载，服务
# 状态按快照恢复。判定只认这四文件 + 当前 ufw 命令存在。
_exec_snapshot_ufw_pkg_file() {
  case "$1" in
    /etc/ufw/user.rules|/etc/ufw/user6.rules|/etc/ufw/ufw.conf|/etc/default/ufw) return 0 ;;
    *) return 1 ;;
  esac
}
_exec_snapshot_ufw_absent_preserve() { # logical
  _exec_snapshot_ufw_pkg_file "$1" && command -v ufw >/dev/null 2>&1
}
_exec_snapshot_has_absent_ufw_pkg() { # dir
  [ -r "$1/manifest.tsv" ] && awk -F'\t' '$2=="absent" && ($1=="/etc/ufw/user.rules" || $1=="/etc/ufw/user6.rules" || $1=="/etc/ufw/ufw.conf" || $1=="/etc/default/ufw") { f=1 } END { exit !f }' "$1/manifest.tsv" 2>/dev/null
}
# 旧快照确证未安装：ufw_enabled=unknown 且 boot=not-found 且
# 四个包文件全 absent，三证据齐全才可按未启用恢复；证据不足
# 保持 unknown 停手，不无条件转换。
_exec_snapshot_ufw_unknown_uninstalled() { # dir
  [ "$(_exec_snapshot_meta "$1" ufw_enabled)" = "unknown" ] || return 1
  [ "$(_exec_snapshot_meta "$1" ufw_boot_enabled)" = "not-found" ] || return 1
  [ -r "$1/manifest.tsv" ] || return 1
  awk -F'\t' '$2=="absent" && ($1=="/etc/ufw/user.rules" || $1=="/etc/ufw/user6.rules" || $1=="/etc/ufw/ufw.conf" || $1=="/etc/default/ufw") { c[$1]=1 } END { exit !(c["/etc/ufw/user.rules"] && c["/etc/ufw/user6.rules"] && c["/etc/ufw/ufw.conf"] && c["/etc/default/ufw"]) }' "$1/manifest.tsv" 2>/dev/null
}
# boot 值归一化（$1=meta 值 $2=快照目录）：not-found 是 unit
# 确证不存在，按 disabled；空值只有未装证据（快照 manifest
# 有 absent 包文件）才按 disabled，无证据是真 unknown（采集
# 已装读不到记空），恢复不得当 disabled 真 disable；其余
# 原样（怪值恢复侧仍报部分不猜）。当前无 ufw 命令不是快照
# 证据，不在此归一化（核验口径见 _exec_snapshot_boot_verify）。
_exec_snapshot_boot_normalize() {
  case "${1:-}" in
    not-found) echo disabled ;;
    '')
      if [ -n "${2:-}" ] && _exec_snapshot_has_absent_ufw_pkg "$2"; then
        echo disabled
      else
        echo unknown
      fi ;;
    *) echo "$1" ;;
  esac
}
# boot 核验统一口径（apply/pre/安全网三入口 + 采集同口径）：
# want=disabled 时 is-enabled 为 disabled/not-found 确证未自启
# 通过，空值仅无 ufw 命令时通过（采集空+无命令记 disabled）；
# want=enabled/masked 须 ufw 命令存在且 is-enabled 恰为该值，
# 无命令不假通过；unknown/怪值永不通过。
_exec_snapshot_boot_verify() { # want
  local cur
  cur=$(systemctl is-enabled ufw 2>/dev/null | head -n1)
  case "${1:-}" in
    disabled)
      case "$cur" in
        disabled|not-found) return 0 ;;
        '') ! command -v ufw >/dev/null 2>&1 ;;
        *) return 1 ;;
      esac ;;
    enabled|masked)
      command -v ufw >/dev/null 2>&1 && [ "$cur" = "$1" ] ;;
    *) return 1 ;;
  esac
}
# boot 恢复+核验：enabled/disabled 才动，masked 不自动 unmask
# 只核验，unknown/怪值不动不猜；无命令时 enabled/masked 不
# 假通过（verify 拦），disabled 不强求 disable 但仍核验。
_exec_snapshot_boot_apply() { # want
  case "${1:-}" in
    enabled)
      command -v ufw >/dev/null 2>&1 || return 1
      systemctl enable ufw >/dev/null 2>&1 || true ;;
    disabled)
      if command -v ufw >/dev/null 2>&1; then
        # not-found 时 disable 必失败，成败由下面核验裁决
        systemctl disable ufw >/dev/null 2>&1 || true
      fi ;;
    masked) ;;
    *) return 1 ;;
  esac
  _exec_snapshot_boot_verify "$1"
}
_exec_ufw_enabled_state() { # yes/no/unknown：先读持久化配置，再看实际状态
  local conf v
  conf=$(sysroot_path /etc/ufw/ufw.conf)
  if [ -f "$conf" ]; then
    v=$(sed -n 's/^ENABLED=//p' "$conf" | tail -n1 | tr -d ' \r')
    case "$v" in yes|no) echo "$v"; return 0 ;; esac
  fi
  # 未安装确证未启用：conf 缺失且 ufw 命令不存在。conf 在但
  # ENABLED 读不懂仍 unknown，不猜 no。
  if [ ! -f "$conf" ] && ! command -v ufw >/dev/null 2>&1; then
    echo no; return 0
  fi
  if command -v ufw >/dev/null 2>&1; then
    if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then echo yes; return 0; fi
    if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then echo no; return 0; fi
  fi
  echo unknown
}
_exec_service_active_state() { # unit -> yes/no/unknown
  local v
  command -v systemctl >/dev/null 2>&1 || { echo unknown; return 0; }
  v=$(systemctl is-active "$1" 2>/dev/null | head -n1)
  case "$v" in
    active) echo yes ;;
    inactive|failed) echo no ;;
    *) echo unknown ;;
  esac
}
_exec_timer_enabled_state() { # unit -> enabled/disabled/unknown
  local v
  command -v systemctl >/dev/null 2>&1 || { echo unknown; return 0; }
  v=$(systemctl is-enabled "$1" 2>/dev/null | head -n1)
  case "$v" in enabled|disabled) echo "$v" ;; *) echo unknown ;; esac
}
_exec_service_enabled_state() { _exec_timer_enabled_state "$1"; }
# Fail2ban 未安装时 is-enabled 读不到，但原状确证是未运行+未自启，
# 记 disabled 才能回滚新装后被 preset 启用的服务；装了却读不到
# （masked/static 等）保持 unknown 不猜。
_exec_f2b_enabled_snapshot_state() {
  local v; v=$(_exec_service_enabled_state fail2ban)
  if [ "$v" = "unknown" ] && ! command -v fail2ban-client >/dev/null 2>&1; then
    echo disabled
  else
    echo "$v"
  fi
}
# Fail2ban 双维还原：active 与 enabled 独立四象限，只 stop 不 disable
# 会留开机自启。unknown 维不动不猜、整体未验证。第三参 restart=yes 时
# active 维强制重启加载已还原配置。双维复读都对才返回 0。
_exec_f2b_restore_service() { # was_active(yes/no/unknown) was_enabled(enabled/disabled/unknown) [restart=yes]
  # 第三参口径统一：yes=强制重启加载已还原配置（旧写法 restart
  # 同义兼容），空=只在未运行时拉起。调用方一律传 yes。
  local want_active="$1" want_enabled="$2" restart="${3:-}" ok=yes try=0
  case "$want_active" in
    yes)
      if [ "$restart" = "yes" ] || [ "$restart" = "restart" ] || [ "$(_exec_service_active_state fail2ban)" != "yes" ]; then
        systemctl restart fail2ban >/dev/null 2>&1 || true
        while [ "$try" -lt 8 ] && [ "$(_exec_service_active_state fail2ban)" != "yes" ]; do
          try=$((try + 1)); sleep 1
        done
      fi
      ;;
    no) systemctl stop fail2ban >/dev/null 2>&1 || true ;;
    *) ok=no ;;
  esac
  case "$want_enabled" in
    enabled) systemctl enable fail2ban >/dev/null 2>&1 || true ;;
    disabled) systemctl disable fail2ban >/dev/null 2>&1 || true ;;
    *) ok=no ;;
  esac
  case "$want_active" in
    yes) [ "$(_exec_service_active_state fail2ban)" = "yes" ] || ok=no ;;
    no) [ "$(_exec_service_active_state fail2ban)" = "no" ] || ok=no ;;
  esac
  case "$want_enabled" in
    # 核验与采集同口径：未安装（无 fail2ban-client 且自启读不到）
    # 确证未自启，want disabled 通过；want enabled 仍对不上失败，
    # 已安装 masked/static 读作 unknown 同样失败，不冒充 disabled。
    enabled|disabled) [ "$(_exec_f2b_enabled_snapshot_state)" = "$want_enabled" ] || ok=no ;;
  esac
  [ "$ok" = "yes" ]
}
# 拍快照：临时目录里建全、逐文件验 sha、最后改名成正式目录，
# 中途失败不留半份冒充完整快照。成功设 _EXEC_SNAPSHOT_DIR/ID。
_exec_snapshot_capture() { # label
  local label="${1:-oneclick}" root tmp dest ts n logical actual mirror
  local type sha mode target owner _ufw_boot
  _EXEC_SNAPSHOT_ERROR=""
  label=$(printf '%s' "$label" | tr -cd 'a-zA-Z0-9-')
  [ -n "$label" ] || label="oneclick"
  if ! declare -F state_ensure_dir >/dev/null 2>&1; then
    _EXEC_SNAPSHOT_ERROR="状态目录机制不可用"
    return 1
  fi
  state_ensure_dir >/dev/null || { _EXEC_SNAPSHOT_ERROR="状态目录不可用"; return 1; }
  root=$(_exec_snapshot_root)
  if [ -L "$root" ]; then
    _EXEC_SNAPSHOT_ERROR="快照目录是软链接，拒绝使用"
    return 1
  fi
  mkdir -p "$root" 2>/dev/null || { _EXEC_SNAPSHOT_ERROR="快照目录建不了"; return 1; }
  chmod 700 "$root" 2>/dev/null || { _EXEC_SNAPSHOT_ERROR="快照目录权限设置失败（chmod 700）"; return 1; }
  tmp=$(mktemp -d "$root/.tmp.XXXXXX") || { _EXEC_SNAPSHOT_ERROR="快照临时目录建不了"; return 1; }
  chmod 700 "$tmp" 2>/dev/null || { rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照临时目录权限设置失败（chmod 700）"; return 1; }
  mkdir -p "$tmp/files" || { rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照目录建不了"; return 1; }
  : > "$tmp/manifest.tsv"
  while IFS= read -r logical; do
    [ -n "$logical" ] || continue
    actual=$(sysroot_path "$logical")
    mirror="$tmp/files$logical"
    if [ -L "$actual" ]; then
      type="symlink"; sha="none"; mode="-"
      owner=$(stat -c '%u:%g' "$actual" 2>/dev/null) || { rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="读不到文件属主：$logical"; return 1; }
      target=$(readlink "$actual" 2>/dev/null)
      if [ -z "$target" ]; then
        rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="读不到软链接目标：$logical"; return 1
      fi
      if ! mkdir -p "$(dirname "$mirror")" || ! ln -s "$target" "$mirror"; then
        rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照软链接失败：$logical"; return 1
      fi
    elif [ -f "$actual" ]; then
      type="file"; target="-"
      mode=$(stat -c '%a' "$actual" 2>/dev/null) || { rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="读不到文件权限：$logical"; return 1; }
      owner=$(stat -c '%u:%g' "$actual" 2>/dev/null) || { rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="读不到文件属主：$logical"; return 1; }
      sha=$(_exec_sha256_of "$actual")
      mkdir -p "$(dirname "$mirror")" || { rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照目录建不了：$logical"; return 1; }
      if ! cp -a "$actual" "$mirror" 2>/dev/null; then
        rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照复制失败：$logical"; return 1
      fi
      if [ "$sha" = "none" ] || [ "$(_exec_sha256_of "$mirror")" != "$sha" ]; then
        rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照校验失败：$logical"; return 1
      fi
    elif [ ! -e "$actual" ]; then
      type="absent"; sha="none"; mode="-"; target="-"; owner="-"
    else
      rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="$logical 不是普通文件/软链接，无法快照"; return 1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$logical" "$type" "$sha" "$mode" "$target" "$owner" >> "$tmp/manifest.tsv" || {
      rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照清单写入失败"; return 1; }
  done <<EOF
$(_exec_snapshot_files)
EOF
  _ufw_boot=$(systemctl is-enabled ufw 2>/dev/null | head -n1)
  # boot 采集与核验同口径：not-found 是 unit 确证不存在，记
  # disabled；空值只在无 ufw 命令时记 disabled，已装却读不到
  # 保持空（真 unknown，恢复侧无 absent 证据不归一化）。
  case "$_ufw_boot" in
    not-found) _ufw_boot=disabled ;;
    '') command -v ufw >/dev/null 2>&1 || _ufw_boot=disabled ;;
  esac
  {
    printf 'created_at=%s\n' "$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"
    printf 'label=%s\n' "$label"
    printf 'mode=%s\n' "$(_exec_mode_name)"
    printf 'ssh_ports=%s\n' "$(_d D_SSH_PORTS unknown)"
    printf 'ufw_enabled=%s\n' "$(_exec_ufw_enabled_state)"
    printf 'ufw_boot_enabled=%s\n' "$_ufw_boot"
    printf 'fail2ban_active=%s\n' "$(_exec_service_active_state fail2ban)"
    printf 'fail2ban_enabled=%s\n' "$(_exec_f2b_enabled_snapshot_state)"
    printf 'apt_daily_timer=%s\n' "$(_exec_timer_enabled_state apt-daily.timer)"
    printf 'apt_daily_upgrade_timer=%s\n' "$(_exec_timer_enabled_state apt-daily-upgrade.timer)"
    printf 'timezone=%s\n' "$(_d D_TIMEZONE unknown)"
  } > "$tmp/meta.txt" || { rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照元信息写入失败"; return 1; }
  chmod 600 "$tmp/manifest.tsv" "$tmp/meta.txt" 2>/dev/null || { rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照清单权限设置失败（chmod 600）"; return 1; }
  if ! _exec_snapshot_verify "$tmp" >/dev/null 2>&1; then
    rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照完整性自检未通过"; return 1
  fi
  ts=$(date '+%Y%m%d-%H%M%S')
  dest="$root/${ts}-${label}"
  n=2
  while [ -e "$dest" ]; do dest="$root/${ts}-${label}-${n}"; n=$((n + 1)); done
  if ! mv "$tmp" "$dest"; then
    rm -rf "$tmp"; _EXEC_SNAPSHOT_ERROR="快照落盘失败"; return 1
  fi
  _EXEC_SNAPSHOT_DIR="$dest"
  _EXEC_SNAPSHOT_ID=$(basename "$dest")
  _exec_hist "snapshot" "capture" "$_EXEC_SNAPSHOT_ID（$label）"
  return 0
}
# 验快照完整：清单齐全（与文件清单一一对应）、路径只认快照文件清单、
# 文件 sha 对得上、软链接目标对得上、absent 的镜像确实不存在。
_exec_snapshot_verify() { # dir；失败原因打到 stderr
  local dir="$1" manifest="$1/manifest.tsv" logical type sha mode target owner
  local count=0 expect seen=" " dmode
  if [ -L "$dir" ] || [ -L "$manifest" ] || [ -L "$dir/meta.txt" ] || [ ! -f "$manifest" ] || [ ! -f "$dir/meta.txt" ]; then
    echo "快照不完整：缺清单或元信息（$dir）" >&2; return 1
  fi
  dmode=$(stat -c '%a' "$dir" 2>/dev/null) || { echo "快照目录权限读不到，已拒绝。" >&2; return 1; }
  [ "$dmode" = "700" ] || { echo "快照目录权限不是 700（实际 $dmode），已拒绝。" >&2; return 1; }
  expect=$(_exec_snapshot_files | grep -c .)
  while IFS="$(printf '\t')" read -r logical type sha mode target owner; do
    [ -n "${logical:-}" ] || continue
    count=$((count + 1))
    if ! _exec_snapshot_path_allowed "$logical"; then
      echo "快照清单含清单外路径 $logical，已拒绝。" >&2; return 1
    fi
    case "$seen" in *" $logical "*) echo "快照清单重复 $logical，已拒绝。" >&2; return 1 ;; esac
    seen="$seen$logical "
    # owner 第 6 列为新清单；旧 5 列清单 owner 空，按旧格式兼容，
    # 恢复时只验 mode 并明说 owner 无记录。有值必须 uid:gid。
    case "${owner:-}" in ''|-) ;; *[!0-9:]*|:*|*:|*:*:*) echo "快照清单属主格式不对：$logical $owner" >&2; return 1 ;; esac
    case "$type" in
      file)
        case "${mode:-}" in ''|*[!0-9]*) echo "快照清单权限格式不对：$logical $mode" >&2; return 1 ;; esac
        if [ -L "$dir/files$logical" ] || [ ! -f "$dir/files$logical" ]; then
          echo "快照文件缺失或为软链接：$logical" >&2; return 1
        fi
        if ! printf '%s' "${sha:-}" | grep -Eq '^[0-9a-f]{64}$' \
           || [ "$(_exec_sha256_of "$dir/files$logical")" != "$sha" ]; then
          echo "快照校验和对不上：$logical（可能损坏或被改过）" >&2; return 1
        fi ;;
      symlink)
        if [ -z "${target:-}" ] || [ "$target" = "-" ] \
           || [ ! -L "$dir/files$logical" ] \
           || [ "$(readlink "$dir/files$logical" 2>/dev/null)" != "$target" ]; then
          echo "快照软链接对不上：$logical" >&2; return 1
        fi ;;
      absent)
        if [ -e "$dir/files$logical" ] || [ -L "$dir/files$logical" ]; then
          echo "快照记录为不存在但镜像存在：$logical" >&2; return 1
        fi ;;
      *) echo "快照清单类型不认识：$logical $type" >&2; return 1 ;;
    esac
  done < "$manifest"
  if [ "$count" -ne "$expect" ]; then
    echo "快照清单不齐全：应 $expect 项，实际 $count 项，已拒绝恢复。" >&2
    return 1
  fi
  grep -q '^created_at=' "$dir/meta.txt" || { echo "快照元信息缺创建时间，已拒绝。" >&2; return 1; }
  return 0
}
_exec_snapshot_meta() { # dir key
  sed -n "s/^$2=//p" "$1/meta.txt" 2>/dev/null | head -n1
}

# ---------- 业务存活复检 ----------
# 开始前记录原监听（除 SSH 端口，改端口不算业务异常）与面板服务
# （x-ui/s-ui：unit 文件在或状态可识别才记录，不凭空记 unknown）。
_exec_biz_capture() {
  local listeners ssh p out="" unit v
  listeners=$(_d D_LISTENERS_TCP unknown)
  ssh=$(_d D_SSH_PORTS unknown)
  if [ "$listeners" = "unknown" ]; then
    _EXEC_BIZ_LISTENERS="unknown"
  elif [ "$listeners" = "none" ]; then
    _EXEC_BIZ_LISTENERS="none"
  else
    local old_ifs="${IFS-$' \t\n'}"; IFS=','
    # shellcheck disable=SC2206
    local -a ports=($listeners)
    IFS="$old_ifs"
    for p in "${ports[@]}"; do
      case "$p" in 68|546|5353|5355) continue ;; esac
      case ",$ssh," in *",$p,"*) continue ;; esac
      out="${out:+$out,}$p"
    done
    _EXEC_BIZ_LISTENERS="${out:-none}"
  fi
  # 分层记录：端口/协议/对外或回环/进程（IPv4和IPv6两边同端口多条各记）
  _EXEC_BIZ_ENTRIES=""
  if [ "$(_d D_LISTENER_DETAIL unknown)" != "unknown" ] && [ "$(_d D_LISTENER_DETAIL unknown)" != "none" ]; then
    local _proto _addr _proc _port _scope _line
    while IFS= read -r _line; do
      [ -n "$_line" ] || continue
      # shellcheck disable=SC2086
      set -- $_line
      _proto="${1:-unknown}"; _addr="${2:-}"; _proc="${3:-unknown}"
      _port="${_addr##*:}"
      case "$_port" in ''|*[!0-9]*) continue ;; esac
      case "$_port" in 68|546|5353|5355) continue ;; esac
      case ",$ssh," in *",$_port,"*) continue ;; esac
      case "$_addr" in
        127.*:*|'[::1]:'*) _scope="loop" ;;
        0.0.0.0:*|'[::]:'*) _scope="ext" ;;
        *) _scope="addr" ;;
      esac
      _proc=$(printf '%s' "$_proc" | tr -cd 'A-Za-z0-9._-')
      [ -n "$_proc" ] || _proc="unknown"
      _EXEC_BIZ_ENTRIES="${_EXEC_BIZ_ENTRIES:+$_EXEC_BIZ_ENTRIES,}${_port}/${_proto}/${_scope}/${_proc}"
    done <<EOF2
$(_d D_LISTENER_DETAIL unknown)
EOF2
  fi
  _EXEC_BIZ_SERVICES=""
  for unit in x-ui s-ui; do
    v=$(_exec_service_active_state "$unit")
    # is-active 对不存在的 unit 也回 inactive，只认 unit 文件在或真运行中
    if [ -e "$(sysroot_path "/etc/systemd/system/${unit}.service")" ] \
       || [ -e "$(sysroot_path "/usr/local/${unit}")" ] \
       || [ "$v" = "yes" ]; then
      _EXEC_BIZ_SERVICES="${_EXEC_BIZ_SERVICES:+$_EXEC_BIZ_SERVICES,}${unit}=${v}"
    fi
  done
  _EXEC_BIZ_CAPTURED="yes"
}
# 跑完复检（调用前须已 detect_collect 刷新）：verdict=ok/bad/unknown/none。
# 异常只认证据：原监听消失、原运行面板停了；读不到一律无法确认不假成功。
_exec_biz_recheck() {
  local missing="" unknown_parts="" alive="" p pair unit was now
  _EXEC_BIZ_VERDICT="none"; _EXEC_BIZ_DETAIL=""
  [ "${_EXEC_BIZ_CAPTURED:-}" = "yes" ] || {
    _EXEC_BIZ_DETAIL="未记录开始前业务状态，无法复检"; _EXEC_BIZ_VERDICT="unknown"; return 0; }
  if [ "$_EXEC_BIZ_LISTENERS" = "unknown" ]; then
    unknown_parts="开始前监听端口无法确认"
  elif [ "$_EXEC_BIZ_LISTENERS" != "none" ]; then
    if [ "$(_d D_LISTENERS_TCP unknown)" = "unknown" ]; then
      unknown_parts="现在监听端口无法确认"
    else
      local old_ifs="${IFS-$' \t\n'}"; IFS=','
      # shellcheck disable=SC2206
      local -a ports=($_EXEC_BIZ_LISTENERS)
      IFS="$old_ifs"
      for p in "${ports[@]}"; do
        case ",$(_d D_LISTENERS_TCP unknown)," in
          *",$p,"*) alive="${alive:+$alive,}$p" ;;
          *) missing="${missing:+$missing,}$p" ;;
        esac
      done
    fi
  fi
  if [ -n "$_EXEC_BIZ_SERVICES" ]; then
    local old_ifs2="${IFS-$' \t\n'}"; IFS=','
    # shellcheck disable=SC2206
    local -a pairs=($_EXEC_BIZ_SERVICES)
    IFS="$old_ifs2"
    for pair in "${pairs[@]}"; do
      unit="${pair%%=*}"; was="${pair#*=}"
      now=$(_exec_service_active_state "$unit")
      if [ "$was" = "yes" ] && [ "$now" = "no" ]; then
        missing="${missing:+$missing、}${unit} 服务已停"
      elif [ "$was" != "unknown" ] && [ "$now" = "unknown" ]; then
        unknown_parts="${unknown_parts:+$unknown_parts、}${unit} 服务状态无法确认"
      elif [ "$was" = "yes" ] && [ "$now" = "yes" ]; then
        alive="${alive:+$alive、}${unit} 运行中"
      fi
    done
  fi
  # 分层核对说明：检了什么、没检什么，不以端口断言业务正常
  local _layers="已检：监听端口"
  if [ -n "$_EXEC_BIZ_ENTRIES" ]; then
    local _uniq_entries
    _uniq_entries=$(printf '%s' "$_EXEC_BIZ_ENTRIES" | tr ',' '\n' | sort -u | paste -sd, -)
    _layers="$_layers（$_uniq_entries）"
  fi
  [ -n "$_EXEC_BIZ_SERVICES" ] && _layers="$_layers、面板 systemd 服务（$_EXEC_BIZ_SERVICES）"
  local _http_note="HTTP 未验（端口在不等于业务页面正常）"
  if [ -n "$alive" ] && command -v curl >/dev/null 2>&1; then
    local _hp _code
    for _hp in $(printf '%s' "$_EXEC_BIZ_LISTENERS" | tr ',' ' '); do
      case "$_hp" in 80|443|8080|8443|2053|2083|2087|2096) ;;
        *) continue ;; esac
      _code=$(curl -k -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$_hp/" 2>/dev/null)
      case "$_code" in ''|000)
        _code=$(curl -k -s -o /dev/null -w '%{http_code}' --max-time 2 "https://127.0.0.1:$_hp/" 2>/dev/null) ;;
      esac
      case "$_code" in ''|000) ;;
        *) _http_note="HTTP 层有响应（127.0.0.1:$_hp 返回 $_code，只证明有 HTTP 服务响应）"; break ;; esac
    done
  fi
  _layers="$_layers；$_http_note"
  case "$(_d D_DOCKER_PUBLISHED unknown)" in
    ''|none|unknown) ;;
    *) _layers="$_layers；Docker 已发布端口（$(_d D_DOCKER_PUBLISHED unknown)）可能绕过 UFW，复检不扩大暴露、未新增放行" ;;
  esac
  if [ "$(_d D_FW unknown)" = "ufw-active" ] && [ -n "$_EXEC_BIZ_ENTRIES" ]; then
    local _allow _e _ep _warned=" "
    _allow=$(_exec_handover_ufw_list)
    for _e in $(printf '%s' "$_EXEC_BIZ_ENTRIES" | tr ',' ' '); do
      case "$_e" in */ext/*)
        _ep="${_e%%/*}"
        # 同端口 v4/v6、tcp/udp 多条监听只提醒一次（真机交接单实证重复刷屏）
        case "$_warned" in *" $_ep "*) continue ;; esac
        case " $_allow " in *" $_ep "*|*" $_ep/tcp "*|*" $_ep/udp "*) ;;
          *) _warned="$_warned$_ep "
             _layers="$_layers；对外端口 $_ep 不在 UFW 放行清单（可能是来源限制或未放行，复检未擅自放行）" ;;
        esac ;;
      esac
    done
  fi
  if [ -n "$missing" ]; then
    _EXEC_BIZ_VERDICT="bad"
    _EXEC_BIZ_DETAIL="异常：开始前在的 $missing 现在没了。先不要关当前窗口：在当前窗口运行 systemctl status x-ui（面板不是 x-ui 就换成它的服务名；只是端口没了，先确认面板/网站程序还在跑），看到 active (running) 算服务在跑；再确认防火墙和云安全组放行了业务端口；然后重新打开业务地址，能正常用才算恢复。想退回优化前：在 vpsdazi history 选 8 快照回滚。"
  elif [ -n "$unknown_parts" ]; then
    _EXEC_BIZ_VERDICT="unknown"
    _EXEC_BIZ_DETAIL="无法确认：$unknown_parts。不要当已存活：重新打开你的业务地址或面板，能正常打开使用才算没事；打不开就先不要关当前窗口，按异常处理。"
  elif [ -n "$alive" ]; then
    _EXEC_BIZ_VERDICT="ok"
    _EXEC_BIZ_DETAIL="存活：开始前的业务监听/面板（$alive）跑完后仍在。"
  else
    _EXEC_BIZ_VERDICT="none"
    _EXEC_BIZ_DETAIL="开始前未记录到除 SSH 外的业务监听或面板服务，无可复检项（不代表业务一定正常）。"
  fi
  _EXEC_BIZ_DETAIL="$_EXEC_BIZ_DETAIL $_layers。"
  return 0
}

# ---------- 快照一键回滚（恢复到优化前） ----------
# 只恢复搭子改过的配置类文件：不卸载包、不删数据、不动密钥。
# 安全网：恢复前验完整+备份现状（再拍一份快照）；SSH 配置恢复后
# 先 sshd -t 语法校验、再生效、再验监听，任一失败退回恢复前现状；
# UFW 恢复启用时先确保 SSH 端口放行，启用验证失败就关 UFW 不锁死。
_EXEC_SNAP_APPLY_CHANGED=""
_exec_snapshot_apply_files() { # dir；逐文件恢复并验证，失败返回 1
  local dir="$1" logical type sha mode target owner actual mirror tmp before after cur_mode cur_owner
  _EXEC_SNAP_APPLY_CHANGED=""
  while IFS="$(printf '\t')" read -r logical type sha mode target owner; do
    [ -n "${logical:-}" ] || continue
    actual=$(sysroot_path "$logical")
    mirror="$dir/files$logical"
    if ! _exec_guard_write_path "$actual"; then
      echo "恢复被拦截：$logical 不在允许写入范围。" >&2; return 1
    fi
    before=$(_exec_sha256_of "$actual")
    [ -L "$actual" ] && before="symlink:$(readlink "$actual" 2>/dev/null)"
    case "$type" in
      absent)
        if { [ -e "$actual" ] || [ -L "$actual" ]; } && _exec_snapshot_ufw_absent_preserve "$logical"; then
          # 快照时该文件不存在、现 ufw 命令存在：包配置保留
          # 不删除，包不卸载，服务状态按快照恢复。
          echo "保留 $logical：快照时该文件不存在、现 ufw 命令存在，包配置保留不删除（包不卸载）。"
          after="$before"
        else
          if [ -e "$actual" ] || [ -L "$actual" ]; then
            rm -f "$actual" || { echo "恢复失败：删不掉 $logical" >&2; return 1; }
            _EXEC_SNAP_APPLY_CHANGED="${_EXEC_SNAP_APPLY_CHANGED} $logical"
          fi
          if [ -e "$actual" ] || [ -L "$actual" ]; then
            echo "恢复验证失败：$logical 应不存在但还在。" >&2; return 1
          fi
          after="none"
        fi ;;
      symlink)
        if [ -L "$actual" ] && [ "$(readlink "$actual" 2>/dev/null)" = "$target" ]; then
          :
        else
          mkdir -p "$(dirname "$actual")" || return 1
          tmp="$(dirname "$actual")/.vpsdazi-snap.$$"
          rm -f "$tmp"
          if ! ln -s "$target" "$tmp" || ! mv -f "$tmp" "$actual"; then
            rm -f "$tmp"; echo "恢复失败：重建软链接 $logical" >&2; return 1
          fi
          _EXEC_SNAP_APPLY_CHANGED="${_EXEC_SNAP_APPLY_CHANGED} $logical"
        fi
        if [ ! -L "$actual" ] || [ "$(readlink "$actual" 2>/dev/null)" != "$target" ]; then
          echo "恢复验证失败：$logical 链接目标不对。" >&2; return 1
        fi
        if [ -n "${owner:-}" ] && [ "$owner" != "-" ]; then
          chown -h "$owner" "$actual" 2>/dev/null || { echo "恢复失败：$logical 属主设置失败（应 $owner）。" >&2; return 1; }
          cur_owner=$(stat -c '%u:%g' "$actual" 2>/dev/null) || { echo "恢复验证失败：$logical 属主读不到。" >&2; return 1; }
          [ "$cur_owner" = "$owner" ] || { echo "恢复验证失败：$logical 属主应 $owner 实际 $cur_owner。" >&2; return 1; }
        fi
        after="symlink:$target" ;;
      file)
        if [ ! -L "$actual" ] && [ -f "$actual" ] && [ "$(_exec_sha256_of "$actual")" = "$sha" ]; then
          :
        else
          mkdir -p "$(dirname "$actual")" || return 1
          tmp=$(mktemp "$(dirname "$actual")/.vpsdazi-snap.XXXXXX") || return 1
          if ! cp -a "$mirror" "$tmp" 2>/dev/null; then
            rm -f "$tmp"; echo "恢复失败：复制 $logical" >&2; return 1
          fi
          chmod "$mode" "$tmp" 2>/dev/null || { rm -f "$tmp"; echo "恢复失败：$logical 权限设置失败（chmod $mode）。" >&2; return 1; }
          if [ -n "${owner:-}" ] && [ "$owner" != "-" ]; then
            chown "$owner" "$tmp" 2>/dev/null || { rm -f "$tmp"; echo "恢复失败：$logical 属主设置失败（应 $owner）。" >&2; return 1; }
          fi
          if ! mv "$tmp" "$actual"; then
            rm -f "$tmp"; echo "恢复失败：替换 $logical" >&2; return 1
          fi
          _EXEC_SNAP_APPLY_CHANGED="${_EXEC_SNAP_APPLY_CHANGED} $logical"
        fi
        # 内容已一致也要修/验 mode+owner：同内容错权限不算恢复完成
        chmod "$mode" "$actual" 2>/dev/null || { echo "恢复失败：$logical 权限设置失败（chmod $mode）。" >&2; return 1; }
        if [ -n "${owner:-}" ] && [ "$owner" != "-" ]; then
          chown "$owner" "$actual" 2>/dev/null || { echo "恢复失败：$logical 属主设置失败（应 $owner）。" >&2; return 1; }
        fi
        cur_mode=$(stat -c '%a' "$actual" 2>/dev/null) || { echo "恢复验证失败：$logical 权限读不到。" >&2; return 1; }
        # stat %a 去前导零（0644->644），清单同口径比较
        [ "$cur_mode" = "$mode" ] || [ "$cur_mode" = "${mode#0}" ] || { echo "恢复验证失败：$logical 权限应 $mode 实际 $cur_mode。" >&2; return 1; }
        if [ -n "${owner:-}" ] && [ "$owner" != "-" ]; then
          cur_owner=$(stat -c '%u:%g' "$actual" 2>/dev/null) || { echo "恢复验证失败：$logical 属主读不到。" >&2; return 1; }
          [ "$cur_owner" = "$owner" ] || { echo "恢复验证失败：$logical 属主应 $owner 实际 $cur_owner。" >&2; return 1; }
        fi
        if [ -L "$actual" ] || [ "$(_exec_sha256_of "$actual")" != "$sha" ]; then
          echo "恢复验证失败：$logical 校验和与快照不一致。" >&2; return 1
        fi
        after="$sha" ;;
    esac
    if declare -F managed_record >/dev/null 2>&1; then
      managed_record "$actual" "$before" "$after" "snapshot-restore" >/dev/null 2>&1 || {
        echo "恢复验证失败：$logical 已恢复但变更记录写不进，后续冲突检测不可信。" >&2; return 1; }
    fi
  done < "$dir/manifest.tsv"
  return 0
}
# 冲突检测：当前内容既不等于快照、也不等于搭子最后写入的版本
# (managed.tsv 最新 after)，说明可能被外部改过，恢复会覆盖它。
_exec_snapshot_conflicts() { # dir -> 冲突路径列表（空格分隔）
  # 当前与快照不同，且（无 managed 记录 或 当前不等于搭子最后写入）
  # 即冲突：无记录不等于没人改过，外部改动同样会被恢复覆盖。
  # 当前等于快照、或等于 managed after（搭子自己的改动）不冲突。
  local dir="$1" logical type sha mode target owner actual cur managed_after out=""
  local managed; managed="$(state_dir)/managed.tsv"
  while IFS="$(printf '\t')" read -r logical type sha mode target owner; do
    [ -n "${logical:-}" ] || continue
    actual=$(sysroot_path "$logical")
    case "$type" in
      file)
        if [ -L "$actual" ]; then cur="symlink:$(readlink "$actual" 2>/dev/null)"
        elif [ -f "$actual" ]; then cur=$(_exec_sha256_of "$actual")
        elif [ -e "$actual" ]; then cur="other"
        else cur="none"; fi
        [ "$cur" = "$sha" ] && continue ;;
      symlink)
        if [ -L "$actual" ] && [ "$(readlink "$actual" 2>/dev/null)" = "$target" ]; then continue; fi
        if [ -L "$actual" ]; then cur="symlink:$(readlink "$actual" 2>/dev/null)"
        elif [ -f "$actual" ]; then cur=$(_exec_sha256_of "$actual")
        elif [ -e "$actual" ]; then cur="other"
        else cur="none"; fi ;;
      absent)
        [ -e "$actual" ] || [ -L "$actual" ] || continue
        # absent UFW 包配置恢复时保留不覆盖，不算冲突
        _exec_snapshot_ufw_absent_preserve "$logical" && continue
        if [ -L "$actual" ]; then cur="symlink:$(readlink "$actual" 2>/dev/null)"
        elif [ -f "$actual" ]; then cur=$(_exec_sha256_of "$actual")
        else cur="other"; fi ;;
      *) continue ;;
    esac
    managed_after=""
    if [ -s "$managed" ]; then
      managed_after=$(awk -F'\t' -v p="$actual" '$2==p {a=$4} END{print a}' "$managed")
      [ -n "$managed_after" ] || managed_after=$(awk -F'\t' -v p="$logical" '$2==p {a=$4} END{print a}' "$managed")
    fi
    if [ -z "$managed_after" ] || [ "$cur" != "$managed_after" ]; then
      out="${out:+$out }$logical"
    fi
  done < "$dir/manifest.tsv"
  printf '%s' "$out"
}
_exec_snapshot_preview() { # dir；只读预览将恢复/删除/不变
  local dir="$1" logical type sha mode target owner actual cur
  echo "恢复预览（快照 $(basename "$dir")，拍于 $(_exec_snapshot_meta "$dir" created_at)，模式 $(_exec_snapshot_meta "$dir" mode)）："
  while IFS="$(printf '\t')" read -r logical type sha mode target owner; do
    [ -n "${logical:-}" ] || continue
    actual=$(sysroot_path "$logical")
    case "$type" in
      absent)
        if { [ -e "$actual" ] || [ -L "$actual" ]; } && _exec_snapshot_ufw_absent_preserve "$logical"; then
          echo "  保留 $logical（快照时该文件不存在、现 ufw 命令存在：包配置保留不删除，包不卸载，服务状态按快照恢复）"
        elif [ -e "$actual" ] || [ -L "$actual" ]; then
          echo "  删除 $logical（优化前不存在，恢复后删掉搭子建的这份）"
        else echo "  不变 $logical（本来就不存在）"; fi ;;
      symlink)
        if [ -L "$actual" ] && [ "$(readlink "$actual" 2>/dev/null)" = "$target" ]; then
          echo "  不变 $logical"
        else echo "  恢复 $logical → 软链接 $target"; fi ;;
      file)
        cur=$(_exec_sha256_of "$actual")
        if [ ! -L "$actual" ] && [ "$cur" = "$sha" ]; then
          echo "  不变 $logical"
        elif [ -e "$actual" ] || [ -L "$actual" ]; then
          echo "  恢复 $logical（覆盖当前内容，现状会先备份）"
        else echo "  恢复 $logical（当前不存在，恢复会新建）"; fi ;;
    esac
  done < "$dir/manifest.tsv"
  echo "  服务状态一并恢复：UFW $(case "$(_exec_snapshot_meta "$dir" ufw_enabled)" in yes) echo 已启用 ;; no) echo 未启用 ;; unknown) if _exec_snapshot_ufw_unknown_uninstalled "$dir"; then echo 未启用（旧快照确证未安装）; else echo 无法确认; fi ;; *) echo 无法确认 ;; esac)、Fail2ban $(case "$(_exec_snapshot_meta "$dir" fail2ban_active)" in yes) echo 运行中 ;; no) echo 未运行 ;; *) echo 无法确认 ;; esac)/$(case "$(_exec_snapshot_meta "$dir" fail2ban_enabled)" in enabled) echo 开机自启 ;; disabled) echo 未设自启 ;; *) echo 自启无法确认 ;; esac)、自动更新定时器 $(case "$(_exec_snapshot_meta "$dir" apt_daily_timer)" in enabled) echo 启用 ;; disabled) echo 停用 ;; *) echo 无法确认 ;; esac)/$(case "$(_exec_snapshot_meta "$dir" apt_daily_upgrade_timer)" in enabled) echo 启用 ;; disabled) echo 停用 ;; *) echo 无法确认 ;; esac)（无法确认的项不动并明说）。"
  local _snap_ports _cur_ports
  _snap_ports=$(_exec_snapshot_meta "$dir" ssh_ports); _cur_ports=$(_d D_SSH_PORTS unknown)
  if [ "$_snap_ports" != "$_cur_ports" ]; then
    _exec_print_danger "入口将变：SSH 端口将从当前 $_cur_ports 恢复为快照的 $_snap_ports。云安全组/外部防火墙必须先放行恢复后的端口 $_snap_ports，机器内放行不等于云层放行；云层没放行恢复后会连不上。先在云控制台放行 $_snap_ports 再继续。" 2
  fi
  echo "  不做的事：不卸载已装的包、不删业务数据、不动 authorized_keys 密钥、不关正在用的 Swap。"
  echo "  注意：apt 升级/新装的软件包不在快照里，不能靠这个回滚退回旧版本；这里只恢复本次优化改过的配置。"
  local _conflicts
  _conflicts=$(_exec_snapshot_conflicts "$dir")
  if [ -n "$_conflicts" ]; then
    _exec_print_danger "冲突提醒：这些文件当前与快照不同，且不是搭子最后写入的版本（无变更记录也算），恢复会覆盖当前内容：$_conflicts。确认这些改动不要了再继续；要保留就先取消、自己备份这几个文件。" 2
  fi
}
# SSH 恢复生效+验证；失败返回 1（调用方退回恢复前现状）
_exec_snapshot_ssh_apply() { # dir
  local dir="$1" snap_ports p
  case " $_EXEC_SNAP_APPLY_CHANGED " in
    *' /etc/ssh/'*|*' /etc/systemd/system/ssh.socket.d/'*|*' /etc/systemd/system/sshd.socket.d/'*) ;;
    *) echo "SSH 配置与快照一致，未重启 SSH。"; return 0 ;;
  esac
  if command -v sshd >/dev/null 2>&1; then
    if ! _exec_sshd_syntax_ok; then
      echo "恢复后的 SSH 配置语法校验（sshd -t）没通过，不生效。" >&2
      return 1
    fi
    echo "SSH 配置语法校验通过（sshd -t）。"
  else
    echo "找不到 sshd 命令，SSH 配置语法无法确认，不重启 SSH。" >&2
    return 1
  fi
  if ! _exec_ssh_restart_apply; then
    echo "SSH 服务重启/生效未确认。" >&2
    return 1
  fi
  snap_ports=$(_exec_snapshot_meta "$dir" ssh_ports)
  if command -v detect_collect >/dev/null 2>&1; then detect_collect; fi
  case "$snap_ports" in ''|unknown|*[!0-9,]*)
    echo "快照里 SSH 端口无法确认，监听无法核对，不算恢复完成：不要关当前窗口，先另开终端验证能登录。" >&2
    return 1 ;;
  esac
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a ports=($snap_ports)
  IFS="$old_ifs"
  for p in "${ports[@]}"; do
    case ",$(_d D_SSH_PORTS unknown),$(_d D_LISTENERS_TCP unknown)," in
      *",$p,"*) ;;
      *)
        if [ "$(_d D_LISTENERS_TCP unknown)" = "unknown" ] || [ "$(_d D_SSH_PORTS unknown)" = "unknown" ]; then
          echo "SSH 监听无法确认（检测不到监听清单），不算恢复完成：不要关当前窗口，先另开终端验证能登录。" >&2
          return 1
        fi
        echo "SSH 恢复后端口 $p 没在监听，判定恢复失败。" >&2
        return 1 ;;
    esac
  done
  echo "SSH 已恢复并验证监听：端口 $snap_ports。"
  return 0
}
_EXEC_SNAP_UFW_BOOT_PARTIAL=""
_EXEC_SNAP_UFW_SEVERE_FAIL=""
# P0-2：target UFW 恢复失败时退回 pre 防火墙（只退 UFW 文件+enable+复验，
# 不全量覆盖 SSH 等已恢复内容）。pre 恢复也失败返回 1，调用方保留安全网。
_exec_snapshot_ufw_pre_files_restore() { # pre_dir -> 恢复 pre UFW 文件+自启，逐项验
  local pre_dir="$1" logical type sha mode target owner actual mirror ok=yes
  [ -n "$pre_dir" ] && [ -r "$pre_dir/manifest.tsv" ] || return 1
  while IFS="$(printf '\t')" read -r logical type sha mode target owner; do
    case "$logical" in
      /etc/ufw/user.rules|/etc/ufw/user6.rules|/etc/ufw/ufw.conf|/etc/default/ufw) ;;
      *) continue ;;
    esac
    actual=$(sysroot_path "$logical"); mirror="$pre_dir/files$logical"
    case "$type" in
      absent)
        if { [ -e "$actual" ] || [ -L "$actual" ]; } && _exec_snapshot_ufw_absent_preserve "$logical"; then
          : # 包配置保留不删除（包不卸载），未启用由 boot/状态恢复保证
        else
          rm -f "$actual" 2>/dev/null; [ ! -e "$actual" ] && [ ! -L "$actual" ] || ok=no
        fi ;;
      symlink)
        mkdir -p "$(dirname "$actual")" 2>/dev/null && rm -f "$actual" && ln -s "$target" "$actual" 2>/dev/null || ok=no
        [ -L "$actual" ] && [ "$(readlink "$actual" 2>/dev/null)" = "$target" ] || ok=no ;;
      file)
        mkdir -p "$(dirname "$actual")" 2>/dev/null && rm -f "$actual" && cp -a "$mirror" "$actual" 2>/dev/null || ok=no
        [ "$(_exec_sha256_of "$actual")" = "$sha" ] || ok=no ;;
      *) ok=no ;;
    esac
  done < "$pre_dir/manifest.tsv"
  # boot 统一口径：空值无 absent 证据是 unknown 不真 disable，
  # 无命令 enabled/masked/unknown 不假通过，not-found 确证通过。
  _exec_snapshot_boot_apply "$(_exec_snapshot_boot_normalize "$(_exec_snapshot_meta "$pre_dir" ufw_boot_enabled)" "$pre_dir")" || ok=no
  [ "$ok" = "yes" ]
}
_exec_snapshot_ufw_pre_restore() { # pre_dir ports_list need_v6
  local pre_dir="$1" ports_list="$2" need_v6="$3" p cls ok=yes
  _exec_snapshot_ufw_pre_files_restore "$pre_dir" || ok=no
  ufw --force enable >/dev/null 2>&1
  LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active' || ok=no
  [ "$(_exec_ufw_jump_state "$need_v6")" = "ok" ] || ok=no
  for p in $ports_list; do
    cls=$(_exec_ufw_allow_class "$p" tcp)
    case "$cls" in anywhere|restricted-only) ;; *) ok=no ;; esac
    cls=$(_exec_ufw_allow_class "$p" tcp v6only)
    if [ "$need_v6" = "yes" ]; then
      case "$cls" in anywhere|restricted-only) ;; *) ok=no ;; esac
    else
      case "$cls" in anywhere|restricted-only|none) ;; *) ok=no ;; esac
    fi
  done
  [ "$ok" = "yes" ]
}
_exec_snapshot_ufw_fail() { # pre_dir pre_want ports_list need_v6 msg
  local pre_dir="$1" pre_want="$2" ports_list="$3" need_v6="$4" msg="$5"
  if [ "$pre_want" = "unknown" ] && _exec_snapshot_ufw_unknown_uninstalled "$pre_dir"; then pre_want=no; fi
  echo "$msg" >&2
  if [ "$pre_want" = "yes" ]; then
    if _exec_snapshot_ufw_pre_restore "$pre_dir" "$ports_list" "$need_v6"; then
      echo "已退回恢复前防火墙（pre 防火墙文件+启用+SSH 放行复验通过），目标快照 UFW 未恢复，不算恢复完成。" >&2
    else
      _EXEC_SNAP_UFW_SEVERE_FAIL=yes
      echo "严重：退回恢复前防火墙也未验证通过，保留安全网不取消，不要关当前窗口，手动核对 ufw status 与 SSH 放行。" >&2
    fi
  elif [ "$pre_want" = "no" ]; then
    # pre 未启用也要恢复 pre 规则文件，不留目标快照规则沉睡；
    # 仅当前 active 才 disable，已 inactive 再 disable 会改外来 policy
    local _files_ok=no
    _exec_snapshot_ufw_pre_files_restore "$pre_dir" && _files_ok=yes
    if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then
      ufw disable >/dev/null 2>&1
    fi
    if [ "$_files_ok" = "yes" ] && LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then
      echo "恢复前 UFW 为未启用，已恢复 pre 规则文件并维持未启用验证通过（仅当前 active 时才执行 disable，未改动原有默认策略）。" >&2
    else
      _EXEC_SNAP_UFW_SEVERE_FAIL=yes
      echo "严重：恢复前 UFW 为未启用，但 pre 规则文件恢复/关闭未完全验证（文件恢复 $_files_ok），保留安全网不取消，不要关当前窗口。" >&2
    fi
  else
    _EXEC_SNAP_UFW_SEVERE_FAIL=yes
    echo "严重：恢复前 UFW 状态无法确认，不擅自关闭整个防火墙，保留安全网不取消，不要关当前窗口。" >&2
  fi
  return 1
}
_exec_snapshot_ufw_apply() { # dir [pre_dir]；返回 0 完成/1 部分失败/3 仅开机自启 partial
  local dir="$1" pre_dir="${2:-}" want pre_want=unknown snap_ports cur_ports p rc fail="" need_v6=no ports_list
  _EXEC_SNAP_UFW_SEVERE_FAIL=""
  [ -n "$pre_dir" ] && pre_want=$(_exec_snapshot_meta "$pre_dir" ufw_enabled)
  if [ "$pre_want" = "unknown" ] && [ -n "$pre_dir" ] && _exec_snapshot_ufw_unknown_uninstalled "$pre_dir"; then pre_want=no; fi
  want=$(_exec_snapshot_meta "$dir" ufw_enabled)
  if [ "$want" = "unknown" ] && _exec_snapshot_ufw_unknown_uninstalled "$dir"; then want=no; fi
  case "$want" in
    unknown|'')
      echo "快照里 UFW 启用状态无法确认，这项不动且不算恢复完成。核对法：在当前窗口运行 ufw status，看到 Status: active 是已启用、inactive 是未启用，和你优化前一致就不用管。" >&2
      _EXEC_SNAP_UFW_SEVERE_FAIL=yes
      return 1 ;;
    no)
      if command -v ufw >/dev/null 2>&1; then
        # 当前已 inactive 跳过 disable 只核验：disable 会把外来
        # INPUT/FORWARD/OUTPUT 默认策略改回 ACCEPT，拆掉原有防护
        local _snap_disabled=no
        if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then
          ufw disable >/dev/null 2>&1
          _snap_disabled=yes
        fi
        local _boot_want_no _boot_ok_no=yes _pkg_note=""
        _boot_want_no=$(_exec_snapshot_boot_normalize "$(_exec_snapshot_meta "$dir" ufw_boot_enabled)" "$dir")
        # absent 只证明快照时包文件不存在：现包配置保留不删，
        # 文案如实明说包不卸载，不断言快照时未安装。
        if _exec_snapshot_has_absent_ufw_pkg "$dir"; then
          _pkg_note="；快照时 UFW 包文件不存在，包不卸载，现包配置保留不删除，服务状态按快照恢复"
        fi
        _exec_snapshot_boot_apply "$_boot_want_no" || _boot_ok_no=no
        if ! LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then
          echo "UFW 未启用未验证（当前状态不是 inactive；状态读不到时未执行 disable，避免误改原有默认策略）。在当前窗口运行 ufw status 看到 Status: inactive 才算关好；还是 active 就运行 ufw disable 再看一遍。" >&2
          _EXEC_SNAP_UFW_SEVERE_FAIL=yes
          return 1
        fi
        if [ "$_boot_ok_no" != "yes" ]; then
          echo "UFW 已恢复为未启用并验证，但开机自启未恢复到快照状态（应 $_boot_want_no，当前 $(systemctl is-enabled ufw 2>/dev/null | head -n1)），标部分完成${_pkg_note}。" >&2
          _EXEC_SNAP_UFW_BOOT_PARTIAL=yes
          return 3
        fi
        if [ "$_snap_disabled" = "yes" ]; then
          echo "UFW 已恢复为未启用并验证（开机自启 $_boot_want_no${_pkg_note}）。"
        else
          echo "UFW 本来就未启用，未执行 disable（避免改动原有默认策略），已验证未启用（开机自启 $_boot_want_no${_pkg_note}）。"
        fi
        return 0
      fi
      # 无 ufw 命令不假通过：want enabled/masked/unknown 仍
      # partial，want disabled 须 is-enabled 确证未自启才通过。
      local _boot_want_nc
      _boot_want_nc=$(_exec_snapshot_boot_normalize "$(_exec_snapshot_meta "$dir" ufw_boot_enabled)" "$dir")
      if _exec_snapshot_boot_apply "$_boot_want_nc"; then
        echo "找不到 ufw 命令且开机自启确证未启用，与快照未启用一致。"
        return 0
      fi
      echo "找不到 ufw 命令，UFW 未启用与快照一致，但开机自启未恢复到快照状态（应 $_boot_want_nc，当前 $(systemctl is-enabled ufw 2>/dev/null | head -n1)），标部分完成。" >&2
      _EXEC_SNAP_UFW_BOOT_PARTIAL=yes
      return 3 ;;
    yes)
      if ! command -v ufw >/dev/null 2>&1; then
        echo "快照里 UFW 是启用状态，但现在找不到 ufw 命令，无法恢复启用。" >&2
        _EXEC_SNAP_UFW_SEVERE_FAIL=yes
        return 1
      fi
      snap_ports=$(_exec_snapshot_meta "$dir" ssh_ports)
      cur_ports=$(_d D_SSH_PORTS unknown)
      ports_list=$(printf '%s,%s' "$snap_ports" "$cur_ports" | tr ',' '\n' | grep -E '^[0-9]+$' | sort -un)
      if [ -z "$ports_list" ]; then
        echo "快照与当前 SSH 端口都无法确认，无法核对放行，不启用 UFW，不算恢复完成。" >&2
        _EXEC_SNAP_UFW_SEVERE_FAIL=yes
        return 1
      fi
      # 快照恢复是落盘类：sysctl 禁用不跳 v6，只认内核缺失
      need_v6=$(_exec_ufw_need_v6_saved)
      local _ufw_cur=unknown _cls4 _cls6 _acl4 _acl6
      if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then _ufw_cur=active;
      elif LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then _ufw_cur=inactive; fi
      # 当前未启用却要按快照启用：先过外来默认策略守卫，启用后
      # 失败回滚/安全网 disable 会把外来 DROP/REJECT 改回 ACCEPT
      if [ "$_ufw_cur" = "inactive" ]; then
        detect_ufw_foreign_policy_state inactive >/dev/null
        if [ "$DETECT_UFW_POLICY_STATE" != "ok" ]; then
          echo "快照 UFW 未恢复启用：$DETECT_UFW_POLICY_DETAIL" >&2
          _EXEC_SNAP_UFW_SEVERE_FAIL=yes
          return 1
        fi
      fi
      # 双族预判后再决定（与 ensure 同口径）：任一族 restricted、
      # 另一族 none 时绝不 allow 扩大受限族；blocked/unknown 不 allow。
      for p in $ports_list; do
        if [ "$_ufw_cur" = "active" ]; then
          _cls4=$(_exec_ufw_allow_class "$p" tcp)
          _cls6=$(_exec_ufw_allow_class "$p" tcp v6only)
          # need_v6=no 只跳 v6 missing：已有 DENY/unknown 仍 fail
          if [ "$need_v6" != "yes" ] && [ "$_cls6" = "none" ]; then _cls6=anywhere; fi
          case "$_cls4/$_cls6" in
            anywhere/anywhere|anywhere/restricted-only|restricted-only/anywhere|restricted-only/restricted-only) ;;
            none/anywhere|anywhere/none|none/none)
              ufw allow "$p/tcp" >/dev/null 2>&1 || fail="${fail:+$fail、}$p/tcp allow 命令失败"
              [ "$(_exec_ufw_allow_class "$p" tcp)" = "anywhere" ] || fail="${fail:+$fail、}$p/tcp 无 IPv4 ALLOW 行"
              if [ "$need_v6" = "yes" ]; then
                [ "$(_exec_ufw_allow_class "$p" tcp v6only)" = "anywhere" ] || fail="${fail:+$fail、}$p/tcp 无 IPv6 ALLOW 行"
              fi ;;
            restricted-only/none|none/restricted-only)
              fail="${fail:+$fail、}$p/tcp 一族来源限定另一族无放行，不补放行扩大来源（v4=$_cls4 v6=$_cls6）" ;;
            *) fail="${fail:+$fail、}$p/tcp 放行状态 v4=$_cls4 v6=$_cls6" ;;
          esac
        elif [ "$_ufw_cur" = "inactive" ]; then
          _acl4=$(_exec_ufw_saved_acl_state "$(sysroot_path /etc/ufw/user.rules)" "$p" tcp)
          _acl6=$(_exec_ufw_saved_acl_state "$(sysroot_path /etc/ufw/user6.rules)" "$p" tcp)
          if [ "$need_v6" != "yes" ] && [ "$_acl6" = "none" ]; then _acl6=anywhere; fi
          case "$_acl4/$_acl6" in
            anywhere/anywhere|anywhere/restricted|restricted/anywhere|restricted/restricted) ;;
            none/anywhere|anywhere/none|none/none)
              if LC_ALL=C ufw show added 2>/dev/null | grep -Eq "ufw allow( from [^ ]+)?( to any)? port $p( proto tcp)?$|ufw allow $p/tcp$"; then
                :
              elif ufw allow "$p/tcp" >/dev/null 2>&1; then
                [ "$(_exec_ufw_saved_acl_state "$(sysroot_path /etc/ufw/user.rules)" "$p" tcp)" = "anywhere" ] \
                  || fail="${fail:+$fail、}$p/tcp 保存规则预验无 IPv4 放行"
              else
                fail="${fail:+$fail、}$p/tcp allow 命令失败"
              fi ;;
            restricted/none|none/restricted)
              fail="${fail:+$fail、}$p/tcp 保存规则一族来源限定另一族无放行，不补放行扩大来源（v4=$_acl4 v6=$_acl6）" ;;
            *) fail="${fail:+$fail、}$p/tcp 保存规则状态 v4=$_acl4 v6=$_acl6" ;;
          esac
        else
          fail="${fail:+$fail、}$p/tcp UFW 当前状态无法确认"
        fi
      done
      if [ -n "$fail" ]; then
        _exec_snapshot_ufw_fail "$pre_dir" "$pre_want" "$ports_list" "$need_v6" "UFW SSH 放行逐条核对失败（$fail），没有按目标启用 UFW，避免锁死或扩大来源限定。"
        return 1
      fi
      local _boot_want _boot_ok=yes
      _boot_want=$(_exec_snapshot_boot_normalize "$(_exec_snapshot_meta "$dir" ufw_boot_enabled)" "$dir")
      # masked/unknown 不自动 enable/unmask，只核验标 partial；
      # want masked 且当前 masked 是忠实恢复，核验通过不 partial
      _exec_snapshot_boot_apply "$_boot_want" || _boot_ok=no
      ufw --force enable >/dev/null 2>&1
      if ! LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active'; then
        _exec_snapshot_ufw_fail "$pre_dir" "$pre_want" "$ports_list" "$need_v6" "UFW 启用未验证，不关整个防火墙冒充恢复。"
        return 1
      fi
      fail=""
      [ "$(_exec_ufw_jump_state "$need_v6")" = "ok" ] || fail="INPUT 跳转链核验没过（$(_exec_ufw_jump_state "$need_v6")，status ALLOW 行不被遍历）"
      for p in $ports_list; do
        _cls4=$(_exec_ufw_allow_class "$p" tcp)
        case "$_cls4" in anywhere|restricted-only) ;; *) fail="${fail:+$fail、}$p/tcp IPv4 放行复验 $_cls4" ;; esac
        _cls6=$(_exec_ufw_allow_class "$p" tcp v6only)
        if [ "$need_v6" = "yes" ]; then
          case "$_cls6" in anywhere|restricted-only) ;; *) fail="${fail:+$fail、}$p/tcp IPv6 放行复验 $_cls6" ;; esac
        else
          case "$_cls6" in anywhere|restricted-only|none) ;; *) fail="${fail:+$fail、}$p/tcp IPv6 放行复验 $_cls6" ;; esac
        fi
      done
      if [ -n "$fail" ]; then
        _exec_snapshot_ufw_fail "$pre_dir" "$pre_want" "$ports_list" "$need_v6" "UFW 已启用但 SSH 放行复验失败（$fail）。"
        return 1
      fi
      if [ "$_boot_ok" != "yes" ] || ! _exec_snapshot_boot_verify "$_boot_want"; then
        echo "UFW 已恢复启用并逐条验证 SSH 放行，但开机自启未恢复到快照状态（应 $_boot_want，当前 $(systemctl is-enabled ufw 2>/dev/null | head -n1)；搭子不自动 unmask，如被 mask 请手动 systemctl unmask ufw 后再 systemctl enable ufw）。标部分完成，UFW 保持启用不关闭。" >&2
        _EXEC_SNAP_UFW_BOOT_PARTIAL=yes
        return 3
      fi
      echo "UFW 已恢复启用并逐条验证 SSH 放行（端口 $(printf '%s' "$ports_list" | paste -sd, -)）。"
      return 0 ;;
    *) echo "快照里 UFW 启用状态不认识（$want），这项不动且不算恢复完成。" >&2; _EXEC_SNAP_UFW_SEVERE_FAIL=yes; return 1 ;;
  esac
}
_exec_snapshot_services_apply() { # dir；Fail2ban+自动更新定时器
  local dir="$1" want want_en rc=0 unit key
  want=$(_exec_snapshot_meta "$dir" fail2ban_active)
  want_en=$(_exec_snapshot_meta "$dir" fail2ban_enabled)
  case "$want_en" in enabled|disabled) ;; *) want_en="unknown" ;; esac
  case "$want" in yes|no) ;; *) want="unknown" ;; esac
  # 四象限双维还原；旧快照无 fail2ban_enabled=unknown 不猜不动该维
  if _exec_f2b_restore_service "$want" "$want_en" "$([ "$want" = "yes" ] && echo yes)"; then
    echo "Fail2ban 已恢复为 $([ "$want" = "yes" ] && echo 运行中 || echo 未运行)/$([ "$want_en" = "enabled" ] && echo 开机自启 || echo 未设自启) 并双维验证（包不卸载）。"
  else
    if [ "$want" = "unknown" ] || [ "$want_en" = "unknown" ]; then
      echo "快照里 Fail2ban 状态有无法确认的维度（运行 $want、自启 $want_en），该维不动不猜、其余维已按快照还原，不算恢复完成。手动核对：systemctl is-active fail2ban 与 systemctl is-enabled fail2ban。" >&2
    else
      echo "Fail2ban 双维恢复未验证（应运行 $want、自启 $want_en）。在当前窗口运行 systemctl status fail2ban 与 systemctl is-enabled fail2ban 核对。" >&2
    fi
    rc=1
  fi
  for unit in apt-daily.timer apt-daily-upgrade.timer; do
    if [ "$unit" = "apt-daily.timer" ]; then key="apt_daily_timer"; else key="apt_daily_upgrade_timer"; fi
    want=$(_exec_snapshot_meta "$dir" "$key")
    case "$want" in
      enabled)
        systemctl enable --now "$unit" >/dev/null 2>&1
        if [ "$(_exec_timer_enabled_state "$unit")" = "enabled" ] \
           && [ "$(_exec_service_active_state "$unit")" = "yes" ]; then
          echo "自动更新定时器 $unit 已恢复启用并验证（enabled 且 active）。"
        else echo "自动更新定时器 $unit 恢复启用未验证（enabled/active 任一未确认不算通过）。" >&2; rc=1; fi ;;
      disabled)
        systemctl disable --now "$unit" >/dev/null 2>&1
        if [ "$(_exec_timer_enabled_state "$unit")" = "disabled" ] \
           && [ "$(_exec_service_active_state "$unit")" = "no" ]; then
          echo "自动更新定时器 $unit 已恢复停用并验证（disabled 且未运行）。"
        else echo "自动更新定时器 $unit 恢复停用未验证（状态读不到不算通过）。" >&2; rc=1; fi ;;
      *) echo "快照里定时器 $unit 状态无法确认，这项不动且不算恢复完成。" >&2; rc=1 ;;
    esac
  done
  return $rc
}
# 一键回滚入口：验完整→预览→危险确认→备份现状→恢复文件→
# SSH 语法/监听→UFW→Fail2ban/定时器→复检真实状态报告。
# POSIX 单引号转义：把任意字符串包成独立 sh 可安全插值的单引号
# 字面量（内部单引号写成 '\''），安全网 restore_cmd 拼路径/目标
# 时一律走它，不裸拼 '$var'（路径含单引号/空格会截断或注入）。
_exec_sh_sq() { # string -> 'quoted'
  local _v="$1"
  _v=${_v//\'/\'\\\'\'}
  printf "'%s'" "$_v"
}
# 快照恢复安全网（B1）：入口将变时先挂限时入口回滚到 pre-restore。
# restore_cmd 自包含单行：恢复 pre 快照的 SSH/UFW 入口文件、加回
# 当前端口放行、恢复 UFW 启用与开机自启、重启 SSH 并验监听，
# 全过才清状态。挂不上拒绝恢复。P1-08：这只是部分回滚（仅入口），
# 其余已恢复文件不自动退回，文案与历史一律明说并带 pre_dir。
_EXEC_SNAP_SAFETY_ARMED=""
_exec_snapshot_safety_arm() { # pre_dir cur_ports
  local pre_dir="$1" cur_ports="$2" unit hist statefile fired restore_cmd=""
  local logical type sha mode target owner actual mirror
  _EXEC_SNAP_SAFETY_ARMED=""
  _exec_has_systemd_run || return 1
  case "$pre_dir$cur_ports" in *$'\n'*|*$'\r'*) echo "拒绝恢复：快照路径/端口含换行，安全网不挂，入口未改。" >&2; return 1 ;; esac
  [ -r "$pre_dir/manifest.tsv" ] || { echo "拒绝恢复：pre-restore 快照清单读不到，安全网不挂，入口未改。" >&2; return 1; }
  unit="vpsdazi-snapshot-restore-$(TZ=Asia/Shanghai date '+%Y%m%d%H%M%S')-$$"
  hist="$(state_dir)/history.log"
  statefile=$(_exec_ssh_state_file snapshot)
  fired="${statefile}.${unit}.fired"
  rm -f "${statefile}.fired" "${statefile}".*.fired 2>/dev/null || true
  _exec_ssh_entry_capture || true
  restore_cmd="touch $(_exec_sh_sq "$fired") 2>/dev/null; _v=verified"
  while IFS="$(printf '\t')" read -r logical type sha mode target owner; do
    # 未知 type 一律拒绝挂网（不只入口文件）：清单口径变了还硬拼
    # 恢复命令等于猜，入口未改前停手。
    case "$type" in
      absent|symlink|file) ;;
      *) echo "拒绝恢复：快照清单含未知类型「$type」（$logical），安全网不挂，入口未改。" >&2; return 1 ;;
    esac
    case "$logical" in
      /etc/ssh/*|/etc/systemd/system/ssh.socket.d/*|/etc/systemd/system/sshd.socket.d/*|/etc/ufw/user.rules|/etc/ufw/user6.rules|/etc/ufw/ufw.conf|/etc/default/ufw) ;;
      *) continue ;;
    esac
    actual=$(sysroot_path "$logical"); mirror="$pre_dir/files$logical"
    case "$type" in
      absent)
        if _exec_snapshot_ufw_pkg_file "$logical"; then
          # 运行时判定：触发时 ufw 已装则保留包配置不删除（包不
          # 卸载），未启用/未自启由后面的状态片段保证。
          restore_cmd="$restore_cmd; if command -v ufw >/dev/null 2>&1; then :; else rm -f $(_exec_sh_sq "$actual") || _v=unverified; fi"
        else
          restore_cmd="$restore_cmd; rm -f $(_exec_sh_sq "$actual") || _v=unverified"
        fi ;;
      symlink) restore_cmd="$restore_cmd; mkdir -p $(_exec_sh_sq "$(dirname "$actual")") && rm -f $(_exec_sh_sq "$actual") && ln -s $(_exec_sh_sq "$target") $(_exec_sh_sq "$actual") || _v=unverified" ;;
      # cp 前先 rm：actual 是软链接时 cp -a 会写穿到链接目标
      file) restore_cmd="$restore_cmd; mkdir -p $(_exec_sh_sq "$(dirname "$actual")") && rm -f $(_exec_sh_sq "$actual") && cp -a $(_exec_sh_sq "$mirror") $(_exec_sh_sq "$actual") || _v=unverified" ;;
    esac
  done < "$pre_dir/manifest.tsv"
  # 先加回当前端口放行再切监听（顺序铁律），UFW 原启用才 force enable
  local _pre_ufw _p _oifs="${IFS-$' \t\n'}"
  _pre_ufw=$(_exec_snapshot_meta "$pre_dir" ufw_enabled)
  case "$cur_ports" in ''|unknown|*[!0-9,]*) ;;
    *)
      IFS=','
      # shellcheck disable=SC2206
      local -a _cparr=($cur_ports)
      IFS="$_oifs"
      for _p in "${_cparr[@]}"; do
        _p=$(printf '%s' "$_p" | tr -d ' ')
        _exec_is_number "$_p" || continue
        # pre inactive/unknown：片段 no-op，绝不 allow（恢复后维持未启用）。
        # 首片段在 enable 前只是提前尝试放行（规则文件刚恢复、UFW
        # 可能还没加载新规则），结果记独立变量 _af 不污染最终 _v：
        # enable 后末尾核验通过应恢复 verified，不假 unverified。
        if [ "$_pre_ufw" = "yes" ]; then
          restore_cmd="$restore_cmd; _af=ok; if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then $(_exec_ufw_safety_allow_cmd "$_p" _af unverified); fi"
        fi
      done
      ;;
  esac
  if [ "$_pre_ufw" = "yes" ]; then
    restore_cmd="$restore_cmd; ufw --force enable >/dev/null 2>&1; LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: active' || _v=unverified"
  elif [ "$_pre_ufw" = "no" ]; then
    # 仅触发时 active 才 disable，已 inactive 不改外来默认策略
    restore_cmd="$restore_cmd; if command -v ufw >/dev/null 2>&1; then if LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then ufw disable >/dev/null 2>&1; fi; LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive' || _v=unverified; fi"
  else
    restore_cmd="$restore_cmd; _v=unverified"
  fi
  # P1-02：UFW 开机自启一并按 pre 恢复并核验（enable/disable 本身
  # 可能改自启，须排在其后）；与 apply/pre 同口径：空值无 absent
  # 证据是 unknown 不真 disable，无命令 enabled/masked/unknown
  # 不假通过，want disabled 时 not-found/无命令空值确证通过，
  # masked 不自动 unmask 只核验。
  local _pre_boot
  _pre_boot=$(_exec_snapshot_boot_normalize "$(_exec_snapshot_meta "$pre_dir" ufw_boot_enabled)" "$pre_dir")
  case "$_pre_boot" in
    enabled) restore_cmd="$restore_cmd; if command -v ufw >/dev/null 2>&1; then systemctl enable ufw >/dev/null 2>&1; fi; { command -v ufw >/dev/null 2>&1 && [ \"\$(systemctl is-enabled ufw 2>/dev/null | head -n1)\" = enabled ]; } || _v=unverified" ;;
    disabled) restore_cmd="$restore_cmd; if command -v ufw >/dev/null 2>&1; then systemctl disable ufw >/dev/null 2>&1; fi; _bb=\$(systemctl is-enabled ufw 2>/dev/null | head -n1); case \"\$_bb\" in disabled|not-found) ;; '') command -v ufw >/dev/null 2>&1 && _v=unverified ;; *) _v=unverified ;; esac" ;;
    masked) restore_cmd="$restore_cmd; { command -v ufw >/dev/null 2>&1 && [ \"\$(systemctl is-enabled ufw 2>/dev/null | head -n1)\" = masked ]; } || _v=unverified" ;;
    *) restore_cmd="$restore_cmd; _v=unverified" ;;
  esac
  restore_cmd="$restore_cmd; $(_exec_ssh_apply_cmd "${_EXEC_SSH_ENTRY_UNIT:-}"); [ \"\$_a\" = ok ] || _v=unverified"
  case "$cur_ports" in ''|unknown|*[!0-9,]*) restore_cmd="$restore_cmd; _v=unverified" ;;
    *)
      IFS=','
      # shellcheck disable=SC2206
      local -a _cparr2=($cur_ports)
      IFS="$_oifs"
      for _p in "${_cparr2[@]}"; do
        _p=$(printf '%s' "$_p" | tr -d ' ')
        _exec_is_number "$_p" || continue
        restore_cmd="$restore_cmd; _l=ok; $(_exec_listen_verify_cmd "$_p" _l); [ \"\$_l\" = ok ] || _v=unverified"
      done
      ;;
  esac
  # 回滚末尾核验：sshd -t 语法 + 放行分类（UFW 启用时当前端口
  # 须首条全来源相关规则 ALLOW/LIMIT，covering 同口径；被 DENY
  # 遮蔽/无放行判 unverified）。任一不过不清状态文件，留待核查。
  restore_cmd="$restore_cmd; $(_exec_sshd_syntax_cmd); [ \"\$_t\" = ok ] || _v=unverified"
  case "$cur_ports" in ''|unknown|*[!0-9,]*) ;;
    *)
      IFS=','
      # shellcheck disable=SC2206
      local -a _cparr3=($cur_ports)
      IFS="$_oifs"
      for _p in "${_cparr3[@]}"; do
        _p=$(printf '%s' "$_p" | tr -d ' ')
        _exec_is_number "$_p" || continue
        if [ "$_pre_ufw" = "yes" ]; then
          restore_cmd="$restore_cmd; if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then $(_exec_ufw_safety_allow_cmd "$_p" _v unverified); fi"
        fi
      done
      ;;
  esac
  restore_cmd="$restore_cmd; printf '%s|snapshot|timed-restore-fired|快照恢复安全网入口已回滚（部分回滚：仅 SSH/UFW 入口文件、放行、启用与自启，其余已恢复文件未自动退回）核验：%s，完整恢复前快照 pre_dir=%s\\n' \"\$(TZ=UTC date '+%Y-%m-%dT%H:%M:%SZ')\" \"\$_v\" $(_exec_sh_sq "$pre_dir") >> $(_exec_sh_sq "$hist") 2>/dev/null || true; if [ \"\$_v\" = verified ]; then rm -f $(_exec_sh_sq "$statefile") 2>/dev/null; fi"
  case "$restore_cmd" in *$'\n'*) return 1 ;; esac
  local deadline=$(( $(date +%s) + 600 ))
  if ! systemd-run --collect --on-active=10min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
    echo "拒绝恢复：快照安全网调度失败，入口未改。" >&2
    _exec_safety_arm_abort "$unit" "snapshot" "快照安全网调度失败" \
      "$statefile" "$restore_cmd" "$deadline" "schedule" "module=snapshot" "pre_dir=$pre_dir" "expect_ports=$cur_ports" \
      "ssh_unit=${_EXEC_SSH_ENTRY_UNIT:-unknown}" "ssh_unit_enabled=${_EXEC_SSH_ENTRY_ENABLED:-unknown}"
    return 1
  fi
  if [ "$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n1)" != "active" ]; then
    echo "拒绝恢复：快照安全网 timer 注册后验证不存在，入口未改。" >&2
    _exec_safety_arm_abort "$unit" "snapshot" "快照安全网 timer 注册后验证不存在" \
      "$statefile" "$restore_cmd" "$deadline" "verify" "module=snapshot" "pre_dir=$pre_dir" "expect_ports=$cur_ports" \
      "ssh_unit=${_EXEC_SSH_ENTRY_UNIT:-unknown}" "ssh_unit_enabled=${_EXEC_SSH_ENTRY_ENABLED:-unknown}"
    return 1
  fi
  if ! _exec_safety_state_write "$statefile" "$unit" "$deadline" "$restore_cmd" \
      "module=snapshot" "pre_dir=$pre_dir" "expect_ports=$cur_ports" \
      "ssh_unit=${_EXEC_SSH_ENTRY_UNIT:-unknown}" \
      "ssh_unit_enabled=${_EXEC_SSH_ENTRY_ENABLED:-unknown}"; then
    _exec_safety_arm_abort "$unit" "snapshot" "安全网状态写入/回读核验失败" \
      "$statefile" "$restore_cmd" "$deadline" "state" "module=snapshot" "pre_dir=$pre_dir" "expect_ports=$cur_ports" \
      "ssh_unit=${_EXEC_SSH_ENTRY_UNIT:-unknown}" "ssh_unit_enabled=${_EXEC_SSH_ENTRY_ENABLED:-unknown}"
    return 1
  fi
  if ! _exec_safety_boot_install; then
    _exec_safety_arm_abort "$unit" "snapshot" "安全网开机检查服务未验证（重启后可能不自动恢复）" \
      "$statefile" "$restore_cmd" "$deadline" "boot" "module=snapshot"
    return 1
  fi
  _EXEC_SSH_TIMER_UNIT="$unit"
  _EXEC_SNAP_SAFETY_ARMED=yes
  echo "安全网已挂：10 分钟内新连接验证不过将自动回滚入口到恢复前（部分回滚：仅 SSH/UFW 入口文件、放行、启用与自启，其余已恢复文件不自动退回；完整恢复前快照在 $pre_dir）。"
  _exec_hist "snapshot" "timed-restore" "恢复前挂限时入口回滚（部分回滚）到 $pre_dir（$unit）"
  return 0
}
_exec_snapshot_entry_will_change() { # dir cur_ports
  local dir="$1" cur_ports="$2" snap_ports logical type sha mode target owner actual
  snap_ports=$(_exec_snapshot_meta "$dir" ssh_ports)
  [ "$snap_ports" != "$cur_ports" ] && return 0
  case "$snap_ports" in ''|unknown|*[!0-9,]*) return 0 ;; esac
  while IFS="$(printf '\t')" read -r logical type sha mode target owner; do
    case "$logical" in
      /etc/ssh/*|/etc/systemd/system/ssh.socket.d/*|/etc/systemd/system/sshd.socket.d/*|/etc/ufw/*|/etc/default/ufw) ;;
      *) continue ;;
    esac
    actual=$(sysroot_path "$logical")
    case "$type" in
      absent)
        # absent UFW 包配置恢复时保留，本身不算入口变化（启用
        # 状态变化由下面的 ufw_enabled 比对单独判定）
        if { [ -e "$actual" ] || [ -L "$actual" ]; } && ! _exec_snapshot_ufw_absent_preserve "$logical"; then
          return 0
        fi ;;
      symlink) [ -L "$actual" ] && [ "$(readlink "$actual" 2>/dev/null)" = "$target" ] || return 0 ;;
      file) [ ! -L "$actual" ] && [ -f "$actual" ] && [ "$(_exec_sha256_of "$actual")" = "$sha" ] || return 0 ;;
    esac
  done < "$dir/manifest.tsv"
  [ "$(_exec_snapshot_meta "$dir" ufw_enabled)" != "$(_exec_ufw_enabled_state)" ] && return 0
  return 1
}

exec_snapshot_restore() { # dir
  local dir="${1:-}" owned=0 rc=0 pre_dir
  if [ -z "$dir" ] || [ ! -d "$dir" ]; then
    echo "没有选快照或快照目录不存在，没有恢复任何文件。" >&2
    return 2
  fi
  case "$dir" in
    "$(_exec_snapshot_root)"/*) ;;
    *) echo "拒绝：$dir 不在快照目录里，只恢复搭子自己的快照。" >&2; return 2 ;;
  esac
  if declare -F state_mutation_lock >/dev/null 2>&1 \
     && [ -z "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ]; then
    state_mutation_lock || return 1
    owned=1
  fi
  _exec_snapshot_restore_locked "$dir"; rc=$?
  [ "$owned" -eq 0 ] || state_mutation_unlock
  return $rc
}
_exec_snapshot_restore_locked() {
  local dir="$1" pre_dir rc=0 cur_ports snap_ports union_ports ev ans p
  _EXEC_SSH_KEY_VERIFIED=""  # 回滚清零旧验证标记
  if ! _exec_safety_net_gate ""; then
    echo "安全网还在倒计时，已暂停恢复，没有覆盖任何文件。" >&2
    return 2
  fi
  if ! _exec_snapshot_verify "$dir"; then
    echo "快照完整性验证未通过，已禁止恢复，没有覆盖任何文件。" >&2
    return 1
  fi
  _exec_snapshot_preview "$dir"
  if ! confirm_danger "确认恢复本次优化配置（退回优化前）吗？会先备份当前状态，再恢复上面列出的配置；apt 升级的包不退回。"; then
    echo "已取消恢复，没有覆盖任何文件。"
    return 2
  fi
  if command -v detect_collect >/dev/null 2>&1; then detect_collect; fi
  if ! _exec_snapshot_capture "pre-restore"; then
    echo "现状备份（快照）失败：${_EXEC_SNAPSHOT_ERROR}，已停止恢复，没有覆盖任何文件。" >&2
    return 1
  fi
  pre_dir="$_EXEC_SNAPSHOT_DIR"
  echo "现状已备份为快照：$pre_dir（恢复错了还能再退回来）"
  # 顺序铁律：切监听/覆盖 UFW 规则文件前，先给快照+当前 SSH 端口
  # 加放行并验证；加/验失败不覆盖任何文件，保留全部放行。
  cur_ports=$(_d D_SSH_PORTS unknown)
  snap_ports=$(_exec_snapshot_meta "$dir" ssh_ports)
  union_ports=$(printf '%s,%s' "$snap_ports" "$cur_ports" | tr ',' '\n' | grep -E '^[0-9]+$' | sort -un | paste -sd, -)
  _exec_ssh_snapshot_peers "$union_ports"
  # B1：入口将变先挂限时回滚到 pre-restore，挂不上拒绝恢复
  _EXEC_SNAP_SAFETY_ARMED=""
  if _exec_snapshot_entry_will_change "$dir" "$cur_ports"; then
    if ! _exec_snapshot_safety_arm "$pre_dir" "$cur_ports"; then
      _exec_print_danger "快照恢复安全网挂不上，已拒绝恢复，没有覆盖任何文件；先确认 systemd-run 可用、云控制台救援可用再重跑。" 2
      _exec_hist "snapshot" "restore-blocked" "安全网挂不上拒绝恢复"
      return 1
    fi
    if ! _exec_safety_still_armed "$(_exec_ssh_state_file snapshot)" 120; then
      _exec_print_danger "快照恢复安全网 timer 未确认仍挂着，写入前已停手，没有覆盖任何文件。" 2
      _exec_ssh_safety_net_cancel "snapshot" || true
      return 1
    fi
  fi
  if [ -n "$union_ports" ] && ! _exec_ufw_ensure_ssh_allow "$union_ports"; then
    _exec_print_danger "严重警告：恢复前给 SSH 端口 $union_ports 加 UFW 放行/验证失败，已停止恢复，没有覆盖文件；保留全部放行，不要关当前窗口，手动 ufw status numbered 核对。" 2
    _exec_hist "snapshot" "restore-blocked" "恢复前放行加/验失败 $union_ports"
    [ "${_EXEC_SNAP_SAFETY_ARMED:-}" = "yes" ] && { _exec_ssh_safety_net_cancel "snapshot" || true; }
    return 1
  fi
  if ! _exec_snapshot_apply_files "$dir"; then
    echo "文件恢复未全部成功，尝试退回恢复前现状……" >&2
    if _exec_snapshot_apply_files "$pre_dir" && _exec_snapshot_ssh_apply "$pre_dir"; then
      echo "已退回恢复前现状并验证。现状快照保留：$pre_dir"
      [ "${_EXEC_SNAP_SAFETY_ARMED:-}" = "yes" ] && { _exec_ssh_safety_net_cancel "snapshot" || true; }
    else
      echo "退回现状未完全验证，安全网保留将自动回滚入口（部分回滚：仅 SSH/UFW 入口，其余已恢复文件不自动退回）；不要关当前窗口，人工核对 SSH 能否登录；完整恢复前快照在 $pre_dir" >&2
    fi
    _exec_hist "snapshot" "restore-failed" "$(basename "$dir") 文件恢复失败"
    return 1
  fi
  echo "配置文件已恢复并逐项验证（校验和/链接目标/权限/属主）。"
  # 规则文件已被快照覆盖：切 SSH 监听前再加/验快照+当前放行，
  # 防 user.rules 恢复删掉唯一 SSH 放行（原机事故同类）。
  if [ -n "$union_ports" ] && ! _exec_ufw_ensure_ssh_allow "$union_ports"; then
    # E2：中间失败退回 pre-restore 并复验 ensure 并集，不留半恢复
    _exec_print_danger "严重警告：文件恢复后 SSH 端口 $union_ports 放行加/验失败，正在退回恢复前现状；不要关当前窗口。现状快照：$pre_dir" 2
    if _exec_snapshot_apply_files "$pre_dir" && _exec_snapshot_ssh_apply "$pre_dir" \
       && { [ -z "$union_ports" ] || _exec_ufw_ensure_ssh_allow "$union_ports"; }; then
      echo "已退回恢复前现状并验证 SSH 监听与放行并集。现状快照保留：$pre_dir"
      [ "${_EXEC_SNAP_SAFETY_ARMED:-}" = "yes" ] && { _exec_ssh_safety_net_cancel "snapshot" || true; }
    else
      echo "退回恢复前现状未完全验证（回滚失败），安全网保留将自动回滚入口（部分回滚：仅 SSH/UFW 入口，其余已恢复文件不自动退回）；不要关当前窗口，先确认 SSH 能登录，人工核对放行。完整恢复前快照：$pre_dir" >&2
    fi
    _exec_hist "snapshot" "restore-partial" "文件恢复后放行加/验失败已退回 $union_ports"
    return 1
  fi
  if ! _exec_snapshot_ssh_apply "$dir"; then
    echo "SSH 恢复验证未通过，退回恢复前现状（不锁死优先）……" >&2
    if _exec_snapshot_apply_files "$pre_dir" && _exec_snapshot_ssh_apply "$pre_dir"; then
      echo "已退回恢复前现状并验证 SSH 监听。现状快照保留：$pre_dir"
      [ "${_EXEC_SNAP_SAFETY_ARMED:-}" = "yes" ] && { _exec_ssh_safety_net_cancel "snapshot" || true; }
    else
      echo "退回现状未完全验证，安全网保留将自动回滚入口（部分回滚：仅 SSH/UFW 入口，其余已恢复文件不自动退回）；不要关当前窗口，先确认 SSH 能登录；完整恢复前快照在 $pre_dir" >&2
    fi
    _exec_hist "snapshot" "restore-ssh-failed" "$(basename "$dir") SSH 验证失败已退回"
    return 1
  fi
  _EXEC_SNAP_UFW_BOOT_PARTIAL=""
  _exec_snapshot_ufw_apply "$dir" "$pre_dir"; local _ufw_rc=$?
  [ "$_ufw_rc" -eq 0 ] || rc=1
  _exec_snapshot_services_apply "$dir" || rc=1
  # 完成门：只认非 existing 的新连接证据（同端口也须另开终端新
  # 登录，当前会话本身不算）；前面 rc=1 也不跳过验证门（B1），
  # 验证不了保留当前端口放行与安全网不删。existing 只用于恢复
  # 旧入口（改端口回滚）那条路径，快照完成门不用。
  if true; then
    ev=$(_exec_ssh_second_conn_evidence "$snap_ports" any "$(_exec_target_user)")
    if [ "$ev" != "yes" ] && _exec_is_tty; then
      echo "最后验证：不要关当前窗口，另开终端用恢复后的 SSH 端口 $snap_ports 新登录一次（同端口也要新连接，当前窗口不算），登录成功且保持连接再回来。"
      _exec_prompt '新连接已登录请输入 1（回车=未验证，保留旧放行）：'
      _exec_read_line && ans="$_EXEC_READ_ANS" || ans=""
      if [ "$ans" = "1" ]; then
        ev=$(_exec_ssh_second_conn_evidence "$snap_ports" any "$(_exec_target_user)")
      fi
    fi
    if [ "$ev" = "yes" ]; then
      echo "新连接验证通过：已核对到恢复后端口 $snap_ports 的新连接成功登录证据。"
      if [ "${_EXEC_SNAP_SAFETY_ARMED:-}" = "yes" ] \
         && _exec_safety_fired_or_low "$(_exec_ssh_state_file snapshot)" 30; then
        # 删旧放行前复查：安全网已触发/剩余不足就停手不删，
        # 恢复结果以自动回滚入口为准（部分回滚，已触发的入口
        # 已回滚，未触发的到点回滚入口），不与回滚抢删规则。
        echo "安全网已触发或剩余时间不足：停手不删旧放行、不取消安全网，恢复结果以自动回滚入口为准（部分回滚：仅 SSH/UFW 入口，其余已恢复文件未自动退回，完整恢复前快照在 $pre_dir；已触发的入口已回滚，未触发的到点回滚入口）。不要关当前窗口，等回滚完成后再复检入口。" >&2
        rc=1
      elif _exec_ufw_ensure_ssh_allow "$snap_ports"; then
        local _oifs3="${IFS-$' \t\n'}"; IFS=','
        # shellcheck disable=SC2206
        local -a _curarr=($cur_ports)
        IFS="$_oifs3"
        for p in "${_curarr[@]}"; do
          p=$(printf '%s' "$p" | tr -d ' ')
          _exec_is_number "$p" || continue
          case ",$snap_ports," in *",$p,"*) continue ;; esac
          _exec_snapshot_delete_old_port "$p" "$dir" || rc=1
        done
      else
        echo "快照端口放行复验失败，保留全部放行不删。"
        rc=1
      fi
    else
      _exec_ufw_ensure_ssh_allow "$union_ports" || true
      echo "新连接还没验证成功（证据：$ev），恢复不算完成：保留当前端口 $cur_ports 放行不删。不要关当前窗口，另开终端用 $snap_ports 登录成功后再清理旧放行。"
      rc=1
    fi
  fi
  if [ "${_EXEC_SNAP_SAFETY_ARMED:-}" = "yes" ]; then
    if [ "${ev:-}" = "yes" ] && _exec_safety_fired_or_low "$(_exec_ssh_state_file snapshot)" 5; then
      echo "取消安全网前复查：安全网已触发或剩余时间不足，停手不取消，恢复结果以自动回滚入口为准（部分回滚：仅 SSH/UFW 入口，其余已恢复文件未自动退回，完整恢复前快照在 $pre_dir；已触发的入口已回滚，未触发的到点回滚入口）。不要关当前窗口。" >&2
      rc=1
    elif [ "${ev:-}" = "yes" ] && { [ "${_ufw_rc:-0}" -eq 1 ] || [ "${_EXEC_SNAP_UFW_SEVERE_FAIL:-}" = "yes" ]; }; then
      echo "UFW 恢复严重失败（rc=${_ufw_rc:-未知}），即使新连接验证通过也不取消安全网：保留安全网到点回滚或人工处理，不要关当前窗口。" >&2
      rc=1
    elif [ "${ev:-}" = "yes" ]; then
      if _exec_ssh_safety_net_cancel "snapshot"; then
        echo "新连接验证通过，快照恢复安全网已取消并验证。"
      else
        echo "新连接验证通过，但取消安全网未确认，10 分钟后可能自动回滚入口（部分回滚：仅 SSH/UFW 入口，其余已恢复文件不自动退回；完整恢复前快照在 $pre_dir）；不要关当前窗口。" >&2
        rc=1
      fi
    else
      echo "新连接未验证，安全网保留：10 分钟后自动回滚入口（部分回滚：仅 SSH/UFW 入口，其余已恢复文件不自动退回；完整恢复前快照在 $pre_dir）。不要关当前窗口，先另开终端验证恢复后端口能登录。"
    fi
  fi
  if command -v detect_collect >/dev/null 2>&1; then detect_collect; fi
  echo "恢复后真实状态：SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")（密码登录 $(case "$(_d D_SSH_PASSWORD unknown)" in yes) echo 开着 ;; no) echo 已关闭 ;; *) echo 无法确认 ;; esac)）｜防火墙 $(_exec_zh "$(_d D_FW unknown)")｜Fail2ban $(_exec_zh "$(_d D_FAIL2BAN unknown)")｜时区 $(_exec_val "$(_d D_TIMEZONE unknown)")"
  echo "说明：日志上限/文件数上限/sysctl 类配置已恢复文件，相关服务重启或机器重启后完全生效；Swap 只恢复了 fstab 文件，正在用的 Swap 没关；已装的包不卸载。"
  echo "不要先关当前窗口；新连接验证通过前保留旧放行，能登录再关旧窗口。"
  if [ "$rc" -eq 0 ]; then
    echo "回滚完成并验证。恢复前现状快照保留：$pre_dir"
    _exec_hist "snapshot" "restore-ok" "$(basename "$dir")"
  else
    echo "回滚部分完成：有服务状态未恢复/未验证（见上面），配置文件已恢复。现状快照保留：$pre_dir" >&2
    _exec_hist "snapshot" "restore-partial" "$(basename "$dir")"
  fi
  return $rc
}

# ---------- 交接单（机器档案） ----------
# 数据来自结束时重新 detect 的真实状态；读不到写无法确认不编造。
_exec_handover_ufw_list() {
  if [ "$(_d D_FW unknown)" = "ufw-active" ] && command -v ufw >/dev/null 2>&1; then
    local list
    list=$(LC_ALL=C ufw status 2>/dev/null | awk '/ALLOW/ {print $1}' | sort -u | tr '\n' ' ' | sed 's/ $//')
    if [ -n "$list" ]; then echo "$list"; else echo "无法确认（UFW 已启用但读不到放行行）"; fi
  elif [ "$(_d D_FW unknown)" = "ufw-inactive" ]; then
    echo "UFW 未启用，无生效的放行清单（云安全组那层另算）"
  else
    echo "无法确认（防火墙状态 $(_exec_zh "$(_d D_FW unknown)")）"
  fi
}
_exec_handover_f2b_params() {
  local jail mr ft bt ig
  jail=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  if [ "$(_d D_FAIL2BAN unknown)" = "active" ] && command -v fail2ban-client >/dev/null 2>&1; then
    mr=$(fail2ban-client get sshd maxretry 2>/dev/null | grep -E '^[0-9]+$' | head -n1)
    ft=$(fail2ban-client get sshd findtime 2>/dev/null | grep -E '^[0-9]+$' | head -n1)
    bt=$(fail2ban-client get sshd bantime 2>/dev/null | grep -E '^[0-9]+$' | head -n1)
    ig=$(_exec_f2b_effective_ignoreip 2>/dev/null | paste -sd' ' -)
    echo "运行中：${ft:-无法确认} 秒内 ${mr:-无法确认} 次失败封 ${bt:-无法确认} 秒，ignoreip ${ig:-无法确认}"
  elif [ -f "$jail" ]; then
    mr=$(sed -n 's/^maxretry = //p' "$jail" | head -n1)
    ft=$(sed -n 's/^findtime = //p' "$jail" | head -n1)
    bt=$(sed -n 's/^bantime = //p' "$jail" | head -n1)
    ig=$(sed -n 's/^ignoreip = //p' "$jail" | head -n1)
    echo "$(_exec_zh "$(_d D_FAIL2BAN unknown)")，配置（服务未运行不算生效）：${ft:-无法确认} 秒内 ${mr:-无法确认} 次失败封 ${bt:-无法确认} 秒，ignoreip ${ig:-无法确认}"
  else
    echo "$(_exec_zh "$(_d D_FAIL2BAN unknown)")，无搭子 jail 配置"
  fi
}
_exec_handover_text() {
  local ak ak_n=0 i dir
  dir=$(state_dir)
  ak=$(_exec_authorized_keys)
  ak_n=$(_exec_ak_file_count_usable "$ak")
  _exec_unattended_effective >/dev/null 2>&1
  echo "交接单"
  echo "生成时间：$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')（Asia/Shanghai）"
  echo "系统：$(_d D_OS_PRETTY 未知系统) · $(_d D_CPU '?') 核 / $(_d D_MEM_MB '?') MB · 推荐模式 $(_exec_mode_name)"
  [ -z "${_EXEC_LOGIN_HOST:-}" ] || echo "本次连接地址：$_EXEC_LOGIN_HOST（候选/用户输入，以实际登录验证为准）"
  [ -z "${_EXEC_KEY_NAME:-}" ] || echo "本地私钥建议文件名：$_EXEC_KEY_NAME"
  echo "SSH 端口：$(_exec_val "$(_exec_ssh_ports_known)")"
  local _pw_state _pk_state _login_port
  _pw_state=$(_d D_SSH_PASSWORD unknown); _pk_state=$(_d D_SSH_PUBKEY unknown)
  # 已验证标记只兜底 unknown，不覆盖检测的明确 yes/no（防陈旧标记伪报）
  if [ "${_EXEC_SSH_KEY_VERIFIED:-}" = yes ]; then
    [ "$_pw_state" = "unknown" ] && _pw_state=no
    [ "$_pk_state" = "unknown" ] && _pk_state=yes
  fi
  echo "登录方式：密码登录 $(case "$_pw_state" in yes) echo 开着 ;; no) echo 已关闭 ;; *) echo 无法确认 ;; esac)；密钥登录 $(case "$_pk_state" in yes) echo 开着 ;; no) echo 没开 ;; *) echo 无法确认 ;; esac)（已保存的公钥有 $ak_n 把可用公钥，带限制的公钥不算）"
  _login_port="$(_exec_ssh_ports_known)"
  case ",$_login_port," in *",${_EXEC_NEXT_SSH_NEW:-},"*) [ -n "${_EXEC_NEXT_SSH_NEW:-}" ] && _login_port="$_EXEC_NEXT_SSH_NEW" ;; esac
  echo "下次登录：用 SSH 端口 $_login_port$(case "$_pw_state" in no) echo '，密码已关，必须用密钥（私钥文件）登录，记好私钥放哪' ;; yes) echo '，密码登录还开着' ;; *) echo '，密码开关无法确认，先别关当前窗口，另开终端验证能登录再关' ;; esac)。"
  local _login_cmd
  if _login_cmd=$(_exec_ssh_login_example "$_login_port"); then
    case "$_login_cmd" in
      *" -i "*) echo "登录命令（图形客户端请在连接设置里选择私钥文件，不要只填地址和端口）：" ;;
      *) echo "登录命令（图形客户端请在连接设置里选择私钥文件，不要只填地址和端口；终端用私钥登录请在 ssh 后加 -i 私钥文件路径）：" ;;
    esac
    echo "$_login_cmd"
  fi
  local _ufw_user_n="无法确认"
  if [ "$(_d D_FW unknown)" = "ufw-active" ] && command -v ufw >/dev/null 2>&1; then
    _ufw_user_n=$(LC_ALL=C ufw status 2>/dev/null | grep -cE 'ALLOW|DENY|LIMIT' || true)
    case "${_ufw_user_n:-}" in ''|*[!0-9]*) _ufw_user_n="无法确认" ;; esac
  fi
  echo "防火墙：$(_exec_zh "$(_d D_FW unknown)")，入站默认策略 $(_exec_zh "$(_d D_FW_DEFAULT_IN unknown)")（默认策略不算用户规则），用户规则 ${_ufw_user_n} 行（IPv4/IPv6 各算一行，总数不代表业务端口保留完整，下面清单为准）"
  echo "防火墙放行清单：$(_exec_handover_ufw_list)"
  case "$(_d D_DOCKER_PUBLISHED unknown)" in
    ''|none|unknown) ;;
    *) echo "Docker 提醒：Docker 已发布端口 $(_d D_DOCKER_PUBLISHED unknown)，可能绕过 UFW 常规规则，上面清单不含这部分，逐个确认来源限制。" ;;
  esac
  echo "Fail2ban：$(_exec_handover_f2b_params)"
  echo "Swap：$(_exec_val "$(_d D_SWAP_MB unknown)") MB（$(case "$(_d D_SWAP_DETAIL unknown)" in none) echo 无 Swap ;; unknown) echo 无法确认 ;; *) _exec_val "$(_d D_SWAP_DETAIL unknown)" ;; esac)）；BBR：$(_exec_accel_zh "$(_d D_BBR unknown)")"
  echo "时区：$(_exec_val "$(_d D_TIMEZONE unknown)")，时间同步 $(case "$(_d D_TIMESYNC unknown)" in yes) echo 已同步 ;; no) echo 未同步 ;; *) echo 无法确认 ;; esac)；日志上限：$(_exec_zh "$(_d D_JOURNAL_LIMIT unknown)")"
  echo "自动安全更新：$(case "${_EXEC_UU_PERIODIC:-unknown}" in on) if _exec_unattended_timers_active; then echo 已开启; else echo '配置已开启但定时器没都跑起来，不会按时更新'; fi ;; off) echo 没开启 ;; *) echo 无法确认 ;; esac)（不自动重启、不删旧内核）"
  echo "监听端口（TCP，含系统服务端口）：$(_exec_val "$(_d D_LISTENERS_TCP unknown)")"
  echo "九步完成情况："
  for i in "${!_EXEC_RESULT_STATES[@]}"; do
    echo "  ${_EXEC_RESULTS[$i]%%$'\n'*}"
  done
  if [ -n "${_EXEC_SNAPSHOT_DIR:-}" ]; then
    echo "优化前快照：$_EXEC_SNAPSHOT_DIR（vpsdazi history 选 8「恢复本次优化配置」可退回；apt 升级的包不退回）"
  else
    echo "优化前快照：无${_EXEC_SNAPSHOT_ERROR:+（$_EXEC_SNAPSHOT_ERROR）}；单步备份仍在 $dir/backups"
  fi
  echo "备份与记录：$dir/backups（配置备份）、$dir/history.log（变更记录）、$dir/baseline.txt（基线）"
  echo "说明：以上是结束时重新检测的真实状态，无法确认的项已标注。SSH 登录以新连接验证为准；防火墙是本机规则核验；云安全组在机器外、未验证，需在云控制台核对。"
}
# 生成+原子落盘+展示（结果单之后）。落盘失败也展示全文并明说。
_exec_handover_emit() {
  local text gen_rc
  # 交接单是结束时真实状态：密码/公钥检测若因 sshd -T 瞬时超时等
  # 变成 unknown，先重新检测一次再生成，不拿一次超时当最终结论
  # （真机实证：方案页已确认密码已关闭，交接单却写无法确认）。
  if { [ "$(_d D_SSH_PASSWORD unknown)" = "unknown" ] || [ "$(_d D_SSH_PUBKEY unknown)" = "unknown" ]; } \
     && declare -F detect_collect >/dev/null 2>&1; then
    detect_collect >/dev/null 2>&1 || true
  fi
  text=$(_exec_handover_text); gen_rc=$?
  echo ""
  printf '%s\n' "$text" | while IFS= read -r _hl; do
    case "$_hl" in
      ssh\ *) printf '  %s\n' "$_hl" ;;  # 登录命令独立一行不折行
      *) _exec_print_line "$_hl" 2 ;;
    esac
  done
  _EXEC_HANDOVER_PATH=""
  if [ "$gen_rc" -ne 0 ] || [ -z "$text" ]; then
    echo "  警告：交接单生成失败或为空，不落盘冒充完成。"
    _exec_hist "handover" "write-failed" "交接单生成失败 rc=$gen_rc"
    return 1
  fi
  if declare -F state_write_handover >/dev/null 2>&1; then
    local _hp="" _pipe_rc=() _hp_tmp=""
    _hp_tmp=$(mktemp "${TMPDIR:-/tmp}/vpsdazi-handover-path.XXXXXX" 2>/dev/null) || _hp_tmp=""
    if [ -n "$_hp_tmp" ]; then
      printf '%s\n' "$text" | state_write_handover > "$_hp_tmp"
      _pipe_rc=("${PIPESTATUS[@]}")
      _hp=$(cat "$_hp_tmp" 2>/dev/null)
      rm -f "$_hp_tmp"
    fi
    if [ "${_pipe_rc[0]:-1}" -eq 0 ] && [ "${_pipe_rc[1]:-1}" -eq 0 ] && [ -n "$_hp" ] \
       && printf '%s\n' "$text" | cmp -s - "$_hp"; then
      _EXEC_HANDOVER_PATH="$_hp"
      echo "  交接单已存并逐字节核对：$_EXEC_HANDOVER_PATH（以后在操作记录与恢复（vpsdazi history）选「看上次初始化结果」也能看）"
      _exec_hist "handover" "write" "$_EXEC_HANDOVER_PATH"
      return 0
    fi
  fi
  echo "  警告：交接单没存成文件，上面全文请先截图或复制保存；状态目录权限修好后重跑一条龙会重新生成。"
  _exec_hist "handover" "write-failed" "交接单落盘失败"
  return 1
}

# ---------- 中断续跑（进度落盘/断点） ----------
_exec_progress_step_complete() { # n：上次这步算不算已完成（可跳过）
  local state="${OC_PROG_STEP_STATE[$1]:-}"
  [ -n "$state" ] || return 1
  [ "$(_exec_result_disposition "$(_exec_step_key "$1")" "$state" apply)" = "complete" ]
}
# 续跑提示分开列：成功/已符合/保持现状才叫已完成；跳过/不支持
# 单列，不算已完成（结果单同口径），续跑按现状复核、未达目标
# 重新问。disposition 的 complete 只作进度清理口径，不作展示口径。
_exec_progress_done_list() {
  local n out=""
  for n in $(_exec_step_order); do
    case "${OC_PROG_STEP_STATE[$n]:-}" in
      success_verified|already_ok|keep)
        out="${out:+$out、}第$(_exec_step_number "$n")步" ;;
    esac
  done
  printf '%s' "${out:-无}"
}
_exec_progress_skipped_list() {
  local n out=""
  for n in $(_exec_step_order); do
    case "${OC_PROG_STEP_STATE[$n]:-}" in
      skipped|unsupported)
        out="${out:+$out、}第$(_exec_step_number "$n")步" ;;
    esac
  done
  printf '%s' "${out:-无}"
}
_exec_progress_next_step() {
  local n
  for n in $(_exec_step_order); do
    _exec_progress_step_complete "$n" || { _exec_step_number "$n"; return 0; }
  done
  echo "0"
}
# 续跑实际断点：第一个未完成步，或上次跳过/不支持且现在仍未达
# 目标、续跑会重新进入的步（与编排层 still_valid 复核同口径）。
_exec_progress_breakpoint() {
  local n
  for n in $(_exec_step_order); do
    if ! _exec_progress_step_complete "$n"; then
      _exec_step_number "$n"; return 0
    fi
    case "${OC_PROG_STEP_STATE[$n]:-}" in
      skipped|unsupported)
        _exec_progress_step_still_valid "$n" || { _exec_step_number "$n"; return 0; } ;;
    esac
  done
  echo "0"
}
# 每步结束落盘：状态取结果单最后一项（与展示同源），写失败明说不假装。
_exec_progress_record() { # n
  local n="$1" key state detail i
  [ "${_EXEC_PROGRESS_ACTIVE:-}" = "yes" ] || return 0
  key=$(_exec_step_key "$n")
  state=""; detail=""
  for i in "${!_EXEC_RESULT_KEYS[@]}"; do
    if [ "${_EXEC_RESULT_KEYS[$i]}" = "$key" ]; then
      state="${_EXEC_RESULT_STATES[$i]}"; detail="${_EXEC_RESULT_DETAILS[$i]:-}"
    fi
  done
  [ -n "$state" ] || return 0
  OC_PROG_STEP_STATE[n]="$state"
  OC_PROG_STEP_DETAIL[n]="$detail"
  OC_PROG_MODE=$(_exec_is_business && echo business || echo new)
  if ! oneclick_progress_save; then
    echo "  警告：进度落盘失败，中断后可能无法续跑（状态目录权限问题）；这步结果本身不受影响。"
    _exec_hist "oneclick" "progress-save-failed" "第$(_exec_step_number "$n")步进度落盘失败"
  fi
}
# 重进时提示续跑：回车续跑 / r 放弃进度重新开始 / n 取消。
# 返回 0 继续（_EXEC_RESUME=yes/no），2 取消。
_exec_resume_prompt() {
  local ans next skipped_list
  next=$(_exec_progress_breakpoint)
  [ "$next" != "0" ] || next=$(_exec_progress_next_step)
  skipped_list=$(_exec_progress_skipped_list)
  echo ""
  if [ "$skipped_list" != "无" ]; then
    _exec_print_notice "上次一条龙没跑完：开始于 ${OC_PROG_STARTED_AT}（模式 $([ "$OC_PROG_MODE" = business ] && echo 已有业务 || echo 新机)），已完成 $(_exec_progress_done_list)，上次跳过 ${skipped_list}（不算已完成，续跑按现状复核、未达目标会重新问），断点在第 ${next} 步。" 2
  else
    _exec_print_notice "上次一条龙没跑完：开始于 ${OC_PROG_STARTED_AT}（模式 $([ "$OC_PROG_MODE" = business ] && echo 已有业务 || echo 新机)），已完成 $(_exec_progress_done_list)，断点在第 ${next} 步。" 2
  fi
  _exec_print_dim "回车续跑：已完成的步跳过（结果单会标注），上次跳过的步按现状复核，从断点继续，快照和业务记录沿用上次开始前的。选 r 重新开始：已改好的不会撤销，只是九步重新逐项检查一遍。" 2
  [ -n "${OC_PROG_MIGRATED:-}" ] && _exec_print_dim "进度文件是旧格式，已迁移到新格式再续跑。" 2
  while true; do
    _exec_prompt '  回车续跑，r 放弃进度重新开始，n 取消：'
    if ! _exec_is_tty || ! _exec_read_line; then
      echo "已取消，未修改系统；进度保留，下次还能续跑。"
      return 2
    fi
    ans="$_EXEC_READ_ANS"
    case "$ans" in
      ''|y|Y) _EXEC_RESUME="yes"; return 0 ;;
      r|R)
        _EXEC_RESUME="no"
        # 放弃进度=放弃旧模式：清覆盖与切换标记，回到检测事实推荐；
        # 编排层随后按事实重定模式，不再沿用 OC_PROG_MODE
        _EXEC_MODE_OVERRIDE=""; _EXEC_MODE_SWITCHED=""
        oneclick_progress_clear || echo "  警告：旧进度清除失败，重新开始时会覆盖它。"
        echo "  已放弃上次进度，按全新一条龙重新开始（重新拍快照）。"
        _exec_temp_key_notice
        return 0 ;;
      n|N|no|NO)
        echo "已取消，未修改系统；进度保留，下次还能续跑。"
        return 2 ;;
      *) echo "  没看懂「$ans」：回车续跑，r 重新开始，n 取消。" ;;
    esac
  done
}


# 续跑防过期：上次记的完成状态必须与现在实际状态一致才跳过。
# 安全网到点恢复、外部手改、服务被停都会让记录过期——不一致就
# 重做这步（步内再按现状安全处理），不拿旧记录冒充现在完成。
# 续跑同标准复核：skipped 不是永久通行证——只有当前已达该步
# 目标才可跳过，未达目标重进该步重新选（用户仍可再跳过）；
# unsupported 同理须目标已达或支持条件仍成立（6/7/9 按目标核对）。
_exec_progress_step_still_valid() { # n
  local state="${OC_PROG_STEP_STATE[$1]:-}"
  case "$state" in
    skipped|unsupported|success_verified|already_ok|keep) ;;
    *) return 1 ;;
  esac
  case "$1" in
    1) _exec_check_base_packages >/dev/null 2>&1
       [ "$_EXEC_PKG_CHECK" = "ok" ] && [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ] ;;
    2) [ "$(_d D_TIMEZONE unknown)" = "Asia/Shanghai" ] && [ "$(_d D_TIMESYNC unknown)" = "yes" ] ;;
    3) _exec_journal_target >/dev/null 2>&1 && _exec_journal_within_target ;;
    4) _exec_swap_target_ok && \
       { [ "$(_d D_BBR unknown)" = "bbr" ] || [ "$(_d D_BBR_AVAILABLE unknown)" = "no" ] || _exec_is_container; } ;;
    5) _exec_unattended_target_ok ;;
    6) _exec_step6_target_ok ;;
    7) _exec_step7_target_ok ;;
    8) local _ports; _ports=$(_exec_ssh_ports_known)
       [ -n "$_ports" ] && case ",$_ports," in *,22,*) false ;; *) true ;; esac ;;
    9) _exec_step9_target_ok ;;
    *) return 1 ;;
  esac
}
# 安全网并发复核：限时自动恢复还在倒计时就不叠加新改动（续跑/回滚/
# 全新一条龙同一口径）。状态文件在但 timer 已不在=可能已恢复，
# 明说并靠实际状态重检，不删状态文件（归安全网机制清理）。
# 无参=交互版（一条龙/快照/ fail2ban 步：可走新连接证据取消）；
# block=只读阻断版（命令集/工具箱/历史恢复等旁路入口）：有待恢复
# 只列明细+指引并返回 1，不提示、不取消、不清理，防叠加改动被
# 旧 timer 一起还原。无待恢复返回 0。
_exec_safety_net_gate() { # [block]
  local st unit deadline now pending="" pending_files="" details=""
  for st in "$(state_dir)"/ssh-restore-*.state "$(state_dir)/ufw-disable.state" "$(state_dir)/ufw-ipv6-guard.state"; do
    [ -f "$st" ] || [ -L "$st" ] || continue
    unit=$(sed -n 's/^unit=//p' "$st" 2>/dev/null | head -n1)
    deadline=$(sed -n 's/^deadline_epoch=//p' "$st" 2>/dev/null | head -n1)
    now=$(date +%s)
    pending="${pending:+$pending、}${unit:-未知定时器}"
    pending_files="${pending_files:+$pending_files }$st"
    case "$deadline" in
      ''|*[!0-9]*) details="${details:+$details；}$st 恢复时刻无法确认" ;;
      *) if [ "$now" -ge "$deadline" ]; then
           details="${details:+$details；}$st 已过恢复时刻，可能已自动恢复或正在恢复"
         else
           details="${details:+$details；}$st 约 $(( (deadline - now + 59) / 60 )) 分钟后自动恢复"
         fi ;;
    esac
    if [ -n "$unit" ]; then
      details="$details（timer $(_exec_safety_unit_state "${unit}.timer")，恢复 service $(_exec_safety_unit_state "${unit}.service")）"
    fi
  done
  [ -n "$pending_files" ] || return 0
  # state 存在即待恢复：timer inactive/查不到/deadline 过期都不
  # 放行叠加，也不删 state。只能以新连接证据走统一取消，或暂停等恢复。
  _exec_print_danger "安全网待恢复（$pending）：$details。现在叠加新改动可能被它一起还原，或与待恢复状态打架。" 2
  if [ "${1:-}" = "block" ]; then
    _exec_print_notice "本次不叠加修改。先等自动恢复完成，或确认新连接能登录后到 history 选 7 由程序核对新连接再取消；状态可敲 vpsdazi doctor 查看。不要关当前窗口，也不要单独停止 timer。" 2
    return 1
  fi
  local _st _all_cancelled=yes
  for _st in $pending_files; do
    [ -f "$_st" ] || continue
    if ! _exec_safety_cancel_offer "$_st" "安全网"; then _all_cancelled=no; fi
  done
  [ "$_all_cancelled" = "yes" ] && return 0
  _exec_print_notice "先完成原恢复事务，再重新运行；仅凭输入 y 不取消仍未验证的恢复保护。" 2
  _exec_print_dim "已暂停。$(_exec_safety_cancel_hint ssh)。UFW 网同理：$(_exec_safety_cancel_hint ufw)。不要关当前窗口。" 2
  return 1
}

# 临时私钥不累积/不误删：只提示已有的 vpsdazi-key-* 目录，
# 确认下载后由用户自己删；搭子不自动删（删错就没钥匙了）。
_exec_temp_key_notice() {
  local home_sys d found=""
  home_sys=$(sysroot_path "$(_exec_target_home)")
  for d in "$home_sys"/vpsdazi-key-*; do
    [ -d "$d" ] || continue
    found="${found:+$found、}$(_exec_target_home)/$(basename "$d")"
  done
  if [ -n "$found" ]; then
    _exec_print_notice "服务器上还有临时私钥目录：$found。确认私钥已下载到你自己电脑并能登录后，安全清理对应临时副本；没下载先不要删。历史目录不会自动删，防止误删唯一的钥匙。" 2
  fi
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


# 展示九步：1时间 2内存网络 3更新 4日志 5自动安全更新
# 6密钥关密码 7 SSH端口 8防火墙 9 Fail2ban（内部 slot 顺序见
# _exec_step_order，slot 不随展示步号变，旧进度不误续）。
# 依赖：关密码在前，改端口第二连接用密钥证据；防火墙按最终
# SSH 端口放行并保留已有规则；Fail2ban 最后按最终端口装/更新。
_exec_step_title() {
  case "$1" in
    1) echo '软件更新与组件';; 2) echo '系统时间与时区';;
    3) echo '日志与磁盘保护';; 4) echo '内存与网络优化';;
    5) echo '自动安全更新';; 6) echo 'SSH 密钥登录';;
    7) echo '防火墙安全配置';; 8) echo 'SSH 登录端口';;
    9) echo 'SSH 防爆破保护';;
  esac
}
_exec_step_purpose() {
  case "$1" in
    1) echo '刷新软件索引，补齐常用命令，装上安全补丁' ;;
    2) echo '把时区设为中国标准时间（Asia/Shanghai），并开启时间同步' ;;
    3) echo '限制系统日志大小，防止日志撑爆磁盘（只管系统日志）' ;;
    4) echo '内存不够时有缓冲，网络更稳（Swap 与网络调优）' ;;
    5) echo '系统每天自己安装安全补丁，不自动重启、不删旧内核' ;;
    6) echo '用密钥登录代替密码，降低被猜密码的风险' ;;
    7) echo '开启防火墙，只放行必要的网络入口' ;;
    8) echo '把 SSH 改到随机高位端口，减少扫描骚扰；已是非 22 端口保持现状' ;;
    9) echo "反复试登录的来源自动封禁（10 分钟内 10 次失败，$(_exec_f2b_plan_scope_text) 1 小时）" ;;
  esac
}
_exec_step_risk() {
  case "$1" in
    1) echo '升级可能重启服务；已有业务模式默认只补缺失、不整体升级，升级选项保留可选' ;;
    2) echo '改时区会影响定时任务的执行时刻，改完请核对 定时任务' ;;
    3) echo '不主动清理历史日志；系统可能按保留策略淘汰旧日志' ;;
    4) echo 'tcpfit 会改网络参数，一键调优测速耗流量；已有业务进基础调优更稳' ;;
    5) echo '后台偶尔占用软件包管理几分钟，装包时可能要等' ;;
    6) echo '私钥丢了可能登不进来，先下载保存好；关密码后只验一次新连接，失败自动恢复' ;;
    7) echo '没放行的端口会被拦在外面；启用前先核对放行清单，规则核对通过才正式生效' ;;
    8) echo '记好新端口，云安全组也要放行；新端口验证成功后自动关闭旧 22' ;;
    9) echo '封错会把自己挡在门外一段时间；只保护最终 SSH 端口，你当前 IP 有临时保护' ;;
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
        echo "系统 $(_d D_OS_PRETTY 未知)，极简基础包齐全$([ "$(_d D_HOSTNAME_IN_HOSTS unknown)" = "no" ] && echo "，主机名 $(_d D_HOSTNAME 未知) 没被本机认出")$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '')"
      else
        echo "系统 $(_d D_OS_PRETTY 未知)，极简基础包缺：${_EXEC_MISSING_PKGS[*]}$([ "$(_d D_HOSTNAME_IN_HOSTS unknown)" = "no" ] && echo "，主机名没被本机认出")$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '')"
      fi
      ;;
    2) echo "时区 $(_exec_val "$(_d D_TIMEZONE unknown)")，时间同步 $(case "$(_d D_TIMESYNC unknown)" in yes) echo 已同步 ;; no) echo 未同步 ;; *) echo 无法确认 ;; esac)" ;;
    3) echo "日志上限 $(_exec_zh "$(_d D_JOURNAL_LIMIT unknown)")，当前约 $(_exec_val "$(_d D_JOURNAL_MB unknown)") MB，磁盘 $(_exec_val "$(_d D_DISK_TOTAL unknown)")（可用约 $(_exec_val "$(_d D_DISK_FREE_GB unknown)") GB）" ;;
    4) local _perf_owner=""
       if [ "$(_d D_TCPFIT_MANAGED no)" = yes ]; then _perf_owner="，检测到 tcpfit 调优配置"
       elif [ -e "$(sysroot_path /etc/sysctl.d/99-vpsdazi-bbr.conf)" ] || [ -e "$(sysroot_path /etc/sysctl.d/99-vpsdazi-swappiness.conf)" ]; then _perf_owner="，Swap/BBR 由搭子兜底配置"
       elif [ "$(_d D_TCPFIT no)" = yes ]; then _perf_owner="，tcpfit 只装过、未见调优配置"
       fi
       if [ "$(_d D_TCPFIT_MANAGED no)" = yes ] && [ "$(_d D_BBR unknown)" != bbr ]; then
         echo "Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB$_perf_owner（当前算法 $(_exec_val "$(_d D_BBR unknown)")，非 BBR）"
       else
         echo "Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB$([ "$(_d D_ZRAM no)" = "yes" ] && echo '（含 ZRAM）')，BBR $(_exec_accel_zh "$(_d D_BBR unknown)")$_perf_owner"
       fi ;;
    5)
      _exec_unattended_effective
      case "$_EXEC_UU_PERIODIC" in
        on) if _exec_unattended_timers_active; then
              echo "自动安全更新已开启$([ "$_EXEC_UU_LOCKS" = ok ] && echo '，不自动重启、不删旧内核' || echo '，但重启/删内核设置待核对')"
            else
              echo "自动安全更新配置已开启，但定时器没都跑起来，不会按时更新"
            fi ;;
        off) echo "自动安全更新没开启" ;;
        *) echo "自动安全更新状态无法确认" ;;
      esac ;;
    6) echo "SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")，密码登录 $(case "$(_d D_SSH_PASSWORD unknown)" in yes) echo 开着 ;; no) echo 已关闭 ;; *) echo 无法确认 ;; esac)" ;;
    7)
      if [ "$(_d D_FW unknown)" = "ufw-active" ]; then
        echo "防火墙已开（放行清单 $(_exec_val "$(_d D_FW_RULES unknown)") 行，IPv4/IPv6 各算一行），SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")"
      elif command -v ufw >/dev/null 2>&1; then
        echo "防火墙未启用（UFW 已装、没开），SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '')"
      else
        echo "防火墙未启用（UFW 未安装，启用时自动装），SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")$([ "$(_d D_PROTECT_MODE no)" = "yes" ] && echo '')"
      fi
      ;;
    8) echo "SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")，密码登录 $(case "$(_d D_SSH_PASSWORD unknown)" in yes) echo 开着 ;; no) echo 已关闭 ;; *) echo 无法确认 ;; esac)$([ "$(_d D_NAT_STATE unknown)" = "present" ] && echo '，有 NAT 转发，改端口要同步商家面板')" ;;
    9) echo "Fail2ban $(_exec_zh "$(_d D_FAIL2BAN unknown)")，SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")$([ "$(_d D_FAIL2BAN unknown)" = "active" ] && echo "，封禁范围：$(_exec_f2b_plan_scope_text)")" ;;
  esac
}

_exec_print_line() {
  if declare -F ui_wrap_text >/dev/null; then ui_wrap_text "$1" "${2:-0}"; else printf '%*s%s\n' "${2:-0}" '' "$1"; fi
}
# 推荐模式：检测事实（D_PROTECT_MODE）决定默认，用户按 s 切换后
# _EXEC_MODE_OVERRIDE 覆盖默认推荐；切换只改第 1/4/7 步等默认方向，
# 不改检测事实（防火墙保留端口仍按实际监听、证据不足仍拦截）。
# 证据不完整（unknown）默认按已有业务：无法确认是空机器时宁可保守，
# 确认是新机的人按 s 切到新机模式即可，方案页把依据写清。
_EXEC_MODE_OVERRIDE=""
_exec_is_business() {
  case "${_EXEC_MODE_OVERRIDE:-}" in
    business) return 0 ;;
    new) return 1 ;;
  esac
  case "${D_PROTECT_MODE:-unknown}" in yes|unknown) return 0 ;; *) return 1 ;; esac
}
_exec_mode_name() { if _exec_is_business; then printf '已有业务'; else printf '新机'; fi; }
_exec_plan_mode_lines() {
  local _reasons _fact_business=no
  _reasons=$(_exec_protect_reasons_zh "$(_d D_PROTECT_REASONS unknown)")
  case "${D_PROTECT_MODE:-unknown}" in yes|unknown) _fact_business=yes ;; esac
  case "${D_PROTECT_MODE:-unknown}" in
    yes) _exec_print_dim "这台机器已有业务（$_reasons），推荐按已有业务保守处理。" 2 ;;
    unknown) _exec_print_dim "无法确认是空机器（$_reasons），默认按已有业务保守推荐；确认是新机可在开始时按 s 切换。" 2 ;;
    *) _exec_print_dim "未发现已有业务迹象，按新机推荐。" 2 ;;
  esac
  if [ "${_EXEC_MODE_SWITCHED:-}" = yes ]; then
    _exec_print_notice "当前推荐模式：$(_exec_mode_name)（你已切换；只改默认推荐，不改检测结果）。" 2
  elif { [ "$_fact_business" = "yes" ] && ! _exec_is_business; } || { [ "$_fact_business" = "no" ] && _exec_is_business; }; then
    _exec_print_dim "当前推荐模式：$(_exec_mode_name)（沿用上次模式；开始时按 s 可切换，只改默认推荐）。" 2
  else
    _exec_print_dim "当前推荐模式：$(_exec_mode_name)（开始时按 s 可切换，只改默认推荐）。" 2
  fi
  _exec_print_dim "每步回车选推荐；未符合的步可跳过，已符合的步回车保持现状。" 2
}

# 已符合判定单一出处：方案页标记与编排 keep 分支共用同一口径。
_exec_step_keep_ok() { # slot
  local _saved_reason="${_EXEC_TARGET_REASON:-}" _rc=1 _jcur _jrec _jmb
  case "$1" in
    1) _exec_check_base_packages >/dev/null 2>&1
       if _exec_is_business && [ "$_EXEC_PKG_CHECK" = ok ] && [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ] && [ "$(_d D_HOSTNAME_IN_HOSTS unknown)" != no ]; then _rc=0; fi ;;
    2) [ "$(_d D_TIMEZONE unknown)" = Asia/Shanghai ] && [ "$(_d D_TIMESYNC unknown)" = yes ] && _rc=0 ;;
    3) if _exec_journal_target >/dev/null 2>&1 && _exec_journal_within_target; then
         _jmb=$((_EXEC_J_CUR_USE_BYTES / 1048576)); [ "$_jmb" -lt 1 ] && _jmb=1
         case "$(_d D_JOURNAL_MB unknown)" in ''|*[!0-9]*) _rc=0 ;; *) [ "$(_d D_JOURNAL_MB 0)" -le "$_jmb" ] && _rc=0 ;; esac
       fi ;;
    4) if _exec_swap_target_ok && { [ "$(_d D_BBR unknown)" = bbr ] || [ "$(_d D_BBR_AVAILABLE unknown)" = no ] || _exec_is_container; }; then _rc=0; fi ;;
    5) if _exec_unattended_target_ok; then _rc=0; fi ;;
    6) _exec_step6_target_ok && _rc=0 ;;
    7) _exec_step7_target_ok && _rc=0 ;;
    8) local _ports; _ports=$(_exec_ssh_ports_known)
       if [ -n "$_ports" ]; then case ",$_ports," in *,22,*) ;; *) _rc=0 ;; esac; fi ;;
    9) _exec_step9_target_ok && _rc=0 ;;
  esac
  _EXEC_TARGET_REASON="$_saved_reason"
  return $_rc
}
# 已符合步提醒：与保持现状对应，无对应提醒时整段省略。
_exec_step_keep_risk() {
  case "$1" in
    3) echo '不主动清理历史日志；系统可能按保留策略淘汰旧日志' ;;
    5) echo '后台偶尔占用软件包管理几分钟，装包时可能要等' ;;
    6) echo '私钥保管好，丢了可能登不进来' ;;
    7) echo '没放行的端口仍会被拦；云安全组是另一层，新增端口两层都要放行' ;;
    8) echo '记好当前端口，下次用它登录' ;;
    9) echo '封错会把自己挡在门外一段时间' ;;
    *) echo '' ;;
  esac
}
_exec_print_plan() {
  if declare -F ui_title >/dev/null; then ui_title 'VPS 新机一条龙优化 · 本机方案'; else echo '一条龙方案（9 步）'; fi
  _exec_print_dim "$(_d D_OS_PRETTY 未知系统) · $(_d D_CPU '?') 核 / $(_d D_MEM_MB '?') MB" 2
  echo ''
  local _n
  [ "${_EXEC_RESUME_CANDIDATE:-}" = yes ] && _exec_print_notice "上次一条龙没走完：开始后会先问是否续跑，已完成的步跳过、上次跳过的步按现状复核，从断点继续。" 2
  for _n in $(_exec_step_order); do
    if _exec_step_keep_ok "$_n"; then
      _exec_print_subhead "$(_exec_step_number "$_n"). $(_exec_step_title "$_n")（已符合）" 2
      _exec_print_label_line "当前：" "$(_exec_step_current "$_n")" 5
      _exec_print_label_line "目标：" "保持即可" 5
    else
      _exec_print_subhead "$(_exec_step_number "$_n"). $(_exec_step_title "$_n")" 2
      _exec_print_label_line "当前：" "$(_exec_step_current "$_n")" 5
      _exec_print_label_line "目标：" "$(_exec_step_purpose "$_n")" 5
    fi
  done
  echo ''
  _exec_plan_mode_lines
  local _pct
  _pct=$(_d D_DISK_USED_PCT unknown)
  case "$_pct" in ''|*[!0-9]*) ;; *) [ "$_pct" -ge 85 ] && _exec_print_danger "注意：磁盘已用 ${_pct}%，先清理或扩容再升级。" 2 ;; esac
  _pct=$(_d D_INODE_USED_PCT unknown)
  case "$_pct" in ''|*[!0-9]*) ;; *) [ "$_pct" -ge 85 ] && _exec_print_danger "注意：inode 已用 ${_pct}%，小文件可能写不进去。" 2 ;; esac
  case "$(_d D_DOCKER_PUBLISHED unknown)" in ''|none|unknown) ;; *) _exec_print_notice "Docker 已发布端口可能绕过 UFW 常规规则，启用防火墙前逐个确认。" 2 ;; esac
  [ "$(_d D_SSH_PORTS unknown)" = unknown ] && _exec_print_danger "SSH 实际端口无法确认：不猜端口，相关变更暂停。" 2
  echo ''
}
# 开始提示：回车开始 / s 切换推荐模式（重渲染方案）/ n 取消。
# EOF/非交互按取消，不执行任何修改。返回 0 开始，2 取消。
_exec_plan_start() {
  local _ans _other
  while true; do
    if _exec_is_business; then _other="新机"; else _other="已有业务"; fi
    if declare -F ui_prompt >/dev/null; then
      ui_prompt "  开始逐项优化？[回车开始，s 切换到${_other}模式，d 详情，n 取消]："
    else
      _exec_prompt "$(printf '  开始逐项优化？[回车开始，s 切换到%s模式，d 详情，n 取消]：' "$_other")"
    fi
    if ! _exec_is_tty || ! _exec_read_line; then echo '已取消，未修改系统。'; return 2; fi
    _ans="$_EXEC_READ_ANS"
    case "$_ans" in
      ''|y|Y|yes|YES) return 0 ;;
      s|S)
        if _exec_is_business; then _EXEC_MODE_OVERRIDE="new"; else _EXEC_MODE_OVERRIDE="business"; fi
        _EXEC_MODE_SWITCHED=yes
        echo "  已切换推荐模式：$(_exec_mode_name)（只改默认推荐，不改检测事实）。方案重新显示："
        echo ''
        _exec_print_plan
        ;;
      d|D) local _slot; for _slot in $(_exec_step_order); do printf "  [%s/9] %s\n" "$(_exec_step_number "$_slot")" "$(_exec_step_evidence "$_slot")"; done ;;
      n|N|no|NO) echo '已取消，未修改系统。'; return 2 ;;
      *) echo "没看懂「$_ans」：回车开始，s 切换模式，d 详情，n 取消。" ;;
    esac
  done
}
# 逐屏统一呈现：现状/作用/建议/风险分开行，数字选项分行，
# [1] 永远是推荐项（回车选它）；非交互/EOF/管道选安全项
# （调用方须把 safe 指向跳过/保持项）一律不执行。
_EXEC_CHOICE=1
_EXEC_ANSWER=""
# 判定证据透明化（轻量）：影响本步默认的判断依据一句话，
# 只展示已有检测证据，不新增检测、不层层展开。
_exec_step_evidence() {
  case "$1" in
    1)
      _exec_check_base_packages >/dev/null 2>&1
      if [ "$_EXEC_PKG_CHECK" != "ok" ]; then echo "基础包缺失无法确认；推荐模式 $(_exec_mode_name)（依据见方案页）"
      elif [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ]; then echo "极简基础包检测齐全（已符合依据）；推荐模式 $(_exec_mode_name)；全能包清单：$(printf '%s、' "${_EXEC_OPTIONAL_PACKAGES[@]}" | sed 's/、$//')"
      else echo "极简基础包检测缺：${_EXEC_MISSING_PKGS[*]}；推荐模式 $(_exec_mode_name)；全能包清单：$(printf '%s、' "${_EXEC_OPTIONAL_PACKAGES[@]}" | sed 's/、$//')"; fi ;;
    2) echo "时区检测 $(_exec_val "$(_d D_TIMEZONE unknown)")、时间同步 $(case "$(_d D_TIMESYNC unknown)" in yes) echo 已同步 ;; no) echo 未同步 ;; *) echo 无法确认 ;; esac)（已符合须两者都对）" ;;
    3) local _tier_ev; _tier_ev=$(_exec_journal_tier); _tier_ev="${_tier_ev%% *}"
       echo "日志上限检测 $(_exec_zh "$(_d D_JOURNAL_LIMIT unknown)")、当前约 $(_exec_val "$(_d D_JOURNAL_MB unknown)") MB、磁盘 $(_exec_val "$(_d D_DISK_TOTAL unknown)") 分档建议上限 ${_tier_ev:-无法确认}M" ;;
    4) echo "Swap 检测 $(_exec_val "$(_d D_SWAP_MB unknown)") MB、BBR $(_exec_accel_zh "$(_d D_BBR unknown)")$([ "$(_d D_TCPFIT_MANAGED no)" = "yes" ] && echo '、检测到 tcpfit 调优配置')$([ "$(_d D_TCPFIT_MANAGED no)" != "yes" ] && { [ -e "$(sysroot_path /etc/sysctl.d/99-vpsdazi-bbr.conf)" ] || [ -e "$(sysroot_path /etc/sysctl.d/99-vpsdazi-swappiness.conf)" ]; } && echo '、Swap/BBR 由搭子兜底配置')（已调好须 Swap 合适且重启自动启用、BBR 已开/内核不支持）；推荐模式 $(_exec_mode_name)" ;;
    5)
      _exec_unattended_effective
      echo "自动安全更新 $(case "$_EXEC_UU_PERIODIC" in on) echo 已开启 ;; off) echo 没开启 ;; *) echo 无法确认 ;; esac)、不自动重启/不删旧内核 $([ "$_EXEC_UU_LOCKS" = ok ] && echo 已确认 || echo 待核对)；已符合须实际配置和定时器都对" ;;
    6)
      local _akf _akn2=0
      _akf=$(_exec_authorized_keys)
      _akn2=$(_exec_ak_file_count_usable "$_akf")
      echo "密码登录 $(case "$(_d D_SSH_PASSWORD unknown)" in yes) echo 开着 ;; no) echo 已关闭 ;; *) echo 无法确认 ;; esac)、已保存的公钥有 $_akn2 把可用公钥（带限制的公钥不算能正常登录的）；当前会话是否密钥登录进入本步时核登录日志" ;;
    7)
      local _extra_ev; _extra_ev=$(_exec_ufw_extra_listeners)
      echo "防火墙检测 $(_exec_zh "$(_d D_FW unknown)")、SSH 实际端口 $(_exec_val "$(_exec_ssh_ports_known)")（$(_exec_zh "$(_d D_SSH_PORTS_CONFIDENCE unknown)")）；保留清单依据：其他对外监听 $(case "$_extra_ev" in none) echo 无 ;; unknown) echo 无法确认 ;; *) echo "$_extra_ev" ;; esac)" ;;
    8) echo "SSH 实际端口 $(_exec_val "$(_exec_ssh_ports_known)")（$(_exec_zh "$(_d D_SSH_PORTS_CONFIDENCE unknown)")）；已是非 22 端口才算已符合、保持不重复改" ;;
    9) echo "Fail2ban 检测 $(_exec_zh "$(_d D_FAIL2BAN unknown)")、SSH 实际端口 $(_exec_val "$(_exec_ssh_ports_known)")（$(_exec_zh "$(_d D_SSH_PORTS_CONFIDENCE unknown)")，保护最终实际端口）" ;;
  esac
}
_exec_print_step_header() { # stable slot [recommendation]
  local n="$1" label
  label="[$(_exec_step_number "$1")/9] $(_exec_step_title "$1")"
  echo ''
  if declare -F ui_section >/dev/null; then ui_section "$label"; else echo "$label"; fi
  _exec_print_labeled "当前" "$(_exec_step_current "$n")"
  echo ''
  _exec_print_labeled "推荐" "${2:-$(_exec_step_purpose "$n")}"
  local _risk
  if _exec_step_keep_ok "$n"; then _risk=$(_exec_step_keep_risk "$n"); else _risk=$(_exec_step_risk "$n"); fi
  if [ -n "$_risk" ]; then echo ''; _exec_print_labeled "提醒" "$_risk"; fi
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
    if declare -F ui_prompt >/dev/null; then ui_prompt "  请选择 [1-$#]（回车默认 1，d 查看详情）："; else printf '  请选择 [1-%s]（回车默认 1，d 查看详情）：' "$#"; fi
    if ! _exec_is_tty || ! _exec_read_line; then _EXEC_CHOICE="$safe"; echo "（已取消，按跳过/保持现状处理）"; return 0; fi
    ans="$_EXEC_READ_ANS"
    case "$ans" in
      '') _EXEC_CHOICE=1; return 0 ;;
      d|D) _exec_print_labeled '检测详情' "$(_exec_step_evidence "$n")"; _exec_print_labeled '作用' "$(_exec_step_purpose "$n")"
           local _drisk; if _exec_step_keep_ok "$n"; then _drisk=$(_exec_step_keep_risk "$n"); else _drisk=$(_exec_step_risk "$n"); fi
           [ -n "$_drisk" ] && _exec_print_labeled '提醒' "$_drisk" ;;
      *[!0-9]*) echo "  没看懂「$ans」：输入选项数字，或回车选推荐。" ;;
      *)
        if [[ "$ans" =~ ^[1-9]$ ]] && [ "$ans" -le "$#" ]; then _EXEC_CHOICE="$ans"; return 0; fi
        echo "  没有 [$ans] 这个选项：输入 1-$#，或回车选推荐。" ;;
    esac
  done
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
  _exec_print_result "为安全先停下" "$4" blocked
  _EXEC_LAST_STATE="blocked"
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
# 文件在不等于开着。总开关 APT::Periodic::Enable 为关时周期更新
# 整体不跑（两项子开关写 1 也不算开）；该键缺失按 apt 默认开。
# 用户选开才写搭子 drop-in 真开启周期更新，沿用
# 现有软件源策略（不手写来源清单、不覆盖原有文件），锁不自动重启、
# 不自动删旧内核，写后回读有效值并验证两个 apt timer 都在跑。
_EXEC_UU_PERIODIC="unknown"
_EXEC_UU_LOCKS="unknown"
_exec_unattended_effective() {
  _EXEC_UU_PERIODIC="unknown"; _EXEC_UU_LOCKS="unknown"
  command -v apt-config >/dev/null 2>&1 || return 1
  local dump upd="" uu="" reboot="" rmk="" enable="" master="on"
  dump=$(apt-config dump 2>/dev/null) || return 1
  enable=$(printf '%s\n' "$dump" | sed -n 's/^APT::Periodic::Enable "\([^"]*\)";/\1/p' | tail -n1)
  upd=$(printf '%s\n' "$dump" | sed -n 's/^APT::Periodic::Update-Package-Lists "\([^"]*\)";/\1/p' | tail -n1)
  uu=$(printf '%s\n' "$dump" | sed -n 's/^APT::Periodic::Unattended-Upgrade "\([^"]*\)";/\1/p' | tail -n1)
  reboot=$(printf '%s\n' "$dump" | sed -n 's/^Unattended-Upgrade::Automatic-Reboot "\([^"]*\)";/\1/p' | tail -n1)
  rmk=$(printf '%s\n' "$dump" | sed -n 's/^Unattended-Upgrade::Remove-Unused-Kernel-Packages "\([^"]*\)";/\1/p' | tail -n1)
  # 总开关：缺失按 apt 默认开；明确关（0/false/no/off）则整体关，
  # 子开关写 1 也不算开；读不懂的值标 unknown，不冒充已开启。
  case "$(printf '%s' "$enable" | tr '[:upper:]' '[:lower:]')" in
    ''|true|yes|on) master="on" ;;
    false|no|off) master="off" ;;
    *)
      if _exec_is_number "$enable"; then
        [ "$enable" -ge 1 ] && master="on" || master="off"
      else
        master="unknown"
      fi ;;
  esac
  # dump 成功但子键缺失 = 没有配置开启它，按关着算（证据成立，不是猜）
  if [ "$master" = "off" ]; then
    _EXEC_UU_PERIODIC="off"
  elif [ "$master" = "unknown" ]; then
    _EXEC_UU_PERIODIC="unknown"
  elif _exec_is_number "$upd" && [ "$upd" -ge 1 ] && _exec_is_number "$uu" && [ "$uu" -ge 1 ]; then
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
# 自动更新已符合的完整目标（步内 already_ok / 已符合判定 / 续跑
# 复核 / 编排保持分支共用同一口径）：有效值开着（含总开关）、
# 不自动重启/不删旧内核、程序在、两个定时器都在跑且开机自启。
# 只看配置不看定时器，续跑会把「不会按时跑」误判为已完成。
_exec_unattended_target_ok() {
  _exec_unattended_effective >/dev/null 2>&1
  [ "${_EXEC_UU_PERIODIC:-}" = "on" ] && [ "${_EXEC_UU_LOCKS:-}" = "ok" ] && \
    command -v unattended-upgrade >/dev/null 2>&1 && _exec_unattended_timers_active
}
step_unattended_optional() {
  if [ ! -d /run/systemd/system ] && [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    _EXEC_STEP_STATE="unsupported"; _exec_detail "非 systemd 环境，自动安全更新定时器暂不支持（不算失败）"; return 2
  fi
  local conf52
  conf52=$(sysroot_path /etc/apt/apt.conf.d/52vpsdazi-unattended.conf)
  if [ "${_EXEC_FORCE_RECONFIG:-}" != "yes" ] && _exec_unattended_target_ok; then
    _EXEC_STEP_STATE="already_ok"
    _exec_detail "自动安全更新已经开启（有效值核对：周期更新开着、不自动重启、不删旧内核，两个定时器都在跑），保持现状"
    return 0
  fi
  if ! command -v unattended-upgrade >/dev/null 2>&1; then
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l _exec_apt_run "apt-install-unattended" apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install --no-remove -y unattended-upgrades; then
      _EXEC_STEP_FAIL_CLASS="partial"
      _exec_detail "unattended-upgrades 安装失败，未开启自动更新（不影响其他项），详情看日志 $_EXEC_APT_LOG"
      return 1
    fi
  fi
  # D10：先写配置并验有效值，验过才启用定时器；验不过恢复备份、
  # 原定时器状态一字不动，不先启用再验。
  local _uu_backup="" _uu_timer_was
  _uu_timer_was="$(_exec_timer_enabled_state apt-daily.timer)/$(_exec_timer_enabled_state apt-daily-upgrade.timer)"
  # 只写搭子自己的 drop-in：原有 20/50 等文件一字不改，软件源策略沿用现有
  if ! _exec_write_file "$conf52" "unattended" 644 '// vpsdazi：开启周期安全更新，沿用现有软件源策略，只锁不自动重启、不自动删旧内核
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
'; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "自动安全更新配置写入失败，未开启，定时器原状态未改（$_uu_timer_was）"
    return 1
  fi
  _uu_backup="$_EXEC_LAST_BACKUP"
  _exec_unattended_effective
  # D10 恢复结果分文案：恢复并验证才说已恢复；未验证明说手动核对，
  # 不拿恢复动作冒充恢复结果。定时器原状态两分支都不动。
  local _uu_restore_note=""
  if [ "$_EXEC_UU_PERIODIC" = "unknown" ]; then
    _exec_restore_file "$conf52" "$_uu_backup" "unattended" || true
    if [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ]; then
      _uu_restore_note="已恢复原配置并验证"
    else
      _uu_restore_note="原配置恢复未验证（备份 ${_uu_backup:-无}，手动核对 $conf52）"
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
    fi
    _EXEC_STEP_STATE="unknown"
    _exec_detail "自动安全更新配置已写但读不到 apt 有效值（apt-config 不可用），无法确认真开启，$_uu_restore_note、定时器原状态未改（$_uu_timer_was）；请 apt-config dump 核对 Periodic 两项"
    _exec_hist "unattended" "unknown" "apt-config 有效值读不到，$_uu_restore_note"
    return 0
  fi
  if [ "$_EXEC_UU_PERIODIC" != "on" ] || [ "$_EXEC_UU_LOCKS" != "ok" ]; then
    _exec_restore_file "$conf52" "$_uu_backup" "unattended" || true
    if [ "${_EXEC_RESTORE_VERIFIED:-}" = "yes" ]; then
      _uu_restore_note="已恢复原配置并验证"
      _EXEC_STEP_FAIL_CLASS="partial"
    else
      _uu_restore_note="原配置恢复未验证（备份 ${_uu_backup:-无}，手动核对 $conf52）"
      _EXEC_STEP_FAIL_CLASS="unconfirmed"
    fi
    _exec_detail "自动安全更新没真开启：写完后实际仍不对，多半有排在后面的 apt 配置把它覆盖了；$_uu_restore_note、定时器原状态未改（$_uu_timer_was）；可用 apt-config dump 核对"
    _exec_hist "unattended" "fail" "有效值未开启 periodic=$_EXEC_UU_PERIODIC locks=$_EXEC_UU_LOCKS，$_uu_restore_note"
    return 1
  fi
  if ! systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1; then
    _EXEC_STEP_FAIL_CLASS="partial"
    _exec_detail "自动安全更新配置已写且有效值已验证，但启用 apt-daily/apt-daily-upgrade 定时器失败，不会按时跑；手动 systemctl enable --now apt-daily.timer apt-daily-upgrade.timer"
    _exec_hist "unattended" "fail" "timer enable 失败（配置已验证）"
    return 1
  fi
  if _exec_unattended_timers_active; then
    _EXEC_STEP_STATE="success_verified"
    _exec_detail "自动安全更新已开启：每天检查并安装安全补丁（沿用现有软件源策略），不自动重启、不删旧内核；后台偶尔短暂占用软件包管理属正常；两个自动更新定时器都已验证运行中且开机自启"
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
  for f in "$1" "$1"/*; do
    if [ -L "$f" ]; then
      echo "拒绝：$f 是软链接，密钥目录内部不允许软链接，密码登录保持原样。" >&2
      return 1
    fi
  done
  return 0
}

# 已有公钥前置门：关密码前先确认私钥在手，避免关了密码才发现
# 私钥没下载、SFTP 也进不去。只加确认，不增加验证次数：
# 确认后仍走关密码后只验一次最终状态。回车=跳过（安全项白粗），
# 输 1 才表示私钥在手继续。服务器上有临时私钥时指路先下载。
# 返回 0=继续关密码；2=不继续（_EXEC_STEP_DETAIL 已写明）。
_exec_existing_key_gate() {
  local _ans _home_sys _d _f _priv="" _logical="" _port
  _exec_temp_key_notice
  _home_sys=$(sysroot_path "$(_exec_target_home)")
  for _d in "$_home_sys"/vpsdazi-key-*; do
    if [ ! -d "$_d" ] || [ -L "$_d" ]; then continue; fi
    for _f in "$_d"/*; do
      if [ ! -f "$_f" ] || [ -L "$_f" ]; then continue; fi
      case "$_f" in *.pub|*/说明.txt) continue ;; esac
      _priv="$_f"; _logical="$(_exec_target_home)/$(basename "$_d")/$(basename "$_f")"; break 2
    done
  done
  _exec_print_dim "关密码前先确认：这把公钥对应的私钥，你现在手里有吗？没有就先下载或生成，关了密码再找就来不及了。" 2
  echo ""
  _exec_print_option 1 "私钥在我手里，继续（先关密码，再只验一次新连接）——输 1 继续"
  _exec_print_option 2 "没有或不确定，先下载私钥或生成新密钥"
  _exec_print_option 3 "跳过这步，不设置（回车选它）" recommended
  echo ""
  while true; do
    _exec_prompt '  请选择 [1-3]（回车选 3，跳过）：'
    if ! _exec_is_tty || ! _exec_read_line; then
      _EXEC_STEP_STATE="skipped"
      _exec_detail "未确认私钥在手，已跳过，密码登录保持原样，没有关闭"
      return 2
    fi
    _ans="$_EXEC_READ_ANS"
    case "$_ans" in
      1) return 0 ;;
      ''|3)
        _EXEC_STEP_STATE="skipped"
        _exec_detail "你选择跳过这步，密码登录保持原样，没有关闭"
        return 2 ;;
      2)
        if [ -n "$_priv" ]; then
          _exec_print_notice "检测到服务器上还有没下载的临时私钥：$_logical。先把它下载到自己电脑，下载好再继续。" 2
          _port=$(_exec_ssh_ports_known); _port=${_port%%,*}
          if [[ "$_port" =~ ^[0-9]+$ ]] && _exec_key_device_guide "$(_exec_target_user)" "$_logical" "$_port"; then
            _exec_prompt '  私钥已下载保存好请输入 1（回车=还没下载，不关密码）：'
            IFS= read -r _ans || _ans=""
            if [ "$_ans" = "1" ]; then return 0; fi
          fi
          _EXEC_STEP_STATE="partial"
          _exec_detail "私钥还没确认下载保存，密码登录保持原样，没有关闭（临时私钥在 ${_logical%/*}，下载好后重跑这步）"
          return 2
        fi
        # 服务器上没有可下载的临时私钥：不跳过、不让用户重跑找
        # 不存在的入口，直接回生成/粘贴菜单（返回 3 由调用方处理）。
        _exec_print_notice "服务器上没有可下载的临时私钥。下面改走生成新密钥（下载私钥到自己电脑）或粘贴已有公钥，密码登录暂时保持原样。" 2
        return 3 ;;
      *) echo "没看懂「$_ans」：输 1 继续、2 先下载、回车跳过。" ;;
    esac
  done
}

# 第 6 步「SSH 密钥登录」：默认 [1] 设置，跳过最后。
# 只验证一次且验最终状态：先关密码/键盘交互（备份+安全网先行），
# 再用私钥新开一个连接验证；失败原窗口立即恢复或安全网自动恢复。
# 生成/复用/粘贴/当前已密钥会话四条路径统一走这一次验证。
step_ssh_key_optional() { # [no-verify]：私钥不在手递归时跳过 verify 项
  local choice key_dir pub port ans
  local _ak _akn=0 _skip_verify="${1:-}" _has_verify=0
  _EXEC_FP_SHOWN=""
  _ak=$(_exec_authorized_keys)
  # 只数可正常登录的公钥：受限行（如云厂商网页 SSH 的 command=
  # 行）不能登录，不推荐「验证已有」，无可用钥走生成路径。
  _akn=$(_exec_ak_file_count_usable "$_ak")
  _exec_print_dim "换成密钥登录更安全：一把钥匙文件代替密码，可降低被猜密码的风险。流程：先准备好私钥，再关密码，最后只验一次新连接；不要关当前窗口，带 10 分钟安全网，失败可恢复。" 2
  echo ""
  _exec_print_dim "不懂或没准备好，可以选最后一项「跳过这步，不设置」先学，后面防火墙和防爆破两步还会守着。" 2
  echo ""
  if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
    _exec_print_dim "密码登录已经关闭，这一步只是重新验证/补一把密钥，不会再关一次密码。" 2
    echo ""
  fi
  # 当前会话已是密钥登录：仍须简化重连验证（防云厂商临时密钥）
  if [ "${_akn:-0}" -gt 0 ] && [ "$(_exec_ssh_session_auth)" = "publickey" ] \
     && [ "${_EXEC_FORCE_RECONFIG:-}" != "yes" ]; then
    if _exec_step6_target_ok; then
      _EXEC_STEP_STATE="already_ok"
      _exec_detail "当前会话已是密钥登录、密码与键盘交互已关闭、公钥登录开启，已符合，保持现状"
      return 0
    fi
    if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
      _EXEC_STEP_STATE="unknown"
      _exec_detail "当前会话是密钥登录、密码检测为已关闭，但检查没通过：$_EXEC_TARGET_REASON。不当已符合，先核对这一项再决定。"
      return 2
    fi
    _exec_print_notice "检测到当前会话是密钥登录。注意：这把密钥可能是云厂商的临时密钥，关密码后会只验一次新连接，登不上可立即恢复或等安全网自动恢复。" 2
    echo ""
    _exec_existing_key_gate; local _gate_rc=$?
    if [ "$_gate_rc" -eq 0 ]; then
      step_ssh_password_off
      local _rc_auth=$?
      if [ "$_rc_auth" -ne 0 ]; then
        _exec_detail "关密码这步没完成（取消，或关过但验证未过已恢复），密码登录保持原样。${_EXEC_STEP_DETAIL}"
      fi
      return "$_rc_auth"
    elif [ "$_gate_rc" -ne 3 ]; then
      return 2
    fi
    # _gate_rc=3：私钥不在手且无临时私钥可下载，落到下面
    # 生成/粘贴菜单，不跳过、不让用户重跑找不存在的入口；
    # verify 项已确认走不通，菜单不再出现它（防选回 verify 循环）。
    _skip_verify="no-verify"
  fi
  local _key_action="" _key_max=3
  if [ "${_akn:-0}" -gt 0 ] && [ "$_skip_verify" != "no-verify" ]; then
    _has_verify=1
    # 已有公钥时 [1] 验证已有，绝不默认再生成一把塞进
    # authorized_keys（多一把没人管的钥匙是风险不是方便）。
    _key_max=4
    _exec_print_dim "这台机器上已经有 $_akn 把可用公钥。用已有密钥不生成新的：先确认私钥在你手里，再关密码，最后只验一次新连接。" 2
    echo ""
    _exec_print_option 1 "用已有密钥登录，关闭密码（关后只验一次新连接）（推荐，回车选它）" recommended
    _exec_print_option 2 "生成新密钥：搭子生成好，你把私钥下载到自己电脑，以后用它登录"
    _exec_print_option 3 "粘贴你已有的公钥：私钥只在你自己电脑上，不经过服务器"
    _exec_print_option 4 "跳过这步，不设置"
  else
    _exec_print_option 1 "生成新密钥：搭子生成好，你把私钥下载到自己电脑，以后用它登录（推荐，回车选它）" recommended
    _exec_print_option 2 "粘贴你已有的公钥：私钥只在你自己电脑上，不经过服务器"
    _exec_print_option 3 "跳过这步，不设置"
  fi
  echo ""
  while true; do
    _exec_prompt "$(printf '请选择 [1-%s]（回车默认 1）：' "$_key_max")"
    if ! _exec_is_tty || ! _exec_read_line; then
      _EXEC_STEP_STATE="skipped"
      _exec_detail "已取消，密码登录保持原样，没有关闭"
      return 2
    fi
    choice="$_EXEC_READ_ANS"
    case "${choice:-1}" in
      1) if [ "$_has_verify" = "1" ]; then _key_action="verify"; else _key_action="generate"; fi; break ;;
      2) if [ "$_has_verify" = "1" ]; then _key_action="generate"; else _key_action="paste"; fi; break ;;
      3) if [ "$_has_verify" = "1" ]; then _key_action="paste"; else _key_action="skip"; fi; break ;;
      4) [ "$_has_verify" = "1" ] && { _key_action="skip"; break; }
         echo "没看懂「$choice」：回车选推荐项，或输入上面选项的数字。" ;;
      *) echo "没看懂「$choice」：回车选推荐项，或输入上面选项的数字。" ;;
    esac
  done
  case "$_key_action" in
    skip)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "你选择跳过这步，密码登录保持原样，没有关闭"
      return 2
      ;;
    paste)
      step_ssh_pubkey no-verify; local rc=$?
      if [ "$rc" -ne 0 ]; then
        _EXEC_STEP_STATE="skipped"
        _exec_detail "公钥未添加成功，密码登录保持原样，没有关闭"
        return 2
      fi
      ;;
    verify)
      _exec_print_dim "已有公钥在机器上。下一步关密码后，只验一次新连接：用你保存的私钥新开连接，能登录就正式保留。" 2
      _exec_existing_key_gate; local _gate_rc2=$?
      if [ "$_gate_rc2" -eq 3 ]; then
        # 私钥不在手：回菜单改选生成/粘贴，不跳过。
        local _saved_force="${_EXEC_FORCE_RECONFIG:-}"
        _EXEC_FORCE_RECONFIG="yes"
        step_ssh_key_optional no-verify; local _re_rc=$?
        _EXEC_FORCE_RECONFIG="$_saved_force"
        return "$_re_rc"
      elif [ "$_gate_rc2" -ne 0 ]; then
        return 2
      fi
      ;;
    generate)
      local _kdate _khome _kuser _kdir_logical _khome_sys _kname
      _kdate=$(TZ=Asia/Shanghai date '+%Y%m%d')
      _kuser=$(_exec_target_user); _khome=$(_exec_target_home)
      _khome_sys=$(sysroot_path "$_khome")
      # 家目录/.ssh 是软链接时连密钥都不生成：私钥会落到链接目标
      _exec_ak_write_path_safe || { _EXEC_STEP_STATE="blocked"; _exec_detail "authorized_keys 写入路径有软链接，已拒绝生成/写入密钥，密码登录保持原样"; return 2; }
      if ! _exec_home_strictmodes_ok; then _exec_home_strictmodes_blocked; return 2; fi
      mkdir -p "$_khome_sys" 2>/dev/null || { _exec_detail "家目录 $_khome 不存在或建不了，密码登录保持原样"; return 1; }
      _exec_temp_key_notice
      # 随机后缀新目录、永不复用旧目录：旧目录可能被预置软链接或
      # 残留旧私钥，复用等于把新私钥写进别人能猜到的路径。
      key_dir=$(mktemp -d "$_khome_sys/vpsdazi-key-$_kdate-XXXXXX") || { _exec_detail "建密钥目录失败，密码登录保持原样"; return 1; }
      _kdir_logical="$_khome/$(basename "$key_dir")"
      _kname="$(basename "$key_dir")-ed25519"
      chmod 700 "$key_dir" 2>/dev/null || { _exec_detail "密钥目录权限设置失败，密码登录保持原样"; return 1; }
      _exec_key_dir_refuse_symlinks "$key_dir" || { _exec_detail "密钥目录内部有软链接，拒绝使用，密码登录保持原样"; return 1; }
      if ! ssh-keygen -t ed25519 -f "$key_dir/$_kname" -N '' -C "vpsdazi-$_kname" >/dev/null 2>&1; then
        _exec_detail "生成密钥失败，密码登录保持原样"
        return 1
      fi
      _exec_key_dir_refuse_symlinks "$key_dir" || { _exec_detail "生成的密钥文件是软链接，拒绝使用，密码登录保持原样"; return 1; }
      chmod 600 "$key_dir/$_kname" "$key_dir/$_kname.pub" 2>/dev/null || { _exec_detail "私钥权限设置失败，密码登录保持原样"; return 1; }
      [ ! -L "$key_dir/说明.txt" ] || { _exec_detail "密钥说明路径是软链接，拒绝写入，密码登录保持原样"; return 1; }
      printf '%s\n' "下载哪个文件：$_kname（无扩展名）是私钥，下载它、以后用它登录；$_kname.pub 是公钥，不用下载；本说明可下可不下。验证新连接能登录后，程序会自动删除服务器上这份临时副本。私钥不要发给任何人，不要上传公开链接。" > "$key_dir/说明.txt" || { _exec_detail "写密钥说明失败，密码登录保持原样"; return 1; }
      chmod 600 "$key_dir/说明.txt" 2>/dev/null || { _exec_detail "密钥说明权限设置失败，密码登录保持原样"; return 1; }
      # 属主必须是目标用户（普通用户要能 scp 下来），设完回读核验
      _exec_key_dir_refuse_symlinks "$key_dir" || { _exec_detail "密钥目录内部有软链接，拒绝改属主，密码登录保持原样"; return 1; }
      case "$_kuser" in
        root|unknown|'') ;;
        # 逐个文件 chown -h（不跟随软链接），不用 -R 递归
        *) chown -h "$_kuser" "$key_dir" "$key_dir/$_kname" "$key_dir/$_kname.pub" "$key_dir/说明.txt" 2>/dev/null || { _exec_detail "密钥目录属主设置失败（应为 $_kuser），密码登录保持原样"; return 1; } ;;
      esac
      if [ "$(stat -c %a "$key_dir" 2>/dev/null)" != "700" ] \
         || [ "$(stat -c %a "$key_dir/$_kname" 2>/dev/null)" != "600" ] \
         || { [ "$_kuser" != "root" ] && [ "$_kuser" != "unknown" ] && [ "$(stat -c %U "$key_dir/$_kname" 2>/dev/null)" != "$_kuser" ]; }; then
        _exec_detail "密钥目录属主/权限回读核验失败（目录应 700、私钥应 600 且属主 $_kuser），密码登录保持原样"
        return 1
      fi
      pub=$(cat "$key_dir/$_kname.pub" 2>/dev/null) || pub=""
      if ! _exec_pubkey_line_valid "$pub"; then
        _exec_detail "生成的公钥不合法，密码登录保持原样"
        return 1
      fi
      local f
      _exec_ak_write_path_safe || { _exec_detail "authorized_keys 写入路径有软链接，已拒绝写入，密码登录保持原样"; return 1; }
      f=$(_exec_authorized_keys); mkdir -p "$(dirname "$f")" 2>/dev/null; chmod 700 "$(dirname "$f")" 2>/dev/null
      _exec_ak_append_key "$f" "$pub"; local _ak_rc2=$?
      if [ "$_ak_rc2" -ne 0 ] && [ "$_ak_rc2" -ne 3 ]; then
        if [ "${_EXEC_AK_APPEND_STAGE:-}" = "verify" ]; then
          _EXEC_STEP_STATE="unknown"
          _exec_detail "生成公钥写入后回读计数对不上（应为旧可用数+1），无法确认旧公钥完整保留；密码登录保持原样，不要关密码，先手动核对 authorized_keys"
        else
          _exec_detail "读取/写入 authorized_keys 失败，旧公钥未被覆盖，密码登录保持原样"
        fi
        return 1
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
      # Keep one verified key fingerprint and endpoint for all subsequent checks.
      _EXEC_KEY_EXPECT_FP=$(ssh-keygen -lf "$key_dir/$_kname.pub" 2>/dev/null | awk 'NR==1 {print $2}')
      if [[ ! "$_EXEC_KEY_EXPECT_FP" =~ ^SHA256: ]]; then
        _EXEC_STEP_STATE=unknown; _exec_detail '无法确认生成密钥的指纹，保留原认证方式。'; return 2
      fi
      port=$(_exec_ssh_ports_known); port=${port%%,*}
      if [[ ! "$port" =~ ^[0-9]+$ ]]; then _EXEC_STEP_STATE=blocked; _exec_detail 'SSH 端口无法确认，原登录方式保留。'; return 2; fi
      if ! _exec_key_device_guide "$_kuser" "$_kdir_logical/$_kname" "$port"; then
        _EXEC_STEP_STATE=partial; _exec_detail "已生成密钥但未下载，原登录方式保留；临时文件：$_kdir_logical"; _EXEC_KEY_EXPECT_FP=""; _EXEC_KEY_NAME=""; return 2
      fi
      _exec_print_notice "先把私钥下载到你自己电脑并保存好。下一步关密码后只验一次新连接；验证成功后，程序会自动删除服务器上的临时私钥。" 2
      _exec_prompt '  私钥已下载保存好请输入 1（回车=还没下载，不关密码）：'
      IFS= read -r ans || ans=""
      if [ "$ans" != "1" ]; then
        _EXEC_STEP_STATE="partial"
        _exec_detail "私钥还没确认下载保存，密码登录保持原样，没有关闭（临时私钥保留在 $_kdir_logical，下载好后重跑这步）"
        return 2
      fi
      _EXEC_TEMP_KEY_DIR="$key_dir"; _EXEC_TEMP_KEY_LOGICAL="$_kdir_logical"
      ;;
    *)
      _EXEC_STEP_STATE="skipped"
      _exec_detail "已取消，密码登录保持原样"
      return 2
      ;;
  esac
  if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ] && _exec_step6_target_ok; then
    # 密码本来已关：本次新密钥仍须验一次新连接，不假装已验证
    echo "密码登录本来就已经关闭，不重复关。下面只验一次新连接，确认这把密钥能登录。"
    _exec_ssh_snapshot_peers "$(_exec_ssh_ports_known)"
    _exec_ssh_login_guide "$(_exec_ssh_ports_known)" key
    _exec_prompt '  新连接用这把密钥登录成功请输入 1（回车=未验证）：'
    IFS= read -r ans || ans=""
    if { [ "$ans" = "1" ] || [ "$ans" = "verified" ]; } \
       && [ "$(_exec_ssh_second_conn_evidence "$(_exec_ssh_ports_known)" publickey "$(_exec_target_user)")" = "yes" ]; then
      _EXEC_SSH_SECOND_CONN="yes"
      _EXEC_STEP_STATE="success_verified"
      _exec_detail "密码本来已关，本次新密钥新连接验证成功"
      local rc2=0
    else
      _EXEC_STEP_STATE="unknown"
      _exec_detail "密码本来已关，但本次新密钥未验证通过，不要删旧登录方式；临时私钥保留"
      local rc2=2
    fi
  else
    step_ssh_password_off
    local rc2=$?
  fi
  if [ "$rc2" -eq 0 ] && [ "${_EXEC_SSH_SECOND_CONN:-}" = "yes" ] && [ -n "${_EXEC_TEMP_KEY_DIR:-}" ]; then
    if rm -rf "$_EXEC_TEMP_KEY_DIR" && [ ! -e "$_EXEC_TEMP_KEY_DIR" ]; then
      _exec_print_success "新连接验证成功，服务器临时私钥已自动删除（$_EXEC_TEMP_KEY_LOGICAL）。" 2
    else
      _exec_print_danger "删除服务器临时私钥失败：目录可能还在 $_EXEC_TEMP_KEY_LOGICAL；请确认私钥已保存后手动清理。" 2
    fi
    _EXEC_TEMP_KEY_DIR=""; _EXEC_TEMP_KEY_LOGICAL=""
  elif [ -n "${_EXEC_TEMP_KEY_DIR:-}" ]; then
    _exec_print_notice "服务器临时私钥保留在 $_EXEC_TEMP_KEY_LOGICAL（验证未通过不删，确认能登录后再清理）。" 2
    _EXEC_TEMP_KEY_DIR=""; _EXEC_TEMP_KEY_LOGICAL=""
  fi
  if [ "$rc2" -ne 0 ]; then
    _exec_detail "关密码这步没完成（取消，或关过但验证未过已恢复），密码登录保持原样。${_EXEC_STEP_DETAIL}"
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
  echo "      网络加速（BBR）和流量整形；Swap 由 tcpfit 自己检测，小内存没 Swap 时结尾会问建多大（回车=默认大小，0=不建，以它提示为准），搭子不预建。"
  echo "      新机推荐一键调优；带宽不清楚时按工具当前提示选择自动检测，用途按实际使用场景选择。"
  echo "      测速流量按实测带宽走：填的带宽和实际差很多时，实际消耗可能远超按填写值估算，流量计费先想清楚；装 iperf3 时可能有一段无输出等待，不要关窗口。"
  echo "  [2] 基础调优（约 1-2 分钟）：开网络加速（BBR）+ 基础网络参数，不建 Swap；"
  echo "      会自动探测带宽并做短测速（耗流量）。已有业务选这个；问用途和带宽时回车=自动探测。"
  echo "  [0] 退出 tcpfit 菜单，回到一条龙。一键调优跑完会自动退出回到一条龙；基础调优跑完按提示回菜单，再输 0 退出；"
  echo "      菜单里直接回车默认是一键调优，不要用回车退出。"
  if _exec_is_business; then
    echo "  建议：已有业务模式选 [2] 基础调优更稳妥；一键调优会测速耗流量、改动更多。"
  else
    echo "  建议：新机模式选 [1] 一键调优，按机器情况自动配 Swap 和 BBR。"
  fi
  echo "  说明：tcpfit 会改网络参数、保留命令，并可能安装开机服务；测速会耗流量，流量计费的机器慎选一键。确认进入后，跑完搭子会顺带提高同时打开文件数上限，并独立复检 Swap/BBR，缺了会问你要不要兜底补上。"
  if _exec_is_tty; then
    local _guide_ans=""
    while true; do
      _exec_print_option 1 "进入 tcpfit 菜单（推荐，回车选它）" recommended
      _exec_print_option 2 "不运行，保持现状"
      _exec_prompt '  请选择 [1-2]（回车默认 1）：'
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
  # Swap 交回 tcpfit 官方脚本自己检测/询问/建立，搭子不预建、不替用户选大小。
  # 测速服务守护：记录原状态，跑后只停本次新启的（静默处理，
  # 不在界面加额外文案；只有停不掉的残留才用通用说法提醒）
  local _guard_begin_rc=0
  if declare -F tool_iperf3_guard_begin >/dev/null 2>&1; then tool_iperf3_guard_begin; _guard_begin_rc=$?; fi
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
  local _iperf_note="" _guard_note="" _guard_bad=""
  # 引用计数接口：内层 tool_run 的 guard_end 只减计数不收尾，
  # 外层这里捕获最终结论进结果单；拿不到结论按无法确认降级。
  local _guard_rc=0
  if declare -F tool_iperf3_guard_end >/dev/null 2>&1; then
    # 不用 $(...) 捕获：子 shell 里减引用计数不回写主进程；重定向保状态
    # B9：必须捕获 guard 退出码，非零=清理/状态无法确认，不假成功；
    # 跑前状态无法确认时不自动停 iperf3（toolbox 口径），明说警告。
    local _guard_tmp; _guard_tmp=$(mktemp 2>/dev/null || echo "")
    if [ -n "$_guard_tmp" ]; then
      tool_iperf3_guard_end > "$_guard_tmp" 2>/dev/null; _guard_rc=$?
      _iperf_note=$(cat "$_guard_tmp" 2>/dev/null); rm -f "$_guard_tmp"
    else
      _iperf_note=$(tool_iperf3_guard_end); _guard_rc=$?
    fi
    [ -n "$_iperf_note" ] || _iperf_note="iperf3 测速服务：状态无法确认（守护检查无结论），不要当成 5201 未监听；手动 ss -nltp | grep 5201 复核。"
    if [ "$_guard_rc" -ne 0 ] || [ "$_guard_begin_rc" -ne 0 ]; then
      case "$_iperf_note" in
        *无法确认*|*仍在监听*) ;;
        *) _iperf_note="${_iperf_note} iperf3 测速服务清理状态无法确认（守护退出码 begin=$_guard_begin_rc end=$_guard_rc），未自动停止无法确认的 iperf3；手动 ss -nltp | grep 5201 复核。" ;;
      esac
    fi
  fi
  # iperf3 检查结论固定进结果单（报平安/原有/无法确认都不丢弃）；
  # 只有仍监听/无法确认才算待确认，平安句不拉低成功判定。
  _guard_note="$_iperf_note"
  case "$_iperf_note" in
    *仍在监听*|*无法确认*) _guard_bad=yes ;;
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
      if ! _exec_swap_target_ok; then _missing="Swap（现有 ${_swap_now:-0} MB，未确认大小合适且重启自动启用）"; fi
      # 内核不支持 BBR（available 无 bbr）：不问兜底，如实写保持现状
      local _bbr_unsupported=""
      if [ "$_cc_now" != "bbr" ] && [ "$(_d D_BBR_AVAILABLE unknown)" = "no" ]; then
        _bbr_unsupported="yes"
        _fb_note="；内核不支持 BBR（可用算法无 bbr），保持 $_cc_now 不换内核硬上"
      elif [ "$_cc_now" != "bbr" ]; then _missing="${_missing:+$_missing/}BBR"; fi
      if [ -n "$_missing" ] && _exec_is_tty; then
        while true; do
          echo "检测到还未启用 $_missing。"
          _exec_print_option 1 "由搭子按推荐兜底补上（推荐，回车选它）" recommended
          _exec_print_option 2 "不补，保持现状"
          _exec_prompt '  请选择 [1-2]（回车默认 1）：'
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
        # iperf3 守护未确认时降 unknown，不报保持现状了事。
        if [ -n "$_guard_bad" ]; then _EXEC_STEP_STATE="unknown"; else _EXEC_STEP_STATE="keep"; fi
        _exec_detail "tcpfit 已退出，未检测到调优改动（Swap/BBR/tcpfit 配置与进入前一致），保持现状，不算调优成功；同时打开文件数上限也未顺带修改${_guard_note:+；$_guard_note}"
        _exec_hist "tcpfit" "no-change" "进入菜单后退出，未检测到改动，保持现状"
        return 2
      fi
      local _nofile_rc=0
      _exec_nofile_apply || _nofile_rc=1
      local _swap_ok=no _bbr_ok=no
      if _exec_swap_target_ok; then _swap_ok=yes; fi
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
        if [ -n "$_guard_bad" ]; then _EXEC_STEP_STATE="unknown"; else _EXEC_STEP_STATE="skipped"; fi
        return 2
      fi
      if [ "$_swap_ok" = yes ] && [ "$_bbr_ok" = yes ] && [ -z "$_guard_bad" ]; then
        _EXEC_STEP_STATE="success_verified"
      elif [ "$_swap_ok" = yes ] && [ "$_bbr_ok" = yes ]; then
        _EXEC_STEP_STATE="unknown"
      elif [ -n "$_bbr_unsupported" ] && [ "$_swap_ok" = yes ] && [ -z "$_guard_bad" ]; then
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
      if [ -n "$_guard_bad" ]; then _EXEC_STEP_STATE="unknown"; else _EXEC_STEP_STATE="skipped"; fi
      _exec_detail "tcpfit 已跳过${_guard_note:+；$_guard_note}"
      return 2
      ;;
    *)
      # tcpfit 失败/中途退出：先独立复检，缺 Swap/BBR 问要不要兜底；
      # 兜底补上也只是部分完成（tcpfit 本身没跑完），不冒充成功。
      if command -v detect_collect >/dev/null 2>&1; then detect_collect; fi
      local _miss2="" _fb2_note=""
      if ! _exec_swap_target_ok; then _miss2="Swap"; fi
      if [ "$(_d D_BBR unknown)" != "bbr" ] && [ "$(_d D_BBR_AVAILABLE unknown)" != "no" ]; then _miss2="${_miss2:+$_miss2/}BBR"; fi
      echo "tcpfit 没有跑完（退出码 $rc）。复检：Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB / BBR $(_exec_accel_zh "$(_d D_BBR unknown)")。"
      if [ -n "$_miss2" ] && _exec_is_tty; then
        local _ans2=""
        while true; do
          _exec_print_option 1 "由搭子兜底补 $_miss2（推荐，回车选它）" recommended
          _exec_print_option 2 "不补，保持现状"
          _exec_prompt '  请选择 [1-2]（回车默认 1）：'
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
  _EXEC_LAST_STATE="skipped"
}

# 下一步建议：只写有证据、真要用户行动的事项（本次改了端口/
# 关了密码、系统标记待重启、这次跳过的步可补）；没有事项就不
# 打印这一段。不写泛提醒（尤其不泛提醒云安全组放行面板端口，
# 面板端口以业务实际为准，机器内无证据不猜）。
_EXEC_NEXT_SSH_NEW=""; _EXEC_NEXT_SSH_PORTS=""; _EXEC_NEXT_PASSWORD_OFF=""
_exec_next_steps_print() {
  local -a items=()
  if [ -n "${_EXEC_NEXT_SSH_NEW:-}" ]; then
    case ",${_EXEC_NEXT_SSH_PORTS:-}," in
      *",${_EXEC_NEXT_SSH_NEW},"*)
        if [ "${_EXEC_NEXT_SSH_PORTS:-}" = "$_EXEC_NEXT_SSH_NEW" ]; then
          items+=("下次登录用新端口 $_EXEC_NEXT_SSH_NEW（旧端口已关闭），命令见交接单登录命令一行")
        else
          items+=("下次登录可用新端口 $_EXEC_NEXT_SSH_NEW（已验证，当前双监听 ${_EXEC_NEXT_SSH_PORTS}）：$(_exec_ssh_login_example "$_EXEC_NEXT_SSH_NEW")。旧端口确认不用了再关，关前先确认新端口登录顺手")
        fi ;;
    esac
  fi
  if [ "${_EXEC_NEXT_PASSWORD_OFF:-}" = "yes" ]; then
    items+=("密码登录已关闭，私钥就是唯一钥匙：把私钥文件备份到自己电脑的安全位置，别只存一份、别发给任何人")
  fi
  if [ -e "$(sysroot_path /var/run/reboot-required)" ] || [ "$(_d D_REBOOT_REQUIRED unknown)" = "yes" ]; then
    items+=("系统标记待重启：选方便时间手动重启（不会自动重启），重启后先确认 SSH 能登录再做其他改动")
  fi
  local _skipped="" _i
  for _i in "${!_EXEC_RESULT_STATES[@]}"; do
    if [ "${_EXEC_RESULT_STATES[$_i]}" = "skipped" ]; then
      _skipped="${_skipped:+$_skipped、}${_EXEC_RESULTS[$_i]%%：*}"
    fi
  done
  [ -n "$_skipped" ] && items+=("这次跳过的步（$_skipped）想补时，重新运行一条龙走到该步再选即可，已完成的步不会重复改")
  [ "${#items[@]}" -gt 0 ] || return 0
  echo ""
  _exec_print_subhead "下一步" 2
  local _it
  for _it in "${items[@]}"; do
    _exec_print_dim "- $_it" 2
  done
  echo ""
}
# 验收结果单：逐项结果、结论、备份/日志位置，停住等回车
_exec_oneclick_finish() {
  local dir i needs_user=0 cannot_judge=0
  local n_ok=0 n_already=0 n_keep=0 n_partial=0 n_unknown=0 n_fail=0 n_unsupported=0 n_block=0
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  # 业务存活复检：与开始前记录比，异常/无法确认计入结论不假成功
  if [ "${_EXEC_BIZ_CAPTURED:-}" = "yes" ]; then
    _exec_biz_recheck
  fi
  dir=$(state_dir)
  # 先算计数/结论/待处理，再打印：结论+待处理+下一步置顶，明细后置。
  local _redo="" n_skip=0
  for i in "${!_EXEC_RESULT_STATES[@]}"; do
    case "${_EXEC_RESULT_STATES[$i]}" in
      success_verified) n_ok=$((n_ok + 1)) ;;
      already_ok) n_already=$((n_already + 1)) ;;
      keep) n_keep=$((n_keep + 1)) ;;
      skipped) n_skip=$((n_skip + 1)) ;;
      partial|failed_partial) n_partial=$((n_partial + 1)) ;;
      unknown) n_unknown=$((n_unknown + 1)) ;;
      failed_restored) n_fail=$((n_fail + 1)) ;;
      unsupported) n_unsupported=$((n_unsupported + 1)) ;;
      blocked) n_block=$((n_block + 1)) ;;
    esac
    case "$(_exec_result_disposition "${_EXEC_RESULT_KEYS[$i]}" "${_EXEC_RESULT_STATES[$i]}" "${_EXEC_RESULT_PLANNED[$i]:-}")" in
      needs_user) needs_user=$((needs_user + 1)); _redo="${_redo:+$_redo、}${_EXEC_RESULTS[$i]%%：*}" ;;
      cannot_judge) cannot_judge=$((cannot_judge + 1)); _redo="${_redo:+$_redo、}${_EXEC_RESULTS[$i]%%：*}" ;;
    esac
  done
  if [ "${_EXEC_BIZ_CAPTURED:-}" = "yes" ]; then
    case "${_EXEC_BIZ_VERDICT:-}" in
      bad) needs_user=$((needs_user + 1)); _EXEC_ANY_FAIL=1 ;;
      unknown) cannot_judge=$((cannot_judge + 1)); _EXEC_ANY_FAIL=1 ;;
    esac
  fi
  echo ""
  if declare -F ui_title >/dev/null; then ui_title "本次优化结果"; else echo "本次优化结果"; fi
  if [ "${_EXEC_DANGER_STOPPED:-0}" = 1 ] || [ "${_EXEC_SAFETY_NET_UNVERIFIED:-}" = yes ]; then
    _exec_print_danger '登录设置仍待确认。请保持当前窗口，不要重启，优先核对或恢复登录通道。' 2
  fi
  if [ "$cannot_judge" -gt 0 ]; then
    _exec_print_danger "结论：不能确认全部完成——有 ${cannot_judge} 项待确认，先按下面明细核对实际状态。" 2
  elif [ "$needs_user" -gt 0 ]; then
    _exec_print_notice "结论：基本完成，有 ${needs_user} 项需要你处理（见待处理）。" 2
  elif [ "$n_skip" -gt 0 ]; then
    _exec_print_success "结论：九步已走完；保持现状的步没有改动，跳过的 ${n_skip} 步不算完成。" 2
  else
    _exec_print_success "结论：九步已走完；保持现状的步没有改动。" 2
  fi
  local _stats=""
  [ "$n_ok" -gt 0 ] && _stats="${_stats:+$_stats · }成功 ${n_ok}"
  [ "$n_already" -gt 0 ] && _stats="${_stats:+$_stats · }已符合 ${n_already}"
  [ "$n_keep" -gt 0 ] && _stats="${_stats:+$_stats · }保持现状 ${n_keep}"
  [ "$n_skip" -gt 0 ] && _stats="${_stats:+$_stats · }跳过 ${n_skip}"
  [ "$n_partial" -gt 0 ] && _stats="${_stats:+$_stats · }部分完成 ${n_partial}"
  [ "$n_unknown" -gt 0 ] && _stats="${_stats:+$_stats · }待确认 ${n_unknown}"
  [ "$n_fail" -gt 0 ] && _stats="${_stats:+$_stats · }已恢复/失败 ${n_fail}"
  [ "$n_unsupported" -gt 0 ] && _stats="${_stats:+$_stats · }暂不支持 ${n_unsupported}"
  [ "$n_block" -gt 0 ] && _stats="${_stats:+$_stats · }为安全先停下 ${n_block}"
  _exec_print_dim "统计（共 ${#_EXEC_RESULT_STATES[@]} 项）：${_stats:-无}" 2
  if [ -n "$_redo" ]; then
    _exec_print_notice "待处理：$_redo。重新运行一条龙，走到该步选执行/重新配置即可；已符合的步回车保持，不会重复改。" 2
  fi
  _exec_temp_key_notice
  _exec_next_steps_print
  _exec_print_dim "当前 SSH 监听端口：$(_exec_val "$(_exec_ssh_ports_known)")。" 2
  [ -z "${_EXEC_LOGIN_HOST:-}" ] || _exec_print_dim "本次使用的连接地址：$_EXEC_LOGIN_HOST" 2
  [ -z "${_EXEC_KEY_NAME:-}" ] || _exec_print_dim "本地私钥建议文件名：$_EXEC_KEY_NAME" 2
  echo ''
  for i in "${!_EXEC_RESULTS[@]}"; do
    case "${_EXEC_RESULT_STATES[$i]:-}" in
      success_verified|already_ok) _exec_print_success "${_EXEC_RESULTS[$i]%%$'\n'*}" 2 ;;
      blocked|failed_restored|failed_partial) _exec_print_danger "${_EXEC_RESULTS[$i]%%$'\n'*}" 2 ;;
      unknown|partial) _exec_print_notice "${_EXEC_RESULTS[$i]%%$'\n'*}" 2 ;;
      *) _exec_print_dim "${_EXEC_RESULTS[$i]%%$'\n'*}" 2 ;;
    esac
    if [ -n "${_EXEC_RESULT_DETAILS[$i]:-}" ]; then
      _exec_print_dim "${_EXEC_RESULT_DETAILS[$i]}" 5
    fi
    echo ""
  done
  _exec_print_dim "性能现状：Swap $(_exec_val "$(_d D_SWAP_MB unknown)") MB / BBR $(_exec_accel_zh "$(_d D_BBR unknown)")" 2
  if [ "${_EXEC_BIZ_CAPTURED:-}" = "yes" ]; then
    case "${_EXEC_BIZ_VERDICT:-}" in
      bad) _exec_print_danger "业务存活复检：$_EXEC_BIZ_DETAIL" 2 ;;
      unknown) _exec_print_notice "业务存活复检：$_EXEC_BIZ_DETAIL" 2 ;;
      ok) _exec_print_success "业务存活复检：$_EXEC_BIZ_DETAIL" 2 ;;
      *) _exec_print_dim "业务存活复检：$_EXEC_BIZ_DETAIL" 2 ;;
    esac
    echo ""
  fi
  _exec_print_dim "说明：跳过的步不算完成；下次再开一条龙会逐项检查，已符合的回车保持现状。" 2
  if [ "${_EXEC_SAFETY_NET_UNVERIFIED:-}" = "yes" ]; then
    _exec_print_danger "警告：有安全网未验证存在/取消未确认，先确认 SSH 能登录、定时恢复状态正常，再关这个窗口。" 2
  fi
  if [ "$(_d D_NAT_STATE unknown)" = "present" ] || _exec_is_container; then
    _exec_print_line "NAT/容器提示：内部 SSH 端口和 UFW 不要乱改（可能与商家转发冲突）；需要对外端口去商家面板配端口转发。" 2
  fi
  _exec_print_line "完整记录：$dir/history.log" 2
  echo "  随时检查/回滚：运行 vpsdazi history，选 8「恢复本次优化配置」（看记录与备份恢复）"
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
  # 进度清理：九步全完成才清；有未完成项保留进度，下次续跑只重做未完成步
  if [ "${_EXEC_PROGRESS_ACTIVE:-}" = "yes" ] && declare -F oneclick_progress_clear >/dev/null 2>&1; then
    if [ "$(_exec_progress_next_step)" = "0" ]; then
      if oneclick_progress_clear; then
        _EXEC_PROGRESS_ACTIVE=""
      else
        echo "  警告：进度文件清除失败，下次进入会提示上次已全部完成并自动清理。"
      fi
    else
      echo "  还有未完成项，进度已保留：下次运行一条龙会提示续跑，已完成的步自动跳过。"
    fi
  fi
  # 交接单：结果单之后展示一屏机器档案并原子存文件；落盘失败置失败
  if ! _exec_handover_emit; then
    _EXEC_ANY_FAIL=1
    _exec_print_danger "结论补充：交接单落盘失败，本次不算全部完成；上面全文先截图保存，修好状态目录权限后重跑一条龙重新生成。" 2
  fi
  if _exec_is_tty; then
    _exec_prompt '  按回车结束：'
    local _pause=""
    IFS= read -r _pause || true
  fi
}

# 危险暂停统一出口：恢复未确认或危险步结果 unknown 后，后续危险步只跳过。
_EXEC_DANGER_STOPPED=0
_exec_maybe_danger_stop() { # key rc
  local key="$1" rc="$2"
  # 新顺序危险链（展示步号）：密钥关密码(6) -> 改端口(7) -> 防火墙(8) -> Fail2ban(9)；内部 slot 分别为 6/8/7/9。
  # 待确认只拦防火墙/改端口（真碰登录通道）；Fail2ban 只盯最终端口
  # 封爆破、不碰登录通道，端口已确定就能装，不再连带阻断（li 实测）。
  case "$key" in ssh-key-optional|ssh-port|ufw) ;; *) return 0 ;; esac
  if [ "$rc" -eq 1 ] && [ "${_EXEC_LAST_FAIL_CLASS:-}" = "unconfirmed" ]; then
    _EXEC_DANGER_STOPPED=1
    echo "恢复结果未确认：暂停后面的改端口/防火墙危险操作，先确认还能登录再重跑；Fail2ban 步仍进入，但有未结束恢复事务时它会自行阻断。"
    return 0
  fi
  if [ "${_EXEC_LAST_STATE:-}" = "unknown" ]; then
    _EXEC_DANGER_STOPPED=1
    echo "这一步状态待确认：暂停后面的改端口/防火墙危险操作，先核对实际状态再重跑；Fail2ban 步仍进入，但有未结束恢复事务时它会自行阻断。"
  fi
}

# 第 8 步自选端口：输入合法且未占用才进 step_ssh_port；
# EOF/空输入按跳过不改。n title key fn 当前端口
_exec_step8_custom_port() {
  local _n="$1" _title="$2" _key="$3" _fn="$4" _cur="$5" _port=""
  while true; do
    _exec_prompt '  输入自选端口号（1024-65535，改回标准端口输 22，回车=跳过这步）：'
    if ! _exec_is_tty || ! _exec_read_line; then
      _exec_skip_record "$_n" "$_title" "$_key" "已取消，SSH 端口不改，保持 $_cur"
      return 2
    fi
    _port="$_EXEC_READ_ANS"
    if [ -z "$_port" ]; then
      _exec_skip_record "$_n" "$_title" "$_key" "你选择跳过这步，SSH 端口不改，保持 $_cur"
      return 2
    fi
    if ! _exec_ssh_new_port_valid "$_port"; then
      echo "  「$_port」不是合法端口：要 1024-65535 的数字（改回标准端口可输 22）。重新输入，或回车跳过。"
      continue
    fi
    case ",$_cur," in
      *",$_port,"*) echo "  $_port 就是当前端口，不用改。换一个，或回车跳过。"; continue ;;
    esac
    case ",$(_d D_LISTENERS_TCP unknown)," in
      *",$_port,"*) echo "  端口 $_port 已被其他程序占用。换一个，或回车跳过。"; continue ;;
    esac
    break
  done
  _EXEC_SSH_NEW_PORT="$_port"; _EXEC_STEP_CONFIRMED="yes"
  _exec_run_step "$_title" "$_fn" "$_key" "optional"
  return $?
}

_run_oneclick_locked() {
  local n title key fn rc
  _EXEC_DANGER_STOPPED=0
  _EXEC_LOGIN_HOST=""; _EXEC_KEY_DEVICE=""; _EXEC_KEY_NAME=""; _EXEC_KEY_EXPECT_FP=""; _EXEC_LOGIN_EXTERNAL_PORT=""
  _EXEC_NEXT_SSH_NEW=""; _EXEC_NEXT_SSH_PORTS=""; _EXEC_NEXT_PASSWORD_OFF=""
  _EXEC_PUBLIC_HOST=""; _EXEC_FP_SHOWN=""; _EXEC_UFW_CUSTOM=""
  _EXEC_TEMP_KEY_DIR=""; _EXEC_TEMP_KEY_LOGICAL=""
  _EXEC_UPGRADE_COUNT=""; _EXEC_UPGRADE_SUMMARY=""; _EXEC_UPGRADE_NAMES=""; _EXEC_UPGRADE_REMAIN=""
  _EXEC_HOSTNAME_NOTE=""; _EXEC_HOSTNAME_CHANGED=""; _EXEC_JOURNAL_CLEAN_NOTE=""
  _EXEC_LAST_STATE=""; _EXEC_LAST_FAIL_CLASS=""; _EXEC_CHOICE=1
  _EXEC_APT_MERGED_CONFIRMED=""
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
  _EXEC_MODE_OVERRIDE=""; _EXEC_MODE_SWITCHED=""; _EXEC_RESUME_CANDIDATE=""; _EXEC_WEB_SSH_WARNED=""; _EXEC_CLOUD_SSH_CONFIRMED_PORT=""
  _EXEC_SNAPSHOT_DIR=""; _EXEC_SNAPSHOT_ID=""; _EXEC_SNAPSHOT_ERROR=""
  _EXEC_BIZ_CAPTURED=""; _EXEC_BIZ_LISTENERS=""; _EXEC_BIZ_SERVICES=""; _EXEC_BIZ_ENTRIES=""
  _EXEC_BIZ_VERDICT=""; _EXEC_BIZ_DETAIL=""
  _EXEC_RESUME=""; _EXEC_PROGRESS_ACTIVE=""; _EXEC_HANDOVER_PATH=""
  _EXEC_SSH_KEY_VERIFIED=""; _EXEC_APT_UPDATE_DEGRADED=""; _EXEC_APT_INSTALL_UNKNOWN=""
  local _resume_candidate="" _prog_rc=1
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  # 中断续跑检测：有效进度且有未完成步才提示；损坏已隔离备份不假装续跑
  if declare -F oneclick_progress_load >/dev/null 2>&1; then
    oneclick_progress_load; _prog_rc=$?
    if [ "$_prog_rc" -eq 3 ]; then
      _exec_print_notice "上次进度文件已损坏，坏文件已备份保留（${OC_PROG_CORRUPT_BACKUP:-备份失败}），不假装续跑，按全新一条龙走；已改好的步靠现状检测保持，不会重复改。" 2
      _exec_hist "oneclick" "progress-corrupt" "进度损坏已隔离：${OC_PROG_CORRUPT_BACKUP:-无}"
    elif [ "$_prog_rc" -eq 0 ]; then
      if [ "$(_exec_progress_next_step)" = "0" ]; then
        echo "  上次一条龙已全部完成（进度未清干净），已清理进度，按全新一条龙走。"
        oneclick_progress_clear
      else
        _resume_candidate="yes"; _EXEC_RESUME_CANDIDATE="yes"
        # 推荐模式沿用上次，方案页默认与上次一致（仍可按 s 切换）
        _EXEC_MODE_OVERRIDE="$OC_PROG_MODE"
      fi
    fi
  fi
  _exec_print_plan
  if ! exec_preflight; then
    echo "预检未通过：上面只是方案，没有执行任何修改。"
    return 1
  fi
  if ! _exec_plan_start; then
    return 2
  fi
  if [ -n "$_resume_candidate" ]; then
    if ! _exec_resume_prompt; then
      return 2
    fi
  fi
  if [ "${_EXEC_RESUME:-}" != "yes" ] && declare -F baseline_save >/dev/null 2>&1; then
    baseline_save pre >/dev/null 2>&1 || echo "警告：操作前基线保存失败，结果单不受影响。"
  fi
  if [ "${_EXEC_RESUME:-}" = yes ]; then
    _EXEC_MODE_OVERRIDE="$OC_PROG_MODE"
  elif _exec_is_business; then _EXEC_MODE_OVERRIDE=business
  else _EXEC_MODE_OVERRIDE=new; fi
  if ! _exec_safety_net_gate ""; then
    return 2
  fi
  # 改动前快照 + 业务记录 + 进度落盘（续跑沿用上次开始前的，不重拍）
  if [ "${_EXEC_RESUME:-}" = "yes" ]; then
    if [ "${OC_PROG_SNAPSHOT:-none}" != "none" ] \
       && [ -d "$(_exec_snapshot_root)/$OC_PROG_SNAPSHOT" ] \
       && _exec_snapshot_verify "$(_exec_snapshot_root)/$OC_PROG_SNAPSHOT" >/dev/null 2>&1; then
      _EXEC_SNAPSHOT_DIR="$(_exec_snapshot_root)/$OC_PROG_SNAPSHOT"
      _EXEC_SNAPSHOT_ID="$OC_PROG_SNAPSHOT"
      echo "  沿用上次优化前快照：$_EXEC_SNAPSHOT_DIR"
    else
      _EXEC_SNAPSHOT_ERROR="上次快照缺失或已损坏，续跑不重拍（现在拍的是中途状态）"
      _exec_print_notice "警告：$_EXEC_SNAPSHOT_ERROR；单步备份仍在 $(state_dir)/backups。" 2
    fi
    _EXEC_BIZ_LISTENERS="${OC_PROG_BIZ_LISTENERS:-unknown}"
    _EXEC_BIZ_SERVICES="${OC_PROG_BIZ_SERVICES:-}"
    _EXEC_BIZ_ENTRIES="${OC_PROG_BIZ_ENTRIES:-}"
    if [ "$_EXEC_BIZ_LISTENERS" != "unknown" ] || [ -n "$_EXEC_BIZ_SERVICES" ]; then
      _EXEC_BIZ_CAPTURED="yes"
    fi
    OC_PROG_MODE=$(_exec_is_business && echo business || echo new)
    _EXEC_PROGRESS_ACTIVE="yes"
    oneclick_progress_save || echo "  警告：进度落盘失败，中断后可能无法续跑。"
  else
    if _exec_snapshot_capture "oneclick"; then
      echo "  已拍优化前快照：$_EXEC_SNAPSHOT_DIR（vpsdazi history 选 8「恢复本次优化配置」可退回）"
    else
      _exec_print_notice "警告：优化前快照失败（${_EXEC_SNAPSHOT_ERROR}），没有整份回滚点；每步仍有单文件备份，继续执行。" 2
      _exec_hist "oneclick" "snapshot-failed" "$_EXEC_SNAPSHOT_ERROR"
    fi
    if _exec_is_business || [ "$(_d D_PROTECT_MODE unknown)" != "no" ]; then
      _exec_biz_capture
      echo "  已记录开始前业务状态（监听 ${_EXEC_BIZ_LISTENERS}，面板 ${_EXEC_BIZ_SERVICES:-无}），跑完自动复检存活。"
    fi
    if declare -F oneclick_progress_save >/dev/null 2>&1; then
      _oc_prog_reset
      OC_PROG_STARTED_AT="$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S')"
      OC_PROG_MODE=$(_exec_is_business && echo business || echo new)
      OC_PROG_SNAPSHOT="${_EXEC_SNAPSHOT_ID:-none}"
      if [ "${_EXEC_BIZ_CAPTURED:-}" = "yes" ]; then
        OC_PROG_BIZ_LISTENERS="$_EXEC_BIZ_LISTENERS"
        OC_PROG_BIZ_SERVICES="$_EXEC_BIZ_SERVICES"
        OC_PROG_BIZ_ENTRIES="$_EXEC_BIZ_ENTRIES"
      fi
      _EXEC_PROGRESS_ACTIVE="yes"
      oneclick_progress_save || echo "  警告：进度落盘失败，中断后可能无法续跑（状态目录权限问题）。"
    fi
  fi
  _EXEC_IN_ONECLICK="yes"
  for n in $(_exec_step_order); do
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
    # 续跑：上次已完成的步自动跳过，结果单标注续跑跳过与上次状态
    if [ "${_EXEC_RESUME:-}" = "yes" ] && _exec_progress_step_complete "$n" \
       && ! _exec_progress_step_still_valid "$n"; then
      _exec_print_notice "第 $(_exec_step_number "$n") 步上次记录与现在实际状态对不上（可能上次跳过未达目标、安全网已恢复或被外部改过），这步不跳过、重新处理。" 2
      _exec_hist "oneclick" "resume-stale" "第$(_exec_step_number "$n")步记录与实际不一致，续跑重做"
    fi
    if [ "${_EXEC_RESUME:-}" = "yes" ] && _exec_progress_step_complete "$n" \
       && _exec_progress_step_still_valid "$n"; then
      echo ""
      if declare -F ui_section >/dev/null; then ui_section "[$(_exec_step_number "$n")/9] $title"; else echo "[$(_exec_step_number "$n")/9] $title"; fi
      case "${OC_PROG_STEP_STATE[n]}" in
        skipped|unsupported)
          _EXEC_STEP_DETAIL="上次跳过且现在已达目标，本次不再问：上次状态 $(_exec_state_label "${OC_PROG_STEP_STATE[n]}")，不算上次已完成。原结果：${OC_PROG_STEP_DETAIL[n]:-无详情}"
          _exec_record_result "$title" "${OC_PROG_STEP_STATE[n]}" "$key" "apply" "$_EXEC_STEP_DETAIL"
          _exec_print_result "上次跳过" "$_EXEC_STEP_DETAIL" "${OC_PROG_STEP_STATE[n]}" ;;
        *)
          _EXEC_STEP_DETAIL="上次已完成，本次跳过：上次已完成（状态 $(_exec_state_label "${OC_PROG_STEP_STATE[n]}")），本次未重复执行。原结果：${OC_PROG_STEP_DETAIL[n]:-无详情}"
          _exec_record_result "$title" "${OC_PROG_STEP_STATE[n]}" "$key" "apply" "$_EXEC_STEP_DETAIL"
          _exec_print_result "上次已完成" "$_EXEC_STEP_DETAIL" "${OC_PROG_STEP_STATE[n]}" ;;
      esac
      _EXEC_LAST_STATE="${OC_PROG_STEP_STATE[n]}"
      continue
    fi
    # 危险链熔断：密钥/UFW/改端口任一待确认，后面危险步为安全先停下（仍进屏说明）
    if [ "$_EXEC_DANGER_STOPPED" -eq 1 ] && { [ "$n" -eq 7 ] || [ "$n" -eq 8 ]; }; then
      _exec_print_step_header "$n" "前面危险步状态待确认，这步先不做"
      _exec_blocked_record "$n" "$title" "$key" "前一步恢复/状态待确认，为安全先停下：先确认还能登录、核对实际状态，再重跑一条龙处理这步"
      _EXEC_ANY_FAIL=1
      _exec_progress_record "$n"
      continue
    fi
    case "$n" in
      1)
        _exec_check_base_packages >/dev/null 2>&1
        local _full_list
        _full_list=$(printf '%s、' "${_EXEC_OPTIONAL_PACKAGES[@]}"); _full_list="${_full_list%、}"
        if _exec_is_business && [ "$_EXEC_PKG_CHECK" = "ok" ] && [ "${#_EXEC_MISSING_PKGS[@]}" -eq 0 ] && [ "$(_d D_HOSTNAME_IN_HOSTS unknown)" != "no" ]; then
          # 已符合：[1] 保持现状不加跳过，想多装/更新可选下面
          _exec_choose "$n" "极简基础包（sudo/curl/wget/ca-certificates/ufw）已齐全，保持即可；全能包再多装常用工具（按 d 看清单）；详细输出写入日志，屏幕只显示结果" 1 \
            "保持现状" "只刷新软件源看看有没有更新" "极简包 + 整体升级" "全能包 + 整体升级（多装 vim/htop/git 等）"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "基础包齐全，保持现状"; rc=2 ;;
            2) _EXEC_PKG_MODE="lean"; _EXEC_APT_SKIP_UPGRADE="yes" ;;
            3) _EXEC_PKG_MODE="lean" ;;
            4) _EXEC_PKG_MODE="full" ;;
          esac
        elif _exec_is_business; then
          _exec_choose "$n" "已有业务模式：默认只补极简包缺失（sudo/curl/wget/ca-certificates/ufw 五件），不整体升级更稳，升级选项保留可选；全能包再多装常用工具（按 d 看清单）；详细输出写入日志，屏幕只显示结果" 4 \
            "只补极简包缺失，不整体升级" "极简包 + 整体升级" "全能包 + 整体升级（多装 vim/htop/git 等）" "跳过这步，不设置"
          case "$_EXEC_CHOICE" in
            1) _EXEC_PKG_MODE="lean"; _EXEC_APT_SKIP_UPGRADE="yes" ;;
            2) _EXEC_PKG_MODE="lean" ;;
            3) _EXEC_PKG_MODE="full" ;;
            4) _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，软件源和组件不改"; rc=2 ;;
          esac
        else
          _exec_choose "$n" "新机模式：先更新再装东西更稳；极简包只有 sudo/curl/wget/ca-certificates/ufw 五件必需，全能包再多装常用工具（按 d 看清单）；详细输出写入日志，屏幕只显示结果" 4 \
            "极简包 + 整体升级" "全能包 + 整体升级（多装 vim/htop/git 等）" "只补极简包缺失，不整体升级" "跳过这步，不设置"
          case "$_EXEC_CHOICE" in
            1) _EXEC_PKG_MODE="lean" ;;
            2) _EXEC_PKG_MODE="full" ;;
            3) _EXEC_PKG_MODE="lean"; _EXEC_APT_SKIP_UPGRADE="yes" ;;
            4) _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，软件源和组件不改"; rc=2 ;;
          esac
        fi
        if [ "$rc" -ne 2 ]; then
          _EXEC_STEP_CONFIRMED="yes"
          _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        fi
        ;;
      2)
        if [ "$(_d D_TIMEZONE unknown)" = Asia/Shanghai ] && [ "$(_d D_TIMESYNC unknown)" = yes ]; then
          _exec_choose "$n" "已经是中国标准时间（上海时区）且同步正常，保持即可" 1 \
            "保持现状" "重新校正（再设一次并复检同步）"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "上海时区且时间已同步，保持现状" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$? ;;
          esac
        else
          _exec_choose "$n" "设为中国标准时间（Asia/Shanghai）并开启时间同步；已有业务也建议校正（注意定时任务时刻）" 2 \
            "设为上海时区并开启时间同步" "跳过这步，不设置"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
          else
            _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，时区和同步不改"; rc=2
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
          _exec_choose "$n" "上限已合理，保持即可；想复检可选重新核对" 1 \
            "保持现状" "重新核对（再查一遍上限）"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "日志上限 ${jcur} 已合理（按磁盘建议不超过 ${jrec}M），保持现状" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$? ;;
          esac
        else
          _exec_choose "$n" "默认设上限防撑爆盘；当前占用超限时单独问你是否清理，不默认删旧日志" 2 \
            "按磁盘大小设日志上限（超限时单独确认清理）" "跳过这步，不设置"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
          else
            _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，日志上限不改"; rc=2
          fi
        fi
        ;;
      4)
        if _exec_swap_target_ok && \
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
          _exec_choose "$n" "${_perf_ok_detail}${_EXEC_NOFILE_NOTE}。保持即可，想再调可选重新进入 tcpfit" 1 \
            "保持现状" "重新进入 tcpfit 调优（确认后顺带提高同时打开文件数上限）"
          case "$_EXEC_CHOICE" in
            1) _EXEC_PERF_CHOICE="none"; _exec_keep_record "$n" "$title" "$key" "${_perf_ok_detail}${_EXEC_NOFILE_NOTE}" ;;
            2) _EXEC_PERF_CHOICE="tcpfit"; _EXEC_STEP_CONFIRMED="yes"
               _exec_run_step "$title" "$fn" "$key" "optional"; rc=$? ;;
          esac
        elif _exec_is_business; then
          _exec_choose "$n" "已有业务也默认调优：进入 tcpfit 后选基础调优（开 BBR + 基础网络参数，不建 Swap），比一键调优改动小" 2 \
            "进入 tcpfit 调优（已有业务选基础调优）" "跳过这步，不设置"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_PERF_CHOICE="tcpfit"; _EXEC_STEP_CONFIRMED="yes"
            _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
          else
            _EXEC_PERF_CHOICE="none"; _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，不调优"; rc=2
          fi
        else
          _exec_choose "$n" "新机默认调优：进入 tcpfit 后选一键调优，内存有缓冲、网络更稳" 2 \
            "进入 tcpfit 调优（新机选一键调优）" "跳过这步，不设置"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_PERF_CHOICE="tcpfit"; _EXEC_STEP_CONFIRMED="yes"
            _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
          else
            _EXEC_PERF_CHOICE="none"; _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，不调优"; rc=2
          fi
        fi
        ;;
      5)
        if _exec_unattended_target_ok; then
          _exec_choose "$n" "已经开启且定时器在跑，保持即可" 1 \
            "保持现状" "核对并补齐设置（已齐全就不重写）"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "自动安全更新已经开启，保持现状（只装安全补丁、不自动重启）" ;;
            2) _EXEC_STEP_CONFIRMED="yes"
               _exec_run_step "$title" "$fn" "$key" "optional"; rc=$? ;;
          esac
        elif [ "$_EXEC_UU_PERIODIC" = "on" ]; then
          _exec_choose "$n" "自动安全更新已开启，但设置还没核对齐：核对并补齐（会改成不自动重启、不删旧内核，定时器没跑会启用）" 2 \
            "核对并补齐设置" "跳过这步，不设置"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
          else
            _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，自动安全更新保持已开启、设置未核对补齐"; rc=2
          fi
        else
          _exec_choose "$n" "默认开启：安全补丁不用惦记，不自动重启、不删旧内核" 2 \
            "开启自动安全更新" "跳过这步，不设置"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
          else
            _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，系统不会自动装安全补丁，记得定期手动更新"; rc=2
          fi
        fi
        ;;
      6)
        if _exec_step6_target_ok; then
          _exec_choose "$n" "已经是密钥登录、密码与键盘交互已关闭，安全性很好" 1 \
            "保持现状" "重新验证/配置密钥登录"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "已经是密钥登录、密码与键盘交互已关闭，保持现状" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "optional"; rc=$? ;;
          esac
        else
          [ "$(_d D_SSH_PASSWORD unknown)" = "no" ] && echo "  提醒：密码检测为已关闭，但检查没通过：$_EXEC_TARGET_REASON，这步不当已符合。"
          _exec_choose "$n" "换成密钥登录并关闭密码：先准备私钥，关密码后只验一次新连接，带安全网；不懂可选跳过先学" 2 \
            "设置密钥登录并关闭密码（关后只验一次新连接）" "跳过这步，不设置"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
          else
            _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，密码登录保持原样"; rc=2
          fi
        fi
        ;;
      7)
        if _exec_step7_target_ok; then
          _exec_choose "$n" "防火墙已开且 SSH 放行、默认策略、规则异常核对通过，保持即可；云安全组是最外层另一层" 1 \
            "保持现状" "重新核对放行清单"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "防火墙已启用且检查通过，保持原规则" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$? ;;
          esac
        elif [ "$(_d D_FW unknown)" = "ufw-active" ]; then
          _exec_print_step_header "$n" "UFW 已启用但检查没通过，进屏核对说明"
          case "$_EXEC_TARGET_REASON" in 严重警告*) _exec_print_danger "$_EXEC_TARGET_REASON。这步不当已符合，不要关当前窗口。" 2 ;; *) echo "  提醒：UFW 已启用但检查没通过：$_EXEC_TARGET_REASON，这步不当已符合，进屏核对说明。" ;; esac
          _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        elif _exec_ufw_block_reason >/dev/null && [ "${_EXEC_UFW_BLOCK_STATE:-}" = "unknown" ]; then
          _exec_print_step_header "$n" "防火墙状态证据不足，先核对说明，不给选项误导"
          # 证据不足：进 step_ufw 走拦截说明，不给选项误导
          _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        else
          local _extra_now _biz_now=no
          _extra_now=$(_exec_ufw_extra_listeners)
          _exec_ufw_block_reason >/dev/null 2>&1 || true
          if _exec_is_business || [ "$_extra_now" != "none" ] || { [ "${_EXEC_UFW_BLOCK_STATE:-}" = "blocked" ] && [ "${_EXEC_MODE_OVERRIDE:-}" != "new" ]; }; then _biz_now=yes; fi
          _exec_print_step_header "$n" '默认开启防火墙，放行 SSH 实际端口+80/443；已有规则保留不扩大'
          _exec_ufw_prompt_choice "$(_d D_SSH_PORTS unknown)" "$_extra_now" "$_biz_now"
          if [ "$_EXEC_UFW_CHOICE" = "skip" ]; then
            _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，UFW 不启用、保持现状（云安全组那层照常管端口）"; rc=2
          else
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
          fi
        fi
        ;;
      8)
        local _guard_note="" _cur_ports _pick_port=""
        _cur_ports=$(_exec_ssh_ports_known)
        if [ "$(_d D_FW unknown)" = "ufw-active" ] && [ "$(_d D_FAIL2BAN unknown)" = active ]; then
          _guard_note="防火墙和防爆破都在守"
        elif [ "$(_d D_FW unknown)" = "ufw-active" ]; then
          _guard_note="防火墙在守；防爆破还没装，第 9 步可装"
        elif [ "$(_d D_FAIL2BAN unknown)" = active ]; then
          _guard_note="防爆破在守；防火墙还没开，下一步（第 8 步）可开"
        else
          _guard_note="防火墙和防爆破都还没开，后续第 8、9 步会提供保护"
        fi
        if [ -z "$_cur_ports" ]; then
          _exec_print_step_header "$n" "SSH 实际端口无法确认，不知道旧入口就不改"
          _exec_blocked_record "$n" "$title" "$key" "SSH 实际端口没核对清楚，为安全先停下：先确认实际监听端口，再重跑一条龙处理这步"
          _EXEC_ANY_FAIL=1; rc=2
        elif case ",$_cur_ports," in *,22,*) false ;; *) true ;; esac; then
          # 已是非 22 端口 = 已符合：[1] 保持现状不重复改，不加跳过
          _pick_port=$(_exec_pick_ssh_port) || _pick_port=""
          if [ -n "$_pick_port" ]; then
            _exec_choose "$n" "已是非 22 端口 $_cur_ports，已经改好，保持即可；$_guard_note" 1 \
              "保持现状（已是非 22 端口，不重复改）" "改到随机高位端口 $_pick_port" "自选端口（下一步输入端口号）"
          else
            _exec_choose "$n" "已是非 22 端口 $_cur_ports，已经改好，保持即可；$_guard_note" 1 \
              "保持现状（已是非 22 端口，不重复改）" "自选端口（下一步输入端口号）"
          fi
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "SSH 已是非 22 端口 $_cur_ports，保持现状不重复改"; rc=2 ;;
            2)
              if [ -n "$_pick_port" ]; then
                _EXEC_SSH_NEW_PORT="$_pick_port"; _EXEC_STEP_CONFIRMED="yes"
                _exec_run_step "$title" "$fn" "$key" "optional"; rc=$?
              else
                _exec_step8_custom_port "$n" "$title" "$key" "$fn" "$_cur_ports"; rc=$?
              fi ;;
            3) _exec_step8_custom_port "$n" "$title" "$key" "$fn" "$_cur_ports"; rc=$? ;;
          esac
        else
          _pick_port=$(_exec_pick_ssh_port) || _pick_port=""
          if [ -n "$_pick_port" ]; then
            _exec_choose "$n" "默认改到随机高位端口减少扫描骚扰，改了要记好新端口、云安全组也要放行；新端口验证成功后自动关闭旧 22；$_guard_note" 3 \
              "改到随机高位端口 $_pick_port" "自选端口（下一步输入端口号，如 2718）" "跳过这步，不设置"
            case "$_EXEC_CHOICE" in
              1) _EXEC_SSH_NEW_PORT="$_pick_port"; _EXEC_STEP_CONFIRMED="yes"
                 _exec_run_step "$title" "$fn" "$key" "optional"; rc=$? ;;
              2) _exec_step8_custom_port "$n" "$title" "$key" "$fn" "$_cur_ports"; rc=$? ;;
              3) _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，SSH 端口不改，保持 $_cur_ports"; rc=2 ;;
            esac
          else
            _exec_choose "$n" "随机端口生成失败，可自选端口；改了要记好新端口、云安全组也要放行；$_guard_note" 2 \
              "自选端口（下一步输入端口号，如 2718）" "跳过这步，不设置"
            case "$_EXEC_CHOICE" in
              1) _exec_step8_custom_port "$n" "$title" "$key" "$fn" "$_cur_ports"; rc=$? ;;
              2) _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，SSH 端口不改，保持 $_cur_ports"; rc=2 ;;
            esac
          fi
        fi
        ;;
      9)
        if _exec_step9_target_ok; then
          _exec_choose "$n" "已在运行且 防爆破正在保护当前 SSH 端口，保持即可；端口刚改过的话选重新核对" 1 \
            "保持现状" "重新核对/更新到最终 SSH 端口"
          case "$_EXEC_CHOICE" in
            1) _exec_keep_record "$n" "$title" "$key" "Fail2ban 已启用且 防爆破正在保护当前 SSH 端口，保持现状" ;;
            2) _EXEC_FORCE_RECONFIG="yes"; _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$? ;;
          esac
        elif [ "$(_d D_FAIL2BAN unknown)" = active ]; then
          _exec_print_step_header "$n" "Fail2ban 在运行但检查没通过，进屏重新核对"
          echo "  提醒：Fail2ban 在运行但检查没通过：$_EXEC_TARGET_REASON，这步不当已符合，进屏重新核对。"
          _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
        else
          # 密码开或关都默认推荐安装（li 定版）；EOF 按保持现状，不误装。
          local _f2b_rec
          if [ "$(_d D_SSH_PASSWORD unknown)" = no ]; then
            _f2b_rec="密码登录已关闭，仍默认安装并启用多一层防护，保护最终 SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")：10 分钟内 10 次失败，$(_exec_f2b_plan_scope_text) 1 小时；白名单只含回环与已有 ignoreip（白名单），当前 IP 不写永久白名单；封错会把自己挡在门外一段时间"
          else
            _f2b_rec="默认安装并启用，保护最终 SSH 端口 $(_exec_val "$(_d D_SSH_PORTS unknown)")：10 分钟内 10 次失败，$(_exec_f2b_plan_scope_text) 1 小时；白名单只含回环与已有 ignoreip（白名单），当前 IP 不写永久白名单；封错会把自己挡在门外一段时间"
          fi
          _exec_choose "$n" "$_f2b_rec" 2 \
            "安装并启用" "跳过这步，不设置"
          if [ "$_EXEC_CHOICE" = "1" ]; then
            _EXEC_STEP_CONFIRMED="yes"; _exec_run_step "$title" "$fn" "$key" "apply"; rc=$?
          else
            _exec_skip_record "$n" "$title" "$key" "你选择跳过这步，不安装 Fail2ban，保持现状"; rc=2
          fi
        fi
        ;;
    esac
    _EXEC_STEP_CONFIRMED=""; _EXEC_FORCE_RECONFIG=""; _EXEC_APT_SKIP_UPGRADE=""
    _exec_maybe_danger_stop "$key" "$rc"
    # 每步完成立即落盘进度：中断/断连后重进可从断点续跑
    _exec_progress_record "$n"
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
