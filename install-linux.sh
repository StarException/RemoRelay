#!/usr/bin/env bash
set -euo pipefail

# RemoRelay Linux / 树莓派 / Armbian / N1 / 老设备 一键安装脚本
# 默认使用阿里云 OSS 已备案域名 HTTPS 直连地址（也可通过环境变量覆盖）：
#   REMORELAY_DOWNLOAD_BASE="https://mirror.example.com/remostation" bash install-linux.sh

DOWNLOAD_BASE="${REMORELAY_DOWNLOAD_BASE:-https://dl.cyy1688.cn/remostation}"
BIN_PATH="/usr/local/bin/remorelay"
CONFIG_DIR="/var/lib/remorelay"
SERVICE_PATH="/etc/systemd/system/remorelay.service"
PORT="${REMORELAY_PORT:-49295}"
UI_PORT="${REMORELAY_UI_PORT:-49296}"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "请使用 root 权限或 sudo 运行此脚本："
  echo "  curl -fsSL ... | sudo bash"
  exit 1
fi

ARCH_RAW="$(uname -m)"
case "$ARCH_RAW" in
  x86_64|amd64)
    BIN_NAME="remorelay-linux-amd64"
    ;;
  i386|i486|i586|i686)
    BIN_NAME="remorelay-linux-386"
    ;;
  aarch64|arm64)
    BIN_NAME="remorelay-linux-arm64"
    ;;
  armv7l|armv7|armhf)
    BIN_NAME="remorelay-linux-armv7"
    ;;
  armv5*|armv6*)
    BIN_NAME="remorelay-linux-armv5"
    ;;
  mipsel|mipsle*)
    BIN_NAME="remorelay-linux-mipsle"
    ;;
  mips|mips64*)
    BIN_NAME="remorelay-linux-mips"
    ;;
  *)
    echo "暂不支持的 CPU 架构：$ARCH_RAW"
    exit 1
    ;;
esac

LOW_MEM_ARG=""
if [[ "${REMORELAY_LOW_MEM:-}" == "0" || "${REMORELAY_LOW_MEM:-}" == "false" ]]; then
  LOW_MEM_ARG=""
elif [[ "${REMORELAY_LOW_MEM:-}" == "1" || "${REMORELAY_LOW_MEM:-}" == "true" ]]; then
  LOW_MEM_ARG="--low-mem"
elif [[ -r /proc/meminfo ]]; then
  MEM_KB="$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)"
  if [[ "$MEM_KB" -gt 0 && "$MEM_KB" -le 262144 ]]; then
    LOW_MEM_ARG="--low-mem"
    echo "==> 检测到设备内存约 $((MEM_KB / 1024))MB (<=256MB)，自动启用 --low-mem 保护档位"
  fi
fi

# 适配无 /usr/local/bin 写入权限的只读或 Entware 路由器环境
if [[ ! -d /usr/local/bin ]] && [[ -d /opt/bin ]]; then
  BIN_PATH="/opt/bin/remorelay"
  CONFIG_DIR="/opt/var/lib/remorelay"
fi

DOWNLOAD_URL="${DOWNLOAD_BASE%/}/${BIN_NAME}"
TMP_BIN="$(mktemp /tmp/remorelay.XXXXXX)"
trap 'rm -f "$TMP_BIN"' EXIT

echo "==> 检测到架构 $ARCH_RAW，正在下载 $BIN_NAME..."
if command -v curl >/dev/null 2>&1; then
  curl -fL --retry 3 --connect-timeout 15 -o "$TMP_BIN" "$DOWNLOAD_URL"
elif command -v wget >/dev/null 2>&1; then
  wget -O "$TMP_BIN" "$DOWNLOAD_URL"
else
  echo "缺少 curl 或 wget，无法下载安装包。"
  exit 1
fi

chmod +x "$TMP_BIN"
mkdir -p "$(dirname "$BIN_PATH")" "$CONFIG_DIR"

if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  if systemctl is-active --quiet remorelay 2>/dev/null; then
    systemctl stop remorelay
  fi
fi

mv "$TMP_BIN" "$BIN_PATH"
chmod 755 "$BIN_PATH"

COMMON_ARGS="--headless --lan-ui --port ${PORT} --ui-addr 0.0.0.0:${UI_PORT} --config-dir ${CONFIG_DIR}"
if [[ -n "$LOW_MEM_ARG" ]]; then
  COMMON_ARGS="${COMMON_ARGS} ${LOW_MEM_ARG}"
fi

append_env_kv() {
  local key="$1"
  local val="$2"
  if [[ -n "$val" ]]; then
    echo "export ${key}=\"${val}\""
  fi
}

# 若系统启用了防火墙，自动放行中转 UDP 端口与局域网看板 TCP 端口
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
  ufw allow "${PORT}/udp" >/dev/null || true
  ufw allow from 192.168.0.0/16 to any port "${UI_PORT}" proto tcp >/dev/null || true
  ufw allow from 10.0.0.0/8 to any port "${UI_PORT}" proto tcp >/dev/null || true
  ufw allow from 172.16.0.0/12 to any port "${UI_PORT}" proto tcp >/dev/null || true
elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
  firewall-cmd --permanent --add-port="${PORT}/udp" >/dev/null || true
  firewall-cmd --permanent --add-port="${UI_PORT}/tcp" >/dev/null || true
  firewall-cmd --reload >/dev/null || true
fi

INIT_MODE="manual"
if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  INIT_MODE="systemd"
  ENV_LINES="Environment=REMORELAY_PLATFORM=linux"
  [[ -n "${REMORELAY_LICENSE:-}" ]] && ENV_LINES="${ENV_LINES}\nEnvironment=REMORELAY_LICENSE=${REMORELAY_LICENSE}"
  [[ -n "${REMORELAY_NAME:-}" ]] && ENV_LINES="${ENV_LINES}\nEnvironment=REMORELAY_NAME=${REMORELAY_NAME}"
  [[ -n "${REMORELAY_BIND_INTERFACE:-}" ]] && ENV_LINES="${ENV_LINES}\nEnvironment=REMORELAY_BIND_INTERFACE=${REMORELAY_BIND_INTERFACE}"
  [[ -n "${REMORELAY_PRESETS:-}" ]] && ENV_LINES="${ENV_LINES}\nEnvironment=REMORELAY_PRESETS=${REMORELAY_PRESETS}"
  [[ -n "${REMORELAY_ALLOW_TCP_PORTS:-}" ]] && ENV_LINES="${ENV_LINES}\nEnvironment=REMORELAY_ALLOW_TCP_PORTS=${REMORELAY_ALLOW_TCP_PORTS}"
  [[ -n "${REMORELAY_ALLOW_UDP_PORTS:-}" ]] && ENV_LINES="${ENV_LINES}\nEnvironment=REMORELAY_ALLOW_UDP_PORTS=${REMORELAY_ALLOW_UDP_PORTS}"
  [[ -n "${REMORELAY_MAX_SESSIONS:-}" ]] && ENV_LINES="${ENV_LINES}\nEnvironment=REMORELAY_MAX_SESSIONS=${REMORELAY_MAX_SESSIONS}"
  if [[ -n "${REMORELAY_PS5_IPS:-}" ]]; then
    ENV_LINES="${ENV_LINES}\nEnvironment=REMORELAY_PS5_IPS=${REMORELAY_PS5_IPS}"
  elif [[ -n "${REMORELAY_PS5_IP:-}" ]]; then
    ENV_LINES="${ENV_LINES}\nEnvironment=REMORELAY_PS5_IP=${REMORELAY_PS5_IP}"
  fi

  cat > "$SERVICE_PATH" <<EOF
[Unit]
Description=RemoRelay Home Base Station
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
$(printf '%b' "$ENV_LINES")
ExecStart=${BIN_PATH} ${COMMON_ARGS}
Restart=always
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable remorelay
  systemctl restart remorelay

elif command -v rc-service >/dev/null 2>&1 && [[ -d /etc/init.d ]]; then
  INIT_MODE="openrc"
  cat > /etc/init.d/remorelay <<EOF
#!/sbin/openrc-run
name="remorelay"
description="RemoRelay Home Base Station"
command="${BIN_PATH}"
command_args="${COMMON_ARGS}"
command_background=true
pidfile="/run/remorelay.pid"
depend() {
  need net
}
EOF
  chmod 755 /etc/init.d/remorelay
  rc-update add remorelay default >/dev/null 2>&1 || true
  rc-service remorelay restart

elif [[ -d /opt/etc/init.d ]]; then
  INIT_MODE="entware"
  cat > /opt/etc/init.d/S95remorelay <<EOF
#!/bin/sh
ENABLED=yes
PROCS=remorelay
ARGS="${COMMON_ARGS}"
PREARGS=""
DESC="RemoRelay Home Base Station"
PATH=/opt/sbin:/opt/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export REMORELAY_PLATFORM=linux
if [ -f /opt/etc/init.d/rc.func ]; then
  . /opt/etc/init.d/rc.func
else
  case "\$1" in
    start) ${BIN_PATH} ${COMMON_ARGS} >/var/log/remorelay.log 2>&1 & ;;
    stop) killall remorelay 2>/dev/null || true ;;
    restart) \$0 stop; sleep 1; \$0 start ;;
  esac
fi
EOF
  chmod 755 /opt/etc/init.d/S95remorelay
  /opt/etc/init.d/S95remorelay restart || /opt/etc/init.d/S95remorelay start

elif [[ -d /etc/init.d ]]; then
  INIT_MODE="sysvinit"
  cat > /etc/init.d/remorelay <<EOF
#!/bin/sh
### BEGIN INIT INFO
# Provides:          remorelay
# Required-Start:    \$network
# Required-Stop:     \$network
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: RemoRelay Home Base Station
### END INIT INFO
PIDFILE="/var/run/remorelay.pid"
LOGFILE="/var/log/remorelay.log"
export REMORELAY_PLATFORM=linux
case "\$1" in
  start)
    echo "Starting remorelay..."
    nohup ${BIN_PATH} ${COMMON_ARGS} >"\$LOGFILE" 2>&1 &
    echo \$! >"\$PIDFILE"
    ;;
  stop)
    if [ -f "\$PIDFILE" ]; then
      kill "\$(cat "\$PIDFILE")" 2>/dev/null || true
      rm -f "\$PIDFILE"
    fi
    ;;
  restart)
    \$0 stop
    sleep 1
    \$0 start
    ;;
esac
EOF
  chmod 755 /etc/init.d/remorelay
  update-rc.d remorelay defaults >/dev/null 2>&1 || true
  /etc/init.d/remorelay restart
fi

LAN_IP="$(ip route get 223.5.5.5 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
if [[ -z "$LAN_IP" ]]; then
  LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || echo '127.0.0.1')"
fi

echo ""
echo "=========================================="
echo "RemoRelay 家庭直连基站已安装 (${INIT_MODE})！"
echo "局域网管理看板与扫码激活页："
echo "  http://${LAN_IP}:${UI_PORT}/"
echo ""
if [[ "$INIT_MODE" == "systemd" ]]; then
  echo "查看终端配对二维码与运行日志："
  echo "  journalctl -u remorelay -n 50 --no-pager"
elif [[ "$INIT_MODE" == "manual" ]]; then
  echo "当前环境无 systemd/OpenRC/SysVinit，请手动启动或在 NAS 任务计划添加开机启动："
  echo "  REMORELAY_PLATFORM=nas nohup ${BIN_PATH} ${COMMON_ARGS} >/var/log/remorelay.log 2>&1 &"
else
  echo "服务管理脚本已安装，重启命令示例：/etc/init.d/remorelay restart"
fi
echo "=========================================="
