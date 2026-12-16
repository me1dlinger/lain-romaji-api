# lain-romaji-api 接口文档

把日文歌词逐行转换为罗马音，支持单首转换、批量转换、后台预取和持久缓存。

- 服务端默认端口 `8386`，下文以 `http://localhost:8386` 为例。
- `/api/v1/*` 返回 JSON；其中 `/api/v1/health` 公开，其余接口需要 API 密钥。
- 控制台页面 `/`、`/logs`、`/docs` 由服务端校验登录 Cookie；未登录时直接返回登录页。
- `/health` 与静态资源公开。

---

## 目录

1. [通用约定](#1-通用约定)
2. [鉴权](#2-鉴权)
3. [接口清单](#3-接口清单)
4. [GET /health — 服务状态](#4-get-health--服务状态)
5. [GET /api/v1/health — 运行状态](#5-get-apiv1health--运行状态)
6. [POST /api/v1/romaji/convert — 单首转换](#6-post-apiv1romajiconvert--单首转换)
7. [POST /api/v1/romaji/batch — 批量转换](#7-post-apiv1romajibatch--批量转换)
8. [POST /api/v1/romaji/prefetch — 后台预取](#8-post-apiv1romajiprefetch--后台预取)
9. [GET /api/v1/romaji/stats — 运行统计](#9-get-apiv1romajistats--运行统计)
10. [GET /api/v1/romaji/<cacheKey> — 读取缓存](#10-get-apiv1romaji--读取缓存)
11. [DELETE /api/v1/romaji/<cacheKey> — 删除缓存](#11-delete-apiv1romaji--删除缓存)
12. [控制台接口](#12-控制台接口)
13. [错误码](#13-错误码)
14. [客户端接入要点](#14-客户端接入要点)

---

## 1. 通用约定

### 地址与请求头

- Base URL：`http://localhost:8386`，由 `PORT` 决定实际端口。
- 请求体为 JSON 时使用 `Content-Type: application/json`；服务端响应为 `Content-Type: application/json; charset=utf-8`。
- 服务端允许跨域，响应带 `Access-Control-Allow-Origin: *` 与 `Access-Control-Allow-Headers: *`。

### 响应信封

不同路由使用不同信封，客户端需要按路径区分。

`/api/v1/*` 的成功响应是平铺 JSON，没有 `code`、`msg` 字段：

```json
{
  "cacheKey": "39f323099bbc5dc5e0d3f957a131b1fc",
  "engine": {
    "name": "kuroshiro+kuromoji",
    "algorithmVersion": 1,
    "dictionaryHash": "sha256:723801d3ef69c41fb171849dafff8352185e777da2469bac7bc22c181886dd54"
  },
  "lines": [{ "text": "kimi no namae o yobu yo", "words": ["kimi", "no", "namae", "o", "yobu yo"] }, null],
  "cache": { "hit": false, "stored": false },
  "elapsedMs": 4,
  "failures": 0
}
```

`/api/v1/*` 的业务错误使用 `error` 对象：

```json
{
  "error": {
    "code": "not_found",
    "message": "no cached conversion for that key",
    "retryable": false,
    "requestId": "3bc8661094690d81"
  }
}
```

但鉴权与限流发生在业务路由之前，返回的是控制台信封，而不是 `error` 对象：

```json
{ "code": 403, "msg": "invalid api key", "body": null }
```

```json
{ "code": 429, "msg": "rate limited", "body": null }
```

`/api/auth/*`、`/api/logs` 以及控制台页面使用另一种信封：

```json
{ "code": 200, "msg": "success", "body": {} }
```

`/health` 与 `/api/v1/health` 返回平铺状态对象。未匹配的路由返回纯文本 `Route not found` 与 HTTP 404。

### 时间与哈希

- `createdAt`、`expiresAt` 是 UTC 的 ISO 8601 字符串，通常带 6 位微秒和 `Z`，例如 `2026-12-15T06:28:12.810643Z`。
- `elapsedMs`、`durationMs` 是整数毫秒。
- `requestId` 是 16 位小写十六进制。
- `cacheKey` 是 32 位小写十六进制 MD5。
- `dictionaryHash` 是 `sha256:` 加 64 位小写十六进制。
- 当前 `algorithmVersion` 为 `1`。

### 缓存键

`cacheKey` 标识一首歌的一种转换输入，计算方式为：

1. 每行内容签名：`md5(line.text + \x01 + line.tokens.join(\x02) + \x03)`；
2. 歌曲信息签名：`md5(songInfo)`；
3. `cacheKey = md5([1, songId, 内容签名, 信息签名, preferJapanese].join(\x00))`。

其中 `1` 是缓存版本；`tokens` 无论是行内字段还是批量项顶层字段，都会参与计算。`cacheKey` 省略时由服务端计算并在响应中返回；提供时默认会重新计算并比对。

---

## 2. 鉴权

密钥来源按以下优先级读取：

1. 环境变量 `API_KEY`；
2. 配置文件（默认 `./config.conf`）的 `[api] api_key`；
3. 默认值 `admin@romaji`。

`/api/v1/*`（`GET /api/v1/health` 除外）与 `/api/logs` 接受以下任一凭据：

| 方式 | 示例 |
| --- | --- |
| 请求头 | `X-API-Key: admin@romaji` |
| Bearer | `Authorization: Bearer admin@romaji` |
| 查询参数 | `?api_key=admin@romaji` |
| 会话 Cookie | 登录后携带 `lain_romaji_session` |
| 记住登录 Cookie | 登录时 `remember=true`，携带 `lain_romaji_remember` |

服务端按 `X-API-Key`、`Authorization: Bearer`、`?api_key=`、会话 Cookie、记住 Cookie 的顺序读取，使用第一个找到的凭据。

凭据缺失或错误返回 HTTP 403：

```json
{ "code": 403, "msg": "invalid api key", "body": null }
```

查询参数会把密钥写进 URL，只建议在无法设置请求头的场景使用；请求日志会剥掉 `api_key`、`apikey`、`token`、`key` 参数。

### 登录 Cookie

| Cookie | 有效期 | 属性 |
| --- | --- | --- |
| `lain_romaji_session` | 12 小时（`Max-Age=43200`） | `Path=/; HttpOnly; SameSite=Lax`，HTTPS 时加 `Secure` |
| `lain_romaji_remember` | 30 天（`Max-Age=2592000`） | 同上 |

`remember=true` 时登录会同时签发两个 Cookie。持有有效的记住 Cookie 时，访问需要登录的页面或调用 `GET /api/auth/session` 会续签 12 小时的会话 Cookie。

### 限流

- `/api/v1/*` 默认每 IP 每分钟 120 次，由 `RATE_LIMIT_PER_MINUTE` 控制；超限返回 HTTP 429 与 `Retry-After` 秒数。
- 登录接口单独限制每 IP 每分钟 10 次。
- 鉴权失败发生在限流之前，因此错误密钥的请求不占用 API 限流额度。

`API_KEY` 为空时，`/api/v1/*` 与 `/api/logs` 不再校验密钥；控制台页面仍要求登录，且此时没有可输入的密钥，页面无法登录。

---

## 3. 接口清单

| 方法 | 路径 | 鉴权 | 说明 |
| --- | --- | --- | --- |
| GET | `/health` | 公开 | 服务与引擎状态 |
| GET | `/api/v1/health` | 公开 | 同上，API 路径 |
| POST | `/api/v1/romaji/convert` | 需要 | 转换一首歌 |
| POST | `/api/v1/romaji/batch` | 需要 | 批量转换，最多 8 首 |
| POST | `/api/v1/romaji/prefetch` | 需要 | 后台预取，立即返回 202 |
| GET | `/api/v1/romaji/stats` | 需要 | 请求、引擎与队列统计 |
| GET | `/api/v1/romaji/{cacheKey}` | 需要 | 按缓存键读取结果 |
| DELETE | `/api/v1/romaji/{cacheKey}` | 需要 | 删除缓存 |
| POST | `/api/auth/login` | 公开 | 校验密钥并签发登录 Cookie |
| POST | `/api/auth/logout` | 公开 | 清除登录 Cookie |
| GET | `/api/auth/session` | 公开 | 查询当前会话 |
| GET | `/api/logs` | 需要 | 请求日志 |
| GET | `/` | 登录 Cookie | 转换台页面 |
| GET | `/logs` | 登录 Cookie | 请求日志页面 |
| GET | `/docs` | 登录 Cookie | 接口文档页面 |

---

## 4. GET /health — 服务状态

无需鉴权。返回与 `GET /api/v1/health` 相同的结构。

```sh
curl http://localhost:8386/health
```

引擎就绪时 HTTP 200；词典仍在加载时 HTTP 503，`ok` 为 `false`。

```json
{
  "ok": true,
  "version": "1.0.4",
  "engine": {
    "name": "kuroshiro+kuromoji",
    "version": "kuroshiro@1.0.5/kuromoji@1.0.5 (Dart)",
    "dictionary": "ipadic",
    "dictionaryHash": "sha256:723801d3ef69c41fb171849dafff8352185e777da2469bac7bc22c181886dd54",
    "algorithmVersion": 1
  },
  "cache": { "entries": 0, "bytes": 0, "hitRateLastHour": 0.0 },
  "queue": { "pending": 0, "workers": 1 },
  "workers": 1,
  "workersReady": 1,
  "queueDepth": 0,
  "rssBytes": 268435456,
  "engineState": "ready",
  "memory": {
    "rssBytes": 268435456,
    "availableBytes": 4294967296,
    "limitBytes": 0,
    "minFreeBytes": 100663296,
    "workerBytes": 314572800,
    "blocked": false
  }
}
```

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `ok` | bool | 引擎是否就绪 |
| `version` | string | 服务版本 |
| `engine.name` | string | 引擎名称 |
| `engine.version` | string | 引擎版本 |
| `engine.dictionary` | string | 词典名 |
| `engine.dictionaryHash` | string | 词典内容哈希 |
| `engine.algorithmVersion` | int | 转换算法版本，当前为 1 |
| `cache.entries` | int | 缓存歌曲数 |
| `cache.bytes` | int | 缓存占用字节数 |
| `cache.hitRateLastHour` | number | 最近一小时命中率，0–1 |
| `queue.pending` | int | 排队中的转换数 |
| `queue.workers` | int | 转换 worker 总数 |
| `workers` | int | 转换 worker 总数，与 `queue.workers` 相同 |
| `workersReady` | int | 已完成词典加载、可以接任务的 worker 数 |
| `queueDepth` | int | 排队中的转换数，与 `queue.pending` 相同 |
| `rssBytes` | int | 服务进程常驻内存字节数 |
| `engineState` | string | `ready` 就绪、`starting` 加载中、`blocked` 内存不足未加载、`recovering` 超时过多暂停 60 秒 |
| `memory.rssBytes` | int | 服务进程常驻内存字节数 |
| `memory.availableBytes` | int | 宿主还允许本进程申请的字节数，0 表示读不到 |
| `memory.limitBytes` | int | 容器内存上限，0 表示未限制 |
| `memory.minFreeBytes` | int | 加载 worker 后要求保留的空闲内存 |
| `memory.workerBytes` | int | 一个 worker 的预估内存占用 |
| `memory.blocked` | bool | 是否因内存不足停止加载引擎 |

响应带 `Cache-Control: no-store`。

---

## 5. GET /api/v1/health — 运行状态

无需鉴权，内容与 `GET /health` 相同。

```sh
curl http://localhost:8386/api/v1/health
```

HTTP 200 表示就绪。HTTP 503 有三种原因，看 `engineState`：`starting` 是词典还在加载，`blocked` 是宿主内存不足、服务主动不加载引擎以免把机器拖进交换区，`recovering` 是连续超时后暂停重建 worker。字段说明见上一节。

---

## 6. POST /api/v1/romaji/convert — 单首转换

请求体：

| 字段 | 类型 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- | --- |
| `cacheKey` | string | 否 | 服务端计算 | 32 位小写十六进制 MD5；提供时默认校验 |
| `songId` | string | 否 | `""` | 歌曲标识，参与缓存键 |
| `songInfo` | string | 否 | `""` | 歌曲信息，参与缓存键 |
| `preferJapanese` | bool | 否 | `false` | 为 `true` 时整首按日文歌处理，汉字行即使没有假名也注音 |
| `lines` | array | 是 | — | 歌词行，最多 300 行 |
| `lines[].text` | string | 是 | — | 行文本，每行最多 1000 字符 |
| `lines[].tokens` | string[] | 否 | — | 该行的分词；空数组视为未提供 |
| `options` | object | 否 | — | 转换选项 |
| `options.includeWords` | bool | 否 | `false` | 是否返回逐词结果 |
| `options.store` | bool | 否 | `true` | 是否读写缓存 |
| `options.algorithmVersion` | int | 否 | — | 只接受 `1` |

`lines` 中所有行的文本合计不能超过 20000 字符，`tokens` 合计不能超过 8000 个；完整请求体不能超过 1 MiB。`tokens` 只允许出现在批量项里，单首请求顶层带 `tokens` 会被拒绝。

```sh
curl -H 'X-API-Key: admin@romaji' -H 'Content-Type: application/json' \
  -d '{
    "songId": "demo-2",
    "songInfo": "demo",
    "preferJapanese": false,
    "lines": [
      {"text": "君の名前を呼ぶよ", "tokens": ["君", "の", "名前", "を", "呼ぶよ"]},
      {"text": "Hello"}
    ],
    "options": {"includeWords": true, "store": false}
  }' \
  http://localhost:8386/api/v1/romaji/convert
```

成功返回 200：

```json
{
  "cacheKey": "39f323099bbc5dc5e0d3f957a131b1fc",
  "engine": {
    "name": "kuroshiro+kuromoji",
    "algorithmVersion": 1,
    "dictionaryHash": "sha256:723801d3ef69c41fb171849dafff8352185e777da2469bac7bc22c181886dd54"
  },
  "lines": [
    {
      "text": "kimi no namae o yobu yo",
      "words": ["kimi", "no", "namae", "o", "yobu yo"]
    },
    null
  ],
  "cache": { "hit": false, "stored": false },
  "elapsedMs": 4,
  "failures": 0
}
```

响应字段：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `cacheKey` | string | 本次转换的缓存键 |
| `engine.name` | string | 引擎名称 |
| `engine.algorithmVersion` | int | 算法版本 |
| `engine.dictionaryHash` | string | 词典哈希 |
| `lines` | array | 与请求行一一对齐；无法转换的行是 `null` |
| `lines[].text` | string | 整行罗马音 |
| `lines[].words` | array | 逐词结果，仅 `includeWords=true` 且该行 `tokens` 多于一个时出现 |
| `cache.hit` | bool | 是否命中缓存 |
| `cache.stored` | bool | 是否写入缓存；`store=false` 或缓存未启用时为 `false` |
| `elapsedMs` | int | 服务端耗时 |
| `failures` | int | 判定为日文但转换失败的行数 |

`lines` 中的 `words` 与 `tokens` 对齐，无法分配的词可能是 `null`。非日文行、制作信息行和占位行不会转换，对应位置为 `null`。

`options.store=false` 时不读也不写缓存；`options.algorithmVersion` 不是 `1` 返回 409 `engine_version_mismatch`；提供了 `cacheKey` 但与按请求内容重算的结果不一致时返回 400 `key_mismatch`。

错误响应：

| HTTP | 场景 |
| --- | --- |
| 400 `invalid_request` | JSON 无效、字段类型错误、缺少 `lines`、`cacheKey` 格式错误等 |
| 400 `key_mismatch` | 提供的 `cacheKey` 与请求内容不一致 |
| 403 | 密钥缺失或错误，控制台信封 |
| 409 `engine_version_mismatch` | `options.algorithmVersion` 不是 1 |
| 413 `too_many_items` | 行数、单行长度、文本总量、token 数或请求体超限 |
| 429 `queue_full` | 转换队列已满，`retryable` 为 `true` |
| 429 | 触发每 IP 限流，控制台信封，带 `Retry-After` |
| 503 `engine_unavailable` | 引擎加载中、因内存不足未加载、重启或关闭 |
| 504 `engine_timeout` | 单次转换超过 20 秒（`REQUEST_TIMEOUT_MS`），`retryable` 为 `true` |
| 500 `internal` | 未预期异常 |

---

## 7. POST /api/v1/romaji/batch — 批量转换

请求体：

| 字段 | 类型 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- | --- |
| `items` | array | 是 | — | 歌曲列表，最多 8 项 |
| `items[].cacheKey` | string | 否 | 服务端计算 | 同单首转换 |
| `items[].songId` | string | 否 | `""` | 歌曲标识 |
| `items[].songInfo` | string | 否 | `""` | 歌曲信息 |
| `items[].preferJapanese` | bool | 否 | `false` | 同单首转换 |
| `items[].lines` | array | 是 | — | 每首最多 300 行 |
| `items[].lines[].text` | string | 是 | — | 每行最多 1000 字符 |
| `items[].lines[].tokens` | string[] | 否 | — | 行内分词 |
| `items[].tokens` | string[][] | 否 | — | 按行覆盖行内分词；某一行为空时回退到行内 `tokens` |
| `options` | object | 否 | — | 所有歌曲共用的转换选项，字段同单首转换 |

每个歌曲项都受 300 行、单行 1000 字符、文本合计 20000 字符的限制；批量最多 8 首，请求体不能超过 1 MiB。

```sh
curl -H 'X-API-Key: admin@romaji' -H 'Content-Type: application/json' \
  -d '{
    "items": [
      {"songId": "demo-1", "lines": [{"text": "君の名前を呼ぶよ"}]},
      {"songId": "demo-2", "lines": [{"text": "夜に駆ける"}]}
    ],
    "options": {"includeWords": false, "store": true}
  }' \
  http://localhost:8386/api/v1/romaji/batch
```

成功返回 200：

```json
{
  "items": [
    {
      "cacheKey": "f18de49ecaf63bdb2c2d2c43e659328e",
      "engine": {
        "name": "kuroshiro+kuromoji",
        "algorithmVersion": 1,
        "dictionaryHash": "sha256:723801d3ef69c41fb171849dafff8352185e777da2469bac7bc22c181886dd54"
      },
      "lines": [{ "text": "kimi no namae o yobu yo" }],
      "cache": { "hit": false, "stored": true },
      "elapsedMs": 3,
      "failures": 0
    },
    {
      "cacheKey": "f8acc9ca3df1979c8f138fd0d32ac0d7",
      "engine": {
        "name": "kuroshiro+kuromoji",
        "algorithmVersion": 1,
        "dictionaryHash": "sha256:723801d3ef69c41fb171849dafff8352185e777da2469bac7bc22c181886dd54"
      },
      "lines": [{ "text": "yoru ni kakeru" }],
      "cache": { "hit": false, "stored": true },
      "elapsedMs": 4,
      "failures": 0
    }
  ]
}
```

每个 `items` 元素的结构与单首转换的成功响应相同。任何一项失败时整个请求返回错误，不会返回部分结果。

超过 8 项返回 413：

```json
{
  "error": {
    "code": "too_many_items",
    "message": "at most 8 songs per batch",
    "retryable": false,
    "requestId": "5d0e0f4c2b7a1938"
  }
}
```

---

## 8. POST /api/v1/romaji/prefetch — 后台预取

请求体与批量转换相同：`items` 最多 8 项，每项字段、文本限制和总分词规则一致；`options` 由所有项共用。

预取只负责把转换排入后台队列，不等待结果。无论 `options.store` 是什么，预取结果都会写入缓存。

```sh
curl -H 'X-API-Key: admin@romaji' -H 'Content-Type: application/json' \
  -d '{
    "items": [
      {"songId": "demo-3", "lines": [{"text": "夜に駆ける"}]},
      {"songId": "demo-4", "lines": [{"text": "君の名前を呼ぶよ"}]}
    ]
  }' \
  http://localhost:8386/api/v1/romaji/prefetch
```

成功返回 202：

```json
{ "accepted": 2, "cached": 0, "skipped": 0 }
```

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `accepted` | int | 本次新排入队列的歌曲数 |
| `cached` | int | 已有缓存、无需转换的歌曲数 |
| `skipped` | int | 已有相同转换在进行中、被合并的歌曲数 |

三个数之和等于 `items` 的长度。预取接口返回 202 只代表已接受，结果需要稍后通过 `GET /api/v1/romaji/{cacheKey}` 读取。校验失败、超限或队列满时返回与批量转换相同的错误。

---

## 9. GET /api/v1/romaji/stats — 运行统计

```sh
curl -H 'X-API-Key: admin@romaji' http://localhost:8386/api/v1/romaji/stats
```

成功返回 200：

```json
{
  "requests": { "convert": 8, "cacheHits": 2, "prefetch": 1 },
  "engine": { "avgConvertMs": 6, "p95ConvertMs": 21, "timeouts": 0 },
  "songs": { "cached": 6, "bytes": 351 },
  "workers": { "count": 1, "busy": 0, "queue": 0 }
}
```

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `requests.convert` | int | 实际执行的转换次数；缓存命中不计入 |
| `requests.cacheHits` | int | 所有入口的缓存命中次数 |
| `requests.prefetch` | int | 已接受的预取歌曲数 |
| `engine.avgConvertMs` | int | 最近 2000 次实际转换的平均耗时 |
| `engine.p95ConvertMs` | int | 最近 2000 次实际转换的 P95 耗时 |
| `engine.timeouts` | int | 转换超时次数 |
| `songs.cached` | int | 当前缓存歌曲数 |
| `songs.bytes` | int | 当前缓存占用字节数 |
| `workers.count` | int | worker 总数 |
| `workers.busy` | int | 忙碌的 worker 数 |
| `workers.queue` | int | 排队中的任务数 |

计数从进程启动开始累计，重启后归零。

---

## 10. GET /api/v1/romaji/<cacheKey> — 读取缓存

| 参数 | 位置 | 必填 | 说明 |
| --- | --- | --- | --- |
| `cacheKey` | 路径 | 是 | 32 位小写十六进制 |
| `wait` | 查询 | 否 | `1`、`true`、`yes`、`on` 时等待已经进行中的同一转换 |

```sh
curl -H 'X-API-Key: admin@romaji' \
  'http://localhost:8386/api/v1/romaji/f18de49ecaf63bdb2c2d2c43e659328e'
```

命中返回 200，结构与单首转换相同，`cache.hit` 为 `true`、`elapsedMs` 为 `0` 或极小值：

```json
{
  "cacheKey": "f18de49ecaf63bdb2c2d2c43e659328e",
  "engine": {
    "name": "kuroshiro+kuromoji",
    "algorithmVersion": 1,
    "dictionaryHash": "sha256:723801d3ef69c41fb171849dafff8352185e777da2469bac7bc22c181886dd54"
  },
  "lines": [{ "text": "kimi no namae o yobu yo" }],
  "cache": { "hit": true, "stored": true },
  "elapsedMs": 0,
  "failures": 0
}
```

未命中返回 404：

```json
{
  "error": {
    "code": "not_found",
    "message": "no cached conversion for that key",
    "retryable": false,
    "requestId": "3bc8661094690d81"
  }
}
```

`cacheKey` 格式不合法返回 400 `invalid_request`。`wait=true` 只加入已经存在的进行中转换；不存在的不会触发转换，仍返回 404；等待超过 15 秒返回 504 `engine_timeout`，`retryable` 为 `true`。200 与 404 响应带 `Cache-Control: private, max-age=0`。

---

## 11. DELETE /api/v1/romaji/<cacheKey> — 删除缓存

```sh
curl -X DELETE -H 'X-API-Key: admin@romaji' \
  http://localhost:8386/api/v1/romaji/f18de49ecaf63bdb2c2d2c43e659328e
```

成功返回 200：

```json
{ "deleted": true }
```

即使该键不存在也返回同样的响应。`cacheKey` 不是 32 位小写十六进制时返回 400 `invalid_request`。

---

## 12. 控制台接口

### POST /api/auth/login — 登录

| 字段 | 类型 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- | --- |
| `key` | string | 是 | — | API 密钥，首尾空白会去掉 |
| `remember` | bool | 否 | `false` | 是否同时签发 30 天记住 Cookie |

```sh
curl -i -c cookies.txt -H 'Content-Type: application/json' \
  -d '{"key": "admin@romaji", "remember": true}' \
  http://localhost:8386/api/auth/login
```

成功返回 200，并设置 `lain_romaji_session`；`remember=true` 时还设置 `lain_romaji_remember`：

```json
{
  "code": 200,
  "msg": "success",
  "body": {
    "authenticated": true,
    "expiresAt": "2026-12-15T18:27:40.477597Z"
  }
}
```

`expiresAt` 是 12 小时会话的到期时间；即使启用了记住登录，这里仍返回会话到期时间，记住 Cookie 的 30 天有效期不在此字段体现。

错误响应：

| HTTP | 响应体 | 场景 |
| --- | --- | --- |
| 400 | `{"code":400,"msg":"密钥不能为空","body":null}` | `key` 为空 |
| 400 | `{"code":400,"msg":"body must be JSON","body":null}` | 请求体不是合法 JSON |
| 401 | `{"code":401,"msg":"密钥不正确","body":null}` | 密钥错误 |
| 429 | `{"code":429,"msg":"尝试过于频繁","body":null}` | 每 IP 每分钟超过 10 次，带 `Retry-After` |

登录成功与失败都使用控制台信封，不使用 `error` 对象。

### POST /api/auth/logout — 退出登录

无需请求体，也不要求当前已登录。

```sh
curl -i -b cookies.txt -X POST http://localhost:8386/api/auth/logout
```

返回 200：

```json
{ "code": 200, "msg": "success", "body": { "authenticated": false } }
```

响应会把 `lain_romaji_session` 与 `lain_romaji_remember` 的 `Max-Age` 设为 `0`。

### GET /api/auth/session — 当前会话

只读取 Cookie，不接受 `X-API-Key`、Bearer 或 `?api_key=`。

```sh
curl -b cookies.txt http://localhost:8386/api/auth/session
```

有有效会话返回 200：

```json
{
  "code": 200,
  "msg": "success",
  "body": {
    "authenticated": true,
    "expiresAt": "2026-12-15T18:27:40.477597Z"
  }
}
```

只有记住 Cookie 时也会返回 200，并续签会话 Cookie。没有有效 Cookie 时 HTTP 状态是 401，但响应体仍是成功信封：

```json
{ "code": 200, "msg": "success", "body": { "authenticated": false } }
```

客户端应同时检查 HTTP 状态和 `body.authenticated`。

### GET /api/logs — 请求日志

需要 API 密钥或登录 Cookie。

| 参数 | 类型 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- | --- |
| `q` | string | 否 | — | 对路径、IP、查询串做包含匹配 |
| `status` | string | 否 | — | `2xx`、`3xx`、`4xx`、`5xx` 或具体状态码 |
| `method` | string | 否 | — | `GET`、`POST`、`PUT`、`DELETE`、`OPTIONS` |
| `ok` | string | 否 | — | `true`/`false`/`1`/`0`/`yes`/`no` |
| `since` | string | 否 | — | ISO 8601 时间，只返回该时间之后的记录 |
| `limit` | int | 否 | `50` | 每页数量，范围 1–200 |
| `offset` | int | 否 | `0` | 偏移量，范围 0–1000000 |

```sh
curl -H 'X-API-Key: admin@romaji' \
  'http://localhost:8386/api/logs?status=4xx&limit=2'
```

成功返回 200：

```json
{
  "code": 200,
  "msg": "success",
  "body": {
    "enabled": true,
    "items": [
      {
        "id": 15,
        "createdAt": "2026-12-15T06:28:12.810643Z",
        "method": "POST",
        "path": "/api/v1/romaji/batch",
        "query": "",
        "ip": "127.0.0.1",
        "status": 400,
        "ok": false,
        "durationMs": 0,
        "userAgent": "curl/7.88.1"
      }
    ],
    "total": 15,
    "limit": 2,
    "offset": 0,
    "summary": {
      "total": 15,
      "success": 7,
      "failed": 8,
      "successRate": 46.7,
      "avgDurationMs": 7.6,
      "maxDurationMs": 63
    }
  }
}
```

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `enabled` | bool | 请求日志是否启用 |
| `items` | array | 当前页记录，按 id 倒序 |
| `items[].id` | int | 自增 id |
| `items[].createdAt` | string | UTC ISO 8601 时间 |
| `items[].method` | string | HTTP 方法 |
| `items[].path` | string | 请求路径 |
| `items[].query` | string | 查询串，敏感参数已剥离 |
| `items[].ip` | string | 客户端 IP |
| `items[].status` | int | HTTP 状态码 |
| `items[].ok` | bool | 状态码是否为 2xx 或 3xx |
| `items[].durationMs` | int | 处理耗时 |
| `items[].userAgent` | string | User-Agent |
| `total` | int | 当前筛选条件下的记录总数 |
| `limit` | int | 本页数量 |
| `offset` | int | 本页偏移 |
| `summary.total` | int | 当前筛选条件下的总数 |
| `summary.success` | int | 成功数 |
| `summary.failed` | int | 失败数 |
| `summary.successRate` | number | 成功率百分比，保留一位小数 |
| `summary.avgDurationMs` | number | 平均耗时，保留一位小数 |
| `summary.maxDurationMs` | int | 最大耗时 |

只记录 `/api/*` 请求，排除 `/api/auth/*` 与 `/api/logs` 自身；请求体与歌词从不写入日志，查询参数中的 `api_key`、`apikey`、`token`、`key` 会被剥掉。日志默认保留 30 天。

参数不合法时返回控制台信封，例如：

```json
{ "code": 400, "msg": "status must be an HTTP code or 2xx..5xx", "body": null }
```

日志未启用时仍返回 200，`enabled` 为 `false`，`items` 为空，`summary` 的计数为 0。

### 控制台页面

| 路径 | 说明 |
| --- | --- |
| `/` | 转换台：粘贴歌词、逐行转换与复制 |
| `/logs` | 请求日志页面 |
| `/docs` | 接口文档页面 |

未登录时服务端返回 HTTP 200 的登录页，登录成功后才会发送页面本身。

---

## 13. 错误码

| HTTP | `error.code` / 信封 | 触发条件 |
| --- | --- | --- |
| 400 | `invalid_request` | JSON 解析失败；请求体不是对象；字段缺失或类型错误；`lines` 不是数组；`cacheKey` 不是 32 位小写十六进制；单首请求顶层带 `tokens` |
| 400 | `key_mismatch` | 提供了 `cacheKey`，但与按请求内容重算的结果不一致（`VERIFY_CACHE_KEY=true`） |
| 401 | 无 `error` 对象 | 登录密钥错误；或 `/api/auth/session` 没有有效 Cookie（后者响应体 `code` 仍为 200） |
| 403 | 无 `error` 对象 | `/api/v1/*`（`/api/v1/health` 除外）或 `/api/logs` 缺少或错误密钥；响应体为 `{"code":403,"msg":"invalid api key","body":null}` |
| 404 | `not_found` | 读取缓存未命中；`wait=true` 但没有进行中的转换 |
| 404 | 纯文本 `Route not found` | 路由不存在 |
| 409 | `engine_version_mismatch` | `options.algorithmVersion` 不是 1 |
| 413 | `too_many_items` | 请求体超过 1 MiB；批量超过 8 首 |
| 422 | `too_many_items` | 单首超过 300 行；单行超过 1000 字符；文本合计超过 20000 字符；token 合计超过 8000 |
| 429 | `queue_full` | 转换队列排队数达到 64，`retryable` 为 `true` |
| 429 | 无 `error` 对象 | `/api/v1/*` 超过每 IP 每分钟 120 次；或登录超过每 IP 每分钟 10 次 |
| 500 | `internal` | 未预期异常 |
| 503 | `engine_unavailable` | 引擎仍在加载、因内存不足未加载、worker 重启或服务关闭 |
| 504 | `engine_timeout` | 单次转换或 `wait=true` 等待超过 15 秒，`retryable` 为 `true` |

`error` 对象固定包含 `code`、`message`、`retryable`、`requestId`。`retryable` 为 `true` 时可以在退避后重试；`queue_full` 与部分 `engine_unavailable` 属于此类。

---

## 14. 客户端接入要点

- **批量上限**：单首最多 300 行、每行 1000 字符、文本合计 20000 字符、token 合计 8000 个；批量最多 8 首，请求体最多 1 MiB。
- **批量原子性**：批量中任意一项失败会让整个请求失败，不会返回部分结果。客户端应按项重试或拆成单首请求。
- **缓存没有 TTL**：转换结果写入 SQLite 后一直有效，直到按 LRU 淘汰。默认最多 50000 首、4 GiB，超出后淘汰最久未使用的记录。
- **缓存键**：客户端可以只使用响应返回的 `cacheKey`；若要自己生成，必须复现第 1 节的公式。算法版本变化时键的含义会变化，当前 `algorithmVersion` 为 `1`。
- **超时**：服务端单次转换上限 20 秒（`REQUEST_TIMEOUT_MS`），`wait=true` 的等待上限 15 秒。控制台请求超时为 60 秒；收到可重试的 504 或 503 后应退避重试。超时会直接替换该 worker：卡住的输入已经占满一个 CPU 核，不能继续留在进程里；五分钟内出现三次超时，引擎暂停 60 秒再重新加载，`/api/v1/health` 的 `engineState` 为 `recovering`。
- **队列**：转换队列最多 64 个任务，满了返回 429 `queue_full`；应按 `Retry-After` 或指数退避重试。
- **预取**：`prefetch` 的 202 只表示已接受，不保证已经完成；要拿结果仍需读取缓存。预取总是写缓存，忽略 `options.store=false`。
- **单飞**：相同 `cacheKey` 的并发转换只会执行一次，其余请求等待同一结果；`GET ...?wait=true` 只加入已经存在的转换，不会主动触发转换。
- **错误信封不统一**：`/api/v1/*` 的业务错误在 `error` 对象里；403 鉴权失败和 429 限流是 `{"code","msg","body"}`；控制台接口全部使用后者。客户端应按 HTTP 状态和路径分别解析。
- **浏览器跨域**：服务端 CORS 响应头声明的允许方法为 `GET, POST, PUT, OPTIONS`，不含 `DELETE`；浏览器跨域删除缓存需要同源部署或经服务端代理。
- **凭据形式**：服务端支持请求头、Bearer、查询参数和 Cookie；查询参数只建议在无法设置请求头的场景使用。
- **空密钥**：`API_KEY` 为空时 API 与 `/api/logs` 不再校验密钥，但控制台页面仍无法登录。
