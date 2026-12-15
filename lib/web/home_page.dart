import '../shared/service_info.dart';
import 'theme.dart';

/// The converter console served at `/`.
///
/// Server-rendered shell plus `/assets/home.js`. The page never carries an API
/// key: it relies on the signed session cookie set by the login page, which is
/// also what the API accepts.
String renderHomePage() {
  return '''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="theme-color" content="#f5f5f7" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#000000" media="(prefers-color-scheme: dark)">
<title>罗马音转换 · $serviceTitle</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/assets/app.css">
</head>
<body>
${renderHeader(active: 'home', trailing: '''
  <span class="status-pill" id="engine-status">
    <span class="dot"></span><span id="engine-status-text">检测中</span>
  </span>
''')}
<main class="container page-pad">
  <section class="hero">
    <h1>罗马音转换</h1>
  </section>

  <section class="panel">
    <div class="panel-head">
      <h2>歌词</h2>
      <span class="panel-note" id="line-count">0 行</span>
    </div>
    <label class="field">
      <span class="field-label">每行一句</span>
      <textarea class="input converter-input" id="lyrics-input" spellcheck="false"
                placeholder="君の名前を呼ぶよ"></textarea>
    </label>
    <div class="converter-options">
      <label class="switch">
        <input type="checkbox" id="prefer-japanese">
        <span class="switch-track"><span class="switch-thumb"></span></span>
        <span class="switch-label">优先按日文处理</span>
      </label>
      <label class="switch">
        <input type="checkbox" id="include-words">
        <span class="switch-track"><span class="switch-thumb"></span></span>
        <span class="switch-label">输出词级罗马音</span>
      </label>
      <div class="header-spacer"></div>
      <button class="btn btn-primary" type="button" id="convert-button" disabled>
        ${uiIcon('sparkle')}<span id="convert-label">转换</span>
      </button>
      <button class="btn btn-secondary" type="button" id="copy-button" disabled>
        ${uiIcon('copy')}<span>复制结果</span>
      </button>
    </div>
    <p class="converter-notice" id="convert-notice" role="alert" hidden></p>
    <div class="converter-meta" id="convert-meta" hidden></div>
  </section>

  <section class="panel">
    <div class="panel-head">
      <h2>结果</h2>
      <span class="panel-note" id="result-note"></span>
    </div>
    <div class="converter-lines" id="converter-lines"></div>
    <div class="empty-state" id="converter-empty">
      <div class="empty-icon">${uiIcon('music')}</div>
      <h3>暂无结果</h3>
      <p>粘贴歌词后点击转换。</p>
    </div>
  </section>
</main>
${renderFooter()}
<script src="/assets/app.js"></script>
<script src="/assets/home.js"></script>
</body>
</html>
''';
}

/// Served as `/assets/home.js`.
String get homeJs => r'''
(function () {
  'use strict';
  const { $, escapeHtml, toast, copyText } = window.Lain;

  const MAX_LINES = 300;
  const MAX_TOTAL_CHARS = 20000;
  const MAX_LINE_CHARS = 1000;
  const REQUEST_TIMEOUT_MS = 60000;
  const PROBE_INTERVAL_MS = 2000;
  const PROBE_MAX_ATTEMPTS = 30;

  const textarea = $('#lyrics-input');
  const lineCount = $('#line-count');
  const convertButton = $('#convert-button');
  const convertLabel = $('#convert-label');
  const copyButton = $('#copy-button');
  const preferJapanese = $('#prefer-japanese');
  const includeWords = $('#include-words');
  const output = $('#converter-lines');
  const empty = $('#converter-empty');
  const notice = $('#convert-notice');
  const resultNote = $('#result-note');
  const meta = $('#convert-meta');
  const statusPill = $('#engine-status');
  const statusText = $('#engine-status-text');

  let ready = false;
  let lastLines = null;
  let lastOriginals = null;
  let busy = false;
  let probeAttempts = 0;
  let elapsedTimer = null;
  let elapsedStart = 0;

  function showNotice(message) {
    notice.textContent = message || '';
    notice.hidden = !message;
  }

  function syncButton() {
    convertButton.disabled = busy || !ready;
  }

  function renderStatus(ok, label) {
    ready = ok;
    statusPill.classList.toggle('bad', !ok);
    statusText.textContent = label;
    syncButton();
  }

  function probe() {
    fetch('/api/v1/health', { credentials: 'same-origin' })
      .then(function (response) { return response.json(); })
      .then(function (body) {
        if (body && body.ok) {
          probeAttempts = 0;
          renderStatus(true, '服务就绪');
          return;
        }
        probeAttempts++;
        renderStatus(false, probeAttempts > PROBE_MAX_ATTEMPTS ? '引擎未就绪' : '引擎预热中');
        setTimeout(probe, probeAttempts > PROBE_MAX_ATTEMPTS ? 10000 : PROBE_INTERVAL_MS);
      })
      .catch(function () {
        probeAttempts++;
        renderStatus(false, '服务不可用');
        setTimeout(probe, probeAttempts > PROBE_MAX_ATTEMPTS ? 10000 : PROBE_INTERVAL_MS);
      });
  }

  function linesFromInput() {
    return String(textarea.value || '').replace(/\r\n?/g, '\n').split('\n');
  }

  function updateCount() {
    lineCount.textContent = linesFromInput().length + ' 行';
  }

  function setBusy(value) {
    busy = value;
    syncButton();
    if (value) {
      elapsedStart = Date.now();
      convertLabel.textContent = '转换中';
      elapsedTimer = setInterval(function () {
        const seconds = (Date.now() - elapsedStart) / 1000;
        convertLabel.textContent = '转换中 ' + seconds.toFixed(1) + 's';
      }, 200);
    } else {
      clearInterval(elapsedTimer);
      elapsedTimer = null;
      convertLabel.textContent = '转换';
    }
  }

  function validate(texts) {
    if (!texts.some(function (line) { return line.trim(); })) {
      return '请先粘贴歌词';
    }
    if (texts.length > MAX_LINES) {
      return '最多 ' + MAX_LINES + ' 行，当前 ' + texts.length + ' 行';
    }
    let total = 0;
    for (let i = 0; i < texts.length; i++) {
      const length = Array.from(texts[i]).length;
      if (length > MAX_LINE_CHARS) {
        return '第 ' + (i + 1) + ' 行超过 ' + MAX_LINE_CHARS + ' 字符（' + length + ' 字符）';
      }
      total += length;
    }
    if (total > MAX_TOTAL_CHARS) {
      return '合计超过 ' + MAX_TOTAL_CHARS + ' 字符（' + total + ' 字符）';
    }
    return '';
  }

  function renderResult(body, originals) {
    const lines = body.lines || [];
    lastLines = lines;
    lastOriginals = originals;
    const rows = lines.map(function (line, index) {
      const original = originals[index] || '';
      if (!line) {
        return '<div class="converter-row skipped">' +
          '<span class="converter-src">' + escapeHtml(original) + '</span>' +
          '<span class="converter-out">—</span>' +
          '<span class="converter-mark">未转换</span>' +
          '</div>';
      }
      let words = '';
      if (line.words && line.words.length) {
        words = '<span class="converter-words">' + line.words
          .map(function (word) { return word ? escapeHtml(word) : '·'; })
          .join(' ') + '</span>';
      }
      return '<div class="converter-row">' +
        '<span class="converter-src">' + escapeHtml(original) + '</span>' +
        '<span class="converter-out">' + escapeHtml(line.text) + words + '</span>' +
        '<span class="converter-mark">已转换</span>' +
        '</div>';
    });
    output.innerHTML = rows.join('');
    empty.hidden = lines.length > 0;
    copyButton.disabled = !lastLines;
    const converted = lines.filter(function (line) { return !!line; }).length;
    resultNote.textContent = converted + ' / ' + lines.length + ' 行';

    const cache = body.cache || {};
    const cacheLabel = cache.hit ? '缓存命中'
      : (cache.stored ? '实时转换 · 已写入缓存' : '实时转换');
    meta.hidden = false;
    meta.innerHTML = '<span class="status-pill"><span class="dot"></span>' +
      cacheLabel + '</span><span>' + (body.elapsedMs || 0) + ' ms</span>' +
      '<span class="mono">' + escapeHtml(body.cacheKey || '') + '</span>';
  }

  function convert() {
    if (busy || !ready) return;
    const texts = linesFromInput();
    const problem = validate(texts);
    if (problem) {
      showNotice(problem);
      return;
    }
    showNotice('');
    setBusy(true);
    const controller = new AbortController();
    const abortTimer = setTimeout(function () { controller.abort(); }, REQUEST_TIMEOUT_MS);
    const payload = {
      songId: 'console:converter',
      songInfo: 'lain-romaji console',
      preferJapanese: preferJapanese.checked,
      lines: texts.map(function (text) { return { text: text }; }),
      options: {
        includeWords: includeWords.checked,
        store: true,
        algorithmVersion: 1
      }
    };
    fetch('/api/v1/romaji/convert', {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
      signal: controller.signal
    }).then(function (response) {
      return response.json().catch(function () {
        return { error: { message: '转换失败（HTTP ' + response.status + '）' } };
      }).then(function (body) {
        if (!response.ok) {
          const error = body && body.error ? body.error : {};
          throw new Error(error.message || ('转换失败（HTTP ' + response.status + '）'));
        }
        return body;
      });
    }).then(function (body) {
      renderResult(body, texts);
    }).catch(function (error) {
      if (error && error.name === 'AbortError') {
        showNotice('转换超时（60 秒）');
        return;
      }
      showNotice(error && error.message ? error.message : '转换失败');
    }).finally(function () {
      clearTimeout(abortTimer);
      setBusy(false);
    });
  }

  textarea.addEventListener('input', function () {
    updateCount();
    showNotice('');
  });
  convertButton.addEventListener('click', convert);
  copyButton.addEventListener('click', function () {
    if (!lastLines) return;
    const originals = lastOriginals || linesFromInput();
    const text = lastLines.map(function (line, index) {
      return line && line.text ? line.text : (originals[index] || '');
    }).join('\n');
    copyText(text).then(function () {
      toast('已复制结果');
    }).catch(function () {
      toast('复制失败', 'error');
    });
  });

  updateCount();
  probe();
})();
''';
