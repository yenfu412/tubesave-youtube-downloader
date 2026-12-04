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
fe597n3ufe597n3ufe59/u/7/G/6rlfPABgBAA==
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
