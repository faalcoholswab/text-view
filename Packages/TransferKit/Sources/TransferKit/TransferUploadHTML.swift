import Foundation

enum TransferUploadHTML {
    static let contentSecurityPolicy =
        "default-src 'none'; script-src 'sha256-I5fJ+nxXuwl+50gwIo8g+1US0cek5qWeSasGt6ULdrs='; style-src 'unsafe-inline'; connect-src 'self'; img-src data:; form-action 'self'; frame-src 'self'; frame-ancestors 'none'; base-uri 'none'"

    static let pageData: Data = Data(pageHTML.utf8)

    static let handoffErrorPolicy = "default-src 'none'; frame-ancestors 'self'; form-action 'none'; base-uri 'none'"

    static func handoffErrorPage(status: Int) -> Data {
        let message: String
        switch status {
        case 401: message = "연결이 만료되었습니다. 새 PIN을 입력해 주세요."
        case 404: message = "파일을 찾을 수 없습니다. 최신 서재 목록을 확인해 주세요."
        default: message = "다운로드할 수 없습니다. 연결을 확인하고 다시 시도해 주세요."
        }
        return Data("""
        <!DOCTYPE html>
        <html lang="ko">
        <meta charset="utf-8">
        <title>다운로드 오류</title>
        <h1>다운로드 오류</h1>
        <p data-transfer-error="\(status)">\(message)</p>
        <a href="/">전송 화면으로 돌아가기</a>
        </html>
        """.utf8)
    }

    private static let pageHTML = """
    <!DOCTYPE html>
    <html lang="ko">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Text View 파일 전송</title>
    <style>
      :root {
        color-scheme: light dark;
        --bg: #f2f2f7;
        --card: #ffffff;
        --text: #1c1c1e;
        --muted: #636366;
        --border: #d1d1d6;
        --accent: #0064d1;
        --accent-hover: #004fb2;
        --ok: #137333;
        --err: #bf2b20;
        --track: #f2f2f7;
        --link: #005ec7;
      }
      @media (prefers-color-scheme: dark) {
        :root {
          --bg: #000000;
          --card: #1c1c1e;
          --text: #f2f2f7;
          --muted: #b4b4bc;
          --border: #48484a;
          --accent: #0064d1;
          --accent-hover: #004fb2;
          --ok: #45de70;
          --err: #ff8078;
          --track: #2c2c2e;
          --link: #78bbff;
        }
      }
      * { box-sizing: border-box; }
      body {
        margin: 0;
        font-family: -apple-system, BlinkMacSystemFont, "Apple SD Gothic Neo", "Noto Sans KR", sans-serif;
        background: var(--bg);
        color: var(--text);
        line-height: 1.5;
        padding: clamp(12px, 4vw, 40px) clamp(10px, 3vw, 24px);
        word-break: keep-all;
        overflow-wrap: anywhere;
      }
      main {
        max-width: 560px;
        margin: 0 auto;
        background: var(--card);
        border-radius: 22px;
        padding: clamp(16px, 5vw, 28px);
      }
      h1 {
        margin: 0 0 6px;
        font-size: clamp(1.4rem, 5vw, 1.75rem);
        line-height: 1.25;
        letter-spacing: -0.025em;
      }
      h2 { margin: 0; font-size: 1.1rem; }
      :focus-visible { outline: 3px solid var(--link); outline-offset: 3px; }
      input, button {
        font-family: inherit;
        min-height: 44px;
        font-variant-numeric: tabular-nums;
      }
      .subtitle {
        margin: 0 0 20px;
        color: var(--muted);
        font-size: 0.92rem;
      }
      .hidden { display: none; }
      label {
        display: block;
        font-weight: 600;
        margin-bottom: 8px;
      }
      .pin-row {
        display: flex;
        gap: 10px;
      }
      input[type="text"] {
        flex: 1;
        min-width: 0;
        font-size: 1.35rem;
        letter-spacing: 0.25em;
        text-align: center;
        padding: 10px 12px;
        border: 1px solid var(--border);
        border-radius: 10px;
        background: var(--track);
        color: var(--text);
      }
      button {
        border: 0;
        border-radius: 12px;
        padding: 10px 18px;
        font-size: 1rem;
        touch-action: manipulation;
        font-weight: 600;
        cursor: pointer;
        background: var(--accent);
        color: #ffffff;
      }
      button:hover:not(:disabled) {
        background: var(--accent-hover);
      }
      button:disabled {
        opacity: 0.55;
        cursor: not-allowed;
      }
      .secondary-btn {
        background: var(--track);
        color: var(--link);
      }
      .secondary-btn:hover:not(:disabled) {
        background: var(--border);
        color: var(--text);
      }
      .status:empty { display: none; }
      .status {
        margin-top: 12px;
        min-height: 1.4em;
        font-size: 0.92rem;
        color: var(--muted);
      }
      .status.error { color: var(--err); }
      .status.ok { color: var(--ok); }
      .toolbar {
        display: flex;
        flex-wrap: wrap;
        justify-content: space-between;
        align-items: center;
        gap: 12px;
        margin-bottom: 14px;
      }
      .dropzone {
        border: 2px dashed var(--border);
        border-radius: 16px;
        background: var(--track);
        padding: 24px 14px;
        text-align: center;
        transition: border-color 0.15s ease, background-color 0.15s ease;
      }
      @media (prefers-reduced-motion: reduce) {
        .dropzone { transition: none; }
      }
      .dropzone.dragover {
        border-color: var(--accent);
        background: rgba(0, 122, 255, 0.12);
      }
      .dropzone p {
        margin: 0 0 12px;
        color: var(--muted);
      }
      .file-list {
        list-style: none;
        padding: 0;
        margin: 18px 0 0;
        display: flex;
        flex-direction: column;
        gap: 10px;
      }
      .file-item {
        border: 1px solid var(--border);
        border-radius: 12px;
        padding: 12px;
      }
      .file-head {
        display: flex;
        justify-content: space-between;
        gap: 8px;
        flex-wrap: wrap;
        font-size: 0.92rem;
        margin-bottom: 6px;
      }
      .file-name {
        font-weight: 600;
        overflow-wrap: anywhere;
      }
      .file-size {
        color: var(--muted);
        white-space: nowrap;
      }
      .file-progress {
        display: block;
        width: 100%;
        height: 8px;
        accent-color: var(--accent);
      }
      .file-msg {
        margin-top: 6px;
        font-size: 0.85rem;
        color: var(--muted);
      }
      .file-msg.ok { color: var(--ok); }
      .file-msg.error { color: var(--err); }
      .library {
        margin-top: 28px;
        padding-top: 20px;
        border-top: 1px solid var(--border);
      }
      .library-list {
        list-style: none;
        margin: 0 0 16px;
        padding: 0;
      }
      .book-row {
        display: flex;
        flex-wrap: wrap;
        align-items: center;
        justify-content: space-between;
        gap: 8px 12px;
        padding: 10px 0;
        border-top: 1px solid var(--border);
      }
      @media (max-width: 360px) {
        .pin-row { flex-direction: column; }
        .toolbar { gap: 8px; }
        .secondary-btn { padding: 10px 12px; }
      }
      @media (prefers-contrast: more) {
        main, .secondary-btn { border: 1px solid var(--text); }
        .dropzone { border-color: var(--text); }
      }
    </style>
    </head>
    <body>
    <main>
      <h1>Text View Wi-Fi 파일 전송</h1>
      <p class="subtitle">같은 Wi-Fi에 연결된 기기 사이에서 책을 보내고 받을 수 있습니다.</p>

      <section id="pin-section">
        <label for="pin-input">앱 화면에 표시된 6자리 PIN</label>
        <div class="pin-row">
          <input id="pin-input" type="text" inputmode="numeric" maxlength="6" autocomplete="one-time-code" placeholder="000000">
          <button id="auth-btn" type="button">연결</button>
        </div>
        <div id="pin-status" class="status" role="status" aria-live="polite"></div>
      </section>

      <section id="upload-section" class="hidden">
        <div class="toolbar">
          <h2>기기로 파일 보내기</h2>
          <button id="reset-btn" type="button" class="secondary-btn">잠금</button>
        </div>
        <div id="dropzone" class="dropzone">
          <p>파일을 여기에 끌어다 놓거나 버튼을 눌러 선택하세요.</p>
          <input id="file-input" type="file" multiple class="hidden">
          <button id="pick-btn" type="button">파일 선택</button>
        </div>
        <div id="upload-status" class="status" role="status" aria-live="polite"></div>
        <ul id="file-list" class="file-list" aria-label="파일 전송 대기열"></ul>

        <section class="library" aria-labelledby="library-title">
          <div class="toolbar">
            <h2 id="library-title">기기 서재</h2>
            <button id="refresh-btn" type="button" class="secondary-btn">새로고침</button>
          </div>
          <div id="library-status" class="status" role="status"></div>
          <ul id="library-list" class="library-list"></ul>
          <button id="backup-btn" type="button" class="secondary-btn">메타데이터 백업 받기</button>
          <div id="download-status" class="status" role="status"></div>
          <iframe id="download-frame" name="transfer-download" title="다운로드 응답" hidden></iframe>
          <form id="download-form" method="post" target="transfer-download" hidden>
            <input id="download-token" type="hidden" name="token">
          </form>
        </section>
      </section>
    </main>

    <script>
    (function () {
      "use strict";
      let authToken = null;
      let batch = null;
      let activeUpload = null;
      let activeList = null;
      let downloadSession = null;
      const pendingQueue = [];
      /* Keep only counts for one reconnect. Never retain file names or retry an upload. */
      let interruptedUpload = null;

      const pinSection = document.getElementById("pin-section");
      const uploadSection = document.getElementById("upload-section");
      const pinInput = document.getElementById("pin-input");
      const authBtn = document.getElementById("auth-btn");
      const pinStatus = document.getElementById("pin-status");
      const resetBtn = document.getElementById("reset-btn");
      const dropzone = document.getElementById("dropzone");
      const fileInput = document.getElementById("file-input");
      const pickBtn = document.getElementById("pick-btn");
      const uploadStatus = document.getElementById("upload-status");
      const fileList = document.getElementById("file-list");
      const libraryList = document.getElementById("library-list");
      const libraryStatus = document.getElementById("library-status");
      const downloadStatus = document.getElementById("download-status");
      const downloadFrame = document.getElementById("download-frame");
      const downloadForm = document.getElementById("download-form");
      const downloadToken = document.getElementById("download-token");
      const backupBtn = document.getElementById("backup-btn");
      const refreshBtn = document.getElementById("refresh-btn");

      function setStatus(el, text, kind) {
        el.textContent = text || "";
        el.className = "status" + (kind ? " " + kind : "");
      }

      function showPinStep(message, kind) {
        /* A refresh or download can detect expiry before the active upload does. */
        interruptedUpload = kind === "error" && batch
          ? { completed: batch.succeeded, remaining: batch.failed + 1 + pendingQueue.length }
          : null;
        authToken = null;
        downloadSession = null;
        pendingQueue.length = 0;
        batch = null;
        if (activeUpload) activeUpload.abort();
        if (activeList) activeList.abort();
        activeUpload = activeList = null;
        fileInput.value = "";
        fileList.replaceChildren();
        setStatus(uploadStatus);
        libraryList.replaceChildren();
        setStatus(libraryStatus);
        setStatus(downloadStatus);
        uploadSection.classList.add("hidden");
        pinSection.classList.remove("hidden");
        setStatus(pinStatus, message || "", kind || "");
        pinInput.value = "";
        pinInput.focus();
      }

      function showUploadStep() {
        pinSection.classList.add("hidden");
        uploadSection.classList.remove("hidden");
        setStatus(pinStatus, "", "");
        if (interruptedUpload) {
          const { completed, remaining } = interruptedUpload;
          interruptedUpload = null;
          setStatus(uploadStatus, "지난 전송이 중단됐어요. 완료 " + completed + "개 · 확인 필요 " +
            remaining + "개. 서재에서 확인한 뒤 빠진 파일만 다시 선택하세요.", "");
        } else {
          setStatus(uploadStatus, "연결되었습니다.", "ok");
        }
        pickBtn.focus();
        loadLibrary();
      }

      async function authenticate() {
        if (authBtn.disabled) return;
        const pin = pinInput.value.trim();
        if (!/^[0-9]{6}$/.test(pin)) {
          setStatus(pinStatus, "6자리 숫자 PIN을 입력해 주세요.", "error");
          return;
        }
        authBtn.disabled = true;
        setStatus(pinStatus, "확인 중입니다...", "");
        try {
          const response = await fetch("/api/auth", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ pin: pin })
          });
          let payload = {};
          try {
            payload = await response.json();
          } catch (e) {
            payload = {};
          }
          if (response.ok && payload && typeof payload.token === "string") {
            authToken = payload.token;
            pinInput.value = "";
            showUploadStep();
          } else {
            const msg = (payload && typeof payload.message === "string")
              ? payload.message
              : "인증에 실패했습니다.";
            setStatus(pinStatus, msg, "error");
          }
        } catch (err) {
          setStatus(pinStatus, "서버와 통신할 수 없습니다.", "error");
        } finally {
          authBtn.disabled = false;
        }
      }

      function formatBytes(bytes) {
        if (bytes < 1024) return bytes + " B";
        if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + " KB";
        return (bytes / (1024 * 1024)).toFixed(2) + " MB";
      }

      async function loadLibrary() {
        if (!authToken) return;
        if (activeList) activeList.abort();
        const request = new AbortController();
        activeList = request;
        setStatus(libraryStatus, "기기 서재를 불러오는 중입니다…");
        try {
          const response = await fetch("/api/books", {
            headers: { "X-Transfer-Token": authToken }, signal: request.signal
          });
          if (activeList !== request) return;
          if (response.status === 401) {
            showPinStep("연결이 만료되었습니다. 새 PIN을 입력해 주세요.", "error");
            return;
          }
          if (!response.ok) throw new Error();
          const books = await response.json();
          if (activeList !== request) return;
          const rows = books.map(function (book) {
            const row = document.createElement("li");
            row.className = "book-row";
            const title = document.createElement("span");
            title.className = "file-name";
            title.textContent = book.title;
            const button = document.createElement("button");
            button.type = "button";
            button.className = "secondary-btn";
            button.textContent = "다운로드";
            button.setAttribute("aria-label", book.title + " 다운로드");
            button.addEventListener("click", function () {
              download("/api/books/" + encodeURIComponent(book.id) + "/download/handoff");
            });
            row.append(title, button);
            return row;
          });
          libraryList.replaceChildren(...rows);
          setStatus(libraryStatus, books.length ? "" : "다운로드할 책이 없습니다. 위에서 파일을 추가할 수 있습니다.");
        } catch (error) {
          if (activeList === request) setStatus(libraryStatus, "서재를 불러오지 못했습니다. 새로고침해 주세요.", "error");
        } finally {
          if (activeList === request) activeList = null;
        }
      }

      function download(path) {
        if (!authToken) return;
        downloadSession = authToken;
        downloadForm.action = path;
        downloadToken.value = authToken;
        downloadForm.submit();
        downloadToken.value = "";
        setStatus(downloadStatus, "브라우저의 다운로드 목록을 확인해 주세요.");
      }

      downloadFrame.addEventListener("load", function () {
        if (!authToken || downloadSession !== authToken) return;
        const page = downloadFrame.contentDocument;
        const error = page && page.querySelector("[data-transfer-error]");
        if (!error) return;
        downloadSession = null;
        const status = error.getAttribute("data-transfer-error");
        if (status === "401") {
          showPinStep(error.textContent, "error");
        } else {
          setStatus(downloadStatus, error.textContent, "error");
          if (status === "404") loadLibrary();
        }
      });

      function createQueueEntry(file) {
        const li = document.createElement("li");
        li.className = "file-item";

        const head = document.createElement("div");
        head.className = "file-head";

        const nameSpan = document.createElement("span");
        nameSpan.className = "file-name";
        nameSpan.textContent = file.name;

        const sizeSpan = document.createElement("span");
        sizeSpan.className = "file-size";
        sizeSpan.textContent = formatBytes(file.size);

        head.appendChild(nameSpan);
        head.appendChild(sizeSpan);

        const bar = document.createElement("progress");
        bar.className = "file-progress";
        bar.max = 100;
        bar.value = 0;
        bar.setAttribute("aria-label", file.name + " 전송률");

        const msg = document.createElement("div");
        msg.className = "file-msg";
        msg.textContent = "대기 중";

        li.appendChild(head);
        li.appendChild(bar);
        li.appendChild(msg);
        fileList.appendChild(li);

        return { file: file, bar: bar, msg: msg };
      }

      function uploadSingle(entry, token) {
        return new Promise(function (resolve) {
          const xhr = new XMLHttpRequest();
          activeUpload = xhr;
          xhr.open("POST", "/api/upload", true);
          xhr.setRequestHeader("X-Transfer-Token", token);
          xhr.setRequestHeader("X-Filename", encodeURIComponent(entry.file.name));
          xhr.setRequestHeader("Content-Type", "application/octet-stream");

          entry.msg.textContent = "전송 중...";
          entry.msg.className = "file-msg";

          xhr.upload.onprogress = function (event) {
            if (event.lengthComputable && event.total > 0) {
              const percent = Math.min(100, Math.round((event.loaded / event.total) * 100));
              entry.bar.value = percent;
              if (event.loaded === event.total) entry.msg.textContent = "서재에 추가하는 중…";
            }
          };

          xhr.onload = function () {
            let payload = {};
            try {
              payload = JSON.parse(xhr.responseText || "{}");
            } catch (e) {
              payload = {};
            }
            const serverMsg = (payload && typeof payload.message === "string")
              ? payload.message
              : (xhr.status >= 200 && xhr.status < 300 ? "전송 완료" : "전송 실패 (" + xhr.status + ")");

            if (xhr.status === 401) {
              entry.msg.textContent = serverMsg;
              entry.msg.className = "file-msg error";
              resolve({ unauthorized: true, message: serverMsg });
              return;
            }
            if (xhr.status >= 200 && xhr.status < 300 && payload.ok !== false) {
              entry.bar.value = 100;
              entry.msg.textContent = serverMsg;
              entry.msg.className = "file-msg ok";
              resolve({ ok: true });
            } else {
              entry.msg.textContent = serverMsg;
              entry.msg.className = "file-msg error";
              resolve({ ok: false });
            }
          };

          xhr.onerror = function () {
            entry.msg.textContent = "네트워크 오류로 전송하지 못했습니다.";
            entry.msg.className = "file-msg error";
            resolve({ unauthorized: false });
          };

          xhr.onabort = function () {
            entry.msg.textContent = "전송이 취소되었습니다.";
            entry.msg.className = "file-msg error";
            resolve({ unauthorized: false });
          };

          xhr.send(entry.file);
        });
      }

      async function drainQueue() {
        if (batch) return;
        const current = { succeeded: 0, failed: 0 };
        batch = current;
        const token = authToken;
        setStatus(uploadStatus, "대기열의 파일을 순서대로 보내는 중입니다…");
        while (pendingQueue.length > 0) {
          const entry = pendingQueue.shift();
          const result = await uploadSingle(entry, token);
          if (batch !== current || authToken !== token) return;
          activeUpload = null;
          if (result.unauthorized) {
            showPinStep("전송 중 연결이 만료됐어요. 앱의 PIN으로 다시 연결하세요.", "error");
            return;
          }
          if (result.ok) current.succeeded++;
          else current.failed++;
        }
        const { succeeded, failed } = current;
        batch = null;
        setStatus(uploadStatus, "이번 전송 완료 " + succeeded + "개 · 실패 " + failed + "개", failed ? "error" : "ok");
        if (succeeded) loadLibrary();
      }

      function enqueueFiles(files) {
        if (!authToken || !files || files.length === 0) return;
        for (let i = 0; i < files.length; i++) {
          pendingQueue.push(createQueueEntry(files[i]));
        }
        drainQueue();
      }

      authBtn.addEventListener("click", authenticate);
      pinInput.addEventListener("keydown", function (event) {
        if (event.key === "Enter") {
          event.preventDefault();
          authenticate();
        }
      });
      resetBtn.addEventListener("click", function () {
        showPinStep("PIN을 다시 입력해 연결하세요.", "");
      });
      refreshBtn.addEventListener("click", loadLibrary);
      backupBtn.addEventListener("click", function () {
        download("/api/backup/metadata/handoff");
      });
      pickBtn.addEventListener("click", function () {
        fileInput.click();
      });
      fileInput.addEventListener("change", function () {
        enqueueFiles(fileInput.files);
        fileInput.value = "";
      });
      dropzone.addEventListener("dragover", function (event) {
        event.preventDefault();
        dropzone.classList.add("dragover");
      });
      dropzone.addEventListener("dragleave", function () {
        dropzone.classList.remove("dragover");
      });
      dropzone.addEventListener("drop", function (event) {
        event.preventDefault();
        dropzone.classList.remove("dragover");
        if (event.dataTransfer && event.dataTransfer.files) {
          enqueueFiles(event.dataTransfer.files);
        }
      });
    })();
    </script>
    </body>
    </html>
    """
}
