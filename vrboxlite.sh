#!/usr/bin/env bash
# ==============================================================================
#  sing-box 一键安装脚本
#
#  协议栈 : VLESS + XTLS-Vision + REALITY
#  内核   : sing-box (默认安装 GitHub 最新稳定版)
#  系统   : Debian 11+ / Ubuntu 20.04+ (systemd)
#  输出   : 安装完成后打印 IPv4 分享链接；若存在公网 IPv6 同时输出 IPv6 链接
#
#  用法:
#     bash vrboxlite.sh                 # 交互式安装 / 管理
#     bash vrboxlite.sh --info          # 查看节点信息
#     bash vrboxlite.sh --uninstall     # 卸载
#     bash vrboxlite.sh -y --port 8443  # 全自动安装
#     bash vrboxlite.sh --ipv6-port 443 # IPv6 单独监听端口(与 IPv4 不同时)
#     bash vrboxlite.sh --help          # 帮助
# ==============================================================================

set -uo pipefail

# ------------------------------ 全局常量 --------------------------------------
BIN_PATH="/usr/local/bin/sing-box"
CONF_DIR="/etc/sing-box"
CONF_FILE="${CONF_DIR}/config.json"
STATE_FILE="${CONF_DIR}/.install-state"
INFO_FILE="${CONF_DIR}/node-info.txt"
DATA_DIR="/var/lib/sing-box"
UNIT_FILE="/etc/systemd/system/sing-box.service"

FALLBACK_VERSION="1.14.11"       # GitHub API 不可用时的兜底版本
DEFAULT_SNI="www.microsoft.com"  # 默认伪装目标(需支持 TLS1.3 + H2)
DEFAULT_PORT="443"
HANDSHAKE_PORT="443"

INTERACTIVE=1
ASSUME_YES=0
IPV6_PORT=""
HANDSHAKE=""

ARG_SNI=""; ARG_PORT=""; ARG_IPV6_PORT=""; ARG_HANDSHAKE=""; ARG_UUID=""; ARG_SID=""; ARG_NAME=""; ARG_VERSION=""; ARG_MIRROR=""
ARG_NO_BBR=0
MODE="auto"

# ------------------------------ 输出样式 --------------------------------------
if [ -t 1 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_CYA=$'\033[36m'; C_BLD=$'\033[1m';  C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_CYA=""; C_BLD=""; C_DIM=""; C_RST=""
fi

info() { printf '%s[信息]%s %s\n' "$C_CYA" "$C_RST" "$*"; }
ok()   { printf '%s[成功]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '%s[警告]%s %s\n' "$C_YEL" "$C_RST" "$*"; }
err()  { printf '%s[错误]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; }
die()  { err "$*"; exit 1; }

hr()    { printf '%s\n' "${C_DIM}────────────────────────────────────────────────────────────${C_RST}"; }
title() { printf '\n%s%s%s\n' "$C_BLD" "$*" "$C_RST"; hr; }

TMP_PATHS=()
cleanup_tmp_paths() {
  local p
  for p in ${TMP_PATHS[@]+"${TMP_PATHS[@]}"}; do
    [ -n "$p" ] && rm -rf -- "$p" 2>/dev/null
  done
  TMP_PATHS=()
}
trap cleanup_tmp_paths EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# 原子写文件：内容从 stdin 读入，先写同目录临时文件，成功后替换目标。
atomic_write_file() { # <目标文件> <权限>
  local target="$1" mode="$2" dir tmp
  dir="$(dirname "$target")"
  mkdir -p "$dir" || return 1
  tmp="$(mktemp "${dir}/.tmp.XXXXXX")" || return 1
  TMP_PATHS+=("$tmp")
  if ! cat > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! chmod "$mode" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! mv -f "$tmp" "$target"; then
    rm -f "$tmp"
    return 1
  fi
  return 0
}

# ------------------------------ 基础工具 --------------------------------------
has() { command -v "$1" >/dev/null 2>&1; }

require_root() {
  [ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行: sudo bash $0"
}

# 仅支持 Debian 系
require_debian() {
  local id="" ver=""
  if [ -r /etc/os-release ]; then
    id="$(sed -n 's/^ID=//p' /etc/os-release | head -n1 | tr -d '"')"
    ver="$(sed -n 's/^VERSION_ID=//p' /etc/os-release | head -n1 | tr -d '"')"
  fi

  case "$id" in
    debian|ubuntu|linuxmint|raspbian|armbian|kali|deepin)
      info "系统: ${id} ${ver}"
      ;;
    *)
      if has apt-get; then
        warn "未识别的发行版 (${id:-unknown})，但检测到 apt-get，将继续尝试"
      else
        die "本脚本仅支持 Debian / Ubuntu 系统"
      fi
      ;;
  esac

  has systemctl || die "未检测到 systemd，本脚本仅支持 systemd 系统"
}

detect_arch() {
  local m; m="$(uname -m)"
  case "$m" in
    x86_64|amd64)  ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    armv7l|armv7)  ARCH="armv7" ;;
    armv6l|armv6)  ARCH="armv6" ;;
    i386|i486|i586|i686) ARCH="386" ;;
    s390x)         ARCH="s390x" ;;
    riscv64)       ARCH="riscv64" ;;
    *) die "不支持的 CPU 架构: $m" ;;
  esac
  info "架构: ${m} -> linux-${ARCH}"
}

install_deps() {
  local missing=()
  has curl || missing+=(curl)
  has tar  || missing+=(tar)
  has ss   || missing+=(iproute2)

  if [ ${#missing[@]} -gt 0 ]; then
    info "安装依赖: ${missing[*]}"
    apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" >/dev/null 2>&1
    has curl || die "curl 安装失败，请先执行: apt-get update && apt-get install -y curl"
    has tar  || die "tar 安装失败，请先执行: apt-get update && apt-get install -y tar"
  fi
}

# ------------------------------ 版本与下载 ------------------------------------
resolve_version() {
  VERSION=""
  if [ -n "$ARG_VERSION" ]; then
    VERSION="${ARG_VERSION#v}"
    info "使用指定版本: ${VERSION}"
    return 0
  fi

  info "正在查询 sing-box 最新稳定版 ..."
  local tag
  tag="$(curl -fsSL --max-time 20 \
        -H 'Accept: application/vnd.github+json' \
        -H 'User-Agent: singbox-installer' \
        https://api.github.com/repos/SagerNet/sing-box/releases/latest 2>/dev/null \
        | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v?[0-9]+\.[0-9]+\.[0-9]+"' \
        | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"

  if [ -z "$tag" ]; then
    warn "无法从 GitHub API 获取版本号，使用内置兜底版本 ${FALLBACK_VERSION}"
    tag="$FALLBACK_VERSION"
  fi
  VERSION="$tag"
  ok "目标版本: sing-box v${VERSION}"
}

download_release() {
  local ver="$1" tmpdir="$2"
  local names=(
    "sing-box-${ver}-linux-${ARCH}.tar.gz"
    "sing-box-${ver}-linux-${ARCH}-glibc.tar.gz"
    "sing-box-${ver}-linux-${ARCH}-musl.tar.gz"
  )
  local n url
  for n in "${names[@]}"; do
    url="https://github.com/SagerNet/sing-box/releases/download/v${ver}/${n}"
    [ -n "$ARG_MIRROR" ] && url="${ARG_MIRROR%/}/${url}"
    info "下载: ${n}"
    if curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar \
         -o "${tmpdir}/${n}" "$url"; then
      if tar -xzf "${tmpdir}/${n}" -C "$tmpdir" 2>/dev/null; then
        local bin
        bin="$(find "$tmpdir" -type f -name sing-box 2>/dev/null | head -n1)"
        if [ -n "$bin" ]; then
          DOWNLOADED_BIN="$bin"
          return 0
        fi
      fi
      warn "解压失败，尝试下一个包"
    else
      warn "下载失败，尝试下一个包"
    fi
  done
  return 1
}

install_binary() {
  # 已安装相同版本时直接复用，避免重装/改参数时重复下载
  if [ -x "$BIN_PATH" ]; then
    local cur
    cur="$("$BIN_PATH" version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"
    if [ -n "$cur" ] && [ "$cur" = "$VERSION" ]; then
      ok "已安装 sing-box v${cur}，跳过下载"
      return 0
    fi
  fi

  local tmpdir stage bak="" installed
  tmpdir="$(mktemp -d)" || die "无法创建临时目录"
  TMP_PATHS+=("$tmpdir")

  DOWNLOADED_BIN=""
  if ! download_release "$VERSION" "$tmpdir"; then
    rm -rf "$tmpdir"
    die "sing-box 下载失败，请检查网络，或用 --mirror 指定加速地址"
  fi

  mkdir -p "$(dirname "$BIN_PATH")" || die "无法创建目录: $(dirname "$BIN_PATH")"
  if [ -e "$BIN_PATH" ]; then
    bak="${tmpdir}/sing-box.bak"
    cp -a "$BIN_PATH" "$bak" || die "无法备份现有 sing-box 二进制"
  fi
  stage="$(mktemp "${BIN_PATH}.XXXXXX")" || die "无法创建临时二进制文件"
  TMP_PATHS+=("$stage")
  if ! install -m 0755 "$DOWNLOADED_BIN" "$stage"; then
    rm -f "$stage"
    rm -rf "$tmpdir"
    die "安装二进制失败"
  fi
  if ! mv -f "$stage" "$BIN_PATH"; then
    rm -f "$stage"
    rm -rf "$tmpdir"
    die "安装二进制失败"
  fi

  installed="$("$BIN_PATH" version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"
  if [ -z "$installed" ]; then
    if [ -n "$bak" ] && [ -x "$bak" ]; then
      cp -a "$bak" "$BIN_PATH" 2>/dev/null || warn "恢复旧版 sing-box 失败"
    else
      rm -f "$BIN_PATH"
    fi
    rm -rf "$tmpdir"
    die "二进制无法执行，可能与当前系统不兼容"
  fi
  rm -rf "$tmpdir"
  ok "sing-box 已安装: v${installed} (${BIN_PATH})"
}

# ------------------------------ 参数采集 --------------------------------------
state_get() {
  [ -f "$STATE_FILE" ] || return 0
  grep -m1 "^$1=" "$STATE_FILE" 2>/dev/null | cut -d'=' -f2-
}

conf_get() {
  [ -f "$CONF_FILE" ] || return 0
  grep -m1 -oE "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$CONF_FILE" 2>/dev/null \
    | sed -E 's/.*:[[:space:]]*"([^"]*)"/\1/'
}

gen_uuid() {
  local u
  u="$("$BIN_PATH" generate uuid 2>/dev/null | tr -d '\r\n ')"
  [[ "$u" =~ ^[0-9a-fA-F-]{36}$ ]] || u="$(cat /proc/sys/kernel/random/uuid 2>/dev/null)"
  printf '%s' "$u"
}

gen_shortid() {
  local s
  s="$("$BIN_PATH" generate rand 8 --hex 2>/dev/null | tr -d '\r\n ')"
  if ! [[ "$s" =~ ^[0-9a-f]{16}$ ]]; then
    s="$(openssl rand -hex 8 2>/dev/null || od -An -tx1 -N8 /dev/urandom | tr -d ' \n')"
  fi
  printf '%s' "$s"
}

valid_domain()   { [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; }
valid_uuid()     { [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; }
valid_shortid()  { [[ "$1" =~ ^[0-9a-fA-F]{1,16}$ ]]; }

port_in_use() {
  local p="$1"
  if has ss; then
    ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$"
  else
    return 1
  fi
}

# 端口是否由本机 sing-box 服务自己监听（重装时应视为正常）
port_owned_by_singbox() {
  local p="$1"
  has ss || return 1
  ss -tlnpH "sport = :${p}" 2>/dev/null | grep -qi 'sing-box'
}

# SNI 是否解析到本机地址。自伪装时这是合法的，但回落目标不能还是本机代理端口，
# 否则未认证的连接会被再次拨回自己，形成回环。
sni_points_here() {
  local sni="$1" a
  has getent || return 1
  for a in $(getent ahosts "$sni" 2>/dev/null | awk '{print $1}' | sort -u); do
    if has ip && ip addr show 2>/dev/null | grep -qw "$a"; then
      return 0
    fi
  done
  return 1
}

# 回落目标是否指向本机代理端口（会形成回环）。host:端口，IPv6 可带方括号。
handshake_loops() {
  local hs="$1" host port a
  host="${hs%:*}"; port="${hs##*:}"
  host="${host#[}"; host="${host%]}"
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  [ "$port" = "$PORT" ] || return 1
  case "$host" in
    127.0.0.1|localhost|::1) return 0 ;;
  esac
  for a in $(getent ahosts "$host" 2>/dev/null | awk '{print $1}' | sort -u); do
    if has ip && ip addr show 2>/dev/null | grep -qw "$a"; then
      return 0
    fi
  done
  return 1
}

# 软检测: 目标 SNI 是否支持 TLS1.3 与 HTTP/2 (REALITY 必要条件)
check_sni_quality() {
  local sni="$1" out
  # 指向本机的 SNI：允许（自伪装），但回落目标必须是本机网站而不是代理自己。
  if sni_points_here "$sni"; then
    if [ -n "$HANDSHAKE" ]; then
      ok "SNI 指向本机，回落目标为 ${HANDSHAKE}，不会回环"
      return 0
    fi
    warn "SNI ${sni} 解析到本机，回落目标默认 ${sni}:${HANDSHAKE_PORT} 就是本机自己，会形成回环"
    die "已停止：指向本机的 SNI 必须配 --handshake 指向本机网站，例如 --handshake 127.0.0.1:8443"
  fi
  has openssl && has timeout || return 0
  out="$(timeout 8 openssl s_client -connect "${sni}:443" -servername "$sni" \
        -tls1_3 -alpn h2 </dev/null 2>/dev/null)"
  if printf '%s' "$out" | grep -q 'ALPN protocol: h2'; then
    ok "SNI 检测通过 (TLS1.3 + H2)"
  else
    warn "目标 ${sni}:443 未确认支持 TLS1.3 + H2，REALITY 可能握手失败"
    warn "建议改用 www.microsoft.com / www.apple.com / www.cloudflare.com"
    confirm "仍要继续吗" "y" || die "已取消"
  fi
}

ask() {
  local __var="$1" __prompt="$2" __def="${3:-}" __ans=""
  if [ "$INTERACTIVE" = "1" ]; then
    if [ -n "$__def" ]; then
      printf '  %s%s%s %s[%s]%s : ' "$C_BLD" "$__prompt" "$C_RST" "$C_DIM" "$__def" "$C_RST"
    else
      printf '  %s%s%s : ' "$C_BLD" "$__prompt" "$C_RST"
    fi
    read -r __ans || __ans=""
  fi
  [ -z "$__ans" ] && __ans="$__def"
  printf -v "$__var" '%s' "$__ans"
}

confirm() {
  local __prompt="$1" __def="${2:-y}" __ans=""
  [ "$ASSUME_YES" = "1" ] && return 0
  if [ "$INTERACTIVE" != "1" ]; then
    [ "$__def" = "y" ]; return
  fi
  printf '  %s%s%s [%s] : ' "$C_BLD" "$__prompt" "$C_RST" "$__def"
  read -r __ans || __ans=""
  [ -z "$__ans" ] && __ans="$__def"
  case "$__ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

collect_params() {
  title "节点参数配置 (直接回车使用默认值)"

  local def_sni def_port def_uuid def_sid def_name
  def_sni="$(state_get SNI)";   [ -z "$def_sni" ]  && def_sni="$(conf_get server_name)"
  def_port="$(state_get PORT)"
  def_v6port="$(state_get IPV6_PORT)"
  def_hs="$(state_get HANDSHAKE)"
  def_uuid="$(state_get UUID)"; [ -z "$def_uuid" ] && def_uuid="$(conf_get uuid)"
  def_sid="$(state_get SID)"
  def_name="$(state_get NAME)"

  [ -z "$def_sni" ]  && def_sni="$DEFAULT_SNI"
  [ -z "$def_port" ] && def_port="$DEFAULT_PORT"
  [ -z "$def_uuid" ] && def_uuid="$(gen_uuid)"
  [ -z "$def_sid" ]  && def_sid="$(gen_shortid)"
  [ -z "$def_name" ] && def_name="VLESS-Reality"

  [ -n "$ARG_SNI" ]  && def_sni="$ARG_SNI"
  [ -n "$ARG_PORT" ] && def_port="$ARG_PORT"
  [ -n "$ARG_UUID" ] && def_uuid="$ARG_UUID"
  [ -n "$ARG_SID" ]  && def_sid="$ARG_SID"
  [ -n "$ARG_NAME" ] && def_name="$ARG_NAME"

  local in_sni in_port in_v6port h6 in_uuid in_sid in_name

  while :; do
    ask in_sni "伪装域名 SNI (dest)" "$def_sni"
    valid_domain "$in_sni" && break
    err "域名格式不正确，请重新输入 (例如 www.microsoft.com)"
    [ "$INTERACTIVE" = "1" ] || die "SNI 无效: $in_sni"
  done

  while :; do
    ask in_port "监听端口" "$def_port"
    if [[ "$in_port" =~ ^[0-9]{1,5}$ ]]; then
      in_port=$((10#$in_port))   # 去前导零，避免被当作八进制
    else
      in_port=0
    fi
    if [ "$in_port" -lt 1 ] || [ "$in_port" -gt 65535 ]; then
      err "端口必须是 1-65535 的整数"
      [ "$INTERACTIVE" = "1" ] || die "端口无效，请使用 1-65535 的整数"
      continue
    fi
    if port_in_use "$in_port" && ! port_owned_by_singbox "$in_port"; then
      warn "端口 ${in_port} 已被占用"
      if ! confirm "仍然使用该端口吗" "n"; then
        [ "$INTERACTIVE" = "1" ] || die "端口被占用"
        continue
      fi
    fi
    break
  done

  # IPv6 单独端口：先探测本机是否真的有公网 IPv6（离线检查，不联网），有才问，
  # 且只在交互安装时问。留空 = 与 IPv4 共用端口；--ipv6-port off 可清除已存的值。
  in_v6port="$def_v6port"
  if [ -n "$ARG_IPV6_PORT" ]; then
    case "$ARG_IPV6_PORT" in
      off|OFF|none|0) in_v6port="" ;;
      *)              in_v6port="$ARG_IPV6_PORT" ;;
    esac
  fi
  h6="$(ipv6_exists)"
  if [ "$INTERACTIVE" = "1" ] && [ -n "$h6" ]; then
    ask in_v6port "IPv6 单独监听端口 (检测到 ${h6}，留空 = 与 IPv4 共用 ${in_port})" "$in_v6port"
  fi
  if [[ "$in_v6port" =~ ^[0-9]{1,5}$ ]]; then
    in_v6port=$((10#$in_v6port))
    if [ "$in_v6port" -lt 1 ] || [ "$in_v6port" -gt 65535 ]; then
      warn "IPv6 端口无效，将共用 IPv4 端口"
      in_v6port=""
    elif [ "$in_v6port" = "$in_port" ]; then
      in_v6port=""
    fi
  else
    in_v6port=""
  fi
  IPV6_PORT="$in_v6port"

  while :; do
    ask in_uuid "用户 UUID" "$def_uuid"
    valid_uuid "$in_uuid" && break
    err "UUID 格式不正确 (需为标准 36 位格式)"
    [ "$INTERACTIVE" = "1" ] || die "UUID 无效"
  done

  while :; do
    ask in_sid "Short ID (1-16 位十六进制)" "$def_sid"
    valid_shortid "$in_sid" && break
    err "Short ID 必须是 1-16 位十六进制字符"
    [ "$INTERACTIVE" = "1" ] || die "Short ID 无效"
  done

  ask in_name "节点备注名称" "$def_name"

  SNI="$in_sni"
  PORT="$in_port"
  HANDSHAKE="$def_hs"
  [ -n "$ARG_HANDSHAKE" ] && HANDSHAKE="$ARG_HANDSHAKE"
  if [ -n "$HANDSHAKE" ] && ! [[ "$HANDSHAKE" =~ ^([^:]+|\[[0-9a-zA-Z:]+\]):[0-9]{1,5}$ ]]; then
    warn "回落目标格式应为 host:端口，已忽略: ${HANDSHAKE}"
    HANDSHAKE=""
  fi
  if [ -n "$HANDSHAKE" ] && handshake_loops "$HANDSHAKE"; then
    die "回落目标 ${HANDSHAKE} 指向本机代理端口 ${in_port}，会形成回环；请改为本机网站端口，例如 127.0.0.1:8443"
  fi
  UUID="$in_uuid"
  SHORT_ID="$in_sid"
  NODE_NAME="$(printf '%s' "$in_name" | tr -d '[:cntrl:]"\\')"
  [ -z "$NODE_NAME" ] && NODE_NAME="VLESS-Reality"

  check_sni_quality "$SNI"
}

generate_keys() {
  local out priv pub
  out="$("$BIN_PATH" generate reality-keypair 2>/dev/null)"
  priv="$(printf '%s' "$out" | awk -F': *' '/PrivateKey|Private Key/{print $2}' | tr -d '\r\n ')"
  pub="$(printf '%s' "$out" | awk -F': *' '/PublicKey|Public Key/{print $2}' | tr -d '\r\n ')"

  if [ -z "$priv" ] || [ -z "$pub" ]; then
    err "REALITY 密钥对生成失败，原始输出:"
    printf '%s\n' "$out" >&2
    return 1
  fi
  PRIVATE_KEY="$priv"
  PUBLIC_KEY="$pub"
  ok "REALITY 密钥对已生成"
}

# ------------------------------ 配置文件 --------------------------------------
# 本机是否有公网 IPv6 地址（离线检查，NAT 机器也能识别）。有则输出地址。
ipv6_exists() {
  has ip || return 0
  ip -6 addr show scope global 2>/dev/null | awk '/inet6 /{print $2}' | cut -d/ -f1 \
    | grep -viE '^(fe80|fc[0-9a-f]{2}|fd[0-9a-f]{2}|::1)' | head -n1
}

# 系统启用 IPv6 且为双栈模式时监听 "::"，否则退回 "0.0.0.0"
pick_listen_addr() {
  LISTEN_ADDR="0.0.0.0"
  [ -d /proc/sys/net/ipv6 ] || return 0
  local disabled bindv6
  disabled="$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)"
  bindv6="$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)"
  if [ "$disabled" = "0" ] && [ "$bindv6" = "0" ]; then
    LISTEN_ADDR="::"
  fi
}

# 单个 VLESS+REALITY inbound 的 JSON 片段，单监听与双监听共用
inbound_block() { # <tag> <listen> <port>
  cat <<EOF
    {
      "type": "vless",
      "tag": "$1",
      "listen": "$2",
      "listen_port": $3,
      "tcp_fast_open": true,
      "users": [
        {
          "name": "${NODE_NAME}",
          "uuid": "${UUID}",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${SNI}",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "${HS_SERVER}",
            "server_port": ${HS_PORT}
          },
          "private_key": "${PRIVATE_KEY}",
          "short_id": [
            "${SHORT_ID}"
          ]
        }
      }
    }
EOF
}

write_config() {
  local errf tmp inbounds
  mkdir -p "$CONF_DIR" "$DATA_DIR" || { err "无法创建配置目录: $CONF_DIR"; return 1; }
  errf="$(mktemp)" || { err "无法创建临时文件"; return 1; }
  TMP_PATHS+=("$errf")
  # Fallback target: the local website when asked for, otherwise the SNI site.
  if [ -n "$HANDSHAKE" ]; then
    HS_SERVER="${HANDSHAKE%:*}"
    HS_PORT="${HANDSHAKE##*:}"
    HS_SERVER="${HS_SERVER#[}"; HS_SERVER="${HS_SERVER%]}"
  else
    HS_SERVER="$SNI"
    HS_PORT="$HANDSHAKE_PORT"
  fi
  if [ -n "$IPV6_PORT" ] && [ "$IPV6_PORT" != "$PORT" ]; then
    # 两个监听：IPv4 在 $PORT，IPv6 在 $IPV6_PORT。sing-box 没有 ipv6_only，
    # "::" 为双栈，端口不同时 IPv4 也能连到 IPv6 端口，不影响使用。
    LISTEN_ADDR="0.0.0.0"
    inbounds="$(inbound_block 'vless-reality-ipv4' '0.0.0.0' "$PORT"),
$(inbound_block 'vless-reality-ipv6' '::' "$IPV6_PORT")"
  else
    pick_listen_addr
    inbounds="$(inbound_block 'vless-reality' "$LISTEN_ADDR" "$PORT")"
  fi

  tmp="$(mktemp "${CONF_DIR}/.config.XXXXXX")" || { rm -f "$errf"; err "无法创建临时配置"; return 1; }
  TMP_PATHS+=("$tmp")
  if ! cat > "$tmp" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "inbounds": [
${inbounds}
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF
  then
    rm -f "$errf" "$tmp"
    err "写入临时配置失败"
    return 1
  fi

  if ! chmod 600 "$tmp"; then
    rm -f "$errf" "$tmp"
    err "设置配置文件权限失败"
    return 1
  fi

  if ! "$BIN_PATH" check -c "$tmp" 2>"$errf"; then
    err "配置校验失败:"
    cat "$errf" >&2
    rm -f "$errf" "$tmp"
    return 1
  fi
  rm -f "$errf"
  if ! mv -f "$tmp" "$CONF_FILE"; then
    rm -f "$tmp"
    err "替换配置文件失败: $CONF_FILE"
    return 1
  fi
  ok "配置校验通过: ${CONF_FILE}"
  return 0
}

save_state() {
  if ! atomic_write_file "$STATE_FILE" 600 <<EOF
VERSION=${VERSION}
SNI=${SNI}
PORT=${PORT}
HANDSHAKE=${HANDSHAKE}
IPV6_PORT=${IPV6_PORT}
UUID=${UUID}
SID=${SHORT_ID}
NAME=${NODE_NAME}
PRIVATE_KEY=${PRIVATE_KEY}
PUBLIC_KEY=${PUBLIC_KEY}
LISTEN=${LISTEN_ADDR}
INSTALLED_AT=$(date '+%Y-%m-%d %H:%M:%S')
EOF
  then
    err "写入状态文件失败: $STATE_FILE"
    return 1
  fi
  return 0
}

# ------------------------------ 服务管理 --------------------------------------
install_service() {
  if ! atomic_write_file "$UNIT_FILE" 644 <<EOF
[Unit]
Description=sing-box service (VLESS + REALITY)
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
Type=simple
User=root
WorkingDirectory=${DATA_DIR}
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=true
ExecStart=${BIN_PATH} -D ${DATA_DIR} -c ${CONF_FILE} run
Restart=on-failure
RestartSec=10
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
  then
    err "写入 systemd 服务文件失败: $UNIT_FILE"
    return 1
  fi
  if ! systemctl daemon-reload; then
    err "systemctl daemon-reload 失败"
    return 1
  fi
  ok "systemd 服务已写入: ${UNIT_FILE}"
  return 0
}

restart_service() {
  systemctl enable sing-box >/dev/null 2>&1 || true
  systemctl restart sing-box
}

start_and_verify() {
  info "启动服务 ..."
  if ! restart_service; then
    err "服务启动失败"
    return 1
  fi

  local i
  for i in 1 2 3 4 5; do
    sleep 1
    systemctl is-active --quiet sing-box && break
  done

  if ! systemctl is-active --quiet sing-box; then
    err "服务未运行，最近日志:"
    journalctl -u sing-box -n 30 --no-pager 2>/dev/null
    return 1
  fi

  if has ss && ! ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${PORT}$"; then
    warn "服务已运行，但未检测到 ${PORT} 端口监听，请检查端口占用"
  fi
  ok "sing-box 已运行 (端口 ${PORT})"
}

open_firewall() {
  local p="$1"
  if has ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
    if ufw allow "${p}/tcp" >/dev/null 2>&1; then
      ok "ufw 已放行 ${p}/tcp"
    else
      warn "ufw 放行 ${p}/tcp 失败，请手动检查防火墙规则"
      return 1
    fi
  elif has firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    if firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1 \
      && firewall-cmd --reload >/dev/null 2>&1; then
      ok "firewalld 已放行 ${p}/tcp"
    else
      warn "firewalld 放行 ${p}/tcp 失败，请手动检查防火墙规则"
      return 1
    fi
  else
    info "未检测到启用的 ufw / firewalld，如为云服务器请在安全组放行 ${p}/tcp"
  fi
  return 0
}

# 仅当默认出口网卡仍是旧的 pfifo_fast 时才切换为 fq，避免覆盖用户已有调优
apply_fq_qdisc() {
  local iface curq
  has ip && has tc || return 0
  iface="$(ip route show default 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  [ -n "$iface" ] || return 0
  curq="$(tc qdisc show dev "$iface" 2>/dev/null | awk 'NR==1{print $2}')"
  [ "$curq" = "pfifo_fast" ] || return 0
  if tc qdisc replace dev "$iface" root fq 2>/dev/null; then
    ok "已将 ${iface} 队列调度器调整为 fq"
  fi
}

# 自动启用 BBR 并持久化（内核 < 4.9 或模块缺失时安全跳过）
maybe_enable_bbr() {
  local cur kver kmaj kmin rest qdisc curq
  cur="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  if [ "$cur" = "bbr" ] && [ -f /etc/sysctl.d/99-singbox-bbr.conf ]; then
    ok "BBR 已启用，跳过"
    return 0
  fi

  # 内核需 >= 4.9
  kver="$(uname -r)"
  kmaj="${kver%%.*}"; kmaj="${kmaj//[^0-9]/}"
  rest="${kver#*.}";  kmin="${rest%%.*}"; kmin="${kmin//[^0-9]/}"
  if [ -n "$kmaj" ] && [ -n "$kmin" ] && \
     { [ "$kmaj" -lt 4 ] || { [ "$kmaj" -eq 4 ] && [ "$kmin" -lt 9 ]; }; }; then
    warn "内核 ${kver} 低于 4.9，不支持 BBR，已跳过"
    return 0
  fi

  modprobe tcp_bbr 2>/dev/null || true
  modprobe sch_fq 2>/dev/null || true
  if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    warn "当前内核未提供 BBR 模块，已跳过（可升级内核后重试）"
    return 0
  fi

  # 已有公平队列算法则保留，否则使用 BBR 推荐的 fq
  qdisc="fq"
  curq="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"
  case "$curq" in
    fq|fq_codel|cake) qdisc="$curq" ;;
  esac

  mkdir -p /etc/sysctl.d /etc/modules-load.d || { warn "无法创建 sysctl 配置目录"; return 1; }
  if ! atomic_write_file /etc/sysctl.d/99-singbox-bbr.conf 644 <<EOF
net.core.default_qdisc = ${qdisc}
net.ipv4.tcp_congestion_control = bbr
EOF
  then
    warn "写入 BBR 配置失败，已跳过"
    return 1
  fi
  # 保证重启后模块仍会被加载
  if ! atomic_write_file /etc/modules-load.d/sing-box-bbr.conf 644 <<EOF
tcp_bbr
sch_fq
EOF
  then
    warn "写入 BBR 模块加载配置失败，已跳过"
    return 1
  fi
  sysctl -q -p /etc/sysctl.d/99-singbox-bbr.conf 2>/dev/null \
    || sysctl --system >/dev/null 2>&1 || true

  apply_fq_qdisc

  if [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" = "bbr" ]; then
    ok "BBR 已启用并持久化 (拥塞控制: bbr, 队列: ${qdisc})"
  else
    warn "BBR 启用失败（内核可能不支持），已跳过"
  fi
}

# ------------------------------ 地址探测 --------------------------------------
get_public_ipv4() {
  local ip="" u
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip="$(curl -4 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$ip" ] && break
  done
  if [ -z "$ip" ]; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null \
          | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
  fi
  printf '%s' "${ip:-}"
}

# 仅在确实存在可路由公网 IPv6 时返回，否则返回空
get_public_ipv6() {
  local ip="" u
  for u in https://api64.ipify.org https://ipv6.icanhazip.com https://v6.ident.me; do
    ip="$(curl -6 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$ip" ] && break
  done

  # 外部接口失败时，退化为读取本机全局地址（排除 ULA / 链路本地）
  if [ -z "$ip" ] && has ip; then
    ip="$(ip -6 addr show scope global 2>/dev/null \
          | awk '/inet6 /{print $2}' | cut -d/ -f1 \
          | grep -viE '^(fe80|fc[0-9a-f]{2}|fd[0-9a-f]{2}|::1)' | head -n1)"
  fi

  case "$ip" in
    *:*) printf '%s' "$ip" ;;
    *)   printf '%s' "" ;;
  esac
}

# IPv6 在 URI 中必须加方括号
url_host() {
  case "$1" in
    *:*) printf '[%s]' "$1" ;;
    *)   printf '%s' "$1" ;;
  esac
}

urlencode() {
  local s="$1"
  if has python3; then
    python3 -c 'import sys,urllib.parse;sys.stdout.write(urllib.parse.quote(sys.argv[1],safe=""))' "$s" 2>/dev/null && return
  fi
  printf '%s' "$s" | od -An -tx1 | tr -d ' \n' | sed 's/../%&/g'
}

build_share_link() {
  local host="$1" port="${2:-$PORT}" name_enc h
  name_enc="$(urlencode "$NODE_NAME")"
  h="$(url_host "$host")"
  printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&headerType=none#%s' \
    "$UUID" "$h" "$port" "$SNI" "$PUBLIC_KEY" "$SHORT_ID" "$name_enc"
}

# ------------------------------ 结果输出 --------------------------------------
show_result() {
  local ip4 ip6 link4 link6
  info "正在探测公网地址 ..."
  ip4="$(get_public_ipv4)"
  ip6="$(get_public_ipv6)"

  title "节点部署完成"
  printf '  %s内核版本%s : sing-box v%s\n' "$C_BLD" "$C_RST" "$VERSION"
  printf '  %s端口%s     : %s\n'     "$C_BLD" "$C_RST" "$PORT"
  [ -n "$IPV6_PORT" ] && printf '  %sIPv6 端口%s : %s\n' "$C_BLD" "$C_RST" "$IPV6_PORT"
  printf '  %sUUID%s     : %s\n'     "$C_BLD" "$C_RST" "$UUID"
  printf '  %sSNI%s      : %s\n'     "$C_BLD" "$C_RST" "$SNI"
  printf '  %sShort ID%s : %s\n'     "$C_BLD" "$C_RST" "$SHORT_ID"
  printf '  %s公钥 pbk%s : %s\n'     "$C_BLD" "$C_RST" "$PUBLIC_KEY"
  printf '  %s流控%s     : %s\n'     "$C_BLD" "$C_RST" "xtls-rprx-vision"
  [ -n "$HANDSHAKE" ] && printf '  %s回落目标%s : %s\n' "$C_BLD" "$C_RST" "$HANDSHAKE"
  printf '  %s指纹 fp%s  : %s\n'     "$C_BLD" "$C_RST" "chrome"

  # ---- IPv4 分享链接 ----
  printf '\n%s【IPv4 分享链接】%s\n' "$C_BLD" "$C_GRN"
  if [ -n "$ip4" ]; then
    link4="$(build_share_link "$ip4")"
    printf '%s\n' "$link4"
  else
    link4=""
    printf '%s\n' "$(build_share_link "YOUR_SERVER_IP")"
  fi

  # ---- IPv6 分享链接 ----
  if [ -n "$ip6" ]; then
    printf '\n%s【IPv6 分享链接】%s\n' "$C_BLD" "$C_GRN"
    link6="$(build_share_link "$ip6" "${IPV6_PORT:-$PORT}")"
    printf '%s\n' "$link6"
  else
    link6=""
  fi

  # ---- 写入信息文件 ----
  if [ -w "$CONF_DIR" ]; then
  local info_tmp
  info_tmp="$(mktemp "${CONF_DIR}/.node-info.XXXXXX")" || { warn "无法创建临时信息文件，已跳过信息文件更新"; info_tmp=""; }
  if [ -n "$info_tmp" ]; then
  TMP_PATHS+=("$info_tmp")
  if {
    echo "================ sing-box VLESS+REALITY 节点信息 ================"
    echo "生成时间   : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "内核版本   : sing-box v${VERSION}"
    echo "端口       : ${PORT}"
    [ -n "$IPV6_PORT" ] && echo "IPv6 端口  : ${IPV6_PORT}"
    echo "UUID       : ${UUID}"
    echo "SNI        : ${SNI}"
    echo "Short ID   : ${SHORT_ID}"
    echo "公钥 pbk   : ${PUBLIC_KEY}"
    echo "私钥(保密) : ${PRIVATE_KEY}"
    echo "流控       : xtls-rprx-vision"
    echo "指纹 fp    : chrome"
    echo
    echo "---- IPv4 分享链接 ----"
    [ -n "$ip4" ] && echo "${link4}" || echo "(未检测到 IPv4)"
    echo
    echo "---- IPv6 分享链接 ----"
    [ -n "$ip6" ] && echo "${link6}" || echo "(未检测到 IPv6)"
    echo
    echo "---- Mihomo / Clash.Meta 配置 (IPv4) ----"
    cat <<EOF
proxies:
  - name: "${NODE_NAME}"
    type: vless
    server: ${ip4:-YOUR_SERVER_IP}
    port: ${PORT}
    uuid: ${UUID}
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: ${SNI}
    client-fingerprint: chrome
    reality-opts:
      public-key: ${PUBLIC_KEY}
      short-id: ${SHORT_ID}
EOF
    if [ -n "$ip6" ]; then
      echo
      echo "# IPv6 节点请将 server 改为: ${ip6}"
    fi
    echo "================================================================"
  } > "$info_tmp"; then
    if chmod 600 "$info_tmp" && mv -f "$info_tmp" "$INFO_FILE"; then
      :
    else
      rm -f "$info_tmp"
      warn "写入 ${INFO_FILE} 失败，已跳过信息文件更新"
    fi
  else
    rm -f "$info_tmp"
    warn "写入 ${INFO_FILE} 失败，已跳过信息文件更新"
  fi
  fi
  else
    warn "无权限写入 ${INFO_FILE}，已跳过信息文件更新"
  fi

  hr
  printf '  %s配置文件%s : %s\n' "$C_BLD" "$C_RST" "$CONF_FILE"
  printf '  %s节点信息%s : %s\n' "$C_BLD" "$C_RST" "$INFO_FILE"
  printf '  %s查看日志%s : journalctl -u sing-box -f\n' "$C_BLD" "$C_RST"
  printf '  %s重启服务%s : systemctl restart sing-box\n' "$C_BLD" "$C_RST"
  hr
  warn "客户端需支持 REALITY（推荐 sing-box / Mihomo 新版内核），指纹建议 chrome"
}

show_info() {
  [ -f "$STATE_FILE" ] || die "未检测到安装记录，请先执行安装"
  VERSION="$(state_get VERSION)"
  SNI="$(state_get SNI)";        [ -z "$SNI" ]  && SNI="$(conf_get server_name)"
  PORT="$(state_get PORT)"
  UUID="$(state_get UUID)";      [ -z "$UUID" ] && UUID="$(conf_get uuid)"
  SHORT_ID="$(state_get SID)"
  NODE_NAME="$(state_get NAME)"; [ -z "$NODE_NAME" ] && NODE_NAME="VLESS-Reality"
  PUBLIC_KEY="$(state_get PUBLIC_KEY)"
  PRIVATE_KEY="$(state_get PRIVATE_KEY)"

  [ -z "$PORT" ] && PORT="$(grep -m1 -oE '"listen_port"[[:space:]]*:[[:space:]]*[0-9]+' "$CONF_FILE" 2>/dev/null | grep -oE '[0-9]+$')"
  HANDSHAKE="$(state_get HANDSHAKE)"
  IPV6_PORT="$(state_get IPV6_PORT)"
  [ -z "$IPV6_PORT" ] && IPV6_PORT="$(grep -oE '"listen_port"[[:space:]]*:[[:space:]]*[0-9]+' "$CONF_FILE" 2>/dev/null | grep -oE '[0-9]+$' | sed -n '2p')"
  [ -z "$PUBLIC_KEY" ] && warn "未找到公钥记录，建议重新安装以生成新密钥对"

  show_result
}

# ------------------------------ 安装 / 卸载 -----------------------------------
ROLLBACK_DIR=""
ROLLBACK_HAD_CONFIG=0
ROLLBACK_HAD_STATE=0
ROLLBACK_HAD_UNIT=0
ROLLBACK_WAS_ACTIVE=0

rollback_install() {
  err "安装失败，正在回滚到之前的配置 ..."
  systemctl stop sing-box >/dev/null 2>&1 || true
  if [ "$ROLLBACK_HAD_CONFIG" = "1" ]; then
    if ! cp -a "$ROLLBACK_DIR/config.json" "$CONF_FILE" 2>/dev/null; then
      warn "恢复旧配置失败: $CONF_FILE"
    fi
  else
    rm -f "$CONF_FILE"
  fi
  if [ "$ROLLBACK_HAD_STATE" = "1" ]; then
    cp -a "$ROLLBACK_DIR/state" "$STATE_FILE" 2>/dev/null || warn "恢复旧状态文件失败: $STATE_FILE"
  else
    rm -f "$STATE_FILE"
  fi
  if [ "$ROLLBACK_HAD_UNIT" = "1" ]; then
    cp -a "$ROLLBACK_DIR/unit" "$UNIT_FILE" 2>/dev/null || warn "恢复旧服务文件失败: $UNIT_FILE"
  else
    rm -f "$UNIT_FILE"
  fi
  systemctl daemon-reload >/dev/null 2>&1 || true
  if [ "$ROLLBACK_HAD_CONFIG" = "1" ] && [ "$ROLLBACK_HAD_UNIT" = "1" ] && [ "$ROLLBACK_WAS_ACTIVE" = "1" ]; then
    systemctl enable sing-box >/dev/null 2>&1 || true
    if ! systemctl start sing-box >/dev/null 2>&1; then
      warn "已恢复旧文件，但旧服务未能自动启动，请执行: systemctl start sing-box"
    fi
  fi
}

do_install() {
  require_root
  title "sing-box VLESS + REALITY + Vision 安装程序 (Debian)"
  require_debian
  detect_arch
  install_deps
  resolve_version
  install_binary
  collect_params

  # 重装时复用已有密钥对，避免所有客户端配置失效
  local old_priv old_pub rollback_dir
  old_priv="$(state_get PRIVATE_KEY)"
  old_pub="$(state_get PUBLIC_KEY)"
  if [ -n "$old_priv" ] && [ -n "$old_pub" ]; then
    PRIVATE_KEY="$old_priv"
    PUBLIC_KEY="$old_pub"
    info "复用现有 REALITY 密钥对"
  else
    generate_keys || die "密钥生成失败"
  fi

  ROLLBACK_HAD_CONFIG=0
  ROLLBACK_HAD_STATE=0
  ROLLBACK_HAD_UNIT=0
  ROLLBACK_WAS_ACTIVE=0
  systemctl is-active --quiet sing-box 2>/dev/null && ROLLBACK_WAS_ACTIVE=1
  rollback_dir="$(mktemp -d)" || die "无法创建回滚暂存目录"
  ROLLBACK_DIR="$rollback_dir"
  TMP_PATHS+=("$rollback_dir")
  if [ -f "$CONF_FILE" ]; then
    cp -a "$CONF_FILE" "$rollback_dir/config.json" || die "无法备份现有配置"
    ROLLBACK_HAD_CONFIG=1
  fi
  if [ -f "$STATE_FILE" ]; then
    cp -a "$STATE_FILE" "$rollback_dir/state" || die "无法备份现有状态文件"
    ROLLBACK_HAD_STATE=1
  fi
  if [ -f "$UNIT_FILE" ]; then
    cp -a "$UNIT_FILE" "$rollback_dir/unit" || die "无法备份现有服务文件"
    ROLLBACK_HAD_UNIT=1
  fi

  if ! write_config; then
    rollback_install
    die "配置写入失败"
  fi
  if ! save_state; then
    rollback_install
    die "状态写入失败"
  fi
  if ! install_service; then
    rollback_install
    die "服务安装失败"
  fi
  if ! start_and_verify; then
    rollback_install
    die "服务启动失败，请检查日志"
  fi
  open_firewall "$PORT" || warn "防火墙放行 ${PORT}/tcp 失败（不影响代理运行）"
  if [ -n "$IPV6_PORT" ]; then
    open_firewall "$IPV6_PORT" || warn "防火墙放行 ${IPV6_PORT}/tcp 失败（不影响代理运行）"
  fi
  if [ "$ARG_NO_BBR" = "1" ]; then
    info "已按 --no-bbr 跳过 BBR 配置"
  else
    maybe_enable_bbr || warn "BBR 配置未完成（不影响代理运行）"
  fi
  show_result
}

do_uninstall() {
  require_root
  title "卸载 sing-box"
  [ -f "$STATE_FILE" ] || [ -x "$BIN_PATH" ] || { info "未检测到 sing-box 安装"; return 0; }

  local p="" p6="" pp
  p="$(state_get PORT)"
  p6="$(state_get IPV6_PORT)"
  [ -z "$p" ] && p="$(grep -m1 -oE '"listen_port"[[:space:]]*:[[:space:]]*[0-9]+' "$CONF_FILE" 2>/dev/null | grep -oE '[0-9]+$')"

  confirm "确认卸载 sing-box 并删除全部配置" "n" || { info "已取消"; return 0; }

  systemctl stop sing-box >/dev/null 2>&1 || true
  systemctl disable sing-box >/dev/null 2>&1 || true
  rm -f "$UNIT_FILE"
  systemctl daemon-reload 2>/dev/null || true

  rm -rf "$CONF_DIR" "$DATA_DIR" "$BIN_PATH"
  rm -f /etc/sysctl.d/99-singbox-bbr.conf /etc/modules-load.d/sing-box-bbr.conf

  for pp in $p $p6; do
    [ -n "$pp" ] || continue
    if has ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
      ufw delete allow "${pp}/tcp" >/dev/null 2>&1 || true
    elif has firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
      firewall-cmd --permanent --remove-port="${pp}/tcp" >/dev/null 2>&1 || true
    fi
  done
  if has firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi

  ok "sing-box 已完全卸载"
}

# ------------------------------ 交互菜单 --------------------------------------
show_menu() {
  local choice
  while :; do
    printf '\n%s已检测到 sing-box 安装%s (v%s, 端口 %s)\n' \
      "$C_BLD" "$C_RST" "$(state_get VERSION)" "$(state_get PORT)"
    cat <<'MENU'
  1) 重新安装 / 修改节点参数
  2) 查看节点信息与分享链接
  3) 重启服务
  4) 卸载 sing-box
  5) 启用 / 检查 BBR 加速
  0) 退出
MENU
    printf '请选择 [0-5] : '
    read -r choice || choice="0"
    case "$choice" in
      1) do_install; return ;;
      2) show_info; return ;;
      3) restart_service && ok "服务已重启" || err "重启失败"; return ;;
      4) do_uninstall; return ;;
      5) require_root; maybe_enable_bbr || true; return ;;
      0|"") info "已退出"; return ;;
      *) warn "无效选项" ;;
    esac
  done
}

# ------------------------------ 参数解析 --------------------------------------
usage() {
  cat <<'USAGE'
sing-box VLESS + REALITY + Vision 安装脚本 (Debian / Ubuntu)

用法:
  bash vrboxlite.sh [选项]

选项:
  --sni <域名>        伪装域名 (默认 www.microsoft.com；可以是本机自己的域名)
  --handshake <host:端口>  REALITY 回落目标 (默认 SNI:443；SNI 指向本机时请指向本机网站，如 127.0.0.1:8443)
  --port <端口>       监听端口 (默认 443)
  --ipv6-port <端口|off>  IPv6 单独监听端口 (默认与 --port 相同；off 清除；NAT 机器可让 IPv4/IPv6 各用各的)
  --uuid <UUID>       用户 UUID (默认自动生成)
  --sid <HEX>         Short ID，1-16 位十六进制 (默认自动生成)
  --name <名称>       节点备注名称 (默认 VLESS-Reality)
  --version <版本>    指定 sing-box 版本，如 1.14.11 (默认最新稳定版)
  --mirror <地址>     GitHub 加速前缀，如 https://ghfast.top
  --no-bbr            不自动启用 BBR 拥塞控制
  -y, --yes           全自动模式，不进行交互提问
  --info              仅查看节点信息与分享链接
  --uninstall         卸载 sing-box
  -h, --help          显示本帮助

示例:
  bash vrboxlite.sh
  bash vrboxlite.sh --port 8443 --sni www.apple.com
  bash vrboxlite.sh -y --port 443 --name "HK-01"
USAGE
}

need_arg() {
  [ $# -ge 2 ] && [ -n "$2" ] || die "选项 $1 缺少参数"
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --sni)           need_arg "$@"; ARG_SNI="$2"; shift 2 ;;
      --handshake)     need_arg "$@"; ARG_HANDSHAKE="$2"; shift 2 ;;
      --port)          need_arg "$@"; ARG_PORT="$2"; shift 2 ;;
      --ipv6-port)     need_arg "$@"; ARG_IPV6_PORT="$2"; shift 2 ;;
      --uuid)          need_arg "$@"; ARG_UUID="$2"; shift 2 ;;
      --sid|--shortid) need_arg "$@"; ARG_SID="$2"; shift 2 ;;
      --name)          need_arg "$@"; ARG_NAME="$2"; shift 2 ;;
      --version)       need_arg "$@"; ARG_VERSION="$2"; shift 2 ;;
      --mirror)        need_arg "$@"; ARG_MIRROR="$2"; shift 2 ;;
      --no-bbr)        ARG_NO_BBR=1; shift ;;
      -y|--yes)        ASSUME_YES=1; INTERACTIVE=0; shift ;;
      --info)          MODE="info"; shift ;;
      --uninstall)     MODE="uninstall"; shift ;;
      -h|--help)       usage; exit 0 ;;
      *) die "未知参数: $1 (使用 --help 查看帮助)" ;;
    esac
  done
}

# ------------------------------ 入口 ------------------------------------------
main() {
  parse_args "$@"

  [ -t 0 ] || INTERACTIVE=0

  case "$MODE" in
    info)      show_info; exit 0 ;;
    uninstall) do_uninstall; exit 0 ;;
  esac

  local have_install_args=0
  if [ -n "$ARG_PORT$ARG_SNI$ARG_HANDSHAKE$ARG_IPV6_PORT$ARG_UUID$ARG_SID$ARG_NAME$ARG_VERSION$ARG_MIRROR" ]; then
    have_install_args=1
  fi
  [ "$ARG_NO_BBR" = "1" ] && have_install_args=1

  if [ -x "$BIN_PATH" ] && [ -f "$STATE_FILE" ]; then
    if [ "$ASSUME_YES" = "1" ] || [ "$have_install_args" = "1" ]; then
      do_install
    elif [ "$INTERACTIVE" = "1" ]; then
      show_menu
    else
      info "已检测到现有安装；未指定安装参数，保持现有配置不变，仅显示节点信息。"
      show_info
      exit 0
    fi
  else
    do_install
  fi
}

main "$@"
