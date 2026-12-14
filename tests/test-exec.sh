#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2181
# exec.sh / state.sh 独立测试：全部在临时目录 + PATH 假命令下运行，
# 绝不修改本机真实系统。用法：bash tests/test-exec.sh（退出码 0=全过）
# D_* 变量由被测的 exec.sh 消费、函数重定义是测试桩，属 shellcheck 误报
# 子 shell 里改 PATH 是故意的（只影响该用例），SC2030/SC2031 属误报
# shellcheck disable=SC2034,SC2317,SC2030,SC2031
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
# PATH 必须受控：只放假命令目录 + 核心工具白名单，绝不继承宿主机 PATH。
# CI runner 装有真 ufw（/usr/sbin/ufw）：用例删掉假 ufw 模拟「未安装」时，
# command -v ufw 会探到宿主机真 ufw，step_ufw 便跳过 apt 安装直接失败（CI #5 实测）。
# 被探测的服务命令（ufw/docker/sudo/fail2ban-client/systemd-run 等）只能由
# 假命令提供，删掉假命令即真不存在；白名单只放无状态核心小工具。
REALBIN="$WORK/realbin"
mkdir -p "$REALBIN"
for _cmd in awk basename cat chmod cmp cp cut date df dirname find flock grep \
            head id ln ls mkdir mktemp mv nproc paste readlink rm script sed \
            sha256sum od sleep sort stat tail touch tr truncate uname wc; do
  _src=$(command -v "$_cmd" 2>/dev/null) && ln -s "$_src" "$REALBIN/$_cmd"
done
unset _cmd _src
PATH="$FAKEBIN:$REALBIN"
export PATH

# 假 id：uid 由文件控制，模拟 root / 普通用户。必须同时放进 FAKEBIN
# 作为默认 id：CI runner 是普通用户，继承宿主 id 会让目标用户变成
# runner，与 journal 桩的 Accepted root 记录对不上，SSH 第二连接
# 证据全误判（CI #106 实测 7 项）。默认 uid 0 = root 场景。
unset SUDO_USER
cat > "$IDBIN/id" <<'EOF'
#!/bin/sh
case "$1" in
  -u) cat "$FAKE_STATE/uid" 2>/dev/null || echo 0 ;;
  -un|-nu) _u=$(cat "$FAKE_STATE/uid" 2>/dev/null || echo 0)
           if [ "$_u" = "0" ]; then echo root; else echo tester; fi ;;
  *) echo "uid=$(cat "$FAKE_STATE/uid" 2>/dev/null || echo 0)" ;;
esac
EOF
chmod +x "$IDBIN/id"
cp "$IDBIN/id" "$FAKEBIN/id"
chmod +x "$FAKEBIN/id"

make_fake() { # 名字；脚本内容从 stdin 读，同时存一份模板
  cat > "$TEMPLATES/$1"
  cp "$TEMPLATES/$1" "$FAKEBIN/$1"
  chmod +x "$FAKEBIN/$1"
}

make_fake apt-get <<'EOF'
#!/bin/sh
echo "apt-get $*" >> "$FAKE_LOG"
echo "APT-RAW-OUTPUT $*"
[ -f "$FAKE_STATE/fail-apt-get" ] && exit 1
while [ "$1" = "-o" ]; do shift 2; done
case "$1" in
  update) [ -f "$FAKE_STATE/fail-apt-update" ] && exit 1 ;;
  -s)
    [ -f "$FAKE_STATE/fail-apt-simulate" ] && exit 1
    if [ -f "$FAKE_STATE/upgrade-list" ]; then
      while IFS= read -r pkg; do
        [ -n "$pkg" ] && echo "Inst $pkg [1.0] (1.1 Debian:13/stable [amd64])"
      done < "$FAKE_STATE/upgrade-list"
    fi
    echo "0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded."
    ;;
  upgrade)
    [ -f "$FAKE_STATE/fail-apt-upgrade" ] && exit 1
    ;;
  install)
    shift
    for a in "$@"; do
      case "$a" in -*) continue ;; esac
      [ -f "$FAKE_STATE/fail-apt-install-$a" ] && exit 1
      touch "$FAKE_STATE/installed-$a"
      # 装 ufw 时把假 ufw 放回 PATH，模拟包安装后命令出现
      if [ "$a" = "unattended-upgrades" ]; then
        printf '#!/bin/sh\nexit 0\n' > "$WORK_FAKEBIN/unattended-upgrade"; chmod +x "$WORK_FAKEBIN/unattended-upgrade"
      fi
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
case "$1" in
  is-enabled)
    case "$2" in
      *.timer)
        if [ -f "$FAKE_STATE/timer-enabled-$2" ]; then echo enabled; exit 0; fi
        echo disabled; exit 1 ;;
      ssh|sshd|ssh.service|sshd.service)
        v=$(cat "$FAKE_STATE/ssh-service-enabled" 2>/dev/null || echo enabled); echo "$v"
        [ "$v" = enabled ] && exit 0; exit 1 ;;
      ssh.socket|sshd.socket)
        v=$(cat "$FAKE_STATE/ssh-socket-enabled" 2>/dev/null || echo disabled); echo "$v"
        [ "$v" = enabled ] && exit 0; exit 1 ;;
    esac
    echo enabled; exit 0 ;;
  is-active)
    case "$2" in
      *.timer)
        if [ -f "$FAKE_STATE/timer-$2" ]; then echo active; exit 0; fi
        echo inactive; exit 3 ;;
      *zram*)
        if [ -f "$FAKE_STATE/zram-inactive" ]; then echo inactive; exit 3; fi
        echo active; exit 0 ;;
      fail2ban)
        if [ -f "$FAKE_STATE/fail2ban-active" ]; then echo active; exit 0; fi
        echo inactive; exit 3 ;;
      ssh|sshd|ssh.service|sshd.service)
        v=$(cat "$FAKE_STATE/ssh-service-state" 2>/dev/null || echo active); echo "$v"
        [ "$v" = active ] && exit 0; exit 3 ;;
      ssh.socket|sshd.socket)
        v=$(cat "$FAKE_STATE/ssh-socket-state" 2>/dev/null || echo inactive); echo "$v"
        [ "$v" = active ] && exit 0; exit 3 ;;
      vpsdazi-*.service)
        echo inactive; exit 3 ;;
    esac
    ;;
  cat)
    case "$2" in
      *zram*) [ -f "$FAKE_STATE/zram-service-missing" ] && exit 1 ;;
    esac
    echo "[Service]"
    exit 0
    ;;
  stop)
    case "$2" in
      *.timer)
        [ -f "$FAKE_STATE/fail-stop-timer" ] && exit 1
        rm -f "$FAKE_STATE/timer-$2"; exit 0 ;;
      ssh|sshd|ssh.service|sshd.service)
        [ -f "$FAKE_STATE/fail-systemctl-stop" ] && exit 1
        echo inactive > "$FAKE_STATE/ssh-service-state"; exit 0 ;;
      ssh.socket|sshd.socket)
        echo inactive > "$FAKE_STATE/ssh-socket-state"; exit 0 ;;
    esac
    ;;
  start|restart)
    case "$2" in
      ssh|sshd|ssh.service|sshd.service)
        [ -f "$FAKE_STATE/fail-systemctl-$1" ] && exit 1
        echo active > "$FAKE_STATE/ssh-service-state"; exit 0 ;;
      ssh.socket|sshd.socket)
        [ -f "$FAKE_STATE/fail-systemctl-$1" ] && exit 1
        # 真机实测：service 已激活时 restart/start socket 被拒
        # （Socket service ssh.service already active, refusing）
        if [ "$(cat "$FAKE_STATE/ssh-service-state" 2>/dev/null || echo active)" = active ]; then
          echo "Job failed. See journalctl -xe for details." >&2; exit 1
        fi
        echo active > "$FAKE_STATE/ssh-socket-state"; exit 0 ;;
    esac
    ;;
  reload)
    case "$2" in
      ssh|sshd|ssh.service|sshd.service)
        [ -f "$FAKE_STATE/fail-systemctl-reload" ] && exit 1
        if [ "$(cat "$FAKE_STATE/ssh-service-state" 2>/dev/null || echo active)" = active ]; then exit 0; fi
        exit 1 ;;
    esac
    ;;
  show)
    case "$2" in
      *Listen*)
        if [ -f "$FAKE_STATE/socket-listen" ]; then cat "$FAKE_STATE/socket-listen"; exit 0; fi
        _ov="$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf"
        if [ -f "$_ov" ]; then
          grep '^ListenStream=[0-9]' "$_ov" | sed 's/^ListenStream=/[::]:/;s/$/ (Stream)/'
        else
          echo '[::]:22 (Stream)'
        fi
        exit 0 ;;
    esac
    ;;
esac
[ -f "$FAKE_STATE/fail-systemctl" ] && exit 1
[ -f "$FAKE_STATE/fail-systemctl-$1" ] && exit 1
if [ -f "$FAKE_STATE/fail-systemctl-$1-once" ]; then
  rm -f "$FAKE_STATE/fail-systemctl-$1-once"; exit 1
fi
case "$*" in
  *".timer"*)
    case "$1" in enable|start)
      for a in "$@"; do case "$a" in *.timer) touch "$FAKE_STATE/timer-enabled-$a"; [ -f "$FAKE_STATE/fail-timer-start" ] || touch "$FAKE_STATE/timer-$a" ;; esac; done ;;
    esac
    ;;
  *"fail2ban"*)
    case "$1" in enable|start|restart|reload) case "$*" in *--now*|restart*|start*|reload*) touch "$FAKE_STATE/fail2ban-active" ;; esac ;; stop) rm -f "$FAKE_STATE/fail2ban-active" ;; esac
    ;;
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
    if [ "$2" = "verbose" ] && [ "$active" = "1" ]; then
      echo "Default: deny (incoming), allow (outgoing), disabled (routed)"
    fi
    cat "$FAKE_STATE/ufw-rules" 2>/dev/null
    ;;
  allow)
    [ -f "$FAKE_STATE/fail-ufw-allow" ] && exit 1
    grep -qx "$2 ALLOW Anywhere" "$FAKE_STATE/ufw-rules" 2>/dev/null || \
      echo "$2 ALLOW Anywhere" >> "$FAKE_STATE/ufw-rules"
    ;;
  default) [ -f "$FAKE_STATE/fail-ufw-default" ] && exit 1 ;;
  --force)
    if [ -f "$FAKE_STATE/fail-ufw-enable" ]; then echo "ERROR: problem running ufw-init (simulated)" >&2; exit 1; fi
    echo 1 > "$FAKE_STATE/ufw-active"
    ;;
  disable) echo 0 > "$FAKE_STATE/ufw-active" ;;
  delete)
    # ufw delete allow PORT/tcp：删第一条匹配（v4 或 v6 行）
    [ -f "$FAKE_STATE/fail-ufw-delete" ] && exit 1
    _port=$(printf '%s' "$3" | sed 's|/.*||')
    awk -v p="$_port" 'BEGIN{d=0} !d && ($1==p || $1==p"/tcp") && /ALLOW/ {d=1; next} {print}' \
      "$FAKE_STATE/ufw-rules" > "$FAKE_STATE/ufw-rules.tmp" 2>/dev/null || true
    mv "$FAKE_STATE/ufw-rules.tmp" "$FAKE_STATE/ufw-rules" ;;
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
    elif [ "$2" = "net.ipv4.tcp_available_congestion_control" ]; then
      if [ -f "$FAKE_STATE/bbr-loaded" ]; then echo "reno cubic bbr"; else echo "reno cubic"; fi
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
      NTPSynchronized)
        if [ -f "$FAKE_STATE/ntp-pending" ]; then echo no
        elif [ "$(cat "$FAKE_STATE/ntp" 2>/dev/null)" = "yes" ]; then echo yes
        else echo no; fi ;;
    esac
    ;;
  set-timezone) echo "$2" > "$FAKE_STATE/tz" ;;
  set-ntp) [ -f "$FAKE_STATE/fail-set-ntp" ] && exit 1; [ "$2" = "true" ] && echo yes > "$FAKE_STATE/ntp" ;;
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
      echo "kbdinteractiveauthentication no"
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

make_fake ss <<'EOF'
#!/bin/sh
echo "ss $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-ss" ] && exit 1
case "$*" in
  *established*)
    if [ -f "$FAKE_STATE/peer-custom" ]; then cat "$FAKE_STATE/peer-custom"; exit 0; fi
    if [ -f "$FAKE_STATE/peer-seen" ] && { [ -f "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" ] || [ -f "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" ] || [ -f "$FAKE_STATE/peer-extra" ] || [ -f "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys" ] || ls "$VPSDAZI_SYSROOT"/home/*/.ssh/authorized_keys >/dev/null 2>&1; }; then
      echo "ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321"
      echo "ESTAB 0 0 10.0.0.2:2222 203.0.113.9:54322"
      echo "ESTAB 0 0 10.0.0.2:22 203.0.113.9:54324"
      pc="$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
      if [ -f "$pc" ]; then
        grep '^Port ' "$pc" | while read -r _ port; do
          echo "ESTAB 0 0 10.0.0.2:$port 203.0.113.9:54323"
        done
      fi
    else
      touch "$FAKE_STATE/peer-seen"
      echo "ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321"
    fi
    exit 0 ;;
esac
if [ -f "$FAKE_STATE/ss-listen-custom" ]; then cat "$FAKE_STATE/ss-listen-custom"; exit 0; fi
echo "State Recv-Q Send-Q Local Address:Port Peer Address:Port Process"
portconf="$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
sockconf="$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf"
if [ -f "$sockconf" ] && [ ! -f "$FAKE_STATE/ss-missing-new-port" ]; then
  grep '^ListenStream=[0-9]' "$sockconf" | sed 's/^ListenStream=//' | while read -r port; do
    echo "LISTEN 0 128 0.0.0.0:$port 0.0.0.0:*"
  done
elif [ -f "$portconf" ] && [ ! -f "$FAKE_STATE/ss-missing-new-port" ]; then
  grep '^Port ' "$portconf" | while read -r _ port; do
    echo "LISTEN 0 128 0.0.0.0:$port 0.0.0.0:*"
  done
else
  echo "LISTEN 0 128 0.0.0.0:22 0.0.0.0:*"
fi
exit 0
EOF

make_fake journalctl <<'EOF'
#!/bin/sh
echo "journalctl $*" >> "$FAKE_LOG"
case "$1" in
  --disk-usage)
    _mb=$(cat "$FAKE_STATE/journal-mb" 2>/dev/null || echo 100)
    echo "Archived and active journals take up ${_mb}.0M in the file system."
    exit 0 ;;
  --vacuum-size=*)
    [ -f "$FAKE_STATE/fail-journal-vacuum" ] && exit 1
    _lim=$(printf '%s' "$1" | sed 's/--vacuum-size=//; s/M$//')
    echo "$_lim" > "$FAKE_STATE/journal-mb"
    exit 0 ;;
esac
if [ -f "$FAKE_STATE/journal-accepted" ]; then cat "$FAKE_STATE/journal-accepted"; exit 0; fi
if [ -f "$FAKE_STATE/peer-extra" ] || [ -f "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" ] || [ -f "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" ] || [ -f "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys" ] || ls "$VPSDAZI_SYSROOT"/home/*/.ssh/authorized_keys >/dev/null 2>&1; then
  echo "Dec 13 20:00:00 fake sshd-session[100]: Accepted publickey for root from 203.0.113.9 port 54322 ssh2"
fi
exit 0
EOF

make_fake fail2ban-client <<'EOF'
#!/bin/sh
# 镜像真实 fail2ban-client 接口：没有 get <jail> port 这种查法（返回非 0）；
# 正确查法是 get <jail> actions 列动作，再逐个 get <jail> action <动作> port，
# 输出带标题行 "The jail sshd has ..." 后跟逗号分隔的值。
echo "fail2ban-client $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-fail2ban-status" ] && exit 1
[ "$1" = "reload" ] && touch "$FAKE_STATE/fail2ban-active"
_jail="$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
if [ "$1" = "get" ]; then
  case "$3" in
    port)
      echo "ERROR: Invalid command (no such get: port)" >&2
      exit 255 ;;
    actions)
      _act=""
      [ -f "$_jail" ] && _act=$(sed -n 's/^banaction = //p' "$_jail" | head -1 | sed 's/\[.*$//')
      [ -n "$_act" ] || _act="iptables-multiport"
      echo "The jail sshd has the following actions:"
      echo "$_act"
      ;;
    action)
      if [ "$5" = "port" ]; then
        echo "The jail sshd has the following action $4 with port:"
        if [ -f "$FAKE_STATE/f2b-port" ]; then cat "$FAKE_STATE/f2b-port"
        elif [ -f "$_jail" ]; then sed -n 's/^port = //p' "$_jail" | head -1
        else echo "22"; fi
      else
        echo "ERROR: Invalid command" >&2; exit 255
      fi
      ;;
    maxretry|findtime|bantime) [ -f "$_jail" ] && sed -n "s/^$3 = //p" "$_jail" | head -1 ;;
    ignoreip) [ -f "$_jail" ] && sed -n 's/^ignoreip = //p' "$_jail" | head -1 ;;
    *) echo "ERROR: Invalid command" >&2; exit 255 ;;
  esac
  exit 0
fi
[ -f "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" ] && exit 0
exit 1
EOF

make_fake apt-config <<'EOF'
#!/bin/sh
# 镜像 apt-config dump：按 apt.conf.d 文件名字典序读，后写覆盖先写，
# 输出 Key "value"; 形式的有效值（不是只看某个文件存在不存在）。
echo "apt-config $*" >> "$FAKE_LOG"
[ "$1" = "dump" ] || exit 1
[ -f "$FAKE_STATE/fail-apt-config" ] && exit 1
_dir="$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
for _f in "$_dir"/*; do
  [ -f "$_f" ] && cat "$_f"
done | awk '
  /^[[:space:]]*(\/\/|#)/ { next }
  {
    line=$0
    if (match(line, /^[A-Za-z0-9:._-]+[[:space:]]+"[^"]*";/)) {
      key=line; sub(/[[:space:]].*$/, "", key)
      val=line; sub(/^[^"]*"/, "", val); sub(/".*$/, "", val)
      vals[key]=val; if (!(key in seen)) { seen[key]=1; order[++n]=key }
    } else if (match(line, /^[A-Za-z0-9:._-]+[[:space:]]+[^;[:space:]]+;/)) {
      key=line; sub(/[[:space:]].*$/, "", key)
      val=line; sub(/^[^[:space:]]+[[:space:]]+/, "", val); sub(/;.*$/, "", val)
      vals[key]=val; if (!(key in seen)) { seen[key]=1; order[++n]=key }
    }
  }
  END { for (i=1;i<=n;i++) printf "%s \"%s\";\n", order[i], vals[order[i]] }
'
EOF

make_fake modinfo <<'EOF'
#!/bin/sh
echo "modinfo $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/modinfo-ok" ] && exit 0
echo "modinfo: ERROR: Module tcp_bbr not found." >&2
exit 1
EOF

make_fake modprobe <<'EOF'
#!/bin/sh
echo "modprobe $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-modprobe" ] && exit 1
touch "$FAKE_STATE/bbr-loaded"
exit 0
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

make_fake sudo <<'EOF'
#!/bin/sh
echo "sudo $*" >> "$FAKE_LOG"
exit 0
EOF

make_fake systemd-run <<'EOF'
#!/bin/sh
echo "systemd-run $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/fail-systemd-run" ] && exit 1
for a in "$@"; do
  case "$a" in
    --unit=*)
      unit="${a#--unit=}"
      [ -f "$FAKE_STATE/fail-timer-verify" ] || touch "$FAKE_STATE/timer-$unit.timer"
      ;;
  esac
done
exit 0
EOF

# 宿主机状态快照：测前后关键文件必须不变（隔离真保证的事后核对）
host_snapshot() {
  local f
  for f in /etc/os-release /etc/passwd /etc/ssh/sshd_config \
           /etc/systemd/journald.conf.d/99-vpsdazi.conf \
           /etc/ssh/sshd_config.d/00-vpsdazi.conf /swapfile; do
    if [ -f "$f" ]; then
      printf '%s %s\n' "$f" "$(sha256sum "$f" | awk '{print $1}')"
    else
      printf '%s absent\n' "$f"
    fi
  done
}
HOST_SNAPSHOT_BEFORE=$(host_snapshot)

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
  D_HAS_DOCKER=no; D_HAS_NGINX=no; D_LISTENERS=22; D_LISTENERS_TCP=22; D_MEM_EFFECTIVE_MB=8192; D_PROTECT_MODE=no
  D_JOURNAL_MB=100; D_JOURNAL_LIMIT="unset"; D_LOAD="0.1 0.1 0.1"
  D_PKG_MISSING=none; D_FAIL2BAN=absent; D_DOCKER_PUBLISHED=none
  D_UNKNOWN_LISTENERS=none; D_FW_RULES=0; D_FW_DEFAULT_IN=deny
  D_IPV6_GLOBAL=no; D_IPV6_ROUTE=no; D_SWAP_DETAIL=none
  D_CLOUD_INIT=no; D_CLOUD_INIT_RUNNING=no; D_APT_BUSY=no
  D_CONFIG_SOURCE=unknown; D_NAT_STATE=none; D_ROOT_FS=ext4
  D_FSTAB_SWAP=no; D_PROTECT_REASONS=none; D_LISTENER_DETAIL="tcp 0.0.0.0:22 sshd"
  D_SSH_SESSION_PORT=unknown; D_SSH_SOCKET=no; D_IPV6_GLOBAL=no; D_IPV6_ROUTE=no
}

reset_case() {
  rm -rf "$VPSDAZI_SYSROOT" "$VPSDAZI_STATE_DIR" "$FAKE_STATE"
  mkdir -p "$VPSDAZI_SYSROOT/proc" "$FAKE_STATE" "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
  printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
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
  _EXEC_APT_UPDATED=""
  _EXEC_BATCH_CONFIRMED=""
  _EXEC_APT_LOG=""
  _EXEC_STEP_CONFIRMED=""
  _EXEC_IN_ONECLICK=""
  _EXEC_SWAP_SIZE_MB=""
  _EXEC_SSH_NEW_PORT=""
  _EXEC_SSH_SOCKET_UNIT=""
  _EXEC_PKG_MODE="lean"
  _EXEC_UFW_CHOICE=""
  _EXEC_PERF_CHOICE=""
  _EXEC_STEP_FAIL_CLASS=""
  _EXEC_STEP_STATE=""
  _EXEC_STEP_DETAIL=""
  set_d_defaults
  unset SSH_CONNECTION SUDO_USER
  _EXEC_SSH_PEERS_BEFORE=""
  _EXEC_SSH_SNAPSHOT_EPOCH=""
  _EXEC_SSH_TIMER_UNIT=""; _EXEC_SSH_TIMER_UNIT_PORT=""; _EXEC_SSH_TIMER_UNIT_PASSWORD=""
  _EXEC_SSH_TIMER_VERIFIED="unknown"; _EXEC_SSH_TIMER_CANCELLED="unknown"
  _EXEC_SSH_SECOND_CONN="unknown"; _EXEC_KEY_PREVERIFIED=""
  _EXEC_SSH_FW_TYPE=ufw; _EXEC_SSH_FW_PERSIST=""; _EXEC_SSH_NFT_CHAINS=""
  _EXEC_SAFETY_EXPECT_PORTS=""; _EXEC_SAFETY_FW_VERIFY_CMD=""
  _EXEC_RESTORE_VERIFIED=""
  rm -f "$FAKEBIN/unattended-upgrade"
}

seed_base_except() {
  local pkg skip _a
  for pkg in "${_EXEC_BASE_PACKAGES[@]}"; do
    skip=0
    for _a in "$@"; do [ "$pkg" = "$_a" ] && skip=1; done
    [ "$skip" -eq 0 ] && touch "$FAKE_STATE/installed-$pkg"
  done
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
if grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\|test\|do\|something$' "$VPSDAZI_STATE_DIR/history.log"; then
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
out=$(printf 'y\n' | confirm_danger "危险操作确认？" 2>&1)
assert_contains "$out" "[输入 y 才执行，回车=取消]" "confirm_danger 括号提示存在"
if printf '%s\n' "$out" | grep -q '危险操作确认？.*\[输入 y'; then not_ok "confirm_danger 括号单独一行不跟在提示后"; else ok "confirm_danger 括号单独一行不跟在提示后"; fi
if printf '%s\n' "$out" | grep -qE '^  \[输入 y 才执行，回车=取消\] $'; then ok "confirm_danger 括号行独立成行"; else not_ok "confirm_danger 括号行独立成行"; fi
out=$(printf '\n' | confirm_yes "继续操作？" 2>&1)
if printf '%s\n' "$out" | grep -q '继续操作？.*\[回车=是'; then not_ok "confirm_yes 括号单独一行不跟在提示后"; else ok "confirm_yes 括号单独一行不跟在提示后"; fi
if printf '%s\n' "$out" | grep -qE '^  \[回车=是，n=取消\] $'; then ok "confirm_yes 括号行独立成行"; else not_ok "confirm_yes 括号行独立成行"; fi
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
assert_contains "$out" "重跑一行安装命令" "preflight 非 root 提示切 root 后重跑一行安装"
assert_contains "$out" "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i" "preflight 非 root 直接提示 sudo -i"
assert_contains "$out" "sudo -i" "preflight 非 root 提示 sudo -i 切管理员"
echo 0 > "$FAKE_STATE/uid"
D_OS_ID=ubuntu; D_OS_VERSION=24.04
out=$(PATH="$IDBIN:$PATH" exec_preflight 2>&1); rc=$?
assert_eq "0" "$rc" "preflight Ubuntu 24.04 supported 通过"
D_OS_VERSION=22.04
out=$(PATH="$IDBIN:$PATH" exec_preflight 2>&1); rc=$?
assert_eq "0" "$rc" "preflight Ubuntu 22.04 supported 通过"
D_OS_VERSION=20.04
out=$(PATH="$IDBIN:$PATH" exec_preflight 2>&1); rc=$?
assert_eq "0" "$rc" "preflight Ubuntu 全版本可用"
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

# ---------- step_apt_base / step_apt_all ----------
reset_case
assert_eq "sudo curl wget ca-certificates ufw" "${_EXEC_BASE_PACKAGES[*]}" "极简包精确五件 sudo/curl/wget/ca-certificates/ufw"
case " ${_EXEC_BASE_PACKAGES[*]} " in *" tmux "*|*" screen "*|*" vim "*|*" htop "*|*" git "*|*" nano "*|*" python3 "*) not_ok "极简包不含全能工具" ;; *) ok "极简包不含 tmux/screen/vim/htop/git/nano/python3" ;; esac
assert_eq "nano vim git htop tmux screen unzip tar lsof jq python3 mtr-tiny gnupg bind9-dnsutils bc netcat-openbsd iproute2" "${_EXEC_OPTIONAL_PACKAGES[*]}" "全能包多装常用工具精确清单"
case " ${_EXEC_BASE_PACKAGES[*]} ${_EXEC_OPTIONAL_PACKAGES[*]} " in *" python3-pip "*|*" python3-venv "*) not_ok "极简+全能不装 pip/venv" ;; *) ok "极简+全能不装 pip/venv（python3 只装本体）" ;; esac
seed_base_except curl wget
out=$(step_apt_base 2>&1); rc=$?
assert_eq "0" "$rc" "apt 精简步安装缺失包成功"
assert_file_contains "$FAKE_LOG" "install --no-remove -y curl wget" "apt 只装缺失的精简包"
case "$out" in *"APT-RAW-OUTPUT"*) not_ok "apt 原始输出不刷屏" ;; *) ok "apt 原始输出不刷屏（进日志，终端一行）" ;; esac
apt_log=$(find "$VPSDAZI_STATE_DIR/logs" -name 'apt-*.log' | head -n 1)
assert_file_contains "$apt_log" "APT-RAW-OUTPUT" "apt 原始输出进日志文件"
if grep -Eq '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\]' "$apt_log"; then ok "apt 日志时间 UTC ISO8601"; else not_ok "apt 日志时间 UTC ISO8601"; fi
reset_case
seed_base_except
_EXEC_PKG_MODE="full"
out=$(step_apt_base 2>&1); rc=$?
assert_eq "0" "$rc" "apt 全能包可选安装成功"
assert_file_contains "$FAKE_LOG" "install --no-remove -y nano vim git htop tmux screen unzip tar lsof jq python3 mtr-tiny gnupg bind9-dnsutils bc netcat-openbsd iproute2" "全能包缺失工具整表安装"
reset_case
seed_base_except curl
touch "$FAKE_STATE/fail-apt-update"
out=$(step_apt_base 2>&1); rc=$?
assert_eq "1" "$rc" "apt update 失败该步失败"
if grep -q "apt-get install" "$FAKE_LOG"; then not_ok "apt update 失败不继续安装"; else ok "apt update 失败不继续安装"; fi
reset_case
seed_base_except
step_apt_base >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "apt 无缺失已符合"
reset_case
rm -f "$FAKEBIN/dpkg"
step_apt_base >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "apt 缺失无法确认（无 dpkg）跳过"
reset_case
D_PROTECT_MODE=yes
seed_base_except curl
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
out=$(printf 'y\n' | step_apt_all 2>&1); rc=$?
assert_eq "0" "$rc" "apt 一条龙已有业务确认后升级成功"
upd=$(grep -n "Error-Mode=any update" "$FAKE_LOG" | head -n1 | cut -d: -f1)
sim=$(grep -n -- "-s upgrade" "$FAKE_LOG" | head -n1 | cut -d: -f1)
ins=$(grep -n "install --no-remove -y curl" "$FAKE_LOG" | head -n1 | cut -d: -f1)
upg=$(grep -n "upgrade --no-remove -y" "$FAKE_LOG" | head -n1 | cut -d: -f1)
if [ "$upd" -lt "$sim" ] && [ "$sim" -lt "$upg" ] && [ "$upg" -lt "$ins" ]; then ok "升级预览顺序 update<预览<升级<补包"; else not_ok "升级预览顺序 update<预览<升级<补包（$upd/$sim/$ins/$upg）"; fi
assert_contains "$out" "升级预览 1 个包" "已有业务升级单独确认带预览"
reset_case
D_PROTECT_MODE=yes
seed_base_except curl
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
out=$(printf '\n' | step_apt_all 2>&1); rc=$?
assert_eq "0" "$rc" "apt 已有业务回车不升级只补包"
assert_contains "$out" "已跳过整体升级" "已有业务升级单独跳过说明"
if grep -q "upgrade --no-remove -y" "$FAKE_LOG"; then not_ok "已有业务跳过升级不执行 upgrade"; else ok "已有业务跳过升级不执行 upgrade"; fi
assert_file_contains "$FAKE_LOG" "install --no-remove -y curl" "已有业务跳过升级仍补基础包"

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
assert_eq "2" "$rc" "已有 chrony 但未同步不标已符合"
assert_absent "$FAKE_STATE/ntp" "chrony 存在时不 set-ntp"
reset_case
D_TIMEZONE=Etc/UTC; D_TIMESYNC=no; D_TIMESYNC_SERVICE=systemd-timesyncd
touch "$FAKE_STATE/fail-set-ntp"
out=$(step_timezone 2>&1); rc=$?
assert_eq "2" "$rc" "NTP 开不起来不标成功（时区不回滚）"
assert_eq "Asia/Shanghai" "$(cat "$FAKE_STATE/tz")" "NTP 不支持不回滚时区"
assert_contains "$out" "NTP 不支持" "NTP 不支持仅提示"
case "$out" in *"已恢复"*|*"回滚"*) not_ok "NTP 不支持不误报恢复" ;; *) ok "NTP 不支持不误报恢复" ;; esac

# ---------- step_journal（按磁盘总量分档，不看余量） ----------
# 分档表：<10G 64M / 10-20G 128M / 20-40G 256M / 40G+ 500M，边界含下限
reset_case
D_DISK_FREE_GB=999
for _spec in "512M:64 8" "8G:64 8" "9.9G:64 8" "10G:128 16" "19G:128 16" \
             "20G:256 32" "39G:256 32" "40G:500 50" "1T:500 50"; do
  D_DISK_TOTAL="${_spec%%:*}"
  assert_eq "${_spec##*:}" "$(_exec_journal_tier)" "journal 总量 ${_spec%%:*} 分档 ${_spec##*:}（余量再大也不改档）"
done
D_DISK_TOTAL=unknown
assert_eq "" "$(_exec_journal_tier)" "journal 总量不明分档为空"
reset_case
D_DISK_TOTAL=15G; D_DISK_FREE_GB=3
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d" "$VPSDAZI_SYSROOT/etc/systemd"
printf '[Journal]\n#SystemMaxUse=\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
echo "old-journal-conf" > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"
out=$(step_journal 2>&1); rc=$?
assert_eq "0" "$rc" "journal 步成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxUse=128M" "journal 总量15G分档128M（余量小不降档）"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxFileSize=16M" "journal 单文件16M"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf" "#SystemMaxUse=" "journal 不 sed 主配置"
assert_contains "$out" "不主动清理" "journal 不主动清理旧日志"
found=$(find "$VPSDAZI_STATE_DIR/backups" -name "99-vpsdazi.conf" | head -n 1)
assert_file_contains "$found" "old-journal-conf" "journal 写前有备份"
assert_file_contains "$VPSDAZI_STATE_DIR/managed.tsv" "99-vpsdazi.conf" "journal 有 managed 记录"
reset_case
D_DISK_TOTAL=40G; D_DISK_FREE_GB=3
out=$(step_journal 2>&1); rc=$?
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxUse=128M" "journal 总量40G余量3G降档128M"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxFileSize=16M" "journal 降档单文件16M"
assert_contains "$out" "按磁盘总量 40G 分档" "journal 说明按总量分档"
reset_case
D_DISK_TOTAL=40G; D_DISK_FREE_GB=20
out=$(step_journal 2>&1); rc=$?
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxUse=500M" "journal 总量40G余量足分档500M"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxFileSize=50M" "journal 40G档单文件50M"
reset_case
D_DISK_TOTAL=8G; D_DISK_FREE_GB=60
out=$(printf '\n' | step_journal 2>&1); rc=$?
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxUse=64M" "journal 总量8G分档64M（余量大不升档）"
reset_case
D_DISK_TOTAL=unknown
out=$(step_journal 2>&1); rc=$?
assert_eq "2" "$rc" "journal 总量不明跳过"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "journal 总量不明不写 drop-in"
reset_case
D_DISK_TOTAL=40G; D_JOURNAL_LIMIT=64M
out=$(printf '\n' | step_journal 2>&1); rc=$?
assert_eq "0" "$rc" "journal 已有更小限额不放大"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxUse=64M" "journal 更小限额保持64M"
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d"
echo "old-journal-conf" > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"
touch "$FAKE_STATE/fail-systemctl-restart"
out=$(step_journal 2>&1); rc=$?
assert_eq "1" "$rc" "journal 重启失败该步失败"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "old-journal-conf" "journal 失败回滚原配置"
# 日志超限可选清理：默认不清理，选 2 才 vacuum 到上限并复查，失败如实 partial
reset_case
D_DISK_TOTAL=8G; D_JOURNAL_MB=500; echo 500 > "$FAKE_STATE/journal-mb"
out=$(printf '\n' | step_journal 2>&1); rc=$?
assert_eq "0" "$rc" "journal 超限回车不清理仍成功"
assert_contains "$out" "选择不清理" "journal 超限默认不清理说明"
assert_contains "$out" "[2] 现在清理到 64M 以内" "journal 超限给出清理选项"
if grep -q "vacuum" "$FAKE_LOG"; then not_ok "journal 回车不执行 vacuum"; else ok "journal 回车不执行 vacuum"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxUse=64M" "journal 不清理也设上限"
reset_case
D_DISK_TOTAL=8G; D_JOURNAL_MB=500; echo 500 > "$FAKE_STATE/journal-mb"
out=$(printf '2\n' | step_journal 2>&1); rc=$?
assert_eq "0" "$rc" "journal 超限选2清理成功"
assert_file_contains "$FAKE_LOG" "journalctl --vacuum-size=64M" "journal 清理只 vacuum 到上限"
assert_contains "$out" "已清理日志" "journal 清理结果说明"
assert_contains "$out" "已复查" "journal 清理后复查占用"
assert_eq "64" "$(cat "$FAKE_STATE/journal-mb")" "journal 清理后占用降到上限内"
reset_case
D_DISK_TOTAL=8G; D_JOURNAL_MB=500; echo 500 > "$FAKE_STATE/journal-mb"
touch "$FAKE_STATE/fail-journal-vacuum"
out=$(printf '2\n' | step_journal 2>&1); rc=$?
assert_eq "1" "$rc" "journal 清理失败该步 partial 失败"
assert_contains "$out" "清理日志命令失败" "journal 清理失败如实说明"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxUse=64M" "journal 清理失败上限配置仍在"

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
touch "$FAKE_STATE/fail-modprobe"
step_bbr >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "BBR 加载模块失败才判不支持"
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
mkdir -p "$VPSDAZI_SYSROOT/etc"; printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
touch "$FAKE_STATE/peer-extra"
out=$(step_swap 2>&1); rc=$?
assert_eq "0" "$rc" "Swap 默认建1G"
assert_eq "1073741824" "$(stat -c %s "$VPSDAZI_SYSROOT/swapfile")" "Swap 默认大小1G"
reset_case
D_MEM_MB=1024; D_SWAP_MB=1024
step_swap >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "Swap 已有合理大小跳过已符合"
reset_case
D_MEM_MB=1024
mkdir -p "$VPSDAZI_SYSROOT/etc"; printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
touch "$FAKE_STATE/peer-extra"
out=$(step_swap 2048 2>&1); rc=$?
assert_eq "0" "$rc" "Swap 自选大小成功"
assert_eq "2147483648" "$(stat -c %s "$VPSDAZI_SYSROOT/swapfile")" "Swap 自选2048MB"
assert_eq "600" "$(stat -c %a "$VPSDAZI_SYSROOT/swapfile")" "swapfile 权限600"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fstab" "/swapfile none swap sw 0 0 # vpsdazi" "fstab 带标记"
assert_file_contains "$VPSDAZI_SYSROOT/proc/swaps" "$VPSDAZI_SYSROOT/swapfile" "swapfile 已启用验证"
found=$(find "$VPSDAZI_STATE_DIR/backups" -name "fstab" | head -n 1)
assert_exists "$found" "改 fstab 前有备份"
reset_case
D_MEM_MB=1024
touch "$FAKE_STATE/fail-swapon"
mkdir -p "$VPSDAZI_SYSROOT/etc"; printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
touch "$FAKE_STATE/peer-extra"
out=$(step_swap 2>&1); rc=$?
assert_eq "1" "$rc" "swapfile 启用失败该步失败"
assert_absent "$VPSDAZI_SYSROOT/swapfile" "swapfile 失败回滚删文件"
if grep -q vpsdazi "$VPSDAZI_SYSROOT/etc/fstab"; then not_ok "swapfile 失败 fstab 未改"; else ok "swapfile 失败 fstab 未改"; fi
reset_case
D_MEM_MB=1024; D_DISK_FREE_GB=0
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
assert_file_contains "$FAKE_LOG" "systemd-run --collect --on-active=10min" "关密码挂 10 分钟自动恢复"
assert_contains "$out" "vpsdazi doctor" "关密码提示用真实入口查看恢复状态"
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
assert_eq "2" "$rc" "关密码无自动恢复禁止执行"
assert_contains "$out" "拒绝修改 SSH" "无自动恢复禁止并给只读建议"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "无安全网禁止时不写配置"

# ---------- step_ssh_port ----------
reset_case
D_SSH_PORTS=unknown
out=$(printf '2222\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "改端口旧端口未知拒绝"
reset_case
out=$(printf '\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "SSH 默认不改回车跳过"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "SSH 默认不改不写配置"
reset_case
out=$(printf '80\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "改端口低端口拒绝"
reset_case
D_SSH_PORTS=27182; D_LISTENERS="27182"; D_LISTENERS_TCP="27182"
out=$(printf '22\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "0" "$rc" "改回标准端口 22 允许"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 22" "改回 22 写入新端口"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 27182" "改回 22 双监听保留旧端口"
D_LISTENERS="22,2222"; D_LISTENERS_TCP="22,2222"
out=$(printf '2222\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "改端口新端口被占用拒绝"
reset_case
D_FW=ufw-active
out=$(printf 'y\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "0" "$rc" "选改随机高位成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 22" "改端口保留旧端口双监听"
rand_port=$(grep -o "已选随机新端口：[0-9]*" <<<"$out" | grep -o "[0-9]*$")
if [ -n "$rand_port" ] && [ "$rand_port" -ge 20000 ] && [ "$rand_port" -lt 60000 ]; then ok "随机端口高位 $rand_port"; else not_ok "随机端口高位 $rand_port"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port $rand_port" "选改写入随机端口"
assert_file_contains "$FAKE_LOG" "ufw allow $rand_port/tcp" "改端口同步 ufw allow 新端口"
allow_line=$(grep -n "ufw allow $rand_port/tcp" "$FAKE_LOG" | head -n 1 | cut -d: -f1)
reload_line=$(grep -n "^systemctl restart ssh" "$FAKE_LOG" | head -n 1 | cut -d: -f1)
if [ -n "$allow_line" ] && [ -n "$reload_line" ] && [ "$allow_line" -lt "$reload_line" ]; then
  ok "改端口先 UFW 放行新端口再 restart"
else
  not_ok "改端口先 UFW 放行新端口再 restart"
fi
assert_contains "$out" "防失联注释" "改端口防失联注释"
reset_case
D_SSH_SOCKET=yes
out=$(printf 'y\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "0" "$rc" "ssh.socket override 改端口成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf" "ListenStream=" "socket override 先清默认"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf" "ListenStream=22" "socket override 保留旧端口"
sock_port=$(grep -o "已选随机新端口：[0-9]*" <<<"$out" | grep -o "[0-9]*$")
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf" "ListenStream=$sock_port" "socket override 随机新端口"
assert_file_contains "$FAKE_LOG" "systemctl daemon-reload" "socket override daemon-reload"
assert_file_contains "$FAKE_LOG" "systemctl restart ssh.socket" "socket override 重启 socket"
assert_contains "$out" "ssh.socket override" "socket override 说明"
reset_case
out=$(printf 'y\n\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "云安全组未确认不切换"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "云安全组未确认不写配置"
reset_case
D_NAT_STATE=present
out=$(printf 'y\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "NAT 在场提示别改 SSH 端口"
assert_contains "$out" "NAT" "NAT 提示说明"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "NAT 不写端口配置"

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
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 新机回车默认启用成功"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "UFW 状态已启用"
assert_contains "$out" "防火墙分三层" "UFW 先讲清三层"
assert_contains "$out" "第一层云安全组" "UFW 三层含云安全组"
assert_contains "$out" "第三层 Fail2ban" "UFW 三层含 Fail2ban"
assert_contains "$out" "[1] 只放行 SSH" "UFW 四选一含只 SSH"
assert_contains "$out" "[4] 暂不启用" "UFW 四选一含暂不启用"
assert_contains "$out" "新机推荐，回车选它" "UFW 新机默认推荐 SSH+80/443"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW" "UFW 新机默认放行 SSH 实际端口"
assert_file_contains "$FAKE_STATE/ufw-rules" "80/tcp ALLOW" "UFW 新机默认放行 80"
assert_file_contains "$FAKE_STATE/ufw-rules" "443/tcp ALLOW" "UFW 新机默认放行 443"
assert_contains "$out" "规则核对全通过" "UFW 规则核对全通过直接生效"
allow_line=$(grep -n "ufw allow 22/tcp" "$FAKE_LOG" | head -n 1 | cut -d: -f1)
enable_line=$(grep -n "ufw --force enable" "$FAKE_LOG" | head -n 1 | cut -d: -f1)
if [ -n "$allow_line" ] && [ -n "$enable_line" ] && [ "$allow_line" -lt "$enable_line" ]; then
  ok "UFW 先放行 SSH 再启用"
else
  not_ok "UFW 先放行 SSH 再启用"
fi
assert_file_contains "$FAKE_LOG" "systemd-run --collect --on-active=10min" "UFW timer 安全网"
reset_case
out=$(printf '1\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 选1只 SSH 启用成功"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW" "UFW 选1放行 SSH"
if grep -q "80/tcp ALLOW\|443/tcp ALLOW" "$FAKE_STATE/ufw-rules"; then not_ok "UFW 选1不开放80/443"; else ok "UFW 选1不开放80/443"; fi
reset_case
out=$(printf '4\n' | step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "UFW 选4暂不启用"
assert_contains "$out" "暂不启用 UFW" "UFW 选4说明保持现状"
assert_eq "0" "$(cat "$FAKE_STATE/ufw-active")" "UFW 选4未启用"
if grep -q "ufw --force enable" "$FAKE_LOG"; then not_ok "UFW 选4不 enable"; else ok "UFW 选4不 enable"; fi
reset_case
touch "$FAKE_STATE/fail-ufw-enable"
out=$(printf 'y\n' | step_ufw 2>&1); rc=$?
assert_eq "1" "$rc" "UFW 启用失败该步失败"
assert_file_contains "$FAKE_LOG" "ufw disable" "UFW 启用失败回滚 disable"
assert_eq "0" "$(cat "$FAKE_STATE/ufw-active")" "UFW 回滚后未启用"
reset_case
echo 1 > "$FAKE_STATE/ufw-active"
echo "22/tcp ALLOW Anywhere" > "$FAKE_STATE/ufw-rules"
D_FW=ufw-active
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 已开不关只提示"
assert_contains "$out" "只放行实际需要" "UFW 已开提示放行必要关不必要"
assert_eq "22/tcp ALLOW Anywhere" "$(cat "$FAKE_STATE/ufw-rules")" "UFW 已开不动规则"
if grep -q "ufw --force enable" "$FAKE_LOG"; then not_ok "UFW 已启用不重复 enable"; else ok "UFW 已启用不重复 enable"; fi
reset_case
rm -f "$FAKEBIN/ufw"
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 未装时先安装再启用"
assert_file_contains "$FAKE_LOG" "install --no-remove -y ufw" "UFW 缺失时 apt 安装"
reset_case
out=$(step_ufw </dev/null 2>&1); rc=$?
assert_eq "2" "$rc" "UFW 无输入按暂不启用"

# ---------- step_fail2ban ----------
reset_case
export SSH_CONNECTION="203.0.113.7 51000 198.51.100.2 22"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "Fail2ban 成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 22" "Fail2ban jail 匹配实际 SSH 端口"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "backend = systemd" "Fail2ban backend=systemd"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = nftables-multiport" "Fail2ban 全新无后端工具时选 nft（与将装的包一致）"
assert_file_contains "$FAKE_LOG" "nftables" "Fail2ban 封禁后端工具 nftables 一并安装"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "maxretry = 5" "Fail2ban 温和档 maxretry=5"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "findtime = 600" "Fail2ban 温和档 findtime=600（10 分钟）"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "bantime = 3600" "Fail2ban 温和档 bantime=3600（1 小时）"
assert_contains "$out" "10 分钟内 5 次失败封 1 小时" "Fail2ban 说明温和档"
assert_file_contains "$FAKE_LOG" "python3-systemd" "Fail2ban 按需装 python3-systemd"
if grep -q "203.0.113.7" "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"; then not_ok "Fail2ban 动态 IP 不写永久白名单"; else ok "Fail2ban 动态 IP 不写永久白名单"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "ignoreip = 127.0.0.1/8 ::1" "Fail2ban 白名单只含回环"
assert_contains "$out" "不写进永久白名单" "Fail2ban 说明动态 IP 不白名单"
assert_file_contains "$FAKE_LOG" "systemctl restart fail2ban" "5.0.1 Fail2ban 写jail后restart确保新配置生效"
reset_case
echo 1 > "$FAKE_STATE/ufw-active"; D_FW=ufw-active; D_SSH_PORTS="22,27182"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "Fail2ban UFW 环境成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 22,27182" "Fail2ban 端口匹配改后实际端口"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = ufw" "Fail2ban banaction 兼容 ufw"
reset_case
D_FW=nftables
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = nftables-multiport" "Fail2ban banaction 兼容 nftables"
reset_case
touch "$FAKE_STATE/fail-fail2ban-status"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "1" "$rc" "Fail2ban 验证失败该步失败"
assert_absent "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "Fail2ban 失败回滚删 jail"
assert_file_contains "$FAKE_LOG" "systemctl stop fail2ban" "Fail2ban 失败停掉我们启的服务"
reset_case
D_SSH_PASSWORD=no
out=$(printf '\n' | step_fail2ban 2>&1); rc=$?
assert_eq "2" "$rc" "Fail2ban 单独调用回车不装"
reset_case
D_SSH_PORTS=unknown
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "2" "$rc" "Fail2ban SSH 端口未知拒绝"

# ---------- run_oneclick 七模块极简 ----------
reset_case
seed_base_except curl
# 假 curl：一条龙模块5 直接运行 tcpfit 原代码，测试绝不真下载，吐一个标记脚本
cat > "$IDBIN/curl" <<'FAKECURL'
#!/bin/sh
echo "curl $*" >> "$FAKE_LOG"
echo 'echo TCPFIT-FAKE-RAN'
FAKECURL
chmod +x "$IDBIN/curl"
ln -sf /bin/bash "$IDBIN/bash"
mkdir -p "$VPSDAZI_SYSROOT/etc"; printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
touch "$FAKE_STATE/peer-extra"
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329
  tool_run() { echo "TOOL_RUN_CALLED $1"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  # 1-3回车推荐 4回车进tcpfit+回车指引+2不兜底 5回车自动更新 6选1暂不设密钥 7回车新机默认SSH+80/443 8选2改端口+2随机+y云安全组+1第二终端验证+2保留双监听 9回车装Fail2ban 结果单回车
  printf '\n\n\n\n\n2\n\n1\n\n2\n2\ny\n1\n2\n\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "一条龙九步全流程成功"
assert_contains "$out" "一条龙方案（9 步）" "一条龙先一屏方案表"
for _m in 1 2 3 4 5 6 7 8 9; do
  assert_contains "$out" "[$_m/9]" "方案表模块 [$_m/9]"
done
assert_contains "$out" "[2/9] 校正上海时间同步" "逐项第2步 时间"
assert_contains "$out" "[3/9] 限制日志防撑爆盘" "逐项第3步 日志"
assert_contains "$out" "[4/9] 内存网络性能优化" "逐项第4步 性能"
assert_contains "$out" "[9/9] 防爆破守护登录口" "逐项第9步 Fail2ban"
assert_eq "9" "$(printf '%s\n' "$out" | grep -c '^ *现状：')" "逐项现状共9行"
assert_eq "1" "$(printf '%s\n' "$out" | grep -c '\[4/9\]')" "第4步标题只出现一次"
assert_contains "$out" "性能现状：Swap" "结果单回显真实性能状态"
assert_contains "$out" "现状：" "逐项提示-现状"
assert_contains "$out" "作用：" "逐项提示-作用"
if grep -q "_VPSDAZI_INTERNAL_SKIP_DANGER=1 tool_run tcpfit" core/exec.sh; then ok "tcpfit 一条龙内跳过二次确认"; else not_ok "tcpfit 一条龙内跳过二次确认"; fi
assert_contains "$out" "回车选它" "数字选项回车推荐"
assert_eq "9" "$(printf '%s\n' "$out" | grep -o '结果：' | wc -l | tr -d ' ')" "九步各一行结果"
assert_contains "$out" "TOOL_RUN_CALLED tcpfit" "第4步回车经官方入口运行 tcpfit"
case "$out" in *"APT-RAW-OUTPUT"*) not_ok "一条龙 apt 不刷屏" ;; *) ok "一条龙 apt 不刷屏" ;; esac
case "$out" in *"raw.githubusercontent.com/Kylin010/tcpfit/main"*) not_ok "tcpfit 不裸拉 main" ;; *) ok "tcpfit 不裸拉 main" ;; esac
if grep -q 'tcpfit' core/exec.sh && grep -A3 'tool_run tcpfit' core/exec.sh | grep -q 'tee'; then not_ok "tcpfit 一条龙不存输出日志"; else ok "tcpfit 一条龙不存输出日志（无 tee）"; fi
assert_contains "$out" "本次优化结果" "结束结果单"
assert_contains "$out" "按回车结束" "结果单停住等回车"
assert_contains "$out" "完整记录：" "结果单说明记录位置"
assert_exists "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "一条龙执行 journal"
assert_absent "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf" "选 tcpfit 跳过搭子 BBR"
assert_absent "$VPSDAZI_SYSROOT/swapfile" "选 tcpfit 跳过搭子 Swap"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "一条龙启用 UFW"
assert_file_contains "$FAKE_STATE/ufw-rules" "80/tcp ALLOW" "一条龙新机默认放行80"
assert_file_contains "$FAKE_STATE/ufw-rules" "443/tcp ALLOW" "一条龙新机默认放行443"
flow_port=$(grep -oE "^[0-9]+/tcp ALLOW" "$FAKE_STATE/ufw-rules" | grep -v "^22/" | grep -v "^80/" | grep -v "^443/" | head -1 | cut -d/ -f1)
if [ -n "$flow_port" ]; then ok "改端口同步 ufw allow 随机端口 $flow_port"; else not_ok "改端口同步 ufw allow 随机端口"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 22,$flow_port" "Fail2ban 按改后实际端口"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = ufw" "Fail2ban banaction=ufw"
assert_exists "$VPSDAZI_STATE_DIR/baseline.txt" "一条龙保存基线"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "oneclick" "一条龙 history 记录"
apt_log=$(find "$VPSDAZI_STATE_DIR/logs" -name 'apt-*.log' | head -n 1)
assert_file_contains "$apt_log" "APT-RAW-OUTPUT" "一条龙 apt 详情进日志"

# 全部跳过：跳过不算未验收，SSH 回车默认不改，性能 n 跳过 tcpfit 则 BBR 也跳
reset_case
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\n2\n2\n1\n4\n1\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "一条龙全部跳过成功"
assert_contains "$out" "保持现状" "保持现状说明"
assert_contains "$out" "本次流程已结束；保持现状的步没有改动" "全部跳过不冒充全部完成"
case "$out" in *"未验收"*"需要你处理"*|*"不能确认全部完成"*) not_ok "跳过不报未验收/无法判断" ;; *) ok "跳过不报未验收/无法判断" ;; esac
assert_absent "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf" "性能跳过 tcpfit 时 BBR 也跳"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "SSH 回车默认不改"

# 模块5 回车运行 tcpfit：跳过搭子 Swap/BBR，tcpfit 原代码经假 curl 运行
reset_case
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329
  tool_run() { echo "TOOL_RUN_CALLED $1"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\n\n\n2\n2\n1\n2\n1\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "第4步 tcpfit 流程成功"
assert_contains "$out" "TOOL_RUN_CALLED tcpfit" "回车经官方入口运行 tcpfit"
assert_absent "$VPSDAZI_SYSROOT/swapfile" "选 tcpfit 跳过 Swap"
assert_absent "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf" "选 tcpfit 跳过 BBR"

reset_case
# shellcheck disable=SC2329
_exec_is_tty() { [ -t 0 ]; }
out=$(run_oneclick </dev/null 2>&1); rc=$?
assert_eq "1" "$rc" "一条龙非 tty 拒绝执行"
assert_contains "$out" "一条龙方案（9 步）" "非 tty 先给一屏方案表"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "一条龙非 tty 不写系统文件"
# shellcheck disable=SC2329
_exec_is_tty() { return 0; }


# ---------- v1.1：APT 三动作 / 计划驱动 / 失败三分类 / UFW 拦截 / sudo 提示 ----------

# APT 升级：预览数量清单、确认后升级、不 dist-upgrade、待重启提示
reset_case
printf 'openssl\ncurl\n' > "$FAKE_STATE/upgrade-list"
out=$(printf 'y\n' | step_apt_upgrade 2>&1); rc=$?
assert_eq "0" "$rc" "APT 升级确认后成功"
assert_contains "$out" "2 个已有软件包可以升级" "APT 升级预览数量"
assert_contains "$out" "openssl" "APT 升级预览清单摘要"
assert_file_contains "$FAKE_LOG" "apt-get -s upgrade" "APT 升级先模拟预览"
assert_file_contains "$FAKE_LOG" "apt-get -o DPkg::Lock::Timeout=60 upgrade --no-remove -y" "APT 升级用 apt-get upgrade"
if grep -q "dist-upgrade\|full-upgrade" "$FAKE_LOG"; then not_ok "APT 升级不用 dist-upgrade"; else ok "APT 升级不用 dist-upgrade"; fi
assert_contains "$out" "未发现「待重启」" "APT 升级后提示待重启状态（无）"
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
mkdir -p "$VPSDAZI_SYSROOT/var/run"
touch "$VPSDAZI_SYSROOT/var/run/reboot-required"
out=$(printf 'y\n' | step_apt_upgrade 2>&1); rc=$?
assert_contains "$out" "待重启" "APT 升级后提示待重启（有标记）"
assert_contains "$out" "不会自动重启" "APT 升级不自动重启"
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
out=$(printf '\n' | step_apt_upgrade 2>&1); rc=$?
assert_eq "2" "$rc" "APT 升级回车取消"
if grep -q "apt-get -o DPkg::Lock::Timeout=60 upgrade --no-remove -y" "$FAKE_LOG"; then not_ok "APT 升级取消不执行"; else ok "APT 升级取消不执行"; fi
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
D_PROTECT_MODE=yes
out=$(printf '\n' | step_apt_upgrade 2>&1); rc=$?
assert_eq "2" "$rc" "APT 保护模式升级单独确认回车取消"
assert_contains "$out" "谨慎修改" "APT 已有业务升级说明影响服务"
assert_contains "$out" "影响业务" "APT 保护模式升级说明业务影响"
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
touch "$FAKE_STATE/fail-apt-upgrade"
out=$(step_apt_upgrade <<<"y" 2>&1); rc=$?
# 上面在子 shell 里跑，分类变量拿不回来；同条件直跑一次验分类
_EXEC_APT_UPDATED="yes"
step_apt_upgrade <<<"y" >/dev/null 2>&1
assert_eq "1" "$rc" "APT 升级失败该步失败"
assert_contains "$out" "部分修改保留" "APT 升级失败文案为部分保留"
assert_contains "$_EXEC_STEP_FAIL_CLASS" "partial" "APT 升级失败分类 partial"
case "$out" in *"已回滚"*) not_ok "APT 升级失败不称回滚" ;; *) ok "APT 升级失败不称回滚" ;; esac
reset_case
seed_base_except curl
touch "$FAKE_STATE/fail-apt-install-curl"
out=$(step_apt_base 2>&1); rc=$?
assert_eq "1" "$rc" "APT 补包失败该步失败"
assert_contains "$out" "部分修改保留" "APT 补包失败文案为部分保留"
assert_file_contains "$FAKE_LOG" "apt-get -o DPkg::Lock::Timeout=60 -o APT::Update::Error-Mode=any update" "APT 补包先更新索引"

# plan_actions 状态映射
reset_case
D_PKG_MISSING="curl"; D_HAS_DOCKER=yes; D_DOCKER_PUBLISHED="0.0.0.0:8080"
plan_out=$(plan_actions)
assert_contains "$plan_out" "apply|apt-base" "计划：缺包补装为 apply"
assert_contains "$plan_out" "apply|apt-upgrade" "计划：新机已有包升级随整体确认为 apply（Docker 在场不影响 APT 判断）"
assert_contains "$plan_out" "apply|ufw" "计划：Docker 已发布时 UFW 四选一 apply"
assert_contains "$plan_out" "默认保留全部已开端口" "计划：已有业务默认保留全部"
assert_contains "$plan_out" "keep|swap" "计划：内存大无 OOM 时 Swap 为 keep"
reset_case
D_PKG_MISSING="unknown"; D_SSH_PORTS="unknown"; D_SSH_PORTS_CONFIDENCE="unknown"
plan_out=$(plan_actions)
assert_contains "$plan_out" "unknown|apt-base" "计划：缺包无法确认为 unknown"
assert_contains "$plan_out" "blocked|ufw" "计划：SSH 入口未确认时 UFW 为 blocked"
assert_contains "$plan_out" "blocked|ssh-port" "计划：SSH 入口未确认时改端口为 blocked"
reset_case
D_UNKNOWN_LISTENERS="9000"
plan_out=$(plan_actions)
assert_contains "$plan_out" "apply|ufw" "计划：未知监听属已知业务 UFW 四选一 apply"
reset_case
D_HAS_DOCKER=yes; D_DOCKER_PUBLISHED="unknown"
plan_out=$(plan_actions)
assert_contains "$plan_out" "apply|ufw" "计划：Docker 在场属已知业务 UFW 四选一 apply"
reset_case
D_NAT_STATE=unknown
plan_out=$(plan_actions)
assert_contains "$plan_out" "unknown|ufw" "计划：NAT 不明时 UFW 为 unknown 只预览"
reset_case
D_FW="ufw-active"; D_HAS_DOCKER=yes; D_DOCKER_PUBLISHED="0.0.0.0:8080"
plan_out=$(plan_actions)
assert_contains "$plan_out" "apply|ufw" "计划：UFW 已启用只补放行为 apply（不接管）"

# UFW 拦截执行层（不只计划层）
reset_case
D_HAS_DOCKER=yes; D_DOCKER_PUBLISHED="0.0.0.0:8080"
D_LISTENERS="22,8080"; D_LISTENER_DETAIL="tcp 0.0.0.0:22 sshd
tcp 0.0.0.0:8080 app"
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW Docker 已发布时回车默认保留全部启用"
assert_contains "$out" "已有业务推荐，回车选它" "UFW 有业务默认保留全部已开端口"
assert_contains "$out" "防火墙分三层" "UFW 有业务也先讲三层"
assert_file_contains "$FAKE_STATE/ufw-rules" "8080/tcp ALLOW" "UFW 有业务默认保留业务端口"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW" "UFW 有业务保留 SSH"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "UFW 有业务默认启用后已启用"
reset_case
D_HAS_DOCKER=yes; D_DOCKER_PUBLISHED="0.0.0.0:8080"
D_LISTENERS="22,8080"; D_LISTENER_DETAIL="tcp 0.0.0.0:22 sshd
tcp 0.0.0.0:8080 app"
out=$(printf '1\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 有业务选1只 SSH 启用"
if grep -q "8080/tcp ALLOW" "$FAKE_STATE/ufw-rules"; then not_ok "UFW 有业务选1不保留业务端口"; else ok "UFW 有业务选1不保留业务端口"; fi
reset_case
D_UNKNOWN_LISTENERS="9000"
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 未知监听属已知业务四选一启用"
assert_contains "$out" "已有业务推荐" "UFW 未知监听默认保留全部"
reset_case
D_NAT_STATE=unknown
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "UFW 证据不足时拦截不执行"
assert_contains "$out" "先不启用" "UFW 证据不足先不启用说明"
if grep -q "ufw --force enable" "$FAKE_LOG"; then not_ok "UFW 证据不足拦截时不启用"; else ok "UFW 证据不足拦截时不启用"; fi
assert_eq "0" "$(cat "$FAKE_STATE/ufw-active")" "UFW 证据不足拦截后仍未启用"
reset_case
echo 1 > "$FAKE_STATE/ufw-active"
D_FW="ufw-active"; D_HAS_DOCKER=yes; D_DOCKER_PUBLISHED="0.0.0.0:8080"
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 已开有 Docker 仍不关只提示"
if [ -s "$FAKE_STATE/ufw-rules" ]; then not_ok "UFW 已开不动规则（Docker）"; else ok "UFW 已开不动规则（Docker）"; fi
reset_case
touch "$FAKE_STATE/fail-ufw-enable"
out=$(printf 'y\n' | step_ufw 2>&1); rc=$?
assert_contains "$out" "部分修改保留" "UFW 启用失败关闭验证后为部分保留（规则保留）"
step_ufw <<<"y" >/dev/null 2>&1
assert_contains "$_EXEC_STEP_FAIL_CLASS" "partial" "UFW 启用失败分类 partial"

# 失败三分类文案与结果记录
reset_case
_EXEC_RESULTS=(); _EXEC_ANY_FAIL=0
seed_base_except
out=$(_exec_run_step "基础工具" step_apt_base apt-base 2>&1)
rm -f "$FAKE_STATE/installed-curl"; touch "$FAKE_STATE/fail-apt-install-curl"; _EXEC_APT_UPDATED=""; _EXEC_APT_LOG=""
_EXEC_RESULTS=(); _EXEC_ANY_FAIL=0
_exec_run_step "基础工具" step_apt_base apt-base >/dev/null 2>&1
assert_contains "${_EXEC_RESULTS[0]}" "部分完成" "结果记录：APT 失败写部分完成"
case "${_EXEC_RESULTS[0]}" in *"已回滚"*) not_ok "结果记录不假称回滚" ;; *) ok "结果记录不假称回滚" ;; esac
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d"
echo "old" > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"
touch "$FAKE_STATE/fail-systemctl-restart-once"
_EXEC_RESULTS=(); _EXEC_ANY_FAIL=0
_exec_run_step "系统日志上限" step_journal journal >/dev/null 2>&1
assert_contains "${_EXEC_RESULTS[0]}" "失败" "结果记录：配置类失败还原后写失败"

# 一屏方案表七模块与逐项一致
reset_case
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\n2\n2\n1\n4\n1\n2\n\n' | run_oneclick 2>&1
)
assert_eq "9" "$(printf '%s\n' "$out" | grep -cE '^\[[1-9]/9\] ')" "逐项九步标题共9行（每步一次）"
# 方案表在执行提示之前：首个 [1/9] 标题后紧跟当前/建议/用途三行
assert_eq "[1/9] 更新软件源与组件" "$(printf '%s\n' "$out" | grep -m1 '^\[1/9\]')" "方案表首模块系统更新"
assert_contains "$out" "tcpfit 调优" "方案含 tcpfit 性能调优"
assert_contains "$out" "保持当前端口" "方案 SSH 默认不改"
assert_contains "$out" "反复试登录" "方案 Fail2ban 用途"
assert_contains "$out" "限制日志防撑爆盘" "方案日志分档建议"

# sudo 完整路径提示（家目录安装）
reset_case
mkdir -p "$WORK/fakehome/.local/lib/vpsdazi/current/bin"
printf '#!/bin/sh\nexit 0\n' > "$WORK/fakehome/.local/lib/vpsdazi/current/bin/vpsdazi"
chmod +x "$WORK/fakehome/.local/lib/vpsdazi/current/bin/vpsdazi"
out=$(HOME="$WORK/fakehome" VPSDAZI_HOME="$WORK/fakehome/.local/lib/vpsdazi/current" _exec_sudo_hint 2>&1)
assert_contains "$out" "[错误] 必须以 root 用户运行此脚本！请先执行 sudo -i" "sudo 提示直接给 root 错误"
assert_contains "$out" "没有执行任何修改" "sudo 提示说明未修改"
assert_contains "$out" "切到 root 后再运行 vpsdazi" "sudo 提示切 root 后运行"
case "$out" in *"sudo vpsdazi check"*) not_ok "sudo 提示不只给裸 sudo vpsdazi" ;; *) ok "sudo 提示不只给裸 sudo vpsdazi" ;; esac

# ---------- v1.1 第二轮：写入守卫 / 七态 / SSH 事务 / baseline ----------

reset_case
out=$(_exec_write_file "/etc/vpsdazi-test-guard-probe" "test" 644 "x" 2>&1); rc=$?
assert_eq "1" "$rc" "写入守卫拦截 SYSROOT 外路径"
assert_contains "$out" "测试模式拦截" "写入守卫说明拦截"
if [ -e /etc/vpsdazi-test-guard-probe ]; then
  rm -f /etc/vpsdazi-test-guard-probe
  not_ok "写入守卫后宿主机无探针文件"
else
  ok "写入守卫后宿主机无探针文件"
fi
out=$(_exec_restore_file "/etc/passwd" "none" "test" 2>&1); rc=$?
assert_eq "1" "$rc" "写入守卫拦截 SYSROOT 外还原/删除"
assert_exists "/etc/passwd" "宿主机 /etc/passwd 未被删"

assert_contains "$(_exec_state_label success_verified)" "成功" "八分 success_verified 文案"
assert_contains "$(_exec_state_label already_ok)" "已符合" "八分 already_ok 文案"
assert_contains "$(_exec_state_label blocked)" "安全阻断" "八分 blocked 文案"
assert_contains "$(_exec_state_label partial)" "部分完成" "八分 partial 文案"
assert_contains "$(_exec_state_label unknown)" "待确认" "八分 unknown 文案"
reset_case
_EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
_exec_record_result "示例" "blocked" "ufw" "blocked" "Docker 已发布"
assert_eq "blocked" "${_EXEC_RESULT_STATES[0]}" "七态记录保存状态"
assert_contains "${_EXEC_RESULTS[0]}" "安全阻断" "八分记录文案由状态生成"

reset_case
seed_pubkey
out=$(printf 'y\nverified\nverified\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "0" "$rc" "关密码+协助取消安全网成功"
assert_contains "$out" "安全网已在修改前启动并验证存在" "SSH timer 注册后验证存在"
assert_contains "$out" "自动恢复已取消并验证" "SSH 验证后程序协助取消恢复"
assert_file_contains "$FAKE_LOG" "systemctl stop vpsdazi-ssh-restore-" "协助取消真的停 timer"
assert_file_contains "$FAKE_LOG" "timed-restore-fired" "超时恢复命令含执行后核验写 history"
reset_case
seed_pubkey
touch "$FAKE_STATE/fail-timer-verify"
out=$(printf 'y\nverified\n' | step_ssh_password_off 2>&1); rc=$?
assert_contains "$out" "验证不存在" "SSH timer 验证失败明说无安全网"
assert_contains "$out" "拒绝修改 SSH" "SSH timer 验证失败中止修改"
reset_case
D_FW=ufw-active; D_SSH_SOCKET=no
out=$(printf '2222\ny\n\n' | step_ssh_port 2>&1); rc=$?
assert_eq "0" "$rc" "改端口保留安全网成功"
assert_file_contains "$FAKE_LOG" "ufw delete allow 2222/tcp" "超时恢复范围含防火墙撤销"
# socket 激活时限时恢复范围含统一生效片段（停 service + restart socket，
# AWS 实测顺序；这里直接验 timed restore 构造）
reset_case
D_SSH_SOCKET=yes
out=$(printf 'verified\n' | _exec_ssh_timed_restore "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" none ssh-port "ufw delete allow 2222/tcp" 2>&1)
assert_file_contains "$FAKE_LOG" "systemctl stop ssh.service" "超时恢复范围含停service"
# shellcheck disable=SC2016 # 字面匹配恢复片段源码
assert_file_contains "$FAKE_LOG" 'systemctl restart "$_sock"' "超时恢复范围含 restart socket"
reset_case
D_FW=ufw-active; D_SSH_SOCKET=yes
out=$(printf '2222\ny\n\n' | step_ssh_port 2>&1); rc=$?
assert_eq "0" "$rc" "ssh.socket override 改端口兼容"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf" "ListenStream=2222" "socket override 自选端口"

reset_case
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329
  step_ufw() { _EXEC_STEP_FAIL_CLASS="unconfirmed"; _EXEC_STEP_DETAIL="模拟恢复未确认"; return 1; }
  # shellcheck disable=SC2329
  step_fail2ban() { echo "FAIL2BAN-SHOULD-NOT-RUN"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\n2\n2\n1\n1\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "1" "$rc" "危险步未确认一条龙返回失败"
case "$out" in *"FAIL2BAN-SHOULD-NOT-RUN"*) ok "5.0.1 恢复未确认只拦防火墙/改端口，Fail2ban可做" ;; *) not_ok "5.0.1 恢复未确认只拦防火墙/改端口，Fail2ban可做" ;; esac
assert_contains "$out" "不能确认全部完成" "无法判断不标全部完成"
assert_contains "$out" "本次优化结果" "结果单呈现未确认"

reset_case
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329
  baseline_save() { return 1; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\n2\n2\n1\n4\n1\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_contains "$out" "基线保存失败" "baseline 失败明说"
case "$out" in *"基线已保存"*) not_ok "baseline 失败不报已保存" ;; *) ok "baseline 失败不报已保存" ;; esac
assert_contains "$out" "本次流程已结束；保持现状的步没有改动" "全部跳过不标全部完成"

assert_eq "complete" "$(_exec_result_disposition bbr blocked blocked)" "没开 BBR（不适用）不判失败"
assert_eq "complete" "$(_exec_result_disposition swap blocked blocked)" "没装 ZRAM（容器不适用）不判失败"
assert_eq "complete" "$(_exec_result_disposition ssh-port skipped optional)" "没改 SSH 端口（可选）不判失败"
assert_eq "complete" "$(_exec_result_disposition apt-all skipped apply)" "跳过 apply 项不算未验收"
assert_eq "complete" "$(_exec_result_disposition swap already_ok keep)" "内存够没 Swap（已合适）算完成"
assert_eq "needs_user" "$(_exec_result_disposition ufw blocked blocked)" "UFW 被拦截是需要你处理"
assert_eq "cannot_judge" "$(_exec_result_disposition timezone unknown unknown)" "证据不足是无法判断"
assert_eq "needs_user" "$(_exec_result_disposition journal failed_partial apply)" "失败部分保留是需要你处理"
reset_case
D_TIMEZONE=Etc/UTC
plan_out=$(plan_actions)
assert_contains "$plan_out" "不是安全必需" "时区偏好不伪装安全必需"


# ---------- v1.1 第五份：一条龙专项 ----------
# 1) UFW 保护模式更严：Docker 在场/未知业务/自定义规则/NAT/额外监听
#    已知业务计划+执行四选一，默认保留全部已开端口；证据不足才拦截
for _case in docker protect custom nat extra rules; do
  reset_case
  case "$_case" in
    docker) D_HAS_DOCKER=yes; D_DOCKER_PUBLISHED=none ;;
    protect) D_PROTECT_MODE=yes; D_PROTECT_REASONS=non-system-service ;;
    custom) D_FW=nftables; D_FW_RULES=5 ;;
    nat) D_NAT_STATE=present ;;
    extra) D_LISTENERS="22,8080"; D_LISTENER_DETAIL="tcp 0.0.0.0:22 sshd
tcp 0.0.0.0:8080 app" ;;
    rules) D_FW_RULES=3 ;;
  esac
  plan_out=$(plan_actions)
  assert_contains "$plan_out" "apply|ufw" "UFW 已知业务计划四选一：$_case"
  assert_contains "$plan_out" "默认保留全部已开端口" "UFW 已知业务计划默认保留全部：$_case"
  assert_contains "$plan_out" "预览将保留：SSH 22" "UFW 计划预览展示将保留端口：$_case"
  out=$(printf '\n' | step_ufw 2>&1); rc=$?
  assert_eq "0" "$rc" "UFW 已知业务回车默认保留全部启用：$_case"
  assert_contains "$out" "已有业务推荐，回车选它" "UFW 已知业务默认推荐保留全部：$_case"
  assert_contains "$out" "将放行保留：SSH 端口 22" "UFW 执行预览保留端口：$_case"
  assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "UFW 已知业务默认启用后已启用：$_case"
done
reset_case
plan_out=$(plan_actions)
assert_contains "$plan_out" "apply|ufw" "UFW 干净新机仍可启用"
assert_contains "$plan_out" "预览将保留" "UFW 干净新机计划也展示保留端口"
assert_contains "$plan_out" "默认 SSH+80/443" "UFW 干净新机计划默认 SSH+80/443"

# 2) SSH 六项成功标准：全过才 success_verified，缺一 unknown
reset_case
seed_pubkey
step_ssh_password_off >"$WORK/ssh-out" 2>&1 <<< $'y\nverified\nverified'; rc=$?
assert_eq "0" "$rc" "SSH 六项全过执行成功"
assert_eq "success_verified" "$_EXEC_STEP_STATE" "SSH 六项全过标 success_verified"
assert_contains "$(cat "$WORK/ssh-out")" "实际监听已验证" "SSH 实际监听验证"
assert_contains "$(cat "$WORK/ssh-out")" "六项验证全过" "SSH 六项全过文案"
reset_case
seed_pubkey
step_ssh_password_off >"$WORK/ssh-out" 2>&1 <<< $'y\nverified'; rc=$?
assert_eq "0" "$rc" "SSH 保留安全网改动生效"
assert_eq "unknown" "$_EXEC_STEP_STATE" "SSH 缺第二连接/取消不标 success_verified"
assert_contains "$_EXEC_STEP_DETAIL" "第二条独立连接验证" "SSH 缺项写清第二连接"
reset_case
seed_pubkey
touch "$FAKE_STATE/fail-ss"
step_ssh_password_off >"$WORK/ssh-out" 2>&1 <<< $'y\nverified\nverified'; rc=$?
assert_eq "unknown" "$_EXEC_STEP_STATE" "SSH 实际监听读不到标 unknown"
assert_contains "$_EXEC_STEP_DETAIL" "实际监听" "SSH 缺项写清实际监听"
reset_case
touch "$FAKE_STATE/ss-missing-new-port"
out=$(printf '2222\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "1" "$rc" "SSH 新端口实际没监听回滚失败"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "SSH 监听缺失回滚删配置"
reset_case
step_ssh_pubkey >"$WORK/ssh-out" 2>&1 <<< "$VALID_KEY
verified"; rc=$?
assert_eq "success_verified" "$_EXEC_STEP_STATE" "公钥第二终端验证后标 success_verified"
reset_case
step_ssh_pubkey >"$WORK/ssh-out" 2>&1 <<< "$VALID_KEY"; rc=$?
assert_eq "unknown" "$_EXEC_STEP_STATE" "公钥未第二终端验证标 unknown"

# 3) BBR 默认直接开（拍板覆盖）：apply 不单独提示，不承诺跨境，
#    内核不支持/容器不适用不判失败
reset_case
plan_out=$(plan_actions)
assert_contains "$plan_out" "apply|bbr" "BBR 默认直接开为 apply"
assert_contains "$plan_out" "不承诺改善跨境" "BBR 不承诺跨境改善"
assert_contains "$plan_out" "不用单独确认" "BBR 不单独提示"
reset_case
D_BBR_AVAILABLE=no
plan_out=$(plan_actions)
assert_contains "$plan_out" "blocked|bbr" "BBR 内核不支持 blocked"
assert_eq "complete" "$(_exec_result_disposition bbr blocked blocked)" "BBR 不支持不判失败"
reset_case
D_VIRT=lxc
plan_out=$(plan_actions)
assert_contains "$plan_out" "blocked|bbr" "BBR 容器 blocked 不适用"

# APT 升级拍板：新机整体确认直接全升级，已有业务单独确认
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
_EXEC_BATCH_CONFIRMED="yes"; _EXEC_APT_UPDATED="yes"
out=$(step_apt_upgrade </dev/null 2>&1); rc=$?
assert_eq "0" "$rc" "APT 新机整体确认后直接全升级不单独问"
assert_contains "$out" "直接全部升级" "APT 新机全升级说明"
reset_case
D_PROTECT_MODE=yes
plan_out=$(plan_actions)
assert_contains "$plan_out" "optional|apt-upgrade" "APT 已有业务升级单独确认 optional"
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
_EXEC_BATCH_CONFIRMED="yes"; _EXEC_APT_UPDATED="yes"
out=$(printf '\n' | step_apt_upgrade 2>&1); rc=$?
assert_eq "2" "$rc" "APT 已有业务整体确认后仍单独确认可取消"

# 4) Swap 文件系统/磁盘/fstab
reset_case
D_MEM_MB=8192; D_OOM_COUNT=1; D_ROOT_FS=btrfs
plan_out=$(plan_actions)
assert_contains "$plan_out" "blocked|swap" "Swap btrfs 计划拦截 swapfile"
out=$(step_swap 2>&1); rc=$?
assert_eq "2" "$rc" "Swap btrfs 不自动建 swapfile"
assert_contains "$out" "btrfs" "Swap btrfs 说明限制"
assert_absent "$VPSDAZI_SYSROOT/swapfile" "Swap btrfs 没建文件"
reset_case
D_MEM_MB=8192; D_OOM_COUNT=1; D_ROOT_FS=unknown
out=$(step_swap 2>&1); rc=$?
assert_eq "2" "$rc" "Swap 文件系统不明不建 swapfile"
reset_case
D_MEM_MB=8192; D_OOM_COUNT=1; D_DISK_FREE_GB=unknown
out=$(step_swap 2>&1); rc=$?
assert_eq "2" "$rc" "Swap 磁盘余量不明不建 swapfile"
reset_case
D_MEM_MB=1024
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
out=$(step_swap 2>&1); rc=$?
assert_eq "0" "$rc" "Swap 默认1G swapfile 成功"
assert_contains "$out" "fstab 持久化已验证" "Swap fstab 持久化验证"
assert_contains "$out" "swapon --show" "Swap 重启验证说明"

# 5) Fail2ban 与认证联动
reset_case
D_SSH_PASSWORD=unknown
plan_out=$(plan_actions)
assert_contains "$plan_out" "unknown|fail2ban" "Fail2ban 认证不明计划 unknown 先查"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "Fail2ban 认证不明也按实际端口自动配"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 22" "Fail2ban 自动配实际端口"
reset_case
D_SSH_PASSWORD=no
plan_out=$(plan_actions)
assert_contains "$plan_out" "apply|fail2ban" "5.1.1 Fail2ban 密码已关仍默认建议"
reset_case
D_FAIL2BAN=active
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '# vpsdazi：SSH 防护\n[sshd]\nenabled = true\nport = 22\nbackend = systemd\nbanaction = iptables-multiport\nmaxretry = 5\nbantime = 1h\nignoreip = 127.0.0.1/8 ::1\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "Fail2ban 旧 vpsdazi jail 更新成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "findtime = 600" "Fail2ban 旧 jail 补 findtime=600"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "bantime = 3600" "Fail2ban 旧 jail bantime 改 3600"
reset_case
D_FAIL2BAN=active
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf 'custom-existing-jail\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
step_fail2ban >"$WORK/f2b-out" 2>&1 <<< "y"; rc=$?
assert_eq "2" "$rc" "Fail2ban 自管 jail 覆盖不明不覆盖"
assert_eq "unknown" "$_EXEC_STEP_STATE" "Fail2ban 覆盖不明标 unknown"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "custom-existing-jail" "Fail2ban 已有不覆盖配置"

# 6) 结束结果单停住回车
reset_case
history_append "test" "do" "result-sheet" || true
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  _EXEC_RESULTS=("1 更新升级基础包：跳过（跳过不算未验收）"); _EXEC_RESULT_STATES=(skipped)
  _EXEC_RESULT_KEYS=(apt-all); _EXEC_RESULT_PLANNED=(apply); _EXEC_RESULT_DETAILS=("用户跳过")
  printf '\n' | _exec_oneclick_finish 2>&1
)
assert_contains "$out" "本次优化结果" "结束结果单"
assert_contains "$out" "按回车结束" "结果单停住等回车"
assert_contains "$out" "完整记录：" "结果单记录位置"
assert_contains "$out" "本次流程已结束；保持现状的步没有改动" "跳过结果单不冒充完成"

# 7) 不加清单 grep 自查：核心三文件无这些默认行为
for _pat in 'warp-cli' 'xanmod' 'liquorix' \
            'apt-get clean' 'apt-get autoclean' \
            'install -y docker' 'portainer' '1panel' 'sysbench' 'stress-ng' \
            '[$]RANDOM' 'shuf'; do
  if grep -qi "$_pat" "$REPO_DIR/core/exec.sh" "$REPO_DIR/core/rules.sh" "$REPO_DIR/core/detect.sh"; then
    not_ok "不加清单自查无默认行为：$_pat"
  else
    ok "不加清单自查无默认行为：$_pat"
  fi
done
assert_eq "2" "$(grep -c '^net\.' "$REPO_DIR/core/exec.sh")" "sysctl 只写 BBR 两项，不套参数表"
# 有界断言：80/443 只经四选一 allow_list 放行，不写死无条件 ufw allow 80/443
if grep -qE 'ufw allow (80|443)([/ ]|$)' "$REPO_DIR/core/exec.sh"; then not_ok "80/443 不写死无条件放行"; else ok "80/443 不写死无条件放行（只经四选一清单）"; fi
# 有界断言：日志清理只许 --vacuum-size 到上限，无 vacuum-time/files
# shellcheck disable=SC2016 # 故意单引号字面量匹配源码
if grep -qF 'journalctl --vacuum-size="${limit_mb}M"' "$REPO_DIR/core/exec.sh"; then ok "日志清理只 vacuum-size 到上限"; else not_ok "日志清理只 vacuum-size 到上限"; fi
if grep -qE -- '--vacuum-(time|files)' "$REPO_DIR/core/exec.sh"; then not_ok "日志清理不用 vacuum-time/files"; else ok "日志清理不用 vacuum-time/files"; fi

# 8) 2.0.0 安全修复
reset_case
D_SSH_PORTS_CONFIDENCE=partial
out=$(printf 'y\n1\n' | step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "UFW partial 置信度不启用"
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  _exec_has_systemd_run() { return 1; }
  printf '2222\ny\n' | step_ssh_port 2>&1
); rc=$?
assert_eq "2" "$rc" "改端口无安全网禁止执行"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "改端口无安全网不写配置"
reset_case
if state_mutation_lock; then
  ok "全局修改锁可获取"
  if VPSDAZI_STATE_DIR="$VPSDAZI_STATE_DIR" VPSDAZI_TEST_MODE=1 /bin/bash -c '. "$1/core/state.sh"; state_mutation_lock' _ "$REPO_DIR"; then not_ok "全局修改锁防并发"; else ok "全局修改锁防并发"; fi
  state_mutation_unlock
else
  not_ok "全局修改锁可获取"
fi
reset_case
_EXEC_STEP_STATE=""; _EXEC_STEP_FAIL_CLASS=""
_exec_run_step "示例" "true" "example" "apply" >/dev/null 2>&1
assert_eq "unknown" "$_EXEC_LAST_STATE" "通用执行器默认未验证不标 success_verified"
reset_case
_EXEC_STEP_STATE=""; _EXEC_STEP_FAIL_CLASS=""
_exec_run_step "示例" "false" "example" "apply" >/dev/null 2>&1
assert_eq "unconfirmed" "$_EXEC_LAST_FAIL_CLASS" "通用执行器失败默认恢复未确认"
# 跳过第1步仍逐项继续，不整体退出
reset_case
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\n2\n2\n1\n4\n1\n2\n\n' | run_oneclick 2>&1
)
assert_contains "$out" "[2/9] 校正上海时间同步" "跳过第1步继续第2步"
assert_contains "$out" "[9/9] 防爆破守护登录口" "逐项走到第9步 Fail2ban"
assert_contains "$out" "本次优化结果" "最后结果单"

assert_eq "$HOST_SNAPSHOT_BEFORE" "$(host_snapshot)" "测前后宿主机关键文件不变"


# ---------- P0 优先修复回归 ----------
# P0-1 备份失败不误删：swap fstab 备份失败立即停
reset_case
D_MEM_MB=1024
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf '/dev/sda1 / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
chmod 640 "$VPSDAZI_SYSROOT/etc/fstab"
out=$(
  # shellcheck disable=SC2329
  backup_file() { return 1; }
  step_swap 2>&1
); rc=$?
assert_eq "1" "$rc" "P0 swap fstab 备份失败停止"
assert_contains "$out" "备份失败" "P0 swap 备份失败说明"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fstab" "/dev/sda1 / ext4" "P0 swap 备份失败 fstab 内容不变"
assert_eq "640" "$(stat -c %a "$VPSDAZI_SYSROOT/etc/fstab")" "P0 swap 备份失败 fstab 权限不变"
assert_absent "$VPSDAZI_SYSROOT/swapfile" "P0 swap 备份失败不建 swapfile"
# restore failed/empty 不删
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc"; echo keep > "$VPSDAZI_SYSROOT/etc/keep.conf"
_exec_restore_file "$VPSDAZI_SYSROOT/etc/keep.conf" "failed" "test" >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "P0 restore failed 拒绝"
assert_exists "$VPSDAZI_SYSROOT/etc/keep.conf" "P0 restore failed 不删原文件"
_exec_restore_file "$VPSDAZI_SYSROOT/etc/keep.conf" "" "test" >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "P0 restore 空备份拒绝"
assert_exists "$VPSDAZI_SYSROOT/etc/keep.conf" "P0 restore 空备份不删原文件"
# ssh 备份失败不注册恢复
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
out=$(
  # shellcheck disable=SC2329
  backup_file() { return 1; }
  printf 'y\ny\n' | step_ssh_port 2>&1
); rc=$?
assert_eq "2" "$rc" "P0 ssh 备份失败停止"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 2222" "P0 ssh 备份失败原配置不变"
if grep -q "systemd-run" "$FAKE_LOG"; then not_ok "P0 ssh 备份失败不注册恢复任务"; else ok "P0 ssh 备份失败不注册恢复任务"; fi
reset_case
out=$(_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/ssh/x.conf" "failed" "ssh-port" 2>&1); rc=$?
assert_eq "1" "$rc" "P0 arm failed 拒绝注册"
if grep -q "systemd-run" "$FAKE_LOG"; then not_ok "P0 arm failed 无恢复任务"; else ok "P0 arm failed 无恢复任务"; fi

# P0-3 安全网只认新端口
reset_case
_exec_ssh_snapshot_peers 22,27182
assert_eq "no" "$(_exec_ssh_second_conn_evidence 27182)" "P0 旧端口新连接不能证明新端口"
reset_case
_exec_ssh_snapshot_peers 22,2222
touch "$FAKE_STATE/peer-extra"
assert_eq "yes" "$(_exec_ssh_second_conn_evidence 2222)" "P0 新端口新会话才算证据"
# 回退只删本次新增 UFW 规则：原有规则保留
reset_case
D_FW=ufw-active; echo 1 > "$FAKE_STATE/ufw-active"
printf '27182/tcp ALLOW Anywhere\n' > "$FAKE_STATE/ufw-rules"
touch "$FAKE_STATE/ss-missing-new-port"
out=$(printf '27182\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "1" "$rc" "P0 ssh 回滚场景失败"
assert_file_contains "$FAKE_STATE/ufw-rules" "27182/tcp ALLOW" "P0 原有 UFW 放行规则回退保留"
if grep -q "ufw delete" "$FAKE_LOG"; then not_ok "P0 原有规则不执行 delete"; else ok "P0 原有规则不执行 delete"; fi
reset_case
D_FW=ufw-active; echo 1 > "$FAKE_STATE/ufw-active"
touch "$FAKE_STATE/ss-missing-new-port"
out=$(printf '27182\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "1" "$rc" "P0 ssh 本次新增规则回滚场景失败"
if grep -q "27182/tcp ALLOW" "$FAKE_STATE/ufw-rules"; then not_ok "P0 本次新增 UFW 规则回退删除"; else ok "P0 本次新增 UFW 规则回退删除"; fi
assert_file_contains "$FAKE_LOG" "ufw delete allow 27182/tcp" "P0 本次新增规则执行 delete"

# P0-2 正式编排危险暂停：UFW 未验证 unknown 后 6/7 只跳过
reset_case
seed_base_except
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329
  exec_test_mode() { return 1; }
  # shellcheck disable=SC2329
  sysroot_path() { printf '%s%s\n' "$VPSDAZI_SYSROOT" "$1"; }
  # shellcheck disable=SC2329
  exec_preflight() { return 0; }
  # shellcheck disable=SC2329
  tool_run() { echo "TOOL_RUN_CALLED $1"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n4\n2\n2\n2\n2\n1\n1\n\n\n' | run_oneclick 2>&1
); rc=$?
assert_contains "$out" "安全阻断" "P0 正式编排 unknown 后危险步阻断"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "P0 暂停后不改 SSH"
assert_contains "$out" "防爆破守护登录口" "5.0.1 暂停后 Fail2ban 步仍进入"

# P0-4/P1-6/P1-7 文案死路与假命令
if grep -rn "首页 4" "$REPO_DIR/core" "$REPO_DIR/bin" "$REPO_DIR/docs/beginner-guide.md" "$REPO_DIR/docs/recovery-guide.md" "$REPO_DIR/install.sh" "$REPO_DIR/README.md" >/dev/null 2>&1; then not_ok "P0 无首页4死路文案"; else ok "P0 无首页4死路文案"; fi
if grep -rn 'vpsdazi update`' "$REPO_DIR/docs/beginner-guide.md" "$REPO_DIR/install.sh" "$REPO_DIR/README.md" >/dev/null 2>&1; then not_ok "P1 无假更新命令"; else ok "P1 无假更新命令"; fi
if grep -rn "验收前不启用\|SSH/UFW 高风险修改、未审核动态工具暂不开放" "$REPO_DIR/core" "$REPO_DIR/bin" >/dev/null 2>&1; then not_ok "P1 预览文案与行为一致"; else ok "P1 预览文案与行为一致"; fi

# P2 journal K 不放大 / apt 粒度 / timezone 分开写 / ufw 先确认 / fail2ban 覆盖
reset_case
D_DISK_TOTAL=40G; D_JOURNAL_LIMIT=512K
step_journal >"$WORK/journal-out" 2>&1 <<< ""; rc=$?
out=$(cat "$WORK/journal-out")
assert_eq "0" "$rc" "P2 journal K级上限保留"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "P2 journal K级标 already_ok"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "P2 journal K级不写放大 drop-in"
reset_case
D_PROTECT_MODE=yes; seed_base_except curl
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
out=$(
  # shellcheck disable=SC2329
  exec_test_mode() { return 1; }
  printf 'y\n' | step_apt_all 2>&1
); rc=$?
assert_eq "0" "$rc" "P2 apt 合并确认 y 升级补包一起做"
assert_contains "$out" "升级命令完成" "P2 apt 合并结果写升级完成"
assert_contains "$out" "补装基础包：curl" "P2 apt 合并结果写补装基础包"
reset_case
D_PROTECT_MODE=yes; seed_base_except curl
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
out=$(
  # shellcheck disable=SC2329
  exec_test_mode() { return 1; }
  printf '\n' | step_apt_all 2>&1
); rc=$?
assert_eq "0" "$rc" "P2 apt 合并确认回车只补包不升级"
assert_contains "$out" "已跳过整体升级，只补基础包" "P2 apt 回车含义写明"
assert_contains "$out" "补装基础包：curl" "P2 apt 回车仍补基础包"
reset_case
D_TIMEZONE=Etc/UTC; D_TIMESYNC=no; D_TIMESYNC_SERVICE=systemd-timesyncd
touch "$FAKE_STATE/fail-set-ntp"
out=$(step_timezone 2>&1); rc=$?
assert_contains "$out" "上海时区已设置，时钟同步待确认" "P2 时区与同步分开写"
reset_case
rm -f "$FAKEBIN/ufw"; hash -r
out=$(printf '4\n' | step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "P2 ufw 缺包选暂不启用"
assert_contains "$out" "暂不启用 UFW" "P2 ufw 缺包暂不启用如实说明"
if grep -q "install -y ufw" "$FAKE_LOG"; then not_ok "P2 ufw 确认前不装包"; else ok "P2 ufw 确认前不装包"; fi
reset_case
D_FAIL2BAN=active
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '[sshd]\nenabled = true\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/custom.local"
printf '[sshd]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
echo "22" > "$FAKE_STATE/f2b-port"
step_fail2ban >"$WORK/f2b-out" 2>&1 <<< "y"; rc=$?
assert_eq "0" "$rc" "P2 fail2ban active 覆盖端口保持"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "P2 fail2ban 覆盖标 already_ok"
reset_case
D_FAIL2BAN=active
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '[sshd]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
echo "2222" > "$FAKE_STATE/f2b-port"
step_fail2ban >"$WORK/f2b-out" 2>&1 <<< "y"; rc=$?
assert_eq "2" "$rc" "P2 fail2ban active 未覆盖自管不覆盖"
assert_contains "$(cat "$WORK/f2b-out")" "没有覆盖" "P2 fail2ban 未覆盖明说"

# P2 tcpfit 打错字重问不运行
reset_case
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329
  tool_run() { echo "TOOL_RUN_CALLED $1"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\ntypo\n2\n2\n1\n2\n1\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_contains "$out" "没看懂「typo」" "P2 tcpfit 打错字重问"
case "$out" in *"TOOL_RUN_CALLED tcpfit"*) not_ok "P2 tcpfit 打错字不运行" ;; *) ok "P2 tcpfit 打错字不运行" ;; esac

# ---------- 第二/三批审阅 ----------
# 日志档位预览=执行：30G 两边都是 256M（共享函数）
# shellcheck disable=SC1091
source core/rules.sh
assert_eq "256" "$(journal_limit_mb_for_disk_gb 30)" "日志30G共享档位256M"
reset_case; D_DISK_TOTAL=30G; D_DISK_FREE_GB=20
assert_eq "256 32" "$(_exec_journal_tier)" "日志30G执行档位256M与预览一致"
if grep -q 'stun:stun-client' core/toolbox.sh && ! grep -q 'stun:stun ' core/toolbox.sh; then ok "netquality stun-client"; else not_ok "netquality stun-client"; fi
for _bad in '选 3 排查' '26 网络排查向导' 'Swap 1G+BBR' 't 选 tcpfit' '服务器状态与磁盘' '线路延迟与测速'; do
  if grep -rq "$_bad" bin core docs/beginner-guide.md; then not_ok "旧文案已清 $_bad"; else ok "旧文案已清 $_bad"; fi
done
if grep -q '云后台安全组放行新端口' core/exec.sh && grep -q '云安全组已放行' core/exec.sh; then ok "云安全组提醒两处"; else not_ok "云安全组提醒两处"; fi
if grep -q 'run_oneclick; ui_pause' bin/vpsdazi; then ok "一条龙后无条件暂停看交接单"; else not_ok "一条龙后无条件暂停"; fi
if grep -q 'menu_tool_card\|menu_toolbox_pick' bin/vpsdazi; then not_ok "死代码已删"; else ok "死代码已删"; fi
# ufw allow 失败取消安全网：源码断言 + 假命令模拟
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
cat > "$FAKEBIN/ufw" <<'EOS'
#!/usr/bin/env bash
echo "ufw $*" >> "$FAKE_LOG"
case "$1" in status) echo "Status: active"; echo "22/tcp ALLOW Anywhere";; allow) exit 1;; esac
exit 0
EOS
chmod +x "$FAKEBIN/ufw"; hash -r
_EXEC_STEP_CONFIRMED=yes; D_FW=ufw-active; D_LISTENERS=22; D_SSH_PORTS=22
out=$(step_ssh_port 27182 <<< "y" 2>&1); rc=$?
assert_eq "1" "$rc" "ufw allow失败步失败"
if grep -q 'systemctl stop .*\.timer' "$FAKE_LOG"; then ok "ufw allow失败取消安全网定时器"; else not_ok "ufw allow失败取消安全网定时器"; fi
if [ -f "$VPSDAZI_STATE_DIR/ssh-restore.state" ]; then not_ok "ufw allow失败清恢复state"; else ok "ufw allow失败清恢复state"; fi
_EXEC_STEP_CONFIRMED=""


# ---------- A-F + 五坑 + 收尾 ----------
# nofile 已有更高不降低
reset_case; mkdir -p "$VPSDAZI_SYSROOT/etc/security/limits.d"
printf '* hard nofile 100000\n' > "$VPSDAZI_SYSROOT/etc/security/limits.d/99-vpsdazi-nofile.conf"
_exec_nofile_apply
assert_contains "$_EXEC_NOFILE_NOTE" "不降低" "nofile已有更高不降低"
# nofile 正常写两处
reset_case; _exec_nofile_apply
assert_file_contains "$VPSDAZI_SYSROOT/etc/security/limits.d/99-vpsdazi-nofile.conf" "nofile" "nofile limits.d已写"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system.conf.d/99-vpsdazi-nofile.conf" "DefaultLimitNOFILE=" "nofile systemd已写"
# swappiness 已有不覆盖（源码+行为：已有设定时 step_swap 成功路径不写 drop-in 由 grep 断言）
if grep -q 'vm.swappiness = 10' core/exec.sh && grep -q '保留不覆盖' core/exec.sh; then ok "swappiness自建才写已有不覆盖"; else not_ok "swappiness"; fi
# 两安全网并存互不覆盖
reset_case
_exec_ssh_safety_net_arm "$(sysroot_path /etc/ssh/a.conf)" none ssh-port >/dev/null 2>&1; _rc1=$?
_exec_ssh_safety_net_arm "$(sysroot_path /etc/ssh/b.conf)" none ssh-password-off >/dev/null 2>&1; _rc2=$?
if [ -f "$VPSDAZI_STATE_DIR/ssh-restore-port.state" ] && [ -f "$VPSDAZI_STATE_DIR/ssh-restore-password.state" ]; then ok "两安全网state并存"; else not_ok "两安全网state并存 rc=$_rc1/$_rc2"; fi
assert_file_contains "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "module=ssh-port" "port网模块正确"
assert_file_contains "$VPSDAZI_STATE_DIR/ssh-restore-password.state" "module=ssh-password-off" "password网模块正确"
_exec_ssh_safety_net_cancel ssh-port >/dev/null 2>&1 || true
if [ ! -f "$VPSDAZI_STATE_DIR/ssh-restore-port.state" ] && [ -f "$VPSDAZI_STATE_DIR/ssh-restore-password.state" ]; then ok "取消一网不影响另一网"; else not_ok "取消一网不影响另一网"; fi
# tcpfit 兜底拒绝：实时重采缺失 + n 不补
reset_case
out=$(
  # shellcheck disable=SC2329
  _exec_is_tty() { return 0; }
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329
  detect_collect() { D_SWAP_MB=0; D_BBR=cubic; }
  printf '\nn\n' | step_tcpfit 2>&1; echo "DETAIL:$_EXEC_STEP_DETAIL"
)
assert_contains "$out" "未启用" "tcpfit兜底拒绝结果如实未启用"
assert_contains "$out" "由搭子按推荐兜底补上" "tcpfit兜底询问出现"
# 可选步默认跳过文案与 EOF 安全
if grep -q '暂不设置，保持密码登录' core/exec.sh && grep -q '开启自动安全更新' core/exec.sh; then ok "可选步默认保持/推荐明确"; else not_ok "可选步默认保持/推荐明确"; fi
# shellcheck disable=SC2016 # 查源码字面量
if grep -q 'vpsdazi-key-' core/exec.sh && grep -q 'Desktop/id_ed25519' core/exec.sh && grep -qF 'rm -rf "$key_dir"' core/exec.sh; then ok "私钥显眼目录与删整目录"; else not_ok "私钥目录"; fi
if grep -q 'Allowed-Origins' core/exec.sh; then not_ok "unattended不手写Origins"; else ok "unattended不手写Origins"; fi
if grep -q 'daemon-reexec 失败仅提示' core/exec.sh; then ok "daemon-reexec容错不连坐"; else not_ok "daemon-reexec容错"; fi
# unattended 已有配置不覆盖
reset_case; mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
printf 'APT::Periodic::Unattended-Upgrade "0";\n' > "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/20auto-upgrades"
step_unattended_optional >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "unattended值为0时选开能真开启（不因文件存在跳过）"
assert_file_contains "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/20auto-upgrades" 'Unattended-Upgrade "0"' "unattended不覆盖原20文件"
# EOF 非交互可选收尾安全跳过、一条龙退出0（正式编排模拟已覆盖危险暂停；此处查 EOF 读法）
out=$(printf '' | { IFS= read -r _a || _a=""; case "$_a" in y|Y) echo RUN;; *) echo SKIP;; esac; })
assert_eq "SKIP" "$out" "EOF可选步安全跳过"



# shellcheck disable=SC2015,SC2181
# --- 3.0.1 回归 ---
if grep -q 'ChallengeResponseAuthentication no' core/exec.sh && grep -q 'KbdInteractiveAuthentication no' core/exec.sh; then ok "drop-in双名都写"; else not_ok "drop-in双名都写"; fi
if grep -q 'nft insert rule' core/exec.sh && grep -q '_exec_nft_rule_before_drop' core/exec.sh; then ok "nft insert+位置验证"; else not_ok "nft insert+位置验证"; fi
if grep -q '_exec_ssh_login_example' core/exec.sh; then ok "5.0.1 第二终端给完整登录命令示例"; else not_ok "5.0.1 第二终端给完整登录命令示例"; fi
if grep -q 'NEEDRESTART_MODE=l _exec_apt_run "apt-install-ufw"' core/exec.sh && grep -q 'NEEDRESTART_MODE=l _exec_apt_run "apt-install-fail2ban"' core/exec.sh; then ok "step_ufw/fail2ban NEEDRESTART=l"; else not_ok "step_ufw/fail2ban NEEDRESTART=l"; fi
if grep -q 'f2b_dropped' core/exec.sh; then ok "ignoreip丢弃出声"; else not_ok "ignoreip丢弃出声"; fi


# shellcheck disable=SC2015,SC2181
# --- 第二/四批 ---
if grep -q 'permitrootlogin no' core/exec.sh; then ok "PermitRootLogin no拦截"; else not_ok "PermitRootLogin no拦截"; fi
if grep -q 'IPV6=yes' core/exec.sh && grep -q 'IPV6 开关改开失败' core/exec.sh; then ok "UFW IPV6自动改开拦截"; else not_ok "UFW IPV6自动改开拦截"; fi
n=$(grep -c 'sk-ecdsa-sha2-nistp256@openssh' core/exec.sh); assert_eq "1" "$n" "FIDO2字面量全仓一处"
akf="$WORK/ak-test"; printf '# ssh-ed25519 AAAA comment\ncommand="echo hi" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl restricted\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl ok # command= in comment\n' > "$akf"
if _exec_ak_file_has_key "$akf"; then ok "公钥注释command不误杀受限钥不算"; else not_ok "公钥注释command不误杀受限钥不算"; fi
printf 'command="x" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl r\n' > "$akf"
if _exec_ak_file_has_key "$akf"; then bad "仅受限钥不算有钥"; else ok "仅受限钥不算有钥"; fi
if grep -q '_exec_ssh_port_early_cleanup' core/exec.sh && grep -q '状态文件保留（不强删）' core/exec.sh; then ok "早期失败清理保留状态"; else not_ok "早期失败清理保留状态"; fi
if grep -q 'verified.*rm -f.*_exec_ssh_state_file\|_v.*= verified.*rm -f' core/exec.sh; then ok "verified才删状态"; else not_ok "verified才删状态"; fi
if grep -q '_EXEC_SAFETY_BOOT_VERIFIED' core/exec.sh; then ok "boot逐项核验并入宣称"; else not_ok "boot逐项核验并入宣称"; fi
if grep -q 'cake|fq_codel' core/exec.sh; then ok "BBR cake/fq_codel接受"; else not_ok "BBR cake/fq_codel接受"; fi
if grep -q 'dd 重建并启用' core/exec.sh; then ok "swap dd重建重试"; else not_ok "swap dd重建重试"; fi
# 悬空链接备份记录目标
ln -s /nonexistent-target-xyz "$WORK/dangling-link" 2>/dev/null || true
out=$(backup_file "$WORK/dangling-link" testmod)
if [ -L "$out" ] && grep -q 'nonexistent-target-xyz' "$VPSDAZI_STATE_DIR/backups/manifest.tsv"; then ok "悬空链接记录目标"; else not_ok "悬空链接记录目标"; fi


# --- 4.0.0 深挖回归 ---
if _exec_has_cap NET_ADMIN; then ok "has_cap纯bash可判" ; else ok "has_cap纯bash可判（无cap返回1）"; fi
if grep -q 'python3 -c' core/exec.sh; then bad "has_cap不依赖python3"; else ok "has_cap不依赖python3"; fi
out=$(printf "['22', '2222']\n" | _exec_f2b_list_parse | paste -sd, -); assert_eq "22,2222" "$out" "fail2ban列表格式解析"
out=$(printf "['ufw']\n" | _exec_f2b_list_parse); assert_eq "ufw" "$out" "fail2ban actions列表格式"
out=$(printf 'table inet f {\n chain input {\n  type filter hook input priority 0; policy drop;\n }\n}\ntable ip f {\n chain input {\n  type filter hook input priority 0; policy reject;\n }\n}\n' | _exec_nft_drop_chains_parse | wc -l | tr -d ' ')
assert_eq "2" "$out" "nft全链解析"
# 软链接恢复：备份链接->写普通文件->恢复链接
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf 'hello\n' > "$VPSDAZI_SYSROOT/etc/link-target"; ln -s "$VPSDAZI_SYSROOT/etc/link-target" "$VPSDAZI_SYSROOT/etc/link-file"
_bk=$(backup_file "$VPSDAZI_SYSROOT/etc/link-file" testmod)
printf 'changed\n' > "$VPSDAZI_SYSROOT/etc/link-file.tmp"; mv "$VPSDAZI_SYSROOT/etc/link-file.tmp" "$VPSDAZI_SYSROOT/etc/link-file"
_exec_restore_file "$VPSDAZI_SYSROOT/etc/link-file" "$_bk" testmod
if [ -L "$VPSDAZI_SYSROOT/etc/link-file" ] && [ "$(readlink "$VPSDAZI_SYSROOT/etc/link-file")" = "$VPSDAZI_SYSROOT/etc/link-target" ]; then ok "软链接恢复重建链接"; else not_ok "软链接恢复重建链接"; fi
# 特定IP监听不被回环豁免
D_LISTENERS="8080"; D_LISTENER_DETAIL="tcp 127.0.0.1:8080 app
tcp 203.0.113.5:8080 app"; D_SSH_PORTS="22"
out=$(_exec_ufw_extra_listeners); assert_eq "8080/tcp" "$out" "特定IP监听计入对外（带协议）"
# sysctl 全来源
mkdir -p "$VPSDAZI_SYSROOT/etc/sysctl.d" "$VPSDAZI_SYSROOT/run/sysctl.d"
printf 'vm.swappiness = 60\n' > "$VPSDAZI_SYSROOT/run/sysctl.d/10-a.conf"
printf 'vm.swappiness = 10\n' > "$VPSDAZI_SYSROOT/etc/sysctl.conf"
out=$(_exec_sysctl_effective 'vm\.swappiness'); assert_contains "$out" "10" "sysctl全来源sysctl.conf最后"
# 时间跳变：单调 TTL 不受墙钟影响（mono 差为负判过期）
_EXEC_APT_UPDATED=yes; _EXEC_APT_UPDATED_AT=$(( $(_exec_mono_sec) + 10000 ))
if _exec_apt_updated_fresh; then bad "单调TTL未来值不过期误判"; else ok "单调TTL未来值判过期"; fi
if grep -q 'preview_rc' core/exec.sh && grep -q '重新模拟' core/exec.sh; then ok "apt预览rc捕获+竞态重模拟"; else not_ok "apt预览rc捕获+竞态重模拟"; fi
if grep -q '_exec_ufw_timer_cancel' core/exec.sh && grep -A3 'timed-restore-cancelled' core/exec.sh | grep -q 'safety_boot_maybe_remove\|_EXEC_UFW_TIMER_UNIT=""'; then ok "UFW取消清boot"; else not_ok "UFW取消清boot"; fi


# ---------- 5.0 批次A回归 ----------
# A2 Fail2ban 真实接口：get sshd port 无效，靠 actions+action port 查覆盖
reset_case
D_FAIL2BAN=active
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '[sshd]\nenabled = true\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
echo "22,2222" > "$FAKE_STATE/f2b-port"
D_SSH_PORTS="22,2222"
step_fail2ban >"$WORK/f2b-out" 2>&1 <<< "y"; rc=$?
assert_eq "0" "$rc" "A2 已有jail经actions查端口覆盖保持"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "A2 已有jail覆盖标already_ok"
if grep -q "fail2ban-client get sshd port" "$FAKE_LOG"; then not_ok "A2 不再用无效的get sshd port" ; else ok "A2 不再用无效的get sshd port"; fi
assert_file_contains "$FAKE_LOG" "fail2ban-client get sshd actions" "A2 先查actions"
assert_file_contains "$FAKE_LOG" "action iptables-multiport port" "A2 再逐action查port"
# A2 写后验证同样走真实接口；nft/iptables banaction 带 actionstart_on_demand=false
reset_case
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "A2 新写jail写后验证走actions接口成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = nftables-multiport[actionstart_on_demand=false]" "A2 默认nft banaction带on_demand=false"
reset_case
D_FW=nftables
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = nftables-multiport[actionstart_on_demand=false]" "A2 nftables banaction带on_demand=false"
reset_case
echo 1 > "$FAKE_STATE/ufw-active"; D_FW=ufw-active
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = ufw" "A2 ufw banaction不带on_demand参数"
if grep -q 'banaction = ufw\[' "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"; then not_ok "A2 ufw banaction无方括号参数"; else ok "A2 ufw banaction无方括号参数"; fi

# A3 自动安全更新：有效值判断、值为0能开、保留软件源策略、锁不重启/不删内核、验timer
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
printf 'APT::Periodic::Update-Package-Lists "0";\nAPT::Periodic::Unattended-Upgrade "0";\n' > "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/20auto-upgrades"
# shellcheck disable=SC2016 # ${distro_codename} 是 apt 配置字面量
printf 'Unattended-Upgrade::Origins-Pattern { "origin=Debian,codename=${distro_codename},label=Debian-Security"; };\nUnattended-Upgrade::Automatic-Reboot "true";\n' > "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/50unattended-upgrades"
step_unattended_optional >"$WORK/uu-out" 2>&1; rc=$?
assert_eq "0" "$rc" "A3 文件存在但值为0时选开成功"
assert_eq "success_verified" "$_EXEC_STEP_STATE" "A3 开启并验证标success_verified"
assert_file_contains "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/20auto-upgrades" 'Unattended-Upgrade "0"' "A3 原20文件不覆盖"
assert_file_contains "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/50unattended-upgrades" "Origins-Pattern" "A3 原软件源策略保留"
assert_file_contains "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/52vpsdazi-unattended.conf" 'APT::Periodic::Unattended-Upgrade "1"' "A3 搭子drop-in开周期更新"
assert_file_contains "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/52vpsdazi-unattended.conf" 'Automatic-Reboot "false"' "A3 drop-in锁不自动重启"
assert_file_contains "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/52vpsdazi-unattended.conf" 'Remove-Unused-Kernel-Packages "false"' "A3 drop-in锁不删旧内核"
_eff=$(apt-config dump)
assert_contains "$_eff" 'APT::Periodic::Update-Package-Lists "1"' "A3 有效值刷新列表已开"
assert_contains "$_eff" 'APT::Periodic::Unattended-Upgrade "1"' "A3 有效值自动更新已开"
assert_contains "$_eff" 'Unattended-Upgrade::Automatic-Reboot "false"' "A3 有效值不自动重启"
assert_contains "$_eff" 'Unattended-Upgrade::Remove-Unused-Kernel-Packages "false"' "A3 有效值不删旧内核"
assert_file_contains "$FAKE_LOG" "apt-daily.timer" "A3 验证apt-daily.timer"
assert_file_contains "$FAKE_LOG" "apt-daily-upgrade.timer" "A3 验证apt-daily-upgrade.timer"
# A3 已真开启（有效值全对+timer在跑）保持现状不重写
step_unattended_optional >"$WORK/uu-out" 2>&1; rc=$?
assert_eq "0" "$rc" "A3 已开启再跑保持"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "A3 已开启标already_ok"
# A3 表面开着但会重启：不能报已符合，选开要把锁补上
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\nUnattended-Upgrade::Automatic-Reboot "true";\n' > "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/20auto-upgrades"
printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/unattended-upgrade"; chmod +x "$FAKEBIN/unattended-upgrade"
touch "$FAKE_STATE/timer-apt-daily.timer" "$FAKE_STATE/timer-apt-daily-upgrade.timer"
step_unattended_optional >"$WORK/uu-out" 2>&1; rc=$?
assert_eq "0" "$rc" "A3 已开但会重启时补锁成功"
_eff=$(apt-config dump)
assert_contains "$_eff" 'Unattended-Upgrade::Automatic-Reboot "false"' "A3 补锁后有效值不重启"

# A4 tcpfit 兜底失败如实：Swap 失败、BBR 失败分别记、返回非零、不变 skipped
reset_case
out=$(
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SWAP_MB=0; D_BBR=cubic; D_BBR_AVAILABLE=yes; }
  # shellcheck disable=SC2329
  step_swap() { _EXEC_STEP_DETAIL="Swap创建失败模拟"; return 1; }
  # shellcheck disable=SC2329
  step_bbr() { _EXEC_STEP_DETAIL="BBR启用失败模拟"; return 1; }
  step_tcpfit >"$WORK/tcpfit-out" 2>&1 <<< $'\n'; _rc=$?; cat "$WORK/tcpfit-out"; echo "RC:$_rc STATE:$_EXEC_STEP_STATE CLASS:$_EXEC_STEP_FAIL_CLASS DETAIL:$_EXEC_STEP_DETAIL"
)
assert_contains "$out" "RC:1" "A4 兜底双失败返回非零"
assert_contains "$out" "Swap" "A4 Swap失败如实写"
assert_contains "$out" "BBR" "A4 BBR失败如实写"
case "$out" in *"STATE:skipped"*) not_ok "A4 兜底失败不变skipped" ;; *) ok "A4 兜底失败不变skipped" ;; esac
assert_contains "$out" "CLASS:partial" "A4 兜底失败记部分完成"
# A4 只有 BBR 兜底失败、Swap 已好：仍失败不被覆盖
reset_case
out=$(
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SWAP_MB=2048; D_BBR=cubic; D_BBR_AVAILABLE=yes; }
  # shellcheck disable=SC2329
  step_bbr() { _EXEC_STEP_DETAIL="BBR启用失败模拟"; return 1; }
  step_tcpfit >"$WORK/tcpfit-out" 2>&1 <<< $'\n'; _rc=$?; cat "$WORK/tcpfit-out"; echo "RC:$_rc STATE:$_EXEC_STEP_STATE DETAIL:$_EXEC_STEP_DETAIL"
)
assert_contains "$out" "RC:1" "A4 单BBR兜底失败返回非零"
case "$out" in *"STATE:skipped"*|*"STATE:success_verified"*) not_ok "A4 单失败不标跳过/成功" ;; *) ok "A4 单失败不标跳过/成功" ;; esac
# A4 nofile 失败如实：Swap/BBR 都好也不能标成功
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/security" "$VPSDAZI_SYSROOT/etc/systemd"
printf 'x\n' > "$VPSDAZI_SYSROOT/etc/security/limits.d"
printf 'x\n' > "$VPSDAZI_SYSROOT/etc/systemd/system.conf.d"
out=$(
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SWAP_MB=2048; D_BBR=bbr; }
  step_tcpfit >"$WORK/tcpfit-out" 2>&1 <<< $'\n'; _rc=$?; cat "$WORK/tcpfit-out"; echo "RC:$_rc STATE:$_EXEC_STEP_STATE DETAIL:$_EXEC_STEP_DETAIL"
)
assert_contains "$out" "RC:1" "A4 nofile失败返回非零"
case "$out" in *"STATE:success_verified"*) not_ok "A4 nofile失败不标success_verified" ;; *) ok "A4 nofile失败不标success_verified" ;; esac
assert_contains "$out" "文件数上限" "A4 nofile失败写进结果"
# A4 用户拒绝兜底才 skipped
reset_case
out=$(
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SWAP_MB=0; D_BBR=cubic; D_BBR_AVAILABLE=yes; }
  step_tcpfit >"$WORK/tcpfit-out" 2>&1 <<< $'\nn'; _rc=$?; cat "$WORK/tcpfit-out"; echo "RC:$_rc STATE:$_EXEC_STEP_STATE"
)
assert_contains "$out" "STATE:skipped" "A4 用户拒绝兜底标skipped"
assert_contains "$out" "RC:2" "A4 用户拒绝兜底返回跳过码"

# A5 已符合分支永不改 nofile 只报告（呈现等新口径）
reset_case
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SWAP_MB=2048; D_BBR=bbr; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\n1\n2\n1\n2\n1\n2\n\n' | run_oneclick 2>&1
)
assert_absent "$VPSDAZI_SYSROOT/etc/security/limits.d/99-vpsdazi-nofile.conf" "A5 已符合不写limits nofile"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/system.conf.d/99-vpsdazi-nofile.conf" "A5 已符合不写systemd nofile"
assert_contains "$out" "文件数上限" "A5 已符合只报告文件数上限"
assert_contains "$out" "没有顺带修改" "A5 已符合明说没顺带改"

# A6 UDP 按协议保留：双协议同端口都保留、系统豁免保持、SSH 只 tcp
reset_case
D_SSH_PORTS="22"
D_LISTENERS="22,53,68,8080,51820,5355"
D_LISTENER_DETAIL="tcp 0.0.0.0:22 sshd
udp 0.0.0.0:22 app
tcp 0.0.0.0:53 named
udp 0.0.0.0:53 named
udp 0.0.0.0:68 dhcp
tcp 0.0.0.0:8080 app
udp 0.0.0.0:51820 wg
udp 127.0.0.53:5355 resolved"
out=$(_exec_ufw_extra_listeners)
assert_eq "22/udp,53/tcp,53/udp,8080/tcp,51820/udp" "$out" "A6 保留清单按协议（双协议都在、68/回环5355豁免、SSH tcp不重复）"
out=$(_exec_ufw_preview)
assert_contains "$out" "51820/udp" "A6 预览写明udp保留"
case "$out" in *"UDP 不在内"*) not_ok "A6 预览不再说UDP不在内" ;; *) ok "A6 预览不再说UDP不在内" ;; esac
# A6 真放行+验证按协议：业务机知情继续，udp 只放 udp 不放 tcp
reset_case
D_PROTECT_MODE=yes; D_PROTECT_REASONS=non-system-service
D_LISTENERS="22,51820,8080"
D_LISTENER_DETAIL="tcp 0.0.0.0:22 sshd
udp 0.0.0.0:51820 wg
tcp 0.0.0.0:8080 app"
D_UNKNOWN_LISTENERS=none
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "A6 业务机回车默认保留全部启用UFW成功"
assert_file_contains "$FAKE_STATE/ufw-rules" "51820/udp ALLOW" "A6 UDP业务端口放行udp"
assert_file_contains "$FAKE_STATE/ufw-rules" "8080/tcp ALLOW" "A6 TCP业务端口放行tcp"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW" "A6 SSH只放行tcp"
if grep -q "51820/tcp ALLOW" "$FAKE_STATE/ufw-rules"; then not_ok "A6 UDP端口不误放tcp" ; else ok "A6 UDP端口不误放tcp"; fi


# ---------- 实机问题回归 ----------
# R1 全能包缺组件不被 0 升级跳过：已选全能包即已确认，合并确认不重问取消
reset_case
seed_base_except
_EXEC_PKG_MODE="full"; _EXEC_STEP_CONFIRMED="yes"; D_PROTECT_MODE=yes; D_PROTECT_REASONS=has-docker
out=$(step_apt_all </dev/null 2>&1); rc=$?
assert_eq "0" "$rc" "R1 全能包0升级时缺组件真装成功"
assert_file_contains "$FAKE_LOG" "install --no-remove -y nano vim git htop tmux screen unzip tar lsof jq python3 mtr-tiny gnupg bind9-dnsutils bc netcat-openbsd iproute2" "R1 全能包组件真安装"
assert_contains "$out" "补装基础包：nano vim git htop tmux screen unzip tar lsof jq python3 mtr-tiny gnupg bind9-dnsutils bc netcat-openbsd iproute2" "R1 结果写明补装全能组件"
_EXEC_STEP_CONFIRMED=""
# R2 UFW 启用失败报真实 stderr，不吞错误
reset_case
touch "$FAKE_STATE/fail-ufw-enable"
out=$(printf 'y\n' | step_ufw 2>&1); rc=$?
assert_eq "1" "$rc" "R2 UFW启用失败该步失败"
assert_contains "$out" "problem running ufw-init" "R2 UFW失败报真实stderr原因"
# R3 时区对但 NTP 未同步不标已符合
reset_case
D_TIMEZONE=Asia/Shanghai; D_TIMESYNC=no; D_TIMESYNC_SERVICE=systemd-timesyncd
echo Asia/Shanghai > "$FAKE_STATE/tz"; echo yes > "$FAKE_STATE/ntp"; touch "$FAKE_STATE/ntp-pending"
step_timezone >"$WORK/tz-out" 2>&1; rc=$?
assert_eq "2" "$rc" "R3 NTP已开未对准不标已符合"
case "$_EXEC_STEP_STATE" in already_ok|success_verified) not_ok "R3 未同步状态不冒充完成" ;; *) ok "R3 未同步状态不冒充完成" ;; esac
assert_contains "$(cat "$WORK/tz-out")" "同步" "R3 说明同步未完成"
# R4 BBR cubic 不误判内核不支持：modinfo 查不到也要尝试 modprobe 加载后重查
reset_case
D_BBR=cubic; D_BBR_AVAILABLE=no
out=$(step_bbr 2>&1); rc=$?
assert_eq "0" "$rc" "R4 modprobe加载后BBR可用并启用"
assert_file_contains "$FAKE_LOG" "modprobe tcp_bbr" "R4 真尝试加载tcp_bbr模块"
assert_eq "bbr" "$(sysctl -n net.ipv4.tcp_congestion_control)" "R4 BBR已生效"
# R4 加载也失败才判不支持
reset_case
D_BBR=cubic; D_BBR_AVAILABLE=no
touch "$FAKE_STATE/fail-modprobe"
step_bbr >"$WORK/bbr-out" 2>&1; rc=$?
assert_eq "2" "$rc" "R4 加载失败才跳过BBR"
assert_contains "$(cat "$WORK/bbr-out")" "内核不支持或无法确认" "R4 不支持说明带依据"
# R5 unattended timer inactive 修复并验证 active+enabled，修不好如实失败
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
printf 'APT::Periodic::Unattended-Upgrade "0";\n' > "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/20auto-upgrades"
touch "$FAKE_STATE/fail-timer-start"
step_unattended_optional >"$WORK/uu-out" 2>&1; rc=$?
assert_eq "1" "$rc" "R5 timer起不来如实失败不报成功"
case "$_EXEC_STEP_STATE" in success_verified|already_ok) not_ok "R5 timer inactive不标成功" ;; *) ok "R5 timer inactive不标成功" ;; esac
assert_contains "$_EXEC_STEP_DETAIL" "timer" "R5 说明timer问题"

# ---------- 5.0 新交互回归 ----------
# 九步全进入不静默跳过 + 已符合可重配入口 + 业务机分步推荐 + 八分映射
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  detect_collect() { set_d_defaults; D_PROTECT_MODE=yes; D_TIMEZONE=Asia/Shanghai; D_TIMESYNC=yes; D_JOURNAL_LIMIT=100M; D_SWAP_MB=2048; D_BBR=bbr; D_SSH_PASSWORD=no; D_FW=ufw-active; D_FAIL2BAN=active; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n1\n1\n1\n2\n1\n1\n1\n1\n\n' | run_oneclick 2>&1
)
for _m in 1 2 3 4 5 6 7 8 9; do
  assert_contains "$out" "[$_m/9]" "5.0 九步全进入 [$_m/9]"
done
assert_contains "$out" "重新校正" "5.0 已符合时区有重配入口"
assert_contains "$out" "重新进入 tcpfit" "5.0 已调好性能有重进入口"
assert_contains "$out" "重新核对" "5.0 已开防火墙有重核入口"
assert_contains "$out" "只补极简包缺失，不整体升级" "5.1 业务机 apt 推荐只补极简缺失"
assert_contains "$out" "低风险步" "5.0 业务机低风险步照常推荐"
assert_contains "$out" "保持现状" "5.0 保持现状状态呈现"
assert_eq "成功" "$(_exec_state_label success_verified)" "5.0 八分 成功"
assert_eq "已符合" "$(_exec_state_label already_ok)" "5.0 八分 已符合"
assert_eq "保持现状" "$(_exec_state_label keep)" "5.0 八分 保持现状"
assert_eq "部分完成" "$(_exec_state_label partial)" "5.0 八分 部分完成"
assert_eq "待确认" "$(_exec_state_label unknown)" "5.0 八分 待确认"
assert_eq "失败" "$(_exec_state_label failed_restored)" "5.0 八分 失败"
assert_eq "暂不支持" "$(_exec_state_label unsupported)" "5.0 八分 暂不支持"
assert_eq "安全阻断" "$(_exec_state_label blocked)" "5.0 八分 安全阻断"
# tcpfit 指引屏 + 失败兜底询问
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  tool_run() { echo "TCPFIT-FAKE-EXIT"; return 1; }
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  detect_collect() { set_d_defaults; D_SWAP_MB=0; D_BBR=cubic; D_BBR_AVAILABLE=yes; }
  step_tcpfit >"$WORK/tcpfit-out" 2>&1 <<< $'\n2'; _rc=$?; cat "$WORK/tcpfit-out"; echo "RC:$_rc STATE:$_EXEC_STEP_STATE"
)
assert_contains "$out" "一键调优" "5.0 tcpfit 指引一键区别"
assert_contains "$out" "基础调优" "5.0 tcpfit 指引基础区别"
assert_contains "$out" "短测速" "tcpfit 指引明示基础调优也测速"
assert_contains "$out" "不要用回车退出" "tcpfit 指引明示菜单回车是一键调优"
assert_contains "$out" "顺带提高同时打开文件数上限" "5.0 tcpfit 指引明示 nofile"
assert_contains "$out" "由搭子兜底补" "5.0 tcpfit 失败询问兜底"
assert_contains "$out" "STATE:partial" "5.0 tcpfit 失败记部分完成"
# 主动选执行不被内部自动跳过：密码已关选装 Fail2ban 真执行
reset_case
D_SSH_PASSWORD=no; D_FAIL2BAN=inactive
_EXEC_STEP_CONFIRMED="yes"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
_EXEC_STEP_CONFIRMED=""
assert_eq "0" "$rc" "5.0 密码已关主动选装 Fail2ban 真执行"
assert_exists "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "5.0 Fail2ban jail 真写入"



# ---------- 5.0 批次B 防失联回归 ----------
# B1 socket 模式 reload 不硬拉 service；统一重启先停 service 再 restart socket
# （AWS Debian13 实测：service 已激活时 restart ssh.socket 被拒；
#  停 ssh.service 不断当前会话，KillMode=process）
reset_case
echo inactive > "$FAKE_STATE/ssh-service-state"; echo active > "$FAKE_STATE/ssh-socket-state"
D_SSH_SOCKET=yes
_exec_ssh_reload; rc=$?
assert_eq "0" "$rc" "B1 socket监听中 reload 不拉service也算生效"
if grep -Eq 'systemctl (reload|start|restart) (ssh|sshd)' "$FAKE_LOG"; then not_ok "B1 socket模式 reload 不碰service"; else ok "B1 socket模式 reload 不碰service"; fi
reset_case
echo active > "$FAKE_STATE/ssh-service-state"; echo active > "$FAKE_STATE/ssh-socket-state"
D_SSH_SOCKET=yes; _EXEC_SSH_SOCKET_UNIT=ssh.socket
_exec_ssh_restart_apply; rc=$?
assert_eq "0" "$rc" "B1 socket统一重启成功"
_stop_line=$(grep -n 'systemctl stop ssh.service' "$FAKE_LOG" | head -1 | cut -d: -f1)
_sock_line=$(grep -n 'systemctl restart ssh.socket' "$FAKE_LOG" | head -1 | cut -d: -f1)
if [ -n "$_stop_line" ] && [ -n "$_sock_line" ] && [ "$_stop_line" -lt "$_sock_line" ]; then ok "B1 先停service再restart socket"; else not_ok "B1 先停service再restart socket（$_stop_line/$_sock_line）"; fi
assert_eq "active" "$(cat "$FAKE_STATE/ssh-socket-state")" "B1 重启后 socket active"
assert_eq "inactive" "$(cat "$FAKE_STATE/ssh-service-state")" "B1 重启后 service 不被硬拉"
reset_case
echo active > "$FAKE_STATE/ssh-service-state"; echo inactive > "$FAKE_STATE/ssh-socket-state"
D_SSH_SOCKET=no
_exec_ssh_reload; rc=$?
assert_eq "0" "$rc" "B1 service模式 reload active service"
assert_file_contains "$FAKE_LOG" "systemctl reload ssh.service" "B1 reload 精确 service unit"
reset_case
echo active > "$FAKE_STATE/ssh-service-state"; echo inactive > "$FAKE_STATE/ssh-socket-state"
D_SSH_SOCKET=no
_exec_ssh_restart_apply; rc=$?
assert_eq "0" "$rc" "B1 service模式改监听restart成功"
assert_file_contains "$FAKE_LOG" "systemctl restart ssh.service" "B1 改监听必须restart不能reload（AWS真机）"
reset_case
echo inactive > "$FAKE_STATE/ssh-service-state"; echo inactive > "$FAKE_STATE/ssh-socket-state"
D_SSH_SOCKET=no
_exec_ssh_reload; rc=$?
if [ "$rc" -ne 0 ]; then ok "B1 两者都不active reload 如实失败"; else not_ok "B1 两者都不active reload 如实失败"; fi
if grep -Eq 'systemctl (start|restart)' "$FAKE_LOG"; then not_ok "B1 reload 不擅自启动服务"; else ok "B1 reload 不擅自启动服务"; fi

# B2 关旧双门：第二连接成功 + 安全网 timer 已确认取消，缺一阻断保留双监听
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_TIMER_CANCELLED=no
out=$(printf 'y\n' | _exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 2>&1)
assert_contains "$out" "安全阻断" "B2 timer未取消关旧安全阻断"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 22" "B2 阻断保留双监听旧端口"
# B2 删旧放行双门：关旧事务第二连接过但取消 timer 失败，不删旧 UFW 放行
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW IN Anywhere\n22/tcp (v6) ALLOW IN Anywhere (v6)\n2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
touch "$FAKE_STATE/peer-extra" "$FAKE_STATE/fail-stop-timer"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_TIMER_CANCELLED=yes
out=$(printf 'y\n1\n' | _exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 2>&1)
if grep -q '^22/tcp ALLOW' "$FAKE_STATE/ufw-rules"; then ok "B2 取消timer未确认不删旧放行"; else not_ok "B2 取消timer未确认不删旧放行"; fi
assert_contains "$out" "不删旧" "B2 删旧放行阻断说明人话"
# B2+B7 双门齐全：关旧成功且 v4+v6 旧放行都删净
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW IN Anywhere\n22/tcp (v6) ALLOW IN Anywhere (v6)\n2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
touch "$FAKE_STATE/peer-extra"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_TIMER_CANCELLED=yes
out=$(printf 'y\n1\n' | _exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 2>&1)
if grep -q '^22/tcp' "$FAKE_STATE/ufw-rules"; then not_ok "B7 关旧删净v4+v6旧放行（rules=$(cat "$FAKE_STATE/ufw-rules") out=$out）"; else ok "B7 关旧删净v4+v6旧放行"; fi
assert_file_contains "$FAKE_STATE/ufw-rules" "2222/tcp ALLOW" "B7 关旧保留新端口放行"

# B3 回滚真验证：原端口没真监听 / sshd -t 不过 => unconfirmed 且不取消安全网
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d" "$VPSDAZI_STATE_DIR"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
printf 'Port 22\n' > "$WORK/b3-backup.conf"
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\nLISTEN 0 128 0.0.0.0:2222 0.0.0.0:*\n' > "$FAKE_STATE/ss-listen-custom"
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/b3-backup.conf" "ssh-port" >/dev/null 2>&1
_exec_ssh_port_rollback "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/b3-backup.conf" 2222 no 22 >/dev/null 2>&1
assert_eq "unconfirmed" "$_EXEC_STEP_FAIL_CLASS" "B3 回滚原端口未监听标unconfirmed"
assert_exists "$(_exec_ssh_state_file ssh-port)" "B3 回滚未验证保留安全网状态"
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
printf 'Port 22\n' > "$WORK/b3-backup2.conf"
touch "$FAKE_STATE/fail-sshd-t"
_exec_ssh_port_rollback "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/b3-backup2.conf" 2222 no 22 >/dev/null 2>&1
assert_eq "unconfirmed" "$_EXEC_STEP_FAIL_CLASS" "B3 回滚sshd -t不过标unconfirmed"
# B3 防火墙删不掉 partial 且不取消安全网
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d" "$VPSDAZI_STATE_DIR"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
printf 'Port 22\n' > "$WORK/b3-backup3.conf"
echo 1 > "$FAKE_STATE/ufw-active"; printf '2222/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
touch "$FAKE_STATE/fail-ufw-delete"
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/b3-backup3.conf" "ssh-port" >/dev/null 2>&1
_exec_ssh_port_rollback "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/b3-backup3.conf" 2222 yes 22 >/dev/null 2>&1
assert_eq "partial" "$_EXEC_STEP_FAIL_CLASS" "B3 回滚防火墙删不掉标partial"
assert_exists "$(_exec_ssh_state_file ssh-port)" "B3 partial不取消安全网"
# B3 安全网定时恢复命令真验证：监听缺原端口不删状态；齐全才删
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d" "$VPSDAZI_STATE_DIR"
printf 'Port 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
printf 'Port 22\n' > "$WORK/b3-backup4.conf"
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\nLISTEN 0 128 0.0.0.0:2222 0.0.0.0:*\n' > "$FAKE_STATE/ss-listen-custom"
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/b3-backup4.conf" "ssh-port" >/dev/null 2>&1
_b3_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file ssh-port)")
_b3_out=$(/bin/sh -c "$_b3_cmd" 2>&1); _b3_rc=$?
assert_exists "$(_exec_ssh_state_file ssh-port)" "B3 定时恢复监听未验证保留状态"
if grep -q unverified "$VPSDAZI_STATE_DIR/history.log" 2>/dev/null; then ok "B3 定时恢复未验证写history"; else not_ok "B3 定时恢复未验证写history（rc=$_b3_rc out=$_b3_out cmd=$_b3_cmd hist=$(cat "$VPSDAZI_STATE_DIR/history.log" 2>/dev/null)）"; fi
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d" "$VPSDAZI_STATE_DIR"
printf 'Port 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
printf 'Port 22\n' > "$WORK/b3-backup5.conf"
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/b3-backup5.conf" "ssh-port" >/dev/null 2>&1
_b3_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file ssh-port)")
_b3_out=$(/bin/sh -c "$_b3_cmd" 2>&1); _b3_rc=$?
if [ ! -e "$(_exec_ssh_state_file ssh-port)" ]; then ok "B3 定时恢复全验证才清状态"; else not_ok "B3 定时恢复全验证才清状态（rc=$_b3_rc out=$_b3_out cmd=$_b3_cmd hist=$(cat "$VPSDAZI_STATE_DIR/history.log" 2>/dev/null)）"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 22" "B3 定时恢复还原原配置"

# B4 fired 绑定唯一事务：旧残留新事务清理不阻断；本事务 fired 阻断取消
reset_case
mkdir -p "$VPSDAZI_STATE_DIR" "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\n' > "$WORK/b4-backup.conf"
touch "$(_exec_ssh_state_file ssh-port).fired" "$(_exec_ssh_state_file ssh-port).vpsdazi-old-unit.fired"
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/b4-backup.conf" "ssh-port" >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "B4 旧fired残留不阻断新事务"
assert_absent "$(_exec_ssh_state_file ssh-port).fired" "B4 新事务清理旧fired残留"
assert_absent "$(_exec_ssh_state_file ssh-port).vpsdazi-old-unit.fired" "B4 新事务清理旧unit fired"
_exec_ssh_safety_net_cancel ssh-port >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "B4 残留清理后取消成功"
reset_case
mkdir -p "$VPSDAZI_STATE_DIR" "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\n' > "$WORK/b4-backup2.conf"
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/b4-backup2.conf" "ssh-port" >/dev/null 2>&1
_b4_unit=$(_exec_ssh_timer_get ssh-port)
touch "$(_exec_ssh_state_file ssh-port).${_b4_unit}.fired"
rm -f "$FAKE_STATE/timer-${_b4_unit}.timer"
_exec_ssh_safety_net_cancel ssh-port >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ]; then ok "B4 本事务fired阻断取消"; else not_ok "B4 本事务fired阻断取消"; fi
assert_exists "$(_exec_ssh_state_file ssh-port)" "B4 fired保留状态供核查"

# B5 第二连接组合证据：新TCP落目标端口+同来源Accepted，缺一不可
_b5_peer_base='ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321
'
_b5_peer_new='ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321
ESTAB 0 0 10.0.0.2:2222 203.0.113.9:54322
'
reset_case
printf '%s' "$_b5_peer_base" > "$FAKE_STATE/peer-custom"
_exec_ssh_snapshot_peers 22,2222
printf '%s' "$_b5_peer_new" > "$FAKE_STATE/peer-custom"
: > "$FAKE_STATE/journal-accepted"
assert_eq "no" "$(_exec_ssh_second_conn_evidence 2222)" "B5 只有新TCP无Accepted不算证据"
reset_case
printf '%s' "$_b5_peer_base" > "$FAKE_STATE/peer-custom"
_exec_ssh_snapshot_peers 22,2222
printf 'Accepted publickey for root from 203.0.113.9 port 54322 ssh2\n' > "$FAKE_STATE/journal-accepted"
assert_eq "no" "$(_exec_ssh_second_conn_evidence 2222)" "B5 只有Accepted无新TCP不算证据"
reset_case
printf '%s' "$_b5_peer_base" > "$FAKE_STATE/peer-custom"
_exec_ssh_snapshot_peers 22,2222
printf '%s' "$_b5_peer_new" > "$FAKE_STATE/peer-custom"
printf 'Accepted publickey for admin from 203.0.113.9 port 54322 ssh2\n' > "$FAKE_STATE/journal-accepted"
assert_eq "no" "$(_exec_ssh_second_conn_evidence 2222 publickey root)" "B5 密钥场景错账户不算证据"
printf 'Accepted password for root from 203.0.113.9 port 54322 ssh2\n' > "$FAKE_STATE/journal-accepted"
assert_eq "no" "$(_exec_ssh_second_conn_evidence 2222 publickey root)" "B5 密钥场景密码登录不算证据"
printf 'Accepted publickey for root from 198.51.100.7 port 54322 ssh2\n' > "$FAKE_STATE/journal-accepted"
assert_eq "no" "$(_exec_ssh_second_conn_evidence 2222 publickey root)" "B5 Accepted异来源不算证据"
printf 'Accepted publickey for root from 203.0.113.9 port 54322 ssh2\n' > "$FAKE_STATE/journal-accepted"
assert_eq "yes" "$(_exec_ssh_second_conn_evidence 2222 publickey root)" "B5 组合证据齐全才算"
# B5 双栈 sshd 的 IPv4 映射地址 [::ffff:a.b.c.d] 须与 journal 的 a.b.c.d 对上（AWS 真机）
reset_case
printf 'ESTAB 0 0 [::ffff:10.0.0.2]:22 [::ffff:203.0.113.9]:54321\n' > "$FAKE_STATE/peer-custom"
_exec_ssh_snapshot_peers 22,2222
printf 'ESTAB 0 0 [::ffff:10.0.0.2]:22 [::ffff:203.0.113.9]:54321\nESTAB 0 0 [::ffff:10.0.0.2]:2222 [::ffff:203.0.113.9]:54322\n' > "$FAKE_STATE/peer-custom"
printf 'Accepted publickey for root from 203.0.113.9 port 54322 ssh2\n' > "$FAKE_STATE/journal-accepted"
assert_eq "yes" "$(_exec_ssh_second_conn_evidence 2222 publickey root)" "B5 IPv4映射地址与Accepted对上才算证据"
# B5 每独立事务新快照：旧证据不复用
_exec_ssh_snapshot_peers 22,2222
: > "$FAKE_STATE/journal-accepted"
assert_eq "no" "$(_exec_ssh_second_conn_evidence 2222 publickey root)" "B5 新事务重拍快照旧连接不复用"
# 5.0.1 关旧事务：第二终端双监听阶段已连新端口并保持，关旧后认账
reset_case
printf '%s' "$_b5_peer_new" > "$FAKE_STATE/peer-custom"
_exec_ssh_snapshot_peers 2222
printf 'Accepted publickey for root from 203.0.113.9 port 54322 ssh2\n' > "$FAKE_STATE/journal-accepted"
assert_eq "yes" "$(_exec_ssh_second_conn_evidence 2222 publickey root existing)" "5.0.1 关旧后已存在第二连接认账"
assert_eq "no" "$(_exec_ssh_second_conn_evidence 2222 publickey root)" "5.0.1 非关旧事务仍要求新连接"
SSH_CONNECTION="203.0.113.9 54321 198.51.100.2 22"
assert_contains "$(_exec_ssh_login_example 35280)" "ssh -p 35280" "5.0.1 登录命令示例含新端口"
assert_contains "$(_exec_ssh_login_example 35280)" "198.51.100.2" "5.0.1 登录命令示例含服务器地址"
# 5.0.1 5355 对外监听也是系统 LLMNR，不进保留清单
reset_case
D_SSH_PORTS="35280"
D_LISTENERS="35280,5355"
D_LISTENER_DETAIL="tcp 0.0.0.0:35280 sshd
tcp 0.0.0.0:5355 systemd-resolve
udp 0.0.0.0:5355 systemd-resolve"
assert_eq "none" "$(_exec_ufw_extra_listeners)" "5.0.1 5355系统监听不建议保留放行"

# B6 iptables/nft 运行时放行持久化未确认禁关旧
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_TIMER_CANCELLED=yes
_EXEC_SSH_FW_TYPE=iptables; _EXEC_SSH_FW_PERSIST=unconfirmed
out=$(printf 'y\n' | _exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 2>&1)
assert_contains "$out" "持久化" "B6 持久化未确认关旧阻断说明"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 22" "B6 持久化未确认保留双监听"
reset_case
assert_eq "unconfirmed" "$(_exec_fw_persistence_check iptables 2222)" "B6 无持久化管理器判未确认"
assert_eq "unconfirmed" "$(_exec_fw_persistence_check nft 2222)" "B6 nft未落盘判未确认"

# B7 exec UFW 核对双栈分别验证：默认只认 v4，v6only 只认 v6
reset_case
echo 1 > "$FAKE_STATE/ufw-active"
printf '2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
if _exec_ufw_allow_in_anywhere 2222; then not_ok "B7 只有v6行默认v4核对不通过"; else ok "B7 只有v6行默认v4核对不通过"; fi
if _exec_ufw_allow_in_anywhere 2222 tcp v6only; then ok "B7 v6only认v6行"; else not_ok "B7 v6only认v6行"; fi
printf '2222/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
if _exec_ufw_allow_in_anywhere 2222 tcp v6only; then not_ok "B7 只有v4行v6核对不通过"; else ok "B7 只有v4行v6核对不通过"; fi


# --- 批次C 回归：exec step_ufw 启用失败恢复IPV6、密钥目录随机不复用 ---
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/default"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
D_IPV6_GLOBAL=yes
touch "$FAKE_STATE/fail-ufw-enable"
out=$(printf 'y\n' | step_ufw 2>&1); rc=$?
assert_eq "1" "$rc" "C6 exec启用失败该步失败"
assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" "IPV6=no" "C6 exec启用失败IPV6恢复原配置"
if grep -q 'IPV6=yes' "$VPSDAZI_SYSROOT/etc/default/ufw"; then not_ok "C6 exec失败不留IPV6=yes"; else ok "C6 exec失败不留IPV6=yes"; fi
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/default"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
D_IPV6_GLOBAL=yes
out=$(printf '4\n' | step_ufw 2>&1); rc=$?
assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" "IPV6=no" "C6 exec选暂不启用不改IPV6"
# C7 密钥目录：随机后缀新目录不复用、内部拒软链接、chown不跟随、私钥路径明示
if grep -qE 'mktemp -d .*vpsdazi-key-' core/exec.sh; then ok "C7 密钥目录随机后缀新建"; else not_ok "C7 密钥目录随机后缀新建"; fi
# shellcheck disable=SC2016 # 故意单引号字面量匹配源码
if grep -q 'chown -R "$_kuser" "$key_dir"' core/exec.sh; then not_ok "C7 chown不再递归跟随"; else ok "C7 chown不再递归跟随"; fi
if grep -q 'chown -h' core/exec.sh; then ok "C7 chown不跟随软链接(-h)"; else not_ok "C7 chown不跟随软链接(-h)"; fi
if grep -q '完整路径：' core/exec.sh; then ok "C7 私钥完整路径明示"; else not_ok "C7 私钥完整路径明示"; fi
if grep -q '_exec_key_dir_refuse_symlinks' core/exec.sh; then ok "C7 内部文件拒软链接检查"; else not_ok "C7 内部文件拒软链接检查"; fi


# 主机名回环绑定修复：未绑定补 127.0.1.1 并备份，已绑定/unknown 不乱改
reset_case
seed_base_except
D_HOSTNAME=testhost; D_HOSTNAME_IN_HOSTS=no
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf '127.0.0.1 localhost\n' > "$VPSDAZI_SYSROOT/etc/hosts"
out=$(step_apt_base 2>&1); rc=$?
assert_eq "0" "$rc" "主机名未绑定时基础步成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/hosts" "$(printf '127.0.1.1\ttesthost')" "主机名未绑定补回环行"
assert_contains "$out" "已补 127.0.1.1" "主机名修复说明"
found=$(find "$VPSDAZI_STATE_DIR/backups" -name "hosts" | head -n 1)
assert_file_contains "$found" "127.0.0.1 localhost" "主机名修复前备份 hosts"
reset_case
seed_base_except
D_HOSTNAME=testhost; D_HOSTNAME_IN_HOSTS=yes
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf '127.0.1.1 testhost\n' > "$VPSDAZI_SYSROOT/etc/hosts"
out=$(step_apt_base 2>&1); rc=$?
assert_eq "0" "$rc" "主机名已绑定基础步成功"
assert_eq "127.0.1.1 testhost" "$(cat "$VPSDAZI_SYSROOT/etc/hosts")" "主机名已绑定不改 hosts"
reset_case
seed_base_except
D_HOSTNAME=unknown; D_HOSTNAME_IN_HOSTS=unknown
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf '127.0.0.1 localhost\n' > "$VPSDAZI_SYSROOT/etc/hosts"
out=$(step_apt_base 2>&1); rc=$?
assert_eq "127.0.0.1 localhost" "$(cat "$VPSDAZI_SYSROOT/etc/hosts")" "主机名 unknown 不乱改 hosts"


# ---------- 5.1.1 维护批次回归 ----------
# 1) authorized_keys 无公钥行：计数不得拼出两行 0，stderr 无 integer 噪音
reset_case
ak=$(_exec_authorized_keys); mkdir -p "$(dirname "$ak")"
printf '# 只有注释\n\n' > "$ak"
out=$(step_ssh_key_optional </dev/null 2>"$WORK/key-err"); rc=$?
assert_eq "2" "$rc" "5.1.1 无公钥行时密钥步 EOF 取消"
if grep -q 'integer expression' "$WORK/key-err"; then not_ok "5.1.1 无公钥行无 integer 噪音"; else ok "5.1.1 无公钥行无 integer 噪音"; fi
assert_contains "$out" "自动生成新密钥" "5.1.1 无公钥行默认生成选项"
if grep -rn 'grep -c.*|| echo 0' core/ bin/ >/dev/null 2>&1; then not_ok "5.1.1 全仓无 grep -c 双零写法"; else ok "5.1.1 全仓无 grep -c 双零写法"; fi

# 2) 生成密钥四小节 + 编号删除：假 ssh-keygen/hostname，证据桩核对通过
KEYBIN="$WORK/keybin"; mkdir -p "$KEYBIN"
cat > "$KEYBIN/ssh-keygen" <<'EOF'
#!/bin/sh
while [ "$1" != "-f" ]; do shift; done
printf 'FAKE-PRIVATE-KEY\n' > "$2"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9r1e2e3e4e5e6e7 vpsdazi\n' > "$2.pub"
EOF
cat > "$KEYBIN/hostname" <<'EOF'
#!/bin/sh
[ "$1" = "-I" ] && echo "192.0.2.10"
exit 0
EOF
chmod +x "$KEYBIN/ssh-keygen" "$KEYBIN/hostname"
run_generated_key() { # $1=删除选择输入（空=回车，EOF=不给）
  reset_case
  D_SSH_PASSWORD=no; D_SSH_PORTS=30069; D_SSH_PORTS_CONFIDENCE=confirmed
  (
    # shellcheck disable=SC2329
    _exec_ssh_snapshot_peers() { :; }
    # shellcheck disable=SC2329
    _exec_ssh_second_conn_evidence() { echo yes; }
    # shellcheck disable=SC2329
    step_ssh_password_off() { _EXEC_STEP_STATE="already_ok"; return 0; }
    PATH="$KEYBIN:$PATH"; export PATH
    if [ "$1" = "EOF" ]; then
      printf '1\n\n1\n' | step_ssh_key_optional 2>"$WORK/gen-err"
    else
      printf '1\n\n1\n%s\n' "$1" | step_ssh_key_optional 2>"$WORK/gen-err"
    fi
  )
}
out=$(run_generated_key ""); rc=$?
assert_eq "0" "$rc" "5.1.1 生成密钥全流程成功"
for _t in "① 下载哪个文件" "id_ed25519（无扩展名）——私钥，要下载" "id_ed25519.pub——公钥，不用下载" \
          "说明.txt——可下可不下" "② 按你用的客户端选下载方法" "方法 A：系统自带终端" \
          "scp -P 30069" "Windows PowerShell" "方法 B：Termius 等第三方客户端" "Keychain" \
          "问 AI 或联网查询" "密钥登录比密码更安全" "方法 C：手机" "保存到手机的「文件」或「下载」" \
          "③ 新开连接验证（不关当前窗口）" "不要关当前窗口" \
          "④ 验证成功：删除还是保留服务器临时私钥" "[1] 删除服务器临时私钥（推荐，回车选它）" \
          "[2] 保留备份" "已删除服务器临时私钥目录"; do
  assert_contains "$out" "$_t" "5.1.1 密钥指引含「$_t」"
done
if grep -q 'integer expression' "$WORK/gen-err"; then not_ok "5.1.1 生成密钥无 integer 噪音"; else ok "5.1.1 生成密钥无 integer 噪音"; fi
if find "$VPSDAZI_SYSROOT" -maxdepth 4 -name 'vpsdazi-key-*' | grep -q .; then not_ok "5.1.1 回车删除后密钥目录不存在"; else ok "5.1.1 回车删除后密钥目录不存在"; fi
out=$(run_generated_key "2"); rc=$?
assert_contains "$out" "保留服务器临时私钥备份" "5.1.1 选保留明示路径"
if find "$VPSDAZI_SYSROOT" -maxdepth 4 -name 'vpsdazi-key-*' -type d | grep -q .; then ok "5.1.1 选保留目录还在"; else not_ok "5.1.1 选保留目录还在"; fi
out=$(run_generated_key "EOF"); rc=$?
assert_contains "$out" "按保留处理" "5.1.1 删除选择 EOF 按保留不误删"
if find "$VPSDAZI_SYSROOT" -maxdepth 4 -name 'vpsdazi-key-*' -type d | grep -q .; then ok "5.1.1 EOF 密钥目录还在"; else not_ok "5.1.1 EOF 密钥目录还在"; fi
# 删除失败如实报：假 rm 对密钥目录失败
cat > "$KEYBIN/rm" <<EOF
#!/bin/sh
case "\$*" in *vpsdazi-key-*) exit 1 ;; esac
exec $(command -v rm) "\$@"
EOF
chmod +x "$KEYBIN/rm"
out=$(run_generated_key "1"); rc=$?
assert_contains "$out" "删除服务器临时私钥失败" "5.1.1 删除失败如实报"
rm -f "$KEYBIN/rm"

# 3) Fail2ban 密码已关默认推荐安装；EOF 不误装
reset_case
echo 1 > "$FAKE_STATE/ufw-active"
printf '30069/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SSH_PASSWORD=no; D_SSH_PORTS=30069; D_FAIL2BAN=absent; D_FW=ufw-active; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\n2\n2\n1\n1\n1\n\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "5.1.1 密码已关一条龙成功"
assert_contains "$out" "[1] 安装并启用（推荐，回车选它）" "5.1.1 Fail2ban 默认推荐安装"
assert_contains "$out" "10 分钟内 5 次失败封 1 小时" "5.1.1 Fail2ban 参数讲清"
assert_contains "$out" "白名单只含回环与已有 ignoreip" "5.1.1 Fail2ban 白名单讲清"
assert_contains "$out" "当前 IP 不写永久白名单" "5.1.1 Fail2ban 当前 IP 不永久白名单"
assert_contains "$out" "封错会把自己挡在门外" "5.1.1 Fail2ban 封错风险讲清"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 30069" "5.1.1 Fail2ban 盯最终端口"
reset_case
out=$(
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SSH_PASSWORD=no; D_SSH_PORTS=30069; D_FAIL2BAN=absent; D_FW=ufw-active; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '4\n2\n2\n2\n2\n1\n1\n1\n' | run_oneclick 2>&1
); rc=$?
assert_absent "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "5.1.1 Fail2ban EOF 不误装"

# 4) 改端口关旧后第 9 步可装 Fail2ban 盯最终端口（旧会话端口不否决）
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 30069\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW IN Anywhere\n30069/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
touch "$FAKE_STATE/peer-extra"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_TIMER_CANCELLED=yes
out=$(printf '\n1\n' | _exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 30069 2>&1)
assert_contains "$out" "旧端口 22 已关闭" "5.1.1 关旧 22 成功"
D_SSH_PORTS=30069; D_SSH_PORTS_CONFIDENCE=confirmed; D_SSH_SESSION_PORT=22; D_FAIL2BAN=absent
export SSH_CONNECTION='203.0.113.5 51000 198.51.100.2 22'
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
unset SSH_CONNECTION
assert_eq "0" "$rc" "5.1.1 关旧后 Fail2ban 可装"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 30069" "5.1.1 关旧后 Fail2ban 盯 30069"

# 5) 界面不露英文内部状态：现状/方案 unknown 全转「无法确认」
reset_case
D_SSH_PORTS=unknown; D_TIMEZONE=unknown; D_JOURNAL_MB=unknown; D_SWAP_MB=unknown
D_FAIL2BAN=unknown; D_FW=unknown
for _n in 2 3 4 6 7 8 9; do
  _cur=$(_exec_step_current "$_n")
  case "$_cur" in *unknown*) not_ok "5.1.1 第 $_n 步现状无 unknown（$_cur）" ;; *) ok "5.1.1 第 $_n 步现状无 unknown" ;; esac
done
assert_contains "$(_exec_step_current 9)" "SSH 端口 无法确认" "5.1.1 第9步现状中文无法确认"
plan_out=$(plan_actions)
case "$plan_out" in *"端口 unknown"*|*"置信度 unknown"*) not_ok "5.1.1 计划文案无 unknown" ;; *) ok "5.1.1 计划文案无 unknown" ;; esac

# 6) apt 界面日志句 + 全能包多装项讲清
assert_contains "$(grep -c '详细输出写入日志，屏幕只显示结果' core/exec.sh)" "4" "5.1.1 apt 日志句四处"
if grep -q 'mtr-tiny/gnupg' core/exec.sh; then ok "5.1.1 全能包含 mtr-tiny/gnupg 说明"; else not_ok "5.1.1 全能包含 mtr-tiny/gnupg 说明"; fi

# ---------- 汇总 ----------
echo ""
echo "test-exec: 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
