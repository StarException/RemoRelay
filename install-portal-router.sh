#!/bin/sh
set -eu

# RemoRelay 外出便携路由一键伴侣安装脚本（GL.iNet / OpenWrt / iStoreOS）
DOWNLOAD_BASE="${REMORELAY_DOWNLOAD_BASE:-https://dl.cyy1688.cn/remostation}"
BIN_PATH="/usr/bin/remorelay-companion"
INIT_PATH="/etc/init.d/remorelay-companion"
STATE_DIR="/etc/remorelay-companion"

ARCH_RAW="$(uname -m)"
case "$ARCH_RAW" in
  x86_64|amd64)
    BIN_NAME="remorelay-client-linux-amd64"
    ;;
  i386|i486|i586|i686)
    BIN_NAME="remorelay-client-linux-386"
    ;;
  aarch64|arm64)
    BIN_NAME="remorelay-client-linux-arm64"
    ;;
  armv7l|armv7*)
    BIN_NAME="remorelay-client-linux-armv7"
    ;;
  mipsel*|mipsle*|mips64el*|mips64le*)
    BIN_NAME="remorelay-client-linux-mipsle"
    ;;
  mips|mips64*)
    # Some little-endian OpenWrt devices also report "mips" via uname.
    # Prefer the byte order of the router's own userland ELF executable.
    ENDIAN="$(hexdump -s 5 -n 1 -e '1/1 "%u"' /bin/busybox 2>/dev/null || true)"
    if [ -z "$ENDIAN" ]; then
      ENDIAN="$(od -An -t u1 -j 5 -N 1 /bin/busybox 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    case "$ENDIAN" in
      1) BIN_NAME="remorelay-client-linux-mipsle" ;;
      2) BIN_NAME="remorelay-client-linux-mips" ;;
      *) echo "无法确认 MIPS 字节序，请安装 hexdump 或 od 后重试。"; exit 1 ;;
    esac
    ;;
  *)
    echo "暂不支持的便携路由架构：$ARCH_RAW（支持 arm64 / mipsle / armv7 / x86_64 / i686 / mips）"
    exit 1
    ;;
esac

# 检测可用空间
FREE_KB=""
if df -k /usr >/dev/null 2>&1; then
  FREE_KB="$(df -k /usr | awk 'NR==2{print $4}' || true)"
fi
if [ -n "$FREE_KB" ] && [ "$FREE_KB" -lt 12288 ] 2>/dev/null; then
  echo "[WARN] 检测到 /usr 可用空间不足 12MB（当前约 ${FREE_KB} KB）。"
  echo "       若写入失败请挂载 U 盘或清理插件后重试。"
fi

# 物理内存 <= 256MB 时自动启用 --low-mem 省内存档位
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

URL="${DOWNLOAD_BASE%/}/${BIN_NAME}"
TMP="$(mktemp /tmp/remorelay-companion.XXXXXX)"
trap 'rm -f "$TMP"' EXIT

echo "==> 正在下载便携路由伴侣 ($BIN_NAME)..."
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
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

cat > "$INIT_PATH" <<EOF
#!/bin/sh /etc/rc.common

START=96
STOP=10
USE_PROCD=1

PROG="/usr/bin/remorelay-companion"
STATE_DIR="/etc/remorelay-companion"

start_service() {
	mkdir -p "\$STATE_DIR"
	procd_open_instance
	procd_set_param command "\$PROG" --web 0.0.0.0:49297 --state-dir "\$STATE_DIR" ${LOW_MEM_FLAG}
	procd_set_param respawn 3600 5 5
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_close_instance
}
EOF
chmod 755 "$INIT_PATH"

"$INIT_PATH" enable
"$INIT_PATH" start

LAN_IP="$(uci get network.lan.ipaddr 2>/dev/null || echo '192.168.8.1')"
echo ""
echo "=================================================="
echo "RemoRelay PS 掌机便携路由伴侣已启动！"
echo "1. 仅在可信局域网内打开 http://${LAN_IP}:49297/ （HTTP 明文传输）"
echo "2. 以 admin 登录，在路由器终端运行 cat $STATE_DIR/admin-token 查看密码。"
echo "3. 粘贴家里基站配对链接，按需勾选「通电开机自动连回家」，再点「开启外出伴侣」。"
echo "4. 如使用日版/港版 PS Portal 搜不到 5G 热点，请在 GL.iNet 后台将 5GHz Wi-Fi 信道固定为 36（或 40/44/48）"
echo "=================================================="
echo "查看伴侣日志：logread -e remorelay-companion"
