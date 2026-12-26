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
} Host;

EXPORT void *ps2h_create(void (*gs_pending)(void), void (*vblank)(void),
                         int32_t (*sector)(uint32_t, uint8_t *)) {
    Host *h = malloc(sizeof(Host));
    if (h) *h = (Host){gs_pending, vblank, sector};
    return h;
}

EXPORT void ps2h_destroy(void *host) { free(host); }

void ps2h_gs_pending(uint8_t *host) { ((Host *)host)->gs_pending(); }

void ps2h_vblank(uint8_t *host) { ((Host *)host)->vblank(); }

int32_t ps2h_sector(uint8_t *host, uint32_t lba, uint8_t *to) {
    return ((Host *)host)->sector(lba, to);
}
