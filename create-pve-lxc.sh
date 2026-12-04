#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# TubeSave (YouTube 影片畫質下載器) — Proxmox VE LXC 一鍵建立與安裝腳本
# 請在 Proxmox VE 主機（PVE Host）的 Shell 中以 root 身分執行：
#   bash create-pve-lxc.sh
#
# 可用環境變數自訂規格（皆為選填）：
#   CTID=205 HOSTNAME=tubesave MEMORY=1024 CORES=2 DISK_SIZE=8 \
#   STORAGE=local-lvm TEMPLATE_STORAGE=local BRIDGE=vmbr0 \
#   NET_IP=dhcp PORT=8000 bash create-pve-lxc.sh
#
# 若要指定固定 IP，請加上 GATEWAY，例如：
#   NET_IP=192.168.1.50/24 GATEWAY=192.168.1.1 bash create-pve-lxc.sh
# ==============================================================================

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請以 root 身分在 Proxmox VE 主機上執行此腳本。" >&2
  exit 1
fi

if ! command -v pct >/dev/null 2>&1 || ! command -v pveam >/dev/null 2>&1; then
  echo "錯誤：找不到 pct / pveam 指令，請確認您是在 Proxmox VE 主機（PVE Host）上執行。" >&2
  exit 1
fi

# --- 預設設定（可透過環境變數覆蓋）---
CTID="${CTID:-$(pvesh get /cluster/nextid)}"
HOSTNAME="${HOSTNAME:-tubesave}"
MEMORY="${MEMORY:-1024}"
SWAP="${SWAP:-512}"
CORES="${CORES:-2}"
DISK_SIZE="${DISK_SIZE:-8}"
BRIDGE="${BRIDGE:-vmbr0}"
NET_IP="${NET_IP:-dhcp}"
GATEWAY="${GATEWAY:-}"
PORT="${PORT:-8000}"
UNPRIVILEGED="${UNPRIVILEGED:-1}"
ONBOOT="${ONBOOT:-1}"

# 自動偵測可用 Storage（若未手動指定）
if [ -z "${STORAGE:-}" ]; then
  if pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $2!="disabled" {print $1}' | grep -qx "local-lvm"; then
    STORAGE="local-lvm"
  else
    STORAGE="$(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $2!="disabled" {print $1; exit}')"
  fi
fi

if [ -z "${TEMPLATE_STORAGE:-}" ]; then
  if pvesm status -content vztmpl 2>/dev/null | awk 'NR>1 && $2!="disabled" {print $1}' | grep -qx "local"; then
    TEMPLATE_STORAGE="local"
  else
    TEMPLATE_STORAGE="$(pvesm status -content vztmpl 2>/dev/null | awk 'NR>1 && $2!="disabled" {print $1; exit}')"
  fi
fi

if [ -z "${STORAGE:-}" ] || [ -z "${TEMPLATE_STORAGE:-}" ]; then
  echo "錯誤：無法自動偵測 PVE 儲存空間，請手動指定 STORAGE 與 TEMPLATE_STORAGE。" >&2
  exit 1
fi

if pct status "$CTID" >/dev/null 2>&1; then
  echo "錯誤：CTID ${CTID} 已存在，請指定其他編號（例如 CTID=205 bash $0）。" >&2
  exit 1
fi

echo "============================================================"
echo "  準備在 Proxmox VE 建立 TubeSave LXC 容器"
echo "------------------------------------------------------------"
echo "  CTID            : ${CTID}"
echo "  Hostname        : ${HOSTNAME}"
echo "  CPU / RAM / Disk: ${CORES} vCPU / ${MEMORY} MB / ${DISK_SIZE} GB"
echo "  RootFS Storage  : ${STORAGE}"
echo "  Template Storage: ${TEMPLATE_STORAGE}"
echo "  Network         : ${BRIDGE} (${NET_IP})"
echo "  Web Port        : ${PORT}"
echo "============================================================"

# --- [1/5] 檢查或下載 Debian 12 LXC 範本 ---
echo "==> [1/5] 檢查 Debian 12 LXC 範本..."
TEMPLATE_VOL="$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '/debian-12-standard_.*_amd64\.tar\.(zst|gz)/ {print $1}' | sort -V | tail -n 1 || true)"

if [ -z "$TEMPLATE_VOL" ]; then
  echo "    本機尚未下載 Debian 12 範本，正在更新範本清單並下載..."
  pveam update
  TEMPLATE_NAME="$(pveam available --section system | awk '/debian-12-standard_.*_amd64\.tar\.(zst|gz)/ {print $2}' | sort -V | tail -n 1)"
  if [ -z "$TEMPLATE_NAME" ]; then
    echo "錯誤：無法從 pveam 取得 Debian 12 範本名稱。" >&2
    exit 1
  fi
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE_NAME"
  TEMPLATE_VOL="${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE_NAME}"
fi
echo "    使用範本：${TEMPLATE_VOL}"

# --- [2/5] 建立並啟動 LXC 容器 ---
echo "==> [2/5] 建立 LXC 容器 (CTID ${CTID})..."
NET_OPT="name=eth0,bridge=${BRIDGE},ip=${NET_IP}"
if [ -n "$GATEWAY" ] && [ "$NET_IP" != "dhcp" ]; then
  NET_OPT="${NET_OPT},gw=${GATEWAY}"
fi

pct create "$CTID" "$TEMPLATE_VOL" \
  --arch amd64 \
  --ostype debian \
  --hostname "$HOSTNAME" \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --swap "$SWAP" \
  --rootfs "${STORAGE}:${DISK_SIZE}" \
  --net0 "$NET_OPT" \
  --unprivileged "$UNPRIVILEGED" \
  --features nesting=1 \
  --onboot "$ONBOOT" \
  --start 0

echo "==> [3/5] 啟動 LXC 容器並等待網路就緒..."
pct start "$CTID"

for i in $(seq 1 30); do
  LXC_IP="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}' || true)"
  if [ -n "$LXC_IP" ]; then
    break
  fi
  sleep 1
done

if [ -z "${LXC_IP:-}" ]; then
  echo "警告：容器尚未取得 IPv4 位址，將繼續嘗試安裝（請確認 DHCP 或網路設定）。"
else
  echo "    容器已取得 IP：${LXC_IP}"
fi

# --- [4/5] 部署 TubeSave 應用程式檔案至容器 /opt/tubesave ---
echo "==> [4/5] 部署 TubeSave 網頁程式至容器 /opt/tubesave..."
pct exec "$CTID" -- bash -c 'mkdir -p /opt/tubesave && base64 -d | tar -xzf - -C /opt/tubesave' <<'__TUBESAVE_PAYLOAD__'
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
/x+f/wGBPxpzAGgBAA==
__TUBESAVE_PAYLOAD__

# --- [5/5] 在容器內安裝 Python、FFmpeg、yt-dlp 並設定 systemd 服務 ---
echo "==> [5/5] 在容器內安裝 Python、FFmpeg、yt-dlp 並設定開機自動啟動..."
pct exec "$CTID" -- env PORT="$PORT" bash -s <<'__INSIDE_LXC__'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq python3 python3-venv python3-pip ffmpeg ca-certificates curl

python3 -m venv /opt/tubesave/.venv
/opt/tubesave/.venv/bin/pip install --quiet --upgrade pip
/opt/tubesave/.venv/bin/pip install --quiet --upgrade -r /opt/tubesave/requirements.txt

cat > /etc/systemd/system/tubesave.service <<EOF
[Unit]
Description=TubeSave YouTube Video Downloader Web App
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/tubesave
Environment="PORT=${PORT}"
ExecStart=/opt/tubesave/.venv/bin/uvicorn app:app --host 0.0.0.0 --port ${PORT}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

cat > /usr/local/bin/tubesave-update <<'EOF'
#!/usr/bin/env bash
set -e
/opt/tubesave/.venv/bin/pip install --upgrade yt-dlp
systemctl restart tubesave.service
echo "yt-dlp 已更新完成並重啟 TubeSave 服務。"
EOF
chmod +x /usr/local/bin/tubesave-update

systemctl daemon-reload
systemctl enable --now tubesave.service
__INSIDE_LXC__

LXC_IP="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}' || echo '<容器IP>')"

echo ""
echo "============================================================"
echo "  TubeSave LXC 建立與安裝完成！"
echo "------------------------------------------------------------"
echo "  CTID        : ${CTID}"
echo "  網站網址    : http://${LXC_IP}:${PORT}"
echo ""
echo "  常用維護指令（在 PVE 主機執行）："
echo "    查看服務狀態 : pct exec ${CTID} -- systemctl status tubesave"
echo "    更新 yt-dlp  : pct exec ${CTID} -- tubesave-update"
echo "    進入容器     : pct enter ${CTID}"
echo "============================================================"
