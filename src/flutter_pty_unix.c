#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <pthread.h>
#include <unistd.h>
#include <termios.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <signal.h>

#include "forkpty.h"
#include "flutter_pty.h"

#include "include/dart_api.h"
#include "include/dart_api_dl.h"
#include "include/dart_native_api.h"

/// Chunks of output that may be on their way to Dart, not yet taken there. The
/// terminal then fills up and the program in it waits, as it does for a screen
/// that is slow to draw.
#define OUTPUT_WINDOW 32

typedef struct PendingWrite
{
    struct PendingWrite *next;

    size_t length;

    char data[];

} PendingWrite;

/// Shared by the threads below and the Dart object: each holds it once, and the
/// last to let go closes the terminal and frees it (`release`).
typedef struct PtyHandle
{
    int ptm;

    int pid;

    pthread_mutex_t mutex;

    /// `window` opened, or `closed`.
    pthread_cond_t read_cond;

    /// Something was queued to write, or `closed`.
    pthread_cond_t write_cond;

    int users;

    /// The Dart object has let go: nobody takes the output any more, and
    /// nothing more is written.
    bool closed;

    /// How many more chunks may be sent before one is taken.
    int window;

    PendingWrite *first;

    PendingWrite *last;

    Dart_Port stdout_port;

    Dart_Port exit_port;

} PtyHandle;

char *error_message = NULL;

static void release(PtyHandle *handle)
{
    pthread_mutex_lock(&handle->mutex);
    bool last = --handle->users == 0;
    pthread_mutex_unlock(&handle->mutex);
    if (!last)
    {
        return;
    }

    close(handle->ptm);
    while (handle->first != NULL)
    {
        PendingWrite *next = handle->first->next;
        free(handle->first);
        handle->first = next;
    }
    pthread_cond_destroy(&handle->read_cond);
    pthread_cond_destroy(&handle->write_cond);
    pthread_mutex_destroy(&handle->mutex);
    free(handle);
}

/// Runs [body] on a thread of its own, which holds [handle].
static bool start_thread(PtyHandle *handle, void *(*body)(void *))
{
    pthread_mutex_lock(&handle->mutex);
    handle->users++;
    pthread_mutex_unlock(&handle->mutex);

    pthread_t thread;
    if (pthread_create(&thread, NULL, body, handle) != 0)
    {
        release(handle);
        return false;
    }
    // Nobody joins it: without this, what it leaves behind stays.
    pthread_detach(thread);
    return true;
}

static void *read_loop(void *arg)
{
    PtyHandle *handle = arg;

    char buffer[4096];

    while (1)
    {
        pthread_mutex_lock(&handle->mutex);
        while (handle->window == 0 && !handle->closed)
        {
            pthread_cond_wait(&handle->read_cond, &handle->mutex);
        }
        if (!handle->closed)
        {
            handle->window--;
        }
        pthread_mutex_unlock(&handle->mutex);

        ssize_t n;
        do
        {
            n = read(handle->ptm, buffer, sizeof(buffer));
        } while (n < 0 && errno == EINTR);

        // Every copy of the other end closed: end of file, or EIO on Linux.
        if (n <= 0)
        {
            break;
        }

        Dart_CObject result;
        result.type = Dart_CObject_kTypedData;
        result.value.as_typed_data.type = Dart_TypedData_kUint8;
        result.value.as_typed_data.length = n;
        result.value.as_typed_data.values = (uint8_t *)buffer;

        if (!Dart_PostCObject_DL(handle->stdout_port, &result))
        {
            // Its isolate is gone, and would never say it took this. Read on: a
            // program whose terminal is full waits for ever.
            pthread_mutex_lock(&handle->mutex);
            handle->closed = true;
            pthread_cond_broadcast(&handle->read_cond);
            pthread_cond_broadcast(&handle->write_cond);
            pthread_mutex_unlock(&handle->mutex);
        }
    }

    // End of output, posted after the last chunk on the same port so that it
    // arrives after it. The exit status comes from another thread and can
    // overtake what is still being read; the Dart side closes the output on
    // this, not on the exit, or a fast command's last output is dropped.
    Dart_CObject end;
    end.type = Dart_CObject_kNull;
    Dart_PostCObject_DL(handle->stdout_port, &end);

    release(handle);
    return NULL;
}

/// Writes what is queued, in order. A program that does not read its input
/// holds this thread up, and not the one that draws.
static void *write_loop(void *arg)
{
    PtyHandle *handle = arg;

    while (1)
    {
        pthread_mutex_lock(&handle->mutex);
        while (handle->first == NULL && !handle->closed)
        {
            pthread_cond_wait(&handle->write_cond, &handle->mutex);
        }
        if (handle->closed)
        {
            pthread_mutex_unlock(&handle->mutex);
            break;
        }
        PendingWrite *next = handle->first;
        handle->first = next->next;
        if (handle->first == NULL)
        {
            handle->last = NULL;
        }
        pthread_mutex_unlock(&handle->mutex);

        size_t written = 0;
        while (written < next->length)
        {
            ssize_t n = write(handle->ptm, next->data + written, next->length - written);
            if (n < 0 && errno == EINTR)
            {
                continue;
            }
            // Nobody is left to read it.
            if (n <= 0)
            {
                break;
            }
            written += n;
        }
        free(next);
    }

    release(handle);
    return NULL;
}

static void *wait_exit_thread(void *arg)
{
    PtyHandle *handle = arg;

    int status = 0;

    while (waitpid(handle->pid, &status, 0) < 0 && errno == EINTR)
    {
    }

    Dart_PostInteger_DL(handle->exit_port, WIFSIGNALED(status) ? -WTERMSIG(status) : WEXITSTATUS(status));

    release(handle);
    return NULL;
}

static void set_environment(char **environment)
{
    if (environment == NULL)
    {
        return;
    }

    while (*environment != NULL)
    {
        putenv(*environment);
        environment++;
    }
}

FFI_PLUGIN_EXPORT PtyHandle *pty_create(PtyOptions *options)
{
    struct winsize ws;

    ws.ws_row = options->rows;
    ws.ws_col = options->cols;

    int ptm;

    int pid = pty_forkpty(&ptm, NULL, NULL, &ws);

    if (pid < 0)
    {
        error_message = "pty_forkpty failed";
        perror("pty_forkpty");
        return NULL;
    }

    if (pid == 0)
    {
        set_environment(options->environment);

        if (options->working_directory != NULL && strlen(options->working_directory) > 0)
        {
            chdir(options->working_directory);
        }

        int ok = execvp(options->executable, options->arguments);

        if (ok < 0)
        {
            perror("execvp");
        }
        _exit(127);
    }

    PtyHandle *handle = calloc(1, sizeof(PtyHandle));
    if (handle == NULL)
    {
        error_message = "Failed to allocate pty handle";
        close(ptm);
        kill(pid, SIGKILL);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR)
        {
        }
        return NULL;
    }

    handle->ptm = ptm;
    handle->pid = pid;
    handle->users = 1;
    handle->window = OUTPUT_WINDOW;
    handle->stdout_port = options->stdout_port;
    handle->exit_port = options->exit_port;
    pthread_mutex_init(&handle->mutex, NULL);
    pthread_cond_init(&handle->read_cond, NULL);
    pthread_cond_init(&handle->write_cond, NULL);

    if (!start_thread(handle, wait_exit_thread))
    {
        error_message = "Failed to start a thread";
        kill(pid, SIGKILL);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR)
        {
        }
        pty_close(handle);
        return NULL;
    }

    if (!start_thread(handle, read_loop) || !start_thread(handle, write_loop))
    {
        error_message = "Failed to start a thread";
        kill(pid, SIGKILL);
        pty_close(handle);
        return NULL;
    }

    return handle;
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
    next->length = length;
    memcpy(next->data, buffer, length);

    pthread_mutex_lock(&handle->mutex);
    if (handle->closed)
    {
        pthread_mutex_unlock(&handle->mutex);
        free(next);
        return;
    }
    bool was_empty = handle->first == NULL;
    if (handle->last == NULL)
    {
        handle->first = next;
    }
    else
    {
        handle->last->next = next;
    }
    handle->last = next;
    if (was_empty)
    {
        pthread_cond_signal(&handle->write_cond);
    }
    pthread_mutex_unlock(&handle->mutex);
}

FFI_PLUGIN_EXPORT void pty_ack_read(PtyHandle *handle)
{
    pthread_mutex_lock(&handle->mutex);
    if (handle->window++ == 0)
    {
        pthread_cond_signal(&handle->read_cond);
    }
    pthread_mutex_unlock(&handle->mutex);
}

FFI_PLUGIN_EXPORT void pty_close(PtyHandle *handle)
{
    pthread_mutex_lock(&handle->mutex);
    handle->closed = true;
    pthread_cond_broadcast(&handle->read_cond);
    pthread_cond_broadcast(&handle->write_cond);
    pthread_mutex_unlock(&handle->mutex);

    release(handle);
}

FFI_PLUGIN_EXPORT int pty_resize(PtyHandle *handle, int rows, int cols)
{
    struct winsize ws;

    ws.ws_row = rows;
    ws.ws_col = cols;

    return ioctl(handle->ptm, TIOCSWINSZ, &ws);
}

FFI_PLUGIN_EXPORT int pty_getpid(PtyHandle *handle)
{
    return handle->pid;
}

FFI_PLUGIN_EXPORT char *pty_error(void)
{
    return error_message;
}
