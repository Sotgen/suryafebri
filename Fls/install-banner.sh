#!/bin/bash
# Banner SSH per akun: masa aktif + bandwidth. Jalankan sekali sebagai root.
[ "$EUID" -ne 0 ] && { echo "Jalankan sebagai root"; exit 1; }

cat > /usr/local/bin/ssh-banner <<'EOF'
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
DIR=${DIR:-/etc/ssh/banner}
DB=${DB:-/etc/ssh/.ssh.db}
SHADOW=${SHADOW:-/etc/shadow}
QDIR=${QDIR:-/etc/limit/ssh}
BASE=${BASE:-/etc/banner.txt}
CONF=${CONF:-/etc/ssh/sshd_config}
mkdir -p "$DIR"; chmod 755 "$DIR"

human() { awk -v b="$1" 'BEGIN{ if (b>=1073741824) printf "%.2f GB", b/1073741824; else printf "%.1f MB", b/1048576 }'; }
line() { printf "<br><font color='%s'><b>%s</b></font>\n" "$1" "$2"; }

users=$(awk '$1=="#ssh#" && $2 ~ /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/ {print $2}' "$DB" 2>/dev/null | sort -u)
today=$(( $(date +%s) / 86400 ))
block=""
for u in $users; do
  grep -q "^$u:" "$SHADOW" || continue
  exp=$(awk -F: -v u="$u" '$1==u {print $8}' "$SHADOW")
  if [ -n "$exp" ]; then
    left=$(( exp - today )); [ $left -lt 0 ] && left=0
    tgl=$(date -u -d "@$(( exp * 86400 ))" +%d-%m-%Y); sisa="$left hari"
  else
    tgl="-"; sisa="Tidak dibatasi"
  fi
  q=$(cat "$QDIR/$u" 2>/dev/null)
  used=$(cat "$QDIR/.usage/$u" 2>/dev/null); used=${used:-0}
  tmp=$(mktemp "$DIR/.tmp.XXXXXX")
  {
    cat "$BASE" 2>/dev/null
    echo
    echo '<p style="text-align:center">'
    line '#51EAFF' '═════ INFO AKUN ═════'
    line '#FFFFFF' "User : $u"
    line '#FFFF00' "Expired : $tgl"
    line '#FFFF00' "Sisa aktif : $sisa"
    if [ -n "$q" ] && [ "$q" -gt 0 ]; then
      rem=$(( q - used )); [ $rem -lt 0 ] && rem=0
      line '#00FF7F' "Kuota : $(human "$q")"
      line '#00FF7F' "Terpakai : $(human "$used")"
      line '#00FF7F' "Sisa kuota : $(human "$rem")"
    else
      line '#00FF7F' "Bandwidth : Unlimited"
    fi
  } > "$tmp"
  chmod 644 "$tmp"; mv -f "$tmp" "$DIR/$u"
  block+="Match User $u"$'\n'"    Banner $DIR/$u"$'\n'
done

# hapus banner akun yang sudah tidak ada
for f in "$DIR"/*; do
  [ -f "$f" ] && ! grep -qxF "$(basename "$f")" <<<"$users" && rm -f "$f"
done

# tulis blok Match di akhir sshd_config, reload hanya kalau berubah
new=$(mktemp)
sed '/^# BEGIN ssh-banner$/,/^# END ssh-banner$/d' "$CONF" > "$new"
[ -n "$block" ] && printf '# BEGIN ssh-banner\n%sMatch all\n# END ssh-banner\n' "$block" >> "$new"
if ! cmp -s "$new" "$CONF"; then
  if [ -n "$NOSSHD" ]; then cat "$new" > "$CONF"
  elif sshd -t -f "$new"; then cat "$new" > "$CONF"; systemctl reload ssh 2>/dev/null || systemctl reload sshd
  else echo "Config sshd tidak valid, tidak diubah"; fi
fi
rm -f "$new"
EOF
chmod 755 /usr/local/bin/ssh-banner

# Banner dan kuota per akun hanya jalan di OpenSSH: arahkan WebSocket ke port 22
if [ -f /usr/bin/tun.conf ]; then
  cp -n /usr/bin/tun.conf /usr/bin/tun.conf.bak
  sed -i 's/target_port: 143$/target_port: 22/' /usr/bin/tun.conf
  systemctl restart ws
fi

printf 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n* * * * * root flock -n /run/ssh-banner.lock ssh-banner >/dev/null 2>&1\n' > /etc/cron.d/ssh-banner
/usr/local/bin/ssh-banner && echo "Selesai. Banner akun diperbarui tiap 1 menit."
