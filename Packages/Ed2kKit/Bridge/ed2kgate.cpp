// The framework's gate, under names of its own: the app has other libraries with one.
#include "../../NativeGate/gate_replaces.cpp"

#define EXPORT extern "C" __attribute__((visibility("default"), used))
EXPORT void edk_gate_set(indium_gate_hooks hooks) { indium_gate_set(hooks); }
EXPORT void edk_gate_allow_folder(char const *path) { indium_gate_allow_folder(path); }
EXPORT void edk_gate_resume(void) { indium_gate_resume(); }
