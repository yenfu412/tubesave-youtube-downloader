# TubeSave — YouTube 影片畫質下載器

一個簡潔的網頁版 YouTube 影片下載工具，支援貼上網址解析、自由挑選畫質（4K / 2K / 1080p / 720p / 480p / 360p）或純音訊（MP3 / M4A），並可於電腦選擇儲存資料夾。

## Proxmox VE (PVE) 一鍵建立 LXC 並安裝

在 **PVE 主機 Shell** 以 `root` 執行以下指令，即可自動下載 Debian 12 範本、建立 LXC 容器、安裝 Python / FFmpeg / yt-dlp 並設定開機自動啟動：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/yenfu412/tubesave-youtube-downloader/main/create-pve-lxc.sh)
```

### 自訂 LXC 規格（選填）

```bash
CTID=205 HOSTNAME=tubesave STORAGE=local-lvm BRIDGE=vmbr0 \
NET_IP=192.168.1.50/24 GATEWAY=192.168.1.1 PORT=8000 \
bash <(curl -fsSL https://raw.githubusercontent.com/yenfu412/tubesave-youtube-downloader/main/create-pve-lxc.sh)
```

### 常用維護指令（在 PVE 主機執行）

```bash
pct exec <CTID> -- systemctl status tubesave   # 查看服務狀態
pct exec <CTID> -- tubesave-update             # 更新 yt-dlp 並重啟服務
pct enter <CTID>                               # 進入 LXC 容器
```

---

## 功能特色

- **一鍵貼上並解析**：支援一般 YouTube 影片、Shorts、`youtu.be` 短網址與 YouTube Music 連結。
- **多畫質與純音訊切換**：自動列出影片所有可用解析度、幀率（FPS）與預估檔案大小；另提供 MP3（320 / 192 kbps）與 M4A 音軌下載。
- **自訂電腦儲存位置**：在 Chrome / Edge（HTTPS 或 localhost）支援原生「另存新檔」視窗；於區網 HTTP 連線時可搭配瀏覽器「下載前詢問每個檔案的儲存位置」使用。
- **即時進度顯示**：透過 Server-Sent Events 即時呈現下載百分比、速度、剩餘時間與影音軌合併狀態。

## 本機電腦執行（Windows / macOS / Linux）

- **Windows**：安裝 Python 3.10+ 與 FFmpeg（`winget install Gyan.FFmpeg`）後雙擊 `start.bat`。
- **macOS / Linux**：安裝 Python 3.10+ 與 FFmpeg 後執行 `./start.sh`。
- **既有 Ubuntu/Debian LXC**：執行 `sudo bash install-lxc.sh`。

> 請僅下載您擁有合法使用權或個人備份用途的影片內容。
