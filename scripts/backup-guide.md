# Panduan Backup & Recovery CTFd++ (Kompetisi Live)

Dokumen ini menjelaskan cara membuat backup otomatis per jam untuk instance **CTFd++** selama kompetisi berjalan, cara menjadwalkannya di server, cara menyalin backup ke luar server (*off-site*), dan langkah *restore* cepat jika terjadi insiden.

---

## 1. Apa Saja Data Penting CTFd++?

Berdasarkan `docker-compose.yml` dan `run.sh`, seluruh state penting CTFd++ berada di lokasi berikut:

| Komponen | Lokasi di Host | Isi Data | Wajib Dibackup? |
| --- | --- | --- | --- |
| **Database MariaDB** | `.data/mysql` (diakses lewat container `db`) | Akun user/tim, soal, flag, submission, solve, `ai_sources`, hint unlock, award, ticket, anti-cheat event, konfigurasi | **Wajib** |
| **Uploads** | `.data/CTFd/uploads` | File attachment soal dan file **Solver / Script** yang diupload peserta | **Wajib** |
| **Credentials & Secret** | `.env`, `.ctfd_secret_key` | Password DB/Redis dan `SECRET_KEY` (dipakai untuk sign session & token; `run.sh` akan menolak start jika `.data/mysql` ada tapi `.env` hilang) | **Wajib** |
| **Compose Config** | `docker-compose.yml`, `docker-compose.override.yml` | Konfigurasi service, port mapping, dan override | **Disarankan** |
| **Logs** | `.data/CTFd/logs` | Log aktivitas/registrasi/submission CTFd | **Disarankan** |
| **Redis** | `.data/redis` | Cache & rate-limit state | Opsional (otomatis rebuild dari DB) |

### Catatan tentang Auto-Export Bawaan CTFd++ (`.export/`)
CTFd++ sudah memiliki fitur *automatic export* setiap **20 menit** saat kompetisi berjalan (disimpan di folder `.export/` dengan batas total 1 GB, lihat `README.md`).

Namun, untuk kompetisi beneran **tetap wajib punya backup level host/database (`mariadb-dump` + `uploads`)** karena:
1. Export bawaan CTFd men-serialisasi seluruh tabel menjadi JSON dan membungkus semua file menjadi `.zip` di proses Python — saat tabel `submissions`/`tracking` atau file solver besar, prosesnya lebih berat ke CPU/RAM aplikasi.
2. Folder `.export/` memiliki batas 1 GB dan tetap berada di disk yang sama dengan server utama.
3. `mariadb-dump --single-transaction` mengambil snapshot konsisten langsung dari MariaDB tanpa mengganggu request peserta maupun mengunci tabel InnoDB terlalu lama.

---

## 2. Script Backup Per Jam

Script siap pakai sudah tersedia di [`scripts/backup-ctfd.sh`](scripts/backup-ctfd.sh).

### Apa yang dilakukan script ini?
1. Membaca `.env` di direktori `CTFdPlusPlus` untuk mengambil `CTFD_DB_USER`, `CTFD_DB_PASSWORD`, dan `CTFD_DB_NAME` (default `ctfd`).
2. Menjalankan `docker compose exec -T db mariadb-dump --single-transaction --quick --routines --triggers` lalu mengompresinya ke `<BACKUP_ROOT>/<YYYY-MM-DD_HHMMSS>/db.sql.gz` dan memverifikasi integritas gzip (`gzip -t`).
3. Mengarsipkan `.data/CTFd/uploads` ke `uploads.tar.gz` (atau mode `mirror` dengan `rsync` jika ukurannya sudah besar).
4. Mengarsipkan `.data/CTFd/logs` ke `logs.tar.gz` serta menyalin `.env`, `.ctfd_secret_key`, `docker-compose.yml`, dan `docker-compose.override.yml`.
5. Menghapus folder snapshot yang lebih tua dari `RETENTION_HOURS` (default `72` jam / 3 hari) agar disk tidak penuh.
6. *(Opsional)* Mengirim backup ke server lain via `rsync` jika variabel `REMOTE_SYNC_TARGET` diisi.

### Persiapan Awal di Server
Masuk ke folder `CTFdPlusPlus` di server, lalu beri izin eksekusi dan siapkan direktori backup:

```bash
cd /path/ke/CTFdPlusPlus
chmod +x scripts/backup-ctfd.sh
sudo mkdir -p /var/backups/ctfd
sudo chmod 700 /var/backups/ctfd
```

### Uji Coba Manual Dulu
Jalankan sekali secara manual (pakai `sudo` jika user biasa tidak punya akses baca ke `.data/CTFd/uploads` yang dimiliki UID `1001` atau akses Docker socket):

```bash
sudo /path/ke/CTFdPlusPlus/scripts/backup-ctfd.sh
```

Cek hasilnya:

```bash
sudo ls -lh /var/backups/ctfd/
sudo ls -lh /var/backups/ctfd/*/
```

Pastikan muncul `db.sql.gz`, `uploads.tar.gz`, `logs.tar.gz`, `.env`, `.ctfd_secret_key`, dan `docker-compose.yml`, serta ukuran `db.sql.gz` wajar (bukan 0 byte atau hanya beberapa puluh byte error).

Verifikasi arsip tidak korup:

```bash
SNAPSHOT=$(sudo ls -1d /var/backups/ctfd/20* | tail -n 1)
sudo gzip -t "$SNAPSHOT/db.sql.gz" && echo "DB dump OK"
sudo tar -tzf "$SNAPSHOT/uploads.tar.gz" | head
```

### Opsi Variabel Environment pada Script
Kamu bisa override perilaku script tanpa mengedit filenya:

- `CTFD_DIR` — path ke repo `CTFdPlusPlus` (default: parent folder dari `scripts/`).
- `BACKUP_ROOT` — lokasi penyimpanan backup (default: `/var/backups/ctfd`).
- `RETENTION_HOURS` — berapa jam snapshot disimpan sebelum dihapus otomatis (default: `72`).
- `UPLOADS_MODE` — `archive` (default, membuat `uploads.tar.gz` di tiap snapshot) atau `mirror` (menjaga satu folder sinkron `BACKUP_ROOT/uploads-latest` via `rsync`, hemat disk/CPU jika file solver peserta sudah ratusan MB–GB).
- `REMOTE_SYNC_TARGET` — target `rsync` off-site, misal `backupuser@10.0.0.5:/backups/arkav-ctfd/`.

---

## 3. Cara Menjadwalkan Backup Per Jam

> **Penting soal Permission:** Di `docker-compose.yml`, folder `.data/CTFd/uploads` dan `.data/CTFd/logs` dimiliki oleh UID `1001`, dan `run.sh` mengatur `umask 077` untuk `.env`. Karena itu, jadwalkan job backup di **root (`sudo crontab -e` atau `systemd` system unit)** agar tidak gagal *permission denied*.

### Opsi A: Menggunakan Cron (`crontab`) — Paling Simpel

1. Buka crontab milik `root`:
   ```bash
   sudo crontab -e
   ```
2. Tambahkan baris berikut di bagian paling bawah:
   ```cron
   SHELL=/bin/bash
   PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

   0 * * * * /path/ke/CTFdPlusPlus/scripts/backup-ctfd.sh >> /var/log/ctfd-backup.log 2>&1
   ```
   *Penjelasan jadwal:*
   - `0 * * * *` = jalan setiap jam tepat di menit `:00` (`13:00`, `14:00`, `15:00`, ...).
   - Kalau saat puncak lomba ingin per **30 menit**, ganti jadi `*/30 * * * *`.
   - Kalau ingin override variabel, tulis langsung di baris cron:
     ```cron
     0 * * * * RETENTION_HOURS=96 UPLOADS_MODE=archive /path/ke/CTFdPlusPlus/scripts/backup-ctfd.sh >> /var/log/ctfd-backup.log 2>&1
     ```
3. Pastikan service cron aktif dan berjalan:
   ```bash
   sudo systemctl status cron || sudo systemctl status crond
   ```
4. Cek log eksekusi cron setelah jam berganti:
   ```bash
   sudo tail -n 50 /var/log/ctfd-backup.log
   ```
5. *(Opsional)* Supaya `/var/log/ctfd-backup.log` tidak membesar, buat `/etc/logrotate.d/ctfd-backup`:
   ```conf
   /var/log/ctfd-backup.log {
       weekly
       rotate 4
       compress
       missingok
       notifempty
   }
   ```

### Opsi B: Menggunakan `systemd` Timer (Alternatif Cron)

Kalau lebih suka monitoring lewat `systemctl` dan `journalctl`:

1. Buat `/etc/systemd/system/ctfd-backup.service`:
   ```ini
   [Unit]
   Description=Hourly CTFd++ Backup
   After=docker.service
   Requires=docker.service

   [Service]
   Type=oneshot
   Environment="BACKUP_ROOT=/var/backups/ctfd"
   Environment="RETENTION_HOURS=72"
   ExecStart=/path/ke/CTFdPlusPlus/scripts/backup-ctfd.sh
   ```
2. Buat `/etc/systemd/system/ctfd-backup.timer`:
   ```ini
   [Unit]
   Description=Run CTFd++ Backup Every Hour

   [Timer]
   OnCalendar=hourly
   Persistent=true

   [Install]
   WantedBy=timers.target
   ```
   *(Catatan: `OnCalendar=hourly` berarti tiap `:00:00`. Untuk tiap 30 menit, gunakan `OnCalendar=*:0/30`.)*
3. Aktifkan timer:
   ```bash
   sudo systemctl daemon-reload
   sudo systemctl enable --now ctfd-backup.timer
   ```
4. Cek jadwal dan log:
   ```bash
   sudo systemctl list-timers ctfd-backup.timer
   sudo journalctl -u ctfd-backup.service -n 50 --no-pager
   ```

---

## 4. Backup Off-Site (Ke Luar Server Utama)

Menyimpan backup di disk yang sama tidak melindungi dari kerusakan disk, VPS terhapus, atau disk penuh. Sangat disarankan menyalin `/var/backups/ctfd` ke mesin panitia lain atau object storage.

### Contoh 1: `rsync` ke VPS/Server Lain via SSH Key
1. Siapkan SSH key khusus tanpa passphrase di `root` server CTFd (`sudo ssh-keygen -t ed25519`), lalu salin public key ke `authorized_keys` di server backup.
2. Test `sudo ssh backupuser@BACKUP_HOST "mkdir -p /backups/arkav-ctfd"`.
3. Jalankan script dengan `REMOTE_SYNC_TARGET`:
   ```cron
   0 * * * * REMOTE_SYNC_TARGET="backupuser@BACKUP_HOST:/backups/arkav-ctfd/" /path/ke/CTFdPlusPlus/scripts/backup-ctfd.sh >> /var/log/ctfd-backup.log 2>&1
   ```

### Contoh 2: `rclone` ke S3 / Cloudflare R2 / Google Drive
Jika memakai `rclone` (sudah di-setup `rclone config` sebagai remote `arkav-remote`), tambahkan cron 5 menit setelah backup jalan:
```cron
5 * * * * rclone sync /var/backups/ctfd arkav-remote:arkav-ctfd-backups >> /var/log/ctfd-rclone.log 2>&1
```

---

## 5. Cara Restore Cepat Jika Terjadi Insiden

### Skenario 1: Restore Database & Uploads di Server yang Sama
Misal terjadi salah hapus soal/data dan ingin rollback ke snapshot `2026-12-04_150000`:

```bash
cd /path/ke/CTFdPlusPlus
SNAPSHOT="/var/backups/ctfd/2026-12-04_150000"

# Load credential DB & Redis
set -a; source .env; set +a

# 1. Hentikan sementara container ctfd supaya tidak ada write baru saat restore
docker compose stop ctfd

# 2. Restore database MariaDB
gunzip -c "$SNAPSHOT/db.sql.gz" | \
  docker compose exec -T db mariadb \
    -u"${CTFD_DB_USER:-ctfd}" -p"${CTFD_DB_PASSWORD:-ctfd}" "${CTFD_DB_NAME:-ctfd}"

# 3. (Jika uploads ikut bermasalah) Restore uploads
sudo tar -xzf "$SNAPSHOT/uploads.tar.gz" -C .data/CTFd/
# Pastikan ownership tetap 1001:1001
sudo chown -R 1001:1001 .data/CTFd/uploads

# 4. Bersihkan cache Redis agar tidak menyimpan data lama
docker compose exec -T cache redis-cli -a "${CTFD_REDIS_PASSWORD:-ctfd}" FLUSHALL

# 5. Nyalakan kembali container ctfd
docker compose start ctfd
docker compose logs -f --tail=50 ctfd
```

### Skenario 2: Pindah / Pulihkan ke Server Baru dari Nol
```bash
git clone <repo-CTFdPlusPlus> /opt/CTFdPlusPlus
cd /opt/CTFdPlusPlus
SNAPSHOT="/path/ke/snapshot/2026-12-04_150000"

# 1. Kembalikan .env, .ctfd_secret_key, dan override sebelum start
cp "$SNAPSHOT/.env" .env
cp "$SNAPSHOT/.ctfd_secret_key" .ctfd_secret_key
[ -f "$SNAPSHOT/docker-compose.override.yml" ] && cp "$SNAPSHOT/docker-compose.override.yml" .
chmod 600 .env .ctfd_secret_key

# 2. Pulihkan uploads
mkdir -p .data/CTFd
tar -xzf "$SNAPSHOT/uploads.tar.gz" -C .data/CTFd/

# 3. Nyalakan db & cache dulu, tunggu MariaDB siap
docker compose up -d db cache
sleep 10

# 4. Import dump SQL
set -a; source .env; set +a
gunzip -c "$SNAPSHOT/db.sql.gz" | \
  docker compose exec -T db mariadb \
    -u"${CTFD_DB_USER:-ctfd}" -p"${CTFD_DB_PASSWORD:-ctfd}" "${CTFD_DB_NAME:-ctfd}"

# 5. Jalankan seluruh stack lewat run.sh (memakai .env yang sudah dikembalikan)
./run.sh start
```

---

## 6. Checklist Operasional Sebelum & Saat Hari-H

- [ ] **Tes backup + tes restore** minimal sekali di staging/local sebelum lomba dimulai (backup yang belum pernah dites restore-nya belum tentu valid).
- [ ] **Simpan `.env` dan `.ctfd_secret_key`** di password manager / lokasi aman milik panitia inti.
- [ ] **Pantau kapasitas disk server** (`df -h`), terutama jika banyak soal membutuhkan upload solver/script dari peserta. Jika folder `uploads` membengkak, ubah `UPLOADS_MODE=mirror` dan/atau turunkan `RETENTION_HOURS`.
- [ ] **JANGAN jalankan** `./run.sh reset` atau `docker compose down -v` di server produksi saat kompetisi berlangsung — `./run.sh reset` menghapus `.data`, `.export`, `.env`, dan `.ctfd_secret_key`.
- [ ] **Setelah kompetisi selesai**, ambil satu snapshot final (`sudo /path/ke/CTFdPlusPlus/scripts/backup-ctfd.sh`) plus satu export CTFd resmi dari **Admin Panel → Config → Import & Export** untuk arsip jangka panjang.
