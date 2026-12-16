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
      DATA_DIR: /app/data
      WORKERS: 1
      RATE_LIMIT_PER_MINUTE: 120
    volumes:
      - ./lain-romaji-data:/app/data
    restart: unless-stopped
    mem_limit: 768m
```

一个 worker 常驻约 270 MB。容器上限低于约 400 MB 时服务不会加载词典，而是让 `/api/v1/health` 返回 `503` 并在日志里说明，避免反复加载把整台机器拖进交换区。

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

完整字段、参数、示例与错误码见 [docs/API.md](docs/API.md)。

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

## 鉴权

密钥读取顺序：环境变量 `API_KEY` > `config.conf` 的 `[api] api_key` > 默认值 `admin@romaji`。

- API 调用：`X-API-Key`、`Authorization: Bearer`、`?api_key=` 或登录 Cookie 任一种。缺少或错误返回 `403 {"code":403,"msg":"invalid api key","body":null}`。
- 浏览器页面：`POST /api/auth/login` 校验密钥，签发 `lain_romaji_session`，有效期 12 小时；勾选保持登录时另发 `lain_romaji_remember`，有效期 30 天，并自动续期会话。
- 退出登录：`POST /api/auth/logout`，清除两个 Cookie；`GET /api/auth/session` 返回当前会话状态。

`API_KEY` 为空时，API 与 `/api/logs` 不校验密钥；控制台页面仍要求登录，且此时无法登录。

## 配置

其余配置同样遵循环境变量 > 配置文件 > 默认值，配置文件由 `CONFIG_FILE` 指定，默认 `./config.conf`。

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `PORT` | `8386` | 监听端口 |
| `API_KEY` | `admin@romaji` | 接口与页面共用的密钥 |
| `DATA_DIR` | `./data`（镜像内为 `/app/data`） | 缓存与日志目录 |
| `CONFIG_FILE` | `config.conf` | INI 配置文件路径 |
| `WORKERS` | `1` | 转换隔离区数量，最小 1；每个隔离区独立加载 kuromoji 词典，常驻约 270 MB |
| `REQUEST_TIMEOUT_MS` | `20000` | 单次转换的时间预算，从任务交给 worker 起算 |
| `MAX_QUEUE` | `32` | 等待 worker 的转换队列长度，满了返回 429 |
| `MIN_FREE_MEMORY_MB` | `96` | 加载 worker 后要求保留的空闲内存；低于此值引擎保持空闲，`0` 关闭该检查 |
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
git tag v1.0.4
git push origin v1.0.4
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
