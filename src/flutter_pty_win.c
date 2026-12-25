#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <Windows.h>

#include "flutter_pty.h"

#include "include/dart_api.h"
#include "include/dart_api_dl.h"
#include "include/dart_native_api.h"

static LPWSTR utf8_to_wide(const char *str)
{
    if (str == NULL)
    {
        return NULL;
    }

    int len = MultiByteToWideChar(CP_UTF8, 0, str, -1, NULL, 0);
    if (len <= 0)
    {
        return NULL;
    }

    LPWSTR wide = (LPWSTR)malloc((size_t)len * sizeof(WCHAR));
    if (wide == NULL)
    {
        return NULL;
    }

    if (MultiByteToWideChar(CP_UTF8, 0, str, -1, wide, len) <= 0)
    {
        free(wide);
        return NULL;
    }

    return wide;
}

static BOOL arg_needs_quotes(const WCHAR *arg)
{
    if (arg[0] == 0)
    {
        return TRUE;
    }
    for (const WCHAR *p = arg; *p != 0; p++)
    {
        if (*p == L' ' || *p == L'\t' || *p == L'\n' || *p == L'\v' || *p == L'"')
        {
            return TRUE;
        }
    }
    return FALSE;
}

/* Computes wide-character length for a single Windows CreateProcessW argument
 * following CommandLineToArgvW quoting rules. */
static size_t quoted_arg_len(const WCHAR *arg)
{
    if (!arg_needs_quotes(arg))
    {
        return wcslen(arg);
    }

    size_t len = 2; // surrounding quotes
    size_t backslashes = 0;
    for (const WCHAR *p = arg; *p != 0; p++)
    {
        if (*p == L'\\')
        {
            backslashes++;
        }
        else if (*p == L'"')
        {
            len += backslashes * 2 + 2; // 2n backslashes + \"
            backslashes = 0;
        }
        else
        {
            len += backslashes + 1;
            backslashes = 0;
        }
    }
    len += backslashes * 2; // double trailing backslashes before closing quote
    return len;
}

static WCHAR *append_quoted_arg(WCHAR *dst, const WCHAR *arg)
{
    if (!arg_needs_quotes(arg))
    {
        size_t len = wcslen(arg);
        memcpy(dst, arg, len * sizeof(WCHAR));
        return dst + len;
    }

    *dst++ = L'"';
    size_t backslashes = 0;
    for (const WCHAR *p = arg; *p != 0; p++)
    {
        if (*p == L'\\')
        {
            backslashes++;
        }
        else if (*p == L'"')
        {
            for (size_t i = 0; i < backslashes * 2 + 1; i++)
            {
                *dst++ = L'\\';
            }
            *dst++ = L'"';
            backslashes = 0;
        }
        else
        {
            for (size_t i = 0; i < backslashes; i++)
            {
                *dst++ = L'\\';
            }
            backslashes = 0;
            *dst++ = *p;
        }
    }
    for (size_t i = 0; i < backslashes * 2; i++)
    {
        *dst++ = L'\\';
    }
    *dst++ = L'"';
    return dst;
}

static LPWSTR build_command(char *executable, char **arguments)
{
    // Dart builds POSIX-style argv where argv[0] == executable and extra
    // arguments start at argv[1]. Avoid duplicating executable on Windows.
    size_t arg_count = 0;
    char **extra_args = NULL;

    if (executable != NULL)
    {
        arg_count = 1;
        if (arguments != NULL && arguments[0] != NULL)
        {
            extra_args = &arguments[1];
        }
    }
    else if (arguments != NULL)
    {
        extra_args = arguments;
    }

    if (extra_args != NULL)
    {
        for (size_t i = 0; extra_args[i] != NULL; i++)
        {
            arg_count++;
        }
    }

    if (arg_count == 0)
    {
        LPWSTR empty = (LPWSTR)malloc(sizeof(WCHAR));
        if (empty != NULL)
        {
            empty[0] = 0;
        }
        return empty;
    }

    LPWSTR *wide_args = (LPWSTR *)calloc(arg_count, sizeof(LPWSTR));
    if (wide_args == NULL)
    {
        return NULL;
    }

    size_t idx = 0;
    if (executable != NULL)
    {
        wide_args[idx] = utf8_to_wide(executable);
        if (wide_args[idx] == NULL)
        {
            free(wide_args);
            return NULL;
        }
        idx++;
    }
    if (extra_args != NULL)
    {
        for (size_t i = 0; extra_args[i] != NULL; i++)
        {
            wide_args[idx] = utf8_to_wide(extra_args[i]);
            if (wide_args[idx] == NULL)
            {
                for (size_t j = 0; j < idx; j++)
                {
                    free(wide_args[j]);
                }
                free(wide_args);
                return NULL;
            }
            idx++;
        }
    }

    size_t total_len = 0;
    for (size_t i = 0; i < arg_count; i++)
    {
        if (i > 0)
        {
            total_len += 1; // space separator
        }
        total_len += quoted_arg_len(wide_args[i]);
    }

    LPWSTR command = (LPWSTR)malloc((total_len + 1) * sizeof(WCHAR));
    if (command != NULL)
    {
        WCHAR *cursor = command;
        for (size_t i = 0; i < arg_count; i++)
        {
            if (i > 0)
            {
                *cursor++ = L' ';
            }
            cursor = append_quoted_arg(cursor, wide_args[i]);
        }
        *cursor = 0;
    }

    for (size_t i = 0; i < arg_count; i++)
    {
        free(wide_args[i]);
    }
    free(wide_args);

    return command;
}

static LPWSTR build_environment(char **environment)
{
    size_t total_len = 0;
    size_t count = 0;

    if (environment != NULL)
    {
        while (environment[count] != NULL)
        {
            int len = MultiByteToWideChar(CP_UTF8, 0, environment[count], -1, NULL, 0);
            if (len > 0)
            {
                total_len += (size_t)len; // includes trailing NUL
            }
            count++;
        }
    }

    // Double-NUL terminated block (at least 2 WCHARs when empty).
    size_t alloc_len = (total_len == 0 ? 1 : total_len) + 1;
    LPWSTR environment_block = (LPWSTR)malloc(alloc_len * sizeof(WCHAR));
    if (environment_block == NULL)
    {
        return NULL;
    }

    WCHAR *cursor = environment_block;
    if (total_len == 0)
    {
        *cursor++ = 0;
    }
    else
    {
        for (size_t i = 0; i < count; i++)
        {
            int len = MultiByteToWideChar(CP_UTF8, 0, environment[i], -1, NULL, 0);
            if (len <= 0)
            {
                continue;
            }
            if (MultiByteToWideChar(CP_UTF8, 0, environment[i], -1, cursor, len) > 0)
            {
                cursor += len;
            }
        }
    }
    *cursor = 0;

    return environment_block;
}

static LPWSTR build_working_directory(char *working_directory)
{
    return utf8_to_wide(working_directory);
}

/// Chunks of output that may be on their way to Dart, not yet taken there. The
/// console then fills up and the program in it waits, as it does for a screen
/// that is slow to draw.
#define OUTPUT_WINDOW 32

typedef struct PendingWrite
{
    struct PendingWrite *next;

    DWORD length;

    char data[];

} PendingWrite;

/// Shared by the threads below and the Dart object: each holds it once, and the
/// last to let go frees it (`release`).
typedef struct PtyHandle
{
    HANDLE inputWriteSide;

    HANDLE outputReadSide;

    HANDLE process;

    /// NULL once the process has exited.
    HPCON hPty;

    /// Held while `hPty` is used or taken away, and for what is to be written.
    CRITICAL_SECTION lock;

    /// More to write, or `closed`.
    CONDITION_VARIABLE written;

    PendingWrite *first;

    PendingWrite *last;

    /// The Dart object has let go: nothing more is written.
    BOOL closed;

    DWORD dwProcessId;

    volatile LONG users;

    /// Nothing more is held back: the process has exited, or the Dart object
    /// has let go.
    volatile LONG draining;

    /// How many more chunks may be sent before one is taken.
    HANDLE window;

    Dart_Port stdout_port;

    Dart_Port exit_port;

} PtyHandle;

static void release(PtyHandle *handle)
{
    if (InterlockedDecrement(&handle->users) > 0)
    {
        return;
    }

    CloseHandle(handle->inputWriteSide);
    if (handle->outputReadSide != NULL)
    {
        CloseHandle(handle->outputReadSide);
    }
    CloseHandle(handle->process);
    CloseHandle(handle->window);
    while (handle->first != NULL)
    {
        PendingWrite *next = handle->first->next;
        free(handle->first);
        handle->first = next;
    }
    DeleteCriticalSection(&handle->lock);
    free(handle);
}

/// Lets the read thread go on to the end, whoever takes the output.
static void drain(PtyHandle *handle)
{
    InterlockedExchange(&handle->draining, 1);
    ReleaseSemaphore(handle->window, 1, NULL);
}

static DWORD WINAPI read_loop(LPVOID arg)
{
    PtyHandle *handle = (PtyHandle *)arg;

    char buffer[4096];

    while (1)
    {
        DWORD readlen = 0;

        if (!InterlockedCompareExchange(&handle->draining, 0, 0))
        {
            WaitForSingleObject(handle->window, INFINITE);
        }

        BOOL ok = ReadFile(handle->outputReadSide, buffer, sizeof(buffer), &readlen, NULL);

        if (!ok || readlen == 0)
        {
            break;
        }

        Dart_CObject result;
        result.type = Dart_CObject_kTypedData;
        result.value.as_typed_data.type = Dart_TypedData_kUint8;
        result.value.as_typed_data.length = readlen;
        result.value.as_typed_data.values = (uint8_t *)buffer;

        if (!Dart_PostCObject_DL(handle->stdout_port, &result))
        {
            // Its isolate is gone, and would never say it took this.
            drain(handle);
        }
    }

    // End of output, after the last chunk on the same port: see the Unix one.
    Dart_CObject end;
    end.type = Dart_CObject_kNull;
    Dart_PostCObject_DL(handle->stdout_port, &end);

    release(handle);
    return 0;
}

/// Writes what is queued, in order. The console may not take it before its
/// output is read, so never the thread that reads that: the Dart one.
static DWORD WINAPI write_loop(LPVOID arg)
{
    PtyHandle *handle = (PtyHandle *)arg;

    while (1)
    {
        EnterCriticalSection(&handle->lock);
        while (handle->first == NULL && !handle->closed)
        {
            SleepConditionVariableCS(&handle->written, &handle->lock, INFINITE);
        }
        if (handle->closed)
        {
            LeaveCriticalSection(&handle->lock);
            break;
        }
        PendingWrite *next = handle->first;
        handle->first = next->next;
        if (handle->first == NULL)
        {
            handle->last = NULL;
        }
        LeaveCriticalSection(&handle->lock);

        DWORD done = 0;
        while (done < next->length)
        {
            DWORD n = 0;
            // Fails once the console is closed: nobody is left to read it.
            if (!WriteFile(handle->inputWriteSide, next->data + done, next->length - done, &n, NULL) || n == 0)
            {
                break;
            }
            done += n;
        }
        free(next);
    }

    release(handle);
    return 0;
}

static DWORD WINAPI wait_exit_thread(LPVOID arg)
{
    PtyHandle *handle = (PtyHandle *)arg;

    DWORD exit_code = 0;

    WaitForSingleObject(handle->process, INFINITE);

    GetExitCodeProcess(handle->process, &exit_code);

    Dart_PostInteger_DL(handle->exit_port, exit_code);

    // The console outlives the process in it: closed, it writes what is left
    // and its host exits, which ends the output. It waits for that to be read
    // on versions before Windows 11 24H2, so the reader must not be held back.
    EnterCriticalSection(&handle->lock);
    HPCON console = handle->hPty;
    handle->hPty = NULL;
    LeaveCriticalSection(&handle->lock);
    drain(handle);
    ClosePseudoConsole(console);

    release(handle);
    return 0;
}

/// Runs [body] on a thread of its own, which holds [handle].
static BOOL start_thread(PtyHandle *handle, LPTHREAD_START_ROUTINE body)
{
    InterlockedIncrement(&handle->users);

    HANDLE thread = CreateThread(NULL, 0, body, handle, 0, NULL);

    if (thread == NULL)
    {
        InterlockedDecrement(&handle->users);
        return FALSE;
    }
    CloseHandle(thread);
    return TRUE;
}

char *error_message = NULL;

FFI_PLUGIN_EXPORT PtyHandle *pty_create(PtyOptions *options)
{
    HANDLE inputReadSide = NULL;
    HANDLE inputWriteSide = NULL;

    HANDLE outputReadSide = NULL;
    HANDLE outputWriteSide = NULL;

    HPCON hPty = NULL;
    STARTUPINFOEX startupInfo;
    ZeroMemory(&startupInfo, sizeof(startupInfo));
    BOOL attrListInitialized = FALSE;

    LPWSTR command = NULL;
    LPWSTR environment_block = NULL;
    LPWSTR working_directory = NULL;

    PROCESS_INFORMATION processInfo;
    ZeroMemory(&processInfo, sizeof(processInfo));

    HANDLE window = NULL;
    PtyHandle *pty = NULL;

    if (!CreatePipe(&inputReadSide, &inputWriteSide, NULL, 0))
    {
        error_message = "Failed to create input pipe";
        goto fail;
    }

    if (!CreatePipe(&outputReadSide, &outputWriteSide, NULL, 0))
    {
        error_message = "Failed to create output pipe";
        goto fail;
    }

    COORD size;

    size.X = options->cols;
    size.Y = options->rows;

    HRESULT result = CreatePseudoConsole(size, inputReadSide, outputWriteSide, 0, &hPty);

    if (FAILED(result))
    {
        error_message = "Failed to create pseudo console";
        goto fail;
    }

    // ConPTY duplicates the pipe ends it owns; close our copies now so they do
    // not leak on success and ReadFile(outputReadSide) sees EOF when the
    // pseudoconsole closes.
    CloseHandle(inputReadSide);
    inputReadSide = NULL;
    CloseHandle(outputWriteSide);
    outputWriteSide = NULL;

    startupInfo.StartupInfo.cb = sizeof(startupInfo);

    startupInfo.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startupInfo.StartupInfo.hStdInput = NULL;
    startupInfo.StartupInfo.hStdOutput = NULL;
    startupInfo.StartupInfo.hStdError = NULL;

    SIZE_T bytesRequired = 0;
    InitializeProcThreadAttributeList(NULL, 1, 0, &bytesRequired);
    startupInfo.lpAttributeList = (PPROC_THREAD_ATTRIBUTE_LIST)malloc(bytesRequired);
    if (startupInfo.lpAttributeList == NULL)
    {
        error_message = "Failed to allocate proc thread attribute list";
        goto fail;
    }

    BOOL ok = InitializeProcThreadAttributeList(startupInfo.lpAttributeList, 1, 0, &bytesRequired);

    if (!ok)
    {
        error_message = "Failed to initialize proc thread attribute list";
        goto fail;
    }
    attrListInitialized = TRUE;

    ok = UpdateProcThreadAttribute(startupInfo.lpAttributeList,
                                   0,
                                   PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                                   hPty,
                                   sizeof(hPty),
                                   NULL,
                                   NULL);

    if (!ok)
    {
        error_message = "Failed to update proc thread attribute list";
        goto fail;
    }

    command = build_command(options->executable, options->arguments);
    if (command == NULL)
    {
        error_message = "Failed to build command line";
        goto fail;
    }

    environment_block = build_environment(options->environment);

    working_directory = build_working_directory(options->working_directory);

    ok = CreateProcessW(NULL,
                        command,
                        NULL,
                        NULL,
                        FALSE,
                        EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
                        environment_block,
                        working_directory,
                        &startupInfo.StartupInfo,
                        &processInfo);

    free(command);
    command = NULL;

    if (environment_block != NULL)
    {
        free(environment_block);
        environment_block = NULL;
    }

    if (working_directory != NULL)
    {
        free(working_directory);
        working_directory = NULL;
    }

    if (!ok)
    {
        error_message = "Failed to create process";
        DWORD error = GetLastError();
        printf("error no: %d\n", error);
        goto fail;
    }

    DeleteProcThreadAttributeList(startupInfo.lpAttributeList);
    attrListInitialized = FALSE;
    free(startupInfo.lpAttributeList);
    startupInfo.lpAttributeList = NULL;

    CloseHandle(processInfo.hThread);
    processInfo.hThread = NULL;

    window = CreateSemaphore(
        NULL,              // default security attributes
        OUTPUT_WINDOW,     // initial count
        OUTPUT_WINDOW + 1, // maximum count: `drain` adds one
        NULL);
    if (window == NULL)
    {
        error_message = "Failed to create semaphore";
        goto fail;
    }

    pty = calloc(1, sizeof(PtyHandle));
    if (pty == NULL)
    {
        error_message = "Failed to allocate pty handle";
        goto fail;
    }

    pty->inputWriteSide = inputWriteSide;
    pty->outputReadSide = outputReadSide;
    pty->process = processInfo.hProcess;
    pty->hPty = hPty;
    pty->dwProcessId = processInfo.dwProcessId;
    pty->window = window;
    pty->users = 1;
    pty->stdout_port = options->stdout_port;
    pty->exit_port = options->exit_port;
    InitializeCriticalSection(&pty->lock);
    InitializeConditionVariable(&pty->written);

    if (!start_thread(pty, wait_exit_thread))
    {
        error_message = "Failed to start a thread";
        DeleteCriticalSection(&pty->lock);
        goto fail;
    }
    // The handle's from here: the thread above closes the console once the
    // process has exited.
    if (!start_thread(pty, read_loop))
    {
        error_message = "Failed to start a thread";
        TerminateProcess(processInfo.hProcess, 1);
        // Unread, it would hold up closing the console.
        CloseHandle(pty->outputReadSide);
        pty->outputReadSide = NULL;
        release(pty);
        return NULL;
    }

    if (!start_thread(pty, write_loop))
    {
        error_message = "Failed to start a thread";
        TerminateProcess(processInfo.hProcess, 1);
        pty_close(pty);
        return NULL;
    }

    return pty;

fail:
    if (command != NULL)
    {
        free(command);
    }
    if (environment_block != NULL)
    {
        free(environment_block);
    }
    if (working_directory != NULL)
    {
        free(working_directory);
    }
    if (attrListInitialized)
    {
        DeleteProcThreadAttributeList(startupInfo.lpAttributeList);
    }
    if (startupInfo.lpAttributeList != NULL)
    {
        free(startupInfo.lpAttributeList);
    }
    if (processInfo.hThread != NULL)
    {
        CloseHandle(processInfo.hThread);
    }
    if (processInfo.hProcess != NULL)
    {
        TerminateProcess(processInfo.hProcess, 1);
        CloseHandle(processInfo.hProcess);
    }
    if (window != NULL)
    {
        CloseHandle(window);
    }
    if (pty != NULL)
    {
        free(pty);
    }
    // Close `outputReadSide` before `ClosePseudoConsole`: on Windows versions
    // before Windows 11 24H2, `ClosePseudoConsole` can block if the output pipe
    // stays open and unread.
    if (outputReadSide != NULL)
    {
        CloseHandle(outputReadSide);
    }
    if (hPty != NULL)
    {
        ClosePseudoConsole(hPty);
    }
    if (inputReadSide != NULL)
    {
        CloseHandle(inputReadSide);
    }
    if (inputWriteSide != NULL)
    {
        CloseHandle(inputWriteSide);
    }
    if (outputWriteSide != NULL)
    {
        CloseHandle(outputWriteSide);
    }
    return NULL;
}

FFI_PLUGIN_EXPORT void pty_write(PtyHandle *handle, char *buffer, int length)
{
    if (length <= 0)
    {
        return;
    }

    PendingWrite *next = malloc(sizeof(PendingWrite) + length);
    if (next == NULL)
    {
        return;
    }
    next->next = NULL;
    next->length = (DWORD)length;
    memcpy(next->data, buffer, length);

    EnterCriticalSection(&handle->lock);
    if (handle->closed)
    {
        LeaveCriticalSection(&handle->lock);
        free(next);
        return;
    }
    if (handle->last == NULL)
    {
        handle->first = next;
    }
    else
    {
        handle->last->next = next;
    }
    handle->last = next;
    WakeConditionVariable(&handle->written);
    LeaveCriticalSection(&handle->lock);
}

FFI_PLUGIN_EXPORT void pty_ack_read(PtyHandle *handle)
{
    ReleaseSemaphore(handle->window, 1, NULL);
}

FFI_PLUGIN_EXPORT void pty_close(PtyHandle *handle)
{
    EnterCriticalSection(&handle->lock);
    handle->closed = TRUE;
    WakeAllConditionVariable(&handle->written);
    LeaveCriticalSection(&handle->lock);
    drain(handle);
    release(handle);
}

FFI_PLUGIN_EXPORT int pty_resize(PtyHandle *handle, int rows, int cols)
{
    COORD size;

    size.X = cols;
    size.Y = rows;

    EnterCriticalSection(&handle->lock);
    HRESULT result = handle->hPty == NULL ? E_HANDLE : ResizePseudoConsole(handle->hPty, size);
    LeaveCriticalSection(&handle->lock);

    return result;
}

FFI_PLUGIN_EXPORT int pty_getpid(PtyHandle *handle)
{
    return (int)handle->dwProcessId;
}

FFI_PLUGIN_EXPORT char *pty_error()
{
    return error_message;
}
