#!/usr/bin/env python3
"""Gerbang HTTP-upgrade -> OpenVPN TCP (pengganti ws:10012 khusus jalur /ovpn).

Alur: klien kirim request HTTP (Upgrade: websocket) -> dibalas 101 -> sisanya dipipa MENTAH ke OpenVPN.
Byte yang menempel setelah header (kalau ada) ikut diteruskan.
Pakai: ovpn-ws.py [listen_port=10013] [target=127.0.0.1:1194]
"""
import asyncio, sys

LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 10013
TARGET = sys.argv[2] if len(sys.argv) > 2 else "127.0.0.1:1194"
T_HOST, T_PORT = TARGET.rsplit(":", 1)
T_PORT = int(T_PORT)
RESP = (b"HTTP/1.1 101 Switching Protocols\r\n"
        b"Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n")


async def pipe(r, w):
    try:
        while True:
            d = await r.read(65536)
            if not d:
                break
            w.write(d)
            await w.drain()
    except Exception:
        pass
    finally:
        try:
            w.close()
        except Exception:
            pass


async def handle(cr, cw):
    try:
        head = await asyncio.wait_for(cr.readuntil(b"\r\n\r\n"), 15)
    except Exception:
        cw.close()
        return
    extra = b""  # readuntil tidak membuang byte berlebih; tetap ada di buffer cr
    try:
        sr, sw = await asyncio.wait_for(asyncio.open_connection(T_HOST, T_PORT), 10)
    except Exception:
        cw.write(b"HTTP/1.1 502 Bad Gateway\r\n\r\n")
        cw.close()
        return
    cw.write(RESP)
    await cw.drain()
    await asyncio.gather(pipe(cr, sw), pipe(sr, cw))


async def main():
    srv = await asyncio.start_server(handle, LISTEN_HOST, LISTEN_PORT, limit=1 << 16, backlog=1024)
    async with srv:
        await srv.serve_forever()

asyncio.run(main())
