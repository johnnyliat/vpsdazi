# shellcheck shell=bash
# 智能判断规则：证据触发，不套参数。每条输出一行：类别|标题|原因
# 类别：suggest=建议进一步处理 ok=已符合要求 later=需要检查（暂不处理）
# 没有证据就不固定输出建议；证据不足写 later，不猜。

# 界面值转换：内部 unknown/空显示「无法确认」，内部状态值不变。
_plan_val() {
  case "${1:-unknown}" in unknown|'') printf '无法确认' ;; none) printf '无' ;; *) printf '%s' "$1" ;; esac
}
_plan_reasons_zh() {
  local raw="${1:-}" out="" part old_ifs="${IFS-$' \t\n'}"
  IFS=','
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

# 非 SSH 的现有监听端口（逗号串），没有写 none，监听全貌不明写 unknown
_plan_extra_listeners() {
  local listeners="${D_LISTENERS:-unknown}" ssh="${D_SSH_PORTS:-unknown}" p out=""
  case "$listeners" in
    unknown|'') echo "unknown"; return 0 ;;
    none) echo "none"; return 0 ;;
  esac
  local old_ifs="${IFS-$' \t\n'}"
  IFS=','
  # shellcheck disable=SC2206
  local -a arr=($listeners)
  IFS="$old_ifs"
  for p in "${arr[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    [ -n "$p" ] || continue
    case ",$ssh," in
      *",$p,"*) ;;
      *) out="${out:+$out,}$p" ;;
    esac
  done
  if [ -n "$out" ]; then echo "$out"; else echo "none"; fi
}

# UFW 自动接管拦截判断（计划层与 exec 执行层同一套条件，exec 有自己的
# 同条件实现做第二道拦截）：Docker 在场/未知业务/自定义规则/NAT 不明/
# SSH 之外还有监听时，只给预览，不一句确认就启用默认拒绝。
# 输出：空=可自动启用；blocked|原因；unknown|原因（证据不足）。
# 原因里不许出现竖线（计划表用竖线分列）。
_plan_ufw_block() {
  local known="" unknown="" extra
  extra=$(_plan_extra_listeners)
  [ "${D_HAS_DOCKER:-unknown}" = "yes" ] && known="${known:+$known；}检测到 Docker（发布端口 $(_plan_val "${D_DOCKER_PUBLISHED:-unknown}")，可能绕过 UFW）"
  case "${D_DOCKER_PUBLISHED:-unknown}" in
    none) ;;
    unknown) [ "${D_HAS_DOCKER:-unknown}" = "yes" ] && unknown="${unknown:+$unknown；}无法确认 Docker 发布端口" ;;
    *) known="${known:+$known；}Docker 已发布端口 ${D_DOCKER_PUBLISHED}" ;;
  esac
  if [ "${D_PROTECT_MODE:-unknown}" = "yes" ]; then
    known="${known:+$known；}已有业务，谨慎修改（$(_plan_reasons_zh "${D_PROTECT_REASONS:-unknown}")）"
  elif [ "${D_PROTECT_MODE:-unknown}" = "unknown" ]; then
    unknown="${unknown:+$unknown；}业务证据不完整，无法确认是空机器"
  fi
  [ "${D_HAS_3XUI:-unknown}" = "yes" ] && known="${known:+$known；}检测到 3x-ui 业务"
  [ "${D_HAS_NGINX:-unknown}" = "yes" ] && known="${known:+$known；}检测到 nginx 业务"
  case "${D_UNKNOWN_LISTENERS:-unknown}" in
    none) ;;
    unknown) unknown="${unknown:+$unknown；}无法确认监听端口全貌" ;;
    *) known="${known:+$known；}有无法识别进程的监听端口 ${D_UNKNOWN_LISTENERS}" ;;
  esac
  case "${D_FW:-unknown}" in
    nftables|iptables) known="${known:+$known；}已有 ${D_FW} 自定义规则（$(_plan_val "${D_FW_RULES:-unknown}") 条）" ;;
    ufw-unknown|unknown) unknown="${unknown:+$unknown；}防火墙状态无法确认" ;;
  esac
  case "${D_FW_RULES:-unknown}" in
    ''|*[!0-9]*) unknown="${unknown:+$unknown；}现有规则条数无法确认" ;;
    0) ;;
    *) [ "${D_FW:-unknown}" != "ufw-active" ] && known="${known:+$known；}已有 ${D_FW_RULES} 条防火墙规则" ;;
  esac
  case "${D_NAT_STATE:-unknown}" in
    present) known="${known:+$known；}检测到 NAT 转发规则" ;;
    none) ;;
    *) unknown="${unknown:+$unknown；}NAT 状态无法确认" ;;
  esac
  case "$extra" in
    none) ;;
    unknown) unknown="${unknown:+$unknown；}无法确认 SSH 之外是否还有监听" ;;
    *) known="${known:+$known；}SSH 之外还有监听端口 ${extra}" ;;
  esac
  if [ -n "$known" ]; then
    printf 'blocked|%s%s\n' "$known" "${unknown:+；另外 $unknown}"
  elif [ -n "$unknown" ]; then
    printf 'unknown|%s\n' "$unknown"
  fi
}

# UFW 预览里要展示的「将保留端口」清单（只预览时也让用户看清保留什么）
_plan_ufw_preview() {
  local _nat _fw _def
  case "${D_NAT_STATE:-unknown}" in present) _nat="有转发" ;; none) _nat="无" ;; *) _nat="无法确认" ;; esac
  case "${D_FW:-unknown}" in
    ufw-active) _fw="UFW 已启用" ;; ufw-inactive) _fw="UFW 未启用" ;;
    nftables) _fw="已有 nftables 规则" ;; iptables) _fw="已有 iptables 规则" ;;
    none-detected) _fw="未检测到防火墙" ;; *) _fw="无法确认" ;;
  esac
  case "${D_FW_DEFAULT_IN:-unknown}" in deny) _def="默认拒绝" ;; allow) _def="默认放行" ;; *) _def="无法确认" ;; esac
  printf '预览将保留：SSH %s；现有监听 %s；Docker 发布 %s；未知监听 %s；NAT %s；现有防火墙 %s（规则 %s 条，入站%s）' \
    "$(_plan_val "${D_SSH_PORTS:-unknown}")" "$(_plan_val "${D_LISTENERS:-unknown}")" \
    "$(_plan_val "${D_DOCKER_PUBLISHED:-unknown}")" "$(_plan_val "${D_UNKNOWN_LISTENERS:-unknown}")" \
    "$_nat" "$_fw" "$(_plan_val "${D_FW_RULES:-unknown}")" "$_def"
}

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
    supported) echo "ok|系统版本|${D_OS_PRETTY:-未知系统} 是 Debian/Ubuntu（全版本可用，实测 Debian 13 真机与四版本容器），可执行一条龙" ;;
    supported-derivative) echo "ok|系统版本|衍生发行版（ID_LIKE 含 Debian/Ubuntu）未实测，按 Debian/Ubuntu 方式可用，失败如实报错" ;;
    *) echo "later|系统版本|未识别为 Debian/Ubuntu，只做只读体检，不写入" ;;
  esac

  if [ "${D_PROTECT_MODE:-unknown}" = "yes" ]; then
    if [ "$protect_reasons" != "unknown" ] && [ "$protect_reasons" != "none" ]; then
      echo "later|已有业务|检测到已有业务（$(_plan_reasons_zh "$protect_reasons")），谨慎修改：先看清再动，危险步骤额外确认，不当空机器处理"
    else
      echo "later|已有业务|检测到已有服务或配置来源不明，谨慎修改：先看清再动，不当空机器处理"
    fi
  elif [ "${D_PROTECT_MODE:-unknown}" = "unknown" ]; then
    echo "later|已有业务|业务证据不完整，无法确认是空机器：各步默认跳过、选 y 才改，不把证据不足当新机默认执行"
  else
    echo "ok|已有业务|未发现明显已有业务迹象；仍会按新机流程逐步确认，不直接覆盖"
  fi

  if [ "${D_CLOUD_INIT_RUNNING:-unknown}" = "yes" ]; then
    echo "later|cloud-init|cloud-init 还在运行，等它完成再执行写入，避免和开机初始化互相覆盖"
  fi
  if [ "${D_APT_BUSY:-unknown}" = "yes" ]; then
    echo "later|软件包管理器|apt/dpkg 正被占用，等占用结束再装包，不要强行删锁文件"
  fi

  # 基础包：极简五件（sudo/curl/wget/ca-certificates/ufw）是默认
  # 方案，全能多装编辑/监控/排障工具由用户在第 1 步选。只在确实
  # 缺极简包时建议补齐，不固定建议。
  case "$pkg_missing" in
    none) echo "ok|基础工具|极简基础包齐全（${VPSDAZI_BASE_PACKAGES[*]:-sudo curl wget ca-certificates ufw}），不重复安装；想多装 nano/vim/git/htop/tmux/screen 等工具，第 1 步可选全能包" ;;
    unknown) echo "later|基础工具|无法确认缺哪些极简基础包，先确认再决定装什么" ;;
    *) echo "suggest|基础工具|极简基础包缺少 ${pkg_missing}，建议只补缺的（先更新软件源索引再安装，不跨大版本、不自动重启）；全能包另多装常用工具，第 1 步可选" ;;
  esac
  case "${D_HOSTNAME_IN_HOSTS:-unknown}" in
    no) echo "suggest|主机名|主机名 ${D_HOSTNAME:-未知} 没绑定回环地址，sudo 等命令可能报 unable to resolve host；第 1 步会补一行 127.0.1.1 绑定（先备份 /etc/hosts）" ;;
    yes) echo "ok|主机名|主机名 ${D_HOSTNAME:-未知} 已绑定回环地址，不用改" ;;
  esac
  if [ "${D_PROTECT_MODE:-unknown}" != "no" ]; then
    echo "later|软件包升级|已有业务或证据不完整：已有软件包升级先预览可升级数量和清单，你单独确认后才升级，不跨大版本、不自动重启"
  else
    echo "suggest|软件包升级|新机无已有业务：已有软件包随普通项整体确认后直接全部升级（先预览数量和清单），不跨大版本、不自动重启"
  fi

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
  if [ "$journal_limit" != "unset" ] && [ "$journal_limit" != "unknown" ] \
     && ! printf '%s' "$journal_limit" | grep -Eq '^[0-9]+(\.[0-9]+)?[BKMGTPE]?$'; then
    # 小写单位等 systemd 不认的写法不洗白成有效上限（同 plan_actions）
    echo "later|系统日志|现有 journal 上限写法「${journal_limit}」无法确认（systemd 只认大写单位），先确认再决定是否调整"
  elif [ "$journal_limit" = "unset" ]; then
    echo "suggest|系统日志|journal 没设上限（当前约 ${journal_mb} MB），建议按磁盘大小设上限（小盘 64M 起，大盘最高 500M），只写配置片段；当前占用超过上限时第 3 步会问你要不要清理到上限内，不默认删旧日志"
  elif [ "$journal_big" = "yes" ]; then
    echo "suggest|系统日志|journal 占用约 ${journal_mb} MB 已超过上限 ${journal_limit}，第 3 步可选清理到上限内（只清系统日志的归档部分），也可只限额等它自己轮转；占用异常大先查大日志来源，3x-ui/Docker 日志另查"
  elif [ "$journal_limit" = "unknown" ]; then
    echo "later|系统日志|无法确认 journal 当前上限，先确认再决定是否调整"
  else
    echo "ok|系统日志|journal 已有上限 ${journal_limit}，当前约 ${journal_mb} MB，不重复修改"
  fi

  # Swap/ZRAM：看证据。已有合理兜底保留；容器改不了；内存大且无 OOM 保持现状
  local is_container=no
  if declare -F detect_is_container_virt >/dev/null 2>&1 && detect_is_container_virt "${D_VIRT:-unknown}"; then is_container=yes; fi
  if [ "${D_ZRAM:-unknown}" = "yes" ] || [ "$swap_detail" = "zram" ] || [ "$swap_detail" = "mixed" ]; then
    echo "ok|内存保护|已启用 ZRAM（类型 ${swap_detail}），评估合理就保留，不叠加第二种机制"
  elif [ "${D_SWAP_MB:-unknown}" != "unknown" ] && [ "${D_SWAP_MB:-0}" -gt 0 ] 2>/dev/null; then
    echo "ok|内存保护|已有 ${D_SWAP_MB} MB Swap（类型 ${swap_detail}），先评估是否合理，不重复创建"
  elif [ "$is_container" = "yes" ]; then
    echo "later|内存保护|这是容器（${D_VIRT}），Swap/ZRAM 通常由宿主机决定，本机改不了，保持现状"
  elif [ "${D_OOM_COUNT:-unknown}" != "unknown" ] && [ "${D_OOM_COUNT:-0}" -gt 0 ] 2>/dev/null; then
    echo "suggest|内存保护|没有 Swap 且有 OOM 记录，建议结合内存、磁盘余量（可用约 ${disk_free} GB）和根文件系统（$(_plan_val "${D_ROOT_FS:-unknown}")，btrfs 上 swapfile 有额外限制）配置内存兜底（小内存优先 ZRAM）；swapfile 要写 fstab 持久化，重启后需复查是否自动启用"
  elif [ "${D_MEM_EFFECTIVE_MB:-${D_MEM_MB:-unknown}}" != "unknown" ] && [ "${D_MEM_EFFECTIVE_MB:-${D_MEM_MB:-0}}" -le 2048 ] 2>/dev/null; then
    echo "suggest|内存保护|内存较小且没有 Swap，建议优先评估 ZRAM（不占磁盘；启用前验配置语法与服务存在），避免程序被系统杀掉；退回 swapfile 时查文件系统兼容、磁盘余量与 fstab 持久化，重启后复查"
  elif [ "${D_MEM_EFFECTIVE_MB:-${D_MEM_MB:-unknown}}" = "unknown" ] || [ "${D_SWAP_MB:-unknown}" = "unknown" ]; then
    echo "later|内存保护|无法确认内存或 Swap 状态，先确认再决定"
  else
    echo "later|内存保护|暂无明显内存压力证据（内存较充足、无 OOM 记录），保持现状；有 OOM 或卡顿时再评估"
  fi

  # BBR：常用调优（不保证每条线路都改善），默认直接开、不用单独提示；已开保留；
  # 内核不支持/容器不适用不判失败；不承诺改善跨境延迟或速度
  if [ "${D_BBR:-unknown}" = "bbr" ]; then
    echo "ok|网络拥塞控制|已启用 BBR，保持现状，不重复修改"
  elif [ "$is_container" = "yes" ]; then
    echo "later|网络拥塞控制|容器里拥塞控制通常由宿主机决定，本机改不了，保持现状（不适用，不判失败）"
  elif [ "${D_BBR:-unknown}" = "unknown" ]; then
    echo "later|网络拥塞控制|无法确认当前算法，先确认再决定，不盲目改"
  elif [ "$bbr_avail" = "yes" ]; then
    echo "suggest|网络拥塞控制|当前 ${D_BBR} 且内核支持 BBR，默认直接启用原生 BBR（常用调优（不保证每条线路都改善），不用单独确认）；它只改变拥塞控制算法，不承诺改善跨境延迟或速度；不换内核、不套参数表"
  elif [ "$bbr_avail" = "no" ]; then
    echo "later|网络拥塞控制|当前 ${D_BBR}，内核不支持原生 BBR，不为它换内核，保持现状（不适用，不判失败）"
  else
    echo "later|网络拥塞控制|当前 ${D_BBR}，无法确认内核是否支持 BBR，先确认再决定，不盲目改"
  fi

  # SSH 端口：置信度 unknown 绝不猜；partial 需先核对
  if [ "${D_SSH_PORTS:-unknown}" = "unknown" ] || [ "$ssh_conf" = "unknown" ]; then
    echo "later|SSH 登录|无法确认 SSH 实际监听端口（证据不足或冲突），先确认入口，绝不猜端口改防火墙"
  elif [ "$ssh_conf" = "partial" ]; then
    echo "later|SSH 登录|SSH 端口 ${D_SSH_PORTS} 只有一类证据，启用防火墙或改 SSH 前请先核对这个端口确实能登录"
  else
    echo "ok|SSH 登录|实际监听端口 ${D_SSH_PORTS} 已确认（多处证据一致）；默认保留端口，改端口验证新端口后自动关旧端口"
  fi
  case "${D_SSH_PASSWORD:-unknown}" in
    yes)
      if [ "${D_SSH_PUBKEY:-unknown}" = "yes" ]; then
        echo "suggest|SSH 认证|密码登录开着，服务端已允许公钥登录，但未确认已有可用公钥；先验证密钥登录成功，再考虑关密码（只验一次）"
      else
        echo "suggest|SSH 认证|密码登录开着，建议配公钥并验证成功后再考虑关闭密码；不要粘贴私钥到服务器"
      fi
      ;;
    no) echo "ok|SSH 认证|密码登录已关闭，确认公钥可用即可" ;;
    *) echo "later|SSH 认证|无法确认认证方式，先确认再决定是否加固" ;;
  esac

  # 防火墙：保护模式更严——Docker 在场/未知业务/自定义规则/NAT 不明/
  # SSH 之外还有监听时只预览不自动接管，不一句确认启用默认拒绝；
  # 预览展示将保留的端口。UFW 已启用时只补 SSH 放行，不改默认策略。
  local ufw_block ufw_block_reason
  ufw_block=$(_plan_ufw_block)
  ufw_block_reason="${ufw_block#*|}"
  [ "$ufw_block" = "$ufw_block_reason" ] && ufw_block_reason=""
  case "${D_FW:-unknown}" in
    ufw-active)
      if [ -n "$ufw_block" ]; then
        echo "later|防火墙|UFW 已启用（规则 ${fw_rules} 条，入站默认 ${fw_default}），但${ufw_block_reason}：只补 SSH 放行并预览，不自动改默认策略、不接管现有规则。$(_plan_ufw_preview)"
      elif [ "$fw_default" = "allow" ]; then
        echo "suggest|防火墙|UFW 已启用（规则 ${fw_rules} 条）但入站默认放行，建议先确认 SSH 已放行，再改为默认拒绝入站"
      else
        echo "ok|防火墙|UFW 已启用（规则 ${fw_rules} 条，入站默认 ${fw_default}）；验收要结合实际监听和 Docker 发布，不能只看状态"
      fi
      ;;
    ufw-inactive|none-detected)
      if [ "$ssh_conf" = "unknown" ] || [ "${D_SSH_PORTS:-unknown}" = "unknown" ]; then
        echo "later|防火墙|SSH 端口无法确认，先确认 SSH 入口再启用防火墙，顺序不能反，否则可能把自己关在门外。$(_plan_ufw_preview)"
      elif [ -n "$ufw_block" ]; then
        echo "later|防火墙|已有业务：第 8 步先讲清两层（云安全组在最外、UFW 在机器里），放行四选一（SSH 实际端口+80/443 / 只 SSH / SSH+自定义端口 / 跳过），已有业务明确选、不设回车默认，不自动放行监听端口。情况：${ufw_block_reason}。$(_plan_ufw_preview)"
      else
        echo "suggest|防火墙|第 8 步先讲清两层（云安全组在最外、UFW 在机器里），放行四选一（SSH 实际端口+80/443 / 只 SSH / SSH+自定义端口 / 跳过），新机默认 SSH+80/443；规则核对全通过直接生效，有异常才要新连接验证。$(_plan_ufw_preview)"
      fi
      ;;
    nftables|iptables)
      echo "later|防火墙|已有 ${D_FW} 自定义规则（${fw_rules} 条，入站默认 ${fw_default}），已有自定义规则：默认跳过，确认后启用 UFW 会与现有规则叠加，先看清再决定。$(_plan_ufw_preview)"
      ;;
    *) echo "later|防火墙|防火墙状态无法确认，只预览不自动接管，先确认再处理。$(_plan_ufw_preview)" ;;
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

  # Fail2ban 与认证方式联动：密码开或关都默认建议装、已有保持、
  # 无法确认先查认证；动态 IP 不写永久白名单（IP 变了白名单既失效又留后门）
  case "$fail2ban" in
    active) echo "ok|Fail2ban|Fail2ban 已运行，已有就保持现状、不覆盖现有配置；确认它盯的是真实 SSH 端口" ;;
    inactive)
      if [ "${D_SSH_PASSWORD:-unknown}" = "yes" ]; then
        echo "suggest|Fail2ban|Fail2ban 已装未运行且密码登录开着，建议启用 SSH 防护并同步真实端口；当前会话的动态 IP 不写永久白名单"
      elif [ "${D_SSH_PASSWORD:-unknown}" = "no" ]; then
        echo "suggest|Fail2ban|Fail2ban 已装未运行；密码登录虽已关，仍建议启用多一层防护并同步真实端口；当前会话的动态 IP 不写永久白名单"
      else
        echo "later|Fail2ban|认证方式无法确认，先查清密码登录开没开，再决定是否启用 Fail2ban"
      fi
      ;;
    absent)
      if [ "${D_SSH_PASSWORD:-unknown}" = "yes" ]; then
        echo "suggest|Fail2ban|公网 SSH 允许密码登录且未装 Fail2ban，建议启用 SSH 防护并同步真实端口；动态 IP 不写永久白名单"
      elif [ "${D_SSH_PASSWORD:-unknown}" = "no" ]; then
        echo "suggest|Fail2ban|已关闭密码登录，仍建议装 Fail2ban 多一层防护并同步真实端口；动态 IP 不写永久白名单"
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

# 日志上限分档唯一标准（li 定版，预览与执行共用）：<10G 64M / 10-20G 128M /
# 20-40G 256M / 40G+ 500M。exec 的 _exec_journal_tier 调用本函数。
journal_limit_mb_for_disk_gb() {
  awk -v gb="${1:-}" 'BEGIN{
    if (gb !~ /^[0-9]+(\.[0-9]+)?$/) exit
    if (gb < 10) print 64
    else if (gb < 20) print 128
    else if (gb < 40) print 256
    else print 500
  }'
}

# ---------- 可执行计划（plan_actions）----------
# 第4步定版：只用 tcpfit（回车运行、n 跳过），无三选一；swap/bbr 行是
# tcpfit 未接管时的兜底判断预览，执行层以 tcpfit 为准。
# plan_generate 是给人看的方案（suggest/ok/later，对外兼容不变）；
# plan_actions 是给执行引擎的同一份判断，逐个可执行步骤给出状态：
#   apply    将执行（危险项执行前仍有各自的危险确认）
#   keep     已合适，保持现状，不执行
#   optional 可选，单独问用户（默认不做），不混进普通批整体确认
#   blocked  已知风险拦截，不自动执行，原因写清先确认什么
#   unknown  证据不足无法确认，不自动执行
# 输出每行：状态|步骤键|标题|原因。exec.sh 只按这张表执行，
# 展示与执行同源，避免「方案说一套、实际跑另一套」。
plan_actions() {
  local pkg_missing="${D_PKG_MISSING:-unknown}"
  local protect="${D_PROTECT_MODE:-unknown}"
  local ssh_ports="${D_SSH_PORTS:-unknown}"
  local ssh_conf="${D_SSH_PORTS_CONFIDENCE:-unknown}"

  # 内存兜底
  local mem="${D_MEM_EFFECTIVE_MB:-${D_MEM_MB:-unknown}}"; [ "$mem" = "unknown" ] && mem="${D_MEM_MB:-unknown}"; local swap_mb="${D_SWAP_MB:-unknown}" oom="${D_OOM_COUNT:-unknown}"
  local is_container=no
  if declare -F detect_is_container_virt >/dev/null 2>&1 && detect_is_container_virt "${D_VIRT:-unknown}"; then is_container=yes; fi
  if [ "${D_TCPFIT_MANAGED:-unknown}" = "yes" ]; then
    echo "blocked|swap|内存兜底（Swap/ZRAM）|检测到 tcpfit 调优配置：Swap 可能由 tcpfit 管理，搭子不自动接管、不重复创建；用 tcpfit 自身状态/快照/回滚管理，搭子只记录验收"
  elif [ "$is_container" = "yes" ]; then
    echo "blocked|swap|内存兜底（Swap/ZRAM）|容器环境由宿主机管理，本机改不了（不适用，不算失败）"
  elif [ "${D_ZRAM:-unknown}" = "yes" ]; then
    echo "keep|swap|内存兜底（Swap/ZRAM）|已启用 ZRAM，保留现状，不叠加第二种机制"
  elif [ "$mem" = "unknown" ]; then
    echo "unknown|swap|内存兜底（Swap/ZRAM）|无法确认内存大小，先确认再决定"
  elif [ "$swap_mb" != "unknown" ] && [ "$swap_mb" -gt 0 ] 2>/dev/null; then
    local reasonable; reasonable=$(detect_swap_reasonable_mb "$mem")
    if [ "$swap_mb" -ge "$reasonable" ]; then
      echo "keep|swap|内存兜底（Swap/ZRAM）|已有 ${swap_mb} MB Swap，大小合理，保留现状"
    else
      echo "apply|swap|内存兜底（Swap/ZRAM）|已有 Swap 只有 ${swap_mb} MB 偏小，评估补充兜底"
    fi
  elif [ "$mem" -gt 4096 ] 2>/dev/null; then
    if [ "$oom" != "unknown" ] && [ "$oom" -gt 0 ] 2>/dev/null; then
      # 大内存走 swapfile 路线：文件系统兼容、磁盘余量先查清
      if [ "${D_ROOT_FS:-unknown}" = "btrfs" ]; then
        echo "blocked|swap|内存兜底（Swap/ZRAM）|根文件系统是 btrfs，swapfile 有额外限制（需专用子卷、关压缩与写时复制），不自动创建；先人工确认或改用 ZRAM。磁盘可用约 $(_plan_val "${D_DISK_FREE_GB:-unknown}") GB，fstab 已有 Swap 行：$(_plan_val "${D_FSTAB_SWAP:-unknown}")"
      elif [ "${D_ROOT_FS:-unknown}" = "unknown" ]; then
        echo "unknown|swap|内存兜底（Swap/ZRAM）|无法确认根文件系统类型，swapfile 兼容性不明，先确认再创建（磁盘可用约 $(_plan_val "${D_DISK_FREE_GB:-unknown}") GB）"
      elif [ "${D_DISK_FREE_GB:-unknown}" = "unknown" ]; then
        echo "unknown|swap|内存兜底（Swap/ZRAM）|无法确认磁盘余量，先确认再创建 swapfile（根文件系统 $(_plan_val "${D_ROOT_FS:-unknown}")）"
      else
        echo "apply|swap|内存兜底（Swap/ZRAM）|内存不小但有 OOM 记录，配置 swapfile（根文件系统 ${D_ROOT_FS}，磁盘可用约 ${D_DISK_FREE_GB} GB，大小不超过可用空间四分之一）；写 fstab 持久化并验证，重启后需复查自动启用"
      fi
    elif [ "$oom" = "unknown" ]; then
      echo "unknown|swap|内存兜底（Swap/ZRAM）|内存较大但无法确认 OOM 记录，先确认再决定"
    else
      echo "keep|swap|内存兜底（Swap/ZRAM）|内存 ${mem} MB 且无内存不够的证据，保持现状"
    fi
  else
    echo "apply|swap|内存兜底（Swap/ZRAM）|内存较小且没有足够 Swap，优先 ZRAM（启用前验配置语法与服务存在，不占磁盘）；ZRAM 不成退回 swapfile 时查文件系统（$(_plan_val "${D_ROOT_FS:-unknown}")）、磁盘余量（可用约 $(_plan_val "${D_DISK_FREE_GB:-unknown}") GB）与 fstab 持久化，重启后复查"
  fi

  # APT 三动作分开：补缺失是 apply；已有包升级新机（无已有业务）随
  # 普通项整体确认直接全升级（apply），已有业务才 optional 单独确认
  case "$pkg_missing" in
    none) echo "keep|apt-base|基础工具（索引更新+补缺失）|基础工具齐全，不重复安装" ;;
    unknown) echo "unknown|apt-base|基础工具（索引更新+补缺失）|无法确认缺哪些基础工具，不盲目安装" ;;
    *) echo "apply|apt-base|基础工具（索引更新+补缺失）|缺少 ${pkg_missing}，先更新软件源索引，只补缺的" ;;
  esac
  if [ "$protect" != "no" ]; then
    echo "optional|apt-upgrade|已有软件包升级|已有业务或证据不完整，谨慎修改：升级可能影响已有服务，先预览数量和清单，再单独确认；不跨大版本、不自动重启"
  else
    echo "apply|apt-upgrade|已有软件包升级|新机无已有业务：随普通项整体确认后直接全部升级（执行时先预览数量和清单）；不跨大版本、不自动重启"
  fi

  # 时区与时间同步
  local tz="${D_TIMEZONE:-unknown}" sync="${D_TIMESYNC:-unknown}" svc="${D_TIMESYNC_SERVICE:-unknown}"
  if [ "$tz" = "Asia/Shanghai" ] && [ "$sync" = "yes" ]; then
    echo "keep|timezone|时区与时间同步|时区已是 Asia/Shanghai 且时间已同步"
  elif [ "$tz" = "unknown" ] && [ "$sync" = "unknown" ]; then
    echo "unknown|timezone|时区与时间同步|时区和同步状态都无法确认，先确认再改"
  elif [ "$tz" = "Asia/Shanghai" ] && [ "$sync" = "no" ]; then
    case "$svc" in
      chrony|ntpd) echo "blocked|timezone|时区与时间同步|已有 ${svc} 负责同步但未同步，先查现有服务，不另装一套" ;;
      systemd-timesyncd|none) echo "apply|timezone|时区与时间同步|时间未同步，开启系统自带时间同步" ;;
      *) echo "unknown|timezone|时区与时间同步|无法确认现有同步服务，先确认再处理" ;;
    esac
  elif [ "$tz" = "unknown" ]; then
    echo "unknown|timezone|时区与时间同步|无法确认当前时区，先确认再改（同步部分也不单独动）"
  else
    echo "apply|timezone|时区与时间同步|当前时区 ${tz}，改为 Asia/Shanghai 并检查时间同步（时区是偏好项，方便看日志，不是安全必需；时间同步才影响日志与证书判断）"
  fi

  # 系统日志上限：按磁盘分档，与 exec 的 step_journal 同一标准
  local journal_limit="${D_JOURNAL_LIMIT:-unknown}" disk_total="${D_DISK_TOTAL:-unknown}"
  local disk_gb="" limit_mb="" current_mb=""
  case "$disk_total" in
    *T) disk_gb=$(printf '%s' "$disk_total" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1024}') ;;
    *G) disk_gb=$(printf '%s' "$disk_total" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1}') ;;
    *M) disk_gb=0 ;;
  esac
  if [ -n "$disk_gb" ]; then
    limit_mb=$(journal_limit_mb_for_disk_gb "$disk_gb")
  fi
  # 与 systemd 容量单位对齐：只接受大写单位（或纯字节数）；小写
  # 单位（如 500m）systemd 不认，绝不归一化洗白成有效上限，
  # 按无法确认处理，不套参数、不假报大于/小于建议值。
  local journal_limit_valid=yes
  case "$journal_limit" in
    unset|unknown) ;;
    *)
      if ! printf '%s' "$journal_limit" | grep -Eq '^[0-9]+(\.[0-9]+)?[BKMGTPE]?$'; then
        journal_limit_valid=no
      fi
      ;;
  esac
  case "$journal_limit" in
    *T) current_mb=$(printf '%s' "$journal_limit" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1048576}') ;;
    *G) current_mb=$(printf '%s' "$journal_limit" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1024}') ;;
    *M) current_mb=$(printf '%s' "$journal_limit" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1}') ;;
    *K) current_mb=0 ;;
  esac
  if [ "$journal_limit_valid" = "no" ]; then
    echo "unknown|journal|系统日志上限|现有 journal 上限写法「${journal_limit}」无法确认（systemd 只认大写单位），先确认再调整，不自动套参数"
  elif [ -z "$disk_gb" ]; then
    echo "unknown|journal|系统日志上限|无法确认磁盘大小，不套参数"
  elif [ "$journal_limit" = "unset" ]; then
    echo "apply|journal|系统日志上限|journal 没设上限，按磁盘大小设 ${limit_mb}M；当前占用超限时可选清理到上限内，不默认删旧日志"
  elif [ "$journal_limit" = "unknown" ]; then
    echo "unknown|journal|系统日志上限|无法确认 journal 当前上限，先确认再调整"
  elif [ -n "$current_mb" ] && [ "$current_mb" -le "$limit_mb" ] && \
       [ "${D_JOURNAL_MB:-unknown}" != "unknown" ] && [ "${D_JOURNAL_MB:-0}" -gt "$current_mb" ] 2>/dev/null; then
    echo "apply|journal|系统日志上限|已有上限 ${journal_limit}，但当前占用约 ${D_JOURNAL_MB} MB 已超限，第 3 步可选清理到上限内或只限额等轮转"
  elif [ -n "$current_mb" ] && [ "$current_mb" -le "$limit_mb" ]; then
    echo "keep|journal|系统日志上限|已有上限 ${journal_limit}，不比建议的 ${limit_mb}M 大，保持现状"
  else
    echo "apply|journal|系统日志上限|当前上限 ${journal_limit} 大于建议的 ${limit_mb}M，改为 ${limit_mb}M"
  fi

  # BBR：常用调优（不保证每条线路都改善）默认直接开（apply，随普通项整体确认，不单独提示）；
  # 内核不支持/容器不适用不判失败；不承诺改善跨境
  if [ "${D_TCPFIT_MANAGED:-unknown}" = "yes" ]; then
    echo "blocked|bbr|BBR|检测到 tcpfit 调优配置：BBR/TCP 参数可能由 tcpfit 管理，搭子不自动接管覆盖；用 tcpfit 自身快照/回滚，搭子只记录验收"
  elif [ "${D_BBR:-unknown}" = "bbr" ]; then
    echo "keep|bbr|BBR|已启用 BBR，保持现状"
  elif [ "$is_container" = "yes" ]; then
    echo "blocked|bbr|BBR|容器里拥塞控制由宿主机决定，本机改不了（不适用，不判失败）"
  elif [ "${D_BBR_AVAILABLE:-unknown}" = "yes" ]; then
    echo "apply|bbr|BBR|内核支持原生 BBR，默认直接启用（常用调优（不保证每条线路都改善），不用单独确认）；只改拥塞控制算法，不承诺改善跨境延迟或速度，不换内核、不套参数表"
  elif [ "${D_BBR_AVAILABLE:-unknown}" = "no" ]; then
    echo "blocked|bbr|BBR|内核不支持原生 BBR，不为它换内核，保持现状（不适用，不判失败）"
  else
    echo "unknown|bbr|BBR|无法确认内核是否支持 BBR，先确认再决定，不盲目改"
  fi

  # SSH 公钥 / 关密码 / 改端口：都是可选单独问，默认不做
  echo "optional|ssh-pubkey|添加 SSH 公钥|你粘贴公钥才添加，直接回车跳过；私钥永远不要发到服务器"
  case "${D_SSH_PASSWORD:-unknown}" in
    no) echo "keep|ssh-password-off|关闭 SSH 密码登录|密码登录已经关闭，保持现状" ;;
    yes) echo "optional|ssh-password-off|关闭 SSH 密码登录|关密码后只验一次新连接（最终状态）；语法、实际配置、实际监听、新连接、安全网全过才标已完成验证，缺一标未确认" ;;
    *) echo "unknown|ssh-password-off|关闭 SSH 密码登录|无法确认密码登录状态，先确认再决定" ;;
  esac
  if [ "$ssh_ports" = "unknown" ] || [ "$ssh_conf" = "unknown" ]; then
    echo "blocked|ssh-port|改 SSH 端口（可选）|无法确认 SSH 当前监听端口，不知道旧入口就不改"
  else
    echo "optional|ssh-port|改 SSH 端口（可选）|新旧双监听过渡，新端口只验一次、验证成功自动关旧端口；全过才标已完成验证，缺一标未确认"
  fi

  # UFW 保护模式（计划层拦截，exec 执行层再拦一次）：Docker 在场/
  # 未知业务/自定义规则/NAT 不明/SSH 之外还有监听时只预览不自动接管，
  # 预览展示将保留的端口；不一句确认就启用默认拒绝。
  local ufw_block ufw_state ufw_reason
  ufw_block=$(_plan_ufw_block)
  ufw_state="${ufw_block%%|*}"
  ufw_reason="${ufw_block#*|}"
  if [ "$ssh_ports" = "unknown" ] || [ "$ssh_conf" = "unknown" ]; then
    echo "blocked|ufw|UFW 防火墙|SSH 入口未确认（端口 $(_plan_val "$ssh_ports")，证据无法确认），先确认能登录的端口再开防火墙，否则可能把自己关在门外。$(_plan_ufw_preview)"
  elif [ "${D_FW:-unknown}" = "ufw-active" ]; then
    echo "apply|ufw|UFW 防火墙|UFW 已启用，只补 SSH 端口 ${ssh_ports} 的放行并验证，不动其他规则、不改默认策略、不接管现有策略。$(_plan_ufw_preview)"
  elif [ "$ufw_state" = "unknown" ]; then
    echo "unknown|ufw|UFW 防火墙|证据不足只预览不启用：${ufw_reason}。先把这些确认清楚再启用，免得把自己或业务关在门外。$(_plan_ufw_preview)"
  elif [ -n "$ufw_block" ]; then
    echo "apply|ufw|UFW 防火墙|已有业务：第 8 步讲清两层后四选一（SSH 实际端口+80/443 / 只 SSH / SSH+自定义端口 / 跳过），明确选、不自动放行监听端口；情况：${ufw_reason}。$(_plan_ufw_preview)"
  else
    echo "apply|ufw|UFW 防火墙|新机：第 8 步讲清两层后四选一（SSH 实际端口+80/443 / 只 SSH / SSH+自定义端口 / 跳过），默认 SSH+80/443，先放行再默认拒绝入站，规则核对全通过直接生效。$(_plan_ufw_preview)"
  fi

  # Fail2ban 与认证联动：密码开或关都默认建议、已有保持、无法确认先查
  if [ "${D_FAIL2BAN:-unknown}" = "active" ]; then
    echo "keep|fail2ban|Fail2ban|已运行，已有就保持现状、不覆盖现有配置，确认它盯的是真实 SSH 端口"
  elif [ "$ssh_ports" = "unknown" ]; then
    echo "blocked|fail2ban|Fail2ban|无法确认 SSH 实际监听端口，盯错端口没有意义"
  elif [ "${D_SSH_PASSWORD:-unknown}" = "yes" ]; then
    echo "apply|fail2ban|Fail2ban|密码登录开着，建议启用 SSH 防护并同步真实端口 ${ssh_ports}（执行前危险确认）；当前会话的动态 IP 不写永久白名单，只白名单本机回环"
  elif [ "${D_SSH_PASSWORD:-unknown}" = "no" ]; then
    echo "apply|fail2ban|Fail2ban|密码登录已关闭，仍默认建议安装并启用多一层防护，盯最终 SSH 端口 ${ssh_ports}；10 分钟内 10 次失败，封禁该 IP 访问本机全部端口 1 小时，白名单只含回环与已有 ignoreip，当前 IP 不写永久白名单"
  else
    echo "unknown|fail2ban|Fail2ban|无法确认认证方式，先查清密码登录开没开，再决定是否装 Fail2ban"
  fi
}
