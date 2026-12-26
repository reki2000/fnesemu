/* The table of the cores for the host, and what the Silica sources cannot do
 * themselves: the language has no calls through a pointer. */
#include <stdint.h>

#if defined(_WIN32)
#define EXPORT __declspec(dllexport)
#else
#define EXPORT __attribute__((visibility("default")))
#endif

/* The functions of a core, see silica/common/api.slc. CoreApi of
 * lib/src/bindings.dart has the same fields. */
typedef struct {
    void *(*create)(void *host);
    void (*destroy)(void *core);
    void (*reset)(void *core);
    int32_t (*run)(void *core, uint32_t lines);
    void *(*buffer)(void *core, uint64_t size);
    int32_t (*load)(void *core, uint32_t what, uint64_t size);
    uint64_t (*save)(void *core);
    int64_t (*get)(void *core, uint32_t what);
    void (*set)(void *core, uint32_t what, int64_t value);
    void *(*data)(void *core, uint32_t what);
} CoreApi;

#define CORE(name)                                   \
    void *name##_create(void *);                     \
    void name##_destroy(void *);                     \
    void name##_reset(void *);                       \
    int32_t name##_run(void *, uint32_t);            \
    void *name##_buffer(void *, uint64_t);           \
    int32_t name##_load(void *, uint32_t, uint64_t); \
    uint64_t name##_save(void *);                    \
    int64_t name##_get(void *, uint32_t);            \
    void name##_set(void *, uint32_t, int64_t);      \
    void *name##_data(void *, uint32_t);             \
    static const CoreApi name = {                    \
        name##_create, name##_destroy, name##_reset, \
        name##_run,    name##_buffer,  name##_load,  \
        name##_save,   name##_get,     name##_set,   \
        name##_data,                                 \
    };

CORE(ps2)

/* The core `n`, in the order of SilicaCoreId of lib/src/bindings.dart. */
EXPORT const CoreApi *fsc_core(uint32_t n) {
    static const CoreApi *const cores[] = {&ps2};
    return n < sizeof cores / sizeof *cores ? cores[n] : 0;
}

/* The host of a core is the function that reads a raw sector of its disc. */
int32_t fsc_sector(uint8_t *host, uint32_t lba, uint8_t *to) {
    return ((int32_t (*)(uint32_t, uint8_t *))(intptr_t)host)(lba, to);
}

/* The functions that compiled code calls work on the core that entered it. */
#if defined(_MSC_VER)
static __declspec(thread) void *current;
#else
static _Thread_local void *current;
#endif

uint32_t fsc_enter(uint8_t *core, uint8_t *code, uint64_t entry) {
    void *before = current;
    current = core;
    uint32_t why = ((uint32_t (*)(intptr_t))(intptr_t)code)((intptr_t)entry);
    current = before;
    return why;
}
