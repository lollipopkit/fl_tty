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

typedef struct ReadLoopOptions
{
    HANDLE fd;

    Dart_Port port;

    HANDLE hMutex;

    BOOL ackRead;

} ReadLoopOptions;

static DWORD WINAPI read_loop(LPVOID arg)
{
    ReadLoopOptions *options = (ReadLoopOptions *)arg;

    char buffer[1024];

    while (1)
    {
        DWORD readlen = 0;

        if (options->ackRead)
        {
            WaitForSingleObject(options->hMutex, INFINITE);
        }

        BOOL ok = ReadFile(options->fd, buffer, sizeof(buffer), &readlen, NULL);

        if (!ok)
        {
            break;
        }

        if (readlen <= 0)
        {
            break;
        }

        Dart_CObject result;
        result.type = Dart_CObject_kTypedData;
        result.value.as_typed_data.type = Dart_TypedData_kUint8;
        result.value.as_typed_data.length = readlen;
        result.value.as_typed_data.values = (uint8_t *)buffer;

        Dart_PostCObject_DL(options->port, &result);
    }

    return 0;
}

static void start_read_thread(HANDLE fd, Dart_Port port, HANDLE mutex, BOOL ackRead)
{
    ReadLoopOptions *options = malloc(sizeof(ReadLoopOptions));

    options->fd = fd;
    options->port = port;
    options->hMutex = mutex;
    options->ackRead = ackRead;

    DWORD thread_id;

    HANDLE thread = CreateThread(NULL, 0, read_loop, options, 0, &thread_id);

    if (thread == NULL)
    {
        free(options);
    }
}

typedef struct WaitExitOptions
{
    HANDLE pid;

    Dart_Port port;

    HANDLE hMutex;
} WaitExitOptions;

static DWORD WINAPI wait_exit_thread(LPVOID arg)
{
    WaitExitOptions *options = (WaitExitOptions *)arg;

    DWORD exit_code = 0;

    WaitForSingleObject(options->pid, INFINITE);

    GetExitCodeProcess(options->pid, &exit_code);

    CloseHandle(options->pid);
    CloseHandle(options->hMutex);

    Dart_PostInteger_DL(options->port, exit_code);

    return 0;
}

static void start_wait_exit_thread(HANDLE pid, Dart_Port port, HANDLE mutex)
{
    WaitExitOptions *options = malloc(sizeof(WaitExitOptions));

    options->pid = pid;
    options->port = port;
    options->hMutex = mutex;

    DWORD thread_id;

    HANDLE thread = CreateThread(NULL, 0, wait_exit_thread, options, 0, &thread_id);

    if (thread == NULL)
    {
        free(options);
    }
}

typedef struct PtyHandle
{
    PHANDLE inputWriteSide;

    PHANDLE outputReadSide;

    HPCON hPty;

    DWORD dwProcessId;

    BOOL ackRead;

    HANDLE hMutex;

} PtyHandle;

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

    HANDLE mutex = NULL;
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

    pty = malloc(sizeof(PtyHandle));
    if (pty == NULL)
    {
        error_message = "Failed to allocate pty handle";
        goto fail;
    }

    mutex = CreateSemaphore(
        NULL, // default security attributes
        1,    // initial count
        1,    // maximum count
        NULL);
    if (mutex == NULL)
    {
        error_message = "Failed to create semaphore";
        goto fail;
    }

    start_read_thread(outputReadSide, options->stdout_port, mutex, options->ackRead);

    start_wait_exit_thread(processInfo.hProcess, options->exit_port, mutex);

    pty->inputWriteSide = inputWriteSide;
    pty->outputReadSide = outputReadSide;
    pty->hPty = hPty;
    pty->dwProcessId = processInfo.dwProcessId;
    pty->ackRead = options->ackRead;
    pty->hMutex = mutex;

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
    if (mutex != NULL)
    {
        CloseHandle(mutex);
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
    DWORD bytesWritten;

    WriteFile(handle->inputWriteSide, buffer, length, &bytesWritten, NULL);

    FlushFileBuffers(handle->inputWriteSide);

    return;
}

FFI_PLUGIN_EXPORT void pty_ack_read(PtyHandle *handle)
{
    if (handle->ackRead)
    {
        ReleaseSemaphore(handle->hMutex, 1, NULL);
    }
}

FFI_PLUGIN_EXPORT int pty_resize(PtyHandle *handle, int rows, int cols)
{
    COORD size;

    size.X = cols;
    size.Y = rows;

    return ResizePseudoConsole(handle->hPty, size);
}

FFI_PLUGIN_EXPORT int pty_getpid(PtyHandle *handle)
{
    return (int)handle->dwProcessId;
}

FFI_PLUGIN_EXPORT char *pty_error()
{
    return error_message;
}
