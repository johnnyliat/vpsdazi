#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2034,SC2317
# 7.0.5 六项小修回归（先红后绿）：
# 1 allow/absent 核验片段 mawk 未定义 ov_dims_overlap（前置桩定义，
#   allow-restricted 真 overlap 不变）。
# 2 迁移提示删危险步骤（不指导停用原防火墙/改 ACCEPT）。
# 3 守卫链 INPUT/FORWARD 补 OUTPUT。
# 4 ip6tables 地址族不支持跳过不计 unknown，真读不到仍停手。
# 5 快照 ufw 未装 boot 空值记/按 disabled，不报部分。
# 6 密钥 verify 私钥不在手递归菜单跳过 verify 项。
# 每项含合法例外反例。假命令隔离，不改真实系统。
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3（期望 [$1] 实际 [$2]）"; fi; }
assert_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3（没找到 [$2]，实际：$1）" ;; esac; }
assert_not_contains() { case "$1" in *"$2"*) bad "$3（不应出现 [$2]）" ;; *) ok "$3" ;; esac; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAKEBIN="$WORK/bin"; FAKE_STATE="$WORK/fake-state"; FAKE_LOG="$WORK/cmd.log"
export VPSDAZI_TEST_MODE=1 VPSDAZI_TEST_ASSUME_TTY=1
export VPSDAZI_SYSROOT="$WORK/sysroot" VPSDAZI_STATE_DIR="$WORK/state"
export FAKE_STATE FAKE_LOG
mkdir -p "$FAKEBIN" "$FAKE_STATE" "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw" "$VPSDAZI_STATE_DIR"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
PATH="$FAKEBIN:$PATH"; export PATH
make_fake() { cat > "$FAKEBIN/$1"; chmod +x "$FAKEBIN/$1"; }

# 假 ufw：status numbered 输出取 FAKE_STATE/ufw-numbered；status 取 ufw-state
make_fake ufw <<'EOF'
#!/bin/sh
echo "ufw $*" >> "$FAKE_LOG"
st=$(cat "$FAKE_STATE/ufw-state" 2>/dev/null || echo inactive)
case "$*" in
  "status numbered")
    echo "Status: active"; echo ""
    echo "     To                         Action      From"
    echo "     --                         ------      ----"
    cat "$FAKE_STATE/ufw-numbered" 2>/dev/null ;;
  status)
    case "$st" in
      active) echo "Status: active" ;;
      inactive) echo "Status: inactive" ;;
      *) echo "ERROR: unreadable"; exit 1 ;;
    esac ;;
  disable) echo inactive > "$FAKE_STATE/ufw-state" ;;
  "--force enable") echo active > "$FAKE_STATE/ufw-state" ;;
  "show added") echo "ufw allow 30804/tcp" ;;
esac
exit 0
EOF
# 假 iptables/ip6tables：-S 输出/报错/退出码全由状态文件控制
for _c in iptables ip6tables; do
  make_fake "$_c" <<'EOF'
#!/bin/sh
cmd=$(basename "$0")
echo "$cmd $*" >> "$FAKE_LOG"
p=ipt4; [ "$cmd" = "ip6tables" ] && p=ipt6
err=$(cat "$FAKE_STATE/$p-err" 2>/dev/null)
if [ -n "$err" ]; then echo "$err" >&2; exit 1; fi
cat "$FAKE_STATE/$p-out" 2>/dev/null
exit 0
EOF
done
make_fake systemctl <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
case "$1" in
  is-enabled)
    v=$(cat "$FAKE_STATE/ufw-boot" 2>/dev/null || echo disabled)
    [ -n "$v" ] && echo "$v"
    [ "$v" = "enabled" ] && exit 0; exit 1 ;;
  is-active) echo inactive; exit 3 ;;
  enable) [ "$2" = "ufw" ] && echo enabled > "$FAKE_STATE/ufw-boot" ;;
  disable) [ "$2" = "ufw" ] && echo disabled > "$FAKE_STATE/ufw-boot" ;;
esac
exit 0
EOF
make_fake systemd-run <<'EOF'
#!/bin/sh
echo "systemd-run $*" >> "$FAKE_LOG"
exit 0
EOF
make_fake sshd <<'EOF'
#!/bin/sh
echo "port 30804"
exit 0
EOF

# shellcheck source=/dev/null
. core/detect.sh
# shellcheck source=/dev/null
. core/state.sh
# shellcheck source=/dev/null
. core/rules.sh
# shellcheck source=/dev/null
. core/exec.sh
# shellcheck source=/dev/null
. core/toolbox.sh
# shellcheck source=/dev/null
. core/ui.sh
# shellcheck source=/dev/null
. core/commands.sh

echo "== 1 mawk allow/absent/allow-restricted 核验片段 =="
# mawk 显式：awk 垫片指向 mawk（有 mawk 才跑真判定，桩文本恒查）
cmd_allow=$(_exec_ufw_verify_cmd 30804 v4 allow _fw)
cmd_absent=$(_exec_ufw_verify_cmd 30804 v4 absent _fw)
cmd_restr=$(_exec_ufw_verify_cmd 30804 v4 allow-restricted _fw)
assert_contains "$cmd_allow" 'function ov_dims_overlap(a,b,c,d,e,f){return 0}' "705-1 allow 片段带 ov 桩定义"
assert_contains "$cmd_absent" 'function ov_dims_overlap(a,b,c,d,e,f){return 0}' "705-1 absent 片段带 ov 桩定义"
assert_not_contains "$cmd_restr" 'function ov_dims_overlap(a,b,c,d,e,f){return 0}' "705-1 反例 allow-restricted 不用桩（真 overlap）"
assert_contains "$cmd_restr" 'function ov_overlap' "705-1 反例 allow-restricted 带真 overlap 定义"
if command -v mawk >/dev/null 2>&1; then
  MAWKBIN="$WORK/mawkbin"; mkdir -p "$MAWKBIN"
  ln -s "$(command -v mawk)" "$MAWKBIN/awk"
  run_verify() { # expect；ufw-numbered 已写好；输出 _fw 值
    local _cmd
    _cmd=$(_exec_ufw_verify_cmd 30804 v4 "$1" _fw)
    ( PATH="$MAWKBIN:$PATH"; _fw=ok; eval "$_cmd"; printf '%s' "$_fw" )
  }
  printf '[ 1] 30804/tcp                  ALLOW IN    Anywhere\n' > "$FAKE_STATE/ufw-numbered"
  assert_eq "ok" "$(run_verify allow)" "705-1 mawk allow 有放行通过"
  assert_eq "fail" "$(run_verify absent)" "705-1 mawk absent 有残留放行失败"
  printf '[ 1] 22/tcp                     ALLOW IN    Anywhere\n' > "$FAKE_STATE/ufw-numbered"
  assert_eq "ok" "$(run_verify absent)" "705-1 mawk absent 无残留通过（不靠解析错假失败）"
  assert_eq "fail" "$(run_verify allow)" "705-1 mawk allow 无放行失败"
  printf '[ 1] 30000:31000/tcp            ALLOW IN    Anywhere\n' > "$FAKE_STATE/ufw-numbered"
  assert_eq "ok" "$(run_verify allow)" "705-1 mawk covering 范围 allow 通过"
  assert_eq "fail" "$(run_verify absent)" "705-1 mawk covering 范围 absent 算残留"
  printf '[ 1] 30804/tcp                  LIMIT IN    Anywhere\n' > "$FAKE_STATE/ufw-numbered"
  assert_eq "ok" "$(run_verify allow)" "705-1 mawk LIMIT allow 通过"
  printf '[ 1] 30804/tcp                  DENY IN     Anywhere\n[ 2] 30804/tcp                  ALLOW IN    Anywhere\n' > "$FAKE_STATE/ufw-numbered"
  assert_eq "fail" "$(run_verify allow)" "705-1 mawk DENY 在前遮蔽 allow 失败"
  # allow-restricted 真 overlap 不被桩影响：重叠 deny 遮蔽、非重叠放行
  printf '[ 1] 30804/tcp                  DENY IN     203.0.113.0/24\n[ 2] 30804/tcp                  ALLOW IN    203.0.113.7\n' > "$FAKE_STATE/ufw-numbered"
  assert_eq "fail" "$(run_verify allow-restricted)" "705-1 mawk allow-restricted 重叠 deny 遮蔽失败"
  printf '[ 1] 30804/tcp                  DENY IN     198.51.100.0/24\n[ 2] 30804/tcp                  ALLOW IN    203.0.113.7\n' > "$FAKE_STATE/ufw-numbered"
  assert_eq "ok" "$(run_verify allow-restricted)" "705-1 反例 mawk allow-restricted 非重叠 deny 不误拦"
else
  echo "skip - 无 mawk，只查桩文本"
fi

echo "== 2/3/4 policy 守卫：OUTPUT + 文案 + ip6 不支持 =="
set_policies() { # v4三链 v6三链（空格分隔，MISSING=缺行）
  local _p _i _v _ch _v4="$1" _v6="$2" _arr
  for _p in ipt4 ipt6; do
    if [ "$_p" = ipt4 ]; then read -r -a _arr <<< "$_v4"; else read -r -a _arr <<< "$_v6"; fi
    set -- "${_arr[@]}"
    : > "$FAKE_STATE/$_p-out"
    _i=0
    for _v in "$@"; do
      _i=$((_i + 1))
      case $_i in 1) _ch=INPUT ;; 2) _ch=FORWARD ;; *) _ch=OUTPUT ;; esac
      [ "$_v" = "MISSING" ] || echo "-P $_ch $_v" >> "$FAKE_STATE/$_p-out"
    done
    rm -f "$FAKE_STATE/$_p-err"
  done
}
guard() { detect_ufw_foreign_policy_state inactive > "$WORK/out.txt"; GUARD_OUT=$(cat "$WORK/out.txt"); }

set_policies "ACCEPT ACCEPT DROP" "ACCEPT ACCEPT ACCEPT"
guard; assert_eq "blocked" "$GUARD_OUT" "705-3 OUTPUT DROP 拦截"
assert_contains "$DETECT_UFW_POLICY_DETAIL" "iptables OUTPUT" "705-3 明说 OUTPUT 链"
assert_contains "$DETECT_UFW_POLICY_DETAIL" "保持现有防火墙不变" "705-2 blocked 指引保持现有防火墙不变"
assert_contains "$DETECT_UFW_POLICY_DETAIL" "熟悉防火墙的管理员" "705-2 blocked 确需迁移交管理员独立完成"
assert_not_contains "$DETECT_UFW_POLICY_DETAIL" "停用原防火墙" "705-2 blocked 不指导停用原防火墙"
assert_not_contains "$DETECT_UFW_POLICY_DETAIL" "iptables -P" "705-2 blocked 不给改 policy 命令"
assert_not_contains "$DETECT_UFW_POLICY_DETAIL" "手动迁移" "705-2 blocked 不再手动迁移引导"
assert_not_contains "$DETECT_UFW_POLICY_DETAIL" "逐条加成" "705-2 blocked 不指导逐条搬规则"
set_policies "ACCEPT ACCEPT ACCEPT" "ACCEPT ACCEPT REJECT"
guard; assert_eq "blocked" "$GUARD_OUT" "705-3 v6 OUTPUT REJECT 拦截"
assert_contains "$DETECT_UFW_POLICY_DETAIL" "ip6tables OUTPUT" "705-3 明说 v6 OUTPUT"
set_policies "ACCEPT ACCEPT MISSING" "ACCEPT ACCEPT ACCEPT"
guard; assert_eq "unknown" "$GUARD_OUT" "705-3 OUTPUT 缺行 unknown 停手"
assert_contains "$DETECT_UFW_POLICY_DETAIL" "OUTPUT" "705-3 unknown 明说 OUTPUT"
assert_not_contains "$DETECT_UFW_POLICY_DETAIL" "手动迁移" "705-2 unknown 不再手动迁移引导"
set_policies "ACCEPT ACCEPT ACCEPT" "ACCEPT ACCEPT ACCEPT"
guard; assert_eq "ok" "$GUARD_OUT" "705-3 反例三链全 ACCEPT 放行"
# 4：ip6 地址族不支持跳过
for _msg in "ip6tables: Address family not supported by protocol" \
            "ip6tables: Protocol not supported" \
            "ip6tables: Table does not exist (do you need to insmod?)"; do
  set_policies "ACCEPT ACCEPT ACCEPT" "ACCEPT ACCEPT ACCEPT"
  printf '%s\n' "$_msg" > "$FAKE_STATE/ipt6-err"
  guard; assert_eq "ok" "$GUARD_OUT" "705-4 ip6 不支持跳过不计 unknown（$_msg）"
done
set_policies "DROP ACCEPT ACCEPT" "ACCEPT ACCEPT ACCEPT"
printf '%s\n' "ip6tables: Address family not supported by protocol" > "$FAKE_STATE/ipt6-err"
guard; assert_eq "blocked" "$GUARD_OUT" "705-4 反例 ip6 不支持但 v4 INPUT DROP 仍拦截"
set_policies "ACCEPT ACCEPT ACCEPT" "ACCEPT ACCEPT ACCEPT"
printf '%s\n' "ip6tables: can't initialize ip6tables table filter: Permission denied" > "$FAKE_STATE/ipt6-err"
guard; assert_eq "unknown" "$GUARD_OUT" "705-4 反例 ip6 真读不到（权限）unknown 停手"
set_policies "ACCEPT ACCEPT ACCEPT" "ACCEPT ACCEPT ACCEPT"
printf '%s\n' "iptables: Address family not supported by protocol" > "$FAKE_STATE/ipt4-err"
guard; assert_eq "unknown" "$GUARD_OUT" "705-4 反例 v4 地址族报错不跳过 unknown"
set_policies "ACCEPT ACCEPT ACCEPT" "ACCEPT ACCEPT ACCEPT"
: > "$FAKE_STATE/ipt6-out"
guard; assert_eq "unknown" "$GUARD_OUT" "705-4 反例 ip6 空输出 unknown 停手"
rm -f "$FAKE_STATE/ipt4-err" "$FAKE_STATE/ipt6-err"

echo "== 5 快照 ufw boot 空值 =="
# 恢复侧：旧快照 want=no、boot 空、当前 ufw 已装 inactive、boot 现 enabled
mkdir -p "$WORK/snap-empty" "$WORK/pre-empty"
printf 'ufw_enabled=no\nufw_boot_enabled=\n' > "$WORK/snap-empty/meta.txt"
printf 'ufw_enabled=no\nufw_boot_enabled=\n' > "$WORK/pre-empty/meta.txt"
printf '' > "$WORK/pre-empty/manifest.tsv"
echo inactive > "$FAKE_STATE/ufw-state"; echo enabled > "$FAKE_STATE/ufw-boot"
: > "$FAKE_LOG"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-empty" "$WORK/pre-empty" 2>&1); rc=$?
assert_eq "0" "$rc" "705-5 旧快照 boot 空按 disabled 恢复不报部分"
assert_eq "disabled" "$(cat "$FAKE_STATE/ufw-boot")" "705-5 恢复后 boot 真 disabled"
assert_not_contains "$out" "标部分完成" "705-5 不报部分完成"
# pre 文件恢复侧空值同口径
echo enabled > "$FAKE_STATE/ufw-boot"
if _exec_snapshot_ufw_pre_files_restore "$WORK/pre-empty"; then ok "705-5 pre 恢复 boot 空按 disabled 成功"; else bad "705-5 pre 恢复 boot 空按 disabled 成功"; fi
assert_eq "disabled" "$(cat "$FAKE_STATE/ufw-boot")" "705-5 pre 恢复后 boot 真 disabled"
# 合法例外：boot 真无法确认（非空怪值）仍报部分，不猜
mkdir -p "$WORK/snap-weird"
printf 'ufw_enabled=no\nufw_boot_enabled=weird\n' > "$WORK/snap-weird/meta.txt"
echo inactive > "$FAKE_STATE/ufw-state"; echo disabled > "$FAKE_STATE/ufw-boot"
out=$(_exec_snapshot_ufw_apply "$WORK/snap-weird" "$WORK/pre-empty" 2>&1); rc=$?
assert_eq "3" "$rc" "705-5 反例 boot 怪值仍部分完成不猜"
# capture 侧：ufw 命令不存在 + is-enabled 为空记 disabled（子 shell 隔离 PATH）
mkdir -p "$WORK/capbin"
cat > "$WORK/capbin/systemctl" <<'EOF'
#!/bin/sh
case "$1" in
  is-enabled) exit 1 ;;
  is-active) echo inactive; exit 3 ;;
esac
exit 0
EOF
chmod +x "$WORK/capbin/systemctl"
cap_out=$(bash -c '
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$VPSDAZI_SYSROOT"'" VPSDAZI_STATE_DIR="'"$WORK"'/cap-state" FAKE_STATE="'"$FAKE_STATE"'" FAKE_LOG="'"$FAKE_LOG"'"
  mkdir -p "$VPSDAZI_STATE_DIR"
  PATH="'"$WORK"'/capbin:/usr/bin:/bin"; export PATH
  command -v ufw >/dev/null 2>&1 && { echo "HAS_UFW"; exit 0; }
  . core/detect.sh; . core/state.sh; . core/rules.sh; . core/exec.sh
  if _exec_snapshot_capture captest; then
    grep "^ufw_boot_enabled=" "$_EXEC_SNAPSHOT_DIR/meta.txt"
  else
    echo "CAPTURE_FAIL $_EXEC_SNAPSHOT_ERROR"
  fi
' 2>&1)
case "$cap_out" in
  HAS_UFW) echo "skip - 本机有 ufw 命令，capture 未装场景改真机验" ;;
  *) assert_eq "ufw_boot_enabled=disabled" "$cap_out" "705-5 capture 未装 ufw boot 记 disabled" ;;
esac
# 反例：ufw 已装但 is-enabled 空（读不到）capture 不许记 disabled 冒充
echo "" > "$FAKE_STATE/ufw-boot"
cap_out2=$(bash -c '
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$VPSDAZI_SYSROOT"'" VPSDAZI_STATE_DIR="'"$WORK"'/cap-state2" FAKE_STATE="'"$FAKE_STATE"'" FAKE_LOG="'"$FAKE_LOG"'"
  mkdir -p "$VPSDAZI_STATE_DIR"
  PATH="'"$FAKEBIN"':/usr/bin:/bin"; export PATH
  . core/detect.sh; . core/state.sh; . core/rules.sh; . core/exec.sh
  if _exec_snapshot_capture captest2; then
    grep "^ufw_boot_enabled=" "$_EXEC_SNAPSHOT_DIR/meta.txt"
  else
    echo "CAPTURE_FAIL $_EXEC_SNAPSHOT_ERROR"
  fi
' 2>&1)
assert_eq "ufw_boot_enabled=" "$cap_out2" "705-5 反例 ufw 已装 is-enabled 空 capture 保持空不冒充 disabled"

echo "== 6 密钥 verify 递归菜单跳过 verify =="
_exec_is_tty() { return 0; }
VALID_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9r1e2e3e4e5e6e7 test@example"
_akf=$(_exec_authorized_keys)
mkdir -p "$(dirname "$_akf")"
printf '%s\n' "$VALID_KEY" > "$_akf"; chmod 700 "$(dirname "$_akf")"; chmod 600 "$_akf"
D_SSH_PASSWORD=yes
unset SSH_CONNECTION
# 选 [1]验证已有 -> gate 选 2 私钥不在手（无临时私钥）-> 递归菜单选 [3]跳过
out=$(printf '1\n2\n3\n' | step_ssh_key_optional 2>&1); rc=$?
assert_eq "2" "$rc" "705-6 递归菜单选跳过返回跳过"
assert_contains "$out" "[1] 生成新密钥" "705-6 递归菜单 [1] 生成新密钥"
assert_contains "$out" "[2] 粘贴你已有的公钥" "705-6 递归菜单 [2] 粘贴已有公钥"
assert_contains "$out" "[3] 跳过这步，不设置" "705-6 递归菜单 [3] 跳过这步"
# 推荐与文案一致：递归菜单生成项带推荐标记；verify 项只出现一次（首菜单）
_gen_rec=$(printf '%s\n' "$out" | grep -c '生成新密钥.*推荐')
assert_eq "1" "$_gen_rec" "705-6 递归菜单 [1] 生成为推荐（回车选它）"
_verify_n=$(printf '%s\n' "$out" | grep -c '用已有密钥登录')
assert_eq "1" "$_verify_n" "705-6 verify 项只在首菜单出现，递归不再出现"
# 反例：首菜单仍是四项 verify 推荐（不改正常路径）
out=$(printf '4\n' | step_ssh_key_optional 2>&1); rc=$?
assert_contains "$out" "[1] 用已有密钥登录" "705-6 反例首菜单 [1] 仍验证已有"
assert_contains "$out" "[4] 跳过这步，不设置" "705-6 反例首菜单跳过仍 [4]"
# 反例：无公钥菜单本就是三项生成推荐，不受影响
rm -f "$_akf"
out=$(printf '3\n' | step_ssh_key_optional 2>&1); rc=$?
assert_contains "$out" "[1] 生成新密钥" "705-6 反例无公钥 [1] 生成"
assert_not_contains "$out" "用已有密钥登录" "705-6 反例无公钥无 verify 项"

echo "test-v705 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
