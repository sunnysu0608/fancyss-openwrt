#!/bin/sh
# fancyss 一键安装脚本 (ImmortalWRT / OpenWrt apk 版)
#
# 用法（把 USER/REPO 换成你自己的 GitHub 仓库）：
#   curl -fsSL https://raw.githubusercontent.com/USER/REPO/main/install.sh | sh -s -- USER/REPO
#   wget -qO- https://raw.githubusercontent.com/USER/REPO/main/install.sh | sh -s -- USER/REPO
#
# 也可用环境变量：
#   REPO=USER/REPO sh install.sh
#   APK_URL=https://.../fancyss-openwrt-aarch64.apk sh install.sh   # 直接指定地址，跳过 GitHub 查找

set -e

PKG_FILE="fancyss-openwrt-aarch64.apk"
WEB_PORT="3030"
TMP="/tmp/fancyss-install-$$.apk"

if [ -t 1 ]; then
  C_RED=$(printf '\033[31m'); C_GRN=$(printf '\033[32m'); C_YEL=$(printf '\033[33m'); C_RST=$(printf '\033[0m')
else
  C_RED=""; C_GRN=""; C_YEL=""; C_RST=""
fi

info() { echo "${C_GRN}[fancyss]${C_RST} $*"; }
warn() { echo "${C_YEL}[fancyss]${C_RST} $*"; }
die()  { echo "${C_RED}[fancyss] 错误:${C_RST} $*" >&2; exit 1; }

# ---- 1. 参数 ----
REPO="${1:-${REPO:-}}"
BRANCH="${BRANCH:-main}"
APK_URL="${APK_URL:-}"

# ---- 2. 环境检查 ----
command -v apk >/dev/null 2>&1 || die "当前系统找不到 apk 命令。本脚本仅适用于使用 apk 包管理器的 ImmortalWRT / OpenWrt SNAPSHOT 固件。"

ARCH="$(cat /etc/apk/arch 2>/dev/null || apk --print-arch 2>/dev/null || true)"
[ -z "$ARCH" ] && ARCH="$(uname -m 2>/dev/null || true)"
case "$ARCH" in
  aarch64_cortex-a53|aarch64|arm64) : ;;
  *) die "架构不匹配：检测到 '$ARCH'。本安装包适用于 aarch64（如 IPQ60xx / ARMv8 设备）。" ;;
esac
info "架构检测通过：$ARCH"

# ---- 3. 定位下载地址 ----
if [ -z "$APK_URL" ]; then
  [ -n "$REPO" ] || die "未指定 GitHub 仓库。用法：curl -fsSL .../install.sh | sh -s -- USER/REPO"
  case "$REPO" in */*) : ;; *) die "REPO 格式应为 USER/REPO，当前是 '$REPO'。" ;; esac
  info "从 GitHub 仓库 $REPO 查找安装包..."

  # 优先：最新 Release 里的 .apk
  if command -v curl >/dev/null 2>&1; then
    REL_JSON="$(curl -fsSL --max-time 20 "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null || true)"
    APK_URL="$(printf '%s' "$REL_JSON" | grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*\.apk"' | head -1 | sed 's/.*"\(http[^"]*\)"/\1/')"
  fi
  # 回退：仓库根目录或 packages/ 下的裸文件
  if [ -z "$APK_URL" ]; then
    warn "未找到 Release，尝试从仓库源码目录查找..."
    for p in "$PKG_FILE" "packages/$PKG_FILE"; do
      U="https://raw.githubusercontent.com/$REPO/$BRANCH/$p"
      if command -v curl >/dev/null 2>&1; then
        code=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 15 "$U" 2>/dev/null || echo 000)
      else
        code=$(wget -q --spider "$U" 2>/dev/null && echo 200 || echo 000)
      fi
      if [ "$code" = "200" ]; then APK_URL="$U"; break; fi
    done
  fi
fi

[ -n "$APK_URL" ] || die "未能定位 apk 下载地址。请确认已把 apk 上传到 Release 或仓库根目录，或用 APK_URL=... 直接指定。"
info "下载地址：$APK_URL"

# ---- 4. 下载 ----
info "正在下载安装包..."
rm -f "$TMP"
if command -v curl >/dev/null 2>&1; then
  curl -fL --retry 3 --retry-delay 2 --max-time 600 -o "$TMP" "$APK_URL" || die "下载失败（curl）。"
elif command -v wget >/dev/null 2>&1; then
  wget -q -O "$TMP" "$APK_URL" || die "下载失败（wget）。"
else
  die "设备上既没有 curl 也没有 wget，无法下载。"
fi

SZ=0
[ -f "$TMP" ] && SZ=$(wc -c < "$TMP")
[ "$SZ" -gt 1000000 ] || die "下载文件异常（${SZ} 字节），可能是 404 或下载不完整。"

# ---- 5. 安装 ----
# --force-overwrite: 允许覆盖已安装旧包的同名文件（apk 2.x / 3.x 都支持；
#   注意不要写 --overwrite，apk 3.x 没有这个选项名）。
info "文件校验通过（$(du -h "$TMP" | cut -f1)），开始安装/升级..."
# 升级前备份配置（dbus.conf 存订阅/节点），装完恢复，避免被包内空文件冲掉
DBUS_STORE="/opt/fancyss/etc/dbus.conf"
DBUS_BAK=""
if [ -s "$DBUS_STORE" ]; then
  DBUS_BAK="/tmp/fancyss-dbus-backup.$$.conf"
  cp "$DBUS_STORE" "$DBUS_BAK" 2>/dev/null || DBUS_BAK=""
fi
apk add --allow-untrusted --force-overwrite "$TMP" || die "apk 安装失败。"
rm -f "$TMP"
if [ -n "$DBUS_BAK" ] && [ -f "$DBUS_BAK" ]; then
  cp "$DBUS_BAK" "$DBUS_STORE" 2>/dev/null || true
  rm -f "$DBUS_BAK"
fi

# ---- 6. 启动服务 ----
# 关键点：常驻网关是 procd 实例，覆盖安装不会自动重启旧进程。
# 必须先 stop + 杀掉旧网关二进制，再 start，确保新版本（含 /_upload）真正生效。
info "设置开机自启并强制重启服务（确保新版网关生效）..."
if [ -x /etc/init.d/fancyss ]; then
  /etc/init.d/fancyss enable >/dev/null 2>&1 || true
  /etc/init.d/fancyss stop >/dev/null 2>&1 || true
  killall -q fancyss-web 2>/dev/null || pkill -x fancyss-web 2>/dev/null || true
  sleep 2
  /etc/init.d/fancyss start >/dev/null 2>&1 || true
fi

# ---- 7. 自检网关是否带上传端点 + 日志直读 + skipd 服务 ----
if [ -x /opt/fancyss/bin/fancyss-web ]; then
  if strings /opt/fancyss/bin/fancyss-web 2>/dev/null | grep -q '/_upload' &&
     strings /opt/fancyss/bin/fancyss-web 2>/dev/null | grep -q 'FSS-DATA' &&
     strings /opt/fancyss/bin/fancyss-web 2>/dev/null | grep -q 'magicv1'; then
    info "网关自检通过：当前为支持文件上传、导入日志直读与节点库（skipd）的新版本。"
  else
    warn "网关自检提示：网关二进制疑似旧版，若上传/导入仍异常请重启设备后再试。"
  fi
  # 功能自检：RPC 返回的 id 必须与请求一致（旧版会把数字 id 变成科学计数法）
  CURL_BIN=""
  if command -v curl >/dev/null 2>&1; then CURL_BIN=curl
  elif [ -x /opt/fancyss/bin/curl-fancyss ]; then CURL_BIN=/opt/fancyss/bin/curl-fancyss
  fi
  if [ -n "$CURL_BIN" ]; then
    RESP=$("$CURL_BIN" -s --noproxy '*' --max-time 5 -X POST http://127.0.0.1:3030/_api/ \
      -H 'Content-Type: application/json' \
      -d '{"id":12345678,"method":"dummy_script.sh","params":[],"fields":{}}' 2>/dev/null)
    case "$RESP" in
      *'"result":"12345678"'*) info "RPC 自检通过：导入任务可正常触发。" ;;
      *) warn "RPC 自检异常（返回：${RESP:-空}）。请确认 3030 端口服务已启动，必要时重启设备。" ;;
    esac
  fi
fi

LANIP="$(uci -q get network.lan.ipaddr 2>/dev/null || echo '192.168.1.1')"

echo ""
info "安装完成！"
echo "  Web 管理页面:  http://${LANIP}:${WEB_PORT}/"
echo "  命令行工具:    fancyss            （fancyss web 看地址 / fancyss status 看状态）"
echo "  服务管理:      /etc/init.d/fancyss {start|stop|restart|enable}"
echo ""
warn "首次进入页面如果内容为空，请确认代理已启用：fancyss enable && fancyss start"
