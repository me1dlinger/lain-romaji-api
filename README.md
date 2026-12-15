# Lain Romaji

Japanese-to-romaji conversion service for the Lain lyric client. It answers the
protocol in [`docs/lain-romaji-api.md`](docs/lain-romaji-api.md): the client sends
lyrics plus its cache key, the server returns one romaji line per convertible
line and stores the result under that key.

## Why Dart and why these packages

The client is Dart and already romanizes with `kuroshiro` 1.0.5 on top of
`kuromoji` 1.0.5. Re-implementing that pipeline in another language would mean
re-implementing the tokenizer dictionary, the reading rules and the romaji
spelling, and any small divergence would produce cached output that differs
from what the client would have produced offline.

So the server uses the **same two pub packages at the same versions** and calls
them with the same options (`to: romaji`, `mode: spaced`). That is the only way
to make client and server byte-compatible without a shared golden corpus for
every possible lyric. `kuromoji` embeds the IPADIC dictionary in `lib/src`
(about 23 MB, compiled into the binary), so the AOT image needs no extra asset
copying at runtime.

## Conversion rules

Implemented in [`lib/service/romaji_rules.dart`](lib/service/romaji_rules.dart)
and [`lib/service/romaji_engine.dart`](lib/service/romaji_engine.dart).

- A song is "Japanese" when `preferJapanese` is set or any lyric-content line
  contains kana (`\u3040-\u30ff`, `\u31f0-\u31ff`).
- A line converts when it is lyric content (not a credit line, not a placeholder
  such as `纯音乐` / `instrumental` / `//`, not blank) **and** it contains kana,
  or it contains CJK ideographs in a Japanese song.
- Before analysis the text is cleaned: control and invisible characters,
  NBSP, ideographic space and BOM become spaces, whitespace is collapsed, and
  inline readings such as `君（きみ）` become `君`.
- Each line is converted as a whole. If the result is empty or still contains
  Japanese script, the line is retried part by part; if any part still fails the
  line is returned as `null` and counted in `failures`. Half-converted lines are
  never published.
- With `includeWords`, each cached response stores word allocation next to the
  line: tokens the client sent are converted individually when possible, and
  the remaining romaji is distributed across the other tokens by spoken weight
  (largest remainder, contiguous, `null` where nothing can be assigned).

## Stack

- Dart 3.9, `shelf` + `shelf_router`
- `kuroshiro` 1.0.5 and `kuromoji` 1.0.5, loaded once per worker isolate
- `sqlite3` cache with WAL, LRU by songs and bytes
- Isolate pool sized by `WORKERS` (default 2), one Kuroshiro instance each

## Quick start

```sh
export PATH=/path/to/dart-sdk/bin:$PATH
dart pub get
dart run bin/lain_romaji_api.dart
# Lain Romaji 1.0.0 listening on :8386
```

The first run creates `./data/romaji.sqlite3` and `./data/requests.sqlite3`.
`GET /health` reports engine readiness; until at least one worker has loaded the
dictionary it answers `503`.

```sh
curl -s localhost:8386/health
curl -s -X POST localhost:8386/api/v1/romaji/convert \
  -H 'x-api-key: admin@romaji' -H 'content-type: application/json' \
  -d '{"songId":"demo","lines":[{"text":"君の名前を呼ぶよ"}],"options":{"includeWords":false}}'
```

## Configuration

Precedence is **environment > `config.conf` > built-in defaults**. The config
file path is `CONFIG_FILE` (default `./config.conf`); a missing file is fine.

| Env | config.conf | Default | Meaning |
| --- | --- | --- | --- |
| `PORT` | `[server] port` | `8386` | HTTP port |
| `DATA_DIR` | `[server] data_dir` | `./data` | cache/log directory |
| `API_KEY` | `[api] api_key` | `admin@romaji` | shared secret |
| `RATE_LIMIT_PER_MINUTE` | `[api] rate_limit` | `120` | API requests per minute per client |
| `VERIFY_CACHE_KEY` | `[api] verify_cache_key` | `true` | recompute the client key and reject mismatches |
| `WORKERS` | `[engine] workers` | `2` | conversion isolates (minimum 1) |
| `REQUEST_LOG_ENABLED` | `[log] enabled` | `true` | write request rows |
| `REQUEST_LOG_PATH` | `[log] path` | `DATA_DIR/requests.sqlite3` | request log database |
| `REQUEST_LOG_RETENTION_DAYS` | `[log] retention_days` | `30` | log retention |
| `CACHE_MAX_SONGS` | `[cache] max_songs` | `50000` | LRU song cap |
| `CACHE_MAX_BYTES` | `[cache] max_bytes` | `4294967296` | LRU byte cap |

An empty `API_KEY` disables authentication; the server then logs a warning and
serves every route. Never do that on a reachable host.

## Authentication

Every `/api/v1/*` route except `/health` requires the key, accepted as
`X-API-Key`, `Authorization: Bearer`, `?api_key=`, or the session cookie issued
by `POST /api/auth/login`. A rejected API request is a `403` with the standard
envelope:

```json
{"code":403,"msg":"invalid api key","body":null}
```

The console pages (`/`, `/logs`, `/docs`) are server-rendered only for a valid
session; anonymous visitors receive the kit login page. `/health`, `/favicon.svg`
and `/assets/*` are public. `POST /api/auth/logout` clears the cookies and
`GET /api/auth/session` reports the current session.

## API

All responses are UTF-8 JSON. `/api/v1` errors use the spec body
`{"error":{"code","message","retryable","requestId"}}`; the auth, log and page
routes use the kit envelope `{"code","msg","body"}`.

### `GET /health` (public)

```json
{
  "ok": true,
  "version": "1.0.0",
  "engine": {
    "name": "kuroshiro+kuromoji",
    "version": "kuroshiro@1.0.5/kuromoji@1.0.5 (Dart)",
    "dictionary": "ipadic",
    "dictionaryHash": "sha256:723801d3ef69c41fb171849dafff8352185e777da2469bac7bc22c181886dd54",
    "algorithmVersion": 1
  },
  "cache": {"entries": 0, "bytes": 0, "hitRateLastHour": 0.0},
  "queue": {"pending": 0, "workers": 2}
}
```

`dictionaryHash` is a SHA-256 over the decompressed kuromoji dictionary files,
computed once at startup. `algorithmVersion` changes only when conversion output
can change.

### `POST /api/v1/romaji/convert`

```json
{
  "cacheKey": "client-computed-key",
  "songId": "song-1",
  "songInfo": "artist - title",
  "preferJapanese": false,
  "lines": [
    {"text": "作詞 : 椎名林檎"},
    {"text": "君の名前を呼ぶよ", "tokens": ["君", "の", "名前", "を", "呼ぶよ"]},
    {"text": "Hello world"}
  ],
  "options": {"includeWords": true, "store": true, "algorithmVersion": 1}
}
```

`cacheKey` is optional; when omitted the server derives it and returns it (the
console uses this). When present, the server recomputes the content signature
and answers `400 key_mismatch` if the key does not belong to these lyrics
(disable with `VERIFY_CACHE_KEY=false`).

Response:

```json
{
  "cacheKey": "bff157e870a1009403dac95421f78bc9",
  "engine": {
    "name": "kuroshiro+kuromoji",
    "algorithmVersion": 1,
    "dictionaryHash": "sha256:723801..."
  },
  "lines": [
    null,
    {"text": "kimi no namae o yobu yo", "words": ["kimi", "no", "namae", "o", "yobu yo"]},
    null
  ],
  "cache": {"hit": false, "stored": true},
  "elapsedMs": 1,
  "failures": 0
}
```

A line that does not convert is `null`; a conversion failure also increments
`failures`. A failed line does not fail the request. `store: false` neither
reads nor writes the cache. `Cache-Control: private, max-age=0` is set on
`GET /api/v1/romaji/{cacheKey}`.

### `POST /api/v1/romaji/batch`

Items have the convert fields plus `tokens` at the top level of each item. At
most **8** songs are converted synchronously; a ninth item is `413
too_many_items`. Response: `{"items":[...]}` with each item in convert shape.

### `POST /api/v1/romaji/prefetch`

Same item shape. Returns `202` immediately:

```json
{"accepted": 2, "cached": 1, "skipped": 0}
```

`cached` counts keys already present, `skipped` counts malformed items, and
accepted work runs at prefetch priority behind interactive requests.

### `GET /api/v1/romaji/{cacheKey}`

`200` with the cached response (`cache.hit: true`) or `404 not_found`. Add
`?wait=true` to request a synchronous conversion; the server can only join a
conversion already in flight, because a GET carries no lyrics, and otherwise
answers `404`.

### `GET /api/v1/romaji/stats`

```json
{
  "requests": {"convert": 12, "cacheHits": 30, "prefetch": 1},
  "engine": {"avgConvertMs": 1, "p95ConvertMs": 3, "timeouts": 0},
  "songs": {"cached": 8, "bytes": 1234},
  "workers": {"count": 2, "busy": 0, "queue": 0}
}
```

### `DELETE /api/v1/romaji/{cacheKey}`

Removes the row and always answers `{"deleted":true}` (idempotent).

### Limits and errors

- at most 500 lines, 2000 characters per line, 512 KiB of text per request
- 15 s conversion ceiling per request; a timed-out worker is replaced
- queue cap 64; excess work is rejected, not dropped silently

| code | status | retryable |
| --- | --- | --- |
| `invalid_request` | 400 | false |
| `key_mismatch` | 400 | false |
| `engine_version_mismatch` | 409 | false |
| `too_many_items` | 413 | false |
| `unauthorized` | 401 | false |
| `not_found` | 404 | false |
| `queue_full` | 429 | true |
| `engine_timeout` | 504 | true |
| `engine_unavailable` | 503 | true |
| `internal` | 500 | false |

## Caching

The cache key is the client's: `md5(version, songId, contentSignature,
infoSignature, preferJapanese)` with the spec's separators. The server never
re-derives a supplied key for storage. Rows carry the payload, engine version
and created/used timestamps; an engine upgrade (`algorithmVersion + 1`) makes
old rows unreadable and they are dropped lazily. SQLite runs in WAL mode with a
50 000-song / 4 GiB LRU cap and a single-flight map so concurrent requests for
the same key run one conversion.

Deleting `data/romaji.sqlite3` is a safe reset. The request log lives in a
separate database so log retention never evicts lyrics.

## Privacy

- Request log rows store method, path, filtered query, status and duration —
  never request bodies or lyrics.
- The logged query drops `api_key`, `apikey`, `token` and `key`.
- `API_KEY` is never echoed to logs or responses.
- Conversion errors report only the error type; a failing line is stored as
  `null`, never as partially romanized text.

## Docker

```sh
dart compile exe bin/lain_romaji_api.dart -o build/lain_romaji_api-amd64
docker build -t meidlinger1024/lain-romaji-api:1.0.0 .
docker compose up -d
```

The image is `debian:bookworm-slim` with `ca-certificates` and `libsqlite3-0`;
the compiled binary embeds the kuromoji dictionary. `.github/workflows/
docker-publish.yml` tests, compiles both architectures and publishes
`1.0.0` + `latest` on a tag. Do not build with a Docker daemon on the
development host; the helper above is for CI.

## Development

```sh
dart pub get
dart analyze --fatal-infos
dart test
dart compile exe bin/lain_romaji_api.dart -o build/lain_romaji_api-amd64
```

The golden corpus is `test/golden/golden.json`; regenerate it with
`dart run tool/record_golden.dart` and verify with `--check`. Tests do not use
the network. `test/service_test.dart` exercises the HTTP matrix through the
real `shelf` handler with a warm in-process engine.

## Known deviations from the spec

- `GET /{key}?wait=true` cannot convert from scratch (no lyrics in a GET); it
  joins an in-flight conversion, otherwise `404`.
- Batch size: the protocol prose says 8, the error table says 20. This server
  enforces 8.
- `engine_version_mismatch` is `409` (the §10 table) although §5.4 prose says
  `400`.
- Unauthenticated API calls return the kit envelope, as the shared auth contract
  requires, while authenticated `/api/v1` failures use the spec error object.
- Logout clears cookies but the signed token remains valid until its TTL; the
  protocol has no revocation endpoint.

## Licence

MIT, see [`LICENSE`](LICENSE).
