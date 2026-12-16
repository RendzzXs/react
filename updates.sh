# 1. Tentukan path (auto-detect domain)
DOMAIN="tools.rendzzclouds.my.id"
WEBROOT="/var/www/$DOMAIN"

# 2. Backup dulu
if [[ -f "$WEBROOT/index.html" ]]; then
  cp "$WEBROOT/index.html" "$WEBROOT/index.html.bak-$(date +%F-%H%M)"
  echo "✓ Backup tersimpan: $WEBROOT/index.html.bak-$(date +%F-%H%M)"
fi

# 3. Download HTML baru ke temp dulu
TMP=$(mktemp)
curl -fsSL "https://raw.githubusercontent.com/RendzzXs/react/refs/heads/main/index.html" -o "$TMP"

# 4. Validasi (minimal ada DOCTYPE dan </html>)
if ! grep -q "<!DOCTYPE html>" "$TMP" || ! grep -q "</html>" "$TMP"; then
  echo "✗ File HTML rusak / tidak lengkap"
  rm -f "$TMP"
  exit 1
fi
echo "✓ Validasi HTML OK ($(wc -c < "$TMP") bytes)"

# 5. Pindahkan ke webroot
mv "$TMP" "$WEBROOT/index.html"
chown www-data:www-data "$WEBROOT/index.html"
chmod 644 "$WEBROOT/index.html"

# 6. Reload nginx
systemctl reload nginx && echo "✓ Nginx reloaded"

# 7. Verifikasi via curl
echo "=== Cek dari server ==="
curl -sI "https://$DOMAIN/" | head -5
