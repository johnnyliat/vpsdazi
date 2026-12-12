#!/usr/bin/env bash
# exec.sh / state.sh 独立测试：全部在临时目录 + PATH 假命令下运行，
# 绝不修改本机真实系统。用法：bash tests/test-exec.sh（退出码 0=全过）
# D_* 变量由被测的 exec.sh 消费、函数重定义是测试桩，属 shellcheck 误报
# shellcheck disable=SC2034,SC2317
set -u

TEST_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=$(cd "$TEST_DIR/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok %s - %s\n' "$PASS" "$1"; }
not_ok() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
assert_eq() { # 期望 实际 说明
  if [ "$1" = "$2" ]; then ok "$3"; else not_ok "$3（期望 [$1]，实际 [$2]）"; fi
}
assert_contains() { # 文本 子串 说明
  case "$1" in *"$2"*) ok "$3" ;; *) not_ok "$3（没找到 [$2]）" ;; esac
}
assert_file_contains() { # 文件 子串 说明
  if [ -f "$1" ] && grep -qF "$2" "$1"; then ok "$3"; else not_ok "$3（$1 里没找到 [$2]）"; fi
}
assert_exists() { if [ -e "$1" ]; then ok "$2"; else not_ok "$2（$1 不存在）"; fi; }
assert_absent() { if [ ! -e "$1" ]; then ok "$2"; else not_ok "$2（$1 不该存在）"; fi; }

# ---------- 假命令环境 ----------
FAKEBIN="$WORK/bin"
TEMPLATES="$WORK/templates"
FAKE_STATE="$WORK/fake-state"
FAKE_LOG="$WORK/cmd.log"
IDBIN="$WORK/idbin"
mkdir -p "$FAKEBIN" "$TEMPLATES" "$FAKE_STATE" "$IDBIN"
export FAKE_STATE FAKE_LOG
export VPSDAZI_TEST_MODE=1
export VPSDAZI_SYSROOT="$WORK/sysroot"
export VPSDAZI_STATE_DIR="$WORK/state"
PATH="$FAKEBIN:$PATH"
export PATH

# 假 id：uid 由文件控制，模拟 root / 普通用户
cat > "$IDBIN/id" <<'EOF'
#!/bin/sh
if [ "$1" = "-u" ]; then cat "$FAKE_STATE/uid" 2>/dev/null || echo 0; exit 0; fi
exec /usr/bin/id "$@"
EOF
chmod +x "$IDBIN/id"

make_fake() { # 名字；脚本内容从 stdin 读，同时存一份模板
  cat > "$TEMPLATES/$1"
  cp "$TEMPLATES/$1" "$FAKEBIN/$1"
  chmod +x "$FAKEBIN/$1"
}

make_fake apt-get <<'EOF'
#!/bin/sh
echo "apt-get $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-apt-get" ] && exit 1
case "$1" in
  update) [ -f "$FAKE_STATE/fail-apt-update" ] && exit 1 ;;
  install)
    shift
    for a in "$@"; do
      case "$a" in -*) continue ;; esac
      [ -f "$FAKE_STATE/fail-apt-install-$a" ] && exit 1
      touch "$FAKE_STATE/installed-$a"
      # 装 ufw 时把假 ufw 放回 PATH，模拟包安装后命令出现
      if [ "$a" = "ufw" ] && [ -f "$WORK_TEMPLATES/ufw" ]; then
        cp "$WORK_TEMPLATES/ufw" "$WORK_FAKEBIN/ufw"; chmod +x "$WORK_FAKEBIN/ufw"
      fi
    done
    ;;
esac
exit 0
EOF
export WORK_TEMPLATES="$TEMPLATES" WORK_FAKEBIN="$FAKEBIN"

make_fake dpkg <<'EOF'
#!/bin/sh
echo "dpkg $*" >> "$FAKE_LOG"
[ "$1" = "-s" ] && [ -f "$FAKE_STATE/installed-$2" ] && exit 0
exit 1
EOF

make_fake systemctl <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-systemctl" ] && exit 1
[ -f "$FAKE_STATE/fail-systemctl-$1" ] && exit 1
case "$*" in
  *zram*)
    mkdir -p "$VPSDAZI_SYSROOT/proc"
    if [ "$1" = "start" ]; then
      echo "/dev/zram0 partition 524284 0 -2" >> "$VPSDAZI_SYSROOT/proc/swaps"
    fi
    ;;
esac
exit 0
EOF

make_fake ufw <<'EOF'
#!/bin/sh
echo "ufw $*" >> "$FAKE_LOG"
active=$(cat "$FAKE_STATE/ufw-active" 2>/dev/null || echo 0)
case "$1" in
  status)
    if [ "$active" = "1" ]; then echo "Status: active"; else echo "Status: inactive"; fi
    cat "$FAKE_STATE/ufw-rules" 2>/dev/null
    ;;
  allow)
    [ -f "$FAKE_STATE/fail-ufw-allow" ] && exit 1
    grep -qx "$2 ALLOW Anywhere" "$FAKE_STATE/ufw-rules" 2>/dev/null || \
      echo "$2 ALLOW Anywhere" >> "$FAKE_STATE/ufw-rules"
    ;;
  default) [ -f "$FAKE_STATE/fail-ufw-default" ] && exit 1 ;;
  --force)
    [ -f "$FAKE_STATE/fail-ufw-enable" ] && exit 1
    echo 1 > "$FAKE_STATE/ufw-active"
    ;;
  disable) echo 0 > "$FAKE_STATE/ufw-active" ;;
esac
exit 0
EOF

make_fake sysctl <<'EOF'
#!/bin/sh
echo "sysctl $*" >> "$FAKE_LOG"
san() { echo "$1" | tr '.' '_'; }
case "$1" in
  -n)
    f="$FAKE_STATE/sysctl-$(san "$2")"
    if [ -f "$f" ]; then cat "$f";
    elif [ "$2" = "net.ipv4.tcp_congestion_control" ]; then echo cubic;
    else echo pfifo_fast; fi
    ;;
  -p)
    [ -f "$FAKE_STATE/fail-sysctl-p" ] && exit 0
    while IFS='=' read -r k v; do
      k=$(echo "$k" | tr -d ' '); v=$(echo "$v" | tr -d ' ')
      case "$k" in ''|'#'*) continue ;; esac
      echo "$v" > "$FAKE_STATE/sysctl-$(san "$k")"
    done < "$2"
    ;;
  -w)
    kv="$2"; echo "${kv#*=}" > "$FAKE_STATE/sysctl-$(san "${kv%%=*}")"
    ;;
esac
exit 0
EOF

make_fake timedatectl <<'EOF'
#!/bin/sh
echo "timedatectl $*" >> "$FAKE_LOG"
case "$1" in
  show)
    case "$3" in
      Timezone) cat "$FAKE_STATE/tz" 2>/dev/null || echo Etc/UTC ;;
      NTP) cat "$FAKE_STATE/ntp" 2>/dev/null || echo no ;;
    esac
    ;;
  set-timezone) echo "$2" > "$FAKE_STATE/tz" ;;
  set-ntp) [ "$2" = "true" ] && echo yes > "$FAKE_STATE/ntp" ;;
esac
exit 0
EOF

make_fake sshd <<'EOF'
#!/bin/sh
echo "sshd $*" >> "$FAKE_LOG"
conf="$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf"
portconf="$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
case "$1" in
  -t) [ -f "$FAKE_STATE/fail-sshd-t" ] && exit 1 ;;
  -T)
    if [ -f "$conf" ] && grep -q '^PasswordAuthentication no' "$conf"; then
      echo "passwordauthentication no"
    else
      echo "passwordauthentication yes"
    fi
    echo "pubkeyauthentication yes"
    if [ -f "$portconf" ]; then
      grep '^Port ' "$portconf" | sed 's/^Port /port /'
    else
      echo "port 22"
    fi
    ;;
esac
exit 0
EOF

make_fake fail2ban-client <<'EOF'
#!/bin/sh
echo "fail2ban-client $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-fail2ban-status" ] && exit 1
[ -f "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" ] && exit 0
exit 1
EOF

make_fake fallocate <<'EOF'
#!/bin/sh
echo "fallocate $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-fallocate" ] && exit 1
# fallocate -l SIZE PATH
truncate -s "$2" "$3"
EOF

make_fake dd <<'EOF'
#!/bin/sh
echo "dd $*" >> "$FAKE_LOG"
of=""; count=""
for a in "$@"; do
  case "$a" in of=*) of="${a#of=}" ;; count=*) count="${a#count=}" ;; esac
done
truncate -s "${count}M" "$of"
EOF

make_fake mkswap <<'EOF'
#!/bin/sh
echo "mkswap $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-mkswap" ] && exit 1
exit 0
EOF

make_fake swapon <<'EOF'
#!/bin/sh
echo "swapon $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-swapon" ] && exit 1
mkdir -p "$VPSDAZI_SYSROOT/proc"
echo "$1 file 1048572 0 -2" >> "$VPSDAZI_SYSROOT/proc/swaps"
exit 0
EOF

make_fake swapoff <<'EOF'
#!/bin/sh
echo "swapoff $*" >> "$FAKE_LOG"
f="$VPSDAZI_SYSROOT/proc/swaps"
[ -f "$f" ] && grep -v "^$1 " "$f" > "$f.tmp" && mv "$f.tmp" "$f"
exit 0
EOF

make_fake systemd-run <<'EOF'
#!/bin/sh
echo "systemd-run $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-systemd-run" ] && exit 1
exit 0
EOF

# ---------- 载入被测代码 ----------
# shellcheck source=/dev/null
. "$REPO_DIR/core/detect.sh"
# shellcheck source=/dev/null
. "$REPO_DIR/core/state.sh"
# shellcheck source=/dev/null
. "$REPO_DIR/core/rules.sh"
# shellcheck source=/dev/null
. "$REPO_DIR/core/exec.sh"

set_d_defaults() {
  D_OS_ID=debian; D_OS_VERSION=13; D_OS_PRETTY="Debian 13"
  D_ARCH=x86_64; D_KERNEL=6.12; D_VIRT=kvm; D_CPU=2
  D_MEM_MB=8192; D_MEM_AVAIL_MB=4096; D_DISK_TOTAL=40G; D_DISK_USED_PCT=30
  D_DISK_FREE_GB=20; D_SWAP_MB=0; D_ZRAM=no; D_OOM_COUNT=0
  D_SSH_PORTS=22; D_SSH_PORTS_CONFIDENCE=confirmed; D_SSH_PASSWORD=yes
  D_SSH_PUBKEY=yes; D_FW=ufw-inactive; D_IPV6=no; D_BBR=cubic
  D_BBR_AVAILABLE=yes; D_QDISC=pfifo_fast; D_TIMEZONE=Etc/UTC
  D_TIMESYNC=yes; D_TIMESYNC_SERVICE=systemd-timesyncd
  D_FAILED_SERVICES=0; D_REBOOT_REQUIRED=no; D_HAS_3XUI=no
  D_HAS_DOCKER=no; D_HAS_NGINX=no; D_LISTENERS=22; D_PROTECT_MODE=no
  D_JOURNAL_MB=100; D_JOURNAL_LIMIT="unset"; D_LOAD="0.1 0.1 0.1"
  D_PKG_MISSING=none; D_FAIL2BAN=absent; D_DOCKER_PUBLISHED=none
  D_CLOUD_INIT=no; D_CLOUD_INIT_RUNNING=no; D_APT_BUSY=no
  D_CONFIG_SOURCE=unknown
}

reset_case() {
  rm -rf "$VPSDAZI_SYSROOT" "$VPSDAZI_STATE_DIR" "$FAKE_STATE"
  mkdir -p "$VPSDAZI_SYSROOT/proc" "$FAKE_STATE"
  printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$VPSDAZI_SYSROOT/proc/swaps"
  echo 0 > "$FAKE_STATE/ufw-active"
  echo 0 > "$FAKE_STATE/uid"
  : > "$FAKE_STATE/ufw-rules"
  : > "$FAKE_LOG"
  # 假命令可能被某个用例删掉（模拟未安装），每轮恢复
  local f
  for f in "$TEMPLATES"/*; do cp "$f" "$FAKEBIN/$(basename "$f")"; chmod +x "$FAKEBIN/$(basename "$f")"; done
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  _exec_is_tty() { return 0; }
  set_d_defaults
  unset SSH_CONNECTION
}

VALID_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9r1e2e3e4e5e6e7 test@example"
seed_pubkey() {
  local f
  f=$(_exec_authorized_keys)
  mkdir -p "$(dirname "$f")"
  printf '%s\n' "$VALID_KEY" > "$f"
  chmod 600 "$f"
}

# ---------- state.sh ----------
reset_case
out=$(VPSDAZI_STATE_DIR=/tmp/xyz state_dir)
assert_eq "/tmp/xyz" "$out" "state_dir 优先用 VPSDAZI_STATE_DIR"
out=$( (unset VPSDAZI_STATE_DIR; PATH="$IDBIN:$PATH" state_dir) )
assert_eq "/var/lib/vpsdazi" "$out" "state_dir root 无覆盖用 /var/lib/vpsdazi"
echo 1000 > "$FAKE_STATE/uid"
out=$( (unset VPSDAZI_STATE_DIR; XDG_STATE_HOME=/tmp/xdg PATH="$IDBIN:$PATH" state_dir) )
assert_eq "/tmp/xdg/vpsdazi" "$out" "state_dir 普通用户用 XDG_STATE_HOME"
out=$( (unset VPSDAZI_STATE_DIR; unset XDG_STATE_HOME; HOME=/home/tester PATH="$IDBIN:$PATH" state_dir) )
assert_eq "/home/tester/.local/state/vpsdazi" "$out" "state_dir 无 XDG 用 ~/.local/state"
echo 0 > "$FAKE_STATE/uid"

state_add_favorite "Bad ID!" >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "收藏非法 ID 返回 2"
state_add_favorite "../etc" >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "收藏路径穿越 ID 返回 2"
state_add_favorite "htop" >/dev/null; rc=$?
assert_eq "0" "$rc" "收藏合法 ID 成功"
state_add_favorite "htop" >/dev/null
assert_eq "1" "$(grep -c '^htop$' "$VPSDAZI_STATE_DIR/favorites.txt")" "收藏去重"
assert_eq "700" "$(stat -c %a "$VPSDAZI_STATE_DIR")" "状态目录权限 700"

# 并发收藏：10 个不同 + 5 个相同，不丢不重
for i in 1 2 3 4 5 6 7 8 9 10; do (state_add_favorite "tool-$i" >/dev/null 2>&1) & done
for i in 1 2 3 4 5; do (state_add_favorite "same-tool" >/dev/null 2>&1) & done
wait
assert_eq "12" "$(wc -l < "$VPSDAZI_STATE_DIR/favorites.txt" | tr -d ' ')" "并发收藏不丢（htop+10+1）"
assert_eq "1" "$(grep -c '^same-tool$' "$VPSDAZI_STATE_DIR/favorites.txt")" "并发同 ID 只记一次"
# 无 flock 时 mkdir 锁也能用
# shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
( _state_has_flock() { return 1; }; state_add_favorite "mkdir-lock-tool" >/dev/null 2>&1 )
assert_file_contains "$VPSDAZI_STATE_DIR/favorites.txt" "mkdir-lock-tool" "无 flock 时 mkdir 锁收藏成功"

reset_case
state_has_records; rc=$?
assert_eq "1" "$rc" "无记录时 state_has_records 返回 1"
history_append "test" "do" "something"
state_has_records; rc=$?
assert_eq "0" "$rc" "有 history 后 state_has_records 返回 0"
if grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}\|test\|do\|something$' "$VPSDAZI_STATE_DIR/history.log"; then
  ok "history_append 格式 时间|module|action|detail"
else
  not_ok "history_append 格式 时间|module|action|detail"
fi
managed_record "/etc/foo.conf" "abc123" "def456" "testmod"
assert_file_contains "$VPSDAZI_STATE_DIR/managed.tsv" "/etc/foo.conf" "managed_record 记录路径"
assert_file_contains "$VPSDAZI_STATE_DIR/managed.tsv" "abc123" "managed_record 记录修改前 sha"

mkdir -p "$VPSDAZI_SYSROOT/etc"
echo "original-content" > "$VPSDAZI_SYSROOT/etc/foo.conf"
backup=$(backup_file "$VPSDAZI_SYSROOT/etc/foo.conf" "testmod")
assert_exists "$backup" "backup_file 生成备份文件"
assert_file_contains "$backup" "original-content" "备份内容是原文件"
assert_file_contains "$VPSDAZI_STATE_DIR/backups/manifest.tsv" "$VPSDAZI_SYSROOT/etc/foo.conf" "备份 manifest 有记录"
out=$(backup_file "$VPSDAZI_SYSROOT/etc/not-exist.conf" "testmod"); rc=$?
assert_eq "none" "$out" "backup_file 文件不存在 echo none"
assert_eq "0" "$rc" "backup_file 文件不存在返回 0"
baseline_save >/dev/null
out=$(baseline_show)
assert_contains "$out" "D_OS_ID=debian" "baseline_save/show 保存关键字段"

# ---------- sysroot / 确认 ----------
assert_eq "$VPSDAZI_SYSROOT/etc/passwd" "$(sysroot_path /etc/passwd)" "测试模式 sysroot_path 加前缀"
out=$( (unset VPSDAZI_TEST_MODE; sysroot_path /etc/passwd) )
assert_eq "/etc/passwd" "$out" "非测试模式忽略 SYSROOT"
out=$( (VPSDAZI_SYSROOT=relative/path sysroot_path /etc/passwd) )
assert_eq "/etc/passwd" "$out" "SYSROOT 非绝对路径被忽略"
out=$( (_EXEC_BANNER_SHOWN=""; exec_banner) )
assert_contains "$out" "测试模式" "测试模式打印横幅"

# shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
_exec_is_tty() { [ -t 0 ]; }
confirm_yes "继续？" </dev/null >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "confirm_yes 非 tty 拒绝"
confirm_danger "危险？" </dev/null >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "confirm_danger 非 tty 拒绝"
# shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
_exec_is_tty() { return 0; }
printf '\n' | confirm_danger "危险？" >/dev/null 2>&1; rc=${PIPESTATUS[1]}
assert_eq "1" "$rc" "confirm_danger 回车取消"
printf 'y\n' | confirm_danger "危险？" >/dev/null 2>&1; rc=${PIPESTATUS[1]}
assert_eq "0" "$rc" "confirm_danger 输入 y 继续"
printf '\n' | confirm_yes "继续？" >/dev/null 2>&1; rc=${PIPESTATUS[1]}
assert_eq "0" "$rc" "confirm_yes 回车继续"
printf 'n\n' | confirm_yes "继续？" >/dev/null 2>&1; rc=${PIPESTATUS[1]}
assert_eq "1" "$rc" "confirm_yes 输入 n 取消"
if command -v script >/dev/null 2>&1; then
  printf '\n' | script -qec "bash -c '. \"$REPO_DIR/core/state.sh\"; . \"$REPO_DIR/core/exec.sh\"; confirm_danger danger'" /dev/null >/dev/null 2>&1
  rc=$?
  if [ "$rc" -ne 0 ]; then ok "真实 pty 下 confirm_danger 回车取消"; else not_ok "真实 pty 下 confirm_danger 回车取消"; fi
fi

# ---------- exec_preflight ----------
reset_case
out=$(PATH="$IDBIN:$PATH" exec_preflight 2>&1); rc=$?
assert_eq "0" "$rc" "preflight root+tty+支持系统通过"
echo 1000 > "$FAKE_STATE/uid"
out=$(PATH="$IDBIN:$PATH" exec_preflight 2>&1); rc=$?
assert_eq "1" "$rc" "preflight 非 root 拒绝"
assert_contains "$out" "sudo" "preflight 非 root 提示 sudo 重跑"
echo 0 > "$FAKE_STATE/uid"
D_OS_ID=ubuntu; D_OS_VERSION=24.04
out=$(PATH="$IDBIN:$PATH" exec_preflight 2>&1); rc=$?
assert_eq "1" "$rc" "preflight Ubuntu 未实测拒绝写入"
D_OS_ID=debian; D_OS_VERSION=13
# shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
_exec_is_tty() { [ -t 0 ]; }
out=$(PATH="$IDBIN:$PATH" exec_preflight </dev/null 2>&1); rc=$?
assert_eq "1" "$rc" "preflight 非 tty 拒绝"
# shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
_exec_is_tty() { return 0; }
out=$(
  D_CLOUD_INIT_RUNNING=yes
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  detect_collect() { D_CLOUD_INIT_RUNNING=yes; D_APT_BUSY=no; }
  VPSDAZI_PREFLIGHT_WAIT_SEC=2 VPSDAZI_PREFLIGHT_INTERVAL_SEC=1 \
    PATH="$IDBIN:$PATH" exec_preflight 2>&1
); rc=$?
assert_eq "1" "$rc" "preflight cloud-init 一直忙超时中止"

# ---------- step_apt_base ----------
reset_case
D_PKG_MISSING="curl,wget"
out=$(step_apt_base 2>&1); rc=$?
assert_eq "0" "$rc" "apt 步安装缺失包成功"
assert_file_contains "$FAKE_LOG" "apt-get install -y curl wget" "apt 只装缺失的包"
reset_case
D_PKG_MISSING="curl"
touch "$FAKE_STATE/fail-apt-update"
out=$(step_apt_base 2>&1); rc=$?
assert_eq "1" "$rc" "apt update 失败该步失败"
if grep -q "apt-get install" "$FAKE_LOG"; then not_ok "apt update 失败不继续安装"; else ok "apt update 失败不继续安装"; fi
reset_case
D_PKG_MISSING="none"
step_apt_base >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "apt 无缺失已符合"
D_PKG_MISSING="unknown"
step_apt_base >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "apt 缺失无法确认跳过"

# ---------- step_timezone ----------
reset_case
D_TIMEZONE=Etc/UTC; D_TIMESYNC=no; D_TIMESYNC_SERVICE=systemd-timesyncd
out=$(step_timezone 2>&1); rc=$?
assert_eq "0" "$rc" "时区步成功"
assert_eq "Asia/Shanghai" "$(cat "$FAKE_STATE/tz")" "时区已改 Asia/Shanghai"
assert_eq "yes" "$(cat "$FAKE_STATE/ntp")" "时间同步已开启"
reset_case
D_TIMEZONE=Asia/Shanghai; D_TIMESYNC=no; D_TIMESYNC_SERVICE=chrony
out=$(step_timezone 2>&1); rc=$?
assert_eq "0" "$rc" "已有 chrony 不动同步服务"
assert_absent "$FAKE_STATE/ntp" "chrony 存在时不 set-ntp"

# ---------- step_journal ----------
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d"
echo "old-journal-conf" > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"
out=$(step_journal 2>&1); rc=$?
assert_eq "0" "$rc" "journal 步成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxUse=128M" "journal 按 40G 磁盘分档 128M"
found=$(find "$VPSDAZI_STATE_DIR/backups" -name "99-vpsdazi.conf" | head -n 1)
assert_file_contains "$found" "old-journal-conf" "journal 写前有备份"
assert_file_contains "$VPSDAZI_STATE_DIR/managed.tsv" "99-vpsdazi.conf" "journal 有 managed 记录"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "journal" "journal 有 history 记录"
reset_case
D_JOURNAL_LIMIT=64M
out=$(step_journal 2>&1); rc=$?
assert_eq "0" "$rc" "journal 已有更小限额跳过"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "journal 跳过时不写文件"
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d"
echo "old-journal-conf" > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"
touch "$FAKE_STATE/fail-systemctl-restart"
out=$(step_journal 2>&1); rc=$?
assert_eq "1" "$rc" "journal 重启失败该步失败"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "old-journal-conf" "journal 失败回滚原配置"

# ---------- step_bbr ----------
reset_case
out=$(step_bbr 2>&1); rc=$?
assert_eq "0" "$rc" "BBR 步成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf" "tcp_congestion_control = bbr" "BBR 配置已写入"
assert_eq "bbr" "$(sysctl -n net.ipv4.tcp_congestion_control)" "BBR 验证当前值为 bbr"
reset_case
touch "$FAKE_STATE/fail-sysctl-p"
out=$(step_bbr 2>&1); rc=$?
assert_eq "1" "$rc" "BBR 验证失败该步失败"
assert_absent "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf" "BBR 失败回滚删配置"
assert_file_contains "$FAKE_LOG" "sysctl -w net.ipv4.tcp_congestion_control=cubic" "BBR 回滚恢复原算法"
reset_case
D_BBR_AVAILABLE=unknown
step_bbr >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "BBR 支持无法确认跳过"
D_BBR=bbr; D_BBR_AVAILABLE=yes
step_bbr >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "BBR 已启用已符合"
D_BBR=cubic; D_VIRT=lxc
step_bbr >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "BBR 容器跳过"

# ---------- step_swap ----------
reset_case
D_VIRT=lxc
step_swap >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "Swap 容器跳过"
reset_case
D_MEM_MB=8192; D_OOM_COUNT=0
step_swap >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "Swap 内存大无 OOM 跳过保持现状"
reset_case
D_MEM_MB=1024; D_SWAP_MB=1024
step_swap >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "Swap 已有合理大小已符合"
reset_case
D_MEM_MB=1024
out=$(step_swap 2>&1); rc=$?
assert_eq "0" "$rc" "Swap 小内存优先 ZRAM 成功"
assert_exists "$VPSDAZI_SYSROOT/etc/systemd/zram-generator.conf" "ZRAM 配置已写入"
reset_case
D_MEM_MB=1024
touch "$FAKE_STATE/fail-apt-install-systemd-zram-generator"
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
out=$(step_swap 2>&1); rc=$?
assert_eq "0" "$rc" "ZRAM 装不上退回 swapfile 成功"
assert_exists "$VPSDAZI_SYSROOT/swapfile" "swapfile 已创建"
assert_eq "600" "$(stat -c %a "$VPSDAZI_SYSROOT/swapfile")" "swapfile 权限 600"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fstab" "/swapfile none swap sw 0 0 # vpsdazi" "fstab 带 vpsdazi 标记"
assert_file_contains "$VPSDAZI_SYSROOT/proc/swaps" "$VPSDAZI_SYSROOT/swapfile" "swapfile 已启用验证"
found=$(find "$VPSDAZI_STATE_DIR/backups" -name "fstab" | head -n 1)
assert_exists "$found" "改 fstab 前有备份"
reset_case
D_MEM_MB=1024
touch "$FAKE_STATE/fail-apt-install-systemd-zram-generator" "$FAKE_STATE/fail-swapon"
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
out=$(step_swap 2>&1); rc=$?
assert_eq "1" "$rc" "swapfile 启用失败该步失败"
assert_absent "$VPSDAZI_SYSROOT/swapfile" "swapfile 失败回滚删文件"
if grep -q vpsdazi "$VPSDAZI_SYSROOT/etc/fstab"; then not_ok "swapfile 失败 fstab 未改"; else ok "swapfile 失败 fstab 未改"; fi
reset_case
D_MEM_MB=1024; D_DISK_FREE_GB=0
touch "$FAKE_STATE/fail-apt-install-systemd-zram-generator"
step_swap >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "Swap 可用磁盘不足跳过"

# ---------- step_ssh_pubkey ----------
reset_case
out=$(printf '%s\n' "$VALID_KEY" | step_ssh_pubkey 2>&1); rc=$?
assert_eq "0" "$rc" "公钥步成功"
ak=$(_exec_authorized_keys)
assert_file_contains "$ak" "$VALID_KEY" "公钥已写入 authorized_keys"
assert_eq "600" "$(stat -c %a "$ak")" "authorized_keys 权限 600"
assert_eq "700" "$(stat -c %a "$(dirname "$ak")")" ".ssh 目录权限 700"
out=$(printf '%s\n' "$VALID_KEY" | step_ssh_pubkey 2>&1); rc=$?
assert_eq "1" "$(grep -cF "$VALID_KEY" "$ak")" "公钥去重"
reset_case
out=$(printf 'not-a-key\n' | step_ssh_pubkey 2>&1); rc=$?
assert_eq "2" "$rc" "公钥格式不对拒绝"
assert_absent "$(_exec_authorized_keys)" "公钥格式不对不写入"
out=$(printf '\n' | step_ssh_pubkey 2>&1); rc=$?
assert_eq "2" "$rc" "公钥回车跳过"

# ---------- step_ssh_password_off ----------
reset_case
out=$(printf 'y\nverified\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "2" "$rc" "关密码无公钥拒绝"
assert_contains "$out" "拒绝执行" "关密码无公钥说明原因"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "关密码拒绝时不写配置"
reset_case
seed_pubkey
D_SSH_PUBKEY=unknown
out=$(printf 'y\nverified\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "2" "$rc" "关密码公钥登录未确认拒绝"
reset_case
seed_pubkey
out=$(printf '\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "2" "$rc" "关密码危险确认回车取消"
out=$(printf 'y\nnot-verified\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "2" "$rc" "关密码未输入 verified 取消"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "关密码取消不写配置"
reset_case
seed_pubkey
out=$(printf 'y\nverified\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "0" "$rc" "关密码成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "PasswordAuthentication no" "关密码配置已写入"
assert_file_contains "$FAKE_LOG" "systemd-run --on-active=10min" "关密码挂 10 分钟自动恢复"
assert_contains "$out" "systemctl stop vpsdazi-ssh-restore-" "关密码打印取消自动恢复命令"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "ssh-password-off" "关密码有 history 记录"
reset_case
seed_pubkey
touch "$FAKE_STATE/fail-sshd-t"
out=$(printf 'y\nverified\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "1" "$rc" "关密码 sshd -t 失败该步失败"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "关密码校验失败回滚删配置"
reset_case
seed_pubkey
out=$(
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  _exec_has_systemd_run() { return 1; }
  printf 'y\nverified\n\n' | step_ssh_password_off 2>&1
); rc=$?
assert_eq "2" "$rc" "关密码无自动恢复时再次确认回车取消"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "无安全网取消不写配置"
out=$(
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  _exec_has_systemd_run() { return 1; }
  printf 'y\nverified\ny\n' | step_ssh_password_off 2>&1
); rc=$?
assert_eq "0" "$rc" "关密码无自动恢复明确确认后执行"
assert_contains "$out" "没有 systemd-run" "无自动恢复明确警告"

# ---------- step_ssh_port ----------
reset_case
D_SSH_PORTS=unknown
out=$(printf '2222\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "改端口旧端口未知拒绝"
reset_case
out=$(printf '80\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "改端口低端口拒绝"
D_LISTENERS="22,2222"
out=$(printf '2222\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "改端口新端口被占用拒绝"
reset_case
D_FW=ufw-active
out=$(printf '2222\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "0" "$rc" "改端口成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 22" "改端口保留旧端口双监听"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 2222" "改端口写入新端口"
allow_line=$(grep -n "ufw allow 2222/tcp" "$FAKE_LOG" | head -n 1 | cut -d: -f1)
reload_line=$(grep -n "systemctl reload" "$FAKE_LOG" | head -n 1 | cut -d: -f1)
if [ -n "$allow_line" ] && [ -n "$reload_line" ] && [ "$allow_line" -lt "$reload_line" ]; then
  ok "改端口先 UFW 放行新端口再 reload"
else
  not_ok "改端口先 UFW 放行新端口再 reload"
fi
assert_contains "$out" "旧端口" "改端口提示旧端口保留"

# ---------- step_ufw ----------
reset_case
D_SSH_PORTS=unknown
out=$(printf 'y\n' | step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "UFW SSH 端口 unknown 拒绝"
if grep -q "ufw --force enable" "$FAKE_LOG"; then not_ok "UFW 拒绝时不启用"; else ok "UFW 拒绝时不启用"; fi
reset_case
D_SSH_PORTS_CONFIDENCE=unknown
out=$(printf 'y\n' | step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "UFW SSH 置信度 unknown 拒绝"
reset_case
D_HAS_DOCKER=yes; D_DOCKER_PUBLISHED="0.0.0.0:8080"
out=$(printf 'y\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 启用成功"
assert_contains "$out" "Docker" "UFW 有 Docker 时额外警告"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "UFW 状态已启用"
allow_line=$(grep -n "ufw allow 22/tcp" "$FAKE_LOG" | head -n 1 | cut -d: -f1)
enable_line=$(grep -n "ufw --force enable" "$FAKE_LOG" | head -n 1 | cut -d: -f1)
if [ -n "$allow_line" ] && [ -n "$enable_line" ] && [ "$allow_line" -lt "$enable_line" ]; then
  ok "UFW 先放行 SSH 再启用"
else
  not_ok "UFW 先放行 SSH 再启用"
fi
reset_case
touch "$FAKE_STATE/fail-ufw-enable"
out=$(printf 'y\n' | step_ufw 2>&1); rc=$?
assert_eq "1" "$rc" "UFW 启用失败该步失败"
assert_file_contains "$FAKE_LOG" "ufw disable" "UFW 启用失败回滚 disable"
assert_eq "0" "$(cat "$FAKE_STATE/ufw-active")" "UFW 回滚后未启用"
reset_case
echo 1 > "$FAKE_STATE/ufw-active"
D_FW=ufw-active
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 已启用只补规则成功"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW" "UFW 已启用补 SSH 放行"
if grep -q "ufw --force enable" "$FAKE_LOG"; then not_ok "UFW 已启用不重复 enable"; else ok "UFW 已启用不重复 enable"; fi
reset_case
rm -f "$FAKEBIN/ufw"
out=$(printf 'y\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 未装时先安装再启用"
assert_file_contains "$FAKE_LOG" "apt-get install -y ufw" "UFW 缺失时 apt 安装"
reset_case
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "UFW 危险确认回车取消"

# ---------- step_fail2ban ----------
reset_case
export SSH_CONNECTION="203.0.113.7 51000 198.51.100.2 22"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "Fail2ban 成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 22" "Fail2ban jail 带真实 SSH 端口"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "203.0.113.7" "Fail2ban ignoreip 含当前会话 IP"
assert_file_contains "$FAKE_LOG" "systemctl enable --now fail2ban" "Fail2ban 已启用服务"
reset_case
touch "$FAKE_STATE/fail-fail2ban-status"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "1" "$rc" "Fail2ban 验证失败该步失败"
assert_absent "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "Fail2ban 失败回滚删 jail"
assert_file_contains "$FAKE_LOG" "systemctl stop fail2ban" "Fail2ban 失败停掉我们启的服务"
reset_case
D_SSH_PASSWORD=no
out=$(printf '\n' | step_fail2ban 2>&1); rc=$?
assert_eq "2" "$rc" "Fail2ban 密码已关时回车不装"
reset_case
D_SSH_PORTS=unknown
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "2" "$rc" "Fail2ban SSH 端口未知拒绝"

# ---------- run_oneclick ----------
reset_case
# 一条龙子 shell 里 PATH 含假 id（uid=0），种子公钥也要按假 id 的路径写，
# 否则非 root 环境（CI runner）下 authorized_keys 路径不一致、输入错位。
PATH="$IDBIN:$PATH" seed_pubkey
out=$(
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  detect_collect() {
    set_d_defaults
    D_PKG_MISSING=curl
  }
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  plan_generate() {
    echo "suggest|基础工具|缺 curl"
    echo "ok|时区|已合适"
  }
  PATH="$IDBIN:$PATH"
  export PATH
  # 普通项回车 / 公钥回车跳过 / 关密码 n / 改端口回车不改 / UFW y / Fail2ban y
  printf '\n\nn\n\ny\ny\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "一条龙全流程成功"
assert_contains "$out" "测试模式" "一条龙打印测试模式横幅"
assert_contains "$out" "[建议] 基础工具" "一条龙打印方案"
assert_contains "$out" "交接单" "一条龙输出交接单"
assert_contains "$out" "备份都在" "交接单说明备份位置"
assert_exists "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "一条龙执行了 journal"
assert_exists "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf" "一条龙执行了 BBR"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "一条龙启用了 UFW"
assert_exists "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "一条龙启用了 Fail2ban"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "一条龙关密码选 n 没执行"
assert_exists "$VPSDAZI_STATE_DIR/baseline.txt" "一条龙保存基线"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "oneclick" "一条龙有 history 记录"

reset_case
# shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
_exec_is_tty() { [ -t 0 ]; }
out=$(run_oneclick </dev/null 2>&1); rc=$?
assert_eq "1" "$rc" "一条龙非 tty 拒绝执行"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "一条龙非 tty 不写系统文件"
_exec_is_tty() { return 0; }

# ---------- 汇总 ----------
echo ""
echo "test-exec: 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
