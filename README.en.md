# lain-romaji-api

[![Docker Hub](https://img.shields.io/docker/v/meidlinger1024/lain-romaji-api?logo=docker&label=docker%20hub&color=2496ED)](https://hub.docker.com/repository/docker/meidlinger1024/lain-romaji-api/general)
[![License](https://img.shields.io/badge/license-GPL--3.0-green)](LICENSE)

[简体中文](README.md)

Japanese lyric to romaji conversion on kuroshiro and kuromoji, with per-line conversion, batch, prefetch and cache endpoints for the Lain lyric client.

## Features

- Converts Japanese lyric lines to romaji; non-Japanese lines, credit lines and placeholder lines come back as `null`.
- Single, batch and background prefetch share one conversion pool; `WORKERS` isolates serve it.
- SQLite cache with an LRU cap on songs and bytes; concurrent requests for one cache key convert once.
- `/` converter, `/logs` request log and `/docs` API reference, kept by a cookie after login.
- API key checks, per-IP rate limiting and request logging; logs never contain lyrics or the key.

## Quick start

### Docker

```sh
docker run -d --name lain-romaji-api \
  -p 8386:8386 \
  -e API_KEY=change-me \
  -v "$PWD/lain-romaji-data:/app/data" \
  --restart unless-stopped \
  meidlinger1024/lain-romaji-api:latest
```

### Docker Compose

```yaml
services:
  lain-romaji-api:
    image: meidlinger1024/lain-romaji-api:latest
    container_name: lain-romaji-api
    ports:
      - "8386:8386"
    environment:
      PORT: 8386
      API_KEY: change-me
      WORKERS: 2
      RATE_LIMIT_PER_MINUTE: 120
    volumes:
      - ./lain-romaji-data:/app/data
    restart: unless-stopped
```

### From source

```sh
dart pub get
dart run bin/lain_romaji_api.dart
```

Open <http://localhost:8386> and log in with `API_KEY`. The first run creates `./data/romaji.sqlite3` and `./data/requests.sqlite3`; `/health` answers `503` until the dictionary is loaded.

## Pages

| Path | Contents |
| --- | --- |
| `/` | Converter: paste lyrics, convert and copy line by line |
| `/logs` | Request log |
| `/docs` | API reference |
| `/health` | Service and engine state |

Every page except `/health` and static assets checks the login cookie on the server. Without one the server returns the login page; only then is the page itself sent.

## API

| Method | Path | Contents |
| --- | --- | --- |
| GET | `/api/v1/health` | Engine, cache and queue state, no key required |
| POST | `/api/v1/romaji/convert` | Convert one song |
| POST | `/api/v1/romaji/batch` | Convert up to 8 songs |
| POST | `/api/v1/romaji/prefetch` | Prefetch, answers `202` immediately |
| GET | `/api/v1/romaji/{cacheKey}` | Read the cache |
| DELETE | `/api/v1/romaji/{cacheKey}` | Delete the cache row |
| GET | `/api/v1/romaji/stats` | Counters, timings and queue |
| GET | `/health` | Service status |

A `convert` body carries `cacheKey`, `songId`, `songInfo`, `preferJapanese`, `lines[{text,tokens?}]` and `options{includeWords,store,algorithmVersion}`; the response carries `cacheKey`, `engine`, `lines`, `cache{hit,stored}`, `elapsedMs` and `failures`, with `null` for lines that do not convert. A `batch` body is `{"items":[...]}` with the same fields per item and the response is `{"items":[...]}`; more than 8 items returns `413 too_many_items`.

The cache key is `md5(version, songId, contentSignature, infoSignature, preferJapanese)`. Without `cacheKey` the server derives and returns it; with one it recomputes the content signature and returns `400 key_mismatch` on a mismatch, while an `options.algorithmVersion` that differs from the running engine returns `409 engine_version_mismatch`.

`GET /api/v1/romaji/{cacheKey}` answers `200` on a hit (`cache.hit: true`) and `404 not_found` otherwise; `?wait=true` only joins a conversion already in flight and answers `404` when there is none. A request may carry at most 500 lines of 2000 characters and 512 KiB of text, conversion stops at 15 seconds, the queue holds 64 items and excess work returns `429 queue_full`.

```sh
curl -H 'X-API-Key: admin@romaji' -H 'content-type: application/json' \
  -d '{"songId":"demo","lines":[{"text":"君の名前を呼ぶよ"}]}' \
  http://127.0.0.1:8386/api/v1/romaji/convert

curl -H 'X-API-Key: admin@romaji' http://127.0.0.1:8386/api/v1/romaji/stats
```

## Authentication

The key is read from the `API_KEY` environment variable, then `[api] api_key` in `config.conf`, then the default `admin@romaji`.

- API clients: `X-API-Key`, `Authorization: Bearer`, `?api_key=` or the login cookie. A missing or wrong key returns `403 {"code":403,"msg":"invalid api key","body":null}`.
- Browser pages: `POST /api/auth/login` checks the key and sets `lain_romaji_session` for 12 hours. With remember enabled it also sets `lain_romaji_remember` for 30 days and renews the session automatically.
- Logout: `POST /api/auth/logout` clears both cookies; `GET /api/auth/session` reports the current session.

An empty `API_KEY` disables the key check and opens every route.

## Configuration

Environment variables override the config file, which overrides defaults. The config file is `./config.conf` unless `CONFIG_FILE` points elsewhere.

| Variable | Default | Description |
| --- | --- | --- |
| `PORT` | `8386` | Listen port |
| `API_KEY` | `admin@romaji` | Key shared by the API and the pages |
| `DATA_DIR` | `./data` | Cache and log directory |
| `CONFIG_FILE` | `config.conf` | INI config path |
| `WORKERS` | `2` | Conversion isolates, minimum 1; each loads its own kuromoji dictionary, about 120 MB resident |
| `RATE_LIMIT_PER_MINUTE` | `120` | Requests per IP per minute |
| `VERIFY_CACHE_KEY` | `true` | Verify the client-supplied cache key |
| `REQUEST_LOG_ENABLED` | `true` | Record request log rows |
| `REQUEST_LOG_PATH` | `DATA_DIR/requests.sqlite3` | Request log database |
| `REQUEST_LOG_RETENTION_DAYS` | `30` | Log retention in days |
| `CACHE_MAX_SONGS` | `50000` | Cached song cap |
| `CACHE_MAX_BYTES` | `4294967296` | Cached byte cap |

## Build and release

Pushing a `v*` tag builds `linux/amd64` and `linux/arm64` images and pushes them to `meidlinger1024/lain-romaji-api`; the repository needs the `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` secrets. Images are tagged with the full version and `latest`.

```sh
git tag v1.0.0
git push origin v1.0.0
```

## Development

```sh
dart pub get
dart analyze --fatal-infos
dart test
dart compile exe bin/lain_romaji_api.dart -o build/lain_romaji_api-amd64
```

The golden corpus lives in `test/golden/golden.json`; re-record it with `dart run tool/record_golden.dart` and verify with `--check`. Tests do not use the network.

## License

GPL-3.0; see [LICENSE](LICENSE).
