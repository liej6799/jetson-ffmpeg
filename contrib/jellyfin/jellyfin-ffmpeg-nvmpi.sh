#!/bin/bash
# Jellyfin -> nvmpi HW transcode shim (Jetson). HW decode (hevc/h264_nvmpi) + HW encode (h264_nvmpi).
# Requires the negative-PTS decoder fix in this build of nvmpi (else HW decode garbles timestamps).
# Adaptations: strip -crf/-x264opts/-sc_threshold; map presets; -maxrate->-b:v; cap H.264 level to 4.1
# (<= Jellyfin's declared CODECS); cap fps to MAXFPS so 1080p fits level 4.1 and halves load;
# force GOP = hls_time*fps so keyframes align with HLS segments.
NVMPI="${NVMPI_FFMPEG:-/opt/ffmpeg-nvmpi/bin/ffmpeg}"
PROBE="${JELLYFIN_FFPROBE:-/usr/lib/jellyfin-ffmpeg/ffprobe}"
ORIG="${JELLYFIN_FFMPEG_ORIG:-/usr/lib/jellyfin-ffmpeg/ffmpeg.orig}"
LOG="${NVMPI_WRAPPER_LOG:-/tmp/jf-nvmpi-wrapper.log}"
MAXFPS="${NVMPI_MAX_FPS:-30}"

argstr=" $* "
if [[ "$argstr" != *" libx264 "* && "$argstr" != *" libx265 "* ]]; then
    exec "$ORIG" "$@"
fi

declare -A DECMAP=( [h264]=h264_nvmpi [hevc]=hevc_nvmpi [mpeg2video]=mpeg2_nvmpi [mpeg4]=mpeg4_nvmpi [vp8]=vp8_nvmpi [vp9]=vp9_nvmpi )
args=("$@"); n=${#args[@]}; i=0; skip=0
out=(); prepend=(); first_input_done=false
HLSTIME=3; SRCFPS=30; OUTFPS=""
while [ $i -lt $n ]; do
  a="${args[$i]}"
  if [ $skip -gt 0 ]; then skip=$((skip-1)); i=$((i+1)); continue; fi
  case "$a" in
    -crf*) skip=1; i=$((i+1)); continue ;;
    -x264opts*|-x265-params*) skip=1; i=$((i+1)); continue ;;
    -sc_threshold*) skip=1; i=$((i+1)); continue ;;
    -level*|-g) skip=1; i=$((i+1)); continue ;;
    -muxdelay|-muxpreload) skip=1; i=$((i+1)); continue ;;
    -r) $first_input_done && OUTFPS="${args[$((i+1))]}"; skip=1; i=$((i+1)); continue ;;
    -hls_time) HLSTIME="${args[$((i+1))]}"; out+=("-hls_time" "$HLSTIME"); skip=1; i=$((i+1)); continue ;;
    -preset*)
        v="${args[$((i+1))]}"
        case "$v" in veryslow|slower|slow) v=slow;; medium) v=medium;; fast|veryfast) v=fast;; superfast|ultrafast) v=ultrafast;; *) v=medium;; esac
        out+=("-preset" "$v"); skip=1; i=$((i+1)); continue ;;
    libx264) out+=("h264_nvmpi" "-level" "41"); i=$((i+1)); continue ;;
    libx265) out+=("hevc_nvmpi" "-level" "123"); i=$((i+1)); continue ;;
    -maxrate*) v="${args[$((i+1))]}"; out+=("-maxrate" "$v" "-b:v" "$v"); skip=1; i=$((i+1)); continue ;;
    -i)
        inp="${args[$((i+1))]}"
        if ! $first_input_done; then
          pf="${inp#file:}"
          vc=$("$PROBE" -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$pf" 2>/dev/null|head -1|tr -d '\r')
          [ -n "${DECMAP[$vc]}" ] && prepend=("-c:v" "${DECMAP[$vc]}")
          fr=$("$PROBE" -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$pf" 2>/dev/null|head -1|tr -d '\r')
          f=$(awk -F/ 'BEGIN{r=0}{if(NF==2&&$2+0>0)r=$1/$2;else if($1+0>0)r=$1}END{printf "%.4f",r}' <<<"$fr")
          awk "BEGIN{exit !($f>0)}" && SRCFPS="$f"
          first_input_done=true
        fi
        out+=("-i" "$inp"); skip=1; i=$((i+1)); continue ;;
    *) out+=("$a"); i=$((i+1)); continue ;;
  esac
done

EFF="${OUTFPS:-$SRCFPS}"
TFPS=$(awk -v e="$EFF" -v m="$MAXFPS" 'BEGIN{printf "%.4f", (e>m? m : e)}')
GOP=$(awk -v h="$HLSTIME" -v f="$TFPS" 'BEGIN{g=h*f; if(g<1)g=90; printf "%d", int(g+0.5)}')

inj=( -r "$TFPS" -g "$GOP" -muxdelay 0 -muxpreload 0 )
final=(); inserted=false
for ((j=0;j<${#out[@]};j++)); do
  if ! $inserted && [ "${out[$j]}" = "-f" ]; then final+=( "${inj[@]}" ); inserted=true; fi
  final+=( "${out[$j]}" )
done
$inserted || final=( "${out[@]}" "${inj[@]}" )

{ echo "---- $(date) gop=$GOP fps=$TFPS dec=${prepend[*]:-sw} ----"; echo "RUN: ${prepend[*]} ${final[*]}"; } >> "$LOG" 2>/dev/null
exec "$NVMPI" "${prepend[@]}" "${final[@]}"
