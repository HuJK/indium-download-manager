#ifndef INDIUM_FILES_H
#define INDIUM_FILES_H

#include <jni.h>
#include <stdbool.h>

// Before anything is picked. `name`: the class with `ask` and `folders` (Content.kt).
bool indium_files_begin(JavaVM *machine, JNIEnv *env, const char *name);

#endif
