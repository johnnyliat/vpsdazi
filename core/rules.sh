# shellcheck shell=bash
# 智能判断规则：证据触发，不套参数。每条输出一行：类别|标题|原因
# 类别：suggest=建议进一步处理 ok=已符合要求 later=需要检查（暂不处理）
# 没有证据就不固定输出建议；证据不足写 later，不猜。

plan_generate() {
  local level
  level=$(detect_support_level)

  # 新检测字段统一兜底，set -u 安全
  local pkg_missing="${D_PKG_MISSING:-unknown}"
  local journal_limit="${D_JOURNAL_LIMIT:-unknown}"
  local journal_mb="${D_JOURNAL_MB:-unknown}"
  local ssh_conf="${D_SSH_PORTS_CONFIDENCE:-unknown}"
  local fw_rules="${D_FW_RULES:-unknown}"
  local fw_default="${D_FW_DEFAULT_IN:-unknown}"
  local docker_pub="${D_DOCKER_PUBLISHED:-unknown}"
  local ipv6_global="${D_IPV6_GLOBAL:-unknown}"
  local ipv6_route="${D_IPV6_ROUTE:-unknown}"
  local fail2ban="${D_FAIL2BAN:-unknown}"
  local bbr_avail="${D_BBR_AVAILABLE:-unknown}"
  local swap_detail="${D_SWAP_DETAIL:-unknown}"
  local timesync_svc="${D_TIMESYNC_SERVICE:-unknown}"
  local unknown_listeners="${D_UNKNOWN_LISTENERS:-unknown}"
  local protect_reasons="${D_PROTECT_REASONS:-unknown}"
  local disk_free="${D_DISK_FREE_GB:-unknown}"

  case "$level" in
    supported) echo "ok|系统版本|${D_OS_PRETTY:-未知系统} 在正式支持范围（Debian 12/13），可执行一条龙，执行前先给方案并确认" ;;
    ubuntu-untested) echo "later|系统版本|Ubuntu 可体检、看方案、用工具箱；一条龙写入待真机实测后再开放，本次只预览不写入" ;;
    debian-untested) echo "later|系统版本|这个 Debian 版本尚未实测，只体检和预览，不开放写入" ;;
    *) echo "later|系统版本|未识别为 Debian/Ubuntu，只做只读体检，不写入" ;;
  esac

  if [ "${D_PROTECT_MODE:-no}" = "yes" ]; then
    if [ "$protect_reasons" != "unknown" ] && [ "$protect_reasons" != "none" ]; then
      echo "later|已有业务|检测到已有业务（${protect_reasons}），进入保护模式：先看清再动，危险步骤额外确认，不当空机器处理"
    else
      echo "later|已有业务|检测到已有服务或配置来源不明，进入保护模式：先看清再动，不当空机器处理"
    fi
  else
    echo "ok|已有业务|未发现明显已有业务迹象；仍会按新机流程逐步确认，不直接覆盖"
  fi

  if [ "${D_CLOUD_INIT_RUNNING:-unknown}" = "yes" ]; then
    echo "later|cloud-init|cloud-init 还在运行，等它完成再执行写入，避免和开机初始化互相覆盖"
  fi
  if [ "${D_APT_BUSY:-unknown}" = "yes" ]; then
    echo "later|软件包管理器|apt/dpkg 正被占用，等占用结束再装包，不要强行删锁文件"
  fi

  # 基础包：只在确实缺包时建议补齐，不固定建议
  case "$pkg_missing" in
    none) echo "ok|基础工具|基础工具齐全（curl wget vim htop mtr-tiny ca-certificates gnupg tmux），不重复安装" ;;
    unknown) echo "later|基础工具|无法确认缺哪些基础工具，先确认再决定装什么" ;;
    *) echo "suggest|基础工具|缺少 ${pkg_missing}，建议只补缺的（先更新软件源索引再安装，不跨大版本、不自动重启）" ;;
  esac

  # 时区与同步分开判断
  if [ "${D_TIMEZONE:-unknown}" = "Asia/Shanghai" ]; then
    echo "ok|时区|已是 Asia/Shanghai，不重复修改"
  elif [ "${D_TIMEZONE:-unknown}" = "unknown" ]; then
    echo "later|时区|无法确认当前时区，先确认再决定是否设为 Asia/Shanghai"
  else
    echo "suggest|时区|当前 ${D_TIMEZONE}，建议设为 Asia/Shanghai，方便看日志对时间"
  fi
  case "${D_TIMESYNC:-unknown}" in
    yes) echo "ok|时间同步|系统时间已同步（服务 ${timesync_svc}），保留现有同步服务" ;;
    no)
      case "$timesync_svc" in
        chrony|ntpd) echo "suggest|时间同步|时间未同步且已有 ${timesync_svc}，建议检查现有服务，不另装一套" ;;
        systemd-timesyncd|none) echo "suggest|时间同步|时间未同步，建议开启系统时间同步" ;;
        *) echo "later|时间同步|时间未同步但无法确认现有同步服务，先确认再处理" ;;
      esac
      ;;
    *) echo "later|时间同步|无法确认同步状态，先确认再处理" ;;
  esac

  # 日志：只在没设上限或占用明显大时建议，不固定输出
  local journal_big=no
  if [ "$journal_mb" != "unknown" ] && [ "$journal_mb" -ge 512 ] 2>/dev/null; then
    journal_big=yes
  fi
  if [ "$journal_limit" = "unset" ]; then
    echo "suggest|系统日志|journal 没设上限（当前约 ${journal_mb} MB），建议按磁盘大小设上限（小盘 64M 起，大盘最高 512M），只写配置片段，不默认删旧日志"
  elif [ "$journal_big" = "yes" ]; then
    echo "suggest|系统日志|journal 占用约 ${journal_mb} MB 偏大（当前上限 ${journal_limit}），建议确认上限是否生效并查大日志来源，只限额不盲删；3x-ui/Docker 日志另查"
  elif [ "$journal_limit" = "unknown" ]; then
    echo "later|系统日志|无法确认 journal 当前上限，先确认再决定是否调整"
  else
    echo "ok|系统日志|journal 已有上限 ${journal_limit}，当前约 ${journal_mb} MB，不重复修改"
  fi

  # Swap/ZRAM：看证据。已有合理兜底保留；容器改不了；内存大且无 OOM 保持现状
  local is_container=no
  case "${D_VIRT:-unknown}" in
    lxc|docker|openvz) is_container=yes ;;
  esac
  if [ "${D_ZRAM:-unknown}" = "yes" ] || [ "$swap_detail" = "zram" ] || [ "$swap_detail" = "mixed" ]; then
    echo "ok|内存保护|已启用 ZRAM（类型 ${swap_detail}），评估合理就保留，不叠加第二种机制"
  elif [ "${D_SWAP_MB:-unknown}" != "unknown" ] && [ "${D_SWAP_MB:-0}" -gt 0 ] 2>/dev/null; then
    echo "ok|内存保护|已有 ${D_SWAP_MB} MB Swap（类型 ${swap_detail}），先评估是否合理，不重复创建"
  elif [ "$is_container" = "yes" ]; then
    echo "later|内存保护|这是容器（${D_VIRT}），Swap/ZRAM 通常由宿主机决定，本机改不了，保持现状"
  elif [ "${D_OOM_COUNT:-unknown}" != "unknown" ] && [ "${D_OOM_COUNT:-0}" -gt 0 ] 2>/dev/null; then
    echo "suggest|内存保护|没有 Swap 且有 OOM 记录，建议结合内存和磁盘余量配置内存兜底（小内存优先 ZRAM）"
  elif [ "${D_MEM_MB:-unknown}" != "unknown" ] && [ "${D_MEM_MB:-0}" -le 2048 ] 2>/dev/null; then
    echo "suggest|内存保护|内存较小且没有 Swap，建议优先评估 ZRAM，避免程序被系统杀掉"
  elif [ "${D_MEM_MB:-unknown}" = "unknown" ] || [ "${D_SWAP_MB:-unknown}" = "unknown" ]; then
    echo "later|内存保护|无法确认内存或 Swap 状态，先确认再决定"
  else
    echo "later|内存保护|暂无明显内存压力证据（内存较充足、无 OOM 记录），保持现状；有 OOM 或卡顿时再评估"
  fi

  # BBR：已开保留；内核不支持不换内核；无法确认不猜
  if [ "${D_BBR:-unknown}" = "bbr" ]; then
    echo "ok|网络拥塞控制|已启用 BBR，保持现状，不重复修改"
  elif [ "$is_container" = "yes" ]; then
    echo "later|网络拥塞控制|容器里拥塞控制通常由宿主机决定，本机改不了，保持现状"
  elif [ "${D_BBR:-unknown}" = "unknown" ]; then
    echo "later|网络拥塞控制|无法确认当前算法，先确认再决定"
  elif [ "$bbr_avail" = "yes" ]; then
    echo "suggest|网络拥塞控制|当前 ${D_BBR} 且内核支持 BBR，建议启用原生 BBR；不换内核、不套几十条参数"
  elif [ "$bbr_avail" = "no" ]; then
    echo "later|网络拥塞控制|当前 ${D_BBR}，内核不支持原生 BBR，不为它换内核，保持现状"
  else
    echo "later|网络拥塞控制|当前 ${D_BBR}，无法确认内核是否支持 BBR，先确认再决定"
  fi

  # SSH 端口：置信度 unknown 绝不猜；partial 需先核对
  if [ "${D_SSH_PORTS:-unknown}" = "unknown" ] || [ "$ssh_conf" = "unknown" ]; then
    echo "later|SSH 登录|无法确认 SSH 实际监听端口（证据不足或冲突），先确认入口，绝不猜端口改防火墙"
  elif [ "$ssh_conf" = "partial" ]; then
    echo "later|SSH 登录|SSH 端口 ${D_SSH_PORTS} 只有一类证据，启用防火墙或改 SSH 前请先核对这个端口确实能登录"
  else
    echo "ok|SSH 登录|实际监听端口 ${D_SSH_PORTS} 已确认（多处证据一致）；默认保留端口，改端口由你指定并第二终端验证"
  fi
  case "${D_SSH_PASSWORD:-unknown}" in
    yes)
      if [ "${D_SSH_PUBKEY:-unknown}" = "yes" ]; then
        echo "suggest|SSH 认证|密码登录开着且已有公钥，建议第二终端验证公钥登录成功后，再考虑关闭密码"
      else
        echo "suggest|SSH 认证|密码登录开着，建议配公钥并验证成功后再考虑关闭密码；不要粘贴私钥到服务器"
      fi
      ;;
    no) echo "ok|SSH 认证|密码登录已关闭，确认公钥可用即可" ;;
    *) echo "later|SSH 认证|无法确认认证方式，先确认再决定是否加固" ;;
  esac

  # 防火墙：UFW 未启用才建议启用；已有规则结合 Docker 一起看，不覆盖
  case "${D_FW:-unknown}" in
    ufw-active)
      if [ "$fw_default" = "allow" ]; then
        echo "suggest|防火墙|UFW 已启用（规则 ${fw_rules} 条）但入站默认放行，建议先确认 SSH 已放行，再改为默认拒绝入站"
      else
        echo "ok|防火墙|UFW 已启用（规则 ${fw_rules} 条，入站默认 ${fw_default}）；验收要结合实际监听和 Docker 发布，不能只看状态"
      fi
      ;;
    ufw-inactive)
      if [ "$ssh_conf" = "unknown" ] || [ "${D_SSH_PORTS:-unknown}" = "unknown" ]; then
        echo "later|防火墙|UFW 已安装未启用，但 SSH 端口无法确认，先确认 SSH 入口再启用，顺序不能反，否则可能把自己关在门外"
      else
        echo "suggest|防火墙|UFW 已安装未启用，建议先放行 SSH 端口 ${D_SSH_PORTS} 再启用最小入站策略，不默认开 80/443"
      fi
      ;;
    nftables|iptables)
      echo "later|防火墙|已有 ${D_FW} 规则（${fw_rules} 条，入站默认 ${fw_default}），先分析不直接覆盖，避免和现有业务冲突"
      ;;
    none-detected)
      if [ "$ssh_conf" = "unknown" ] || [ "${D_SSH_PORTS:-unknown}" = "unknown" ]; then
        echo "later|防火墙|未检测到防火墙，但 SSH 端口无法确认，先确认 SSH 入口和云安全组再配置"
      else
        echo "suggest|防火墙|未检测到防火墙，建议在确认 SSH 入口和云安全组后配置最小入站策略（先放行 SSH 再启用）"
      fi
      ;;
    *) echo "later|防火墙|防火墙状态无法确认，先确认再处理" ;;
  esac

  # Docker 发布端口：可能绕过 UFW，单独提示；无发布不刷存在感
  case "$docker_pub" in
    none)
      if [ "${D_HAS_DOCKER:-unknown}" = "yes" ]; then
        echo "ok|Docker 端口|有 Docker 但无容器发布端口，暂无绕过防火墙的暴露"
      fi
      ;;
    unknown)
      if [ "${D_HAS_DOCKER:-unknown}" = "yes" ]; then
        echo "later|Docker 端口|有 Docker 但无法确认容器发布端口，发布端口可能绕过 UFW，需单独检查容器实际暴露"
      fi
      ;;
    *)
      echo "later|Docker 端口|容器发布端口 ${docker_pub} 可能绕过 UFW 常规规则，需单独检查绑定地址是仅本机还是对外"
      ;;
  esac

  if [ "$unknown_listeners" != "none" ] && [ "$unknown_listeners" != "unknown" ]; then
    echo "later|未知监听|有无法识别进程的监听端口 ${unknown_listeners}，先确认是什么业务，再动防火墙"
  fi

  # Fail2ban：结合实际状态和密码登录风险
  case "$fail2ban" in
    active) echo "ok|Fail2ban|Fail2ban 已运行，保持现状；确认它盯的是真实 SSH 端口" ;;
    inactive)
      if [ "${D_SSH_PASSWORD:-unknown}" = "yes" ]; then
        echo "suggest|Fail2ban|Fail2ban 已装未运行且密码登录开着，建议启用 SSH 防护并同步真实端口"
      else
        echo "later|Fail2ban|Fail2ban 已装未运行；密码登录未开时作为可选补充，不强启"
      fi
      ;;
    absent)
      if [ "${D_SSH_PASSWORD:-unknown}" = "yes" ]; then
        echo "suggest|Fail2ban|公网 SSH 允许密码登录且未装 Fail2ban，建议启用 SSH 防护并同步真实端口"
      elif [ "${D_SSH_PASSWORD:-unknown}" = "no" ]; then
        echo "later|Fail2ban|已关闭密码登录，Fail2ban 作为可选补充，不强装"
      else
        echo "later|Fail2ban|认证方式未确认，先确认风险再决定是否装 Fail2ban"
      fi
      ;;
    *) echo "later|Fail2ban|无法确认 Fail2ban 状态，先确认再决定" ;;
  esac

  # IPv6：全局地址与默认路由分开判断
  if [ "$ipv6_global" = "yes" ] && [ "$ipv6_route" = "yes" ]; then
    echo "ok|IPv6|有全局地址且有默认路由；外部是否真能通还要从外部实际验证"
  elif [ "$ipv6_global" = "yes" ] && [ "$ipv6_route" = "no" ]; then
    echo "later|IPv6|有全局地址但没有默认路由，可能出不了网；业务要用 IPv6 再逐项查，不用可先不管"
  elif [ "$ipv6_global" = "no" ]; then
    echo "ok|IPv6|未检测到全局 IPv6 地址，不用 IPv6 就不用管；要用先确认服务商是否分配"
  else
    echo "later|IPv6|无法确认 IPv6 地址或路由状态，先确认再决定"
  fi

  # 磁盘与 inode
  if [ "${D_DISK_USED_PCT:-unknown}" != "unknown" ] && [ "${D_DISK_USED_PCT:-0}" -ge 85 ] 2>/dev/null; then
    echo "suggest|磁盘空间|系统盘已用 ${D_DISK_USED_PCT}%（可用约 ${disk_free} GB），先查大目录和日志，只看不删"
  elif [ "${D_DISK_USED_PCT:-unknown}" = "unknown" ]; then
    echo "later|磁盘空间|无法确认系统盘已用率，先确认再下结论"
  else
    echo "ok|磁盘空间|系统盘已用率 ${D_DISK_USED_PCT}%（可用约 ${disk_free} GB），暂无明显空间压力"
  fi
  if [ "${D_INODE_USED_PCT:-unknown}" != "unknown" ] && [ "${D_INODE_USED_PCT:-0}" -ge 85 ] 2>/dev/null; then
    echo "suggest|inode|inode 已用 ${D_INODE_USED_PCT}%，空间还有也可能写不了文件，先查小文件堆积"
  fi
  if [ "${D_FAILED_SERVICES:-unknown}" != "unknown" ] && [ "${D_FAILED_SERVICES:-0}" -gt 0 ] 2>/dev/null; then
    echo "suggest|失败服务|有 ${D_FAILED_SERVICES} 个服务启动失败，先看日志确认影响"
  fi
  if [ "${D_REBOOT_REQUIRED:-unknown}" = "yes" ]; then
    echo "later|待重启|有更新等待重启生效，选你方便的时间重启并复查服务"
  fi

  # 3x-ui：已装才提示分开检查；没装不固定刷一条
  if [ "${D_HAS_3XUI:-unknown}" = "yes" ]; then
    echo "ok|3x-ui|已检测到 3x-ui，不重复安装；面板端口和业务端口分开检查"
  fi
}
