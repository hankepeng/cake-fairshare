#!/usr/bin/env bash
# =============================================================================
# cake-fairshare 2.0  ——  单机「在线人数自动平分带宽」交互式运维工具
#
# 原理：CAKE 的 per-host 公平队列。出口按目的 IP（客户端）平分，入口按源 IP
#       平分。N 人在线时每人约等于 总带宽/N，人少自动放宽，不依赖面板。
#
# 用法：
#   cake-fairshare              交互菜单（默认，需 root）
#   cake-fairshare apply        按配置启用（供 systemd 调用，无交互）
#   cake-fairshare stop         按配置撤销并恢复原 qdisc
#   cake-fairshare status       快照
#   cake-fairshare monitor [网卡]   实时监控
#   cake-fairshare --help
#
# 依赖：iproute2、bash。Debian 12 / Ubuntu 22.04+ 内核自带 sch_cake。
#
# 安装（两条任选，国内推荐第二条）：
#   bash <(curl -fsSL https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh)
#   bash <(curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh)
#
# 在线升级同样支持国内镜像自动回退（13) 在线升级），无需手动配代理。
# =============================================================================

set -uo pipefail

VERSION="3.7.2"
# ---- 默认参数（新节点一键部署时的取值，按需修改这两行即可）----
# 180mbit = 腾讯云轻量 200M 峰值套餐的 90%，留出余量避免长期贴顶被限速；
# 换成 30M/100M 套餐时改成 27mbit/90mbit
DEF_RATE="180mbit"
DEF_CAKE_OPTS_INGRESS="ack-filter"
CONF_DIR="/etc/cake-fairshare"
CONF="${CONF_DIR}/config"
UNIT="/etc/systemd/system/cake-fairshare.service"
SELF_INSTALL="/usr/local/sbin/cake-fairshare"
ALIAS_LINK="/usr/local/sbin/cake"
LOG_FILE="/var/log/cake-fairshare.log"
SAMPLE_LOG="/var/log/cake-fairshare-sample.log"
SAMPLE_STATE="/var/lib/cake-fairshare/last"
LOG_UNIT="/etc/systemd/system/cake-fairshare-log.service"
DAILY_LOG="/var/log/cake-fairshare-daily.log"
REPORT_UNIT="/etc/systemd/system/cake-fairshare-report.service"
SPEEDTEST_UNIT="/etc/systemd/system/cake-fairshare-speedtest.service"
SPEEDTEST_DIR_DEF="/root/speedtest_history"
# 采样与测速记录的保留天数：健康报告只统计最近这么多天，超出的物理删除
DATA_KEEP_DAYS=7
# 采样被裁短后，本月流量不能再靠日志重算，这里单独累计（月流量计费提醒要用）
TRAFFIC_STATE="/var/lib/cake-fairshare/traffic"
# 流量统计与 IP 管理：每分钟采样一次按客户端/目标 IP 的流量增量
FLOW_DIR="/var/lib/cake-fairshare/flow"
FLOW_UNIT="/etc/systemd/system/cake-fairshare-flow.service"
GUARD_CONF="${CONF_DIR}/ip_guard.conf"
GUARD_CHAIN="CAKE_GUARD"
# 直连下载复核用的测试文件：Ookla 多点都低时用它判断「真限速」还是「测速服务异常」
PROBE_URL_DEF="http://cachefly.cachefly.net/50mb.test"
# 国内机器改用直连探针：不走 Ookla，直接对国内镜像做多路并发下载/上传。
# 选取原则（均为实测校准）：
#   1. 必须是公网源——云厂商内网镜像（如腾讯 169.254.0.3）测的是内网带宽，
#      不受平台公网限速约束，拿来当基线会严重高估，运行时还会自动剔除；
#   2. 必须是「大文件」——ISO 约 2.6GB，跑满整个采样窗口不会被截断，
#      ls-lR.gz 只有 30MB，百兆以上 1~2 秒就下完，会低估真实带宽；
#   3. 多源全覆盖，任一源挂掉/被墙只丢一路，不影响整体。
# 实测校准（广州腾讯轻量，2MB 取样实测可用性与速度）：
#   北外 4.57MB/s > 华为云 3.87 > 上海交大 2.35 > 清华 2.19 > 中科大 0.24 > 南大 0.48
#   注意：阿里云镜像不提供 ubuntu-releases ISO（返回 302），已剔除；
#   它的 ls-lR.gz 虽然快（9.6MB/s）但只有 30MB，百兆以上会被截断，同样不用。
PROBE_URLS_DEF="https://mirrors.bfsu.edu.cn/ubuntu-releases/24.04/ubuntu-24.04.3-live-server-amd64.iso https://mirrors.huaweicloud.com/ubuntu-releases/24.04/ubuntu-24.04.3-live-server-amd64.iso https://mirror.sjtu.edu.cn/ubuntu-releases/24.04/ubuntu-24.04.3-live-server-amd64.iso https://mirrors.tuna.tsinghua.edu.cn/ubuntu-releases/24.04/ubuntu-24.04.3-live-server-amd64.iso"
# 首轮结果低于「整形上限 × 该比例」时，认为可能被测速源限制，自动追加多轮复核
PROBE_RETRY_PCT=85
# 多轮复核的总轮数上限（首轮 + 追加轮）
PROBE_MAX_ROUNDS=3

if [ -t 1 ]; then
  R=$'\033[0m'; B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; RD=$'\033[31m'; C=$'\033[36m'; D=$'\033[2m'
else
  R=""; B=""; G=""; Y=""; RD=""; C=""; D=""
fi

# ---------------------------------------------------------------- 基础输出 ----
say()   { printf '%s\n' "$*"; }
dim()   { printf '%b%s%b\n' "$D" "$*" "$R"; }
ok()    { printf '  %b✓%b %s\n' "$G" "$R" "$*"; }
bad()   { printf '  %b✗%b %s\n' "$RD" "$R" "$*"; }
note()  { printf '  %b!%b %s\n' "$Y" "$R" "$*"; }
die()   { printf '%b[错误]%b %s\n' "$RD" "$R" "$*" >&2; exit 1; }
hr()    { printf '%b%s%b\n' "$D" "------------------------------------------------------------" "$R"; }
pause() { printf '\n按回车返回菜单...'; read -r _ || true; }

logline() {
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
  printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE" 2>/dev/null
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "需要 root 权限，请执行： sudo $0"
}

# ---------------------------------------------------------------- 环境探测 ----
os_pretty() {
  if [ -r /etc/os-release ]; then
    (. /etc/os-release; printf '%s' "${PRETTY_NAME:-unknown}")
  else
    printf 'unknown'
  fi
}

primary_iface() {
  ip -4 route show default 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

list_ifaces() {
  ip -o link show up 2>/dev/null \
    | awk -F': ' '{print $2}' \
    | grep -vE '^(lo|ifb[0-9]*|docker[0-9]*|veth.*|br-.*|virbr.*|tun[0-9]*|tap[0-9]*|__.*)$'
}

iface_has_v6() {
  ip -6 addr show dev "$1" scope global 2>/dev/null | grep -q 'inet6'
}

root_qdisc() {
  tc qdisc show dev "$1" 2>/dev/null | head -n1 | awk '{print $2}'
}

cake_supported() {
  modprobe sch_cake 2>/dev/null
  modinfo -n sch_cake >/dev/null 2>&1
}

cake_mq_supported() {
  local rc=1 created=0
  modprobe dummy 2>/dev/null
  ip link show __cakeprobe >/dev/null 2>&1 || {
    ip link add __cakeprobe type dummy 2>/dev/null || return 1
    created=1
  }
  tc qdisc add dev __cakeprobe root cake_mq >/dev/null 2>&1 && rc=0
  tc qdisc del dev __cakeprobe root >/dev/null 2>&1
  [ "$created" = "1" ] && ip link del __cakeprobe >/dev/null 2>&1
  return "$rc"
}

normalize_rate() {
  local raw="$1" num unit
  num=$(printf '%s' "$raw" | grep -oE '[0-9]+' | head -n1)
  unit=$(printf '%s' "$raw" | grep -oE '[A-Za-z]+' | head -n1)
  [ -n "$num" ] || return 1
  [ "$num" -gt 0 ] 2>/dev/null || return 1
  case "$(printf '%s' "$unit" | tr 'A-Z' 'a-z')" in
    g|gb|gbit|gbps) printf '%sgbit' "$num" ;;
    *)              printf '%smbit' "$num" ;;
  esac
}

# ------------------------------------------------------------ 配置与状态 ----
load_conf() {
  NODE_NAME=""
  IFACES=""; RATE="$DEF_RATE"; MODE="both"
  RATE_EGRESS=""; RATE_INGRESS=""
  CAKE_OPTS=""; CAKE_OPTS_INGRESS="$DEF_CAKE_OPTS_INGRESS"
  AUTO_TEST_IDLE_PCT="15"; AUTO_TEST_MAXWAIT="900"; AUTO_TEST_SERVER_ID=""
  AUTO_TEST_INTERVAL_MIN="60"
  QUOTA_GB=""; PROBE_URL=""; QUOTA_MODE="both"
  SPEEDTEST_ENGINE=""; PROBE_URLS=""; PROBE_UP_URL=""
  # shellcheck disable=SC1090
  if [ -r "$CONF" ]; then . "$CONF"; fi
}

save_conf() {
  mkdir -p "$CONF_DIR"
  # 与基准值相同的分方向设置等于没设，顺手清掉：
  # 否则配置里会留着 RATE_EGRESS=168 这种冗余，用户看到会以为改它有用。
  if [ -n "${RATE_EGRESS:-}" ] && [ "$(unit_num "$RATE_EGRESS")" = "$(unit_num "$RATE")" ]; then
    RATE_EGRESS=""
  fi
  if [ -n "${RATE_INGRESS:-}" ] && [ "$(unit_num "$RATE_INGRESS")" = "$(unit_num "$RATE")" ]; then
    RATE_INGRESS=""
  fi
  {
    printf '# 由 cake-fairshare 生成，手工修改后执行 apply 生效\n'
    printf 'NODE_NAME="%s"\n' "${NODE_NAME:-}"
    printf 'IFACES="%s"\n' "$IFACES"
    printf 'RATE="%s"\n' "$RATE"
    printf 'MODE="%s"\n' "$MODE"
    printf '# 下面四项留空表示不启用；菜单第 9 项可直接改\n'
    printf 'RATE_EGRESS="%s"\n' "${RATE_EGRESS:-}"
    printf 'RATE_INGRESS="%s"\n' "${RATE_INGRESS:-}"
    printf 'CAKE_OPTS="%s"\n' "${CAKE_OPTS:-}"
    printf 'CAKE_OPTS_INGRESS="%s"\n' "${CAKE_OPTS_INGRESS:-}"
    printf '# 自动测速：空闲阈值（占上限百分比）与最长等待秒数\n'
    printf 'AUTO_TEST_IDLE_PCT="%s"\n' "${AUTO_TEST_IDLE_PCT:-15}"
    printf 'AUTO_TEST_MAXWAIT="%s"\n' "${AUTO_TEST_MAXWAIT:-900}"
    printf '# 自动测速间隔（分钟，默认 60）\n'
    printf 'AUTO_TEST_INTERVAL_MIN="%s"\n' "${AUTO_TEST_INTERVAL_MIN:-60}"
    printf '# 固定测速服务器 id（speedtest -L 查看）；留空则每次自动选最近的，\n'
    printf '# 填了才能让每次数据可比（自动选会换服务器，速度差异很大）\n'
    printf 'AUTO_TEST_SERVER_ID="%s"\n' "${AUTO_TEST_SERVER_ID:-}"
    printf '# 套餐月流量上限（GB，留空则不提醒）；用于健康报告的用量预估\n'
    printf 'QUOTA_GB="%s"\n' "${QUOTA_GB:-}"
    printf '# 套餐计费方向：both=出+入都算；egress=只算服务器发出（AWS Lightsail 等）\n'
    printf 'QUOTA_MODE="%s"\n' "${QUOTA_MODE:-both}"
    printf '# 直连下载复核地址（Ookla 多点都低时用）；留空用内置的 CacheFly 50MB\n'
    printf 'PROBE_URL="%s"\n' "${PROBE_URL:-}"
    printf '# 测速引擎：ookla=Speedtest CLI（境外机器）；probe=国内直连探针，不跑 Ookla\n'
    printf 'SPEEDTEST_ENGINE="%s"\n' "${SPEEDTEST_ENGINE:-ookla}"
    printf '# 国内探针的下载地址，空格分隔，多个取最好的一次\n'
    printf 'PROBE_URLS="%s"\n' "${PROBE_URLS:-}"
    printf '# 国内探针的上传地址（可留空；需要能接收 POST 的国内端点）\n'
    printf 'PROBE_UP_URL="%s"\n' "${PROBE_UP_URL:-}"
  } >"$CONF"
}

state_file() { printf '%s/state.%s' "$CONF_DIR" "$1"; }

get_state() {
  local f
  f=$(state_file "$1")
  [ -r "$f" ] || return 0
  sed -n "s/^$2=//p" "$f" | head -n1
}

put_state() {
  mkdir -p "$CONF_DIR" 2>/dev/null
  printf '%s=%s\n' "$2" "$3" >>"$(state_file "$1")"
}

clear_state() { rm -f "$(state_file "$1")" 2>/dev/null; }

is_active() {
  local ifc q
  load_conf
  for ifc in $IFACES; do
    q=$(root_qdisc "$ifc")
    [ "$q" = "cake" ] && return 0
    [ "$q" = "cake_mq" ] && return 0
  done
  return 1
}

# ------------------------------------------------------------ 环境预检 ----
# 找出会在开机时改写根队列的服务：unit 文件本身通常不含 tc 命令，
# 真正的命令在 ExecStart 指向的脚本里，所以必须顺着 ExecStart 去 grep。
find_shaper_units() {
  local u exe
  for u in $(systemctl list-unit-files --type=service --state=enabled --no-legend 2>/dev/null | awk '{print $1}'); do
    case "$u" in
      cake-fairshare* | systemd-* | ssh* | cron* | dbus* | getty* | user@* | rsyslog* | networking*) continue ;;
    esac
    exe=$(systemctl show -p ExecStart --value "$u" 2>/dev/null | grep -oE '/[^ ;"]+' | head -n1)
    [ -n "$exe" ] || continue
    [ -f "$exe" ] || continue
    if grep -qsE 'tc (qdisc|class|filter)' "$exe"; then
      printf '%s|%s\n' "$u" "$exe"
    fi
  done
}

# 返回 0 表示发现冲突，1 表示干净
preflight() {
  load_conf
  local ifc q d out found=1
  say ""
  say "${B}环境预检${R}"
  hr

  for ifc in ${IFACES:-$(list_ifaces)}; do
    ip link show "$ifc" >/dev/null 2>&1 || { bad "$ifc 不存在"; found=0; continue; }
    q=$(root_qdisc "$ifc")
    case "$q" in
      cake) ok "$ifc 根队列已是 cake" ;;
      mq) ok "$ifc 根队列 mq（多队列，可直接替换为 cake）" ;;
      htb | tbf | hfsc | cbq | prio | netem | drr | qfq)
        note "$ifc 根队列是 $q（将被 cake 替换）"
        found=0
        ;;
      *) dim "  $ifc 根队列是 $q" ;;
    esac
  done

  for d in $(ip -o link show 2>/dev/null | awk -F': ' '$2 ~ /^ifb[0-9]+$/ {print $2}'); do
    q=$(root_qdisc "$d")
    case "$q" in
      cake) dim "  $d 是本工具创建的（下次 apply 会复用/回收）" ;;
      *)
        note "$d 挂着 $q，像是其他限速工具留下的残留设备"
        found=0
        ;;
    esac
  done

  out=$(find_shaper_units)
  if [ -n "$out" ]; then
    say "  以下已启用的服务会在启动时改写队列："
    printf '%s\n' "$out" | while IFS= read -r line; do
      note "${line%%|*}"
      dim "     ${line#*|}"
    done
    found=0
  fi

  local f
  for f in /root/bandwidth-limit.sh /root/vps-speed-limit /usr/local/sbin/wondershaper /usr/local/sbin/tc-limit; do
    [ -f "$f" ] || continue
    case "$out" in *"$f"*) continue ;; esac
    grep -qsE 'tc (qdisc|class|filter)' "$f" || continue
    dim "  发现历史限速脚本 $f（未随服务运行，留着无妨）"
  done

  if [ -f /etc/rc.local ] && grep -qsE 'tc (qdisc|class|filter)' /etc/rc.local; then
    note "/etc/rc.local 里含 tc 命令，开机时会执行"
    found=0
  fi

  if crontab -l 2>/dev/null | grep -qsE 'tc (qdisc|class|filter)'; then
    note "root 的 crontab 里含 tc 命令"
    found=0
  fi

  hr
  if [ "$found" -eq 1 ]; then
    ok "未发现会与 cake 抢根队列的东西"
    return 0
  fi
  note "存在上述项目；启用时可以选择停用它们，为 cake 让路"
  return 1
}

cleanup_conflicts() {
  local out u exe d n=0
  mkdir -p "$CONF_DIR" 2>/dev/null
  out=$(find_shaper_units)
  if [ -n "$out" ]; then
    while IFS= read -r line; do
      u="${line%%|*}"
      if systemctl disable --now "$u" >/dev/null 2>&1; then
        ok "已停用并禁止自启：$u"
        printf '%s\n' "$u" >>"${CONF_DIR}/disabled-units"
        logline "DISABLE $u"
        n=$((n + 1))
      else
        bad "停用 $u 失败（可能需要手动处理）"
      fi
    done <<EOF
$out
EOF
  fi

  for d in $(ip -o link show 2>/dev/null | awk -F': ' '$2 ~ /^ifb[0-9]+$/ {print $2}'); do
    [ "$(root_qdisc "$d")" = "cake" ] && continue
    ip link del "$d" >/dev/null 2>&1 && { ok "已删除残留设备 $d"; n=$((n + 1)); }
  done

  if [ -s "${CONF_DIR}/disabled-units" ]; then
    sort -u "${CONF_DIR}/disabled-units" -o "${CONF_DIR}/disabled-units"
    dim "  恢复方式记在 ${CONF_DIR}/disabled-units，例如 systemctl enable --now <名字>"
  fi
  return 0
}


apply_one() {
  local ifc="$1" rate="$2" mode="$3"
  local qdisc="cake" orig cur cur_bw="" prev_orig prev_ifb ifb="" idx=0
  local r_eg r_in
  r_eg="${RATE_EGRESS:-$rate}"
  r_in="${RATE_INGRESS:-$rate}"

  # 带宽值非法时 tc 会失败，但错误被 2>/dev/null 吞掉，
  # 只报"检查 CAKE_OPTS"会把人带偏。先自己校验一遍。
  case "$r_eg" in
    [0-9]*mbit | [0-9]*gbit) ;;
    *)
      bad "出口带宽值无效：'${r_eg:-空}'（应形如 190mbit / 1gbit）"
      logline "FAIL $ifc bad-egress-rate '[${r_eg}]'"
      return 1
      ;;
  esac

  cur=$(root_qdisc "$ifc")
  # 注意：不要把 mq 当成障碍。多队列网卡的 root 是 mq，但 replace 到 cake 是允许的，
  # 只有 replace 真失败时才需要降到单队列（见下方失败分支）。

  prev_orig=$(get_state "$ifc" ORIG_QDISC)
  prev_ifb=$(get_state "$ifc" IFB)

  # 先拆掉 ingress 与上一轮的 ifb，再回收所有挂着 cake 的历史 ifb 设备，
  # 否则反复 apply 或状态丢失时会堆出一排孤儿设备（它们不承载流量，但会干扰排查）
  tc qdisc del dev "$ifc" ingress >/dev/null 2>&1
  if [ -n "$prev_ifb" ]; then ip link del "$prev_ifb" >/dev/null 2>&1; fi
  # 回收本工具历史遗留的 ifb（根队列为 cake），但要避开其他已配置网卡正在用的那个，
  # 否则多网卡场景下先配 eth0 会把 eth1 的入口设备删掉
  local dev o o_ifb keep=""
  for o in $IFACES; do
    [ "$o" = "$ifc" ] && continue
    o_ifb=$(get_state "$o" IFB)
    [ -n "$o_ifb" ] && keep="$keep $o_ifb"
  done
  for dev in $(ip -o link show 2>/dev/null | awk -F': ' '$2 ~ /^ifb[0-9]+$/ {print $2}'); do
    case " $keep " in *" $dev "*) continue ;; esac
    if [ "$(root_qdisc "$dev")" = "cake" ]; then
      ip link del "$dev" >/dev/null 2>&1
    fi
  done

  # 原始 qdisc 只记录第一次，后续 apply 不能把 cake 自己当成"原始值"
  orig="$prev_orig"
  case "$orig" in
    "" | cake | cake_mq)
      case "$cur" in
        cake | cake_mq) orig="${orig:-unknown}" ;;
        *) orig="$cur" ;;
      esac
      ;;
  esac

  clear_state "$ifc"
  put_state "$ifc" ORIG_QDISC "$orig"

  # 对已存在的 cake 做 replace 实际是 change，CAKE 的 capacity estimate 会
  # 沿用旧值（实测从 190 改到 1000 后仍显示 190Mbit）。带宽变了就重建根队列，
  # 让估算值随新配置重置；带宽没变则保持原队列，不重置统计。
  if [ "$cur" = "cake" ] || [ "$cur" = "cake_mq" ]; then
    cur_bw=$(tc qdisc show dev "$ifc" 2>/dev/null \
      | awk 'NR==1 {for (i=1; i<=NF; i++) if ($i=="bandwidth") print $(i+1)}')
    if [ -n "$cur_bw" ] && [ "$(unit_num "$cur_bw")" != "$(unit_num "$r_eg")" ]; then
      tc qdisc del dev "$ifc" root >/dev/null 2>&1
      logline "APPLY recreate $ifc bandwidth $cur_bw -> $r_eg"
    fi
  fi

  # shellcheck disable=SC2086
  if ! tc qdisc replace dev "$ifc" root "$qdisc" bandwidth "$r_eg" dual-dsthost ${CAKE_OPTS:-} 2>/dev/null; then
    bad "在 $ifc 上挂 $qdisc 失败（检查 CAKE_OPTS 是否合法）"
    if [ "$cur" = "mq" ]; then
      note "$ifc 根队列是 mq（多发送队列），若直接 replace 被拒，可降为单队列后重试："
      note "    ethtool -l $ifc              # 先看当前队列数"
      note "    ethtool -L $ifc combined 1   # 回滚：combined 改回原值"
    fi
    logline "FAIL $ifc tc-replace opts=[${CAKE_OPTS:-}]"
    clear_state "$ifc"
    return 1
  fi
  ok "出口整形：$ifc  $qdisc bandwidth $r_eg dual-dsthost ${CAKE_OPTS:-}"

  if [ "$mode" = "both" ]; then
    while ip link show "ifb$idx" >/dev/null 2>&1; do idx=$((idx + 1)); done
    ifb="ifb$idx"
    if ip link add "$ifb" type ifb 2>/dev/null && ip link set "$ifb" up 2>/dev/null; then
      # ifb 新建时 txqueuelen 只有 32 个包，入口方向任何微突发都会被直接丢弃
      # （实测某节点 4 天丢 280 万个包）。放到 1000，让 cake 自己去管排队。
      ip link set "$ifb" txqueuelen 1000 2>/dev/null
      tc qdisc del dev "$ifc" ingress >/dev/null 2>&1
      # 入口这三步原来不校验返回值：任意一步失败，仍在后面打印"✓ 入口整形"，
      # 实际入口方向完全没生效，排查时会被这条假成功带偏。
      if ! tc qdisc add dev "$ifc" handle ffff: ingress 2>/dev/null; then
        bad "入口 ingress 队列创建失败，仅出口方向生效"
        ip link del "$ifb" >/dev/null 2>&1
        logline "FAIL $ifc ingress-add"
        return 0
      fi
      if ! tc filter add dev "$ifc" parent ffff: protocol all u32 \
          match u32 0 0 action mirred egress redirect dev "$ifb" >/dev/null 2>&1; then
        bad "入口重定向规则添加失败，仅出口方向生效"
        tc qdisc del dev "$ifc" ingress >/dev/null 2>&1
        ip link del "$ifb" >/dev/null 2>&1
        logline "FAIL $ifc ingress-filter"
        return 0
      fi
      # shellcheck disable=SC2086
      if ! tc qdisc replace dev "$ifb" root cake bandwidth "$r_in" dual-srchost ${CAKE_OPTS:-} ${CAKE_OPTS_INGRESS:-} 2>/dev/null; then
        bad "在 $ifb 上挂 cake 失败（检查入口带宽 / CAKE_OPTS），仅出口方向生效"
        tc qdisc del dev "$ifc" ingress >/dev/null 2>&1
        ip link del "$ifb" >/dev/null 2>&1
        logline "FAIL $ifb cake-replace rate=$r_in opts=[${CAKE_OPTS:-}|${CAKE_OPTS_INGRESS:-}]"
        return 0
      fi
      put_state "$ifc" IFB "$ifb"
      ok "入口整形：$ifc -> $ifb  cake bandwidth $r_in dual-srchost ${CAKE_OPTS:-} ${CAKE_OPTS_INGRESS:-}"
    else
      note "入口整形建立失败（ifb 模块缺失？），仅生效出口方向"
    fi
  fi
  return 0
}

stop_one() {
  local ifc="$1" orig ifb
  orig=$(get_state "$ifc" ORIG_QDISC)
  ifb=$(get_state "$ifc" IFB)

  tc qdisc del dev "$ifc" ingress >/dev/null 2>&1
  if [ -n "$ifb" ]; then ip link del "$ifb" >/dev/null 2>&1; fi
  tc qdisc del dev "$ifc" root >/dev/null 2>&1

  case "$orig" in
    "" | noqueue | null | mq | cake | cake_mq | unknown)
      ok "$ifc 已清除整形（内核会自动恢复默认队列）"
      ;;
    htb | tbf | hfsc | cbq | drr | qfq | pie | netem)
      note "$ifc 原队列是分层/有状态队列（$orig），无法自动重建其类与过滤器"
      note "若仍需要它，请用原工具重新应用，例如： systemctl enable --now bandwidth-limit"
      ;;
    *)
      if tc qdisc replace dev "$ifc" root "$orig" 2>/dev/null; then
        ok "$ifc 已恢复原 qdisc：$orig"
      else
        note "$ifc 恢复 $orig 失败，已回落内核默认队列"
      fi
      ;;
  esac
  clear_state "$ifc"
}

do_apply() {
  load_conf
  [ -n "$IFACES" ] || die "尚未配置网卡，请先运行交互菜单"
  local rc=0 ifc
  for ifc in $IFACES; do
    if ! ip link show "$ifc" >/dev/null 2>&1; then
      bad "网卡 $ifc 不存在，跳过"
      rc=1
      continue
    fi
    apply_one "$ifc" "$RATE" "$MODE" || rc=1
  done
  logline "APPLY ifaces=[$IFACES] rate=$RATE mode=$MODE rc=$rc"
  if guard_conf_has_rules; then
    guard_sync >/dev/null 2>&1 || true
  fi
  return "$rc"
}

do_stop() {
  load_conf
  local ifc
  for ifc in $IFACES; do
    ip link show "$ifc" >/dev/null 2>&1 || continue
    stop_one "$ifc"
  done
  logline "STOP ifaces=[$IFACES]"
}

# ---------------------------------------------------------------- 展示类 ----
show_env() {
  say ""
  say "${B}环境信息${R}"
  hr
  printf '  节点名称  : %s\n' "${NODE_NAME:-(未命名，用 cake-fairshare name 设置)}"
  printf '  系统      : %s\n' "$(os_pretty)"
  printf '  内核      : %s\n' "$(uname -r)"
  printf '  拥塞控制  : %s\n' "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
  printf '  默认队列  : %s\n' "$(sysctl -n net.core.default_qdisc 2>/dev/null)"
  printf '  CAKE 支持 : '
  if cake_supported; then printf '%b可用%b\n' "$G" "$R"; else printf '%b缺失（缺 sch_cake 模块）%b\n' "$RD" "$R"; fi
  printf '  cake_mq   : '
  if cake_mq_supported; then
    printf '%b可用%b %b（可选，本工具不依赖它）%b\n' "$G" "$R" "$D" "$R"
  else
    printf '%b不可用%b %b（可选，不影响使用）%b\n' "$D" "$R" "$D" "$R"
  fi
  hr
  say "  网卡"
  local def ifc mark v6tag
  def=$(primary_iface)
  # 注意：这里不要引用 ifc_list —— 那是 menu_enable 的局部变量，
  # 在 set -u 下自检会直接中断（v2.9.0 前的隐藏 bug：自检只显示到"网卡"就停）
  for ifc in $(list_ifaces); do
    mark=""
    [ "$ifc" = "$def" ] && mark=" ${G}<- 默认路由${R}"
    v6tag=""
    if iface_has_v6 "$ifc"; then v6tag=" ${C}[+IPv6]${R}"; fi
    printf '    %-12s qdisc=%-8s %s%s%s\n' "$ifc" "$(root_qdisc "$ifc")" \
      "$(ip -4 -br addr show dev "$ifc" 2>/dev/null | awk '{print $3}' | head -n1)" "$v6tag" "$mark"
  done

  # 只有私网地址 = 云厂商 EIP/NAT 场景：带宽限制作用在出方向
  local a4
  a4=$(ip -4 -br addr show dev "$def" 2>/dev/null | awk '{print $3}' | head -n1)
  case "$a4" in
    10.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].* | 192.168.*)
      dim "  公网出口  : $def 只有私网地址（EIP/NAT），云厂商的带宽限制作用在出方向"
      dim "              所以 RATE_EGRESS 才是用户下载的实际上限，RATE_INGRESS 可略高"
      ;;
  esac

  # 入口 ifb 队列过短会在微突发时直接丢包（旧版本默认 32，实测丢 1.4%）
  local dev q
  for dev in $(ip -o link show 2>/dev/null | awk -F': ' '$2 ~ /^ifb[0-9]+$/ {print $2}'); do
    q=$(cat "/sys/class/net/$dev/tx_queue_len" 2>/dev/null)
    if [ -n "$q" ] && [ "$q" -lt 1000 ]; then
      printf '  %b!%b %s 队列长度仅 %s 个包，入口容易丢包；重新 apply 会自动改为 1000\n' "$Y" "$R" "$dev" "$q"
    fi
  done
  hr
  if [ -r "$CONF" ]; then
    load_conf
    if [ -z "${RATE_EGRESS:-}" ] && [ -z "${RATE_INGRESS:-}" ]; then
      printf '  当前配置  : 网卡=%s  带宽=%s  方向=%s\n' "$IFACES" "$RATE" "$MODE"
    else
      printf '  当前配置  : 网卡=%s  下行=%s  上行=%s  方向=%s\n' "$IFACES" "${RATE_EGRESS:-$RATE}" "${RATE_INGRESS:-$RATE}" "$MODE"
    fi
  else
    dim "  当前配置  : 尚未配置"
  fi
  printf '  整形状态  : '
  if is_active; then printf '%b运行中%b\n' "$G" "$R"; else printf '%b未启用%b\n' "$Y" "$R"; fi
  printf '  自启服务  : '
  if systemctl is-enabled cake-fairshare >/dev/null 2>&1; then
    printf '%b已开启%b\n' "$G" "$R"
  else
    printf '未开启\n'
  fi
}

show_status() {
  local ifc ifb
  say ""
  if [ ! -r "$CONF" ]; then note "尚未配置，无状态可看"; return 0; fi
  load_conf
  if [ -n "${NODE_NAME:-}" ]; then say "${B}$NODE_NAME${R}"; fi
  for ifc in $IFACES; do
    if ! ip link show "$ifc" >/dev/null 2>&1; then bad "$ifc 不存在"; continue; fi
    say "${B}$ifc  （出口）${R}"
    tc -s qdisc show dev "$ifc" | sed 's/^/    /'
    ifb=$(get_state "$ifc" IFB)
    if [ -n "$ifb" ] && ip link show "$ifb" >/dev/null 2>&1; then
      say ""
      say "${B}$ifb  （入口）${R}  ${D}qlen=$(cat "/sys/class/net/$ifb/tx_queue_len" 2>/dev/null)${R}"
      tc -s qdisc show dev "$ifb" | sed 's/^/    /'
    fi
    say ""
  done
  dim "  判读：backlog 长期 0 = 没到上限；backlog 持续堆积 / drops 增长 = 正在压制。"
  dim "        overlimits 只是被整形器调度过的包数，不等于超速次数，别当比例看。"
}

menu_monitor() {
  local act
  load_conf
  say ""
  say "${B}实时监控${R}"
  hr
  say "  1) 总体：整机上下行速率 + 队列计数"
  say "  2) 按客户端：每个 IP 的实时上下行、连接数、估算份额    ← 新"
  read -rp "选择 [默认 2]: " act
  case "${act:-2}" in
    1) monitor ;;
    *) monitor_clients ;;
  esac
}

client_snapshot() {
  # 输出每行 "ip 下行字节 上行字节 连接数"
  # 下行 = 服务器发给客户端（bytes_sent），上行 = 客户端发来（bytes_received）
  # 只统计本地端口是本机监听端口的连接，排除 22，
  # 否则会把 XrayR 出站到目标站的连接也算进来。
  # 监听端口集合由调用方传入（一次采集里不会变），省掉每帧一次 ss 调用。
  local lports="${1:-}"
  [ -n "$lports" ] || lports=$(ss -Hltn 2>/dev/null | awk '{print $4}' | sed -E 's/.*://' | grep -vx '22' | sort -u | tr '\n' ',')
  [ -n "$lports" ] || return 0
  ss -Htni state established 2>/dev/null | awk -v lp=",$lports" '
    NF >= 4 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /:[0-9]+$/ && $4 ~ /:[0-9]+$/ {
      n = split($3, a, ":")
      if (index(lp, "," a[n] ",") > 0) {
        ip = $4
        sub(/:[0-9]+$/, "", ip)
        gsub(/^\[/, "", ip); gsub(/\]$/, "", ip); sub(/^::ffff:/, "", ip)
        cur = ip
        C[ip]++
      } else {
        cur = ""
      }
      next
    }
    cur != "" && /bytes_sent:|bytes_received:/ {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^bytes_sent:/) { v = $i; sub(/^bytes_sent:/, "", v); S[cur] += v + 0 }
        else if ($i ~ /^bytes_received:/) { v = $i; sub(/^bytes_received:/, "", v); R[cur] += v + 0 }
      }
    }
    END { for (k in C) printf "%s %d %d %d\n", k, S[k], R[k], C[k] }
  '
}

# 解析 tc -s qdisc show：按 dev 名分别取 backlog 字节数
QD_AWK='
  /^qdisc/ {
    cur = ""; k = 0
    for (i = 1; i <= NF; i++) if ($i == "dev") k = i + 1
    if (k > 0) cur = $k
  }
  /backlog/ {
    if (cur == a && ea == "") ea = $2
    if (cur == b && eb == "") eb = $2
  }
  END {
    sub(/b$/, "", ea); sub(/b$/, "", eb)
    printf "%s %s\n", (ea == "" ? 0 : ea), (eb == "" ? 0 : eb)
  }'

monitor_clients() {
  require_root
  load_conf
  local ifc interval="${1:-2}" rows="${2:-10}" cap_e cap_i f1 f2 f3 t1 t2 stop=0 eb ib ifb lports ln l2
  ifc=$(printf '%s' "$IFACES" | awk '{print $1}')
  [ -n "$ifc" ] || ifc=$(primary_iface)
  [ -n "$ifc" ] || { note "没有可用网卡"; return 1; }
  case "$interval" in '' | *[!0-9]*) interval=2 ;; esac
  [ "$interval" -ge 1 ] || interval=1
  case "$rows" in '' | *[!0-9]*) rows=10 ;; esac
  [ "$rows" -ge 3 ] 2>/dev/null || rows=10
  [ "$rows" -le 40 ] 2>/dev/null || rows=40
  cap_e=$(unit_num "${RATE_EGRESS:-$RATE}")
  cap_i=$(unit_num "${RATE_INGRESS:-$RATE}")

  f1=$(mktemp) || return 1
  f2=$(mktemp) || { rm -f "$f1"; return 1; }
  f3=$(mktemp) || { rm -f "$f1" "$f2"; return 1; }
  # 监听端口在一次观察期间不会变，算一次就够
  local lports
  lports=$(ss -Hltn 2>/dev/null | awk '{print $4}' | sed -E 's/.*://' | grep -vx '22' | sort -u | tr '\n' ',')
  [ -n "$lports" ] || { note "没找到正在监听的代理端口（XrayR 没跑？）"; rm -f "$f1" "$f2" "$f3"; return 1; }
  ifb=$(get_state "$ifc" IFB)
  trap 'stop=1' INT
  # 只在一开始清一次屏。之后每帧把光标移回左上角就地覆盖，
  # 不要再 clear —— 先清空再重画会让整屏闪一下，看起来一闪一闪的。
  if [ -t 1 ]; then clear; fi
  while [ "$stop" -eq 0 ]; do
    # EPOCHREALTIME 是 bash 内建，比 date 少 fork 两次
    if [ -n "${EPOCHREALTIME:-}" ]; then t1=${EPOCHREALTIME/./}; else t1=$(date +%s%6N); fi
    client_snapshot "$lports" >"$f1"
    sleep "$interval"
    if [ -n "${EPOCHREALTIME:-}" ]; then t2=${EPOCHREALTIME/./}; else t2=$(date +%s%6N); fi
    client_snapshot "$lports" >"$f2"
    {
    say "${B}客户端实时带宽${R}  ${D}$ifc   上限 下行 ${cap_e} / 上行 ${cap_i} Mbps   Ctrl-C 退出${R}"
    hr
    # 表头用 shell 手写而不是 awk 的 %-20s：printf 按字节补齐，
    # 中文是 3 字节但只占 2 列宽，交给它排必然错位。
    say "  客户端 IP            连接       下行       上行       合计  占份额"
    say "  --------------------  ----  ---------  ---------  ---------  -------"
    awk -v t="$t1" -v t2="$t2" -v ce="$cap_e" -v TBL="$rows" '
      BEGIN { dt = (t2 - t) / 1000000; if (dt <= 0) dt = 1 }
      FNR == NR { s1[$1] = $2; r1[$1] = $3; next }
      {
        ip = $1
        dn = ($2 - (ip in s1 ? s1[ip] : $2)) * 8 / dt / 1000000
        up = ($3 - (ip in s1 ? r1[ip] : $3)) * 8 / dt / 1000000
        if (dn < 0) dn = 0
        if (up < 0) up = 0
        n++
        IP[n] = ip; DN[ip] = dn; UP[ip] = up; CN[ip] = $4
        if (dn + up >= 0.05) act++
        TD += dn; TU += up
      }
      END {
        # 按合计速率降序
        for (i = 1; i <= n; i++) {
          bi = i
          for (j = i + 1; j <= n; j++)
            if (DN[IP[j]] + UP[IP[j]] > DN[IP[bi]] + UP[bi]) bi = j
          k = IP[i]; IP[i] = IP[bi]; IP[bi] = k
        }
        sh = (act > 0) ? ce / act : 0

        # 有流量的排前面（按合计速率降序），没流量的排后面（按连接数降序）
        a = 0
        b = 0
        for (i = 1; i <= n; i++) {
          ip = IP[i]
          if (DN[ip] + UP[ip] >= 0.05) { a++; A[a] = ip }
          else { b++; B[b] = ip }
        }
        for (i = 1; i <= b; i++) {
          bi = i
          for (j = i + 1; j <= b; j++) if (CN[B[j]] > CN[B[bi]]) bi = j
          k = B[i]; B[i] = B[bi]; B[bi] = k
        }
        r = 0
        for (i = 1; i <= a; i++) { r++; RIP[r] = A[i]; RACT[r] = 1 }
        for (i = 1; i <= b; i++) { r++; RIP[r] = B[i]; RACT[r] = 0 }

        # 表格固定占 TBL 行。否则客户端数量一变，下面的汇总行就跟着上下跳，
        # 盯着看很晃眼。超出部分折成一行提示。
        if (r == 0) {
          printf "  （当前没有任何客户端连接）\n"
          used = 1
        } else {
          show = (r > TBL) ? TBL - 1 : r
          for (i = 1; i <= show; i++) {
            ip = RIP[i]
            if (RACT[i]) {
              pct = (sh > 0) ? (DN[ip] + UP[ip]) * 100 / sh : 0
              printf "  %-20s %4d %10.2f %10.2f %10.2f %5.0f%%\n", ip, CN[ip], DN[ip], UP[ip], DN[ip] + UP[ip], pct
            } else {
              printf "  %-20s %4d %10s %10s %10s  空载\n", ip, CN[ip], "-", "-", "-"
            }
          }
          used = show
          if (r > TBL) {
            printf "  ... 另有 %d 个客户端未显示（共 %d 个在线，其中 %d 个在传数据）\n", r - show, r, a
            used++
          }
        }
        for (i = used; i < TBL; i++) printf "\n"

        # 汇总固定三行，不随客户端数量增减
        printf "\n"
        printf "  活跃客户端 %d 个（有流量的）   合计 下行 %.2f / 上行 %.2f Mbps\n", act, TD, TU
        if (act > 0 && ce > 0)
          printf "  每人估算份额 %.1f Mbps（%d ÷ %d）   出口占用 %.0f%%\n", sh, ce, act, TD * 100 / ce
        else
          printf "  每人估算份额 --（当前没有客户端在传数据）   出口占用 0%%\n"
        if (n > act)
          printf "  另有 %d 个客户端连着但没有流量（不占份额）\n", n - act
        else
          printf "  所有在线的客户端都有流量\n"
      }' "$f1" "$f2"
    hr
    # 一次 tc 同时取出口和入口的积压，别为两个数起两次进程。
    # awk 脚本必须先放进单引号变量：直接内联进 "$(...)" 时，
    # 里面的 $(i + 1) 和 $0 会被 bash 当成本机的命令替换／变量先展开掉。
    read -r eb ib <<<"$(tc -s qdisc show 2>/dev/null | awk -v a="$ifc" -v b="$ifb" "$QD_AWK")"
    dim "  出口队列积压 ${eb:-0} B   入口积压 ${ib:-0} B   （长期为 0 = 没到上限）"
    } >"$f3"
    # 就地覆盖。整帧先拼成一个字符串再一次性写出：
    # 逐行 printf 在 SSH 上会分成多次写，容易出现半帧撕裂的观感。
    # 每行尾部加 ESC[K，数字变短时不会留下上一帧的残字。
    if [ -t 1 ]; then
      ln=''
      while IFS= read -r l2; do ln+="$l2"$'\033[K\n'; done <"$f3"
      printf '\033[H%s' "$ln"
    else
      cat "$f3"
    fi
  done
  trap - INT
  rm -f "$f1" "$f2" "$f3"
  say ""
}

monitor() {
  load_conf
  local ifc="${1:-}"
  [ -n "$ifc" ] || ifc=$(printf '%s' "$IFACES" | awk '{print $1}')
  [ -n "$ifc" ] || { note "没有可用网卡"; return 1; }
  local rx1 tx1 rx2 tx2 t1 t2 dt stop=0
  trap 'stop=1' INT
  if [ -t 1 ]; then clear; fi
  while [ "$stop" -eq 0 ]; do
    t1=$(date +%s%N)
    read -r rx1 tx1 < <(awk -v d="$ifc" '$1==d":" {print $2, $10}' /proc/net/dev)
    sleep 2
    t2=$(date +%s%N)
    read -r rx2 tx2 < <(awk -v d="$ifc" '$1==d":" {print $2, $10}' /proc/net/dev)
    dt=$(awk -v a="$t1" -v b="$t2" 'BEGIN{print (b-a)/1000000000}')
    if [ -t 1 ]; then printf '\033[H'; fi
    say "${B}实时监控  $ifc${R}   ${D}(Ctrl-C 退出)${R}"
    hr
    awk -v a="$rx1" -v b="$rx2" -v c="$tx1" -v d="$tx2" -v t="$dt" 'BEGIN{
      if (t <= 0) t = 1;
      printf "  下行 %.1f Mbps     上行 %.1f Mbps\n", (b-a)*8/t/1000000, (d-c)*8/t/1000000
    }'
    hr
    tc -s qdisc show dev "$ifc" | sed 's/^/  /'
    # 这一块行数可能变少，擦掉残留
    if [ -t 1 ]; then printf '\033[J'; fi
  done
  trap - INT
  say ""
}

# --------------------------------------------------- 流量统计 / IP 管理 ----
# 采样数据按天存放，行格式（TAB 分隔）：
#   clients_YYYYMMDD.tsv   HH:MM  客户端IP  下行字节  上行字节  连接数
#   dests_YYYYMMDD.tsv     HH:MM  目标IP    下行字节  上行字节
# 默认统计区间是当天 00:00 到现在，也可以输入日期/时间或 all 看全部保留数据。

flow_listen_ports() {
  ss -Hltn 2>/dev/null | awk '{print $4}' | sed -E 's/.*://' | grep -vx '22' | sort -u | tr '\n' ','
}

flow_client_snapshot() {
  # 输出 "客户端IP 下行字节 上行字节 连接数"
  # 有本机监听端口（XrayR / realm 等）时用 ss 按端口统计；纯 DNAT 中转机退化为 conntrack。
  local lp
  lp=$(flow_listen_ports)
  if [ -n "$lp" ]; then
    client_snapshot "$lp"
  else
    flow_ct_snapshot
  fi
}

flow_ct_snapshot() {
  # 纯 iptables DNAT 中转机：用户连接在内核转发、没有本地 socket，只能读 conntrack 计数
  [ -r /proc/net/nf_conntrack ] || return 1
  local localips
  localips=$(ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr '\n' '|' | sed 's/|$//')
  awk -v lre="^(${localips:-127.0.0.1})$" '
    /^ipv4/ && ($3 == "tcp" || $3 == "udp") {
      nb = 0; ns = 0; src = ""; dp = ""; b1 = 0; b2 = 0
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^src=/ && ns == 0) { ns = 1; src = substr($i, 5) }
        if ($i ~ /^dport=/ && dp == "") { dp = substr($i, 7) }
        if ($i ~ /^bytes=/) { nb++; v = substr($i, 7) + 0; if (nb == 1) b1 = v; else if (nb == 2) b2 = v }
      }
      if (src == "" || dp == "22" || nb < 2) next
      if (src ~ lre) next
      D[src] += b2; U[src] += b1; C[src]++
    }
    END { for (k in C) printf "%s %d %d %d\n", k, D[k], U[k], C[k] }
  ' /proc/net/nf_conntrack
}

flow_dest_snapshot() {
  # 节点机：统计代理进程（XrayR / v2ray / sing-box 等）出站连接到各目标 IP 的字节
  # 输出 "目标IP 下行字节 上行字节"（下行=从目标站收到，上行=发往目标站）
  local lp
  lp=$(flow_listen_ports)
  ss -Htnip state established 2>/dev/null | awk -v lp=",$lp" '
    NF >= 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /:[0-9]+$/ && $4 ~ /:[0-9]+$/ {
      port = $3; sub(/^.*:/, "", port)
      ip = $4
      if (ip ~ /^\[/) { sub(/^\[/, "", ip); sub(/\]:[0-9]+$/, "", ip) }
      else { sub(/:[0-9]+$/, "", ip); sub(/^::ffff:/, "", ip) }
      cur = ""
      if ($0 ~ /users:/ && $0 ~ /"(XrayR|Xray|xray|v2ray|v2raya|sing-box|hysteria|mihomo|clash)"/) {
        if (index(lp, "," port ",") == 0 && ip !~ /^(127\.|::1|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/) cur = ip
      }
      next
    }
    cur != "" && /bytes_sent:|bytes_received:/ {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^bytes_sent:/) { v = $i; sub(/^bytes_sent:/, "", v); S[cur] += v + 0 }
        else if ($i ~ /^bytes_received:/) { v = $i; sub(/^bytes_received:/, "", v); R[cur] += v + 0 }
      }
    }
    END { for (k in S) printf "%s %d %d\n", k, R[k], S[k] }
  '
}

flow_sample_once() {
  # 每分钟跑一次：把与上次采样的差值写入当天文件，首次只建立基线
  require_root
  mkdir -p "$FLOW_DIR" 2>/dev/null || return 0
  local day hm cstate dstate snap
  day=$(date '+%Y%m%d'); hm=$(date '+%H:%M')
  cstate="$FLOW_DIR/state_clients"
  dstate="$FLOW_DIR/state_dests"

  snap=$(flow_client_snapshot 2>/dev/null)
  if [ -n "$snap" ]; then
    if [ -r "$cstate" ]; then
      printf '%s\n' "$snap" | awk -v hm="$hm" '
        FNR == NR { p[$1] = $2 " " $3; next }
        {
          ip = $1; d = $2 + 0; u = $3 + 0; c = $4 + 0
          old = (ip in p) ? p[ip] : ""
          if (old == "") { dd = d; du = u }
          else {
            split(old, a, " "); dd = d - a[1]; du = u - a[2]
            if (dd < 0) dd = 0; if (du < 0) du = 0
          }
          if (dd > 0 || du > 0) printf "%s\t%s\t%d\t%d\t%d\n", hm, ip, dd, du, c
        }' "$cstate" <(printf '%s\n' "$snap") >>"$FLOW_DIR/clients_${day}.tsv"
    fi
    printf '%s\n' "$snap" >"${cstate}.tmp" && mv "${cstate}.tmp" "$cstate"
  fi

  snap=$(flow_dest_snapshot 2>/dev/null)
  if [ -n "$snap" ]; then
    if [ -r "$dstate" ]; then
      printf '%s\n' "$snap" | awk -v hm="$hm" '
        FNR == NR { p[$1] = $2 " " $3; next }
        {
          ip = $1; d = $2 + 0; u = $3 + 0
          old = (ip in p) ? p[ip] : ""
          if (old == "") { dd = d; du = u }
          else {
            split(old, a, " "); dd = d - a[1]; du = u - a[2]
            if (dd < 0) dd = 0; if (du < 0) du = 0
          }
          if (dd > 0 || du > 0) printf "%s\t%s\t%d\t%d\n", hm, ip, dd, du
        }' "$dstate" <(printf '%s\n' "$snap") >>"$FLOW_DIR/dests_${day}.tsv"
    fi
    printf '%s\n' "$snap" >"${dstate}.tmp" && mv "${dstate}.tmp" "$dstate"
  fi

  find "$FLOW_DIR" -maxdepth 1 -type f -name 'clients_*.tsv' -mtime +$((DATA_KEEP_DAYS - 1)) -delete 2>/dev/null
  find "$FLOW_DIR" -maxdepth 1 -type f -name 'dests_*.tsv' -mtime +$((DATA_KEEP_DAYS - 1)) -delete 2>/dev/null
  return 0
}

install_flow_timer() {
  cat >"$FLOW_UNIT" <<'EOF'
[Unit]
Description=Sample CAKE per-IP and destination traffic
After=cake-fairshare.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/cake-fairshare flow-sample
EOF
  cat >"${FLOW_UNIT%.service}.timer" <<'EOF'
[Unit]
Description=Sample per-IP traffic every minute

[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=1s
Unit=cake-fairshare-flow.service

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now cake-fairshare-flow.timer >/dev/null 2>&1
  systemctl try-restart cake-fairshare-flow.timer >/dev/null 2>&1
  # 纯 DNAT 中转机需要 conntrack 计数，能开就开
  if [ -w /proc/sys/net/netfilter/nf_conntrack_acct ]; then
    local SYSCTL
    SYSCTL=$(command -v sysctl 2>/dev/null || echo /usr/sbin/sysctl)
    [ -x "$SYSCTL" ] && "$SYSCTL" -w net.netfilter.nf_conntrack_acct=1 >/dev/null 2>&1 || true
    echo 'net.netfilter.nf_conntrack_acct=1' >/etc/sysctl.d/99-cake-flow.conf 2>/dev/null || true
  fi
}

flow_short_ip() {
  local s="$1" w="${2:-16}"
  if [ "${#s}" -le "$w" ]; then printf '%s' "$s"; else printf '%s..' "${s:0:$((w - 2))}"; fi
}

flow_fmt_bytes() {
  awk -v b="${1:-0}" 'BEGIN{
    if (b >= 1073741824) printf "%.2f GB", b/1073741824
    else if (b >= 1048576) printf "%.1f MB", b/1048576
    else if (b >= 1024) printf "%.0f KB", b/1024
    else printf "%d B", b
  }'
}

flow_domain_of() {
  local ip="$1" cache="$FLOW_DIR/dns_cache.tsv" host=""
  if [ -r "$cache" ]; then
    host=$(awk -F'\t' -v ip="$ip" '$1 == ip { print $2; exit }' "$cache")
    if [ -n "$host" ]; then printf '%s\n' "$host"; return 0; fi
  fi
  host=$(getent hosts "$ip" 2>/dev/null | awk 'NR == 1 { print $2 }')
  [ -n "$host" ] || host="-"
  printf '%s\t%s\n' "$ip" "$host" >>"$cache" 2>/dev/null
  printf '%s\n' "$host"
}

flow_service_label() {
  local h="$1"
  [ -n "$h" ] && [ "$h" != "-" ] || { printf '未知'; return 0; }
  h=$(printf '%s' "$h" | tr 'A-Z' 'a-z')
  # shellcheck disable=SC2221,SC2222
  case "$h" in
    *googlevideo.com* | *youtube.com* | *ytimg.com* | *youtu.be*) printf 'YouTube' ;;
    *1e100.net* | *google.com* | *googleapis.com* | *gstatic.com* | *googleusercontent.com* | *ggpht.com* | *gvt1.com*) printf 'Google' ;;
    *twimg.com* | *twitter.com* | *x.com* | *t.co*) printf 'X/Twitter' ;;
    *fbcdn.net* | *facebook.com* | *instagram.com* | *cdninstagram.com*) printf 'Facebook/Instagram' ;;
    *tiktokcdn.com* | *tiktokv.com* | *tiktok.com* | *byteoversea.com* | *ibytedtos.com*) printf 'TikTok' ;;
    *telegram.org* | *t.me* | *telesco.pe* | *cdn-telegram.org*) printf 'Telegram' ;;
    *nflxvideo.net* | *netflix.com* | *nflximg.net*) printf 'Netflix' ;;
    *whatsapp.net* | *whatsapp.com*) printf 'WhatsApp' ;;
    *github.com* | *githubusercontent.com*) printf 'GitHub' ;;
    *openai.com* | *oaistatic.com* | *oaiusercontent.com* | *chatgpt.com*) printf 'OpenAI/ChatGPT' ;;
    *cloudflare.com* | *cloudflare-dns.com* | *cloudflare.net*) printf 'Cloudflare' ;;
    *apple.com* | *icloud.com* | *mzstatic.com* | *cdn-apple.com*) printf 'Apple' ;;
    *microsoft.com* | *live.com* | *msn.com* | *office.com* | *windows.net*) printf 'Microsoft' ;;
    *discord.com* | *discordapp.com* | *discord.gg*) printf 'Discord' ;;
    *spotify.com* | *scdn.co*) printf 'Spotify' ;;
    *twitch.tv* | *ttvnw.net*) printf 'Twitch' ;;
    *bilibili.com* | *hdslb.com*) printf 'Bilibili' ;;
    *qq.com* | *qpic.cn* | *gtimg.cn*) printf 'Tencent/QQ' ;;
    *aliyun.com* | *alicdn.com* | *taobao.com* | *tmall.com*) printf 'Alibaba' ;;
    *amazonaws.com* | *cloudfront.net*) printf 'AWS/CloudFront' ;;
    *) printf '%s' "$h" ;;
  esac
}

flow_ip_hint() {
  # PTR 查不到时的兜底：常见大厂/ CDN 的 IP 段归属
  local ip="$1"
  case "$ip" in
    2a04:4e4* | 2a04:4e5* | 2a04:4e6*) printf 'Fastly'; return 0 ;;
    2606:4700:* | 2803:f800:* | 2400:cb00:* | 2a06:98c0:*) printf 'Cloudflare'; return 0 ;;
    2607:f8b0:* | 2a00:1450:* | 2404:6800:* | 2001:4860:*) printf 'Google'; return 0 ;;
    *:*) return 0 ;;
  esac
  awk -v ip="$ip" '
    function toint(s, a) { split(s, a, "."); return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] }
    BEGIN {
    list = "142.250.0.0/15:Google/YouTube," \
           "172.217.0.0/16:Google," \
           "216.58.192.0/19:Google," \
           "74.125.0.0/16:Google," \
           "173.194.0.0/16:Google," \
           "209.85.128.0/17:Google," \
           "216.239.32.0/19:Google," \
           "64.233.160.0/19:Google," \
           "108.177.0.0/17:Google," \
           "172.64.0.0/13:Cloudflare," \
           "104.16.0.0/13:Cloudflare," \
           "162.158.0.0/15:Cloudflare," \
           "151.101.0.0/16:Fastly," \
           "199.232.0.0/16:Fastly," \
           "140.248.0.0/16:Fastly," \
           "23.235.32.0/20:Fastly," \
           "104.244.42.0/24:X/Twitter," \
           "199.16.156.0/22:X/Twitter," \
           "199.59.148.0/22:X/Twitter," \
           "31.13.64.0/18:Facebook," \
           "157.240.0.0/16:Facebook," \
           "69.171.224.0/19:Facebook," \
           "66.220.144.0/20:Facebook," \
           "149.154.160.0/20:Telegram," \
           "91.108.4.0/22:Telegram," \
           "91.108.56.0/22:Telegram," \
           "185.89.218.0/23:Telegram"
    x = toint(ip); n = split(list, L, ",")
    for (i = 1; i <= n; i++) {
      split(L[i], p, ":"); split(p[1], c, "/")
      pre = c[2] + 0; sz = 2 ^ (32 - pre); base = toint(c[1])
      if (int(x / sz) == int(base / sz)) { print p[2]; exit }
    }
  }'
}

flow_report_prompt_range() {
  local def_from def_to s e sk ek
  def_from=$(date '+%F 00:00')
  def_to=$(date '+%F %H:%M')
  say ""
  say "  统计时间段（默认：今天 00:00 到现在；输入日期或 '日期 时间'，输入 all 表示全部保留数据）"
  read -rp "  开始时间 [${def_from}]: " s
  read -rp "  结束时间 [${def_to}]: " e
  if [ "$s" = "all" ] || [ "$e" = "all" ]; then
    FLOW_START_KEY="0"; FLOW_END_KEY="999999999999"; FLOW_RANGE_DESC="全部保留记录"
    return 0
  fi
  s="${s:-$def_from}"; e="${e:-$def_to}"
  case "$s" in *" "*) ;; *) s="$s 00:00" ;; esac
  case "$e" in *" "*) ;; *) e="$e 23:59" ;; esac
  sk=$(date -d "$s" '+%Y%m%d%H%M' 2>/dev/null) || { bad "开始时间格式无法识别：$s"; return 1; }
  ek=$(date -d "$e" '+%Y%m%d%H%M' 2>/dev/null) || { bad "结束时间格式无法识别：$e"; return 1; }
  if [ "$sk" -gt "$ek" ]; then bad "开始时间不能晚于结束时间"; return 1; fi
  FLOW_START_KEY="$sk"; FLOW_END_KEY="$ek"; FLOW_RANGE_DESC="$s ~ $e"
  return 0
}

flow_show_clients() {
  local f files=() out
  for f in "$FLOW_DIR"/clients_*.tsv; do [ -r "$f" ] && files+=("$f"); done
  if [ "${#files[@]}" -eq 0 ]; then
    note "还没有客户端流量采样数据（先在菜单第 7 项开启采样，等 1~2 分钟）"
    return 0
  fi
  out=$(awk -F'\t' -v s="$FLOW_START_KEY" -v e="$FLOW_END_KEY" '
    function hb(b) {
      if (b >= 1073741824) return sprintf("%.2f GB", b/1073741824)
      if (b >= 1048576) return sprintf("%.1f MB", b/1048576)
      if (b >= 1024) return sprintf("%.0f KB", b/1024)
      return sprintf("%d B", b)
    }
    {
      day = FILENAME; sub(/^.*clients_/, "", day); sub(/\.tsv$/, "", day)
      t = $1; gsub(":", "", t); k = day t
      if (k < s || k > e) next
      ip = $2; D[ip] += $3; U[ip] += $4
      if ($5 + 0 > M[ip]) M[ip] = $5 + 0
      T[ip] = D[ip] + U[ip]; any = 1
    }
    END {
      if (!any) exit
      for (ip in T) { n++; A[n] = ip }
      for (i = 1; i <= n; i++) {
        bi = i
        for (j = i + 1; j <= n; j++) if (T[A[j]] > T[A[bi]]) bi = j
        tmp = A[i]; A[i] = A[bi]; A[bi] = tmp
      }
      if (n > 30) n = 30
      for (i = 1; i <= n; i++) {
        ip = A[i]
        ipd = (length(ip) > 20) ? substr(ip, 1, 18) ".." : ip
        printf "  %-20s %10s %10s %10s %8d\n", ipd, hb(D[ip]), hb(U[ip]), hb(T[ip]), M[ip]
      }
    }' "${files[@]}")
  if [ -z "$out" ]; then note "该时间段没有客户端流量记录"; return 0; fi
  say ""
  say "  ${B}客户端 IP 流量排行${R} ${D}（$FLOW_RANGE_DESC）${R}"
  say "  客户端 IP                  下载       上传       合计 峰值连接"
  say "  --------------------  ---------  ---------  ---------  --------"
  printf '%s\n' "$out"
}

flow_show_dests() {
  local f files=() raw ip down up total host svc hint label
  for f in "$FLOW_DIR"/dests_*.tsv; do [ -r "$f" ] && files+=("$f"); done
  if [ "${#files[@]}" -eq 0 ]; then
    note "还没有目标流量采样数据（中转机/未跑代理进程时看不到最终访问目标）"
    return 0
  fi
  raw=$(awk -F'\t' -v s="$FLOW_START_KEY" -v e="$FLOW_END_KEY" '
    {
      day = FILENAME; sub(/^.*dests_/, "", day); sub(/\.tsv$/, "", day)
      t = $1; gsub(":", "", t); k = day t
      if (k < s || k > e) next
      ip = $2; D[ip] += $3; U[ip] += $4; T[ip] = D[ip] + U[ip]; any = 1
    }
    END {
      if (!any) exit
      for (ip in T) { n++; A[n] = ip }
      for (i = 1; i <= n; i++) {
        bi = i
        for (j = i + 1; j <= n; j++) if (T[A[j]] > T[A[bi]]) bi = j
        tmp = A[i]; A[i] = A[bi]; A[bi] = tmp
      }
      if (n > 20) n = 20
      for (i = 1; i <= n; i++) printf "%s\t%d\t%d\t%d\n", A[i], D[A[i]], U[A[i]], T[A[i]]
    }' "${files[@]}")
  if [ -z "$raw" ]; then note "该时间段没有目标流量记录"; return 0; fi
  say ""
  say "  ${B}流量去向（目标 IP / 域名）${R} ${D}（$FLOW_RANGE_DESC）${R}"
  say "  目标 IP           域名 / 服务                         下载       上传       合计"
  say "  ----------------  ----------------------------  ---------  ---------  ---------"
  while IFS=$'\t' read -r ip down up total; do
    host=$(flow_domain_of "$ip")
    hint=$(flow_ip_hint "$ip")
    if [ -n "$host" ] && [ "$host" != "-" ]; then
      svc=$(flow_service_label "$host")
      if [ "$svc" != "$host" ]; then label="$svc"; else label="$host"; fi
    elif [ -n "$hint" ]; then
      label="$hint"
    else
      label="未知"
    fi
    printf '  %-16s  %-28s  %10s %10s %10s\n' "$(flow_short_ip "$ip" 16)" "${label:0:28}" \
      "$(flow_fmt_bytes "$down")" "$(flow_fmt_bytes "$up")" "$(flow_fmt_bytes "$total")"
  done <<<"$raw"
  say ""
  dim "  域名来自反向解析（PTR）+ 常见服务识别；显示的是 IP 级归属，CDN 共享 IP 不一定等于具体网站"
}

flow_report() {
  local what="${1:-both}" yn
  if ! systemctl is-enabled cake-fairshare-flow.timer >/dev/null 2>&1; then
    note "流量统计采样还没开启（需要每分钟采样才能统计历史）"
    read -rp "  现在开启？[Y/n]: " yn
    case "${yn:-Y}" in
      n | N) return 0 ;;
      *)
        if install_flow_timer; then
          ok "已开启流量采样（约 1 分钟后开始有数据）"
        else
          bad "开启失败，排查： systemctl status cake-fairshare-flow.timer"
          return 1
        fi
        ;;
    esac
  fi
  flow_report_prompt_range || return 1
  [ "$what" = "dests" ] || flow_show_clients
  [ "$what" = "clients" ] || flow_show_dests
  say ""
  dim "  数据目录：$FLOW_DIR（保留 $DATA_KEEP_DAYS 天）；中转机只能看到上游节点，最终访问目标请在出口节点查看"
  dim "  注：本页按每分钟 ss 采样差分统计，短连接会漏计、绝对值偏低；精确总量与去向请看菜单 10)"
}

valid_ipv4_cidr() {
  local v="$1" ip prefix
  case "$v" in */*) ip="${v%/*}"; prefix="${v#*/}" ;; *) ip="$v"; prefix=32 ;; esac
  case "$prefix" in '' | *[!0-9]*) return 1 ;; esac
  [ "$prefix" -ge 8 ] && [ "$prefix" -le 32 ] 2>/dev/null || return 1
  printf '%s\n' "$ip" | awk -F. 'NF == 4 {
    for (i = 1; i <= 4; i++) {
      if ($i == "" || $i !~ /^[0-9]+$/ || $i + 0 > 255) exit 1
    }
    exit 0
  } { exit 1 }' || return 1
  case "$ip" in 127.*|0.*) return 1 ;; esac
  return 0
}

guard_conf_has_rules() {
  [ -r "$GUARD_CONF" ] && grep -qvE '^[[:space:]]*(#|$)' "$GUARD_CONF"
}

guard_clear() {
  local IPT
  IPT=$(command -v iptables 2>/dev/null || echo /usr/sbin/iptables)
  [ -x "$IPT" ] || return 0
  "$IPT" -w -D INPUT -j "$GUARD_CHAIN" 2>/dev/null || true
  "$IPT" -w -D FORWARD -j "$GUARD_CHAIN" 2>/dev/null || true
  "$IPT" -w -F "$GUARD_CHAIN" 2>/dev/null || true
  "$IPT" -w -X "$GUARD_CHAIN" 2>/dev/null || true
}

guard_sync() {
  # 把 GUARD_CONF 里的封禁/限速重建到独立链 CAKE_GUARD，并挂到 INPUT/FORWARD
  local IPT line n=0 rate maxconn
  IPT=$(command -v iptables 2>/dev/null || echo /usr/sbin/iptables)
  [ -x "$IPT" ] || { bad "找不到 iptables"; return 1; }
  mkdir -p "$CONF_DIR" 2>/dev/null
  if ! guard_conf_has_rules; then
    guard_clear
    return 0
  fi
  "$IPT" -w -N "$GUARD_CHAIN" 2>/dev/null || true
  "$IPT" -w -F "$GUARD_CHAIN" || return 1
  "$IPT" -w -C INPUT -j "$GUARD_CHAIN" 2>/dev/null || "$IPT" -w -I INPUT 1 -j "$GUARD_CHAIN" || return 1
  "$IPT" -w -C FORWARD -j "$GUARD_CHAIN" 2>/dev/null || "$IPT" -w -I FORWARD 1 -j "$GUARD_CHAIN" || return 1
  while IFS= read -r line; do
    case "$line" in '' | \#*) continue ;; esac
    # shellcheck disable=SC2086
    set -- $line
    case "${1:-}" in
      block)
        [ -n "${2:-}" ] || continue
        "$IPT" -w -A "$GUARD_CHAIN" -s "$2" -j DROP || return 1
        "$IPT" -w -A "$GUARD_CHAIN" -d "$2" -j DROP || return 1
        ;;
      limit)
        [ -n "${2:-}" ] || continue
        n=$((n + 1))
        rate="${3:-0}"; maxconn="${4:-0}"
        case "$rate" in '' | *[!0-9]*) rate=0 ;; esac
        case "$maxconn" in '' | *[!0-9]*) maxconn=0 ;; esac
        if [ "$rate" -gt 0 ]; then
          "$IPT" -w -A "$GUARD_CHAIN" -s "$2" -p tcp -m conntrack --ctstate NEW \
            -m hashlimit --hashlimit-above "${rate}/second" --hashlimit-burst "$((rate * 2))" \
            --hashlimit-mode srcip --hashlimit-name "cake_lim_$n" -j DROP || return 1
        fi
        if [ "$maxconn" -gt 0 ]; then
          "$IPT" -w -A "$GUARD_CHAIN" -s "$2" -p tcp \
            -m connlimit --connlimit-above "$maxconn" --connlimit-mask 32 \
            -j REJECT --reject-with tcp-reset || return 1
        fi
        ;;
    esac
  done <"$GUARD_CONF"
  return 0
}

guard_show() {
  say ""
  say "  当前封禁 / 限速规则："
  hr
  if ! guard_conf_has_rules; then
    say "  （无）"
    return 0
  fi
  awk '
    $1 == "block" { printf "  封禁  %s\n", $2; next }
    $1 == "limit" { printf "  限速  %s   新建连接 %s/s   最大并发 %s\n", $2, $3, $4 }
  ' "$GUARD_CONF"
  dim "  配置：$GUARD_CONF    生效规则：iptables -S $GUARD_CHAIN"
}

menu_guard_add() {
  local kind="$1" ip rate maxc yn
  say ""
  if [ "$kind" = "block" ]; then
    read -rp "  输入要封禁的 IP 或 CIDR（如 1.2.3.4 或 1.2.3.0/24）: " ip
  else
    read -rp "  输入要限速的 IP 或 CIDR: " ip
  fi
  [ -n "$ip" ] || return 0
  valid_ipv4_cidr "$ip" || { bad "格式不对（仅支持 IPv4 地址或 IPv4 CIDR，前缀 8~32）"; pause; return 1; }
  if [ "$kind" = "block" ]; then
    read -rp "  确认封禁 $ip ？（注意别把自己管理 IP 封掉）[y/N]: " yn
    case "$yn" in y | Y) ;; *) note "已取消"; pause; return 0 ;; esac
    mkdir -p "$CONF_DIR"
    printf 'block %s\n' "$ip" >>"$GUARD_CONF"
    if guard_sync; then ok "已封禁 $ip"; else bad "应用到 iptables 失败"; fi
  else
    read -rp "  每秒新建连接数上限（0=不限，默认 20）: " rate; rate="${rate:-20}"
    read -rp "  最大并发连接数上限（0=不限，默认 200）: " maxc; maxc="${maxc:-200}"
    case "$rate" in '' | *[!0-9]*) bad "请填数字"; pause; return 1 ;; esac
    case "$maxc" in '' | *[!0-9]*) bad "请填数字"; pause; return 1 ;; esac
    if [ "$rate" -le 0 ] && [ "$maxc" -le 0 ]; then bad "两项都为 0 就没有限制效果"; pause; return 1; fi
    mkdir -p "$CONF_DIR"
    printf 'limit %s %s %s\n' "$ip" "$rate" "$maxc" >>"$GUARD_CONF"
    if guard_sync; then ok "已限速：$ip 新建连接 ${rate}/s，最大并发 ${maxc}"; else bad "应用到 iptables 失败"; fi
    dim "  这是轻量限速：按源 IP 限制新建 TCP 连接速率与并发连接数，不是精确 Mbps 限速"
  fi
  pause
}

menu_guard_remove() {
  local kind="${1:-}" ip
  guard_show
  read -rp "  输入要解除的 IP/CIDR（直接回车返回）: " ip
  [ -n "$ip" ] || return 0
  if [ ! -r "$GUARD_CONF" ]; then note "没有规则"; pause; return 0; fi
  awk -v t="$ip" -v k="$kind" '{
    if (($1 == "block" || $1 == "limit") && $2 == t && (k == "" || $1 == k)) next
    print
  }' "$GUARD_CONF" >"${GUARD_CONF}.tmp" && mv "${GUARD_CONF}.tmp" "$GUARD_CONF"
  if guard_sync; then ok "已移除 $ip$([ -n "$kind" ] && printf ' 的%s' "$([ "$kind" = block ] && echo 封禁 || echo 限速)")"; else bad "同步 iptables 失败"; fi
  pause
}

# ------------------------------------------------- IPv4 / IPv6 网络开关 ----
FAMILY_CONF="${CONF_DIR}/family.conf"
FAMILY_UNIT="/etc/systemd/system/cake-fairshare-family.service"
FAMILY_NFT_TABLE="family_ctl"

family_v6_off() {
  [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" = "1" ]
}

family_v4_off() {
  command -v nft >/dev/null 2>&1 && nft list table inet "$FAMILY_NFT_TABLE" >/dev/null 2>&1
}

family_save_state() {
  mkdir -p "$CONF_DIR" 2>/dev/null
  printf 'IPV4_OFF=%s\nIPV6_OFF=%s\n' "${1:-0}" "${2:-0}" > "$FAMILY_CONF"
}

family_load_state() {
  IPV4_OFF=0
  IPV6_OFF=0
  [ -r "$FAMILY_CONF" ] || return 0
  # shellcheck disable=SC1090
  . "$FAMILY_CONF" 2>/dev/null || true
}

family_apply_v4() {
  local NFT tmp rc
  NFT=$(command -v nft 2>/dev/null || echo /usr/sbin/nft)
  [ -x "$NFT" ] || return 1
  "$NFT" delete table inet "$FAMILY_NFT_TABLE" 2>/dev/null || true
  [ "${1:-on}" = "off" ] || return 0
  tmp=$(mktemp) || return 1
  cat > "$tmp" <<'NFTEOF'
table inet family_ctl {
  chain input {
    type filter hook input priority 0; policy accept;
    iif "lo" accept
    meta nfproto ipv4 tcp dport 22 accept
    meta nfproto ipv4 drop
  }
  chain output {
    type filter hook output priority 0; policy accept;
    oif "lo" accept
    meta nfproto ipv4 tcp sport 22 accept
    meta nfproto ipv4 drop
  }
  chain forward {
    type filter hook forward priority 0; policy accept;
    meta nfproto ipv4 drop
  }
}
NFTEOF
  "$NFT" -f "$tmp"; rc=$?
  rm -f "$tmp"
  return "$rc"
}

family_restore_v6_addr() {
  # 重新开启 IPv6 时，内核不会自动恢复静态地址，按 /etc/network/interfaces 加回去
  local cfg="${1:-/etc/network/interfaces}" ifc addr gw
  ifc=$(awk '/^[[:space:]]*iface[[:space:]].*[[:space:]]inet6[[:space:]]+static/{print $2; exit}' "$cfg" 2>/dev/null || true)
  [ -n "$ifc" ] || return 0
  ip link show "$ifc" >/dev/null 2>&1 || return 0
  addr=$(awk -v i="$ifc" '
    $1 == "iface" && $2 == i && $3 == "inet6" && $4 == "static" { f = 1; next }
    $1 == "iface" { f = 0 }
    f && $1 == "address" { print $2; exit }' "$cfg" 2>/dev/null || true)
  gw=$(awk -v i="$ifc" '
    $1 == "iface" && $2 == i && $3 == "inet6" && $4 == "static" { f = 1; next }
    $1 == "iface" { f = 0 }
    f && $1 == "gateway" { print $2; exit }' "$cfg" 2>/dev/null || true)
  if [ -n "$addr" ]; then
    if ! ip -6 addr show dev "$ifc" 2>/dev/null | grep -q "inet6 ${addr}[[:space:]]"; then
      ip -6 addr add "$addr" dev "$ifc" 2>/dev/null || true
    fi
  fi
  if [ -n "$gw" ]; then
    if ! ip -6 route show default 2>/dev/null | grep -q .; then
      ip -6 route add default via "$gw" dev "$ifc" 2>/dev/null || true
    fi
  fi
  return 0
}

family_apply_v6() {
  local v=0
  [ "${1:-on}" = "off" ] && v=1
  sysctl -w "net.ipv6.conf.all.disable_ipv6=$v" >/dev/null 2>&1 || return 1
  sysctl -w "net.ipv6.conf.default.disable_ipv6=$v" >/dev/null 2>&1 || true
  if [ "$v" = "1" ]; then
    printf 'net.ipv6.conf.all.disable_ipv6=1\nnet.ipv6.conf.default.disable_ipv6=1\n' > /etc/sysctl.d/98-cake-fairshare-ipv6.conf
  else
    rm -f /etc/sysctl.d/98-cake-fairshare-ipv6.conf
    family_restore_v6_addr || true
  fi
  return 0
}

family_install_unit() {
  mkdir -p /etc/systemd/system 2>/dev/null
  cat > "$FAMILY_UNIT" <<'UNITEOF'
[Unit]
Description=Apply cake-fairshare IPv4/IPv6 switch state
After=network-online.target
Wants=network-online.target
Before=cake-fairshare.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/cake-fairshare family-apply

[Install]
WantedBy=multi-user.target
UNITEOF
  systemctl daemon-reload
  systemctl enable cake-fairshare-family.service >/dev/null 2>&1 || true
}

family_apply_state() {
  local v4="on" v6="on"
  family_load_state
  [ "${IPV4_OFF:-0}" = "1" ] && v4="off"
  [ "${IPV6_OFF:-0}" = "1" ] && v6="off"
  family_apply_v4 "$v4" || return 1
  family_apply_v6 "$v6" || return 1
  return 0
}

menu_family_toggle() {
  local fam="${1:-6}" cur new yn v4off v6off
  family_load_state
  v4off="${IPV4_OFF:-0}"; v6off="${IPV6_OFF:-0}"
  if [ "$fam" = "6" ]; then
    if family_v6_off; then cur="off"; else cur="on"; fi
  else
    if family_v4_off; then cur="off"; else cur="on"; fi
  fi
  if [ "$cur" = "on" ]; then
    say ""
    if [ "$fam" = "6" ]; then
      say "  关闭 ${B}IPv6 网络${R}？"
      dim "  关闭后本机不再使用 IPv6，代理出站全部走 IPv4；IPv4 管理不受影响。"
    else
      say "  关闭 ${B}IPv4 网络${R}？"
      bad "  注意：关闭后除 SSH(22) 外所有 IPv4 流量中断（节点业务停止）；若 IPv6 也已关闭将完全断网！"
    fi
    read -rp "  确认关闭？输入 y 确认，其他取消: " yn
    case "$yn" in
      y|Y) new="off" ;;
      *) note "已取消"; return 0 ;;
    esac
  else
    new="on"
  fi
  if [ "$fam" = "6" ]; then
    if [ "$new" = "off" ]; then v6off=1; else v6off=0; fi
    if family_apply_v6 "$new"; then
      family_save_state "$v4off" "$v6off"
      family_install_unit
      if [ "$new" = "off" ]; then ok "IPv6 网络已关闭"; else ok "IPv6 网络已开启"; fi
    else
      bad "设置 IPv6 开关失败"
    fi
  else
    if [ "$new" = "off" ]; then v4off=1; else v4off=0; fi
    if family_apply_v4 "$new"; then
      family_save_state "$v4off" "$v6off"
      family_install_unit
      if [ "$new" = "off" ]; then ok "IPv4 网络已关闭（仅保留 SSH 22）"; else ok "IPv4 网络已开启"; fi
    else
      bad "设置 IPv4 开关失败"
    fi
  fi
}

# ---------------------------------------------------- nft 精确流量计费 ----
ACCT_TABLE="cake_acct"
ACCT_NFT_FILE="/etc/nftables-cake-acct.nft"
ACCT_DIR="/var/lib/cake-fairshare/acct"
ACCT_DAILY_UNIT="/etc/systemd/system/cake-fairshare-acct-daily.service"
ACCT_TIMER_UNIT="/etc/systemd/system/cake-fairshare-acct-daily.timer"
ACCT_IX_IP="103.74.192.116"

acct_table_exists() {
  command -v nft >/dev/null 2>&1 && nft list table inet "$ACCT_TABLE" >/dev/null 2>&1
}

acct_iface() {
  local ifc="${IFACES:-ens18}"
  printf '%s' "${ifc%% *}"
}

acct_write_nft_file() {
  cat > "$ACCT_NFT_FILE" <<NFTEOF
table inet ${ACCT_TABLE} {
  set down4 { type ipv4_addr; flags dynamic; size 65535; }
  set up4   { type ipv4_addr; flags dynamic; size 65535; }
  set down6 { type ipv6_addr; flags dynamic; size 65535; }
  set up6   { type ipv6_addr; flags dynamic; size 65535; }
  chain acct_in {
    type filter hook input priority -1; policy accept;
    iifname != "lo" ip saddr != ${ACCT_IX_IP} update @down4 { ip saddr counter }
    iifname != "lo" ip6 saddr != ::1 update @down6 { ip6 saddr counter }
  }
  chain acct_out {
    type filter hook output priority -1; policy accept;
    oifname != "lo" ip daddr != ${ACCT_IX_IP} update @up4 { ip daddr counter }
    oifname != "lo" ip6 daddr != ::1 update @up6 { ip6 daddr counter }
  }
}
NFTEOF
}

acct_set_nic_baseline() {
  local ifc rx tx
  ifc=$(acct_iface)
  rx=$(cat "/sys/class/net/$ifc/statistics/rx_bytes" 2>/dev/null || echo 0)
  tx=$(cat "/sys/class/net/$ifc/statistics/tx_bytes" 2>/dev/null || echo 0)
  mkdir -p "$ACCT_DIR" 2>/dev/null
  printf '%s %s %s\n' "$(date +%s)" "$rx" "$tx" > "$ACCT_DIR/nic_baseline"
}

acct_install_timer() {
  mkdir -p /etc/systemd/system 2>/dev/null
  cat > "$ACCT_DAILY_UNIT" <<'UNITEOF'
[Unit]
Description=Archive and reset cake-fairshare nft accounting at midnight

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/cake-fairshare acct-daily
UNITEOF
  cat > "$ACCT_TIMER_UNIT" <<'UNITEOF'
[Unit]
Description=Daily archive/reset of nft accounting at 00:00

[Timer]
OnCalendar=*-*-* 00:00:00
AccuracySec=1s
Unit=cake-fairshare-acct-daily.service

[Install]
WantedBy=timers.target
UNITEOF
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable --now cake-fairshare-acct-daily.timer 2>/dev/null || return 1
  systemctl is-enabled cake-fairshare-acct-daily.timer >/dev/null 2>&1
}

acct_init() {
  mkdir -p "$ACCT_DIR" 2>/dev/null
  if ! acct_table_exists; then
    acct_write_nft_file
    nft -f "$ACCT_NFT_FILE" 2>/dev/null || { bad "nft 精确计费表加载失败"; return 1; }
  fi
  [ -f "$ACCT_DIR/nic_baseline" ] || acct_set_nic_baseline
  if acct_install_timer; then
    ok "已安装每日 00:00 自动归档/清零定时器（cake-fairshare-acct-daily.timer）"
  else
    note "每日自动归档定时器安装失败，可用 cake-fairshare acct-daily 手动归档"
  fi
  return 0
}

acct_dump_set() {
  nft list set inet "$ACCT_TABLE" "$1" 2>/dev/null | tr '\n' ' ' \
    | grep -oE '[0-9a-fA-F:.]+ counter packets [0-9]+ bytes [0-9]+' \
    | awk '{print $1, $4, $6}'
}

acct_show() {
  local ifc d base_epoch rx0 tx0 base_t rx tx rows shown
  if ! acct_table_exists; then
    note "精确计费表未启用（执行：cake-fairshare acct-init）"
    return 0
  fi
  ifc=$(acct_iface)
  d="$ACCT_DIR"
  base_epoch=""; rx0=0; tx0=0
  if [ -r "$d/nic_baseline" ]; then
    read -r base_epoch rx0 tx0 _ < "$d/nic_baseline" || true
  fi
  rows=$(
    {
      acct_dump_set down4 | awk '{print "d", $1, $3}'
      acct_dump_set up4   | awk '{print "u", $1, $3}'
      acct_dump_set down6 | awk '{print "d", $1, $3}'
      acct_dump_set up6   | awk '{print "u", $1, $3}'
    } | awk '
      { ip=$2; b=$3+0; seen[ip]=1
        if ($1=="d") D[ip]+=b; else U[ip]+=b }
      END{ for (ip in seen) printf "%s %.0f %.0f %.0f\n", ip, D[ip], U[ip], D[ip]+U[ip] }' \
      | sort -k4,4nr
  )
  if [ -z "$rows" ]; then
    note "精确计费暂无数据（统计表刚建立或今天还没有流量）"
    return 0
  fi
  say ""
  say "  ${B}精确流量去向（nftables 逐包计数，无采样漏计）${R}"
  if [ -n "$base_epoch" ]; then
    base_t=$(date -d "@$base_epoch" '+%F %H:%M' 2>/dev/null || echo "$base_epoch")
    dim "  统计起点：$base_t（每天 00:00 自动归档并清零）"
  fi
  say "  目标 IP           域名 / 服务                         下载        上传        合计"
  say "  ----------------  ----------------------------  ---------  ---------  ---------"
  shown=$(printf '%s\n' "$rows" | head -20)
  while read -r ip dd uu tt; do
    [ -n "$ip" ] || continue
    host=$(flow_domain_of "$ip")
    hint=$(flow_ip_hint "$ip")
    if [ -n "$host" ] && [ "$host" != "-" ]; then
      svc=$(flow_service_label "$host")
      if [ "$svc" != "$host" ]; then label="$svc"; else label="$host"; fi
    elif [ -n "$hint" ]; then
      label="$hint"
    else
      label="未知"
    fi
    printf '  %-16s  %-28s  %10s %10s %10s\n' "$(flow_short_ip "$ip" 16)" "${label:0:28}" \
      "$(flow_fmt_bytes "$dd")" "$(flow_fmt_bytes "$uu")" "$(flow_fmt_bytes "$tt")"
  done <<< "$shown"
  read -r nip dcnt dsum usum tsum < <(printf '%s\n' "$rows" | awk '{n++; d+=$2; u+=$3} END{printf "%.0f %.0f %.0f %.0f %.0f\n", n+0, n+0, d+0, u+0, d+u+0}')
  say ""
  printf '  互联网侧合计（%s 个目标 IP）：下载 %s  上传 %s  合计 %s\n' "$nip" \
    "$(flow_fmt_bytes "$dsum")" "$(flow_fmt_bytes "$usum")" "$(flow_fmt_bytes "$tsum")"
  rx=$(cat "/sys/class/net/$ifc/statistics/rx_bytes" 2>/dev/null || echo 0)
  tx=$(cat "/sys/class/net/$ifc/statistics/tx_bytes" 2>/dev/null || echo 0)
  if [ -n "$base_epoch" ] && [ "$rx" -ge "$rx0" ] 2>/dev/null && [ "$tx" -ge "$tx0" ] 2>/dev/null; then
    printf '  本机网卡同区间实测 RX %s + TX %s = %s（与云后台计费口径一致）\n' \
      "$(flow_fmt_bytes $((rx - rx0)))" "$(flow_fmt_bytes $((tx - tx0)))" "$(flow_fmt_bytes $((rx + tx - rx0 - tx0)))"
  fi
  dim "  说明：按连接对端 IP 逐包累计（iX 入口 $ACCT_IX_IP 已排除）；网卡总量 = 互联网侧 + iX 侧双向合计"
}

acct_daily() {
  local d f ymd
  acct_table_exists || return 0
  d="$ACCT_DIR"; mkdir -p "$d"
  ymd=$(date -d yesterday +%Y%m%d 2>/dev/null || date +%Y%m%d)
  f="$d/nft_dest_${ymd}.tsv"
  {
    acct_dump_set down4 | awk '{print $1, $3, 0}'
    acct_dump_set up4   | awk '{print $1, 0, $3}'
    acct_dump_set down6 | awk '{print $1, $3, 0}'
    acct_dump_set up6   | awk '{print $1, 0, $3}'
  } | awk '
      { ip=$1; d[ip]+=$2; u[ip]+=$3; seen[ip]=1 }
      END{ for (ip in seen) printf "%s\t%.0f\t%.0f\t%.0f\n", ip, d[ip], u[ip], d[ip]+u[ip] }' \
    | sort -k4,4nr > "$f"
  nft flush set inet "$ACCT_TABLE" down4 2>/dev/null || true
  nft flush set inet "$ACCT_TABLE" up4 2>/dev/null || true
  nft flush set inet "$ACCT_TABLE" down6 2>/dev/null || true
  nft flush set inet "$ACCT_TABLE" up6 2>/dev/null || true
  acct_set_nic_baseline
  echo "$(date '+%F %T') archived $f and flushed sets" >> /var/log/cake-fairshare-acct.log 2>/dev/null || true
  return 0
}

menu_flow() {
  load_conf
  local act en v4s v6s
  while true; do
    en="已关闭"
    systemctl is-enabled cake-fairshare-flow.timer >/dev/null 2>&1 && en="已开启"
    if family_v4_off; then v4s="已关闭（仅保留 SSH）"; else v4s="已开启"; fi
    if family_v6_off; then v6s="已关闭"; else v6s="已开启"; fi
    hr
    say "  ${B}流量统计 / IP 管理${R}  ${D}（采样：$en）${R}"
    hr
    say "  1) 流量统计与去向（客户端 IP 排行 + 目标 IP/域名 排行，可选时间段）"
    say "  2) 封禁 IP / IP 段"
    say "  3) 解封 IP / IP 段"
    say "  4) 按 IP 轻量限速（每秒新建连接 + 最大并发连接）"
    say "  5) 取消 IP 限速"
    say "  6) 查看封禁 / 限速列表"
    say "  7) 开启 / 关闭流量统计采样"
    say "  8) IPv4 网络开关（当前：$v4s）"
    say "  9) IPv6 网络开关（当前：$v6s）"
    say " 10) 精确流量去向（nftables 逐包计数，无漏计）"
    say "  0) 返回"
    read -rp "选择 [默认 1]: " act
    case "${act:-1}" in
      1) flow_report both; pause ;;
      2) menu_guard_add block ;;
      3) menu_guard_remove block ;;
      4) menu_guard_add limit ;;
      5) menu_guard_remove limit ;;
      6) guard_show; pause ;;
      7)
        if systemctl is-enabled cake-fairshare-flow.timer >/dev/null 2>&1; then
          systemctl disable --now cake-fairshare-flow.timer >/dev/null 2>&1
          rm -f "${FLOW_UNIT%.service}.timer" "$FLOW_UNIT"
          systemctl daemon-reload
          ok "已关闭流量统计采样（历史数据保留在 $FLOW_DIR）"
        else
          if install_flow_timer; then
            ok "已开启：每分钟采样一次（数据保留 $DATA_KEEP_DAYS 天）"
          else
            bad "开启失败，排查： systemctl status cake-fairshare-flow.timer"
          fi
        fi
        pause
        ;;
      8) menu_family_toggle 4; pause ;;
      9) menu_family_toggle 6; pause ;;
      10) acct_show; pause ;;
      0 | "") return ;;
      *) note "无效输入"; sleep 1 ;;
    esac
  done
}

# ---------------------------------------------------------------- 菜单动作 ----
do_name() {
  load_conf
  if [ -z "${1:-}" ]; then
    printf '%s\n' "${NODE_NAME:-(未命名)}"
    return 0
  fi
  if [ ! -r "$CONF" ]; then
    bad "还没有配置，先运行 cake-fairshare init"
    return 1
  fi
  NODE_NAME="$*"
  save_conf
  ok "节点名称已设为：$NODE_NAME"
  dim "  菜单、status、health、日报都会显示这个名字"
}

menu_enable() {
  local act
  load_conf
  say ""
  say "${B}配置整形${R}"
  hr
  say "  1) 一键优化：先分析机器，再套用推荐配置        ← 推荐"
  say "  2) 自定义：手动选网卡、带宽、方向"
  read -rp "选择 [默认 1]: " act
  case "${act:-1}" in
    2) menu_custom ;;
    *) do_optimize; pause ;;
  esac
}

menu_custom() {
  local ifc_list def sel rate mode confirm chosen n pick ifc i ack def_idx=1
  local cur="" ovr=0 r_eg="" r_in=""
  load_conf
  cur="${RATE:-}"
  ifc_list=$(list_ifaces)
  if [ -z "$ifc_list" ]; then bad "没有可用的物理网卡"; pause; return 1; fi
  # 默认选中"默认路由那块"而不是列表第一项：
  # 多网卡机器上第一项常是内网卡，直接回车会配错地方。
  def=$(primary_iface)
  i=0
  for ifc in $ifc_list; do
    i=$((i + 1))
    [ "$ifc" = "$def" ] && def_idx=$i
  done

  # 先扫一遍环境：别的限速脚本/服务会和我们抢根队列，越早处理越好
  if ! preflight; then
    say ""
    read -rp "  是否停用它们并清理残留，为 cake 让路？[Y/n]: " confirm
    case "${confirm:-Y}" in
      y | Y | "")
        cleanup_conflicts
        say ""
        ;;
      *) note "已跳过，冲突项会在开机时与 cake 互相覆盖" ;;
    esac
  fi

  say ""
  say "${B}可用网卡${R}"
  hr
  i=0
  for ifc in $ifc_list; do
    i=$((i + 1))
    printf '  %d) %-12s %s\n' "$i" "$ifc" "$(ip -4 -br addr show dev "$ifc" 2>/dev/null | awk '{print $3}')"
  done
  say "  a) 全部网卡（v4/v6 分属不同网卡时选这个）"
  hr
  read -rp "选择网卡 [默认 ${def_idx}]（可输入 1 2 或 a）: " sel
  sel=${sel:-$def_idx}

  chosen=""
  if [ "$sel" = "a" ] || [ "$sel" = "A" ]; then
    chosen="$ifc_list"
  else
    for n in $sel; do
      pick=$(printf '%s\n' "$ifc_list" | sed -n "${n}p")
      if [ -z "$pick" ]; then bad "编号 $n 无效"; pause; return 1; fi
      chosen="$chosen $pick"
    done
  fi
  chosen=$(printf '%s' "$chosen" | tr -s ' ' | sed 's/^ //; s/ $//')

  read -rp "总带宽（95/100M/1gbit，按套餐峰值打 90% 左右）[默认 ${cur:-$DEF_RATE}]: " rate
  rate=$(normalize_rate "${rate:-${cur:-$DEF_RATE}}") || { bad "带宽格式无法识别"; pause; return 1; }

  if [ -n "${RATE_EGRESS:-}" ] || [ -n "${RATE_INGRESS:-}" ]; then ovr=1; fi

  say ""
  say "  限制方向："
  say "    1) 上下行都限（推荐，防止上传抢带宽）"
  say "    2) 只限下行（CPU 更省，仅整形出口）"
  read -rp "  选择 [默认 1]: " mode
  if [ "${mode:-1}" = "2" ]; then mode="down"; else mode="both"; fi

  # 只在还没有自定义 cake 参数时才询问，避免覆盖第 9 项的设置
  if [ -z "${CAKE_OPTS_INGRESS:-}" ]; then
    read -rp "  启用 ack-filter 压缩上行 ACK（跨国链路推荐）？[Y/n]: " ack
    case "${ack:-Y}" in
      n | N) CAKE_OPTS_INGRESS="" ;;
      *) CAKE_OPTS_INGRESS="ack-filter" ;;
    esac
  fi

  # 已有单独的上/下行值时，"总带宽"不会生效。必须先问清楚再算预览，
  # 否则用户改了总带宽却看不到任何变化，而预览还显示成新值，纯误导。
  if [ "$ovr" -eq 1 ]; then
    say ""
    printf '  %b!%b 这台机器在第 9 项单独设置过带宽：出口 %s / 入口 %s\n' \
      "$Y" "$R" "${RATE_EGRESS:-跟随基准}" "${RATE_INGRESS:-跟随基准}"
    dim "    单独设置优先，所以本次填的\"总带宽 $rate\"不会生效。"
    read -rp "  是否清空单独设置，统一用 $rate ？[y/N]: " confirm
    case "$confirm" in
      y | Y)
        RATE_EGRESS=""; RATE_INGRESS=""
        ok "已清空单独设置，出/入口统一 $rate"
        ;;
      *) note "保留单独设置（要单独改就走第 9 项）" ;;
    esac
  fi

  r_eg="${RATE_EGRESS:-$rate}"
  r_in="${RATE_INGRESS:-$rate}"

  say ""
  say "${B}即将执行${R}"
  hr
  for ifc in $chosen; do
    say "  tc qdisc replace dev $ifc root cake bandwidth $r_eg dual-dsthost"
    if [ "$mode" = "both" ]; then
      say "  tc qdisc add dev $ifc handle ffff: ingress"
      say "  tc filter add dev $ifc parent ffff: ... action mirred redirect dev ifbN"
      say "  tc qdisc replace dev ifbN root cake bandwidth $r_in dual-srchost"
    fi
  done
  say ""
  dim "  带宽填实测值的 95% 左右；等于或高于实际链路时队列不成为瓶颈，整形失效。"
  read -rp "确认执行？[y/N]: " confirm
  if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then note "已取消"; pause; return 0; fi

  IFACES="$chosen"; RATE="$rate"; MODE="$mode"
  save_conf
  local rc=0
  for ifc in $chosen; do
    apply_one "$ifc" "$rate" "$mode" || rc=1
  done
  say ""
  if [ "$rc" -eq 0 ]; then
    if [ -z "${RATE_EGRESS:-}" ] && [ -z "${RATE_INGRESS:-}" ]; then
      ok "已启用：上下行各 ${rate}，每人在线可占 ${rate} ÷ 在线客户端数"
    else
      ok "已启用：下行 ${RATE_EGRESS:-$rate} / 上行 ${RATE_INGRESS:-$rate}（第 9 项可调）"
    fi
    dim "  验证：本菜单第 3/4 项"
  else
    note "部分网卡未成功，见上方提示"
  fi
  pause
}

menu_rate() {
  local rate confirm ifc clear_ovr="" r_eg r_in
  load_conf
  if [ -z "$IFACES" ]; then note "尚未配置，请先执行第 2 项"; pause; return 1; fi
  r_eg="${RATE_EGRESS:-$RATE}"
  r_in="${RATE_INGRESS:-$RATE}"

  say ""
  say "网卡：${B}$IFACES${R}"
  printf '  基准带宽：%s\n' "$RATE"
  if [ -n "${RATE_EGRESS:-}" ] || [ -n "${RATE_INGRESS:-}" ]; then
    printf '  实际生效：出口 %s / 入口 %s  %b（第 9 项单独设置，优先于基准值）%b\n' \
      "$r_eg" "$r_in" "$Y" "$R"
  else
    printf '  实际生效：出口 %s / 入口 %s\n' "$r_eg" "$r_in"
  fi

  read -rp "新带宽（如 180mbit）: " rate
  if [ -z "$rate" ]; then note "已取消"; pause; return 0; fi
  rate=$(normalize_rate "$rate") || { bad "带宽格式无法识别"; pause; return 1; }

  if [ -n "${RATE_EGRESS:-}" ] || [ -n "${RATE_INGRESS:-}" ]; then
    note "只改基准值不会生效，因为单独设置优先"
    read -rp "  是否清空单独设置，让出口和入口都跟随 $rate ？[Y/n]: " clear_ovr
  fi

  read -rp "确认改为 $rate ？[y/N]: " confirm
  if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then note "已取消"; pause; return 0; fi

  RATE="$rate"
  case "${clear_ovr:-Y}" in
    n | N) ;;
    *) RATE_EGRESS=""; RATE_INGRESS="" ;;
  esac
  save_conf
  for ifc in $IFACES; do
    apply_one "$ifc" "$RATE" "$MODE" >/dev/null || bad "$ifc 更新失败"
  done
  if [ -z "${RATE_EGRESS:-}" ] && [ -z "${RATE_INGRESS:-}" ]; then
    ok "已切换到 $RATE（出口与入口都跟随基准值）"
  else
    ok "基准值已改为 $RATE，但单独设置仍生效：出口 ${RATE_EGRESS:-$RATE} / 入口 ${RATE_INGRESS:-$RATE}"
  fi
  dim "  不中断现有连接，队列参数即时生效"
  pause
}

menu_stop() {
  local confirm
  load_conf
  say ""
  note "将撤销整形，并按 ${CONF_DIR}/state.* 记录的原始 qdisc 恢复"
  read -rp "确认停止？[y/N]: " confirm
  if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then note "已取消"; pause; return 0; fi
  do_stop
  say ""
  ok "已恢复。若开了开机自启，请到第 6 项一并关闭，否则重启后会再次启用。"
  pause
}

install_alias() {
  # 建一个短命令，输入 cake 就等于 cake-fairshare
  [ -x "$SELF_INSTALL" ] || return 0
  # 已经有同名的真实文件（别的软件装的），别去覆盖别人
  if [ -e "$ALIAS_LINK" ] && [ ! -L "$ALIAS_LINK" ]; then
    return 0
  fi
  ln -sfn "$SELF_INSTALL" "$ALIAS_LINK" 2>/dev/null || true
}

install_service() {
  local me
  me=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
  # 经软链接 cake 调用时 $0 指向的就是目标文件本身，
  # 再 install 到自己会边读边写把文件截断，必须跳过
  if [ ! -x "$SELF_INSTALL" ] && [ "$me" != "$(readlink -f "$SELF_INSTALL" 2>/dev/null)" ]; then
    install -m 0755 "$0" "$SELF_INSTALL" 2>/dev/null || return 1
  fi
  install_alias
  [ -r "$CONF" ] || return 1
  cat >"$UNIT" <<'EOF'
[Unit]
Description=CAKE fair-share bandwidth shaper
Documentation=man:tc-cake(8)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/cake-fairshare apply
ExecStop=/usr/local/sbin/cake-fairshare stop
TimeoutStartSec=30

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now cake-fairshare >/dev/null 2>&1
}

detect_existing_rate() {
  # 读出机器上"已经在用"的整形速率，输出 "出口 入口"（取不到就留空）。
  # 用途：init 时如果用户没指定带宽，沿用它而不是套默认值——
  # 否则在一台已经限速 168/180 的机器上直接套 190，会改变现有速度。
  local ifc="$1" eg="" in="" d ifb=""
  # 根队列已经是 cake 时，带宽只能从 qdisc 的 bandwidth 字段读出来
  eg=$(tc qdisc show dev "$ifc" 2>/dev/null | head -n1 \
    | awk '{for (i = 1; i <= NF; i++) if ($i == "bandwidth") {print $(i+1); exit}}')
  for d in $(ip -o link show 2>/dev/null | awk -F': ' '$2 ~ /^ifb[0-9]+$/ {print $2}'); do
    ifb="$d"
    break
  done
  if [ -n "$ifb" ]; then
    in=$(tc qdisc show dev "$ifb" 2>/dev/null | head -n1 \
      | awk '{for (i = 1; i <= NF; i++) if ($i == "bandwidth") {print $(i+1); exit}}')
  fi
  # 还没换成 cake（例如仍是一键脚本的 htb）时，才按 class 速率取
  if [ -z "$eg" ]; then
    eg=$(tc -s class show dev "$ifc" 2>/dev/null \
      | awk '/^class /{for (i = 1; i <= NF; i++) if ($i == "rate") {print $(i+1); exit}}')
  fi
  if [ -z "$in" ] && [ -n "$ifb" ]; then
    in=$(tc -s class show dev "$ifb" 2>/dev/null \
      | awk '/^class /{for (i = 1; i <= NF; i++) if ($i == "rate") {print $(i+1); exit}}')
  fi
  # 根队列不是 cake 且取不到 class 速率时，退一步解析常见的一键限速脚本
  if [ -z "$eg" ] && [ -r /root/bandwidth-limit.sh ]; then
    eg=$(sed -n 's/^UP_MBPS="\([0-9][0-9]*\)".*/\1mbit/p' /root/bandwidth-limit.sh | head -n1)
    [ -z "$in" ] && in=$(sed -n 's/^DOWN_MBPS="\([0-9][0-9]*\)".*/\1mbit/p' /root/bandwidth-limit.sh | head -n1)
  fi
  printf '%s %s\n' "$eg" "$in"
}

do_init() {
  local rate="" ifc a clean=0 explicit=0 d_eg="" d_in=""
  for a in "$@"; do
    case "$a" in
      --clean) clean=1 ;;
      "" ) ;;
      *) rate="$a"; explicit=1 ;;
    esac
  done
  ifc=$(primary_iface)
  [ -n "$ifc" ] || die "找不到默认路由网卡，请手动用菜单第 2 项配置"
  require_root

  # 没显式给带宽时，先看机器上本来就限速多少，沿用而不是覆盖
  if [ "$explicit" -eq 0 ]; then
    read -r d_eg d_in <<<"$(detect_existing_rate "$ifc")"
    if [ -n "$d_eg" ]; then
      rate=$(normalize_rate "$d_eg") || rate=""
    fi
  fi
  if [ -z "$rate" ]; then
    rate=$(normalize_rate "$DEF_RATE") || die "带宽格式无法识别：$DEF_RATE"
  fi

  if [ -r "$CONF" ]; then
    cp "$CONF" "${CONF}.bak.$(date +%Y%m%d%H%M%S)"
    note "已备份原配置"
  fi
  # 节点名默认取主机名；重装已有配置时保留原来的名字
  if [ -z "${NODE_NAME:-}" ] && [ -r "$CONF" ]; then
    NODE_NAME=$(sed -n 's/^NODE_NAME="\(.*\)"$/\1/p' "$CONF" | head -n1)
  fi
  [ -n "${NODE_NAME:-}" ] || NODE_NAME=$(hostname -s 2>/dev/null || hostname)
  IFACES="$ifc"; RATE="$rate"; MODE="both"
  RATE_EGRESS=""; RATE_INGRESS=""
  CAKE_OPTS=""; CAKE_OPTS_INGRESS="$DEF_CAKE_OPTS_INGRESS"
  if [ "$explicit" -eq 0 ] && [ -n "$d_eg" ]; then
    RATE_EGRESS=$(normalize_rate "$d_eg" 2>/dev/null) || RATE_EGRESS=""
    if [ -n "$d_in" ]; then
      RATE_INGRESS=$(normalize_rate "$d_in" 2>/dev/null) || RATE_INGRESS=""
    fi
    ok "沿用机器上现有的整形速率：出口 ${RATE_EGRESS:-$RATE} / 入口 ${RATE_INGRESS:-$RATE}"
    dim "  想改就显式指定：cake-fairshare init 180mbit（或菜单第 7 / 9 项）"
  fi
  save_conf
  ok "配置：网卡 $IFACES  带宽 $RATE  方向 both  入口参数 ${CAKE_OPTS_INGRESS:-无}"

  say ""
  if [ "$clean" = "1" ]; then
    cleanup_conflicts
  else
    preflight || note "上面这些冲突项未自动处理；需要自动停用请加 --clean"
  fi

  say ""
  do_apply || die "启用失败，见上方提示"
  say ""
  if install_service; then
    ok "已设置开机自启（cake-fairshare.service）"
  else
    bad "开机自启设置失败，可稍后用菜单第 6 项"
  fi
  install_alias

  say ""
  bootstrap_extras
  say ""
  say "下一步（可选）："
  dim "  cake-fairshare          # 交互菜单（第 7/9 项改带宽、第 10 项看采样）"
  dim "  cake-fairshare check    # 现场诊断"
}

menu_service() {
  local act
  say ""
  say "  1) 安装并开启开机自启"
  say "  2) 关闭并移除自启"
  say "  3) 查看服务状态"
  read -rp "选择 [默认 1]: " act
  case "${act:-1}" in
    1)
      [ -r "$CONF" ] || { bad "还没有配置，请先执行第 2 项"; pause; return 1; }
      if install_service; then
        ok "服务已启用并启动"
        systemctl --no-pager --lines=0 status cake-fairshare 2>/dev/null | sed 's/^/  /'
      else
        bad "服务启动失败，排查： journalctl -u cake-fairshare -n 30 --no-pager"
      fi
      ;;
    2)
      systemctl disable --now cake-fairshare >/dev/null 2>&1
      rm -f "$UNIT"
      systemctl daemon-reload
      ok "已关闭并移除自启（当前 tc 规则仍在，清理用第 5 项）"
      ;;
    3)
      if [ -f "$UNIT" ]; then
        systemctl --no-pager status cake-fairshare 2>/dev/null | sed 's/^/  /'
      else
        note "服务未安装"
      fi
      ;;
  esac
  pause
}

menu_advice() {
  say ""
  say "${B}IPv6 与多 IP 用户：为什么会多拿份额${R}"
  hr
  say "  CAKE 的公平单位是「IP 地址」，不是面板账号。以下情况会偏离 1/N："
  say "    · 同一用户双栈（v4+v6 同时连）→ 被识别成 2 个 host，拿 2 份"
  say "    · 同一用户多台设备 → 每台一份"
  say "    · IPv6 临时地址（RFC4941）频繁更换 → 可能被当成新 host"
  say "    · 多人共用同一出口 IP（CGNAT）→ 只拿 1 份"
  hr
  say "  若要严格按用户归并，可把同一用户的地址映射到固定 host 哈希。"
  say "  tc-cake(8) 支持用 tc filter 的 classid 覆盖 host 哈希（major 部分），"
  say "  链路为：nftables 按前缀打 mark → tc fw 分类器转 classid → cake 归并。"
  say ""
  dim "  以下示例未经实测，请先在测试机验证再上生产："
  say ""
  say "    # 1) cake 需带 handle"
  say "    tc qdisc replace dev eth0 root handle 1: cake bandwidth 95mbit dual-dsthost"
  say ""
  say "    # 2) nft 按用户前缀打 mark"
  say "    nft add table inet cakehost"
  say "    nft add set inet cakehost u1 '{ type ipv6_addr; flags interval; }'"
  say "    nft add element inet cakehost u1 '{ 2001:db8:1::/64 }'"
  say "    nft add chain inet cakehost mark '{ type filter hook prerouting priority mangle; }'"
  say "    nft add rule inet cakehost mark ip6 saddr @u1 meta mark set 1"
  say ""
  say "    # 3) tc fw 把 mark 转成 cake 的 host classid"
  say "    tc filter add dev eth0 parent 1: handle 0x1 fw classid 1:1"
  say "    tc filter add dev eth0 parent 1: handle 0x2 fw classid 1:2"
  say ""
  note "维护成本高（每加一个用户要改 nft 集合），普通节点没必要，"
  note "先接受 IP 粒度误差更省事。"
  hr
  say "  ${B}多队列网卡（mq）提示${R}"
  say "    状态里 qdisc 显示 mq 时，说明网卡有多个发送队列，cake 不能直接挂 root。"
  say "    处理：ethtool -L <网卡> combined 1"
  say "    回滚：先用 ethtool -l <网卡> 记下原队列数，再 ethtool -L <网卡> combined N"
  pause
}

menu_advanced() {
  local e i o oi ifc
  load_conf
  if [ -z "$IFACES" ]; then note "尚未配置，请先执行第 2 项"; pause; return 1; fi
  say ""
  say "${B}高级参数${R}"
  hr
  say "  留空 = 保持不变，输入 - = 清空。参数会原样追加到 cake 命令行。"
  say "  常用： ack-filter（压缩上行纯 ACK）  rtt 70ms  overhead 38  nat  wash"
  say "  此处填了值就覆盖基准带宽；填 - 则恢复\"跟随基准值\"。"
  hr
  printf '  出口带宽（当前 %s）: ' "${RATE_EGRESS:-跟随 $RATE}"
  read -rp "" e
  printf '  入口带宽（当前 %s）: ' "${RATE_INGRESS:-跟随 $RATE}"
  read -rp "" i
  printf '  通用 cake 参数（当前 %s）: ' "${CAKE_OPTS:-无}"
  read -rp "" o
  printf '  仅入口 cake 参数（当前 %s）: ' "${CAKE_OPTS_INGRESS:-无}"
  read -rp "" oi

  if [ -n "$e" ]; then
    if [ "$e" = "-" ]; then RATE_EGRESS=""; else
      RATE_EGRESS=$(normalize_rate "$e") || { bad "出口带宽格式无法识别"; pause; return 1; }
    fi
  fi
  if [ -n "$i" ]; then
    if [ "$i" = "-" ]; then RATE_INGRESS=""; else
      RATE_INGRESS=$(normalize_rate "$i") || { bad "入口带宽格式无法识别"; pause; return 1; }
    fi
  fi
  if [ "$o" = "-" ]; then CAKE_OPTS=""; elif [ -n "$o" ]; then CAKE_OPTS="$o"; fi
  if [ "$oi" = "-" ]; then CAKE_OPTS_INGRESS=""; elif [ -n "$oi" ]; then CAKE_OPTS_INGRESS="$oi"; fi

  save_conf
  say ""
  dim "  出口：bandwidth ${RATE_EGRESS:-$RATE} dual-dsthost ${CAKE_OPTS:-}"
  dim "  入口：bandwidth ${RATE_INGRESS:-$RATE} dual-srchost ${CAKE_OPTS:-} ${CAKE_OPTS_INGRESS:-}"
  say ""
  local rc=0
  for ifc in $IFACES; do
    apply_one "$ifc" "$RATE" "$MODE" || rc=1
  done
  if [ "$rc" -eq 0 ]; then
    ok "已应用"
  else
    note "有网卡应用失败（参数可能非法），该网卡原有规则未被替换"
  fi
  dim "  验证： tc qdisc show dev <网卡>"
  pause
}

# ------------------------------------------------------------ 采样与诊断 ----
unit_num() {
  local v n
  v=$(printf '%s' "$1")
  n=$(printf '%s' "$v" | grep -oE '[0-9]+' | head -n1)
  [ -n "$n" ] || n=0
  case "$v" in
    *[Gg]*) n=$((n * 1000)) ;;
  esac
  printf '%s' "$n"
}

iface_counters() {
  awk -v d="$1:" '$1==d {print $2, $10}' /proc/net/dev
}

qdisc_stat() {
  tc -s qdisc show dev "$1" 2>/dev/null | grep -oE "$2 [0-9]+" | head -n1 | awk '{print $2}'
}

trim_log() {
  # 采样只保留最近 DATA_KEEP_DAYS 天（含今天）。每分钟 1 条约 1440 行/天，
  # 阈值放到 7 天略多才开始重写，避免每分钟都搬一遍文件。
  [ -f "$SAMPLE_LOG" ] || return 0
  local n cutoff limit
  n=$(wc -l <"$SAMPLE_LOG" 2>/dev/null || echo 0)
  limit=$(( (DATA_KEEP_DAYS + 1) * 1440 ))
  [ "$n" -gt "$limit" ] || return 0
  cutoff=$(date -d "-$((DATA_KEEP_DAYS - 1)) days" '+%F' 2>/dev/null) || return 0
  awk -v c="$cutoff" 'substr($0, 1, 10) >= c' "$SAMPLE_LOG" >"${SAMPLE_LOG}.tmp" \
    && mv "${SAMPLE_LOG}.tmp" "$SAMPLE_LOG"
}

traffic_accrue() {
  # $1=入向 Mbps  $2=出向 Mbps。采样日志会被裁到 7 天，本月用量必须单独累计，
  # 否则「本月流量」会随着裁剪越算越少，套餐告警就失真了。
  local f m used used_eg first cur
  f="$TRAFFIC_STATE"
  mkdir -p "$(dirname "$f")" 2>/dev/null
  cur=$(date '+%Y-%m')
  used=0; used_eg=0; first=""
  [ -r "$f" ] && read -r m used used_eg first <"$f" 2>/dev/null
  [ "${m:-}" = "$cur" ] || { used=0; used_eg=0; first=""; }
  [ -n "${first:-}" ] || first=$(date '+%F %T')
  awk -v m="$cur" -v u="${used:-0}" -v e="${used_eg:-0}" -v i="${1:-0}" -v o="${2:-0}" -v f="$first" \
    'BEGIN{printf "%s %.6f %.6f %s\n", m, u + (i + o) * 60 / 8 / 1024, e + o * 60 / 8 / 1024, f}' >"${f}.tmp" \
    && mv "${f}.tmp" "$f" 2>/dev/null
}

sample_once() {
  load_conf
  local ifc now rx tx lts lrx ltx dt ifb
  ifc=$(printf '%s' "$IFACES" | awk '{print $1}')
  # 未配置时静默退出（返回 0），否则 timer 每分钟都会把 unit 记成 failed
  [ -n "$ifc" ] || return 0
  read -r rx tx < <(iface_counters "$ifc")
  [ -n "${rx:-}" ] || return 1

  now=$(date +%s)
  mkdir -p "$(dirname "$SAMPLE_STATE")" "$(dirname "$SAMPLE_LOG")" 2>/dev/null
  if [ -r "$SAMPLE_STATE" ]; then read -r lts lrx ltx <"$SAMPLE_STATE"; fi
  printf '%s %s %s\n' "$now" "$rx" "$tx" >"${SAMPLE_STATE}.tmp" && mv "${SAMPLE_STATE}.tmp" "$SAMPLE_STATE"

  [ -n "${lts:-}" ] || return 0
  dt=$((now - lts))
  [ "$dt" -gt 0 ] || return 0
  # 两个方向的计数器都要防回绕：只查 rx 的话，网卡重置后 tx 会算出负速率写进日志
  { [ "$rx" -ge "${lrx:-0}" ] && [ "$tx" -ge "${ltx:-0}" ]; } || return 0

  local rx_m tx_m eo ed io cn eb ib
  rx_m=$(awk -v a="$lrx" -v b="$rx" -v t="$dt" 'BEGIN{printf "%.2f",(b-a)*8/t/1000000}')
  tx_m=$(awk -v a="$ltx" -v b="$tx" -v t="$dt" 'BEGIN{printf "%.2f",(b-a)*8/t/1000000}')
  eo=$(qdisc_stat "$ifc" overlimits)
  ed=$(qdisc_stat "$ifc" dropped)
  # backlog 才是判断"速率设得对不对"的指标：长期 0 = 从未把队列填满
  eb=$(qdisc_stat "$ifc" backlog)
  ifb=$(get_state "$ifc" IFB)
  io=""; ib=""
  if [ -n "$ifb" ]; then
    io=$(qdisc_stat "$ifb" overlimits)
    ib=$(qdisc_stat "$ifb" backlog)
  fi
  cn=$(ss -Htn state established 2>/dev/null | wc -l | tr -d ' ')

  # 记录连接数最多的 3 个客户端 IP（用于区分"多设备"与"多人共用出口"）
  # 必须按"本地端口是监听端口"筛选：established 里同时包含 XrayR 出站到目标站的连接，
  # 不过滤会把 CDN/苹果这类目标的 IP 当成客户端（实测某节点首位是苹果的 17.253.x.x）。
  local a1="" c1="" a2="" c2="" a3="" c3="" lports=""
  if [ "${cn:-0}" -gt 0 ]; then
    lports=$(ss -Hltn 2>/dev/null | awk '{print $4}' | sed -E 's/.*://' \
      | grep -vx '22' | sort -u | tr '\n' ',')
    if [ -n "$lports" ]; then
      read -r c1 a1 c2 a2 c3 a3 <<<"$(ss -Htn state established 2>/dev/null \
        | awk -v lp=",$lports" '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
            n = split($3, a, ":")
            if (index(lp, "," a[n] ",") > 0) print $4
          }' \
        | sed -E 's/:[0-9]+$//; s/^\[//; s/\]$//; s/^::ffff://' \
        | sort | uniq -c | sort -rn | head -3 \
        | awk '{printf "%s %s ", $1, $2}')"
    fi
  fi

  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$(date '+%F %T')" "$rx_m" "$tx_m" \
    "${eo:-0}" "${ed:-0}" "${io:-0}" "${cn:-0}" \
    "${a1:-}" "${c1:-0}" "${a2:-}" "${c2:-0}" "${a3:-}" "${c3:-0}" \
    "${eb:-0}" "${ib:-0}" >>"$SAMPLE_LOG"
  traffic_accrue "$rx_m" "$tx_m"
  trim_log
}

show_report() {
  local n="${1:-30}"
  if [ ! -r "$SAMPLE_LOG" ]; then note "还没有采样数据，先执行采样开启（菜单第 10 项）"; return 1; fi
  say ""
  say "${B}最近 $n 条采样${R}（每分钟一次，下行=出口 上行=入口）"
  hr
  printf '  %-19s %10s %10s %8s %8s\n' "时间" "下行Mbps" "上行Mbps" "出口超限" "连接数"
  tail -n "$n" "$SAMPLE_LOG" | awk -F, '{
    printf "  %-19s %10.1f %10.1f %8s %8s\n", $1, $2, $3, $4, $7
  }'
  hr
  awk -F, 'BEGIN{mn=99999} {if($2+0<mn)mn=$2+0; if($2+0>mx)mx=$2+0; s+=$2+0; c++}
    END{if(c>0) printf "  下行 最小 %.1f / 平均 %.1f / 最大 %.1f Mbps（%d 个样本）\n", mn, s/c, mx, c}' \
    <(tail -n "$n" "$SAMPLE_LOG")
}

diagnose() {
  load_conf
  local ifc="${1:-}"
  [ -n "$ifc" ] || ifc=$(printf '%s' "$IFACES" | awk '{print $1}')
  [ -n "$ifc" ] || { note "尚未配置网卡"; return 1; }

  local ifb egr ing r1 t1 r2 t2 rx_m tx_m pct eo ed
  ifb=$(get_state "$ifc" IFB)
  egr=$(unit_num "${RATE_EGRESS:-$RATE}")
  ing=$(unit_num "${RATE_INGRESS:-$RATE}")

  read -r r1 t1 < <(iface_counters "$ifc")
  sleep 1
  read -r r2 t2 < <(iface_counters "$ifc")
  tx_m=$(awk -v a="$t1" -v b="$t2" 'BEGIN{if(b>=a) printf "%.1f",(b-a)*8/1000000; else print "0"}')
  rx_m=$(awk -v a="$r1" -v b="$r2" 'BEGIN{if(b>=a) printf "%.1f",(b-a)*8/1000000; else print "0"}')
  pct=$(awk -v v="$tx_m" -v c="$egr" 'BEGIN{if(c>0) printf "%d", v*100/c; else print 0}')
  eo=$(qdisc_stat "$ifc" overlimits)
  ed=$(qdisc_stat "$ifc" dropped)

  say ""
  say "${B}现场诊断  $ifc${R}"
  hr
  printf '  当前下行（出口） : %s Mbps   上限 %s Mbps   占用 %s%%\n' "$tx_m" "$egr" "$pct"
  printf '  当前上行（入口） : %s Mbps   上限 %s Mbps\n' "$rx_m" "$ing"
  printf '  出口累计超限包数 : %s\n' "${eo:-?}"
  printf '  出口累计丢弃包数 : %s\n' "${ed:-?}"
  hr
  say "  当前连接数最多的对端（前 5）"
  ss -Htn state established 2>/dev/null | awk '{print $NF}' \
    | sed -E 's/:[0-9]+$//' | sort | uniq -c | sort -rn | head -5 | sed 's/^/    /'
  hr
  if [ "$pct" -ge 85 ]; then
    ok "链路已接近整形上限：此时测速偏低属正常，是自己在占用带宽"
  elif [ "$pct" -ge 40 ]; then
    note "带宽有一半左右在跑，速度还不理想的话看连接数是否分散"
  elif awk -v v="$tx_m" -v c="$egr" 'BEGIN{exit !(v < c * 0.05)}'; then
    note "当前几乎空闲（出口占用 ${pct}%），此刻无法判断是否被限速"
    dim "  请在真正卡顿的时候再跑 cake check；想测链路能力用第 12 项或有空时看 cake health"
  else
    bad "本机几乎空闲却慢 —— 整形不是瓶颈，问题在上游链路、跨境路由或平台侧限速"
    dim "  排查顺序： ping/mtr 到客户端 → 看是否晚高峰 → 对比历史采样日志"
  fi
}


# ------------------------------------------------------------ 健康报告 ----
show_speedtest_history() {
  local dir="${SPEEDTEST_DIR:-/root/speedtest_history}"
  [ -d "$dir" ] || return 0
  local files f ts dl ul maxdl maxul judge hh tag total tag_peak probe is_meas is_over cutoff
  # 只展示最近 3 天（含今天）的记录；文件仍保留 DATA_KEEP_DAYS 天供基准统计
  cutoff=$(date -d '-2 days' '+%Y%m%d' 2>/dev/null) || cutoff=""
  files=$(ls -1 "$dir"/speedtest_* 2>/dev/null | awk -F/ -v c="$cutoff" '{
    n = $NF; sub(/^speedtest_/, "", n)
    if (c == "" || substr(n, 1, 8) >= c) print
  }' | sort)
  [ -n "$files" ] || return 0
  total=$(printf '%s\n' "$files" | grep -c .)
  read -r maxdl maxul <<<"$(speedtest_baseline "$dir")"
  awk -v m="$maxdl" 'BEGIN{exit !(m > 0)}' || return 0

  ST_ALERTS=0; ST_PEAK_LOWS=0; ST_MEAS=0; ST_UNVER=0; ST_RECORDS=$total
  say ""
  say "  ${B}历史测速记录${R} ${D}（近 3 天；$dir   基准：下行 ${maxdl} / 上行 ${maxul} Mbps）${R}"
  for f in $files; do
    ts=$(head -1 "$f" 2>/dev/null)
    dl=$(grep -m1 'Download:' "$f" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
    ul=$(grep -m1 'Upload:' "$f" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
    [ -n "$dl" ] || continue
    # 测速记录里带 # judge=（新版才会写）：
    #   recovered（换点复核恢复）/ mild（偏低）/ low-all（多点仍低）
    #   low-ookla（多点低但直连下载正常）/ confirmed-low（直连下载也低）
    #   low-unverified（探针不可达，没法复核，不计入告警）
    judge=$(grep -m1 '^# judge=' "$f" 2>/dev/null | sed 's/^# judge=//; s/ .*//')
    probe=$(grep -m1 '^# judge=' "$f" 2>/dev/null | sed -n 's/.*probe=\([0-9][0-9.]*\).*/\1/p')
    tag=""; is_meas=0; is_unver=0; is_over=0
    case "$judge" in
      over) tag="超过整形上限（整形可能未生效）"; is_over=1 ;;
      low-ookla) tag="测速服务异常（直连实测 ${probe:-?} Mbps）"; is_meas=1 ;;
      confirmed-low) tag="偏低（直连下载已确认）" ;;
      low-unverified) tag="无法复核（探针不可达）"; is_unver=1 ;;
      low-all) tag="偏低（多点复核仍低）" ;;
      mild) tag="偏低" ;;
    esac
    if [ -z "$judge" ]; then
      # 旧记录没有 judge 字段，按历史基准 30% 的旧规则兜底
      if awk -v v="$dl" -v m="$maxdl" 'BEGIN{exit !(v < m*0.3)}'; then
        tag="下行异常偏低"
      fi
      if [ -n "$ul" ] && awk -v v="$ul" -v m="$maxul" 'BEGIN{exit !(v < m*0.3)}'; then
        if [ -n "$tag" ]; then tag="上下行都异常偏低"; else tag="上行异常偏低"; fi
      fi
    fi
    # 20:00~01:00 是国际链路高峰，这个时段的偏低多为正常波动，跟平峰偏低分开统计
    hh="${ts: -5:2}"
    case "$hh" in
      19 | 20 | 21 | 22 | 23 | 00) tag_peak=1 ;;
      *) tag_peak=0 ;;
    esac
    if [ -n "$tag" ]; then
      if [ "$is_meas" = "1" ]; then
        # 测速服务异常不算线路问题，单独计数
        ST_MEAS=$((ST_MEAS + 1))
        printf '    %-18s 下行 %7s   上行 %7s Mbps   %b%s%b\n' "$ts" "$dl" "${ul:-?}" "$C" "$tag" "$R"
      elif [ "$is_unver" = "1" ]; then
        # 探针不可达：既不能证明异常，也不能证明正常，单独计数且不计入告警
        ST_UNVER=$((ST_UNVER + 1))
        printf '    %-18s 下行 %7s   上行 %7s Mbps   %b%s%b\n' "$ts" "$dl" "${ul:-?}" "$D" "$tag" "$R"
      elif [ "$is_over" = "1" ]; then
        ST_ALERTS=$((ST_ALERTS + 1))
        printf '    %-18s 下行 %7s   上行 %7s Mbps   %b%s%b\n' "$ts" "$dl" "${ul:-?}" "$RD" "$tag" "$R"
      elif [ "$tag_peak" = "1" ]; then
        tag="高峰偏低（常见波动）"
        ST_PEAK_LOWS=$((ST_PEAK_LOWS + 1))
        printf '    %-18s 下行 %7s   上行 %7s Mbps   %b%s%b\n' "$ts" "$dl" "${ul:-?}" "$Y" "$tag" "$R"
      else
        ST_ALERTS=$((ST_ALERTS + 1))
        printf '    %-18s 下行 %7s   上行 %7s Mbps   %b%s%b\n' "$ts" "$dl" "${ul:-?}" "$Y" "$tag" "$R"
      fi
    else
      printf '    %-18s 下行 %7s   上行 %7s Mbps\n' "$ts" "$dl" "${ul:-?}"
    fi
  done
}

show_traffic_estimate() {
  # 本月用量：采样日志只留 7 天，所以读数来自 traffic_accrue 的累计状态；
  # 刚升级还没有状态时，回退到按日志重算一次并落盘。
  load_conf
  [ -r "$SAMPLE_LOG" ] || return 0
  local month first used used_eg m
  month=$(date '+%Y-%m')
  first=""; used=0; used_eg=0
  if [ -r "$TRAFFIC_STATE" ]; then
    read -r m used used_eg first <"$TRAFFIC_STATE" 2>/dev/null
    [ "${m:-}" = "$month" ] || { used=0; used_eg=0; first=""; }
  fi
  if ! awk -v u="${used:-0}" 'BEGIN{exit !(u > 0.05)}'; then
    IFS='|' read -r first _ used used_eg <<<"$(awk -F, -v m="$month" '
      index($1, m) == 1 {
        used    += ($2 + $3) * 60 / 8 / 1024
        used_eg += $3 * 60 / 8 / 1024
        if (first == "") first = $1
        last = $1
      }
      END { if (used > 0.05) printf "%s|%s|%.2f|%.2f\n", first, last, used, used_eg }' "$SAMPLE_LOG")"
    [ -n "${used:-}" ] && awk -v u="$used" 'BEGIN{exit !(u > 0.05)}' || return 0
    mkdir -p "$(dirname "$TRAFFIC_STATE")" 2>/dev/null
    printf '%s %.4f %.4f %s\n' "$month" "$used" "$used_eg" "${first:-$(date '+%F %T')}" \
      >"${TRAFFIC_STATE}.tmp" 2>/dev/null && mv "${TRAFFIC_STATE}.tmp" "$TRAFFIC_STATE"
  fi

  # 计费方向：Lightsail 这类只算服务器发出（$3 tx），按双向算会高估近一倍
  local qmode label
  case "${QUOTA_MODE:-both}" in
    egress) qmode="egress"; label="仅出方向" ;;
    *)      qmode="both";   label="出+入合计" ;;
  esac
  [ "$qmode" = "egress" ] && used="${used_eg:-0}"

  local t0 t1 hours days total_days today remain daily proj quota
  t0=$(date -d "${first:-now}" +%s 2>/dev/null) || return 0
  # 用当前时间而不是日志里的最后一条：日志被裁到 7 天后，last 不再是「现在」
  t1=$(date +%s)
  hours=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", (b-a)/3600}')
  # 样本覆盖不到 3 小时就外推"日均/月底"会离谱（1 小时 × 24 倍），只报已用
  if awk -v h="$hours" 'BEGIN{exit !(h < 3)}'; then
    say ""
    say "  ${B}本月流量估算${R} ${D}（采样 ${first} 起，${label}）${R}"
    printf '  已用 %.1f GB（覆盖 %.1f 小时；不足 3 小时，暂不推算月底）\n' "$used" "$hours"
    return 0
  fi
  days=$(awk -v h="$hours" 'BEGIN{printf "%.2f", h/24}')
  daily=$(awk -v u="$used" -v d="$days" 'BEGIN{printf "%.2f", u/d}')
  total_days=$(date -d "$month-01 +1 month -1 day" '+%d' 2>/dev/null || echo 30)
  today=$(date '+%-d')
  remain=$((total_days - today))
  [ "$remain" -lt 0 ] && remain=0
  proj=$(awk -v u="$used" -v d="$daily" -v r="$remain" 'BEGIN{printf "%.0f", u + d*r}')
  quota="${QUOTA_GB:-}"
  # 配置里填了非数字（如 "1TB"）时按未设置处理，避免 awk 除零把报告写坏
  case "$quota" in '' | *[!0-9.]*) quota="" ;; esac
  awk -v q="$quota" 'BEGIN{exit !(q+0 > 0)}' || quota=""
  # 覆盖不足 24 小时时，日均样本偏差大，不给月底预测和超量告警
  local enough=1
  awk -v h="$hours" 'BEGIN{exit !(h < 24)}' && enough=0

  say ""
  say "  ${B}本月流量估算${R} ${D}（采样 ${first} 起，${label}）${R}"
  if [ -n "$quota" ]; then
    printf '  已用 %.1f GB / 套餐 %s GB（%.0f%%）   日均 %.1f GB' \
      "$used" "$quota" "$(awk -v u="$used" -v q="$quota" 'BEGIN{printf "%.0f", u*100/q}')" "$daily"
    if [ "$enough" = "1" ]; then
      printf '，预计月底 %.0f GB\n' "$proj"
      if awk -v p="$proj" -v q="$quota" 'BEGIN{exit !(p > q*0.9)}'; then
        note "按当前速率月底会接近/超过套餐（预计 ${proj} / ${quota} GB），建议分流或调低上限"
      fi
    else
      printf '（覆盖 %.1f 小时，不足 24 小时，暂不推算月底）\n' "$hours"
    fi
  else
    printf '  已用 %.1f GB   日均 %.1f GB' "$used" "$daily"
    if [ "$enough" = "1" ]; then printf '，预计月底 %.0f GB\n' "$proj"; else printf '（覆盖 %.1f 小时，暂不推算月底）\n' "$hours"; fi
    dim "  想按套餐提醒：在 /etc/cake-fairshare/config 里设 QUOTA_GB=1024 这类上限"
    dim "  只按出方向计费的机器（如 Lightsail）再加 QUOTA_MODE=\"egress\""
  fi
  dim "  依据是每分钟采样；若中途重启采样 timer，统计会以已有样本为准"
}

# 入口方向的丢包不能直接看 tc 的 dropped：其中绝大多数是 ack-filter 主动丢的
# 重复 ACK（纯 ACK 不承载数据，丢掉只会让对端少发 ACK，用户无感）。
# 真正影响体验的是「数据包」被丢，这里把两者拆开，只按数据包算比例。
report_ingress_drops() {
  local ifc ifb all pkt drp ack data ratio verdict
  ifc=$(printf '%s' "${IFACES:-}" | awk '{print $1}')
  [ -n "$ifc" ] || ifc=$(primary_iface)
  [ -n "$ifc" ] || return 0
  ifb=$(get_state "$ifc" IFB)
  [ -n "$ifb" ] || ifb="ifb0"
  all=$(tc -s qdisc show dev "$ifb" 2>/dev/null)
  [ -n "$all" ] || return 0
  read -r pkt drp <<<"$(printf '%s\n' "$all" \
    | sed -n 's/.* bytes \([0-9]*\) pkt (dropped \([0-9]*\),.*/\1 \2/p' | head -n1)"
  [ -n "${pkt:-}" ] || return 0
  ack=$(printf '%s\n' "$all" | awk '/ack_drop/ {for (i = 2; i <= 4; i++) s += $i} END {print s + 0}')
  data=$((drp - ack)); [ "$data" -lt 0 ] && data=0
  ratio=$(awk -v d="$data" -v p="$pkt" -v t="$drp" \
    'BEGIN { n = p + t; printf "%.3f", (n > 0 ? d * 100 / n : 0) }')
  verdict=$(awk -v r="$ratio" 'BEGIN{
    if (r < 0.1) print "正常"
    else if (r < 0.5) print "轻微"
    else print "异常" }')
  cnt_fmt() {
    if [ "$1" -ge 10000 ]; then awk -v n="$1" 'BEGIN{printf "%.0f 万", n/10000}'; else printf '%s' "$1"; fi
  }
  if [ "$drp" -eq 0 ]; then
    printf '  入口丢弃：0 包 → %s（上游没有丢包）\n' "$verdict"
    return 0
  fi
  printf '  入口丢弃：%s包 → %s（ACK 过滤 %s，真实数据 %s，占 %s%%）\n' \
    "$(cnt_fmt "$drp")" "$verdict" "$(cnt_fmt "$ack")" "$(cnt_fmt "$data")" "$ratio"
  if [ "$verdict" = "正常" ]; then
    dim "  ACK 过滤是入口整形的正常手段；数据丢弃 <0.1% 时 TCP 会自动重传，用户只会看到速度贴顶"
  else
    dim "  数据丢弃偏高会影响用户上传（UDP 类业务直接丢），建议提高整形上限或分流"
  fi
  return 0
}

health_report() {
  load_conf
  if [ ! -r "$SAMPLE_LOG" ]; then
    note "还没有采样数据"
    dim "  先到菜单第 10 项开启采样（每分钟记一次），累积几小时后这里就有报告了"
    return 1
  fi

  local cap_e cap_i n sf cutoff ifc qdisc_now
  cap_e=$(unit_num "${RATE_EGRESS:-$RATE}")
  cap_i=$(unit_num "${RATE_INGRESS:-$RATE}")
  ifc=$(printf '%s' "$IFACES" | awk '{print $1}')
  [ -n "$ifc" ] || ifc=$(primary_iface)
  qdisc_now=$(root_qdisc "$ifc")
  # 只统计最近 DATA_KEEP_DAYS 天（含今天）。日志本身也按这个窗口裁剪，
  # 这里再筛一次，保证刚裁剪前后、以及手工导入的旧数据不会混进报告。
  cutoff=$(date -d "-$((DATA_KEEP_DAYS - 1)) days" '+%F' 2>/dev/null)
  sf="${TMPDIR:-/tmp}/.cfs_sample.$$"
  if [ -n "$cutoff" ] && awk -v c="$cutoff" 'substr($0, 1, 10) >= c' "$SAMPLE_LOG" >"$sf" 2>/dev/null; then
    :
  else
    cp "$SAMPLE_LOG" "$sf"
  fi
  n=$(wc -l <"$sf")

  if [ "$n" -lt 2 ]; then
    note "采样数据只有 ${n} 条，还不够生成报告"
    dim "  采样每分钟 1 条，跑十几分钟后再看就有内容了"
    rm -f "$sf"
    return 1
  fi

  say ""
  if [ -n "${NODE_NAME:-}" ]; then
    say "${B}带宽健康报告${R}  ${D}[$NODE_NAME]${R}"
  else
    say "${B}带宽健康报告${R}"
  fi
  hr
  printf '  整形上限：下行 %s Mbps / 上行 %s Mbps\n' "$cap_e" "$cap_i"
  if [ "$qdisc_now" = "cake" ] || [ "$qdisc_now" = "cake_mq" ]; then
    printf '  整形状态：cake 已生效（%s）\n' "$ifc"
  else
    printf '  整形状态：%b未生效%b（%s 根队列是 %s，不是 cake）\n' "$RD" "$R" "$ifc" "${qdisc_now:-?}"
  fi
  printf '  采样样本：%s 条（近 %s 天，每分钟 1 条）\n' "$n" "$DATA_KEEP_DAYS"
  hr

  awk -F, -v ce="$cap_e" -v ci="$cap_i" '
    {
      ts = $1; rx = $2 + 0; tx = $3 + 0; cn = $7 + 0
      key = substr(ts, 1, 13)
      if (!(key in seen)) { seen[key] = 1; order[++h] = key }
      cnt[key]++
      sr[key] += rx; st[key] += tx
      if (tx > mx[key]) mx[key] = tx
      if (rx > mr[key]) mr[key] = rx
      if (cn > mc[key]) mc[key] = cn
      if (tx > gmax) { gmax = tx; gmax_t = ts }
      if (rx > gramax) gramax = rx
      if ($8 != "" && $9 + 0 > pmax[$8]) pmax[$8] = $9 + 0
      if ($10 != "" && $11 + 0 > pmax[$10]) pmax[$10] = $11 + 0
      if ($12 != "" && $13 + 0 > pmax[$12]) pmax[$12] = $13 + 0
      # 14/15 列是出口/入口 backlog（旧版日志没有这两列，按 0 处理）
      if ($14 + 0 > mebk) mebk = $14 + 0
      if ($15 + 0 > mibk) mibk = $15 + 0
      first = (first == "" ? ts : first)
      last = ts
      # 连续饱和检测：样本每分钟 1 条，连续 30 条 ≥90% 即持续饱和半小时
      if (ce > 0) {
        if (tx >= ce * 0.9) {
          erun++
          if (erun == 1) erun_t = ts
          if (erun > ermax) { ermax = erun; ermax_t = erun_t; ermax_v = tx }
        } else erun = 0
      }
      if (ci > 0) {
        if (rx >= ci * 0.9) {
          irun++
          if (irun == 1) irun_t = ts
          if (irun > irmax) { irmax = irun; irmax_t = irun_t; irmax_v = rx }
        } else irun = 0
      }
    }
    END {
      # 中文表头不能交给 printf 的 %-Ns 补齐：它按字节算宽度（汉字 3 字节只占 2 列），
      # 会让表头整体左移。这里直接写死对齐好的表头（各列右边界 22/31/42/53/64）。
      print "  时段            样本 连接峰值   下行峰值   下行均值   上行均值"
      for (i = 1; i <= h; i++) {
        k = order[i]
        # 不在这里判"是否被外部限速"：连接数含出站到目标站的连接，
        # 空闲时连接很多但流量很低是常态，据此判定必然误报（实测 307 连接 / 26 Mbps 被误标）。
        printf "  %-13s %6d %8d %10.1f %10.1f %10.1f\n", substr(k,6) ":00", cnt[k], mc[k], mx[k], st[k]/cnt[k], sr[k]/cnt[k]
      }
      printf "\n  记录区间：%s  ~  %s\n", first, last
      printf "  下行峰值：%.1f Mbps（%s）\n", gmax, gmax_t
      printf "  上行峰值：%.1f Mbps\n", gramax
      if (ce > 0) printf "  出口峰值占用：%.0f%%（%.1f / %.1f Mbps）\n", gmax * 100 / ce, gmax, ce
      if (gmax > ce * 1.05) printf "  %s\n", "注：峰值高于整形上限，说明该时段整形被临时关闭过（例如手动测速）"

      printf "  队列最大积压：出口 %d 字节 / 入口 %d 字节\n", mebk, mibk
      if (mebk <= 0 && mibk <= 0)
        printf "  %s\n", "→ 队列从未被填满：上限比实际需求宽，不会成为瓶颈（也就没有提速空间被浪费）"
      else if (mebk > 0 || mibk > 0)
        printf "  %s\n", "→ 出现过排队：上限确实在起作用，公平分配已生效"

      # 连续半小时以上贴着上限，才是"需要分流/提额"的信号；
      # 单条样本冲高不算，避免晚高峰一次突发就报警。
      if (ermax >= 30)
        printf "  %s\n", "→ 饱和告警：出口自 " substr(ermax_t, 6, 11) " 起连续 " ermax " 分钟 ≥90%（峰值 " sprintf("%.1f", ermax_v) " / " sprintf("%.1f", ce) " Mbps），建议分流或临时提高上限"
      if (irmax >= 30)
        printf "  %s\n", "→ 饱和告警：入口自 " substr(irmax_t, 6, 11) " 起连续 " irmax " 分钟 ≥90%（峰值 " sprintf("%.1f", irmax_v) " / " sprintf("%.1f", ci) " Mbps）"

      if (gmax < ce * 0.5 && mebk <= 0)
        printf "  %s\n", "提示：峰值不到上限一半且从不排队，说明这台机器当前用不满这个带宽"

      np = 0
      for (ip in pmax) { np++; pl[np] = ip }
      if (np > 0) {
        printf "\n  连接最集中的客户端 IP：\n"
        shown = 0
        for (i = 1; i <= np && shown < 3; i++) {
          bi = i
          for (j = i + 1; j <= np; j++) if (pmax[pl[j]] > pmax[pl[bi]]) bi = j
          t = pl[i]; pl[i] = pl[bi]; pl[bi] = t
          if (pmax[pl[i]] >= 5) {
            printf "    %-22s 峰值 %d 条连接\n", pl[i], pmax[pl[i]]
            shown++
          }
        }
        if (shown == 0) printf "    （没有单个 IP 超过 5 条连接）\n"
      }
    }
  ' "$sf"
  report_ingress_drops
  hr

  ST_ALERTS=0; ST_PEAK_LOWS=0; ST_MEAS=0; ST_RECORDS=0
  show_speedtest_history
  show_traffic_estimate
  rm -f "$sf"

  say ""
  hr
  if [ "${ST_RECORDS:-0}" -lt 5 ]; then
    note "测速记录只有 ${ST_RECORDS:-0} 条，样本不足，暂不判定是否被限速"
    dim "  开启自动测速（菜单 12 → 2 → 1）或手动多测几次后再看"
  elif [ "${ST_ALERTS:-0}" -eq 0 ]; then
    if [ "${ST_PEAK_LOWS:-0}" -gt 0 ]; then
      ok "平峰测速正常；${ST_PEAK_LOWS} 次高峰（19:00~01:00）偏低属常见波动"
    elif [ "${ST_MEAS:-0}" -gt 0 ]; then
      ok "测速偏低已复核为测速服务异常（直连下载正常），线路本身没有问题"
    else
      ok "历史测速未发现异常，带宽表现正常"
    fi
    [ "${ST_MEAS:-0}" -gt 0 ] && dim "其中 ${ST_MEAS} 次经直连下载复核为测速服务异常（蓝色标出），不计入限速判断"
    [ "${ST_UNVER:-0}" -gt 0 ] && dim "另有 ${ST_UNVER} 次因探针不可达无法复核（灰色标出），未计入判断"
  else
    note "历史测速中有 ${ST_ALERTS} 次明显偏低（已用黄色标出），其余时间正常"
    dim "  短暂一两次通常是上游抖动或当时本机流量占满；频繁出现才需要考虑换线路或找服务商"
    [ "${ST_PEAK_LOWS:-0}" -gt 0 ] && dim "另有 ${ST_PEAK_LOWS} 次落在高峰时段，按常见波动统计，未计入异常"
    [ "${ST_MEAS:-0}" -gt 0 ] && dim "另有 ${ST_MEAS} 次经直连下载复核为测速服务异常，未计入异常"
    [ "${ST_UNVER:-0}" -gt 0 ] && dim "另有 ${ST_UNVER} 次因探针不可达无法复核，未计入异常"
  fi
  dim "  说明：采样是「实际用量」，空闲时速度当然是 0，用量低不等于被限速。"
  dim "        采样也看不出上游是否在限速——被云网关丢掉的包，系统里根本看不到。"
  dim "        判断有没有被限速只能靠「历史测速记录」，偏低的那几条已经标出来了。"
}

install_daily_timer() {
  cat >"$REPORT_UNIT" <<'EOF'
[Unit]
Description=CAKE bandwidth daily report
After=cake-fairshare.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/cake-fairshare daily
EOF
  cat >"${REPORT_UNIT%.service}.timer" <<'EOF'
[Unit]
Description=Daily CAKE bandwidth health report at 23:00

[Timer]
OnCalendar=*-*-* 23:00:00
Persistent=true
Unit=cake-fairshare-report.service

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now cake-fairshare-report.timer >/dev/null 2>&1
}

daily_report() {
  load_conf
  mkdir -p "$(dirname "$DAILY_LOG")" 2>/dev/null
  {
    printf '\n===== %s%s =====\n' "${NODE_NAME:+$NODE_NAME  }" "$(date '+%F %H:%M')"
    health_report
  } >>"$DAILY_LOG" 2>&1
}

show_daily() {
  if [ ! -s "$DAILY_LOG" ]; then
    note "还没有日报"
    dim "  开启后每天 23:00 自动生成；也可以现在按 5 生成一次"
    return 1
  fi
  say ""
  say "${B}带宽日报${R} ${D}（$DAILY_LOG，显示最近 120 行）${R}"
  hr
  tail -n 120 "$DAILY_LOG" | sed 's/^/  /'
}

speedtest_bin() {
  command -v speedtest 2>/dev/null || command -v speedtest-cli 2>/dev/null
}

speedtest_arch() {
  case "$(uname -m)" in
    x86_64 | amd64) printf 'x86_64\n' ;;
    aarch64 | arm64) printf 'aarch64\n' ;;
    armv7l | armv6l) printf 'armhf\n' ;;
    i386 | i686) printf 'i386\n' ;;
    *) return 1 ;;
  esac
}

fetch_file() {
  # $1=URL $2=目标文件；curl 失败时再用 wget 兜一次
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 10 --max-time 180 "$1" -o "$2" && return 0
  fi
  if command -v wget >/dev/null 2>&1; then
    wget -qO "$2" --timeout=180 "$1" && return 0
  fi
  return 1
}

install_speedtest_bin() {
  # 官方静态二进制兜底：不依赖发行版仓库，Alpine 等精简系统也能用
  local ver="1.2.0" arch url tmpd
  arch=$(speedtest_arch) || {
    note "CPU 架构 $(uname -m) 没有官方二进制包，无法自动安装"
    logline "SPEEDTEST install fail arch=$(uname -m)"
    return 1
  }

  # Alpine 默认可能缺 wget 与证书；补齐依赖，失败也不阻塞后续判断
  if command -v apk >/dev/null 2>&1; then
    apk add --no-cache wget ca-certificates tar >/dev/null 2>&1 || true
  fi
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
      DEBIAN_FRONTEND=noninteractive apt-get install -y wget ca-certificates >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y wget ca-certificates >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
      yum install -y wget ca-certificates >/dev/null 2>&1 || true
    fi
  fi
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    bad "缺少 curl/wget，无法下载二进制"
    logline "SPEEDTEST install fail no-downloader"
    return 1
  fi
  if ! command -v tar >/dev/null 2>&1; then
    bad "缺少 tar，无法解压二进制包"
    logline "SPEEDTEST install fail no-tar"
    return 1
  fi

  tmpd=$(mktemp -d) || { bad "创建临时目录失败"; return 1; }
  url="https://install.speedtest.net/app/cli/ookla-speedtest-${ver}-linux-${arch}.tgz"
  say "  下载官方二进制（${arch}）：$url"
  if ! fetch_file "$url" "$tmpd/pkg.tgz" 2>/dev/null || [ ! -s "$tmpd/pkg.tgz" ]; then
    rm -rf "$tmpd"
    bad "二进制下载失败（检查网络/代理）"
    logline "SPEEDTEST install fail bin-download arch=$arch"
    return 1
  fi
  if ! tar -xzf "$tmpd/pkg.tgz" -C "$tmpd" 2>/dev/null || [ ! -f "$tmpd/speedtest" ]; then
    rm -rf "$tmpd"
    bad "二进制包解压失败"
    logline "SPEEDTEST install fail bin-extract arch=$arch"
    return 1
  fi

  mkdir -p /usr/local/bin
  if ! cp "$tmpd/speedtest" /usr/local/bin/speedtest || ! chmod 0755 /usr/local/bin/speedtest; then
    rm -rf "$tmpd"
    bad "无法写入 /usr/local/bin/speedtest"
    logline "SPEEDTEST install fail bin-copy arch=$arch"
    return 1
  fi
  rm -rf "$tmpd"

  [ -x /usr/local/bin/speedtest ] || return 1
  SPEEDTEST_BIN_PATH="/usr/local/bin/speedtest"
  return 0
}

ensure_speedtest() {
  # 缺失时自动安装测速 CLI，结果放进 SPEEDTEST_BIN_PATH。
  # 交互、定时器（无 tty）都走这里，不让用户自己去装。
  # 路线：发行版仓库 → 官方静态二进制兜底。
  # 国内机器用直连探针，不需要也没有 Ookla 参与
  if [ "${SPEEDTEST_ENGINE:-ookla}" = "probe" ]; then return 0; fi
  local url="" pm="" installed=0 tmp=""
  SPEEDTEST_BIN_PATH=$(speedtest_bin)
  [ -n "$SPEEDTEST_BIN_PATH" ] && return 0

  say ""
  say "${B}未检测到 speedtest，正在自动安装${R}"
  logline "SPEEDTEST install begin"

  if command -v apt-get >/dev/null 2>&1; then
    pm=apt
    url="https://install.speedtest.net/app/cli/install.deb.sh"
  elif command -v dnf >/dev/null 2>&1; then
    pm=dnf
    url="https://install.speedtest.net/app/cli/install.rpm.sh"
  elif command -v yum >/dev/null 2>&1; then
    pm=yum
    url="https://install.speedtest.net/app/cli/install.rpm.sh"
  fi

  if [ -n "$pm" ]; then
    say "  尝试官方软件源安装..."
    tmp=$(mktemp) || tmp=""
    if [ -n "$tmp" ] && fetch_file "$url" "$tmp" 2>/dev/null && bash "$tmp" >/dev/null 2>&1; then
      case "$pm" in
        apt)
          apt-get update -qq >/dev/null 2>&1 || true
          DEBIAN_FRONTEND=noninteractive apt-get install -y speedtest >/dev/null 2>&1 && installed=1
          # 官方源不可用时退回 Debian 自带的 speedtest-cli（输出格式兼容）
          [ "$installed" -eq 1 ] || { DEBIAN_FRONTEND=noninteractive apt-get install -y speedtest-cli >/dev/null 2>&1 && installed=1; }
          ;;
        dnf) dnf install -y speedtest >/dev/null 2>&1 && installed=1 ;;
        yum) yum install -y speedtest >/dev/null 2>&1 && installed=1 ;;
      esac
    else
      note "官方软件源不可用，改用官方二进制安装"
    fi
    [ -n "$tmp" ] && rm -f "$tmp"
  fi

  SPEEDTEST_BIN_PATH=$(speedtest_bin)
  if [ -n "$SPEEDTEST_BIN_PATH" ]; then
    ok "已自动安装：$SPEEDTEST_BIN_PATH"
    logline "SPEEDTEST install ok path=$SPEEDTEST_BIN_PATH"
    return 0
  fi

  say "  改用官方二进制安装（不依赖系统仓库）..."
  if install_speedtest_bin; then
    ok "已自动安装：$SPEEDTEST_BIN_PATH"
    logline "SPEEDTEST install ok path=$SPEEDTEST_BIN_PATH"
    return 0
  fi

  bad "自动安装失败"
  dim "  可手动安装： curl -fsSL https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-x86_64.tgz | tar xz && mv speedtest /usr/local/bin/"
  logline "SPEEDTEST install fail"
  return 1
}

set_default_timezone() {
  # 默认北京时间：只在仍是 UTC 时改，用户已经选过的地方时区不动
  command -v timedatectl >/dev/null 2>&1 || return 1
  local cur
  cur=$(timedatectl show -p Timezone --value 2>/dev/null)
  [ -n "$cur" ] || cur=$(cat /etc/timezone 2>/dev/null)
  case "$cur" in
    UTC | Etc/UTC | Etc/GMT | Etc/GMT+0 | Etc/Universal) ;;
    *) return 0 ;;
  esac
  timedatectl set-timezone Asia/Shanghai >/dev/null 2>&1 || return 1
  ok "时区已设为北京时间（Asia/Shanghai）"
  logline "TZ set Asia/Shanghai (was $cur)"
}

pick_speedtest_server() {
  # 自动固定测速点：最近 3 个候选各测一次，取双向都稳的那个。
  # 调用时机在整形生效之后，测速流量被 CAKE 限住，不会冲击在线用户。
  # $1=1 强制重选（原固定点被 Ookla 下架 / 连续偏低时），会跳过旧 id，
  # 否则旧点仍在候选里，重选可能又选回同一个。
  local bin ids id out dl ul sc best_id="" best=0 force="${1:-0}" old="${AUTO_TEST_SERVER_ID:-}"
  bin=$(speedtest_bin) || return 1
  [ -n "$old" ] && [ "$force" != "1" ] && return 0
  ids=$("$bin" -L 2>/dev/null | awk '$1 ~ /^[0-9]+$/ {print $1}' | head -n 4)
  [ -n "$ids" ] || return 1
  say "  自动挑选测速点（候选：$(printf '%s' "$ids" | tr '\n' ' ')）"
  for id in $ids; do
    [ "$id" = "$old" ] && continue
    # 定时器里 HOME 由 unit 提供，这里再兜一层，避免手工/其它调用方式崩溃
    out=$(HOME="${HOME:-/root}" "$bin" --accept-license --accept-gdpr --server-id="$id" 2>/dev/null)
    dl=$(printf '%s\n' "$out" | grep -m1 'Download:' | grep -oE '[0-9]+(\.[0-9]+)?' | head -n1)
    ul=$(printf '%s\n' "$out" | grep -m1 'Upload:' | grep -oE '[0-9]+(\.[0-9]+)?' | head -n1)
    [ -n "$dl" ] && [ -n "$ul" ] || continue
    sc=$(awk -v a="$dl" -v b="$ul" 'BEGIN{printf "%d", (a < b ? a : b)}')
    dim "  候选 $id：下行 ${dl} / 上行 ${ul} Mbps"
    if [ "$sc" -gt "$best" ]; then best="$sc"; best_id="$id"; fi
  done
  [ -n "$best_id" ] || return 1
  AUTO_TEST_SERVER_ID="$best_id"
  save_conf
  ok "已固定测速点：$best_id（双向 ${best} Mbps 以上）"
  logline "SPEEDTEST server pinned id=$best_id score=$best"
}

bootstrap_extras() {
  # 首次安装收尾：时区、测速工具、采样与日报。
  # 安装阶段**不跑任何测速**（包括固定测速点）：测速是真实流量，
  # 用户没要求就不该在装脚本时产生。等用户在菜单里开启自动测速时再固定测速点。
  set_default_timezone || true
  if ensure_speedtest; then
    install_log_timer >/dev/null 2>&1 && ok "已开启每分钟采样"
    install_daily_timer >/dev/null 2>&1 && ok "已开启每日 23:00 日报"
    note "自动测速默认关闭，安装阶段也不会跑测速（每次约几十到几百 MB）"
    dim "  需要时： cake → 10) 采样日志与现场诊断 → 9) 开启自动测速"
  else
    note "测速工具安装失败；采样与日报不受影响"
    install_log_timer >/dev/null 2>&1 && ok "已开启每分钟采样"
    install_daily_timer >/dev/null 2>&1 && ok "已开启每日 23:00 日报"
    dim "  装好测速工具后： cake → 10) 采样日志与现场诊断 → 9) 开启自动测速"
  fi
}

iface_rate_mbps() {
  # 3 秒采样，输出 "入向Mbps 出向Mbps"
  local ifc="$1" a b
  a=$(awk -v d="$ifc" '$1==d":" {print $2, $10}' /proc/net/dev)
  sleep 3
  b=$(awk -v d="$ifc" '$1==d":" {print $2, $10}' /proc/net/dev)
  awk -v a="$a" -v b="$b" 'BEGIN{
    split(a, x, " "); split(b, y, " ")
    printf "%.2f %.2f\n", (y[1] - x[1]) * 8 / 3e6, (y[2] - x[2]) * 8 / 3e6
  }'
}

recent_record() {
  # 距上一次测速是否还不到配置的间隔（防手动重跑/定时器抖动写重复数据）。
  # 旧实现按「本小时是否已有记录」去重，间隔小于 60 分钟时会把同一小时内
  # 后面的轮次全部挡掉，20 分钟间隔实际只跑成了每小时一次。
  local dir="$1" gap="${AUTO_TEST_INTERVAL_MIN:-60}" newest mt now
  case "$gap" in '' | *[!0-9]*) gap=60 ;; esac
  newest=$(ls -1t "$dir"/speedtest_* 2>/dev/null | head -1)
  [ -n "$newest" ] || return 1
  mt=$(stat -c %Y "$newest" 2>/dev/null) || return 1
  now=$(date +%s)
  # 取间隔的 70% 做门槛：允许定时器十几秒的误差，又能挡住立即重跑
  [ $((now - mt)) -lt $((gap * 60 * 7 / 10)) ]
}

speedtest_baseline() {
  # 历史基准：最近 60 条里的最高下行/上行。
  # 用最大值而不是均值，避免连续掉速后把基准也拉低、反而判成"正常"。
  local dir="$1" f dl ul maxdl=0 maxul=0
  for f in $(ls -1t "$dir"/speedtest_* 2>/dev/null | head -60); do
    dl=$(grep -m1 'Download:' "$f" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
    [ -n "$dl" ] || continue
    ul=$(grep -m1 'Upload:' "$f" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
    maxdl=$(awk -v a="$maxdl" -v b="$dl" 'BEGIN{print (b>a)?b:a}')
    if [ -n "$ul" ]; then maxul=$(awk -v a="$maxul" -v b="$ul" 'BEGIN{print (b>a)?b:a}'); fi
  done
  printf '%s %s\n' "$maxdl" "$maxul"
}

probe_baseline() {
  # 国内探针专用基准：只统计探针记录，避免切换引擎时拿 Ookla 的 133M 当基准，
  # 把正常测到的 90~100M 误判成偏低。样本不足 3 条时不判定。
  local dir="$1" f dl max=0 n=0
  for f in $(ls -1t "$dir"/speedtest_* 2>/dev/null | head -60); do
    grep -q '国内直连探针' "$f" 2>/dev/null || continue
    # 整形没生效时的异常高值不能当基准，否则会把正常测速全判成偏低
    grep -q '^# judge=over' "$f" 2>/dev/null && continue
    dl=$(grep -m1 'Download:' "$f" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
    [ -n "$dl" ] || continue
    n=$((n + 1))
    max=$(awk -v a="$max" -v b="$dl" 'BEGIN{print (b>a)?b:a}')
  done
  [ "$n" -ge 3 ] || max=0
  printf '%s %s\n' "$max" "$n"
}

speedtest_server_invalid() {
  # 区分「固定测速点不可用」和「网络抖动/超时」。
  # 前者换点即可恢复，后者换点没意义，只会把好好的 ID 改掉。
  case "$1" in
    *NoServersException* | *"No servers defined"* | *"Invalid server id"* | \
      *"Server not found"* | *"does not exist"* | *"Unable to connect to server"*) return 0 ;;
  esac
  return 1
}

speedtest_try() {
  # 指定测速点跑一次，完整输出写到 $4，成功时输出 "下行 上行"
  local bin="$1" sid="$2" home_dir="$3" outf="$4" opt dl ul
  opt="--accept-license --accept-gdpr"
  [ -n "$sid" ] && opt="$opt --server-id=$sid"
  # shellcheck disable=SC2086
  HOME="$home_dir" "$bin" $opt >"$outf" 2>&1 || return 1
  dl=$(grep -m1 'Download:' "$outf" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
  ul=$(grep -m1 'Upload:' "$outf" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
  [ -n "$dl" ] || return 1
  printf '%s %s\n' "$dl" "${ul:-0}"
}

http_probe_dl() {
  # 用固定大小的下载文件测真实下行能力（Mbps），作为 Ookla 之外的第三方证据。
  # 单条 TCP 流受 BDP 限制，跑不满长肥链路，所以开 4 路并发再相加。
  # 只读下载、写完即删，不落盘、不影响转发。
  local url="${1:-${PROBE_URL:-$PROBE_URL_DEF}}" secs="${PROBE_SECS:-8}" i s speed=0 tmp got=0
  command -v curl >/dev/null 2>&1 || { printf '0\n'; return 1; }
  tmp="${TMPDIR:-/tmp}/.cfs_probe.$$"
  for i in 1 2 3 4; do
    curl -sS -L --max-time "$secs" -o /dev/null -w '%{speed_download}' "$url" \
      >"${tmp}.${i}" 2>/dev/null &
  done
  wait
  for i in 1 2 3 4; do
    s=$(cat "${tmp}.${i}" 2>/dev/null)
    case "$s" in '' | *[!0-9.]*) s=0 ;; esac
    awk -v v="$s" 'BEGIN{exit !(v > 0)}' && got=1
    speed=$(awk -v a="$speed" -v b="$s" 'BEGIN{printf "%.0f", a + b}')
  done
  rm -f "${tmp}".1 "${tmp}".2 "${tmp}".3 "${tmp}".4
  awk -v b="$speed" 'BEGIN{printf "%.1f\n", b * 8 / 1000000}'
  # 四路全部没拿到字节（地址被墙、超时、curl 不可用）时返回 1：
  # 这表示「没法复核」，不是「实测为 0」，调用方不应据此判定线路偏低。
  [ "$got" = "1" ]
}

probe_url_host() {
  # 从 URL 中取出主机名：https://a.b/c/d -> a.b
  local u="$1" h
  h="${u#*://}"
  h="${h%%/*}"
  h="${h%%:*}"
  printf '%s\n' "$h"
}

probe_host_internal() {
  # 主机名解析到内网/保留地址时返回 0，表示不能当公网基线用。
  # 背景：腾讯云等厂商的镜像域名会解析到 169.254.0.3 这类内网 VIP，
  # 走内网网关，不受平台公网带宽限制，测出来的速度是内网带宽，会严重高估。
  local h="$1" ip
  [ -n "$h" ] || return 1
  ip=$(getent ahostsv4 "$h" 2>/dev/null | awk 'NR==1{print $1}')
  [ -n "$ip" ] || return 1
  case "$ip" in
    169.254.* | 10.* | 192.168.* | 127.* | \
      172.1[6-9].* | 172.2[0-9].* | 172.3[01].*) return 0 ;;
  esac
  return 1
}

probe_round_once() {
  # 跑一轮：对每个可用源各做一次多路并发下载，取本轮最好值。
  # 内网源直接跳过并统计，返回值用 "-" 占位保证字段位置稳定。
  # 输出 "本轮最好Mbps 命中地址 有效源数 源总数 跳过数 跳过主机列表"
  local urls="$1" u v h best=0 best_url="" ok=0 total=0 skipped=0 sh=""
  for u in $urls; do
    total=$((total + 1))
    h=$(probe_url_host "$u")
    if probe_host_internal "$h"; then
      skipped=$((skipped + 1))
      sh="${sh}${sh:+,}$h"
      continue
    fi
    v=$(http_probe_dl "$u" 2>/dev/null)
    case "$v" in '' | *[!0-9.]*) v=0 ;; esac
    awk -v a="$v" 'BEGIN{exit !(a > 0)}' && ok=$((ok + 1))
    if awk -v a="$v" -v b="$best" 'BEGIN{exit !(a > b)}'; then
      best="$v"
      best_url="$u"
    fi
  done
  printf '%s %s %s %s %s %s\n' "$best" "${best_url:--}" "$ok" "$total" "$skipped" "${sh:--}"
}

probe_engine_dl() {
  # 国内探针：多源 + 自适应多轮，综合判断真实下行能力。
  # $1 = 当前整形上限(Mbps)，0 表示未知（未知时按「偏低就复核」处理）。
  #
  # 判定策略（这是本函数的核心，改之前请先读）：
  #   ① 首轮跑全部可用源，取最好值；
  #   ② 首轮已达上限 × PROBE_RETRY_PCT%（默认 85%）→ 说明测量已经触顶，
  #      再多轮只会白烧流量，直接采信并返回；
  #   ③ 首轮明显低于上限 → 可能是测速源自己慢，也可能是链路/平台真限速，
  #      追加轮次复核，用多轮的最大值逼近真实容量（最好值最接近真实能力）；
  #   ④ 一轮都没拿到字节 → 判定为「无法测量」，多轮再试一次后如实上报，
  #      绝不当成「实测 0 Mbps」去误判线路故障；
  #   ⑤ 内网源（169.254/10/172.16-31/192.168）一律跳过并单独报告，
  #      避免把云厂商内网带宽误当成公网能力。
  #
  # 输出 "Mbps 命中地址 实际轮次 有效源数 跳过源数 跳过主机 判定"
  #   判定 ∈ cap(已达上限) / over(超过上限，整形未生效) / low(稳定低于上限) / flaky(波动大) / nodata(测不到)
  # 返回 1 表示无法测量（不是测得 0）。
  local cap="${1:-0}" urls="${PROBE_URLS:-$PROBE_URLS_DEF}"
  local round=0 best=0 best_url="-" got=0 verdict=""
  local ok=0 skipped=0 shost="-" samples=""
  local b2 u2 o2 t2 s2 h2 need_more=0
  case "$cap" in '' | *[!0-9]*) cap=0 ;; esac
  case "$PROBE_MAX_ROUNDS" in '' | *[!0-9]*) PROBE_MAX_ROUNDS=3 ;; esac
  case "$PROBE_RETRY_PCT" in '' | *[!0-9]*) PROBE_RETRY_PCT=85 ;; esac

  while [ "$round" -lt "$PROBE_MAX_ROUNDS" ]; do
    round=$((round + 1))
    read -r b2 u2 o2 t2 s2 h2 <<<"$(probe_round_once "$urls")"
    case "$b2" in '' | *[!0-9.]*) b2=0 ;; esac
    case "$o2" in '' | *[!0-9]*) o2=0 ;; esac
    [ "$o2" -gt 0 ] 2>/dev/null && got=1
    ok="$o2"
    skipped="${s2:-0}"
    shost="${h2:--}"
    if [ "$u2" != "-" ] && awk -v a="$b2" -v b="$best" 'BEGIN{exit !(a > b)}'; then
      best="$b2"
      best_url="$u2"
    fi
    samples="${samples}${samples:+ }$b2"

    if [ "$round" -eq 1 ]; then
      if [ "$got" != "1" ]; then
        need_more=1                      # 一个源都没通，必须复核
      elif [ "$cap" -le 0 ]; then
        need_more=1                      # 没有上限做参照，无法判断是否触顶，必须多轮
      elif awk -v b="$b2" -v c="$cap" -v p="$PROBE_RETRY_PCT" \
        'BEGIN{exit !(b < c * p / 100)}'; then
        need_more=1                      # 没接近整形上限，可能被源限制
      fi
      [ "$need_more" = "1" ] || break    # 已经触顶，一轮足够
    fi
  done

  # 综合判定：多轮的最大值逼近真实容量，最大/最小比反映稳定性。
  # cap>0 才能谈「是否触顶」；cap=0（未做整形）只报实测值，不硬套低/高结论。
  verdict=$(printf '%s\n' "$samples" | awk -v c="$cap" -v p="$PROBE_RETRY_PCT" '
    { v[++n] = $1 + 0; if ($1 + 0 > mx) mx = $1 + 0; if (mn == "" || $1 + 0 < mn) mn = $1 + 0 }
    END {
      if (mx <= 0) { print "nodata"; exit }
      # 超过整形上限 15% 以上：不是"触顶"，而是整形根本没生效（或测速源异常）
      if (c > 0 && mx > c * 1.15) { print "over"; exit }
      if (c > 0 && mx >= c * p / 100) { print "cap"; exit }
      if (n > 1 && mn > 0 && mx / mn >= 1.5) { print "flaky"; exit }
      if (c > 0) { print "low"; exit }
      print "ok"
    }')

  printf '%s %s %s %s %s %s %s\n' "$best" "$best_url" "$round" "$ok" "$skipped" "$shost" "$verdict"
  [ "$got" = "1" ]
}

http_probe_ul() {
  # 4 路并发 POST 到国内端点，测真实上行（Mbps）。$1=地址，$2=每路大小(MB)
  local url="$1" mb="${2:-10}" secs="${PROBE_SECS:-8}" i s speed=0 tmp got=0
  [ -n "$url" ] || { printf '0\n'; return 1; }
  command -v curl >/dev/null 2>&1 || { printf '0\n'; return 1; }
  tmp="${TMPDIR:-/tmp}/.cfs_up.$$"
  head -c $((mb * 1024 * 1024)) /dev/zero >"${tmp}.bin" 2>/dev/null
  for i in 1 2 3 4; do
    curl -sS -o /dev/null --max-time "$secs" -X POST --data-binary @"${tmp}.bin" \
      -w '%{speed_upload}' "$url" >"${tmp}.${i}" 2>/dev/null &
  done
  wait
  for i in 1 2 3 4; do
    s=$(cat "${tmp}.${i}" 2>/dev/null)
    case "$s" in '' | *[!0-9.]*) s=0 ;; esac
    awk -v v="$s" 'BEGIN{exit !(v > 0)}' && got=1
    speed=$(awk -v a="$speed" -v b="$s" 'BEGIN{printf "%.0f", a + b}')
  done
  rm -f "${tmp}".1 "${tmp}".2 "${tmp}".3 "${tmp}".4 "${tmp}.bin"
  awk -v b="$speed" 'BEGIN{printf "%.1f\n", b * 8 / 1000000}'
  [ "$got" = "1" ]
}

probe_speedtest_record() {
  # 国内机器专用：不经过 Ookla，只用国内镜像直连测速并写历史记录。
  local dir="$1" ts f url="" dl="" ul="" judge="" base_dl=0 base_ul=0 res=""
  local rounds=1 ok=0 skipped=0 shost="-" verdict="" cap=0 ifc=""
  ifc=$(printf '%s' "$IFACES" | awk '{print $1}')
  # 探针测的是「服务器下行」，对应入口整形上限，用它判断是否已经触顶
  cap=$(unit_num "${RATE_INGRESS:-$RATE}")
  case "$cap" in '' | *[!0-9]*) cap=0 ;; esac
  say "  国内直连探针测速（多源，${PROBE_SECS:-8} 秒/轮，Ookla 已关闭）..."
  res=$(probe_engine_dl "$cap" 2>/dev/null)
  read -r dl url rounds ok skipped shost verdict <<<"$res"
  case "$dl" in '' | *[!0-9.]*) dl=0 ;; esac
  [ "$url" = "-" ] && url=""
  case "$rounds" in '' | *[!0-9]*) rounds=1 ;; esac
  judge="$verdict"

  if awk -v a="$dl" 'BEGIN{exit !(a <= 0)}'; then
    logline "SPEEDTEST fail engine=probe err=nodata rounds=$rounds"
    bad "国内探针全部拉不到数据（已试 ${rounds} 轮）：检查 PROBE_URLS、出网或 DNS"
    [ "$skipped" -gt 0 ] 2>/dev/null && \
      note "已跳过 ${skipped} 个内网镜像源（${shost}）——云厂商内网镜像测的是内网带宽，不能当公网基线"
    return 1
  fi
  if [ -n "${PROBE_UP_URL:-}" ]; then
    ul=$(http_probe_ul "$PROBE_UP_URL" 2>/dev/null)
    case "$ul" in '' | *[!0-9.]* | 0) ul="" ;; esac
  fi

  # 判定说明：多轮复核后的「稳定低」才记低；已达上限或波动大都不算故障
  read -r base_dl _ <<<"$(probe_baseline "$dir")"
  if [ "$judge" = "over" ]; then
    bad "探针实测 ${dl} Mbps 超过整形上限 ${cap} Mbps 的 115%，整形可能未生效（检查：tc qdisc show dev ${ifc:-网卡}）"
    logline "SPEEDTEST warn shaping-over dl=$dl cap=$cap iface=${ifc:-?}"
  elif [ "$judge" = "cap" ]; then
    note "探针实测 ${dl} Mbps，已达整形上限 ${cap} Mbps 的 ${PROBE_RETRY_PCT}% 以上，说明整形精确生效"
  elif [ "$judge" = "flaky" ]; then
    note "探针 ${rounds} 轮结果波动较大（最好 ${dl} Mbps），多为测速源或链路抖动，本次不记低"
  elif [ "$judge" = "low" ] && \
    awk -v d="$dl" -v b="$base_dl" 'BEGIN{exit !(b > 0 && d < b * 0.3)}'; then
    judge="confirmed-low"
    note "探针 ${rounds} 轮复核稳定在 ${dl} Mbps，低于历史基准 ${base_dl} 的 30%，按线路偏低记录"
  elif [ "$judge" = "low" ] && \
    awk -v d="$dl" -v b="$base_dl" 'BEGIN{exit !(b > 0 && d < b * 0.7)}'; then
    judge="mild"
  fi

  ts=$(date '+%Y%m%d_%H%M%S')
  f="$dir/speedtest_${ts}.txt"
  {
    date '+%Y/%m/%d %H:%M'
    printf '  国内直连探针（多源并发，%s 秒/轮，共 %s 轮，Ookla 已关闭）\n' \
      "${PROBE_SECS:-8}" "$rounds"
    [ -n "$url" ] && printf '     Server: %s\n' "$url"
    printf '   Download:   %s Mbps\n' "$dl"
    [ -n "$ul" ] && printf '     Upload:   %s Mbps\n' "$ul"
    [ -n "$judge" ] && printf '# judge=%s retested=%s probe=%s\n' "$judge" "$((rounds - 1))" "$dl"
    printf '# rounds=%s sources_ok=%s skipped_internal=%s verdict=%s cap=%s\n' \
      "$rounds" "$ok" "$skipped" "${verdict:-na}" "$cap"
  } >"$f"
  find "$dir" -maxdepth 1 -name 'speedtest_*' -type f -mtime +$((DATA_KEEP_DAYS - 1)) \
    -delete 2>/dev/null
  ls -1t "$dir"/speedtest_* 2>/dev/null | tail -n +$((DATA_KEEP_DAYS * 24 + 1)) \
    | while read -r d; do rm -f "$d"; done
  logline "SPEEDTEST ok engine=probe dl=$dl ul=${ul:-na} judge=${judge:-ok} rounds=$rounds verdict=${verdict:-na} file=$f"
  ok "已记录：下行 ${dl} Mbps${ul:+ / 上行 ${ul} Mbps}（国内探针，${rounds} 轮）"
  [ "$skipped" -gt 0 ] 2>/dev/null && \
    dim "  已跳过 ${skipped} 个内网镜像源：${shost}"
  return 0
}

record_speedtest() {
  # 跑一次测速并写入历史目录（供「带宽健康报告」读取）。
  # $1 = auto 时先等链路空闲，避免在晚高峰跟用户抢带宽。
  load_conf
  require_root
  local bin mode="${1:-now}" ifc dir ts f out dl ul waited=0 pct maxwait mb_in mb_out cap_e cap_i d qdisc_now
  local base_dl=0 base_ul=0 judge="" retested=0 tmp_out best_dl best_ul best_out best_score ref_score sid sid_used d u d_score probe="" alt_id="" prc=0 res=""
  ifc=$(printf '%s' "$IFACES" | awk '{print $1}')
  [ -n "$ifc" ] || ifc=$(primary_iface)
  dir="${SPEEDTEST_DIR:-$SPEEDTEST_DIR_DEF}"
  mkdir -p "$dir" 2>/dev/null
  qdisc_now=$(root_qdisc "$ifc")
  if [ -n "$ifc" ] && [ "$qdisc_now" != "cake" ] && [ "$qdisc_now" != "cake_mq" ]; then
    note "警告：$ifc 当前根队列是 ${qdisc_now:-?}，cake 整形未生效，本次测速反映的是未整形带宽"
    logline "SPEEDTEST warn shaping-inactive iface=$ifc qdisc=${qdisc_now:-?}"
  fi

  if [ "$mode" = "auto" ]; then
    pct="${AUTO_TEST_IDLE_PCT:-15}"
    maxwait="${AUTO_TEST_MAXWAIT:-900}"
    case "$maxwait" in '' | *[!0-9]*) maxwait=900 ;; esac
    # 上限 25 分钟：别让等待无限拉长占住定时器（间隔很短时尤其要注意）
    [ "$maxwait" -le 1500 ] 2>/dev/null || maxwait=1500
    case "$pct" in '' | *[!0-9]*) pct=15 ;; esac
    [ "$pct" -le 100 ] 2>/dev/null || pct=100

    # 距上次测速太近就不再测（按配置的间隔判断，短间隔不会被按小时误挡）
    if recent_record "$dir"; then
      logline "SPEEDTEST skip recent interval=${AUTO_TEST_INTERVAL_MIN:-60}min"
      say "  距上次测速不足 $(( ${AUTO_TEST_INTERVAL_MIN:-60} * 7 / 10 )) 分钟，跳过"
      return 0
    fi

    cap_e=$(unit_num "${RATE_EGRESS:-$RATE}")
    cap_i=$(unit_num "${RATE_INGRESS:-$RATE}")
    say "  等链路空闲：出/入都低于上限的 ${pct}% 才开测，最多等 $((maxwait / 60)) 分钟，仍忙就放弃本次"
    waited=$SECONDS
    while :; do
      read -r mb_in mb_out <<<"$(iface_rate_mbps "$ifc")"
      if awk -v a="$mb_out" -v b="$mb_in" -v ce="$cap_e" -v ci="$cap_i" -v p="$pct" \
        'BEGIN{exit !(a < ce * p / 100 && b < ci * p / 100)}'; then
        break
      fi
      if [ $((SECONDS - waited)) -ge "$maxwait" ]; then
        logline "SPEEDTEST skip busy out=${mb_out}M in=${mb_in}M waited=$((SECONDS - waited))s"
        note "等了 $((maxwait / 60)) 分钟链路一直不空闲（最近一次 出 ${mb_out} / 入 ${mb_in} Mbps），本次跳过，不跟用户抢带宽"
        dim "  半小时后会自动再检查一次"
        return 0
      fi
      # 等待过程要看得见，否则 journal 里只有一行开头，不知道卡在哪
      printf '    %s  出 %s / 入 %s Mbps，仍有负载，30 秒后复查（已等 %d 秒 / 上限 %d 秒）\n' \
        "$(date '+%H:%M:%S')" "$mb_out" "$mb_in" "$((SECONDS - waited))" "$maxwait"
      sleep 30
    done
    logline "SPEEDTEST idle out=${mb_out}M in=${mb_in}M"
    say "  链路空闲（出 ${mb_out} / 入 ${mb_in} Mbps），开始测速"
  fi

  if [ "${SPEEDTEST_ENGINE:-ookla}" = "probe" ]; then
    probe_speedtest_record "$dir"
    return $?
  fi

  ensure_speedtest || return 1
  bin=$SPEEDTEST_BIN_PATH

  # Ookla CLI 需要 HOME 才能读到 ~/.config/ookla 里的 license，
  # systemd 服务默认不设 HOME，会直接抛 basic_string::_M_construct 崩溃。
  # 这里显式兜一层，避免换个调用方式（cron / timer）就静默失败。
  local st_opt="" home_dir="${HOME:-/root}"
  if [ "$(basename "$bin")" = "speedtest" ]; then
    st_opt="--accept-license --accept-gdpr"
    [ -n "${AUTO_TEST_SERVER_ID:-}" ] && st_opt="$st_opt --server-id=$AUTO_TEST_SERVER_ID"
  fi

  say "  正在测速，约 15~30 秒，期间会短暂占用带宽..."
  local got=0
  # shellcheck disable=SC2086
  if out=$(HOME="$home_dir" "$bin" $st_opt 2>&1); then
    got=1
  fi
  # 固定测速点被 Ookla 下架/改号时，所有点都会报 NoServersException。
  # 以前只能每小时失败到有人发现，现在当场换点、写回配置并重测。
  if [ "$got" -eq 0 ] && [ "$(basename "$bin")" = "speedtest" ] && [ -n "${AUTO_TEST_SERVER_ID:-}" ] \
    && speedtest_server_invalid "$out"; then
    note "固定测速点 $AUTO_TEST_SERVER_ID 已不可用（Ookla 下架或改号），自动重选"
    logline "SPEEDTEST server-invalid id=$AUTO_TEST_SERVER_ID"
    if pick_speedtest_server 1; then
      st_opt="--accept-license --accept-gdpr --server-id=$AUTO_TEST_SERVER_ID"
      # shellcheck disable=SC2086
      if out=$(HOME="$home_dir" "$bin" $st_opt 2>&1); then
        got=1
        say "  已换到测速点 $AUTO_TEST_SERVER_ID 重测"
      fi
    else
      bad "重选测速点失败（Ookla 服务器列表也拿不到，可能是本机出网异常）"
    fi
  fi
  if [ "$got" -eq 0 ]; then
    note "第一次失败，5 秒后重试一次"
    sleep 5
    # shellcheck disable=SC2086
    if ! out=$(HOME="$home_dir" "$bin" $st_opt 2>&1); then
      if speedtest_server_invalid "$out"; then
        logline "SPEEDTEST fail err=noservers"
      else
        logline "SPEEDTEST fail err=network"
      fi
      bad "测速失败"
      printf '%s\n' "$out" | head -4 | sed 's/^/    /'
      case "$out" in
        *basic_string* | *logic_error*)
          dim "  这个报错通常是缺少 HOME：  sudo cake speedtest 手动跑一次可验证"
          ;;
      esac
      return 1
    fi
  fi

  dl=$(printf '%s' "$out" | grep -m1 'Download:' | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
  ul=$(printf '%s' "$out" | grep -m1 'Upload:' | grep -oE '[0-9]+(\.[0-9]+)?' | head -1)
  if [ -z "$dl" ]; then
    logline "SPEEDTEST fail no-result"
    bad "测速没有返回结果"
    printf '%s\n' "$out" | head -4 | sed 's/^/    /'
    return 1
  fi

  # 防误判：单个测速点自身路由拥塞时，会把「测速点问题」记成「线路偏低」。
  # 结果低于历史基准 30% 就换 2 个备用测速点复核，取最好的一次写记录。
  # 实测新加坡4 出现 1.3 Mbps，而同机四流实测 149 Mbps 的误报就是这样来的。
  # 注意：复核前不落盘。否则复核要 30 秒，会先留下一条偏低记录，
  # 之后又写一条正常记录，历史里两条并存，偏低那条会污染健康报告。
  read -r base_dl base_ul <<<"$(speedtest_baseline "$dir")"
  best_dl="$dl"; best_ul="${ul:-0}"; best_out="$out"
  best_score=$(awk -v a="$best_dl" -v b="$best_ul" 'BEGIN{printf "%.2f", (b+0>0 && b<a)?b:a}')
  sid_used="${AUTO_TEST_SERVER_ID:-}"
  if [ "$(basename "$bin")" = "speedtest" ] && awk -v d="$dl" -v u="${ul:-0}" -v bd="$base_dl" -v bu="$base_ul" \
    'BEGIN{exit !((bd+0>0 && d+0 < bd*0.3) || (bu+0>0 && u+0 < bu*0.3))}'; then
    say "  首次结果偏低（历史基准 下行 ${base_dl} / 上行 ${base_ul} Mbps），换测速点复核..."
    tmp_out="$dir/.retest.$$"
    sid=$("$bin" -L 2>/dev/null | awk '$1 ~ /^[0-9]+$/ {print $1}' | head -n 8)
    for sid in $sid; do
      [ "$sid" = "$sid_used" ] && continue
      [ "$retested" -ge 2 ] && break
      # 别用 read 直接判成功：here-string 永远带换行，命令没输出时 read 也返回 0，
      # 会打印出「复核 xxx：下行  / 上行  Mbps」这种空值，还白占一次复核名额。
      res=$(speedtest_try "$bin" "$sid" "$home_dir" "$tmp_out")
      [ -n "$res" ] || continue
      read -r d u <<<"$res"
      [ -n "$d" ] || continue
      retested=$((retested + 1))
      dim "  复核 $sid：下行 $d / 上行 $u Mbps"
      d_score=$(awk -v a="$d" -v b="$u" 'BEGIN{printf "%.2f", (b+0>0 && b<a)?b:a}')
      if awk -v s="$d_score" -v m="$best_score" 'BEGIN{exit !(s > m)}'; then
        best_dl="$d"; best_ul="$u"; best_score="$d_score"; best_out=$(cat "$tmp_out"); alt_id="$sid"
      fi
    done
    rm -f "$tmp_out"
    # 复核后仍低才算「多点都低」，否则按测速点问题处理，取复核到的正常值写记录
    ref_score=$(awk -v a="$base_dl" -v b="$base_ul" 'BEGIN{
      if (a+0>0 && b+0>0) printf "%.2f", (a<b)?a:b; else printf "%.2f", (a+0>0)?a:b
    }')
    if awk -v s="$best_score" -v r="$ref_score" 'BEGIN{exit !(r>0 && s >= r*0.7)}'; then
      judge="recovered"
      dl="$best_dl"; ul="$best_ul"; out="$best_out"
      ok "复核恢复正常：下行 ${dl} / 上行 ${ul} Mbps（测速点问题，非线路限速）"
      # 固定点还活着但自己在劣化（实测 OneProvider 49517 后期就是这种状态：
      # 能连上，但只有换点才达标）。连续 2 次靠复核才达标就把它换掉，
      # 否则每次测速都要多跑两个点、多耗一倍流量。
      prev=$(cat "$CONF_DIR/speedtest-badserver" 2>/dev/null)
      case "$prev" in '' | *[!0-9]*) prev=0 ;; esac
      prev=$((prev + 1))
      printf '%s\n' "$prev" >"$CONF_DIR/speedtest-badserver" 2>/dev/null
      if [ "$prev" -ge 2 ] && [ -n "$alt_id" ] && [ -n "${AUTO_TEST_SERVER_ID:-}" ]; then
        AUTO_TEST_SERVER_ID="$alt_id"
        save_conf
        printf '0\n' >"$CONF_DIR/speedtest-badserver" 2>/dev/null
        note "固定测速点连续 ${prev} 次偏低，已改用 $alt_id"
        logline "SPEEDTEST repin id=$alt_id"
      fi
    elif awk -v s="$best_score" -v r="$ref_score" 'BEGIN{exit !(r>0 && s >= r*0.3)}'; then
      judge="mild"
      dl="$best_dl"; ul="$best_ul"; out="$best_out"
    else
      dl="$best_dl"; ul="$best_ul"; out="$best_out"
      note "复核仍偏低：${retested} 个测速点都不理想（最低 ${best_score} Mbps）"
      # Ookla 多点同时低，也可能是测速服务自身异常（实测遇到过 3 Mbps 而实际 180 Mbps）。
      # 用直连下载做第三方验证：能跑到基准的 25% 以上就按「测速服务异常」记，不计入限速告警。
      say "  改用直连下载再确认一次（约 8 秒）..."
      probe=$(http_probe_dl 2>/dev/null); prc=$?
      if [ "$prc" -ne 0 ]; then
        # 探针拉不到字节（国内机器访问境外测试文件常被墙）——这是「没法复核」，
        # 不能当成「直连也低」，否则健康报告天天误报。
        judge="low-unverified"
        note "直连复核探针不可达，本次只记「未复核」，不计入限速判断"
        dim "  可在配置里把 PROBE_URL 指向本地/国内可达的大文件"
      else
        case "$probe" in
          '' | 0 | 0.0)
            judge="low-unverified"
            note "直连复核没有测到有效速度，本次记为「未复核」，不计入限速判断"
            ;;
          *)
            if awk -v p="$probe" -v b="$base_dl" 'BEGIN{exit !(p+0 > 0 && b+0 > 0 && p+0 >= b*0.25)}'; then
              judge="low-ookla"
              ok "直连下载实测 ${probe} Mbps（约为基准的 $(awk -v p="$probe" -v b="$base_dl" 'BEGIN{printf "%.0f", p*100/b}')%），判断为测速服务异常，非线路限速"
            else
              judge="confirmed-low"
              note "直连下载只有 ${probe} Mbps，与测速结果一致，按线路偏低记录"
            fi
            ;;
        esac
      fi
    fi
  else
    # 本次完全正常：清掉「固定点劣化」的累计次数
    printf '0\n' >"$CONF_DIR/speedtest-badserver" 2>/dev/null
  fi

  ts=$(date '+%Y%m%d_%H%M%S')
  f="$dir/speedtest_${ts}.txt"
  {
    date '+%Y/%m/%d %H:%M'
    printf '%s\n' "$out"
    [ -n "$judge" ] && printf '# judge=%s retested=%d%s\n' "$judge" "$retested" "${probe:+ probe=$probe}"
  } >"$f"
  # 历史测速只保留最近 DATA_KEEP_DAYS 天，同时兜一层条数上限
  # （每小时一档 7 天约 168 条，用不着 720 条那种老上限）。
  find "$dir" -maxdepth 1 -name 'speedtest_*' -type f -mtime +$((DATA_KEEP_DAYS - 1)) \
    -delete 2>/dev/null
  ls -1t "$dir"/speedtest_* 2>/dev/null | tail -n +$((DATA_KEEP_DAYS * 24 + 1)) \
    | while read -r d; do rm -f "$d"; done

  logline "SPEEDTEST ok dl=${dl:-?} ul=${ul:-?} judge=${judge:-ok} retested=$retested file=$f"
  if [ "$judge" = "recovered" ]; then
    ok "已记录：下行 ${dl} / 上行 ${ul} Mbps（已换点复核，原测速点偏低）"
  else
    ok "已记录：下行 ${dl} / 上行 ${ul} Mbps"
  fi
  dim "  文件：$f"
}

speedtest_timer_body() {
  # 输出 [Timer] 段。$1=间隔分钟（默认 60）
  # 能被 60 整除且 <60 → 按整点对齐（5/10/15/20/30 分）；=60 → 每小时整点；
  # 其它值 → 用相对间隔（OnUnitActiveSec），因为 OnCalendar 表达不了非整除分钟
  local n="${1:-60}"
  printf '# INTERVAL=%smin\n' "$n"
  if [ "$n" -eq 60 ]; then
    printf 'OnCalendar=*-*-* *:00:00\n'
  elif [ "$n" -lt 60 ] && [ $((60 % n)) -eq 0 ]; then
    printf 'OnCalendar=*-*-* *:0/%s:00\n' "$n"
  else
    printf 'OnBootSec=3min\n'
    printf 'OnUnitActiveSec=%smin\n' "$n"
  fi
  printf 'AccuracySec=10s\n'
  printf 'Persistent=false\n'
  printf 'Unit=cake-fairshare-speedtest.service\n'
}

install_speedtest_timer() {
  # $1=0 只写 unit、不启用（升级同步时用：用户没开过的功能不能替用户打开）
  local do_enable="${1:-1}" n
  # 不调 load_conf：那会把调用方的 RATE/IFACES 等重置掉，只读一个键就够了
  n="${AUTO_TEST_INTERVAL_MIN:-}"
  if [ -z "$n" ] && [ -r "$CONF" ]; then
    n=$(sed -n 's/^AUTO_TEST_INTERVAL_MIN="\{0,1\}\([0-9][0-9]*\).*/\1/p' "$CONF" 2>/dev/null | head -n1)
  fi
  [ -n "$n" ] || n=60
  cat >"$SPEEDTEST_UNIT" <<'EOF'
[Unit]
Description=CAKE speedtest (waits for an idle link before running)
After=cake-fairshare.service
Wants=network-online.target

[Service]
Type=oneshot
# Ookla speedtest 需要 HOME 才能读 ~/.config/ookla，缺了会崩（实测过）
Environment=HOME=%h
ExecStart=/usr/local/sbin/cake-fairshare speedtest --auto
TimeoutStartSec=1800
# 测速是后台任务，优先级压低，别跟转发抢 CPU
Nice=10
EOF
  {
    cat <<'EOF'
[Unit]
Description=CAKE auto speedtest (runs only when the link is idle)

[Timer]
EOF
    speedtest_timer_body "$n"
    cat <<'EOF'

[Install]
WantedBy=timers.target
EOF
  } >"${SPEEDTEST_UNIT%.service}.timer"
  systemctl daemon-reload
  if [ "$do_enable" != "0" ]; then
    systemctl enable cake-fairshare-speedtest.timer >/dev/null 2>&1
    # 间隔改了必须 restart，否则 systemd 还按旧排程走
    systemctl restart cake-fairshare-speedtest.timer >/dev/null 2>&1
  fi
}

# ---------------------------------------------------------------- 在线升级 ----

# 升级源。fork 了仓库就改这两个变量（或 export 覆盖）。
UPGRADE_REPO="${UPGRADE_REPO:-hankepeng/cake-fairshare}"
UPGRADE_BASE="${UPGRADE_BASE:-https://raw.githubusercontent.com/hankepeng/cake-fairshare/main}"

# 国内镜像候选。raw.githubusercontent.com 在国内基本不通，按顺序回退。
# 自建镜像可用 CAKE_DL_BASE 覆盖（优先级最高）。
upgrade_bases() {
  if [ -n "${CAKE_DL_BASE:-}" ]; then
    printf '%s\n' "${CAKE_DL_BASE%/}"
  fi
  printf '%s\n' \
    "$UPGRADE_BASE" \
    "https://gh-proxy.com/${UPGRADE_BASE}" \
    "https://ghfast.top/${UPGRADE_BASE}" \
    "https://cdn.jsdelivr.net/gh/${UPGRADE_REPO}@main" \
    "https://ghproxy.net/${UPGRADE_BASE}" \
    "https://raw.gitmirror.com/${UPGRADE_REPO}/main"
}

script_version_of() {
  grep -m1 '^VERSION=' "$1" 2>/dev/null \
    | sed -E 's/^VERSION="?([^"]*)"?.*/\1/' | tr -d '\r'
}

ver_newer() {
  # $1 是否严格新于 $2（用 sort -V 比较，支持 3.10.0 > 3.9.2）
  local a="$1" b="$2"
  [ -n "$a" ] || return 1
  [ "$a" = "$b" ] && return 1
  [ "$(printf '%s\n%s\n' "$b" "$a" | sort -V | tail -n1)" = "$a" ]
}

fetch_latest() {
  # 下载最新脚本到 $1。0=成功 1=网络失败 2=没有下载工具
  # 失败时写入 LAST_SRC 供上层提示是哪个源成功/全部失败
  local dest="$1" base url
  LAST_SRC=""
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    return 2
  fi

  # 1) 优先走 GitHub API：raw 的 CDN 有缓存，刚发版时可能还拿到上一版（踩过一次）
  #    国内 API 也常不通，所以只试 1 次、超时压短，失败立刻转镜像
  if command -v curl >/dev/null 2>&1 && [ -z "${CAKE_NO_API:-}" ]; then
    rm -f "$dest"
    if curl -fsSL --connect-timeout 6 --max-time 20 \
      -H "Accept: application/vnd.github.raw" \
      "https://api.github.com/repos/${UPGRADE_REPO}/contents/cake-fairshare.sh?ref=main" \
      -o "$dest" 2>/dev/null && [ -s "$dest" ] && grep -q '^VERSION=' "$dest"; then
      LAST_SRC="api.github.com"
      return 0
    fi
  fi

  # 2) 依次尝试 raw 与各国内镜像，第一个成功即用
  while IFS= read -r base; do
    [ -n "$base" ] || continue
    url="${base%/}/cake-fairshare.sh"
    rm -f "$dest"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL --connect-timeout 6 --max-time 30 -o "$dest" "$url" 2>/dev/null || true
    else
      wget -q -O "$dest" --timeout=30 "$url" 2>/dev/null || true
    fi
    if [ -s "$dest" ] && grep -q '^VERSION=' "$dest"; then
      LAST_SRC="$base"
      return 0
    fi
  done <<EOF
$(upgrade_bases)
EOF
  return 1
}

# ---- 菜单启动时的版本检查：有新版就在菜单里提示 ----
UPDATE_CACHE="${CONF_DIR}/update_check"
UPDATE_TTL=21600      # 查到版本后 6 小时内不重复联网
UPDATE_FAIL_TTL=1800  # 查不到（断网/镜像全挂）30 分钟内不重试

latest_version_online() {
  # 只取 VERSION 行；单个源限时 4 秒、最多试 3 个源，避免菜单启动卡顿
  local out base n=0
  if command -v curl >/dev/null 2>&1; then
    if [ -z "${CAKE_NO_API:-}" ]; then
      out=$(curl -fsSL --connect-timeout 2 --max-time 4 \
        -H "Accept: application/vnd.github.raw" \
        "https://api.github.com/repos/${UPGRADE_REPO}/contents/cake-fairshare.sh?ref=main" 2>/dev/null \
        | sed -n 's/^VERSION="\{0,1\}\([0-9][0-9.]*\).*/\1/p' | head -n1)
      [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
    fi
    while IFS= read -r base; do
      [ -n "$base" ] || continue
      out=$(curl -fsSL --connect-timeout 2 --max-time 4 -r 0-8191 \
        "${base%/}/cake-fairshare.sh" 2>/dev/null \
        | sed -n 's/^VERSION="\{0,1\}\([0-9][0-9.]*\).*/\1/p' | head -n1)
      [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
      n=$((n + 1))
      [ "$n" -ge 3 ] && break
    done <<EOF
$(upgrade_bases)
EOF
  elif command -v wget >/dev/null 2>&1; then
    out=$(wget -q -O - --timeout=4 "${UPGRADE_BASE}/cake-fairshare.sh" 2>/dev/null \
      | sed -n 's/^VERSION="\{0,1\}\([0-9][0-9.]*\).*/\1/p' | head -n1)
    [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
  fi
  return 1
}

check_update_notice() {
  # 进入菜单时调用一次，结果写入缓存并设置 UPDATE_AVAILABLE
  UPDATE_AVAILABLE=""
  [ -n "${CAKE_SKIP_UPDATE_CHECK:-}" ] && return 0
  local ts ver now latest
  now=$(date +%s)
  if [ -r "$UPDATE_CACHE" ]; then
    read -r ts ver <"$UPDATE_CACHE" 2>/dev/null || true
    case "${ts:-}" in '' | *[!0-9]*) ts=0 ;; esac
    if [ -n "${ver:-}" ] && [ "$ver" != "-" ] && [ $((now - ts)) -lt "$UPDATE_TTL" ]; then
      ver_newer "$ver" "$VERSION" && UPDATE_AVAILABLE="$ver"
      return 0
    fi
    if [ "${ver:-}" = "-" ] && [ $((now - ts)) -lt "$UPDATE_FAIL_TTL" ]; then
      return 0
    fi
  fi
  latest=$(latest_version_online 2>/dev/null) || latest=""
  mkdir -p "$CONF_DIR" 2>/dev/null
  if [ -n "$latest" ]; then
    printf '%s %s\n' "$now" "$latest" >"${UPDATE_CACHE}.tmp" 2>/dev/null \
      && mv "${UPDATE_CACHE}.tmp" "$UPDATE_CACHE" 2>/dev/null
    ver_newer "$latest" "$VERSION" && UPDATE_AVAILABLE="$latest"
  else
    printf '%s -\n' "$now" >"${UPDATE_CACHE}.tmp" 2>/dev/null \
      && mv "${UPDATE_CACHE}.tmp" "$UPDATE_CACHE" 2>/dev/null
  fi
}

sync_units() {
  # 把已安装的 systemd unit 同步到当前脚本的模板。
  # 只补"缺关键行"的那些，不无脑重写——重写会重启服务，白抖一下。
  local changed=""
  if [ -f "$UNIT" ] && ! grep -qs 'ExecStop=/usr/local/sbin/cake-fairshare stop' "$UNIT"; then
    if install_service >/dev/null 2>&1; then changed="${changed} 开机自启"; fi
  fi
  # 注意 grep 的是 .timer 文件：OnUnitActiveSec / OnCalendar 写在 timer 里，
  # 拿 .service 去 grep 永远查不到，会每次升级都白重写一遍。
  if [ -f "${LOG_UNIT%.service}.timer" ] && ! grep -qsF 'OnCalendar=*-*-* *:*:00' "${LOG_UNIT%.service}.timer"; then
    if install_log_timer >/dev/null 2>&1; then changed="${changed} 每分钟采样"; fi
  fi
  if [ -f "${REPORT_UNIT%.service}.timer" ] && ! grep -qs '23:00:00' "${REPORT_UNIT%.service}.timer"; then
    if install_daily_timer >/dev/null 2>&1; then changed="${changed} 每日日报"; fi
  fi
  if [ -f "${SPEEDTEST_UNIT%.service}.timer" ]; then
    # 只在"测速定时器本来就在运行"时同步模板；用 0 参数不启用，
    # 避免升级把用户没开的自动测速擅自打开（3.6.10 起默认就是关的）。
    if ! grep -qs 'Environment=HOME=' "$SPEEDTEST_UNIT" \
      || ! grep -qs '^# INTERVAL=' "${SPEEDTEST_UNIT%.service}.timer"; then
      if install_speedtest_timer 0 >/dev/null 2>&1; then changed="${changed} 自动测速模板"; fi
    fi
  fi
  if [ -n "$changed" ]; then
    ok "已同步 unit 模板：${changed}"
  else
    dim "  unit 模板与当前版本一致，未重启任何服务"
  fi
}

do_uninstall() {
  local yes=0 keep=0 a ifc ans sd disabled_prev=""
  for a in "$@"; do
    case "$a" in
      --yes | -y) yes=1 ;;
      --keep-data) keep=1 ;;
      *) die "uninstall：未知参数 $a（可用 --yes / --keep-data）" ;;
    esac
  done
  require_root
  load_conf

  say ""
  say "${B}卸载 cake-fairshare${R}"
  hr
  say "将执行："
  say "  · 停止整形，恢复启用前的 qdisc，并删除我们创建的 ifb"
  say "  · 停用并删除 systemd 单元（主服务 / 采样 / 日报 / 测速）"
  say "  · 删除命令 /usr/local/sbin/cake-fairshare 与短命令 cake（含升级备份）"
  say "  · 删除配置与状态目录 /etc/cake-fairshare、/var/lib/cake-fairshare"
  if [ "$keep" = 1 ]; then
    say "  · 保留日志与测速历史（--keep-data）"
  else
    say "  · 删除日志、采样、日报与默认测速历史"
  fi
  say ""
  say "不会改动：网卡 IP、路由、DNS、BBR/sysctl、防火墙、已安装的 speedtest 命令"
  hr

  if [ "$yes" != 1 ]; then
    printf '确认卸载？输入 yes 继续：'
    read -r ans || ans=""
    [ "$ans" = "yes" ] || { say "已取消"; return 0; }
  fi

  # 记住曾停用的第三方限速服务，卸载后给出恢复提示
  [ -r "${CONF_DIR}/disabled-units" ] && disabled_prev=$(sort -u "${CONF_DIR}/disabled-units" | tr '\n' ' ')

  # 1) 先停定时器与服务：停掉主服务会触发 ExecStop，把 qdisc 恢复原样
  local units="cake-fairshare.service cake-fairshare-log.service cake-fairshare-log.timer \
cake-fairshare-report.service cake-fairshare-report.timer \
cake-fairshare-speedtest.service cake-fairshare-speedtest.timer \
cake-fairshare-flow.service cake-fairshare-flow.timer"
  systemctl stop $units >/dev/null 2>&1
  systemctl disable $units >/dev/null 2>&1
  rm -f "$UNIT" "$LOG_UNIT" "${LOG_UNIT%.service}.timer" \
        "$REPORT_UNIT" "${REPORT_UNIT%.service}.timer" \
        "$SPEEDTEST_UNIT" "${SPEEDTEST_UNIT%.service}.timer" \
        "$FLOW_UNIT" "${FLOW_UNIT%.service}.timer"
  systemctl daemon-reload >/dev/null 2>&1
  systemctl reset-failed $units >/dev/null 2>&1
  ok "已停用并移除 systemd 单元"

  # 2) 撤销整形（正常路径）；配置或状态丢失时再按实际队列兜底清理
  guard_clear >/dev/null 2>&1 || true
  do_stop >/dev/null 2>&1 || true
  for ifc in ${IFACES:-$(primary_iface)}; do
    case "$(root_qdisc "$ifc")" in
      cake | cake_mq)
        tc qdisc del dev "$ifc" ingress >/dev/null 2>&1
        tc qdisc del dev "$ifc" root >/dev/null 2>&1
        ok "已清除 $ifc 上残留的 cake"
        ;;
    esac
  done
  for ifc in $(ip -o link show 2>/dev/null | awk -F': ' '$2 ~ /^ifb[0-9]+$/ {print $2}'); do
    case "$(root_qdisc "$ifc")" in
      cake | cake_mq) ip link del "$ifc" >/dev/null 2>&1 && ok "已删除队列设备 $ifc" ;;
    esac
  done

  # 3) 删除命令本体（当前进程已读入内存，删文件不影响本次运行）
  rm -f "$SELF_INSTALL" "$ALIAS_LINK" >/dev/null 2>&1
  rm -f "${SELF_INSTALL}".bak.* >/dev/null 2>&1
  ok "已删除命令 $SELF_INSTALL 与短命令 $ALIAS_LINK"

  # 4) 删除配置与状态
  rm -rf "$CONF_DIR" /var/lib/cake-fairshare
  ok "已删除配置与状态目录"

  # 5) 数据：默认删除；--keep-data 时保留
  if [ "$keep" != 1 ]; then
    rm -f "$LOG_FILE" "$SAMPLE_LOG" "$DAILY_LOG" >/dev/null 2>&1
    sd="${SPEEDTEST_DIR:-$SPEEDTEST_DIR_DEF}"
    if [ "$sd" = "$SPEEDTEST_DIR_DEF" ]; then
      rm -rf "$sd"
    else
      dim "  测速历史目录为自定义路径，未删除：$sd"
    fi
    ok "已删除日志、采样与测速历史"
  else
    dim "  已保留：$LOG_FILE / $SAMPLE_LOG / $DAILY_LOG / ${SPEEDTEST_DIR:-$SPEEDTEST_DIR_DEF}"
  fi

  # 6) 结果核对
  hr
  local left=0
  [ -e "$SELF_INSTALL" ] && left=1
  [ -e "$ALIAS_LINK" ] && left=1
  [ -e "$CONF_DIR" ] && left=1
  systemctl list-unit-files 'cake-fairshare*' --no-legend 2>/dev/null | grep -q . && left=1
  for ifc in ${IFACES:-$(primary_iface)}; do
    case "$(root_qdisc "$ifc")" in cake | cake_mq) left=1 ;; esac
  done
  if [ "$left" -eq 0 ]; then
    ok "卸载完成，未发现残留"
  else
    note "仍有残留，请按上面的提示手动检查"
  fi
  if [ -n "$disabled_prev" ]; then
    dim "  安装期间停用过的其它限速服务：$disabled_prev"
    dim "  需要恢复请执行：systemctl enable --now <服务名>"
  fi
  dim "  网卡、路由、DNS、BBR、防火墙均未改动"
}

do_upgrade() {
  local mode="ask" tmp new bak ans rc f
  case "${1:-}" in
    --check | check) mode="check" ;;
    --yes | -y) mode="yes" ;;
  esac
  require_root
  tmp=$(mktemp) || { bad "创建临时文件失败"; return 1; }

  say ""
  say "${B}在线升级${R}"
  hr
  printf '  当前版本  %s\n' "$VERSION"
  printf '  升级源    %s\n' "$UPGRADE_REPO"
  printf '  正在检查  '
  fetch_latest "$tmp"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '\n'
    rm -f "$tmp"
    if [ "$rc" = "2" ]; then
      bad "系统里既没有 curl 也没有 wget，无法在线升级"
      dim "  装一个即可： apt install -y curl"
    else
      bad "所有升级源都不通（GitHub 直连 + 6 个国内镜像全部失败）"
      dim "  可能原因：本机完全无法出网 / 镜像临时故障 / 需要代理"
      dim "  手动升级（直接走国内镜像）："
      dim "    bash <(curl -fsSL https://gh-proxy.com/${UPGRADE_BASE}/install.sh)"
      dim "  或用自建镜像："
      dim "    CAKE_DL_BASE=https://你的镜像/cake bash <(curl -fsSL ...)/install.sh"
    fi
    logline "UPGRADE fail fetch rc=$rc"
    return 1
  fi
  new=$(script_version_of "$tmp")
  if [ -z "$new" ]; then
    rm -f "$tmp"
    bad "下载内容里读不到版本号，已放弃（可能是网络截断）"
    logline "UPGRADE fail no-version"
    return 1
  fi
  # 让用户知道这次是从哪个源拿到的（国内镜像命中时很有用）
  [ -n "${LAST_SRC:-}" ] && dim "  来源      ${LAST_SRC}"
  printf '%s\n' "$new"

  if ! ver_newer "$new" "$VERSION"; then
    rm -f "$tmp"
    ok "已是最新版本（$VERSION）"
    return 0
  fi

  # 先做语法检查，别把半截文件装上把工具搞坏
  if ! bash -n "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    bad "新版本语法检查不通过，已放弃（现有版本未受影响）"
    logline "UPGRADE fail syntax new=$new"
    return 1
  fi

  hr
  printf '  %b可升级：%s → %s%b\n' "$G" "$VERSION" "$new" "$R"
  if [ "$mode" = "check" ]; then
    rm -f "$tmp"
    dim "  只检查，未做任何改动。要升级： cake upgrade"
    return 0
  fi
  if [ "$mode" != "yes" ]; then
    if [ ! -t 0 ]; then
      rm -f "$tmp"
      note "非交互环境，请显式确认： cake upgrade --yes"
      return 1
    fi
    read -rp "  现在升级？[Y/n]: " ans
    case "${ans:-Y}" in
      n | N) rm -f "$tmp"; note "已取消"; return 0 ;;
    esac
  fi

  bak="${SELF_INSTALL}.bak.${VERSION}"
  if cp -a "$SELF_INSTALL" "$bak" 2>/dev/null; then
    dim "  旧版已备份：$bak"
  else
    note "备份失败，继续升级（原文件仍在磁盘上）"
  fi

  # 不能直接 install 覆盖正在运行的脚本：同名写入会截断当前进程正在读的文件，
  # 部分环境还会报 Text file busy。先装到同目录临时名，再原子 mv 替换。
  local newbin="${SELF_INSTALL}.new.$$"
  if ! install -m 0755 "$tmp" "$newbin" 2>/dev/null; then
    rm -f "$tmp" "$newbin"
    bad "写入失败（检查 /usr/local/sbin 的权限与磁盘空间），旧版本未受影响"
    logline "UPGRADE fail stage"
    return 1
  fi
  rm -f "$tmp"
  if ! mv -f "$newbin" "$SELF_INSTALL" 2>/dev/null; then
    rm -f "$newbin"
    bad "替换失败，旧版本未受影响"
    logline "UPGRADE fail mv"
    return 1
  fi

  # 落地后再确认一次版本号，防止写了一半
  if [ "$(script_version_of "$SELF_INSTALL")" != "$new" ]; then
    bad "写入后版本号对不上，正在回滚"
    [ -f "$bak" ] && cp -a "$bak" "$SELF_INSTALL" 2>/dev/null
    logline "UPGRADE fail verify"
    return 1
  fi
  ok "已升级：$VERSION → $new"
  logline "UPGRADE ok $VERSION -> $new"

  # 旧备份只留 3 个
  ls -1t "${SELF_INSTALL}".bak.* 2>/dev/null | tail -n +4 | while read -r f; do rm -f "$f"; done

  say ""
  # 后面全部用新二进制执行，确保跑的是新代码
  "$SELF_INSTALL" sync-units 2>/dev/null || true
  if [ -r "$CONF" ]; then
    if "$SELF_INSTALL" apply >/dev/null 2>&1; then
      ok "已按现有配置重新应用（带宽未变）"
    else
      note "重新应用失败，用第 3 项看一下状态"
    fi
  fi
  say ""
  if [ "${MENU_MODE:-0}" -eq 1 ]; then
    dim "  正在重新载入 v${new} 菜单..."
    exec "$SELF_INSTALL"
  fi
  dim "  新版本已生效，下次运行 cake 就是 $new"
  [ -f "$bak" ] && dim "  要回退： install -m 0755 $bak $SELF_INSTALL"
  return 0
}

install_log_timer() {
  cat >"$LOG_UNIT" <<'EOF'
[Unit]
Description=CAKE fair-share bandwidth sampling
After=cake-fairshare.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/cake-fairshare log
EOF
  cat >"${LOG_UNIT%.service}.timer" <<'EOF'
[Unit]
Description=Sample CAKE bandwidth every minute

[Timer]
# 按墙钟整分钟触发：OnUnitActiveSec 会累积 service 运行时间与 5s 精度误差，
# 实测每条约 63 秒，导致按 60 秒积分的流量估算系统性偏低约 5%。
OnCalendar=*-*-* *:*:00
AccuracySec=1s
Unit=cake-fairshare-log.service

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now cake-fairshare-log.timer >/dev/null 2>&1
  # 已运行的 timer 需要重启才会按新的 OnCalendar 重新排程
  systemctl try-restart cake-fairshare-log.timer >/dev/null 2>&1
}

# ------------------------------------------------- 推特网络访问优化 ----
# 检测 video.twimg.com（Twitter 视频 Fastly CDN）各候选边缘 IP 的 HTTPS 首字节，
# 取最快者为“主”、次快者为“备”，写入 /etc/hosts 固定；便于在任意节点复用。

TW_HOSTS_FILE="/etc/hosts"
TW_BLOCK_BEGIN="# BEGIN cake-fairshare twitter-opt"
TW_BLOCK_END="# END cake-fairshare twitter-opt"
TW_CONF="${CONF_DIR}/twitter-opt.conf"
TW_HOST_DEFAULT="video.twimg.com"
TW_CANDIDATES_DEF="140.248.164.158 140.248.164.159 199.232.160.158 199.232.160.159"

tw_load_cfg() {
  TW_HOST="$TW_HOST_DEFAULT"
  TW_CANDIDATES="$TW_CANDIDATES_DEF"
  if [ -r "$TW_CONF" ]; then
    # shellcheck disable=SC1090
    . "$TW_CONF" 2>/dev/null || true
  fi
  [ -n "${TW_HOST:-}" ] || TW_HOST="$TW_HOST_DEFAULT"
  [ -n "${TW_CANDIDATES:-}" ] || TW_CANDIDATES="$TW_CANDIDATES_DEF"
}

tw_save_cfg() {
  mkdir -p "$CONF_DIR"
  {
    printf '# 推特网络访问优化（cake-fairshare）\n'
    printf 'TW_HOST=%s\n' "$TW_HOST"
    printf 'TW_CANDIDATES="%s"\n' "$TW_CANDIDATES"
  } >"$TW_CONF"
}

# 探测单个候选 IP，返回最小 TLS 握手毫秒数；全部失败返回 X
# 说明：video.twimg.com 的真实视频分片走边缘缓存（本地边缘 RTT 0.5ms 级、首字节 ~45ms）；
# 根路径 "/" 的 400 会回源、不能代表视频速度，因此这里用连接/TLS 握手耗时选边缘。
# 注意：这里加 -k 跳过 CA 证书链校验——部分低配机上 deb 包整包 148 张根证书校验
# 会额外消耗 ~130ms 且计入 time_appconnect，导致检测值虚高；-k 后才是真实网络握手耗时。
# 本探测只发一个空 GET 测延迟，不传输业务数据，跳过校验不影响安全。
tw_probe_ip() {
  local ip="$1" i out tls code ms best=999999
  for i in 1 2; do
    out=$(curl -sk -o /dev/null -m 6 --resolve "${TW_HOST}:443:${ip}" \
      -w '%{time_appconnect} %{http_code}' "https://${TW_HOST}/" 2>/dev/null) || out=""
    tls=${out%% *}
    code=${out##* }
    case "${code:-000}" in 000 | '') continue ;; esac
    case "$tls" in '' | *[!0-9.]*) continue ;; esac
    ms=$(awk -v t="$tls" 'BEGIN{printf "%d", t*1000}')
    [ "$ms" -lt "$best" ] && best="$ms"
  done
  if [ "$best" -ge 999999 ]; then printf 'X'; else printf '%d' "$best"; fi
}

tw_hosts_show() {
  awk -v b="$TW_BLOCK_BEGIN" -v e="$TW_BLOCK_END" \
    '$0==b{f=1} f{print} $0==e{f=0}' "$TW_HOSTS_FILE" 2>/dev/null
}

tw_apply_hosts() {
  local pri="$1" bak="$2" ts tmp
  ts=$(date +%Y%m%d%H%M%S)
  cp -a "$TW_HOSTS_FILE" "/root/hosts-backup-twitter-${ts}" 2>/dev/null || true
  tmp=$(mktemp)
  awk -v b="$TW_BLOCK_BEGIN" -v e="$TW_BLOCK_END" '
    $0==b{skip=1; next}
    skip && $0==e{skip=0; next}
    !skip{print}' "$TW_HOSTS_FILE" >"$tmp"
  {
    cat "$tmp"
    printf '%s\n' "$TW_BLOCK_BEGIN"
    printf '# %s 主备边缘 IP（cake-fairshare twitter-opt 自动维护）\n' "$TW_HOST"
    [ -n "$pri" ] && printf '%s %s\n' "$pri" "$TW_HOST"
    [ -n "$bak" ] && [ "$bak" != "$pri" ] && printf '%s %s\n' "$bak" "$TW_HOST"
    printf '%s\n' "$TW_BLOCK_END"
  } >"${tmp}.new"
  if [ -s "${tmp}.new" ]; then
    cat "${tmp}.new" >"$TW_HOSTS_FILE"
    rm -f "$tmp" "${tmp}.new"
    return 0
  fi
  rm -f "$tmp" "${tmp}.new"
  return 1
}

tw_hosts_clear() {
  local tmp
  tmp=$(mktemp)
  awk -v b="$TW_BLOCK_BEGIN" -v e="$TW_BLOCK_END" '
    $0==b{skip=1; next}
    skip && $0==e{skip=0; next}
    !skip{print}' "$TW_HOSTS_FILE" >"$tmp"
  cat "$tmp" >"$TW_HOSTS_FILE"
  rm -f "$tmp"
}

tw_optimize() {
  load_conf
  tw_load_cfg
  say "  正在检测 ${TW_HOST} 各候选边缘 IP（每 IP 2 次 TLS 握手）..."
  local ip ms pri="" bak="" best=999999 second=999999
  local cur_pri="" cur_res="" results="" keep=0
  # 当前 hosts 已固定的主 IP（块内第一条非注释记录）
  cur_pri=$(tw_hosts_show 2>/dev/null | grep -vE '^[[:space:]]*(#|$)' | awk 'NR==1{print $1}')
  printf '  %-18s %s\n' "IP" "TLS握手(ms)"
  for ip in $TW_CANDIDATES; do
    case "$ip" in *[!0-9.]*) continue ;; esac
    ms=$(tw_probe_ip "$ip")
    if [ "$ms" = "X" ]; then
      printf '  %-18s %s\n' "$ip" "失败/超时"
      results="${results} ${ip}=X"
      continue
    fi
    printf '  %-18s %-8s\n' "$ip" "$ms"
    results="${results} ${ip}=${ms}"
    if [ "$ms" -lt "$best" ]; then
      second="$best"; bak="$pri"; best="$ms"; pri="$ip"
    elif [ "$ms" -lt "$second" ]; then
      second="$ms"; bak="$ip"
    fi
  done
  if [ -z "$pri" ]; then
    bad "所有候选 IP 都探测失败，未修改 hosts"
    return 1
  fi
  # 网络瞬时抖动可能让本地边缘探测超时，此时会被慢的远端边缘“选上”；
  # 若当前 hosts 固定的主 IP 本身在候选里、且本次探测失败/超时，则保留原 hosts 不切换，
  # 避免一次抖动把主备固定到远端 6 小时，等下次复检再评估。
  if [ -n "$cur_pri" ] && [ "$cur_pri" != "$pri" ]; then
    case " ${TW_CANDIDATES} " in
      *" ${cur_pri} "*)
        cur_res=$(printf '%s\n' $results | awk -F= -v k="$cur_pri" '$1==k{v=$2} END{print v}')
        if [ -z "$cur_res" ] || [ "$cur_res" = "X" ]; then
          keep=1
        fi
        ;;
    esac
  fi
  if [ "$keep" -eq 1 ]; then
    note "当前固定的 ${cur_pri} 本次探测失败/超时，保留原 hosts 不切换（下次复检再试）"
    dim "  未修改 ${TW_HOSTS_FILE}"
    return 0
  fi
  tw_apply_hosts "$pri" "${bak:-}"
  ok "已固定 ${TW_HOST} -> 主 ${pri}（${best}ms） 备 ${bak:-无}（${second:-?}ms）"
  dim "  已写入 ${TW_HOSTS_FILE}（原文件备份到 /root/hosts-backup-twitter-*）"
  getent hosts "$TW_HOST" 2>/dev/null | sed 's/^/  /' || true
}

tw_show() {
  load_conf
  tw_load_cfg
  local lines ip ms
  lines=$(tw_hosts_show)
  if [ -n "$lines" ]; then
    say "  当前 hosts 固定："
    printf '%s\n' "$lines" | sed 's/^/    /'
  else
    note "当前未固定 ${TW_HOST}（走系统 DNS）"
  fi
  say "  候选：$TW_CANDIDATES"
  say "  实时 TLS 握手测试："
  for ip in $TW_CANDIDATES; do
    case "$ip" in *[!0-9.]*) continue ;; esac
    ms=$(tw_probe_ip "$ip")
    if [ "$ms" = "X" ]; then
      printf '    %-18s %s\n' "$ip" "失败/超时"
    else
      printf '    %-18s %s ms\n' "$ip" "$ms"
    fi
  done
}

tw_test_now() {
  tw_load_cfg
  say "  当前系统解析 ${TW_HOST}："
  getent hosts "$TW_HOST" 2>/dev/null | sed 's/^/    /' || true
  curl -sk -o /dev/null -m 10 \
    -w '  首字节 %{time_starttransfer}s  TLS %{time_appconnect}s  总计 %{time_total}s  HTTP %{http_code}\n' \
    "https://${TW_HOST}/" 2>/dev/null || bad "请求失败"
}

tw_auto_enabled() {
  systemctl is-enabled cake-fairshare-twitter.timer >/dev/null 2>&1
}

tw_install_timer() {
  local unit="/etc/systemd/system/cake-fairshare-twitter.service"
  cat >"$unit" <<'EOF'
[Unit]
Description=CAKE twitter-opt (pick fastest video CDN edge IP)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/cake-fairshare twitter-opt
Nice=10
EOF
  cat >"${unit%.service}.timer" <<'EOF'
[Unit]
Description=CAKE twitter-opt timer

[Timer]
OnBootSec=5min
OnUnitActiveSec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now cake-fairshare-twitter.timer >/dev/null 2>&1
  systemctl restart cake-fairshare-twitter.timer >/dev/null 2>&1
}

tw_remove_timer() {
  systemctl disable --now cake-fairshare-twitter.timer >/dev/null 2>&1
  rm -f /etc/systemd/system/cake-fairshare-twitter.service \
    /etc/systemd/system/cake-fairshare-twitter.timer
  systemctl daemon-reload
}

menu_twitter() {
  local act en cur newc
  load_conf
  tw_load_cfg
  while true; do
    en="已关闭"
    tw_auto_enabled && en="已开启（每 6 小时）"
    cur=$(tw_hosts_show | grep -vE '^#|^$' | awk '{print $1}' | paste -sd'/' - 2>/dev/null)
    hr
    say "  ${B}推特网络访问优化${R}（${TW_HOST} 固定：${cur:-未固定}；自动复检：$en）"
    hr
    say "  1) 立即检测并固定最快 IP（主 + 备）"
    say "  2) 查看当前固定状态 + 实时测速"
    say "  3) 测试当前 ${TW_HOST} 首字节"
    say "  4) 恢复自动 DNS（移除 hosts 固定）"
    say "  5) 开启 / 关闭每 6 小时自动复检"
    say "  6) 自定义候选 IP 列表"
    say "  0) 返回"
    read -rp "选择 [默认 1]: " act
    case "${act:-1}" in
      1) tw_optimize; pause ;;
      2) tw_show; pause ;;
      3) tw_test_now; pause ;;
      4)
        tw_hosts_clear
        ok "已移除固定（${TW_HOST} 恢复走系统 DNS）"
        pause
        ;;
      5)
        if tw_auto_enabled; then
          tw_remove_timer
          ok "已关闭自动复检"
        else
          tw_install_timer
          ok "已开启：每 6 小时自动复检并更新主备 IP"
        fi
        pause
        ;;
      6)
        say "  当前候选：$TW_CANDIDATES"
        read -rp "  输入新候选 IP（空格分隔，回车不改）: " newc
        if [ -n "$newc" ]; then
          if printf '%s' "$newc" | grep -qE '^[0-9. ]+$'; then
            TW_CANDIDATES="$newc"; tw_save_cfg; ok "已保存候选列表"
          else
            bad "只允许 IP 和空格"
          fi
        fi
        pause
        ;;
      0 | "") return ;;
      *) note "无效输入"; sleep 1 ;;
    esac
  done
}

menu_log() {
  local act n
  say ""
  say "  采样日志：每分钟记录一次上行/下行实速与队列统计，用于事后判断是否被平台限速"
  say "  说明：测速（立即/自动/间隔/位置）已统一移到主菜单 12) 测速"
  hr
  say "  1) 开启每分钟采样"
  say "  2) 关闭采样"
  say "  3) 查看最近记录"
  say "  4) 立即诊断（我现在占满没有）"
  say "  5) 立即生成一次日报"
  say "  6) 开启每天 23:00 自动日报"
  say "  7) 关闭自动日报"
  say "  8) 查看日报"
  read -rp "选择 [默认 1]: " act
  case "${act:-1}" in
    1)
      if install_log_timer; then
        ok "已开启，每分钟采样一次（日志：$SAMPLE_LOG）"
        dim "  首次采样在 90 秒后，第二分钟起才有速率数据"
      else
        bad "启动失败，排查： systemctl status cake-fairshare-log.timer"
      fi
      ;;
    2)
      systemctl disable --now cake-fairshare-log.timer >/dev/null 2>&1
      rm -f "${LOG_UNIT%.service}.timer" "$LOG_UNIT"
      systemctl daemon-reload
      ok "已关闭采样（历史日志保留在 $SAMPLE_LOG）"
      ;;
    3)
      read -rp "看最近多少条 [默认 30]: " n
      show_report "${n:-30}"
      ;;
    4)
      diagnose
      ;;
    5)
      daily_report && ok "已追加到 $DAILY_LOG"
      ;;
    6)
      if install_daily_timer; then
        ok "已开启：每天 23:00 生成日报"
        dim "  查看： systemctl list-timers cake-fairshare-report.timer"
      else
        bad "开启失败，排查： systemctl status cake-fairshare-report.timer"
      fi
      ;;
    7)
      systemctl disable --now cake-fairshare-report.timer >/dev/null 2>&1
      rm -f "${REPORT_UNIT%.service}.timer" "$REPORT_UNIT"
      systemctl daemon-reload
      ok "已关闭自动日报（历史文件保留）"
      ;;
    8)
      show_daily
      ;;
  esac
  pause
}

# ---------------------------------------------------------------- 测速菜单 ----

speedtest_loc_name() {
  if [ "${SPEEDTEST_ENGINE:-ookla}" = "probe" ]; then printf '境内\n'; else printf '境外\n'; fi
}

auto_test_enabled() {
  systemctl is-enabled cake-fairshare-speedtest.timer >/dev/null 2>&1
}

menu_speedtest_auto() {
  local act n
  while true; do
    local en="已关闭"
    auto_test_enabled && en="已开启"
    hr
    say "  ${B}自动测速${R}（当前：$en，间隔 ${AUTO_TEST_INTERVAL_MIN:-60} 分钟）"
    hr
    say "  1) 开启 / 关闭"
    say "  2) 测速间隔（单位：分钟）"
    say "  0) 返回"
    read -rp "选择 [默认 1]: " act
    case "${act:-1}" in
      1)
        if auto_test_enabled; then
          systemctl disable --now cake-fairshare-speedtest.timer >/dev/null 2>&1
          rm -f "${SPEEDTEST_UNIT%.service}.timer" "$SPEEDTEST_UNIT"
          systemctl daemon-reload
          ok "已关闭自动测速（历史记录保留）"
        else
          if [ "${SPEEDTEST_ENGINE:-ookla}" != "probe" ] && [ -z "${AUTO_TEST_SERVER_ID:-}" ]; then
            note "首次开启：先跑 3 次测速固定测速点（约几十到几百 MB），之后数据才可比"
            pick_speedtest_server || note "测速点自动固定失败，可稍后编辑 $CONF 指定 AUTO_TEST_SERVER_ID"
          fi
          if install_speedtest_timer; then
            ok "已开启：每 ${AUTO_TEST_INTERVAL_MIN:-60} 分钟检查一次，链路空闲才测速"
            dim "  查看： systemctl list-timers cake-fairshare-speedtest.timer"
            dim "  若到时链路正忙，最多等 $(( ${AUTO_TEST_MAXWAIT:-900} / 60 )) 分钟后跳过"
          else
            bad "开启失败，排查： systemctl status cake-fairshare-speedtest.timer"
          fi
        fi
        ;;
      2)
        read -rp "测速间隔（分钟，默认 60）: " n
        n="${n:-60}"
        case "$n" in
          '' | *[!0-9]*) bad "请填纯数字（分钟）"; continue ;;
        esac
        if [ "$n" -lt 1 ]; then bad "最少 1 分钟"; continue; fi
        if [ "$n" -gt 1440 ]; then bad "最多 1440 分钟（1 天）"; continue; fi
        AUTO_TEST_INTERVAL_MIN="$n"
        save_conf
        if auto_test_enabled; then
          install_speedtest_timer
          ok "已设为 ${n} 分钟，定时器已按新间隔重排"
        else
          ok "已设为 ${n} 分钟（自动测速尚未开启，开启后生效）"
        fi
        dim "  配置项：$CONF  AUTO_TEST_INTERVAL_MIN=\"$n\""
        if [ "$n" -lt 5 ]; then
          dim "  注意：间隔小于 5 分钟会持续消耗流量，单次测速可能几百 MB，建议 ≥30 分钟"
        fi
        ;;
      0 | "") return ;;
      *) note "无效输入"; sleep 1 ;;
    esac
  done
}

menu_speedtest_loc() {
  local act u
  while true; do
    local cur
    cur=$(speedtest_loc_name)
    hr
    say "  ${B}位置设置${R}（当前：$cur）"
    hr
    say "  1) 境内 —— 用国内多个镜像并发测速（快、省流量，适合国内机器）"
    say "  2) 境外 —— 用 Speedtest CLI 测速（固定测速点，跨天数据可比）"
    say "  0) 返回"
    read -rp "选择 [默认 1]: " act
    case "${act:-1}" in
      1)
        SPEEDTEST_ENGINE="probe"
        [ -n "${PROBE_URLS:-}" ] || PROBE_URLS="$PROBE_URLS_DEF"
        save_conf
        ok "已设为境内（国内镜像探针），测速地址："
        for u in ${PROBE_URLS:-$PROBE_URLS_DEF}; do
          if probe_host_internal "$(probe_url_host "$u")"; then
            dim "  $u"
            dim "    ↑ 解析到内网地址，运行时自动跳过（内网带宽不代表公网能力）"
          else
            dim "  $u"
          fi
        done
        dim "  策略：首轮未达整形上限 ${PROBE_RETRY_PCT}% 时自动追加轮次复核，最多 ${PROBE_MAX_ROUNDS} 轮"
        dim "  上行默认不测；需要的话在 $CONF 里填 PROBE_UP_URL（能接收 POST 的国内端点）"
        ;;
      2)
        SPEEDTEST_ENGINE="ookla"
        save_conf
        ok "已设为境外（Speedtest CLI，首次测速会自动安装 speedtest 命令）"
        ;;
      0 | "") return ;;
      *) note "无效输入"; sleep 1 ;;
    esac
  done
}

menu_speedtest() {
  # 主菜单 12) 测速：立即测速 / 自动测速 / 位置设置
  load_conf
  local act en="未开启"
  auto_test_enabled && en="已开启，每 ${AUTO_TEST_INTERVAL_MIN:-60} 分钟"
  hr
  say "  ${B}测速${R}"
  hr
  say "  位置      $(speedtest_loc_name)"
  say "  自动测速  $en"
  hr
  say "  1) 立即测速"
  say "  2) 自动测速"
  say "  3) 位置设置"
  say "  0) 返回"
  read -rp "选择 [默认 1]: " act
  case "${act:-1}" in
    1) record_speedtest now; pause ;;
    2) menu_speedtest_auto; pause ;;
    3) menu_speedtest_loc; pause ;;
    0 | "") return ;;
    *) note "无效输入"; sleep 1 ;;
  esac
}

# ---------------------------------------------------------------- 主菜单 ----
# ---------------------------------------------------------- 智能分析与优化 ----

client_ip_count() {
  local lports
  lports=$(ss -Hltn 2>/dev/null | awk '{print $4}' | sed -E 's/.*://' | grep -vx '22' | sort -u | tr '\n' ',')
  if [ -z "$lports" ]; then printf '0\n'; return 0; fi
  ss -Htn state established 2>/dev/null \
    | awk -v lp=",$lports" '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
        n = split($3, a, ":")
        if (index(lp, "," a[n] ",") > 0) print $4
      }' \
    | sed -E 's/:[0-9]+$//' | sort -u | wc -l | tr -d ' '
}

speedtest_peaks() {
  # 输出 "下行峰值 上行峰值 记录条数"
  local dir="${SPEEDTEST_DIR:-/root/speedtest_history}" f dl ul mxd=0 mxu=0 n=0
  if [ -d "$dir" ]; then
    for f in $(ls -1t "$dir"/* 2>/dev/null | head -n 30); do
      dl=$(grep -m1 'Download:' "$f" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?' | head -n1)
      ul=$(grep -m1 'Upload:' "$f" 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)?' | head -n1)
      [ -n "$dl" ] || continue
      n=$((n + 1))
      mxd=$(awk -v a="$mxd" -v b="$dl" 'BEGIN{print (b > a) ? b : a}')
      if [ -n "$ul" ]; then
        mxu=$(awk -v a="$mxu" -v b="$ul" 'BEGIN{print (b > a) ? b : a}')
      fi
    done
  fi
  printf '%s %s %s\n' "$mxd" "$mxu" "$n"
}

sample_peaks() {
  # 输出 "出口峰值 入口峰值 最大积压 样本数"
  if [ ! -r "$SAMPLE_LOG" ]; then
    printf '0 0 0 0\n'
    return 0
  fi
  awk -F, '
    { if ($3 + 0 > mt) mt = $3 + 0
      if ($2 + 0 > mr) mr = $2 + 0
      if ($14 + 0 > mb) mb = $14 + 0
      if ($15 + 0 > mbi) mbi = $15 + 0 }
    END { printf "%.1f %.1f %d %d\n", mt, mr, (mb > mbi ? mb : mbi), NR }' "$SAMPLE_LOG"
}

recommend_rate() {
  # 计算推荐带宽 → REC_EG / REC_IN / REC_WHY / REC_SUGGEST / REC_HINT
  #
  # 方向约定（实测校准过）：
  #   speedtest 的 Upload   = 服务器出口 = 用户下载 → 决定 RATE_EGRESS
  #   speedtest 的 Download = 服务器入口 = 用户上传 → 决定 RATE_INGRESS
  # 非对称链路上这两个值可能差好几倍，不能拿 Download 当出口。
  #
  # 安全原则（血泪教训）：**机器已经在限速时，绝不自动改这个数字**。
  # 只有从未限过速的机器（新装），才用测速峰值当作起点。
  local cur_eg cur_in pi pe _n has_conf=0 d_eg d_in
  # 注意：load_conf 会把 RATE 默认成 DEF_RATE，所以不能只看 RATE 是否有值，
  # 必须看配置文件到底存不存在，否则新机器永远走不到"按测速取值"这一支。
  [ -r "$CONF" ] && has_conf=1
  cur_eg=$(unit_num "${RATE_EGRESS:-$RATE}")
  cur_in=$(unit_num "${RATE_INGRESS:-$RATE}")
  read -r pi pe _n <<<"$(speedtest_peaks)"

  REC_EG=0; REC_IN=0; REC_WHY=""; REC_SUGGEST=0; REC_HINT=""

  if [ "$has_conf" -eq 1 ] && [ "${cur_eg:-0}" -gt 0 ] 2>/dev/null; then
    REC_EG=$cur_eg
    REC_IN=${cur_in:-$cur_eg}
    REC_WHY="沿用当前出口 ${cur_eg} / 入口 ${REC_IN} Mbps（已在限速，不自动改动这个数字）"
    if awk -v p="$pe" -v c="$cur_eg" 'BEGIN{exit !(p > c * 2)}'; then
      REC_HINT="测速历史里出口（服务器上行）到过 ${pe} Mbps，是当前上限的 $(awk -v p="$pe" -v c="$cur_eg" 'BEGIN{printf "%d", p / c}') 倍多——那次多半是关掉整形测的，不能当稳态能力"
    elif awk -v p="$pe" -v c="$cur_eg" 'BEGIN{exit !(p > c * 1.02)}'; then
      REC_SUGGEST=$(awk -v p="$pe" 'BEGIN{printf "%d", p * 0.95}')
      REC_HINT="测速历史里出口到过 ${pe} Mbps，比当前上限 ${cur_eg} 高；若套餐带宽确实更大，可上调出口到 ${REC_SUGGEST} Mbps"
    else
      REC_HINT=""
    fi
    if awk -v p="$pi" -v c="$REC_IN" 'BEGIN{exit !(p > c * 1.02 && p <= c * 2)}'; then
      REC_HINT="${REC_HINT:+${REC_HINT}；}入口（服务器下行）测速峰值 ${pi} Mbps，高于当前上限 ${REC_IN}，可考虑单独上调入口"
    fi
  else
    # 新机器：机器上可能还留着别的限速脚本，先沿用它的速率，其次才看测速
    read -r d_eg d_in <<<"$(detect_existing_rate "$(primary_iface)")"
    if [ -n "$d_eg" ]; then
      REC_EG=$(unit_num "$d_eg")
      REC_IN=$(unit_num "${d_in:-$d_eg}")
      [ "$REC_IN" -gt 0 ] 2>/dev/null || REC_IN=$REC_EG
      REC_WHY="机器上已有整形脚本，沿用它的速率：出口 ${REC_EG} / 入口 ${REC_IN} Mbps"
    elif awk -v p="$pe" 'BEGIN{exit !(p > 0)}'; then
      REC_EG=$(awk -v p="$pe" 'BEGIN{printf "%d", p * 0.95}')
      if awk -v p="$pi" 'BEGIN{exit !(p > 0)}'; then
        REC_IN=$(awk -v p="$pi" 'BEGIN{printf "%d", p * 0.95}')
      else
        REC_IN=$REC_EG
      fi
      REC_WHY="没有历史整形，按测速峰值：出口 上行 ${pe} Mbps → ${REC_EG}，入口 下行 ${pi:-同出口} Mbps → ${REC_IN}（均取 95%）"
    elif awk -v p="$pi" 'BEGIN{exit !(p > 0)}'; then
      REC_EG=$(awk -v p="$pi" 'BEGIN{printf "%d", p * 0.95}')
      REC_IN=$REC_EG
      REC_WHY="没有出口测速记录，暂按下行峰值 ${pi} Mbps 的 95% 取"
    else
      REC_EG=$(unit_num "$DEF_RATE")
      REC_IN=$REC_EG
      REC_WHY="没有测速记录，先用默认 ${DEF_RATE}；跑一次测速后再优化会自己调准"
    fi
  fi
  [ "${REC_IN:-0}" -le 0 ] 2>/dev/null && REC_IN=$REC_EG
  return 0
}

render_analysis() {
  local ifc a4 eg in pu pd sn sb _x sam_n conn cip
  load_conf
  ifc=$(printf '%s' "${IFACES:-}" | awk '{print $1}')
  [ -n "$ifc" ] || ifc=$(primary_iface)
  eg=$(unit_num "${RATE_EGRESS:-$RATE}")
  in=$(unit_num "${RATE_INGRESS:-$RATE}")
  read -r pu pd sn <<<"$(speedtest_peaks)"
  read -r sb _x sam_bk sam_n <<<"$(sample_peaks)"
  conn=$(ss -Htn state established 2>/dev/null | wc -l | tr -d ' ')
  cip=$(client_ip_count)
  a4=$(ip -4 -br addr show dev "$ifc" 2>/dev/null | awk '{print $3}' | head -n1)

  say ""
  say "${B}智能分析${R}"
  hr
  printf '  节点      %s · %s\n' "${NODE_NAME:-未命名}" "$(os_pretty)"
  local memt swap
  memt=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
  if [ -n "$(swapon --show 2>/dev/null)" ]; then swap="有 swap"; else swap="无 swap"; fi
  printf '  硬件      %s 核 / %sMB 内存 / %s\n' "$(nproc 2>/dev/null)" "${memt:-?}" "$swap"
  case "$a4" in
    10.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].* | 192.168.*)
      printf '  网卡      %s   %s   %bEIP/NAT：出方向才是平台限速点%b\n' "$ifc" "$a4" "$Y" "$R"
      ;;
    *)
      printf '  网卡      %s   %s\n' "$ifc" "$a4"
      ;;
  esac
  if is_active; then
    printf '  整形      %b● 运行中%b   出口 %s / 入口 %s Mbps\n' "$G" "$R" "${eg:-?}" "${in:-?}"
  else
    printf '  整形      %b○ 未启用%b\n' "$Y" "$R"
  fi
  if [ "${sn:-0}" -gt 0 ] 2>/dev/null; then
    printf '  测速      %s 次，下行峰值 %s / 上行峰值 %s Mbps\n' "$sn" "$pu" "$pd"
  else
    printf '  测速      无记录（跑一次 speedtest 后推荐值会准得多）\n'
  fi
  if [ "${sam_n:-0}" -gt 0 ] 2>/dev/null; then
    printf '  采样      %s 条，出口峰值 %s Mbps，最大积压 %s 字节\n' "$sam_n" "$sb" "${sam_bk:-0}"
  else
    printf '  采样      无数据\n'
  fi
  printf '  并发      %s 个客户端 IP / %s 条连接\n' "${cip:-0}" "${conn:-0}"
  hr
}

do_optimize() {
  local ifc ans shapers opt_yes=0 all_ifaces
  case "${1:-}" in
    --yes | -y) opt_yes=1 ;;
  esac
  load_conf
  require_root

  ifc=$(printf '%s' "${IFACES:-}" | awk '{print $1}')
  [ -n "$ifc" ] || ifc=$(primary_iface)
  if [ -z "$ifc" ]; then bad "找不到默认路由网卡，请手动用第 2 项自定义"; return 1; fi

  render_analysis
  recommend_rate

  say ""
  printf '  推荐      %b出口 %s / 入口 %s Mbps%b\n' "$B" "$REC_EG" "$REC_IN" "$R"
  printf '  理由      %s\n' "$REC_WHY"
  if [ -n "$REC_HINT" ]; then
    printf '  提示      %s\n' "$REC_HINT"
  fi
  if [ "${REC_SUGGEST:-0}" -gt 0 ] 2>/dev/null; then
    read -rp "  是否把出口上调到 ${REC_SUGGEST} Mbps？（入口保持不变）[y/N]: " ans
    case "${ans:-N}" in
      y | Y) REC_EG=$REC_SUGGEST ;;
    esac
  fi

  shapers=$(find_shaper_units 2>/dev/null)
  local miss=""
  systemctl is-enabled cake-fairshare >/dev/null 2>&1 || miss="${miss}开机自启 "
  systemctl is-enabled cake-fairshare-log.timer >/dev/null 2>&1 || miss="${miss}每分钟采样 "
  systemctl is-enabled cake-fairshare-report.timer >/dev/null 2>&1 || miss="${miss}每日日报 "
  [ -n "${CAKE_OPTS_INGRESS:-}" ] || miss="${miss}ack-filter "
  if [ -n "$miss" ]; then
    printf '  待补齐    %b%s%b\n' "$Y" "$miss" "$R"
  else
    printf '  待补齐    %b无，已经是最优状态%b\n' "$G" "$R"
  fi
  hr

  say ""
  say "${B}将要执行${R}"
  hr
  say "  · 网卡      $ifc"
  say "  · 带宽      出口 ${REC_EG} / 入口 ${REC_IN} Mbps"
  if [ -z "${CAKE_OPTS_INGRESS:-}" ]; then
    say "  · 入口参数  补上 ack-filter（跨国链路压缩上行 ACK）"
  fi
  if [ -n "$shapers" ]; then
    say "  · 停用冲突  $(printf '%s' "$shapers" | awk -F'|' '{printf "%s ", $1}')"
  fi
  case "$miss" in *开机自启*) say "  · 开机自启  安装" ;; esac
  case "$miss" in *每分钟采样*) say "  · 每分钟采样  开启" ;; esac
  case "$miss" in *每日日报*) say "  · 每日日报  开启（每天 23:00）" ;; esac
  say ""
  if [ "$opt_yes" -ne 1 ]; then
    if [ ! -t 0 ]; then
      note "非交互环境，未执行任何改动。要自动执行请加 --yes： cake optimize --yes"
      return 1
    fi
    read -rp "  确认执行？[Y/n]: " ans || ans="n"
    case "${ans:-Y}" in
      n | N) note "已取消"; return 0 ;;
    esac
  fi

  say ""
  if [ -n "$shapers" ]; then cleanup_conflicts; fi

  # 原来直接 IFACES="$ifc"，会把多网卡机器静默缩成一块，其余网卡的整形配置凭空消失。
  all_ifaces="${IFACES:-$ifc}"
  [ -n "$all_ifaces" ] || all_ifaces="$ifc"
  IFACES="$all_ifaces"; RATE="${REC_EG}mbit"; MODE="both"
  RATE_EGRESS=""
  if [ "${REC_IN}" -ne "${REC_EG}" ]; then
    RATE_INGRESS="${REC_IN}mbit"
  else
    RATE_INGRESS=""
  fi
  [ -n "${CAKE_OPTS_INGRESS:-}" ] || CAKE_OPTS_INGRESS="ack-filter"
  save_conf
  ok "配置：网卡 $IFACES  出口 ${RATE_EGRESS:-$RATE}  入口 ${RATE_INGRESS:-$RATE}"

  if do_apply; then
    ok "整形已生效"
  else
    bad "启用失败，见上方提示"
    return 1
  fi

  case "$miss" in
    *开机自启*)
      if install_service; then ok "已设置开机自启"; else bad "开机自启设置失败"; fi
      ;;
  esac
  case "$miss" in
    *每分钟采样*)
      if install_log_timer; then ok "已开启每分钟采样"; fi
      ;;
  esac
  case "$miss" in
    *每日日报*)
      if install_daily_timer; then ok "已开启每日 23:00 日报"; fi
      ;;
  esac

  install_alias
  say ""
  dim "  验证：本菜单第 3 项（状态）/ 第 11 项（一周后看趋势）"
  dim "  短命令：直接输入 cake 即可进菜单"
  return 0
}

do_analyze() {
  load_conf
  require_root
  render_analysis
  recommend_rate
  say ""
  printf '  推荐      %b出口 %s / 入口 %s Mbps%b\n' "$B" "$REC_EG" "$REC_IN" "$R"
  printf '  理由      %s\n' "$REC_WHY"
  if [ -n "$REC_HINT" ]; then
    printf '  提示      %s\n' "$REC_HINT"
  fi
  say ""
  dim "  一键应用： cake-fairshare optimize"
}

draw_menu() {
  load_conf
  if [ -t 1 ]; then clear; fi
  say ""
  if [ -n "${NODE_NAME:-}" ]; then
    printf '%b  CAKE 公平带宽分配 v%s%b   %b%s · %s%b\n' "$B" "$VERSION" "$R" "$D" "$NODE_NAME" "$(os_pretty)" "$R"
  else
    printf '%b  CAKE 公平带宽分配 v%s%b   %b%s%b\n' "$B" "$VERSION" "$R" "$D" "$(os_pretty)" "$R"
  fi
  hr
  if is_active; then
    printf '  状态：%b● 运行中%b' "$G" "$R"
  else
    printf '  状态：%b○ 未启用%b' "$Y" "$R"
  fi
  if [ -r "$CONF" ]; then
    printf '      网卡 %s   下行 %s / 上行 %s   方向 %s\n' "$IFACES" "${RATE_EGRESS:-$RATE}" "${RATE_INGRESS:-$RATE}" "$MODE"
  else
    printf '      尚未配置\n'
  fi
  hr
  say "  1) 环境自检（系统 / 内核 / 网卡 / qdisc / BBR / cake 支持）"
  say "  2) 一键优化 / 自定义配置（先分析再套用推荐值）"
  say "  3) 查看当前状态快照"
  say "  4) 实时监控（总体 / 按客户端看每个 IP 的带宽）"
  say "  5) 停止整形并恢复原始 qdisc"
  say "  6) 开机自启（安装 / 移除 / 查看）"
  say "  7) 只改带宽（不动网卡与方向）"
  say "  8) IPv6 与多 IP 用户说明（进阶）"
  say "  9) 高级：分方向微调 / cake 参数（一般不用动）"
  say " 10) 采样日志与现场诊断"
  say " 11) 带宽健康报告（是否被限速，可给小白看）"
  say " 12) 测速"
  say " 13) 在线升级（GitHub / 国内镜像自动回退）"
  say " 14) 流量统计 / IP 管理（按 IP/域名看流量、封禁、轻量限速）"
  say " 15) 卸载（停止整形并删除服务与配置）"
  say " 16) 推特网络访问优化（自动检测 + 固定视频 CDN IP）"
  say "  0) 退出"
  hr
  # 主动提示：缺什么就直接说，不用用户自己去逐项翻
  local tips=""
  if [ -r "$CONF" ]; then
    is_active || tips="$tips 未启用整形"
    [ -n "${CAKE_OPTS_INGRESS:-}" ] || tips="$tips 未开 ack-filter"
    systemctl is-enabled cake-fairshare-log.timer >/dev/null 2>&1 || tips="$tips 未开采样"
    systemctl is-enabled cake-fairshare-report.timer >/dev/null 2>&1 || tips="$tips 未开日报"
  fi
  if [ -n "$tips" ]; then
    printf '  %b建议%b%s  → 选 2 一键补齐\n' "$Y" "$R" "$tips"
    hr
  fi
  if [ -n "${UPDATE_AVAILABLE:-}" ]; then
    printf '  %b发现新版本 v%s（当前 v%s）→ 选 13 在线升级%b\n' "$Y" "$UPDATE_AVAILABLE" "$VERSION" "$R"
    hr
  fi
}

main_menu() {
  require_root
  MENU_MODE=1
  check_update_notice
  local choice
  while true; do
    draw_menu
    read -rp "  请输入编号: " choice || { say ""; exit 0; }
    case "$choice" in
      1) show_env; preflight; pause ;;
      2) menu_enable ;;
      3) show_status; pause ;;
      4) menu_monitor ;;
      5) menu_stop ;;
      6) menu_service ;;
      7) menu_rate ;;
      8) menu_advice ;;
      9) menu_advanced ;;
      10) menu_log ;;
      11) health_report; pause ;;
      12) menu_speedtest ;;
      13) do_upgrade; pause ;;
      14) menu_flow ;;
      15) do_uninstall; pause; exit 0 ;;
      16) menu_twitter ;;
      0|q|Q) say ""; exit 0 ;;
      *) note "无效输入"; sleep 1 ;;
    esac
  done
}

usage() {
  cat <<EOF
cake-fairshare v${VERSION} — 按在线人数自动平分带宽

  cake-fairshare                交互菜单（推荐）
  cake                          同上，短命令（软链接，装自启时自动创建）
  cake-fairshare apply          按配置启用（无交互，供 systemd 用）
  cake-fairshare stop           撤销整形并恢复原 qdisc
  cake-fairshare status         状态快照
  cake-fairshare monitor [网卡] 实时监控（整机）
  cake-fairshare clients [秒] [行数]   按客户端实时监控（默认 2 秒 / 10 行）
  cake-fairshare log            采样一次（供 systemd timer 调用）
  cake-fairshare report [N]     查看最近 N 条采样
  cake-fairshare check          现场诊断（判断是否自身占满）
  cake-fairshare health         带宽健康报告（限速历史）
  cake-fairshare daily          生成一次日报（供 timer 调用）
  cake-fairshare speedtest      立即测速一次并记入历史
  cake-fairshare speedtest --auto   先等链路空闲再测（定时器用这个）
  cake-fairshare interval [分钟]    设置/查看自动测速间隔（默认 60 分钟）
  cake-fairshare name [名称]    设置/查看节点名称
  cake-fairshare optimize [--yes]
                                分析机器并一键套用推荐配置（最常用）
  cake-fairshare analyze        只分析、给推荐，不改任何东西
  cake-fairshare init [带宽] [--clean]
                                一键配置并启用；--clean 自动停用冲突的限速服务
  cake-fairshare preflight      只检查环境，不改任何东西
  cake-fairshare upgrade        检查并升级到最新版（--check 只看不升）
  cake-fairshare sync-units     把 systemd unit 同步到当前版本的模板
  cake-fairshare uninstall [--yes] [--keep-data]
                                停止整形并彻底卸载；--keep-data 保留日志与测速历史
  cake-fairshare twitter-opt    推特访问优化：检测 video.twimg.com 边缘 IP 并固定主备
  cake-fairshare --help

配置：${CONF}
状态：${CONF_DIR}/state.<网卡>
日志：${LOG_FILE}
EOF
}

case "${1:-}" in
  "")             main_menu ;;
  apply)          require_root; do_apply ;;
  start)          require_root; do_apply ;;
  optimize)
    shift
    require_root
    do_optimize "${1:-}"
    ;;
  analyze|advise) require_root; do_analyze ;;
  stop)           require_root; do_stop ;;
  status)         require_root; show_status ;;
  monitor)        require_root; load_conf; monitor "${2:-}" ;;
  clients)        require_root; load_conf; monitor_clients "${2:-2}" "${3:-10}" ;;
  log)            require_root; sample_once ;;
  sample)         require_root; sample_once ;;
  flow-sample)    require_root; flow_sample_once ;;
  flow-report)    shift; require_root; flow_report "${1:-both}" ;;
  family-apply)   require_root; family_apply_state ;;
  acct-init)      require_root; load_conf; acct_init ;;
  acct-show)      require_root; load_conf; acct_show ;;
  acct-daily)     require_root; load_conf; acct_daily ;;
  twitter-opt)       require_root; tw_optimize ;;
  twitter-opt-show)  require_root; tw_show ;;
  twitter-opt-test)  require_root; tw_test_now ;;
  twitter-opt-reset) require_root; tw_load_cfg; tw_hosts_clear ;;
  twitter-opt-auto)  require_root; tw_load_cfg; if tw_auto_enabled; then tw_remove_timer; else tw_install_timer; fi ;;
  report)         require_root; show_report "${2:-30}" ;;
  check)          require_root; load_conf; diagnose "${2:-}" ;;
  health)         require_root; health_report ;;
  daily)          require_root; load_conf; daily_report ;;
  speedtest)
    shift
    require_root
    case "${1:-}" in
      --auto | auto) record_speedtest auto ;;
      *) record_speedtest now ;;
    esac
    ;;
  name)
    shift
    require_root
    do_name "$@"
    ;;
  interval|testinterval)
    shift
    require_root
    load_conf
    case "${1:-}" in
      "" )
        printf '自动测速间隔：%s 分钟\n' "${AUTO_TEST_INTERVAL_MIN:-60}"
        ;;
      * )
        case "$1" in
          *[!0-9]*) bad "请填纯数字（分钟）"; exit 1 ;;
        esac
        if [ "$1" -lt 1 ] || [ "$1" -gt 1440 ]; then
          bad "范围 1~1440 分钟"; exit 1
        fi
        AUTO_TEST_INTERVAL_MIN="$1"
        save_conf
        ok "已设为 $1 分钟"
        if systemctl is-enabled cake-fairshare-speedtest.timer >/dev/null 2>&1; then
          install_speedtest_timer
          ok "定时器已按新间隔重排"
        else
          dim "  自动测速未开启，开启后生效"
        fi
        if [ "$1" -lt 5 ]; then
          dim "  注意：间隔小于 5 分钟会持续消耗流量，建议 ≥30 分钟"
        fi
        ;;
    esac
    ;;
  upgrade)
    shift
    require_root
    do_upgrade "${1:-}"
    ;;
  sync-units)     require_root; sync_units ;;
  uninstall|remove)
    shift
    require_root
    do_uninstall "$@"
    ;;
  preflight)      require_root; preflight ;;
  init)
    shift
    load_conf
    require_root
    do_init "$@"
    ;;
  -h|--help|help) usage ;;
  *)              usage; exit 1 ;;
esac
