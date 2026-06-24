#!/bin/bash
# Install the NVMPI hardware-transcode shim into a NATIVE Jellyfin install on Jetson (L4T R32).
# Run as root. Assumes:
#   * jetson-ffmpeg (libnvmpi) + an ffmpeg built with --enable-nvmpi are installed (see README).
#   * native jellyfin-server + jellyfin-ffmpeg(5) are installed.
set -e

NVMPI_FFMPEG="${NVMPI_FFMPEG:-/opt/ffmpeg-nvmpi/bin/ffmpeg}"
JF_DIR="${JF_DIR:-/usr/lib/jellyfin-ffmpeg}"
SRC="$(cd "$(dirname "$0")" && pwd)/jellyfin-ffmpeg-nvmpi.sh"

[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }
[ -x "$NVMPI_FFMPEG" ] || { echo "ERROR: nvmpi ffmpeg not found at $NVMPI_FFMPEG (build it first, see README)"; exit 1; }
"$NVMPI_FFMPEG" -hide_banner -encoders 2>/dev/null | grep -q h264_nvmpi || { echo "ERROR: $NVMPI_FFMPEG has no h264_nvmpi (not built with --enable-nvmpi)"; exit 1; }
[ -f "$JF_DIR/ffmpeg" ] || { echo "ERROR: $JF_DIR/ffmpeg not found (is jellyfin-ffmpeg installed?)"; exit 1; }

# 1. Back up the original jellyfin-ffmpeg (only once) and install the shim in its place.
if [ ! -f "$JF_DIR/ffmpeg.orig" ]; then
  cp -a "$JF_DIR/ffmpeg" "$JF_DIR/ffmpeg.orig"
  echo "backed up original -> $JF_DIR/ffmpeg.orig"
fi
install -m 0755 "$SRC" "$JF_DIR/ffmpeg"
echo "installed shim -> $JF_DIR/ffmpeg"

# 2. The jellyfin service user needs the 'video' group to access /dev/nvhost-* (NVENC/NVDEC).
if id jellyfin >/dev/null 2>&1; then
  usermod -aG video jellyfin && echo "added jellyfin user to 'video' group"
fi

# 3. Prevent a jellyfin-ffmpeg package update from silently overwriting the shim.
if command -v apt-mark >/dev/null 2>&1; then
  for p in jellyfin-ffmpeg jellyfin-ffmpeg5 jellyfin-ffmpeg6 jellyfin-ffmpeg7; do
    dpkg -s "$p" >/dev/null 2>&1 && apt-mark hold "$p" >/dev/null 2>&1 && echo "apt-mark hold $p"
  done
fi

systemctl restart jellyfin 2>/dev/null || true

cat <<EOF

Done. Final manual step in the Jellyfin web dashboard:
  Dashboard -> Playback -> Transcoding -> Hardware acceleration = None
(The shim performs the NVMPI hardware mapping; selecting NVENC there would NOT work on Tegra.)

Verify: play a file that forces transcoding and watch 'jtop' (NVDEC + NVENC should be active),
or tail ${NVMPI_WRAPPER_LOG:-/tmp/jf-nvmpi-wrapper.log}.

Uninstall: cp -a $JF_DIR/ffmpeg.orig $JF_DIR/ffmpeg
EOF
