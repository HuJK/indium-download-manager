// stacks.exe PID: where every thread of a program is, for a test that does not come to its end (scripts/test.ps1). Each thread is stopped for a
// moment only. Names are of what the libraries give out, or of their .pdb. Where code was made at run time the way on is not known: then come
// the places in libraries that lie on the stack, some of which may be left from before.
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <dbghelp.h>
#include <psapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <tlhelp32.h>
#include <winternl.h>

static HANDLE process;

static BOOL say(DWORD64 at, const char *mark) {
    char room[sizeof(SYMBOL_INFO) + 256] = {0};
    SYMBOL_INFO *symbol = (SYMBOL_INFO *) room;
    IMAGEHLP_MODULE64 module = {.SizeOfStruct = sizeof module};
    DWORD64 more = 0;
    symbol->SizeOfStruct = sizeof *symbol;
    symbol->MaxNameLen = 255;
    if (!SymGetModuleInfo64(process, at, &module)) {
        if (*mark == ' ')
            printf("  %s%016llx (made at run time)\n", mark, at);
        return FALSE;
    }
    BOOL is_named = SymFromAddr(process, at, &more, symbol);
    printf("  %s%s+0x%llx %s+0x%llx\n", mark, module.ModuleName, at - module.BaseOfImage, is_named ? symbol->Name : "", is_named ? more : 0);
    return TRUE;
}

int main(int count, char **words) {
    DWORD id = count == 2 ? (DWORD) atoi(words[1]) : 0;
    process = OpenProcess(PROCESS_VM_READ | PROCESS_QUERY_INFORMATION, FALSE, id);
    if (process == NULL)
        return printf("stacks: %lu cannot be opened (%lu)\n", id, GetLastError()), 1;
    SymSetOptions(SYMOPT_UNDNAME | SYMOPT_DEFERRED_LOADS | SYMOPT_FAIL_CRITICAL_ERRORS);
    SymInitialize(process, NULL, TRUE);
    HANDLE all = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
    THREADENTRY32 one = {.dwSize = sizeof one};
    for (BOOL is = Thread32First(all, &one); is; is = Thread32Next(all, &one)) {
        if (one.th32OwnerProcessID != id)
            continue;
        HANDLE thread = OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_INFORMATION, FALSE, one.th32ThreadID);
        if (thread == NULL)
            continue;
        FILETIME began, ended, kernel, user;
        GetThreadTimes(thread, &began, &ended, &kernel, &user);
        PWSTR name = NULL;
        GetThreadDescription(thread, &name);
        printf("thread %lu %ls, %llu ms of work\n", one.th32ThreadID, name != NULL ? name : L"",
            ((((ULONGLONG) kernel.dwHighDateTime + user.dwHighDateTime) << 32) + kernel.dwLowDateTime + user.dwLowDateTime) / 10000);
        _Alignas(16) CONTEXT here = {.ContextFlags = CONTEXT_FULL};
        if (SuspendThread(thread) != (DWORD) -1) {
            if (GetThreadContext(thread, &here)) {
                STACKFRAME64 frame = {.AddrPC.Mode = AddrModeFlat, .AddrFrame.Mode = AddrModeFlat, .AddrStack.Mode = AddrModeFlat};
#ifdef __aarch64__
                DWORD kind = IMAGE_FILE_MACHINE_ARM64;
                DWORD64 stack = here.Sp;
                frame.AddrPC.Offset = here.Pc, frame.AddrFrame.Offset = here.Fp, frame.AddrStack.Offset = here.Sp;
#else
                DWORD kind = IMAGE_FILE_MACHINE_AMD64;
                DWORD64 stack = here.Rsp;
                frame.AddrPC.Offset = here.Rip, frame.AddrFrame.Offset = here.Rbp, frame.AddrStack.Offset = here.Rsp;
#endif
                BOOL is_lost = FALSE;
                for (int i = 0; i < 60 && !is_lost && StackWalk64(kind, process, thread, &frame, &here, NULL, SymFunctionTableAccess64, SymGetModuleBase64, NULL) && frame.AddrPC.Offset != 0; i++)
                    is_lost = !say(frame.AddrPC.Offset, "  ");
                static DWORD64 words_there[8192];
                SIZE_T got = 0;
                if (is_lost && (ReadProcessMemory(process, (void *) stack, words_there, sizeof words_there, &got) || ReadProcessMemory(process, (void *) stack, words_there, 4096 - stack % 4096, &got)))
                    for (SIZE_T i = 0, said = 0; i < got / 8 && said < 60; i++)
                        if (SymGetModuleBase64(process, words_there[i]) != 0)
                            said += say(words_there[i], "? ") ? 1 : 0;
            }
            ResumeThread(thread);
        }
        CloseHandle(thread);
    }
    return 0;
}
