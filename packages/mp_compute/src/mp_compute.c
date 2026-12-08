// Compute programs on wgpu-native for dart:ffi. The shim owns the WebGPU
// objects: a device, and programs of one WGSL module with several entry
// points that share one bind group of buffers.
//
// One binding of a program may hold parameters: a uniform buffer that holds
// a block of [paramStride] bytes per dispatch of a run, bound with a dynamic
// offset, so that each dispatch sees its own block.
//
// A device has a worker thread that runs the writes, runs and prefetches
// that Dart submits without waiting, in the order of the calls. The calls
// copy their input into the queue and return. Every call to wgpu comes from
// the worker, or from the caller while the worker is idle: a call that waits
// or that creates or destroys objects first waits until the queue is empty.
// A device is used by one thread at a time. MPC_SYNC set in the environment
// runs everything on the caller, as does a device whose thread did not start.
#if defined(_WIN32)
#define _CRT_SECURE_NO_WARNINGS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if !defined(_WIN32)
#include <stdatomic.h>
#include <pthread.h>
#include <time.h>
#endif

#include "webgpu/webgpu.h"
#include "webgpu/wgpu.h"

#if defined(_WIN32)
#define EXPORT __declspec(dllexport)
#define strdup _strdup
#else
#define EXPORT __attribute__((visibility("default")))
#endif

#if defined(_WIN32)
typedef CRITICAL_SECTION MpcMutex;
typedef CONDITION_VARIABLE MpcCond;
typedef HANDLE MpcThread;
#define MUTEX_INIT(m) InitializeCriticalSection(m)
#define MUTEX_DESTROY(m) DeleteCriticalSection(m)
#define MUTEX_LOCK(m) EnterCriticalSection(m)
#define MUTEX_UNLOCK(m) LeaveCriticalSection(m)
#define COND_INIT(c) InitializeConditionVariable(c)
#define COND_DESTROY(c) ((void)0)
#define COND_WAIT(c, m) SleepConditionVariableCS(c, m, INFINITE)
#define COND_SIGNAL(c) WakeConditionVariable(c)
#define COND_BROADCAST(c) WakeAllConditionVariable(c)
#else
typedef pthread_mutex_t MpcMutex;
typedef pthread_cond_t MpcCond;
typedef pthread_t MpcThread;
#define MUTEX_INIT(m) pthread_mutex_init(m, NULL)
#define MUTEX_DESTROY(m) pthread_mutex_destroy(m)
#define MUTEX_LOCK(m) pthread_mutex_lock(m)
#define MUTEX_UNLOCK(m) pthread_mutex_unlock(m)
#define COND_INIT(c) pthread_cond_init(c, NULL)
#define COND_DESTROY(c) pthread_cond_destroy(c)
#define COND_WAIT(c, m) pthread_cond_wait(c, m)
#define COND_SIGNAL(c) pthread_cond_signal(c)
#define COND_BROADCAST(c) pthread_cond_broadcast(c)
#endif

#define MPC_STORAGE 0
#define MPC_READ_ONLY 1
#define MPC_PARAMS 2
#define MPC_MAX_BINDINGS 16
#define MPC_MAX_ENTRIES 32
// timestamps around the first dispatches of a run with MPC_PROFILE set
#define PROFILE_DISPATCHES 2048u
// the bytes of input that may wait in the queue; a call blocks above it
#define QUEUE_LIMIT (256ull << 20)
// the blocks of input that are kept for the next calls
#define BLOCK_CACHE 8
// the bytes that a queued call counts for at least
#define ITEM_COST 4096ull

// Frame counters are sampled without draining the worker. Worker events belong
// to the interval in which they are observed. Startup observations persist.
enum { SUBMITS, QUEUE_US, MAP_US, COPY_US, COPY_CALLS, COPY_BYTES = COPY_CALLS + MPC_MAX_BINDINGS,
       MODULE_US = COPY_BYTES + MPC_MAX_BINDINGS, BUFFERS_US, PIPELINE_US, POLL_US, CALLER_QUEUE_US, METRIC_COUNT };

static uint64_t micros(void) {
#if defined(_WIN32)
  LARGE_INTEGER counter, frequency;
  QueryPerformanceFrequency(&frequency);
  QueryPerformanceCounter(&counter);
  return counter.QuadPart / frequency.QuadPart * 1000000ull +
         counter.QuadPart % frequency.QuadPart * 1000000ull / frequency.QuadPart;
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
#endif
}

// Owned by the device and, after registration, its completion callback.
typedef struct FirstRun {
  MpcMutex mu;
  int owners;
  uint64_t start, elapsed;
} FirstRun;

static void release_first(FirstRun *f) {
  if (!f) return;
  MUTEX_LOCK(&f->mu);
  int last = --f->owners == 0;
  MUTEX_UNLOCK(&f->mu);
  if (last) {
    MUTEX_DESTROY(&f->mu);
    free(f);
  }
}

static void first_done(WGPUQueueWorkDoneStatus status, WGPUStringView message,
                       void *userdata1, void *userdata2) {
  FirstRun *f = userdata1;
  MUTEX_LOCK(&f->mu);
  if (status == WGPUQueueWorkDoneStatus_Success) f->elapsed = micros() - f->start;
  MUTEX_UNLOCK(&f->mu);
  release_first(f);
}

typedef struct MpcProgram MpcProgram;

// Memory for the input of a queued call; the data follows the header.
typedef struct Block {
  struct Block *next;
  size_t cap;
} Block;

enum { ITEM_WRITE, ITEM_RUN, ITEM_PREFETCH };

// A call in the queue.
typedef struct Item {
  struct Item *next;
  int kind;
  MpcProgram *p;
  uint32_t binding, count;
  uint64_t offset, bytes;
  // the bytes of input that the item holds in the queue
  uint64_t held, enqueuedUs;
  // the number of the call, in the order of the queue
  uint64_t seq;
  Block *data, *params;
} Item;

// A read that the worker does before the later calls of the queue.
typedef struct ReadRequest {
  MpcProgram *p;
  uint32_t binding;
  uint64_t offset, bytes;
  void *target;
  // the number of the last call that the read follows
  uint64_t after;
  int status, done;
  uint64_t requestedUs;
} ReadRequest;

// Immutable pipelines and their explicit layout, retained until eviction or
// close. Program buffers and readback state are never shared by cache hits.
typedef struct PipelineSet {
  struct PipelineSet *next;
  char *wgsl, *names[MPC_MAX_ENTRIES];
  uint32_t entryCount, bindingCount, paramStride, maxDispatches;
  uint32_t kinds[MPC_MAX_BINDINGS];
  uint64_t sizes[MPC_MAX_BINDINGS];
  WGPUBindGroupLayout layout;
  WGPUComputePipeline pipes[MPC_MAX_ENTRIES];
} PipelineSet;

typedef struct MpcDevice {
  WGPUInstance instance;
  WGPUAdapter adapter;
  WGPUDevice device;
  WGPUQueue queue;
  int profile;
#if defined(_WIN32)
  LONG metrics;
#else
  atomic_int metrics;
#endif
  uint64_t values[METRIC_COUNT];
  FirstRun *first;
  // The first error, which stays. Written under [mu] before the first byte.
  char error[1024];
  // the queue of the worker and what it shares with the callers
  MpcMutex mu;
  MpcCond work, done;
  MpcThread thread;
  int started, quit, busy;
  Item *head, *tail;
  uint64_t queued;
  // the last number given to a call, and the last call that is done
  uint64_t seq, completed;
  ReadRequest *request;
  Block *cache;
  int cached;
  PipelineSet *pipelines;
  uint32_t pipelineSets, pipelineCompilations;
} MpcDevice;

static void add_metric(MpcDevice *d, int slot, uint64_t n) {
  MUTEX_LOCK(&d->mu);
  d->values[slot] += n;
  MUTEX_UNLOCK(&d->mu);
}

static int metrics_enabled(MpcDevice *d) {
#if defined(_WIN32)
  return InterlockedCompareExchange(&d->metrics, 0, 0);
#else
  return atomic_load_explicit(&d->metrics, memory_order_relaxed);
#endif
}

EXPORT void mpc_set_metrics(MpcDevice *d, int32_t enabled) {
#if defined(_WIN32)
  InterlockedExchange(&d->metrics, enabled);
#else
  atomic_store_explicit(&d->metrics, enabled, memory_order_relaxed);
#endif
}

EXPORT void mpc_take_metrics(MpcDevice *d, uint64_t *out) {
  MUTEX_LOCK(&d->mu);
  memcpy(out, d->values, sizeof d->values);
  memset(d->values, 0, MODULE_US * sizeof *out);
  d->values[CALLER_QUEUE_US] = 0;
  MUTEX_UNLOCK(&d->mu);
  out[METRIC_COUNT] = 0;
  if (d->first) {
    MUTEX_LOCK(&d->first->mu);
    out[METRIC_COUNT] = d->first->elapsed;
    MUTEX_UNLOCK(&d->first->mu);
  }
}

struct MpcProgram {
  FirstRun *first;
  MpcDevice *d;
  uint32_t entryCount, bindingCount, paramBinding, paramStride, maxDispatches;
  char *names[MPC_MAX_ENTRIES];
  WGPUComputePipeline pipes[MPC_MAX_ENTRIES];
  WGPUBuffer buffers[MPC_MAX_BINDINGS];
  uint64_t sizes[MPC_MAX_BINDINGS];
  WGPUBindGroup group;
  WGPUBuffer readback;
  uint64_t readbackSize;
  // A copy into [readback] that mpc_prefetch submitted and whose mapping
  // [mapped] reports, for the next mpc_read of the same range.
  int prefetched, mapped;
  uint32_t prefetchBinding;
  uint64_t prefetchOffset, prefetchBytes;
  // the submission of the copy of the prefetch
  WGPUSubmissionIndex prefetchIndex;
  // The last prefetch that was queued, and the number of its call: the
  // caller's view, which the worker does not touch.
  int queuedPrefetch;
  uint32_t queuedBinding;
  uint64_t queuedOffset, queuedBytes, queuedSeq;
  WGPUQuerySet queries;
  WGPUBuffer resolved, profileRead;
};

// The allocator of the shim, for the arguments that Dart passes. The C
// library has different names on each OS, so Dart does not look it up.
EXPORT void *mpc_malloc(uint64_t bytes) { return malloc((size_t)bytes); }

EXPORT void mpc_free(void *pointer) { free(pointer); }

// Records the first error of [d]; later ones are dropped.
static void set_error(MpcDevice *d, const char *format, ...) {
  char text[sizeof d->error];
  va_list args;
  va_start(args, format);
  vsnprintf(text, sizeof text, format, args);
  va_end(args);
  MUTEX_LOCK(&d->mu);
  if (!d->error[0] && text[0]) {
    size_t n = strlen(text);
    memcpy(d->error + 1, text + 1, n);
    d->error[0] = text[0];
  }
  MUTEX_UNLOCK(&d->mu);
}

static int has_error(MpcDevice *d) {
  MUTEX_LOCK(&d->mu);
  int failed = d->error[0] != 0;
  MUTEX_UNLOCK(&d->mu);
  return failed;
}

static WGPUStringView sv(const char *s) {
  WGPUStringView v = {s, strlen(s)};
  return v;
}

static void on_device_error(WGPUDevice const *device, WGPUErrorType type,
                            WGPUStringView message, void *u1, void *u2) {
  (void)device, (void)u2;
  MpcDevice *d = u1;
  if (!has_error(d)) {
    set_error(d, "device error %d: %.*s", (int)type,
             (int)message.length, message.data);
  }
}

static void on_device_lost(WGPUDevice const *device, WGPUDeviceLostReason reason,
                           WGPUStringView message, void *u1, void *u2) {
  (void)device, (void)u2;
  if (reason == WGPUDeviceLostReason_Destroyed) return;
  MpcDevice *d = u1;
  if (!has_error(d)) {
    set_error(d, "device lost %d: %.*s", (int)reason,
             (int)message.length, message.data);
  }
}

static void on_device(WGPURequestDeviceStatus status, WGPUDevice device,
                      WGPUStringView message, void *u1, void *u2) {
  (void)u2;
  MpcDevice *d = u1;
  if (status == WGPURequestDeviceStatus_Success) {
    d->device = device;
  } else {
    set_error(d, "request device: %.*s",
             (int)message.length, message.data);
  }
}

static void on_mapped(WGPUMapAsyncStatus status, WGPUStringView message,
                      void *u1, void *u2) {
  MpcDevice *d = u2;
  if (status != WGPUMapAsyncStatus_Success) {
    set_error(d, "map: %.*s", (int)message.length,
             message.data);
  }
  *(int *)u1 = 1;
}

static WGPUBool poll_device(MpcDevice *d, WGPUBool wait, const int *flag,
                            int *seen, const WGPUSubmissionIndex *index);

static WGPUBuffer buffer(MpcDevice *d, uint64_t size, WGPUBufferUsage usage) {
  WGPUBufferDescriptor bd = WGPU_BUFFER_DESCRIPTOR_INIT;
  bd.size = size;
  bd.usage = usage;
  return wgpuDeviceCreateBuffer(d->device, &bd);
}

// Maps [b] for reading [size] bytes and waits for it.
static int map_read(MpcDevice *d, WGPUBuffer b, uint64_t size) {
  if (!b || has_error(d)) return 1;
  int done = 0;
  WGPUBufferMapCallbackInfo cb = WGPU_BUFFER_MAP_CALLBACK_INFO_INIT;
  cb.mode = WGPUCallbackMode_AllowProcessEvents;
  cb.callback = on_mapped;
  cb.userdata1 = &done;
  cb.userdata2 = d;
  wgpuBufferMapAsync(b, WGPUMapMode_Read, 0, size, cb);
  int emptyPolls = 0, seen = 0;
  while (!seen && !has_error(d)) {
    WGPUBool empty = poll_device(d, 1, &done, &seen, NULL);
    if (!seen && empty && ++emptyPolls >= 64) {
      if (!has_error(d)) {
        set_error(d, "map: buffer map did not complete");
      }
      return 1;
    }
  }
  return has_error(d) ? 1 : 0;
}

EXPORT const char *mpc_error(MpcDevice *d) { return d->error; }

static const char *backend_name(WGPUBackendType t) {
  switch (t) {
    case WGPUBackendType_D3D11: return "Direct3D 11";
    case WGPUBackendType_D3D12: return "Direct3D 12";
    case WGPUBackendType_Metal: return "Metal";
    case WGPUBackendType_Vulkan: return "Vulkan";
    case WGPUBackendType_OpenGL: return "OpenGL";
    case WGPUBackendType_OpenGLES: return "OpenGL ES";
    default: return "other backend";
  }
}

static const char *adapter_type_name(WGPUAdapterType t) {
  switch (t) {
    case WGPUAdapterType_DiscreteGPU: return "discrete";
    case WGPUAdapterType_IntegratedGPU: return "integrated";
    case WGPUAdapterType_CPU: return "CPU";
    default: return "unknown type";
  }
}

// An instance on [backends] (a WGPUInstanceBackend mask, 0 for all).
static WGPUInstance new_instance(uint32_t backends) {
  WGPUInstanceExtras extras = {0};
  extras.chain.sType = (WGPUSType)WGPUSType_InstanceExtras;
  extras.backends = backends;
  // dozen (Vulkan over D3D12 in WSL) reports conformance version 0
  extras.flags = WGPUInstanceFlag_AllowUnderlyingNoncompliantAdapter |
                 WGPUInstanceFlag_AutomaticTimestampNormalization;
  WGPUInstanceDescriptor id = WGPU_INSTANCE_DESCRIPTOR_INIT;
  id.nextInChain = &extras.chain;
  return wgpuCreateInstance(&id);
}

#if defined(_WIN32)
static SRWLOCK instance_lock = SRWLOCK_INIT;
#define LOCK_INSTANCES() AcquireSRWLockExclusive(&instance_lock)
#define UNLOCK_INSTANCES() ReleaseSRWLockExclusive(&instance_lock)
#else
static pthread_mutex_t instance_lock = PTHREAD_MUTEX_INITIALIZER;
#define LOCK_INSTANCES() pthread_mutex_lock(&instance_lock)
#define UNLOCK_INSTANCES() pthread_mutex_unlock(&instance_lock)
#endif

// Devices of one backend share an instance, and a callback of a mapping can
// run in any thread that polls the device or processes the events of the
// instance. Every poll and every processing of events takes this lock, and
// the flags that the callbacks set are read under it, so that a callback
// never runs in two threads at once or races with the thread that waits.
#if defined(_WIN32)
static SRWLOCK events_lock = SRWLOCK_INIT;
#define LOCK_EVENTS() AcquireSRWLockExclusive(&events_lock)
#define UNLOCK_EVENTS() ReleaseSRWLockExclusive(&events_lock)
#else
static pthread_mutex_t events_lock = PTHREAD_MUTEX_INITIALIZER;
#define LOCK_EVENTS() pthread_mutex_lock(&events_lock)
#define UNLOCK_EVENTS() pthread_mutex_unlock(&events_lock)
#endif

// Polls [d], waiting for its work when [wait]. With [flag], also processes the
// events of the instance and returns the flag as the last word of [*seen].
// With [index], a wait is for that submission only.
static WGPUBool poll_device(MpcDevice *d, WGPUBool wait, const int *flag,
                            int *seen, const WGPUSubmissionIndex *index) {
  LOCK_EVENTS();
  WGPUBool empty = wgpuDevicePoll(d->device, wait, index);
  if (flag) {
    wgpuInstanceProcessEvents(d->instance);
    *seen = *flag;
  }
  UNLOCK_EVENTS();
  return empty;
}

// The instance of the process on [backends]. It is never released: releasing
// it lets the Vulkan loader unload drivers whose threads still run, and the
// process crashes later. Null after 8 different masks.
static WGPUInstance create_instance(uint32_t backends) {
  static struct {
    uint32_t backends;
    WGPUInstance instance;
  } instances[8];
  WGPUInstance found = NULL;
  LOCK_INSTANCES();
  size_t i = 0;
  for (; i < 8 && instances[i].instance; i++) {
    if (instances[i].backends == backends) break;
  }
  if (i < 8) {
    if (!instances[i].instance) {
      instances[i].backends = backends;
      instances[i].instance = new_instance(backends);
    }
    found = instances[i].instance;
  }
  UNLOCK_INSTANCES();
  return found;
}

// The adapters of [instance] on [backends] in [*list], which the caller
// releases and frees. Returns their count.
static size_t enumerate(WGPUInstance instance, uint32_t backends,
                        WGPUAdapter **list) {
  WGPUInstanceEnumerateAdapterOptions eo = {0};
  eo.backends = backends;
  size_t count = wgpuInstanceEnumerateAdapters(instance, &eo, NULL);
  *list = calloc(count ? count : 1, sizeof **list);
  if (!*list) return 0;
  return wgpuInstanceEnumerateAdapters(instance, &eo, *list);
}

// Writes the description of [adapter], such as "name (Vulkan, discrete)",
// to [line], and returns its type.
static WGPUAdapterType describe(WGPUAdapter adapter, char *line, size_t n) {
  WGPUAdapterInfo ai = WGPU_ADAPTER_INFO_INIT;
  wgpuAdapterGetInfo(adapter, &ai);
  snprintf(line, n, "%.*s (%s, %s)", (int)ai.device.length, ai.device.data,
           backend_name(ai.backendType), adapter_type_name(ai.adapterType));
  WGPUAdapterType type = ai.adapterType;
  wgpuAdapterInfoFreeMembers(ai);
  return type;
}

// Writes the descriptions of the adapters on [backends] to [info], one per
// line, without opening a device. Returns their count.
EXPORT int32_t mpc_adapters(uint32_t backends, char *info,
                            int32_t infoLength) {
  info[0] = 0;
  WGPUInstance instance = create_instance(backends);
  if (!instance) return 0;
  WGPUAdapter *list;
  size_t count = enumerate(instance, backends, &list);
  int used = 0;
  for (size_t i = 0; i < count; i++) {
    char line[512];
    describe(list[i], line, sizeof line);
    if (used < infoLength) {
      used += snprintf(info + used, infoLength - used, "%s\n", line);
    }
    wgpuAdapterRelease(list[i]);
  }
  free(list);
  return (int32_t)count;
}

// ---- the worker ----

static Block *block_get(MpcDevice *d, uint64_t bytes) {
  MUTEX_LOCK(&d->mu);
  Block **link = &d->cache;
  while (*link) {
    Block *b = *link;
    if (b->cap >= bytes && b->cap <= bytes * 2 + 65536) {
      *link = b->next;
      d->cached--;
      MUTEX_UNLOCK(&d->mu);
      return b;
    }
    link = &b->next;
  }
  MUTEX_UNLOCK(&d->mu);
  uint64_t cap = (bytes + 4095) & ~4095ull;
  Block *b = malloc(sizeof(Block) + (size_t)cap);
  if (!b) {
    set_error(d, "out of memory");
    return NULL;
  }
  b->cap = (size_t)cap;
  return b;
}

static void *block_data(Block *b) { return b + 1; }

static void block_put(MpcDevice *d, Block *b) {
  if (!b) return;
  MUTEX_LOCK(&d->mu);
  if (d->cached < BLOCK_CACHE) {
    b->next = d->cache;
    d->cache = b;
    d->cached++;
    b = NULL;
  }
  MUTEX_UNLOCK(&d->mu);
  free(b);
}

static void do_write(MpcProgram *p, uint32_t binding, uint64_t offset,
                     const void *source, uint64_t bytes) {
  if (bytes) {
    wgpuQueueWriteBuffer(p->d->queue, p->buffers[binding], offset, source,
                         bytes);
  }
}

static int do_run(MpcProgram *p, const uint32_t *dispatches, uint32_t count,
                  const void *params, uint32_t wait);
static int do_prefetch(MpcProgram *p, uint32_t binding, uint64_t offset,
                       uint64_t bytes);

static void run_item(MpcDevice *d, Item *it) {
  if (has_error(d)) return;
  switch (it->kind) {
    case ITEM_WRITE:
      do_write(it->p, it->binding, it->offset, block_data(it->data), it->bytes);
      break;
    case ITEM_RUN:
      do_run(it->p, block_data(it->data), it->count,
             it->params ? block_data(it->params) : NULL, 0);
      break;
    case ITEM_PREFETCH:
      do_prefetch(it->p, it->binding, it->offset, it->bytes);
      break;
  }
}

static void copy_mapped(MpcDevice *d, void *target, const void *src, uint64_t bytes) {
  uint64_t mark = metrics_enabled(d) ? micros() : 0;
  memcpy(target, src, bytes);
  if (mark) add_metric(d, COPY_US, micros() - mark);
}

static int do_read(MpcProgram *p, uint32_t binding, uint64_t offset,
                   void *target, uint64_t bytes);

static void worker_loop(MpcDevice *d) {
  MUTEX_LOCK(&d->mu);
  for (;;) {
    ReadRequest *rq = d->request;
    if (rq && d->completed >= rq->after) {
      // the read goes before the calls that were queued after its prefetch
      if (rq->requestedUs) d->values[CALLER_QUEUE_US] += micros() - rq->requestedUs;
      d->request = NULL;
      d->busy = 1;
      MUTEX_UNLOCK(&d->mu);
      int status = do_read(rq->p, rq->binding, rq->offset, rq->target,
                           rq->bytes);
      MUTEX_LOCK(&d->mu);
      d->busy = 0;
      rq->status = status;
      rq->done = 1;
      COND_BROADCAST(&d->done);
      continue;
    }
    if (d->head) {
      Item *it = d->head;
      d->head = it->next;
      if (!d->head) d->tail = NULL;
      d->busy = 1;
      MUTEX_UNLOCK(&d->mu);
      if (it->enqueuedUs) add_metric(d, QUEUE_US, micros() - it->enqueuedUs);
      run_item(d, it);
      block_put(d, it->data);
      block_put(d, it->params);
      MUTEX_LOCK(&d->mu);
      d->busy = 0;
      d->queued -= it->held;
      d->completed = it->seq;
      free(it);
      COND_BROADCAST(&d->done);
      continue;
    }
    if (d->quit) break;
    COND_WAIT(&d->work, &d->mu);
  }
  MUTEX_UNLOCK(&d->mu);
}

#if defined(_WIN32)
static DWORD WINAPI worker_main(LPVOID arg) {
  worker_loop(arg);
  return 0;
}
#else
static void *worker_main(void *arg) {
  worker_loop(arg);
  return NULL;
}
#endif

static void start_worker(MpcDevice *d) {
#if defined(_WIN32)
  d->thread = CreateThread(NULL, 0, worker_main, d, 0, NULL);
  d->started = d->thread != NULL;
#else
  d->started = pthread_create(&d->thread, NULL, worker_main, d) == 0;
#endif
}

// Waits until the worker has run everything that was queued.
static void drain(MpcDevice *d) {
  if (!d->started) return;
  MUTEX_LOCK(&d->mu);
  uint64_t mark = metrics_enabled(d) && (d->head || d->busy) ? micros() : 0;
  while (d->head || d->busy) COND_WAIT(&d->done, &d->mu);
  if (mark) d->values[CALLER_QUEUE_US] += micros() - mark;
  MUTEX_UNLOCK(&d->mu);
}

// Queues [it], which holds [it->held] bytes of input. Waits while too much
// input is queued. Takes over the blocks of [it] and frees them on failure.
static void enqueue(MpcDevice *d, Item *it) {
  MUTEX_LOCK(&d->mu);
  uint64_t mark = metrics_enabled(d) && d->queued > QUEUE_LIMIT ? micros() : 0;
  while (d->queued > QUEUE_LIMIT && (d->head || d->busy)) {
    COND_WAIT(&d->done, &d->mu);
  }
  if (mark) d->values[CALLER_QUEUE_US] += micros() - mark;
  d->queued += it->held;
  if (metrics_enabled(d)) it->enqueuedUs = micros();
  it->seq = ++d->seq;
  if (d->tail) {
    d->tail->next = it;
  } else {
    d->head = it;
  }
  d->tail = it;
  COND_SIGNAL(&d->work);
  MUTEX_UNLOCK(&d->mu);
}

// Queues a call of [kind] on [p] with the blocks [data] and [params] that
// hold [held] bytes of its input.
static int submit(MpcProgram *p, int kind, uint32_t binding, uint32_t count,
                  uint64_t offset, uint64_t bytes, Block *data, Block *params,
                  uint64_t held) {
  MpcDevice *d = p->d;
  // every item counts for something, so that the queue stays bounded
  if (held < ITEM_COST) held = ITEM_COST;
  Item *it = calloc(1, sizeof *it);
  if (!it) {
    set_error(d, "out of memory");
    block_put(d, data);
    block_put(d, params);
    return 2;
  }
  it->kind = kind;
  it->p = p;
  it->binding = binding;
  it->count = count;
  it->offset = offset;
  it->bytes = bytes;
  it->held = held;
  it->data = data;
  it->params = params;
  enqueue(d, it);
  return has_error(d) ? 2 : 0;
}

// Opens the first adapter whose description contains [name] on [backends]
// (a WGPUInstanceBackend mask, 0 for all), or the first adapter when [name]
// is empty, and writes the list of adapters to
// [info], the chosen one marked with '*'. Returns a device, which reports
// any failure through mpc_error, or null when memory runs out.
EXPORT MpcDevice *mpc_device_open(const char *name, uint32_t backends,
                                  char *info, int32_t infoLength) {
  MpcDevice *d = calloc(1, sizeof *d);
  if (!d) return NULL;
#if !defined(_WIN32)
  atomic_init(&d->metrics, 0);
#endif
  MUTEX_INIT(&d->mu);
  COND_INIT(&d->work);
  COND_INIT(&d->done);
  info[0] = 0;
  d->instance = create_instance(backends);
  if (!d->instance) {
    set_error(d, "no instance");
    return d;
  }
  WGPUAdapter *list;
  size_t count = enumerate(d->instance, backends, &list);
  size_t chosen = count ? 0 : SIZE_MAX;
  char line[512];
  int used = 0;
  for (size_t i = 0; i < count; i++) {
    describe(list[i], line, sizeof line);
    int match = !d->adapter &&
                (name[0] ? strstr(line, name) != NULL : i == chosen);
    if (used < infoLength) {
      used += snprintf(info + used, infoLength - used, "%s%s\n",
                       match ? "* " : "  ", line);
    }
    if (match) {
      d->adapter = list[i];
    } else {
      wgpuAdapterRelease(list[i]);
    }
  }
  free(list);
  if (!d->adapter) {
    set_error(d, "no adapter matches '%s'", name);
    return d;
  }
  WGPULimits limits = WGPU_LIMITS_INIT;
  wgpuAdapterGetLimits(d->adapter, &limits);
  WGPUDeviceDescriptor dd = WGPU_DEVICE_DESCRIPTOR_INIT;
  dd.requiredLimits = &limits;
  WGPUFeatureName features[2] = {
      WGPUFeatureName_TimestampQuery,
      (WGPUFeatureName)WGPUNativeFeature_TimestampQueryInsidePasses};
  d->profile = getenv("MPC_PROFILE") != NULL &&
               wgpuAdapterHasFeature(d->adapter, features[0]) &&
               wgpuAdapterHasFeature(d->adapter, features[1]);
  if (d->profile) {
    dd.requiredFeatureCount = 2;
    dd.requiredFeatures = features;
  }
  dd.uncapturedErrorCallbackInfo.callback = on_device_error;
  dd.uncapturedErrorCallbackInfo.userdata1 = d;
  dd.deviceLostCallbackInfo.mode = WGPUCallbackMode_AllowProcessEvents;
  dd.deviceLostCallbackInfo.callback = on_device_lost;
  dd.deviceLostCallbackInfo.userdata1 = d;
  WGPURequestDeviceCallbackInfo cb = WGPU_REQUEST_DEVICE_CALLBACK_INFO_INIT;
  cb.mode = WGPUCallbackMode_AllowProcessEvents;
  cb.callback = on_device;
  cb.userdata1 = d;
  wgpuAdapterRequestDevice(d->adapter, &dd, cb);
  for (int i = 0; i < 1000 && !d->device && !has_error(d); i++) {
    LOCK_EVENTS();
    wgpuInstanceProcessEvents(d->instance);
    UNLOCK_EVENTS();
  }
  if (!d->device) {
    if (!has_error(d)) set_error(d, "no device");
    return d;
  }
  d->queue = wgpuDeviceGetQueue(d->device);
  // a profiled run reports at once, so it stays on the caller
  if (!d->profile && !getenv("MPC_SYNC")) start_worker(d);
  return d;
}

static void release_pipelines(PipelineSet *set) {
  for (uint32_t i = 0; i < set->entryCount; i++) {
    free(set->names[i]);
    if (set->pipes[i]) wgpuComputePipelineRelease(set->pipes[i]);
  }
  if (set->layout) wgpuBindGroupLayoutRelease(set->layout);
  free(set->wgsl);
  free(set);
}

static PipelineSet *find_pipelines(MpcDevice *d, const char *wgsl,
    const char *const *entries, uint32_t entryCount, const uint32_t *kinds,
    const uint64_t *sizes, uint32_t bindingCount, uint32_t paramStride,
    uint32_t maxDispatches) {
  for (PipelineSet *set = d->pipelines; set; set = set->next) {
    if (set->entryCount != entryCount || set->bindingCount != bindingCount ||
        set->paramStride != paramStride ||
        set->maxDispatches != maxDispatches ||
        strcmp(set->wgsl, wgsl) ||
        memcmp(set->kinds, kinds, bindingCount * sizeof *kinds) ||
        memcmp(set->sizes, sizes, bindingCount * sizeof *sizes)) continue;
    uint32_t i = 0;
    while (i < entryCount && !strcmp(set->names[i], entries[i])) i++;
    if (i == entryCount) return set;
  }
  return NULL;
}

static void keep_pipelines(MpcProgram *p, const char *wgsl,
    const uint32_t *kinds, const uint64_t *sizes, WGPUBindGroupLayout layout) {
  PipelineSet *set = calloc(1, sizeof *set);
  if (!set) return;
  set->entryCount = p->entryCount;
  set->wgsl = strdup(wgsl);
  if (!set->wgsl) { release_pipelines(set); return; }
  for (uint32_t i = 0; i < p->entryCount; i++) {
    set->names[i] = strdup(p->names[i]);
    if (!set->names[i]) { release_pipelines(set); return; }
    set->pipes[i] = p->pipes[i];
    wgpuComputePipelineAddRef(set->pipes[i]);
  }
  set->bindingCount = p->bindingCount;
  set->paramStride = p->paramStride;
  set->maxDispatches = p->maxDispatches;
  memcpy(set->kinds, kinds, p->bindingCount * sizeof *kinds);
  memcpy(set->sizes, sizes, p->bindingCount * sizeof *sizes);
  set->layout = layout;
  wgpuBindGroupLayoutAddRef(layout);
  MpcDevice *d = p->d;
  set->next = d->pipelines;
  d->pipelines = set;
  if (++d->pipelineSets > 8) {
    PipelineSet **last = &d->pipelines;
    while ((*last)->next) last = &(*last)->next;
    release_pipelines(*last);
    *last = NULL;
    d->pipelineSets--;
  }
}

EXPORT uint32_t mpc_pipeline_compilations(MpcDevice *d) {
  return d->pipelineCompilations;
}

// Creates a program of the [entryCount] entry points [entries] of [wgsl],
// with [bindingCount] buffers of [sizes] bytes at bindings 0, 1, ... of group
// 0, of the MPC_* [kinds]. A MPC_PARAMS binding is a block of [paramStride]
// bytes per dispatch for up to [maxDispatches] dispatches; its size is the
// block size the shader sees. Returns null and sets the error of [d] on
// failure.
EXPORT MpcProgram *mpc_program_create(MpcDevice *d, const char *wgsl,
                                      const char *const *entries,
                                      uint32_t entryCount,
                                      const uint32_t *kinds,
                                      const uint64_t *sizes,
                                      uint32_t bindingCount,
                                      uint32_t paramStride,
                                      uint32_t maxDispatches) {
  drain(d);
  if (has_error(d)) return NULL;
  if (!d->device || entryCount > MPC_MAX_ENTRIES ||
      bindingCount > MPC_MAX_BINDINGS) {
    if (!has_error(d)) set_error(d, "bad program");
    return NULL;
  }
  MpcProgram *p = calloc(1, sizeof *p);
  if (!p) return NULL;
  p->d = d;
  p->entryCount = entryCount;
  p->bindingCount = bindingCount;
  p->paramBinding = UINT32_MAX;
  p->paramStride = paramStride;
  p->maxDispatches = maxDispatches;

  PipelineSet *cached = find_pipelines(d, wgsl, entries, entryCount, kinds,
      sizes, bindingCount, paramStride, maxDispatches);
  WGPUShaderSourceWGSL src = WGPU_SHADER_SOURCE_WGSL_INIT;
  src.code = sv(wgsl);
  WGPUShaderModuleDescriptor sd = WGPU_SHADER_MODULE_DESCRIPTOR_INIT;
  sd.nextInChain = &src.chain;
  release_first(d->first);
  d->first = NULL;
  memset(&d->values[MODULE_US], 0, (POLL_US - MODULE_US + 1) * sizeof(uint64_t));
  if (metrics_enabled(d)) {
    d->first = calloc(1, sizeof *d->first);
    if (d->first) {
      MUTEX_INIT(&d->first->mu);
      p->first = d->first;
      d->first->owners = 2;
    }
  }
  uint64_t mark = metrics_enabled(d) ? micros() : 0;
  WGPUShaderModule module = cached ? NULL :
      wgpuDeviceCreateShaderModule(d->device, &sd);

  if (metrics_enabled(d)) { d->values[MODULE_US] = micros() - mark; mark = micros(); }
  WGPUBindGroupLayoutEntry le[MPC_MAX_BINDINGS];
  WGPUBindGroupEntry ge[MPC_MAX_BINDINGS];
  const WGPUBufferUsage storage = WGPUBufferUsage_Storage |
                                  WGPUBufferUsage_CopyDst |
                                  WGPUBufferUsage_CopySrc;
  for (uint32_t i = 0; i < bindingCount; i++) {
    WGPUBindGroupLayoutEntry l = WGPU_BIND_GROUP_LAYOUT_ENTRY_INIT;
    l.binding = i;
    l.visibility = WGPUShaderStage_Compute;
    WGPUBindGroupEntry g = WGPU_BIND_GROUP_ENTRY_INIT;
    g.binding = i;
    if (kinds[i] == MPC_PARAMS) {
      p->paramBinding = i;
      l.buffer.type = WGPUBufferBindingType_Uniform;
      l.buffer.hasDynamicOffset = 1;
      l.buffer.minBindingSize = sizes[i];
      p->sizes[i] = (uint64_t)paramStride * maxDispatches;
      p->buffers[i] = buffer(d, p->sizes[i],
                             WGPUBufferUsage_Uniform | WGPUBufferUsage_CopyDst);
      g.size = sizes[i];
    } else {
      l.buffer.type = kinds[i] == MPC_READ_ONLY
                          ? WGPUBufferBindingType_ReadOnlyStorage
                          : WGPUBufferBindingType_Storage;
      p->sizes[i] = sizes[i];
      p->buffers[i] = buffer(d, sizes[i], storage);
      g.size = sizes[i];
    }
    g.buffer = p->buffers[i];
    le[i] = l;
    ge[i] = g;
  }
  if (metrics_enabled(d)) d->values[BUFFERS_US] = micros() - mark;
  WGPUBindGroupLayoutDescriptor ld = WGPU_BIND_GROUP_LAYOUT_DESCRIPTOR_INIT;
  ld.entryCount = bindingCount;
  ld.entries = le;
  WGPUBindGroupLayout layout = cached ? cached->layout :
      wgpuDeviceCreateBindGroupLayout(d->device, &ld);
  if (cached) wgpuBindGroupLayoutAddRef(layout);
  WGPUPipelineLayoutDescriptor pd = WGPU_PIPELINE_LAYOUT_DESCRIPTOR_INIT;
  pd.bindGroupLayoutCount = 1;
  pd.bindGroupLayouts = &layout;
  WGPUPipelineLayout pipelineLayout =
      cached ? NULL : wgpuDeviceCreatePipelineLayout(d->device, &pd);
  if (metrics_enabled(d)) mark = micros();
  for (uint32_t i = 0; i < entryCount; i++) {
    p->names[i] = strdup(entries[i]);
    WGPUComputePipelineDescriptor cd = WGPU_COMPUTE_PIPELINE_DESCRIPTOR_INIT;
    cd.layout = pipelineLayout;
    cd.compute.module = module;
    cd.compute.entryPoint = sv(entries[i]);
    if (cached) {
      p->pipes[i] = cached->pipes[i];
      wgpuComputePipelineAddRef(p->pipes[i]);
    } else {
      p->pipes[i] = wgpuDeviceCreateComputePipeline(d->device, &cd);
      d->pipelineCompilations++;
    }
  }
  if (metrics_enabled(d)) d->values[PIPELINE_US] = micros() - mark;
  WGPUBindGroupDescriptor gd = WGPU_BIND_GROUP_DESCRIPTOR_INIT;
  gd.layout = layout;
  gd.entryCount = bindingCount;
  gd.entries = ge;
  p->group = wgpuDeviceCreateBindGroup(d->device, &gd);
  if (pipelineLayout) wgpuPipelineLayoutRelease(pipelineLayout);
  if (module) wgpuShaderModuleRelease(module);
  if (d->profile) {
    WGPUQuerySetDescriptor qd = WGPU_QUERY_SET_DESCRIPTOR_INIT;
    qd.type = WGPUQueryType_Timestamp;
    qd.count = PROFILE_DISPATCHES * 2;
    p->queries = wgpuDeviceCreateQuerySet(d->device, &qd);
    p->resolved = buffer(d, PROFILE_DISPATCHES * 16,
                         WGPUBufferUsage_QueryResolve |
                             WGPUBufferUsage_CopySrc);
    p->profileRead = buffer(d, PROFILE_DISPATCHES * 16,
                            WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst);
  }
  if (metrics_enabled(d)) mark = micros();
  poll_device(d, 1, NULL, NULL, NULL);
  if (metrics_enabled(d)) d->values[POLL_US] = micros() - mark;
  if (!cached && !has_error(d)) keep_pipelines(p, wgsl, kinds, sizes, layout);
  wgpuBindGroupLayoutRelease(layout);
  if (has_error(d)) {
    // the program stays allocated: its objects may be referenced by wgpu
    return NULL;
  }
  return p;
}

// Writes [bytes] bytes of [source] at [offset] of binding [binding]. The
// write takes effect in queue order, before the next run.
EXPORT int32_t mpc_write(MpcProgram *p, uint32_t binding, uint64_t offset,
                         const void *source, uint64_t bytes) {
  MpcDevice *d = p->d;
  if (has_error(d)) return 2;
  if (binding >= p->bindingCount || offset + bytes > p->sizes[binding] ||
      (offset | bytes) & 3) {
    set_error(d, "bad write");
    return 1;
  }
  if (!bytes) return 0;
  if (!d->started) {
    do_write(p, binding, offset, source, bytes);
    return 0;
  }
  // the caller may reuse [source] at once, so the worker gets a copy
  Block *data = block_get(d, bytes);
  if (!data) return 2;
  memcpy(block_data(data), source, bytes);
  return submit(p, ITEM_WRITE, binding, 0, offset, bytes, data, NULL, bytes);
}

// Prints the time of each entry point and the ten longest dispatches.
static void report_profile(MpcProgram *p, const uint32_t *dispatches,
                           uint32_t timed) {
  MpcDevice *d = p->d;
  if (map_read(d, p->profileRead, timed * 16ull)) return;
  const uint64_t *ts =
      wgpuBufferGetConstMappedRange(p->profileRead, 0, timed * 16ull);
  double sum[MPC_MAX_ENTRIES] = {0};
  uint32_t n[MPC_MAX_ENTRIES] = {0};
  for (uint32_t k = 0; k < timed; k++) {
    uint32_t e = dispatches[k * 4];
    if (e >= p->entryCount) continue;
    sum[e] += (ts[k * 2 + 1] - ts[k * 2]) / 1e6;
    n[e]++;
  }
  fprintf(stderr, "profile: span %.2f ms;",
          (ts[(timed - 1) * 2 + 1] - ts[0]) / 1e6);
  for (uint32_t e = 0; e < p->entryCount; e++) {
    if (n[e]) fprintf(stderr, " %s %u %.2f ms;", p->names[e], n[e], sum[e]);
  }
  fprintf(stderr, "\n");
  uint32_t ranked[10];
  for (int r = 0; r < 10; r++) {
    double best = -1;
    uint32_t at = UINT32_MAX;
    for (uint32_t k = 0; k < timed; k++) {
      if (dispatches[k * 4] >= p->entryCount) continue;
      double ms = (ts[k * 2 + 1] - ts[k * 2]) / 1e6;
      int seen = 0;
      for (int q = 0; q < r; q++) seen |= ranked[q] == k;
      if (!seen && ms > best) best = ms, at = k;
    }
    ranked[r] = at;
    if (at == UINT32_MAX) break;
    fprintf(stderr, "  dispatch %u %s %ux%ux%u: %.2f ms\n", at,
            p->names[dispatches[at * 4]], dispatches[at * 4 + 1],
            dispatches[at * 4 + 2], dispatches[at * 4 + 3], best);
  }
  wgpuBufferUnmap(p->profileRead);
}

// Runs [count] dispatches of 4 words (entry point and workgroup counts x, y
// and z) in order in one compute pass. Dispatch k sees block k of [params],
// [paramStride] bytes each. Unless [wait], the run is only submitted.
// MPC_SKIP lists entry point indices (digits) to leave out.
static int do_run(MpcProgram *p, const uint32_t *dispatches, uint32_t count,
                  const void *params, uint32_t wait) {
  MpcDevice *d = p->d;
  if (p->paramBinding != UINT32_MAX && count) {
    wgpuQueueWriteBuffer(d->queue, p->buffers[p->paramBinding], 0, params,
                         (uint64_t)count * p->paramStride);
  }
  WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(d->device, NULL);
  WGPUComputePassEncoder pass = wgpuCommandEncoderBeginComputePass(enc, NULL);
  const char *skip = getenv("MPC_SKIP");
  uint32_t last = UINT32_MAX;
  int bound = 0;
  for (uint32_t k = 0; k < count; k++) {
    const uint32_t *s = dispatches + k * 4;
    if (s[0] >= p->entryCount || !s[1] || !s[2] || !s[3]) continue;
    if (skip && strchr(skip, '0' + (int)s[0])) continue;
    if (s[0] != last) {
      wgpuComputePassEncoderSetPipeline(pass, p->pipes[s[0]]);
      last = s[0];
    }
    if (p->paramBinding != UINT32_MAX) {
      uint32_t offset = k * p->paramStride;
      wgpuComputePassEncoderSetBindGroup(pass, 0, p->group, 1, &offset);
    } else if (!bound) {
      wgpuComputePassEncoderSetBindGroup(pass, 0, p->group, 0, NULL);
      bound = 1;
    }
    if (d->profile && k < PROFILE_DISPATCHES) {
      wgpuComputePassEncoderWriteTimestamp(pass, p->queries, k * 2);
    }
    wgpuComputePassEncoderDispatchWorkgroups(pass, s[1], s[2], s[3]);
    if (d->profile && k < PROFILE_DISPATCHES) {
      wgpuComputePassEncoderWriteTimestamp(pass, p->queries, k * 2 + 1);
    }
  }
  wgpuComputePassEncoderEnd(pass);
  uint32_t timed = count < PROFILE_DISPATCHES ? count : PROFILE_DISPATCHES;
  if (d->profile && timed) {
    wgpuCommandEncoderResolveQuerySet(enc, p->queries, 0, timed * 2,
                                      p->resolved, 0);
    wgpuCommandEncoderCopyBufferToBuffer(enc, p->resolved, 0, p->profileRead,
                                         0, timed * 16ull);
  }
  WGPUCommandBuffer cmd = wgpuCommandEncoderFinish(enc, NULL);
  FirstRun *f = p->first;
  int first = f && !f->start;
  if (first) {
    f->start = micros();
    f->owners++;
  }
  wgpuQueueSubmit(d->queue, 1, &cmd);
  if (metrics_enabled(d)) add_metric(d, SUBMITS, 1);
  if (first) {
    WGPUQueueWorkDoneCallbackInfo cb = WGPU_QUEUE_WORK_DONE_CALLBACK_INFO_INIT;
    cb.mode = WGPUCallbackMode_AllowProcessEvents;
    cb.callback = first_done;
    cb.userdata1 = f;
    wgpuQueueOnSubmittedWorkDone(d->queue, cb);
  }
  wgpuCommandBufferRelease(cmd);
  wgpuComputePassEncoderRelease(pass);
  wgpuCommandEncoderRelease(enc);
  poll_device(d, wait || d->profile, NULL, NULL, NULL);
  if (d->profile && timed) report_profile(p, dispatches, timed);
  return has_error(d) ? 2 : 0;
}

// Queues the run, with copies of its dispatches and parameters, unless the
// caller waits for it or the device has no worker. Then the run follows the
// work in the queue.
EXPORT int32_t mpc_run(MpcProgram *p, const uint32_t *dispatches,
                       uint32_t count, const void *params, uint32_t wait) {
  MpcDevice *d = p->d;
  if (has_error(d)) return 2;
  if (count > p->maxDispatches) {
    set_error(d, "too many dispatches");
    return 1;
  }
  if (!d->started || wait || d->profile) {
    drain(d);
    if (has_error(d)) return 2;
    return do_run(p, dispatches, count, params, wait);
  }
  if (!count) return 0;
  uint64_t paramBytes =
      p->paramBinding != UINT32_MAX ? (uint64_t)count * p->paramStride : 0;
  Block *steps = block_get(d, (uint64_t)count * 16);
  if (!steps) return 2;
  Block *blocks = NULL;
  if (paramBytes) {
    blocks = block_get(d, paramBytes);
    if (!blocks) {
      block_put(d, steps);
      return 2;
    }
    memcpy(block_data(blocks), params, paramBytes);
  }
  memcpy(block_data(steps), dispatches, (size_t)count * 16);
  return submit(p, ITEM_RUN, 0, count, 0, 0, steps, blocks,
                (uint64_t)count * 16 + paramBytes);
}

// Makes [readback] hold at least [bytes] bytes.
static void reserve_readback(MpcProgram *p, uint64_t bytes) {
  if (p->readbackSize >= bytes) return;
  if (p->readback) wgpuBufferRelease(p->readback);
  p->readback =
      buffer(p->d, bytes, WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst);
  p->readbackSize = bytes;
}

// Submits a copy of [bytes] bytes at [offset] of [binding] into [readback].
static WGPUSubmissionIndex copy_to_readback(MpcProgram *p, uint32_t binding,
                                            uint64_t offset, uint64_t bytes) {
  MpcDevice *d = p->d;
  WGPUCommandEncoder enc = wgpuDeviceCreateCommandEncoder(d->device, NULL);
  wgpuCommandEncoderCopyBufferToBuffer(enc, p->buffers[binding], offset,
                                       p->readback, 0, bytes);
  WGPUCommandBuffer cmd = wgpuCommandEncoderFinish(enc, NULL);
  if (metrics_enabled(d)) {
    MUTEX_LOCK(&d->mu);
    d->values[SUBMITS]++;
    d->values[COPY_CALLS + binding]++;
    d->values[COPY_BYTES + binding] += bytes;
    MUTEX_UNLOCK(&d->mu);
  }
  WGPUSubmissionIndex index = wgpuQueueSubmitForIndex(d->queue, 1, &cmd);
  wgpuCommandBufferRelease(cmd);
  wgpuCommandEncoderRelease(enc);
  return index;
}

// Waits for the mapping of a prefetch. Returns its range in [readback] to
// mpc_read, or unmaps it.
static int settle_prefetch(MpcProgram *p) {
  MpcDevice *d = p->d;
  uint64_t mark = metrics_enabled(d) ? micros() : 0;
  int emptyPolls = 0, seen = 0;
  // a mapping that is done, or that only waits for its events, must not
  // wait for the work that was submitted after the prefetch
  poll_device(d, 0, &p->mapped, &seen, NULL);
  if (!seen && !has_error(d)) {
    // wait for the copy, not for the work that follows it
    LOCK_EVENTS();
    wgpuDevicePoll(d->device, 1, &p->prefetchIndex);
    wgpuInstanceProcessEvents(d->instance);
    seen = p->mapped;
    UNLOCK_EVENTS();
  }
  while (!seen && !has_error(d)) {
    WGPUBool empty = poll_device(d, 1, &p->mapped, &seen, &p->prefetchIndex);
    if (!seen && empty && ++emptyPolls >= 64) {
      if (!has_error(d)) {
        set_error(d, "map: prefetch map did not complete");
      }
      break;
    }
  }
  if (mark) add_metric(d, MAP_US, micros() - mark);
  p->prefetched = 0;
  return has_error(d) ? 2 : 0;
}

static int check_range(MpcProgram *p, uint32_t binding, uint64_t offset,
                       uint64_t bytes) {
  if (binding >= p->bindingCount || offset + bytes > p->sizes[binding] ||
      (offset | bytes) & 3) {
    set_error(p->d, "bad read");
    return 1;
  }
  return 0;
}

// Copies [bytes] bytes at [offset] of [binding] after the work submitted so
// far and starts to map them, without waiting. A following mpc_read of the
// same range then only waits for the mapping.
static int do_prefetch(MpcProgram *p, uint32_t binding, uint64_t offset,
                       uint64_t bytes) {
  MpcDevice *d = p->d;
  if (p->prefetched) {
    if (settle_prefetch(p)) return 2;
    wgpuBufferUnmap(p->readback);
  }
  if (!bytes) return 0;
  reserve_readback(p, bytes);
  if (!p->readback) {
    if (!has_error(d)) set_error(d, "no readback buffer");
    return 2;
  }
  p->prefetchIndex = copy_to_readback(p, binding, offset, bytes);
  p->prefetched = 1;
  p->mapped = 0;
  p->prefetchBinding = binding;
  p->prefetchOffset = offset;
  p->prefetchBytes = bytes;
  WGPUBufferMapCallbackInfo cb = WGPU_BUFFER_MAP_CALLBACK_INFO_INIT;
  cb.mode = WGPUCallbackMode_AllowProcessEvents;
  cb.callback = on_mapped;
  cb.userdata1 = &p->mapped;
  cb.userdata2 = d;
  wgpuBufferMapAsync(p->readback, WGPUMapMode_Read, 0, bytes, cb);
  poll_device(d, 0, NULL, NULL, NULL);
  return has_error(d) ? 2 : 0;
}

EXPORT int32_t mpc_prefetch(MpcProgram *p, uint32_t binding, uint64_t offset,
                            uint64_t bytes) {
  MpcDevice *d = p->d;
  if (has_error(d)) return 2;
  if (check_range(p, binding, offset, bytes)) return 1;
  if (!bytes) {
    // it still takes the earlier prefetch away
    drain(d);
    p->queuedPrefetch = 0;
    if (has_error(d)) return 2;
    return do_prefetch(p, binding, offset, bytes);
  }
  if (!d->started) return do_prefetch(p, binding, offset, bytes);
  int status =
      submit(p, ITEM_PREFETCH, binding, 0, offset, bytes, NULL, NULL, 0);
  p->queuedPrefetch = 1;
  p->queuedBinding = binding;
  p->queuedOffset = offset;
  p->queuedBytes = bytes;
  p->queuedSeq = d->seq;
  return status;
}

// Copies [bytes] bytes at [offset] of [binding] to [target], from the
// prefetch when it holds them, else after the work submitted so far.
static int do_read(MpcProgram *p, uint32_t binding, uint64_t offset,
                   void *target, uint64_t bytes) {
  MpcDevice *d = p->d;
  if (has_error(d)) return 2;
  if (p->prefetched) {
    const int same = p->prefetchBinding == binding &&
                     p->prefetchOffset == offset && p->prefetchBytes == bytes;
    if (settle_prefetch(p)) return 2;
    if (same) {
      const void *src = wgpuBufferGetConstMappedRange(p->readback, 0, bytes);
      if (!src) {
        if (!has_error(d)) set_error(d, "unmapped buffer");
        return 2;
      }
      copy_mapped(d, target, src, bytes);
      wgpuBufferUnmap(p->readback);
      return 0;
    }
    wgpuBufferUnmap(p->readback);
  }
  if (!bytes) return 0;
  reserve_readback(p, bytes);
  if (!p->readback) {
    if (!has_error(d)) set_error(d, "no readback buffer");
    return 2;
  }
  copy_to_readback(p, binding, offset, bytes);
  uint64_t mark = metrics_enabled(d) ? micros() : 0;
  int status = map_read(d, p->readback, bytes);
  if (mark) add_metric(d, MAP_US, micros() - mark);
  if (status) return 2;
  const void *src = wgpuBufferGetConstMappedRange(p->readback, 0, bytes);
  if (!src) {
    if (!has_error(d)) set_error(d, "unmapped buffer");
    return 2;
  }
  copy_mapped(d, target, src, bytes);
  wgpuBufferUnmap(p->readback);
  return 0;
}

// Waits for the work of the program and copies [bytes] bytes at [offset] of
// binding [binding] to [target]. When the last prefetch that was queued holds
// the range, the worker reads it as soon as it has done that prefetch, and
// the calls that were queued after it, and the work that they submitted, are
// not waited for.
EXPORT int32_t mpc_read(MpcProgram *p, uint32_t binding, uint64_t offset,
                        void *target, uint64_t bytes) {
  MpcDevice *d = p->d;
  if (has_error(d)) return 2;
  if (check_range(p, binding, offset, bytes)) return 1;
  if (d->started && bytes && p->queuedPrefetch &&
      p->queuedBinding == binding && p->queuedOffset == offset &&
      p->queuedBytes == bytes) {
    ReadRequest rq = {p, binding, offset, bytes, target, p->queuedSeq, 0, 0, metrics_enabled(d) ? micros() : 0};
    p->queuedPrefetch = 0;
    MUTEX_LOCK(&d->mu);
    d->request = &rq;
    COND_SIGNAL(&d->work);
    while (!rq.done) COND_WAIT(&d->done, &d->mu);
    MUTEX_UNLOCK(&d->mu);
    return rq.status;
  }
  drain(d);
  p->queuedPrefetch = 0;
  return do_read(p, binding, offset, target, bytes);
}

EXPORT void mpc_program_destroy(MpcProgram *p) {
  if (!p) return;
  drain(p->d);
  if (p->prefetched && !settle_prefetch(p)) wgpuBufferUnmap(p->readback);
  poll_device(p->d, 1, NULL, NULL, NULL);
  for (uint32_t i = 0; i < p->entryCount; i++) {
    if (p->pipes[i]) wgpuComputePipelineRelease(p->pipes[i]);
    free(p->names[i]);
  }
  for (uint32_t i = 0; i < p->bindingCount; i++) {
    if (p->buffers[i]) wgpuBufferRelease(p->buffers[i]);
  }
  if (p->group) wgpuBindGroupRelease(p->group);
  if (p->readback) wgpuBufferRelease(p->readback);
  if (p->queries) wgpuQuerySetRelease(p->queries);
  if (p->resolved) wgpuBufferRelease(p->resolved);
  if (p->profileRead) wgpuBufferRelease(p->profileRead);
  if (p->first && p->d->first == p->first) {
    release_first(p->d->first);
    p->d->first = NULL;
    memset(&p->d->values[MODULE_US], 0, (POLL_US - MODULE_US + 1) * sizeof(uint64_t));
  }
  release_first(p->first);
  free(p);
}

EXPORT void mpc_device_close(MpcDevice *d) {
  if (!d) return;
  drain(d);
  if (d->started) {
    MUTEX_LOCK(&d->mu);
    d->quit = 1;
    COND_BROADCAST(&d->work);
    MUTEX_UNLOCK(&d->mu);
#if defined(_WIN32)
    WaitForSingleObject(d->thread, INFINITE);
    CloseHandle(d->thread);
#else
    pthread_join(d->thread, NULL);
#endif
  }
  while (d->cache) {
    Block *b = d->cache;
    d->cache = b->next;
    free(b);
  }

  release_first(d->first);
  while (d->pipelines) {
    PipelineSet *set = d->pipelines;
    d->pipelines = set->next;
    release_pipelines(set);
  }
  if (d->queue) wgpuQueueRelease(d->queue);
  if (d->device) wgpuDeviceRelease(d->device);
  if (d->adapter) wgpuAdapterRelease(d->adapter);
  MUTEX_DESTROY(&d->mu);
  COND_DESTROY(&d->work);
  COND_DESTROY(&d->done);
  free(d);
}
