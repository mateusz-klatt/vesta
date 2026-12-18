"""TLS terminator for local UAT: https://127.0.0.1:<TLS_PORT> -> http://127.0.0.1:<UPSTREAM_PORT>.

Loopback only. Two modes:
- default: a byte-level TCP pipe, so SSE/streaming passes through unchanged;
- UAT_TLS_FORWARDED=1: an HTTP reverse proxy that strips any client X-Forwarded-* headers and sets
  X-Forwarded-Proto: https. Hestia trusts it only when HESTIA_BUDGET_TRUSTED_PROXY_CIDRS=127.0.0.1/32,
  which QR sign-in needs (with HESTIA_PUBLIC_ORIGIN=https://127.0.0.1:<TLS_PORT>). Responses stream.
"""
import asyncio
import os
import ssl
import sys


async def pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except (ConnectionError, asyncio.CancelledError):
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


def tls_context(cert, key):
    ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(cert, key)
    return ctx


async def byte_pipe(ctx, tls_port, upstream_port):
    async def handle(cr, cw):
        try:
            ur, uw = await asyncio.open_connection("127.0.0.1", upstream_port)
        except OSError:
            cw.close()
            return
        await asyncio.gather(pipe(cr, uw), pipe(ur, cw))

    server = await asyncio.start_server(handle, "127.0.0.1", tls_port, ssl=ctx)
    async with server:
        await server.serve_forever()


HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailer",
              "transfer-encoding", "upgrade", "content-length"}


async def forwarding_proxy(ctx, tls_port, upstream_port):
    from aiohttp import ClientSession, ClientTimeout, TCPConnector, web

    upstream = f"http://127.0.0.1:{upstream_port}"
    client = ClientSession(connector=TCPConnector(limit=64), timeout=ClientTimeout(total=None),
                           auto_decompress=False, trust_env=False)

    async def handle(request):
        headers = {k: v for k, v in request.headers.items()
                   if k.lower() not in HOP_BY_HOP and not k.lower().startswith("x-forwarded-")}
        headers["X-Forwarded-Proto"] = "https"
        body = await request.read()
        async with client.request(request.method, upstream + str(request.rel_url),
                                  headers=headers, data=body or None, allow_redirects=False) as up:
            response = web.StreamResponse(status=up.status, reason=up.reason)
            for k, v in up.headers.items():
                if k.lower() not in HOP_BY_HOP:
                    response.headers.add(k, v)
            await response.prepare(request)
            async for chunk in up.content.iter_any():
                await response.write(chunk)
            await response.write_eof()
            return response

    app = web.Application(client_max_size=64 * 1024 * 1024)
    app.router.add_route("*", "/{tail:.*}", handle)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    await web.TCPSite(runner, "127.0.0.1", tls_port, ssl_context=ctx).start()
    try:
        await asyncio.Event().wait()
    finally:
        await client.close()
        await runner.cleanup()


async def main(cert, key, tls_port, upstream_port):
    ctx = tls_context(cert, key)
    if os.environ.get("UAT_TLS_FORWARDED") == "1":
        await forwarding_proxy(ctx, tls_port, upstream_port)
    else:
        await byte_pipe(ctx, tls_port, upstream_port)


if __name__ == "__main__":
    asyncio.run(main(sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])))
