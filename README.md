# lain-romaji-api

[![Docker Hub](https://img.shields.io/docker/v/meidlinger1024/lain-romaji-api?logo=docker&label=docker%20hub&color=2496ED)](https://hub.docker.com/repository/docker/meidlinger1024/lain-romaji-api/general)
[![License](https://img.shields.io/badge/license-GPL--3.0-green)](LICENSE)

[English](README.en.md)

基于 kuroshiro 与 kuromoji 的日文歌词罗马音转换服务，为 Lain 歌词客户端提供逐行转换、批量、预取与缓存接口。

## 功能

- 逐行把日文歌词转换为罗马音，非日文行、制作信息行与占位行返回 `null`。
- 单条转换、批量转换与后台预取共用一个转换池，按 `WORKERS` 启动隔离区。
- SQLite 缓存按歌曲数与字节数做 LRU，同一缓存键的并发请求只转换一次。
- `/` 转换台、`/logs` 请求日志、`/docs` 接口文档，登录后由 Cookie 保持。
- API 密钥校验、每 IP 限流与请求日志；日志不记录歌词与密钥。

## 快速开始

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

### 源码

```sh
dart pub get
dart run bin/lain_romaji_api.dart
```

打开 <http://localhost:8386>，用 `API_KEY` 登录。首次启动创建 `./data/romaji.sqlite3` 与 `./data/requests.sqlite3`；词典加载完成前 `/health` 返回 `503`。

## 页面

| 路径 | 说明 |
| --- | --- |
| `/` | 转换台：粘贴歌词，逐行转换与复制 |
| `/logs` | 请求日志 |
| `/docs` | 接口文档 |
| `/health` | 服务与引擎状态 |

除 `/health` 与静态资源外，所有页面都在服务端校验登录 Cookie；未登录时直接返回登录页，通过后才发送页面本身。

## API

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/api/v1/health` | 引擎、缓存与队列状态，无需密钥 |
| POST | `/api/v1/romaji/convert` | 转换一首 |
| POST | `/api/v1/romaji/batch` | 批量转换，最多 8 首 |
| POST | `/api/v1/romaji/prefetch` | 预取，立即返回 `202` |
| GET | `/api/v1/romaji/{cacheKey}` | 读取缓存 |
| DELETE | `/api/v1/romaji/{cacheKey}` | 删除缓存 |
| GET | `/api/v1/romaji/stats` | 计数、耗时与队列 |
| GET | `/health` | 服务状态 |

`convert` 请求体字段为 `cacheKey`、`songId`、`songInfo`、`preferJapanese`、`lines[{text,tokens?}]` 与 `options{includeWords,store,algorithmVersion}`，响应返回 `cacheKey`、`engine`、`lines`、`cache{hit,stored}`、`elapsedMs` 与 `failures`，无法转换的行是 `null`。`batch` 请求体是 `{"items":[...]}`，每项字段与 `convert` 相同，响应为 `{"items":[...]}`；超过 8 项返回 `413 too_many_items`。

缓存键是 `md5(version, songId, contentSignature, infoSignature, preferJapanese)`。省略 `cacheKey` 时由服务计算并返回；提供时服务重新计算内容签名，不一致返回 `400 key_mismatch`；`options.algorithmVersion` 与当前引擎不一致返回 `409 engine_version_mismatch`。

`GET /api/v1/romaji/{cacheKey}` 命中返回 `200`（`cache.hit: true`），未命中返回 `404 not_found`；`?wait=true` 只加入已经进行中的转换，否则仍为 `404`。单次请求最多 500 行、每行 2000 字符、文本合计 512 KiB，转换上限 15 秒，队列上限 64，超出返回 `429 queue_full`。

```sh
curl -H 'X-API-Key: admin@romaji' -H 'content-type: application/json' \
  -d '{"songId":"demo","lines":[{"text":"君の名前を呼ぶよ"}]}' \
  http://127.0.0.1:8386/api/v1/romaji/convert

curl -H 'X-API-Key: admin@romaji' http://127.0.0.1:8386/api/v1/romaji/stats
```

## 鉴权

密钥读取顺序：环境变量 `API_KEY` > `config.conf` 的 `[api] api_key` > 默认值 `admin@romaji`。

- API 调用：`X-API-Key`、`Authorization: Bearer`、`?api_key=` 或登录 Cookie 任一种。缺少或错误返回 `403 {"code":403,"msg":"invalid api key","body":null}`。
- 浏览器页面：`POST /api/auth/login` 校验密钥，签发 `lain_romaji_session`，有效期 12 小时；勾选保持登录时另发 `lain_romaji_remember`，有效期 30 天，并自动续期会话。
- 退出登录：`POST /api/auth/logout`，清除两个 Cookie；`GET /api/auth/session` 返回当前会话状态。

`API_KEY` 为空时不校验密钥，所有路由对外开放。

## 配置

其余配置同样遵循环境变量 > 配置文件 > 默认值，配置文件由 `CONFIG_FILE` 指定，默认 `./config.conf`。

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `PORT` | `8386` | 监听端口 |
| `API_KEY` | `admin@romaji` | 接口与页面共用的密钥 |
| `DATA_DIR` | `./data` | 缓存与日志目录 |
| `CONFIG_FILE` | `config.conf` | INI 配置文件路径 |
| `WORKERS` | `2` | 转换隔离区数量，最小 1；每个隔离区独立加载 kuromoji 词典，常驻约 120 MB |
| `RATE_LIMIT_PER_MINUTE` | `120` | 每 IP 每分钟请求上限 |
| `VERIFY_CACHE_KEY` | `true` | 校验客户端提供的缓存键 |
| `REQUEST_LOG_ENABLED` | `true` | 是否记录请求日志 |
| `REQUEST_LOG_PATH` | `DATA_DIR/requests.sqlite3` | 请求日志数据库 |
| `REQUEST_LOG_RETENTION_DAYS` | `30` | 日志保留天数 |
| `CACHE_MAX_SONGS` | `50000` | 缓存歌曲数上限 |
| `CACHE_MAX_BYTES` | `4294967296` | 缓存字节上限 |

## 构建与发布

推送 `v*` 标签构建 `linux/amd64` 与 `linux/arm64` 镜像并推送到 `meidlinger1024/lain-romaji-api`，需要仓库 Secrets 中的 `DOCKERHUB_USERNAME` 与 `DOCKERHUB_TOKEN`。镜像标签为完整版本号与 `latest`。

```sh
git tag v1.0.0
git push origin v1.0.0
```

## 开发

```sh
dart pub get
dart analyze --fatal-infos
dart test
dart compile exe bin/lain_romaji_api.dart -o build/lain_romaji_api-amd64
```

基准语料在 `test/golden/golden.json`，用 `dart run tool/record_golden.dart` 重新录制，`--check` 校验。测试不访问网络。

## 许可

GPL-3.0，见 [LICENSE](LICENSE)。
