# shellcheck shell=bash
# 工具箱执行层：按 catalog/tools.tsv 的 type/execution_status 分发。
# - internal+enabled：调用 exec.sh 的 step_*，或本文件自带的只读简版输出。
# - external+reviewed：五工具锁定适配器。入口脚本锁定 commit + sha256，
#   下载到临时目录、校验通过、用户确认后才运行；校验不符绝不执行。
# - reference：只打印说明，计划接入，尚未开放执行，返回 2。
# - disabled：高风险隔离，不提供执行，返回 2。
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

# 打印说明卡（简版，字段位置按 18 列新 schema）
# 1 id 2 category 3 name 4 upstream 5 grade 6 cost 7 desc 8 cannot
# 9 keywords 10 benefit 11 downside 12 suitable 13 not_suitable 14 effects
# 15 type 16 execution_status 17 risk 18 reviewed
tool_print_card() {
  local line="$1"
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
  }'
}

tool_history() {
  # $1=动作 $2=详情；history_append 存在才记录，不记敏感输出
  if declare -F history_append >/dev/null 2>&1; then
    history_append toolbox "$1" "$2" || true
  fi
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

# 写入类单项入口的把关：与一条龙同一标准（交互终端、root、已实测系统）。
# 工具箱入口不能绕过一条龙的写入限制；只读工具和已审核外部工具不走这里。
# 隔离测试模式（TEST_MODE + 绝对 SYSROOT）放行，执行层仍逐项确认。
tool_write_gate() {
  # 单项步依赖检测字段（磁盘、缺失包、SSH 端口等），先检测再判断
  if [ -z "${D_OS_ID:-}" ] && declare -F detect_collect >/dev/null 2>&1; then
    detect_collect || true
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    case "${VPSDAZI_SYSROOT:-}" in
      /*) return 0 ;;
    esac
  fi
  if ! tool_is_tty; then
    echo "没有交互终端，不执行写入。需要执行时请在终端里手动运行。" >&2
    return 1
  fi
  if [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    echo "修改系统需要管理员权限。请用 sudo 重新运行：sudo vpsdazi" >&2
    return 1
  fi
  if declare -F detect_support_level >/dev/null 2>&1; then
    local level
    level=$(detect_support_level)
    case "$level" in
      supported) ;;
      ubuntu-untested)
        echo "Ubuntu 尚未完成实机测试：写入类功能暂不开放，只读检查和已审核外部工具可用。等实测通过后会开放。" >&2
        return 1
        ;;
      debian-untested)
        echo "这个 Debian 版本尚未实测：写入类功能暂不开放。等实测通过后会开放。" >&2
        return 1
        ;;
      *)
        echo "没有识别为受支持的系统（Debian 12/13）：写入类功能不开放，只做只读检查。" >&2
        return 1
        ;;
    esac
  fi
  return 0
}

# ---------- 只读简版输出（可用 detect_collect 的 D_* 字段） ----------

tool_detect_refresh() {
  if declare -F detect_collect >/dev/null 2>&1; then
    detect_collect || true
  fi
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
  if [ -n "${D_LISTENER_DETAIL:-}" ]; then
    echo "监听明细（协议 地址:端口 进程）："
    printf '%s\n' "$D_LISTENER_DETAIL"
  fi
  echo "未知监听端口：${D_UNKNOWN_LISTENERS:-unknown}"
  echo "Docker 发布端口：${D_DOCKER_PUBLISHED:-unknown}"
  echo "说明：本机检查不能证明云安全组已放行；Docker 发布端口可能绕过 UFW 常规规则，要单独看。"
}

tool_readonly_listeners() {
  tool_detect_refresh
  echo "== 端口占用与暴露（只读）=="
  if [ -n "${D_LISTENER_DETAIL:-}" ]; then
    echo "协议 地址:端口 进程："
    printf '%s\n' "$D_LISTENER_DETAIL"
  elif command -v ss >/dev/null 2>&1; then
    ss -tlnp 2>/dev/null || ss -tln 2>/dev/null || echo "无法读取监听表（权限或工具缺失），无法确认。"
  else
    echo "本机监听端口：${D_LISTENERS:-unknown}（没有 ss 命令，明细无法确认）"
  fi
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
    cert=$(printf '' | openssl s_client -connect "$domain:443" -servername "$domain" 2>/dev/null \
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

tool_backup_list() {
  local dir=""
  if declare -F state_dir >/dev/null 2>&1; then
    dir="$(state_dir)/backups"
  elif [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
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
    echo "本机还没有 $id（发行版包 $pkg）。安装会联网下载并改系统装包。"
    tool_require_fn confirm_yes "安装 $pkg" || return 1
    if ! confirm_yes "确认安装 $pkg 并运行 $id 吗？"; then
      echo "已取消，没有安装。"
      return 2
    fi
    if ! command -v apt-get >/dev/null 2>&1; then
      echo "没有 apt-get，无法自动安装；请按你的发行版手动安装 $pkg。" >&2
      return 1
    fi
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg"; then
      echo "安装 $pkg 失败，未运行 $id。" >&2
      return 1
    fi
    tool_history run "$id installed pkg=$pkg"
  fi
  # 需要目标参数的工具：没给参数就问，给了就透传
  case "$id" in
    mtr)
      if [ "$#" -eq 0 ]; then
        local host=""
        printf '输入要持续探测的目标（域名或 IP）：'
        IFS= read -r host || return 2
        case "$host" in
          ''|*[!A-Za-z0-9.:-]*)
            echo "目标格式不对：$host" >&2; return 2 ;;
        esac
        set -- "$host"
      fi
      ;;
    iperf3)
      if [ "$#" -eq 0 ]; then
        local server=""
        printf '输入对端 iperf3 服务端地址（对端要先跑 iperf3 -s）：'
        IFS= read -r server || return 2
        case "$server" in
          ''|*[!A-Za-z0-9.:-]*)
            echo "地址格式不对：$server" >&2; return 2 ;;
        esac
        set -- -c "$server"
      fi
      echo "提醒：iperf3 测速会耗流量，测的是你和对端之间这一段。"
      ;;
    rsync)
      if [ "$#" -eq 0 ]; then
        echo "rsync 需要源和目标参数，例如：vpsdazi run rsync -av /源目录/ user@主机:/目标目录/"
        echo "先加 -n 预览（只看不动）确认没问题，再去掉 -n 真跑。含 --delete 的命令会同步删除目标多余文件，务必先预览。"
        return 2
      fi
      local arg
      for arg in "$@"; do
        case "$arg" in
          --delete|--delete-*)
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
  echo "运行：$id $*"
  "$id" "$@"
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
#   它会二次下载 BenchOS 与 Hardware/IP/Net 测试脚本（未逐一锁定，如实说明），
#   结果上传 api.nodequality.com 生成在线报告，交互询问测哪几项，需 root 挂载。
# - tcpfit：README 官方 tcpfit.sh 无参进菜单；会自装到 /usr/local/bin/tcpfit
#   （按版本号回拉 v0.5.9 并校验版本一致），改网络参数，可 rollback；
#   默认设 TCPFIT_NO_TELEMETRY=1 关闭其匿名计数请求。
tool_lock_field() {
  # $1=id $2=字段：repo|commit|path|sha256|args|env|impact
  case "$1:$2" in
    xui:repo) echo "MHSanaei/3x-ui" ;;
    xui:commit) echo "a799a77269b117901457aaee88db963c04d08c00" ;;
    xui:path) echo "install.sh" ;;
    xui:sha256) echo "9ccb6639d8cb7d268a161d4f9a668116d504cfb47df88fe3fc69d4ad3b972c72" ;;
    xui:args) echo "v3.12.0" ;;
    xui:env) echo "" ;;
    xui:impact) echo "联网下载 3x-ui v3.12.0 发布包并安装到系统（装服务、生成随机面板账号密码和访问路径）；面板是管理入口，装完必须保护好端口和凭据" ;;

    ipquality:repo) echo "xykt/IPQuality" ;;
    ipquality:commit) echo "7eb9bd0be893e9fe639afa1f0978242ddbd80309" ;;
    ipquality:path) echo "ip.sh" ;;
    ipquality:sha256) echo "7e2004d84d42d154da92ddcf24fc0408eea18992d38e5e17aeec528d11f46363" ;;
    ipquality:args) echo "-p" ;;
    ipquality:env) echo "" ;;
    ipquality:impact) echo "联网把本机 IP 发给外部数据源查询信誉；-p 隐私模式不生成在线报告链接；缺依赖（jq/curl/bc 等）时脚本会询问是否安装；少量流量，不改系统配置" ;;

    tcpquality:repo) echo "ibsgss/TcpQuality" ;;
    tcpquality:commit) echo "fb421a605f3e9490c49bffdf7048486c88452625" ;;
    tcpquality:path) echo "runTcpQuality.sh" ;;
    tcpquality:sha256) echo "b5fbc67029e6c9371a3fc4cc0c191661c419b5e5c06fe475831ca748f94e675f" ;;
    tcpquality:args) echo "--no-rank-upload" ;;
    tcpquality:env) echo "TCPQUALITY_RAW_BASE=https://raw.githubusercontent.com/ibsgss/TcpQuality/fb421a605f3e9490c49bffdf7048486c88452625" ;;
    tcpquality:impact) echo "联网下载临时 Debian rootfs 在 chroot 里查三网回程（需 root）；默认仅查线路、不测速、不上传报告；二次下载的 core/rootfs 脚本已钉到同一锁定 commit，rootfs 镜像由其脚本校验" ;;

    nodequality:repo) echo "LloydAsp/NodeQuality" ;;
    nodequality:commit) echo "a92fca6c0067df29ddd03fdc2fee6f3000f64545" ;;
    nodequality:path) echo "NodeQuality.sh" ;;
    nodequality:sha256) echo "4e1b25894cadf908ef61fb0d9ce874a75524c6dafc2ea26f0477107288e0c018" ;;
    nodequality:args) echo "" ;;
    nodequality:env) echo "" ;;
    nodequality:impact) echo "联网下载 BenchOS 临时系统并挂载运行综合测试（需 root），耗时耗流量；它还会二次下载 Hardware/IP/Net 测试脚本（那部分未逐一锁定，以其上游当时版本为准）；测试结果会上传到 api.nodequality.com 生成在线报告" ;;

    tcpfit:repo) echo "Kylin010/tcpfit" ;;
    tcpfit:commit) echo "38fbf5af30daf87735f2ffbc5e0905033ee2b86e" ;;
    tcpfit:path) echo "tcpfit.sh" ;;
    tcpfit:sha256) echo "8331cc40950229a3280ce32406330a85b1a3d21ba398a4db3dc7e25c39783741" ;;
    tcpfit:args) echo "" ;;
    tcpfit:env) echo "TCPFIT_NO_TELEMETRY=1" ;;
    tcpfit:impact) echo "进 tcpfit 菜单做 TCP 调优：会改多项网络参数、自装到 /usr/local/bin/tcpfit；拐点/带宽测试可能耗大量流量（脚本内会先估算并询问）；已关闭其匿名计数请求；改动可用菜单 rollback 回滚" ;;

    *) echo "" ;;
  esac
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

# 系统路径前缀：测试模式 + SYSROOT 时加前缀（与 exec.sh 约定一致）
tool_sysroot_path() {
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_SYSROOT:-}" ]; then
    case "$VPSDAZI_SYSROOT" in
      /*) printf '%s%s\n' "${VPSDAZI_SYSROOT%/}" "$1"; return 0 ;;
    esac
  fi
  printf '%s\n' "$1"
}

# xui 已安装：只查状态 + 备份数据库 + 安全提醒，绝不重装
tool_xui_installed_check() {
  echo "== 3x-ui 已安装：状态检查（不重装、不改配置）=="
  if command -v systemctl >/dev/null 2>&1; then
    echo "服务状态：$(systemctl is-active x-ui 2>/dev/null || echo '无法确认（服务名可能不同或无权限）')"
  else
    echo "服务状态：没有 systemctl，无法确认。"
  fi
  if command -v ss >/dev/null 2>&1; then
    echo "相关监听（x-ui 面板 / xray 业务进程）："
    ss -tlnp 2>/dev/null | grep -E 'x-ui|xray' || echo "  没看到 x-ui/xray 监听进程（可能没在运行，或无权限看进程名），无法确认面板端口。"
  else
    echo "没有 ss，无法确认监听端口。"
  fi
  local db dest_dir dest
  db=$(tool_sysroot_path /etc/x-ui/x-ui.db)
  if [ -f "$db" ]; then
    if declare -F state_dir >/dev/null 2>&1; then
      dest_dir="$(state_dir)/backups/xui-$(date +%Y%m%d%H%M%S)"
    elif [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
      dest_dir="$VPSDAZI_STATE_DIR/backups/xui-$(date +%Y%m%d%H%M%S)"
    else
      dest_dir="${XDG_STATE_HOME:-$HOME/.local/state}/vpsdazi/backups/xui-$(date +%Y%m%d%H%M%S)"
    fi
    dest="$dest_dir/x-ui.db"
    if mkdir -p "$dest_dir" && cp "$db" "$dest" && chmod 600 "$dest"; then
      echo "数据库已备份：$dest（权限 600；含面板账号等敏感信息，不要外发）"
    else
      echo "数据库备份失败：$db -> $dest，请检查权限和磁盘空间。" >&2
      tool_history run "xui check backup-failed"
      return 1
    fi
  else
    echo "没找到数据库 $db，无法备份（可能装在别的位置），无法确认。"
  fi
  echo "安全提醒：面板端口不要裸奔公网弱口令；确认强密码、已开 2FA、面板走 HTTPS 或仅本机/隧道访问；升级前先备份数据库。"
  tool_history run "xui check exit=0"
  return 0
}

# 外部适配器通用流程：说明 -> 确认 -> 下载 -> 校验 -> 运行 -> 清理 -> 记录
tool_run_external() {
  local id="$1"; shift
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
    xui|tcpfit) danger=1 ;;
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

  local url="https://raw.githubusercontent.com/$repo/$commit/$path"
  echo "== 运行已审核工具：$id =="
  echo "来源：https://github.com/$repo"
  echo "锁定版本：commit $commit"
  echo "脚本：$path（sha256 $sha）"
  echo "将执行：bash $path $args_str"
  [ -n "$env_str" ] && echo "运行环境：$env_str"
  echo "影响：$impact"

  if [ "$danger" -eq 1 ]; then
    tool_require_fn confirm_danger "运行 $id" || return 1
    if ! confirm_danger "确认运行 $id 吗？这是危险确认，输入 y 才继续。"; then
      echo "已取消，没有下载也没有运行。"
      return 2
    fi
  else
    tool_require_fn confirm_yes "运行 $id" || return 1
    if ! confirm_yes "确认运行 $id 吗？"; then
      echo "已取消，没有下载也没有运行。"
      return 2
    fi
  fi

  if ! command -v curl >/dev/null 2>&1; then
    echo "没有 curl，无法下载锁定脚本，未执行。" >&2
    return 1
  fi
  local tmpdir script actual rc
  tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/vpsdazi-tool.XXXXXX") || {
    echo "无法创建临时目录，未执行。" >&2; return 1; }
  script="$tmpdir/$path"
  if ! curl -fsSL "$url" -o "$script"; then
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
  # args_str 是锁定表里的固定字符串，按空格拆分；env_str 同理只允许 VAR=value
  local -a run_args=() run_env=()
  # shellcheck disable=SC2206
  [ -n "$args_str" ] && run_args=($args_str)
  # shellcheck disable=SC2206
  [ -n "$env_str" ] && run_env=($env_str)
  if [ "${#run_env[@]}" -gt 0 ]; then
    env "${run_env[@]}" bash "$script" "${run_args[@]+"${run_args[@]}"}"
  else
    bash "$script" "${run_args[@]+"${run_args[@]}"}"
  fi
  rc=$?
  rm -rf "$tmpdir"
  tool_history run "$id exit=$rc"
  echo "$id 已结束，退出码 $rc。"
  return "$rc"
}

# ---------- 主分发 ----------

tool_run() {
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
        f_down f_suit f_notsuit f_effects f_type f_status f_risk f_reviewed
  IFS="$(printf '\t')" read -r f_id f_cat f_name f_up f_grade f_cost f_desc \
    f_cannot f_kw f_benefit f_down f_suit f_notsuit f_effects f_type \
    f_status f_risk f_reviewed <<EOF
$line
EOF
  # 用不到的字段也要引用一次，避免 set -u 与 shellcheck 误报
  : "$f_id" "$f_cat" "$f_up" "$f_grade" "$f_cost" "$f_desc" "$f_cannot" \
    "$f_kw" "$f_benefit" "$f_down" "$f_suit" "$f_notsuit" "$f_effects" "$f_risk" "$f_reviewed"

  case "$f_status" in
    reference)
      tool_print_card "$line"
      echo "$f_name：计划接入，尚未开放执行。现在只看说明，不要照着来源链接手动乱跑未审核脚本。"
      return 2
      ;;
    disabled)
      tool_print_card "$line"
      echo "$f_name：高风险隔离，不提供执行。这类操作可能清盘、开不了机或失联，正式版不开放入口。"
      return 2
      ;;
    reviewed)
      if [ "$f_type" != "external" ]; then
        echo "$id 状态异常（reviewed 但类型不是 external），已拒绝执行。" >&2
        return 2
      fi
      if [ "$id" = "xui" ]; then
        local xui_dir
        xui_dir=$(tool_sysroot_path /usr/local/x-ui)
        if [ -d "$xui_dir" ] || command -v x-ui >/dev/null 2>&1; then
          tool_xui_installed_check
          return $?
        fi
        echo "本机未检测到 3x-ui（$xui_dir 不存在且没有 x-ui 命令），下面是安装流程。"
      fi
      tool_run_external "$id" "$@"
      return $?
      ;;
    enabled)
      if [ "$f_type" != "internal" ]; then
        echo "$id 状态异常（enabled 但类型不是 internal），已拒绝执行。" >&2
        return 2
      fi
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
        overview) tool_readonly_overview; return $? ;;
        firewall-check) tool_readonly_firewall; return $? ;;
        listeners) tool_readonly_listeners; return $? ;;
        failed-services) tool_readonly_failed; return $? ;;
        apt-diagnose) tool_readonly_apt_diagnose; return $? ;;
        dns-cert) tool_readonly_dns_cert "${1:-}"; return $? ;;
        backup-local) tool_backup_list; return $? ;;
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
