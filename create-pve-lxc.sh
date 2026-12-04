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
