# shellcheck shell=bash
# D_* 是给其他模块读的对外字段，单文件看似未使用；awk 程序里的 $ 是 awk 字段不是 shell 变量
# shellcheck disable=SC2034,SC2016
# 只读检测：只读取系统状态，不修改任何文件、不安装软件、不联网。
# （docker ps 是本机查询，不联网。）
# 测试时可用 VPSDAZI_TEST_MODE=1 + VPSDAZI_FIXTURE_DIR 指向 fixture 目录模拟不同机器；
# 未设 TEST_MODE 时 FIXTURE_DIR 一律忽略，生产路径不读假数据（防测试后门）。
# 也可用 VPSDAZI_TEST_MODE=1 + VPSDAZI_SYSROOT=<绝对路径> 把系统路径
# 整体换到临时目录，配合 PATH 假命令做隔离测试。正常运行不读 SYSROOT。
# 外部命令一律按名字调用（sshd/ss/ufw/nft/...），方便测试注入假命令。
#
# 字段约定（拿不准一律 unknown，绝不猜）：
# - 旧字段语义保留：D_FW 取 ufw-active/ufw-inactive/ufw-unknown/
#   nftables/iptables/none-detected/unknown；nftables/iptables 只在真读到
#   非空规则集时才写，命令存在但读不到规则写 unknown，不下结论。
# - D_SSH_PORTS 逗号分隔端口或 unknown；D_SSH_PORTS_CONFIDENCE 为
#   confirmed（至少两类当前证据一致，或实际监听与会话交集）/
#   partial（只有一类当前证据，或只有历史会话证据兜底）/
#   unknown（无证据或当前证据冲突）。绝不退回猜 22。
#   SSH_CONNECTION 是建连时的历史证据，只作佐证/兜底，不否决当前证据，
#   历史端口也不并入 D_SSH_PORTS（原样保留在 D_SSH_SESSION_PORT）。
# - D_LISTENER_DETAIL 多行「proto 地址:端口 进程名」，进程看不到写
#   unknown；ss 读不到写 unknown，读到但无监听写 none。
# - D_PROTECT_REASONS 逗号分隔原因 token 或 none，取值：
#   has-3xui/has-docker/has-nginx/unknown-listeners/firewall-rules/
#   docker-published/non-system-service。
# - D_CONFIG_SOURCE 只在有搭子状态记录时写 vpsdazi，其余 unknown；
#   cloud-init 存在只写 D_CLOUD_INIT，不再当配置来源。
# - D_NAT_STATE 为 none/present/unknown：真读 nft 规则集与
#   iptables -t nat 才下结论，读不到写 unknown（UFW 接管前据此拦截）。
# - detect_ssh_accepted_method_parse 是纯解析：stdin 登录日志行 +
#   账户/来源 IP/客户端端口 -> publickey|password|unknown，
#   只认三者全匹配的 Accepted 记录，取最后一条；时间窗口由调用方
#   用 journalctl --since 限定，证据不足一律 unknown 不猜。
# - D_CLOUD_PROVIDER 为云厂商 token 或 unknown（只读 DMI/本地元数据，
#   不联网查元数据服务）；指引文案见 detect_cloud_security_group_guide。
# - D_ROOT_FS 为根文件系统类型（如 ext4/btrfs）或 unknown；
#   D_FSTAB_SWAP 为 yes/no/unknown，表示 fstab 是否已有重启会自动
#   启用的 Swap 行（类型 swap 且选项无 noauto；只有 noauto 行算 no）。

# 读取 fixture 文件第一行；不存在则返回失败
fixture_get() {
  local f="${VPSDAZI_FIXTURE_DIR:-}/$1"
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_FIXTURE_DIR:-}" ] && [ -f "$f" ]; then
    head -n 1 "$f"
    return 0
  fi
  return 1
}

# 读取 fixture 文件全部内容（多行字段如 listener_detail 用）
fixture_get_all() {
  local f="${VPSDAZI_FIXTURE_DIR:-}/$1"
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_FIXTURE_DIR:-}" ] && [ -f "$f" ]; then
    cat "$f"
    return 0
  fi
  return 1
}

# 安全运行只读命令，失败输出空
ro() {
  # 检测超时：外部命令挂住不能拖死整轮检测；超时按读不到（unknown）
  local _t="${VPSDAZI_DETECT_TIMEOUT:-5}"
  case "$_t" in ''|*[!0-9]*) _t=5 ;; esac
  if command -v timeout >/dev/null 2>&1; then
    LC_ALL=C timeout -k 2 "$_t" "$@" 2>/dev/null || true
  else LC_ALL=C "$@" 2>/dev/null || true; fi
}
detect_os_release_value() { # file key：双/单/无引号，只剥成对引号不 source
  local _v; _v=$(sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n1)
  case "$_v" in \"*\") _v=${_v#\"}; _v=${_v%\"} ;; \'*\') _v=${_v#\'}; _v=${_v%\'} ;; esac
  printf '%s' "$_v"
}
detect_is_container_virt() { # 容器 virt 统一清单，各处共用
  case "${1:-}" in lxc|lxc-libvirt|docker|podman|openvz|systemd-nspawn|container|container-other|wsl) return 0 ;; *) return 1 ;; esac
}
detect_swap_reasonable_mb() { local _r=$(( ${1:-0} / 2 )); [ "$_r" -gt 1024 ] && _r=1024; [ "$_r" -lt 512 ] && _r=512; printf '%s' "$_r"; }
detect_ufw_ipv6_cfg() { # file -> yes/no/unknown；最后赋值胜出，认引号/空格/注释
  local _v
  [ -f "$1" ] || { echo unknown; return 0; }
  _v=$(sed -n 's/^[[:space:]]*IPV6[[:space:]]*=[[:space:]]*//p' "$1" 2>/dev/null | tail -n1)
  _v=$(printf '%s' "$_v" | sed 's/[[:space:]]*#.*$//;s/^[[:space:]]*//;s/[[:space:]]*$//')
  case "$_v" in \"*\") _v=${_v#\"}; _v=${_v%\"} ;; \'*\') _v=${_v#\'}; _v=${_v%\'} ;; esac
  case "$(printf '%s' "$_v" | tr '[:upper:]' '[:lower:]')" in yes) echo yes ;; no) echo no ;; *) echo unknown ;; esac
}
# UFW INPUT 跳转核验（exec/commands 共用一处口径）：ufw status 显示
# 的是已保存规则，INPUT 无 ufw-before-input 跳转时规则根本不被遍历
# （手动删跳转后 ufw enable 不补跳转、policy DROP 全断，真机实测），
# status allow 不能冒充生效。$1=v4|v6|both -> ok|missing|unknown；
# 只认无条件跳转行，带接口/来源限定的跳转不算全量接回；命令缺失/
# 失败/空输出 unknown，绝不当 ok。
detect_ufw_input_jump_state() { # [v4|v6|both]
  local _need="${1:-v4}" _fam _cmd _chain _out _rc _st _result=ok
  case "$_need" in v4|v6|both) ;; *) echo unknown; return 0 ;; esac
  for _fam in v4 v6; do
    case "$_need" in both|"$_fam") ;; *) continue ;; esac
    if [ "$_fam" = "v4" ]; then _cmd=iptables; _chain=ufw-before-input
    else _cmd=ip6tables; _chain=ufw6-before-input; fi
    if ! command -v "$_cmd" >/dev/null 2>&1; then _st=unknown
    else
      _out=$(LC_ALL=C "$_cmd" -S INPUT 2>/dev/null); _rc=$?
      if [ "$_rc" -ne 0 ] || [ -z "$_out" ]; then _st=unknown
      elif printf '%s\n' "$_out" | grep -Eq "^-A INPUT -j ${_chain}( -m comment --comment .*| --comment .*)?$"; then _st=ok
      else _st=missing; fi
    fi
    if [ "$_st" = "missing" ]; then _result=missing
    elif [ "$_st" = "unknown" ] && [ "$_result" = "ok" ]; then _result=unknown; fi
  done
  echo "$_result"
}
# UFW 启用前外来默认策略守卫（exec 一条龙/commands 命令集共用一处）：
# UFW 原未启用时，iptables/ip6tables 的 INPUT/FORWARD/OUTPUT 默认策略若已是
# DROP/REJECT，那是别的防火墙/手工规则在设防；ufw disable 会把默认
# 策略改回 ACCEPT，启用失败回滚或安全网自动关闭就会把原有防护拆掉。
# 所以启用前直接查 policy（不复用 D_FW 分类：只有 policy、没有 -A
# 规则时 D_FW 会写 ufw-inactive，是盲区）：任一 DROP/REJECT 停手，
# 保持现有防火墙不变（不指导停用原防火墙/改默认策略，确需迁移由
# 熟悉防火墙的管理员独立完成）；读不到/缺行/不认识一律 unknown
# 停手；全 ACCEPT 放行。ip6tables 地址族不支持（内核关 IPv6）该族
# 没有规则层可拆，跳过不计 unknown，与 exec
# _exec_ip6_family_unsupported 同口径；真读不到仍 unknown。
# UFW 原已启用时 policy DROP 是 UFW 自有策略，不受影响直接放行。
# $1=active|inactive|unknown；输出 ok|blocked|unknown，详情在
# DETECT_UFW_POLICY_DETAIL（调用方不要用 $(...) 捕获，否则全局丢失）。
DETECT_UFW_POLICY_STATE=""; DETECT_UFW_POLICY_DETAIL=""
detect_ufw_foreign_policy_state() { # ufw_state
  local _cmd _out _rc _chain _pol _blocked="" _unknown="" _err _errtxt
  DETECT_UFW_POLICY_STATE=""; DETECT_UFW_POLICY_DETAIL=""
  case "${1:-unknown}" in
    active)
      DETECT_UFW_POLICY_STATE="ok"; echo "ok"; return 0 ;;
    inactive) ;;
    *)
      DETECT_UFW_POLICY_STATE="unknown"
      DETECT_UFW_POLICY_DETAIL="UFW 当前状态无法确认，无法判断现有默认策略归谁管，先手动 ufw status 核对"
      echo "unknown"; return 0 ;;
  esac
  for _cmd in iptables ip6tables; do
    if ! command -v "$_cmd" >/dev/null 2>&1; then
      _unknown="${_unknown:+$_unknown；}$_cmd 命令不存在，读不到默认策略"
      continue
    fi
    _err=$(mktemp 2>/dev/null) || _err=""
    _out=$(LC_ALL=C "$_cmd" -S 2>"${_err:-/dev/null}"); _rc=$?
    if [ "$_rc" -ne 0 ] || [ -z "$_out" ]; then
      _errtxt=""; [ -n "$_err" ] && _errtxt=$(cat "$_err" 2>/dev/null)
      [ -n "$_err" ] && rm -f "$_err"
      if [ "$_cmd" = "ip6tables" ]; then
        case "$_errtxt" in
          *"Address family not supported"*|*"Protocol not supported"*|*"Table does not exist"*)
            continue ;;
        esac
      fi
      _unknown="${_unknown:+$_unknown；}$_cmd -S 读不到默认策略"
      continue
    fi
    [ -n "$_err" ] && rm -f "$_err"
    for _chain in INPUT FORWARD OUTPUT; do
      _pol=$(printf '%s\n' "$_out" | sed -n "s/^-P $_chain \\([A-Z]*\\).*/\\1/p" | head -n1)
      case "$_pol" in
        ACCEPT) ;;
        DROP|REJECT) _blocked="${_blocked:+$_blocked；}$_cmd $_chain 默认策略是 $_pol" ;;
        *) _unknown="${_unknown:+$_unknown；}$_cmd $_chain 默认策略读不到或不认识（${_pol:-无此行}）" ;;
      esac
    done
  done
  if [ -n "$_blocked" ]; then
    DETECT_UFW_POLICY_STATE="blocked"
    DETECT_UFW_POLICY_DETAIL="UFW 现在没启用，但 $_blocked，是 UFW 之外的防火墙/手工规则在设防。现在启用 UFW 后若回滚或安全网自动关闭，ufw disable 会把默认策略改回 ACCEPT，原有防护就没了，所以先停手不启用。保持现有防火墙不变；确需迁移到 UFW，由熟悉防火墙的管理员独立完成并确认 SSH 还能新登录后再重跑本步，搭子不代做迁移。云控制台救援先确认可用"
    echo "blocked"; return 0
  fi
  if [ -n "$_unknown" ]; then
    DETECT_UFW_POLICY_STATE="unknown"
    DETECT_UFW_POLICY_DETAIL="$_unknown，无法确认启用后回滚会不会改掉原有默认策略，先停手不启用。保持现有防火墙不变，手动运行 iptables -S 与 ip6tables -S 核对 INPUT/FORWARD/OUTPUT 默认策略，确认都是 ACCEPT 后再重跑；确需迁移到 UFW，由熟悉防火墙的管理员独立完成，搭子不代做迁移"
    echo "unknown"; return 0
  fi
  DETECT_UFW_POLICY_STATE="ok"; echo "ok"; return 0
}
detect_has_global_ipv6() { # ULA/link-local/回环不算全球单播
  ip -6 addr show scope global 2>/dev/null | awk '$1=="inet6"{split($2,a,"/"); print a[1]}' \
    | grep -v -e '^::1$' -e '^fe[89ab]' -e '^f[cd]' | grep -q .
}
detect_timezone_fallback() { # timedatectl 无输出时读 localtime 链接/etc/timezone
  local _p _v; _p=$(detect_sys_path /etc/localtime)
  if [ -L "$_p" ]; then _v=$(readlink "$_p" 2>/dev/null | sed 's|.*/zoneinfo/||')
    case "$_v" in ''|/*|*..*) ;; *) printf '%s' "$_v"; return 0 ;; esac; fi
  _p=$(detect_sys_path /etc/timezone)
  if [ -r "$_p" ]; then _v=$(head -n1 "$_p" 2>/dev/null | tr -d ' \r\t')
    case "$_v" in ''|/*|*..*) ;; *) printf '%s' "$_v"; return 0 ;; esac; fi
  return 1
}
# systemd 三分判定（canonical）：命令存在 / 已 boot（/run/systemd/system）
# / 可用（boot 且 systemctl 能答）。各处不要再各写一套。
detect_has_systemd_cmd() { command -v systemctl >/dev/null 2>&1; }
detect_systemd_booted() { [ -d /run/systemd/system ] || [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; }
# Provides 精确 token 比较：stdin=dpkg-query 输出行，$1=包名。
# Provides 字段逗号分隔、可能带版本 ( = x)，拆 token 去版本后精确比，
# 不用 \b 子串（dnsutils-extra 不算 dnsutils）。
detect_provides_match() {
  awk -v pkg="$1" '
    /install ok installed/ {
      # Provides 在 Status 三词之后
      line=$0; sub(/^[^ ]+ install ok installed ?/,"",line)
      n=split(line, parts, ",")
      for(i=1;i<=n;i++){ t=parts[i]; gsub(/^[ \t]+|[ \t]+$/,"",t); sub(/[ \t]*\(.*$/,"",t); if(t==pkg) found=1 }
    }
    END{ exit !found }'
}
# NAT 纯解析：stdin=nft ruleset，认动作不认 type nat 声明；
# 排除 DOCKER* 链上下文内的规则（链名含 docker/DOCKER 跳过整链）。
detect_nat_nft_parse() {
  awk '
    /^[[:space:]]*chain[[:space:]]/ { chain=$2; in_docker=(tolower(chain) ~ /docker/); next }
    in_docker { next }
    /docker0|br-[0-9a-f]/ { next }
    /(^|[[:space:]])(dnat|redirect|masquerade|snat)([[:space:]]|$)/ { found=1 }
    END{ exit !found }'
}
# OOM 纯解析：stdin 日志行，输出匹配行（关键词扩展）
detect_oom_parse() { grep -iE 'out of memory|oom-kill|oom_reaper|killed process|memory cgroup out of memory|invoked oom-killer' || true; }

# 系统路径：仅测试模式且 SYSROOT 为绝对路径时加前缀
# 包方案单一来源：detect 与 exec 共用，避免两份清单漂移。
# 极简（默认）：只装跑一条龙与日常登录必需的五件——sudo 提权、
# curl/wget 下载、ca-certificates 校验证书、ufw 防火墙（第 7 步
# 不用再临时装）。编辑器/监控等一律不预装，机器保持干净。
VPSDAZI_BASE_PACKAGES=(sudo curl wget ca-certificates ufw)
# 全能（可选多装）：常用编辑/查看/解压/排障工具。nano 与 vim 都给
# （新手 nano、老手 vim），tmux 与 screen 都给（各人习惯不同）；
# python3 只装本体不装 pip/venv。mtr-tiny/gnupg/dnsutils/bc/nc/ip
# 是排障与装第三方源时常用的小件，一并归全能。
VPSDAZI_OPTIONAL_PACKAGES=(nano vim git htop tmux screen unzip tar lsof jq python3 mtr-tiny gnupg bind9-dnsutils bc netcat-openbsd iproute2)
detect_pkg_installed() { # pkg
  local pkg="$1" out
  out=$(LC_ALL=C dpkg -s "$pkg" 2>/dev/null)
  if printf '%s\n' "$out" | grep -q '^Status: install ok installed'; then return 0; fi
  # 虚拟包：已装包 Provides 它（如 bind9-dnsutils Provides dnsutils）
  if LC_ALL=C dpkg-query -W -f='${Package} ${Status} ${Provides}\n' 2>/dev/null | detect_provides_match "$pkg"; then return 0; fi
  # 命令兜底：dig 在即 dnsutils 系已可用
  case "$pkg" in bind9-dnsutils|dnsutils) command -v dig >/dev/null 2>&1 && return 0 ;; esac
  # 同功能替代包：装了完整版 mtr 就不装 mtr-tiny（两者冲突，
  # --no-remove 会整步失败；真机实证 NetQuality 装过 mtr 后中招）
  case "$pkg" in mtr-tiny) LC_ALL=C dpkg -s mtr 2>/dev/null | grep -q '^Status: install ok installed' && return 0 ;; esac
  return 1
}
# journalctl --disk-usage 单位换算 MB（B/K/M/G/T，1024 进制）
detect_journal_mb_parse() {
  awk '{ for(i=1;i<=NF;i++) if ($i ~ /^[0-9.]+[BKMGT]$/) {
    n=substr($i,1,length($i)-1); u=substr($i,length($i),1)
    m=(u=="B"?n/1048576:u=="K"?n/1024:u=="M"?n:u=="G"?n*1024:n*1048576)
    printf "%d", m; exit } }'
}
# 登录日志 Accepted 记录解析：stdin 日志行，$1=账户 $2=来源 IP
# $3=客户端端口。只认「Accepted <方式> for <账户> from <IP> port
# <客户端端口>」全匹配（::ffff: 前缀归一），取最后一条的方式；
# 无匹配输出 unknown。方式只回 publickey/password，其他
# （keyboard-interactive 等）按 password 类回 password。
detect_ssh_accepted_method_parse() {
  awk -v user="$1" -v ip="$2" -v cport="$3" '
    { for (i = 1; i + 6 <= NF; i++) {
        if ($i == "Accepted" && $(i+2) == "for" && $(i+3) == user \
            && $(i+4) == "from" && $(i+6) == "port" && $(i+7) == cport) {
          src = $(i+5); sub(/^::ffff:/, "", src)
          if (src == ip) method = ($(i+1) == "publickey" ? "publickey" : "password")
        }
      } }
    END { print (method == "" ? "unknown" : method) }'
}
detect_sys_path() {
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_SYSROOT:-}" ]; then
    case "$VPSDAZI_SYSROOT" in
      /*)
        case "/$1/" in
          */../*) printf '%s/.blocked\n' "${VPSDAZI_SYSROOT%/}"; return 0 ;;
        esac
        printf '%s%s\n' "${VPSDAZI_SYSROOT%/}" "$1"; return 0 ;;
    esac
  fi
  printf '%s\n' "$1"
}

# 端口集合规范化：stdin 任意分隔的端口文本 -> 排序去重逗号串（过滤非法值）
detect_ports_normalize() {
  tr ',' '\n' | awk '{for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+$/) {p=$i+0; if (p>=1 && p<=65535) print p}}' \
    | sort -un | paste -sd, -
}

# 两个逗号端口集合是否有交集
detect_ports_intersect() {
  local a="$1" b="$2" p
  local -a arr=()
  [ -n "$a" ] && [ -n "$b" ] || return 1
  IFS=, read -ra arr <<< "$a"
  for p in "${arr[@]}"; do
    case ",$b," in *",$p,"*) return 0 ;; esac
  done
  return 1
}

# fstab Swap 持久化语义（检测与执行共用同一判断）：存在类型为 swap
# 且选项不含 noauto 的行才算重启会自动启用；只有 noauto 行、注释行
# 都不算。$1=fstab 路径，$2=可选设备名（只认该设备的行，如 /swapfile）。
# 返回 0=有自动启用行，1=读到了但没有，2=读不到（unknown，不猜）。
detect_fstab_swap_persistent() {
  [ -r "$1" ] || return 2
  awk -v dev="${2:-}" '
    $1 ~ /^#/ { next }
    NF >= 3 && $3 == "swap" && (dev == "" || $1 == dev) {
      opts = (NF >= 4 ? $4 : "")
      n = split(opts, a, ",")
      noauto = 0
      for (i = 1; i <= n; i++) if (a[i] == "noauto") noauto = 1
      if (!noauto) found = 1
    }
    END { exit(found ? 0 : 1) }' "$1" 2>/dev/null
  case $? in 0) return 0 ;; 1) return 1 ;; *) return 2 ;; esac
}

detect_collect() {
  D_OS_ID="unknown"; D_OS_ID_LIKE="unknown"; D_OS_VERSION="unknown"; D_OS_PRETTY="未知系统"
  D_ARCH="unknown"; D_KERNEL="unknown"; D_VIRT="unknown"
  D_CPU="unknown"; D_MEM_MB="unknown"; D_MEM_AVAIL_MB="unknown"
  D_MEM_EFFECTIVE_MB="unknown"; D_CPU_EFFECTIVE="unknown"; D_CGROUP_LIMITED="unknown"
  D_DISK_TOTAL="unknown"; D_DISK_USED_PCT="unknown"; D_INODE_USED_PCT="unknown"
  D_DISK_FREE_GB="unknown"
  D_SWAP_MB="unknown"; D_ZRAM="unknown"; D_SWAP_DETAIL="unknown"; D_OOM_COUNT="unknown"
  D_IS_ROOT="unknown"; D_HAS_SUDO="unknown"
  D_HOSTNAME="unknown"; D_HOSTNAME_IN_HOSTS="unknown"
  D_SSH_PORTS="unknown"; D_SSH_PORTS_CONFIDENCE="unknown"
  D_SSH_SESSION_PORT="unknown"; D_SSH_SOCKET="unknown"; D_SSH_MATCH="unknown"
  D_GAI_IPV4_PREF="unknown"
  D_SSH_PASSWORD="unknown"; D_SSH_PUBKEY="unknown"
  D_FW="unknown"; D_FW_RULES="unknown"; D_FW_DEFAULT_IN="unknown"
  D_IPV6="unknown"; D_IPV6_GLOBAL="unknown"; D_IPV6_ROUTE="unknown"
  D_BBR="unknown"; D_BBR_AVAILABLE="unknown"; D_QDISC="unknown"
  D_DNS="unknown"; D_TIMEZONE="unknown"; D_TIMESYNC="unknown"
  D_TIMESYNC_SERVICE="unknown"
  D_FAILED_SERVICES="unknown"; D_REBOOT_REQUIRED="unknown"
  D_HAS_3XUI="unknown"; D_HAS_DOCKER="unknown"; D_HAS_NGINX="unknown"; D_TCPFIT="unknown"; D_TCPFIT_MANAGED="unknown"
  D_DOCKER_PUBLISHED="unknown"
  D_LISTENERS="unknown"; D_LISTENERS_TCP="unknown"; D_LISTENER_DETAIL="unknown"; D_UNKNOWN_LISTENERS="unknown"
  D_CONFIG_SOURCE="unknown"; D_PROTECT_MODE="unknown"; D_PROTECT_REASONS="unknown-evidence"
  D_CLOUD_INIT="unknown"; D_CLOUD_INIT_RUNNING="unknown"
  D_CLOUD_PROVIDER="unknown"; D_SSH_INCLUDE_STATE="unknown"
  D_APT_BUSY="unknown"; D_PKG_MISSING="unknown"; D_FAIL2BAN="unknown"
  D_JOURNAL_MB="unknown"; D_JOURNAL_LIMIT="unknown"; D_LOAD="unknown"
  D_NAT_STATE="unknown"; D_ROOT_FS="unknown"; D_FSTAB_SWAP="unknown"
  # 内部状态（非对外字段）：ss 原始输出、非系统服务证据、fixture 显式保护原因
  _detect_ss_tcp=""; _detect_ss_ok="no"; _detect_ss_proc_ok="no"
  _detect_non_system_service="no"; _detect_protect_explicit="no"

  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_FIXTURE_DIR:-}" ]; then
    detect_from_fixture
    return 0
  fi
  detect_from_system
}

# fixture 赋值：键文件存在才覆盖默认值，缺键不报错
detect_fixture_assign() {
  local v
  if v=$(fixture_get "$2"); then
    printf -v "$1" '%s' "$v"
    return 0
  fi
  return 1
}

detect_from_fixture() {
  local v
  detect_fixture_assign D_OS_ID os_id || true
  detect_fixture_assign D_OS_VERSION os_version || true
  detect_fixture_assign D_OS_PRETTY os_pretty || true
  detect_fixture_assign D_ARCH arch || true
  detect_fixture_assign D_KERNEL kernel || true
  detect_fixture_assign D_VIRT virt || true
  detect_fixture_assign D_CPU cpu || true
  detect_fixture_assign D_MEM_MB mem_mb || true
  detect_fixture_assign D_MEM_AVAIL_MB mem_avail_mb || true
  detect_fixture_assign D_DISK_TOTAL disk_total || true
  detect_fixture_assign D_DISK_USED_PCT disk_used_pct || true
  detect_fixture_assign D_DISK_FREE_GB disk_free_gb || true
  detect_fixture_assign D_INODE_USED_PCT inode_used_pct || true
  detect_fixture_assign D_SWAP_MB swap_mb || true
  detect_fixture_assign D_ZRAM zram || true
  detect_fixture_assign D_SWAP_DETAIL swap_detail || true
  detect_fixture_assign D_OOM_COUNT oom_count || true
  detect_fixture_assign D_IS_ROOT is_root || true
  detect_fixture_assign D_HAS_SUDO has_sudo || true
  detect_fixture_assign D_HOSTNAME hostname || true
  detect_fixture_assign D_HOSTNAME_IN_HOSTS hostname_in_hosts || true
  detect_fixture_assign D_SSH_PORTS ssh_ports || true
  detect_fixture_assign D_SSH_PORTS_CONFIDENCE ssh_ports_confidence || true
  detect_fixture_assign D_SSH_SESSION_PORT ssh_session_port || true
  detect_fixture_assign D_SSH_SOCKET ssh_socket || true
  detect_fixture_assign D_SSH_MATCH ssh_match || true
  detect_fixture_assign D_GAI_IPV4_PREF gai_ipv4_pref || true
  detect_fixture_assign D_SSH_PASSWORD ssh_password || true
  detect_fixture_assign D_SSH_PUBKEY ssh_pubkey || true
  detect_fixture_assign D_FW firewall || true
  detect_fixture_assign D_FW fw || true
  detect_fixture_assign D_FW_RULES fw_rules || true
  detect_fixture_assign D_FW_DEFAULT_IN fw_default_in || true
  detect_fixture_assign D_IPV6 ipv6 || true
  detect_fixture_assign D_IPV6_GLOBAL ipv6_global || true
  detect_fixture_assign D_IPV6_ROUTE ipv6_route || true
  detect_fixture_assign D_BBR bbr || true
  detect_fixture_assign D_BBR_AVAILABLE bbr_available || true
  detect_fixture_assign D_QDISC qdisc || true
  detect_fixture_assign D_DNS dns || true
  detect_fixture_assign D_TIMEZONE timezone || true
  detect_fixture_assign D_TIMESYNC timesync || true
  detect_fixture_assign D_TIMESYNC_SERVICE timesync_service || true
  detect_fixture_assign D_FAILED_SERVICES failed_services || true
  detect_fixture_assign D_REBOOT_REQUIRED reboot_required || true
  detect_fixture_assign D_HAS_3XUI has_3xui || true
  detect_fixture_assign D_HAS_DOCKER has_docker || true
  detect_fixture_assign D_HAS_NGINX has_nginx || true
  detect_fixture_assign D_TCPFIT tcpfit || true
  detect_fixture_assign D_TCPFIT_MANAGED tcpfit_managed || true
  detect_fixture_assign D_DOCKER_PUBLISHED docker_published || true
  detect_fixture_assign D_LISTENERS listeners || true
  if v=$(fixture_get_all listener_detail); then D_LISTENER_DETAIL="$v"; fi
  detect_fixture_assign D_UNKNOWN_LISTENERS unknown_listeners || true
  detect_fixture_assign D_CONFIG_SOURCE config_source || true
  detect_fixture_assign D_CLOUD_INIT cloud_init || true
  detect_fixture_assign D_CLOUD_INIT_RUNNING cloud_init_running || true
  detect_fixture_assign D_CLOUD_PROVIDER cloud_provider || true
  detect_fixture_assign D_APT_BUSY apt_busy || true
  detect_fixture_assign D_PKG_MISSING pkg_missing || true
  detect_fixture_assign D_FAIL2BAN fail2ban || true
  detect_fixture_assign D_JOURNAL_MB journal_mb || true
  detect_fixture_assign D_JOURNAL_LIMIT journal_limit || true
  detect_fixture_assign D_LOAD load || true
  detect_fixture_assign D_ROOT_FS root_fs || true
  detect_fixture_assign D_FSTAB_SWAP fstab_swap || true
  if ! detect_fixture_assign D_NAT_STATE nat_state; then
    D_NAT_STATE="derive"
  fi
  if v=$(fixture_get non_system_service); then _detect_non_system_service="$v"; fi
  if detect_fixture_assign D_PROTECT_REASONS protect_reasons; then
    _detect_protect_explicit="yes"
  fi
  detect_fixture_derive
  detect_protect_mode
}

# fixture 兼容推导：旧场景缺新键时按旧字段语义补齐，不报错
detect_fixture_derive() {
  # 配置来源：只有 vpsdazi 记录才算；cloud-init 只写 D_CLOUD_INIT
  case "$D_CONFIG_SOURCE" in
    vpsdazi) ;;
    cloud-init) D_CLOUD_INIT="yes"; D_CONFIG_SOURCE="unknown" ;;
    *) D_CONFIG_SOURCE="unknown" ;;
  esac
  # IPv6：global 有明确值时以它为准回填兼容字段；只有旧 ipv6 时反推 global
  case "$D_IPV6_GLOBAL" in
    yes) D_IPV6="yes" ;;
    no) D_IPV6="no" ;;
    *)
      case "$D_IPV6" in
        yes|no) D_IPV6_GLOBAL="$D_IPV6" ;;
        *) D_IPV6="unknown"; D_IPV6_GLOBAL="unknown" ;;
      esac
      ;;
  esac
  # SSH：端口未知则置信度必须 unknown；有端口但没写置信度按一类证据 partial
  if [ -z "$D_SSH_PORTS" ] || [ "$D_SSH_PORTS" = "unknown" ]; then
    D_SSH_PORTS="unknown"; D_SSH_PORTS_CONFIDENCE="unknown"
  elif [ "$D_SSH_PORTS_CONFIDENCE" = "unknown" ]; then
    D_SSH_PORTS_CONFIDENCE="partial"
  fi
  case "$D_SSH_SESSION_PORT" in
    ''|*[!0-9]*) D_SSH_SESSION_PORT="unknown" ;;
  esac
  if [ "$D_CLOUD_INIT" = "no" ] && [ "$D_CLOUD_INIT_RUNNING" = "unknown" ]; then
    D_CLOUD_INIT_RUNNING="no"
  fi
  # 旧 fixture 没写 nat_state：有 Docker/现有防火墙规则时按不明处理，
  # 干净新机（无 Docker、无规则）按无 NAT 处理，不误拦新机启用 UFW
  if [ "$D_NAT_STATE" = "derive" ]; then
    case "$D_FW" in
      nftables|iptables|ufw-unknown|unknown) D_NAT_STATE="unknown" ;;
      *)
        if [ "$D_HAS_DOCKER" = "yes" ]; then
          D_NAT_STATE="unknown"
        else
          case "$D_FW_RULES" in
            ''|*[!0-9]*) D_NAT_STATE="unknown" ;;
            0) D_NAT_STATE="none" ;;
            *) D_NAT_STATE="unknown" ;;
          esac
        fi
        ;;
    esac
  fi
  case "$D_NAT_STATE" in none|present|unknown) ;; *) D_NAT_STATE="unknown" ;; esac
  case "$D_FSTAB_SWAP" in yes|no|unknown) ;; *) D_FSTAB_SWAP="unknown" ;; esac
  case "$D_CLOUD_PROVIDER" in aws|aws-lightsail|aliyun|tencent|oracle|gcp|azure|digitalocean|vultr|hetzner|unknown) ;; *) D_CLOUD_PROVIDER="unknown" ;; esac
}

detect_protect_mode() {
  # fixture 显式给了保护原因就以它为准（模拟场景的完整证据）
  if [ "$_detect_protect_explicit" = "yes" ]; then
    if [ -n "$D_PROTECT_REASONS" ] && [ "$D_PROTECT_REASONS" != "none" ]; then
      D_PROTECT_MODE="yes"
    else
      D_PROTECT_REASONS="none"; D_PROTECT_MODE="no"
    fi
    return 0
  fi
  # 发现未知业务迹象就进保护模式；配置来源 unknown 本身不触发
  # （新机器本来就 unknown，不能因此把新机当未知业务机）
  local reasons=""
  [ "$D_HAS_3XUI" = "yes" ] && reasons="${reasons:+$reasons,}has-3xui"
  [ "$D_HAS_DOCKER" = "yes" ] && reasons="${reasons:+$reasons,}has-docker"
  [ "$D_HAS_NGINX" = "yes" ] && reasons="${reasons:+$reasons,}has-nginx"
  case "$D_UNKNOWN_LISTENERS" in
    ''|none|unknown) ;;
    *) reasons="${reasons:+$reasons,}unknown-listeners" ;;
  esac
  case "$D_FW_RULES" in
    ''|*[!0-9]*) ;;
    *) if [ "$D_FW_RULES" -gt 0 ]; then
         # 搭子自己建的放行（SSH 实际端口/80/443 的 tcp ALLOW Anywhere，
         # 且有搭子记录）不算已有业务证据；其余规则照常算。
         local _self_only=no _r _port
         if [ "${D_CONFIG_SOURCE:-unknown}" = vpsdazi ] && [ -n "${D_FW_RULE_DETAIL:-}" ]; then
           _self_only=yes
           # 明细条数须与规则总数对上：OUT/FWD/读不懂的毒丸条目
           # 被明细丢掉时，剩下的自建规则不能冒充全部规则
           local _detail_n=0 _oldifs="${IFS-$' \t\n'}"; IFS=','
           for _r in $D_FW_RULE_DETAIL; do _detail_n=$((_detail_n + 1)); done
           [ "$_detail_n" -eq "$D_FW_RULES" ] || _self_only=no
           for _r in $D_FW_RULE_DETAIL; do
             _port="${_r%%/*}"
             case "$_r" in
               */tcp:ALLOW:Anywhere|*/tcp:ALLOW:Anywhere\ \(v6\)) ;;
               *) _self_only=no ;;
             esac
             case ",${D_SSH_PORTS:-},80,443," in *",$_port,"*) ;; *) _self_only=no ;; esac
           done
           IFS="$_oldifs"
         fi
         [ "$_self_only" = yes ] || reasons="${reasons:+$reasons,}firewall-rules"
       fi ;;
  esac
  case "$D_DOCKER_PUBLISHED" in
    ''|none|unknown) ;;
    *) reasons="${reasons:+$reasons,}docker-published" ;;
  esac
  [ "$_detect_non_system_service" = "yes" ] && reasons="${reasons:+$reasons,}non-system-service"
  if [ -n "$reasons" ]; then
    D_PROTECT_REASONS="$reasons"; D_PROTECT_MODE="yes"
  elif [ "$D_HAS_3XUI" = "unknown" ] || [ "$D_HAS_DOCKER" = "unknown" ] || [ "$D_HAS_NGINX" = "unknown" ] || [ "$D_UNKNOWN_LISTENERS" = "unknown" ]; then
    D_PROTECT_REASONS="unknown-evidence"; D_PROTECT_MODE="unknown"
  else
    D_PROTECT_REASONS="none"; D_PROTECT_MODE="no"
  fi
}


# cgroup 有效资源：容器里 /proc 是宿主数据，必须读 cgroup v2/v1 限额取小。
# 读不到限额文件=不限或无法确认，如实标 unknown，不拿宿主值冒充有效值。
detect_cgroup_limits() {
  D_MEM_EFFECTIVE_MB="$D_MEM_MB"; D_CPU_EFFECTIVE="$D_CPU"; D_CGROUP_LIMITED="unknown"
  local _cg_readable=0
  local cg="" line mem="" cpuq="" cpup="" eff
  local p2; p2=$(detect_sys_path /proc/self/cgroup)
  [ -r "$p2" ] && cg=$(awk -F: '$2==""{print $3; exit}' "$p2" 2>/dev/null)
  local base; base=$(detect_sys_path "/sys/fs/cgroup${cg}")
  if [ -r "$base/memory.max" ]; then _cg_readable=1
    mem=$(cat "$base/memory.max" 2>/dev/null)
    case "$mem" in ''|max) ;; *[!0-9]*) ;; *)
      eff=$((mem/1048576))
      if [ "$D_MEM_MB" = "unknown" ] || [ "$eff" -lt "$D_MEM_MB" ]; then D_MEM_EFFECTIVE_MB="$eff"; D_CGROUP_LIMITED="yes"; fi ;;
    esac
  elif [ -r "$(detect_sys_path /sys/fs/cgroup/memory/memory.limit_in_bytes)" ]; then _cg_readable=1
    mem=$(cat "$(detect_sys_path /sys/fs/cgroup/memory/memory.limit_in_bytes)" 2>/dev/null)
    case "$mem" in ''|*[!0-9]*) ;; *)
      if [ "$mem" -lt 1125899906842624 ]; then
        eff=$((mem/1048576))
        if [ "$D_MEM_MB" = "unknown" ] || [ "$eff" -lt "$D_MEM_MB" ]; then D_MEM_EFFECTIVE_MB="$eff"; D_CGROUP_LIMITED="yes"; fi
      fi ;;
    esac
  fi
  if [ -r "$base/cpu.max" ]; then _cg_readable=1
    read -r cpuq cpup < "$base/cpu.max" 2>/dev/null || true
    case "$cpuq" in ''|max) ;; *[!0-9]*) ;; *)
      case "$cpup" in ''|*[!0-9]*|0) ;; *)
        eff=$(( (cpuq + cpup - 1) / cpup )); [ "$eff" -lt 1 ] && eff=1
        if [ "$D_CPU" = "unknown" ] || [ "$eff" -lt "$D_CPU" ]; then D_CPU_EFFECTIVE="$eff"; D_CGROUP_LIMITED="yes"; fi ;;
      esac ;;
    esac
  fi
  # cpuset 进一步收窄
  local cs=""; if [ -r "$base/cpuset.cpus.effective" ]; then _cg_readable=1; cs=$(cat "$base/cpuset.cpus.effective" 2>/dev/null); fi
  [ "$_cg_readable" -eq 1 ] && [ "$D_CGROUP_LIMITED" = "unknown" ] && D_CGROUP_LIMITED="no"
  if [ -n "$cs" ]; then
    eff=$(printf '%s' "$cs" | awk -F, '{n=0; for(i=1;i<=NF;i++){ if($i ~ /-/){split($i,a,"-"); n+=a[2]-a[1]+1} else if($i!="") n++ } print n}')
    case "$eff" in ''|*[!0-9]*|0) ;; *)
      if [ "$D_CPU_EFFECTIVE" = "unknown" ] || [ "$eff" -lt "$D_CPU_EFFECTIVE" ]; then D_CPU_EFFECTIVE="$eff"; D_CGROUP_LIMITED="yes"; fi ;;
    esac
  fi
}

detect_from_system() {
  detect_basic
  detect_identity
  detect_listeners
  detect_ssh
  detect_unknown_listeners
  detect_firewall
  detect_nat
  detect_ipv6
  detect_gai
  detect_docker_published
  detect_misc
  detect_config_source
  detect_protect_mode
}

detect_gai() {
  # 双栈出网线索（只读）：gai.conf 是否设 IPv4 优先 precedence
  local p
  p=$(detect_sys_path /etc/gai.conf)
  if [ -r "$p" ]; then
    if grep -Eq '^[[:space:]]*precedence[[:space:]]+::ffff:0:0/96[[:space:]]+100' "$p"; then
      D_GAI_IPV4_PREF="yes"
    else
      D_GAI_IPV4_PREF="no"
    fi
  fi
}
detect_basic() {
  local v p _hp
  p=$(detect_sys_path /etc/os-release)
  if [ -r "$p" ]; then
    # 只解析需要的字段，不 source 整个文件
    D_OS_ID=$(detect_os_release_value "$p" ID)
    D_OS_ID_LIKE=$(detect_os_release_value "$p" ID_LIKE)
    D_OS_VERSION=$(detect_os_release_value "$p" VERSION_ID)
    D_OS_PRETTY=$(detect_os_release_value "$p" PRETTY_NAME)
    [ -n "$D_OS_ID" ] || D_OS_ID="unknown"
    [ -n "$D_OS_ID_LIKE" ] || D_OS_ID_LIKE="unknown"
    [ -n "$D_OS_VERSION" ] || D_OS_VERSION="unknown"
    [ -n "$D_OS_PRETTY" ] || D_OS_PRETTY="未知系统"
  fi
  D_ARCH=$(ro uname -m); [ -n "$D_ARCH" ] || D_ARCH="unknown"
  D_KERNEL=$(ro uname -r); [ -n "$D_KERNEL" ] || D_KERNEL="unknown"
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    D_VIRT=$(ro systemd-detect-virt); [ -n "$D_VIRT" ] || D_VIRT="unknown"
  fi
  D_CPU=$(ro nproc); [ -n "$D_CPU" ] || D_CPU="unknown"
  p=$(detect_sys_path /proc/meminfo)
  if [ -r "$p" ]; then
    v=$(ro awk '/^MemTotal:/{print int($2/1024)}' "$p"); [ -n "$v" ] && D_MEM_MB="$v"
    v=$(ro awk '/^MemAvailable:/{print int($2/1024)}' "$p"); [ -n "$v" ] && D_MEM_AVAIL_MB="$v"
    v=$(ro awk '/^SwapTotal:/{print int($2/1024)}' "$p"); [ -n "$v" ] && D_SWAP_MB="$v"
  fi
  detect_cgroup_limits
  detect_swap_detail
  p=$(detect_sys_path /)
  v=$(LC_ALL=C df -Ph "$p" | awk 'NR==2{print $2}'); [ -n "$v" ] && D_DISK_TOTAL="$v"
  v=$(LC_ALL=C df -P "$p" | awk 'NR==2{gsub(/%/,"",$5); print $5}'); case "$v" in ''|*[!0-9]*) ;; *) D_DISK_USED_PCT="$v" ;; esac
  v=$(LC_ALL=C df -Pi "$p" | awk 'NR==2{gsub(/%/,"",$5); print $5}'); case "$v" in ''|*[!0-9]*) ;; *) D_INODE_USED_PCT="$v" ;; esac
  # 可用空间 GB：df -Pk 的 Available 是 KB，向下取整到 GiB
  v=$(LC_ALL=C df -Pk "$p" | awk 'NR==2 && $4 ~ /^[0-9]+$/{print int($4/1048576)}')
  case "$v" in ''|*[!0-9]*) ;; *) D_DISK_FREE_GB="$v" ;; esac
  # 根文件系统类型：Swap 文件兼容性判断要用（btrfs 有额外限制）
  v=$(LC_ALL=C df -PT "$p" | awk 'NR==2{print $2}')
  case "$v" in ''|*[!a-zA-Z0-9_.-]*) ;; *) D_ROOT_FS="$v" ;; esac
  # fstab 里是否已有重启会自动启用的 Swap 行（noauto 行不算持久化）
  p=$(detect_sys_path /etc/fstab)
  detect_fstab_swap_persistent "$p"
  case $? in
    0) D_FSTAB_SWAP="yes" ;;
    1) D_FSTAB_SWAP="no" ;;
    *) D_FSTAB_SWAP="unknown" ;;
  esac
  p=$(detect_sys_path /proc/loadavg)
  v=$(ro cut -d' ' -f1-3 "$p"); [ -n "$v" ] && D_LOAD="$v"

  v=$(ro sysctl -n net.ipv4.tcp_congestion_control); [ -n "$v" ] && D_BBR="$v"
  v=$(ro sysctl -n net.core.default_qdisc); [ -n "$v" ] && D_QDISC="$v"
  p=$(detect_sys_path /etc/resolv.conf)
  if [ -r "$p" ]; then
    v=$(ro awk '/^nameserver/{print $2}' "$p" | paste -sd, -)
    [ -n "$v" ] && D_DNS="$v"
  fi
  # NSS hosts 未含 dns/resolve 时系统解析可能根本不用 resolv.conf，
  # 只报 nameserver 会误导排查；读不到 nsswitch 不猜、不加注。
  p=$(detect_sys_path /etc/nsswitch.conf)
  if [ -r "$p" ] && [ "$D_DNS" != "unknown" ]; then
    v=$(ro awk '/^hosts:/{print; exit}' "$p")
    case " $v " in
      *' dns '*|*' dns['*|*' resolve '*|*' resolve['*) ;;
      '  ') ;;
      *) [ -n "$v" ] && D_DNS="$D_DNS（NSS hosts 未含 dns，系统解析可能不用它）" ;;
    esac
  fi
  if command -v timedatectl >/dev/null 2>&1; then
    v=$(ro timedatectl show -p Timezone --value); [ -n "$v" ] || v=$(detect_timezone_fallback || true); [ -n "$v" ] && D_TIMEZONE="$v"
    # 同步判定两件齐：NTP 开关开着 且 已对准。只看 NTPSynchronized 会把
    # NTP 已关、残留旧同步标记误报已同步（AWS 实机证实）。
    local _ntp_on _ntp_sync
    _ntp_on=$(ro timedatectl show -p NTP --value)
    _ntp_sync=$(ro timedatectl show -p NTPSynchronized --value)
    if [ "$_ntp_on" = "yes" ] && [ "$_ntp_sync" = "yes" ]; then
      D_TIMESYNC="yes"
    elif [ "$_ntp_on" = "no" ] || [ "$_ntp_sync" = "no" ]; then
      D_TIMESYNC="no"
    elif [ -n "$_ntp_sync" ]; then
      D_TIMESYNC="unknown"
    fi
  else
    v=$(detect_timezone_fallback || true); [ -n "$v" ] && D_TIMEZONE="$v"
  fi
  if command -v systemctl >/dev/null 2>&1; then
    local _fs_out _fs_rc
    _fs_out=$(systemctl --failed --no-legend --plain 2>/dev/null); _fs_rc=$?
    if [ "$_fs_rc" -eq 0 ]; then
      D_FAILED_SERVICES=$(printf '%s' "$_fs_out" | grep -c . || true)
    else
      D_FAILED_SERVICES="unknown"
    fi
  fi
  if [ -e "$(detect_sys_path /var/run/reboot-required)" ]; then
    D_REBOOT_REQUIRED="yes"
  else
    D_REBOOT_REQUIRED="no"
  fi

  # 查全标准路径才下 no 结论；查不到保持 unknown 不猜（非 root PATH 常缺 sbin）
  D_HAS_3XUI="no"
  for _hp in /usr/local/x-ui /etc/x-ui/x-ui.db /usr/local/bin/x-ui /usr/bin/x-ui; do
    [ -e "$(detect_sys_path "$_hp")" ] && D_HAS_3XUI="yes"
  done
  command -v x-ui >/dev/null 2>&1 && D_HAS_3XUI="yes"
  D_HAS_DOCKER="no"
  for _hp in /usr/bin/docker /usr/local/bin/docker /snap/bin/docker; do
    [ -e "$(detect_sys_path "$_hp")" ] && D_HAS_DOCKER="yes"
  done
  command -v docker >/dev/null 2>&1 && D_HAS_DOCKER="yes"
  D_HAS_NGINX="no"
  for _hp in /usr/sbin/nginx /usr/bin/nginx /usr/local/sbin/nginx /etc/nginx/nginx.conf; do
    [ -e "$(detect_sys_path "$_hp")" ] && D_HAS_NGINX="yes"
  done
  command -v nginx >/dev/null 2>&1 && D_HAS_NGINX="yes"
  # tcpfit 所有权拆分：已安装（D_TCPFIT）≠ 已调优/管理 Swap/BBR
  # （D_TCPFIT_MANAGED）。进菜单自装、/etc/tcpfit 等目录痕迹只算
  # 装过，不算调优过；只有 sysctl 调优配置痕迹才算管理，未真
  # 调优不跳过搭子 Swap/BBR 兜底。
  D_TCPFIT="no"; D_TCPFIT_MANAGED="no"
  if command -v tcpfit >/dev/null 2>&1 || [ -e "$(detect_sys_path /usr/local/bin/tcpfit)" ] \
     || [ -e "$(detect_sys_path /etc/tcpfit)" ] \
     || [ -e "$(detect_sys_path /var/lib/tcpfit)" ]; then
    D_TCPFIT="yes"
  fi
  if [ -e "$(detect_sys_path /etc/sysctl.d/99-tcpfit.conf)" ] \
     || grep -rqs 'tcpfit' "$(detect_sys_path /etc/sysctl.d)" 2>/dev/null; then
    D_TCPFIT="yes"; D_TCPFIT_MANAGED="yes"
  fi

  if command -v journalctl >/dev/null 2>&1; then
    v=$(ro journalctl --disk-usage | detect_journal_mb_parse)
    [ -n "$v" ] && D_JOURNAL_MB="$v"
    # OOM 记录：只数最近日志里有没有，不下结论
    local _oom_out _oom_rc
    _oom_out=$(journalctl -k --no-pager -n 2000 2>/dev/null); _oom_rc=$?
    if [ "$_oom_rc" -eq 0 ] && [ -n "$(printf '%s' "$_oom_out" | tr -d ' \n\r\t')" ]; then
      D_OOM_COUNT=$(printf '%s\n' "$_oom_out" | detect_oom_parse | grep -c . || true)
    else
      # 容器里 journal 无条目/查询失败：unknown，不写 0 冒充没发生
      D_OOM_COUNT="unknown"
    fi
  fi
}

# Swap 形态：读 /proc/swaps 的类型列；zram 设备名优先判 zram，混合写 mixed
detect_swap_detail() {
  local p kinds
  p=$(detect_sys_path /proc/swaps)
  if [ ! -r "$p" ]; then D_SWAP_DETAIL="unknown"; D_ZRAM="unknown"; return 0; fi
  kinds=$(ro awk 'NR>1 && NF>=2 {
    if ($1 ~ /zram/) print "zram"
    else if ($2 == "file") print "file"
    else if ($2 == "partition") print "partition"
    else print "unknown"
  }' "$p" | sort -u | paste -sd, -)
  case "$kinds" in
    '') D_SWAP_DETAIL="none" ;;
    file|partition|zram) D_SWAP_DETAIL="$kinds" ;;
    unknown) D_SWAP_DETAIL="unknown" ;;
    *) D_SWAP_DETAIL="mixed" ;;
  esac
  case ",$kinds," in *,zram,*) D_ZRAM="yes" ;; *) D_ZRAM="no" ;; esac
}

detect_identity() {
  local uid
  uid=$(ro id -u)
  case "$uid" in
    ''|*[!0-9]*) uid="${EUID:-}" ;;
  esac
  if [ "$uid" = "0" ]; then D_IS_ROOT="yes"; else D_IS_ROOT="no"; fi
  # 只看 sudo 在不在，不试运行（试运行可能要密码或写日志）
  if command -v sudo >/dev/null 2>&1; then D_HAS_SUDO="yes"; else D_HAS_SUDO="no"; fi
  detect_hostname_hosts
}

# 主机名是否已绑定回环：没绑时 sudo 等命令会报 unable to resolve
# host、个别服务启动变慢。主机名先读 /etc/hostname（持久值），
# 读不到再问 hostname 命令；/etc/hosts 里 127.0.0.1/127.0.1.1 行
# 带主机名 token 才算绑好。任一读不到写 unknown，不猜。
# shellcheck disable=SC2034 # D_* 检测字段供 exec/rules 读取
detect_hostname_hosts() {
  local hn="" p
  p=$(detect_sys_path /etc/hostname)
  [ -r "$p" ] && hn=$(head -n1 "$p" 2>/dev/null | tr -d ' \t\r')
  if [ -z "$hn" ] && command -v hostname >/dev/null 2>&1; then
    hn=$(ro hostname | head -n1 | tr -d ' \t\r')
  fi
  case "$hn" in
    ''|*[!A-Za-z0-9.-]*|.*|*..*|*-|*.) D_HOSTNAME="unknown"; D_HOSTNAME_IN_HOSTS="unknown"; return 0 ;;
  esac
  D_HOSTNAME="$hn"
  p=$(detect_sys_path /etc/hosts)
  if [ ! -r "$p" ]; then D_HOSTNAME_IN_HOSTS="unknown"; return 0; fi
  if awk -v h="$hn" '
      { line=$0; sub(/#.*/, "", line); sub(/^[ \t]+/, "", line); n=split(line, f, /[ \t]+/)
        if (f[1]=="127.0.0.1" || f[1]=="127.0.1.1")
          for (i=2;i<=n;i++) if (f[i]==h) found=1 }
      END { exit !found }' "$p" 2>/dev/null; then
    D_HOSTNAME_IN_HOSTS="yes"
  else
    D_HOSTNAME_IN_HOSTS="no"
  fi
}

# 监听表：ss -tlnp / -ulnp；带进程读不到就退到不带进程（进程写 unknown）
detect_listeners() {
  local tcp_out udp_out rc
  if ! command -v ss >/dev/null 2>&1; then
    D_LISTENERS="unknown"; D_LISTENERS_TCP="unknown"; D_LISTENER_DETAIL="unknown"; D_UNKNOWN_LISTENERS="unknown"
    return 0
  fi
  _detect_ss_proc_ok="yes"
  tcp_out=$(ss -tlnp 2>/dev/null); rc=$?
  if [ "$rc" -ne 0 ]; then tcp_out=$(ss -tln 2>/dev/null); rc=$?; _detect_ss_proc_ok="no"; fi
  if [ "$rc" -ne 0 ]; then
    D_LISTENERS="unknown"; D_LISTENERS_TCP="unknown"; D_LISTENER_DETAIL="unknown"; D_UNKNOWN_LISTENERS="unknown"
    return 0
  fi
  _detect_ss_tcp="$tcp_out"; _detect_ss_ok="yes"
  udp_out=$(ss -ulnp 2>/dev/null); rc=$?
  _detect_udp_ok="yes"
  if [ "$rc" -ne 0 ]; then
    udp_out=$(ss -uln 2>/dev/null); rc=$?; _detect_ss_proc_ok="no"
    if [ "$rc" -ne 0 ]; then udp_out=""; _detect_udp_ok="no"; fi
  fi
  detect_parse_listeners "$tcp_out" tcp
  local tcp_ports="$_detect_listener_nonloop_ports" detail="$_detect_listener_detail"
  local unknown_candidates="$_detect_unknown_candidates"
  # SSH 选端口避让只看 TCP：单独保留 TCP 非回环监听
  D_LISTENERS_TCP=$(printf '%s' "$tcp_ports" | detect_ports_normalize); [ -n "$D_LISTENERS_TCP" ] || D_LISTENERS_TCP="none"
  detect_parse_listeners "$udp_out" udp
  tcp_ports="$tcp_ports $_detect_listener_nonloop_ports"
  detail="${detail:+$detail
}$_detect_listener_detail"
  detail=$(printf '%s\n' "$detail" | sed '/^$/d')
  unknown_candidates="$unknown_candidates $_detect_unknown_candidates"
  _detect_unknown_candidates="$unknown_candidates"
  if [ -n "$tcp_ports" ]; then
    D_LISTENERS=$(printf '%s' "$tcp_ports" | detect_ports_normalize)
    [ -n "$D_LISTENERS" ] || D_LISTENERS="unknown"
  else
    D_LISTENERS="none"
  fi
  if [ -n "$detail" ]; then D_LISTENER_DETAIL="$detail"; else D_LISTENER_DETAIL="none"; fi
}

# 解析一份 ss 输出：填 _detect_listener_ports/_detail/_unknown_candidates
detect_parse_listeners() {
  local output="$1" proto="$2"
  _detect_listener_ports=""; _detect_listener_detail=""; _detect_unknown_candidates=""; _detect_listener_nonloop_ports=""
  [ -n "$output" ] || return 0
  # 真机 ss -tlnp 无 Netid 列；按地址模式匹配，不靠固定列位
  local line local_addr proc port
  while IFS= read -r line; do
    case "$line" in *LISTEN*|*UNCONN*) ;; *) continue ;; esac
    local_addr=$(printf '%s\n' "$line" | awk '{for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/){print $i; exit}}')
    [ -n "$local_addr" ] || continue
    port="${local_addr##*:}"
    case "$port" in ''|*[!0-9]*) continue ;; esac
    proc=$(printf '%s' "$line" | awk '{ i=index($0,"((\""); if(i){ s=substr($0,i+3); j=index(s,"\""); if(j) print substr(s,1,j-1) } }')
    [ -n "$proc" ] || proc="unknown"
    _detect_listener_ports="$_detect_listener_ports $port"
    # 非回环才进 D_LISTENERS：127.0.0.0/8、::1 纯本机监听不算对外业务
    case "$local_addr" in
      127.*:*|\[::1\]:*) ;;
      *) _detect_listener_nonloop_ports="$_detect_listener_nonloop_ports $port" ;;
    esac
    _detect_listener_detail="${_detect_listener_detail:+$_detect_listener_detail
}$proto $local_addr $proc"
    [ "$proc" = "unknown" ] && _detect_unknown_candidates="$_detect_unknown_candidates $port"
  done <<< "$output"
}

# 未知监听：进程无法识别且不在 {SSH 端口,80,443,53} 的监听端口
# （53 是 DNS 常见端口，算已知；面板常见端口不算已知）
detect_unknown_listeners() {
  local known="80,443,53" p result=""
  if [ "$_detect_ss_ok" != "yes" ] || [ "${_detect_udp_ok:-yes}" != "yes" ]; then
    D_UNKNOWN_LISTENERS="unknown"; return 0
  fi
  [ "$D_SSH_PORTS" != "unknown" ] && known="$known,$D_SSH_PORTS"
  # shellcheck disable=SC2086 # 候选端口是空格分隔串，故意分词
  for p in $_detect_unknown_candidates; do
    # 纯回环未知监听不算对外未知业务
    case ",$D_LISTENERS," in *",$p,"*) ;; *) continue ;; esac
    if ! detect_ports_intersect "$p" "$known"; then
      result="$result $p"
    fi
  done
  if [ -n "$result" ]; then
    # 非 root 时 ss -p 看不到别人进程、退到无 -p 时全看不到：
    # 认不出进程是证据不完整，标 unknown，不把端口清单当已确认的
    # 未知业务（保护模式据此走 unknown 默认跳过，见 exec/rules）。
    if [ "${D_IS_ROOT:-unknown}" != "yes" ] || [ "${_detect_ss_proc_ok:-no}" != "yes" ]; then
      D_UNKNOWN_LISTENERS="unknown"
    else
      D_UNKNOWN_LISTENERS=$(printf '%s' "$result" | detect_ports_normalize)
      [ -n "$D_UNKNOWN_LISTENERS" ] || D_UNKNOWN_LISTENERS="none"
    fi
  else
    D_UNKNOWN_LISTENERS="none"
  fi
}

# Match/Include 扫描（detect_ssh 与 detect_ssh_effective 共用同一实现）：
# 写 D_SSH_MATCH（yes/match-noauth/no/unknown）与 D_SSH_INCLUDE_STATE
# （covered=Include 只指向 sshd_config.d 或无 Include；
#  outside=Include 指向别处、那些文件没扫到；unknown=读不到配置）。
# 注意：sshd -T 本身已合并 Include，Include 状态只说明 Match 扫描
# 覆盖范围，不影响 sshd -T 有效值本身的可信度。
detect_ssh_match_scan() {
  # Match 块评估：sshd -T 无 -C 只给全局/当前连接上下文，Match User/Group/
  # Address 里若改了认证项，全局值会假报。扫描主配置与 drop-in：
  # Match 块内出现认证指令 -> D_SSH_MATCH=yes 且密码/公钥标 unknown；
  # 有 Match 但无认证指令 -> match-noauth；读不到配置 -> unknown。
  D_SSH_MATCH="unknown"
  local _ssh_conf _match_auth="no" _match_any="no" _readable="no" _include_unknown="no"
  local -a _ssh_files=()
  for _ssh_conf in "$(detect_sys_path /etc/ssh/sshd_config)" "$(detect_sys_path /etc/ssh/sshd_config.d)"/*.conf; do
  [ -f "$_ssh_conf" ] && _ssh_files+=("$_ssh_conf")
  done
  # 任一已扫文件（主配置或 drop-in）Include 指向 sshd_config.d
  # 之外时，那些文件没扫到，不能报 no（假阴性会放行关密码），
  # 标 unknown。drop-in 里再 Include 外部文件同样漏扫，必须全扫。
  # 逐路径判定：同行多路径任一外部即 outside；路径只是含
  # sshd_config.d 子串（如 /tmp/sshd_config.d/evil.conf、
  # sshd_config.d/../extra.conf）不豁免。只有恰好指向
  # /etc/ssh/sshd_config.d/（或相对 sshd_config.d/）下单层
  # *.conf 才算 covered（与实际扫描的 *.conf 集合一致）。
  if [ "${#_ssh_files[@]}" -gt 0 ] && \
   awk '
     function covered(p,   rest) {
       while (substr(p, 1, 2) == "./") p=substr(p, 3)
       if (p ~ /^\/etc\/ssh\/sshd_config\.d\//) rest=substr(p, 24)
       else if (p ~ /^sshd_config\.d\//) rest=substr(p, 15)
       else return 0
       return (rest ~ /^[^\/]+\.conf$/)
     }
     {
       line=$0
       sub(/^[[:space:]]+/, "", line)
       if (line ~ /^#/) next
       if (line !~ /^[Ii][Nn][Cc][Ll][Uu][Dd][Ee]([[:space:]]|=)/) next
       sub(/^[Ii][Nn][Cc][Ll][Uu][Dd][Ee][[:space:]]*=?[[:space:]]*/, "", line)
       n=split(line, parts, /[[:space:]]+/)
       if (n==0 || parts[1]=="") { found=1; next }
       for (i=1;i<=n;i++) if (parts[i]!="" && !covered(parts[i])) found=1
     }
     END { exit !found }
   ' "${_ssh_files[@]}" 2>/dev/null; then
  _include_unknown="yes"
  fi
  if [ "${#_ssh_files[@]}" -gt 0 ]; then
  local _match_out
  # 指令可用空白或 = 分隔（PasswordAuthentication=no 也算）；Match 内
  # 认证相关指令取宽口径（PermitRootLogin/AllowUsers/AuthorizedKeysFile
  # 等都会改变实际登录方式），宁可标 unknown 也不假报无 Match 影响。
  if _match_out=$(awk '
    FNR==1 { inmatch=0 }
    { low=tolower($0) }
    low ~ /^[[:space:]]*match[[:space:]=]+all([[:space:]]|$)/ { inmatch=0; next }
    low ~ /^[[:space:]]*match[[:space:]=]/ { inmatch=1; any=1; next }
    inmatch && low ~ /^[[:space:]]*(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|pubkeyauthentication|authenticationmethods|permitrootlogin|permitemptypasswords|allowusers|denyusers|allowgroups|denygroups|authorizedkeysfile|authorizedprincipalsfile|trustedusercakeys|hostbasedauthentication|gssapiauthentication|kerberosauthentication|pubkeyacceptedalgorithms|authorizedkeyscommand)[[:space:]=]/ { auth=1 }
    END { printf "%s %s", (any?"yes":"no"), (auth?"yes":"no") }
  ' "${_ssh_files[@]}" 2>/dev/null); then
    _readable="yes"
    read -r _match_any _match_auth <<<"$_match_out"
  fi
  fi
  if [ "$_readable" = "yes" ]; then
  if [ "$_match_auth" = "yes" ]; then
    D_SSH_MATCH="yes"
    D_SSH_PASSWORD="unknown"; D_SSH_PUBKEY="unknown"
  elif [ "$_include_unknown" = "yes" ]; then
    D_SSH_MATCH="unknown"
    D_SSH_PASSWORD="unknown"; D_SSH_PUBKEY="unknown"
  elif [ "$_match_any" = "yes" ]; then
    D_SSH_MATCH="match-noauth"
  else
    D_SSH_MATCH="no"
  fi
  fi
  if [ "$_include_unknown" = "yes" ]; then
    # 读不到 Match 全貌时同样不保留 sshd -T 认证值冒充已确认
    D_SSH_PASSWORD="unknown"; D_SSH_PUBKEY="unknown"
  fi
  if [ "$_readable" != "yes" ] && [ "$_include_unknown" != "yes" ]; then
    D_SSH_INCLUDE_STATE="unknown"
  elif [ "$_include_unknown" = "yes" ]; then
    D_SSH_INCLUDE_STATE="outside"
  else
    D_SSH_INCLUDE_STATE="covered"
  fi
}

# SSH 端口证据合并：当前证据四类——sshd -T / ss 监听 sshd 进程 /
# systemd ssh.socket|sshd.socket 的 Listen（仅 unit active 时算）/
# socket 端口的实际监听；外加历史证据一类——SSH_CONNECTION 第 4 字段
# （本会话建连时的服务端端口，改端口后旧窗口仍是旧值，只作佐证/兜底）
detect_ssh() {
  local sshd_t="" ev_config="" ev_listen="" ev_socket="" ev_session=""
  local classes=0 union="" conflict="no" unit state listen_out

  if command -v sshd >/dev/null 2>&1; then
    sshd_t=$(ro sshd -T)
    if [ -n "$sshd_t" ]; then
      ev_config=$(printf '%s\n' "$sshd_t" | awk '$1=="port"{print $2}' | detect_ports_normalize)
      local v
      v=$(printf '%s\n' "$sshd_t" | awk '$1=="passwordauthentication"{print $2}')
      local _kbd
      # kbd/challenge 两别名任一 yes 即密码类登录开着（不取最后一行）；
      # 全部出现的值都 no 且至少一个，才算关。
      _kbd=$(printf '%s\n' "$sshd_t" | awk '$1=="kbdinteractiveauthentication"||$1=="challengeresponseauthentication"{print $2}')
      if [ "$v" = "no" ] && [ -n "$_kbd" ] && ! printf '%s\n' "$_kbd" | grep -qvx 'no'; then D_SSH_PASSWORD="no";
      elif [ "$v" = "yes" ] || printf '%s\n' "$_kbd" | grep -qx 'yes'; then D_SSH_PASSWORD="yes";
      elif [ -n "$v" ]; then D_SSH_PASSWORD="unknown"; fi
      v=$(printf '%s\n' "$sshd_t" | awk '$1=="pubkeyauthentication"{print $2}')
      [ -n "$v" ] && D_SSH_PUBKEY="$v"
    fi
  fi

  detect_ssh_match_scan

  if [ "$_detect_ss_ok" = "yes" ]; then
    ev_listen=$(printf '%s\n' "$_detect_ss_tcp" \
      | awk '$0 ~ /"sshd"|"sshd-session"|"sshd-auth"/ {for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/){print $i; break}}' \
      | sed 's/.*://' | detect_ports_normalize)
  fi

  D_SSH_SOCKET="unknown"
  if command -v systemctl >/dev/null 2>&1; then
    local socket_known="no" svc_enabled="" sock_enabled=""
    # socket 激活后 service 变 active、socket 可能 inactive（AWS 实测）：
    # socket enabled 且 service 未 enabled 仍是 socket 模式，
    # Listen 属性 inactive 时也可读，一并作主证据。
    for unit in ssh.service sshd.service; do
      [ "$(ro systemctl is-enabled "$unit" | head -n1 | tr -d ' \r')" = "enabled" ] && svc_enabled="yes"
    done
    for unit in ssh.socket sshd.socket; do
      state=$(ro systemctl is-active "$unit" | head -n1 | tr -d ' \r')
      sock_enabled=""
      [ "$(ro systemctl is-enabled "$unit" | head -n1 | tr -d ' \r')" = "enabled" ] && sock_enabled="yes"
      case "$state" in
        active)
          D_SSH_SOCKET="yes"; socket_known="yes" ;;
        inactive|failed|activating|deactivating|reloading)
          socket_known="yes"
          if [ "$sock_enabled" = "yes" ] && [ "$svc_enabled" != "yes" ]; then
            D_SSH_SOCKET="yes"
          fi
          ;;
      esac
      if [ "$D_SSH_SOCKET" = "yes" ] && { [ "$state" = "active" ] || [ "$sock_enabled" = "yes" ]; }; then
        listen_out=$(ro systemctl show -p Listen --value "$unit")
        if [ -n "$listen_out" ]; then
          local ports
          # Listen 多端口可能同行空格分隔（[::]:22 (Stream) 0.0.0.0:2222 (Stream)），逐 token 取
          ports=$(printf '%s\n' "$listen_out" | awk '{for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/) print $i}' \
            | sed 's/.*://' | detect_ports_normalize)
          [ -n "$ports" ] && ev_socket=$(printf '%s,%s' "$ev_socket" "$ports" | detect_ports_normalize)
        fi
      fi
    done
    if [ "$D_SSH_SOCKET" != "yes" ] && [ "$socket_known" = "yes" ]; then
      D_SSH_SOCKET="no"
    fi
  fi
  # socket 模式实际监听证据：ss 里真有进程（systemd/sshd）在 socket
  # 端口上听，与 Listen 互证（socket 监听进程是 systemd 不是 sshd）
  local ev_actual=""
  if [ "$D_SSH_SOCKET" = "yes" ] && [ -n "$ev_socket" ] && [ "$_detect_ss_ok" = "yes" ]; then
    local _all_listen _lp
    _all_listen=$(printf '%s\n' "$_detect_ss_tcp" \
      | awk '{for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/){print $i; break}}' \
      | sed 's/.*://' | detect_ports_normalize)
    local _old_ifs="${IFS-$' \t\n'}"; IFS=','
    # shellcheck disable=SC2206
    local -a _sock_arr=($ev_socket)
    IFS="$_old_ifs"
    for _lp in "${_sock_arr[@]}"; do
      case ",$_all_listen," in
        *",$_lp,"*) ev_actual=$(printf '%s,%s' "$ev_actual" "$_lp" | detect_ports_normalize) ;;
      esac
    done
  fi

  # 历史会话证据：SSH_CONNECTION="客户端IP 客户端端口 服务端IP 服务端端口"，
  # 服务端端口是建连那一刻的值；之后改过端口，旧窗口里仍是旧端口。
  if [ -n "${SSH_CONNECTION:-}" ]; then
    local session_port
    session_port=$(printf '%s' "$SSH_CONNECTION" | awk '{print $4}')
    ev_session=$(printf '%s' "$session_port" | detect_ports_normalize)
    if [ -n "$ev_session" ]; then D_SSH_SESSION_PORT="$ev_session"; fi
  fi

  # 合并只看当前证据：任两类完全无交集 = 真冲突，整体 unknown，绝不猜；
  # 有交集则取并集（双端口过渡期配置与监听不完全一致也安全放行并集）。
  # socket 模式例外：监听端口由 socket Listen 决定，sshd -T 的 Port
  # 常是默认 22 与 Listen 不一致，不作冲突证据（以 Listen+实际监听为准）。
  # 历史会话证据不参与冲突判定、不并入端口集：改端口关旧后旧窗口会话
  # 仍是旧端口，拿它否决配置+监听的一致结论会误报 unknown。它只在
  # 没有任何当前证据时兜底（partial），或与实际监听交集时作佐证；
  # 当前证据真冲突时会话站哪边都不能救回。
  if [ "$D_SSH_SOCKET" = "yes" ] && [ -n "$ev_socket" ] && [ -n "$ev_config" ] \
     && ! detect_ports_intersect "$ev_config" "$ev_socket"; then
    ev_config=""
  fi
  local ev
  for ev in "$ev_config" "$ev_listen" "$ev_socket" "$ev_actual"; do
    [ -n "$ev" ] || continue
    classes=$((classes + 1))
    if [ -n "$union" ] && ! detect_ports_intersect "$ev" "$union"; then
      conflict="yes"
    fi
    union=$(printf '%s,%s' "$union" "$ev" | detect_ports_normalize)
  done
  if [ "$conflict" = "yes" ]; then
    D_SSH_PORTS="unknown"; D_SSH_PORTS_CONFIDENCE="unknown"
  elif [ "$classes" -ge 2 ]; then
    D_SSH_PORTS="$union"; D_SSH_PORTS_CONFIDENCE="confirmed"
  elif [ "$classes" -eq 1 ]; then
    D_SSH_PORTS="$union"
    # 单类当前证据 + 会话佐证：只有 ss 实际监听本身能证明当前在听，
    # 会话与之交集才升 confirmed；config / socket Listen 是「应该在听」，
    # 历史会话证明不了此刻仍在监听，保持 partial，不降低安全标准。
    if [ -n "$ev_listen" ] && [ -n "$ev_session" ] \
       && detect_ports_intersect "$ev_session" "$union"; then
      D_SSH_PORTS_CONFIDENCE="confirmed"
    else
      D_SSH_PORTS_CONFIDENCE="partial"
    fi
  elif [ -n "$ev_session" ]; then
    # 无当前证据时历史会话兜底：只报 partial，相关危险操作仍受限
    D_SSH_PORTS="$ev_session"; D_SSH_PORTS_CONFIDENCE="partial"
  else
    D_SSH_PORTS="unknown"; D_SSH_PORTS_CONFIDENCE="unknown"
  fi
}

# 防火墙：真读规则集计数。UFW 精确匹配 Status 行（先判 inactive，
# 避免 "inactive" 含 "active" 子串被误判）；nft/iptables 读不到写 unknown。
detect_firewall() {
  local ufw_state="absent" ufw_rules="unknown" ufw_default="unknown"
  local nft_state="absent" nft_rules="unknown" nft_default="unknown"
  local ipt_state="absent" ipt_rules="unknown" ipt_default="unknown"
  local out rc line v

  if command -v ufw >/dev/null 2>&1; then
    out=$(LC_ALL=C ufw status 2>/dev/null); rc=$?
    line=$(printf '%s\n' "$out" | head -n1 | tr -d '\r')
    if [ "$rc" -ne 0 ]; then
      ufw_state="unknown"
    else
      case "$line" in
        "Status: inactive") ufw_state="inactive" ;;
        "Status: active") ufw_state="active" ;;
        *) ufw_state="unknown" ;;
      esac
    fi
    if [ "$ufw_state" = "active" ] || [ "$ufw_state" = "inactive" ]; then
      out=$(LC_ALL=C ufw status numbered 2>/dev/null); rc=$?
      if [ "$rc" -eq 0 ]; then
        ufw_rules=$(printf '%s\n' "$out" | grep -c '^\[[[:space:]]*[0-9][0-9]*\]' || true)
        # 规则明细（端口/动作/来源）供业务证据判定：搭子自建的
        # SSH+80/443 放行不算已有业务。格式 port/proto:ACTION:from
        # 明细解析与 vpscmd_ufw_parse_rules 对齐：剥 [ n] 编号（1-9 号
        # 编号与目标是两个字段，旧 $2/$3/$4 整体错位）、剥目标后的括号
        # 应用名/(v6)（22/tcp (OpenSSH)、22/tcp (v6)）、按 ALLOW|LIMIT|
        # DENY|REJECT 定位动作、其后 IN/OUT 与来源（Anywhere (v6) 含
        # (v6) 原样保留）；OUT 不算入站明细，行尾注释不参与。
        D_FW_RULE_DETAIL=$(printf '%s\n' "$out" | awk '
          /^\[[[:space:]]*[0-9]+\]/ {
            line=$0; sub(/[[:space:]]#.*$/, "", line)
            sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", line); $0=line
            act=""; ai=0
            for (i=1;i<=NF;i++) if ($i=="ALLOW"||$i=="LIMIT"||$i=="DENY"||$i=="REJECT") { act=$i; ai=i; break }
            if (act=="") next
            to=$1
            # on 接口限定保留在明细里（22/tcp on eth0 不得洗成
            # 22/tcp 全来源自建规则）；逗号转义防多端口条目拆分
            for (i=2;i<ai;i++) if ($i=="on") to=to " on " $(i+1)
            dir=""; fi=ai+1
            if ($(ai+1)=="IN" || $(ai+1)=="OUT" || $(ai+1)=="FWD") { dir=$(ai+1); fi=ai+2 }
            if (dir=="OUT" || dir=="FWD") next
            from=""; for (i=fi;i<=NF;i++) from=from (from==""?"":" ") $i
            if (from=="") next
            gsub(/,/, "%2C", to); gsub(/,/, "%2C", from)
            print to":"act":"from
          }' | paste -sd, -)
        case "$ufw_rules" in ''|*[!0-9]*) ufw_rules="unknown" ;; esac
      fi
      out=$(LC_ALL=C ufw status verbose 2>/dev/null); rc=$?
      if [ "$rc" -eq 0 ]; then
        v=$(printf '%s\n' "$out" | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' | head -n1)
        case "$v" in
          deny|reject) ufw_default="deny" ;;
          allow) ufw_default="allow" ;;
        esac
      fi
    fi
  fi

  if [ "$ufw_state" = "active" ]; then
    D_FW="ufw-active"; D_FW_RULES="$ufw_rules"; D_FW_DEFAULT_IN="$ufw_default"
    return 0
  fi

  # UFW 未启用时再看 nft/iptables 是否真有规则在生效
  if command -v nft >/dev/null 2>&1; then
    out=$(LC_ALL=C nft list ruleset 2>/dev/null); rc=$?
    if [ "$rc" -eq 0 ]; then
      nft_state="ok"
      # 数 chain 块（深度>=2）里的规则行，排除 type/policy 等声明行；
      # set 元素等多行结构是近似计数，够判断「有没有现有规则」
      nft_rules=$(printf '%s\n' "$out" | awk '
        {
          line = $0
          gsub(/^[ \t]+|[ \t]+$/, "", line)
          if (line == "" || line ~ /^#/) next
          if (line == "}") { depth--; next }
          if (line ~ /^chain DOCKER/) docker = depth + 1
          if (docker && depth < docker) docker = 0
          if (!docker && depth >= 2 && line !~ /^(type|policy|comment|elements|flags|auto-merge|size|timeout|gc-interval)([ \t;]|$)/ && line !~ /\{$/) count++
          tmp = line; opens = gsub(/\{/, "{", tmp)
          tmp = line; closes = gsub(/\}/, "}", tmp)
          depth += opens - closes
        }
        END { print count + 0 }')
      # 多表/多 input 链 policy 全部遍历：任一 drop/reject 即
      # 入站默认拒绝；全部 accept 才 allow；无 policy 可读
      # （含 hook input 链没写 policy）保持 unknown，不猜。
      v=$(printf '%s\n' "$out" | awk '
        /hook input/ {
          if (match($0, /policy [a-z]+;/)) {
            pol=substr($0, RSTART+7, RLENGTH-8); seen=1
            if (pol=="drop" || pol=="reject") deny=1
            else if (pol!="accept") other=1
          } else other=1
        }
        END { if (deny) print "deny"; else if (seen && !other) print "allow"; else print "unknown" }')
      case "$v" in
        deny) nft_default="deny" ;;
        allow) nft_default="allow" ;;
        *) nft_default="unknown" ;;
      esac
    else
      nft_state="fail"
    fi
  fi
  if [ "$nft_rules" = "unknown" ] || [ "$nft_rules" = "0" ]; then
    if command -v iptables >/dev/null 2>&1; then
      out=$(iptables -S 2>/dev/null); rc=$?
      if [ "$rc" -eq 0 ]; then
        ipt_state="ok"
        ipt_rules=$(printf '%s\n' "$out" | grep -c '^-A ' || true)
        case "$ipt_rules" in ''|*[!0-9]*) ipt_rules="unknown" ;; esac
        v=$(printf '%s\n' "$out" | sed -n 's/^-P INPUT \([A-Z]*\).*/\1/p' | head -n1)
        case "$v" in
          DROP|REJECT) ipt_default="deny" ;;
          ACCEPT) ipt_default="allow" ;;
        esac
      else
        ipt_state="fail"
      fi
    fi
  fi

  if [ "$nft_state" = "ok" ] && [ "$nft_rules" != "0" ] && [ "$nft_rules" != "unknown" ]; then
    D_FW="nftables"; D_FW_RULES="$nft_rules"; D_FW_DEFAULT_IN="$nft_default"
  elif [ "$ipt_state" = "ok" ] && [ "$ipt_rules" != "0" ] && [ "$ipt_rules" != "unknown" ]; then
    D_FW="iptables"; D_FW_RULES="$ipt_rules"; D_FW_DEFAULT_IN="$ipt_default"
  elif [ "$ufw_state" = "inactive" ]; then
    D_FW="ufw-inactive"; D_FW_RULES="$ufw_rules"; D_FW_DEFAULT_IN="$ufw_default"
    # 别的防火墙读不到时，规则条数不能断言为 0
    if [ "$D_FW_RULES" = "0" ] && { [ "$nft_state" = "fail" ] || [ "$ipt_state" = "fail" ]; }; then
      D_FW_RULES="unknown"
    fi
  elif [ "$ufw_state" = "unknown" ]; then
    D_FW="ufw-unknown"; D_FW_RULES="unknown"; D_FW_DEFAULT_IN="unknown"
  elif [ "$nft_state" = "fail" ] || [ "$ipt_state" = "fail" ]; then
    # 命令在但读不到规则集（多半没权限）：写 unknown，不许只看命令存在下结论
    D_FW="unknown"; D_FW_RULES="unknown"; D_FW_DEFAULT_IN="unknown"
  elif [ "$nft_state" = "ok" ] || [ "$ipt_state" = "ok" ]; then
    D_FW="none-detected"; D_FW_RULES="0"
    D_FW_DEFAULT_IN="$ipt_default"
  else
    D_FW="none-detected"; D_FW_RULES="0"; D_FW_DEFAULT_IN="unknown"
  fi
}

# NAT 状态：真读 nft 规则集与 iptables nat 表。任一读到 NAT 规则写
# present；至少一个来源读成功且没有读失败、且无 NAT 规则写 none；
# 工具在但读不到（多半没权限）写 unknown，不猜。两个工具都不在且
# 没有 Docker 时写 none（无 NAT 工具与规则证据的干净机器）；
# 有 Docker 又无工具可查时写 unknown。
detect_nat() {
  local out rc readable=0 failed=0 present="no"
  if command -v nft >/dev/null 2>&1; then
    out=$(LC_ALL=C nft list ruleset 2>/dev/null); rc=$?
    if [ "$rc" -eq 0 ]; then
      readable=$((readable + 1))
      # 只认 NAT 动作（dnat/redirect/masquerade/snat），不认
      # "type nat" 链声明（Docker 空 nat 链会误报）；排除 DOCKER 链
      if printf '%s\n' "$out" | detect_nat_nft_parse; then
        present="yes"
      fi
    else
      failed=$((failed + 1))
    fi
  fi
  if command -v iptables >/dev/null 2>&1; then
    out=$(LC_ALL=C iptables -t nat -S 2>/dev/null); rc=$?
    if [ "$rc" -eq 0 ]; then
      readable=$((readable + 1))
      if printf '%s\n' "$out" | grep -Ev 'docker0|br-[0-9a-f]|172\.(1[6-9]|2[0-9]|3[01])\.' | grep -Eq '^-A[[:space:]].*-j[[:space:]](DNAT|REDIRECT)([[:space:]]|$)|^-A[[:space:]](POSTROUTING|PREROUTING).*-j[[:space:]](MASQUERADE|SNAT)([[:space:]]|$)'; then
        # POSTROUTING MASQUERADE 需非容器源才算公网 NAT（上面已排除容器网段行）
        present="yes"
      fi
    else
      failed=$((failed + 1))
    fi
  fi
  if [ "$present" = "yes" ]; then
    D_NAT_STATE="present"
  elif [ "$readable" -gt 0 ] && [ "$failed" -eq 0 ]; then
    D_NAT_STATE="none"
  elif [ "$readable" -eq 0 ] && [ "$failed" -eq 0 ] && [ "$D_HAS_DOCKER" != "yes" ]; then
    D_NAT_STATE="none"
  else
    D_NAT_STATE="unknown"
  fi
}

# IPv6 分开看：全局地址与默认路由是两回事（有地址没路由也连不出去）
detect_ipv6() {
  local out rc v
  if command -v ip >/dev/null 2>&1; then
    out=$(ip -6 addr show scope global 2>/dev/null); rc=$?
    if [ "$rc" -eq 0 ]; then
      # 只认非回环、非链路本地的全局地址
      v=$(printf '%s\n' "$out" | awk '$1=="inet6"{split($2,a,"/"); print a[1]}' \
        | grep -v -e '^::1$' -e '^fe[89ab]' -e '^f[cd]' || true)
      if [ -n "$v" ]; then D_IPV6_GLOBAL="yes"; else D_IPV6_GLOBAL="no"; fi
    else
      D_IPV6_GLOBAL="unknown"
    fi
    out=$(ip -6 route show default 2>/dev/null); rc=$?
    if [ "$rc" -eq 0 ]; then
      if [ -n "$(printf '%s' "$out" | tr -d ' \n\r\t')" ]; then
        D_IPV6_ROUTE="yes"
      else
        D_IPV6_ROUTE="no"
      fi
    else
      D_IPV6_ROUTE="unknown"
    fi
  else
    # 没有 ip 命令时退到 /proc：scope 字段 00 是全局，地址全零尾 1 是回环
    local p
    p=$(detect_sys_path /proc/net/if_inet6)
    if [ -r "$p" ]; then
      v=$(ro awk '$4=="00" && $1!="00000000000000000000000000000001" && $1 !~ /^f[cd]/{print $1}' "$p")
      if [ -n "$v" ]; then D_IPV6_GLOBAL="yes"; else D_IPV6_GLOBAL="no"; fi
    else
      D_IPV6_GLOBAL="unknown"
    fi
    D_IPV6_ROUTE="unknown"
  fi
  case "$D_IPV6_GLOBAL" in
    yes) D_IPV6="yes" ;;
    no) D_IPV6="no" ;;
    *) D_IPV6="unknown" ;;
  esac
}

# Docker 发布端口：docker ps 本机查询；按契约，docker 不在或
# 查不到（守护进程没跑/没权限）都写 unknown，不冒充 none
detect_docker_published() {
  local out rc list
  if ! command -v docker >/dev/null 2>&1; then
    D_DOCKER_PUBLISHED="unknown"; return 0
  fi
  out=$(docker ps --format '{{.Ports}}' 2>/dev/null); rc=$?
  if [ "$rc" -ne 0 ]; then
    D_DOCKER_PUBLISHED="unknown"; return 0
  fi
  # Ports 形如 0.0.0.0:8080->80/tcp, :::8080->80/tcp, 80/tcp（未发布）
  list=$(printf '%s\n' "$out" | tr ',' '\n' \
    | sed -n 's/^[[:space:]]*\([^[:space:]]*\)->.*/\1/p' \
    | sed 's/^:::/[::]:/' | awk '{ if ($0 ~ /:[0-9]+-[0-9]+$/) print $0"（端口范围，整段对外）"; else print }' | sort -u | paste -sd, -)
  if [ -n "$list" ]; then D_DOCKER_PUBLISHED="$list"; else D_DOCKER_PUBLISHED="none"; fi
}

detect_misc() {
  local v out rc p f
  detect_cloud_provider >/dev/null

  # cloud-init：存在只写 D_CLOUD_INIT；运行中单独判
  if command -v cloud-init >/dev/null 2>&1; then
    D_CLOUD_INIT="yes"
    out=$(cloud-init status 2>/dev/null); rc=$?
    v=$(printf '%s\n' "$out" | sed -n 's/^status:[[:space:]]*//p' | head -n1 | tr -d ' \r')
    if [ "$rc" -ne 0 ] && [ -z "$v" ]; then
      D_CLOUD_INIT_RUNNING="unknown"
    else
      case "$v" in
        running) D_CLOUD_INIT_RUNNING="yes" ;;
        done|error|disabled|not*run*) D_CLOUD_INIT_RUNNING="no" ;;
        *) D_CLOUD_INIT_RUNNING="unknown" ;;
      esac
    fi
  elif [ -d "$(detect_sys_path /var/lib/cloud)" ]; then
    D_CLOUD_INIT="yes"; D_CLOUD_INIT_RUNNING="unknown"
  else
    D_CLOUD_INIT="no"; D_CLOUD_INIT_RUNNING="no"
  fi

  # apt/dpkg 是否被占：锁文件存在且 fuser 查到占用才算 busy
  local locks="" lock
  for lock in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock; do
    p=$(detect_sys_path "$lock")
    [ -e "$p" ] && locks="$locks $p"
  done
  if [ -z "$locks" ]; then
    D_APT_BUSY="no"
  elif command -v fuser >/dev/null 2>&1; then
    # shellcheck disable=SC2086 # locks 是空格分隔的路径串，故意分词
    fuser $locks >/dev/null 2>&1; rc=$?
    case "$rc" in
      0) D_APT_BUSY="yes" ;;
      1) D_APT_BUSY="no" ;;
      *) D_APT_BUSY="unknown" ;;
    esac
  else
    D_APT_BUSY="unknown"
  fi

  # 基础包缺失：与 exec 共用同一清单（VPSDAZI_BASE_PACKAGES），dpkg -s
  # 逐个查 Status；虚拟包认 Provides（如 Debian13 bind9-dnsutils
  # Provides dnsutils，dpkg -s dnsutils 查不到）或命令存在（dig）。
  if command -v dpkg >/dev/null 2>&1; then
    local pkg missing=""
    for pkg in "${VPSDAZI_BASE_PACKAGES[@]}"; do
      if ! detect_pkg_installed "$pkg"; then
        missing="${missing:+$missing,}$pkg"
      fi
    done
    if [ -n "$missing" ]; then D_PKG_MISSING="$missing"; else D_PKG_MISSING="none"; fi
  else
    D_PKG_MISSING="unknown"
  fi

  detect_fail2ban

  # BBR 是否可用（内核支持列表含 bbr），与当前是否已启用分开
  if command -v sysctl >/dev/null 2>&1; then
    out=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null); rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
      case " $out " in
        *" bbr "*) D_BBR_AVAILABLE="yes" ;;
        *) D_BBR_AVAILABLE="no" ;;
      esac
    else
      D_BBR_AVAILABLE="unknown"
    fi
  else
    p=$(detect_sys_path /proc/sys/net/ipv4/tcp_available_congestion_control)
    if [ -r "$p" ]; then
      out=$(ro cat "$p")
      case " $out " in
        *" bbr "*) D_BBR_AVAILABLE="yes" ;;
        *) D_BBR_AVAILABLE="no" ;;
      esac
    else
      D_BBR_AVAILABLE="unknown"
    fi
  fi

  # BBR 编译为模块(=m)未加载时可用列表不含 bbr：有模块文件即算可用，
  # step_bbr 写配置前会 modprobe（真机 AWS Debian13 实证）
  if [ "$D_BBR_AVAILABLE" = "no" ]; then
    # modinfo 常在 /usr/sbin 不在普通 PATH，只靠 command -v 会误判不支持；
    # 模块文件在 /lib/modules 或 /usr/lib/modules（usrmerge 差异）都查。
    local _modinfo=""
    if command -v modinfo >/dev/null 2>&1; then _modinfo="modinfo"
    elif [ -x "$(detect_sys_path /usr/sbin/modinfo)" ]; then _modinfo="$(detect_sys_path /usr/sbin/modinfo)"
    elif [ -x "$(detect_sys_path /sbin/modinfo)" ]; then _modinfo="$(detect_sys_path /sbin/modinfo)"; fi
    if [ -d "$(detect_sys_path /sys/module/tcp_bbr)" ] || \
       { [ -n "$_modinfo" ] && "$_modinfo" tcp_bbr >/dev/null 2>&1; } || \
       ls "$(detect_sys_path "/lib/modules/$(uname -r)/kernel/net/ipv4")"/tcp_bbr.ko* >/dev/null 2>&1 || \
       ls "$(detect_sys_path "/usr/lib/modules/$(uname -r)/kernel/net/ipv4")"/tcp_bbr.ko* >/dev/null 2>&1; then
      D_BBR_AVAILABLE="yes"
    fi
  fi

  # journald 限额：主配置先读，drop-in 按文件名序覆盖（同名 etc>run>usr/lib
  # 遮蔽）；空赋值=重置默认 unset。只看 etc 会漏 run/usr/lib 的覆盖。
  local journal_limit="" _jseen="" _jlist="" _jd _jf _jb
  p=$(detect_sys_path /etc/systemd/journald.conf)
  if [ -r "$p" ] && grep -Eq '^[[:space:]]*SystemMaxUse[[:space:]]*=' "$p" 2>/dev/null; then
    journal_limit=$(ro sed -n 's/^[[:space:]]*SystemMaxUse[[:space:]]*=\([^#]*\).*/\1/p' "$p" | tail -n1 | tr -d ' \t'); _jseen=1
  fi
  for _jd in /usr/lib/systemd/journald.conf.d /run/systemd/journald.conf.d /etc/systemd/journald.conf.d; do
    for _jf in "$(detect_sys_path "$_jd")"/*.conf; do
      [ -r "$_jf" ] || continue; _jb=$(basename "$_jf")
      _jlist=$(printf '%s\n' "$_jlist" | awk -F'\t' -v b="$_jb" '$1!=b')
      _jlist="${_jlist:+$_jlist
}$_jb	$_jf"
    done
  done
  if [ -n "$_jlist" ]; then
    while IFS="$(printf '\t')" read -r _jb _jf; do
      [ -n "$_jf" ] || continue
      if grep -Eq '^[[:space:]]*SystemMaxUse[[:space:]]*=' "$_jf" 2>/dev/null; then
        journal_limit=$(ro sed -n 's/^[[:space:]]*SystemMaxUse[[:space:]]*=\([^#]*\).*/\1/p' "$_jf" | tail -n1 | tr -d ' \t'); _jseen=1
      fi
    done <<EOF
$(printf '%s\n' "$_jlist" | LC_ALL=C sort)
EOF
  fi
  [ "$_jseen" = "1" ] && [ -z "$journal_limit" ] && journal_limit="unset"
  if [ -n "$journal_limit" ]; then
    D_JOURNAL_LIMIT="$journal_limit"
  elif command -v journalctl >/dev/null 2>&1 || [ -d "$(detect_sys_path /etc/systemd)" ]; then
    D_JOURNAL_LIMIT="unset"
  else
    D_JOURNAL_LIMIT="unknown"
  fi

  detect_timesync_service
  detect_non_system_service
}

detect_fail2ban() {
  local load="" state=""
  if command -v systemctl >/dev/null 2>&1; then
    load=$(ro systemctl show -p LoadState --value fail2ban | head -n1 | tr -d ' \r')
    state=$(ro systemctl is-active fail2ban | head -n1 | tr -d ' \r')
  fi
  if [ "$state" = "active" ]; then
    D_FAIL2BAN="active"
  elif [ "$load" = "not-found" ] && ! command -v fail2ban-client >/dev/null 2>&1 \
       && [ ! -d "$(detect_sys_path /etc/fail2ban)" ]; then
    D_FAIL2BAN="absent"
  elif [ "$state" = "inactive" ] || [ "$state" = "failed" ]; then
    D_FAIL2BAN="inactive"
  elif command -v fail2ban-client >/dev/null 2>&1 \
       || [ -d "$(detect_sys_path /etc/fail2ban)" ] || [ "$load" = "loaded" ]; then
    D_FAIL2BAN="unknown"
  elif [ -n "$load" ] || [ -n "$state" ]; then
    D_FAIL2BAN="absent"
  else
    D_FAIL2BAN="unknown"
  fi
}

# 时间同步服务：只认正在运行的；systemctl 能答且都没运行写 none
detect_timesync_service() {
  local unit state known="no"
  if ! command -v systemctl >/dev/null 2>&1; then
    D_TIMESYNC_SERVICE="unknown"; return 0
  fi
  for unit in systemd-timesyncd chrony chronyd ntpd ntp; do
    state=$(ro systemctl is-active "$unit" | head -n1 | tr -d ' \r')
    case "$state" in
      active)
        case "$unit" in
          chronyd) D_TIMESYNC_SERVICE="chrony" ;;
          ntp) D_TIMESYNC_SERVICE="ntpd" ;;
          *) D_TIMESYNC_SERVICE="$unit" ;;
        esac
        return 0
        ;;
      inactive|failed|activating|deactivating|reloading) known="yes" ;;
    esac
  done
  if [ "$known" = "yes" ]; then
    D_TIMESYNC_SERVICE="none"
  else
    D_TIMESYNC_SERVICE="unknown"
  fi
}

# 运行中的非系统服务：只认明确的业务服务名，拿不准不算（避免新机误报）
detect_non_system_service() {
  local out
  _detect_non_system_service="no"
  command -v systemctl >/dev/null 2>&1 || return 0
  out=$(ro systemctl list-units --type=service --state=running --no-legend --plain)
  [ -n "$out" ] || return 0
  if printf '%s\n' "$out" | awk '{print $1}' | grep -Eq \
    '^(xray|sing-box|v2ray|hysteria|trojan|caddy|apache2|httpd|mysql|mariadb|postgresql|redis|mongod|openvpn|wg-quick|frps|frpc|tailscaled|zerotier-one|cloudflared|qbittorrent|transmission|plexmediaserver|jellyfin|emby|gitea|gitlab|jenkins)([@.-]|$)'; then
    _detect_non_system_service="yes"
  fi
}

# 配置来源：只有搭子自己的状态记录能证明是搭子配的，其余 unknown
detect_config_source() {
  D_CONFIG_SOURCE="unknown"
  if declare -F state_has_records >/dev/null 2>&1; then
    if state_has_records; then D_CONFIG_SOURCE="vpsdazi"; fi
    return 0
  fi
  # state.sh 还没 source 时按同一约定直接看状态目录
  # （与 state.sh 契约保持一致：环境变量 > root 的 /var/lib > XDG/家目录）
  local dir
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
    dir="$VPSDAZI_STATE_DIR"
  elif [ "$D_IS_ROOT" = "yes" ]; then
    dir="/var/lib/vpsdazi"
  elif [ -n "${XDG_STATE_HOME:-}" ]; then
    dir="$XDG_STATE_HOME/vpsdazi"
  else
    dir="${HOME:-/nonexistent}/.local/state/vpsdazi"
  fi
  if [ -s "$dir/history.log" ] || [ -s "$dir/managed.tsv" ]; then
    D_CONFIG_SOURCE="vpsdazi"
  fi
}

# 支持等级：Debian/Ubuntu 全版本可用（li 定）；衍生发行版 ID_LIKE
# 含 debian/ubuntu 放行但标注未实测；太老版本包名差异靠依赖失败如实
# 报错，不预拒。实测：Debian13 instabox 真机、Debian12/13+Ubuntu
# 22.04/24.04 容器；其余版本未实测不宣称已验证。
detect_support_level() {
  case "$D_OS_ID" in
    debian|ubuntu) echo "supported" ;;
    *)
      case " ${D_OS_ID_LIKE:-} " in
        *" debian "*|*" ubuntu "*) echo "supported-derivative" ;;
        *) echo "unknown-os" ;;
      esac ;;
  esac
}

# ---------- 云厂商识别与安全组指引（5.2.0）----------
# 只读本机 DMI 与 cloud-init 本地元数据文件，不联网、不查元数据服务
# （169.254.169.254 在非云机器上可能等到超时，拖首页且无必要）。
# 证据不足一律 unknown，绝不凭主机名/网段猜厂商。
# D_CLOUD_PROVIDER 取值：aws/aws-lightsail/aliyun/tencent/oracle/gcp/
# azure/digitalocean/vultr/hetzner/unknown。
# Lightsail 与 EC2 的 DMI 相同（都是 Amazon EC2），只有本地元数据
# 明确写 lightsail 时才报 aws-lightsail；只认出 Amazon 时报 aws，
# 网页 SSH 风险文案对 aws 也会提醒先核对是不是 Lightsail。
detect_cloud_provider() {
  D_CLOUD_PROVIDER="unknown"
  local _txt="" _f _v
  for _f in /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name \
            /sys/class/dmi/id/bios_vendor /sys/class/dmi/id/board_vendor \
            /sys/class/dmi/id/chassis_asset_tag /sys/hypervisor/uuid; do
    _v=$(head -n1 "$(detect_sys_path "$_f")" 2>/dev/null | tr -d '\r')
    [ -n "$_v" ] && _txt="$_txt $_v"
  done
  # cloud-init 本地元数据：datasource 名称是厂商特征（如 Ec2/AliYun/
  # OracleCloud/GCE/Azure）。只读本地文件，不请求元数据服务。
  for _f in /run/cloud-init/cloud.cfg /etc/cloud/cloud.cfg \
            /var/lib/cloud/data/status.json /run/cloud-init/result.json; do
    _v=$(head -c 4096 "$(detect_sys_path "$_f")" 2>/dev/null | tr -d '\r')
    [ -n "$_v" ] && _txt="$_txt $_v"
  done
  local _low
  _low=$(printf '%s' "$_txt" | tr '[:upper:]' '[:lower:]')
  case "$_low" in
    *lightsail*) D_CLOUD_PROVIDER="aws-lightsail" ;;
    *"alibaba cloud"*|*aliyun*) D_CLOUD_PROVIDER="aliyun" ;;
    *tencent*) D_CLOUD_PROVIDER="tencent" ;;
    *oracle*) D_CLOUD_PROVIDER="oracle" ;;
    *"google compute engine"*|*datasourcegce*) D_CLOUD_PROVIDER="gcp" ;;
    *"amazon ec2"*|*datasourceec2*) D_CLOUD_PROVIDER="aws" ;;
    *datasourceazure*|*"microsoft corporation"*"virtual machine"*) D_CLOUD_PROVIDER="azure" ;;
    *digitalocean*) D_CLOUD_PROVIDER="digitalocean" ;;
    *vultr*) D_CLOUD_PROVIDER="vultr" ;;
    *hetzner*) D_CLOUD_PROVIDER="hetzner" ;;
    *) D_CLOUD_PROVIDER="unknown" ;;
  esac
  printf '%s\n' "$D_CLOUD_PROVIDER"
}

detect_cloud_provider_zh() { # [provider]，缺省读 D_CLOUD_PROVIDER
  case "${1:-${D_CLOUD_PROVIDER:-unknown}}" in
    aws) echo "AWS" ;;
    aws-lightsail) echo "AWS Lightsail" ;;
    aliyun) echo "阿里云" ;;
    tencent) echo "腾讯云" ;;
    oracle) echo "甲骨文云（Oracle Cloud）" ;;
    gcp) echo "Google Cloud" ;;
    azure) echo "微软 Azure" ;;
    digitalocean) echo "DigitalOcean" ;;
    vultr) echo "Vultr" ;;
    hetzner) echo "Hetzner" ;;
    *) echo "无法确认是哪家云（也可能不是云服务器）" ;;
  esac
}

# 安全组放行指引：供 exec 在改 SSH 端口/开防火墙前原样打印。
# 用法：detect_cloud_security_group_guide [provider] [端口]
# 文案三件事齐：去哪点、先做什么、看到什么算成功、回来按什么。
detect_cloud_security_group_guide() {
  local _p="${1:-${D_CLOUD_PROVIDER:-unknown}}" _port="${2:-新端口}"
  case "$_p" in
    aws)
      echo "去 AWS 控制台：EC2 → 实例 → 选中这台 → 安全 → 安全组 → 入站规则 → 编辑入站规则，添加一条「自定义 TCP、端口 $_port、来源 0.0.0.0/0」并保存。保存后规则列表里能看到 TCP $_port 就算放行成功，回到这里按提示输入 y 继续。"
      echo "若不在 EC2 列表里、是 Lightsail，去 Lightsail 控制台 Networking → IPv4 防火墙同样添加 TCP $_port。"
      ;;
    aws-lightsail)
      echo "去 Lightsail 控制台：实例 → 选中这台 → Networking（联网）→ IPv4 防火墙 → 添加规则，选 Custom、协议 TCP、端口 $_port，保存。规则列表里能看到 TCP $_port 就算放行成功，回到这里按提示输入 y 继续。"
      ;;
    aliyun)
      echo "去阿里云控制台：云服务器 ECS → 实例 → 选中这台 → 安全组 → 配置规则 → 入方向 → 手动添加，协议 TCP、目的端口 $_port、授权对象 0.0.0.0/0，保存。入方向列表里能看到 TCP $_port 就算放行成功，回到这里按提示输入 y 继续。"
      ;;
    tencent)
      echo "去腾讯云控制台：云服务器 → 实例 → 选中这台 → 安全组 → 入站规则 → 添加规则，类型自定义、协议端口 TCP:$_port、来源 0.0.0.0/0，保存。入站规则列表里能看到 TCP:$_port 就算放行成功，回到这里按提示输入 y 继续。"
      ;;
    oracle)
      echo "去甲骨文云控制台：Compute → Instances → 选中这台 → Attached VNICs → 子网 → Security Lists（或 NSG）→ Add Ingress Rules，Source CIDR 0.0.0.0/0、协议 TCP、Destination Port $_port，保存。入站规则列表里能看到 TCP $_port 就算放行成功，回到这里按提示输入 y 继续。甲骨文机器内常还有一层 iptables，搭子会一并核对。"
      ;;
    gcp)
      echo "去 Google Cloud 控制台：VPC 网络 → 防火墙 → 创建防火墙规则，方向入站、目标选这台实例的网络标记（或全部实例）、协议和端口填 tcp:$_port、来源 0.0.0.0/0，保存。防火墙列表里能看到 tcp:$_port 且已启用就算放行成功，回到这里按提示输入 y 继续。"
      ;;
    azure)
      echo "去 Azure 门户：虚拟机 → 选中这台 → 网络 → 入站端口规则 → 添加，目标端口 $_port、协议 TCP、操作允许，保存。入站规则列表里能看到 $_port 允许就算放行成功，回到这里按提示输入 y 继续。"
      ;;
    digitalocean)
      echo "去 DigitalOcean 控制台：Networking → Firewalls → 选中套在这台机器上的防火墙 → 入站规则添加 Custom、TCP、端口 $_port，保存；如果这台没套任何防火墙，云端这一层不拦，确认后回到这里按提示输入 y 继续。"
      ;;
    vultr)
      echo "去 Vultr 控制台：Products → 选中这台 → Settings → Firewall，选中它用的防火墙组添加入站规则 TCP $_port 并保存；如果没套防火墙组，云端这一层不拦，确认后回到这里按提示输入 y 继续。"
      ;;
    hetzner)
      echo "去 Hetzner Cloud 控制台：选中这台服务器 → Firewalls → 选中套用的防火墙添加入站规则 TCP $_port 并保存；如果没套防火墙，云端这一层不拦，确认后回到这里按提示输入 y 继续。"
      ;;
    *)
      echo "没认出是哪家云。先确认这台是不是云服务器：是的话，去买它的那个网站控制台，找到这台实例的「安全组」或「防火墙」，添加入站规则 TCP $_port 并保存，列表里能看到该端口算成功，回到这里按提示输入 y 继续；不是云服务器（家里/机房的机器）就没有这一层，直接按提示输入 y。"
      ;;
  esac
}

# 网页 SSH 风险文案：云后台的网页终端通常固定连 22 端口。
# 用法：detect_cloud_web_ssh_warning [provider] [新端口]
# Lightsail 明确依赖 22，强提醒；AWS/unknown 提醒先核对；
# 其他厂商网页终端多走串口/救援，不依赖 SSH 端口，不打印（返回 1）。
detect_cloud_web_ssh_warning() {
  local _p="${1:-${D_CLOUD_PROVIDER:-unknown}}" _port="${2:-新端口}"
  case "$_p" in
    aws-lightsail)
      echo "注意：Lightsail 控制台的网页 SSH 固定连 22 端口。改到 $_port 并关掉 22 后，网页 SSH 就连不上了，只能用你自己电脑的终端连 $_port。先确认自己终端能连新端口，再关 22；万一进不去，只能靠控制台的救援/快照恢复，所以这一步不要跳过验证。"
      ;;
    aws|unknown)
      echo "提醒：有些云后台的网页 SSH（尤其 Lightsail）固定连 22 端口，改端口并关掉 22 后网页 SSH 会失效。平时靠网页 SSH 登录的话，先在自己电脑装好终端、确认能连新端口，再继续。"
      ;;
    *) return 1 ;;
  esac
}

# ---------- SSH 最终生效配置核查（5.2.0）----------
# 以 sshd -T 的有效值为准（它已合并主配置、Include 的 drop-in 与
# 默认值），不逐个文件猜。Match 块在无连接上下文时评估不了：
# 有 Match 改认证项且没给 user/addr 时，认证项一律 unknown；
# 给了上下文就用 sshd -T -C 按该连接评估，值可信。
# 用法：detect_ssh_effective [user] [addr] [host]
# 输出 key=value 行并同步写 D_SSH_EFF_*；sshd -T 拿不到时全
# unknown 且返回 1。socket 模式单独报（监听端口由 socket 决定，
# sshd -T 的 Port 在 socket 模式下不作监听依据）。
detect_ssh_socket_state() { # yes/no/unknown（只判模式，不取 Listen）
  command -v systemctl >/dev/null 2>&1 || { echo unknown; return 0; }
  local _unit _state _known=no _svc_enabled=no _sock_enabled
  for _unit in ssh.service sshd.service; do
    [ "$(ro systemctl is-enabled "$_unit" | head -n1 | tr -d ' \r')" = "enabled" ] && _svc_enabled=yes
  done
  for _unit in ssh.socket sshd.socket; do
    _state=$(ro systemctl is-active "$_unit" | head -n1 | tr -d ' \r')
    _sock_enabled=no
    [ "$(ro systemctl is-enabled "$_unit" | head -n1 | tr -d ' \r')" = "enabled" ] && _sock_enabled=yes
    case "$_state" in
      active) echo yes; return 0 ;;
      inactive|failed|activating|deactivating|reloading)
        _known=yes
        if [ "$_sock_enabled" = yes ] && [ "$_svc_enabled" != yes ]; then echo yes; return 0; fi
        ;;
    esac
  done
  if [ "$_known" = yes ]; then echo no; else echo unknown; fi
}

detect_ssh_effective() {
  local _user="${1:-}" _addr="${2:-}" _host="${3:-}"
  D_SSH_EFF_PASSWORD="unknown"; D_SSH_EFF_KBD="unknown"
  D_SSH_EFF_PUBKEY="unknown"; D_SSH_EFF_PERMIT_ROOT="unknown"
  D_SSH_EFF_PORTS="unknown"; D_SSH_EFF_PASSWORD_LOGIN="unknown"
  D_SSH_EFF_MATCH="unknown"; D_SSH_EFF_INCLUDE="unknown"
  D_SSH_EFF_SOCKET="unknown"; D_SSH_EFF_CONTEXT="none"
  detect_ssh_match_scan
  D_SSH_EFF_MATCH="$D_SSH_MATCH"
  D_SSH_EFF_INCLUDE="${D_SSH_INCLUDE_STATE:-unknown}"
  D_SSH_EFF_SOCKET=$(detect_ssh_socket_state)
  local _out="" _rc=1
  if command -v sshd >/dev/null 2>&1; then
    if [ -n "$_user" ] && [ -n "$_addr" ]; then
      D_SSH_EFF_CONTEXT="user=$_user,addr=$_addr${_host:+,host=$_host}"
      _out=$(ro sshd -T -C "$D_SSH_EFF_CONTEXT"); [ -n "$_out" ] && _rc=0
    else
      _out=$(ro sshd -T); [ -n "$_out" ] && _rc=0
    fi
  fi
  if [ "$_rc" -eq 0 ]; then
    local _v _kbd
    _v=$(printf '%s\n' "$_out" | awk '$1=="passwordauthentication"{print $2}' | head -n1)
    case "$_v" in yes|no) D_SSH_EFF_PASSWORD="$_v" ;; esac
    _kbd=$(printf '%s\n' "$_out" | awk '$1=="kbdinteractiveauthentication"||$1=="challengeresponseauthentication"{print $2}')
    if printf '%s\n' "$_kbd" | grep -qx yes; then D_SSH_EFF_KBD=yes
    elif [ -n "$_kbd" ] && ! printf '%s\n' "$_kbd" | grep -qvx no; then D_SSH_EFF_KBD=no; fi
    _v=$(printf '%s\n' "$_out" | awk '$1=="pubkeyauthentication"{print $2}' | head -n1)
    case "$_v" in yes|no) D_SSH_EFF_PUBKEY="$_v" ;; esac
    _v=$(printf '%s\n' "$_out" | awk '$1=="permitrootlogin"{print $2}' | head -n1)
    case "$_v" in yes|no|prohibit-password|forced-commands-only) D_SSH_EFF_PERMIT_ROOT="$_v" ;; esac
    _v=$(printf '%s\n' "$_out" | awk '$1=="port"{print $2}' | detect_ports_normalize)
    [ -n "$_v" ] && D_SSH_EFF_PORTS="$_v"
    # Match 改认证项、或外部 Include 未扫到（match=unknown 且
    # include=outside，可能藏 Match 改认证项）且无上下文：
    # 全局值代表不了所有连接，标 unknown，不假报已确认。
    if { [ "$D_SSH_EFF_MATCH" = yes ] || { [ "$D_SSH_EFF_MATCH" = unknown ] && [ "$D_SSH_EFF_INCLUDE" = outside ]; }; } \
       && [ "$D_SSH_EFF_CONTEXT" = none ]; then
      D_SSH_EFF_PASSWORD="unknown"; D_SSH_EFF_KBD="unknown"
      D_SSH_EFF_PUBKEY="unknown"; D_SSH_EFF_PERMIT_ROOT="unknown"
    fi
    if [ "$D_SSH_EFF_PASSWORD" = yes ] || [ "$D_SSH_EFF_KBD" = yes ]; then
      D_SSH_EFF_PASSWORD_LOGIN=yes
    elif [ "$D_SSH_EFF_PASSWORD" = no ] && [ "$D_SSH_EFF_KBD" = no ]; then
      D_SSH_EFF_PASSWORD_LOGIN=no
    fi
  fi
  printf 'password=%s\nkbd=%s\npubkey=%s\npermit_root=%s\npassword_login=%s\nports=%s\nmatch=%s\ninclude=%s\nsocket=%s\ncontext=%s\n' \
    "$D_SSH_EFF_PASSWORD" "$D_SSH_EFF_KBD" "$D_SSH_EFF_PUBKEY" \
    "$D_SSH_EFF_PERMIT_ROOT" "$D_SSH_EFF_PASSWORD_LOGIN" "$D_SSH_EFF_PORTS" \
    "$D_SSH_EFF_MATCH" "$D_SSH_EFF_INCLUDE" "$D_SSH_EFF_SOCKET" "$D_SSH_EFF_CONTEXT"
  return "$_rc"
}

# ---------- 术语一句话解释（5.2.0，纯文本供各处共用）----------
# 只解释不刷屏：是否显示、只显示一次由调用方（toolbox 的
# tool_term_explain_once）控制。未知术语返回 1 不打印。
detect_term_explain() { # <ufw|fail2ban|bbr|swap|security-group|ssh|port|key|sudo|nat|ipv6|journal>
  case "${1:-}" in
    ufw) echo "UFW 是机器里的防火墙：决定哪些端口能从外面连进来，云安全组是它外面再加的一层。" ;;
    fail2ban) echo "Fail2ban 是防爆破的：有人反复试错密码，它就封禁该 IP 访问本机全部端口一段时间。" ;;
    bbr) echo "BBR 是网络加速算法：让长距离连接跑得更稳更快，开着一般不用管。" ;;
    swap) echo "Swap 是硬盘上划出的一块应急内存：内存不够时先顶一下，避免程序被直接杀掉。" ;;
    security-group) echo "安全组是云厂商在机器外面加的防火墙：在云控制台里放行端口，机器里面改不了这一层。" ;;
    ssh) echo "SSH 是远程登录这台机器的方式：你现在敲命令的这个窗口就是 SSH 连进来的。" ;;
    port) echo "端口是机器对外开的门牌号：每个服务占一个，防火墙放行哪个门，外面才能连哪个。" ;;
    key) echo "密钥登录是用一对文件代替密码登录：私钥放你自己电脑上，千万不要发给别人。" ;;
    sudo) echo "sudo -i 是切到管理员（root）身份：改系统设置需要管理员，普通身份改不了。" ;;
    nat) echo "NAT 是地址转发规则：把进来的连接转到别的端口或机器，改防火墙前要先认清它。" ;;
    ipv6) echo "IPv6 是新版网络地址：和 IPv4 并行存在，防火墙规则要两边都核对才不漏。" ;;
    journal) echo "系统日志是机器的记事本：出了问题先看它；给它设上限是防日志撑满硬盘。" ;;
    *) return 1 ;;
  esac
}
