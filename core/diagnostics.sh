# shellcheck shell=bash
# 按症状排查：只读决策树。每次回答四件事：
# 发现的线索 / 可能原因 / 要不要管 / 下一步。
# 线索不等于根因：证据不足明说无法确认，不下过度确定的结论。

# detect 英文状态值转中文（本文件先于 ui.sh 加载，自带小转换，
# 不把 yes/no/unknown/confirmed/ufw-active 原样刷给用户）
diag_zh_yes_no() {
  case "${1:-unknown}" in
    yes) echo "是" ;; no) echo "否" ;; *) echo "无法确认" ;;
  esac
}
diag_zh_on_off() {
  case "${1:-unknown}" in
    yes) echo "开" ;; no) echo "关" ;; *) echo "无法确认" ;;
  esac
}
diag_zh_value() {
  case "${1:-unknown}" in
    unknown|"") echo "无法确认" ;;
    none) echo "无" ;;
    present) echo "有" ;;
    active) echo "运行中" ;;
    inactive) echo "未运行" ;;
    absent) echo "未安装" ;;
    deny) echo "拒绝" ;;
    allow) echo "放行" ;;
    reject) echo "拒绝并回复" ;;
    file) echo "文件" ;;
    partition) echo "分区" ;;
    ufw-active) echo "UFW 已启用" ;;
    ufw-inactive) echo "UFW 未启用" ;;
    ufw-unknown) echo "UFW 状态无法确认" ;;
    none-detected) echo "未检测到" ;;
    confirmed) echo "已确认（多处证据一致）" ;;
    partial) echo "部分确认（只有一类证据）" ;;
    yes) echo "是" ;;
    no) echo "否" ;;
    *) echo "$1" ;;
  esac
}

diag_print() {
  if declare -F ui_section >/dev/null 2>&1; then ui_section "发现的线索：$1"; else echo "发现的线索：$1"; fi
  echo "可能原因：$2"
  if declare -F ui_notice >/dev/null 2>&1; then ui_notice "要不要管：$3"; else echo "要不要管：$3"; fi
  if declare -F ui_success >/dev/null 2>&1; then ui_success "下一步：$4"; else echo "下一步：$4"; fi
}
# 排查结尾直达推荐工具：交互终端确认后打开说明卡/工具，非交互只提示
diag_recommend() {
  local tool="$1" label="$2"
  [ -n "$tool" ] || return 0
  echo "推荐工具：$label（$tool）"
  if [ -t 0 ] && [ -t 1 ] && declare -F confirm_yes >/dev/null 2>&1 && declare -F tool_run >/dev/null 2>&1; then
    if confirm_yes "现在打开 $label 吗？"; then tool_run "$tool" || true; fi
  else
    echo "打开方式：vpsdazi run $tool（或VPS 常用脚本大合集里选它）"
  fi
}

diagnose() {
  local symptom="$1"
  detect_collect
  # 新检测字段兜底，set -u 安全
  local ssh_conf="${D_SSH_PORTS_CONFIDENCE:-unknown}"
  local ssh_session="${D_SSH_SESSION_PORT:-unknown}"
  local fail2ban="${D_FAIL2BAN:-unknown}"
  local ipv6_global="${D_IPV6_GLOBAL:-unknown}"
  local ipv6_route="${D_IPV6_ROUTE:-unknown}"
  local listener_detail="${D_LISTENER_DETAIL:-}"
  local docker_pub="${D_DOCKER_PUBLISHED:-unknown}"
  case "$symptom" in
    slow|变慢|机器变慢)
      echo "== 机器变慢 =="
      echo "排查顺序：CPU 和负载 → 内存和 OOM（内存不够时系统杀进程）→ 磁盘 → 服务 → 网络"
      diag_print "负载 $(diag_zh_value "${D_LOAD:-unknown}")，内存可用 $(diag_zh_value "${D_MEM_AVAIL_MB:-unknown}") MB，OOM 记录 $(diag_zh_value "${D_OOM_COUNT:-unknown}")，磁盘已用 $(diag_zh_value "${D_DISK_USED_PCT:-unknown}")%，失败服务 $(diag_zh_value "${D_FAILED_SERVICES:-unknown}") 个" \
        "负载高可能是在排队等 CPU，也可能在等磁盘；可用内存低加 OOM 记录，内存不够的可能性才比较大。单看空闲内存或单次负载，不能确定根因" \
        "有 OOM 记录或磁盘超过 85%，建议管；都没有的话先观察一阵，不要一上来乱改参数" \
        "常用脚本大合集 11「系统状态与磁盘」看资源占用找大进程（htop/概览）；确认瓶颈在哪，再决定加内存兜底还是限制某个服务"
      ;;
    disk|硬盘满|磁盘满)
      echo "== 硬盘空间不足 =="
      echo "排查顺序：磁盘和 inode（文件数量上限）→ 最大目录 → 日志 → 数据库 → 容器"
      diag_print "磁盘已用 $(diag_zh_value "${D_DISK_USED_PCT:-unknown}")%，可用约 $(diag_zh_value "${D_DISK_FREE_GB:-unknown}") GB，inode 已用 $(diag_zh_value "${D_INODE_USED_PCT:-unknown}")%，系统日志约 $(diag_zh_value "${D_JOURNAL_MB:-unknown}") MB（上限 $(diag_zh_value "${D_JOURNAL_LIMIT:-unknown}")）" \
        "磁盘满是空间不够；inode 满是小文件太多，空间还有也写不了。日志只是常见嫌疑之一，数据库、容器、备份也可能占大头，仅凭总占用定不了是谁" \
        "超过 85% 建议管；先查清谁占的，只看不删，确认不是业务数据再处理" \
        "常用脚本大合集 11「系统状态与磁盘」用 ncdu 查大目录；分清是日志还是业务数据，再决定清理还是扩容"
      ;;
    panel|面板打不开|3x-ui)
      echo "== 3x-ui 面板打不开 =="
      echo "排查顺序：服务在不在 → 监听地址和进程 → 本机端口 → 防火墙与云安全组 → 域名和证书"
      local panel_lines=""
      if [ -n "$listener_detail" ] && [ "$listener_detail" != "unknown" ]; then
        panel_lines=$(printf '%s\n' "$listener_detail" | grep -iE 'x-ui|xray' || true)
      fi
      if [ -n "$panel_lines" ]; then
        panel_lines=$(printf '%s' "$panel_lines" | paste -sd';' -)
      else
        panel_lines="监听详情里没找到 x-ui/xray 进程（可能没运行，也可能进程名看不到，无法确认）"
      fi
      diag_print "3x-ui 检测：$(diag_zh_yes_no "${D_HAS_3XUI:-unknown}")，监听详情：${panel_lines}，防火墙 $(diag_zh_value "${D_FW:-unknown}")（规则 $(diag_zh_value "${D_FW_RULES:-unknown}") 条），Docker 发布端口 $(diag_zh_value "$docker_pub")" \
        "只监听 127.0.0.1 表示只能本机或隧道访问，公网打不开不一定是坏了；x-ui 进程监听的是面板候选、xray 进程是业务端口，两者混淆也会像打不开。服务没起、防火墙或云安全组没放行、域名证书问题，表现都类似" \
        "服务没起或面板端口没监听，建议管；仅本机监听且你本来就用隧道访问，可能正常，先别乱改" \
        "先确认面板服务状态和监听地址，再查防火墙和云安全组，最后查域名证书；外部可达从你电脑实际连接验证"
      ;;
    line|线路慢|晚上慢)
      echo "== 线路变慢 =="
      echo "排查顺序：到指定目标延迟 → 丢包 → 路由路径 → 三网回程"
      diag_print "本机拥塞控制 $(diag_zh_value "${D_BBR:-unknown}")（内核支持 BBR：$(diag_zh_yes_no "${D_BBR_AVAILABLE:-unknown}")），DNS $(diag_zh_value "${D_DNS:-unknown}")，IPv6 全局地址 $(diag_zh_yes_no "$ipv6_global")、默认路由 $(diag_zh_yes_no "$ipv6_route")，IPv4 优先设置 $(diag_zh_yes_no "${D_GAI_IPV4_PREF:-unknown}")；本机检查不做外网测速，没有线路实测数据" \
        "本机参数正常不等于线路好；晚上慢常见于高峰拥塞，也可能是回程绕路或目标站本身慢。双栈机器若 IPv6 有地址没路由、程序却优先走 IPv6，会先等超时再回退 IPv4，看起来像卡顿；方向是查 gai.conf 地址选择（precedence ::ffff:0:0/96 100 让 IPv4 优先），搭子只给线索不自动改。没有多时段实测，定不了根因" \
        "持续多时段都慢，才值得考虑换线路或调优；先测再改，单次测试不能代表全天" \
        "常用脚本大合集 12「网络检测与测速」先用 TcpQuality 仅查线路模式看三网回程，再决定要不要测速或用 tcpfit"
      ;;
    ssh|SSH登不上|登录)
      echo "== SSH 无法登录 =="
      echo "排查顺序：服务监听 → 网络入口和云安全组 → 防火墙 → 认证方式与封禁记录"
      diag_print "SSH 监听端口 $(diag_zh_value "${D_SSH_PORTS:-unknown}")（证据 $(diag_zh_value "$ssh_conf")，当前会话端口 $(diag_zh_value "$ssh_session")），密码登录 $(diag_zh_on_off "${D_SSH_PASSWORD:-unknown}")，公钥登录 $(diag_zh_on_off "${D_SSH_PUBKEY:-unknown}")，防火墙 $(diag_zh_value "${D_FW:-unknown}")，Fail2ban $(diag_zh_value "$fail2ban")" \
        "连接端口和监听对不上、云安全组没放行、密码登录已被关、被 Fail2ban 封，表现都像登不上，要分开查。端口证据无法确认时，本机连真实端口都无法确认，更不能猜" \
        "先别反复改配置，也别关掉现有连接；保留现有会话，用服务商控制台确认入口" \
        "核对你连接用的端口和本机监听是否一致，再查云安全组、防火墙放行和认证日志"
      ;;
    ipv6|IPv6不通)
      echo "== IPv6 不通 =="
      echo "排查顺序：全局地址 → 默认路由 → DNS → 防火墙 → 外部连通性"
      local ipv6_hint
      if [ "$ipv6_global" = "yes" ] && [ "$ipv6_route" = "no" ]; then
        ipv6_hint="有地址没默认路由，常见于服务商没给网关或路由没配好，出网大概率不通"
      elif [ "$ipv6_global" = "no" ]; then
        ipv6_hint="没有全局地址，可能是服务商没分配，也可能是系统没启用，仅凭本机定不了是哪种"
      elif [ "$ipv6_global" = "yes" ] && [ "$ipv6_route" = "yes" ]; then
        ipv6_hint="地址和路由都在，本机这一段看起来齐了，问题可能在防火墙、DNS 或外部路径"
      else
        ipv6_hint="地址或路由状态无法确认，先拿到确切状态再判断"
      fi
      diag_print "IPv6 全局地址 $(diag_zh_yes_no "$ipv6_global")，默认路由 $(diag_zh_yes_no "$ipv6_route")，DNS $(diag_zh_value "${D_DNS:-unknown}")，防火墙 $(diag_zh_value "${D_FW:-unknown}")" \
        "有地址不等于能出网，还要有默认路由；${ipv6_hint}。IPv4 能通也不能证明 IPv6 能通" \
        "业务不用 IPv6 可以先不管；要用再逐项查，不要为了 IPv6 乱改现有网络" \
        "先确认服务商是否分配 IPv6 和网关，再查路由、防火墙的 IPv6 规则，最后从外部实际连接验证"
      ;;
    reboot|重启后|服务没起来)
      echo "== 重启后服务没起来 =="
      echo "排查顺序：失败服务 → 该服务日志 → 配置 → 资源 → 依赖顺序"
      diag_print "失败服务 $(diag_zh_value "${D_FAILED_SERVICES:-unknown}") 个，待重启 $(diag_zh_yes_no "${D_REBOOT_REQUIRED:-unknown}")，内存可用 $(diag_zh_value "${D_MEM_AVAIL_MB:-unknown}") MB，磁盘已用 $(diag_zh_value "${D_DISK_USED_PCT:-unknown}")%" \
        "服务没设自启、配置有错、资源不够、依赖的服务没就绪，都会导致没起来；失败个数只是线索，具体是哪个、为什么，要看该服务日志" \
        "有失败服务先看是哪个、影响什么业务，不要一键全重启，也不要盲目重装" \
        "常用脚本大合集 11「系统状态与磁盘」看失败服务，先读该服务日志再决定是改配置、补依赖还是手动启动"
      ;;
    oom|OOM|被杀)
      echo "== 经常 OOM =="
      echo "排查顺序：OOM 记录 → 哪个进程吃内存 → 内存限制 → Swap/ZRAM → 业务调整"
      diag_print "内存 $(diag_zh_value "${D_MEM_MB:-unknown}") MB，可用 $(diag_zh_value "${D_MEM_AVAIL_MB:-unknown}") MB，Swap $(diag_zh_value "${D_SWAP_MB:-unknown}") MB（类型 $(diag_zh_value "${D_SWAP_DETAIL:-unknown}")），ZRAM $(diag_zh_yes_no "${D_ZRAM:-unknown}")，OOM 记录 $(diag_zh_value "${D_OOM_COUNT:-unknown}")" \
        "OOM 是内存不够时系统杀进程保命；可能是某个程序本身吃内存，也可能是总量确实不够。加 Swap/ZRAM 只是兜底，不能解决程序本身的问题" \
        "有 OOM 记录建议管；先找大进程，再决定加兜底还是限制资源" \
        "常用脚本大合集 11「系统状态与磁盘」看资源占用，16「内存与网络调优」看 Swap/ZRAM 说明；VPS 新机一条龙优化也会按证据评估内存兜底"
      ;;
    *)
      echo "不认识的症状：$symptom"
      echo "可选：slow disk panel line ssh ipv6 reboot oom"
      echo "也可以直接运行 vpsdazi，选 2 VPS 常用脚本大合集找对应工具；排查状态用 vpsdazi doctor。"
      return 2
      ;;
  esac
  case "$symptom" in
    slow|变慢|机器变慢) diag_recommend overview "本机概览" ;;
    disk|硬盘满|磁盘满) diag_recommend ncdu "查大目录 ncdu" ;;
    panel|面板打不开|3x-ui) diag_recommend xui "3x-ui 管理中心" ;;
    line|线路慢|晚上慢) diag_recommend tcpquality "测三网线路" ;;
    ssh|SSH登不上|登录) diag_recommend firewall-check "防火墙检查" ;;
    ipv6|IPv6不通) diag_recommend nat-ipv6 "NAT/IPv6 诊断" ;;
    reboot|重启后|服务没起来) diag_recommend failed-services "失败服务" ;;
    oom|OOM|被杀) diag_recommend overview "本机概览" ;;
  esac
}
