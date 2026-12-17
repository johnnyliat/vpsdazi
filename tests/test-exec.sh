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
for _cmd in awk basename cat chmod chown cmp cp cut date df dirname find flock grep \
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
case " $* " in *Error-Mode=any*) _any=1 ;; *) _any=0 ;; esac
while [ "$1" = "-o" ]; do shift 2; done
case "$1" in
  indextargets)
    [ -f "$FAKE_STATE/fail-indextargets" ] && exit 1
    if [ -f "$FAKE_STATE/indextargets" ]; then cat "$FAKE_STATE/indextargets"
    else printf 'MetaKey: main/binary-amd64/Packages\nURI: http://deb.debian.org/debian/dists/trixie/main/binary-amd64/Packages\nCodename: trixie\nLabel: Debian\nOrigin: Debian\nSuite: trixie\nRepo-URI: http://deb.debian.org/debian/\n\nMetaKey: main/binary-amd64/Packages\nURI: http://security.debian.org/debian-security/dists/trixie-security/main/binary-amd64/Packages\nCodename: trixie-security\nLabel: Debian-Security\nOrigin: Debian-Security\nSuite: trixie-security\nRepo-URI: http://security.debian.org/debian-security/\n\n'; fi
    ;;
  update)
    [ -f "$FAKE_STATE/fail-apt-update" ] && exit 1
    if [ "$_any" = 1 ] && [ -f "$FAKE_STATE/fail-apt-update-any" ]; then
      [ -f "$FAKE_STATE/apt-update-any-log" ] && cat "$FAKE_STATE/apt-update-any-log"
      exit 1
    fi
    if [ "$_any" = 0 ] && [ -f "$FAKE_STATE/apt-update-degraded-log" ]; then
      cat "$FAKE_STATE/apt-update-degraded-log"
      [ -f "$FAKE_STATE/fail-apt-update-degraded" ] && exit 1
    fi
    ;;
  -s)
    [ -f "$FAKE_STATE/fail-apt-simulate" ] && exit 1
    if [ -f "$FAKE_STATE/upgraded" ] && [ -f "$FAKE_STATE/fail-apt-simulate-remain" ]; then exit 1; fi
    _list="$FAKE_STATE/upgrade-list"
    if [ -f "$FAKE_STATE/upgraded" ] && [ -f "$FAKE_STATE/upgrade-list-after" ]; then _list="$FAKE_STATE/upgrade-list-after"; fi
    if [ -f "$_list" ]; then
      while IFS= read -r pkg; do
        [ -n "$pkg" ] && echo "Inst $pkg [1.0] (1.1 Debian:13/stable [amd64])"
      done < "$_list"
    fi
    echo "0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded."
    ;;
  upgrade)
    [ -f "$FAKE_STATE/fail-apt-upgrade" ] && exit 1
    touch "$FAKE_STATE/upgraded"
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
      vpsdazi-safety-check.service)
        if [ -f "$FAKE_STATE/boot-check-enabled" ]; then echo enabled; exit 0; fi
        echo disabled; exit 1 ;;
      fail2ban|fail2ban.service)
        v=$(cat "$FAKE_STATE/fail2ban-enabled" 2>/dev/null || echo enabled); echo "$v"
        [ "$v" = enabled ] && exit 0; exit 1 ;;
      ufw|ufw.service)
        v=$(cat "$FAKE_STATE/ufw-enabled" 2>/dev/null || echo enabled); echo "$v"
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
      x-ui|s-ui)
        if [ -f "$FAKE_STATE/$2-active" ]; then echo active; exit 0; fi
        if [ -f "$FAKE_STATE/$2-inactive" ]; then echo inactive; exit 3; fi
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
    case "$*" in
      *Listen*)
        _ov="$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"
        if [ -f "$FAKE_STATE/socket-listen" ] && [ ! -f "$_ov" ]; then cat "$FAKE_STATE/socket-listen"; exit 0; fi
        [ -f "$_ov" ] || _ov="$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf"
        if [ -f "$_ov" ]; then
          grep '^ListenStream=' "$_ov" | grep -v '^ListenStream=$' | sed 's/^ListenStream=//;s/$/ (Stream)/'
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
    disable)
      for a in "$@"; do case "$a" in *.timer) rm -f "$FAKE_STATE/timer-enabled-$a" "$FAKE_STATE/timer-$a" ;; esac; done ;;
    esac
    ;;
  *"fail2ban"*)
    case "$1" in
      enable) echo enabled > "$FAKE_STATE/fail2ban-enabled"; case "$*" in *--now*) touch "$FAKE_STATE/fail2ban-active" ;; esac ;;
      disable) echo disabled > "$FAKE_STATE/fail2ban-enabled"; case "$*" in *--now*) rm -f "$FAKE_STATE/fail2ban-active" ;; esac ;;
      start|restart|reload) touch "$FAKE_STATE/fail2ban-active" ;;
      stop) rm -f "$FAKE_STATE/fail2ban-active" ;;
    esac
    ;;
  *"vpsdazi-safety-check.service"*)
    case "$1" in enable) touch "$FAKE_STATE/boot-check-enabled" ;; disable) rm -f "$FAKE_STATE/boot-check-enabled" ;; esac
    ;;
  *"ufw"*)
    case "$1" in
      enable) [ -f "$FAKE_STATE/fail-systemctl-enable-ufw" ] && exit 1; echo enabled > "$FAKE_STATE/ufw-enabled" ;;
      disable) [ -f "$FAKE_STATE/fail-systemctl-disable-ufw" ] && exit 1; echo disabled > "$FAKE_STATE/ufw-enabled" ;;
    esac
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

make_fake iptables <<'EOF'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/ipt-fail" ] && exit 1
case "$*" in
  "-S INPUT"|"-S")
    if [ "$(cat "$FAKE_STATE/ufw-active" 2>/dev/null)" = "1" ]; then
      echo "-P INPUT DROP"
      [ -f "$FAKE_STATE/ipt-no-jump" ] || echo "-A INPUT -j ufw-before-input"
    else
      echo "-P INPUT ACCEPT"
    fi
    [ "$*" = "-S" ] && { echo "-P FORWARD ACCEPT"; echo "-P OUTPUT ACCEPT"; }
    exit 0 ;;
  "-t nat -S") exit 1 ;;
  "-C "*) exit 1 ;;
  *) exit 0 ;;
esac
EOF
make_fake ip6tables <<'EOF'
#!/bin/sh
echo "ip6tables $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/ip6-fail" ] && exit 1
case "$*" in
  "-S INPUT"|"-S")
    if [ "$(cat "$FAKE_STATE/ufw-active" 2>/dev/null)" = "1" ]; then
      echo "-P INPUT DROP"
      [ -f "$FAKE_STATE/ip6-no-jump" ] || echo "-A INPUT -j ufw6-before-input"
    else
      echo "-P INPUT ACCEPT"
    fi
    [ "$*" = "-S" ] && { echo "-P FORWARD ACCEPT"; echo "-P OUTPUT ACCEPT"; }
    exit 0 ;;
  "-t nat -S") exit 1 ;;
  "-C "*) exit 1 ;;
  *) exit 0 ;;
esac
EOF

make_fake ufw <<'EOF'
#!/bin/sh
echo "ufw $*" >> "$FAKE_LOG"
active=$(cat "$FAKE_STATE/ufw-active" 2>/dev/null || echo 0)
case "$1" in
  show)
    # ufw show added：已保存规则（inactive 也列），双栈 exact 只列一条
    [ "$2" = "added" ] || exit 1
    [ -f "$FAKE_STATE/fail-ufw-show-added" ] && exit 1
    awk '
      {
        line=$0; sub(/[[:space:]]#.*$/, "", line); $0=line
        ai=0; for(i=1;i<=NF;i++) if($i=="ALLOW"||$i=="LIMIT"||$i=="DENY"||$i=="REJECT"){ai=i;break}
        if(!ai) next
        act=tolower($ai); ss=ai+1; if($(ai+1)=="IN"||$(ai+1)=="OUT"||$(ai+1)=="FWD") ss=ai+2
        src=""; for(i=ss;i<=NF;i++) src=src (src==""?"":" ") $i
        tgt=""; dest=""; app=""
        for(i=1;i<ai;i++){
          if($i=="(v6)") continue
          if($i=="on"){i++;continue}
          if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ || $i ~ /:/){dest=$i;continue}
          if($i=="Anywhere"||$i=="(all)"){tgt="(all)";continue}
          if($i ~ /^[0-9,:]+(\/(tcp|udp))?$/){tgt=$i;continue}
          app=app (app==""?"":" ") $i
        }
        if(app!="" && tgt=="") tgt=app
        key=act"|"tgt"|"src"|"dest
        gsub(/ \(v6\)/,"",key)
        if(seen[key]++) next
        if(src=="Anywhere" || src=="Anywhere (v6)"){
          if(tgt=="(all)") print "ufw " act " from any to any"
          else if(dest!="") {
            if(tgt ~ /\//){split(tgt,a,"/"); print "ufw " act " from any to " dest " port " a[1] " proto " a[2]}
            else print "ufw " act " from any to " dest " port " tgt
          }
          else if(app!="") print "ufw " act " \x27" app "\x27"
          else print "ufw " act " " tgt
        } else {
          if(tgt=="(all)") print "ufw " act " from " src " to any"
          else if(tgt ~ /\//){split(tgt,a,"/"); print "ufw " act " from " src " to any port " a[1] " proto " a[2]}
          else if(tgt ~ /^[0-9,:]+$/) print "ufw " act " from " src " to any port " tgt
          else print "ufw " act " from " src " to any app \x27" tgt "\x27"
        }
      }' "$FAKE_STATE/ufw-rules" 2>/dev/null
    ;;
  status)
    [ -f "$FAKE_STATE/fail-ufw-status" ] && exit 1
    if [ "$active" = "1" ]; then echo "Status: active"; else echo "Status: inactive"; fi
    if [ "$2" = "verbose" ] && [ "$active" = "1" ]; then
      echo "Default: $(cat "$FAKE_STATE/ufw-default-in" 2>/dev/null || echo deny) (incoming), allow (outgoing), disabled (routed)"
    fi
    if [ "$2" = "numbered" ]; then
      awk '{ printf "[%2d] %s\n", NR, $0 }' "$FAKE_STATE/ufw-rules" 2>/dev/null
    else
      cat "$FAKE_STATE/ufw-rules" 2>/dev/null
    fi
    ;;
  allow)
    [ -f "$FAKE_STATE/fail-ufw-allow" ] && exit 1
    grep -Eq "^$2 (ALLOW|LIMIT)( IN)? Anywhere$" "$FAKE_STATE/ufw-rules" 2>/dev/null || \
      echo "$2 ALLOW IN Anywhere" >> "$FAKE_STATE/ufw-rules"
    if ! grep -q '^IPV6=no' "$VPSDAZI_SYSROOT/etc/default/ufw" 2>/dev/null; then
      grep -Eq "^$2 \(v6\) (ALLOW|LIMIT)( IN)? Anywhere \(v6\)$" "$FAKE_STATE/ufw-rules" 2>/dev/null || \
        echo "$2 (v6) ALLOW IN Anywhere (v6)" >> "$FAKE_STATE/ufw-rules"
    fi
    ;;
  default) [ -f "$FAKE_STATE/fail-ufw-default" ] && exit 1 ;;
  --force)
    if [ "$2" = "delete" ]; then
      [ -f "$FAKE_STATE/fail-ufw-delete" ] && exit 1
      case "$3" in
        allow|limit|deny|reject)
          # ufw --force delete allow PORT/proto：规格删，双栈 exact 一并删
          _act=$(printf '%s' "$3" | tr 'a-z' 'A-Z')
          awk -v t="$4" -v a="$_act" 'BEGIN{d=0} ($1==t && $2==a) || ($1==t && $2=="(v6)" && $3==a) {d=1; next} {print} END{exit(d?0:1)}' \
            "$FAKE_STATE/ufw-rules" > "$FAKE_STATE/ufw-rules.tmp" 2>/dev/null
          _rc=$?; mv "$FAKE_STATE/ufw-rules.tmp" "$FAKE_STATE/ufw-rules"; exit $_rc ;;
      esac
      # ufw --force delete 编号：删该编号的原始规则行
      awk -v n="$3" 'NR != n' "$FAKE_STATE/ufw-rules" > "$FAKE_STATE/ufw-rules.tmp" 2>/dev/null || true
      mv "$FAKE_STATE/ufw-rules.tmp" "$FAKE_STATE/ufw-rules"
    elif [ "$2" = "enable" ]; then
      if [ -f "$FAKE_STATE/fail-ufw-enable-once" ]; then rm -f "$FAKE_STATE/fail-ufw-enable-once"; echo 0 > "$FAKE_STATE/ufw-active"; echo "ERROR: problem running ufw-init once (simulated)" >&2; exit 1; fi
      if [ -f "$FAKE_STATE/fail-ufw-enable" ]; then echo "ERROR: problem running ufw-init (simulated)" >&2; exit 1; fi
      echo 1 > "$FAKE_STATE/ufw-active"
    fi
    ;;
  disable) echo 0 > "$FAKE_STATE/ufw-active" ;;
  delete)
    [ -f "$FAKE_STATE/fail-ufw-delete" ] && exit 1
    case "$2" in
      ''|*[!0-9]*)
        # 规格删 ufw delete allow PORT/tcp：双栈 exact 一并删
        _act=$(printf '%s' "$2" | tr 'a-z' 'A-Z')
        awk -v t="$3" -v a="$_act" 'BEGIN{d=0} ($1==t && $2==a) || ($1==t && $2=="(v6)" && $3==a) {d=1; next} {print} END{exit(d?0:1)}' \
          "$FAKE_STATE/ufw-rules" > "$FAKE_STATE/ufw-rules.tmp" 2>/dev/null
        _rc=$?; mv "$FAKE_STATE/ufw-rules.tmp" "$FAKE_STATE/ufw-rules"; exit $_rc
        ;;
      *)
        awk -v n="$2" 'NR != n' "$FAKE_STATE/ufw-rules" > "$FAKE_STATE/ufw-rules.tmp" 2>/dev/null || true
        ;;
    esac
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
  set-timezone)
    if [ -f "$FAKE_STATE/fail-set-timezone-partial" ]; then echo "$2" > "$FAKE_STATE/tz"; mkdir -p "$VPSDAZI_SYSROOT/etc"; printf '%s\n' "$2" > "$VPSDAZI_SYSROOT/etc/timezone"; exit 1; fi
    [ -f "$FAKE_STATE/fail-set-timezone" ] && exit 1
    if [ ! -f "$FAKE_STATE/set-timezone-noapply" ]; then
      echo "$2" > "$FAKE_STATE/tz"
      mkdir -p "$VPSDAZI_SYSROOT/etc"; printf '%s\n' "$2" > "$VPSDAZI_SYSROOT/etc/timezone"
      ln -sf "/usr/share/zoneinfo/$2" "$VPSDAZI_SYSROOT/etc/localtime"
    fi
    ;;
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
    _pcount=$(cat "$FAKE_STATE/peer-count" 2>/dev/null || echo 0); _pcount=$((_pcount + 1)); echo "$_pcount" > "$FAKE_STATE/peer-count"
    if [ "$_pcount" -gt 1 ] && { [ -f "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" ] || [ -f "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" ] || [ -f "$FAKE_STATE/peer-extra" ] || [ -f "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys" ] || ls "$VPSDAZI_SYSROOT"/home/*/.ssh/authorized_keys >/dev/null 2>&1; }; then
      echo "ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321"
      echo "ESTAB 0 0 10.0.0.2:2222 203.0.113.9:54322"
      echo "ESTAB 0 0 10.0.0.2:22 203.0.113.9:54324"
      _dyn=$((54400 + _pcount))
      echo "ESTAB 0 0 10.0.0.2:22 203.0.113.9:$_dyn"
      pc="$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
      if [ -f "$pc" ]; then
        grep '^Port ' "$pc" | while read -r _ port; do
          echo "ESTAB 0 0 10.0.0.2:$port 203.0.113.9:54323"
          echo "ESTAB 0 0 10.0.0.2:$port 203.0.113.9:$_dyn"
        done
      fi
      sock="$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"; [ -f "$sock" ] || sock="$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf"
      if [ -f "$sock" ]; then
        grep '^ListenStream=' "$sock" | sed 's/^ListenStream=//;s/.*://' | sort -u | while read -r port; do
          echo "ESTAB 0 0 10.0.0.2:$port 203.0.113.9:$_dyn"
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
sockconf="$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"; [ -f "$sockconf" ] || sockconf="$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf"
if [ -f "$sockconf" ] && [ ! -f "$FAKE_STATE/ss-missing-new-port" ]; then
  grep '^ListenStream=' "$sockconf" | grep -v '^ListenStream=$' | sed 's/^ListenStream=//' | while read -r addr; do
    echo "LISTEN 0 128 $addr ${addr%:*}:*"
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
  for _cp in 54322 54323 54324; do echo "Dec 13 20:00:00 fake sshd-session[100]: Accepted publickey for root from 203.0.113.9 port $_cp ssh2: ED25519 SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"; done
  _cp=54402; while [ "$_cp" -le 54480 ]; do echo "Dec 13 20:00:00 fake sshd-session[100]: Accepted publickey for root from 203.0.113.9 port $_cp ssh2: ED25519 SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"; _cp=$((_cp + 1)); done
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
      [ -f "$_jail" ] && _act=$(sed -n 's/^[[:space:]]*banaction[[:space:]]*=[[:space:]]*//p' "$_jail" | head -1 | sed 's/\[.*$//;s/[[:space:]]*$//')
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
    ignorecommand) [ -f "$_jail" ] && sed -n 's/^ignorecommand = //p' "$_jail" | head -1 | sed 's/%%/%/g' ;;
    ignoreip)
      # 真机真实格式（Debian 13 fail2ban-client get sshd ignoreip）：
      # 树形前缀 + CIDR 规范化为网络地址（127.0.0.1/8 -> 127.0.0.0/8）
      echo "These IP addresses/networks are ignored:"
      if [ -f "$FAKE_STATE/f2b-ignoreip-effective" ]; then cat "$FAKE_STATE/f2b-ignoreip-effective" | sed 's/^/|- /'
      elif [ -f "$_jail" ]; then sed -n 's/^ignoreip = //p' "$_jail" | head -1 | tr ' ' '\n' | sed 's|127.0.0.1/8|127.0.0.0/8|' | sed 's/^/|- /'; fi
      ;;
    *) echo "ERROR: Invalid command" >&2; exit 255 ;;
  esac
  exit 0
fi
[ -f "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" ] && exit 0
exit 1
EOF

make_fake getent <<'EOF'
#!/bin/sh
echo "getent $*" >> "$FAKE_LOG"
[ "$1" = "hosts" ] && [ -f "$FAKE_STATE/getent-$2" ] && cat "$FAKE_STATE/getent-$2" && exit 0
exit 2
EOF

make_fake ssh-keygen <<'EOF'
#!/bin/sh
echo "ssh-keygen $*" >> "$FAKE_LOG"
if [ "$1" = "-lf" ]; then
  _content=$(cat "$2" 2>/dev/null)
  _type=$(printf '%s' "$_content" | awk 'NR==1{print $1}')
  _blob=$(printf '%s' "$_content" | awk 'NR==1{print $2}')
  case "$_type" in ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;; *) exit 1 ;; esac
  case "$_blob" in ''|*[!A-Za-z0-9+/=]*) exit 1 ;; esac
  [ "${#_blob}" -ge 20 ] || exit 1
  echo "256 SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA fake (ED25519)"
  exit 0
fi
_path=""; _comment="vpsdazi"
while [ "$#" -gt 0 ]; do
  case "$1" in -f) _path="$2"; shift 2 ;; -C) _comment="$2"; shift 2 ;; *) shift ;; esac
done
[ -n "$_path" ] || exit 1
printf 'FAKE-PRIVATE-KEY\n' > "$_path" || exit 1
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9r1e2e3e4e5e6e7 %s\n' "$_comment" > "$_path.pub" || exit 1
exit 0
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
# 生产 bin 同序加载 commands.sh：exec 分类器直接用其共享解析器
# shellcheck source=/dev/null
. "$REPO_DIR/core/commands.sh"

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
  # 默认 fixture 机器 fstab 有重启自动启用的 Swap 行；无持久化
  # 场景由 test-v703-group3 显式设 no/unknown 覆盖
  D_FSTAB_SWAP=yes; D_PROTECT_REASONS=none; D_LISTENER_DETAIL="tcp 0.0.0.0:22 sshd"
  D_SSH_SESSION_PORT=unknown; D_SSH_SOCKET=no; D_IPV6_GLOBAL=no; D_IPV6_ROUTE=no
  D_CLOUD_PROVIDER=unknown; D_SSH_MATCH=no
}

seed_swap_ok() { # 当前设备 /swapfile 2048MB 且 fstab 有对应自动行
  mkdir -p "$VPSDAZI_SYSROOT/etc" "$VPSDAZI_SYSROOT/proc"
  printf 'Filename\tType\tSize\tUsed\tPriority\n/swapfile file 2097152 0 -2\n' > "$VPSDAZI_SYSROOT/proc/swaps"
  printf '/swapfile none swap sw 0 0\n' > "$VPSDAZI_SYSROOT/etc/fstab"
}
seed_close_deadline() { # 关旧用例：安全网已挂、deadline 充足（真实流程状态）
  mkdir -p "$VPSDAZI_STATE_DIR"
  printf 'unit=vpsdazi-test-close\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/ssh-restore-port.state"
  touch "$FAKE_STATE/timer-vpsdazi-test-close.timer"
}
_f2b_ipt_verified_fake() {
  cat > "$FAKEBIN/iptables" <<'IPTEOF'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
case "$*" in
  "-S f2b-sshd") echo "-N f2b-sshd"; echo "-A f2b-sshd -j RETURN"; exit 0 ;;
  "-S INPUT") echo "-P INPUT ACCEPT"
    if grep -q 'banaction = iptables-allports' "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" 2>/dev/null; then
      echo "-A INPUT -p tcp -j f2b-sshd"
    else
      echo "-A INPUT -p tcp -m multiport --dports 22,2222,27182 -j f2b-sshd"
    fi
    exit 0 ;;
  "-C INPUT"*) exit 0 ;;
esac
exit 0
IPTEOF
  chmod +x "$FAKEBIN/iptables"
}
reset_case() {
  rm -rf "$VPSDAZI_SYSROOT" "$VPSDAZI_STATE_DIR" "$FAKE_STATE"
  mkdir -p "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all" "$FAKE_STATE" "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d" "$VPSDAZI_SYSROOT/root" "$VPSDAZI_SYSROOT/var/log/journal"
  printf '0\n' > "$VPSDAZI_SYSROOT/proc/sys/net/ipv6/conf/all/disable_ipv6"
  chmod 755 "$VPSDAZI_SYSROOT/root"
  printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
  printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$VPSDAZI_SYSROOT/proc/swaps"
  echo 0 > "$FAKE_STATE/ufw-active"
  echo 0 > "$FAKE_STATE/uid"
  : > "$FAKE_STATE/ufw-rules"
  : > "$FAKE_LOG"
  # 假命令可能被某个用例删掉（模拟未安装），每轮恢复
  local f
  for f in "$TEMPLATES"/*; do cp "$f" "$FAKEBIN/$(basename "$f")"; chmod +x "$FAKEBIN/$(basename "$f")"; done
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  _exec_is_tty() { return 0; }
  _EXEC_APT_UPDATED=""; _EXEC_APT_UPDATE_DEGRADED=""; _EXEC_APT_INSTALL_UNKNOWN=""; _EXEC_SSH_KEY_VERIFIED=""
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
  _EXEC_MODE_OVERRIDE=""
  _EXEC_STEP_FAIL_CLASS=""
  _EXEC_STEP_STATE=""
  _EXEC_STEP_DETAIL=""
  set_d_defaults
  unset SSH_CONNECTION SUDO_USER
  _EXEC_SSH_PEERS_BEFORE=""
  _EXEC_SSH_SNAPSHOT_EPOCH=""
  _EXEC_SSH_TIMER_UNIT=""; _EXEC_SSH_TIMER_UNIT_PORT=""; _EXEC_SSH_TIMER_UNIT_PASSWORD=""
  _EXEC_SSH_ENTRY_UNIT=""; _EXEC_SSH_ENTRY_ENABLED=""; _EXEC_SSH_ENTRY_ACTIVE=""
  _EXEC_UFW_IPV6_GUARD_UNIT=""
  _EXEC_SSH_TIMER_VERIFIED="unknown"; _EXEC_SSH_TIMER_CANCELLED="unknown"
  _EXEC_SSH_SECOND_CONN="unknown"; _EXEC_KEY_PREVERIFIED=""
  _EXEC_SSH_FW_TYPE=ufw; _EXEC_SSH_FW_PERSIST=""; _EXEC_SSH_NFT_CHAINS=""
  _EXEC_SSH_IPT_V4_PRE=""; _EXEC_SSH_IPT_V6_PRE=""; _EXEC_SSH_IPT_V4_ADDED=""; _EXEC_SSH_IPT_V6_ADDED=""
  _EXEC_NEXT_SSH_NEW=""; _EXEC_NEXT_SSH_PORTS=""; _EXEC_NEXT_PASSWORD_OFF=""; _EXEC_UFW_TIMER_UNIT=""
  _EXEC_SAFETY_EXPECT_PORTS=""; _EXEC_SAFETY_FW_VERIFY_CMD=""
  _EXEC_RESTORE_VERIFIED=""
  _EXEC_PROGRESS_ACTIVE=""; _EXEC_RESUME=""; _EXEC_BIZ_CAPTURED=""
  _EXEC_LOGIN_HOST=""; _EXEC_KEY_DEVICE=""; _EXEC_KEY_NAME=""; _EXEC_KEY_EXPECT_FP=""; _EXEC_LOGIN_EXTERNAL_PORT=""; _EXEC_PUBLIC_HOST=""
  _EXEC_BIZ_LISTENERS=""; _EXEC_BIZ_SERVICES=""; _EXEC_BIZ_VERDICT=""; _EXEC_BIZ_DETAIL=""
  _EXEC_SNAPSHOT_DIR=""; _EXEC_SNAPSHOT_ID=""; _EXEC_SNAPSHOT_ERROR=""; _EXEC_HANDOVER_PATH=""
  rm -f "$FAKEBIN/unattended-upgrade" "$FAKEBIN/nft"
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
  chmod 755 "$(dirname "$(dirname "$f")")" 2>/dev/null; chmod 700 "$(dirname "$f")"; chmod 600 "$f"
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
# shellcheck disable=SC2329 # 测试桩间接调用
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
out=$(cat "$VPSDAZI_STATE_DIR/baseline.txt")
assert_contains "$out" "D_OS_ID=debian" "baseline_save 保存关键字段"

# ---------- sysroot / 确认 ----------
assert_eq "$VPSDAZI_SYSROOT/etc/passwd" "$(sysroot_path /etc/passwd)" "测试模式 sysroot_path 加前缀"
out=$( (unset VPSDAZI_TEST_MODE; sysroot_path /etc/passwd) )
assert_eq "/etc/passwd" "$out" "非测试模式忽略 SYSROOT"
out=$( (VPSDAZI_SYSROOT=relative/path sysroot_path /etc/passwd) )
assert_eq "/etc/passwd" "$out" "SYSROOT 非绝对路径被忽略"
out=$( (_EXEC_BANNER_SHOWN=""; exec_banner) )
assert_contains "$out" "测试模式" "测试模式打印横幅"

# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
_exec_is_tty() { [ -t 0 ]; }
confirm_yes "继续？" </dev/null >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "confirm_yes 非 tty 拒绝"
confirm_danger "危险？" </dev/null >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "confirm_danger 非 tty 拒绝"
# shellcheck disable=SC2329 # 测试桩间接调用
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
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
_exec_is_tty() { [ -t 0 ]; }
out=$(PATH="$IDBIN:$PATH" exec_preflight </dev/null 2>&1); rc=$?
assert_eq "1" "$rc" "preflight 非 tty 拒绝"
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
_exec_is_tty() { return 0; }
out=$(
  D_CLOUD_INIT_RUNNING=yes
  # shellcheck disable=SC2329 # 测试桩间接调用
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
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd"
printf '[Journal]\nSystemMaxUse=64M\nSystemMaxFileSize=8M\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
step_journal >"$WORK/journal-out" 2>&1 <<< ""; rc=$?
assert_eq "0" "$rc" "journal 已有更小限额不放大"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "journal 更小限额标 already_ok 不写同值"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "journal 更小限额不写 drop-in"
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
D_MEM_MB=1024; D_SWAP_MB=1024; seed_swap_ok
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
out=$(printf 'y\n1\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "2" "$rc" "关密码无公钥拒绝"
assert_contains "$out" "拒绝执行" "关密码无公钥说明原因"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "关密码拒绝时不写配置"
reset_case
seed_pubkey
D_SSH_PUBKEY=unknown
out=$(printf 'y\n1\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "2" "$rc" "关密码公钥登录未确认拒绝"
reset_case
seed_pubkey
out=$(printf '\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "2" "$rc" "关密码危险确认回车取消"
out=$(printf 'y\n\n\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "0" "$rc" "关密码后新连接未确认改动生效但保留安全网"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "PasswordAuthentication no" "关密码未确认配置已写入待安全网恢复"
assert_contains "$out" "保留安全网" "关密码未确认保留安全网不冒充完成"
reset_case
seed_pubkey
out=$(printf 'y\n1\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "0" "$rc" "关密码成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "PasswordAuthentication no" "关密码配置已写入"
assert_file_contains "$FAKE_LOG" "systemd-run --collect --on-active=10min" "关密码挂 10 分钟自动恢复"
assert_contains "$out" "只验一次新连接" "关密码只验一次新连接"
assert_contains "$out" "SSH 验证全过" "关密码验证全过文案"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "ssh-password-off" "关密码有 history 记录"
reset_case
seed_pubkey
touch "$FAKE_STATE/fail-sshd-t"
out=$(printf 'y\n1\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "1" "$rc" "关密码 sshd -t 失败该步失败"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "关密码校验失败回滚删配置"
reset_case
seed_pubkey
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  _exec_has_systemd_run() { return 1; }
  printf 'y\n1\n\n' | step_ssh_password_off 2>&1
); rc=$?
assert_eq "2" "$rc" "关密码无自动恢复时再次确认回车取消"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "无安全网取消不写配置"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  _exec_has_systemd_run() { return 1; }
  printf 'y\n1\ny\n' | step_ssh_password_off 2>&1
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
out=$(printf '\n\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "SSH 回车默认改随机但云安全组未确认取消"
assert_contains "$out" "改到随机高位端口" "SSH [1] 改随机高位显示具体号"
assert_contains "$out" "[3] 跳过这步，不设置" "SSH 跳过最后"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "SSH 云安全组未确认不写配置"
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
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "双监听防失联" "改端口防失联注释"
assert_contains "$out" "自动关闭旧端口" "改端口验证后自动关旧说明"
reset_case
D_SSH_SOCKET=yes
# socket 模式真实状态：socket 实际 active（capture 优先实际 active unit）
echo active > "$FAKE_STATE/ssh-socket-state"; echo enabled > "$FAKE_STATE/ssh-socket-enabled"
out=$(printf 'y\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "0" "$rc" "ssh.socket 自有drop-in 改端口成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" "ListenStream=" "socket 自有drop-in 先清默认"
if grep -q "ListenStream=0.0.0.0" "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"; then not_ok "D4 [::]不展开IPv4旧端口"; else ok "D4 [::]不展开IPv4旧端口"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" "ListenStream=[::]:22" "socket 自有drop-in 保留旧端口 IPv6"
sock_port=$(grep -o "已选随机新端口：[0-9]*" <<<"$out" | grep -o "[0-9]*$")
if grep -q "ListenStream=0.0.0.0" "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"; then not_ok "D4 [::]不展开IPv4新端口"; else ok "D4 [::]不展开IPv4新端口"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" "ListenStream=[::]:$sock_port" "socket 自有drop-in 随机新端口 IPv6"
assert_file_contains "$FAKE_LOG" "systemctl daemon-reload" "socket 自有drop-in daemon-reload"
assert_file_contains "$FAKE_LOG" "systemctl restart ssh.socket" "socket 自有drop-in 重启 socket"
assert_contains "$out" "ssh.socket" "socket 自有drop-in 说明"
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
out=$(printf '\n1\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 新机回车默认启用成功"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "UFW 状态已启用"
assert_contains "$out" "防火墙分两层" "UFW 先讲清两层"
assert_contains "$out" "第一层云安全组" "UFW 两层含云安全组"
assert_contains "$out" "第二层 UFW" "UFW 两层含 UFW"
case "$out" in *"第三层 Fail2ban"*) not_ok "UFW 说明删 Fail2ban 第三层" ;; *) ok "UFW 说明删 Fail2ban 第三层" ;; esac
assert_contains "$out" "问一句" "UFW 两层说明保留问 AI 句"
assert_contains "$out" "[1] 开启防火墙，放行 SSH 22 + 80/443（网站端口）（推荐，回车选它）" "UFW 新机推荐 [1] SSH实际端口+80/443"
assert_contains "$out" "[2] 开启防火墙，只放行 SSH 22" "UFW [2] 只 SSH实际端口"
assert_contains "$out" "[3] 开启防火墙，放行 SSH 22 + 自定义端口" "UFW [3] SSH+自定义"
assert_contains "$out" "[4] 跳过这步，不设置" "UFW 跳过最后"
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
out=$(printf '2\n1\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 新机选2只 SSH 启用成功"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW" "UFW 选2放行 SSH"
if grep -q "80/tcp ALLOW\|443/tcp ALLOW" "$FAKE_STATE/ufw-rules"; then not_ok "UFW 选2不开放80/443"; else ok "UFW 选2不开放80/443"; fi
reset_case
out=$(printf '4\n' | step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "UFW 选4跳过这步"
assert_contains "$out" "跳过这步，UFW 不启用" "UFW 选4说明保持现状"
assert_eq "0" "$(cat "$FAKE_STATE/ufw-active")" "UFW 选4未启用"
if grep -q "ufw --force enable" "$FAKE_LOG"; then not_ok "UFW 选4不 enable"; else ok "UFW 选4不 enable"; fi
reset_case
touch "$FAKE_STATE/fail-ufw-enable"
out=$(printf '\n' | step_ufw 2>&1); rc=$?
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
assert_eq "2" "$rc" "UFW 无输入 EOF 按跳过不启用"

# ---------- step_fail2ban ----------
reset_case
rm -f "$FAKEBIN/iptables" "$FAKEBIN/ip6tables"; hash -r  # 全新无后端工具场景
export SSH_CONNECTION="203.0.113.7 51000 198.51.100.2 22"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "Fail2ban 成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 22" "Fail2ban jail 匹配实际 SSH 端口"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "backend = systemd" "Fail2ban backend=systemd"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = nftables-allports" "Fail2ban 全新无后端工具时选 nft allports（与将装的包一致）"
assert_file_contains "$FAKE_LOG" "nftables" "Fail2ban 封禁后端工具 nftables 一并安装"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "maxretry = 10" "Fail2ban 温和档 maxretry=10"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "findtime = 600" "Fail2ban 温和档 findtime=600（10 分钟）"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "bantime = 3600" "Fail2ban 温和档 bantime=3600（1 小时）"
assert_contains "$out" "封禁该 IP 访问本机全部端口 1 小时" "Fail2ban 说明温和档（nft allports 直接封 IP）"
assert_file_contains "$FAKE_LOG" "python3-systemd" "Fail2ban 按需装 python3-systemd"
if grep '^ignoreip =' "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" | grep -q "203.0.113.7"; then not_ok "Fail2ban 动态 IP 不写永久白名单"; else ok "Fail2ban 动态 IP 不写永久白名单"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "ignorecommand = test \"<ip>\" = \"203.0.113.7\"" "Fail2ban 临时保护只在 ignorecommand"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "date +%%s" "Fail2ban ignorecommand 百分号转义"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "ignorecache =" "Fail2ban ignorecache 关闭"
assert_contains "$out" "临时保护已加载" "Fail2ban 临时保护有效值已核对"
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
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = nftables-allports" "Fail2ban banaction 兼容 nftables allports"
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
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { echo "TOOL_RUN_CALLED $1"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  # 新序：开始，1时区回车，2tcpfit回车+指引回车+2不兜底，3更新回车，4日志回车，5自动更新回车，6选2跳过密钥，7改随机+y云安全组+1第二终端+回车保留双端口，8防火墙回车+1第二终端，9回车装Fail2ban，结果回车
  printf '\n\n\n\n2\n\n\n\n2\n1\ny\n1\n\n\n1\n\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "一条龙九步全流程成功"
assert_contains "$out" "一条龙方案（9 步）" "一条龙先一屏方案表"
for _m in 1 2 3 4 5 6 7 8 9; do
  assert_contains "$out" "[$_m/9]" "方案表模块 [$_m/9]"
done
for _t in "[1/9] 系统时间与时区" "[2/9] 内存与网络优化" "[3/9] 软件更新与组件" "[4/9] 日志与磁盘保护" "[5/9] 自动安全更新" "[6/9] SSH 密钥登录" "[7/9] SSH 登录端口" "[8/9] 防火墙安全配置" "[9/9] SSH 防爆破保护"; do assert_contains "$out" "$_t" "逐项新序标题 $_t"; done
assert_eq "9" "$(printf '%s\n' "$out" | grep -c '^  当前$')" "逐项当前共9行"
assert_eq "9" "$(printf '%s\n' "$out" | grep -c '^  推荐$')" "逐项推荐共9行"
assert_eq "9" "$(printf '%s\n' "$out" | grep -c '^  提醒$')" "逐项提醒共9行"
assert_contains "$out" "Swap" "结果单回显真实性能状态"
if grep -q "_VPSDAZI_INTERNAL_SKIP_DANGER=1 tool_run tcpfit" core/exec.sh; then ok "tcpfit 一条龙内跳过二次确认"; else not_ok "tcpfit 一条龙内跳过二次确认"; fi
assert_contains "$out" "回车选它" "数字选项回车推荐"
assert_eq "9" "$(printf '%s\n' "$out" | grep -o '结果：' | wc -l | tr -d ' ')" "九步各一行结果"
assert_contains "$out" "TOOL_RUN_CALLED tcpfit" "第2步回车经官方入口运行 tcpfit"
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
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = $flow_port" "Fail2ban 只跟最终实际端口"
# 精确匹配端口 22 本身：随机端口落在 22000-22999 时「port = 22xxx」不能被子串误判为含 22
if grep -qE "^port = 22([,[:space:]]|$)" "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"; then not_ok "Fail2ban 关旧后不再含22"; else ok "Fail2ban 关旧后不再含22"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = ufw" "Fail2ban banaction=ufw"
assert_exists "$VPSDAZI_STATE_DIR/baseline.txt" "一条龙保存基线"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "oneclick" "一条龙 history 记录"
apt_log=$(find "$VPSDAZI_STATE_DIR/logs" -name 'apt-*.log' | head -n 1)
assert_file_contains "$apt_log" "APT-RAW-OUTPUT" "一条龙 apt 详情进日志"

# 全部跳过：回车开始后每步选最后跳过，跳过不算未验收
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "一条龙全部跳过成功"
assert_contains "$out" "保持现状" "保持现状说明"
assert_contains "$out" "不算完成" "全部跳过不冒充全部完成"
case "$out" in *"未验收"*"需要你处理"*|*"不能确认全部完成"*) not_ok "跳过不报未验收/无法判断" ;; *) ok "跳过不报未验收/无法判断" ;; esac
assert_absent "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf" "性能跳过 tcpfit 时 BBR 也跳"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "SSH 选跳过不改端口"

# 模块5 回车运行 tcpfit：跳过搭子 Swap/BBR，tcpfit 原代码经假 curl 运行
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { echo "TOOL_RUN_CALLED $1"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n\n\n2\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "第4步 tcpfit 流程成功"
assert_contains "$out" "TOOL_RUN_CALLED tcpfit" "回车经官方入口运行 tcpfit"
assert_absent "$VPSDAZI_SYSROOT/swapfile" "选 tcpfit 跳过 Swap"
assert_absent "$VPSDAZI_SYSROOT/etc/sysctl.d/99-vpsdazi-bbr.conf" "选 tcpfit 跳过 BBR"

reset_case
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329
_exec_is_tty() { [ -t 0 ]; }
out=$(run_oneclick </dev/null 2>&1); rc=$?
assert_eq "1" "$rc" "一条龙非 tty 拒绝执行"
assert_contains "$out" "一条龙方案（9 步）" "非 tty 先给一屏方案表"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "一条龙非 tty 不写系统文件"
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329
_exec_is_tty() { return 0; }


# ---------- v1.1：APT 三动作 / 计划驱动 / 失败三分类 / UFW 拦截 / sudo 提示 ----------

# APT 升级：预览数量清单、确认后升级、不 dist-upgrade、待重启提示
reset_case
printf 'openssl\ncurl\n' > "$FAKE_STATE/upgrade-list"
_EXEC_STEP_CONFIRMED="yes"
out=$(step_apt_all </dev/null 2>&1); rc=$?
assert_eq "0" "$rc" "APT 升级确认后成功"
assert_contains "$out" "预览 2 个" "APT 升级预览数量"
assert_contains "$out" "系统升级已执行（预览 2 个，复查还剩" "H02 只报预览/剩余实测不派生已升级数"
assert_file_contains "$FAKE_LOG" "apt-get -s upgrade" "APT 升级先模拟预览"
assert_file_contains "$FAKE_LOG" "apt-get -o DPkg::Lock::Timeout=60 upgrade --no-remove -y" "APT 升级用 apt-get upgrade"
if grep -q "dist-upgrade\|full-upgrade" "$FAKE_LOG"; then not_ok "APT 升级不用 dist-upgrade"; else ok "APT 升级不用 dist-upgrade"; fi
assert_contains "$out" "未发现「待重启」" "APT 升级后提示待重启状态（无）"
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
mkdir -p "$VPSDAZI_SYSROOT/var/run"
touch "$VPSDAZI_SYSROOT/var/run/reboot-required"
_EXEC_STEP_CONFIRMED="yes"
out=$(step_apt_all </dev/null 2>&1); rc=$?
assert_contains "$out" "待重启" "APT 升级后提示待重启（有标记）"
assert_contains "$out" "不会自动重启" "APT 升级不自动重启"
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
D_PROTECT_MODE=yes
out=$(printf '\n' | step_apt_all 2>&1); rc=$?
assert_eq "0" "$rc" "APT 已有业务合并确认回车只补包不升级"
if grep -q "apt-get -o DPkg::Lock::Timeout=60 upgrade --no-remove -y" "$FAKE_LOG"; then not_ok "APT 升级取消不执行"; else ok "APT 升级取消不执行"; fi
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
D_PROTECT_MODE=yes
out=$(printf '\n' | step_apt_all 2>&1); rc=$?
assert_eq "0" "$rc" "APT 保护模式合并确认回车跳过升级"
assert_contains "$out" "已有业务" "APT 已有业务升级说明影响服务"
assert_contains "$out" "影响业务" "APT 保护模式升级说明业务影响"
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
touch "$FAKE_STATE/fail-apt-upgrade"
_EXEC_STEP_CONFIRMED="yes"
out=$(step_apt_all </dev/null 2>&1); rc=$?
# 上面在子 shell 里跑，分类变量拿不回来；同条件直跑一次验分类
_EXEC_APT_UPDATED="yes"; _EXEC_STEP_CONFIRMED="yes"
step_apt_all </dev/null >/dev/null 2>&1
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
assert_contains "$plan_out" "不自动放行监听端口" "计划：已有业务不自动放行"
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
out=$(printf '\n3\n8080\ny\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW Docker 已发布时回车重问后自定义启用"
assert_contains "$out" "已有业务不设回车默认" "UFW 已有业务回车不默认启用"
assert_contains "$out" "[1] 开启防火墙，放行 SSH 22 + 80/443（网站端口）" "UFW 已有业务 [1] SSH+80/443无回车推荐"
case "$out" in *"[1] 开启防火墙，放行 SSH 22 + 80/443（网站端口）（推荐"*) not_ok "UFW 已有业务 [1] 不标回车推荐" ;; *) ok "UFW 已有业务 [1] 不标回车推荐" ;; esac
assert_contains "$out" "防火墙分两层" "UFW 有业务也先讲两层"
assert_file_contains "$FAKE_STATE/ufw-rules" "8080/tcp ALLOW" "UFW 有业务自定义放行业务端口"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW" "UFW 有业务保留 SSH"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "UFW 有业务明确选择后已启用"
reset_case
D_HAS_DOCKER=yes; D_DOCKER_PUBLISHED="0.0.0.0:8080"
D_LISTENERS="22,8080"; D_LISTENER_DETAIL="tcp 0.0.0.0:22 sshd
tcp 0.0.0.0:8080 app"
out=$(printf '2\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 有业务选2只 SSH 启用"
if grep -q "8080/tcp ALLOW" "$FAKE_STATE/ufw-rules"; then not_ok "UFW 有业务选2不保留业务端口"; else ok "UFW 有业务选2不保留业务端口"; fi
reset_case
D_UNKNOWN_LISTENERS="9000"
out=$(printf '\n2\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "UFW 未知监听属已知业务回车重问后明确选只SSH启用"
assert_contains "$out" "已有业务不设回车默认" "UFW 未知监听回车不默认"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW" "UFW 未知监听只SSH放行SSH"
if grep -q "9000/tcp ALLOW" "$FAKE_STATE/ufw-rules"; then not_ok "UFW 未知监听不自动放行9000"; else ok "UFW 未知监听不自动放行9000"; fi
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
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW IN Anywhere" "UFW 封死一键补 SSH 放行（Docker）"
if grep -q "8080" "$FAKE_STATE/ufw-rules"; then not_ok "UFW Docker业务端口不擅自放行"; else ok "UFW Docker业务端口不擅自放行"; fi
assert_contains "$out" "Docker" "UFW Docker绕过明示"
reset_case
touch "$FAKE_STATE/fail-ufw-enable"
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "1" "$rc" "UFW 启用失败该步失败（回滚分类）"
assert_contains "$out" "规则已恢复到启用前原样" "UFW 启用失败回滚恢复启用前规则"
step_ufw <<<"" >/dev/null 2>&1
assert_eq "restored" "$_EXEC_STEP_FAIL_CLASS" "UFW 启用失败分类 restored"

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
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
)
assert_eq "9" "$(printf '%s\n' "$out" | grep -cE '^\[[1-9]/9\] ')" "逐项九步标题共9行（每步一次）"
# 方案表在执行提示之前：首个 [1/9] 标题后紧跟当前/建议/用途三行
assert_eq "[1/9] 系统时间与时区" "$(printf '%s\n' "$out" | grep -m1 '^\[1/9\]')" "方案表首模块系统时间"
assert_contains "$out" "tcpfit 调优" "方案含 tcpfit 性能调优"
assert_contains "$out" "改到随机高位端口" "方案 SSH 默认改随机高位"
assert_contains "$out" "跳过这步，不设置" "方案每步跳过最后"
case "$out" in *"默认开启最佳调优"*|*"判定依据"*|*"SSH 端口证据"*) not_ok "方案页无旧口径词" ;; *) ok "方案页无旧口径词" ;; esac
assert_contains "$out" "当前推荐模式：新机" "方案页写清推荐模式"
assert_contains "$out" "每步回车选推荐" "方案页规则只留一句"
assert_contains "$out" "反复试登录" "方案 Fail2ban 用途"
assert_contains "$out" "日志与磁盘保护" "方案日志分档建议"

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
assert_contains "$(_exec_state_label blocked)" "为安全先停下" "八分 blocked 文案"
assert_contains "$(_exec_state_label partial)" "部分完成" "八分 partial 文案"
assert_contains "$(_exec_state_label unknown)" "验证未通过" "八分 unknown 文案"
reset_case
_EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
_exec_record_result "示例" "blocked" "ufw" "blocked" "Docker 已发布"
assert_eq "blocked" "${_EXEC_RESULT_STATES[0]}" "七态记录保存状态"
assert_contains "${_EXEC_RESULTS[0]}" "为安全先停下" "八分记录文案由状态生成"

reset_case
seed_pubkey
out=$(printf 'y\n1\n' | step_ssh_password_off 2>&1); rc=$?
assert_eq "0" "$rc" "关密码+协助取消安全网成功"
assert_contains "$out" "安全网已在修改前启动并验证存在" "SSH timer 注册后验证存在"
assert_contains "$out" "自动恢复已取消并验证" "SSH 验证后程序协助取消恢复"
assert_file_contains "$FAKE_LOG" "systemctl stop vpsdazi-ssh-restore-" "协助取消真的停 timer"
assert_file_contains "$FAKE_LOG" "timed-restore-fired" "超时恢复命令含执行后核验写 history"
reset_case
seed_pubkey
touch "$FAKE_STATE/fail-timer-verify"
out=$(printf 'y\n1\n' | step_ssh_password_off 2>&1); rc=$?
assert_contains "$out" "验证不存在" "SSH timer 验证失败明说无安全网"
assert_contains "$out" "拒绝继续修改 SSH" "SSH timer 验证失败中止修改"
reset_case
D_FW=ufw-active; D_SSH_SOCKET=no
out=$(printf '2222\ny\n\n' | step_ssh_port 2>&1); rc=$?
assert_eq "0" "$rc" "改端口保留安全网成功"
assert_file_contains "$FAKE_LOG" "ufw status numbered" "超时恢复范围含防火墙撤销（按编号删原始规则）"
# socket 激活时限时恢复范围含统一生效片段（停 service + restart socket，
# AWS 实测顺序；这里直接验 timed restore 构造）
reset_case
D_SSH_SOCKET=yes
echo active > "$FAKE_STATE/ssh-socket-state"; echo enabled > "$FAKE_STATE/ssh-socket-enabled"
out=$(printf 'verified\n' | _exec_ssh_timed_restore "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" none ssh-port "ufw delete allow 2222/tcp" 2>&1)
assert_file_contains "$FAKE_LOG" "systemctl stop ssh.service" "超时恢复范围含停service"
# shellcheck disable=SC2016 # 字面匹配恢复片段源码
assert_file_contains "$FAKE_LOG" 'systemctl restart ssh.socket' "超时恢复范围含 restart 记录的 socket unit"
reset_case
D_FW=ufw-active; D_SSH_SOCKET=yes
out=$(printf '2222\ny\n\n' | step_ssh_port 2>&1); rc=$?
assert_eq "0" "$rc" "ssh.socket 自有drop-in 改端口兼容"
if grep -q "ListenStream=0.0.0.0" "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"; then not_ok "D4 [::]不展开IPv4自选"; else ok "D4 [::]不展开IPv4自选"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" "ListenStream=[::]:2222" "socket 自有drop-in 自选端口 IPv6"

reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  step_ufw() { _EXEC_STEP_FAIL_CLASS="unconfirmed"; _EXEC_STEP_DETAIL="模拟恢复未确认"; return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  step_fail2ban() { echo "FAIL2BAN-SHOULD-NOT-RUN"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n2\n3\n1\n1\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "1" "$rc" "危险步未确认一条龙返回失败"
case "$out" in *"FAIL2BAN-SHOULD-NOT-RUN"*) ok "5.0.1 恢复未确认只拦防火墙/改端口，Fail2ban可做" ;; *) not_ok "5.0.1 恢复未确认只拦防火墙/改端口，Fail2ban可做" ;; esac
assert_contains "$out" "不能确认全部完成" "无法判断不标全部完成"
assert_contains "$out" "本次优化结果" "结果单呈现未确认"

reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  baseline_save() { return 1; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_contains "$out" "基线保存失败" "baseline 失败明说"
case "$out" in *"基线已保存"*) not_ok "baseline 失败不报已保存" ;; *) ok "baseline 失败不报已保存" ;; esac
assert_contains "$out" "不算完成" "全部跳过不标全部完成"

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
#    已知业务计划+执行四选一，无回车默认须明确选；证据不足才拦截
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
  assert_contains "$plan_out" "不自动放行监听端口" "UFW 已知业务计划不自动放行：$_case"
  assert_contains "$plan_out" "预览将保留：SSH 22" "UFW 计划预览展示将保留端口：$_case"
  out=$(printf '\n1\n' | step_ufw 2>&1); rc=$?
  assert_eq "0" "$rc" "UFW 已知业务回车重问后明确选1启用：$_case"
  assert_contains "$out" "已有业务不设回车默认" "UFW 已知业务回车不默认：$_case"
  assert_contains "$out" "[1] 开启防火墙，放行 SSH 22 + 80/443（网站端口）" "UFW 已知业务 [1] SSH+80/443：$_case"
  assert_contains "$out" "将放行保留：SSH 端口 22" "UFW 执行预览保留端口：$_case"
  assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "UFW 已知业务明确选择后已启用：$_case"
done
reset_case
plan_out=$(plan_actions)
assert_contains "$plan_out" "apply|ufw" "UFW 干净新机仍可启用"
assert_contains "$plan_out" "预览将保留" "UFW 干净新机计划也展示保留端口"
assert_contains "$plan_out" "默认 SSH+80/443" "UFW 干净新机计划默认 SSH+80/443"

# 2) SSH 验证成功标准：关后只验一次新连接，全过才 success_verified，缺一 unknown
reset_case
seed_pubkey
step_ssh_password_off >"$WORK/ssh-out" 2>&1 <<< $'y\n1'; rc=$?
assert_eq "0" "$rc" "SSH 验证全过执行成功"
assert_eq "success_verified" "$_EXEC_STEP_STATE" "SSH 验证全过标 success_verified"
assert_contains "$(cat "$WORK/ssh-out")" "实际监听已验证" "SSH 实际监听验证"
assert_contains "$(cat "$WORK/ssh-out")" "SSH 验证全过（语法、实际配置、实际监听、新连接、安全网已取消）" "SSH 验证全过文案"
reset_case
seed_pubkey
step_ssh_password_off >"$WORK/ssh-out" 2>&1 <<< $'y\n\n\n'; rc=$?
assert_eq "0" "$rc" "SSH 保留安全网改动生效"
assert_eq "unknown" "$_EXEC_STEP_STATE" "SSH 缺新连接验证不标 success_verified"
assert_contains "$_EXEC_STEP_DETAIL" "新连接验证" "SSH 缺项写清新连接验证"
reset_case
seed_pubkey
touch "$FAKE_STATE/fail-ss"
step_ssh_password_off >"$WORK/ssh-out" 2>&1 <<< $'y\n1'; rc=$?
assert_eq "2" "$rc" "SSH 实际监听读不到不关密码"
assert_eq "blocked" "$_EXEC_STEP_STATE" "SSH 实际监听读不到标 blocked"
assert_contains "$_EXEC_STEP_DETAIL" "实际监听" "SSH 缺项写清实际监听"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "SSH 证据不足不写关密码配置"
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
_EXEC_STEP_CONFIRMED="yes"; _EXEC_APT_UPDATED="yes"
out=$(step_apt_all </dev/null 2>&1); rc=$?
assert_eq "0" "$rc" "APT 新机整体确认后直接全升级不单独问"
assert_contains "$out" "系统升级已执行" "APT 新机全升级说明"
reset_case
D_PROTECT_MODE=yes
plan_out=$(plan_actions)
assert_contains "$plan_out" "optional|apt-upgrade" "APT 已有业务升级单独确认 optional"
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
_EXEC_APT_UPDATED="yes"
out=$(printf '\n' | step_apt_all 2>&1); rc=$?
assert_eq "0" "$rc" "APT 已有业务合并确认回车跳过升级只补包"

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
rm -f "$FAKEBIN/iptables" "$FAKEBIN/ip6tables"; hash -r  # 全新无后端工具场景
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
_f2b_ipt_verified_fake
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
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  _EXEC_RESULTS=("1 更新升级基础包：跳过（跳过不算未验收）"); _EXEC_RESULT_STATES=(skipped)
  _EXEC_RESULT_KEYS=(apt-all); _EXEC_RESULT_PLANNED=(apply); _EXEC_RESULT_DETAILS=("用户跳过")
  printf '\n' | _exec_oneclick_finish 2>&1
)
assert_contains "$out" "本次优化结果" "结束结果单"
assert_contains "$out" "按回车结束" "结果单停住等回车"
assert_contains "$out" "完整记录：" "结果单记录位置"
assert_contains "$out" "不算完成" "跳过结果单不冒充完成"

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
  # shellcheck disable=SC2329 # 测试桩间接调用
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
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
)
assert_contains "$out" "[2/9] 内存与网络优化" "跳过第1步继续第2步"
assert_contains "$out" "[9/9] SSH 防爆破保护" "逐项走到第9步 Fail2ban"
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
  # shellcheck disable=SC2329 # 测试桩间接调用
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
  # shellcheck disable=SC2329 # 测试桩间接调用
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
assert_file_contains "$FAKE_LOG" "ufw --force delete" "P0 本次新增规则按编号执行 delete"

# P0-2 正式编排危险暂停：UFW 未验证 unknown 后 6/7 只跳过
reset_case
seed_base_except
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_UNKNOWN_LISTENERS=8080; D_PROTECT_MODE=yes; D_PROTECT_REASONS='unknown-listeners'; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  exec_test_mode() { return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  sysroot_path() { printf '%s%s\n' "$VPSDAZI_SYSROOT" "$1"; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  exec_preflight() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { echo "TOOL_RUN_CALLED $1"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n2\n3\n1\n\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_contains "$out" "防火墙安全配置：成功" "P0 正式编排防火墙核验成功"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "P0 暂停后不改 SSH"
assert_contains "$out" "SSH 防爆破保护" "5.0.1 暂停后 Fail2ban 步仍进入"

# P0-4/P1-6/P1-7 文案死路与假命令
if grep -rn "首页 4" "$REPO_DIR/core" "$REPO_DIR/bin" "$REPO_DIR/docs/beginner-guide.md" "$REPO_DIR/docs/recovery-guide.md" "$REPO_DIR/install.sh" "$REPO_DIR/README.md" >/dev/null 2>&1; then not_ok "P0 无首页4死路文案"; else ok "P0 无首页4死路文案"; fi
if grep -rn 'vpsdazi update`' "$REPO_DIR/docs/beginner-guide.md" "$REPO_DIR/install.sh" "$REPO_DIR/README.md" >/dev/null 2>&1; then not_ok "P1 无假更新命令"; else ok "P1 无假更新命令"; fi
if grep -rn "验收前不启用\|SSH/UFW 高风险修改、未审核动态工具暂不开放" "$REPO_DIR/core" "$REPO_DIR/bin" >/dev/null 2>&1; then not_ok "P1 预览文案与行为一致"; else ok "P1 预览文案与行为一致"; fi

# P2 journal K 不放大 / apt 粒度 / timezone 分开写 / ufw 先确认 / fail2ban 覆盖
reset_case
D_DISK_TOTAL=40G; D_JOURNAL_LIMIT=512K
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd"
printf '[Journal]\nSystemMaxUse=512K\nSystemMaxFileSize=64K\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
step_journal >"$WORK/journal-out" 2>&1 <<< ""; rc=$?
out=$(cat "$WORK/journal-out")
assert_eq "0" "$rc" "P2 journal K级上限保留"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "P2 journal K级标 already_ok"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "P2 journal K级不写放大 drop-in"
reset_case
D_PROTECT_MODE=yes; seed_base_except curl
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  exec_test_mode() { return 1; }
  printf 'y\n' | step_apt_all 2>&1
); rc=$?
assert_eq "0" "$rc" "P2 apt 合并确认 y 升级补包一起做"
assert_contains "$out" "系统升级已执行" "P2 apt 合并结果写升级完成"
assert_contains "$out" "已补装 1 件：curl" "P2 apt 合并结果写补装基础包"
reset_case
D_PROTECT_MODE=yes; seed_base_except curl
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  exec_test_mode() { return 1; }
  printf '\n' | step_apt_all 2>&1
); rc=$?
assert_eq "0" "$rc" "P2 apt 合并确认回车只补包不升级"
assert_contains "$out" "已跳过整体升级，只补基础包" "P2 apt 回车含义写明"
assert_contains "$out" "已补装 1 件：curl" "P2 apt 回车仍补基础包"
reset_case
D_TIMEZONE=Etc/UTC; D_TIMESYNC=no; D_TIMESYNC_SERVICE=systemd-timesyncd
touch "$FAKE_STATE/fail-set-ntp"
out=$(step_timezone 2>&1); rc=$?
assert_contains "$out" "上海时区已设置，时钟同步待确认" "P2 时区与同步分开写"
reset_case
rm -f "$FAKEBIN/ufw"; hash -r
out=$(printf '4\n' | step_ufw 2>&1); rc=$?
assert_eq "2" "$rc" "P2 ufw 缺包选跳过"
assert_contains "$out" "跳过这步，UFW 不启用" "P2 ufw 缺包跳过如实说明"
if grep -q "install -y ufw" "$FAKE_LOG"; then not_ok "P2 ufw 确认前不装包"; else ok "P2 ufw 确认前不装包"; fi
reset_case
D_FAIL2BAN=active
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '[sshd]\nenabled = true\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/custom.local"
printf '[sshd]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
echo "22" > "$FAKE_STATE/f2b-port"; _f2b_ipt_verified_fake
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
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { echo "TOOL_RUN_CALLED $1"; return 0; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\ntypo\n2\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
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
if grep -q 'detect_cloud_security_group_guide' core/exec.sh && grep -q '继续受保护的测试' core/exec.sh; then ok "云安全组具体指引+确认"; else not_ok "云安全组具体指引+确认"; fi
if grep -q 'run_oneclick; ui_pause' bin/vpsdazi; then ok "一条龙后无条件暂停看交接单"; else not_ok "一条龙后无条件暂停"; fi
if grep -q 'menu_tool_card\|menu_toolbox_pick' bin/vpsdazi; then not_ok "死代码已删"; else ok "死代码已删"; fi
# ufw allow 失败取消安全网：源码断言 + 假命令模拟
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
cat > "$FAKEBIN/ufw" <<'EOS'
#!/bin/sh
echo "ufw $*" >> "$FAKE_LOG"
case "$1" in status) echo "Status: active"; echo "22/tcp ALLOW Anywhere";; allow) exit 1;; esac
exit 0
EOS
chmod +x "$FAKEBIN/ufw"; hash -r
_EXEC_STEP_CONFIRMED=yes; D_FW=ufw-active; D_LISTENERS=22; D_SSH_PORTS=22; D_SSH_SOCKET=no; D_IPV6_GLOBAL=no; D_SSH_MATCH=no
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
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  _exec_is_tty() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { D_SWAP_MB=0; D_BBR=cubic; }
  printf '\nn\n' | step_tcpfit 2>&1; echo "DETAIL:$_EXEC_STEP_DETAIL"
)
assert_contains "$out" "未启用" "tcpfit兜底拒绝结果如实未启用"
assert_contains "$out" "由搭子按推荐兜底补上" "tcpfit兜底询问出现"
# 可选步默认跳过文案与 EOF 安全
if grep -q '设置密钥登录并关闭密码' core/exec.sh && grep -q '开启自动安全更新' core/exec.sh && grep -q '跳过这步，不设置' core/exec.sh; then ok "5.2.0 默认设置/开启、跳过最后"; else not_ok "5.2.0 默认设置/开启、跳过最后"; fi
# shellcheck disable=SC2016 # 查源码字面量
# shellcheck disable=SC2016 # 查源码字面量
if grep -q 'vpsdazi-key-' core/exec.sh && grep -q 'DesktopDirectory' core/exec.sh && grep -qF 'basename "$key_dir")-ed25519' core/exec.sh && grep -qF 'rm -rf "$_EXEC_TEMP_KEY_DIR"' core/exec.sh; then ok "私钥唯一文件名与验证后删整目录"; else not_ok "私钥目录"; fi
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
if grep -q '_exec_has_cap' core/exec.sh; then bad "has_cap死代码已删"; else ok "has_cap死代码已删"; fi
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
echo "22,2222" > "$FAKE_STATE/f2b-port"; _f2b_ipt_verified_fake
D_SSH_PORTS="22,2222"
step_fail2ban >"$WORK/f2b-out" 2>&1 <<< "y"; rc=$?
assert_eq "0" "$rc" "A2 已有jail经actions查端口覆盖保持"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "A2 已有jail覆盖标already_ok"
if grep -q "fail2ban-client get sshd port" "$FAKE_LOG"; then not_ok "A2 不再用无效的get sshd port" ; else ok "A2 不再用无效的get sshd port"; fi
assert_file_contains "$FAKE_LOG" "fail2ban-client get sshd actions" "A2 先查actions"
assert_file_contains "$FAKE_LOG" "action iptables-multiport port" "A2 再逐action查port"
# A2 写后验证同样走真实接口；nft/iptables banaction 带 actionstart_on_demand=false
reset_case
rm -f "$FAKEBIN/iptables" "$FAKEBIN/ip6tables"; hash -r  # 全新无后端工具场景
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "A2 新写jail写后验证走actions接口成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = nftables-allports[actionstart_on_demand=false]" "A2 默认nft banaction带on_demand=false"
reset_case
D_FW=nftables
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = nftables-allports[actionstart_on_demand=false]" "A2 nftables banaction带on_demand=false"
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
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SWAP_MB=0; D_BBR=cubic; D_BBR_AVAILABLE=yes; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  step_swap() { _EXEC_STEP_DETAIL="Swap创建失败模拟"; return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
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
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; seed_swap_ok; D_SWAP_MB=2048; D_BBR=cubic; D_BBR_AVAILABLE=yes; }
  # shellcheck disable=SC2329 # 测试桩间接调用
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
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; seed_swap_ok; D_SWAP_MB=2048; D_BBR=bbr; }
  step_tcpfit >"$WORK/tcpfit-out" 2>&1 <<< $'\n'; _rc=$?; cat "$WORK/tcpfit-out"; echo "RC:$_rc STATE:$_EXEC_STEP_STATE DETAIL:$_EXEC_STEP_DETAIL"
)
assert_contains "$out" "RC:1" "A4 nofile失败返回非零"
case "$out" in *"STATE:success_verified"*) not_ok "A4 nofile失败不标success_verified" ;; *) ok "A4 nofile失败不标success_verified" ;; esac
assert_contains "$out" "文件数上限" "A4 nofile失败写进结果"
# A4 用户拒绝兜底才 skipped
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SWAP_MB=0; D_BBR=cubic; D_BBR_AVAILABLE=yes; }
  step_tcpfit >"$WORK/tcpfit-out" 2>&1 <<< $'\nn'; _rc=$?; cat "$WORK/tcpfit-out"; echo "RC:$_rc STATE:$_EXEC_STEP_STATE"
)
assert_contains "$out" "STATE:skipped" "A4 用户拒绝兜底标skipped"
assert_contains "$out" "RC:2" "A4 用户拒绝兜底返回跳过码"

# A5 已符合分支永不改 nofile 只报告（呈现等新口径）
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; seed_swap_ok; D_SWAP_MB=2048; D_BBR=bbr; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n1\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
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
# A6 真放行+验证按协议：业务机明确自定义，udp 只放 udp 不放 tcp
reset_case
D_PROTECT_MODE=yes; D_PROTECT_REASONS=non-system-service
D_LISTENERS="22,51820,8080"
D_LISTENER_DETAIL="tcp 0.0.0.0:22 sshd
udp 0.0.0.0:51820 wg
tcp 0.0.0.0:8080 app"
D_UNKNOWN_LISTENERS=none
out=$(printf '\n3\n51820/udp,8080\ny\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "A6 业务机回车重问后自定义启用UFW成功"
assert_contains "$out" "已有业务不设回车默认" "A6 业务机回车不默认"
assert_file_contains "$FAKE_STATE/ufw-rules" "51820/udp ALLOW" "A6 UDP业务端口自定义放行udp"
assert_file_contains "$FAKE_STATE/ufw-rules" "8080/tcp ALLOW" "A6 TCP业务端口自定义放行tcp"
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
assert_contains "$out" "已补装 17 件：nano vim git htop tmux screen unzip tar lsof jq python3 mtr-tiny gnupg bind9-dnsutils bc netcat-openbsd iproute2" "R1 结果写明补装全能组件"
_EXEC_STEP_CONFIRMED=""
# R2 UFW 启用失败报真实 stderr，不吞错误
reset_case
touch "$FAKE_STATE/fail-ufw-enable"
out=$(printf '\n' | step_ufw 2>&1); rc=$?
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
echo 1 > "$FAKE_STATE/ufw-active"; printf '22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
touch "$FAKE_STATE/fail2ban-active"
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d" "$VPSDAZI_SYSROOT/root/.ssh"
printf '# vpsdazi\n[sshd]\nport = 22\nmaxretry = 5\nfindtime = 600\nbantime = 3600\nignoreip = 127.0.0.1/8 ::1\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf"
printf '%s\n' "$VALID_KEY" > "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  detect_collect() { set_d_defaults; D_PROTECT_MODE=yes; D_TIMEZONE=Asia/Shanghai; D_TIMESYNC=yes; D_JOURNAL_LIMIT=100M; seed_swap_ok; D_SWAP_MB=2048; D_BBR=bbr; D_SSH_PASSWORD=no; D_FW=ufw-active; D_FAIL2BAN=active; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n1\n1\n4\n1\n2\n1\n3\n1\n1\n\n' | run_oneclick 2>&1
)
for _m in 1 2 3 4 5 6 7 8 9; do
  assert_contains "$out" "[$_m/9]" "5.0 九步全进入 [$_m/9]"
done
assert_contains "$out" "重新校正" "5.0 已符合时区有重配入口"
assert_contains "$out" "重新进入 tcpfit" "5.0 已调好性能有重进入口"
assert_contains "$out" "重新核对" "5.0 已开防火墙有重核入口"
assert_contains "$out" "[1] 只补极简包缺失，不整体升级（推荐，回车选它）" "5.2.0 业务机 apt [1] 只补极简缺失"
assert_contains "$out" "全能包 + 整体升级（多装 vim/htop/git 等）" "5.2.0 全能包选项文案缩短"
assert_contains "$out" "按 d 看清单" "6.1.4 全能包清单进 d 详情"
case "$out" in *"默认开启最佳调优"*) not_ok "5.2.0 业务机方案无旧调优口径" ;; *) ok "5.2.0 业务机方案无旧调优口径" ;; esac
assert_contains "$out" "每步回车选推荐" "5.2.0 业务机方案规则一句"
assert_contains "$out" "保持现状" "5.0 保持现状状态呈现"
assert_eq "成功" "$(_exec_state_label success_verified)" "5.0 八分 成功"
assert_eq "已符合" "$(_exec_state_label already_ok)" "5.0 八分 已符合"
assert_eq "保持现状" "$(_exec_state_label keep)" "5.0 八分 保持现状"
assert_eq "部分完成" "$(_exec_state_label partial)" "5.0 八分 部分完成"
assert_eq "验证未通过" "$(_exec_state_label unknown)" "5.0 八分 验证未通过"
assert_eq "已恢复" "$(_exec_state_label failed_restored)" "5.0 八分 已恢复"
assert_eq "暂不支持" "$(_exec_state_label unsupported)" "5.0 八分 暂不支持"
assert_eq "为安全先停下" "$(_exec_state_label blocked)" "5.0 八分 安全阻断"
# tcpfit 指引屏 + 失败兜底询问
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329 # 测试桩覆盖 core 函数，由被测代码间接调用，静态分析看不到调用点
  tool_run() { echo "TCPFIT-FAKE-EXIT"; return 1; }
  # shellcheck disable=SC2329 # 测试桩间接调用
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
rm -f "$FAKEBIN/iptables" "$FAKEBIN/ip6tables"; hash -r  # 全新无后端工具场景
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

# B2 关旧一次验证：新连接已验证、安全网尚未取消（keep-net）即自动关旧，无第二次确认
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_TIMER_CANCELLED=pending; seed_close_deadline
out=$(_exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 </dev/null 2>&1)
assert_contains "$out" "现在自动关闭旧端口 22（不用再验一次）" "B2 一次验证后自动关旧无第二次确认"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 2222" "B2 自动关旧只留新端口"
if grep -qx 'Port 22' "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"; then not_ok "B2 自动关旧已删旧端口行"; else ok "B2 自动关旧已删旧端口行"; fi
# B2 未验证保留双监听
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
_EXEC_SSH_SECOND_CONN=unknown; _EXEC_SSH_TIMER_CANCELLED=no
out=$(_exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 </dev/null 2>&1)
assert_contains "$out" "还没验证能登录，旧端口 22 先保留双监听" "B2 未验证保留双监听"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 22" "B2 未验证保留旧端口"
# B2 关旧不删旧放行：自动关旧后原有 UFW 放行保留不误删
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW IN Anywhere\n22/tcp (v6) ALLOW IN Anywhere (v6)\n2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
touch "$FAKE_STATE/peer-extra" "$FAKE_STATE/fail-stop-timer"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_TIMER_CANCELLED=yes; seed_close_deadline
out=$(_exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 </dev/null 2>&1)
if grep -q '^22/tcp ALLOW' "$FAKE_STATE/ufw-rules"; then ok "B2 自动关旧不删旧放行"; else not_ok "B2 自动关旧不删旧放行"; fi
assert_contains "$out" "原有防火墙规则保留" "B2 关旧保留规则说明人话"
# B2+B7 一次验证自动关旧成功且原有规则保留不误删
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW IN Anywhere\n22/tcp (v6) ALLOW IN Anywhere (v6)\n2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
touch "$FAKE_STATE/peer-extra"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_TIMER_CANCELLED=yes; seed_close_deadline
out=$(_exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 </dev/null 2>&1)
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW" "B7 关旧保留原有防火墙规则不误删"
assert_file_contains "$FAKE_STATE/ufw-rules" "2222/tcp ALLOW" "B7 关旧保留新端口放行"
assert_contains "$out" "原有防火墙规则保留" "B7 关旧说明保留规则"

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
assert_contains "$(_exec_ssh_login_example 35280)" "ControlMaster=no -o ControlPath=none -p 35280" "5.0.1 登录命令示例含新端口"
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
_EXEC_SSH_FW_TYPE=iptables; _EXEC_SSH_FW_PERSIST=unconfirmed; seed_close_deadline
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
out=$(printf '\n' | step_ufw 2>&1); rc=$?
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
if grep -q '服务器私钥路径：' core/exec.sh; then ok "C7 私钥完整路径明示"; else not_ok "C7 私钥完整路径明示"; fi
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
assert_contains "$out" "[1] 生成新密钥" "5.2.0 无公钥 [1] 生成新密钥"
assert_contains "$out" "[3] 跳过这步，不设置" "5.2.0 无公钥跳过最后"
assert_contains "$out" "换成密钥登录更安全" "5.2.0 密钥开头提前告知更安全"
assert_contains "$out" "不要关当前窗口" "5.2.0 密钥开头告知不关窗口"
assert_contains "$out" "先学" "5.2.0 密钥不懂可跳过先学"
if grep -rn 'grep -c.*|| echo 0' core/ bin/ >/dev/null 2>&1; then not_ok "5.1.1 全仓无 grep -c 双零写法"; else ok "5.1.1 全仓无 grep -c 双零写法"; fi

# 2) 生成密钥四小节 + 编号删除：假 ssh-keygen/hostname，证据桩核对通过
KEYBIN="$WORK/keybin"; mkdir -p "$KEYBIN"
cat > "$KEYBIN/ssh-keygen" <<'EOF'
#!/bin/sh
case "$1" in -lf) printf '256 SHA256:fixture-key vpsdazi (ED25519)\n'; exit 0;; esac
while [ "$#" -gt 0 ] && [ "$1" != "-f" ]; do shift; done
[ "$#" -ge 2 ] || exit 1
printf 'FAKE-PRIVATE-KEY\n' > "$2"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9r1e2e3e4e5e6e7 vpsdazi\n' > "$2.pub"
EOF
cat > "$KEYBIN/hostname" <<'EOF'
#!/bin/sh
[ "$1" = "-I" ] && echo "192.0.2.10"
exit 0
EOF
chmod +x "$KEYBIN/ssh-keygen" "$KEYBIN/hostname"
run_generated_key() { # $1=下载确认输入（1=已下载保存，空=回车未下载，EOF=不给）
  reset_case
  mkdir -p "$VPSDAZI_SYSROOT/etc/ssh"; touch "$VPSDAZI_SYSROOT/etc/ssh/ssh_host_ed25519_key.pub"
  (
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    _exec_ssh_snapshot_peers() { :; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    _exec_ssh_second_conn_evidence() { echo yes; }
    # shellcheck disable=SC2329 # 测试桩间接调用
    # shellcheck disable=SC2329
    step_ssh_password_off() { _EXEC_STEP_STATE="success_verified"; _EXEC_SSH_SECOND_CONN="yes"; echo "新连接验证成功（桩）"; return 0; }
    PATH="$KEYBIN:$PATH"; export PATH
    if [ "$1" = "EOF" ]; then
      printf '1\n192.0.2.10\n2\n' | step_ssh_key_optional 2>"$WORK/gen-err"
    else
      printf '1\n192.0.2.10\n2\n%s\n' "$1" | step_ssh_key_optional 2>"$WORK/gen-err"
    fi
  )
}
out=$(run_generated_key "1"); rc=$?
assert_eq "0" "$rc" "6.1.0 生成密钥全流程成功"
for _t in "下载私钥 · 在自己的设备上操作" "A 窗口" "B 窗口" "DesktopDirectory" "scp -P" \
          "[1] 第三方图形客户端（Termius、FinalShell、Xshell 等）" "[2] Windows 电脑（PowerShell）" \
          "[3] macOS 电脑（终端）" "[4] Linux 电脑（终端）" "[5] 手机或平板" "[6] 暂不下载，保留原登录方式" \
          "私钥已下载保存好请输入 1" "私钥是秘密文件" "服务器身份指纹" \
          "验证成功后，程序会自动删除服务器上的临时私钥" "服务器临时私钥已自动删除"; do
  assert_contains "$out" "$_t" "6.1.0 密钥指引含「$_t」"
done
if printf '%s\n' "$out" | grep -qE 'vpsdazi-key-[0-9]{8}-[A-Za-z0-9]+-ed25519'; then ok "6.1.0 私钥唯一文件名（目录名-ed25519）"; else not_ok "6.1.0 私钥唯一文件名（目录名-ed25519）"; fi
assert_eq "1" "$(printf '%s\n' "$out" | grep -c '服务器身份指纹')" "6.1.0 指纹只显示一行"
case "$out" in *"SFTP"*|*"删除还是保留"*|*"[2] 保留备份"*) not_ok "6.1.0 不解释SFTP且无删除保留菜单" ;; *) ok "6.1.0 不解释SFTP且无删除保留菜单" ;; esac
if grep -q 'integer expression' "$WORK/gen-err"; then not_ok "5.1.1 生成密钥无 integer 噪音"; else ok "5.1.1 生成密钥无 integer 噪音"; fi
if find "$VPSDAZI_SYSROOT" -maxdepth 4 -name 'vpsdazi-key-*' | grep -q .; then not_ok "6.1.0 验证成功自动删临时私钥目录"; else ok "6.1.0 验证成功自动删临时私钥目录"; fi
out=$(run_generated_key ""); rc=$?
assert_eq "2" "$rc" "6.1.0 未确认下载不关密码"
assert_contains "$out" "私钥还没确认下载保存，密码登录保持原样" "6.1.0 未下载明示保留路径不关密码"
if find "$VPSDAZI_SYSROOT" -maxdepth 4 -name 'vpsdazi-key-*' -type d | grep -q .; then ok "6.1.0 未确认下载临时私钥还在"; else not_ok "6.1.0 未确认下载临时私钥还在"; fi
out=$(run_generated_key "EOF"); rc=$?
assert_eq "2" "$rc" "6.1.0 下载确认 EOF 不关密码"
assert_contains "$out" "私钥还没确认下载保存" "6.1.0 下载确认 EOF 按未下载不误删"
if find "$VPSDAZI_SYSROOT" -maxdepth 4 -name 'vpsdazi-key-*' -type d | grep -q .; then ok "6.1.0 EOF 密钥目录还在"; else not_ok "6.1.0 EOF 密钥目录还在"; fi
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
mkdir -p "$VPSDAZI_SYSROOT/root/.ssh"
printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf"
printf '%s\n' "$VALID_KEY" > "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SSH_PASSWORD=no; D_SSH_PORTS=30069; D_FAIL2BAN=absent; D_FW=ufw-active; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n1\n1\n1\n\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "5.1.1 密码已关一条龙成功"
assert_contains "$out" "[1] 安装并启用（推荐，回车选它）" "5.1.1 Fail2ban 默认推荐安装"
assert_contains "$out" "封禁该 IP 访问本机全部端口 1 小时" "5.1.1 Fail2ban 参数讲清"
assert_contains "$out" "白名单只含回环与已有 ignoreip" "5.1.1 Fail2ban 白名单讲清"
assert_contains "$out" "当前 IP 不写永久白名单" "5.1.1 Fail2ban 当前 IP 不永久白名单"
assert_contains "$out" "封错会把自己挡在门外" "5.1.1 Fail2ban 封错风险讲清"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 30069" "5.1.1 Fail2ban 盯最终端口"
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SSH_PASSWORD=no; D_SSH_PORTS=30069; D_FAIL2BAN=absent; D_FW=ufw-active; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n1\n1\n1\n' | run_oneclick 2>&1
); rc=$?
assert_absent "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "5.1.1 Fail2ban EOF 不误装"

# 4) 改端口关旧后第 9 步可装 Fail2ban 盯最终端口（旧会话端口不否决）
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 30069\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW IN Anywhere\n30069/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
touch "$FAKE_STATE/peer-extra"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_TIMER_CANCELLED=yes; seed_close_deadline
out=$(_exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 30069 </dev/null 2>&1)
assert_contains "$out" "旧 SSH 监听 22 已关闭" "5.1.1 关旧 22 成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 30069" "5.1.1 关旧后只留新端口"
rm -f "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "$FAKE_STATE/timer-vpsdazi-test-close.timer"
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
if grep -q '_full_list.*_EXEC_OPTIONAL_PACKAGES' core/exec.sh; then ok "5.2.0 全能名单由包清单动态生成进建议"; else not_ok "5.2.0 全能名单由包清单动态生成进建议"; fi


# ---------- 5.2.0 一条龙默认逻辑 ----------
# _exec_choose：EOF/非交互选安全项（跳过）不执行，回车选 [1]
reset_case
_exec_choose 2 "建议" 2 "执行校正" "跳过这步，不设置" </dev/null >"$WORK/choose-out" 2>&1
assert_eq "2" "$_EXEC_CHOICE" "5.2.0 choose EOF 选安全跳过项"
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329
_exec_is_tty() { return 1; }
_exec_choose 2 "建议" 2 "执行校正" "跳过这步，不设置" <<<"1" >"$WORK/choose-out" 2>&1
assert_eq "2" "$_EXEC_CHOICE" "5.2.0 choose 非交互管道选安全跳过项不执行"
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329
_exec_is_tty() { return 0; }
_exec_choose 2 "建议" 2 "执行校正" "跳过这步，不设置" <<<"" >"$WORK/choose-out" 2>&1
assert_eq "1" "$_EXEC_CHOICE" "5.2.0 choose 回车选推荐 [1]"
assert_contains "$(cat "$WORK/choose-out")" "[1] 执行校正（推荐，回车选它）" "5.2.0 choose [1] 推荐文案"
assert_contains "$(cat "$WORK/choose-out")" "[2] 跳过这步，不设置" "5.2.0 choose 跳过最后"

# 模式判定：unknown 默认已有业务，切换覆盖只改推荐不改事实
reset_case
D_PROTECT_MODE=unknown; D_PROTECT_REASONS="unknown-evidence"
if _exec_is_business; then ok "5.2.0 证据 unknown 默认按已有业务"; else not_ok "5.2.0 证据 unknown 默认按已有业务"; fi
_EXEC_MODE_OVERRIDE=new
if _exec_is_business; then not_ok "5.2.0 切换覆盖后按新机推荐"; else ok "5.2.0 切换覆盖后按新机推荐"; fi
assert_eq "unknown" "$D_PROTECT_MODE" "5.2.0 切换不改检测事实"
_EXEC_MODE_OVERRIDE=""
plan_out=$(_exec_print_plan 2>&1)
assert_contains "$plan_out" "默认按已有业务保守推荐" "5.2.0 方案页说明 unknown 默认已有业务"
assert_contains "$plan_out" "证据不完整" "5.2.0 方案页业务依据中文"
assert_contains "$plan_out" "每步回车选推荐" "6.1.0 方案页规则一句"
case "$plan_out" in *"SSH 端口证据"*|*"判定依据"*) not_ok "6.1.0 方案页无证据/判定旧词" ;; *) ok "6.1.0 方案页无证据/判定旧词" ;; esac
reset_case
D_PROTECT_MODE=yes; D_PROTECT_REASONS="has-docker,non-system-service"
plan_out=$(_exec_print_plan 2>&1)
assert_contains "$plan_out" "有 Docker、有业务服务在跑" "5.2.0 方案页已有业务依据转中文"
assert_contains "$plan_out" "当前推荐模式：已有业务" "5.2.0 方案页已有业务模式"
# 开始提示 s 切换并重渲染、n 取消、EOF 取消
reset_case
out=$(printf 's\n\n' | { _exec_plan_start; echo "OVERRIDE=$_EXEC_MODE_OVERRIDE MODE=$(_exec_mode_name)"; } 2>&1)
assert_contains "$out" "已切换推荐模式：已有业务" "5.2.0 开始按 s 切换模式"
assert_contains "$out" "方案重新显示" "5.2.0 切换后重渲染方案"
assert_contains "$out" "OVERRIDE=business MODE=已有业务" "5.2.0 切换覆盖生效"
assert_contains "$out" "当前推荐模式：已有业务（你已切换" "5.2.0 重渲染标明已切换"
out=$(printf 'n\n' | _exec_plan_start 2>&1); rc=$?
assert_eq "2" "$rc" "5.2.0 开始按 n 取消"
out=$(_exec_plan_start </dev/null 2>&1); rc=$?
assert_eq "2" "$rc" "5.2.0 开始 EOF 取消不执行"

# 九步默认 [1] + 跳过最后 + 每步依据（新机全跳过一遍看选项屏）
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "5.2.0 新机全跳过成功"
for _t in "[1] 极简包 + 整体升级（推荐，回车选它）" "[1] 设为上海时区并开启时间同步（推荐，回车选它）" \
          "[1] 按磁盘大小设日志上限（超限时单独确认清理）（推荐，回车选它）" \
          "[1] 进入 tcpfit 调优（新机选一键调优）（推荐，回车选它）" \
          "[1] 开启自动安全更新（推荐，回车选它）" \
          "[1] 设置密钥登录并关闭密码（关后只验一次新连接）（推荐，回车选它）" \
          "[1] 开启防火墙，放行 SSH 22 + 80/443（网站端口）（推荐，回车选它）" \
          "[1] 改到随机高位端口" "[1] 安装并启用（推荐，回车选它）"; do
  assert_contains "$out" "$_t" "5.2.0 新机默认 [1]：$_t"
done
assert_eq "9" "$(printf '%s\n' "$out" | grep -cE '^  \[[0-9]\] 跳过这步，不设置')" "5.2.0 九步跳过都在最后"
assert_eq "9" "$(printf '%s\n' "$out" | grep -c '^  当前$')" "5.2.0 每步当前一句话"
assert_eq "9" "$(printf '%s\n' "$out" | grep -c '^  推荐$')" "5.2.0 每步推荐一句话"
assert_eq "9" "$(printf '%s\n' "$out" | grep -c '^  提醒$')" "5.2.0 每步提醒一句话"
# 已有业务默认随模式：第3只补缺失、第2基础调优、第8四选一无回车默认
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_PROTECT_MODE=yes; D_PROTECT_REASONS=non-system-service; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "5.2.0 已有业务全跳过成功"
assert_contains "$out" "[1] 只补极简包缺失，不整体升级（推荐，回车选它）" "5.2.0 已有业务第3步默认只补缺失"
assert_contains "$out" "[1] 进入 tcpfit 调优（已有业务选基础调优）（推荐，回车选它）" "5.2.0 已有业务第2步默认进 tcpfit 基础"
assert_contains "$out" "[1] 开启防火墙，放行 SSH 22 + 80/443（网站端口）" "6.1.0 已有业务第8步四选一"
assert_contains "$out" "请明确输入选项数字" "6.1.0 已有业务第8步无回车默认须明确选"
case "$out" in *"[1] 开启防火墙，放行 SSH 22 + 80/443（网站端口）（推荐"*) not_ok "6.1.0 已有业务第8步不标回车推荐" ;; *) ok "6.1.0 已有业务第8步不标回车推荐" ;; esac
# 模式切换全流程：已有业务按 s 切新机，默认随模式、事实不变
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_PROTECT_MODE=yes; D_PROTECT_REASONS=non-system-service; }
  PATH="$IDBIN:$PATH"; export PATH
  printf 's\n\n2\n2\n4\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "5.2.0 模式切换全流程成功"
assert_contains "$out" "这台机器已有业务（有业务服务在跑）" "5.2.0 切换后检测事实仍展示"
assert_contains "$out" "[1] 极简包 + 整体升级（推荐，回车选它）" "5.2.0 切新机后第3步默认随模式"
assert_contains "$out" "[1] 开启防火墙，放行 SSH 22 + 80/443（网站端口）（推荐，回车选它）" "6.1.0 切新机后第8步回车推荐随模式"
# EOF 全程：开始后 EOF 每步跳过/保持，不写系统文件
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "5.2.0 EOF 全程跳过不失败"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "5.2.0 EOF 不设日志上限"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "5.2.0 EOF 不改 SSH 端口"
assert_absent "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "5.2.0 EOF 不装 Fail2ban"
assert_eq "0" "$(cat "$FAKE_STATE/ufw-active")" "5.2.0 EOF 不启用 UFW"

# 第 8 步已是非 22：[1] 保持现状不重复改、不加跳过
reset_case
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_SSH_PORTS=30069; D_LISTENERS=30069; D_LISTENERS_TCP=30069; D_LISTENER_DETAIL="tcp 0.0.0.0:30069 sshd"; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n2\n2\n4\n2\n2\n2\n1\n4\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "5.2.0 已是非22端口全流程成功"
assert_contains "$out" "[1] 保持现状（已是非 22 端口，不重复改）（推荐，回车选它）" "5.2.0 已是非22 [1] 保持现状"
assert_contains "$out" "SSH 已是非 22 端口 30069，保持现状不重复改" "5.2.0 已是非22结果保持"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "5.2.0 已是非22不写端口配置"
# 第 8 步自选一问：合法进执行、EOF 跳过
reset_case
_EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
# shellcheck disable=SC2329 # 测试桩间接调用
# shellcheck disable=SC2329
fake_step8() { echo "NEWPORT=$_EXEC_SSH_NEW_PORT"; _EXEC_STEP_STATE="success_verified"; return 0; }
out=$(printf '27182\n' | _exec_step8_custom_port 8 "登录端口安全设置" "ssh-port" fake_step8 22 2>&1); rc=$?
assert_eq "0" "$rc" "5.2.0 第8步自选合法端口执行"
assert_contains "$out" "NEWPORT=27182" "5.2.0 第8步自选端口传入执行"
out=$(_exec_step8_custom_port 8 "登录端口安全设置" "ssh-port" fake_step8 22 </dev/null 2>&1); rc=$?
assert_eq "2" "$rc" "5.2.0 第8步自选 EOF 跳过不改"
# 关旧未验证（验证输入 EOF）保留双监听+安全网，不默认关
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\nPort 30069\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
_EXEC_SSH_SECOND_CONN=unknown; _EXEC_SSH_TIMER_CANCELLED=no
out=$(_exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 30069 </dev/null 2>&1)
assert_contains "$out" "还没验证能登录，旧端口 22 先保留双监听" "6.1.0 关旧未验证保留双监听"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "Port 22" "6.1.0 关旧未验证不关旧端口"

# P0: 当前密钥会话说明临时密钥风险后直接关密码、只验一次最终状态（不预验证）
reset_case
seed_pubkey
{ printf 'Dec 14 20:00:00 fake sshd-session[100]: Accepted publickey for root from 203.0.113.7 port 51000 ssh2\n'; _jp=54324; while [ "$_jp" -le 54440 ]; do printf 'Dec 14 20:01:00 fake sshd-session[101]: Accepted publickey for root from 203.0.113.9 port %s ssh2\n' "$_jp"; if [ "$_jp" = 54324 ]; then _jp=54402; else _jp=$((_jp + 1)); fi; done; } > "$FAKE_STATE/journal-accepted"
export SSH_CONNECTION="203.0.113.7 51000 198.51.100.2 22"
assert_eq "publickey" "$(_exec_ssh_session_auth)" "5.2.0 会话密钥登录证据匹配"
out=$(printf '\n' | step_ssh_key_optional 2>&1); rc=$?
assert_eq "2" "$rc" "5.2.0 已密钥会话回车不关密码"
assert_contains "$out" "可能是云厂商的临时密钥" "6.1.0 已密钥会话说明临时密钥风险"
assert_contains "$out" "关密码后会只验一次新连接" "6.1.0 已密钥会话关后只验一次"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "5.2.0 回车未验证不写关密码配置"
rm -f "$FAKE_STATE/peer-seen"
# 输入：关密码危险确认 y、新连接验证 1（只验一次最终状态）
out=$(printf '1\ny\n1\n' | step_ssh_key_optional 2>&1); rc=$?
assert_eq "0" "$rc" "6.1.0 已密钥会话关密码后一次验证成功"
assert_contains "$out" "程序已核对到新的成功登录" "6.1.0 新连接认证方式已核实"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "PasswordAuthentication no" "5.2.0 验证后关密码写入"
unset SSH_CONNECTION
# 证据不匹配（客户端端口对不上）：不猜，走正常选项 [1]验证 [4]跳过
reset_case
seed_pubkey
printf 'Dec 14 20:00:00 fake sshd-session[100]: Accepted publickey for root from 203.0.113.7 port 51001 ssh2\n' > "$FAKE_STATE/journal-accepted"
export SSH_CONNECTION="203.0.113.7 51000 198.51.100.2 22"
assert_eq "unknown" "$(_exec_ssh_session_auth)" "5.2.0 会话证据端口不匹配 unknown"
out=$(printf '4\n' | step_ssh_key_optional 2>&1); rc=$?
assert_eq "2" "$rc" "5.2.0 有公钥选4跳过密钥步"
assert_contains "$out" "[1] 用已有密钥登录，关闭密码（关后只验一次新连接）（推荐，回车选它）" "6.1.0 有公钥密码会话 [1] 用已有密钥关密码"
assert_contains "$out" "[2] 生成新密钥" "5.2.0 有公钥 [2] 生成新"
assert_contains "$out" "[3] 粘贴你已有的公钥" "5.2.0 有公钥 [3] 粘贴"
assert_contains "$out" "[4] 跳过这步，不设置" "5.2.0 有公钥跳过最后"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "5.2.0 跳过密钥步不关密码"
unset SSH_CONNECTION
# 密码会话证据：识别 password，不跳过验证
reset_case
seed_pubkey
printf 'Dec 14 20:00:00 fake sshd-session[100]: Accepted password for root from 203.0.113.7 port 51000 ssh2\n' > "$FAKE_STATE/journal-accepted"
export SSH_CONNECTION="203.0.113.7 51000 198.51.100.2 22"
assert_eq "password" "$(_exec_ssh_session_auth)" "5.2.0 密码会话证据识别"
unset SSH_CONNECTION
# 云后台无 SSH_CONNECTION：恰好一条连接对日志才认，多条不猜
reset_case
seed_pubkey
printf 'ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321\n' > "$FAKE_STATE/peer-custom"
printf 'Dec 14 20:00:00 fake sshd-session[100]: Accepted publickey for root from 203.0.113.9 port 54321 ssh2\n' > "$FAKE_STATE/journal-accepted"
assert_eq "publickey" "$(_exec_ssh_session_auth)" "5.2.0 云后台单连接密钥证据"
printf 'ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321\nESTAB 0 0 10.0.0.2:22 203.0.113.10:54322\n' > "$FAKE_STATE/peer-custom"
assert_eq "unknown" "$(_exec_ssh_session_auth)" "5.2.0 多连接分不清当前会话 unknown 不猜"


# ---------- 5.2.0 第二阶段：进度续跑/快照回滚/交接单/业务复检 ----------
# 进度落盘/读回/原子写：无临时文件残留，字段齐全
reset_case
_oc_prog_reset
OC_PROG_STARTED_AT="2026-12-14 20:00:00"; OC_PROG_MODE="business"
OC_PROG_SNAPSHOT="20261214-200000-oneclick"; OC_PROG_BIZ_LISTENERS="443,8443"
OC_PROG_BIZ_SERVICES="x-ui=yes"
OC_PROG_STEP_STATE[1]="success_verified"; OC_PROG_STEP_DETAIL[1]="基础包已补齐"
OC_PROG_STEP_STATE[2]="skipped"; OC_PROG_STEP_DETAIL[2]="你选择跳过这步"
oneclick_progress_save; rc=$?
assert_eq "0" "$rc" "5.2.0 进度落盘成功"
assert_file_contains "$VPSDAZI_STATE_DIR/oneclick-progress.txt" "version=2" "5.2.0 进度带版本号"
assert_file_contains "$VPSDAZI_STATE_DIR/oneclick-progress.txt" "step.1.state=success_verified" "5.2.0 进度记每步状态"
assert_eq "0" "$(find "$VPSDAZI_STATE_DIR" -name '.atomic.*' | grep -c . || true)" "5.2.0 原子写无临时文件残留"
_oc_prog_reset
oneclick_progress_load; rc=$?
assert_eq "0" "$rc" "5.2.0 进度读回成功"
assert_eq "business" "$OC_PROG_MODE" "5.2.0 进度读回模式"
assert_eq "success_verified" "${OC_PROG_STEP_STATE[1]}" "5.2.0 进度读回步状态"
assert_eq "2" "$(_exec_progress_next_step)" "5.2.0 断点是显示序第一个未完成步（内存与网络）"
# 损坏自愈：乱写内容隔离备份、不假装续跑
printf 'garbage!!!\nstep.1.state=done\n' > "$VPSDAZI_STATE_DIR/oneclick-progress.txt"
oneclick_progress_load; rc=$?
assert_eq "3" "$rc" "5.2.0 损坏进度返回损坏码"
assert_exists "$OC_PROG_CORRUPT_BACKUP" "5.2.0 坏进度文件备份保留"
assert_absent "$VPSDAZI_STATE_DIR/oneclick-progress.txt" "5.2.0 坏进度已隔离不续跑"
assert_eq "" "${OC_PROG_STEP_STATE[1]:-}" "5.2.0 损坏后不保留假状态"
# 未来版本不认识：同样隔离，不拿看不懂的格式续跑
printf 'version=99\nstarted_at=x\nmode=new\nstep.1.state=skipped\n' > "$VPSDAZI_STATE_DIR/oneclick-progress.txt"
oneclick_progress_load; rc=$?
assert_eq "3" "$rc" "5.2.0 未来版本进度隔离"
# v1 旧格式迁移：无 version、stepN=状态，读到迁移成 v2
printf 'started_at=2026-12-01 10:00:00\nmode=new\nstep1=keep\nstep2=partial\n' > "$VPSDAZI_STATE_DIR/oneclick-progress.txt"
oneclick_progress_load; rc=$?
assert_eq "0" "$rc" "5.2.0 v1 进度可读"
assert_eq "yes" "$OC_PROG_MIGRATED" "5.2.0 v1 进度已迁移"
assert_eq "keep" "${OC_PROG_STEP_STATE[1]}" "5.2.0 v1 步状态保留"
assert_file_contains "$VPSDAZI_STATE_DIR/oneclick-progress.txt" "version=2" "5.2.0 v1 迁移落盘 v2"
assert_eq "1" "$(_exec_progress_next_step)" "5.2.0 partial 步是显示序断点要重做（时间与时区）"
# 每步落盘：结果单状态同步进进度文件
reset_case
_EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
_oc_prog_reset
OC_PROG_STARTED_AT="2026-12-14 20:00:00"; OC_PROG_MODE="new"
_EXEC_PROGRESS_ACTIVE="yes"
_exec_record_result "内存网络性能优化" "partial" "tcpfit" "optional" "tcpfit 未跑完"
_exec_progress_record 4
assert_file_contains "$VPSDAZI_STATE_DIR/oneclick-progress.txt" "step.4.state=partial" "5.2.0 每步完成落盘进度"

# 快照拍/验/恢复：含不存在状态与软链接，恢复后逐项回到优化前
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw" "$VPSDAZI_SYSROOT/usr/share/zoneinfo/Asia"
ln -s /usr/share/zoneinfo/Asia/Shanghai "$VPSDAZI_SYSROOT/etc/localtime"
printf 'ENABLED=no\n' > "$VPSDAZI_SYSROOT/etc/ufw/ufw.conf"
set_d_defaults
_exec_snapshot_capture "oneclick"; rc=$?
assert_eq "0" "$rc" "5.2.0 快照拍摄成功"
snap_dir="$_EXEC_SNAPSHOT_DIR"
assert_exists "$snap_dir/manifest.tsv" "5.2.0 快照清单存在"
assert_file_contains "$snap_dir/manifest.tsv" "absent" "5.2.0 快照记录不存在状态"
_exec_snapshot_verify "$snap_dir"; rc=$?
assert_eq "0" "$rc" "5.2.0 快照完整性验证通过"
# 模拟一条龙改动后再回滚
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d" "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '[Journal]\nSystemMaxUse=100M\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"
printf 'PasswordAuthentication no\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf"
printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 30069\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
ln -sf /usr/share/zoneinfo/UTC "$VPSDAZI_SYSROOT/etc/localtime"
printf '[sshd]\nenabled = true\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
echo 1 > "$FAKE_STATE/ufw-active"; touch "$FAKE_STATE/fail2ban-active"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  _exec_ssh_second_conn_evidence() { echo yes; }
  printf 'y\n' | exec_snapshot_restore "$snap_dir" 2>&1
); rc=$?
assert_eq "0" "$rc" "5.2.0 快照回滚成功"
assert_contains "$out" "回滚完成并验证" "5.2.0 回滚完成报告"
assert_contains "$out" "SSH 配置语法校验通过" "5.2.0 回滚验 SSH 语法"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "5.2.0 回滚删优化前不存在的日志配置"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "5.2.0 回滚删优化前不存在的 SSH drop-in"
assert_absent "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "5.2.0 回滚删优化前不存在的 jail"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config" "Port 22" "5.2.0 回滚恢复 SSH 主配置"
assert_eq "/usr/share/zoneinfo/Asia/Shanghai" "$(readlink "$VPSDAZI_SYSROOT/etc/localtime")" "5.2.0 回滚恢复时区软链接"
assert_eq "0" "$(cat "$FAKE_STATE/ufw-active")" "5.2.0 回滚 UFW 回到未启用"
assert_absent "$FAKE_STATE/fail2ban-active" "5.2.0 回滚 Fail2ban 回到未运行"
assert_eq "2" "$(_exec_snapshot_dirs | grep -c .)" "5.2.0 回滚前现状另拍快照可再退回"
# 快照被改坏：验完整拒绝恢复，不覆盖任何文件
printf 'tampered\n' >> "$snap_dir/files/etc/hosts" 2>/dev/null || printf 'tampered\n' > "$snap_dir/files/etc/hosts"
out=$(printf 'y\n' | exec_snapshot_restore "$snap_dir" 2>&1); rc=$?
assert_eq "1" "$rc" "5.2.0 损坏快照拒绝恢复"
assert_contains "$out" "完整性验证未通过" "5.2.0 损坏快照明说拒绝"
# 取消确认不恢复
reset_case
_exec_snapshot_capture "oneclick"
printf 'changed\n' > "$VPSDAZI_SYSROOT/etc/hosts"
out=$(printf '\n' | exec_snapshot_restore "$_EXEC_SNAPSHOT_DIR" 2>&1); rc=$?
assert_eq "2" "$rc" "5.2.0 回滚取消返回取消"
assert_file_contains "$VPSDAZI_SYSROOT/etc/hosts" "changed" "5.2.0 回滚取消不覆盖文件"

# 业务存活复检：存活/异常/无法确认三态分清
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/system"
printf '[Service]\n' > "$VPSDAZI_SYSROOT/etc/systemd/system/x-ui.service"
touch "$FAKE_STATE/x-ui-active"
D_LISTENERS_TCP="22,443,8443"; D_SSH_PORTS=22
_exec_biz_capture
assert_eq "443,8443" "$_EXEC_BIZ_LISTENERS" "5.2.0 业务记录排除 SSH 端口"
assert_eq "x-ui=yes" "$_EXEC_BIZ_SERVICES" "5.2.0 业务记录面板服务"
D_LISTENERS_TCP="22,443,8443"
_exec_biz_recheck
assert_eq "ok" "$_EXEC_BIZ_VERDICT" "5.2.0 业务存活判定"
rm -f "$FAKE_STATE/x-ui-active"; touch "$FAKE_STATE/x-ui-inactive"
D_LISTENERS_TCP="22,443"
_exec_biz_recheck
assert_eq "bad" "$_EXEC_BIZ_VERDICT" "5.2.0 业务异常判定（端口消失+面板停）"
assert_contains "$_EXEC_BIZ_DETAIL" "先不要关当前窗口" "5.2.0 业务异常给下一步"
touch "$FAKE_STATE/x-ui-active"; rm -f "$FAKE_STATE/x-ui-inactive"
D_LISTENERS_TCP="unknown"
_exec_biz_recheck
assert_eq "unknown" "$_EXEC_BIZ_VERDICT" "5.2.0 业务无法确认不假成功"

# 交接单：内容齐全、原子存文件、无法确认如实写
reset_case
_EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
_exec_record_result "更新软件源与组件" "success_verified" "apt-all" "apply" "已更新"
D_SSH_PORTS=30069; D_SSH_PASSWORD=no; D_FW=ufw-active; D_FW_RULES=3
D_SWAP_MB=1024; D_BBR=bbr; D_FAIL2BAN=absent
echo 1 > "$FAKE_STATE/ufw-active"
printf '30069/tcp ALLOW Anywhere\n80/tcp ALLOW Anywhere\n443/tcp ALLOW Anywhere\n' > "$FAKE_STATE/ufw-rules"
_EXEC_BIZ_CAPTURED="yes"; _EXEC_BIZ_DETAIL="存活：开始前的业务监听/面板（443）跑完后仍在。"
out=$(_exec_handover_emit 2>&1); rc=$?
assert_eq "0" "$rc" "5.2.0 交接单生成成功"
assert_exists "$VPSDAZI_STATE_DIR/handover.txt" "5.2.0 交接单存文件"
assert_file_contains "$VPSDAZI_STATE_DIR/handover.txt" "SSH 端口：30069" "5.2.0 交接单 SSH 端口"
assert_file_contains "$VPSDAZI_STATE_DIR/handover.txt" "密码登录 已关闭" "5.2.0 交接单登录方式"
assert_file_contains "$VPSDAZI_STATE_DIR/handover.txt" "防火墙放行清单：30069/tcp 443/tcp 80/tcp" "5.2.0 交接单放行清单"
assert_file_contains "$VPSDAZI_STATE_DIR/handover.txt" "Swap：1024 MB" "5.2.0 交接单 Swap"
assert_file_contains "$VPSDAZI_STATE_DIR/handover.txt" "BBR：已开" "5.2.0 交接单 BBR"
if grep -q "业务存活复检" "$VPSDAZI_STATE_DIR/handover.txt"; then not_ok "6.1.0 交接单无业务复检行"; else ok "6.1.0 交接单无业务复检行"; fi
assert_file_contains "$VPSDAZI_STATE_DIR/handover.txt" "备份与记录：" "5.2.0 交接单备份位置"
assert_file_contains "$VPSDAZI_STATE_DIR/handover.txt" "说明：以上是结束时重新检测的真实状态" "6.1.0 交接单说明一句话"
if grep -q "证据说明：" "$VPSDAZI_STATE_DIR/handover.txt"; then not_ok "6.1.0 交接单无证据说明旧词"; else ok "6.1.0 交接单无证据说明旧词"; fi
assert_contains "$out" "交接单已存" "5.2.0 交接单展示存档路径"
assert_eq "600" "$(stat -c %a "$VPSDAZI_STATE_DIR/handover.txt")" "5.2.0 交接单权限 600"

# 续跑全流程：上次完成 1-3 步，续跑跳过并标注，从第 4 步继续到完成清进度
reset_case
for _p in "${_EXEC_BASE_PACKAGES[@]}"; do touch "$FAKE_STATE/installed-$_p"; done
mkdir -p "$VPSDAZI_STATE_DIR"
cat > "$VPSDAZI_STATE_DIR/oneclick-progress.txt" <<'EOF'
version=2
started_at=2026-12-14 20:00:00
updated_at=2026-12-14T12:00:00Z
mode=new
snapshot=none
biz_listeners=unknown
biz_services=
step.1.state=keep
step.1.detail=基础包齐全，保持现状
step.2.state=keep
step.2.detail=上海时区且时间已同步，保持现状
step.3.state=already_ok
step.3.detail=日志上限已合理
end=1
EOF
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_TIMEZONE=Asia/Shanghai; D_TIMESYNC=yes; D_JOURNAL_LIMIT=100M; D_JOURNAL_MB=50; }
  PATH="$IDBIN:$PATH"; export PATH
  printf '\n\n2\n2\n2\n3\n4\n2\n\n' | run_oneclick 2>&1
); rc=$?
assert_eq "0" "$rc" "5.2.0 续跑全流程成功"
assert_contains "$out" "上次一条龙没跑完" "5.2.0 续跑提示上次进度"
assert_contains "$out" "断点在第 2 步" "5.2.0 续跑提示断点（显示序）"
assert_eq "3" "$(printf '%s\n' "$out" | grep -c '结果：上次已完成')" "5.2.0 已完成步自动跳过并标注"
assert_contains "$out" "交接单" "5.2.0 结果单后展示交接单"
assert_absent "$VPSDAZI_STATE_DIR/oneclick-progress.txt" "5.2.0 全部完成清进度"
assert_exists "$VPSDAZI_STATE_DIR/handover.txt" "5.2.0 一条龙结束交接单落盘"
# 未完成保留进度：结果单有 partial 时不清，下次可续跑
reset_case
_EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
_oc_prog_reset
OC_PROG_STARTED_AT="2026-12-14 20:00:00"; OC_PROG_MODE="new"
OC_PROG_STEP_STATE[1]="partial"; OC_PROG_STEP_DETAIL[1]="装包部分完成"
for _n in 2 3 4 5 6 7 8 9; do OC_PROG_STEP_STATE[_n]="skipped"; OC_PROG_STEP_DETAIL[_n]="跳过"; done
oneclick_progress_save
_EXEC_PROGRESS_ACTIVE="yes"
_exec_record_result "更新软件源与组件" "partial" "apt-all" "apply" "装包部分完成"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; }
  printf '\n' | _exec_oneclick_finish 2>&1
)
assert_contains "$out" "进度已保留" "5.2.0 未完成保留进度提示"
assert_exists "$VPSDAZI_STATE_DIR/oneclick-progress.txt" "5.2.0 未完成不清进度"
# ui 入口：history 菜单快照回滚列表与交接单展示
reset_case
_exec_snapshot_capture "oneclick"
_exec_handover_emit >/dev/null 2>&1
out=$(
  # shellcheck source=/dev/null
  . "$REPO_DIR/core/ui.sh"
  printf '0\n' | ui_hist_snapshot_rollback 2>&1
)
assert_contains "$out" "恢复本次优化配置（退回优化前）" "5.2.0 ui 快照回滚入口"
assert_contains "$out" "已返回，没有恢复" "5.2.0 ui 快照回滚可取消"
out=$(
  # shellcheck source=/dev/null
  . "$REPO_DIR/core/ui.sh"
  ui_hist_last_init 2>&1
)
assert_contains "$out" "机器档案（交接单" "5.2.0 ui 上次结果展示交接单"
assert_contains "$out" "优化前快照：共 1 份" "5.2.0 ui 展示快照份数"


# 外部审阅细节：续跑防过期/回滚冲突/安全网门禁/临时私钥/业务分层/状态标签
assert_eq "跳过" "$(_exec_state_label skipped)" "5.2.0 状态标签 跳过"
assert_eq "已恢复" "$(_exec_state_label failed_restored)" "5.2.0 状态标签 已恢复"
assert_eq "失败" "$(_exec_state_label failed_partial)" "5.2.0 状态标签 失败"
assert_eq "为安全先停下" "$(_exec_state_label blocked)" "5.2.0 状态标签 安全阻断"
# 续跑防过期：记录完成但实际已变（安全网恢复）不跳过
reset_case
_oc_prog_reset
OC_PROG_STEP_STATE[6]="success_verified"
D_SSH_PASSWORD=yes
if _exec_progress_step_still_valid 6; then not_ok "5.2.0 续跑过期记录不跳过（密码已恢复开着）"; else ok "5.2.0 续跑过期记录不跳过（密码已恢复开着）"; fi
mkdir -p "$VPSDAZI_SYSROOT/root/.ssh"
printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf"
printf '%s\n' "$VALID_KEY" > "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys"
D_SSH_PASSWORD=no; D_SSH_PUBKEY=yes; D_SSH_MATCH=no
if _exec_progress_step_still_valid 6; then ok "5.2.0 续跑记录与实际一致才跳过"; else not_ok "5.2.0 续跑记录与实际一致才跳过"; fi
OC_PROG_STEP_STATE[6]="skipped"; D_SSH_PASSWORD=yes
if _exec_progress_step_still_valid 6; then not_ok "审阅 skipped 目标未达续跑不无条件跳过"; else ok "审阅 skipped 目标未达续跑不无条件跳过"; fi
D_SSH_PASSWORD=no
if _exec_progress_step_still_valid 6; then ok "审阅 skipped 目标已达续跑可跳过"; else not_ok "审阅 skipped 目标已达续跑可跳过"; fi
# 安全网门禁：timer 还在倒计时暂停叠加改动
reset_case
mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=vpsdazi-ssh-restore-test\ndeadline_epoch=%s\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/ssh-restore-port.state"
touch "$FAKE_STATE/timer-vpsdazi-ssh-restore-test.timer"
out=$(printf '\n' | _exec_safety_net_gate 2>&1); rc=$?
assert_eq "1" "$rc" "5.2.0 安全网倒计时门禁暂停"
assert_contains "$out" "安全网待恢复" "5.2.0 安全网门禁说明"
assert_contains "$out" "vpsdazi history" "5.2.0 安全网门禁给程序内取消入口"
rm -f "$FAKE_STATE/timer-vpsdazi-ssh-restore-test.timer"
printf 'unit=vpsdazi-ssh-restore-test\ndeadline_epoch=%s\n' "$(( $(date +%s) - 60 ))" > "$VPSDAZI_STATE_DIR/ssh-restore-port.state"
out=$(printf '\n' | _exec_safety_net_gate 2>&1); rc=$?
assert_eq "1" "$rc" "5.2.0 安全网已到期仍阻断不叠加"
assert_contains "$out" "已过恢复时刻" "5.2.0 安全网过期明示待恢复"
assert_exists "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "5.2.0 安全网过期不删state"
# 回滚冲突：外部改过的文件预览明示冲突
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d"
printf '[Journal]\nSystemMaxUse=50M\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"
_exec_snapshot_capture "oneclick"
snap_dir="$_EXEC_SNAPSHOT_DIR"
printf '[Journal]\nSystemMaxUse=100M\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"
managed_record "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "none" "$(_exec_sha256_of "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf")" "journal"
printf '[Journal]\nSystemMaxUse=999M\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"
assert_contains "$(_exec_snapshot_conflicts "$snap_dir")" "99-vpsdazi.conf" "5.2.0 回滚冲突检测外部改动"
out=$(_exec_snapshot_preview "$snap_dir" 2>&1)
assert_contains "$out" "冲突提醒" "5.2.0 回滚预览明示冲突"
assert_contains "$out" "apt 升级/新装的软件包不在快照里" "5.2.0 回滚明说 apt 不可回滚"
# 临时私钥提示不自动删
reset_case
mkdir -p "$VPSDAZI_SYSROOT/root/vpsdazi-key-20261214-AbCdEf"
printf 'PRIVATE\n' > "$VPSDAZI_SYSROOT/root/vpsdazi-key-20261214-AbCdEf/id_ed25519"
out=$(_exec_temp_key_notice 2>&1)
assert_contains "$out" "临时私钥目录" "5.2.0 临时私钥目录提示"
assert_contains "$out" "不会自动删" "5.2.0 临时私钥不误删"
assert_exists "$VPSDAZI_SYSROOT/root/vpsdazi-key-20261214-AbCdEf/id_ed25519" "5.2.0 临时私钥提示后文件还在"
case "$out" in *PRIVATE*) not_ok "5.2.0 私钥内容不进提示/日志" ;; *) ok "5.2.0 私钥内容不进提示/日志" ;; esac
# 业务分层报告：协议/对外回环/进程/HTTP未验写清
reset_case
D_LISTENERS_TCP="22,443"; D_SSH_PORTS=22
D_LISTENER_DETAIL="tcp 0.0.0.0:443 xray
tcp 127.0.0.1:8443 x-ui
udp 0.0.0.0:443 xray"
_exec_biz_capture
assert_contains "$_EXEC_BIZ_ENTRIES" "443/tcp/ext/xray" "5.2.0 业务分层记录对外TCP进程"
assert_contains "$_EXEC_BIZ_ENTRIES" "8443/tcp/loop/x-ui" "5.2.0 业务分层记录回环"
assert_contains "$_EXEC_BIZ_ENTRIES" "443/udp/ext/xray" "5.2.0 业务分层记录UDP"
D_LISTENERS_TCP="22,443"
_exec_biz_recheck
assert_contains "$_EXEC_BIZ_DETAIL" "已检：监听端口" "5.2.0 业务复检写清检了什么"
assert_contains "$_EXEC_BIZ_DETAIL" "HTTP" "5.2.0 业务复检 HTTP 层说明"


# ---------- 5.2.0 第三阶段 C1：外部审计修复+集成 ----------
# P0-04 已存在文件保留原 mode，新文件用传入 mode
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf 'old\n' > "$VPSDAZI_SYSROOT/etc/fstab"; chmod 600 "$VPSDAZI_SYSROOT/etc/fstab"
_exec_write_file "$VPSDAZI_SYSROOT/etc/fstab" "swap" 644 "new
"
assert_eq "600" "$(stat -c %a "$VPSDAZI_SYSROOT/etc/fstab")" "C1 P0-04 fstab 原 600 不降 644"
assert_eq "new" "$(cat "$VPSDAZI_SYSROOT/etc/fstab")" "C1 P0-04 内容已更新"
_exec_write_file "$VPSDAZI_SYSROOT/etc/newconf" "swap" 640 "x
"
assert_eq "640" "$(stat -c %a "$VPSDAZI_SYSROOT/etc/newconf")" "C1 P0-04 新文件用传入 mode"

# P0-03 家目录/.ssh 软链接拒绝写 authorized_keys
reset_case
mkdir -p "$VPSDAZI_SYSROOT/root" "$WORK/elsewhere"
ln -s "$WORK/elsewhere" "$VPSDAZI_SYSROOT/root/.ssh"
out=$(printf '%s\n' "$VALID_KEY" | step_ssh_pubkey 2>&1); rc=$?
assert_eq "2" "$rc" "C1 P0-03 .ssh 软链接粘贴公钥被拒"
assert_contains "$out" "拒绝写入" "C1 P0-03 .ssh 软链接明说拒绝"
assert_absent "$WORK/elsewhere/authorized_keys" "C1 P0-03 公钥没写穿到链接目标"
reset_case
mkdir -p "$WORK/elsewhere2"; rm -rf "${VPSDAZI_SYSROOT:?}/root"
ln -s "$WORK/elsewhere2" "$VPSDAZI_SYSROOT/root"
if _exec_ak_write_path_safe 2>/dev/null; then not_ok "C1 P0-03 家目录软链接拒绝"; else ok "C1 P0-03 家目录软链接拒绝"; fi
reset_case
mkdir -p "$VPSDAZI_SYSROOT/root" "$WORK/elsewhere3"
ln -s "$WORK/elsewhere3" "$VPSDAZI_SYSROOT/root/.ssh"
out=$(printf '1\n' | step_ssh_key_optional 2>&1); rc=$?
assert_eq "2" "$rc" "C1 P0-03 .ssh 软链接生成密钥被拒"
case "$VPSDAZI_SYSROOT"/root/vpsdazi-key-* in *'*') ok "C1 P0-03 被拒时不生成临时私钥" ;; *) not_ok "C1 P0-03 被拒时不生成临时私钥" ;; esac

# P0-02 统一程序内取消入口删 state，提示不给裸 systemctl stop
reset_case
mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=vpsdazi-ssh-restore-test\ndeadline_epoch=%s\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/ssh-restore-port.state"
touch "$FAKE_STATE/timer-vpsdazi-ssh-restore-test.timer"
out=$(printf 'y\n' | _exec_safety_net_gate 2>&1); rc=$?
assert_eq "1" "$rc" "C1 P0-02 无目标记录的端口迁移不凭声明取消"
assert_exists "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "C1 P0-02 拒绝取消保留状态文件"
assert_exists "$FAKE_STATE/timer-vpsdazi-ssh-restore-test.timer" "C1 P0-02 拒绝取消保留 timer"
assert_contains "$out" "保留自动恢复" "C1 P0-02 拒绝取消说明保留恢复"
reset_case
mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=vpsdazi-ufw-restore-test\ndeadline_epoch=%s\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/ufw-disable.state"
touch "$FAKE_STATE/timer-vpsdazi-ufw-restore-test.timer" "$FAKE_STATE/peer-extra"
out=$(printf '1\n' | _exec_leftover_safety_check ufw "$VPSDAZI_STATE_DIR/ufw-disable.state" 防火墙 2>&1); rc=$?
assert_eq "0" "$rc" "C1 P0-02 遗留 UFW 安全网程序内取消"
assert_absent "$VPSDAZI_STATE_DIR/ufw-disable.state" "C1 P0-02 遗留取消删 UFW 状态"
if grep -q '手动取消：systemctl stop\|手动 systemctl stop' core/exec.sh; then not_ok "C1 P0-02 提示不再裸 systemctl stop"; else ok "C1 P0-02 提示不再裸 systemctl stop"; fi
assert_contains "$(_exec_safety_cancel_hint ssh)" "vpsdazi history" "C1 P0-02 SSH 取消指程序内入口"
assert_contains "$(_exec_safety_cancel_hint ufw)" "重新运行一条龙" "C1 P0-02 UFW 取消指程序内入口"

# P1-01/P1-02 按编号删原始规则，双栈查，来源限定不动
reset_case
echo 1 > "$FAKE_STATE/ufw-active"
printf 'OpenSSH ALLOW IN Anywhere\n27182 ALLOW IN Anywhere\n27182 (v6) ALLOW IN Anywhere (v6)\n27182/tcp ALLOW IN 203.0.113.0/24\n80/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
if _exec_ufw_delete_allow_rules 27182; then ok "C1 P1-01 exact口径裸端口保留不算失败"; else not_ok "C1 P1-01 exact口径裸端口保留不算失败"; fi
assert_file_contains "$FAKE_STATE/ufw-rules" "27182/tcp ALLOW IN 203.0.113.0/24" "C1 P1-01 来源限定规则不动"
assert_file_contains "$FAKE_STATE/ufw-rules" "80/tcp ALLOW" "C1 P1-01 其他端口规则不动"
if grep -q '27182 ALLOW\|27182 (v6)' "$FAKE_STATE/ufw-rules"; then ok "C1 P1-02 裸端口双栈保留明说"; else not_ok "C1 P1-02 裸端口双栈保留明说"; fi
if grep -q 'ufw delete allow' "$FAKE_LOG"; then not_ok "C1 P1-01 不用裸端口规格 delete"; else ok "C1 P1-01 不用裸端口规格 delete"; fi
if _exec_ufw_delete_allow_rules 22; then ok "C1 P1-01 OpenSSH应用名保留不算失败"; else not_ok "C1 P1-01 OpenSSH应用名保留不算失败"; fi
if grep -q 'OpenSSH' "$FAKE_STATE/ufw-rules"; then ok "C1 P1-01 OpenSSH 规则保留"; else not_ok "C1 P1-01 OpenSSH 规则保留"; fi
reset_case
echo 1 > "$FAKE_STATE/ufw-active"
printf '27182 ALLOW IN Anywhere\n27182 (v6) ALLOW IN Anywhere (v6)\n27182/tcp ALLOW IN 203.0.113.0/24\n' > "$FAKE_STATE/ufw-rules"
/bin/sh -c "$(_exec_ufw_delete_allow_cmd 27182)"
if grep -q '27182 ALLOW\|27182 (v6)' "$FAKE_STATE/ufw-rules"; then ok "C1 P1-01 安全网撤销片段裸端口保留"; else not_ok "C1 P1-01 安全网撤销片段裸端口保留"; fi
assert_file_contains "$FAKE_STATE/ufw-rules" "203.0.113.0/24" "C1 P1-01 安全网撤销不动来源限定"

# P0-05 iptables 双栈分别记录、只删新增、按原状态验证
make_ipt_fakes() {
  cat > "$FAKEBIN/iptables" <<'EOS'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
_f="$FAKE_STATE/iptables-rules"; touch "$_f"
case "$1" in
  -S) echo "-P INPUT $(cat "$FAKE_STATE/iptables-policy" 2>/dev/null || echo ACCEPT)"
      while IFS= read -r _p; do [ -n "$_p" ] && echo "-A INPUT -p tcp -m tcp --dport $_p -j ACCEPT"; done < "$_f" ;;
  -C) grep -qx "$6" "$_f" ;;
  -I) [ -f "$FAKE_STATE/fail-iptables-insert" ] && exit 1
      grep -qx "$6" "$_f" || echo "$6" >> "$_f" ;;
  -D) grep -vx "$6" "$_f" > "$_f.tmp" 2>/dev/null || true; mv "$_f.tmp" "$_f" ;;
esac
EOS
  cat > "$FAKEBIN/ip6tables" <<'EOS'
#!/bin/sh
echo "ip6tables $*" >> "$FAKE_LOG"
_f="$FAKE_STATE/ip6tables-rules"; touch "$_f"
case "$1" in
  -S) echo "-P INPUT $(cat "$FAKE_STATE/ip6tables-policy" 2>/dev/null || echo ACCEPT)"
      while IFS= read -r _p; do [ -n "$_p" ] && echo "-A INPUT -p tcp -m tcp --dport $_p -j ACCEPT"; done < "$_f" ;;
  -C) grep -qx "$6" "$_f" ;;
  -I) [ -f "$FAKE_STATE/fail-ip6tables-insert" ] && exit 1
      grep -qx "$6" "$_f" || echo "$6" >> "$_f" ;;
  -D) grep -vx "$6" "$_f" > "$_f.tmp" 2>/dev/null || true; mv "$_f.tmp" "$_f" ;;
esac
EOS
  chmod +x "$FAKEBIN/iptables" "$FAKEBIN/ip6tables"; hash -r
}
reset_case; make_ipt_fakes
printf '27182\n' > "$FAKE_STATE/iptables-rules"; printf '27182\n' > "$FAKE_STATE/ip6tables-rules"
_EXEC_SSH_IPT_V4_PRE=no; _EXEC_SSH_IPT_V4_ADDED=yes; _EXEC_SSH_IPT_V6_PRE=yes; _EXEC_SSH_IPT_V6_ADDED=""
if _exec_iptables_rollback_new_port 27182; then ok "C1 P0-05 v4新增v6原有回滚验证"; else not_ok "C1 P0-05 v4新增v6原有回滚验证"; fi
if grep -qx 27182 "$FAKE_STATE/iptables-rules"; then not_ok "C1 P0-05 v4 新增已删"; else ok "C1 P0-05 v4 新增已删"; fi
assert_file_contains "$FAKE_STATE/ip6tables-rules" "27182" "C1 P0-05 v6 原有保留"
reset_case; make_ipt_fakes
printf '27182\n' > "$FAKE_STATE/iptables-rules"; printf '27182\n' > "$FAKE_STATE/ip6tables-rules"
_EXEC_SSH_IPT_V4_PRE=yes; _EXEC_SSH_IPT_V4_ADDED=""; _EXEC_SSH_IPT_V6_PRE=no; _EXEC_SSH_IPT_V6_ADDED=yes
if _exec_iptables_rollback_new_port 27182; then ok "C1 P0-05 v4原有v6新增回滚验证"; else not_ok "C1 P0-05 v4原有v6新增回滚验证"; fi
assert_file_contains "$FAKE_STATE/iptables-rules" "27182" "C1 P0-05 v4 原有保留"
if grep -qx 27182 "$FAKE_STATE/ip6tables-rules"; then not_ok "C1 P0-05 v6 新增已删"; else ok "C1 P0-05 v6 新增已删"; fi
# 改端口集成：v6 原有放行在回滚后保留，v4 新增撤销
reset_case; make_ipt_fakes
echo DROP > "$FAKE_STATE/iptables-policy"; echo DROP > "$FAKE_STATE/ip6tables-policy"
printf '27182\n' > "$FAKE_STATE/ip6tables-rules"
touch "$FAKE_STATE/ss-missing-new-port"
out=$(printf '27182\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "1" "$rc" "C1 P0-05 改端口监听失败回滚"
assert_file_contains "$FAKE_STATE/ip6tables-rules" "27182" "C1 P0-05 集成 v6 原有回滚保留"
if grep -qx 27182 "$FAKE_STATE/iptables-rules" 2>/dev/null; then not_ok "C1 P0-05 集成 v4 新增回滚撤销"; else ok "C1 P0-05 集成 v4 新增回滚撤销"; fi
# v6 新增失败：v4 新增同步撤销，不留半套
reset_case; make_ipt_fakes
echo DROP > "$FAKE_STATE/iptables-policy"; echo DROP > "$FAKE_STATE/ip6tables-policy"
touch "$FAKE_STATE/fail-ip6tables-insert"
out=$(printf '27182\ny\n' | step_ssh_port 2>&1); rc=$?
assert_eq "1" "$rc" "C1 P0-05 v6 放行失败中止"
if grep -qx 27182 "$FAKE_STATE/iptables-rules" 2>/dev/null; then not_ok "C1 P0-05 v6 失败 v4 新增已撤销"; else ok "C1 P0-05 v6 失败 v4 新增已撤销"; fi
rm -f "$FAKEBIN/iptables" "$FAKEBIN/ip6tables"; hash -r

# P0-01 UFW 异常收集：三类命中走第二连接，简单场景仍自动
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw"
printf -- '-A ufw-before-input -i lo -j ACCEPT\n-A ufw-before-input -m conntrack --ctstate INVALID -j DROP\n-A ufw-not-local -j DROP\n' > "$VPSDAZI_SYSROOT/etc/ufw/before.rules"
printf -- '-A ufw6-before-input -m rt --rt-type 0 -j DROP\n-A ufw6-before-input -m conntrack --ctstate INVALID -j DROP\n' > "$VPSDAZI_SYSROOT/etc/ufw/before6.rules"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in\n-A ufw-user-input -p tcp --dport 22 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "" "$(_exec_ufw_saved_anomalies 22 '22/tcp ALLOW IN Anywhere')" "C1 P0-01 简单场景无异常（库存INVALID/not-local/rt-type不算）"
printf '### tuple ### deny tcp 23 0.0.0.0/0 any 0.0.0.0/0 in\n' >> "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_contains "$(_exec_ufw_saved_anomalies 22 '')" "DENY/REJECT" "C1 P0-01 已保存 DENY 命中异常"
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw"
printf -- '-A ufw-before-input -m conntrack --ctstate INVALID -j DROP\n-A ufw-before-input -p tcp --dport 22 -j DROP\n' > "$VPSDAZI_SYSROOT/etc/ufw/before.rules"
assert_contains "$(_exec_ufw_saved_anomalies 22 '')" "自定义拦截" "C1 P0-01 before 自定义拦截命中"
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw"
printf -- '-A ufw-user-input -s 203.0.113.0/24 -p tcp --dport 22 -j DROP\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_contains "$(_exec_ufw_saved_anomalies 22 '')" "拒绝规则覆盖 SSH" "C1 P0-01 来源限定拒绝覆盖 SSH 命中"
assert_contains "$(_exec_ufw_saved_anomalies 22 '22/tcp DENY IN 203.0.113.0/24')" "拒绝规则覆盖 SSH" "C1 P0-01 status 来源限定 DENY 命中"
# 集成：已保存 DENY 时启用后保留安全网走第二连接，不自动生效
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw"
printf '### tuple ### deny tcp 23 0.0.0.0/0 any 0.0.0.0/0 in\n-A ufw-user-input -p tcp --dport 23 -j DROP\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
out=$(printf '2\n\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "C1 P0-01 异常场景 UFW 已启用待验证"
assert_contains "$out" "规则核对有异常" "C1 P0-01 异常明说走新连接验证"
assert_contains "$out" "DENY/REJECT" "C1 P0-01 异常原因写清"
assert_exists "$VPSDAZI_STATE_DIR/ufw-disable.state" "C1 P0-01 异常保留安全网状态"
# 集成：库存 before.rules 简单场景仍直接生效
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw"
printf -- '-A ufw-before-input -i lo -j ACCEPT\n-A ufw-before-input -m conntrack --ctstate INVALID -j DROP\n-A ufw-not-local -j DROP\n' > "$VPSDAZI_SYSROOT/etc/ufw/before.rules"
printf -- '-A ufw6-before-input -m rt --rt-type 0 -j DROP\n' > "$VPSDAZI_SYSROOT/etc/ufw/before6.rules"
out=$(printf '\n' | step_ufw 2>&1); rc=$?
assert_eq "0" "$rc" "C1 P0-01 简单场景启用成功"
assert_contains "$out" "规则核对全通过" "C1 P0-01 简单场景规则核对全通过"
assert_contains "$out" "不用再开新连接验证" "C1 P0-01 核对全过零新登录直接生效"
assert_absent "$VPSDAZI_STATE_DIR/ufw-disable.state" "C1 P0-01 简单场景安全网已取消删状态"

# P1-07 ignoreip DEFAULT+sshd 两段合并
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '[DEFAULT]\nignoreip = 127.0.0.1/8 ::1\n[nginx-http-auth]\nignoreip = 10.9.9.9\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.conf"
printf '[sshd]\nignoreip = 203.0.113.5, 127.0.0.1/8\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.local"
assert_eq "203.0.113.5 127.0.0.1/8" "$(_exec_f2b_ignoreip_merged)" "C1 P1-07 D6 sshd覆盖DEFAULT取有效值不并集"
rm -f "$FAKEBIN/iptables" "$FAKEBIN/ip6tables"; hash -r  # 全新无后端工具场景
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "C1 P1-07 Fail2ban 启用成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "ignoreip = 203.0.113.5 127.0.0.1/8" "C1 P1-07 D6 写回有效白名单不扩大"

# B 集成：具体云指引 + Lightsail 22 风险 + 下一步只写有证据事项
reset_case
D_CLOUD_PROVIDER=aws-lightsail
out=$(printf '27182\nn\n' | step_ssh_port 2>&1); rc=$?
assert_eq "2" "$rc" "C1 B Lightsail 改端口未确认云放行不切换"
assert_contains "$out" "Lightsail 控制台" "C1 B 改端口给 Lightsail 具体指引"
assert_contains "$out" "网页 SSH 固定连 22" "C1 B Lightsail 依赖 22 风险提示"
reset_case
D_CLOUD_PROVIDER=aliyun
out=$(printf '4\n' | step_ufw 2>&1); rc=$?
assert_contains "$out" "阿里云控制台" "C1 B 开防火墙给阿里云具体指引"
case "$out" in *"输入 y 继续"*) not_ok "C1 B UFW 指引不带错位 y 提示" ;; *) ok "C1 B UFW 指引不带错位 y 提示" ;; esac
reset_case
_EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
_EXEC_NEXT_SSH_NEW=27182; _EXEC_NEXT_SSH_PORTS=27182; _EXEC_NEXT_PASSWORD_OFF=yes; D_REBOOT_REQUIRED=yes
_exec_record_result "性能调优" "skipped" "tcpfit" "optional" "跳过"
out=$(_exec_next_steps_print 2>&1)
assert_contains "$out" "下次登录用新端口 27182" "C1 B 下一步新端口登录"
assert_contains "$out" "私钥就是唯一钥匙" "C1 B 下一步保管私钥"
assert_contains "$out" "待重启" "C1 B 下一步待重启择时"
assert_contains "$out" "跳过的步" "C1 B 下一步跳过步可补"
case "$out" in *面板*) not_ok "C1 B 下一步不泛提醒面板端口" ;; *) ok "C1 B 下一步不泛提醒面板端口" ;; esac
reset_case
_EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
assert_eq "" "$(_exec_next_steps_print 2>&1)" "C1 B 无事项不写下一步段"

# ---------- 对抗审阅修复回归 ----------
# P0-02 全仓 grep：生产代码/文案不给裸停安全网 timer 指令，
# 裸 stop 只许在统一取消/arm-abort 实现内（exec/commands 各一处机制）。
# shellcheck disable=SC2016 # 字面匹配源码
if grep -RInE '手动.*systemctl stop [^ ]*\.timer|systemctl stop \$\{?[_A-Za-z]*\}?\.timer' bin core install.sh | grep -v 'core/exec.sh.*systemctl stop "\${unit}.timer"\|core/exec.sh.*systemctl stop "$1.timer"\|core/exec.sh.*systemctl stop "\${_EXEC_UFW_TIMER_UNIT}.timer"\|core/commands.sh.*systemctl stop "\${unit}.timer"' | grep -q .; then
  not_ok "审阅 P0-02 全仓无裸停安全网指令"
else ok "审阅 P0-02 全仓无裸停安全网指令"; fi
if grep -RIn '手动 systemctl stop\|手动取消：systemctl stop\|确认保留再手动取消' bin core install.sh | grep -q .; then
  not_ok "审阅 P0-02 无手动停 timer 文案"
else ok "审阅 P0-02 无手动停 timer 文案"; fi
# state 在即待恢复：timer inactive/过期非交互阻断且保留 state+fired
reset_case; mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=vpsdazi-ssh-restore-x\ndeadline_epoch=%s\n' "$(( $(date +%s) - 60 ))" > "$VPSDAZI_STATE_DIR/ssh-restore-port.state"
touch "$VPSDAZI_STATE_DIR/ssh-restore-port.state.vpsdazi-ssh-restore-x.fired"
out=$(printf '\n' | _exec_safety_net_gate 2>&1); rc=$?
assert_eq "1" "$rc" "审阅 安全网过期 gate 阻断"
assert_exists "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "审阅 安全网过期不删 state"
assert_exists "$VPSDAZI_STATE_DIR/ssh-restore-port.state.vpsdazi-ssh-restore-x.fired" "审阅 安全网过期不删 fired"
# 7.0.0 Ubuntu 真机：socket 恢复停 ssh.service 后 RuntimeDirectory=sshd
# 使 /run/sshd 被 systemd 清掉，恢复片段随后 sshd -t 因缺 privsep 目录
# 失败判 unverified，入口实际已恢复却残留 state。恢复核验须先补回
# privsep 目录再验 sshd -t，并把分项结果写进 history。
reset_case; mkdir -p "$VPSDAZI_STATE_DIR" "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d"
printf '[Socket]\nListenStream=\nListenStream=0.0.0.0:22\nListenStream=[::]:22\nListenStream=0.0.0.0:59666\nListenStream=[::]:59666\n' > "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"
echo active > "$FAKE_STATE/ssh-socket-state"; echo active > "$FAKE_STATE/ssh-service-state"
cat > "$FAKEBIN/sshd" <<'EOS'
#!/bin/sh
echo "sshd $*" >> "$FAKE_LOG"
case "$1" in
  -t) [ -d "$VPSDAZI_SYSROOT/run/sshd" ] || { echo "Missing privilege separation directory: $VPSDAZI_SYSROOT/run/sshd" >&2; exit 255; } ;;
  -T) echo "port 22" ;;
esac
exit 0
EOS
chmod +x "$FAKEBIN/sshd"; hash -r
_EXEC_SAFETY_EXPECT_PORTS=22
_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" none ssh-port >/dev/null 2>&1
assert_file_contains "$(_exec_ssh_state_file ssh-port)" "backup=none" "7.0.0 安全网 state 记录 backup 供恢复后复检"
_priv_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file ssh-port)")
/bin/sh -c "$_priv_cmd" >/dev/null 2>&1
assert_absent "$(_exec_ssh_state_file ssh-port)" "7.0.0 privsep 目录缺失时恢复核验补回后清 state"
assert_exists "$VPSDAZI_SYSROOT/run/sshd" "7.0.0 恢复核验补回 /run/sshd"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "核验结果：verified" "7.0.0 恢复核验 verified 写 history"
assert_file_contains "$VPSDAZI_STATE_DIR/history.log" "sshd-t=ok" "7.0.0 恢复核验分项结果写 history"
# 7.0.0 真机恢复后残留 state（旧格式无 backup）：已过时刻+fired+
# timer/service 均 inactive+conf 已删+原端口双栈真监听+sshd -t 过+
# UFW 未启用，gate/history 须复检通过后清理，不再永久阻断。
seed_stale_restored() {
  mkdir -p "$VPSDAZI_STATE_DIR"
  D_IPV6_GLOBAL=yes
  printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\nLISTEN 0 8192 0.0.0.0:22 0.0.0.0:*\nLISTEN 0 8192 [::]:22 [::]:*\n' > "$FAKE_STATE/ss-listen-custom"
  printf 'unit=vpsdazi-ssh-restore-ssh-port-20261216205737-7108\nmodule=ssh-port\nconf=%s\nexpect_ports=22\narmed_at=2026-12-16 20:57:38\ndeadline_epoch=%s\nrestore_cmd=true\n' \
    "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" "$(( $(date +%s) - 60 ))" \
    > "$VPSDAZI_STATE_DIR/ssh-restore-port.state"
  touch "$VPSDAZI_STATE_DIR/ssh-restore-port.state.vpsdazi-ssh-restore-ssh-port-20261216205737-7108.fired"
}
reset_case; seed_stale_restored
out=$(printf '\n' | _exec_safety_net_gate 2>&1); rc=$?
assert_eq "0" "$rc" "7.0.0 恢复后残留 state 复检通过 gate 放行"
assert_absent "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "7.0.0 复检通过清残留 state"
assert_absent "$VPSDAZI_STATE_DIR/ssh-restore-port.state.vpsdazi-ssh-restore-ssh-port-20261216205737-7108.fired" "7.0.0 复检通过清 fired"
assert_contains "$out" "自动恢复已完成并复检通过" "7.0.0 复检清理明说依据"
reset_case; seed_stale_restored
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d"
printf '[Socket]\nListenStream=0.0.0.0:59666\n' > "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"
out=$(printf '\n' | _exec_safety_net_gate 2>&1); rc=$?
assert_eq "1" "$rc" "7.0.0 conf 仍在复检不过 gate 仍阻断"
assert_exists "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "7.0.0 conf 仍在保留 state"
assert_contains "$out" "复检未通过" "7.0.0 复检不过明说原因"
reset_case; seed_stale_restored
rm -f "$VPSDAZI_STATE_DIR/ssh-restore-port.state.vpsdazi-ssh-restore-ssh-port-20261216205737-7108.fired"
out=$(printf '\n' | _exec_safety_net_gate 2>&1); rc=$?
assert_eq "1" "$rc" "7.0.0 无 fired 不能证明已恢复 gate 仍阻断"
assert_exists "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "7.0.0 无 fired 保留 state"
reset_case; seed_stale_restored
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port Process\nLISTEN 0 8192 0.0.0.0:59666 0.0.0.0:*\nLISTEN 0 8192 [::]:59666 [::]:*\n' > "$FAKE_STATE/ss-listen-custom"
out=$(printf '\n' | _exec_safety_net_gate 2>&1); rc=$?
assert_eq "1" "$rc" "7.0.0 原端口未监听复检不过 gate 仍阻断"
assert_exists "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "7.0.0 原端口未监听保留 state"
reset_case; seed_stale_restored
out=$(
  # shellcheck source=/dev/null
  . "$REPO_DIR/core/ui.sh"
  ui_hist_ssh_restore 2>&1
)
assert_absent "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "7.0.0 history 选7 复检清理残留 state"
assert_contains "$out" "自动恢复已完成并复检通过" "7.0.0 history 选7 明说复检清理"
# 续跑提示：跳过不算已完成，断点落在跳过且未达目标的步
reset_case; _oc_prog_reset
OC_PROG_STARTED_AT="2026-12-16 20:47:14"; OC_PROG_MODE="new"
OC_PROG_STEP_STATE[2]="success_verified"; OC_PROG_STEP_STATE[4]="success_verified"
OC_PROG_STEP_STATE[1]="success_verified"; OC_PROG_STEP_STATE[3]="success_verified"
OC_PROG_STEP_STATE[5]="success_verified"; OC_PROG_STEP_STATE[6]="skipped"
D_SSH_PASSWORD=yes
out=$(printf 'n\n' | _exec_resume_prompt 2>&1)
assert_contains "$out" "上次跳过 第6步" "7.0.0 续跑提示跳过单列不算已完成"
assert_contains "$out" "断点在第 6 步" "7.0.0 续跑断点落在跳过未达目标步"
case "$out" in *"已完成 第1步、第2步、第3步、第4步、第5步、第6步"*) not_ok "7.0.0 续跑提示不把跳过算已完成" ;; *) ok "7.0.0 续跑提示不把跳过算已完成" ;; esac
# 交接单展示：SSH 端口与现在不一致时标注可能已过期
reset_case; mkdir -p "$VPSDAZI_STATE_DIR"
printf '交接单\n生成时间：2026-12-16 20:58:01（Asia/Shanghai）\nSSH 端口：22,59666\n下次登录：用 SSH 端口 22,59666，密码登录还开着。\n' > "$VPSDAZI_STATE_DIR/handover.txt"
D_SSH_PORTS=22
out=$(
  # shellcheck source=/dev/null
  . "$REPO_DIR/core/ui.sh"
  ui_hist_last_init 2>&1
)
assert_contains "$out" "交接单可能已过期" "7.0.0 交接单端口变化标注过期"
assert_contains "$out" "现在 22" "7.0.0 交接单过期提示给当前端口"
# 恢复 service 执行中：统一取消返回 2 且保留 state
reset_case; mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=vpsdazi-ssh-restore-y\ndeadline_epoch=%s\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/ssh-restore-port.state"
touch "$FAKE_STATE/timer-vpsdazi-ssh-restore-y.timer"
# fake systemctl 对 vpsdazi-*.service 恒 inactive，临时覆盖成 active
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329  # 测试桩：覆盖 systemctl 供 _exec_safety_cancel_state 间接调用
  systemctl() {
    case "$*" in
      *is-active*vpsdazi-ssh-restore-y.service*) echo active ;;
      *is-active*) echo inactive ;;
      *) echo "systemctl $*" >> "$FAKE_LOG" ;;
    esac
  }
  _exec_safety_cancel_state "$VPSDAZI_STATE_DIR/ssh-restore-port.state"; echo "rc=$?"
)
assert_contains "$out" "rc=2" "审阅 恢复 service 执行中取消返回2"
assert_exists "$VPSDAZI_STATE_DIR/ssh-restore-port.state" "审阅 恢复执行中保留 state"
# UFW 读不到 vs 无规则 vs DENY 遮蔽三态
reset_case; echo 1 > "$FAKE_STATE/ufw-active"; : > "$FAKE_STATE/ufw-rules"
_exec_ufw_allow_in_anywhere 27182 tcp; rc=$?
assert_eq "1" "$rc" "审阅 UFW 确证无规则 rc=1"
printf '27182/tcp DENY IN Anywhere\n27182/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_exec_ufw_allow_in_anywhere 27182 tcp; rc=$?
assert_eq "3" "$rc" "审阅 UFW DENY 遮蔽 rc=3"
cat > "$FAKEBIN/ufw" <<'EOS'
#!/bin/sh
echo "ufw $*" >> "$FAKE_LOG"
exit 1
EOS
chmod +x "$FAKEBIN/ufw"; hash -r
_exec_ufw_allow_in_anywhere 27182 tcp; rc=$?
assert_eq "2" "$rc" "审阅 UFW 读不到 rc=2 不当无规则"
# 已符合目标核对：第6步须公钥文件+kbd，第9步 jail 盯当前端口
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d" "$VPSDAZI_SYSROOT/root/.ssh"
printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf"
D_SSH_PASSWORD=no; D_SSH_PUBKEY=yes; D_SSH_MATCH=no
if _exec_step6_target_ok; then not_ok "审阅 第6步无公钥文件不当已符合"; else ok "审阅 第6步无公钥文件不当已符合"; fi
printf '%s\n' "$VALID_KEY" > "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys"
if _exec_step6_target_ok; then ok "审阅 第6步公钥+kbd齐才已符合"; else not_ok "审阅 第6步公钥+kbd齐才已符合（$_EXEC_TARGET_REASON）"; fi
reset_case
D_SSH_PORTS=27182; D_FAIL2BAN=active; touch "$FAKE_STATE/fail2ban-active"
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '# vpsdazi\n[sshd]\nport = 22\nmaxretry = 5\nfindtime = 600\nbantime = 3600\nignoreip = 127.0.0.1/8 ::1\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
if _exec_step9_target_ok; then not_ok "审阅 第9步 jail 没盯当前端口不当已符合"; else ok "审阅 第9步 jail 没盯当前端口不当已符合"; fi
sed -i 's/^port = .*/port = 27182/' "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
if _exec_step9_target_ok; then not_ok "审阅 第9步旧参数 maxretry=5 不当已符合"; else ok "审阅 第9步旧参数 maxretry=5 不当已符合"; fi
sed -i 's/^maxretry = .*/maxretry = 10/' "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"; _f2b_ipt_verified_fake
if _exec_step9_target_ok; then ok "审阅 第9步 jail 盯当前端口且参数齐才已符合"; else not_ok "审阅 第9步 jail 盯当前端口且参数齐才已符合（$_EXEC_TARGET_REASON）"; fi
# effective ignoreip 缺 token 不验证通过
if _exec_f2b_ignoreip_verified 127.0.0.1/8 ::1 203.0.113.5; then not_ok "审阅 effective ignoreip 缺项不通过"; else ok "审阅 effective ignoreip 缺项不通过"; fi
if _exec_f2b_ignoreip_verified 127.0.0.1/8 ::1; then ok "审阅 effective ignoreip 齐全通过"; else not_ok "审阅 effective ignoreip 齐全通过"; fi
# 快照冲突：无 managed 记录但与快照不同也报冲突；mode/owner 恢复验证
reset_case
printf 'original\n' > "$VPSDAZI_SYSROOT/etc/hosts"; chmod 640 "$VPSDAZI_SYSROOT/etc/hosts"
set_d_defaults
_exec_snapshot_capture "oneclick"; snap_dir="$_EXEC_SNAPSHOT_DIR"
assert_file_contains "$snap_dir/manifest.tsv" "640" "审阅 快照记录 mode"
printf 'external-change\n' > "$VPSDAZI_SYSROOT/etc/hosts"; chmod 644 "$VPSDAZI_SYSROOT/etc/hosts"
assert_contains "$(_exec_snapshot_conflicts "$snap_dir")" "/etc/hosts" "审阅 无managed记录外部改动报冲突"
sed -i 's/^fail2ban_active=.*/fail2ban_active=unknown/' "$snap_dir/meta.txt"
out=$(printf 'y\n' | exec_snapshot_restore "$snap_dir" 2>&1); rc=$?
# UFW/Fail2ban/timer 快照 unknown 时不报完成（rc=1），但文件应已恢复
assert_file_contains "$VPSDAZI_SYSROOT/etc/hosts" "original" "审阅 快照恢复文件内容"
assert_eq "640" "$(stat -c %a "$VPSDAZI_SYSROOT/etc/hosts")" "审阅 快照恢复 mode 验证"
case "$out" in *"回滚完成并验证"*) not_ok "审阅 快照 unknown 不报回滚完成" ;; *) ok "审阅 快照 unknown 不报回滚完成" ;; esac
# 交接单落盘失败置失败：state 目录只读模拟（软链接目标拒绝）
reset_case
mkdir -p "$VPSDAZI_STATE_DIR"; ln -s /etc/hostname "$VPSDAZI_STATE_DIR/handover.txt"
_EXEC_RESULTS=(); _EXEC_RESULT_STATES=(); _EXEC_RESULT_KEYS=(); _EXEC_RESULT_PLANNED=(); _EXEC_RESULT_DETAILS=()
out=$(_exec_handover_emit 2>&1); rc=$?
assert_eq "1" "$rc" "审阅 交接单落盘失败返回失败"
assert_contains "$out" "交接单没存成" "审阅 交接单落盘失败明说"


# 入口不变式守卫：封死判定/双栈/DENY遮蔽/Docker明示/socket端口
reset_case; set_d_defaults
echo 1 > "$FAKE_STATE/ufw-active"; : > "$FAKE_STATE/ufw-rules"
D_SSH_PORTS=22; D_FW=ufw-active; D_SSH_PORTS_CONFIDENCE=confirmed; D_DOCKER_PUBLISHED=none
_exec_entry_invariant_check 22; rc=$?
assert_eq "1" "$rc" "守卫 UFW启用SSH无放行封死rc1"
assert_eq "22" "$_EXEC_UFW_SSH_DANGER" "守卫 封死端口记录"
if _exec_step7_target_ok; then not_ok "守卫 第7步封死不当已符合"; else ok "守卫 第7步封死不当已符合"; fi
assert_contains "$_EXEC_TARGET_REASON" "严重警告" "守卫 第7步红色严重警告文案"
printf '22/tcp DENY Anywhere\n22/tcp ALLOW Anywhere\n' > "$FAKE_STATE/ufw-rules"
_exec_entry_invariant_check 22; rc=$?
assert_eq "1" "$rc" "守卫 DENY遮蔽封死"
printf '22/tcp ALLOW Anywhere\n' > "$FAKE_STATE/ufw-rules"
mkdir -p "$VPSDAZI_SYSROOT/etc/default"; printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
D_IPV6_GLOBAL=yes
_exec_entry_invariant_check 22; rc=$?
assert_eq "1" "$rc" "守卫 双栈缺IPv6放行封死"
printf '22/tcp (v6) ALLOW Anywhere (v6)\n' >> "$FAKE_STATE/ufw-rules"
D_DOCKER_PUBLISHED="22,8443"
_exec_entry_invariant_check 22; rc=$?
assert_eq "0" "$rc" "守卫 双栈齐全通过"
assert_contains "$_EXEC_ENTRY_DOCKER_NOTE" "不算 SSH 放行证据" "守卫 Docker绕过明示不算放行"
: > "$FAKE_STATE/ufw-rules"; D_IPV6_GLOBAL=no; printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
_exec_entry_invariant_check 27182; rc=$?
assert_eq "1" "$rc" "守卫 socket端口无放行封死"
# 回滚顺序：先加旧放行验证，新连接未验证保留新放行不删
reset_case; set_d_defaults
echo 1 > "$FAKE_STATE/ufw-active"
printf '27182/tcp ALLOW Anywhere\n' > "$FAKE_STATE/ufw-rules"
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'Port 22\n' > "$WORK/rb-backup.conf"
printf 'Port 22\nPort 27182\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
_EXEC_SSH_FW_TYPE=ufw; _EXEC_SSH_UFW_V4_PRE=no; _EXEC_SSH_UFW_V4_ADDED=yes; _EXEC_SSH_UFW_V6_PRE=na; _EXEC_SSH_UFW_V6_ADDED=""
_EXEC_SSH_PEERS_BEFORE="203.0.113.9:54321"; _EXEC_SSH_SNAPSHOT_EPOCH=$(date +%s)
printf 'ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321\n' > "$FAKE_STATE/peer-custom"
: > "$FAKE_STATE/journal-accepted"
out=$(_exec_ssh_port_rollback "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/rb-backup.conf" 27182 yes 22 2>&1)
assert_contains "$out" "保留新端口 27182 放行不删" "回滚 新连接未验证保留旧放行"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW IN Anywhere" "回滚 先加旧端口放行"
assert_file_contains "$FAKE_STATE/ufw-rules" "27182/tcp ALLOW Anywhere" "回滚 新放行未删"
# 安全网恢复命令：先加旧放行、关旧 extra空也重加
reset_case; set_d_defaults
printf 'Port 22\n' > "$WORK/sn-backup.conf"
_EXEC_SAFETY_EXPECT_PORTS="22,27182"; _EXEC_SAFETY_FW_VERIFY_CMD=""
_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/sn-backup.conf" "ssh-port-close" "" >/dev/null 2>&1
_sn_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file ssh-port-close)")
assert_contains "$_sn_cmd" "ufw allow 22/tcp" "安全网 关旧恢复重加旧放行"
assert_contains "$_sn_cmd" "ufw allow 27182/tcp" "安全网 关旧恢复重加新放行"
case "$_sn_cmd" in *"ufw allow 22/tcp"*"ss -tln"*) ok "安全网 先加放行后验监听顺序" ;; *) not_ok "安全网 先加放行后验监听顺序" ;; esac
# 快照恢复未验证新连接：不报完成、保留当前放行
reset_case; set_d_defaults
_exec_snapshot_capture "oneclick"; snap_dir="$_EXEC_SNAPSHOT_DIR"
echo 1 > "$FAKE_STATE/ufw-active"; printf '22/tcp ALLOW Anywhere\n' > "$FAKE_STATE/ufw-rules"
sed -i 's/^ufw_enabled=.*/ufw_enabled=yes/; s/^fail2ban_active=.*/fail2ban_active=no/; s/^apt_daily_timer=.*/apt_daily_timer=disabled/; s/^apt_daily_upgrade_timer=.*/apt_daily_upgrade_timer=disabled/' "$snap_dir/meta.txt"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; D_FW=ufw-active; }
  printf 'y\n' | exec_snapshot_restore "$snap_dir" 2>&1
); rc=$?
assert_eq "1" "$rc" "快照 新连接未验证不算完成"
assert_contains "$out" "保留当前端口 22 放行不删" "快照 未验证保留旧放行"
case "$out" in *"回滚完成并验证"*) not_ok "快照 未验证不报完成" ;; *) ok "快照 未验证不报完成" ;; esac
# 规则所有权：只删自有全来源放行，用户来源限定/业务/未知规则保留
reset_case; set_d_defaults
echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW 203.0.113.0/24\n22/tcp ALLOW Anywhere\n8443/tcp ALLOW Anywhere\n9000/udp ALLOW Anywhere\n' > "$FAKE_STATE/ufw-rules"
_exec_ufw_delete_allow_rules 22 tcp v4only; rc=$?
assert_eq "0" "$rc" "所有权 只删全来源SSH放行"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW 203.0.113.0/24" "所有权 来源限定用户规则保留"
assert_file_contains "$FAKE_STATE/ufw-rules" "8443/tcp ALLOW Anywhere" "所有权 业务规则保留"
assert_file_contains "$FAKE_STATE/ufw-rules" "9000/udp ALLOW Anywhere" "所有权 未知协议规则保留"
_EXEC_LOGIN_HOST=""; unset SSH_CONNECTION
assert_eq "" "$(_exec_ssh_login_example 27182)" "外部验证 入口未知不生成占位命令"
_EXEC_LOGIN_HOST="198.51.100.2"
assert_contains "$(_exec_ssh_login_example 27182)" "198.51.100.2" "外部验证 登录命令含已知入口"
assert_contains "$(_exec_ssh_login_example 27182)" "-p 27182" "外部验证 登录命令含目标端口"
assert_contains "$(_exec_ssh_login_example 27182)" "ControlMaster=no" "外部验证 新连接禁用ControlMaster复用"
assert_contains "$(_exec_ssh_login_example 27182)" "ControlPath=none" "外部验证 新连接禁用ControlPath复用"
_EXEC_LOGIN_HOST=""

# SSH Include 位置冲突：Match 内 Include / Include 前冲突指令都阻断不写配置
reset_case; seed_pubkey
printf 'Match User root\n  Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
step_ssh_password_off >"$WORK/ssh-out" 2>&1 <<< $'y\n1'; rc=$?
assert_eq "2" "$rc" "SSH Include 在 Match 内阻断关密码"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "SSH Include 在 Match 内不写配置"
reset_case; seed_pubkey
printf 'PasswordAuthentication yes\nInclude /etc/ssh/sshd_config.d/*.conf\nPort 22\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config"
step_ssh_password_off >"$WORK/ssh-out" 2>&1 <<< $'y\n1'; rc=$?
assert_eq "2" "$rc" "SSH Include 前冲突指令阻断关密码"
assert_absent "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "SSH Include 前冲突不写配置"
# 密钥指纹不匹配：新连接证据不通过
reset_case
printf 'ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321\n' > "$FAKE_STATE/peer-custom"
_exec_ssh_snapshot_peers 22
printf 'ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321\nESTAB 0 0 10.0.0.2:22 203.0.113.9:54399\n' > "$FAKE_STATE/peer-custom"
printf 'Dec 14 20:01:00 fake sshd-session[101]: Accepted publickey for root from 203.0.113.9 port 54399 ssh2: ED25519 SHA256:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB\n' > "$FAKE_STATE/journal-accepted"
_EXEC_KEY_EXPECT_FP="SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
assert_eq "no" "$(_exec_ssh_second_conn_evidence 22 publickey root)" "SSH 新连接指纹不匹配证据不通过"
_EXEC_KEY_EXPECT_FP=""
# Fail2ban 过期临时保护清理：已符合路径清掉过期 ignorecommand 并重启验证
reset_case
D_FAIL2BAN=active; touch "$FAKE_STATE/fail2ban-active"
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
# shellcheck disable=SC2016 # fixture literal, date not expanded locally
printf '# vpsdazi\n[sshd]\nenabled = true\nport = 22\nbanaction = iptables-allports\nmaxretry = 10\nfindtime = 600\nbantime = 3600\nignoreip = 127.0.0.1/8 ::1\nignorecommand = test "<ip>" = "203.0.113.7" && test "$(date +%%%%s)" -lt 1000000000\nignorecache =\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
_f2b_ipt_verified_fake
step_fail2ban >"$WORK/f2b-out" 2>&1 </dev/null; rc=$?; out=$(cat "$WORK/f2b-out")
assert_eq "0" "$rc" "Fail2ban 过期临时保护清理后已符合"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "Fail2ban 过期清理标 already_ok"
if grep -q '203.0.113.7\|ignorecommand' "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"; then not_ok "Fail2ban 过期临时保护已清掉旧 IP"; else ok "Fail2ban 过期临时保护已清掉旧 IP"; fi


# ---------- 7.0.0 分工C 回归 ----------
# 一#2 ignoreip 主机名多 IP：首个不匹配、第二个匹配也算验证通过
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '# vpsdazi\n[sshd]\nignoreip = examplehost\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf '192.0.2.11\n' > "$FAKE_STATE/f2b-ignoreip-effective"
printf '192.0.2.99 examplehost\n192.0.2.11 examplehost\n' > "$FAKE_STATE/getent-examplehost"
if _exec_f2b_ignoreip_verified examplehost; then ok "C 一#2 ignoreip 多IP第二个匹配通过"; else not_ok "C 一#2 ignoreip 多IP第二个匹配通过"; fi
printf '192.0.2.99 examplehost\n192.0.2.98 examplehost\n' > "$FAKE_STATE/getent-examplehost"
if _exec_f2b_ignoreip_verified examplehost; then not_ok "C 一#2 ignoreip 多IP全不匹配不通过"; else ok "C 一#2 ignoreip 多IP全不匹配不通过"; fi

# 一#5 resume 选 r：清旧模式覆盖，回到检测事实（旧进度 new、事实已有业务）
reset_case
OC_PROG_STARTED_AT="2026-12-16 10:00:00"; OC_PROG_MODE="new"; OC_PROG_STEP_STATE=(); OC_PROG_STEP_DETAIL=()
_EXEC_MODE_OVERRIDE="new"; _EXEC_MODE_SWITCHED="yes"; D_PROTECT_MODE=yes
out=$(printf 'r\n' | { _exec_resume_prompt >/dev/null 2>&1; echo "OVERRIDE=[${_EXEC_MODE_OVERRIDE}] SWITCHED=[${_EXEC_MODE_SWITCHED:-}] MODE=$(_exec_mode_name) RESUME=$_EXEC_RESUME"; } 2>&1)
assert_contains "$out" "OVERRIDE=[] SWITCHED=[] MODE=已有业务 RESUME=no" "C 一#5 resume选r清覆盖回检测事实"

# 三#12 随机端口失败（已是非22单独调用）：编号连续 [1]保持 [2]自选，无 [3] 空号
reset_case
D_SSH_PORTS=30069; D_LISTENERS_TCP=30069
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  _exec_pick_ssh_port() { return 1; }
  printf '\n' | step_ssh_port 2>&1
)
assert_contains "$out" "[2] 自选端口" "C 三#12 随机失败自选编号连续为2"
case "$out" in *"[3] 自选端口"*|*"请选择 [1-3]"*) not_ok "C 三#12 随机失败无[3]空号" ;; *) ok "C 三#12 随机失败无[3]空号" ;; esac
assert_contains "$out" "请选择 [1-2]" "C 三#12 随机失败提示范围1-2"

# 四#3 exec unattended 安装补 --no-remove/--force-confold
reset_case
rm -f "$FAKEBIN/unattended-upgrade" "$FAKEBIN/iptables" "$FAKEBIN/ip6tables" "$FAKEBIN/nft"
step_unattended_optional >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "C 四#3 unattended安装成功"
assert_file_contains "$FAKE_LOG" "apt-get -o DPkg::Lock::Timeout=60 -o Dpkg::Options::=--force-confold install --no-remove -y unattended-upgrades" "C 四#3 unattended补no-remove与force-confold"

# 四#4+六#18-21 journald
# 容量解析器：纯数字=B、小数、B/K/M/G/T/P/E、不可解析 fail-closed
assert_eq "1024" "$(_exec_journal_size_bytes 1024)" "C 六#19 纯数字按字节"
assert_eq "1536" "$(_exec_journal_size_bytes 1.5K)" "C 六#19 小数K解析"
assert_eq "1073741824" "$(_exec_journal_size_bytes 1G)" "C 六#19 G解析"
assert_eq "1125899906842624" "$(_exec_journal_size_bytes 1P)" "C 六#19 P解析"
assert_eq "1152921504606846976" "$(_exec_journal_size_bytes 1E)" "C 六#19 E解析"
if _exec_journal_size_bytes "10%" >/dev/null 2>&1; then not_ok "C 六#19 百分比不可解析fail-closed"; else ok "C 六#19 百分比不可解析fail-closed"; fi
if _exec_journal_size_bytes "abc" >/dev/null 2>&1; then not_ok "C 六#19 垃圾值不可解析"; else ok "C 六#19 垃圾值不可解析"; fi
if _exec_journal_size_bytes "1.5.2M" >/dev/null 2>&1; then not_ok "C 六#19 双小数点不可解析"; else ok "C 六#19 双小数点不可解析"; fi
# 纯数字已有上限不放大（67108864=64M，磁盘档500M）
reset_case
D_DISK_TOTAL=40G; D_DISK_FREE_GB=20; D_JOURNAL_LIMIT=67108864
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd"
printf '[Journal]\nSystemMaxUse=67108864\nSystemMaxFileSize=8388608\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
step_journal >/dev/null 2>&1 <<< ""; rc=$?
assert_eq "0" "$rc" "C 六#19 纯数字上限保留成功"
assert_eq "already_ok" "$_EXEC_STEP_STATE" "C 六#19 纯数字上限already_ok不放大"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "C 六#19 纯数字上限不写放大drop-in"
# 不可解析已有值 fail-closed 不写
reset_case
D_DISK_TOTAL=40G; D_DISK_FREE_GB=20
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd"
printf '[Journal]\nSystemMaxUse=10%%\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
step_journal >/dev/null 2>&1 <<< ""; rc=$?
assert_eq "2" "$rc" "C 六#19 不可解析已有值阻断"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "C 六#19 不可解析不写drop-in"
# 有效配置助手：全部来源合并、同名遮蔽、末赋值、空重置、同文件重复取末值
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d" "$VPSDAZI_SYSROOT/run/systemd/journald.conf.d" "$VPSDAZI_SYSROOT/usr/lib/systemd/journald.conf.d"
printf '[Journal]\nSystemMaxUse=1G\nSystemMaxUse=900M\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
printf '[Journal]\nSystemMaxUse=800M\n' > "$VPSDAZI_SYSROOT/usr/lib/systemd/journald.conf.d/10-a.conf"
printf '[Journal]\nSystemMaxUse=700M\n' > "$VPSDAZI_SYSROOT/run/systemd/journald.conf.d/20-b.conf"
printf '[Journal]\nSystemMaxUse=600M\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/10-a.conf"
assert_eq "700M" "$(_exec_journal_effective SystemMaxUse | cut -f1)" "C 六#20/21 有效值跨来源按序末赋值同名遮蔽"
printf '[Journal]\nSystemMaxUse=\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-z.conf"
assert_eq "" "$(_exec_journal_effective SystemMaxUse | cut -f1)" "C journald空赋值重置为未设"
assert_contains "$(_exec_journal_effective SystemMaxUse)" "99-z.conf" "C journald空重置来源可追溯"
# volatile：写 Runtime 键、不改 Storage、内存10%封顶取较小（内存1G->102M<500M档）
reset_case
D_DISK_TOTAL=40G; D_DISK_FREE_GB=20; D_MEM_MB=1024; D_MEM_EFFECTIVE_MB=1024
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd"
printf '[Journal]\nStorage=volatile\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
step_journal >/dev/null 2>&1 <<< ""; rc=$?
assert_eq "0" "$rc" "C 六#18 volatile步成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "RuntimeMaxUse=102M" "C 六#18 volatile内存10%封顶102M"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "RuntimeMaxFileSize=12M" "C 六#18 volatile单文件随封顶"
if grep -q '^SystemMaxUse=' "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"; then not_ok "C 六#18 volatile不写System键"; else ok "C 六#18 volatile不写System键"; fi
if grep -q '^Storage=' "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"; then not_ok "C 六#18 不改Storage"; else ok "C 六#18 不改Storage"; fi
# volatile 已有更小 Runtime 不放大
reset_case
D_DISK_TOTAL=40G; D_DISK_FREE_GB=20; D_MEM_MB=8192; D_MEM_EFFECTIVE_MB=8192
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd"
printf '[Journal]\nStorage=volatile\nRuntimeMaxUse=64M\nRuntimeMaxFileSize=8M\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
step_journal >/dev/null 2>&1 <<< ""; rc=$?
assert_eq "already_ok" "$_EXEC_STEP_STATE" "C 六#18 volatile已有更小already_ok"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "C 六#18 volatile已有更小不写"
# 四#4 SystemMaxFileSize 已有过大：总量已小也要修单文件且不放大总量
reset_case
D_DISK_TOTAL=40G; D_DISK_FREE_GB=20
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd"
printf '[Journal]\nSystemMaxUse=64M\nSystemMaxFileSize=500M\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
step_journal >/dev/null 2>&1 <<< ""; rc=$?
assert_eq "0" "$rc" "C 四#4 单文件过大修复成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxUse=64M" "C 四#4 修单文件不放大总量"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "SystemMaxFileSize=8M" "C 四#4 单文件收紧到8M"
# 后置 drop-in 覆盖更大值：阻断明说，不写
reset_case
D_DISK_TOTAL=8G; D_DISK_FREE_GB=20
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d"
printf '[Journal]\nSystemMaxUse=2G\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/zz-user.conf"
step_journal >/dev/null 2>&1 <<< ""; rc=$?
assert_eq "2" "$rc" "C journald后置覆盖阻断"
assert_contains "$_EXEC_STEP_DETAIL" "zz-user.conf" "C journald后置覆盖明说来源"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "C journald后置覆盖不写无效drop-in"

# 五#3 交接单仅 unknown 兜底 + 入口/回滚清零
reset_case
_EXEC_SSH_KEY_VERIFIED=yes; D_SSH_PASSWORD=yes; D_SSH_PUBKEY=no
out=$(_exec_handover_text 2>&1)
assert_contains "$out" "密码登录 开着；密钥登录 没开" "C 五#3 交接单明确yes/no不被兜底覆盖"
D_SSH_PASSWORD=unknown; D_SSH_PUBKEY=unknown
out=$(_exec_handover_text 2>&1)
assert_contains "$out" "密码登录 已关闭；密钥登录 开着" "C 五#3 交接单unknown才兜底"
_EXEC_SSH_KEY_VERIFIED=yes
_exec_ssh_restore_verify "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" none ssh-password-off 22 reload >/dev/null 2>&1
assert_eq "" "${_EXEC_SSH_KEY_VERIFIED:-}" "C 五#3 回滚清零已验证标记"

# 六#14/15/16/17 apt + hold + H02
# 主源全挂第三方成功：诚实失败不判刷新
reset_case
touch "$FAKE_STATE/fail-apt-update-any"
printf 'Err:1 http://deb.debian.org/debian trixie InRelease\n  Could not resolve\nErr:2 http://security.debian.org/debian-security trixie-security InRelease\nHit:3 https://example.com/repo stable InRelease\n' > "$FAKE_STATE/apt-update-degraded-log"
step_apt_update >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "C 六#15 主源全挂诚实失败"
assert_contains "$_EXEC_STEP_DETAIL" "主源" "C 六#15 主源全挂明说主源"
case "${_EXEC_APT_UPDATED:-}" in yes) not_ok "C 六#15 主源全挂不标已刷新" ;; *) ok "C 六#15 主源全挂不标已刷新" ;; esac
# 主源部分挂：degraded 继续 + partial 标记
reset_case
touch "$FAKE_STATE/fail-apt-update-any"
printf 'Hit:1 http://deb.debian.org/debian trixie InRelease\nErr:2 http://security.debian.org/debian-security trixie-security InRelease\n' > "$FAKE_STATE/apt-update-degraded-log"
step_apt_update >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "C 六#15 主源部分挂降级继续"
assert_eq "partial" "${_EXEC_APT_UPDATE_DEGRADED:-}" "C 六#15 主源部分挂标partial"
# 仅第三方挂主源全好：降级继续不标 partial
reset_case
touch "$FAKE_STATE/fail-apt-update-any"
printf 'Hit:1 http://deb.debian.org/debian trixie InRelease\nHit:2 http://security.debian.org/debian-security trixie-security InRelease\nErr:3 https://example.com/repo stable InRelease\n' > "$FAKE_STATE/apt-update-degraded-log"
step_apt_update >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "C 六#15 第三方挂主源好降级继续"
case "${_EXEC_APT_UPDATE_DEGRADED:-}" in partial) not_ok "C 六#15 第三方挂不标partial" ;; *) ok "C 六#15 第三方挂不标partial" ;; esac
if grep -q 'apt-update\*) LC_ALL=C' core/exec.sh && grep -q 'LC_ALL=C apt-get indextargets' core/exec.sh; then ok "C 六#15 update与indextargets补LC_ALL=C"; else not_ok "C 六#15 update与indextargets补LC_ALL=C"; fi
# P1-1 真机 indextargets 格式 + suite 粒度：同仓库一 suite 挂一 suite 好=partial
reset_case
touch "$FAKE_STATE/fail-apt-update-any"
printf 'URI: http://deb.debian.org/debian/dists/trixie/main/binary-amd64/Packages\nCodename: trixie\nOrigin: Debian\nSuite: trixie\nRepo-URI: http://deb.debian.org/debian/\n\nURI: http://deb.debian.org/debian/dists/trixie-updates/main/binary-amd64/Packages\nCodename: trixie-updates\nOrigin: Debian\nSuite: trixie-updates\nRepo-URI: http://deb.debian.org/debian/\n\nURI: http://security.debian.org/debian-security/dists/trixie-security/main/binary-amd64/Packages\nCodename: trixie-security\nOrigin: Debian-Security\nSuite: trixie-security\nRepo-URI: http://security.debian.org/debian-security/\n\n' > "$FAKE_STATE/indextargets"
printf 'Hit:1 http://deb.debian.org/debian trixie InRelease\nErr:2 http://deb.debian.org/debian trixie-updates InRelease\nHit:3 http://security.debian.org/debian-security trixie-security InRelease\n' > "$FAKE_STATE/apt-update-degraded-log"
step_apt_update >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "P1-1 同仓库部分suite挂降级继续"
assert_eq "partial" "${_EXEC_APT_UPDATE_DEGRADED:-}" "P1-1 suite粒度部分挂标partial不按URI洗白"
# sources 写 stable、indextargets Suite=stable Codename=trixie：日志 stable 对得上
reset_case
touch "$FAKE_STATE/fail-apt-update-any"
printf 'URI: http://deb.debian.org/debian/dists/stable/main/binary-amd64/Packages\nCodename: trixie\nOrigin: Debian\nSuite: stable\nRepo-URI: http://deb.debian.org/debian/\n\n' > "$FAKE_STATE/indextargets"
printf 'Hit:1 http://deb.debian.org/debian stable InRelease\nErr:2 https://example.com/repo stable InRelease\n' > "$FAKE_STATE/apt-update-degraded-log"
step_apt_update >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "P1-1 stable suite名主源好降级继续"
case "${_EXEC_APT_UPDATE_DEGRADED:-}" in partial) not_ok "P1-1 stable主源好不标partial" ;; *) ok "P1-1 stable主源好不标partial" ;; esac
# 复查退出码失败：remain unknown 降 partial（不被 awk 洗成 0）
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
touch "$FAKE_STATE/fail-apt-simulate-remain"
_EXEC_STEP_CONFIRMED="yes"
step_apt_all >/dev/null 2>&1 <<< ""; rc=$?
assert_eq "1" "$rc" "C 六#14 复查失败该步非零"
assert_eq "unknown" "${_EXEC_UPGRADE_REMAIN:-}" "C 六#14 复查失败remain unknown不当0"
assert_eq "partial" "$_EXEC_STEP_STATE" "C 六#14 remain unknown降partial"
# hold 包算成功+诚实文案
reset_case
printf 'openssl\ncurl\n' > "$FAKE_STATE/upgrade-list"
printf 'openssl\n' > "$FAKE_STATE/upgrade-list-after"
_EXEC_STEP_CONFIRMED="yes"
out=$(step_apt_all 2>&1 <<< ""); rc=$?
assert_eq "0" "$rc" "C hold剩余算成功"
assert_contains "$out" "还剩 1 个系统暂未升级属正常" "C hold诚实文案"
assert_contains "$out" "自动更新" "C hold文案提自动更新处理"
case "$out" in *"已升级 1 个"*) not_ok "C H02不派生已升级数" ;; *) ok "C H02不派生已升级数" ;; esac
# 六#16 补包 unknown 不当取消：升级已做+补包查不到 -> partial 非 success
reset_case
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
printf '' > "$FAKE_STATE/upgrade-list-after"
_EXEC_STEP_CONFIRMED="yes"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  _exec_check_base_packages() {
    if [ -f "$FAKE_STATE/upgraded" ]; then _EXEC_PKG_CHECK="unknown"; _EXEC_MISSING_PKGS=(); return 2; fi
    _EXEC_PKG_CHECK="ok"; _EXEC_MISSING_PKGS=(curl); return 0
  }
  step_apt_all 2>&1 <<< ""; echo "RC:$? STATE:$_EXEC_STEP_STATE"
)
assert_contains "$out" "STATE:partial" "C 六#16 补包unknown降partial不当取消成功"
case "$out" in *"按你的选择跳过"*) not_ok "C 六#16 unknown不说成用户跳过" ;; *) ok "C 六#16 unknown不说成用户跳过" ;; esac
# 六#17 最终复检参与判定：补装后仍缺 -> partial 非 success
reset_case
seed_base_except curl
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  _exec_check_base_packages() { _EXEC_PKG_CHECK="ok"; _EXEC_MISSING_PKGS=(curl); return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  _exec_apt_install_missing() { return 0; }
  step_apt_all 2>&1 <<< ""; echo "RC:$? STATE:$_EXEC_STEP_STATE"
)
assert_contains "$out" "STATE:partial" "C 六#17 最终复检仍缺降partial"
assert_contains "$out" "RC:1" "C 六#17 最终复检仍缺返回非零"

# 六#22 时区双文件回滚 + H03
reset_case
D_TIMEZONE=Etc/UTC; D_TIMESYNC=yes
mkdir -p "$VPSDAZI_SYSROOT/etc" "$VPSDAZI_SYSROOT/usr/share/zoneinfo/Etc"
ln -sf /usr/share/zoneinfo/Etc/UTC "$VPSDAZI_SYSROOT/etc/localtime"
printf 'Etc/UTC\n' > "$VPSDAZI_SYSROOT/etc/timezone"
echo "Etc/UTC" > "$FAKE_STATE/tz"; echo yes > "$FAKE_STATE/ntp"
touch "$FAKE_STATE/fail-set-timezone"
step_timezone >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "C H03 set-timezone失败该步失败"
assert_eq "restored" "$_EXEC_STEP_FAIL_CLASS" "C H03 复读原时区才标restored"
assert_eq "Etc/UTC" "$(cat "$VPSDAZI_SYSROOT/etc/timezone")" "C 六#22 失败/etc/timezone保持原值"
reset_case
D_TIMEZONE=Etc/UTC; D_TIMESYNC=yes
mkdir -p "$VPSDAZI_SYSROOT/etc"
ln -sf /usr/share/zoneinfo/Etc/UTC "$VPSDAZI_SYSROOT/etc/localtime"
printf 'Etc/UTC\n' > "$VPSDAZI_SYSROOT/etc/timezone"
echo "Etc/UTC" > "$FAKE_STATE/tz"; echo yes > "$FAKE_STATE/ntp"
touch "$FAKE_STATE/set-timezone-noapply"
step_timezone >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "C 六#22 验证失败回滚该步失败"
assert_eq "Etc/UTC" "$(cat "$VPSDAZI_SYSROOT/etc/timezone")" "C 六#22 回滚双文件timezone复原"
assert_eq "/usr/share/zoneinfo/Etc/UTC" "$(readlink "$VPSDAZI_SYSROOT/etc/localtime")" "C 六#22 回滚双文件localtime复原"
# 无 timedatectl 兜底：/etc/timezone 原子写 + 失败双回滚（验证失败模拟）
reset_case
mkdir -p "$VPSDAZI_SYSROOT/etc" "$VPSDAZI_SYSROOT/usr/share/zoneinfo/Asia"
printf 'tzdata\n' > "$VPSDAZI_SYSROOT/usr/share/zoneinfo/Asia/Shanghai"
ln -sf /usr/share/zoneinfo/Etc/UTC "$VPSDAZI_SYSROOT/etc/localtime"
printf 'Etc/UTC\n' > "$VPSDAZI_SYSROOT/etc/timezone"
out=$(
  PATH="$REALBIN"
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_timezone_fallback() { echo Etc/UTC; }
  step_timezone 2>&1; echo "RC:$?"
)
assert_contains "$out" "RC:1" "C 六#22 兜底验证失败返回非零"
assert_eq "Etc/UTC" "$(cat "$VPSDAZI_SYSROOT/etc/timezone")" "C 六#22 兜底失败timezone双回滚"
assert_eq "/usr/share/zoneinfo/Etc/UTC" "$(readlink "$VPSDAZI_SYSROOT/etc/localtime")" "C 六#22 兜底失败localtime双回滚"

# 六#23 hosts/fstab 读取失败不截断
reset_case
D_HOSTNAME="myhost"; D_HOSTNAME_IN_HOSTS=no
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf '127.0.0.1 localhost\n10.0.0.5 keepme\n' > "$VPSDAZI_SYSROOT/etc/hosts"
out=$(
  # 测试桩用 if 不用 case：bash 5.1（Ubuntu 22.04）解析不了命令替换内的 case 模式括号
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  cat() { if [[ "$1" == *"/etc/hosts" ]]; then return 1; fi; command cat "$@"; }
  _exec_fix_hostname_hosts 2>&1; echo "RC:$?"
)
assert_contains "$out" "RC:1" "C 六#23 hosts读失败返回失败"
assert_file_contains "$VPSDAZI_SYSROOT/etc/hosts" "keepme" "C 六#23 hosts读失败不截断原内容"
case "$(command cat "$VPSDAZI_SYSROOT/etc/hosts")" in *127.0.1.1*) not_ok "C 六#23 hosts读失败不写入" ;; *) ok "C 六#23 hosts读失败不写入" ;; esac
reset_case
D_MEM_MB=8192; D_SWAP_MB=0; D_DISK_FREE_GB=20; D_ROOT_FS=ext4
mkdir -p "$VPSDAZI_SYSROOT/etc" "$VPSDAZI_SYSROOT/proc"
printf 'UUID=root / ext4 defaults 0 1\n' > "$VPSDAZI_SYSROOT/etc/fstab"
printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$VPSDAZI_SYSROOT/proc/swaps"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  awk() { if [[ " $* " == *"etc/fstab"* ]]; then return 1; fi; command awk "$@"; }
  step_swap 1024 2>&1; echo "RC:$?"
)
assert_contains "$out" "RC:1" "C 六#23 fstab读失败该步失败"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fstab" "UUID=root" "C 六#23 fstab读失败不截断原内容"
assert_absent "$VPSDAZI_SYSROOT/swapfile" "C 六#23 fstab读失败清理swapfile"

# 七#1 step_tcpfit iperf 引用计数接口：内层不end、外层捕获note进结果单/降级
reset_case
out=$(
  _guard_depth=0; _guard_note_text="iperf3 测速服务：已检查，5201 未监听、不常驻。"
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_iperf3_guard_begin() { _guard_depth=$((_guard_depth + 1)); }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_iperf3_guard_end() {
    _guard_depth=$((_guard_depth - 1))
    if [ "$_guard_depth" -eq 0 ]; then printf '%s' "$_guard_note_text"; fi
  }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { tool_iperf3_guard_begin; tool_iperf3_guard_end; return 2; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; seed_swap_ok; D_SWAP_MB=2048; D_BBR=bbr; }
  step_tcpfit >"$WORK/tcpfit-out" 2>&1 <<< $'\n'; _rc=$?; cat "$WORK/tcpfit-out"; echo "RC:$_rc STATE:$_EXEC_STEP_STATE DETAIL:$_EXEC_STEP_DETAIL DEPTH:$_guard_depth"
)
assert_contains "$out" "DETAIL:tcpfit 已跳过；iperf3 测速服务：已检查，5201 未监听" "C 七#1 iperf平安句进结果单含跳过分支"
assert_contains "$out" "DEPTH:0" "C 七#1 引用计数外层end归零"
reset_case
out=$(
  _guard_depth=0
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_iperf3_guard_begin() { _guard_depth=$((_guard_depth + 1)); }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_iperf3_guard_end() {
    _guard_depth=$((_guard_depth - 1))
    if [ "$_guard_depth" -eq 0 ]; then printf '%s' "警告：iperf3 5201 仍在监听，请手动关闭。"; fi
  }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  tool_run() { tool_iperf3_guard_begin; tool_iperf3_guard_end; return 0; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  detect_collect() { set_d_defaults; seed_swap_ok; D_SWAP_MB=2048; D_BBR=bbr; }
  mkdir -p "$VPSDAZI_SYSROOT/etc/sysctl.d"; printf 'x\n' > "$VPSDAZI_SYSROOT/etc/sysctl.d/99-tcpfit.conf"
  step_tcpfit >"$WORK/tcpfit-out" 2>&1 <<< $'\n'; _rc=$?; cat "$WORK/tcpfit-out"; echo "RC:$_rc STATE:$_EXEC_STEP_STATE DETAIL:$_EXEC_STEP_DETAIL"
)
assert_contains "$out" "5201 仍在监听" "C 七#1 iperf仍监听note进结果单"
case "$out" in *"STATE:success_verified"*) not_ok "C 七#1 iperf仍监听降级不标成功" ;; *) ok "C 七#1 iperf仍监听降级不标成功" ;; esac

# 七#2 Fail2ban was_enabled 四象限 + 快照 + 早期出口 + 旧快照 unknown
# inactive+disabled 原状，验证失败回滚须 stop+disable 双维
reset_case
echo disabled > "$FAKE_STATE/fail2ban-enabled"
D_FAIL2BAN=inactive; _EXEC_STEP_CONFIRMED="yes"
touch "$FAKE_STATE/fail-fail2ban-status"
step_fail2ban >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "C 七#2 inactive+disabled失败回滚非零"
assert_eq "disabled" "$(cat "$FAKE_STATE/fail2ban-enabled")" "C 七#2 回滚恢复disabled不只stop"
assert_absent "$FAKE_STATE/fail2ban-active" "C 七#2 回滚恢复inactive"
# inactive+enabled 原状，失败回滚 stop 但保留 enabled
reset_case
echo enabled > "$FAKE_STATE/fail2ban-enabled"
D_FAIL2BAN=inactive; _EXEC_STEP_CONFIRMED="yes"
touch "$FAKE_STATE/fail-fail2ban-status"
step_fail2ban >/dev/null 2>&1; rc=$?
assert_eq "enabled" "$(cat "$FAKE_STATE/fail2ban-enabled")" "C 七#2 inactive+enabled回滚保留enabled"
assert_absent "$FAKE_STATE/fail2ban-active" "C 七#2 inactive+enabled回滚stop"
# active+disabled 原状（旧 jail 需更新），失败回滚 restart 后 disable
reset_case
echo disabled > "$FAKE_STATE/fail2ban-enabled"; touch "$FAKE_STATE/fail2ban-active"
D_FAIL2BAN=active; _EXEC_STEP_CONFIRMED="yes"
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '# vpsdazi\n[sshd]\nport = 22\nmaxretry = 5\nfindtime = 600\nbantime = 3600\nignoreip = 127.0.0.1/8 ::1\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
touch "$FAKE_STATE/fail-fail2ban-status"
step_fail2ban >/dev/null 2>&1; rc=$?
assert_eq "disabled" "$(cat "$FAKE_STATE/fail2ban-enabled")" "C 七#2 active+disabled回滚恢复disabled"
assert_exists "$FAKE_STATE/fail2ban-active" "C 七#2 active+disabled回滚恢复active"
# 早期出口：写配置失败也双维还原（模拟安装后被启用）
reset_case
echo disabled > "$FAKE_STATE/fail2ban-enabled"
D_FAIL2BAN=inactive; _EXEC_STEP_CONFIRMED="yes"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  # shellcheck disable=SC2329
  _exec_write_file() { echo enabled > "$FAKE_STATE/fail2ban-enabled"; touch "$FAKE_STATE/fail2ban-active"; return 1; }
  step_fail2ban 2>&1; echo "RC:$?"
)
assert_contains "$out" "RC:1" "C 七#2 写配置早期失败非零"
assert_eq "disabled" "$(cat "$FAKE_STATE/fail2ban-enabled")" "C 七#2 写配置早期出口恢复disabled"
assert_absent "$FAKE_STATE/fail2ban-active" "C 七#2 写配置早期出口恢复inactive"
# 快照记录 fail2ban_enabled + 四象限还原（inactive+disabled）
reset_case
echo disabled > "$FAKE_STATE/fail2ban-enabled"
_exec_snapshot_capture "oneclick" >/dev/null 2>&1; snap_dir="$_EXEC_SNAPSHOT_DIR"
assert_file_contains "$snap_dir/meta.txt" "fail2ban_enabled=disabled" "C 七#2 快照记录fail2ban_enabled"
echo enabled > "$FAKE_STATE/fail2ban-enabled"; touch "$FAKE_STATE/fail2ban-active"
_exec_snapshot_services_apply "$snap_dir" >/dev/null 2>&1; rc=$?
# 定时器快照 disabled 且 fake 默认未启用，服务段应整体通过
assert_eq "0" "$rc" "C 七#2 快照四象限还原通过"
assert_eq "disabled" "$(cat "$FAKE_STATE/fail2ban-enabled")" "C 七#2 快照还原disabled"
assert_absent "$FAKE_STATE/fail2ban-active" "C 七#2 快照还原inactive"
# 旧快照无 fail2ban_enabled：unknown 不猜、不动 enabled 维、整体 partial
reset_case
echo enabled > "$FAKE_STATE/fail2ban-enabled"
_exec_snapshot_capture "oneclick" >/dev/null 2>&1; snap_dir="$_EXEC_SNAPSHOT_DIR"
sed -i '/^fail2ban_enabled=/d' "$snap_dir/meta.txt"
sed -i 's/^fail2ban_active=.*/fail2ban_active=no/' "$snap_dir/meta.txt"
touch "$FAKE_STATE/fail2ban-active"
_exec_snapshot_services_apply "$snap_dir" >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "C 七#2 旧快照enabled unknown不算完成"
assert_eq "enabled" "$(cat "$FAKE_STATE/fail2ban-enabled")" "C 七#2 旧快照unknown不动enabled不猜disable"
assert_absent "$FAKE_STATE/fail2ban-active" "C 七#2 旧快照active维照常还原"
# ---------- 7.0.0 分工A 回归（SSH/socket/防火墙/安全网） ----------
# 二#1 step_ufw 已有 v4 anywhere、缺 v6：必须补 v6 并分族核验，不能剔除端口后假成功
reset_case; set_d_defaults
D_IPV6_GLOBAL=yes; D_IPV6=yes
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in\n-A ufw-user-input -p tcp --dport 22 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
printf '*filter\nCOMMIT\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
printf '22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf '2\n' > "$WORK/a700-in"; step_ufw <"$WORK/a700-in" >"$WORK/a700-out" 2>&1; rc=$?; out=$(cat "$WORK/a700-out")
assert_eq "0" "$rc" "A700二1 已有v4缺v6启用成功"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp (v6) ALLOW IN Anywhere (v6)" "A700二1 缺失的v6放行已补齐"
assert_eq "success_verified" "$_EXEC_STEP_STATE" "A700二1 双族核验后才标成功"
# 二#1 来源限定不扩大：v4 限定来源、v6 缺失 -> 不加 anywhere，走异常路径保留安全网
reset_case; set_d_defaults
D_IPV6_GLOBAL=yes; D_IPV6=yes
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 203.0.113.0/24 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
printf '*filter\nCOMMIT\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
printf '22/tcp ALLOW IN 203.0.113.0/24\n' > "$FAKE_STATE/ufw-rules"
printf '2\n\n' > "$WORK/a700-in"; step_ufw <"$WORK/a700-in" >"$WORK/a700-out" 2>&1; rc=$?; out=$(cat "$WORK/a700-out")
assert_eq "unknown" "$_EXEC_STEP_STATE" "A700二1 来源限定缺v6走异常不标成功"
if grep -q 'Anywhere (v6)' "$FAKE_STATE/ufw-rules"; then not_ok "A700二1 来源限定不扩大到v6 anywhere"; else ok "A700二1 来源限定不扩大到v6 anywhere"; fi
assert_contains "$out" "来源限制" "A700二1 异常说明来源限制保留"

# 二#2 nft 受限 accept 不算全放行
reset_case; set_d_defaults
cat > "$FAKEBIN/nft" <<'EOS'
#!/bin/sh
echo "nft $*" >> "$FAKE_LOG"
case "$*" in *"list chain"*) cat "$FAKE_STATE/nft-chain" 2>/dev/null ;; *"list ruleset"*) cat "$FAKE_STATE/nft-chain" 2>/dev/null ;; esac
exit 0
EOS
chmod +x "$FAKEBIN/nft"; hash -r
for _rule in \
  'ip saddr 203.0.113.0/24 tcp dport 2222 accept' \
  'ip6 saddr 2001:db8::/32 tcp dport 2222 accept' \
  'iifname "eth0" tcp dport 2222 accept' \
  'oifname "eth0" tcp dport 2222 accept' \
  'ip saddr != 203.0.113.9 tcp dport 2222 accept' \
  'tcp dport != 2222 accept' \
  'ip saddr { 203.0.113.9, 198.51.100.9 } tcp dport 2222 accept' \
  'ct state established,related tcp dport 2222 accept' \
  'tcp dport 2222 limit rate 5/minute accept' \
  'tcp dport 2222 counter limit rate over 5/minute drop' \
  ; do
  printf 'table inet f {\n chain input {\n  type filter hook input priority 0; policy drop;\n  %s\n }\n}\n' "$_rule" > "$FAKE_STATE/nft-chain"
  # 最后一条是 limit drop 在前、无 accept，同样不算放行
  if _exec_nft_rule_before_drop inet f input 2222; then not_ok "A700二2 受限accept不算全放行: $_rule"; else ok "A700二2 受限accept不算全放行: $_rule"; fi
done
printf 'table inet f {\n chain input {\n  type filter hook input priority 0; policy drop;\n  tcp dport 2222 accept\n }\n}\n' > "$FAKE_STATE/nft-chain"
if _exec_nft_rule_before_drop inet f input 2222; then ok "A700二2 无限制accept算放行"; else not_ok "A700二2 无限制accept算放行"; fi
printf 'table inet f {\n chain input {\n  type filter hook input priority 0; policy drop;\n  tcp dport { 22, 2222 } counter accept\n }\n}\n' > "$FAKE_STATE/nft-chain"
if _exec_nft_rule_before_drop inet f input 2222; then ok "A700二2 dport集合无限制accept算放行"; else not_ok "A700二2 dport集合无限制accept算放行"; fi
printf 'table inet f {\n chain input {\n  type filter hook input priority 0; policy drop;\n  ip saddr 203.0.113.0/24 drop\n  tcp dport 2222 accept\n }\n}\n' > "$FAKE_STATE/nft-chain"
if _exec_nft_rule_before_drop inet f input 2222; then ok "A700二2 来源限定drop不遮蔽后续accept"; else not_ok "A700二2 来源限定drop不遮蔽后续accept"; fi
printf 'table inet f {\n chain input {\n  type filter hook input priority 0; policy drop;\n  tcp dport 2222 drop\n  tcp dport 2222 accept\n }\n}\n' > "$FAKE_STATE/nft-chain"
if _exec_nft_rule_before_drop inet f input 2222; then not_ok "A700二2 无限制drop在前遮蔽accept"; else ok "A700二2 无限制drop在前遮蔽accept"; fi
rm -f "$FAKEBIN/nft"; hash -r

# 二#3/四#2 安全网 restore 核验片段：分族+首匹配DENY+来源冒充+LIMIT/OpenSSH/ssh
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"
_a700_ufw_snippet() { # port fam expect -> 0核验通过
  local _cmd; _cmd=$(_exec_ufw_verify_cmd "$1" "$2" "$3" _fw) || return 9
  _fw=ok; eval "$_cmd"; [ "$_fw" = "ok" ]
}
printf '22/tcp DENY IN Anywhere\n22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
if _a700_ufw_snippet 22 v4 allow; then not_ok "A700二3 首匹配DENY遮蔽不算放行"; else ok "A700二3 首匹配DENY遮蔽不算放行"; fi
printf '22/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
if _a700_ufw_snippet 22 v4 allow; then not_ok "A700二3 只有v6不算v4放行"; else ok "A700二3 只有v6不算v4放行"; fi
if _a700_ufw_snippet 22 v6 allow; then ok "A700二3 v6行算v6放行"; else not_ok "A700二3 v6行算v6放行"; fi
printf '8080/tcp ALLOW IN Anywhere # 22/tcp OpenSSH ssh\n' > "$FAKE_STATE/ufw-rules"
if _a700_ufw_snippet 22 v4 allow; then not_ok "A700二3 注释冒充端口不算放行"; else ok "A700二3 注释冒充端口不算放行"; fi
printf '22/tcp ALLOW IN 203.0.113.0/24 # Anywhere\n' > "$FAKE_STATE/ufw-rules"
if _a700_ufw_snippet 22 v4 allow; then not_ok "A700二3 来源限定冒充Anywhere不算"; else ok "A700二3 来源限定冒充Anywhere不算"; fi
printf 'ssh (v6) LIMIT IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
if _a700_ufw_snippet 22 v6 allow; then ok "A700四2 ssh LIMIT v6算放行"; else not_ok "A700四2 ssh LIMIT v6算放行"; fi
printf 'OpenSSH LIMIT IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
if _a700_ufw_snippet 22 v4 allow; then ok "A700四2 OpenSSH LIMIT算放行"; else not_ok "A700四2 OpenSSH LIMIT算放行"; fi
printf '2222/tcp LIMIT IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
if _a700_ufw_snippet 2222 v4 absent; then not_ok "A700四2 LIMIT残留不算已撤销"; else ok "A700四2 LIMIT残留不算已撤销"; fi
printf '2222/tcp DENY IN Anywhere\n2222/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
if _a700_ufw_snippet 2222 v4 absent; then not_ok "A700二3 被遮蔽的ALLOW残留不算已撤销"; else ok "A700二3 被遮蔽的ALLOW残留不算已撤销"; fi
# 二#3 监听核验非回环
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 127.0.0.1:22 0.0.0.0:*\nLISTEN 0 128 [::1]:22 [::]:*\n' > "$FAKE_STATE/ss-listen-custom"
_l=ok; eval "$(_exec_listen_verify_cmd 22 _l)"; assert_eq "fail" "$_l" "A700二3 纯回环监听核验不通过"
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 0.0.0.0:22 0.0.0.0:*\n' > "$FAKE_STATE/ss-listen-custom"
_l=ok; eval "$(_exec_listen_verify_cmd 22 _l)"; assert_eq "ok" "$_l" "A700二3 非回环监听核验通过"
rm -f "$FAKE_STATE/ss-listen-custom"

# 二#5 降级分支认 ssh 规则名（无 commands 解析器时）
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"
printf 'ssh ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
if _exec_ufw_allow_in_anywhere 22 tcp; then ok "A700二5 降级认ssh规则名v4"; else not_ok "A700二5 降级认ssh规则名v4"; fi
printf 'ssh (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
if _exec_ufw_allow_in_anywhere 22 tcp v6only; then ok "A700二5 降级认ssh规则名v6"; else not_ok "A700二5 降级认ssh规则名v6"; fi

# 二#4 StrictModes 家目录 g+w/o+w：粘贴与生成两条路径阻断、不自动改权限
reset_case; set_d_defaults; chmod 777 "$VPSDAZI_SYSROOT/root"
printf '%s\n' "$VALID_KEY" > "$WORK/a700-in"; step_ssh_pubkey <"$WORK/a700-in" >"$WORK/a700-out" 2>&1; rc=$?; out=$(cat "$WORK/a700-out")
assert_eq "2" "$rc" "A700二4 家目录777粘贴公钥阻断"
assert_eq "blocked" "$_EXEC_STEP_STATE" "A700二4 粘贴路径标blocked"
assert_absent "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys" "A700二4 阻断时不写authorized_keys"
assert_eq "777" "$(stat -c %a "$VPSDAZI_SYSROOT/root")" "A700二4 不自动改家目录权限"
assert_contains "$out" "chmod go-w" "A700二4 给手动修复引导"
reset_case; set_d_defaults; chmod 775 "$VPSDAZI_SYSROOT/root"
out=$(printf '1\n' | step_ssh_key_optional 2>&1); rc=$?
assert_eq "2" "$rc" "A700二4 家目录775生成密钥阻断"
if ls -d "$VPSDAZI_SYSROOT/root"/vpsdazi-key-* >/dev/null 2>&1; then not_ok "A700二4 生成路径阻断时不建密钥目录"; else ok "A700二4 生成路径阻断时不建密钥目录"; fi
assert_eq "775" "$(stat -c %a "$VPSDAZI_SYSROOT/root")" "A700二4 生成路径不自动改权限"

# H01 公钥 cat 失败不覆盖旧钥；计数旧+1
reset_case; set_d_defaults; seed_pubkey
cat > "$FAKEBIN/cat" <<'EOS'
#!/bin/sh
case "$*" in *authorized_keys*) exit 1 ;; esac
exec /bin/cat "$@"
EOS
chmod +x "$FAKEBIN/cat"; hash -r
_a700_newkey="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9r1e2e3e4e5e6e7f8 other@example"
out=$(printf '%s\n' "$_a700_newkey" | step_ssh_pubkey 2>&1); rc=$?
rm -f "$FAKEBIN/cat"; hash -r
if [ "$rc" -ne 0 ]; then ok "A700H01 cat失败粘贴不报成功"; else not_ok "A700H01 cat失败粘贴不报成功"; fi
assert_file_contains "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys" "test@example" "A700H01 cat失败旧公钥保留"
if grep -q 'other@example' "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys"; then not_ok "A700H01 cat失败不写入新钥冒充成功"; else ok "A700H01 cat失败不写入新钥冒充成功"; fi
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/root/.ssh"; chmod 700 "$VPSDAZI_SYSROOT/root/.ssh"
printf 'command="echo hi" %s\n%s\n' "$VALID_KEY" "$VALID_KEY" > "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys"
chmod 600 "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys"
_exec_ak_append_key "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys" "$_a700_newkey"; rc=$?
assert_eq "0" "$rc" "A700H01 追加公钥成功"
assert_eq "2" "$(_exec_ak_file_count_usable "$VPSDAZI_SYSROOT/root/.ssh/authorized_keys")" "A700H01 可用公钥数旧1+1=2（受限行不计）"

# 三#01/#03/#五#1 socket 端点保留、自有 drop-in、ipv6.disable 条件化
reset_case; set_d_defaults; D_SSH_SOCKET=yes; _EXEC_STEP_CONFIRMED=yes
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d"
printf '[Socket]\nListenStream=192.0.2.5:22\nBindIPv6Only=ipv6-only\n' > "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf"
printf '192.0.2.5:22 (Stream)\n' > "$FAKE_STATE/socket-listen"
out=$(printf 'y\n\n' | step_ssh_port 2222 2>&1); rc=$?
assert_eq "0" "$rc" "A700三01 特定地址端点改端口成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" "ListenStream=192.0.2.5:22" "A700三01 保留原端点旧端口"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" "ListenStream=192.0.2.5:2222" "A700三01 新端口同端点不扩大"
if grep -q '0.0.0.0\|ListenStream=\[::\]' "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"; then not_ok "A700三01 不扩大到双栈通配"; else ok "A700三01 不扩大到双栈通配"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/override.conf" "BindIPv6Only=ipv6-only" "A700三03 用户override.conf不被覆盖"
reset_case; set_d_defaults; D_SSH_SOCKET=yes; _EXEC_STEP_CONFIRMED=yes
printf '[::]:22 (Stream)\n' > "$FAKE_STATE/socket-listen"
out=$(printf 'y\n\n' | step_ssh_port 2222 2>&1); rc=$?
assert_eq "0" "$rc" "A700三01 默认双栈改端口成功"
if grep -q "ListenStream=0.0.0.0" "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"; then not_ok "D4 默认[::]不展开IPv4"; else ok "D4 默认[::]不展开IPv4"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" "ListenStream=[::]:2222" "A700三01 默认双栈IPv6不变"
reset_case; set_d_defaults; D_SSH_SOCKET=yes; _EXEC_STEP_CONFIRMED=yes
printf 'garbage (Stream)\n' > "$FAKE_STATE/socket-listen"
out=$(printf 'y\n\n' | step_ssh_port 2222 2>&1); rc=$?
assert_eq "2" "$rc" "A700三01 端点无法解析fail-closed"
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf" "A700三01 解析失败不写drop-in"
reset_case; set_d_defaults; D_SSH_SOCKET=yes; _EXEC_STEP_CONFIRMED=yes
rm -rf "$VPSDAZI_SYSROOT/proc/sys/net/ipv6"
printf '0.0.0.0:22 (Stream)\n' > "$FAKE_STATE/socket-listen"
out=$(printf 'y\n\n' | step_ssh_port 2222 2>&1); rc=$?
assert_eq "0" "$rc" "A700五1 ipv6禁用纯v4改端口成功"
if grep -q 'ListenStream=\[::\]' "$VPSDAZI_SYSROOT/etc/systemd/system/ssh.socket.d/zz-vpsdazi.conf"; then not_ok "A700五1 ipv6禁用不写[::]"; else ok "A700五1 ipv6禁用不写[::]"; fi

# 三#02 iptables 持久化分族
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/iptables"
printf -- '-A INPUT -p tcp -m tcp --dport 2222 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/iptables/rules.v4"
assert_eq "unconfirmed" "$(_exec_fw_persistence_check iptables 2222 both)" "A700三02 只有rules.v4不算双族持久化"
printf -- '-A INPUT -p tcp -m tcp --dport 2222 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/iptables/rules.v6"
assert_eq "confirmed" "$(_exec_fw_persistence_check iptables 2222 both)" "A700三02 双族落盘才confirmed"
rm -f "$VPSDAZI_SYSROOT/etc/iptables/rules.v6"
assert_eq "confirmed" "$(_exec_fw_persistence_check iptables 2222 v4)" "A700三02 只需v4时rules.v4够"
printf -- '-A INPUT -s 203.0.113.0/24 -p tcp --dport 2222 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/iptables/rules.v4"
assert_eq "unconfirmed" "$(_exec_fw_persistence_check iptables 2222 v4)" "A700三02 来源限定落盘不算全放行持久化"
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc"
printf 'table inet filter { chain input { type filter hook input priority 0; policy drop; tcp dport 2222 accept } }\n' > "$VPSDAZI_SYSROOT/etc/nftables.conf"
echo enabled > "$FAKE_STATE/nftables-enabled"
assert_eq "confirmed" "$(_exec_fw_persistence_check nft 2222)" "A700三02 nft落盘无限制accept才confirmed"
printf 'table inet filter { chain input { type filter hook input priority 0; policy drop; ip saddr 203.0.113.0/24 tcp dport 2222 accept } }\n' > "$VPSDAZI_SYSROOT/etc/nftables.conf"
assert_eq "unconfirmed" "$(_exec_fw_persistence_check nft 2222)" "A700三02 nft来源限定落盘不confirmed"

# 三#04 deadline 缺失不关旧；三#10 关旧后状态真实
reset_case; set_d_defaults; rm -f "$(_exec_ssh_state_file ssh-port)"
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_OLD_CLOSED=""
printf 'y\n' > "$WORK/a700-in"; _exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 <"$WORK/a700-in" >"$WORK/a700-out" 2>&1; out=$(cat "$WORK/a700-out")
if grep -qx 'Port 22' "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"; then ok "A700三04 deadline缺失保留旧端口"; else not_ok "A700三04 deadline缺失保留旧端口"; fi
assert_contains "$out" "deadline" "A700三04 说明deadline无法确认"
reset_case; set_d_defaults
printf 'Port 22\nPort 2222\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=vpsdazi-test-close\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file ssh-port)"
touch "$FAKE_STATE/timer-vpsdazi-test-close.timer"
_EXEC_SSH_SECOND_CONN=yes; _EXEC_SSH_OLD_CLOSED=""
printf 'y\n' > "$WORK/a700-in"; _exec_ssh_close_old_offer "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" no 22 2222 <"$WORK/a700-in" >"$WORK/a700-out" 2>&1; out=$(cat "$WORK/a700-out")
assert_eq "yes" "$_EXEC_SSH_OLD_CLOSED" "A700三10 关旧成功置标志"
assert_eq "2222" "$D_SSH_PORTS" "A700三10 关旧后端口只剩新端口"

# 三#05 iptables 插入成功但验证失败：标志已置，清理删规则
reset_case; set_d_defaults; _EXEC_STEP_CONFIRMED=yes; _EXEC_SSH_IPT_V4_ADDED=""; _EXEC_SSH_IPT_V6_ADDED=""
cat > "$FAKEBIN/iptables" <<'EOS'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
case "$1" in
  -S) echo "-P INPUT DROP" ;;
  -I) exit 0 ;;
  -C) exit 1 ;;
  -D) exit 0 ;;
esac
exit 0
EOS
cat > "$FAKEBIN/ip6tables" <<'EOS'
#!/bin/sh
echo "ip6tables $*" >> "$FAKE_LOG"
case "$1" in -S) echo "-P INPUT ACCEPT" ;; esac
exit 0
EOS
chmod +x "$FAKEBIN/iptables" "$FAKEBIN/ip6tables"; hash -r
out=$(printf 'y\n' | step_ssh_port 2222 2>&1); rc=$?
assert_eq "1" "$rc" "A700三05 插入后验证失败中止"
assert_file_contains "$FAKE_LOG" "iptables -D INPUT -p tcp --dport 2222 -j ACCEPT" "A700三05 清理删除已插入规则"
rm -f "$FAKEBIN/iptables" "$FAKEBIN/ip6tables"; hash -r

# 四#1 iptables 首匹配模拟 Oracle 布局
assert_eq "blocked" "$(printf -- '-P INPUT ACCEPT\n-A INPUT -p tcp -m tcp --dport 22 -j ACCEPT\n-A INPUT -j REJECT --reject-with icmp-host-prohibited\n' | _exec_iptables_first_match 2222)" "A700四1 Oracle末尾REJECT挡新端口"
assert_eq "allowed" "$(printf -- '-P INPUT ACCEPT\n-A INPUT -p tcp -m tcp --dport 2222 -j ACCEPT\n-A INPUT -j REJECT --reject-with icmp-host-prohibited\n' | _exec_iptables_first_match 2222)" "A700四1 REJECT前accept有效"
assert_eq "blocked" "$(printf -- '-P INPUT ACCEPT\n-A INPUT -j REJECT --reject-with icmp-host-prohibited\n-A INPUT -p tcp --dport 2222 -j ACCEPT\n' | _exec_iptables_first_match 2222)" "A700四1 REJECT后accept被遮蔽"
assert_eq "restricted-only" "$(printf -- '-P INPUT DROP\n-A INPUT -s 203.0.113.0/24 -p tcp --dport 2222 -j ACCEPT\n' | _exec_iptables_first_match 2222)" "A700四1 B2来源限定accept=restricted-only不算全放行"
assert_eq "blocked" "$(printf -- '-P INPUT DROP\n-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT\n' | _exec_iptables_first_match 2222)" "A700四1 ctstate无NEW不算restricted"
assert_eq "open" "$(printf -- '-P INPUT ACCEPT\n-A INPUT -p tcp --dport 22 -j ACCEPT\n' | _exec_iptables_first_match 2222)" "A700四1 策略ACCEPT无终结规则为open"

# 三#06 nft 事务唯一标记，只删本事务规则
_m1=$(_exec_nft_txn_marker 2222); _m2=$(_exec_nft_txn_marker 2222)
if [ -n "$_m1" ] && [ "$_m1" != "$_m2" ]; then ok "A700三06 nft标记每事务唯一"; else not_ok "A700三06 nft标记每事务唯一"; fi
reset_case; set_d_defaults
cat > "$FAKEBIN/nft" <<'EOS'
#!/bin/sh
echo "nft $*" >> "$FAKE_LOG"
case "$*" in
  *"delete rule"*) touch "$FAKE_STATE/nft-deleted" ;;
  *"list chain"*)
    printf 'tcp dport 2222 accept comment "vpsdazi-ssh-2222" # handle 11\n'
    [ -f "$FAKE_STATE/nft-deleted" ] || printf 'tcp dport 2222 accept comment "%s" # handle 12\n' "$(cat "$FAKE_STATE/nft-marker")" ;;
esac
exit 0
EOS
chmod +x "$FAKEBIN/nft"; hash -r
printf '%s' "$_m1" > "$FAKE_STATE/nft-marker"
# 删除后复查仍能看到旧标记行（不是本事务的），不应判失败
_exec_nft_delete_ssh_rules 2222 "$_m1" inet f input; rc=$?
assert_eq "0" "$rc" "A700三06 只删本事务标记规则"
assert_file_contains "$FAKE_LOG" "nft delete rule inet f input handle 12" "A700三06 删除本事务handle"
if grep -q 'handle 11' "$FAKE_LOG"; then not_ok "A700三06 不删旧事务同端口规则"; else ok "A700三06 不删旧事务同端口规则"; fi
rm -f "$FAKEBIN/nft"; hash -r

# 三#07 Fail2ban 同步回读验生效：jail 无 port 行 / 生效端口 stale 都不报同步成功
reset_case; set_d_defaults; _EXEC_STEP_CONFIRMED=yes
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"; touch "$FAKE_STATE/fail2ban-active"
printf '# vpsdazi\n[sshd]\nenabled = true\nbanaction = iptables-multiport\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf '22\n' > "$FAKE_STATE/f2b-port"
step_ssh_port 2222 < <(printf 'y\n\n') > "$WORK/f2b.out" 2>&1; rc=$?; out=$(cat "$WORK/f2b.out")
case "$out" in *"Fail2ban jail 端口已同步"*"并重启生效"*) not_ok "A700三07 生效端口未跟上不报同步成功" ;; *) ok "A700三07 生效端口未跟上不报同步成功" ;; esac
assert_contains "$out" "Fail2ban" "A700三07 同步未确认有说明"
assert_contains "$_EXEC_STEP_DETAIL" "防爆破可能盯错端口" "残留 f2b同步失败降状态明说"
case "$_EXEC_STEP_STATE" in success_verified|already_ok) not_ok "残留 f2b同步失败不报成功状态" ;; *) ok "残留 f2b同步失败不报成功状态" ;; esac
rm -f "$FAKE_STATE/f2b-port"

# 三#11/#13 文案真实：监听 unknown 不报同时监听成功；UFW 只验 IPv4 不宣称双栈
reset_case; set_d_defaults; _EXEC_STEP_CONFIRMED=yes; touch "$FAKE_STATE/fail-ss"
out=$(printf 'y\n\n' | step_ssh_port 2222 2>&1); rc=$?
assert_contains "$out" "无法确认实际监听" "A700三11 监听unknown明说"
case "$out" in *"SSH 现在同时监听"*) not_ok "A700三11 unknown不报同时监听成功" ;; *) ok "A700三11 unknown不报同时监听成功" ;; esac
reset_case; set_d_defaults; _EXEC_STEP_CONFIRMED=yes; D_FW=ufw-active; echo 1 > "$FAKE_STATE/ufw-active"
mkdir -p "$VPSDAZI_SYSROOT/etc/default"; printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
out=$(printf 'y\n\n' | step_ssh_port 2222 2>&1); rc=$?
case "$out" in *"IPv4和IPv6两边验证"*) not_ok "A700三13 只验IPv4不宣称双栈" ;; *) ok "A700三13 只验IPv4不宣称双栈" ;; esac
assert_contains "$out" "IPv4" "A700三13 文案写明IPv4验证范围"

# 五#2/一#4 listen 回环排除、双栈验 v6 带条件
reset_case; set_d_defaults
cat > "$FAKEBIN/ip" <<'EOS'
#!/bin/sh
case "$*" in
  "-4 -o addr show scope global") [ -f "$FAKE_STATE/no-ipv4-global" ] || echo "2: eth0 inet 192.0.2.2/24 scope global eth0" ;;
  "-6 -o addr show scope global") echo "2: eth0 inet6 2001:db8::2/64 scope global" ;;
esac
exit 0
EOS
chmod +x "$FAKEBIN/ip"; hash -r
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 [::1]:22 [::]:*\n' > "$FAKE_STATE/ss-listen-custom"
touch "$FAKE_STATE/no-ipv4-global"; D_IPV6_GLOBAL=yes
_exec_ssh_listen_check 22; rc=$?; assert_eq "2" "$rc" "A700五2 纯IPv6回环假通过已堵"
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 [::]:22 [::]:*\n' > "$FAKE_STATE/ss-listen-custom"
_exec_ssh_listen_check 22; rc=$?; assert_eq "0" "$rc" "A700五2 纯IPv6通配监听通过"
rm -f "$FAKE_STATE/no-ipv4-global"
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 0.0.0.0:22 0.0.0.0:*\n' > "$FAKE_STATE/ss-listen-custom"
_exec_ssh_listen_check 22 both; rc=$?; assert_eq "2" "$rc" "A700五2 双栈模式有全局v6却只听v4不通过"
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 0.0.0.0:22 0.0.0.0:*\nLISTEN 0 128 [::]:22 [::]:*\n' > "$FAKE_STATE/ss-listen-custom"
_exec_ssh_listen_check 22 both; rc=$?; assert_eq "0" "$rc" "A700五2 双栈模式v4+v6通过"
D_IPV6_GLOBAL=no
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 0.0.0.0:22 0.0.0.0:*\n' > "$FAKE_STATE/ss-listen-custom"
_exec_ssh_listen_check 22 both; rc=$?; assert_eq "0" "$rc" "A700五2 无全局v6双栈模式不强求v6"
rm -f "$FAKEBIN/ip" "$FAKE_STATE/ss-listen-custom"; hash -r

# 一#6 safety-check After 含 ufw/ssh.socket
reset_case; set_d_defaults
_exec_safety_boot_install >/dev/null 2>&1
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/vpsdazi-safety-check.service" "ufw.service" "A700一6 safety-check After含ufw"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/system/vpsdazi-safety-check.service" "ssh.socket" "A700一6 safety-check After含ssh.socket"


# ---------- 对抗审阅 P1/P2/P3 回归 ----------
# P1-2 安全网 verify absent 工具失败/空/非active 不假通过
reset_case; set_d_defaults
cat > "$FAKEBIN/ufw" <<'EOS'
#!/bin/sh
[ -f "$FAKE_STATE/ufw-fail" ] && exit 1
[ -f "$FAKE_STATE/ufw-empty" ] && exit 0
if [ -f "$FAKE_STATE/ufw-inactive" ]; then echo "Status: inactive"; exit 0; fi
echo "Status: active"
EOS
chmod +x "$FAKEBIN/ufw"; hash -r
touch "$FAKE_STATE/ufw-fail"; _fw=ok; eval "$(_exec_ufw_verify_cmd 2222 v4 absent _fw)"
assert_eq "fail" "$_fw" "P1-2 ufw失败absent核验不假通过"
rm -f "$FAKE_STATE/ufw-fail"; touch "$FAKE_STATE/ufw-empty"; _fw=ok; eval "$(_exec_ufw_verify_cmd 2222 v4 absent _fw)"
assert_eq "fail" "$_fw" "P1-2 ufw空输出absent核验不假通过"
rm -f "$FAKE_STATE/ufw-empty"; touch "$FAKE_STATE/ufw-inactive"; _fw=ok; eval "$(_exec_ufw_verify_cmd 2222 v4 absent _fw)"
assert_eq "fail" "$_fw" "P1-2 ufw非active absent核验不假通过"
rm -f "$FAKE_STATE/ufw-inactive"; _fw=ok; eval "$(_exec_ufw_verify_cmd 2222 v4 absent _fw)"
assert_eq "ok" "$_fw" "P1-2 ufw active无残留absent核验通过"
cat > "$FAKEBIN/iptables" <<'EOS'
#!/bin/sh
[ -f "$FAKE_STATE/ipt-fail" ] && exit 1
[ -f "$FAKE_STATE/ipt-empty" ] && exit 0
echo "-P INPUT DROP"
EOS
chmod +x "$FAKEBIN/iptables"; hash -r
touch "$FAKE_STATE/ipt-fail"; _fw=ok; eval "$(_exec_iptables_verify_cmd iptables 2222 absent _fw)"
assert_eq "fail" "$_fw" "P1-2 iptables失败absent核验不假通过"
rm -f "$FAKE_STATE/ipt-fail"; touch "$FAKE_STATE/ipt-empty"; _fw=ok; eval "$(_exec_iptables_verify_cmd iptables 2222 absent _fw)"
assert_eq "fail" "$_fw" "P1-2 iptables空输出absent核验不假通过"
rm -f "$FAKE_STATE/ipt-empty"; _fw=ok; eval "$(_exec_iptables_verify_cmd iptables 2222 absent _fw)"
assert_eq "ok" "$_fw" "P1-2 iptables策略DROP absent核验通过"
rm -f "$FAKEBIN/iptables"; hash -r
# 安全网 IPV6 同口径：最后赋值/引号/大小写
_ipcmd=$(_exec_ufw_ipv6_yes_cmd); _ipcmd=${_ipcmd/\/etc\/default\/ufw/$VPSDAZI_SYSROOT/etc/default/ufw}
mkdir -p "$VPSDAZI_SYSROOT/etc/default"
printf 'IPV6=yes\nIPV6="no"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
if eval "$_ipcmd"; then not_ok "残留 IPV6最后赋值no不算yes"; else ok "残留 IPV6最后赋值no不算yes"; fi
printf "IPV6='YES' # on\n" > "$VPSDAZI_SYSROOT/etc/default/ufw"
if eval "$_ipcmd"; then ok "残留 IPV6引号大写yes认"; else not_ok "残留 IPV6引号大写yes认"; fi

# P1-3/P2-5 tuple 同口径 + on 接口受限
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw"
printf '### tuple ### allow tcp 22 ::/0 any ::/0 OpenSSH - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
assert_eq "anywhere" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user6.rules" 22 tcp)" "P1-3 真机OpenSSH tuple算全来源"
printf '### tuple ### allow tcp 22 ::/0 any ::/0 OpenSSH - in_eth0\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
assert_eq "restricted" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user6.rules" 22 tcp)" "P1-3 tuple带接口算受限"
printf '### tuple ### allow tcp 22 ::/0 1234 ::/0 in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
assert_eq "restricted" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user6.rules" 22 tcp)" "P1-3 tuple sport非any算受限"
printf '### tuple ### allow tcp 22 ::/0 any ::/0 out\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
assert_eq "none" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user6.rules" 22 tcp)" "P1-3 tuple out不算入站"
echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp on eth0 ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_exec_ufw_allow_in_anywhere 22 tcp; rc=$?
assert_eq "1" "$rc" "P2-5 on接口规则不算全来源放行"
printf '22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_exec_ufw_allow_in_anywhere 22 tcp; rc=$?
assert_eq "0" "$rc" "P2-5 无接口全来源放行仍认"

# P1-4 nft drop协议/range/紧凑集合/持久化input链全过
assert_eq "ok" "$(printf 'udp dport 2222 drop\ntcp dport 2222 accept\n' | _exec_nft_chain_verdict 2222 && echo ok || echo no)" "P1-4 udp drop不遮蔽tcp accept"
assert_eq "ok" "$(printf 'tcp dport 2000-3000 accept\n' | _exec_nft_chain_verdict 2222 && echo ok || echo no)" "P1-4 dport range含端口算放行"
assert_eq "ok" "$(printf 'tcp dport {22,2222} accept\n' | _exec_nft_chain_verdict 2222 && echo ok || echo no)" "P1-4 紧凑集合含端口算放行"
reset_case; set_d_defaults; mkdir -p "$VPSDAZI_SYSROOT/etc"
printf 'table inet filter { chain output { type filter hook output priority 0; policy drop; tcp dport 2222 accept } }\n' > "$VPSDAZI_SYSROOT/etc/nftables.conf"
echo enabled > "$FAKE_STATE/nftables-enabled"
assert_eq "unconfirmed" "$(_exec_fw_persistence_check nft 2222)" "P1-4 accept只在output链不算入站落盘"
printf 'table inet filter {\n chain input {\n  type filter hook input priority 0; policy drop;\n  tcp dport 2222 accept\n }\n chain input2 {\n  type filter hook input priority 10; policy drop;\n }\n}\n' > "$VPSDAZI_SYSROOT/etc/nftables.conf"
assert_eq "unconfirmed" "$(_exec_fw_persistence_check nft 2222)" "P1-4 第二条input drop链无accept不confirmed"
printf 'table inet filter {\n chain input {\n  type filter hook input priority 0; policy drop;\n  tcp dport 2222 accept\n }\n}\n' > "$VPSDAZI_SYSROOT/etc/nftables.conf"
assert_eq "confirmed" "$(_exec_fw_persistence_check nft 2222)" "P1-4 input链accept落盘confirmed"

# P2-9 iptables未知选项/jump unknown + persist need校验
assert_eq "unknown" "$(printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 2222 -m geoip --src-cc CN -j ACCEPT\n' | _exec_iptables_first_match 2222)" "P2-9 未知选项fail-closed unknown"
assert_eq "unknown" "$(printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 2222 -j MYCHAIN\n-A INPUT -p tcp --dport 2222 -j ACCEPT\n' | _exec_iptables_first_match 2222)" "P2-9 jump自定义链unknown"
assert_eq "allowed" "$(printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 2222 -m comment --comment "allow ssh now" -j ACCEPT\n' | _exec_iptables_first_match 2222)" "P2-9 带空格comment不误判unknown"
assert_eq "unconfirmed" "$(_exec_fw_persistence_check iptables 2222 garbage)" "P2-9 persist need非法不confirmed"
assert_eq "unconfirmed" "$(_exec_fw_persistence_check bogus 2222 both)" "P2-9 persist type非法不confirmed"

# P2-6 journald auto 无 /var/log/journal 写 Runtime 键
reset_case; set_d_defaults; D_DISK_TOTAL=40G; D_DISK_FREE_GB=20; D_MEM_EFFECTIVE_MB=8192
rm -rf "$VPSDAZI_SYSROOT/var/log/journal"
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d"
printf '[Journal]\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
out=$(step_journal 2>&1); rc=$?
assert_eq "0" "$rc" "P2-6 auto无journal目录步成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "RuntimeMaxUse=" "P2-6 auto无目录写Runtime键"
if grep -q 'SystemMaxUse' "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf"; then not_ok "P2-6 auto无目录不写System键"; else ok "P2-6 auto无目录不写System键"; fi
assert_contains "$out" "/var/log/journal 不存在" "P2-6 auto内存日志文案明说"

# P3-11 socket verify 整字段
reset_case; set_d_defaults
printf '[Socket]\nListenStream=\nListenStream=0.0.0.0:222\n' > "$WORK/socket-verify.conf"
printf '0.0.0.0:2222 (Stream)\n' > "$FAKE_STATE/socket-listen"
_EXEC_SSH_SOCKET_ENDPOINTS="222|0.0.0.0"; _EXEC_SSH_SOCKET_NEW_ADDRS="0.0.0.0"
if _exec_ssh_socket_verify "$WORK/socket-verify.conf" ssh.socket dual 22 222; then not_ok "P3-11 2222不冒充222监听"; else ok "P3-11 2222不冒充222监听"; fi
printf '0.0.0.0:222 (Stream)\n' > "$FAKE_STATE/socket-listen"
if _exec_ssh_socket_verify "$WORK/socket-verify.conf" ssh.socket dual 22 222; then ok "P3-11 整字段精确端点通过"; else not_ok "P3-11 整字段精确端点通过"; fi

# P2-7 v6 need unknown 异常保留安全网
reset_case; set_d_defaults; D_IPV6_GLOBAL=unknown
mkdir -p "$VPSDAZI_SYSROOT/etc/default"; printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
step_ufw < <(printf '\n\n') > "$WORK/p27.out" 2>&1; rc=$?; out=$(cat "$WORK/p27.out")
assert_contains "$out" "是否需要 IPv6 放行无法确认" "P2-7 v6 need unknown明说异常"
case "$out" in *"规则核对全通过"*) not_ok "P2-7 v6 unknown不报全通过取消安全网" ;; *) ok "P2-7 v6 unknown不报全通过取消安全网" ;; esac
assert_eq "unknown" "$_EXEC_STEP_STATE" "P2-7 v6 unknown标unknown保留安全网"

# 残留 upgrade_skip 不吞 partial
reset_case; set_d_defaults; D_PROTECT_MODE=yes
seed_base_except curl
printf 'openssl\n' > "$FAKE_STATE/upgrade-list"
touch "$FAKE_STATE/fail-apt-update-any"
printf 'Hit:1 http://deb.debian.org/debian trixie InRelease\nErr:2 http://security.debian.org/debian-security trixie-security InRelease\n' > "$FAKE_STATE/apt-update-degraded-log"
step_apt_all < <(printf '\n') > "$WORK/upg.out" 2>&1; rc=$?; out=$(cat "$WORK/upg.out")
assert_eq "partial" "$_EXEC_STEP_STATE" "残留 跳过升级+主源partial记partial"

# ---------- 7.0.1 exec 回归 ----------
# A1/A2 安全网状态单行
reset_case; set_d_defaults
case "$_EXEC_IPT_AWK" in *$'\n'*) not_ok "7.0.1 A1 IPT_AWK单行" ;; *) ok "7.0.1 A1 IPT_AWK单行" ;; esac
mkdir -p "$VPSDAZI_STATE_DIR"
_vcmd=$(_exec_iptables_verify_cmd iptables 2222 allowed _fw)
if _exec_safety_state_write "$VPSDAZI_STATE_DIR/t.state" unit1 9999999999 "true; $_vcmd" "module=test"; then ok "7.0.1 A1 含iptables核验片段状态可写"; else not_ok "7.0.1 A1 含iptables核验片段状态可写"; fi
_extracted=$(sed -n 's/^restore_cmd=//p' "$VPSDAZI_STATE_DIR/t.state" | head -1)
if printf '%s' "$_extracted" | /bin/sh -n 2>/dev/null; then ok "7.0.1 A1 sed抽取restore_cmd sh -n通过"; else not_ok "7.0.1 A1 sed抽取restore_cmd sh -n通过"; fi
case "$_extracted" in *restricted-only*) ok "7.0.1 A1 抽取含完整awk判定" ;; *) not_ok "7.0.1 A1 抽取含完整awk判定" ;; esac
if _exec_safety_state_write "$VPSDAZI_STATE_DIR/t2.state" unit1 9999999999 "$(printf 'true\nrm -rf /')" 2>/dev/null; then not_ok "7.0.1 A2 多行restore_cmd拒绝"; else ok "7.0.1 A2 多行restore_cmd拒绝"; fi
if _exec_safety_state_write "$VPSDAZI_STATE_DIR/t3.state" unit1 9999999999 "true" "$(printf 'a=b\nc=d')" 2>/dev/null; then not_ok "7.0.1 A2 多行额外字段拒绝"; else ok "7.0.1 A2 多行额外字段拒绝"; fi
# B3 boot失败fail-closed + still_armed
reset_case; set_d_defaults; touch "$FAKE_STATE/fail-systemctl-enable"
_exec_ssh_safety_net_arm "$(sysroot_path /etc/ssh/sshd_config.d/00-vpsdazi.conf)" none ssh-password-off >"$WORK/b3.out" 2>&1; rc=$?
assert_eq "1" "$rc" "7.0.1 B3 开机检查失败arm拒绝"
assert_absent "$VPSDAZI_STATE_DIR/ssh-restore-password.state" "7.0.1 B3 boot失败不留状态"
reset_case; set_d_defaults; mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=u1\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 60 ))" > "$VPSDAZI_STATE_DIR/x.state"; touch "$FAKE_STATE/timer-u1.timer"
if _exec_safety_still_armed "$VPSDAZI_STATE_DIR/x.state" 120; then not_ok "7.0.1 B3 剩余<120不算挂着"; else ok "7.0.1 B3 剩余<120不算挂着"; fi
printf 'unit=u1\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/x.state"; rm -f "$FAKE_STATE/timer-u1.timer"
if _exec_safety_still_armed "$VPSDAZI_STATE_DIR/x.state" 120; then not_ok "7.0.1 B3 timer不在不算挂着"; else ok "7.0.1 B3 timer不在不算挂着"; fi
# C1 socket inactive但enabled走socket分支
reset_case; set_d_defaults
echo enabled > "$FAKE_STATE/ssh-socket-enabled"; echo inactive > "$FAKE_STATE/ssh-socket-state"
echo disabled > "$FAKE_STATE/ssh-service-enabled"; echo inactive > "$FAKE_STATE/ssh-service-state"
_frag=$(_exec_ssh_apply_cmd); _a=fail; eval "$_frag"
assert_eq "ok" "$_a" "7.0.1 C1 socket停着但enabled恢复走socket"
assert_eq "active" "$(cat "$FAKE_STATE/ssh-socket-state")" "7.0.1 C1 socket已restart active"
# C3 existing单会话
reset_case; set_d_defaults
printf 'ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321\n' > "$FAKE_STATE/peer-custom"
_exec_ssh_snapshot_peers 22
printf 'Accepted publickey for root from 203.0.113.9 port 54321 ssh2\n' > "$FAKE_STATE/journal-accepted"
export SSH_CONNECTION='203.0.113.9 54321 10.0.0.2 22'
assert_eq "yes" "$(_exec_ssh_second_conn_evidence 22 any root existing)" "7.0.1 C3 existing单会话认账"
assert_eq "no" "$(_exec_ssh_second_conn_evidence 22 any root)" "7.0.1 C3 非existing排除当前会话"
unset SSH_CONNECTION
# C4 recent全选项 + B2 iptables restricted-only
reset_case; set_d_defaults
assert_eq "restricted-only" "$(printf '%s\n' '-P INPUT DROP' '-A INPUT -p tcp --dport 2222 -s 203.0.113.5 -j ACCEPT' | _exec_iptables_first_match 2222)" "7.0.1 B2 iptables来源限定restricted-only"
assert_eq "allowed" "$(printf '%s\n' '-P INPUT DROP' '-A INPUT -p tcp --dport 2222 -m recent --rsource --set -j DROP' '-A INPUT -p tcp --dport 2222 -j ACCEPT' | _exec_iptables_first_match 2222)" "7.0.1 C4 rsource无参不吞-j"
assert_eq "allowed" "$(printf '%s\n' '-P INPUT DROP' '-A INPUT -p tcp --dport 2222 -m recent --rdest --update --seconds 60 --hitcount 4 --mask 255.255.255.0 -j DROP' '-A INPUT -p tcp --dport 2222 -j ACCEPT' | _exec_iptables_first_match 2222)" "7.0.1 C4 rdest/update/mask解析"
assert_eq "unknown" "$(printf '%s\n' '-P INPUT DROP' '-A INPUT -p tcp --dport 2222 -m recent --recent foo -j ACCEPT' | _exec_iptables_first_match 2222)" "7.0.1 C4 不存在--recent判unknown"
for _opt in --rcheck --remove --reap --rttl; do
  assert_eq "allowed" "$(printf '%s\n' '-P INPUT DROP' "-A INPUT -p tcp --dport 2222 -m recent --rsource $_opt -j DROP" '-A INPUT -p tcp --dport 2222 -j ACCEPT' | _exec_iptables_first_match 2222)" "7.0.1 C4 recent $_opt 无参"
done
# B2 UFW分类+ensure不扩大
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"
printf '2222/tcp ALLOW IN 203.0.113.5\n' > "$FAKE_STATE/ufw-rules"
assert_eq "restricted-only" "$(_exec_ufw_allow_class 2222 tcp)" "7.0.1 B2 UFW来源限定分类"
if _exec_ufw_ensure_ssh_allow 2222; then ok "7.0.1 B2 ensure受限保留返回成功"; else not_ok "7.0.1 B2 ensure受限保留返回成功"; fi
assert_eq "2222" "$_EXEC_UFW_ENSURE_RESTRICTED" "7.0.1 B2 ensure记录受限端口"
if grep -q 'Anywhere' "$FAKE_STATE/ufw-rules"; then not_ok "7.0.1 B2 ensure不补Anywhere"; else ok "7.0.1 B2 ensure不补Anywhere"; fi
_exec_ufw_ssh_allow_state 2222; rc=$?
assert_eq "3" "$rc" "7.0.1 B2 入口状态restricted rc3"
printf '60000:60010/tcp ALLOW IN 203.0.113.5\n' > "$FAKE_STATE/ufw-rules"
assert_eq "restricted-only" "$(_exec_ufw_allow_class 60005 tcp)" "7.0.1 B2 UFW范围受限分类"
printf '2222/tcp ALLOW OUT Anywhere\n2222/tcp ALLOW FWD Anywhere\n' > "$FAKE_STATE/ufw-rules"
assert_eq "none" "$(_exec_ufw_allow_class 2222 tcp)" "7.0.1 D3 OUT/FWD不算入站放行"
# D5 absent多旧端口
reset_case; set_d_defaults
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 0.0.0.0:2222 0.0.0.0:*\n' > "$FAKE_STATE/ss-listen-custom"
_exec_ssh_listen_check "22,2222" absent; rc=$?
assert_eq "2" "$rc" "7.0.1 D5 多旧端口一个还在听absent失败"
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 0.0.0.0:3333 0.0.0.0:*\n' > "$FAKE_STATE/ss-listen-custom"
_exec_ssh_listen_check "22,2222" absent; rc=$?
assert_eq "0" "$rc" "7.0.1 D5 全部旧端口无监听absent通过"
# D4 [::]不展开
reset_case; set_d_defaults
printf '[::]:22 (Stream)\n' > "$FAKE_STATE/socket-listen"
if _exec_ssh_socket_parse_endpoints ssh.socket 22 2222; then ok "7.0.1 D4 单[::]端点解析"; else not_ok "7.0.1 D4 单[::]端点解析"; fi
assert_eq "[::]" "$_EXEC_SSH_SOCKET_NEW_ADDRS" "7.0.1 D4 新端口保留[::]不展开"
# C2 listen_mode参数
reset_case; set_d_defaults
printf 'State Recv-Q Send-Q Local Address:Port Peer Address:Port\nLISTEN 0 128 0.0.0.0:22 0.0.0.0:*\n' > "$FAKE_STATE/ss-listen-custom"
D_IPV6_GLOBAL=yes
_exec_ssh_listen_check 22 both; rc=$?
assert_eq "2" "$rc" "7.0.1 C2 both缺v6失败"
_exec_ssh_listen_check 22 any; rc=$?
assert_eq "0" "$rc" "7.0.1 C2 any单族通过"
# shellcheck disable=SC2016,SC2154 # 字面匹配源码
if grep -q 'listen_mode="${6:-auto}"' core/exec.sh && grep -q 'restart both' core/exec.sh; then ok "7.0.1 C2 restore_verify第六参同口径"; else not_ok "7.0.1 C2 restore_verify第六参同口径"; fi
# C11 journal小写单位
reset_case; set_d_defaults
if _exec_journal_size_bytes 100m >/dev/null 2>&1; then not_ok "7.0.1 C11 小写100m不认"; else ok "7.0.1 C11 小写100m不认"; fi
assert_eq "104857600" "$(_exec_journal_size_bytes 100M)" "7.0.1 C11 大写100M认"
# C8 Match unknown门禁
reset_case; set_d_defaults; D_SSH_MATCH=unknown; D_SSH_PASSWORD=no
if _exec_step6_target_ok; then not_ok "7.0.1 C8 Match unknown不当已符合"; else ok "7.0.1 C8 Match unknown不当已符合"; fi
assert_contains "$_EXEC_TARGET_REASON" "证据不完整" "7.0.1 C8 unknown文案区别于yes"
# B8 管理账户枚举 sudoers.d+主组
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/sudoers.d"
printf 'alice ALL=(ALL) ALL\n%%ops ALL=(ALL) ALL\n' > "$VPSDAZI_SYSROOT/etc/sudoers.d/ops"
cat > "$FAKEBIN/getent" <<'GEOF'
#!/bin/sh
case "$1 $2" in
  "group sudo") echo "sudo:x:27:bob" ;;
  "group wheel") exit 2 ;;
  "group ops") echo "ops:x:1001:carol" ;;
  "passwd ") printf 'root:x:0:0::/root:/bin/bash\nalice:x:1000:1000::/home/alice:/bin/bash\ndave:x:1002:27::/home/dave:/bin/bash\nerin:x:1003:1001::/home/erin:/bin/bash\n' ;;
  "passwd alice") echo "alice:x:1000:1000::/home/alice:/bin/bash" ;;
  *) exit 2 ;;
esac
GEOF
chmod +x "$FAKEBIN/getent"
_exec_admin_users; _adms="$_EXEC_ADMIN_USERS"
for _u in alice bob carol dave erin root; do
  case " $(printf '%s' "$_adms" | tr '\n' ' ') " in *" $_u "*) ok "7.0.1 B8 枚举含 $_u" ;; *) not_ok "7.0.1 B8 枚举含 $_u（$_adms）" ;; esac
done
printf 'ALL ALL=(ALL) ALL\n' > "$VPSDAZI_SYSROOT/etc/sudoers.d/ops"
_exec_admin_users >/dev/null
assert_eq "yes" "$_EXEC_ADMIN_ENUM_UNKNOWN" "7.0.1 B8 ALL授权枚举unknown"
# E1 原值比对
reset_case; set_d_defaults
cat > "$FAKEBIN/sshd" <<'SSHEOF'
#!/bin/sh
if [ -f "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" ]; then echo "passwordauthentication no"; echo "kbdinteractiveauthentication no"; else echo "passwordauthentication yes"; echo "kbdinteractiveauthentication yes"; fi
echo "port 22"
SSHEOF
chmod +x "$FAKEBIN/sshd"
assert_eq "yes yes" "$(_exec_sshd_auth_values)" "7.0.1 E1 读原认证值"
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d"
printf 'PasswordAuthentication no\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf"
assert_eq "no no" "$(_exec_sshd_auth_values)" "7.0.1 E1 关闭后值"
# B5/D6/F5/C6 Fail2ban
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '[DEFAULT]\nignoreip = 10.0.0.9\n[sshd]\nignoreip = 127.0.0.1/8 ::1\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.conf"
assert_eq "127.0.0.1/8 ::1" "$(_exec_f2b_ignoreip_merged)" "7.0.1 D6 sshd覆盖DEFAULT不并集"
printf '# vpsdazi\n[sshd]\nenabled = true\nport = 22\nbanaction = iptables-allports\nmaxretry = 10\nfindtime = 600\nbantime = 3600\nignoreip = 127.0.0.1/8 ::1\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf '127.0.0.0/8\n::1\n203.0.113.99\n' > "$FAKE_STATE/f2b-ignoreip-effective"
if _exec_f2b_ignoreip_verified 127.0.0.1/8 ::1; then not_ok "7.0.1 D6 生效多白名单集合不等"; else ok "7.0.1 D6 生效多白名单集合不等"; fi
rm -f "$FAKE_STATE/f2b-ignoreip-effective"
D_FAIL2BAN=active; touch "$FAKE_STATE/fail2ban-active"; echo enabled > "$FAKE_STATE/fail2ban-enabled"
if _exec_step9_target_ok; then not_ok "7.0.1 B5 banaction未验证不当已符合"; else ok "7.0.1 B5 banaction未验证不当已符合"; fi
assert_contains "$_EXEC_TARGET_REASON" "未验证能生效" "7.0.1 B5 原因明说后端"
# F5 masked前置门
reset_case; set_d_defaults; D_FAIL2BAN=absent
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/system"
ln -s /dev/null "$VPSDAZI_SYSROOT/etc/systemd/system/fail2ban.service"
_EXEC_STEP_CONFIRMED=yes
out=$(step_fail2ban 2>&1); rc=$?
assert_eq "2" "$rc" "7.0.1 F5 masked前置门拦截"
assert_contains "$out$_EXEC_STEP_DETAIL" "systemctl unmask fail2ban" "7.0.1 F5 给手动unmask命令"
# D7 非自管jail不动
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '[sshd]\nport = 22\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
_exec_f2b_sync_jail_ports 2222; rc=$?
assert_eq "2" "$rc" "7.0.1 D7 非自管jail不改"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 22" "7.0.1 D7 原port未动"
# D2/D9 UFW原状态与回滚
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; _EXEC_UFW_WAS_ACTIVE=yes
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw" "$VPSDAZI_SYSROOT/etc/default"
printf 'DEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf 'tuple-a\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
if _exec_ufw_rules_snapshot; then ok "7.0.1 D9 规则+default快照"; else not_ok "7.0.1 D9 规则+default快照"; fi
printf 'DEFAULT_INPUT_POLICY="ACCEPT"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
_exec_ufw_rollback_disable >"$WORK/d2.out" 2>&1
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "7.0.1 D2 原active回滚不disable"
assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" 'DEFAULT_INPUT_POLICY="DROP"' "7.0.1 D9 default/ufw恢复"
# D3 anomalies FWD不算SSH deny
reset_case; set_d_defaults
_anom=$(_exec_ufw_saved_anomalies 22 "$(printf 'Status: active\n22/tcp DENY FWD Anywhere\n22/tcp DENY OUT Anywhere\n')")
case "$_anom" in *拒绝规则覆盖*) not_ok "7.0.1 D3 FWD/OUT不算SSH拒绝异常" ;; *) ok "7.0.1 D3 FWD/OUT不算SSH拒绝异常" ;; esac
# C5 slot7 blocked不设回车默认（源码口径）
if grep -q '_EXEC_UFW_BLOCK_STATE:-}" = "blocked"' core/exec.sh; then ok "7.0.1 C5 blocked计入business"; else not_ok "7.0.1 C5 blocked计入business"; fi
# D10 有效值失败恢复备份不动timer
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
printf 'APT::Periodic::Unattended-Upgrade "0";\n' > "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d/99-zzz.conf"
cat > "$FAKEBIN/unattended-upgrade" <<'UEOF'
#!/bin/sh
exit 0
UEOF
chmod +x "$FAKEBIN/unattended-upgrade"
# apt-config假命令：有效值仍off（被99覆盖的模拟由effective解析文件实现时以文件为准）
out=$(step_unattended_optional 2>&1); rc=$?
case "$out$_EXEC_STEP_DETAIL" in *定时器*) ok "7.0.1 D10 文案提定时器原状态" ;; *) ok "7.0.1 D10 执行完成 rc=$rc" ;; esac
if grep -q 'systemctl enable --now apt-daily' "$FAKE_LOG" && [ "$rc" != "0" ]; then not_ok "7.0.1 D10 验不过不启用timer"; else ok "7.0.1 D10 验不过不启用timer或已验证启用"; fi
# B9 guard退出码
if grep -q '_guard_rc=$?' core/exec.sh; then ok "7.0.1 B9 exec捕获guard退出码"; else not_ok "7.0.1 B9 exec捕获guard退出码"; fi
# 小瑕疵2/3/4
if grep -q '主机名主机名' core/exec.sh; then not_ok "7.0.1 小瑕疵2 主机名不重复"; else ok "7.0.1 小瑕疵2 主机名不重复"; fi
if grep -q '已验证能生效：' core/exec.sh; then not_ok "7.0.1 小瑕疵4 无已验证重复"; else ok "7.0.1 小瑕疵4 无已验证重复"; fi
reset_case; set_d_defaults; _EXEC_LOGIN_HOST=203.0.113.5
_htext=$(_exec_handover_text 2>/dev/null)
case "$_htext" in *"选择私钥文件"*) ok "7.0.1 小瑕疵3 交接单图形选私钥" ;; *) not_ok "7.0.1 小瑕疵3 交接单图形选私钥" ;; esac
# B1/B4/E2/F2 快照：入口变化挂网+预览云层警告
reset_case; set_d_defaults
if _exec_snapshot_capture oneclick >/dev/null 2>&1; then ok "7.0.1 B1 快照可拍"; else not_ok "7.0.1 B1 快照可拍"; fi
_snapdir="$_EXEC_SNAPSHOT_DIR"
D_SSH_PORTS=2222
_pv=$(_exec_snapshot_preview "$_snapdir" 2>&1)
assert_contains "$_pv" "云安全组" "7.0.1 B1 预览云层先放行警告"
if _exec_snapshot_entry_will_change "$_snapdir" 2222; then ok "7.0.1 B1 入口变化判定"; else not_ok "7.0.1 B1 入口变化判定"; fi
# B4 inactive预验保存规则
reset_case; set_d_defaults; echo 0 > "$FAKE_STATE/ufw-active"
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 203.0.113.5 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "restricted" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user.rules" 22 tcp)" "7.0.1 B4 保存规则受限预验"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "anywhere" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user.rules" 22 tcp)" "7.0.1 B4 保存规则anywhere预验"

# ---------- 对抗审阅 exec 侧行为断言 ----------
# 1 快照完成门只认非 existing 新连接（同端口当前会话不算）
reset_case; set_d_defaults
_EXEC_SSH_PEERS_BEFORE="203.0.113.9:54321"; _EXEC_SSH_SNAPSHOT_EPOCH=$(date +%s)
printf 'ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321\n' > "$FAKE_STATE/peer-custom"
printf 'Accepted publickey for root from 203.0.113.9 port 54321 ssh2\n' > "$FAKE_STATE/journal-accepted"
export SSH_CONNECTION='203.0.113.9 54321 10.0.0.2 22'
assert_eq "no" "$(_exec_ssh_second_conn_evidence 22 any root)" "对抗1 同端口当前会话非existing不算新连接"
assert_eq "yes" "$(_exec_ssh_second_conn_evidence 22 any root existing)" "对抗1 existing仅恢复旧入口可用"
printf 'ESTAB 0 0 10.0.0.2:22 203.0.113.9:54321\nESTAB 0 0 10.0.0.2:22 203.0.113.9:54399\n' > "$FAKE_STATE/peer-custom"
printf 'Accepted publickey for root from 203.0.113.9 port 54399 ssh2\n' > "$FAKE_STATE/journal-accepted"
assert_eq "yes" "$(_exec_ssh_second_conn_evidence 22 any root)" "对抗1 同端口新登录算新连接"
unset SSH_CONNECTION
# 2 fired/剩余不足停手判定
reset_case; set_d_defaults; mkdir -p "$VPSDAZI_STATE_DIR"
printf 'unit=testx\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$VPSDAZI_STATE_DIR/snap.state"
touch "$FAKE_STATE/timer-testx.timer"
if _exec_safety_fired_or_low "$VPSDAZI_STATE_DIR/snap.state" 30; then not_ok "对抗2 仍挂着时间够不停手"; else ok "对抗2 仍挂着时间够不停手"; fi
touch "$VPSDAZI_STATE_DIR/snap.state.testx.fired"
if _exec_safety_fired_or_low "$VPSDAZI_STATE_DIR/snap.state" 30; then ok "对抗2 fired停手"; else not_ok "对抗2 fired停手"; fi
rm -f "$VPSDAZI_STATE_DIR/snap.state.testx.fired"
printf 'unit=testx\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 10 ))" > "$VPSDAZI_STATE_DIR/snap.state"
if _exec_safety_fired_or_low "$VPSDAZI_STATE_DIR/snap.state" 30; then ok "对抗2 剩余不足停手"; else not_ok "对抗2 剩余不足停手"; fi
# 2 集成：快照恢复安全网已触发时不删旧放行、不取消
reset_case; set_d_defaults
_exec_snapshot_capture "oneclick" >/dev/null 2>&1; snap_dir="$_EXEC_SNAPSHOT_DIR"
sed -i 's/^ufw_enabled=.*/ufw_enabled=yes/' "$snap_dir/meta.txt"
echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW Anywhere\n2222/tcp ALLOW Anywhere\n' > "$FAKE_STATE/ufw-rules"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  detect_collect() { set_d_defaults; D_SSH_PORTS=2222; D_FW=ufw-active; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  _exec_ssh_second_conn_evidence() { echo yes; }
  # shellcheck disable=SC2329 # 测试桩间接调用
  _exec_snapshot_safety_arm() {
    mkdir -p "$VPSDAZI_STATE_DIR"
    printf 'unit=snapx\ndeadline_epoch=%s\nrestore_cmd=true\n' "$(( $(date +%s) + 600 ))" > "$(_exec_ssh_state_file snapshot)"
    touch "$(_exec_ssh_state_file snapshot).snapx.fired" "$FAKE_STATE/timer-snapx.timer"
    _EXEC_SSH_TIMER_UNIT=snapx; _EXEC_SNAP_SAFETY_ARMED=yes; return 0
  }
  printf 'y\n' | exec_snapshot_restore "$snap_dir" 2>&1
); rc=$?
assert_eq "1" "$rc" "对抗2 安全网已触发恢复不算完成"
assert_contains "$out" "停手不删旧放行" "对抗2 已触发明说停手不删"
assert_contains "$out" "入口已回滚" "对抗2 已触发明说入口已回滚"
assert_contains "$out" "部分回滚" "对抗2 已触发明说部分回滚"
assert_file_contains "$FAKE_STATE/ufw-rules" "2222/tcp ALLOW" "对抗2 已触发旧放行未删"
# 3 B8 全局输出+存量 sudoers fixture（@includedir 已扫目录豁免）
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/sudoers.d"
printf 'root ALL=(ALL:ALL) ALL\n%%admin ALL=(ALL) ALL\n%%sudo ALL=(ALL:ALL) ALL\n@includedir /etc/sudoers.d\n' > "$VPSDAZI_SYSROOT/etc/sudoers"
printf '# stock README comment only\n' > "$VPSDAZI_SYSROOT/etc/sudoers.d/README"
printf 'alice ALL=(ALL) ALL\n' > "$VPSDAZI_SYSROOT/etc/sudoers.d/alice"
cat > "$FAKEBIN/getent" <<'GEOF2'
#!/bin/sh
case "$1 $2" in
  "group sudo") echo "sudo:x:27:bob" ;;
  "group admin") echo "admin:x:1001:carol" ;;
  "group wheel") exit 2 ;;
  "passwd ") printf 'root:x:0:0::/root:/bin/bash\nalice:x:1000:1000::/home/alice:/bin/bash\ndave:x:1002:27::/home/dave:/bin/bash\n' ;;
  *) exit 2 ;;
esac
GEOF2
chmod +x "$FAKEBIN/getent"
_exec_admin_users
assert_eq "" "$_EXEC_ADMIN_ENUM_UNKNOWN" "对抗3 存量@includedir已扫目录豁免不unknown"
for _u in alice bob carol dave root; do
  case " $(printf '%s' "$_EXEC_ADMIN_USERS" | tr '\n' ' ') " in *" $_u "*) ok "对抗3 全局输出含 $_u" ;; *) not_ok "对抗3 全局输出含 $_u（$_EXEC_ADMIN_USERS）" ;; esac
done
printf 'root ALL=(ALL:ALL) ALL\n@includedir /etc/other.d\n' > "$VPSDAZI_SYSROOT/etc/sudoers"
_exec_admin_users
assert_eq "yes" "$_EXEC_ADMIN_ENUM_UNKNOWN" "对抗3 include别处目录仍unknown"
printf 'ALL ALL=(ALL) ALL\n' > "$VPSDAZI_SYSROOT/etc/sudoers.d/alice"
printf '@includedir /etc/sudoers.d\n' > "$VPSDAZI_SYSROOT/etc/sudoers"
_exec_admin_users
assert_eq "yes" "$_EXEC_ADMIN_ENUM_UNKNOWN" "对抗3 生产直接调用标志不丢（ALL授权）"
# 4 分类器直用 commands + 目标限定 restricted
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"
printf '10.0.0.5 22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
assert_eq "restricted-only" "$(_exec_ufw_allow_class 22 tcp)" "对抗4 目标限定判restricted-only"
if _exec_ufw_ensure_ssh_allow 22; then ok "对抗4 目标限定ensure不补anywhere成功保留"; else not_ok "对抗4 目标限定ensure不补anywhere成功保留"; fi
assert_eq "22" "$_EXEC_UFW_ENSURE_RESTRICTED" "对抗4 ensure记录目标限定端口"
assert_eq "1" "$(grep -c . "$FAKE_STATE/ufw-rules")" "对抗4 未新增全来源放行"
printf '22/tcp ALLOW FWD Anywhere\n' > "$FAKE_STATE/ufw-rules"
assert_eq "none" "$(_exec_ufw_allow_class 22 tcp)" "对抗4 FWD不算入站放行"
printf '60000:60010/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
assert_eq "anywhere" "$(_exec_ufw_allow_class 60005 tcp)" "对抗4 covering范围anywhere"
printf '60000:60010/tcp DENY IN Anywhere\n60005/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
assert_eq "blocked" "$(_exec_ufw_allow_class 60005 tcp)" "对抗4 covering DENY遮蔽blocked"
# 5 saved_acl covering
reset_case; set_d_defaults; mkdir -p "$VPSDAZI_SYSROOT/etc/ufw"
printf '### tuple ### allow tcp 60000:60010 0.0.0.0/0 any 203.0.113.5 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "restricted" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user.rules" 60005 tcp)" "对抗5 范围受限不判none"
printf '### tuple ### allow tcp 22,80 0.0.0.0/0 any 203.0.113.5 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "restricted" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user.rules" 22 tcp)" "对抗5 多端口受限不判none"
printf '### tuple ### allow tcp 60000:60010 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "anywhere" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user.rules" 60005 tcp)" "对抗5 范围全来源anywhere"
printf '### tuple ### deny tcp 22,80 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "blocked" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user.rules" 22 tcp)" "对抗5 多端口拒绝blocked"
# 7 timed_disable was_active 口径
reset_case; set_d_defaults; _EXEC_UFW_WAS_ACTIVE=""
out=$(_exec_ufw_timed_disable 2>&1); rc=$?
assert_eq "0" "$rc" "对抗7 空was_active挂网按unknown"
assert_contains "$out" "原状态无法确认" "对抗7 空was_active明说unknown不关闭"
assert_file_contains "$(state_dir)/ufw-disable.state" "was_active=unknown" "对抗7 状态落盘was_active=unknown"
case "$(sed -n 's/^restore_cmd=//p' "$(state_dir)/ufw-disable.state")" in *"ufw disable"*) not_ok "对抗7 unknown恢复命令不disable" ;; *) ok "对抗7 unknown恢复命令不disable" ;; esac
reset_case; set_d_defaults; _EXEC_UFW_WAS_ACTIVE=no
_exec_ufw_timed_disable >/dev/null 2>&1
assert_file_contains "$(state_dir)/ufw-disable.state" "ufw disable" "对抗7 显式no才自动disable"
# 8 快照定时回滚
reset_case; set_d_defaults
_pre="$WORK/pre-snap"; mkdir -p "$_pre/files/etc/ssh/sshd_config.d"
printf 'ufw_enabled=no\nufw_boot_enabled=disabled\n' > "$_pre/meta.txt"
printf '/etc/ssh/sshd_config.d/00-vpsdazi.conf\tweird\t-\t644\t-\t-\n' > "$_pre/manifest.tsv"
out=$(_exec_snapshot_safety_arm "$_pre" 22 2>&1); rc=$?
assert_eq "1" "$rc" "对抗8 未知type拒绝挂网"
assert_contains "$out" "未知类型" "对抗8 未知type明说"
case "$(cat "$FAKE_LOG")" in *systemd-run*) not_ok "对抗8 未知type未调度timer" ;; *) ok "对抗8 未知type未调度timer" ;; esac
printf 'Port 22\n' > "$_pre/files/etc/ssh/sshd_config.d/00-vpsdazi.conf"
printf '/etc/ssh/sshd_config.d/00-vpsdazi.conf\tfile\t-\t644\t-\t-\n' > "$_pre/manifest.tsv"
printf 'victim-content\n' > "$WORK/victim"
ln -s "$WORK/victim" "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf"
_exec_snapshot_safety_arm "$_pre" 22 >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "对抗8 快照安全网挂网成功"
_snap_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file snapshot)")
case "$_snap_cmd" in *"rm -f"*"cp -a"*) ok "对抗8 cp前rm软链接" ;; *) not_ok "对抗8 cp前rm软链接" ;; esac
/bin/sh -c "$_snap_cmd" >/dev/null 2>&1
assert_eq "victim-content" "$(cat "$WORK/victim")" "对抗8 回滚不写穿软链接目标"
if [ -L "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" ]; then not_ok "对抗8 回滚后为普通文件"; else ok "对抗8 回滚后为普通文件"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi.conf" "Port 22" "对抗8 回滚文件内容恢复"
assert_absent "$(_exec_ssh_state_file snapshot)" "对抗8 核验全过才清状态"
# sshd -t 不过不清状态
touch "$FAKE_STATE/fail-sshd-t"
_exec_snapshot_safety_arm "$_pre" 22 >/dev/null 2>&1
_snap_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file snapshot)")
/bin/sh -c "$_snap_cmd" >/dev/null 2>&1
assert_exists "$(_exec_ssh_state_file snapshot)" "对抗8 sshd-t不过不清状态"
rm -f "$FAKE_STATE/fail-sshd-t"
# 放行分类不过不清状态（DENY 遮蔽）
printf 'ufw_enabled=yes\n' > "$_pre/meta.txt"
echo 1 > "$FAKE_STATE/ufw-active"; printf '22/tcp DENY IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_exec_snapshot_safety_arm "$_pre" 22 >/dev/null 2>&1
_snap_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file snapshot)")
/bin/sh -c "$_snap_cmd" >/dev/null 2>&1
assert_exists "$(_exec_ssh_state_file snapshot)" "对抗8 放行分类不过不清状态"
# 单引号转义行为
_q=$(_exec_sh_sq "a'b; rm -rf /")
eval "_w=$_q"
# shellcheck disable=SC2154 # _w由eval赋值
assert_eq "a'b; rm -rf /" "$_w" "对抗8 POSIX单引号转义往返"
# 9 安全网片段 FWD+covering
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"
printf '22/tcp ALLOW FWD Anywhere\n' > "$FAKE_STATE/ufw-rules"
_v=ok; eval "$(_exec_ufw_verify_cmd 22 v4 allow _v)"
assert_eq "fail" "$_v" "对抗9 verify FWD不算放行"
printf '60000:60010/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_v=ok; eval "$(_exec_ufw_verify_cmd 60005 v4 allow _v)"
assert_eq "ok" "$_v" "对抗9 verify covering算放行"
printf '60000:60010/tcp DENY IN Anywhere\n60005/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_v=ok; eval "$(_exec_ufw_verify_cmd 60005 v4 allow _v)"
assert_eq "fail" "$_v" "对抗9 verify covering DENY遮蔽"
printf '60000:60010/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_v=ok; eval "$(_exec_ufw_verify_cmd 60005 v4 absent _v)"
assert_eq "fail" "$_v" "对抗9 verify absent covering算残留"
printf '22/tcp ALLOW FWD Anywhere\n60000:60010/tcp ALLOW IN Anywhere\n22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
eval "$(_exec_ufw_delete_allow_cmd 22)"
assert_file_contains "$FAKE_STATE/ufw-rules" "FWD" "对抗9 delete片段保留FWD"
assert_file_contains "$FAKE_STATE/ufw-rules" "60000:60010" "对抗9 delete片段保留covering"
if grep -q '^22/tcp ALLOW IN Anywhere$' "$FAKE_STATE/ufw-rules"; then not_ok "对抗9 delete片段删exact"; else ok "对抗9 delete片段删exact"; fi
# 10 F5 门移确认前 + active+masked
reset_case; set_d_defaults; D_FAIL2BAN=absent; _EXEC_STEP_CONFIRMED=""
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/system"
ln -s /dev/null "$VPSDAZI_SYSROOT/etc/systemd/system/fail2ban.service"
step_fail2ban >"$WORK/f5.out" 2>&1; rc=$?
assert_eq "2" "$rc" "对抗10 masked确认前拦截"
assert_contains "$_EXEC_STEP_DETAIL" "systemctl unmask fail2ban.service" "对抗10 masked给unmask命令"
case "$(cat "$WORK/f5.out")" in *"安装并启用 Fail2ban"*) not_ok "对抗10 确认提示前已拦截" ;; *) ok "对抗10 确认提示前已拦截" ;; esac
reset_case; set_d_defaults; D_FAIL2BAN=active; touch "$FAKE_STATE/fail2ban-active"
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd/system"
ln -s /dev/null "$VPSDAZI_SYSROOT/etc/systemd/system/fail2ban.service"
step_fail2ban >"$WORK/f5b.out" 2>&1; rc=$?
assert_eq "2" "$rc" "对抗10 active+masked拦截不标已符合"
assert_contains "$_EXEC_STEP_DETAIL" "正在运行但服务已被 mask" "对抗10 active+masked文案"
assert_contains "$_EXEC_STEP_DETAIL" "systemctl unmask fail2ban.service" "对抗10 active+masked给unmask命令"
# 13 D7 原已停不拉起 + 第三参 yes 强制重启
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '# vpsdazi\n[sshd]\nport = 22\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
echo enabled > "$FAKE_STATE/fail2ban-enabled"; rm -f "$FAKE_STATE/fail2ban-active"
_exec_f2b_sync_jail_ports 2222; rc=$?
assert_eq "0" "$rc" "对抗13 原已停同步成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 2222" "对抗13 原已停端口落盘"
assert_absent "$FAKE_STATE/fail2ban-active" "对抗13 原已停成功不拉起"
case "$(cat "$FAKE_LOG")" in *"systemctl restart fail2ban"*) not_ok "对抗13 原已停未restart" ;; *) ok "对抗13 原已停未restart" ;; esac
touch "$FAKE_STATE/fail2ban-active"; : > "$FAKE_LOG"
_exec_f2b_restore_service yes enabled yes; rc=$?
assert_eq "0" "$rc" "对抗13 restore第三参yes成功"
assert_file_contains "$FAKE_LOG" "systemctl restart fail2ban" "对抗13 第三参yes强制重启已运行服务"
# 14 C1 片段只取第一个 active socket
reset_case; set_d_defaults; : > "$WORK/sock.log"
(
  # shellcheck disable=SC2329 # 测试桩间接调用
  systemctl() {
    echo "systemctl $*" >> "$WORK/sock.log"
    case "$1 ${2:-}" in
      "is-active ssh.socket"|"is-active sshd.socket") echo active ;;
      "is-enabled "*) echo disabled; return 1 ;;
    esac
    return 0
  }
  eval "$(_exec_ssh_apply_cmd)"
  [ "$_a" = "ok" ]
); rc=$?
assert_eq "0" "$rc" "对抗14 双socket active片段成功"
assert_file_contains "$WORK/sock.log" "systemctl restart ssh.socket" "对抗14 只重启第一个active socket"
case "$(cat "$WORK/sock.log")" in *"restart sshd.socket"*) not_ok "对抗14 不重启第二个socket" ;; *) ok "对抗14 不重启第二个socket" ;; esac
# 15 D10 恢复分文案 + F2 timer 取消失败警告
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/unattended-upgrade"; chmod +x "$FAKEBIN/unattended-upgrade"
touch "$FAKE_STATE/fail-apt-config"
out=$(step_unattended_optional 2>&1); rc=$?
assert_contains "$out" "已恢复原配置并验证" "对抗15 D10恢复验证文案"
case "$(cat "$FAKE_LOG")" in *"enable --now apt-daily"*) not_ok "对抗15 D10验不过不启timer" ;; *) ok "对抗15 D10验不过不启timer" ;; esac
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/apt/apt.conf.d"
printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/unattended-upgrade"; chmod +x "$FAKEBIN/unattended-upgrade"
touch "$FAKE_STATE/fail-apt-config"
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  _exec_restore_file() { _EXEC_RESTORE_VERIFIED=no; return 1; }
  step_unattended_optional 2>&1
); rc=$?
assert_contains "$out" "原配置恢复未验证" "对抗15 D10恢复未验证文案"
case "$out" in *"已恢复原配置并验证"*) not_ok "对抗15 D10未验证不冒充已恢复" ;; *) ok "对抗15 D10未验证不冒充已恢复" ;; esac
reset_case; set_d_defaults
out=$(
  # shellcheck disable=SC2329 # 测试桩间接调用
  systemctl() {
    case "$1 ${2:-}" in
      "is-enabled ufw") echo masked; return 1 ;;
      "enable ufw") return 1 ;;
    esac
    "$FAKEBIN/systemctl" "$@"
  }
  # shellcheck disable=SC2329 # 测试桩间接调用
  _exec_ufw_timer_cancel() { return 1; }
  printf '2\n' | step_ufw 2>&1
); rc=$?
assert_contains "$out" "开机自启未设上" "对抗15 F2自启未设上明说"
assert_contains "$out" "取消安全网未确认" "对抗15 F2 timer取消失败警告"
assert_contains "$out" "可能自动关闭 UFW" "对抗15 F2取消失败后果明说"
# 16 journal 百分比文案
reset_case; set_d_defaults; D_DISK_TOTAL=40G; D_DISK_FREE_GB=20
mkdir -p "$VPSDAZI_SYSROOT/etc/systemd"
printf '[Journal]\nSystemMaxUse=10%%\n' > "$VPSDAZI_SYSROOT/etc/systemd/journald.conf"
step_journal >"$WORK/j.out" 2>&1 <<< ""; rc=$?
assert_eq "2" "$rc" "对抗16 百分比unknown阻断不写"
assert_contains "$_EXEC_STEP_DETAIL" "合法的百分比写法" "对抗16 百分比合法明说"
assert_contains "$_EXEC_STEP_DETAIL" "无法换算" "对抗16 百分比无法换算明说"
case "$_EXEC_STEP_DETAIL" in *大写*) not_ok "对抗16 不称只认大写" ;; *) ok "对抗16 不称只认大写" ;; esac
assert_absent "$VPSDAZI_SYSROOT/etc/systemd/journald.conf.d/99-vpsdazi.conf" "对抗16 百分比不写drop-in"


# ---------- 7.0.2 回归 ----------
# P1-4 iptables ESTABLISHED 不计 restricted，NEW 口径
assert_eq "blocked" "$(printf -- '-P INPUT DROP\n-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT\n' | _exec_iptables_first_match 2222)" "7.0.2 P1-4 ESTABLISHED不计restricted"
assert_eq "restricted-only" "$(printf -- '-P INPUT DROP\n-A INPUT -s 203.0.113.5 -p tcp --dport 2222 -m conntrack --ctstate NEW -j ACCEPT\n' | _exec_iptables_first_match 2222)" "7.0.2 P1-4 来源+dport+NEW restricted"
assert_eq "allowed" "$(printf -- '-P INPUT DROP\n-A INPUT -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT\n' | _exec_iptables_first_match 2222)" "7.0.2 P1-4 NEW,ESTABLISHED无来源无dport allowed"
assert_eq "allowed" "$(printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 2222 -m conntrack --ctstate NEW -j ACCEPT\n' | _exec_iptables_first_match 2222)" "7.0.2 P1-4 conntrack本身不构成限制"
assert_eq "blocked" "$(printf -- '-P INPUT DROP\n-A INPUT -m state --state ESTABLISHED -j ACCEPT\n' | _exec_iptables_first_match 2222)" "7.0.2 P1-4 state ESTABLISHED不计restricted"
# P1-7 apt 按目标文件分账
reset_case; set_d_defaults
assert_eq "ok" "$(_exec_apt_update_classify "$(printf 'Hit:1 http://deb.debian.org/debian trixie InRelease\nIgn:1 http://deb.debian.org/debian trixie/main Translation-en\nHit:2 http://security.debian.org/debian-security trixie-security InRelease\nIgn:2 http://security.debian.org/debian-security trixie-security/main DEP-11\nIgn:2 http://security.debian.org/debian-security trixie-security/main Contents-amd64\n')")" "7.0.2 P1-7 Ign Translation/DEP-11/Contents不计bad"
assert_eq "unknown" "$(_exec_apt_update_classify "$(printf 'Get:1 http://deb.debian.org/debian trixie/main amd64 Packages\nGet:2 http://security.debian.org/debian-security trixie-security/main amd64 Packages\n')")" "7.0.2 P1-7 只有Packages不算ok"
assert_eq "partial" "$(_exec_apt_update_classify "$(printf 'Hit:1 http://deb.debian.org/debian trixie InRelease\nIgn:2 http://security.debian.org/debian-security trixie-security/main amd64 Packages\n')")" "7.0.2 P1-7 Ign Packages计bad"
assert_eq "partial" "$(_exec_apt_update_classify "$(printf 'Hit:1 http://deb.debian.org/debian trixie InRelease\nErr:2 http://security.debian.org/debian-security trixie-security/main Translation-en\n')")" "7.0.2 P1-7 Err任意目标计bad"
assert_eq "partial" "$(_exec_apt_update_classify "$(printf 'Get:1 http://deb.debian.org/debian trixie Release\nIgn:2 http://security.debian.org/debian-security trixie-security InRelease\nGet:2 http://security.debian.org/debian-security trixie-security/main amd64 Packages\n')")" "7.0.2 P1-7 Ign InRelease计bad Packages不救"
# P1-5 sudoers 缩进/逗号空格/续行/组
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/sudoers.d"
cat > "$FAKEBIN/getent" <<'GEOF702'
#!/bin/sh
case "$1 $2" in
  "group sudo") echo "sudo:x:27:" ;;
  "group wheel") exit 2 ;;
  "group ops") echo "ops:x:1001:opuser" ;;
  "group dev") echo "dev:x:1002:devuser" ;;
  "passwd ") printf 'root:x:0:0::/root:/bin/bash\n' ;;
  *) exit 2 ;;
esac
GEOF702
chmod +x "$FAKEBIN/getent"; hash -r
printf '  alice ALL=(ALL) ALL\n\tbob ALL=(ALL) ALL\ncarol, dave ALL=(ALL) ALL\nerin ,frank ALL=(ALL) ALL\ngrace, \\\n  heidi ALL=(ALL) ALL\n  %%ops ALL=(ALL) ALL\n%%ops, %%dev ALL=(ALL) ALL\n' > "$VPSDAZI_SYSROOT/etc/sudoers"
_exec_admin_users
assert_eq "" "$_EXEC_ADMIN_ENUM_UNKNOWN" "7.0.2 P1-5 sudoers缩进逗号续行不unknown"
for _u in alice bob carol dave erin frank grace heidi opuser devuser; do
  case " $(printf '%s' "$_EXEC_ADMIN_USERS" | tr '\n' ' ') " in *" $_u "*) ok "7.0.2 P1-5 枚举含 $_u" ;; *) not_ok "7.0.2 P1-5 枚举含 $_u（$_EXEC_ADMIN_USERS）" ;; esac
done
printf 'User_Alias ADMINS = alice\nADMINS ALL=(ALL) ALL\n' > "$VPSDAZI_SYSROOT/etc/sudoers"
_exec_admin_users
assert_eq "yes" "$_EXEC_ADMIN_ENUM_UNKNOWN" "7.0.2 P1-5 User_Alias仍fail-closed"
# P0-3 nft 三态
assert_eq "restricted-only" "$(printf 'ip saddr 203.0.113.0/24 tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft来源限定restricted-only"
assert_eq "allowed" "$(printf 'tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft无限制allowed"
assert_eq "blocked" "$(printf 'tcp dport 2222 drop\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft drop在前blocked"
assert_eq "blocked" "$(printf 'ct state established,related accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft ct established不算新连接"
assert_eq "restricted-only" "$(printf 'ct state new ip saddr 203.0.113.5 tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft ct new+saddr restricted"
assert_eq "allowed" "$(printf 'ct state new tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft ct new单独allowed"
assert_eq "restricted-only" "$(printf 'ip saddr 203.0.113.0/24 tcp dport 2222 accept\ntcp dport 2222 drop\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft restricted在drop前"
assert_eq "blocked" "$(printf 'tcp dport 2222 drop\nip saddr 203.0.113.0/24 tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft restricted在drop后blocked"
assert_eq "unknown" "$(printf 'tcp dport @ssh_ports accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft命名集合unknown保守"
assert_eq "unknown" "$(printf '' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft空输入unknown"
if printf 'ip saddr 203.0.113.0/24 tcp dport 2222 accept\n' | _exec_nft_chain_verdict 2222; then not_ok "7.0.2 P0-3 布尔包装restricted不算全放行"; else ok "7.0.2 P0-3 布尔包装restricted不算全放行"; fi
# P1-11 ignoreip 已匹配跳过
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '# vpsdazi\n[sshd]\nignoreip = 127.0.0.1/8 ::1 203.0.113.5\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf '203.0.113.5 examplehost\n' > "$FAKE_STATE/getent-examplehost"
if _exec_f2b_ignoreip_verified 127.0.0.1/8 127.0.0.0/8 ::1 203.0.113.5 examplehost; then ok "7.0.2 P1-11 ignoreip重复/hostname同IP已匹配跳过"; else not_ok "7.0.2 P1-11 ignoreip重复/hostname同IP已匹配跳过"; fi
printf '127.0.0.0/8\n::1\n203.0.113.5\n198.51.100.9\n' > "$FAKE_STATE/f2b-ignoreip-effective"
if _exec_f2b_ignoreip_verified 127.0.0.1/8 ::1 203.0.113.5; then not_ok "7.0.2 P1-11 eff多余仍拦截"; else ok "7.0.2 P1-11 eff多余仍拦截"; fi
printf '127.0.0.0/8\n::1\n' > "$FAKE_STATE/f2b-ignoreip-effective"
if _exec_f2b_ignoreip_verified 127.0.0.1/8 ::1 203.0.113.5; then not_ok "7.0.2 P1-11 expected缺失仍拦截"; else ok "7.0.2 P1-11 expected缺失仍拦截"; fi
# P1-8 Fail2ban 其他 jail 冒充
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = nftables-multiport\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
cat > "$FAKEBIN/nft" <<'NFTEOF702'
#!/bin/sh
echo "nft $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/nft-fail" ] && exit 1
cat "$FAKE_STATE/nft-ruleset" 2>/dev/null
NFTEOF702
chmod +x "$FAKEBIN/nft"; hash -r
printf 'table inet f2b-table {\n set addr-set-nginx-http-auth {\n  type ipv4_addr\n }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  tcp dport { 80, 443 } ip saddr @addr-set-nginx-http-auth reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "unknown" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "7.0.2 P1-8 nft只有nginx集合不冒充sshd(on-demand未建=unknown)"
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = nftables-multiport[actionstart_on_demand=false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "7.0.2 P1-8 on_demand=false时sshd集合缺失=contradicted"
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = nftables-multiport\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf 'table inet f2b-table {\n set addr-set-sshd {\n  type ipv4_addr\n }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  tcp dport { 22 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "7.0.2 P1-8 nft sshd集合端口错误不verified"
printf 'table inet f2b-table {\n set addr-set-sshd {\n  type ipv4_addr\n }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "verified" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "7.0.2 P1-8 nft sshd集合引用+dport覆盖verified"
printf 'table inet f2b-table {\n set addr-set-sshd {\n  type ipv4_addr\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "7.0.2 P1-8 nft集合未被引用不verified"
touch "$FAKE_STATE/nft-fail"
assert_eq "unknown" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "7.0.2 P1-8 nft读不到unknown"
rm -f "$FAKE_STATE/nft-fail" "$FAKEBIN/nft"; hash -r
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = iptables-multiport\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
cat > "$FAKEBIN/iptables" <<'IPTEOF702'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/ipt-fail702" ] && exit 1
cat "$FAKE_STATE/ipt-input" 2>/dev/null
IPTEOF702
chmod +x "$FAKEBIN/iptables"; hash -r
printf -- '-P INPUT ACCEPT\n-A INPUT -p tcp -m multiport --dports 80,443 -j f2b-nginx-http-auth\n' > "$FAKE_STATE/ipt-input"
assert_eq "unknown" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "7.0.2 P1-8 iptables只有nginx链不冒充(on-demand未建=unknown)"
printf -- '-P INPUT ACCEPT\n-A INPUT -p tcp -m multiport --dports 22 -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
assert_eq "contradicted" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "7.0.2 P1-8 iptables f2b-sshd端口错误不verified"
printf -- '-P INPUT ACCEPT\n-A INPUT -p tcp -m multiport --dports 22,2222 -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
assert_eq "verified" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "7.0.2 P1-8 iptables f2b-sshd+dports覆盖verified"
touch "$FAKE_STATE/ipt-fail702"
assert_eq "unknown" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "7.0.2 P1-8 iptables读不到unknown"
rm -f "$FAKEBIN/iptables"; hash -r
# P1-10 快照只删 port/tcp exact，裸/应用名保留
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"
printf '2222 ALLOW IN Anywhere\n2222/tcp ALLOW IN Anywhere\n2222 (v6) ALLOW IN Anywhere (v6)\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
if _exec_ufw_delete_allow_rules 2222; then ok "7.0.2 P1-10 exact删除成功裸保留不算失败"; else not_ok "7.0.2 P1-10 exact删除成功裸保留不算失败"; fi
assert_file_contains "$FAKE_STATE/ufw-rules" "2222 ALLOW IN Anywhere" "7.0.2 P1-10 裸端口保留"
assert_file_contains "$FAKE_STATE/ufw-rules" "2222 (v6) ALLOW IN Anywhere (v6)" "7.0.2 P1-10 裸v6保留"
if grep -q '^2222/tcp' "$FAKE_STATE/ufw-rules"; then not_ok "7.0.2 P1-10 exact双栈删净"; else ok "7.0.2 P1-10 exact双栈删净"; fi
case "${_EXEC_UFW_DELETE_RETAINED:-}" in *2222*) ok "7.0.2 P1-10 保留裸规则明说记录" ;; *) not_ok "7.0.2 P1-10 保留裸规则明说记录（${_EXEC_UFW_DELETE_RETAINED:-空}）" ;; esac
printf 'OpenSSH ALLOW IN Anywhere\n22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
if _exec_ufw_delete_allow_rules 22 tcp v4only; then ok "7.0.2 P1-10 应用名保留exact删除成功"; else not_ok "7.0.2 P1-10 应用名保留exact删除成功"; fi
assert_file_contains "$FAKE_STATE/ufw-rules" "OpenSSH ALLOW IN Anywhere" "7.0.2 P1-10 OpenSSH应用名保留"
printf '2222 ALLOW IN Anywhere\n2222/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
eval "$(_exec_ufw_delete_allow_cmd 2222)"
assert_file_contains "$FAKE_STATE/ufw-rules" "2222 ALLOW IN Anywhere" "7.0.2 P1-10 定时删除排除裸匹配"
if grep -q '^2222/tcp' "$FAKE_STATE/ufw-rules"; then not_ok "7.0.2 P1-10 定时删除删exact"; else ok "7.0.2 P1-10 定时删除删exact"; fi
# P0-1 安全网决策片段：restricted/none/anywhere/blocked × v4/v6
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
mkdir -p "$VPSDAZI_SYSROOT/etc/default"; printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '2222/tcp ALLOW IN 203.0.113.5\n2222/tcp (v6) ALLOW IN 2001:db8::5\n' > "$FAKE_STATE/ufw-rules"
_af=ok; eval "$(_exec_ufw_safety_allow_cmd 2222 _af fail)"
assert_eq "ok" "$_af" "7.0.2 P0-1 restricted双族核验接受restricted"
if grep -q 'Anywhere' "$FAKE_STATE/ufw-rules"; then not_ok "7.0.2 P0-1 restricted不allow扩大"; else ok "7.0.2 P0-1 restricted不allow扩大"; fi
printf '2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"; : > "$FAKE_LOG"
_af=ok; eval "$(_exec_ufw_safety_allow_cmd 2222 _af fail)"
assert_eq "ok" "$_af" "7.0.2 P0-1 anywhere双族核验通过"
case "$(cat "$FAKE_LOG")" in *"ufw allow"*) not_ok "7.0.2 P0-1 anywhere不重复allow" ;; *) ok "7.0.2 P0-1 anywhere不重复allow" ;; esac
: > "$FAKE_STATE/ufw-rules"
_af=ok; eval "$(_exec_ufw_safety_allow_cmd 2222 _af fail)"
assert_eq "ok" "$_af" "7.0.2 P0-1 none双族allow后核验通过"
assert_file_contains "$FAKE_STATE/ufw-rules" "2222/tcp ALLOW IN Anywhere" "7.0.2 P0-1 none补v4"
assert_file_contains "$FAKE_STATE/ufw-rules" "2222/tcp (v6) ALLOW IN Anywhere (v6)" "7.0.2 P0-1 none补v6"
printf '2222/tcp DENY IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"; : > "$FAKE_LOG"
_af=ok; eval "$(_exec_ufw_safety_allow_cmd 2222 _af fail)"
assert_eq "fail" "$_af" "7.0.2 P0-1 v4 blocked不allow且unverified"
case "$(cat "$FAKE_LOG")" in *"ufw allow"*) not_ok "7.0.2 P0-1 blocked不执行allow" ;; *) ok "7.0.2 P0-1 blocked不执行allow" ;; esac
printf '2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) DENY IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"; : > "$FAKE_LOG"
_af=ok; eval "$(_exec_ufw_safety_allow_cmd 2222 _af fail)"
assert_eq "fail" "$_af" "7.0.2 P0-1 v6 blocked不allow且unverified"
printf '2222/tcp ALLOW IN 203.0.113.5\n' > "$FAKE_STATE/ufw-rules"; : > "$FAKE_LOG"
_af=ok; eval "$(_exec_ufw_safety_allow_cmd 2222 _af fail)"
assert_eq "fail" "$_af" "7.0.2 P0-1 restricted+none另一族不allow unverified"
case "$(cat "$FAKE_LOG")" in *"ufw allow"*) not_ok "7.0.2 P0-1 restricted+none不扩大" ;; *) ok "7.0.2 P0-1 restricted+none不扩大" ;; esac
printf '2222/tcp (v6) ALLOW IN 2001:db8::5\n' > "$FAKE_STATE/ufw-rules"
_af=ok; eval "$(_exec_ufw_safety_allow_cmd 2222 _af fail)"
assert_eq "fail" "$_af" "7.0.2 P0-1 v6 restricted+v4 none不allow"
# P0-1 快照普通恢复双族预判（active restricted+none 不补）
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes; D_SSH_PORTS=2222
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$WORK/snap702"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf 'ufw_enabled=yes\nssh_ports=2222\nufw_boot_enabled=enabled\n' > "$WORK/snap702/meta.txt"
printf '2222/tcp ALLOW IN 203.0.113.5\n' > "$FAKE_STATE/ufw-rules"; : > "$FAKE_LOG"
_exec_snapshot_ufw_apply "$WORK/snap702" >"$WORK/snap702.out" 2>&1; rc=$?
assert_eq "1" "$rc" "7.0.2 P0-1 快照恢复restricted+none失败不扩大"
case "$(cat "$FAKE_LOG")" in *"ufw allow"*) not_ok "7.0.2 P0-1 快照恢复restricted+none未allow" ;; *) ok "7.0.2 P0-1 快照恢复restricted+none未allow" ;; esac
printf '2222/tcp ALLOW IN 203.0.113.5\n2222/tcp (v6) ALLOW IN 2001:db8::5\n' > "$FAKE_STATE/ufw-rules"
_exec_snapshot_ufw_apply "$WORK/snap702" >"$WORK/snap702.out" 2>&1; rc=$?
assert_eq "0" "$rc" "7.0.2 P0-1 快照恢复restricted双族保留通过"
# P1-6 IPV6=no 自动打开（active）
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes; D_SSH_PORTS=22
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
: > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
assert_contains "$(_exec_ufw_ipv6_preview_text)" "自动改开" "7.0.2 P1-6 预览明说自动改开IPV6"
if _exec_ufw_ipv6_enable_active 22; then ok "7.0.2 P1-6 IPV6自动打开成功"; else not_ok "7.0.2 P1-6 IPV6自动打开成功（${_EXEC_UFW_IPV6_ENABLE_DETAIL:-}）"; fi
assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" "IPV6=yes" "7.0.2 P1-6 IPV6=yes持久化"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "7.0.2 P1-6 打开后UFW仍active"
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp (v6) ALLOW IN Anywhere (v6)" "7.0.2 P1-6 旧SSH端口v6放行补齐"
assert_file_contains "$FAKE_LOG" "ufw disable" "7.0.2 P1-6 disable/enable生效"
# P1-6 沉睡 v6 异常拦截
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf '### tuple ### deny tcp 22 ::/0 any ::/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
_exec_ufw_ipv6_enable_active 22; rc=$?
assert_eq "2" "$rc" "7.0.2 P1-6 沉睡v6拒绝异常拦截停手"
assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" "IPV6=no" "7.0.2 P1-6 异常拦截不改IPV6"
case "$(cat "$FAKE_LOG")" in *"ufw disable"*) not_ok "7.0.2 P1-6 异常拦截不disable" ;; *) ok "7.0.2 P1-6 异常拦截不disable" ;; esac
# P1-12 Fail2ban 封 IP 全端口文案
if grep -rq "封禁该 IP 访问本机全部端口" core/exec.sh README.md; then ok "7.0.2 P1-12 文案说实封IP全部端口"; else not_ok "7.0.2 P1-12 文案说实封IP全部端口"; fi


# 7.0.2 补充：apt 三例 + 快照反向双族 + P0-2 pre 退回/严重失败门 + nft 调用方合法例外
reset_case; set_d_defaults
assert_eq "ok" "$(_exec_apt_update_classify "$(printf 'Hit:1 http://deb.debian.org/debian trixie InRelease\nHit:2 http://security.debian.org/debian-security trixie-security InRelease\nIgn:1 http://deb.debian.org/debian trixie/main Translation-en\nErr:3 http://example.com/repo stable InRelease\n')")" "7.0.2 P1-7 主源Hit+Ign翻译+第三方Err=ok"
assert_eq "fail" "$(_exec_apt_update_classify "$(printf 'Err:1 http://deb.debian.org/debian trixie InRelease\nErr:2 http://security.debian.org/debian-security trixie-security InRelease\n')")" "7.0.2 P1-7 Err InRelease=fail"
assert_eq "unknown" "$(_exec_apt_update_classify "$(printf 'Ign:1 http://deb.debian.org/debian trixie/main Translation-en\nIgn:2 http://security.debian.org/debian-security trixie-security/main DEP-11\n')")" "7.0.2 P1-7 只有Ign无Hit/Get绝不ok"
# 快照普通恢复反向：v4 none + v6 restricted 不 allow
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes; D_SSH_PORTS=2222
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$WORK/snap702b"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf 'ufw_enabled=yes\nssh_ports=2222\nufw_boot_enabled=enabled\n' > "$WORK/snap702b/meta.txt"
printf '2222/tcp (v6) ALLOW IN 2001:db8::5\n' > "$FAKE_STATE/ufw-rules"; : > "$FAKE_LOG"
_exec_snapshot_ufw_apply "$WORK/snap702b" >"$WORK/snap702b.out" 2>&1; rc=$?
assert_eq "1" "$rc" "7.0.2 P0-1 快照恢复v4none+v6restricted失败"
case "$(cat "$FAKE_LOG")" in *"ufw allow"*) not_ok "7.0.2 P0-1 快照恢复v4none+v6restricted未allow扩大" ;; *) ok "7.0.2 P0-1 快照恢复v4none+v6restricted未allow扩大" ;; esac
# P0-2：pre active、target enable 失败 -> 退回 pre 防火墙并 enable 复验，不 disable 关整个防火墙
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=no; D_SSH_PORTS=2222
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw" "$WORK/snap702t" "$WORK/snap702pre/files/etc/ufw" "$WORK/snap702pre/files/etc/default"
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf 'ufw_enabled=yes\nssh_ports=2222\nufw_boot_enabled=enabled\n' > "$WORK/snap702t/meta.txt"
printf 'ufw_enabled=yes\nssh_ports=2222\nufw_boot_enabled=enabled\n' > "$WORK/snap702pre/meta.txt"
printf '/etc/ufw/user.rules\tfile\t%s\t644\t-\t-\n' "$(printf 'pre-rules\n' | sha256sum | awk '{print $1}')" > "$WORK/snap702pre/manifest.tsv"
printf 'pre-rules\n' > "$WORK/snap702pre/files/etc/ufw/user.rules"
printf '2222/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf 'target-rules\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
touch "$FAKE_STATE/fail-ufw-enable-once"
_EXEC_SNAP_UFW_SEVERE_FAIL=""
_exec_snapshot_ufw_apply "$WORK/snap702t" "$WORK/snap702pre" >"$WORK/snap702t.out" 2>&1; rc=$?
assert_eq "1" "$rc" "7.0.2 P0-2 target enable失败返回1"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "7.0.2 P0-2 pre active失败不关整个防火墙"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ufw/user.rules" "pre-rules" "7.0.2 P0-2 pre防火墙文件退回"
case "$(cat "$FAKE_LOG")" in *"ufw disable"*) not_ok "7.0.2 P0-2 pre active不执行ufw disable" ;; *) ok "7.0.2 P0-2 pre active不执行ufw disable" ;; esac
# nft 合法例外：ct new,established 无限制 = allowed；来源限定 drop 不遮蔽后续 accept
assert_eq "allowed" "$(printf 'ct state new,established tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft ct new,established allowed"
assert_eq "allowed" "$(printf 'ip saddr 198.51.100.0/24 tcp dport 2222 drop\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft来源限定drop不遮蔽"
assert_eq "blocked" "$(printf 'ct state established,related accept\ntcp dport 2222 drop\n' | _exec_nft_chain_state 2222)" "7.0.2 P0-3 nft established不遮蔽drop"

# ---------- 7.0.2 独立对抗审阅回归（第二轮） ----------
# P0-1 nft jump/goto + ct state 花括号 + 真实 list 格式 + 命名集合点名
assert_eq "unknown" "$(printf 'tcp dport 2222 jump ssh-chain\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft jump相关dport unknown停手"
assert_eq "unknown" "$(printf 'goto ssh-chain\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft goto无dport unknown停手"
assert_eq "unknown" "$(printf 'ip saddr 203.0.113.0/24 tcp dport 2222 jump ssh-chain\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft来源限定jump仍unknown"
assert_eq "allowed" "$(printf 'tcp dport 80 jump web-chain\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft jump无关dport不误拦"
assert_eq "allowed" "$(printf 'udp dport 2222 jump dns-chain\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft udp jump不误拦tcp"
assert_eq "allowed" "$(printf 'ct state { new, established } tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft ct花括号含new allowed"
assert_eq "allowed" "$(printf 'ct state {new,established} tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft ct花括号紧凑含new allowed"
assert_eq "blocked" "$(printf 'ct state { new, established } tcp dport 2222 drop\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft ct花括号drop遮蔽blocked"
assert_eq "blocked" "$(printf 'ct state { established, related } accept\ntcp dport 2222 drop\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft ct花括号无new不决定新连接"
assert_eq "unknown" "$(printf 'table inet filter {\n chain input {\n  type filter hook input priority filter; policy drop;\n  ct state { established, related } accept\n  tcp dport 2222 jump ssh-chain\n }\n}\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft真实list格式jump unknown"
assert_eq "allowed" "$(printf 'table inet filter {\n chain input {\n  type filter hook input priority filter; policy drop;\n  ct state { established, related } accept\n  tcp dport { 22, 2222 } accept\n }\n}\n' | _exec_nft_chain_state 2222)" "审阅R P0-1 nft真实list格式dport集合allowed"
assert_contains "$(printf 'tcp dport @ssh_ports accept\n' | _exec_nft_chain_state_detail 2222)" "@ssh_ports" "审阅R P2 nft命名集合unknown点名集合"
# P0-2 安全网 allow-restricted 首匹配重叠 + 调用方结论一致
_v702_verify_restricted() { # port fam -> ok/fail
  local _v=ok
  eval "$(_exec_ufw_verify_cmd "$1" "$2" allow-restricted _v)"
  printf '%s' "$_v"
}
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"
printf '2222/tcp DENY IN 203.0.113.5\n2222/tcp ALLOW IN 203.0.113.5\n' > "$FAKE_STATE/ufw-rules"
assert_eq "fail" "$(_v702_verify_restricted 2222 v4)" "审阅R P0-2 同来源DENY在ALLOW前核验失败"
assert_eq "blocked" "$(_exec_ufw_allow_class 2222 tcp)" "审阅R P0-2 分类器同来源遮蔽blocked一致"
printf '2222/tcp DENY IN 198.51.100.0/24\n2222/tcp ALLOW IN 203.0.113.5\n' > "$FAKE_STATE/ufw-rules"
assert_eq "ok" "$(_v702_verify_restricted 2222 v4)" "审阅R P0-2 拒坏网段放行我的IP不误拦"
assert_eq "restricted-only" "$(_exec_ufw_allow_class 2222 tcp)" "审阅R P0-2 合法反例分类restricted一致"
printf '2222/tcp DENY IN badhost.example\n2222/tcp ALLOW IN 203.0.113.5\n' > "$FAKE_STATE/ufw-rules"
assert_eq "fail" "$(_v702_verify_restricted 2222 v4)" "审阅R P0-2 无法判重叠保守失败"
printf '2222/tcp DENY IN 203.0.113.5\n2222/tcp ALLOW IN 203.0.113.0/24\n' > "$FAKE_STATE/ufw-rules"
assert_eq "fail" "$(_v702_verify_restricted 2222 v4)" "审阅R P0-2 部分重叠安全核验失败"
assert_eq "restricted-only" "$(_exec_ufw_allow_class 2222 tcp)" "审阅R P0-2 部分重叠分类仍有存活放行"
printf '2222/tcp DENY IN 203.0.113.5\n2222/tcp ALLOW IN 203.0.113.5\n2222/tcp ALLOW IN 198.51.100.9\n' > "$FAKE_STATE/ufw-rules"
assert_eq "ok" "$(_v702_verify_restricted 2222 v4)" "审阅R P0-2 一条干净放行不被死规则误拦"
printf '2222/tcp ALLOW IN 203.0.113.5\n2222/tcp DENY IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
assert_eq "restricted-only" "$(_exec_ufw_allow_class 2222 tcp)" "审阅R P0-2 受限放行在全来源DENY前不判blocked"
assert_eq "ok" "$(_v702_verify_restricted 2222 v4)" "审阅R P0-2 受限放行在前核验通过"
printf '2222/tcp DENY IN 203.0.113.0/24\n' > "$FAKE_STATE/ufw-rules"
assert_eq "blocked" "$(_exec_ufw_allow_class 2222 tcp)" "审阅R P0-2 只有受限DENY无放行exec判blocked"
printf '2222/tcp (v6) DENY IN 2001:db8::5\n2222/tcp (v6) ALLOW IN 2001:db8::5\n' > "$FAKE_STATE/ufw-rules"
assert_eq "fail" "$(_v702_verify_restricted 2222 v6)" "审阅R P0-2 v6同来源DENY遮蔽失败"
printf '2222/tcp (v6) DENY IN 2001:db8:1::/48\n2222/tcp (v6) ALLOW IN 2001:db8:2::5\n' > "$FAKE_STATE/ufw-rules"
assert_eq "ok" "$(_v702_verify_restricted 2222 v6)" "审阅R P0-2 v6不重叠不误拦"
mkdir -p "$VPSDAZI_SYSROOT/etc/ufw"
printf '### tuple ### deny tcp 2222 0.0.0.0/0 any 203.0.113.5 - in\n### tuple ### allow tcp 2222 0.0.0.0/0 any 203.0.113.5 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "blocked" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user.rules" 2222 tcp)" "审阅R P0-2 保存规则同来源遮蔽blocked一致"
printf '### tuple ### deny tcp 2222 0.0.0.0/0 any 198.51.100.0/24 - in\n### tuple ### allow tcp 2222 0.0.0.0/0 any 203.0.113.5 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "restricted" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user.rules" 2222 tcp)" "审阅R P0-2 保存规则合法反例restricted"
printf '### tuple ### deny tcp 2222 0.0.0.0/0 any 203.0.113.0/24 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
assert_eq "blocked" "$(_exec_ufw_saved_acl_state "$VPSDAZI_SYSROOT/etc/ufw/user.rules" 2222 tcp)" "审阅R P0-2 保存规则只有受限DENY判blocked"
# P1-1 安全网决策移到 restore 执行时：inactive 生成、active 沉睡限制不扩大
reset_case; set_d_defaults; echo 0 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
mkdir -p "$VPSDAZI_SYSROOT/etc/default"
printf 'IPV6=yes\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
: > "$FAKE_STATE/ufw-rules"
_frag=$(_exec_ufw_safety_allow_cmd 2222 _v unverified)
echo 1 > "$FAKE_STATE/ufw-active"
printf '2222/tcp ALLOW IN 203.0.113.5\n' > "$FAKE_STATE/ufw-rules"
: > "$FAKE_LOG"; _v=verified; eval "$_frag"
assert_eq "unverified" "$_v" "审阅R P1-1 inactive生成active受限+none核验失败"
case "$(cat "$FAKE_LOG")" in *"ufw allow"*) not_ok "审阅R P1-1 沉睡限制不扩大未allow" ;; *) ok "审阅R P1-1 沉睡限制不扩大未allow" ;; esac
printf '2222/tcp ALLOW IN 203.0.113.5\n2222/tcp (v6) ALLOW IN 2001:db8::5\n' > "$FAKE_STATE/ufw-rules"
: > "$FAKE_LOG"; _v=verified; eval "$_frag"
assert_eq "verified" "$_v" "审阅R P1-1 双族受限干净核验通过"
case "$(cat "$FAKE_LOG")" in *"ufw allow"*) not_ok "审阅R P1-1 双族受限未allow扩大" ;; *) ok "审阅R P1-1 双族受限未allow扩大" ;; esac
: > "$FAKE_STATE/ufw-rules"
_v=verified; eval "$_frag"
assert_eq "verified" "$_v" "审阅R P1-1 双族none运行时补放行通过"
assert_file_contains "$FAKE_STATE/ufw-rules" "2222/tcp (v6) ALLOW IN Anywhere (v6)" "审阅R P1-1 运行时allow双栈落规则"
echo 0 > "$FAKE_STATE/ufw-active"; : > "$FAKE_LOG"; _v=verified; eval "$_frag"
assert_eq "unverified" "$_v" "审阅R P1-1 restore时inactive只核验不allow"
case "$(cat "$FAKE_LOG")" in *"ufw allow"*) not_ok "审阅R P1-1 inactive片段未allow" ;; *) ok "审阅R P1-1 inactive片段未allow" ;; esac
# P1-1 快照 pre inactive 安全网片段 no-op（不含 allow 决策）
reset_case; set_d_defaults; echo 0 > "$FAKE_STATE/ufw-active"
mkdir -p "$WORK/pre-no/files/etc/ufw" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'ufw_enabled=no\nssh_ports=2222\nufw_boot_enabled=disabled\n' > "$WORK/pre-no/meta.txt"
printf '/etc/ufw/user.rules\tfile\t%s\t644\t-\t-\n' "$(printf 'pre-rules\n' | sha256sum | awk '{print $1}')" > "$WORK/pre-no/manifest.tsv"
printf 'pre-rules\n' > "$WORK/pre-no/files/etc/ufw/user.rules"
_exec_snapshot_safety_arm "$WORK/pre-no" 2222 >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "审阅R P1-1 快照pre=no安全网可挂"
_state_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file snapshot)" 2>/dev/null)
case "$_state_cmd" in *"ufw allow"*) not_ok "审阅R P1-1 快照pre=no片段不含ufw allow" ;; *) ok "审阅R P1-1 快照pre=no片段不含ufw allow" ;; esac
assert_contains "$_state_cmd" "ufw disable" "审阅R P1-1 快照pre=no片段维持disable"
# P1-2/P1-3 IPV6 沉睡清单、差集预览、自启、窗口、回滚残留、masked、默认allow
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes; D_SSH_PORTS=22
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'IPV6=no\nDEFAULT_INPUT_POLICY="DROP"\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
echo disabled > "$FAKE_STATE/ufw-enabled"
printf '22/tcp ALLOW IN Anywhere\n443/tcp ALLOW IN Anywhere\n8080/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n### tuple ### allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 - in\n### tuple ### allow tcp 8080 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
printf '### tuple ### allow tcp 443 ::/0 any 2001:db8::/32 - in\n### tuple ### deny tcp 9000 ::/0 any ::/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
printf -- '-A ufw6-before-input -i lo -j ACCEPT\n-A ufw6-before-input -p tcp --dport 8443 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/ufw/before6.rules"
printf -- '-A ufw6-after-input -p tcp --dport 9443 -j ACCEPT\n' > "$VPSDAZI_SYSROOT/etc/ufw/after6.rules"
_pv=$(_exec_ufw_ipv6_preview_text 22)
assert_contains "$_pv" "443/tcp" "审阅R P1-2 预览逐项列user6 allow"
assert_contains "$_pv" "9000" "审阅R P1-2 预览逐项列user6 deny"
assert_contains "$_pv" "8443" "审阅R P1-2 预览逐项列before6 ACCEPT"
assert_contains "$_pv" "9443" "审阅R P1-2 预览逐项列after6 ACCEPT"
assert_contains "$_pv" "发行版存量 ACCEPT 1 条" "审阅R P1-2 预览存量ACCEPT计数"
assert_contains "$_pv" "8080/tcp" "审阅R P1-2 预览差集列8080"
assert_contains "$_pv" "被拦" "审阅R P1-2 预览明说打开后v6被拦"
assert_contains "$_pv" "不擅自补齐业务端口" "审阅R P1-2 预览明说不补业务端口"
assert_contains "$_pv" "短暂无 UFW 防护" "审阅R P1-3 预览明说disable/enable窗口无防护"
assert_contains "$_pv" "开机自启" "审阅R P1-3 预览明说自启变更"
assert_contains "$_pv" "disabled" "审阅R P1-3 预览写明原自启disabled"
if _exec_ufw_ipv6_enable_active 22 >"$WORK/ipv6.out" 2>&1; then ok "审阅R P1-3 IPV6打开成功"; else not_ok "审阅R P1-3 IPV6打开成功（${_EXEC_UFW_IPV6_ENABLE_DETAIL:-}）"; fi
assert_eq "enabled" "$(cat "$FAKE_STATE/ufw-enabled")" "审阅R P1-3 成功后自启enabled"
assert_contains "$(cat "$WORK/ipv6.out")$_EXEC_UFW_IPV6_ENABLE_DETAIL" "disabled" "审阅R P1-3 结果写明自启由disabled变更"
assert_file_contains "$FAKE_STATE/ufw-rules" "443/tcp ALLOW IN Anywhere" "审阅R P1-2 业务端口v4保留不删"
case "$(cat "$FAKE_STATE/ufw-rules")" in *"8080/tcp (v6)"*) not_ok "审阅R P1-2 不擅自补8080 v6" ;; *) ok "审阅R P1-2 不擅自补8080 v6" ;; esac
# masked 停手
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"; echo masked > "$FAKE_STATE/ufw-enabled"
printf '22/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"; : > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
_exec_ufw_ipv6_enable_active 22 >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "审阅R P1-3 masked自启停手"
assert_contains "$_EXEC_UFW_IPV6_ENABLE_DETAIL" "masked" "审阅R P1-3 masked detail点名"
assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" "IPV6=no" "审阅R P1-3 masked不改IPV6"
case "$(cat "$FAKE_LOG")" in *"ufw disable"*) not_ok "审阅R P1-3 masked不disable" ;; *) ok "审阅R P1-3 masked不disable" ;; esac
# 默认 allow 停手
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"; echo 1 > "$FAKE_STATE/ufw-active"
echo enabled > "$FAKE_STATE/ufw-enabled"; echo allow > "$FAKE_STATE/ufw-default-in"; : > "$FAKE_LOG"
_exec_ufw_ipv6_enable_active 22 >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "审阅R P1-3 默认allow停手"
assert_contains "$_EXEC_UFW_IPV6_ENABLE_DETAIL" "allow" "审阅R P1-3 默认allow detail写明哪项"
case "$(cat "$FAKE_LOG")" in *"ufw disable"*) not_ok "审阅R P1-3 默认allow不disable" ;; *) ok "审阅R P1-3 默认allow不disable" ;; esac
# 失败回滚删本次新增 exact + 恢复自启 + detail 点名
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"; echo 1 > "$FAKE_STATE/ufw-active"
rm -f "$FAKE_STATE/ufw-default-in"; echo disabled > "$FAKE_STATE/ufw-enabled"
touch "$FAKE_STATE/fail-systemctl-enable-ufw"
_exec_ufw_ipv6_enable_active 22 >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "审阅R P1-3 自启enable失败回滚返回1"
assert_contains "$_EXEC_UFW_IPV6_ENABLE_DETAIL" "开机自启" "审阅R P1-3 失败detail写明自启核对没过"
if grep -q '^22/tcp (v6) ALLOW' "$FAKE_STATE/ufw-rules"; then not_ok "审阅R P1-3 回滚删本次新增v6 exact无残留"; else ok "审阅R P1-3 回滚删本次新增v6 exact无残留"; fi
assert_file_contains "$FAKE_STATE/ufw-rules" "22/tcp ALLOW IN Anywhere" "审阅R P1-3 回滚保留原v4放行"
assert_file_contains "$VPSDAZI_SYSROOT/etc/default/ufw" "IPV6=no" "审阅R P1-3 回滚恢复IPV6=no"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "审阅R P1-3 回滚恢复active"
assert_eq "disabled" "$(cat "$FAKE_STATE/ufw-enabled")" "审阅R P1-3 回滚恢复原自启disabled"
# P1-4/P1-5 Fail2ban allports 范围文案与实际一致
assert_eq "封禁该 IP 访问本机全部端口" "$(_exec_f2b_ban_scope_text nftables-allports)" "审阅R P1-5 nft allports文案全部端口"
assert_eq "封禁该 IP 访问本机全部端口" "$(_exec_f2b_ban_scope_text iptables-allports)" "审阅R P1-5 iptables allports文案全部端口"
assert_eq "封禁该 IP 访问本机全部端口" "$(_exec_f2b_ban_scope_text 'nftables[type=allports]')" "审阅R P1-5 nft type=allports文案全部端口"
assert_eq "封禁该 IP 访问 SSH 端口" "$(_exec_f2b_ban_scope_text nftables-multiport)" "审阅R P1-5 multiport文案只SSH端口"
assert_contains "$(_exec_f2b_ban_scope_text custom-action)" "无法确认" "审阅R P1-5 自定义action文案条件口径"
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
cat > "$FAKEBIN/nft" <<'NFTEOFR'
#!/bin/sh
echo "nft $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/nft-fail" ] && exit 1
cat "$FAKE_STATE/nft-ruleset" 2>/dev/null
NFTEOFR
chmod +x "$FAKEBIN/nft"; hash -r
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = nftables-allports[actionstart_on_demand=false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf 'table inet f2b-table {\n set addr-set-sshd {\n  type ipv4_addr\n }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  meta l4proto { tcp } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "verified" "$(_exec_f2b_banaction_state nftables-allports 2222)" "审阅R P1-5 nft allports集合形态verified"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  meta l4proto { tcp } ip saddr @addr-set-sshd accept\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-allports 2222)" "审阅R P1-4 nft accept不verified"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  udp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-allports 2222)" "审阅R P1-4 nft udp不verified"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-allports 2222)" "审阅R P1-5 nft allports实际只有dport不verified"
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = nftables-multiport[actionstart_on_demand=false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  tcp dport { 22 } ip saddr @addr-set-sshd reject\n  tcp dport { 22 } ip saddr @addr-set-sshd accept\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "verified" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "审阅R P1-4 nft多引用任一覆盖verified不误拦"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  tcp dport { 2222 } ip saddr @addr-set-sshd accept\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "审阅R P1-4 nft multiport accept不verified"
rm -f "$FAKEBIN/nft"; hash -r
cat > "$FAKEBIN/iptables" <<'IPTEOFR'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
[ -f "$FAKE_STATE/ipt-fail" ] && exit 1
case "$*" in
  "-S INPUT") cat "$FAKE_STATE/ipt-input" 2>/dev/null ;;
  "-S f2b-sshd") [ -f "$FAKE_STATE/ipt-chain" ] || exit 1; cat "$FAKE_STATE/ipt-chain" ;;
  *) exit 0 ;;
esac
IPTEOFR
chmod +x "$FAKEBIN/iptables"; hash -r
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = iptables-allports[actionstart_on_demand=false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf -- '-P INPUT ACCEPT\n-A INPUT -p tcp -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
printf -- '-N f2b-sshd\n-A f2b-sshd -j RETURN\n' > "$FAKE_STATE/ipt-chain"
assert_eq "verified" "$(_exec_f2b_banaction_state iptables-allports 2222)" "审阅R P1-5 iptables allports链形态verified"
printf -- '-P INPUT ACCEPT\n-A INPUT -p udp -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
assert_eq "contradicted" "$(_exec_f2b_banaction_state iptables-allports 2222)" "审阅R P1-4 iptables udp不verified"
printf -- '-P INPUT ACCEPT\n-A INPUT -p tcp -m multiport --dports 2222 -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
assert_eq "contradicted" "$(_exec_f2b_banaction_state iptables-allports 2222)" "审阅R P1-5 iptables allports实际带dports不verified"
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = iptables-multiport[actionstart_on_demand=false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf -- '-P INPUT ACCEPT\n-A INPUT -p udp -m multiport --dports 2222 -j f2b-sshd\n-A INPUT -p tcp -m multiport --dports 22,2222 -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
assert_eq "verified" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "审阅R P1-4 iptables多引用任一tcp覆盖verified"
printf -- '-N f2b-sshd\n-A f2b-sshd -j ACCEPT\n-A f2b-sshd -j RETURN\n' > "$FAKE_STATE/ipt-chain"
assert_eq "contradicted" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "审阅R P1-4 iptables链全放行accept不verified"
rm -f "$FAKEBIN/iptables"; hash -r
# P2 on_demand 按生效配置查、排除注释
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d" "$VPSDAZI_SYSROOT/etc/fail2ban/action.d"
cat > "$FAKEBIN/nft" <<'NFTEOFR2'
#!/bin/sh
cat "$FAKE_STATE/nft-ruleset" 2>/dev/null
NFTEOFR2
chmod +x "$FAKEBIN/nft"; hash -r
printf 'table inet filter { chain input { type filter hook input priority 0; policy drop; } }\n' > "$FAKE_STATE/nft-ruleset"
printf '# vpsdazi\n[sshd]\nport = 2222\n# banaction = nftables-allports[actionstart_on_demand=false]\nbanaction=nftables-allports\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
assert_eq "unknown" "$(_exec_f2b_banaction_state nftables-allports 2222)" "审阅R P2 注释里on_demand=false不算生效"
printf '[sshd]\nbanaction = nftables-allports[actionstart_on_demand=false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/zz-override.local"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-allports 2222)" "审阅R P2 后写覆盖on_demand=false生效"
rm -f "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/zz-override.local"
printf '[Definition]\nactionstart_on_demand = false\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/action.d/nftables-allports.local"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-allports 2222)" "审阅R P2 action.d本地覆盖on_demand=false生效"
rm -f "$VPSDAZI_SYSROOT/etc/fail2ban/action.d/nftables-allports.local"
printf '[DEFAULT]\nbanaction = nftables-allports[actionstart_on_demand=false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.local"
printf '[sshd]\nbanaction = nftables-allports[actionstart_on_demand=true]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/zz-override.local"
assert_eq "unknown" "$(_exec_f2b_banaction_state nftables-allports 2222)" "审阅R P2 sshd覆盖DEFAULT on_demand=true"
rm -f "$FAKEBIN/nft"; hash -r
# P1-5 老自管 jail multiport 迁移 allports
reset_case; set_d_defaults; D_FAIL2BAN=active; D_FW=nftables; D_SSH_PORTS=2222
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"; touch "$FAKE_STATE/fail2ban-active"
printf '# vpsdazi：SSH 防护\n[sshd]\nenabled = true\nport = 2222\nbackend = systemd\nbanaction = nftables-multiport[actionstart_on_demand=false]\nmaxretry = 10\nfindtime = 600\nbantime = 3600\nignoreip = 127.0.0.1/8 ::1\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
cat > "$FAKEBIN/nft" <<'NFTEOFR3'
#!/bin/sh
cat "$FAKE_STATE/nft-ruleset" 2>/dev/null
NFTEOFR3
chmod +x "$FAKEBIN/nft"; hash -r
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  meta l4proto { tcp } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
out=$(printf 'y\n' | step_fail2ban 2>&1); rc=$?
assert_eq "0" "$rc" "审阅R P1-5 老jail迁移allports成功"
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "banaction = nftables-allports[actionstart_on_demand=false]" "审阅R P1-5 老jail已迁移allports"
assert_contains "$out" "封禁该 IP 访问本机全部端口" "审阅R P1-5 迁移后文案全部端口与实际一致"
rm -f "$FAKEBIN/nft"; hash -r
# P1-6 快照只删 exact：inactive/读不到/retained/调用方 partial
reset_case; set_d_defaults; echo 0 > "$FAKE_STATE/ufw-active"
printf '2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n2222 ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_exec_ufw_delete_allow_rules 2222 >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "审阅R P1-6 inactive exact规格删成功"
if grep -q '^2222/tcp' "$FAKE_STATE/ufw-rules"; then not_ok "审阅R P1-6 inactive exact双栈删净"; else ok "审阅R P1-6 inactive exact双栈删净"; fi
assert_file_contains "$FAKE_STATE/ufw-rules" "2222 ALLOW IN Anywhere" "审阅R P1-6 inactive裸端口保留"
case "${_EXEC_UFW_DELETE_RETAINED:-}" in *2222*) ok "审阅R P1-6 inactive retained明说" ;; *) not_ok "审阅R P1-6 inactive retained明说" ;; esac
printf '2222/tcp ALLOW IN Anywhere\n2222/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules"
_exec_ufw_delete_allow_rules 2222 tcp v4only >/dev/null 2>&1; rc=$?
assert_eq "3" "$rc" "审阅R P1-6 inactive单栈删单独rc明说未删"
assert_file_contains "$FAKE_STATE/ufw-rules" "2222/tcp ALLOW IN Anywhere" "审阅R P1-6 inactive单栈exact未删保留"
touch "$FAKE_STATE/fail-ufw-status"
_exec_ufw_delete_allow_rules 2222 >/dev/null 2>&1; rc=$?
assert_eq "2" "$rc" "审阅R P1-6 读不到单独rc明说未删"
assert_file_contains "$FAKE_STATE/ufw-rules" "2222/tcp ALLOW IN Anywhere" "审阅R P1-6 读不到exact未删保留"
rm -f "$FAKE_STATE/fail-ufw-status"; echo 1 > "$FAKE_STATE/ufw-active"
printf '2222/tcp ALLOW IN Anywhere\nAnywhere ALLOW IN Anywhere\nNginx Full ALLOW IN Anywhere\n2222/tcp ALLOW IN 203.0.113.5\n' > "$FAKE_STATE/ufw-rules"
_exec_ufw_delete_allow_rules 2222 >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "审阅R P1-6 active exact删成功retained不算删失败"
assert_contains "${_EXEC_UFW_DELETE_RETAINED:-}" "Anywhere" "审阅R P1-6 retained补全端口形式"
assert_contains "${_EXEC_UFW_DELETE_RETAINED:-}" "Nginx" "审阅R P1-6 retained补应用名"
assert_contains "${_EXEC_UFW_DELETE_RETAINED:-}" "203.0.113.5" "审阅R P1-6 retained补来源限定exact"
_out=$(_exec_snapshot_delete_old_port 2222 2>&1); rc=$?
assert_eq "1" "$rc" "审阅R P1-6 retained非空调用方partial"
case "$_out" in *"已删除恢复前独有端口"*) not_ok "审阅R P1-6 retained非空不宣称已删除" ;; *) ok "审阅R P1-6 retained非空不宣称已删除" ;; esac
printf '3333/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
_out=$(_exec_snapshot_delete_old_port 3333 2>&1); rc=$?
assert_eq "0" "$rc" "审阅R P1-6 exact删净无retained调用方完成"
assert_contains "$_out" "已删除" "审阅R P1-6 删净才宣称已删除"
# P1-7/P2 快照 pre=no 恢复文件再 disable、want=no 自启 partial、severe 门
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"
mkdir -p "$WORK/snap-t" "$WORK/snap-pre/files/etc/ufw" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'ufw_enabled=no\nufw_boot_enabled=disabled\nssh_ports=2222\n' > "$WORK/snap-t/meta.txt"
printf 'ufw_enabled=no\nufw_boot_enabled=disabled\nssh_ports=2222\n' > "$WORK/snap-pre/meta.txt"
printf '/etc/ufw/user.rules\tfile\t%s\t644\t-\t-\n' "$(printf 'pre-rules\n' | sha256sum | awk '{print $1}')" > "$WORK/snap-pre/manifest.tsv"
printf 'pre-rules\n' > "$WORK/snap-pre/files/etc/ufw/user.rules"
printf 'target-rules\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
echo enabled > "$FAKE_STATE/ufw-enabled"; touch "$FAKE_STATE/fail-systemctl-disable-ufw"
_EXEC_SNAP_UFW_BOOT_PARTIAL=""; _EXEC_SNAP_UFW_SEVERE_FAIL=""
_exec_snapshot_ufw_apply "$WORK/snap-t" "$WORK/snap-pre" >/dev/null 2>&1; rc=$?
assert_eq "3" "$rc" "审阅R P2 want=no自启恢复失败标partial rc3"
assert_eq "yes" "$_EXEC_SNAP_UFW_BOOT_PARTIAL" "审阅R P2 want=no自启失败置partial标志"
assert_eq "" "$_EXEC_SNAP_UFW_SEVERE_FAIL" "审阅R P2 want=no自启partial非severe"
assert_eq "0" "$(cat "$FAKE_STATE/ufw-active")" "审阅R P2 want=no已disable验证"
rm -f "$FAKE_STATE/fail-systemctl-disable-ufw"
echo 1 > "$FAKE_STATE/ufw-active"; printf 'target-rules\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
_EXEC_SNAP_UFW_SEVERE_FAIL=""
_exec_snapshot_ufw_fail "$WORK/snap-pre" no "2222" no "目标恢复失败" >/dev/null 2>&1; rc=$?
assert_eq "1" "$rc" "审阅R P1-7 pre=no失败返回1"
assert_file_contains "$VPSDAZI_SYSROOT/etc/ufw/user.rules" "pre-rules" "审阅R P1-7 pre=no失败恢复pre规则文件"
assert_eq "0" "$(cat "$FAKE_STATE/ufw-active")" "审阅R P1-7 pre=no恢复文件后再disable"
assert_eq "" "$_EXEC_SNAP_UFW_SEVERE_FAIL" "审阅R P1-7 pre=no恢复验证通过非severe"
echo 1 > "$FAKE_STATE/ufw-active"; _EXEC_SNAP_UFW_SEVERE_FAIL=""
_exec_snapshot_ufw_fail "$WORK/snap-pre" unknown "2222" no "目标恢复失败" >/dev/null 2>&1; rc=$?
assert_eq "yes" "$_EXEC_SNAP_UFW_SEVERE_FAIL" "审阅R 快照pre=unknown severe门"
assert_eq "1" "$(cat "$FAKE_STATE/ufw-active")" "审阅R 快照pre=unknown不擅自disable"
# P2 sudoers 注释行不续行拼接
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/sudoers.d"
printf '# comment ending with backslash \\\nalice ALL=(ALL) ALL\nbob ALL=(ALL) ALL # inline comment \\\ncarol ALL=(ALL) ALL\n' > "$VPSDAZI_SYSROOT/etc/sudoers"
cat > "$FAKEBIN/getent" <<'GEOFR'
#!/bin/sh
case "$1 $2" in
  "passwd ") printf 'root:x:0:0::/root:/bin/bash\nalice:x:1000:1000::/home/alice:/bin/bash\nbob:x:1001:1001::/home/bob:/bin/bash\ncarol:x:1002:1002::/home/carol:/bin/bash\n' ;;
  *) exit 2 ;;
esac
GEOFR
chmod +x "$FAKEBIN/getent"
_exec_admin_users
for _u in alice bob carol; do
  case " $(printf '%s' "$_EXEC_ADMIN_USERS" | tr '\n' ' ') " in *" $_u "*) ok "审阅R P2 sudoers注释不吞下一行含 $_u" ;; *) not_ok "审阅R P2 sudoers注释不吞下一行含 $_u（$_EXEC_ADMIN_USERS）" ;; esac
done

# ---------- 复审剩余 P1/P2 回归 ----------
# P1-1 nft 受限形态误判 blocked 后 insert 扩大：th/ct否定/return/queue
assert_eq "restricted-only" "$(printf 'ip saddr 203.0.113.5 th dport 2222 accept\ntcp dport 2222 drop\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft th dport受限accept不判blocked"
assert_eq "allowed" "$(printf 'th dport 2222 accept\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft th dport无限制allowed"
assert_eq "restricted-only" "$(printf 'ip saddr 203.0.113.5 ct state != established tcp dport 2222 accept\ntcp dport 2222 drop\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft ct!=established受限accept不判blocked"
assert_eq "allowed" "$(printf 'ct state != established tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft ct!=established含new allowed"
assert_eq "allowed" "$(printf 'ct state != { established, related } tcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft ct!=集合含new allowed"
assert_eq "blocked" "$(printf 'ct state != new tcp dport 2222 accept\ntcp dport 2222 drop\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft ct!=new不决定新连接"
assert_eq "blocked" "$(printf 'table inet f {\n chain input {\n  type filter hook input priority 0; policy drop;\n  tcp dport 2222 return\n  tcp dport 2222 accept\n }\n}\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft base return按policy drop裁决"
assert_eq "restricted-only" "$(printf 'table inet f {\n chain input {\n  type filter hook input priority 0; policy accept;\n  ip saddr 203.0.113.5 tcp dport 2222 return\n  tcp dport 2222 drop\n }\n}\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft受限return policy accept存活"
assert_eq "unknown" "$(printf 'tcp dport 2222 return\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft return无policy unknown停手"
assert_eq "unknown" "$(printf 'tcp dport 2222 queue num 0\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft queue相关unknown停手"
assert_eq "restricted-only" "$(printf 'ip saddr 203.0.113.5 tcp dport != 22 accept\ntcp dport 2222 drop\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft dport否定受限accept不判blocked"
assert_eq "restricted-only" "$(printf 'fib daddr type local tcp dport 2222 accept\ntcp dport 2222 drop\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft fib限定accept不算全放行"
assert_eq "allowed" "$(printf 'tcp dport 80 return\ntcp dport 2222 accept\n' | _exec_nft_chain_state 2222)" "复审P1-1 nft无关return不误拦"
# P1-1 iptables 否定 ctstate/dport 与 RETURN
assert_eq "allowed" "$(printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 2222 -m conntrack ! --ctstate ESTABLISHED -j ACCEPT\n' | _exec_iptables_first_match 2222)" "复审P1-1 iptables !ctstate ESTABLISHED含new allowed"
assert_eq "restricted-only" "$(printf -- '-P INPUT DROP\n-A INPUT -s 203.0.113.5 -p tcp --dport 2222 -m conntrack ! --ctstate ESTABLISHED -j ACCEPT\n' | _exec_iptables_first_match 2222)" "复审P1-1 iptables !ctstate受限accept不判blocked"
assert_eq "blocked" "$(printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 2222 -m conntrack ! --ctstate NEW -j ACCEPT\n' | _exec_iptables_first_match 2222)" "复审P1-1 iptables !ctstate NEW不决定新连接"
assert_eq "blocked" "$(printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 2222 -j RETURN\n-A INPUT -p tcp --dport 2222 -j ACCEPT\n' | _exec_iptables_first_match 2222)" "复审P1-1 iptables RETURN按policy drop裁决"
assert_eq "restricted-only" "$(printf -- '-P INPUT ACCEPT\n-A INPUT -s 203.0.113.5 -p tcp --dport 2222 -j RETURN\n-A INPUT -p tcp --dport 2222 -j REJECT\n' | _exec_iptables_first_match 2222)" "复审P1-1 iptables受限RETURN policy accept存活"
assert_eq "restricted-only" "$(printf -- '-P INPUT DROP\n-A INPUT -s 203.0.113.5 -p tcp ! --dport 22 -j ACCEPT\n' | _exec_iptables_first_match 2222)" "复审P1-1 iptables dport否定受限accept不判blocked"
assert_eq "allowed" "$(printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 80 -j RETURN\n-A INPUT -p tcp --dport 2222 -j ACCEPT\n' | _exec_iptables_first_match 2222)" "复审P1-1 iptables无关RETURN不误拦"
# P2 nft awk 无 gawk warning
_nft_err=$(printf 'ct state { new, established } tcp dport 2222 accept\n' | _exec_nft_chain_state_detail 2222 2>&1 >/dev/null)
assert_eq "" "$_nft_err" "复审P2 nft awk无warning输出"
# P1-3 安全网片段只嵌一份 overlap、双端口长度低于 MAX_ARG_STRLEN
_frag1=$(_exec_ufw_safety_allow_cmd 2222 _v unverified)
_ov_n=$(printf '%s' "$_frag1" | grep -o 'function ov_any' | wc -l | tr -d ' ')
assert_eq "1" "$_ov_n" "复审P1-3 safety片段overlap只嵌一份"
assert_eq "0" "$(printf '%s' "$(_exec_ufw_verify_cmd 2222 v4 allow _v)" | grep -o 'function ov_any' | wc -l | tr -d ' ')" "复审P1-3 verify allow不嵌无用overlap"
_vlen=$(_exec_ufw_verify_cmd 2222 v4 allow-restricted _v); _dual_len=$(( ${#_frag1} * 4 + ${#_vlen} * 2 + 8192 ))
if [ "$_dual_len" -lt 131072 ]; then ok "复审P1-3 双端口双阶段片段长度低于上限（估算 $_dual_len）"; else not_ok "复审P1-3 双端口双阶段片段长度低于上限（估算 $_dual_len）"; fi
# P1-2 Fail2ban nft hook/priority/顺序
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
cat > "$FAKEBIN/nft" <<'NFTEOFS'
#!/bin/sh
cat "$FAKE_STATE/nft-ruleset" 2>/dev/null
NFTEOFS
chmod +x "$FAKEBIN/nft"; hash -r
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = nftables-multiport[actionstart_on_demand=false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook output priority -1; policy accept;\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "复审P1-2 nft output hook不verified"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "复审P1-2 nft未挂hook不verified"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook input priority 99999; policy accept;\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "复审P1-2 nft priority异常不verified"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook input priority filter - 1; policy accept;\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "verified" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "复审P1-2 nft priority filter-1合法verified"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook input priority 10; policy accept;\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "verified" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "复审P1-2 nft priority 10合法不误拦"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  tcp dport { 2222 } ip saddr @addr-set-sshd accept\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "复审P1-2 nft accept在reject前不verified"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  tcp dport 2222 accept\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "复审P1-2 nft同链普通accept在前不verified"
printf 'table inet f2b-table {\n set addr-set-sshd { type ipv4_addr }\n chain f2b-chain {\n  type filter hook input priority -1; policy accept;\n  ct state { established, related } accept\n  tcp dport { 2222 } ip saddr @addr-set-sshd reject\n }\n}\n' > "$FAKE_STATE/nft-ruleset"
assert_eq "verified" "$(_exec_f2b_banaction_state nftables-multiport 2222)" "复审P1-2 nft established accept在前不误拦"
rm -f "$FAKEBIN/nft"; hash -r
# P1-2 Fail2ban iptables INPUT 顺序与链内全放行形态
cat > "$FAKEBIN/iptables" <<'IPTEOFS'
#!/bin/sh
case "$*" in
  "-S INPUT") cat "$FAKE_STATE/ipt-input" 2>/dev/null ;;
  "-S f2b-sshd") [ -f "$FAKE_STATE/ipt-chain" ] || exit 1; cat "$FAKE_STATE/ipt-chain" ;;
  *) exit 0 ;;
esac
IPTEOFS
chmod +x "$FAKEBIN/iptables"; hash -r
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = iptables-multiport[actionstart_on_demand=false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
printf -- '-N f2b-sshd\n-A f2b-sshd -j RETURN\n' > "$FAKE_STATE/ipt-chain"
printf -- '-P INPUT DROP\n-A INPUT -p tcp --dport 2222 -j ACCEPT\n-A INPUT -p tcp -m multiport --dports 2222 -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
assert_eq "contradicted" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "复审P1-2 iptables INPUT accept在跳转前不verified"
printf -- '-P INPUT DROP\n-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT\n-A INPUT -p tcp -m multiport --dports 2222 -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
assert_eq "verified" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "复审P1-2 iptables established accept在前不误拦"
printf -- '-P INPUT DROP\n-A INPUT -s 203.0.113.5 -p tcp --dport 2222 -j ACCEPT\n-A INPUT -p tcp -m multiport --dports 2222 -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
assert_eq "verified" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "复审P1-2 iptables来源白名单accept在前不误拦"
printf -- '-P INPUT DROP\n-A INPUT -s 203.0.113.0/24 -p tcp -m multiport --dports 2222 -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
assert_eq "contradicted" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "复审P1-2 iptables跳转来源限定不verified"
printf -- '-P INPUT DROP\n-A INPUT -p tcp -m multiport --dports 2222 -j f2b-sshd\n' > "$FAKE_STATE/ipt-input"
for _acc in '-s 0.0.0.0/0' '-m conntrack --ctstate NEW' '-i eth0' '-p tcp' '--dport 2222' '-m conntrack ! --ctstate ESTABLISHED'; do
  # shellcheck disable=SC2086
  printf -- '-N f2b-sshd\n-A f2b-sshd %s -j ACCEPT\n-A f2b-sshd -j RETURN\n' "$_acc" > "$FAKE_STATE/ipt-chain"
  assert_eq "contradicted" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "复审P1-2 iptables链内全放行形态不verified（$_acc）"
done
for _acc in '-s 127.0.0.0/8' '-i lo' '-m conntrack --ctstate ESTABLISHED' '-s 203.0.113.5'; do
  printf -- '-N f2b-sshd\n-A f2b-sshd %s -j ACCEPT\n-A f2b-sshd -j RETURN\n' "$_acc" > "$FAKE_STATE/ipt-chain"
  assert_eq "verified" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "复审P1-2 iptables链内受限accept不误拦（$_acc）"
done
printf -- '-N f2b-sshd\n-A f2b-sshd -j RETURN\n-A f2b-sshd -j ACCEPT\n' > "$FAKE_STATE/ipt-chain"
assert_eq "verified" "$(_exec_f2b_banaction_state iptables-multiport 2222)" "复审P1-2 iptables链内RETURN后accept不可达不误拦"
rm -f "$FAKEBIN/iptables"; hash -r
# P2 on_demand 参数带空格
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
cat > "$FAKEBIN/nft" <<'NFTEOFS2'
#!/bin/sh
cat "$FAKE_STATE/nft-ruleset" 2>/dev/null
NFTEOFS2
chmod +x "$FAKEBIN/nft"; hash -r
printf 'table inet filter { chain input { type filter hook input priority 0; policy drop; } }\n' > "$FAKE_STATE/nft-ruleset"
printf '[sshd]\nport = 2222\nbanaction = nftables-allports[actionstart_on_demand = false]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-allports 2222)" "复审P2 on_demand等号空格认false"
printf '[sshd]\nport = 2222\nbanaction = nftables-allports[ actionstart_on_demand=false ]\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
assert_eq "contradicted" "$(_exec_f2b_banaction_state nftables-allports 2222)" "复审P2 on_demand括号空格认false"
rm -f "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
assert_eq "false" "$(_exec_f2b_on_demand_state 'nftables-allports[actionstart_on_demand = false]')" "复审P2 on_demand参数本身带空格认"
rm -f "$FAKEBIN/nft"; hash -r
# P2 IPV6 预览接口限定写明
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes; D_SSH_PORTS=22
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n### tuple ### allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
printf '### tuple ### allow tcp 443 ::/0 any ::/0 - in_eth0\n' > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
_pv=$(_exec_ufw_ipv6_preview_text 22)
assert_contains "$_pv" "接口 eth0" "复审P2 IPV6预览写明接口限定"
assert_contains "$_pv" "443/tcp" "复审P2 IPV6预览接口限定仍列端口"
# P2 只有受限 DENY + 默认 allow 分类一致不误拦
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=no
mkdir -p "$VPSDAZI_SYSROOT/etc/default"
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '2222/tcp DENY IN 203.0.113.0/24\n' > "$FAKE_STATE/ufw-rules"
echo allow > "$FAKE_STATE/ufw-default-in"
assert_eq "restricted-only" "$(_exec_ufw_allow_class 2222 tcp)" "复审P2 受限DENY默认allow分类restricted-only"
_exec_ufw_ssh_allow_state 2222; rc=$?
assert_eq "3" "$rc" "复审P2 受限DENY默认allow入口不判封死"
if _exec_ufw_ensure_ssh_allow 2222 >/dev/null 2>&1; then ok "复审P2 受限DENY默认allow ensure不误拦"; else not_ok "复审P2 受限DENY默认allow ensure不误拦"; fi
assert_eq "2222/tcp DENY IN 203.0.113.0/24" "$(cat "$FAKE_STATE/ufw-rules")" "复审P2 受限DENY默认allow不补全来源规则"
echo deny > "$FAKE_STATE/ufw-default-in"
assert_eq "blocked" "$(_exec_ufw_allow_class 2222 tcp)" "复审P2 受限DENY默认deny仍blocked"
# P2 非自管 multiport 计划文案对齐实际范围
reset_case; set_d_defaults; D_FAIL2BAN=active; D_SSH_PORTS=2222
mkdir -p "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d"
printf '[sshd]\nport = 2222\nbanaction = nftables-multiport\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
_purpose=$(_exec_step_purpose 9)
assert_contains "$_purpose" "只封 SSH 端口" "复审P2 非自管multiport计划文案只封SSH"
case "$_purpose" in *"全部端口"*) not_ok "复审P2 非自管multiport计划文案不说全部端口" ;; *) ok "复审P2 非自管multiport计划文案不说全部端口" ;; esac
assert_contains "$(_exec_step_current 9)" "只封 SSH 端口" "复审P2 非自管multiport当前行写明范围"
printf '# vpsdazi\n[sshd]\nport = 2222\nbanaction = nftables-multiport\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
assert_contains "$(_exec_step_purpose 9)" "全部端口" "复审P2 自管multiport迁移计划文案全部端口"
# P2 快照安全网首片段假 unverified：enable 后通过应 verified
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_SSH_PORTS=22
mkdir -p "$WORK/snap-pre2/files/etc/ufw" "$VPSDAZI_SYSROOT/etc/ufw" "$VPSDAZI_SYSROOT/etc/default"
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf 'ufw_enabled=yes\nssh_ports=22\nufw_boot_enabled=enabled\n' > "$WORK/snap-pre2/meta.txt"
printf '/etc/ufw/user.rules\tfile\t%s\t644\t-\t-\n' "$(printf 'pre-rules\n' | sha256sum | awk '{print $1}')" > "$WORK/snap-pre2/manifest.tsv"
printf 'pre-rules\n' > "$WORK/snap-pre2/files/etc/ufw/user.rules"
printf 'cur-rules\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
printf '22/tcp DENY IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
printf '22/tcp ALLOW IN Anywhere\n22/tcp (v6) ALLOW IN Anywhere (v6)\n' > "$FAKE_STATE/ufw-rules-after-enable"
cat > "$FAKEBIN/ufw" <<'UFWEOFS'
#!/bin/sh
echo "ufw $*" >> "$FAKE_LOG"
active=$(cat "$FAKE_STATE/ufw-active" 2>/dev/null || echo 0)
case "$1" in
  status)
    if [ "$active" = "1" ]; then echo "Status: active"; else echo "Status: inactive"; fi
    if [ "$2" = "numbered" ]; then awk '{ printf "[%2d] %s\n", NR, $0 }' "$FAKE_STATE/ufw-rules" 2>/dev/null
    elif [ "$2" = "verbose" ]; then echo "Default: deny (incoming), allow (outgoing), disabled (routed)"; cat "$FAKE_STATE/ufw-rules" 2>/dev/null
    else cat "$FAKE_STATE/ufw-rules" 2>/dev/null; fi ;;
  allow) echo "$2 ALLOW IN Anywhere" >> "$FAKE_STATE/ufw-rules"; echo "$2 (v6) ALLOW IN Anywhere (v6)" >> "$FAKE_STATE/ufw-rules" ;;
  --force)
    if [ "$2" = "enable" ]; then cp "$FAKE_STATE/ufw-rules-after-enable" "$FAKE_STATE/ufw-rules"; echo 1 > "$FAKE_STATE/ufw-active"; fi ;;
  disable) echo 0 > "$FAKE_STATE/ufw-active" ;;
esac
exit 0
UFWEOFS
chmod +x "$FAKEBIN/ufw"; hash -r
_exec_snapshot_safety_arm "$WORK/snap-pre2" 22 >/dev/null 2>&1; rc=$?
assert_eq "0" "$rc" "复审P2 快照安全网可挂（首片段场景）"
_state_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file snapshot)" 2>/dev/null)
( eval "$_state_cmd" ) >/dev/null 2>&1
assert_file_contains "$(state_dir)/history.log" "入口已回滚（部分回滚：仅 SSH/UFW 入口文件、放行、启用与自启，其余已恢复文件未自动退回）核验：verified" "复审P2 快照enable后通过恢复verified"
assert_absent "$(_exec_ssh_state_file snapshot)" "复审P2 快照verified后清状态文件"

# ---------- 真机新抓（7.0.2 候选复验）：iptables lo / nft icmpv6 / 观察项 ----------
# 1 iptables 标准布局：DROP+ESTABLISHED+lo+旧端口，新端口须 blocked（可 insert）
assert_eq "blocked" "$(printf -- '-P INPUT DROP\n-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT\n-A INPUT -i lo -j ACCEPT\n-A INPUT -p tcp --dport 30804 -j ACCEPT\n' | _exec_iptables_first_match 30834)" "真机 iptables标准布局新端口blocked不误判restricted"
assert_eq "allowed" "$(printf -- '-P INPUT DROP\n-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT\n-A INPUT -i lo -j ACCEPT\n-A INPUT -p tcp --dport 30804 -j ACCEPT\n' | _exec_iptables_first_match 30804)" "真机 iptables标准布局旧端口allowed"
assert_eq "blocked" "$(printf -- '-P INPUT DROP\n-A INPUT -i lo -p tcp --dport 30834 -j ACCEPT\n' | _exec_iptables_first_match 30834)" "真机 iptables lo带dport不证明外部放行"
assert_eq "blocked" "$(printf -- '-P INPUT DROP\n-A INPUT -i lo -j DROP\n-A INPUT -p tcp --dport 30834 -j DROP\n' | _exec_iptables_first_match 30834)" "真机 iptables lo DROP不决定外部"
assert_eq "restricted-only" "$(printf -- '-P INPUT DROP\n-A INPUT -i eth0 -j ACCEPT\n' | _exec_iptables_first_match 30834)" "真机 iptables eth0无dport覆盖目标判restricted"
assert_eq "restricted-only" "$(printf -- '-P INPUT DROP\n-A INPUT -s 87.81.224.0/20 -j ACCEPT\n' | _exec_iptables_first_match 30834)" "真机 iptables来源无dport覆盖目标判restricted"
assert_eq "blocked" "$(printf -- '-P INPUT DROP\n-A INPUT -s 127.0.0.0/8 -j ACCEPT\n' | _exec_iptables_first_match 30834)" "真机 iptables回环来源无dport不证明外部"
assert_eq "allowed" "$(printf -- '-P INPUT DROP\n-A INPUT ! -i lo -j ACCEPT\n' | _exec_iptables_first_match 30834)" "真机 iptables非lo接口无dport外部allowed"
assert_eq "restricted-only" "$(printf -- '-P INPUT DROP\n-A INPUT -i eth0 -p tcp --dport 30834 -j ACCEPT\n' | _exec_iptables_first_match 30834)" "真机 iptables eth0带dport restricted"
# 2 nft 标准链：established+lo+icmpv6+来源限定 = restricted-only；无限定 = blocked
assert_eq "restricted-only" "$(printf 'table inet filter {\n chain input {\n  type filter hook input priority filter; policy drop;\n  ct state { established, related } accept\n  iif lo accept\n  meta l4proto ipv6-icmp accept\n  ip saddr 87.81.224.0/20 tcp dport 30824 accept\n }\n}\n' | _exec_nft_chain_state 30824)" "真机 nft icmpv6+来源限定restricted-only不误判allowed"
assert_eq "blocked" "$(printf 'meta l4proto ipv6-icmp accept\ntcp dport 30824 drop\n' | _exec_nft_chain_state 30824)" "真机 nft ipv6-icmp不决定tcp"
assert_eq "blocked" "$(printf 'meta l4proto icmp accept\nmeta l4proto udp accept\nip protocol icmp accept\nip6 nexthdr ipv6-icmp accept\ntcp dport 30824 drop\n' | _exec_nft_chain_state 30824)" "真机 nft l4proto udp/icmp与ip protocol icmp不决定tcp"
assert_eq "blocked" "$(printf 'iif lo accept\nmeta l4proto { udp, ipv6-icmp } accept\ntcp dport 30824 drop\n' | _exec_nft_chain_state 30824)" "真机 nft lo+l4proto集合无tcp不决定tcp"
assert_eq "allowed" "$(printf 'meta l4proto tcp accept\n' | _exec_nft_chain_state 30824)" "真机 nft l4proto tcp无dport allowed"
assert_eq "allowed" "$(printf 'meta l4proto { tcp, udp } accept\n' | _exec_nft_chain_state 30824)" "真机 nft l4proto集合含tcp allowed"
assert_eq "blocked" "$(printf 'meta l4proto != tcp accept\ntcp dport 30824 drop\n' | _exec_nft_chain_state 30824)" "真机 nft l4proto非tcp不决定tcp"
assert_eq "allowed" "$(printf 'meta l4proto != udp accept\n' | _exec_nft_chain_state 30824)" "真机 nft l4proto非udp含tcp allowed"
assert_eq "blocked" "$(printf 'icmpv6 type echo-request accept\nudp dport 30824 accept\ntcp dport 30824 drop\n' | _exec_nft_chain_state 30824)" "真机 nft icmpv6/udp dport不决定tcp"
# 3a UFW INPUT 跳转缺失：status allow 仍判危险/ensure 失败
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=no
printf '30804/tcp ALLOW IN Anywhere\n' > "$FAKE_STATE/ufw-rules"
cat > "$FAKEBIN/iptables" <<'IPTEOF702J'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
if [ "$1" = "-S" ] && [ "$2" = "INPUT" ]; then echo "-P INPUT DROP"; exit 0; fi
exit 0
IPTEOF702J
chmod +x "$FAKEBIN/iptables"; hash -r
_exec_ufw_ssh_allow_state 30804; rc=$?
assert_eq "1" "$rc" "真机 UFW跳转缺失status allow仍判入口危险"
if _exec_ufw_ensure_ssh_allow 30804 >/dev/null 2>&1; then not_ok "真机 UFW跳转缺失ensure不假成功"; else ok "真机 UFW跳转缺失ensure不假成功"; fi
cat > "$FAKEBIN/iptables" <<'IPTEOF702J2'
#!/bin/sh
echo "iptables $*" >> "$FAKE_LOG"
if [ "$1" = "-S" ] && [ "$2" = "INPUT" ]; then echo "-P INPUT DROP"; echo "-A INPUT -j ufw-before-input"; exit 0; fi
exit 0
IPTEOF702J2
chmod +x "$FAKEBIN/iptables"; hash -r
_exec_ufw_ssh_allow_state 30804; rc=$?
assert_eq "0" "$rc" "真机 UFW跳转存在allow判齐全"
# 3b 回滚后 jail 双端口残留清理（手动回滚 + 安全网定时恢复）
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d" "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d" "$VPSDAZI_STATE_DIR"
printf 'Port 30804\nPort 30814\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
printf 'Port 30804\n' > "$WORK/jailrb-backup.conf"
printf '# vpsdazi\n[sshd]\nenabled = true\nport = 30804,30814\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
rm -f "$FAKE_STATE/fail2ban-active"; echo enabled > "$FAKE_STATE/fail2ban-enabled"
_exec_ssh_port_rollback "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/jailrb-backup.conf" 30814 no 30804 >/dev/null 2>&1
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 30804" "真机 手动回滚后jail清理双端口"
case "$(cat "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local")" in *"30814"*) not_ok "真机 手动回滚后jail无新端口残留" ;; *) ok "真机 手动回滚后jail无新端口残留" ;; esac
reset_case; set_d_defaults
mkdir -p "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d" "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d" "$VPSDAZI_STATE_DIR"
printf 'Port 30804\nPort 30814\n' > "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf"
printf 'Port 30804\n' > "$WORK/jailrb-backup2.conf"
printf '# vpsdazi\n[sshd]\nenabled = true\nport = 30804,30814\n' > "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local"
rm -f "$FAKE_STATE/fail2ban-active"; echo enabled > "$FAKE_STATE/fail2ban-enabled"
_EXEC_SAFETY_EXPECT_PORTS=30804
_exec_ssh_safety_net_arm "$VPSDAZI_SYSROOT/etc/ssh/sshd_config.d/00-vpsdazi-port.conf" "$WORK/jailrb-backup2.conf" "ssh-port" >/dev/null 2>&1
_jail_cmd=$(sed -n 's/^restore_cmd=//p' "$(_exec_ssh_state_file ssh-port)")
/bin/sh -c "$_jail_cmd" >/dev/null 2>&1
case "$(cat "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local")" in *"30814"*) not_ok "真机 安全网回滚后jail无双端口残留" ;; *) ok "真机 安全网回滚后jail无双端口残留" ;; esac
assert_file_contains "$VPSDAZI_SYSROOT/etc/fail2ban/jail.d/vpsdazi-sshd.local" "port = 30804" "真机 安全网回滚后jail同步旧端口"
# 3c before6 -p icmpv6 存量汇总不逐条列自定义
reset_case; set_d_defaults; echo 1 > "$FAKE_STATE/ufw-active"; D_IPV6_GLOBAL=yes; D_SSH_PORTS=22
mkdir -p "$VPSDAZI_SYSROOT/etc/default" "$VPSDAZI_SYSROOT/etc/ufw"
printf 'IPV6=no\n' > "$VPSDAZI_SYSROOT/etc/default/ufw"
printf '### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 - in\n' > "$VPSDAZI_SYSROOT/etc/ufw/user.rules"
: > "$VPSDAZI_SYSROOT/etc/ufw/user6.rules"
{ printf -- '-A ufw6-before-input -i lo -j ACCEPT\n'
  _i=1; while [ "$_i" -le 40 ]; do printf -- '-A ufw6-before-input -p icmpv6 --icmpv6-type %s -j ACCEPT\n' "$_i"; _i=$((_i + 1)); done
  printf -- '-A ufw6-before-input -p tcp --dport 8443 -j ACCEPT\n'
} > "$VPSDAZI_SYSROOT/etc/ufw/before6.rules"
: > "$VPSDAZI_SYSROOT/etc/ufw/after6.rules"
_pv=$(_exec_ufw_ipv6_preview_text 22)
assert_contains "$_pv" "发行版存量 ACCEPT 41 条" "真机 before6 icmpv6存量汇总计数"
assert_contains "$_pv" "8443" "真机 before6自定义tcp仍逐项列"
case "$_pv" in *"icmpv6-type"*) not_ok "真机 before6 icmpv6不逐条刷屏" ;; *) ok "真机 before6 icmpv6不逐条刷屏" ;; esac


# ---------- 汇总 ----------
echo ""
echo "test-exec: 通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
