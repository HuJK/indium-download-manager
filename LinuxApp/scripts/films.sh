#!/usr/bin/env bash
# On the Linux build machine: makes films to download and to play, in $INDIUM_HOME/films, with the app's own FFmpeg (build-ffmpeg.sh).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
export LD_LIBRARY_PATH="$INDIUM_LIBRARIES"
rm -rf "$INDIUM_HOME/films"; mkdir -p "$INDIUM_HOME/films"; cd "$INDIUM_HOME/films"
cc -O1 -o "$TMPDIR/fftool" -I"$INDIUM_ROOT/Packages/DMMedia/Bridge" "$INDIUM_ROOT/LinuxApp/test/fftool.c" -L"$INDIUM_HOME/media/lib" -lindiumffmpeg
make() { "$TMPDIR/fftool" ffmpeg -v error -y "$@" 2>&1 | { grep -vE "^(Compiled|Detected|Available|In use|--)" || true; }; }
picture="testsrc2=size=1280x720:rate=25:duration=60"
printf '1\n00:00:01,000 --> 00:00:58,000\nthe words of the film\n' > words.srt
make -f lavfi -i "$picture" -f lavfi -i sine=duration=60 -f lavfi -i sine=frequency=880:duration=60 -map 0 -map 1 -map 2 -c:v h264 -b:v 3M -g 50 -c:a aac two.mp4
make -i two.mp4 -map 0:0 -map 0:1 -c copy -movflags +faststart front.mp4 &
make -i two.mp4 -map 0:0 -map 0:1 -c copy tail.mp4 &
make -i two.mp4 -i words.srt -map 0 -map 1 -c copy -c:s srt -metadata:s:a:0 language=eng -metadata:s:a:1 language=jpn -metadata:s:s:0 language=eng tracks.mkv &
make -i two.mp4 -map 0:0 -map 0:1 -c copy -f hls -hls_time 4 -hls_playlist_type vod live.m3u8 &
make -i two.mp4 -map 0:1 -c:a flac sound.flac &
wait
ls -la | awk 'NR > 1 {print $5, $9}' | grep -v 'live[0-9]'
