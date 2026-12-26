# Wrapper project used by scripts/build-libtorrent.sh: builds libtorrent-rasterbar (as a static
# library, options passed on the command line) and the C bridge against the same compile
# definitions, so the bridge and the library always agree on libtorrent's ABI settings.
cmake_minimum_required(VERSION 3.20)
project(ltbridge LANGUAGES C CXX)

set(LIBTORRENT_SOURCE_DIR "" CACHE PATH "libtorrent-rasterbar source tree")
if(NOT EXISTS "${LIBTORRENT_SOURCE_DIR}/CMakeLists.txt")
    message(FATAL_ERROR "LIBTORRENT_SOURCE_DIR does not point at libtorrent's sources")
endif()

add_subdirectory("${LIBTORRENT_SOURCE_DIR}" libtorrent EXCLUDE_FROM_ALL)

set(GATE "" CACHE PATH "Packages/NativeGate")
if(WIN32)
    set(OWN_GATE "${GATE}/gate_windows.cpp")
else()
    set(OWN_GATE "${GATE}/gate.cpp")
endif()
add_library(ltbridge STATIC ltbridge.cpp "${OWN_GATE}" ltbridge.h)
target_link_libraries(ltbridge PRIVATE torrent-rasterbar)
set_target_properties(ltbridge PROPERTIES
    CXX_VISIBILITY_PRESET hidden
    VISIBILITY_INLINES_HIDDEN ON)
