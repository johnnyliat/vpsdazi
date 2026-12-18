# shellcheck shell=bash
# 中文界面：正式版。首页默认简洁，详细说明按 h 查看（ui_home_detail）。
# 术语首次出现用白话解释；拿不准的写「无法确认」，不猜。
# 本文件只负责展示：真正执行由 bin 调用 exec/toolbox，执行前另行确认。

CATALOG_FILE="${CATALOG_FILE:-${VPSDAZI_HOME:-.}/catalog/tools.tsv}"

# ---------- 统一视觉（克制配色，无颜色/窄终端自动降级）----------
# 只在交互终端且未设 NO_COLOR、TERM 非 dumb 时上色；信息靠文字本身，
# 颜色只做标题强调。分隔线宽度随终端收窄（40-64），窄终端不溢出。
ui_color_ok() {
  [ -t 1 ] && [ -z "${NO_COLOR+x}" ] && [ "${TERM:-}" != "dumb" ]
}
ui_width() {
  local w="${COLUMNS:-}" dims
  if [ -z "$w" ] && [ -t 1 ]; then
    dims=$(stty size 2>/dev/null </dev/tty) || dims=""
    w=${dims##* }
  fi
  case "$w" in ''|*[!0-9]*) w=80 ;; esac
  [ "$w" -gt 100 ] && w=100
  [ "$w" -lt 16 ] && w=16
  printf '%s\n' "$w"
}
# 按终端宽度折行：中文按双宽、ASCII 按单宽估算，续行带缩进。
# $1=文本 $2=缩进空格数（默认0）。宽度取 COLUMNS（40-80），无 COLUMNS 按 80。
_UI_LOCALE_OK=""
ui_locale_ok() {
  if [ -z "$_UI_LOCALE_OK" ]; then
    if locale -a 2>/dev/null | grep -qiE 'C\.UTF-?8|en_US\.UTF-?8'; then _UI_LOCALE_OK=yes; else _UI_LOCALE_OK=no; fi
  fi
  [ "$_UI_LOCALE_OK" = "yes" ]
}
_UI_RISK_SHOWN=""
ui_wrap_text() {
  local text="${1:-}" indent="${2:-0}"
  # 每工具重复的运行前风险提示去重：同一会话里同类提示只显示一次
  # （可用内存等数字变化不算新提示）；出现新的警告种类才再显示。
  case "$text" in
    运行前风险提示：*)
      local _risk_key="${text//[0-9]/}"
      [ "$_risk_key" = "$_UI_RISK_SHOWN" ] && return 0
      _UI_RISK_SHOWN="$_risk_key" ;;
  esac
  case "$indent" in ''|*[!0-9]*) indent=0 ;; esac
  # locale 无 C.UTF-8 时不劈中文：退回不折行整行输出，但与有 locale
  # 路径一致展开字面 \n（调用方用 \n 分段）和真换行，每段带缩进，
  # 不能把 \n 原样打到屏幕上。
  if ! ui_locale_ok; then
    local _pad="" _seg
    printf -v _pad '%*s' "$indent" ''
    text=${text//\\n/$'\n'}
    printf '%s\n' "$text" | while IFS= read -r _seg; do
      printf '%s%s\n' "$_pad" "$_seg"
    done
    return 0
  fi
  local LC_ALL=C.UTF-8
  local w line="" lw=0 i ch cw cp pad=""
  local break_at=-1 break_lw=0 break2_at=-1 break2_lw=0 j punct_at=-1 punct_lw=0
  w=$(ui_width)
  # 留 2 列边距：破折号/≥ 等符号各终端宽度判定不一，贴边必溢出
  [ "$w" -gt 20 ] && w=$((w - 2))
  [ "$indent" -ge "$w" ] && indent=0
  printf -v pad '%*s' "$indent" ''
  for ((i=0;i<${#text};i++)); do
    ch=${text:i:1}
    if [[ "$ch" == $'\n' ]] || { [ "$ch" = $'\\' ] && [ "${text:i+1:1}" = 'n' ]; }; then
      [ "$ch" = $'\\' ] && i=$((i+1))
      printf '%s%s\n' "$pad" "$line"; line=""; lw=0; break_at=-1; break2_at=-1; punct_at=-1; continue
    fi
    printf -v cp '%d' "'$ch"
    if ((cp<32 || cp==127)); then continue; fi
    if ((cp<128 || (cp>=9472 && cp<=9599))); then cw=1; else cw=2; fi
    case "$ch" in '）'|'」'|'】'|'，'|'。'|'；'|'、'|'：'|'！'|'？') : ;; *)
    if ((indent+lw+cw>w)) && [ -n "$line" ]; then
      # 语义换行：优先在最近的语义标点处断（距行尾 32 列内，
      # 一句话/半句话尽量整段在一行），其次空格，再其次汉字之间；
      # 闭合标点不孤行到下一行开头，英文单词内部不断。
      case "$ch" in '）'|'」'|'】'|'，'|'。'|'；'|'：'|'、'|'！'|'？') : ;; *)
        if ((punct_at>0 && lw-punct_lw<=32)); then break_at=$punct_at
        else
          # 防孤尾：当前字后几字内就到标点（如「登录，」只剩
          # 「录，」），宁可提前在上一个断点折行整段带走，
          # 不把一两个字孤零零甩到下一行。
          local _tail=0 _k _c2
          for ((_k=i;_k<${#text} && _tail<=8;_k++)); do
            _c2=${text:_k:1}
            case "$_c2" in '，'|'。'|'；'|'：'|'、'|'！'|'？'|'）')
              if ((break2_at>0 && lw-break2_lw<=20)); then break_at=$break2_at; fi
              break ;;
            esac
            printf -v cp '%d' "'$_c2"
            if ((cp<128)); then _tail=$((_tail+1)); else _tail=$((_tail+2)); fi
          done
        fi ;;
      esac
      if ((break_at>0)); then
        # 在最近的断点（空格或中文后）折行，不切断英文单词
        printf '%s%s\n' "$pad" "${line:0:break_at}"
        line="${line:break_at}"; line="${line# }"
        lw=0
        for ((j=0;j<${#line};j++)); do
          printf -v cp '%d' "'${line:j:1}"
          if ((cp<128 || (cp>=9472 && cp<=9599))); then lw=$((lw+1)); else lw=$((lw+2)); fi
        done
        break_at=-1; break2_at=-1; punct_at=-1
        if ((indent+lw+cw>w)); then printf '%s%s\n' "$pad" "$line"; line=""; lw=0; fi
      else
        printf '%s%s\n' "$pad" "$line"; line=""; lw=0
      fi
      # 折行后余行非空时空格是词间分隔，不能吞（UFW 等被拼成 UFW等）
      if [ "$ch" = ' ' ] && [ -z "$line" ]; then continue; fi
    fi ;;
    esac
    line+=$ch; lw=$((lw+cw))
    # 断点：空格之后、中文字符之后（开括号后不断，避免「（」孤行尾）；
    # 长路径/URL 在 / - _ . 后可断，不整串溢出。英文单词内部不断。
    case "$ch" in '（'|'「'|'【') : ;;
      ' '|'/'|'-'|'_'|'.')
        break2_at=$break_at; break2_lw=$break_lw; break_at=${#line}; break_lw=$lw ;;
      *) if ((cw==2)); then
           break2_at=$break_at; break2_lw=$break_lw; break_at=${#line}; break_lw=$lw
         fi ;;
    esac
    case "$ch" in '，'|'。'|'；'|'、'|'：'|'）'|'！'|'？'|'…') punct_at=${#line}; punct_lw=$lw ;; esac
    : "$break_lw"
  done
  printf '%s%s\n' "$pad" "$line"
}
ui_text_width() {
  local LC_ALL=C.UTF-8
  local value="$1" i cp total=0 ch
  for ((i=0;i<${#value};i++)); do
    ch=${value:i:1}; printf -v cp '%d' "'$ch"
    if ((cp<32 || cp==127)); then continue; fi
    if ((cp<128 || (cp>=9472 && cp<=9599))); then total=$((total+1)); else total=$((total+2)); fi
  done
  printf '%s\n' "$total"
}
ui_rule() { # [宽度] [缩进]；默认全宽，首页与 Logo/副标题等宽对齐时传 69 2
  local w line pad=""
  w="${1:-$(ui_width)}"
  [ -n "${2:-}" ] && printf -v pad '%*s' "$2" ''
  printf -v line '%*s' "$w" ''
  line=${line// /─}
  printf '%s' "$pad"; _ui_paint_span rule "$line"; printf '\n'
}
ui_title() {
  echo ""
  ui_rule
  ui_paint 1\;36 "$1" 2
  ui_rule
  echo ""
}
# 工具箱标题压成 2 行：标题 + 分隔线，不留上下空行，常用项一屏看全。
ui_title_compact() {
  ui_paint 1\;36 "$1" 2
  ui_rule
}
ui_section() { # 小节标题
  ui_paint '1;36' "$1" 2
}
ui_clear() { # 仅交互终端清屏；非交互/哑终端不清，失败不报错
  if [ -t 1 ] && [ "${TERM:-}" != "dumb" ]; then clear 2>/dev/null || true; fi
}
# VPSDAZI 斜体线条字 Logo（原创字形）：七字母等高 5 行、每字母 8 列，
# 逐行左移形成斜体感；渐变柔和蓝->紫->粉->橙->黄（3.0.4 体系精修：
# 各段饱和/明度统一、暖色明度略降抵感知亮度），按字母分 7 段。
# 完整版宽约 60 列，>=60 列终端显示；更窄降级纯文本，不溢出。
ui_logo_paint() { # $1=文本 $2=段号0-6
  if ! ui_color_ok; then printf '%s' "$1"; return 0; fi
  case "${COLORTERM:-}" in
    truecolor|24bit)
      case "$2" in
        0) printf '\033[1;38;2;64;156;255m%s\033[0m' "$1" ;;
        1) printf '\033[1;38;2;110;110;255m%s\033[0m' "$1" ;;
        2) printf '\033[1;38;2;180;90;255m%s\033[0m' "$1" ;;
        3) printf '\033[1;38;2;255;80;180m%s\033[0m' "$1" ;;
        4) printf '\033[1;38;2;255;130;50m%s\033[0m' "$1" ;;
        5) printf '\033[1;38;2;255;180;30m%s\033[0m' "$1" ;;
        *) printf '\033[1;38;2;255;220;40m%s\033[0m' "$1" ;;
      esac ;;
    *)
      case "${TERM:-}" in
        *256color*)
          case "$2" in
            0) printf '\033[1;38;5;75m%s\033[0m' "$1" ;;
            1) printf '\033[1;38;5;105m%s\033[0m' "$1" ;;
            2) printf '\033[1;38;5;141m%s\033[0m' "$1" ;;
            3) printf '\033[1;38;5;211m%s\033[0m' "$1" ;;
            4) printf '\033[1;38;5;209m%s\033[0m' "$1" ;;
            5) printf '\033[1;38;5;215m%s\033[0m' "$1" ;;
            *) printf '\033[1;38;5;221m%s\033[0m' "$1" ;;
          esac ;;
        *)
          case "$2" in
            0) printf '\033[36m%s\033[0m' "$1" ;;
            1) printf '\033[34m%s\033[0m' "$1" ;;
            2) printf '\033[35m%s\033[0m' "$1" ;;
            3) printf '\033[35m%s\033[0m' "$1" ;;
            4) printf '\033[31m%s\033[0m' "$1" ;;
            5) printf '\033[33m%s\033[0m' "$1" ;;
            *) printf '\033[1;33m%s\033[0m' "$1" ;;
          esac ;;
      esac ;;
  esac
}
# 首页框右端列（1 起）：以菜单最长说明行右端为基准（说明缩进
# 7 列与标题首字同列 + 说明显示宽），Logo/副标题/上下横线右端
# 与之同列，整页像一个框；终端更窄时按终端宽收窄不溢出。
ui_home_frame_right() {
  local w right=0 item desc dw
  w=$(ui_width)
  for item in "${UI_HOME_ITEMS[@]}"; do
    desc="${item##*|}"
    dw=$(ui_text_width "$desc")
    [ $((7 + dw)) -gt "$right" ] && right=$((7 + dw))
  done
  [ "$right" -gt "$w" ] && right="$w"
  printf '%s\n' "$right"
}
# Logo 基础块宽 71 列（左缩进 2 + 字形 69）；框更宽时把多出
# 列数均匀加到七字母之间的六个字距，左端不动、右端贴框。
_UI_LOGO_EXTRA=0
ui_logo_line() { # 七段（每字母一段）渐变拼一行，$1=左缩进
  local pad="$1" i gap spaces; shift
  printf '%s' "$pad"
  for i in 1 2 3 4 5 6 7; do
    if [ "$i" -gt 1 ]; then
      gap=$((_UI_LOGO_EXTRA / 6))
      [ $((i - 1)) -le $((_UI_LOGO_EXTRA % 6)) ] && gap=$((gap + 1))
      printf -v spaces '%*s' "$gap" ''
      printf '%s' "$spaces"
    fi
    ui_logo_paint "${!i}" $((i - 1))
  done
  printf '\n'
}
# 副标题逐字渐变：柔和蓝->紫->粉->橙->黄（与 Logo 同色标），按显示宽度插值；
# 256 色终端按位置分段近似，无颜色原样输出。ANSI 不计宽度。
ui_gradient_line() { # $1=文本 $2=左缩进空格数
  local text="$1" indent="${2:-0}" pad=""
  printf -v pad '%*s' "$indent" ''
  if ! ui_color_ok; then printf '%s%s\n' "$pad" "$text"; return 0; fi
  case "${COLORTERM:-}" in
    truecolor|24bit) ;;
    *)
      case "${TERM:-}" in
        *256color*) ;;
        *) printf '%s%s\n' "$pad" "$text"; return 0 ;;
      esac ;;
  esac
  # 单个 awk 算完整行（旧版逐字起一个 awk，副标题一行几十个进程）。
  # LC_ALL=C 让 mawk/gawk 都按字节切，awk 内手动按 UTF-8 首字节
  # 分字：ASCII 宽 1、其余宽 2，与旧版逐字插值公式完全一致；
  # 文本走环境变量传入，不怕空格/引号/前导横线。awk 只跑 BEGIN，
  # 不读 stdin，不会吃掉菜单输入。
  local mode=256
  case "${COLORTERM:-}" in truecolor|24bit) mode=truecolor ;; esac
  printf '%s' "$pad"
  UI_GRADIENT_TEXT="$text" LC_ALL=C awk -v mode="$mode" 'BEGIN{
    text = ENVIRON["UI_GRADIENT_TEXT"]
    for (i = 0; i < 256; i++) byteval[sprintf("%c", i)] = i
    n = length(text); pos = 1; count = 0; total = 0
    while (pos <= n) {
      b = byteval[substr(text, pos, 1)]
      if (b < 128) { len = 1; cw = 1 }
      else if (b >= 240) { len = 4; cw = 2 }
      else if (b >= 224) { len = 3; cw = 2 }
      else if (b >= 192) { len = 2; cw = 2 }
      else { len = 1; cw = 2 }
      if (pos + len - 1 > n) len = n - pos + 1
      count++
      chars[count] = substr(text, pos, len)
      widths[count] = cw; starts[count] = total
      total += cw; pos += len
    }
    if (total <= 0) total = 1
    # 五个色标等距插值（位置取字符中心）
    split("64 156 255|180 90 255|255 80 180|255 140 40|255 220 40", st, "|")
    for (k = 1; k <= count; k++) {
      x = (starts[k] + widths[k] / 2) / total; if (x > 1) x = 1
      seg = int(x * 4); if (seg > 3) seg = 3; f = x * 4 - seg
      if (mode == "truecolor") {
        split(st[seg + 1], a, " "); split(st[seg + 2], c, " ")
        printf "\033[1;38;2;%d;%d;%dm%s", \
          a[1] + (c[1] - a[1]) * f, a[2] + (c[2] - a[2]) * f, \
          a[3] + (c[3] - a[3]) * f, chars[k]
      } else {
        code = (seg == 0) ? 75 : (seg == 1) ? 175 : (seg == 2) ? 209 : 221
        printf "\033[1;38;5;%dm%s", code, chars[k]
      }
    }
    printf "\033[0m\n"
  }'
}
ui_logo() {
  local w subtitle frame extra
  w=$(ui_width)
  frame=$(ui_home_frame_right)
  subtitle="VPS搭子  ·  从新机开箱到日常运维， 陪你把  VPS  用得更省心  ·  v$(ui_version)"
  if [ "$frame" -ge 71 ]; then
    extra=$((frame - 71))
    _UI_LOGO_EXTRA="$extra"
    # 副标题与 Logo/分隔线等宽（frame-2）、左右端对齐：中间
    # 文字逐字均等间距，拉长只在两个「·」前后加空格（四处
    # 对称均分），不往中间文字里塞大空隙。
    local _mid="从 新 机 开 箱 到 日 常 运 维 陪 你 把 VPS 用 得 更 省 心"
    local _ver _extra _base _rem _g1 _g2 _g3 _g4
    _ver="v$(ui_version)"
    # 两个「·」终端实际宽 1、ui_text_width 按 2 算，补回 2 列真等长
    _extra=$((frame - 2 + 2 - $(ui_text_width "VPS搭子") - $(ui_text_width "$_mid") - $(ui_text_width "$_ver") - 4))
    _extra=$((_extra + 1))
    [ "$_extra" -lt 0 ] && _extra=0
    _base=$((_extra / 4)); _rem=$((_extra % 4))
    _g1=$_base; _g2=$_base; _g3=$_base; _g4=$_base
    # 余数对称补：先中间两处、再外侧两处，左右不偏
    [ "$_rem" -ge 1 ] && _g2=$((_g2 + 1))
    [ "$_rem" -ge 2 ] && _g3=$((_g3 + 1))
    [ "$_rem" -ge 3 ] && _g1=$((_g1 + 1))
    printf -v subtitle 'VPS搭子%*s·%*s%s%*s·%*s%s' "$_g1" '' "$_g2" '' "$_mid" "$_g3" '' "$_g4" '' "$_ver"
    # li 参考源码字形：七字母等高 5 行、共 69 列，
    # 与副标题/分隔线等宽；柔和蓝紫粉橙黄渐变按字母分段。
    # shellcheck disable=SC1003 # 字形反斜杠为单引号字面量
    ui_logo_line '  ' ' _    __' '    _____ ' '    _____ ' '    ____  ' '    _____ ' '    _____ ' '     _____ '
    ui_logo_line '  ' '| |  / /' '   / __  /' '   / ___/ ' '   / __ \ ' '   / __  /' '   /__  / ' '    /_  _/ '
    # shellcheck disable=SC1003 # 字形里的反斜杠是故意单引号字面量
    ui_logo_line '  ' '| | / / ' '  / /_/ / ' '   \__ \  ' '  / / / / ' '  / /_/ / ' '     / /  ' '     / /   '
    ui_logo_line '  ' '| |/ /  ' ' / ____/  ' '  ___/ /  ' ' / /_/ /  ' ' / / / /  ' '    / /__ ' '   _/ /_   '
    ui_logo_line '  ' '|___/   ' '/_/       ' ' /____/   ' '/_____/   ' '/_/ /_/   ' '   /____/ ' '  /____/   '
    echo ""
    ui_gradient_line "$subtitle" 2
  else
    ui_paint '1;36' 'VPSDAZI' 2
    echo ""
    local _line
    while IFS= read -r _line; do
      ui_gradient_line "${_line#  }" 2
    done < <(ui_wrap_text "$subtitle" 2)
  fi
  # 间距定版：Logo 下保留一处间隔（上面已留），副标题紧跟分隔线、
  # 信息区紧随分隔线，不再各加空行（删三处大空行中的两处；
  # 信息区分隔线后 1 空行进菜单、菜单组间 1 空行、[0]/[U] 前
  # 1 空行在 ui_home/ui_home_menu_items 里保持）。
  if [ "$frame" -ge 71 ]; then ui_rule $((frame - 2)) 2; else ui_rule; fi
}
# 颜色语义单一来源（6.1.1 定版，黑底）：标题/推荐纯白粗体、正文
# 中灰、提示亮黄粗体、成功亮绿、危险亮红粗体、分隔线深灰。
# 同一层级永远同色、一行之内不换色；编号与标题/选项文字同色，
# 不单独上色。truecolor 用定版色值、256 色取近似、16 色退回
# 基础码；是否上色由 ui_color_ok 把关（NO_COLOR/非 TTY/TERM=dumb
# 无 ANSI）。未登记的样式（如 1 纯加粗）原样透传。
# 结果写入全局 _UI_STYLE，避免子 shell。
_UI_STYLE=""
_ui_style_resolve() { # $1=语义样式
  _UI_STYLE="$1"
  case "$1" in
    '1;36'|'1;37') case "${COLORTERM:-}" in truecolor|24bit) _UI_STYLE='1;38;2;255;255;255' ;; *) case "${TERM:-}" in *256color*) _UI_STYLE='1;38;5;255' ;; *) _UI_STYLE='1;37' ;; esac ;; esac ;;
    '2') case "${COLORTERM:-}" in truecolor|24bit) _UI_STYLE='38;2;154;165;177' ;; *) case "${TERM:-}" in *256color*) _UI_STYLE='38;5;247' ;; *) _UI_STYLE='90' ;; esac ;; esac ;;
    '1;33'|notice) case "${COLORTERM:-}" in truecolor|24bit) _UI_STYLE='1;38;2;255;211;61' ;; *) case "${TERM:-}" in *256color*) _UI_STYLE='1;38;5;221' ;; *) _UI_STYLE='1;33' ;; esac ;; esac ;;
    '1;32') case "${COLORTERM:-}" in truecolor|24bit) _UI_STYLE='38;2;86;211;100' ;; *) case "${TERM:-}" in *256color*) _UI_STYLE='38;5;78' ;; *) _UI_STYLE='32' ;; esac ;; esac ;;
    '1;31') case "${COLORTERM:-}" in truecolor|24bit) _UI_STYLE='1;38;2;255;123;114' ;; *) case "${TERM:-}" in *256color*) _UI_STYLE='1;38;5;210' ;; *) _UI_STYLE='1;31' ;; esac ;; esac ;;
    rule) case "${COLORTERM:-}" in truecolor|24bit) _UI_STYLE='38;2;61;68;77' ;; *) case "${TERM:-}" in *256color*) _UI_STYLE='38;5;238' ;; *) _UI_STYLE='90' ;; esac ;; esac ;;
    prompt) case "${COLORTERM:-}" in truecolor|24bit) _UI_STYLE='1;38;2;255;211;61' ;; *) case "${TERM:-}" in *256color*) _UI_STYLE='1;38;5;221' ;; *) _UI_STYLE='1;33' ;; esac ;; esac ;;
    label) case "${COLORTERM:-}" in truecolor|24bit) _UI_STYLE='1;38;2;154;165;177' ;; *) case "${TERM:-}" in *256color*) _UI_STYLE='1;38;5;247' ;; *) _UI_STYLE='1;90' ;; esac ;; esac ;;
  esac
}
# 行内上色片段：不折行、不加换行，拼行用（分隔线/提示/信息行）。
# 无颜色时原样输出，纯文本与上色版逐字一致。
_ui_paint_span() { # 语义样式 文本
  if ui_color_ok; then
    _ui_style_resolve "$1"
    printf '\033[%sm%s\033[0m' "$_UI_STYLE" "$2"
  else
    printf '%s' "$2"
  fi
}
# Render wrapped text with colour applied after wrapping; ANSI never counts as width.
ui_paint() {
  local style="$1" value="$2" indent="${3:-0}" line
  _ui_style_resolve "$style"; style="$_UI_STYLE"
  while IFS= read -r line; do
    if ui_color_ok; then printf '\033[%sm%s\033[0m\n' "$style" "$line"; else printf '%s\n' "$line"; fi
  done < <(ui_wrap_text "$value" "$indent")
}
# 分类标签行：标签（如「当前：」）正文中灰加粗、内容同色常规，
# 只加粗不换色；先折行后上色，纯文本与整行正文版逐字一致。
ui_paint_label_line() { # 标签 内容 [缩进]
  local label="$1" value="$2" indent="${3:-2}" line first=1 pad rest
  printf -v pad '%*s' "$indent" ''
  while IFS= read -r line; do
    if [ "$first" = 1 ] && ui_color_ok; then
      rest="${line#"$pad$label"}"
      printf '%s' "$pad"
      _ui_paint_span label "$label"
      _ui_paint_span '2' "$rest"
      printf '\n'
    elif ui_color_ok; then
      _ui_paint_span '2' "$line"; printf '\n'
    else
      printf '%s\n' "$line"
    fi
    first=0
  done < <(ui_wrap_text "$label$value" "$indent")
}
# 选项配色单一来源（6.1.1 定版）：编号与选项文字同色整行一色，
# 推荐纯白粗体、普通正文中灰、危险亮红粗体。truecolor/256 色用
# 近似色，16 色退回 1;37/90/1;31；是否上色仍由 ui_color_ok 把关
# （NO_COLOR/非 TTY/哑终端无 ANSI）。
# 结果写入全局 _UI_OPT_NUM_STYLE/_UI_OPT_TEXT_STYLE，避免子 shell。
_UI_OPT_NUM_STYLE="" _UI_OPT_TEXT_STYLE=""
_ui_option_styles() { # [recommended|danger]
  case "${COLORTERM:-}" in
    truecolor|24bit)
      case "${1:-}" in
        recommended) _UI_OPT_TEXT_STYLE='1;38;2;255;255;255' ;;
        danger) _UI_OPT_TEXT_STYLE='1;38;2;255;123;114' ;;
        *) _UI_OPT_TEXT_STYLE='38;2;154;165;177' ;;
      esac ;;
    *)
      case "${TERM:-}" in
        *256color*)
          case "${1:-}" in
            recommended) _UI_OPT_TEXT_STYLE='1;38;5;255' ;;
            danger) _UI_OPT_TEXT_STYLE='1;38;5;210' ;;
            *) _UI_OPT_TEXT_STYLE='38;5;247' ;;
          esac ;;
        *)
          case "${1:-}" in
            recommended) _UI_OPT_TEXT_STYLE='1;37' ;;
            danger) _UI_OPT_TEXT_STYLE='1;31' ;;
            *) _UI_OPT_TEXT_STYLE='90' ;;
          esac ;;
      esac ;;
  esac
  _UI_OPT_NUM_STYLE="$_UI_OPT_TEXT_STYLE"
}
# 统一选项渲染：ui_option 编号 文本 [recommended|danger] [plain]
# 默认「  [编号] 文本」；第 4 参 plain 为既有无括号菜单的
# 「  编号 文本」，两种格式的纯文本与改版前逐字一致。
# 先按悬挂缩进折行再上色：续行对齐文本起始列且颜色延续，
# ANSI 不计宽度；NO_COLOR/非 TTY 只输出纯文本（续行带缩进）。
ui_option() {
  local n="${1:-}" text="${2:-}" kind="${3:-}" fmt="${4:-}"
  local prefix hang pad line body first=1
  if [ "$fmt" = "plain" ]; then
    prefix="$n"; hang=$((3 + ${#n}))
  else
    prefix="[$n]"; hang=$((5 + ${#n}))
  fi
  printf -v pad '%*s' "$hang" ''
  _ui_option_styles "$kind"
  while IFS= read -r line; do
    if [ "$first" = 1 ]; then
      body="${line#"$pad"}"
      if ui_color_ok; then
        printf '  \033[%sm%s\033[0m \033[%sm%s\033[0m\n' \
          "$_UI_OPT_NUM_STYLE" "$prefix" "$_UI_OPT_TEXT_STYLE" "$body"
      else
        printf '  %s %s\n' "$prefix" "$body"
      fi
      first=0
    elif ui_color_ok; then
      printf '\033[%sm%s\033[0m\n' "$_UI_OPT_TEXT_STYLE" "$line"
    else
      printf '%s\n' "$line"
    fi
  done < <(ui_wrap_text "$text" "$hang")
  return 0
}
ui_menu_item() { # 编号 标题 [说明] [recommended|danger]
  local n="$1" label="$2" desc="${3:-}" kind="${4:-}" lead=0
  ui_option "$n" "$label" "$kind"
  # 说明首字与标题首字同列起排：标题自带前导空格（如首页两空格）
  # 一并计入缩进，折行续行同列；无前导空格时即原 6 列。
  while [ "${label:lead:1}" = ' ' ]; do lead=$((lead + 1)); done
  [ -z "$desc" ] || ui_paint '2' "$desc" $((5 + ${#n} + lead))
  return 0
}
# 双列菜单同行两项（工具箱分类页）：左列定宽、右列紧随，整行
# 正文中灰（分类是平级入口、非推荐项）。纯文本与旧自拼版逐字一致；
# 调用方须先确认终端够宽，窄屏改走单列 ui_menu_item。
ui_menu_item_pair() { # 编号1 标题1 编号2 标题2 左列定宽(显示宽)
  local left="[$1] $2" pad="" nwide
  nwide=$(ui_text_width "$left")
  if [ "$nwide" -lt "$5" ]; then printf -v pad '%*s' $(($5 - nwide)) ''; else pad=' '; fi
  if ui_color_ok; then
    _ui_option_styles ''
    printf '  \033[%sm[%s]\033[0m \033[%sm%s\033[0m%s\033[%sm[%s]\033[0m \033[%sm%s\033[0m\n' \
      "$_UI_OPT_NUM_STYLE" "$1" "$_UI_OPT_TEXT_STYLE" "$2" "$pad" \
      "$_UI_OPT_NUM_STYLE" "$3" "$_UI_OPT_TEXT_STYLE" "$4"
  else
    printf '  %s%s[%s] %s\n' "$left" "$pad" "$3" "$4"
  fi
}
# Single-line name and short note; narrow screens wrap into indented rows.
ui_tool_item() { # 编号 名称 说明 [recommended|danger]
  # 列表页单行：编号 + 名称 + 一句短说明；窄屏折行但不切英文单词。
  # 详细说明不在列表堆，选中编号后由菜单层在启动前显示。
  local n="$1" name="$2" desc="${3:-}" kind="${4:-}"
  if [ -n "$desc" ]; then
    ui_option "$n" "$name — $desc" "$kind"
  else
    ui_option "$n" "$name" "$kind"
  fi
}
ui_notice() { ui_paint '1;33' "提醒：$1" "${2:-2}"; }
ui_error() { ui_paint '1;31' "错误：$1" "${2:-2}" >&2; }
ui_success() { ui_paint '1;32' "$1" "${2:-2}"; }
ui_dim() { ui_paint '2' "$1" "${2:-2}"; }
# 重要命令上下分隔线框出、无侧边框：整行可直接复制，ANSI 不计宽。
ui_command_box() { # 命令 [缩进]
  local indent="${2:-2}" w
  w=$(ui_width); w=$((w - indent - 2)); [ "$w" -lt 8 ] && w=8
  ui_rule "$w" "$indent"
  # Physical lines are data, not prose: never wrap, pad or color commands.
  printf '%s\n' "$1"
  ui_rule "$w" "$indent"
}
ui_prompt() { _ui_paint_span prompt "$1"; }
ui_pause() { # 结果看完按回车再返回（仅交互终端）
  [ -t 0 ] && [ -t 1 ] || return 0
  printf '按回车返回…'
  IFS= read -r _ui_pause_dummy || true
}

ui_version() {
  echo "${VPSDAZI_VERSION:-7.0.4}"
}

# yes/no/unknown 转白话；其他值原样输出
ui_zh_yes_no() {
  case "${1:-unknown}" in
    yes) echo "是" ;;
    no) echo "否" ;;
    unknown|"") echo "无法确认" ;;
    *) echo "$1" ;;
  esac
}

# 开/关/无法确认（密码登录等）
ui_zh_on_off() {
  case "${1:-unknown}" in
    yes) echo "开" ;;
    no) echo "关" ;;
    *) echo "无法确认" ;;
  esac
}

# detect 的英文状态值转白话（status/ports/report 共用，避免满屏
# unknown/none/active）；数字、端口、服务名等真实值原样输出。
ui_zh_value() {
  case "${1:-unknown}" in
    unknown|"") echo "无法确认" ;;
    none) echo "无" ;;
    unset) echo "未设置" ;;
    absent) echo "未安装" ;;
    active) echo "运行中" ;;
    inactive) echo "未运行" ;;
    deny) echo "拒绝" ;;
    allow) echo "放行" ;;
    reject) echo "拒绝并回复" ;;
    present) echo "有" ;;
    enabled) echo "已开启" ;;
    disabled) echo "已关闭" ;;
    yes) echo "是" ;;
    no) echo "否" ;;
    mixed) echo "混合" ;;
    file) echo "文件" ;;
    partition) echo "分区" ;;
    none-detected) echo "未检测到" ;;
    ufw-active) echo "UFW 已启用" ;;
    ufw-inactive) echo "UFW 未启用" ;;
    ufw-unknown) echo "UFW 状态无法确认" ;;
    unknown-evidence) echo "证据不完整" ;;
    confirmed) echo "已确认" ;;
    partial) echo "部分确认" ;;
    *) echo "$1" ;;
  esac
}

# SSH 端口证据置信度转白话
ui_zh_ssh_confidence() {
  case "${1:-unknown}" in
    confirmed) echo "已确认（多处证据一致）" ;;
    partial) echo "部分确认（只有一类证据，动防火墙或 SSH 前请先核对）" ;;
    *) echo "无法确认（证据不足或冲突，绝不猜端口）" ;;
  esac
}

# 旧窗口会话端口与实际监听不一致时的解释（会话是建连时历史记录）。
ui_ssh_session_note() { # 实际端口 会话端口
  case "${1:-unknown}" in unknown|'') return 0 ;; esac
  case "${2:-unknown}" in unknown|'') return 0 ;; esac
  case ",$1," in
    *",$2,"*) return 0 ;;
    *) printf '你这个窗口是改端口前从旧端口 %s 连进来的，所以会话记录还是 %s；这不影响现在的监听，新登录请用 %s。' "$2" "$2" "$1" ;;
  esac
}

# awk 共用：execution_status（$16）+ type（$15）转中文。
# 卡面以 execution_status 为准，grade 列只是选型记录，不代表运行方式。
UI_AWK_STATUS='function status_zh(s,t){ if(s=="enabled") return "内置能力可执行"; if(s=="reviewed") return "官方最新版可执行（官方命令原样、原生交互）"; if(s=="restricted") return "官方最新版，运行前单独确认"; if(s=="reviewed-closed") return "已收录但不开放执行"; if(s=="disabled") return "高风险隔离，不提供执行"; return "未开放候选（计划接入，尚未开放执行）" }
function status_short(s,t){ if(s=="enabled") return "内置可执行"; if(s=="reviewed") return "官方最新版可执行"; if(s=="restricted") return "单独确认后运行"; if(s=="reviewed-closed") return "已收录未开放"; if(s=="disabled") return "高风险隔离"; return "未开放候选" }'

# 首页信息行：整行正文中灰一色；窄终端值折行续排不溢出。
ui_pad_display() { # $1=文本 $2=目标显示宽，超宽原样顺延不截断
  local text="$1" width="$2" cur pad=""
  cur=$(ui_text_width "$text")
  if [ "$cur" -lt "$width" ]; then printf -v pad '%*s' $((width-cur)) ''; fi
  printf '%s%s' "$text" "$pad"
}
# 信息值里的行内标签（BBR/CPU/Disk/UFW/密码）加粗中灰，冒号与值常规；
# 只认「标签+冒号」形态且位于行首或空格后，不误伤 URL 等普通文本。
_ui_paint_info_value() { # 值文本（单行，已折行）
  local rest="$1" pre tok
  while [[ "$rest" =~ ^([^:]*[[:space:]])?(BBR|CPU|Disk|UFW|密码)([[:space:]]*:.*)$ ]]; do
    pre="${BASH_REMATCH[1]:-}"; tok="${BASH_REMATCH[2]}"
    # 前缀里若已含冒号说明不是标签位（如 URL），整段常规输出
    case "$pre" in *:*) break ;; esac
    _ui_paint_span '2' "$pre"
    _ui_paint_span label "$tok"
    rest="${BASH_REMATCH[3]}"
    # 冒号后的值里可能还有下一个标签，继续扫；先输出到下一标签前
    if [[ "$rest" =~ ^([[:space:]]*:[^:]*[[:space:]][[:space:]]*)(BBR|CPU|Disk|UFW|密码)([[:space:]]*:.*)$ ]]; then
      _ui_paint_span '2' "${BASH_REMATCH[1]}"
      _ui_paint_span label "${BASH_REMATCH[2]}"
      rest="${BASH_REMATCH[3]}"
    fi
    break
  done
  _ui_paint_span '2' "$rest"
}
ui_home_info_row() { # $1=标签 $2=值
  local label="$1" value="$2" line first=1 label_pad=""
  # 行首标签加粗中灰，冒号与值同色常规；纯文本与旧版逐字一致
  # （标签左对齐 8 列、值从第 12 列起）。
  printf -v label_pad '%-8s' "$label"
  while IFS= read -r line; do
    if [ "$first" = 1 ]; then
      if [ -z "$label" ]; then
        printf '           '; _ui_paint_info_value "${line#           }"; printf '\n'
      else
        printf '  '; _ui_paint_span label "$label"
        _ui_paint_span '2' "${label_pad#"$label"}"
        _ui_paint_span '2' ':'; printf ' '
        _ui_paint_info_value "${line#           }"; printf '\n'
      fi
      first=0
    else
      _ui_paint_span '2' "$line"; printf '\n'
    fi
  done < <(ui_wrap_text "$value" 11)
}

# 首页功能项数据驱动：新增功能只往列表加一项（编号|标题|窄屏说明|宽屏说明），
# 渲染、提示行自动跟随；退出 [0] 与卸载 [U] 固定尾部，U 永远最底下。
UI_HOME_ITEMS=(
  '1| VPS 新机一条龙优化|刚买的 VPS 先选这个，配好更新、防火墙、时间和安全，打好稳定运行基础。|刚买的 VPS 先选这个，配好更新、防火墙、时间和安全，打好稳定运行基础。'
  '2| VPS 常用脚本大合集|查IP、测线路、性能跑分、装面板等常用脚本，分类整理好了选编号即可运行。|查IP、测线路、性能跑分、装面板等常用脚本，分类整理好了选编号即可运行。'
  '3| VPS 日常运维命令集|系统查询、服务管理、端口、防火墙、日志等，无需记命令，选编号即可执行。|系统查询、服务管理、端口、防火墙、日志等，无需记命令，选编号即可执行。'
)
ui_home_choice_hint() {
  local item key max=0
  for item in "${UI_HOME_ITEMS[@]}"; do
    key="${item%%|*}"
    case "$key" in ''|*[!0-9]*) ;; *) [ "$key" -gt "$max" ] && max="$key" ;; esac
  done
  printf '0-%s/U' "$max"
}
ui_home_menu_items() {
  local item key title desc_narrow desc_wide desc first=1
  for item in "${UI_HOME_ITEMS[@]}"; do
    IFS='|' read -r key title desc_narrow desc_wide <<<"$item"
    if [ "$(ui_width)" -lt 50 ]; then desc="$desc_narrow"; else desc="$desc_wide"; fi
    [ "$first" -eq 1 ] || echo ""
    first=0
    # 三个入口平级：标题一律白色加粗、说明正文中灰，不标「推荐」字样，
    # 借 recommended 的白粗样式，不代表其中某个更推荐。
    ui_menu_item "$key" "$title" "$desc" recommended
  done
  echo ""
  # 尾部固定：[0] 退出与 [U] 卸载同一行，「载」与上方 [3] 标题末字「集」同列、右端齐平（显示宽 23-25）；
  # 窄终端放不下自动换成两行，不溢出。U 永远在最底下。
  if [ "$(ui_width)" -lt 50 ]; then
    ui_menu_item 0 '退出' '' recommended
    echo ""
    ui_menu_item U '卸载' '不再需要时删除程序与记录' recommended
  elif ui_color_ok; then
    # 同行双选项与三大标题同色：退出/卸载均为纯白粗体（li 定版）
    local _num_style _exit_style _uninst_style
    _ui_option_styles recommended; _num_style="$_UI_OPT_NUM_STYLE"; _exit_style="$_UI_OPT_TEXT_STYLE"; _uninst_style="$_UI_OPT_TEXT_STYLE"
    printf '  \033[%sm[0]\033[0m \033[%sm退出\033[0m       \033[%sm[U]\033[0m \033[%sm卸载\033[0m\n' \
      "$_num_style" "$_exit_style" "$_num_style" "$_uninst_style"
  else
    printf '  [0] 退出       [U] 卸载\n'
  fi
}

ui_home() {
  # 首页信息区：真实数据轻量读取，任一项失败显示无法确认、不崩首页；
  # SSH 端口/密码用 detect_ssh 多类证据，UFW 只读 Status 行，不猜。
  local os_pretty="未知系统" arch="无法确认" kernel="无法确认" bbr="无法确认"
  local cpu="无法确认" mem_mb="unknown" disk_total="无法确认" disk_pct="unknown"
  local ssh_ports="unknown" ssh_pw="unknown" ufw_state="unknown" v
  if [ "${VPSDAZI_TEST_MODE:-}" = 1 ] && [ -n "${VPSDAZI_FIXTURE_DIR:-}" ]; then
    os_pretty=$(fixture_get os_pretty || echo 未知系统)
    arch=$(fixture_get arch || echo 无法确认)
    kernel=$(fixture_get kernel || echo 无法确认)
    bbr=$(fixture_get bbr || echo 无法确认)
    cpu=$(fixture_get cpu || echo 无法确认)
    mem_mb=$(fixture_get mem_mb || echo unknown)
    disk_total=$(fixture_get disk_total || echo 无法确认)
    disk_pct=$(fixture_get disk_used_pct || echo unknown)
    ssh_ports=$(fixture_get ssh_ports || echo unknown)
    ssh_pw=$(fixture_get ssh_password || echo unknown)
    case "$(fixture_get firewall || echo unknown)" in
      ufw-active) ufw_state="已启用" ;;
      ufw-inactive) ufw_state="未启用" ;;
      none-detected) ufw_state="未安装" ;;
      *) ufw_state="无法确认" ;;
    esac
  else
    v=$(detect_os_release_value /etc/os-release PRETTY_NAME 2>/dev/null)
    [ -n "$v" ] && os_pretty="$v"
    v=$(uname -m 2>/dev/null); [ -n "$v" ] && arch="$v"
    v=$(uname -r 2>/dev/null); [ -n "$v" ] && kernel="$v"
    v=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null); [ -n "$v" ] && bbr="$v"
    v=$(nproc 2>/dev/null); case "$v" in ''|*[!0-9]*) ;; *) cpu="$v" ;; esac
    v=$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
    case "$v" in ''|*[!0-9]*) ;; *) mem_mb="$v" ;; esac
    v=$(LC_ALL=C df -Ph / 2>/dev/null | awk 'NR==2{print $2}')
    [ -n "$v" ] && disk_total="$v"
    v=$(LC_ALL=C df -P / 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}')
    case "$v" in ''|*[!0-9]*) ;; *) disk_pct="$v" ;; esac
    # SSH 证据：监听 + 配置 + socket + 会话，冲突/无证据为 unknown
    D_SSH_PORTS="unknown"; D_SSH_PORTS_CONFIDENCE="unknown"
    D_SSH_SESSION_PORT="unknown"; D_SSH_SOCKET="unknown"
    D_SSH_PASSWORD="unknown"; D_SSH_PUBKEY="unknown"
    _detect_ss_tcp=""; _detect_ss_ok="no"
    if command -v detect_listeners >/dev/null 2>&1; then detect_listeners >/dev/null 2>&1 || true; fi
    if command -v detect_ssh >/dev/null 2>&1; then detect_ssh >/dev/null 2>&1 || true; fi
    ssh_ports="${D_SSH_PORTS:-unknown}"; ssh_pw="${D_SSH_PASSWORD:-unknown}"
    if command -v ufw >/dev/null 2>&1; then
      v=$(LC_ALL=C ufw status 2>/dev/null | head -n1 | tr -d '\r')
      case "$v" in
        "Status: active") ufw_state="已启用" ;;
        "Status: inactive") ufw_state="未启用" ;;
        *) ufw_state="无法确认" ;;
      esac
    else
      ufw_state="未安装"
    fi
  fi
  local mem_text="无法确认" disk_text cpu_text ssh_text pw_text
  if [[ "$mem_mb" =~ ^[0-9]+$ ]]; then
    if [ "$mem_mb" -ge 1024 ]; then
      mem_text=$(awk -v m="$mem_mb" 'BEGIN{printf "%.1f GB",m/1024}')
    else
      mem_text="${mem_mb} MB"
    fi
  fi
  case "$disk_total" in
    *G) disk_text="${disk_total%G} GB" ;;
    *M) disk_text="${disk_total%M} MB" ;;
    *T) disk_text="${disk_total%T} TB" ;;
    *) disk_text="$disk_total" ;;
  esac
  if [[ "$disk_pct" =~ ^[0-9]+$ ]]; then disk_text="$disk_text（已用 ${disk_pct}%）"; fi
  if [[ "$cpu" =~ ^[0-9]+$ ]]; then cpu_text="${cpu} 核"; else cpu_text="无法确认"; fi
  if [ -n "$ssh_ports" ] && [ "$ssh_ports" != "unknown" ]; then
    ssh_text="端口 ${ssh_ports}"
  else
    ssh_text="端口无法确认"
  fi
  case "$ssh_pw" in
    no) pw_text="已关" ;;
    yes) pw_text="已开" ;;
    *) pw_text="无法确认" ;;
  esac
  ui_logo
  ui_home_info_row "OS" "$os_pretty  $arch"
  # 动态最小列宽：每段标签/冒号/值三列上下对齐，中文双宽，最小空格
  # Kernel 显示完整 uname -r，不截 -1021-aws 这类后缀：截断后
  # 可能与产品版本撞号误导（7.0.0 真机观察项），列宽动态适配。
  local kernel_text="$kernel" col1 col2v w1
  col1=0; col2v=0
  for v in "$kernel_text" "$mem_text" "$ssh_text"; do
    w1=$(ui_text_width "$v"); [ "$w1" -gt "$col1" ] && col1="$w1"
  done
  local accel_text="无法确认"
  case "$bbr" in bbr) accel_text="已开" ;; unknown|"") accel_text="无法确认" ;; *) accel_text="未开" ;; esac
  for v in "$accel_text" "$pw_text"; do
    w1=$(ui_text_width "$v"); [ "$w1" -gt "$col2v" ] && col2v="$w1"
  done
  if [ "$(ui_width)" -lt 50 ]; then col1=$((col1+1)); col2v=$((col2v+1)); else col1=$((col1+2)); col2v=$((col2v+2)); fi
  # 第二段标签等宽 8 列（BBR/Disk/密码），冒号同列
  if [ "$(ui_width)" -lt 50 ]; then
    ui_home_info_row "Kernel" "$(ui_pad_display "$kernel_text" "$col1")BBR : $accel_text"
    ui_home_info_row "" "CPU: $cpu_text"
    ui_home_info_row "Memory" "$mem_text"
    ui_home_info_row "" "Disk: $disk_text"
    ui_home_info_row "SSH" "$(ui_pad_display "$ssh_text" "$col1")密码: $pw_text"
    ui_home_info_row "" "UFW: $ufw_state"
  else
    ui_home_info_row "Kernel" "$(ui_pad_display "$kernel_text" "$col1")BBR : $(ui_pad_display "$accel_text" "$col2v")CPU: $cpu_text"
    ui_home_info_row "Memory" "$(ui_pad_display "$mem_text" "$col1")Disk: $disk_text"
    ui_home_info_row "SSH" "$(ui_pad_display "$ssh_text" "$col1")密码: $(ui_pad_display "$pw_text" "$col2v")UFW: $ufw_state"
  fi
  # 失联级危险：UFW 已启用但 SSH 端口无放行，红色封死警告
  if [ "$ufw_state" = "已启用" ] && declare -F _exec_entry_invariant_check >/dev/null 2>&1; then
    _exec_entry_invariant_check "$ssh_ports"; _home_ufw_rc=$?
    if [ "$_home_ufw_rc" -eq 1 ]; then
      ui_paint '1;31' "严重警告：UFW 已启用，但 SSH 端口 ${_EXEC_UFW_SSH_DANGER} 无有效放行，新连接会被拦，有失联风险。不要关当前窗口，先 ufw allow ${_EXEC_UFW_SSH_DANGER%%,*}/tcp 并另开终端验证能登录。按 f 一键补放行。" 2
      [ -n "${_EXEC_ENTRY_DOCKER_NOTE:-}" ] && ui_paint '1;33' "$_EXEC_ENTRY_DOCKER_NOTE" 2
    elif [ "$_home_ufw_rc" -eq 2 ]; then
      ui_paint '1;33' "提醒：SSH 端口放行无法确认，不当正常；手动 ufw status numbered 核对当前 SSH 端口有 ALLOW 行。" 2
    fi
  fi
  if [ "$(ui_width)" -ge 50 ]; then
    ui_home_info_row "TG" "https://t.me/JohnnyMsgBot"
    ui_home_info_row "GitHub" "https://github.com/johnnyliat/vpsdazi"
  else
    ui_home_info_row "TG" "t.me/JohnnyMsgBot"
    ui_home_info_row "GitHub" "johnnyliat/vpsdazi"
  fi
  local _frame; _frame=$(ui_home_frame_right)
  if [ "$_frame" -ge 71 ]; then ui_rule $((_frame - 2)) 2; else ui_rule; fi
  echo ""
  ui_home_menu_items
  if [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    echo ""
    ui_paint '1;33' '需要管理员时先 sudo -i 切管理员，再运行 vpsdazi。' 2
  fi
}
# 输入 h 时由 bin 调用的详细说明
ui_home_detail() {
  # 整段走 ui_section/ui_dim 折行：小节标题纯白粗体、正文中灰，
  # 40 列不溢出；九步顺序与一条龙实际执行一致（时间在最前）。
  ui_title "详细说明（vpsdazi $(ui_version) 正式版）"
  [ -n "${_UI_HOME_DETAIL_COUNTS:-}" ] && ui_dim "检查细项：$_UI_HOME_DETAIL_COUNTS" 2
  echo ""
  ui_section "1 VPS 新机一条龙优化"
  ui_dim "做什么：先体检这台机器，给出本机方案，你确认后按顺序执行九步，最后给结果单：1 中国标准时间（上海时区）与同步；2 内存网络；3 更新软件与组件；4 日志上限；5 自动安全更新；6 密钥登录关密码；7 改 SSH 端口（验证后关旧 22）；8 防火墙四选一（[1] SSH 实际端口+80/443、[2] 只 SSH、[3] SSH+自定义端口、[4] 跳过）；9 防爆破。" 4
  ui_dim "第 8 步会讲清云安全组和 UFW 两层：云安全组在云厂商后台，UFW 在这台机器里，两层都放行，端口才真正能从外面连进来。" 4
  ui_dim "好处：已经合适的项不折腾；改之前先备份，失败回滚该步。" 4
  ui_dim "代价：会改系统配置、可能联网装包；改 SSH 和防火墙有把自己关在门外的风险，所以危险项单独确认，并留限时自动恢复。" 4
  ui_dim "适合：刚买 VPS 的新手，或想把旧机器状态理清的人。" 4
  ui_dim "说明：Debian/Ubuntu 全版本可用（衍生版未实测放行）；实测 Debian 13 真机、Debian 12/13 与 Ubuntu 22.04/24.04 容器，其余版本未实测。" 4
  echo ""
  ui_section "2 VPS 常用脚本大合集"
  ui_dim "做什么：常用精选 1-10 直接选，更多工具按 11-18 八类找；每个工具先看说明：好处、坏处和代价、适合谁、会不会改系统/联网/上传/耗流量。" 4
  ui_dim "好处：不用到处复制来路不明的脚本；第三方工具按官方最推荐的命令原样运行最新版、保留原生菜单，不锁版本、不额外加参数，报告与测速以原生流程当场询问为准；危险项运行前单独确认。每个工具只留一个入口，常用精选不在分类页重复出现。" 4
  ui_dim "代价：高风险的 DD 重装/换内核不在合集里一键执行；耗流量工具运行前确认。" 4
  ui_dim "适合：想查 IP、测三网线路、跑分、管 3x-ui、做备份的人。" 4
  echo ""
  ui_section "3 VPS 日常运维命令集"
  ui_dim "做什么：七大分类中文菜单，调用系统原生命令完成日常管理，不用记命令、不用复制粘贴。七类是：服务管理、端口与防火墙、服务器状态、网络检测、软件管理、日志排查、SSH/安全与时间。" 4
  ui_dim "好处：不下载第三方脚本、不自动装软件；查看直接执行，修改先确认、执行后重新读取真实状态验证；防火墙启用前核对 SSH 放行，无法确认就拒绝启用，防把自己关在门外。" 4
  ui_dim "代价：必须 root 运行；改服务/防火墙/软件/时区/重启会真实影响机器，高风险操作二次确认。没装 UFW 等工具时对应功能不可用，不自动装。" 4
  ui_dim "适合：不熟悉 Linux 命令、想自己看状态管服务查日志的新手。" 4
  echo ""
  ui_section "急救命令"
  ui_dim "vpsdazi history（恢复备份）· vpsdazi doctor（排查）" 4
  echo ""
  ui_section "已有业务时怎么办"
  ui_dim "普通项仍须整体确认；已有软件包升级先预览、单独危险确认；SSH/防火墙危险项逐个确认；Docker 已发布端口、未知监听或 SSH 入口未确认时，防火墙不自动接管（只预览，先逐个确认业务端口）。" 4
  echo ""
  ui_section "找不到 vpsdazi 命令时"
  ui_dim "搭子必须 root 运行，安装版命令在 /usr/local/bin/vpsdazi。先 sudo -i 切管理员，再敲 command -v vpsdazi 验证；还是找不到说明没装好或被删了，重跑一行安装命令重新安装即可。不要把搭子装到普通用户家目录再 sudo 运行家目录里的脚本。" 4
  echo ""
  ui_paint '1;37' "原则：自动做该做的，不折腾已经好的；危险操作有保护，操作结束有解释。" 0
}
ui_status() {
  detect_collect
  ui_title "本机状态（本命令只查看，不修改系统）"
  echo "版本：vpsdazi $(ui_version)"
  echo "系统：${D_OS_PRETTY:-未知}（$(ui_zh_value "${D_OS_ID:-unknown}") $(ui_zh_value "${D_OS_VERSION:-unknown}")，$(ui_zh_value "${D_ARCH:-unknown}")，内核 $(ui_zh_value "${D_KERNEL:-unknown}")）"
  echo "虚拟化：$(ui_zh_value "${D_VIRT:-unknown}")（决定能不能改内核相关参数；容器里很多参数改不了）"
  echo "CPU：$(ui_zh_value "${D_CPU:-unknown}") 核，负载 $(ui_zh_value "${D_LOAD:-unknown}")"
  echo "内存：$(ui_zh_value "${D_MEM_MB:-unknown}") MB，可用 $(ui_zh_value "${D_MEM_AVAIL_MB:-unknown}") MB，Swap $(ui_zh_value "${D_SWAP_MB:-unknown}") MB（类型 $(ui_zh_value "${D_SWAP_DETAIL:-unknown}")），ZRAM $(ui_zh_yes_no "${D_ZRAM:-unknown}")，OOM 记录 $(ui_zh_value "${D_OOM_COUNT:-unknown}")"
  echo "磁盘：$(ui_zh_value "${D_DISK_TOTAL:-unknown}")，已用率 $(ui_zh_value "${D_DISK_USED_PCT:-unknown}")（%），可用约 $(ui_zh_value "${D_DISK_FREE_GB:-unknown}") GB，inode 已用率 $(ui_zh_value "${D_INODE_USED_PCT:-unknown}")（%）"
  echo "基础包：缺失 $(ui_zh_value "${D_PKG_MISSING:-unknown}")"
  echo "SSH：实际监听端口 $(ui_zh_value "${D_SSH_PORTS:-unknown}")，$(ui_zh_ssh_confidence "${D_SSH_PORTS_CONFIDENCE:-unknown}")，当前会话端口 $(ui_zh_value "${D_SSH_SESSION_PORT:-unknown}")，套接字激活 $(ui_zh_yes_no "${D_SSH_SOCKET:-unknown}")"
  local _ssh_note; _ssh_note=$(ui_ssh_session_note "${D_SSH_PORTS:-unknown}" "${D_SSH_SESSION_PORT:-unknown}")
  [ -n "$_ssh_note" ] && ui_notice "$_ssh_note" 2
  echo "SSH 认证：密码登录 $(ui_zh_on_off "${D_SSH_PASSWORD:-unknown}")，公钥登录 $(ui_zh_on_off "${D_SSH_PUBKEY:-unknown}")，Fail2ban $(ui_zh_value "${D_FAIL2BAN:-unknown}")"
  echo "防火墙：$(ui_zh_value "${D_FW:-unknown}")，规则 $(ui_zh_value "${D_FW_RULES:-unknown}") 条，入站默认 $(ui_zh_value "${D_FW_DEFAULT_IN:-unknown}")"
  echo "Docker 发布端口：$(ui_zh_value "${D_DOCKER_PUBLISHED:-unknown}")"
  echo "IPv6：全局地址 $(ui_zh_yes_no "${D_IPV6_GLOBAL:-unknown}")，默认路由 $(ui_zh_yes_no "${D_IPV6_ROUTE:-unknown}")（有地址不等于能出网，两项分开看）"
  echo "网络：拥塞控制 $(ui_zh_value "${D_BBR:-unknown}")（BBR 是让拥塞时更稳的算法，内核支持 $(ui_zh_yes_no "${D_BBR_AVAILABLE:-unknown}")），队列 $(ui_zh_value "${D_QDISC:-unknown}")，DNS $(ui_zh_value "${D_DNS:-unknown}")"
  echo "时间：时区 $(ui_zh_value "${D_TIMEZONE:-unknown}")，同步 $(ui_zh_yes_no "${D_TIMESYNC:-unknown}")，同步服务 $(ui_zh_value "${D_TIMESYNC_SERVICE:-unknown}")"
  echo "日志：系统日志约 $(ui_zh_value "${D_JOURNAL_MB:-unknown}") MB，上限 $(ui_zh_value "${D_JOURNAL_LIMIT:-unknown}")"
  echo "服务：失败 $(ui_zh_value "${D_FAILED_SERVICES:-unknown}") 个，待重启 $(ui_zh_yes_no "${D_REBOOT_REQUIRED:-unknown}")，监听端口 $(ui_zh_value "${D_LISTENERS:-unknown}")，无法识别进程的监听 $(ui_zh_value "${D_UNKNOWN_LISTENERS:-unknown}")"
  echo "已有业务：3x-ui $(ui_zh_yes_no "${D_HAS_3XUI:-unknown}")，Docker $(ui_zh_yes_no "${D_HAS_DOCKER:-unknown}")，Nginx $(ui_zh_yes_no "${D_HAS_NGINX:-unknown}")"
  echo "环境：cloud-init 存在 $(ui_zh_yes_no "${D_CLOUD_INIT:-unknown}")、运行中 $(ui_zh_yes_no "${D_CLOUD_INIT_RUNNING:-unknown}")，软件包管理器被占用 $(ui_zh_yes_no "${D_APT_BUSY:-unknown}")"
  echo "配置来源：$(ui_zh_value "${D_CONFIG_SOURCE:-unknown}")，已有业务需谨慎：$(ui_zh_yes_no "${D_PROTECT_MODE:-unknown}")（原因：$(ui_zh_value "${D_PROTECT_REASONS:-unknown}")）"
  echo "说明：拿不准的项一律写「无法确认」，不猜。状态只代表已执行的检查，不等于绝对安全。"
}



# ---------- 工具箱：九大用途分类（01-09）+ 高风险（10） ----------
# catalog 第 2 列 category 只存分类编号 01-10，不再有两段式旧格式。
# 界面只显示中文分类名，不显示分类编号；交互菜单编号（常用 1-10、
# 分类 11-18、0 返回）由 bin 负责。任务向导不在交互菜单里，
# 只走命令行 vpsdazi wizard new|network|xui；候选库/高风险说明、
# 搜索、收藏、最近同样只走命令行（toolbox 20|21、search、fav、recent）。

# 分类编号归一化：1 -> 01，01 -> 01，10 -> 10；非法返回空
ui_category_norm() {
  case "${1:-}" in
    1|01) echo "01" ;; 2|02) echo "02" ;; 3|03) echo "03" ;;
    4|04) echo "04" ;; 5|05) echo "05" ;; 6|06) echo "06" ;;
    7|07) echo "07" ;; 8|08) echo "08" ;; 9|09) echo "09" ;;
    10) echo "10" ;;
    *) echo "" ;;
  esac
}

ui_category_name() {
  local meta
  meta=$(awk -F'\t' -v c="$(ui_category_norm "${1:-}")" '$1=="#category" && $2==c{print $3; exit}' "$CATALOG_FILE" 2>/dev/null)
  if [ -n "$meta" ]; then echo "$meta"; return 0; fi
  case "$(ui_category_norm "${1:-}")" in
    01) echo "系统状态与磁盘" ;;
    02) echo "IP 信息与解锁" ;;
    03) echo "网络检测与测速" ;;
    04) echo "整机与硬件测评" ;;
    05) echo "SSH 与安全防护" ;;
    06) echo "面板与应用安装" ;;
    07) echo "内存与网络调优" ;;
    08) echo "域名与 TLS 证书" ;;
    09) echo "备份与数据迁移" ;;
    10) echo "高风险专区" ;;
    *) echo "未分类" ;;
  esac
}

# 类别展示顺序 display_order 来自 catalog 的 #category 元数据行，
# 不依赖 TSV 工具行序，也不靠 UI case 硬编码；无元数据时按编号顺序。
ui_category_order() {
  local meta
  meta=$(awk -F'\t' -v c="$(ui_category_norm "${1:-}")" '$1=="#category" && $2==c{print $4; exit}' "$CATALOG_FILE" 2>/dev/null)
  case "$meta" in ''|*[!0-9]*) ui_category_norm "${1:-}" | sed 's/^0//' ;; *) echo "$meta" ;; esac
}

# 按 display_order 输出分类编号（01-09，$1=all 时含 10 高风险）
ui_categories_sorted() {
  # 数组遍历，不靠 IFS 分词（调用方 IFS 被改时也不碎）
  local -a cats=(01 02 03 04 05 06 07 08 09)
  local c
  [ "${1:-}" = "all" ] && cats+=(10)
  for c in "${cats[@]}"; do
    printf '%s\t%s\n' "$(ui_category_order "$c")" "$c"
  done | sort -n -k1,1 -k2,2 | cut -f2
}

# 工具在本类的人工排序 priority（第 19 列，越小越靠前）；无数据输出 999
ui_tool_priority() {
  local v
  v=$(awk -F'\t' -v id="$1" '!/^#/ && $1==id{print $19; exit}' "$CATALOG_FILE")
  case "$v" in ''|*[!0-9]*) echo 999 ;; *) echo "$v" ;; esac
}

# 是否本类首选（可执行工具中 priority 最小；同类重叠只推一个首选）
ui_tool_is_top() {
  local id="$1" cat pri min
  cat=$(awk -F'\t' -v id="$id" '!/^#/ && $1==id{print $2; exit}' "$CATALOG_FILE")
  pri=$(ui_tool_priority "$id")
  min=$(awk -F'\t' -v c="$cat" '!/^#/ && $2==c && ($16=="enabled" || $16=="reviewed" || $16=="restricted"){p=($19==""?999:$19); if(min=="" || p<min) min=p} END{print (min==""?999:min)}' "$CATALOG_FILE")
  [ "$pri" -eq "$min" ]
}

# 每类一句话说明：什么时候来这里找
ui_category_intro() {
  case "$(ui_category_norm "${1:-}")" in
    01) echo "机器卡、硬盘满、服务没起来、端口占没占，先来这里看本机状态。" ;;
    02) echo "新买 VPS 先查出口 IP 信誉和流媒体地区判断。" ;;
    03) echo "晚上慢、怀疑绕路或丢包，看三网回程、延迟和带宽。" ;;
    04) echo "新机验收和横向比性能，跑分耗时耗流量，结果只作参考。" ;;
    05) echo "公钥登录、防火墙暴露、限制反复试密码，保护管理入口。" ;;
    06) echo "3x-ui 面板和容器、反代、监控等应用的安装与管理。" ;;
    07) echo "内存不够加兜底，BBR 和进阶 TCP 调优，有明确瓶颈再动。" ;;
    08) echo "域名有没有指向本机、证书到没到期、IP 变了自动更新解析。" ;;
    09) echo "改错能退回、重要数据异地留一份、搬文件搬站。" ;;
    10) echo "重装系统、换内核这类可能清空机器或开不了机的操作，单独隔离，只看说明不执行。" ;;
    *) echo "" ;;
  esac
}


ui_tool_name() {
  awk -F'\t' -v id="$1" '!/^#/ && $1==id{print $3; exit}' "$CATALOG_FILE"
}

# 工具说明卡（短版，默认）：名称、一句话用途、适合场景、主要风险成本、
# 执行状态、开始提示。详细字段见 ui_tool_card_detail。
# 18 列：$15 type、$16 execution_status、$17 risk、$18 reviewed。
ui_tool_card() {
  local id="$1" line cat top_label=""
  line=$(awk -F'\t' -v id="$id" '!/^#/ && $1==id{print; exit}' "$CATALOG_FILE")
  if [ -z "$line" ]; then echo "没找到工具：$id"; return 2; fi
  cat=$(printf '%s' "$line" | cut -f2)
  if ui_tool_is_top "$id"; then top_label="（本类首选推荐）"; fi
  ui_rule
  printf '%s\n' "$line" | awk -F'\t' -v id="$id" -v catname="$(ui_category_name "$cat")" -v top="$top_label" "$UI_AWK_STATUS"'{
    print "== " $3 "（" id "）" top " · " catname " =="
    print "干什么：" $7
    print "何时用：" $12
    print "影响：" $11 "；成本：" $6 "；执行状态：" status_zh($16,$15)
    if ($16=="enabled" || $16=="reviewed" || $16=="restricted") {
      if (id=="xui" || id=="tcpfit" || id=="nodequality" || id=="netquality" || id=="warp" || id=="yabs")
        print "开始提示：选 1 开始（运行前单独危险确认）；命令行 vpsdazi run " id
      else if (id=="tcpquality")
        print "开始提示：选 1 开始（官方命令原样、原生流程，测速与报告当场询问）；命令行 vpsdazi run " id
      else
        print "开始提示：选 1 开始（直接运行，保留原生交互）；命令行 vpsdazi run " id
    } else if ($16=="disabled") {
      print "开始提示：高风险隔离，不提供执行入口；这张卡只帮你判断，不要照着乱跑。"
    } else if ($16=="reviewed-closed") {
      print "开始提示：已收录但决定不开放，现在只能看说明，不要手动照跑。"
    } else {
      print "开始提示：未开放候选（计划接入，尚未开放执行），现在只能看说明。"
    }
  }'
}

# 工具说明卡（详细版）：全部字段
ui_tool_card_detail() {
  local id="$1" line cat
  line=$(awk -F'\t' -v id="$id" '!/^#/ && $1==id{print; exit}' "$CATALOG_FILE")
  if [ -z "$line" ]; then echo "没找到工具：$id"; return 2; fi
  cat=$(printf '%s' "$line" | cut -f2)
  printf '%s\n' "$line" | awk -F'\t' -v id="$id" -v catname="$(ui_category_name "$cat")" "$UI_AWK_STATUS"'{
    type_zh=($15=="internal"?"内置":$15=="external"?"第三方":"未标注")
    risk=($17==""?"未标注":$17)
    reviewed=($18==""||$18=="unknown"||$18=="none"?"未标注":$18)
    print "== " $3 "（" id "）· 详细说明 =="
    print "分类：" catname "　来源类型：" type_zh
    print "执行状态：" status_zh($16,$15) "（风险：" risk "；收录日期：" reviewed "）"
    print "做什么：" $7
    print "有什么好处：" $10
    print "坏处和代价：" $11 "；成本：" $6
    print "适合：" $12
    print "不适合：" $13
    print "影响：" $14
    print "局限（结果不能说明什么）：" $8
    print "上游：" $4
    print "推荐排序：本类 priority " ($19==""?"资料不足":$19) "；依据：" ($20==""?"资料不足":$20)
    print "stars 查询日：" ($21==""?"资料不足":$21) "（无可靠查询日不编造 stars 数）"
    print "社区口碑查询日：" ($22==""?"资料不足":$22) "（无可靠数据标资料不足，不编造评分引用）"
    if ($16=="enabled" || $16=="reviewed" || $16=="restricted") {
      if (id=="xui" || id=="tcpfit" || id=="nodequality" || id=="netquality" || id=="warp" || id=="yabs") {
        print "运行：vpsdazi run " id "（运行前单独危险确认，输入 y 才继续；官方最新版原生运行，会下载后续内容，报告以原生流程为准，耗时耗流量）"
      } else if (id=="tcpquality") {
        print "运行：vpsdazi run " id "（官方命令原样、原生流程，测速与报告当场询问）"
      } else if ($15=="external") {
        print "运行：vpsdazi run " id "（执行前还会说明影响并请你确认；第三方工具官方最新版原生运行）"
      } else {
        print "运行：vpsdazi run " id "（执行前做能力检查并说明影响，确认后才执行）"
      }
    } else if ($16=="disabled") {
      print "这个工具高风险隔离，不提供执行入口；说明卡只用来帮你判断，不要照着乱跑。"
    } else if ($16=="reviewed-closed") {
      print "这个工具已收录但决定不开放执行：现在只能看说明卡，不要手动照跑。"
    } else {
      print "这个工具是未开放候选（计划接入，尚未开放执行）：现在只能看说明卡。"
    }
  }'
  # 权限/二次下载/上传/流量：优先用 toolbox 能力检查表，拿不到明说无法确认
  if declare -F tool_cap_table >/dev/null 2>&1; then
    local cap root_req traffic
    cap=$(tool_cap_table "$id")
    root_req=$(printf '%s' "$cap" | cut -d'|' -f1)
    traffic=$(printf '%s' "$cap" | cut -d'|' -f5)
    case "$root_req" in
      yes) echo "权限：需要 root" ;;
      install) echo "权限：运行不需要 root，缺包安装时需要 root" ;;
      center) echo "权限：只读状态不需要 root，安装/服务管理需要 root" ;;
      no) echo "权限：不需要 root" ;;
      *) echo "权限：无法确认" ;;
    esac
    echo "流量风险：$traffic"
  else
    echo "权限：无法确认"
    echo "流量风险：无法确认"
  fi
  case "$id" in
    nodequality) echo "二次下载：有，官方入口无参原样运行，下载 BenchOS 临时系统综合测试"
                 echo "上传：测试结果会上传生成在线报告" ;;
    netquality) echo "二次下载：有，官方交互入口 Check.Place -N 原样运行，可能自动下载 NextTrace、speedtest 等后续程序"
                echo "上传：报告与测速以原生菜单选择为准" ;;
    hardwarequality) echo "二次下载：有，官方交互入口 Check.Place -H 原样运行，采集硬件信息跑分"
                     echo "上传：报告以原生菜单选择为准" ;;
    nexttrace) echo "二次下载：官方最新版二进制"
               echo "上传：每跳 IP 发给 NextTrace 官方 API 标注地理/线路" ;;
    speedtest) echo "二次下载：Ookla 官方当前版测速包"
               echo "上传：测速结果上传 Ookla 生成测速链接" ;;
    tcpquality) echo "二次下载：有，官方 runTcpQuality.sh 无参原样运行，后续下载以原生流程为准"
                echo "上传：测速与报告以原生流程当场询问为准" ;;
    ipquality) echo "二次下载：官方交互入口 Check.Place -I 原样运行"
               echo "上传：本机 IP 发给外部数据源查询；是否生成在线报告以原生菜单选择为准" ;;
    xui|sui) echo "二次下载：已装直接进原生菜单；未装走官方 install.sh 无参装最新版"
         echo "上传：面板数据只存本机；面板是管理入口，保护好端口和登录凭据" ;;
    tcpfit) echo "二次下载：官方 tcpfit.sh 无参进原生菜单，会自装到 /usr/local/bin/tcpfit"
            echo "上传：测试与报告以原生菜单为准；改动可用菜单 rollback 回滚" ;;
    ecs) echo "二次下载：官方最新版二进制，无参进原生菜单"
       echo "上传：综合测评报告以原生菜单选择为准" ;;
    caddy|nezha|ddns|restic|rclone) echo "二次下载：官方最新版发布资产，装到 /usr/local/bin"
       echo "上传：nezha 上报到你自己的面板、ddns 更新你的域名解析、restic/rclone 传到你配的存储、caddy 本机运行" ;;
    docker) echo "二次下载：用 Docker 官方 apt 源安装最新稳定版"
       echo "上传：本机运行，不生成在线报告" ;;
    acme) echo "二次下载：官方 master 最新版完整包；申请证书时联网到 Let's Encrypt"
       echo "上传：域名信息发给证书机构验证" ;;
    unlock-media) echo "二次下载：有，官方 check.sh 无参进原生区域选择菜单，会下载数据"
       echo "上传：查询会向目标服务发请求；结尾上游广告以官方当时版本为准" ;;
    yabs) echo "二次下载：有，官方 yabs.sh 无参原样运行，会下载跑分程序"
       echo "上传：跑分结果以原生输出为准" ;;
    *) echo "二次下载：内置工具无第三方二次下载（缺包时从发行版仓库安装）"
       echo "上传：本机显示（联网查询类工具以影响栏为准）" ;;
  esac
}

# 某分类下菜单可选的工具 ID（每行一个，顺序与展示一致）：
# 01-09 只给可执行（enabled/reviewed），计划接入不混排；
# 10 只给高风险隔离（disabled），只能看卡。
ui_category_tool_ids() {
  local cat
  cat=$(ui_category_norm "$1")
  [ -n "$cat" ] || return 2
  if [ "$cat" = "10" ]; then
    awk -F'\t' -v c="$cat" '!/^#/ && $2==c && $16=="disabled"{printf "%d\t%s\n", ($19==""?999:$19), $1}' "$CATALOG_FILE" \
      | sort -n -k1,1 -k2,2 | cut -f2
  else
    awk -F'\t' -v c="$cat" '!/^#/ && $2==c && ($16=="enabled" || $16=="reviewed" || $16=="restricted"){printf "%d\t%s\n", ($19==""?999:$19), $1}' "$CATALOG_FILE" \
      | sort -n -k1,1 -k2,2 | cut -f2
  fi
}

# 候选库工具 ID：reference=计划接入，disabled=高风险隔离，all=两者（计划接入在前）
ui_candidate_ids() {
  # 按类别 display_order、再按类内 priority 排序，不依赖 TSV 行序
  local mode="${1:-all}" order_map="" c
  local -a _cats=()
  mapfile -t _cats < <(ui_categories_sorted all)
  for c in "${_cats[@]}"; do
    order_map="${order_map}${c}=$(ui_category_order "$c"),"
  done
  awk -F'\t' -v mode="$mode" -v om="$order_map" '
    BEGIN { n=split(om, parts, ","); for (i=1;i<=n;i++) { split(parts[i], kv, "="); ord[kv[1]]=kv[2] } }
    !/^#/ {
      if (mode=="reference" && $16!="reference" && $16!="reviewed-closed") next
      if (mode=="disabled" && $16!="disabled") next
      if (mode=="all" && $16!="reference" && $16!="reviewed-closed" && $16!="disabled") next
      grp=($16=="disabled" ? 2 : 1)
      printf "%d\t%d\t%d\t%s\n", grp, (ord[$2]==""?99:ord[$2]), ($19==""?999:$19), $1
    }' "$CATALOG_FILE" | sort -n -k1,1 -k2,2 -k3,3 -k4,4 | cut -f4
}

# 按 ID 列表编号展示：中文名在前，英文 ID 附后，带执行状态。
# $1..$n = 工具 ID；编号从 1 开始，与 bin 的数字选择一一对应。
ui_tool_id_rows() {
  local n="${UI_ROWS_OFFSET:-0}" id name status
  for id in "$@"; do
    n=$((n + 1))
    name=$(ui_tool_name "$id")
    status=$(awk -F'\t' -v id="$id" "$UI_AWK_STATUS"'!/^#/ && $1==id{print status_short($16,$15); exit}' "$CATALOG_FILE")
    if [ -n "$name" ]; then
      if ui_tool_is_top "$id"; then
        ui_option "$n" "$name（$id）[${status:-无法确认}]（首选推荐）" recommended plain
      else
        ui_option "$n" "$name（$id）[${status:-无法确认}]" '' plain
      fi
    else
      ui_option "$n" "$id [目录里没找到，无法确认]" '' plain
    fi
  done
}


# 候选库：计划接入（未开放）与高风险隔离（不执行）单独列，不与可执行工具混排。
# $1 = reference / disabled / all（默认 all）
ui_toolbox_candidates() {
  local mode="${1:-all}" ids
  case "$mode" in
    reference)
      ui_title "候选库（未开放候选/已收录未开放，计划接入）"
      echo "未开放候选尚未开放执行；已收录未开放是决定不开放。都只能看说明卡。"
      ;;
    disabled)
      ui_title "高风险专区（隔离，不提供执行）"
      echo "这些操作可能清空机器或开不了机，搭子不提供执行入口，只能看说明卡帮你判断。"
      ;;
    *)
      ui_title "候选库与高风险专区"
      echo "候选（未开放/已收录未开放）尚未开放执行，高风险的隔离不执行；都只能看说明卡。"
      ;;
  esac
  echo ""
  ids=$(ui_candidate_ids "$mode")
  if [ -n "$ids" ]; then
    # shellcheck disable=SC2086  # ID 无空格，按词拆分安全
    ui_tool_id_rows $ids
  else
    echo "  （暂无）"
  fi
}


# 收藏 / 最近使用的工具 ID（过滤掉目录里已不存在的，去重保序）
ui_saved_tool_ids() {
  local raw="" id
  case "${1:-}" in
    fav)    if command -v state_favorites >/dev/null 2>&1; then raw=$(state_favorites); fi ;;
    recent) if command -v state_recent >/dev/null 2>&1; then raw=$(state_recent); fi ;;
  esac
  [ -n "$raw" ] || return 0
  printf '%s\n' "$raw" | while IFS= read -r id; do
    [ -n "$id" ] || continue
    if awk -F'\t' -v id="$id" '!/^#/ && $1==id{f=1} END{exit !f}' "$CATALOG_FILE"; then
      echo "$id"
    fi
  done | awk '!seen[$0]++'
}

# 收藏 / 最近使用编号列表（bin 数字选择与 CLI 共用）
ui_toolbox_saved() {
  local kind="$1" ids
  ids=$(ui_saved_tool_ids "$kind")
  if [ "$kind" = "fav" ]; then
    ui_title "我的收藏"
    if [ -z "$ids" ]; then
      echo "暂无收藏。收藏办法：vpsdazi toolbox fav <工具ID>，例如 vpsdazi toolbox fav tcpquality。"
      return 0
    fi
  else
    ui_title "最近使用"
    if [ -z "$ids" ]; then
      echo "暂无记录。用过的工具会出现在这里。"
      return 0
    fi
  fi
  # shellcheck disable=SC2086  # ID 无空格，按词拆分安全
  ui_tool_id_rows $ids
}


# 搜索命中的工具 ID（每行一个，顺序与展示一致）
ui_search_ids() {
  # 中文别名/同义词展开：晚上慢->三网，面板打不开->面板，鸡->IP 等
  local q="$1"
  case "$q" in
    *晚上慢*|*晚高峰*|*绕路*) q="三网" ;;
    *面板打不开*|*面板*) q="面板" ;;
    *硬盘满*|*磁盘满*|*空间不足*) q="磁盘" ;;
    *IP脏*|*IP干净*|*查IP*) q="IP" ;;
    *测速*|*带宽*) q="测速" ;;
    *备份*|*搬家*|*迁移*) q="备份" ;;
    *被爆破*|*防爆破*) q="Fail2ban" ;;
  esac
  # 先匹配度（ID/名称精确 > 名称包含 > 关键词 > 描述），再类内 priority 推荐度
  awk -F'\t' -v q="$q" '
    !/^#/ {
      score=0
      if ($1==q || $3==q) score=100
      else if (index($3,q)) score=80
      else if (index($1,q)) score=70
      else if (index($9,q)) score=60
      else if (index($7,q)) score=40
      else if (index($12,q)) score=30
      if (score>0) printf "%d\t%d\t%s\n", score, ($19==""?999:$19), $1
    }' "$CATALOG_FILE" | sort -t "$(printf '\t')" -k1,1nr -k2,2n -k3,3 | cut -f3
}

ui_toolbox_search() {
  local q="$1" ids
  ids=$(ui_search_ids "$q")
  if [ -z "$ids" ]; then
    echo "没搜到「$q」。换个说法试试：三网、回程、硬盘满、IP风险、面板、备份。"
    return 0
  fi
  echo "搜索「$q」的结果（状态在行末，未开放的不能执行）："
  # shellcheck disable=SC2086  # ID 无空格，按词拆分安全
  ui_tool_id_rows $ids
  echo "看说明卡：vpsdazi toolbox <工具ID>；运行可执行工具：vpsdazi run <工具ID>。"
}

ui_history() {
  local _readonly=0
  [ "${1:-}" = "--raw" ] && _readonly=1
  ui_title "操作记录与恢复"
  echo "做什么：看搭子改过什么、备份在哪、怎么恢复。好处是改错有退路；本页只读展示，不执行恢复。"
  echo ""
  local dir=""
  if command -v state_dir >/dev/null 2>&1; then
    dir=$(state_dir)
    echo "状态与备份位置：$dir（变更记录 history.log，配置备份在 backups/ 下，按时间与模块分目录，含 manifest.tsv 清单）"
    if [ -f "$dir/baseline.txt" ]; then
      echo "基线：已保存（baseline.txt，第一次配置完成时的状态快照，以后对比磁盘、端口、服务变化）"
    else
      echo "基线：尚未保存（完成一次一条龙验收后会存一份状态快照）"
    fi
    echo ""
  fi
  if [ -n "$dir" ] && [ -s "$dir/history.log" ]; then
    local _hist_total
    _hist_total=$(grep -c . "$dir/history.log" 2>/dev/null || true)
    case "$_hist_total" in ''|*[!0-9]*) _hist_total=0 ;; esac
    echo "变更记录共 ${_hist_total} 条，下面是最新 50 条（旧的在前、新的在后）："
    tail -n 50 "$dir/history.log"
    echo ""
    if [ "${_hist_total:-0}" -gt 50 ] 2>/dev/null; then
      echo "以上是最新 50 条（共 ${_hist_total} 条，时间|模块|动作|详情）；更早的在 $dir/history.log 里。"
    else
      echo "以上是本机真实变更记录（时间|模块|动作|详情）。"
    fi
  else
    echo "尚无变更记录：搭子还没有修改过这台机器，所以没有可恢复的备份。"
    echo "这不代表机器没配置过，只代表搭子还没改过它。"
  fi
  echo ""
  echo "怎么恢复（说明，恢复前还会再确认，不会直接覆盖在线配置）："
  echo "  · 一条龙某一步失败时会自动回滚该步，不用你手动处理。"
  echo "  · 改 SSH/UFW 后有 10 分钟限时自动恢复：验证新登录成功后，在本菜单选 7"
  echo "    由程序取消（不要只停 timer，状态残留会让开机检查误判）；不取消则到时"
  echo "    自动恢复旧配置，防把自己关在门外。状态文件在就按待恢复处理。"
  echo "  · 手动恢复某个配置文件：先看 backups/ 里对应目录的 manifest.tsv，确认原路径和"
  echo "    修改前校验和，对比有没有手改，再把备份文件放回原路径并验证服务。"
  echo "  · 程序本身出问题：先敲 vpsdazi rollback 看上一版本是否可回滚；有登记校验"
  echo "    清单时按提示用安装器 --rollback 回滚，没有上一版本/清单时重跑一行安装修复。"
  echo "    首次从旧版升级、旧版又对不上内置清单时，那一次升级不可自动回滚。"
  echo "    （见恢复指南 docs/recovery-guide.md）。卸载、恢复配置、删备份是三件分开的事。"
  echo ""
  echo "备份分三层：配置恢复、应用恢复（如 3x-ui 数据库）、异地备份。本机副本不是异地容灾，机器坏了本机备份也跟着没。"
  # 备份占用与手动清理（保守版：只提示、手动确认才删，保留最近 10 份，
  # 绝不删最近一份恢复点；不自动清理）
  if [ -n "$dir" ] && [ -d "$dir/backups" ]; then
    local _bcount _bsize
    _bcount=$(find "$dir/backups" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | grep -c . || true)
    _bsize=$(du -sm "$dir/backups" 2>/dev/null | awk '{print $1}')
    echo ""
    echo "配置备份占用：${_bcount:-0} 份，约 ${_bsize:-未知} MB（$dir/backups）"
    if [ "${_bcount:-0}" -gt 20 ] 2>/dev/null || { [ -n "${_bsize:-}" ] && [ "$_bsize" -gt 100 ] 2>/dev/null; }; then
      echo "提示：备份偏多/偏大。搭子不会自动删，你确认后才手动清理旧备份。"
    fi
    if [ "$_readonly" -eq 0 ] && [ -t 0 ] && [ -t 1 ] && [ "${_bcount:-0}" -gt 10 ] 2>/dev/null; then
      local _hist_lock_preheld="${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}"
      ui_prompt '手动清理旧备份吗？只删最旧的、保留最近 10 份（最近一份恢复点绝不删）。[y 清理 / 回车不删]：'
      local _ans; IFS= read -r _ans || _ans=""
      case "$_ans" in
        y|Y)
          if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
            echo "清理备份需要管理员权限：先 sudo -i 再运行。没有删除任何备份。"
          elif declare -F state_mutation_lock >/dev/null 2>&1 && [ -z "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ] && ! state_mutation_lock; then
            echo "另一个 vpsdazi 正在改系统，没有删除任何备份。"
          elif [ -z "${_hist_lock_preheld:-}" ] && declare -F _exec_safety_net_gate >/dev/null 2>&1 && ! _exec_safety_net_gate block; then
            echo "安全网待恢复期间不清理旧备份（可能正是待恢复事务的备份）。没有删除任何备份。"
            if declare -F state_mutation_unlock >/dev/null 2>&1; then state_mutation_unlock; fi
          else
            # 只释放自己本次取得的锁：进入前已持有则不是自己的
            local _lock_owned=0
            [ -z "${_hist_lock_preheld:-}" ] && _lock_owned=1
            # 按 mtime 排序（不用字典序，xui- 前缀会排错）；配置备份与
            # xui 备份分开各保留最近 10 份，绝不删最近一份恢复点
            local _grp _dirs _total _del _i _d
            for _grp in config xui; do
              if [ "$_grp" = xui ]; then
                _dirs=$(find "$dir/backups" -mindepth 1 -maxdepth 1 -type d -name 'xui-*' -printf '%T@\t%p\n' 2>/dev/null | sort -n | cut -f2-)
              else
                _dirs=$(find "$dir/backups" -mindepth 1 -maxdepth 1 -type d ! -name 'xui-*' -printf '%T@\t%p\n' 2>/dev/null | sort -n | cut -f2-)
              fi
              [ -n "$_dirs" ] || continue
              _total=$(printf '%s\n' "$_dirs" | grep -c . || true)
              _del=$((_total - 10)); _i=0
              if [ "$_del" -gt 0 ]; then
                printf '%s\n' "$_dirs" | while IFS= read -r _d; do
                  _i=$((_i + 1)); [ "$_i" -le "$_del" ] || break
                  case "$_d" in "$dir/backups"/*) rm -rf -- "$_d" && echo "已删旧备份：$(basename "$_d")" ;; esac
                done
              fi
            done
            if [ "${_lock_owned:-0}" -eq 1 ] && declare -F state_mutation_unlock >/dev/null 2>&1; then state_mutation_unlock; fi
            echo "清理完成：配置与 xui 备份各保留最近 10 份。"
          fi ;;
        *) echo "没有删除任何备份。" ;;
      esac
    fi
  fi
}

# ---------- 操作记录与恢复（内部函数，首页无此入口） ----------
# ui_history 保留 CLI 只读兼容（vpsdazi history）；菜单版不让人研究
# manifest.tsv：数字看结果/记录/备份/变化，数字选备份，先预览将覆盖什么，
# 危险确认后先备份现状再恢复，恢复后逐文件验证。脱敏报告可导出到状态目录。

ui_hist_sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
  else
    echo ""
  fi
}

# 备份目录列表（每行一个，按 mtime 升序，名字不保证时间序；只列目录）
ui_hist_backup_dirs() {
  local base
  base="$(state_dir)/backups"
  [ -d "$base" ] || return 0
  find "$base" -mindepth 1 -maxdepth 1 -type d -printf '%T@\t%p\n' 2>/dev/null | sort -n -k1,1 | cut -f2-
}

ui_hist_backup_kind() {
  case "$(basename "$1")" in
    xui-*) echo "xui" ;;
    *) if [ -f "$1/manifest.tsv" ]; then echo "config"; else echo "unknown"; fi ;;
  esac
}

ui_hist_backup_label() {
  local name kind
  name=$(basename "$1")
  kind=$(ui_hist_backup_kind "$1")
  case "$kind" in
    xui) echo "3x-ui 备份（数据库+配置+证书，$name）" ;;
    config) echo "配置备份（$name）" ;;
    *) echo "未知备份（$name，搭子无法确认内容，不提供恢复）" ;;
  esac
}

ui_hist_list_backups() {
  echo "== 备份列表 =="
  local dirs n=0 dir
  dirs=$(ui_hist_backup_dirs)
  if [ -z "$dirs" ]; then
    echo "还没有备份。搭子改配置前会自动备份原文件，3x-ui 备份在管理中心菜单 6。"
    echo "说明：本机备份不是异地容灾，机器坏了备份也跟着没。"
    return 0
  fi
  local total
  total=$(printf '%s\n' "$dirs" | grep -c . || true)
  echo "结论：共 $total 份备份，下面只列最近 10 份（新的在后）；更早的 $((total > 10 ? total - 10 : 0)) 份不在这里刷屏。"
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    n=$((n + 1))
    [ "$n" -le $((total - 10)) ] && continue
    echo "  $n $(ui_hist_backup_label "$dir")"
  done <<EOF
$dirs
EOF
  echo "恢复选菜单 5，再按数字选备份；恢复前会先预览将覆盖什么。"
  echo "说明：本机备份不是异地容灾，重要数据另拷一份到别处（注意敏感）。"
}

ui_hist_last_init() {
  echo "== 上次一条龙结果 =="
  local dir base_file finish
  dir=$(state_dir)
  base_file="$dir/baseline.txt"
  if [ -f "$base_file" ]; then
    local saved os_pretty ssh_ports fw bbr swap_mb failed
    saved=$(sed -n 's/^saved_at=//p' "$base_file" | head -n1)
    os_pretty=$(sed -n 's/^D_OS_PRETTY=//p' "$base_file" | head -n1)
    ssh_ports=$(sed -n 's/^D_SSH_PORTS=//p' "$base_file" | head -n1)
    fw=$(sed -n 's/^D_FW=//p' "$base_file" | head -n1)
    bbr=$(sed -n 's/^D_BBR=//p' "$base_file" | head -n1)
    swap_mb=$(sed -n 's/^D_SWAP_MB=//p' "$base_file" | head -n1)
    failed=$(sed -n 's/^D_FAILED_SERVICES=//p' "$base_file" | head -n1)
    echo "基线保存时间：${saved:-无法确认}（一条龙验收后保存的状态快照）"
    echo "当时状态：系统 ${os_pretty:-无法确认}｜SSH 端口 ${ssh_ports:-无法确认}｜防火墙 ${fw:-无法确认}｜拥塞控制 ${bbr:-无法确认}｜Swap ${swap_mb:-无法确认} MB｜失败服务 ${failed:-无法确认} 个"
  else
    echo "还没有一条龙基线：没跑完过一条龙，或基线保存失败。先选首页 1 跑一条龙验收。"
  fi
  if [ -f "$dir/history.log" ]; then
    finish=$(grep '|oneclick|finish|' "$dir/history.log" | tail -n1)
    if [ -n "$finish" ]; then
      echo "最近一次一条龙结束记录：$finish"
    else
      echo "变更记录里还没有一条龙结束记录。"
    fi
  else
    echo "尚无变更记录：搭子还没有修改过这台机器。"
  fi
  echo "想看和现在差了什么，选菜单 4 配置变化；想退回，选菜单 5 选备份恢复；"
  echo "想退回本次优化的配置，选菜单 8「恢复本次优化配置」。"
  # 交接单（机器档案）：一条龙结束生成的一屏档案，存 handover.txt
  if [ -f "$dir/handover.txt" ]; then
    echo ""
    echo "-- 机器档案（交接单，$dir/handover.txt）--"
    # 交接单是生成时刻快照：安全网自动恢复等会让 SSH 端口在生成后
    # 变化（7.0.0 真机恢复后仍展示旧双端口）。展示时与当前检测
    # 端口比对，不一致先标注过期，旧端口/登录命令不作现行依据。
    local _ho_ports _cur_ports
    _ho_ports=$(sed -n 's/^SSH 端口：//p' "$dir/handover.txt" | head -n1 | tr -d ' \r')
    _cur_ports="${D_SSH_PORTS:-unknown}"
    case "$_ho_ports" in ''|unknown|*[!0-9,]*) _ho_ports="" ;; esac
    case "$_cur_ports" in ''|unknown|*[!0-9,]*) _cur_ports="" ;; esac
    if [ -n "$_ho_ports" ] && [ -n "$_cur_ports" ] && [ "$_ho_ports" != "$_cur_ports" ]; then
      echo "提醒：交接单可能已过期：生成时 SSH 端口 $_ho_ports，现在 $_cur_ports。下面旧端口与登录命令可能已失效，以现在实际端口为准，不要照旧端口登录；重跑一条龙会重新生成交接单。"
    fi
    cat "$dir/handover.txt"
  else
    echo "交接单：还没有（跑完一次一条龙后自动生成，存 $dir/handover.txt）。"
  fi
  if [ -d "$dir/snapshots" ]; then
    local _snap_n
    _snap_n=$(find "$dir/snapshots" -mindepth 1 -maxdepth 1 -type d ! -name '.tmp.*' 2>/dev/null | grep -c . || true)
    echo "优化前快照：共 ${_snap_n:-0} 份（$dir/snapshots，菜单 8「恢复本次优化配置」可退回；apt 升级的包不退回）。"
  fi
}

# 快照回滚入口：列快照、数字选、exec 层验完整+预览+危险确认+恢复验证。
# 只恢复搭子改过的配置类，不卸载包、不删数据（exec_snapshot_restore 把关）。
ui_hist_snapshot_rollback() {
  echo "== 恢复本次优化配置（退回优化前）=="
  if ! declare -F exec_snapshot_restore >/dev/null 2>&1 \
     || ! declare -F _exec_snapshot_dirs >/dev/null 2>&1; then
    echo "内部错误：快照恢复函数不存在，没有恢复任何文件。" >&2
    return 1
  fi
  local dirs n=0 dir choice
  dirs=$(_exec_snapshot_dirs)
  if [ -z "$dirs" ]; then
    echo "还没有优化前快照。跑一次一条龙会在改动前自动拍一份，之后这里能一键退回。"
    return 0
  fi
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    n=$((n + 1))
    ui_option "$n" "快照 $(basename "$dir")（拍于 $(_exec_snapshot_meta "$dir" created_at)，模式 $(_exec_snapshot_meta "$dir" mode)，当时 SSH 端口 $(_exec_snapshot_meta "$dir" ssh_ports)）" '' plain
  done <<EOF
$dirs
EOF
  ui_option 0 '返回（不恢复）' '' plain
  echo "说明：只恢复搭子改过的配置（SSH/防火墙/Fail2ban/时区/日志上限/自动更新等），不卸载包、不删数据、不动密钥。"
  echo "恢复前会先验快照完整、备份现状；SSH 恢复后验语法和监听，失败自动退回现状，不会把你关在门外。"
  ui_prompt '输入数字选快照：'
  if ! IFS= read -r choice; then echo ""; return 0; fi
  case "$choice" in
    0|"") echo "已返回，没有恢复。"; return 0 ;;
    *[!0-9]*) echo "没看懂「$choice」，没有恢复。" >&2; return 2 ;;
  esac
  if [ "$choice" -lt 1 ] || [ "$choice" -gt "$n" ]; then
    echo "编号超出范围（1-$n），没有恢复。" >&2
    return 2
  fi
  dir=$(printf '%s\n' "$dirs" | sed -n "${choice}p")
  echo "你选了：快照 $(basename "$dir")"
  exec_snapshot_restore "$dir"
}

ui_hist_history() {
  echo "== 历史记录（最近 30 条）=="
  local f
  f="$(state_dir)/history.log"
  if [ ! -s "$f" ]; then
    echo "尚无变更记录：搭子还没有修改过这台机器，所以没有可恢复的备份。"
    return 0
  fi
  tail -n 30 "$f" | while IFS='|' read -r when module action detail; do
    echo "  $when｜$module｜$action｜$detail"
  done
  echo "说明：这是搭子自己的真实记录；你手动改的配置不在这里，菜单 4 能看出受管文件是否被手改。"
}

ui_hist_changes() {
  echo "== 配置变化 =="
  local dir managed
  dir=$(state_dir)
  managed="$dir/managed.tsv"
  echo "-- 搭子改过的文件（和当前内容对比）--"
  if [ -s "$managed" ]; then
    local when path before after module target cur state
    while IFS="$(printf '\t')" read -r when path before after module; do
      [ -n "${path:-}" ] || continue
      target=$(ui_hist_target "$path")
      if [ ! -f "$target" ]; then
        state="当前不存在（可能被删或移走）"
      else
        cur=$(ui_hist_sha "$target")
        if [ -n "$cur" ] && [ "$cur" = "$after" ]; then
          state="与搭子写入后一致，没被手改"
        elif [ -n "$cur" ] && [ "$cur" = "$before" ]; then
          state="已回到修改前内容"
        else
          state="与搭子写入后不一致，可能被手改过，恢复前先看清"
        fi
      fi
      echo "  $when｜$module｜$path｜$state"
    done <<EOF
$(awk -F'\t' 'NF>=2 {line[$2]=$0; ord[$2]=NR} END {for (k in line) print ord[k] "\t" line[k]}' "$managed" | sort -n | cut -f2-)
EOF
  else
    echo "  暂无受管文件记录。"
  fi
  echo "-- 基线与现在对比 --"
  if [ -f "$dir/baseline.txt" ]; then
    detect_collect
    local key label base_val cur_val diffs=0
    for key in D_OS_PRETTY D_SSH_PORTS D_FW D_BBR D_SWAP_MB D_TIMEZONE D_FAILED_SERVICES D_LISTENERS; do
      case "$key" in
        D_OS_PRETTY) label="系统" ;; D_SSH_PORTS) label="SSH 端口" ;;
        D_FW) label="防火墙" ;; D_BBR) label="拥塞控制" ;;
        D_SWAP_MB) label="Swap MB" ;; D_TIMEZONE) label="时区" ;;
        D_FAILED_SERVICES) label="失败服务数" ;; D_LISTENERS) label="监听端口" ;;
        *) label="$key" ;;
      esac
      base_val=$(sed -n "s/^${key}=//p" "$dir/baseline.txt" | head -n1)
      cur_val="${!key:-unknown}"
      if [ "$base_val" != "$cur_val" ]; then
        echo "  $label：基线 ${base_val:-无法确认} → 现在 $cur_val"
        diffs=$((diffs + 1))
      fi
    done
    [ "$diffs" -eq 0 ] && echo "  对比的几项和基线一致，没有变化。"
  else
    echo "  还没有基线，无法对比。跑完一条龙验收后会保存基线。"
  fi
}

# 恢复目标实际路径：测试模式加 SYSROOT 前缀（已带前缀不重复加）
ui_hist_target() {
  local path="$1"
  if [ "${VPSDAZI_TEST_MODE:-}" = "1" ]; then
    case "${VPSDAZI_SYSROOT:-}" in
      /*)
        case "$path" in
          "${VPSDAZI_SYSROOT%/}"|"${VPSDAZI_SYSROOT%/}"/*) printf '%s\n' "$path" ;;
          *) printf '%s%s\n' "${VPSDAZI_SYSROOT%/}" "$path" ;;
        esac
        return 0 ;;
    esac
  fi
  printf '%s\n' "$path"
}

# 历史单文件恢复高风险分类（预览与执行共用同一名单，防两处漂移）：
# 敏感系统文件 + SSH/UFW 入口文件。入口文件直接覆盖只验 sha、不走
# 安全网，写错就失联；必须走受保护路径（一条龙对应步/快照恢复，
# 挂安全网+新连接验证）。返回 0=禁止普通覆盖。
ui_hist_restore_blocked_path() { # orig
  case "$1" in
    /etc/shadow|/etc/gshadow|/etc/passwd|/etc/sudoers|/etc/sudoers.d/*|*/authorized_keys|/var/lib/vpsdazi/*|/usr/local/bin/vpsdazi) return 0 ;;
    /etc/ssh|/etc/ssh/*) return 0 ;;
    /etc/systemd/system/ssh.socket|/etc/systemd/system/sshd.socket|/etc/systemd/system/ssh.service|/etc/systemd/system/sshd.service) return 0 ;;
    /etc/systemd/system/ssh.socket.d/*|/etc/systemd/system/sshd.socket.d/*|/etc/systemd/system/ssh.service.d/*|/etc/systemd/system/sshd.service.d/*) return 0 ;;
    /etc/ufw|/etc/ufw/*|/etc/default/ufw) return 0 ;;
    /etc/fail2ban|/etc/fail2ban/*|/etc/fstab) return 0 ;;
  esac
  return 1
}
ui_hist_restore_entry_path() { # orig：SSH/UFW/Fail2ban 入口类（文案区分）
  case "$1" in
    /etc/ssh|/etc/ssh/*|/etc/ufw|/etc/ufw/*|/etc/default/ufw) return 0 ;;
    /etc/fail2ban|/etc/fail2ban/*) return 0 ;;
    /etc/systemd/system/ssh.socket|/etc/systemd/system/sshd.socket|/etc/systemd/system/ssh.service|/etc/systemd/system/sshd.service) return 0 ;;
    /etc/systemd/system/ssh.socket.d/*|/etc/systemd/system/sshd.socket.d/*|/etc/systemd/system/ssh.service.d/*|/etc/systemd/system/sshd.service.d/*) return 0 ;;
  esac
  return 1
}

# 预览一份配置备份将覆盖什么，并验证备份文件完整性；不完整返回 1 禁止恢复
ui_hist_preview_config() {
  local dir="$1" manifest="$1/manifest.tsv"
  echo "恢复预览：将用这份备份覆盖下面文件（当前内容会先自动备份，可再退回）"
  if [ ! -f "$manifest" ]; then
    echo "这份备份没有清单，无法确认会覆盖什么，已禁止恢复。" >&2
    return 1
  fi
  local orig _dest sha when target backup_file cur ok=1
  while IFS="$(printf '\t')" read -r orig _dest sha when; do
    [ -n "${orig:-}" ] || continue
    case "$orig" in
      /*) ;;
      *) echo "  清单里有非绝对路径 $orig，无法确认，已禁止恢复。" >&2; ok=0; continue ;;
    esac
    case "$orig" in
      */../*|*/..|/|*//*|*/./*) echo "  清单路径不安全 $orig，已禁止恢复。" >&2; ok=0; continue ;;
    esac
    if ui_hist_restore_blocked_path "$orig"; then
      if ui_hist_restore_entry_path "$orig"; then
        echo "  清单目标是 SSH/UFW/Fail2ban 高风险入口文件 $orig，禁止普通覆盖（不走安全网写错会失联），已禁止恢复；请走受保护路径：一条龙对应步或快照恢复（挂安全网+新连接验证）。" >&2
      else
        echo "  清单目标是敏感系统文件 $orig，已禁止自动恢复，请人工处理。" >&2
      fi
      ok=0; continue
    fi
    # 不信任 manifest 的 dest 列（可被篡改指向任意文件）：源固定推导
    backup_file="$dir$orig"
    if [ -L "$backup_file" ]; then
      echo "  $orig ← 备份源是符号链接，无法确认真实内容，已禁止恢复。" >&2; ok=0; continue
    fi
    target=$(ui_hist_target "$orig")
    if [ ! -f "$backup_file" ]; then
      echo "  $orig ← 备份文件缺失，无法恢复这一项。" >&2
      ok=0
      continue
    fi
    if ! printf '%s' "${sha:-}" | grep -Eq '^[0-9a-f]{64}$'; then
      echo "  $orig ← 清单校验和缺失或不合法，完整性无法确认，已禁止恢复。" >&2; ok=0; continue
    fi
    if [ -n "${sha:-}" ]; then
      cur=$(ui_hist_sha "$backup_file")
      if [ -z "$cur" ]; then
        echo "  $orig ← 本机没有校验和工具，备份完整性无法确认。" >&2
        ok=0
        continue
      elif [ "$cur" != "$sha" ]; then
        echo "  $orig ← 备份校验和对不上（可能损坏或被改过），已禁止恢复。" >&2
        ok=0
        continue
      fi
    fi
    if [ -f "$target" ]; then
      cur=$(ui_hist_sha "$target")
      if [ -n "$cur" ] && [ "$cur" = "$sha" ]; then
        echo "  $orig（当前内容与备份相同，恢复等于没变）"
      else
        echo "  $orig（当前内容将被备份内容覆盖；备份时间 ${when:-无法确认}）"
      fi
    else
      echo "  $orig（当前不存在，恢复会新建这个文件）"
    fi
  done < "$manifest"
  [ "$ok" -eq 1 ]
}

ui_hist_restore_config() {
  # 恢复覆盖系统配置：与一条龙/工具箱同一把修改锁，防并发写冲突；
  # 安全网待恢复时阻断叠加（只读阻断版，不在此取消）。
  local _owned=0 _rc
  if declare -F state_mutation_lock >/dev/null 2>&1 && [ -z "${_MUTATION_LOCK_FD:-}${_MUTATION_LOCK_DIR:-}" ]; then
    state_mutation_lock || return 1
    _owned=1
    if declare -F _exec_safety_net_gate >/dev/null 2>&1 && ! _exec_safety_net_gate block; then
      state_mutation_unlock
      return 2
    fi
  fi
  _ui_hist_restore_config_locked "$@"; _rc=$?
  [ "$_owned" -eq 0 ] || state_mutation_unlock
  return "$_rc"
}
_ui_hist_restore_config_locked() {
  local dir="$1" manifest="$1/manifest.tsv"
  ui_hist_preview_config "$dir" || return 1
  if [ ! -t 0 ]; then
    echo "恢复需要交互终端危险确认；当前不是交互终端，只做了预览，没有覆盖任何文件。" >&2
    return 2
  fi
  if [ "${VPSDAZI_TEST_MODE:-}" != "1" ] && [ "$(id -u 2>/dev/null || echo 1000)" != "0" ]; then
    echo "恢复系统配置需要管理员权限：用 root 装到 /usr/local 后先 sudo -i 切管理员，再运行 vpsdazi（不要 sudo 家目录脚本）。没有覆盖任何文件。" >&2
    return 2
  fi
  if ! declare -F confirm_danger >/dev/null 2>&1; then
    echo "内部错误：危险确认函数不存在，没有覆盖任何文件。" >&2
    return 1
  fi
  if ! confirm_danger "确认恢复这份备份吗？会先备份当前文件，再覆盖上面列出的文件。"; then
    echo "已取消恢复，没有覆盖任何文件。"
    return 2
  fi
  # 先备份现状，备不下来就不恢复
  local -a targets=() backups=() pres=() shas=()
  local orig _dest sha when target backup_file pre
  while IFS="$(printf '\t')" read -r orig _dest sha when; do
    [ -n "${orig:-}" ] || continue
    # 执行前完整复验（防预览后 manifest 被换）：同预览口径
    case "$orig" in
      /*) ;;
      *) echo "清单里有非绝对路径 $orig，已停止恢复。" >&2; return 1 ;;
    esac
    case "$orig" in
      */../*|*/..|/|*//*|*/./*)
        echo "清单路径不安全 $orig，已停止恢复。" >&2; return 1 ;;
    esac
    if ui_hist_restore_blocked_path "$orig"; then
      if ui_hist_restore_entry_path "$orig"; then
        echo "清单目标是 SSH/UFW/Fail2ban 高风险入口文件 $orig，禁止普通覆盖，已停止恢复；请走受保护路径（一条龙对应步/快照恢复）。" >&2
      else
        echo "清单目标是敏感系统文件 $orig，已停止恢复。" >&2
      fi
      return 1
    fi
    printf '%s' "${sha:-}" | grep -Eq '^[0-9a-f]{64}$' || { echo "清单校验和不合法 $orig，已停止恢复。" >&2; return 1; }
    backup_file="$dir$orig"
    [ -L "$backup_file" ] && { echo "备份源是符号链接 $orig，已停止恢复。" >&2; return 1; }
    [ "$(ui_hist_sha "$backup_file")" = "$sha" ] || { echo "备份校验和对不上 $orig，已停止恢复。" >&2; return 1; }
    target=$(ui_hist_target "$orig")
    if [ -f "$target" ]; then
      pre=$(backup_file "$target" "pre-restore") || pre=""
      if [ -z "$pre" ] || [ "$pre" = "none" ] || [ ! -f "$pre" ]; then
        echo "现状备份失败：$target，已停止恢复，没有覆盖任何文件。" >&2
        return 1
      fi
      echo "现状已备份：$target → $pre"
    else
      pre="none"
      echo "现状无此文件（恢复将新建）：$target"
    fi
    targets+=("$target"); backups+=("$backup_file"); pres+=("$pre"); shas+=("${sha:-}")
  done < "$manifest"
  # 逐文件覆盖并验证；失败尝试退回现状备份
  local i tmp mode cur restore_ok=1
  for i in "${!targets[@]}"; do
    target="${targets[$i]}"; backup_file="${backups[$i]}"
    mkdir -p "$(dirname "$target")" || { restore_ok=0; break; }
    tmp=$(mktemp "$(dirname "$target")/.vpsdazi-restore.XXXXXX") || { restore_ok=0; break; }
    if ! cp -a "$backup_file" "$tmp" 2>/dev/null; then
      rm -f "$tmp"; restore_ok=0; break
    fi
    mode=$(stat -c '%a' "$backup_file" 2>/dev/null || stat -f '%Lp' "$backup_file" 2>/dev/null || echo "")
    [ -n "$mode" ] && chmod "$mode" "$tmp" 2>/dev/null
    if ! mv "$tmp" "$target"; then
      rm -f "$tmp"; restore_ok=0; break
    fi
    cur=$(ui_hist_sha "$target")
    if [ -n "${shas[$i]}" ] && [ "${shas[$i]}" != "none" ] && [ "$cur" != "${shas[$i]}" ]; then
      echo "恢复后验证失败：$target 校验和与备份不一致。" >&2
      restore_ok=0; break
    fi
    echo "已恢复并验证：$target"
  done
  if [ "$restore_ok" -ne 1 ]; then
    echo "恢复未全部成功，尝试退回恢复前的现状备份……" >&2
    local rb_state="failed-rolled-back-verified" rb_tmp
    for i in "${!targets[@]}"; do
      target="${targets[$i]}"; pre="${pres[$i]}"
      if [ "$pre" = "none" ]; then
        if rm -f "$target" 2>/dev/null && [ ! -e "$target" ]; then
          echo "回滚已验证（已删除新建）：$target"
        else
          echo "回滚未完成：无法删除 $target" >&2; rb_state="failed-rollback-incomplete"
        fi
      elif [ -f "$pre" ]; then
        rb_tmp=$(mktemp "$(dirname "$target")/.vpsdazi-rollback.XXXXXX" 2>/dev/null) || rb_tmp=""
        if [ -n "$rb_tmp" ] && cp -a "$pre" "$rb_tmp" 2>/dev/null && mv "$rb_tmp" "$target" 2>/dev/null; then
          if cmp -s "$pre" "$target"; then
            echo "回滚已验证：$target"
          else
            echo "回滚未验证：$target 与现状备份不一致" >&2
            [ "$rb_state" = "failed-rolled-back-verified" ] && rb_state="failed-rollback-unverified"
          fi
        else
          [ -n "$rb_tmp" ] && rm -f "$rb_tmp"
          echo "回滚未完成：无法还原 $target" >&2; rb_state="failed-rollback-incomplete"
        fi
      else
        echo "回滚未完成：现状备份缺失 $pre" >&2; rb_state="failed-rollback-incomplete"
      fi
    done
    case "$rb_state" in
      failed-rolled-back-verified) echo "已退回现状并逐文件验证通过；现状备份保留在状态目录 backups 里。" ;;
      failed-rollback-unverified) echo "已尝试退回，但有文件未验证一致，不要当已恢复；现状备份保留着，请人工核对。" >&2 ;;
      *) echo "回滚未完成，有文件没退回去；现状备份保留着，请人工处理，不要当已恢复。" >&2 ;;
    esac
    if declare -F history_append >/dev/null 2>&1; then
      history_append restore "$rb_state" "$dir" || true
    fi
    return 1
  fi
  echo "恢复完成并逐文件验证通过。现状备份保留着，确认无误前不要删。"
  echo "提醒：配置文件恢复了，相关服务可能要重启才生效；搭子不自动重启未知业务，"
  echo "请按服务逐个确认（SSH 配置先另开终端验证能登录，再关当前会话）。"
  if declare -F history_append >/dev/null 2>&1; then
    history_append restore ok "$dir" || true
  fi
  return 0
}

ui_hist_restore_pick() {
  echo "== 选备份恢复 =="
  local dirs n=0 dir choice
  dirs=$(ui_hist_backup_dirs)
  if [ -z "$dirs" ]; then
    echo "还没有备份可恢复。搭子改配置前会自动备份，3x-ui 备份在管理中心菜单 6。"
    return 0
  fi
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    n=$((n + 1))
    ui_option "$n" "$(ui_hist_backup_label "$dir")" '' plain
  done <<EOF
$dirs
EOF
  ui_option 0 '返回（不恢复）' '' plain
  ui_prompt '输入数字选备份：'
  if ! IFS= read -r choice; then echo ""; return 0; fi
  case "$choice" in
    0|"") echo "已返回，没有恢复。"; return 0 ;;
    *[!0-9]*) echo "没看懂「$choice」，没有恢复。" >&2; return 2 ;;
  esac
  if [ "$choice" -lt 1 ] || [ "$choice" -gt "$n" ]; then
    echo "编号超出范围（1-$n），没有恢复。" >&2
    return 2
  fi
  dir=$(printf '%s\n' "$dirs" | sed -n "${choice}p")
  echo "你选了：$(ui_hist_backup_label "$dir")"
  case "$(ui_hist_backup_kind "$dir")" in
    config) ui_hist_restore_config "$dir" ;;
    xui)
      if declare -F tool_xui_restore_dir >/dev/null 2>&1; then
        echo "恢复预览：先验证这份 3x-ui 备份完整性，危险确认后先备份现状再恢复。"
        tool_xui_restore_dir "$dir"
      else
        echo "内部错误：3x-ui 恢复函数不存在，没有恢复。" >&2
        return 1
      fi ;;
    *) echo "这份备份内容无法确认，搭子不提供恢复。没有覆盖任何文件。" >&2; return 2 ;;
  esac
}

ui_hist_export_report() {
  echo "== 导出脱敏报告 =="
  local dir file
  if declare -F state_ensure_dir >/dev/null 2>&1; then
    dir=$(state_ensure_dir) || dir=$(state_dir)
  else
    dir=$(state_dir)
    mkdir -p "$dir" || { echo "建状态目录失败，无法导出。" >&2; return 1; }
  fi
  file="$dir/report-$(date +%Y%m%d-%H%M%S).txt"
  if ! ui_report > "$file"; then
    echo "导出失败，没有生成报告文件。" >&2
    return 1
  fi
  chmod 600 "$file" 2>/dev/null || true
  cat "$file"
  echo ""
  echo "已导出脱敏报告：$file（只含允许字段，不含密码、私钥、令牌、订阅链接）。"
  echo "求助时把这个文件内容和你的问题一起发；不要另外贴敏感信息。"
}

ui_hist_ssh_restore() {
  echo "== 限时自动恢复状态（SSH 与 UFW 安全网）=="
  local f unit module armed deadline now remain any=0 ans="" rc label
  for f in "$(state_dir)"/ssh-restore*.state "$(state_dir)/ufw-disable.state" "$(state_dir)/ufw-ipv6-guard.state"; do
    [ -f "$f" ] || [ -L "$f" ] || continue
    any=1
    unit=$(sed -n 's/^unit=//p' "$f" 2>/dev/null | head -n1)
    module=$(sed -n 's/^module=//p' "$f" 2>/dev/null | head -n1)
    armed=$(sed -n 's/^armed_at=//p' "$f" 2>/dev/null | head -n1)
    deadline=$(sed -n 's/^deadline_epoch=//p' "$f" 2>/dev/null | head -n1)
    now=$(date +%s); remain="无法确认"
    case "$deadline" in ''|*[!0-9]*) ;; *)
      if [ "$now" -ge "$deadline" ]; then remain="已过恢复时刻，可能已自动恢复或正在恢复"
      else remain="待自动恢复"; fi ;;
    esac
    case "$f" in
      */ufw-disable.state) label="UFW 自动关闭" ;;
      */ufw-ipv6-guard.state) label="UFW IPV6 切换保护" ;;
      *) label="SSH 自动恢复" ;;
    esac
    echo "$label｜模块：${module:-无法确认}｜启动：${armed:-无法确认}｜状态：$remain｜定时器：${unit:-无法确认}.timer（状态文件 $f）"
    if [ -n "$unit" ] && command -v systemctl >/dev/null 2>&1; then
      echo "定时器实际状态：$(ui_zh_value "$(systemctl is-active "${unit}.timer" 2>/dev/null | head -n1)")；恢复 service 状态：$(ui_zh_value "$(systemctl is-active "${unit}.service" 2>/dev/null | head -n1)")"
    fi
    # 自动恢复已执行完的残留状态先复检清理：证明回滚完成才清，
    # 不是凭旧端口登录提交迁移。复检不过明说原因、继续保留。
    if declare -F _exec_safety_stale_reverify_clear >/dev/null 2>&1 \
       && _exec_safety_stale_reverify_clear "$f"; then
      continue
    fi
    # Legacy state stores the rollback ports, not the intended committed target.
    # A fresh login to the OLD port cannot authorize committing a pending migration.
    if [ "$module" = ufw-ipv6 ]; then
      echo "这是 IPV6 切换保护：到点自动把 UFW 恢复到切换前状态，不能凭登录证据提前取消。等它自动恢复完成后再继续；不要单独停止 timer。"
      continue
    fi
    if [ "$module" = ssh-port ] || [ "$module" = ssh-port-close ]; then
      echo "端口迁移事务尚未结束，当前记录不能证明最终目标入口。自动恢复完成复检未通过（${_EXEC_SAFETY_STALE_REASON:-原因无法确认}），保留自动恢复；等恢复完成并复检通过后重新迁移。"
      continue
    fi
    echo "取消前必须重新验证独立登录。当前窗口保持打开。"
    if ! declare -F _exec_ssh_snapshot_peers >/dev/null || ! declare -F _exec_ssh_second_conn_evidence >/dev/null; then
      echo "缺少验证入口，保留自动恢复。"; continue
    fi
    local ports auth=any
    ports=$(_exec_ssh_ports_known)
    [ -n "$ports" ] || { echo "SSH 入口无法确认，保留自动恢复。"; continue; }
    [ "$(_d D_SSH_PASSWORD unknown)" != no ] || auth=publickey
    _exec_ssh_snapshot_peers "$ports"
    _exec_ssh_login_guide "$ports" "$([ "$auth" = publickey ] && echo key || echo any)"
    ui_prompt '新连接登录后输入 1 请求检查（回车=保留）：'
    IFS= read -r ans || ans=""
    if [ "$ans" = "1" ]; then
      if [ "$(_exec_ssh_second_conn_evidence "$ports" "$auth" "$(_exec_target_user)")" != yes ]; then
        echo "新连接证据不足，保留自动恢复。"; continue
      fi
      if declare -F _exec_safety_cancel_state >/dev/null 2>&1; then
        _exec_safety_cancel_state "$f"; rc=$?
        case "$rc" in
          0) echo "这一网自动恢复已取消并验证 timer 与恢复 service 都未执行，状态文件、触发标记与开机检查已清理，新配置保留。" ;;
          2) echo "这一网已经触发或正在恢复，取消来不及，状态文件保留。不要关当前窗口，先确认还能登录，恢复结果看 vpsdazi doctor。" >&2 ;;
          *) echo "取消失败或验证未通过（timer/service 状态读不到也算未验证），状态文件保留，不要叠加新改动。确认能登录后重进本页重试，或等自动恢复后核对配置。" >&2 ;;
        esac
      else
        echo "内部错误：统一取消入口不存在，没有取消，状态文件保留。" >&2
      fi
    else
      echo "保留这一网自动恢复。"
    fi
  done
  [ "$any" -eq 1 ] || echo "当前没有待触发的自动恢复（没有改 SSH/UFW，或已取消/已触发并清理）。"
}

ui_history_menu() {
  # history 入口不经首页，D_* 检测变量为空：选 7 取消安全网要靠
  # D_SSH_PORTS/D_SSH_PASSWORD 判定入口，不先检测会永远报「SSH 入口
  # 无法确认」取消不了（真机实测）。进菜单先只读检测一次。
  if declare -F detect_collect >/dev/null 2>&1; then detect_collect >/dev/null 2>&1 || true; fi
  local choice rc
  while true; do
    echo "== 操作记录与恢复 =="
    ui_option 1 '看上次一条龙结果（交接单）' '' plain
    ui_option 2 '历史记录' '' plain
    ui_option 3 '备份列表' '' plain
    ui_option 4 '配置变化（改过什么、和基线差在哪）' '' plain
    ui_option 5 '选备份恢复（先预览将覆盖什么，危险确认+先备份现状）' danger plain
    ui_option 6 '导出脱敏报告（求助用，不含密码私钥）' '' plain
    ui_option 7 '自动恢复状态（查看/取消 SSH 与 UFW 限时恢复）' '' plain
    ui_option 8 '恢复本次优化配置（退回优化前，先预览+危险确认）' danger plain
    ui_option 0 '返回' '' plain
    # 空回车静默重问（与首页/工具箱/命令合集一致），不返回不刷提醒
    while true; do
      ui_prompt '请选择 [0-8]：'
      if ! IFS= read -r choice; then echo ""; return 0; fi
      [ -n "$choice" ] && break
    done
    rc=0
    case "$choice" in
      0) return 0 ;;
      1) if declare -F detect_collect >/dev/null 2>&1; then detect_collect >/dev/null 2>&1 || true; fi
         ui_hist_last_init || rc=$? ;;
      2) ui_hist_history || rc=$? ;;
      3) ui_hist_list_backups || rc=$? ;;
      4) ui_hist_changes || rc=$? ;;
      5) ui_hist_restore_pick || rc=$? ;;
      6) ui_hist_export_report || rc=$? ;;
      7) if declare -F detect_collect >/dev/null 2>&1; then detect_collect >/dev/null 2>&1 || true; fi
         ui_hist_ssh_restore || rc=$? ;;
      8) ui_hist_snapshot_rollback || rc=$? ;;
      *) echo "没看懂「$choice」，输入 1-8 选择，0 返回。" ;;
    esac
    : "$rc" # 子项失败已在上面说明，菜单继续，不退出
    echo ""
  done
}

# 服务与端口视图（只读）：本机监听 ≠ 防火墙允许 ≠ 公网真实可达
ui_ports() {
  detect_collect
  echo "== 服务与端口视图（只读）=="
  echo "先说清：本机监听不等于防火墙放行，更不等于公网一定能连上。外部可达性不扫描、不猜，标未知。"
  echo ""
  echo "SSH：本机监听端口 $(ui_zh_value "${D_SSH_PORTS:-unknown}")（证据 $(ui_zh_ssh_confidence "${D_SSH_PORTS_CONFIDENCE:-unknown}")）｜防火墙 $(ui_zh_value "${D_FW:-unknown}")，规则 $(ui_zh_value "${D_FW_RULES:-unknown}") 条，入站默认 $(ui_zh_value "${D_FW_DEFAULT_IN:-unknown}")｜外部可达 未知（需从你电脑实际连接验证）"
  echo "IPv6：全局地址 $(ui_zh_yes_no "${D_IPV6_GLOBAL:-unknown}")，默认路由 $(ui_zh_yes_no "${D_IPV6_ROUTE:-unknown}")（IPv4 能通不代表 IPv6 能通）"
  echo ""
  echo "-- 本机监听详情（协议 地址:端口 进程）--"
  local detail="${D_LISTENER_DETAIL:-}"
  if [ -n "$detail" ] && [ "$detail" != "unknown" ]; then
    local line proto addr proc rest note
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      IFS=$' \t' read -r proto addr proc rest <<<"$line"
      proc="${proc:-unknown}"
      note=""
      case "$proc" in
        *x-ui*) note=" ← 面板候选（x-ui 进程，管理入口，优先确认来源限制）" ;;
        *xray*) note=" ← 业务端口（xray 进程，与面板端口分开看）" ;;
        unknown) note=" ← 进程无法识别（可能需要 root 才能看到进程名）" ;;
      esac
      echo "  ${proto:-?} ${addr:-?} ${proc}${note}"
    done <<EOF
$detail
EOF
  else
    echo "  拿不到进程关联的监听详情（可能需要 root，或系统工具缺失）。本机监听端口：$(ui_zh_value "${D_LISTENERS:-unknown}")"
    echo "  进程看不到时不猜哪个是面板、哪个是业务端口。"
  fi
  echo "无法识别进程的监听端口：$(ui_zh_value "${D_UNKNOWN_LISTENERS:-unknown}")（有的话先确认是什么业务，再动防火墙）"
  echo ""
  echo "-- Docker 发布端口（单列）--"
  case "${D_DOCKER_PUBLISHED:-unknown}" in
    none) echo "  无容器发布端口（或没有 Docker）。" ;;
    unknown) echo "  无法确认（Docker 不在、无权限或查询失败），不等于没有发布。" ;;
    *)
      echo "  发布：${D_DOCKER_PUBLISHED}"
      echo "  提醒：Docker 发布端口可能绕过 UFW 常规规则，UFW 显示拒绝也可能实际对外。"
      echo "  看绑定地址：127.0.0.1 是仅本机，0.0.0.0 是对外监听。"
      ;;
  esac
  echo ""
  echo "已有业务检测：3x-ui $(ui_zh_yes_no "${D_HAS_3XUI:-unknown}")，Docker $(ui_zh_yes_no "${D_HAS_DOCKER:-unknown}")，Nginx $(ui_zh_yes_no "${D_HAS_NGINX:-unknown}")"
  echo "结论：以上是本机证据；端口开着但防火墙或云安全组没放行，外部照样打不开，云安全组在本机看不到。"
  echo "下一步：要验证公网可达，从你自己的电脑实际连接一次，不要对服务器做全端口扫描。"
}

# 脱敏诊断报告：允许字段清单，默认不含密码/私钥/令牌/订阅/完整配置。
# 新增字段只加非敏感的状态项；监听详情、Docker 发布地址等不进报告。
ui_report() {
  detect_collect
  local docker_pub="无法确认"
  case "${D_DOCKER_PUBLISHED:-unknown}" in
    none) docker_pub="无" ;;
    unknown) docker_pub="无法确认" ;;
    *) docker_pub="有（详情不进脱敏报告）" ;;
  esac
  echo "VPS 搭子 · 脱敏诊断报告（vpsdazi $(ui_version)）"
  echo "（只含下面允许字段；不含密码、私钥、令牌、订阅链接和完整配置，可复制去论坛求助）"
  echo ""
  echo "系统：${D_OS_PRETTY:-未知}，架构 $(ui_zh_value "${D_ARCH:-unknown}")，虚拟化 $(ui_zh_value "${D_VIRT:-unknown}")"
  echo "资源：$(ui_zh_value "${D_CPU:-unknown}") 核，内存 $(ui_zh_value "${D_MEM_MB:-unknown}") MB，Swap $(ui_zh_value "${D_SWAP_MB:-unknown}") MB（$(ui_zh_value "${D_SWAP_DETAIL:-unknown}")），磁盘已用 $(ui_zh_value "${D_DISK_USED_PCT:-unknown}")%，inode 已用 $(ui_zh_value "${D_INODE_USED_PCT:-unknown}")%"
  echo "SSH：实际监听端口 $(ui_zh_value "${D_SSH_PORTS:-unknown}")（$(ui_zh_ssh_confidence "${D_SSH_PORTS_CONFIDENCE:-unknown}")），密码登录 $(ui_zh_on_off "${D_SSH_PASSWORD:-unknown}")，公钥登录 $(ui_zh_on_off "${D_SSH_PUBKEY:-unknown}")，Fail2ban $(ui_zh_value "${D_FAIL2BAN:-unknown}")"
  echo "防火墙：$(ui_zh_value "${D_FW:-unknown}")，规则 $(ui_zh_value "${D_FW_RULES:-unknown}") 条，入站默认 $(ui_zh_value "${D_FW_DEFAULT_IN:-unknown}")，Docker 发布端口 ${docker_pub}"
  echo "IPv6：全局地址 $(ui_zh_yes_no "${D_IPV6_GLOBAL:-unknown}")，默认路由 $(ui_zh_yes_no "${D_IPV6_ROUTE:-unknown}")，拥塞控制 $(ui_zh_value "${D_BBR:-unknown}")"
  echo "时间：时区 $(ui_zh_value "${D_TIMEZONE:-unknown}")，同步 $(ui_zh_yes_no "${D_TIMESYNC:-unknown}")（$(ui_zh_value "${D_TIMESYNC_SERVICE:-unknown}")）"
  echo "服务：失败 $(ui_zh_value "${D_FAILED_SERVICES:-unknown}") 个，待重启 $(ui_zh_yes_no "${D_REBOOT_REQUIRED:-unknown}")，已有 3x-ui $(ui_zh_yes_no "${D_HAS_3XUI:-unknown}") / Docker $(ui_zh_yes_no "${D_HAS_DOCKER:-unknown}") / Nginx $(ui_zh_yes_no "${D_HAS_NGINX:-unknown}")"
  echo "已有业务需谨慎：$(ui_zh_yes_no "${D_PROTECT_MODE:-unknown}")，配置来源：$(ui_zh_value "${D_CONFIG_SOURCE:-unknown}")"
  echo ""
  echo "结论：以上是本机只读证据。影响：外部可达性、云安全组和域名证书不在本报告内，未知就是未知。"
  echo "下一步：把报告和你的问题一起发；不要另外贴密码、私钥、订阅链接。"
  echo "敏感信息：已按允许字段清单脱敏，未做正则替换凑数。"
}

# ---------- 只读工具展示层（覆盖 toolbox 同名函数）----------
# ui.sh 在 toolbox.sh 之后加载：概览/NAT/防火墙/域名/备份列表的
# 展示口径统一在这里——状态值全中文、结论先行、原始长列表不刷屏。
# 检测数据仍来自 detect_collect 的 D_*，不另算一套。

_ui_detect_refresh() {
  if declare -F tool_detect_refresh >/dev/null 2>&1; then tool_detect_refresh;
  elif declare -F detect_collect >/dev/null 2>&1; then detect_collect || true; fi
}

tool_readonly_overview() {
  _ui_detect_refresh
  echo "== 本机概览（只读）=="
  echo "系统：${D_OS_PRETTY:-无法确认}（$(ui_zh_value "${D_OS_ID:-unknown}") $(ui_zh_value "${D_OS_VERSION:-unknown}")）"
  echo "架构：$(ui_zh_value "${D_ARCH:-unknown}")　内核：$(ui_zh_value "${D_KERNEL:-unknown}")　虚拟化：$(ui_zh_value "${D_VIRT:-unknown}")"
  echo "CPU：$(ui_zh_value "${D_CPU:-unknown}") 核　负载：$(ui_zh_value "${D_LOAD:-unknown}")"
  echo "内存：共 $(ui_zh_value "${D_MEM_MB:-unknown}") MB，可用 $(ui_zh_value "${D_MEM_AVAIL_MB:-unknown}") MB"
  echo "Swap：$(ui_zh_value "${D_SWAP_MB:-unknown}") MB　ZRAM：$(ui_zh_yes_no "${D_ZRAM:-unknown}")"
  echo "磁盘：共 $(ui_zh_value "${D_DISK_TOTAL:-unknown}")，已用 $(ui_zh_value "${D_DISK_USED_PCT:-unknown}")%，inode 已用 $(ui_zh_value "${D_INODE_USED_PCT:-unknown}")%"
  echo "时区：$(ui_zh_value "${D_TIMEZONE:-unknown}")　时间同步：$(ui_zh_yes_no "${D_TIMESYNC:-unknown}")　DNS：$(ui_zh_value "${D_DNS:-unknown}")"
  echo "拥塞控制：$(ui_zh_value "${D_BBR:-unknown}")　队列：$(ui_zh_value "${D_QDISC:-unknown}")"
  echo "IPv6：全局地址 $(ui_zh_yes_no "${D_IPV6_GLOBAL:-unknown}")，默认路由 $(ui_zh_yes_no "${D_IPV6_ROUTE:-unknown}")"
  echo "失败服务：$(ui_zh_value "${D_FAILED_SERVICES:-unknown}") 个　待重启：$(ui_zh_yes_no "${D_REBOOT_REQUIRED:-unknown}")"
  echo "说明：只能看本机状态，不能测线路和 IP 信誉。"
}

tool_readonly_firewall() {
  _ui_detect_refresh
  echo "== 防火墙与暴露检查（只读）=="
  echo "防火墙：$(ui_zh_value "${D_FW:-unknown}")　规则：$(ui_zh_value "${D_FW_RULES:-unknown}") 条　入站默认：$(ui_zh_value "${D_FW_DEFAULT_IN:-unknown}")"
  echo "SSH 实际监听端口：$(ui_zh_value "${D_SSH_PORTS:-unknown}")（$(ui_zh_ssh_confidence "${D_SSH_PORTS_CONFIDENCE:-unknown}")）"
  echo "本机监听端口：$(ui_zh_value "${D_LISTENERS:-unknown}")"
  case "${D_LISTENER_DETAIL:-}" in
    ''|none) echo "监听明细：无监听端口。" ;;
    unknown) echo "监听明细：无法确认。" ;;
    *)
      echo "监听明细（协议 地址:端口 进程）："
      printf '%s\n' "$D_LISTENER_DETAIL" | sed 's/^/  /'
      ;;
  esac
  echo "无法识别进程的监听：$(ui_zh_value "${D_UNKNOWN_LISTENERS:-unknown}")"
  echo "Docker 发布端口：$(ui_zh_value "${D_DOCKER_PUBLISHED:-unknown}")"
  echo "说明：本机检查不能证明云安全组已放行；Docker 发布端口可能绕过 UFW 常规规则，要单独看。"
}

tool_readonly_nat_ipv6() {
  _ui_detect_refresh
  echo "== NAT 与 IPv6 诊断（只读，不改网络）=="
  case "${D_NAT_STATE:-unknown}" in
    present) echo "NAT：本机有 NAT 规则（端口转发/映射可能影响入站）" ;;
    none) echo "NAT：本机未见 NAT 规则（服务商侧映射本机看不到，不能据此断定公网直达）" ;;
    *) echo "NAT：无法确认（不自动改 SSH 端口/防火墙默认策略）" ;;
  esac
  echo "IPv6：全局地址 $(ui_zh_yes_no "${D_IPV6_GLOBAL:-unknown}")，默认路由 $(ui_zh_yes_no "${D_IPV6_ROUTE:-unknown}")，实际可达未测（需外部连接验证）"
  echo "虚拟化：$(ui_zh_value "${D_VIRT:-unknown}")　防火墙：$(ui_zh_value "${D_FW:-unknown}")　Docker 发布端口：$(ui_zh_value "${D_DOCKER_PUBLISHED:-unknown}")"
  case "${D_NAT_STATE:-unknown}" in
    present) echo "判断：改 SSH/防火墙前先确认服务商的端口映射，外部映射端口本机看不到。" ;;
    none) echo "判断：如是 NAT 小鸡（共享 IP+端口映射），入站要走服务商映射，本机查不到。" ;;
    *) echo "判断：先确认服务商是独立 IP 还是端口映射，再动 SSH 和防火墙。" ;;
  esac
  if [ "${D_IPV6_GLOBAL:-unknown}" = "yes" ] && [ "${D_IPV6_ROUTE:-unknown}" = "no" ]; then
    echo "IPv6 提示：有全局地址没默认路由，出网大概率不通，先查网关/路由配置。"
  elif [ "${D_IPV6_GLOBAL:-unknown}" = "no" ]; then
    echo "IPv6 提示：没有全局地址，可能是服务商没分配或系统没启用，本机定不了是哪种。"
  elif [ "${D_IPV6_GLOBAL:-unknown}" = "yes" ] && [ "${D_IPV6_ROUTE:-unknown}" = "yes" ]; then
    echo "IPv6 提示：地址与默认路由都在，本机段齐了；不通再查防火墙、DNS 与外部路径。"
  else
    echo "IPv6 提示：地址/路由状态无法确认，先拿到确切状态再判断。"
  fi
  echo "说明：只读诊断不改配置；云安全组与服务商映射外部不可见，明确标无法确认不猜。"
}

# 域名与证书检查：结论汇总（是否指向本机、证书是否过期/还剩几天），
# 不刷 subject/issuer 原始英文行。
tool_readonly_dns_cert() {
  local domain="${1:-}"
  if [ -z "$domain" ]; then
    if [ ! -t 0 ]; then
      echo "域名与证书检查需要一个域名：vpsdazi run dns-cert <域名>。非交互终端下不提问。" >&2
      return 2
    fi
    ui_prompt '输入要检查的域名（例如 example.com）：'
    IFS= read -r domain || return 2
  fi
  case "$domain" in
    ''|*[!A-Za-z0-9.-]*|.*|*..*|-*|*-)
      echo "域名格式不对：$domain" >&2
      return 2
      ;;
  esac
  echo "== 域名与证书检查：$domain（只读联网查询）=="
  local resolved="" local_ips="" ip hit=""
  local IFS=$' \t\n'
  if command -v getent >/dev/null 2>&1; then
    resolved=$( { getent ahostsv4 "$domain" 2>/dev/null; getent ahostsv6 "$domain" 2>/dev/null; } \
      | awk '{print $1}' | sort -u )
    [ -n "$resolved" ] || resolved=$(getent hosts "$domain" 2>/dev/null | awk '{print $1}' | sort -u)
  fi
  if command -v ip >/dev/null 2>&1; then
    local_ips=$(ip -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' | sort -u)
  fi
  [ -n "$local_ips" ] || local_ips=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep . || true)
  if [ -z "$resolved" ]; then
    echo "解析结论：本机解析不到这个域名（可能没解析记录，也可能 DNS 出问题），无法确认是哪一种。"
  else
    for ip in $resolved; do
      case " $(printf '%s' "$local_ips" | tr '\n' ' ') " in *" $ip "*) hit="$ip" ;; esac
    done
    echo "解析到：$(printf '%s\n' "$resolved" | awk '{printf "%s%s", sep, $0; sep="、"} END {print ""}')"
    if [ -n "$hit" ]; then
      echo "解析结论：指向本机（$hit 是本机地址）。"
    elif [ -n "$local_ips" ]; then
      echo "解析结论：没有指向本机（解析地址与本机地址无交集；用了 CDN/反代时这样是正常的）。"
    else
      echo "解析结论：本机地址拿不到，是否指向本机无法确认。"
    fi
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    echo "证书结论：没有 openssl，无法确认证书。"
  else
    local cert subject issuer not_after cn issuer_o end_epoch now_epoch days
    cert=$(printf '' | timeout 12 openssl s_client -connect "$domain:443" -servername "$domain" 2>/dev/null \
      | openssl x509 -noout -subject -issuer -dates 2>/dev/null) || cert=""
    if [ -z "$cert" ]; then
      echo "证书结论：连不上 $domain:443 或拿不到证书，无法确认（可能没开 HTTPS、被防火墙挡、或解析不对）。"
    else
      subject=$(printf '%s\n' "$cert" | sed -n 's/^subject=//p' | head -n1)
      issuer=$(printf '%s\n' "$cert" | sed -n 's/^issuer=//p' | head -n1)
      not_after=$(printf '%s\n' "$cert" | sed -n 's/^notAfter=//p' | head -n1)
      cn=$(printf '%s' "$subject" | sed -n 's/.*CN *= *\([^,/]*\).*/\1/p')
      issuer_o=$(printf '%s' "$issuer" | sed -n 's/.*O *= *\([^,/]*\).*/\1/p')
      [ -n "$issuer_o" ] || issuer_o=$(printf '%s' "$issuer" | sed -n 's/.*CN *= *\([^,/]*\).*/\1/p')
      end_epoch=$(date -u -d "$not_after" +%s 2>/dev/null || echo "")
      now_epoch=$(date -u +%s)
      echo "证书：颁发给 ${cn:-无法确认}，颁发机构 ${issuer_o:-无法确认}，到期 $not_after"
      if [ -n "$end_epoch" ]; then
        days=$(( (end_epoch - now_epoch) / 86400 ))
        if [ "$days" -lt 0 ]; then
          echo "证书结论：已过期 $((-days)) 天，浏览器会报错，先续期。"
        elif [ "$days" -le 14 ]; then
          echo "证书结论：还没过期，但只剩 $days 天，尽快续期。"
        else
          echo "证书结论：没过期，还剩约 $days 天。"
        fi
      else
        echo "证书结论：到期时间解析不了，是否过期无法确认。"
      fi
    fi
  fi
  echo "说明：这里只能看，不能替你改域名商的解析设置。"
}

# 本机配置备份列表：结论汇总 + 最近 10 份，不刷几十条完整路径。
tool_backup_list() {
  local dir=""
  if declare -F state_dir >/dev/null 2>&1; then
    dir="$(state_dir)/backups"
  elif [ "${VPSDAZI_TEST_MODE:-}" = "1" ] && [ -n "${VPSDAZI_STATE_DIR:-}" ]; then
    dir="$VPSDAZI_STATE_DIR/backups"
  else
    dir="${XDG_STATE_HOME:-$HOME/.local/state}/vpsdazi/backups"
  fi
  echo "== 本机配置备份 =="
  echo "备份目录：$dir"
  if [ ! -d "$dir" ]; then
    echo "结论：暂无备份（搭子还没有改过配置，或备份目录还没建）。"
    echo "说明：本机副本不是异地容灾，机器坏了备份也跟着没；重要数据另做异地备份。"
    return 0
  fi
  local entries total size_mb newest
  entries=$(find "$dir" -mindepth 1 -maxdepth 1 -type d -printf '%T@\t%f\n' 2>/dev/null | sort -rn)
  total=$(printf '%s' "$entries" | grep -c . || true)
  [ -n "$entries" ] || total=0
  size_mb=$(du -sm "$dir" 2>/dev/null | awk '{print $1}')
  if [ "$total" -eq 0 ]; then
    echo "结论：暂无备份（目录在，但里面还没有备份）。"
  else
    newest=$(printf '%s\n' "$entries" | head -n1 | cut -f2-)
    echo "结论：共 $total 份备份，占用约 ${size_mb:-无法确认} MB；最新一份：$newest。"
    echo "最近 10 份（新的在前）："
    printf '%s\n' "$entries" | head -n 10 | while IFS="$(printf '\t')" read -r _epoch _name; do
      echo "  $(date -d "@${_epoch%.*}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo 时间无法确认)  $_name"
    done
    if [ "$total" -gt 10 ]; then
      echo "更早的 $((total - 10)) 份不在这里刷屏，目录里都在；恢复用 vpsdazi history 选。"
    fi
  fi
  echo "说明：本机副本不是异地容灾，机器坏了备份也跟着没；重要数据另做异地备份。"
}

# restic/rclone 回车看帮助：不刷整页英文 help，给中文常用法汇总。
# 拦截 tool_run_tty 的「restic --help」一类调用，其余原样透传。
if declare -F tool_run_tty >/dev/null 2>&1; then
  eval "$(declare -f tool_run_tty | sed '1s/^tool_run_tty /_ui_tool_run_tty_orig /')"
  tool_run_tty() {
    local _base
    _base=$(basename "${1:-}")
    if [ "$#" -eq 2 ]; then
      case "$_base:$2" in
        restic:--help|restic:-h|restic:help)
          echo "restic 常用法（中文汇总，不刷英文帮助）："
          echo "  先设仓库密码：export RESTIC_PASSWORD='你的密码'（丢了无法恢复）"
          echo "  初始化仓库：restic -r /备份目录 init"
          echo "  备份目录：  restic -r /备份目录 backup /要备份的目录"
          echo "  看快照：    restic -r /备份目录 snapshots"
          echo "  恢复：      restic -r /备份目录 restore latest --target /恢复到的目录"
          echo "  查仓库完好：restic -r /备份目录 check"
          echo "在本工具里输入参数即可运行（如 -r /备份目录 snapshots）；"
          echo "要看官方英文完整帮助，在终端直接敲 restic --help。"
          return 0 ;;
        rclone:--help|rclone:-h|rclone:help)
          echo "rclone 常用法（中文汇总，不刷英文帮助）："
          echo "  先配云存储：rclone config（按提示选网盘并授权）"
          echo "  看远程目录：rclone lsd 远程名:"
          echo "  复制上去：  rclone copy 本地目录 远程名:目标目录"
          echo "  同步（会删目标多余文件，先预览）：rclone sync 本地目录 远程名:目标目录 --dry-run"
          echo "在本工具里输入参数即可运行；要看官方英文完整帮助，在终端直接敲 rclone --help。"
          return 0 ;;
      esac
    fi
    _ui_tool_run_tty_orig "$@"
  }
fi

ui_plan_preview() { detect_collect; _exec_print_plan; ui_dim "  只读预览，未执行系统修改。"; }
