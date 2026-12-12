# shellcheck shell=bash
# 中文界面：1.0.0 正式版。首页默认简洁，详细说明按 h 查看（ui_home_detail）。
# 术语首次出现用白话解释；拿不准的写「无法确认」，不猜。
# 本文件只负责展示：真正执行由 bin 调用 exec/toolbox，执行前另行确认。

CATALOG_FILE="${VPSDAZI_HOME:-.}/catalog/tools.tsv"

ui_version() {
  echo "${VPSDAZI_VERSION:-1.0.0}"
}

# yes/no/unknown 转白话；其他值原样输出
ui_zh_yes_no() {
  case "${1:-unknown}" in
    yes) echo "是" ;;
    no) echo "否" ;;
    unknown|"") echo "无法确认" ;;
    *) echo "$1" ;;
  esac
}

# 开/关/无法确认（密码登录等）
ui_zh_on_off() {
  case "${1:-unknown}" in
    yes) echo "开" ;;
    no) echo "关" ;;
    *) echo "无法确认" ;;
  esac
}

# SSH 端口证据置信度转白话
ui_zh_ssh_confidence() {
  case "${1:-unknown}" in
    confirmed) echo "已确认（多处证据一致）" ;;
    partial) echo "部分确认（只有一类证据，动防火墙或 SSH 前请先核对）" ;;
    *) echo "无法确认（证据不足或冲突，绝不猜端口）" ;;
  esac
}

# awk 共用：execution_status（$16）+ type（$15）转中文。
# 卡面以 execution_status 为准，grade 列只是选型记录，不作「已审核」宣传。
UI_AWK_STATUS='function status_zh(s,t){ if(s=="enabled") return (t=="internal" ? "内置可执行" : "可执行"); if(s=="reviewed") return "已审核固定版本可执行"; if(s=="disabled") return "高风险隔离，不提供执行"; return "计划接入，尚未开放执行" }
function status_short(s,t){ if(s=="enabled") return (t=="internal" ? "内置可执行" : "可执行"); if(s=="reviewed") return "已审核可执行"; if(s=="disabled") return "高风险隔离"; return "计划接入" }'

ui_home() {
  detect_collect
  local mem_gb="未知" plan counts n_suggest n_ok n_later summary=""
  if [ "${D_MEM_MB:-unknown}" != "unknown" ]; then
    mem_gb=$(awk -v m="$D_MEM_MB" 'BEGIN{printf "%.1f GB", m/1024}')
  fi
  if command -v plan_generate >/dev/null 2>&1; then
    plan=$(plan_generate 2>/dev/null)
    if [ -n "$plan" ]; then
      counts=$(printf '%s\n' "$plan" | awk -F'|' '{c[$1]++} END{printf "%d %d %d", c["suggest"], c["ok"], c["later"]}')
      read -r n_suggest n_ok n_later <<<"$counts"
      summary=" ｜ 初始化：建议进一步处理 ${n_suggest} 项 · 已符合要求 ${n_ok} 项 · 需要检查 ${n_later} 项"
    fi
  fi
  echo "VPS 搭子 · vpsdazi $(ui_version)"
  echo "给 Debian / Ubuntu 用户的新机配置与日常维护向导"
  echo "本机：${D_OS_PRETTY:-未知系统} ｜ ${D_CPU:-未知} 核 CPU ｜ ${mem_gb} 内存 ｜ 系统盘已用 ${D_DISK_USED_PCT:-未知}%${summary}"
  if [ "${D_PROTECT_MODE:-no}" = "yes" ]; then
    echo "注意：检测到已有业务，进入保护模式，先看清再动，不当空机器处理。"
  fi
  echo ""
  echo "  1 新机一条龙 — 体检后按本机方案配置，危险操作单独确认"
  echo "  2 精选工具箱 — 按用途找工具，先看说明卡再决定用不用"
  echo "  3 按症状排查 — 机器慢、硬盘满、面板打不开时按顺序查"
  echo "  4 变更与恢复 — 看改过什么、备份在哪、怎么恢复"
  echo "  h 详细说明    0 退出"
  echo ""
  echo "输入数字选择。进入菜单不会修改系统；真正执行前会先给方案并请你确认。"
}

# 输入 h 时由 bin 调用的详细说明
ui_home_detail() {
  echo "== 详细说明（vpsdazi $(ui_version) 正式版）=="
  echo ""
  echo "  1 新机一条龙"
  echo "    做什么：先体检这台机器，给出本机方案，你确认后按顺序执行："
  echo "            更新基础包、时区与时间同步、日志限额、Swap/ZRAM 内存兜底、"
  echo "            BBR、SSH 公钥与加固、UFW 防火墙、Fail2ban，最后验收并给交接单。"
  echo "    好处：已经合适的项不折腾；改之前先备份，失败回滚该步。"
  echo "    代价：会改系统配置、可能联网装包；改 SSH 和防火墙有把自己关在门外的"
  echo "            风险，所以危险项单独确认、默认不做，并留限时自动恢复。"
  echo "    适合：刚买 VPS 的新手，或想把旧机器状态理清的人。"
  echo "    说明：Debian 12/13 可正式执行；Ubuntu 先体检、看方案、用工具箱，"
  echo "            一条龙写入待真机实测后再开放；其他系统只读体检。"
  echo "  2 精选工具箱"
  echo "    做什么：按用途找工具，每个工具一张说明卡：好处、坏处和代价、适合谁、"
  echo "            会不会改系统/联网/上传/耗流量、结果不能说明什么。"
  echo "    好处：不用到处复制来路不明的脚本；可执行的工具锁定审核版本并校验。"
  echo "    代价：标「计划接入」的现在只能看说明，不能通过搭子执行，收录不等于已审核。"
  echo "    适合：想查 IP、测三网线路、管 3x-ui、做备份的人。"
  echo "  3 按症状排查"
  echo "    做什么：机器慢、硬盘满、面板打不开、SSH 登不上等，按顺序查线索。"
  echo "    好处：先分清线索和可能原因，再决定动不动，不乱改参数。"
  echo "    代价：只读检查，不改系统；线索不等于根因，证据不足会明说无法确认。"
  echo "    适合：不知道问题出在哪的人。"
  echo "  4 变更与恢复"
  echo "    做什么：看搭子改过什么、备份放在哪、怎么恢复，含程序本身的回滚办法。"
  echo "    好处：改错有退路，备份位置和恢复步骤都写在明处。"
  echo "    代价：只读展示；真正恢复前还会再确认，不会直接覆盖在线配置。"
  echo "    适合：改过配置想确认或退回的人。"
  echo ""
  echo "原则：自动做该做的，不折腾已经好的；危险操作有保护，操作结束有解释。"
}

ui_status() {
  detect_collect
  echo "== 本机状态（本命令只查看，不修改系统）=="
  echo "版本：vpsdazi $(ui_version)"
  echo "系统：${D_OS_PRETTY:-未知}（${D_OS_ID:-unknown} ${D_OS_VERSION:-unknown}，${D_ARCH:-unknown}，内核 ${D_KERNEL:-unknown}）"
  echo "虚拟化：${D_VIRT:-unknown}（决定能不能改内核相关参数；容器里很多参数改不了）"
  echo "CPU：${D_CPU:-unknown} 核，负载 ${D_LOAD:-unknown}"
  echo "内存：${D_MEM_MB:-unknown} MB，可用 ${D_MEM_AVAIL_MB:-unknown} MB，Swap ${D_SWAP_MB:-unknown} MB（类型 ${D_SWAP_DETAIL:-unknown}），ZRAM $(ui_zh_yes_no "${D_ZRAM:-unknown}")，OOM 记录 ${D_OOM_COUNT:-unknown}"
  echo "磁盘：${D_DISK_TOTAL:-unknown}，已用率 ${D_DISK_USED_PCT:-unknown}（%），可用约 ${D_DISK_FREE_GB:-unknown} GB，inode 已用率 ${D_INODE_USED_PCT:-unknown}（%）"
  echo "基础包：缺失 ${D_PKG_MISSING:-unknown}（none 表示不缺，unknown 表示无法确认）"
  echo "SSH：监听端口 ${D_SSH_PORTS:-unknown}，端口证据 $(ui_zh_ssh_confidence "${D_SSH_PORTS_CONFIDENCE:-unknown}")，当前会话端口 ${D_SSH_SESSION_PORT:-unknown}，socket 激活 $(ui_zh_yes_no "${D_SSH_SOCKET:-unknown}")"
  echo "SSH 认证：密码登录 $(ui_zh_on_off "${D_SSH_PASSWORD:-unknown}")，公钥登录 $(ui_zh_on_off "${D_SSH_PUBKEY:-unknown}")，Fail2ban ${D_FAIL2BAN:-unknown}"
  echo "防火墙：${D_FW:-unknown}，规则 ${D_FW_RULES:-unknown} 条，入站默认 ${D_FW_DEFAULT_IN:-unknown}（deny 拒绝 / allow 放行）"
  echo "Docker 发布端口：${D_DOCKER_PUBLISHED:-unknown}（none 表示无发布，unknown 表示无法确认）"
  echo "IPv6：全局地址 $(ui_zh_yes_no "${D_IPV6_GLOBAL:-unknown}")，默认路由 $(ui_zh_yes_no "${D_IPV6_ROUTE:-unknown}")（有地址不等于能出网，两项分开看）"
  echo "网络：拥塞控制 ${D_BBR:-unknown}（BBR 是让拥塞时更稳的算法，内核支持 $(ui_zh_yes_no "${D_BBR_AVAILABLE:-unknown}")），队列 ${D_QDISC:-unknown}，DNS ${D_DNS:-unknown}"
  echo "时间：时区 ${D_TIMEZONE:-unknown}，同步 $(ui_zh_yes_no "${D_TIMESYNC:-unknown}")，同步服务 ${D_TIMESYNC_SERVICE:-unknown}"
  echo "日志：journal 约 ${D_JOURNAL_MB:-unknown} MB，上限 ${D_JOURNAL_LIMIT:-unknown}（unset 表示没设上限）"
  echo "服务：失败 ${D_FAILED_SERVICES:-unknown} 个，待重启 $(ui_zh_yes_no "${D_REBOOT_REQUIRED:-unknown}")，监听端口 ${D_LISTENERS:-unknown}，无法识别进程的监听 ${D_UNKNOWN_LISTENERS:-unknown}"
  echo "已有业务：3x-ui $(ui_zh_yes_no "${D_HAS_3XUI:-unknown}")，Docker $(ui_zh_yes_no "${D_HAS_DOCKER:-unknown}")，Nginx $(ui_zh_yes_no "${D_HAS_NGINX:-unknown}")"
  echo "环境：cloud-init 存在 $(ui_zh_yes_no "${D_CLOUD_INIT:-unknown}")、运行中 $(ui_zh_yes_no "${D_CLOUD_INIT_RUNNING:-unknown}")，软件包管理器被占用 $(ui_zh_yes_no "${D_APT_BUSY:-unknown}")"
  echo "配置来源：${D_CONFIG_SOURCE:-unknown}，保护模式：$(ui_zh_yes_no "${D_PROTECT_MODE:-unknown}")（原因：${D_PROTECT_REASONS:-unknown}）"
  echo "说明：无法确认的项会写 unknown 或「无法确认」，不猜。状态只代表已执行的检查，不等于绝对安全。"
}

# 方案预览：只展示 plan_generate 的结果，不执行。bin 负责在预览后问是否执行。
# 调用前若还没体检过，这里先体检一次；已体检则复用当前结果。
ui_plan_preview() {
  if [ -z "${D_OS_ID:-}" ]; then
    detect_collect
  fi
  local plan counts n_suggest n_ok n_later managed
  plan=$(plan_generate)
  counts=$(printf '%s\n' "$plan" | awk -F'|' '{c[$1]++} END{printf "%d %d %d", c["suggest"], c["ok"], c["later"]}')
  read -r n_suggest n_ok n_later <<<"$counts"
  if [ "${D_CONFIG_SOURCE:-unknown}" = "vpsdazi" ]; then
    managed="是（有搭子记录）"
  else
    managed="否（第一次运行不等于没配置过）"
  fi
  echo "初始化完成度：建议进一步处理 ${n_suggest} 项｜已符合要求 ${n_ok} 项｜需要检查 ${n_later} 项｜已由搭子管理 ${managed}"
  echo "结论：先处理「建议进一步处理」里有证据的项；已符合的别折腾；需要检查的先确认再动。"
  echo ""
  local cat title items
  for cat in suggest ok later; do
    case "$cat" in
      suggest) title="-- 建议进一步处理（有证据才建议，不是说你没配置过）--" ;;
      ok) title="-- 已符合要求（已经合适，不折腾）--" ;;
      later) title="-- 需要检查（暂不处理，证据不足或需你确认）--" ;;
    esac
    echo "$title"
    items=$(printf '%s\n' "$plan" | awk -F'|' -v c="$cat" '$1==c{print "  · "$2"："$3}')
    if [ -n "$items" ]; then
      printf '%s\n' "$items"
    else
      echo "  （无）"
    fi
  done
  echo "-- 已由搭子管理 --"
  if [ "${D_CONFIG_SOURCE:-unknown}" = "vpsdazi" ]; then
    echo "  · 检测到搭子记录：下次会对比差异，你手改过的地方先问你，不直接覆盖。"
  else
    echo "  · 暂无搭子管理记录：现有配置按实际状态判断，不当空机器。"
  fi
  echo ""
  echo "执行顺序：检查机器 → 给出本机方案 → 基础配置 → 按需要调性能 → 验收交接单。"
  echo "普通配置整体确认一次连续完成；改 SSH、防火墙等危险操作单独确认，默认不做。"
  echo "执行入口：菜单选 1，或运行 vpsdazi check 后按提示确认；只想预览用 vpsdazi check --plan。"
}

# 体检 + 方案预览（保留函数名；本身不执行，bin 负责问是否执行）
ui_check() {
  detect_collect
  echo "== 新机一条龙 · 体检和本机方案（预览，不执行）=="
  echo "先看清这台机器和方案，再决定要不要执行；预览不会改系统、不会装软件。"
  echo ""
  ui_status
  echo ""
  ui_plan_preview
}

# 工具说明卡：字段必须齐全，缺字段测试会失败。
# 新 schema 共 18 列：$15 type、$16 execution_status、$17 risk、$18 reviewed。
ui_tool_card() {
  local id="$1" line
  line=$(awk -F'\t' -v id="$id" '$1==id{print; exit}' "$CATALOG_FILE")
  if [ -z "$line" ]; then echo "没找到工具：$id"; return 2; fi
  echo "$line" | awk -F'\t' -v id="$id" "$UI_AWK_STATUS"'{
    print "== " $3 " =="
    split($2,a,":"); gname=(a[1]=="1"?"第一类 开机调优（单项入口）":a[1]=="2"?"第二类 网络搭建（只收 3x-ui 线）":"第三类 VPS 更好用")
    type_zh=($15=="internal"?"内置":$15=="external"?"第三方":"未标注")
    risk=($17==""?"未标注":$17)
    reviewed=($18==""||$18=="unknown"||$18=="none"?"未审核":$18)
    print "分类：" gname " · 子类 " a[2] "　来源类型：" type_zh
    print "执行状态：" status_zh($16,$15) "（风险：" risk "；审核日期：" reviewed "）"
    print "做什么：" $7
    print "有什么好处：" $10
    print "坏处和代价：" $11 "；成本：" $6
    print "适合：" $12
    print "不适合：" $13
    print "影响：" $14
    print "结果不能说明什么：" $8
    print "来源：" $4
    if ($16=="enabled" || $16=="reviewed") {
      print "运行：vpsdazi run " id "（执行前还会说明影响并请你确认；第三方脚本锁定审核版本并校验）"
    } else if ($16=="disabled") {
      print "这个工具高风险隔离，搭子不提供执行入口；说明卡只用来帮你判断，不要照着乱跑。"
    } else {
      print "这个工具计划接入，尚未开放执行：现在只能看说明卡。收录不等于已审核，不要把说明当成安全保证。"
    }
  }'
}

# 三大类名称：第一类是单项入口（与首页一条龙分开说清），第二类只收 3x-ui 线
ui_group_name() {
  case "$1" in
    1) echo "第一类 开机调优（单项入口）" ;;
    2) echo "第二类 网络搭建（只收 3x-ui 这一条线）" ;;
    3) echo "第三类 VPS 更好用" ;;
  esac
}
ui_group_intro() {
  case "$1" in
    1) echo "做什么：更新、时区、日志、SSH、防火墙、内存和 BBR 的单项工具，一次只处理一件事。好处：只想调一项时不用跑整套。代价：可执行的单项运行后会改对应配置，执行前会确认。适合：已配好大半、只补一项的人。和首页 1 的区别：首页 1 是一条龙，按顺序把整套做完；这里是单项入口，不会自动连着做下一项。" ;;
    2) echo "做什么：以 3x-ui 为主，含安装、状态、安全、备份、恢复、更新，和直接配套的域名证书、IP 信誉、三网回程验收。好处：搭建和验收一条线看清。代价：面板是管理入口必须保护，检测要联网。适合：用 3x-ui 的人。其他网络工具不在这一类，去第三类找。" ;;
    3) echo "做什么：状态、测评测速、Docker、备份、监控和高风险专区。好处：日常把 VPS 用好。代价：测评测速耗流量，高风险项可能丢数据。适合：日常维护和排查的人。" ;;
  esac
}
ui_toolbox_group() {
  local g="$1"
  echo "== $(ui_group_name "$g") =="
  ui_group_intro "$g"
  echo ""
  awk -F'\t' -v g="$g" "$UI_AWK_STATUS"'!/^#/{ split($2,a,":"); if(a[1]!=g) next
    if (a[2]!=prev) { print "-- 子类 " a[2] " --"; prev=a[2] }
    print "  " $1 "　" $3 "　[" status_short($16,$15) "] " $7 }' "$CATALOG_FILE"
}

# 我的常用五工具：执行状态以目录实际记录为准，不写死宣传
ui_favorite_five() {
  local id label info name status
  for id in xui ipquality tcpquality nodequality tcpfit; do
    case "$id" in
      xui) label="3x-ui 管理" ;;
      ipquality) label="IP 信誉" ;;
      tcpquality) label="三网回程" ;;
      nodequality) label="综合测评" ;;
      tcpfit) label="进阶调优" ;;
      *) label="$id" ;;
    esac
    info=$(awk -F'\t' -v id="$id" "$UI_AWK_STATUS"'$1==id{print $3 "\t" status_zh($16,$15); exit}' "$CATALOG_FILE")
    if [ -n "$info" ]; then
      name=$(printf '%s' "$info" | cut -f1)
      status=$(printf '%s' "$info" | cut -f2)
      echo "  $id　$name — $status"
    else
      echo "  $id　$label — 目录里没找到，无法确认"
    fi
  done
}

ui_toolbox_list() {
  echo "== 精选工具箱 =="
  echo "三大类：1 开机调优（单项入口），2 网络搭建（只收 3x-ui 线），3 VPS 更好用。"
  echo "收录可以多，一个问题优先推荐一个工具。可执行的工具运行前会确认；标「计划接入」的只能看说明，收录不等于已审核。"
  echo ""
  echo "-- 我的常用（五工具）--"
  ui_favorite_five
  echo "  运行可执行工具：vpsdazi run <工具ID>，例如 vpsdazi run tcpquality"
  local fav="" recent=""
  if command -v state_favorites >/dev/null 2>&1; then fav=$(state_favorites); fi
  if command -v state_recent >/dev/null 2>&1; then recent=$(state_recent); fi
  if [ -n "$fav" ]; then echo "我的收藏：$(echo "$fav" | paste -sd' ' -)"; else echo "我的收藏：暂无，用 vpsdazi toolbox fav <工具ID> 收藏"; fi
  if [ -n "$recent" ]; then echo "最近使用：$(echo "$recent" | paste -sd' ' -)"; else echo "最近使用：暂无记录"; fi
  echo ""
  echo "-- 我想做什么（新手按需求找）--"
  echo "  查 IP 质量→ipquality　查三网线路→tcpquality　给 VPS 跑分→nodequality"
  echo "  检查机器状态→第三类　管理面板和服务→xui　检查安全与端口→vpsdazi ports"
  echo "  搜索工具名或问题：vpsdazi toolbox search 回程（也支持 硬盘满、IP风险、面板、备份）"
  echo "  查看全部分类与工具：下面三大类；老手直接敲 vpsdazi toolbox <工具ID> 快速直达。"
  echo ""
  local g
  for g in 1 2 3; do ui_toolbox_group "$g"; echo ""; done
  echo "看某一类：vpsdazi toolbox 1（或 2、3）"
  echo "看说明卡：vpsdazi toolbox <工具ID>，例如 vpsdazi toolbox tcpquality"
  echo "运行工具：vpsdazi run <工具ID>（仅限标可执行的工具，执行前会确认）"
  echo "搜索：vpsdazi toolbox search 三网"
}

ui_toolbox_search() {
  local q="$1" hits
  hits=$(awk -F'\t' -v q="$q" "$UI_AWK_STATUS"'!/^#/ && (index($3,q)||index($7,q)||index($9,q)||index($1,q)){print "  " $1 "　" $3 "　[" status_short($16,$15) "] " $7}' "$CATALOG_FILE")
  if [ -z "$hits" ]; then
    echo "没搜到「$q」。换个说法试试：三网、回程、硬盘满、IP风险、面板、备份。"
    return 0
  fi
  echo "搜索「$q」的结果："
  echo "$hits"
}

ui_history() {
  echo "== 变更与恢复 =="
  echo "做什么：看搭子改过什么、备份在哪、怎么恢复。好处是改错有退路；本页只读展示，不执行恢复。"
  echo ""
  local dir=""
  if command -v state_dir >/dev/null 2>&1; then
    dir=$(state_dir)
    echo "状态与备份位置：$dir（变更记录 history.log，配置备份在 backups/ 下，按时间与模块分目录，含 manifest.tsv 清单）"
    if [ -f "$dir/baseline.txt" ]; then
      echo "基线：已保存（baseline.txt，第一次配置完成时的状态快照，以后对比磁盘、端口、服务变化）"
    else
      echo "基线：尚未保存（完成一次一条龙验收后会存一份状态快照）"
    fi
    echo ""
  fi
  if command -v state_history >/dev/null 2>&1 && state_history; then
    echo ""
    echo "以上是本机真实变更记录（时间|模块|动作|详情）。"
  else
    echo "尚无变更记录：搭子还没有修改过这台机器，所以没有可恢复的备份。"
    echo "这不代表机器没配置过，只代表搭子还没改过它。"
  fi
  echo ""
  echo "怎么恢复（说明，恢复前还会再确认，不会直接覆盖在线配置）："
  echo "  · 一条龙某一步失败时会自动回滚该步，不用你手动处理。"
  echo "  · 改 SSH 后有 10 分钟限时自动恢复：验证新登录成功后，按执行时打印的命令取消；"
  echo "    不取消则到时自动恢复旧配置并重载，防把自己关在门外。"
  echo "  · 手动恢复某个配置文件：先看 backups/ 里对应目录的 manifest.tsv，确认原路径和"
  echo "    修改前校验和，对比有没有手改，再把备份文件放回原路径并验证服务。"
  echo "  · 程序本身出问题：重跑一行安装更新，或用安装脚本的 --rollback 切回上一版本"
  echo "    （见恢复指南 docs/recovery-guide.md）。卸载、恢复配置、删备份是三件分开的事。"
  echo ""
  echo "备份分三层：配置恢复、应用恢复（如 3x-ui 数据库）、异地备份。本机副本不是异地容灾，机器坏了本机备份也跟着没。"
}

# 服务与端口视图（只读）：本机监听 ≠ 防火墙允许 ≠ 公网真实可达
ui_ports() {
  detect_collect
  echo "== 服务与端口视图（只读）=="
  echo "先说清：本机监听不等于防火墙放行，更不等于公网一定能连上。外部可达性不扫描、不猜，标未知。"
  echo ""
  echo "SSH：本机监听端口 ${D_SSH_PORTS:-unknown}（证据 $(ui_zh_ssh_confidence "${D_SSH_PORTS_CONFIDENCE:-unknown}")）｜防火墙 ${D_FW:-unknown}，规则 ${D_FW_RULES:-unknown} 条，入站默认 ${D_FW_DEFAULT_IN:-unknown}｜外部可达 未知（需从你电脑实际连接验证）"
  echo "IPv6：全局地址 $(ui_zh_yes_no "${D_IPV6_GLOBAL:-unknown}")，默认路由 $(ui_zh_yes_no "${D_IPV6_ROUTE:-unknown}")（IPv4 能通不代表 IPv6 能通）"
  echo ""
  echo "-- 本机监听详情（协议 地址:端口 进程）--"
  local detail="${D_LISTENER_DETAIL:-}"
  if [ -n "$detail" ] && [ "$detail" != "unknown" ]; then
    local line proto addr proc rest note
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      read -r proto addr proc rest <<<"$line"
      proc="${proc:-unknown}"
      note=""
      case "$proc" in
        *x-ui*) note=" ← 面板候选（x-ui 进程，管理入口，优先确认来源限制）" ;;
        *xray*) note=" ← 业务端口（xray 进程，与面板端口分开看）" ;;
        unknown) note=" ← 进程无法识别（可能需要 root 才能看到进程名）" ;;
      esac
      echo "  ${proto:-?} ${addr:-?} ${proc}${note}"
    done <<EOF
$detail
EOF
  else
    echo "  拿不到进程关联的监听详情（可能需要 root，或系统工具缺失）。本机监听端口：${D_LISTENERS:-unknown}"
    echo "  进程看不到时不猜哪个是面板、哪个是业务端口。"
  fi
  echo "无法识别进程的监听端口：${D_UNKNOWN_LISTENERS:-unknown}（none 表示没有；有的话先确认是什么业务，再动防火墙）"
  echo ""
  echo "-- Docker 发布端口（单列）--"
  case "${D_DOCKER_PUBLISHED:-unknown}" in
    none) echo "  无容器发布端口（或没有 Docker）。" ;;
    unknown) echo "  无法确认（Docker 不在、无权限或查询失败），不等于没有发布。" ;;
    *)
      echo "  发布：${D_DOCKER_PUBLISHED}"
      echo "  提醒：Docker 发布端口可能绕过 UFW 常规规则，UFW 显示拒绝也可能实际对外。"
      echo "  看绑定地址：127.0.0.1 是仅本机，0.0.0.0 是对外监听。"
      ;;
  esac
  echo ""
  echo "已有业务检测：3x-ui $(ui_zh_yes_no "${D_HAS_3XUI:-unknown}")，Docker $(ui_zh_yes_no "${D_HAS_DOCKER:-unknown}")，Nginx $(ui_zh_yes_no "${D_HAS_NGINX:-unknown}")"
  echo "结论：以上是本机证据；端口开着但防火墙或云安全组没放行，外部照样打不开，云安全组在本机看不到。"
  echo "下一步：要验证公网可达，从你自己的电脑实际连接一次，不要对服务器做全端口扫描。"
}

# 脱敏诊断报告：允许字段清单，默认不含密码/私钥/令牌/订阅/完整配置。
# 新增字段只加非敏感的状态项；监听详情、Docker 发布地址等不进报告。
ui_report() {
  detect_collect
  local docker_pub="无法确认"
  case "${D_DOCKER_PUBLISHED:-unknown}" in
    none) docker_pub="无" ;;
    unknown) docker_pub="无法确认" ;;
    *) docker_pub="有（详情不进脱敏报告）" ;;
  esac
  echo "VPS 搭子 · 脱敏诊断报告（vpsdazi $(ui_version)）"
  echo "（只含下面允许字段；不含密码、私钥、令牌、订阅链接和完整配置，可复制去论坛求助）"
  echo ""
  echo "系统：${D_OS_PRETTY:-未知}，架构 ${D_ARCH:-unknown}，虚拟化 ${D_VIRT:-unknown}"
  echo "资源：${D_CPU:-unknown} 核，内存 ${D_MEM_MB:-unknown} MB，Swap ${D_SWAP_MB:-unknown} MB（${D_SWAP_DETAIL:-unknown}），磁盘已用 ${D_DISK_USED_PCT:-unknown}%，inode 已用 ${D_INODE_USED_PCT:-unknown}%"
  echo "SSH：监听端口 ${D_SSH_PORTS:-unknown}（证据 ${D_SSH_PORTS_CONFIDENCE:-unknown}），密码登录 $(ui_zh_on_off "${D_SSH_PASSWORD:-unknown}")，公钥登录 $(ui_zh_on_off "${D_SSH_PUBKEY:-unknown}")，Fail2ban ${D_FAIL2BAN:-unknown}"
  echo "防火墙：${D_FW:-unknown}，规则 ${D_FW_RULES:-unknown} 条，入站默认 ${D_FW_DEFAULT_IN:-unknown}，Docker 发布端口 ${docker_pub}"
  echo "IPv6：全局地址 $(ui_zh_yes_no "${D_IPV6_GLOBAL:-unknown}")，默认路由 $(ui_zh_yes_no "${D_IPV6_ROUTE:-unknown}")，拥塞控制 ${D_BBR:-unknown}"
  echo "时间：时区 ${D_TIMEZONE:-unknown}，同步 $(ui_zh_yes_no "${D_TIMESYNC:-unknown}")（${D_TIMESYNC_SERVICE:-unknown}）"
  echo "服务：失败 ${D_FAILED_SERVICES:-unknown} 个，待重启 $(ui_zh_yes_no "${D_REBOOT_REQUIRED:-unknown}")，已有 3x-ui $(ui_zh_yes_no "${D_HAS_3XUI:-unknown}") / Docker $(ui_zh_yes_no "${D_HAS_DOCKER:-unknown}") / Nginx $(ui_zh_yes_no "${D_HAS_NGINX:-unknown}")"
  echo "保护模式：$(ui_zh_yes_no "${D_PROTECT_MODE:-unknown}")，配置来源：${D_CONFIG_SOURCE:-unknown}"
  echo ""
  echo "结论：以上是本机只读证据。影响：外部可达性、云安全组和域名证书不在本报告内，未知就是未知。"
  echo "下一步：把报告和你的问题一起发；不要另外贴密码、私钥、订阅链接。"
  echo "敏感信息：已按允许字段清单脱敏，未做正则替换凑数。"
}
