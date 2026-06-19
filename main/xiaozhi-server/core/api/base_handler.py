from aiohttp import web
from config.logger import setup_logging


class BaseHandler:
    def __init__(self, config: dict):
        self.config = config
        self.logger = setup_logging()

    def _add_cors_headers(self, response):
        """添加CORS头信息"""
        response.headers["Access-Control-Allow-Headers"] = (
            "client-id, content-type, device-id, authorization"
        )
        response.headers["Access-Control-Allow-Credentials"] = "true"
        # P1: 可配置来源；生产应设 server.cors_allow_origin=智控台域名，勿用 *
        # （* 配 credentials:true 在浏览器本就无效；默认 * 仅为向后兼容）
        allow_origin = (self.config.get("server", {}) or {}).get(
            "cors_allow_origin", "*"
        )
        response.headers["Access-Control-Allow-Origin"] = allow_origin

    async def handle_options(self, request):
        """处理OPTIONS请求，添加CORS头信息"""
        response = web.Response(body=b"", content_type="text/plain")
        self._add_cors_headers(response)
        # 添加允许的方法
        response.headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
        return response
