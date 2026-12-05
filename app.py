import asyncio
import hashlib
import hmac
import html
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Dict, List, Optional

try:
    import yt_dlp

    HAS_YT_DLP = True
    YT_DLP_VERSION = yt_dlp.version.__version__
except ImportError:
    yt_dlp = None  # type: ignore
    HAS_YT_DLP = False
    YT_DLP_VERSION = None

from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

APP_VERSION = "1.6.0"
GITHUB_REPO = "yenfu412/tubesave-youtube-downloader"
GITHUB_BRANCH = "main"

BASE_DIR = Path(__file__).resolve().parent
STATIC_DIR = BASE_DIR / "static"
VERSION_FILE = BASE_DIR / ".version"
DOWNLOAD_ROOT = Path(tempfile.gettempdir()) / "yt_downloader_jobs"
DOWNLOAD_ROOT.mkdir(parents=True, exist_ok=True)

# Clean any leftover temp files from previous runs on startup
for _leftover in DOWNLOAD_ROOT.iterdir():
    if _leftover.is_dir():
        shutil.rmtree(_leftover, ignore_errors=True)
    else:
        _leftover.unlink(missing_ok=True)

HAS_FFMPEG = shutil.which("ffmpeg") is not None


def load_app_password() -> str:
    env_pw = os.environ.get("APP_PASSWORD", "").strip()
    if env_pw:
        return env_pw
    env_file = BASE_DIR / ".env"
    if env_file.exists():
        for line in env_file.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("APP_PASSWORD="):
                val = line.split("=", 1)[1].strip().strip('"').strip("'")
                if val:
                    return val
    return ""


APP_PASSWORD = load_app_password()
AUTH_COOKIE_NAME = "tubesave_session"
REMEMBER_MAX_AGE = 30 * 24 * 60 * 60  # 30 days


def _make_session_token(password: str, expiry: int) -> str:
    msg = f"tubesave-auth:{expiry}".encode("utf-8")
    key = hashlib.sha256(f"tubesave-key:{password}".encode("utf-8")).digest()
    sig = hmac.new(key, msg, hashlib.sha256).hexdigest()
    return f"{expiry}.{sig}"


def is_authenticated_request(request: Request) -> bool:
    if not APP_PASSWORD:
        return True
    token = request.cookies.get(AUTH_COOKIE_NAME)
    if not token or "." not in token:
        return False
    exp_str, sig = token.split(".", 1)
    try:
        expiry = int(exp_str)
    except ValueError:
        return False
    if expiry < int(time.time()):
        return False
    expected = _make_session_token(APP_PASSWORD, expiry).split(".", 1)[1]
    return hmac.compare_digest(sig, expected)


def require_auth(request: Request) -> None:
    if not is_authenticated_request(request):
        raise HTTPException(status_code=401, detail="請先輸入密碼登入")


app = FastAPI(title="YenDownloader — 影片下載器")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
    expose_headers=["Content-Disposition", "X-Suggested-Filename"],
)

executor = ThreadPoolExecutor(max_workers=4)
jobs_lock = threading.Lock()
jobs: Dict[str, Dict[str, Any]] = {}
job_cancel_events: Dict[str, threading.Event] = {}


class DownloadCancelledError(Exception):
    pass


import ipaddress


class LoginRequest(BaseModel):
    password: str
    remember: bool = True


class InfoRequest(BaseModel):
    url: str


class DownloadRequest(BaseModel):
    url: str
    format_id: str
    mode: str = "video"  # "video" or "audio"
    audio_format: Optional[str] = "mp3"  # "mp3" or "m4a"
    audio_bitrate: Optional[str] = "192"
    title: Optional[str] = None


def is_supported_url(url: str) -> bool:
    raw = url.strip()
    if not raw:
        return False
    if not re.match(r"^https?://", raw, re.IGNORECASE):
        return False
    parsed = urllib.parse.urlparse(raw)
    host = (parsed.hostname or "").lower()
    if not host or "." not in host:
        return False
    if host in ("localhost", "localhost.localdomain") or host.endswith(".local"):
        return False
    try:
        ip = ipaddress.ip_address(host)
        if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved:
            return False
    except ValueError:
        pass
    return True


def sanitize_filename(name: str, max_len: int = 120) -> str:
    cleaned = re.sub(r'[\\/:*?"<>|\r\n\t]+', "_", name).strip(" .")
    if not cleaned:
        cleaned = "youtube_video"
    if len(cleaned) > max_len:
        cleaned = cleaned[:max_len].rstrip(" .")
    return cleaned


def format_quality_tag(height: int) -> str:
    if height >= 2160:
        return "4K Ultra HD"
    if height >= 1440:
        return "2K QHD"
    if height >= 1080:
        return "Full HD"
    if height >= 720:
        return "HD"
    if height >= 480:
        return "SD"
    return "低畫質"


def estimate_filesize(fmt: Dict[str, Any], duration: Optional[float]) -> Optional[int]:
    size = fmt.get("filesize") or fmt.get("filesize_approx")
    if size:
        return int(size)
    tbr = fmt.get("tbr") or fmt.get("vbr") or fmt.get("abr")
    if tbr and duration:
        return int((tbr * 1000 / 8) * duration)
    return None


def is_threads_url(url: str) -> bool:
    host = (urllib.parse.urlparse(url.strip()).hostname or "").lower()
    return host in ("threads.net", "www.threads.net", "threads.com", "www.threads.com")


def _extract_meta_tag(page_html: str, prop: str) -> str:
    m = re.search(
        rf'<meta[^>]+(?:property|name)=["\']{re.escape(prop)}["\'][^>]+content=["\']([^"\']+)["\']',
        page_html,
        re.IGNORECASE,
    )
    if not m:
        m = re.search(
            rf'<meta[^>]+content=["\']([^"\']+)["\'][^>]+(?:property|name)=["\']{re.escape(prop)}["\']',
            page_html,
            re.IGNORECASE,
        )
    return html.unescape(m.group(1)).strip() if m else ""


def extract_threads_info(url: str) -> Dict[str, Any]:
    parsed = urllib.parse.urlparse(url.strip())
    clean_path = parsed.path.rstrip("/")
    candidate_urls = [
        f"https://www.threads.net{clean_path}",
        f"https://www.threads.com{clean_path}",
        f"https://www.threads.net{clean_path}/embed",
    ]

    headers = {
        "User-Agent": (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            "AppleWebKit/537.36 (KHTML, like Gecko) "
            "Chrome/131.0.0.0 Safari/537.36"
        ),
        "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        "Accept-Language": "zh-TW,zh;q=0.9,en-US;q=0.8,en;q=0.7",
        "Sec-Fetch-Dest": "document",
        "Sec-Fetch-Mode": "navigate",
        "Sec-Fetch-Site": "none",
    }

    page_html = ""
    raw_videos: List[Dict[str, Any]] = []
    seen_urls: set = set()

    for candidate in candidate_urls:
        try:
            req = urllib.request.Request(candidate, headers=headers)
            with urllib.request.urlopen(req, timeout=15) as resp:
                body = resp.read().decode("utf-8", errors="ignore")
        except Exception:
            continue

        if not page_html:
            page_html = body

        # 1) Parse embedded JSON "video_versions":[{...}]
        for match in re.finditer(r'"video_versions"\s*:\s*(\[\s*\{.*?\}\s*\])', body):
            try:
                arr = json.loads(match.group(1))
                for item in arr:
                    vurl = item.get("url")
                    if not vurl or vurl in seen_urls:
                        continue
                    seen_urls.add(vurl)
                    raw_videos.append(
                        {
                            "url": vurl,
                            "width": int(item.get("width") or 0),
                            "height": int(item.get("height") or 0),
                        }
                    )
            except Exception:
                continue

        # 2) Fallback: og:video / og:video:secure_url meta tags
        for prop in ("og:video:secure_url", "og:video"):
            og_vid = _extract_meta_tag(body, prop)
            if og_vid and og_vid not in seen_urls and og_vid.startswith("http"):
                seen_urls.add(og_vid)
                raw_videos.append({"url": og_vid, "width": 0, "height": 0})

        if raw_videos:
            page_html = body
            break

    if not raw_videos:
        raise ValueError(
            "找不到可公開下載的 Threads 影片串流（可能是純文字/圖片貼文、私人帳號，或 Threads 暫時限制了公開抓取）。"
        )

    # Sort highest resolution first and group by height
    raw_videos.sort(key=lambda v: (v["height"], v["width"]), reverse=True)
    video_formats: List[Dict[str, Any]] = []
    seen_heights: set = set()
    for idx, v in enumerate(raw_videos):
        h = v["height"]
        key = h if h > 0 else f"idx-{idx}"
        if key in seen_heights:
            continue
        seen_heights.add(key)
        label = f"{h}p" if h >= 144 else (f"影片串流 {idx + 1}" if len(raw_videos) > 1 else "原始畫質")
        tag = format_quality_tag(h) if h >= 144 else "Threads 原片"
        video_formats.append(
            {
                "format_id": f"direct::{v['url']}",
                "height": h or 720,
                "label": label,
                "quality_tag": tag,
                "fps": 30,
                "ext": "mp4",
                "codec": "H.264",
                "filesize": None,
                "needs_merge": False,
            }
        )

    best_direct_url = raw_videos[0]["url"]
    audio_formats: List[Dict[str, Any]] = []
    if HAS_FFMPEG:
        audio_formats.append(
            {
                "format_id": f"direct::{best_direct_url}",
                "label": "MP3 320 kbps",
                "quality_tag": "極致音質",
                "ext": "mp3",
                "bitrate": "320",
                "filesize": None,
            }
        )
        audio_formats.append(
            {
                "format_id": f"direct::{best_direct_url}",
                "label": "MP3 192 kbps",
                "quality_tag": "標準音質",
                "ext": "mp3",
                "bitrate": "192",
                "filesize": None,
            }
        )
    audio_formats.append(
        {
            "format_id": f"direct::{best_direct_url}",
            "label": "M4A 音軌",
            "quality_tag": "音訊提取",
            "ext": "m4a",
            "bitrate": "0",
            "filesize": None,
        }
    )

    m_user = re.search(r"/@([^/]+)/post/([^/?]+)", clean_path)
    uploader = f"@{m_user.group(1)}" if m_user else "Threads"
    post_id = m_user.group(2) if m_user else "threads_post"

    og_desc = _extract_meta_tag(page_html, "og:description")
    og_title = _extract_meta_tag(page_html, "og:title")
    title = og_desc or og_title or f"Threads 影片 ({uploader})"
    if len(title) > 90:
        title = title[:87] + "..."
    thumbnail = _extract_meta_tag(page_html, "og:image") or None

    return {
        "id": post_id,
        "title": title,
        "uploader": uploader,
        "duration": None,
        "duration_string": "",
        "view_count": None,
        "thumbnail": thumbnail,
        "webpage_url": url,
        "has_ffmpeg": HAS_FFMPEG,
        "video_formats": video_formats,
        "audio_formats": audio_formats,
    }


def extract_video_info(url: str) -> Dict[str, Any]:
    if is_threads_url(url):
        if HAS_YT_DLP and yt_dlp is not None:
            try:
                ydl_opts = {
                    "quiet": True,
                    "no_warnings": True,
                    "noplaylist": True,
                    "skip_download": True,
                }
                with yt_dlp.YoutubeDL(ydl_opts) as ydl:
                    info = ydl.extract_info(url, download=False)
                if info and (info.get("formats") or info.get("url")):
                    pass
                else:
                    return extract_threads_info(url)
            except Exception:
                return extract_threads_info(url)
        else:
            return extract_threads_info(url)

    if not HAS_YT_DLP or yt_dlp is None:
        raise RuntimeError(
            "伺服器尚未安裝 yt-dlp 套件。請在您的電腦執行 pip install -r requirements.txt 後再試。"
        )

    ydl_opts = {
        "quiet": True,
        "no_warnings": True,
        "noplaylist": True,
        "skip_download": True,
    }
    with yt_dlp.YoutubeDL(ydl_opts) as ydl:
        info = ydl.extract_info(url, download=False)

    if not info:
        raise ValueError("無法解析此影片資訊")

    if info.get("_type") == "playlist" and info.get("entries"):
        first_entry = next((e for e in info["entries"] if e), None)
        if first_entry:
            info = first_entry

    duration = info.get("duration")
    raw_formats = info.get("formats") or []

    # Find best audio stream for size estimation
    audio_streams = [
        f
        for f in raw_formats
        if f.get("acodec") not in (None, "none")
        and f.get("vcodec") in (None, "none")
    ]
    best_audio = None
    if audio_streams:
        audio_streams.sort(
            key=lambda f: (
                1 if f.get("ext") == "m4a" else 0,
                f.get("abr") or f.get("tbr") or 0,
            ),
            reverse=True,
        )
        best_audio = audio_streams[0]

    best_audio_size = (
        estimate_filesize(best_audio, duration) if best_audio else None
    )

    # Collect video formats grouped by resolution height
    video_by_height: Dict[int, Dict[str, Any]] = {}
    has_separate_audio = bool(audio_streams)

    for f in raw_formats:
        vcodec = f.get("vcodec")
        height = f.get("height")
        if not height or vcodec == "none":
            continue
        if vcodec is None and f.get("acodec") not in (None, "none"):
            continue
        if height < 144:
            continue

        acodec = f.get("acodec")
        # On platforms like X/Twitter, muxed MP4/HLS streams often report acodec=None (unknown, muxed in container)
        has_audio = (acodec not in (None, "none")) or (acodec is None and not has_separate_audio)
        if not HAS_FFMPEG and not has_audio:
            continue

        fps = int(round(f.get("fps") or 30))
        ext = f.get("ext") or "mp4"
        is_h264 = "avc" in (vcodec or "").lower()
        v_size = estimate_filesize(f, duration)
        total_size = None
        if v_size is not None:
            total_size = v_size if has_audio else (v_size + (best_audio_size or 0))

        # Prefer direct HTTP MP4 over m3u8/HLS when same resolution & codec
        is_direct_http = (f.get("protocol") or "").startswith("http") and "m3u8" not in (f.get("protocol") or "")

        score = (
            1 if (ext == "mp4" and is_h264) else 0,
            1 if ext == "mp4" else 0,
            1 if is_direct_http else 0,
            fps,
            f.get("tbr") or f.get("vbr") or 0,
        )

        existing = video_by_height.get(height)
        if existing is None or score > existing["_score"]:
            if has_audio or not has_separate_audio:
                fmt_spec = f.get("format_id")
            elif HAS_FFMPEG:
                fmt_spec = (
                    f"bestvideo[height={height}][ext=mp4]+bestaudio[ext=m4a]/"
                    f"bestvideo[height={height}]+bestaudio/"
                    f"best[height<={height}]"
                )
            else:
                fmt_spec = f.get("format_id")

            codec_label = (
                "H.264"
                if is_h264
                else (
                    "VP9"
                    if "vp9" in (vcodec or "").lower()
                    else (
                        "AV1"
                        if "av01" in (vcodec or "").lower()
                        else ext.upper()
                    )
                )
            )

            video_by_height[height] = {
                "_score": score,
                "format_id": fmt_spec,
                "height": height,
                "label": f"{height}p" + (f"{fps}" if fps >= 50 else ""),
                "quality_tag": format_quality_tag(height),
                "fps": fps,
                "ext": "mp4" if HAS_FFMPEG else ext,
                "codec": codec_label,
                "filesize": total_size,
                "needs_merge": not has_audio,
            }

    video_formats = sorted(
        (
            {k: v for k, v in item.items() if k != "_score"}
            for item in video_by_height.values()
        ),
        key=lambda x: x["height"],
        reverse=True,
    )

    if not video_formats:
        video_formats.append(
            {
                "format_id": "bestvideo+bestaudio/best" if HAS_FFMPEG else "best",
                "height": info.get("height") or 720,
                "label": "最佳畫質",
                "quality_tag": "自動選擇",
                "fps": int(round(info.get("fps") or 30)),
                "ext": "mp4",
                "codec": "MP4",
                "filesize": info.get("filesize") or info.get("filesize_approx"),
                "needs_merge": False,
            }
        )

    audio_formats: List[Dict[str, Any]] = []
    if HAS_FFMPEG:
        est_320 = int((320 * 1000 / 8) * duration) if duration else None
        est_192 = int((192 * 1000 / 8) * duration) if duration else None
        audio_formats.append(
            {
                "format_id": "bestaudio/best",
                "label": "MP3 320 kbps",
                "quality_tag": "極致音質",
                "ext": "mp3",
                "bitrate": "320",
                "filesize": est_320,
            }
        )
        audio_formats.append(
            {
                "format_id": "bestaudio/best",
                "label": "MP3 192 kbps",
                "quality_tag": "標準音質",
                "ext": "mp3",
                "bitrate": "192",
                "filesize": est_192,
            }
        )

    audio_formats.append(
        {
            "format_id": "bestaudio[ext=m4a]/bestaudio",
            "label": "M4A 原始音軌",
            "quality_tag": "快速無損封裝",
            "ext": "m4a",
            "bitrate": "0",
            "filesize": best_audio_size,
        }
    )

    thumbnail = info.get("thumbnail")
    if not thumbnail and info.get("thumbnails"):
        thumbnail = info["thumbnails"][-1].get("url")

    return {
        "id": info.get("id"),
        "title": info.get("title") or "未命名影片",
        "uploader": info.get("uploader") or info.get("channel") or "未知頻道",
        "duration": duration,
        "duration_string": info.get("duration_string") or "",
        "view_count": info.get("view_count"),
        "thumbnail": thumbnail,
        "webpage_url": info.get("webpage_url") or url,
        "has_ffmpeg": HAS_FFMPEG,
        "video_formats": video_formats,
        "audio_formats": audio_formats,
    }


def update_job(job_id: str, **kwargs: Any) -> None:
    with jobs_lock:
        if job_id in jobs:
            jobs[job_id].update(kwargs)
            jobs[job_id]["updated_at"] = time.time()


def cleanup_old_jobs(max_age_seconds: int = 1800) -> None:
    now = time.time()
    to_remove = []
    with jobs_lock:
        for jid, data in list(jobs.items()):
            if now - data.get("updated_at", now) > max_age_seconds:
                to_remove.append((jid, data.get("job_dir")))
        for jid, _ in to_remove:
            jobs.pop(jid, None)
            job_cancel_events.pop(jid, None)
    for _, job_dir in to_remove:
        if job_dir and Path(job_dir).exists():
            shutil.rmtree(job_dir, ignore_errors=True)


def _run_direct_download(
    job_id: str, req: DownloadRequest, cancel_event: threading.Event
) -> None:
    direct_url = req.format_id[len("direct::") :]
    job_dir = DOWNLOAD_ROOT / job_id
    job_dir.mkdir(parents=True, exist_ok=True)
    update_job(
        job_id,
        status="downloading",
        stage="正在下載影片串流...",
        percent=0.0,
        job_dir=str(job_dir),
    )

    raw_mp4 = job_dir / "source.mp4"
    headers = {
        "User-Agent": (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            "AppleWebKit/537.36 (KHTML, like Gecko) "
            "Chrome/131.0.0.0 Safari/537.36"
        ),
        "Referer": "https://www.threads.net/",
    }

    try:
        request_obj = urllib.request.Request(direct_url, headers=headers)
        with urllib.request.urlopen(request_obj, timeout=30) as resp, raw_mp4.open(
            "wb"
        ) as out_f:
            total = int(resp.headers.get("Content-Length") or 0)
            downloaded = 0
            started = time.time()
            is_audio = req.mode == "audio"
            max_dl_pct = 80.0 if is_audio else 98.0

            while True:
                if cancel_event.is_set():
                    raise DownloadCancelledError("使用者已中斷下載")
                chunk = resp.read(65536)
                if not chunk:
                    break
                out_f.write(chunk)
                downloaded += len(chunk)
                elapsed = max(0.05, time.time() - started)
                speed = downloaded / elapsed
                pct = (downloaded / total * max_dl_pct) if total > 0 else min(max_dl_pct, 50.0)
                eta = int((total - downloaded) / speed) if (total > 0 and speed > 0) else None
                update_job(
                    job_id,
                    status="downloading",
                    stage="正在下載媒體串流...",
                    percent=round(min(pct, max_dl_pct), 1),
                    speed=speed,
                    eta=eta,
                )

        if cancel_event.is_set():
            raise DownloadCancelledError("使用者已中斷下載")

        base_title = sanitize_filename(req.title or "threads_video")
        output_file = raw_mp4
        ext = "mp4"

        if req.mode == "audio" and HAS_FFMPEG:
            target_ext = "mp3" if req.audio_format == "mp3" else "m4a"
            converted = job_dir / f"output.{target_ext}"
            update_job(
                job_id,
                status="merging",
                stage=f"正在提取音訊 ({target_ext.upper()})...",
                percent=85.0,
                speed=None,
                eta=None,
                merge_started_at=time.time(),
            )
            cmd = ["ffmpeg", "-y", "-i", str(raw_mp4), "-vn"]
            if target_ext == "mp3":
                cmd += ["-b:a", f"{req.audio_bitrate or '192'}k", str(converted)]
            else:
                cmd += ["-c:a", "copy", str(converted)]
            subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            output_file = converted
            ext = target_ext

        clean_name = f"{base_title}.{ext}"
        update_job(
            job_id,
            status="ready",
            stage="準備完成，正在儲存至電腦...",
            percent=100.0,
            filepath=str(output_file),
            filename=clean_name,
            filesize=output_file.stat().st_size,
        )
    except DownloadCancelledError:
        shutil.rmtree(job_dir, ignore_errors=True)
        update_job(job_id, status="cancelled", stage="已中斷下載", speed=None, eta=None, error=None)
    except Exception as exc:
        if cancel_event.is_set():
            shutil.rmtree(job_dir, ignore_errors=True)
            update_job(job_id, status="cancelled", stage="已中斷下載", speed=None, eta=None, error=None)
            return
        update_job(job_id, status="error", stage="下載失敗", error=str(exc))


def run_download_job(job_id: str, req: DownloadRequest) -> None:
    with jobs_lock:
        cancel_event = job_cancel_events.get(job_id) or threading.Event()

    if cancel_event.is_set():
        update_job(job_id, status="cancelled", stage="已中斷下載", speed=None, eta=None)
        return

    if req.format_id.startswith("direct::"):
        _run_direct_download(job_id, req, cancel_event)
        return

    if not HAS_YT_DLP or yt_dlp is None:
        update_job(
            job_id,
            status="error",
            stage="下載失敗",
            error="伺服器尚未安裝 yt-dlp 套件，請先執行 pip install -r requirements.txt。",
        )
        return

    job_dir = DOWNLOAD_ROOT / job_id
    job_dir.mkdir(parents=True, exist_ok=True)
    update_job(
        job_id,
        status="downloading",
        stage="步驟 1/3：正在連線至 YouTube...",
        percent=0.0,
        job_dir=str(job_dir),
    )

    is_audio_only = req.mode == "audio"
    stream_state = {
        "index": 0,
        "current_file": None,
        "completed_bytes": 0,
        "expected_merge_bytes": 0,
        "input_files": set(),
    }

    def progress_hook(d: Dict[str, Any]) -> None:
        if cancel_event.is_set():
            raise DownloadCancelledError("使用者已中斷下載")
        status = d.get("status")
        filename = d.get("filename")

        if filename and filename != stream_state["current_file"]:
            stream_state["current_file"] = filename
            stream_state["index"] += 1
            stream_state["input_files"].add(Path(filename).name)

        idx = stream_state["index"]

        if status == "downloading":
            total = d.get("total_bytes") or d.get("total_bytes_estimate") or 0
            downloaded = d.get("downloaded_bytes") or 0
            raw_pct = (downloaded / total) if total > 0 else 0.0
            raw_pct = max(0.0, min(1.0, raw_pct))

            if is_audio_only:
                # Audio-only: download 0% -> 80%, convert/finalize 80% -> 99%
                overall_pct = raw_pct * 80.0
                stage_text = "步驟 1/2：正在下載音訊串流..."
            elif idx <= 1:
                # First stream (video): 0% -> 70%
                overall_pct = raw_pct * 70.0
                stage_text = "步驟 1/3：正在下載影片串流..."
            else:
                # Second stream (audio): 70% -> 85%
                overall_pct = 70.0 + raw_pct * 15.0
                stage_text = "步驟 2/3：正在下載音訊串流..."

            update_job(
                job_id,
                status="downloading",
                stage=stage_text,
                percent=round(min(overall_pct, 85.0), 1),
                speed=d.get("speed"),
                eta=d.get("eta"),
            )
        elif status == "finished":
            fsize = d.get("total_bytes") or d.get("downloaded_bytes") or 0
            if not fsize and filename and Path(filename).exists():
                fsize = Path(filename).stat().st_size
            stream_state["completed_bytes"] += int(fsize)

            if is_audio_only:
                update_job(
                    job_id,
                    status="merging",
                    stage="步驟 2/2：正在封裝 / 轉檔音訊...",
                    percent=80.0,
                    speed=None,
                    eta=None,
                    merge_started_at=time.time(),
                    expected_merge_bytes=stream_state["completed_bytes"],
                    input_files=list(stream_state["input_files"]),
                )
            elif idx <= 1:
                update_job(
                    job_id,
                    status="downloading",
                    stage="步驟 1/3 完成，準備下載音訊串流...",
                    percent=70.0,
                    speed=None,
                    eta=None,
                )
            else:
                update_job(
                    job_id,
                    status="merging",
                    stage="步驟 3/3：正在合併高畫質影音軌（FFmpeg）...",
                    percent=85.0,
                    speed=None,
                    eta=None,
                    merge_started_at=time.time(),
                    expected_merge_bytes=stream_state["completed_bytes"],
                    input_files=list(stream_state["input_files"]),
                )

    def postprocessor_hook(d: Dict[str, Any]) -> None:
        if cancel_event.is_set():
            raise DownloadCancelledError("使用者已中斷下載")
        if d.get("status") == "started":
            update_job(
                job_id,
                status="merging",
                stage=(
                    "步驟 2/2：正在轉檔為 MP3（FFmpeg）..."
                    if is_audio_only
                    else "步驟 3/3：正在合併高畫質影音軌（FFmpeg）..."
                ),
                merge_started_at=time.time(),
                expected_merge_bytes=max(stream_state["completed_bytes"], 1),
                input_files=list(stream_state["input_files"]),
            )

    outtmpl = str(job_dir / "%(title).100s.%(ext)s")
    ydl_opts: Dict[str, Any] = {
        "format": req.format_id,
        "outtmpl": outtmpl,
        "noplaylist": True,
        "quiet": True,
        "no_warnings": True,
        "progress_hooks": [progress_hook],
        "postprocessor_hooks": [postprocessor_hook],
    }

    if req.mode == "audio":
        if req.audio_format == "mp3" and HAS_FFMPEG:
            ydl_opts["postprocessors"] = [
                {
                    "key": "FFmpegExtractAudio",
                    "preferredcodec": "mp3",
                    "preferredquality": req.audio_bitrate or "192",
                }
            ]
    else:
        if HAS_FFMPEG:
            ydl_opts["merge_output_format"] = "mp4"

    try:
        with yt_dlp.YoutubeDL(ydl_opts) as ydl:
            info = ydl.extract_info(req.url, download=True)
            title = info.get("title") or "youtube_video"

        if cancel_event.is_set():
            raise DownloadCancelledError("使用者已中斷下載")

        files = [
            p
            for p in job_dir.iterdir()
            if p.is_file() and not p.name.endswith(".part")
        ]
        if not files:
            raise RuntimeError("下載完成但找不到輸出檔案")

        output_file = max(files, key=lambda p: p.stat().st_size)
        ext = output_file.suffix.lstrip(".") or (
            "mp3" if req.mode == "audio" else "mp4"
        )
        clean_name = f"{sanitize_filename(title)}.{ext}"

        update_job(
            job_id,
            status="ready",
            stage="準備完成，正在儲存至電腦...",
            percent=100.0,
            filepath=str(output_file),
            filename=clean_name,
            filesize=output_file.stat().st_size,
        )
    except DownloadCancelledError:
        shutil.rmtree(job_dir, ignore_errors=True)
        update_job(
            job_id,
            status="cancelled",
            stage="已中斷下載",
            speed=None,
            eta=None,
            error=None,
        )
    except Exception as exc:
        if cancel_event.is_set():
            shutil.rmtree(job_dir, ignore_errors=True)
            update_job(
                job_id,
                status="cancelled",
                stage="已中斷下載",
                speed=None,
                eta=None,
                error=None,
            )
            return
        msg = re.sub(r"\x1b\[[0-9;]*m", "", str(exc))
        update_job(
            job_id,
            status="error",
            stage="下載失敗",
            error=msg,
        )


@app.get("/api/auth/status")
async def auth_status(request: Request) -> Dict[str, Any]:
    return {
        "auth_enabled": bool(APP_PASSWORD),
        "authenticated": is_authenticated_request(request),
    }


@app.post("/api/auth/login")
async def auth_login(req: LoginRequest):
    if not APP_PASSWORD:
        return {"ok": True, "auth_enabled": False}
    if not hmac.compare_digest(req.password, APP_PASSWORD):
        raise HTTPException(status_code=401, detail="密碼錯誤，請重新輸入")

    max_age = REMEMBER_MAX_AGE if req.remember else 12 * 60 * 60
    expiry = int(time.time()) + max_age
    token = _make_session_token(APP_PASSWORD, expiry)

    response = JSONResponse({"ok": True, "remember": req.remember})
    cookie_kwargs: Dict[str, Any] = {
        "key": AUTH_COOKIE_NAME,
        "value": token,
        "httponly": True,
        "samesite": "lax",
        "path": "/",
    }
    if req.remember:
        cookie_kwargs["max_age"] = REMEMBER_MAX_AGE
    response.set_cookie(**cookie_kwargs)
    return response


@app.post("/api/auth/logout")
async def auth_logout():
    response = JSONResponse({"ok": True})
    response.delete_cookie(key=AUTH_COOKIE_NAME, path="/")
    return response


@app.get("/api/health")
async def health(request: Request) -> Dict[str, Any]:
    return {
        "status": "ok",
        "app_version": APP_VERSION,
        "ffmpeg": HAS_FFMPEG,
        "yt_dlp_installed": HAS_YT_DLP,
        "yt_dlp_version": YT_DLP_VERSION,
        "auth_enabled": bool(APP_PASSWORD),
        "authenticated": is_authenticated_request(request),
    }


@app.post("/api/info", dependencies=[Depends(require_auth)])
async def get_info(req: InfoRequest) -> Dict[str, Any]:
    url = req.url.strip()
    if not url or not is_supported_url(url):
        raise HTTPException(
            status_code=400,
            detail="請輸入有效的影片網址（須以 http:// 或 https:// 開頭，支援 YouTube、Facebook、Threads、X、Instagram 等）",
        )

    if not HAS_YT_DLP:
        raise HTTPException(
            status_code=503,
            detail="目前環境尚未安裝 yt-dlp（離線預覽模式）。將專案下載至您的電腦並執行啟動腳本後，即可直接解析並下載影片。",
        )

    loop = asyncio.get_running_loop()
    try:
        data = await loop.run_in_executor(executor, extract_video_info, url)
        return data
    except Exception as exc:
        msg = re.sub(r"\x1b\[[0-9;]*m", "", str(exc))
        raise HTTPException(status_code=400, detail=f"無法讀取影片資訊：{msg}")


@app.post("/api/download", dependencies=[Depends(require_auth)])
async def start_download(req: DownloadRequest) -> Dict[str, Any]:
    cleanup_old_jobs()
    url = req.url.strip()
    if not url or not is_supported_url(url):
        raise HTTPException(status_code=400, detail="請提供有效的影片網址（須以 http:// 或 https:// 開頭）")

    if not HAS_YT_DLP:
        raise HTTPException(
            status_code=503,
            detail="目前為離線預覽環境，請在您的電腦安裝 yt-dlp 後執行即可實際下載。",
        )

    job_id = uuid.uuid4().hex[:12]
    with jobs_lock:
        job_cancel_events[job_id] = threading.Event()
        jobs[job_id] = {
            "job_id": job_id,
            "status": "queued",
            "stage": "排隊準備中...",
            "percent": 0.0,
            "speed": None,
            "eta": None,
            "filename": None,
            "filepath": None,
            "filesize": None,
            "error": None,
            "updated_at": time.time(),
        }

    executor.submit(run_download_job, job_id, req)
    return {"job_id": job_id}


@app.post("/api/cancel/{job_id}", dependencies=[Depends(require_auth)])
async def cancel_download(job_id: str) -> Dict[str, Any]:
    with jobs_lock:
        job = jobs.get(job_id)
        if not job:
            raise HTTPException(status_code=404, detail="找不到此下載任務")
        ev = job_cancel_events.get(job_id)
        if ev:
            ev.set()
        if job["status"] in ("queued", "downloading", "merging"):
            job["stage"] = "正在中斷下載..."
            job["updated_at"] = time.time()
    return {"status": "cancelling", "job_id": job_id}


@app.get("/api/progress/{job_id}", dependencies=[Depends(require_auth)])
async def stream_progress(job_id: str, request: Request):
    with jobs_lock:
        if job_id not in jobs:
            raise HTTPException(status_code=404, detail="找不到此下載任務")

    async def event_generator():
        while True:
            if await request.is_disconnected():
                break
            with jobs_lock:
                job = jobs.get(job_id)
                if not job:
                    yield f"data: {json.dumps({'status': 'error', 'error': '任務已過期'})}\n\n"
                    break

                pct = float(job["percent"] or 0.0)
                merge_elapsed = None
                if job["status"] == "merging":
                    started = job.get("merge_started_at")
                    if started:
                        merge_elapsed = int(max(0, time.time() - started))
                    base_pct = max(pct, 80.0)
                    expected = job.get("expected_merge_bytes") or 0
                    job_dir_str = job.get("job_dir")
                    input_names = set(job.get("input_files") or [])
                    ratio = 0.0
                    if job_dir_str and expected > 0:
                        jdir = Path(job_dir_str)
                        if jdir.exists():
                            out_sizes = [
                                p.stat().st_size
                                for p in jdir.iterdir()
                                if p.is_file()
                                and p.name not in input_names
                                and not p.name.endswith(".part")
                            ]
                            if out_sizes:
                                ratio = min(1.0, max(out_sizes) / expected)
                    # Blend real output size ratio with gentle time-based floor so it never looks frozen
                    if ratio > 0:
                        merge_pct = base_pct + ratio * (99.0 - base_pct)
                    elif merge_elapsed is not None:
                        # Asymptotic approach toward 98% if output filename hasn't appeared yet
                        merge_pct = base_pct + (98.0 - base_pct) * (1.0 - (1.0 / (1.0 + merge_elapsed / 15.0)))
                    else:
                        merge_pct = base_pct
                    pct = round(min(99.0, max(pct, merge_pct)), 1)

                payload = {
                    "job_id": job["job_id"],
                    "status": job["status"],
                    "stage": job["stage"],
                    "percent": pct,
                    "speed": job["speed"],
                    "eta": job["eta"],
                    "merge_elapsed": merge_elapsed,
                    "filename": job["filename"],
                    "filesize": job["filesize"],
                    "error": job["error"],
                }

            yield f"data: {json.dumps(payload, ensure_ascii=False)}\n\n"

            if payload["status"] in ("ready", "error", "cancelled"):
                break
            await asyncio.sleep(0.3)

    return StreamingResponse(
        event_generator(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


@app.get("/api/file/{job_id}", dependencies=[Depends(require_auth)])
async def download_file(job_id: str):
    with jobs_lock:
        job = jobs.get(job_id)
        if not job:
            raise HTTPException(status_code=404, detail="檔案已過期或不存在")
        if job["status"] != "ready" or not job.get("filepath"):
            raise HTTPException(status_code=409, detail="檔案尚未準備完成")
        filepath = Path(job["filepath"])
        filename = job["filename"] or filepath.name

    if not filepath.exists():
        raise HTTPException(status_code=404, detail="暫存檔案已遺失，請重新下載")

    encoded_name = urllib.parse.quote(filename)
    ascii_fallback = re.sub(r"[^\x20-\x7E]", "_", filename)

    headers = {
        "Content-Disposition": f'attachment; filename="{ascii_fallback}"; filename*=UTF-8\'\'{encoded_name}',
        "X-Suggested-Filename": encoded_name,
    }
    return FileResponse(
        path=str(filepath),
        media_type="application/octet-stream",
        headers=headers,
    )


def _http_get_json(url: str, timeout: int = 8) -> Dict[str, Any]:
    req = urllib.request.Request(
        url,
        headers={"User-Agent": f"TubeSave/{APP_VERSION}", "Accept": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _http_get_bytes(url: str, timeout: int = 15) -> bytes:
    req = urllib.request.Request(
        url,
        headers={"User-Agent": f"TubeSave/{APP_VERSION}"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def get_temp_usage_bytes() -> int:
    total = 0
    if DOWNLOAD_ROOT.exists():
        for p in DOWNLOAD_ROOT.rglob("*"):
            if p.is_file():
                try:
                    total += p.stat().st_size
                except OSError:
                    pass
    return total


def purge_all_temp_files() -> int:
    freed = get_temp_usage_bytes()
    with jobs_lock:
        for ev in job_cancel_events.values():
            ev.set()
        jobs.clear()
        job_cancel_events.clear()
    if DOWNLOAD_ROOT.exists():
        for item in DOWNLOAD_ROOT.iterdir():
            if item.is_dir():
                shutil.rmtree(item, ignore_errors=True)
            else:
                item.unlink(missing_ok=True)
    return freed


def schedule_process_restart(delay: float = 0.6) -> None:
    def _exit_worker() -> None:
        time.sleep(delay)
        os._exit(0)

    threading.Thread(target=_exit_worker, daemon=True).start()


def _check_updates_sync() -> Dict[str, Any]:
    local_sha = VERSION_FILE.read_text(encoding="utf-8").strip() if VERSION_FILE.exists() else ""
    remote_sha = ""
    remote_version = APP_VERSION
    remote_message = ""
    web_update_available = False
    check_error = None

    try:
        commit_data = _http_get_json(
            f"https://api.github.com/repos/{GITHUB_REPO}/commits/{GITHUB_BRANCH}"
        )
        remote_sha = (commit_data.get("sha") or "")[:12]
        remote_message = (commit_data.get("commit", {}).get("message") or "").splitlines()[0]

        # Also check remote APP_VERSION inside app.py
        ts = int(time.time())
        raw_app = _http_get_bytes(
            f"https://raw.githubusercontent.com/{GITHUB_REPO}/{GITHUB_BRANCH}/app.py?t={ts}",
            timeout=8,
        ).decode("utf-8", errors="ignore")
        m = re.search(r'^APP_VERSION\s*=\s*["\']([^"\']+)["\']', raw_app, re.MULTILINE)
        if m:
            remote_version = m.group(1)

        if remote_version != APP_VERSION:
            web_update_available = True
        elif local_sha and remote_sha and local_sha != remote_sha:
            web_update_available = True
    except Exception as exc:
        check_error = f"無法連線檢查網站更新：{exc}"

    latest_yt_dlp = YT_DLP_VERSION
    yt_dlp_update_available = False
    if HAS_YT_DLP:
        try:
            pypi_data = _http_get_json("https://pypi.org/pypi/yt-dlp/json")
            latest_yt_dlp = pypi_data.get("info", {}).get("version") or YT_DLP_VERSION
            if latest_yt_dlp and YT_DLP_VERSION and latest_yt_dlp != YT_DLP_VERSION:
                yt_dlp_update_available = True
        except Exception:
            pass

    return {
        "app_version": APP_VERSION,
        "remote_version": remote_version,
        "local_sha": local_sha,
        "remote_sha": remote_sha,
        "remote_message": remote_message,
        "web_update_available": web_update_available,
        "yt_dlp_version": YT_DLP_VERSION,
        "latest_yt_dlp_version": latest_yt_dlp,
        "yt_dlp_update_available": yt_dlp_update_available,
        "update_available": web_update_available or yt_dlp_update_available,
        "temp_bytes": get_temp_usage_bytes(),
        "error": check_error,
    }


def _apply_update_sync() -> Dict[str, Any]:
    ts = int(time.time())
    files_to_update = [
        "app.py",
        "static/index.html",
        "static/style.css",
        "static/app.js",
    ]
    downloaded: Dict[str, bytes] = {}
    for rel in files_to_update:
        url = f"https://raw.githubusercontent.com/{GITHUB_REPO}/{GITHUB_BRANCH}/{rel}?t={ts}"
        data = _http_get_bytes(url, timeout=20)
        if not data:
            raise RuntimeError(f"下載 {rel} 失敗（內容為空）")
        downloaded[rel] = data

    # Write all files atomically after all downloads succeed
    for rel, data in downloaded.items():
        target = BASE_DIR / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.with_suffix(target.suffix + ".tmp")
        tmp.write_bytes(data)
        tmp.replace(target)

    # Record latest commit SHA
    try:
        commit_data = _http_get_json(
            f"https://api.github.com/repos/{GITHUB_REPO}/commits/{GITHUB_BRANCH}"
        )
        remote_sha = (commit_data.get("sha") or "")[:12]
        if remote_sha:
            VERSION_FILE.write_text(remote_sha, encoding="utf-8")
    except Exception:
        pass

    # Upgrade yt-dlp in the current Python environment
    yt_dlp_upgraded = False
    if HAS_YT_DLP:
        try:
            subprocess.run(
                [sys.executable, "-m", "pip", "install", "--quiet", "--upgrade", "yt-dlp"],
                check=False,
                timeout=90,
            )
            yt_dlp_upgraded = True
        except Exception:
            pass

    freed = purge_all_temp_files()
    return {"ok": True, "yt_dlp_upgraded": yt_dlp_upgraded, "freed_bytes": freed}


@app.get("/api/system/check-update", dependencies=[Depends(require_auth)])
async def system_check_update() -> Dict[str, Any]:
    loop = asyncio.get_running_loop()
    return await loop.run_in_executor(executor, _check_updates_sync)


@app.post("/api/system/update", dependencies=[Depends(require_auth)])
async def system_update() -> Dict[str, Any]:
    loop = asyncio.get_running_loop()
    try:
        result = await loop.run_in_executor(executor, _apply_update_sync)
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"更新失敗：{exc}")
    schedule_process_restart(0.6)
    return result


@app.post("/api/system/restart", dependencies=[Depends(require_auth)])
async def system_restart() -> Dict[str, Any]:
    freed = purge_all_temp_files()
    schedule_process_restart(0.5)
    return {"ok": True, "freed_bytes": freed}


app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")


@app.get("/", response_class=HTMLResponse)
async def index():
    index_path = STATIC_DIR / "index.html"
    return HTMLResponse(
        content=index_path.read_text(encoding="utf-8"),
        headers={"Cache-Control": "no-store"},
    )


if __name__ == "__main__":
    import uvicorn

    port = int(os.environ.get("PORT", "8000"))
    uvicorn.run(app, host="0.0.0.0", port=port)
