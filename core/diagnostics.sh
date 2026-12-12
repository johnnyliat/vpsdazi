# shellcheck shell=bash
# 按症状排查：只读决策树。每次回答四件事：
# 查到了什么 / 是什么意思 / 要不要管 / 下一步。证据不足不乱诊断。

diag_print() {
  echo "结论：$3"
  echo "证据（查到了什么）：$1"
  echo "影响（是什么意思）：$2"
  echo "要不要管：$3"
  echo "下一步：$4"
}

diagnose() {
  local symptom="$1"
  detect_collect
  case "$symptom" in
    slow|变慢|机器变慢)
      echo "== 机器变慢 =="
      echo "排查顺序：CPU 和负载 → 内存和 OOM（内存不够时系统杀进程）→ 磁盘 → 服务 → 网络"
      diag_print "负载 ${D_LOAD}，内存可用 ${D_MEM_AVAIL_MB} MB，OOM 记录 ${D_OOM_COUNT}，磁盘已用 ${D_DISK_USED_PCT}%" \
        "负载高说明排队等 CPU；可用内存低加 OOM 说明内存真不够；单看空闲内存不能下结论" \
        "有 OOM 或磁盘超过 85% 就要管；都没有先观察，不要乱改参数" \
        "工具箱 01 看资源占用找大进程；确认瓶颈后再决定加内存兜底还是限服务"
      ;;
    disk|硬盘满|磁盘满)
      echo "== 硬盘空间不足 =="
      echo "排查顺序：磁盘和 inode（文件数量上限）→ 最大目录 → 日志 → 数据库 → 容器"
      diag_print "磁盘已用 ${D_DISK_USED_PCT}%，inode 已用 ${D_INODE_USED_PCT}%，日志约 ${D_JOURNAL_MB} MB" \
        "磁盘满是空间不够；inode 满是小文件太多，空间还有也写不了" \
        "超过 85% 要管；先查清谁占的，只看不删" \
        "工具箱 01 用 ncdu 查大目录；确认是日志还是业务数据再处理"
      ;;
    panel|面板打不开|3x-ui)
      echo "== 3x-ui 面板打不开 =="
      echo "排查顺序：服务在不在 → 监听地址 → 本机端口 → 防火墙 → 域名和证书"
      diag_print "3x-ui 检测：${D_HAS_3XUI}，监听端口：${D_LISTENERS}，防火墙：${D_FW}" \
        "只监听 127.0.0.1 表示只能本机或隧道访问，公网直达打不开不一定是坏了；监听 0.0.0.0 才是对外" \
        "服务没起或端口没监听要管；仅本机监听且你用隧道则可能正常" \
        "先确认面板服务状态和监听地址，再查防火墙和云安全组，最后查域名证书"
      ;;
    line|线路慢|晚上慢)
      echo "== 线路变慢 =="
      echo "排查顺序：到指定目标延迟 → 丢包 → 路由路径 → 三网回程"
      diag_print "本机拥塞控制 ${D_BBR}，DNS ${D_DNS}；V0.1 不做外网测速" \
        "本机参数正常不等于线路好；晚上慢常见于高峰拥塞，单次测试不能代表全天" \
        "持续多时段都慢才值得换线路或调优；先测再改" \
        "工具箱 03 先仅查线路模式看三网回程，再决定要不要测速或 tcpfit"
      ;;
    ssh|SSH登不上|登录)
      echo "== SSH 无法登录 =="
      echo "排查顺序：服务监听 → 网络入口和云安全组 → 防火墙 → 认证日志"
      diag_print "SSH 监听端口 ${D_SSH_PORTS}，密码登录 ${D_SSH_PASSWORD}，防火墙 ${D_FW}" \
        "端口对不上、云安全组没放行、密码被关、被 Fail2ban 封，表现都像登不上，要分开查" \
        "先别反复改配置；保留现有连接，用服务商控制台确认入口" \
        "核对你连接用的端口和本机监听是否一致，再查云安全组和认证日志"
      ;;
    ipv6|IPv6不通)
      echo "== IPv6 不通 =="
      echo "排查顺序：地址 → 默认路由 → DNS → 防火墙 → 外部连通性"
      diag_print "本机 IPv6 地址检测：${D_IPV6}，DNS ${D_DNS}" \
        "有地址不等于能出网；没有地址可能是服务商没分配，无法确认时不要乱改" \
        "业务不用 IPv6 可以先不管；要用再逐项查" \
        "先确认服务商是否分配 IPv6，再查路由和防火墙的 IPv6 规则"
      ;;
    reboot|重启后|服务没起来)
      echo "== 重启后服务没起来 =="
      echo "排查顺序：失败服务 → 日志 → 配置 → 资源 → 依赖顺序"
      diag_print "失败服务 ${D_FAILED_SERVICES} 个，待重启标记 ${D_REBOOT_REQUIRED}" \
        "服务没自启、配置错误、资源不够、依赖没就绪，都会导致没起来" \
        "有失败服务要看是哪个、影响什么业务，不要一键全重启" \
        "工具箱 01 看失败服务，先读该服务日志再决定"
      ;;
    oom|OOM|被杀)
      echo "== 经常 OOM =="
      echo "排查顺序：OOM 记录 → 哪个进程吃内存 → 内存限制 → Swap/ZRAM → 业务调整"
      diag_print "内存 ${D_MEM_MB} MB，可用 ${D_MEM_AVAIL_MB} MB，Swap ${D_SWAP_MB} MB，ZRAM ${D_ZRAM}，OOM 记录 ${D_OOM_COUNT}" \
        "OOM 是内存不够时系统杀进程保命；加 Swap 是兜底，不能解决程序本身吃内存" \
        "有 OOM 记录要管；先找大进程再决定兜底还是限资源" \
        "工具箱 01 看资源占用，07 看 Swap/ZRAM 说明"
      ;;
    *)
      echo "不认识的症状：$symptom"
      echo "可选：slow disk panel line ssh ipv6 reboot oom"
      echo "也可以直接运行 vpsdazi 选 3 按菜单排查。"
      return 2
      ;;
  esac
}
