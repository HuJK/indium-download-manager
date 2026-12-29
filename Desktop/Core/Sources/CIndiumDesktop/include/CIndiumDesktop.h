#ifndef INDIUM_DESKTOP_H
#define INDIUM_DESKTOP_H

#include <stdbool.h>
#include <stddef.h>

// Texts are UTF-8. What is returned as `char *` is the caller's to free.

/// Starts Java from its library (jvm.dll, libjvm.so) and runs `main` of a class, on this thread; returns when it is over. Null: it went
/// well. Else why not. `gives_up` (or NULL) is called when Java found something wrong and is about to end the program; `listens` (or NULL) when it
/// has begun to listen for faults (only where it listens for those of the whole process: Windows on arm64).
char *indium_java_run(const char *library, const char *const *options, int count, const char *main_class, void (*gives_up)(void), void (*listens)(void));

#ifdef _WIN32
/// Has the window library (nucleus_tao.dll) know which of Ctrl, Shift and Alt were down when a key was pressed. Before Java uses it. False: it is another.
bool indium_window_keys(const char *library);
#endif

/// Asks the screens (`Core.call` in Kotlin), from any thread. Null: no answer.
char *indium_call(const char *name, const char *json);

#if defined(_WIN32) || defined(__linux__)
/// Opens a file, a folder or an address with what the user has for it.
bool indium_open(const char *what);
/// The Explorer (or the file manager), with these files picked; all are in one folder.
bool indium_reveal(const char *const *files, int count);
/// The system's window to pick files ("*.a;*.b"), or, without endings, a folder; waits for the user. Not on the main thread. Null: nothing
/// was picked. Else the paths, each on a line.
char *indium_pick(const char *start, const char *endings);
bool indium_copy(const char *text, const char *html);
/// The user's folder for downloads.
char *indium_downloads_folder(void);
/// The media type the system has for a file name's ending (".mp4").
char *indium_media_type(const char *ending);
/// The proxy the user set for the system, for this address: "host:port", an address of its own ("socks5h://..."), or "" for none.
char *indium_system_proxy(const char *url);
/// The languages the user reads, best first, with commas between them.
char *indium_languages(void);
/// The computer does not fall asleep by itself while this is on. Always from the same thread.
void indium_stay_awake(bool on);
/// Called, on a thread of the system's, when the computer was asleep.
void indium_on_wake(void (*woke)(void));
/// Encrypts or decrypts with a key only this user has on this computer.
void *indium_protect(const void *data, size_t size, bool decrypt, size_t *made);
/// Something went wrong before there was a window.
void indium_complain(const char *text);

/// Whether no other one with this name runs. Else that one is given what this one was to open, and comes to the front.
bool indium_first(const char *name, const char *const *what, int count);
/// From now on: `open` is told what another start of the program was to open ("": nothing, only to come to the front), `tap` which
/// notification the user clicked. On a thread of its own.
void indium_listen(void (*open)(const char *what), void (*tap)(const char *id));
/// A notification of the system's.
void indium_notify(const char *title, const char *text, const char *id);
/// On the taskbar's button of the main window. `percent`: -1: nothing runs. `waits`: the user is needed.
void indium_progress(int percent, bool waits);
/// The app's window with this title comes to the front.
void indium_front(const char *title);
#ifdef _WIN32
/// Ends the program at once.
void indium_end(int code);
#endif
#endif

#endif
