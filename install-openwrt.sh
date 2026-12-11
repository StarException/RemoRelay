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
  aarch64|arm64)
    BIN_NAME="remorelay-linux-arm64"
    ;;
  armv7l|armv7*)
    BIN_NAME="remorelay-linux-armv7"
    ;;
  *)
    echo "暂不支持的路由器架构：$ARCH_RAW（仅支持 x86_64 / arm64 / armv7）"
    exit 1
    ;;
esac

URL="${DOWNLOAD_BASE%/}/${BIN_NAME}"
TMP="/tmp/remorelay.bin"

echo "==> 正在下载 $BIN_NAME..."
if command -v curl >/dev/null 2>&1; then
  curl -fL -o "$TMP" "$URL"
elif command -v wget >/dev/null 2>&1; then
  wget -O "$TMP" "$URL"
else
  echo "请先安装 curl 或 wget。"
  exit 1
fi

chmod +x "$TMP"
if [ -x "$INIT_PATH" ]; then
  "$INIT_PATH" stop || true
fi
mv "$TMP" "$BIN_PATH"
chmod 755 "$BIN_PATH"
mkdir -p "$CONF_DIR"

cat > "$INIT_PATH" <<'EOF'
#!/bin/sh /etc/rc.common

START=95
STOP=10
USE_PROCD=1

PROG="/usr/bin/remorelay"
CONF_DIR="/etc/remorelay"

start_service() {
	mkdir -p "$CONF_DIR"
	procd_open_instance
	procd_set_param env REMORELAY_PLATFORM=linux
	procd_set_param command "$PROG" --headless --lan-ui --ui-addr 0.0.0.0:49296 --config-dir "$CONF_DIR"
	procd_set_param respawn 3600 5 5
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_close_instance
}
EOF
chmod 755 "$INIT_PATH"

# 自动写入 OpenWrt WAN -> Router UDP 49295 放行规则（若尚未存在）
if command -v uci >/dev/null 2>&1; then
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
echo "请在局域网浏览器打开看板与二维码：http://${LAN_IP}:49296/"
echo "查看命令行日志：logread -e remorelay"
