import '../shared/service_info.dart';
import 'theme.dart';

/// The API reference served at `/docs`.
///
/// A static server-rendered page: the contract is small and does not change
/// often, so there is no Markdown pipeline and no client-side renderer.
String renderDocsPage() {
  return '''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="theme-color" content="#f5f5f7" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#000000" media="(prefers-color-scheme: dark)">
<title>接口文档 · $serviceTitle</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/assets/app.css">
</head>
<body>
${renderHeader(active: 'docs', trailing: '''
  <span class="status-pill"><span class="dot"></span>v$serviceVersion</span>
''')}
<main class="container container-wide">
  <section class="docs-hero">
    <h1>接口文档</h1>
  </section>

  <article class="markdown-body">
    <h2>鉴权</h2>
    <p>每个 <code>/api/v1/*</code> 路由都需要密钥，可通过以下任一方式提供：</p>
    <ul>
      <li><code>X-API-Key: &lt;key&gt;</code></li>
      <li><code>Authorization: Bearer &lt;key&gt;</code></li>
      <li><code>?api_key=&lt;key&gt;</code></li>
      <li>登录控制台后由会话 Cookie 携带</li>
    </ul>
    <p>缺少密钥或密钥错误返回 <code>403</code>。除 <code>/api/v1/health</code>、<code>/health</code> 与静态资源外，页面与接口都需要鉴权。</p>

    <h2>端点</h2>
    <table>
      <thead><tr><th>方法</th><th>路径</th><th>说明</th></tr></thead>
      <tbody>
        <tr><td>GET</td><td><code>/api/v1/health</code></td><td>引擎、词典、缓存与队列状态；预热完成前返回 503</td></tr>
        <tr><td>GET</td><td><code>/api/v1/romaji/{cacheKey}</code></td><td>只读缓存；未命中 404，<code>?wait=true</code> 等待进行中的转换</td></tr>
        <tr><td>POST</td><td><code>/api/v1/romaji/convert</code></td><td>转换一首歌的歌词</td></tr>
        <tr><td>POST</td><td><code>/api/v1/romaji/batch</code></td><td>同步转换最多 8 首</td></tr>
        <tr><td>POST</td><td><code>/api/v1/romaji/prefetch</code></td><td>异步预取未缓存项，返回 202</td></tr>
        <tr><td>GET</td><td><code>/api/v1/romaji/stats</code></td><td>聚合计数与耗时</td></tr>
        <tr><td>DELETE</td><td><code>/api/v1/romaji/{cacheKey}</code></td><td>删除单条缓存</td></tr>
      </tbody>
    </table>

    <h2>转换请求</h2>
    <pre class="markdown-source">{
  "cacheKey": "32 位 md5，可省略由服务端推导",
  "songId": "local:/music/artist/album/01.flac",
  "songInfo": "歌名 艺人 专辑",
  "preferJapanese": false,
  "lines": [
    {"text": "作詞 : 椎名林檎"},
    {"text": "君の名前を呼ぶよ", "tokens": ["君", "の", "名前", "を", "呼ぶよ"]}
  ],
  "options": {"includeWords": true, "store": true, "algorithmVersion": 1}
}</pre>
    <p>响应中的 <code>lines</code> 与请求逐行对齐，不可转换的行为 <code>null</code>；<code>words</code> 仅对带 <code>tokens</code> 且 <code>includeWords=true</code> 的行返回。<code>store=false</code> 只转换、不读写缓存。</p>
    <pre class="markdown-source">{
  "cacheKey": "…",
  "engine": {"name": "kuroshiro+kuromoji", "algorithmVersion": 1, "dictionaryHash": "sha256:…"},
  "lines": [null, {"text": "…", "words": ["…"]}],
  "cache": {"hit": false, "stored": true},
  "elapsedMs": 42,
  "failures": 0
}</pre>

    <h2>限制</h2>
    <ul>
      <li>单次最多 500 行，每行最多 2000 字符，总文本不超过 512KB。</li>
      <li>批量同步最多 8 首；更多请用 <code>prefetch</code> 或分批。</li>
      <li>单次转换最长 15 秒，超时返回 <code>504</code>。</li>
    </ul>

    <h2>错误码</h2>
    <table>
      <thead><tr><th>code</th><th>HTTP</th><th>含义</th></tr></thead>
      <tbody>
        <tr><td><code>invalid_request</code></td><td>400</td><td>JSON 或字段类型错误</td></tr>
        <tr><td><code>key_mismatch</code></td><td>400</td><td>cacheKey 与歌词内容不符</td></tr>
        <tr><td><code>engine_version_mismatch</code></td><td>409</td><td>algorithmVersion 不匹配</td></tr>
        <tr><td><code>too_many_items</code></td><td>413</td><td>行数、批量或文本超限</td></tr>
        <tr><td><code>not_found</code></td><td>404</td><td>缓存未命中</td></tr>
        <tr><td><code>queue_full</code></td><td>429</td><td>转换队列已满</td></tr>
        <tr><td><code>engine_timeout</code></td><td>504</td><td>转换超时</td></tr>
        <tr><td><code>engine_unavailable</code></td><td>503</td><td>引擎未就绪或 worker 崩溃</td></tr>
        <tr><td><code>internal</code></td><td>500</td><td>其他错误</td></tr>
      </tbody>
    </table>
  </article>
</main>
${renderFooter()}
</body>
</html>
''';
}
