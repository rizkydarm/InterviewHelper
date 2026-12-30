# REQUIREMENTS — InterviewNoteHelper

Dokumen kebutuhan resmi. Semua agent (Sol, Astra, Neon, Helium,
DeepSeek) wajib membaca dokumen ini dan PRD.md sebelum bekerja.
Keputusan di sini berasal dari user pada 2026-12-30; yang belum
diputuskan ditandai eksplisit, bukan ditebak.

## Masalah

User menghadapi mensetsu (interview kerja) bahasa Jepang via Zoom.
Kesulitan terbesar, urut prioritas dari user:

- A. Tidak menangkap ucapan pewawancara karena terlalu cepat.
- C. Paham pertanyaan, lupa jawaban yang sudah dihafalkan.
- D. Ingat inti jawaban, lupa kosakata/susunan kalimat Jepang.
- E. Pertanyaan lanjutan yang tidak dipersiapkan.
- F. Gugup/blank padahal menguasai materi.

(B — tidak paham maksud pertanyaan — bukan kesulitan utama.)

Catatan Q&A user ada di Notion; Notion tidak bisa overlay Zoom dan
font-nya tidak bisa sekecil yang dibutuhkan.

## Produk

Aplikasi macOS native: overlay kecil melayang di atas Zoom yang
mendengarkan pertanyaan pewawancara, mencocokkannya dengan catatan
pribadi user, dan menampilkan pengingat. User tetap menyusun dan
mengucapkan jawaban sendiri. Ini alat bantu ingatan untuk catatan
yang sudah dipelajari — **bukan AI yang menjawab interview**.
AI tidak pernah mengarang jawaban; AI hanya memilih catatan user.

Dua mode: Interview Mode (real-time, MVP) dan Practice Mode
(latihan mengurangi ketergantungan catatan, fase 2).

Prinsip: local-first, offline-capable sebisa mungkin, low-latency,
minim distraksi. Risiko produk terbesar adalah beban kognitif saat
interview: overlay yang akurat tapi menyita perhatian tetap merugikan.

## Keputusan terkunci (user, 2026-12-30)

1. Platform: macOS native (Swift/SwiftUI/AppKit), Mac user M1 RAM 8 GB.
   Tanpa LLM lokal, tanpa Electron.
2. Matching utama: **full agy** (opsi A) — setiap pertanyaan diproses
   agy cloud, model Helium Medium, tugasnya hanya memilih ID catatan
   dari daftar pertanyaan + potongan transkrip. Isi jawaban pribadi
   tidak dikirim ke cloud. Tanpa Codex di dalam app (langganan
   ChatGPT Plus user berakhir Jan 2027, tidak dilanjutkan).
3. Fallback wajib: pencarian keyword lokal + pencarian manual via
   hotkey, untuk saat agy lambat/offline/kuota habis.
4. Koneksi agy: **sesi persisten ACP** (diputuskan user 2026-12-30
   dari benchmark P0-03, docs/BENCHMARK-P003.md). Headless gugur
   (p95 11,22 dtk). ACP median 2,1–2,4 dtk tetapi p95 gagal gate
   di 30/100 catatan karena outlier ekor; user menerima ACP dengan
   fallback lokal wajib di deadline 3 detik (hasil ACP telat
   dibuang). Keputusan full-agy tetap berdiri.
5. Catatan: user upload **satu file .md** berisi semua pertanyaan ke
   app. Bukan sinkronisasi Notion di MVP.
6. Audio: **audio sistem saja** (suara pewawancara dari Zoom),
   tanpa mikrofon.
7. Transkrip MVP: bahasa Jepang saja, speech-to-text lokal
   (Apple Speech), dukungan on-device diverifikasi di Mac user.
8. Tampilan overlay: **B — keyword + potongan awal kalimat** per poin
   jawaban. Jawaban lengkap (C) dibuka via hotkey saat blank.
   Karena kesulitan A teratas, baris transkrip pertanyaan ditampilkan
   kecil di atas keyword (bisa dimatikan).
9. Overlay boleh terlihat saat screen sharing (pengalaman user:
   interview Jepang tidak pernah meminta share screen).
10. User tidak meminta izin transkripsi ke pewawancara. Konsekuensi
    yang disadari: potongan transkrip + daftar pertanyaan terkirim
    ke Google via agy; jawaban tetap lokal.
11. Practice Mode fase 2, bukan MVP.
12. Repo GitHub publik hanya berisi kode; catatan pribadi, contoh
    asli, kredensial, dan materi signing tidak pernah masuk repo.

## Target kualitas (diukur, bukan diasumsikan)

- Latensi pertanyaan selesai → overlay tampil: ideal <1 detik,
  nyaman ≤2 detik, >3 detik dianggap gagal untuk live matching.
  Jika benchmark Fase 0 menunjukkan agy tidak bisa ≤3 detik secara
  konsisten, keputusan full-agy ditinjau ulang bersama user
  (hybrid keyword-lokal-utama adalah alternatifnya).
- Akurasi matching diukur pada set uji variasi pertanyaan; kandidat
  alternatif (top-3) ditampilkan halus untuk pertanyaan lanjutan (E),
  tanpa alarm yang menambah gugup (F).
- App tetap berguna offline: transkrip lokal + fallback keyword +
  pencarian manual tetap jalan tanpa internet/kuota.

## Belum diputuskan / belum diketahui

- Mac user: M1, RAM 8 GB, macOS 26 (dikonfirmasi 2026-12-30).
  Apakah agy CLI terpasang + login di Mac itu
  (app memanggil agy di Mac, bukan di VPS).
- Format/template persis file .md catatan (menunggu contoh dari user;
  parser dirancang toleran, template sederhana diusulkan di PRD).
- Deadline mensetsu yang dikejar; distribusi diasumsikan pribadi
  (Mac user saja) sampai user menyatakan lain; status Apple Developer
  Program belum diketahui (menentukan signing/notarization).
- Variasi pertanyaan hasil generate AI sebelum interview: diusulkan
  bahan brainstorm, belum diputuskan user — kandidat fase 1.5.
