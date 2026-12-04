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
