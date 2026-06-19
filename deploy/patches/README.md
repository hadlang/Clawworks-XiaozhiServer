# ClawWorks fork 安全加固补丁（基于 GalaxyXieyu/xiaozhi-esp32-server）

在 **fork 仓库根目录**应用（补丁路径含 `a/main/xiaozhi-server/...`，从根 `git apply`）。
`deploy-xiaozhi-vefaas.sh` 的 `[0.5]` 步骤会幂等自动应用全部四个；手动：

```sh
# 在仓库根（含 main/xiaozhi-server 的那层）
for p in 0001-p0-openclaw-admin-auth 0002-p1-configurable-cors-origin \
         0003-stateless-bridge-token 0004-vefaas-single-port-proxy; do
  git apply "<path>/patches/$p.patch"
done
python3 -m py_compile \
  main/xiaozhi-server/core/api/openclaw_admin_handler.py \
  main/xiaozhi-server/core/api/base_handler.py \
  main/xiaozhi-server/core/openclaw/bridge_store.py \
  main/xiaozhi-server/core/openclaw/bridge_hub.py \
  main/xiaozhi-server/core/http_server.py \
  main/xiaozhi-server/core/api/ws_proxy_handler.py
```

## 0001 — P0：OpenClaw admin 鉴权 fail-closed + 常量时间比较
`core/api/openclaw_admin_handler.py::_is_authorized`
- 修复"admin_key 为空时空 Bearer 绕过"（→ fail-closed 拒绝）。
- `==` → `hmac.compare_digest`（防计时侧信道）。
- `_require_auth` 调用它 → 覆盖 issue/revoke token 等全部 admin 端点。
- **部署必须**：`data/.config.yaml` 设 `openclaw_hub.admin_key`（非空），否则所有 admin 请求被拒。

## 0002 — P1：CORS 来源可配置
`core/api/base_handler.py::_add_cors_headers`
- `Access-Control-Allow-Origin` 由写死 `*` 改为读 `server.cors_allow_origin`（默认仍 `*`，向后兼容）。
- 生产应在 `data/.config.yaml` 设 `server.cors_allow_origin: https://智控台域名`（`*`+credentials:true 浏览器本就无效）。
- 全局共享方法，故默认不变以免影响智控台调试 UI；仅生产收紧。

## 0003 — 无状态 HMAC bridge token（VeFaaS 临时盘必需）
`core/openclaw/bridge_store.py` + `core/openclaw/bridge_hub.py`
- **问题**：原 token 存容器内 `data/openclaw/bridges.json`；VeFaaS 容器临时盘，实例重启/缩容即清空 → 已签 token 失效 → 客户端连不上桥。
- **改法**：token 改为自包含签名 —— `_make_stateless_token`（claims base64 + `HMAC-SHA256(admin_key)`，形如 `body.sig`）；`_verify_stateless`（重算 HMAC + `compare_digest` 验签 + 还原 claims，`admin_key` 空则 fail-closed）；`verify_token` 先试无状态、再回退旧 store；`issue_bridge` 去掉"已存在"硬报错（幂等重签）。
- `bridge_hub._select_connection` / `list_bridges` 改为**从活跃连接自带的 `bridge_record` 取候选**，不依赖磁盘 store（store 空也能路由）。
- **效果（实测）**：强制重启云实例后，不重签 token、不碰客户端，桥 ~24s 自动重连、relay 仍达数字员工。
- **代价**：无状态 token 不能单独撤销 → 作废靠轮换 `admin_key`（单用户可接受）。**admin_key 必须非空且足够随机**（它现在兼任签名密钥）。

## 0004 — VeFaaS 单端口反代（aiohttp 占函数端口 + 反代设备 WS）
`core/http_server.py` + 新增 `core/api/ws_proxy_handler.py`
- **问题**：VeFaaS 函数只暴露 1 个端口，但设备 WS `/xiaozhi/v1/` 在 websockets 库(8000)、OTA/vision/openclaw 桥 WS/admin 在 aiohttp(8003) —— 两个 server 到不了同一对外端口。
- **改法**：让 **aiohttp 监听函数端口（`server.http_port`，部署设 8000）**，原生服务 OTA/桥/admin；新增 `/xiaozhi/v1/` 反代路由，把设备 WS 全双工转发到内部 websockets server（`server.port`，部署设 8001）。加 `/` 健康路由。由 `server.ws_proxy: true` 开关。
- 配套配置：`server.port: 8001` / `server.http_port: 8000` / `server.ws_proxy: true`。

## 部署侧参数（非代码补丁，在 deploy-xiaozhi-vefaas.sh / 函数配置）
- **必须** `exclusive_mode=False` + `max_concurrency=50`：独占模式锁并发=1 → 平台为每条连接拉新实例 → 桥与设备分裂到不同实例(内存不共享)、relay 失败。非独占单实例(被桥的持久 WS 保活)承载全部连接。
- `openclaw_hub.relay_chat: true`（每句转发数字员工）；`request_timeout ≤ 1800`。

## 待设计的 P1/P2（未盲改，需 fork 后专门做）
- **token 不进 URL**：`bridge_hub._extract_token` 已"Header 优先、URL 兜底"；进一步=客户端 `@galaxyxieyu/xiaozhi` 不再拼 `?token=` + 服务端不记录带 token 的完整 URL。属客户端+日志层改动。
- **bridge token TTL/轮换**：需改 `bridge_store` 的签发(加 expiresAt)+`verify_token`(校验过期)。功能项，单独设计。
- **复核 16 处宽 `except Exception`** / `bridges.json` 备份 / 对照 hackers365 补 warmup·离线消息特性（P2）。
