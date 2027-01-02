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

# Service files are administrator-owned after installation. Preserve them
# byte-for-byte, including wrappers, drop-ins and nonstandard argument syntax.
INIT_MODE="manual"
if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  INIT_MODE="systemd"
elif command -v rc-service >/dev/null 2>&1 && [[ -d /etc/init.d ]]; then
  INIT_MODE="openrc"
  SERVICE_PATH="/etc/init.d/remorelay"
elif [[ -d /opt/etc/init.d ]]; then
  INIT_MODE="entware"
  SERVICE_PATH="/opt/etc/init.d/S95remorelay"
elif [[ -d /etc/init.d ]]; then
  INIT_MODE="sysvinit"
  SERVICE_PATH="/etc/init.d/remorelay"
fi
KEEP_SERVICE=0
if [[ "$INIT_MODE" != "manual" && ( -e "$SERVICE_PATH" || -L "$SERVICE_PATH" ) ]]; then
  if [[ ! -f "$SERVICE_PATH" || ! -s "$SERVICE_PATH" || ! -r "$SERVICE_PATH" ]]; then
    echo "现有服务文件不可用，请先在本机检查。未停止原服务。"
    exit 1
  fi
  KEEP_SERVICE=1
  echo "==> 更新程序并保留原服务文件、管理协议、口令来源、端口及防火墙规则。安装参数不会覆盖现有设置。"
fi

# Read an optional private management file as data, never as a root shell
# script. systemd uses its own EnvironmentFile parser.
MANAGEMENT_FILE="${CONFIG_DIR}/management.env"
MANAGEMENT_ENV=""
MANAGEMENT_INIT=""
if [[ "$KEEP_SERVICE" == 0 && ( -e "$MANAGEMENT_FILE" || -L "$MANAGEMENT_FILE" ) ]]; then
  if [[ -L "$MANAGEMENT_FILE" || ! -s "$MANAGEMENT_FILE" || ! -f "$MANAGEMENT_FILE" || "$(stat -c '%u:%a' "$MANAGEMENT_FILE")" != 0:600 ]]; then
    echo "管理配置必须为 root 的普通文件，权限 0600。请检查 $MANAGEMENT_FILE。"
    exit 1
  fi
  # Use the same literal format for systemd and shell-based services.
  # Reject unknown assignments, duplicate keys and incomplete TLS pairs.
  if ! awk -F= '
    /^#/ || /^$/ {next}
    $1 !~ /^REMORELAY_UI_(TOKEN|TLS_CERT|TLS_KEY)$/ || /[[:space:]\\\047"]/ || length($0) <= length($1)+1 || seen[$1]++ {exit 1}
    END {
      if (!seen["REMORELAY_UI_TOKEN"] && !seen["REMORELAY_UI_TLS_CERT"]) exit 1
      if (seen["REMORELAY_UI_TLS_CERT"] != seen["REMORELAY_UI_TLS_KEY"]) exit 1
    }' "$MANAGEMENT_FILE"; then
    echo "管理配置格式错误，请只保留固定口令或完整的 HTTPS 证书、私钥路径，且每项只填写一次。"
    exit 1
  fi
  MANAGEMENT_ENV="EnvironmentFile=$MANAGEMENT_FILE"
  IFS= read -r -d '' MANAGEMENT_INIT <<'MANAGEMENT' || true
while IFS= read -r setting || [ -n "$setting" ]; do
  case "$setting" in
    REMORELAY_UI_TOKEN=*|REMORELAY_UI_TLS_CERT=*|REMORELAY_UI_TLS_KEY=*) export "$setting" ;;
    ""|\#*) ;;
    *) exit 1 ;;
  esac
done < "$MANAGEMENT_FILE" || exit 1
unset setting
MANAGEMENT
  MANAGEMENT_INIT="MANAGEMENT_FILE=$MANAGEMENT_FILE
$MANAGEMENT_INIT"
fi

# Stage on the target filesystem. A full volume or a stale mirror must
# never truncate the installed binary or interrupt the running station.
URL="${DOWNLOAD_BASE%/}/${BIN_NAME}"
PROTOCOLS='=https'
case "$URL" in
  https://*) ;;
  http://*|file://*)
    if [ -z "${REMORELAY_SHA256:-}" ]; then
      echo "非 HTTPS 镜像必须通过 REMORELAY_SHA256 指定可信的安装包摘要。"
      exit 1
    fi
    PROTOCOLS='=https,http,file'
    ;;
  *) echo "下载地址无效。"; exit 1 ;;
esac
if [ -d "$BIN_PATH" ]; then
  echo "程序路径已被目录占用。请检查 $BIN_PATH。"
  exit 1
fi
mkdir -p "${BIN_PATH%/*}"
TMP_BIN="$(mktemp "${BIN_PATH}.new.XXXXXX")"
trap 'rm -f "$TMP_BIN"' EXIT

echo "==> 检测到架构 $ARCH_RAW，正在下载 $BIN_NAME..."
if command -v curl >/dev/null 2>&1; then
  curl -q -fL --proto "$PROTOCOLS" --retry 3 --connect-timeout 15 -o "$TMP_BIN" "$URL"
elif command -v wget >/dev/null 2>&1; then
  wget -O "$TMP_BIN" "$URL"
else
  echo "请先安装 curl 或 wget。"
  exit 1
fi

# Validate a supplied pin before granting execute permission. Some mirrors
# publish only the binary, so do not fetch a checksum from the same mirror.
if [ "${REMORELAY_SHA256+x}" = x ]; then
  EXPECTED="$(printf '%s' "$REMORELAY_SHA256" | awk '{print tolower($0)}')"
  if [ "${#REMORELAY_SHA256}" -ne 64 ] || ! SUM="$(sha256sum < "$TMP_BIN")" || [ "${SUM%% *}" != "$EXPECTED" ]; then
    echo "安装包 SHA-256 校验失败。请核对架构、摘要及 sha256sum 工具。未停止原服务。"
    exit 1
  fi
fi
chmod 700 "$TMP_BIN"
if ! CAPS="$("$TMP_BIN" --install-capabilities </dev/null 2>/dev/null)" ||
   [ "$CAPS" != "RemoRelay lan-admin-v1 tls-v1 watchdog-v1" ]; then
  echo "无法确认安装包支持管理口令、HTTPS 和运行监测。请检查镜像版本与架构。未停止原服务。"
  exit 1
fi
mkdir -p "$CONFIG_DIR"
chmod 755 "$TMP_BIN"
mv -f "$TMP_BIN" "$BIN_PATH"

COMMON_ARGS="--headless --lan-ui --port ${PORT} --ui-addr 0.0.0.0:${UI_PORT} --config-dir ${CONFIG_DIR}"
if [[ -n "$LOW_MEM_ARG" ]]; then
  COMMON_ARGS="${COMMON_ARGS} ${LOW_MEM_ARG}"
fi

# 若系统启用了防火墙，自动放行中转 UDP 端口与局域网看板 TCP 端口
if [[ "$KEEP_SERVICE" == 0 ]]; then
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
fi

if [[ "$INIT_MODE" == "systemd" ]]; then
  if [[ "$KEEP_SERVICE" == 0 ]]; then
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
NotifyAccess=main
WatchdogSec=180s
$(printf '%b' "$ENV_LINES")
${MANAGEMENT_ENV}
ExecStart=${BIN_PATH} ${COMMON_ARGS}
Restart=always
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
  fi
  systemctl daemon-reload
  systemctl enable remorelay
  systemctl restart remorelay

elif [[ "$INIT_MODE" == "openrc" ]]; then
  if [[ "$KEEP_SERVICE" == 0 ]]; then
    cat > "$SERVICE_PATH" <<EOF
#!/sbin/openrc-run
${MANAGEMENT_INIT}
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
    chmod 755 "$SERVICE_PATH"
  fi
  rc-update add remorelay default >/dev/null 2>&1 || true
  rc-service remorelay restart

elif [[ "$INIT_MODE" == "entware" ]]; then
  if [[ "$KEEP_SERVICE" == 0 ]]; then
    cat > "$SERVICE_PATH" <<EOF
#!/bin/sh
ENABLED=yes
PROCS=remorelay
ARGS="${COMMON_ARGS}"
PREARGS=""
DESC="RemoRelay Home Base Station"
PATH=/opt/sbin:/opt/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export REMORELAY_PLATFORM=linux
${MANAGEMENT_INIT}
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
    chmod 755 "$SERVICE_PATH"
  fi
  /opt/etc/init.d/S95remorelay restart || /opt/etc/init.d/S95remorelay start

elif [[ "$INIT_MODE" == "sysvinit" ]]; then
  if [[ "$KEEP_SERVICE" == 0 ]]; then
    cat > "$SERVICE_PATH" <<EOF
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
${MANAGEMENT_INIT}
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
    chmod 755 "$SERVICE_PATH"
  fi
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
if [[ "$KEEP_SERVICE" == 1 || -n "$MANAGEMENT_ENV" || -d "$SERVICE_PATH.d" ]]; then
  echo "请沿用服务配置中的管理地址、HTTP 或 HTTPS 协议和口令来源。启用 TLS 时仅通过证书对应的 HTTPS 地址访问。"
else
  echo "局域网管理看板与扫码激活页：http://${LAN_IP}:${UI_PORT}/"
fi
echo "未指定固定口令时，请在实际配置目录读取 admin-token.txt（默认目录 ${CONFIG_DIR}）。"
echo "请仅在可信局域网中管理，建议配置 HTTPS。不要向公网转发控制台端口。"
echo ""
if [[ "$INIT_MODE" == "systemd" ]]; then
  echo "查看运行日志（配对二维码请在已登录的控制台中查看）："
  echo "  journalctl -u remorelay -n 50 --no-pager"
elif [[ "$INIT_MODE" == "manual" ]]; then
  echo "当前环境无 systemd/OpenRC/SysVinit，请手动启动或在 NAS 任务计划添加开机启动："
  echo "  REMORELAY_PLATFORM=nas nohup ${BIN_PATH} ${COMMON_ARGS} >/var/log/remorelay.log 2>&1 &"
else
  echo "服务管理脚本已安装，重启命令示例：/etc/init.d/remorelay restart"
fi
echo "=========================================="
