import asyncio
import aiohttp
from aiohttp import web, WSMsgType
from config.logger import setup_logging

TAG = __name__
logger = setup_logging()

# 握手相关 / 逐跳 header，不向内部 server 透传（由 aiohttp 自行重建）
_HOP_BY_HOP = {
    "host",
    "connection",
    "upgrade",
    "content-length",
    "keep-alive",
    "proxy-connection",
    "transfer-encoding",
    "sec-websocket-key",
    "sec-websocket-version",
    "sec-websocket-extensions",
    "sec-websocket-accept",
}


def make_device_ws_proxy(internal_host: str, internal_port: int):
    """返回一个 aiohttp 处理器：把外部设备 WS 反代到同进程内部 websockets server。

    用于 VeFaaS 单端口场景——aiohttp 占函数端口，设备音频 WS 转发到内部端口。
    透传 device-id / client-id / authorization / x-real-ip 等 header 及 path+query。
    二进制(Opus 音频)/文本/ping/pong/close 全双工透传。
    """

    async def handle(request: web.Request) -> web.StreamResponse:
        client_ws = web.WebSocketResponse(max_msg_size=0, autoping=False)
        await client_ws.prepare(request)

        fwd_headers = {
            k: v for k, v in request.headers.items() if k.lower() not in _HOP_BY_HOP
        }
        peer = request.remote
        if peer and "x-real-ip" not in {k.lower() for k in fwd_headers}:
            fwd_headers["x-real-ip"] = peer

        target = f"ws://{internal_host}:{internal_port}{request.rel_url}"
        session = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=None))
        try:
            async with session.ws_connect(
                target,
                headers=fwd_headers,
                max_msg_size=0,
                autoping=False,
                heartbeat=None,
                receive_timeout=None,
            ) as upstream:

                async def pump(src, dst):
                    async for msg in src:
                        t = msg.type
                        if t == WSMsgType.TEXT:
                            await dst.send_str(msg.data)
                        elif t == WSMsgType.BINARY:
                            await dst.send_bytes(msg.data)
                        elif t == WSMsgType.PING:
                            await dst.ping(msg.data)
                        elif t == WSMsgType.PONG:
                            await dst.pong(msg.data)
                        else:  # CLOSE / CLOSING / CLOSED / ERROR
                            break

                up_task = asyncio.create_task(pump(upstream, client_ws))
                down_task = asyncio.create_task(pump(client_ws, upstream))
                _, pending = await asyncio.wait(
                    {up_task, down_task}, return_when=asyncio.FIRST_COMPLETED
                )
                for p in pending:
                    p.cancel()
        except Exception as e:
            logger.bind(tag=TAG).warning(f"设备 WS 反代异常: {e}")
        finally:
            await session.close()
            if not client_ws.closed:
                await client_ws.close()
        return client_ws

    return handle
