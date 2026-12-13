# shellcheck shell=bash
# 工具箱执行层：按 catalog/tools.tsv 的 type/execution_status 分发。
# - internal+enabled：调用 exec.sh 的 step_*，或本文件自带的只读简版输出。
# 工具状态五分（界面文案见 ui.sh status_zh，目录 execution_status）：
# - internal+enabled：搭子内置能力（自己的单项/只读检查/发行版包工具）。
# - external+reviewed：完整审核可执行，锁定 commit/资产 + sha256，
#   下载校验、用户确认后才运行；校验不符绝不执行。
# - external+restricted：入口锁定但二次下载动态代码未完整审核
#   （NodeQuality/NetQuality/HardwareQuality/WARP/流媒体解锁），
#   受限参数+单独危险确认；二次下载如实标注，不称完整审核。
# - reviewed-closed：已审核但决定不开放执行。
# - reference：未审候选，只看说明，返回 2。disabled：高风险隔离，返回 2。
# step_* / confirm_* 由 exec.sh 提供，本文件只调用不实现；
# history_append / state_dir 由 state.sh 提供，存在才调用。
# set -u 安全：所有可能未绑定的变量都用 ${VAR:-} 形式。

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

# iperf3 守护：tcpfit 会装 iperf3，apt 可能询问/启用守护服务，5201 无鉴权
# 谁都能连上刷流量。tcpfit 前记录原状态，跑后只停本次新启的服务，
# 用户原有在跑/已启用的不动。测试模式用 fixture 注入状态并记录动作。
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
TOOL_IPERF3_GUARD_ACTIVE=""
tool_iperf3_guard_begin() {
  [ -n "$TOOL_IPERF3_GUARD_ACTIVE" ] && return 0
  TOOL_IPERF3_GUARD_ACTIVE=yes
  TOOL_IPERF3_BEFORE_ENABLED=$(tool_iperf3_state enabled)
  TOOL_IPERF3_BEFORE_ACTIVE=$(tool_iperf3_state active)
  # shellcheck disable=SC2034 # 记录原监听状态供结果说明/断言
  TOOL_IPERF3_BEFORE_LISTEN=$(tool_iperf3_state listen)
  # 预设 debconf 不启守护 + 非交互，tcpfit 装 iperf3 时不弹问、不自启
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    echo "隔离测试：预设 debconf iperf3/start_daemon=false"
  elif command -v debconf-set-selections >/dev/null 2>&1; then
    echo "iperf3 iperf3/start_daemon boolean false" | debconf-set-selections 2>/dev/null || true
  fi
  export DEBIAN_FRONTEND=noninteractive
}
# 跑后收尾：输出一句结果说明；只停本次新启（原未启用/未运行、现已启用/运行或 5201 新监听）
tool_iperf3_guard_end() {
  [ -n "$TOOL_IPERF3_GUARD_ACTIVE" ] || return 0
  TOOL_IPERF3_GUARD_ACTIVE=""
  local now_e now_a now_l
  now_e=$(tool_iperf3_state enabled); now_a=$(tool_iperf3_state active); now_l=$(tool_iperf3_state listen)
  if [ "$TOOL_IPERF3_BEFORE_ACTIVE" = yes ] || [ "$TOOL_IPERF3_BEFORE_ENABLED" = yes ]; then
    echo "iperf3：运行前已存在（enabled=$TOOL_IPERF3_BEFORE_ENABLED active=$TOOL_IPERF3_BEFORE_ACTIVE），是你原有的服务，没有动它。5201 无鉴权，不用时建议 systemctl disable --now iperf3 关闭。"
    return 0
  fi
  if [ "$now_e" = yes ] || [ "$now_a" = yes ] || [ "$now_l" = yes ]; then
    if [ "${VPSDAZI_TEST_MODE:-}" = 1 ]; then
      VPSDAZI_TEST_IPERF3_ENABLED=no; VPSDAZI_TEST_IPERF3_ACTIVE=no; VPSDAZI_TEST_IPERF3_LISTEN=no
      export VPSDAZI_TEST_IPERF3_ENABLED VPSDAZI_TEST_IPERF3_ACTIVE VPSDAZI_TEST_IPERF3_LISTEN
      echo "iperf3：本次新启的守护服务已 stop+disable，5201 已验证关闭（防无鉴权刷流量）。"
      tool_history iperf3-guard "stop+disable 本次新启 iperf3，5201 已关闭"
      return 0
    fi
    systemctl disable --now iperf3 >/dev/null 2>&1 || true
    if [ "$(tool_iperf3_state listen)" = yes ] || [ "$(tool_iperf3_state active)" = yes ] || [ "$(tool_iperf3_state enabled)" = yes ]; then
      echo "警告：iperf3 本次新启后自动关闭未完全成功，5201 仍在监听（无鉴权，谁都能刷流量）。请手动执行 systemctl disable --now iperf3 后用 ss -nltp | grep 5201 复核。"
      tool_history iperf3-guard "关闭本次新启 iperf3 失败，5201 仍监听"
      return 1
    fi
    echo "iperf3：本次新启的守护服务已 stop+disable，5201 已验证关闭（防无鉴权刷流量）。"
    tool_history iperf3-guard "stop+disable 本次新启 iperf3，5201 已关闭"
    return 0
  fi
  if [ "$now_l" = unknown ] || [ "$now_e" = unknown ] || [ "$now_a" = unknown ]; then
    echo "iperf3：状态无法确认（enabled=$now_e active=$now_a listen=$now_l），不要当成 5201 未监听；手动 ss -nltp | grep 5201 复核。"
    return 1
  fi
  echo "iperf3：未发现新启的守护服务，5201 未监听（已验证），无需清理。"
  return 0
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
tool_run_tty() { # $@=命令；stdin 接 /dev/tty（可用时），返回其退出码
  TOOL_RAN_UPSTREAM=1
  # Ctrl-C 只停上游工具、不连搭子一起杀：父 shell 捕获 INT（子进程 exec
  # 时捕获型信号自动恢复默认，上游仍能被 Ctrl-C 停掉），跑完恢复。
  # 实测发现不加时上游被 Ctrl-C 后搭子也跟着 SIGINT 退出、回不了菜单。
  local rc prior_int terminal_state
  # TERM 缺失/unknown 时 htop/ncdu/mtr 直接报 Error opening terminal
  # （真机实证）；给个通用值，真终端的 TERM 不动。
  case "${TERM:-}" in ''|unknown|dumb) TERM=xterm-256color; export TERM ;; esac
  prior_int=$(trap -p INT)
  terminal_state=$(stty -g </dev/tty 2>/dev/null) || terminal_state=""
  trap ':' INT
  # 锁 fd 不传给上游子进程：上游孤儿进程继承 fd 会让 flock 永不释放
  # （真机 NetQuality 超时后 nexttrace 孤儿占锁实证），子 shell 里关掉再跑
  if [ -r /dev/tty ] && [ -w /dev/tty ]; then
    ( [ -z "${_MUTATION_LOCK_FD:-}" ] || eval "exec ${_MUTATION_LOCK_FD}>&-"; exec "$@" ) </dev/tty; rc=$?
  else
    ( [ -z "${_MUTATION_LOCK_FD:-}" ] || eval "exec ${_MUTATION_LOCK_FD}>&-"; exec "$@" ); rc=$?
  fi
  [ -z "$terminal_state" ] || stty "$terminal_state" </dev/tty 2>/dev/null || true
  if [ -n "$prior_int" ]; then eval "$prior_int"; else trap - INT; fi
  return "$rc"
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
      echo "center|x86_64,aarch64|256|1|low|running|已装不覆盖；升级/恢复前用管理中心菜单 6 备份并校验" ;;
    ipquality)
      echo "no|x86_64,aarch64|128|0|low|none|只查询不改系统；本机 IP 会发给外部数据源，隐私模式不生成报告链接" ;;
    tcpquality)
      echo "yes|x86_64,aarch64|256|1|low|running|临时 rootfs 用完清理，不改系统配置；测速模式耗流量单独确认" ;;
    nodequality)
      echo "yes|x86_64,aarch64|512|2|very-high|running|临时系统挂载测试，退出清理；报告上传后不可撤回，会下载后续内容" ;;
    tcpfit)
      echo "yes|x86_64,aarch64|256|0|high|business+running|改网络参数前脚本留记录，可用其菜单 rollback 回滚；业务高峰别调" ;;
    netquality)
      echo "yes|x86_64,aarch64|256|1|high|running|受限低数据隐私模式不改系统；二次数据浮动、计数关不掉，全量测速不开放" ;;
    hardwarequality)
      echo "yes|x86_64,aarch64|256|1|low|running|快速隐私模式不跑基准不改系统；标准/深度模式不开放" ;;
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
      echo "yes|x86_64,aarch64|512|2|very-high|running|综合测评耗时耗流量，已固定 -upload=false 不上传报告；Ctrl-C 停" ;;
    docker)
      echo "center|x86_64,aarch64|512|2|low|business+running|已装只看版本与容器；未装用官方 apt 源安装（需 root），发布端口可能绕过 UFW 常规规则，装完单独检查暴露" ;;
    caddy)
      echo "yes|x86_64,aarch64|128|0|low|business|反向代理与自动 HTTPS，正式运行占 80/443（绑低端口需 root）；Ctrl-C 停，配置错证书签不下来" ;;
    nezha)
      echo "yes|x86_64,aarch64|64|0|low|business|哪吒 Agent 上报到你自己的面板，先在面板添加服务器拿到配置；不要把 Agent 接到不认识的面板" ;;
    ddns)
      echo "yes|x86_64,aarch64|64|0|low|business|ddns-go Web 界面只绑 127.0.0.1:9876，Ctrl-C 停；域名商授权用最小权限，配错会影响解析" ;;
    restic)
      echo "yes|x86_64,aarch64|128|0|high|running|加密备份到异地，仓库密码丢失无法恢复；先小范围试备份并验证能恢复，再扩大范围" ;;
    rclone)
      echo "yes|x86_64,aarch64|128|0|high|running|云存储传输，sync 会删目标多余文件；先 --dry-run 预览，授权账号用最小权限" ;;
    acme)
      echo "no|any|64|0|low|business|锁定 acme.sh 申请 Let's Encrypt 证书并自动续期；DNS Token 用最小权限、保存在本机 600 配置，root 运行时证书装到 /etc/ssl" ;;
    *) echo "no|any|0|0|none|none|无法确认" ;;
  esac
}

tool_cap_uid() { id -u 2>/dev/null || echo 1000; }

# 同类进程是否在跑；测试可重定义本函数。
# 必须排除自己和祖先进程：`vpsdazi run rsync` 的命令行本身含 rsync，
# pgrep -f 会把自己误判成「已有同类在跑」而永远禁止（实测发现）。
# iperf3 服务端（-s）是测速对端、不是冲突，只认另一个客户端（-c）。
tool_cap_running() {
  local pat=""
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
  # tcpquality 测速模式流量升档
  if [ "$id" = "tcpquality" ] && [ "${1:-}" = "speedtest" ]; then traffic="high"; fi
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
        *) warnings="${warnings}架构 $arch 不在已测范围（$archs），未实测继续尝试，无锁定资产时会如实提示不拦其他工具；" ;;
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
      blockers="${blockers}系统盘已用 ${disk_pct}%，先清理或扩容再动；"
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
    echo "运行前风险提示（$id）：$warnings"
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
  printf '上面是已有信息。缺 ss 命令明细不全，要现在补装 iproute2 再看一次吗？[y 装 / 回车不装]：'
  IFS= read -r ans || return 0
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
  echo "SSH 监听端口：${D_SSH_PORTS:-unknown}（证据置信度：${D_SSH_PORTS_CONFIDENCE:-unknown}）"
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
    printf '输入要检查的域名（例如 example.com）：'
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

tool_run_pkg_tool() {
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
        printf '输入要持续探测的目标（域名或 IP）：'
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
        printf '输入对端 iperf3 服务端地址（对端要先跑 iperf3 -s，可写 IP:端口）：'
        IFS= read -r server || return 2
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
          -c) ;;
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
      echo "提醒：iperf3 测速会耗流量，测的是你和对端之间这一段。"
      ;;
    rsync)
      if [ "$#" -eq 0 ]; then
        # 数字交互向导：默认先预览、不删除目标文件
        if ! tool_is_tty; then
          echo "rsync 需要源和目标参数，例如：vpsdazi run rsync -av /源目录/ user@主机:/目标目录/"
          return 2
        fi
        echo "文件同步与迁移 · rsync（默认先预览，不删除目标文件）"
        echo "  1 本机目录备份（预览后确认同步）"
        echo "  2 预览同步差异（只看不动）"
        echo "  0 返回"
        local rchoice rsrc rdst
        printf '请选择 [0-2]：'
        IFS= read -r rchoice || return 2
        case "$rchoice" in
          1|2) ;;
          *) echo "已返回，没有运行 rsync。"; return 2 ;;
        esac
        printf '源目录（例如 /srv/data/）：'
        IFS= read -r rsrc || return 2
        printf '目标目录（例如 /backup/data/ 或 user@主机:/backup/data/）：'
        IFS= read -r rdst || return 2
        case "$rsrc" in ''|-*) echo "源目录不合法：$rsrc" >&2; return 2 ;; esac
        case "$rdst" in ''|-*) echo "目标目录不合法：$rdst" >&2; return 2 ;; esac
        echo "先预览差异（rsync -av -n，只看不动）："
        if ! tool_run_tty rsync -av --ignore-existing -n -- "$rsrc" "$rdst"; then
          echo "预览失败，没有同步。" >&2; return 1
        fi
        if [ "$rchoice" = "2" ]; then
          echo "预览完成，没有改动任何文件。"
          tool_history run "rsync preview exit=0"
          return 0
        fi
        tool_require_fn confirm_yes "rsync 同步" || return 1
        if ! confirm_yes "预览如上，确认同步吗？（只新增，不覆盖或删除目标文件）"; then
          echo "已取消，没有同步。"; return 2
        fi
        tool_run_tty rsync -av --ignore-existing -- "$rsrc" "$rdst"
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
          --delete|--delete-*|--remove-source-files|--remove-sent-files|--del|--force|--ignore-existing|--existing|--inplace|--append|--append-verify|--partial-dir|--partial-dir=*|--temp-dir|--temp-dir=*|--backup-dir|--backup-dir=*|--link-dest|--link-dest=*|--copy-dest|--copy-dest=*|--compare-dest|--compare-dest=*|--chmod|--chmod=*|--chown|--chown=*|--usermap|--usermap=*|--groupmap|--groupmap=*)
            tool_require_fn confirm_danger "rsync 删除同步" || return 1
            if ! confirm_danger "参数里有 $arg：目标端多余文件会被删除。确认已经用 -n 预览过并继续吗？"; then
              echo "已取消，没有运行 rsync。"
              return 2
            fi
            ;;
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
      [ "${VPSDAZI_TEST_MODE:-}" = "1" ] || chown vnstat:vnstat "$vnstat_dir" 2>/dev/null || true
      tool_systemctl restart vnstat >/dev/null 2>&1 || true
    fi
    if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] || { systemctl is-enabled vnstat >/dev/null 2>&1 && [ "$(systemctl is-active vnstat 2>/dev/null)" = "active" ]; }; then
      echo "vnstat 记账服务已启用并验证运行（is-active），流量从现在开始统计；刚装时历史数据为空属正常。"
    else
      echo "警告：vnstat 服务未验证运行（is-active=$(systemctl is-active vnstat 2>/dev/null || echo unknown)），不要当成已记账。排查：systemctl status vnstat；journalctl -u vnstat -n 50" >&2
    fi
  fi
  echo "运行：$id $*"
  tool_run_tty "$id" "$@"
  local rc=$?
  tool_history run "$id exit=$rc"
  return "$rc"
}

# ---------- 五工具锁定表 ----------
# 2026-12-12 取值：api.github.com/repos/<owner>/<repo>/commits/HEAD 拿 commit，
# contents/<path>?ref=<commit> 拿 base64 解码算 sha256，并与 raw 下载复核一致。
# 各工具官方入口与参数依据（读各自 README + 入口脚本确认）：
# - xui：README 官方 install.sh，可带版本参数；锁定传 v3.12.0（当时最新稳定版），
#   不传参会装运行时最新版，所以必须传。安装器自带发布包 sha256 校验。
# - ipquality：README 参数模式 ip.sh；-p 才是隐私模式（不生成在线报告链接），
#   -I 是交互菜单入口不是隐私。默认 -p；缺依赖时脚本会询问是否安装。
# - tcpquality：README 官方 runTcpQuality.sh；无测速参数即仅查线路，
#   --speedtest 才追加单线程测速。入口会二次下载 core/rootfs 脚本，
#   用其支持的 TCPQUALITY_RAW_BASE 把二次下载也钉到同一 commit；
#   --no-rank-upload 不上传报告（core 脚本帮助确认）。默认 rootfs 模式需 root。
# - nodequality：README 官方 NodeQuality.sh（run.NodeQuality.com 同源入口）；
#   入口脚本锁定，但二次下载动态代码未完整审核（BenchOS 与 Hardware/IP/Net），
#   结果上传 api.nodequality.com 生成在线报告，交互询问测哪几项，需 root 挂载。
# - tcpfit：README 官方 tcpfit.sh 无参进菜单；会自装到 /usr/local/bin/tcpfit
#   （按版本号回拉 v0.5.9 并校验版本一致），改网络参数，可 rollback；
#   默认设 TCPFIT_NO_TELEMETRY=1 关闭其匿名计数请求。
# - ipquality/netquality/hardwarequality：传 -y 让上游自动装依赖不询问
#   （ip.sh/net.sh/hardware.sh 官方参数），搭子另在运行前 apt 静默补齐。
# - warp：fscarmen/warp 官方源已迁 GitLab（GitHub 仓库已不存在），
#   menu.sh 无参进原生菜单；入口锁定校验，但菜单内二次下载浮动
#   （api.sh 注册、wireguard-go/wireproxy/resolvconf、warp_unlock 等
#   以 main/latest 为准），故 restricted+危险确认，不称完整审核。
# - unlock-media：lmc999/RegionRestrictionCheck check.sh 无参选区域；
#   入口锁定校验，但结尾执行浮动广告脚本（main/reference/AD/*）、
#   cookies/IATA 数据与运行计数二次下载未锁定，故 restricted+危险确认。
# 锁定元数据单一数据源：catalog/locks.tsv（id/kind/repo/commit_or_version/
# path_or_url/sha256/args/env/impact/arch）。CI 校验 reviewed/restricted
# 必有锁定行、有适配器、无「计划接入」字样。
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
tool_lock_binary() { # $1=id $2=arch -> url<TAB>sha256
  awk -F'\t' -v id="$1" -v a="$2" '!/^#/ && $1==id && $2=="binary" && $10==a{print $5"\t"$6; exit}' "$LOCKS_FILE" 2>/dev/null
}

# ---------- 依赖自动补齐 ----------
# 用户选了工具即视为同意装其依赖：缺什么 apt 静默装什么（-y -qq、
# noninteractive），不再弹确认、不卡在上游的 y/n 提问上。xykt 系另传
# -y（见 locks.tsv args）兜底。只装发行版包，不改其他系统配置。
tool_dep_spec() { # $1=id -> "命令:包名 ..."（命令缺失才装对应包）
  case "$1" in
    ipquality) echo "curl:curl jq:jq bc:bc nc:netcat-openbsd dig:bind9-dnsutils ip:iproute2" ;;
    unlock-media) echo "curl:curl uuidgen:uuid-runtime openssl:openssl grep:grep" ;;
    warp) echo "curl:curl wget:wget ping:iputils-ping ip:iproute2 systemctl:systemd" ;;
    netquality) echo "curl:curl jq:jq bc:bc convert:imagemagick mtr:mtr-tiny iperf3:iperf3 stun:stun-client free:procps" ;;
    hardwarequality) echo "curl:curl jq:jq bc:bc tar:tar dmidecode:dmidecode sensors:lm-sensors lspci:pciutils lscpu:util-linux smartctl:smartmontools" ;; # 快速模式不跑 fio，不装 fio
    tcpquality|nodequality) echo "curl:curl wget:wget tar:tar mount:util-linux umount:util-linux chroot:coreutils" ;;
    tcpfit) echo "curl:curl wget:wget ip:iproute2 tc:iproute2 ss:iproute2 flock:util-linux ping:iputils-ping" ;;
    xui) echo "curl:curl tar:tar openssl:openssl crontab:cron socat:socat" ;;
    nexttrace) echo "curl:curl openssl:openssl socat:socat" ;;
    acme) echo "curl:curl openssl:openssl socat:socat crontab:cron" ;;
    speedtest) echo "curl:curl tar:tar" ;;
    yabs) echo "curl:curl wget:wget tar:tar" ;;
    overview|listeners|firewall-check|nat-ipv6) echo "ss:iproute2 ip:iproute2" ;;
    caddy|ddns) echo "curl:curl tar:tar" ;;
    ecs|nezha|rclone) echo "curl:curl unzip:unzip" ;;
    restic) echo "curl:curl bunzip2:bzip2" ;;
    *) echo "" ;;
  esac
}

tool_dep_present() { command -v "$1" >/dev/null 2>&1; }

# apt 静默安装：$@=包名。root 直装；非 root 有 sudo 走 sudo（可能问
# sudo 密码，那是系统认证不是搭子确认）；两者都没有如实报错不假装。
tool_apt_install_silent() {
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
  preview=$(LC_ALL=C apt-get -s install --no-remove --no-install-recommends "$@" 2>&1)
  echo "依赖计划（只新装缺失、不升级已有包）："
  printf '%s\n' "$preview" | grep -E '^Inst ' | head -20 || true || { echo "$preview" >&2; return 1; }
  printf '%s\n' "$preview" >> "$log"
  # 用户选了工具即同意装其依赖：直接自动安装，不再弹 y 确认，
  # 避免回车取消后工具跑不起来。预览已写入日志，--no-remove 保证不删包。
  if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l $SUDO apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install --no-remove --no-install-recommends -y "$@" >>"$log" 2>&1; then
    tail -n 8 "$log" >&2; echo "依赖安装失败：$log" >&2; return 1
  fi
  echo '依赖安装完成。'
}
# 运行外部工具前补齐其依赖；装完仍缺则中止并说清缺什么，不进上游卡确认。
tool_ensure_deps() { # $1=id
  local spec pair cmd pkg missing_pkgs="" missing_cmds=""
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
  # 只认本机二进制 -v 的输出；拿不到就说无法确认，不拿锁定版本冒充。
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
  echo "版本：$(tool_xui_version)（搭子锁定审核的安装版本是 v3.12.0，不等于本机版本）"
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
  echo "本机版本：$(tool_xui_version)；搭子锁定审核版本：v3.12.0。"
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
  echo "  1 启动面板服务（面板和业务节点一起恢复）"
  echo "  2 停止面板服务（面板打不开，已连接的业务节点也会中断）"
  echo "  3 重启面板服务（面板和业务节点短暂中断，连接会断开重连）"
  echo "  0 返回"
  local choice action=""
  printf '请选择 [0-3]：'
  IFS= read -r choice || return 2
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

# 备份内部实现：$1=ask 时先确认。成功后 TOOL_XUI_LAST_BACKUP 为备份目录。
TOOL_XUI_LAST_BACKUP=""
tool_xui_backup_internal() {
  local ask="${1:-}"
  local db cfg etc_dir dest_dir stamp
  db=$(tool_sysroot_path /etc/x-ui/x-ui.db)
  cfg=$(tool_sysroot_path /usr/local/x-ui/bin/config.json)
  etc_dir=$(tool_sysroot_path /etc/x-ui)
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
  echo "面板运行中直接复制数据库可能拿到不一致的副本；有 sqlite3 时用其在线备份，没有时建议先停服再备。"
  if [ "$ask" = "ask" ]; then
    tool_require_fn confirm_yes "备份 3x-ui" || return 1
    confirm_yes "确认备份 3x-ui 吗？" || { echo "已取消，没有备份。"; return 2; }
  fi
  stamp=$(date +%Y%m%d%H%M%S)
  dest_dir="$(tool_xui_state_base)/backups/xui-$stamp"
  if [ -e "$dest_dir" ]; then
    dest_dir="$dest_dir-$$"
  fi
  mkdir -p "$dest_dir/etc-x-ui" || { echo "建备份目录失败：$dest_dir" >&2; return 1; }
  chmod 700 "$dest_dir" 2>/dev/null || true
  local copied=0 f base rel
  # 数据库一致性：sqlite3 在线备份；失败绝不复制运行中库冒充备份。
  # 无 sqlite3 时仅当服务已停止才复制；测试模式用复制（隔离假数据）。
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -z "${VPSDAZI_TEST_XUI_STATE:-}" ]; then
    cp "$db" "$dest_dir/etc-x-ui/x-ui.db" || { echo "数据库复制失败。" >&2; return 1; }
  elif command -v sqlite3 >/dev/null 2>&1 && [ "${VPSDAZI_TEST_NO_SQLITE3:-}" != "1" ]; then
    if sqlite3 "$db" ".backup '$dest_dir/etc-x-ui/x-ui.db'" 2>/dev/null \
       && [ -s "$dest_dir/etc-x-ui/x-ui.db" ] \
       && [ "$(sqlite3 "$dest_dir/etc-x-ui/x-ui.db" 'PRAGMA integrity_check;' 2>/dev/null | head -n 1)" = "ok" ]; then
      echo "数据库已用 sqlite3 在线备份并通过完整性检查。"
    else
      echo "sqlite3 在线备份或完整性检查失败，已中止备份，不复制运行中的数据库冒充一致备份。" >&2
      rm -rf "$dest_dir"
      return 1
    fi
  elif [ "$(tool_xui_service_state)" = "inactive" ]; then
    cp "$db" "$dest_dir/etc-x-ui/x-ui.db" || { echo "数据库复制失败。" >&2; return 1; }
    for _w in "$db-wal" "$db-shm"; do
      if [ -f "$_w" ]; then
        cp "$_w" "$dest_dir/etc-x-ui/$(basename "$_w")" || { echo "WAL/SHM 复制失败：$_w（备份不完整，已中止）" >&2; rm -rf "$dest_dir"; return 1; }
      fi
    done
    echo "无 sqlite3 且服务明确已停止（inactive），已复制数据库；内部完整性无法确认，恢复前需装 sqlite3 验证。"
  else
    echo "没有 sqlite3 且服务状态不是明确停止（当前：$(tool_xui_service_state)），无法确认数据库一致性，已中止备份。先装 sqlite3，或确认停服（inactive）后再备份。" >&2
    rm -rf "$dest_dir"
    return 1
  fi
  copied=$((copied + 1))
  if [ -f "$cfg" ]; then
    mkdir -p "$dest_dir/usr-local-x-ui-bin"
    if cp "$cfg" "$dest_dir/usr-local-x-ui-bin/config.json"; then
      copied=$((copied + 1))
    else
      echo "Xray 配置复制失败：$cfg（备份不完整）" >&2
      return 1
    fi
  else
    echo "没找到 Xray 配置 $cfg，本次只备数据库和证书（如有）；恢复时配置由面板按数据库重新生成，无法确认完全一致。"
  fi
  if [ -d "$etc_dir" ]; then
    for f in "$etc_dir"/*.pem "$etc_dir"/*.crt "$etc_dir"/*.key "$etc_dir"/*.cer; do
      [ -f "$f" ] || continue
      base=$(basename "$f")
      if cp "$f" "$dest_dir/etc-x-ui/$base"; then
        copied=$((copied + 1))
      else
        echo "证书/密钥复制失败：$f（备份不完整）" >&2
        return 1
      fi
    done
  fi
  {
    echo "created=$(date '+%Y-%m-%d %H:%M:%S')"
    echo "xui_version=$(tool_xui_version)"
    echo "locked_install_version=v3.12.0"
  } > "$dest_dir/backup-info.txt"
  # 清单校验和：恢复验证时逐文件核对
  : > "$dest_dir/manifest.sha256"
  local entry
  for entry in "$dest_dir/etc-x-ui"/* "$dest_dir/usr-local-x-ui-bin"/*; do
    [ -f "$entry" ] || continue
    rel=${entry#"$dest_dir"/}
    local _h; _h=$(tool_sha256_of "$entry")
    if [ -z "$_h" ]; then echo "无 sha256 校验工具（sha256sum/shasum 都没有），备份不生成空校验冒充，已中止。先装 coreutils 再备份。" >&2; rm -rf "$dest_dir"; return 1; fi
    printf '%s  %s\n' "$_h" "$rel" >> "$dest_dir/manifest.sha256"
  done
  chmod 600 "$dest_dir"/etc-x-ui/* "$dest_dir/backup-info.txt" "$dest_dir/manifest.sha256" 2>/dev/null || true
  if [ -d "$dest_dir/usr-local-x-ui-bin" ]; then
    chmod 600 "$dest_dir"/usr-local-x-ui-bin/* 2>/dev/null || true
  fi
  # 校验：清单里每个文件都存在且非空、校验和对得上
  local hash path actual
  while read -r hash path; do
    [ -n "${hash:-}" ] || continue
    if [ ! -s "$dest_dir/$path" ]; then
      echo "备份校验失败：$path 缺失或为空，备份不可靠：$dest_dir" >&2
      return 1
    fi
    actual=$(tool_sha256_of "$dest_dir/$path")
    if [ -n "$actual" ] && [ "$actual" != "$hash" ]; then
      echo "备份校验失败：$path 校验和对不上，备份不可靠：$dest_dir" >&2
      return 1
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
  if [ -f "$dir/manifest.sha256" ]; then
    local hash path actual
    while read -r hash path; do
      [ -n "${hash:-}" ] || continue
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
    [ "$ok" -eq 1 ] && echo "  清单校验和全部对上。"
  else
    echo "  没有 manifest.sha256，文件完整性无法逐项确认（旧版备份）。" >&2
    ok=0
  fi
  if [ -s "$db" ] && command -v sqlite3 >/dev/null 2>&1; then
    local integ
    integ=$(sqlite3 "$db" 'PRAGMA integrity_check;' 2>/dev/null | head -n 1) || integ=""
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
    echo "  $i $entry"
    i=$((i + 1))
  done
  echo "  0 返回"
  local choice dir=""
  printf '选要验证的备份编号：'
  IFS= read -r choice || return 2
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
tool_xui_restore_dir() {
  local dir="$1"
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
  if command -v systemctl >/dev/null 2>&1 || [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    if ! tool_systemctl stop x-ui; then
      echo "停服失败，已中止恢复，现有 3x-ui 未动（现状备份在 $pre_restore）。" >&2
      tool_history run "xui restore stop-failed"
      return 1
    fi
    local stopped_state
    if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then stopped_state="${VPSDAZI_TEST_XUI_STATE:-inactive}"; else stopped_state=$(systemctl is-active x-ui 2>/dev/null); fi
    if [ "$stopped_state" = "active" ]; then
      echo "停服后确认仍在运行（active），已中止恢复，现有 3x-ui 未动。" >&2
      return 1
    fi
    echo "已确认停服（状态：${stopped_state:-inactive}），开始覆盖恢复。"
  fi
  mkdir -p "$etc_dst" "$(dirname "$db_dst")" || { echo "建目标目录失败，恢复中止。" >&2; return 1; }
  local restore_ok=1
  cp "$db_src" "$db_dst.tmp.$$" && mv -f "$db_dst.tmp.$$" "$db_dst" || restore_ok=0
  rm -f "$db_dst-wal" "$db_dst-shm" 2>/dev/null || true
  if [ "$restore_ok" -eq 1 ]; then chmod 600 "$db_dst" 2>/dev/null || true; fi
  if [ "$restore_ok" -eq 1 ] && [ -f "$cfg_src" ]; then
    mkdir -p "$(dirname "$cfg_dst")"
    cp "$cfg_src" "$cfg_dst" || restore_ok=0
  fi
  if [ "$restore_ok" -eq 1 ]; then
    for f in "$dir"/etc-x-ui/*.pem "$dir"/etc-x-ui/*.crt "$dir"/etc-x-ui/*.key "$dir"/etc-x-ui/*.cer; do
      [ -f "$f" ] || continue
      base_name=$(basename "$f")
      cp "$f" "$etc_dst/$base_name" || restore_ok=0
    done
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl start x-ui || restore_ok=0
    # 有界轮询等 active（慢机 2 秒不够会误判回滚），最多 15 秒
    local _xw=0
    while [ "$_xw" -lt 15 ] && [ "$(systemctl is-active x-ui 2>/dev/null)" != "active" ]; do
      sleep 1; _xw=$((_xw + 1))
    done
    [ "$(systemctl is-active x-ui 2>/dev/null)" = "active" ] || restore_ok=0
    # 面板验收：active 不够——监听必须属于 x-ui 主进程 PID，面板端口取
    # 恢复后数据库 settings.webPort，再本机 HTTP/HTTPS 探活（任一有响应）。
    if [ "$restore_ok" -eq 1 ]; then
      local xpid="" panel_port="" owned="" probe=""
      xpid=$(systemctl show -p MainPID --value x-ui 2>/dev/null | tr -d ' ')
      case "$xpid" in ''|*[!0-9]*|0) xpid="" ;; esac
      if command -v sqlite3 >/dev/null 2>&1; then
        panel_port=$(sqlite3 "$db_dst" "SELECT value FROM settings WHERE key='webPort';" 2>/dev/null | head -n 1 | tr -d ' ')
      fi
      case "$panel_port" in ''|*[!0-9]*) panel_port="" ;; esac
      if [ -n "$xpid" ] && command -v ss >/dev/null 2>&1; then
        owned=$(ss -tlnp 2>/dev/null | grep -F "pid=$xpid," || true)
      fi
      if [ -z "$xpid" ] || [ -z "$owned" ]; then
        echo "验收未通过：没核对到 x-ui 主进程（PID ${xpid:-未知}）拥有的监听端口（别人的监听不算）。" >&2
        restore_ok=0
      elif [ -n "$panel_port" ] && ! printf '%s\n' "$owned" | grep -qE "[:.]${panel_port}[[:space:]]"; then
        echo "验收未通过：面板端口 $panel_port 不在 x-ui 主进程监听里。" >&2
        restore_ok=0
      else
        echo "验收：x-ui PID $xpid 监听：$owned"
        if [ -n "$panel_port" ] && command -v curl >/dev/null 2>&1; then
          probe=$(curl -k -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "https://127.0.0.1:$panel_port/" 2>/dev/null || true)
          case "$probe" in ''|000)
            probe=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "http://127.0.0.1:$panel_port/" 2>/dev/null || true) ;;
          esac
          case "$probe" in ''|000) echo "验收未通过：面板端口 $panel_port 本机 HTTP/HTTPS 探活无响应。" >&2; restore_ok=0 ;;
            *) echo "验收：面板本机探活 HTTP $probe（端口 $panel_port）。" ;; esac
        else
          echo "提醒：面板端口无法从数据库确认或无 curl，未做探活，仅 PID 监听验收。"
        fi
      fi
    fi
  fi
  if [ "$restore_ok" -ne 1 ]; then
    echo "恢复后验证未通过，尝试退回现状备份 $pre_restore ……" >&2
    if [ -f "$pre_restore/etc-x-ui/x-ui.db" ]; then
      if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl stop x-ui || true
      fi
      # 完整回退并逐文件校验：三态 verified/unverified/incomplete，不冒充已恢复
      local rb_state="failed-rolled-back-verified"
      if cp "$pre_restore/etc-x-ui/x-ui.db" "$db_dst" 2>/dev/null; then
        cmp -s "$pre_restore/etc-x-ui/x-ui.db" "$db_dst" || rb_state="failed-rollback-unverified"
      else rb_state="failed-rollback-incomplete"; fi
      rm -f "$db_dst-wal" "$db_dst-shm" 2>/dev/null || true
      if [ -f "$pre_restore/usr-local-x-ui-bin/config.json" ]; then
        mkdir -p "$(dirname "$cfg_dst")"
        if cp "$pre_restore/usr-local-x-ui-bin/config.json" "$cfg_dst" 2>/dev/null; then
          cmp -s "$pre_restore/usr-local-x-ui-bin/config.json" "$cfg_dst" || { [ "$rb_state" = "failed-rolled-back-verified" ] && rb_state="failed-rollback-unverified"; }
        else rb_state="failed-rollback-incomplete"; fi
      fi
      for f in "$pre_restore"/etc-x-ui/*.pem "$pre_restore"/etc-x-ui/*.crt "$pre_restore"/etc-x-ui/*.key "$pre_restore"/etc-x-ui/*.cer; do
        [ -f "$f" ] || continue
        if cp "$f" "$etc_dst/$(basename "$f")" 2>/dev/null; then
          cmp -s "$f" "$etc_dst/$(basename "$f")" || { [ "$rb_state" = "failed-rolled-back-verified" ] && rb_state="failed-rollback-unverified"; }
        else rb_state="failed-rollback-incomplete"; fi
      done
      if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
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
  echo "搭子锁定审核的安装版本：v3.12.0（新装时装这个，不代表最新）"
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
  echo "本机未检测到 3x-ui，下面是锁定版本安装流程（危险确认后才下载运行）。"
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

# 管理中心入口：已装直接进原生 x-ui 菜单；未装走锁定官方安装，装完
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
    if confirm_danger "重新走官方锁定版本安装修复吗？（会覆盖程序文件，不删已有数据）"; then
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
      printf '请选择 [回车原生 / 2 搭子管理中心]：'
      local _xc; IFS= read -r _xc || _xc=""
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
  echo "本机未检测到 3x-ui，走官方锁定版本安装（v3.12.0）。"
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
      echo "  1 安装（本机已装，不覆盖安装）"
    else
      echo "  1 安装 3x-ui（锁定审核版本 v3.12.0，未装推荐先选这个）"
    fi
    echo "  2 运行状态（面板/Xray/服务/日志摘要，只读）"
    echo "  3 服务管理（启动/停止/重启，确认后执行）"
    echo "  4 端口检查（面板端口与业务端口分开，只读）"
    echo "  5 安全检查（版本/入口暴露/2FA，只读，确认不了明说）"
    echo "  6 备份（数据库+配置+证书到状态目录并校验）"
    echo "  7 恢复验证（先验完整性，真正恢复危险确认+先备份现状）"
    echo "  8 更新检查（只查不自动升级）"
    echo "  0 返回"
    printf '请选择 [0-8]：'
    if ! IFS= read -r choice; then echo ""; return 0; fi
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


# 锁定二进制适配器：NextTrace v1.7.7 / Ookla Speedtest 1.2.0。
# 不用官方一键安装器（浮动latest/改apt源），直下锁定资产+SHA256校验失败即停。
tool_run_binary() {
  local id="$1"; shift
  if [ "$#" -gt 0 ]; then echo "$id 不接受额外参数：$*。" >&2; return 2; fi
  if ! tool_is_tty; then echo "$id 需要交互确认；当前不是交互终端，已拒绝。" >&2; return 2; fi
  local arch url sha name impact
  arch=$(uname -m 2>/dev/null || echo unknown)
  local lock_line
  lock_line=$(tool_lock_binary "$id" "$arch")
  url=$(printf '%s' "$lock_line" | cut -f1); sha=$(printf '%s' "$lock_line" | cut -f2)
  if [ -z "$url" ] || [ -z "$sha" ]; then echo "$id 不支持架构 $arch，未执行。"; return 2; fi
  if [ "$id" = "nexttrace" ]; then
    name="NextTrace v1.7.7"; impact="探测到目标的路径；每跳IP会发给NextTrace官方API标注地理/线路；需要root运行（ICMP探测），普通用户会被运行前检查拦下"
  else
    name="Ookla Speedtest 1.2.0"; impact="官方测速耗流量（宽带大时可达GB级），结果上传Ookla并生成链接；首次运行请阅读并自行确认许可与隐私条款"
  fi
  echo "正在准备 $name……"
  [ "${VPSDAZI_VERBOSE:-}" != 1 ] || echo "下载：$url"
  echo "影响：$impact"
  # 选了就直接运行，不重复确认；只有 Speedtest 耗流量危险确认一次
  if [ "$id" != "nexttrace" ]; then
    tool_require_fn confirm_danger "运行 $id" || return 1
    if ! confirm_danger "确认运行 $id 吗？测速耗流量，这是危险确认，输入 y 才继续。"; then echo "已取消，没有下载也没有运行。"; return 2; fi
  fi
  tool_ensure_deps "$id" || return 1
  command -v curl >/dev/null 2>&1 || { echo "没有 curl，未执行。" >&2; return 1; }
  local tmpdir file actual rc target=""
  tmpdir=$(mktemp -d "$(tool_tmp_base "$id")/vpsdazi-tool.XXXXXX") || return 1
  file="$tmpdir/pkg"
  if ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 "$url" -o "$file"; then echo "下载失败，未执行。" >&2; rm -rf "$tmpdir"; tool_history run "$id download-failed"; return 1; fi
  actual=$(tool_sha256_of "$file")
  if [ "$actual" != "$sha" ]; then echo "校验不符，已中止，未执行。期望 $sha，实际 ${actual:-无法计算}。" >&2; rm -rf "$tmpdir"; tool_history run "$id sha256-mismatch"; return 1; fi
  echo "校验通过。"
  if [ "$id" = "nexttrace" ]; then
    chmod +x "$file"
    printf '输入要追踪的目标域名或IP（回车取消）：'
    IFS= read -r target || target=""
    case "$target" in ''|*[[:space:]]*|-*) echo "目标为空或不合法，已取消。" >&2; rm -rf "$tmpdir"; return 2 ;; esac
    tool_run_tty "$file" "$target"; rc=$?
  else
    if ! mkdir -p "$tmpdir/x" || ! tar --no-same-owner -xzf "$file" -C "$tmpdir/x" speedtest 2>/dev/null; then echo "解包失败，未执行。" >&2; rm -rf "$tmpdir"; return 1; fi
    chmod +x "$tmpdir/x/speedtest"
    tool_run_tty "$tmpdir/x/speedtest"; rc=$?
  fi
  rm -rf "$tmpdir"; tool_history run "$id exit=$rc"; echo "$id 已结束，退出码 $rc。"; return "$rc"
}

# 跑完人话判读模板（3 行）：看什么/好坏信号/下一步，不替用户下结论
tool_interpret() {
  case "$1" in
    ipquality) echo "判读：先看 IP 类型与风险分，机房 IP 被标记不等于不能用。"
               echo "信号：流媒体/AI 服务解锁以实际登录为准，数据库结果会过期。"
               echo "下一步：重要用途换 IP 前，先用目标服务实测一次。" ;;
    tcpquality) echo "判读：先看三网回程是否直连/绕路，晚高峰再复测一次。"
               echo "信号：单次延迟低不代表全天稳，丢包持续出现才值得处理。"
               echo "下一步：绕路明显先问服务商线路，别急着调参数。" ;;
    nodequality|netquality|hardwarequality)
      echo "判读：综合分只作横向参考，先看与你用途相关的单项。"
      echo "信号：跑分高不等于线路好，硬件强不等于晚上不卡。"
      echo "下一步：结合三网回程与晚高峰实测再决定去留。" ;;
    nexttrace) echo "判读：看路径在哪一跳开始绕远或延迟跳升。"
               echo "信号：中间跳不回包常见，不等于断线。"
               echo "下一步：绕路在服务商段内就拿结果问服务商。" ;;
    speedtest) echo "判读：这是到测速节点的带宽，不是到你家的速度。"
               echo "信号：单次结果受节点与时段影响，换时段复测。"
               echo "下一步：与套餐标称差很多时，换节点再测再投诉。" ;;
    warp) echo "判读：先看出口 IP 是否已变成 Cloudflare WARP、原业务是否还通。"
          echo "信号：解锁/信誉随 WARP 出口地区变，不保证每次都解锁。"
          echo "下一步：不对劲用 WARP 菜单的开关/卸载选项（以菜单实际字母为准）退回原出口。" ;;
    unlock-media) echo "判读：看各服务判定的地区与是否解锁，Yes/No 以脚本当时探测为准。"
               echo "信号：结果随 IP 与服务策略变化，脚本判断不等于账号一定能播。"
               echo "下一步：重要服务实际登录验证一次再决定换不换出口。" ;;
    *) return 0 ;;
  esac
}

# 下载锁定二进制到指定路径并校验（nexttrace/speedtest 预装用）
tool_fetch_locked_binary() { # $1=id $2=dest
  local arch lock_line url sha
  arch=$(uname -m 2>/dev/null || echo unknown)
  lock_line=$(tool_lock_binary "$1" "$arch")
  url=$(printf '%s' "$lock_line" | cut -f1); sha=$(printf '%s' "$lock_line" | cut -f2)
  [ -n "$url" ] && [ -n "$sha" ] || return 1
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 "$url" -o "$2" || return 1
  [ "$(tool_sha256_of "$2")" = "$sha" ] || return 1
}

# NetQuality 小内存适配（真机实证）：上游按可用内存/28MB 估算并发，
# 但 nexttrace 单进程实际 RSS 约 52MB，442MB 机器 5 并发即 Swap 抖动
# 十几分钟跑不完；延迟章 930 个 mtr 任务无超时包裹，死目标可久等。
# 搭子侧修法（不改上游）：预装锁定 nexttrace/speedtest（免上游
# curl|bash 与 apt 装 speedtest），nexttrace 并发信号量限流，
# mtr 单次调用加超时上限。结果口径不变，只是不再无限等。
# shellcheck disable=SC2016 # shim 脚本内容故意单引号不展开
tool_netquality_shim() { # $1=tmpdir -> 输出 shim 目录
  local tmpdir="$1" shim="$1/shim" real_nt real_mtr slots avail
  command -v flock >/dev/null 2>&1 || { echo "缺少 flock，netquality 限流 shim 无法工作，已停止。" >&2; return 1; }
  mkdir -p "$shim" || return 1
  real_mtr=$(command -v mtr 2>/dev/null) || return 1
  if command -v nexttrace >/dev/null 2>&1; then
    real_nt=$(command -v nexttrace)
  else
    tool_fetch_locked_binary nexttrace "$tmpdir/nexttrace-real" || return 1
    chmod +x "$tmpdir/nexttrace-real" || return 1
    real_nt="$tmpdir/nexttrace-real"
  fi
  if ! command -v speedtest >/dev/null 2>&1; then
    # -L 低数据模式上游仍检查 speedtest 存在，缺失会自行安装；
    # 预置锁定版到 shim，上游见已存在即跳过自装。
    tool_fetch_locked_binary speedtest "$tmpdir/speedtest.tgz" || return 1
    tar --no-same-owner -xzf "$tmpdir/speedtest.tgz" -C "$shim" speedtest 2>/dev/null || return 1
    chmod +x "$shim/speedtest" || return 1
  fi
  avail=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
  slots=2; [ "${avail:-0}" -ge 1024 ] && slots=4
  {
    printf '#!/bin/sh\n'
    printf 'cap=30\ncase " $* " in *" -c 1 "*) cap=8 ;; esac\n'
    printf 'exec timeout -s SIGKILL "$cap" %s "$@"\n' "$(printf '%q' "$real_mtr")"
  } > "$shim/mtr" || return 1
  # nexttrace v1.7.7 raw 头行格式已变（"A -> B, 30 hops max"），
  # 上游 net.sh 以含 "traceroute to" 判成功，永不命中→每目标重试
  # 10 次（真机实证单次 31s、整章十几分钟）。shim 做两件事：
  # 头行补回标记词；--parallel-requests 并发探针（31s→7s 实测）。
  {
    printf '#!/bin/bash\n'
    printf 'i=1\nwhile [ "$i" -le %s ]; do\n' "$slots"
    printf '  exec 9>"%s/.nt-slot-$i"\n' "$tmpdir"
    printf '  if flock -n 9; then\n'
    printf '    %s --parallel-requests 16 --timeout 1000 "$@" | sed "s/ hops max,/ hops max traceroute to,/"\n' "$(printf '%q' "$real_nt")"
    printf '    exit "${PIPESTATUS[0]}"\n  fi\n'
    printf '  i=$((i+1))\ndone\nn=$(( ${VPSDAZI_NT_SPIN:-0} + 1 )); export VPSDAZI_NT_SPIN=$n\nif [ "$n" -ge 120 ]; then echo "nexttrace 并发槽等待超时" >&2; exit 1; fi\nsleep 1\nexec "$0" "$@"\n'
  } > "$shim/nexttrace" || return 1
  chmod +x "$shim/mtr" "$shim/nexttrace" || return 1
  printf '%s' "$shim"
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

# 外部适配器通用流程：说明 -> 确认 -> 下载 -> 校验 -> 运行 -> 清理 -> 记录
tool_run_external() {
  local id="$1"; shift
  if [ "${VPSDAZI_TEST_MODE:-}" != 1 ] && ! tool_release_gate "$id"; then
    echo "此上游尚未完成执行链安全验收，已阻止下载和运行。" >&2; return 2
  fi
  local repo commit path sha args_str env_str impact
  repo=$(tool_lock_field "$id" repo)
  commit=$(tool_lock_field "$id" commit)
  path=$(tool_lock_field "$id" path)
  sha=$(tool_lock_field "$id" sha256)
  args_str=$(tool_lock_field "$id" args)
  env_str=$(tool_lock_field "$id" env)
  impact=$(tool_lock_field "$id" impact)
  if [ -z "$repo" ] || [ -z "$commit" ] || [ -z "$sha" ]; then
    echo "$id 还没有完成锁定审核，计划接入，尚未开放执行。" >&2
    return 2
  fi
  if ! tool_is_tty; then
    echo "$id 需要交互确认后才能运行第三方脚本；当前不是交互终端，已拒绝执行。" >&2
    return 2
  fi

  # tcpquality 测速模式：单独危险确认，默认仅查线路
  local danger=0
  case "$id" in
    xui|tcpfit|nodequality|netquality|warp|yabs|hardwarequality|unlock-media) danger=1 ;;
  esac
  if [ "$id" = "tcpquality" ] && [ "${1:-}" = "speedtest" ]; then
    args_str="--no-rank-upload --speedtest"
    danger=1
    echo "注意：你选了测速模式，会追加单线程测速，耗流量明显比仅查线路多。"
    shift
  elif [ "$#" -gt 0 ]; then
    echo "$id 不接受额外参数：$*（默认参数已按审核结论固定）。" >&2
    return 2
  fi

  if [ "$id" = "tcpfit" ]; then
    # 配置所有权协调：搭子管的 BBR/Swap 配置存在时先告知可能被接管
    if [ -e "$(tool_sysroot_path /etc/sysctl.d/99-vpsdazi-bbr.conf)" ]; then
      echo "注意：检测到搭子管理的 BBR 配置（/etc/sysctl.d/99-vpsdazi-bbr.conf）。tcpfit 调优可能接管 BBR/TCP 参数与 Swap，之后以 tcpfit 自身快照/回滚为准，搭子不再自动覆盖这些参数。"
    fi
    if [ "${D_TCPFIT:-no}" = "yes" ]; then
      echo "检测到 tcpfit 已有痕迹：优先用它自身的状态查看、快照与 rollback，不要和搭子的 BBR/Swap 步骤叠加管理同一批参数。"
    fi
  fi
  # repo 带域名前缀时按该托管拼 raw 地址（warp 官方源在 GitLab）
  local url source_url
  case "$repo" in
    gitlab.com/*)
      url="https://gitlab.com/${repo#gitlab.com/}/-/raw/$commit/$path"
      source_url="https://$repo" ;;
    *)
      url="https://raw.githubusercontent.com/$repo/$commit/$path"
      source_url="https://github.com/$repo" ;;
  esac
  case "$id" in nodequality|netquality|hardwarequality|warp|unlock-media)
    echo "== 运行工具：$id（会下载后续内容，耗时耗流量）==" ;; *)
    echo "== 运行锁定入口：$id ==" ;; esac
  echo "正在准备 $id（$source_url）……"
  if [ "${VPSDAZI_VERBOSE:-}" = 1 ]; then
    echo "锁定版本：commit $commit"
    echo "脚本：$path（sha256 $sha）"
    echo "将执行：bash $path $args_str"
    echo "影响：$impact"
  elif [ "$id" = ipquality ]; then
    echo '查询会向第三方数据源发送出口 IP；不生成在线报告链接。'
  fi

  # 一条龙内已确认过一次时，调用方用 VPSDAZI_SKIP_DANGER_CONFIRM=1
  # 标记跳过二次确认（仅该次调用）；工具箱单独选仍确认。
  if [ "$danger" -eq 1 ] && [ "${_VPSDAZI_INTERNAL_SKIP_DANGER:-}" = "1" ]; then
    danger=0
  fi
  if [ "$danger" -eq 1 ]; then
    case "$id" in
      nodequality|netquality)
        echo "提醒：它还会下载后续内容并可能上传报告，耗时耗流量；重要业务机先快照或换测试机。官方四问一路回车即默认，跑完会打印可打开的报告链接。" ;;
    esac
    tool_require_fn confirm_danger "运行 $id" || return 1
    if ! confirm_danger "确认运行 $id 吗？这是危险确认，输入 y 才继续。"; then
      echo "已取消，没有下载也没有运行。"
      return 2
    fi
  fi
  # 普通工具选了就直接运行（无说明卡、无重复确认）；restricted/改系统
  # 类只在上面危险确认一次。先静默补依赖（含 curl），不卡上游 y/n 提问
  tool_ensure_deps "$id" || return 1
  if ! command -v curl >/dev/null 2>&1; then
    echo "没有 curl，无法下载锁定脚本，未执行。" >&2
    return 1
  fi
  local tmpdir script actual rc
  tmpdir=$(mktemp -d "$(tool_tmp_base "$id")/vpsdazi-tool.XXXXXX") || {
    echo "无法创建临时目录，未执行。" >&2; return 1; }
  script="$tmpdir/$path"
  if ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 120 "$url" -o "$script"; then
    echo "下载失败：$url，未执行任何第三方代码。" >&2
    rm -rf "$tmpdir"
    tool_history run "$id download-failed"
    return 1
  fi
  actual=$(tool_sha256_of "$script")
  if [ -z "$actual" ]; then
    echo "本机没有 sha256sum/shasum，无法校验脚本，已中止，未执行。" >&2
    rm -rf "$tmpdir"
    return 1
  fi
  if [ "$actual" != "$sha" ]; then
    echo "校验不符，已中止，未执行。期望 sha256 $sha，实际 $actual。" >&2
    echo "这说明下载内容和审核锁定的版本不一致，不要绕过校验手动运行。" >&2
    rm -rf "$tmpdir"
    tool_history run "$id sha256-mismatch"
    return 1
  fi
  echo "校验通过，开始运行 $id（退出后回到搭子）。"
  [ "$id" = tcpfit ] && tool_iperf3_guard_begin
  # args_str 是锁定表里的固定字符串，按空格拆分；env_str 同理只允许 VAR=value
  local -a run_args=() run_env=()
  # shellcheck disable=SC2206
  [ -n "$args_str" ] && run_args=($args_str)
  # shellcheck disable=SC2206
  [ -n "$env_str" ] && run_env=($env_str)
  chmod 700 "$tmpdir" 2>/dev/null || true
  # NetQuality 小内存限流 shim（见 tool_netquality_shim）；失败不拦，
  # 退回原样运行并如实告知可能很慢。
  local run_path="$PATH" shim=""
  if [ "$id" = netquality ]; then
    shim=$(tool_netquality_shim "$tmpdir") && run_path="$shim:$PATH" \
      || echo "提醒：限流准备失败，按上游原样运行，小内存机器可能十几分钟。"
  fi
  # NodeQuality 下载 BenchOS(298MB) 的 curl 无重试，DNS 抖动即失败；
  # shim 给 curl 加重试（只影响本次运行的 PATH）。
  if [ "$id" = nodequality ]; then
    local real_curl; real_curl=$(command -v curl 2>/dev/null)
    if [ -n "$real_curl" ] && mkdir -p "$tmpdir/shim"; then
      # 生成前探测 --retry-all-errors（curl>=7.71），不支持退回普通 retry
    local _curl_retry="--retry 5 --retry-delay 2"
    if "$real_curl" --help all 2>/dev/null | grep -q -- '--retry-all-errors'; then
      _curl_retry="--retry 5 --retry-all-errors --retry-delay 2"
    fi
    printf '#!/bin/sh\nexec %s %s "$@"\n' "$real_curl" "$_curl_retry" > "$tmpdir/shim/curl" \
        && chmod +x "$tmpdir/shim/curl" && run_path="$tmpdir/shim:$PATH"
    fi
  fi
  # WARP 上游先问语言（1 英文/2 中文），预置语言文件免问（官方
  # select_language 读 /etc/wireguard/language，内容 C/E）；已有不覆盖。
  if [ "$id" = warp ]; then
    local lang_file
    lang_file=$(tool_sysroot_path /etc/wireguard/language)
    if [ ! -s "$lang_file" ]; then
      mkdir -p "$(dirname "$lang_file")" 2>/dev/null \
        && printf 'C\n' > "$lang_file" 2>/dev/null \
        && echo "已预置 WARP 中文界面（/etc/wireguard/language），打开直接进菜单。"
    fi
  fi
  # 第三方最小环境：env -i 只给 PATH/HOME/TERM/LANG，root 运行非沙箱如实告知
  case "$id" in nodequality|netquality|hardwarequality) echo "注意：$id 以 root 运行、非沙箱隔离，会下载后续内容；已在私有临时目录运行（NodeQuality 另用临时 chroot，均非沙箱）。" ;; esac
  if [ "$id" = nodequality ]; then
    # 上游 post_cleanup 正常完成也 exit 1（真机实证：报告链接已生成
    # 仍退出码 1）。tee 留日志，以报告链接为成功证据，不冒充也不误报。
    # shellcheck disable=SC2016 # $1..$6 是内层 bash 的位置参数，故意不展开
    ( cd "$tmpdir" && tool_run_tty bash -c 'env -i PATH="$1" HOME="$2" TERM="$3" LANG="$4" bash "$5" 2>&1 | tee "$6"; exit "${PIPESTATUS[0]}"' _ "$run_path" "${HOME:-/root}" "${TERM:-xterm}" "${LANG:-C.UTF-8}" "$script" "$tmpdir/nq.log" )
    rc=$?
    _nq_link=$(grep -ao 'https://nodequality.com/r/[^[:space:]]*' "$tmpdir/nq.log" 2>/dev/null | head -1)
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
    fi
  elif [ "${#run_env[@]}" -gt 0 ]; then
    ( cd "$tmpdir" && tool_run_tty env -i PATH="$run_path" HOME="${HOME:-/root}" TERM="${TERM:-xterm}" LANG="${LANG:-C.UTF-8}" TMPDIR="${TMPDIR:-/tmp}" ${http_proxy:+http_proxy="$http_proxy"} ${https_proxy:+https_proxy="$https_proxy"} ${HTTP_PROXY:+HTTP_PROXY="$HTTP_PROXY"} ${HTTPS_PROXY:+HTTPS_PROXY="$HTTPS_PROXY"} ${no_proxy:+no_proxy="$no_proxy"} "${run_env[@]}" bash "$script" "${run_args[@]+"${run_args[@]}"}" )
    rc=$?
  else
    ( cd "$tmpdir" && tool_run_tty env -i PATH="$run_path" HOME="${HOME:-/root}" TERM="${TERM:-xterm}" LANG="${LANG:-C.UTF-8}" TMPDIR="${TMPDIR:-/tmp}" ${http_proxy:+http_proxy="$http_proxy"} ${https_proxy:+https_proxy="$https_proxy"} ${HTTP_PROXY:+HTTP_PROXY="$HTTP_PROXY"} ${HTTPS_PROXY:+HTTPS_PROXY="$HTTPS_PROXY"} ${no_proxy:+no_proxy="$no_proxy"} bash "$script" "${run_args[@]+"${run_args[@]}"}" )
    rc=$?
  fi
  rm -rf "$tmpdir"
  [ "$id" = tcpfit ] && tool_iperf3_guard_end
  tool_history run "$id exit=$rc"
  echo "$id 已结束，退出码 $rc。"
  return "$rc"
}




# 用户参数串安全分词：Tab 归一为空格、set -f 防通配展开、回显完整
# 命令再确认；删除类子命令逐词判定（Tab/多空格绕不过）。
# 用法：tool_args_confirm <程序名> <参数串> <删除词...>; 成功把词填入
# 全局数组 TOOL_USER_ARGS，取消返回 2。
TOOL_USER_ARGS=()
tool_args_confirm() {
  local prog="$1" raw="$2"; shift 2
  raw=$(printf '%s' "$raw" | tr '\t' ' ')
  local _had_f=0
  case "$-" in *f*) _had_f=1 ;; esac
  set -f
  # shellcheck disable=SC2206 # 已关通配，故意按空格分词
  TOOL_USER_ARGS=($raw)
  [ "$_had_f" -eq 1 ] || set +f
  local w d is_del=0
  for w in "${TOOL_USER_ARGS[@]}"; do
    for d in "$@"; do [ "$w" = "$d" ] && is_del=1; done
  done
  echo "将运行：$prog ${TOOL_USER_ARGS[*]}"
  if [ "$is_del" -eq 1 ]; then
    echo "警告：含删除类操作，先加 --dry-run 预览清单再执行。"
    tool_require_fn confirm_danger "$prog 删除操作" || return 1
    confirm_danger "确认执行上面的完整命令吗？" || { echo "已取消。"; return 2; }
  else
    tool_require_fn confirm_yes "$prog 运行" || return 1
    confirm_yes "确认运行上面的完整命令吗？" || { echo "已取消。"; return 2; }
  fi
  return 0
}

# 锁定归档工具：下载校验后解压运行原生程序（caddy/nezha/ddns/restic/rclone/ecs）
tool_run_archive() {
  local id="$1"; shift
  tool_is_tty || { echo "$id 需要交互终端。" >&2; return 2; }
  # nezha/ddns 已装且服务在：不重复下载覆盖，restart 并验证
  case "$id" in
    nezha|ddns)
      local _svc _dest
      if [ "$id" = nezha ]; then _svc=nezha-agent; _dest=$(tool_sysroot_path /usr/local/bin/nezha-agent);
      else _svc=ddns-go; _dest=$(tool_sysroot_path /usr/local/bin/ddns-go); fi
      # 手动 unit 短路：unit 存在但 ExecStart 不指向本程序=用户自管，
      # 不接管不 restart；masked 明说出口
      if [ -x "$_dest" ] && systemctl cat "$_svc" >/dev/null 2>&1; then
        if [ "$(systemctl is-enabled "$_svc" 2>/dev/null)" = "masked" ]; then
          echo "$_svc 服务被 masked（已屏蔽），搭子不会自动解除。手动解除：systemctl unmask $_svc 后再运行。" >&2
          return 2
        fi
        if ! systemctl cat "$_svc" 2>/dev/null | grep -q "ExecStart=.*$_dest"; then
          echo "检测到自管的 $_svc 服务（ExecStart 不指向 $_dest），不接管、不重启；请用你自己的方式管理，或改名后重跑。" >&2
          return 2
        fi
        echo "$_svc 已安装（$_dest），不重复下载覆盖，重启服务并验证……"
        tool_require_fn confirm_danger "重启 $_svc" || return 1
        confirm_danger "确认重启 $_svc 服务吗？输入 y 继续。" || { echo "已取消。"; return 2; }
        if systemctl restart "$_svc" 2>/dev/null && [ "$(systemctl is-active "$_svc" 2>/dev/null)" = "active" ]; then
          echo "$_svc 已重启并验证运行（is-active）。"
          tool_history run "$id exists restart verified"
          return 0
        fi
        echo "警告：$_svc 重启后未验证运行，查 systemctl status $_svc。" >&2
        tool_history run "$id exists restart unverified"
        return 1
      fi
      ;;
  esac
  local arch lock_line url sha
  arch=$(uname -m 2>/dev/null || echo unknown)
  lock_line=$(tool_lock_binary "$id" "$arch")
  url=$(printf '%s' "$lock_line" | cut -f1); sha=$(printf '%s' "$lock_line" | cut -f2)
  if [ -z "$url" ] || [ -z "$sha" ]; then echo "$id 暂不支持架构 $arch。" >&2; return 2; fi
  tool_require_fn confirm_danger "运行 $id" || return 1
  confirm_danger "确认运行 $id 吗？输入 y 继续。" || { echo "已取消。"; return 2; }
  # 缺 curl/tar/unzip/bzip2 自动补齐，不让用户选了却跑不起来
  tool_ensure_deps "$id" || return 1
  command -v curl >/dev/null 2>&1 || { echo "没有 curl，未执行。" >&2; return 1; }
  local tmpdir file actual rc bin=""
  tmpdir=$(mktemp -d "$(tool_tmp_base "$id")/vpsdazi-tool.XXXXXX") || return 1
  file="$tmpdir/pkg"
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 "$url" -o "$file" || { echo "下载失败，未执行。" >&2; rm -rf "$tmpdir"; return 1; }
  actual=$(tool_sha256_of "$file")
  [ "$actual" = "$sha" ] || { echo "校验不符，已中止，未执行。" >&2; rm -rf "$tmpdir"; return 1; }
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
      case "$id" in ddns) ver_arg=-v ;; nezha|caddy) ver_arg=version ;; esac
      old_ver=$(timeout 5 "$dest" "$ver_arg" 2>/dev/null | head -n 1)
      new_ver=$(timeout 5 "$bin" "$ver_arg" 2>/dev/null | head -n 1)
      echo "已存在 $dest（现有：${old_ver:-版本无法确认}；锁定新版：${new_ver:-$(tool_lock_field "$id" version)}）。"
      printf '覆盖替换吗？回车=不覆盖（用现有程序继续），y=备份原文件后替换：'
      local ow; IFS= read -r ow || ow=""
      case "$ow" in
        y|Y)
          # 备份移出 PATH 到状态目录，不在 /usr/local/bin 留可执行 .bak
          local bak bak_dir
          if declare -F state_dir >/dev/null 2>&1; then bak_dir="$(state_dir)/backups/tool-bin"; else bak_dir="${TMPDIR:-/tmp}/vpsdazi-tool-bin"; fi
          mkdir -p "$bak_dir" 2>/dev/null && chmod 700 "$bak_dir" 2>/dev/null
          bak="$bak_dir/$cmd_name.bak-$(date +%Y%m%d%H%M%S)"
          cp -p "$dest" "$bak" || { echo "备份原文件失败，未覆盖。" >&2; rm -rf "$tmpdir"; return 1; }
          chmod 600 "$bak" 2>/dev/null || true
          # 清理 PATH 里历史遗留的 .bak-*（本次覆盖的同名工具）
          rm -f "$dest".bak-* 2>/dev/null || true
          echo "原文件已备份：$bak"
          tool_history run "$id overwrite backup=$bak" ;;
        *) echo "不覆盖，使用现有 $cmd_name 继续。"; bin="$dest"; cmd_name="keep" ;;
      esac
    fi
    if [ "$cmd_name" != "keep" ]; then
      if ! { cp "$bin" "$dest.tmp" && chmod 755 "$dest.tmp" && mv "$dest.tmp" "$dest"; }; then echo "安装 $cmd_name 失败，未执行。" >&2; rm -rf "$tmpdir"; return 1; fi
      bin="$dest"
    fi
    if [ "$cmd_name" = "keep" ]; then
      echo "使用现有程序 $dest（未校验其版本与来源，是你机器上原有的）。"
    else
      echo "校验通过，程序在 $dest，以后直接敲 $cmd_name 就能用。"
    fi
  else
    echo "校验通过，运行 $id 原生程序。"
  fi
  local args=""
  case "$id" in
    ddns) echo "ddns-go 已安装。Web 界面只绑本机 http://127.0.0.1:9876，远程 VPS 先在自己电脑开 SSH 隧道再打开："
           echo "  ssh -L 9876:127.0.0.1:9876 root@你的VPS地址"
           echo "  然后浏览器打开 http://127.0.0.1:9876"
           if [ "$(id -u)" = 0 ] && command -v systemctl >/dev/null 2>&1; then
             printf '装成后台常驻服务吗？开机自启、断开 SSH 也不停（ddns-go -s install）。[y 装 / 回车先前台运行]：'
             IFS= read -r args || args=""
             case "$args" in
               y|Y)
                 if "$bin" -s install -l 127.0.0.1:9876; then
                   systemctl enable --now ddns-go 2>/dev/null || true
                   if [ "$(systemctl is-active ddns-go 2>/dev/null)" = "active" ]; then
                     echo "ddns-go 已装为后台服务并验证运行（is-active）；用上面的 SSH 隧道打开界面配置。停服务：systemctl stop ddns-go"
                     rc=0
                   else
                     echo "警告：ddns-go 服务未验证运行（is-active=$(systemctl is-active ddns-go 2>/dev/null || echo unknown)），不要当成已启动。排查：systemctl status ddns-go；journalctl -u ddns-go -n 50" >&2
                     rc=1
                   fi
                 else
                   if ss -tln 2>/dev/null | grep -qE '127\.0\.0\.1:9876[[:space:]]'; then
                     echo "装后台服务失败，且 9876 端口已被占用（可能已有 ddns-go 在跑），不重复前台启动。查 ss -tlnp | grep 9876。" >&2
                     rc=1
                   else
                   echo "装后台服务失败，改前台运行；看上面报错。"
                   echo "前台运行：Ctrl-C 或断开 SSH 就会停，停了就不再更新解析。"
                   tool_run_tty "$bin" -l 127.0.0.1:9876; rc=$?
                   fi
                 fi ;;
               *) echo "前台运行：Ctrl-C 或断开 SSH 就会停，停了就不再更新解析；下次直接敲 ddns-go -l 127.0.0.1:9876。"
                  tool_run_tty "$bin" -l 127.0.0.1:9876; rc=$? ;;
             esac
           else
             echo "前台运行：Ctrl-C 或断开 SSH 就会停，停了就不再更新解析；下次直接敲 ddns-go -l 127.0.0.1:9876。"
             tool_run_tty "$bin" -l 127.0.0.1:9876; rc=$?
           fi ;;
    ecs) echo "融合怪 ECS 整机测评开始（中文、非菜单直跑），耗时耗流量，不上传报告。"; tool_run_tty "$bin" -menu=false -l zh -upload=false -privacy; rc=$? ;;
    nezha) echo "哪吒 Agent 已安装。先在你的哪吒面板添加服务器，再在下面原生配置编辑里填面板地址和密钥。"
           # v2.5.2 实测：edit/service 子命令存在；默认配置在程序同目录
           # （/usr/local/bin/config.yml 不合适），显式用 /etc/nezha-agent/config.yml
           local nz_conf; nz_conf=$(tool_sysroot_path /etc/nezha-agent/config.yml)
           mkdir -p "$(dirname "$nz_conf")" && chmod 700 "$(dirname "$nz_conf")" 2>/dev/null
           tool_run_tty "$bin" edit -c "$nz_conf"; rc=$?
           local nz_server=""
           [ -s "$nz_conf" ] && nz_server=$(sed -n 's/^[[:space:]]*server:[[:space:]]*//p' "$nz_conf" | head -1 | tr -d "\"' " | cut -d# -f1)
           if [ "$rc" -eq 0 ] && [ -n "$nz_server" ]; then
             chmod 600 "$nz_conf" 2>/dev/null || true
             echo "配置已保存到 $nz_conf，正在安装并启动 nezha-agent 服务……"
             "$bin" service -c "$nz_conf" install && "$bin" service -c "$nz_conf" start; rc=$?
             [ "$rc" -eq 0 ] && if systemctl is-active --quiet nezha-agent 2>/dev/null; then echo "nezha-agent 服务已启动（is-active 验证），去面板看这台机器是否上线。"; else echo "警告：nezha-agent 安装命令成功但服务未在运行，查 systemctl status nezha-agent。"; rc=1; fi
           elif [ "$rc" -eq 0 ]; then
             echo "配置编辑退出但面板地址为空或没生成配置文件（可能中途取消），没有安装服务。重跑本工具或手动 nezha-agent edit -c $nz_conf。"
             rc=2
           fi ;;
    caddy) "$bin" version
           echo "Caddy 已安装到系统，以后直接敲 caddy。常用法："
           echo "  反代一个本机服务：先写 Caddyfile（例：example.com { reverse_proxy 127.0.0.1:8080 }）"
           echo "  再运行：caddy run --config Caddyfile（会自动申请 HTTPS 证书，域名须先解析到本机）"
           echo "  临时文件服务：caddy file-server --listen 127.0.0.1:8080 --root /var/www（默认不 --browse，不公开目录列表）"
           printf '输入 caddy 参数直接运行（回车结束，之后自己敲 caddy 也行）：'; IFS= read -r args || args=""; if [ -n "$args" ]; then
             if tool_args_confirm caddy "$args" stop; then tool_run_tty "$bin" "${TOOL_USER_ARGS[@]}"; rc=$?; else rc=2; fi
           else rc=0; fi ;;
    restic) echo "restic 已安装。常用法（先设仓库密码，丢了无法恢复）："
            echo "  初始化：restic -r /备份目录 init"
            echo "  备份：restic -r /备份目录 backup /要备份的目录"
            echo "  查看快照：restic -r /备份目录 snapshots"
            printf '输入 restic 参数直接运行（回车看帮助）：'; IFS= read -r args || args=""
            if [ -z "$args" ]; then tool_run_tty "$bin" --help; rc=$?
            elif tool_args_confirm restic "$args" sync forget prune delete purge move rewrite dedupe cleanup; then
              tool_run_tty "$bin" "${TOOL_USER_ARGS[@]}"; rc=$?
            else rc=2; fi ;;
    rclone) echo "rclone 已安装。常用法："
            echo "  先配云存储：rclone config（按提示选网盘并授权）"
            echo "  查看远程：rclone lsd 远程名: ；复制：rclone copy 本地目录 远程名:目标目录"
            echo "  sync 会删目标多余文件，先加 --dry-run 预览"
            printf '输入 rclone 参数直接运行（回车看帮助）：'; IFS= read -r args || args=""
            if [ -z "$args" ]; then tool_run_tty "$bin" --help; rc=$?
            elif tool_args_confirm rclone "$args" sync forget prune delete purge move rewrite dedupe cleanup; then
              tool_run_tty "$bin" "${TOOL_USER_ARGS[@]}"; rc=$?
            else rc=2; fi ;;
    *) printf '输入 %s 参数（如 --help，回车看帮助）：' "$id"; IFS= read -r args || args=""
       if [ -z "$args" ]; then tool_run_tty "$bin" --help; rc=$?
       elif tool_args_confirm "$id" "$args" delete purge remove; then tool_run_tty "$bin" "${TOOL_USER_ARGS[@]}"; rc=$?
       else rc=2; fi ;;
  esac
  rm -rf "$tmpdir"; tool_history run "$id exit=$rc"; echo "$id 已结束，退出码 $rc。"; return "$rc"
}
# Docker：官方 apt 源安装（不用 get.docker.com 管道）
tool_docker() {
  tool_is_tty || { echo "Docker 需要交互终端。" >&2; return 2; }
  if command -v docker >/dev/null 2>&1; then
    docker --version
    if ! docker ps >/dev/null 2>&1; then
      echo "Docker 已安装但服务没在运行，正在启动……"
      tool_systemctl enable --now docker 2>/dev/null || service docker start 2>/dev/null || true
    fi
    docker ps; return $?
  fi
  [ "$(id -u)" = 0 ] || { echo "安装 Docker 需要 root。" >&2; return 2; }
  tool_require_fn confirm_danger "安装 Docker" || return 1
  confirm_danger "确认用官方 apt 源安装 Docker 吗？发布端口可能绕过 UFW 常规规则，输入 y 继续。" || { echo "已取消。"; return 2; }
  local os_id codename os_release
  os_release=$(tool_sysroot_path /etc/os-release)
  # shellcheck disable=SC1090 # os-release 路径经 sysroot 映射
  os_id=$(. "$os_release"; echo "$ID")
  # shellcheck disable=SC1090
  codename=$(. "$os_release"; echo "${VERSION_CODENAME:-}")
  case "$os_id" in debian|ubuntu) ;; *) echo "不支持的系统：$os_id" >&2; return 2 ;; esac
  [ -n "$codename" ] || { echo "无法确认系统代号（VERSION_CODENAME 为空），不写软件源，未安装。" >&2; return 2; }
  case "$(dpkg --print-architecture 2>/dev/null)" in amd64|arm64) ;; *) echo "Docker 官方源不支持当前架构，未安装。" >&2; return 2 ;; esac
  if command -v podman >/dev/null 2>&1; then echo "提示：检测到 podman，与 Docker 可能冲突；搭子不自动卸载任何一方，确认共存无误再继续。"; fi
  for _cp in docker.io docker-doc docker-compose podman-docker containerd runc; do
    if dpkg -s "$_cp" >/dev/null 2>&1; then echo "提示：已有冲突包 $_cp，官方 Docker 安装可能失败；搭子不自动卸载，请人工处理。"; fi
  done
  echo "正在安装 Docker（官方 apt 源，详细输出进日志）……"
  local docker_log log_dir
  if declare -F state_dir >/dev/null 2>&1; then log_dir="$(state_dir)/logs"; else log_dir="${TMPDIR:-/tmp}"; fi
  mkdir -p "$log_dir" 2>/dev/null || log_dir="${TMPDIR:-/tmp}"
  docker_log=$(mktemp "$log_dir/apt-install-docker.XXXXXX.log") && chmod 600 "$docker_log"
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
  if ! { apt-get -o DPkg::Lock::Timeout=60 update && apt-get -o DPkg::Lock::Timeout=60 install -y ca-certificates curl gnupg; } >"$docker_log" 2>&1; then echo "安装前置包失败，详情看日志 $docker_log" >&2; tail -20 "$docker_log" >&2; tool_history docker "install-failed 前置包，日志 $docker_log"; return 1; fi
  local keyring_dir list_file
  keyring_dir=$(tool_sysroot_path /etc/apt/keyrings); list_file=$(tool_sysroot_path /etc/apt/sources.list.d/docker.list)
  install -m 0755 -d "$keyring_dir" "$(dirname "$list_file")"
  # 改软件源前备份旧文件（有才备份），history 留痕
  if [ -f "$list_file" ] && declare -F backup_file >/dev/null 2>&1; then backup_file "$list_file" docker >/dev/null 2>&1 || true; fi
  curl -fsSL "https://download.docker.com/linux/$os_id/gpg" -o "$keyring_dir/docker.asc" || { tool_history docker "install-failed 下载官方 GPG"; return 1; }
  chmod a+r "$keyring_dir/docker.asc"
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$os_id $codename stable" > "$list_file"
  if ! { apt-get -o DPkg::Lock::Timeout=60 update && apt-get -o DPkg::Lock::Timeout=60 install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; } >>"$docker_log" 2>&1; then echo "Docker 安装失败，详情看日志 $docker_log" >&2; tail -20 "$docker_log" >&2; tool_history docker "install-failed，日志 $docker_log"; return 1; fi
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
  tool_systemctl enable --now docker 2>/dev/null || service docker start 2>/dev/null || true
  tool_history docker "installed 官方 apt 源，日志 $docker_log"
  docker --version && docker ps
}

# ---------- acme.sh：SSL 证书申请与自动续期 ----------
# 锁定 3.1.8（commit b97f7683，acme.sh sha256 见 locks.tsv），显式
# --server letsencrypt（默认 CA 是 ZeroSSL，无邮箱会卡 EAB），关自动升级。
tool_acme_home() {
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_SYSROOT:-}" ]; then
    tool_sysroot_path /root/.acme.sh; return 0
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${ACME_HOME:-}" ]; then printf '%s\n' "$ACME_HOME"; return 0; fi
  case "${ACME_HOME:-}" in
    ''|"$HOME/.acme.sh"|/root/.acme.sh) printf '%s\n' "${ACME_HOME:-$HOME/.acme.sh}" ;;
    *) echo "拒绝不安全的 ACME_HOME：$ACME_HOME（只允许 ~/.acme.sh，系统目录/软链接不接受）" >&2; return 1 ;;
  esac
}
tool_acme_ensure() {
  local home; home=$(tool_acme_home)
  [ -x "$home/acme.sh" ] && return 0
  tool_require_fn confirm_danger "首次安装 acme.sh" || return 1
  confirm_danger "首次使用 acme.sh：将安装依赖并把 acme.sh 写到 $home，之后申请证书还会联网。确认继续吗？输入 y 继续。" || { echo "已取消，未安装 acme.sh。"; return 2; }
  tool_ensure_deps acme || return 1
  command -v curl >/dev/null 2>&1 || { echo "没有 curl，无法下载 acme.sh。" >&2; return 1; }
  local tmpdir script actual
  tmpdir=$(mktemp -d "$(tool_tmp_base acme)/vpsdazi-acme.XXXXXX") || return 1
  script="$tmpdir/acme.sh"
  if ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 120 \
      "https://raw.githubusercontent.com/acmesh-official/acme.sh/b97f768379c96213161ff2f8d2ae8a67dbf0411b/acme.sh" -o "$script"; then
    echo "下载 acme.sh 失败，未执行。" >&2; rm -rf "$tmpdir"; return 1
  fi
  actual=$(tool_sha256_of "$script")
  if [ "$actual" != "b605e8d65db2002d4c54d1f065d67c3317b7758cf1fe2ebb61bbefc5635d2c7b" ]; then
    echo "acme.sh 校验不符，已中止，未执行。" >&2; rm -rf "$tmpdir"; return 1
  fi
  mkdir -p "$home" && chmod 700 "$home"
  # 完整安装需要 dnsapi 等文件，下载锁定 tarball 并校验
  if ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 120 \
      "https://github.com/acmesh-official/acme.sh/archive/refs/tags/3.1.8.tar.gz" -o "$tmpdir/acme.tar.gz"; then
    echo "下载 acme.sh 完整包失败，未执行。" >&2; rm -rf "$tmpdir"; return 1
  fi
  actual=$(tool_sha256_of "$tmpdir/acme.tar.gz")
  if [ "$actual" != "86aaff8ad8b4fd1c93a3fd376d2f7a90640d904fd84ccb28fdb60bdd72a1a3a7" ]; then
    echo "acme.sh 完整包校验不符，已中止，未执行。" >&2; rm -rf "$tmpdir"; return 1
  fi
  tar -xzf "$tmpdir/acme.tar.gz" -C "$tmpdir" || { rm -rf "$tmpdir"; return 1; }
  ( cd "$tmpdir/acme.sh-3.1.8" && ./acme.sh --install --home "$home" --config-home "$home" --cert-home "$home" --no-profile ) || { rm -rf "$tmpdir"; return 1; }
  tool_acme_no_auto_upgrade "$home" || echo "警告：acme.sh 自动升级关闭未验证（account.conf AUTO_UPGRADE 未读回 0），锁定版本可能被自动升级改掉，请手动核对 $home/account.conf。" >&2
  rm -rf "$tmpdir"
  [ -x "$home/acme.sh" ]
}
# 关自动升级：直接写/核 account.conf AUTO_UPGRADE=0 并读回验证；
# 不用 --upgrade（那会真的升级、破坏锁定版本）。
tool_acme_no_auto_upgrade() {
  local home="$1" conf="$1/account.conf"
  mkdir -p "$home" 2>/dev/null || return 1
  if [ -f "$conf" ] && grep -q '^AUTO_UPGRADE=' "$conf"; then
    sed -i 's/^AUTO_UPGRADE=.*/AUTO_UPGRADE=0/' "$conf" 2>/dev/null || return 1
  else
    printf 'AUTO_UPGRADE=0\n' >> "$conf" || return 1
  fi
  grep -qx 'AUTO_UPGRADE=0' "$conf"
}
tool_acme() {
  tool_is_tty || { echo "acme.sh 需要交互终端。" >&2; return 2; }
  tool_acme_ensure; local ensure_rc=$?; [ "$ensure_rc" -eq 0 ] || return "$ensure_rc"
  local home; home=$(tool_acme_home)
  tool_acme_no_auto_upgrade "$home" || echo "警告：acme.sh 自动升级关闭未验证，请手动核对 $home/account.conf 的 AUTO_UPGRADE=0。" >&2
  local acme="$home/acme.sh"
  while true; do
    echo ""
    echo "acme.sh — SSL 证书申请与自动续期"
    echo "  [1] 申请证书    [2] 查看已有证书    [3] 续期全部    [0] 返回"
    printf '请选择：'; local choice; IFS= read -r choice || return 0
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
        local domain email method webroot token
        printf '域名（如 example.com；泛域名写 *.example.com，泛域名必须选 Cloudflare DNS 验证）：'; IFS= read -r domain || continue
        case "$domain" in ''|*[!A-Za-z0-9.*-]*|.*|*..*|-*|*-|*.-*|*-.*) echo "域名格式不对（不能以 - 开头/结尾或含空标签），已取消。"; continue ;; esac
        printf '邮箱（可选，回车跳过，证书通知用）：'; IFS= read -r email || email=""
        case "$domain" in \*.*) echo "这是泛域名，必须选 [3] Cloudflare DNS 验证，独立模式/网站目录签不了泛域名。" ;; esac
        echo "验证方式：[1] 独立模式（80 端口空闲、域名已解析到本机） [2] 网站目录 [3] Cloudflare DNS"
        while true; do
          printf '请选择 [1]：'; IFS= read -r method || method=""
          case "${method:-1}" in
            1|2|3) method="${method:-1}"; break ;;
            *) echo "没看懂「$method」，请输入 1、2 或 3（不会默认独立模式）。" ;;
          esac
        done
        case "$domain" in
          \*.*) if [ "$method" != "3" ]; then echo "泛域名只能用 Cloudflare DNS 验证（选 3），已取消本次申请，没有按独立模式硬签。"; continue; fi ;;
        esac
        if [ -n "$email" ]; then "$acme" --home "$home" --register-account --server letsencrypt -m "$email" >/dev/null 2>&1 || true; fi
        local rc=1
        case "${method:-1}" in
          2) printf '网站根目录（如 /var/www/html）：'; IFS= read -r webroot || webroot=""
             [ -d "$webroot" ] || { echo "目录不存在，已取消。"; continue; }
             "$acme" --home "$home" --issue --server letsencrypt -d "$domain" -w "$webroot" -k ec-384; rc=$? ;;
          3) printf 'Cloudflare Token（隐藏输入，最小权限）：'; IFS= read -rs token; echo ""
             [ -n "$token" ] || { echo "没有 Token，已取消。"; continue; }
             CF_Token="$token" "$acme" --home "$home" --issue --server letsencrypt -d "$domain" --dns dns_cf -k ec-384; rc=$?
             unset token ;;
          *) "$acme" --home "$home" --issue --server letsencrypt -d "$domain" --standalone -k ec-384; rc=$? ;;
        esac
        if [ "$rc" -ne 0 ]; then echo "申请没有成功（退出码 $rc），看上面 acme.sh 的报错；常见原因：域名没解析到本机、80 被占或防火墙没放行。"; continue; fi
        local certdir; certdir=$(tool_sysroot_path "/etc/ssl/${domain#\*.}")
        if [ "$(id -u)" = 0 ]; then
          mkdir -p "$certdir" && chmod 700 "$certdir"
          local reload=""
          if [ "$(systemctl is-active nginx 2>/dev/null)" = "active" ]; then reload="systemctl reload nginx"
          elif [ "$(systemctl is-active caddy 2>/dev/null)" = "active" ]; then reload="systemctl reload caddy"
          elif [ "$(systemctl is-active x-ui 2>/dev/null)" = "active" ]; then reload="systemctl restart x-ui"
          fi
          echo "续期后自动重载：${reload:-未检测到 nginx/caddy/x-ui，续期后请手动重载用证书的服务（nginx: systemctl reload nginx；caddy: systemctl reload caddy；3x-ui: systemctl restart x-ui）}"
          local install_rc=1
          if [ -n "$reload" ]; then
            "$acme" --home "$home" --install-cert -d "$domain" --ecc --key-file "$certdir/key.pem" --fullchain-file "$certdir/fullchain.pem" --reloadcmd "$reload"; install_rc=$?
          else
            "$acme" --home "$home" --install-cert -d "$domain" --ecc --key-file "$certdir/key.pem" --fullchain-file "$certdir/fullchain.pem"; install_rc=$?
          fi
          if [ "$install_rc" -ne 0 ] || [ ! -s "$certdir/fullchain.pem" ] || [ ! -s "$certdir/key.pem" ]; then
            echo "证书已签发，但部署到 $certdir 失败（退出码 $install_rc），不要当成已安装；证书原件在 $home 里，看上面 acme.sh 报错后重试部署。"
          else
            chmod 600 "$certdir/key.pem" 2>/dev/null || true
            echo "证书已签发并部署：$certdir/fullchain.pem 与 $certdir/key.pem；acme.sh 会按自己的续期任务自动续期并重新部署。"
          fi
        else
          echo "证书已签发，保存在 $home/$domain，尚未部署；以 root 运行可部署到 /etc/ssl/$domain。"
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
  printf '执行这一步吗？[y 执行 / 回车跳过 / q 结束向导]：'
  if ! IFS= read -r ans; then echo ""; return 2; fi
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
  wizard_step_tool "2/4 IP 信誉（联网查询）" "查出口 IP 信誉与地区判断；本机 IP 会发给外部数据源，隐私模式不生成报告链接。" ipquality; rc=$?
  [ "$rc" -eq 2 ] && return 0
  wizard_step_tool "3/4 三网回程（仅查线路）" "默认仅查线路不测速、不上传报告；需 root 下载临时环境，运行前会再确认。" tcpquality; rc=$?
  [ "$rc" -eq 2 ] && return 0
  wizard_step_tool "4/4 端口暴露（只读）" "看本机监听与未知端口；本机监听不等于公网放行，云安全组另算。" listeners; rc=$?
  [ "$rc" -eq 2 ] && return 0
  echo ""
  echo "新机验收向导走完。下一步建议：没配好的选首页 1 VPS新开机一条龙优化；要装面板去脚本合集常用 1（3x-ui）。"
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
    overview|firewall-check|listeners|failed-services|apt-diagnose|dns-cert|backup-local|nat-ipv6)
      _tool_run_inner "$@" ;;
    *)
      if declare -F state_mutation_lock >/dev/null 2>&1; then
        local _owned=0 _rc
        if [ -z "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ]; then
          state_mutation_lock || return 1
          _owned=1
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
    echo "$f_name：入口或动态依赖尚未完成安全验收；本版不自动运行。" >&2
    return 2
  fi
      if [ "$f_type" != "external" ]; then
        echo "$id 状态异常（$f_status 但类型不是 external），已拒绝执行。" >&2
        return 2
      fi
      # 无交互终端先拒绝：外部工具都要确认，拒绝理由以终端为准，
      # 不让 root/资源检查抢先给出与终端无关的理由（CI 非 root 实证）。
      if [ "$id" != "xui" ] && ! tool_is_tty; then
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
    echo "$f_name：入口或动态依赖尚未完成安全验收；本版不自动运行。" >&2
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
          step_fail2ban; return $? ;;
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
