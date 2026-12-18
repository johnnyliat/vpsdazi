# shellcheck shell=bash
# shellcheck disable=SC2015 # A&&B||C 兜底语义即 A 或 B 失败同走 C，逐处已核
# VPS 日常运维命令集：中文菜单调用系统原生命令做日常管理。
# 与脚本合集的区别：这里不下载、不运行第三方脚本，不自动装软件；
# 只用 Bash、/proc、/sys、coreutils、iproute2、systemd、APT/dpkg。
# 权限：首页全局 root 门禁不变（bin/menu_main 把关），本模块全部功能
# 在 root 会话内使用；修改操作另须交互终端+明确确认+系统修改锁，
# 执行后重新读取真实状态验证，不只看退出码。拿不准写「无法确认」。

# ---------- 基础助手 ----------
vpscmd_have() { command -v "$1" >/dev/null 2>&1; }

# 系统文件路径：测试模式走 SYSROOT 映射（复用 detect 的映射），生产原样。
vpscmd_sys_path() {
  if declare -F detect_sys_path >/dev/null 2>&1; then
    detect_sys_path "$1"
  else
    printf '%s\n' "$1"
  fi
}

vpscmd_is_tty() {
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ "${VPSDAZI_TEST_ASSUME_TTY:-}" = "1" ]; then
    return 0
  fi
  [ -t 0 ] && [ -t 1 ]
}

# 五分结果：成功/失败/部分成功/无法确认/未执行，文案与真实状态一致。
vpscmd_result() { # <ok|fail|partial|unknown|skipped> <说明>
  case "$1" in
    ok) ui_success "操作成功：$2" ;;
    fail) ui_error "操作失败：$2" ;;
    partial) ui_notice "部分成功：$2" ;;
    unknown) ui_notice "结果无法确认：$2" ;;
    skipped) ui_notice "未执行：$2" ;;
  esac
}

# 服务/UFW 状态值转中文展示（内部判定仍用英文原值）
vpscmd_zh_state() {
  case "${1:-unknown}" in
    active) echo "运行中" ;;
    inactive) echo "未运行" ;;
    failed) echo "启动失败" ;;
    activating) echo "启动中" ;;
    deactivating) echo "停止中" ;;
    reloading) echo "重载中" ;;
    not-found) echo "不存在" ;;
    absent) echo "未安装" ;;
    *) echo "无法确认" ;;
  esac
}

vpscmd_number() { # 菜单数字解析：只接受 1-3 位纯数字，01 与 1 等价
  [[ "$1" =~ ^[0-9]{1,3}$ ]] || return 1
  printf '%s\n' "$((10#$1))"
}

# 读一行输入到指定变量；EOF/Ctrl+C 返回 1（取消本次操作，不退出程序）。
vpscmd_read() { # <提示> <变量名>
  local _v
  ui_prompt "$1"
  IFS= read -r _v || return 1
  printf -v "$2" '%s' "$_v"
}

# 普通确认：必须明确输入 y/yes；非交互终端一律不执行修改。
vpscmd_confirm() { # <提示>
  local ans
  if ! vpscmd_is_tty; then
    ui_notice "没有交互终端，修改操作不执行。请在终端里手动运行 vpsdazi。"
    return 1
  fi
  while true; do
    ui_wrap_text "$1" 2
    ui_prompt "  [输入 y 才执行，回车=取消] "
    IFS= read -r ans || return 1
    case "$ans" in
      y|Y|yes|YES) return 0 ;;
      ''|n|N|no|NO) ui_notice "已取消，没有做任何修改。"; return 1 ;;
      *) ui_notice "没看懂「$ans」：输入 y 执行，回车取消。打错字不会当成同意，也不会直接取消。" ;;
    esac
  done
}

# 修改前置检查：root + 交互终端。测试模式下 root 检查放行（假命令隔离，
# 真实系统不会被改）；生产安装版已剥离测试模式变量，无法绕过。
vpscmd_require_mutation() {
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$EUID" -ne 0 ]; then
    echo "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i" >&2
    return 1
  fi
  if ! vpscmd_is_tty; then
    ui_notice "没有交互终端，修改操作不执行。请在终端里手动运行 vpsdazi。"
    return 1
  fi
  return 0
}


# ---------- 防误操作保护分级（横扫全部修改操作）----------
# 依据：停掉这些服务会断远程登录/断网/断 DNS/失去防护，属成熟运维
# 通行认定的关键服务。分级：stop 红色警告+二次确认；restart 一次
# 警告确认（ssh/networking 重启同样二次确认，断连风险接近停止）。
# 名单逐个理由：ssh/sshd 远程登录入口；networking/systemd-networkd/
# NetworkManager 网络本身；systemd-resolved DNS 解析；ufw 防火墙；
# fail2ban 防爆破；cron 定时任务；dbus 系统总线（多数服务依赖）；
# systemd-journald 日志；systemd-logind 登录会话；docker/containerd
# 容器业务；x-ui 用户面板业务。
vpscmd_critical_service() { # 输出后果说明，非关键返回 1
  case "$1" in
    ssh.service|sshd.service|ssh.socket|sshd.socket)
      echo "这是远程登录入口，停掉后新 SSH 连接进不来，可能把自己关在门外" ;;
    networking.service|systemd-networkd.service|NetworkManager.service)
      echo "这是网络服务，停掉后机器可能断网失联" ;;
    systemd-resolved.service)
      echo "这是 DNS 解析服务，停掉后域名解析可能失效" ;;
    ufw.service)
      echo "这是防火墙服务，停掉后入站防护失效" ;;
    fail2ban.service)
      echo "这是防爆破守护，停掉后 SSH 失去自动封禁保护" ;;
    cron.service)
      echo "这是定时任务服务，停掉后所有计划任务不再执行" ;;
    dbus.service)
      echo "这是系统消息总线，停掉后多数系统服务会异常" ;;
    systemd-journald.service)
      echo "这是日志服务，停掉后系统日志停止记录" ;;
    systemd-logind.service)
      echo "这是登录会话管理，停掉后登录会话可能异常" ;;
    docker.service|containerd.service)
      echo "这是容器运行时，停掉后所有容器业务会中断" ;;
    x-ui.service)
      echo "这是 3x-ui 面板服务，停掉后节点面板和代理可能中断" ;;
    nftables.service|firewalld.service)
      echo "这是防火墙服务，停掉后入站防护失效或规则被清空" ;;
    wg-quick@*.service|tailscaled.service|openvpn*.service)
      echo "这是 VPN/组网服务，停掉后隧道和远程访问会中断" ;;
    *) return 1 ;;
  esac
}

# 红色警告（走 ui.sh 危险红语义色三档降级，但不是报错；无缩进）
vpscmd_warn_red() {
  ui_paint '1;31' "警告：$1" 0
}

# ---------- 输入验证 ----------
vpscmd_valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] || return 1
  local p=$((10#$1))
  [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

# 服务名：字母数字与 @ . _ -，不以 - 开头（防参数注入）；自动补 .service
vpscmd_valid_service() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9@._-]*$ ]]
}
vpscmd_service_unit() {
  case "$1" in
    *.service|*.socket|*.timer|*.target|*.mount) printf '%s\n' "$1" ;;
    *) printf '%s.service\n' "$1" ;;
  esac
}

vpscmd_valid_hostname() { # 域名或主机名（不含下划线/空格/斜杠）
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]] \
    && [ "${#1}" -le 253 ]
}

vpscmd_valid_ipv4() {
  local IFS=. a b c d extra
  read -r a b c d extra <<< "$1"
  [ -z "${extra:-}" ] || return 1
  local o
  for o in "$a" "$b" "$c" "$d"; do
    [[ "$o" =~ ^[0-9]{1,3}$ ]] || return 1
    [ "$((10#$o))" -le 255 ] || return 1
  done
  return 0
}

vpscmd_valid_ipv6() {
  # 结构校验：至多一个 ::，每组 1-4 位十六进制，无 :: 时须 8 组
  case "$1" in *[!0-9A-Fa-f:]*) return 1 ;; esac
  case "$1" in *:::*) return 1 ;; esac
  local addr="$1" groups=0 part
  case "$addr" in
    *::*::* ) return 1 ;;
  esac
  local old_ifs="${IFS-$' \t\n'}"; IFS=:
  # shellcheck disable=SC2086 # 按冒号拆组校验
  set -- $addr
  IFS="$old_ifs"
  for part in "$@"; do
    [ -z "$part" ] && continue
    case "$part" in *[!0-9A-Fa-f]*) return 1 ;; esac
    [ "${#part}" -gt 4 ] && return 1
    groups=$((groups+1))
  done
  case "$addr" in
    *::*) [ "$groups" -le 7 ] ;;
    *) [ "$groups" -eq 8 ] ;;
  esac
}

vpscmd_valid_host() { # IP 或域名
  vpscmd_valid_ipv4 "$1" || vpscmd_valid_ipv6 "$1" || vpscmd_valid_hostname "$1"
}

vpscmd_valid_url() {
  case "$1" in
    http://*|https://*) ;;
    *) return 1 ;;
  esac
  case "$1" in *[[:space:]]*|*\"*|*\'*|*\`*|*\$*|*\;*|*\|*) return 1 ;; esac
  local rest="${1#*://}"
  local hostport="${rest%%/*}"
  local host="${hostport%%:*}"
  [ -n "$host" ] || return 1
  vpscmd_valid_host "$host"
}

vpscmd_valid_package() { # Debian 包名：小写字母数字 + . + -，至少 2 字符
  # 尾随 + / - / . 一律拒绝：apt 会把 pkg- 当卸载、pkg+ 当安装标记，
  # 安装菜单里绝不能靠尾随符号偷卸载（g++ 这类真包名也请手动装并核对预览）。
  [[ "$1" =~ ^[a-z0-9][a-z0-9.+-]*[a-z0-9]$ ]]
}

# IANA 时区：格式粗筛 + zoneinfo 文件真实存在（tzdata 缺失则不可用，不自动装）
vpscmd_valid_timezone() {
  case "$1" in ''|/*|*..*|*[[:space:]]*) return 1 ;; esac
  [[ "$1" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] || return 1
  [ -f "$(vpscmd_sys_path "/usr/share/zoneinfo/$1")" ]
}

# ---------- systemd 基础 ----------
vpscmd_systemd_ok() {
  vpscmd_have systemctl || return 1
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then return 0; fi
  [ -d /run/systemd/system ]
}

vpscmd_service_state() { # 输出 active/inactive/failed/unknown/not-found
  local unit="$1" load state
  load=$(systemctl show -p LoadState --value "$unit" 2>/dev/null) || load=""
  if [ "$load" = "not-found" ]; then echo "not-found"; return 0; fi
  state=$(systemctl is-active "$unit" 2>/dev/null | head -n1)
  case "$state" in
    active|inactive|failed|activating|deactivating|reloading) echo "$state" ;;
    *) echo "unknown" ;;
  esac
}

# 让用户选服务：直接输入名字；回车先看实际服务列表再输一次（只问一次名字）。
# 结果写入全局 VPSCMD_SERVICE（完整 unit 名）；取消/非法返回 1。
VPSCMD_SERVICE=""
vpscmd_pick_service() {
  VPSCMD_SERVICE=""
  if ! vpscmd_systemd_ok; then
    ui_notice "systemd 不可用（systemctl 缺失或系统未以 systemd 启动），服务管理功能不可用。"
    return 1
  fi
  local name
  vpscmd_read "服务名（例如 ssh、nginx；不知道就直接回车看列表）： " name || return 1
  if [ -z "$name" ]; then
    echo "正在运行的服务："
    systemctl list-units --type=service --state=running --no-legend --no-pager 2>/dev/null \
      | awk '{print "  " $1}' | head -n 40
    vpscmd_read "服务名： " name || return 1
  fi
  if [ -z "$name" ] || ! vpscmd_valid_service "$name"; then
    ui_notice "服务名不合法（只能是字母、数字和 @ . _ -），没有执行。"
    return 1
  fi
  VPSCMD_SERVICE=$(vpscmd_service_unit "$name")
  return 0
}

# ---------- 01 服务管理 ----------
vpscmd_svc_list_running() {
  vpscmd_systemd_ok || { ui_notice "systemd 不可用，无法查看服务。"; return 0; }
  ui_section "正在运行的服务"
  local out
  out=$(systemctl list-units --type=service --state=running --no-pager 2>/dev/null)
  if [ -n "$out" ]; then printf '%s\n' "$out"; else ui_notice "无法获取服务列表（systemctl 无输出），不能当成没有服务在运行。"; fi
}

vpscmd_svc_status() {
  vpscmd_pick_service || return 0
  local state
  state=$(vpscmd_service_state "$VPSCMD_SERVICE")
  if [ "$state" = "not-found" ]; then
    ui_notice "服务 $VPSCMD_SERVICE 不存在（systemd 里找不到这个 unit）。"
    return 0
  fi
  systemctl status "$VPSCMD_SERVICE" --no-pager 2>/dev/null | head -n 25
  echo "当前状态：$(vpscmd_zh_state "$state")"
}

# 安全网待恢复只读阻断（入口类改动前）：exec 在场用统一 gate
# block 版；不在场等价扫描状态文件。只列明细+指引，不取消不清理。
# 返回 0 无待恢复可继续，1 有待恢复阻断。
vpscmd_safety_gate_block() {
  if declare -F _exec_safety_net_gate >/dev/null 2>&1; then
    _exec_safety_net_gate block
    return $?
  fi
  declare -F state_dir >/dev/null 2>&1 || return 0
  local _f _unit _pending=""
  for _f in "$(state_dir)"/ssh-restore-*.state "$(state_dir)/ufw-disable.state" "$(state_dir)/ufw-ipv6-guard.state"; do
    [ -f "$_f" ] || [ -L "$_f" ] || continue
    _unit=$(sed -n 's/^unit=//p' "$_f" 2>/dev/null | head -n1)
    _pending="${_pending:+$_pending、}${_unit:-未知定时器}（$_f）"
  done
  [ -n "$_pending" ] || return 0
  ui_notice "安全网待恢复（$_pending）：现在叠加新改动可能被它一起还原，或与待恢复状态打架。本次不叠加修改。先等自动恢复完成，或确认新连接能登录后到 history 选 7 由程序核对新连接再取消；状态可敲 vpsdazi doctor 查看。不要关当前窗口，也不要单独停止 timer。"
  return 1
}
# 安全网是否有待恢复（只查存在不阻断）：自救动作（启动入口
# 服务、开放防火墙端口）放行时用来明说风险，不静默叠加。
vpscmd_safety_pending_exists() {
  declare -F state_dir >/dev/null 2>&1 || return 1
  local _f
  for _f in "$(state_dir)"/ssh-restore-*.state "$(state_dir)/ufw-disable.state" "$(state_dir)/ufw-ipv6-guard.state"; do
    [ -f "$_f" ] || [ -L "$_f" ] && return 0
  done
  return 1
}
vpscmd_svc_action() { # <start|stop|restart>
  local action="$1" verb state_before state_after
  case "$action" in
    start) verb="启动" ;; stop) verb="停止" ;; restart) verb="重启" ;;
  esac
  vpscmd_pick_service || return 0
  # 动作只允许普通服务与 ssh socket：target/mount/timer 等启动停止
  # 可能关机或连带停掉整组服务（poweroff.target/multi-user.target）
  case "$VPSCMD_SERVICE" in
    *.service|ssh.socket|sshd.socket) ;;
    *)
      vpscmd_result skipped "拒绝操作 $VPSCMD_SERVICE：启停只支持普通 .service 服务，target/mount/timer 等单元可能关机或连带影响整组服务，本功能不操作。查看状态可以用「查看指定服务状态」。"
      return 0 ;;
  esac
  state_before=$(vpscmd_service_state "$VPSCMD_SERVICE")
  if [ "$state_before" = "not-found" ]; then
    vpscmd_result skipped "服务 $VPSCMD_SERVICE 不存在，没有执行。"
    return 0
  fi
  echo "服务 $VPSCMD_SERVICE 当前状态：$(vpscmd_zh_state "$state_before")"
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  local crit=""
  crit=$(vpscmd_critical_service "$VPSCMD_SERVICE") || crit=""
  if [ -n "$crit" ] && [ "$action" != "start" ]; then
    vpscmd_warn_red "$VPSCMD_SERVICE 是关键服务：$crit。"
    vpscmd_confirm "确认${verb}关键服务 $VPSCMD_SERVICE 吗？" \
      || { vpscmd_result skipped "用户取消。"; return 0; }
    # stop 一律二次确认；restart 仅 ssh/网络类二次确认
    if [ "$action" = "stop" ] || case "$VPSCMD_SERVICE" in ssh*|networking*|systemd-networkd*|NetworkManager*) true;; *) false;; esac; then
      vpscmd_confirm "再次确认：真的要${verb} $VPSCMD_SERVICE 吗？后果见上。" \
        || { vpscmd_result skipped "用户取消。"; return 0; }
    fi
  else
    vpscmd_confirm "确认${verb}服务 $VPSCMD_SERVICE 吗？正在使用它的连接可能中断。" \
      || { vpscmd_result skipped "用户取消。"; return 0; }
  fi
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  # 入口类服务（SSH/UFW/Fail2ban/网络）安全网待恢复时阻断叠加；
  # 普通业务服务不受影响。启动是自救动作放行（服务停了先拉起
  # 才能登录/恢复，启动不拆安全网）；停止/重启仍阻断。
  case "$VPSCMD_SERVICE" in
    ssh.service|sshd.service|ssh.socket|sshd.socket|ufw.service|fail2ban.service|networking.service|systemd-networkd.service|NetworkManager.service|systemd-resolved.service)
      if [ "$action" = "start" ]; then
        if vpscmd_safety_pending_exists; then
          ui_notice "安全网待恢复：启动 $VPSCMD_SERVICE 按自救放行，安全网到点仍可能自动还原，不要关当前窗口，启动后尽快新开终端验证登录。"
        fi
      elif ! vpscmd_safety_gate_block; then
        state_mutation_unlock
        vpscmd_result skipped "安全网待恢复，未${verb} $VPSCMD_SERVICE。"
        return 0
      fi ;;
  esac
  # 锁内复查：状态可能在确认期间被别人改掉
  state_before=$(vpscmd_service_state "$VPSCMD_SERVICE")
  local rc=0
  systemctl "$action" "$VPSCMD_SERVICE" 2>/dev/null </dev/null || rc=$?
  state_after=$(vpscmd_service_state "$VPSCMD_SERVICE")
  local tries=0
  while case "$state_after" in activating|deactivating|reloading) true;; *) false;; esac && [ "$tries" -lt 5 ]; do
    sleep 1; tries=$((tries+1))
    state_after=$(vpscmd_service_state "$VPSCMD_SERVICE")
  done
  state_mutation_unlock
  case "$action" in
    start|restart)
      if [ "$state_after" = "active" ]; then
        vpscmd_result ok "$VPSCMD_SERVICE 已${verb}，重新查询状态为运行中。"
      elif [ "$state_after" = "unknown" ]; then
        vpscmd_result unknown "已执行${verb}（退出码 $rc），但重新查询不到状态，请手动 systemctl status $VPSCMD_SERVICE 复核。"
      else
        vpscmd_result fail "${verb}后状态为 $(vpscmd_zh_state "$state_after")（退出码 $rc），看日志排查：\njournalctl -u $VPSCMD_SERVICE -n 50"
      fi
      ;;
    stop)
      if [ "$state_after" = "inactive" ] || [ "$state_after" = "failed" ]; then
        vpscmd_result ok "$VPSCMD_SERVICE 已停止，重新查询状态为 $(vpscmd_zh_state "$state_after")。"
      elif [ "$state_after" = "unknown" ]; then
        vpscmd_result unknown "已执行停止（退出码 $rc），但重新查询不到状态，请手动复核。"
      else
        vpscmd_result fail "停止后状态仍为 $(vpscmd_zh_state "$state_after")（退出码 $rc）。"
      fi
      ;;
  esac
}

vpscmd_svc_failed() {
  vpscmd_systemd_ok || { ui_notice "systemd 不可用，无法查看失败服务。"; return 0; }
  ui_section "启动失败的服务"
  local out rc=0
  out=$(systemctl --failed --type=service --no-legend --no-pager 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    ui_notice "查询失败服务列表失败（退出码 $rc），无法确认有没有失败服务，不能当成没有。"
  elif [ -n "$out" ]; then
    printf '%s\n' "$out"
    ui_notice "上面是 systemd 记录的失败服务；原因到「日志排查」里看对应服务日志。"
  else
    echo "systemd 没有记录启动失败的服务（已查询 --failed 列表为空）。"
  fi
}

# ---------- SSH 端口证据（防火墙与 SSH 分类共用）----------
# 当前证据三类：sshd -T 生效配置（覆盖 Include）/ ss 实际监听 sshd 进程 /
# ssh.socket|sshd.socket 激活时的 Listen。SSH_CONNECTION 是建连时的历史
# 证据，只作佐证/兜底，不否决当前证据、不并入端口集（与 detect 同口径）。
# 当前证据任两类无交集=冲突，整体 unknown；>=2 类一致=confirmed；
# 1 类=partial（实际监听+会话交集才 confirmed）；只有会话=partial。
# 结果写入 VPSCMD_SSH_PORTS（逗号串或 unknown）、VPSCMD_SSH_CONFIDENCE、
# VPSCMD_SSH_EVIDENCE（人话说明）。绝不猜 22。
VPSCMD_SSH_PORTS="unknown"
VPSCMD_SSH_CONFIDENCE="unknown"
VPSCMD_SSH_EVIDENCE=""
VPSCMD_SSH_EV_CONFIG=""; VPSCMD_SSH_EV_LISTEN=""; VPSCMD_SSH_EV_SOCKET=""
VPSCMD_SSH_EV_SESSION=""; VPSCMD_SSH_CONFLICT="no"
vpscmd_ssh_evidence() {
  VPSCMD_SSH_PORTS="unknown"; VPSCMD_SSH_CONFIDENCE="unknown"; VPSCMD_SSH_EVIDENCE=""
  VPSCMD_SSH_EV_CONFIG=""; VPSCMD_SSH_EV_LISTEN=""; VPSCMD_SSH_EV_SOCKET=""
  VPSCMD_SSH_EV_SESSION=""; VPSCMD_SSH_CONFLICT="no"
  local ev_config="" ev_listen="" ev_socket="" ev_session="" classes=0 union="" conflict="no"
  local out unit state
  if vpscmd_have sshd; then
    out=$(sshd -T 2>/dev/null) || out=""
    if [ -n "$out" ]; then
      ev_config=$(printf '%s\n' "$out" | awk '$1=="port"{print $2}' | detect_ports_normalize)
    fi
  fi
  if vpscmd_have ss; then
    out=$(ss -nltp 2>/dev/null) || out=""
    if [ -n "$out" ]; then
      ev_listen=$(printf '%s\n' "$out" \
        | awk '$0 ~ /"sshd"|"sshd-session"|"sshd-auth"/ {for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/){print $i; break}}' \
        | sed 's/.*://' | detect_ports_normalize)
    fi
  fi
  if vpscmd_have systemctl; then
    for unit in ssh.socket sshd.socket; do
      state=$(systemctl is-active "$unit" 2>/dev/null | head -n1)
      if [ "$state" = "active" ]; then
        out=$(systemctl show -p Listen --value "$unit" 2>/dev/null) || out=""
        if [ -n "$out" ]; then
          local p
          # Listen 多端口可能同行空格分隔，逐 token 取（同 detect 口径）
          p=$(printf '%s\n' "$out" | awk '{for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/) print $i}' | sed 's/.*://' | detect_ports_normalize)
          [ -n "$p" ] && ev_socket=$(printf '%s,%s' "$ev_socket" "$p" | detect_ports_normalize)
        fi
      fi
    done
  fi
  if [ -n "${SSH_CONNECTION:-}" ]; then
    local sp
    sp=$(printf '%s' "$SSH_CONNECTION" | awk '{print $4}')
    ev_session=$(printf '%s' "$sp" | detect_ports_normalize)
  fi
  # socket 模式例外（同 detect）：监听由 socket Listen 决定，sshd -T
  # 默认 22 与 Listen 不一致不作冲突证据。
  if [ -n "$ev_socket" ] && [ -n "$ev_config" ] \
     && ! detect_ports_intersect "$ev_config" "$ev_socket"; then
    ev_config=""
  fi
  VPSCMD_SSH_EV_CONFIG="$ev_config"; VPSCMD_SSH_EV_LISTEN="$ev_listen"
  VPSCMD_SSH_EV_SOCKET="$ev_socket"; VPSCMD_SSH_EV_SESSION="$ev_session"
  local ev label
  for pair in "生效配置:$ev_config" "实际监听:$ev_listen" \
              "socket 激活监听:$ev_socket"; do
    label="${pair%%:*}"; ev="${pair#*:}"
    [ -n "$ev" ] || continue
    classes=$((classes + 1))
    VPSCMD_SSH_EVIDENCE="${VPSCMD_SSH_EVIDENCE}${label} ${ev}；"
    if [ -n "$union" ] && ! detect_ports_intersect "$ev" "$union"; then
      conflict="yes"
    fi
    union=$(printf '%s,%s' "$union" "$ev" | detect_ports_normalize)
  done
  if [ "$conflict" = "yes" ]; then
    VPSCMD_SSH_PORTS="unknown"; VPSCMD_SSH_CONFIDENCE="unknown"; VPSCMD_SSH_CONFLICT="yes"
    VPSCMD_SSH_EVIDENCE="${VPSCMD_SSH_EVIDENCE}配置与实际监听不一致；"
  elif [ "$classes" -ge 2 ]; then
    VPSCMD_SSH_PORTS="$union"; VPSCMD_SSH_CONFIDENCE="confirmed"
  elif [ "$classes" -eq 1 ]; then
    VPSCMD_SSH_PORTS="$union"
    if [ -n "$ev_listen" ] && [ -n "$ev_session" ] \
       && detect_ports_intersect "$ev_session" "$union"; then
      VPSCMD_SSH_CONFIDENCE="confirmed"
    else
      VPSCMD_SSH_CONFIDENCE="partial"
    fi
  elif [ -n "$ev_session" ]; then
    VPSCMD_SSH_PORTS="$ev_session"; VPSCMD_SSH_CONFIDENCE="partial"
  else
    VPSCMD_SSH_PORTS="unknown"; VPSCMD_SSH_CONFIDENCE="unknown"
  fi
}

# SSH 端口展示：结论先行，证据分行，会话是历史记录单独解释，
# 不用「置信度」术语。真冲突才无法确认并给手动核对命令。
vpscmd_ssh_port_display() {
  if [ "$VPSCMD_SSH_PORTS" = "unknown" ]; then
    ui_notice "SSH 实际监听端口：无法确认" 2
    echo ""
    if [ "$VPSCMD_SSH_CONFLICT" = "yes" ]; then
      ui_dim "生效配置与实际监听不一致，无法判断哪个是真的，不猜端口。" 2
    else
      ui_dim "没有查到足够的信息来核对，不猜端口。" 2
    fi
    [ -n "$VPSCMD_SSH_EV_CONFIG" ] && ui_dim "生效配置：$VPSCMD_SSH_EV_CONFIG" 4
    [ -n "$VPSCMD_SSH_EV_LISTEN" ] && ui_dim "实际监听：$VPSCMD_SSH_EV_LISTEN" 4
    [ -n "$VPSCMD_SSH_EV_SOCKET" ] && ui_dim "socket 激活监听：$VPSCMD_SSH_EV_SOCKET" 4
    [ -n "$VPSCMD_SSH_EV_SESSION" ] && ui_dim "当前会话记录：$VPSCMD_SSH_EV_SESSION（建连时的端口，不参与现在监听的判定）" 4
    echo ""
    ui_dim "手动核对（两条都看，对照配置与实际监听）：" 2
    ui_command_box "sshd -T | grep -i ^port" 2
    ui_command_box "ss -nltp | grep sshd" 2
    return 0
  fi
  ui_dim "SSH 实际监听端口：$VPSCMD_SSH_PORTS" 2
  echo ""
  case "$VPSCMD_SSH_CONFIDENCE" in
    confirmed)
      if [ -n "$VPSCMD_SSH_EV_CONFIG" ] && [ -n "$VPSCMD_SSH_EV_LISTEN" ]; then
        ui_dim "已确认：配置与实际监听一致。" 2
      elif [ -n "$VPSCMD_SSH_EV_SOCKET" ] && [ -n "$VPSCMD_SSH_EV_LISTEN" ]; then
        ui_dim "已确认：socket 与实际监听一致。" 2
      elif [ -n "$VPSCMD_SSH_EV_LISTEN" ] && [ -n "$VPSCMD_SSH_EV_SESSION" ]; then
        ui_dim "已确认：实际监听与当前会话一致。" 2
      else
        ui_dim "已确认：几处核对结果一致。" 2
      fi
      ;;
    partial)
      if [ -z "$VPSCMD_SSH_EV_CONFIG" ] && [ -z "$VPSCMD_SSH_EV_LISTEN" ] && [ -z "$VPSCMD_SSH_EV_SOCKET" ]; then
        ui_notice "部分确认：只有当前会话记录，没有查到配置或实际监听，动防火墙前请再核对。" 2
      else
        ui_notice "部分确认：只有一处核对结果，动防火墙前请再核对。" 2
      fi
      ;;
  esac
  echo ""
  [ -n "$VPSCMD_SSH_EV_CONFIG" ] && ui_dim "生效配置：$VPSCMD_SSH_EV_CONFIG" 4
  [ -n "$VPSCMD_SSH_EV_LISTEN" ] && ui_dim "实际监听：$VPSCMD_SSH_EV_LISTEN" 4
  [ -n "$VPSCMD_SSH_EV_SOCKET" ] && ui_dim "socket 激活监听：$VPSCMD_SSH_EV_SOCKET" 4
  if [ -n "$VPSCMD_SSH_EV_SESSION" ]; then
    if detect_ports_intersect "$VPSCMD_SSH_EV_SESSION" "$VPSCMD_SSH_PORTS"; then
      ui_dim "当前会话也是 $VPSCMD_SSH_EV_SESSION。" 4
    else
      echo ""
      ui_notice "你这个窗口是改端口前从旧端口 $VPSCMD_SSH_EV_SESSION 连进来的，所以会话记录还是 $VPSCMD_SSH_EV_SESSION；这不影响现在的监听，新登录请用 $VPSCMD_SSH_PORTS。" 2
    fi
  fi
}

# ---------- 02 端口与防火墙 ----------
vpscmd_fw_listening() {
  if ! vpscmd_have ss; then
    ui_notice "缺少 ss 命令（iproute2），无法查看监听端口。本功能不会自动安装软件。"
    return 0
  fi
  ui_section "当前监听端口（TCP+UDP）"
  local out
  out=$(ss -tulnp 2>/dev/null) || out=""
  if [ -z "$out" ]; then
    out=$(ss -tuln 2>/dev/null) || out=""
    [ -n "$out" ] && ui_notice "带进程名的查询失败，下面不含进程名。"
  fi
  if [ -n "$out" ]; then printf '%s\n' "$out"; else ui_notice "无法获取监听列表（ss 无输出），不能当成没有端口在监听。"; fi
  ui_notice "监听只说明本机程序在等连接，不等于公网能访问（还要看防火墙和云厂商安全组）。"
}

vpscmd_fw_port_check() {
  local port
  vpscmd_read "要检查的端口（1-65535）： " port || return 0
  if ! vpscmd_valid_port "$port"; then
    ui_notice "端口不合法（必须是 1-65535 的数字），没有执行。"
    return 0
  fi
  port=$((10#$port))
  if ! vpscmd_have ss; then
    ui_notice "缺少 ss 命令，无法检查端口占用。"
    return 0
  fi
  local raw rc=0 out
  raw=$(ss -tulnp 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    ui_notice "ss 查询失败（退出码 $rc），无法确认端口 $port 是否被占用，不能当成没监听。"
    return 0
  fi
  out=$(printf '%s\n' "$raw" | awk -v p=":$port" '$5 ~ p"$" {print}')
  if [ -n "$out" ]; then
    echo "端口 $port 有程序在监听："
    printf '%s\n' "$out"
    ui_notice "进程名和 PID 在最后一列；监听不等于公网可访问。"
  else
    echo "端口 $port 当前没有程序监听（ss 已查询 TCP+UDP）。"
    ui_notice "没监听不代表防火墙放行了；要对外提供服务还需程序监听+防火墙放行+云安全组放行。"
  fi
}

vpscmd_ufw_present() { vpscmd_have ufw; }

# UFW 状态：输出 active/inactive/unknown/absent
vpscmd_ufw_state() {
  vpscmd_ufw_present || { echo "absent"; return 0; }
  local out first
  out=$(LC_ALL=C ufw status 2>/dev/null) || { echo "unknown"; return 0; }
  first=$(printf '%s\n' "$out" | head -n1)
  case "$first" in
    "Status: active") echo "active" ;;
    "Status: inactive") echo "inactive" ;;
    *) echo "unknown" ;;
  esac
}

vpscmd_fw_ufw_status() {
  if ! vpscmd_ufw_present; then
    ui_notice "这台机器没有安装 UFW，防火墙相关功能不可用。本功能不会自动安装。"
    return 0
  fi
  ui_section "UFW 防火墙状态"
  if declare -F tool_term_explain_once >/dev/null 2>&1; then
    tool_term_explain_once ufw || true
    tool_term_explain_once security-group || true
  fi
  ufw status verbose 2>/dev/null || ui_notice "无法获取 UFW 状态（命令失败），不要当成防火墙已关闭或已开启。"
}

vpscmd_fw_ufw_rules() {
  if ! vpscmd_ufw_present; then
    ui_notice "这台机器没有安装 UFW，没有 UFW 规则可看。"
    return 0
  fi
  ui_section "现有防火墙规则"
  local out
  if [ "$(vpscmd_ufw_state)" = "inactive" ]; then
    echo "UFW 未启用，下面是已保存、启用后生效的规则："
    out=$(ufw show added 2>/dev/null) || out=""
  else
    out=$(ufw status numbered 2>/dev/null) || out=""
  fi
  if [ -n "$out" ]; then printf '%s\n' "$out"; else ui_notice "无法获取规则列表（命令失败），不能当成没有规则。"; fi
  ui_notice "删规则时按端口删，不用记编号（编号会随增删变化）。"
}

# UFW 规则首匹配解析（active/inactive 与 exec 侧共用同一口径）：
# 输入 stdin 为 ufw status verbose/numbered 或 ufw show added 输出。
# $1=端口 $2=tcp|udp $3=active|inactive [$4=v6only]
# vpscmd_ufw_parse_rules 返回 0=首条相关入站全来源规则为
# ALLOW/LIMIT；3=首条为 DENY/REJECT（含裸端口、裸 (v6)、
# OpenSSH/ssh 应用名、范围/多端口覆盖）；1=无全来源相关规则。
# 输出 "<allow|limit|deny|reject> <原规则形式> <exact|covering>"。
# vpscmd_ufw_parse_classify 同输入，输出一行分类供 exec 调用：
#   anywhere        首条全来源相关规则为 ALLOW/LIMIT
#   blocked         首条全来源相关规则为 DENY/REJECT
#   restricted-only 无全来源裁决，但有来源/接口/目标限定相关规则
#                   （不算全放行，绝不能据此补全来源放行扩大来源）
#   none            无相关入站规则
# 输出 "<分类> <动词|-> <原规则形式|-> <exact|covering|->"；
# 读不到状态时的 unknown 由活查询 vpscmd_ufw_rule_classify 给出。
# vpscmd_ufw_parse_scan 全表扫描（不止首匹配、不限族）：输出
# "bare=<yes|no> covering=<原规则形式|->"，供删除前查裸规则与
# 范围/多端口覆盖规则（exact 之后藏着的 covering 也要查到）。
# 行尾注释先剥掉再解析，注释里的 from/(v6)/DENY 不参与判定。
# 来源限定规则不算全放行，也不遮蔽全来源流量，继续看后面；
# OUT/FWD（转发）都不是入站，一律跳过。裸端口同时覆盖 tcp+udp；
# 范围（8000:8010/tcp）与多端口（22,80/tcp）是 covering 非 exact，
# 首匹配同样裁决，但删除时拒绝自动删（会连带其他端口）。
# (v6) 行只覆盖 IPv6，v4 查询时不算、v6only 只认 (v6) 行。
# 目标限定同样是 restricted-only：To 列含目标 IP（192.0.2.10
# 22/tcp、192.0.2.10 无端口、2001:db8::10 22/tcp）只对那个
# 目标地址成立，不是全来源全目标放行，也不遮蔽全来源流量；
# Anywhere/(all) 目标带来源限定、多端口带来源/目标限定时同理，
# 判 restricted-only，不判 none。
# 来源/目标重叠判定（与 exec.sh _EXEC_UFW_OVERLAP_AWK 同逻辑，改一处须同步另一处）：
# ov_overlap 1=重叠 0=不重叠 -1=无法判定；ov_covers 1=前者完全覆盖后者。
# 受限 DENY 在受限 ALLOW 前且完全覆盖/无法判定 -> 该 ALLOW 不算存活放行；
# 部分重叠仍有存活来源。安全网核验更严（任一重叠即失败），见 exec.sh。
VPSCMD_UFW_OVERLAP_AWK='function ov_any(s) { return (s=="" || s=="any" || s=="Anywhere" || s=="Anywhere (v6)" || s=="0.0.0.0/0" || s=="::/0") }
function ov_is4(s) { return (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) }
function ov_is6(s) { return (index(s,":")>0 && s ~ /^[0-9A-Fa-f:.]+(\/[0-9]+)?$/) }
function ov4_range(s,   n,a,p,o,i,addr,blk,lo) {
  n=split(s,a,"/"); p=(n==2 ? a[2]+0 : 32)
  if (p<0 || p>32) return ""
  if (split(a[1],o,".")!=4) return ""
  addr=0
  for (i=1;i<=4;i++) { if (o[i] !~ /^[0-9]+$/ || o[i]+0>255) return ""; addr=addr*256+o[i] }
  blk=2^(32-p); lo=int(addr/blk)*blk
  return lo " " (lo+blk-1) " " p
}
function ov6_parse(s,   n,a,p,addr,halves,nh,lg,rg,nl,nr,i,g,gn,hex,part,v4o) {
  n=split(s,a,"/"); p=(n==2 ? a[2]+0 : 128)
  if (p<0 || p>128) return ""
  addr=tolower(a[1])
  if (addr ~ /\./) {
    n=split(addr,halves,":")
    if (split(halves[n],v4o,".")!=4) return ""
    for (i=1;i<=4;i++) if (v4o[i] !~ /^[0-9]+$/ || v4o[i]+0>255) return ""
    halves[n]=sprintf("%x:%x", v4o[1]*256+v4o[2], v4o[3]*256+v4o[4])
    addr=halves[1]; for (i=2;i<=n;i++) addr=addr ":" halves[i]
  }
  nh=split(addr,halves,"::")
  if (nh>2) return ""
  nl=0; nr=0; gn=0
  if (nh==2) {
    if (halves[1]!="") nl=split(halves[1],lg,":")
    if (halves[2]!="") nr=split(halves[2],rg,":")
    if (nl+nr>8) return ""
    for (i=1;i<=nl;i++) g[++gn]=lg[i]
    for (i=nl+nr+1;i<=8;i++) g[++gn]="0"
    for (i=1;i<=nr;i++) g[++gn]=rg[i]
  } else {
    gn=split(addr,g,":")
  }
  if (gn!=8) return ""
  hex=""
  for (i=1;i<=8;i++) {
    if (g[i] !~ /^[0-9a-f]{1,4}$/) return ""
    part=g[i]; while (length(part)<4) part="0" part
    hex=hex part
  }
  return hex " " p
}
function ov6_bitcmp(h1,h2,bits,   full,rem,i,d1,d2,div) {
  full=int(bits/4); rem=bits%4
  if (substr(h1,1,full)!=substr(h2,1,full)) return 0
  if (rem==0) return 1
  d1=index("0123456789abcdef",substr(h1,full+1,1))-1
  d2=index("0123456789abcdef",substr(h2,full+1,1))-1
  div=2^(4-rem)
  return (int(d1/div)==int(d2/div))
}
function ov_overlap(a,b,   ra,rb,x,y) {
  if (a==b) return 1
  if (ov_is4(a) && ov_is4(b)) {
    ra=ov4_range(a); rb=ov4_range(b); if (ra=="" || rb=="") return -1
    split(ra,x," "); split(rb,y," ")
    return (x[1]<=y[2] && y[1]<=x[2]) ? 1 : 0
  }
  if (ov_is6(a) && ov_is6(b)) {
    ra=ov6_parse(a); rb=ov6_parse(b); if (ra=="" || rb=="") return -1
    split(ra,x," "); split(rb,y," ")
    return ov6_bitcmp(x[1],y[1],(x[2]<y[2]?x[2]:y[2]))
  }
  if ((ov_is4(a) && ov_is6(b)) || (ov_is6(a) && ov_is4(b))) return 0
  return -1
}
function ov_covers(a,b,   ra,rb,x,y) {
  if (a==b) return 1
  if (ov_is4(a) && ov_is4(b)) {
    ra=ov4_range(a); rb=ov4_range(b); if (ra=="" || rb=="") return -1
    split(ra,x," "); split(rb,y," ")
    return (x[1]<=y[1] && y[2]<=x[2]) ? 1 : 0
  }
  if (ov_is6(a) && ov_is6(b)) {
    ra=ov6_parse(a); rb=ov6_parse(b); if (ra=="" || rb=="") return -1
    split(ra,x," "); split(rb,y," ")
    if (x[2]>y[2]) return 0
    return ov6_bitcmp(x[1],y[1],x[2])
  }
  if ((ov_is4(a) && ov_is6(b)) || (ov_is6(a) && ov_is4(b))) return 0
  return -1
}
function ov_dims_overlap(s1,d1,i1,s2,d2,i2,   r,unk) {
  if (i1!="" && i2!="" && i1!=i2) return 0
  unk=0
  if (!ov_any(s1) && !ov_any(s2)) { r=ov_overlap(s1,s2); if (r==0) return 0; if (r<0) unk=1 }
  if (!ov_any(d1) && !ov_any(d2)) { r=ov_overlap(d1,d2); if (r==0) return 0; if (r<0) unk=1 }
  return unk ? -1 : 1
}
function ov_dims_covers(s1,d1,i1,s2,d2,i2,   r,unk) {
  if (i1!="" && i1!=i2) return 0
  unk=0
  if (!ov_any(s1)) { if (ov_any(s2)) return 0; r=ov_covers(s1,s2); if (r==0) return 0; if (r<0) unk=1 }
  if (!ov_any(d1)) { if (ov_any(d2)) return 0; r=ov_covers(d1,d2); if (r==0) return 0; if (r<0) unk=1 }
  return unk ? -1 : 1
}'
vpscmd_ufw_parse_engine() { # port proto active|inactive [v6only] rules|classify|scan
  awk -v port="$1" -v proto="$2" -v mode="$3" -v v6only="${4:-}" -v omode="${5:-rules}" "$VPSCMD_UFW_OVERLAP_AWK"'
    function covers(tgt,   base,p,n,parts,rparts,i,seg) {
      if ((tgt=="OpenSSH" || tgt=="ssh") && port==22 && proto=="tcp") return "exact"
      if (tgt=="Anywhere" || tgt=="(all)") return "covering"
      base=tgt; p=""
      if (base ~ /\/(tcp|udp)$/) { p=substr(base, length(base)-2, 3); base=substr(base, 1, length(base)-4) }
      else if (base ~ /\//) return ""
      if (p!="" && p!=proto) return ""
      if (base ~ /^[0-9]+$/) return (base+0==port+0) ? "exact" : ""
      if (base ~ /^[0-9]+:[0-9]+$/) {
        split(base, parts, ":")
        return (parts[1]+0<=port+0 && port+0<=parts[2]+0) ? "covering" : ""
      }
      if (base ~ /,/) {
        n=split(base, parts, ",")
        for (i=1;i<=n;i++) {
          seg=parts[i]
          if (seg ~ /^[0-9]+$/ && seg+0==port+0) return "covering"
          if (seg ~ /^[0-9]+:[0-9]+$/) {
            split(seg, rparts, ":")
            if (rparts[1]+0<=port+0 && port+0<=rparts[2]+0) return "covering"
          }
        }
      }
      return ""
    }
    function is_ip(t,   n,parts) {
      if (t ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) return 1
      if (t !~ /^[0-9A-Fa-f:.]+(\/[0-9]+)?$/) return 0
      n=split(t, parts, ":")
      return n>=3
    }
    function portlike(t,   base) {
      base=t; sub(/\/(tcp|udp)$/, "", base)
      return (base ~ /^[0-9]+$/ || base ~ /^[0-9,:]+$/)
    }
    function verdict(a,tgt,form) {
      done=1
      if ((a=="DENY" || a=="REJECT") && r_allow_seen) {
        # 受限放行在全来源拒绝之前首匹配存活，不判 blocked
        if (omode=="classify") { print "restricted-only " r_kind " " r_tgt " " r_form; exit 0 }
        print tolower(a) " " tgt " " form
        exit 1
      }
      if (omode=="classify") {
        print ((a=="ALLOW"||a=="LIMIT") ? "anywhere" : "blocked") " " tolower(a) " " tgt " " form
        exit 0
      }
      print tolower(a) " " tgt " " form
      if (a=="ALLOW" || a=="LIMIT") exit 0
      exit 3
    }
    function relevant(a,tgt,form,restricted,rsrc,rdst,riface,   di,alive) {
      if (form=="") return
      # on lo 只决定回环流量，不证明外部放行/拒绝（与 iptables 同口径）
      if (riface=="lo") return
      if (omode=="scan") {
        if (!restricted && (a=="ALLOW" || a=="LIMIT")) {
          if (form=="covering" && covering=="") covering=tgt
          if (cur_bare) bare="yes"
        }
        return
      }
      if (restricted) {
        if (a=="DENY" || a=="REJECT") {
          nd++; deny_src[nd]=rsrc; deny_dst[nd]=rdst; deny_if[nd]=riface
          if (!r_seen) { r_seen=1; r2_kind=tolower(a); r2_tgt=tgt; r2_form=form }
        } else if (!r_allow_seen) {
          alive=1
          for (di=1;di<=nd;di++) if (ov_dims_covers(deny_src[di],deny_dst[di],deny_if[di],rsrc,rdst,riface)!=0) alive=0
          if (alive) { r_allow_seen=1; r_kind=tolower(a); r_tgt=tgt; r_form=form }
          else if (!r_seen) { r_seen=1; r2_kind="deny"; r2_tgt=tgt; r2_form=form }
        }
        return
      }
      verdict(a, tgt, form)
    }
    {
      line=$0
      sub(/[[:space:]]#.*$/, "", line)
      if (line ~ /^[[:space:]]*$/) next
      $0=line; cur_bare=0
      if (mode=="inactive") {
        # ufw allow 22/tcp | ufw limit 22 | ufw deny OpenSSH
        # ufw allow from 203.0.113.0/24 to any port 22 proto tcp
        # ufw route allow ... 是转发（FWD），不是入站，跳过
        if ($1!="ufw") next
        if ($2=="route") next
        a=toupper($2)
        if (a!="ALLOW" && a!="LIMIT" && a!="DENY" && a!="REJECT") next
        restricted=0; tgt=""; pspec=""; skip=0; rsrc="any"; rdst="any"; riface=""
        for (i=3;i<=NF;i++) {
          t=$i
          if (t=="comment") break
          else if (t=="in") continue
          else if (t=="out") { skip=1; break }
          else if (t=="on") { restricted=1; riface=$(i+1); i++ }
          else if (t=="proto") { pspec=$(i+1); i++ }
          else if (t=="from") { rsrc=$(i+1); if (rsrc!="any") restricted=1; i++ }
          else if (t=="to") { rdst=$(i+1); if (rdst!="any") restricted=1; i++ }
          else if (t=="port" || t=="app") { tgt=$(i+1); i++ }
          else if (t=="log" || t=="log-all") continue
          else if (tgt=="") tgt=t
        }
        if (skip) next
        if (pspec!="" && pspec!=proto) next
        if (tgt=="") { tgt="(all)"; form="covering" }
        else form=covers(tgt)
        cur_bare=(tgt==port && pspec=="")
        relevant(a, tgt, form, restricted, rsrc, rdst, riface)
        next
      }
      # active: [ 1] 22/tcp ALLOW IN Anywhere / 22 (v6) DENY IN Anywhere (v6)
      #         22/tcp (OpenSSH) LIMIT IN Anywhere / OpenSSH ALLOW IN Anywhere
      #         8000:8010/tcp ALLOW IN Anywhere / 22,80/tcp ALLOW IN 203.0.113.0/24
      #         192.0.2.10 22/tcp ALLOW IN Anywhere（To 含目标 IP，目标限定）
      #         192.0.2.10 ALLOW IN Anywhere（目标 IP 无端口，covering）
      #         Anywhere ALLOW IN 203.0.113.0/24 / (all) ALLOW IN 203.0.113.0/24
      sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", line); $0=line
      a=""; ai=0
      for (i=1;i<=NF;i++) if ($i=="ALLOW"||$i=="LIMIT"||$i=="DENY"||$i=="REJECT") { a=$i; ai=i; break }
      if (a=="") next
      # 只看入站：动作后 IN（旧格式无 IN 也认）；OUT/FWD 不算
      dir=""; src_start=ai+1
      if ($(ai+1)=="IN" || $(ai+1)=="OUT" || $(ai+1)=="FWD") { dir=$(ai+1); src_start=ai+2 }
      if (dir=="OUT" || dir=="FWD") next
      src=""; for (i=src_start;i<=NF;i++) src=src (src==""?"":" ") $i
      restricted=!(src=="Anywhere" || src=="Anywhere (v6)")
      # To 列逐 token 解析：目标 IP / Anywhere/(all) / 端口规格 /
      # (v6) / 应用名注释 / on 接口限定。目标 IP 是目标限定，
      # 与来源限定同判 restricted-only，绝不算全来源放行。
      tgt=""; dest_ip=""; to_v6=0; other_port=0; riface=""
      for (i=1;i<ai;i++) {
        t=$i
        if (t=="on") { restricted=1; riface=$(i+1); i++; continue }
        if (t=="(v6)") { to_v6=1; continue }
        if (t=="(all)" || t=="Anywhere") { if (tgt=="") tgt=t; continue }
        if (is_ip(t)) { dest_ip=t; restricted=1; continue }
        if (covers(t)!="") { if (tgt=="") tgt=t; continue }
        if (portlike(t)) { other_port=1; continue }
        # 其余 token 是应用名注释（如 (OpenSSH)）或未知应用名，
        # 不冒充目标限定；未知应用名无 dest 时 form 为空判 none。
      }
      if (tgt!="") form=covers(tgt)
      else if (dest_ip!="" && !other_port) { tgt="(all)"; form="covering" }
      else form=""
      isv6=(to_v6 || src=="Anywhere (v6)" || src ~ /:/ || dest_ip ~ /:/)
      # 双栈分别验证：默认只看 IPv4 行，v6only 只看 IPv6 行，
      # 一栈的 DENY 不遮蔽另一栈的 ALLOW（首匹配按栈独立）；
      # scan 全表不限族（删规则两族都要查）。
      if (omode!="scan") {
        if (v6only=="v6only" && !isv6) next
        if (v6only=="" && isv6) next
      }
      cur_bare=(tgt==port && dest_ip=="")
      relevant(a, tgt, form, restricted, src, dest_ip, riface)
    }
    END {
      if (done) exit
      if (omode=="scan") {
        print "bare=" (bare=="" ? "no" : bare) " covering=" (covering=="" ? "-" : covering)
        exit 0
      }
      if (omode=="classify") {
        if (r_allow_seen) print "restricted-only " r_kind " " r_tgt " " r_form
        else if (r_seen) print "restricted-only " r2_kind " " r2_tgt " " r2_form
        else print "none - - -"
        exit 0
      }
      exit 1
    }
  '
}
vpscmd_ufw_parse_rules() { vpscmd_ufw_parse_engine "$1" "$2" "$3" "${4:-}" rules; }
vpscmd_ufw_parse_classify() { vpscmd_ufw_parse_engine "$1" "$2" "$3" "${4:-}" classify; }
vpscmd_ufw_parse_scan() { vpscmd_ufw_parse_engine "$1" "$2" "$3" "" scan; }
# 规则判定：$1=端口 $2=tcp|udp [$3=v6only]。按 UFW 首匹配顺序解析。
# 返回 0=全来源已放行 1=无全来源放行（none 或 restricted-only，
# 看 VPSCMD_RULE_CLASS 区分）2=无法确认 3=被更靠前 DENY/REJECT 遮蔽。
# VPSCMD_RULE_CLASS=anywhere|restricted-only|none|blocked|unknown
# VPSCMD_RULE_KIND=allow|limit|deny|reject；VPSCMD_RULE_TARGET=原规则
# 形式；VPSCMD_RULE_FORM=exact|covering（covering 不可自动删）。
VPSCMD_RULE_CLASS="unknown"; VPSCMD_RULE_FORM=""
vpscmd_ufw_rule_exists() {
  local port="$1" proto="$2" state out cls kind tgt form
  VPSCMD_RULE_KIND=""; VPSCMD_RULE_TARGET=""; VPSCMD_RULE_FORM=""; VPSCMD_RULE_CLASS="unknown"
  state=$(vpscmd_ufw_state)
  if [ "$state" = "active" ]; then
    out=$(LC_ALL=C ufw status verbose 2>/dev/null) || return 2
    # active 却读不到 Status 行 = 读不到，不是无规则
    printf '%s\n' "$out" | grep -q '^Status: active' || return 2
    read -r cls kind tgt form <<< "$(printf '%s\n' "$out" | vpscmd_ufw_parse_classify "$port" "$proto" active "${3:-}")"
  elif [ "$state" = "inactive" ]; then
    out=$(LC_ALL=C ufw show added 2>/dev/null) || return 2
    # show added 成功且为空 = 确证无已保存规则（none），与命令
    # 失败/状态读不到（unknown）严格区分。
    read -r cls kind tgt form <<< "$(printf '%s\n' "$out" | vpscmd_ufw_parse_classify "$port" "$proto" inactive "${3:-}")"
  else
    return 2
  fi
  case "$cls" in
    anywhere|blocked|restricted-only|none) VPSCMD_RULE_CLASS="$cls" ;;
    *) VPSCMD_RULE_CLASS="unknown"; return 2 ;;
  esac
  [ "$kind" = "-" ] || VPSCMD_RULE_KIND="$kind"
  [ "$tgt" = "-" ] || VPSCMD_RULE_TARGET="$tgt"
  [ "$form" = "-" ] || VPSCMD_RULE_FORM="$form"
  case "$cls" in
    anywhere) return 0 ;;
    blocked) return 3 ;;
    *) return 1 ;;
  esac
}
# 活查询分类（供 exec 调用）：打印 anywhere|restricted-only|none|
# blocked|unknown。直接调用（不用 $()）时还可读 VPSCMD_RULE_KIND/
# VPSCMD_RULE_TARGET/VPSCMD_RULE_FORM。restricted-only 表示只有
# 来源限定规则，补全来源放行等于扩大来源，调用方不得默认补。
vpscmd_ufw_rule_classify() { # <端口> <tcp|udp> [v6only]
  vpscmd_ufw_rule_exists "$@" >/dev/null 2>&1
  printf '%s\n' "${VPSCMD_RULE_CLASS:-unknown}"
}

# UFW 默认入站策略：启用时读 status verbose，未启用读 /etc/default/ufw。
# 输出 deny/allow/reject/unknown。
vpscmd_ufw_default_in() {
  local state out v
  state=$(vpscmd_ufw_state)
  if [ "$state" = "active" ]; then
    out=$(LC_ALL=C ufw status verbose 2>/dev/null) || { echo unknown; return 0; }
    v=$(printf '%s\n' "$out" | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' | head -n1)
    [ -n "$v" ] && { echo "$v"; return 0; }
    echo unknown; return 0
  fi
  local f
  f=$(vpscmd_sys_path /etc/default/ufw)
  if [ -f "$f" ]; then
    v=$(sed -n 's/^DEFAULT_INPUT_POLICY="\?\([A-Z]*\)"\?.*/\1/p' "$f" | head -n1)
    case "$v" in
      DROP) echo deny; return 0 ;;
      ACCEPT) echo allow; return 0 ;;
      REJECT) echo reject; return 0 ;;
    esac
  fi
  echo unknown
}

# IPv6 已保存规则复验（UFW 未启用时 show added 不分族，唯一实据是
# /etc/ufw/user6.rules 的 tuple 行）：首条全来源 tuple 决定，
# 受限 tuple 只记 restricted-only 不决定全来源结论。
# 返回 0=anywhere 放行 1=none/restricted-only 2=读不到 3=blocked。
# VPSCMD_V6_TUPLE_CLASS/KIND/TARGET/FORM 同 VPSCMD_RULE_* 口径；
# 文件不存在=确证无 v6 已保存规则（none）。
VPSCMD_V6_TUPLE_CLASS="unknown"; VPSCMD_V6_TUPLE_FORM=""; VPSCMD_V6_TUPLE_TARGET=""
# tuple 全表/首匹配共用 awk：omode=classify|scan，输出同解析器。
vpscmd_ufw_v6_tuple_parse() { # <文件> <端口> <tcp|udp> classify|scan
  awk -v port="$2" -v proto="$3" -v omode="$4" "$VPSCMD_UFW_OVERLAP_AWK"'
    function dport_form(dp,   n,parts,rparts,i,seg) {
      if (dp=="any") return "covering"
      if (dp ~ /^[0-9]+$/) return (dp+0==port+0) ? "exact" : ""
      if (dp ~ /^[0-9]+:[0-9]+$/) {
        split(dp, parts, ":")
        return (parts[1]+0<=port+0 && port+0<=parts[2]+0) ? "covering" : ""
      }
      if (dp ~ /,/) {
        n=split(dp, parts, ",")
        for (i=1;i<=n;i++) {
          seg=parts[i]
          if (seg ~ /^[0-9]+$/ && seg+0==port+0) return "covering"
          if (seg ~ /^[0-9]+:[0-9]+$/) {
            split(seg, rparts, ":")
            if (rparts[1]+0<=port+0 && port+0<=rparts[2]+0) return "covering"
          }
        }
      }
      return ""
    }
    $1=="###" && $2=="tuple" && $3=="###" {
      act=$4; dst=""; src=""; dir=""; sport=""; form=""; tgt=""; bare=0
      if (($5=="OpenSSH" || $5=="ssh") && port==22 && proto=="tcp") {
        dst=$6; sport=$7; src=$8; dir=$9; form="exact"; tgt=$5
      } else if ($5==proto || $5=="any") {
        form=dport_form($6); if (form=="") next
        dst=$7; sport=$8; src=$9
        if ($10=="in" || $10=="out" || $10=="fwd" || $10 ~ /^(in|out|fwd)_/) dir=$10
        else dir=$12
        tgt=($6=="any") ? "(all)" : (($5=="any") ? $6 : $6 "/" $5)
        bare=($5=="any" && $6==port)
      } else next
      # out/fwd 与入站无关跳过；in_接口 是接口限定（restricted）
      if (dir=="out" || dir=="fwd" || dir ~ /^(out|fwd)_/) next
      anywhere=(dir=="in" && sport=="any" && dst=="::/0" && src=="::/0")
      if (omode=="scan") {
        if (anywhere && (act=="allow" || act=="limit")) {
          if (form=="covering" && covering=="") covering=tgt
          if (bare) bare_seen="yes"
        }
        next
      }
      iface=""; if (dir ~ /^in_/) iface=substr(dir,4)
      if (!anywhere) {
        if (act=="deny" || act=="reject") {
          nd++; deny_src[nd]=src; deny_dst[nd]=dst; deny_if[nd]=iface
          if (!r_seen) { r_seen=1; r2_kind=act; r2_tgt=tgt; r2_form=form }
        } else if (!r_allow_seen) {
          alive=1
          for (di=1;di<=nd;di++) if (ov_dims_covers(deny_src[di],deny_dst[di],deny_if[di],src,dst,iface)!=0) alive=0
          if (alive) { r_allow_seen=1; r_kind=act; r_tgt=tgt; r_form=form }
          else if (!r_seen) { r_seen=1; r2_kind="deny"; r2_tgt=tgt; r2_form=form }
        }
        next
      }
      done=1
      if ((act=="deny" || act=="reject") && r_allow_seen) {
        print "restricted-only " r_kind " " r_tgt " " r_form; exit
      }
      print ((act=="allow"||act=="limit") ? "anywhere" : "blocked") " " act " " tgt " " form
      exit
    }
    END {
      if (done) exit
      if (omode=="scan") {
        print "bare=" (bare_seen=="" ? "no" : bare_seen) " covering=" (covering=="" ? "-" : covering)
      } else if (r_allow_seen) print "restricted-only " r_kind " " r_tgt " " r_form
      else if (r_seen) print "restricted-only " r2_kind " " r2_tgt " " r2_form
      else print "none - - -"
    }' "$1" 2>/dev/null
}
vpscmd_ufw_v6_tuple_state() { # <端口> <tcp|udp>
  local f out cls kind tgt form
  VPSCMD_V6_TUPLE_KIND=""; VPSCMD_V6_TUPLE_TARGET=""; VPSCMD_V6_TUPLE_FORM=""
  VPSCMD_V6_TUPLE_CLASS="unknown"
  f=$(vpscmd_sys_path /etc/ufw/user6.rules)
  if [ ! -e "$f" ]; then VPSCMD_V6_TUPLE_CLASS="none"; return 1; fi
  [ -r "$f" ] || return 2
  # 与 exec _exec_ufw_saved_acl_state 同口径：真机 tuple 应用名在
  # src 后 dir 前（allow tcp 22 ::/0 any ::/0 OpenSSH - in），
  # dir 可带 _接口；全来源须 dst/src=::/0、sport=any、dir 恰 in。
  out=$(vpscmd_ufw_v6_tuple_parse "$f" "$1" "$2" classify) || return 2
  read -r cls kind tgt form <<< "$out"
  case "$cls" in
    anywhere|blocked|restricted-only|none) VPSCMD_V6_TUPLE_CLASS="$cls" ;;
    *) return 2 ;;
  esac
  [ "$kind" = "-" ] || VPSCMD_V6_TUPLE_KIND="$kind"
  [ "$tgt" = "-" ] || VPSCMD_V6_TUPLE_TARGET="$tgt"
  [ "$form" = "-" ] || VPSCMD_V6_TUPLE_FORM="$form"
  case "$cls" in
    anywhere) return 0 ;;
    blocked) return 3 ;;
    *) return 1 ;;
  esac
}

# IPv6 两种禁用分开判（与 exec 同口径）：ipv6.disable=1 内核
# 参数使 /proc/sys/net/ipv6 缺失，重启后仍禁用，落盘/重启类
# 可跳 v6；disable_ipv6=1 是运行时 sysctl，当前状态类可跳
# v6 missing，落盘/重启类不得只凭它跳过。读不到不算禁用。
vpscmd_ipv6_kernel_disabled() {
  if declare -F _exec_ipv6_kernel_disabled >/dev/null 2>&1; then
    _exec_ipv6_kernel_disabled; return $?
  fi
  [ ! -d "$(vpscmd_sys_path /proc/sys/net/ipv6)" ]
}
vpscmd_ipv6_disabled() { # 当前不可用：内核缺失或 sysctl 禁用
  if declare -F _exec_ipv6_disabled >/dev/null 2>&1; then
    _exec_ipv6_disabled; return $?
  fi
  local _base _v
  _base=$(vpscmd_sys_path /proc/sys/net/ipv6)
  [ -d "$_base" ] || return 0
  _v=$(tr -d ' \r' 2>/dev/null < "$_base/conf/all/disable_ipv6")
  [ "$_v" = "1" ]
}
# 当前状态类：IPV6=yes 且当前未禁用才要求 v6 行齐全（已有 v6
# 规则本身的 needed 判定在 vpscmd_fw_rule_state 里单独保留）。
vpscmd_ufw_ipv6_cfg_needed() { # ipv6_cfg
  [ "${1:-}" = "yes" ] && ! vpscmd_ipv6_disabled
}
# 落盘/重启类：只认内核缺失跳过，sysctl 不跳；cfg unknown
# 不当 no，一并要求已保存 v6（fail-closed）。
vpscmd_ufw_ipv6_cfg_needed_saved() { # ipv6_cfg
  case "${1:-}" in yes|unknown) ;; *) return 1 ;; esac
  ! vpscmd_ipv6_kernel_disabled
}

# 双栈规则状态：VPSCMD_FW_V4_RC / VPSCMD_FW_V6_RC（口径同
# vpscmd_ufw_rule_exists：0 放行 1 无 2 无法确认 3 DENY 遮蔽）、
# VPSCMD_FW_V6_NEEDED（IPV6=yes 或 active 已有 v6 行时须双栈齐全）、
# VPSCMD_FW_KIND / VPSCMD_FW_TARGET / VPSCMD_FW_FORM（已有规则的
# 动词、原形式与 exact|covering）、VPSCMD_FW_CLASS_V4/_V6 分类、
# VPSCMD_FW_RESTRICTED_KIND_V4/_V6（restricted-only 时的受限动词
# allow|limit|deny|reject，文案区分受限放行与受限拒绝）。
# active 时 v6 看 status 的 (v6) 行；inactive 看 user6.rules
# tuple；IPV6=no 时不要求 v6 规则齐全，但已保存的 v6 tuple
# 恒查（VPSCMD_FW_V6_SAVED_RC）：删除时它残留会在日后改开
# IPV6 时复活，不能只删 v4 就报删净。
VPSCMD_FW_FORM=""; VPSCMD_FW_CLASS_V4="unknown"; VPSCMD_FW_CLASS_V6="unknown"
VPSCMD_FW_RESTRICTED_KIND_V4=""; VPSCMD_FW_RESTRICTED_KIND_V6=""
vpscmd_fw_rule_state() { # <端口> <tcp|udp>
  local port="$1" proto="$2" cfg="unknown" state
  VPSCMD_FW_KIND=""; VPSCMD_FW_TARGET=""; VPSCMD_FW_FORM=""; VPSCMD_FW_V6_NEEDED=0
  VPSCMD_FW_CLASS_V4="unknown"; VPSCMD_FW_CLASS_V6="unknown"
  VPSCMD_FW_RESTRICTED_KIND_V4=""; VPSCMD_FW_RESTRICTED_KIND_V6=""
  vpscmd_ufw_v6_tuple_state "$port" "$proto"; VPSCMD_FW_V6_SAVED_RC=$?
  local _tuple_class="$VPSCMD_V6_TUPLE_CLASS" _tuple_kind="$VPSCMD_V6_TUPLE_KIND"
  local _tuple_target="$VPSCMD_V6_TUPLE_TARGET" _tuple_form="$VPSCMD_V6_TUPLE_FORM"
  VPSCMD_FW_IPV6_CFG="$cfg"
  vpscmd_ufw_rule_exists "$port" "$proto"; VPSCMD_FW_V4_RC=$?
  VPSCMD_FW_CLASS_V4="$VPSCMD_RULE_CLASS"
  if [ "$VPSCMD_FW_CLASS_V4" = "restricted-only" ]; then
    VPSCMD_FW_RESTRICTED_KIND_V4="$VPSCMD_RULE_KIND"
  fi
  if [ "$VPSCMD_FW_V4_RC" -eq 0 ]; then
    VPSCMD_FW_KIND="$VPSCMD_RULE_KIND"; VPSCMD_FW_TARGET="$VPSCMD_RULE_TARGET"
    VPSCMD_FW_FORM="$VPSCMD_RULE_FORM"
  fi
  if declare -F detect_ufw_ipv6_cfg >/dev/null 2>&1; then
    cfg=$(detect_ufw_ipv6_cfg "$(vpscmd_sys_path /etc/default/ufw)")
  fi
  # shellcheck disable=SC2034 # 跨文件状态变量，调用方读取
  VPSCMD_FW_IPV6_CFG="$cfg"
  state=$(vpscmd_ufw_state)
  if [ "$state" = "active" ]; then
    vpscmd_ufw_rule_exists "$port" "$proto" v6only; VPSCMD_FW_V6_RC=$?
    VPSCMD_FW_CLASS_V6="$VPSCMD_RULE_CLASS"
    if [ "$VPSCMD_FW_CLASS_V6" = "restricted-only" ]; then
      VPSCMD_FW_RESTRICTED_KIND_V6="$VPSCMD_RULE_KIND"
    fi
    # active 当前类：cfg yes 当前未禁用、cfg unknown（不当 no）、
    # 或已有 v6 放行/DENY 行，任一成立须双栈齐全
    if vpscmd_ufw_ipv6_cfg_needed "$cfg" \
       || { [ "$cfg" = "unknown" ] && ! vpscmd_ipv6_kernel_disabled; } \
       || [ "$VPSCMD_FW_V6_RC" -eq 0 ] || [ "$VPSCMD_FW_V6_RC" -eq 3 ]; then
      VPSCMD_FW_V6_NEEDED=1
    fi
    if [ "$VPSCMD_FW_V6_RC" -eq 0 ] && [ -z "$VPSCMD_FW_KIND" ]; then
      VPSCMD_FW_KIND="$VPSCMD_RULE_KIND"; VPSCMD_FW_TARGET="$VPSCMD_RULE_TARGET"
      VPSCMD_FW_FORM="$VPSCMD_RULE_FORM"
    elif [ "$VPSCMD_FW_V6_RC" -eq 0 ] && [ "$VPSCMD_RULE_FORM" = "covering" ]; then
      VPSCMD_FW_FORM="covering"
    fi
  elif [ "$state" = "inactive" ]; then
    # inactive 是落盘类：sysctl 不跳、cfg unknown 不当 no；
    # 已保存 v6 放行/DENY 恒 needed（DENY 与 active 同口径
    # fail-closed，cfg no/kernel 也不跳过沉睡 DENY）
    if vpscmd_ufw_ipv6_cfg_needed_saved "$cfg" \
       || [ "$VPSCMD_FW_V6_SAVED_RC" -eq 0 ] || [ "$VPSCMD_FW_V6_SAVED_RC" -eq 3 ]; then
      VPSCMD_FW_V6_NEEDED=1
    fi
    VPSCMD_FW_V6_RC="$VPSCMD_FW_V6_SAVED_RC"
    VPSCMD_FW_CLASS_V6="$_tuple_class"
    if [ "$VPSCMD_FW_CLASS_V6" = "restricted-only" ]; then
      VPSCMD_FW_RESTRICTED_KIND_V6="$_tuple_kind"
    fi
    if [ "$VPSCMD_FW_V6_RC" -eq 0 ] && [ -z "$VPSCMD_FW_KIND" ]; then
      VPSCMD_FW_KIND="$_tuple_kind"; VPSCMD_FW_TARGET="$_tuple_target"
      VPSCMD_FW_FORM="$_tuple_form"
    elif [ "$VPSCMD_FW_V6_RC" -eq 0 ] && [ "$_tuple_form" = "covering" ]; then
      VPSCMD_FW_FORM="covering"
    fi
  else
    VPSCMD_FW_V6_RC=1
  fi
}

# 删除前全表扫描（活查询）：VPSCMD_SCAN_BARE=yes|no|unknown（有无
# 裸端口全来源放行，同时覆盖 TCP+UDP）、VPSCMD_SCAN_COVERING=
# 范围/多端口全来源放行原形式（无则空）。active 查 status 全表，
# inactive 查 show added，另恒查 user6.rules tuple（IPV6 关着时
# 已保存 v6 裸/covering 规则删 v4 后仍残留）。读不到返回 2，
# bare 写 unknown，绝不假报没有。
VPSCMD_SCAN_BARE="unknown"; VPSCMD_SCAN_COVERING=""
vpscmd_ufw_rule_scan() { # <端口> <tcp|udp>
  local port="$1" proto="$2" state out line bare covering f
  VPSCMD_SCAN_BARE="unknown"; VPSCMD_SCAN_COVERING=""
  state=$(vpscmd_ufw_state)
  if [ "$state" = "active" ]; then
    out=$(LC_ALL=C ufw status verbose 2>/dev/null) || return 2
    printf '%s\n' "$out" | grep -q '^Status: active' || return 2
    line=$(printf '%s\n' "$out" | vpscmd_ufw_parse_scan "$port" "$proto" active)
  elif [ "$state" = "inactive" ]; then
    out=$(LC_ALL=C ufw show added 2>/dev/null) || return 2
    line=$(printf '%s\n' "$out" | vpscmd_ufw_parse_scan "$port" "$proto" inactive)
  else
    return 2
  fi
  bare="${line#bare=}"; bare="${bare%% *}"
  covering="${line##*covering=}"
  [ "$covering" = "-" ] && covering=""
  f=$(vpscmd_sys_path /etc/ufw/user6.rules)
  if [ -e "$f" ]; then
    [ -r "$f" ] || return 2
    line=$(vpscmd_ufw_v6_tuple_parse "$f" "$port" "$proto" scan) || return 2
    case "$line" in *"bare=yes"*) bare="yes" ;; esac
    if [ -z "$covering" ]; then
      covering="${line##*covering=}"
      [ "$covering" = "-" ] && covering=""
    fi
  fi
  VPSCMD_SCAN_BARE="$bare"; VPSCMD_SCAN_COVERING="$covering"
  return 0
}

# 补齐/新增放行时实际要跑的规则形式：exact 按原形式（OpenSSH/ssh/
# 裸端口/端口协议）；covering（范围/多端口/Anywhere/(all)）只补
# 本次单端口，绝不按整个范围/多端口补 IPv6 把其他端口一并放行。
vpscmd_ufw_fill_target() { # <端口> <tcp|udp>
  if [ "${VPSCMD_FW_FORM:-}" = "covering" ]; then
    printf '%s/%s\n' "$1" "$2"
  else
    printf '%s\n' "${VPSCMD_FW_TARGET:-$1/$2}"
  fi
}

# 已有全来源放行规则时补齐 IPv6 一侧并复验：按原动词（allow/limit）
# 与 vpscmd_ufw_fill_target 的形式重跑，UFW 只补缺失的一族；
# covering 只补单端口，不补整个范围。
# 返回 0=双栈齐全（或 v6 不归 UFW 管）1=补齐/复验失败或无 v4 放行
# 2=状态无法确认 3=被更靠前 DENY/REJECT 遮蔽。
vpscmd_ufw_ensure_v6() { # <端口> <tcp|udp>
  vpscmd_fw_rule_state "$1" "$2"
  # cfg unknown 入口一致：不当 no 假通过（内核禁用除外）
  if [ "${VPSCMD_FW_IPV6_CFG:-unknown}" = "unknown" ] && ! vpscmd_ipv6_kernel_disabled; then
    return 2
  fi
  if [ "$VPSCMD_FW_V4_RC" -eq 3 ] || { [ "$VPSCMD_FW_V6_NEEDED" -eq 1 ] && [ "$VPSCMD_FW_V6_RC" -eq 3 ]; }; then
    return 3
  fi
  if [ "$VPSCMD_FW_V4_RC" -eq 2 ] || { [ "$VPSCMD_FW_V6_NEEDED" -eq 1 ] && [ "$VPSCMD_FW_V6_RC" -eq 2 ]; }; then
    return 2
  fi
  [ "$VPSCMD_FW_V4_RC" -eq 0 ] || return 1
  if [ "$VPSCMD_FW_V6_NEEDED" -eq 0 ] || [ "$VPSCMD_FW_V6_RC" -eq 0 ]; then
    return 0
  fi
  # v6 已有来源限定：保留限制视为满足，绝不补全来源 allow 扩大
  if [ "${VPSCMD_FW_CLASS_V6:-}" = "restricted-only" ]; then
    echo "IPv6 SSH 已有受限规则（来源/目标限定），按原样保留，不补全来源放行。"
    return 0
  fi
  local verb="${VPSCMD_FW_KIND:-allow}" target
  target=$(vpscmd_ufw_fill_target "$1" "$2")
  ufw "$verb" "$target" >/dev/null 2>&1 </dev/null || return 1
  vpscmd_fw_rule_state "$1" "$2"
  if [ "$VPSCMD_FW_V4_RC" -eq 0 ] && [ "$VPSCMD_FW_V6_RC" -eq 0 ]; then
    return 0
  fi
  return 1
}

# 原子写收尾：临时文件先对齐目标 owner/权限再 rename 覆盖。
# chown 失败但 owner 本已一致（非 root 同用户）可继续，否则中止。
vpscmd_atomic_finish() { # <临时文件> <目标文件>
  if ! chown --reference="$2" "$1" 2>/dev/null; then
    [ "$(stat -c %u:%g "$1" 2>/dev/null)" = "$(stat -c %u:%g "$2" 2>/dev/null)" ] || return 1
  fi
  chmod --reference="$2" "$1" 2>/dev/null || return 1
  mv -f "$1" "$2" 2>/dev/null
}
# 原子 sed：同目录临时文件生成新内容后 rename，保留 owner/权限；
# 目标是软链接时改链接指向的真实文件，链接本身不被顶掉。
# sed 失败原文件不动、临时文件清理。参数：<文件> <sed 参数...>
vpscmd_atomic_sed() {
  local file="$1"; shift
  local target="$file" tmp
  if [ -L "$file" ]; then
    target=$(readlink -f "$file" 2>/dev/null) || return 1
    [ -n "$target" ] || return 1
  fi
  [ -f "$target" ] || return 1
  tmp=$(mktemp "$(dirname "$target")/.vpsdazi-sed.XXXXXX" 2>/dev/null) || return 1
  if sed "$@" "$target" > "$tmp" 2>/dev/null && vpscmd_atomic_finish "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}
# 原子替换为源文件内容（恢复配置用）：同上保留目标 owner/权限/软链接。
vpscmd_atomic_replace() { # <源文件> <目标文件>
  local src="$1" dst="$2" target="$2" tmp
  [ -f "$src" ] || return 1
  if [ -L "$dst" ]; then
    target=$(readlink -f "$dst" 2>/dev/null) || return 1
    [ -n "$target" ] || return 1
  fi
  [ -f "$target" ] || return 1
  tmp=$(mktemp "$(dirname "$target")/.vpsdazi-atomic.XXXXXX" 2>/dev/null) || return 1
  if cat "$src" > "$tmp" 2>/dev/null && vpscmd_atomic_finish "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# 规则增删：$1=allow|delete $2=tcp|udp|both
vpscmd_fw_rule_change() {
  local op="$1" proto="$2" port
  if ! vpscmd_ufw_present; then
    ui_notice "这台机器没有安装 UFW，无法增删规则。本功能不会自动安装。"
    return 0
  fi
  vpscmd_read "端口（1-65535）： " port || return 0
  if ! vpscmd_valid_port "$port"; then
    ui_notice "端口不合法（必须是 1-65535 的数字），没有执行。"
    return 0
  fi
  port=$((10#$port))
  local -a protos=()
  case "$proto" in
    tcp) protos=(tcp) ;; udp) protos=(udp) ;; both) protos=(tcp udp) ;;
  esac
  # cfg unknown 入口一致：开放时双栈无法核对，与启用入口同
  # 口径拦截（内核禁用除外）；删除靠已保存 v6 恒查可继续。
  if [ "$op" = "allow" ] && declare -F detect_ufw_ipv6_cfg >/dev/null 2>&1 \
     && [ "$(detect_ufw_ipv6_cfg "$(vpscmd_sys_path /etc/default/ufw)")" = "unknown" ] \
     && ! vpscmd_ipv6_kernel_disabled; then
    vpscmd_result skipped "无法确认 UFW 的 IPv6 开关（/etc/default/ufw 读不到 IPV6 设置），双栈规则无法核对，没有开放。先手动核对 /etc/default/ufw 的 IPV6 设置再开放。"
    return 0
  fi
  # 防失联：删 SSH 登录端口放行规则。UFW 启用中直接拒绝；
  # 未启用时红色警告+二次确认（启用后同样会锁死）。
  local pre_confirmed=0
  if [ "$op" = "delete" ]; then
    vpscmd_ssh_evidence
    # SSH 端口拿不准时更不能放行删除：删 UDP 也一样，现有规则
    # 可能是裸端口（同时覆盖 TCP 和 UDP），删它会误删 SSH 的
    # TCP 放行，所以不给 UDP 豁免。
    if [ "$VPSCMD_SSH_CONFIDENCE" != "confirmed" ]; then
      if [ "$(vpscmd_ufw_state)" = "active" ]; then
        vpscmd_result skipped "拒绝删除：无法确认 SSH 实际登录端口（核对结果：$VPSCMD_SSH_EVIDENCE），UFW 启用中删 TCP 放行规则可能把自己关在门外。先到「07 SSH、安全与时间」确认 SSH 端口再删。"
        return 0
      fi
      vpscmd_warn_red "无法确认 SSH 实际登录端口，这个端口可能就是登录端口，删掉放行后启用 UFW 会失联。若现有的是裸端口规则，它同时覆盖 TCP 和 UDP，删它会一并删掉 TCP 放行。"
      vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
      vpscmd_confirm "确认删除端口 $port 的放行规则吗？" \
        || { vpscmd_result skipped "用户取消。"; return 0; }
      vpscmd_confirm "再次确认：真的删吗？启用防火墙前必须确认 SSH 放行。" \
        || { vpscmd_result skipped "用户取消。"; return 0; }
      pre_confirmed=1
    else
    case ",$VPSCMD_SSH_PORTS," in
      *",$port,"*)
        if [ "$(vpscmd_ufw_state)" = "active" ]; then
          vpscmd_result skipped "拒绝删除：$port 是 SSH 登录端口，UFW 正在启用，删掉放行规则会把自己关在门外。真要改 SSH 端口，先用一条龙的登录端口设置走双监听+验证流程，或先放行新端口、验证新登录后再删旧规则。"
          return 0
        fi
        vpscmd_warn_red "$port 是 SSH 登录端口。删掉放行规则后，一旦启用 UFW 就会把自己关在门外。若现有的是裸端口规则，它同时覆盖 TCP 和 UDP，删它会一并删掉 TCP 放行。"
        vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
        vpscmd_confirm "确认删除 SSH 端口 $port 的放行规则吗？" \
          || { vpscmd_result skipped "用户取消。"; return 0; }
        vpscmd_confirm "再次确认：真的删吗？启用防火墙前必须重新放行 SSH 端口。" \
          || { vpscmd_result skipped "用户取消。"; return 0; }
        pre_confirmed=1
        ;;
    esac
    fi
  fi
  # 双栈口径：IPV6=yes 时已有 v4 缺 v6 也算未完成（allow 补齐、
  # delete 两族都删净才算删完）；只有 v6 行同样可删。
  local p _bare_warn=0 _bare_unknown=0
  local _restricted_allow_warn=0 _restricted_deny_warn=0 _restricted_other_warn=0
  for p in "${protos[@]}"; do
    vpscmd_fw_rule_state "$port" "$p"
    # restricted-only 区分受限放行/受限拒绝，文案不能混说
    local _rpair _rclass _rkind
    for _rpair in "$VPSCMD_FW_CLASS_V4:$VPSCMD_FW_RESTRICTED_KIND_V4" \
                  "$VPSCMD_FW_CLASS_V6:$VPSCMD_FW_RESTRICTED_KIND_V6"; do
      _rclass="${_rpair%%:*}"; _rkind="${_rpair#*:}"
      [ "$_rclass" = "restricted-only" ] || continue
      case "$_rkind" in
        allow|limit) _restricted_allow_warn=1 ;;
        deny|reject) _restricted_deny_warn=1 ;;
        *) _restricted_other_warn=1 ;;
      esac
    done
    if [ "$op" = "delete" ]; then
      # 全表扫描（不止首匹配）：exact 之后藏着的裸规则/范围多端口
      # covering 规则也要查到。covering 非 exact 拒绝自动删：
      # 删整条会连带其他端口，只能手动处理。
      if vpscmd_ufw_rule_scan "$port" "$p"; then
        [ "$VPSCMD_SCAN_BARE" = "yes" ] && _bare_warn=1
        if [ -n "$VPSCMD_SCAN_COVERING" ]; then
          vpscmd_result skipped "端口 ${port}/${p} 被范围/多端口放行规则「$VPSCMD_SCAN_COVERING」覆盖，它同时管着其他端口，自动删除会连带删掉其他端口的放行，拒绝自动删。先到「现有防火墙规则」确认这条规则的来历，手动删整条或改成单端口规则后再删。"
          return 0
        fi
      else
        _bare_unknown=1
      fi
    fi
    if [ "$VPSCMD_FW_V4_RC" -eq 3 ] || { [ "$VPSCMD_FW_V6_NEEDED" -eq 1 ] && [ "$VPSCMD_FW_V6_RC" -eq 3 ]; }; then
      if [ "$op" = "delete" ]; then
        vpscmd_result skipped "端口 ${port}/${p} 有更靠前的 DENY/REJECT 规则遮蔽（UFW 首匹配为准），放行规则本来就没生效。先到现有规则确认那条拒绝规则的来历，再决定删哪条。"
      else
        vpscmd_result skipped "端口 ${port}/${p} 有更靠前的 DENY/REJECT 规则遮蔽（UFW 首匹配为准），追加放行也不会生效。先到现有规则确认那条拒绝规则的来历，手动删掉后再开放。"
      fi
      return 0
    elif [ "$VPSCMD_FW_V4_RC" -eq 2 ] || { [ "$VPSCMD_FW_V6_NEEDED" -eq 1 ] && [ "$VPSCMD_FW_V6_RC" -eq 2 ]; }; then
      ui_notice "无法确认规则 ${port}/${p} 当前是否存在（UFW 状态读不到），先不操作。"
      return 0
    elif [ "$op" = "allow" ] && [ "$VPSCMD_FW_V4_RC" -eq 0 ] \
         && { [ "$VPSCMD_FW_V6_NEEDED" -eq 0 ] || [ "$VPSCMD_FW_V6_RC" -eq 0 ]; }; then
      echo "规则 ${port}/${p} 已经存在（ALLOW），不用重复添加。"
    elif [ "$op" = "allow" ] && [ "$VPSCMD_FW_V4_RC" -eq 0 ] && [ "$VPSCMD_FW_V6_RC" -eq 1 ]; then
      if [ "$VPSCMD_FW_FORM" = "covering" ]; then
        echo "规则 ${port}/${p} 已有 IPv4 范围/多端口放行但缺 IPv6 放行，将只补单端口 ${port}/${p} 的 IPv6，不补整个范围/多端口。"
      else
        echo "规则 ${port}/${p} 已有 IPv4 放行但缺 IPv6 放行，将按原规则形式补齐 IPv6。"
      fi
    elif [ "$op" = "delete" ] && [ "$VPSCMD_FW_V4_RC" -eq 1 ] && [ "$VPSCMD_FW_V6_SAVED_RC" -eq 0 ]; then
      echo "规则 ${port}/${p} 的 IPv4 放行已无，但 IPv6 已保存规则还残留在 user6.rules（IPV6 开关关着时看不到、也删不掉），改开 IPV6 后再删一次才算删净。"
    elif [ "$op" = "delete" ] && [ "$VPSCMD_FW_V4_RC" -eq 1 ] \
         && { [ "$VPSCMD_FW_V6_NEEDED" -eq 0 ] || [ "$VPSCMD_FW_V6_RC" -eq 1 ]; }; then
      local _rkinds=":$VPSCMD_FW_RESTRICTED_KIND_V4:$VPSCMD_FW_RESTRICTED_KIND_V6:"
      if { case "$_rkinds" in *:allow:*|*:limit:*) true ;; *) false ;; esac; } \
         && { case "$_rkinds" in *:deny:*|*:reject:*) true ;; *) false ;; esac; }; then
        echo "规则 ${port}/${p} 没有全来源放行规则，没有可自动删的；现有受限放行仍对限定来源开放、另有受限拒绝规则，本功能不自动删，请看现有规则手动处理。"
      elif case "$_rkinds" in *:allow:*|*:limit:*) true ;; *) false ;; esac; then
        echo "规则 ${port}/${p} 没有全来源放行规则，没有可自动删的；现有受限放行仍对限定来源开放，本功能不自动删，请看现有规则手动处理。"
      elif case "$_rkinds" in *:deny:*|*:reject:*) true ;; *) false ;; esac; then
        echo "规则 ${port}/${p} 没有全来源放行规则，没有可删的；现有的是受限拒绝规则（只拒绝限定来源/目标，不是放行），请看现有规则手动处理。"
      else
        echo "规则 ${port}/${p} 没有全来源放行规则，没有可删的（限定来源/目标的规则请看现有规则手动处理）。"
      fi
    fi
  done
  # 过滤出真正需要操作的协议
  local -a todo=()
  for p in "${protos[@]}"; do
    vpscmd_fw_rule_state "$port" "$p"
    if [ "$op" = "allow" ] && { [ "$VPSCMD_FW_V4_RC" -eq 1 ] \
         || { [ "$VPSCMD_FW_V6_NEEDED" -eq 1 ] && [ "$VPSCMD_FW_V6_RC" -eq 1 ]; }; }; then
      todo+=("$p")
    fi
    if [ "$op" = "delete" ] && { [ "$VPSCMD_FW_V4_RC" -eq 0 ] || [ "$VPSCMD_FW_V6_SAVED_RC" -eq 0 ] \
         || { [ "$VPSCMD_FW_V6_NEEDED" -eq 1 ] && [ "$VPSCMD_FW_V6_RC" -eq 0 ]; }; }; then
      todo+=("$p")
    fi
  done
  if [ "${#todo[@]}" -eq 0 ]; then
    vpscmd_result skipped "目标状态已经符合，没有需要修改的规则。"
    return 0
  fi
  local verb="开放"
  [ "$op" = "delete" ] && verb="删除放行规则"
  echo "将要${verb}：端口 $port，协议 ${todo[*]}。当前 UFW 状态：$(vpscmd_ufw_state)"
  if [ "$op" = "delete" ] && [ "$_bare_warn" -eq 1 ]; then
    ui_notice "现有的是裸端口规则（$port，不带协议），同时覆盖 TCP 和 UDP；删掉它会一并删掉 TCP 和 UDP 两边的放行，不是只删 ${todo[*]}。"
  fi
  if [ "$op" = "delete" ] && [ "$_bare_unknown" -eq 1 ]; then
    ui_notice "无法确认现有规则里有没有裸端口/范围多端口规则（UFW 状态读不到），删之前请先看「现有防火墙规则」核对；裸规则同时覆盖 TCP 和 UDP。"
  fi
  if [ "$op" = "allow" ] && [ "$_restricted_allow_warn" -eq 1 ]; then
    ui_notice "这个端口现在只有受限放行规则（只允许限定来源/目标）；本次开放会新增全来源放行，等于把来源扩大到所有 IP。只想保留限定来源就取消，不要开放。"
  fi
  if [ "$op" = "allow" ] && [ "$_restricted_deny_warn" -eq 1 ]; then
    ui_notice "这个端口现在有受限拒绝规则（只拒绝限定来源/目标，不是受限放行）；本次开放会新增全来源放行，但排在前面的受限拒绝仍会拦住被拒绝的来源，其他来源将被放行。确认要这样再继续。"
  fi
  if [ "$op" = "allow" ] && [ "$_restricted_other_warn" -eq 1 ]; then
    ui_notice "这个端口现在有限定来源/目标的规则（受限类型无法确认）；本次开放会新增全来源放行。只想保留限定范围就取消，先看现有规则核对。"
  fi
  if [ "$op" = "allow" ]; then
    ui_notice "开放后所有来源都能连这个端口（不限 IP）。只开放你确实要对外提供的服务端口。"
  fi
  if [ "$(vpscmd_ufw_state)" = "inactive" ] && [ "$op" = "allow" ]; then
    ui_notice "UFW 现在没启用，加的规则要等启用后才生效；启用前请先确认 SSH 放行。"
  fi
  if [ "$op" = "allow" ] && declare -F detect_ufw_ipv6_cfg >/dev/null 2>&1 \
     && [ "$(detect_ufw_ipv6_cfg "$(vpscmd_sys_path /etc/default/ufw)")" = "no" ]; then
    ui_notice "UFW 的 IPv6 开关关着（IPV6=no），本次只加 IPv4 规则；以后改开 IPV6 时要再开放一次补 IPv6 放行（启用 UFW 时 SSH 端口会自动补齐）。"
  fi
  if [ "$op" = "allow" ] && vpscmd_ipv6_disabled; then
    if vpscmd_ipv6_kernel_disabled; then
      ui_notice "本机 IPv6 被内核参数禁用，本次只加/验 IPv4 规则；去掉内核禁用后要再开放一次补 IPv6 放行。"
    elif [ "$(vpscmd_ufw_state)" = "inactive" ]; then
      ui_notice "本机 IPv6 当前被 disable_ipv6=1 禁用，UFW 未启用：本次已保存的 IPv6 规则一并补齐落盘，disable_ipv6 恢复并启用 UFW 后生效。"
    else
      ui_notice "本机 IPv6 当前被 disable_ipv6=1 禁用，UFW 已启用：本次只加/验 IPv4 当前规则，disable_ipv6 恢复后要再开放一次补 IPv6 放行。"
    fi
  fi
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  if [ "$pre_confirmed" -eq 0 ]; then
    if [ "$op" = "allow" ]; then
      vpscmd_confirm "确认开放 ${port}（${todo[*]}）吗？开放后所有来源都能连这个端口（不限 IP）" \
        || { vpscmd_result skipped "用户取消。"; return 0; }
    elif [ "$_bare_warn" -eq 1 ]; then
      vpscmd_confirm "确认${verb} ${port}（${todo[*]}）吗？现有裸端口规则同时覆盖 TCP 和 UDP，删它会一并删掉 TCP 放行" \
        || { vpscmd_result skipped "用户取消。"; return 0; }
    else
      vpscmd_confirm "确认${verb} ${port}（${todo[*]}）吗？" \
        || { vpscmd_result skipped "用户取消。"; return 0; }
    fi
  fi
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  # 开放端口是自救动作放行（被拦在门外先加放行才能登录，
  # 加放行不拆安全网）；删除放行仍阻断，防叠加改动被还原。
  if [ "$op" = "allow" ]; then
    if vpscmd_safety_pending_exists; then
      ui_notice "安全网待恢复：开放端口按自救放行，安全网到点仍可能自动还原，不要关当前窗口，开放后尽快新开终端验证登录。"
    fi
  elif ! vpscmd_safety_gate_block; then
    state_mutation_unlock
    vpscmd_result skipped "安全网待恢复，未修改防火墙规则。"
    return 0
  fi
  # 锁内复查 SSH 保护：确认期间状态可能已变（UDP 同样查，裸
  # 规则删 UDP 会连带删掉 TCP 放行）
  if [ "$op" = "delete" ]; then
    vpscmd_ssh_evidence
    if [ "$(vpscmd_ufw_state)" = "active" ]; then
      case ",$VPSCMD_SSH_PORTS," in
        *",$port,"*)
          state_mutation_unlock
          vpscmd_result skipped "拒绝删除：复查发现 $port 是 SSH 登录端口且 UFW 已启用，没有执行。"
          return 0 ;;
      esac
      if [ "$VPSCMD_SSH_CONFIDENCE" != "confirmed" ]; then
        state_mutation_unlock
        vpscmd_result skipped "拒绝删除：复查仍无法确认 SSH 登录端口且 UFW 已启用，没有执行。"
        return 0
      fi
    fi
  fi
  # 锁内复查全表扫描：确认期间新出现 covering/裸规则时，
  # 原确认没覆盖连带影响，停手重新走确认，不自动删。
  if [ "$op" = "delete" ]; then
    for p in "${todo[@]}"; do
      if vpscmd_ufw_rule_scan "$port" "$p"; then
        if [ -n "$VPSCMD_SCAN_COVERING" ]; then
          state_mutation_unlock
          vpscmd_result skipped "复查发现端口 ${port}/${p} 被范围/多端口规则「$VPSCMD_SCAN_COVERING」覆盖，拒绝自动删，没有执行。先看现有规则手动处理。"
          return 0
        fi
        if [ "$VPSCMD_SCAN_BARE" = "yes" ] && [ "$_bare_warn" -eq 0 ] && [ "$pre_confirmed" -eq 0 ]; then
          state_mutation_unlock
          vpscmd_result skipped "复查发现端口 $port 有裸端口规则（同时覆盖 TCP 和 UDP），刚才的确认没包含连带删 TCP 放行，没有执行。重新删除并看清确认文案再确认。"
          return 0
        fi
      fi
    done
  fi
  local ok_list="" fail_list="" _restricted_residual=0
  for p in "${todo[@]}"; do
    # 锁内复查，避免确认期间状态变化导致重复/误删
    vpscmd_fw_rule_state "$port" "$p"
    if [ "$VPSCMD_FW_V4_RC" -eq 3 ] || { [ "$VPSCMD_FW_V6_NEEDED" -eq 1 ] && [ "$VPSCMD_FW_V6_RC" -eq 3 ]; }; then
      # 更靠前 DENY/REJECT 遮蔽：追加 allow 不生效、删 allow 也轮不到，
      # 不执行假操作，如实报失败待人工处理那条拒绝。
      fail_list="$fail_list $p(被更靠前DENY/REJECT遮蔽)"; continue
    fi
    if [ "$VPSCMD_FW_V4_RC" -eq 2 ] || { [ "$VPSCMD_FW_V6_NEEDED" -eq 1 ] && [ "$VPSCMD_FW_V6_RC" -eq 2 ]; }; then
      fail_list="$fail_list $p(状态无法确认)"; continue
    fi
    if [ "$op" = "allow" ]; then
      if [ "$VPSCMD_FW_V4_RC" -eq 0 ] \
         && { [ "$VPSCMD_FW_V6_NEEDED" -eq 0 ] || [ "$VPSCMD_FW_V6_RC" -eq 0 ]; }; then
        ok_list="$ok_list $p(已存在)"; continue
      fi
      # 按原动词补；exact 按原形式（已有 limit/OpenSSH/裸端口不另加
      # allow 端口式），covering 只补单端口不补整个范围/多端口
      local _verb="${VPSCMD_FW_KIND:-allow}" _target
      _target=$(vpscmd_ufw_fill_target "$port" "$p")
      ufw "$_verb" "$_target" >/dev/null 2>&1 </dev/null
      vpscmd_fw_rule_state "$port" "$p"
      if [ "$VPSCMD_FW_V4_RC" -eq 0 ] \
         && { [ "$VPSCMD_FW_V6_NEEDED" -eq 0 ] || [ "$VPSCMD_FW_V6_RC" -eq 0 ]; }; then
        ok_list="$ok_list $p"
      elif [ "$VPSCMD_FW_V4_RC" -eq 2 ] || [ "$VPSCMD_FW_V6_RC" -eq 2 ]; then
        fail_list="$fail_list $p(执行后无法验证)"
      else
        fail_list="$fail_list $p"
      fi
    else
      # 删除按原形式逐条删到双栈都无放行为止：规则可能是
      # OpenSSH/ssh/裸端口/limit，只删 allow 端口式会漏删假报。
      local _tries=0 _done=0
      while [ "$_tries" -lt 8 ]; do
        vpscmd_fw_rule_state "$port" "$p"
        if [ "$VPSCMD_FW_V4_RC" -eq 1 ] && [ "$VPSCMD_FW_V6_SAVED_RC" -ne 0 ] && [ "$VPSCMD_FW_V6_SAVED_RC" -ne 2 ] \
           && { [ "$VPSCMD_FW_V6_NEEDED" -eq 0 ] || [ "$VPSCMD_FW_V6_RC" -eq 1 ]; }; then
          _done=1; break
        fi
        if [ "$VPSCMD_FW_V4_RC" -eq 3 ] || [ "$VPSCMD_FW_V4_RC" -eq 2 ] \
           || { [ "$VPSCMD_FW_V6_NEEDED" -eq 1 ] && { [ "$VPSCMD_FW_V6_RC" -eq 3 ] || [ "$VPSCMD_FW_V6_RC" -eq 2 ]; }; }; then
          break
        fi
        if [ "$VPSCMD_FW_FORM" = "covering" ]; then
          # covering 非 exact：删整条连带其他端口，拒绝自动删
          break
        fi
        local -a _forms=()
        [ -n "$VPSCMD_FW_TARGET" ] && _forms+=("$VPSCMD_FW_TARGET")
        _forms+=("${port}/${p}")
        if [ "$port" -eq 22 ] && [ "$p" = "tcp" ]; then _forms+=(OpenSSH ssh); fi
        _forms+=("$port")
        local _kind="${VPSCMD_FW_KIND:-allow}" _other="limit" _progress=0 _form _v
        [ "$_kind" = "limit" ] && _other="allow"
        for _form in "${_forms[@]}"; do
          for _v in "$_kind" "$_other"; do
            if ufw --force delete "$_v" "$_form" >/dev/null 2>&1 </dev/null; then
              _progress=1; break 2
            fi
          done
        done
        [ "$_progress" -eq 1 ] || break
        _tries=$((_tries + 1))
      done
      vpscmd_fw_rule_state "$port" "$p"
      if [ "$_done" -eq 1 ] || { [ "$VPSCMD_FW_V4_RC" -eq 1 ] && [ "$VPSCMD_FW_V6_SAVED_RC" -ne 0 ] && [ "$VPSCMD_FW_V6_SAVED_RC" -ne 2 ] \
           && { [ "$VPSCMD_FW_V6_NEEDED" -eq 0 ] || [ "$VPSCMD_FW_V6_RC" -eq 1 ]; }; }; then
        ok_list="$ok_list $p"
        # exact 删净后受限放行可能残留：成功文案必须提醒仍开放
        case ":$VPSCMD_FW_RESTRICTED_KIND_V4:$VPSCMD_FW_RESTRICTED_KIND_V6:" in
          *:allow:*|*:limit:*) _restricted_residual=1 ;;
        esac
      elif [ "$VPSCMD_FW_FORM" = "covering" ]; then
        fail_list="$fail_list $p(被范围/多端口规则${VPSCMD_FW_TARGET}覆盖，拒绝自动删，请手动处理)"
      elif [ "$VPSCMD_FW_V6_SAVED_RC" -eq 0 ]; then
        fail_list="$fail_list $p(IPv6已保存规则残留在user6.rules，IPV6开关关着时UFW删不掉，改开IPV6后再删一次)"
      elif [ "$VPSCMD_FW_V4_RC" -eq 2 ] || [ "$VPSCMD_FW_V6_RC" -eq 2 ] || [ "$VPSCMD_FW_V6_SAVED_RC" -eq 2 ]; then
        fail_list="$fail_list $p(执行后无法验证)"
      else
        fail_list="$fail_list $p"
      fi
    fi
  done
  state_mutation_unlock
  local _verb_done="开放" _residual_note=""
  [ "$op" = "delete" ] && _verb_done="删除"
  if [ "$op" = "delete" ] && [ "$_restricted_residual" -eq 1 ]; then
    _residual_note="注意：仍有受限放行规则残留，这个端口仍对限定来源开放（全来源放行已删，受限放行未自动删）；如要彻底关闭，请看现有规则手动删那条受限放行。"
  fi
  if [ -z "$fail_list" ]; then
    vpscmd_result ok "端口 $port 的 ${todo[*]} 放行规则已${_verb_done}，重新读取 UFW 规则验证通过。${_residual_note}"
  elif [ -n "$ok_list" ]; then
    vpscmd_result partial "成功：${ok_list}；失败：${fail_list}。请看现有规则复核。${_residual_note}"
  else
    vpscmd_result fail "端口 $port 的 ${todo[*]} 规则${verb}失败：${fail_list}。"
  fi
}

# Docker 是否可能绕过 UFW：docker 服务在跑或 DOCKER 链存在。
# 输出 yes/no/unknown。绕过意味着发布端口不受 UFW 管，不等于锁 SSH。
vpscmd_docker_bypass() {
  local svc="unknown"
  if vpscmd_have systemctl; then
    local st
    st=$(systemctl is-active docker.service 2>/dev/null | head -n1)
    case "$st" in
      active) echo "yes"; return 0 ;;
      inactive|failed) svc="no" ;;
    esac
  fi
  if vpscmd_have iptables; then
    if iptables -t nat -L DOCKER -n >/dev/null 2>&1; then echo "yes"; return 0; fi
  fi
  if [ "$svc" = "no" ]; then echo "no"; else echo "unknown"; fi
}

# UFW 启用 10 分钟安全网：优先复用 exec 的 _exec_ufw_timed_disable/
# _exec_ufw_timer_cancel（生产加载顺序 exec 在 commands 前）；exec
# 不在场时走等价实现（同 unit 命名/state 文件/回读核验/开机检查），
# 任一环节失败返回非 0，调用方拒绝启用，不裸奔启用。
VPSCMD_UFW_TIMER_UNIT=""
# exec 不在场时的等价 unit 状态：只认明确输出，读不到 unknown。
vpscmd_safety_unit_state() {
  local v
  vpscmd_have systemctl || { echo unknown; return 0; }
  v=$(systemctl is-active "$1" 2>/dev/null | head -n1 | tr -d ' \r')
  case "$v" in active|inactive|failed|activating|deactivating|reloading) echo "$v" ;; *) echo unknown ;; esac
}
# 与 exec 同口径：LoadState=not-found+inactive 确证不存在视为
# 已取消（调度失败没建出 unit 时 stop 必然失败，不把不存在写成
# 待恢复）；读不到 LoadState 不算 gone。
vpscmd_safety_unit_gone() { # unit.timer|unit.service
  local load
  vpscmd_have systemctl || return 1
  load=$(systemctl show -p LoadState --value "$1" 2>/dev/null | head -n1 | tr -d ' \r')
  [ "$load" = "not-found" ] || return 1
  [ "$(vpscmd_safety_unit_state "$1")" = "inactive" ]
}
vpscmd_safety_timer_cancelled_verified() { # unit（不带后缀）
  local _unit="$1" _stop_ok=no _st
  if systemctl stop "${_unit}.timer" >/dev/null 2>&1; then _stop_ok=yes; fi
  if [ "$_stop_ok" != "yes" ] && ! vpscmd_safety_unit_gone "${_unit}.timer"; then
    return 1
  fi
  _st=$(vpscmd_safety_unit_state "${_unit}.timer")
  case "$_st" in
    inactive|failed) ;;
    *) vpscmd_safety_unit_gone "${_unit}.timer" || return 1 ;;
  esac
  _st=$(vpscmd_safety_unit_state "${_unit}.service")
  case "$_st" in
    inactive|failed) ;;
    *) vpscmd_safety_unit_gone "${_unit}.service" || return 1 ;;
  esac
  return 0
}
# arm 中途失败取消刚挂 timer：停+验证 timer/service 都确证未执行
# （gone 算已取消）。调度失败（schedule）与验证不存在（verify）
# 分开裁决同 exec；deadline 用调用方真实到期时刻。状态文件已有
# 其他事务待恢复时绝不覆盖。任一未验证返回 1，调用方明说安全
# 网可能还在，不给裸 stop 指令。
vpscmd_ufw_safety_arm_abort() { # unit [restore_cmd] [deadline] [mode]
  local unit="$1" restore_cmd="${2:-}" deadline="${3:-}" _mode="${4:-state}" ok=1 st f found=0
  : "$_mode"
  vpscmd_safety_timer_cancelled_verified "$unit" || ok=0
  if declare -F state_dir >/dev/null 2>&1; then
    st="$(state_dir)/ufw-disable.state"
    if [ "$ok" -eq 1 ]; then
      # 取消已验证：只删本 unit 的状态，别误删其他待恢复网
      if [ -f "$st" ] && vpscmd_field_no_newline "$unit" && grep -Fxq "unit=$unit" "$st" 2>/dev/null; then
        rm -f "$st" "${st}.fired" "${st}".*.fired 2>/dev/null || ok=0
        [ ! -e "$st" ] || ok=0
      fi
    else
      # 取消未验证：状态必须落盘/保留阻断叠加，绝不留无状态孤儿
      # timer 到点裸还原（gate/doctor/开机检查都要看得见）。
      if [ -f "$st" ] && grep -Fxq "unit=$unit" "$st" 2>/dev/null; then
        :
      elif [ -e "$st" ] || [ -L "$st" ]; then
        # 已有其他事务待恢复状态：不覆盖他人状态
        :
      elif [ -n "$restore_cmd" ] && declare -F state_ensure_dir >/dev/null 2>&1 && state_ensure_dir >/dev/null 2>&1; then
        local _tmp
        _tmp=$(mktemp "$(state_dir)/.safety-state.XXXXXX" 2>/dev/null) || _tmp=""
        if [ -n "$_tmp" ] && printf 'unit=%s\naction=ufw disable\ndeadline_epoch=%s\nrestore_cmd=%s\n' \
            "$unit" "${deadline:-$(( $(date +%s) + 600 ))}" "$restore_cmd" > "$_tmp" 2>/dev/null \
           && chmod 600 "$_tmp" 2>/dev/null && mv "$_tmp" "$st" 2>/dev/null \
           && grep -Fxq "unit=$unit" "$st" 2>/dev/null; then
          vpscmd_ufw_safety_boot_install >/dev/null 2>&1 || true
        else
          [ -n "$_tmp" ] && rm -f "$_tmp"
        fi
      fi
    fi
    for f in "$(state_dir)"/ssh-restore-*.state "$(state_dir)/ufw-disable.state" "$(state_dir)/ufw-ipv6-guard.state"; do
      [ -f "$f" ] && found=1
    done
    if [ "$found" -eq 0 ] && [ "$ok" -eq 1 ]; then
      local unit_file script en
      unit_file=$(vpscmd_sys_path /etc/systemd/system/vpsdazi-safety-check.service)
      script="$(state_dir)/safety-boot-check.sh"
      if [ -e "$unit_file" ] || [ -e "$script" ]; then
        systemctl disable vpsdazi-safety-check.service >/dev/null 2>&1 || ok=0
        rm -f "$unit_file" "$script" 2>/dev/null || ok=0
        systemctl daemon-reload >/dev/null 2>&1 || ok=0
        en=$(systemctl is-enabled vpsdazi-safety-check.service 2>/dev/null | head -n1 | tr -d ' \r')
        [ ! -e "$unit_file" ] && [ ! -e "$script" ] && [ "$en" != "enabled" ] || ok=0
      fi
    fi
  fi
  [ "$ok" -eq 1 ]
}
# 状态文件字段含换行时 grep -Fxq 多行模式会假通过（任一行命中
# 即算整字段命中），落盘后 sed 单行读取也会截断。写入前拒绝
# 含换行/回车的字段，fail-closed，不挂网、不落盘。
vpscmd_field_no_newline() {
  case "$1" in *$'\n'*|*$'\r'*) return 1 ;; *) return 0 ;; esac
}
vpscmd_ufw_safety_arm() {
  VPSCMD_UFW_TIMER_UNIT=""
  if declare -F _exec_ufw_timed_disable >/dev/null 2>&1; then
    _exec_ufw_timed_disable || return $?
    VPSCMD_UFW_TIMER_UNIT="${_EXEC_UFW_TIMER_UNIT:-}"
    [ -n "$VPSCMD_UFW_TIMER_UNIT" ]
    return $?
  fi
  vpscmd_have systemd-run || { echo "警告：没有 systemd-run，无法建立 10 分钟自动关闭安全网。"; return 2; }
  declare -F state_dir >/dev/null 2>&1 && declare -F state_ensure_dir >/dev/null 2>&1 || return 1
  local unit state hist restore_cmd dir deadline tmp
  unit="vpsdazi-ufw-restore-$(TZ=Asia/Shanghai date '+%Y%m%d%H%M%S')-$$"
  dir=$(state_dir); hist="$dir/history.log"
  deadline=$(( $(date +%s) + 600 ))
  # 仅触发时确证 active 才 disable：已 inactive 再 disable 会把
  # 外来默认策略改回 ACCEPT；unknown 不 disable 且核验 unverified。
  restore_cmd="if LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then ufw disable; fi; if LC_ALL=C ufw status 2>/dev/null | grep -q 'Status: inactive'; then _v=verified; rm -f '$dir/ufw-disable.state'; else _v=unverified; fi; printf '%s|ufw|timed-restore-fired|自动关闭 UFW 核验：%s\\n' \"\$(TZ=UTC date '+%Y-%m-%dT%H:%M:%SZ')\" \"\$_v\" >> '$hist' 2>/dev/null || true"
  if ! vpscmd_field_no_newline "$unit" || ! vpscmd_field_no_newline "$dir" \
     || ! vpscmd_field_no_newline "$hist" || ! vpscmd_field_no_newline "$restore_cmd" \
     || ! vpscmd_field_no_newline "$deadline"; then
    echo "警告：安全网状态字段含换行，拒绝写入（回读核验会假通过），没有挂安全网、没有启用。"
    return 1
  fi
  if ! systemd-run --collect --on-active=10min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
    echo "警告：UFW 自动回退调度失败，没有安全网。"
    vpscmd_ufw_safety_arm_abort "$unit" "$restore_cmd" "$deadline" "schedule" || true
    return 1
  fi
  state=$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n1)
  if [ "$state" != "active" ]; then
    echo "警告：UFW 自动回退 timer 注册后验证不存在（状态：${state:-无法确认}），等于没有安全网。"
    vpscmd_ufw_safety_arm_abort "$unit" "$restore_cmd" "$deadline" "verify" || true
    return 1
  fi
  # 状态落盘+回读核验，失败取消 timer 停手（同 exec 口径）
  state_ensure_dir >/dev/null 2>&1 || { if vpscmd_ufw_safety_arm_abort "$unit" "$restore_cmd" "$deadline" "state"; then echo "安全网状态目录不可用，已取消 timer 并验证未执行，没有启用。"; else echo "安全网状态目录不可用，没有启用；取消 timer 未验证，10 分钟后它可能自动关闭一次，不要关窗口，等它触发或确认无误后再重跑（状态可敲 vpsdazi doctor 查看）。"; fi; return 1; }
  tmp=$(mktemp "$dir/.safety-state.XXXXXX" 2>/dev/null) || { if vpscmd_ufw_safety_arm_abort "$unit" "$restore_cmd" "$deadline" "state"; then echo "安全网状态写入失败，已取消 timer 并验证未执行，没有启用。"; else echo "安全网状态写入失败，没有启用；取消 timer 未验证，10 分钟后它可能自动关闭一次，不要关窗口，等它触发或确认无误后再重跑（状态可敲 vpsdazi doctor 查看）。"; fi; return 1; }
  printf 'unit=%s\naction=ufw disable\ndeadline_epoch=%s\nrestore_cmd=%s\n' "$unit" "$deadline" "$restore_cmd" > "$tmp" 2>/dev/null \
    && chmod 600 "$tmp" 2>/dev/null && mv "$tmp" "$dir/ufw-disable.state" 2>/dev/null \
    && grep -Fxq "unit=$unit" "$dir/ufw-disable.state" 2>/dev/null \
    && grep -Fxq "deadline_epoch=$deadline" "$dir/ufw-disable.state" 2>/dev/null \
    && grep -Fxq "restore_cmd=$restore_cmd" "$dir/ufw-disable.state" 2>/dev/null \
    && [ "$(stat -c %a "$dir/ufw-disable.state" 2>/dev/null)" = "600" ] || {
      rm -f "$tmp"
      if vpscmd_ufw_safety_arm_abort "$unit" "$restore_cmd" "$deadline" "state"; then
        echo "安全网状态写入/回读核验失败，已取消 timer 并验证 timer 与恢复 service 都未执行、状态与开机检查已清理，没有启用。"
      else
        echo "安全网状态写入/回读核验失败，没有启用；取消 timer 未验证，10 分钟后它可能自动关闭一次，不要关窗口，等它触发或确认无误后再重跑（状态可敲 vpsdazi doctor 查看，不要只停 timer）。"
      fi
      return 1
    }
  if ! vpscmd_ufw_safety_boot_install; then
    echo "安全网开机检查未验证（重启后自动关闭可能不执行），已停手没有启用。"
    vpscmd_ufw_safety_arm_abort "$unit" "$restore_cmd" "$deadline" "boot" || true
    VPSCMD_UFW_TIMER_UNIT=""
    return 1
  fi
  VPSCMD_UFW_TIMER_UNIT="$unit"
  echo "安全网已启动并验证存在（含开机检查）：10 分钟后会自动关闭 UFW。"
  return 0
}
# 等价开机检查（exec 不在场时）：重启后过 deadline 执行恢复、
# timer 丢失则按剩余时间重挂；写失败/未启用返回 1 明说未验证。
vpscmd_ufw_safety_boot_install() {
  declare -F state_dir >/dev/null 2>&1 || return 1
  local dir script unit_file
  dir=$(state_dir); script="$dir/safety-boot-check.sh"
  unit_file=$(vpscmd_sys_path /etc/systemd/system/vpsdazi-safety-check.service)
  mkdir -p "$dir" "$(dirname "$unit_file")" 2>/dev/null || return 1
  cat > "$script" <<EOS
#!/bin/sh
for st in "$dir"/ssh-restore-*.state "$dir"/ufw-disable.state "$dir"/ufw-ipv6-guard.state; do
  [ -f "\$st" ] || continue
  deadline=\$(sed -n 's/^deadline_epoch=//p' "\$st" | head -1)
  cmd=\$(sed -n 's/^restore_cmd=//p' "\$st" | head -1)
  unit=\$(sed -n 's/^unit=//p' "\$st" | head -1)
  now=\$(date +%s)
  case "\$deadline" in ''|*[!0-9]*) continue ;; esac
  if [ "\$now" -ge "\$deadline" ] && [ -n "\$cmd" ]; then
    sh -c "\$cmd"
  elif [ -n "\$unit" ] && [ -n "\$cmd" ] && command -v systemd-run >/dev/null 2>&1; then
    if [ "\$(systemctl is-active "\$unit.timer" 2>/dev/null)" != "active" ]; then
      remain=\$((deadline - now))
      [ "\$remain" -gt 0 ] && systemd-run --collect --on-active="\${remain}s" --unit="\$unit" /bin/sh -c "\$cmd" >/dev/null 2>&1 || true
    fi
  fi
done
EOS
  chmod 700 "$script" 2>/dev/null || return 1
  [ -s "$script" ] && [ "$(stat -c %a "$script" 2>/dev/null)" = "700" ] || return 1
  cat > "$unit_file" <<EOF
[Unit]
Description=vpsdazi safety-net boot check
After=network.target ufw.service ssh.service sshd.service ssh.socket sshd.socket
[Service]
Type=oneshot
ExecStart=$script
[Install]
WantedBy=multi-user.target
EOF
  [ -s "$unit_file" ] && grep -q "^ExecStart=$script\$" "$unit_file" 2>/dev/null || return 1
  systemctl daemon-reload >/dev/null 2>&1 || return 1
  systemctl enable vpsdazi-safety-check.service >/dev/null 2>&1 || return 1
  [ "$(systemctl is-enabled vpsdazi-safety-check.service 2>/dev/null)" = "enabled" ]
}
vpscmd_ufw_safety_cancel() {
  [ -n "${VPSCMD_UFW_TIMER_UNIT:-}" ] || return 0
  # 生产优先统一入口：按 state 取消，删 state+fired+boot check，
  # 核对恢复 service 未执行。exec 在场绝不走裸停 fallback。
  if declare -F _exec_safety_cancel_state >/dev/null 2>&1 && declare -F state_dir >/dev/null 2>&1 \
     && [ -f "$(state_dir)/ufw-disable.state" ]; then
    if _exec_safety_cancel_state "$(state_dir)/ufw-disable.state"; then
      VPSCMD_UFW_TIMER_UNIT=""
      return 0
    fi
    echo "警告：取消 UFW 自动回退失败或验证未通过（可能已触发、正在恢复或状态读不到），状态文件保留。确认能登录后运行 vpsdazi history 选 7 由程序取消，或等自动关闭后核对；不要只停 timer。" >&2
    return 1
  fi
  if declare -F _exec_ufw_timer_cancel >/dev/null 2>&1; then
    _EXEC_UFW_TIMER_UNIT="$VPSCMD_UFW_TIMER_UNIT"
    _exec_ufw_timer_cancel; local _crc=$?
    [ "$_crc" -eq 0 ] || return "$_crc"
    VPSCMD_UFW_TIMER_UNIT=""
    return 0
  fi
  # exec 不在场等价实现：同统一入口语义，不裸停了事。
  local unit="$VPSCMD_UFW_TIMER_UNIT" st="" svc timer
  declare -F state_dir >/dev/null 2>&1 && st="$(state_dir)/ufw-disable.state"
  svc=$(vpscmd_safety_unit_state "${unit}.service")
  timer=$(vpscmd_safety_unit_state "${unit}.timer")
  if [ "$svc" = "active" ] || [ "$svc" = "activating" ] \
     || { [ -n "$st" ] && [ -e "${st}.${unit}.fired" ] && [ "$timer" != "active" ]; }; then
    echo "警告：自动关闭 UFW 已经触发或正在执行，取消来不及；状态保留，看 vpsdazi doctor / history。" >&2
    return 2
  fi
  if ! vpscmd_safety_timer_cancelled_verified "$unit"; then
    echo "警告：取消 UFW 自动回退失败或未验证（timer $(vpscmd_safety_unit_state "${unit}.timer")、恢复 service $(vpscmd_safety_unit_state "${unit}.service")），timer 可能还在，状态文件保留。确认能登录后运行 vpsdazi history 选 7 由程序取消，或等自动关闭后核对；不要只停 timer。" >&2
    return 1
  fi
  if [ -n "$st" ]; then
    rm -f "$st" "${st}.fired" "${st}".*.fired 2>/dev/null || {
      echo "警告：UFW 安全网状态文件删除失败，状态保留，看 vpsdazi doctor。" >&2; return 1; }
    [ ! -e "$st" ] || { echo "警告：UFW 安全网状态文件仍在，取消未完成。" >&2; return 1; }
    local _f
    for _f in "${st}.fired" "${st}".*.fired; do
      if [ -e "$_f" ] || [ -L "$_f" ]; then
        echo "警告：UFW 安全网触发标记仍在，取消未完成。" >&2; return 1
      fi
    done
  fi
  VPSCMD_UFW_TIMER_UNIT=""
  # 无其他安全网时清 boot check 并验证；清不掉算取消未完成
  if declare -F state_dir >/dev/null 2>&1; then
    local _st2 _found=0 unit_file script en
    for _st2 in "$(state_dir)"/ssh-restore-*.state "$(state_dir)/ufw-disable.state" "$(state_dir)/ufw-ipv6-guard.state"; do
      [ -f "$_st2" ] && _found=1
    done
    if [ "$_found" -eq 0 ]; then
      unit_file=$(vpscmd_sys_path /etc/systemd/system/vpsdazi-safety-check.service)
      script="$(state_dir)/safety-boot-check.sh"
      if [ -e "$unit_file" ] || [ -e "$script" ]; then
        if ! systemctl disable vpsdazi-safety-check.service >/dev/null 2>&1 \
           || ! rm -f "$unit_file" "$script" 2>/dev/null \
           || ! systemctl daemon-reload >/dev/null 2>&1; then
          echo "警告：开机检查服务清理未验证，状态可敲 vpsdazi doctor 查看；不要手动删 unit 后当已取消。" >&2
          return 1
        fi
        en=$(systemctl is-enabled vpsdazi-safety-check.service 2>/dev/null | head -n1 | tr -d ' \r')
        if [ -e "$unit_file" ] || [ -e "$script" ] || [ "$en" = "enabled" ]; then
          echo "警告：开机检查服务清理未验证，状态可敲 vpsdazi doctor 查看。" >&2
          return 1
        fi
      fi
    fi
  fi
  return 0
}

# 新终端登录证据：快照时刻后 journal 里有 Accepted（socket 会话标识
# 一并覆盖，同 exec 口径）；exec 证据函数在场时优先用它（含同源核对）。
VPSCMD_UFW_SNAPSHOT_EPOCH=""
# 当前 SSH 已建立连接对端（本地端口在 $1 集合内），组合证据用
vpscmd_ssh_peers() { # ports
  vpscmd_have ss || return 1
  local out
  out=$(ss -tnH state established 2>/dev/null) || return 1
  [ -n "$out" ] || { echo ""; return 0; }
  printf '%s\n' "$out" | awk -v ports=",$1," '
    { lp=""; pp=""; for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/){lp=pp; pp=$i}
      n=split(lp,a,":"); port=a[n];
      if (lp!="" && index(ports, "," port ",") > 0) print pp }' | sort -u | paste -sd, -
}
vpscmd_ufw_second_conn_evidence() { # ports
  if declare -F _exec_ssh_second_conn_evidence >/dev/null 2>&1; then
    _exec_ssh_second_conn_evidence "$1"
    return 0
  fi
  # 组合证据：快照后出现落目标端口的新 TCP，且同来源 IP 有
  # Accepted 记录（目标账户），缺一不算；读不到 unknown。
  [ -n "${VPSCMD_UFW_SNAPSHOT_EPOCH:-}" ] && vpscmd_have journalctl || { echo unknown; return 0; }
  local now p ip new_ips="" target="${SUDO_USER:-root}"
  now=$(vpscmd_ssh_peers "$1") || { echo unknown; return 0; }
  [ "${VPSCMD_UFW_PEERS_BEFORE-unknown}" = "unknown" ] && { echo unknown; return 0; }
  local old_ifs="${IFS-$' \t\n'}"; IFS=','
  # shellcheck disable=SC2206
  local -a arr=($now)
  IFS="$old_ifs"
  for p in "${arr[@]}"; do
    [ -n "$p" ] || continue
    case ",$VPSCMD_UFW_PEERS_BEFORE," in
      *",$p,"*) ;;
      *) ip=$(printf '%s' "$p" | sed 's/:[0-9]*$//;s/^\[//;s/\]$//')
         [ -n "$ip" ] && new_ips="${new_ips:+$new_ips,}$ip" ;;
    esac
  done
  [ -n "$new_ips" ] || { echo no; return 0; }
  if journalctl --since "@$VPSCMD_UFW_SNAPSHOT_EPOCH" --no-pager \
      _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service \
      + _SYSTEMD_UNIT=ssh.socket + _SYSTEMD_UNIT=sshd.socket \
      + SYSLOG_IDENTIFIER=sshd-session + SYSLOG_IDENTIFIER=sshd-auth \
      + SYSLOG_IDENTIFIER=sshd 2>/dev/null | awk -v ips=",$new_ips," -v user="$target" '
      { for(i=1;i<=NF;i++) if($i=="Accepted" && $(i+2)=="for" && $(i+3)==user && $(i+4)=="from" && index(ips, "," $(i+5) ",")>0) found=1 }
      END { exit !found }'; then
    echo yes
  else
    echo no
  fi
}

# IPV6 配置恢复：备份内容原子写回（保留 owner/权限/软链接）并
# 回读验证 IPV6=no。$1=文件 $2=备份
vpscmd_ufw_ipv6_restore() {
  [ -n "${2:-}" ] && [ -f "$2" ] || return 1
  vpscmd_atomic_replace "$2" "$1" || return 1
  [ "$(detect_ufw_ipv6_cfg "$1")" = "no" ]
}
# UFW 开机自启状态：只读验证（enabled/disabled/masked/.../unknown）。
# 自启失败（尤其 masked）绝不自动 unmask，只如实报告降级。
vpscmd_ufw_boot_state() {
  vpscmd_have systemctl || { echo unknown; return 0; }
  local v
  v=$(systemctl is-enabled ufw 2>/dev/null | head -n1 | tr -d ' \r')
  case "$v" in
    enabled|disabled|masked|static|indirect|generated|transient|alias|not-found) echo "$v" ;;
    *) echo unknown ;;
  esac
}
# 自启未验证通过时的人话说明（已 enabled 时输出空）
vpscmd_ufw_boot_note() {
  local b
  b=$(vpscmd_ufw_boot_state)
  [ "$b" = "enabled" ] && return 0
  printf '但开机自启未验证通过（systemctl is-enabled ufw 为 %s），重启后 UFW 可能不会自动启用；本功能不会自动 unmask 或改自启，请手动核对 systemctl is-enabled ufw 后自行处理。' "$b"
}
# 启用 UFW：最高风险。SSH 端口/放行规则/默认策略/双栈任一无法可靠
# 确认就拒绝；不 reset、不改默认策略。云安全组不在本机控制内，明说。
vpscmd_fw_ufw_enable() {
  if ! vpscmd_ufw_present; then
    ui_notice "这台机器没有安装 UFW，无法启用。本功能不会自动安装。"
    return 0
  fi
  local state
  state=$(vpscmd_ufw_state)
  if [ "$state" = "active" ]; then
    echo "UFW 已经启用（重新查询状态为已启用），不用重复启用。"
    local _cfg0; _cfg0=$(detect_ufw_ipv6_cfg "$(vpscmd_sys_path /etc/default/ufw)")
    if [ "$_cfg0" = "unknown" ] && ! vpscmd_ipv6_kernel_disabled; then
      ui_notice "警告：无法确认 UFW 的 IPv6 开关（/etc/default/ufw 读不到 IPV6 设置），IPv6 放行无法核对，不当双栈齐全；手动核对 /etc/default/ufw 与 ufw status numbered。"
    elif [ "$_cfg0" = "yes" ] && vpscmd_ipv6_disabled && ! vpscmd_ipv6_kernel_disabled; then
      ui_notice "注意：本机 IPv6 当前被 disable_ipv6=1 禁用，本次只核对 IPv4 当前状态；已保存 IPv6 规则须齐全，disable_ipv6 恢复后重新核对双栈。"
    fi
    local _jump0; _jump0=$(detect_ufw_input_jump_state "$(vpscmd_ufw_ipv6_cfg_needed "$_cfg0" && echo both || { [ "$_cfg0" = "unknown" ] && ! vpscmd_ipv6_kernel_disabled && echo both || echo v4; })")
    if [ "$_jump0" != "ok" ]; then
      ui_notice "严重警告：UFW 显示已启用，但 INPUT 跳转链核验未通过（$_jump0），status 的放行行可能不被遍历、入站可能全断或不设防。不要关当前窗口，手动核对 iptables -S INPUT（须有 -j ufw-before-input）与 ip6tables -S INPUT（须有 -j ufw6-before-input）。"
    fi
    local _boot_note0
    _boot_note0=$(vpscmd_ufw_boot_note)
    if [ -n "$_boot_note0" ]; then
      ui_notice "警告：UFW 当前已启用，$_boot_note0"
    fi
    ufw status verbose 2>/dev/null | head -n 20
    return 0
  fi
  if [ "$state" != "inactive" ]; then
    vpscmd_result skipped "UFW 当前状态无法确认（读不到 Status），为防把自己关在门外，不启用。"
    return 0
  fi
  # 遗留安全网待恢复就重启用：state 在即待恢复，timer inactive/
  # 查不到/deadline 过期都不叠加、不删 state。旧网可能到点关掉
  # 这次启用，新状态也会覆盖旧 unit 记录。
  if declare -F state_dir >/dev/null 2>&1 && { [ -f "$(state_dir)/ufw-disable.state" ] || [ -L "$(state_dir)/ufw-disable.state" ]; }; then
    local _leftover_unit _leftover_deadline _leftover_now
    _leftover_unit=$(sed -n 's/^unit=//p' "$(state_dir)/ufw-disable.state" 2>/dev/null | head -n1)
    _leftover_deadline=$(sed -n 's/^deadline_epoch=//p' "$(state_dir)/ufw-disable.state" 2>/dev/null | head -n1)
    _leftover_now=$(date +%s)
    case "$_leftover_deadline" in
      ''|*[!0-9]*) _leftover_deadline="恢复时刻无法确认" ;;
      *) if [ "$_leftover_now" -ge "$_leftover_deadline" ]; then _leftover_deadline="已过恢复时刻，可能已自动关闭或正在关闭"; else _leftover_deadline="约 $(( (_leftover_deadline - _leftover_now + 59) / 60 )) 分钟后自动关闭"; fi ;;
    esac
    vpscmd_result skipped "上次启用的 10 分钟安全网仍待恢复（${_leftover_unit:-未知定时器}，$_leftover_deadline），现在叠加启用可能被它自动关闭。确认能登录后运行 vpsdazi history 选 7 由程序取消旧网，或等它自动关闭并核对后再回来启用；不要只停 timer。"
    return 0
  fi
  # 外来默认策略守卫（与一条龙共用 helper）：UFW 未启用但
  # iptables/ip6tables INPUT/FORWARD/OUTPUT 已是 DROP/REJECT（或读不到）
  # 时停手，启用后回滚/安全网 disable 会把默认策略改回 ACCEPT。
  detect_ufw_foreign_policy_state inactive >/dev/null
  if [ "$DETECT_UFW_POLICY_STATE" != "ok" ]; then
    vpscmd_result skipped "$DETECT_UFW_POLICY_DETAIL"
    return 0
  fi
  # 1) SSH 实际端口：必须多类证据一致
  vpscmd_ssh_evidence
  vpscmd_ssh_port_display
  if [ "$VPSCMD_SSH_CONFIDENCE" != "confirmed" ] || [ "$VPSCMD_SSH_PORTS" = "unknown" ]; then
    vpscmd_result skipped "SSH 实际端口无法可靠确认（核对信息不足或互相冲突），禁止启用 UFW。先核对 sshd 配置与监听，再回来启用。"
    return 0
  fi
  # 2) 现有规则与默认策略
  local default_in
  default_in=$(vpscmd_ufw_default_in)
  if [ "$default_in" = "unknown" ]; then
    vpscmd_result skipped "无法确认 UFW 默认入站策略（/etc/default/ufw 读不到），禁止启用（本功能不擅自改默认策略）。"
    return 0
  fi
  echo "默认入站策略：$default_in（启用时不改它）"
  echo "已保存规则（启用后生效）："
  ufw show added 2>/dev/null | head -n 30
  # 3) 每个 SSH 端口必须有 TCP 放行规则；IPv6 启用时还要 v6 规则
  local ipv6_cfg="unknown" ufw_default_file
  ufw_default_file=$(vpscmd_sys_path /etc/default/ufw)
  ipv6_cfg=$(detect_ufw_ipv6_cfg "$ufw_default_file")
  local -a ports=()
  IFS=, read -ra ports <<< "$VPSCMD_SSH_PORTS"
  local p exists missing=""
  for p in "${ports[@]}"; do
    vpscmd_ufw_rule_exists "$p" tcp; exists=$?
    if [ "$exists" -eq 3 ]; then
      vpscmd_result skipped "SSH 端口 ${p}/tcp 被更靠前的 DENY/REJECT 规则遮蔽（首匹配为准），启用会失联，禁止启用。先处理那条拒绝规则。"
      return 0
    fi
    if [ "$exists" -eq 2 ]; then
      vpscmd_result skipped "SSH 端口 ${p}/tcp 的放行规则读不到（UFW 状态/已保存规则无法确认），读不到不等于无规则，禁止启用。先手动 ufw show added / ufw status 核对。"
      return 0
    fi
    if [ "$exists" -ne 0 ]; then missing="$missing ${p}/tcp"; fi
    # before/after.rules 里的手工 DROP 同样能锁死，查到就拒绝
    local rf
    for rf in /etc/ufw/before.rules /etc/ufw/after.rules /etc/ufw/before6.rules /etc/ufw/after6.rules; do
      local rpath; rpath=$(vpscmd_sys_path "$rf")
      if [ -f "$rpath" ] && grep -Eq -- "--dport[ =]${p}([[:space:]]|$).*-j (DROP|REJECT)" "$rpath"; then
        vpscmd_result skipped "$rf 里有针对 SSH 端口 $p 的 DROP/REJECT 手工规则，启用可能失联，禁止启用。先核对该文件。"
        return 0
      fi
    done
  done
  if [ "$ipv6_cfg" = "unknown" ]; then
    vpscmd_result skipped "无法确认 UFW 的 IPv6 开关（/etc/default/ufw 读不到 IPV6 设置），双栈规则无法核对，禁止启用。"
    return 0
  fi
  if [ -n "$missing" ]; then
    vpscmd_result skipped "SSH 放行规则不完整，缺少：${missing}。先到「开放 TCP 端口」把 SSH 端口放行，再启用；现在启用可能把自己关在门外。"
    return 0
  fi
  # IPV6=no + 有全局 IPv6：确认+加锁之后才改开（取消真不改）；
  # 这里只记待办并在确认文案里明说，启用失败恢复原配置。
  local _need_ipv6_fix=0 _ipv6_fix_skipped=0 _ipv6_bak=""
  if [ "$ipv6_cfg" = "no" ] && detect_has_global_ipv6; then
    if vpscmd_ipv6_kernel_disabled; then
      echo "注意：本机 IPv6 被内核参数禁用，UFW 的 IPV6 开关关着（IPV6=no）：不改开，只启用并核对 IPv4；去掉内核禁用后须改开 IPV6 并核对双栈。"
    elif vpscmd_ipv6_disabled; then
      # disabled guard：sysctl 禁用时不自动改开，结果标 partial
      _ipv6_fix_skipped=1
      echo "注意：本机 IPv6 当前被 disable_ipv6=1 禁用，UFW 的 IPV6 开关关着（IPV6=no）：不改开，只启用并核对 IPv4；disable_ipv6 恢复后 IPv6 可能裸奔，须重新运行改开并核对双栈，本次标部分成功。"
    else
      _need_ipv6_fix=1
      echo "注意：UFW 的 IPv6 开关现在关着（IPV6=no）但本机有全局 IPv6；确认启用后会先备份再改开、启用前补齐 SSH 的 IPv6 放行并复验，补不齐就不启用并恢复原配置。取消则不改。"
    fi
  fi
  echo "SSH 放行已确认：端口 $VPSCMD_SSH_PORTS 的 TCP 规则存在（IPv6 开关：$ipv6_cfg）。"
  # 4) Docker 绕过评估
  local docker_state
  docker_state=$(vpscmd_docker_bypass)
  case "$docker_state" in
    yes) ui_notice "检测到 Docker 在运行：Docker 发布的端口可能绕过 UFW，启用 UFW 不等于管住了 Docker 端口。" ;;
    unknown) ui_notice "无法确认 Docker 是否在运行；如果在用 Docker，它的发布端口可能绕过 UFW。" ;;
    no) echo "未检测到 Docker 运行（服务未激活且无 DOCKER 链）。" ;;
  esac
  ui_notice "云厂商安全组是另一道门，本机看不到也管不了；启用后请另开一个终端验证新 SSH 登录，不要关当前窗口。"
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  local _ipv6_note=""
  if [ "$_need_ipv6_fix" -eq 1 ]; then
    _ipv6_note="；并把 IPV6 开关改开（先备份）、启用前补齐 SSH 的 IPv6 放行并复验，补不齐不启用并恢复原配置"
  elif [ "$_ipv6_fix_skipped" -eq 1 ]; then
    _ipv6_note="；本机 disable_ipv6=1，不改开 IPV6 开关，只启用并核对 IPv4，结果标部分成功，disable_ipv6 恢复后须重新改开核对双栈"
  elif [ "$ipv6_cfg" = "yes" ] && vpscmd_ipv6_kernel_disabled; then
    _ipv6_note="；本机 IPv6 被内核参数禁用，只启用并核对 IPv4，不补 IPv6 放行"
  elif [ "$ipv6_cfg" = "yes" ] && vpscmd_ipv6_disabled; then
    _ipv6_note="；本机 disable_ipv6=1，启用前补齐 SSH 已保存的 IPv6 放行并复验、启用后核对 IPv6 行与跳转，补不齐不启用"
  elif [ "$ipv6_cfg" = "yes" ]; then
    _ipv6_note="；启用前核对 SSH 的 IPv6 放行，缺失先补齐复验，补不齐不启用"
  elif [ "$ipv6_cfg" = "no" ]; then
    _ipv6_note="；IPV6 开关关着（IPV6=no），只启用并核对 IPv4"
  fi
  vpscmd_confirm "确认启用 UFW 吗？SSH 端口 $VPSCMD_SSH_PORTS 已放行，其他没放行的入站会被默认策略处理$_ipv6_note；启用前先挂 10 分钟安全网（自动关闭 UFW），新终端验证登录后才保留" \
    || { vpscmd_result skipped "用户取消。"; return 0; }
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  if ! vpscmd_safety_gate_block; then
    state_mutation_unlock
    if declare -F state_dir >/dev/null 2>&1 && { [ -f "$(state_dir)/ufw-disable.state" ] || [ -L "$(state_dir)/ufw-disable.state" ]; }; then
      vpscmd_result skipped "复查发现遗留的 10 分钟安全网仍待恢复，没有叠加启用。确认能登录后运行 vpsdazi history 选 7 由程序取消旧网，或等它自动关闭并核对后再回来启用；不要只停 timer。"
    else
      vpscmd_result skipped "安全网待恢复，未启用 UFW。"
    fi
    return 0
  fi
  # 锁内复查 UFW 仍未启用且无遗留安全网：确认期间若已被别人
  # 启用，再挂 10 分钟自动关闭安全网会把原有 UFW 关掉；遗留
  # state 出现同样不能叠加。任一变化停手，不挂网不启用。
  if [ "$(vpscmd_ufw_state)" != "inactive" ]; then
    state_mutation_unlock
    vpscmd_result skipped "复查时 UFW 已不是未启用状态（可能确认期间已被启用或状态读不到），没有挂安全网、没有重复启用，避免安全网把原有 UFW 自动关闭。先手动 ufw status 核对。"
    return 0
  fi
  if declare -F state_dir >/dev/null 2>&1 && { [ -f "$(state_dir)/ufw-disable.state" ] || [ -L "$(state_dir)/ufw-disable.state" ]; }; then
    state_mutation_unlock
    vpscmd_result skipped "复查发现遗留的 10 分钟安全网仍待恢复，没有叠加启用。确认能登录后运行 vpsdazi history 选 7 由程序取消旧网，或等它自动关闭并核对后再回来启用；不要只停 timer。"
    return 0
  fi
  # 锁内复查 SSH 证据与放行，防确认期间被改；端口集合变了就中止
  local ports_before="$VPSCMD_SSH_PORTS"
  vpscmd_ssh_evidence
  local recheck_ok=1
  if [ "$VPSCMD_SSH_CONFIDENCE" != "confirmed" ]; then recheck_ok=0; fi
  if [ "$VPSCMD_SSH_PORTS" != "$ports_before" ]; then recheck_ok=0; fi
  for p in "${ports[@]}"; do
    vpscmd_ufw_rule_exists "$p" tcp || recheck_ok=0
  done
  if [ "$recheck_ok" -ne 1 ]; then
    state_mutation_unlock
    vpscmd_result skipped "复查时 SSH 端口或放行规则已变化/无法确认，没有启用。"
    return 0
  fi
  # 确认+加锁+复查都过了，才改 IPV6 配置（备份后改，失败不启用）；
  # 执行时复查 disabled guard，确认期间被禁用则不改开标 partial
  if [ "$_need_ipv6_fix" -eq 1 ] && vpscmd_ipv6_disabled; then
    _need_ipv6_fix=0
    vpscmd_ipv6_kernel_disabled || _ipv6_fix_skipped=1
    echo "复查发现本机 IPv6 当前禁用，不改开 IPV6 开关，只启用并核对 IPv4。"
  fi
  if [ "$_need_ipv6_fix" -eq 1 ]; then
    _ipv6_bak="${ufw_default_file}.bak-vpsdazi-$(date +%Y%m%d%H%M%S)"
    if cp -p "$ufw_default_file" "$_ipv6_bak" 2>/dev/null && vpscmd_atomic_sed "$ufw_default_file" -E 's/^[[:space:]]*IPV6[[:space:]]*=.*/IPV6=yes/' && [ "$(detect_ufw_ipv6_cfg "$ufw_default_file")" = "yes" ]; then
      ipv6_cfg="yes"
      echo "已把 UFW 的 IPV6 开关改开（旧文件备份 $_ipv6_bak），启用前补齐并复验双栈规则。"
    else
      # 改一半失败也要恢复原配置，不留半改状态
      vpscmd_ufw_ipv6_restore "$ufw_default_file" "$_ipv6_bak" || true
      state_mutation_unlock
      vpscmd_result skipped "IPV6 开关改开失败，已恢复原配置，拦截不启用 UFW（防 IPv6 入站裸奔）。手动改 /etc/default/ufw 的 IPV6=yes 后再启用。"
      return 0
    fi
  fi
  # 启用前补齐 SSH 双栈（IPV6 改开、或已开但缺 v6 规则同类）：
  # 按原规则形式重跑 allow/limit 只补 v6 一侧，未启用时以
  # user6.rules tuple 复验。补不齐/复验不过就中止并恢复 IPV6
  # 配置——此时安全网尚未挂、UFW 未启用，不存在先拆安全网；
  # 启用后仍再查一次 v6 行，缺失保留安全网（见下方 partial）。
  local _v6_fail=""
  for p in "${ports[@]}"; do
    vpscmd_ufw_ensure_v6 "$p" tcp || _v6_fail="$_v6_fail ${p}/tcp"
  done
  if [ -n "$_v6_fail" ]; then
    local _restore_note0=""
    if [ "$_need_ipv6_fix" -eq 1 ]; then
      if vpscmd_ufw_ipv6_restore "$ufw_default_file" "$_ipv6_bak"; then _restore_note0="IPV6 配置已恢复原样（IPV6=no）。"; else _restore_note0="警告：IPV6 配置恢复未验证，备份在 $_ipv6_bak，请手动核对 /etc/default/ufw。"; fi
    fi
    state_mutation_unlock
    vpscmd_result skipped "SSH 的 IPv6 放行补齐/复验失败（${_v6_fail}），没有启用 UFW。${_restore_note0}先手动核对 ufw show added 与 /etc/ufw/user6.rules，补好 SSH 双栈放行再启用。"
    return 0
  fi
  # 挂网前再复查一次仍未启用、无遗留 state（补 v6 期间外部
  # 可能已启用；此时挂自动关闭网会关掉别人的 UFW），并复查外来
  # 默认策略（确认/补 v6 期间 policy 可能刚被改成 DROP）。
  detect_ufw_foreign_policy_state inactive >/dev/null
  if [ "$DETECT_UFW_POLICY_STATE" != "ok" ]; then
    local _restore_note4=""
    if [ "$_need_ipv6_fix" -eq 1 ]; then
      if vpscmd_ufw_ipv6_restore "$ufw_default_file" "$_ipv6_bak"; then _restore_note4="IPV6 配置已恢复原样。"; else _restore_note4="警告：IPV6 配置恢复未验证，备份在 $_ipv6_bak，请手动核对 /etc/default/ufw。"; fi
    fi
    state_mutation_unlock
    vpscmd_result skipped "挂安全网前复查外来默认策略未通过，没有挂网、没有启用。$DETECT_UFW_POLICY_DETAIL。${_restore_note4}"
    return 0
  fi
  if [ "$(vpscmd_ufw_state)" != "inactive" ] \
     || { declare -F state_dir >/dev/null 2>&1 && { [ -f "$(state_dir)/ufw-disable.state" ] || [ -L "$(state_dir)/ufw-disable.state" ] || [ -f "$(state_dir)/ufw-ipv6-guard.state" ] || [ -L "$(state_dir)/ufw-ipv6-guard.state" ]; }; }; then
    local _restore_note3=""
    if [ "$_need_ipv6_fix" -eq 1 ]; then
      if vpscmd_ufw_ipv6_restore "$ufw_default_file" "$_ipv6_bak"; then _restore_note3="IPV6 配置已恢复原样。"; else _restore_note3="警告：IPV6 配置恢复未验证，备份在 $_ipv6_bak，请手动核对 /etc/default/ufw。"; fi
    fi
    state_mutation_unlock
    vpscmd_result skipped "挂安全网前复查发现 UFW 状态已变化或遗留安全网出现，没有挂网、没有启用，避免安全网关闭原有 UFW。${_restore_note3}先手动 ufw status 核对。"
    return 0
  fi
  # 安全网先行（锁内）：挂不上/状态落盘失败就不启用，不裸奔。
  # 快照在启用前拍，第二连接证据只认快照后的新登录。
  # 锁内已复查 inactive：显式置原状态为 no 再挂网，exec 的
  # timed_disable 据此生成真关闭的恢复命令；残留的 yes/unknown
  # 会让安全网只核验不关闭，等于假网。
  _EXEC_UFW_WAS_ACTIVE=no
  VPSCMD_UFW_SNAPSHOT_EPOCH=$(date +%s)
  if declare -F _exec_ssh_snapshot_peers >/dev/null 2>&1; then
    _exec_ssh_snapshot_peers "$ports_before"
  else
    VPSCMD_UFW_PEERS_BEFORE=$(vpscmd_ssh_peers "$ports_before") || VPSCMD_UFW_PEERS_BEFORE="unknown"
  fi
  if ! vpscmd_ufw_safety_arm; then
    local _restore_note=""
    if [ "$_need_ipv6_fix" -eq 1 ]; then
      if vpscmd_ufw_ipv6_restore "$ufw_default_file" "$_ipv6_bak"; then _restore_note="IPV6 配置已恢复原样。"; else _restore_note="警告：IPV6 配置恢复未验证，备份在 $_ipv6_bak，请手动核对 /etc/default/ufw。"; fi
    fi
    state_mutation_unlock
    vpscmd_result skipped "没有可信的 10 分钟自动关闭安全网，拒绝启用 UFW；${_restore_note}先确认云控制台救援可用再人工启用。"
    return 0
  fi
  local rc=0 _boot_note=""
  # 开机自启只尝试 enable 并在启用后只读验证；失败（如 masked）
  # 绝不自动 unmask，结果如实降级说明（见下方 partial）。
  systemctl enable ufw >/dev/null 2>&1 || true
  ufw --force enable >/dev/null 2>&1 </dev/null || rc=$?
  state=$(vpscmd_ufw_state)
  _boot_note=$(vpscmd_ufw_boot_note)
  if [ "$state" = "active" ]; then
    local v6_missing=""
    # 启用成功是重启类：sysctl 不跳 v6 行/跳转，只认内核缺失
    if vpscmd_ufw_ipv6_cfg_needed_saved "$ipv6_cfg"; then
      for p in "${ports[@]}"; do
        # 裸端口 (v6) 行同样算 IPv6 放行；首匹配 DENY 遮蔽不算
        if ! vpscmd_ufw_rule_exists "$p" tcp v6only && [ "${VPSCMD_RULE_CLASS:-}" != "restricted-only" ]; then
          v6_missing="$v6_missing ${p}/tcp(v6)"
        fi
      done
    fi
    if [ -n "$v6_missing" ]; then
      state_mutation_unlock
      vpscmd_result partial "UFW 已启用，但 SSH 的 IPv6 放行行缺失：${v6_missing}。经 IPv6 登录可能失联，不要关当前窗口；10 分钟安全网保留（会自动关闭 UFW），先在本窗口补放行并验证，确认保留后运行 vpsdazi history 选 7 由程序取消安全网（不要只停 timer）。${_boot_note}"
      ufw status verbose 2>/dev/null | head -n 20
      return 0
    fi
    # INPUT 跳转核验：status active+ALLOW 行不证明规则被遍历
    # （手动删跳转后 enable 不补跳转，真机实测）；缺失/读不到保留
    # 安全网标 partial，不靠新连接假验证后取消安全网。
    local _jump_st; _jump_st=$(detect_ufw_input_jump_state "$(vpscmd_ufw_ipv6_cfg_needed_saved "$ipv6_cfg" && echo both || echo v4)")
    if [ "$_jump_st" != "ok" ]; then
      state_mutation_unlock
      vpscmd_result partial "UFW 显示已启用，但 INPUT 跳转链核验未通过（$_jump_st），status 的放行行可能不被遍历。不要关当前窗口；10 分钟安全网保留（会自动关闭 UFW），先手动核对 iptables -S INPUT（须有 -j ufw-before-input）与 ip6tables -S INPUT（须有 -j ufw6-before-input），跳转恢复并验证新连接后运行 vpsdazi history 选 7 由程序取消安全网（不要只停 timer）。${_boot_note}"
      ufw status verbose 2>/dev/null | head -n 20
      return 0
    fi
    # 启用+本机核验（双栈放行/INPUT 跳转）都过了、提示新连接前
    # 重拍连接快照：只认提示之后的新登录，启用前/启用期间的连接
    # 不充数（同 exec 异常路径口径）。
    VPSCMD_UFW_SNAPSHOT_EPOCH=$(date +%s)
    if declare -F _exec_ssh_snapshot_peers >/dev/null 2>&1; then
      _exec_ssh_snapshot_peers "$ports_before"
    else
      VPSCMD_UFW_PEERS_BEFORE=$(vpscmd_ssh_peers "$ports_before") || VPSCMD_UFW_PEERS_BEFORE="unknown"
    fi
    if vpscmd_ufw_ipv6_cfg_needed_saved "$ipv6_cfg"; then
      echo "UFW 已启用，重新查询状态为已启用，SSH 双栈放行已核对（IPv6 受限规则按原样保留）。"
    else
      echo "UFW 已启用，重新查询状态为已启用，SSH IPv4 放行行齐全（IPv6 未验：$([ "$ipv6_cfg" = "no" ] && echo 'IPV6 开关关着' || echo '本机 IPv6 被内核参数禁用')）。"
    fi
    echo "另外开一个终端新建 SSH 连接验证还能登录（现有连接不断不算验证，不要关当前窗口）。"
    echo "注意：配了 ControlMaster 连接复用时请用 ssh -o ControlMaster=no 新开连接，复用旧连接不算新的登录核对。"
    local _ans="" _try=0 _ev=""
    while [ "$_try" -lt 3 ]; do
      _try=$((_try + 1))
      ui_prompt "新终端验证成功请输入 1（回车=不确认，10 分钟后自动关闭 UFW 还原）："
      IFS= read -r _ans || _ans=""
      if [ "$_ans" = "1" ] || [ "$_ans" = "verified" ]; then
        _ev=$(vpscmd_ufw_second_conn_evidence "$ports_before")
        if [ "$_ev" = "yes" ]; then
          if vpscmd_ufw_safety_cancel; then
            state_mutation_unlock
            if [ -n "$_boot_note" ] || [ "$_ipv6_fix_skipped" -eq 1 ]; then
              # 登录已验证、安全网已取消不保留；自启未过或
              # disable_ipv6=1 未改开 IPV6 只降级如实报告。
              vpscmd_result partial "UFW 已启用且新终端登录验证通过，自动关闭安全网已取消并验证 timer 已停，UFW 正式保留。$([ "$_ipv6_fix_skipped" -eq 1 ] && echo '但 disable_ipv6=1 时未改开 IPV6 开关，只核对了 IPv4，disable_ipv6 恢复后须重新改开并核对双栈。')$_boot_note"
            else
              vpscmd_result ok "UFW 已启用且新终端登录验证通过（程序已核对到新会话），自动关闭安全网已取消并验证 timer 已停，开机自启已验证，UFW 正式保留。"
            fi
          else
            state_mutation_unlock
            vpscmd_result unknown "UFW 已启用且新终端验证通过，但取消自动关闭安全网未确认，10 分钟后可能自动关闭；确认能登录后运行 vpsdazi history 选 7 由程序取消安全网（不要只停 timer）。"
          fi
          ufw status verbose 2>/dev/null | head -n 20
          return 0
        fi
        echo "程序没核对到新的 SSH 登录（核对结果：$_ev），光输入 1 不算数，不取消安全网。保持新终端连着再输入 1 重试（第 $_try/3 次）。"
        _ans="retry"
        continue
      fi
      break
    done
    state_mutation_unlock
    vpscmd_result unknown "UFW 已启用但新终端登录还没核对通过（核对结果：${_ev:-未声明}），10 分钟安全网保留、到时自动关闭 UFW。确认新连接能登录后运行 vpsdazi history 选 7 由程序取消安全网（不要只停 timer）。${_boot_note}"
    ufw status verbose 2>/dev/null | head -n 20
  elif [ "$state" = "unknown" ]; then
    state_mutation_unlock
    vpscmd_result unknown "已执行启用（退出码 $rc），但重新查询不到状态，10 分钟安全网保留（会自动关闭 UFW）${_ipv6_note:+；IPV6 开关已改开且未恢复（状态不明不乱改，备份在 $_ipv6_bak）}；请手动 ufw status verbose 复核，不要关当前 SSH 窗口。${_boot_note}"
  else
    # 启用没成功：仅当前 active 才 disable（已 inactive 再 disable
    # 会把外来默认策略改回 ACCEPT），验证未启用后取消安全网；
    # 状态 unknown 不 disable、留网兜底。
    local _fail_disabled=no
    if [ "$(vpscmd_ufw_state)" = "active" ]; then
      ufw disable >/dev/null 2>&1 </dev/null || true
      _fail_disabled=yes
    fi
    if [ "$(vpscmd_ufw_state)" = "inactive" ]; then
      vpscmd_ufw_safety_cancel || true
      local _restore_note2=""
      if [ "$_need_ipv6_fix" -eq 1 ]; then
        if vpscmd_ufw_ipv6_restore "$ufw_default_file" "$_ipv6_bak"; then _restore_note2="IPV6 配置已恢复原样（IPV6=no）。"; else _restore_note2="警告：IPV6 配置恢复未验证，备份在 $_ipv6_bak，请手动核对 /etc/default/ufw。"; fi
      fi
      state_mutation_unlock
      vpscmd_result fail "启用后状态为 $(vpscmd_zh_state "$state")（退出码 $rc），UFW 没有成功启用，$([ "$_fail_disabled" = "yes" ] && echo 已关闭并验证未启用 || echo 本来就未启用、未执行 disable 并已验证未启用)，安全网已取消。$_restore_note2"
    else
      state_mutation_unlock
      vpscmd_result unknown "启用后状态为 $(vpscmd_zh_state "$state")（退出码 $rc）且未启用未验证（状态读不到时未执行 disable，避免误改原有默认策略），10 分钟安全网保留（仅当前 active 时才自动关闭 UFW），不要关当前 SSH 窗口，先手动 ufw status 复核。"
    fi
  fi
}

vpscmd_fw_ufw_disable() {
  if ! vpscmd_ufw_present; then
    ui_notice "这台机器没有安装 UFW，无需关闭。"
    return 0
  fi
  local state
  state=$(vpscmd_ufw_state)
  if [ "$state" = "inactive" ]; then
    echo "UFW 已经是关闭状态（重新查询为未启用）。"
    return 0
  fi
  if [ "$state" != "active" ]; then
    vpscmd_result skipped "UFW 当前状态无法确认，先不操作，手动 ufw status 复核。"
    return 0
  fi
  ui_notice "关闭 UFW 后，本机防火墙不再拦截入站连接，所有监听端口都直接暴露（云安全组仍在）。"
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  vpscmd_confirm "确认关闭 UFW 吗？" || { vpscmd_result skipped "用户取消。"; return 0; }
  vpscmd_confirm "再次确认：真的要关闭防火墙吗？" || { vpscmd_result skipped "用户取消。"; return 0; }
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  if ! vpscmd_safety_gate_block; then
    state_mutation_unlock
    vpscmd_result skipped "安全网待恢复，未关闭 UFW。"
    return 0
  fi
  local rc=0
  ufw disable >/dev/null 2>&1 </dev/null || rc=$?
  state=$(vpscmd_ufw_state)
  state_mutation_unlock
  if [ "$state" = "inactive" ]; then
    vpscmd_result ok "UFW 已关闭，重新查询状态为未启用。规则保留，重新启用时还在。"
  elif [ "$state" = "unknown" ]; then
    vpscmd_result unknown "已执行关闭（退出码 $rc），但重新查询不到状态，请手动复核。"
  else
    vpscmd_result fail "关闭后状态仍为 $(vpscmd_zh_state "$state")（退出码 $rc）。"
  fi
}

# ---------- 03 服务器状态 ----------
vpscmd_sys_basic() {
  ui_section "服务器基本信息"
  local os_pretty="无法确认" f
  f=$(vpscmd_sys_path /etc/os-release)
  if [ -f "$f" ]; then
    os_pretty=$(detect_os_release_value "$f" PRETTY_NAME)
    [ -n "$os_pretty" ] || os_pretty="无法确认"
  fi
  echo "系统：$os_pretty"
  echo "内核：$(uname -r 2>/dev/null || echo 无法确认)（$(uname -m 2>/dev/null || echo 无法确认)）"
  local cpu_model="无法确认" cpuinfo
  cpuinfo=$(vpscmd_sys_path /proc/cpuinfo)
  if [ -f "$cpuinfo" ]; then
    cpu_model=$(sed -n 's/^model name[[:space:]]*: //p' "$cpuinfo" | head -n1)
    [ -n "$cpu_model" ] || cpu_model="无法确认（/proc/cpuinfo 无 model name）"
  fi
  echo "CPU：$cpu_model"
  echo "核心数：$(nproc 2>/dev/null || echo 无法确认)"
  local meminfo mem_total="无法确认" swap_total="无法确认"
  meminfo=$(vpscmd_sys_path /proc/meminfo)
  if [ -f "$meminfo" ]; then
    mem_total=$(awk '/^MemTotal:/{printf "%.1f GB", $2/1048576}' "$meminfo")
    swap_total=$(awk '/^SwapTotal:/{printf "%.1f GB", $2/1048576}' "$meminfo")
  fi
  echo "内存：$mem_total"
  echo "Swap：$swap_total"
  if vpscmd_have df; then
    echo "磁盘（根分区）：$(df -h / 2>/dev/null | awk 'NR==2{print "总 "$2"，已用 "$3"（"$5"），可用 "$4}')"
  else
    echo "磁盘：无法确认（缺少 df）"
  fi
  echo "主机名：$(hostname 2>/dev/null || echo 无法确认)"
  local up="无法确认" upfile
  upfile=$(vpscmd_sys_path /proc/uptime)
  if [ -f "$upfile" ]; then
    up=$(awk '{s=int($1); printf "%d 天 %d 小时 %d 分", s/86400, (s%86400)/3600, (s%3600)/60}' "$upfile")
  fi
  echo "运行时间：$up"
}

vpscmd_sys_cpu_load() {
  ui_section "CPU 和系统负载"
  local f
  f=$(vpscmd_sys_path /proc/loadavg)
  if [ -f "$f" ]; then
    awk '{printf "负载（1/5/15 分钟）：%s / %s / %s\n", $1, $2, $3}' "$f"
    echo "核心数：$(nproc 2>/dev/null || echo 无法确认)（负载长期高于核心数说明 CPU 排队）"
  else
    ui_notice "无法读取 /proc/loadavg，负载无法确认。"
  fi
  if vpscmd_have uptime; then uptime; fi
}

vpscmd_sys_memory() {
  ui_section "内存使用情况"
  if vpscmd_have free; then
    free -h
  else
    local f
    f=$(vpscmd_sys_path /proc/meminfo)
    if [ -f "$f" ]; then grep -E '^(MemTotal|MemAvailable|MemFree|Buffers|Cached):' "$f";
    else ui_notice "无法获取内存信息（free 缺失且 /proc/meminfo 读不到）。"; fi
  fi
}

vpscmd_sys_swap() {
  ui_section "Swap 使用情况"
  if declare -F tool_term_explain_once >/dev/null 2>&1; then tool_term_explain_once swap || true; fi
  local f
  f=$(vpscmd_sys_path /proc/swaps)
  if [ -f "$f" ]; then
    if [ "$(wc -l < "$f")" -gt 1 ]; then
      cat "$f"
    else
      echo "没有启用 Swap（/proc/swaps 只有表头）。"
    fi
  else
    ui_notice "无法读取 /proc/swaps，Swap 状态无法确认。"
  fi
  if vpscmd_have free; then free -h | grep -i swap; fi
}

vpscmd_sys_disk() {
  ui_section "磁盘空间使用情况"
  if vpscmd_have df; then
    df -hT -x tmpfs -x devtmpfs 2>/dev/null || df -h
  else
    ui_notice "缺少 df，无法查看磁盘空间。"
  fi
}

vpscmd_sys_top_cpu() {
  ui_section "CPU 占用较高的进程（只展示，不结束进程）"
  if vpscmd_have ps; then
    ps aux --sort=-%cpu 2>/dev/null | head -n 11 || ui_notice "无法获取进程列表。"
  else
    ui_notice "缺少 ps，无法查看进程。"
  fi
}

vpscmd_sys_top_mem() {
  ui_section "内存占用较高的进程（只展示，不结束进程）"
  if vpscmd_have ps; then
    ps aux --sort=-%mem 2>/dev/null | head -n 11 || ui_notice "无法获取进程列表。"
  else
    ui_notice "缺少 ps，无法查看进程。"
  fi
}

# /proc/net/dev 快照：输出 "网卡 接收字节 发送字节" 每行一个
vpscmd_traffic_snapshot() {
  local f
  f=$(vpscmd_sys_path /proc/net/dev)
  [ -f "$f" ] || return 1
  awk -F: 'NR>2 {gsub(/ /,"",$1); split($2,a," "); print $1, a[1], a[9]}' "$f"
}

vpscmd_traffic_once() { # 采样一次速率并显示；返回 0 成功
  local interval="${VPSCMD_TRAFFIC_INTERVAL:-1}"
  case "$interval" in ''|*[!0-9.]*) interval=1 ;; esac
  awk -v v="$interval" 'BEGIN{exit !(v>0)}' 2>/dev/null || interval=1
  local before after
  before=$(vpscmd_traffic_snapshot) || { ui_notice "无法读取 /proc/net/dev，流量无法确认。"; return 1; }
  sleep "$interval"
  after=$(vpscmd_traffic_snapshot) || { ui_notice "采样期间 /proc/net/dev 读不到，流量无法确认。"; return 1; }
  local tmp
  tmp=$(mktemp) || { ui_notice "无法创建临时文件，流量无法确认。"; return 1; }
  printf '%s\n' "$before" > "$tmp"
  awk -v iv="$interval" '
    FNR==NR { rx[$1]=$2; tx[$1]=$3; seen[$1]=1; next }
    {
      if (!($1 in seen)) { printf "  %s：采样期间新出现，速率无法确认\n", $1; next }
      drx=$2-rx[$1]; dtx=$3-tx[$1]
      if (drx<0 || dtx<0) {
        printf "  %s：计数器回绕或接口重置，本次速率无法确认（累计接收 %.1f MB，发送 %.1f MB）\n", $1, $2/1048576, $3/1048576
      } else {
        printf "  %s：下载 %.1f KB/s，上传 %.1f KB/s（累计接收 %.1f MB，发送 %.1f MB）\n", $1, drx/iv/1024, dtx/iv/1024, $2/1048576, $3/1048576
      }
      delete seen[$1]
    }
    END { for (i in seen) printf "  %s：采样期间消失，速率无法确认\n", i }
  ' "$tmp" <(printf '%s\n' "$after")
  rm -f "$tmp"
  return 0
}

vpscmd_sys_traffic() {
  if ! vpscmd_is_tty; then
    ui_section "实时网络流量（分网卡，速率与累计分开）"
    vpscmd_traffic_once
    return 0
  fi
  VPSCMD_TRAFFIC_STOP=0
  # 保存进入前的 INT trap（菜单的 ':' 或调用方自己的），退出原样恢复，
  # 不硬编码覆盖——单独调用时不能把 Ctrl+C 永久变成忽略。
  local _prev_trap
  _prev_trap=$(trap -p INT)
  trap 'VPSCMD_TRAFFIC_STOP=1' INT
  # 原地重绘：标题/提醒只打一次，每帧把光标移回帧首逐行覆盖
  # （行尾清残留），不清屏、不每秒追加整块刷屏。哑终端退回追加。
  ui_section "实时网络流量（每秒刷新，原地更新）"
  ui_notice "按 Ctrl+C 返回菜单。"
  local _frame="" _lines=0 _n=0 _redraw=1
  [ "${TERM:-}" = "dumb" ] && _redraw=0
  while [ "$VPSCMD_TRAFFIC_STOP" -eq 0 ]; do
    _frame=$(VPSCMD_TRAFFIC_INTERVAL=1 vpscmd_traffic_once) || break
    [ "$VPSCMD_TRAFFIC_STOP" -eq 0 ] || break
    if [ "$_redraw" -eq 1 ] && [ "$_lines" -gt 0 ]; then
      printf '\033[%dA' "$_lines"
    fi
    _n=0
    while IFS= read -r _line; do
      if [ "$_redraw" -eq 1 ]; then printf '%s\033[K\n' "$_line"; else printf '%s\n' "$_line"; fi
      _n=$((_n + 1))
    done <<EOF
$_frame
EOF
    # 网卡数变少时清掉上一帧多出的旧行，再把光标停回帧尾
    if [ "$_redraw" -eq 1 ] && [ "$_lines" -gt "$_n" ]; then
      local _extra=$((_lines - _n)) _i
      for ((_i=0; _i<_extra; _i++)); do printf '\033[K\n'; done
      printf '\033[%dA' "$_extra"
    fi
    _lines=$_n
  done
  if [ -n "$_prev_trap" ]; then eval "$_prev_trap"; else trap - INT; fi
  echo "已停止流量刷新。"
}

# ---------- 04 网络检测 ----------
vpscmd_net_ping() {
  local host
  vpscmd_read "要 Ping 的 IP 或域名： " host || return 0
  if ! vpscmd_valid_host "$host"; then
    ui_notice "地址不合法（请输入 IP 或域名），没有执行。"
    return 0
  fi
  if ! vpscmd_have ping; then
    ui_notice "缺少 ping 命令，无法检测。本功能不会自动安装。"
    return 0
  fi
  local -a args=(-c 4 -W 2)
  case "$host" in *:*) args=(-6 "${args[@]}") ;; esac
  echo "Ping $host（4 次，每次最多等 2 秒）…"
  if timeout 15 ping "${args[@]}" -- "$host"; then
    echo "Ping 通：对方回应了 ICMP。"
  else
    ui_notice "Ping 不通或超时。注意：很多服务器禁用 Ping，Ping 失败不代表网站打不开，可再用「测试网站是否可以访问」确认。"
  fi
}

vpscmd_net_dns() {
  local domain
  vpscmd_read "要查询的域名： " domain || return 0
  if ! vpscmd_valid_hostname "$domain"; then
    ui_notice "域名不合法，没有执行。"
    return 0
  fi
  if vpscmd_have dig; then
    echo "DNS 记录查询（dig，超时 3 秒）："
    local a aaaa
    a=$(timeout 8 dig +short +time=3 +tries=1 A "$domain" 2>/dev/null) || a=""
    aaaa=$(timeout 8 dig +short +time=3 +tries=1 AAAA "$domain" 2>/dev/null) || aaaa=""
    if [ -n "$a" ]; then echo "A 记录："; printf '%s\n' "$a" | sed 's/^/  /';
    else echo "A 记录：没有查到（无记录或查询超时，无法区分）。"; fi
    if [ -n "$aaaa" ]; then echo "AAAA 记录："; printf '%s\n' "$aaaa" | sed 's/^/  /';
    else echo "AAAA 记录：没有查到（无记录或查询超时，无法区分）。"; fi
  elif vpscmd_have nslookup; then
    echo "DNS 记录查询（nslookup，超时 8 秒）："
    timeout 8 nslookup "$domain" 2>/dev/null || ui_notice "查询失败或超时，无法确认该域名解析。"
  elif vpscmd_have getent; then
    ui_notice "没有 dig/nslookup，下面是系统解析结果（走 NSS，可能读 /etc/hosts），不是 DNS 记录查询。"
    local out
    out=$(timeout 8 getent hosts "$domain" 2>/dev/null) || out=""
    if [ -n "$out" ]; then printf '%s\n' "$out"; else ui_notice "系统解析不到 $domain。"; fi
  else
    ui_notice "缺少 dig/nslookup/getent，无法查询解析。本功能不会自动安装。"
  fi
}

# HTTP 状态码分类文案（curl/wget 一致）：能连上对方并拿到状态码，
# 就不是「访问失败」；2xx/3xx 可访问，4xx 对方拒绝/不存在，5xx 对方故障。
vpscmd_http_classify() { # $1=状态码 $2=耗时说明(可空)
  case "$1" in
    2??) echo "网站可以访问：HTTP $1（成功）${2:+，$2}" ;;
    3??) echo "网站可以访问：HTTP $1（重定向，浏览器会跳到新地址）${2:+，$2}" ;;
    401|403) ui_notice "能连上对方服务器，但对方拒绝访问：HTTP $1（需要登录或无权限）。网络是通的，是对方不让看。" ;;
    404) ui_notice "能连上对方服务器，但页面不存在：HTTP 404。网络是通的，检查网址路径有没有写错。" ;;
    4??) ui_notice "能连上对方服务器，但请求被拒：HTTP $1。网络是通的，看对方提示处理。" ;;
    5??) ui_notice "能连上对方服务器，但对方出故障：HTTP $1。不是你的网络问题，稍后再试。" ;;
    *) ui_notice "拿到 HTTP 状态码 $1，无法归类，请结合浏览器实际打开结果判断。" ;;
  esac
}
vpscmd_net_website() {
  local url
  vpscmd_read "网站地址（http:// 或 https:// 开头）： " url || return 0
  if ! vpscmd_valid_url "$url"; then
    ui_notice "网址不合法（须以 http:// 或 https:// 开头），没有执行。"
    return 0
  fi
  if vpscmd_have curl; then
    local result rc code
    result=$(curl -sS -o /dev/null -m 10 -w '%{http_code} %{time_total}' -- "$url" 2>&1)
    rc=$?
    code=$(printf '%s' "$result" | awk '{print $1}')
    case "$code" in [0-9][0-9][0-9]) [ "$code" != "000" ] && { vpscmd_http_classify "$code" "总耗时 $(printf '%s' "$result" | awk '{print $2}') 秒"; return 0; } ;; esac
    ui_notice "访问失败（curl 退出码 $rc）：$result"
    ui_notice "没拿到 HTTP 状态码：可能是域名解析、连接、TLS 证书或对方服务器问题；Ping 通不等于网站能打开，反之亦然。"
  elif vpscmd_have wget; then
    local wout wrc wcode
    wout=$(timeout 15 wget -S --spider --timeout=10 --tries=1 -- "$url" 2>&1); wrc=$?
    wcode=$(printf '%s\n' "$wout" | sed -n 's/.*HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' | tail -n1)
    case "$wcode" in [0-9][0-9][0-9]) vpscmd_http_classify "$wcode" ""; return 0 ;; esac
    ui_notice "访问失败或超时（wget 退出码 $wrc），没拿到 HTTP 状态码，无法确认是网络还是对方服务器问题。"
  else
    ui_notice "缺少 curl/wget，无法测试网站。本功能不会自动安装。"
  fi
}

vpscmd_net_tcp() {
  local host port
  vpscmd_read "目标 IP 或域名： " host || return 0
  if ! vpscmd_valid_host "$host"; then
    ui_notice "地址不合法，没有执行。"
    return 0
  fi
  vpscmd_read "TCP 端口（1-65535）： " port || return 0
  if ! vpscmd_valid_port "$port"; then
    ui_notice "端口不合法（必须是 1-65535 的数字），没有执行。"
    return 0
  fi
  port=$((10#$port))
  echo "测试 TCP 连接 $host:$port（最多等 5 秒）…"
  # 参数走位置参数传递，不拼接用户输入进命令字符串
  # shellcheck disable=SC2016 # $1/$2 是位置参数，故意单引号防注入
  if timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; then
    echo "TCP 端口通：$host:$port 能建立连接。"
  else
    ui_notice "TCP 连接失败或超时：对方没监听、防火墙拦截或网络不通都可能。注意这测的是 TCP，不是 UDP。"
  fi
}

vpscmd_net_ip_stack() {
  ui_section "IPv4 / IPv6 网络连接"
  local v4_addr="" v6_addr=""
  if vpscmd_have ip; then
    v4_addr=$(ip -4 addr show scope global 2>/dev/null | awk '/inet /{print $2}' | head -n 3)
    v6_addr=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6 /{print $2}' | grep -v '^fd' | grep -v '^fc' | head -n 3)
  fi
  if [ -n "$v4_addr" ]; then
    echo "IPv4 地址：$(printf '%s' "$v4_addr" | tr '\n' ' ')"
  else
    echo "IPv4 地址：没查到全局地址（无法确认是未配置还是查询失败）。"
  fi
  if vpscmd_have ping && timeout 8 ping -4 -c 2 -W 2 1.1.1.1 >/dev/null 2>&1; then
    echo "IPv4 连通：能 Ping 通 1.1.1.1。"
  else
    ui_notice "IPv4 连通无法确认：Ping 1.1.1.1 失败或超时（ICMP 可能被禁，不等于 IPv4 不通）。"
  fi
  if [ -n "$v6_addr" ]; then
    echo "IPv6 地址：$(printf '%s' "$v6_addr" | tr '\n' ' ')"
    if vpscmd_have ping && timeout 8 ping -6 -c 2 -W 2 2606:4700:4700::1111 >/dev/null 2>&1; then
      echo "IPv6 连通：能 Ping 通公共 IPv6 DNS 地址。"
    else
      ui_notice "IPv6 已配置但连通无法确认：Ping 失败或超时（ICMPv6 可能被禁，不等于 IPv6 不通）。"
    fi
  else
    echo "IPv6：没有查到全局 IPv6 地址。没有 IPv6 配置不算网络故障，很多 VPS 只有 IPv4。"
  fi
}

vpscmd_net_public_ip() {
  ui_section "VPS 公网 IP"
  if ! vpscmd_have curl && ! vpscmd_have wget; then
    ui_notice "缺少 curl/wget，无法查询公网 IP。本功能不会自动安装。"
    return 0
  fi
  # 只在用户主动选本项时请求。主方案 Cloudflare trace，失败才用 ipify
  # 备选；HTTPS+超时；返回严格校验合法 IP 且与请求族一致；标注来源。
  local fam ip source
  for fam in 4 6; do
    ip=""; source=""
    local raw=""
    if vpscmd_have curl; then
      raw=$(curl -"$fam" -fsS --connect-timeout 3 -m 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null) || raw=""
    else
      raw=$(timeout 8 wget -qO- --timeout=5 --inet${fam}-only --tries=1 "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null) || raw=""
    fi
    if [ -n "$raw" ]; then
      ip=$(printf '%s\n' "$raw" | sed -n 's/^ip=//p' | head -n1 | tr -d '\r')
      source="Cloudflare"
    fi
    if [ "$fam" = "4" ] && ! vpscmd_valid_ipv4 "$ip"; then ip=""; fi
    if [ "$fam" = "6" ] && ! vpscmd_valid_ipv6 "$ip"; then ip=""; fi
    if [ -z "$ip" ]; then
      local url="https://api.ipify.org"
      [ "$fam" = "6" ] && url="https://api6.ipify.org"
      if vpscmd_have curl; then
        ip=$(curl -"$fam" -fsS --connect-timeout 3 -m 5 -- "$url" 2>/dev/null) || ip=""
      else
        ip=$(timeout 8 wget -qO- --timeout=5 --inet${fam}-only --tries=1 -- "$url" 2>/dev/null) || ip=""
      fi
      ip=$(printf '%s' "$ip" | tr -d ' \r\n')
      source="ipify"
      if [ "$fam" = "4" ] && ! vpscmd_valid_ipv4 "$ip"; then ip=""; fi
      if [ "$fam" = "6" ] && ! vpscmd_valid_ipv6 "$ip"; then ip=""; fi
    fi
    if [ -n "$ip" ]; then
      echo "公网 IPv${fam}：$ip（来源 $source）"
    elif [ "$fam" = "6" ]; then
      echo "公网 IPv6：无法获取（可能没有 IPv6 出口，或查询超时；没有 IPv6 不算故障）。"
    else
      ui_notice "公网 IPv4 无法获取（Cloudflare 与 ipify 都失败或超时），不影响其他功能。"
    fi
  done
  if vpscmd_have ip; then
    local local_addr
    local_addr=$(ip -brief addr show scope global 2>/dev/null | awk '{print $1": "$3}' | head -n 4)
    if [ -n "$local_addr" ]; then
      echo "本机网卡地址（不等于公网 IP，NAT 后面会不同）："
      printf '%s\n' "$local_addr" | sed 's/^/  /'
    fi
  fi
}

# ---------- 05 软件管理（APT/dpkg）----------
vpscmd_apt_present() { vpscmd_have apt-get && vpscmd_have dpkg-query; }

# APT 锁占用检测：fuser 查锁文件，退而查 apt/dpkg 进程。
# 返回 0=被占用 1=空闲 2=无法确认。绝不删锁文件、不杀进程。
vpscmd_apt_busy() {
  local lock
  if vpscmd_have fuser; then
    for lock in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/cache/apt/archives/lock; do
      local path
      path=$(vpscmd_sys_path "$lock")
      if [ -e "$path" ] && fuser "$path" >/dev/null 2>&1; then
        return 0
      fi
    done
    return 1
  fi
  if vpscmd_have pgrep; then
    if pgrep -x apt-get >/dev/null 2>&1 || pgrep -x dpkg >/dev/null 2>&1 \
       || pgrep -x apt >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi
  return 2
}

vpscmd_apt_guard() { # 修改类 APT 操作前置：工具存在+锁空闲
  if ! vpscmd_apt_present; then
    ui_notice "缺少 apt-get/dpkg-query，软件管理不可用（仅支持 APT/dpkg 系统）。"
    return 1
  fi
  local busy
  vpscmd_apt_busy; busy=$?
  if [ "$busy" -eq 0 ]; then
    ui_notice "软件包管理器正被别的进程占用（可能在自动更新）。等它结束再试，不要删锁文件、不要杀进程。"
    return 1
  fi
  if [ "$busy" -eq 2 ]; then
    ui_notice "无法确认 APT 锁状态（缺 fuser/pgrep），为安全先不操作。"
    return 1
  fi
  return 0
}

vpscmd_pkg_installed() { # $1=包名；0=已装 1=未装 2=无法确认
  local out err
  err=$(mktemp) || return 2
  out=$(LC_ALL=C dpkg-query -W -f='${Status}' -- "$1" 2>"$err")
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    if grep -q 'no packages found' "$err"; then rm -f "$err"; return 1; fi
    rm -f "$err"; return 2
  fi
  rm -f "$err"
  case "$out" in
    "install ok installed") return 0 ;;
    *"config-files"*) return 1 ;;
    *) return 2 ;;
  esac
}

# APT 模拟：输出到 stdout，退出码透传；失败时首行错误进 stderr 展示
vpscmd_apt_simulate() { # <apt-get 参数...>
  local out rc=0
  out=$(LC_ALL=C apt-get -s "$@" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && { printf '%s\n' "$out"; return "$rc"; }
  printf '%s\n' "$out"
  return "$rc"
}

# 模拟输出里连带卸载的关键包名单（去架构后缀）
vpscmd_sim_critical_removals() { # stdin=模拟输出
  local rp hits=""
  # shellcheck disable=SC2013 # 包名无空格，逐词即可
  for rp in $(awk '/^Remv /{print $2}'); do
    rp=${rp%%:*}
    if vpscmd_critical_package "$rp"; then hits="$hits $rp"; fi
  done
  printf '%s' "$hits"
}

vpscmd_pkg_update_list() {
  vpscmd_apt_guard || return 0
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  echo "更新软件包列表（apt-get update，只刷新索引，不升级软件）…"
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  local busy rc=0
  vpscmd_apt_busy; busy=$?
  if [ "$busy" -ne 1 ]; then
    state_mutation_unlock
    vpscmd_result skipped "复查时 APT 锁被占用或无法确认，没有更新列表，等占用结束再试。"
    return 0
  fi
  # Error-Mode=any：任一软件源刷新失败就返回非零。默认模式下
  # 部分源失败 apt-get update 仍可能返回 0，会把「部分索引是旧的」
  # 误报成全部更新成功。
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -o APT::Update::Error-Mode=any update </dev/null || rc=$?
  local lists_mtime=""
  lists_mtime=$(stat -c '%y' "$(vpscmd_sys_path /var/lib/apt/lists)" 2>/dev/null | cut -d. -f1)
  state_mutation_unlock
  if [ "$rc" -eq 0 ]; then
    vpscmd_result ok "软件包列表已更新（索引目录时间：${lists_mtime:-无法读取}）。"
  else
    vpscmd_result fail "软件包列表没有全部更新成功（apt-get update 退出码 $rc）：可能只是部分软件源刷新失败，成功的源索引已更新、失败的源仍是旧索引，不能当成全部最新。看上面输出排查（网络或软件源问题），修好后重新更新列表。"
  fi
}

vpscmd_pkg_list_upgradable() {
  if ! vpscmd_apt_present; then
    ui_notice "缺少 apt-get，无法查看可更新软件。"
    return 0
  fi
  ui_section "可更新的软件（按当前索引，未联网刷新）"
  local sim sim_rc=0 out
  sim=$(vpscmd_apt_simulate upgrade --no-remove) || sim_rc=$?
  if [ "$sim_rc" -ne 0 ]; then
    ui_notice "模拟升级失败（退出码 $sim_rc），无法确认可更新清单，不能当成没有可更新。首行错误：$(printf '%s' "$sim" | head -n1)"
    return 0
  fi
  out=$(printf '%s\n' "$sim" | awk '/^Inst /{print "  " $2 " " $3 " -> " $4}')
  if [ -n "$out" ]; then
    printf '%s\n' "$out"
    echo "共 $(printf '%s\n' "$out" | wc -l) 个可更新。先「更新软件包列表」再看会更准。"
  else
    echo "按当前索引没有可更新的软件（索引可能过期，先更新软件包列表再确认）。"
  fi
}

vpscmd_pkg_upgrade() {
  vpscmd_apt_guard || return 0
  echo "先模拟预览升级影响（不真改）…"
  local sim sim_rc=0 preview count
  sim=$(vpscmd_apt_simulate upgrade --no-remove) || sim_rc=$?
  if [ "$sim_rc" -ne 0 ]; then
    vpscmd_result unknown "模拟升级失败（退出码 $sim_rc），无法确认升级影响，没有执行。首行错误：$(printf '%s' "$sim" | head -n1)"
    return 0
  fi
  preview=$(printf '%s\n' "$sim" | awk '/^Inst /{print "  " $2 " " $3 " -> " $4}')
  count=$(printf '%s' "$preview" | grep -c . || true)
  if [ -z "$preview" ]; then
    echo "按当前索引没有可升级的软件，不用操作。索引过期时先更新软件包列表。"
    return 0
  fi
  printf '%s\n' "$preview"
  echo "将升级 $count 个软件包（普通 upgrade，不做 full-upgrade，不自动删包）。"
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  vpscmd_confirm "确认升级这 $count 个软件包吗？升级期间服务可能重启。" \
    || { vpscmd_result skipped "用户取消。"; return 0; }
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  local busy rc=0
  vpscmd_apt_busy; busy=$?
  if [ "$busy" -ne 1 ]; then
    state_mutation_unlock
    vpscmd_result skipped "复查时 APT 锁被占用或无法确认，没有升级，等占用结束再试。"
    return 0
  fi
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get upgrade -y --no-remove -o Dpkg::Options::=--force-confold </dev/null || rc=$?
  local remain sim2 sim2_rc=0
  sim2=$(vpscmd_apt_simulate upgrade --no-remove) || sim2_rc=$?
  remain=$(printf '%s\n' "$sim2" | grep -c '^Inst ' || true)
  state_mutation_unlock
  if [ "$sim2_rc" -ne 0 ]; then
    vpscmd_result unknown "升级命令退出码 $rc，但复查模拟失败，无法确认是否还有待升级包，请手动 apt-get -s upgrade 复核。"
  elif [ "$rc" -eq 0 ] && [ "${remain:-0}" -eq 0 ]; then
    vpscmd_result ok "升级完成，复查模拟升级已无待升级包。"
  elif [ "$rc" -eq 0 ]; then
    vpscmd_result partial "升级命令完成，但复查仍有 $remain 个可升级（可能被保留或需 full-upgrade，本功能不自动处理）。"
  else
    vpscmd_result fail "apt-get upgrade 退出码 $rc，看上面输出排查；复查仍有 ${remain:-未知} 个可升级。"
  fi
}

vpscmd_pkg_install() {
  vpscmd_apt_guard || return 0
  local pkg
  vpscmd_read "要安装的软件包名（例如 htop）： " pkg || return 0
  if ! vpscmd_valid_package "$pkg"; then
    ui_notice "包名不合法（小写字母、数字和 . + -，且不能以 + - . 结尾——apt 会把尾随 - 当卸载），没有执行。"
    return 0
  fi
  local installed
  vpscmd_pkg_installed "$pkg"; installed=$?
  if [ "$installed" -eq 0 ]; then
    echo "$pkg 已经安装（dpkg 状态 install ok installed），不用重复装。"
    return 0
  elif [ "$installed" -eq 2 ]; then
    vpscmd_result unknown "dpkg 查询 $pkg 状态失败，无法确认是否已安装，没有执行。先手动 dpkg -s $pkg 复核。"
    return 0
  fi
  echo "先模拟预览安装影响（不真改）…"
  local preview preview_rc=0
  preview=$(vpscmd_apt_simulate install --no-remove -- "$pkg") || preview_rc=$?
  if printf '%s' "$preview" | grep -qi 'unable to locate\|no installation candidate\|无法定位'; then
    vpscmd_result fail "找不到软件包 $pkg（名字写错或索引过期；先更新软件包列表再试）。"
    return 0
  fi
  if [ "$preview_rc" -ne 0 ]; then
    vpscmd_result unknown "模拟安装失败（退出码 $preview_rc），无法确认影响，没有执行。首行错误：$(printf '%s' "$preview" | head -n1)"
    return 0
  fi
  local crit_hit remv_hit
  crit_hit=$(printf '%s\n' "$preview" | vpscmd_sim_critical_removals)
  if [ -n "$crit_hit" ]; then
    vpscmd_pkg_remove_refuse "$pkg" "$crit_hit"
    vpscmd_result skipped "安装 $pkg 会连带卸载关键包，拒绝执行，没有做任何修改。"
    return 0
  fi
  # 安装菜单永不卸载：预览出现任何 Remv 都拒绝（不只关键包）
  remv_hit=$(printf '%s\n' "$preview" | awk '/^Remv /{print $2}' | tr '\n' ' ')
  if [ -n "${remv_hit// /}" ]; then
    vpscmd_result skipped "安装 $pkg 的预览会卸载已有包（$remv_hit），安装菜单永不卸载，拒绝执行，没有做任何修改。先人工核对为什么冲突，处理好再装。"
    return 0
  fi
  local preview_lines
  preview_lines=$(printf '%s\n' "$preview" | grep -cE '^Inst |^Remv ' || true)
  printf '%s\n' "$preview" | grep -E '^Inst |^Remv |newly installed|个新安装' | head -n 30
  if [ "${preview_lines:-0}" -gt 30 ]; then
    ui_notice "预览共 $preview_lines 行包变更，上面只显示前 30 行。"
  fi
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  vpscmd_confirm "确认安装 $pkg 吗？依赖包会一并安装。" \
    || { vpscmd_result skipped "用户取消。"; return 0; }
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  local busy rc=0
  vpscmd_apt_busy; busy=$?
  if [ "$busy" -ne 1 ]; then
    state_mutation_unlock
    vpscmd_result skipped "复查时 APT 锁被占用或无法确认，没有安装。"
    return 0
  fi
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -o Dpkg::Options::=--force-confold install -y --no-remove -- "$pkg" </dev/null || rc=$?
  vpscmd_pkg_installed "$pkg"; installed=$?
  state_mutation_unlock
  if [ "$installed" -eq 0 ] && [ "$rc" -eq 0 ]; then
    vpscmd_result ok "$pkg 已安装，dpkg 状态验证为 install ok installed。"
  elif [ "$installed" -eq 0 ]; then
    vpscmd_result partial "$pkg 已装上，但 apt-get 退出码 $rc（依赖或配置脚本可能有问题），看上面输出复核。"
  elif [ "$rc" -ne 0 ]; then
    vpscmd_result fail "安装失败（apt-get 退出码 $rc），dpkg 里也没有 $pkg，看上面输出排查。"
  else
    vpscmd_result unknown "安装命令退出码 0，但 dpkg 查不到 $pkg 的已安装状态，请手动 dpkg -s $pkg 复核。"
  fi
}


# 关键包判断：dpkg Essential/Priority 官方字段 + 明确名单（远程登录、
# 系统初始化、包管理、基础命令、网络与权限）。卸载连带带走同样拒绝。
vpscmd_critical_package() { # $1=包名；0=关键
  case "$1" in
    openssh-server|openssh-client|systemd|systemd-sysv|apt|dpkg|bash|    coreutils|libc6|sudo|iproute2|init|login|passwd|util-linux|mount|    ufw|fail2ban|cron|dbus|udev|kmod|procps|grep|sed|awk|mawk|gawk|    debianutils|base-files|base-passwd|adduser|hostname|ncurses-base|    libpam-modules|libpam-runtime|openssh-sftp-server|initramfs-tools|    iptables|nftables|ca-certificates|tzdata|network-manager|ifupdown|    netplan.io|dbus-daemon|systemd-resolved|systemd-timesyncd|    grub-common|grub2-common|grub-efi-amd64|grub-pc|linux-image-*|    linux-headers-*)
      return 0 ;;
  esac
  local meta
  meta=$(LC_ALL=C dpkg-query -W -f='${Essential} ${Priority}' -- "$1" 2>/dev/null) || return 1
  case "$meta" in
    "yes "*|*" required") return 0 ;;
  esac
  return 1
}

vpscmd_pkg_remove_refuse() { # $1=包名 $2=连带名单(可空)
  # 文案分档如实：防火墙/防护/定时/时区类卸掉不会无法开机，不吓唬人
  case "$1" in
    ufw) vpscmd_warn_red "ufw 是防火墙，卸载后本机入站不再受它拦截（规则文件可能保留），本功能拒绝卸载，防新手误卸失去防护。" ;;
    fail2ban) vpscmd_warn_red "fail2ban 是 SSH 防爆破防护，卸载后反复试密码不再被自动封禁，本功能拒绝卸载。" ;;
    cron) vpscmd_warn_red "cron 是定时任务服务，卸载后所有定时任务（续期、备份等）不再运行，本功能拒绝卸载。" ;;
    tzdata) vpscmd_warn_red "tzdata 是时区数据，卸载后时间显示和日志时间会错乱，本功能拒绝卸载。" ;;
    *) vpscmd_warn_red "$1 是系统关键包，卸载会让机器失去远程登录、包管理或基础功能，甚至无法开机，本功能拒绝卸载。" ;;
  esac
  case "$1" in
    ufw) echo "真要手动卸载：先 systemctl stop ufw 或 ufw disable 并确认云安全组能挡住不需要的端口，再 apt-get remove ufw，逐项核对连带清单。" ;;
    fail2ban) echo "真要手动卸载：先确认 SSH 已关密码或有其他防护，再 apt-get remove fail2ban，逐项核对连带清单；只是想停用去「01 服务管理」停服务即可。" ;;
  esac
  if [ -n "${2:-}" ]; then
    echo "模拟预览发现卸载还会连带带走关键包：$2"
  fi
  echo "真要处理时走正规路径：先确认替代方案并在云厂商控制台/救援模式下操作；"
  echo "只是想停用服务，去「01 服务管理」停止服务即可，不用卸包；"
  echo "确需手动卸载请先快照备份，再用 apt-get remove 并逐项核对连带清单，后果自负。"
}

vpscmd_pkg_remove() {
  vpscmd_apt_guard || return 0
  local pkg
  vpscmd_read "要卸载的软件包名： " pkg || return 0
  if ! vpscmd_valid_package "$pkg"; then
    ui_notice "包名不合法，没有执行。"
    return 0
  fi
  local installed
  vpscmd_pkg_installed "$pkg"; installed=$?
  if [ "$installed" -eq 2 ]; then
    vpscmd_result unknown "dpkg 查询 $pkg 状态失败，无法确认是否已安装，没有执行。"
    return 0
  elif [ "$installed" -ne 0 ]; then
    echo "$pkg 没有安装（dpkg 查不到已安装状态），不用卸载。"
    return 0
  fi
  if vpscmd_critical_package "$pkg"; then
    vpscmd_pkg_remove_refuse "$pkg" ""
    vpscmd_result skipped "关键包拒绝卸载，没有执行。"
    return 0
  fi
  echo "先模拟预览卸载影响（不真改）…"
  local sim sim_rc=0 crit_hit=""
  sim=$(vpscmd_apt_simulate remove -- "$pkg") || sim_rc=$?
  if [ "$sim_rc" -ne 0 ]; then
    vpscmd_result unknown "模拟卸载失败（退出码 $sim_rc），无法确认连带影响，没有执行。首行错误：$(printf '%s' "$sim" | head -n1)"
    return 0
  fi
  printf '%s\n' "$sim" | grep -E '^Remv |to remove|个要卸载' | head -n 30
  crit_hit=$(printf '%s\n' "$sim" | vpscmd_sim_critical_removals)
  if [ -n "$crit_hit" ]; then
    vpscmd_pkg_remove_refuse "$pkg" "$crit_hit"
    vpscmd_result skipped "连带卸载关键包，拒绝执行，没有做任何修改。"
    return 0
  fi
  ui_notice "默认 remove：只删程序，保留配置文件；不 purge、不 autoremove 连带删依赖。"
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  vpscmd_confirm "确认卸载 $pkg 吗？" || { vpscmd_result skipped "用户取消。"; return 0; }
  vpscmd_confirm "再次确认：卸载可能让依赖它的服务停掉，真的卸载 $pkg 吗？" \
    || { vpscmd_result skipped "用户取消。"; return 0; }
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  local busy rc=0
  vpscmd_apt_busy; busy=$?
  if [ "$busy" -ne 1 ]; then
    state_mutation_unlock
    vpscmd_result skipped "复查时 APT 锁被占用或无法确认，没有卸载。"
    return 0
  fi
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get remove -y -- "$pkg" </dev/null || rc=$?
  vpscmd_pkg_installed "$pkg"; installed=$?
  state_mutation_unlock
  if [ "$installed" -eq 1 ] && [ "$rc" -eq 0 ]; then
    vpscmd_result ok "$pkg 已卸载，dpkg 复查已无已安装状态（配置文件保留）。"
  elif [ "$installed" -eq 1 ]; then
    vpscmd_result partial "$pkg 已卸载，但 apt-get 退出码 $rc（卸载脚本可能有问题），看上面输出复核。"
  elif [ "$installed" -eq 2 ]; then
    vpscmd_result unknown "卸载命令退出码 $rc，但 dpkg 复查失败，无法确认结果，手动 dpkg -s $pkg 复核。"
  else
    vpscmd_result fail "卸载后 dpkg 仍显示 $pkg 已安装（apt-get 退出码 $rc），看上面输出排查。"
  fi
}

# ---------- 06 日志排查 ----------
# journalctl 输出分类：区分无记录/权限不足/服务不存在/无法获取。
# 参数透传给 journalctl（数组），默认限制行数由调用方给 -n。
vpscmd_journal() { # <说明> <journalctl 参数...>
  local desc="$1"; shift
  if ! vpscmd_have journalctl; then
    ui_notice "缺少 journalctl（系统可能不是 systemd/journald 环境），日志无法获取，不能当成没有错误。"
    return 0
  fi
  local out rc
  out=$(journalctl "$@" --no-pager 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$out" in
      *[Pp]ermission*|*"not in"*group*|*权限*)
        ui_notice "日志权限不足，无法读取（$desc）。这不代表没有错误记录。" ;;
      *)
        ui_notice "日志无法获取（$desc，journalctl 退出码 $rc）：$(printf '%s' "$out" | head -n1)" ;;
    esac
    return 0
  fi
  case "$out" in
    ""|*"-- No entries --"*)
      echo "$desc：没有相关日志记录（journalctl 已查询，无条目；日志轮转后旧记录可能已不在）。" ;;
    *)
      printf '%s\n' "$out" ;;
  esac
}

vpscmd_log_service() { # <recent|error|follow|failed>
  local mode="$1"
  vpscmd_pick_service || return 0
  local state
  state=$(vpscmd_service_state "$VPSCMD_SERVICE")
  if [ "$state" = "not-found" ]; then
    ui_notice "服务 $VPSCMD_SERVICE 不存在，没有它的日志。"
    return 0
  fi
  case "$mode" in
    recent)
      ui_section "$VPSCMD_SERVICE 最近日志（50 行）"
      vpscmd_journal "$VPSCMD_SERVICE 日志" -u "$VPSCMD_SERVICE" -n 50 ;;
    error)
      ui_section "$VPSCMD_SERVICE 错误日志（最近 50 条）"
      vpscmd_journal "$VPSCMD_SERVICE 错误日志" -u "$VPSCMD_SERVICE" -p err -n 50 ;;
    follow)
      if ! vpscmd_have journalctl; then
        ui_notice "缺少 journalctl，无法实时看日志。"
        return 0
      fi
      ui_notice "正在实时显示 $VPSCMD_SERVICE 日志，按 Ctrl+C 返回菜单。"
      journalctl -u "$VPSCMD_SERVICE" -n 20 -f --no-pager || true
      echo "已停止实时日志。" ;;
    failed)
      ui_section "$VPSCMD_SERVICE 启动失败原因"
      echo "当前状态：$(vpscmd_zh_state "$state")"
      systemctl status "$VPSCMD_SERVICE" --no-pager 2>/dev/null | head -n 15
      vpscmd_journal "$VPSCMD_SERVICE 错误日志" -u "$VPSCMD_SERVICE" -p err -n 30 ;;
  esac
}

vpscmd_log_system_error() {
  ui_section "系统错误日志（最近 50 条）"
  vpscmd_journal "系统错误日志" -p err -n 50
}

vpscmd_log_kernel() {
  ui_section "内核异常信息（最近 50 条，warning 及以上）"
  vpscmd_journal "内核日志" -k -p warning -n 50
}

vpscmd_log_oom() {
  ui_section "OOM 内存不足记录"
  if vpscmd_have journalctl; then
    local rc=0 out
    # 流式过滤：大 journal 不整份进变量；PIPESTATUS 保 journalctl 失败判定
    out=$(journalctl -k --no-pager 2>/dev/null | grep -iE 'out of memory|oom-kill|oom_reaper|killed process|memory cgroup out of memory|invoked oom-killer' | tail -n 20; exit "${PIPESTATUS[0]}") || rc=$?
    if [ "$rc" -ne 0 ]; then
      ui_notice "journalctl 查询失败（退出码 $rc），OOM 记录无法获取，不能当成没有发生过。"
      return 0
    fi
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
      ui_notice "上面是内核 OOM 记录：内存不够时系统杀掉了进程。看「服务器状态」的内存和 Swap。"
      return 0
    fi
    echo "journalctl 内核日志里没有查到 OOM 记录（已查询；日志轮转后旧记录可能不在，不能保证从没发生）。"
    return 0
  fi
  if vpscmd_have dmesg; then
    local rc=0 out
    out=$(dmesg 2>/dev/null | grep -iE 'out of memory|oom-kill|oom_reaper|killed process|memory cgroup out of memory|invoked oom-killer' | tail -n 20; exit "${PIPESTATUS[0]}") || rc=$?
    if [ "$rc" -ne 0 ]; then
      ui_notice "dmesg 查询失败（退出码 $rc，可能无权限），OOM 记录无法获取。"
      return 0
    fi
    if [ -n "$out" ]; then printf '%s\n' "$out";
    else echo "dmesg 里没有查到 OOM 记录（缓冲区有限，旧记录可能已被冲掉）。"; fi
    return 0
  fi
  ui_notice "缺少 journalctl/dmesg，OOM 记录无法获取，不能当成没有发生过。"
}

# ---------- 07 SSH、安全与时间 ----------
# Fail2ban 白名单展示：以实际生效值为准。运行中读
# fail2ban-client get sshd ignoreip（它逐行/空格列出地址），
# 没运行读搭子 jail 配置的 ignoreip 行并标明是配置值。
# 解析逐个提取 IP/CIDR 再用空格拼接，绝不把两项粘成
# 「127.0.0.1/8::1」这种不存在的地址（源文本粘连也能拆开）。
vpscmd_f2b_ignoreip_parse() { # stdin -> 空格分隔白名单，无则空
  grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?|::1(/[0-9]{1,3})?|[0-9a-fA-F]{0,4}(:[0-9a-fA-F]{0,4}){2,7}(/[0-9]{1,3})?' \
    | awk '!seen[$0]++' | paste -sd' ' -
}
vpscmd_f2b_whitelist_display() {
  local _ig="" _jail
  if vpscmd_have fail2ban-client; then
    _ig=$(fail2ban-client get sshd ignoreip 2>/dev/null | grep -v '^The jail' | vpscmd_f2b_ignoreip_parse)
  fi
  if [ -n "$_ig" ]; then
    echo "Fail2ban 白名单（实际生效，不会被封）：$_ig"
    return 0
  fi
  _jail=$(vpscmd_sys_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  if [ -f "$_jail" ]; then
    _ig=$(sed -n 's/^[[:space:]]*ignoreip[[:space:]]*=[[:space:]]*//p' "$_jail" | head -n1 | vpscmd_f2b_ignoreip_parse)
    if [ -n "$_ig" ]; then
      echo "Fail2ban 白名单（配置值，服务未运行不算生效）：$_ig"
      return 0
    fi
  fi
  echo "Fail2ban 白名单：无法确认（没读到实际生效值，也没有搭子 jail 配置）。"
}

vpscmd_ssh_status() {
  ui_section "SSH 服务状态"
  if ! vpscmd_systemd_ok; then
    ui_notice "systemd 不可用，无法查询 SSH 服务状态；端口核对见下一项。"
  else
    local unit found=0
    for unit in ssh.service sshd.service ssh.socket sshd.socket; do
      local st
      st=$(vpscmd_service_state "$unit")
      if [ "$st" != "not-found" ]; then
        echo "$unit：$st"
        found=1
      fi
    done
    [ "$found" -eq 1 ] || ui_notice "systemd 里找不到 ssh/sshd 服务（可能未安装 OpenSSH，或服务名不同）。"
  fi
  vpscmd_ssh_evidence
  vpscmd_ssh_port_display
  if declare -F detect_ssh_effective >/dev/null 2>&1; then
    detect_ssh_effective >/dev/null 2>&1 || true
    case "${D_SSH_EFF_PASSWORD_LOGIN:-unknown}" in
      yes) echo "密码登录（最终生效，以 sshd -T 为准）：已开" ;;
      no) echo "密码登录（最终生效，以 sshd -T 为准）：已关" ;;
      *) echo "密码登录（最终生效）：无法确认（sshd -T 读不到，或 Match 块按连接改了认证项）" ;;
    esac
    if [ "${D_SSH_EFF_SOCKET:-unknown}" = "yes" ]; then
      echo "SSH 由 socket 激活：监听端口以 socket 的 Listen 为准，sshd 配置里的 Port 不作数。"
    fi
  fi
  if declare -F tool_term_explain_once >/dev/null 2>&1; then tool_term_explain_once fail2ban || true; fi
  vpscmd_f2b_whitelist_display
}

vpscmd_ssh_ports() {
  ui_section "SSH 实际监听端口"
  echo ""
  vpscmd_ssh_evidence
  vpscmd_ssh_port_display
}

vpscmd_ssh_sessions() {
  ui_section "当前登录会话"
  if vpscmd_have who; then
    local out
    out=$(who 2>/dev/null)
    if [ -n "$out" ]; then printf '%s\n' "$out";
    else echo "who 没有查到登录会话记录（可能 utmp 未启用，不能当成没人登录）。"; fi
  else
    ui_notice "缺少 who，无法查看登录会话。"
  fi
  if [ -n "${SSH_CONNECTION:-}" ]; then
    echo "当前 SSH 连接：$SSH_CONNECTION（客户端IP 客户端端口 服务端IP 服务端端口）"
  fi
}

# 登录记录：journald 优先，其次 auth.log，再次 last/lastb。说明来源范围。
vpscmd_ssh_login_history() { # <success|fail>
  local kind="$1" pattern title
  if [ "$kind" = "success" ]; then
    pattern="Accepted"; title="SSH 历史成功登录记录（最近 20 条）"
  else
    pattern="Failed|Invalid user|authentication failure|Connection closed by authenticating user|Disconnected from authenticating user|Unable to negotiate|maximum authentication attempts"
    title="SSH 登录失败记录（最近 20 条）"
  fi
  ui_section "$title"
  local out="" journal_ok=0
  if vpscmd_have journalctl; then
    # socket 激活的登录在 ssh@*.service 实例/sshd-session 标识下，
    # 与 exec 第二连接证据同一口径：unit + syslog 标识 OR 匹配全覆盖。
    # -g 在 journald 侧先按模式过滤再取最近 20 条：旧写法先 -n 5000
    # 截断再 grep，扫描/会话行多时失败记录会被截在窗口外误报无记录。
    out=$(journalctl --since '-30 days' -n 20 --no-pager -g "$pattern" \
      _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service \
      + _SYSTEMD_UNIT=ssh.socket + _SYSTEMD_UNIT=sshd.socket \
      + SYSLOG_IDENTIFIER=sshd-session + SYSLOG_IDENTIFIER=sshd-auth \
      + SYSLOG_IDENTIFIER=sshd 2>/dev/null \
      | grep -E "$pattern" | tail -n 20; exit "${PIPESTATUS[0]}"); local _jrc=$?
    if [ "$_jrc" -ne 0 ] && [ -z "$out" ]; then
      # 老 systemd 不支持 -g 等情形：退回全量 grep（不预截断行数）
      out=$(journalctl --since '-30 days' --no-pager \
        _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service \
        + _SYSTEMD_UNIT=ssh.socket + _SYSTEMD_UNIT=sshd.socket \
        + SYSLOG_IDENTIFIER=sshd-session + SYSLOG_IDENTIFIER=sshd-auth \
        + SYSLOG_IDENTIFIER=sshd 2>/dev/null \
        | grep -E "$pattern" | tail -n 20; exit "${PIPESTATUS[0]}"); _jrc=$?
    fi
    if [ "$_jrc" -eq 0 ]; then
      journal_ok=1
    elif [ -z "$out" ]; then
      ui_notice "journalctl 查询失败（退出码 $_jrc），登录记录无法获取，不能当成没有记录。"
    fi
    if [ -n "$out" ]; then
      echo "数据来源：journald（ssh/sshd 服务与 socket 会话日志，范围为日志保留期内）。"
      printf '%s\n' "$out"
      [ "$kind" = "fail" ] && ui_notice "登录失败不全是爆破：自己输错、密钥不对、扫描都会留下记录，结合来源 IP 和频率判断。"
      return 0
    fi
  fi
  local authlog
  authlog=$(vpscmd_sys_path /var/log/auth.log)
  if [ -f "$authlog" ]; then
    if [ ! -r "$authlog" ]; then
      ui_notice "auth.log 存在但无权读取，登录记录无法获取，不能当成没有记录。"
      return 0
    fi
    out=$(tail -n 20000 "$authlog" 2>/dev/null | grep -E "$pattern" | tail -n 20)
    echo "数据来源：/var/log/auth.log（当前文件，轮转前的旧记录不在内）。"
    if [ -n "$out" ]; then printf '%s\n' "$out";
    else echo "没有查到相关记录（已查 auth.log）。"; fi
    [ "$kind" = "fail" ] && ui_notice "登录失败不全是爆破，结合来源 IP 和频率判断。"
    return 0
  fi
  if [ "$journal_ok" -eq 1 ]; then
    # journald 查成功但无匹配 = 数据源可用、近 30 天没查到，
    # 不是「没有可用数据源」；更早记录可能已轮转，明说范围。
    echo "数据来源：journald（已查询近 30 天 ssh/sshd 日志）。"
    if [ "$kind" = "fail" ]; then
      echo "结论：近 30 天没有查到 SSH 登录失败记录。更早的可能已随日志轮转不在了，不能保证从没被试过。"
    else
      echo "结论：近 30 天没有查到 SSH 成功登录记录。更早的可能已随日志轮转不在了。"
    fi
    return 0
  fi
  if [ "$kind" = "success" ] && vpscmd_have last; then
    echo "数据来源：last（wtmp 记录）。"
    last -n 20 2>/dev/null || ui_notice "last 查询失败，记录无法获取。"
    return 0
  fi
  if [ "$kind" = "fail" ] && vpscmd_have lastb; then
    echo "数据来源：lastb（btmp 记录）。"
    lastb -n 20 2>/dev/null || ui_notice "lastb 查询失败，记录无法获取（可能无权限或 btmp 不存在）。"
    return 0
  fi
  ui_notice "没有可用数据源（journald 无记录、auth.log 不存在、last/lastb 缺失），登录记录无法获取，不能当成没有登录过。"
}

vpscmd_time_show() {
  ui_section "当前系统时间和时区"
  echo "本地时间：$(date '+%Y-%m-%d %H:%M:%S %Z (%z)' 2>/dev/null || echo 无法确认)"
  echo "UTC 时间：$(TZ=UTC date '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null || echo 无法确认)"
  if vpscmd_have timedatectl; then
    local tz
    tz=$(timedatectl show -p Timezone --value 2>/dev/null)
    [ -n "$tz" ] || tz=$(detect_timezone_fallback 2>/dev/null || true)
    if [ -n "$tz" ]; then echo "时区：$tz"; else ui_notice "时区无法确认（timedatectl 无输出且 /etc/localtime 读不到）。"; fi
  else
    local link
    link=$(readlink "$(vpscmd_sys_path /etc/localtime)" 2>/dev/null)
    if [ -n "$link" ]; then echo "时区（/etc/localtime 链接）：$link";
    else ui_notice "缺少 timedatectl 且读不到 /etc/localtime，时区无法确认。"; fi
  fi
}

vpscmd_time_set_timezone() {
  if ! vpscmd_have timedatectl; then
    ui_notice "缺少 timedatectl，无法修改时区。本功能不会自动安装。"
    return 0
  fi
  echo "选择时区："
  ui_menu_item 1 '上海 Asia/Shanghai' ''
  ui_menu_item 2 '东京 Asia/Tokyo' ''
  ui_menu_item 3 '洛杉矶 America/Los_Angeles' ''
  ui_menu_item 4 '纽约 America/New_York' ''
  ui_menu_item 5 '伦敦 Europe/London' ''
  ui_menu_item 6 '自定义 IANA 时区' ''
  ui_menu_item 0 '取消' ''
  local input n tz=""
  vpscmd_read "请选择 [0-6]： " input || return 0
  n=$(vpscmd_number "$input") || n=-1
  case "$n" in
    1) tz="Asia/Shanghai" ;;
    2) tz="Asia/Tokyo" ;;
    3) tz="America/Los_Angeles" ;;
    4) tz="America/New_York" ;;
    5) tz="Europe/London" ;;
    6) vpscmd_read "IANA 时区（例如 Europe/Paris）： " tz || return 0 ;;
    0) vpscmd_result skipped "用户取消。"; return 0 ;;
    *) ui_notice "输入不合法，没有执行。"; return 0 ;;
  esac
  if ! vpscmd_valid_timezone "$tz"; then
    vpscmd_result skipped "时区 $tz 不存在或 tzdata 数据缺失（/usr/share/zoneinfo 里没有），没有修改，也不会自动安装 tzdata。"
    return 0
  fi
  local current
  current=$(timedatectl show -p Timezone --value 2>/dev/null)
  echo "当前时区：${current:-无法确认}；目标时区：$tz"
  ui_notice "改时区只改显示的本地时间，不改变 UTC 时间戳和文件时间。"
  if [ "$current" = "$tz" ]; then
    echo "已经是 $tz，不用修改。"
    return 0
  fi
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  vpscmd_confirm "确认把时区改为 $tz 吗？" || { vpscmd_result skipped "用户取消。"; return 0; }
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  local rc=0
  timedatectl set-timezone "$tz" 2>/dev/null || rc=$?
  local after
  after=$(timedatectl show -p Timezone --value 2>/dev/null)
  state_mutation_unlock
  if [ "$after" = "$tz" ]; then
    vpscmd_result ok "时区已改为 $tz，重新读取验证通过。现在本地时间：$(date '+%Y-%m-%d %H:%M:%S %Z')"
  elif [ -z "$after" ]; then
    vpscmd_result unknown "已执行修改（退出码 $rc），但重新读取不到时区，请手动 timedatectl 复核。"
  else
    vpscmd_result fail "修改后时区仍为 $after（退出码 $rc），没有改成 $tz。"
  fi
}

vpscmd_time_sync() {
  ui_section "系统时间同步状态"
  if ! vpscmd_have timedatectl; then
    ui_notice "缺少 timedatectl，同步状态无法获取（不能当成未同步）。"
    return 0
  fi
  local synced ntp
  synced=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
  ntp=$(timedatectl show -p NTP --value 2>/dev/null)
  case "$synced" in
    yes) echo "时间已同步（NTPSynchronized=yes，NTP 服务：${ntp:-无法确认}）。" ;;
    no) ui_notice "时间未同步（NTPSynchronized=no，NTP 服务：${ntp:-无法确认}）。证书和日志时间可能不准。" ;;
    *) ui_notice "同步状态无法获取（timedatectl 无有效输出），不能当成未同步。" ;;
  esac
  timedatectl 2>/dev/null | head -n 8
}

vpscmd_reboot_required() {
  ui_section "系统是否提示需要重启"
  local f
  f=$(vpscmd_sys_path /var/run/reboot-required)
  if [ -f "$f" ]; then
    ui_notice "系统提示需要重启（/var/run/reboot-required 存在，通常是内核或关键库升级后）。"
    local pkgs
    pkgs=$(vpscmd_sys_path /var/run/reboot-required.pkgs)
    [ -f "$pkgs" ] && { echo "相关软件包："; sed 's/^/  /' "$pkgs"; }
    echo "选好时间用本分类「重启 VPS」，重启前先确认业务和 SSH 能重连。"
  else
    echo "系统没有给出重启提示（/var/run/reboot-required 不存在）。"
    ui_notice "没有提示不保证绝对不需要重启（该文件主要由 apt 系升级维护）。"
  fi
}

vpscmd_reboot() {
  ui_notice "重启 VPS 会断开当前 SSH 连接，所有服务会停机再启动，业务会中断。"
  vpscmd_require_mutation || { vpscmd_result skipped "权限或终端条件不满足。"; return 0; }
  vpscmd_confirm "确认重启这台 VPS 吗？" || { vpscmd_result skipped "用户取消。"; return 0; }
  local ans
  vpscmd_read "二次确认：输入 REBOOT 才真的重启，回车取消： " ans || return 0
  if [ "$ans" != "REBOOT" ]; then
    vpscmd_result skipped "二次确认未通过，没有重启。"
    return 0
  fi
  if ! state_mutation_lock; then
    vpscmd_result skipped "另一个 vpsdazi 正在改这台机器，等它结束再试。"
    return 0
  fi
  echo "正在重启，SSH 即将断开。等 1-2 分钟后重新连接验证。"
  local rc=0
  if vpscmd_have systemctl; then
    systemctl reboot || rc=$?
  else
    reboot || rc=$?
  fi
  state_mutation_unlock
  if [ "$rc" -ne 0 ]; then
    vpscmd_result fail "重启命令退出码 $rc，机器可能没有重启，请手动复核。"
  else
    vpscmd_result unknown "重启命令已发出，无法在本会话验证结果；重新 SSH 登录后确认运行时间已重置。"
  fi
}

# ---------- 菜单 ----------
# 分类页通用渲染：$1=标题，剩余参数为条目（每项一句），0 返回。
# 输入循环：非法输入重问不重绘；EOF/Ctrl+C 返回上一级。
# 选中编号写入全局 VPSCMD_CHOICE（0=返回）。
VPSCMD_CHOICE=0
vpscmd_choose() { # <标题> <一行简介> <条目...>
  local title="$1" desc="$2"; shift 2
  local -a items=("$@")
  ui_clear
  ui_title_compact "$title"
  [ -n "$desc" ] && ui_dim "$desc" 2
  echo ""
  local i
  for i in "${!items[@]}"; do
    ui_menu_item "$((i + 1))" "${items[i]}" ''
  done
  echo ""
  ui_menu_item 0 '返回' ''
  echo ""
  local input n
  while true; do
    ui_prompt "请选择 [0-${#items[@]}]："
    if ! IFS= read -r input; then
      VPSCMD_CHOICE=0
      return 0
    fi
    [ -z "$input" ] && continue
    n=$(vpscmd_number "$input") || n=-1
    if [ "$n" -ge 0 ] && [ "$n" -le "${#items[@]}" ]; then
      VPSCMD_CHOICE="$n"
      return 0
    fi
    ui_notice "请输入 0-${#items[@]} 的数字，0 返回。"
  done
}

# 执行一项后只暂停一次（交互终端），然后回分类页。
vpscmd_run_item() { # <函数名> [参数...]
  "$@"
  ui_pause
}

vpscmd_service_menu() {
  while true; do
    vpscmd_choose '01 服务管理' '查看直接执行；启停重启先确认，关键服务额外警告' \
      '查看正在运行的服务' '查看指定服务状态' '重启指定服务' \
      '启动指定服务' '停止指定服务' '查看启动失败的服务'
    case "$VPSCMD_CHOICE" in
      0) return 0 ;;
      1) vpscmd_run_item vpscmd_svc_list_running ;;
      2) vpscmd_run_item vpscmd_svc_status ;;
      3) vpscmd_run_item vpscmd_svc_action restart ;;
      4) vpscmd_run_item vpscmd_svc_action start ;;
      5) vpscmd_run_item vpscmd_svc_action stop ;;
      6) vpscmd_run_item vpscmd_svc_failed ;;
    esac
  done
}

vpscmd_firewall_menu() {
  while true; do
    vpscmd_choose '02 端口与防火墙' '查看直接执行；改规则先确认，删 SSH 放行有防失联保护' \
      '查看当前监听端口' '检查指定端口占用及对应程序、PID' \
      '查看 UFW 防火墙状态' '查看现有防火墙规则' \
      '开放 TCP 端口' '开放 UDP 端口' '同时开放 TCP 和 UDP' \
      '删除 TCP 端口规则' '删除 UDP 端口规则' '同时删除 TCP 和 UDP 规则' \
      '启用 UFW' '关闭 UFW'
    case "$VPSCMD_CHOICE" in
      0) return 0 ;;
      1) vpscmd_run_item vpscmd_fw_listening ;;
      2) vpscmd_run_item vpscmd_fw_port_check ;;
      3) vpscmd_run_item vpscmd_fw_ufw_status ;;
      4) vpscmd_run_item vpscmd_fw_ufw_rules ;;
      5) vpscmd_run_item vpscmd_fw_rule_change allow tcp ;;
      6) vpscmd_run_item vpscmd_fw_rule_change allow udp ;;
      7) vpscmd_run_item vpscmd_fw_rule_change allow both ;;
      8) vpscmd_run_item vpscmd_fw_rule_change delete tcp ;;
      9) vpscmd_run_item vpscmd_fw_rule_change delete udp ;;
      10) vpscmd_run_item vpscmd_fw_rule_change delete both ;;
      11) vpscmd_run_item vpscmd_fw_ufw_enable ;;
      12) vpscmd_run_item vpscmd_fw_ufw_disable ;;
    esac
  done
}

vpscmd_system_menu() {
  while true; do
    vpscmd_choose '03 服务器状态' '只看不改，数据来自系统原生接口' \
      '查看服务器基本信息' '查看 CPU 和系统负载' '查看内存使用情况' \
      '查看 Swap 使用情况' '查看磁盘空间使用情况' \
      '查看 CPU 占用较高的进程' '查看内存占用较高的进程' '查看实时网络流量'
    case "$VPSCMD_CHOICE" in
      0) return 0 ;;
      1) vpscmd_run_item vpscmd_sys_basic ;;
      2) vpscmd_run_item vpscmd_sys_cpu_load ;;
      3) vpscmd_run_item vpscmd_sys_memory ;;
      4) vpscmd_run_item vpscmd_sys_swap ;;
      5) vpscmd_run_item vpscmd_sys_disk ;;
      6) vpscmd_run_item vpscmd_sys_top_cpu ;;
      7) vpscmd_run_item vpscmd_sys_top_mem ;;
      8) vpscmd_run_item vpscmd_sys_traffic ;;
    esac
  done
}

vpscmd_network_menu() {
  while true; do
    vpscmd_choose '04 网络检测' '只检测不改配置，全部带超时' \
      'Ping 指定 IP 或域名' '查询域名 DNS 解析' '测试网站是否可以访问' \
      '测试指定 IP 的 TCP 端口' '检查 IPv4 和 IPv6 网络连接' '查看 VPS 公网 IP'
    case "$VPSCMD_CHOICE" in
      0) return 0 ;;
      1) vpscmd_run_item vpscmd_net_ping ;;
      2) vpscmd_run_item vpscmd_net_dns ;;
      3) vpscmd_run_item vpscmd_net_website ;;
      4) vpscmd_run_item vpscmd_net_tcp ;;
      5) vpscmd_run_item vpscmd_net_ip_stack ;;
      6) vpscmd_run_item vpscmd_net_public_ip ;;
    esac
  done
}

vpscmd_package_menu() {
  while true; do
    vpscmd_choose '05 软件管理' '升级装卸先模拟预览，关键包拒绝卸载' \
      '更新软件包列表' '查看可更新的软件' '更新已安装的软件' \
      '安装软件' '卸载软件'
    case "$VPSCMD_CHOICE" in
      0) return 0 ;;
      1) vpscmd_run_item vpscmd_pkg_update_list ;;
      2) vpscmd_run_item vpscmd_pkg_list_upgradable ;;
      3) vpscmd_run_item vpscmd_pkg_upgrade ;;
      4) vpscmd_run_item vpscmd_pkg_install ;;
      5) vpscmd_run_item vpscmd_pkg_remove ;;
    esac
  done
}

vpscmd_log_menu() {
  while true; do
    vpscmd_choose '06 日志排查' '只看日志，区分无记录与无法获取' \
      '查看指定服务最近日志' '查看指定服务错误日志' '实时查看指定服务日志' \
      '查看指定服务启动失败原因' '查看系统错误日志' '查看内核异常信息' \
      '查看 OOM 内存不足记录'
    case "$VPSCMD_CHOICE" in
      0) return 0 ;;
      1) vpscmd_run_item vpscmd_log_service recent ;;
      2) vpscmd_run_item vpscmd_log_service error ;;
      3) vpscmd_run_item vpscmd_log_service follow ;;
      4) vpscmd_run_item vpscmd_log_service failed ;;
      5) vpscmd_run_item vpscmd_log_system_error ;;
      6) vpscmd_run_item vpscmd_log_kernel ;;
      7) vpscmd_run_item vpscmd_log_oom ;;
    esac
  done
}

vpscmd_ssh_time_menu() {
  while true; do
    vpscmd_choose '07 SSH、安全与时间' '查看直接执行；改时区与重启先确认' \
      '查看 SSH 服务状态' '查看 SSH 实际监听端口' '查看当前登录会话' \
      '查看 SSH 历史成功登录记录' '查看 SSH 登录失败记录' \
      '查看当前系统时间和时区' '修改系统时区' '查看系统时间同步状态' \
      '查看系统是否提示需要重启' '重启 VPS'
    case "$VPSCMD_CHOICE" in
      0) return 0 ;;
      1) vpscmd_run_item vpscmd_ssh_status ;;
      2) vpscmd_run_item vpscmd_ssh_ports ;;
      3) vpscmd_run_item vpscmd_ssh_sessions ;;
      4) vpscmd_run_item vpscmd_ssh_login_history success ;;
      5) vpscmd_run_item vpscmd_ssh_login_history fail ;;
      6) vpscmd_run_item vpscmd_time_show ;;
      7) vpscmd_run_item vpscmd_time_set_timezone ;;
      8) vpscmd_run_item vpscmd_time_sync ;;
      9) vpscmd_run_item vpscmd_reboot_required ;;
      10) vpscmd_run_item vpscmd_reboot ;;
    esac
  done
}

# 第三项主菜单：七大分类。Ctrl+C 只回上一级/首页，不误触发危险操作：
# trap 标记后 read 返回失败，choose 按返回处理；子命令收到默认信号。
vpscmd_menu() {
  trap ':' INT
  while true; do
    vpscmd_choose 'VPS 日常运维命令集' '中文菜单调用系统原生命令，不下载脚本、不自动装软件' \
      '01 服务管理' '02 端口与防火墙' '03 服务器状态' '04 网络检测' \
      '05 软件管理' '06 日志排查' '07 SSH、安全与时间'
    case "$VPSCMD_CHOICE" in
      0) break ;;
      1) vpscmd_service_menu ;;
      2) vpscmd_firewall_menu ;;
      3) vpscmd_system_menu ;;
      4) vpscmd_network_menu ;;
      5) vpscmd_package_menu ;;
      6) vpscmd_log_menu ;;
      7) vpscmd_ssh_time_menu ;;
    esac
  done
  trap - INT
  return 0
}
