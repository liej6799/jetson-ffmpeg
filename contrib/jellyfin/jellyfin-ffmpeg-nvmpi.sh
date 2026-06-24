#!/bin/bash
# jellyfin-ffmpeg-nvmpi: NVMPI hardware-transcode shim for Jellyfin on Jetson (L4T R32 / JetPack 4).
#
# Jellyfin builds standard ffmpeg command lines (libx264/libx265 software encode). This shim is
# installed IN PLACE OF jellyfin-ffmpeg's `ffmpeg` binary. It:
#   * passes non-encode calls (probe / -version / thumbnails) straight through to the real
#     jellyfin-ffmpeg (so capability detection is unaffected), and
#   * for real video transcodes, rewrites the command to use the NVMPI hardware encoders/decoders
#     (h264_nvmpi / hevc_nvmpi) built from this repo, adapting the few things NVMPI does not honor.
#
# Set Jellyfin Dashboard -> Playback -> Hardware acceleration = NONE. The shim does the HW mapping.
#
# Why each adaptation is needed (see contrib/jellyfin/README.md for the full analysis):
#   1. NVMPI rejects -crf / -x264opts / -sc_threshold        -> stripped
#   2. NVMPI maps presets to only ultrafast/fast/medium/slow -> remapped
#   3. NVMPI ignores -b:v unless paired; Jellyfin uses -maxrate -> copied -maxrate into -b:v
#   4. NVMPI advertises H.264 Level 5.1 by default, but Jellyfin's HLS playlist declares <=4.1,
#      so the browser's MSE rejects the segments -> level capped (h264=4.1 / hevc=4.1)
#   5. NVMPI ignores -force_key_frames and defaults to a 50-frame GOP, so HLS segment durations
#      stop matching the playlist's EXTINF (player stalls ~1.6s in) -> GOP forced to hls_time*fps
#
# Paths are overridable via env vars.
NVMPI="${NVMPI_FFMPEG:-/opt/ffmpeg-nvmpi/bin/ffmpeg}"          # ffmpeg built with --enable-nvmpi
PROBE="${JELLYFIN_FFPROBE:-/usr/lib/jellyfin-ffmpeg/ffprobe}"  # a real ffprobe (for input detection)
ORIG="${JELLYFIN_FFMPEG_ORIG:-/usr/lib/jellyfin-ffmpeg/ffmpeg.orig}"  # original jellyfin-ffmpeg
LOG="${NVMPI_WRAPPER_LOG:-/tmp/jf-nvmpi-wrapper.log}"

argstr=" $* "
if [[ "$argstr" != *" libx264 "* && "$argstr" != *" libx265 "* ]]; then
    exec "$ORIG" "$@"
fi

declare -A DECMAP=( [h264]=h264_nvmpi [hevc]=hevc_nvmpi [mpeg2video]=mpeg2_nvmpi [mpeg4]=mpeg4_nvmpi [vp8]=vp8_nvmpi [vp9]=vp9_nvmpi )
args=("$@"); n=${#args[@]}; i=0; skip=0
out=(); prepend=(); first_input_done=false
HLSTIME=3; FPS=30
while [ $i -lt $n ]; do
  a="${args[$i]}"
  if [ $skip -gt 0 ]; then skip=$((skip-1)); i=$((i+1)); continue; fi
  case "$a" in
    -crf*) skip=1; i=$((i+1)); continue ;;
    -x264opts*|-x265-params*) skip=1; i=$((i+1)); continue ;;
    -sc_threshold*) skip=1; i=$((i+1)); continue ;;
    -level*|-g) skip=1; i=$((i+1)); continue ;;
    -muxdelay|-muxpreload) skip=1; i=$((i+1)); continue ;;
    -hls_time) HLSTIME="${args[$((i+1))]}"; out+=("-hls_time" "$HLSTIME"); skip=1; i=$((i+1)); continue ;;
    -r) v="${args[$((i+1))]}"; $first_input_done && FPS="$v"; out+=("-r" "$v"); skip=1; i=$((i+1)); continue ;;
    -preset*)
        v="${args[$((i+1))]}"
        case "$v" in
          veryslow|slower|slow) v=slow ;; medium) v=medium ;;
          fast|veryfast) v=fast ;; superfast|ultrafast) v=ultrafast ;; *) v=medium ;;
        esac
        out+=("-preset" "$v"); skip=1; i=$((i+1)); continue ;;
    libx264) out+=("h264_nvmpi" "-level" "41"); i=$((i+1)); continue ;;
    libx265) out+=("hevc_nvmpi" "-level" "123"); i=$((i+1)); continue ;;
    -maxrate*) v="${args[$((i+1))]}"; out+=("-maxrate" "$v" "-b:v" "$v"); skip=1; i=$((i+1)); continue ;;
    -i)
        inp="${args[$((i+1))]}"
        if ! $first_input_done; then
          pf="${inp#file:}"
          vc=$("$PROBE" -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$pf" 2>/dev/null | head -1 | tr -d '\r')
          [ -n "${DECMAP[$vc]}" ] && prepend=("-c:v" "${DECMAP[$vc]}")
          fr=$("$PROBE" -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$pf" 2>/dev/null | head -1 | tr -d '\r')
          f=$(awk -F/ 'BEGIN{r=0}{if(NF==2 && $2+0>0)r=$1/$2; else if($1+0>0)r=$1}END{printf "%.4f", r}' <<<"$fr")
          awk "BEGIN{exit !($f>0)}" && FPS="$f"
          first_input_done=true
        fi
        out+=("-i" "$inp"); skip=1; i=$((i+1)); continue ;;
    *) out+=("$a"); i=$((i+1)); continue ;;
  esac
done

# Keyframe interval must match Jellyfin's HLS segment length, else EXTINF != actual segment duration.
GOP=$(awk -v h="$HLSTIME" -v f="$FPS" 'BEGIN{g=h*f; if(g<1)g=90; printf "%d", int(g+0.5)}')

# Insert GOP + zero mux preload just before the output muxer (-f).
final=(); inserted=false
for ((j=0;j<${#out[@]};j++)); do
  if ! $inserted && [ "${out[$j]}" = "-f" ]; then
    final+=( -g "$GOP" -muxdelay 0 -muxpreload 0 ); inserted=true
  fi
  final+=( "${out[$j]}" )
done
$inserted || final=( "${out[@]}" -g "$GOP" -muxdelay 0 -muxpreload 0 )

{ echo "---- $(date) gop=$GOP (hls=$HLSTIME fps=$FPS) ----"; echo "RUN: ${prepend[*]} ${final[*]}"; } >> "$LOG" 2>/dev/null
exec "$NVMPI" "${prepend[@]}" "${final[@]}"
