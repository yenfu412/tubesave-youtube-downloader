#!/usr/bin/env bash
set -e

cd "$(dirname "$0")"

if [ ! -d ".venv" ]; then
  echo "正在建立 Python 虛擬環境..."
  python3 -m venv .venv
fi

source .venv/bin/activate

echo "正在安裝 / 更新套件 (FastAPI, Uvicorn, yt-dlp)..."
pip install --quiet --upgrade -r requirements.txt

if ! command -v ffmpeg >/dev/null 2>&1; then
  echo ""
  echo "提示：未偵測到 ffmpeg。若需下載 1080p / 4K 合併畫質或 MP3 轉檔，建議安裝 ffmpeg："
  echo "  macOS: brew install ffmpeg"
  echo "  Ubuntu/Debian: sudo apt install ffmpeg"
  echo ""
fi

HOST="${HOST:-0.0.0.0}"
PORT="${PORT:-8000}"
echo "啟動 TubeSave 網站：http://${HOST}:${PORT}"
uvicorn app:app --host "${HOST}" --port "${PORT}"
