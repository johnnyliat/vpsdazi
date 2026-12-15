#!/usr/bin/env bash
# Offline regression tests for concrete V6 changes. No system mutation.
set -eu
cd "$(dirname "$0")/.."
source core/ui.sh
source core/exec.sh
export NO_COLOR=1 COLUMNS=40
cmd='scp -P 21405 user@203.0.113.10:/home/user/vpsdazi-key-123456/id_ed25519 /tmp/my-key'
[[ $(ui_command_box "$cmd" | grep -Fxc "$cmd") = 1 ]] || { echo 'FAIL: command physical line'; exit 1; }
[[ $(_exec_step_order) = '2 4 1 3 5 6 8 7 9' ]] || exit 1
[[ $(_exec_step_number 8) = 7 ]] || exit 1
[[ $(_exec_step_number 7) = 8 ]] || exit 1
_exec_ssh_peers() { printf '%s\n' '203.0.113.9:54322'; }
_EXEC_SSH_PEERS_BEFORE='203.0.113.9:54321'
_EXEC_SSH_SNAPSHOT_EPOCH=1700000000
journalctl() { printf '%s\n' "$LOG"; }
LOG='Accepted publickey for root from 203.0.113.9 port 54321 ssh2: ED25519 SHA256:old'
[[ $(_exec_ssh_second_conn_evidence 22 publickey root) != yes ]] || exit 1
LOG='Accepted publickey for root from 203.0.113.9 port 54322 ssh2: ED25519 SHA256:new'
_EXEC_KEY_EXPECT_FP='SHA256:other'
[[ $(_exec_ssh_second_conn_evidence 22 publickey root) != yes ]] || exit 1
_EXEC_KEY_EXPECT_FP='SHA256:new'
[[ $(_exec_ssh_second_conn_evidence 22 publickey root) = yes ]] || exit 1
LOG='Accepted password for root from 203.0.113.9 port 54322 ssh2'
[[ $(_exec_ssh_second_conn_evidence 22 publickey root) != yes ]] || exit 1
# Fail2ban 自定义 ignorecommand 判定按段：stock jail.conf 的
# [apache-fakegooglebot] 自带 ignorecommand（Debian 13 真机实证）不算
# 用户自定义，[DEFAULT]/[sshd] 段的才算。
_f2b_tmp=$(mktemp -d)
cat > "$_f2b_tmp/jail.conf" <<'EOF'
[DEFAULT]
# ignorecommand = /path/to/command <ip>
ignorecommand =
[sshd]
port = ssh
[apache-fakegooglebot]
ignorecommand = %(fail2ban_confpath)s/filter.d/ignorecommands/apache-fakegooglebot <ip>
EOF
if _exec_f2b_custom_ignorecommand "$_f2b_tmp/jail.conf"; then
  echo 'FAIL: stock apache ignorecommand misjudged as custom'; exit 1
fi
printf '[sshd]\nignorecommand = /usr/local/bin/my-ignore <ip>\n' > "$_f2b_tmp/sshd.local"
_exec_f2b_custom_ignorecommand "$_f2b_tmp/sshd.local" || { echo 'FAIL: sshd custom ignorecommand missed'; exit 1; }
printf '[DEFAULT]\nignorecommand = /usr/local/bin/my-ignore <ip>\n[sshd]\nport = ssh\n' > "$_f2b_tmp/default.local"
_exec_f2b_custom_ignorecommand "$_f2b_tmp/default.local" || { echo 'FAIL: DEFAULT custom ignorecommand missed'; exit 1; }
printf '[sshd]\nignorecommand =\n' > "$_f2b_tmp/empty.local"
if _exec_f2b_custom_ignorecommand "$_f2b_tmp/empty.local"; then
  echo 'FAIL: empty ignorecommand misjudged as custom'; exit 1
fi
rm -rf "$_f2b_tmp"
echo 'V6 regressions: PASS'
