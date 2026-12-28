// What Packages/DMKit/Sources/CCrash writes down on Windows and what it has to leave alone, for both processors and without Swift
// (../scripts/crash.sh). crash.exe: ends itself in every way there is, each time in a process of its own, and looks at what was written.
#include "CCrash.h"

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>

// Code that is made while the program runs, and does not say how to get out of it. `direct` goes wrong itself, `calls` calls what it is
// given, `leaf` goes wrong and calls nobody: from there Windows finds the way.
#if defined(__aarch64__)
static const unsigned direct[] = {0xa9be7bfd, 0xaa1f03fe, 0xd28a0001, 0xf9000021, 0xa8c27bfd, 0xd65f03c0},
    calls[] = {0xa9be7bfd, 0xd63f0000, 0xa8c27bfd, 0xd65f03c0}, leaf[] = {0xd28a0001, 0xf9000021, 0xd65f03c0};
#define PC Pc
#define STORE 4
#else
static const unsigned char direct[] = {0x48, 0x83, 0xec, 0x28, 0x48, 0xc7, 0x04, 0x25, 0, 0x50, 0, 0, 1, 0, 0, 0, 0x48, 0x83, 0xc4, 0x28, 0xc3},
    calls[] = {0x48, 0x83, 0xec, 0x28, 0xff, 0xd1, 0x48, 0x83, 0xc4, 0x28, 0xc3}, leaf[] = {0x48, 0xc7, 0x04, 0x25, 0, 0x50, 0, 0, 1, 0, 0, 0, 0xc3};
#define PC Rip
#define STORE 12
#endif
typedef void (*made)(void (*)(void));

static made make(const void *code, size_t size) {
    void *place = VirtualAlloc(NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
    memcpy(place, code, size);
    FlushInstructionCache(GetCurrentProcess(), place, 4096);
    return (made) place;
}

#define APART static __declspec(noinline)
APART void fault(void) { *(volatile long long *) 0x5000 = 1; }
APART int deeper(volatile int n) {
    volatile char room[400];
    room[n % 400] = 1;
    return deeper(n + 1) + room[(n + 1) % 400];
}
APART void run_over(void) { deeper(0); }
APART void between(void) {
    volatile int after = 0;
    fault();
    after++;
}
APART void caught(void) { __try { fault(); } __except (EXCEPTION_EXECUTE_HANDLER) {} }
APART void caught_above(void) { __try { between(); } __except (EXCEPTION_EXECUTE_HANDLER) {} }
APART void caught_leaf(void) { __try { make(leaf, sizeof leaf)(NULL); } __except (EXCEPTION_EXECUTE_HANDLER) {} }
APART void thrown(void) { __try { RaiseException(0xe0000001, 0, 0, NULL); } __except (EXCEPTION_EXECUTE_HANDLER) {} }

// As WebAssembly's engine, the Linux environment and Java do it.
static LONG CALLBACK goes_on(EXCEPTION_POINTERS *what) {
    if (what->ExceptionRecord->ExceptionCode != EXCEPTION_ACCESS_VIOLATION)
        return EXCEPTION_CONTINUE_SEARCH;
    what->ContextRecord->PC += STORE;
    return EXCEPTION_CONTINUE_EXECUTION;
}

static const struct way { const char *name, *address; bool ends; } ways[] = {
    {"a fault", "0x5000", true}, {"made code", "0x5000", true}, {"a function made code calls", "0x5000", true}, {"made code jumps to nowhere", "0x0", true},
    {"made code uses up the stack", NULL, true}, {"made code gives up", "0x0", true}, {"made code that calls nobody", "0x5000", true},
    {"caught", NULL, false}, {"caught, and made code called it", NULL, false}, {"caught further up", NULL, false}, {"caught, from made code", NULL, false},
    {"thrown", NULL, false}, {"made code whose maker takes care", NULL, false},
};
#define WAYS (sizeof ways / sizeof *ways)

static DWORD WINAPI go(void *number) {
    indium_crash_label before;
    indium_crash_enter("wasm\tmarket/broken\t", &before);
    made code = make(direct, sizeof direct), caller = make(calls, sizeof calls);
    switch ((int) (INT_PTR) number) {
    case 0: fault(); break;
    case 1: code(NULL); break;
    case 2: caller(fault); break;
    case 3: caller(NULL); break;
    case 4: caller(run_over); break;
    case 5: caller(abort); break;
    case 6: make(leaf, sizeof leaf)(NULL); break;
    case 7: caught(); break;
    case 8: caller(caught); break;
    case 9: caller(caught_above); break;
    case 10: caught_leaf(); break;
    case 11: thrown(); break;
    case 12: AddVectoredExceptionHandler(1, goes_on); code(NULL); break;
    }
    return 0;
}

int main(int count, char **words) {
    char record[MAX_PATH + 32], line[2 * MAX_PATH + 64], text[4096], address[64];
    if (count == 3) {
        SetErrorMode(SEM_NOGPFAULTERRORBOX);
        if (indium_crash_begin(words[1], "about a test") != 0)
            return 9;
        // (Room for the stack to run over at once.)
        WaitForSingleObject(CreateThread(NULL, 1 << 20, go, (void *) (INT_PTR) atoi(words[2]), 0, NULL), INFINITE);
        return 0;
    }
    int wrong = 0;
    for (size_t i = 0; i < WAYS; i++) {
        snprintf(record, sizeof record, "%s-%d.txt", words[0], (int) i);
        snprintf(line, sizeof line, "\"%s\" \"%s\" %d", words[0], record, (int) i);
        STARTUPINFOA start = {.cb = sizeof start};
        PROCESS_INFORMATION child;
        DWORD code = 0;
        if (!CreateProcessA(NULL, line, NULL, NULL, FALSE, 0, NULL, NULL, &start, &child))
            return 9;
        bool over = WaitForSingleObject(child.hProcess, 20000) == WAIT_OBJECT_0;
        if (!over)
            TerminateProcess(child.hProcess, 9);
        GetExitCodeProcess(child.hProcess, &code);
        FILE *file = fopen(record, "rb");
        text[file != NULL ? fread(text, 1, sizeof text - 1, file) : 0] = 0;
        if (file != NULL)
            fclose(file);
        remove(record);
        snprintf(address, sizeof address, "\naddress %s\n", ways[i].address != NULL ? ways[i].address : "");
        bool named = strstr(text, "\nlabel wasm\tmarket/broken\t\n") != NULL && (ways[i].address == NULL || strstr(text, address) != NULL);
        bool right = over && (ways[i].ends ? code != 0 && named : code == 0 && text[0] == 0);
        wrong += !right;
        printf("%s %s: ended with %lx%s\n", right ? "ok   " : "WRONG", ways[i].name, code, text[0] == 0 ? ", nothing written" : named ? ", written down" : ", not as it was");
    }
    printf("%d of %d wrong\n", wrong, (int) WAYS);
    return wrong != 0;
}
