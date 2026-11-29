#!/bin/bash
# upgrade-xhttp.sh
# Upgrade server yang SUDAH terpasang agar Xray mendukung:
#   VLESS / VMess / Trojan : WS, gRPC, HTTPUpgrade (/up*), XHTTP (/xh*)
#   + port TLS 8443/2053/2083/2087/2096, NTLS 2052/2086/2095
#   + format akun baru (vless-report)
# User VLESS lama otomatis ikut didaftarkan ke inbound baru.
#
# Pakai:  bash upgrade-xhttp.sh
# Opsi env:
#   XRAY_VER=25.3.6   versi Xray yang dipasang
#   XRAY_SKIP_BIN=1   jangan ganti binary xray (kalau sudah versi baru)
#   REPO=...          base raw URL repo

[ "$(id -u)" -ne 0 ] && { echo "Jalankan sebagai root"; exit 1; }

REPO="${REPO:-https://raw.githubusercontent.com/Sotgen/suryafebri/main/}"
XRAY_VER="${XRAY_VER:-25.3.6}"
CFG=/etc/xray/config.json
NGX=/etc/nginx/conf.d/xray.conf
HAP=/etc/haproxy/haproxy.cfg
BK=/root/backup-xhttp-$(date +%Y%m%d-%H%M%S)

ok()  { echo -e "\e[92;1m[OK]\e[0m $*"; }
err() { echo -e "\e[91;1m[ERR]\e[0m $*"; }

[ -f "$CFG" ] || { err "$CFG tidak ditemukan"; exit 1; }
domain=$(cat /etc/xray/domain 2>/dev/null)
[ -z "$domain" ] && { err "/etc/xray/domain kosong"; exit 1; }

mkdir -p "$BK"
cp -a "$CFG" "$BK/config.json"
cp -a "$NGX" "$BK/xray.conf" 2>/dev/null
cp -a "$HAP" "$BK/haproxy.cfg" 2>/dev/null
cp -a /usr/local/bin/xray "$BK/xray.bin" 2>/dev/null
ok "Backup di $BK"

rollback() {
  err "Gagal, rollback ke backup..."
  cp -a "$BK/config.json" "$CFG"
  [ -f "$BK/xray.conf" ] && cp -a "$BK/xray.conf" "$NGX"
  [ -f "$BK/haproxy.cfg" ] && cp -a "$BK/haproxy.cfg" "$HAP"
  [ -f "$BK/xray.bin" ] && install -m 755 "$BK/xray.bin" /usr/local/bin/xray
  systemctl restart xray nginx haproxy >/dev/null 2>&1
  exit 1
}

# 1) Binary Xray -----------------------------------------------------------
if [ "$XRAY_SKIP_BIN" != "1" ]; then
  cd /tmp && rm -rf xray-pkg Xray-linux-64.zip
  wget -q "https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VER}/Xray-linux-64.zip" || { err "Download Xray v${XRAY_VER} gagal"; exit 1; }
  unzip -oq Xray-linux-64.zip -d xray-pkg || { err "unzip gagal"; exit 1; }
  install -m 755 xray-pkg/xray /usr/local/bin/xray
  install -m 644 xray-pkg/geoip.dat xray-pkg/geosite.dat /usr/local/share/xray/ 2>/dev/null
  rm -rf xray-pkg Xray-linux-64.zip
  ok "Xray -> $(/usr/local/bin/xray version | head -n1)"
fi

# 2) config.json : inbound baru + migrasi user VLESS lama --------------------
python3 - "$CFG" <<'PY' || rollback
import re, sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()

def inbound(port, proto, marker, net, path):
    if proto == 'vless':
        client = '"id": "1d1c1d94-6987-4658-a4dc-8821a30fe7e0"'; dec = '        "decryption":"none",\n'; udp = ''
    elif proto == 'vmess':
        client = '"id": "1d1c1d94-6987-4658-a4dc-8821a30fe7e0",\n            "alterId": 0'; dec = ''; udp = ''
    else:
        client = '"password": "1d1c1d94-6987-4658-a4dc-8821a30fe7e0"'; dec = '        "decryption":"none",\n'; udp = ',\n        "udp": true'
    if net == 'httpupgrade':
        ss = '"httpupgradeSettings": {\n          "path": "%s"\n        }' % path
    else:
        ss = '"xhttpSettings": {\n          "path": "%s",\n          "mode": "auto"\n        }' % path
    return ('    {\n      "listen": "127.0.0.1",\n      "port": "%s",\n      "protocol": "%s",\n      "settings": {\n%s'
            '        "clients": [\n          {\n            %s\n#%s\n          }\n        ]%s\n      },\n'
            '      "streamSettings":{\n        "network": "%s",\n        %s\n      }\n    }') % (port, proto, dec, client, marker, udp, net, ss)

NEW = [
 ('#vlessup',  inbound(10009, 'vless',  'vlessup',  'httpupgrade', '/upvless')),
 ('#vlessxh',  inbound(10010, 'vless',  'vlessxh',  'xhttp',       '/xhvless')),
 ('#vmessup',  inbound(10020, 'vmess',  'vmessup',  'httpupgrade', '/upvmess')),
 ('#vmessxh',  inbound(10021, 'vmess',  'vmessxh',  'xhttp',       '/xhvmess')),
 ('#trojanup', inbound(10022, 'trojan', 'trojanup', 'httpupgrade', '/uptrojan')),
 ('#trojanxh', inbound(10023, 'trojan', 'trojanxh', 'xhttp',       '/xhtrojan')),
]
missing = [(m, b) for m, b in NEW if m + '\n' not in s]
if missing:
    m = re.search(r'    \}[ \t]*\n  \],\n  "outbounds"', s)
    if not m:
        print("anchor inbounds/outbounds tidak ditemukan"); sys.exit(1)

    # kumpulkan user lama per protokol (sebelum config diubah)
    def collect(rx):
        d = {}
        for m2 in re.finditer(rx, s):
            d[m2.group(1)] = (m2.group(2), m2.group(3))
        return d
    vless  = collect(r'#& (\S+) (\S+)\n\},\{"id": "([0-9a-fA-F-]{36})","email": "[^"]+"')
    vmess  = collect(r'### (\S+) (\S+)\n\},\{"id": "([0-9a-fA-F-]{36})","alterId": 0,"email": "[^"]+"')
    trojan = collect(r'#! (\S+) (\S+)\n\},\{"password": "([^"]+)","email": "[^"]+"')

    s = s[:m.start()] + '    },\n' + ',\n'.join(b for _, b in missing) + '\n  ],\n  "outbounds"' + s[m.end():]

    def ins_vless(u, e, i):  return '#& %s %s\n},{"id": "%s","email": "%s"\n' % (u, e, i, u)
    def ins_vmess(u, e, i):  return '### %s %s\n},{"id": "%s","alterId": 0,"email": "%s"\n' % (u, e, i, u)
    def ins_trojan(u, e, i): return '#! %s %s\n},{"password": "%s","email": "%s"\n' % (u, e, i, u)
    plan = {'#vlessup': (vless, ins_vless), '#vlessxh': (vless, ins_vless),
            '#vmessup': (vmess, ins_vmess), '#vmessxh': (vmess, ins_vmess),
            '#trojanup': (trojan, ins_trojan), '#trojanxh': (trojan, ins_trojan)}
    for marker, _ in missing:
        users, fn = plan[marker]
        ins = ''.join(fn(u, e, i) for u, (e, i) in users.items())
        if ins:
            s = s.replace(marker + '\n', marker + '\n' + ins, 1)
    print("inbound baru: %d | user dimigrasi -> vless:%d vmess:%d trojan:%d" % (len(missing), len(vless), len(vmess), len(trojan)))
else:
    print("config sudah punya semua inbound baru, dilewati")
open(p, 'w', encoding='utf-8').write(s)
PY
/usr/local/bin/xray run -test -config "$CFG" >/tmp/xray-test.log 2>&1 || { cat /tmp/xray-test.log; rollback; }
ok "config.json valid"

# 3) nginx : location /upvless (ws 1010) dan /xhvless (grpc 1013) ------------
python3 - "$NGX" <<'PY' || rollback
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
def wsloc(path, port):
    return """    location ~ %s {
    if ($http_upgrade != "Websocket") {
    rewrite /(.*) %s break;
    }
    add_header X-HTTP-LEVEL-HEADER 1;
    add_header X-ANOTHER-HTTP-LEVEL-HEADER 1;
    add_header X-SERVER-LEVEL-HEADER 1;
    add_header X-LOCATION-LEVEL-HEADER 1;
    proxy_headers_hash_max_size 512;
    proxy_headers_hash_bucket_size 128;
    proxy_http_version 1.1;
    proxy_redirect off;
    proxy_pass http://127.0.0.1:%d;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $http_x_forwarded_for;
    proxy_set_header X-Forwarded-For $http_x_forwarded_for;
  }
""" % (path, path, port)
def xhloc(path, port):
    return """    location ~ %s {
    client_max_body_size 0;
    client_body_timeout 1h;
    grpc_read_timeout 1h;
    grpc_send_timeout 1h;
    grpc_socket_keepalive on;
    grpc_set_header Host $host;
    grpc_set_header X-Real-IP $http_x_forwarded_for;
    grpc_set_header X-Forwarded-For $http_x_forwarded_for;
    grpc_pass grpc://127.0.0.1:%d;
  }
""" % (path, port)
ws_anchor = '    location ~ /vmess {'
xh_anchor = '    location ~ /vmess-grpc {'
if s.count(ws_anchor) != 1 or s.count(xh_anchor) != 1:
    print("anchor nginx tidak unik"); sys.exit(1)
ws = ''.join(wsloc(pa, po) for pa, po in (('/upvless', 10009), ('/upvmess', 10020), ('/uptrojan', 10022)) if ('location ~ %s ' % pa) not in s)
xh = ''.join(xhloc(pa, po) for pa, po in (('/xhvless', 10010), ('/xhvmess', 10021), ('/xhtrojan', 10023)) if ('location ~ %s ' % pa) not in s)
s = s.replace(ws_anchor, ws + ws_anchor).replace(xh_anchor, xh + xh_anchor)
open(p, 'w', encoding='utf-8').write(s)
PY
nginx -t >/tmp/nginx-test.log 2>&1 || { cat /tmp/nginx-test.log; rollback; }
ok "nginx valid"

# 4) haproxy : ambil cfg baru dari repo (port tambahan + routing xhttp) -------
wget -q -O /tmp/haproxy.new "${REPO}Cfg/haproxy.cfg" && [ -s /tmp/haproxy.new ] || { err "download haproxy.cfg gagal"; rollback; }
sed -i "s/xxx/${domain}/g" /tmp/haproxy.new
cp /tmp/haproxy.new "$HAP"
haproxy -c -f "$HAP" >/tmp/haproxy-test.log 2>&1 || { cat /tmp/haproxy-test.log; rollback; }
ok "haproxy valid"

# 5) helper format akun --------------------------------------------------
for h in vless-report xray-report; do
  wget -q -O /usr/local/sbin/$h "${REPO}Fls/$h" && chmod +x /usr/local/sbin/$h && ok "$h terpasang"
done

# 6) restart -------------------------------------------------------------
systemctl restart xray nginx haproxy
sleep 2
for svc in xray nginx haproxy; do
  systemctl is-active --quiet $svc && ok "$svc aktif" || { err "$svc tidak aktif"; rollback; }
done

echo
echo "Selesai. Jalankan 'update.sh' untuk memperbarui menu (add/trial/recover/unlock)"
echo "Pastikan port 8443 2053 2083 2087 2096 2052 2086 2095 terbuka di firewall/security-group VPS."
