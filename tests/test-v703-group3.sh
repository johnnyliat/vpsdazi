#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2030,SC2031,SC2034,SC2317,SC2329
# 7.0.3 第三组回归：P1-03 Swap 假成功、P1-11 自动更新总开关+续跑
# 定时器、P1-13 iperf3 独立入口 guard、P1-06 命令集 apt 假成功、
# P1-12 ACME 目录碰撞。每项含故障注入与合法例外反例。
# 假命令隔离，不改真实系统。
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3（期望 [$1] 实际 [$2]）"; fi; }
assert_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3（没找到 [$2]）" ;; esac; }
assert_not_contains() { case "$1" in *"$2"*) bad "$3（不应出现 [$2]）" ;; *) ok "$3" ;; esac; }
assert_file_contains() { if [ -f "$1" ] && grep -qF -- "$2" "$1"; then ok "$3"; else bad "$3（$1 没找到 [$2]）"; fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAKEBIN="$WORK/bin"; FAKE_STATE="$WORK/fake-state"; FAKE_LOG="$WORK/cmd.log"
export VPSDAZI_TEST_MODE=1 VPSDAZI_TEST_ASSUME_TTY=1
export VPSDAZI_SYSROOT="$WORK/sysroot" VPSDAZI_STATE_DIR="$WORK/state"
export FAKE_STATE FAKE_LOG
mkdir -p "$FAKEBIN" "$FAKE_STATE" "$VPSDAZI_SYSROOT/etc" "$VPSDAZI_SYSROOT/proc"
: > "$FAKE_LOG"
PATH="$FAKEBIN:$PATH"; export PATH
make_fake() { cat > "$FAKEBIN/$1"; chmod +x "$FAKEBIN/$1"; }

make_fake systemctl <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
S="$FAKE_STATE"
case "$1" in
  is-active)
    if [ -f "$S/timer-active-$2" ]; then echo active; exit 0; fi
    echo inactive; exit 3 ;;
  is-enabled)
    if [ -f "$S/timer-enabled-$2" ]; then echo enabled; exit 0; fi
    echo disabled; exit 1 ;;
  enable)
    shift
    for u in "$@"; do
      case "$u" in --*) ;; *) touch "$S/timer-active-$u" "$S/timer-enabled-$u" ;; esac
    done
    exit 0 ;;
esac
exit 0
EOF

# apt-config dump：基础 dump + sysroot apt.conf.d 按文件名顺序拼接，
# 与真实 apt 后文件覆盖前文件的有效值口径一致（取最后一条）。
make_fake apt-config <<'EOF'
#!/bin/sh
[ "$1" = "dump" ] || exit 1
[ -f "$FAKE_STATE/apt-dump-base" ] && cat "$FAKE_STATE/apt-dump-base"
for f in "$VPSDAZI_SYSROOT"/etc/apt/apt.conf.d/*.conf; do
  [ -f "$f" ] && cat "$f"
done
exit 0
EOF

make_fake unattended-upgrade <<'EOF'
#!/bin/sh
exit 0
EOF

make_fake mkswap <<'EOF'
#!/bin/sh
exit 0
EOF
make_fake swapon <<'EOF'
#!/bin/sh
echo "$1 file 131068 0 -2" >> "$VPSDAZI_SYSROOT/proc/swaps"
exit 0
EOF
make_fake swapoff <<'EOF'
#!/bin/sh
exit 0
EOF
make_fake sysctl <<'EOF'
#!/bin/sh
case "$1" in
  -n) echo unknown ;;
esac
exit 0
EOF

make_fake apt-get <<'EOF'
#!/bin/sh
echo "apt-get $*" >> "$FAKE_LOG"
if [ -f "$FAKE_STATE/apt-update-rc" ]; then exit "$(cat "$FAKE_STATE/apt-update-rc")"; fi
exit 0
EOF

make_fake dpkg-query <<'EOF'
#!/bin/sh
mode=$(cat "$FAKE_STATE/dpkg-mode" 2>/dev/null || echo unknown)
case "$mode" in
  notfound) echo "dpkg-query: no packages found matching iperf3" >&2; exit 1 ;;
  installed) printf 'install ok installed'; exit 0 ;;
  config) printf 'deinstall ok config-files'; exit 0 ;;
  *) echo "dpkg-query: error: something broke" >&2; exit 2 ;;
esac
EOF

# 生产同序加载
# shellcheck source=/dev/null
. core/detect.sh
# shellcheck source=/dev/null
. core/state.sh
# shellcheck source=/dev/null
. core/rules.sh
# shellcheck source=/dev/null
. core/diagnostics.sh
# shellcheck source=/dev/null
. core/exec.sh
# shellcheck source=/dev/null
. core/toolbox.sh
# shellcheck source=/dev/null
. core/ui.sh
# shellcheck source=/dev/null
. core/commands.sh

set_d() {
  D_MEM_MB=1024; D_MEM_EFFECTIVE_MB=1024; D_SWAP_MB=0; D_ZRAM=no
  D_FSTAB_SWAP=no; D_TCPFIT_MANAGED=no; D_VIRT=kvm; D_ROOT_FS=ext4
  D_DISK_FREE_GB=20; D_BBR=bbr
  _EXEC_STEP_STATE=""; _EXEC_STEP_FAIL_CLASS=""; _EXEC_STEP_DETAIL=""
  _EXEC_FORCE_RECONFIG=""
}
reset_sysroot() {
  rm -rf "$VPSDAZI_SYSROOT" "$VPSDAZI_STATE_DIR"
  mkdir -p "$VPSDAZI_SYSROOT/etc" "$VPSDAZI_SYSROOT/proc" "$VPSDAZI_STATE_DIR"
  printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$VPSDAZI_SYSROOT/proc/swaps"
  set_d
}

echo "== P1-03 Swap 假成功 =="
# fstab 语义解析：noauto 不算持久化，注释不算，缺文件 unknown
printf '/swapfile none swap noauto 0 0\n' > "$WORK/fstab"
detect_fstab_swap_persistent "$WORK/fstab"; assert_eq "1" "$?" "P1-03 只有 noauto 行不算持久化"
printf '/swapfile none swap sw,noauto 0 0\n' > "$WORK/fstab"
detect_fstab_swap_persistent "$WORK/fstab"; assert_eq "1" "$?" "P1-03 sw,noauto 不算持久化"
printf '/swapfile none swap pri=1,noauto 0 0\n' > "$WORK/fstab"
detect_fstab_swap_persistent "$WORK/fstab"; assert_eq "1" "$?" "P1-03 pri,noauto 不算持久化"
printf '# /swapfile none swap sw 0 0\n' > "$WORK/fstab"
detect_fstab_swap_persistent "$WORK/fstab"; assert_eq "1" "$?" "P1-03 注释行不算持久化"
printf '/swapfile none swap sw 0 0\n' > "$WORK/fstab"
detect_fstab_swap_persistent "$WORK/fstab"; assert_eq "0" "$?" "P1-03 合法例外 sw 行算持久化"
printf 'UUID=abc none swap defaults 0 0\n/swapfile none swap noauto 0 0\n' > "$WORK/fstab"
detect_fstab_swap_persistent "$WORK/fstab"; assert_eq "0" "$?" "P1-03 另一条自动行算持久化"
detect_fstab_swap_persistent "$WORK/fstab" /swapfile; assert_eq "1" "$?" "P1-03 指定 /swapfile 只认它自己的行"
detect_fstab_swap_persistent "$WORK/no-such-fstab"; assert_eq "2" "$?" "P1-03 fstab 读不到是 unknown 不是无"

# 已有合理 Swap：持久化确认才 already_ok，不过标 partial
reset_sysroot; D_SWAP_MB=1024; D_FSTAB_SWAP=yes
printf '/swapfile file 1048576 0 -2\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf '/swapfile none swap sw 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "P1-03 合法例外 合理且持久化 already_ok 返回0"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "P1-03 合法例外 标 already_ok"
reset_sysroot; D_SWAP_MB=1024; D_FSTAB_SWAP=no
printf '/swapfile file 1048576 0 -2\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "P1-03 合理但无持久化返回非零"
assert_eq "partial" "$_EXEC_STEP_STATE" "P1-03 合理但无持久化标 partial 不标 already_ok"
assert_contains "$_EXEC_STEP_DETAIL" "重启后可能消失" "P1-03 说明重启可能消失"
reset_sysroot; D_SWAP_MB=1024; D_FSTAB_SWAP=unknown
printf '/swapfile file 1048576 0 -2\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
step_swap >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "P1-03 持久化 unknown 返回非零"
assert_eq "partial" "$_EXEC_STEP_STATE" "P1-03 持久化 unknown 标 partial"
reset_sysroot; D_ZRAM=yes; D_SWAP_MB=0; D_FSTAB_SWAP=no
printf '/dev/zram0 partition 1048576 0 100\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
step_swap >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "P1-03 合法例外 ZRAM 不要求 fstab"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "P1-03 合法例外 ZRAM already_ok"

# 目标判定横扫：续跑复核同样要求持久化
reset_sysroot; D_SWAP_MB=1024; D_FSTAB_SWAP=no
printf '/swapfile file 1048576 0 -2\n' >> "$VPSDAZI_SYSROOT/proc/swaps"
printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
declare -a OC_PROG_STEP_STATE=(); OC_PROG_STEP_STATE[4]=already_ok
if _exec_progress_step_still_valid 4; then bad "P1-03 续跑无持久化不跳过第4步"; else ok "P1-03 续跑无持久化不跳过第4步"; fi
D_FSTAB_SWAP=yes
printf '/swapfile none swap sw 0 0\n' >> "$VPSDAZI_SYSROOT/etc/fstab"
if _exec_progress_step_still_valid 4; then ok "P1-03 合法例外 续跑持久化确认可跳过"; else bad "P1-03 合法例外 续跑持久化确认可跳过"; fi

# 新建 swapfile 撞上原有 noauto 行：当前可用但标 partial，不宣称持久化
reset_sysroot
printf '/dev/sda1 / ext4 defaults 0 1\n/swapfile none swap noauto 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap 128 >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "P1-03 新建撞 noauto 返回非零"
assert_eq "partial" "$_EXEC_STEP_STATE" "P1-03 新建撞 noauto 标 partial"
assert_contains "$_EXEC_STEP_DETAIL" "noauto" "P1-03 新建撞 noauto 说明原因"
assert_not_contains "$_EXEC_STEP_DETAIL" "持久化已验证" "P1-03 新建撞 noauto 不宣称持久化已验证"
if [ -e "$VPSDAZI_SYSROOT/swapfile" ]; then ok "P1-03 partial 保留当前可用 swapfile 不回滚"; else bad "P1-03 partial 保留当前可用 swapfile 不回滚"; fi
assert_file_contains "$VPSDAZI_SYSROOT/proc/swaps" "swapfile" "P1-03 partial 时 Swap 当前已启用"

# 重复行一 noauto 一自动：去重保留自动行，不删好行只剩 noauto
reset_sysroot
printf '/dev/sda1 / ext4 defaults 0 1\n/swapfile none swap noauto 0 0\n/swapfile none swap sw 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap 128 >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "P1-03 合法例外 重复行保留自动行成功"
assert_eq "1" "$(grep -cE '^/swapfile[[:space:]]' "$VPSDAZI_SYSROOT/etc/fstab")" "P1-03 重复行去重只剩一条"
assert_not_contains "$(cat "$VPSDAZI_SYSROOT/etc/fstab")" "noauto" "P1-03 重复行删掉 noauto 那条"

# 新建正常路径仍成功
reset_sysroot
printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
step_swap 128 >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "P1-03 合法例外 新建正常成功"
assert_eq "success_verified" "$_EXEC_STEP_STATE" "P1-03 合法例外 新建标 success_verified"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fstab" "/swapfile none swap sw 0 0" "P1-03 合法例外 fstab 写自动启用行"

echo "== P1-11 自动更新总开关+续跑定时器 =="
reset_sysroot
mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
cat > "$FAKE_STATE/apt-dump-base" <<'EOF'
APT::Periodic::Enable "0";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
EOF
_exec_unattended_effective
assert_eq "off" "$_EXEC_UU_PERIODIC" "P1-11 总开关关时子开关1也不算开"
sed -i '/Periodic::Enable/d' "$FAKE_STATE/apt-dump-base"
_exec_unattended_effective
assert_eq "on" "$_EXEC_UU_PERIODIC" "P1-11 合法例外 总开关缺失默认开"
printf 'APT::Periodic::Enable "false";\n' >> "$FAKE_STATE/apt-dump-base"
_exec_unattended_effective
assert_eq "off" "$_EXEC_UU_PERIODIC" "P1-11 总开关 false 算关"
# 目标判定含定时器：配置全对但 timer 没跑不算已符合/续跑不跳过
cat > "$FAKE_STATE/apt-dump-base" <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
EOF
rm -f "$FAKE_STATE"/timer-*
if _exec_unattended_target_ok; then bad "P1-11 timer 没跑不算已符合"; else ok "P1-11 timer 没跑不算已符合"; fi
declare -a OC_PROG_STEP_STATE=(); OC_PROG_STEP_STATE[5]=success_verified
if _exec_progress_step_still_valid 5; then bad "P1-11 续跑 timer 没跑不跳过第5步"; else ok "P1-11 续跑 timer 没跑不跳过第5步"; fi
touch "$FAKE_STATE/timer-active-apt-daily.timer" "$FAKE_STATE/timer-enabled-apt-daily.timer" \
      "$FAKE_STATE/timer-active-apt-daily-upgrade.timer" "$FAKE_STATE/timer-enabled-apt-daily-upgrade.timer"
if _exec_unattended_target_ok; then ok "P1-11 合法例外 配置+timer 全对算已符合"; else bad "P1-11 合法例外 配置+timer 全对算已符合"; fi
if _exec_progress_step_still_valid 5; then ok "P1-11 合法例外 续跑全对可跳过"; else bad "P1-11 合法例外 续跑全对可跳过"; fi
# 选开时 drop-in 写总开关，覆盖前面的 Enable 0
reset_sysroot
mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
cat > "$FAKE_STATE/apt-dump-base" <<'EOF'
APT::Periodic::Enable "0";
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
EOF
rm -f "$FAKE_STATE"/timer-*
step_unattended_optional >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "P1-11 总开关原关时选开成功"
assert_eq "success_verified" "$_EXEC_STEP_STATE" "P1-11 选开标 success_verified"
assert_file_contains "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/52vpsdazi-unattended.conf" 'APT::Periodic::Enable "1";' "P1-11 drop-in 写总开关开"
# 后排配置把总开关关掉：验不过如实失败，不假成功
reset_sysroot
mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
printf 'APT::Periodic::Enable "0";\n' > "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/99-zzz.conf"
cat > "$FAKE_STATE/apt-dump-base" <<'EOF'
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
EOF
step_unattended_optional >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "P1-11 后排总开关关时选开如实失败"
case "$_EXEC_STEP_STATE" in success_verified|already_ok) bad "P1-11 后排总开关关不标成功" ;; *) ok "P1-11 后排总开关关不标成功" ;; esac

echo "== P1-13 iperf3 独立入口 guard =="
# 包状态解析：未装与 unknown 分开
export VPSDAZI_TEST_IPERF3_PKG=auto
echo notfound > "$FAKE_STATE/dpkg-mode"
assert_eq "not-installed" "$(tool_iperf3_pkg_state)" "P1-13 dpkg 无此包记 not-installed"
echo installed > "$FAKE_STATE/dpkg-mode"
assert_eq "installed" "$(tool_iperf3_pkg_state)" "P1-13 合法例外 dpkg 已装记 installed"
echo config > "$FAKE_STATE/dpkg-mode"
assert_eq "not-installed" "$(tool_iperf3_pkg_state)" "P1-13 只有 config-files 残留记 not-installed"
echo broken > "$FAKE_STATE/dpkg-mode"
assert_eq "unknown" "$(tool_iperf3_pkg_state)" "P1-13 dpkg 其它错误记 unknown 不猜未装"
# 未装时 unknown 转 no，本次新启能停掉
out=$(
  export VPSDAZI_TEST_IPERF3_PKG=not-installed
  export VPSDAZI_TEST_IPERF3_ENABLED=unknown VPSDAZI_TEST_IPERF3_ACTIVE=unknown VPSDAZI_TEST_IPERF3_LISTEN=no
  tool_iperf3_guard_begin
  echo "before=$TOOL_IPERF3_BEFORE_ENABLED/$TOOL_IPERF3_BEFORE_ACTIVE"
  VPSDAZI_TEST_IPERF3_ENABLED=yes; VPSDAZI_TEST_IPERF3_ACTIVE=yes; VPSDAZI_TEST_IPERF3_LISTEN=yes
  tool_iperf3_guard_end; echo "rc=$? listen=$VPSDAZI_TEST_IPERF3_LISTEN"
)
assert_contains "$out" "before=no/no" "P1-13 未装时运行前记 no 不是 unknown"
assert_contains "$out" "本次新启的已关闭" "P1-13 未装新启守护收尾停掉"
assert_contains "$out" "rc=0 listen=no" "P1-13 未装新启停后验证未监听"
# 包状态 unknown 时保持 unknown，不自动停
out=$(
  export VPSDAZI_TEST_IPERF3_PKG=unknown
  export VPSDAZI_TEST_IPERF3_ENABLED=unknown VPSDAZI_TEST_IPERF3_ACTIVE=unknown VPSDAZI_TEST_IPERF3_LISTEN=unknown
  tool_iperf3_guard_begin
  VPSDAZI_TEST_IPERF3_ENABLED=yes; VPSDAZI_TEST_IPERF3_ACTIVE=yes; VPSDAZI_TEST_IPERF3_LISTEN=yes
  tool_iperf3_guard_end; echo "rc=$? listen=$VPSDAZI_TEST_IPERF3_LISTEN"
)
assert_contains "$out" "没有自动停止" "P1-13 合法例外 状态 unknown 不自动停"
assert_contains "$out" "rc=1 listen=yes" "P1-13 状态 unknown 收尾返回失败且未停"
# 原有服务（手工 unit，包未装）不覆盖明确 yes
out=$(
  export VPSDAZI_TEST_IPERF3_PKG=not-installed
  export VPSDAZI_TEST_IPERF3_ENABLED=yes VPSDAZI_TEST_IPERF3_ACTIVE=yes VPSDAZI_TEST_IPERF3_LISTEN=yes
  tool_iperf3_guard_begin
  echo "before=$TOOL_IPERF3_BEFORE_ENABLED/$TOOL_IPERF3_BEFORE_ACTIVE"
  tool_iperf3_guard_end; echo "rc=$?"
)
assert_contains "$out" "before=yes/yes" "P1-13 合法例外 原有明确状态不被未装覆盖"
assert_contains "$out" "是你原有的服务，没有动它" "P1-13 合法例外 原有服务不动"
# 独立入口全路径：装包新启守护，客户端跑完收尾停掉
rm -f "$FAKEBIN/iperf3"; hash -r
out=$(
  export VPSDAZI_TEST_IPERF3_PKG=not-installed
  export VPSDAZI_TEST_IPERF3_ENABLED=unknown VPSDAZI_TEST_IPERF3_ACTIVE=unknown VPSDAZI_TEST_IPERF3_LISTEN=no
  tool_is_tty() { return 0; }
  tool_apt_install_silent() {
    printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/iperf3"; chmod +x "$FAKEBIN/iperf3"; hash -r
    VPSDAZI_TEST_IPERF3_ENABLED=yes; VPSDAZI_TEST_IPERF3_ACTIVE=yes; VPSDAZI_TEST_IPERF3_LISTEN=yes
    export VPSDAZI_TEST_IPERF3_ENABLED VPSDAZI_TEST_IPERF3_ACTIVE VPSDAZI_TEST_IPERF3_LISTEN
  }
  tool_run_tty() { echo "STARTED:$*"; return 0; }
  tool_run_pkg_tool iperf3 -c 127.0.0.1; echo "rc=$? listen=$VPSDAZI_TEST_IPERF3_LISTEN"
)
assert_contains "$out" "STARTED:iperf3 -c 127.0.0.1" "P1-13 独立入口客户端真运行"
assert_contains "$out" "本次新启的已关闭" "P1-13 独立入口装包新启守护被停掉"
assert_contains "$out" "rc=0 listen=no" "P1-13 独立入口收尾验证未监听"
# 独立入口守护清理未确认：整体失败不假成功
out=$(
  export VPSDAZI_TEST_IPERF3_PKG=unknown
  export VPSDAZI_TEST_IPERF3_ENABLED=unknown VPSDAZI_TEST_IPERF3_ACTIVE=unknown VPSDAZI_TEST_IPERF3_LISTEN=unknown
  tool_is_tty() { return 0; }
  tool_run_tty() {
    VPSDAZI_TEST_IPERF3_ENABLED=yes; VPSDAZI_TEST_IPERF3_ACTIVE=yes; VPSDAZI_TEST_IPERF3_LISTEN=yes
    export VPSDAZI_TEST_IPERF3_ENABLED VPSDAZI_TEST_IPERF3_ACTIVE VPSDAZI_TEST_IPERF3_LISTEN
    echo "STARTED:$*"; return 0
  }
  tool_run_pkg_tool iperf3 -c 127.0.0.1; echo "rc=$? listen=$VPSDAZI_TEST_IPERF3_LISTEN"
)
assert_contains "$out" "没有自动停止" "P1-13 独立入口状态 unknown 明说未停"
assert_contains "$out" "rc=1 listen=yes" "P1-13 独立入口清理未确认整体返回失败"
# 独立入口参数拒绝也收尾（不留 guard 计数、不假装运行）
out=$(
  export VPSDAZI_TEST_IPERF3_PKG=installed
  export VPSDAZI_TEST_IPERF3_ENABLED=no VPSDAZI_TEST_IPERF3_ACTIVE=no VPSDAZI_TEST_IPERF3_LISTEN=no
  tool_is_tty() { return 0; }
  tool_run_tty() { echo "SHOULD-NOT-RUN"; return 0; }
  tool_run_pkg_tool iperf3 -s 2>&1; echo "rc=$?"
  tool_iperf3_guard_end; echo "extra-end-rc=$?"
)
assert_contains "$out" "拒绝：iperf3 服务端" "P1-13 合法例外 服务端参数仍拒绝"
assert_not_contains "$out" "SHOULD-NOT-RUN" "P1-13 参数拒绝不运行"
assert_contains "$out" "rc=2" "P1-13 参数拒绝返回2"
assert_contains "$out" "5201 未监听" "P1-13 参数拒绝也 guard 收尾"
# 非交互终端拒绝保持原样：不装包、不多 guard 输出
out=$(
  export VPSDAZI_TEST_IPERF3_PKG=installed
  export VPSDAZI_TEST_IPERF3_ENABLED=no VPSDAZI_TEST_IPERF3_ACTIVE=no VPSDAZI_TEST_IPERF3_LISTEN=no
  tool_is_tty() { return 1; }
  tool_run_pkg_tool iperf3 -c 127.0.0.1 2>&1; echo "rc=$?"
)
assert_contains "$out" "需要在终端里运行" "P1-13 合法例外 非tty仍拒绝"
assert_not_contains "$out" "5201 未监听" "P1-13 合法例外 非tty不多 guard 输出"
assert_contains "$out" "rc=2" "P1-13 合法例外 非tty返回2"
# netquality 依赖含 iperf3：guard 在补依赖之前（源码顺序回归）
_guard_line=$(grep -n 'tcpfit|netquality) tool_iperf3_guard_begin' core/toolbox.sh | head -n1 | cut -d: -f1)
_deps_line=$(awk '/^tool_run_external\(\)/{f=1} f && /tool_ensure_deps/{print NR; exit}' core/toolbox.sh)
if [ -n "$_guard_line" ] && [ -n "$_deps_line" ] && [ "$_guard_line" -lt "$_deps_line" ]; then
  ok "P1-13 netquality guard 在补依赖之前"
else
  bad "P1-13 netquality guard 在补依赖之前（guard=$_guard_line deps=$_deps_line）"
fi
unset VPSDAZI_TEST_IPERF3_PKG

echo "== P1-06 命令集 apt 假成功 =="
run_update_list() {
  (
    vpscmd_apt_guard() { return 0; }
    vpscmd_require_mutation() { return 0; }
    state_mutation_lock() { return 0; }
    state_mutation_unlock() { return 0; }
    vpscmd_apt_busy() { return 1; }
    vpscmd_pkg_update_list
  )
}
: > "$FAKE_LOG"; echo 100 > "$FAKE_STATE/apt-update-rc"
out=$(run_update_list 2>&1)
assert_contains "$out" "操作失败" "P1-06 部分源失败标操作失败"
assert_contains "$out" "部分软件源刷新失败" "P1-06 文案说清可能只是部分源失败"
assert_contains "$out" "不能当成全部最新" "P1-06 文案说清不能当全部最新"
assert_file_contains "$FAKE_LOG" "apt-get -o APT::Update::Error-Mode=any update" "P1-06 update 带 Error-Mode=any"
rm -f "$FAKE_STATE/apt-update-rc"
out=$(run_update_list 2>&1)
assert_contains "$out" "操作成功" "P1-06 合法例外 全部源成功才标成功"
# Docker 两处刷新同口径（源码回归，防横扫遗漏）
_n=$(grep -c 'APT::Update::Error-Mode=any update' core/toolbox.sh)
if [ "$_n" -ge 3 ]; then ok "P1-06 toolbox 三处 update 都带 Error-Mode=any"; else bad "P1-06 toolbox 三处 update 都带 Error-Mode=any（实际 $_n）"; fi

echo "== P1-12 ACME 目录碰撞 =="
assert_eq "_.example.com" "$(tool_acme_certdir_name '*.example.com')" "P1-12 泛域名目录用下划线形式"
assert_eq "wildcard.example.com" "$(tool_acme_certdir_name 'wildcard.example.com')" "P1-12 合法例外 普通 wildcard 域名目录不变"
if [ "$(tool_acme_certdir_name '*.example.com')" != "$(tool_acme_certdir_name 'wildcard.example.com')" ]; then
  ok "P1-12 泛域名与 wildcard 普通域名不撞目录"
else
  bad "P1-12 泛域名与 wildcard 普通域名不撞目录"
fi
assert_eq "example.com" "$(tool_acme_certdir_name 'example.com')" "P1-12 合法例外 普通域名目录不变"
assert_eq "_.sub.example.com" "$(tool_acme_certdir_name '*.sub.example.com')" "P1-12 子域泛域名下划线形式"
if tool_acme_valid_domain 'wildcard.example.com'; then ok "P1-12 wildcard 是合法普通域名（碰撞前提成立）"; else bad "P1-12 wildcard 是合法普通域名"; fi
if tool_acme_valid_domain '_.example.com'; then bad "P1-12 下划线域名不合法（不会撞）"; else ok "P1-12 下划线域名不合法（不会撞）"; fi
# 内部候选：泛域名认 _. 目录，普通域名不认泛域名目录
_dirs=$(tool_acme_internal_dirs /acme '*.example.com')
assert_contains "$_dirs" "/acme/_.example.com_ecc" "P1-12 泛域名内部候选含 _. 目录"
_dirs=$(tool_acme_internal_dirs /acme 'example.com')
assert_not_contains "$_dirs" "_.example.com" "P1-12 合法例外 普通域名不认泛域名内部目录"
mkdir -p "$WORK/acme/_.example.com_ecc"
printf 'cert\n' > "$WORK/acme/_.example.com_ecc/fullchain.cer"
assert_eq "$WORK/acme/_.example.com_ecc/fullchain.cer" "$(tool_acme_internal_cert "$WORK/acme" '*.example.com')" "P1-12 内部证书找到 _. 目录"
# 已有证书验证认 _. 目录的真实证书（SAN 精确匹配）
if command -v openssl >/dev/null 2>&1; then
  mkdir -p "$WORK/acme2/_.example.com_ecc"
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
    -keyout "$WORK/acme2/_.example.com_ecc/_.example.com.key" \
    -out "$WORK/acme2/_.example.com_ecc/_.example.com.cer" \
    -subj "/CN=example.com" \
    -addext "subjectAltName=DNS:*.example.com,DNS:example.com" >/dev/null 2>&1
  if tool_acme_verify_existing "$WORK/acme2" '*.example.com' '*.example.com' 'example.com' 2>/dev/null; then
    ok "P1-12 已有泛域名证书在 _. 目录可验证"
  else
    bad "P1-12 已有泛域名证书在 _. 目录可验证"
  fi
fi
# 已有 wildcard 目录不迁移：部署提示明说（源码回归）
if grep -q 'wildcard\.\${domain#' core/toolbox.sh && grep -q '旧目录不迁移、不动' core/toolbox.sh; then
  ok "P1-12 已有 wildcard 目录不迁移且部署时明说"
else
  bad "P1-12 已有 wildcard 目录不迁移且部署时明说"
fi

echo ""
echo "test-v703-group3 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
