# Jellyfin hardware transcoding on Jetson (NVMPI)

Hardware-accelerated transcoding for **Jellyfin** on Jetson Nano / TX / Xavier (L4T R32 / JetPack 4),
using the `h264_nvmpi` / `hevc_nvmpi` encoders + decoders from this repo (NVENC/NVDEC via the Jetson
Multimedia API).

On Jetson there is **no working `h264_nvenc`** (that's the discrete-GPU CUDA API — `libnvidia-encode`
does not exist for Tegra) and **no `/dev/video*` M2M nodes** for `h264_v4l2m2m`. The only ffmpeg HW
path is NVMPI (this repo). But NVMPI is *not a drop-in ffmpeg encoder* — it ignores several standard
options that Jellyfin relies on. This `contrib/jellyfin/` shim bridges that gap.

Tested on: original **Jetson Nano**, L4T **R32.7.6** (JetPack 4.6.x), native **Jellyfin 10.8.13**,
ffmpeg **6.0** + this repo's `libnvmpi`. HEVC→H.264 720p at ~9× realtime, playing in a Chrome browser.

## Why a shim (root-cause analysis)

Jellyfin emits a normal software (`libx264`) command line and builds an HLS playlist assuming the
encoder behaved like libx264. NVMPI does not, in five ways — each handled by the shim:

| # | NVMPI behavior | Symptom in Jellyfin | Shim fix |
|---|---|---|---|
| 1 | rejects `-crf`, `-x264opts`, `-sc_threshold` | `Error splitting the argument list` → 0-byte segments | strip those flags |
| 2 | only knows presets `ultrafast/fast/medium/slow` | preset error | remap presets |
| 3 | ignores `-b:v` when only `-maxrate` is given | very low bitrate / bad quality | copy `-maxrate` into `-b:v` |
| 4 | advertises **H.264 Level 5.1** regardless of resolution | playlist `CODECS=avc1.…` declares ≤4.1, so the browser's **MSE rejects every segment** (player loops/stalls) | cap level (`-level 41`) |
| 5 | **ignores `-force_key_frames`**, uses a fixed ~50-frame GOP | segment duration (3.33 s) ≠ playlist `EXTINF` (3.0 s); player stalls ~1.6 s in at the mid-segment IDR | force `-g = hls_time × fps` so keyframes land on segment boundaries |

(#4 and #5 are the subtle ones — the same NVMPI bitstream plays fine in a plain `hls.js` page because
that does no codec-string/EXTINF check; only Jellyfin's MSE-based player is strict.)

The timestamp offset that NVMPI adds is **not** a problem — stock software libx264 under Jellyfin has
the same offset and plays fine (hls.js handles a consistent initial PTS).

## Build (libnvmpi + ffmpeg with NVMPI)

```bash
# deps
sudo apt-get install -y --no-install-recommends \
  cmake nasm yasm build-essential pkg-config git \
  libmp3lame-dev libopus-dev libvorbis-dev libass-dev libfreetype6-dev \
  nvidia-l4t-jetson-multimedia-api

# 1. libnvmpi (this repo)
git clone https://github.com/liej6799/jetson-ffmpeg.git
cd jetson-ffmpeg && mkdir build && cd build && cmake .. && make && sudo make install && sudo ldconfig

# 2. ffmpeg 6.0 patched with nvmpi  (use 6.0 on JetPack 4 — the nvmpi codec sources target
#    libavcodec <= 6.0; 7.x will not compile. Drop --enable-libx264 if your distro's x264 is <155.)
cd .. && git clone --depth 1 -b release/6.0 https://github.com/FFmpeg/FFmpeg.git ffmpeg
./ffpatch.sh ./ffmpeg
cd ffmpeg
PKG_CONFIG_PATH=/usr/local/lib/pkgconfig ./configure --prefix=/opt/ffmpeg-nvmpi \
  --enable-gpl --enable-version3 --enable-nvmpi \
  --enable-libmp3lame --enable-libopus --enable-libvorbis --enable-libass --enable-libfreetype \
  --disable-doc --disable-ffplay --extra-libs="-lnvmpi"
make -j"$(nproc)" && sudo make install
/opt/ffmpeg-nvmpi/bin/ffmpeg -hide_banner -encoders | grep nvmpi   # expect h264_nvmpi / hevc_nvmpi
```

## Install the Jellyfin shim

Native Jellyfin (the shim replaces `jellyfin-ffmpeg`'s binary; capability/probe calls fall through to
the original, only transcodes are rewritten):

```bash
sudo ./contrib/jellyfin/install.sh
```

Then set **Dashboard → Playback → Hardware acceleration = None** (the shim does the HW mapping;
selecting NVENC there cannot work on Tegra).

## Verify

```bash
jtop                         # NVDEC + NVENC active during playback
tail -f /tmp/jf-nvmpi-wrapper.log     # shows the rewritten command per transcode
# a transcoded HLS segment should be one-keyframe, duration == hls_time, level <= 4.1:
ffprobe -v error -select_streams v -show_entries frame=pict_type -of csv=p=0 seg0.ts | sort | uniq -c
ffprobe -v error -show_entries format=duration -of csv=p=0 seg0.ts
ffprobe -v error -select_streams v:0 -show_entries stream=level -of csv=p=0 seg0.ts
```

## Limitations (Jetson Nano)

- 8-bit `yuv420p` only — no HDR / 10-bit HW encode, no HW tonemapping.
- Subtitle burn-in falls back to software (slow).
- Realistically ~1 simultaneous transcode (single NVENC/NVDEC block + weak CPU).
- `jellyfin` user must be in the `video` group (the installer does this) for `/dev/nvhost-*` access.

## A cleaner future fix (upstream, not done here)

The shim works around NVMPI from outside. The *proper* fixes belong in this repo's encoder
(`nvmpi_enc.c` / `src/nvmpi_enc.cpp`): honor `-force_key_frames` (force an IDR when
`frame->pict_type == AV_PICTURE_TYPE_I`) and auto-select the minimum H.264/HEVC level from the
resolution/bitrate instead of defaulting high. With those, NVMPI would be a true drop-in encoder and
no shim would be needed.
