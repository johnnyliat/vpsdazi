#!/usr/bin/env bash
# shellcheck disable=SC2016 # chk 断言以单引号表达式传给 eval
# 6.1.0 回归：四选一防火墙/自定义校验、密钥唯一命名、文案术语、
# 重复运行变量重置、颜色语义。离线，不改系统。
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
# shellcheck disable=SC2016 # chk 的第二参数是待 eval 的断言表达式
chk() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# 自定义端口校验：合法/去重/协议/非法/越界
source core/ui.sh
source core/exec.sh
chk "custom 合法去重" '[ "$(_exec_ufw_parse_custom "8080,53/udp,8080,8443/tcp")" = "8080/tcp,53/udp,8443/tcp" ]'
chk "custom 中文逗号与空格" '[ "$(_exec_ufw_parse_custom "8080， 53/udp")" = "8080/tcp,53/udp" ]'
chk "custom 前导零规范" '[ "$(_exec_ufw_parse_custom "08080")" = "8080/tcp" ]'
for v in "" "0" "65536" "abc" "80/sctp" "-1" "80/udp/extra" ",,"; do
  if _exec_ufw_parse_custom "$v" >/dev/null 2>&1; then bad "custom 非法应拒绝: $v"; else ok "custom 非法拒绝: ${v:-空}"; fi
done

# 术语清理：用户文案不再出现旧术语
for w in "时区对上" "安全锁" "周期更新已开启" "SSH 端口证据" "恭喜" "默认开启最佳调优" "保留现有全部端口" "已开全部"; do
  if grep -v '^[[:space:]]*#' core/exec.sh | grep -q "$w"; then bad "术语残留: $w"; else ok "术语已清: $w"; fi
done
chk "exec 无固定 id_ed25519" '! grep -q "id_ed25519" core/exec.sh'
chk "exec 无第二终端用户文案" '! grep -v "^[[:space:]]*#" core/exec.sh | grep -q "第二终端"'
chk "四选一文案" 'grep -q "放行 SSH \$ports + 自定义端口" core/exec.sh'
chk "已有业务无回车默认" 'grep -q "已有业务不设回车默认" core/exec.sh'
chk "关密码后只验一次" 'grep -q "关后只验一次新连接" core/exec.sh'
chk "自动关旧22" 'grep -q "自动关闭旧端口" core/exec.sh'
chk "第三方图形客户端选项" 'grep -q "第三方图形客户端" core/exec.sh'
chk "不解释SFTP" '! grep -qi "sftp 是" core/exec.sh'
chk "指纹一行标签" 'grep -q "服务器身份指纹" core/exec.sh'
chk "重复运行重置 NEXT" 'grep -q "_EXEC_NEXT_SSH_NEW=\"\"; _EXEC_NEXT_SSH_PORTS" core/exec.sh'
chk "版本 7.0.1 bin" 'grep -q "VPSDAZI_VERSION=\"7.0.1\"" bin/vpsdazi'
chk "版本 7.0.1 install" 'grep -q "VPSDAZI_RELEASE_VERSION=\"7.0.1\"" install.sh'

# 颜色：NO_COLOR 无转义；主菜单标题白粗（256 色含 1;37 或 truecolor 白）
out=$(NO_COLOR=1 ui_home_menu_items 2>/dev/null || true)
chk "NO_COLOR 菜单无转义" '! printf "%s" "$out" | grep -q "$(printf "\033")"'
out=$(TERM=xterm-256color bash -c 'source core/ui.sh; ui_color_ok() { return 0; }; ui_home_menu_items' 2>/dev/null || true)
chk "主菜单含颜色转义" 'printf "%s" "$out" | grep -q "$(printf "\033")"'
chk "commands 无硬编码 truecolor 红" '! grep -q "38;2;255;0;0" core/commands.sh'

# history 入口不经首页：进菜单必须先 detect_collect，否则选 7 取消
# 安全网时 D_SSH_PORTS 为空、永远报「SSH 入口无法确认」（真机实测）
chk "history 菜单先检测" 'awk "/^ui_history_menu\(\)/,/^}/" core/ui.sh | grep -q detect_collect'
# fail2ban ignoreip 表头英文行不得漏进白名单（真机实测交接单）
chk "f2b ignoreip 去表头" 'grep -q "grep -v .\^These IP addresses" core/exec.sh'
# 过期临时保护清理 restart 后探活须重试（真机竞态：清理成功却报未验证）
chk "f2b 清理探活重试" 'grep -q "_clean_try" core/exec.sh'
# jail 端口同步 restart 后 socket 未就绪须轮询（Ubuntu 真机：首查必失败误报未确认）
chk "f2b jail同步轮询生效" 'awk "/^_exec_f2b_sync_jail_ports\\(\\)/,/^}/" core/exec.sh | grep -q "while \[ \"\$_try\" -lt 15 \]"'
# env -i 的 TERM 须在拼参数前规范化，dumb 会让 whiptail 静默失败（真机实证）
chk "密钥步重新配置不短路" 'awk "/^step_ssh_key_optional\\(\\)/,/^step_tcpfit/" core/exec.sh | grep -q "_EXEC_FORCE_RECONFIG.*!= \"yes\""'
chk "哪吒文案说清需已有面板" 'grep -q "探针本身不含面板，须已有自己的哪吒面板" core/toolbox.sh'
chk "哪吒菜单说清需已有面板留探针" 'grep -q "没有面板先留着探针、不删除" core/toolbox.sh'
chk "交接单unknown先重检" 'awk "/^_exec_handover_emit/,/^}/" core/exec.sh | grep -q detect_collect'
chk "tool TERM拼env前规范化" 'awk "/^tool_run_external\\(\\)/,/^}/" core/toolbox.sh | grep -q "TERM 规范化须在拼"'

# --- 发布前修复回归（受限公钥计数 / recent 写入 / 折行吞空格 / 文案口径）---
_ak_tmp=$(mktemp)
printf '%s\n' \
  'command="echo hi",no-pty ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl lightsail' \
  'restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl restricted' \
  'no-pty ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl nopty' \
  > "$_ak_tmp"
chk "仅受限公钥可用计数为0" '[ "$(_exec_ak_file_count_usable "$_ak_tmp" 2>/dev/null)" = "0" ]'
chk "仅受限公钥不算有可用钥" '! _exec_ak_file_has_key "$_ak_tmp"'
printf '%s\n' 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl ok # command= in comment' >> "$_ak_tmp"
chk "受限行不计入可用计数" '[ "$(_exec_ak_file_count_usable "$_ak_tmp" 2>/dev/null)" = "1" ]'
chk "注释command不误杀可用钥" '_exec_ak_file_has_key "$_ak_tmp"'
rm -f "$_ak_tmp"
chk "计数不再grep行首钥" '! grep -q "grep -cE .^(ssh-" core/exec.sh'
# recent：state_record_recent 真写入、去重、最近在前
source core/state.sh
_rec_dir=$(mktemp -d)
if ( export VPSDAZI_TEST_MODE=1 VPSDAZI_STATE_DIR="$_rec_dir"
  state_record_recent htop >/dev/null 2>&1
  state_record_recent tcpquality >/dev/null 2>&1
  state_record_recent htop >/dev/null 2>&1
  [ "$(state_recent | paste -sd, -)" = "htop,tcpquality" ] ); then
  ok "recent 写入去重最近在前"
else
  bad "recent 写入去重最近在前"
fi
rm -rf "$_rec_dir"
chk "tool_run 记录 recent" 'grep -q "state_record_recent" core/toolbox.sh'
# 折行不得吞掉英文词后空格（h 详情 UFW等 真机实证）
_wrap_out=$(COLUMNS=100 bash -c 'source core/ui.sh; ui_wrap_text "代价：必须 root 运行；改服务/防火墙/软件/时区/重启会真实影响机器，高风险操作二次确认。没装 UFW 等工具时对应功能不可用，不自动装。" 4' 2>/dev/null)
case "$_wrap_out" in *"UFW等"*) bad "折行不吞UFW后空格" ;; *"UFW 等"*) ok "折行不吞UFW后空格" ;; *) bad "折行不吞UFW后空格（未见UFW行）" ;; esac
# 文案口径
chk "计划屏规则只留一句" 'grep -q "每步回车选推荐；未符合的步可跳过" core/exec.sh'
chk "防火墙已保存规则一并生效口径" 'grep -q "已保存的规则启用后一并生效" core/exec.sh'
chk "UFW恢复不虚报已恢复原样" '! grep -q "拒绝启用 UFW（IPV6 配置已恢复原样）" core/exec.sh'
chk "tcpfit痕迹不等于已调优" '! grep -q "已由 tcpfit 调优" core/exec.sh'
chk "beginner关密码后只验一次" 'grep -q "关闭密码后只验一次新连接" docs/beginner-guide.md'
chk "TEST_MATRIX第8步防火墙" 'grep -q "第 8 步防火墙" docs/TEST_MATRIX.md'

# 6.1.4 回归
chk "Swap 不预建交回 tcpfit" '! grep -q "step_swap 2048" core/exec.sh && grep -q "搭子不预建" core/exec.sh'
chk "下载回车项标注" 'grep -q "暂不下载，保留原登录方式（回车选它）" core/exec.sh'
chk "已有公钥前置门" 'grep -q "_exec_existing_key_gate" core/exec.sh'
chk "iperf3 报平安" 'grep -q "5201 未监听、不常驻" core/toolbox.sh'
chk "统计跳过单列" 'grep -q "n_skip" core/exec.sh'
chk "自建规则不算业务" 'grep -q "D_FW_RULE_DETAIL" core/detect.sh'
chk "notice 亮黄语义" 'grep -q "notice) case" core/ui.sh'
chk "首页提示含U" 'grep -q "0-%s/U" core/ui.sh'
chk "B一#10 ui_home_recommendation死代码已删" '! grep -rq "ui_home_recommendation" core/ bin/' 

echo "test-v61-regression：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
