# lain-romaji-api 协议 v1

独立日语罗马音服务的设计文档。目标：把 App 内置的「日文歌词罗马音注音」整体搬到自建服务，App 只上传歌词文本、取回注音结果。本文档同时是**现有客户端实现的完整说明**（供服务对齐行为）与**服务端接口规范**（可直接据此实现）。

- 状态：草案 v1，尚未实现服务端，App 侧尚未对接。
- 关联文档：`docs/lain-scrape-api.md`（元数据/封面/歌词刮削服务）、`docs/lain-cover-api.md`（车机封面服务）。
- 协议版本：路径前缀 `/api/v1`。

---

## 0. 目标与非目标

### 0.1 目标

1. **减体积**：App 不再依赖 `kuroshiro` + `kuromoji`。当前这两个包把 23MB 的 IPADIC 词典（gzip+base64 内嵌于 Dart 源码，编译进 `libapp.so`）带进 APK，是 APK 接近 100MB 的三大重量级来源之一（另两个是 `libmpv.so` 31MB、`librive_native.so` 7.7MB）。抽出服务后预计减 6–10MB，需实测。
2. **行为等价**：服务端输出必须与现在 App 内 `lib/base/services/romaji.dart` 完全一致（同一词典、同一转换模式、同一行级/词级回退与分配算法），否则用户会看到注音变化。
3. **快**：缓存命中 < 100ms；冷转换整首歌 1–3s；切歌不阻塞播放（服务端预取）。
4. **可降级**：服务不可用时歌词照常显示原文，不白屏、不卡顿、不报错弹窗。
5. **可观测**：命中率、转换耗时、引擎/词典版本、失败原因可查。

### 0.2 非目标

- 不做翻译、不做歌词时间轴对齐、不做卡拉OK分词（词边界仍来自歌词文件自身）。
- 不处理中文拼音、韩文罗马字（现有行为就只针对日文假名/汉字）。
- 不在本服务做歌词版权存储分发：服务只存「文本哈希 → 注音结果」的缓存，不提供歌词检索接口。

---

## 1. 现有实现（服务端需对齐的行为）

### 1.1 文件与职责

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `lib/base/services/romaji.dart` | 697 | 判定、清洗、转换、词级分配、`RomajiService`（后台 isolate + 内存缓存）、worker 入口 |
| `lib/base/services/romaji_cache.dart` | 350 | `RomajiLine` 模型、缓存键、内存 LRU + JSON 磁盘缓存 |
| `lib/base/widgets/lyric_list_view.dart` | — | 调用方：歌词列表挂载/卸载、设置开关、渲染注音（行级/词级） |
| `lib/base/data/lyrics_display_settings.dart` | — | `lyricsRomajiNotifier`（默认 false），持久化键 `lyricsRomaji` |
| `lib/base/data/setting.dart` | — | 读 `:276`、写 `:505` |
| `lib/base/widgets/settings_list.dart` | — | 设置项 `lyricsRomajiListTile`（`:2306`，播放和歌词分类） |
| `lib/base/widgets/lyrics_style_sheet.dart` | — | 歌词样式面板开关（`:360`） |
| `lib/base/services/lyric.dart` | 813 | `LyricLine.romanization`：TTML 自带注音（`ttm:role="x-roman"`），存在时直接用，不计算不缓存 |
| `lib/base/services/auto_karaoke.dart` | 532 | `line.autoTimed = true`（`:242`）：行级歌词合成的假词时间，词级注音不参与 |

依赖：`pubspec.yaml:105 kuroshiro: ^1.0.5`；其 analyzer 为 `kuromoji`（`pubspec.lock`），词典格式为 `lib/src/dict/data/*.dat.dart`，每文件 `base64Decode(const _embeddedData)`（base64 的 gzip），共 12 个文件、源文件合计约 23MB。

### 1.2 触发与数据流（现状）

1. 用户在设置/歌词样式面板打开 `lyricsRomajiNotifier`（默认关）。
2. `LyricsListViewState` 在 `initState` 与每次歌词变化、当前歌变化、设置变化时调 `_loadRomaji()`（`lyric_list_view.dart:160`）。
3. 组装输入：
   - `lines`：当前歌词每行文本；
   - `tokenTexts`：仅对**词级时间轴**的行（`line.tokens.length > 1 && !line.autoTimed`）收集每个 token 文本，否则空；
   - `songInfo = title + ' ' + artist + ' ' + album`，用于判断「这首歌是不是日文歌」；
   - `preferJapanese = hasJapaneseKana(songInfo)`；
   - `signature`（UI 侧）：行文本 + autoTimed + `line.romanization` + token 文本，用于判断是否换了歌词。
4. 若歌词自带 TTML 注音且每行都有：直接安装，**不调用转换、不写缓存**。
5. 否则查 `romajiService.peekSong(...)`（同步内存，用于切回已算过的歌不闪空）；命中即装。
6. 未命中：`romajiService.convertSong(...)` → 先查磁盘缓存 `RomajiCache` → 未命中则把整首歌发给后台 isolate。
7. isolate 首次请求时才 `Kuroshiro().init()`（加载词典，数百 ms～数秒、几十 MB 内存），之后常驻复用。
8. 结果：`List<RomajiLine?>`（与行对齐）；写入两条内存缓存（同步 peek 8 首、普通 8 首）+ 磁盘缓存（200 首，2s 去抖写 JSON）。
9. 渲染：非当前行显示整行注音 `RomajiLine.text`；当前卡拉OK行仅在**歌词自带注音**时按 token 显示 `RomajiLine.words`（`showWordRomajiFor` 要求 `romanization != null`），否则整行注音。
10. 失败语义：isolate 崩溃/超时（20s）/异常 → 返回 `null` 列表 → 歌词页照常显示原文（`_romaji = null`），**不弹错误**。

### 1.3 缓存（现状）

- 同步内存：`_syncSongs`，最多 8 首，键同磁盘键；用于同帧安装。
- 内存缓存：`_cache`（行级 `convertLines`，最多 8 条）+ `_inFlight` 单飞；`_inFlightSongs` 对歌曲级同样单飞。
- 磁盘：`RomajiCache`，文件 `${appSupportDir.path}/romaji_cache.json`，`version: 1`，`maxSongs: 200`，内存 LRU 8，`saveDelay 2s`，写入失败静默忽略；同 `songId` 的旧键会被新键替换（避免过期变体堆积）。
- 键（见 §4）包含 `songId`、歌词内容签名、歌曲信息签名、`preferJapanese`、缓存版本号。

### 1.4 体积代价（为什么要抽出去）

- `flutter build apk --analyze-size` 显示 `lib/arm64-v8a/libapp.so`（38.8MB）中 **package:kuromoji ≈ 23MB**，几乎全部是内嵌词典。
- Dart AOT 产物随 APK 分发，无法按需下载；词典对绝大多数用户是纯浪费（只有日文歌用得到注音，且默认开关是关）。
- 抽成服务后客户端只剩 HTTP 调用与本地小缓存（JSON，几百 KB 上限），词典只在服务器内存加载一次。

---

## 2. 判定规则（必须逐条复刻）

### 2.1 日文信号

```dart
final _kanaPattern = RegExp(r'[\u3040-\u30ff\u31f0-\u31ff]');
bool hasJapaneseKana(String text) => _kanaPattern.hasMatch(text);
bool hasCjkIdeographs(String text) => RegExp(r'[㐀-鿿]').hasMatch(text);
```

- 歌词里**没有任何假名**且 `preferJapanese == false` → 整首不转换，直接返回全 `null`。
- `preferJapanese` 来自 `title/artist/album` 含假名（日文歌名的常见情形）。
- 歌级判定只做一次：`songIsJapanese = preferJapanese || 歌词内容行中任意一行含假名`。一首日文歌里「纯汉字行」也要转换（否则注音断断续续）——单行判定会漏掉这些行。

### 2.2 哪些行是歌词

```dart
_creditPattern = ^(作词|作詞|作曲|编曲|編曲|制作|製作|混音|母带|母帶|翻译|翻譯|演唱|和声|和聲|录音|錄音|lyrics?|composed|arranged|produced|mixed|mastered|translated)(\s+by)?\s*[:：]
_placeholderPattern = ^(纯音乐|純音樂|暂无歌词|暫無歌詞|无歌词|無歌詞|instrumental|no lyrics|//|[\s\*＊・.。…\-—_=~]+)$
isLyricContentLine(text) = trim 非空 && 不匹配上面两个
```

制作人/作曲行、纯音乐占位行不参与判定也不转换（否则中文 credit 行里出现日文人名会把整首歌误判成日文）。

### 2.3 每行是否转换

```dart
shouldRomanise(raw) = isLyricContentLine(raw) &&
  (hasJapaneseKana(raw) || (songIsJapanese && hasCjkIdeographs(raw)));
```

### 2.4 清洗

`sanitizeRomajiText`：把控制字符、零宽字符（U+200B–U+200F、U+202A–U+202E、U+2060、U+FEFF）、不换行空格 U+00A0、全角空格 U+3000 全部替换为普通空格，然后连续空白折叠、trim。原因：Kuroshiro 对某些不可见字符会直接抛错或原样保留，导致「日文夹在罗马音里」。

`normalizeAnnotatedReading`：歌词里常见 `運命(さだめ)`、`溶(な)くなる` 这类行内标注，用括号里的假名替换汉字部分（正则 `([㐀-鿿々]+)[（(]([぀-ヿー]+)[）)]`）。这既避免分词器猜错生僻读音，也避免括号让转换失败。

---

## 3. 转换算法（必须逐条复刻）

### 3.1 单行转换

```
输入 raw
→ text = normalizeAnnotatedReading(sanitizeRomajiText(raw))
→ 尝试 kuroshiro.convert(text, to: romaji, mode: spaced)
→ 结果 normalizeRomajiSpacing（连续空白折叠、trim）
→ 若结果为空 或 仍含日文脚本（假名/汉字）→ 视为失败
→ 失败时按空白切成若干 part，逐个 convert；全部成功则拼接，任一失败整行返回 null
```

要点：

- **绝不发布半转换结果**：宁可这行没有注音，也不能出现「日文+罗马音」混排（`containsJapaneseScript` 检查）。
- `mode: spaced` = 词间空格；之后统一压成单空格。
- 逐片重试只按空格切分，不按 token 切分。

### 3.2 词级注音（卡拉OK行）

只对 `line.tokens.length > 1 && !line.autoTimed` 的行处理：

1. 先算整行注音 `lineRomaji`；
2. 对每个 token 单独转换（同样 `shouldRomanise` 判定）；
3. `mergeRomajiWords`：token 自己的转换结果可用（非空且不含日文）就用它，否则用整行注音的按权重切片兜底；
4. 权重切片 `distributeRomajiAcrossTokens`：
   - `romajiSpokenWeight(text)` = 该 token 里假名/汉字的字符数（标点、拉丁字母计 0）；
   - 把整行罗马音按空格切成 `words`，按各 token 权重占比分配词数；
   - **最大余数法**：先取 floor，剩余词按小数部分从大到小分配，平票按 token 顺序；
   - 权重全 0（整行无日文）→ 全部 null。
5. 输出 `RomajiLine{text: lineRomaji, words: [...]}`。

设计原因（客户端注释已写明）：逐个 token 调 Kuroshiro 会让一首词级时间轴的歌产生上百次调用，20s 超时都等不到；而分词器是上下文相关的，单个汉字单独转换可能失败或读错，整行转换更可靠。

### 3.3 词级注音当前只用于「歌词自带注音」

渲染层 `showWordRomajiFor`（`lyric_list_view.dart:30`）要求：当前行 && 卡拉OK && 词级 && 非 autoTimed && `line.romanization != null` && `words` 非空。也就是说：

- TTML 自带 `ttm:role="x-roman"` 时，用服务/本地算出的 `words` 在逐词下标注音；
- 普通 LRC/无注音 TTML 即使算出 `words`，也只在当前行下方显示整行注音（避免把「整行罗马音切片」逐词显示造成错位观感）。

服务端仍应返回 `words`（客户端会缓存并渲染），但不要假设它一定会被展示。

### 3.4 不需要计算的路径

- `LyricLine.romanization != null` 且每行都有：客户端直接使用，**不请求服务、不写缓存**。
- `lyricsRomajiNotifier == false`（默认）：完全不请求。
- 歌词为空：不请求。

---

## 4. 缓存键与版本（客户端/服务端必须一致）

### 4.1 客户端键公式

```dart
const int romajiCacheVersion = 1;

// 每行: 文本 + \u0001 + token 文本用 \u0002 连接
// 行间用 \u0003 分隔
String romajiContentSignature(List<String> lineTexts, [List<List<String>> tokenTexts = const []]) {
  final buffer = StringBuffer();
  for (var i = 0; i < lineTexts.length; i++) {
    buffer.write(lineTexts[i]); buffer.write('\u0001');
    if (i < tokenTexts.length) buffer.write(tokenTexts[i].join('\u0002'));
    buffer.write('\u0003');
  }
  return md5.convert(utf8.encode(buffer.toString())).toString(); // 32 hex
}

String romajiSongInfoSignature(String info) => md5.convert(utf8.encode(info)).toString();

String romajiCacheKey({songId, contentSignature, infoSignature, preferJapanese}) {
  final raw = [romajiCacheVersion, songId, contentSignature, infoSignature, preferJapanese].join('\u0000');
  return md5.convert(utf8.encode(raw)).toString(); // 32 hex
}
```

- `songId` 用 App 的歌曲 id（本地源是路径/数据库 id，流源是服务器 id）。
- 同一首歌歌词重新对齐（改了一个词的时间）→ token 文本或行文本变化 → contentSignature 变 → 键变 → 重算。这是刻意的：注音跟着歌词版本走。
- 元数据（title/artist/album）变化会改变 `infoSignature`，因为日文判定依赖歌名，避免「改了歌名仍用旧判定」。

### 4.2 服务端要求

1. **直接复用上述键**：客户端把算好的 `cacheKey` 发给服务端，服务端不重新推导（少一次差异来源）。
2. 服务端缓存表以 `cacheKey` 为主键，值为结果 JSON + `engineVersion` + `createdAt`。
3. 响应必须带 `engine: {name, version, dictionary, dictionaryHash}`；客户端若发现 `engineVersion` 与自己记录的不一致，应把本地缓存视为失效（或接受服务结果并更新本地版本）。
4. 算法或词典升级 → 服务端 `algorithmVersion` +1，客户端 `romajiCacheVersion` 同步 +1（旧缓存自然不再命中）。
5. 词典哈希：服务端启动时对词典文件算 sha256，健康接口暴露；客户端首次连接后记录，用于排查「两端结果不一致」。
6. 客户端仍保留本地磁盘缓存（`romaji_cache.json`，200 首）：服务端命中率再高，切歌也不该等网络；本地命中直接渲染。

---

## 5. 接口设计

### 5.1 通用

- Base URL：`https://romaji.example.com`；App 配置 `romajiApi.baseUrl` + `token`。
- 鉴权：`Authorization: Bearer <token>`。
- 编码：JSON；文本 UTF-8；响应中歌词文本不做 HTML 转义。
- 错误结构同 scrape-api：`{"error":{"code","message","retryable","requestId"}}`。
- 请求体上限：单次最多 500 行、每行最多 2000 字符、总文本 ≤ 512KB；超限 413。

### 5.2 `GET /api/v1/health`

```json
{
  "ok": true,
  "version": "1.0.0",
  "engine": {
    "name": "kuroshiro+kuromoji",
    "version": "kuroshiro@1.0.5/kuromoji@1.0.5 (Dart)",
    "dictionary": "ipadic",
    "dictionaryHash": "sha256:...",
    "algorithmVersion": 1
  },
  "cache": {"entries": 12840, "bytes": 51234567, "hitRateLastHour": 0.87},
  "queue": {"pending": 0, "workers": 2}
}
```

`ok=false` 时客户端视为服务不可用（直接不请求）。

### 5.3 `GET /api/v1/romaji/{cacheKey}` — 查缓存

客户端先查本地磁盘，未命中再查服务缓存：

```
GET /api/v1/romaji/9f2c...e1
```

- 200：返回 §5.4 的响应体（`cache.hit = true`），**不产生转换**。
- 404：未缓存（客户端随后 POST convert）。
- 可选 `?wait=true`：服务端在 404 时改为「同步转换」并返回 200（适合单曲弹窗场景；批量预取不要用，避免长连接堆积）。
- 响应带 `Cache-Control: private, max-age=0`（客户端自己管理缓存），`ETag` 可选。

### 5.4 `POST /api/v1/romaji/convert` — 转换

请求：

```json
{
  "cacheKey": "9f2c...e1",
  "songId": "local:/music/椎名林檎/三文ゴシップ/01.flac",
  "songInfo": "丸の内サディスティック 椎名林檎 三文ゴシップ",
  "preferJapanese": false,
  "lines": [
    {"text": "作詞 : 椎名林檎"},
    {"text": "君の名前を呼ぶよ", "tokens": ["君", "の", "名前", "を", "呼ぶよ"]},
    {"text": "Hello world"}
  ],
  "options": {
    "includeWords": true,
    "store": true,
    "algorithmVersion": 1
  }
}
```

响应：

```json
{
  "cacheKey": "9f2c...e1",
  "engine": {"name": "kuroshiro+kuromoji", "algorithmVersion": 1, "dictionaryHash": "sha256:..."},
  "lines": [
    null,
    {"text": "kimi no namae o yobu yo", "words": ["kimi", "no", "namae", "o", "yobu yo"]},
    null
  ],
  "cache": {"hit": false, "stored": true},
  "elapsedMs": 42
}
```

语义：

- `lines` 与输入一一对应、长度相同、顺序相同；不可转换的行为 `null`（不是空对象）。
- `words` 仅对带 `tokens` 的行返回（长度与 tokens 对齐，不可分配处为 `null`）；`includeWords=false` 时省略。
- `preferJapanese` 缺省 false。服务端必须按 §2/§3 做歌级判定，不能信 `preferJapanese` 就直接全转。
- `store=false`：只转换不写服务端缓存（调试用）。
- `algorithmVersion` 不匹配 → 400 `engine_version_mismatch`（客户端应升级缓存版本或降级本地渲染）。
- 相同 `cacheKey` 已在缓存中：直接返回缓存结果，`cache.hit=true`，`elapsedMs` 极小。
- 失败的行走 null 并累计 `failures: n`（顶层字段），不返回 500（部分失败仍可用）。

### 5.5 `POST /api/v1/romaji/batch` — 批量转换（后台预取/多首）

用于「切歌前预取下一首」或「歌单批量生成注音」：

```json
{
  "items": [
    {"cacheKey": "...", "songId": "...", "songInfo": "...", "preferJapanese": false,
     "lines": [{"text": "..."}, ...], "tokens": [[], ["君","の"], ...]}
  ],
  "options": {"includeWords": true, "store": true}
}
```

- 行为：逐项查缓存；未命中项在服务端排队转换；**同步返回**（单次 ≤ 8 首，避免长连接），每项带 `cache.hit` 与 `elapsedMs`。
- 批量上限：单次 ≤ 8 首同步；更多请分多次或改用 `prefetch`（见下）。
- 客户端预取用 `POST /api/v1/romaji/prefetch`：只传 `cacheKey + songId + songInfo + preferJapanese + lines + tokens`，服务端只做「未缓存则异步转换并写缓存」，立即返回 `202 {"accepted": n, "cached": m, "skipped": k}`；客户端不等待，下次 GET 自然命中。预取优先级低于用户主动请求（`user` > `prefetch`）。

预取请求：

```json
{"items":[{"cacheKey":"...","songId":"...","songInfo":"...","preferJapanese":false,"lines":[...],"tokens":[...]}]}
```

响应：`{"accepted": 3, "cached": 12, "skipped": 1}`。

### 5.6 `GET /api/v1/romaji/stats`

```json
{
  "requests": {"convert": 894, "cacheHits": 712, "prefetch": 210},
  "engine": {"avgConvertMs": 34, "p95ConvertMs": 120, "timeouts": 2},
  "songs": {"cached": 12840, "bytes": 51234567},
  "workers": {"count": 2, "busy": 0, "queue": 0}
}
```

### 5.7 `DELETE /api/v1/romaji/{cacheKey}`

删除单条缓存（调试/隐私用），返回 `{"deleted": true}`。

---

## 6. 服务端实现建议

### 6.1 技术栈

- **Node.js（推荐）**：`kuroshiro` + `kuroshiro-analyzer-kuromoji`，与客户端 Dart 版的算法、词典（IPADIC）、`spaced` 模式输出最接近；词典包 `kuromoji`（npm 0.1.x）自带。客户端 Dart 版用的是 pub.dev 的 `kuromoji` 1.0.5（Lexedia 移植，同一 IPADIC 词典），两端输出必须以 §6.3 的 golden 语料逐字比对确认。
- 不建议 Python（`pykakasi`/`SudachiPy` 的分词与读音策略不同，会与旧 App 结果不一致）或 Go（`kagome` 需要自行准备 IPADIC，输出仍需逐条对比）。
- 备选：Java + `atilika kuromoji`（与 JS 词典同源），但进程更重。

### 6.2 关键实现点

1. 进程启动时**预热**：加载词典（约 1–3s，内存 150–300MB），并转换一句固定文本；`/health` 就绪前返回 503。
2. CPU 密集：`worker_threads` 池（默认 2 个，`WORKERS` 环境变量），主线程只做 HTTP 与缓存；每个 worker 各持一个 Kuroshiro 实例（词典在 worker 内各加载一份，内存翻倍但隔离崩溃）。
3. 请求队列：两级优先级（`user` > `prefetch`），单请求最长 15s（客户端 20s 超时留余量）；超过 500 行拒绝而非拖垮 worker。
4. 缓存：SQLite（WAL）表 `romaji(cache_key TEXT PRIMARY KEY, payload TEXT, engine_version INT, created_at INT, used_at INT)`；LRU 上限（默认 5 万首 / 4GiB），定期清理。
5. 幂等：同 `cacheKey` 的并发请求 single-flight；`store=false` 不进表。
6. 版本：`algorithmVersion` 常量 + `dictionaryHash` 启动时计算；`/health` 暴露。升级算法时保留旧版本键前缀（`v2:` 前缀），避免新旧结果混用。
7. 隐私：不写歌词明文日志；缓存文件可选加密（SQLCipher）；`DELETE` 接口可清。
8. 部署：Docker 单容器 + 卷存 SQLite；`--memory=512m` 起步；只对内网/WireGuard。

### 6.3 与客户端的一致性验收

- 用客户端现有的 `test/lyrics_romaji_test.dart` 与 `test/romaji_cache_test.dart` 里的用例作为 **golden corpus**：同一批歌词，Dart 版输出必须逐字等于服务端输出（含 null 位置、`words` 分配）。
- 额外录 30–50 首真实日文歌词（假名、汉字、带行内标注、带英文混排、带 credit 行、纯汉字行、词级 TTML），生成 `goldens.json` 作为 CI fixture；算法任何改动跑 golden diff。
- 注意确定性：Kuroshiro 输出是确定性的；但**不要**在服务端加「自定义词典/用户词表」而不升级 `algorithmVersion`，否则两端永久不一致。

---

## 7. 并发与性能

| 场景 | 期望 |
| --- | --- |
| 本地缓存命中（客户端 JSON） | 同帧渲染，无网络 |
| 服务缓存命中（GET） | < 150ms RTT，服务端 < 5ms |
| 冷转换一整首（40 行，含词级） | 1–3s（词典已预热）；20 行内 < 1s |
| 切歌预取 | 播放开始后异步 prefetch 下一首 + 下下首，用户不感知 |
| 并发用户 | 个人使用，单实例 2 worker 足够；多设备共享时按 4 worker |

- 客户端**不要**对同一首歌并发请求；也不要在拖动进度条/歌词滚动时触发转换（只在切歌、歌词文本变化、开关打开时触发）。
- 预取优先级低，且服务端可合并相同 cacheKey。
- 失败重试：网络错误最多重试 1 次（间隔 500ms）；404 不重试（直接 POST convert）；5xx 不重试（按不可用处理，下次切歌再试）。

---

## 8. App 侧对接与降级

### 8.1 改动面

保持 `RomajiService` 的公开 API 不变，只换内部实现：

- `peekSong(...)`：查本地同步内存（不变）。
- `convertSong(...)`：先查本地 `RomajiCache`；未命中 → `GET /romaji/{key}`；404 → `POST /romaji/convert`；结果写回本地磁盘缓存。
- `convertLines(...)`：保留给测试/兼容，内部同样走 HTTP。
- 删除：`_romajiWorkerMain`、`_convertLine`、`kuromoji`/`kuroshiro` 依赖、`Kuroshiro().init()`。
- 新增：`lib/base/services/romaji_api.dart`（Dio client，超时 8s，2 次重试策略如上）。
- 预取：切歌后（`audio_handler` 的歌曲加载完成处）用 `POST /romaji/prefetch` 提交下一首（若开关打开且本地缓存未命中）；不阻塞播放。
- 配置：设置 → 音乐源和服务 → 罗马音服务（地址、Token、测试连接）。开关仍是 `lyricsRomajiNotifier`；服务未配置时开关可打开但只显示本地缓存结果（无则原文），并提示一次「未配置注音服务」。

### 8.2 降级矩阵

| 情况 | 行为 |
| --- | --- |
| 开关关（默认） | 不请求、不缓存、不显示 |
| 服务未配置 | 用本地缓存；无缓存则原文；设置页显示「未配置」 |
| 服务不可达 / 超时 | 用本地缓存；无缓存则原文；不弹窗、不重试超过 1 次 |
| `engine_version_mismatch` | 清本地缓存、按不可用处理；日志记录一次 |
| TTML 自带注音 | 始终优先，完全不请求（与服务无关） |
| 歌词为空 / 无日文 | 不请求 |

可选「轻量本地兜底」（第二阶段，若用户在意离线）：内置 假名→罗马音 映射表（约 5–10KB）+ 汉字直接跳过，只给假名行注音。它不能替代 Kuroshiro（汉字读不出），但离线时比完全没有好。默认不启用，避免「有的行有、有的行没有」观感。**不建议**保留任何本地分词词典（那就白抽了）。

### 8.3 减体积与验证

1. 移除 `kuroshiro` 依赖、`flutter pub get`；
2. `flutter build apk --analyze-size` 对比 `libapp.so` 与 APK 总量（预期 libapp.so 减少约 20MB+，APK 减少 6–10MB）；
3. 同机对比同一首歌注音结果（旧版截图/文字 vs 新版）逐行一致；
4. 无服务时确认歌词页不卡、不空白、无错误提示。

---

## 9. 隐私与版权

- 歌词是受版权保护的内容：服务端**不提供**歌词检索/分发接口，只按内容哈希存取注音结果；日志不打印歌词明文。
- 缓存落盘可选加密；`DELETE /romaji/{key}` 可清理。
- 单用户 token；不统计可识别信息；`/stats` 只给聚合数。

---

## 10. 错误码

| code | HTTP | 含义 | 客户端动作 |
| --- | --- | --- | --- |
| `invalid_request` | 400 | JSON/字段类型错误 | 视为不可用 |
| `key_mismatch` | 400 | cacheKey 与内容签名不符 | 用服务端重算键或视为不可用 |
| `engine_version_mismatch` | 409 | `algorithmVersion` 不匹配 | 清本地缓存、升级客户端 |
| `too_many_items` | 413 | 批量超 20 首 / 文本超限 | 拆批 |
| `unauthorized` | 401 | token 错 | 提示配置 |
| `not_found` | 404 | GET 缓存未命中 | POST convert |
| `queue_full` | 429 | 队列满 | 稍后重试（≤1 次） |
| `engine_timeout` | 504 | 转换超时 | 原文显示，不重试 |
| `engine_unavailable` | 503 | 词典未加载/worker 崩溃 | 原文显示，稍后再试 |
| `internal` | 500 | 其他 | 原文显示 |

---

## 11. 测试与验收

### 11.1 服务端单测

- 判定：`hasJapaneseKana`（平假名/片假名/半角片假名/汉字/中文/拉丁）、`isLyricContentLine`（中英 credit、占位行、空行）、`songIsJapanese`（纯汉字行 + 一行假名 → 全转）。
- 清洗：零宽字符、NBSP、全角空格、行内标注、连续空白。
- 转换：整行成功；半转换拒绝（含罕见汉字）；分片重试；空行 → null；credit 行 → null。
- 词级：`romajiSpokenWeight`、最大余数分配（含平票、权重 0、words 少于 tokens、tokens 少于 words）、`mergeRomajiWords` 的 own/fallback 选择。
- 缓存键：构造与 Dart 版一致的 md5（golden 键值），内容/token/歌曲信息/开关任一变化键必变。
- 缓存：GET 命中/404、single-flight、`store=false`、LRU 淘汰、engineVersion 隔离。
- 接口：部分失败仍 200、`failures` 计数、批量上限、错误码。
- 确定性：同一输入连续 100 次结果逐字节一致；重启后一致。

### 11.2 验收清单

- [ ] `goldens.json`（30–50 首真实日文歌词）Dart 旧版与服务端输出逐行一致。
- [ ] 冷转换整首 40 行 ≤ 3s；缓存命中 ≤ 150ms。
- [ ] App 移除依赖后 APK 体积实测记录（libapp.so 降幅、APK 总降幅）。
- [ ] 服务断开时歌词页行为符合 §8.2，无 UI 异常。
- [ ] 切歌预取生效：切到下一首时注音即时出现（或首次显示延迟 ≤ 300ms）。
- [ ] TTML 自带注音路径未被服务影响（不请求、不覆盖）。

### 11.3 后续增强（v2）

- 汉字的「送假名/熟字训」更大规模 golden 覆盖与词典升级流程。
- 简繁/中文歌误判防护增强（中文歌名含假名少见但存在）。
- 逐行级别按需转换（当前是整首一次性，短歌词文件无所谓，超长歌词可懒转换）。
- 与服务端 `lain-scrape-api` 共用同一部署实例（同一域名下不同路径、同一 token），减少运维面。

---

## 附录 A：现有代码对照

| 现有符号 | 位置 | 服务端对应 |
| --- | --- | --- |
| `hasJapaneseKana` / `hasCjkIdeographs` | `romaji.dart:12-22` | §2.1 |
| `isLyricContentLine` | `romaji.dart:34-39` | §2.2 |
| `sanitizeRomajiText` | `romaji.dart:51-66` | §2.4 |
| `normalizeAnnotatedReading` | `romaji.dart:76-81` | §2.4 |
| `normalizeRomajiSpacing` | `romaji.dart:84-86` | §3.1 |
| `distributeRomajiAcrossTokens` | `romaji.dart:105-180` | §3.2 |
| `mergeRomajiWords` | `romaji.dart:184-214` | §3.2 |
| `_convertLine` | `romaji.dart:565-610` | §3.1 |
| `_romajiWorkerMain` | `romaji.dart:612-696` | §3 全流程 |
| `RomajiService` | `romaji.dart:216+` | §5 接口 + §8 客户端 |
| `romajiCacheKey` / `romajiContentSignature` / `romajiSongInfoSignature` | `romaji_cache.dart:60-113` | §4 |
| `RomajiLine` | `romaji_cache.dart:15-49` | §5.4 响应项 |
| `RomajiCache` | `romaji_cache.dart:124+` | 客户端本地缓存（保留） |
| `_loadRomaji` / `_installRomaji` / `showWordRomajiFor` | `lyric_list_view.dart:160-310, 30` | 客户端触发与渲染 |

## 附录 B：分配示例

输入（词级行）：

```
text:   "君の名前を呼ぶよ"
tokens: ["君", "の", "名前", "を", "呼ぶよ"]
lineRomaji: "kimi no namae o yobu yo"   // 7 个词
```

权重：`君`=1, `の`=1, `名前`=2, `を`=1, `呼ぶよ`=3 → 总 8。
配额：0.875, 0.875, 1.75, 0.875, 2.625。
floor：0,0,1,0,2（共 3）→ 余 4 词按小数部分：`呼ぶよ`(0.625)、`名前`(0.75) 先，然后平票按顺序 `君`、`の`、`を`。

> 具体词数分配随 `words` 数量变化，以上仅说明算法；**服务端不需要手写死分配，照 §3.2 实现即可，golden 用例固定最终结果**。

另外注意：客户端会先尝试每个 token 自己的转换（`君`→`kimi`、`の`→`no`…），own 结果可用时优先，整行切片只是兜底。所以服务端示例输出应以 golden 语料为准，不要按权重手推。
