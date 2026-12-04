#!/usr/bin/env bash
# ==============================================================================
# Sing-box 现代极速终极版 v7.1
# 核心协议 (VLESS-Reality / Hysteria 2 / TUIC v5 / AnyTLS / Snell v6) + Argo 固定/临时隧道 + WARP 多模式
# ==============================================================================

set -u

# --- 终端颜色 ---
RED="\033[31m"; GREEN="\033[32m"; YELLOW="\033[33m"; BLUE="\033[36m"; PURPLE="\033[35m"; PLAIN="\033[0m"
info(){ echo -e "${BLUE}[INFO]${PLAIN} $*"; }
ok(){ echo -e "${GREEN}[ OK ]${PLAIN} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${PLAIN} $*"; }
err(){ echo -e "${RED}[ERR ]${PLAIN} $*"; }

# --- Root 检查 ---
[[ ${EUID:-999} -ne 0 ]] && err "必须使用 root 权限运行此脚本！" && exit 1

# --- 全局路径与配置 ---
SB_USER="root"
SB_GROUP="root"
INSTALL_PATH="/usr/local/bin/sing-box"
CONF_DIR="/etc/sing-box"
CERT_DIR="/etc/sing-box/cert"
WARP_DIR="/etc/sing-box/warp"
SHORTCUT_BIN="/usr/local/bin/sb"
STATE_FILE="/etc/sing-box/.sb_state"
MIHOMO_FILE="/etc/sing-box/mihomo_proxies.yaml"
HOP_SCRIPT="/usr/local/bin/sb-hop.sh"
CHECK_SCRIPT="/usr/local/bin/sb-selfcheck.sh"
ARGO_WATCH_SCRIPT="/usr/local/bin/sb-argo-watch.sh"
ARGO_ROUTER_SCRIPT="/usr/local/bin/sb-argo-router.py"
ARGO_ROUTER_LOG="/var/log/sb-argo-router.log"
ARGO_LOG_FILE="/var/log/cloudflared-argo.log"
PENDING_PUSH_FILE="/etc/sing-box/.pending_push"

ver_ge(){
  local v1="${1#v}" v2="${2#v}"
  v1="${v1%%-*}"; v2="${v2%%-*}"
  local IFS=.
  local a=($v1) b=($v2)
  local i x y
  for i in 0 1 2; do
    x="${a[$i]:-0}"; y="${b[$i]:-0}"
    x="${x//[^0-9]/}"; y="${y//[^0-9]/}"
    x="${x:-0}"; y="${y:-0}"
    if (( x > y )); then return 0; fi
    if (( x < y )); then return 1; fi
  done
  return 0
}

get_sb_version(){
  if [[ -x "$INSTALL_PATH" ]]; then
    "$INSTALL_PATH" version 2>/dev/null | awk '/sing-box version/{print $3; exit}' || true
  fi
}

# --- 常见优质真实 TLS 1.3 / H2 伪装域名候选池 ---
REALITY_SNI_CANDIDATES=(
  "swdist.apple.com"
  "itunes.apple.com"
  "gateway.icloud.com"
  "www.microsoft.com"
  "learn.microsoft.com"
  "aws.amazon.com"
  "addons.mozilla.org"
  "www.amd.com"
  "www.nvidia.com"
  "dl.google.com"
)

# --- Hy2 / TUIC 自签证书随机伪装 SNI 候选池 (避免全集群统一指纹) ---
SELF_SNI_CANDIDATES=(
  "www.bing.com"
  "www.microsoft.com"
  "aws.amazon.com"
  "www.apple.com"
  "ajax.googleapis.com"
  "fonts.gstatic.com"
  "cdn.jsdelivr.net"
  "update.googleapis.com"
)

# --- 默认 AI 与流媒体 WARP 分流域名列表 ---
WARP_AI_DOMAINS=(
  "chatgpt.com"
  "chat.openai.com"
  "openai.com"
  "api.openai.com"
  "auth.openai.com"
  "platform.openai.com"
  "oaistatic.com"
  "oaiusercontent.com"
  "claude.ai"
  "anthropic.com"
  "api.anthropic.com"
  "gemini.google.com"
  "aistudio.google.com"
  "generativelanguage.googleapis.com"
  "perplexity.ai"
  "copilot.microsoft.com"
  "x.ai"
  "grok.com"
  "meta.ai"
  "poe.com"
  "netflix.com"
  "nflxvideo.net"
  "nflximg.net"
  "disneyplus.com"
  "dssott.com"
  "bamgrid.com"
  "tiktok.com"
  "reddit.com"
  "spotify.com"
)

# --- 系统识别 ---
PKG_MGR="unknown"
command -v apk >/dev/null 2>&1 && PKG_MGR="apk"
command -v apt-get >/dev/null 2>&1 && PKG_MGR="apt"
command -v yum >/dev/null 2>&1 && PKG_MGR="yum"
command -v dnf >/dev/null 2>&1 && PKG_MGR="dnf"

has_systemd(){ command -v systemctl >/dev/null 2>&1; }
has_openrc(){ command -v rc-service >/dev/null 2>&1; }

service_stop(){
  if has_systemd; then systemctl stop sing-box >/dev/null 2>&1 || true
  elif has_openrc; then rc-service sing-box stop >/dev/null 2>&1 || true
  fi
}

install_service_guard(){
  # 服务守护：sing-box / cloudflared / sb-argo-router 不在就拉起；并清理 cloudflared 重复/孤儿进程
  # 背景：cloudflared 在边缘注销全部连接后会以 exit 0 自行退出（Restart=on-failure 不会重启）；
  #       升级二进制后旧进程可能变成 (deleted) 孤儿继续占用隧道连接，面板/控制台看到的仍是旧版本。
  cat > /usr/local/bin/sb-guard.sh <<'SBGUARD'
#!/bin/sh
LOG=/var/log/sb-guard.log
if [ -f "$LOG" ] && [ "$(stat -c%s "$LOG" 2>/dev/null || echo 0)" -gt 1048576 ]; then
  truncate -s 0 "$LOG"
fi
note(){ echo "$(date '+%F %T') $1" >> "$LOG"; }

# 1) 存活检查
if command -v systemctl >/dev/null 2>&1; then
  for svc in sing-box cloudflared sb-argo-router; do
    [ -f "/etc/systemd/system/$svc.service" ] || continue
    if ! systemctl is-active --quiet "$svc"; then
      systemctl restart "$svc" >/dev/null 2>&1
      note "$svc 不在，已拉起"
    fi
  done
else
  for svc in sing-box cloudflared; do
    [ -f "/etc/init.d/$svc" ] || continue
    if ! rc-service "$svc" status >/dev/null 2>&1; then
      rc-service "$svc" start >/dev/null 2>&1
      note "$svc 不在，已拉起"
    fi
  done
fi

# 2) cloudflared 去重：只保留服务管理器跟踪的进程
KEEP=""
if command -v systemctl >/dev/null 2>&1; then
  KEEP=$(systemctl show -p MainPID --value cloudflared 2>/dev/null)
fi
if [ -z "$KEEP" ] || [ "$KEEP" = "0" ]; then
  if [ -f /run/cloudflared.pid ]; then
    KEEP=$(cat /run/cloudflared.pid 2>/dev/null)
  fi
fi
if [ -n "$KEEP" ] && [ "$KEEP" != "0" ]; then
  for p in $(pgrep -x cloudflared 2>/dev/null); do
    if [ "$p" = "$KEEP" ]; then
      continue
    fi
    exe=$(readlink /proc/$p/exe 2>/dev/null)
    kill "$p" 2>/dev/null
    note "cloudflared 重复进程 $p ($exe) 已清理"
  done
fi
exit 0
SBGUARD
  chmod +x /usr/local/bin/sb-guard.sh

  if has_systemd; then
    cat > /etc/systemd/system/sb-guard.service <<'SBGUARDSVC'
[Unit]
Description=Sing-box / cloudflared service guard
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sb-guard.sh
SBGUARDSVC
    cat > /etc/systemd/system/sb-guard.timer <<'SBGUARDTMR'
[Unit]
Description=Run sb-guard every 2 minutes

[Timer]
OnBootSec=90
OnUnitActiveSec=120
AccuracySec=10
Unit=sb-guard.service

[Install]
WantedBy=timers.target
SBGUARDTMR
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable sb-guard.timer >/dev/null 2>&1 || true
    systemctl start sb-guard.timer >/dev/null 2>&1 || true
  elif has_openrc; then
    if [ -f /etc/crontabs/root ]; then
      grep -q 'sb-guard.sh' /etc/crontabs/root 2>/dev/null || echo "*/2 * * * * /usr/local/bin/sb-guard.sh >/dev/null 2>&1" >> /etc/crontabs/root
    fi
    if command -v crontab >/dev/null 2>&1; then
      (crontab -l 2>/dev/null | grep -v 'sb-guard.sh'; echo "*/2 * * * * /usr/local/bin/sb-guard.sh >/dev/null 2>&1") | crontab - 2>/dev/null || true
    fi
  fi
}

service_enable_restart(){
  if has_systemd; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable sing-box >/dev/null 2>&1 || true
    systemctl restart sing-box >/dev/null 2>&1 || true
  elif has_openrc; then
    rc-update add sing-box default >/dev/null 2>&1 || true
    rc-service sing-box restart >/dev/null 2>&1 || rc-service sing-box start >/dev/null 2>&1 || true
  fi
}

service_disable(){
  if has_systemd; then
    systemctl disable --now sing-box >/dev/null 2>&1 || true
  elif has_openrc; then
    rc-service sing-box stop >/dev/null 2>&1 || true
    rc-update del sing-box default >/dev/null 2>&1 || true
  fi
}

# --- 依赖安装 ---
install_pkgs(){
  info "正在检测并安装必要依赖包..."
  case "$PKG_MGR" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      export NEEDRESTART_MODE=a
      export NEEDRESTART_SUSPEND=1
      if [ -f /etc/needrestart/needrestart.conf ]; then
        sed -i "s/#\$nrconf{restart} = 'i';/\$nrconf{restart} = 'a';/g" /etc/needrestart/needrestart.conf 2>/dev/null || true
      fi

      # 检查是否已包含关键依赖 (jq, curl/wget, tar, iptables)
      if command -v jq >/dev/null 2>&1 && (command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1) && command -v iptables >/dev/null 2>&1; then
        ok "关键依赖组件已就绪，跳过包管理器重复更新"
        return 0
      fi

      systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
      rm -f /var/lib/dpkg/lock* /var/lib/apt/lists/lock /var/cache/apt/archives/lock 2>/dev/null || true
      dpkg --configure -a 2>/dev/null || true

      APT_OPTS="-o Acquire::http::Timeout=10 -o Acquire::https::Timeout=10 -o Acquire::Retries=1 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"
      if command -v timeout >/dev/null 2>&1; then
        timeout 35 apt-get update -y $APT_OPTS >/dev/null 2>&1 || true
        timeout 90 apt-get install -y $APT_OPTS bash curl wget tar jq openssl socat lsof net-tools file gzip grep \
          iptables iproute2 nftables ca-certificates coreutils util-linux libcap2-bin procps dnsutils >/dev/null 2>&1 || true
      else
        apt-get update -y $APT_OPTS >/dev/null 2>&1 || true
        apt-get install -y $APT_OPTS bash curl wget tar jq openssl socat lsof net-tools file gzip grep \
          iptables iproute2 nftables ca-certificates coreutils util-linux libcap2-bin procps dnsutils >/dev/null 2>&1 || true
      fi
      ;;
    yum|dnf)
      $PKG_MGR update -y >/dev/null 2>&1
      $PKG_MGR install -y bash curl wget tar jq openssl socat lsof net-tools file gzip grep \
        iptables iproute nftables ca-certificates coreutils util-linux libcap procps bind-utils >/dev/null 2>&1 || true
      ;;
    apk)
      apk add --no-cache bash curl wget tar jq openssl socat lsof net-tools file gzip grep \
        iptables ip6tables nftables iproute2 ca-certificates coreutils util-linux libcap procps bind-tools libc6-compat gcompat >/dev/null 2>&1
      ;;
    *)
      warn "未识别包管理器，跳过依赖自动化安装"
      ;;
  esac
  ok "依赖组件准备就绪"
}

# --- 用户/组管理（最小特权） ---
group_exists(){
  local g="$1"
  if command -v getent >/dev/null 2>&1; then getent group "$g" >/dev/null 2>&1
  else grep -q "^${g}:" /etc/group 2>/dev/null
  fi
}
user_exists(){ id "$1" >/dev/null 2>&1; }

create_user_group(){
  local u="$1" g="$2"
  local nologin_path="/sbin/nologin"
  [[ -x "$nologin_path" ]] || nologin_path="/bin/false"

  if ! group_exists "$g"; then
    if command -v addgroup >/dev/null 2>&1; then addgroup -S "$g" >/dev/null 2>&1 || true
    elif command -v groupadd >/dev/null 2>&1; then groupadd -r "$g" >/dev/null 2>&1 || true
    fi
  fi
  if ! user_exists "$u"; then
    if command -v adduser >/dev/null 2>&1; then adduser -S -G "$g" -s "$nologin_path" "$u" >/dev/null 2>&1 || true
    elif command -v useradd >/dev/null 2>&1; then useradd -r -g "$g" -s "$nologin_path" "$u" >/dev/null 2>&1 || true
    fi
  fi
}

# --- 端口工具 ---
port_in_use() {
  local p="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -lntu 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$"
    return $?
  elif command -v netstat >/dev/null 2>&1; then
    netstat -lntu 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$"
    return $?
  fi
  return 1
}

find_free_base_port() {
  local need="$1"
  local tries=1000
  while (( tries > 0 )); do
    local base=$(( (RANDOM % 35000) + 20000 ))
    (( base + need - 1 > 65000 )) && tries=$((tries-1)) && continue
    local okflag=1
    for ((i=0; i<need; i++)); do
      local cp=$((base + i))
      if port_in_use "$cp"; then okflag=0; break; fi
    done
    if (( okflag == 1 )); then echo "$base"; return 0; fi
    tries=$((tries-1))
  done
  echo "23456"
}

default_iface() {
  local iface=""
  iface="$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  [[ -z "$iface" ]] && iface="eth0"
  echo "$iface"
}

_arch_norm(){
  local a
  a="$(uname -m 2>/dev/null || echo x86_64)"
  case "$a" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armv7) echo "armv7" ;;
    i386|i686) echo "386" ;;
    *) echo "amd64" ;;
  esac
}

# ==============================================================================
# [深度提速] Linux 网络协议栈与 BBR / UDP 巨型缓冲调优
# ==============================================================================
apply_tuning() {
  info "正在应用极速网络内核参数调优 (BBR + 64MB UDP缓冲 + TCP Fast Open + TFO)..."

  # 1. 尝试加载 BBRv3 / BBR 内核模块
  modprobe tcp_bbr3 2>/dev/null || true
  modprobe tcp_bbr 2>/dev/null || true

  local avail_cc target_cc="bbr"
  avail_cc="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || echo "")"
  if echo "$avail_cc" | grep -qw "bbr3"; then
    target_cc="bbr3"
  elif echo "$avail_cc" | grep -qw "bbr"; then
    target_cc="bbr"
  elif echo "$avail_cc" | grep -qw "bbrplus"; then
    target_cc="bbrplus"
  fi

  # 2. 检查内存大小自适应缓冲区 (单位 KB)
  local mem_kb buf_max backlog
  mem_kb="$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
  if [[ "$mem_kb" -ge 2000000 ]]; then
    buf_max=67108864 # 64MB
    backlog=50000
  elif [[ "$mem_kb" -ge 800000 ]]; then
    buf_max=33554432 # 32MB
    backlog=30000
  else
    buf_max=16777216 # 16MB
    backlog=15000
  fi

  # 3. 写入 sysctl 调优配置文件
  mkdir -p /etc/sysctl.d >/dev/null 2>&1 || true
  cat > /etc/sysctl.d/99-singbox-speed.conf <<EOF
# --- QUIC / UDP 巨型缓冲区 (为 Hysteria 2 / TUIC 极速并发拉满) ---
net.core.rmem_max=${buf_max}
net.core.wmem_max=${buf_max}
net.core.rmem_default=2621440
net.core.wmem_default=2621440
net.ipv4.udp_rmem_min=16384
net.ipv4.udp_wmem_min=16384

# --- TCP 极速传输与 BBR / BBRv3 拥塞控制 ---
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=${target_cc}
net.ipv4.tcp_rmem=4096 87380 ${buf_max}
net.ipv4.tcp_wmem=4096 65536 ${buf_max}

# --- 握手与首包加速 (0-RTT TFO / 空闲不降速) ---
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_mtu_probing=1

# --- 连接保活与队列深度优化 ---
net.core.netdev_max_backlog=${backlog}
net.ipv4.tcp_max_syn_backlog=10000
net.ipv4.tcp_fin_timeout=15
net.ipv4.tcp_keepalive_time=300
net.ipv4.tcp_keepalive_intvl=15
net.ipv4.tcp_keepalive_probes=5
fs.file-max=1000000
EOF

  sysctl -p /etc/sysctl.d/99-singbox-speed.conf >/dev/null 2>&1 || true

  # 4. 优化网卡队列深度与卸载
  local IFACE
  IFACE="$(default_iface)"
  ip link set dev "$IFACE" txqueuelen 10000 >/dev/null 2>&1 || true

  # 5. 回读验证 BBR 状态
  local cc
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  if [[ "$cc" =~ ^(bbr|bbr3|bbrplus)$ ]]; then
    ok "BBR 拥塞控制 (${cc}) 与 64MB UDP 巨型缓冲调优已成功激活！"
  else
    warn "当前系统内核暂未直接返回 BBR (当前: ${cc:-未知})，已完成高并发与缓冲区配置"
  fi
}

# ==============================================================================
# [新功能] Reality 伪装域名智能自动测速与优选
# ==============================================================================
test_sni_latency() {
  local target="$1"
  local cost_ms=9999
  if command -v curl >/dev/null 2>&1; then
    local res code t
    res="$(curl --tlsv1.3 --http2 -I -s -o /dev/null -w "%{http_code} %{time_appconnect}" --connect-timeout 2 --max-time 3 "https://${target}" 2>/dev/null || echo "")"
    code="${res%% *}"
    t="${res#* }"
    if [[ -n "$code" && "$code" != "000" && -n "$t" && "$t" != "0.000" && "$t" != "0.000000" ]]; then
      cost_ms="$(awk -v v="$t" 'BEGIN { printf "%.0f", v * 1000 }' 2>/dev/null || echo 9999)"
    else
      # 兼容不支持 --tlsv1.3 参数的旧版 curl
      t="$(curl -o /dev/null -s -w "%{time_appconnect}\n" --connect-timeout 2 --max-time 3 "https://${target}" 2>/dev/null || echo "")"
      if [[ -n "$t" && "$t" != "0.000" && "$t" != "0.000000" ]]; then
        cost_ms="$(awk -v v="$t" 'BEGIN { printf "%.0f", v * 1000 }' 2>/dev/null || echo 9999)"
      fi
    fi
  fi
  echo "$cost_ms"
}

resolve_ip() {
  local h="$1"
  local ip=""
  if [[ "${OUT_MODE:-ipv4}" == "ipv6" ]]; then
    if command -v getent >/dev/null 2>&1; then
      ip="$(getent ahostsv6 "$h" 2>/dev/null | awk '{print $1}' | grep -E ':' | head -n1 || true)"
    fi
    if [[ -z "$ip" ]] && command -v dig >/dev/null 2>&1; then
      ip="$(dig +short AAAA "$h" 2>/dev/null | grep -E ':' | head -n1 || true)"
    fi
  else
    if command -v getent >/dev/null 2>&1; then
      ip="$(getent ahosts "$h" 2>/dev/null | awk '{print $1}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)"
    fi
    if [[ -z "$ip" ]] && command -v dig >/dev/null 2>&1; then
      ip="$(dig +short A "$h" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)"
    fi
    if [[ -z "$ip" ]] && command -v ping >/dev/null 2>&1; then
      ip="$(ping -c 1 -W 1 "$h" 2>/dev/null | grep -oE '\([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\)' | tr -d '()' | head -n1 || true)"
    fi
  fi
  [[ -z "$ip" ]] && ip="$h"
  echo "$ip"
}

select_reality_sni() {
  if [[ "${AUTO_INSTALL:-0}" -eq 1 ]]; then
    if [[ -n "${REALITY_SNI:-}" ]]; then
      REALITY_SNI="$REALITY_SNI"
      REALITY_HS_SERVER="$(resolve_ip "$REALITY_SNI")"
      REALITY_HS_PORT=443
      ok "自动模式使用指定 SNI: ${GREEN}${REALITY_SNI}${PLAIN} (目标: ${REALITY_HS_SERVER})"
      return 0
    fi
    info "自动模式：执行真实伪装候选池智能测速优选..."
    SNI_SEL=1
  else
    echo -e "\n${BLUE}==============================================================${PLAIN}"
    echo -e "${BLUE}          VLESS-Reality 真实伪装域名优选设置                 ${PLAIN}"
    echo -e "${BLUE}==============================================================${PLAIN}"
    echo -e "  ${GREEN}1.${PLAIN} 智能自动测速优选（从苹果/微软/亚马逊等主流 TLS 1.3 目标中选最低延迟）"
    echo -e "  ${GREEN}2.${PLAIN} 手动指定自定义伪装域名"
    read -r -p "请选择伪装策略 [1-2] (默认 1): " SNI_SEL || true
    SNI_SEL="${SNI_SEL:-1}"
  fi

  local BEST_SNI=""
  local BEST_MS=99999

  if [[ "$SNI_SEL" == "2" ]]; then
    read -r -p "请输入自定义 SNI (如 swdist.apple.com): " USER_SNI || true
    if [[ -n "${USER_SNI:-}" ]]; then
      BEST_SNI="$USER_SNI"
    else
      warn "未输入有效域名，自动切换为智能测速优选模式"
      SNI_SEL="1"
    fi
  fi

  if [[ "$SNI_SEL" == "1" ]]; then
    info "正在并发对优质伪装候选池执行 TLS 1.3 握手延迟测速..."
    for host in "${REALITY_SNI_CANDIDATES[@]}"; do
      local ms
      ms="$(test_sni_latency "$host")"
      if [[ "$ms" -lt 9999 ]]; then
        echo -e "  -> ${host}: ${GREEN}${ms} ms${PLAIN}"
        if [[ "$ms" -lt "$BEST_MS" ]]; then
          BEST_MS="$ms"
          BEST_SNI="$host"
        fi
      else
        echo -e "  -> ${host}: ${RED}超时/不可达${PLAIN}"
      fi
    done

    if [[ -z "$BEST_SNI" || "$BEST_MS" -ge 9999 ]]; then
      BEST_SNI="swdist.apple.com"
      warn "自动测速无响应，采用稳定默认候选: ${BEST_SNI}"
    else
      ok "最优伪装域名已选定: ${GREEN}${BEST_SNI}${PLAIN} (延迟: ${BEST_MS} ms)"
    fi
  fi

  REALITY_SNI="$BEST_SNI"
  REALITY_HS_SERVER="$(resolve_ip "$REALITY_SNI")"
  REALITY_HS_PORT=443
  ok "Reality 伪装目标: ${REALITY_SNI} (回落解析IP: ${REALITY_HS_SERVER})"
}

# --- 防火墙放行 ---
fw_allow_ports(){
  local tcp_ports="$1" udp_ports="$2" udp_range="${3:-}"

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    for p in $tcp_ports; do ufw allow "${p}/tcp" >/dev/null 2>&1 || true; done
    for p in $udp_ports; do ufw allow "${p}/udp" >/dev/null 2>&1 || true; done
    if [[ -n "$udp_range" ]]; then
      IFS=',' read -ra UPARTS <<< "$udp_range"
      for part in "${UPARTS[@]}"; do
        part="${part//-/:}"
        ufw allow "${part}/udp" >/dev/null 2>&1 || true
      done
    fi
    ufw reload >/dev/null 2>&1 || true
    ok "已配置 ufw 规则放行端口"
    return 0
  fi

  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    for p in $tcp_ports; do firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1 || true; done
    for p in $udp_ports; do firewall-cmd --permanent --add-port="${p}/udp" >/dev/null 2>&1 || true; done
    if [[ -n "$udp_range" ]]; then
      IFS=',' read -ra UPARTS <<< "$udp_range"
      for part in "${UPARTS[@]}"; do
        part="${part//:/-}"
        firewall-cmd --permanent --add-port="${part}/udp" >/dev/null 2>&1 || true
      done
    fi
    firewall-cmd --reload >/dev/null 2>&1 || true
    ok "已配置 firewalld 规则放行端口"
    return 0
  fi

  if command -v iptables >/dev/null 2>&1; then
    for p in $tcp_ports; do
      iptables -C INPUT -p tcp --dport "$p" -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT 1 -p tcp --dport "$p" -j ACCEPT >/dev/null 2>&1 || true
    done
    for p in $udp_ports; do
      iptables -C INPUT -p udp --dport "$p" -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT 1 -p udp --dport "$p" -j ACCEPT >/dev/null 2>&1 || true
    done
    if [[ -n "$udp_range" ]]; then
      local r_ipt="${udp_range//-/:}"
      if [[ "$r_ipt" == *","* ]]; then
        iptables -C INPUT -p udp -m multiport --dports "$r_ipt" -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT 1 -p udp -m multiport --dports "$r_ipt" -j ACCEPT >/dev/null 2>&1 || true
      else
        iptables -C INPUT -p udp --dport "$r_ipt" -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT 1 -p udp --dport "$r_ipt" -j ACCEPT >/dev/null 2>&1 || true
      fi
    fi

    if command -v ip6tables >/dev/null 2>&1; then
      for p in $tcp_ports; do
        ip6tables -C INPUT -p tcp --dport "$p" -j ACCEPT >/dev/null 2>&1 || ip6tables -I INPUT 1 -p tcp --dport "$p" -j ACCEPT >/dev/null 2>&1 || true
      done
      for p in $udp_ports; do
        ip6tables -C INPUT -p udp --dport "$p" -j ACCEPT >/dev/null 2>&1 || ip6tables -I INPUT 1 -p udp --dport "$p" -j ACCEPT >/dev/null 2>&1 || true
      done
      if [[ -n "$udp_range" ]]; then
        local r6_ipt="${udp_range//-/:}"
        if [[ "$r6_ipt" == *","* ]]; then
          ip6tables -C INPUT -p udp -m multiport --dports "$r6_ipt" -j ACCEPT >/dev/null 2>&1 || ip6tables -I INPUT 1 -p udp -m multiport --dports "$r6_ipt" -j ACCEPT >/dev/null 2>&1 || true
        else
          ip6tables -C INPUT -p udp --dport "$r6_ipt" -j ACCEPT >/dev/null 2>&1 || ip6tables -I INPUT 1 -p udp --dport "$r6_ipt" -j ACCEPT >/dev/null 2>&1 || true
        fi
      fi
    fi
    ok "已配置 iptables 放行端口"
  fi
}

# --- 核心更新 ---
update_core(){
  local SB_ARCH TMP_DIR SB_TAG SB_URL
  SB_ARCH="$(_arch_norm)"
  TMP_DIR="$(mktemp -d)"

  echo -e "${YELLOW}正在获取 Sing-box 官方最新稳定版本号...${PLAIN}"
  SB_TAG="$(curl -s4m8 https://api.github.com/repos/SagerNet/sing-box/releases/latest 2>/dev/null | jq -r .tag_name || true)"
  if [[ -z "${SB_TAG:-}" || "$SB_TAG" == "null" ]]; then
    SB_TAG="$(curl -sI --connect-timeout 6 https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null | grep -i '^location:' | grep -oE 'v[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 || true)"
  fi
  [[ -z "${SB_TAG:-}" ]] && SB_TAG="v1.14.4"

  SB_URL="https://github.com/SagerNet/sing-box/releases/download/${SB_TAG}/sing-box-${SB_TAG#v}-linux-${SB_ARCH}.tar.gz"
  info "正在下载 Sing-box 核心 $SB_TAG ($SB_ARCH)..."
  curl -fsSL --connect-timeout 8 -m 60 "$SB_URL" -o "$TMP_DIR/sb.tar.gz" 2>/dev/null || \
  curl -fsSL --connect-timeout 8 -m 60 "https://hub.gitmirror.com/$SB_URL" -o "$TMP_DIR/sb.tar.gz" 2>/dev/null || \
  curl -fsSL --connect-timeout 8 -m 60 "https://ghproxy.net/$SB_URL" -o "$TMP_DIR/sb.tar.gz" 2>/dev/null || \
  wget -q -T 30 -O "$TMP_DIR/sb.tar.gz" "$SB_URL" || {
    err "下载核心失败，请检查网络！"
    rm -rf "$TMP_DIR"
    return 1
  }

  tar -xzf "$TMP_DIR/sb.tar.gz" -C "$TMP_DIR"
  service_stop
  mv "$TMP_DIR"/sing-box-*/sing-box "$INSTALL_PATH"
  rm -rf "$TMP_DIR"
  chmod +x "$INSTALL_PATH"
  command -v setcap >/dev/null 2>&1 && setcap 'cap_net_bind_service,cap_net_admin=+ep' "$INSTALL_PATH" >/dev/null 2>&1 || true
  service_enable_restart
  ok "Sing-box 核心已成功更新并重启服务！"
}

# --- 卸载逻辑 ---
do_uninstall(){
  info "正在彻底卸载 Sing-box 及全部关联配置与服务..."

  # 🌟 若曾推送到节点管理平台 (cf-node-manager-plus)，在删除本地配置前自动调用 API 注销删除该节点的订阅源
  MGR_CONF="/etc/sing-box/.sb_mgr_conf"
  if [[ -f "$MGR_CONF" ]]; then
    # shellcheck disable=SC1090
    source "$MGR_CONF" 2>/dev/null || true
    if [[ -n "${SAVED_MGR_URL:-}" && -n "${SAVED_MGR_TOKEN:-}" ]]; then
      TAGS_DEL=()
      [[ -n "${SAVED_TAG_MAIN:-}" ]] && TAGS_DEL+=("${SAVED_TAG_MAIN}")
      [[ -n "${SAVED_TAG_ARGO:-}" ]] && TAGS_DEL+=("${SAVED_TAG_ARGO}")
      if [[ ${#TAGS_DEL[@]} -gt 0 ]]; then
        info "正在通知节点管理平台 (${SAVED_MGR_URL}) 注销并清除订阅源: ${TAGS_DEL[*]} ..."
        DEL_PAYLOAD="$(jq -n --argjson tags "$(printf '%s\n' "${TAGS_DEL[@]}" | jq -R . | jq -s .)" --arg token "${SAVED_MGR_TOKEN}" '{tags: $tags, token: $token}')"
        DEL_RESP="$(curl -s -S -X POST "${SAVED_MGR_URL}/api/delete_pushed_nodes" \
          -H "Content-Type: application/json" \
          -H "Authorization: Bearer ${SAVED_MGR_TOKEN}" \
          --connect-timeout 8 --max-time 15 \
          -d "$DEL_PAYLOAD" 2>&1 || true)"
        if echo "$DEL_RESP" | grep -q '"status"[[:space:]]*:[[:space:]]*"success"'; then
          ok "节点管理平台中的关联订阅源已成功注销并清理！"
        else
          warn "向节点管理平台请求删除订阅源时响应: ${DEL_RESP}"
        fi
      fi
    fi
  fi

  service_disable
  
  # 停止并卸载 Cloudflare Argo tunnel 守护进程与 Xray xHTTP 伴侣
  if command -v cloudflared >/dev/null 2>&1; then
    cloudflared service uninstall >/dev/null 2>&1 || true
  fi
  if has_systemd; then
    systemctl stop cloudflared >/dev/null 2>&1 || true
    systemctl disable cloudflared >/dev/null 2>&1 || true
    systemctl stop xray-argo >/dev/null 2>&1 || true
    systemctl disable xray-argo >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/xray-argo.service >/dev/null 2>&1 || true
  elif has_openrc; then
    rc-service cloudflared stop >/dev/null 2>&1 || true
    rc-update del cloudflared default >/dev/null 2>&1 || true
    rc-service xray-argo stop >/dev/null 2>&1 || true
    rc-update del xray-argo default >/dev/null 2>&1 || true
    rm -f /etc/init.d/xray-argo >/dev/null 2>&1 || true
  fi
  pkill -9 -f sing-box >/dev/null 2>&1 || true
  pkill -9 -f cloudflared >/dev/null 2>&1 || true
  pkill -9 -f xray-argo >/dev/null 2>&1 || true
  rm -f /usr/local/bin/xray-argo >/dev/null 2>&1 || true
  rm -f "$CONF_DIR/xray-argo.json" >/dev/null 2>&1 || true

  # 清理端口跳跃 iptables 规则
  if command -v iptables >/dev/null 2>&1; then
    iptables -t nat -D PREROUTING -p udp -j SB_HOP >/dev/null 2>&1 || true
    iptables -t nat -D PREROUTING -j SB_HOP >/dev/null 2>&1 || true
    iptables -t nat -F SB_HOP >/dev/null 2>&1 || true
    iptables -t nat -X SB_HOP >/dev/null 2>&1 || true
  fi
  if command -v ip6tables >/dev/null 2>&1; then
    ip6tables -t nat -D PREROUTING -p udp -j SB_HOP6 >/dev/null 2>&1 || true
    ip6tables -t nat -D PREROUTING -j SB_HOP6 >/dev/null 2>&1 || true
    ip6tables -t nat -F SB_HOP6 >/dev/null 2>&1 || true
    ip6tables -t nat -X SB_HOP6 >/dev/null 2>&1 || true
  fi

  # 清理系统服务与单元
  rm -f /etc/systemd/system/sing-box.service* >/dev/null 2>&1 || true
  rm -rf /etc/systemd/system/sing-box.service.d >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/cloudflared.service* >/dev/null 2>&1 || true
  rm -rf /etc/systemd/system/cloudflared.service.d >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/sb-hop.service* >/dev/null 2>&1 || true
  rm -f /etc/init.d/sing-box /etc/init.d/cloudflared >/dev/null 2>&1 || true

  if has_systemd; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl reset-failed >/dev/null 2>&1 || true
  fi

  # 清除所有二进制、脚本与快捷方式
  # 停止并移除 Argo 分流守护进程 (0-RTT 双协议)
  systemctl stop sb-argo-router >/dev/null 2>&1 || true
  systemctl disable sb-argo-router >/dev/null 2>&1 || true
  rc-service sb-argo-router stop >/dev/null 2>&1 || true
  rc-update del sb-argo-router default >/dev/null 2>&1 || true
  pkill -9 -f "sb-argo-router.py" >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/sb-argo-router.service /etc/init.d/sb-argo-router >/dev/null 2>&1 || true
  rm -f "$ARGO_ROUTER_SCRIPT" "$ARGO_ROUTER_LOG" >/dev/null 2>&1 || true
  rm -f "$HOP_SCRIPT" "$CHECK_SCRIPT" "$ARGO_WATCH_SCRIPT" "$SHORTCUT_BIN" "$INSTALL_PATH" /usr/local/bin/cloudflared /usr/bin/cloudflared /usr/bin/sing-box >/dev/null 2>&1 || true
  
  # 清除配置、证书、状态、日志及临时文件
  rm -rf "$CONF_DIR" /etc/cloudflared /var/log/sing-box* "$ARGO_LOG_FILE" /tmp/sb* /tmp/sing-box* /tmp/cloudflared* >/dev/null 2>&1 || true
  
  # 清理 Crontab 任务
  if command -v crontab >/dev/null 2>&1; then
    crontab -l 2>/dev/null | grep -v 'sing-box' | grep -v 'sb-' | grep -v 'cloudflared' | crontab - 2>/dev/null || true
  fi

  rm -f /etc/sysctl.d/99-singbox-speed.conf >/dev/null 2>&1 || true
  sysctl -p >/dev/null 2>&1 || true
  ok "卸载完成！所有节点服务、证书、配置、二进制及残留已彻底清除。"
}

# --- 端口跳跃范围校验 ---
validate_hop_range(){
  local raw="$1"
  raw="${raw// /}"
  raw="${raw//:/-}"
  [[ -z "$raw" ]] && return 1

  if ! [[ "$raw" =~ ^[0-9,-]+$ ]]; then
    return 1
  fi

  IFS=',' read -ra PARTS <<< "$raw"
  [[ "${#PARTS[@]}" -eq 0 ]] && return 1

  for part in "${PARTS[@]}"; do
    [[ -z "$part" ]] && return 1
    if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      local s="${BASH_REMATCH[1]}"
      local e="${BASH_REMATCH[2]}"
      if [[ "$s" -lt 1 || "$s" -gt 65535 || "$e" -lt 1 || "$e" -gt 65535 || "$s" -gt "$e" ]]; then
        return 1
      fi
    elif [[ "$part" =~ ^[0-9]+$ ]]; then
      if [[ "$part" -lt 1 || "$part" -gt 65535 ]]; then
        return 1
      fi
    else
      return 1
    fi
  done
  echo "$raw"
  return 0
}

# --- 生成快捷管理命令脚本 (sb) ---
generate_shortcut_script(){
  cat > "$SHORTCUT_BIN" <<'EOSB'
#!/usr/bin/env bash
set -u
RED="\033[31m"; GREEN="\033[32m"; YELLOW="\033[33m"; BLUE="\033[36m"; PURPLE="\033[35m"; PLAIN="\033[0m"
STATE="/etc/sing-box/.sb_state"
MIHOMO_FILE="/etc/sing-box/mihomo_proxies.yaml"
MGR_CONF="/etc/sing-box/.sb_mgr_conf"
PENDING_PUSH="/etc/sing-box/.pending_push"
warn(){ echo -e "${YELLOW}[WARN]${PLAIN} $*"; }

if [[ ! -f "$STATE" ]]; then
  echo -e "${RED}[ERR] 未检测到配置，请先运行 install.sh 安装！${PLAIN}"
  exit 1
fi

# shellcheck disable=SC1090
source "$STATE"

# Hysteria2 Brutal带宽(旧state无此变量,给默认1000)
HY2_BW_UP="${SB_HY2_BW_UP:-1000}"
HY2_BW_DOWN="${SB_HY2_BW_DOWN:-1000}"

HOSTS=(); LABELS=()
case "${SB_OUT_MODE:-ipv4}" in
  both)
    [[ -n "${SB_IPV4:-}" ]] && HOSTS+=("$SB_IPV4") && LABELS+=("IPv4")
    [[ -n "${SB_IPV6:-}" ]] && HOSTS+=("$SB_IPV6") && LABELS+=("IPv6")
    ;;
  ipv6)
    [[ -n "${SB_IPV6:-}" ]] && HOSTS+=("$SB_IPV6") && LABELS+=("")
    ;;
  *)
    [[ -n "${SB_IPV4:-}" ]] && HOSTS+=("$SB_IPV4") && LABELS+=("")
    ;;
esac

url_host(){ local h="$1"; [[ "$h" == *:* ]] && echo "[$h]" || echo "$h"; }
urlencode_path(){
  local p="${1:-/argo}"
  p="${p//\//%2F}"
  echo "$p"
}

ARGO_WS_PATH="${SB_ARGO_PATH:-/argo}"
[[ "$ARGO_WS_PATH" != /* ]] && ARGO_WS_PATH="/${ARGO_WS_PATH}"
ARGO_WS_PATH_ENC="$(urlencode_path "$ARGO_WS_PATH")"

# 收集所有协议节点链接 (推送顺序: TUIC 第一, Hysteria2 第二, 其余随后)
MAIN_NODES_LIST=()
for i in "${!HOSTS[@]}"; do
  H="${HOSTS[$i]}"
  UHOST="$(url_host "$H")"
  LABEL="${LABELS[$i]}"
  SUFFIX=""
  [[ -n "$LABEL" ]] && SUFFIX="_${LABEL}"

  # 若配置了合法自有域名证书 (SB_CERT_INSECURE == 0)，则直接以域名作为节点地址，且无需跳过证书验证
  TLS_HOST="$UHOST"
  INSECURE_PARAM="&insecure=1&allowInsecure=1&allow_insecure=1&skip-cert-verify=1"
  if [[ "${SB_CERT_INSECURE:-1}" == "0" && -n "${SB_SNI_HOST:-}" ]]; then
    [[ "$LABEL" != "IPv6" ]] && TLS_HOST="${SB_SNI_HOST}"
    INSECURE_PARAM=""
  fi

  if [[ "${SB_ENABLE_TUIC:-0}" == "1" ]]; then
    PORT="${SB_TUIC_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_TUIC_P6}"
    LINK="tuic://${SB_TUIC_UUID}:${SB_TUIC_PASS}@${TLS_HOST}:${PORT}?congestion_control=bbr&alpn=h3&sni=${SB_SNI_HOST}${INSECURE_PARAM}&version=5&udp_relay_mode=native#TUIC${SUFFIX}"
    MAIN_NODES_LIST+=("$LINK")
  fi

  if [[ "${SB_ENABLE_HY2:-0}" == "1" ]]; then
    PORT="${SB_HY2_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_HY2_P6}"
    HOP_PARAM=""
    HOP_PARAM=""
    [[ -n "${SB_HOP_RANGE:-}" ]] && HOP_PARAM="&ports=${SB_HOP_RANGE}&mport=${SB_HOP_RANGE}"
    LINK="hysteria2://${SB_HY2_PASS}@${TLS_HOST}:${PORT}?sni=${SB_SNI_HOST}&alpn=h3&upmbps=${HY2_BW_UP}&downmbps=${HY2_BW_DOWN}${HOP_PARAM}${INSECURE_PARAM}#Hysteria2${SUFFIX}"
    MAIN_NODES_LIST+=("$LINK")
  fi

  if [[ "${SB_ENABLE_REALITY:-0}" == "1" ]]; then
    PORT="${SB_REALITY_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_REALITY_P6}"
    LINK="vless://${SB_UUID}@${UHOST}:${PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SB_REALITY_SNI}&fp=chrome&pbk=${SB_REALITY_PUB}&sid=${SB_SHORT_ID}&type=tcp&headerType=none#Reality${SUFFIX}"
    MAIN_NODES_LIST+=("$LINK")
  fi

  if [[ "${SB_ENABLE_ANYTLS:-0}" == "1" ]]; then
    PORT="${SB_ANYTLS_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_ANYTLS_P6}"
    LINK="anytls://${SB_ANYTLS_PASS}@${TLS_HOST}:${PORT}?sni=${SB_SNI_HOST}&fp=chrome${INSECURE_PARAM}#AnyTLS${SUFFIX}"
    MAIN_NODES_LIST+=("$LINK")
  fi

  if [[ "${SB_ENABLE_SNELL:-0}" == "1" ]]; then
    PORT="${SB_SNELL_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_SNELL_P6}"
    LINK="snell://${SB_SNELL_PSK}@${UHOST}:${PORT}?version=6&mode=${SB_SNELL_MODE:-default}#Snell${SUFFIX}"
    MAIN_NODES_LIST+=("$LINK")
  fi
done

ARGO_NODE_LINK=""
if [[ -n "${SB_ARGO_DOMAIN:-}" ]]; then
  _ARGO_VPATH="${ARGO_WS_PATH:-/argo}"
  _ARGO_TPATH="${SB_ARGO_TROJAN_PATH:-/trojan}"
  [[ "$_ARGO_TPATH" != /* ]] && _ARGO_TPATH="/$_ARGO_TPATH"
  _ARGO_TPATH_ENC="$(urlencode_path "$_ARGO_TPATH")"
  ARGO_VLESS_LINK="vless://${SB_UUID}@${SB_ARGO_DOMAIN}:443?encryption=none&security=tls&sni=${SB_ARGO_DOMAIN}&fp=chrome&type=ws&host=${SB_ARGO_DOMAIN}&path=${ARGO_WS_PATH_ENC}&ed=2048#Argo-VLESS"
  ARGO_TROJAN_LINK="trojan://${SB_UUID}@${SB_ARGO_DOMAIN}:443?security=tls&sni=${SB_ARGO_DOMAIN}&fp=chrome&type=ws&host=${SB_ARGO_DOMAIN}&path=${_ARGO_TPATH_ENC}&ed=2048#Argo-Trojan"
  ARGO_NODE_LINK="${ARGO_VLESS_LINK}"$'\n'"${ARGO_TROJAN_LINK}"
fi

# 独立函数：推送到节点管理平台 (cf-node-manager-plus)
push_to_manager() {
  echo -e "\n${BLUE}==============================================================${PLAIN}"
  echo -e "${BLUE}        🚀 推送节点到节点管理平台 (cf-node-manager-plus)       ${PLAIN}"
  echo -e "${BLUE}==============================================================${PLAIN}"

  if ! command -v curl >/dev/null 2>&1; then
    echo -e "${RED}[ERR] 系统缺少 curl 工具，无法发起推送！${PLAIN}"
    return 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo -e "${RED}[ERR] 系统缺少 jq 工具，无法生成 JSON 格式！${PLAIN}"
    return 1
  fi

  SAVED_URL=""
  SAVED_TOKEN=""
  SAVED_TAG_M=""
  SAVED_TAG_A=""
  if [[ -f "$MGR_CONF" ]]; then
    # shellcheck disable=SC1090
    source "$MGR_CONF" 2>/dev/null || true
    SAVED_URL="${SAVED_MGR_URL:-}"
    SAVED_TOKEN="${SAVED_MGR_TOKEN:-}"
    SAVED_TAG_M="${SAVED_TAG_MAIN:-}"
    SAVED_TAG_A="${SAVED_TAG_ARGO:-}"
  fi

  if [[ "${AUTO_INSTALL:-0}" -eq 1 || "${UNATTENDED:-0}" -eq 1 ]]; then
    # 非交互式自动模式
    P_URL="${PUSH_URL:-${SAVED_URL:-}}"
    MGR_TOKEN="${PUSH_TOKEN:-${SAVED_TOKEN:-}}"
    if [[ -z "$P_URL" || -z "$MGR_TOKEN" ]]; then
      warn "自动模式下未提供 PUSH_URL 或 PUSH_TOKEN，跳过推送！"
      return 0
    fi
    [[ "$P_URL" != http* ]] && P_URL="http://${P_URL}"
    MGR_URL="${P_URL%/}"

    DEF_TAG_M="${SAVED_TAG_M:-}"
    if [[ -z "$DEF_TAG_M" ]]; then
      HOST_NAME="$(hostname 2>/dev/null || echo "")"
      if [[ -n "$HOST_NAME" && "$HOST_NAME" != "localhost" ]]; then
        DEF_TAG_M="${HOST_NAME}本机"
      else
        DEF_TAG_M="SingBox本机"
      fi
    fi
    TAG_MAIN="${PUSH_TAG_MAIN:-$DEF_TAG_M}"

    TAG_ARGO=""
    if [[ -n "$ARGO_NODE_LINK" ]]; then
      DEF_TAG_A="${SAVED_TAG_A:-${TAG_MAIN%本机}优选}"
      TAG_ARGO="${PUSH_TAG_ARGO:-$DEF_TAG_A}"
    fi
  else
    # 交互式模式
    # 1. 输入面板地址
    if [[ -n "$SAVED_URL" ]]; then
      read -r -p "请输入节点管理面板地址 [默认: ${SAVED_URL}]: " P_URL
      P_URL="${P_URL:-$SAVED_URL}"
    else
      while true; do
        read -r -p "请输入节点管理面板地址 (例如 http://1.2.3.4:5000 或 https://sub.domain.com): " P_URL
        [[ -n "$P_URL" ]] && break
        echo -e "${RED}[!] 地址不能为空，请重新输入！${PLAIN}"
      done
    fi
    [[ "$P_URL" != http* ]] && P_URL="http://${P_URL}"
    MGR_URL="${P_URL%/}"

    # 2. 输入密码或 Token
    if [[ -n "$SAVED_TOKEN" ]]; then
      read -r -p "请输入管理面板密码或 Token (WEB_PASSWORD) [默认: 保留上次配置]: " P_TOKEN
      MGR_TOKEN="${P_TOKEN:-$SAVED_TOKEN}"
    else
      while true; do
        read -r -p "请输入管理面板密码或 Token (WEB_PASSWORD): " P_TOKEN
        [[ -n "$P_TOKEN" ]] && break
        echo -e "${RED}[!] 密码或 Token 不能为空，请重新输入！${PLAIN}"
      done
      MGR_TOKEN="$P_TOKEN"
    fi

    # 3. 输入主节点订阅源名称 (Reality / Hy2 / TUIC 三合一)
    DEF_TAG_M="${SAVED_TAG_M:-}"
    if [[ -z "$DEF_TAG_M" ]]; then
      HOST_NAME="$(hostname 2>/dev/null || echo "")"
      if [[ -n "$HOST_NAME" && "$HOST_NAME" != "localhost" ]]; then
        DEF_TAG_M="${HOST_NAME}本机"
      else
        DEF_TAG_M="SingBox本机"
      fi
    fi
    read -r -p "请输入主节点订阅源名称 (Reality/Hy2/TUIC 三合一) [默认: ${DEF_TAG_M}]: " P_TAG_M
    TAG_MAIN="${P_TAG_M:-$DEF_TAG_M}"

    # 4. 如果有 Argo 节点，输入 Argo 节点订阅源名称 (单独推送)
    TAG_ARGO=""
    if [[ -n "$ARGO_NODE_LINK" ]]; then
      DEF_TAG_A="${SAVED_TAG_A:-${TAG_MAIN%本机}优选}"
      echo -e "${YELLOW}>>> 检测到已启用 Cloudflare Argo 隧道节点！${PLAIN}"
      read -r -p "请输入 Argo 节点独立订阅源名称 [默认: ${DEF_TAG_A}]: " P_TAG_A
      TAG_ARGO="${P_TAG_A:-$DEF_TAG_A}"
    fi
  fi

  echo -e "\n${BLUE}正在连接面板并推送节点...${PLAIN}"

  _post_with_retry() {
    local url="$1" token="$2" payload="$3"
    local attempt=1 max_attempts=3 delay=2 resp=""
    while (( attempt <= max_attempts )); do
      resp="$(curl -s -S -X POST "$url" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${token}" \
        --connect-timeout 10 \
        --max-time 30 \
        -d "$payload" 2>&1 || true)"
      if echo "$resp" | grep -q '"status"[[:space:]]*:[[:space:]]*"success"'; then
        echo "$resp"
        return 0
      fi
      if (( attempt < max_attempts )); then
        sleep "$delay"
        delay=$((delay * 2))
      fi
      attempt=$((attempt + 1))
    done
    echo "$resp"
    return 1
  }

  PUSH_ERR=0
  ARGO_SYNC="false"
  [[ ${#MAIN_NODES_LIST[@]} -eq 0 ]] && ARGO_SYNC="true"

  # 1. 若启用了 Argo 隧道，先推送 Argo 节点 (独立订阅源，默认开启优选)
  if [[ -n "$ARGO_NODE_LINK" ]]; then
    echo -e ">>> [1/2] 正在推送 Argo 隧道节点 (VLESS+Trojan WS 0-RTT) -> 订阅源: [${GREEN}${TAG_ARGO}${PLAIN}] (默认开启优选)..."
    PAYLOAD_A="$(jq -n \
      --arg tag "$TAG_ARGO" \
      --arg nodes "$ARGO_NODE_LINK" \
      --arg token "$MGR_TOKEN" \
      --argjson sync "$ARGO_SYNC" \
      '{tag: $tag, nodes: $nodes, enabled: true, token: $token, replace: true, sync: $sync}')"

    if RESP_A="$(_post_with_retry "${MGR_URL}/api/push_nodes" "$MGR_TOKEN" "$PAYLOAD_A")"; then
      echo -e "${GREEN}[√] Argo 隧道节点推送成功！${PLAIN}"
    else
      echo -e "${RED}[×] Argo 节点推送失败 (已重试 3 次)！${PLAIN}"
      echo -e "${YELLOW}面板响应: ${RESP_A}${PLAIN}"
      PUSH_ERR=1
    fi
    sleep 1
  elif [[ -n "${SAVED_TAG_A:-}" ]]; then
    # 若此前推送过 Argo 订阅源但本次已关闭 Argo，自动清理旧 Argo 订阅源
    echo -e ">>> 检测到 Argo 已关闭，正在清理旧 Argo 订阅源 [${SAVED_TAG_A}]..."
    DEL_A_PAYLOAD="$(jq -n --arg tag "$SAVED_TAG_A" --arg token "$MGR_TOKEN" '{tags: [$tag], token: $token}')"
    curl -s -S -X POST "${MGR_URL}/api/delete_pushed_nodes" \
      -H "Content-Type: application/json" \
      -H "Authorization: Bearer ${MGR_TOKEN}" \
      --connect-timeout 8 --max-time 15 \
      -d "$DEL_A_PAYLOAD" >/dev/null 2>&1 || true
  fi

  # 2. 推送主节点集合 (默认关闭优选，sync: true 触发全量同步)
  if [[ ${#MAIN_NODES_LIST[@]} -gt 0 ]]; then
    MAIN_TEXT="$(printf "%s\n" "${MAIN_NODES_LIST[@]}")"
    echo -e ">>> [2/2] 正在推送主节点集合 -> 订阅源: [${GREEN}${TAG_MAIN}${PLAIN}] (默认关闭优选)..."
    PAYLOAD_M="$(jq -n \
      --arg tag "$TAG_MAIN" \
      --arg nodes "$MAIN_TEXT" \
      --arg token "$MGR_TOKEN" \
      '{tag: $tag, nodes: $nodes, enabled: false, token: $token, replace: true, sync: true}')"

    if RESP_M="$(_post_with_retry "${MGR_URL}/api/push_nodes" "$MGR_TOKEN" "$PAYLOAD_M")"; then
      echo -e "${GREEN}[√] 主节点集合推送成功！共 ${#MAIN_NODES_LIST[@]} 个节点。${PLAIN}"
    else
      echo -e "${RED}[×] 主节点推送失败 (已重试 3 次)！${PLAIN}"
      echo -e "${YELLOW}面板响应: ${RESP_M}${PLAIN}"
      PUSH_ERR=1
    fi
  else
    echo -e "${YELLOW}[!] 未启用主协议节点，跳过主节点推送。${PLAIN}"
  fi

  cat > "$MGR_CONF" <<EOF
SAVED_MGR_URL="${MGR_URL}"
SAVED_MGR_TOKEN="${MGR_TOKEN}"
SAVED_TAG_MAIN="${TAG_MAIN}"
SAVED_TAG_ARGO="${TAG_ARGO}"
EOF
  chmod 600 "$MGR_CONF"

  if [[ $PUSH_ERR -eq 0 ]]; then
    rm -f "$PENDING_PUSH" >/dev/null 2>&1 || true
    echo "[PUSH_META] ok=1 argo_domain=${SB_ARGO_DOMAIN:-} main_count=${#MAIN_NODES_LIST[@]}"
    echo -e "\n${GREEN}==============================================================${PLAIN}"
    echo -e "${GREEN}🎉 节点已成功推送到节点管理平台！${PLAIN}"
    echo -e "管理面板地址: ${BLUE}${MGR_URL}${PLAIN}"
    echo -e "聚合订阅地址: ${BLUE}${MGR_URL}/sub?token=${MGR_TOKEN}${PLAIN}"
    echo -e "${GREEN}==============================================================${PLAIN}\n"
  else
    date +%s > "$PENDING_PUSH" 2>/dev/null || true
    if command -v crontab >/dev/null 2>&1; then
      if ! crontab -l 2>/dev/null | grep -q '\.pending_push'; then
        (crontab -l 2>/dev/null; echo "*/10 * * * * [ -f /etc/sing-box/.pending_push ] && AUTO_INSTALL=1 /usr/local/bin/sb push >/dev/null 2>&1") | crontab - 2>/dev/null || true
      fi
    fi
    echo "[PUSH_META] ok=0 argo_domain=${SB_ARGO_DOMAIN:-} main_count=${#MAIN_NODES_LIST[@]}"
    echo -e "\n${RED}[!] 节点推送未完全成功，已写入待补推队列 (${PENDING_PUSH})，稍后将自动重试！${PLAIN}\n"
    return 1
  fi
}

# 模式分支：如果带 push 参数，则直接进入推送流程
if [[ "${1:-}" == "push" ]]; then
  push_to_manager
  exit 0
fi

# 默认模式：展示所有节点链接与 Mihomo 配置
echo -e "${BLUE}==============================================================${PLAIN}"
echo -e "${BLUE}   Sing-box 极速节点输出 (Reality / Hy2 / TUIC / AnyTLS / Snell) ${PLAIN}"
echo -e "${BLUE}==============================================================${PLAIN}"

for i in "${!HOSTS[@]}"; do
  H="${HOSTS[$i]}"
  UHOST="$(url_host "$H")"
  LABEL="${LABELS[$i]}"
  SUFFIX=""
  [[ -n "$LABEL" ]] && SUFFIX="_${LABEL}"

  echo -e "\n${YELLOW}>>> [节点组${SUFFIX}] 地址: ${H}${PLAIN}"

  if [[ "${SB_ENABLE_REALITY:-0}" == "1" ]]; then
    PORT="${SB_REALITY_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_REALITY_P6}"
    LINK="vless://${SB_UUID}@${UHOST}:${PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SB_REALITY_SNI}&fp=chrome&pbk=${SB_REALITY_PUB}&sid=${SB_SHORT_ID}&type=tcp&headerType=none#Reality${SUFFIX}"
    echo -e "${GREEN}${LINK}${PLAIN}"
  fi

  if [[ "${SB_ENABLE_HY2:-0}" == "1" ]]; then
    PORT="${SB_HY2_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_HY2_P6}"
    HOP_PARAM=""
    HOP_PARAM=""
    [[ -n "${SB_HOP_RANGE:-}" ]] && HOP_PARAM="&ports=${SB_HOP_RANGE}&mport=${SB_HOP_RANGE}"
    TLS_HOST="$UHOST"
    INSECURE_PARAM="&insecure=1&allowInsecure=1&allow_insecure=1&skip-cert-verify=1"
    if [[ "${SB_CERT_INSECURE:-1}" == "0" && -n "${SB_SNI_HOST:-}" ]]; then
      [[ "$LABEL" != "IPv6" ]] && TLS_HOST="${SB_SNI_HOST}"
      INSECURE_PARAM=""
    fi
    LINK="hysteria2://${SB_HY2_PASS}@${TLS_HOST}:${PORT}?sni=${SB_SNI_HOST}&alpn=h3&upmbps=${HY2_BW_UP}&downmbps=${HY2_BW_DOWN}${HOP_PARAM}${INSECURE_PARAM}#Hysteria2${SUFFIX}"
    echo -e "${GREEN}${LINK}${PLAIN}"
  fi

  if [[ "${SB_ENABLE_TUIC:-0}" == "1" ]]; then
    PORT="${SB_TUIC_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_TUIC_P6}"
    TLS_HOST="$UHOST"
    INSECURE_PARAM="&allow_insecure=1&allowInsecure=1&insecure=1&skip-cert-verify=1"
    if [[ "${SB_CERT_INSECURE:-1}" == "0" && -n "${SB_SNI_HOST:-}" ]]; then
      [[ "$LABEL" != "IPv6" ]] && TLS_HOST="${SB_SNI_HOST}"
      INSECURE_PARAM=""
    fi
    LINK="tuic://${SB_TUIC_UUID}:${SB_TUIC_PASS}@${TLS_HOST}:${PORT}?congestion_control=bbr&alpn=h3&sni=${SB_SNI_HOST}${INSECURE_PARAM}&version=5&udp_relay_mode=native#TUIC${SUFFIX}"
    echo -e "${GREEN}${LINK}${PLAIN}"
  fi

  if [[ "${SB_ENABLE_ANYTLS:-0}" == "1" ]]; then
    PORT="${SB_ANYTLS_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_ANYTLS_P6}"
    TLS_HOST="$UHOST"
    INSECURE_PARAM="&insecure=1&allowInsecure=1&allow_insecure=1&skip-cert-verify=1"
    if [[ "${SB_CERT_INSECURE:-1}" == "0" && -n "${SB_SNI_HOST:-}" ]]; then
      [[ "$LABEL" != "IPv6" ]] && TLS_HOST="${SB_SNI_HOST}"
      INSECURE_PARAM=""
    fi
    LINK="anytls://${SB_ANYTLS_PASS}@${TLS_HOST}:${PORT}?sni=${SB_SNI_HOST}&fp=chrome${INSECURE_PARAM}#AnyTLS${SUFFIX}"
    echo -e "${GREEN}${LINK}${PLAIN}"
  fi

  if [[ "${SB_ENABLE_SNELL:-0}" == "1" ]]; then
    PORT="${SB_SNELL_P4}"
    [[ "$LABEL" == "IPv6" ]] && PORT="${SB_SNELL_P6}"
    LINK="snell://${SB_SNELL_PSK}@${UHOST}:${PORT}?version=6&mode=${SB_SNELL_MODE:-default}#Snell${SUFFIX}"
    echo -e "${GREEN}${LINK}${PLAIN}"
  fi
done

# Argo 隧道节点放最后 (VLESS+Trojan WS 0-RTT)
if [[ -n "${SB_ARGO_DOMAIN:-}" ]]; then
  _ARGO_TPATH="${SB_ARGO_TROJAN_PATH:-/trojan}"
  [[ "$_ARGO_TPATH" != /* ]] && _ARGO_TPATH="/$_ARGO_TPATH"
  _ARGO_TPATH_ENC="$(urlencode_path "$_ARGO_TPATH")"
  LINK_ARGO="vless://${SB_UUID}@${SB_ARGO_DOMAIN}:443?encryption=none&security=tls&sni=${SB_ARGO_DOMAIN}&fp=chrome&type=ws&host=${SB_ARGO_DOMAIN}&path=${ARGO_WS_PATH_ENC}&ed=2048#Argo-VLESS"
  echo -e "${GREEN}${LINK_ARGO}${PLAIN}"
  LINK_ARGO_TROJAN="trojan://${SB_UUID}@${SB_ARGO_DOMAIN}:443?security=tls&sni=${SB_ARGO_DOMAIN}&fp=chrome&type=ws&host=${SB_ARGO_DOMAIN}&path=${_ARGO_TPATH_ENC}&ed=2048#Argo-Trojan"
  echo -e "${GREEN}${LINK_ARGO_TROJAN}${PLAIN}"
fi

# 生成并打印 Mihomo Proxies YAML
{
  echo "proxies:"
  for i in "${!HOSTS[@]}"; do
    H="${HOSTS[$i]}"
    LABEL="${LABELS[$i]}"
    SUFFIX=""
    [[ -n "$LABEL" ]] && SUFFIX="_${LABEL}"

    TLS_YAML_HOST="$H"
    SKIP_CERT_YAML="true"
    if [[ "${SB_CERT_INSECURE:-1}" == "0" && -n "${SB_SNI_HOST:-}" ]]; then
      [[ "$LABEL" != "IPv6" ]] && TLS_YAML_HOST="${SB_SNI_HOST}"
      SKIP_CERT_YAML="false"
    fi

    if [[ "${SB_ENABLE_REALITY:-0}" == "1" ]]; then
      PORT="${SB_REALITY_P4}"
      [[ "$LABEL" == "IPv6" ]] && PORT="${SB_REALITY_P6}"
      cat <<YAML
  - name: "Reality${SUFFIX}"
    type: vless
    server: "${H}"
    port: ${PORT}
    uuid: "${SB_UUID}"
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: "${SB_REALITY_SNI}"
    client-fingerprint: chrome
    reality-opts:
      public-key: "${SB_REALITY_PUB}"
      short-id: "${SB_SHORT_ID}"
YAML
    fi

    if [[ "${SB_ENABLE_HY2:-0}" == "1" ]]; then
      PORT="${SB_HY2_P4}"
      [[ "$LABEL" == "IPv6" ]] && PORT="${SB_HY2_P6}"
      cat <<YAML
  - name: "Hysteria2${SUFFIX}"
    type: hysteria2
    server: "${TLS_YAML_HOST}"
    port: ${PORT}
    password: "${SB_HY2_PASS}"
    sni: "${SB_SNI_HOST}"
    alpn: [h3]
    up-speed: ${HY2_BW_UP}
    down-speed: ${HY2_BW_DOWN}
    skip-cert-verify: ${SKIP_CERT_YAML}
$([[ -n "${SB_HOP_RANGE:-}" ]] && echo "    ports: \"${SB_HOP_RANGE}\"")
YAML
    fi

    if [[ "${SB_ENABLE_TUIC:-0}" == "1" ]]; then
      PORT="${SB_TUIC_P4}"
      [[ "$LABEL" == "IPv6" ]] && PORT="${SB_TUIC_P6}"
      cat <<YAML
  - name: "TUIC${SUFFIX}"
    type: tuic
    server: "${TLS_YAML_HOST}"
    port: ${PORT}
    uuid: "${SB_TUIC_UUID}"
    password: "${SB_TUIC_PASS}"
    version: 5
    alpn: [h3]
    sni: "${SB_SNI_HOST}"
    skip-cert-verify: ${SKIP_CERT_YAML}
    congestion-controller: bbr
    reduce-rtt: true
YAML
    fi

    if [[ "${SB_ENABLE_ANYTLS:-0}" == "1" ]]; then
      PORT="${SB_ANYTLS_P4}"
      [[ "$LABEL" == "IPv6" ]] && PORT="${SB_ANYTLS_P6}"
      cat <<YAML
  - name: "AnyTLS${SUFFIX}"
    type: anytls
    server: "${TLS_YAML_HOST}"
    port: ${PORT}
    password: "${SB_ANYTLS_PASS}"
    client-fingerprint: chrome
    sni: "${SB_SNI_HOST}"
    skip-cert-verify: ${SKIP_CERT_YAML}
    udp: true
YAML
    fi

    if [[ "${SB_ENABLE_SNELL:-0}" == "1" ]]; then
      PORT="${SB_SNELL_P4}"
      [[ "$LABEL" == "IPv6" ]] && PORT="${SB_SNELL_P6}"
      cat <<YAML
  - name: "Snell${SUFFIX}"
    type: snell
    server: "${H}"
    port: ${PORT}
    psk: "${SB_SNELL_PSK}"
    version: 6
    mode: "${SB_SNELL_MODE:-default}"
    udp: true
YAML
    fi
  done

  # Argo 放在最后 (VLESS+Trojan WS 0-RTT)
  if [[ -n "$SB_ARGO_DOMAIN" ]]; then
    _YAML_TPATH="$SB_ARGO_TROJAN_PATH"
    [[ "$_YAML_TPATH" != /* ]] && _YAML_TPATH="/$_YAML_TPATH"
    cat <<YAML
  - name: "Argo-VLESS"
    type: vless
    server: "$SB_ARGO_DOMAIN"
    port: 443
    uuid: "$SB_UUID"
    udp: true
    tls: true
    servername: "$SB_ARGO_DOMAIN"
    client-fingerprint: chrome
    network: ws
    ws-opts:
      path: "$ARGO_WS_PATH"
      max-early-data: 2048
      early-data-header-name: Sec-WebSocket-Protocol
      headers:
        Host: "$SB_ARGO_DOMAIN"
  - name: "Argo-Trojan"
    type: trojan
    server: "$SB_ARGO_DOMAIN"
    port: 443
    password: "$SB_UUID"
    udp: true
    tls: true
    servername: "$SB_ARGO_DOMAIN"
    client-fingerprint: chrome
    network: ws
    ws-opts:
      path: "$_YAML_TPATH"
      max-early-data: 2048
      early-data-header-name: Sec-WebSocket-Protocol
      headers:
        Host: "$SB_ARGO_DOMAIN"
YAML
  fi
} > "$MIHOMO_FILE"

echo -e "\n${BLUE}==============================================================${PLAIN}"
echo -e "${YELLOW}>>> Mihomo / Clash Meta 格式配置已保存至: ${MIHOMO_FILE}${PLAIN}"
echo -e "${BLUE}==============================================================${PLAIN}"
cat "$MIHOMO_FILE"

echo -e "\n${BLUE}==============================================================${PLAIN}"
echo -e ">>> 随时输入 ${GREEN}sb${PLAIN} 查看所有节点，输入 ${GREEN}sb push${PLAIN} 推送节点至管理平台！"
echo -e "${BLUE}==============================================================${PLAIN}\n"
EOSB
  chmod +x "$SHORTCUT_BIN"
}

# --- 独立管理 Hysteria 2 端口跳跃 ---
manage_port_hop(){
  if [[ ! -f "$CONF_DIR/config.json" || ! -f "$STATE_FILE" ]]; then
    warn "未检测到已安装配置，请先运行安装！"
    exit 1
  fi

  # shellcheck disable=SC1090
  source "$STATE_FILE"

  if [[ "${SB_ENABLE_HY2:-0}" -ne 1 ]]; then
    warn "当前配置未启用 Hysteria 2 协议，无法配置端口跳跃！"
    exit 1
  fi

  echo -e "\n${BLUE}==============================================================${PLAIN}"
  echo -e "${BLUE}          配置 / 修改 Hysteria 2 UDP 端口跳跃范围             ${PLAIN}"
  echo -e "${BLUE}==============================================================${PLAIN}"
  echo -e "Hysteria 2 主监听端口: ${GREEN}${SB_HY2_P4:-未分配}${PLAIN} $([[ "${SB_OUT_MODE:-}" == "both" ]] && echo "(IPv6: ${SB_HY2_P6:-未分配})")"
  if [[ -n "${SB_HOP_RANGE:-}" ]]; then
    echo -e "当前跳跃端口范围: ${GREEN}${SB_HOP_RANGE}${PLAIN}"
  else
    echo -e "当前跳跃端口范围: ${YELLOW}未配置 (未开启端口跳跃)${PLAIN}"
  fi
  echo -e "--------------------------------------------------------------"
  echo -e "提示："
  echo -e "  - 输入新范围，例如：${GREEN}30000-32000${PLAIN} 或 ${GREEN}1000-2000,3000,4000${PLAIN}"
  echo -e "  - 输入 ${YELLOW}0${PLAIN} 或 ${YELLOW}disable${PLAIN} 可关闭并清除端口跳跃"
  echo -e "  - 直接回车保留现有配置"
  echo -e "--------------------------------------------------------------"
  read -r -p "请输入新的端口跳跃范围: " NEW_HOP_INPUT || true

  NEW_HOP_INPUT="${NEW_HOP_INPUT// /}"

  if [[ -z "$NEW_HOP_INPUT" ]]; then
    info "已保留当前配置，未做修改。"
    exit 0
  fi

  local NEW_HOP_RANGE=""
  if [[ "$NEW_HOP_INPUT" == "0" || "$NEW_HOP_INPUT" =~ ^[Dd]isable$ ]]; then
    NEW_HOP_RANGE=""
    ok "已选择关闭端口跳跃"
  else
    NEW_HOP_RANGE="$(validate_hop_range "$NEW_HOP_INPUT" || true)"
    if [[ -z "$NEW_HOP_RANGE" ]]; then
      err "输入的端口跳跃范围格式无效！示例：30000-32000 或 1000-2000,3000,4000"
      exit 1
    fi
  fi

  # 更新 STATE_FILE
  if grep -q "^SB_HOP_RANGE=" "$STATE_FILE"; then
    sed -i "s/^SB_HOP_RANGE=.*/SB_HOP_RANGE=\"$NEW_HOP_RANGE\"/g" "$STATE_FILE"
  else
    echo "SB_HOP_RANGE=\"$NEW_HOP_RANGE\"" >> "$STATE_FILE"
  fi

  # 放行防火墙端口
  if [[ -n "$NEW_HOP_RANGE" ]]; then
    fw_allow_ports "" "" "$NEW_HOP_RANGE"
  fi

  # 立即执行端口跳跃挂载或清理
  /usr/local/bin/sb-hop.sh >/dev/null 2>&1 || true

  # 重新生成 sb 查看命令脚本 (同步更新链接中的 ports/mport 及 mihomo yaml)
  generate_shortcut_script

  ok "Hysteria 2 端口跳跃范围已成功更新！"
  [[ -n "$NEW_HOP_RANGE" ]] && ok "新跳跃范围: ${GREEN}${NEW_HOP_RANGE}${PLAIN}" || ok "端口跳跃已关闭"
  echo -e ">>> 正在展示最新节点链接及 Mihomo 格式配置...\n"
  if [[ -x "$SHORTCUT_BIN" ]]; then
    "$SHORTCUT_BIN"
  fi
}

# ==============================================================================
# [主菜单系统]
# ==============================================================================
if [[ "${AUTO_INSTALL:-0}" == "1" || "${1:-}" == "--auto" || "${1:-}" == "auto" ]]; then
  info "检测到集群管理/无人值守部署模式 (AUTO_INSTALL=1)，跳过主菜单交互并按指定参数自动配置..."
elif [[ -z "${1:-}" ]]; then
  clear
  echo -e "${BLUE}==============================================================${PLAIN}"
  echo -e "${BLUE}   Sing-box 现代极速终极版 v7.0 (VLESS-Reality / Hy2 / TUIC v5) ${PLAIN}"
  echo -e "${BLUE}==============================================================${PLAIN}"
  echo -e "  ${GREEN}1.${PLAIN} 全新安装 / 重新配置 (交互式定制三大协议与极速调优)"
  echo -e "  ${GREEN}2.${PLAIN} 查看所有节点链接与配置 (sb 快捷命令)"
  echo -e "  ${GREEN}3.${PLAIN} 推送节点至节点管理平台 (cf-node-manager-plus)"
  echo -e "  ${GREEN}4.${PLAIN} 智能测速并更换 Reality 伪装域名"
  echo -e "  ${GREEN}5.${PLAIN} 配置 / 修改 Hysteria 2 端口跳跃范围"
  echo -e "  ${GREEN}6.${PLAIN} 一键更新 Sing-box 核心至最新稳定版"
  echo -e "  ${GREEN}7.${PLAIN} 彻底卸载脚本及所有服务"
  echo -e "  ${GREEN}0.${PLAIN} 退出"
  echo -e "${BLUE}==============================================================${PLAIN}"
  read -r -p "请输入选择 [0-7] (默认 1): " MENU_SEL
  MENU_SEL="${MENU_SEL:-1}"

  case "$MENU_SEL" in
    2)
      if [[ -x "$SHORTCUT_BIN" ]]; then "$SHORTCUT_BIN"; else warn "未检测到配置，请先运行安装！"; fi
      exit 0
      ;;
    3)
      if [[ -x "$SHORTCUT_BIN" ]]; then "$SHORTCUT_BIN" push; else warn "未检测到配置，请先运行安装！"; fi
      exit 0
      ;;
    4)
      if [[ ! -f "$CONF_DIR/config.json" ]]; then
        warn "未检测到已安装配置，请先进行全新安装！"
        exit 1
      fi
      select_reality_sni
      # 更新已有配置中的 SNI
      if [[ -f "$CONF_DIR/config.json" ]]; then
        tmp_conf="$(mktemp)"
        jq --arg sni "$REALITY_SNI" --arg hs "$REALITY_HS_SERVER" '
          (.inbounds[] | select(.type=="vless" and .tls.reality.enabled==true) | .tls.server_name) = $sni |
          (.inbounds[] | select(.type=="vless" and .tls.reality.enabled==true) | .tls.reality.handshake.server) = $hs
        ' "$CONF_DIR/config.json" > "$tmp_conf" && mv "$tmp_conf" "$CONF_DIR/config.json"
        if [[ -f "$STATE_FILE" ]]; then
          sed -i "s/^SB_REALITY_SNI=.*/SB_REALITY_SNI=\"$REALITY_SNI\"/g" "$STATE_FILE" 2>/dev/null || true
          sed -i "s/^SB_REALITY_HS=.*/SB_REALITY_HS=\"$REALITY_HS_SERVER\"/g" "$STATE_FILE" 2>/dev/null || true
        fi
        service_enable_restart
        ok "Reality 伪装目标已更新并已重启服务！输入 sb 查看最新链接。"
      fi
      exit 0
      ;;
    5) manage_port_hop; exit 0 ;;
    6) update_core; exit 0 ;;
    7) do_uninstall; exit 0 ;;
    0) echo "已退出。"; exit 0 ;;
    1) echo -e "\n${GREEN}开始交互式安装流程...${PLAIN}\n" ;;
    *) err "无效选择"; exit 1 ;;
  esac
elif [[ "${1:-}" == "--uninstall" ]]; then
  do_uninstall; exit 0
elif [[ "${1:-}" == "--refresh-sb" ]]; then
  if [[ ! -f "$STATE_FILE" ]]; then
    err "未检测到配置状态文件 ($STATE_FILE)，无法刷新 sb 命令！"
    exit 1
  fi
  generate_shortcut_script
  ok "快捷管理命令 /usr/local/bin/sb 已刷新至最新版本！"
  exit 0
fi

# 暂存外部传入的环境变量 (自动化部署模式具有最高优先级，防止被旧的 STATE_FILE 覆盖)
_EXT_AUTO_INSTALL="${AUTO_INSTALL:-0}"
_EXT_ARGO_DISABLE="${SB_ARGO_DISABLE:-0}"
_EXT_ARGO_MODE="${SB_ARGO_MODE:-${ARGO_MODE:-}}"
_EXT_ARGO_PROTOCOL="${SB_ARGO_PROTOCOL:-${ARGO_PROTOCOL:-}}"
_EXT_ARGO_TOKEN="${SB_ARGO_TOKEN:-${ARGO_TOKEN:-}}"
_EXT_ARGO_DOMAIN="${SB_ARGO_DOMAIN:-${ARGO_DOMAIN:-}}"
_EXT_ARGO_PATH="${SB_ARGO_PATH:-${ARGO_PATH:-}}"
_EXT_CF_TOKEN="${SB_CF_TOKEN:-${CF_TOKEN:-}}"
_EXT_ACME_MODE="${SB_ACME_MODE:-${ACME_MODE:-}}"
_EXT_REALITY_SNI="${REALITY_SNI:-}"
_EXT_SELF_SNI="${SB_SELF_SNI:-${SELF_SNI:-}}"
_EXT_INPUT_DOMAIN="${INPUT_DOMAIN:-${DOMAIN:-}}"
_EXT_ENABLE_REALITY="${SB_ENABLE_REALITY:-}"
_EXT_ENABLE_HY2="${SB_ENABLE_HY2:-}"
_EXT_ENABLE_TUIC="${SB_ENABLE_TUIC:-}"
_EXT_ENABLE_ANYTLS="${SB_ENABLE_ANYTLS:-}"
_EXT_ENABLE_SNELL="${SB_ENABLE_SNELL:-}"
_EXT_SNELL_MODE="${SB_SNELL_MODE:-}"
_EXT_SNELL_PSK="${SB_SNELL_PSK:-}"
_EXT_ENABLE_WARP="${SB_ENABLE_WARP:-}"
_EXT_WARP_MODE="${SB_WARP_MODE:-}"
_EXT_HOP_RANGE="${SB_HOP_RANGE:-}"
_EXT_OUT_MODE="${SB_OUT_MODE:-${OUT_MODE:-}}"

# 预载历史配置状态 (若存在) 以便在后续流程中无缝复用与继承
if [[ -f "$STATE_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$STATE_FILE" >/dev/null 2>&1 || true
fi

# 若为自动化部署模式，强制以外部传入的参数覆盖旧配置
if [[ "${_EXT_AUTO_INSTALL}" -eq 1 || "${1:-}" == "--auto" || "${1:-}" == "auto" ]]; then
  if [[ "${_EXT_ARGO_DISABLE}" == "1" ]]; then
    SB_ARGO_MODE="off"
    SB_ARGO_TOKEN=""
    SB_ARGO_DOMAIN=""
  else
    [[ -n "$_EXT_ARGO_MODE" ]] && SB_ARGO_MODE="$_EXT_ARGO_MODE"
    [[ -n "$_EXT_ARGO_TOKEN" ]] && SB_ARGO_TOKEN="$_EXT_ARGO_TOKEN"
    [[ -n "$_EXT_ARGO_DOMAIN" ]] && SB_ARGO_DOMAIN="$_EXT_ARGO_DOMAIN"
  fi
  [[ -n "$_EXT_ARGO_PROTOCOL" ]] && SB_ARGO_PROTOCOL="$_EXT_ARGO_PROTOCOL"
  [[ -n "$_EXT_ARGO_PATH" ]] && SB_ARGO_PATH="$_EXT_ARGO_PATH"
  [[ -n "$_EXT_CF_TOKEN" ]] && SB_CF_TOKEN="$_EXT_CF_TOKEN"
  [[ -n "$_EXT_ACME_MODE" ]] && SB_ACME_MODE="$_EXT_ACME_MODE"
  [[ -n "$_EXT_REALITY_SNI" ]] && REALITY_SNI="$_EXT_REALITY_SNI"
  [[ -n "$_EXT_SELF_SNI" ]] && SELF_SNI="$_EXT_SELF_SNI"
  [[ -n "$_EXT_INPUT_DOMAIN" ]] && INPUT_DOMAIN="$_EXT_INPUT_DOMAIN"
  [[ -n "$_EXT_ENABLE_REALITY" ]] && SB_ENABLE_REALITY="$_EXT_ENABLE_REALITY"
  [[ -n "$_EXT_ENABLE_HY2" ]] && SB_ENABLE_HY2="$_EXT_ENABLE_HY2"
  [[ -n "$_EXT_ENABLE_TUIC" ]] && SB_ENABLE_TUIC="$_EXT_ENABLE_TUIC"
  [[ -n "$_EXT_ENABLE_ANYTLS" ]] && SB_ENABLE_ANYTLS="$_EXT_ENABLE_ANYTLS"
  [[ -n "$_EXT_ENABLE_SNELL" ]] && SB_ENABLE_SNELL="$_EXT_ENABLE_SNELL"
  [[ -n "$_EXT_SNELL_MODE" ]] && SB_SNELL_MODE="$_EXT_SNELL_MODE"
  [[ -n "$_EXT_SNELL_PSK" ]] && SB_SNELL_PSK="$_EXT_SNELL_PSK"
  [[ -n "$_EXT_ENABLE_WARP" ]] && SB_ENABLE_WARP="$_EXT_ENABLE_WARP"
  [[ -n "$_EXT_WARP_MODE" ]] && SB_WARP_MODE="$_EXT_WARP_MODE"
  [[ -n "$_EXT_HOP_RANGE" ]] && SB_HOP_RANGE="$_EXT_HOP_RANGE"
  [[ -n "$_EXT_OUT_MODE" ]] && SB_OUT_MODE="$_EXT_OUT_MODE"
fi

# ==============================================================================
# [1/10] 环境初始化
# ==============================================================================
echo -e "${YELLOW}[1/10] 检查并初始化基础运行环境...${PLAIN}"
service_stop
install_pkgs
command -v jq >/dev/null 2>&1 || { err "jq 安装失败，请检查包管理器配置！"; exit 1; }
mkdir -p "$CONF_DIR" "$CERT_DIR" "$WARP_DIR"
chown -R root:root "$CONF_DIR" >/dev/null 2>&1 || true
chmod 755 "$CONF_DIR" "$CERT_DIR" >/dev/null 2>&1 || true

# ==============================================================================
# [2/10] 网络检测与公网 IP 识别
# ==============================================================================
echo -e "${YELLOW}[2/10] 检测服务器网络与 IP 栈...${PLAIN}"
IPV4="$(curl -s4m6 --retry 2 ip.sb 2>/dev/null || curl -s4m6 --retry 2 ifconfig.co 2>/dev/null || true)"
IPV6="$(curl -s6m6 --retry 2 ip.sb 2>/dev/null || curl -s6m6 --retry 2 ifconfig.co 2>/dev/null || true)"

HAS_V4=0; HAS_V6=0
[[ -n "$IPV4" ]] && HAS_V4=1
[[ -n "$IPV6" ]] && HAS_V6=1

if [[ "$HAS_V4" -ne 1 && "$HAS_V6" -ne 1 ]]; then
  err "未能获取公网 IP，请检查 VPS 外网连通性或 DNS！"
  exit 1
fi
echo -e "公网栈识别：IPv4=${GREEN}${IPV4:-无}${PLAIN}  IPv6=${GREEN}${IPV6:-无}${PLAIN}"

IFACE="$(default_iface)"
LOCAL_IPV4="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
LOCAL_IPV6="$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
[[ -z "${LOCAL_IPV4:-}" ]] && LOCAL_IPV4="${IPV4:-}"
[[ -z "${LOCAL_IPV6:-}" ]] && LOCAL_IPV6="${IPV6:-}"

OUT_MODE="ipv4"
if [[ "${AUTO_INSTALL:-0}" -eq 1 ]]; then
  OUT_MODE="${SB_OUT_MODE:-${OUT_MODE:-ipv4}}"
elif [[ "$HAS_V4" -eq 1 && "$HAS_V6" -eq 1 ]]; then
  echo -e "--------------------------------------------------------------"
  echo -e "检测到双栈 VPS，请选择节点输出地址模式："
  echo -e "  1) 仅输出 IPv4 (推荐，最通用兼容)"
  echo -e "  2) 仅输出 IPv6"
  echo -e "  3) 同时输出 IPv4 + IPv6 双独立端口"
  read -r -p "请选择 [1-3] (默认 1): " SEL_OUT || true
  case "${SEL_OUT:-1}" in
    2) OUT_MODE="ipv6" ;;
    3) OUT_MODE="both" ;;
    *) OUT_MODE="ipv4" ;;
  esac
else
  [[ "$HAS_V6" -eq 1 && "$HAS_V4" -ne 1 ]] && OUT_MODE="ipv6"
  [[ "$HAS_V4" -eq 1 && "$HAS_V6" -ne 1 ]] && OUT_MODE="ipv4"
fi
ok "已选定节点网络输出模式：${OUT_MODE}"

# ==============================================================================
# [3/10] 核心协议交互式选择 (Reality / Hy2 / TUIC v5 / AnyTLS / Snell v6)
# ==============================================================================
echo -e "\n${YELLOW}[3/10] 核心协议选择...${PLAIN}"
echo -e "--------------------------------------------------------------"

ENABLE_REALITY=1
ENABLE_HY2=1
ENABLE_TUIC=1
ENABLE_ANYTLS=0
ENABLE_SNELL=0
SNELL_MODE="${SB_SNELL_MODE:-default}"
if [[ "${AUTO_INSTALL:-0}" -eq 1 ]]; then
  ENABLE_REALITY="${SB_ENABLE_REALITY:-1}"
  ENABLE_HY2="${SB_ENABLE_HY2:-1}"
  ENABLE_TUIC="${SB_ENABLE_TUIC:-1}"
  ENABLE_ANYTLS="${SB_ENABLE_ANYTLS:-0}"
  ENABLE_SNELL="${SB_ENABLE_SNELL:-0}"
else
  read -r -p "是否启用 VLESS-Reality (TCP 顶流、免证书、抗封锁) [Y/n] (默认 Y): " ANS_R || true
  [[ "$ANS_R" =~ ^[Nn]$ ]] && ENABLE_REALITY=0

  read -r -p "是否启用 Hysteria 2 (UDP 极速、丢包克星、端口跳跃) [Y/n] (默认 Y): " ANS_H || true
  [[ "$ANS_H" =~ ^[Nn]$ ]] && ENABLE_HY2=0

  read -r -p "是否启用 TUIC v5 (QUIC 低延迟、高速备用栈) [Y/n] (默认 Y): " ANS_T || true
  [[ "$ANS_T" =~ ^[Nn]$ ]] && ENABLE_TUIC=0

  read -r -p "是否启用 AnyTLS (Sing-box 1.12+ 原生抗特征 TLS 协议) [y/N] (默认 N): " ANS_A || true
  [[ "$ANS_A" =~ ^[Yy]$ ]] && ENABLE_ANYTLS=1

  read -r -p "是否启用 Snell v6 (Sing-box 1.14+ 原生支持，适配 Surge/Mihomo) [y/N] (默认 N): " ANS_S || true
  if [[ "$ANS_S" =~ ^[Yy]$ ]]; then
    ENABLE_SNELL=1
    echo -e "请选择 Snell v6 流量整形模式 (mode):"
    echo -e "  1) default (默认推荐)"
    echo -e "  2) unshaped (不整形)"
    echo -e "  3) unsafe-raw (原始模式)"
    read -r -p "请选择 [1-3] (默认 1): " ANS_SM || true
    case "${ANS_SM:-1}" in
      2) SNELL_MODE="unshaped" ;;
      3) SNELL_MODE="unsafe-raw" ;;
      *) SNELL_MODE="default" ;;
    esac
  fi
fi

case "$SNELL_MODE" in
  default|unshaped|unsafe-raw) ;;
  *) SNELL_MODE="default" ;;
esac

if [[ "$ENABLE_REALITY" -eq 0 && "$ENABLE_HY2" -eq 0 && "$ENABLE_TUIC" -eq 0 && "$ENABLE_ANYTLS" -eq 0 && "$ENABLE_SNELL" -eq 0 ]]; then
  warn "未启用任何协议，默认强制启用 VLESS-Reality + Hysteria 2 + TUIC v5！"
  ENABLE_REALITY=1
  ENABLE_HY2=1
  ENABLE_TUIC=1
fi

echo -e "已选定协议组合："
[[ "$ENABLE_REALITY" -eq 1 ]] && echo -e "  - ${GREEN}VLESS-Reality${PLAIN} (TCP)"
[[ "$ENABLE_HY2" -eq 1 ]] && echo -e "  - ${GREEN}Hysteria 2${PLAIN} (UDP)"
[[ "$ENABLE_TUIC" -eq 1 ]] && echo -e "  - ${GREEN}TUIC v5${PLAIN} (UDP)"
[[ "$ENABLE_ANYTLS" -eq 1 ]] && echo -e "  - ${GREEN}AnyTLS${PLAIN} (TCP)"
[[ "$ENABLE_SNELL" -eq 1 ]] && echo -e "  - ${GREEN}Snell v6${PLAIN} (TCP+UDP, mode=${SNELL_MODE})"
echo -e "--------------------------------------------------------------"

# ==============================================================================
# [4/10] 端口与端口跳跃交互配置
# ==============================================================================
echo -e "${YELLOW}[4/10] 端口分配与跳跃设置...${PLAIN}"
PROTO_COUNT=$((ENABLE_REALITY + ENABLE_HY2 + ENABLE_TUIC + ENABLE_ANYTLS + ENABLE_SNELL))
TOTAL_PORTS=$PROTO_COUNT
[[ "$OUT_MODE" == "both" ]] && TOTAL_PORTS=$((PROTO_COUNT * 2))

if [[ "${AUTO_INSTALL:-0}" -eq 1 ]]; then
  # 自动部署模式
  if [[ -n "${PORT_REALITY:-}" || -n "${PORT_HY2:-}" || -n "${PORT_TUIC:-}" || -n "${PORT_ANYTLS:-}" || -n "${PORT_SNELL:-}" ]]; then
    # 直接使用显式指定的端口 (如 NAT 受限端口分配)
    P_REALITY_V4="${PORT_REALITY:-0}"
    P_REALITY_V6="${PORT_REALITY:-0}"
    P_HY2_V4="${PORT_HY2:-0}"
    P_HY2_V6="${PORT_HY2:-0}"
    P_TUIC_V4="${PORT_TUIC:-0}"
    P_TUIC_V6="${PORT_TUIC:-0}"
    P_ANYTLS_V4="${PORT_ANYTLS:-0}"
    P_ANYTLS_V6="${PORT_ANYTLS:-0}"
    P_SNELL_V4="${PORT_SNELL:-0}"
    P_SNELL_V6="${PORT_SNELL:-0}"
    HOP_RANGE="${SB_HOP_RANGE:-${HOP_RANGE:-}}"
  else
    BASE_PORT="${BASE_PORT:-}"
    if [[ -z "${BASE_PORT:-}" ]] || ! [[ "$BASE_PORT" =~ ^[0-9]+$ ]] || [[ "$BASE_PORT" -lt 1024 || "$((BASE_PORT + TOTAL_PORTS))" -gt 65535 ]]; then
      BASE_PORT="$(find_free_base_port "$TOTAL_PORTS")"
    fi
    BASE_V4="$BASE_PORT"
    BASE_V6="$((BASE_V4 + PROTO_COUNT))"
    cur_offset=0
    P_REALITY_V4=0; P_REALITY_V6=0
    P_HY2_V4=0; P_HY2_V6=0
    P_TUIC_V4=0; P_TUIC_V6=0
    P_ANYTLS_V4=0; P_ANYTLS_V6=0
    P_SNELL_V4=0; P_SNELL_V6=0
    if [[ "$ENABLE_REALITY" -eq 1 ]]; then
      P_REALITY_V4=$((BASE_V4 + cur_offset))
      P_REALITY_V6=$((BASE_V6 + cur_offset))
      cur_offset=$((cur_offset + 1))
    fi
    if [[ "$ENABLE_HY2" -eq 1 ]]; then
      P_HY2_V4=$((BASE_V4 + cur_offset))
      P_HY2_V6=$((BASE_V6 + cur_offset))
      cur_offset=$((cur_offset + 1))
    fi
    if [[ "$ENABLE_TUIC" -eq 1 ]]; then
      P_TUIC_V4=$((BASE_V4 + cur_offset))
      P_TUIC_V6=$((BASE_V6 + cur_offset))
      cur_offset=$((cur_offset + 1))
    fi
    if [[ "$ENABLE_ANYTLS" -eq 1 ]]; then
      P_ANYTLS_V4=$((BASE_V4 + cur_offset))
      P_ANYTLS_V6=$((BASE_V6 + cur_offset))
      cur_offset=$((cur_offset + 1))
    fi
    if [[ "$ENABLE_SNELL" -eq 1 ]]; then
      P_SNELL_V4=$((BASE_V4 + cur_offset))
      P_SNELL_V6=$((BASE_V6 + cur_offset))
      cur_offset=$((cur_offset + 1))
    fi
    HOP_RANGE="${SB_HOP_RANGE:-${HOP_RANGE:-30000-32000}}"
  fi
else
  read -r -p "请输入服务起始基础端口 (回车自动随机安全高位端口): " BASE_PORT || true
  if [[ -z "${BASE_PORT:-}" ]] || ! [[ "$BASE_PORT" =~ ^[0-9]+$ ]] || [[ "$BASE_PORT" -lt 1024 || "$((BASE_PORT + TOTAL_PORTS))" -gt 65535 ]]; then
    BASE_PORT="$(find_free_base_port "$TOTAL_PORTS")"
  fi

  BASE_V4="$BASE_PORT"
  BASE_V6="$((BASE_V4 + PROTO_COUNT))"

  # 动态顺序分配端口
  cur_offset=0
  P_REALITY_V4=0; P_REALITY_V6=0
  P_HY2_V4=0; P_HY2_V6=0
  P_TUIC_V4=0; P_TUIC_V6=0
  P_ANYTLS_V4=0; P_ANYTLS_V6=0
  P_SNELL_V4=0; P_SNELL_V6=0

  if [[ "$ENABLE_REALITY" -eq 1 ]]; then
    P_REALITY_V4=$((BASE_V4 + cur_offset))
    P_REALITY_V6=$((BASE_V6 + cur_offset))
    cur_offset=$((cur_offset + 1))
  fi
  if [[ "$ENABLE_HY2" -eq 1 ]]; then
    P_HY2_V4=$((BASE_V4 + cur_offset))
    P_HY2_V6=$((BASE_V6 + cur_offset))
    cur_offset=$((cur_offset + 1))
  fi
  if [[ "$ENABLE_TUIC" -eq 1 ]]; then
    P_TUIC_V4=$((BASE_V4 + cur_offset))
    P_TUIC_V6=$((BASE_V6 + cur_offset))
    cur_offset=$((cur_offset + 1))
  fi
  if [[ "$ENABLE_ANYTLS" -eq 1 ]]; then
    P_ANYTLS_V4=$((BASE_V4 + cur_offset))
    P_ANYTLS_V6=$((BASE_V6 + cur_offset))
    cur_offset=$((cur_offset + 1))
  fi
  if [[ "$ENABLE_SNELL" -eq 1 ]]; then
    P_SNELL_V4=$((BASE_V4 + cur_offset))
    P_SNELL_V6=$((BASE_V6 + cur_offset))
    cur_offset=$((cur_offset + 1))
  fi
fi

echo -e ">>> 端口规划完成:"
[[ "$ENABLE_REALITY" -eq 1 ]] && echo -e "  Reality 端口: ${GREEN}${P_REALITY_V4}${PLAIN} $([[ "$OUT_MODE" == "both" ]] && echo "(v6: ${P_REALITY_V6})")"
[[ "$ENABLE_HY2" -eq 1 ]] && echo -e "  Hy2 端口    : ${GREEN}${P_HY2_V4}${PLAIN} $([[ "$OUT_MODE" == "both" ]] && echo "(v6: ${P_HY2_V6})")"
[[ "$ENABLE_TUIC" -eq 1 ]] && echo -e "  TUIC 端口   : ${GREEN}${P_TUIC_V4}${PLAIN} $([[ "$OUT_MODE" == "both" ]] && echo "(v6: ${P_TUIC_V6})")"
[[ "$ENABLE_ANYTLS" -eq 1 ]] && echo -e "  AnyTLS 端口 : ${GREEN}${P_ANYTLS_V4}${PLAIN} $([[ "$OUT_MODE" == "both" ]] && echo "(v6: ${P_ANYTLS_V6})")"
[[ "$ENABLE_SNELL" -eq 1 ]] && echo -e "  Snell 端口  : ${GREEN}${P_SNELL_V4}${PLAIN} $([[ "$OUT_MODE" == "both" ]] && echo "(v6: ${P_SNELL_V6})")"

# Hysteria 2 端口跳跃交互
HOP_RANGE="${HOP_RANGE:-}"
if [[ "$ENABLE_HY2" -eq 1 && "${AUTO_INSTALL:-0}" -ne 1 ]]; then
  echo -e "--------------------------------------------------------------"
  CUR_HOP="${SB_HOP_RANGE:-}"
  if [[ -n "$CUR_HOP" ]]; then
    echo -e "检测到现有端口跳跃范围: ${GREEN}${CUR_HOP}${PLAIN}"
    read -r -p "是否保留此端口跳跃范围? [Y/n/修改] (直接回车保留当前配置): " ANS_HOP || true
    if [[ "$ANS_HOP" =~ ^[Nn]$ ]]; then
      HOP_RANGE=""
      info "已关闭端口跳跃"
    elif [[ "$ANS_HOP" =~ ^[CcMm]$ ]]; then
      read -r -p "请输入新的端口跳跃范围 (例如 30000-32000 或 1000-2000,3000,4000): " HOP_INPUT || true
      VALID_HOP="$(validate_hop_range "$HOP_INPUT" || true)"
      if [[ -n "$VALID_HOP" ]]; then
        HOP_RANGE="$VALID_HOP"
        ok "端口跳跃已更新为: ${HOP_RANGE}"
      else
        warn "输入格式有误，保留原端口跳跃配置: ${CUR_HOP}"
        HOP_RANGE="$CUR_HOP"
      fi
    else
      HOP_RANGE="$CUR_HOP"
      ok "已保留现有端口跳跃: ${HOP_RANGE}"
    fi
  else
    read -r -p "是否为 Hysteria 2 配置 UDP 端口跳跃? [Y/n] (默认 Y): " ANS_HOP || true
    if [[ "$ANS_HOP" =~ ^[Nn]$ ]]; then
      info "已跳过端口跳跃配置"
    else
      read -r -p "请输入端口跳跃范围 (例如 30000-32000 或 1000-2000,3000,4000) [默认 30000-32000]: " HOP_INPUT || true
      HOP_INPUT="${HOP_INPUT:-30000-32000}"
      VALID_HOP="$(validate_hop_range "$HOP_INPUT" || true)"
      if [[ -n "$VALID_HOP" ]]; then
        HOP_RANGE="$VALID_HOP"
        ok "端口跳跃已设置: ${HOP_RANGE}"
      else
        warn "输入格式有误，本次跳过端口跳跃配置"
      fi
    fi
  fi
fi

# ==============================================================================
# [5/10] Reality 伪装域名与证书处理
# ==============================================================================
echo -e "\n${YELLOW}[5/10] Reality 伪装目标与证书准备...${PLAIN}"
if [[ "$ENABLE_REALITY" -eq 1 ]]; then
  select_reality_sni
fi

CERT_MODE="self"
DOMAIN=""
if [[ -n "${SELF_SNI:-}" ]]; then
  SNI_HOST="$SELF_SNI"
elif [[ "${SB_CERT_INSECURE:-1}" == "1" && -n "${SB_SNI_HOST:-}" ]]; then
  SNI_HOST="$SB_SNI_HOST"
else
  SNI_HOST="${SELF_SNI_CANDIDATES[$((RANDOM % ${#SELF_SNI_CANDIDATES[@]}))]}"
fi
CERT_INSECURE=1
CERT_PATH="$CERT_DIR/cert.pem"
KEY_PATH="$CERT_DIR/key.pem"

# Hy2 / TUIC / AnyTLS 需要 TLS 证书
if [[ "$ENABLE_HY2" -eq 1 || "$ENABLE_TUIC" -eq 1 || "$ENABLE_ANYTLS" -eq 1 ]]; then
  echo -e "--------------------------------------------------------------"
  echo -e "Hysteria 2 / TUIC v5 / AnyTLS 证书模式："
  echo -e "  1. 快速免域名自签证书 (10年有效，随机伪装 SNI=${SNI_HOST}，客户端自动开启跳过证书校验)"
  echo -e "  2. 使用自有域名 (通过 acme.sh 自动申请免费 Let's Encrypt 证书)"
  if [[ "${AUTO_INSTALL:-0}" -eq 1 ]]; then
    ACME_MODE="${SB_ACME_MODE:-${ACME_MODE:-dns}}"
    CF_TOKEN="${SB_CF_TOKEN:-${CF_TOKEN:-}}"
    if [[ -n "${INPUT_DOMAIN:-${DOMAIN:-}}" ]]; then
      DOMAIN="${INPUT_DOMAIN:-$DOMAIN}"
      SNI_HOST="$DOMAIN"
      CERT_INSECURE=0
      CERT_MODE="acme"
      ok "自动模式使用自有域名申请证书: ${DOMAIN} (验证模式: ${ACME_MODE})"
    else
      CERT_MODE="self"
      CERT_INSECURE=1
      info "自动模式未指定域名，默认使用 10 年 ECC 自签证书 (伪装 SNI: ${SNI_HOST})"
    fi
  else
    read -r -p "请选择证书模式 [1-2] (默认 1): " C_SEL || true
    C_SEL="${C_SEL:-1}"

    ACME_MODE="standalone"
    CF_TOKEN=""

    if [[ "$C_SEL" == "2" ]]; then
      read -r -p "请输入你的域名: " INPUT_DOMAIN || true
      if [[ -n "${INPUT_DOMAIN:-}" ]]; then
        DOMAIN="$INPUT_DOMAIN"
        SNI_HOST="$DOMAIN"
        CERT_INSECURE=0
        CERT_MODE="acme"

        echo -e "--------------------------------------------------------------"
        echo -e "请选择 ACME 证书申请验证方式："
        echo -e "  1. Cloudflare DNS-01 验证 (推荐：输入 CF Token，免开 80 端口，不怕 CDN 阻断)"
        echo -e "  2. Standalone HTTP-01 验证 (需 VPS 80 端口可用且域名直接解析到本机 IP)"
        read -r -p "请选择验证方式 [1-2] (默认 1): " ACME_SEL || true
        ACME_SEL="${ACME_SEL:-1}"

        if [[ "$ACME_SEL" == "1" ]]; then
          ACME_MODE="dns"
          # 尝试复用历史 CF Token
          if [[ -f "$STATE_FILE" ]]; then
            source "$STATE_FILE" >/dev/null 2>&1 || true
            CF_TOKEN="${SB_CF_TOKEN:-}"
          fi
          if [[ -n "$CF_TOKEN" ]]; then
            echo -e "检测到历史 Cloudflare Token: ${GREEN}${CF_TOKEN:0:6}******${PLAIN}"
            read -r -p "是否直接复用此 Token? [Y/n] (默认 Y): " REUSE_CF || true
            [[ "$REUSE_CF" =~ ^[Nn]$ ]] && CF_TOKEN=""
          fi
          if [[ -z "$CF_TOKEN" ]]; then
            read -r -p "请输入 Cloudflare API Token (需具备 Zone.DNS 编辑权限): " INPUT_CF_TOKEN || true
            CF_TOKEN="$INPUT_CF_TOKEN"
          fi
          if [[ -z "$CF_TOKEN" ]]; then
            warn "未输入 Cloudflare API Token，已自动切换为 Standalone HTTP-01 验证方式"
            ACME_MODE="standalone"
          fi
        else
          ACME_MODE="standalone"
        fi
      else
        warn "未输入有效域名，自动使用自签证书模式"
      fi
    fi
  fi

  if [[ "$CERT_MODE" == "self" ]]; then
    info "正在生成 10 年有效期 ECC 伪装自签证书 (SNI: ${SNI_HOST})..."
    cat > /tmp/sb_self_ssl.cnf <<EOF
[req]
distinguished_name=req_dn
x509_extensions=v3_req
prompt=no
[req_dn]
C=US
O=${SNI_HOST}
CN=${SNI_HOST}
[v3_req]
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=@alt_names
[alt_names]
DNS.1=${SNI_HOST}
EOF
    openssl req -new -x509 -days 3650 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -keyout "$KEY_PATH" -out "$CERT_PATH" -config /tmp/sb_self_ssl.cnf >/dev/null 2>&1 || true
    rm -f /tmp/sb_self_ssl.cnf
    ok "自签伪装证书生成完成"
  else
    # ACME 模式
    info "准备通过 acme.sh 签发证书 (验证方式: ${ACME_MODE})..."
    mkdir -p ~/.acme.sh/dnsapi 2>/dev/null || true
    if [[ ! -s ~/.acme.sh/acme.sh ]]; then
      curl -s --connect-timeout 8 -m 30 https://get.acme.sh | sh -s email=admin@${DOMAIN} >/dev/null 2>&1 || true
    fi
    # get.acme.sh 在部分机器上预检失败会留下不完整安装(缺 dnsapi/主程序)，直接下主程序兜底
    if [[ ! -s ~/.acme.sh/acme.sh ]]; then
      curl -fsSL -m 60 https://cdn.jsdelivr.net/gh/acmesh-official/acme.sh@master/acme.sh -o ~/.acme.sh/acme.sh >/dev/null 2>&1 && chmod +x ~/.acme.sh/acme.sh || true
    fi
    if [[ -s ~/.acme.sh/acme.sh ]]; then
      ~/.acme.sh/acme.sh --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
    fi
    # DNS-01 必须要有 dns_cf 插件，缺了只会报 Cannot find DNS API hook 然后静默降级自签
    if [[ ! -s ~/.acme.sh/dnsapi/dns_cf.sh ]]; then
      curl -fsSL -m 40 https://cdn.jsdelivr.net/gh/acmesh-official/acme.sh@master/dnsapi/dns_cf.sh -o ~/.acme.sh/dnsapi/dns_cf.sh >/dev/null 2>&1 || true
    fi

    if [[ "${ACME_MODE:-}" == "dns" ]]; then
      export CF_Token="${CF_TOKEN}"
      info "正在通过 Cloudflare DNS-01 API 验证并签发证书..."
      if command -v timeout >/dev/null 2>&1; then
        timeout 60 ~/.acme.sh/acme.sh --issue --dns dns_cf --dnssleep 15 -d "$DOMAIN" --keylength ec-256 --server letsencrypt --force >/dev/null 2>&1 || true
      else
        ~/.acme.sh/acme.sh --issue --dns dns_cf --dnssleep 15 -d "$DOMAIN" --keylength ec-256 --server letsencrypt --force >/dev/null 2>&1 || true
      fi
    else
      info "正在通过 Standalone HTTP-01 独立验证签发证书..."
      # 提前放行 80 端口用于 standalone 验证
      command -v iptables >/dev/null 2>&1 && iptables -I INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1 || true
      command -v ufw >/dev/null 2>&1 && ufw allow 80/tcp >/dev/null 2>&1 || true
      command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --add-port=80/tcp >/dev/null 2>&1 || true
      if command -v timeout >/dev/null 2>&1; then
        timeout 45 ~/.acme.sh/acme.sh --issue -d "$DOMAIN" --standalone --keylength ec-256 --server letsencrypt --force >/dev/null 2>&1 || true
      else
        ~/.acme.sh/acme.sh --issue -d "$DOMAIN" --standalone --keylength ec-256 --server letsencrypt --force >/dev/null 2>&1 || true
      fi
    fi

    if [[ -f ~/.acme.sh/acme.sh ]]; then
      ~/.acme.sh/acme.sh --install-cert -d "$DOMAIN" --ecc \
        --fullchain-file "$CERT_PATH" --key-file "$KEY_PATH" >/dev/null 2>&1 || true
    fi

    # 检测证书是否真正签发成功(必须含申请的域名且是有效x509),不能只看文件存在——
    # acme.sh install-cert失败时旧自签证书还在,会导致误判成功但客户端证书校验失败
    _CERT_OK=0
    if [[ -s "$CERT_PATH" ]] && openssl x509 -in "$CERT_PATH" -noout >/dev/null 2>&1; then
      # 必须含申请的域名,且issuer不是自己(排除自签误判)
      _ISSUER="$(openssl x509 -in "$CERT_PATH" -noout -issuer 2>/dev/null)"
      _SUBJ="$(openssl x509 -in "$CERT_PATH" -noout -subject 2>/dev/null)"
      if openssl x509 -in "$CERT_PATH" -noout -text 2>/dev/null | grep -q "$DOMAIN" \
         && [[ "$_ISSUER" != "$_SUBJ" ]]; then
        _CERT_OK=1
      fi
    fi
    if [[ "$_CERT_OK" -ne 1 ]]; then
      warn "ACME 证书签发未成功（证书缺失或域名不匹配），自动降级为自签证书(链接将开启跳过证书校验)确保节点可用"
      CERT_INSECURE=1
      SNI_HOST="www.bing.com"
      cat > /tmp/sb_self_ssl.cnf <<EOF2
[req]
distinguished_name=req_dn
x509_extensions=v3_req
prompt=no
[req_dn]
CN=${SNI_HOST}
[v3_req]
subjectAltName=DNS:${SNI_HOST}
EOF2
      openssl req -new -x509 -days 3650 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout "$KEY_PATH" -out "$CERT_PATH" -config /tmp/sb_self_ssl.cnf >/dev/null 2>&1 || true
      rm -f /tmp/sb_self_ssl.cnf
    else
      ok "ACME 域名证书申请成功！(${DOMAIN})"
    fi
  fi
  chmod 644 "$CERT_PATH" "$KEY_PATH" >/dev/null 2>&1 || true
fi

# ==============================================================================
# [6/10] Cloudflare WARP 智能分流设置
# ==============================================================================
echo -e "\n${YELLOW}[6/10] Cloudflare WARP 智能分流设置...${PLAIN}"
echo -e "说明：支持 AI/流媒体分流 (ai)、仅 IPv4 出站 (v4)、仅 IPv6 出站 (v6) 或全局 WARP (all)。"
ENABLE_WARP=0
WARP_MODE="${_EXT_WARP_MODE:-${SB_WARP_MODE:-ai}}"
if [[ "${AUTO_INSTALL:-0}" -eq 1 ]]; then
  ENABLE_WARP="${SB_ENABLE_WARP:-${ENABLE_WARP:-0}}"
else
  read -r -p "是否启用 WARP 分流? [y/N] (默认 N): " ANS_WARP || true
  if [[ "$ANS_WARP" =~ ^[Yy]$ ]]; then
    ENABLE_WARP=1
    echo -e "请选择 WARP 接管模式："
    echo -e "  1) ai  - 仅 AI 与流媒体域名走 WARP (默认推荐)"
    echo -e "  2) v4  - 所有 IPv4 出站走 WARP (纯 IPv6 VPS 补全 IPv4 推荐)"
    echo -e "  3) v6  - 所有 IPv6 出站走 WARP"
    echo -e "  4) all - 全局流量走 WARP"
    read -r -p "请选择 [1-4] (默认 1): " ANS_WM || true
    case "${ANS_WM:-1}" in
      2) WARP_MODE="v4" ;;
      3) WARP_MODE="v6" ;;
      4) WARP_MODE="all" ;;
      *) WARP_MODE="ai" ;;
    esac
  fi
fi

case "$WARP_MODE" in
  ai|v4|v6|all) ;;
  *) WARP_MODE="ai" ;;
esac

WARP_CFG_READY=0
WARP_PRIV=""
WARP_PUB="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
WARP_V4="172.16.0.2"
WARP_V6=""
WARP_RESERVED="[0,0,0]"
if [[ "$OUT_MODE" == "ipv6" || "$HAS_V4" -ne 1 ]]; then
  WARP_EP="2606:4700:d0::a29f:c001"
else
  WARP_EP="162.159.192.1"
fi
WARP_EP_PORT=2408

if [[ "$ENABLE_WARP" -eq 1 ]]; then
  info "正在检测/注册 Cloudflare WARP 凭据 (Endpoint: ${WARP_EP}, 模式: ${WARP_MODE})..."
  # 如果已有旧配置则复用
  if [[ -f "$CONF_DIR/warp/warp.json" ]] && jq -e . "$CONF_DIR/warp/warp.json" >/dev/null 2>&1; then
    WARP_PRIV="$(jq -r '.private_key // empty' "$CONF_DIR/warp/warp.json")"
    WARP_V4="$(jq -r '.v4 // "172.16.0.2"' "$CONF_DIR/warp/warp.json")"
    WARP_V6="$(jq -r '.v6 // empty' "$CONF_DIR/warp/warp.json")"
    [[ "$WARP_V6" == "null" ]] && WARP_V6=""
    WARP_RESERVED="$(jq -r '.reserved // "[0,0,0]"' "$CONF_DIR/warp/warp.json")"
    WARP_CFG_READY=1
    ok "检测到现有 WARP 凭据，已直接复用"
  else
    # 尝试直接通过 Cloudflare 官方 API 注册
    TMP_KEY="$(openssl genpkey -algorithm X25519 -outform DER 2>/dev/null | tail -c 32 | base64 2>/dev/null || true)"
    TMP_PUB="$(echo -n "$TMP_KEY" | base64 -d 2>/dev/null | openssl pkey -inform DER -pubout -outform DER 2>/dev/null | tail -c 32 | base64 2>/dev/null || true)"

    if [[ -n "$TMP_KEY" && -n "$TMP_PUB" ]]; then
      REG_RES="$(curl -s -X POST -H 'Content-Type: application/json' -H 'User-Agent: okhttp/3.12.1' \
        -d "{\"key\":\"${TMP_PUB}\",\"install_id\":\"\",\"fcm_token\":\"\",\"tos\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"model\":\"PC\",\"serial_number\":\"\",\"locale\":\"en_US\"}" \
        "https://api.cloudflareclient.com/v0a3371/reg" 2>/dev/null || true)"

      if echo "$REG_RES" | grep -q "config"; then
        WARP_PRIV="$TMP_KEY"
        WARP_V4="$(echo "$REG_RES" | jq -r '.result.config.interface.addresses.v4 // "172.16.0.2"' 2>/dev/null || echo "172.16.0.2")"
        WARP_V6="$(echo "$REG_RES" | jq -r '.result.config.interface.addresses.v6 // empty' 2>/dev/null || echo "")"
        [[ "$WARP_V6" == "null" ]] && WARP_V6=""
        cid="$(echo "$REG_RES" | jq -r '.result.config.client_id // empty' 2>/dev/null || true)"
        if [[ -n "$cid" && "$cid" != "null" ]]; then
          # 解析保留字段
          r1=$(echo "$cid" | base64 -d 2>/dev/null | od -An -tu1 2>/dev/null | awk '{print $1,$2,$3}' || echo "0 0 0")
          WARP_RESERVED="[$(echo $r1 | tr ' ' ',')]"
        fi
        cat > "$CONF_DIR/warp/warp.json" <<EOF
{
  "private_key": "${WARP_PRIV}",
  "v4": "${WARP_V4}",
  "v6": "${WARP_V6}",
  "reserved": "${WARP_RESERVED}"
}
EOF
        WARP_CFG_READY=1
        ok "Cloudflare WARP 官方 API 注册成功！"
      fi
    fi
  fi

  if [[ "$WARP_CFG_READY" -ne 1 ]]; then
    warn "WARP 自动注册未连通 Cloudflare API，已跳过 WARP 分流，所有流量将走 VPS 原生网络"
    ENABLE_WARP=0
  fi
else
  info "已跳过 WARP 智能分流配置，所有流量走 VPS 原生网络"
fi

# ==============================================================================
# [6.5/10] Cloudflare Argo 隧道设置 (固定隧道 / 临时隧道 Quick Tunnel)
# ==============================================================================
echo -e "\n${YELLOW}[6.5/10] Cloudflare Argo 隧道设置 (免开端口 / CDN 穿透)...${PLAIN}"
echo -e "说明：支持固定隧道 (Token+域名) 与临时隧道 (Quick Tunnel 免Token自动生成 trycloudflare.com)。"
ARGO_PORT=10086
ARGO_MODE="${_EXT_ARGO_MODE:-${SB_ARGO_MODE:-}}"
ARGO_PROTOCOL="${_EXT_ARGO_PROTOCOL:-${SB_ARGO_PROTOCOL:-http2}}"
case "$ARGO_PROTOCOL" in
  http2|quic|auto) ;;
  *) ARGO_PROTOCOL="http2" ;;
esac

if [[ "${AUTO_INSTALL:-0}" -eq 1 ]]; then
  if [[ "${_EXT_ARGO_DISABLE:-0}" == "1" || "$ARGO_MODE" == "off" ]]; then
    ARGO_MODE="off"
    ARGO_TOKEN=""
    ARGO_DOMAIN=""
  elif [[ "$ARGO_MODE" == "quick" ]]; then
    ARGO_MODE="quick"
    ARGO_TOKEN=""
    ARGO_DOMAIN=""
  else
    ARGO_TOKEN="${_EXT_ARGO_TOKEN:-${SB_ARGO_TOKEN:-}}"
    ARGO_DOMAIN="${_EXT_ARGO_DOMAIN:-${SB_ARGO_DOMAIN:-}}"
    if [[ -n "$ARGO_TOKEN" && -n "$ARGO_DOMAIN" ]]; then
      ARGO_MODE="fixed"
    elif [[ -z "$ARGO_TOKEN" && "$ARGO_MODE" == "quick" ]]; then
      ARGO_MODE="quick"
    else
      ARGO_MODE="off"
      ARGO_TOKEN=""
      ARGO_DOMAIN=""
    fi
  fi
else
  ARGO_TOKEN=""
  ARGO_DOMAIN=""
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE" >/dev/null 2>&1 || true
    ARGO_TOKEN="${SB_ARGO_TOKEN:-}"
    ARGO_DOMAIN="${SB_ARGO_DOMAIN:-}"
    [[ -z "$ARGO_MODE" ]] && ARGO_MODE="${SB_ARGO_MODE:-}"
    [[ -n "${SB_ARGO_PROTOCOL:-}" ]] && ARGO_PROTOCOL="${SB_ARGO_PROTOCOL}"
  fi
  if [[ "$ARGO_MODE" == "quick" ]] || [[ -n "${ARGO_TOKEN:-}" && -n "${ARGO_DOMAIN:-}" ]]; then
    echo -e "检测到现有 Argo 隧道配置 (模式: ${GREEN}${ARGO_MODE:-fixed}${PLAIN}, 域名: ${GREEN}${ARGO_DOMAIN:-自动生成}${PLAIN}, 协议: ${GREEN}${ARGO_PROTOCOL}${PLAIN})"
    read -r -p "是否保留此 Argo 隧道? [Y/n/修改] (默认 Y): " REUSE_ARGO || true
    if [[ "$REUSE_ARGO" =~ ^[Nn]$ ]]; then
      ARGO_MODE="off"
      ARGO_TOKEN=""
      ARGO_DOMAIN=""
      info "已关闭 Argo 隧道"
    elif [[ "$REUSE_ARGO" =~ ^[CcMm]$ ]]; then
      ARGO_MODE=""
      ARGO_TOKEN=""
      ARGO_DOMAIN=""
    else
      [[ -z "$ARGO_MODE" ]] && ARGO_MODE="fixed"
      ok "已保留现有 Argo 隧道 (${ARGO_MODE})"
    fi
  fi

  if [[ -z "$ARGO_MODE" ]]; then
    echo -e "请选择 Cloudflare Argo 隧道模式："
    echo -e "  1) 固定隧道 (Fixed Tunnel: 需 Token + 绑定域名)"
    echo -e "  2) 临时隧道 (Quick Tunnel: 免 Token/免域名，自动生成 trycloudflare.com)"
    echo -e "  3) 不启用 / 跳过 (默认)"
    read -r -p "请选择 [1-3] (默认 3): " SEL_ARGO || true
    case "${SEL_ARGO:-3}" in
      1)
        read -r -p "请输入 Cloudflare Argo Token: " INPUT_ARGO_TOKEN || true
        read -r -p "请输入绑定的 Argo 域名: " INPUT_ARGO_DOMAIN || true
        ARGO_TOKEN="$INPUT_ARGO_TOKEN"
        ARGO_DOMAIN="$INPUT_ARGO_DOMAIN"
        if [[ -n "$ARGO_TOKEN" && -n "$ARGO_DOMAIN" ]]; then
          ARGO_MODE="fixed"
        else
          warn "Token 或域名为空，已跳过 Argo 隧道"
          ARGO_MODE="off"
          ARGO_TOKEN=""
          ARGO_DOMAIN=""
        fi
        ;;
      2)
        ARGO_MODE="quick"
        ARGO_TOKEN=""
        ARGO_DOMAIN=""
        ;;
      *)
        ARGO_MODE="off"
        ARGO_TOKEN=""
        ARGO_DOMAIN=""
        ;;
    esac
  fi

  if [[ "$ARGO_MODE" == "fixed" || "$ARGO_MODE" == "quick" ]]; then
    echo -e "请选择 cloudflared 传输协议："
    echo -e "  1) http2 (默认推荐，抗 UDP 阻断最稳)"
    echo -e "  2) quic  (UDP 传输，延迟更低)"
    echo -e "  3) auto  (自动协商)"
    read -r -p "请选择 [1-3] (默认 1): " SEL_AP || true
    case "${SEL_AP:-1}" in
      2) ARGO_PROTOCOL="quic" ;;
      3) ARGO_PROTOCOL="auto" ;;
      *) ARGO_PROTOCOL="http2" ;;
    esac
  fi
fi

if [[ -n "${ARGO_TOKEN:-}" ]]; then
  if [[ "$ARGO_TOKEN" =~ eyJ ]]; then
    ARGO_TOKEN="eyJ${ARGO_TOKEN#*eyJ}"
    ARGO_TOKEN=$(echo "$ARGO_TOKEN" | awk '{print $1}' | tr -d '"'\''`;')
  fi
fi

if [[ "$ARGO_MODE" == "fixed" && -n "${ARGO_TOKEN:-}" && -n "${ARGO_DOMAIN:-}" ]] || [[ "$ARGO_MODE" == "quick" ]]; then
  ARGO_TRANSPORT="ws"
  ARGO_PATH="${_EXT_ARGO_PATH:-${SB_ARGO_PATH:-}}"
  if [[ -z "$ARGO_PATH" ]]; then
    ARGO_PATH="/ws-$(openssl rand -hex 4 2>/dev/null || echo "argo")"
  fi
  [[ "$ARGO_PATH" != /* ]] && ARGO_PATH="/$ARGO_PATH"
  # 0-RTT 双协议分流: cloudflared 入口保持 ARGO_PORT, VLESS/Trojan 后端各用独立端口
  ARGO_ROUTER_PORT="${ARGO_PORT}"
  ARGO_VLESS_PORT=$((ARGO_PORT + 1))
  ARGO_TROJAN_PORT=$((ARGO_PORT + 2))
  ARGO_TROJAN_PATH="${SB_ARGO_TROJAN_PATH:-/trojan}"
  [[ "$ARGO_TROJAN_PATH" != /* ]] && ARGO_TROJAN_PATH="/$ARGO_TROJAN_PATH"
  ok "Argo 隧道已配置: 模式 [$ARGO_MODE] | 协议 [$ARGO_PROTOCOL] | 传输 [VLESS+Trojan WS 0-RTT 双路分流]"
  ok "  VLESS-WS 路径 [$ARGO_PATH] | Trojan-WS 路径 [$ARGO_TROJAN_PATH] | 单隧道入口 [$ARGO_ROUTER_PORT]"
else
  ARGO_MODE="off"
  ARGO_TRANSPORT=""
  ARGO_PATH="${SB_ARGO_PATH:-}"
  info "已跳过 Argo 隧道配置"
fi

# ==============================================================================
# [7/10] 安装/更新 Sing-box 核心
# ==============================================================================
echo -e "\n${YELLOW}[7/10] 安装/更新 Sing-box 核心程序...${PLAIN}"
# 每次重装都尝试升级到官方最新版(update_core内部下载失败会return,不破坏旧二进制)
if ! update_core; then
  if [[ -x "$INSTALL_PATH" ]]; then
    warn "Sing-box 最新版更新失败,沿用现有版本继续部署"
  else
    err "Sing-box 未安装且下载失败,无法继续"
    exit 1
  fi
else
  ok "Sing-box 核心已就绪 ($($INSTALL_PATH version 2>/dev/null | head -n1 || echo 'latest'))"
fi

if [[ "$ENABLE_SNELL" -eq 1 ]]; then
  CUR_SB_VER="$(get_sb_version)"
  if [[ -z "$CUR_SB_VER" ]] || ! ver_ge "$CUR_SB_VER" "1.14.0"; then
    warn "Snell v6 需要 Sing-box >= 1.14.0 (当前: ${CUR_SB_VER:-未知})，正在自动升级核心..."
    update_core || true
    CUR_SB_VER="$(get_sb_version)"
    if [[ -z "$CUR_SB_VER" ]] || ! ver_ge "$CUR_SB_VER" "1.14.0"; then
      warn "Sing-box 核心版本仍低于 1.14.0 (${CUR_SB_VER:-未知})，已自动跳过 Snell v6 以确保服务正常启动！"
      ENABLE_SNELL=0
    fi
  fi
fi

# ==============================================================================
# [8/10] 凭证复用与生成主配置文件 config.json
# ==============================================================================
echo -e "${YELLOW}[8/10] 生成 Sing-box 核心极速配置文件 (config.json)...${PLAIN}"

# 凭据复用或生成
UUID=""; TUIC_UUID=""
HY2_PASS=""; TUIC_PASS=""; ANYTLS_PASS=""; SNELL_PSK=""
# Hysteria2 Brutal 带宽上限(Mbps): 服务端按此主动打满; 可用环境变量 SB_HY2_BW_UP/DOWN 覆盖
HY2_BW_UP="${SB_HY2_BW_UP:-1000}"
HY2_BW_DOWN="${SB_HY2_BW_DOWN:-1000}"
R_PRI=""; R_PUB=""; SHORT_ID=""

if [[ -f "$STATE_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$STATE_FILE" >/dev/null 2>&1 || true
  UUID="${SB_UUID:-}"
  TUIC_UUID="${SB_TUIC_UUID:-}"
  HY2_PASS="${SB_HY2_PASS:-}"
  TUIC_PASS="${SB_TUIC_PASS:-}"
  ANYTLS_PASS="${SB_ANYTLS_PASS:-}"
  [[ -z "$SNELL_PSK" ]] && SNELL_PSK="${SB_SNELL_PSK:-}"
  R_PRI="${SB_REALITY_PRI:-}"
  R_PUB="${SB_REALITY_PUB:-}"
  SHORT_ID="${SB_SHORT_ID:-}"
fi

[[ -n "${_EXT_SNELL_PSK:-}" ]] && SNELL_PSK="$_EXT_SNELL_PSK"
[[ -z "$UUID" ]] && UUID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || openssl rand -hex 16)"
[[ -z "$TUIC_UUID" ]] && TUIC_UUID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || openssl rand -hex 16)"
[[ -z "$HY2_PASS" ]] && HY2_PASS="$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 20)"
[[ -z "$TUIC_PASS" ]] && TUIC_PASS="$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 20)"
[[ -z "$ANYTLS_PASS" ]] && ANYTLS_PASS="$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 20)"
if [[ -z "$SNELL_PSK" || "${#SNELL_PSK}" -lt 12 ]]; then
  SNELL_PSK="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)"
fi
[[ -z "$SHORT_ID" ]] && SHORT_ID="$(openssl rand -hex 8)"

if [[ -z "$R_PRI" || -z "$R_PUB" ]]; then
  KEYPAIR="$($INSTALL_PATH generate reality-keypair 2>&1 || true)"
  R_PRI="$(echo "$KEYPAIR" | grep -i "PrivateKey" | awk '{print $2}' || true)"
  R_PUB="$(echo "$KEYPAIR" | grep -i "PublicKey" | awk '{print $2}' || true)"
  if [[ -z "$R_PRI" || -z "$R_PUB" ]]; then
    # 备用匹配
    R_PRI="$(echo "$KEYPAIR" | grep -i "Private" | awk '{print $2}' || true)"
    R_PUB="$(echo "$KEYPAIR" | grep -i "Public" | awk '{print $2}' || true)"
  fi
fi

# 构建 inbounds 数组
INBOUNDS_JSON="[]"

if [[ "$ENABLE_REALITY" -eq 1 ]]; then
  INBOUNDS_JSON="$(echo "$INBOUNDS_JSON" | jq --arg uuid "$UUID" --arg sid "$SHORT_ID" --arg pri "$R_PRI" \
    --arg sni "$REALITY_SNI" --arg hs "$REALITY_HS_SERVER" --argjson hsport "$REALITY_HS_PORT" \
    --argjson p4 "$P_REALITY_V4" --argjson p6 "$P_REALITY_V6" --arg mode "$OUT_MODE" '
    if $mode == "both" then
      . + [
        {
          "type": "vless",
          "tag": "vless-reality-v4",
          "listen": "0.0.0.0",
          "listen_port": $p4,
          "tcp_fast_open": true,
          "users": [{ "uuid": $uuid, "flow": "xtls-rprx-vision" }],
          "tls": {
            "enabled": true,
            "server_name": $sni,
            "reality": {
              "enabled": true,
              "handshake": { "server": $hs, "server_port": $hsport },
              "private_key": $pri,
              "short_id": [$sid]
            }
          }
        },
        {
          "type": "vless",
          "tag": "vless-reality-v6",
          "listen": "::",
          "listen_port": $p6,
          "tcp_fast_open": true,
          "users": [{ "uuid": $uuid, "flow": "xtls-rprx-vision" }],
          "tls": {
            "enabled": true,
            "server_name": $sni,
            "reality": {
              "enabled": true,
              "handshake": { "server": $hs, "server_port": $hsport },
              "private_key": $pri,
              "short_id": [$sid]
            }
          }
        }
      ]
    else
      . + [
        {
          "type": "vless",
          "tag": "vless-reality",
          "listen": (if $mode == "ipv6" then "::" else "0.0.0.0" end),
          "listen_port": $p4,
          "tcp_fast_open": true,
          "users": [{ "uuid": $uuid, "flow": "xtls-rprx-vision" }],
          "tls": {
            "enabled": true,
            "server_name": $sni,
            "reality": {
              "enabled": true,
              "handshake": { "server": $hs, "server_port": $hsport },
              "private_key": $pri,
              "short_id": [$sid]
            }
          }
        }
      ]
    end
  ')"
fi

if [[ "$ENABLE_HY2" -eq 1 ]]; then
  INBOUNDS_JSON="$(echo "$INBOUNDS_JSON" | jq --arg pwd "$HY2_PASS" --arg cert "$CERT_PATH" --arg key "$KEY_PATH" \
    --arg masq "https://${SNI_HOST}" --argjson p4 "$P_HY2_V4" --argjson p6 "$P_HY2_V6" --arg mode "$OUT_MODE" --argjson bwup "$HY2_BW_UP" --argjson bwdown "$HY2_BW_DOWN" '
    if $mode == "both" then
      . + [
        {
          "type": "hysteria2",
          "tag": "hy2-in-v4",
          "listen": "0.0.0.0",
          "listen_port": $p4,
          "users": [{ "password": $pwd }],
          "up_mbps": $bwup, "down_mbps": $bwdown,
          "masquerade": $masq,
          "tls": { "enabled": true, "alpn": ["h3"], "certificate_path": $cert, "key_path": $key }
        },
        {
          "type": "hysteria2",
          "tag": "hy2-in-v6",
          "listen": "::",
          "listen_port": $p6,
          "users": [{ "password": $pwd }],
          "up_mbps": $bwup, "down_mbps": $bwdown,
          "masquerade": $masq,
          "tls": { "enabled": true, "alpn": ["h3"], "certificate_path": $cert, "key_path": $key }
        }
      ]
    else
      . + [
        {
          "type": "hysteria2",
          "tag": "hy2-in",
          "listen": (if $mode == "ipv6" then "::" else "0.0.0.0" end),
          "listen_port": $p4,
          "users": [{ "password": $pwd }],
          "up_mbps": $bwup, "down_mbps": $bwdown,
          "masquerade": $masq,
          "tls": { "enabled": true, "alpn": ["h3"], "certificate_path": $cert, "key_path": $key }
        }
      ]
    end
  ')"
fi

if [[ "$ENABLE_TUIC" -eq 1 ]]; then
  INBOUNDS_JSON="$(echo "$INBOUNDS_JSON" | jq --arg uuid "$TUIC_UUID" --arg pwd "$TUIC_PASS" \
    --arg cert "$CERT_PATH" --arg key "$KEY_PATH" \
    --argjson p4 "$P_TUIC_V4" --argjson p6 "$P_TUIC_V6" --arg mode "$OUT_MODE" '
    if $mode == "both" then
      . + [
        {
          "type": "tuic",
          "tag": "tuic-in-v4",
          "listen": "0.0.0.0",
          "listen_port": $p4,
          "users": [{ "uuid": $uuid, "password": $pwd }],
          "congestion_control": "bbr",
          "auth_timeout": "10s",
          "zero_rtt_handshake": true,
          "tls": { "enabled": true, "alpn": ["h3"], "certificate_path": $cert, "key_path": $key }
        },
        {
          "type": "tuic",
          "tag": "tuic-in-v6",
          "listen": "::",
          "listen_port": $p6,
          "users": [{ "uuid": $uuid, "password": $pwd }],
          "congestion_control": "bbr",
          "auth_timeout": "10s",
          "zero_rtt_handshake": true,
          "tls": { "enabled": true, "alpn": ["h3"], "certificate_path": $cert, "key_path": $key }
        }
      ]
    else
      . + [
        {
          "type": "tuic",
          "tag": "tuic-in",
          "listen": (if $mode == "ipv6" then "::" else "0.0.0.0" end),
          "listen_port": $p4,
          "users": [{ "uuid": $uuid, "password": $pwd }],
          "congestion_control": "bbr",
          "auth_timeout": "10s",
          "zero_rtt_handshake": true,
          "tls": { "enabled": true, "alpn": ["h3"], "certificate_path": $cert, "key_path": $key }
        }
      ]
    end
  ')"
fi

if [[ "$ENABLE_ANYTLS" -eq 1 ]]; then
  INBOUNDS_JSON="$(echo "$INBOUNDS_JSON" | jq --arg pwd "$ANYTLS_PASS" \
    --arg cert "$CERT_PATH" --arg key "$KEY_PATH" \
    --argjson p4 "$P_ANYTLS_V4" --argjson p6 "$P_ANYTLS_V6" --arg mode "$OUT_MODE" '
    if $mode == "both" then
      . + [
        {
          "type": "anytls",
          "tag": "anytls-in-v4",
          "listen": "0.0.0.0",
          "listen_port": $p4,
          "users": [{ "name": "sb", "password": $pwd }],
          "tls": { "enabled": true, "certificate_path": $cert, "key_path": $key }
        },
        {
          "type": "anytls",
          "tag": "anytls-in-v6",
          "listen": "::",
          "listen_port": $p6,
          "users": [{ "name": "sb", "password": $pwd }],
          "tls": { "enabled": true, "certificate_path": $cert, "key_path": $key }
        }
      ]
    else
      . + [
        {
          "type": "anytls",
          "tag": "anytls-in",
          "listen": (if $mode == "ipv6" then "::" else "0.0.0.0" end),
          "listen_port": $p4,
          "users": [{ "name": "sb", "password": $pwd }],
          "tls": { "enabled": true, "certificate_path": $cert, "key_path": $key }
        }
      ]
    end
  ')"
fi

if [[ "$ENABLE_SNELL" -eq 1 ]]; then
  INBOUNDS_JSON="$(echo "$INBOUNDS_JSON" | jq --arg psk "$SNELL_PSK" --arg smode "$SNELL_MODE" \
    --argjson p4 "$P_SNELL_V4" --argjson p6 "$P_SNELL_V6" --arg mode "$OUT_MODE" '
    if $mode == "both" then
      . + [
        {
          "type": "snell",
          "tag": "snell-in-v4",
          "listen": "0.0.0.0",
          "listen_port": $p4,
          "version": 6,
          "psk": $psk,
          "mode": $smode
        },
        {
          "type": "snell",
          "tag": "snell-in-v6",
          "listen": "::",
          "listen_port": $p6,
          "version": 6,
          "psk": $psk,
          "mode": $smode
        }
      ]
    else
      . + [
        {
          "type": "snell",
          "tag": "snell-in",
          "listen": (if $mode == "ipv6" then "::" else "0.0.0.0" end),
          "listen_port": $p4,
          "version": 6,
          "psk": $psk,
          "mode": $smode
        }
      ]
    end
  ')"
fi

# 构建 outbounds 数组 (纯原生直连与用户态 WireGuard，无需创建系统网卡)
OUTBOUNDS_JSON="[]"

if [[ "$OUT_MODE" == "both" ]]; then
  OUTBOUNDS_JSON="$(echo "$OUTBOUNDS_JSON" | jq --arg v4 "$LOCAL_IPV4" --arg v6 "$LOCAL_IPV6" '
    . + [
      { "type": "direct", "tag": "direct-v4", "inet4_bind_address": $v4 },
      { "type": "direct", "tag": "direct-v6", "inet6_bind_address": $v6 },
      { "type": "block", "tag": "block" }
    ]
  ')"
else
  OUTBOUNDS_JSON="$(echo "$OUTBOUNDS_JSON" | jq --arg v4 "$LOCAL_IPV4" --arg v6 "$LOCAL_IPV6" --arg mode "$OUT_MODE" '
    . + [
      {
        "type": "direct",
        "tag": "direct",
        "inet4_bind_address": (if $mode == "ipv4" then $v4 else null end),
        "inet6_bind_address": (if $mode == "ipv6" then $v6 else null end)
      },
      { "type": "block", "tag": "block" }
    ]
  ')"
fi

if [[ "$ENABLE_WARP" -eq 1 && "$WARP_CFG_READY" -eq 1 ]]; then
  OUTBOUNDS_JSON="$(echo "$OUTBOUNDS_JSON" | jq --arg priv "$WARP_PRIV" --arg pub "$WARP_PUB" \
    --arg v4 "$WARP_V4" --arg v6 "$WARP_V6" --arg ep "$WARP_EP" --argjson port "$WARP_EP_PORT" \
    --argjson res "$WARP_RESERVED" '
    . + [
      {
        "type": "wireguard",
        "tag": "warp-out",
        "server": $ep,
        "server_port": $port,
        "local_address": (if $v6 != "" then [($v4 + "/32"), ($v6 + "/128")] else [($v4 + "/32")] end),
        "private_key": $priv,
        "peer_public_key": $pub,
        "reserved": $res
      }
    ]
  ')"
fi

# 构建 route rules
FINAL_OUT="direct"
[[ "$OUT_MODE" == "both" ]] && FINAL_OUT="direct-v4"

RULES_JSON="[]"
if [[ "$ENABLE_WARP" -eq 1 && "$WARP_CFG_READY" -eq 1 ]]; then
  if [[ "$WARP_MODE" == "ai" ]]; then
    WARP_DOMAINS_JSON="$(printf '%s\n' "${WARP_AI_DOMAINS[@]}" | jq -R . | jq -s .)"
    RULES_JSON="$(echo "$RULES_JSON" | jq --argjson doms "$WARP_DOMAINS_JSON" '
      . + [{ "domain_suffix": $doms, "outbound": "warp-out" }]
    ')"
  elif [[ "$WARP_MODE" == "v4" ]]; then
    RULES_JSON="$(echo "$RULES_JSON" | jq --arg final "$FINAL_OUT" '
      . + [
        { "ip_is_private": true, "outbound": $final },
        { "ip_version": 4, "outbound": "warp-out" }
      ]
    ')"
  elif [[ "$WARP_MODE" == "v6" ]]; then
    RULES_JSON="$(echo "$RULES_JSON" | jq --arg final "$FINAL_OUT" '
      . + [
        { "ip_is_private": true, "outbound": $final },
        { "ip_version": 6, "outbound": "warp-out" }
      ]
    ')"
  elif [[ "$WARP_MODE" == "all" ]]; then
    RULES_JSON="$(echo "$RULES_JSON" | jq --arg final "$FINAL_OUT" '
      . + [
        { "ip_is_private": true, "outbound": $final },
        { "network": ["tcp", "udp"], "outbound": "warp-out" }
      ]
    ')"
  fi
fi

if [[ "$OUT_MODE" == "both" && ! ( "$ENABLE_WARP" -eq 1 && "$WARP_CFG_READY" -eq 1 && "$WARP_MODE" == "all" ) ]]; then
  RULES_JSON="$(echo "$RULES_JSON" | jq '
    . + [
      { "inbound": ["vless-reality-v4", "hy2-in-v4", "tuic-in-v4", "anytls-in-v4", "snell-in-v4"], "outbound": "direct-v4" },
      { "inbound": ["vless-reality-v6", "hy2-in-v6", "tuic-in-v6", "anytls-in-v6", "snell-in-v6"], "outbound": "direct-v6" }
    ]
  ')"
fi

if [[ "$ARGO_MODE" == "fixed" || "$ARGO_MODE" == "quick" ]]; then
  _ARGO_VP="${ARGO_VLESS_PORT:-$((ARGO_PORT+1))}"
  _ARGO_TP="${ARGO_TROJAN_PORT:-$((ARGO_PORT+2))}"
  _ARGO_VPATH="${ARGO_PATH:-/argo}"
  _ARGO_TPATH="${ARGO_TROJAN_PATH:-/trojan}"
  INBOUNDS_JSON="$(echo "$INBOUNDS_JSON" | jq --arg uuid "$UUID" --argjson vport "$_ARGO_VP" --argjson tport "$_ARGO_TP" --arg path "$_ARGO_VPATH" --arg tpath "$_ARGO_TPATH" '
    . + [
      {
        "type": "vless",
        "tag": "vless-argo-in",
        "listen": "127.0.0.1",
        "listen_port": $vport,
        "users": [{ "uuid": $uuid }],
        "transport": {
          "type": "ws",
          "path": $path,
          "max_early_data": 2048,
          "early_data_header_name": "Sec-WebSocket-Protocol"
        }
      },
      {
        "type": "trojan",
        "tag": "trojan-argo-in",
        "listen": "127.0.0.1",
        "listen_port": $tport,
        "users": [{ "password": $uuid }],
        "transport": {
          "type": "ws",
          "path": $tpath,
          "max_early_data": 2048,
          "early_data_header_name": "Sec-WebSocket-Protocol"
        }
      }
    ]
  ')"
  RULES_JSON="$(echo "$RULES_JSON" | jq --arg final "$FINAL_OUT" '
    . + [
      { "inbound": ["vless-argo-in", "trojan-argo-in"], "outbound": $final }
    ]
  ')"
fi

DNS_SERVER_IP="1.1.1.1"
DNS_STRATEGY="prefer_ipv4"
if [[ "$HAS_V4" -ne 1 ]]; then
  DNS_SERVER_IP="2606:4700:4700::1111"
  if [[ "$ENABLE_WARP" -eq 1 && "$WARP_CFG_READY" -eq 1 && ( "$WARP_MODE" == "v4" || "$WARP_MODE" == "all" ) ]]; then
    DNS_STRATEGY="prefer_ipv4"
  else
    DNS_STRATEGY="prefer_ipv6"
  fi
fi

# 整合最终配置 (带极速本地内存 DNS 缓存)
FINAL_CONFIG="$(jq -n \
  --argjson inbounds "$INBOUNDS_JSON" \
  --argjson outbounds "$OUTBOUNDS_JSON" \
  --argjson rules "$RULES_JSON" \
  --arg final_out "$FINAL_OUT" \
  --arg dns_ip "$DNS_SERVER_IP" \
  --arg dns_strat "$DNS_STRATEGY" \
  '{
    "log": {
      "level": "warn",
      "timestamp": true
    },
    "dns": {
      "servers": [
        {
          "tag": "dns-remote",
          "type": "tls",
          "server": $dns_ip
        },
        {
          "tag": "dns-direct",
          "type": "udp",
          "server": $dns_ip
        },
        {
          "tag": "dns-local",
          "type": "local"
        }
      ],
      "strategy": $dns_strat
    },
    "inbounds": $inbounds,
    "outbounds": $outbounds,
    "route": {
      "auto_detect_interface": true,
      "default_domain_resolver": "dns-remote",
      "rules": $rules,
      "final": $final_out
    }
  }'
)"

echo "$FINAL_CONFIG" > "$CONF_DIR/config.json"
chown root:root "$CONF_DIR/config.json" >/dev/null 2>&1 || true
chmod 644 "$CONF_DIR/config.json" >/dev/null 2>&1 || true

# 验证生成的 JSON
if ! "$INSTALL_PATH" check -c "$CONF_DIR/config.json"; then
  err "Sing-box 配置文件语法校验失败，请检查配置！"
  exit 1
fi
ok "配置文件 /etc/sing-box/config.json 生成完毕并通过语法校验"

# ==============================================================================
# [9/10] 端口跳跃脚本、防火墙放行与内核提速应用
# ==============================================================================
echo -e "${YELLOW}[9/10] 配置防火墙放行、端口跳跃与内核极速参数...${PLAIN}"

# 生成端口跳跃脚本
cat > "$HOP_SCRIPT" <<'EOF'
#!/usr/bin/env bash
set -u
CONF="/etc/sing-box/.sb_state"
[[ -f "$CONF" ]] && source "$CONF"

HOP="${SB_HOP_RANGE:-}"
P4="${SB_HY2_P4:-0}"
P6="${SB_HY2_P6:-0}"
MODE="${SB_OUT_MODE:-ipv4}"

# 无论开启与否，先清理旧链以保证幂等与规则刷新
if command -v iptables >/dev/null 2>&1; then
  iptables -t nat -D PREROUTING -p udp -j SB_HOP >/dev/null 2>&1 || true
  iptables -t nat -D PREROUTING -j SB_HOP >/dev/null 2>&1 || true
  iptables -t nat -F SB_HOP >/dev/null 2>&1 || true
  iptables -t nat -X SB_HOP >/dev/null 2>&1 || true
fi
if command -v ip6tables >/dev/null 2>&1; then
  ip6tables -t nat -D PREROUTING -p udp -j SB_HOP6 >/dev/null 2>&1 || true
  ip6tables -t nat -D PREROUTING -j SB_HOP6 >/dev/null 2>&1 || true
  ip6tables -t nat -F SB_HOP6 >/dev/null 2>&1 || true
  ip6tables -t nat -X SB_HOP6 >/dev/null 2>&1 || true
fi

[[ -z "$HOP" ]] && exit 0

# IPv4 跳跃端口 NAT REDIRECT
if [[ "$P4" -ne 0 ]] && command -v iptables >/dev/null 2>&1; then
  iptables -t nat -N SB_HOP 2>/dev/null || iptables -t nat -F SB_HOP
  R_IPT="${HOP//-/:}"
  if [[ "$R_IPT" == *","* ]]; then
    iptables -t nat -A SB_HOP -p udp -m multiport --dports "$R_IPT" -j REDIRECT --to-ports "$P4" 2>/dev/null || true
  else
    iptables -t nat -A SB_HOP -p udp --dport "$R_IPT" -j REDIRECT --to-ports "$P4" 2>/dev/null || true
  fi
  iptables -t nat -C PREROUTING -p udp -j SB_HOP 2>/dev/null || iptables -t nat -A PREROUTING -p udp -j SB_HOP 2>/dev/null || true
fi

# IPv6 跳跃端口 NAT REDIRECT (支持 ipv6 单栈及 both 双栈)
if [[ "$P6" -ne 0 && ( "$MODE" == "ipv6" || "$MODE" == "both" ) ]] && command -v ip6tables >/dev/null 2>&1; then
  ip6tables -t nat -N SB_HOP6 2>/dev/null || ip6tables -t nat -F SB_HOP6
  R6_IPT="${HOP//-/:}"
  if [[ "$R6_IPT" == *","* ]]; then
    ip6tables -t nat -A SB_HOP6 -p udp -m multiport --dports "$R6_IPT" -j REDIRECT --to-ports "$P6" 2>/dev/null || true
  else
    ip6tables -t nat -A SB_HOP6 -p udp --dport "$R6_IPT" -j REDIRECT --to-ports "$P6" 2>/dev/null || true
  fi
  ip6tables -t nat -C PREROUTING -p udp -j SB_HOP6 2>/dev/null || ip6tables -t nat -A PREROUTING -p udp -j SB_HOP6 2>/dev/null || true
fi
EOF
chmod +x "$HOP_SCRIPT"

# 放行防火墙端口
TCP_ALLOW=""
UDP_ALLOW=""
[[ "$ENABLE_REALITY" -eq 1 ]] && TCP_ALLOW="${TCP_ALLOW} ${P_REALITY_V4} $([[ "$OUT_MODE" == "both" ]] && echo "$P_REALITY_V6")"
[[ "$ENABLE_HY2" -eq 1 ]] && UDP_ALLOW="${UDP_ALLOW} ${P_HY2_V4} $([[ "$OUT_MODE" == "both" ]] && echo "$P_HY2_V6")"
[[ "$ENABLE_TUIC" -eq 1 ]] && UDP_ALLOW="${UDP_ALLOW} ${P_TUIC_V4} $([[ "$OUT_MODE" == "both" ]] && echo "$P_TUIC_V6")"
[[ "$ENABLE_ANYTLS" -eq 1 ]] && TCP_ALLOW="${TCP_ALLOW} ${P_ANYTLS_V4} $([[ "$OUT_MODE" == "both" ]] && echo "$P_ANYTLS_V6")"
if [[ "$ENABLE_SNELL" -eq 1 ]]; then
  TCP_ALLOW="${TCP_ALLOW} ${P_SNELL_V4} $([[ "$OUT_MODE" == "both" ]] && echo "$P_SNELL_V6")"
  UDP_ALLOW="${UDP_ALLOW} ${P_SNELL_V4} $([[ "$OUT_MODE" == "both" ]] && echo "$P_SNELL_V6")"
fi

fw_allow_ports "$TCP_ALLOW" "$UDP_ALLOW" "$HOP_RANGE"
apply_tuning

# 执行一次端口跳跃挂载
if [[ -n "$HOP_RANGE" ]]; then
  /usr/local/bin/sb-hop.sh >/dev/null 2>&1 || true
fi

# 清理历史遗留的 xray-argo / awg.conf (已精简为纯 Sing-box 架构)
if has_systemd; then
  systemctl stop xray-argo >/dev/null 2>&1 || true
  systemctl disable xray-argo >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/xray-argo.service >/dev/null 2>&1 || true
elif has_openrc; then
  rc-service xray-argo stop >/dev/null 2>&1 || true
  rc-update del xray-argo default >/dev/null 2>&1 || true
  rm -f /etc/init.d/xray-argo >/dev/null 2>&1 || true
fi
pkill -9 -f xray-argo >/dev/null 2>&1 || true
rm -f /usr/local/bin/xray-argo "$CONF_DIR/xray-argo.json" "$CONF_DIR/awg.conf" >/dev/null 2>&1 || true

# 生成 Quick Tunnel 域名变更自动重推守护脚本
cat > "$ARGO_WATCH_SCRIPT" <<'EOWATCH'
#!/usr/bin/env bash
set -u
STATE="/etc/sing-box/.sb_state"
MGR_CONF="/etc/sing-box/.sb_mgr_conf"
LOG_FILE="/var/log/cloudflared-argo.log"

run_watch() {
  [[ -f /tmp/.sb_installing ]] && return 0
  [[ -f "$STATE" ]] || return 0
  # shellcheck disable=SC1090
  source "$STATE" >/dev/null 2>&1 || true
  [[ "${SB_ARGO_MODE:-}" == "quick" ]] || return 0

  local i=0 new_dom=""
  while (( i < 30 )); do
    if [[ -f "$LOG_FILE" ]]; then
      new_dom="$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "$LOG_FILE" 2>/dev/null | tail -n1 | sed 's|https://||' || true)"
      [[ -n "$new_dom" ]] && break
    fi
    sleep 1
    i=$((i + 1))
  done

  [[ -z "$new_dom" ]] && return 0
  if [[ "$new_dom" != "${SB_ARGO_DOMAIN:-}" ]]; then
    if grep -q '^SB_ARGO_DOMAIN=' "$STATE" 2>/dev/null; then
      sed -i "s|^SB_ARGO_DOMAIN=.*|SB_ARGO_DOMAIN=\"${new_dom}\"|" "$STATE"
    else
      echo "SB_ARGO_DOMAIN=\"${new_dom}\"" >> "$STATE"
    fi
    if [[ -f "$MGR_CONF" && -x /usr/local/bin/sb ]]; then
      AUTO_INSTALL=1 /usr/local/bin/sb push >/dev/null 2>&1 || true
    fi
  fi
}

if [[ "${1:-}" == "--bg" ]]; then
  ( sleep 2; run_watch ) >/dev/null 2>&1 &
else
  run_watch
fi
EOWATCH
chmod +x "$ARGO_WATCH_SCRIPT"

# ==============================================================================
# Argo 单隧道双协议分流守护 (0-RTT 全链路): 一条 cloudflared 隧道按 WS 路径分发
# 路径匹配 -> VLESS-WS(10087) / Trojan-WS(10088); 保留 HTTP 头(含 Sec-WebSocket-Protocol=0-RTT)
# ==============================================================================
if [[ "$ARGO_MODE" == "fixed" || "$ARGO_MODE" == "quick" ]]; then
  # 动态定位python3(OpenWrt/Alpine路径各异,不能写死/usr/bin/python3)
  _PY_BIN="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
  if [[ -z "$_PY_BIN" ]]; then
    info "未检测到 Python,正在安装(Argo分流守护依赖)..."
    if command -v apk >/dev/null 2>&1; then
      apk add --no-cache python3 >/dev/null 2>&1 || true
    elif command -v opkg >/dev/null 2>&1; then
      opkg update >/dev/null 2>&1; opkg install python3 >/dev/null 2>&1 || true
    elif command -v apt-get >/dev/null 2>&1; then
      apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq python3 >/dev/null 2>&1 || true
    fi
    _PY_BIN="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || echo '/usr/bin/python3')"
  fi
  _RP="${ARGO_ROUTER_PORT:-$ARGO_PORT}"
  _VP="${ARGO_VLESS_PORT:-$((ARGO_PORT+1))}"
  _TP="${ARGO_TROJAN_PORT:-$((ARGO_PORT+2))}"
  _VPATH="${ARGO_PATH:-/argo}"
  _TPATH="${ARGO_TROJAN_PATH:-/trojan}"
  cat > "$ARGO_ROUTER_SCRIPT" <<'PYEOF'
#!/usr/bin/env python3
# Argo single-tunnel path router: dispatch WS by path to VLESS / Trojan backends.
# Forwards the full HTTP head (includes Sec-WebSocket-Protocol early-data header).
import asyncio, sys
ROUTER_PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 10086
VLESS_PORT  = int(sys.argv[2]) if len(sys.argv) > 2 else 10087
TROJAN_PORT = int(sys.argv[3]) if len(sys.argv) > 3 else 10088
VLESS_PATH  = sys.argv[4] if len(sys.argv) > 4 else "/argo"
TROJAN_PATH = sys.argv[5] if len(sys.argv) > 5 else "/trojan"

async def pipe(r, w):
    try:
        while True:
            data = await r.read(65536)
            if not data:
                break
            w.write(data)
            await w.drain()
    except (ConnectionError, OSError, asyncio.CancelledError):
        pass
    finally:
        try: w.close()
        except Exception: pass

async def handle(cr, cw):
    ur = uw = None
    try:
        head = await asyncio.wait_for(cr.readuntil(b"\r\n\r\n"), timeout=15.0)
        line = head.split(b"\r\n", 1)[0]
        target = None
        if TROJAN_PATH.encode() in line:
            target = TROJAN_PORT
        elif VLESS_PATH.encode() in line:
            target = VLESS_PORT
        if target is None:
            cw.close()
            return
        ur, uw = await asyncio.open_connection("127.0.0.1", target)
        uw.write(head)
        await uw.drain()
        await asyncio.gather(pipe(cr, uw), pipe(ur, cw))
    except (ConnectionError, OSError, asyncio.IncompleteReadError, asyncio.TimeoutError):
        pass
    finally:
        for w in (uw, cw):
            try:
                if w: w.close()
            except Exception: pass

async def main():
    srv = await asyncio.start_server(handle, "127.0.0.1", ROUTER_PORT)
    async with srv:
        await srv.serve_forever()

if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
PYEOF
  chmod +x "$ARGO_ROUTER_SCRIPT"

  #  systemd: 注册 sb-argo-router 服务
  if has_systemd; then
    systemctl stop sb-argo-router >/dev/null 2>&1 || true
    cat > /etc/systemd/system/sb-argo-router.service <<EOF
[Unit]
Description=Sing-box Argo Path Router (VLESS+Trojan 0-RTT)
After=network-online.target sing-box.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=$_PY_BIN "$ARGO_ROUTER_SCRIPT" $_RP $_VP $_TP $_VPATH $_TPATH
Restart=on-failure
RestartSec=3s

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable sb-argo-router >/dev/null 2>&1 || true
    timeout 15 systemctl restart sb-argo-router >/dev/null 2>&1 || true
  elif has_openrc; then
    rc-service sb-argo-router stop >/dev/null 2>&1 || true
    cat > /etc/init.d/sb-argo-router <<EOF
#!/sbin/openrc-run
name="sb-argo-router"
command="$_PY_BIN"
command_args="$ARGO_ROUTER_SCRIPT $_RP $_VP $_TP $_VPATH $_TPATH"
command_background=true
pidfile="/run/sb-argo-router.pid"
depend() { need net; }
EOF
    chmod +x /etc/init.d/sb-argo-router
    rc-update add sb-argo-router default >/dev/null 2>&1 || true
    rc-service sb-argo-router restart >/dev/null 2>&1 || true
  fi
  ok "Argo 单隧道分流守护已启动: 127.0.0.1:$_RP -> [VLESS:$_VP $_VPATH | Trojan:$_TP $_TPATH]"
fi

# 配置与启动 Cloudflare Argo 隧道 (cloudflared)
if [[ "$ARGO_MODE" == "fixed" || "$ARGO_MODE" == "quick" ]]; then
  info "正在配置 Cloudflare Argo 隧道 (模式: ${ARGO_MODE}, 协议: ${ARGO_PROTOCOL})..."
  local_arch="$(_arch_norm)"

  # 每次重装都拉取最新版覆盖(下载失败时保留旧二进制兜底)
  if true; then
    info "正在下载/更新 cloudflared 核心守护程序到最新版..."
    CF_URL="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${local_arch}"
    CF_TMP="/tmp/cloudflared-new-${local_arch}"
    rm -f "$CF_TMP" 2>/dev/null || true
    curl -fsSL --connect-timeout 8 -m 60 "$CF_URL" -o "$CF_TMP" 2>/dev/null || \
    curl -fsSL --connect-timeout 8 -m 60 "https://mirror.ghproxy.com/$CF_URL" -o "$CF_TMP" 2>/dev/null || \
    curl -fsSL --connect-timeout 8 -m 60 "https://ghproxy.net/$CF_URL" -o "$CF_TMP" 2>/dev/null || \
    wget -q -T 30 -O "$CF_TMP" "$CF_URL" || true
    # 校验新二进制可用才覆盖;失败则保留原版兜底
    if [[ -s "$CF_TMP" ]] && chmod +x "$CF_TMP" 2>/dev/null && "$CF_TMP" --version >/dev/null 2>&1; then
      mv -f "$CF_TMP" /usr/local/bin/cloudflared
      ok "cloudflared 已更新: $("/usr/local/bin/cloudflared" --version 2>/dev/null | head -n1)"
    else
      warn "cloudflared 新版下载/校验失败,保留现有版本"
      rm -f "$CF_TMP" 2>/dev/null || true
    fi
  fi

  if ! /usr/local/bin/cloudflared --version >/dev/null 2>&1; then
    warn "cloudflared 守护程序下载或校验失败，Argo 隧道启动暂时受阻，其他协议服务不受影响！"
  else
    ok "cloudflared 核心校验通过 ($(/usr/local/bin/cloudflared --version 2>/dev/null | head -n1))"
    touch /tmp/.sb_installing 2>/dev/null || true
    if [[ "$ARGO_MODE" == "quick" ]]; then
      CF_EXEC_ARGS="--no-autoupdate tunnel --protocol ${ARGO_PROTOCOL} --url http://127.0.0.1:${ARGO_PORT} --logfile ${ARGO_LOG_FILE}"
    else
      CF_EXEC_ARGS="--no-autoupdate tunnel --protocol ${ARGO_PROTOCOL} run --token ${ARGO_TOKEN}"
    fi

    if has_systemd; then
      systemctl stop cloudflared >/dev/null 2>&1 || true
      rm -rf /etc/systemd/system/cloudflared.service.d 2>/dev/null || true
      cat > /etc/systemd/system/cloudflared.service <<EOF
[Unit]
Description=Cloudflare Tunnel Agent (cloudflared)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
TimeoutStartSec=15
ExecStartPre=/bin/sh -c ': > ${ARGO_LOG_FILE}'
ExecStart=/usr/local/bin/cloudflared ${CF_EXEC_ARGS}
ExecStartPost=-${ARGO_WATCH_SCRIPT} --bg
Restart=always
RestartSec=5s
KillMode=mixed

[Install]
WantedBy=multi-user.target
EOF
      systemctl daemon-reload >/dev/null 2>&1 || true
      systemctl enable cloudflared >/dev/null 2>&1 || true
      timeout 15 systemctl restart cloudflared >/dev/null 2>&1 || true
      sleep 2
      if systemctl is-active cloudflared >/dev/null 2>&1 || pgrep -f cloudflared >/dev/null 2>&1; then
        ok "Cloudflare Argo 隧道守护进程已配置启动并正常在线！"
      else
        warn "Cloudflare Argo 守护进程未进入 active 状态，可能 Token 权限异常或边缘握手失败:"
        systemctl status cloudflared --no-pager 2>&1 | head -n 12 || true
      fi
    elif has_openrc; then
      rc-service cloudflared stop >/dev/null 2>&1 || true
      cat > /etc/init.d/cloudflared <<EOF
#!/sbin/openrc-run
name="cloudflared"
command="/usr/local/bin/cloudflared"
command_args="${CF_EXEC_ARGS}"
command_background=true
pidfile="/run/cloudflared.pid"
start_pre() {
  : > ${ARGO_LOG_FILE}
}
start_post() {
  ${ARGO_WATCH_SCRIPT} --bg >/dev/null 2>&1 || true
}
depend() { need net; }
EOF
      chmod +x /etc/init.d/cloudflared
      rc-update add cloudflared default >/dev/null 2>&1 || true
      rc-service cloudflared restart >/dev/null 2>&1 || true
      sleep 2
      if pgrep -f cloudflared >/dev/null 2>&1; then
        ok "Cloudflare Argo 隧道守护进程 (OpenRC) 已配置启动并正常在线！"
      else
        warn "Cloudflare Argo 守护进程 (OpenRC) 启动异常"
      fi
    fi

    if [[ "$ARGO_MODE" == "quick" ]]; then
      info "正在等待 Quick Tunnel 分配临时域名 (*.trycloudflare.com)..."
      _qt_i=0
      while (( _qt_i < 25 )); do
        if [[ -f "$ARGO_LOG_FILE" ]]; then
          _qt_dom="$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "$ARGO_LOG_FILE" 2>/dev/null | tail -n1 | sed 's|https://||' || true)"
          if [[ -n "$_qt_dom" ]]; then
            ARGO_DOMAIN="$_qt_dom"
            break
          fi
        fi
        sleep 1
        _qt_i=$((_qt_i + 1))
      done
      if [[ -n "${ARGO_DOMAIN:-}" ]]; then
        ok "Quick Tunnel 临时域名获取成功: ${ARGO_DOMAIN}"
      else
        warn "暂未从日志提取到 trycloudflare.com 域名，后台守护脚本将在就绪后自动更新并重推"
      fi
    fi
    rm -f /tmp/.sb_installing 2>/dev/null || true
  fi
else
  # 未配置或已关闭 Argo 隧道，停止 cloudflared
  if has_systemd; then
    systemctl stop cloudflared >/dev/null 2>&1 || true
    systemctl disable cloudflared >/dev/null 2>&1 || true
  elif has_openrc; then
    rc-service cloudflared stop >/dev/null 2>&1 || true
    rc-update del cloudflared default >/dev/null 2>&1 || true
  fi
  pkill -9 -f cloudflared >/dev/null 2>&1 || true
fi

# 保存状态文件
cat > "$STATE_FILE" <<EOF
SB_OUT_MODE="${OUT_MODE}"
SB_IPV4="${IPV4}"
SB_IPV6="${IPV6}"
SB_UUID="${UUID}"
SB_TUIC_UUID="${TUIC_UUID}"
SB_HY2_PASS="${HY2_PASS}"
SB_HY2_BW_UP="${HY2_BW_UP}"
SB_HY2_BW_DOWN="${HY2_BW_DOWN}"
SB_TUIC_PASS="${TUIC_PASS}"
SB_ANYTLS_PASS="${ANYTLS_PASS}"
SB_SNELL_PSK="${SNELL_PSK}"
SB_SNELL_MODE="${SNELL_MODE}"
SB_REALITY_PRI="${R_PRI}"
SB_REALITY_PUB="${R_PUB}"
SB_SHORT_ID="${SHORT_ID}"
SB_REALITY_SNI="${REALITY_SNI}"
SB_REALITY_HS="${REALITY_HS_SERVER}"
SB_SNI_HOST="${SNI_HOST}"
SB_CERT_INSECURE="${CERT_INSECURE}"
SB_ENABLE_REALITY="${ENABLE_REALITY}"
SB_ENABLE_HY2="${ENABLE_HY2}"
SB_ENABLE_TUIC="${ENABLE_TUIC}"
SB_ENABLE_ANYTLS="${ENABLE_ANYTLS}"
SB_ENABLE_SNELL="${ENABLE_SNELL}"
SB_REALITY_P4="${P_REALITY_V4}"
SB_REALITY_P6="${P_REALITY_V6}"
SB_HY2_P4="${P_HY2_V4}"
SB_HY2_P6="${P_HY2_V6}"
SB_TUIC_P4="${P_TUIC_V4}"
SB_TUIC_P6="${P_TUIC_V6}"
SB_ANYTLS_P4="${P_ANYTLS_V4}"
SB_ANYTLS_P6="${P_ANYTLS_V6}"
SB_SNELL_P4="${P_SNELL_V4}"
SB_SNELL_P6="${P_SNELL_V6}"
SB_HOP_RANGE="${HOP_RANGE}"
SB_ENABLE_WARP="${ENABLE_WARP}"
SB_WARP_MODE="${WARP_MODE}"
SB_ACME_MODE="${ACME_MODE:-}"
SB_CF_TOKEN="${CF_TOKEN:-}"
SB_ARGO_MODE="${ARGO_MODE:-off}"
SB_ARGO_PROTOCOL="${ARGO_PROTOCOL:-http2}"
SB_ARGO_TOKEN="${ARGO_TOKEN:-}"
SB_ARGO_DOMAIN="${ARGO_DOMAIN:-}"
SB_ARGO_PORT="${ARGO_PORT:-10086}"
SB_ARGO_PATH="${ARGO_PATH:-/argo}"
SB_ARGO_TROJAN_PATH="${ARGO_TROJAN_PATH:-/trojan}"
SB_ARGO_0RTT="1"
SB_ARGO_TRANSPORT="ws"
EOF
chmod 600 "$STATE_FILE"

# ==============================================================================
# [10/10] 注册系统服务并配置快捷管理命令 (sb)
# ==============================================================================
echo -e "${YELLOW}[10/10] 注册系统服务并配置快捷管理命令 (sb)...${PLAIN}"

if has_systemd; then
  cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=Sing-box Service (High Performance)
After=network.target nss-lookup.target

[Service]
User=root
Group=root
LimitNOFILE=1048576
ExecStartPre=-/usr/local/bin/sb-hop.sh
ExecStart=${INSTALL_PATH} run -c ${CONF_DIR}/config.json
Restart=on-failure
RestartSec=2s

[Install]
WantedBy=multi-user.target
EOF
elif has_openrc; then
  cat > /etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
name="sing-box"
command="${INSTALL_PATH}"
command_args="run -c ${CONF_DIR}/config.json"
command_background=true
pidfile="/run/sing-box.pid"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"
rc_ulimit="-n 1048576"

start_pre() {
  /usr/local/bin/sb-hop.sh >/dev/null 2>&1 || true
  if [ -f "\$pidfile" ]; then
    oldpid=\$(cat "\$pidfile" 2>/dev/null)
    if [ -n "\$oldpid" ] && ! kill -0 "\$oldpid" 2>/dev/null; then
      rm -f "\$pidfile"
    fi
  fi
}

stop() {
  ebegin "Stopping sing-box"
  if [ -f "\$pidfile" ]; then
    start-stop-daemon --stop --pidfile "\$pidfile" --retry 5 2>/dev/null || true
  fi
  pkill -f "${INSTALL_PATH}" 2>/dev/null || true
  rm -f "\$pidfile"
  eend 0
}

status() {
  if [ -f "\$pidfile" ]; then
    pid=\$(cat "\$pidfile" 2>/dev/null)
    if [ -n "\$pid" ] && kill -0 "\$pid" 2>/dev/null; then
      einfo "status: started"
      return 0
    fi
  fi
  if pidof sing-box >/dev/null 2>&1 || pgrep -f "${INSTALL_PATH}" >/dev/null 2>&1; then
    einfo "status: started"
    return 0
  fi
  einfo "status: stopped"
  return 3
}

depend() { need net; }
EOF
  chmod +x /etc/init.d/sing-box
fi

service_enable_restart

install_service_guard

# 生成 /usr/local/bin/sb 查看命令
generate_shortcut_script

echo -e "\n${GREEN}=== 部署完成！Sing-box 极速服务已在后台稳定运行 ===${PLAIN}"
echo -e ">>> 随时输入 ${GREEN}sb${PLAIN} 查看所有节点链接与 Mihomo 配置！\n"
"$SHORTCUT_BIN"

# 提示是否推送到节点管理平台 (cf-node-manager-plus)
echo -e "${BLUE}==============================================================${PLAIN}"
echo -e "${BLUE}        🚀 自动推送到节点管理平台 (cf-node-manager-plus)       ${PLAIN}"
echo -e "${BLUE}==============================================================${PLAIN}"
if [[ "${AUTO_INSTALL:-0}" -eq 1 ]]; then
  if [[ "${AUTO_PUSH:-1}" -eq 1 && -n "${PUSH_URL:-${SAVED_MGR_URL:-}}" ]]; then
    info "自动部署模式：正在执行节点推送到管理平台..."
    "$SHORTCUT_BIN" push || true
  else
    info "自动部署模式：已跳过节点推送。"
  fi
else
  read -r -p "是否将本次生成的节点自动推送到节点管理面板? [Y/n] (默认: Y): " DO_PUSH
  DO_PUSH="${DO_PUSH:-Y}"
  case "$DO_PUSH" in
    [nN]|[nN][oO])
      echo -e "已跳过自动推送。后续可随时输入 ${GREEN}sb push${PLAIN} 推送节点至管理平台！\n"
      ;;
    *)
      "$SHORTCUT_BIN" push
      ;;
  esac
fi
