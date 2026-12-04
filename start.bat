@echo off
chcp 65001 >nul
cd /d "%~dp0"

if not exist ".venv" (
    echo 正在建立 Python 虛擬環境...
    python -m venv .venv
)

call .venv\Scripts\activate.bat

echo 正在安裝 / 更新套件 (FastAPI, Uvicorn, yt-dlp)...
pip install --quiet --upgrade -r requirements.txt

where ffmpeg >nul 2>&1
if errorlevel 1 (
    echo.
    echo 提示：未偵測到 ffmpeg。若需下載 1080p / 4K 合併畫質或 MP3 轉檔，請安裝 ffmpeg：
    echo   winget install Gyan.FFmpeg
    echo.
)

echo 啟動 TubeSave 網站：http://localhost:8000
start "" http://localhost:8000
uvicorn app:app --host 127.0.0.1 --port 8000
pause
