# shellcheck shell=bash
# 一条龙执行引擎：真正执行修改，但每一步都先备份、后验证、失败回滚。
# 危险操作默认不选（回车=不做，必须明确输入 y）；无交互终端不执行写入。
# 外部命令一律按名字调用（apt-get/systemctl/ufw/...），方便测试用 PATH 假命令。
# 测试模式：VPSDAZI_TEST_MODE=1 且 VPSDAZI_SYSROOT 是绝对路径时，
# 所有系统路径加 SYSROOT 前缀，只写临时目录；否则 SYSROOT 被忽略。

# ---------- 测试模式与路径 ----------

exec_test_mode() {
  [ "${VPSDAZI_TEST_MODE:-}" = "1" ] || return 1
  case "${VPSDAZI_SYSROOT:-}" in
    /*) return 0 ;;
    *) return 1 ;;
  esac
}

# 把系统绝对路径映射到实际写入位置（测试模式加前缀，正式运行原样）
sysroot_path() {
  if exec_test_mode; then
    printf '%s%s\n' "${VPSDAZI_SYSROOT%/}" "$1"
  else
    printf '%s\n' "$1"
  fi
}

_EXEC_BANNER_SHOWN=""
exec_banner() {
  exec_test_mode || return 0
  [ -n "$_EXEC_BANNER_SHOWN" ] && return 0
  _EXEC_BANNER_SHOWN="yes"
  echo "=================================================="
  echo "测试模式：所有系统文件只写到 ${VPSDAZI_SYSROOT} 下面，"
  echo "不会修改这台机器的真实系统配置。"
  echo "=================================================="
}

# ---------- 检测字段安全读取（字段缺失时给默认值，不编造） ----------

# _d <字段名> [默认值]：读 D_* 变量，没检测到就用默认值（默认 unknown）
_d() {
  local name="$1" fallback="${2:-unknown}"
  printf '%s' "${!name:-$fallback}"
}

_exec_is_number() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# ---------- 确认（无交互终端一律不执行） ----------

_exec_is_tty() { [ -t 0 ]; }

# 普通确认：回车=yes，输入 n/no 取消；非 tty 直接返回 1
confirm_yes() {
  local prompt="${1:-继续吗？}" ans
  if ! _exec_is_tty; then
    echo "没有交互终端，不执行写入。需要执行时请在终端里手动运行。"
    return 1
  fi
  printf '%s [回车=是，n=取消] ' "$prompt"
  IFS= read -r ans || return 1
  case "$ans" in
    ''|y|Y|yes|YES) return 0 ;;
    *) echo "已取消。"; return 1 ;;
  esac
}

# 危险确认：必须明确输入 y 或 yes；回车/其他一律取消；非 tty 返回 1
confirm_danger() {
  local prompt="${1:-这是危险操作，确定要做吗？}" ans
  if ! _exec_is_tty; then
    echo "没有交互终端，危险操作不执行。"
    return 1
  fi
  printf '%s [输入 y 才执行，回车=取消] ' "$prompt"
  IFS= read -r ans || return 1
  case "$ans" in
    y|Y|yes|YES) return 0 ;;
    *) echo "已取消，没有做任何修改。"; return 1 ;;
  esac
}

# ---------- 写文件助手：备份 -> 临时文件 -> mv -> 记录 ----------

_EXEC_LAST_BACKUP="none"

# _exec_write_file <实际路径> <模块> <权限> <内容>
# 先 backup_file，再同目录临时文件+mv 原子写入，最后 managed_record+history_append。
# 备份路径记在 _EXEC_LAST_BACKUP，供失败时回滚。
_exec_write_file() {
  local path="$1" module="$2" mode="$3" content="$4"
  local dir tmp before after backup
  dir=$(dirname "$path")
  mkdir -p "$dir" 2>/dev/null || return 1
  before=$(_state_sha256 "$path")
  backup=$(backup_file "$path" "$module") || return 1
  _EXEC_LAST_BACKUP="$backup"
  tmp=$(mktemp "$dir/.vpsdazi.XXXXXX") || return 1
  if ! printf '%s' "$content" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  chmod "$mode" "$tmp" 2>/dev/null
  if ! mv "$tmp" "$path"; then
    rm -f "$tmp"
    return 1
  fi
  after=$(_state_sha256 "$path")
  managed_record "$path" "$before" "$after" "$module" || true
  history_append "$module" "write" "$path（备份：$backup）" || true
  return 0
}

# _exec_restore_file <实际路径> <备份路径|none> <模块>
# 回滚：有备份就还原内容；备份是 none 说明文件原本不存在，直接删掉我们写的。
_exec_restore_file() {
  local path="$1" backup="$2" module="$3" dir tmp
  if [ "$backup" = "none" ] || [ -z "$backup" ]; then
    rm -f "$path"
    history_append "$module" "rollback" "删除新建文件 $path" || true
    return 0
  fi
  dir=$(dirname "$path")
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp=$(mktemp "$dir/.vpsdazi.XXXXXX") || return 1
  if ! cp -a "$backup" "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  if ! mv "$tmp" "$path"; then
    rm -f "$tmp"
    return 1
  fi
  history_append "$module" "rollback" "已还原 $path（来自 $backup）" || true
  return 0
}

# ---------- 执行前检查 ----------

# cloud-init 还在跑或 apt 被占用时返回 0（忙），否则返回 1
_exec_system_busy() {
  if [ "$(_d D_CLOUD_INIT_RUNNING no)" = "yes" ]; then
    echo "cloud-init 还在初始化（云厂商的开机脚本），等它跑完再改系统更安全。"
    return 0
  fi
  if [ "$(_d D_APT_BUSY no)" = "yes" ]; then
    echo "软件包管理器正被别的进程占用，等它结束再继续。"
    return 0
  fi
  return 1
}

# 执行前检查：root、交互终端、支持等级、cloud-init/apt 忙碌等待。
# 全部通过返回 0；任一不通过说明原因并返回 1（只给方案，不执行写入）。
exec_preflight() {
  local level waited=0 max_wait interval
  exec_banner
  if ! _exec_is_tty; then
    echo "没有交互终端：只打印方案，不执行任何写入。"
    return 1
  fi
  if [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    if command -v sudo >/dev/null 2>&1; then
      echo "修改系统需要管理员权限。请用 sudo 重新运行：sudo vpsdazi"
    else
      echo "修改系统需要管理员权限。请切换到 root 用户后重新运行。"
    fi
    return 1
  fi
  # 还没检测过就先检测，保证支持等级判断有依据
  if [ -z "${D_OS_ID:-}" ] && command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  level="unknown-os"
  if command -v detect_support_level >/dev/null 2>&1; then
    level=$(detect_support_level)
  fi
  case "$level" in
    supported) ;;
    ubuntu-untested)
      echo "Ubuntu 尚未完成实机测试：现在只给方案，不开放写入。等实测通过后会开放。"
      return 1
      ;;
    debian-untested)
      echo "这个 Debian 版本尚未实测：现在只给方案，不开放写入。"
      return 1
      ;;
    *)
      echo "没有识别为受支持的系统（Debian 12/13）：只做只读体检，不执行写入。"
      return 1
      ;;
  esac
  # cloud-init 运行中 / apt 被占：轮询等待，最多 120 秒，超时中止
  max_wait="${VPSDAZI_PREFLIGHT_WAIT_SEC:-120}"
  interval="${VPSDAZI_PREFLIGHT_INTERVAL_SEC:-5}"
  _exec_is_number "$max_wait" || max_wait=120
  _exec_is_number "$interval" || interval=5
  while _exec_system_busy; do
    if [ "$waited" -ge "$max_wait" ]; then
      echo "等了 ${max_wait} 秒系统还在忙，先中止，没有做任何修改。稍后再试。"
      return 1
    fi
    echo "等待中……（已等 ${waited} 秒，最多等 ${max_wait} 秒）"
    sleep "$interval"
    waited=$((waited + interval))
    if command -v detect_collect >/dev/null 2>&1; then
      detect_collect
    fi
  done
  if [ "$(_d D_PROTECT_MODE no)" = "yes" ]; then
    echo "提醒：这台机器检测到已有业务（保护模式）。普通项会照常逐步确认，"
    echo "危险项会额外警告；拿不准的就选取消，先看清再动。"
  fi
  return 0
}

# ---------- 普通步：基础软件包 ----------

# 只装检测确认缺失的基础包；不做大版本升级、不自动重启。
# 返回 0 完成/已符合，1 失败，2 跳过（缺失情况无法确认）。
step_apt_base() {
  local missing pkg
  local -a pkgs=()
  missing=$(_d D_PKG_MISSING unknown)
  case "$missing" in
    none|"")
      echo "基础工具都齐了，不需要安装。"
      return 0
      ;;
    unknown)
      echo "无法确认缺哪些基础工具，这一步跳过，不盲目安装。"
      return 2
      ;;
  esac
  # 包名逐个校验，只允许发行版包名的合法字符，防止把怪东西传给 apt
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a raw=($missing)
  IFS="$old_ifs"
  for pkg in "${raw[@]}"; do
    pkg=$(printf '%s' "$pkg" | tr -d ' ')
    [ -n "$pkg" ] || continue
    if printf '%s' "$pkg" | grep -Eq '^[a-z0-9][a-z0-9+.-]*$'; then
      pkgs+=("$pkg")
    else
      echo "跳过不合法的包名：$pkg"
    fi
  done
  if [ "${#pkgs[@]}" -eq 0 ]; then
    echo "没有可安装的合法包名，这一步跳过。"
    return 2
  fi
  echo "将安装缺失的基础工具：${pkgs[*]}（只装缺的，不升级整个系统）"
  if ! apt-get update; then
    echo "apt-get update 失败，这一步中止，没有安装任何东西。"
    history_append "apt-base" "fail" "apt-get update 失败" || true
    return 1
  fi
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"; then
    echo "安装失败。已装上的包保留（卸载反而可能影响别的软件），请看上面的报错。"
    history_append "apt-base" "fail" "安装失败：${pkgs[*]}" || true
    return 1
  fi
  for pkg in "${pkgs[@]}"; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      echo "验证失败：$pkg 装完后仍查不到，这一步算失败。"
      history_append "apt-base" "fail" "验证失败：$pkg" || true
      return 1
    fi
  done
  echo "基础工具安装完成：${pkgs[*]}"
  history_append "apt-base" "install" "${pkgs[*]}" || true
  return 0
}

# ---------- 普通步：时区与时间同步 ----------

# 时区不是 Asia/Shanghai 才改；时间未同步且同步服务是系统自带/没有时开启 NTP。
# 已有 chrony/ntpd 就不动，只报告。返回 0 完成/已符合，1 失败已回滚，2 跳过。
step_timezone() {
  local tz sync service did=0 skipped=0 current backup
  tz=$(_d D_TIMEZONE unknown)
  sync=$(_d D_TIMESYNC unknown)
  service=$(_d D_TIMESYNC_SERVICE unknown)
  if [ "$tz" = "Asia/Shanghai" ]; then
    echo "时区已经是 Asia/Shanghai，不重复修改。"
  elif [ "$tz" = "unknown" ]; then
    echo "无法确认当前时区，时区这一步跳过，先确认再改。"
    skipped=1
  else
    backup=$(backup_file "$(sysroot_path /etc/localtime)" "timezone") || backup="none"
    echo "把时区从 $tz 改为 Asia/Shanghai（方便看日志对时间；原时区已记录，可改回）。"
    if ! timedatectl set-timezone Asia/Shanghai; then
      echo "改时区失败，没有生效。"
      history_append "timezone" "fail" "set-timezone 失败（原时区 $tz）" || true
      return 1
    fi
    current=$(timedatectl show -p Timezone --value 2>/dev/null)
    if [ "$current" != "Asia/Shanghai" ]; then
      echo "验证失败：改完后时区是 ${current:-无法确认}，正在改回 $tz。"
      timedatectl set-timezone "$tz" >/dev/null 2>&1 || true
      history_append "timezone" "rollback" "验证失败，已改回 $tz（备份：$backup）" || true
      return 1
    fi
    managed_record "$(sysroot_path /etc/localtime)" "tz:$tz" "tz:Asia/Shanghai" "timezone" || true
    history_append "timezone" "set" "$tz -> Asia/Shanghai（备份：$backup）" || true
    echo "时区已改为 Asia/Shanghai。"
    did=1
  fi
  if [ "$sync" = "yes" ]; then
    echo "系统时间已同步，保留现有同步服务。"
  elif [ "$sync" = "no" ]; then
    case "$service" in
      systemd-timesyncd|none)
        echo "时间未同步，开启系统自带的时间同步（NTP）。"
        if timedatectl set-ntp true; then
          current=$(timedatectl show -p NTP --value 2>/dev/null)
          if [ "$current" = "yes" ]; then
            echo "时间同步已开启（刚开启时可能需要几分钟才完全对准）。"
            history_append "timezone" "ntp-on" "timedatectl set-ntp true" || true
            did=1
          else
            echo "时间同步开启后验证未通过（NTP=${current:-无法确认}），请稍后复查。"
            history_append "timezone" "fail" "set-ntp 后验证未通过" || true
            return 1
          fi
        else
          echo "开启时间同步失败。"
          history_append "timezone" "fail" "set-ntp true 失败" || true
          return 1
        fi
        ;;
      chrony|ntpd)
        echo "已有 $service 在负责时间同步，不动它；未同步请查它的状态。"
        skipped=1
        ;;
      *)
        echo "无法确认现有时间同步服务，不另装一套，这部分跳过。"
        skipped=1
        ;;
    esac
  else
    echo "无法确认时间同步状态，这部分跳过。"
    skipped=1
  fi
  if [ "$did" -eq 1 ]; then return 0; fi
  if [ "$skipped" -eq 1 ] && [ "$tz" != "Asia/Shanghai" ] && [ "$sync" != "yes" ]; then
    return 2
  fi
  return 0
}

# ---------- 普通步：系统日志上限 ----------

# 按磁盘总量分档给 journald 设 SystemMaxUse，只写配置片段，不删旧日志。
# 已有同等或更小的限额则跳过。返回 0/1/2 同上。
step_journal() {
  local total_raw total_gb limit_mb limit current_raw current_mb path content backup
  total_raw=$(_d D_DISK_TOTAL unknown)
  total_gb=""
  case "$total_raw" in
    *T) total_gb=$(printf '%s' "$total_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1024}') ;;
    *G) total_gb=$(printf '%s' "$total_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1}') ;;
    *M) total_gb=0 ;;
    *) total_gb="" ;;
  esac
  if [ -z "$total_gb" ] || ! _exec_is_number "$total_gb"; then
    echo "无法确认磁盘大小，日志上限这一步跳过，不套参数。"
    return 2
  fi
  if [ "$total_gb" -lt 20 ]; then limit_mb=64
  elif [ "$total_gb" -lt 50 ]; then limit_mb=128
  elif [ "$total_gb" -lt 100 ]; then limit_mb=256
  else limit_mb=512; fi
  limit="${limit_mb}M"
  current_raw=$(_d D_JOURNAL_LIMIT unset)
  current_mb=""
  case "$current_raw" in
    *G) current_mb=$(printf '%s' "$current_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1*1024}') ;;
    *M) current_mb=$(printf '%s' "$current_raw" | sed 's/[^0-9.]//g' | awk '{printf "%d", $1}') ;;
    *K) current_mb=0 ;;
  esac
  if [ -n "$current_mb" ] && _exec_is_number "$current_mb" && [ "$current_mb" -le "$limit_mb" ]; then
    echo "系统日志已有上限 ${current_raw}，不比建议的 $limit 大，保持现状。"
    return 0
  fi
  path=$(sysroot_path /etc/systemd/journald.conf.d/99-vpsdazi.conf)
  content="[Journal]
SystemMaxUse=$limit
"
  echo "给系统日志设上限 $limit（磁盘约 ${total_gb}G；只限额，不默认删旧日志）。"
  if ! _exec_write_file "$path" "journal" 644 "$content"; then
    echo "写入日志配置失败，没有生效。"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! systemctl restart systemd-journald; then
    echo "重启日志服务失败，正在还原配置。"
    _exec_restore_file "$path" "$backup" "journal"
    systemctl restart systemd-journald >/dev/null 2>&1 || true
    return 1
  fi
  if ! grep -qx "SystemMaxUse=$limit" "$path" 2>/dev/null; then
    echo "验证失败：配置文件里没有预期的上限，正在还原。"
    _exec_restore_file "$path" "$backup" "journal"
    systemctl restart systemd-journald >/dev/null 2>&1 || true
    return 1
  fi
  echo "系统日志上限已设为 $limit。"
  return 0
}

# ---------- 普通步：内存兜底（ZRAM / Swap） ----------

_exec_is_container() {
  case "$(_d D_VIRT unknown)" in
    lxc|docker|openvz|podman|container*|systemd-nspawn) return 0 ;;
    *) return 1 ;;
  esac
}

# 证据判断：已有合理 swap/zram 跳过；容器跳过；内存大且无 OOM 跳过。
# 需要兜底时小内存优先 ZRAM，否则 swapfile。失败全回滚。返回 0/1/2。
step_swap() {
  local mem swap_mb oom free_gb size_mb path fstab fstab_backup content
  mem=$(_d D_MEM_MB unknown)
  swap_mb=$(_d D_SWAP_MB 0)
  oom=$(_d D_OOM_COUNT unknown)
  if _exec_is_container; then
    echo "这是容器环境（$(_d D_VIRT)），Swap 由宿主机管理，里面改不了，这一步跳过。"
    return 2
  fi
  if [ "$(_d D_ZRAM no)" = "yes" ]; then
    echo "已启用 ZRAM 内存兜底，保留现状，不叠加第二种机制。"
    return 0
  fi
  if ! _exec_is_number "$mem"; then
    echo "无法确认内存大小，内存兜底这一步跳过。"
    return 2
  fi
  if _exec_is_number "$swap_mb" && [ "$swap_mb" -gt 0 ]; then
    # 已有 swap 且不算太小（至少内存一半、上限 1G）就保留
    local reasonable=$((mem / 2))
    [ "$reasonable" -gt 1024 ] && reasonable=1024
    if [ "$swap_mb" -ge "$reasonable" ]; then
      echo "已有 ${swap_mb} MB Swap，大小合理，保留现状。"
      return 0
    fi
    echo "已有 Swap 只有 ${swap_mb} MB，偏小，继续评估补充兜底。"
  fi
  if [ "$mem" -gt 4096 ]; then
    if _exec_is_number "$oom" && [ "$oom" -gt 0 ]; then
      echo "内存不小但有 OOM（内存不够杀进程）记录，继续配置兜底。"
    else
      echo "内存 ${mem} MB 且没有内存不够的证据，保持现状，不硬加 Swap。"
      return 2
    fi
  fi
  # 小内存优先 ZRAM：装得上就用，装不上退回 swapfile
  if [ "$mem" -le 2048 ]; then
    if _step_swap_zram "$mem"; then
      return 0
    fi
    echo "ZRAM 没配成，改用 swapfile 兜底。"
  fi
  # swapfile 大小：min(内存, 2048MB)，且不超过可用磁盘的 25%
  size_mb="$mem"
  [ "$size_mb" -gt 2048 ] && size_mb=2048
  free_gb=$(_d D_DISK_FREE_GB unknown)
  if _exec_is_number "$free_gb"; then
    if [ "$free_gb" -lt 1 ]; then
      echo "可用磁盘不到 1G，先清理空间再考虑 Swap，这一步跳过。"
      return 2
    fi
    local cap_mb=$((free_gb * 256))
    [ "$size_mb" -gt "$cap_mb" ] && size_mb="$cap_mb"
  fi
  if [ "$size_mb" -lt 128 ]; then
    echo "算出的 Swap 太小（${size_mb} MB），没有意义，这一步跳过。"
    return 2
  fi
  path=$(sysroot_path /swapfile)
  if [ -e "$path" ]; then
    echo "已存在 /swapfile 文件，为避免覆盖未知文件，这一步跳过，请先人工确认。"
    return 2
  fi
  echo "创建 ${size_mb} MB swapfile 作为内存兜底（内存不够时避免程序被系统杀掉）。"
  if ! fallocate -l "${size_mb}M" "$path" 2>/dev/null; then
    echo "fallocate 创建失败，改用 dd 创建（稍慢）。"
    if ! dd if=/dev/zero of="$path" bs=1M count="$size_mb" status=none 2>/dev/null; then
      echo "swapfile 创建失败，正在清理。"
      rm -f "$path"
      history_append "swap" "fail" "swapfile 创建失败" || true
      return 1
    fi
  fi
  chmod 600 "$path" 2>/dev/null
  if ! mkswap "$path" >/dev/null 2>&1 || ! swapon "$path" 2>/dev/null; then
    echo "启用 swapfile 失败，正在清理回滚。"
    swapoff "$path" >/dev/null 2>&1 || true
    rm -f "$path"
    history_append "swap" "fail" "mkswap/swapon 失败，已清理" || true
    return 1
  fi
  if ! grep -q "$path" "$(sysroot_path /proc/swaps)" 2>/dev/null; then
    echo "验证失败：系统 Swap 列表里没有新文件，正在回滚。"
    swapoff "$path" >/dev/null 2>&1 || true
    rm -f "$path"
    history_append "swap" "rollback" "验证失败，已关闭并删除 swapfile" || true
    return 1
  fi
  # 写 fstab 让重启后自动启用；带 # vpsdazi 标记，方便以后识别和撤销
  fstab=$(sysroot_path /etc/fstab)
  fstab_backup=$(backup_file "$fstab" "swap") || fstab_backup="none"
  if grep -q '# vpsdazi' "$fstab" 2>/dev/null && grep -q '^/swapfile' "$fstab" 2>/dev/null; then
    echo "fstab 里已有 vpsdazi 的 Swap 记录，不重复添加。"
  else
    content=""
    [ -f "$fstab" ] && content=$(cat "$fstab")
    [ -n "$content" ] && content="${content}
"
    content="${content}/swapfile none swap sw 0 0 # vpsdazi
"
    if ! _exec_write_file "$fstab" "swap" 644 "$content"; then
      echo "写 fstab 失败，正在回滚（关闭并删除 swapfile）。"
      swapoff "$path" >/dev/null 2>&1 || true
      rm -f "$path"
      _exec_restore_file "$fstab" "$fstab_backup" "swap"
      return 1
    fi
  fi
  managed_record "$path" "none" "size:${size_mb}M" "swap" || true
  history_append "swap" "swapfile" "已启用 ${size_mb} MB /swapfile 并写入 fstab" || true
  echo "内存兜底已启用：${size_mb} MB swapfile，重启后也会自动启用。"
  echo "想撤销：swapoff /swapfile，删掉 fstab 里带 # vpsdazi 的那行，再删 /swapfile。"
  return 0
}

# ZRAM 子步：装 systemd-zram-generator、写配置、启动、验证。失败回滚并返回 1。
_step_swap_zram() {
  local mem="$1" size_mb path content backup swaps
  size_mb=$((mem / 2))
  [ "$size_mb" -lt 128 ] && size_mb=128
  [ "$size_mb" -gt 2048 ] && size_mb=2048
  echo "内存较小，优先用 ZRAM（压缩内存做兜底，不占硬盘、速度快）。"
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y systemd-zram-generator; then
    echo "systemd-zram-generator 安装失败。"
    history_append "swap" "fail" "zram 包安装失败" || true
    return 1
  fi
  path=$(sysroot_path /etc/systemd/zram-generator.conf)
  content="[zram0]
zram-size = $size_mb
compression-algorithm = zstd
"
  if ! _exec_write_file "$path" "swap" 644 "$content"; then
    echo "写 ZRAM 配置失败。"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  systemctl daemon-reload >/dev/null 2>&1 || true
  if ! systemctl start systemd-zram-setup@zram0.service; then
    echo "ZRAM 启动失败，正在还原配置。"
    _exec_restore_file "$path" "$backup" "swap"
    systemctl daemon-reload >/dev/null 2>&1 || true
    return 1
  fi
  swaps=$(sysroot_path /proc/swaps)
  if ! grep -q 'zram' "$swaps" 2>/dev/null; then
    echo "验证失败：Swap 列表里没有 zram，正在回滚。"
    systemctl stop systemd-zram-setup@zram0.service >/dev/null 2>&1 || true
    _exec_restore_file "$path" "$backup" "swap"
    systemctl daemon-reload >/dev/null 2>&1 || true
    return 1
  fi
  history_append "swap" "zram" "已启用 ${size_mb} MB ZRAM" || true
  echo "内存兜底已启用：${size_mb} MB ZRAM。"
  echo "想撤销：systemctl stop systemd-zram-setup@zram0，删掉 /etc/systemd/zram-generator.conf。"
  return 0
}

# ---------- 普通步：BBR ----------

# 内核支持才启用原生 BBR（不换内核、不套参数表）。失败删配置并恢复原值。
step_bbr() {
  local path content backup old_cc old_qdisc current
  if [ "$(_d D_BBR unknown)" = "bbr" ]; then
    echo "已启用 BBR，保持现状。"
    return 0
  fi
  if _exec_is_container; then
    echo "容器环境改不了宿主机的网络算法，这一步跳过。"
    return 2
  fi
  if [ "$(_d D_BBR_AVAILABLE unknown)" != "yes" ]; then
    echo "无法确认内核支持 BBR（或明确不支持），这一步跳过，不换内核硬上。"
    return 2
  fi
  old_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  [ -n "$old_cc" ] || old_cc=$(_d D_BBR unknown)
  old_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  [ -n "$old_qdisc" ] || old_qdisc=$(_d D_QDISC unknown)
  path=$(sysroot_path /etc/sysctl.d/99-vpsdazi-bbr.conf)
  content="# vpsdazi：启用原生 BBR
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
"
  echo "启用 BBR（当前算法：$old_cc）。只写一个配置片段，方便撤销。"
  if ! _exec_write_file "$path" "bbr" 644 "$content"; then
    echo "写 BBR 配置失败，没有生效。"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  sysctl -p "$path" >/dev/null 2>&1 || true
  current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  if [ "$current" != "bbr" ]; then
    echo "验证失败：当前算法仍是 ${current:-无法确认}，正在回滚。"
    _exec_restore_file "$path" "$backup" "bbr"
    if [ "$old_cc" != "unknown" ] && [ -n "$old_cc" ]; then
      sysctl -w "net.ipv4.tcp_congestion_control=$old_cc" >/dev/null 2>&1 || true
    fi
    if [ "$old_qdisc" != "unknown" ] && [ -n "$old_qdisc" ]; then
      sysctl -w "net.core.default_qdisc=$old_qdisc" >/dev/null 2>&1 || true
    fi
    history_append "bbr" "rollback" "验证失败，已恢复 $old_cc" || true
    return 1
  fi
  history_append "bbr" "enable" "$old_cc -> bbr" || true
  echo "BBR 已启用。想撤销：删掉 /etc/sysctl.d/99-vpsdazi-bbr.conf 后重启，或改回原算法 $old_cc。"
  return 0
}

# ---------- SSH 公共助手 ----------

# 当前用户的 authorized_keys 实际路径（root 用 /root）
_exec_authorized_keys() {
  local home
  if [ "$(id -u 2>/dev/null || echo 1000)" = "0" ]; then
    home="/root"
  else
    home="${HOME:-/nonexistent-home}"
  fi
  sysroot_path "$home/.ssh/authorized_keys"
}

_exec_pubkey_line_valid() {
  printf '%s' "$1" | grep -Eq '^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]][A-Za-z0-9+/=]+([[:space:]].*)?$'
}

_exec_authorized_keys_has_key() {
  local f
  f=$(_exec_authorized_keys)
  [ -f "$f" ] || return 1
  grep -Eq '^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]][A-Za-z0-9+/=]+' "$f"
}

# reload SSH 服务：Debian 是 ssh，其他发行版可能是 sshd，哪个能用用哪个
_exec_ssh_reload() {
  if systemctl reload ssh 2>/dev/null; then return 0; fi
  if systemctl reload sshd 2>/dev/null; then return 0; fi
  return 1
}

_exec_has_systemd_run() { command -v systemd-run >/dev/null 2>&1; }

# 限时自动恢复：10 分钟后自动还原配置并 reload，防止改错 SSH 把自己锁在外面。
# 成功打印取消命令；systemd-run 不可用返回 2；调度失败返回 1。
# _exec_ssh_timed_restore <配置文件> <备份|none> <模块>
_exec_ssh_timed_restore() {
  local conf="$1" backup="$2" module="$3" unit restore_cmd
  if ! _exec_has_systemd_run; then
    return 2
  fi
  unit="vpsdazi-ssh-restore-$(date '+%Y%m%d%H%M%S')"
  if [ "$backup" = "none" ] || [ -z "$backup" ]; then
    restore_cmd="rm -f '$conf'"
  else
    restore_cmd="cp -a '$backup' '$conf'"
  fi
  restore_cmd="$restore_cmd; systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true"
  if systemd-run --on-active=10min --unit="$unit" /bin/sh -c "$restore_cmd" >/dev/null 2>&1; then
    echo "安全网已启动：10 分钟后会自动恢复原来的 SSH 配置。"
    echo "确认新方式能正常登录后，运行下面这条命令取消自动恢复："
    echo "  systemctl stop ${unit}.timer"
    history_append "$module" "timed-restore" "10 分钟自动恢复已调度（$unit），取消：systemctl stop ${unit}.timer" || true
    return 0
  fi
  echo "警告：自动恢复调度失败，没有安全网。手动恢复命令："
  echo "  $restore_cmd"
  history_append "$module" "warn" "自动恢复调度失败，手动恢复：$restore_cmd" || true
  return 1
}

# ---------- 危险步：添加 SSH 公钥 ----------

# 用户粘贴公钥（不是私钥！），校验格式后写入 authorized_keys。
# 空输入=跳过返回 2；格式不对返回 2 不写入。
step_ssh_pubkey() {
  local key f dir content
  if ! _exec_is_tty; then
    echo "添加公钥需要交互终端粘贴，这一步跳过。"
    return 2
  fi
  echo "把你的 SSH 公钥整行粘贴进来（以 ssh-ed25519 或 ssh-rsa 开头的那一行）。"
  echo "注意：是公钥，不是私钥；私钥永远不要发到服务器上。直接回车=跳过这一步。"
  printf '公钥：'
  IFS= read -r key || return 2
  if [ -z "$key" ]; then
    echo "已跳过添加公钥。"
    return 2
  fi
  if ! _exec_pubkey_line_valid "$key"; then
    echo "这行不像合法的 SSH 公钥（应以 ssh-ed25519/ssh-rsa/ecdsa 开头），没有写入。"
    return 2
  fi
  f=$(_exec_authorized_keys)
  dir=$(dirname "$f")
  mkdir -p "$dir" 2>/dev/null || return 1
  chmod 700 "$dir" 2>/dev/null
  if [ -f "$f" ] && grep -Fxq "$key" "$f"; then
    echo "这把公钥已经在 authorized_keys 里了，不重复添加。"
    return 0
  fi
  content=""
  [ -f "$f" ] && content=$(cat "$f")
  [ -n "$content" ] && content="${content}
"
  content="${content}${key}
"
  if ! _exec_write_file "$f" "ssh-pubkey" 600 "$content"; then
    echo "写入 authorized_keys 失败。"
    return 1
  fi
  chmod 700 "$dir" 2>/dev/null
  echo "公钥已添加。现在不要关这个窗口，另外开一个终端试着用密钥登录一次；"
  echo "能登录成功，再回来考虑关闭密码登录。"
  return 0
}

# ---------- 危险步：关闭 SSH 密码登录 ----------

# 前置：authorized_keys 有有效公钥且检测确认公钥登录开启；
# 用户必须危险确认 + 输入 verified 表示已用新方式登录成功；
# sshd -t 校验、reload、sshd -T 验证，任一失败回滚；成功后挂 10 分钟自动恢复。
step_ssh_password_off() {
  local conf content backup other ans
  if [ "$(_d D_SSH_PASSWORD unknown)" = "no" ]; then
    echo "密码登录已经关闭，保持现状。"
    return 0
  fi
  if ! _exec_authorized_keys_has_key; then
    echo "拒绝执行：authorized_keys 里没有有效公钥。先添加公钥并验证能登录，"
    echo "否则关掉密码就把自己锁在服务器外面了。"
    return 2
  fi
  if [ "$(_d D_SSH_PUBKEY unknown)" != "yes" ]; then
    echo "拒绝执行：无法确认 SSH 公钥登录已开启（检测值：$(_d D_SSH_PUBKEY unknown)）。"
    echo "先确认公钥能登录，再来关密码。"
    return 2
  fi
  # sshd 以先读到的值为准，我们的片段用 00- 前缀排最前，优先于
  # 50-cloud-init.conf 等其他片段；主配置里若在 Include 之前写了
  # PasswordAuthentication yes 仍可能覆盖，最终以 sshd -T 验证兜底回滚。
  other=$(grep -rls '^[[:space:]]*PasswordAuthentication[[:space:]]\+yes' \
    "$(sysroot_path /etc/ssh/sshd_config.d)" "$(sysroot_path /etc/ssh/sshd_config)" 2>/dev/null | head -n 1)
  if [ -n "$other" ]; then
    echo "提醒：$other 里写了允许密码登录。我们的设置排在最前、优先于其他片段，"
    echo "但最终以验证结果为准；验证没通过会自动回滚，届时需要先改那个文件。"
  fi
  if ! confirm_danger "关闭 SSH 密码登录后，只能用密钥登录。确定要关吗？"; then
    return 2
  fi
  echo "请确认：你已经另外开一个终端，用密钥成功登录过这台机器。"
  printf '确认无误请输入 verified（其他输入=取消）：'
  IFS= read -r ans || return 2
  if [ "$ans" != "verified" ]; then
    echo "没有输入 verified，已取消，没有做任何修改。先验证密钥登录再来。"
    return 2
  fi
  if ! _exec_has_systemd_run; then
    echo "警告：这台机器没有 systemd-run，无法设置 10 分钟自动恢复安全网。"
    echo "如果改完登录不了，只能通过云厂商控制台救援。"
    if ! confirm_danger "没有自动恢复安全网，仍要关闭密码登录吗？"; then
      return 2
    fi
  fi
  conf=$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi.conf)
  content="# vpsdazi：关闭 SSH 密码登录，只允许密钥
PasswordAuthentication no
KbdInteractiveAuthentication no
"
  if ! _exec_write_file "$conf" "ssh-password-off" 644 "$content"; then
    echo "写入 SSH 配置失败，没有生效。"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! sshd -t 2>/dev/null; then
    echo "sshd 配置校验失败，正在回滚，没有生效。"
    _exec_restore_file "$conf" "$backup" "ssh-password-off"
    return 1
  fi
  if ! _exec_ssh_reload; then
    echo "SSH 服务 reload 失败，正在回滚配置。"
    _exec_restore_file "$conf" "$backup" "ssh-password-off"
    _exec_ssh_reload || true
    return 1
  fi
  if ! sshd -T 2>/dev/null | grep -qi '^passwordauthentication no'; then
    echo "验证失败：密码登录仍未关闭（可能被主配置覆盖），正在回滚。"
    _exec_restore_file "$conf" "$backup" "ssh-password-off"
    _exec_ssh_reload || true
    history_append "ssh-password-off" "rollback" "sshd -T 验证未通过" || true
    return 1
  fi
  echo "密码登录已关闭，现在只能用密钥登录。"
  _exec_ssh_timed_restore "$conf" "$backup" "ssh-password-off" || true
  echo "想恢复密码登录：删掉 /etc/ssh/sshd_config.d/00-vpsdazi.conf，再 systemctl reload ssh。"
  return 0
}

# ---------- 危险步：改 SSH 端口（双监听，绝不关旧端口） ----------

# 新端口与旧端口同时监听；UFW 已启用时先放行新端口。
# 旧端口保留，验证新端口登录成功后由用户再回来关旧端口，本步绝不关。
step_ssh_port() {
  local old_ports new_port conf content backup p
  old_ports=$(_d D_SSH_PORTS unknown)
  if [ "$old_ports" = "unknown" ] || [ -z "$old_ports" ]; then
    echo "拒绝执行：无法确认 SSH 当前监听端口。不知道旧端口就改，"
    echo "没法保证旧入口保留，可能把自己锁在外面。"
    return 2
  fi
  if ! _exec_is_tty; then
    echo "改 SSH 端口需要交互终端，这一步跳过。"
    return 2
  fi
  echo "当前 SSH 端口：$old_ports。改端口会新旧双监听，旧端口不会关。"
  printf '输入新端口（1024-65535，直接回车=跳过）：'
  IFS= read -r new_port || return 2
  if [ -z "$new_port" ]; then
    echo "已跳过改端口。"
    return 2
  fi
  if ! _exec_is_number "$new_port" || [ "$new_port" -lt 1024 ] || [ "$new_port" -gt 65535 ]; then
    echo "端口不合法：$new_port（要 1024-65535 的数字），没有做任何修改。"
    return 2
  fi
  case ",$old_ports," in
    *",$new_port,"*)
      echo "新端口和现有端口相同，不需要改。"
      return 0
      ;;
  esac
  case ",$(_d D_LISTENERS unknown)," in
    *",$new_port,"*)
      echo "端口 $new_port 已被其他程序监听，换一个再试。没有做任何修改。"
      return 2
      ;;
  esac
  if ! confirm_danger "将让 SSH 同时监听旧端口 $old_ports 和新端口 $new_port，确定吗？"; then
    return 2
  fi
  if [ "$(_d D_FW unknown)" = "ufw-active" ]; then
    echo "UFW 已启用，先放行新端口 $new_port，避免改完连不上。"
    if ! ufw allow "$new_port/tcp"; then
      echo "UFW 放行新端口失败，这一步中止，SSH 配置未改。"
      history_append "ssh-port" "fail" "ufw allow $new_port 失败" || true
      return 1
    fi
    history_append "ssh-port" "ufw-allow" "$new_port/tcp" || true
  fi
  # Port 指令会累积；把旧端口也写进来，保证双监听（只写新端口会关掉默认旧端口）
  content="# vpsdazi：SSH 双监听（旧端口保留，验证新端口后再手动关旧）
"
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a olds=($old_ports)
  IFS="$old_ifs"
  for p in "${olds[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" && content="${content}Port $p
"
  done
  content="${content}Port $new_port
"
  conf=$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi-port.conf)
  if ! _exec_write_file "$conf" "ssh-port" 644 "$content"; then
    echo "写入 SSH 端口配置失败，没有生效。"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! sshd -t 2>/dev/null; then
    echo "sshd 配置校验失败，正在回滚，没有生效。"
    _exec_restore_file "$conf" "$backup" "ssh-port"
    return 1
  fi
  if ! _exec_ssh_reload; then
    echo "SSH 服务 reload 失败，正在回滚配置。"
    _exec_restore_file "$conf" "$backup" "ssh-port"
    _exec_ssh_reload || true
    return 1
  fi
  if ! sshd -T 2>/dev/null | grep -q "^port $new_port\$"; then
    echo "验证失败：SSH 没有监听新端口 $new_port，正在回滚。"
    _exec_restore_file "$conf" "$backup" "ssh-port"
    _exec_ssh_reload || true
    history_append "ssh-port" "rollback" "新端口 $new_port 未监听" || true
    return 1
  fi
  echo "SSH 现在同时监听旧端口 $old_ports 和新端口 $new_port。"
  echo "请另外开一个终端，用新端口试登录：ssh -p $new_port 用户名@服务器地址"
  echo "确认新端口能登录后，再回来关旧端口（删掉配置里的旧 Port 行）；本步没有关旧端口。"
  if ! _exec_has_systemd_run; then
    echo "警告：没有 systemd-run 自动恢复安全网；好在旧端口还开着，风险较低。"
  fi
  _exec_ssh_timed_restore "$conf" "$backup" "ssh-port" || true
  return 0
}

# ---------- 危险步：UFW 防火墙 ----------

# SSH 端口无法确认就拒绝；先放行 SSH，再设默认策略，最后启用。
# 验证失败回滚 disable（仅当原本未启用）。原本已启用则只补 SSH 放行。
step_ufw() {
  local ports confidence p status was_active=0
  ports=$(_d D_SSH_PORTS unknown)
  confidence=$(_d D_SSH_PORTS_CONFIDENCE unknown)
  if [ "$ports" = "unknown" ] || [ -z "$ports" ] || [ "$confidence" = "unknown" ]; then
    echo "拒绝执行：无法确认 SSH 实际监听端口（端口：$ports，置信度：$confidence）。"
    echo "不知道 SSH 入口就开防火墙，可能把自己锁在外面。先确认端口再来。"
    return 2
  fi
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a port_list=($ports)
  IFS="$old_ifs"
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    if ! _exec_is_number "$p"; then
      echo "拒绝执行：SSH 端口数据不合法（$ports），先确认再来。"
      return 2
    fi
  done
  if ! command -v ufw >/dev/null 2>&1; then
    echo "UFW 还没装，先安装（只装 ufw 一个包）。"
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y ufw; then
      echo "UFW 安装失败，这一步中止。"
      history_append "ufw" "fail" "apt 安装 ufw 失败" || true
      return 1
    fi
    history_append "ufw" "install" "apt-get install -y ufw" || true
  fi
  status=$(ufw status 2>/dev/null | head -n 1)
  case "$status" in
    *"Status: inactive"*) was_active=0 ;;
    *"Status: active"*) was_active=1 ;;
    *)
      if [ "$(_d D_FW unknown)" = "ufw-active" ]; then was_active=1; else was_active=0; fi
      ;;
  esac
  if [ "$was_active" -eq 1 ]; then
    echo "UFW 已经启用，只补 SSH 放行规则并验证，不动其他规则。"
    if ! confirm_yes "给 SSH 端口 $ports 补放行规则吗？"; then
      return 2
    fi
  else
    # 已有其他防火墙规则或 Docker 发布端口时，启用 UFW 可能影响现有业务
    case "$(_d D_FW unknown)" in
      nftables|iptables)
        echo "警告：检测到已有 $(_d D_FW) 规则，启用 UFW 可能和现有规则冲突。"
        ;;
    esac
    if [ "$(_d D_HAS_DOCKER no)" = "yes" ] || \
       { [ "$(_d D_DOCKER_PUBLISHED unknown)" != "none" ] && [ "$(_d D_DOCKER_PUBLISHED unknown)" != "unknown" ]; }; then
      echo "警告：检测到 Docker（发布端口：$(_d D_DOCKER_PUBLISHED unknown)）。"
      echo "Docker 发布端口可能绕过 UFW，启用后要单独检查容器实际暴露。"
    fi
    if [ "$(_d D_PROTECT_MODE no)" = "yes" ]; then
      echo "提醒：保护模式（有未知业务），启用防火墙前请确认业务端口不会被误拦。"
    fi
    if ! confirm_danger "将启用 UFW：先放行 SSH 端口 $ports，再默认拒绝其他入站。确定吗？"; then
      return 2
    fi
  fi
  # 顺序不能乱：先放行 SSH，再设默认策略，最后启用
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    if ! ufw allow "$p/tcp"; then
      echo "放行 SSH 端口 $p 失败，这一步中止（防火墙状态未改）。"
      history_append "ufw" "fail" "ufw allow $p/tcp 失败" || true
      return 1
    fi
  done
  if [ "$was_active" -eq 0 ]; then
    if ! ufw default deny incoming || ! ufw default allow outgoing; then
      echo "设置默认策略失败，正在回滚（关闭 UFW）。"
      ufw disable >/dev/null 2>&1 || true
      history_append "ufw" "rollback" "默认策略失败，已 disable" || true
      return 1
    fi
    if ! ufw --force enable; then
      echo "启用 UFW 失败，正在回滚（关闭 UFW）。"
      ufw disable >/dev/null 2>&1 || true
      history_append "ufw" "rollback" "enable 失败，已 disable" || true
      return 1
    fi
  fi
  # 验证：状态 active 且规则里有每个 SSH 端口的放行
  local status_out
  status_out=$(ufw status 2>/dev/null)
  if ! printf '%s\n' "$status_out" | grep -q 'Status: active'; then
    echo "验证失败：UFW 没有处于启用状态。"
    if [ "$was_active" -eq 0 ]; then
      echo "正在回滚（关闭 UFW，恢复原状）。"
      ufw disable >/dev/null 2>&1 || true
    fi
    history_append "ufw" "rollback" "验证未 active" || true
    return 1
  fi
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    if ! printf '%s\n' "$status_out" | grep -Eq "^${p}(/tcp)?[[:space:]].*ALLOW"; then
      echo "验证失败：UFW 规则里没有 SSH 端口 $p 的放行。"
      if [ "$was_active" -eq 0 ]; then
        echo "正在回滚（关闭 UFW，避免锁死 SSH）。"
        ufw disable >/dev/null 2>&1 || true
      fi
      history_append "ufw" "rollback" "规则缺 SSH $p 放行" || true
      return 1
    fi
  done
  history_append "ufw" "enable" "SSH 放行 $ports，默认拒绝入站" || true
  echo "UFW 已启用：SSH 端口 $ports 已放行，其他入站默认拒绝。"
  echo "注意：云厂商安全组是另一层，UFW 开了不等于云端也放行；"
  echo "以后开新服务记得先 ufw allow 端口/tcp。想关闭：ufw disable。"
  return 0
}

# ---------- 危险步：Fail2ban ----------

# 密码登录开着或用户明确要装才做；jail 带真实 SSH 端口，
# ignoreip 含本机和当前会话 IP，避免把自己封掉。失败回滚。
step_fail2ban() {
  local ports p port_csv session_ip ignoreip conf content backup was_active=0
  ports=$(_d D_SSH_PORTS unknown)
  if [ "$ports" = "unknown" ] || [ -z "$ports" ]; then
    echo "拒绝执行：无法确认 SSH 实际监听端口，Fail2ban 盯错端口没有意义。"
    return 2
  fi
  local old_ifs="$IFS"
  IFS=','
  # shellcheck disable=SC2206
  local -a port_list=($ports)
  IFS="$old_ifs"
  port_csv=""
  for p in "${port_list[@]}"; do
    p=$(printf '%s' "$p" | tr -d ' ')
    _exec_is_number "$p" || { echo "拒绝执行：SSH 端口数据不合法（$ports）。"; return 2; }
    [ -n "$port_csv" ] && port_csv="${port_csv},"
    port_csv="${port_csv}${p}"
  done
  if [ "$(_d D_FAIL2BAN unknown)" = "active" ]; then
    was_active=1
  fi
  if [ "$(_d D_SSH_PASSWORD unknown)" = "yes" ]; then
    echo "SSH 密码登录开着，Fail2ban 可以挡住反复试密码的来源。"
    if ! confirm_danger "安装并启用 Fail2ban 保护 SSH（端口 $port_csv）吗？"; then
      return 2
    fi
  else
    echo "SSH 密码登录已关闭或无法确认，Fail2ban 只是可选补充，不强装。"
    if ! confirm_danger "仍要安装并启用 Fail2ban（端口 $port_csv）吗？"; then
      return 2
    fi
  fi
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    echo "安装 fail2ban（只装这一个包）。"
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y fail2ban; then
      echo "fail2ban 安装失败，这一步中止。"
      history_append "fail2ban" "fail" "apt 安装失败" || true
      return 1
    fi
    history_append "fail2ban" "install" "apt-get install -y fail2ban" || true
  fi
  # 当前会话 IP 加入白名单，避免把自己封在外面
  session_ip=""
  if [ -n "${SSH_CONNECTION:-}" ]; then
    session_ip=$(printf '%s' "$SSH_CONNECTION" | awk '{print $1}')
    if ! printf '%s' "$session_ip" | grep -Eq '^[0-9a-fA-F.:]+$'; then
      session_ip=""
    fi
  fi
  ignoreip="127.0.0.1/8 ::1"
  [ -n "$session_ip" ] && ignoreip="$ignoreip $session_ip"
  conf=$(sysroot_path /etc/fail2ban/jail.d/vpsdazi-sshd.local)
  content="# vpsdazi：SSH 防护（5 次失败封 1 小时，白名单含当前会话 IP）
[sshd]
enabled = true
port = $port_csv
backend = systemd
maxretry = 5
bantime = 1h
ignoreip = $ignoreip
"
  if ! _exec_write_file "$conf" "fail2ban" 644 "$content"; then
    echo "写入 Fail2ban 配置失败，没有生效。"
    return 1
  fi
  backup="$_EXEC_LAST_BACKUP"
  if ! systemctl enable --now fail2ban; then
    echo "Fail2ban 启动失败，正在回滚配置。"
    _exec_restore_file "$conf" "$backup" "fail2ban"
    if [ "$was_active" -eq 0 ]; then
      systemctl stop fail2ban >/dev/null 2>&1 || true
    fi
    return 1
  fi
  if ! fail2ban-client status sshd >/dev/null 2>&1; then
    echo "验证失败：Fail2ban 没有在盯 SSH，正在回滚。"
    _exec_restore_file "$conf" "$backup" "fail2ban"
    if [ "$was_active" -eq 0 ]; then
      systemctl stop fail2ban >/dev/null 2>&1 || true
    else
      systemctl restart fail2ban >/dev/null 2>&1 || true
    fi
    history_append "fail2ban" "rollback" "fail2ban-client status sshd 验证失败" || true
    return 1
  fi
  history_append "fail2ban" "enable" "sshd jail 端口 $port_csv，白名单 $ignoreip" || true
  echo "Fail2ban 已启用：SSH 端口 $port_csv，5 次登录失败封 1 小时。"
  echo "查看状态：fail2ban-client status sshd；想撤销：删掉 /etc/fail2ban/jail.d/vpsdazi-sshd.local 后重启 fail2ban。"
  return 0
}

# ---------- 一条龙编排 ----------

# 简版方案打印：解析 plan_generate 的「类别|标题|原因」，不依赖 ui 函数
_exec_print_plan() {
  local line cat title reason
  echo "---- 本机方案（先看清，再决定执行）----"
  if ! command -v plan_generate >/dev/null 2>&1; then
    echo "（方案生成不可用，跳过预览；每一步执行前仍会单独确认）"
    return 0
  fi
  plan_generate | while IFS='|' read -r cat title reason; do
    case "$cat" in
      suggest) printf '[建议] %s：%s\n' "$title" "$reason" ;;
      ok) printf '[已合适] %s：%s\n' "$title" "$reason" ;;
      later) printf '[暂不处理] %s：%s\n' "$title" "$reason" ;;
      *) printf '%s\n' "$title" ;;
    esac
  done
  echo "----------------------------------------"
}

# 跑一步并记录结果；$1 显示名 $2 函数名。结果追加到全局清单。
_EXEC_RESULTS=()
_EXEC_ANY_FAIL=0
_exec_run_step() {
  local name="$1" fn="$2" rc
  echo ""
  echo ">>> $name"
  "$fn"
  rc=$?
  case "$rc" in
    0) _EXEC_RESULTS+=("$name：完成/已符合") ;;
    2) _EXEC_RESULTS+=("$name：跳过") ;;
    *) _EXEC_RESULTS+=("$name：失败（已回滚该步）"); _EXEC_ANY_FAIL=1 ;;
  esac
  return $rc
}

# 一条龙：检测 -> 方案 -> 预检 -> 普通批整体确认后逐个执行 ->
# 危险项逐个确认 -> 重新检测验收 -> 交接单 -> 保存基线。
# 普通步失败问是否继续；危险步失败默认停（必须明确输入 y 才继续）。
run_oneclick() {
  local rc
  exec_banner
  _EXEC_RESULTS=()
  _EXEC_ANY_FAIL=0
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  echo "VPS 搭子一条龙：先备份、后验证、失败回滚；危险操作逐个确认，默认不做。"
  _exec_print_plan
  if ! exec_preflight; then
    echo "预检未通过：上面只是方案预览，没有执行任何修改。"
    return 1
  fi
  echo ""
  echo "普通项（整体确认一次，逐个执行，每步自带判断：已合适的自动跳过）："
  echo "  基础工具、时区与时间同步、系统日志上限、内存兜底、BBR"
  if confirm_yes "开始执行普通项吗？"; then
    _exec_run_step "基础工具" step_apt_base; rc=$?
    if [ "$rc" -eq 1 ]; then
      confirm_yes "基础工具这步失败了（已回滚），继续后面的普通项吗？" || rc=99
    fi
    if [ "$rc" -ne 99 ]; then
      _exec_run_step "时区与时间同步" step_timezone; rc=$?
      [ "$rc" -eq 1 ] && { confirm_yes "时区这步失败了，继续吗？" || rc=99; }
    fi
    if [ "$rc" -ne 99 ]; then
      _exec_run_step "系统日志上限" step_journal; rc=$?
      [ "$rc" -eq 1 ] && { confirm_yes "日志这步失败了，继续吗？" || rc=99; }
    fi
    if [ "$rc" -ne 99 ]; then
      _exec_run_step "内存兜底" step_swap; rc=$?
      [ "$rc" -eq 1 ] && { confirm_yes "内存兜底这步失败了，继续吗？" || rc=99; }
    fi
    if [ "$rc" -ne 99 ]; then
      _exec_run_step "BBR" step_bbr
    fi
  else
    _EXEC_RESULTS+=("普通项：用户取消，全部跳过")
  fi
  echo ""
  echo "危险项（逐个确认，回车一律不做）：SSH 公钥、关密码、改端口（可选）、防火墙、Fail2ban"
  _exec_run_step "SSH 公钥" step_ssh_pubkey; rc=$?
  if [ "$rc" -eq 1 ]; then
    if ! confirm_danger "SSH 公钥这步失败了。危险项失败默认停，仍要继续后面的危险项吗？"; then
      _exec_oneclick_finish
      return 1
    fi
  fi
  _exec_run_step "关闭 SSH 密码登录" step_ssh_password_off; rc=$?
  if [ "$rc" -eq 1 ]; then
    if ! confirm_danger "关密码这步失败了（已回滚）。仍要继续后面的危险项吗？"; then
      _exec_oneclick_finish
      return 1
    fi
  fi
  echo ""
  echo ">>> 改 SSH 端口（可选，默认不改）"
  if confirm_danger "要改 SSH 端口吗？（双监听，旧端口保留）"; then
    _exec_run_step "改 SSH 端口" step_ssh_port; rc=$?
    if [ "$rc" -eq 1 ]; then
      if ! confirm_danger "改端口这步失败了（已回滚）。仍要继续后面的危险项吗？"; then
        _exec_oneclick_finish
        return 1
      fi
    fi
  else
    _EXEC_RESULTS+=("改 SSH 端口：跳过（默认不改）")
  fi
  _exec_run_step "UFW 防火墙" step_ufw; rc=$?
  if [ "$rc" -eq 1 ]; then
    if ! confirm_danger "防火墙这步失败了（已回滚）。仍要继续 Fail2ban 吗？"; then
      _exec_oneclick_finish
      return 1
    fi
  fi
  _exec_run_step "Fail2ban" step_fail2ban
  _exec_oneclick_finish
  if [ "$_EXEC_ANY_FAIL" -eq 1 ]; then
    return 1
  fi
  return 0
}

# 验收 + 交接单 + 基线。无论中途停在哪，都要让用户知道改了什么、怎么退。
_exec_oneclick_finish() {
  local dir line
  echo ""
  echo "---- 验收：重新检测 ----"
  if command -v detect_collect >/dev/null 2>&1; then
    detect_collect
  fi
  echo "系统：$(_d D_OS_PRETTY 未知系统)；时区：$(_d D_TIMEZONE)；时间同步：$(_d D_TIMESYNC)"
  echo "SSH 端口：$(_d D_SSH_PORTS)；密码登录：$(_d D_SSH_PASSWORD)；防火墙：$(_d D_FW)"
  echo "Swap：$(_d D_SWAP_MB 0) MB；ZRAM：$(_d D_ZRAM no)；拥塞控制：$(_d D_BBR)"
  echo ""
  echo "---- 交接单 ----"
  echo "这次每一步的结果："
  for line in "${_EXEC_RESULTS[@]}"; do
    echo "  - $line"
  done
  dir=$(state_dir)
  echo "备份都在：$dir/backups（每次修改前的原文件，manifest.tsv 有清单）"
  echo "变更记录：$dir/history.log；受管文件清单：$dir/managed.tsv"
  echo "怎么退：把 backups 里对应的原文件拷回原路径即可；"
  echo "  SSH 相关改动另有 10 分钟自动恢复安全网（确认能登录后按提示取消）；"
  echo "  每一步完成时也打印了单独的撤销方法，记录在 history.log 里。"
  baseline_save || true
  history_append "oneclick" "finish" "一条龙结束，失败标记：$_EXEC_ANY_FAIL" || true
  echo "基线已保存，以后对比状态变化有据可查。"
}
