#!/bin/bash
set -e

# --- Variabel dasar ---
INSTALL_DIR="/usr/local/bin"
DATA_DIR="/etc/filebrowser"
DB_FILE="$DATA_DIR/filebrowser.db"
SERVICE_FILE="/etc/systemd/system/filebrowser.service"
PASS_FILE="/root/filebrowser_password.txt"
PORT=4173
ADMIN_USER="admin"

# --- Cek root ---
if [ "$(id -u)" -ne 0 ]; then
  echo "Harus dijalankan sebagai root!"
  exit 1
fi

# --- Install filebrowser ---
echo "[+] Menginstall Filebrowser..."
curl -fsSL https://raw.githubusercontent.com/filebrowser/get/master/get.sh | bash

# --- Buat direktori data ---
mkdir -p "$DATA_DIR"

# --- Hapus DB lama (jika ada) ---
if [ -f "$DB_FILE" ]; then
  echo "[!] Menghapus database lama..."
  rm -f "$DB_FILE"
fi

# --- Generate password admin random ---
ADMIN_PASS=$(openssl rand -base64 12)

# --- Inisialisasi database ---
echo "[+] Membuat database baru..."
filebrowser -d "$DB_FILE" config init
filebrowser -d "$DB_FILE" config set --address 0.0.0.0 --port $PORT --root "/"

# --- Buat user admin ---
echo "[+] Membuat user admin..."
filebrowser -d "$DB_FILE" users add "$ADMIN_USER" "$ADMIN_PASS" --perm.admin

# --- Simpan password ke file ---
echo "$ADMIN_PASS" > "$PASS_FILE"
chmod 600 "$PASS_FILE"

# --- Buat systemd service ---
echo "[+] Membuat service systemd..."
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Filebrowser Service
After=network.target

[Service]
ExecStart=$INSTALL_DIR/filebrowser -d $DB_FILE
Restart=always
User=root
Group=root

[Install]
WantedBy=multi-user.target
EOF

# --- Reload & enable service ---
systemctl daemon-reload
systemctl enable filebrowser
systemctl restart filebrowser

echo ""
echo "======================================"
echo " Filebrowser berhasil diinstal!"
echo " URL     : http://$(hostname -I | awk '{print $1}'):$PORT"
echo " Username: $ADMIN_USER"
echo " Password: (tersimpan di $PASS_FILE)"
echo " Database: $DB_FILE"
echo "======================================"
