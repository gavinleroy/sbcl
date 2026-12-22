#include <stdint.h>
#include <signal.h>
#include <pthread.h>
#include <sys/mman.h>
#include <unistd.h>

/* Probe support on an unused page before GC. Afterwards only observe
 * residency, without reading the page or changing its contents. */
int parked_page_resident(void *page, int probe)
{
#ifdef MADV_ZERO
    int size = getpagesize();
    if (probe && madvise(page, size, MADV_ZERO)) return -1;
    char state;
    if (mincore(page, size, &state)) return -2;
    return !!(state & MINCORE_INCORE);
#else
    return -1;
#endif
}

/* Exercise the real guard without interrupting an allocator or calling
 * Lisp while pseudo-atomic. ARM64's PSEUDO-ATOMIC macro writes the low
 * word of NIL to the low half of pseudo_atomic_bits. Leave the high
 * (interrupted) half untouched. */
int check_effect_barrier(uintptr_t (*can_park)(uintptr_t), uintptr_t token,
                         volatile uint32_t *atomic, uintptr_t nil)
{
    sigset_t all, old;
    sigfillset(&all);
    if (pthread_sigmask(SIG_BLOCK, &all, &old)) return -1;
    int result = -1;
    if (!*atomic && can_park(token)) {
        *atomic = (uint32_t)nil;
        result = can_park(token) != 0;
        *atomic = 0;
    }
    if (pthread_sigmask(SIG_SETMASK, &old, NULL)) return -1;
    return result;
}
