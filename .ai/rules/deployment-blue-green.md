---
paths:
  - ".github/workflows/**"
  - "scripts/deploy-*.sh"
  - "Dockerfile*"
  - "docker-compose*.yml"
---

# Deployment produksi: Podman Quadlet Blue–Green

## Kontrak aktif

- Produksi aplikasi menggunakan **Podman rootless, systemd user/Quadlet, dan Blue–Green**. Deploy utama sementara menggunakan `bash scripts/deploy.sh` dari laptop (main bersih, build Podman, push, SSH ke helper yang sama); GitHub Actions hanya fallback manual `workflow_dispatch`, tidak lagi otomatis pada push. Gunakan referensi image immutable dengan digest untuk rollout; tag tetap boleh dipublikasikan untuk build/registry. **Docker Swarm adalah legacy deployment**, bukan target produksi atau cara rollback. Dockerfile, Docker Buildx, serta Compose untuk pengembangan atau arsip bukan berarti produksi masih memakai Swarm.
- Baca workflow dan script deploy repo yang aktual; cocokkan nama target dengan rute aktif. Jangan menebak alias, hostname, secret, port, atau target lokal. Pisahkan aplikasi publik dan lokal. Jika rute tidak dikenali, berhenti tanpa mengalihkan trafik atau melakukan restart legacy.
- Jalankan helper sebagai pemilik Quadlet rootless, tanpa `sudo`. Gunakan lock deploy bersama. Siapkan hanya slot yang tidak melayani, verifikasi digest, kesiapan HTTP dan kompatibilitas skema/sesi, lalu alihkan hanya rute aplikasi tersebut. Setelah bukti rute sehat, tunggu 10 detik dan verifikasi ulang sebelum menyatakan sukses (rollback tetap aktif). Gunakan reload Nginx atau file dinamis Traefik sesuai jalur yang telah dibuktikan. Jangan restart Traefik, gateway, MariaDB, atau layanan lain untuk deploy aplikasi.
- Jangan hentikan slot lama saat masih mungkin menangani request berjalan atau diperlukan untuk rollback. Untuk deployment lintas versi, pertahankan kompatibilitas sesi, APP_KEY, aset lama, storage upload, dan skema. Jangan menggandakan scheduler/worker; sebelum menghentikan slot lama, pastikan pekerjaan non-HTTP tidak masih menunjuk ke sana. Jangan ulang POST pengguna secara buta.
- Jalankan hanya migrasi produksi yang memang disetujui dan kompatibel dengan kedua versi. Jangan menjalankan migrasi destruktif, test, atau seeder saat build/start produksi; jangan lakukan seluruh migrasi pending tanpa review. Jangan mengubah penyimpanan sesi hanya agar pemeriksaan deploy hijau. Jangan masukkan secret, data nyata, atau dump ke repo.
- Verifikasi hasil SSH helper deploy lokal, atau job **deploy** jika fallback Actions digunakan; jangan hanya memeriksa build atau update ref. Baca log hanya jika ada kegagalan. Jika deploy membutuhkan akses SSH manusia, perubahan host yang belum diotorisasi, secret Actions, atau langkah pemulihan yang tidak aman, hentikan rollout aplikasi itu, biarkan slot lama melayani, dan catat repo, target, penyebab, bukti, serta tindakan yang perlu diambil operator.
- Workflow/script yang dipakai pada tiap deploy harus tetap tercatat di repo. Yang boleh dibersihkan setelah rollout stabil hanyalah script bootstrap sementara. Perubahan aturan/dokumentasi saja tidak perlu memicu rilis produksi.
- Jangan mengubah kontrak deployment saat mengerjakan fitur yang tidak berkaitan. Perubahan deployment perlu permintaan eksplisit, diff terbatas, dan pemeriksaan sintaks. Dokumentasi ini tidak menyatakan semua aplikasi telah beralih; lihat status Actions dan rute aktual.

## Rollback

Pulihkan hanya rute milik aplikasi ke slot terakhir yang diketahui sehat, setelah memastikan versi itu masih cocok dengan skema database. Jangan mengganti tag mutable dan menyebutnya rollback; jangan rollback skema otomatis atau menghapus volume.

## Deploy dari laptop

```bash
git pull --ff-only origin main
bash scripts/deploy.sh
# Di LAN sekolah:
SSH_HOST=alfaoffline bash scripts/deploy.sh
```

Alias default `alfatail`, SSH memverifikasi host key. Gunakan login registry Podman yang sudah dikonfigurasi. Hanya commit origin/main yang bersih dibangun. Tidak ada workflow otomatis atau deploy saat `git push`; fallback Actions dijalankan manual.
