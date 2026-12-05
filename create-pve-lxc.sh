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
