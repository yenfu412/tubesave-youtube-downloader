(() => {
  const authGate = document.getElementById("authGate");
  const appShell = document.getElementById("appShell");
  const loginForm = document.getElementById("loginForm");
  const loginPassword = document.getElementById("loginPassword");
  const togglePwBtn = document.getElementById("togglePwBtn");
  const rememberCheckbox = document.getElementById("rememberCheckbox");
  const loginError = document.getElementById("loginError");
  const loginErrorText = document.getElementById("loginErrorText");
  const loginBtn = document.getElementById("loginBtn");
  const logoutBtn = document.getElementById("logoutBtn");
  const checkUpdateBtn = document.getElementById("checkUpdateBtn");
  const restartBtn = document.getElementById("restartBtn");
  const systemBanner = document.getElementById("systemBanner");
  const systemBannerText = document.getElementById("systemBannerText");
  const applyUpdateBtn = document.getElementById("applyUpdateBtn");
  const closeSystemBannerBtn = document.getElementById("closeSystemBannerBtn");

  const parseForm = document.getElementById("parseForm");
  const urlInput = document.getElementById("urlInput");
  const pasteBtn = document.getElementById("pasteBtn");
  const clearBtn = document.getElementById("clearBtn");
  const parseBtn = document.getElementById("parseBtn");
  const parseBtnLabel = parseBtn.querySelector(".btn-label");
  const parseSpinner = parseBtn.querySelector(".spinner");

  const ffmpegBadge = document.getElementById("ffmpegBadge");
  const errorBanner = document.getElementById("errorBanner");
  const errorText = document.getElementById("errorText");
  const offlineNotice = document.getElementById("offlineNotice");
  const demoPreviewBtn = document.getElementById("demoPreviewBtn");

  const resultSection = document.getElementById("resultSection");
  const videoThumb = document.getElementById("videoThumb");
  const videoDuration = document.getElementById("videoDuration");
  const videoTitle = document.getElementById("videoTitle");
  const videoUploader = document.getElementById("videoUploader");
  const videoViews = document.getElementById("videoViews");
  const videoLink = document.getElementById("videoLink");

  const tabVideo = document.getElementById("tabVideo");
  const tabAudio = document.getElementById("tabAudio");
  const formatHint = document.getElementById("formatHint");
  const formatList = document.getElementById("formatList");

  const progressPanel = document.getElementById("progressPanel");
  const progressStage = document.getElementById("progressStage");
  const progressPercent = document.getElementById("progressPercent");
  const progressBar = document.getElementById("progressBar");
  const progressSpeed = document.getElementById("progressSpeed");
  const progressEta = document.getElementById("progressEta");
  const cancelBtn = document.getElementById("cancelBtn");

  const readyPanel = document.getElementById("readyPanel");
  const readyFileMeta = document.getElementById("readyFileMeta");
  const directDownloadLink = document.getElementById("directDownloadLink");

  const saveModeText = document.getElementById("saveModeText");
  const downloadBtn = document.getElementById("downloadBtn");
  const downloadBtnText = document.getElementById("downloadBtnText");

  const supportsFilePicker = typeof window.showSaveFilePicker === "function";

  let currentVideo = null;
  let currentMode = "video";
  let selectedIndex = 0;
  let isDownloading = false;
  let isDemoMode = false;
  let currentJobId = null;
  let currentEventSource = null;
  let cancelRequested = false;

  if (!supportsFilePicker) {
    saveModeText.textContent =
      "將透過瀏覽器下載；可在瀏覽器設定中開啟「下載前詢問儲存位置」自訂資料夾";
    downloadBtnText.textContent = "下載至電腦";
  }

  function formatBytes(bytes) {
    if (!bytes || bytes <= 0) return "大小預估中";
    const units = ["B", "KB", "MB", "GB"];
    let i = 0;
    let val = bytes;
    while (val >= 1024 && i < units.length - 1) {
      val /= 1024;
      i++;
    }
    return `${val.toFixed(val >= 100 ? 0 : 1)} ${units[i]}`;
  }

  function formatViews(count) {
    if (!count) return "觀看次數未知";
    if (count >= 100000000) return `${(count / 100000000).toFixed(1)} 億次觀看`;
    if (count >= 10000) return `${(count / 10000).toFixed(1)} 萬次觀看`;
    return `${count.toLocaleString("zh-TW")} 次觀看`;
  }

  function formatDuration(seconds, str) {
    if (str) return str;
    if (!seconds) return "LIVE";
    const h = Math.floor(seconds / 3600);
    const m = Math.floor((seconds % 3600) / 60);
    const s = Math.floor(seconds % 60);
    const pad = (n) => String(n).padStart(2, "0");
    return h > 0 ? `${h}:${pad(m)}:${pad(s)}` : `${m}:${pad(s)}`;
  }

  function sanitizeClientFilename(name) {
    return (
      name
        .replace(/[\\/:*?"<>|\r\n\t]+/g, "_")
        .trim()
        .slice(0, 100) || "youtube_video"
    );
  }

  function showError(msg) {
    errorText.textContent = msg;
    errorBanner.classList.remove("hidden");
  }

  function clearError() {
    errorBanner.classList.add("hidden");
    errorText.textContent = "";
  }

  function setParsing(loading) {
    parseBtn.disabled = loading;
    parseBtnLabel.textContent = loading ? "解析中…" : "解析影片";
    parseSpinner.classList.toggle("hidden", !loading);
  }

  function updateClearButton() {
    clearBtn.classList.toggle("hidden", urlInput.value.trim().length === 0);
  }

  function showAuthGate() {
    appShell.classList.add("hidden");
    authGate.classList.remove("hidden");
    loginError.classList.add("hidden");
    loginPassword.value = "";
    setTimeout(() => loginPassword.focus(), 50);
  }

  function showAppShell(authEnabled) {
    authGate.classList.add("hidden");
    appShell.classList.remove("hidden");
    logoutBtn.classList.toggle("hidden", !authEnabled);
  }

  async function checkHealth() {
    try {
      const res = await fetch("/api/health");
      const data = await res.json();

      if (data.auth_enabled && !data.authenticated) {
        showAuthGate();
      } else {
        showAppShell(Boolean(data.auth_enabled));
      }

      const footerVersion = document.getElementById("footerVersion");
      if (footerVersion && data.app_version) {
        footerVersion.textContent = `YenDownloader v${data.app_version}${data.yt_dlp_version ? ` · yt-dlp ${data.yt_dlp_version}` : ""}`;
      }

      if (data.yt_dlp_installed && data.ffmpeg) {
        ffmpegBadge.textContent = "已就緒 · 支援 4K / MP3 合併";
        ffmpegBadge.classList.add("ready");
      } else if (data.yt_dlp_installed && !data.ffmpeg) {
        ffmpegBadge.textContent = "已就緒 · 建議安裝 FFmpeg 以支援 1080p+";
      } else {
        ffmpegBadge.textContent = "離線預覽模式";
        offlineNotice.classList.remove("hidden");
      }
    } catch {
      showAppShell(false);
      ffmpegBadge.textContent = "無法連線至本機服務";
    }
  }

  loginForm.addEventListener("submit", async (e) => {
    e.preventDefault();
    const password = loginPassword.value;
    if (!password) return;

    loginBtn.disabled = true;
    loginBtn.textContent = "驗證中…";
    loginError.classList.add("hidden");

    try {
      const res = await fetch("/api/auth/login", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          password,
          remember: rememberCheckbox.checked,
        }),
      });
      const data = await res.json();
      if (!res.ok) {
        throw new Error(data.detail || "密碼錯誤，請再試一次");
      }
      showAppShell(true);
    } catch (err) {
      loginErrorText.textContent = err.message || "密碼驗證失敗";
      loginError.classList.remove("hidden");
      loginPassword.select();
    } finally {
      loginBtn.disabled = false;
      loginBtn.textContent = "進入網站";
    }
  });

  togglePwBtn.addEventListener("click", () => {
    const isPassword = loginPassword.type === "password";
    loginPassword.type = isPassword ? "text" : "password";
    loginPassword.focus();
  });

  logoutBtn.addEventListener("click", async () => {
    try {
      await fetch("/api/auth/logout", { method: "POST" });
    } catch {
      // ignore
    }
    showAuthGate();
  });

  function showSystemBanner(message, showUpdateAction = false) {
    systemBannerText.textContent = message;
    applyUpdateBtn.classList.toggle("hidden", !showUpdateAction);
    applyUpdateBtn.disabled = false;
    applyUpdateBtn.textContent = "立即更新並重啟";
    systemBanner.classList.remove("hidden");
  }

  closeSystemBannerBtn.addEventListener("click", () => {
    systemBanner.classList.add("hidden");
  });

  async function waitForServerAndReload(label) {
    showSystemBanner(`${label}，正在等待服務重新啟動…`, false);
    // Give the backend a moment to exit before polling
    await new Promise((r) => setTimeout(r, 1400));
    for (let i = 0; i < 30; i++) {
      try {
        const res = await fetch(`/api/health?t=${Date.now()}`, { cache: "no-store" });
        if (res.ok) {
          showSystemBanner("服務已重新啟動，正在重新載入頁面…", false);
          setTimeout(() => window.location.reload(), 400);
          return;
        }
      } catch {
        // Server still restarting
      }
      await new Promise((r) => setTimeout(r, 800));
    }
    showSystemBanner("服務重啟時間較長，請稍後手動重新整理頁面（F5）。", false);
    checkUpdateBtn.disabled = false;
    restartBtn.disabled = false;
  }

  checkUpdateBtn.addEventListener("click", async () => {
    checkUpdateBtn.disabled = true;
    checkUpdateBtn.textContent = "檢查中…";
    try {
      const res = await fetch("/api/system/check-update");
      if (res.status === 401) {
        showAuthGate();
        return;
      }
      const data = await res.json();
      if (!res.ok) {
        throw new Error(data.detail || "檢查更新失敗");
      }

      if (data.error) {
        showSystemBanner(data.error, false);
        return;
      }

      const tempNote =
        data.temp_bytes > 0 ? `（目前暫存空間：${formatBytes(data.temp_bytes)}）` : "";

      if (data.update_available) {
        const parts = [];
        if (data.web_update_available) {
          parts.push(`網站新版 v${data.remote_version}`);
        }
        if (data.yt_dlp_update_available) {
          parts.push(`yt-dlp ${data.latest_yt_dlp_version}`);
        }
        showSystemBanner(
          `發現可用更新：${parts.join("、")}（目前網站 v${data.app_version}）${tempNote}`,
          true
        );
      } else {
        showSystemBanner(
          `目前已是最新版本（網站 v${data.app_version}${data.yt_dlp_version ? ` · yt-dlp ${data.yt_dlp_version}` : ""}）${tempNote}`,
          false
        );
      }
    } catch (err) {
      showSystemBanner(err.message || "無法檢查更新，請稍後再試", false);
    } finally {
      checkUpdateBtn.disabled = false;
      checkUpdateBtn.textContent = "檢查更新";
    }
  });

  applyUpdateBtn.addEventListener("click", async () => {
    applyUpdateBtn.disabled = true;
    applyUpdateBtn.textContent = "更新中…";
    checkUpdateBtn.disabled = true;
    restartBtn.disabled = true;
    showSystemBanner("正在下載最新版網站檔案並更新 yt-dlp，請勿關閉視窗…", false);

    try {
      const res = await fetch("/api/system/update", { method: "POST" });
      if (res.status === 401) {
        showAuthGate();
        return;
      }
      const data = await res.json();
      if (!res.ok) {
        throw new Error(data.detail || "更新失敗");
      }
      await waitForServerAndReload("更新完成");
    } catch (err) {
      showSystemBanner(err.message || "更新過程發生錯誤", false);
      checkUpdateBtn.disabled = false;
      restartBtn.disabled = false;
    }
  });

  restartBtn.addEventListener("click", async () => {
    const confirmed = window.confirm(
      "確定要重啟整個網站服務嗎？\n這會中斷所有進行中的下載任務並清除暫存檔以釋放空間。"
    );
    if (!confirmed) return;

    restartBtn.disabled = true;
    checkUpdateBtn.disabled = true;
    showSystemBanner("正在清除暫存檔並重啟網站服務…", false);

    try {
      const res = await fetch("/api/system/restart", { method: "POST" });
      if (res.status === 401) {
        showAuthGate();
        return;
      }
      const data = await res.json();
      const freedText =
        data.freed_bytes > 0
          ? `已釋放 ${formatBytes(data.freed_bytes)} 暫存空間`
          : "已清除暫存任務";
      await waitForServerAndReload(freedText);
    } catch {
      // Even if connection drops immediately on restart, poll until back up
      await waitForServerAndReload("已送出重啟指令");
    }
  });

  function renderFormats() {
    if (!currentVideo) return;
    const list =
      currentMode === "video"
        ? currentVideo.video_formats
        : currentVideo.audio_formats;

    formatHint.textContent =
      currentMode === "video"
        ? `共 ${list.length} 種可用畫質`
        : `共 ${list.length} 種音訊格式`;

    formatList.innerHTML = "";
    selectedIndex = 0;

    if (!list || list.length === 0) {
      formatList.innerHTML =
        '<p style="grid-column: 1 / -1; color: var(--ink-muted); font-size: 0.9rem;">此模式目前沒有可用的格式。</p>';
      downloadBtn.disabled = true;
      return;
    }

    downloadBtn.disabled = false;

    list.forEach((fmt, idx) => {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "format-option" + (idx === selectedIndex ? " selected" : "");
      btn.setAttribute("role", "radio");
      btn.setAttribute("aria-checked", idx === selectedIndex ? "true" : "false");

      const subText =
        currentMode === "video"
          ? `${(fmt.ext || "mp4").toUpperCase()} · ${fmt.codec || "H.264"}${fmt.fps ? ` · ${fmt.fps}fps` : ""}`
          : `${(fmt.ext || "mp3").toUpperCase()} · 純音訊`;

      btn.innerHTML = `
        <div class="format-left">
          <span class="radio-dot" aria-hidden="true"></span>
          <div class="format-main">
            <div class="format-title-row">
              <span class="format-res">${fmt.label}</span>
              <span class="quality-badge">${fmt.quality_tag}</span>
            </div>
            <span class="format-sub">${subText}</span>
          </div>
        </div>
        <span class="format-size">${formatBytes(fmt.filesize)}</span>
      `;

      btn.addEventListener("click", () => {
        if (isDownloading) return;
        selectedIndex = idx;
        formatList.querySelectorAll(".format-option").forEach((el, i) => {
          const active = i === idx;
          el.classList.toggle("selected", active);
          el.setAttribute("aria-checked", active ? "true" : "false");
        });
      });

      formatList.appendChild(btn);
    });
  }

  function renderVideo(data, demo = false) {
    currentVideo = data;
    isDemoMode = demo;
    currentMode = "video";

    tabVideo.classList.add("active");
    tabVideo.setAttribute("aria-selected", "true");
    tabAudio.classList.remove("active");
    tabAudio.setAttribute("aria-selected", "false");

    videoThumb.src = data.thumbnail || "";
    videoDuration.textContent = formatDuration(data.duration, data.duration_string);
    videoTitle.textContent = data.title;
    videoUploader.textContent = data.uploader;
    videoViews.textContent = formatViews(data.view_count);
    videoLink.href = data.webpage_url || "#";

    progressPanel.classList.add("hidden");
    readyPanel.classList.add("hidden");
    resultSection.classList.remove("hidden");
    renderFormats();
  }

  async function parseUrl(url) {
    clearError();
    if (!url.trim()) {
      showError("請先貼上 YouTube 影片網址");
      return;
    }

    setParsing(true);
    try {
      const res = await fetch("/api/info", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: url.trim() }),
      });
      if (res.status === 401) {
        showAuthGate();
        return;
      }
      const data = await res.json();
      if (!res.ok) {
        throw new Error(data.detail || "無法解析此影片網址");
      }
      renderVideo(data, false);
    } catch (err) {
      showError(err.message || "解析失敗，請確認網址是否正確");
    } finally {
      setParsing(false);
    }
  }

  function setProgressUI({ status, stage, percent, speed, eta, merge_elapsed }) {
    progressPanel.classList.remove("hidden");
    progressStage.textContent = stage || "處理中…";
    const pct = Math.max(0, Math.min(100, Number(percent || 0)));
    progressPercent.textContent = `${pct.toFixed(pct === 100 ? 0 : 1)}%`;
    progressBar.style.width = `${pct}%`;
    progressBar.classList.toggle("merging", status === "merging");

    if (status === "merging") {
      progressSpeed.textContent = "FFmpeg 正在封裝合併，請稍候…";
      progressEta.textContent =
        merge_elapsed !== null && merge_elapsed !== undefined
          ? `已處理 ${merge_elapsed} 秒`
          : "";
    } else {
      progressSpeed.textContent = speed ? `速度 ${formatBytes(speed)}/s` : "";
      progressEta.textContent =
        eta !== null && eta !== undefined && eta > 0 ? `預估剩餘 ${eta} 秒` : "";
    }
  }

  async function saveCompletedFile(jobId, fileHandle, fallbackName, filesize) {
    const fileUrl = `/api/file/${jobId}`;

    // Always expose a direct clickable download link as reliable fallback
    directDownloadLink.href = fileUrl;
    directDownloadLink.setAttribute("download", fallbackName || "");
    readyFileMeta.textContent = `${fallbackName || "video"}${filesize ? ` · ${formatBytes(filesize)}` : ""}`;
    readyPanel.classList.remove("hidden");

    if (fileHandle) {
      setProgressUI({
        stage: "正在寫入您選擇的電腦資料夾…",
        percent: 100,
      });
      const response = await fetch(fileUrl);
      if (!response.ok) {
        throw new Error("無法取得已下載的檔案");
      }
      const writable = await fileHandle.createWritable();
      if (response.body && response.body.pipeTo) {
        await response.body.pipeTo(writable);
      } else {
        const blob = await response.blob();
        await writable.write(blob);
        await writable.close();
      }
      setProgressUI({
        stage: `已成功儲存至「${fileHandle.name}」`,
        percent: 100,
      });
      return;
    }

    // Standard browser download: navigate directly to attachment endpoint
    setProgressUI({
      stage: "已觸發瀏覽器下載（若未自動跳出，請點下方綠色「儲存到電腦」按鈕）",
      percent: 100,
    });
    window.location.assign(fileUrl);
  }

  async function startDownload() {
    if (!currentVideo || isDownloading) return;
    clearError();

    const list =
      currentMode === "video"
        ? currentVideo.video_formats
        : currentVideo.audio_formats;
    const chosen = list[selectedIndex];
    if (!chosen) return;

    const ext = chosen.ext || (currentMode === "audio" ? "mp3" : "mp4");
    const suggestedName = `${sanitizeClientFilename(currentVideo.title)}.${ext}`;

    // If the browser supports File System Access API, ask where to save immediately
    // while the user click gesture is active.
    let fileHandle = null;
    if (supportsFilePicker) {
      try {
        const mimeType =
          ext === "mp3"
            ? "audio/mpeg"
            : ext === "m4a"
            ? "audio/mp4"
            : "video/mp4";
        fileHandle = await window.showSaveFilePicker({
          suggestedName,
          types: [
            {
              description:
                currentMode === "audio" ? "音訊檔案" : "影片檔案",
              accept: { [mimeType]: [`.${ext}`] },
            },
          ],
        });
      } catch (err) {
        if (err && err.name === "AbortError") {
          return; // User cancelled Save As dialog
        }
        // Fallback to standard browser download if picker fails
        fileHandle = null;
      }
    }

    if (isDemoMode) {
      isDownloading = true;
      cancelRequested = false;
      downloadBtn.disabled = true;
      cancelBtn.disabled = false;
      cancelBtn.classList.remove("hidden");
      for (let p = 0; p <= 100; p += 20) {
        if (cancelRequested) {
          setProgressUI({ stage: "已中斷下載", percent: p });
          cancelBtn.classList.add("hidden");
          isDownloading = false;
          downloadBtn.disabled = false;
          return;
        }
        setProgressUI({
          stage:
            p < 80
              ? "（預覽模擬）正在下載媒體串流…"
              : p < 100
              ? "（預覽模擬）正在合併高畫質影音軌…"
              : "（預覽模擬）完成！在本機部署後即可儲存真實影片",
          percent: p,
          speed: p < 100 ? 12.4 * 1024 * 1024 : null,
          eta: p < 100 ? Math.ceil((100 - p) / 20) : 0,
        });
        await new Promise((r) => setTimeout(r, 280));
      }
      cancelBtn.classList.add("hidden");
      if (fileHandle) {
        try {
          const writable = await fileHandle.createWritable();
          await writable.write(
            "此為 TubeSave 離線預覽模式產生的測試檔。請在您的電腦安裝 yt-dlp 並啟動本專案即可下載真實 YouTube 影片。"
          );
          await writable.close();
        } catch {
          // ignore
        }
      }
      isDownloading = false;
      downloadBtn.disabled = false;
      return;
    }

    isDownloading = true;
    cancelRequested = false;
    currentJobId = null;
    downloadBtn.disabled = true;
    readyPanel.classList.add("hidden");
    cancelBtn.disabled = false;
    cancelBtn.classList.remove("hidden");
    setProgressUI({ stage: "正在建立下載任務…", percent: 0 });

    try {
      const res = await fetch("/api/download", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          url: currentVideo.webpage_url,
          format_id: chosen.format_id,
          mode: currentMode,
          audio_format: chosen.ext || "mp3",
          audio_bitrate: chosen.bitrate || "192",
          title: currentVideo.title,
        }),
      });
      const data = await res.json();
      if (!res.ok) {
        throw new Error(data.detail || "無法啟動下載");
      }

      const jobId = data.job_id;
      currentJobId = jobId;

      if (cancelRequested) {
        await fetch(`/api/cancel/${jobId}`, { method: "POST" }).catch(() => {});
        setProgressUI({ stage: "已中斷下載", percent: 0 });
        return;
      }

      await new Promise((resolve, reject) => {
        const es = new EventSource(`/api/progress/${jobId}`);
        currentEventSource = es;
        es.onmessage = async (event) => {
          const payload = JSON.parse(event.data);
          setProgressUI(payload);
          if (payload.status === "ready") {
            es.close();
            currentEventSource = null;
            cancelBtn.classList.add("hidden");
            try {
              await saveCompletedFile(
                jobId,
                fileHandle,
                payload.filename || suggestedName,
                payload.filesize
              );
              resolve();
            } catch (saveErr) {
              reject(saveErr);
            }
          } else if (payload.status === "cancelled") {
            es.close();
            currentEventSource = null;
            cancelBtn.classList.add("hidden");
            setProgressUI({ stage: "已中斷下載", percent: payload.percent || 0 });
            resolve();
          } else if (payload.status === "error") {
            es.close();
            currentEventSource = null;
            reject(new Error(payload.error || "下載過程中發生錯誤"));
          }
        };
        es.onerror = () => {
          es.close();
          currentEventSource = null;
          if (cancelRequested) {
            setProgressUI({ stage: "已中斷下載", percent: 0 });
            resolve();
          } else {
            reject(new Error("下載進度連線中斷，請稍後再試"));
          }
        };
      });
    } catch (err) {
      if (!cancelRequested) {
        showError(err.message || "下載失敗");
        progressPanel.classList.add("hidden");
      }
    } finally {
      isDownloading = false;
      currentJobId = null;
      currentEventSource = null;
      downloadBtn.disabled = false;
      cancelBtn.classList.add("hidden");
    }
  }

  async function cancelCurrentDownload() {
    if (!isDownloading) return;
    cancelRequested = true;
    cancelBtn.disabled = true;
    progressStage.textContent = "正在中斷下載…";
    if (currentJobId) {
      try {
        await fetch(`/api/cancel/${currentJobId}`, { method: "POST" });
      } catch {
        // ignore network errors during cancel
      }
    }
  }

  cancelBtn.addEventListener("click", cancelCurrentDownload);

  // Event Listeners
  parseForm.addEventListener("submit", (e) => {
    e.preventDefault();
    parseUrl(urlInput.value);
  });

  urlInput.addEventListener("input", updateClearButton);

  clearBtn.addEventListener("click", () => {
    urlInput.value = "";
    updateClearButton();
    clearError();
    urlInput.focus();
  });

  pasteBtn.addEventListener("click", async () => {
    try {
      const text = await navigator.clipboard.readText();
      if (text) {
        urlInput.value = text.trim();
        updateClearButton();
        if (/^https?:\/\//i.test(text.trim())) {
          parseUrl(text);
        }
      }
    } catch {
      urlInput.focus();
      showError("瀏覽器未授權剪貼簿存取，請直接在輸入框按 Ctrl+V / Cmd+V 貼上。");
    }
  });

  [tabVideo, tabAudio].forEach((tab) => {
    tab.addEventListener("click", () => {
      if (isDownloading) return;
      currentMode = tab.dataset.mode;
      tabVideo.classList.toggle("active", currentMode === "video");
      tabVideo.setAttribute("aria-selected", currentMode === "video" ? "true" : "false");
      tabAudio.classList.toggle("active", currentMode === "audio");
      tabAudio.setAttribute("aria-selected", currentMode === "audio" ? "true" : "false");
      renderFormats();
    });
  });

  downloadBtn.addEventListener("click", startDownload);

  demoPreviewBtn.addEventListener("click", () => {
    clearError();
    const demoSvg = encodeURIComponent(
      `<svg xmlns="http://www.w3.org/2000/svg" width="640" height="360" viewBox="0 0 640 360">
        <defs>
          <linearGradient id="g" x1="0" y1="0" x2="1" y2="1">
            <stop offset="0%" stop-color="#1f2937"/>
            <stop offset="100%" stop-color="#0f172a"/>
          </linearGradient>
        </defs>
        <rect width="640" height="360" fill="url(#g)"/>
        <circle cx="320" cy="180" r="44" fill="#dc2626"/>
        <polygon points="308,160 308,200 344,180" fill="#ffffff"/>
        <text x="320" y="268" text-anchor="middle" fill="#e5e7eb" font-family="sans-serif" font-size="18" font-weight="600">4K HDR Scenic Demo Preview</text>
      </svg>`
    );
    urlInput.value = "https://www.youtube.com/watch?v=dQw4w9WgXcQ";
    updateClearButton();
    renderVideo(
      {
        title: "東京夜景 4K 60fps HDR 漫步實拍 — 澀谷與新宿街頭紀實",
        uploader: "Tokyo Walk Studio",
        duration: 814,
        duration_string: "13:34",
        view_count: 1842300,
        thumbnail: `data:image/svg+xml;charset=utf-8,${demoSvg}`,
        webpage_url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        video_formats: [
          { format_id: "demo-2160", height: 2160, label: "2160p60", quality_tag: "4K Ultra HD", fps: 60, ext: "mp4", codec: "VP9", filesize: 892 * 1024 * 1024 },
          { format_id: "demo-1440", height: 1440, label: "1440p60", quality_tag: "2K QHD", fps: 60, ext: "mp4", codec: "VP9", filesize: 438 * 1024 * 1024 },
          { format_id: "demo-1080", height: 1080, label: "1080p60", quality_tag: "Full HD", fps: 60, ext: "mp4", codec: "H.264", filesize: 214 * 1024 * 1024 },
          { format_id: "demo-720", height: 720, label: "720p", quality_tag: "HD", fps: 30, ext: "mp4", codec: "H.264", filesize: 96 * 1024 * 1024 },
          { format_id: "demo-480", height: 480, label: "480p", quality_tag: "SD", fps: 30, ext: "mp4", codec: "H.264", filesize: 52 * 1024 * 1024 },
          { format_id: "demo-360", height: 360, label: "360p", quality_tag: "低畫質", fps: 30, ext: "mp4", codec: "H.264", filesize: 28 * 1024 * 1024 },
        ],
        audio_formats: [
          { format_id: "demo-mp3-320", label: "MP3 320 kbps", quality_tag: "極致音質", ext: "mp3", bitrate: "320", filesize: 32.5 * 1024 * 1024 },
          { format_id: "demo-mp3-192", label: "MP3 192 kbps", quality_tag: "標準音質", ext: "mp3", bitrate: "192", filesize: 19.5 * 1024 * 1024 },
          { format_id: "demo-m4a", label: "M4A 原始音軌", quality_tag: "快速無損封裝", ext: "m4a", bitrate: "0", filesize: 13.2 * 1024 * 1024 },
        ],
      },
      true
    );
  });

  checkHealth();
})();
