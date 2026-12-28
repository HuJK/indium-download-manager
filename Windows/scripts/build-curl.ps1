# The Windows end of build-curl.sh: C:\indium\curl-src.tar becomes C:\indium\Vendor\windows-<cpu>.
# -Relink: with what was built before.
param([switch] $Relink)
. "$PSScriptRoot\env.ps1"
$ErrorActionPreference = 'Continue'
$env:Path = "$root\cmake\bin;$root\ninja;$root\nasm;$env:Path"
$src = "$root\curl-src"; $work = "$root\curl-build$mark"; $out = $vendor; $prefix = "$work\prefix"
if (-not $Relink -and (Test-Path $work)) { Remove-Item -Recurse -Force $work }
New-Item -ItemType Directory -Force $src, $work, $out, $prefix | Out-Null
& tar.exe -xf "$root\curl-src.tar" -C $src
if ($LASTEXITCODE -ne 0) { throw 'the sources could not be unpacked' }
$slashed = { param($path) $path.Replace('\', '/') }
$p = & $slashed $prefix; $s = & $slashed $src; $w = & $slashed $work
# Swift's clang: the changes to BoringSSL are not for Microsoft's compiler.
$common = @('-GNinja', '-DCMAKE_BUILD_TYPE=Release', '-DCMAKE_C_COMPILER=clang-cl', '-DCMAKE_CXX_COMPILER=clang-cl', "-DCMAKE_INSTALL_PREFIX=$p", '-DCMAKE_INSTALL_LIBDIR=lib',
    "-DCMAKE_PREFIX_PATH=$p", '-DBUILD_SHARED_LIBS=OFF', '-DBUILD_TESTING=OFF', '-DCMAKE_POLICY_DEFAULT_CMP0091=NEW', '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL', '-DCMAKE_POLICY_VERSION_MINIMUM=3.5')
if ($cpu -eq 'arm64') { $common += '-DCMAKE_SYSTEM_NAME=Windows', '-DCMAKE_SYSTEM_PROCESSOR=ARM64', '-DCMAKE_C_COMPILER_TARGET=arm64-pc-windows-msvc', '-DCMAKE_CXX_COMPILER_TARGET=arm64-pc-windows-msvc', '-DCMAKE_ASM_COMPILER_TARGET=arm64-pc-windows-msvc' }
# The libraries name their files in their messages: without the folders of this computer.
$map = "/Brepro /clang:-ffile-prefix-map=$s=src /clang:-ffile-prefix-map=$w=build -Wno-unused-command-line-argument"
function Build([string] $name, [string] $folder, [string[]] $targets, [string[]] $more) {
    $log = "$work\$name.log"
    & cmake.exe -S $folder -B "$work\$name" @common @more 2>&1 | ForEach-Object { "$_" } | Out-File $log -Encoding utf8
    if ($LASTEXITCODE -eq 0) { & cmake.exe --build "$work\$name" --target @targets 2>&1 | ForEach-Object { "$_" } | Out-File $log -Append -Encoding utf8 }
    if ($LASTEXITCODE -ne 0) {
        Get-Content $log | Select-String 'error|Error' | Select-Object -First 25 | ForEach-Object { "$_".Substring(0, [Math]::Min(300, "$_".Length)) }
        Get-Content $log -Tail 4
        "$name failed: $log"
        exit 1
    }
    "$name built"
}
Build zlib "$s/zlib" @('zlibstatic') @("-DCMAKE_C_FLAGS=$map", '-DZLIB_BUILD_SHARED=OFF', '-DZLIB_BUILD_TESTING=OFF')
$zlib = (Get-ChildItem "$work\zlib" -Filter '*.lib' | Select-Object -First 1).FullName
Copy-Item $zlib "$prefix\zlib.lib"; Copy-Item "$src\zlib\zlib.h" $prefix
Copy-Item $(if (Test-Path "$work\zlib\zconf.h") { "$work\zlib\zconf.h" } else { "$src\zlib\zconf.h" }) $prefix
Build brotli "$s/brotli" @('install') @("-DCMAKE_C_FLAGS=$map", '-DBROTLI_DISABLE_TESTS=ON', '-DBROTLI_DISABLE_TOOLS=ON', '-DBROTLI_BUILD_TOOLS=OFF')
Build zstd "$s/zstd/build/cmake" @('install') @("-DCMAKE_C_FLAGS=$map", '-DZSTD_BUILD_SHARED=OFF', '-DZSTD_BUILD_STATIC=ON', '-DZSTD_BUILD_PROGRAMS=OFF', '-DZSTD_BUILD_TESTS=OFF')
Build nghttp2 "$s/nghttp2" @('install') @("-DCMAKE_C_FLAGS=$map", '-DENABLE_LIB_ONLY=ON', '-DBUILD_STATIC_LIBS=ON', '-DENABLE_DOC=OFF', '-DCMAKE_DISABLE_FIND_PACKAGE_Libnghttp3=ON')
Build boringssl "$s/boringssl" @('ssl', 'crypto') @("-DCMAKE_C_FLAGS=$map", "-DCMAKE_CXX_FLAGS=$map /EHsc -Wno-macro-redefined")
$ssl = & $slashed (Get-ChildItem "$work\boringssl" -Recurse -Filter ssl.lib | Select-Object -First 1).FullName
$crypto = & $slashed (Get-ChildItem "$work\boringssl" -Recurse -Filter crypto.lib | Select-Object -First 1).FullName
$lib = @{}; foreach ($name in 'nghttp2', 'zstd', 'brotlidec', 'brotlicommon') {
    $lib[$name] = & $slashed (Get-ChildItem "$prefix\lib" -Filter "$name*.lib" | Select-Object -First 1).FullName
}
$off = 'DICT', 'FILE', 'FTP', 'GOPHER', 'IMAP', 'IPFS', 'LDAP', 'LDAPS', 'MQTT', 'POP3', 'RTSP', 'SMTP', 'TELNET', 'TFTP', 'WEBSOCKETS', 'NETRC' | ForEach-Object { "-DCURL_DISABLE_$_=ON" }
Build curl "$s/curl" @('libcurl_static') (@("-DCMAKE_C_FLAGS=$map /I$prefix\include /DNGHTTP2_STATICLIB /Dstrtok_r=strtok_s", '-DBUILD_STATIC_LIBS=ON', '-DBUILD_CURL_EXE=OFF') + $off + @(
    "-DCURL_IMPERSONATE_VERSION=$((Get-Content "$src\version.txt").Trim())",
    '-DCURL_USE_OPENSSL=ON', "-DOPENSSL_INCLUDE_DIR=$s/boringssl/include", "-DOPENSSL_SSL_LIBRARY=$ssl", "-DOPENSSL_CRYPTO_LIBRARY=$crypto",
    "-DSSL_EAY_RELEASE=$ssl", "-DLIB_EAY_RELEASE=$crypto", '-DOPENSSL_USE_STATIC_LIBS=ON',
    '-DHAVE_BORINGSSL=1', '-DHAVE_AWSLC=0', '-DHAVE_LIBRESSL=0', '-DHAVE_DES_ECB_ENCRYPT=1', '-DHAVE_SSL_SET0_WBIO=1', '-DHAVE_SSL_SET1_ECH_CONFIG_LIST=1', '-DHAVE_OPENSSL_SRP=0',
    '-Dssize_t=__int64', '-DENABLE_UNICODE=ON', '-DCURL_CA_NATIVE=ON', '-DUSE_ECH=ON', '-DUSE_WIN32_IDN=ON', '-DUSE_LIBIDN2=OFF', '-DUSE_NGHTTP2=ON', '-DUSE_NGTCP2=OFF', '-DCURL_BROTLI=ON', '-DCURL_ZSTD=ON', '-DCURL_ZLIB=ON',
    "-DZLIB_INCLUDE_DIR=$p", "-DZLIB_LIBRARY=$p/zlib.lib",
    "-DNGHTTP2_INCLUDE_DIR=$p/include", "-DNGHTTP2_LIBRARY=$($lib.nghttp2)", "-DZSTD_INCLUDE_DIR=$p/include", "-DZSTD_LIBRARY=$($lib.zstd)",
    "-DBROTLI_INCLUDE_DIR=$p/include", "-DBROTLIDEC_LIBRARY=$($lib.brotlidec)", "-DBROTLICOMMON_LIBRARY=$($lib.brotlicommon)",
    '-DENABLE_ARES=OFF', '-DENABLE_THREADED_RESOLVER=ON', '-DCURL_USE_PKGCONFIG=OFF', '-DCURL_USE_LIBPSL=OFF', '-DCURL_USE_LIBSSH2=OFF', '-DUSE_LIBRTMP=OFF',
    '-DCURL_CA_BUNDLE=none', '-DCURL_CA_PATH=none', '-DCURL_CA_FALLBACK=OFF', '-DBUILD_LIBCURL_DOCS=OFF', '-DBUILD_MISC_DOCS=OFF', '-DENABLE_CURL_MANUAL=OFF'))
$curl = (Get-ChildItem "$work\curl\lib" -Filter 'libcurl*.lib' | Select-Object -First 1).FullName
$has = & dumpbin.exe /nologo /linkermember:1 $curl | ForEach-Object { ("$_".Trim() -split '\s+')[-1] }
$names = Get-Content "$src\names.txt" | Where-Object { $has -ccontains $_ }
if ($names -cnotcontains 'curl_easy_impersonate') { "libcurl cannot take on a browser's fingerprint"; exit 1 }
[IO.File]::WriteAllLines("$work\indiumcurl.def", @('LIBRARY indiumcurl.dll', 'EXPORTS') + ($names | ForEach-Object { "    $_" }))
& link.exe /nologo /dll /machine:$cpu /release /opt:ref /opt:icf /brepro "/def:$work\indiumcurl.def" "/out:$out\indiumcurl.dll" "/implib:$out\indiumcurl.lib" "/wholearchive:$curl" $ssl $crypto `
    $lib.nghttp2 $lib.zstd $lib.brotlidec $lib.brotlicommon "$prefix\zlib.lib" ws2_32.lib crypt32.lib bcrypt.lib advapi32.lib iphlpapi.lib normaliz.lib secur32.lib 2>&1 | ForEach-Object { "$_" }
if ($LASTEXITCODE -ne 0) { exit 1 }
New-Item -ItemType Directory -Force "$out\include\indiumcurl" | Out-Null
Copy-Item "$src\curl\include\curl\*.h" "$out\include\indiumcurl"
'{0:N0} KB, {1} functions' -f ((Get-Item "$out\indiumcurl.dll").Length / 1KB), $names.Count
exit 0
