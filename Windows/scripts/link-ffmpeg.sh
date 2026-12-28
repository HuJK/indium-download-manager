# The last part of build-ffmpeg.sh, which reads it: FFmpeg's objects become indiumffmpeg.dll.

# Each call to the system that gate_replaces_windows.cpp has a function for goes there, whether it is made by name or by pointer.
sed -n 's/^REPLACES(\(.*\), \(.*\))$/\1 \2/p' "$gate/gate_replaces_windows.cpp" "$bridge/mediagate.cpp" | awk '{ print $1, $2; print "__imp_" $1, "__imp_" $2 }' > "$work/replaces.txt"

rm -rf "$work/link"; mkdir -p "$work/link"
libraries=()
for library in "$work"/ffmpeg/libav{device,filter,format,codec}/*.a "$work"/ffmpeg/libsw{scale,resample}/*.a "$work"/ffmpeg/libavutil/libavutil.a "$prefix"/lib/lib{vpx,opus,mp3lame,z}.a "$codecs"/prefix/lib/lib{dav1d,openh264,kvazaar}.a; do
    $tool-objcopy --redefine-syms="$work/replaces.txt" "$library" "$work/link/$(basename "$library")" &
    libraries+=("$work/link/$(basename "$library")")
done
wait

shared=() own=() copies=()
while IFS= read -r object; do shared+=("$object"); done < <(find "$work/ffmpeg/fftools" -name '*.o' ! -name 'ff*.o' ! -path '*/graph/*' ! -path '*/resources/*' ! -name '*queue.o' ! -name '*res.o')
while IFS= read -r object; do own+=("$object"); done < <(find "$work/ffmpeg/fftools" -name '*.o' ! -name 'ffprobe.o' \( -name 'ff*.o' -o -path '*/graph/*' -o -path '*/resources/*' -o -name '*queue.o' \))
number=0
# Two of ffmpeg, so that a quick job need not wait for a long one.
for copy in ffmpeg1 ffmpeg2 ffprobe; do
    number=$((number + 1))
    objects=("${own[@]}")
    [ "$copy" != ffprobe ] || objects=("$work/ffmpeg/fftools/ffprobe.o")
    # Its names become its own, and its variables get memory of their own (runs.cpp).
    if [ "$cpu" = x64 ]; then
        $tool-ld -r -o "$work/link/$copy.o" "${objects[@]}" "${shared[@]}"
        $tool-objcopy --redefine-syms="$work/replaces.txt" "$work/link/$copy.o"
        $tool-objcopy --keep-global-symbol=nobodys --rename-section ".data=.tool$number,alloc,load,data,contents" --rename-section ".bss=.tool$number,alloc,load,data,contents" "$work/link/$copy.o"
        # Whatever else can be written would stay as the run before left it.
        written="$($tool-objdump -h "$work/link/$copy.o" | awk '$1 ~ /^[0-9]+$/ { name = $2; size = $3; getline; if ($0 !~ /READONLY/ && $0 ~ /ALLOC/ && size !~ /^0+$/ && name !~ /^\.(tool|ctors|text|rdata|xdata|pdata)/) print name }' | sort -u)"
        [ -z "$written" ] || die "$copy has variables in $(echo $written)"
        copies+=("$work/link/$copy.o")
    else
        # LLVM's linker does not make one object of many: each object by itself, with the copy's name before each of its names. (The second
        # is clang's pointer to a variable of another file, one for all who ask for it by that name.)
        mkdir -p "$work/link/$copy"
        $tool-nm -g --defined-only "${objects[@]}" "${shared[@]}" 2> /dev/null | awk -v copy="$copy" 'NF == 3 && $3 !~ /^\.refptr\./ { print $3, copy "_" $3; print ".refptr." $3, ".refptr." copy "_" $3 }' | sort -u > "$work/link/$copy.txt"
        for object in "${objects[@]}" "${shared[@]}"; do
            mine="$work/link/$copy/$(echo "${object#"$work/ffmpeg/fftools/"}" | tr / _)"
            $tool-objcopy --redefine-syms="$work/link/$copy.txt" "$object" "$mine"
            $tool-objcopy --redefine-syms="$work/replaces.txt" "$mine"
            copies+=("$mine")
        done
        python3 -I "$(dirname "$0")/coffdata.py" ".tool$number" "$work/link/$copy"/*.o
    fi
done
for source in mediagate runs; do
    # shellcheck disable=SC2086
    $tool-g++ $flags -std=c++17 -Os -Wall -Wno-attributes -I"$src/ffmpeg" -I"$work/ffmpeg" -c "$bridge/$source.cpp" -o "$work/link/$source.o"
done
printf 'LIBRARY indiumffmpeg.dll\nEXPORTS\n    indium_media_run\n    indium_media_stop\n    indium_media_resume\n' > "$work/link/exports.def"
$tool-g++ -shared -static -s -Wl,--exclude-all-symbols -Wl,-Map,"$work/link/map.txt" -o "$out/indiumffmpeg.dll" "$work/link/exports.def" "$work/link/mediagate.o" "$work/link/runs.o" "${copies[@]}" \
    -Wl,--start-group "${libraries[@]}" -Wl,--end-group -lws2_32 -lbcrypt -lole32 -loleaut32 -luuid -lpsapi -luser32 -ladvapi32 -lshell32 -lntdll -lsecur32 $threads
import_library "$work/link/exports.def" "$out/indiumffmpeg.lib" indiumffmpeg.dll

# Nothing that opens, connects or starts something may be left in what is not ours.
around="$(for part in "${libraries[@]}" "${copies[@]}"; do $tool-nm -A -u "$part" 2> /dev/null; done | sed 's/.* U //' | sed 's/^__imp_//' | sort -u | grep -xE '_?w?_?(fopen|fopen64|_wfopen|freopen|_wfreopen|open|_open|_wopen|_sopen_s|_wsopen_s|_wsopen|_sopen|fopen_s|_wfopen_s|creat|_creat|tmpfile|mkdir|rmdir|unlink|remove|rename|_wremove|CreateFile[A2]?W?|DeleteFile[AW]|MoveFile(Ex|WithProgress)?[AW]|CopyFile(Ex)?[AW]|CreateDirectory(Ex)?[AW]|RemoveDirectory[AW]|CreateHardLink[AW]|CreateSymbolicLink[AW]|FindFirstFile(Ex)?[AW]|CreateNamedPipe[AW]|connect|accept|WSAConnect|WSASendTo|WSARecvFrom|sendto|recvfrom|getaddrinfo|GetAddrInfo(Ex)?[AW]|gethostbyname|CreateProcess[AW]|ShellExecute(Ex)?[AW]|WinExec|system|popen|_popen|_wpopen|_w?spawn.*|_w?exec.*|exit|_exit|abort_program|ExitProcess|TerminateProcess|signal|CreateThread|_beginthread|_beginthreadex|pthread_create)' || true)"
[ -z "$around" ] || die "calls that do not go through the app: $(echo $around)"
leaks="$(strings "$out"/indiumffmpeg.* | grep -F -e "$HOME" -e "$top" -e "$shared" | sort -u | head -5 || true)"
[ -z "$leaks" ] || die "paths of this computer are in it:
$leaks"
$tool-objdump -h "$out/indiumffmpeg.dll" | awk '$2 ~ /^\.tool/ { print $2, $3 }'
$tool-objdump -p "$out/indiumffmpeg.dll" | awk '/DLL Name/ { print $3 }' | grep -v api-ms-win-crt | sort | tr '\n' ' '; echo
ls -l "$out" | awk 'NR > 1 { print $5, $9 }'

# The devices are the other library's (build-platform.sh); it needs a list that Microsoft's linker reads.
if [ -f "$out/indium_media.dll" ]; then
    printf 'LIBRARY indium_media.dll\nEXPORTS\n    indium_media_video\n    indium_media_version\n' > "$work/link/devices.def"
    import_library "$work/link/devices.def" "$out/indium_media.lib" indium_media.dll
fi
