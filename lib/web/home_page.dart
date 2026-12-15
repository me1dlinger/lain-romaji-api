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
      <label class="switch-label">
        <input type="checkbox" id="prefer-japanese">
        <span>优先按日文处理</span>
      </label>
      <label class="switch-label">
        <input type="checkbox" id="include-words">
        <span>输出词级罗马音</span>
      </label>
      <div class="header-spacer"></div>
      <button class="btn btn-primary" type="button" id="convert-button">
        ${uiIcon('sparkle')}<span>转换</span>
      </button>
      <button class="btn btn-secondary" type="button" id="copy-button" disabled>
        ${uiIcon('copy')}<span>复制结果</span>
      </button>
    </div>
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

  const textarea = $('#lyrics-input');
  const lineCount = $('#line-count');
  const convertButton = $('#convert-button');
  const copyButton = $('#copy-button');
  const preferJapanese = $('#prefer-japanese');
  const includeWords = $('#include-words');
  const output = $('#converter-lines');
  const empty = $('#converter-empty');
  const resultNote = $('#result-note');
  const meta = $('#convert-meta');
  const statusPill = $('#engine-status');
  const statusText = $('#engine-status-text');

  let ready = false;
  let lastLines = null;
  let busy = false;

  function renderStatus(ok, label) {
    ready = ok;
    convertButton.disabled = !ok;
    statusPill.classList.toggle('bad', !ok);
    statusText.textContent = label;
  }

  function probe() {
    fetch('/api/v1/health', { credentials: 'same-origin' })
      .then(function (response) { return response.json(); })
      .then(function (body) {
        if (body && body.ok) {
          renderStatus(true, '服务就绪');
        } else {
          renderStatus(false, '引擎预热中');
          setTimeout(probe, 1500);
        }
      })
      .catch(function () {
        renderStatus(false, '服务不可用');
        setTimeout(probe, 3000);
      });
  }

  function linesFromInput() {
    return String(textarea.value || '').replace(/\r\n?/g, '\n').split('\n');
  }

  function updateCount() {
    lineCount.textContent = linesFromInput().length + ' 行';
  }

  function renderResult(body) {
    const lines = body.lines || [];
    lastLines = lines;
    output.innerHTML = '';
    let converted = 0;
    lines.forEach(function (line, index) {
      const original = linesFromInput()[index] || '';
      if (!line) {
        output.insertAdjacentHTML('beforeend',
          '<div class="converter-row skipped">' +
            '<span class="converter-src">' + escapeHtml(original) + '</span>' +
            '<span class="converter-out">—</span>' +
            '<span class="converter-mark">未转换</span>' +
          '</div>');
        return;
      }
      converted++;
      let words = '';
      if (line.words && line.words.length) {
        words = '<span class="converter-words">' + line.words
          .map(function (word) { return word ? escapeHtml(word) : '·'; })
          .join(' ') + '</span>';
      }
      output.insertAdjacentHTML('beforeend',
        '<div class="converter-row">' +
          '<span class="converter-src">' + escapeHtml(original) + '</span>' +
          '<span class="converter-out">' + escapeHtml(line.text) + words + '</span>' +
          '<span class="converter-mark">已转换</span>' +
        '</div>');
    });
    empty.hidden = lines.length > 0;
    copyButton.disabled = !lastLines;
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
    if (!texts.some(function (line) { return line.trim(); })) {
      toast('请先粘贴歌词', 'warn');
      return;
    }
    busy = true;
    convertButton.disabled = true;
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
      body: JSON.stringify(payload)
    }).then(function (response) {
      return response.json().then(function (body) {
        if (!response.ok) {
          const error = body && body.error ? body.error : {};
          throw new Error(error.message || ('转换失败（HTTP ' + response.status + '）'));
        }
        return body;
      });
    }).then(function (body) {
      renderResult(body);
    }).catch(function (error) {
      toast(error && error.message ? error.message : '转换失败', 'bad');
    }).finally(function () {
      busy = false;
      convertButton.disabled = !ready;
    });
  }

  textarea.addEventListener('input', updateCount);
  convertButton.addEventListener('click', convert);
  copyButton.addEventListener('click', function () {
    if (!lastLines) return;
    const originals = linesFromInput();
    const text = lastLines.map(function (line, index) {
      return line && line.text ? line.text : (originals[index] || '');
    }).join('\n');
    copyText(text).then(function () {
      toast('已复制结果');
    }).catch(function () {
      toast('复制失败', 'bad');
    });
  });

  updateCount();
  probe();
})();
''';
