# shellcheck shell=bash
# shellcheck disable=SC2015 # A&&B||C 兜底语义即 A 或 B 失败同走 C，逐处已核
# 工具箱执行层：按 catalog/tools.tsv 的 type/execution_status 分发。
# - internal+enabled：调用 exec.sh 的 step_*，或本文件自带的只读简版输出。
# 工具状态五分（界面文案见 ui.sh status_zh，目录 execution_status）：
# - internal+enabled：搭子内置能力（自己的单项/只读检查/发行版包工具）。
# - external+reviewed/restricted：5.1.0 起一律官方最推荐命令原样、
#   最新版、不锁版本不加隐私/受限参数（入口登记在 catalog/locks.tsv）；
#   restricted 另加单独危险确认。下载的是运行时官方最新内容。
# - reviewed-closed：已审核但决定不开放执行。
# - reference：未审候选，只看说明，返回 2。disabled：高风险隔离，返回 2。
# step_* / confirm_* 由 exec.sh 提供，本文件只调用不实现；
# history_append / state_dir 由 state.sh 提供，存在才调用。
# set -u 安全：所有可能未绑定的变量都用 ${VAR:-} 形式。

# 选项渲染统一走 ui.sh 的 ui_option（编号与文字同色/推荐白粗/普通中灰/危险红、
# 续行悬挂缩进同色）；单独 source 本文件（测试）时退回同格式纯文本。
_tool_option() { # 编号 文本 [recommended|danger] [plain]
  if declare -F ui_option >/dev/null 2>&1; then
    ui_option "$@"
  elif [ "${4:-}" = "plain" ]; then
    printf '  %s %s\n' "${1:-}" "${2:-}"
  else
    printf '  [%s] %s\n' "${1:-}" "${2:-}"
  fi
}
_tool_prompt() { # 提示文本；ui.sh 未加载时纯文本
  if declare -F ui_prompt >/dev/null 2>&1; then ui_prompt "$1"; else printf '%s' "$1"; fi
}

# catalog 路径：优先 CATALOG_FILE（ui.sh 已设），否则按 VPSDAZI_HOME 推导
tool_catalog_file() {
  if [ -n "${CATALOG_FILE:-}" ]; then
    printf '%s\n' "$CATALOG_FILE"
  else
    printf '%s\n' "${VPSDAZI_HOME:-.}/catalog/tools.tsv"
  fi
}

# 查一行 catalog，输出整行；找不到返回 1
tool_catalog_line() {
  local id="$1" file
  file=$(tool_catalog_file)
  [ -f "$file" ] || return 1
  awk -F'\t' -v id="$id" '!/^#/ && $1==id {print; exit}' "$file"
}

# 打印说明卡（简版，字段位置按 22 列 schema：19 priority 20 sort_basis 21 stars_checked_at 22 community_checked_at）
# 1 id 2 category 3 name 4 upstream 5 grade 6 cost 7 desc 8 cannot
# 9 keywords 10 benefit 11 downside 12 suitable 13 not_suitable 14 effects
# 15 type 16 execution_status 17 risk 18 reviewed
tool_print_card() {
  local line="$1" _id _args
  _id=$(printf '%s' "$line" | cut -f1)
  # 运行参数只从 locks.tsv 读（单一来源），卡片不另写一份
  _args=$(tool_lock_field "$_id" args 2>/dev/null)
  [ -n "$_args" ] && echo "运行参数（locks.tsv）：$_args"
  printf '%s\n' "$line" | awk -F'\t' '{
    print "== " $3 "（" $1 "）=="
    print "做什么：" $7
    print "有什么好处：" $10
    print "坏处和代价：" $11 "；成本：" $6
    print "适合：" $12
    print "不适合：" $13
    print "影响：" $14
    print "结果不能说明什么：" $8
    print "来源：" $4
    print "类型：" $15 "　执行状态：" $16 "　风险：" $17 "　审核日期：" $18
    print "推荐排序：本类 priority " ($19==""?"资料不足":$19) "；依据：" ($20==""?"资料不足":$20)
    print "stars 查询日：" ($21==""?"资料不足":$21) "　社区口碑查询日：" ($22==""?"资料不足":$22)
    if ($16=="restricted") print "提醒：会下载后续内容并可能上传报告，耗时耗流量，运行前单独确认"
    if ($16=="reviewed-closed") print "审核结论：已审核但决定不开放执行（原因见坏处和代价），不要手动照跑"
  }'
}

tool_history() {
  # $1=动作 $2=详情；history_append 存在才记录，不记敏感输出
  if declare -F history_append >/dev/null 2>&1; then
    history_append toolbox "$1" "$2" || true
  fi
}

# iperf3 守护：tcpfit/netquality/iperf3 独立入口都会装 iperf3，
# apt 可能询问/启用守护服务，5201 无鉴权谁都能连上刷流量。
# 运行前记录原状态，跑后只停本次新启的服务，用户原有在跑/
# 已启用的不动。测试模式用 fixture 注入状态并记录动作。
TOOL_IPERF3_BEFORE_ENABLED=""; TOOL_IPERF3_BEFORE_ACTIVE=""; TOOL_IPERF3_BEFORE_LISTEN=""
tool_iperf3_state() { # enabled|active|listen -> yes/no/unknown
  if [ "${VPSDAZI_TEST_MODE:-}" = 1 ]; then
    case "$1" in
      enabled) printf '%s' "${VPSDAZI_TEST_IPERF3_ENABLED:-no}" ;;
      active) printf '%s' "${VPSDAZI_TEST_IPERF3_ACTIVE:-no}" ;;
      listen) printf '%s' "${VPSDAZI_TEST_IPERF3_LISTEN:-no}" ;;
    esac; return 0
  fi
  case "$1" in
    enabled) _v=$(systemctl is-enabled iperf3 2>/dev/null); case "$_v" in enabled) echo yes ;; disabled|masked|static|indirect|generated|transient) echo no ;; *) echo unknown ;; esac ;;
    active) _v=$(systemctl is-active iperf3 2>/dev/null); case "$_v" in active) echo yes ;; inactive|failed) echo no ;; *) echo unknown ;; esac ;;
    listen) if ! command -v ss >/dev/null 2>&1; then echo unknown; elif _o=$(ss -nlt 2>/dev/null); then if printf '%s\n' "$_o" | grep -Eq ':5201[[:space:]]'; then echo yes; else echo no; fi; else echo unknown; fi ;;
  esac
}
# 嵌套引用计数：一条龙 step_tcpfit（exec 侧）先 begin 再调 tool_run
# tcpfit，tool_run 内层也 begin/end。内层 end 只减计数、不收尾不输出，
# 最外层 end 才真正检查/关闭并输出结论句。计数落临时文件而非只放
# shell 变量：外层 end 被 $(...) 捕获时在子 shell 里执行，变量递减
# 传不回父 shell 会泄漏计数、第二次运行内层 end 误收尾；文件计数
# 对捕获方式无要求，exec 侧接口不变（begin/end 配对、外层可捕获
# 输出进结果单、多余 end 无副作用）。原状态只在最外层 begin 记录。
# 临时文件建不出来时退回变量计数（此时外层 end 须用重定向捕获）。
TOOL_IPERF3_GUARD_ACTIVE=""
TOOL_IPERF3_GUARD_DEPTH=0
TOOL_IPERF3_GUARD_DEPTH_FILE=""
_tool_iperf3_depth_get() {
  if [ -n "$TOOL_IPERF3_GUARD_DEPTH_FILE" ]; then
    if [ -f "$TOOL_IPERF3_GUARD_DEPTH_FILE" ]; then
      cat "$TOOL_IPERF3_GUARD_DEPTH_FILE" 2>/dev/null || echo 0
    else
      echo 0
    fi
  else
    echo "$TOOL_IPERF3_GUARD_DEPTH"
  fi
}
_tool_iperf3_depth_set() { # <新计数>
  TOOL_IPERF3_GUARD_DEPTH="$1"
  if [ "$1" -eq 0 ]; then
    [ -n "$TOOL_IPERF3_GUARD_DEPTH_FILE" ] && rm -f "$TOOL_IPERF3_GUARD_DEPTH_FILE"
    TOOL_IPERF3_GUARD_DEPTH_FILE=""
  elif [ -n "$TOOL_IPERF3_GUARD_DEPTH_FILE" ]; then
    printf '%s\n' "$1" > "$TOOL_IPERF3_GUARD_DEPTH_FILE" 2>/dev/null || true
  fi
}
# iperf3 包状态：installed|not-installed|unknown。包未装时 systemctl
# 查不到 unit、状态是 unknown，与「装了但状态查不清」必须分开：
# 前者运行前 enabled/active 记 no（本次新启的守护才停得掉），
# 后者保持 unknown（分不清原有还是新启，不自动停）。
# dpkg-query 明确报无此包、或只有配置文件残留（config-files，
# 程序与 unit 已不在）算 not-installed；其它失败一律 unknown。
tool_iperf3_pkg_state() {
  if [ "${VPSDAZI_TEST_MODE:-}" = 1 ]; then
    case "${VPSDAZI_TEST_IPERF3_PKG:-}" in
      installed|not-installed|unknown) printf '%s' "$VPSDAZI_TEST_IPERF3_PKG"; return 0 ;;
      auto) ;; # 测试里走真实（假）dpkg-query 解析
      *) printf 'unknown'; return 0 ;;
    esac
  fi
  command -v dpkg-query >/dev/null 2>&1 || { printf 'unknown'; return 0; }
  local _out _err _rc
  _err=$(mktemp 2>/dev/null) || { printf 'unknown'; return 0; }
  _out=$(LC_ALL=C dpkg-query -W -f='${Status}' -- iperf3 2>"$_err"); _rc=$?
  if [ "$_rc" -ne 0 ]; then
    if grep -q 'no packages found' "$_err" 2>/dev/null; then
      rm -f "$_err"; printf 'not-installed'; return 0
    fi
    rm -f "$_err"; printf 'unknown'; return 0
  fi
  rm -f "$_err"
  case "$_out" in
    "install ok installed") printf 'installed' ;;
    *"config-files"*) printf 'not-installed' ;;
    *) printf 'unknown' ;;
  esac
}
tool_iperf3_guard_begin() {
  local _depth
  _depth=$(_tool_iperf3_depth_get)
  case "$_depth" in ''|*[!0-9]*) _depth=0 ;; esac
  _depth=$((_depth + 1))
  if [ "$_depth" -gt 1 ]; then
    _tool_iperf3_depth_set "$_depth"
    return 0
  fi
  TOOL_IPERF3_GUARD_ACTIVE=yes
  TOOL_IPERF3_GUARD_DEPTH_FILE=$(mktemp "${TMPDIR:-/tmp}/vpsdazi-iperf3-guard.XXXXXX" 2>/dev/null) || TOOL_IPERF3_GUARD_DEPTH_FILE=""
  _tool_iperf3_depth_set 1
  TOOL_IPERF3_BEFORE_ENABLED=$(tool_iperf3_state enabled)
  TOOL_IPERF3_BEFORE_ACTIVE=$(tool_iperf3_state active)
  # shellcheck disable=SC2034 # 记录原监听状态供结果说明/断言
  TOOL_IPERF3_BEFORE_LISTEN=$(tool_iperf3_state listen)
  # 包确认未安装时 unit 不存在，unknown 不是「原有服务查不清」：
  # enabled/active 记 no，本次安装新启的守护收尾时能停掉。
  # 已明确 yes/no 的不覆盖（手工 unit 等原有状态照实保留）；
  # listen 不动（5201 已被别的程序占着时仍按原有监听处理）。
  if [ "$(tool_iperf3_pkg_state)" = "not-installed" ]; then
    [ "$TOOL_IPERF3_BEFORE_ENABLED" = "unknown" ] && TOOL_IPERF3_BEFORE_ENABLED=no
    [ "$TOOL_IPERF3_BEFORE_ACTIVE" = "unknown" ] && TOOL_IPERF3_BEFORE_ACTIVE=no
  fi
  # 预设 debconf 不启守护 + 非交互，tcpfit 装 iperf3 时不弹问、不自启
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && command -v debconf-set-selections >/dev/null 2>&1; then
    echo "iperf3 iperf3/start_daemon boolean false" | debconf-set-selections 2>/dev/null || true
  fi
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
}
# 跑后收尾：输出一句结果说明；只停本次新启（原未启用/未运行、现已启用/运行或 5201 新监听）
tool_iperf3_guard_end() {
  local _depth
  _depth=$(_tool_iperf3_depth_get)
  case "$_depth" in ''|*[!0-9]*) _depth=0 ;; esac
  [ "$_depth" -gt 0 ] || return 0
  _depth=$((_depth - 1))
  _tool_iperf3_depth_set "$_depth"
  [ "$_depth" -gt 0 ] && return 0
  # shellcheck disable=SC2034 # 跨文件状态变量，exec 层读取
  TOOL_IPERF3_GUARD_ACTIVE=""
  local now_e now_a now_l
  now_e=$(tool_iperf3_state enabled); now_a=$(tool_iperf3_state active); now_l=$(tool_iperf3_state listen)
  # 运行前服务已启用/在跑才是原有服务不动；只是 5201 被别的
  # 程序占着（listen=yes 但 enabled/active=no）不等于 iperf3
  # 原有，本次新启的服务仍须 disable，不能借占用放行常驻。
  if [ "$TOOL_IPERF3_BEFORE_ACTIVE" = yes ] || [ "$TOOL_IPERF3_BEFORE_ENABLED" = yes ]; then
    echo "iperf3：运行前已存在（enabled=$TOOL_IPERF3_BEFORE_ENABLED active=$TOOL_IPERF3_BEFORE_ACTIVE listen=$TOOL_IPERF3_BEFORE_LISTEN），是你原有的服务，没有动它。5201 无鉴权，不用时建议 systemctl disable --now iperf3 关闭。"
    return 0
  fi
  # 运行前 enabled/active 有 unknown：分不清现在的是原有还是本次
  # 新启，不自动停（停错原有服务比留警告更糟）；只有现在三态
  # 全 no 才能报未监听。listen unknown 不单独阻断：服务两态
  # 确证 no->yes 已能判定本次新启。
  if [ "$TOOL_IPERF3_BEFORE_ENABLED" != no ] || [ "$TOOL_IPERF3_BEFORE_ACTIVE" != no ]; then
    if [ "$now_e" = no ] && [ "$now_a" = no ] && [ "$now_l" = no ]; then
      echo "iperf3 测速服务：已检查，5201 未监听、不常驻。"
      return 0
    fi
    echo "警告：iperf3 运行前状态无法确认（enabled=$TOOL_IPERF3_BEFORE_ENABLED active=$TOOL_IPERF3_BEFORE_ACTIVE listen=$TOOL_IPERF3_BEFORE_LISTEN），分不清现在（enabled=$now_e active=$now_a listen=$now_l）是原有还是本次新启，没有自动停止它，不要当成 5201 未监听。确认不用后手动执行 systemctl disable --now iperf3，再用 ss -nltp | grep 5201 复核。"
    tool_history iperf3-guard "运行前状态无法确认，未自动停 iperf3"
    return 1
  fi
  # 运行前服务确证未启用未运行：现在启用/在跑即本次新启，停掉；
  # 只有 listen 新出现而服务没启，可能是别的程序，警告不乱停。
  if [ "$now_e" = yes ] || [ "$now_a" = yes ]; then
    if [ "${VPSDAZI_TEST_MODE:-}" = 1 ]; then
      local _stop_result="${VPSDAZI_TEST_IPERF3_STOP_RESULT:-no}"
      VPSDAZI_TEST_IPERF3_ENABLED="$_stop_result"; VPSDAZI_TEST_IPERF3_ACTIVE="$_stop_result"
      # 运行前 5201 已被占用时停 iperf3 服务不影响占用者，listen 保持
      [ "$TOOL_IPERF3_BEFORE_LISTEN" = yes ] || VPSDAZI_TEST_IPERF3_LISTEN="$_stop_result"
      export VPSDAZI_TEST_IPERF3_ENABLED VPSDAZI_TEST_IPERF3_ACTIVE VPSDAZI_TEST_IPERF3_LISTEN
    else
      systemctl disable --now iperf3 >/dev/null 2>&1 || true
    fi
    now_e=$(tool_iperf3_state enabled); now_a=$(tool_iperf3_state active); now_l=$(tool_iperf3_state listen)
    if [ "$now_e" = no ] && [ "$now_a" = no ]; then
      if [ "$now_l" = no ]; then
        tool_history iperf3-guard "stop+disable 本次新启 iperf3，5201 已关闭"
        echo "iperf3 测速服务：已检查，本次新启的已关闭，5201 未监听、不常驻。"
        return 0
      fi
      if [ "$now_l" = yes ] && [ "$TOOL_IPERF3_BEFORE_LISTEN" = yes ]; then
        tool_history iperf3-guard "stop+disable 本次新启 iperf3，5201 仍为运行前已有监听"
        echo "iperf3 测速服务：本次新启的已关闭、不常驻；5201 仍被运行前已有的监听占用（不是本次 iperf3 服务），没有动它，确认不用后手动核对占用进程。"
        return 0
      fi
      echo "警告：iperf3 本次新启的服务已关闭，但 5201 监听状态为 $now_l（运行前 listen=$TOOL_IPERF3_BEFORE_LISTEN），不要当成 5201 未监听；手动 ss -nltp | grep 5201 复核占用进程。"
      tool_history iperf3-guard "关闭本次新启 iperf3 后 5201 监听仍在/无法确认"
      return 1
    fi
    if [ "$now_e" = yes ] || [ "$now_a" = yes ]; then
      echo "警告：iperf3 本次新启后自动关闭未完全成功（enabled=$now_e active=$now_a listen=$now_l），5201 可能仍在监听（无鉴权，谁都能刷流量）。请手动执行 systemctl disable --now iperf3 后用 ss -nltp | grep 5201 复核。"
      tool_history iperf3-guard "关闭本次新启 iperf3 失败，5201 仍监听"
      return 1
    fi
    echo "警告：iperf3 本次新启后已尝试关闭，但停后状态无法确认（enabled=$now_e active=$now_a listen=$now_l），不要当成 5201 未监听；手动 ss -nltp | grep 5201 复核，确认不用后 systemctl disable --now iperf3。"
    tool_history iperf3-guard "关闭本次新启 iperf3 后状态无法确认"
    return 1
  fi
  if [ "$now_e" = no ] && [ "$now_a" = no ]; then
    if [ "$now_l" = no ]; then
      echo "iperf3 测速服务：已检查，5201 未监听、不常驻。"
      return 0
    fi
    if [ "$now_l" = yes ] && [ "$TOOL_IPERF3_BEFORE_LISTEN" = yes ]; then
      echo "iperf3 测速服务：本次没有新启 iperf3 服务；5201 是运行前已有的监听占用，没有动它，确认不用后手动核对占用进程。"
      return 0
    fi
    echo "警告：5201 现在有监听（运行前 listen=$TOOL_IPERF3_BEFORE_LISTEN）但 iperf3 服务未启用未运行，可能是别的程序在占，不要当成 iperf3 已关闭；手动 ss -nltp | grep 5201 复核。"
    tool_history iperf3-guard "5201 监听来源无法确认，未自动停"
    return 1
  fi
  echo "iperf3 测速服务：状态无法确认（enabled=$now_e active=$now_a listen=$now_l），不要当成 5201 未监听；手动 ss -nltp | grep 5201 复核。"
  return 1
}

tool_require_fn() {
  # $1=函数名 $2=用途说明
  if declare -F "$1" >/dev/null 2>&1; then
    return 0
  fi
  echo "内部错误：$2 需要的函数 $1 不存在（应由 exec.sh 提供），本次没有执行任何操作。" >&2
  return 1
}

tool_is_tty() {
  [ -t 0 ] && [ -t 1 ]
}

# 上游原生交互：一律 </dev/tty 读终端，不吃调用方的 stdin（菜单/管道
# 重定向都不会把上游菜单的输入吞掉）；退出码原样捕获返回，不闪退——
# 跑完由 tool_pause_after_run 停住等回车（失败也停）。
TOOL_RAN_UPSTREAM=0
_TOOL_TTY_CHILD=""
# 递归停掉上游进程树（先子后父）：会话中断/被终止时不留孤儿进程
# 继续占着终端问答、占着锁（真机 s-ui 安装问答中断成孤儿占修改锁）。
_tool_kill_tree() { # pid [信号]
  local pid="$1" sig="${2:-TERM}" child
  if command -v pgrep >/dev/null 2>&1; then
    for child in $(pgrep -P "$pid" 2>/dev/null); do
      _tool_kill_tree "$child" "$sig"
    done
  fi
  kill -"$sig" "$pid" 2>/dev/null || true
}
_tool_tty_on_signal() { # TERM|HUP：先停上游进程树，再按原信号退出
  local sig="$1"
  trap - INT TERM HUP
  if [ -n "${_TOOL_TTY_CHILD:-}" ]; then
    _tool_kill_tree "$_TOOL_TTY_CHILD" TERM
    local _i=0
    while kill -0 "$_TOOL_TTY_CHILD" 2>/dev/null && [ "$_i" -lt 20 ]; do
      sleep 0.1; _i=$((_i + 1))
    done
    kill -0 "$_TOOL_TTY_CHILD" 2>/dev/null && _tool_kill_tree "$_TOOL_TTY_CHILD" KILL
    wait "$_TOOL_TTY_CHILD" 2>/dev/null || true
    _TOOL_TTY_CHILD=""
  fi
  kill -"$sig" $$ 2>/dev/null || exit 1
}
tool_run_tty() { # $@=命令；stdin 接 /dev/tty（可用时），返回其退出码
  TOOL_RAN_UPSTREAM=1
  # Ctrl-C 只停上游工具、不连搭子一起杀：父 shell 捕获 INT（子进程 exec
  # 时捕获型信号自动恢复默认，上游仍能被 Ctrl-C 停掉），跑完恢复。
  # 实测发现不加时上游被 Ctrl-C 后搭子也跟着 SIGINT 退出、回不了菜单。
  # TERM/HUP（会话中断）则先停上游进程树再退出，不留孤儿占锁。
  local rc prior_int prior_term prior_hup terminal_state pid
  # TERM 缺失/unknown 时 htop/ncdu/mtr 直接报 Error opening terminal
  # （真机实证）；给个通用值，真终端的 TERM 不动。
  case "${TERM:-}" in ''|unknown|dumb) TERM=xterm-256color; export TERM ;; esac
  prior_int=$(trap -p INT)
  prior_term=$(trap -p TERM)
  prior_hup=$(trap -p HUP)
  terminal_state=$(stty -g </dev/tty 2>/dev/null) || terminal_state=""
  trap ':' INT
  trap '_tool_tty_on_signal TERM' TERM
  trap '_tool_tty_on_signal HUP' HUP
  # 锁 fd 不传给上游子进程：修改锁与状态锁都不传，上游孤儿进程
  # 继承任一 fd 都会让 flock 永不释放（真机孤儿占锁实证）。
  # 后台启动+wait 是为了拿到子进程 pid，中断时能停掉整棵进程树；
  # 非作业控制 shell 里子进程与父进程同进程组，仍可读 /dev/tty、
  # 仍能收到终端 Ctrl-C。
  if [ -r /dev/tty ] && [ -w /dev/tty ]; then
    ( [ -z "${_MUTATION_LOCK_FD:-}" ] || eval "exec ${_MUTATION_LOCK_FD}>&-"
      [ -z "${_STATE_LOCK_FD:-}" ] || eval "exec ${_STATE_LOCK_FD}>&-"
      exec "$@" ) </dev/tty &
  else
    ( [ -z "${_MUTATION_LOCK_FD:-}" ] || eval "exec ${_MUTATION_LOCK_FD}>&-"
      [ -z "${_STATE_LOCK_FD:-}" ] || eval "exec ${_STATE_LOCK_FD}>&-"
      exec "$@" ) &
  fi
  pid=$!
  _TOOL_TTY_CHILD="$pid"
  # wait 被 Ctrl-C 的 trap 打断时子进程可能还在菜单里，继续等它真退出
  while true; do
    wait "$pid"; rc=$?
    kill -0 "$pid" 2>/dev/null || break
  done
  _TOOL_TTY_CHILD=""
  [ -z "$terminal_state" ] || stty "$terminal_state" </dev/tty 2>/dev/null || true
  if [ -n "$prior_int" ]; then eval "$prior_int"; else trap - INT; fi
  if [ -n "$prior_term" ]; then eval "$prior_term"; else trap - TERM; fi
  if [ -n "$prior_hup" ]; then eval "$prior_hup"; else trap - HUP; fi
  return "$rc"
}

# 退出提示：按工具实际退出方式，在真正运行前一行说清怎么退回搭子。
# iperf3 不加文案；自有菜单类（docker/caddy/nezha/ddns/acme/管理中心）
# 菜单里已有 0 返回，不重复提示。
tool_exit_hint() {
  case "$1" in
    ipquality|netquality|hardwarequality)
      echo "退出：在上游菜单里选退出项，或按 Ctrl-C，都会回到搭子。" ;;
    unlock-media)
      echo "退出：上游菜单没有退出项、回车是全区域检测，退出按 Ctrl-C 回到搭子。" ;;
    tcpquality|nodequality|yabs|ecs|speedtest|nexttrace|mtr)
      echo "退出：按 Ctrl-C 停下并回到搭子（跑完也会自动回来）。" ;;
    tcpfit|xui|sui|warp)
      echo "退出：在上游菜单里选退出/0，回到搭子。" ;;
    htop|ncdu)
      echo "退出：按 q 退出，回到搭子。" ;;
  esac
}

# 写入类单项入口的把关：与一条龙同一标准（交互终端、root、已实测系统）。
# 工具箱入口不能绕过一条龙的写入限制；只读工具和已审核外部工具不走这里。
# 隔离测试模式（TEST_MODE + 绝对 SYSROOT）放行，执行层仍逐项确认。
tool_write_gate() {
  # 单项步依赖检测字段（磁盘、缺失包、SSH 端口等），先检测再判断
  if declare -F detect_collect >/dev/null 2>&1 && [ "${VPSDAZI_TEST_MODE:-}" != 1 ]; then
    detect_collect || true
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    case "${VPSDAZI_SYSROOT:-}" in
      /*) return 0 ;;
    esac
  fi
  if ! tool_is_tty; then
    echo "需要交互终端：没有交互终端，不执行写入。请在终端里手动运行。" >&2
    return 1
  fi
  if [ "$(tool_cap_uid)" != "0" ]; then
    echo "修改系统需要管理员权限。" >&2
    # tool_xui_sudo_hint 在本文件后面定义，运行时已全部加载；完整路径+系统级安装推荐
    if declare -F tool_xui_sudo_hint >/dev/null 2>&1; then
      tool_xui_sudo_hint
    else
      echo "不要 sudo 家目录脚本；用 root 重跑一行安装装到 /usr/local 后先 sudo -i 切管理员，再运行 vpsdazi。" >&2
    fi
    return 1
  fi
  if declare -F detect_support_level >/dev/null 2>&1; then
    local level
    level=$(detect_support_level)
    case "$level" in
      supported) ;;
      supported-derivative)
        echo "提示：衍生发行版未实测，按 Debian/Ubuntu 方式继续。" >&2
        ;;
      *)
        echo "没有识别为 Debian/Ubuntu 或其衍生版：写入类功能不开放，只做只读检查。" >&2
        return 1
        ;;
    esac
  fi
  return 0
}


# ---------- 运行前能力检查（表驱动） ----------
# 每行：root需求|支持架构|最低可用内存MB|最低可用磁盘GB|流量风险|冲突类型|恢复路径
# root: no=不需要 yes=需要 install=仅安装/装包时需要 center=管理中心只读不需要、安装时需要
# 架构 any=不限；流量 none/low/high/very-high；冲突 none/business/apt/running/business+running
# 检查分三档：硬伤（架构不支持/权限不够/资源低于下限/同类在跑/apt 被占用）直接禁止；
# 风险项（资源偏紧或无法确认/已有业务/高流量）单独危险确认；只读工具只提示不拦。
tool_cap_table() {
  case "$1" in
    overview|firewall-check|listeners|failed-services|apt-diagnose|dns-cert|backup-local|nat-ipv6)
      echo "no|any|0|0|none|none|只读检查，不改系统，无需恢复" ;;
    htop|ncdu|vnstat)
      echo "install|any|64|0|none|none|只读查看；缺包安装后可用 apt 卸载该包" ;;
    mtr)
      echo "install|any|64|0|low|none|只读探测，Ctrl-C 随时停；缺包安装后可用 apt 卸载" ;;
    iperf3)
      echo "install|any|128|0|high|running|测速只耗流量不改配置，Ctrl-C 停；对端服务端记得关" ;;
    rsync)
      echo "no|any|128|0|high|running|先 -n 预览再真跑；同步删除不可逆，目标端重要数据先备份" ;;
    apt-base)
      echo "yes|any|256|1|low|apt|装包前有状态记录；失败看 apt 输出，配置备份在状态目录" ;;
    timezone-sync|journal-limit)
      echo "yes|any|64|0|none|business|改前备份原配置到状态目录，失败回滚该步" ;;
    swap-zram)
      echo "yes|any|0|1|none|business|改前记录现状；Swap/ZRAM 可按变更记录撤销，不动业务数据" ;;
    bbr)
      echo "yes|any|64|0|none|business|改前备份 sysctl 配置，失败回滚；影响全机连接，业务高峰别改" ;;
    ssh-key)
      echo "yes|any|64|0|none|business|保留现有会话验证新登录；改 SSH 有限时自动恢复安全网" ;;
    fail2ban)
      echo "yes|any|128|0|none|business|改前备份配置；误封可用 fail2ban-client 解封或停服务恢复" ;;
    xui)
      echo "center|x86_64,aarch64|256|1|low|running|已装进原生菜单不覆盖；升级/恢复前用管理中心菜单 6 备份并校验" ;;
    sui)
      echo "center|x86_64,aarch64|256|1|low|running|已装进原生 s-ui 菜单不覆盖；未装官方 install.sh 装最新版" ;;
    ipquality)
      echo "no|x86_64,aarch64|128|0|low|none|只查询不改系统；本机 IP 会发给外部数据源，报告以原生菜单选择为准" ;;
    tcpquality)
      echo "yes|x86_64,aarch64|256|1|high|running|官方原生流程，测速与报告以当场询问为准，耗时耗流量" ;;
    nodequality)
      echo "yes|x86_64,aarch64|512|2|very-high|running|临时系统挂载测试，退出清理；报告上传后不可撤回，会下载后续内容" ;;
    tcpfit)
      echo "yes|x86_64,aarch64|256|0|high|business+running|改网络参数前脚本留记录，可用其菜单 rollback 回滚；业务高峰别调" ;;
    netquality)
      echo "yes|x86_64,aarch64|256|1|high|running|官方原生流程不改系统；二次下载以官方当时版本为准，报告与测速以原生菜单选择为准" ;;
    hardwarequality)
      echo "yes|x86_64,aarch64|256|1|low|running|官方原生流程不改系统；跑分与报告以原生菜单选择为准" ;;
    nexttrace)
      echo "yes|x86_64,aarch64|64|0|low|none|需root做ICMP探测，只探测路径不改系统；路径IP发给官方API标注，Ctrl-C停" ;;
    speedtest)
      echo "no|x86_64,aarch64|128|0|high|running|测速耗流量、结果上传Ookla；不改系统配置" ;;
    warp)
      echo "yes|any|256|1|low|business+running|改出口/路由前先想清业务影响；卸载或开关用 WARP 菜单自身选项（以菜单实际字母为准），会下载后续内容并改变出口" ;;
    unlock-media)
      echo "no|any|128|0|low|none|只查询不改系统；只检测不解锁，结尾会显示上游广告，结果以目标服务实测为准" ;;
    yabs)
      echo "no|x86_64,aarch64|512|1|very-high|running|标准化跑分耗时耗流量，会下载跑分程序；Ctrl-C 停，不改系统配置" ;;
    ecs)
      echo "yes|x86_64,aarch64|512|2|very-high|running|综合测评耗时耗流量，报告以原生菜单选择为准；Ctrl-C 停" ;;
    docker)
      echo "center|x86_64,aarch64|512|2|low|business+running|已装只看版本与容器；未装用官方 apt 源安装（需 root），发布端口可能绕过 UFW 常规规则，装完单独检查暴露" ;;
    caddy)
      echo "yes|x86_64,aarch64|128|0|low|business|反向代理与自动 HTTPS，部署为 systemd 服务开机自启（占配置端口，绑低端口需 root）；已装进管理菜单可停/重启/升级，已有 Caddyfile 不覆盖，部署前验证配置，可选 UFW 放行网站端口" ;;
    nezha)
      echo "yes|x86_64,aarch64|64|0|low|business|哪吒探针本身不含面板，须已有自己的哪吒面板：先在面板添加服务器拿到地址和密钥，再装探针上报；没有面板先不要装，不要把探针接到不认识的面板；已装进管理菜单看版本、重启、停止、升级最新版，配置不改动" ;;
    ddns)
      echo "yes|x86_64,aarch64|64|0|low|business|ddns-go Web 界面只绑 127.0.0.1:9876 走 SSH 隧道；已装进管理菜单看版本、重启、停止、升级最新版，配置不改动；域名商授权用最小权限，配错会影响解析" ;;
    restic)
      echo "yes|x86_64,aarch64|128|0|high|running|加密备份到异地，仓库密码丢失无法恢复；先小范围试备份并验证能恢复，再扩大范围" ;;
    rclone)
      echo "yes|x86_64,aarch64|128|0|high|running|云存储传输，sync 会删目标多余文件；先 --dry-run 预览，授权账号用最小权限" ;;
    acme)
      echo "no|any|64|0|low|business|官方最新版 acme.sh 申请 Let's Encrypt 证书并自动续期；DNS Token 用最小权限、保存在本机 600 配置，证书装到 /etc/ssl（必须 root 运行）" ;;
    *) echo "no|any|0|0|none|none|无法确认" ;;
  esac
}

tool_cap_uid() { id -u 2>/dev/null || echo 1000; }

# 同类进程是否在跑；测试可重定义本函数。
# 必须排除自己和祖先进程：`vpsdazi run rsync` 的命令行本身含 rsync，
# pgrep -f 会把自己误判成「已有同类在跑」而永远禁止（实测发现）。
# iperf3 服务端（-s）是测速对端、不是冲突，只认另一个客户端（-c）。
tool_cap_running() {
  local IFS=$' \t\n' pat=""
  case "$1" in
    nodequality) pat="NodeQuality|BenchOS" ;;
    tcpquality) pat="runTcpQuality|TcpQuality" ;;
    tcpfit) pat="tcpfit" ;;
    iperf3) pat="iperf3" ;;
    rsync) pat="rsync" ;;
    *) return 1 ;;
  esac
  command -v pgrep >/dev/null 2>&1 || return 1
  local ancestors=" $$ " p="$$" ppid pid cmdline next_ppid
  while [ "$p" -gt 1 ] 2>/dev/null; do
    ppid=$(sed 's/^.*) //' "/proc/$p/stat" 2>/dev/null | awk '{print $2}')
    case "$ppid" in ''|*[!0-9]*|0|1) break ;; esac
    ancestors="$ancestors$ppid "
    p="$ppid"
  done
  for pid in $(pgrep -x "$pat" 2>/dev/null || pgrep -f "$pat" 2>/dev/null); do
    case "$ancestors" in *" $pid "*) continue ;; esac
    # 自己的子进程（如 $(pgrep) 子 shell 继承同一命令行）也不算同类在跑
    p="$pid"; ppid=""
    # 候选已消失（如 $(pgrep) 的瞬时子 shell）：不再算在跑
    [ -r "/proc/$pid/stat" ] || continue
    while [ "$p" -gt 1 ] 2>/dev/null; do
      next_ppid=$(sed 's/^.*) //' "/proc/$p/stat" 2>/dev/null | awk '{print $2}')
      case "$next_ppid" in ''|*[!0-9]*) break ;; esac
      ppid="$next_ppid"
      case "$ppid" in 0|1) break ;; esac
      [ "$ppid" = "$$" ] && break
      p="$ppid"
    done
    # 后代里只有继承搭子命令行的子 shell（如 $(pgrep)）不算；
    # 真被启动的同类工具（命令行不含 vpsdazi）仍算在跑
    if [ "${ppid:-}" = "$$" ]; then
      cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
      case "$cmdline" in *vpsdazi*|*toolbox.sh*) continue ;; esac
    fi
    # 首跳就读不到父进程 = 候选已消失，不算在跑
    [ -n "${ppid:-}" ] || continue
    cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmdline" in *"vpsdazi run"*|*"vpsdazi-run"*) continue ;; esac
    if [ "$1" = "iperf3" ]; then
      cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
      case " $cmdline " in
        *" -c "*|*" --client "*) ;;
        *) continue ;;
      esac
    fi
    return 0
  done
  return 1
}

tool_cap_num() { # 是非负整数输出本身，否则输出空
  case "${1:-}" in ''|*[!0-9]*) echo "" ;; *) echo "$1" ;; esac
}

# tool_capability_check <id> [args...]：0=可继续 2=禁止/取消
tool_capability_check() {
  local id="$1"; shift
  if declare -F detect_collect >/dev/null 2>&1 && [ "${VPSDAZI_TEST_MODE:-}" != 1 ]; then
    detect_collect || true
  fi
  local row root_req archs min_mem min_disk traffic conflict recovery
  row=$(tool_cap_table "$id")
  IFS='|' read -r root_req archs min_mem min_disk traffic conflict recovery <<EOF
$row
EOF
  local arch="${D_ARCH:-unknown}"
  case "$arch" in amd64) arch="x86_64" ;; arm64) arch="aarch64" ;; esac
  local uid mem_avail disk_free disk_pct blockers="" warnings=""
  uid=$(tool_cap_uid)
  mem_avail=$(tool_cap_num "${D_MEM_AVAIL_MB:-}")
  disk_free=$(tool_cap_num "${D_DISK_FREE_GB:-}")
  disk_pct=$(tool_cap_num "${D_DISK_USED_PCT:-}")
  local test_sysroot=0
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    case "${VPSDAZI_SYSROOT:-}" in /*) test_sysroot=1 ;; esac
  fi
  # 架构
  if [ "$archs" != "any" ]; then
    if [ "$arch" = "unknown" ] || [ -z "$arch" ]; then
      warnings="${warnings}架构无法确认（支持 $archs）；"
    else
      case ",$archs," in
        *",$arch,"*) ;;
        *) warnings="${warnings}架构 $arch 不在已测范围（$archs），未实测继续尝试，官方资产不支持时会如实提示不拦其他工具；" ;;
      esac
    fi
  fi
  # 权限
  case "$root_req" in
    yes)
      if [ "$uid" != "0" ] && [ "$test_sysroot" -eq 0 ]; then
        blockers="${blockers}需要 root（当前 uid=$uid），普通用户跑会中途失败；"
      fi ;;
    install)
      if ! command -v "$id" >/dev/null 2>&1 && [ "$uid" != "0" ] && [ "$test_sysroot" -eq 0 ]; then
        blockers="${blockers}本机缺 $id，装包需要 root（当前 uid=$uid）；先装好包或用 root 运行；"
      fi ;;
    center) ;; # 只读状态不需要 root；安装路径在管理中心内另行把关
  esac
  # 资源
  if [ "$min_mem" -gt 0 ]; then
    if [ -z "$mem_avail" ]; then
      warnings="${warnings}可用内存无法确认（建议至少 ${min_mem}MB）；"
    elif [ "$mem_avail" -lt "$min_mem" ]; then
      warnings="${warnings}可用内存 ${mem_avail}MB 低于建议 ${min_mem}MB，可能 OOM，仍可继续（建议先配 Swap）；"
    elif [ "$mem_avail" -lt $((min_mem * 2)) ]; then
      warnings="${warnings}可用内存 ${mem_avail}MB 偏紧（下限 ${min_mem}MB）；"
    fi
  fi
  if [ "$min_disk" -gt 0 ]; then
    if [ -z "$disk_free" ]; then
      warnings="${warnings}可用磁盘无法确认（建议至少 ${min_disk}GB）；"
    elif [ "$disk_free" -lt "$min_disk" ]; then
      warnings="${warnings}可用磁盘 ${disk_free}GB 低于建议 ${min_disk}GB，下载/解包可能写满，仍可继续；"
    fi
  fi
  if [ -n "$disk_pct" ] && [ "$root_req" != "no" ]; then
    if [ "$disk_pct" -ge 97 ]; then
      # 磁盘几乎满时，已装好的只读查看工具正是找大文件的手段，
      # 不拦（警告可进，只看不写）；需要装包或写盘的仍拦。
      # vnstat 会写记账数据库：已装且数据库在、服务在记账才算只看。
      local _disk_readonly_ok=0
      case "$id" in
        htop|ncdu|mtr)
          command -v "$id" >/dev/null 2>&1 && _disk_readonly_ok=1 ;;
        vnstat)
          if command -v vnstat >/dev/null 2>&1 \
             && [ -d "$(tool_sysroot_path /var/lib/vnstat)" ] \
             && [ "$(systemctl is-active vnstat 2>/dev/null | head -n1)" = "active" ]; then
            _disk_readonly_ok=1
          fi ;;
      esac
      if [ "$_disk_readonly_ok" -eq 1 ]; then
        warnings="${warnings}系统盘已用 ${disk_pct}% 几乎满了；$id 已装好、这次只读查看（只看不写），可以进，正好用它找大文件；"
      else
        blockers="${blockers}系统盘已用 ${disk_pct}%，先清理或扩容再动（$id 需要安装或写盘；已装好的只读工具如 ncdu/htop 不受此限）；"
      fi
    elif [ "$disk_pct" -ge 90 ]; then
      warnings="${warnings}系统盘已用 ${disk_pct}%，空间偏紧；"
    fi
  fi
  # 流量风险
  case "$traffic" in
    very-high) warnings="${warnings}流量风险很高：整机测评下载临时系统并跑多项测试，限量流量机器慎跑；" ;;
    high) warnings="${warnings}流量风险高：测速/同步/带宽测试会明显耗流量，限量机器先想清楚；" ;;
  esac
  # 冲突：已有业务 / apt 占用 / 同类在跑
  case "$conflict" in
    *business*)
      if [ "${D_PROTECT_MODE:-}" = "yes" ] || [ "${D_HAS_3XUI:-}" = "yes" ] \
         || [ "${D_HAS_DOCKER:-}" = "yes" ] || [ "${D_HAS_NGINX:-}" = "yes" ]; then
        warnings="${warnings}检测到已有业务（3x-ui/Docker/Nginx 等），谨慎修改，改动可能影响在线服务，避开高峰并先备份；"
      fi ;;
  esac
  case "$conflict" in
    *apt*)
      if [ "${D_APT_BUSY:-}" = "yes" ]; then
        blockers="${blockers}apt/dpkg 正被占用，等它结束再跑，强行并发会锁死包管理；"
      fi ;;
  esac
  case "$conflict" in
    *running*)
      if tool_cap_running "$id"; then
        blockers="${blockers}已有同类进程在跑（$id），并发跑会互相干扰结果或抢资源，等它结束；"
      fi ;;
  esac
  case "$id" in
    nodequality|netquality|hardwarequality|warp|unlock-media|yabs)
      warnings="${warnings}提醒：会下载后续内容，耗时耗流量；" ;;
  esac
  if [ "${VPSDAZI_VERBOSE:-}" = 1 ]; then
    echo "运行前检查（$id）：架构 $arch；uid=$uid；可用内存 ${mem_avail:-未知}MB；可用磁盘 ${disk_free:-未知}GB"
    echo "恢复路径：$recovery"
  fi
  if [ -n "$blockers" ]; then
    echo "不适合现在运行 $id，已禁止：$blockers" >&2
    if [ "$root_req" = "yes" ] && [ "$uid" != "0" ] && declare -F tool_xui_sudo_hint >/dev/null 2>&1; then
      tool_xui_sudo_hint
    fi
    tool_history run "$id capability-blocked"
    return 2
  fi
  if [ -n "$warnings" ]; then
    # 只提示不确认：每个工具只在执行层确认一次（外部危险确认/单项步
    # 自身确认），不在这里重复弹确认；硬伤已在上面 blockers 禁止。
    if declare -F ui_wrap_text >/dev/null 2>&1; then ui_wrap_text "运行前风险提示：$warnings" 2; else echo "运行前风险提示：$warnings"; fi
  fi
  return 0
}

# ---------- 只读简版输出（可用 detect_collect 的 D_* 字段） ----------

tool_detect_refresh() {
  if declare -F detect_collect >/dev/null 2>&1; then
    detect_collect || true
  fi
}

# 只读结果已显示后，缺 ss 才问是否补装看完整信息；回车不装
tool_readonly_offer_ss() {
  local id="$1" ans
  command -v ss >/dev/null 2>&1 && return 0
  tool_is_tty || return 0
  [ "$(tool_cap_uid)" = 0 ] || { echo "提示：本机缺 ss 命令，上面明细可能不全；装 iproute2 后可看完整监听信息。"; return 0; }
  _tool_prompt '上面是已有信息。缺 ss 命令明细不全，要现在补装 iproute2 再看一次吗？[y 装 / 回车不装]：'
  IFS=$' \t' read -r ans || return 0
  case "$ans" in
    y|Y|yes|YES)
      if tool_ensure_deps "$id"; then
        case "$id" in
          overview) tool_readonly_overview ;;
          firewall-check) tool_readonly_firewall ;;
          listeners) tool_readonly_listeners ;;
          nat-ipv6) tool_readonly_nat_ipv6 ;;
        esac
      fi
      ;;
    *) echo "不装包，上面结果就是已有信息的只读检查。" ;;
  esac
}

tool_readonly_overview() {
  tool_detect_refresh
  echo "== 本机概览（只读）=="
  echo "系统：${D_OS_PRETTY:-无法确认}（${D_OS_ID:-unknown} ${D_OS_VERSION:-unknown}）　架构：${D_ARCH:-unknown}　内核：${D_KERNEL:-unknown}"
  echo "虚拟化：${D_VIRT:-unknown}　CPU 核数：${D_CPU:-unknown}　负载：${D_LOAD:-unknown}"
  echo "内存：共 ${D_MEM_MB:-unknown} MB，可用 ${D_MEM_AVAIL_MB:-unknown} MB；Swap ${D_SWAP_MB:-unknown} MB，ZRAM ${D_ZRAM:-unknown}"
  echo "磁盘：共 ${D_DISK_TOTAL:-unknown}，已用 ${D_DISK_USED_PCT:-unknown}%，inode 已用 ${D_INODE_USED_PCT:-unknown}%"
  echo "时区：${D_TIMEZONE:-unknown}　时间同步：${D_TIMESYNC:-unknown}　DNS：${D_DNS:-unknown}"
  echo "拥塞控制：${D_BBR:-unknown}　队列：${D_QDISC:-unknown}　IPv6：${D_IPV6:-unknown}"
  echo "失败服务：${D_FAILED_SERVICES:-unknown} 个　待重启标记：${D_REBOOT_REQUIRED:-unknown}"
  echo "说明：只能看本机状态，不能测线路和 IP 信誉。"
}

tool_readonly_firewall() {
  tool_detect_refresh
  echo "== 防火墙与暴露检查（只读）=="
  echo "防火墙：${D_FW:-unknown}　规则条数：${D_FW_RULES:-unknown}　入站默认策略：${D_FW_DEFAULT_IN:-unknown}"
  local _ssh_ports_zh _ssh_conf_zh
  case "${D_SSH_PORTS:-unknown}" in unknown|'') _ssh_ports_zh="无法确认" ;; *) _ssh_ports_zh="$D_SSH_PORTS" ;; esac
  case "${D_SSH_PORTS_CONFIDENCE:-unknown}" in
    confirmed) _ssh_conf_zh="已确认：多处证据一致" ;;
    partial) _ssh_conf_zh="部分确认：只有一类证据，动防火墙前请再核对" ;;
    *) _ssh_conf_zh="无法确认：证据不足或冲突，不猜端口" ;;
  esac
  echo "SSH 实际监听端口：$_ssh_ports_zh（$_ssh_conf_zh）"
  echo "本机监听端口：${D_LISTENERS:-unknown}"
  case "${D_LISTENER_DETAIL:-}" in
    ''|none) echo "监听明细：无监听端口。" ;;
    unknown) echo "监听明细：无法确认。" ;;
    *)
      echo "监听明细（协议 地址:端口 进程）："
      printf '%s\n' "$D_LISTENER_DETAIL"
      ;;
  esac
  echo "未知监听端口：${D_UNKNOWN_LISTENERS:-unknown}"
  echo "Docker 发布端口：${D_DOCKER_PUBLISHED:-unknown}"
  echo "说明：本机检查不能证明云安全组已放行；Docker 发布端口可能绕过 UFW 常规规则，要单独看。"
}

tool_readonly_listeners() {
  tool_detect_refresh
  echo "== 端口占用与暴露（只读）=="
  case "${D_LISTENER_DETAIL:-}" in
    ''|none) echo "没有监听端口。" ;;
    unknown)
      if command -v ss >/dev/null 2>&1; then
        ss -tlnp 2>/dev/null || ss -tln 2>/dev/null || echo "无法读取监听表（权限或工具缺失），无法确认。"
      else
        echo "本机监听端口：${D_LISTENERS:-unknown}（没有 ss 命令，明细无法确认）"
      fi
      ;;
    *)
      echo "协议 地址:端口 进程："
      printf '%s\n' "$D_LISTENER_DETAIL"
      ;;
  esac
  echo "未知监听端口：${D_UNKNOWN_LISTENERS:-unknown}"
  echo "说明：0.0.0.0 表示对外监听，127.0.0.1 表示仅本机；本机监听不等于公网一定能连上，云安全组另算。"
}

tool_readonly_failed() {
  tool_detect_refresh
  echo "== 失败服务检查（只读）=="
  echo "失败服务数量：${D_FAILED_SERVICES:-unknown}"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --failed --no-legend --plain 2>/dev/null || echo "无法读取失败服务列表，无法确认。"
  else
    echo "没有 systemctl，无法确认失败服务明细。"
  fi
  echo "说明：服务失败不等于业务一定受影响，要看这个服务是干什么的；这里只看不修。"
}

tool_readonly_apt_diagnose() {
  echo "== 软件源与更新诊断（只读，不自动修复、不换源）=="
  if command -v dpkg >/dev/null 2>&1; then
    echo "-- dpkg 审计（有输出说明有包状态异常）--"
    dpkg --audit 2>/dev/null || echo "dpkg --audit 执行失败，无法确认。"
  else
    echo "没有 dpkg，这台机器可能不是 Debian 系，无法确认。"
  fi
  echo "-- 软件源文件 --"
  local f
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] && echo "$f"
  done
  echo "-- 更新锁 --"
  if [ -n "${D_APT_BUSY:-}" ]; then
    echo "apt 是否被占用：${D_APT_BUSY}"
  elif command -v fuser >/dev/null 2>&1; then
    if fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then
      echo "dpkg 锁被占用：有别的 apt/dpkg 正在运行，先等它结束。"
    else
      echo "dpkg 锁未被占用。"
    fi
  else
    echo "无法确认 apt 锁状态（没有 fuser）。"
  fi
  echo "说明：诊断不等于自动修复；apt update 的具体报错要看实际输出，这里不联网、不改源。"
}

tool_readonly_dns_cert() {
  local domain="${1:-}"
  if [ -z "$domain" ]; then
    if ! tool_is_tty; then
      echo "域名与证书检查需要一个域名：vpsdazi run dns-cert <域名>。非交互终端下不提问。" >&2
      return 2
    fi
    _tool_prompt '输入要检查的域名（例如 example.com）：'
    IFS= read -r domain || return 2
  fi
  case "$domain" in
    ''|*[!A-Za-z0-9.-]*|.*|*..*|-*|*-)
      echo "域名格式不对：$domain" >&2
      return 2
      ;;
  esac
  echo "== 域名与证书检查：$domain（只读联网查询）=="
  echo "-- 解析结果 --"
  if command -v getent >/dev/null 2>&1; then
    getent hosts "$domain" || echo "本机解析不到这个域名（可能没解析记录，也可能 DNS 出问题），无法确认是哪一种。"
  else
    echo "没有 getent，无法确认解析结果。"
  fi
  echo "-- 443 证书 --"
  if command -v openssl >/dev/null 2>&1; then
    local cert
    cert=$(printf '' | timeout 12 openssl s_client -connect "$domain:443" -servername "$domain" 2>/dev/null \
      | openssl x509 -noout -subject -issuer -dates 2>/dev/null) || cert=""
    if [ -n "$cert" ]; then
      printf '%s\n' "$cert"
    else
      echo "连不上 $domain:443 或拿不到证书，无法确认证书状态（可能没开 HTTPS、被防火墙挡、或解析不对）。"
    fi
  else
    echo "没有 openssl，无法确认证书。"
  fi
  echo "说明：这里只能看，不能替你改域名商的解析设置。"
}

tool_readonly_nat_ipv6() {
  tool_detect_refresh
  echo "== NAT 与 IPv6 诊断（只读，不改网络）=="
  echo "NAT 证据状态：${D_NAT_STATE:-unknown}（none=本机未见 NAT 规则证据，present=见 NAT 规则，unknown=无法确认）"
  echo "IPv6 四状态：有地址=${D_IPV6:-unknown} 全球单播=${D_IPV6_GLOBAL:-unknown} 默认路由=${D_IPV6_ROUTE:-unknown} 实际可达=未测（需外部连接验证）"
  echo "虚拟化：${D_VIRT:-unknown}　防火墙：${D_FW:-unknown}　Docker 发布：${D_DOCKER_PUBLISHED:-unknown}"
  case "${D_NAT_STATE:-unknown}" in
    present) echo "判断：本机存在 NAT 规则，端口转发/映射可能影响入站；外部映射端口本机看不到，改 SSH/防火墙前先确认服务商映射。" ;;
    none) echo "判断：本机未见 NAT 规则证据，但服务商侧端口映射（如 NAT 小鸡）在本机不可见，不能据此断定公网直达。" ;;
    *) echo "判断：NAT 状态无法确认，不自动改 SSH 端口/防火墙默认策略，先确认服务商是独立 IP 还是端口映射。" ;;
  esac
  if [ "${D_IPV6_GLOBAL:-unknown}" = "yes" ] && [ "${D_IPV6_ROUTE:-unknown}" = "no" ]; then
    echo "IPv6 提示：有全局地址没默认路由，出网大概率不通，先查网关/路由配置。"
  elif [ "${D_IPV6_GLOBAL:-unknown}" = "no" ]; then
    echo "IPv6 提示：没有全局地址，可能是服务商没分配或系统没启用，本机定不了是哪种。"
  elif [ "${D_IPV6_GLOBAL:-unknown}" = "yes" ] && [ "${D_IPV6_ROUTE:-unknown}" = "yes" ]; then
    echo "IPv6 提示：地址与默认路由都在，本机段齐了；不通再查防火墙、DNS 与外部路径。"
  else
    echo "IPv6 提示：地址/路由状态无法确认，先拿到确切状态再判断。"
  fi
  echo "说明：只读诊断不改配置；云安全组与服务商映射外部不可见，明确标无法确认不猜。"
}

tool_backup_list() {
  local dir=""
  if declare -F state_dir >/dev/null 2>&1; then
    dir="$(state_dir)/backups"
  elif [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
    dir="$VPSDAZI_STATE_DIR/backups"
  else
    dir="${XDG_STATE_HOME:-$HOME/.local/state}/vpsdazi/backups"
  fi
  echo "== 本机配置备份 =="
  echo "备份目录：$dir"
  if [ -d "$dir" ]; then
    local found=0 entry
    for entry in "$dir"/*; do
      [ -e "$entry" ] || continue
      found=1
      echo "  $entry"
    done
    [ "$found" -eq 1 ] || echo "  （暂无备份）"
  else
    echo "  （暂无备份：搭子还没有改过配置，或备份目录还没建）"
  fi
  echo "说明：本机副本不是异地容灾，机器坏了备份也跟着没；重要数据另做异地备份。"
}

# ---------- 发行版包工具：htop/ncdu/mtr/iperf3/rsync/vnstat ----------

tool_pkg_for() {
  case "$1" in
    mtr) echo "mtr-tiny" ;;
    *) echo "$1" ;;
  esac
}

_tool_run_pkg_tool_inner() {
  local id="$1"; shift
  if ! tool_is_tty; then
    echo "$id 是交互式工具，需要在终端里运行；当前不是交互终端，已拒绝执行。" >&2
    return 2
  fi
  if ! command -v "$id" >/dev/null 2>&1; then
    local pkg
    pkg=$(tool_pkg_for "$id")
    echo "本机还没有 $id（发行版包 $pkg），安装必要组件后运行。"
    if ! tool_apt_install_silent "$pkg"; then
      echo "安装 $pkg 失败，未运行 $id。" >&2
      return 1
    fi
    if ! command -v "$id" >/dev/null 2>&1; then
      echo "装完仍找不到 $id，未运行。" >&2
      return 1
    fi
    tool_history run "$id installed pkg=$pkg"
  fi
  # 参数透传给原生工具（ncdu 除外：固定只读扫描，不透传删除参数；
  # rsync 删除类参数在下面单独危险确认）。
  # 需要目标参数的工具：没给参数就问，给了就透传
  case "$id" in
    ncdu)
      if [ "$#" -ne 0 ]; then echo '请在 ncdu 原生界面查看，搭子不透传删除参数。'; return 2; fi
      set -- -r -x / ;;
    mtr)
      if [ "$#" -eq 0 ]; then
        local host=""
        _tool_prompt '输入要持续探测的目标（域名或 IP）：'
        IFS= read -r host || return 2
        case "$host" in
          ''|*[!A-Za-z0-9.:\[\]-]*)
            echo "目标格式不对：$host" >&2; return 2 ;;
        esac
        case "$host" in -*) echo "无效目标。"; return 2;; esac
        set -- "$host"
      fi
      ;;
    iperf3)
      if [ "$#" -eq 0 ]; then
        local server=""
        _tool_prompt '输入对端 iperf3 服务端地址（对端要先跑 iperf3 -s，可写 IP:端口或 IP 端口）：'
        IFS= read -r server || return 2
        server=$(printf '%s' "$server" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/[[:space:]][[:space:]]*/:/')
        case "$server" in
          ''|-*|*[!A-Za-z0-9.:\[\]-]*)
            echo "地址格式不对：$server" >&2; return 2 ;;
        esac
        # [IPv6]:端口 拆 -p；IP:端口 拆 -p（裸 IPv6 多冒号不拆）
        case "$server" in
          \[*\]:*)
            local _h="${server%%\]:*}" _p="${server##*\]:}"
            _h="${_h#[}"
            case "$_p" in ''|*[!0-9]*) echo "端口不对：$_p" >&2; return 2 ;; esac
            set -- -c "$_h" -p "$_p" ;;
          \[*\]) set -- -c "$(printf '%s' "$server" | tr -d '[]')" ;;
          *:*)
            local _h="${server%:*}" _p="${server##*:}"
            case "$_h" in *:*) set -- -c "$server" ;;
              *) case "$_p" in ''|*[!0-9]*) echo "端口不对：$_p" >&2; return 2 ;; esac
                 set -- -c "$_h" -p "$_p" ;;
            esac ;;
          *) set -- -c "$server" ;;
        esac
      else
        for _ia in "$@"; do case "$_ia" in -s|--server|-D|--daemon|-[!-]*s*|-[!-]*D*) echo "拒绝：iperf3 服务端/守护参数 $_ia 不透传（5201 无鉴权）。" >&2; return 2 ;; esac; done
        case "${1:-}" in
          -c)
            # -c host [-p port] 原样保留其余已校验参数，不丢弃
            case "${2:-}" in ''|-*) echo "iperf3 -c 后缺服务端地址。" >&2; return 2 ;; esac
            ;;
          -*) echo "拒绝：iperf3 参数 $1 不透传（防 -s 裸奔服务端/任意参数）。用法：vpsdazi run iperf3 [IP:端口]" >&2; return 2 ;;
          \[*\]:*)
            local _h2="${1%%\]:*}" _p2="${1##*\]:}"; _h2="${_h2#[}"
            case "$_p2" in ''|*[!0-9]*) echo "端口不对：$_p2" >&2; return 2 ;; esac
            set -- -c "$_h2" -p "$_p2" ;;
          \[*\]) set -- -c "$(printf '%s' "$1" | tr -d '[]')" ;;
          *:*)
            local _h2="${1%:*}" _p2="${1##*:}"
            case "$_h2" in *:*) set -- -c "$1" ;;
              *) case "$_p2" in ''|*[!0-9]*) echo "端口不对：$_p2" >&2; return 2 ;; esac
                 set -- -c "$_h2" -p "$_p2" ;;
            esac ;;
          *) set -- -c "$1" ;;
        esac
      fi
      ;;
    rsync)
      if [ "$#" -eq 0 ]; then
        # 数字交互向导：默认先预览、不删除目标文件
        if ! tool_is_tty; then
          echo "rsync 需要源和目标参数，例如：vpsdazi run rsync -av /源目录/ user@主机:/目标目录/"
          return 2
        fi
        echo "文件同步与迁移 · rsync（默认先预览；会新增并更新目标已有文件，不删除目标多余文件）"
        _tool_option 1 '本机目录备份（预览后确认同步）' '' plain
        _tool_option 2 '预览同步差异（只看不动）' '' plain
        _tool_option 0 '返回' '' plain
        local rchoice rsrc rdst
        _tool_prompt '请选择 [0-2]（回车默认 0，返回）：'
        IFS=$' \t' read -r rchoice || return 2
        case "$rchoice" in
          1|2) ;;
          *) echo "已返回，没有运行 rsync。"; return 2 ;;
        esac
        _tool_prompt '源目录（例如 /srv/data/）：'
        IFS= read -r rsrc || return 2
        _tool_prompt '目标目录（例如 /backup/data/ 或 user@主机:/backup/data/）：'
        IFS= read -r rdst || return 2
        case "$rsrc" in ''|-*) echo "源目录不合法：$rsrc" >&2; return 2 ;; esac
        case "$rdst" in ''|-*) echo "目标目录不合法：$rdst" >&2; return 2 ;; esac
        echo "先预览差异（rsync -av -n，只看不动；清单含将新增和将更新覆盖的文件，不含删除）："
        if ! tool_run_tty rsync -av -n -- "$rsrc" "$rdst"; then
          echo "预览失败，没有同步。" >&2; return 1
        fi
        if [ "$rchoice" = "2" ]; then
          echo "预览完成，没有改动任何文件。"
          tool_history run "rsync preview exit=0"
          return 0
        fi
        tool_require_fn confirm_yes "rsync 同步" || return 1
        if ! confirm_yes "预览如上，确认同步吗？（会新增并更新覆盖目标已有文件，不删除目标多余文件）"; then
          echo "已取消，没有同步。"; return 2
        fi
        tool_run_tty rsync -av -- "$rsrc" "$rdst"
        local rrc=$?
        tool_history run "rsync wizard exit=$rrc"
        return "$rrc"
      fi
      local arg
      for arg in "$@"; do
        case "$arg" in
          -e|-[!-]*e*|--rsh|--rsh=*|-e*|--rsync-path|--rsync-path=*|--daemon|--config|--config=*|--password-file|--password-file=*|--write-batch|--write-batch=*|--only-write-batch|--only-write-batch=*|--read-batch|--read-batch=*|--filter|--filter=*|--exclude-from|--exclude-from=*|--files-from|--files-from=*|-M|--remote-option|--remote-option=*|--write-devices|--copy-devices)
            echo "拒绝：rsync 参数 $arg 可执行任意命令或改配置（-e/--rsh 等），搭子不透传。要用请自己在终端直接跑 rsync 并自担风险。" >&2
            return 2 ;;
          --delete|--delete-*|--remove-source-files|--remove-sent-files|--del)
            tool_require_fn confirm_danger "rsync 删除同步" || return 1
            if ! confirm_danger "参数里有 $arg：目标端多余文件会被删除（或源文件传完被删）。确认已经用 -n 预览过并继续吗？"; then
              echo "已取消，没有运行 rsync。"
              return 2
            fi
            ;;
          --force|--inplace|--append|--append-verify|--partial-dir|--partial-dir=*|--temp-dir|--temp-dir=*|--backup-dir|--backup-dir=*|--link-dest|--link-dest=*|--copy-dest|--copy-dest=*|--compare-dest|--compare-dest=*|--chmod|--chmod=*|--chown|--chown=*|--usermap|--usermap=*|--groupmap|--groupmap=*)
            tool_require_fn confirm_danger "rsync 覆盖/改权限同步" || return 1
            if ! confirm_danger "参数里有 $arg：会改变覆盖方式或目标文件权限/属主（不等于删除多余文件）。确认已经用 -n 预览过并继续吗？"; then
              echo "已取消，没有运行 rsync。"
              return 2
            fi
            ;;
          # --ignore-existing/--existing 只缩小更新范围，不删除、不扩大覆盖，不单独危险确认
        esac
      done
      ;;
  esac
  if [ "$id" = vnstat ]; then
    # vnstat 装包后还要启用记账服务并建数据库，否则直接报错；
    # 选了就自动启用，再显示统计（刚启用时数据从现在开始积累）。
    local vnstat_dir; vnstat_dir=$(tool_sysroot_path /var/lib/vnstat)
    if command -v systemctl >/dev/null 2>&1; then
      tool_systemctl enable --now vnstat >/dev/null 2>&1 || true
    fi
    if [ ! -d "$vnstat_dir" ]; then
      mkdir -p "$vnstat_dir" 2>/dev/null || true
      if [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
        chown vnstat:vnstat "$vnstat_dir" 2>/dev/null || echo "警告：vnstat 数据目录属主设置失败（应为 vnstat:vnstat），记账可能写不进数据库。" >&2
        [ "$(stat -c %U "$vnstat_dir" 2>/dev/null)" = "vnstat" ] || echo "警告：vnstat 数据目录属主回读不是 vnstat，请手动 chown vnstat:vnstat $vnstat_dir。" >&2
      fi
      tool_systemctl restart vnstat >/dev/null 2>&1 || true
    fi
    echo "提示：vnstat 刚启用时历史为空、要等几分钟才有第一条记录；看不到数据先等一会儿再查，不是坏了。指定网卡看：vnstat -i 网卡名（网卡名用 ip -br link 查）。"
    if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] || { systemctl is-enabled vnstat >/dev/null 2>&1 && [ "$(systemctl is-active vnstat 2>/dev/null)" = "active" ]; }; then
      echo "vnstat 记账服务已启用并验证运行（is-active），流量从现在开始统计；刚装时历史数据为空属正常。"
    else
      echo "警告：vnstat 服务未验证运行（is-active=$(systemctl is-active vnstat 2>/dev/null || echo unknown)），不要当成已记账。排查：systemctl status vnstat；journalctl -u vnstat -n 50" >&2
    fi
  fi
  echo "运行：$id $*"
  tool_exit_hint "$id"
  tool_run_tty "$id" "$@"
  local rc=$?
  tool_history run "$id exit=$rc"
  return "$rc"
}

# 发行版包工具入口：iperf3 独立入口同样走守护（装包可能启用
# 5201 守护服务，与 tcpfit 入口同一口径）：begin 在装包之前，
# 内层任何返回路径（装包失败/参数拒绝/运行结束）都 end 收尾；
# 客户端本身成功但守护清理未确认时整体返回失败，不假成功。
tool_run_pkg_tool() {
  # 非交互终端内层直接拒绝、不会装包，不需要 guard 收尾输出
  if [ "${1:-}" != "iperf3" ] || ! tool_is_tty; then
    _tool_run_pkg_tool_inner "$@"
    return $?
  fi
  tool_iperf3_guard_begin
  _tool_run_pkg_tool_inner "$@"
  local _rc=$? _guard_rc=0
  tool_iperf3_guard_end; _guard_rc=$?
  if [ "$_rc" -eq 0 ] && [ "$_guard_rc" -ne 0 ]; then return 1; fi
  return "$_rc"
}

# ---------- 官方入口登记表 ----------
# 5.1.0：外部脚本一律官方最推荐命令原样、最新版、不锁版本、不加
# 隐私/受限参数。单一数据源 catalog/locks.tsv（文件名沿用）：
# id/kind/repo/latest/官方入口URL/空/官方交互选择符/空/impact/arch。
# - ipquality/netquality/hardwarequality：Check.Place 交互入口 -I/-N/-H。
# - tcpquality：官方 runTcpQuality.sh 无参；nodequality：run.NodeQuality.com 无参。
# - xui/sui：官方 install.sh 无参装最新版；tcpfit：官方 tcpfit.sh 无参进菜单。
# - warp/unlock-media/yabs：官方 menu.sh/check.sh/yabs.sh 无参。
# - 二进制：官方 releases/latest（{tag}/{version} 运行时解析最新版）；
#   speedtest 官网按版本命名文件、无 latest 别名，登记官方当前版包。
# 已装工具仍进原生菜单、危险确认保留、依赖只补必要（见 tool_dep_spec）。
LOCKS_FILE="${LOCKS_FILE:-${VPSDAZI_HOME:-.}/catalog/locks.tsv}"
tool_lock_field() {
  # $1=id $2=字段 repo|commit|path|sha256|args|env|impact|kind|version|url
  local col
  case "$2" in
    kind) col=2 ;; repo) col=3 ;; commit|version) col=4 ;; path|url) col=5 ;;
    sha256) col=6 ;; args) col=7 ;; env) col=8 ;; impact) col=9 ;; *) echo ""; return 0 ;;
  esac
  awk -F'\t' -v id="$1" -v c="$col" '!/^#/ && $1==id{print $c; exit}' "$LOCKS_FILE" 2>/dev/null
}
# 二进制官方最新版 URL：{tag}/{version} 按 releases/latest 解析；
# 解析失败输出空（调用方如实报错，不退回旧版）。输出 url<TAB>（第二列沿用旧接口，恒空）
tool_lock_binary() { # $1=id $2=arch
  local line repo url tag version
  line=$(awk -F'\t' -v id="$1" -v a="$2" '!/^#/ && $1==id && $2=="binary" && $10==a{print $3"\t"$5; exit}' "$LOCKS_FILE" 2>/dev/null)
  repo=$(printf '%s' "$line" | cut -f1); url=$(printf '%s' "$line" | cut -f2)
  [ -n "$url" ] || return 0
  case "$url" in
    *'{tag}'*|*'{version}'*)
      command -v curl >/dev/null 2>&1 || return 0
      tag=$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 30 \
        "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
      case "$tag" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
      version="${tag#v}"
      url=${url//\{tag\}/$tag}; url=${url//\{version\}/$version}
      ;;
  esac
  printf '%s\t\n' "$url"
}

# ---------- 依赖自动补齐 ----------
# 用户选了工具即视为同意装其必要依赖：缺什么 apt 静默装什么（-y -qq、
# noninteractive），不再弹确认。只补跑官方入口真正需要的发行版包：
# xykt 系的 dig/jq 等是其脚本硬依赖；安装器类（xui/sui/tcpfit 等）
# 自带依赖处理，只补 curl 取入口。
tool_dep_spec() { # $1=id -> "命令:包名 ..."（命令缺失才装对应包）
  case "$1" in
    ipquality) echo "curl:curl jq:jq bc:bc nc:netcat-openbsd dig:bind9-dnsutils ip:iproute2" ;;
    unlock-media) echo "curl:curl uuidgen:uuid-runtime openssl:openssl grep:grep" ;;
    warp) echo "curl:curl wget:wget ping:iputils-ping ip:iproute2 systemctl:systemd" ;;
    netquality) echo "curl:curl jq:jq bc:bc convert:imagemagick mtr:mtr-tiny iperf3:iperf3 stun:stun-client free:procps" ;;
    hardwarequality) echo "curl:curl jq:jq bc:bc tar:tar dmidecode:dmidecode sensors:lm-sensors lspci:pciutils lscpu:util-linux smartctl:smartmontools fio:fio" ;;
    tcpquality|nodequality|tcpfit|xui|sui|yabs) echo "curl:curl" ;;
    nexttrace) echo "curl:curl" ;;
    acme) echo "curl:curl openssl:openssl socat:socat crontab:cron tar:tar" ;;
    speedtest) echo "curl:curl tar:tar" ;;
    overview|listeners|firewall-check|nat-ipv6) echo "ss:iproute2 ip:iproute2" ;;
    caddy) echo "curl:curl tar:tar useradd:passwd runuser:util-linux ss:iproute2" ;;
    ddns) echo "curl:curl tar:tar ss:iproute2" ;;
    ecs|nezha|rclone) echo "curl:curl unzip:unzip" ;;
    restic) echo "curl:curl bunzip2:bzip2" ;;
    *) echo "" ;;
  esac
}

tool_dep_present() { command -v "$1" >/dev/null 2>&1; }

# apt 静默安装：$@=包名。root 直装；非 root 有 sudo 走 sudo（可能问
# sudo 密码，那是系统认证不是搭子确认）；两者都没有如实报错不假装。
tool_apt_install_silent() {
  local IFS=$' \t\n'
  [ "$#" -gt 0 ] || return 0
  if [ "${VPSDAZI_TEST_MODE:-}" = 1 ]; then
    echo "隔离测试：模拟依赖安装 $*"; return 0
  fi
  local SUDO=""
  if [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    if command -v sudo >/dev/null 2>&1; then echo "装依赖需要管理员权限，将用 sudo（可能问密码）。"; SUDO="sudo"
    else echo "装依赖需要 root 且没有 sudo：请先 sudo -i 再运行。" >&2; return 1; fi
  fi
  command -v apt-get >/dev/null 2>&1 || return 1
  local dir log preview
  if ! declare -F state_ensure_dir >/dev/null 2>&1 && [ -f "${VPSDAZI_HOME:-}/core/state.sh" ]; then
    # shellcheck source=/dev/null
    . "$VPSDAZI_HOME/core/state.sh"
  fi
  if ! declare -F confirm_danger >/dev/null 2>&1 && [ -f "${VPSDAZI_HOME:-}/core/exec.sh" ]; then
    # shellcheck source=/dev/null
    . "$VPSDAZI_HOME/core/exec.sh"
  fi
  dir=$(state_ensure_dir) || return 1
  [ ! -L "$dir/logs" ] || return 1
  mkdir -p "$dir/logs" || return 1
  chmod 700 "$dir/logs" || return 1
  log=$(mktemp "$dir/logs/deps.XXXXXX") || return 1
  chmod 600 "$log" || return 1
  echo "正在自动补齐缺少的组件：$*（选了工具就直接装好再运行，不再单独确认）"
  echo '正在刷新软件源……'
  if ! LC_ALL=C $SUDO apt-get -o DPkg::Lock::Timeout=60 -o APT::Update::Error-Mode=any update >"$log" 2>&1; then
    tail -n 8 "$log" >&2; echo "软件源更新失败：$log" >&2; return 1
  fi
  local preview_rc
  preview=$(LC_ALL=C apt-get -s install --no-remove --no-install-recommends "$@" 2>&1); preview_rc=$?
  printf '%s\n' "$preview" >> "$log"
  if [ "$preview_rc" -ne 0 ]; then
    printf '%s\n' "$preview" | tail -n 8 >&2
    echo "依赖模拟安装失败（apt-get -s 退出码 $preview_rc），未真正安装。详情：$log" >&2
    return 1
  fi
  echo "依赖计划（只新装缺失、不升级已有包）："
  printf '%s\n' "$preview" | grep -E '^Inst ' | head -20 || true
  # 用户选了工具即同意装其依赖：直接自动安装，不再弹 y 确认，
  # 避免回车取消后工具跑不起来。预览已写入日志，--no-remove 保证不删包。
  if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l $SUDO apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install --no-remove --no-install-recommends -y "$@" >>"$log" 2>&1; then
    tail -n 8 "$log" >&2; echo "依赖安装失败：$log" >&2; return 1
  fi
  echo '依赖安装完成。'
}
# 运行外部工具前补齐其依赖；装完仍缺则中止并说清缺什么，不进上游卡确认。
tool_ensure_deps() { # $1=id
  local IFS=$' \t\n' spec pair cmd pkg missing_pkgs="" missing_cmds=""
  spec=$(tool_dep_spec "$1")
  [ -n "$spec" ] || return 0
  for pair in $spec; do
    cmd="${pair%%:*}"; pkg="${pair##*:}"
    if ! tool_dep_present "$cmd"; then
      missing_cmds="$missing_cmds $cmd"
      case " $missing_pkgs " in
        *" $pkg "*) ;;
        *) missing_pkgs="$missing_pkgs $pkg" ;;
      esac
    fi
  done
  [ -n "$missing_pkgs" ] || return 0
  echo "$1 缺少命令：$missing_cmds，正在自动补齐后继续运行。"
  # shellcheck disable=SC2086 # missing_pkgs 是本函数拼的包名列表，按空格拆
  if ! tool_apt_install_silent $missing_pkgs; then
    echo "依赖补齐失败，未运行 $1。手动补：apt-get install -y$missing_pkgs" >&2
    return 1
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then return 0; fi
  missing_cmds=""
  for pair in $spec; do
    cmd="${pair%%:*}"
    tool_dep_present "$cmd" || missing_cmds="$missing_cmds $cmd"
  done
  if [ -n "$missing_cmds" ]; then
    echo "装完仍缺命令：$missing_cmds，未运行 $1（包可能装失败或命令不在 PATH）。" >&2
    return 1
  fi
  echo "依赖已补齐。"
  return 0
}

tool_sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo ""
  fi
}

# 系统路径前缀：测试模式 + SYSROOT 时加前缀（与 exec.sh 约定一致）。
# 严格校验：拒 / 本身、拒 .. 段、SYSROOT 须绝对且非 /、目标已有部分
# 若软链接指向 SYSROOT 外则阻断（.blocked），防测试写穿到真实系统。
tool_sysroot_path() {
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_SYSROOT:-}" ]; then
    local root="${VPSDAZI_SYSROOT%/}" target probe
    case "$root" in /*) ;; *) printf '%s/.blocked\n' "$root"; return 0 ;; esac
    [ "$root" = "/" ] && { printf '/.blocked\n'; return 0; }
    case "$1" in /) printf '%s/.blocked\n' "$root"; return 0 ;; /*) ;; *) printf '%s/.blocked\n' "$root"; return 0 ;; esac
    case "/$1/" in */../*) printf '%s/.blocked\n' "$root"; return 0 ;; esac
    target="$root$1"
    probe="$target"
    while [ "$probe" != "$root" ] && [ "$probe" != "/" ]; do
      if [ -L "$probe" ]; then
        local resolved; resolved=$(readlink -f "$probe" 2>/dev/null || echo "")
        case "$resolved" in "$root"|"$root"/*) ;; *) printf '%s/.blocked\n' "$root"; return 0 ;; esac
        break
      fi
      probe=$(dirname "$probe")
    done
    printf '%s\n' "$target"; return 0
  fi
  printf '%s\n' "$1"
}
# 测试模式服务操作模拟：只记录不真动 systemd
tool_systemctl() {
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    echo "隔离测试：模拟 systemctl $*"
    case "$*" in *"is-active"*) echo "${VPSDAZI_TEST_SERVICE_STATE:-inactive}" ;; esac
    return 0
  fi
  systemctl "$@"
}

# ---------- 3x-ui 管理中心 ----------
# li 以 3x-ui 为主：已装默认进状态管理，绝不覆盖安装；未装才突出安装。
# 只读项（状态/端口/安全/更新检查）不改系统；服务启停、备份、恢复、
# 安装都要确认并说明影响。确认不了的一律明说「无法确认」，不猜。

tool_xui_installed() {
  local dir db
  dir=$(tool_sysroot_path /usr/local/x-ui)
  db=$(tool_sysroot_path /etc/x-ui/x-ui.db)
  [ -d "$dir" ] && return 0
  [ -f "$db" ] && return 0
  command -v x-ui >/dev/null 2>&1 && return 0
  return 1
}

tool_xui_state_base() {
  if declare -F state_dir >/dev/null 2>&1; then
    state_dir
  elif [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
    printf '%s\n' "$VPSDAZI_STATE_DIR"
  elif [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then
    printf '%s\n' "/var/lib/vpsdazi"
  else
    printf '%s\n' "${XDG_STATE_HOME:-$HOME/.local/state}/vpsdazi"
  fi
}

tool_xui_sudo_hint() {
  # 不推荐 sudo 家目录脚本（root 运行用户可写代码，搭子会拒绝）；
  # 系统级安装到 /usr/local 后 sudo -i 后运行 vpsdazi。
  case "${VPSDAZI_HOME:-}" in
    /usr/local/*) echo "需要管理员权限：先 sudo -i 切管理员，再运行 vpsdazi 重新运行。" >&2 ;;
    *) echo "需要管理员权限。不要 sudo 家目录里的脚本；用 root 重跑一行安装装到 /usr/local，之后先 sudo -i 切管理员，再运行 vpsdazi。" >&2 ;;
  esac
}

tool_xui_version() {
  # 只认本机二进制 -v 的输出；拿不到就说无法确认。
  local bin out
  bin=$(tool_sysroot_path /usr/local/x-ui/x-ui)
  if [ -x "$bin" ]; then
    if command -v timeout >/dev/null 2>&1; then
      out=$(timeout 3 "$bin" -v 2>/dev/null | head -n 1) || out=""
    else
      out=$("$bin" -v 2>/dev/null | head -n 1) || out=""
    fi
    case "$out" in
      *[0-9]*.[0-9]*) printf '%s\n' "$out"; return 0 ;;
    esac
  fi
  printf '%s\n' "无法确认"
}

tool_xui_service_state() {
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    printf '%s\n' "${VPSDAZI_TEST_XUI_STATE:-无法确认（测试模式不查真实服务）}"
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1; then
    local st
    st=$(systemctl is-active x-ui 2>/dev/null) || st=""
    if [ -n "$st" ]; then
      printf '%s\n' "$st"
    else
      printf '%s\n' "无法确认（服务名可能不同或无权限）"
    fi
  else
    printf '%s\n' "无法确认（没有 systemctl）"
  fi
}

# 监听明细：复用 detect 的 D_LISTENER_DETAIL（proto 地址:端口 进程），
# 没有就现场 ss。输出可能为空，调用方按无法确认处理。
tool_xui_listener_lines() {
  tool_detect_refresh
  if [ -n "${D_LISTENER_DETAIL:-}" ] && [ "$D_LISTENER_DETAIL" != "unknown" ] \
     && [ "$D_LISTENER_DETAIL" != "none" ]; then
    printf '%s\n' "$D_LISTENER_DETAIL"
    return 0
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && command -v ss >/dev/null 2>&1; then
    ss -tlnp 2>/dev/null | tail -n +2 || true
  fi
}

tool_xui_status() {
  echo "== 3x-ui 运行状态（只读，不改配置）=="
  if tool_xui_installed; then
    echo "安装状态：已安装（$(tool_sysroot_path /usr/local/x-ui)）"
  else
    echo "安装状态：未检测到（$(tool_sysroot_path /usr/local/x-ui) 不存在、无 x-ui 命令、无数据库）"
  fi
  echo "版本：$(tool_xui_version)（官方最新版以 install.sh 当场安装为准）"
  echo "面板服务 x-ui：$(tool_xui_service_state)"
  local lines panel xray
  lines=$(tool_xui_listener_lines)
  panel=$(printf '%s\n' "$lines" | grep -E 'x-ui' | grep -v 'xray' || true)
  xray=$(printf '%s\n' "$lines" | grep -E 'xray' || true)
  echo "面板进程监听："
  if [ -n "$panel" ]; then printf '%s\n' "$panel" | sed 's/^/  /';
  else echo "  没看到（面板可能没在运行，或无权限看进程名），无法确认面板端口。"; fi
  echo "Xray 业务进程监听："
  if [ -n "$xray" ]; then printf '%s\n' "$xray" | sed 's/^/  /';
  else echo "  没看到（可能没有启用的入站，或无权限看进程名），无法确认业务端口。"; fi
  local db
  db=$(tool_sysroot_path /etc/x-ui/x-ui.db)
  if [ -f "$db" ]; then
    echo "数据库：$db 存在（大小 $(wc -c < "$db" 2>/dev/null || echo 无法确认) 字节）"
  else
    echo "数据库：没找到 $db，无法确认（可能装在别的位置）。"
  fi
  echo "最近日志摘要（x-ui 服务，最多 20 行）："
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    echo "  测试模式不读真实日志，无法确认。"
  elif command -v journalctl >/dev/null 2>&1; then
    journalctl -u x-ui -n 20 --no-pager 2>/dev/null | tail -n 20 \
      || echo "  读不到日志（无权限或服务名不同），无法确认。"
  else
    echo "  没有 journalctl，无法确认。"
  fi
  echo "说明：本机状态不能证明公网能连上，云安全组和域名解析另算。"
}

tool_xui_ports() {
  echo "== 3x-ui 端口检查（只读，面板端口与业务端口分开看）=="
  local lines panel xray
  lines=$(tool_xui_listener_lines)
  panel=$(printf '%s\n' "$lines" | grep -E 'x-ui' | grep -v 'xray' || true)
  xray=$(printf '%s\n' "$lines" | grep -E 'xray' || true)
  echo "面板端口（x-ui 进程监听，管理入口，要保护好）："
  if [ -n "$panel" ]; then printf '%s\n' "$panel" | sed 's/^/  /';
  else echo "  无法确认：没看到 x-ui 进程监听（没运行或无权限看进程名）。"; fi
  echo "业务端口（Xray 进程监听，节点入站）："
  if [ -n "$xray" ]; then printf '%s\n' "$xray" | sed 's/^/  /';
  else echo "  无法确认：没看到 Xray 进程监听（可能没有启用的入站，或无权限）。"; fi
  echo "防火墙：${D_FW:-unknown}（规则 ${D_FW_RULES:-unknown} 条，入站默认 ${D_FW_DEFAULT_IN:-unknown}）"
  echo "说明：0.0.0.0 / [::] 是对外监听，127.0.0.1 仅本机；本机在监听不等于公网放行，"
  echo "云安全组要单独核对，这里无法确认。面板端口和业务端口不要混为一谈。"
}

tool_xui_security() {
  echo "== 3x-ui 安全检查（只读）=="
  echo "本机版本：$(tool_xui_version)；升级走官方 install.sh 最新版。"
  echo "  版本是否最新这里不下结论，用菜单 8 更新检查联网核对；太旧的版本先备份再升级。"
  local lines panel
  lines=$(tool_xui_listener_lines)
  panel=$(printf '%s\n' "$lines" | grep -E 'x-ui' | grep -v 'xray' || true)
  if [ -z "$panel" ]; then
    echo "面板入口暴露：无法确认（没看到面板监听，可能没运行或无权限看进程名）。"
  elif printf '%s\n' "$panel" | grep -qE '0\.0\.0\.0:|\[::\]:|\*:|:::'; then
    echo "面板入口暴露：面板在对外监听（0.0.0.0/[::]）。这不等于一定公网可达，"
    echo "  还要看防火墙和云安全组；但只要放行，公网就能摸到登录页，必须强密码+2FA，"
    echo "  更好是只绑本机/走隧道，或面板走 HTTPS 并改随机路径。"
  else
    echo "面板入口暴露：面板监听看起来仅限本机或指定地址："
    printf '%s\n' "$panel" | sed 's/^/  /'
    echo "  云安全组是否放行这里无法确认。"
  fi
  echo "2FA 是否开启：无法确认（搭子不读面板数据库里的账号设置）。请登录面板到设置里核对，没开就开。"
  echo "面板密码强度：无法确认（搭子不读密码）。请确认不是默认/弱口令，访问路径不是默认路径。"
  local db perm
  db=$(tool_sysroot_path /etc/x-ui/x-ui.db)
  if [ -f "$db" ]; then
    perm=$(stat -c '%a' "$db" 2>/dev/null || stat -f '%Lp' "$db" 2>/dev/null || echo "无法确认")
    echo "数据库文件权限：$perm（$db，含账号与节点配置，不应让其他用户可读）"
  else
    echo "数据库文件：没找到 $db，无法确认权限。"
  fi
  echo "提醒：升级、改端口、动防火墙前，先用菜单 6 备份；备份文件含敏感信息，不要外发。"
}

tool_xui_service_manage() {
  echo "== 3x-ui 服务管理（systemctl x-ui）=="
  echo "当前状态：$(tool_xui_service_state)"
  _tool_option 1 '启动面板服务（面板和业务节点一起恢复）' '' plain
  _tool_option 2 '停止面板服务（面板打不开，已连接的业务节点也会中断）' danger plain
  _tool_option 3 '重启面板服务（面板和业务节点短暂中断，连接会断开重连）' '' plain
  _tool_option 0 '返回' '' plain
  local choice action=""
  _tool_prompt '请选择 [0-3]（回车默认 0，返回）：'
  IFS=$' \t' read -r choice || return 2
  case "$choice" in
    1) action="start" ;;
    2) action="stop" ;;
    3) action="restart" ;;
    0|"") echo "已返回，没有操作服务。"; return 0 ;;
    *) echo "没看懂「$choice」，没有操作服务。" >&2; return 2 ;;
  esac
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    echo "测试模式：本会执行 systemctl $action x-ui，未真正执行。"
    return 0
  fi
  if [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    tool_xui_sudo_hint
    return 2
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    echo "没有 systemctl，无法管理服务，未执行。" >&2
    return 1
  fi
  if [ "$action" = "start" ]; then
    tool_require_fn confirm_yes "启动 x-ui" || return 1
    confirm_yes "确认启动 x-ui 服务吗？" || { echo "已取消。"; return 2; }
  else
    tool_require_fn confirm_danger "systemctl $action x-ui" || return 1
    if ! confirm_danger "确认对 x-ui 执行 $action 吗？面板和业务节点会中断。"; then
      echo "已取消，没有操作服务。"
      return 2
    fi
  fi
  if ! systemctl "$action" x-ui; then
    echo "systemctl $action x-ui 执行失败，服务状态：$(tool_xui_service_state)。请看 journalctl -u x-ui。" >&2
    tool_history run "xui service $action failed"
    return 1
  fi
  echo "已执行 systemctl $action x-ui，当前状态：$(tool_xui_service_state)"
  tool_history run "xui service $action exit=0"
  return 0
}

# 缺 sqlite3 时自动补装（备份/恢复入口共用）：已有直接成功；
# 装不上返回 1，调用方按无法确认处理，不假装已验证。
tool_xui_ensure_sqlite3() {
  command -v sqlite3 >/dev/null 2>&1 && return 0
  [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && return 1
  echo "本机没有 sqlite3，正在自动补装……"
  tool_apt_install_silent sqlite3 || true
  command -v sqlite3 >/dev/null 2>&1
}

# 备份内部实现：$1=ask 时先确认。成功后 TOOL_XUI_LAST_BACKUP 为备份目录。
TOOL_XUI_LAST_BACKUP=""
# 恢复文件原子安装：源/目标软链接拒绝，临时文件+chmod+mv+cmp 验证。
# P1-05：覆盖前记目标 UID:GID（新建文件跟随目标目录属主，如
# wal/shm/cert），mv 前 chown、mv 后核验属主；属主读不到/设不上
# 一律失败不覆盖，不把服务用户的文件悄悄变成 root 属主。
tool_xui_install_file() { # src dst mode
  local src="$1" dst="$2" mode="${3:-600}" tmp owner cur_owner
  if [ -L "$src" ] || [ ! -f "$src" ]; then echo "拒绝：源文件是软链接或不存在：$src" >&2; return 1; fi
  if [ -L "$dst" ] || [ -L "$(dirname "$dst")" ]; then echo "拒绝：目标或其目录是软链接，不写穿：$dst" >&2; return 1; fi
  mkdir -p "$(dirname "$dst")" || return 1
  [ -L "$(dirname "$dst")" ] && { echo "拒绝：目标目录是软链接：$(dirname "$dst")" >&2; return 1; }
  if [ -e "$dst" ]; then
    owner=$(stat -c '%u:%g' "$dst" 2>/dev/null || stat -f '%u:%g' "$dst" 2>/dev/null)
  else
    owner=$(stat -c '%u:%g' "$(dirname "$dst")" 2>/dev/null || stat -f '%u:%g' "$(dirname "$dst")" 2>/dev/null)
  fi
  case "$owner" in
    [0-9]*:[0-9]*) ;;
    *) echo "拒绝：目标属主读不到（$dst），不覆盖以免丢属主。" >&2; return 1 ;;
  esac
  tmp=$(mktemp "$(dirname "$dst")/.vpsdazi-xui.XXXXXX") || return 1
  if ! cp "$src" "$tmp" || ! chmod "$mode" "$tmp" || ! chown "$owner" "$tmp"; then
    rm -f "$tmp"; echo "恢复失败：$dst 复制/权限/属主（应 $owner）设置失败，未覆盖。" >&2; return 1
  fi
  if ! mv -f "$tmp" "$dst"; then
    rm -f "$tmp"; return 1
  fi
  cmp -s "$src" "$dst" || return 1
  [ "$(stat -c '%a' "$dst" 2>/dev/null)" = "$mode" ] || return 1
  cur_owner=$(stat -c '%u:%g' "$dst" 2>/dev/null || stat -f '%u:%g' "$dst" 2>/dev/null)
  [ "$cur_owner" = "$owner" ] || { echo "恢复验证失败：$dst 属主应 $owner 实际 ${cur_owner:-读不到}。" >&2; return 1; }
  return 0
}
# 数据库整组恢复（db+wal+shm）：有 WAL 且 sqlite3 在场先在临时目录
# 合并成单库再装（WAL 内容不丢）；无 sqlite3 则三件套逐个原子装并
# cmp 验证。目标 wal/shm 只在合并库装好后删，删失败算恢复失败。
tool_xui_install_db() { # src_db dst_db
  local src="$1" dst="$2" tmpdir merged
  if [ -L "$src" ] || [ -L "$src-wal" ] || [ -L "$src-shm" ]; then
    echo "拒绝：备份数据库/WAL/SHM 是软链接：$src" >&2; return 1
  fi
  if [ -L "$dst" ] || [ -L "$dst-wal" ] || [ -L "$dst-shm" ] || [ -L "$(dirname "$dst")" ]; then
    echo "拒绝：目标数据库/WAL/SHM 或目录是软链接，不写穿：$dst" >&2; return 1
  fi
  if [ -f "$src-wal" ] && command -v sqlite3 >/dev/null 2>&1; then
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/vpsdazi-xui-restore.XXXXXX") || return 1
    chmod 700 "$tmpdir" || { rm -rf "$tmpdir"; return 1; }
    if ! cp "$src" "$tmpdir/x-ui.db" || ! cp "$src-wal" "$tmpdir/x-ui.db-wal" \
       || ! { [ ! -f "$src-shm" ] || cp "$src-shm" "$tmpdir/x-ui.db-shm"; }; then
      rm -rf "$tmpdir"; return 1
    fi
    merged="$tmpdir/merged.db"
    if ! sqlite3 "$tmpdir/x-ui.db" ".backup '$merged'" 2>/dev/null \
       || [ ! -s "$merged" ] \
       || [ "$(sqlite3 "$merged" 'PRAGMA integrity_check;' 2>/dev/null | head -n1)" != "ok" ]; then
      rm -rf "$tmpdir"; echo "WAL 合并或完整性检查失败，未覆盖现有数据库。" >&2; return 1
    fi
    if ! tool_xui_install_file "$merged" "$dst" 600; then rm -rf "$tmpdir"; return 1; fi
    rm -rf "$tmpdir"
    rm -f "$dst-wal" "$dst-shm" || return 1
    [ ! -e "$dst-wal" ] && [ ! -e "$dst-shm" ] || return 1
    return 0
  fi
  # 无 WAL 或无 sqlite3：三件套整组装，缺哪件删目标对应件并验证
  tool_xui_install_file "$src" "$dst" 600 || return 1
  if [ -f "$src-wal" ]; then
    tool_xui_install_file "$src-wal" "$dst-wal" 600 || return 1
  else
    rm -f "$dst-wal" || return 1; [ ! -e "$dst-wal" ] || return 1
  fi
  if [ -f "$src-shm" ]; then
    tool_xui_install_file "$src-shm" "$dst-shm" 600 || return 1
  else
    rm -f "$dst-shm" || return 1; [ ! -e "$dst-shm" ] || return 1
  fi
  return 0
}
# 残缺备份统一清理：只删 backups/xui-* 形态且非软链接的目录，
# 路径对不上宁可留着明说，也不 rm -rf 一个没核对过的路径。
_tool_xui_backup_cleanup() { # $1=dest_dir
  local _d="$1"
  case "$_d" in */backups/xui-*) ;; *) echo "拒绝清理形态不对的备份目录：$_d（请人工核对后删除）" >&2; return 1 ;; esac
  case "$(basename "$_d")" in xui-?*) ;; *) echo "拒绝清理形态不对的备份目录：$_d（请人工核对后删除）" >&2; return 1 ;; esac
  [ -L "$_d" ] && { echo "拒绝清理软链接备份目录：$_d（请人工核对后删除）" >&2; return 1; }
  [ -e "$_d" ] || return 0
  rm -rf "$_d" && [ ! -e "$_d" ]
}
# 备份失败收尾：先真清理再报结果，清理失败绝不报已清理，
# 明说残缺目录保留在哪里、不要当完整备份。恒返回 1。
_tool_xui_backup_abort() { # $1=dest_dir $2=失败原因
  if _tool_xui_backup_cleanup "$1"; then
    echo "$2，残缺备份已清理。" >&2
  else
    echo "$2；残缺备份清理失败，残缺目录保留在 $1，请人工核对后删除，不要当完整备份。" >&2
  fi
  return 1
}
# 清单与实际文件集合精确匹配：清单非空、含数据库、无重复条目，
# 且清单路径集合与 etc-x-ui/、usr-local-x-ui-bin/ 下实际文件集合
# 完全相等（多一个少一个都不算完整备份）。软链接/非常规文件/
# 额外子目录 find -type f 看不见，单独查到就拒绝，不标完整。
# 失败原因打到 stderr。
_tool_xui_manifest_sets_match() { # $1=备份目录
  local _dir="$1" _mf="$1/manifest.sha256" _listed _actual _dup _f _extra _sub
  if [ ! -s "$_mf" ]; then echo "清单 manifest.sha256 为空或缺失" >&2; return 1; fi
  _listed=$(sed -n 's/^[^ ]*  //p' "$_mf" | LC_ALL=C sort)
  if [ -z "$_listed" ]; then echo "清单 manifest.sha256 没有可解析的条目" >&2; return 1; fi
  case "
$_listed
" in *"
etc-x-ui/x-ui.db
"*) ;; *) echo "清单不含数据库 etc-x-ui/x-ui.db" >&2; return 1 ;; esac
  _dup=$(printf '%s\n' "$_listed" | uniq -d)
  if [ -n "$_dup" ]; then echo "清单有重复条目：$(printf '%s' "$_dup" | tr '\n' ' ')" >&2; return 1; fi
  for _sub in etc-x-ui usr-local-x-ui-bin; do
    if [ -L "$_dir/$_sub" ]; then
      echo "备份子目录是软链接：$_sub（不跟随，拒绝标完整备份）" >&2; return 1
    fi
  done
  _extra=$(cd "$_dir" 2>/dev/null && find etc-x-ui usr-local-x-ui-bin \( ! -type f ! -type d \) -print 2>/dev/null | LC_ALL=C sort)
  if [ -n "$_extra" ]; then
    echo "备份含软链接或非常规额外文件：$(printf '%s' "$_extra" | tr '\n' ' ')（清单集合核对不跟随软链接，拒绝标完整备份）" >&2
    return 1
  fi
  _extra=$(cd "$_dir" 2>/dev/null && find etc-x-ui usr-local-x-ui-bin -mindepth 1 -type d -print 2>/dev/null | LC_ALL=C sort)
  if [ -n "$_extra" ]; then
    echo "备份含额外子目录：$(printf '%s' "$_extra" | tr '\n' ' ')（备份布局只有平铺文件，拒绝标完整备份）" >&2
    return 1
  fi
  _actual=$(cd "$_dir" 2>/dev/null && find etc-x-ui usr-local-x-ui-bin -type f 2>/dev/null | LC_ALL=C sort)
  if [ "$_listed" != "$_actual" ]; then
    echo "清单与实际文件集合不一致（清单：$(printf '%s' "$_listed" | tr '\n' ' ')；实际：$(printf '%s' "$_actual" | tr '\n' ' ')）" >&2
    return 1
  fi
  return 0
}
tool_xui_backup_internal() {
  local ask="${1:-}"
  local db cfg etc_dir dest_dir stamp
  db=$(tool_sysroot_path /etc/x-ui/x-ui.db)
  cfg=$(tool_sysroot_path /usr/local/x-ui/bin/config.json)
  etc_dir=$(tool_sysroot_path /etc/x-ui)
  if [ -L "$db" ] || [ -L "$db-wal" ] || [ -L "$db-shm" ] || [ -L "$etc_dir" ] || [ -L "$cfg" ]; then
    echo "拒绝备份：数据库/WAL/SHM、etc 目录或 config.json 是软链接，不跟随备份以免备错文件。先人工核对链接目标。" >&2
    return 1
  fi
  if [ ! -f "$db" ]; then
    echo "没找到数据库 $db，无法备份（可能没装或装在别的位置）。没有生成备份。" >&2
    return 1
  fi
  if [ ! -r "$db" ]; then
    echo "数据库 $db 读不了（权限不足）。" >&2
    tool_xui_sudo_hint
    return 1
  fi
  echo "将备份：数据库 $db"
  [ -f "$cfg" ] && echo "        Xray 配置 $cfg"
  echo "        $etc_dir 下的证书/密钥文件（如有）"
  echo "备份含面板账号与节点配置等敏感信息，只存本机状态目录（权限 700/600），不要外发。"
  echo "面板运行中直接复制数据库可能拿到不一致的副本；用 sqlite3 在线备份，缺了会自动补装。"
  if [ "$ask" = "ask" ]; then
    tool_require_fn confirm_yes "备份 3x-ui" || return 1
    confirm_yes "确认备份 3x-ui 吗？" || { echo "已取消，没有备份。"; return 2; }
  fi
  # 缺 sqlite3 且面板在运行：自动补装后在线备份，不让用户选了
  # 备份却被"先装 sqlite3"挡回去（真机实证：已装面板机器常缺它）。
  if [ "$(tool_xui_service_state)" != "inactive" ]; then
    tool_xui_ensure_sqlite3 || true
  fi
  stamp=$(date +%Y%m%d%H%M%S)
  # 随机后缀目录（mktemp -d 原子创建）：不用可预测时间戳+PID 路径，
  # 防同秒碰撞与预置软链接把敏感备份写到别处。命名仍匹配 backups/xui-*。
  local backups_base; backups_base="$(tool_xui_state_base)/backups"
  mkdir -p "$backups_base" || { echo "建备份目录失败：$backups_base" >&2; return 1; }
  [ ! -L "$backups_base" ] || { echo "备份目录是软链接，拒绝写入：$backups_base" >&2; return 1; }
  dest_dir=$(mktemp -d "$backups_base/xui-$stamp.XXXXXX") || { echo "建备份目录失败：$backups_base" >&2; return 1; }
  chmod 700 "$dest_dir" || { _tool_xui_backup_abort "$dest_dir" "备份目录权限设置失败：$dest_dir"; return 1; }
  mkdir -p "$dest_dir/etc-x-ui" || { _tool_xui_backup_abort "$dest_dir" "建备份目录失败：$dest_dir"; return 1; }
  local copied=0 f base rel
  # 数据库一致性：sqlite3 在线备份；失败绝不复制运行中库冒充备份。
  # 无 sqlite3 时仅当服务已停止才复制；测试模式用复制（隔离假数据）。
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -z "${VPSDAZI_TEST_XUI_STATE:-}" ]; then
    cp "$db" "$dest_dir/etc-x-ui/x-ui.db" || { _tool_xui_backup_abort "$dest_dir" "数据库复制失败"; return 1; }
    for _w in "$db-wal" "$db-shm"; do
      if [ -f "$_w" ]; then
        cp "$_w" "$dest_dir/etc-x-ui/$(basename "$_w")" || { _tool_xui_backup_abort "$dest_dir" "WAL/SHM 复制失败：$_w（备份不完整，已中止）"; return 1; }
        copied=$((copied + 1))
      fi
    done
  elif command -v sqlite3 >/dev/null 2>&1 && [ "${VPSDAZI_TEST_NO_SQLITE3:-}" != "1" ]; then
    if sqlite3 "$db" ".backup '$dest_dir/etc-x-ui/x-ui.db'" 2>/dev/null \
       && [ -s "$dest_dir/etc-x-ui/x-ui.db" ] \
       && [ "$(sqlite3 "$dest_dir/etc-x-ui/x-ui.db" 'PRAGMA integrity_check;' 2>/dev/null | head -n 1)" = "ok" ]; then
      echo "数据库已用 sqlite3 在线备份并通过完整性检查。"
    else
      _tool_xui_backup_abort "$dest_dir" "sqlite3 在线备份或完整性检查失败，已中止备份，不复制运行中的数据库冒充一致备份"
      return 1
    fi
  elif [ "$(tool_xui_service_state)" = "inactive" ]; then
    cp "$db" "$dest_dir/etc-x-ui/x-ui.db" || { _tool_xui_backup_abort "$dest_dir" "数据库复制失败"; return 1; }
    for _w in "$db-wal" "$db-shm"; do
      if [ -f "$_w" ]; then
        cp "$_w" "$dest_dir/etc-x-ui/$(basename "$_w")" || { _tool_xui_backup_abort "$dest_dir" "WAL/SHM 复制失败：$_w（备份不完整，已中止）"; return 1; }
        copied=$((copied + 1))
      fi
    done
    echo "无 sqlite3 且服务明确已停止（inactive），已复制数据库；内部完整性无法确认，恢复前需装 sqlite3 验证。"
  else
    _tool_xui_backup_abort "$dest_dir" "自动补装后仍没有 sqlite3 且服务状态不是明确停止（当前：$(tool_xui_service_state)），无法确认数据库一致性，已中止备份。看上面补装报错，或确认停服（inactive）后再备份"
    return 1
  fi
  copied=$((copied + 1))
  if [ -f "$cfg" ]; then
    if ! mkdir -p "$dest_dir/usr-local-x-ui-bin"; then
      _tool_xui_backup_abort "$dest_dir" "建备份子目录失败（备份不完整）"; return 1
    fi
    if cp "$cfg" "$dest_dir/usr-local-x-ui-bin/config.json"; then
      copied=$((copied + 1))
    else
      _tool_xui_backup_abort "$dest_dir" "Xray 配置复制失败：$cfg（备份不完整）"; return 1
    fi
  else
    echo "没找到 Xray 配置 $cfg，本次只备数据库和证书（如有）；恢复时配置由面板按数据库重新生成，无法确认完全一致。"
  fi
  if [ -d "$etc_dir" ]; then
    for f in "$etc_dir"/*.pem "$etc_dir"/*.crt "$etc_dir"/*.key "$etc_dir"/*.cer; do
      if [ -L "$f" ]; then _tool_xui_backup_abort "$dest_dir" "拒绝备份：证书/密钥是软链接：$f（不跟随，备份中止）"; return 1; fi
      [ -f "$f" ] || continue
      base=$(basename "$f")
      if cp "$f" "$dest_dir/etc-x-ui/$base"; then
        copied=$((copied + 1))
      else
        _tool_xui_backup_abort "$dest_dir" "证书/密钥复制失败：$f（备份不完整）"; return 1
      fi
    done
  fi
  {
    echo "created=$(date '+%Y-%m-%d %H:%M:%S')"
    echo "xui_version=$(tool_xui_version)"
    echo "install_source=official-latest"
  } > "$dest_dir/backup-info.txt" || { _tool_xui_backup_abort "$dest_dir" "写 backup-info.txt 失败"; return 1; }
  # 清单校验和：恢复验证时逐文件核对；写入失败绝不留空清单冒充完整
  : > "$dest_dir/manifest.sha256" || { _tool_xui_backup_abort "$dest_dir" "写 manifest.sha256 失败"; return 1; }
  local entry
  for entry in "$dest_dir/etc-x-ui"/* "$dest_dir/usr-local-x-ui-bin"/*; do
    [ -f "$entry" ] || continue
    rel=${entry#"$dest_dir"/}
    local _h; _h=$(tool_sha256_of "$entry")
    if [ -z "$_h" ]; then _tool_xui_backup_abort "$dest_dir" "无 sha256 校验工具（sha256sum/shasum 都没有），备份不生成空校验冒充，已中止。先装 coreutils 再备份"; return 1; fi
    printf '%s  %s\n' "$_h" "$rel" >> "$dest_dir/manifest.sha256" || { _tool_xui_backup_abort "$dest_dir" "写 manifest.sha256 条目失败（$rel）"; return 1; }
  done
  chmod 600 "$dest_dir"/etc-x-ui/* "$dest_dir/backup-info.txt" "$dest_dir/manifest.sha256" \
    || { _tool_xui_backup_abort "$dest_dir" "备份文件权限设置失败"; return 1; }
  if [ -d "$dest_dir/usr-local-x-ui-bin" ] && [ -n "$(ls -A "$dest_dir/usr-local-x-ui-bin" 2>/dev/null)" ]; then
    chmod 600 "$dest_dir"/usr-local-x-ui-bin/* \
      || { _tool_xui_backup_abort "$dest_dir" "备份文件权限设置失败"; return 1; }
  fi
  if ! _tool_xui_manifest_sets_match "$dest_dir"; then
    _tool_xui_backup_abort "$dest_dir" "备份清单不完整（见上），已中止，不留空清单/缺数据库的备份"; return 1
  fi
  # 校验：清单里每个文件都存在且非空、校验和对得上
  local hash path actual
  while IFS=' ' read -r hash path; do
    [ -n "${hash:-}" ] || continue
    if [ ! -s "$dest_dir/$path" ]; then
      _tool_xui_backup_abort "$dest_dir" "备份校验失败：$path 缺失或为空"; return 1
    fi
    actual=$(tool_sha256_of "$dest_dir/$path")
    if [ -z "$actual" ] || [ "$actual" != "$hash" ]; then
      _tool_xui_backup_abort "$dest_dir" "备份校验失败：$path 校验和对不上或无法确认"; return 1
    fi
  done < "$dest_dir/manifest.sha256"
  TOOL_XUI_LAST_BACKUP="$dest_dir"
  echo "备份完成并校验通过：$dest_dir（$copied 个文件，清单 manifest.sha256）"
  echo "说明：本机备份不是异地容灾，机器坏了备份也跟着没；重要时另拷一份到别处（注意敏感）。"
  tool_history run "xui backup ok"
  return 0
}

tool_xui_backup() {
  echo "== 备份 3x-ui（数据库+配置+证书到状态目录）=="
  tool_xui_backup_internal ask
}

# 验证一份备份：完整性（清单校验和/数据库非空/sqlite 完整性）+ 版本提示。
# 只验证不恢复；验证通过也不等于保证能直接恢复，恢复另走危险确认。
tool_xui_verify_backup() {
  local dir="$1" ok=1
  echo "验证备份：$dir"
  if [ ! -d "$dir" ]; then
    echo "  备份目录不存在，无法验证。" >&2
    return 1
  fi
  if [ -f "$dir/backup-info.txt" ]; then
    sed 's/^/  /' "$dir/backup-info.txt"
  else
    echo "  没有 backup-info.txt（旧版备份或手工副本），备份时的版本无法确认。"
  fi
  local db="$dir/etc-x-ui/x-ui.db"
  # 兼容旧版单文件备份布局（x-ui.db 直接在备份目录下）
  [ -f "$db" ] || db="$dir/x-ui.db"
  if [ -s "$db" ]; then
    echo "  数据库存在且非空：$db"
  else
    echo "  数据库缺失或为空，备份不完整。" >&2
    ok=0
  fi
  if [ -L "$dir" ] || [ -L "$db" ] || [ -L "$db-wal" ] || [ -L "$db-shm" ]; then
    echo "  备份目录或数据库/WAL/SHM 是软链接，拒绝验证/恢复。" >&2; ok=0
  fi
  if [ -f "$dir/manifest.sha256" ] && [ ! -L "$dir/manifest.sha256" ]; then
    local hash path actual
    while IFS=' ' read -r hash path; do
      [ -n "${hash:-}" ] || continue
      case "$path" in
        etc-x-ui/*|usr-local-x-ui-bin/*) ;;
        *) echo "  清单路径不在允许布局内：$path" >&2; ok=0; continue ;;
      esac
      case "$path" in *..*|/*) echo "  清单路径不安全：$path" >&2; ok=0; continue ;; esac
      if [ -L "$dir/$path" ]; then echo "  清单文件是软链接，拒绝：$path" >&2; ok=0; continue; fi
      if [ ! -s "$dir/$path" ]; then
        echo "  清单文件缺失或为空：$path" >&2
        ok=0
        continue
      fi
      actual=$(tool_sha256_of "$dir/$path")
      if [ -z "$actual" ]; then
        echo "  本机没有 sha256 工具，$path 校验和无法确认。" >&2
        ok=0
      elif [ "$actual" != "$hash" ]; then
        echo "  校验和对不上：$path（文件可能损坏或被改过）" >&2
        ok=0
      fi
    done < "$dir/manifest.sha256"
    if ! _tool_xui_manifest_sets_match "$dir"; then
      echo "  备份不完整（见上）：旧备份清单为空/不含数据库/与实际文件对不上，拒绝标可恢复；请重新备份，不要拿这份恢复。" >&2
      ok=0
    fi
    [ "$ok" -eq 1 ] && echo "  清单校验和全部对上，清单与实际文件集合一致。"
  else
    echo "  没有 manifest.sha256 或它是软链接，文件完整性无法逐项确认（旧版备份不完整），拒绝标可恢复；请重新备份。" >&2
    ok=0
  fi
  if [ -s "$db" ] && command -v sqlite3 >/dev/null 2>&1; then
    # 复制到临时目录再验：直接打开带 WAL 的原备份会把 WAL 合并进
    # 主库、改掉备份文件（清单校验和随之对不上），验证不许动原备份。
    local integ="" _vtmp=""
    _vtmp=$(mktemp -d "${TMPDIR:-/tmp}/vpsdazi-xui-verify.XXXXXX" 2>/dev/null) || _vtmp=""
    if [ -n "$_vtmp" ] && chmod 700 "$_vtmp" && cp "$db" "$_vtmp/x-ui.db" \
       && { [ ! -f "$db-wal" ] || cp "$db-wal" "$_vtmp/x-ui.db-wal"; } \
       && { [ ! -f "$db-shm" ] || cp "$db-shm" "$_vtmp/x-ui.db-shm"; }; then
      integ=$(sqlite3 "$_vtmp/x-ui.db" 'PRAGMA integrity_check;' 2>/dev/null | head -n 1) || integ=""
    else
      echo "  无法复制数据库到临时目录验证，完整性无法确认（不直接打开原备份）。" >&2
    fi
    [ -n "$_vtmp" ] && rm -rf "$_vtmp"
    if [ "$integ" = "ok" ]; then
      echo "  sqlite 完整性检查：ok"
    else
      echo "  sqlite 完整性检查未通过或无法确认（结果：${integ:-无输出}）。" >&2
      ok=0
    fi
  elif [ -s "$db" ]; then
    echo "  本机没有 sqlite3，数据库内部完整性无法确认，不标校验成功。" >&2
    ok=0
  fi
  local bak_ver cur_ver
  bak_ver=$(sed -n 's/^xui_version=//p' "$dir/backup-info.txt" 2>/dev/null | head -n 1)
  cur_ver=$(tool_xui_version)
  echo "  版本兼容：备份版本 ${bak_ver:-无法确认}，本机版本 $cur_ver。"
  case "$bak_ver" in ''|unknown|无法确认)
    echo "  备份版本无法确认，版本兼容无法验证，不标可直接恢复。" >&2; ok=0 ;;
  esac
  case "$cur_ver" in ''|unknown|无法确认)
    echo "  本机版本无法确认，版本兼容无法验证，不标可直接恢复。" >&2; ok=0 ;;
  esac
  if [ -n "$bak_ver" ] && [ -n "$cur_ver" ]; then
    local bak_mm cur_mm
    bak_mm=$(printf '%s' "$bak_ver" | sed 's/^v//')
    cur_mm=$(printf '%s' "$cur_ver" | sed 's/^v//')
    if [ "$bak_mm" != "$cur_mm" ]; then
      echo "  版本不兼容：备份 $bak_ver 与本机 $cur_ver 版本不完全一致，拒绝标可直接恢复；先装回备份版本再恢复。" >&2
      ok=0
    fi
  fi
  [ "$ok" -eq 1 ]
}

tool_xui_restore() {
  echo "== 恢复验证（先验证完整性，真正恢复要危险确认+先备份现状）=="
  local base="$1"
  local -a backups=()
  local entry
  for entry in "$base"/backups/xui-*; do
    [ -d "$entry" ] && backups+=("$entry")
  done
  if [ "${#backups[@]}" -eq 0 ]; then
    echo "状态目录里还没有 3x-ui 备份（$base/backups/xui-*）。先用菜单 6 备份。"
    return 0
  fi
  local i=1
  for entry in "${backups[@]}"; do
    _tool_option "$i" "$entry" '' plain
    i=$((i + 1))
  done
  _tool_option 0 '返回' '' plain
  local choice dir=""
  _tool_prompt '选要验证的备份编号：'
  IFS=$' \t' read -r choice || return 2
  case "$choice" in
    0|"") echo "已返回，没有恢复。"; return 0 ;;
    *[!0-9]*) echo "没看懂「$choice」，没有恢复。" >&2; return 2 ;;
    *)
      if [ "$choice" -ge 1 ] && [ "$choice" -le "${#backups[@]}" ]; then
        dir="${backups[$((choice - 1))]}"
      else
        echo "编号超出范围，没有恢复。" >&2
        return 2
      fi
      ;;
  esac
  tool_xui_restore_dir "$dir"
}

# 恢复指定一份 3x-ui 备份（变更与恢复菜单数字选择后也走这里）：
# 先验证完整性，危险确认后先备份现状，恢复后验证，失败退回现状备份。
# 确认停服判定（恢复覆盖与回滚覆盖共用）：只有 inactive/failed
# 且 MainPID=0 才算确认停服；active/activating/deactivating/
# unknown/读不到一律不放行覆盖数据库。成功时打印状态。
tool_xui_confirmed_stopped() {
  local _st _pid
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    _st="${VPSDAZI_TEST_XUI_STATE:-inactive}"
    _pid="${VPSDAZI_TEST_XUI_MAINPID:-0}"
  else
    command -v systemctl >/dev/null 2>&1 || return 1
    _st=$(systemctl is-active x-ui 2>/dev/null)
    _pid=$(systemctl show -p MainPID --value x-ui 2>/dev/null | tr -d '[:space:]')
  fi
  case "$_st" in inactive|failed) ;; *) return 1 ;; esac
  [ "$_pid" = "0" ] || return 1
  printf '%s\n' "$_st"
}
# 停服后中止时按原状态拉回：原在运行（或原状态确认不了已停）才
# 尝试 start 并核对 active；原已确认停止的不擅自启动。
_tool_xui_restart_if_was_active() { # $1=was_active(1/0)
  [ "$1" -eq 1 ] || return 0
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    echo "已按原状态拉回 x-ui（隔离测试模拟启动，未真动服务）。"
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1 && systemctl start x-ui 2>/dev/null; then
    local _w=0
    while [ "$_w" -lt 15 ] && [ "$(systemctl is-active x-ui 2>/dev/null)" != "active" ]; do
      sleep 1; _w=$((_w + 1))
    done
    if [ "$(systemctl is-active x-ui 2>/dev/null)" = "active" ]; then
      echo "已按原状态拉回 x-ui 并验证运行（active）。"
      return 0
    fi
  fi
  echo "警告：尝试按原状态拉回 x-ui 未验证运行，请手动 systemctl start x-ui 后 systemctl status x-ui 核对。" >&2
  return 1
}
# P1-10：事务锁下沉到恢复入口本身，历史选备份直达也不绕锁；
# 已持锁（一条龙/工具箱内层）重入沿用外层锁，不重复取/放。
tool_xui_restore_dir() { # dir
  local _owned=0 _rc=0
  if declare -F state_mutation_lock >/dev/null 2>&1 \
     && [ -z "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ]; then
    state_mutation_lock || return 1
    _owned=1
    # 取锁后查安全网阻断（与 tool_run 同口径）；已持锁=外层入口已 gate
    if declare -F _exec_safety_net_gate >/dev/null 2>&1 \
       && ! _exec_safety_net_gate block; then
      state_mutation_unlock
      echo "安全网待恢复，未恢复 3x-ui 备份。" >&2
      return 2
    fi
  fi
  _tool_xui_restore_dir_locked "$@"; _rc=$?
  [ "$_owned" -eq 0 ] || state_mutation_unlock
  return "$_rc"
}
_tool_xui_restore_dir_locked() {
  local dir="$1"
  # 历史选备份可直达本函数（绕过 tool_run）：安全网待恢复时阻断
  # 叠加恢复。锁已持有（一条龙/工具箱内层）不重复查，入口已 gate。
  if [ -z "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ] \
     && declare -F _exec_safety_net_gate >/dev/null 2>&1 \
     && ! _exec_safety_net_gate block; then
    echo "安全网待恢复，未恢复 3x-ui 备份。" >&2
    return 2
  fi
  # 软链接先拒绝（确认/备份现状/停服之前）：源 cfg/cert/db 与目标
  # etc/cfg/cert 任一是链接都不恢复，不写穿到别处。
  local _src_db="$dir/etc-x-ui/x-ui.db" _f
  [ -f "$_src_db" ] || _src_db="$dir/x-ui.db"
  local _dst_etc _dst_cfg
  _dst_etc=$(tool_sysroot_path /etc/x-ui); _dst_cfg=$(tool_sysroot_path /usr/local/x-ui/bin/config.json)
  if [ -L "$dir" ] || [ -L "$_src_db" ] || [ -L "$_src_db-wal" ] || [ -L "$_src_db-shm" ] \
     || [ -L "$dir/usr-local-x-ui-bin/config.json" ] \
     || [ -L "$_dst_etc" ] || [ -L "$_dst_cfg" ] || [ -L "$(dirname "$_dst_cfg")" ]; then
    echo "拒绝恢复：备份或目标的数据库/config/目录是软链接，不写穿。先人工核对链接目标，没有动现有 3x-ui。" >&2
    tool_history run "xui restore symlink-refused"
    return 1
  fi
  for _f in "$dir"/etc-x-ui/*.pem "$dir"/etc-x-ui/*.crt "$dir"/etc-x-ui/*.key "$dir"/etc-x-ui/*.cer \
            "$_dst_etc"/*.pem "$_dst_etc"/*.crt "$_dst_etc"/*.key "$_dst_etc"/*.cer; do
    if [ -L "$_f" ]; then
      echo "拒绝恢复：证书/密钥是软链接：$_f。先人工核对链接目标，没有动现有 3x-ui。" >&2
      tool_history run "xui restore symlink-refused"
      return 1
    fi
  done
  # 验证要 sqlite3 查完整性：缺失先补装，不让用户选了恢复被挡回
  tool_xui_ensure_sqlite3 || true
  if ! tool_xui_verify_backup "$dir"; then
    echo "验证未通过：这份备份不能标可直接恢复，已停止，没有动现有 3x-ui。" >&2
    tool_history run "xui restore verify-failed"
    return 1
  fi
  echo "验证通过。真正恢复会覆盖现有数据库/配置/证书，面板和业务节点会中断重启。"
  tool_require_fn confirm_danger "恢复 3x-ui 备份" || return 1
  if ! confirm_danger "确认用 $dir 恢复吗？会先备份现状，恢复失败尽量退回现状备份。"; then
    echo "已取消，只做了验证，没有恢复。"
    return 0
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    tool_xui_sudo_hint
    return 2
  fi
  # 先备份现状，备不下来就不恢复
  echo "先备份现状……"
  if ! tool_xui_backup_internal; then
    echo "现状备份失败，已停止恢复，现有 3x-ui 未动。" >&2
    return 1
  fi
  local pre_restore="$TOOL_XUI_LAST_BACKUP"
  echo "现状已备份：$pre_restore"
  local db_src="$dir/etc-x-ui/x-ui.db"
  [ -f "$db_src" ] || db_src="$dir/x-ui.db"
  local db_dst cfg_src cfg_dst etc_dst f base_name
  db_dst=$(tool_sysroot_path /etc/x-ui/x-ui.db)
  cfg_src="$dir/usr-local-x-ui-bin/config.json"
  cfg_dst=$(tool_sysroot_path /usr/local/x-ui/bin/config.json)
  etc_dst=$(tool_sysroot_path /etc/x-ui)
  # 复检与建目录移到停服之前：这些失败不该让已停的服务没人拉回
  if [ -L "$etc_dst" ] || [ -L "$(dirname "$cfg_dst")" ] || [ -L "$db_dst" ] \
     || [ -L "$db_dst-wal" ] || [ -L "$db_dst-shm" ]; then
    echo "拒绝恢复：目标目录/数据库是软链接，没有覆盖、没有停服。" >&2; return 1
  fi
  mkdir -p "$etc_dst" "$(dirname "$db_dst")" "$(dirname "$cfg_dst")" \
    || { echo "建目标目录失败，恢复中止，没有停服。" >&2; return 1; }
  if [ -L "$etc_dst" ] || [ -L "$(dirname "$cfg_dst")" ]; then
    echo "拒绝恢复：目标目录是软链接，没有覆盖、没有停服。" >&2; return 1
  fi
  # 记原状态：原已确认停止的恢复后保持停止，其余（运行/确认不了）
  # 恢复后或中止时按原在运行拉回
  local was_active=1 stopped_state=""
  if tool_xui_confirmed_stopped >/dev/null 2>&1; then was_active=0; fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && ! command -v systemctl >/dev/null 2>&1; then
    echo "没有 systemctl，无法确认 x-ui 已停服，已中止恢复，没有覆盖数据库（现状备份在 $pre_restore）。" >&2
    tool_history run "xui restore stop-unconfirmed"
    return 1
  fi
  if ! tool_systemctl stop x-ui; then
    echo "停服失败，已中止恢复，没有覆盖数据库（现状备份在 $pre_restore）。" >&2
    _tool_xui_restart_if_was_active "$was_active" || true
    tool_history run "xui restore stop-failed"
    return 1
  fi
  if ! stopped_state=$(tool_xui_confirmed_stopped); then
    echo "停服后无法确认已停（须 inactive/failed 且 MainPID=0，当前状态：$(tool_xui_service_state)），已中止恢复，没有覆盖数据库。" >&2
    _tool_xui_restart_if_was_active "$was_active" || true
    tool_history run "xui restore stop-unconfirmed"
    return 1
  fi
  echo "已确认停服（状态：$stopped_state，MainPID=0），开始覆盖恢复。"
  local restore_ok=1
  # 数据库整组带 WAL 恢复（合并或三件套），cfg/cert 原子装+cmp
  tool_xui_install_db "$db_src" "$db_dst" || restore_ok=0
  if [ "$restore_ok" -eq 1 ] && [ -f "$cfg_src" ]; then
    tool_xui_install_file "$cfg_src" "$cfg_dst" 600 || restore_ok=0
  fi
  if [ "$restore_ok" -eq 1 ]; then
    for f in "$dir"/etc-x-ui/*.pem "$dir"/etc-x-ui/*.crt "$dir"/etc-x-ui/*.key "$dir"/etc-x-ui/*.cer; do
      [ -f "$f" ] || continue
      base_name=$(basename "$f")
      tool_xui_install_file "$f" "$etc_dst/$base_name" 600 || restore_ok=0
    done
  fi
  if [ "$restore_ok" -eq 1 ] && [ "$was_active" -eq 0 ]; then
    echo "x-ui 原来已确认停止，恢复后保持停止，没有擅自启动；需要时手动 systemctl start x-ui。"
  fi
  # P1-04：部分恢复（数据库/cfg/cert 任一没装好）绝不启动，
  # 不在残缺文件上跑服务；直接走下面退回现状备份。
  if [ "$restore_ok" -ne 1 ] && [ "$was_active" -eq 1 ]; then
    echo "恢复未完整（部分恢复），不启动 x-ui，避免在残缺数据库/配置上运行。" >&2
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$restore_ok" -eq 1 ] && [ "$was_active" -eq 1 ] && command -v systemctl >/dev/null 2>&1; then
    systemctl start x-ui || restore_ok=0
    # 有界轮询等 active（慢机 2 秒不够会误判回滚），最多 15 秒
    local _xw=0
    while [ "$_xw" -lt 15 ] && [ "$(systemctl is-active x-ui 2>/dev/null)" != "active" ]; do
      sleep 1; _xw=$((_xw + 1))
    done
    [ "$(systemctl is-active x-ui 2>/dev/null)" = "active" ] || restore_ok=0
    # 面板验收：active 不够——监听必须属于 x-ui 主进程 PID，面板地址/端口取
    # 恢复后数据库 settings.webListen/webPort，再按该地址 HTTP/HTTPS 探活。
    # webListen 为空/通配才探回环；绑了指定 IP 时探 127.0.0.1 会误判失败。
    if [ "$restore_ok" -eq 1 ]; then
      local xpid="" panel_port="" panel_listen="" probe_host="" owned="" probe=""
      xpid=$(systemctl show -p MainPID --value x-ui 2>/dev/null | tr -d ' ')
      case "$xpid" in ''|*[!0-9]*|0) xpid="" ;; esac
      if command -v sqlite3 >/dev/null 2>&1; then
        panel_port=$(sqlite3 "$db_dst" "SELECT value FROM settings WHERE key='webPort';" 2>/dev/null | head -n 1 | tr -d ' ')
        panel_listen=$(sqlite3 "$db_dst" "SELECT value FROM settings WHERE key='webListen';" 2>/dev/null | head -n 1 | tr -d '[:space:]')
      fi
      case "$panel_port" in ''|*[!0-9]*) panel_port="" ;; esac
      # webListen 只接受 IP/主机名字符集，含 URL/空格等异常值不拿去拼探活地址
      case "$panel_listen" in
        ''|0.0.0.0|::|'[::]'|'*') probe_host="127.0.0.1" ;;
        *[!A-Za-z0-9.:_-]*|'['*']')
          case "$panel_listen" in
            '['*']') probe_host="$panel_listen" ;;
            *) echo "提醒：webListen 值异常（$panel_listen），探活改用 127.0.0.1，监听地址无法确认。" >&2; probe_host="127.0.0.1"; panel_listen="" ;;
          esac ;;
        *:*)
          # 裸 IPv6：URL 里须加方括号
          probe_host="[$panel_listen]" ;;
        *) probe_host="$panel_listen" ;;
      esac
      # x-ui 进程 active 后还要数秒才绑面板端口（慢机更久），有界轮询
      # 最多 30 秒等主进程自己的监听出现，只查一次会误判验收失败回滚。
      local _xwait=0
      while [ "$_xwait" -lt 30 ]; do
        if [ -z "$xpid" ]; then
          xpid=$(systemctl show -p MainPID --value x-ui 2>/dev/null | tr -d ' ')
          case "$xpid" in ''|*[!0-9]*|0) xpid="" ;; esac
        fi
        if [ -n "$xpid" ] && command -v ss >/dev/null 2>&1; then
          owned=$(ss -tlnp 2>/dev/null | grep -F "pid=$xpid," || true)
        fi
        [ -n "$owned" ] && break
        [ "$(systemctl is-active x-ui 2>/dev/null)" = "active" ] || break
        sleep 1; _xwait=$((_xwait + 1))
      done
      if [ -z "$xpid" ] || [ -z "$owned" ]; then
        echo "验收未通过：没核对到 x-ui 主进程（PID ${xpid:-未知}）拥有的监听端口（别人的监听不算）。" >&2
        restore_ok=0
      elif [ -n "$panel_port" ] && ! printf '%s\n' "$owned" | grep -qE "[:.]${panel_port}[[:space:]]"; then
        echo "验收未通过：面板端口 $panel_port 不在 x-ui 主进程监听里。" >&2
        restore_ok=0
      elif [ -n "$panel_port" ] && [ -n "$panel_listen" ] \
           && [ "$panel_listen" != "0.0.0.0" ] && [ "$panel_listen" != "::" ] \
           && [ "$panel_listen" != "[::]" ] && [ "$panel_listen" != "*" ] \
           && ! printf '%s\n' "$owned" | grep -qF "${panel_listen#\[}:$panel_port " \
           && ! printf '%s\n' "$owned" | grep -qF "[$panel_listen]:$panel_port "; then
        # 主机名型 webListen 在 ss 里显示为解析后 IP，上面两式都不命中时
        # 只对 IP 型判定失败；主机名靠下面按名探活裁决。
        case "$panel_listen" in
          *[0-9]:*|*[0-9].[0-9]*)
            echo "验收未通过：面板监听 $panel_listen:$panel_port 不在 x-ui 主进程监听里。" >&2
            restore_ok=0 ;;
          *)
            echo "验收：x-ui PID $xpid 监听：$owned（webListen=$panel_listen 为主机名，按名探活）" ;;
        esac
        if [ "$restore_ok" -eq 1 ] && [ -n "$panel_port" ] && command -v curl >/dev/null 2>&1; then
          probe=$(curl -k -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "https://$probe_host:$panel_port/" 2>/dev/null || true)
          case "$probe" in ''|000)
            probe=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "http://$probe_host:$panel_port/" 2>/dev/null || true) ;;
          esac
          case "$probe" in ''|000) echo "验收未通过：面板 $probe_host:$panel_port HTTP/HTTPS 探活无响应。" >&2; restore_ok=0 ;;
            *) echo "验收：面板探活 HTTP $probe（$probe_host:$panel_port，webListen=${panel_listen:-通配}）。" ;; esac
        elif [ "$restore_ok" -eq 1 ]; then
          echo "提醒：面板端口无法从数据库确认或无 curl，未做探活，仅 PID 监听验收。"
        fi
      else
        echo "验收：x-ui PID $xpid 监听：$owned"
        if [ -n "$panel_port" ] && command -v curl >/dev/null 2>&1; then
          probe=$(curl -k -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "https://$probe_host:$panel_port/" 2>/dev/null || true)
          case "$probe" in ''|000)
            probe=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "http://$probe_host:$panel_port/" 2>/dev/null || true) ;;
          esac
          case "$probe" in ''|000) echo "验收未通过：面板 $probe_host:$panel_port HTTP/HTTPS 探活无响应。" >&2; restore_ok=0 ;;
            *) echo "验收：面板探活 HTTP $probe（$probe_host:$panel_port，webListen=${panel_listen:-通配}）。" ;; esac
        else
          echo "提醒：面板端口无法从数据库确认或无 curl，未做探活，仅 PID 监听验收。"
        fi
      fi
    fi
  fi
  if [ "$restore_ok" -ne 1 ]; then
    echo "恢复后验证未通过，尝试退回现状备份 $pre_restore ……" >&2
    if [ -f "$pre_restore/etc-x-ui/x-ui.db" ]; then
      # 回滚覆盖同样先确认停服，确认不了不覆盖（新库可能正被写）
      local _rb_stopped=1
      if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
        tool_systemctl stop x-ui >/dev/null 2>&1 || _rb_stopped=0
        tool_xui_confirmed_stopped >/dev/null 2>&1 || _rb_stopped=0
      elif command -v systemctl >/dev/null 2>&1; then
        systemctl stop x-ui 2>/dev/null || _rb_stopped=0
        tool_xui_confirmed_stopped >/dev/null 2>&1 || _rb_stopped=0
      else
        _rb_stopped=0
      fi
      if [ "$_rb_stopped" -ne 1 ]; then
        echo "回滚前无法确认 x-ui 已停服（须 inactive/failed 且 MainPID=0），没有覆盖数据库，不要当已恢复；现状备份在 $pre_restore，请手动停服后处理。" >&2
        tool_history run "xui restore failed-rollback-incomplete"
        return 1
      fi
      # 完整回退并逐文件校验：三态 verified/unverified/incomplete，不冒充已恢复
      local rb_state="failed-rolled-back-verified"
      # 回退同样整组带 WAL、cfg/cert 原子装，不丢现状 WAL
      tool_xui_install_db "$pre_restore/etc-x-ui/x-ui.db" "$db_dst" 2>/dev/null || rb_state="failed-rollback-incomplete"
      if [ -f "$pre_restore/usr-local-x-ui-bin/config.json" ]; then
        tool_xui_install_file "$pre_restore/usr-local-x-ui-bin/config.json" "$cfg_dst" 600 2>/dev/null || rb_state="failed-rollback-incomplete"
      fi
      for f in "$pre_restore"/etc-x-ui/*.pem "$pre_restore"/etc-x-ui/*.crt "$pre_restore"/etc-x-ui/*.key "$pre_restore"/etc-x-ui/*.cer; do
        [ -f "$f" ] || continue
        tool_xui_install_file "$f" "$etc_dst/$(basename "$f")" 600 2>/dev/null || rb_state="failed-rollback-incomplete"
      done
      # 同 P1-04：回滚文件未完整退回也不启动，不在残缺文件上跑
      if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$was_active" -eq 1 ] \
         && [ "$rb_state" != "failed-rolled-back-verified" ]; then
        echo "回滚未完整，不启动 x-ui；现状备份在 $pre_restore，请人工核对文件后再手动 systemctl start x-ui。" >&2
      fi
      if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$was_active" -eq 1 ] \
         && [ "$rb_state" = "failed-rolled-back-verified" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl start x-ui || rb_state="failed-rollback-incomplete"
        local _rw=0
        while [ "$_rw" -lt 15 ] && [ "$(systemctl is-active x-ui 2>/dev/null)" != "active" ]; do
          sleep 1; _rw=$((_rw + 1))
        done
        if [ "$(systemctl is-active x-ui 2>/dev/null)" != "active" ]; then
          [ "$rb_state" = "failed-rolled-back-verified" ] && rb_state="failed-rollback-unverified"
          echo "回滚后 x-ui 未回到 active（当前 $(systemctl is-active x-ui 2>/dev/null || echo unknown)），不算已恢复。" >&2
        fi
      fi
      case "$rb_state" in
        failed-rolled-back-verified) echo "已退回现状备份并逐文件验证通过，服务状态：$(tool_xui_service_state)。请登录面板核对。" >&2 ;;
        failed-rollback-unverified) echo "已尝试退回现状备份，但有文件校验不一致，不要当已恢复；现状备份在 $pre_restore，请人工核对。" >&2 ;;
        *) echo "回滚未完成，有文件或服务没退回去，不要当已恢复；现状备份在 $pre_restore，请人工处理。" >&2 ;;
      esac
      tool_history run "xui restore $rb_state"
      return 1
    else
      echo "现状备份里没有数据库可退回，请手动处理，现状备份在 $pre_restore。" >&2
    fi
    tool_history run "xui restore failed-rollback-incomplete"
    return 1
  fi
  echo "恢复完成，服务状态：$(tool_xui_service_state)。请登录面板核对账号、入站和证书。"
  echo "现状备份保留在：$pre_restore（确认无误前不要删）"
  tool_history run "xui restore ok"
  return 0
}

tool_xui_update_check() {
  echo "== 3x-ui 更新检查（只查，不自动升级）=="
  echo "本机版本：$(tool_xui_version)"
  echo "新装/升级走官方 install.sh 最新版（已装不覆盖）"
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    echo "测试模式不联网，最新版本无法确认。"
  elif command -v curl >/dev/null 2>&1; then
    local latest
    latest=$(curl -fsSL --connect-timeout 10 --max-time 20 \
      "https://api.github.com/repos/MHSanaei/3x-ui/releases/latest" 2>/dev/null \
      | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1) || latest=""
    if [ -n "$latest" ]; then
      echo "上游最新发布：$latest（GitHub Releases，只读查询）"
    else
      echo "联网查询失败，最新版本无法确认（网络或 GitHub 接口问题）。"
    fi
  else
    echo "没有 curl，最新版本无法确认。"
  fi
  echo "升级提醒：搭子不自动升级、已装不覆盖重装。真要升级，先用菜单 6 备份，"
  echo "再按 3x-ui 官方方式升级；升级后回来用菜单 2 看状态、菜单 4 分开查面板与业务端口。"
}

tool_xui_install() {
  if tool_xui_installed; then
    echo "本机已装 3x-ui，不覆盖安装（覆盖可能重置面板账号、路径和节点配置）。"
    echo "要管现有面板用菜单 2 状态 / 3 服务 / 6 备份 / 8 更新检查；真要重装请先备份并自行按官方方式处理。"
    return 2
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    echo "安装 3x-ui 需要管理员权限。" >&2
    tool_xui_sudo_hint
    return 2
  fi
  echo "本机未检测到 3x-ui，下面走官方 install.sh 装最新版（危险确认后才下载运行）。"
  tool_run_external xui
}

# 原生 x-ui 管理菜单：官方 install.sh 把 x-ui.sh 装到 /usr/bin/x-ui，
# 无参运行即原生菜单。已装直接进它（保留原生 stdin/TTY，不套搭子菜单）。
tool_xui_native_cmd() {
  local bin
  bin=$(tool_sysroot_path /usr/bin/x-ui)
  if [ -x "$bin" ]; then
    if [ "${VPSDAZI_TEST_MODE:-}" != 1 ] && [ "$(id -u)" = 0 ]; then
      local real; real=$(readlink -f "$bin") || return 1
      # stat 掩码判定（find 失败会 fail-open）：属主 root 且组/其他不可写
      local _perm; _perm=$(stat -c %a "$real" 2>/dev/null)
      case "$_perm" in ''|*[!0-9]*) echo "无法确认 $real 权限（stat 失败），拒绝执行。" >&2; return 1 ;; esac
      if [ "$(stat -c %u "$real" 2>/dev/null)" != 0 ] || [ $((8#$_perm & 8#022)) -ne 0 ]; then
        echo "拒绝执行：$real 属主或权限不安全（权限 $_perm，组/其他可写或非 root 属主），先 chown root 并收紧权限。" >&2
        return 1
      fi
    fi
    printf '%s\n' "$bin"; return 0
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && command -v x-ui >/dev/null 2>&1; then
    [ "$(id -u)" != 0 ] || return 1
    command -v x-ui; return 0
  fi
  return 1
}

tool_xui_native() {
  local bin rc
  bin=$(tool_xui_native_cmd) || return 1
  echo "已装 3x-ui，直接进入原生 x-ui 管理菜单（$bin）；在菜单里选退出后回到搭子。"
  tool_run_tty "$bin"
  rc=$?
  tool_history run "xui native-menu exit=$rc"
  return "$rc"
}

# ---------- s-ui（sing-box 节点面板） ----------
# 官方 install.sh 把程序装到 /usr/local/s-ui、原生管理命令 s-ui
# （/usr/bin/s-ui）。已装直接进原生菜单；未装/半装走官方 install.sh
# 无参装/升级最新版，装完进原生菜单。不套搭子自有管理菜单。
tool_sui_installed() {
  [ -d "$(tool_sysroot_path /usr/local/s-ui)" ] && return 0
  [ -x "$(tool_sysroot_path /usr/bin/s-ui)" ] && return 0
  command -v s-ui >/dev/null 2>&1 && return 0
  return 1
}
tool_sui_native_cmd() {
  local bin
  bin=$(tool_sysroot_path /usr/bin/s-ui)
  if [ -x "$bin" ]; then
    if [ "${VPSDAZI_TEST_MODE:-}" != 1 ] && [ "$(id -u)" = 0 ]; then
      local real; real=$(readlink -f "$bin") || return 1
      local _perm; _perm=$(stat -c %a "$real" 2>/dev/null)
      case "$_perm" in ''|*[!0-9]*) echo "无法确认 $real 权限（stat 失败），拒绝执行。" >&2; return 1 ;; esac
      if [ "$(stat -c %u "$real" 2>/dev/null)" != 0 ] || [ $((8#$_perm & 8#022)) -ne 0 ]; then
        echo "拒绝执行：$real 属主或权限不安全（权限 $_perm，组/其他可写或非 root 属主），先 chown root 并收紧权限。" >&2
        return 1
      fi
    fi
    printf '%s\n' "$bin"; return 0
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && command -v s-ui >/dev/null 2>&1; then
    [ "$(id -u)" != 0 ] || return 1
    command -v s-ui; return 0
  fi
  return 1
}
tool_sui_native() {
  local bin rc
  bin=$(tool_sui_native_cmd) || return 1
  echo "已装 s-ui，直接进入原生 s-ui 管理菜单（$bin）。"
  tool_exit_hint sui
  tool_run_tty "$bin"
  rc=$?
  tool_history run "sui native-menu exit=$rc"
  return "$rc"
}
# s-ui 服务核对：装完/进菜单后看 s-ui.service 是否真在跑。
# 返回 0 运行中；非 0 时打印中文结论+下一步（不冒充装好能用）。
tool_sui_service_check() { # $1=时机说明（装完/退出菜单后）
  local st en
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    st="${VPSDAZI_TEST_SERVICE_STATE:-unknown}"; en="unknown"
  elif command -v systemctl >/dev/null 2>&1; then
    st=$(systemctl is-active s-ui 2>/dev/null | head -n 1)
    en=$(systemctl is-enabled s-ui 2>/dev/null | head -n 1)
  else
    st="unknown"; en="unknown"
  fi
  case "$st" in
    active)
      echo "s-ui 服务核对：运行中（active，开机自启 ${en:-无法确认}），面板可用。"
      return 0 ;;
    unknown|'')
      echo "s-ui 服务核对：无法确认 s-ui.service 是否在运行（读不到 systemd 状态）。下一步：手动 systemctl status s-ui 看状态，没跑就 systemctl enable --now s-ui 后再核对。" >&2
      tool_history run "sui service-check unknown ($1)"
      return 1 ;;
    *)
      echo "s-ui 服务核对：$1服务没有在运行（状态 ${st}，开机自启 ${en:-无法确认}），面板现在用不了，不要当装好。下一步：先 systemctl status s-ui 看为什么没起，再 systemctl enable --now s-ui 启动并设开机自启，起来后 systemctl is-active s-ui 应显示 active；也可以进 s-ui 原生菜单选启动。日志：journalctl -u s-ui -n 50。" >&2
      tool_history run "sui service-check not-active state=$st enabled=${en:-unknown} ($1)"
      return 1 ;;
  esac
}
tool_sui_center() {
  if [ "$#" -gt 0 ]; then
    echo "sui 不接受额外参数：$*（进原生菜单用数字选择）" >&2
    return 2
  fi
  if tool_sui_installed && tool_sui_native_cmd >/dev/null 2>&1; then
    if ! tool_is_tty; then
      echo "s-ui 已安装。进原生 s-ui 管理菜单请在终端里运行 vpsdazi 后选 s-ui，或直接敲 s-ui。"
      return 0
    fi
    tool_sui_native
    return $?
  fi
  if ! tool_is_tty; then
    echo "安装 s-ui 需要交互终端确认，当前不是交互终端，已拒绝执行。" >&2
    return 2
  fi
  if tool_sui_installed; then
    echo "检测到 s-ui 已装但原生管理命令不可用，走官方 install.sh 修复/升级到最新版。"
  else
    echo "本机未检测到 s-ui，走官方 install.sh 装最新版（sing-box 节点面板）。"
  fi
  tool_run_external sui
  local rc=$?
  if [ "$rc" -eq 0 ] && tool_sui_native_cmd >/dev/null 2>&1; then
    # 装完先核对服务真在跑：官方安装停在问答/服务没起时如实报，
    # 再进原生菜单让用户能当场启动，退出菜单后再核对一次定结果。
    tool_sui_service_check "装完后" || true
    tool_sui_native
    local native_rc=$?
    if tool_sui_service_check "退出菜单后"; then
      return 0
    fi
    [ "$native_rc" -ne 0 ] && return "$native_rc"
    return 1
  fi
  if [ "$rc" -eq 0 ]; then
    echo "s-ui 安装程序退出码为 0，但原生管理命令 s-ui 不可用，不能算装好。下一步：重跑本入口走官方 install.sh 修复，或手动 systemctl status s-ui 核对服务。" >&2
    return 1
  fi
  return "$rc"
}

# 管理中心入口：已装直接进原生 x-ui 菜单；未装走官方 install.sh 最新版，装完
# 进原生菜单；已装但找不到原生命令才退回搭子管理中心（状态/备份等）；
# 非 tty 只打印状态摘要不进交互。
# 半安装：程序文件在，但无数据库、无 systemd unit（上次安装中断）。
# 这种状态原生菜单只会显示 Panel Not Installed，不能当已装把人困在菜单里。
tool_xui_partial() {
  tool_xui_installed || return 1
  # 有数据库但无 unit 也是半安装（面板起不来）；修复安装保留数据库
  [ -f "$(tool_sysroot_path /etc/systemd/system/x-ui.service)" ] && return 1
  [ -f "$(tool_sysroot_path /lib/systemd/system/x-ui.service)" ] && return 1
  [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && return 1
  return 0
}

tool_xui_center() {
  if [ "$#" -gt 0 ]; then
    echo "xui 不接受额外参数：$*（进管理中心用数字选择）" >&2
    return 2
  fi
  if tool_xui_partial; then
    echo "检测到 3x-ui 半安装：程序文件在，但没有数据库和服务（上次安装可能中断），面板并未真正装好。"
    if ! tool_is_tty; then
      echo "修复安装需要交互终端确认，当前不是交互终端，已拒绝执行。" >&2
      return 2
    fi
    if confirm_danger "重新走官方 install.sh 最新版安装修复吗？（会覆盖程序文件，不删已有数据）"; then
      tool_run_external xui
      local rc=$?
      if [ "$rc" -eq 0 ] && ! tool_xui_partial && tool_xui_native_cmd >/dev/null 2>&1; then
        tool_xui_native
        return $?
      fi
      return "$rc"
    fi
    echo "已取消。也可以直接敲 x-ui 进原生菜单自行处理。"
    return 2
  fi
  if tool_xui_installed; then
    if ! tool_is_tty; then
      echo "3x-ui 已安装：状态检查摘要（非交互终端，只打印不进菜单）"
      tool_xui_status
      echo "进原生 x-ui 管理菜单请在终端里运行 vpsdazi 后选 xui，或直接敲 x-ui。"
      return 0
    fi
    if tool_xui_native_cmd >/dev/null 2>&1; then
      echo "3x-ui 已安装。回车=原生 x-ui 菜单；输入 2=搭子管理中心（备份菜单 6 / 恢复菜单 7 在那里）"
      _tool_prompt '请选择 [回车原生 / 2 搭子管理中心]：'
      local _xc; IFS=$' \t' read -r _xc || _xc=""
      if [ "$_xc" = "2" ]; then tool_xui_center_menu; return $?; fi
      tool_xui_native
      return $?
    fi
    echo "已检测到 3x-ui，但原生管理命令不可用，退回搭子管理中心（状态/备份/恢复）。本次不重装、不覆盖。"
    tool_xui_center_menu
    return $?
  fi
  if ! tool_is_tty; then
    echo "本机未检测到 3x-ui。安装需要交互终端确认，当前不是交互终端，已拒绝执行。" >&2
    return 2
  fi
  echo "本机未检测到 3x-ui，走官方 install.sh 装最新版。"
  tool_xui_install
  local rc=$?
  if [ "$rc" -eq 0 ] && tool_xui_installed && tool_xui_native_cmd >/dev/null 2>&1; then
    tool_xui_native
    return $?
  fi
  return "$rc"
}

# 搭子管理中心（原生命令缺失时的兜底；状态/服务/端口/安全/备份/恢复）
tool_xui_center_menu() {
  local installed=0
  tool_xui_installed && installed=1
  if ! tool_is_tty; then
    if [ "$installed" -eq 1 ]; then
      echo "3x-ui 已安装：状态检查摘要（非交互终端，只打印不进菜单）"
      tool_xui_status
      echo "进管理中心（服务/端口/安全/备份/恢复/更新检查）请在终端里运行 vpsdazi 后选 xui。"
      return 0
    fi
    echo "本机未检测到 3x-ui。安装需要交互终端确认，当前不是交互终端，已拒绝执行。" >&2
    return 2
  fi
  if [ "$installed" -eq 1 ]; then
    tool_xui_status
    echo ""
  fi
  local choice rc
  while true; do
    echo "== 3x-ui 管理中心 =="
    if [ "$installed" -eq 1 ]; then
      _tool_option 1 '安装（本机已装，不覆盖安装）' '' plain
    else
      _tool_option 1 '安装 3x-ui（官方 install.sh 最新版，未装先选这个——输 1 安装）' '' plain
    fi
    _tool_option 2 '运行状态（面板/Xray/服务/日志摘要，只读）' '' plain
    _tool_option 3 '服务管理（启动/停止/重启，确认后执行）' '' plain
    _tool_option 4 '端口检查（面板端口与业务端口分开，只读）' '' plain
    _tool_option 5 '安全检查（版本/入口暴露/2FA，只读，确认不了明说）' '' plain
    _tool_option 6 '备份（数据库+配置+证书到状态目录并校验）' '' plain
    _tool_option 7 '恢复验证（先验完整性，真正恢复危险确认+先备份现状）' danger plain
    _tool_option 8 '更新检查（只查不自动升级）' '' plain
    _tool_option 0 '返回' '' plain
    _tool_prompt '请选择 [0-8]（回车默认 0，返回）：'
    if ! IFS=$' \t' read -r choice; then echo ""; return 0; fi
    rc=0
    case "$choice" in
      0|"") return 0 ;;
      1) tool_xui_install || rc=$? ;;
      2) tool_xui_status || rc=$? ;;
      3)
        if [ "$installed" -eq 1 ]; then tool_xui_service_manage || rc=$?;
        else echo "还没装 3x-ui，先选 1 安装。"; fi ;;
      4) tool_xui_ports || rc=$? ;;
      5) tool_xui_security || rc=$? ;;
      6)
        if [ "$installed" -eq 1 ]; then tool_xui_backup || rc=$?;
        else echo "还没装 3x-ui，没有可备份的数据库，先选 1 安装。"; fi ;;
      7) tool_xui_restore "$(tool_xui_state_base)" || rc=$? ;;
      8) tool_xui_update_check || rc=$? ;;
      *) echo "没看懂「$choice」，输入 0-8 选择。" ;;
    esac
    # 安装后刷新已装状态，菜单文案随之变化
    if tool_xui_installed; then installed=1; else installed=0; fi
    echo ""
  done
}


# 官方二进制适配器：NextTrace 官方最新版 / Ookla Speedtest 官方当前版包。
# 直下官方资产运行，不改 apt 源。
tool_run_binary() {
  local id="$1"; shift
  if [ "$#" -gt 0 ]; then echo "$id 不接受额外参数：$*。" >&2; return 2; fi
  if ! tool_is_tty; then echo "$id 需要交互确认；当前不是交互终端，已拒绝。" >&2; return 2; fi
  local arch url name impact
  arch=$(uname -m 2>/dev/null || echo unknown)
  tool_ensure_deps "$id" || return 1
  url=$(tool_lock_binary "$id" "$arch" | cut -f1)
  if [ -z "$url" ]; then echo "$id 不支持架构 $arch 或官方最新版解析失败，未执行。"; return 2; fi
  if [ "$id" = "nexttrace" ]; then
    name="NextTrace（官方最新版）"; impact="探测到目标的路径；每跳IP会发给NextTrace官方API标注地理/线路；需要root运行（ICMP探测），普通用户会被运行前检查拦下"
  else
    name="Ookla Speedtest（官方当前版）"; impact="官方测速耗流量（宽带大时可达GB级），结果上传Ookla并生成链接；首次运行请阅读并自行确认许可与隐私条款"
  fi
  echo "正在准备 $name……"
  [ "${VPSDAZI_VERBOSE:-}" != 1 ] || echo "下载：$url"
  echo "影响：$impact"
  # 选了就直接运行，不重复确认；只有 Speedtest 耗流量危险确认一次
  if [ "$id" != "nexttrace" ]; then
    tool_require_fn confirm_danger "运行 $id" || return 1
    if ! confirm_danger "确认运行 $id 吗？测速耗流量，这是危险确认，输入 y 才继续。"; then echo "已取消，没有下载也没有运行。"; return 2; fi
  fi
  command -v curl >/dev/null 2>&1 || { echo "没有 curl，未执行。" >&2; return 1; }
  local tmpdir file rc target=""
  tmpdir=$(mktemp -d "$(tool_tmp_base "$id")/vpsdazi-tool.XXXXXX") || return 1
  file="$tmpdir/pkg"
  if ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 "$url" -o "$file"; then echo "下载失败，未执行。" >&2; rm -rf "$tmpdir"; tool_history run "$id download-failed"; return 1; fi
  if [ "$id" = "nexttrace" ]; then
    chmod +x "$file"
    _tool_prompt '输入要追踪的目标域名或IP（回车取消）：'
    IFS= read -r target || target=""
    case "$target" in ''|*[[:space:]]*|-*) echo "目标为空或不合法，已取消。" >&2; rm -rf "$tmpdir"; return 2 ;; esac
    tool_exit_hint "$id"
    tool_run_tty "$file" "$target"; rc=$?
  else
    if ! mkdir -p "$tmpdir/x" || ! tar --no-same-owner -xzf "$file" -C "$tmpdir/x" speedtest 2>/dev/null; then echo "解包失败，未执行。" >&2; rm -rf "$tmpdir"; return 1; fi
    chmod +x "$tmpdir/x/speedtest"
    tool_exit_hint "$id"
    tool_run_tty "$tmpdir/x/speedtest"; rc=$?
  fi
  rm -rf "$tmpdir"; tool_history run "$id exit=$rc"; echo "$id 已结束，退出码 $rc。"; return "$rc"
}


# 大文件工具的临时目录必须落在磁盘：/tmp 常是 tmpfs（约半内存），
# NodeQuality 的 BenchOs.tar.gz 有 298MB，442MB 机器 /tmp 仅 222M，
# 下载写满失败（真机实证 rc=6/23）。这类工具改用状态目录下 tmp。
tool_tmp_base() { # $1=id
  # 全部第三方工具临时目录放状态目录（真实磁盘）：/tmp 常是小 tmpfs，
  # 大二进制解包（nezha 46M 等）+ 被杀遗留会把 tmpfs 撑满致解包失败（真机实证）。
  local dir; dir=$(state_ensure_dir 2>/dev/null) || { printf '%s' "${TMPDIR:-/tmp}"; return; }
  mkdir -p "$dir/tmp" 2>/dev/null && chmod 700 "$dir/tmp" 2>/dev/null
  # 清理自己遗留的旧临时目录（>1 天、严格命名、非软链接），防中断残留累积
  find "$dir/tmp" -maxdepth 1 -name 'vpsdazi-tool.*' -type d -mmin +1440 -exec rm -rf -- {} + 2>/dev/null || true
  find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'vpsdazi-tool.*' -type d -user root -mmin +1440 -exec rm -rf -- {} + 2>/dev/null || true
  printf '%s' "$dir/tmp"
}

# POSIX sh 单引号转义：script -c / acme reloadcmd 可能由 dash 执行，
# bash 的 printf %q 会生成 dash 解析不了的转义，一律用单引号形式。
_tool_posix_quote() { # $1=原样字符串 -> '...'（内部单引号写成 '\'')
  local _q
  _q=$(printf '%s' "$1" | sed "s/'/'\\\\''/g")
  printf "'%s'" "$_q"
}
# 外部脚本通用流程：官方最推荐命令原样、最新版、不锁版本、不加
# 隐私/受限参数。等价于 bash <(curl -Ls <官方入口>) [官方交互选择符]；
# 先下载到私有临时目录再 bash 运行（stdin 仍接终端，原生交互不变）。
tool_run_external() {
  local id="$1"; shift
  if [ "${VPSDAZI_TEST_MODE:-}" != 1 ] && ! tool_release_gate "$id"; then
    echo "此工具尚未开放执行，已阻止下载和运行。" >&2; return 2
  fi
  local repo url args_str impact
  repo=$(tool_lock_field "$id" repo)
  url=$(tool_lock_field "$id" path)
  args_str=$(tool_lock_field "$id" args)
  impact=$(tool_lock_field "$id" impact)
  case "$url" in
    https://*) ;;
    *) echo "$id 还没有登记官方入口，尚未开放执行。" >&2; return 2 ;;
  esac
  if ! tool_is_tty; then
    echo "$id 需要交互终端运行官方脚本；当前不是交互终端，已拒绝执行。" >&2
    return 2
  fi
  if [ "$#" -gt 0 ]; then
    echo "$id 不接受额外参数：$*（按官方入口原样运行，进原生界面后选择）。" >&2
    return 2
  fi
  local danger=0
  case "$id" in
    xui|sui|tcpfit|tcpquality|nodequality|netquality|warp|yabs|hardwarequality|unlock-media) danger=1 ;;
  esac
  if [ "$id" = "tcpfit" ]; then
    # 配置所有权协调：搭子管的 BBR/Swap 配置存在时先告知可能被接管
    if [ -e "$(tool_sysroot_path /etc/sysctl.d/99-vpsdazi-bbr.conf)" ]; then
      echo "注意：检测到搭子管理的 BBR 配置（/etc/sysctl.d/99-vpsdazi-bbr.conf）。tcpfit 调优可能接管 BBR/TCP 参数与 Swap，之后以 tcpfit 自身快照/回滚为准，搭子不再自动覆盖这些参数。"
    fi
    if [ "${D_TCPFIT:-no}" = "yes" ]; then
      echo "检测到 tcpfit 已有痕迹：优先用它自身的状态查看、快照与 rollback，不要和搭子的 BBR/Swap 步骤叠加管理同一批参数。"
    fi
  fi
  echo "== 运行工具：$id（官方最新版，$repo）=="
  if [ "${VPSDAZI_VERBOSE:-}" = 1 ]; then
    echo "将执行：bash <(curl -Ls $url)${args_str:+ $args_str}"
    echo "影响：$impact"
  elif [ "$id" = ipquality ]; then
    echo '查询会向第三方数据源发送出口 IP；报告链接在原生菜单里选。'
  fi
  # 一条龙内已确认过一次时，调用方用内部标记跳过二次确认（仅该次调用）
  if [ "$danger" -eq 1 ] && [ "${_VPSDAZI_INTERNAL_SKIP_DANGER:-}" = "1" ]; then
    danger=0
  fi
  if [ "$danger" -eq 1 ]; then
    case "$id" in
      nodequality|netquality)
        echo "提醒：它还会下载后续内容并可能上传报告，耗时耗流量；重要业务机先快照或换测试机。" ;;
    esac
    tool_require_fn confirm_danger "运行 $id" || return 1
    if ! confirm_danger "确认运行 $id 吗？这是危险确认，输入 y 才继续。"; then
      echo "已取消，没有下载也没有运行。"
      return 2
    fi
  fi
  # TERM 规范化须在拼 env -i 参数前做：参数在调用方展开，
  # tool_run_tty 里的规范化会被 env -i 的 TERM=dumb 覆盖，
  # whiptail/clear 直接失败退出（真机实证 HardwareQuality 静默退出码 1）。
  case "${TERM:-}" in ''|unknown|dumb) TERM=xterm-256color; export TERM ;; esac
  # iperf3 守护：tcpfit 会装 iperf3、netquality 依赖含 iperf3，
  # 补依赖/运行前先记录原状态，任何失败返回路径都收尾清理。
  local _iperf_guard=0
  case "$id" in tcpfit|netquality) tool_iperf3_guard_begin; _iperf_guard=1 ;; esac
  # 先静默补必要依赖（含 curl），不卡在缺命令上
  if ! tool_ensure_deps "$id"; then
    [ "$_iperf_guard" -eq 1 ] && tool_iperf3_guard_end
    return 1
  fi
  if ! command -v curl >/dev/null 2>&1; then
    echo "没有 curl，无法下载官方脚本，未执行。" >&2
    [ "$_iperf_guard" -eq 1 ] && tool_iperf3_guard_end
    return 1
  fi
  local tmpdir script rc script_name
  tmpdir=$(mktemp -d "$(tool_tmp_base "$id")/vpsdazi-tool.XXXXXX") || {
    echo "无法创建临时目录，未执行。" >&2
    [ "$_iperf_guard" -eq 1 ] && tool_iperf3_guard_end
    return 1; }
  script_name=$(basename "$url")
  case "$script_name" in *.sh) ;; *) script_name="entry.sh" ;; esac
  script="$tmpdir/$script_name"
  if ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 120 "$url" -o "$script"; then
    echo "下载失败：$url，未执行任何第三方代码。" >&2
    rm -rf "$tmpdir"
    tool_history run "$id download-failed"
    [ "$_iperf_guard" -eq 1 ] && tool_iperf3_guard_end
    return 1
  fi
  chmod 700 "$tmpdir" 2>/dev/null || true
  # args_str 只含官方交互选择符（如 -I），按空格拆分
  local IFS=$' \t\n'
  local -a run_args=()
  # shellcheck disable=SC2206
  [ -n "$args_str" ] && run_args=($args_str)
  # 第三方最小环境：env -i 只给 PATH/HOME/TERM/LANG/TMPDIR 与代理，
  # root 运行非沙箱如实告知；命令与参数本身按官方原样。
  case "$id" in nodequality|netquality|hardwarequality) echo "注意：$id 以 root 运行、非沙箱隔离，会下载后续内容；已在私有临时目录运行（NodeQuality 另用临时 chroot，均非沙箱）。" ;; esac
  tool_exit_hint "$id"
  if [ "$id" = nodequality ]; then
    # 上游 post_cleanup 正常完成也 exit 1（真机实证：报告链接已生成
    # 仍退出码 1）。临时目录内留一份输出提取报告链接为成功证据，
    # 用完随临时目录删除，不存状态目录。
    local nq_tmpdir="${TMPDIR:-}"
    [ -n "$nq_tmpdir" ] && [ -d "$nq_tmpdir" ] || nq_tmpdir="$tmpdir"
    local -a nq_env=(
      "PATH=$PATH" "HOME=${HOME:-/root}" "TERM=${TERM:-xterm}"
      "LANG=${LANG:-C.UTF-8}" "TMPDIR=$nq_tmpdir"
      "DEBIAN_FRONTEND=noninteractive" "NEEDRESTART_MODE=l"
    )
    local _pv
    for _pv in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY \
               no_proxy NO_PROXY all_proxy ALL_PROXY; do
      [ -n "${!_pv:-}" ] && nq_env+=("$_pv=${!_pv}")
    done
    local nq_cmd="" _tok
    for _tok in env -i "${nq_env[@]}" bash "$script" "${run_args[@]+"${run_args[@]}"}"; do
      nq_cmd="$nq_cmd $(_tool_posix_quote "$_tok")"
    done
    if command -v script >/dev/null 2>&1 \
       && script --help 2>&1 | grep -q -- '--return'; then
      ( cd "$tmpdir" && tool_run_tty script -q -e -c "exec$nq_cmd" "$tmpdir/nq.log" )
      rc=$?
    else
      # shellcheck disable=SC2016 # $1/$@ 是内层 bash 的位置参数，故意不展开
      ( cd "$tmpdir" && tool_run_tty bash -c 'log=$1; shift; "$@" 2>&1 | tee "$log"; exit "${PIPESTATUS[0]}"' _ "$tmpdir/nq.log" env -i "${nq_env[@]}" bash "$script" "${run_args[@]+"${run_args[@]}"}" )
      rc=$?
    fi
    _nq_link=$(sed -e 's/\x1b\[[0-9;?]*[A-Za-z]//g' -e 's/\x1b\][^\x07]*\x07//g' -e 's/\r//g' "$tmpdir/nq.log" 2>/dev/null \
      | grep -ao 'https://nodequality.com/r/[^[:space:][:cntrl:]]*' | head -1)
    _nq_link=$(printf '%s' "$_nq_link" | sed 's/[).,;]*$//')
    if [ -n "$_nq_link" ]; then
      echo ""
      echo "NodeQuality 报告链接（复制到浏览器打开）："
      echo "$_nq_link"
      if [ "$rc" -ne 0 ]; then
        echo "（上游清理后退出码为 $rc，属其已知问题；报告已生成，按成功处理。）"
        rc=0
      fi
    elif [ "$rc" -eq 0 ]; then
      echo "提醒：NodeQuality 已结束但没找到报告链接（可能上传失败），上面输出即完整结果。"
    else
      echo "NodeQuality 没有成功（退出码 $rc）且没找到报告链接，看上面输出排查，不要当成已生成报告。" >&2
    fi
  else
    # tcpfit 同样直跑原生菜单，不存输出日志
    ( cd "$tmpdir" && tool_run_tty env -i PATH="$PATH" HOME="${HOME:-/root}" TERM="${TERM:-xterm}" LANG="${LANG:-C.UTF-8}" TMPDIR="${TMPDIR:-/tmp}" DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l ${http_proxy:+http_proxy="$http_proxy"} ${https_proxy:+https_proxy="$https_proxy"} ${HTTP_PROXY:+HTTP_PROXY="$HTTP_PROXY"} ${HTTPS_PROXY:+HTTPS_PROXY="$HTTPS_PROXY"} ${no_proxy:+no_proxy="$no_proxy"} ${NO_PROXY:+NO_PROXY="$NO_PROXY"} ${all_proxy:+all_proxy="$all_proxy"} ${ALL_PROXY:+ALL_PROXY="$ALL_PROXY"} bash "$script" "${run_args[@]+"${run_args[@]}"}" )
    rc=$?
  fi
  rm -rf "$tmpdir"
  local _guard_rc=0
  if [ "$_iperf_guard" -eq 1 ]; then tool_iperf3_guard_end; _guard_rc=$?; fi
  tool_history run "$id exit=$rc"
  echo "$id 已结束，退出码 $rc。"
  if [ "$rc" -eq 0 ] && [ "$_guard_rc" -ne 0 ]; then return 1; fi
  return "$rc"
}



# 用户参数串安全分词：引号感知解析（单双引号/转义，未闭合拒绝，
# 不用 eval）、%q 回显完整命令再确认；删除词解析后逐词判定。
# 用法：tool_args_confirm <程序名> <参数串> <删除词...>; 成功把词填入
# 全局数组 TOOL_USER_ARGS，取消返回 2。
TOOL_USER_ARGS=()
# 引号感知分词（不用 eval）：单引号内全字面、双引号内 \" \\ \$ \` 转义、
# 引号外反斜杠转义下一字符；未闭合引号返回 1。结果填 TOOL_USER_ARGS。
tool_args_parse() { # $1=参数串
  local raw="$1" i ch cur="" has=0 state=plain
  TOOL_USER_ARGS=()
  local LC_ALL=C.UTF-8
  for ((i=0;i<${#raw};i++)); do
    ch=${raw:i:1}
    case "$state" in
      single)
        if [ "$ch" = "'" ]; then state=plain; else cur+="$ch"; fi ;;
      double)
        case "$ch" in
          '"') state=plain ;;
          "\\")
            i=$((i+1))
            [ "$i" -lt "${#raw}" ] || return 1
            ch=${raw:i:1}
            case "$ch" in '"'|"\\"|'$'|'`') cur+="$ch" ;; *) cur+="\\$ch" ;; esac ;;
          *) cur+="$ch" ;;
        esac ;;
      *)
        case "$ch" in
          ' '|$'\t'|$'\n')
            if [ "$has" -eq 1 ]; then TOOL_USER_ARGS+=("$cur"); cur=""; has=0; fi ;;
          "'") state=single; has=1 ;;
          '"') state=double; has=1 ;;
          "\\")
            i=$((i+1))
            [ "$i" -lt "${#raw}" ] || return 1
            cur+="${raw:i:1}"; has=1 ;;
          *) cur+="$ch"; has=1 ;;
        esac ;;
    esac
  done
  [ "$state" = "plain" ] || return 1
  [ "$has" -eq 1 ] && TOOL_USER_ARGS+=("$cur")
  return 0
}
tool_args_confirm() {
  local prog="$1" raw="$2"; shift 2
  if ! tool_args_parse "$raw"; then
    echo "参数里的引号没有闭合（单/双引号要成对），没有执行。带空格的路径这样写：'/tmp/my dir'。" >&2
    return 2
  fi
  local w d is_del=0
  for w in "${TOOL_USER_ARGS[@]+"${TOOL_USER_ARGS[@]}"}"; do
    for d in "$@"; do
      # 删除词可带 * 通配（如 --delete-*）；无通配时也认 --flag=value 形式，
      # 防 --prune=true / --max-delete=0 这类写法绕过逐词相等判定。
      # 判定在引号解析后逐词做：引号藏不住删除词，也不会误伤路径。
      # shellcheck disable=SC2053,SC2254 # $d 故意作通配模式匹配
      case "$w" in $d|$d=*) is_del=1 ;; esac
    done
  done
  # 回显用 %q：带空格/特殊字符的参数一眼看清边界，不靠猜
  local _shown="$prog" _q
  for w in "${TOOL_USER_ARGS[@]+"${TOOL_USER_ARGS[@]}"}"; do
    printf -v _q '%q' "$w"; _shown="$_shown $_q"
  done
  echo "将运行：$_shown"
  if [ "$is_del" -eq 1 ]; then
    echo "警告：含删除/覆盖类操作，删掉的通常找不回；能预览的先预览（rclone 加 --dry-run，restic forget 加 --dry-run）再执行。"
    tool_require_fn confirm_danger "$prog 删除操作" || return 1
    confirm_danger "确认执行上面的完整命令吗？" || { echo "已取消。"; return 2; }
  else
    tool_require_fn confirm_yes "$prog 运行" || return 1
    confirm_yes "确认运行上面的完整命令吗？" || { echo "已取消。"; return 2; }
  fi
  return 0
}

# ---------- 已装归档工具管理（caddy/nezha/ddns） ----------
# 原则：已装不重复下载覆盖、不动已有配置；升级只换程序文件本身，
# 先备份旧程序、原子替换、验证新版与服务状态，失败自动回滚旧程序
# 并再次验证。停止/重启/升级/部署服务都要危险确认。

tool_archive_cmd_name() {
  case "$1" in
    caddy) echo "caddy" ;; nezha) echo "nezha-agent" ;; ddns) echo "ddns-go" ;;
    restic) echo "restic" ;; rclone) echo "rclone" ;; *) echo "$1" ;;
  esac
}
tool_archive_svc_name() {
  case "$1" in
    caddy) echo "caddy" ;; nezha) echo "nezha-agent" ;; ddns) echo "ddns-go" ;;
    *) echo "" ;;
  esac
}
tool_archive_ver_arg() {
  case "$1" in ddns|nezha) echo "-v" ;; caddy|restic) echo "version" ;; *) echo "--version" ;; esac
}
tool_archive_bin_version() { # $1=id $2=bin -> 首行版本，拿不到输出空
  local out=""
  [ -x "$2" ] || { printf '%s' ""; return 0; }
  if command -v timeout >/dev/null 2>&1; then
    out=$(timeout 5 "$2" "$(tool_archive_ver_arg "$1")" 2>/dev/null | head -n 1)
  else
    out=$("$2" "$(tool_archive_ver_arg "$1")" 2>/dev/null | head -n 1)
  fi
  printf '%s' "$out"
}
# 原子替换文件：同目录随机临时名写入后 mv，防预置软链接写穿。
tool_atomic_replace_file() { # $1=src $2=dest $3=mode
  local tmp
  mkdir -p "$(dirname "$2")" || return 1
  [ ! -L "$2" ] || { echo "拒绝替换软链接：$2" >&2; return 1; }
  tmp=$(mktemp "$(dirname "$2")/.vpsdazi-replace.XXXXXX") || return 1
  if cp "$1" "$tmp" && chmod "$3" "$tmp" && mv -f "$tmp" "$2"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}
# 原子写文本文件（unit/Caddyfile）：内容从 stdin，随机临时名后 mv。
tool_atomic_write_file() { # $1=dest $2=mode
  local tmp
  mkdir -p "$(dirname "$1")" || return 1
  [ ! -L "$1" ] || { echo "拒绝写入软链接：$1" >&2; return 1; }
  tmp=$(mktemp "$(dirname "$1")/.vpsdazi-write.XXXXXX") || return 1
  if cat > "$tmp" && chmod "$2" "$tmp" && mv -f "$tmp" "$1"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}
tool_archive_backup_bin() { # $1=cmd_name $2=dest -> 输出备份路径
  local bak_dir bak
  if declare -F state_dir >/dev/null 2>&1; then bak_dir="$(state_dir)/backups/tool-bin";
  else bak_dir="${TMPDIR:-/tmp}/vpsdazi-tool-bin"; fi
  mkdir -p "$bak_dir" 2>/dev/null && chmod 700 "$bak_dir" 2>/dev/null
  [ ! -L "$bak_dir" ] || return 1
  bak=$(mktemp "$bak_dir/$1.bak-$(date +%Y%m%d%H%M%S).XXXXXX") || return 1
  if cp -p "$2" "$bak" && chmod 600 "$bak" && cmp -s "$2" "$bak"; then
    printf '%s' "$bak"; return 0
  fi
  rm -f "$bak"
  return 1
}
tool_svc_state() { # $1=svc -> is-active 值或 unknown
  command -v systemctl >/dev/null 2>&1 || { echo "unknown"; return 0; }
  local st; st=$(systemctl is-active "$1" 2>/dev/null)
  printf '%s' "${st:-unknown}"
}
tool_svc_enabled() {
  command -v systemctl >/dev/null 2>&1 || { echo "unknown"; return 0; }
  local st; st=$(systemctl is-enabled "$1" 2>/dev/null)
  printf '%s' "${st:-unknown}"
}
tool_svc_state_zh() {
  case "$(tool_svc_state "$1")" in
    active) echo "运行中（active）" ;; inactive) echo "已停止（inactive）" ;;
    failed) echo "启动失败（failed）" ;; activating) echo "启动中（activating）" ;;
    deactivating) echo "停止中（deactivating）" ;; *) echo "无法确认" ;;
  esac
}
tool_svc_enabled_zh() {
  case "$(tool_svc_enabled "$1")" in
    enabled) echo "已开启（enabled）" ;; disabled) echo "未开启（disabled）" ;;
    masked) echo "已屏蔽（masked）" ;; static) echo "静态（static，随依赖启动）" ;;
    *) echo "无法确认" ;;
  esac
}
# 有界等待服务到目标状态：$1=svc $2=active|inactive
tool_svc_wait() {
  local i=0 st
  while [ "$i" -lt 10 ]; do
    st=$(tool_svc_state "$1")
    if [ "$2" = "active" ] && [ "$st" = "active" ]; then return 0; fi
    # 等停只认 inactive/failed 终态：deactivating/unknown/activating
    # 都不算已停，继续等到超时判失败，不假成功
    if [ "$2" = "inactive" ] && { [ "$st" = "inactive" ] || [ "$st" = "failed" ]; }; then return 0; fi
    sleep 1; i=$((i + 1))
  done
  local _fin; _fin=$(tool_svc_state "$1")
  [ "$_fin" = "$2" ] || { [ "$2" = "inactive" ] && [ "$_fin" = "failed" ]; }
}
tool_svc_restart_verified() { # $1=id $2=svc
  tool_require_fn confirm_danger "重启 $2" || return 1
  confirm_danger "确认重启 $2 服务吗？重启期间该服务短暂中断，输入 y 继续。" \
    || { echo "已取消，没有重启 $2。"; return 2; }
  if systemctl restart "$2" 2>/dev/null && tool_svc_wait "$2" active; then
    echo "$2 已重启并验证运行（$(tool_svc_state_zh "$2")，开机自启$(tool_svc_enabled_zh "$2")）。"
    tool_history run "$1 exists restart verified"
    return 0
  fi
  echo "警告：$2 重启后未验证运行（$(tool_svc_state_zh "$2")），查 systemctl status $2；journalctl -u $2 -n 50" >&2
  tool_history run "$1 exists restart unverified"
  return 1
}
tool_svc_stop_verified() { # $1=id $2=svc $3=停后影响说明
  if [ "$(tool_svc_state "$2")" != "active" ]; then
    echo "$2 当前没有在运行（$(tool_svc_state_zh "$2")），不用停。开机自启$(tool_svc_enabled_zh "$2")，重启机器后仍可能自动启动。"
    return 0
  fi
  tool_require_fn confirm_danger "停止 $2" || return 1
  confirm_danger "确认停止 $2 服务吗？$3 输入 y 继续。" \
    || { echo "已取消，没有停止 $2。"; return 2; }
  if systemctl stop "$2" 2>/dev/null && tool_svc_wait "$2" inactive; then
    echo "$2 已停止并验证（$(tool_svc_state_zh "$2")）。开机自启状态未改（$(tool_svc_enabled_zh "$2")），重启机器后可能自动启动；彻底禁用：systemctl disable $2。"
    tool_history run "$1 exists stop verified"
    return 0
  fi
  echo "警告：$2 停止未验证（$(tool_svc_state_zh "$2")），查 systemctl status $2。" >&2
  tool_history run "$1 exists stop unverified"
  return 1
}
# 下载官方最新版归档并解出程序：$1=id $2=tmpdir，成功把路径放 TOOL_ARCHIVE_BIN
TOOL_ARCHIVE_BIN=""
tool_archive_fetch_locked() {
  local id="$1" tmpdir="$2" arch url
  TOOL_ARCHIVE_BIN=""
  arch=$(uname -m 2>/dev/null || echo unknown)
  tool_ensure_deps "$id" || return 1
  url=$(tool_lock_binary "$id" "$arch" | cut -f1)
  if [ -z "$url" ]; then
    echo "$id 暂不支持架构 $arch 或官方最新版解析失败，未执行。" >&2; return 2
  fi
  command -v curl >/dev/null 2>&1 || { echo "没有 curl，未执行。" >&2; return 1; }
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 \
    "$url" -o "$tmpdir/pkg" || { echo "下载官方最新版失败，未替换现有程序。" >&2; return 1; }
  mkdir -p "$tmpdir/x" || return 1
  case "$url" in
    *.tar.gz|*.tgz) tar --no-same-owner -xzf "$tmpdir/pkg" -C "$tmpdir/x" ;;
    *.zip) unzip -q -o "$tmpdir/pkg" -d "$tmpdir/x" ;;
    *.bz2) bunzip2 -kc "$tmpdir/pkg" > "$tmpdir/x/restic" ;;
    *) echo "官方包格式无法确认，未执行。" >&2; return 1 ;;
  esac || { echo "解包官方最新版失败，未替换现有程序。" >&2; return 1; }
  case "$id" in
    caddy) TOOL_ARCHIVE_BIN=$(find "$tmpdir/x" -name caddy -type f | head -1) ;;
    nezha) TOOL_ARCHIVE_BIN=$(find "$tmpdir/x" -name 'nezha-agent*' -type f | head -1) ;;
    ddns) TOOL_ARCHIVE_BIN=$(find "$tmpdir/x" -name ddns-go -type f | head -1) ;;
    restic) TOOL_ARCHIVE_BIN="$tmpdir/x/restic" ;;
    rclone) TOOL_ARCHIVE_BIN=$(find "$tmpdir/x" -name rclone -type f | head -1) ;;
  esac
  if [ -z "$TOOL_ARCHIVE_BIN" ] || [ ! -f "$TOOL_ARCHIVE_BIN" ]; then
    echo "官方包内没找到程序，未替换现有程序。" >&2; return 1
  fi
  chmod +x "$TOOL_ARCHIVE_BIN" || return 1
  return 0
}
# 升级到官方最新版：备份旧程序 -> 原子替换 -> 验证版本/服务 -> 失败回滚。
# 只换程序文件，配置文件一律不动。服务原来没在跑，升级后也不擅自启动。
tool_archive_upgrade_locked() { # $1=id $2=svc(可空) $3=dest
  local id="$1" svc="$2" dest="$3"
  local cmd_name old_ver was_active=0
  cmd_name=$(tool_archive_cmd_name "$id")
  old_ver=$(tool_archive_bin_version "$id" "$dest")
  [ -n "$svc" ] && [ "$(tool_svc_state "$svc")" = "active" ] && was_active=1
  echo "升级 $cmd_name 到官方最新版（当前：${old_ver:-无法确认}）。"
  echo "只替换程序文件 $dest，已有配置不改动；旧程序先备份，新版验证失败自动回滚。"
  [ "$was_active" -eq 1 ] && echo "服务 $svc 正在运行，替换后会重启它验证新版，期间短暂中断。"
  tool_require_fn confirm_danger "升级 $cmd_name" || return 1
  confirm_danger "确认升级 $cmd_name 到官方最新版吗？输入 y 继续。" \
    || { echo "已取消，没有升级 $cmd_name。"; return 2; }
  local tmpdir new_bin new_ver bak=""
  tmpdir=$(mktemp -d "$(tool_tmp_base "$id")/vpsdazi-tool.XXXXXX") || return 1
  if ! tool_archive_fetch_locked "$id" "$tmpdir"; then
    rm -rf "$tmpdir"; return 1
  fi
  new_bin="$TOOL_ARCHIVE_BIN"
  new_ver=$(tool_archive_bin_version "$id" "$new_bin")
  if [ -z "$new_ver" ]; then
    echo "新版程序运行验证失败（版本命令无输出），未替换现有程序。" >&2
    rm -rf "$tmpdir"; return 1
  fi
  echo "新版版本：$new_ver"
  if [ -e "$dest" ]; then
    bak=$(tool_archive_backup_bin "$cmd_name" "$dest") \
      || { echo "备份旧程序失败，未升级。" >&2; rm -rf "$tmpdir"; return 1; }
    echo "旧程序已备份并校验：$bak"
  fi
  if ! tool_atomic_replace_file "$new_bin" "$dest" 755; then
    echo "原子替换 $dest 失败，现有程序未动（备份在 ${bak:-无}）。" >&2
    rm -rf "$tmpdir"; return 1
  fi
  # 验证：装到位的版本必须与新版一致；原在跑的服务重启后必须 active
  local ok=1 installed_ver
  installed_ver=$(tool_archive_bin_version "$id" "$dest")
  [ "$installed_ver" = "$new_ver" ] || ok=0
  if [ "$ok" -eq 1 ] && [ "$was_active" -eq 1 ]; then
    if systemctl restart "$svc" 2>/dev/null && tool_svc_wait "$svc" active; then
      echo "服务 $svc 已用新版重启并验证运行（运行中）。"
    else
      ok=0
      echo "新版服务重启未验证运行（$(tool_svc_state_zh "$svc")）。" >&2
    fi
  fi
  if [ "$ok" -eq 1 ]; then
    rm -rf "$tmpdir"
    echo "升级完成：${old_ver:-旧版} -> $installed_ver。配置未改动；旧程序备份保留在 ${bak:-无}，确认稳定前不要删。"
    [ "$was_active" -eq 0 ] && [ -n "$svc" ] && echo "服务 $svc 原来没在运行，升级后仍保持停止，没有擅自启动。"
    tool_history run "$id upgrade latest verified"
    return 0
  fi
  # 回滚：原子恢复旧程序，原在跑的服务重启并验证
  echo "新版验证未通过，正在回滚旧程序……" >&2
  if [ -n "$bak" ] && tool_atomic_replace_file "$bak" "$dest" 755; then
    local rb_ver; rb_ver=$(tool_archive_bin_version "$id" "$dest")
    if [ "$was_active" -eq 1 ]; then
      if systemctl restart "$svc" 2>/dev/null && tool_svc_wait "$svc" active; then
        echo "已回滚到旧程序（$rb_ver）并验证服务运行。备份保留在 $bak，请看 journalctl -u $svc -n 50 排查新版失败原因。" >&2
        tool_history run "$id upgrade failed rolled-back-verified"
        rm -rf "$tmpdir"; return 1
      fi
      echo "已回滚旧程序（$rb_ver），但服务未验证运行（is-active=$(tool_svc_state "$svc")），不要当成已恢复；查 systemctl status $svc。" >&2
      tool_history run "$id upgrade failed rollback-unverified"
      rm -rf "$tmpdir"; return 1
    fi
    echo "已回滚到旧程序（$rb_ver）。备份保留在 $bak。" >&2
    tool_history run "$id upgrade failed rolled-back-verified"
    rm -rf "$tmpdir"; return 1
  fi
  echo "回滚未完成：旧程序备份 ${bak:-不存在} 无法恢复到 $dest，请人工处理，不要当成已恢复。" >&2
  tool_history run "$id upgrade failed rollback-incomplete"
  rm -rf "$tmpdir"
  return 1
}
# Caddy 完整部署：systemd 服务（开机自启、崩溃自动重启、journal 日志）、
# 专用 caddy 用户、配置/数据/日志目录、默认 Caddyfile（已有不覆盖）、
# 部署前后 caddy validate 验证，启动失败回滚 unit 并明说结果。
tool_caddy_paths() {
  CADDY_BIN=$(tool_sysroot_path /usr/local/bin/caddy)
  CADDY_CONF_DIR=$(tool_sysroot_path /etc/caddy)
  CADDY_CONF="$CADDY_CONF_DIR/Caddyfile"
  CADDY_DATA_DIR=$(tool_sysroot_path /var/lib/caddy)
  CADDY_LOG_DIR=$(tool_sysroot_path /var/log/caddy)
  CADDY_WWW_DIR=$(tool_sysroot_path /var/www/html)
  CADDY_UNIT=$(tool_sysroot_path /etc/systemd/system/caddy.service)
}
tool_caddy_validate() { # $1=bin $2=conf；尽量以 caddy 用户验证可读性
  [ -f "$2" ] || return 1
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && id caddy >/dev/null 2>&1 \
     && command -v runuser >/dev/null 2>&1; then
    runuser -u caddy -- "$1" validate --config "$2" --adapter caddyfile
  else
    "$1" validate --config "$2" --adapter caddyfile
  fi
}
tool_caddy_unit_content() {
  cat <<'EOF'
[Unit]
Description=Caddy
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Requires=network-online.target

[Service]
Type=notify
User=caddy
Group=caddy
Environment=HOME=/var/lib/caddy
Environment=XDG_DATA_HOME=/var/lib/caddy/.local/share
Environment=XDG_CONFIG_HOME=/var/lib/caddy/.config
ExecStart=/usr/local/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile --force
TimeoutStopSec=5s
LimitNOFILE=1048576
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE
Restart=on-failure
RestartSec=5s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=caddy

[Install]
WantedBy=multi-user.target
EOF
}
tool_caddy_default_conf() {
  cat <<'EOF'
:80 {
	root * /var/www/html
	file_server
	log {
		output file /var/log/caddy/access.log {
			roll_size 10MiB
			roll_keep 5
			roll_keep_for 720h
		}
	}
}
EOF
}
# 从 Caddyfile 站点地址推导网站监听端口（只看顶层站点头，
# 不把 reverse_proxy 上游端口算进来）：域名默认 80+443（自动 HTTPS
# 与跳转/验证），显式 :端口 只算该端口，http:// 只算 80 或显式端口。
tool_caddy_site_ports() { # $1=Caddyfile -> 空格分隔端口
  [ -f "$1" ] || { echo "80 443"; return 0; }
  awk '
    {
      line=$0
      sub(/#.*/, "", line)
      if (depth == 0 && line ~ /\{/) {
        header=line; sub(/\{.*/, "", header)
        n=split(header, toks, /[[:space:],]+/)
        for (i=1; i<=n; i++) {
          t=toks[i]
          if (t == "") continue
          scheme=""
          if (t ~ /^https:\/\//) { scheme="https"; sub(/^https:\/\//, "", t) }
          else if (t ~ /^http:\/\//) { scheme="http"; sub(/^http:\/\//, "", t) }
          sub(/\/.*/, "", t)
          if (t ~ /^localhost(:[0-9]+)?$/ || t ~ /^127\./) continue
          port=""
          if (t ~ /:[0-9]+$/) { port=t; sub(/^.*:/, "", port) }
          if (port != "") {
            print port
            if (scheme == "https" || (scheme == "" && port == 443)) print 80
          } else if (scheme == "http") {
            print 80
          } else if (t ~ /\./) {
            print 80; print 443
          }
        }
      }
      depth += gsub(/\{/, "{", line) - gsub(/\}/, "}", line)
      if (depth < 0) depth=0
    }' "$1" 2>/dev/null | sort -un | tr '\n' ' ' | sed 's/ $//'
}
# Caddy 部署成功后：UFW 已启用时可选放行网站端口（随 Caddy 配置走）。
# 只新增 allow 规则、不改已有规则、不擅自启用 UFW（启用前须先放行
# SSH 防失联，那是一条龙防火墙步的事）。面板端口不直接放行公网：
# 面板经 Caddy 反代时只放行 Caddy 网站端口，面板本身保持本机/隧道。
tool_caddy_ufw_offer() { # $1=Caddyfile
  local ports port ans status
  ports=$(tool_caddy_site_ports "$1")
  [ -n "$ports" ] || ports="80 443"
  echo "网站端口（按 Caddyfile 推导）：$ports（TCP）"
  echo "提醒：面板端口不要直接放行公网；面板经 Caddy 反代时只放行上面的网站端口，面板本身保持本机监听或走 SSH 隧道。云安全组也要放行同样端口，本机 UFW 放行不等于公网可达。"
  if ! command -v ufw >/dev/null 2>&1; then
    echo "本机没装 UFW，没有要放行的本机防火墙规则；请确认云安全组已放行 $ports。"
    return 0
  fi
  status=$(ufw status 2>/dev/null | head -n 1)
  case "$status" in
    *inactive*|*未激活*)
      echo "UFW 未启用，不擅自启用（启用前必须先放行 SSH 端口防失联，请走一条龙防火墙步）；当前网站端口不受 UFW 拦截，确认云安全组放行 $ports 即可。"
      return 0 ;;
    *active*|*激活*) ;;
    *)
      echo "UFW 状态无法确认（${status:-无输出}），没有改动防火墙；手动 ufw status 核对网站端口 $ports 是否放行。" >&2
      return 0 ;;
  esac
  echo "UFW 已启用。当前与网站端口相关的规则："
  local shown=0
  for port in $ports; do
    if ufw status 2>/dev/null | grep -E "^${port}/tcp[[:space:]]" ; then shown=1; fi
  done
  [ "$shown" -eq 0 ] && echo "  （没看到 $ports 的放行规则，外网可能打不开站点）"
  local ports_tcp=""; for port in $ports; do ports_tcp="$ports_tcp $port/tcp"; done
  _tool_prompt "$(printf '现在用 UFW 放行网站端口%s 吗？（所有来源可连，只新增规则不改已有规则）[y 放行 / 回车不放行]：' "$ports_tcp")"
  IFS=$' \t' read -r ans || ans=""
  case "$ans" in
    y|Y) ;;
    *) echo "没有放行 UFW 网站端口；外网打不开时手动执行：$(for port in $ports; do printf 'ufw allow %s/tcp；' "$port"; done)"
       return 0 ;;
  esac
  tool_require_fn confirm_danger "UFW 放行 Caddy 网站端口" || return 0
  if ! confirm_danger "确认放行$ports_tcp 给所有来源吗？网站/反代的面板登录页将对公网可见，必须强密码。输入 y 继续。"; then
    echo "已取消，没有放行 UFW 网站端口。"
    return 0
  fi
  for port in $ports; do
    case "$port" in ''|*[!0-9]*) continue ;; esac
    if ufw allow "$port/tcp" comment 'vpsdazi caddy' >/dev/null 2>&1 \
       && ufw status 2>/dev/null | grep -qE "^${port}/tcp[[:space:]]+ALLOW"; then
      echo "UFW 已放行并验证：$port/tcp"
      tool_history run "caddy ufw allow $port/tcp verified"
    else
      echo "警告：UFW 放行 $port/tcp 未验证（ufw status 没看到 ALLOW），手动 ufw allow $port/tcp 后 ufw status 核对。" >&2
      tool_history run "caddy ufw allow $port/tcp unverified"
    fi
  done
  return 0
}
# unit 的 ExecStart 可执行路径（systemctl show 解析，精确比对；
# cat+grep 会被注释/ExecStartPre/drop-in 覆盖/caddy-evil 子串误判）
tool_unit_execstart_path() { # svc
  local _v; _v=$(systemctl show -p ExecStart --value "$1" 2>/dev/null | head -n1)
  case "$_v" in
    *'path='*) printf '%s' "$_v" | sed -n 's/.*path=\([^ ;]*\).*/\1/p' ;;
    /*) printf '%s' "${_v%% *}" ;;
    *) printf '' ;;
  esac
}
# ExecStart 完整 argv（空格分隔）：优先 systemctl show 的 argv[]=，
# 拿不到退到 unit 文件的 ExecStart= 行。解析不出打印空。
tool_unit_execstart_argv() { # svc [unit_file]
  local _v _argv=""
  _v=$(systemctl show -p ExecStart --value "$1" 2>/dev/null | head -n1)
  case "$_v" in
    *'argv[]='*) _argv=$(printf '%s' "$_v" | sed -n 's/.*argv\[\]=\([^;]*\).*/\1/p' | sed 's/[[:space:]]*$//') ;;
    /*) _argv="$_v" ;;
  esac
  if [ -z "$_argv" ] && [ -n "${2:-}" ] && [ -f "$2" ]; then
    _argv=$(sed -n 's/^ExecStart=//p' "$2" 2>/dev/null | head -n1)
    # systemd 前缀字符（-/@/+/!）不是程序路径的一部分，带前缀不认
    case "$_argv" in [-@+!:]*) _argv="" ;; esac
  fi
  printf '%s' "$_argv"
}
# 所有权判定：ExecStart 程序路径对上还不够，预期 config 路径也必须
# 对上（用户自管服务也可能用 /usr/local/bin 下同一程序配自己的
# 配置）。config 不同/缺失/解析不出都按自管处理，拒绝接管。
#   caddy:       --config /etc/caddy/Caddyfile
#   nezha-agent: -c /etc/nezha-agent/config.yml
#   ddns-go:     -l 127.0.0.1:9876 且无 -c（搭子装服务时不传 -c）
tool_unit_is_ours() { # svc cmd_name [unit_file]
  local _argv _tok _prev="" _cfg="" _listen="" _seen_cfg=0
  _argv=$(tool_unit_execstart_argv "$1" "${3:-}")
  [ -n "$_argv" ] || return 1
  # 带引号/转义的 argv 简单分词会误判，解析不出按自管
  # shellcheck disable=SC1003 # 匹配字面反斜杠
  case "$_argv" in *'"'*|*"'"*|*'\\'*) return 1 ;; esac
  local _first=1
  for _tok in $_argv; do
    if [ "$_first" -eq 1 ]; then
      [ "$_tok" = "/usr/local/bin/$2" ] || return 1
      _first=0; _prev="$_tok"; continue
    fi
    case "$_prev" in
      --config|-c) _cfg="$_tok"; _seen_cfg=1 ;;
      -l) _listen="$_tok" ;;
    esac
    case "$_tok" in
      --config=*) _cfg="${_tok#--config=}"; _seen_cfg=1 ;;
      -c=*) _cfg="${_tok#-c=}"; _seen_cfg=1 ;;
      -l=*) _listen="${_tok#-l=}" ;;
    esac
    _prev="$_tok"
  done
  case "$2" in
    caddy) [ "$_cfg" = "/etc/caddy/Caddyfile" ] ;;
    nezha-agent) [ "$_cfg" = "/etc/nezha-agent/config.yml" ] ;;
    ddns-go) [ "$_listen" = "127.0.0.1:9876" ] && [ "$_seen_cfg" -eq 0 ] ;;
    *) return 0 ;;
  esac
}
tool_caddy_deploy_service() {
  tool_caddy_paths
  local bin="$CADDY_BIN"
  if [ ! -x "$bin" ]; then
    echo "没找到 Caddy 程序 $bin，先完成安装再部署服务。" >&2; return 1
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    echo "部署 Caddy 服务需要 root（建用户、写 systemd unit、绑 80/443）。" >&2
    tool_xui_sudo_hint; return 2
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    echo "没有 systemctl，无法部署 systemd 服务；Caddy 程序已装好，可手动 caddy run --config Caddyfile 前台运行。" >&2
    return 1
  fi
  # 已有 unit 自管判定：ExecStart 不指向本程序就不接管、不覆盖
  local unit_exists=0 unit_ours=0
  if systemctl cat caddy >/dev/null 2>&1 || [ -f "$CADDY_UNIT" ]; then
    unit_exists=1
    if tool_unit_is_ours caddy caddy "$CADDY_UNIT"; then unit_ours=1; fi
  fi
  if [ "$unit_exists" -eq 1 ] && [ "$unit_ours" -eq 0 ]; then
    echo "检测到自管的 caddy 服务（ExecStart 程序或 --config 不是搭子部署的 /usr/local/bin/caddy + /etc/caddy/Caddyfile，或解析不出），不接管、不覆盖你的 unit 与配置。请用你自己的方式管理，或改名后重跑。" >&2
    return 2
  fi
  if [ "$(tool_svc_enabled caddy)" = "masked" ]; then
    echo "caddy 服务被 masked（已屏蔽），搭子不会自动解除。手动解除：systemctl unmask caddy 后再运行。" >&2
    return 2
  fi
  local was_active=0
  [ "$(tool_svc_state caddy)" = "active" ] && was_active=1
  # 已有配置先验证，验证不过不部署、不重启正在跑的服务
  if [ -f "$CADDY_CONF" ]; then
    echo "已有 Caddyfile：$CADDY_CONF（不覆盖），先验证配置……"
    if ! tool_caddy_validate "$bin" "$CADDY_CONF"; then
      echo "现有 Caddyfile 验证未通过，已停止部署，没有改动配置、没有重启服务。改好配置后重跑，或手动 caddy validate --config $CADDY_CONF --adapter caddyfile 看报错。" >&2
      return 1
    fi
    echo "现有 Caddyfile 验证通过。"
  fi
  echo "将部署 Caddy 为 systemd 服务："
  echo "  程序 $bin（版本 $(tool_archive_bin_version caddy "$bin")）"
  echo "  配置 $CADDY_CONF$([ -f "$CADDY_CONF" ] && echo '（已有，保留不覆盖）' || echo '（新建默认站点 :80，静态目录 /var/www/html，访问日志 /var/log/caddy/access.log）')"
  echo "  专用用户 caddy、数据目录 /var/lib/caddy、日志 journal（journalctl -u caddy）"
  echo "  开机自启、崩溃自动重启（Restart=on-failure）；会占用配置里写的端口（默认 80）；部署成功后会询问是否用 UFW 放行网站端口（可选，不放行也能部署）"
  if command -v ss >/dev/null 2>&1 && [ "$was_active" -eq 0 ]; then
    local busy
    busy=$(ss -tln 2>/dev/null | grep -E '[:.](80|443)[[:space:]]' || true)
    [ -n "$busy" ] && echo "提醒：80/443 已有监听，Caddy 启动可能因端口被占失败（不会杀掉占用进程）：$busy"
  fi
  tool_require_fn confirm_danger "部署 Caddy 服务" || return 1
  confirm_danger "确认部署 Caddy systemd 服务并启动吗？输入 y 继续。" \
    || { echo "已取消，没有部署 Caddy 服务（程序已装好，可手动运行）。"; return 2; }
  # 专用用户/组（已有不改动；uid 为 0 的同名账号拒绝）
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    if id caddy >/dev/null 2>&1; then
      if [ "$(id -u caddy 2>/dev/null)" = "0" ]; then
        echo "caddy 账号 uid 为 0，不安全，拒绝部署。" >&2; return 1
      fi
    elif command -v useradd >/dev/null 2>&1; then
      useradd --system --home-dir /var/lib/caddy --shell /usr/sbin/nologin \
        --comment "Caddy web server" caddy \
        || { echo "创建 caddy 系统用户失败，未部署服务。" >&2; return 1; }
      echo "已创建专用系统用户 caddy（nologin）。"
    else
      echo "没有 useradd 且无 caddy 用户，无法以专用用户部署，未部署服务。" >&2; return 1
    fi
  fi
  # 目录与权限
  local d
  for d in "$CADDY_CONF_DIR" "$CADDY_DATA_DIR" "$CADDY_LOG_DIR" "$CADDY_WWW_DIR"; do
    if [ -L "$d" ]; then echo "目录是软链接，拒绝部署：$d" >&2; return 1; fi
    mkdir -p "$d" || { echo "建目录失败：$d，未部署服务。" >&2; return 1; }
  done
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    chown root:caddy "$CADDY_CONF_DIR" && chmod 750 "$CADDY_CONF_DIR" \
      && chown caddy:caddy "$CADDY_DATA_DIR" "$CADDY_LOG_DIR" \
      && chmod 750 "$CADDY_DATA_DIR" "$CADDY_LOG_DIR" \
      || { echo "目录属主/权限设置失败，未部署服务。" >&2; return 1; }
  fi
  # 默认站点首页（已有不覆盖）
  if [ ! -e "$CADDY_WWW_DIR/index.html" ] && [ ! -f "$CADDY_CONF" ]; then
    printf '<!doctype html><title>Caddy</title><h1>Caddy is running</h1>\n' \
      | tool_atomic_write_file "$CADDY_WWW_DIR/index.html" 644 \
      || echo "提醒：默认首页写入失败，不影响服务部署。" >&2
  fi
  # 默认 Caddyfile（已有绝不覆盖）
  local conf_created=0
  if [ ! -f "$CADDY_CONF" ]; then
    tool_caddy_default_conf | tool_atomic_write_file "$CADDY_CONF" 640 \
      || { echo "写默认 Caddyfile 失败，未部署服务。" >&2; return 1; }
    conf_created=1
    [ "${VPSDAZI_TEST_MODE:-}" = "1" ] || chown root:caddy "$CADDY_CONF" 2>/dev/null || true
    echo "已生成默认 Caddyfile：$CADDY_CONF（:80 静态站点，改成你的域名/反代后重启服务）"
  fi
  if ! tool_caddy_validate "$bin" "$CADDY_CONF"; then
    echo "Caddyfile 验证未通过，未启用服务。配置在 $CADDY_CONF，改好后重跑部署。" >&2
    return 1
  fi
  echo "Caddyfile 验证通过。"
  # unit：内容一致不重写；不同则备份后原子替换，启动失败可回滚
  local unit_tmp unit_bak="" unit_changed=0
  unit_tmp=$(mktemp "${TMPDIR:-/tmp}/vpsdazi-caddy-unit.XXXXXX") || return 1
  tool_caddy_unit_content > "$unit_tmp"
  if [ -f "$CADDY_UNIT" ] && cmp -s "$unit_tmp" "$CADDY_UNIT"; then
    echo "systemd unit 已是搭子部署版，不重写。"
  else
    if [ -f "$CADDY_UNIT" ]; then
      unit_bak=$(tool_archive_backup_bin "caddy.service" "$CADDY_UNIT") \
        || { echo "备份现有 unit 失败，未部署服务。" >&2; rm -f "$unit_tmp"; return 1; }
      echo "现有 unit 已备份：$unit_bak"
    fi
    if ! tool_atomic_replace_file "$unit_tmp" "$CADDY_UNIT" 644; then
      echo "写 systemd unit 失败，未部署服务。" >&2; rm -f "$unit_tmp"; return 1
    fi
    unit_changed=1
    echo "已写入 systemd unit：$CADDY_UNIT（开机自启、Restart=on-failure、日志 journal）"
  fi
  rm -f "$unit_tmp"
  systemctl daemon-reload 2>/dev/null || { echo "systemctl daemon-reload 失败，未启用服务。" >&2; return 1; }
  systemctl enable caddy >/dev/null 2>&1 || true
  # 启动/重启：原在跑且 unit 没变就不打断；否则 restart 并验证
  local start_ok=1
  if [ "$was_active" -eq 1 ] && [ "$unit_changed" -eq 0 ] && [ "$conf_created" -eq 0 ]; then
    echo "Caddy 已在运行且配置/unit 未变，不重启打断现有站点。"
  elif systemctl restart caddy 2>/dev/null && tool_svc_wait caddy active; then
    echo "Caddy 服务已启动。"
  else
    start_ok=0
  fi
  if [ "$start_ok" -eq 1 ] && [ "$(tool_svc_state caddy)" = "active" ] \
     && [ "$(tool_svc_enabled caddy)" = "enabled" ]; then
    echo "Caddy 部署完成并验证：运行中，开机自启已开启，版本 $(tool_archive_bin_version caddy "$bin")。"
    echo "配置 $CADDY_CONF；改配置后先 caddy validate --config $CADDY_CONF --adapter caddyfile，再 systemctl reload caddy。"
    echo "日志：journalctl -u caddy -f$([ "$conf_created" -eq 1 ] && echo '；访问日志 /var/log/caddy/access.log')"
    echo "停服务：systemctl stop caddy；关自启：systemctl disable caddy。"
    tool_caddy_ufw_offer "$CADDY_CONF"
    tool_history run "caddy deploy service verified"
    return 0
  fi
  echo "警告：Caddy 服务未验证运行（$(tool_svc_state_zh caddy)，开机自启$(tool_svc_enabled_zh caddy)）。最近日志：" >&2
  journalctl -u caddy -n 30 --no-pager 2>/dev/null >&2 || true
  # 回滚 unit：有备份恢复备份；新建的 unit 则移除并 disable，避免留坏服务
  if [ "$unit_changed" -eq 1 ]; then
    if [ -n "$unit_bak" ] && tool_atomic_replace_file "$unit_bak" "$CADDY_UNIT" 644; then
      systemctl daemon-reload 2>/dev/null || true
      if [ "$was_active" -eq 1 ] && systemctl restart caddy 2>/dev/null && tool_svc_wait caddy active; then
        echo "已回滚到原 unit 并验证 Caddy 恢复运行；新部署未生效，配置未改动。" >&2
      else
        echo "已回滚到原 unit，但 Caddy 未验证运行，不要当成已恢复；查 systemctl status caddy。" >&2
      fi
    elif [ -z "$unit_bak" ]; then
      systemctl disable caddy >/dev/null 2>&1 || true
      rm -f "$CADDY_UNIT"
      systemctl daemon-reload 2>/dev/null || true
      echo "已移除本次新建的 unit 并关闭自启，没有留下坏服务；Caddyfile 保留在 $CADDY_CONF，排查端口/配置后重跑部署。" >&2
    fi
  fi
  tool_history run "caddy deploy service unverified"
  return 1
}
# ddns-go 装后台服务（新装与已装无服务共用）：不覆盖已有配置，
# -s install 只装 unit；启用并验证 is-active/is-enabled。
tool_ddns_install_service() { # $1=bin $2=quiet 时不重复隧道说明（调用方已打印）
  local bin="$1"
  if [ "${2:-}" != "quiet" ]; then
    echo "ddns-go Web 界面只绑本机 http://127.0.0.1:9876，远程 VPS 先在自己电脑开 SSH 隧道再打开："
    echo "  ssh -L 9876:127.0.0.1:9876 root@你的VPS地址"
    echo "  然后浏览器打开 http://127.0.0.1:9876"
  fi
  if "$bin" -s install -l 127.0.0.1:9876; then
    systemctl enable --now ddns-go 2>/dev/null || true
    if [ "$(systemctl is-active ddns-go 2>/dev/null)" = "active" ]; then
      echo "ddns-go 已装为后台服务并验证运行（运行中，开机自启$(tool_svc_enabled_zh ddns-go)）；用上面的 SSH 隧道打开界面配置。停服务：systemctl stop ddns-go"
      return 0
    fi
    echo "警告：ddns-go 服务未验证运行（$(tool_svc_state_zh ddns-go)），不要当成已启动。排查：systemctl status ddns-go；journalctl -u ddns-go -n 50" >&2
    return 1
  fi
  if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE '127\.0\.0\.1:9876[[:space:]]'; then
    echo "装后台服务失败，且 9876 端口已被占用（可能已有 ddns-go 在跑），不重复前台启动。查 ss -tlnp | grep 9876。" >&2
    return 1
  fi
  echo "装后台服务失败，看上面报错；没有改动已有 ddns-go 配置。" >&2
  return 1
}
# Nezha 配置并装服务（新装与已装无服务共用）：已有配置保留，
# edit 打开的是现有配置；保存后装服务、启用、验证。
tool_nezha_configure_service() { # $1=bin
  local bin="$1" nz_conf nz_server="" rc=0
  nz_conf=$(tool_sysroot_path /etc/nezha-agent/config.yml)
  mkdir -p "$(dirname "$nz_conf")" && chmod 700 "$(dirname "$nz_conf")" 2>/dev/null
  [ -s "$nz_conf" ] && echo "已有哪吒配置 $nz_conf，编辑器打开的是现有配置，不改就不动它。"
  tool_run_tty "$bin" edit -c "$nz_conf"; rc=$?
  [ -s "$nz_conf" ] && nz_server=$(sed -n 's/^[[:space:]]*server:[[:space:]]*//p' "$nz_conf" | head -1 | tr -d "\"' " | cut -d# -f1)
  if [ "$rc" -eq 0 ] && [ -n "$nz_server" ]; then
    chmod 600 "$nz_conf" 2>/dev/null || true
    echo "配置已保存到 $nz_conf，正在安装并启动 nezha-agent 服务……"
    if "$bin" service -c "$nz_conf" install; then
      systemctl enable --now nezha-agent 2>/dev/null || "$bin" service -c "$nz_conf" start
      if tool_svc_wait nezha-agent active; then
        echo "nezha-agent 服务已启动并验证（运行中，开机自启$(tool_svc_enabled_zh nezha-agent)），去面板看这台机器是否上线。"
        return 0
      fi
      echo "警告：nezha-agent 服务未验证运行（$(tool_svc_state_zh nezha-agent)），查 systemctl status nezha-agent；journalctl -u nezha-agent -n 50" >&2
      return 1
    fi
    echo "nezha-agent 服务安装失败，看上面报错；配置保留在 $nz_conf。" >&2
    return 1
  elif [ "$rc" -eq 0 ]; then
    echo "配置编辑退出但面板地址为空或没生成配置文件（可能中途取消），没有安装服务。探针本身不含面板，须已有自己的哪吒面板才能上线；没有面板就先留着探针、不删除，以后有面板再选 4 配置，不要接到不认识的面板。"
    return 2
  fi
  echo "配置编辑未完成（退出码 $rc），没有安装服务。" >&2
  return "$rc"
}
# 已装管理菜单：caddy/nezha/ddns 程序或服务已存在时走这里，
# 不重复下载覆盖、不动已有配置。返回 3=未装（走正常安装流程），
# 0=已处理，2=自管/masked 拒绝接管，1=操作失败。
tool_archive_installed_menu() { # $1=id
  local id="$1" cmd_name svc dest
  cmd_name=$(tool_archive_cmd_name "$id")
  svc=$(tool_archive_svc_name "$id")
  dest=$(tool_sysroot_path "/usr/local/bin/$cmd_name")
  local bin_exists=0 unit_exists=0 unit_ours=0
  [ -x "$dest" ] && bin_exists=1
  if [ -n "$svc" ] && command -v systemctl >/dev/null 2>&1 \
     && systemctl cat "$svc" >/dev/null 2>&1; then
    unit_exists=1
    tool_unit_is_ours "$svc" "$cmd_name" && unit_ours=1
  fi
  if [ "$id" = "caddy" ]; then
    tool_caddy_paths
    if [ -f "$CADDY_UNIT" ]; then
      unit_exists=1
      tool_unit_is_ours caddy caddy "$CADDY_UNIT" && unit_ours=1
    fi
  fi
  [ "$bin_exists" -eq 0 ] && [ "$unit_exists" -eq 0 ] && return 3
  if [ "$unit_exists" -eq 1 ] && [ "$(tool_svc_enabled "$svc")" = "masked" ]; then
    echo "$svc 服务被 masked（已屏蔽），搭子不会自动解除。手动解除：systemctl unmask $svc 后再运行。" >&2
    return 2
  fi
  if [ "$unit_exists" -eq 1 ] && [ "$unit_ours" -eq 0 ]; then
    echo "$cmd_name 已安装（当前版本：$(tool_archive_bin_version "$id" "$dest")），但 $svc 是自管服务（ExecStart 程序/config 路径与搭子部署不一致，或解析不出），不接管、不重启、不升级覆盖；请用你自己的方式管理，或改名后重跑。" >&2
    return 2
  fi
  local choice rc=0 last_rc=0 max_choice=5
  while true; do
    local cur_ver
    cur_ver=$(tool_archive_bin_version "$id" "$dest")
    echo ""
    case "$id" in
      caddy) echo "Caddy 已安装（$dest），不重复下载覆盖。" ;;
      nezha) echo "nezha-agent 已安装（$dest），不重复下载覆盖。" ;;
      ddns) echo "ddns-go 已安装（$dest），不重复下载覆盖。" ;;
    esac
    echo "当前版本：${cur_ver:-无法确认}；升级将取官方最新版"
    if [ "$unit_exists" -eq 1 ]; then
      echo "服务状态：$(tool_svc_state_zh "$svc")（开机自启：$(tool_svc_enabled_zh "$svc")）"
    else
      echo "服务状态：未安装 systemd 服务（只有程序文件）"
    fi
    case "$id" in
      caddy)
        max_choice=5
        tool_caddy_paths
        if [ -f "$CADDY_CONF" ]; then echo "配置：$CADDY_CONF（已有，部署/升级不覆盖）"
        else echo "配置：还没有 $CADDY_CONF，部署服务时会生成默认站点配置"; fi
        echo "日志：journalctl -u caddy -f"
        _tool_option 1 '部署/修复 systemd 服务（开机自启、自动重启、验证配置；已有配置不覆盖）'
        _tool_option 2 '重启 Caddy 服务'
        _tool_option 3 '停止 Caddy 服务（站点会打不开）' danger
        _tool_option 4 '验证 Caddyfile 配置'
        _tool_option 5 '升级到官方最新版（备份旧程序、原子替换、验证、失败回滚；配置不动）'
        ;;
      nezha)
        max_choice=4
        local nz_conf nz_server=""
        nz_conf=$(tool_sysroot_path /etc/nezha-agent/config.yml)
        [ -s "$nz_conf" ] && nz_server=$(sed -n 's/^[[:space:]]*server:[[:space:]]*//p' "$nz_conf" | head -1 | tr -d "\"' " | cut -d# -f1)
        echo "探针本身不含面板，须已有自己的哪吒面板才能上线；没有面板先留着探针、不删除，以后有面板再选 4 配置。"
        echo "配置：$nz_conf（$([ -s "$nz_conf" ] && echo "已有，面板 ${nz_server:-未配置}，升级/重启不改动" || echo '还没有，选 4 配置' )）"
        _tool_option 1 '重启 nezha-agent 服务'
        _tool_option 2 '停止 nezha-agent 服务（面板会显示这台机器离线）' danger
        _tool_option 3 '升级到官方最新版（备份旧程序、原子替换、验证、失败回滚；配置不动）'
        _tool_option 4 '编辑配置并安装/启动服务（打开现有配置，不改就不动）'
        ;;
      ddns)
        if [ "$unit_exists" -eq 1 ]; then max_choice=4; else max_choice=5; fi
        echo "Web 界面只绑本机 http://127.0.0.1:9876，远程 VPS 先在自己电脑开 SSH 隧道再打开："
        echo "  ssh -L 9876:127.0.0.1:9876 root@你的VPS地址"
        echo "  然后浏览器打开 http://127.0.0.1:9876"
        _tool_option 1 '重启 ddns-go 服务（没在跑时会启动，重启后验证运行）'
        _tool_option 2 '停止 ddns-go 服务（停了就不再更新解析）' danger
        _tool_option 3 '升级到官方最新版（备份旧程序、原子替换、验证、失败回滚；配置不动）'
        if [ "$unit_exists" -eq 1 ]; then
          _tool_option 4 '查看服务日志（最近 30 行）'
        else
          _tool_option 4 '装成后台常驻服务并启动（开机自启、断开 SSH 也不停）'
          _tool_option 5 '前台运行（Ctrl-C 或断开 SSH 就会停，停了就不再更新解析）'
        fi
        ;;
    esac
    _tool_option 0 '返回（不做任何改动）'
    _tool_prompt "请选择 [0-$max_choice]（回车默认 0，返回）："
    IFS=$' \t' read -r choice || return "$last_rc"
    case "$choice" in
      0|"") echo "已返回，没有改动 $cmd_name。"; return "$last_rc" ;;
    esac
    rc=0
    case "$id:$choice" in
      caddy:1) tool_caddy_deploy_service; rc=$?
               [ "$rc" -eq 0 ] && unit_exists=1 ;;
      caddy:2)
        if [ "$unit_exists" -eq 1 ]; then tool_svc_restart_verified "$id" "$svc"; rc=$?
        else echo "还没有 caddy systemd 服务，先选 1 部署。"; rc=2; fi ;;
      caddy:3)
        if [ "$unit_exists" -eq 1 ]; then
          tool_svc_stop_verified "$id" "$svc" "Caddy 停了，站点和反代都会打不开。"; rc=$?
        else echo "还没有 caddy systemd 服务，没有可停的服务。"; rc=2; fi ;;
      caddy:4)
        tool_caddy_paths
        if [ -f "$CADDY_CONF" ]; then
          if tool_caddy_validate "$dest" "$CADDY_CONF"; then
            echo "Caddyfile 验证通过：$CADDY_CONF（版本 $cur_ver）"
          else
            echo "Caddyfile 验证未通过，看上面报错；没有改动配置、没有重启服务。" >&2; rc=1
          fi
        else echo "还没有 $CADDY_CONF，先选 1 部署生成默认配置。"; rc=2; fi ;;
      caddy:5) tool_archive_upgrade_locked "$id" "$svc" "$dest"; rc=$? ;;
      nezha:1)
        if [ "$unit_exists" -eq 1 ]; then tool_svc_restart_verified "$id" "$svc"; rc=$?
        else echo "还没有 nezha-agent 服务，先选 4 配置并安装服务。"; rc=2; fi ;;
      nezha:2)
        if [ "$unit_exists" -eq 1 ]; then
          tool_svc_stop_verified "$id" "$svc" "哪吒面板会显示这台机器离线。"; rc=$?
        else echo "还没有 nezha-agent 服务，没有可停的服务。"; rc=2; fi ;;
      nezha:3) tool_archive_upgrade_locked "$id" "$svc" "$dest"; rc=$? ;;
      nezha:4) tool_nezha_configure_service "$dest"; rc=$?
               [ "$rc" -eq 0 ] && unit_exists=1 ;;
      ddns:1)
        if [ "$unit_exists" -eq 1 ]; then tool_svc_restart_verified "$id" "$svc"; rc=$?
        else echo "还没有 ddns-go 服务，先选 4 装后台服务，或选 5 前台运行。"; rc=2; fi ;;
      ddns:2)
        if [ "$unit_exists" -eq 1 ]; then
          tool_svc_stop_verified "$id" "$svc" "停了就不再更新域名解析。"; rc=$?
        else echo "还没有 ddns-go 服务，没有可停的服务。"; rc=2; fi ;;
      ddns:3) tool_archive_upgrade_locked "$id" "$svc" "$dest"; rc=$? ;;
      ddns:4)
        if [ "$unit_exists" -eq 1 ]; then
          journalctl -u ddns-go -n 30 --no-pager 2>/dev/null \
            || echo "读不到 ddns-go 日志（无权限或服务名不同），无法确认。" >&2
          rc=0
        else
          tool_require_fn confirm_danger "安装 ddns-go 服务" || rc=1
          if [ "$rc" -eq 0 ]; then
            confirm_danger "确认把 ddns-go 装成后台常驻服务并启动吗？已有配置不改动，输入 y 继续。" \
              && { tool_ddns_install_service "$dest"; rc=$?; [ "$rc" -eq 0 ] && unit_exists=1; } \
              || { echo "已取消，没有安装服务。"; rc=2; }
          fi
        fi ;;
      ddns:5)
        if [ "$unit_exists" -eq 1 ]; then
          echo "已有 ddns-go 后台服务，不重复前台启动（9876 会冲突）；要停选 2，要重启选 1。"; rc=2
        else
          echo "前台运行：Ctrl-C 或断开 SSH 就会停，停了就不再更新解析；下次直接敲 ddns-go -l 127.0.0.1:9876。"
          tool_run_tty "$dest" -l 127.0.0.1:9876; rc=$?
          return "$rc"
        fi ;;
      *) echo "没看懂「$choice」，请输入菜单里的数字。"; continue ;;
    esac
    # 操作失败也回到菜单看状态；用户选 0 返回，返回码保留最近一次结果
    if [ "$rc" -eq 0 ]; then
      last_rc=0
    elif [ "$rc" -ne 2 ]; then
      last_rc="$rc"
      echo "上一步没有成功（退出码 $rc），看上面说明；可重试或选 0 返回。"
    fi
  done
}
# 官方最新版归档工具：下载解压运行原生程序（caddy/nezha/ddns/restic/rclone/ecs）
tool_run_archive() {
  local id="$1"; shift
  tool_is_tty || { echo "$id 需要交互终端。" >&2; return 2; }
  # caddy/nezha/ddns 已装：进管理菜单（版本/状态/重启/停止/升级最新版，
  # caddy 另有完整服务部署与配置验证），不重复下载覆盖、不动已有配置。
  # 返回 3=未装，继续下面的官方最新版安装流程。
  case "$id" in
    caddy|nezha|ddns)
      tool_archive_installed_menu "$id"
      local _menu_rc=$?
      [ "$_menu_rc" -eq 3 ] || return "$_menu_rc"
      ;;
  esac
  # restic/rclone 已装：不重复下载官方包、不问覆盖，直接用现有程序
  # 进参数运行（与 caddy/nezha/ddns 已装不重复下载同一原则，真机实证
  # 此前每次选都要重新下载+覆盖确认）。升级走改名后重选官方最新版安装。
  local bin="" tmpdir="" skip_dl=0
  case "$id" in
    restic|rclone)
      local _dest; _dest=$(tool_sysroot_path "/usr/local/bin/$id")
      if [ -x "$_dest" ] && [ ! -L "$_dest" ]; then
        echo "$id 已安装（$_dest，当前版本：$(tool_archive_bin_version "$id" "$_dest")），不重复下载覆盖。"
        echo "要换官方最新版：先把 $_dest 改名移走，再选本工具走官方最新版安装。"
        bin="$_dest"; skip_dl=1
      fi
      ;;
  esac
  if [ "$skip_dl" -eq 0 ]; then
  local arch url
  arch=$(uname -m 2>/dev/null || echo unknown)
  tool_require_fn confirm_danger "运行 $id" || return 1
  confirm_danger "确认运行 $id 吗？输入 y 继续。" || { echo "已取消。"; return 2; }
  # 缺 curl/tar/unzip/bzip2 自动补齐，不让用户选了却跑不起来
  tool_ensure_deps "$id" || return 1
  url=$(tool_lock_binary "$id" "$arch" | cut -f1)
  if [ -z "$url" ]; then echo "$id 暂不支持架构 $arch 或官方最新版解析失败。" >&2; return 2; fi
  command -v curl >/dev/null 2>&1 || { echo "没有 curl，未执行。" >&2; return 1; }
  local file rc
  tmpdir=$(mktemp -d "$(tool_tmp_base "$id")/vpsdazi-tool.XXXXXX") || return 1
  file="$tmpdir/pkg"
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 "$url" -o "$file" || { echo "下载失败，未执行。" >&2; rm -rf "$tmpdir"; return 1; }
  mkdir -p "$tmpdir/x"
  case "$url" in
    *.tar.gz|*.tgz) tar --no-same-owner -xzf "$file" -C "$tmpdir/x" ;;
    *.zip) unzip -q -o "$file" -d "$tmpdir/x" ;;
    *.bz2) bunzip2 -kc "$file" > "$tmpdir/x/restic" ;;
  esac || { echo "解包失败，未执行。" >&2; rm -rf "$tmpdir"; return 1; }
  case "$id" in
    caddy) bin=$(find "$tmpdir/x" -name caddy -type f | head -1) ;;
    nezha) bin=$(find "$tmpdir/x" -name 'nezha-agent*' -type f | head -1) ;;
    ddns) bin=$(find "$tmpdir/x" -name ddns-go -type f | head -1) ;;
    restic) bin="$tmpdir/x/restic" ;;
    rclone) bin=$(find "$tmpdir/x" -name rclone -type f | head -1) ;;
    ecs) bin=$(find "$tmpdir/x" -type f -perm /111 | head -1); [ -n "$bin" ] || bin=$(find "$tmpdir/x" -type f | head -1) ;;
  esac
  if [ -z "$bin" ] || [ ! -f "$bin" ]; then echo "包内没找到程序，未执行。" >&2; rm -rf "$tmpdir"; return 1; fi
  chmod +x "$bin"
  # 持续使用的工具正式装到 /usr/local/bin，退出后命令还在，下次直接敲；
  # ECS 是一次性测评，仍临时运行、测完删除。
  local cmd_name="" dest=""
  case "$id" in
    caddy) cmd_name=caddy ;; nezha) cmd_name=nezha-agent ;; ddns) cmd_name=ddns-go ;;
    restic) cmd_name=restic ;; rclone) cmd_name=rclone ;;
  esac
  if [ -n "$cmd_name" ]; then
    dest=$(tool_sysroot_path "/usr/local/bin/$cmd_name")
    mkdir -p "$(dirname "$dest")" || { echo "无法创建安装目录，未执行。" >&2; rm -rf "$tmpdir"; return 1; }
    if [ -e "$dest" ]; then
      local old_ver new_ver ver_arg=--version
      ver_arg=$(tool_archive_ver_arg "$id")
      old_ver=$(timeout 5 "$dest" "$ver_arg" 2>/dev/null | head -n 1)
      new_ver=$(timeout 5 "$bin" "$ver_arg" 2>/dev/null | head -n 1)
      echo "已存在 $dest（现有：${old_ver:-版本无法确认}；官方新版：${new_ver:-无法确认}）。"
      _tool_prompt '覆盖替换吗？回车=不覆盖（用现有程序继续），y=备份原文件后替换：'
      local ow; IFS=$' \t' read -r ow || ow=""
      case "$ow" in
        y|Y)
          # 备份移出 PATH 到状态目录，不在 /usr/local/bin 留可执行 .bak
          local bak bak_dir
          if declare -F state_dir >/dev/null 2>&1; then bak_dir="$(state_dir)/backups/tool-bin"; else bak_dir="${TMPDIR:-/tmp}/vpsdazi-tool-bin"; fi
          mkdir -p "$bak_dir" 2>/dev/null && chmod 700 "$bak_dir" 2>/dev/null
          # 随机备份名（mktemp 原子创建）：不用可预测时间戳名，防预置软链接
          bak=$(mktemp "$bak_dir/$cmd_name.bak-$(date +%Y%m%d%H%M%S).XXXXXX") \
            || { echo "备份原文件失败，未覆盖。" >&2; rm -rf "$tmpdir"; return 1; }
          cp -p "$dest" "$bak" || { echo "备份原文件失败，未覆盖。" >&2; rm -f "$bak"; rm -rf "$tmpdir"; return 1; }
          chmod 600 "$bak" 2>/dev/null || true
          # 清理 PATH 里历史遗留的 .bak-*（本次覆盖的同名工具）
          rm -f "$dest".bak-* 2>/dev/null || true
          echo "原文件已备份：$bak"
          tool_history run "$id overwrite backup=$bak" ;;
        *) echo "不覆盖，使用现有 $cmd_name 继续。"; bin="$dest"; cmd_name="keep" ;;
      esac
    fi
    if [ "$cmd_name" != "keep" ]; then
      # 随机临时名（mktemp 在目标目录原子创建）：不用可预测 $dest.tmp，
      # 防预置软链接让 root 的 cp 写穿到别的文件；同目录 mv 原子替换。
      local dest_tmp
      dest_tmp=$(mktemp "$(dirname "$dest")/.vpsdazi-$cmd_name.XXXXXX") \
        || { echo "安装 $cmd_name 失败，未执行。" >&2; rm -rf "$tmpdir"; return 1; }
      if ! { cp "$bin" "$dest_tmp" && chmod 755 "$dest_tmp" && mv "$dest_tmp" "$dest"; }; then
        echo "安装 $cmd_name 失败，未执行。" >&2; rm -f "$dest_tmp"; rm -rf "$tmpdir"; return 1
      fi
      bin="$dest"
    fi
    if [ "$cmd_name" = "keep" ]; then
      echo "使用现有程序 $dest（未校验其版本与来源，是你机器上原有的）。"
    else
      echo "程序在 $dest，以后直接敲 $cmd_name 就能用。"
    fi
  else
    echo "运行 $id 原生程序。"
  fi
  fi
  local args="" rc=0
  case "$id" in
    ddns) echo "ddns-go 已安装。Web 界面只绑本机 http://127.0.0.1:9876，远程 VPS 先在自己电脑开 SSH 隧道再打开："
           echo "  ssh -L 9876:127.0.0.1:9876 root@你的VPS地址"
           echo "  然后浏览器打开 http://127.0.0.1:9876"
           if [ "$(id -u)" = 0 ] && command -v systemctl >/dev/null 2>&1; then
             _tool_prompt '装成后台常驻服务吗？开机自启、断开 SSH 也不停（ddns-go -s install）。[y 装 / 0 返回不运行 / 回车先前台运行]：'
             IFS=$' \t' read -r args || args=""
             case "$args" in
               0) echo "已返回，ddns-go 程序已装好但没有运行；下次选 ddns 或直接敲 ddns-go -l 127.0.0.1:9876。"; rc=0 ;;
               y|Y) tool_ddns_install_service "$bin" quiet; rc=$? ;;
               *) echo "前台运行：Ctrl-C 或断开 SSH 就会停，停了就不再更新解析；下次直接敲 ddns-go -l 127.0.0.1:9876。"
                  tool_run_tty "$bin" -l 127.0.0.1:9876; rc=$? ;;
             esac
           else
             echo "前台运行：Ctrl-C 或断开 SSH 就会停，停了就不再更新解析；下次直接敲 ddns-go -l 127.0.0.1:9876。"
             tool_run_tty "$bin" -l 127.0.0.1:9876; rc=$?
           fi ;;
    ecs) echo "融合怪 ECS 整机测评开始（官方原生菜单），耗时耗流量，报告在菜单里选。"; tool_exit_hint ecs; tool_run_tty "$bin"; rc=$? ;;
    nezha) echo "哪吒探针已安装（探针本身不含面板）。须已有自己的哪吒面板：先在面板添加服务器，再在下面原生配置编辑里填面板地址和密钥；没有面板可先退出，探针留着不删、以后有面板再配。"
           tool_nezha_configure_service "$bin"; rc=$? ;;
    caddy) "$bin" version
           echo "Caddy 已安装到系统，以后直接敲 caddy。"
           _tool_option 1 '部署为 systemd 服务（开机自启、崩溃自动重启、日志 journal；默认站点 :80，已有 Caddyfile 不覆盖，部署前验证配置）' recommended
           _tool_option 2 '输入 caddy 参数直接运行（原有方式，如 run --config Caddyfile）'
           _tool_option 0 '返回（只装程序，不部署服务）'
           _tool_prompt '请选择 [0-2，回车=1]：'; IFS=$' \t' read -r args || args=""
           case "${args:-1}" in
             1) tool_caddy_deploy_service; rc=$? ;;
             2) echo "常用法：反代先写 Caddyfile（例：example.com { reverse_proxy 127.0.0.1:8080 }），再 run --config Caddyfile（自动 HTTPS，域名须先解析到本机）"
                echo "临时文件服务：file-server --listen 127.0.0.1:8080 --root /var/www（默认不 --browse，不公开目录列表）"
                _tool_prompt '输入 caddy 参数直接运行（回车结束）：'; IFS= read -r args || args=""
                if [ -n "$args" ]; then
                  if tool_args_confirm caddy "$args" stop; then tool_run_tty "$bin" "${TOOL_USER_ARGS[@]}"; rc=$?; else rc=2; fi
                else rc=0; fi ;;
             0) echo "已返回，Caddy 程序已装好但没有部署服务；下次选 caddy 可部署。"; rc=0 ;;
             *) echo "没看懂「$args」，已返回，没有部署服务。" >&2; rc=2 ;;
           esac ;;
    restic) echo "restic 已安装。常用法（先设仓库密码，丢了无法恢复）："
            echo "  初始化：restic -r /备份目录 init"
            echo "  备份：restic -r /备份目录 backup /要备份的目录"
            echo "  查看快照：restic -r /备份目录 snapshots"
            _tool_prompt '输入 restic 参数直接运行（回车看帮助）：'; IFS= read -r args || args=""
            if [ -z "$args" ]; then tool_run_tty "$bin" --help; rc=$?
            elif tool_args_confirm restic "$args" forget prune rewrite repair migrate restore tag remove passwd unlock --prune --remove --remove-all --cleanup; then
              tool_run_tty "$bin" "${TOOL_USER_ARGS[@]}"; rc=$?
            else rc=2; fi ;;
    rclone) echo "rclone 已安装。常用法："
            echo "  先配云存储：rclone config（按提示选网盘并授权）"
            echo "  查看远程：rclone lsd 远程名: ；复制：rclone copy 本地目录 远程名:目标目录"
            echo "  sync 会删目标多余文件，先加 --dry-run 预览"
            _tool_prompt '输入 rclone 参数直接运行（回车看帮助）：'; IFS= read -r args || args=""
            if [ -z "$args" ]; then tool_run_tty "$bin" --help; rc=$?
            elif tool_args_confirm rclone "$args" sync move moveto copyto purge delete deletefile rmdir rmdirs cleanup dedupe bisync --delete-before --delete-during --delete-after --delete-excluded --max-delete --rmdirs --drive-use-trash=false; then
              tool_run_tty "$bin" "${TOOL_USER_ARGS[@]}"; rc=$?
            else rc=2; fi ;;
    *) _tool_prompt "$(printf '输入 %s 参数（如 --help，回车看帮助）：' "$id")"; IFS= read -r args || args=""
       if [ -z "$args" ]; then tool_run_tty "$bin" --help; rc=$?
       elif tool_args_confirm "$id" "$args" delete purge remove; then tool_run_tty "$bin" "${TOOL_USER_ARGS[@]}"; rc=$?
       else rc=2; fi ;;
  esac
  [ -n "$tmpdir" ] && rm -rf "$tmpdir"; tool_history run "$id exit=$rc"; echo "$id 已结束，退出码 $rc。"; return "$rc"
}
# apt 模拟安装只查卸载：输出将被卸载的包名（每行一个）。
# 返回 0=无卸载 1=有卸载（名单在 stdout）2=模拟失败（详情 stderr）。
# --no-remove 下真冲突时 apt 多半直接报错退出，同样按不可装处理。
tool_apt_sim_removals() { # <包名...>
  local out rc=0 removals
  out=$(LC_ALL=C apt-get -s install --no-remove -o Dpkg::Options::=--force-confold -- "$@" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$out" | tail -n 5 >&2
    return 2
  fi
  removals=$(printf '%s\n' "$out" | awk '/^Remv /{print $2}')
  if [ -n "$removals" ]; then
    printf '%s\n' "$removals"
    return 1
  fi
  return 0
}
# 写 Docker 源前扫描已有源：/etc/apt/sources.list 主文件与
# sources.list.d 的 .list/.sources 里指向 download.docker.com
# 的条目，Signed-By 不是搭子将用的 keyring 就拒绝并点名文件（用户
# 自有源配置不静默覆盖/并存出两套信任根）。无 Signed-By 同样拒绝。
tool_docker_scan_sources() { # $1=sources.list.d 目录 $2=预期 signed-by 路径
  local _dir="$1" _expect="$2" _f _line _sb _vals _main
  _main="$(dirname "$_dir")/sources.list"
  for _f in "$_main" "$_dir"/*.list; do
    [ -f "$_f" ] || continue
    while IFS= read -r _line || [ -n "$_line" ]; do
      # 去掉行首空白再判注释，注释里的 docker 源不算已有源
      _line="${_line#"${_line%%[![:space:]]*}"}"
      case "$_line" in ''|'#'*) continue ;; esac
      case "$_line" in *download.docker.com*) ;; *) continue ;; esac
      _sb=$(printf '%s' "$_line" | sed -n 's/.*signed-by=\([^] ]*\).*/\1/p')
      if [ "$_sb" != "$_expect" ]; then
        echo "拒绝安装 Docker：已有源文件 $_f 指向 download.docker.com，但 signed-by 是「${_sb:-未设置}」，与搭子将用的 $_expect 不一致，不静默覆盖/并存。先人工核对该文件（改成一致或移走）再重试，没有改动任何源文件。" >&2
        return 1
      fi
    done < "$_f"
  done
  for _f in "$_dir"/*.sources; do
    [ -f "$_f" ] || continue
    # deb822 按空行分 stanza，只查 URIs 含 download.docker.com 的段；
    # 字段续行（行首空白）属于上一字段，URIs 续行里的 docker
    # 地址同样算，Signed-By 续行拼回原值再比。
    _vals=$(awk '
      function flush() { if (docker) print (sb == "" ? "MISSING" : sb); docker=0; sb=""; field="" }
      /^[[:space:]]*$/ { flush(); next }
      /^#/ { field=""; next }
      /^[[:space:]]/ {
        if (field=="uris" && $0 ~ /download\.docker\.com/) docker=1
        else if (field=="signed-by") { v=$0; sub(/^[[:space:]]+/, "", v); sb=sb " " v }
        next
      }
      /^[^:]+:/ {
        field=tolower($0); sub(/:.*$/, "", field)
        v=$0; sub(/^[^:]+:[[:space:]]*/, "", v)
        if (field=="uris" && v ~ /download\.docker\.com/) docker=1
        else if (field=="signed-by") sb=v
        next
      }
      { field="" }
      END { flush() }
    ' "$_f" 2>/dev/null)
    [ -n "$_vals" ] || continue
    while IFS= read -r _sb; do
      [ -n "$_sb" ] || continue
      if [ "$_sb" != "$_expect" ]; then
        echo "拒绝安装 Docker：已有源文件 $_f 指向 download.docker.com，但 Signed-By 是「$_sb」，与搭子将用的 $_expect 不一致，不静默覆盖/并存。先人工核对该文件（改成一致或移走）再重试，没有改动任何源文件。" >&2
        return 1
      fi
    done <<EOF
$_vals
EOF
  done
  return 0
}
# 源文件回滚副本：同目录临时文件+cp+cmp，成功打印副本路径；
# 原文件不存在打印空。备份失败返回 1，调用方中止、不写源。
_tool_docker_backup_one() { # $1=文件
  [ -e "$1" ] || { printf ''; return 0; }
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  local _bak
  _bak=$(mktemp "$(dirname "$1")/.vpsdazi-docker-bak.XXXXXX") || return 1
  if cp -p "$1" "$_bak" && cmp -s "$1" "$_bak"; then printf '%s' "$_bak"; return 0; fi
  rm -f "$_bak"; return 1
}
# 回滚 Docker 源文件到写前状态（有副本恢复副本、原不存在则删掉
# 本次写的），逐个验证。只回滚源文件，绝不卸载已装的包。
_tool_docker_rollback_sources() { # list list_bak key key_bak
  local _ok=1 _pair _dest _bak _tmp
  for _pair in "$1|$2" "$3|$4"; do
    _dest="${_pair%%|*}"; _bak="${_pair#*|}"
    if [ -n "$_bak" ]; then
      _tmp=$(mktemp "$(dirname "$_dest")/.vpsdazi-docker-rb.XXXXXX") || { _ok=0; continue; }
      if cp -p "$_bak" "$_tmp" && chmod 644 "$_tmp" && mv -f "$_tmp" "$_dest" && cmp -s "$_bak" "$_dest"; then
        rm -f "$_bak"
      else
        rm -f "$_tmp"; _ok=0
        echo "警告：Docker 源文件 $_dest 回滚未验证，写前副本保留在 $_bak，请手动恢复。" >&2
      fi
    else
      rm -f "$_dest" || _ok=0
      [ ! -e "$_dest" ] || _ok=0
    fi
  done
  [ "$_ok" -eq 1 ]
}
# Docker：官方 apt 源安装（不用 get.docker.com 管道）
tool_docker() {
  tool_is_tty || { echo "Docker 需要交互终端。" >&2; return 2; }
  if command -v docker >/dev/null 2>&1; then
    docker --version
    if docker ps >/dev/null 2>&1; then
      docker ps; return $?
    fi
    echo "Docker 已安装但服务没在运行，正在启动……"
    tool_systemctl enable --now docker >/dev/null 2>&1 || service docker start >/dev/null 2>&1 || true
    if docker ps >/dev/null 2>&1; then
      echo "Docker 服务已启动并验证可用。"
      docker ps; return $?
    fi
    # 启动失败给中文结论+下一步，不只刷英文 Cannot connect：
    # 先分清是服务单元根本不存在（只装了客户端）还是服务起不来。
    local _unit=""
    if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
      systemctl cat docker.service >/dev/null 2>&1 && _unit="yes" || _unit="no"
    fi
    if [ "$_unit" != "no" ]; then
      echo "结论：Docker 服务启动失败，守护进程没跑起来（上面英文报错就是连不上守护进程）。下一步：systemctl status docker 看失败原因，journalctl -u docker -n 50 看日志；常见是 daemon.json 写错、磁盘满或内核/容器环境不支持，修好后 systemctl restart docker 再 docker ps 验证。" >&2
      tool_history docker "start-failed unit=${_unit:-unknown}"
      return 1
    fi
    # 只装了客户端：落入下面完整安装（官方 apt 源，装前模拟防卸载）
    echo "检测到只装了 Docker 客户端、没装守护进程（docker.service 不存在），下面补装完整 Docker。"
  fi
  [ "$(id -u)" = 0 ] || { echo "安装 Docker 需要 root。" >&2; return 2; }
  tool_require_fn confirm_danger "安装 Docker" || return 1
  confirm_danger "确认用官方 apt 源安装 Docker 吗？发布端口可能绕过 UFW 常规规则，输入 y 继续。" || { echo "已取消。"; return 2; }
  local os_id codename os_release
  os_release=$(tool_sysroot_path /etc/os-release)
  # 只解析字段不 source（单引号值也认，防文件内容被当代码执行）
  os_id=$(detect_os_release_value "$os_release" ID)
  codename=$(detect_os_release_value "$os_release" VERSION_CODENAME)
  case "$os_id" in debian|ubuntu) ;; *) echo "不支持的系统：$os_id" >&2; return 2 ;; esac
  [ -n "$codename" ] || { echo "无法确认系统代号（VERSION_CODENAME 为空），不写软件源，未安装。" >&2; return 2; }
  case "$(dpkg --print-architecture 2>/dev/null)" in amd64|arm64) ;; *) echo "Docker 官方源不支持当前架构，未安装。" >&2; return 2 ;; esac
  if command -v podman >/dev/null 2>&1; then echo "提示：检测到 podman，与 Docker 可能冲突；搭子不自动卸载任何一方，确认共存无误再继续。"; fi
  for _cp in docker.io docker-doc docker-compose podman-docker containerd runc; do
    if dpkg -s "$_cp" >/dev/null 2>&1; then echo "提示：已有冲突包 $_cp，官方 Docker 安装可能失败；搭子不自动卸载，请人工处理。"; fi
  done
  local keyring_dir list_file sources_dir
  keyring_dir=$(tool_sysroot_path /etc/apt/keyrings)
  sources_dir=$(tool_sysroot_path /etc/apt/sources.list.d)
  list_file="$sources_dir/docker.list"
  # sources.list.d 不存在也要扫 sources.list 主文件
  if ! tool_docker_scan_sources "$sources_dir" "/etc/apt/keyrings/docker.asc"; then
    tool_history docker "install-refused 已有docker源Signed-By不一致"
    return 2
  fi
  echo "正在安装 Docker（官方 apt 源，详细输出进日志）……"
  local docker_log log_dir
  if declare -F state_dir >/dev/null 2>&1; then log_dir="$(state_dir)/logs"; else log_dir="${TMPDIR:-/tmp}"; fi
  mkdir -p "$log_dir" 2>/dev/null || log_dir="${TMPDIR:-/tmp}"
  docker_log=$(mktemp "$log_dir/apt-install-docker.XXXXXX.log") && chmod 600 "$docker_log"
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
  if ! apt-get -o DPkg::Lock::Timeout=60 -o APT::Update::Error-Mode=any update >"$docker_log" 2>&1; then echo "刷新软件源失败，详情看日志 $docker_log" >&2; tail -20 "$docker_log" >&2; tool_history docker "install-failed 刷新软件源，日志 $docker_log"; return 1; fi
  # 装前先模拟：发现要卸载已有包立即中止，搭子不自动卸载任何包
  local _sim_out _sim_rc=0
  _sim_out=$(tool_apt_sim_removals ca-certificates curl gnupg 2>>"$docker_log") || _sim_rc=$?
  if [ "$_sim_rc" -ne 0 ]; then
    echo "中止安装 Docker：装前置包会卸载已有包${_sim_out:+（$_sim_out）}或模拟失败，搭子不自动卸载已有包。先人工核对冲突（apt-get -s install ca-certificates curl gnupg 看预览），处理好再重试。详情看日志 $docker_log" >&2
    tool_history docker "install-aborted 前置包模拟发现卸载/失败，日志 $docker_log"; return 1
  fi
  if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install -y --no-remove ca-certificates curl gnupg >>"$docker_log" 2>&1; then echo "安装前置包失败，详情看日志 $docker_log" >&2; tail -20 "$docker_log" >&2; tool_history docker "install-failed 前置包，日志 $docker_log"; return 1; fi
  install -m 0755 -d "$keyring_dir" "$sources_dir" \
    || { echo "建 apt keyring/源目录失败，未写 Docker 源，未安装。" >&2; return 1; }
  local key_file="$keyring_dir/docker.asc"
  if [ -L "$list_file" ] || [ -L "$key_file" ]; then
    echo "拒绝安装 Docker：$list_file 或 $key_file 是软链接，不写穿。先人工核对链接目标，没有改动源文件。" >&2
    return 2
  fi
  # 改软件源前备份旧文件：状态目录备份与回滚副本任一失败都中止
  local _bf
  for _bf in "$list_file" "$key_file"; do
    if [ -f "$_bf" ] && declare -F backup_file >/dev/null 2>&1; then
      backup_file "$_bf" docker >/dev/null 2>&1 \
        || { echo "备份已有源文件 $_bf 失败，已中止安装，没有改动源文件。" >&2; tool_history docker "install-aborted 源文件备份失败"; return 1; }
    fi
  done
  local list_bak key_bak
  list_bak=$(_tool_docker_backup_one "$list_file") \
    || { echo "备份已有 $list_file 失败，已中止安装，没有改动源文件。" >&2; return 1; }
  key_bak=$(_tool_docker_backup_one "$key_file") \
    || { echo "备份已有 $key_file 失败，已中止安装，没有改动源文件。" >&2; [ -n "$list_bak" ] && rm -f "$list_bak"; return 1; }
  # GPG 密钥先下到同目录临时文件校验，再原子 mv，不留半截 keyring
  local key_tmp list_tmp
  key_tmp=$(mktemp "$keyring_dir/.docker.asc.XXXXXX") \
    || { echo "建临时文件失败，未写 Docker 源。" >&2; _tool_docker_rollback_sources "$list_file" "$list_bak" "$key_file" "$key_bak" || true; return 1; }
  if ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 60 \
       "https://download.docker.com/linux/$os_id/gpg" -o "$key_tmp" \
     || [ ! -s "$key_tmp" ] \
     || ! grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$key_tmp" \
     || ! chmod 644 "$key_tmp" || ! mv -f "$key_tmp" "$key_file"; then
    rm -f "$key_tmp"
    echo "下载/校验 Docker 官方 GPG 失败，已回滚源文件到写前状态，未安装（已装的前置包不自动卸载）。" >&2
    _tool_docker_rollback_sources "$list_file" "$list_bak" "$key_file" "$key_bak" || true
    tool_history docker "install-failed 下载官方 GPG，已回滚源"
    return 1
  fi
  list_tmp=$(mktemp "$sources_dir/.docker.list.XXXXXX") \
    || { echo "建临时文件失败，已回滚源文件。" >&2; _tool_docker_rollback_sources "$list_file" "$list_bak" "$key_file" "$key_bak" || true; return 1; }
  if ! printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
       "$(dpkg --print-architecture)" "$os_id" "$codename" > "$list_tmp" \
     || ! chmod 644 "$list_tmp" || ! mv -f "$list_tmp" "$list_file"; then
    rm -f "$list_tmp"
    echo "写 Docker 源文件失败，已回滚源文件到写前状态，未安装（已装的前置包不自动卸载）。" >&2
    _tool_docker_rollback_sources "$list_file" "$list_bak" "$key_file" "$key_bak" || true
    tool_history docker "install-failed 写源文件，已回滚源"
    return 1
  fi
  if ! apt-get -o DPkg::Lock::Timeout=60 -o APT::Update::Error-Mode=any update >>"$docker_log" 2>&1; then
    echo "刷新 Docker 软件源失败，详情看日志 $docker_log" >&2; tail -20 "$docker_log" >&2
    if _tool_docker_rollback_sources "$list_file" "$list_bak" "$key_file" "$key_bak"; then
      echo "已回滚 Docker 源文件到写前状态；已装的前置包不自动卸载。" >&2
    fi
    tool_history docker "install-failed 刷新Docker源已回滚，日志 $docker_log"; return 1
  fi
  # 正式安装前模拟：已有 containerd/runc 等冲突包会被卸载时立即中止，
  # 不自动卸载已有 containerd/runc/docker.io 等，人工处理后再来。
  _sim_rc=0
  _sim_out=$(tool_apt_sim_removals docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin 2>>"$docker_log") || _sim_rc=$?
  if [ "$_sim_rc" -ne 0 ]; then
    echo "中止安装 Docker：模拟发现安装会卸载已有包${_sim_out:+（$(printf '%s' "$_sim_out" | tr '\n' ' ')）}或模拟失败，搭子不自动卸载已有 containerd/runc 等包（可能有容器在用）。先确认这些包不用了、人工卸载并核对预览，再回来装。详情看日志 $docker_log" >&2
    if _tool_docker_rollback_sources "$list_file" "$list_bak" "$key_file" "$key_bak"; then
      echo "已回滚 Docker 源文件到写前状态；已装的前置包不自动卸载。" >&2
    fi
    tool_history docker "install-aborted 模拟发现卸载/失败已回滚源，日志 $docker_log"; return 1
  fi
  if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install -y --no-remove docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >>"$docker_log" 2>&1; then
    echo "Docker 安装失败，详情看日志 $docker_log" >&2; tail -20 "$docker_log" >&2
    if _tool_docker_rollback_sources "$list_file" "$list_bak" "$key_file" "$key_bak"; then
      echo "已回滚 Docker 源文件到写前状态；已装上的包不自动卸载（可能有容器/依赖在用），需要时人工核对后再处理。" >&2
    fi
    tool_history docker "install-failed已回滚源不卸载包，日志 $docker_log"; return 1
  fi
  # 安装成功才清回滚副本
  [ -n "$list_bak" ] && rm -f "$list_bak"
  [ -n "$key_bak" ] && rm -f "$key_bak"
  # 日志轮转：合并 daemon.json 不覆盖已有键；现有容器不继承新默认
  local _dj; _dj=$(tool_sysroot_path /etc/docker/daemon.json)
  mkdir -p "$(dirname "$_dj")" 2>/dev/null || true
  if [ -f "$_dj" ]; then
    grep -q log-driver "$_dj" 2>/dev/null || echo "提示：已有 daemon.json 未设日志轮转，为不覆盖你的配置未自动合并；建议手动加 log-driver json-file 与 max-size 10m/max-file 3。现有容器不继承新默认，需重建才生效。"
  else
    if printf '{\n  "log-driver": "json-file",\n  "log-opts": {"max-size": "10m", "max-file": "3"}\n}\n' > "$_dj" 2>/dev/null && grep -q log-driver "$_dj"; then
      echo "已写 Docker 日志轮转默认（10m x 3）；现有容器不继承，重建后生效。"
    else
      echo "警告：Docker 日志轮转默认写入失败（$_dj），容器日志可能无限增长，请手动设置。"
    fi
  fi
  # daemon.json 写后：Docker 已在跑时 enable --now 不会重读配置。
  # 重启会影响现有容器（无 live-restore 时容器会停/按重启策略恢复），
  # 必须单独确认并说明现有容器不继承新日志默认、需重建才生效。
  local _docker_was_active=0
  [ "$(systemctl is-active docker 2>/dev/null | head -n1)" = "active" ] && _docker_was_active=1
  tool_systemctl enable --now docker 2>/dev/null || service docker start 2>/dev/null || true
  if [ "$_docker_was_active" -eq 1 ] && [ -f "$_dj" ]; then
    echo "说明：Docker 原本就在运行，新写的 daemon.json 要重启 Docker 才被读取；现有容器不继承新日志轮转默认，需重建容器才生效（重启 Docker 本身不改已有容器的日志设置）。"
    if declare -F confirm_danger >/dev/null 2>&1 && confirm_danger "现在重启 Docker 让 daemon.json 生效吗？现有容器可能短暂停止并按各自重启策略恢复。输入 y 继续，回车暂不重启。"; then
      if tool_systemctl restart docker 2>/dev/null && [ "$(systemctl is-active docker 2>/dev/null | head -n1)" = "active" ]; then
        echo "Docker 已重启并验证 active，daemon.json 已被读取；现有容器仍不继承新日志默认，重建后生效。"
      else
        echo "警告：Docker 重启未验证 active，请手动 systemctl status docker 核对，现有容器状态先确认。" >&2
      fi
    else
      echo "暂不重启 Docker：daemon.json 已写好但尚未被读取，下次重启 Docker 时生效；现有容器不继承新日志默认，需重建才生效。"
    fi
  fi
  tool_history docker "installed 官方 apt 源，日志 $docker_log"
  docker --version
  if docker ps >/dev/null 2>&1; then
    echo "Docker 已安装且服务运行中，验证可用。"
    docker ps
    return $?
  fi
  echo "结论：Docker 包已装完，但服务没有在运行，暂时用不了。下一步：systemctl status docker 看状态，systemctl enable --now docker 启动，journalctl -u docker -n 50 看失败日志，起来后 docker ps 验证。" >&2
  tool_history docker "installed-but-not-running，日志 $docker_log"
  return 1
}

# ---------- acme.sh：SSL 证书申请与自动续期 ----------
# 官方 master 最新版完整包安装，显式 --server letsencrypt
# （默认 CA 是 ZeroSSL，无邮箱会卡 EAB）。
# 域名校验：普通域名或单层泛域名（*.example.com）；每标签 1-63、
# 不以 - 开头/结尾、至少两级、TLD 非纯数字。*.com、a.*.example.com、
# *example.com、尾随点、空标签一律拒绝（Let's Encrypt 也签不了）。
tool_acme_valid_domain() {
  local d="$1" base label rest tld
  case "$d" in
    '*.'*) base="${d#\*.}" ;;
    *'*'*) return 1 ;;
    *) base="$d" ;;
  esac
  [ "${#d}" -le 253 ] || return 1
  case "$base" in
    ''|.*|*.|*..*|*[!A-Za-z0-9.-]*) return 1 ;;
    *.*) ;;
    *) return 1 ;;
  esac
  tld="${base##*.}"
  [ "${#tld}" -ge 2 ] || return 1
  case "$tld" in *[!0-9]*) ;; *) return 1 ;; esac
  rest="$base"
  while [ -n "$rest" ]; do
    label="${rest%%.*}"
    [ -n "$label" ] && [ "${#label}" -le 63 ] || return 1
    case "$label" in -*|*-) return 1 ;; esac
    case "$rest" in *.*) rest="${rest#*.}" ;; *) rest="" ;; esac
  done
  return 0
}
tool_acme_valid_email() {
  [ "${#1}" -le 254 ] || return 1
  case "$1" in *..*|-*|*@-*) return 1 ;; esac
  [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}
# 网站根目录校验：绝对路径、已存在可写目录、不含 ..、不是系统目录。
# 软链接本身允许（/var/www/html 常是链接），但目标仍须是目录。
tool_acme_valid_webroot() {
  case "$1" in /*) ;; *) return 1 ;; esac
  case "/$1/" in */../*) return 1 ;; esac
  case "$1" in
    /|/etc|/etc/*|/root|/root/*|/usr|/usr/*|/bin|/bin/*|/sbin|/sbin/*|\
    /proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/var/lib|/var/lib/*) return 1 ;;
  esac
  [ -d "$1" ] && [ -w "$1" ]
}
tool_acme_home() {
  local home=""
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_SYSROOT:-}" ]; then
    home=$(tool_sysroot_path /root/.acme.sh)
  elif [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${ACME_HOME:-}" ]; then
    home="$ACME_HOME"
  elif [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then
    # root 只认 /root/.acme.sh：sudo 保留用户 HOME 时不以 root 执行
    # 用户可写目录里的 acme.sh。先 sudo -i 再运行。
    case "${ACME_HOME:-}" in
      ''|/root/.acme.sh) home="/root/.acme.sh" ;;
      *) echo "拒绝不安全的 ACME_HOME：$ACME_HOME（root 只允许 /root/.acme.sh，请先 sudo -i）" >&2; return 1 ;;
    esac
  else
    # 定版：搭子必须 root 运行，acme 不开放非 root（证书装 /etc/ssl、
    # 续期任务与部署权限都按 root 设计），文案与入口一致不留死分支。
    echo "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i（acme.sh 证书申请与部署按 root 设计，不开放普通用户模式）" >&2
    return 1
  fi
  case "$home" in
    /*) ;;
    *) echo "拒绝不安全的 acme 目录：$home（必须是绝对路径）" >&2; return 1 ;;
  esac
  case "$home" in */.blocked) echo "拒绝不安全的 acme 目录：$home" >&2; return 1 ;; esac
  if [ -L "$home" ]; then
    echo "拒绝：acme 目录是软链接（$home -> $(readlink "$home" 2>/dev/null || echo 未知)），先处理软链接再运行。" >&2
    return 1
  fi
  if [ -e "$home" ] && [ ! -d "$home" ]; then
    echo "拒绝：acme 目录路径已存在但不是目录：$home" >&2
    return 1
  fi
  printf '%s\n' "$home"
}
tool_acme_ensure() {
  local home
  # home 校验失败必须在这里拦截：此前 home 为空仍继续，后面会往
  # 空路径/根目录写。调用方同样检查返回值（双保险）。
  home=$(tool_acme_home) || return 1
  [ -n "$home" ] || { echo "无法确认 acme 目录，已停止。" >&2; return 1; }
  if [ -L "$home/acme.sh" ]; then
    echo "拒绝执行软链接的 acme.sh：$home/acme.sh（先确认来源，删掉软链接后重装）。" >&2
    return 1
  fi
  [ -x "$home/acme.sh" ] && return 0
  tool_require_fn confirm_danger "首次安装 acme.sh" || return 1
  confirm_danger "首次使用 acme.sh：将安装依赖并把 acme.sh 写到 $home，之后申请证书还会联网。确认继续吗？输入 y 继续。" || { echo "已取消，未安装 acme.sh。"; return 2; }
  tool_ensure_deps acme || return 1
  command -v curl >/dev/null 2>&1 || { echo "没有 curl，无法下载 acme.sh。" >&2; return 1; }
  local tmpdir actual
  tmpdir=$(mktemp -d "$(tool_tmp_base acme)/vpsdazi-acme.XXXXXX") || return 1
  # 下载官方 master 最新版完整包（内含 acme.sh 与 dnsapi 等）
  if ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 120 \
      "$(tool_lock_field acme path)" -o "$tmpdir/acme.tar.gz"; then
    echo "下载 acme.sh 完整包失败，未执行。" >&2; rm -rf "$tmpdir"; return 1
  fi
  mkdir -p "$home" && chmod 700 "$home" \
    || { echo "建 acme 目录或设置权限失败：$home，未安装。" >&2; rm -rf "$tmpdir"; return 1; }
  tar --no-same-owner -xzf "$tmpdir/acme.tar.gz" -C "$tmpdir" \
    || { echo "解包 acme.sh 完整包失败，未执行。" >&2; rm -rf "$tmpdir"; return 1; }
  [ -f "$tmpdir/acme.sh-master/acme.sh" ] \
    || { echo "完整包里没找到 acme.sh，未执行。" >&2; rm -rf "$tmpdir"; return 1; }
  ( cd "$tmpdir/acme.sh-master" && ./acme.sh --install --home "$home" --config-home "$home" --cert-home "$home" --no-profile ) \
    || { echo "acme.sh 安装失败，未完成。" >&2; rm -rf "$tmpdir"; return 1; }
  rm -rf "$tmpdir"
  if [ -x "$home/acme.sh" ] && [ ! -L "$home/acme.sh" ]; then
    return 0
  fi
  echo "acme.sh 安装后仍不可执行：$home/acme.sh，未完成。" >&2
  return 1
}
# 关自动升级：直接写/核 account.conf AUTO_UPGRADE=0 并读回验证；
tool_acme_apply_cert_perms() {
  local certdir="$1" group="${2:-}"
  if [ -n "$group" ]; then
    chgrp "$group" "$certdir" "$certdir/key.pem" "$certdir/fullchain.pem" 2>/dev/null || return 1
    chmod 750 "$certdir" && chmod 640 "$certdir/key.pem" && chmod 644 "$certdir/fullchain.pem" || return 1
  else
    chmod 700 "$certdir" && chmod 600 "$certdir/key.pem" && chmod 644 "$certdir/fullchain.pem" || return 1
  fi
  # 读回验证：私钥与目录的 other 位必须为 0，不靠 chmod 退出码自证
  local km dm
  km=$(stat -c '%a' "$certdir/key.pem" 2>/dev/null || stat -f '%Lp' "$certdir/key.pem" 2>/dev/null)
  dm=$(stat -c '%a' "$certdir" 2>/dev/null || stat -f '%Lp' "$certdir" 2>/dev/null)
  case "$km" in ''|*[!0-9]*) return 1 ;; esac
  case "$dm" in ''|*[!0-9]*) return 1 ;; esac
  [ $((8#$km & 8#007)) -eq 0 ] && [ $((8#$dm & 8#007)) -eq 0 ]
}
# 续期重部署后 acme 会重写证书文件、权限可能被重置；把同样的权限
# 修复写进 reloadcmd，续期时先修权限再重载服务。路径/组名 POSIX 单引号转义（reloadcmd 可能由 dash 执行）。
tool_acme_perm_cmd() {
  local certdir="$1" group="${2:-}" qd qk qf qg
  qd=$(_tool_posix_quote "$certdir"); qk=$(_tool_posix_quote "$certdir/key.pem"); qf=$(_tool_posix_quote "$certdir/fullchain.pem")
  if [ -n "$group" ]; then
    qg=$(_tool_posix_quote "$group")
    printf 'chgrp %s %s %s %s && chmod 750 %s && chmod 640 %s && chmod 644 %s' "$qg" "$qd" "$qk" "$qf" "$qd" "$qk" "$qf"
  else
    printf 'chmod 700 %s && chmod 600 %s && chmod 644 %s' "$qd" "$qk" "$qf"
  fi
}
# 证书部署目录名：普通域名用域名本身，泛域名用 _.<根域>（与
# acme.sh 内部目录同一写法）。不能用 wildcard.<根域>：那本身是
# 合法普通域名，*.example.com 与 wildcard.example.com 两张证书
# 会撞同一部署目录互相覆盖；下划线不是合法域名标签，不会撞。
# 含根域的泛域名证书同样进 _.<根域> 目录（它签的是泛域名那张，
# 根域只是附带名字）。旧 wildcard.<根域> 目录已有证书不迁移、
# 不动，部署时明说（见 tool_acme 旧目录提示）。
tool_acme_certdir_name() { # $1=域名
  case "$1" in
    '*.'*) printf '_.%s\n' "${1#\*.}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}
# 证书与私钥配对验证（F3/F4 共用）：两边公钥必须完全一致，
# 解析不出/缺 openssl 一律不通过，不靠文件存在冒充部署成功。
tool_acme_cert_key_pair_ok() { # $1=fullchain/cert $2=key
  [ -s "$1" ] && [ -s "$2" ] || return 1
  command -v openssl >/dev/null 2>&1 || return 1
  local _cpub _kpub
  _cpub=$(openssl x509 -in "$1" -noout -pubkey 2>/dev/null) || return 1
  _kpub=$(openssl pkey -in "$2" -pubout 2>/dev/null) || return 1
  [ -n "$_cpub" ] && [ "$_cpub" = "$_kpub" ]
}
# acme 内部证书目录候选（internal_cert 与 verify_existing 共用
# 同一口径）：泛域名才加 _.<根域> 等候选，普通域名不去认泛域名
# 那张证书的目录，避免指纹/SAN 核对认错对象。
tool_acme_internal_dirs() { # $1=acme home $2=主域名
  printf '%s\n' "$1/${2}_ecc" "$1/$2"
  case "$2" in
    '*.'*) printf '%s\n' "$1/_.${2#\*.}_ecc" "$1/_.${2#\*.}" \
             "$1/wildcard.${2#\*.}_ecc" "$1/${2#\*.}_ecc" ;;
  esac
}
# acme 内部证书路径：找不到输出空、返回 1
tool_acme_internal_cert() { # $1=acme home $2=主域名
  local _home="$1" _domain="$2" _d _f
  while IFS= read -r _d; do
    if [ -s "$_d/fullchain.cer" ]; then printf '%s\n' "$_d/fullchain.cer"; return 0; fi
    for _f in "$_domain.cer" "_.${_domain#\*.}.cer"; do
      if [ -s "$_d/$_f" ]; then printf '%s\n' "$_d/$_f"; return 0; fi
    done
  done <<EOF
$(tool_acme_internal_dirs "$_home" "$_domain")
EOF
  return 1
}
tool_acme_cert_fingerprint() { # $1=cert file -> sha256 指纹，读不到返回1
  [ -s "$1" ] || return 1
  command -v openssl >/dev/null 2>&1 || return 1
  openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^[^=]*=//'
}
# 部署指纹核对：部署目录 fullchain 必须与 acme 内部证书同一张。
# 内部找不到/指纹读不到/不一致一律失败（unknown 不当部署成功）。
tool_acme_deploy_fingerprint_ok() { # $1=home $2=domain $3=certdir
  local _internal _fp_deploy _fp_internal
  _internal=$(tool_acme_internal_cert "$1" "$2") || return 1
  [ -n "$_internal" ] || return 1
  _fp_deploy=$(tool_acme_cert_fingerprint "$3/fullchain.pem") || return 1
  _fp_internal=$(tool_acme_cert_fingerprint "$_internal") || return 1
  [ -n "$_fp_deploy" ] && [ "$_fp_deploy" = "$_fp_internal" ]
}
# acme --issue 返回 2（已有证书未到期跳过签发）时验已有证书：
# SAN 集合与本次域名精确相等、未过期、与私钥配对，全过才放行
# 重新部署；任一不过返回 1，调用方停手、不自动 --force 重签。
tool_acme_verify_existing() { # $1=acme home $2=主域名 $3..=期望 SAN 全部域名
  local _home="$1" _domain="$2"; shift 2
  local _cer="" _key="" _d _f
  while IFS= read -r _d; do
    [ -n "$_cer" ] && break
    for _f in "$_domain" "_.${_domain#\*.}"; do
      if [ -s "$_d/$_f.cer" ] && [ -s "$_d/$_f.key" ]; then
        _cer="$_d/$_f.cer"; _key="$_d/$_f.key"; break
      fi
      if [ -s "$_d/fullchain.cer" ] && [ -s "$_d/$_f.key" ]; then
        _cer="$_d/fullchain.cer"; _key="$_d/$_f.key"; break
      fi
    done
  done <<EOF
$(tool_acme_internal_dirs "$_home" "$_domain")
EOF
  if [ -z "$_cer" ]; then
    echo "acme 目录里没找到 $_domain 的已有证书/私钥（$_home/${_domain}_ecc 或 $_home/$_domain），无法确认已有证书。" >&2
    return 1
  fi
  command -v openssl >/dev/null 2>&1 || { echo "没有 openssl，无法验证已有证书。" >&2; return 1; }
  if ! openssl x509 -in "$_cer" -noout -checkend 0 >/dev/null 2>&1; then
    echo "已有证书 $_cer 已过期或无法解析。" >&2; return 1
  fi
  local _sans _expect
  # 只删空格/制表/回车，不能删全部空白：换行是 SAN 分隔，删掉
  # 会把多个 SAN 拼成一个，泛域名+根域的已有证书永远验不过。
  _sans=$(openssl x509 -in "$_cer" -noout -ext subjectAltName 2>/dev/null \
    | tr ',' '\n' | sed -n 's/.*DNS://p' | tr -d ' \t\r' | LC_ALL=C sort)
  if [ -z "$_sans" ]; then
    _sans=$(openssl x509 -in "$_cer" -noout -text 2>/dev/null \
      | grep -o 'DNS:[^,[:space:]]*' | sed 's/^DNS://' | LC_ALL=C sort)
  fi
  _expect=$(printf '%s\n' "$@" | LC_ALL=C sort)
  if [ "$_sans" != "$_expect" ]; then
    echo "已有证书 SAN（$(printf '%s' "$_sans" | tr '\n' ' ')）与本次域名（$(printf '%s' "$_expect" | tr '\n' ' ')）不精确一致。" >&2
    return 1
  fi
  if ! tool_acme_cert_key_pair_ok "$_cer" "$_key"; then
    echo "已有证书与私钥不配对或无法解析（$_cer / $_key）。" >&2; return 1
  fi
  return 0
}
tool_acme() {
  tool_is_tty || { echo "acme.sh 需要交互终端。" >&2; return 2; }
  tool_acme_ensure; local ensure_rc=$?; [ "$ensure_rc" -eq 0 ] || return "$ensure_rc"
  local home; home=$(tool_acme_home) || return 1
  [ -n "$home" ] && [ -x "$home/acme.sh" ] && [ ! -L "$home/acme.sh" ] \
    || { echo "acme.sh 不可执行或目录不安全：$home，已停止。" >&2; return 1; }
  local acme="$home/acme.sh"
  while true; do
    echo ""
    echo "acme.sh — SSL 证书申请与自动续期"
    _tool_option 1 '申请证书'
    _tool_option 2 '查看已有证书'
    _tool_option 3 '续期全部'
    _tool_option 0 '返回'
    _tool_prompt '请选择 [0-3]（回车默认 0，返回）：'; local choice; IFS=$' \t' read -r choice || return 0
    case "$choice" in
      0|"") return 0 ;;
      2) "$acme" --home "$home" --list ;;
      3) "$acme" --home "$home" --renew-all --treat-skip-as-success; local renew_rc=$?
         if [ "$renew_rc" -eq 0 ]; then
           echo "续期检查完成：到期证书已续期或未到期跳过。"
         else
           echo "续期没有全部成功（退出码 $renew_rc），看上面 acme.sh 的报错，不要当成已续期。"
         fi ;;
      1)
        local domain email method webroot token root_domain="" include_root=0 root_ans=""
        local -a issue_domains=()
        _tool_prompt '域名（如 example.com；泛域名写 *.example.com，泛域名必须选 Cloudflare DNS 验证）：'; IFS= read -r domain || continue
        if ! tool_acme_valid_domain "$domain"; then
          echo "域名格式不对（须是 example.com 或 *.example.com 这类完整域名，标签不能以 - 开头/结尾），已取消。"
          continue
        fi
        issue_domains=(-d "$domain")
        case "$domain" in
          \*.*)
            root_domain="${domain#\*.}"
            echo "这是泛域名，必须选 [3] Cloudflare DNS 验证，独立模式/网站目录签不了泛域名。"
            echo "注意：$domain 只覆盖一级子域名（如 www.$root_domain），不覆盖根域 $root_domain 本身。"
            _tool_prompt "$(printf '同时把根域 %s 也加进这张证书吗？[回车加 / n 只签泛域名]：' "$root_domain")"
            IFS=$' \t' read -r root_ans || root_ans=""
            case "$root_ans" in
              n|N) echo "只签泛域名 $domain，根域 $root_domain 不在这张证书里。" ;;
              *) include_root=1; issue_domains+=(-d "$root_domain")
                 echo "将同时签：$domain 与根域 $root_domain（一张证书两个名字）。" ;;
            esac
            ;;
        esac
        _tool_prompt '邮箱（可选，回车跳过，证书通知用）：'; IFS= read -r email || email=""
        if [ -n "$email" ] && ! tool_acme_valid_email "$email"; then
          echo "邮箱格式不对：$email，已取消本次申请（改对再来，或回车跳过邮箱）。"
          continue
        fi
        echo "验证方式："
        _tool_option 1 '独立模式（80 端口空闲、域名已解析到本机）' recommended
        _tool_option 2 '网站目录'
        _tool_option 3 'Cloudflare DNS'
        while true; do
          _tool_prompt '请选择 [1-3]（回车默认 1）：'; IFS=$' \t' read -r method || method=""
          case "${method:-1}" in
            1|2|3) method="${method:-1}"; break ;;
            *) echo "没看懂「$method」，请输入 1、2 或 3（不会默认独立模式）。" ;;
          esac
        done
        case "$domain" in
          \*.*) if [ "$method" != "3" ]; then echo "泛域名只能用 Cloudflare DNS 验证（选 3），已取消本次申请，没有按独立模式硬签。"; continue; fi ;;
        esac
        if [ -n "$email" ]; then
          if ! "$acme" --home "$home" --register-account --server letsencrypt -m "$email" >/dev/null 2>&1; then
            echo "提醒：邮箱 $email 注册/更新到 Let's Encrypt 账号没有成功（可能已注册或网络问题），证书通知邮箱无法确认；继续申请，签发结果以下面为准。" >&2
          fi
        fi
        local rc=1
        case "${method:-1}" in
          2) _tool_prompt '网站根目录（如 /var/www/html）：'; IFS= read -r webroot || webroot=""
             if ! tool_acme_valid_webroot "$webroot"; then
               echo "网站根目录不合法：$webroot（须是已存在、可写的绝对路径目录，不能是 /etc、/root 等系统目录），已取消。"
               continue
             fi
             "$acme" --home "$home" --issue --server letsencrypt "${issue_domains[@]}" -w "$webroot" -k ec-384; rc=$? ;;
          3) _tool_prompt 'Cloudflare Token（隐藏输入，最小权限）：'; IFS= read -rs token; echo ""
             [ -n "$token" ] || { echo "没有 Token，已取消。"; continue; }
             CF_Token="$token" "$acme" --home "$home" --issue --server letsencrypt "${issue_domains[@]}" --dns dns_cf -k ec-384; rc=$?
             unset token ;;
          *) "$acme" --home "$home" --issue --server letsencrypt "${issue_domains[@]}" --standalone -k ec-384; rc=$? ;;
        esac
        local reused_existing=0
        if [ "$rc" -eq 2 ]; then
          # acme 已有未到期证书时跳过签发返回 2：验已有证书
          # （SAN 精确/未过期/配对）全过才继续部署，验不过停、
          # 不自动 --force（避免无谓重签撞速率限制）。
          local -a _expect_domains=("$domain")
          [ "$include_root" -eq 1 ] && _expect_domains+=("$root_domain")
          if tool_acme_verify_existing "$home" "$domain" "${_expect_domains[@]}"; then
            echo "已有证书未到期（acme 返回 2 跳过签发），已验证 SAN/有效期/私钥配对，不重新签发，继续部署这张已有证书。"
            reused_existing=1; rc=0
          else
            echo "acme 返回 2（已有证书跳过签发），但已有证书验证未通过（见上），已停止，没有部署、没有自动 --force 重签。处理后重试，或确认要重签时手动 acme.sh --issue --force。" >&2
            continue
          fi
        fi
        if [ "$rc" -ne 0 ]; then echo "申请没有成功（退出码 $rc），看上面 acme.sh 的报错；常见原因：域名没解析到本机、80 被占或防火墙没放行。"; continue; fi
        local certdir; certdir=$(tool_sysroot_path "/etc/ssl/$(tool_acme_certdir_name "$domain")")
        if [ "$(id -u)" = 0 ]; then
          # 目录校验：软链接/普通文件/非 root 属主一律不部署（防 root
          # 把私钥写穿软链接或写进别人可控的目录）。
          local certdir_ok=1 cert_owner=""
          if [ -L "$certdir" ] || { [ -e "$certdir" ] && [ ! -d "$certdir" ]; }; then
            certdir_ok=0
          elif ! mkdir -p "$certdir" 2>/dev/null || [ -L "$certdir" ]; then
            certdir_ok=0
          else
            cert_owner=$(stat -c '%u' "$certdir" 2>/dev/null || stat -f '%u' "$certdir" 2>/dev/null)
            # 测试模式下目录属主是测试用户，不按真实 root 属主拦截
            if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$cert_owner" != "0" ]; then
              certdir_ok=0
            fi
          fi
          if [ "$certdir_ok" -ne 1 ]; then
            echo "证书已签发，但部署到 $certdir 失败（目录是软链接/不是目录/属主不是 root/无法创建），不要当成已安装；证书原件在 $home 里，处理目录后重试部署。"
          else
            # 按实际用证书的服务定权限：探服务运行用户，非 root 才给组读
            local svc="" svc_user="" cert_group="" reload=""
            local -a _svc_candidates=()
            if command -v systemctl >/dev/null 2>&1; then
              local _cand
              for _cand in nginx caddy x-ui; do
                [ "$(systemctl is-active "$_cand" 2>/dev/null)" = "active" ] && _svc_candidates+=("$_cand")
              done
            fi
            if [ "${#_svc_candidates[@]}" -eq 1 ]; then
              svc="${_svc_candidates[0]}"
            elif [ "${#_svc_candidates[@]}" -gt 1 ]; then
              # 多个候选都在运行：不猜谁用这张证书，让用户选
              # （选错会给错组读私钥、重载错服务）。
              echo "检测到多个可能用证书的服务都在运行：${_svc_candidates[*]}。这张证书是给哪个服务的？"
              local _si=1
              for _cand in "${_svc_candidates[@]}"; do _tool_option "$_si" "$_cand" '' plain; _si=$((_si + 1)); done
              _tool_option 0 '都不是/不确定（证书按 root-only 部署，续期后手动重载）' '' plain
              local _svc_ans=""; _tool_prompt "请选择 [0-${#_svc_candidates[@]}]（回车默认 0，不猜）："
              IFS=$' \t' read -r _svc_ans || _svc_ans=""
              case "$_svc_ans" in
                ''|0) svc=""; echo "未选服务：证书按 root-only 部署，续期后请手动重载实际用证书的服务。" ;;
                *[!0-9]*) svc=""; echo "没看懂「$_svc_ans」，不猜服务：证书按 root-only 部署，续期后手动重载。" >&2 ;;
                *)
                  if [ "$_svc_ans" -ge 1 ] && [ "$_svc_ans" -le "${#_svc_candidates[@]}" ]; then
                    svc="${_svc_candidates[$((_svc_ans - 1))]}"
                  else
                    svc=""; echo "编号超出范围，不猜服务：证书按 root-only 部署，续期后手动重载。" >&2
                  fi ;;
              esac
            fi
            case "$svc" in
              nginx) reload="systemctl reload nginx" ;;
              caddy) reload="systemctl reload caddy" ;;
              x-ui) reload="systemctl restart x-ui" ;;
            esac
            if [ -n "$svc" ]; then
              svc_user=$(systemctl show -p User --value "$svc" 2>/dev/null | tr -d '[:space:]')
              case "$svc_user" in
                ''|root) cert_group="" ;;
                *[!A-Za-z0-9_-]*) cert_group="" ;;
                *) cert_group=$(systemctl show -p Group --value "$svc" 2>/dev/null | tr -d '[:space:]')
                   case "$cert_group" in ''|*[!A-Za-z0-9_-]*) cert_group=$(id -gn "$svc_user" 2>/dev/null) ;; esac
                   case "$cert_group" in ''|*[!A-Za-z0-9_-]*) cert_group="" ;; esac
                   # 组不存在就退回 root-only 并明说，不假装服务能读
                   if [ -n "$cert_group" ] && ! getent group "$cert_group" >/dev/null 2>&1; then
                     echo "提醒：$svc 运行用户 $svc_user 的组 $cert_group 无法确认，证书按 root-only 部署，$svc 可能读不到私钥。" >&2
                     cert_group=""
                   fi ;;
              esac
            fi
            # 覆盖已有证书默认保留原组/模式：原私钥权限安全
            # （other 无权限）时以原组为准，不按猜测的服务改组；
            # 原权限不安全（other 可读）才按服务组/root-only 收紧。
            if [ -s "$certdir/key.pem" ]; then
              local _old_km _old_kg
              _old_km=$(stat -c '%a' "$certdir/key.pem" 2>/dev/null || stat -f '%Lp' "$certdir/key.pem" 2>/dev/null)
              _old_kg=$(stat -c '%G' "$certdir/key.pem" 2>/dev/null || stat -f '%Sg' "$certdir/key.pem" 2>/dev/null)
              case "$_old_km" in ''|*[!0-9]*) _old_km="" ;; esac
              if [ -n "$_old_km" ] && [ $((8#$_old_km & 8#007)) -eq 0 ]; then
                if [ -n "$_old_kg" ] && [ "$_old_kg" != "root" ] && getent group "$_old_kg" >/dev/null 2>&1; then
                  cert_group="$_old_kg"
                  echo "已有证书私钥原组 $_old_kg、模式 $_old_km 安全，覆盖默认保留原组/模式（目录 750、私钥 640、组 $_old_kg）。"
                elif [ "$_old_kg" = "root" ]; then
                  cert_group=""
                  echo "已有证书私钥原为 root-only（模式 $_old_km），覆盖默认保留 root-only（目录 700、私钥 600）。"
                fi
              fi
            fi
            echo "续期后自动重载：${reload:-未检测到/未选定 nginx/caddy/x-ui，续期后请手动重载用证书的服务（nginx: systemctl reload nginx；caddy: systemctl reload caddy；3x-ui: systemctl restart x-ui）}"
            # reloadcmd 始终带权限修复（续期重写文件后先修权限再重载）
            local reload_full; reload_full=$(tool_acme_perm_cmd "$certdir" "$cert_group")
            [ -n "$reload" ] && reload_full="$reload_full && $reload"
            # 同目录已有证书：覆盖前确认（回车不覆盖，证书原件在 acme 目录）；
            # 旧版泛域名曾部署到根域目录，迁移说明一并讲清。
            local _deploy_ok=1
            case "$domain" in
              \*.*)
                local _legacy_dir
                for _legacy_dir in "$(tool_sysroot_path "/etc/ssl/${domain#\*.}")" \
                                   "$(tool_sysroot_path "/etc/ssl/wildcard.${domain#\*.}")"; do
                  if [ "$_legacy_dir" != "$certdir" ] && [ -s "$_legacy_dir/fullchain.pem" ]; then
                    echo "注意：旧目录 $_legacy_dir 里已有证书（旧版泛域名部署目录）。新证书部署到 $certdir，旧目录不迁移、不动；服务配置若还指向 $_legacy_dir，要改成 $certdir 才会用上新证书，改完重载服务。"
                  fi
                done ;;
            esac
            if [ -s "$certdir/fullchain.pem" ] || [ -s "$certdir/key.pem" ]; then
              echo "目录 $certdir 里已有证书，继续会覆盖已有证书文件（续期部署也会更新这里）。"
              _tool_prompt '确认覆盖已有证书吗？[y 覆盖 / 回车不覆盖]：'
              local _ow_ans=""; IFS=$' \t' read -r _ow_ans || _ow_ans=""
              case "$_ow_ans" in
                y|Y) echo "将覆盖 $certdir 里的已有证书。" ;;
                *) _deploy_ok=0
                   echo "不覆盖：新证书原件在 $home 里，$certdir 保持原样；确认要换再重跑部署。" ;;
              esac
            fi
            # 目录权限在覆盖确认后才改：拒绝覆盖时目录保持原样
            if [ "$_deploy_ok" -eq 1 ]; then
              if [ -n "$cert_group" ]; then
                chmod 750 "$certdir" 2>/dev/null && chgrp "$cert_group" "$certdir" 2>/dev/null || true
                echo "证书目录权限：750、私钥 640、组 $cert_group（$svc 以 $svc_user 运行，只给该服务组读，私钥不全局可读）。"
              else
                chmod 700 "$certdir" 2>/dev/null || true
                echo "证书目录权限：700、私钥 600（${svc:+$svc 以 root 运行，}只 root 可读，私钥不全局可读）。"
              fi
            fi
            # 部署前备份旧证书对：部署中途失败/新对配对验不过时
            # 恢复旧对，不留半新半旧冒充已部署。备份失败不部署。
            local _old_pair_dir="" _had_old_chain=0 _had_old_key=0
            if [ "$_deploy_ok" -eq 1 ]; then
              _old_pair_dir=$(mktemp -d "${TMPDIR:-/tmp}/vpsdazi-acme-oldpair.XXXXXX" 2>/dev/null) || _old_pair_dir=""
              if [ -z "$_old_pair_dir" ] || ! chmod 700 "$_old_pair_dir"; then
                _deploy_ok=0
                echo "备份旧证书对的临时目录建不出来，已停止部署，没有覆盖 $certdir。" >&2
              else
                [ -s "$certdir/fullchain.pem" ] && _had_old_chain=1
                [ -s "$certdir/key.pem" ] && _had_old_key=1
                if { [ "$_had_old_chain" -eq 0 ] || cp -p "$certdir/fullchain.pem" "$_old_pair_dir/fullchain.pem"; } \
                   && { [ "$_had_old_key" -eq 0 ] || cp -p "$certdir/key.pem" "$_old_pair_dir/key.pem"; }; then
                  :
                else
                  _deploy_ok=0
                  echo "备份旧证书对失败，已停止部署，没有覆盖 $certdir。" >&2
                fi
              fi
            fi
            local install_rc=1
            if [ "$_deploy_ok" -ne 1 ]; then
              install_rc=2
            else
            "$acme" --home "$home" --install-cert -d "$domain" --ecc --key-file "$certdir/key.pem" --fullchain-file "$certdir/fullchain.pem" --reloadcmd "$reload_full"; install_rc=$?
            fi
            # 部署后验新对配对（与 F3 共用 helper）；验不过恢复旧对
            local _pair_ok=0
            if [ "$_deploy_ok" -eq 1 ] && tool_acme_cert_key_pair_ok "$certdir/fullchain.pem" "$certdir/key.pem" \
               && tool_acme_deploy_fingerprint_ok "$home" "$domain" "$certdir"; then
              _pair_ok=1
            fi
            # 部署命令失败且旧对逐字节未变：根本没部署成（不是
            # 重载失败），按部署失败处理，不拿旧对冒充新部署。
            # 例外 reused_existing：部署的本就是同一张已有证书，
            # 同对未变是预期结果，rc≠0 多为重载失败，按已部署、
            # 重载未确认报告（下方 install_rc 分支），不报部署失败。
            if [ "$_pair_ok" -eq 1 ] && [ "$install_rc" -ne 0 ] \
               && [ "$reused_existing" -ne 1 ] \
               && [ "$_had_old_chain" -eq 1 ] && [ "$_had_old_key" -eq 1 ] \
               && cmp -s "$_old_pair_dir/fullchain.pem" "$certdir/fullchain.pem" \
               && cmp -s "$_old_pair_dir/key.pem" "$certdir/key.pem"; then
              _pair_ok=0
            fi
            if [ "$_deploy_ok" -ne 1 ]; then
              echo "证书未部署（已签发/已有证书未覆盖）（你选择不覆盖 $certdir 的已有证书，或旧对备份失败）；原件在 $home 里。"
            elif [ "$_pair_ok" -ne 1 ]; then
              local _restored=1
              if [ "$_had_old_chain" -eq 1 ]; then
                cp -p "$_old_pair_dir/fullchain.pem" "$certdir/fullchain.pem" && cmp -s "$_old_pair_dir/fullchain.pem" "$certdir/fullchain.pem" || _restored=0
              else
                rm -f "$certdir/fullchain.pem" || _restored=0
              fi
              if [ "$_had_old_key" -eq 1 ]; then
                cp -p "$_old_pair_dir/key.pem" "$certdir/key.pem" && cmp -s "$_old_pair_dir/key.pem" "$certdir/key.pem" || _restored=0
              else
                rm -f "$certdir/key.pem" || _restored=0
              fi
              if [ "$_had_old_chain" -eq 1 ] && [ "$_had_old_key" -eq 1 ]; then
                tool_acme_apply_cert_perms "$certdir" "$cert_group" || _restored=0
              fi
              if [ "$_restored" -eq 1 ] && { [ "$_had_old_chain" -eq 1 ] || [ "$_had_old_key" -eq 1 ]; }; then
                echo "证书部署到 $certdir 失败（退出码 $install_rc，新证书对配对/指纹验证未通过），已恢复部署前的旧证书对，不要当成已部署新证书；原件在 $home 里，看上面 acme.sh 报错后重试。" >&2
              elif [ "$_restored" -eq 1 ]; then
                echo "证书部署到 $certdir 失败（退出码 $install_rc，新证书对配对/指纹验证未通过），已清理本次写入的残缺文件，不要当成已部署；原件在 $home 里，看上面 acme.sh 报错后重试。" >&2
              else
                echo "证书部署到 $certdir 失败（退出码 $install_rc）且旧证书对恢复未验证，$certdir 可能半新半旧，不要当成已部署；旧对备份在 $_old_pair_dir，请手动核对恢复。" >&2
                _old_pair_dir=""
              fi
            elif ! tool_acme_apply_cert_perms "$certdir" "$cert_group"; then
              echo "证书文件已部署到 $certdir 且配对验证通过，但权限设置/验证失败，不要当成部署完成；手动核对 $certdir 与 key.pem 权限（私钥不得全局可读）。" >&2
            elif [ "$install_rc" -ne 0 ]; then
              echo "证书已部署到 $certdir 且配对/权限已验证，但 acme 部署命令退出码 $install_rc（多为续期重载命令失败），服务是否已加载新证书无法确认，请手动重载核对。" >&2
            else
              local root_note=""; [ "$include_root" -eq 1 ] && root_note="（含根域 $root_domain）"
              if [ "$reused_existing" -eq 1 ]; then
                echo "已有证书已重新部署：$certdir/fullchain.pem 与 $certdir/key.pem$root_note（未重新签发）；acme.sh 会按自己的续期任务自动续期、重新部署并修复权限${reload:+、重载服务}。"
              else
                echo "证书已签发并部署：$certdir/fullchain.pem 与 $certdir/key.pem$root_note；acme.sh 会按自己的续期任务自动续期、重新部署并修复权限${reload:+、重载服务}。"
              fi
            fi
            [ -n "$_old_pair_dir" ] && rm -rf "$_old_pair_dir"
          fi
        else
          echo "证书已签发，保存在 $home/$domain，尚未部署；以 root 运行可部署到 /etc/ssl/$(tool_acme_certdir_name "$domain")。"
        fi
        "$acme" --home "$home" --list
        ;;
      *) echo "请输入 1、2、3 或 0。" ;;
    esac
  done
}

# ---------- 任务向导：复用已有工具，逐步确认、可跳过、只读优先 ----------
# 入口：vpsdazi wizard new|network|xui（不在菜单里占编号）。每步先说明再问，输入 y 才执行，
# 回车/n 跳过，q 结束向导；执行工具前仍走 tool_run 的能力检查与确认。
wizard_ask() { # $1=步号标题 $2=说明；0=执行 1=跳过 2=结束
  echo ""
  echo "-- $1 --"
  echo "$2"
  local ans=""
  _tool_prompt '执行这一步吗？[y 执行 / 回车跳过 / q 结束向导]：'
  if ! IFS=$' \t' read -r ans; then echo ""; return 2; fi
  case "$ans" in
    y|Y) return 0 ;;
    q|Q) echo "向导结束，后面的步骤没有执行。"; return 2 ;;
    *) echo "已跳过这一步。"; return 1 ;;
  esac
}

wizard_step_tool() { # $1=标题 $2=说明 $3=工具ID [参数...]
  local title="$1" desc="$2" id="$3"; shift 3
  wizard_ask "$title" "$desc"
  local rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  tool_run "$id" "$@" || echo "这一步没有成功（退出码 $?），看上面说明；向导继续下一步，你也可以 q 结束。"
  return 0
}

wizard_new_machine() {
  echo "== 向导：新机验收（脚本合集向导）=="
  echo "顺序：本机状态 → IP 信誉 → 三网回程 → 端口暴露。每步单独确认，可跳过；"
  echo "只读检查优先，查 IP/线路会联网并在运行前再确认。验收结果只作参考，不等于安全保证。"
  local rc
  wizard_step_tool "1/4 本机状态（只读）" "看系统、内存、磁盘、失败服务，先确认机器本身正常。" overview; rc=$?
  [ "$rc" -eq 2 ] && return 0
  wizard_step_tool "2/4 IP 信誉（联网查询）" "查出口 IP 信誉与地区判断；本机 IP 会发给外部数据源，报告在原生菜单里选。" ipquality; rc=$?
  [ "$rc" -eq 2 ] && return 0
  wizard_step_tool "3/4 三网回程" "官方原生流程，测速与报告以当场询问为准；需 root 下载临时环境，运行前会再确认。" tcpquality; rc=$?
  [ "$rc" -eq 2 ] && return 0
  wizard_step_tool "4/4 端口暴露（只读）" "看本机监听与未知端口；本机监听不等于公网放行，云安全组另算。" listeners; rc=$?
  [ "$rc" -eq 2 ] && return 0
  echo ""
  echo "新机验收向导走完。下一步建议：没配好的选首页 1 VPS 新机一条龙优化；要装面板去脚本合集常用 1（3x-ui）。"
  return 0
}

wizard_network() {
  echo "== 向导：网络排查（脚本合集向导）=="
  echo "顺序：三网回程 → MTR 持续探测 → 端口监听。先测再改，单次结果不能代表全天线路。"
  local rc
  wizard_step_tool "1/3 三网回程（仅查线路）" "看电信/联通/移动回程是否绕路；默认不测速、不上传，需 root，运行前再确认。" tcpquality; rc=$?
  [ "$rc" -eq 2 ] && return 0
  wizard_step_tool "2/3 MTR 持续探测" "对指定目标看持续延迟与丢包，执行时会问目标地址，Ctrl-C 停；缺包会先确认安装。" mtr; rc=$?
  [ "$rc" -eq 2 ] && return 0
  wizard_step_tool "3/3 端口监听（只读）" "确认服务在不在监听、监听在哪个地址；外部可达要从你电脑实际连接验证。" listeners; rc=$?
  [ "$rc" -eq 2 ] && return 0
  echo ""
  echo "网络排查向导走完。线路问题多时段复测再下结论；本机参数别乱改，有明确瓶颈再考虑调优。"
  return 0
}

wizard_xui_postinstall() {
  echo "== 向导：3x-ui 安装后检查（脚本合集向导）=="
  echo "顺序：运行状态 → 端口分开看 → 安全检查 → 备份提醒。全程只读优先，备份单独确认。"
  if ! tool_xui_installed; then
    echo "本机未检测到 3x-ui，先去脚本合集常用 1（3x-ui）安装，装完再回来跑这个向导。没有执行任何检查。"
    return 2
  fi
  local rc
  wizard_ask "1/4 运行状态（只读）" "看面板/Xray 进程、服务状态、数据库与日志摘要。"; rc=$?
  if [ "$rc" -eq 0 ]; then tool_xui_status; elif [ "$rc" -eq 2 ]; then return 0; fi
  wizard_ask "2/4 端口检查（只读）" "面板端口与业务端口分开看，确认管理入口暴露范围。"; rc=$?
  if [ "$rc" -eq 0 ]; then tool_xui_ports; elif [ "$rc" -eq 2 ]; then return 0; fi
  wizard_ask "3/4 安全检查（只读）" "看版本、面板入口暴露、数据库权限；2FA 与密码强度确认不了会明说，请登录面板核对。"; rc=$?
  if [ "$rc" -eq 0 ]; then tool_xui_security; elif [ "$rc" -eq 2 ]; then return 0; fi
  wizard_ask "4/4 备份提醒" "刚装好/刚改完配置先备份：数据库+配置+证书到状态目录并校验清单。备份含敏感信息，只存本机。"; rc=$?
  if [ "$rc" -eq 0 ]; then
    tool_xui_backup || echo "备份没有完成（退出码 $?），看上面说明；也可以进 xui 管理中心菜单 6 重试。"
  elif [ "$rc" -eq 2 ]; then return 0; fi
  echo ""
  echo "3x-ui 安装后检查走完。记住：强密码+2FA、面板路径随机、备份另拷一份到异地（注意敏感）。"
  return 0
}

tool_wizard() {
  case "${1:-}" in
    new|new-machine|25) wizard_new_machine ;;
    network|26) wizard_network ;;
    xui|xui-check|27) wizard_xui_postinstall ;;
    *) echo "用法：vpsdazi wizard new|network|xui（新机验收/网络排查/3x-ui 安装后检查）" >&2; return 2 ;;
  esac
}

# ---------- 主分发 ----------

# 跑完停住等回车：结果看清再返回菜单。仅交互终端；菜单层已 ui_pause
# 的路径（工具箱常用/分类）不重复停；VPSDAZI_NO_PAUSE=1 可关。
tool_pause_after_run() {
  [ "${VPSDAZI_NO_PAUSE:-}" = "1" ] && return 0
  tool_is_tty || return 0
  local fn
  for fn in "${FUNCNAME[@]+"${FUNCNAME[@]}"}"; do
    case "$fn" in menu_toolbox|menu_toolbox_cat|_run_oneclick_locked) return 0 ;; esac
  done
  printf '按回车返回…'
  if [ -r /dev/tty ]; then
    IFS= read -r _tool_pause_dummy </dev/tty || true
  else
    IFS= read -r _tool_pause_dummy || true
  fi
  echo ""
}

tool_run() {
  case "${1:-}" in
    # 只读工具不阻断、不取锁
    overview|firewall-check|listeners|failed-services|apt-diagnose|dns-cert|backup-local|nat-ipv6)
      _tool_run_inner "$@" ;;
    ssh-key)
      # ssh-key 只加公钥、是恢复助力，保留免安全网 gate（阻断会
      # 妨碍自救）；但它写 authorized_keys，必须恢复 mutation
      # 锁与并发写事务互斥，不能与只读工具一起裸跑。
      if declare -F state_mutation_lock >/dev/null 2>&1 \
         && [ -z "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ]; then
        local _owned=0 _rc
        state_mutation_lock || return 1
        _owned=1
        _tool_run_inner "$@"; _rc=$?
        [ "$_owned" -eq 0 ] || state_mutation_unlock
        return "$_rc"
      fi
      _tool_run_inner "$@" ;;
    *)
      if declare -F state_mutation_lock >/dev/null 2>&1; then
        local _owned=0 _rc
        if [ -z "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ]; then
          state_mutation_lock || return 1
          _owned=1
          # 安全网待恢复阻断写入类工具叠加（只读阻断版，不在此取消）；
          # 锁已持有=一条龙内层调用，入口已 gate，不重复查。
          if declare -F _exec_safety_net_gate >/dev/null 2>&1 \
             && ! _exec_safety_net_gate block; then
            state_mutation_unlock
            return 2
          fi
        fi
        _tool_run_inner "$@"; _rc=$?
        [ "$_owned" -eq 0 ] || state_mutation_unlock
        return "$_rc"
      fi
      _tool_run_inner "$@" ;;
  esac
}
_tool_run_inner() {
  TOOL_RAN_UPSTREAM=0
  tool_run_dispatch "$@"
  local rc=$?
  # 真正跑过的工具记入最近使用（拒绝/取消 rc=2 且上游没跑不记）；
  # 记录失败不影响工具本身结果。
  if { [ "$rc" -ne 2 ] || [ "${TOOL_RAN_UPSTREAM:-0}" -eq 1 ]; } && [ -n "${1:-}" ] \
     && declare -F state_record_recent >/dev/null 2>&1; then
    state_record_recent "$1" >/dev/null 2>&1 || true
  fi
  # 真正执行过（成功/失败，含上游自己退出 2）停住等回车，不闪退；
  # 不做无意义总结，退出码与判读已在执行层打印。拒绝/取消不停。
  if { [ "$rc" -ne 2 ] || [ "${TOOL_RAN_UPSTREAM:-0}" -eq 1 ]; } && [ -n "${1:-}" ]; then
    tool_pause_after_run
  fi
  return "$rc"
}


# Entry checksum is not a review of dynamic root execution. Keep stable IDs but
# do not execute those entries until a release maintainer closes the audit gate.
# Existing x-ui native command is a locally installed application, not a download.
# 一致性门禁：catalog 状态合法；external 非 disabled 必须有 lock
# 条目（docker 官方 apt 源标记例外）；disabled/未知拒绝；
# internal 不冒充 external。不封禁任何已开放工具。
tool_release_gate() { # id
  local line status kind
  line=$(tool_catalog_line "$1" 2>/dev/null)
  [ -n "$line" ] || return 1
  status=$(cut -f16 <<< "$line"); kind=$(cut -f15 <<< "$line")
  case "$status" in enabled|reviewed|restricted) ;; *) return 1 ;; esac
  case "$kind" in
    internal) return 0 ;;
    external)
      if [ -n "$(tool_lock_field "$1" repo 2>/dev/null)" ]; then return 0; fi
      # docker 官方 apt 源：catalog 标记官方源、无 lock 条目为例外
      case "$1" in docker) return 0 ;; esac
      return 1 ;;
    *) return 1 ;;
  esac
}
tool_front_available() {
  local line status
  line=$(tool_catalog_line "$1")
  status=$(cut -f16 <<< "$line")
  case "$status" in enabled|reviewed|restricted) ;; *) return 1 ;; esac
  tool_release_gate "$1"
}

tool_run_dispatch() {
  local id="${1:-}"
  if [ -z "$id" ]; then
    echo "用法：tool_run <工具ID>" >&2
    return 2
  fi
  shift
  local line
  line=$(tool_catalog_line "$id")
  if [ -z "$line" ]; then
    echo "没找到工具：$id" >&2
    return 2
  fi
  local f_id f_cat f_name f_up f_grade f_cost f_desc f_cannot f_kw f_benefit \
        f_down f_suit f_notsuit f_effects f_type f_status f_risk f_reviewed \
        f_priority f_sort_basis f_stars_at f_community_at
  IFS="$(printf '\t')" read -r f_id f_cat f_name f_up f_grade f_cost f_desc \
    f_cannot f_kw f_benefit f_down f_suit f_notsuit f_effects f_type \
    f_status f_risk f_reviewed f_priority f_sort_basis f_stars_at f_community_at <<EOF
$line
EOF
  # 用不到的字段也要引用一次，避免 set -u 与 shellcheck 误报
  : "$f_id" "$f_cat" "$f_up" "$f_grade" "$f_cost" "$f_desc" "$f_cannot" \
    "$f_kw" "$f_benefit" "$f_down" "$f_suit" "$f_notsuit" "$f_effects" "$f_risk" "$f_reviewed" \
    "$f_priority" "$f_sort_basis" "$f_stars_at" "$f_community_at"

  case "$f_status" in
    reference)
      tool_print_card "$line"
      echo "$f_name：未审候选，尚未开放执行。现在只看说明，不要照着来源链接手动乱跑未审核脚本。"
      return 2
      ;;
    reviewed-closed)
      tool_print_card "$line"
      echo "$f_name：已审核但决定不开放执行（原因见说明卡）。不要照着来源链接手动运行。"
      return 2
      ;;
    disabled)
      tool_print_card "$line"
      echo "$f_name：高风险隔离，不提供执行。这类操作可能清盘、开不了机或失联，搭子不开放入口。"
      return 2
      ;;
    reviewed|restricted)
  if ! tool_release_gate "$id"; then
    echo "$f_name：官方入口未登记；本版不自动运行。" >&2
    return 2
  fi
      if [ "$f_type" != "external" ]; then
        echo "$id 状态异常（$f_status 但类型不是 external），已拒绝执行。" >&2
        return 2
      fi
      # 无交互终端先拒绝：外部工具都要确认，拒绝理由以终端为准，
      # 不让 root/资源检查抢先给出与终端无关的理由（CI 非 root 实证）。
      if [ "$id" != "xui" ] && [ "$id" != "sui" ] && ! tool_is_tty; then
        echo "$id 需要交互终端确认后才能运行（会下载后续内容，运行前单独确认）；当前不是交互终端，已拒绝执行。" >&2
        return 2
      fi
      tool_capability_check "$id" "$@" || return 2
      # external 写系统工具同样过 write_gate（tty/root/系统识别；
      # Debian/Ubuntu 全版本放行，衍生提示继续，不拒版本）
      case "$id" in
        tcpfit|warp|docker|acme|caddy|nezha|ddns|restic|rclone)
          tool_write_gate || return 2 ;;
      esac
      if [ "$id" = "xui" ]; then
        tool_xui_center "$@"
        return $?
      fi
      if [ "$id" = "sui" ]; then
        tool_sui_center "$@"
        return $?
      fi
      case "$id" in
        docker|acme)
          if [ "$#" -gt 0 ]; then echo "$id 不接受额外参数，进菜单后按提示操作。" >&2; return 2; fi ;;
      esac
      if [ "$id" = "acme" ]; then
        tool_acme "$@"
        return $?
      fi
      case "$id" in
        nexttrace|speedtest) tool_run_binary "$id" "$@" ;;
        caddy|nezha|ddns|restic|rclone|ecs) tool_run_archive "$id" "$@" ;;
        docker) tool_docker "$@" ;;
        *) tool_run_external "$id" "$@" ;;
      esac
      return $?
      ;;
    enabled)
  if ! tool_release_gate "$id"; then
    echo "$f_name：官方入口未登记；本版不自动运行。" >&2
    return 2
  fi
      if [ "$f_type" != "internal" ]; then
        echo "$id 状态异常（enabled 但类型不是 internal），已拒绝执行。" >&2
        return 2
      fi
      tool_capability_check "$id" "$@" || return 2
      case "$id" in
        overview|listeners|firewall-check|nat-ipv6)
          # 只读检查不先装包：先用已有信息显示（见下方执行），缺 ss 时
          # 在结果后问是否补装 iproute2 看完整信息，用户同意才装。
          : ;;
      esac
      case "$id" in
        apt-base|timezone-sync|journal-limit|swap-zram|bbr|ssh-key|fail2ban)
          tool_write_gate || return 2
          ;;&
        apt-base)
          tool_require_fn step_apt_base "更新与基础包" || return 1
          # 单独入口只补极简五件，不沿用一条龙里选过的全能包模式
          _EXEC_PKG_MODE="lean"
          step_apt_base; return $? ;;
        timezone-sync)
          tool_require_fn step_timezone "时区与时间同步" || return 1
          step_timezone; return $? ;;
        journal-limit)
          tool_require_fn step_journal "日志大小限制" || return 1
          step_journal; return $? ;;
        swap-zram)
          tool_require_fn step_swap "Swap / ZRAM" || return 1
          step_swap; return $? ;;
        bbr)
          tool_require_fn step_bbr "BBR" || return 1
          step_bbr; return $? ;;
        ssh-key)
          tool_require_fn step_ssh_pubkey "SSH 公钥登录" || return 1
          step_ssh_pubkey; return $? ;;
        fail2ban)
          tool_require_fn step_fail2ban "Fail2ban 防护" || return 1
          # 工具箱里明确选了 Fail2ban = 明确要求安装/重新核对：
          # 传 confirmed，密码已关时也真复核 jail 覆盖与参数，
          # 不走一条龙自动步的"已关密码就跳过"分支（真机实证）。
          _EXEC_STEP_CONFIRMED="yes"
          step_fail2ban; local _f2b_rc=$?
          _EXEC_STEP_CONFIRMED=""
          return "$_f2b_rc" ;;
        overview) tool_readonly_overview; tool_readonly_offer_ss "$id"; return 0 ;;
        firewall-check) tool_readonly_firewall; tool_readonly_offer_ss "$id"; return 0 ;;
        listeners) tool_readonly_listeners; tool_readonly_offer_ss "$id"; return 0 ;;
        failed-services) tool_readonly_failed; return $? ;;
        apt-diagnose) tool_readonly_apt_diagnose; return $? ;;
        dns-cert) tool_readonly_dns_cert "${1:-}"; return $? ;;
        backup-local) tool_backup_list; return $? ;;
        nat-ipv6) tool_readonly_nat_ipv6; tool_readonly_offer_ss "$id"; return 0 ;;
        htop|ncdu|mtr|iperf3|rsync|vnstat)
          tool_run_pkg_tool "$id" "$@"; return $? ;;
        *)
          echo "$id 标为 enabled 但没有对应执行器，已拒绝执行（目录与代码不一致，请反馈）。" >&2
          return 2
          ;;
      esac
      ;;
    *)
      echo "$id 的执行状态无法识别（$f_status），已拒绝执行。" >&2
      return 2
      ;;
  esac
}

# ---------- 首次使用 / 术语 / 自更新检查 / 自身日志封顶（5.2.0）----------
# 这组函数只写搭子自己的状态目录（标记/缓存/日志），不改系统配置。
# 状态目录口径与 state.sh 一致：优先用 state.sh 的函数，单独 source
# 本文件（测试）时按同一约定推导，不另 invent 一套路径。
tool_state_dir_resolve() {
  if declare -F state_dir >/dev/null 2>&1; then state_dir; return 0; fi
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
tool_state_ensure() { # 成功 echo 状态目录；软链接/建不了返回 1
  local _dir
  if declare -F state_ensure_dir >/dev/null 2>&1; then state_ensure_dir; return $?; fi
  _dir=$(tool_state_dir_resolve)
  [ ! -L "$_dir" ] || return 1
  mkdir -p "$_dir" 2>/dev/null || return 1
  chmod 700 "$_dir" 2>/dev/null || return 1
  echo "$_dir"
}
# 状态目录里写一个小文件（原子替换、600、拒绝软链接目标）
tool_state_write_file() { # <文件名> <内容>
  local _name="$1" _dir _tmp
  case "$_name" in ''|*/*|.*) return 2 ;; esac
  _dir=$(tool_state_ensure) || return 1
  [ ! -L "$_dir/$_name" ] || return 1
  _tmp=$(mktemp "$_dir/.tool-state.XXXXXX") || return 1
  if ! printf '%s\n' "$2" > "$_tmp"; then rm -f "$_tmp"; return 1; fi
  chmod 600 "$_tmp" 2>/dev/null
  if ! mv "$_tmp" "$_dir/$_name"; then rm -f "$_tmp"; return 1; fi
  return 0
}

# 首次打开三句话：只显示一次。已有使用记录的老用户（升级上来）
# 直接记为已看过，不重复打扰。标记写失败不阻塞首页。
tool_first_use_intro() {
  local _dir
  _dir=$(tool_state_ensure) || return 0
  [ -f "$_dir/welcome-seen.txt" ] && return 0
  if [ -s "$_dir/history.log" ] || [ -s "$_dir/managed.tsv" ] \
     || { [ -d "$_dir/backups" ] && [ -n "$(ls -A "$_dir/backups" 2>/dev/null)" ]; }; then
    tool_state_write_file welcome-seen.txt "seen existing-user" || true
    return 0
  fi
  echo ""
  # 长句按终端宽度折行（ui.sh 已加载时），窄屏不溢出；独立
  # source 本文件时退回整行，语义不变。
  if declare -F ui_dim >/dev/null 2>&1; then
    ui_dim "检测到你是首次运行 VPS搭子，使用前请先了解以下三点：" 2
    ui_dim "VPS搭子帮你把 VPS 配好、用好、管好，改动前先确认，改动后再验证。" 2
    ui_dim "一条龙优化的默认推荐项均为相对安全、稳妥的常用方案，直接回车即可选用。" 2
    ui_dim "不懂的配置可先跳过，了解后再设置；已符合要求的配置，选择「保持现状」即可。" 2
  else
    echo "  检测到你是首次运行 VPS搭子，使用前请先了解以下三点："
    echo "  VPS搭子帮你把 VPS 配好、用好、管好，改动前先确认，改动后再验证。"
    echo "  一条龙优化的默认推荐项均为相对安全、稳妥的常用方案，直接回车即可选用。"
    echo "  不懂的配置可先跳过，了解后再设置；已符合要求的配置，选择「保持现状」即可。"
  fi
  tool_state_write_file welcome-seen.txt "seen $(date '+%Y-%m-%d' 2>/dev/null)" || true
  return 0
}

# 术语第一次出现时解释一句，之后不再刷屏（每词只解释一次，
# 记录在状态目录 terms-seen.txt）。已解释过返回 1 且不打印。
tool_term_explain_once() { # <术语 token，见 detect_term_explain>
  local _term="${1:-}" _dir _line
  declare -F detect_term_explain >/dev/null 2>&1 || return 1
  _line=$(detect_term_explain "$_term") || return 1
  _dir=$(tool_state_ensure) || { echo "  $_line"; return 0; }
  if [ -f "$_dir/terms-seen.txt" ] && grep -qx "$_term" "$_dir/terms-seen.txt" 2>/dev/null; then
    return 1
  fi
  echo "  $_line"
  if [ ! -L "$_dir/terms-seen.txt" ]; then
    printf '%s\n' "$_term" >> "$_dir/terms-seen.txt" 2>/dev/null || true
    chmod 600 "$_dir/terms-seen.txt" 2>/dev/null || true
  fi
  return 0
}

# 版本比较：$1 是否比 $2 新（只认 x.y.z 数字段，非法返回 1）
tool_version_newer() {
  case "$1" in *[!0-9.]*|'') return 1 ;; esac
  case "$2" in *[!0-9.]*|'') return 1 ;; esac
  awk -v a="$1" -v b="$2" 'BEGIN{
    na=split(a,x,"."); nb=split(b,y,"."); n=(na>nb?na:nb)
    for(i=1;i<=n;i++){ xi=(i<=na?x[i]+0:0); yi=(i<=nb?y[i]+0:0)
      if(xi>yi) exit 0; if(xi<yi) exit 1 }
    exit 1 }'
}

# 自更新检查：打开首页时静默查一次新版，有新版只提示一行，
# 不自动更新、不收集信息（只发一个普通 HTTPS 请求读发行入口的
# 版本号，不带机器信息）。每天最多联网一次：结果记在状态目录
# update-check.txt，当天再打开只读缓存。失败静默、不阻塞首页
# （连接超时 2 秒、总超时 3 秒）。关掉它：VPSDAZI_NO_UPDATE_CHECK=1。
# 测试模式不真联网：用 VPSDAZI_UPDATE_FIXTURE_FILE 指向假
# install.sh 文本，或 VPSDAZI_UPDATE_FIXTURE_FAIL=1 模拟失败。
tool_self_update_notice() {
  [ "${VPSDAZI_NO_UPDATE_CHECK:-}" = "1" ] && return 0
  local _cur="${VPSDAZI_VERSION:-}"
  case "$_cur" in *[!0-9.]*|'') return 0 ;; esac
  local _dir _today _cache_date="" _latest=""
  _dir=$(tool_state_ensure) || return 0
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_TEST_TODAY:-}" ]; then
    _today="$VPSDAZI_TEST_TODAY"
  else
    _today=$(date '+%Y-%m-%d' 2>/dev/null) || return 0
  fi
  if [ -f "$_dir/update-check.txt" ] && [ ! -L "$_dir/update-check.txt" ]; then
    _cache_date=$(sed -n 's/^date=//p' "$_dir/update-check.txt" 2>/dev/null | head -n1)
    _latest=$(sed -n 's/^latest=//p' "$_dir/update-check.txt" 2>/dev/null | head -n1)
  fi
  if [ "$_cache_date" != "$_today" ]; then
    _latest=""
    local _body=""
    if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
      if [ "${VPSDAZI_UPDATE_FIXTURE_FAIL:-}" = "1" ]; then
        _body=""
      elif [ -n "${VPSDAZI_UPDATE_FIXTURE_FILE:-}" ] && [ -f "$VPSDAZI_UPDATE_FIXTURE_FILE" ]; then
        _body=$(cat "$VPSDAZI_UPDATE_FIXTURE_FILE" 2>/dev/null)
      else
        return 0
      fi
    elif command -v curl >/dev/null 2>&1; then
      _body=$(curl -fsS --connect-timeout 2 --max-time 3 \
        https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh 2>/dev/null) || _body=""
    fi
    _latest=$(printf '%s\n' "$_body" \
      | sed -n 's/^VPSDAZI_RELEASE_VERSION="\([0-9][0-9.]*\)".*/\1/p' | head -n1)
    case "$_latest" in *[!0-9.]*|'') _latest="" ;; esac
    tool_state_write_file update-check.txt "date=$_today
latest=$_latest" || true
  fi
  if [ -n "$_latest" ] && tool_version_newer "$_latest" "$_cur"; then
    if declare -F ui_dim >/dev/null 2>&1; then
      ui_dim "提示：联网查版本发现新版 v$_latest（当前 v$_cur），不会自动更新；想更新就退出后重跑一行安装：bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)" 2
    else
      echo "  提示：联网查版本发现新版 v$_latest（当前 v$_cur），不会自动更新；想更新就退出后重跑一行安装：bash <(curl -fsSL https://raw.githubusercontent.com/johnnyliat/vpsdazi/main/install.sh)"
    fi
  fi
  return 0
}

# 搭子自身日志封顶：history/managed 与 logs/ 下的 apt 等日志
# 超过上限只保留最近一段（按行对齐，不留半行），logs/ 里文件
# 超过 20 个删最旧的。只动状态目录内的普通文件：软链接不碰、
# backups/ 配置备份不碰、用户自己的文件不碰。静默执行，
# 任一步失败跳过该文件、不阻塞首页。
tool_state_log_trim_one() { # <文件> <上限字节> <保留字节>
  local _f="$1" _cap="$2" _keep="$3" _size _tmp
  [ -f "$_f" ] && [ ! -L "$_f" ] || return 0
  _size=$(stat -c %s "$_f" 2>/dev/null) || return 0
  case "$_size" in ''|*[!0-9]*) return 0 ;; esac
  [ "$_size" -gt "$_cap" ] || return 0
  _tmp=$(mktemp "$(dirname "$_f")/.trim.XXXXXX") || return 0
  if ! tail -c "$_keep" "$_f" > "$_tmp" 2>/dev/null; then rm -f "$_tmp"; return 0; fi
  # 去掉被截断的第一行残片；整文件只有一行时保留原样尾部
  if [ "$(wc -l < "$_tmp" 2>/dev/null || echo 0)" -gt 1 ]; then
    tail -n +2 "$_tmp" > "$_tmp.lines" 2>/dev/null && mv "$_tmp.lines" "$_tmp"
  fi
  chmod 600 "$_tmp" 2>/dev/null
  mv "$_tmp" "$_f" 2>/dev/null || rm -f "$_tmp"
  return 0
}
tool_state_logs_trim() {
  local _dir _cap_hist=2097152 _keep_hist=1048576
  local _cap_managed=4194304 _keep_managed=2097152
  local _cap_log=1048576 _keep_log=524288
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_TEST_LOG_CAP_BYTES:-}" ]; then
    case "$VPSDAZI_TEST_LOG_CAP_BYTES" in
      *[!0-9]*|'') ;;
      *) _cap_hist=$VPSDAZI_TEST_LOG_CAP_BYTES; _keep_hist=$((_cap_hist / 2))
         _cap_managed=$_cap_hist; _keep_managed=$_keep_hist
         _cap_log=$_cap_hist; _keep_log=$_keep_hist ;;
    esac
  fi
  _dir=$(tool_state_ensure) || return 1
  # 生产状态目录形状不对就不动（测试目录由测试自己负责）
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ]; then
    case "$_dir" in */vpsdazi) ;; *) return 1 ;; esac
  fi
  tool_state_log_trim_one "$_dir/history.log" "$_cap_hist" "$_keep_hist"
  tool_state_log_trim_one "$_dir/managed.tsv" "$_cap_managed" "$_keep_managed"
  if [ -d "$_dir/logs" ] && [ ! -L "$_dir/logs" ]; then
    local _f _count=0 _mtime
    for _f in "$_dir/logs"/*; do
      [ -f "$_f" ] && [ ! -L "$_f" ] || continue
      tool_state_log_trim_one "$_f" "$_cap_log" "$_keep_log"
      _count=$((_count + 1))
    done
    if [ "$_count" -gt 20 ]; then
      # 按修改时间从旧到新删多出的，只删 logs/ 里的普通文件
      for _f in "$_dir/logs"/*; do
        [ -f "$_f" ] && [ ! -L "$_f" ] || continue
        _mtime=$(stat -c %Y "$_f" 2>/dev/null) || continue
        printf '%s\t%s\n' "$_mtime" "$_f"
      done | sort -n | head -n "$((_count - 20))" | cut -f2- | while IFS= read -r _f; do
        case "$_f" in "$_dir/logs"/*) [ ! -L "$_f" ] && rm -f "$_f" ;; esac
      done
    fi
  fi
  return 0
}
