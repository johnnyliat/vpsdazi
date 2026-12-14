#!/usr/bin/env bash
# 兼容矩阵（fixture 层）：Debian 12/13、Ubuntu 22.04/24.04、
# ssh.socket、Docker 共存、NAT、纯 IPv6。
# 分工如实标注，不冒充：
# - 发行版四容器（debian:12/13、ubuntu:22.04/24.04）由
#   .github/workflows/integration.yml 在容器里跑 tests/run.sh 全量，
#   本文件在每个容器里也会跑，验的是 fixture 逻辑在该发行版工具链下
#   行为一致；
# - 真机项逐项标注（本文件一律 NOT TESTED，不冒充）：
#   * Debian 12/13、Ubuntu 22.04/24.04 真机一条龙全流程；
#   * ssh.socket 真实 socket 激活下改端口/关密码/双监听验证；
#   * Docker daemon 共存时 UFW 启用与发布端口真实暴露面；
#   * NAT 机器商家端口转发与内部端口联动；
#   * 纯 IPv6 机器下载/更新/证书申请真实出网。
#   以上必须真机验（docs/TEST_MATRIX.md 真机列），容器/fixture
#   只能验检测字段到方案/状态的逻辑。
set -u
unset BASH_ENV ENV
TEST_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=$(cd "$TEST_DIR/.." && pwd)
cd "$REPO_DIR" || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
assert_contains() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1（缺少：$3）" ;; esac; }
assert_not_contains() { case "$2" in *"$3"*) bad "$1（不应出现：$3）" ;; *) ok "$1" ;; esac; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export VPSDAZI_TEST_MODE=1 NO_COLOR=1 COLUMNS=80

# 以 debian13-new 为基线生成变体 fixture（只改指定键文件）
make_fixture() {
  # $1 名字，其余 key=value
  local name="$1"; shift
  local dir="$WORK/fixture-$name"
  cp -a "$REPO_DIR/tests/fixtures/debian13-new" "$dir"
  local kv
  for kv in "$@"; do
    printf '%s\n' "${kv#*=}" > "$dir/${kv%%=*}"
  done
  printf '%s\n' "$dir"
}
run_bin() {
  # $1 fixture 目录，其余参数传给 bin
  local fixture="$1"; shift
  VPSDAZI_FIXTURE_DIR="$fixture" VPSDAZI_STATE_DIR="$WORK/state" \
    bash ./bin/vpsdazi "$@" </dev/null 2>&1
}

# ---- 发行版矩阵：status 认对系统，方案表正常渲染 ----
for spec in "debian|12|Debian GNU/Linux 12" "debian|13|Debian GNU/Linux 13" \
            "ubuntu|22.04|Ubuntu 22.04 LTS" "ubuntu|24.04|Ubuntu 24.04 LTS"; do
  os_id="${spec%%|*}"; rest="${spec#*|}"; os_ver="${rest%%|*}"; pretty="${rest#*|}"
  fx=$(make_fixture "$os_id-$os_ver" "os_id=$os_id" "os_version=$os_ver" "os_pretty=$pretty")
  out=$(run_bin "$fx" status)
  assert_contains "$pretty status 系统识别" "$out" "$pretty"
  assert_contains "$pretty status 版本字段" "$out" "$os_id $os_ver"
  out=$(run_bin "$fx" check --plan)
  assert_contains "$pretty 方案表渲染" "$out" "VPS新开机一条龙优化 · 本机方案"
  assert_contains "$pretty 方案表系统行" "$out" "$pretty"
  assert_not_contains "$pretty 方案表无 unknown 泄漏" "$out" "unknown"
done

# ---- ssh.socket：状态如实显示套接字激活，方案不猜端口 ----
fx=$(make_fixture ssh-socket "ssh_socket=yes")
out=$(run_bin "$fx" status)
assert_contains "ssh.socket status 显示套接字激活" "$out" "套接字激活 是"
out=$(run_bin "$fx" check --plan)
assert_contains "ssh.socket 方案 SSH 端口证据" "$out" "SSH 端口证据：22"

# ---- Docker 共存：已有业务判定 + 发布端口绕 UFW 提示 ----
fx=$(make_fixture docker "has_docker=yes" "docker_published=0.0.0.0:8080" \
  "protect_reasons=has-docker,docker-published" "firewall=ufw-inactive" "fw_rules=0")
out=$(run_bin "$fx" check --plan)
assert_contains "Docker 共存判定已有业务" "$out" "已有业务"
assert_contains "Docker 发布端口绕 UFW 提示" "$out" "Docker 已发布端口可能绕过 UFW"
out=$(run_bin "$fx" status)
assert_contains "Docker status 发布端口" "$out" "Docker 发布端口：0.0.0.0:8080"

# ---- NAT：方案第 8 步明说转发同步，不乱改内部端口 ----
fx=$(make_fixture nat "nat_state=present")
out=$(run_bin "$fx" check --plan)
assert_contains "NAT 方案提示商家面板同步" "$out" "有 NAT 转发，改端口要同步商家面板"

# ---- 纯 IPv6：全局地址与默认路由分开如实显示，诊断可达 ----
fx=$(make_fixture ipv6-only "ipv6=yes" "ipv6_global=yes" "ipv6_route=yes" "dns=2606:4700:4700::1111")
out=$(run_bin "$fx" status)
assert_contains "纯IPv6 status 全局地址" "$out" "IPv6：全局地址 是，默认路由 是"
out=$(run_bin "$fx" diagnose ipv6)
assert_contains "纯IPv6 诊断四段" "$out" "要不要管"
# 无 IPv6 路由时不冒充能出网
fx=$(make_fixture ipv6-noroute "ipv6=yes" "ipv6_global=yes" "ipv6_route=no")
out=$(run_bin "$fx" status)
assert_contains "IPv6 无路由如实显示" "$out" "IPv6：全局地址 是，默认路由 否"

echo "真机项 NOT TESTED：四发行版真机一条龙、ssh.socket 真实改端口、Docker daemon 共存暴露面、NAT 转发联动、纯 IPv6 真实出网（见文件头）"
echo "test-compat：通过 $PASS，失败 $FAIL（fixture 逻辑层）"
[ "$FAIL" -eq 0 ]
