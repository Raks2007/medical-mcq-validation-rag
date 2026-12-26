"""Protection for when the app is reached over the internet (a tunnel or a proxy).

A request is local only if it was addressed to this computer by name and no
tunnel forwarded it. Everything else is treated as public.
"""

import ipaddress

from fastapi import Request
from starlette.datastructures import Headers, MutableHeaders
from starlette.responses import JSONResponse, RedirectResponse

# The largest allowed question, with every character escaped, stays below this.
MAX_BODY_BYTES = 512 * 1024
_LOCAL_HOSTS = {"localhost", "127.0.0.1", "::1"}
_LOCAL_ONLY = ("/docs", "/redoc", "/openapi.json", "/db-health")
_HEADERS = {
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "same-origin",
}
_CSP = ("default-src 'self'; img-src 'self' data:; object-src 'none'; base-uri 'none'; "
        "form-action 'self'; frame-ancestors 'none'")


def _is_local(request: Request) -> bool:
    return (request.url.hostname in _LOCAL_HOSTS
            and "cf-connecting-ip" not in request.headers
            and "x-forwarded-for" not in request.headers)


def client_address(request: Request) -> str:
    """Who is asking. Behind the Cloudflare tunnel every connection comes from
    this computer, and Cloudflare itself sets the header with the real address.
    One IPv6 user owns a whole /64 network, so it counts as one address."""
    direct = request.client.host if request.client else ""
    address = direct
    if direct in _LOCAL_HOSTS:
        address = request.headers.get("cf-connecting-ip", direct)
    try:
        ip = ipaddress.ip_address(address)
    except ValueError:
        return direct
    return str(ipaddress.ip_network(f"{ip}/64", strict=False)) if ip.version == 6 else str(ip)


def _error(status: int, code: str, message: str) -> JSONResponse:
    return JSONResponse({"error": {"code": code, "message": message, "details": []}}, status)


class SecurityMiddleware:
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        request = Request(scope)
        path = scope["path"]
        docs = path.startswith(("/docs", "/redoc"))
        https = request.headers.get("x-forwarded-proto") == "https"

        async def send_protected(message):
            if message["type"] == "http.response.start":
                headers = MutableHeaders(scope=message)
                for name, value in _HEADERS.items():
                    headers[name] = value
                if not docs:  # that page, local only, loads its script from a CDN
                    headers["Content-Security-Policy"] = _CSP
                if https:
                    headers["Strict-Transport-Security"] = "max-age=86400"
                if path.startswith("/api/") or "json" in headers.get("content-type", ""):
                    headers["Cache-Control"] = "no-store"
            await send(message)

        response = None
        if not _is_local(request):
            if request.headers.get("x-forwarded-proto") == "http":
                # Passwords must not travel over plain HTTP.
                response = RedirectResponse(request.url.replace(scheme="https"), 308)
            elif path.startswith(_LOCAL_ONLY):
                response = _error(404, "RESOURCE_NOT_FOUND", "Not Found")
        if response is None:
            body = await _read_body(Headers(scope=scope), receive)
            if body is None:
                response = _error(413, "REQUEST_TOO_LARGE", "The request is too large.")
            else:
                receive = _replay(body, receive)
        await (response or self.app)(scope, receive, send_protected)


async def _read_body(headers: Headers, receive) -> bytes | None:
    """The whole body, or None if it is over the limit."""
    length = headers.get("content-length", "0")
    if not length.isdecimal() or int(length) > MAX_BODY_BYTES:
        return None
    body = b""
    while True:
        message = await receive()
        body += message.get("body", b"")
        if len(body) > MAX_BODY_BYTES:
            return None
        if not message.get("more_body", False):  # also when the client is gone
            return body


def _replay(body: bytes, receive):
    sent = False

    async def replay():
        nonlocal sent
        if sent:
            return await receive()
        sent = True
        return {"type": "http.request", "body": body, "more_body": False}
    return replay
