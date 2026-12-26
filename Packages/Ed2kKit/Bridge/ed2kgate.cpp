// The framework's gate, under names of its own: the app has other libraries with one.
#ifdef _WIN32
#include "../../NativeGate/gate_replaces_windows.cpp"
#else
#include "../../NativeGate/gate_replaces.cpp"
#endif

#if defined(__linux__) && !defined(__ANDROID__) // (Android's is in gate_replaces.cpp.)
#include <sys/syscall.h>
// Rust's libraries also ask the system by number: what has nothing to do with files and connections goes on, the rest is not there.
HIDDEN long syscall(long number, ...) {
    long given[6];
    va_list list;
    va_start(list, number);
    for (long &one : given) one = va_arg(list, long);
    va_end(list);
    switch (number) {
    case SYS_futex: case SYS_getrandom: case SYS_gettid: case SYS_membarrier:
        return SYS(syscall)(number, given[0], given[1], given[2], given[3], given[4], given[5]);
    default:
        errno = ENOSYS;
        return -1;
    }
}
#endif

#ifdef _WIN32
#define EXPORT extern "C" __attribute__((used)) // (Windows/scripts/build-ed2k.sh has the list)
#else
#define EXPORT extern "C" __attribute__((visibility("default"), used))
#endif
EXPORT void edk_gate_set(indium_gate_hooks hooks) { indium_gate_set(hooks); }
EXPORT void edk_gate_allow_folder(char const *path) { indium_gate_allow_folder(path); }
EXPORT void edk_gate_resume(void) { indium_gate_resume(); }
