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
