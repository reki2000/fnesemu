/* What silica/gpu cannot do itself: the language has no threads yet, and its
 * functions cannot take the structs that the callbacks of webgpu.h pass by
 * value. FSC_GPU is not set for a target without wgpu-native. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
typedef struct Monitor {
    CRITICAL_SECTION lock;
    CONDITION_VARIABLE changed;
    HANDLE thread;
    void (*body)(uint8_t *);
    uint8_t *arg;
} Monitor;

static DWORD WINAPI thread_main(LPVOID p) {
    Monitor *m = p;
    m->body(m->arg);
    return 0;
}
#else
#include <pthread.h>
typedef struct Monitor {
    pthread_mutex_t lock;
    pthread_cond_t changed;
    pthread_t thread;
    void (*body)(uint8_t *);
    uint8_t *arg;
} Monitor;

static void *thread_main(void *p) {
    Monitor *m = p;
    m->body(m->arg);
    return 0;
}
#endif

/* Makes a lock with a condition and a thread that runs `body`; null when it
 * cannot. */
uint8_t *fsc_monitor(size_t body, uint8_t *arg) {
    Monitor *m = calloc(1, sizeof *m);
    if (!m) return 0;
    m->body = (void (*)(uint8_t *))(uintptr_t)body;
    m->arg = arg;
#if defined(_WIN32)
    InitializeCriticalSection(&m->lock);
    InitializeConditionVariable(&m->changed);
#else
    pthread_mutex_init(&m->lock, 0);
    pthread_cond_init(&m->changed, 0);
#endif
    return (uint8_t *)m;
}

/* Starts the thread of the monitor. Returns 0 when it cannot. */
uint32_t fsc_monitor_start(uint8_t *p) {
    Monitor *m = (Monitor *)p;
#if defined(_WIN32)
    m->thread = CreateThread(0, 0, thread_main, m, 0, 0);
    return m->thread != 0;
#else
    return pthread_create(&m->thread, 0, thread_main, m) == 0;
#endif
}

/* Waits for the end of a started thread and frees the monitor. */
void fsc_monitor_end(uint8_t *p) {
    Monitor *m = (Monitor *)p;
#if defined(_WIN32)
    WaitForSingleObject(m->thread, INFINITE);
    CloseHandle(m->thread);
    DeleteCriticalSection(&m->lock);
#else
    pthread_join(m->thread, 0);
    pthread_cond_destroy(&m->changed);
    pthread_mutex_destroy(&m->lock);
#endif
    free(m);
}

void fsc_lock(uint8_t *p) {
#if defined(_WIN32)
    EnterCriticalSection(&((Monitor *)p)->lock);
#else
    pthread_mutex_lock(&((Monitor *)p)->lock);
#endif
}

void fsc_unlock(uint8_t *p) {
#if defined(_WIN32)
    LeaveCriticalSection(&((Monitor *)p)->lock);
#else
    pthread_mutex_unlock(&((Monitor *)p)->lock);
#endif
}

/* Waits for a signal with the lock given up. */
void fsc_wait(uint8_t *p) {
#if defined(_WIN32)
    SleepConditionVariableCS(&((Monitor *)p)->changed, &((Monitor *)p)->lock, INFINITE);
#else
    pthread_cond_wait(&((Monitor *)p)->changed, &((Monitor *)p)->lock);
#endif
}

void fsc_signal(uint8_t *p) {
#if defined(_WIN32)
    WakeAllConditionVariable(&((Monitor *)p)->changed);
#else
    pthread_cond_broadcast(&((Monitor *)p)->changed);
#endif
}

#if defined(FSC_GPU)
#include "webgpu/webgpu.h"

/* What a callback reports, as GpuEvent of silica/gpu/webgpu.slc. */
typedef struct {
    volatile uint32_t done;
    uint32_t failed;
    void *handle;
    char text[496];
} GpuEvent;

static void report(GpuEvent *e, int failed, WGPUStringView message) {
    /* the first failure stays */
    if (failed && !e->failed) {
        size_t n = message.data ? message.length : 0;
        if (n == WGPU_STRLEN) n = strlen(message.data);
        if (n >= sizeof e->text) n = sizeof e->text - 1;
        memcpy(e->text, message.data, n);
        e->text[n] = 0;
        e->failed = 1;
    }
    e->done = 1;
}

static void on_mapped(WGPUMapAsyncStatus status, WGPUStringView message, void *event, void *unused) {
    (void)unused;
    report(event, status != WGPUMapAsyncStatus_Success, message);
}

static void on_device(WGPURequestDeviceStatus status, WGPUDevice device, WGPUStringView message, void *event,
                      void *unused) {
    (void)unused;
    ((GpuEvent *)event)->handle = device;
    report(event, status != WGPURequestDeviceStatus_Success, message);
}

static void on_error(WGPUDevice const *device, WGPUErrorType type, WGPUStringView message, void *event, void *unused) {
    (void)device, (void)type, (void)unused;
    report(event, 1, message);
}

static void on_lost(WGPUDevice const *device, WGPUDeviceLostReason reason, WGPUStringView message, void *event,
                    void *unused) {
    (void)device, (void)unused;
    if (reason != WGPUDeviceLostReason_Destroyed) report(event, 1, message);
}

/* The callbacks: 0 of a mapping, 1 of the request of a device, 2 of an error
 * and 3 of a lost device. */
size_t fsc_gpu_callback(uint32_t n) {
    switch (n) {
        case 0: return (size_t)(uintptr_t)on_mapped;
        case 1: return (size_t)(uintptr_t)on_device;
        case 2: return (size_t)(uintptr_t)on_error;
        default: return (size_t)(uintptr_t)on_lost;
    }
}
#endif
