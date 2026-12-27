#include "CIndiumAndroid.h"
#include "files.h"

#include <android/log.h>
#include <android/looper.h>
#include <jni.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>

// Swift's (Bridge.swift).
extern char *indium_receive(const char *name, const char *json);

// libdispatch has these for run loops: the main queue's work is announced on a descriptor, and done where it is asked for.
extern int _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *unused);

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
static pthread_key_t attached;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static void detach(void *unused) {
    (void) unused;
    (*vm)->DetachCurrentThread(vm);
}
static void make_key(void) { pthread_key_create(&attached, detach); }

char *indium_call(const char *name, const char *json) {
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **) &env, JNI_VERSION_1_6) != JNI_OK) {
        if ((*vm)->AttachCurrentThreadAsDaemon(vm, &env, NULL) != JNI_OK)
            return NULL;
        pthread_once(&once, make_key);
        pthread_setspecific(attached, env);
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

void indium_log(int priority, const char *text) { __android_log_write(priority, "Indium", text); }

static int main_queue_has_work(int fd, int events, void *unused) {
    (void) events, (void) unused;
    eventfd_t count;
    eventfd_read(fd, &count);
    _dispatch_main_queue_callback_4CF(NULL);
    return 1;
}

// On Android's main thread, once: from now on it is Swift's main thread, too.
static void begin(JNIEnv *env, jclass type) {
    (void) env, (void) type;
    ALooper_addFd(ALooper_forThread(), _dispatch_get_main_queue_handle_4CF(), 0, ALOOPER_EVENT_INPUT, main_queue_has_work, NULL);
}

static jbyteArray receive(JNIEnv *env, jclass type, jbyteArray name, jbyteArray json) {
    (void) type;
    char *a = from_java(env, name), *b = from_java(env, json);
    char *answer = a != NULL && b != NULL ? indium_receive(a, b) : NULL;
    free(a);
    free(b);
    jbyteArray bytes = answer != NULL ? to_java(env, answer) : NULL;
    free(answer);
    return bytes;
}

JNIEXPORT jint JNI_OnLoad(JavaVM *machine, void *reserved) {
    (void) reserved;
    vm = machine;
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **) &env, JNI_VERSION_1_6) != JNI_OK)
        return JNI_ERR;
    jclass found = (*env)->FindClass(env, "org/hujk/indium/Core");
    if (found == NULL)
        return JNI_ERR;
    core = (*env)->NewGlobalRef(env, found);
    call = (*env)->GetStaticMethodID(env, core, "call", "([B[B)[B");
    const JNINativeMethod methods[] = {
        {"begin", "()V", (void *) begin},
        {"receive", "([B[B)[B", (void *) receive},
    };
    if (call == NULL || (*env)->RegisterNatives(env, core, methods, 2) != JNI_OK || !indium_files_begin(vm, env, "org/hujk/indium/Content"))
        return JNI_ERR;
    return JNI_VERSION_1_6;
}
