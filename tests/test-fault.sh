#!/usr/bin/env bash
# 故障注入测试层：每步中断/命令失败/磁盘满/锁占用/外部改配置，
# 验证恢复或明确报错，绝不假成功。全部基于 fixture/test mode/
# 临时 sysroot/假命令，不改宿主机。接入 tests/run.sh 总入口，
# 发版前自动跑（CI 与 integration 容器同样跑）。
# 覆盖口径（如实标注）：这里验证的是失败判定与恢复逻辑在模拟环境
# 的行为；真实断电、真实磁盘满、真实 SSH 断连、安全网 timer 在
# 真实 systemd 下触发只能真机验，见 docs/TEST_MATRIX.md，未在此冒充。
# 专项验收覆盖：九步中断/失败/假成功、安装器磁盘满/切换失败/锁/
# 外部篡改、续跑进度损坏隔离与 v1 迁移、快照回滚冲突拒绝、
# 安全网遗留倒计时/已触发/残留清理。
set -u
unset BASH_ENV ENV
TEST_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=$(cd "$TEST_DIR/.." && pwd)
cd "$REPO_DIR" || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1（缺少：$3）" ;; esac; }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 [$2]，实际 [$3]）"; fi; }
assert_ne() { if [ "$2" != "$3" ]; then ok "$1"; else bad "$1（不应等于 [$2]）"; fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME"
unset VPSDAZI_TEST_MODE VPSDAZI_SOURCE_DIR VPSDAZI_TARBALL_URL VPSDAZI_INSTALL_PREFIX

# ---------- 安装器故障注入 ----------
make_source() {
  dest="$1"; ver="$2"
  mkdir -p "$dest"
  for d in bin core catalog docs scripts; do cp -a "$REPO_DIR/$d" "$dest/"; done
  for f in README.md LICENSE install.sh; do cp -a "$REPO_DIR/$f" "$dest/"; done
  sed -i "s/VPSDAZI_VERSION=\"[^\"]*\"/VPSDAZI_VERSION=\"$ver\"/" "$dest/bin/vpsdazi"
  chmod +x "$dest/bin/vpsdazi"
}
make_installer() {
  bash "$REPO_DIR/scripts/gen-manifest.sh" "$1" > "$2.manifest" 2>/dev/null
  awk -v mf="$2.manifest" '
    BEGIN { while ((getline line < mf) > 0) m = m line "\n" }
    $0 == "__MANIFEST_BEGIN__" { print; printf "%s", m; skip = 1; next }
    $0 == "__MANIFEST_END__" { skip = 0 }
    !skip
  ' "$REPO_DIR/install.sh" > "$2.filled"
  src_ver=$(sed -n 's/^VPSDAZI_VERSION="\(.*\)"/\1/p' "$1/bin/vpsdazi" | head -n 1)
  sed "s/^VPSDAZI_RELEASE_VERSION=.*/VPSDAZI_RELEASE_VERSION=\"$src_ver\"/" "$2.filled" > "$2"
  chmod +x "$2"
}
SRC1="$WORK/src1"; make_source "$SRC1" 1.0.0
INST1="$WORK/install1.sh"; make_installer "$SRC1" "$INST1"
SRC2="$WORK/src2"; make_source "$SRC2" 1.0.1
INST2="$WORK/install2.sh"; make_installer "$SRC2" "$INST2"
PREFIX="$WORK/prefix"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC1" VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST1" --no-run 2>&1); RC=$?
assert_eq "故障注入基线安装成功" "0" "$RC"

# A1 磁盘满（复制 staging 时 cp 失败）：明确报错、current 不变、无残留
STUB="$WORK/stubbin"; mkdir -p "$STUB"
REAL_CP=$(command -v cp)
cat > "$STUB/cp" <<EOF
#!/bin/sh
case "\$*" in
  *.tmp-*) echo "cp: error writing: No space left on device" >&2; exit 1 ;;
esac
exec $REAL_CP "\$@"
EOF
chmod +x "$STUB/cp"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC2" VPSDAZI_INSTALL_PREFIX="$PREFIX" PATH="$STUB:$PATH" bash "$INST2" --no-run 2>&1); RC=$?
assert_ne "磁盘满复制失败退出码非0" "0" "$RC"
assert_contains "磁盘满明确报错" "$OUT" "复制安装内容失败（磁盘空间不足或来源不可读）"
assert_eq "磁盘满后 current 不变" "versions/1.0.0" "$(readlink "$PREFIX/lib/vpsdazi/current")"
LEFTOVER=$(find "$PREFIX/lib/vpsdazi/versions" -maxdepth 1 -name '.tmp-*' -print)
assert_eq "磁盘满后无 staging 残留" "" "$LEFTOVER"
VER=$("$PREFIX/bin/vpsdazi" --version 2>/dev/null)
assert_contains "磁盘满后旧命令仍可运行" "$VER" "1.0.0"

# A2 切换中途失败（命令链接位置被非空目录占住）：自动恢复旧 current
rm -f "$PREFIX/bin/vpsdazi"
mkdir -p "$PREFIX/bin/vpsdazi"
touch "$PREFIX/bin/vpsdazi/occupant"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC2" VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST2" --no-run 2>&1); RC=$?
assert_ne "切换中途失败退出码非0" "0" "$RC"
assert_contains "切换中途失败明确报告" "$OUT" "切换到新版本失败"
assert_eq "切换中途失败 current 恢复旧版" "versions/1.0.0" "$(readlink "$PREFIX/lib/vpsdazi/current")"
rm -rf "$PREFIX/bin/vpsdazi"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC2" VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST2" --no-run 2>&1); RC=$?
assert_eq "排除故障后重跑升级成功" "0" "$RC"
assert_eq "重跑后 current 是新版" "versions/1.0.1" "$(readlink "$PREFIX/lib/vpsdazi/current")"
assert_eq "重跑后 previous 是旧版" "versions/1.0.0" "$(readlink "$PREFIX/lib/vpsdazi/previous")"

# A3 安装锁占用：第二安装器被拒，不并发改 current
( exec 9>"$PREFIX/lib/vpsdazi/.install.lock"; flock -n 9; sleep 3 ) &
LOCK_PID=$!
sleep 1
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC2" VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST2" --no-run 2>&1); RC=$?
assert_ne "安装锁占用退出码非0" "0" "$RC"
assert_contains "安装锁占用明确拒绝" "$OUT" "另一安装正在进行"
assert_eq "安装锁占用 current 不变" "versions/1.0.1" "$(readlink "$PREFIX/lib/vpsdazi/current")"
wait "$LOCK_PID" 2>/dev/null || true

# A4 外部改配置（篡改 current 内容）后同版本重跑：检出不一致并修复，
# 不冒充「已是当前版本」
echo "externally-modified" >> "$PREFIX/lib/vpsdazi/current/README.md"
OUT=$(env VPSDAZI_TEST_MODE=1 VPSDAZI_SOURCE_DIR="$SRC2" VPSDAZI_INSTALL_PREFIX="$PREFIX" bash "$INST2" --no-run 2>&1); RC=$?
assert_eq "外部篡改后重跑修复成功" "0" "$RC"
assert_contains "外部篡改检出不一致" "$OUT" "同版本内容不一致"
case "$OUT" in *"已是当前版本"*) bad "外部篡改不冒充已是当前版本" ;; *) ok "外部篡改不冒充已是当前版本" ;; esac
if grep -q "externally-modified" "$PREFIX/lib/vpsdazi/current/README.md"; then
  bad "修复后 current 无外部篡改内容"
else
  ok "修复后 current 无外部篡改内容"
fi

# ---------- 九步故障注入（结果判定层） ----------
# 每步三类注入：命令失败(rc=1)、中断(rc=130)、假成功(rc=0 但状态
# unknown)。断言：_EXEC_ANY_FAIL=1、处置不是 complete、状态不是成功。
STEP_OUT=$(bash -c '
  source core/detect.sh; source core/state.sh; source core/rules.sh; source core/exec.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$WORK"'/sysroot-steps" VPSDAZI_STATE_DIR="'"$WORK"'/state-steps"
  mkdir -p "$VPSDAZI_SYSROOT" "$VPSDAZI_STATE_DIR"
  _exec_hist() { :; }
  fail_step() { _EXEC_STEP_FAIL_CLASS="partial"; _EXEC_STEP_DETAIL="注入失败"; return 1; }
  intr_step() { _EXEC_STEP_DETAIL="注入中断"; return 130; }
  unknown_step() { _EXEC_STEP_STATE="unknown"; _EXEC_STEP_DETAIL="注入无法确认"; return 0; }
  for n in 1 2 3 4 5 6 7 8 9; do
    key=$(_exec_step_key "$n")
    for kind in fail intr unknown; do
      _EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=()
      _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=(); _EXEC_ANY_FAIL=0
      _EXEC_IN_ONECLICK="yes"
      _exec_run_step "step$n" "${kind}_step" "$key" apply >/dev/null 2>&1
      disp=$(_exec_result_disposition "$key" "$_EXEC_LAST_STATE" apply)
      echo "$n $key $kind state=$_EXEC_LAST_STATE disp=$disp anyfail=$_EXEC_ANY_FAIL"
    done
  done
')
STEP_LINES=$(printf '%s\n' "$STEP_OUT" | grep -c 'anyfail=1')
assert_eq "九步三类注入全部标记失败（27例）" "27" "$STEP_LINES"
case "$STEP_OUT" in *"disp=complete"*) bad "故障注入处置无 complete 假成功" ;; *) ok "故障注入处置无 complete 假成功" ;; esac
case "$STEP_OUT" in *"state=success_verified"*) bad "故障注入状态无 success 假成功" ;; *) ok "故障注入状态无 success 假成功" ;; esac
for n in 1 2 3 4 5 6 7 8 9; do
  assert_contains "第${n}步注入有记录" "$STEP_OUT" "$n "
done

# B2 提示处 EOF/非交互：按安全项取消，步骤函数不被调用
EOF_OUT=$(bash -c '
  source core/detect.sh; source core/state.sh; source core/rules.sh; source core/exec.sh; source core/ui.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_FIXTURE_DIR="'"$REPO_DIR"'/tests/fixtures/debian13-new"
  detect_collect
  _exec_check_base_packages() { _EXEC_PKG_CHECK=ok; _EXEC_MISSING_PKGS=(curl wget ufw); }
  _exec_choose 1 "建议" 3 "执行" "其他" "跳过这步，不设置"
  echo "choice=$_EXEC_CHOICE"
' </dev/null 2>&1)
assert_contains "EOF 取消按安全项" "$EOF_OUT" "choice=3"
assert_contains "EOF 取消明说已取消" "$EOF_OUT" "已取消"

# B3 真实步骤命令失败：apt-get 全失败时 step_apt_update 如实失败
FAKEBIN="$WORK/fakebin"; mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/apt-get" <<'EOF'
#!/bin/sh
echo "E: Failed to fetch http://deb.debian.org (injected)" >&2
exit 100
EOF
chmod +x "$FAKEBIN/apt-get"
APT_OUT=$(PATH="$FAKEBIN:$PATH" bash -c '
  source core/detect.sh; source core/state.sh; source core/rules.sh; source core/exec.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$WORK"'/sysroot-apt" VPSDAZI_STATE_DIR="'"$WORK"'/state-apt"
  mkdir -p "$VPSDAZI_SYSROOT" "$VPSDAZI_STATE_DIR"
  _exec_hist() { :; }
  _EXEC_IN_ONECLICK="yes"
  step_apt_update >/dev/null 2>&1
  echo "rc=$? class=${_EXEC_STEP_FAIL_CLASS:-} detail=${_EXEC_STEP_DETAIL:-}"
')
assert_contains "apt 全失败步骤 rc=1" "$APT_OUT" "rc=1"
assert_contains "apt 全失败分类 partial" "$APT_OUT" "class=partial"
assert_contains "apt 全失败 detail 明说失败" "$APT_OUT" "失败"

# ---------- 磁盘满与状态写入失败 ----------
# C1 磁盘 97%：方案表明确警告，不静默当正常
DISK_OUT=$(bash -c '
  source core/detect.sh; source core/state.sh; source core/rules.sh; source core/exec.sh; source core/ui.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_FIXTURE_DIR="'"$REPO_DIR"'/tests/fixtures/debian13-new" NO_COLOR=1 COLUMNS=80
  detect_collect
  D_DISK_USED_PCT=97; D_INODE_USED_PCT=95
  _exec_check_base_packages() { _EXEC_PKG_CHECK=ok; _EXEC_MISSING_PKGS=(); }
  _exec_unattended_effective() { _EXEC_UU_PERIODIC=off; _EXEC_UU_LOCKS=not-ok; }
  _exec_print_plan
' 2>&1)
assert_contains "磁盘97%方案警告" "$DISK_OUT" "磁盘已用 97%"
assert_contains "inode95%方案警告" "$DISK_OUT" "inode 已用 95%"

# C2 状态目录不可写（路径被普通文件占住）：记录/收藏明确失败
touch "$WORK/state-as-file"
STATE_OUT=$(bash -c '
  source core/state.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_STATE_DIR="'"$WORK"'/state-as-file"
  history_append test act detail 2>/dev/null; echo "hist_rc=$?"
  state_add_favorite tcpquality 2>/dev/null; echo "fav_rc=$?"
')
assert_contains "状态不可写 history 失败" "$STATE_OUT" "hist_rc=1"
case "$STATE_OUT" in *"fav_rc=0"*) bad "状态不可写收藏不假成功" ;; *) ok "状态不可写收藏不假成功" ;; esac

# ---------- 锁占用（系统修改全局锁） ----------
LOCK_STATE="$WORK/state-lock"
mkdir -p "$LOCK_STATE"
bash -c '
  source core/state.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_STATE_DIR="'"$LOCK_STATE"'"
  state_mutation_lock || exit 1
  sleep 3
' &
LOCK_PID=$!
sleep 1
MUT_OUT=$(bash -c '
  source core/state.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_STATE_DIR="'"$LOCK_STATE"'"
  if state_mutation_lock; then echo "locked"; state_mutation_unlock; else echo "refused"; fi
' 2>&1)
assert_contains "修改锁占用拒绝并发" "$MUT_OUT" "拒绝并发修改"
assert_contains "修改锁占用结果 refused" "$MUT_OUT" "refused"
wait "$LOCK_PID" 2>/dev/null || true
MUT_OUT=$(bash -c '
  source core/state.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_STATE_DIR="'"$LOCK_STATE"'"
  if state_mutation_lock; then echo "locked"; state_mutation_unlock; else echo "refused"; fi
' 2>&1)
assert_contains "修改锁释放后可再抢" "$MUT_OUT" "locked"

# ---------- 外部改配置：备份后被改，恢复回原内容并验证 ----------
EXT_OUT=$(bash -c '
  source core/detect.sh; source core/state.sh; source core/rules.sh; source core/exec.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$WORK"'/sysroot-ext" VPSDAZI_STATE_DIR="'"$WORK"'/state-ext"
  mkdir -p "$VPSDAZI_SYSROOT/etc/ssh" "$VPSDAZI_STATE_DIR"
  _exec_hist() { :; }
  cfg="$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
  printf "Port 22\n" > "$cfg"
  backup=$(backup_file "$cfg" fault-test)
  echo "backup_rc=$?"
  _exec_write_file "$cfg" fault-test 600 "Port 30069
" >/dev/null 2>&1
  echo "write_rc=$? content=$(cat "$cfg")"
  printf "Port 9999 # externally changed\n" > "$cfg"
  _exec_restore_file "$cfg" "$backup" fault-test >/dev/null 2>&1
  echo "restore_rc=$? verified=$_EXEC_RESTORE_VERIFIED content=$(cat "$cfg")"
  # 配置被外部换成软链接：写入拒绝，不替换链接本身
  rm -f "$cfg"; ln -s /etc/hostname "$cfg"
  _exec_write_file "$cfg" fault-test 600 "Port 22
" 2>&1
  echo "symlink_write_rc=$?"
')
assert_contains "外部改配置前备份成功" "$EXT_OUT" "backup_rc=0"
assert_contains "写入新配置生效" "$EXT_OUT" "content=Port 30069"
assert_contains "外部改后恢复验证通过" "$EXT_OUT" "verified=yes"
assert_contains "恢复回原内容" "$EXT_OUT" "content=Port 22"
assert_contains "软链接配置拒绝写入" "$EXT_OUT" "拒绝写入"
case "$EXT_OUT" in *"symlink_write_rc=0"*) bad "软链接配置写入不假成功" ;; *) ok "软链接配置写入不假成功" ;; esac


# ---------- 续跑损坏：隔离留证不假装续跑，v1 迁移不丢 ----------
PROG_OUT=$(bash -c '
  source core/state.sh
  export VPSDAZI_TEST_MODE=1
  run_case() {
    name="$1"; content="$2"
    export VPSDAZI_STATE_DIR="'"$WORK"'/state-prog-$name"
    mkdir -p "$VPSDAZI_STATE_DIR"
    printf "%s" "$content" > "$VPSDAZI_STATE_DIR/oneclick-progress.txt"
    oneclick_progress_load; rc=$?
    backup="none"
    [ -n "${OC_PROG_CORRUPT_BACKUP:-}" ] && [ -f "$OC_PROG_CORRUPT_BACKUP" ] && backup="kept"
    orig="gone"; [ -e "$VPSDAZI_STATE_DIR/oneclick-progress.txt" ] && orig="present"
    echo "$name rc=$rc backup=$backup orig=$orig step1=${OC_PROG_STEP_STATE[1]:-none} migrated=${OC_PROG_MIGRATED:-no}"
  }
  run_case future "version=99
started_at=2026-01-01T00:00:00Z
mode=new
step.1.state=success_verified
"
  run_case garbage "这不是进度文件
"
  run_case dupkey "version=2
version=2
started_at=2026-01-01T00:00:00Z
mode=new
"
  run_case orphan "version=2
started_at=2026-01-01T00:00:00Z
mode=new
step.1.detail=没有状态的详情
"
  run_case badstate "version=2
started_at=2026-01-01T00:00:00Z
mode=new
step.1.state=done-ish
"
  run_case v1 "started_at=2026-01-01T00:00:00Z
mode=business
step1=success_verified
step2=keep
"
  grep -q "^version=2" "$VPSDAZI_STATE_DIR/oneclick-progress.txt" && echo "v1-file-migrated=yes" || echo "v1-file-migrated=no"
  run_case v2 "version=2
started_at=2026-01-01T00:00:00Z
mode=new
snapshot=none
biz_listeners=unknown
biz_services=
step.1.state=success_verified
step.1.detail=完成
end=1
"
  run_case truncated "version=2
started_at=2026-01-01T00:00:00Z
mode=new
snapshot=none
biz_listeners=unknown
biz_services=
step.1.state=success_verified
"
  # 空文件与软链接同样隔离
  export VPSDAZI_STATE_DIR="'"$WORK"'/state-prog-empty"; mkdir -p "$VPSDAZI_STATE_DIR"
  : > "$VPSDAZI_STATE_DIR/oneclick-progress.txt"
  oneclick_progress_load; echo "empty rc=$? backup=$([ -n "${OC_PROG_CORRUPT_BACKUP:-}" ] && echo kept || echo none)"
  export VPSDAZI_STATE_DIR="'"$WORK"'/state-prog-link"; mkdir -p "$VPSDAZI_STATE_DIR"
  ln -s /etc/hostname "$VPSDAZI_STATE_DIR/oneclick-progress.txt"
  oneclick_progress_load; echo "link rc=$?"
')
for case_name in future garbage dupkey orphan badstate truncated empty link; do
  assert_contains "续跑损坏 $case_name 隔离 rc=3" "$PROG_OUT" "$case_name rc=3"
done
assert_contains "续跑损坏备份留证" "$PROG_OUT" "future rc=3 backup=kept orig=gone"
assert_contains "续跑损坏不假装已有进度" "$PROG_OUT" "future rc=3 backup=kept orig=gone step1=none"
assert_contains "v1 进度迁移成功不丢步状态" "$PROG_OUT" "v1 rc=0"
assert_contains "v1 迁移标记" "$PROG_OUT" "migrated=yes"
assert_contains "v1 迁移落盘 v2" "$PROG_OUT" "v1-file-migrated=yes"
assert_contains "v2 进度正常加载" "$PROG_OUT" "v2 rc=0"

# ---------- 回滚冲突：快照被改/清单外路径拒绝恢复不覆盖 ----------
SNAP_OUT=$(bash -c '
  source core/detect.sh; source core/state.sh; source core/rules.sh; source core/exec.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$WORK"'/sysroot-snap" VPSDAZI_STATE_DIR="'"$WORK"'/state-snap"
  mkdir -p "$VPSDAZI_SYSROOT/etc/ssh" "$VPSDAZI_STATE_DIR"
  _exec_hist() { :; }
  D_SSH_PORTS=22; D_TIMEZONE=UTC
  printf "Port 22\n" > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
  printf "vps-test\n" > "$VPSDAZI_SYSROOT/etc/hostname"
  _exec_snapshot_capture fault-test >/dev/null 2>&1; echo "capture_rc=$?"
  snap="$_EXEC_SNAPSHOT_DIR"
  _exec_snapshot_verify "$snap" >/dev/null 2>&1; echo "verify_ok_rc=$?"
  # 外部改当前配置后按快照恢复文件，逐项验证
  printf "Port 9999\n" > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
  _exec_snapshot_apply_files "$snap" >/dev/null 2>&1
  echo "apply_rc=$? content=$(head -n1 "$VPSDAZI_SYSROOT/etc/ssh/sshd_config")"
  # 篡改快照镜像：校验失败，恢复入口拒绝且不覆盖当前配置
  printf "tampered\n" >> "$snap/files/etc/ssh/sshd_config"
  printf "Port 30069\n" > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
  exec_snapshot_restore "$snap" >/dev/null 2>&1; echo "tampered_restore_rc=$?"
  echo "after_tampered=$(head -n1 "$VPSDAZI_SYSROOT/etc/ssh/sshd_config")"
  # 快照目录外路径拒绝
  exec_snapshot_restore /etc >/dev/null 2>&1; echo "outside_restore_rc=$?"
  # 清单塞入白名单外路径拒绝
  printf "/etc/passwd\tfile\t%s\t644\t-\n" "$(printf "a%.0s" $(seq 64))" >> "$snap/manifest.tsv"
  _exec_snapshot_verify "$snap" >/dev/null 2>&1; echo "extra_path_verify_rc=$?"
')
assert_contains "快照拍摄成功" "$SNAP_OUT" "capture_rc=0"
assert_contains "快照校验通过" "$SNAP_OUT" "verify_ok_rc=0"
assert_contains "快照恢复文件回原内容" "$SNAP_OUT" "apply_rc=0 content=Port 22"
case "$SNAP_OUT" in *"tampered_restore_rc=0"*) bad "篡改快照拒绝恢复" ;; *) ok "篡改快照拒绝恢复" ;; esac
assert_contains "篡改快照不覆盖当前配置" "$SNAP_OUT" "after_tampered=Port 30069"
assert_contains "快照目录外拒绝恢复" "$SNAP_OUT" "outside_restore_rc=2"
case "$SNAP_OUT" in *"extra_path_verify_rc=0"*) bad "清单外路径快照拒绝" ;; *) ok "清单外路径快照拒绝" ;; esac

# ---------- 安全网恢复场景：遗留倒计时/已触发/残留清理 ----------
SAFE_BIN="$WORK/safebin"; mkdir -p "$SAFE_BIN"
cat > "$SAFE_BIN/systemctl" <<'EOF'
#!/bin/sh
# is-active 结果由 $FAKE_SYSTEMD_STATE/<unit> 文件内容控制，缺省 inactive
case "$1" in
  is-active)
    f="$FAKE_SYSTEMD_STATE/$2"
    if [ -f "$f" ]; then cat "$f"; else echo inactive; fi
    ;;
  stop) rm -f "$FAKE_SYSTEMD_STATE/$2"; echo stopped ;;
  *) echo ok ;;
esac
exit 0
EOF
chmod +x "$SAFE_BIN/systemctl"
SAFE_OUT=$(FAKE_SYSTEMD_STATE="$WORK/systemd-state" PATH="$SAFE_BIN:$PATH" bash -c '
  source core/detect.sh; source core/state.sh; source core/rules.sh; source core/exec.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$WORK"'/sysroot-safe" VPSDAZI_STATE_DIR="'"$WORK"'/state-safe"
  mkdir -p "$VPSDAZI_SYSROOT" "$VPSDAZI_STATE_DIR" "$FAKE_SYSTEMD_STATE"
  _exec_hist() { :; }
  _exec_safety_boot_maybe_remove() { return 0; }
  state_file="$VPSDAZI_STATE_DIR/ssh-restore-port.state"
  deadline=$(( $(date +%s) + 600 ))
  printf "unit=vpsdazi-test.timer-x\ndeadline_epoch=%s\nrestore_cmd=true\n" "$deadline" > "$state_file"
  # 遗留安全网还在倒计时 + 非交互：阻断叠加新改动，状态保留
  printf "active\n" > "$FAKE_SYSTEMD_STATE/vpsdazi-test.timer-x.timer"
  _exec_leftover_safety_check ssh-port "$state_file" 改端口 </dev/null >/dev/null 2>&1
  echo "leftover_active_rc=$? state=$([ -f "$state_file" ] && echo kept || echo gone) step=${_EXEC_STEP_STATE:-}"
  # timer inactive：state 存在即待恢复，非交互仍阻断且不删 state
  printf "inactive\n" > "$FAKE_SYSTEMD_STATE/vpsdazi-test.timer-x.timer"
  _exec_leftover_safety_check ssh-port "$state_file" 改端口 </dev/null >/dev/null 2>&1
  echo "leftover_stale_rc=$? state=$([ -f "$state_file" ] && echo kept || echo gone)"
  # 安全网已触发后取消：来不及，拒绝假装取消，状态保留
  printf "unit=vpsdazi-test.timer-y\ndeadline_epoch=%s\nrestore_cmd=true\n" "$deadline" > "$state_file"
  touch "$state_file.vpsdazi-test.timer-y.fired"
  printf "inactive\n" > "$FAKE_SYSTEMD_STATE/vpsdazi-test.timer-y.timer"
  _exec_ssh_timer_set ssh-port "vpsdazi-test.timer-y"
  _exec_ssh_safety_net_cancel ssh-port >/dev/null 2>&1
  echo "cancel_fired_rc=$? state=$([ -f "$state_file" ] && echo kept || echo gone) unverified=${_EXEC_SAFETY_NET_UNVERIFIED:-}"
  # 安全网状态写到软链接路径拒绝（不写穿）
  ln -s /etc/hostname "$VPSDAZI_STATE_DIR/link.state"
  _exec_safety_state_write "$VPSDAZI_STATE_DIR/link.state" unit-x "$deadline" true >/dev/null 2>&1
  echo "state_write_symlink_rc=$?"
')
assert_contains "遗留安全网倒计时阻断" "$SAFE_OUT" "leftover_active_rc=2 state=kept step=blocked"
assert_contains "遗留安全网timer inactive仍阻断保留state" "$SAFE_OUT" "leftover_stale_rc=2 state=kept"
case "$SAFE_OUT" in *"cancel_fired_rc=0"*) bad "安全网已触发取消不假成功" ;; *) ok "安全网已触发取消不假成功" ;; esac
assert_contains "安全网已触发状态保留" "$SAFE_OUT" "state=kept unverified=yes"
case "$SAFE_OUT" in *"state_write_symlink_rc=0"*) bad "安全网状态软链接拒绝写入" ;; *) ok "安全网状态软链接拒绝写入" ;; esac

# ---------- C1 审计修复故障注入：失败不假成功、状态不误删 ----------
C1_BIN="$WORK/c1bin"; mkdir -p "$C1_BIN"
cat > "$C1_BIN/systemctl" <<'EOF'
#!/bin/sh
case "$1" in
  is-active) f="$FAKE_SYSTEMD_STATE/$2"; if [ -f "$f" ]; then cat "$f"; else echo inactive; fi ;;
  stop) [ -f "$FAKE_SYSTEMD_STATE/fail-stop" ] && exit 1; rm -f "$FAKE_SYSTEMD_STATE/$2" ;;
  *) echo ok ;;
esac
exit 0
EOF
cat > "$C1_BIN/ufw" <<'EOF'
#!/bin/sh
case "$*" in
  "status numbered") echo "Status: active"; awk '{ printf "[%2d] %s\n", NR, $0 }' "$FAKE_SYSTEMD_STATE/ufw-rules" ;;
  "status") echo "Status: active"; cat "$FAKE_SYSTEMD_STATE/ufw-rules" ;;
  "--force delete "*) [ -f "$FAKE_SYSTEMD_STATE/fail-ufw-delete" ] && exit 1
    awk -v n="$3" 'NR != n' "$FAKE_SYSTEMD_STATE/ufw-rules" > "$FAKE_SYSTEMD_STATE/ufw-rules.tmp"
    mv "$FAKE_SYSTEMD_STATE/ufw-rules.tmp" "$FAKE_SYSTEMD_STATE/ufw-rules" ;;
esac
exit 0
EOF
cat > "$C1_BIN/iptables" <<'EOF'
#!/bin/sh
_f="$FAKE_SYSTEMD_STATE/iptables-rules"; touch "$_f"
case "$1" in
  -S) echo "-P INPUT DROP"; while read -r _p; do [ -n "$_p" ] && echo "-A INPUT -p tcp -m tcp --dport $_p -j ACCEPT"; done < "$_f" ;;
  -C) grep -qx "$6" "$_f" ;;
  -D) [ -f "$FAKE_SYSTEMD_STATE/fail-iptables-delete" ] && exit 1
      grep -vx "$6" "$_f" > "$_f.tmp" 2>/dev/null || true; mv "$_f.tmp" "$_f" ;;
esac
EOF
cat > "$C1_BIN/ip6tables" <<'EOF'
#!/bin/sh
_f="$FAKE_SYSTEMD_STATE/ip6tables-rules"; touch "$_f"
case "$1" in
  -S) echo "-P INPUT DROP"; while read -r _p; do [ -n "$_p" ] && echo "-A INPUT -p tcp -m tcp --dport $_p -j ACCEPT"; done < "$_f" ;;
  -C) grep -qx "$6" "$_f" ;;
  -D) grep -vx "$6" "$_f" > "$_f.tmp" 2>/dev/null || true; mv "$_f.tmp" "$_f" ;;
esac
EOF
chmod +x "$C1_BIN/systemctl" "$C1_BIN/ufw" "$C1_BIN/iptables" "$C1_BIN/ip6tables"
C1_OUT=$(FAKE_SYSTEMD_STATE="$WORK/systemd-state" PATH="$C1_BIN:$PATH" bash -c '
  source core/detect.sh; source core/state.sh; source core/rules.sh; source core/exec.sh
  export VPSDAZI_TEST_MODE=1 VPSDAZI_SYSROOT="'"$WORK"'/sysroot-c1" VPSDAZI_STATE_DIR="'"$WORK"'/state-c1"
  mkdir -p "$VPSDAZI_SYSROOT/root" "$VPSDAZI_STATE_DIR" "$FAKE_SYSTEMD_STATE"
  _exec_hist() { :; }
  _exec_safety_boot_maybe_remove() { return 0; }
  # 取消安全网时 systemctl stop 失败：状态保留，不假装已取消
  state_file="$VPSDAZI_STATE_DIR/ssh-restore-port.state"
  printf "unit=vpsdazi-test-c1\ndeadline_epoch=%s\nrestore_cmd=true\n" "$(( $(date +%s) + 600 ))" > "$state_file"
  printf "active\n" > "$FAKE_SYSTEMD_STATE/vpsdazi-test-c1.timer"
  touch "$FAKE_SYSTEMD_STATE/fail-stop"
  _exec_safety_cancel_state "$state_file" >/dev/null 2>&1
  echo "cancel_stop_fail_rc=$? state=$([ -f "$state_file" ] && echo kept || echo gone)"
  rm -f "$FAKE_SYSTEMD_STATE/fail-stop"
  _exec_safety_cancel_state "$state_file" >/dev/null 2>&1
  echo "cancel_ok_rc=$? state=$([ -f "$state_file" ] && echo kept || echo gone)"
  # UFW 按编号删失败：规则残留如实报失败
  printf "27182/tcp ALLOW IN Anywhere\n27182/tcp (v6) ALLOW IN Anywhere (v6)\n" > "$FAKE_SYSTEMD_STATE/ufw-rules"
  touch "$FAKE_SYSTEMD_STATE/fail-ufw-delete"
  _exec_ufw_delete_allow_rules 27182 >/dev/null 2>&1
  echo "ufw_delete_fail_rc=$? rules=$(grep -c 27182 "$FAKE_SYSTEMD_STATE/ufw-rules")"
  rm -f "$FAKE_SYSTEMD_STATE/fail-ufw-delete"
  _exec_ufw_delete_allow_rules 27182 >/dev/null 2>&1
  echo "ufw_delete_ok_rc=$? rules=$(grep -c 27182 "$FAKE_SYSTEMD_STATE/ufw-rules" || true)"
  # iptables 回滚删新增失败：报失败；v6 原有不被误删
  printf "27182\n" > "$FAKE_SYSTEMD_STATE/iptables-rules"
  printf "27182\n" > "$FAKE_SYSTEMD_STATE/ip6tables-rules"
  _EXEC_SSH_IPT_V4_PRE=no; _EXEC_SSH_IPT_V4_ADDED=yes; _EXEC_SSH_IPT_V6_PRE=yes; _EXEC_SSH_IPT_V6_ADDED=""
  touch "$FAKE_SYSTEMD_STATE/fail-iptables-delete"
  _exec_iptables_rollback_new_port 27182 >/dev/null 2>&1
  echo "ipt_rollback_fail_rc=$? v6_pre=$(grep -cx 27182 "$FAKE_SYSTEMD_STATE/ip6tables-rules")"
  rm -f "$FAKE_SYSTEMD_STATE/fail-iptables-delete"
  _exec_iptables_rollback_new_port 27182 >/dev/null 2>&1
  echo "ipt_rollback_ok_rc=$? v4=$(grep -cx 27182 "$FAKE_SYSTEMD_STATE/iptables-rules" || true) v6_pre=$(grep -cx 27182 "$FAKE_SYSTEMD_STATE/ip6tables-rules")"
  # .ssh 软链接：写 authorized_keys 路径核查拒绝
  mkdir -p "'"$WORK"'/elsewhere-c1"
  _tu_home=$(_exec_target_home)
  mkdir -p "$VPSDAZI_SYSROOT$_tu_home"
  ln -s "'"$WORK"'/elsewhere-c1" "$VPSDAZI_SYSROOT$_tu_home/.ssh"
  _exec_ak_write_path_safe >/dev/null 2>&1
  echo "ak_symlink_rc=$?"
')
assert_contains "C1 取消安全网 stop 失败状态保留" "$C1_OUT" "cancel_stop_fail_rc=1 state=kept"
assert_contains "C1 取消安全网成功删状态" "$C1_OUT" "cancel_ok_rc=0 state=gone"
assert_contains "C1 UFW 删规则失败如实报" "$C1_OUT" "ufw_delete_fail_rc=1 rules=2"
assert_contains "C1 UFW 删规则成功双栈净" "$C1_OUT" "ufw_delete_ok_rc=0 rules=0"
assert_contains "C1 iptables 回滚失败报失败且 v6 原有保留" "$C1_OUT" "ipt_rollback_fail_rc=1 v6_pre=1"
assert_contains "C1 iptables 回滚成功只删新增" "$C1_OUT" "ipt_rollback_ok_rc=0 v4=0 v6_pre=1"
case "$C1_OUT" in *"ak_symlink_rc=0"*) bad "C1 .ssh 软链接拒绝写 AK" ;; *) ok "C1 .ssh 软链接拒绝写 AK" ;; esac

echo "test-fault：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
