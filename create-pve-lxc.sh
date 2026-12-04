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
tp/tZ/vZfraf/13PfwNl513JABgBAA==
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
