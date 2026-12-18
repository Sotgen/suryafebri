#!/usr/bin/env python3
"""Gerbang HTTP-upgrade -> OpenVPN TCP (pengganti ws:10012 khusus jalur /ovpn).

Alur: klien kirim request HTTP (Upgrade: websocket) -> dibalas 101 -> sisanya dipipa MENTAH ke OpenVPN.
Byte yang menempel setelah header (kalau ada) ikut diteruskan.
Pakai: ovpn-ws.py [listen_port=10013] [target=127.0.0.1:1194]
"""
import asyncio, sys, base64, hashlib, re, os

LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 10013
TARGET = sys.argv[2] if len(sys.argv) > 2 else "127.0.0.1:1194"
T_HOST, T_PORT = TARGET.rsplit(":", 1)
T_PORT = int(T_PORT)
def log(*a):
    print(*a, flush=True)  # -> journalctl -u ovpn-ws


GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
KEY_RE = re.compile(rb"(?im)^sec-websocket-key:[ \t]*([^\r\n]+)")


def build_resp(head):
    """101 standar. Kalau request membawa Sec-WebSocket-Key (mis. dari Cloudflare/nginx), balas dengan
    Sec-WebSocket-Accept yang benar supaya proxy yang memvalidasi handshake tidak menutup koneksi."""
    r = b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
    m = KEY_RE.search(head)
    # Selalu sertakan Sec-WebSocket-Accept (seperti gerbang ws asli): payload gaya injector tidak membawa
    # key, tapi Cloudflare menutup koneksi kalau 101 dari origin tidak memuatnya.
    key = m.group(1).strip() if m else base64.b64encode(os.urandom(16))
    acc = base64.b64encode(hashlib.sha1(key + GUID).digest())
    r += b"Sec-WebSocket-Accept: " + acc + b"\r\n"
    return r + b"\r\n"


async def pipe(r, w, name, stat, strip_fake=False):
    first = True
    try:
        while True:
            d = await r.read(65536)
            if not d:
                stat["eof"] = stat.get("eof") or name
                break
            if strip_fake and first:
                # Payload gaya SSH berakhir dengan respons palsu ("HTTP/ 200\r\n\r\n") yang dikirim klien tepat
                # setelah request. Gerbang SSH membuangnya; di sini juga dibuang supaya tidak sampai ke OpenVPN.
                first = False
                if d.startswith(b"HTTP/"):
                    i = d.find(b"\r\n\r\n")
                    if i >= 0:
                        d = d[i + 4:]
                        stat["buang_palsu"] = True
                        if not d:
                            continue
            stat[name] = stat.get(name, 0) + len(d)
            w.write(d)
            await w.drain()
    except Exception as e:
        stat["err"] = "%s:%s" % (name, type(e).__name__)
    finally:
        try:
            w.close()
        except Exception:
            pass


async def handle(cr, cw):
    peer = cw.get_extra_info("peername")
    try:
        head = await asyncio.wait_for(cr.readuntil(b"\r\n\r\n"), 15)
    except Exception as e:
        log("conn", peer, "gagal baca header:", type(e).__name__)
        cw.close()
        return
    line = head.split(b"\r\n", 1)[0][:100].decode("latin1")
    hdr = lambda n: (re.search(rb"(?im)^" + n + rb":[ \t]*([^\r\n]*)", head) or [None, b"-"])[1].decode("latin1")[:60]
    log("conn", peer, "|", line, "| host=", hdr(rb"host"), "| key=", "ya" if KEY_RE.search(head) else "tidak",
        "| cf-ip=", hdr(rb"cf-connecting-ip"))
    try:
        sr, sw = await asyncio.wait_for(asyncio.open_connection(T_HOST, T_PORT), 10)
    except Exception as e:
        log("  backend gagal:", type(e).__name__)
        cw.write(b"HTTP/1.1 502 Bad Gateway\r\n\r\n")
        cw.close()
        return
    cw.write(build_resp(head))
    await cw.drain()
    stat = {}
    await asyncio.gather(pipe(cr, sw, "klien->ovpn", stat, True), pipe(sr, cw, "ovpn->klien", stat))
    log("  selesai", peer, stat)


async def main():
    srv = await asyncio.start_server(handle, LISTEN_HOST, LISTEN_PORT, limit=1 << 16, backlog=1024)
    async with srv:
        await srv.serve_forever()

asyncio.run(main())
