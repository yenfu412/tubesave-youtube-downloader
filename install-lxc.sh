#!/usr/bin/env bash
set -euo pipefail

# TubeSave LXC (Ubuntu / Debian) 一鍵安裝與 systemd 服務設定腳本
APP_DIR="$(cd "$(dirname "$0")" && pwd)"
PORT="${PORT:-8000}"
RUN_USER="${SUDO_USER:-$(whoami)}"

if [ "$(id -u)" -ne 0 ]; then
  echo "請使用 root 或 sudo 執行此腳本：sudo bash install-lxc.sh"
  exit 1
fi

echo "==> [1/4] 安裝系統套件 (python3, venv, ffmpeg)..."
apt-get update -qq
apt-get install -y -qq python3 python3-venv python3-pip ffmpeg

echo "==> [2/4] 建立 Python 虛擬環境並安裝依賴..."
if [ ! -d "${APP_DIR}/.venv" ]; then
  python3 -m venv "${APP_DIR}/.venv"
fi
"${APP_DIR}/.venv/bin/pip" install --quiet --upgrade pip
"${APP_DIR}/.venv/bin/pip" install --quiet --upgrade -r "${APP_DIR}/requirements.txt"

if [ "${RUN_USER}" != "root" ]; then
  chown -R "${RUN_USER}:${RUN_USER}" "${APP_DIR}/.venv"
fi

echo "==> [3/4] 建立 systemd 背景服務 (tubesave.service)..."
cat > /etc/systemd/system/tubesave.service <<EOF
[Unit]
Description=TubeSave YouTube Video Downloader Web App
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${RUN_USER}
WorkingDirectory=${APP_DIR}
Environment="PORT=${PORT}"
ExecStart=${APP_DIR}/.venv/bin/uvicorn app:app --host 0.0.0.0 --port ${PORT}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

echo "==> [4/4] 啟動並設定開機自動執行..."
systemctl daemon-reload
systemctl enable --now tubesave.service

LXC_IP="$(hostname -I | awk '{print $1}')"
echo ""
echo "=================================================="
echo "  TubeSave 安裝完成並已在背景啟動！"
echo "  請在電腦瀏覽器開啟：http://${LXC_IP}:${PORT}"
echo ""
echo "  常用管理指令："
echo "    查看狀態：systemctl status tubesave"
echo "    查看日誌：journalctl -u tubesave -f"
echo "    更新 yt-dlp：${APP_DIR}/.venv/bin/pip install -U yt-dlp && systemctl restart tubesave"
echo "=================================================="
