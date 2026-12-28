#include "CIndiumDesktop.h"

#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <dlfcn.h>
#include <pthread.h>
#endif

// Swift's (Bridge.swift).
extern void indium_receive(const char *name, const char *json);
extern char *indium_text(const char *key);
extern void *indium_view(const char *page);
extern void indium_view_left(const char *page);
extern void indium_view_keys(const char *page, bool on);
extern void indium_view_cover(const char *page, bool whole, const float *holes, int count);
extern void *indium_view_still(const char *page, intptr_t *size);

static JavaVM *vm;
static jclass core;
static jmethodID call;

// As bytes: JNI's own strings are not UTF-8 beyond the BMP.
static jbyteArray to_java(JNIEnv *env, const char *text) {
    jsize length = (jsize) strlen(text);
    jbyteArray bytes = (*env)->NewByteArray(env, length);
    if (bytes != NULL)
        (*env)->SetByteArrayRegion(env, bytes, 0, length, (const jbyte *) text);
    return bytes;
}

static char *from_java(JNIEnv *env, jbyteArray bytes) {
    if (bytes == NULL)
        return NULL;
    jsize length = (*env)->GetArrayLength(env, bytes);
    char *text = malloc((size_t) length + 1);
    if (text == NULL)
        return NULL;
    (*env)->GetByteArrayRegion(env, bytes, 0, length, (jbyte *) text);
    text[length] = 0;
    return text;
}

// Java knows a thread of Swift's from its first call until it ends.
#ifdef _WIN32
static DWORD attached = FLS_OUT_OF_INDEXES;
static void WINAPI detach(void *env) {
    if (env != NULL && vm != NULL)
        (*vm)->DetachCurrentThread(vm);
}
static void remember(JNIEnv *env) { FlsSetValue(attached, env); }
static void prepare(void) { attached = FlsAlloc(detach); }
#else
static pthread_key_t attached;
static void detach(void *env) {
    (void) env;
    if (vm != NULL)
        (*vm)->DetachCurrentThread(vm);
}
static void remember(JNIEnv *env) { pthread_setspecific(attached, env); }
static void prepare(void) { pthread_key_create(&attached, detach); }
#endif

char *indium_call(const char *name, const char *json) {
    JNIEnv *env = NULL;
    if (vm == NULL || call == NULL)
        return NULL;
    if ((*vm)->GetEnv(vm, (void **) &env, JNI_VERSION_10) != JNI_OK) {
        if ((*vm)->AttachCurrentThreadAsDaemon(vm, (void **) &env, NULL) != JNI_OK)
            return NULL;
        remember(env);
    }
    char *answer = NULL;
    if ((*env)->PushLocalFrame(env, 8) != 0) {
        (*env)->ExceptionClear(env);
        return NULL;
    }
    jbyteArray a = to_java(env, name), b = to_java(env, json);
    if (a != NULL && b != NULL)
        answer = from_java(env, (*env)->CallStaticObjectMethod(env, core, call, a, b));
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        free(answer);
        answer = NULL;
    }
    (*env)->PopLocalFrame(env, NULL);
    return answer;
}

static void JNICALL receive(JNIEnv *env, jclass type, jbyteArray name, jbyteArray json) {
    (void) type;
    char *a = from_java(env, name), *b = from_java(env, json);
    if (a != NULL && b != NULL)
        indium_receive(a, b);
    free(a);
    free(b);
}

static jbyteArray JNICALL text(JNIEnv *env, jclass type, jbyteArray key) {
    (void) type;
    char *a = from_java(env, key), *found = a != NULL ? indium_text(a) : NULL;
    jbyteArray bytes = found != NULL ? to_java(env, found) : NULL;
    free(a);
    free(found);
    return bytes;
}

static jlong JNICALL view(JNIEnv *env, jclass type, jbyteArray page) {
    (void) type;
    char *a = from_java(env, page);
    void *found = a != NULL ? indium_view(a) : NULL;
    free(a);
    return (jlong) (intptr_t) found;
}

static void JNICALL view_left(JNIEnv *env, jclass type, jbyteArray page) {
    (void) type;
    char *a = from_java(env, page);
    if (a != NULL)
        indium_view_left(a);
    free(a);
}

static void JNICALL view_cover(JNIEnv *env, jclass type, jbyteArray page, jboolean whole, jfloatArray holes) {
    (void) type;
    char *a = from_java(env, page);
    jfloat *places = (*env)->GetFloatArrayElements(env, holes, NULL);
    if (a != NULL && places != NULL)
        indium_view_cover(a, whole, places, (*env)->GetArrayLength(env, holes));
    if (places != NULL)
        (*env)->ReleaseFloatArrayElements(env, holes, places, JNI_ABORT);
    free(a);
}

static void JNICALL view_keys(JNIEnv *env, jclass type, jbyteArray page, jboolean on) {
    (void) type;
    char *a = from_java(env, page);
    if (a != NULL)
        indium_view_keys(a, on);
    free(a);
}

static jbyteArray JNICALL view_still(JNIEnv *env, jclass type, jbyteArray page) {
    (void) type;
    char *a = from_java(env, page);
    intptr_t size = 0;
    void *picture = a != NULL ? indium_view_still(a, &size) : NULL;
    jbyteArray bytes = picture != NULL ? (*env)->NewByteArray(env, (jsize) size) : NULL;
    if (bytes != NULL)
        (*env)->SetByteArrayRegion(env, bytes, 0, (jsize) size, picture);
    free(picture);
    free(a);
    return bytes;
}

typedef jint(JNICALL *Create)(JavaVM **, void **, void *);

static Create load(const char *library) {
#ifdef _WIN32
    wchar_t path[32768];
    if (MultiByteToWideChar(CP_UTF8, 0, library, -1, path, 32768) == 0)
        return NULL;
    // Its neighbours are found next to it.
    HMODULE module = LoadLibraryExW(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    return module != NULL ? (Create) (void *) GetProcAddress(module, "JNI_CreateJavaVM") : NULL;
#else
    void *module = dlopen(library, RTLD_NOW | RTLD_GLOBAL);
    return module != NULL ? (Create) dlsym(module, "JNI_CreateJavaVM") : NULL;
#endif
}

static char *failure(JNIEnv *env, const char *what) {
    if (env != NULL && (*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
    }
    char *copy = malloc(strlen(what) + 1);
    return copy != NULL ? strcpy(copy, what) : NULL;
}

char *indium_java_run(const char *library, const char *const *options, int count, const char *main_class, void (*gives_up)(void)) {
    Create create = load(library);
    if (create == NULL)
        return failure(NULL, "Java is missing");
    prepare();
    JavaVMOption *list = calloc((size_t) count + 1, sizeof *list);
    if (list == NULL)
        return failure(NULL, "no memory");
    for (int i = 0; i < count; i++)
        list[i].optionString = (char *) options[i];
    if (gives_up != NULL)
        list[count++] = (JavaVMOption) {"abort", (void *) gives_up};
    JavaVMInitArgs arguments = {.version = JNI_VERSION_10, .nOptions = count, .options = list, .ignoreUnrecognized = JNI_FALSE};
    JavaVM *made = NULL;
    JNIEnv *env = NULL;
    jint code = create(&made, (void **) &env, &arguments);
    free(list);
    if (code != JNI_OK)
        return failure(NULL, "Java does not start");

    jclass found = (*env)->FindClass(env, "org/hujk/indium/Core");
    const JNINativeMethod methods[] = {
        {"receive", "([B[B)V", (void *) receive},
        {"text", "([B)[B", (void *) text},
        {"view", "([B)J", (void *) view},
        {"viewLeft", "([B)V", (void *) view_left},
        {"viewCover", "([BZ[F)V", (void *) view_cover},
        {"viewKeys", "([BZ)V", (void *) view_keys},
        {"viewStill", "([B)[B", (void *) view_still},
    };
    if (found == NULL || (*env)->RegisterNatives(env, found, methods, sizeof methods / sizeof *methods) != JNI_OK)
        return failure(env, "the screens are missing");
    core = (*env)->NewGlobalRef(env, found);
    jmethodID method = (*env)->GetStaticMethodID(env, core, "call", "([B[B)[B");
    jclass program = (*env)->FindClass(env, main_class);
    jmethodID start = program != NULL ? (*env)->GetStaticMethodID(env, program, "main", "([Ljava/lang/String;)V") : NULL;
    jobjectArray words = (*env)->NewObjectArray(env, 0, (*env)->FindClass(env, "java/lang/String"), NULL);
    if (method == NULL || start == NULL || words == NULL)
        return failure(env, "the screens are missing");
    vm = made;
    call = method;
    (*env)->CallStaticVoidMethod(env, program, start, words);
    if ((*env)->ExceptionCheck(env))
        return failure(env, "the screens ended with an error");
    return NULL;
}
