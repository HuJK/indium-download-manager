// libva, found when it is needed: FFmpeg is linked with this in its place, so that the app also begins where there is none.
// Only what FFmpeg calls is here (its configure and the linker say when something is missing). MIT, as libva.
#include <dlfcn.h>
#include <pthread.h>
#include <va/va.h>
#include <va/va_drm.h>
#include <va/va_str.h>

static void *library, *library_drm;

static void open_libraries(void) {
    library = dlopen("libva.so.2", RTLD_NOW | RTLD_LOCAL);
    if (library) library_drm = dlopen("libva-drm.so.2", RTLD_NOW | RTLD_LOCAL);
}

static void *find(const char *name) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, open_libraries);
    void *found = library ? dlsym(library, name) : NULL;
    return found || !library_drm ? found : dlsym(library_drm, name);
}

#define PASS(type, name, parameters, arguments, missing)                      \
    type name parameters {                                                    \
        static void *_Atomic there;                                           \
        void *call = there;                                                   \
        if (!call) there = call = find(#name);                                \
        return call ? ((type (*) parameters)call) arguments : missing;        \
    }
#define STATUS(name, parameters, arguments) PASS(VAStatus, name, parameters, arguments, VA_STATUS_ERROR_UNIMPLEMENTED)

#undef vaCreateSurfaces
PASS(VADisplay, vaGetDisplayDRM, (int fd), (fd), NULL)
STATUS(vaInitialize, (VADisplay d, int *major, int *minor), (d, major, minor))
STATUS(vaTerminate, (VADisplay d), (d))
STATUS(vaSetDriverName, (VADisplay d, char *name), (d, name))
PASS(VAMessageCallback, vaSetErrorCallback, (VADisplay d, VAMessageCallback callback, void *context), (d, callback, context), NULL)
PASS(VAMessageCallback, vaSetInfoCallback, (VADisplay d, VAMessageCallback callback, void *context), (d, callback, context), NULL)
PASS(const char *, vaErrorStr, (VAStatus status), (status), "there is no libva")
PASS(const char *, vaProfileStr, (VAProfile profile), (profile), "")
PASS(const char *, vaEntrypointStr, (VAEntrypoint entrypoint), (entrypoint), "")
PASS(const char *, vaQueryVendorString, (VADisplay d), (d), NULL)
PASS(int, vaMaxNumProfiles, (VADisplay d), (d), 0)
PASS(int, vaMaxNumEntrypoints, (VADisplay d), (d), 0)
PASS(int, vaMaxNumImageFormats, (VADisplay d), (d), 0)
STATUS(vaQueryConfigProfiles, (VADisplay d, VAProfile *list, int *count), (d, list, count))
STATUS(vaQueryConfigEntrypoints, (VADisplay d, VAProfile profile, VAEntrypoint *list, int *count), (d, profile, list, count))
STATUS(vaGetConfigAttributes, (VADisplay d, VAProfile profile, VAEntrypoint entrypoint, VAConfigAttrib *list, int count), (d, profile, entrypoint, list, count))
STATUS(vaCreateConfig, (VADisplay d, VAProfile profile, VAEntrypoint entrypoint, VAConfigAttrib *list, int count, VAConfigID *config), (d, profile, entrypoint, list, count, config))
STATUS(vaDestroyConfig, (VADisplay d, VAConfigID config), (d, config))
STATUS(vaQuerySurfaceAttributes, (VADisplay d, VAConfigID config, VASurfaceAttrib *list, unsigned int *count), (d, config, list, count))
STATUS(vaCreateSurfaces, (VADisplay d, unsigned int format, unsigned int width, unsigned int height, VASurfaceID *surfaces, unsigned int count, VASurfaceAttrib *list, unsigned int attributes),
       (d, format, width, height, surfaces, count, list, attributes))
STATUS(vaDestroySurfaces, (VADisplay d, VASurfaceID *surfaces, int count), (d, surfaces, count))
STATUS(vaSyncSurface, (VADisplay d, VASurfaceID surface), (d, surface))
STATUS(vaExportSurfaceHandle, (VADisplay d, VASurfaceID surface, uint32_t memory, uint32_t flags, void *descriptor), (d, surface, memory, flags, descriptor))
STATUS(vaCreateContext, (VADisplay d, VAConfigID config, int width, int height, int flag, VASurfaceID *targets, int count, VAContextID *context), (d, config, width, height, flag, targets, count, context))
STATUS(vaDestroyContext, (VADisplay d, VAContextID context), (d, context))
STATUS(vaBeginPicture, (VADisplay d, VAContextID context, VASurfaceID target), (d, context, target))
STATUS(vaRenderPicture, (VADisplay d, VAContextID context, VABufferID *buffers, int count), (d, context, buffers, count))
STATUS(vaEndPicture, (VADisplay d, VAContextID context), (d, context))
STATUS(vaCreateBuffer, (VADisplay d, VAContextID context, VABufferType type, unsigned int size, unsigned int count, void *data, VABufferID *buffer), (d, context, type, size, count, data, buffer))
STATUS(vaDestroyBuffer, (VADisplay d, VABufferID buffer), (d, buffer))
STATUS(vaMapBuffer, (VADisplay d, VABufferID buffer, void **memory), (d, buffer, memory))
STATUS(vaUnmapBuffer, (VADisplay d, VABufferID buffer), (d, buffer))
STATUS(vaSyncBuffer, (VADisplay d, VABufferID buffer, uint64_t timeout), (d, buffer, timeout))
STATUS(vaAcquireBufferHandle, (VADisplay d, VABufferID buffer, VABufferInfo *info), (d, buffer, info))
STATUS(vaReleaseBufferHandle, (VADisplay d, VABufferID buffer), (d, buffer))
STATUS(vaQueryImageFormats, (VADisplay d, VAImageFormat *list, int *count), (d, list, count))
STATUS(vaCreateImage, (VADisplay d, VAImageFormat *format, int width, int height, VAImage *image), (d, format, width, height, image))
STATUS(vaDeriveImage, (VADisplay d, VASurfaceID surface, VAImage *image), (d, surface, image))
STATUS(vaDestroyImage, (VADisplay d, VAImageID image), (d, image))
STATUS(vaGetImage, (VADisplay d, VASurfaceID surface, int x, int y, unsigned int width, unsigned int height, VAImageID image), (d, surface, x, y, width, height, image))
STATUS(vaPutImage, (VADisplay d, VASurfaceID surface, VAImageID image, int x, int y, unsigned int width, unsigned int height, int to_x, int to_y, unsigned int to_width, unsigned int to_height),
       (d, surface, image, x, y, width, height, to_x, to_y, to_width, to_height))

// It came with 2.21; what is before that has the one without flags.
PASS(VAStatus, vaMapBuffer2, (VADisplay d, VABufferID buffer, void **memory, uint32_t flags), (d, buffer, memory, flags), vaMapBuffer(d, buffer, memory))
