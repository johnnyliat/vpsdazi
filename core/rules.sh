# shellcheck shell=bash
# 智能判断规则：证据触发，不套参数。每条输出一行：类别|标题|原因
# 类别：suggest=建议修改 ok=已经合适 later=暂不处理

plan_generate() {
  local level
  level=$(detect_support_level)

  case "$level" in
    supported) echo "ok|系统版本|${D_OS_PRETTY} 在优先支持范围，V0.1 只预览不执行" ;;
    ubuntu-untested) echo "later|系统版本|Ubuntu 尚未完成实机测试，V0.1 只体检和预览，不开放写入" ;;
    debian-untested) echo "later|系统版本|这个 Debian 版本尚未实测，V0.1 只体检和预览" ;;
    *) echo "later|系统版本|未识别为 Debian/Ubuntu，V0.1 只做只读体检" ;;
  esac

  if [ "$D_PROTECT_MODE" = "yes" ]; then
    echo "later|已有业务|检测到已有服务或配置来源不明，进入保护模式：先看清再动，不当空机器处理"
  else
    echo "ok|已有业务|未发现明显已有业务迹象；仍会按新机流程逐步确认，不直接覆盖"
  fi

  # 基础包：V0.1 不查包管理器细节，只给计划
  echo "suggest|系统更新与基础工具|沿用现有软件源预览升级，补齐 curl wget vim htop mtr-tiny ca-certificates gnupg tmux，缺什么补什么，不跨大版本、不自动重启"

  # 时区与同步分开判断
  if [ "$D_TIMEZONE" = "Asia/Shanghai" ]; then
    echo "ok|时区|已是 Asia/Shanghai，不重复修改"
  elif [ "$D_TIMEZONE" = "unknown" ]; then
    echo "later|时区|无法确认当前时区，先确认再决定是否设为 Asia/Shanghai"
  else
    echo "suggest|时区|当前 ${D_TIMEZONE}，建议设为 Asia/Shanghai，方便看日志对时间"
  fi
  case "$D_TIMESYNC" in
    yes) echo "ok|时间同步|系统时间已同步，保留现有同步服务" ;;
    no) echo "suggest|时间同步|时间未同步，建议检查现有同步服务，不另装一套" ;;
    *) echo "later|时间同步|无法确认同步状态，先确认再处理" ;;
  esac

  # 日志按磁盘分档，只限额不盲删
  echo "suggest|系统日志|按磁盘大小给 journald 设上限（小盘 64M 起，大盘最高 512M），只写配置片段，不默认删旧日志；3x-ui/Docker 日志另查"

  # Swap/ZRAM：看证据
  if [ "$D_ZRAM" = "yes" ]; then
    echo "ok|内存保护|已启用 ZRAM，评估合理就保留，不叠加第二种机制"
  elif [ "$D_SWAP_MB" != "unknown" ] && [ "$D_SWAP_MB" -gt 0 ] 2>/dev/null; then
    echo "ok|内存保护|已有 ${D_SWAP_MB} MB Swap，先评估是否合理，不重复创建"
  elif [ "$D_OOM_COUNT" != "unknown" ] && [ "$D_OOM_COUNT" -gt 0 ] 2>/dev/null; then
    echo "suggest|内存保护|没有 Swap 且有 OOM 记录，建议结合内存和磁盘余量配置内存兜底"
  elif [ "$D_MEM_MB" != "unknown" ] && [ "$D_MEM_MB" -le 1024 ] 2>/dev/null; then
    echo "suggest|内存保护|内存较小且没有 Swap，建议优先评估 ZRAM，避免程序被系统杀掉"
  else
    echo "later|内存保护|暂无明显内存压力证据，保持现状；有 OOM 或卡顿时再评估"
  fi

  # BBR
  if [ "$D_BBR" = "bbr" ]; then
    echo "ok|网络拥塞控制|已启用 BBR，保持现状，不重复修改"
  elif [ "$D_BBR" = "unknown" ]; then
    echo "later|网络拥塞控制|无法确认当前算法，先确认内核支持再决定"
  else
    echo "suggest|网络拥塞控制|当前 ${D_BBR}，如内核支持可启用原生 BBR；不换内核、不套几十条参数"
  fi
  echo "later|tcpfit 进阶调优|专项工具不默认运行；有明确网络瓶颈时在工具箱里单独使用，避免和内置调优叠加"
  echo "later|WARP 出口|会改变 VPS 出口，独立管理，不默认安装"

  # SSH
  if [ "$D_SSH_PORTS" = "unknown" ]; then
    echo "later|SSH 登录|无法确认 SSH 实际监听端口，先确认入口，绝不猜端口改防火墙"
  else
    echo "ok|SSH 登录|实际监听端口 ${D_SSH_PORTS} 已识别；默认保留端口，改端口由你指定并第二终端验证"
  fi
  case "$D_SSH_PASSWORD" in
    yes) echo "suggest|SSH 认证|密码登录开着，建议配公钥并验证成功后再考虑关闭密码；不要粘贴私钥到服务器" ;;
    no) echo "ok|SSH 认证|密码登录已关闭，确认公钥可用即可" ;;
    *) echo "later|SSH 认证|无法确认认证方式，先确认再决定是否加固" ;;
  esac

  # 防火墙
  case "$D_FW" in
    ufw-active) echo "ok|防火墙|UFW 已启用；验收要结合实际监听和 Docker 发布，不能只看状态" ;;
    ufw-inactive) echo "suggest|防火墙|UFW 已安装未启用，建议先放行 SSH 再启用最小入站策略，不默认开 80/443" ;;
    nftables|iptables) echo "later|防火墙|已有 ${D_FW} 规则，先分析不直接覆盖，避免和现有业务冲突" ;;
    none-detected) echo "suggest|防火墙|未检测到防火墙，建议在确认 SSH 入口和云安全组后配置最小入站策略" ;;
    *) echo "later|防火墙|防火墙状态无法确认，先确认再处理" ;;
  esac
  if [ "$D_HAS_DOCKER" = "yes" ]; then
    echo "later|Docker 端口|Docker 发布端口可能绕过 UFW 常规规则，需单独检查容器实际暴露"
  fi

  # Fail2ban 看风险
  if [ "$D_SSH_PASSWORD" = "yes" ]; then
    echo "suggest|Fail2ban|公网 SSH 允许密码登录，建议启用 SSH 防护并同步真实端口"
  elif [ "$D_SSH_PASSWORD" = "no" ]; then
    echo "later|Fail2ban|已关闭密码登录，Fail2ban 作为可选补充，不强装"
  else
    echo "later|Fail2ban|认证方式未确认，先确认风险再决定"
  fi

  # 磁盘与 inode
  if [ "$D_DISK_USED_PCT" != "unknown" ] && [ "$D_DISK_USED_PCT" -ge 85 ] 2>/dev/null; then
    echo "suggest|磁盘空间|系统盘已用 ${D_DISK_USED_PCT}%，先查大目录和日志，只看不删"
  else
    echo "ok|磁盘空间|系统盘已用率 ${D_DISK_USED_PCT}（%），暂无明显空间压力；无法确认时不下结论"
  fi
  if [ "$D_INODE_USED_PCT" != "unknown" ] && [ "$D_INODE_USED_PCT" -ge 85 ] 2>/dev/null; then
    echo "suggest|inode|inode 已用 ${D_INODE_USED_PCT}%，空间还有也可能写不了文件，先查小文件堆积"
  fi
  if [ "$D_FAILED_SERVICES" != "unknown" ] && [ "$D_FAILED_SERVICES" -gt 0 ] 2>/dev/null; then
    echo "suggest|失败服务|有 ${D_FAILED_SERVICES} 个服务启动失败，先看日志确认影响"
  fi
  if [ "$D_REBOOT_REQUIRED" = "yes" ]; then
    echo "later|待重启|有更新等待重启生效，选你方便的时间重启并复查服务"
  fi

  # 3x-ui
  if [ "$D_HAS_3XUI" = "yes" ]; then
    echo "ok|3x-ui|已检测到 3x-ui，不重复安装；面板端口和业务端口分开检查"
  else
    echo "later|3x-ui|未检测到 3x-ui，基础配置完成后再按需安装，不默认安装"
  fi
}
