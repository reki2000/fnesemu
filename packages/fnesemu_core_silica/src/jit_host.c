/* What the recompiler of silica/jit needs of the system: memory for code, and
 * the features of the processor. */
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
#include <windows.h>
#if defined(_MSC_VER) && defined(_M_X64)
#include <intrin.h>
#endif
#else
#include <sys/mman.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <pthread.h>
#include <libkern/OSCacheControl.h>
#endif
#endif
#if (defined(__x86_64__) || defined(_M_X64)) && !defined(_MSC_VER)
#include <cpuid.h>
#endif

#if defined(__APPLE__)
/* Hardened processes permit one MAP_JIT region. Reserve one arena and reuse
 * fixed slots across CPU runtimes; publication remains thread-local. */
#define JIT_SLOT_SIZE ((uintptr_t)64 << 20)
#define JIT_SLOT_COUNT 32
static void *jit_arena;
static uint32_t jit_slots;
static pthread_mutex_t jit_mutex = PTHREAD_MUTEX_INITIALIZER;

static void *alloc_jit(intptr_t size) {
  if ((uintptr_t)size > JIT_SLOT_SIZE) return NULL;
  pthread_mutex_lock(&jit_mutex);
  if (!jit_arena) {
    void *p = mmap(NULL, JIT_SLOT_SIZE * JIT_SLOT_COUNT,
                  PROT_READ | PROT_WRITE | PROT_EXEC,
                  MAP_PRIVATE | MAP_ANONYMOUS | MAP_JIT, -1, 0);
    if (p != MAP_FAILED) jit_arena = p;
  }
  void *result = NULL;
  if (jit_arena) {
    for (unsigned i = 0; i < JIT_SLOT_COUNT; i++) {
      const uint32_t bit = UINT32_C(1) << i;
      if (!(jit_slots & bit)) {
        jit_slots |= bit;
        result = (char *)jit_arena + JIT_SLOT_SIZE * i;
        break;
      }
    }
  }
  pthread_mutex_unlock(&jit_mutex);
  return result;
}

static int free_jit(void *p) {
  pthread_mutex_lock(&jit_mutex);
  const uintptr_t offset = (uintptr_t)p - (uintptr_t)jit_arena;
  const int found = jit_arena && offset < JIT_SLOT_SIZE * JIT_SLOT_COUNT &&
                    offset % JIT_SLOT_SIZE == 0;
  if (found) {
    jit_slots &= ~(UINT32_C(1) << (offset / JIT_SLOT_SIZE));
    madvise(p, JIT_SLOT_SIZE, MADV_DONTNEED);
  }
  pthread_mutex_unlock(&jit_mutex);
  return found;
}
#endif

static int32_t cpu_features(void) {
#if defined(__x86_64__) || defined(_M_X64)
  uint32_t eax = 0, ebx = 0, ecx = 0, edx = 0;
#if defined(_MSC_VER)
  int regs[4];
  __cpuid(regs, 0);
  uint32_t max_leaf = (uint32_t)regs[0];
  if (max_leaf < 1) return 0;
  __cpuid(regs, 1);
  eax = (uint32_t)regs[0];
  ebx = (uint32_t)regs[1];
  ecx = (uint32_t)regs[2];
  edx = (uint32_t)regs[3];
#else
  uint32_t max_leaf = __get_cpuid_max(0, NULL);
  if (max_leaf < 1) return 0;
  __cpuid(1, eax, ebx, ecx, edx);
#endif
  (void)eax;
  (void)ebx;
  (void)edx;
  int32_t features = 0;
  if (ecx & (1u << 20)) features |= 16; /* SSE4.2 */
  /* OSXSAVE (bit 27) and AVX (bit 28) are required before reading XCR0. */
  if ((ecx & ((1u << 27) | (1u << 28))) != ((1u << 27) | (1u << 28))) {
    return features;
  }
  uint32_t xcr0 = 0;
#if defined(_MSC_VER) && !defined(__clang__)
  xcr0 = (uint32_t)_xgetbv(0);
#else
  uint32_t xhi = 0;
  __asm__ volatile(".byte 0x0f, 0x01, 0xd0" : "=a"(xcr0), "=d"(xhi) : "c"(0));
  (void)xhi;
#endif
  /* OS must save both XMM (bit 1) and YMM (bit 2) register state. */
  if ((xcr0 & 0x6u) != 0x6u) return features;
  if (ecx & (1u << 12)) features |= 2; /* FMA */
  if (max_leaf >= 7) {
    uint32_t ebx7 = 0;
#if defined(_MSC_VER)
    __cpuidex(regs, 7, 0);
    ebx7 = (uint32_t)regs[1];
#else
    uint32_t eax7 = 0, ecx7 = 0, edx7 = 0;
    __cpuid_count(7, 0, eax7, ebx7, ecx7, edx7);
    (void)eax7;
    (void)ecx7;
    (void)edx7;
#endif
    if (ebx7 & (1u << 5)) features |= 1; /* AVX2 */
  }
  return features;
#else
  return 0;
#endif
}

uint8_t *fsc_pages(uint64_t size, bool code) {
  (void)code;
#if defined(_WIN32)
  return VirtualAlloc(NULL, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
#else
  int flags = MAP_PRIVATE | MAP_ANONYMOUS;
  int prot = PROT_READ | PROT_WRITE;
#if defined(__APPLE__)
  if (code) return alloc_jit(size);
#endif
  void *p = mmap(NULL, size, prot, flags, -1, 0);
  return p == MAP_FAILED ? NULL : p;
#endif
}

void fsc_free_pages(uint8_t *p, uint64_t size) {
  (void)size;
#if defined(_WIN32)
  VirtualFree(p, 0, MEM_RELEASE);
#else
#if defined(__APPLE__)
  if (free_jit(p)) return;
#endif
  munmap(p, size);
#endif
}

/* Copies code to its place and makes it executable. */
bool fsc_publish(uint8_t *target, const uint8_t *source, uint64_t size) {
#if defined(__APPLE__)
#if defined(__aarch64__)
  pthread_jit_write_protect_np(0);
#endif
  memcpy(target, source, size);
  sys_icache_invalidate(target, size);
#if defined(__aarch64__)
  pthread_jit_write_protect_np(1);
#endif
  return true;
#elif defined(_WIN32)
  DWORD old;
  if (!VirtualProtect(target, size, PAGE_READWRITE, &old)) return false;
  memcpy(target, source, size);
  if (!VirtualProtect(target, size, PAGE_EXECUTE_READ, &old)) return false;
  return FlushInstructionCache(GetCurrentProcess(), target, size) != 0;
#else
  const uintptr_t page = (uintptr_t)getpagesize();
  const uintptr_t start = (uintptr_t)target & ~(page - 1);
  const uintptr_t end = ((uintptr_t)target + size + page - 1) & ~(page - 1);
  if (mprotect((void *)start, end - start, PROT_READ | PROT_WRITE)) return false;
  memcpy(target, source, size);
  __builtin___clear_cache((char *)target, (char *)target + size);
  return mprotect((void *)start, end - start, PROT_READ | PROT_EXEC) == 0;
#endif
}

/* FSC_CPU=sse hides AVX, and FSC_CPU=scalar SSE4.2 too, to test the code for
 * such processors. */
uint32_t fsc_host_features(void) {
  uint32_t features = (uint32_t)cpu_features();
  const char *cpu = getenv("FSC_CPU");
  if (cpu && !strcmp(cpu, "sse")) features &= 16;
  if (cpu && !strcmp(cpu, "scalar")) features = 0;
#if defined(_WIN32)
  features |= 4;
#endif
#if defined(__x86_64__) || defined(_M_X64)
  features |= 8;
#endif
  return features;
}

/* The language has no calls through a pointer. */
uint32_t fsc_enter(uint8_t *code, uint64_t entry) {
  return ((uint32_t(*)(uint64_t))(uintptr_t)code)(entry);
}
