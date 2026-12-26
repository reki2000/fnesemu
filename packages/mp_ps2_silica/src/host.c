/* The callbacks of the host, which the Silica sources cannot call themselves:
 * the language has no function pointers. */
#include <stdint.h>
#include <stdlib.h>

#if defined(_WIN32)
#define EXPORT __declspec(dllexport)
#else
#define EXPORT __attribute__((visibility("default")))
#endif

typedef struct {
    void (*gs_pending)(void);
    void (*vblank)(void);
    int32_t (*sector)(uint32_t lba, uint8_t *to);
    uint32_t (*block)(uint32_t which, uint32_t what, uint32_t pc, uint32_t tag);
} Host;

EXPORT void *ps2h_create(void (*gs_pending)(void), void (*vblank)(void),
                         int32_t (*sector)(uint32_t, uint8_t *),
                         uint32_t (*block)(uint32_t, uint32_t, uint32_t,
                                           uint32_t)) {
    Host *h = malloc(sizeof(Host));
    if (h) *h = (Host){gs_pending, vblank, sector, block};
    return h;
}

EXPORT void ps2h_destroy(void *host) { free(host); }

void ps2h_gs_pending(uint8_t *host) { ((Host *)host)->gs_pending(); }

void ps2h_vblank(uint8_t *host) { ((Host *)host)->vblank(); }

int32_t ps2h_sector(uint8_t *host, uint32_t lba, uint8_t *to) {
    return ((Host *)host)->sector(lba, to);
}

/* Asks the host about a block of compiled code, see src/ps2/jit.slc. */
uint32_t ps2h_block(uint8_t *host, uint32_t which, uint32_t what, uint32_t pc,
                    uint32_t tag) {
    return ((Host *)host)->block(which, what, pc, tag);
}

/* The functions that compiled code calls take three numbers. The machine that
 * entered the code is the one they work on. */
#if defined(_MSC_VER)
static __declspec(thread) void *current;
#else
static _Thread_local void *current;
#endif

uint32_t ps2h_enter(uint8_t *machine, uint8_t *code, uint64_t entry) {
    void *before = current;
    current = machine;
    uint32_t why = ((uint32_t (*)(intptr_t))code)((intptr_t)entry);
    current = before;
    return why;
}

uint32_t ps2m_help_mfc0(void *m, uint32_t n);
void ps2m_help_div(void *m, uint32_t a, uint32_t b, uint32_t is_signed);
void ps2m_help_kick(void *m, uint32_t quad);
uint32_t ps2m_help_top(void *m, uint32_t n);
uint32_t ps2m_help_itop(void *m, uint32_t n);

static uint32_t mfc0(uint32_t n, uint32_t b, uint32_t c) {
    return ps2m_help_mfc0(current, n);
}

static uint32_t divide(uint32_t a, uint32_t b, uint32_t is_signed) {
    ps2m_help_div(current, a, b, is_signed);
    return 0;
}

static uint32_t kick(uint32_t quad, uint32_t b, uint32_t c) {
    ps2m_help_kick(current, quad);
    return 0;
}

static uint32_t top0(uint32_t a, uint32_t b, uint32_t c) {
    return ps2m_help_top(current, 0);
}

static uint32_t top1(uint32_t a, uint32_t b, uint32_t c) {
    return ps2m_help_top(current, 1);
}

static uint32_t itop0(uint32_t a, uint32_t b, uint32_t c) {
    return ps2m_help_itop(current, 0);
}

static uint32_t itop1(uint32_t a, uint32_t b, uint32_t c) {
    return ps2m_help_itop(current, 1);
}

static uint32_t nothing(uint32_t a, uint32_t b, uint32_t c) { return 0; }

typedef uint32_t (*Helper)(uint32_t, uint32_t, uint32_t);

/* The address of a helper: mfc0 and divide of the IOP, then the kick, top and
 * itop of VU0 and those of VU1. */
EXPORT intptr_t ps2h_helper(uint32_t which) {
    static const Helper helpers[] = {mfc0,  divide, nothing, top0,
                                     itop0, kick,   top1,    itop1};
    return (intptr_t)helpers[which];
}
