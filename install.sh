#!/usr/bin/env bash
# =============================================================================
# cake-fairshare 安装脚本
#
#   bash install.sh                 安装 + 自动配置启用
#                                   （节点名=主机名、北京时间、自动装 speedtest；
#                                    不跑任何测速、不挑选测速点；
#                                    开启采样/日报两个定时器；
#                                    自动测速默认关闭，装完可在菜单里自行开启；
#                                    已有整形就沿用其速率，没有则用默认 180mbit）
#   bash install.sh 95mbit          安装 + 指定带宽
#   bash install.sh --clean         安装 + 自动停用冲突的限速服务
#   bash install.sh 95mbit --clean  两者组合
#   bash install.sh --no-init       只安装，不改动配置
#
#   在线一行搞定（海外 / 有代理）：
#   bash <(curl -fsSL https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh)
#
#   国内一行搞定（GitHub 直连超时就用这条，走镜像加速）：
#   bash <(curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh)
#   bash <(curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh)
#   bash <(curl -fsSL https://cdn.jsdelivr.net/gh/hankepeng/cake-fairshare@main/install.sh)
#
#   参数照常追加在末尾，例如：
#   bash <(curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh) 200mbit --clean
#
#   说明：脚本内置多源自动回退，即使 raw.githubusercontent.com 被墙，
#         也会依次尝试 gh-proxy / ghfast / ghproxy / gitmirror / jsDelivr，
#         只要有一个通就能装完，无需手动选镜像。
#         自建镜像可用 CAKE_DL_BASE 覆盖（优先级最高）：
#           CAKE_DL_BASE=https://your.mirror/cake bash install.sh
#
# 安装位置：/usr/local/sbin/cake-fairshare
# =============================================================================

set -euo pipefail

REPO="hankepeng/cake-fairshare"
BRANCH="main"
TARGET="/usr/local/sbin/cake-fairshare"
CONF="/etc/cake-fairshare/config"
FILE="cake-fairshare.sh"
RAW_BASE="https://raw.githubusercontent.com/${REPO}/${BRANCH}"

# 下载源候选列表（按顺序尝试，第一个成功即用）。
# 国内直连 raw.githubusercontent.com 基本不通，后面几个是常用 GitHub 加速镜像。
dl_bases() {
  if [ -n "${CAKE_DL_BASE:-}" ]; then
    printf '%s\n' "${CAKE_DL_BASE%/}"
  fi
  printf '%s\n' \
    "$RAW_BASE" \
    "https://gh-proxy.com/${RAW_BASE}" \
    "https://ghfast.top/${RAW_BASE}" \
    "https://cdn.jsdelivr.net/gh/${REPO}@${BRANCH}" \
    "https://ghproxy.net/${RAW_BASE}" \
    "https://raw.gitmirror.com/${REPO}/${BRANCH}"
}

# $1=URL $2=目标文件。0=成功 1=下载失败 2=没有下载工具
dl_one() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 6 --max-time 90 "$1" -o "$2" 2>/dev/null || return 1
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$2" --timeout=90 "$1" 2>/dev/null || return 1
  else
    return 2
  fi
  [ -s "$2" ] || return 1
  grep -q '^VERSION=' "$2" 2>/dev/null || return 1
  return 0
}

# 依次尝试所有源下载主脚本到 $1
dl_main() {
  local dest="$1" base url rc
  while IFS= read -r base; do
    [ -n "$base" ] || continue
    url="${base}/${FILE}"
    printf '   尝试 %s\n' "$base" >&2
    rc=0
    dl_one "$url" "$dest" || rc=$?
    if [ "$rc" -eq 0 ]; then
      printf '   成功：%s\n' "$base" >&2
      return 0
    fi
    if [ "$rc" -eq 2 ]; then
      return 2
    fi
  done <<EOF
$(dl_bases)
EOF
  return 1
}

RATE=""
CLEAN=0
DO_INIT=1

for a in "$@"; do
  case "$a" in
    --clean)   CLEAN=1 ;;
    --no-init) DO_INIT=0 ;;
    -h|--help)
      sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    "") ;;
    *) RATE="$a" ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "请用 root 运行： sudo bash $0" >&2
  exit 1
fi

if ! command -v tc >/dev/null 2>&1; then
  echo "缺少 iproute2（tc 命令）。" >&2
  echo "  Debian/Ubuntu: apt install -y iproute2" >&2
  echo "  RHEL/Rocky:    dnf install -y iproute iproute-tc" >&2
  exit 1
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

if [ -f "$(dirname "$0")/cake-fairshare.sh" ]; then
  echo ">> 使用本地 cake-fairshare.sh"
  cp "$(dirname "$0")/cake-fairshare.sh" "$tmp"
else
  echo ">> 下载主脚本（多源自动回退，国内走镜像）"
  rc=0
  dl_main "$tmp" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "" >&2
    if [ "$rc" = "2" ]; then
      echo "!! 系统里既没有 curl 也没有 wget，无法下载。" >&2
      echo "   Debian/Ubuntu: apt install -y curl" >&2
      echo "   RHEL/Rocky:    dnf install -y curl" >&2
    else
      echo "!! 所有下载源都失败（raw + 5 个镜像）。可能原因：" >&2
      echo "   · 这台机器完全无法出网（查： curl -I https://www.baidu.com）" >&2
      echo "   · 所有镜像同时不可用（稍后重试）" >&2
      echo "   · 需要走代理（给 curl 设 http_proxy 环境变量后重试）" >&2
      echo "" >&2
      echo "   手动兜底：先在能上网的机器下载，再上传本目录一起执行：" >&2
      echo "     https://gh-proxy.com/${RAW_BASE}/${FILE}" >&2
      echo "     bash ./install.sh <带宽>" >&2
    fi
    exit 1
  fi
fi

install -m 0755 "$tmp" "$TARGET"
echo ">> 已安装到 ${TARGET}"

# 短命令：输入 cake 就进菜单
ALIAS="/usr/local/sbin/cake"
if [ ! -e "$ALIAS" ] || [ -L "$ALIAS" ]; then
  ln -sfn "$TARGET" "$ALIAS"
  echo ">> 短命令已就绪：cake"
fi

if [ "$DO_INIT" -eq 0 ]; then
  echo
  echo "已跳过配置。需要时执行： sudo cake-fairshare init"
  exit 0
fi

# 已有配置且没显式给参数时，不覆盖
if [ -f "$CONF" ] && [ -z "$RATE" ] && [ "$CLEAN" -eq 0 ]; then
  echo
  echo ">> 检测到已有配置 ${CONF}，跳过初始化（要重配： sudo cake-fairshare init）"
  "$TARGET" apply || true
  echo
  echo "== 完成（升级模式，配置未改动）=="
  echo "  查看状态： sudo cake-fairshare status"
  exit 0
fi

echo
set -- init
if [ -n "$RATE" ]; then set -- "$@" "$RATE"; fi
if [ "$CLEAN" -eq 1 ]; then set -- "$@" --clean; fi

if ! "$TARGET" "$@"; then
  echo
  echo "!! 配置失败，可运行 sudo cake-fairshare 用交互菜单排查" >&2
  exit 1
fi

echo
echo "== 完成 =="
if [ -r "$CONF" ]; then
  # shellcheck disable=SC1090
  ( . "$CONF" 2>/dev/null
    printf '  节点：%s  网卡：%s  出口：%s  入口：%s\n' \
      "${NODE_NAME:-未命名}" "${IFACES:-?}" \
      "${RATE_EGRESS:-${RATE:-?}}" "${RATE_INGRESS:-${RATE:-?}}" )
fi
echo "  查看状态： sudo cake-fairshare status"
echo "  现场诊断： sudo cake-fairshare check"
echo "  交互菜单： sudo cake-fairshare"
