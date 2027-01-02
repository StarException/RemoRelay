#!/bin/sh
set -eu

# RemoRelay OpenWrt / iStoreOS 软路由安装脚本
DOWNLOAD_BASE="${REMORELAY_DOWNLOAD_BASE:-https://dl.cyy1688.cn/remostation}"
BIN_PATH="/usr/bin/remorelay"
INIT_PATH="/etc/init.d/remorelay"
CONF_DIR="/etc/remorelay"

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
  armv7l|armv7*)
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
    echo "暂不支持的路由器架构：$ARCH_RAW（支持 x86_64 / i686 / arm64 / armv7 / armv5 / mipsle / mips）"
    exit 1
    ;;
esac

# 检查闪存可用空间（Go 静态二进制约 8-10MB，预留至少 16MB 或提示使用 /tmp/U 盘）
FREE_KB=""
if df -k /usr >/dev/null 2>&1; then
  FREE_KB="$(df -k /usr | awk 'NR==2{print $4}' || true)"
fi
if [ -n "$FREE_KB" ] && [ "$FREE_KB" -lt 16384 ] 2>/dev/null; then
  echo "[WARN] 检测到 /usr 可用空间不足 16MB（当前约 ${FREE_KB} KB）。"
  echo "       若安装写入失败，请先扩容 overlay / 挂载 U 盘，或临时安装到 /tmp/remorelay 运行。"
fi

# 检测物理内存 <= 256MB 时自动启用低内存模式
LOW_MEM_FLAG=""
if [ "${REMORELAY_LOW_MEM:-}" = "0" ] || [ "${REMORELAY_LOW_MEM:-}" = "false" ]; then
  LOW_MEM_FLAG=""
elif [ "${REMORELAY_LOW_MEM:-}" = "1" ] || [ "${REMORELAY_LOW_MEM:-}" = "true" ]; then
  LOW_MEM_FLAG="--low-mem"
elif [ -r /proc/meminfo ]; then
  MEM_KB="$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)"
  if [ "$MEM_KB" -gt 0 ] 2>/dev/null && [ "$MEM_KB" -le 262144 ] 2>/dev/null; then
    LOW_MEM_FLAG="--low-mem"
    echo "==> 检测到路由器内存约 $((MEM_KB / 1024))MB (<=256MB)，已自动启用 --low-mem 保护档位"
  fi
fi

# Do not parse or reconstruct an existing procd definition. It can
# contain private env, custom flags, or indirectly sourced settings.
KEEP_SERVICE=0
MANAGEMENT_INIT=""
MANAGEMENT_FILE="$CONF_DIR/management.env"
check_private_mode() {
  if command -v stat >/dev/null 2>&1; then
    [ "$(stat -c '%u:%a' "$1" 2>/dev/null || true)" = "0:600" ]
    return
  fi
  ls -ldn "$1" 2>/dev/null | awk 'NR==1 && $1 ~ /^-rw-------\.?$/ && $3 == "0" { found=1 } END { exit(found ? 0 : 1) }'
}

if [ -e "$INIT_PATH" ] || [ -L "$INIT_PATH" ]; then
  if [ ! -f "$INIT_PATH" ] || [ ! -s "$INIT_PATH" ] || [ ! -x "$INIT_PATH" ]; then
    echo "现有启动文件不可用，请先在本机检查。未停止原服务。"
    exit 1
  fi
  KEEP_SERVICE=1
  echo "==> 更新程序并保留原启动文件、管理协议、口令来源、端口及防火墙规则。安装参数不会覆盖现有设置。"
elif [ -e "$MANAGEMENT_FILE" ] || [ -L "$MANAGEMENT_FILE" ]; then
  if [ -L "$MANAGEMENT_FILE" ] || [ ! -f "$MANAGEMENT_FILE" ] || [ ! -s "$MANAGEMENT_FILE" ] || ! check_private_mode "$MANAGEMENT_FILE"; then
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
  MANAGEMENT_INIT='	while IFS= read -r setting || [ -n "$setting" ]; do
		case "$setting" in
			REMORELAY_UI_TOKEN=*|REMORELAY_UI_TLS_CERT=*|REMORELAY_UI_TLS_KEY=*) procd_append_param env "$setting" ;;
			""|\#*) ;;
			*) return 1 ;;
		esac
	done < "$CONF_DIR/management.env" || return 1
	unset setting'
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
mkdir -p "$CONF_DIR"
chmod 755 "$TMP_BIN"
mv -f "$TMP_BIN" "$BIN_PATH"

if [ -x "$INIT_PATH" ]; then
  "$INIT_PATH" stop || true
fi
if [ "$KEEP_SERVICE" = 0 ]; then
  cat > "$INIT_PATH" <<EOF
#!/bin/sh /etc/rc.common

START=95
STOP=10
USE_PROCD=1

PROG="/usr/bin/remorelay"
CONF_DIR="/etc/remorelay"

start_service() {
	mkdir -p "\$CONF_DIR"
	procd_open_instance
	procd_set_param env REMORELAY_PLATFORM=linux
${MANAGEMENT_INIT}
	procd_set_param command "\$PROG" --headless --lan-ui --ui-addr 0.0.0.0:49296 --config-dir "\$CONF_DIR" ${LOW_MEM_FLAG}
	procd_set_param respawn 3600 5 5
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_close_instance
}
EOF
  chmod 755 "$INIT_PATH"
fi

# 自动写入 OpenWrt WAN -> Router UDP 49295 放行规则（若尚未存在）
if [ "$KEEP_SERVICE" = 0 ] && command -v uci >/dev/null 2>&1; then
  if ! uci show firewall 2>/dev/null | grep -q "RemoRelay-UDP-49295"; then
    uci add firewall rule >/dev/null
    uci set firewall.@rule[-1].name='RemoRelay-UDP-49295'
    uci set firewall.@rule[-1].src='wan'
    uci set firewall.@rule[-1].proto='udp'
    uci set firewall.@rule[-1].dest_port='49295'
    uci set firewall.@rule[-1].target='ACCEPT'
    uci commit firewall
    /etc/init.d/firewall reload || true
  fi
fi

"$INIT_PATH" enable
"$INIT_PATH" start

LAN_IP="$(uci get network.lan.ipaddr 2>/dev/null || echo '192.168.1.1')"
echo ""
echo "RemoRelay 已在路由器启动！"
if [ "$KEEP_SERVICE" = 1 ] || [ -n "$MANAGEMENT_INIT" ]; then
  echo "请沿用服务配置中的管理地址、HTTP 或 HTTPS 协议和口令来源。启用 TLS 时仅通过证书对应的 HTTPS 地址访问。"
else
  echo "请在局域网浏览器打开看板与二维码：http://${LAN_IP}:49296/"
fi
echo "未指定固定口令时，请在实际配置目录读取 admin-token.txt（默认目录 ${CONF_DIR}）。"
echo "请仅在可信局域网中管理，建议配置 HTTPS。不要向公网转发控制台端口。"
echo "查看命令行日志：logread -e remorelay"
