# shellcheck shell=bash
# 中文界面：每个选项都说明做什么、有什么用、代价、适合谁。
# 术语首次出现用白话解释。V0.1 全程只读，不修改系统。

CATALOG_FILE="${VPSDAZI_HOME:-.}/catalog/tools.tsv"

ui_home() {
  detect_collect
  local mem_gb="未知"
  if [ "$D_MEM_MB" != "unknown" ]; then
    mem_gb=$(awk -v m="$D_MEM_MB" 'BEGIN{printf "%.1f GB", m/1024}')
  fi
  echo "VPS 搭子 · vpsdazi"
  echo "给 Debian / Ubuntu 用户的新机配置与日常维护工具"
  echo "目标：小白跟着走，就能把机器配到老手认可的状态，还能看懂结果。"
  echo ""
  echo "本机：${D_OS_PRETTY} ｜ ${D_CPU} 核 CPU ｜ ${mem_gb} 内存"
  echo "系统盘：${D_DISK_TOTAL}，已用率 ${D_DISK_USED_PCT}（%）｜ 新机配置：V0.1 只读预览，尚未执行修改"
  echo ""
  echo "  1 新机一条龙"
  echo "    做什么：只读体检这台机器，给出本机方案。有什么用：知道该改什么、什么已经好。"
  echo "    代价：V0.1 只看不改，不联网不上传。适合：刚买 VPS 的新手。"
  echo "  2 精选工具箱"
  echo "    做什么：按用途找工具，看清说明卡。有什么用：不用到处复制脚本，也知道每个工具的代价。"
  echo "    代价：V0.1 只展示说明，不代执行第三方脚本。适合：想查 IP、测线路、管 3x-ui 的人。"
  echo "  3 按症状排查"
  echo "    做什么：机器慢、硬盘满、面板打不开时按顺序查。有什么用：先定位再动手，不乱改。"
  echo "    代价：只读检查。适合：不知道问题出在哪的人。"
  echo "  4 变更与恢复"
  echo "    做什么：看搭子改过什么、备份在哪、怎么恢复。有什么用：改错有退路。"
  echo "    代价：只读展示。适合：改过配置想确认或退回的人。"
  echo "  0 退出"
  echo ""
  echo "输入数字选择。进入菜单不会修改系统。"
}

ui_status() {
  detect_collect
  echo "== 本机状态（只读）=="
  echo "系统：${D_OS_PRETTY}（${D_OS_ID} ${D_OS_VERSION}，${D_ARCH}，内核 ${D_KERNEL}）"
  echo "虚拟化：${D_VIRT}（决定能不能改内核相关参数；容器里很多参数改不了）"
  echo "CPU：${D_CPU} 核，负载 ${D_LOAD}"
  echo "内存：${D_MEM_MB} MB，可用 ${D_MEM_AVAIL_MB} MB，Swap ${D_SWAP_MB} MB，ZRAM ${D_ZRAM}"
  echo "磁盘：${D_DISK_TOTAL}，已用率 ${D_DISK_USED_PCT}（%），inode 已用率 ${D_INODE_USED_PCT}（%）"
  echo "SSH：监听端口 ${D_SSH_PORTS}，密码登录 ${D_SSH_PASSWORD}，公钥登录 ${D_SSH_PUBKEY}"
  echo "防火墙：${D_FW}，IPv6 地址：${D_IPV6}"
  echo "网络：拥塞控制 ${D_BBR}（BBR 是让拥塞时更稳的算法），队列 ${D_QDISC}，DNS ${D_DNS}"
  echo "时间：时区 ${D_TIMEZONE}，同步 ${D_TIMESYNC}"
  echo "服务：失败 ${D_FAILED_SERVICES} 个，待重启 ${D_REBOOT_REQUIRED}，监听端口 ${D_LISTENERS}"
  echo "已有业务：3x-ui ${D_HAS_3XUI}，Docker ${D_HAS_DOCKER}，Nginx ${D_HAS_NGINX}"
  echo "配置来源：${D_CONFIG_SOURCE}，保护模式：${D_PROTECT_MODE}"
  echo "说明：无法确认的项会写 unknown，不猜。状态只代表已执行的检查，不等于绝对安全。"
}

ui_check() {
  detect_collect
  echo "== 新机一条龙 · V0.1 只读体检和本机方案 =="
  echo "V0.1 只预览不执行：不会改系统、不会装软件、不会联网上传。"
  echo "先看清这台机器，再决定以后正式版按什么顺序配。"
  echo ""
  ui_status
  echo ""
  # 初始化完成度四状态：不分新机旧机，看每一项实际状态
  local plan counts
  plan=$(plan_generate)
  counts=$(printf '%s\n' "$plan" | awk -F'|' '{c[$1]++} END{printf "%d %d %d", c["suggest"], c["ok"], c["later"]}')
  echo "初始化完成度：未配置 $(echo $counts|cut -d' ' -f1) 项｜已符合要求 $(echo $counts|cut -d' ' -f2) 项｜需要检查 $(echo $counts|cut -d' ' -f3) 项｜已由搭子管理 $( [ "$D_CONFIG_SOURCE" = "vpsdazi" ] && echo "是（有搭子记录）" || echo "否（第一次运行不等于没配置过）" )"
  echo "结论：先处理未配置里有证据的项；已符合的别折腾；需要检查的先确认再动。"
  echo ""
  echo "-- 未配置（建议修改，有证据才建议）--"
  printf '%s\n' "$plan" | awk -F'|' '$1=="suggest"{print "  · "$2"："$3}'
  echo "-- 已符合要求（已经合适，不折腾）--"
  printf '%s\n' "$plan" | awk -F'|' '$1=="ok"{print "  · "$2"："$3}'
  echo "-- 需要检查（暂不处理，证据不足或需你确认）--"
  printf '%s\n' "$plan" | awk -F'|' '$1=="later"{print "  · "$2"："$3}'
  echo "-- 已由搭子管理 --"
  if [ "$D_CONFIG_SOURCE" = "vpsdazi" ]; then
    echo "  · 检测到搭子记录：下次会对比差异，你手改过的地方先问你，不直接覆盖。"
  else
    echo "  · 暂无搭子管理记录：现有配置按实际状态判断，不当空机器。"
  fi
  echo ""
  echo "正式版顺序：检查机器 → 给出本机方案 → 基础配置 → 按需要调性能 → 验收交接。"
  echo "普通配置整体确认一次连续完成；改 SSH、防火墙、出口等危险操作单独确认。"
}

# 工具说明卡：字段必须齐全，缺字段测试会失败
ui_tool_card() {
  local id="$1" line
  line=$(awk -F'\t' -v id="$id" '$1==id{print; exit}' "$CATALOG_FILE")
  if [ -z "$line" ]; then echo "没找到工具：$id"; return 2; fi
  echo "$line" | awk -F'\t' '{
    print "== " $3 " =="
    split($2,a,":"); gname=(a[1]=="1"?"第一类 开机调优一条路":a[1]=="2"?"第二类 网络搭建（3x-ui 线）":"第三类 VPS 更好用")
    print "分类：" gname " · 子类 " a[2] "　等级：" $5 "（A 内置 / B 已审核固定版本 / C 仅供参考）"
    print "做什么：" $7
    print "有什么好处：" $10
    print "坏处和代价：" $11 "；成本：" $6
    print "适合：" $12
    print "不适合：" $13
    print "影响：" $14
    print "结果不能说明什么：" $8
    print "来源：" $4
    print "V0.1 只展示说明，不代执行。正式执行前会锁定审核版本并再次说明影响。"
  }'
}

# 三大类名称：第一类开机调优单项入口，第二类只收 3x-ui 线，第三类日常更好用
ui_group_name() {
  case "$1" in
    1) echo "第一类 开机调优一条路（单项入口）" ;;
    2) echo "第二类 网络搭建（只收 3x-ui 这一条线）" ;;
    3) echo "第三类 VPS 更好用" ;;
  esac
}
ui_group_intro() {
  case "$1" in
    1) echo "做什么：更新、时区、日志、SSH、防火墙、内存和 BBR 的单项工具。好处：只处理一件事。代价：正式执行会改对应配置。适合：只想调一项的人。和首页 1 的区别：首页 1 是自动按顺序一条龙，这里是单项入口。" ;;
    2) echo "做什么：以 3x-ui 为主，含安装、状态、安全、备份、恢复、更新，和直接配套的域名证书、IP 信誉、三网回程验收。好处：搭建和验收一条线看清。代价：面板是管理入口必须保护，检测要联网。适合：用 3x-ui 的人。其他网络工具不在这一类，去第三类找。" ;;
    3) echo "做什么：状态、测评测速、Docker、备份、监控和高风险专区。好处：日常把 VPS 用好。代价：测评测速耗流量，高风险项可能丢数据。适合：日常维护和排查的人。" ;;
  esac
}
ui_toolbox_group() {
  local g="$1"
  echo "== $(ui_group_name "$g") =="
  ui_group_intro "$g"
  echo ""
  awk -F'\t' -v g="$g" '!/^#/{ split($2,a,":"); if(a[1]!=g) next
    if (a[2]!=prev) { print "-- 子类 " a[2] " --"; prev=a[2] }
    print "  " $1 "　" $3 "　[" $5 "] " $7 }' "$CATALOG_FILE"
}
ui_toolbox_list() {
  echo "== 精选工具箱 =="
  echo "三大类：1 开机调优一条路，2 网络搭建（只收 3x-ui 线），3 VPS 更好用。"
  echo "收录可以多，一个问题优先推荐一个工具。V0.1 只看说明，不代执行第三方脚本。"
  echo ""
  echo "-- 我想做什么（新手按需求找）--"
  echo "  查 IP 质量→ipquality　查三网线路→tcpquality　给 VPS 跑分→nodequality"
  echo "  检查机器状态→第三类　管理面板和服务→xui　检查安全与端口→vpsdazi ports"
  echo "  搜索工具名或问题：vpsdazi toolbox search 回程（也支持 硬盘满、IP风险、面板、备份）"
  echo "  查看全部分类与工具：下面三大类；老手直接敲 vpsdazi toolbox <工具ID> 快速直达。"
  echo ""
  echo "-- 我的常用 --"
  echo "  xui 3x-ui 管理 / ipquality IP 信誉 / tcpquality 三网回程 / nodequality 综合测评 / tcpfit 进阶调优"
  local fav recent
  fav=$(state_favorites); recent=$(state_recent)
  if [ -n "$fav" ]; then echo "我的收藏：$(echo "$fav" | paste -sd' ' -)"; else echo "我的收藏：暂无，用 vpsdazi toolbox fav <工具ID> 收藏"; fi
  if [ -n "$recent" ]; then echo "最近使用：$(echo "$recent" | paste -sd' ' -)"; else echo "最近使用：暂无记录"; fi
  echo ""
  local g
  for g in 1 2 3; do ui_toolbox_group "$g"; echo ""; done
  echo "看某一类：vpsdazi toolbox 1（或 2、3）"
  echo "看说明卡：vpsdazi toolbox <工具ID>，例如 vpsdazi toolbox tcpquality"
  echo "搜索：vpsdazi toolbox search 三网"
}

ui_toolbox_search() {
  local q="$1" hits
  hits=$(awk -F'\t' -v q="$q" '!/^#/ && (index($3,q)||index($7,q)||index($9,q)||index($1,q)){print "  " $1 "　" $3 "　" $7}' "$CATALOG_FILE")
  if [ -z "$hits" ]; then
    echo "没搜到「$q」。换个说法试试：三网、回程、硬盘满、IP风险、面板、备份。"
    return 0
  fi
  echo "搜索「$q」的结果："
  echo "$hits"
}

ui_history() {
  echo "== 变更与恢复 =="
  echo "做什么：看搭子改过什么、备份在哪、怎么恢复。好处是改错有退路；代价是只读展示。"
  if state_history; then
    echo ""
    echo "以上是本机记录。恢复前会先查手改、恢复到临时位置验证，不直接覆盖在线配置。"
  else
    echo "尚无变更记录：V0.1 只读预览，还没有修改过这台机器，所以没有可恢复的备份。"
    echo "这不代表机器没配置过，只代表搭子还没改过它。"
  fi
  echo ""
  echo "基线是什么：第一次配置完成时存一份状态快照，以后对比磁盘、端口、服务变化。"
  echo "备份分三层：配置恢复、应用恢复（如 3x-ui 数据库）、异地备份。本机副本不是异地容灾。"
}

# 服务与端口视图（只读）：本机监听 ≠ 防火墙允许 ≠ 公网真实可达
ui_ports() {
  detect_collect
  echo "== 服务与端口视图（只读）=="
  echo "先说清：本机监听不等于防火墙放行，更不等于公网一定能连上。外部可达性 V0.1 不扫描、不猜，标未知。"
  echo ""
  echo "SSH：本机监听端口 ${D_SSH_PORTS}｜防火墙 ${D_FW}｜外部可达 未知（需从你电脑实际连接验证）｜下一步：核对连接端口与云安全组"
  echo "3x-ui：检测 ${D_HAS_3XUI}｜本机监听端口 ${D_LISTENERS}｜防火墙 ${D_FW}｜外部可达 未知｜下一步：面板端口与业务端口分开查，管理入口先确认来源限制"
  echo "Docker：检测 ${D_HAS_DOCKER}｜容器发布端口可能绕过 UFW 常规规则｜外部可达 未知｜下一步：看容器发布地址是 127.0.0.1（仅本机）还是 0.0.0.0（对外）"
  echo "Nginx：检测 ${D_HAS_NGINX}｜全部本机监听端口 ${D_LISTENERS}｜IPv6 地址 ${D_IPV6}（IPv4 能通不代表 IPv6 能通）"
  echo ""
  echo "结论：本机证据如上；影响：端口开着但防火墙或云安全组没放行，外部照样打不开。"
  echo "下一步：要验证公网可达，从你自己的电脑实际连接一次，不要对服务器做全端口扫描。"
}

# 脱敏诊断报告：允许字段清单，默认不含密码/私钥/令牌/订阅/完整配置
ui_report() {
  detect_collect
  echo "VPS 搭子 · 脱敏诊断报告"
  echo "（只含下面允许字段；不含密码、私钥、令牌、订阅链接和完整配置，可复制去论坛求助）"
  echo ""
  echo "系统：${D_OS_PRETTY}，架构 ${D_ARCH}，虚拟化 ${D_VIRT}"
  echo "资源：${D_CPU} 核，内存 ${D_MEM_MB} MB，Swap ${D_SWAP_MB} MB，磁盘已用 ${D_DISK_USED_PCT}%，inode 已用 ${D_INODE_USED_PCT}%"
  echo "SSH：监听端口 ${D_SSH_PORTS}，密码登录 ${D_SSH_PASSWORD}，公钥登录 ${D_SSH_PUBKEY}"
  echo "防火墙：${D_FW}，IPv6 ${D_IPV6}，拥塞控制 ${D_BBR}"
  echo "时间：时区 ${D_TIMEZONE}，同步 ${D_TIMESYNC}"
  echo "服务：失败 ${D_FAILED_SERVICES} 个，待重启 ${D_REBOOT_REQUIRED}，已有 3x-ui ${D_HAS_3XUI} / Docker ${D_HAS_DOCKER} / Nginx ${D_HAS_NGINX}"
  echo "保护模式：${D_PROTECT_MODE}，配置来源：${D_CONFIG_SOURCE}"
  echo ""
  echo "结论：以上是本机只读证据。影响：外部可达性、云安全组和域名证书不在本报告内，未知就是未知。"
  echo "下一步：把报告和你的问题一起发；不要另外贴密码、私钥、订阅链接。"
  echo "敏感信息：已按允许字段清单脱敏，未做正则替换凑数。"
}
