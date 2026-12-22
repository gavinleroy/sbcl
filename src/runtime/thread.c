/*
 * This software is part of the SBCL system. See the README file for
 * more information.
 *
 * This software is derived from the CMUCL system, which was
 * written at Carnegie Mellon University and released into the
 * public domain. The software is in the public domain and is
 * provided with absolutely no warranty. See the COPYING and CREDITS
 * files for more information.
 */
#ifdef __linux__
#define _GNU_SOURCE // for pthread_setname_np()
#endif
#include "genesis/sbcl.h"

#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#ifndef LISP_FEATURE_WIN32
#include <sched.h>
#endif
#include <stddef.h>
#include <errno.h>
#include <sys/types.h>
#ifndef LISP_FEATURE_WIN32
#include <sys/wait.h>
#endif
#ifdef ZSTD_STATIC_LINKING_ONLY
#include <zstd.h>
#endif

#include "runtime.h"
#include "thread.h"
#include "genesis/thread.h"
#include "arch.h"
#include "target-arch-os.h"
#include "os.h"
#include "globals.h"
#include "genesis/cons.h"
#include "genesis/symbol.h"
#include "genesis/instance.h"
#include "genesis/vector.h"
#ifdef LISP_FEATURE_SB_EFFECTS
#include "genesis/unwind-block.h"
#endif
#include "interr.h"             /* for lose() */
#include "gc-assert.h"
#include "gc.h"
#include "pseudo-atomic.h"
#include "interrupt.h"
#include "lispregs.h"

#ifdef LISP_FEATURE_SB_THREAD

#if defined LISP_FEATURE_OPENBSD || defined LISP_FEATURE_FREEBSD || defined LISP_FEATURE_DRAGONFLY
#include <pthread_np.h>
#endif

#ifdef LISP_FEATURE_SUNOS
#include <thread.h>
#endif
#endif

#ifdef LISP_FEATURE_SB_THREAD

#ifdef LISP_FEATURE_WIN32
CRITICAL_SECTION all_threads_lock;
static CRITICAL_SECTION recyclebin_lock;
static CRITICAL_SECTION in_gc_lock;
#else
pthread_mutex_t all_threads_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t recyclebin_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t in_gc_lock = PTHREAD_MUTEX_INITIALIZER;
#endif

#endif

#if defined(LISP_FEATURE_X86) || defined(LISP_FEATURE_X86_64)
extern lispobj call_into_lisp_first_time(lispobj fun, lispobj *args, int nargs);
#endif

#if defined LISP_FEATURE_DARWIN && defined LISP_FEATURE_X86_64
/* Run the initial thread on the control stack the OS gave us, rather than
 * a stack made by alloc_thread_struct. There is no interface to inform the
 * OS of a custom stack for the main thread, and without such interface,
 * various system APIs are less than happy if you do change your stack */
#define RUN_MAIN_THREAD_ON_OS_STACK
#include <pthread.h> // for pthread_get_stackaddr_np() even if #-sb-thread
#endif

#ifdef ZSTD_STATIC_LINKING_ONLY
static bool asan_cleanup_called;
#endif
static void
link_thread(struct thread *th)
{
#ifdef ZSTD_STATIC_LINKING_ONLY
    if (!asan_cleanup_called) {
    /* A thread has a preallocated dcontext if and only if it is in all_threads,
     * unless cleanup has already been called, in which case we just hope that
     * no backtrace occurs thereafter, or else that allocating a context
     * just-in-time (in decompress_vector) works, which it may not */
        struct extra_thread_data *extra_data = thread_extra_data(th);
        gc_assert(!extra_data->zstd_dcontext);
        extra_data->zstd_dcontext = ZSTD_createDCtx();
    }
#endif
    if (all_threads) all_threads->prev=th;
    th->next=all_threads;
    th->prev=0;
    all_threads=th;
}

#ifdef LISP_FEATURE_SB_THREAD
static void
unlink_thread(struct thread *th)
{
#ifdef ZSTD_STATIC_LINKING_ONLY
    struct extra_thread_data *extra_data = thread_extra_data(th);
    if (extra_data->zstd_dcontext) ZSTD_freeDCtx(extra_data->zstd_dcontext);
    extra_data->zstd_dcontext = 0;
#endif
    if (th->prev)
        th->prev->next = th->next;
    else
        all_threads = th->next;
    if (th->next)
        th->next->prev = th->prev;
}

#if HAVE_GC_STW_SIGNAL


#endif /* sb-safepoint */
#endif /* sb-thread */

/* Our futex-based lisp mutex needs an OS-assigned unique ID.
 * A futex lock word is 4 bytes on our supported platforms, and so is the thread ID,
 * so this works out fine. The pthread ID is not an acceptable substitute.
 * (#+win32 can have WaitOnAddress use an 8-byte value, but we don't)
 */
int sb_get_os_thread_id()
{
    int tid = sb_GetTID();
#ifdef LISP_FEATURE_SB_FUTEX
    // If no futexes, don't need or want to assert that the TID is valid.
    // (macOS etc)
    gc_assert(tid != 0);
#endif
    return tid;
}

// Because creation is synchronized by *MAKE-THREAD-LOCK*
// we only need a single 'attributes' object.
#if defined LISP_FEATURE_SB_THREAD && !defined LISP_FEATURE_WIN32
pthread_attr_t new_lisp_thread_attr;
#define init_shared_attr_object() (pthread_attr_init(&new_lisp_thread_attr)==0)
#else
#define init_shared_attr_object() (1)
#endif

#ifndef LISP_FEATURE_SB_THREAD
#define ASSOCIATE_OS_THREAD(thread) { /*do nothing */ }
#elif defined LISP_FEATURE_WIN32
#define ASSOCIATE_OS_THREAD(thread) \
    DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), \
                    GetCurrentProcess(), (LPHANDLE)&thread->os_thread, 0, TRUE, \
                    DUPLICATE_SAME_ACCESS)
#elif defined LISP_FEATURE_GS_SEG
#include <asm/prctl.h>
#include <sys/prctl.h>
extern int arch_prctl(int code, unsigned long *addr);
#define ASSOCIATE_OS_THREAD(thread) arch_prctl(ARCH_SET_GS, (uword_t*)thread), \
      thread->os_thread = pthread_self()
#else
#define ASSOCIATE_OS_THREAD(thread) thread->os_thread = pthread_self()
#endif

#ifdef LISP_FEATURE_WIN32
// Need a function callable from assembly code, where the inline one won't do.
void* read_current_thread() {
  return get_sb_vm_thread();
}
#endif

#if defined LISP_FEATURE_DARWIN && defined LISP_FEATURE_SB_THREAD
extern pthread_key_t ignore_stop_for_gc;
#endif

int show_gc_stats, n_gcs_done; // these may or may not get updated, it doesn't matter
#if !defined COLLECT_GC_STATS && \
  defined LISP_FEATURE_LINUX && defined LISP_FEATURE_SB_THREAD && defined LISP_FEATURE_64_BIT
#define COLLECT_GC_STATS
#endif
#ifdef COLLECT_GC_STATS
__attribute__((unused)) static struct timespec gc_start_time;
__attribute__((unused)) static long stw_elapsed,
    stw_min_duration = LONG_MAX, stw_max_duration, stw_sum_duration,
    gc_min_duration = LONG_MAX, gc_max_duration, gc_sum_duration;
static void summarize_gc_stats(void) {
    // TODO: also collect things like number of root pages,bytes scanned
    // and number of pages,bytes copied on average per GC cycle.
    if (show_gc_stats && n_gcs_done)
        fprintf(stderr,
                "\nGC: stw_delay=%ld,%ld,%ld \u00B5s (min,avg,max) pause=%ld,%ld,%ld \u00B5s (sum=%ld) over %d GCs\n",
                stw_min_duration/1000, stw_sum_duration/n_gcs_done/1000, stw_max_duration/1000,
                gc_min_duration/1000, gc_sum_duration/n_gcs_done/1000, gc_max_duration/1000,
                gc_sum_duration/1000, n_gcs_done);
}
void reset_gc_stats() { // after sb-posix:fork
    stw_min_duration = LONG_MAX; stw_max_duration = stw_sum_duration = 0;
    gc_min_duration = LONG_MAX; gc_max_duration = gc_sum_duration = 0;
    n_gcs_done = 0;
    show_gc_stats = 1; // won't show if never called reset
}
#endif

/* If the C runtime is compiled with --fsanitize=address, the sanitizer can falsely report
 * that all the threads running at exit have leaked a zstd_dcontext.
 * While it's possible to make the sanitizer shut up about particular allocations,
 * you need to know the size in order to pass it to the unpoisoning routine.
 * The allocator of the ZSTD context object is opaque; we don't know the size.
 * Interestingly the sanitizer does not complain about the thread structure per se,
 * and I think that's because it does not track mmap().
 * I wanted to register this function using atexit() but apparently that's not soon enough
 * to solve the problem. It has to to be called by *EXIT-HOOKS* instead */
void asan_lisp_thread_cleanup() {
    ignore_value(mutex_acquire(&all_threads_lock));
#if defined ADDRESS_SANITIZER && defined ZSTD_STATIC_LINKING_ONLY
    asan_cleanup_called = 1;
    struct thread* th;
    for_each_thread(th) {
        struct extra_thread_data *extra_data = thread_extra_data(th);
        void* dctx = extra_data->zstd_dcontext;
        if (dctx && __sync_bool_compare_and_swap(&extra_data->zstd_dcontext, dctx, 0))
            ZSTD_freeDCtx(dctx);
    }
#endif
    ignore_value(mutex_release(&all_threads_lock));
}

#ifdef LISP_FEATURE_SB_THREAD
static void unregister_thread(struct thread *, init_thread_data *);
#ifdef LISP_FEATURE_SB_EFFECTS
static void free_cached_stack(struct thread *);
#endif
#else
#define unregister_thread(dummy1,dummy2)
#endif

/* Consing an SB-THREAD:THREAD instance from C for each thread would be ideal because:
 * 1. Generally the representation of a thread that *MUST* exist is the Lisp object,
 *    despite the backing memory being freed. Unfortunately, the main thread violated
 *    this during startup, as it has backing memory without a thread_instance.
 * 2. In a new yieldpoint implementation (WIP), some logic requires a pthread mutex
 *    (or Windows equivalent) in each 'struct thread' for mediating access.
 *    This can cause a lock ordering problem (i.e. deadlock) if, to manipulate a thread
 *    from Lisp, both the Lisp mutex and C mutex are needed. There should be exactly one
 *    lock per thread, and it belongs to the thread manifestation that always exists.
 *    This poses difficulties if the main thread's instance is missing for even a moment.
 * 3. Possibly we could eliminate the duplicated os_thread slot,
 *    which is a source of confusion if nothing else.
 */
static lispobj cons_lisp_thread(struct thread* thread)
{
    struct alloc_region* r = THREAD_ALLOC_REGION(thread, mixed);
    struct thread_instance* instance
        = (void*)gc_general_alloc(r, ALIGN_UP(sizeof (struct thread), 2*N_WORD_BYTES),
                                  PAGE_TYPE_MIXED);
    int payload_len = (sizeof *instance >> WORD_SHIFT) - 1;
    instance->header = (payload_len << INSTANCE_LENGTH_SHIFT) | INSTANCE_WIDETAG;
    instance->_name = NIL;
    instance->ephemeral_p = NIL;
    instance->uw_primitive_thread = (lispobj)thread;
#ifdef LISP_FEATURE_UNIX
    instance->uw_os_thread = (lispobj)thread->os_thread;
#endif
    instance->uw_control_stack_start = (lispobj)thread->control_stack_start;
    instance->uw_control_stack_end = (lispobj)thread->control_stack_end;
    instance->_visible = make_fixnum(1);
    instance->interruptions = NIL;
    instance->waiting_for = NIL;
#ifndef LISP_FEATURE_64_BIT
    instance->sw_observed_internal_real_time_delta_millisec = 0x7FFFFFFF;
    instance->internal_real_time = NIL;
#endif
    instance->alloc_histogram = NIL;
#ifdef LISP_FEATURE_X86_64
    struct vector* v = (void*)gc_general_alloc(r, (2+ALLOC_HISTOGRAM_WORDS)*N_WORD_BYTES,
                                               PAGE_TYPE_MIXED);
    v->header = SIMPLE_ARRAY_UNSIGNED_BYTE_64_WIDETAG;
    v->length_ = make_fixnum(ALLOC_HISTOGRAM_WORDS);
    instance->alloc_histogram = make_lispobj(v, OTHER_POINTER_LOWTAG);
#endif
    return make_lispobj(instance, INSTANCE_POINTER_LOWTAG);
}

#ifdef LISP_FEATURE_64_BIT
#  define SET_LISPTHREAD_TID(x) x->os_tid = make_fixnum(sb_get_os_thread_id())
#else // it's a raw slot
#  define SET_LISPTHREAD_TID(x) x->uw_os_tid = sb_get_os_thread_id()
#endif

static int os_thread_init(struct thread *thread)
{
    if (!arch_os_thread_init(thread)) return 0;
#ifdef MEMORY_SANITIZER
    extern __thread unsigned long __msan_param_tls[];
    thread->msan_param_tls = (uword_t)&__msan_param_tls[0];
#endif
    /* Signal handlers are run on the control stack, so if it is exhausted
     * we had better use an alternate stack for whatever signal tells us
     * we've exhausted it */
    /* Asan seems to think it should call munmap() on the alternate signal stack because
     * it believes that it - and only it - called sigaltstack to begin with, due to:
     *   COMMON_FLAG(bool, use_sigaltstack, true,
     *               "If set, uses alternate stack for signal handling.")
     * in llvm-project/compiler-rt/lib/sanitizer_common/sanitizer_flags.inc
     * and
     *   if (common_flags()->use_sigaltstack) SetAlternateSignalStack();
     * which picks a kernel-assigned address. This ocurs before we get here.
     *
     * I suppose when running SBCL, you're supposed to pass a sanitizer flag,
     * but how would users know? Our choices are either to avoid using our own altstack,
     * or undo our altstack and put it back to the ASan-specified stack just before the
     * thread is joined. The consequence of doing otherwise is to see the sanitizer
     * trip over its own shoelaces after we've freed a thread struct, then it queries
     * the OS for the altstack and frees that, which is a double-free, leading to:
#0  __sanitizer::ReportMunmapFailureAndDie () at third_party/llvm/llvm-project/compiler-rt/lib/sanitizer_common/sanitizer_common.cpp:67
#1  0x0000000000364b3d in __sanitizer::UnmapOrDie () at third_party/llvm/llvm-project/compiler-rt/lib/sanitizer_common/sanitizer_posix.cpp:62
#2  0x00000000003662df in __sanitizer::UnsetAlternateSignalStack () at third_party/llvm/llvm-project/compiler-rt/lib/sanitizer_common/sanitizer_posix_libcdep.cpp:210
#3  0x000000000034aceb in __asan::AsanThread::Destroy () at third_party/llvm/llvm-project/compiler-rt/lib/asan/asan_thread.cpp:135
#4  0x00007f33072f0271 in __GI___nptl_deallocate_tsd () at ./nptl/nptl_deallocate_tsd.c:73
#5  __GI___nptl_deallocate_tsd () at ./nptl/nptl_deallocate_tsd.c:22
#6  0x00007f33072f2a4e in start_thread (arg=<optimized out>) at ./nptl/pthread_create.c:456
#7  0x00007f33073707b8 in __GI___clone3 () at ../sysdeps/unix/sysv/linux/x86_64/clone3.S:78
     *
     * In trying to track this down, I did first attempt to completely disable signal stacks,
     * and then due to another bug I caused (in trying to use FORMAT after streams were closed)
     * I got a stack overflow, and the sanitizer didn't help.*/
#if !defined LISP_FEATURE_WIN32 && \
     defined LISP_FEATURE_C_STACK_IS_CONTROL_STACK && !defined ADDRESS_SANITIZER
    stack_t sigstack;
    sigstack.ss_sp    = calc_altstack_base(thread);
    sigstack.ss_flags = 0;
    sigstack.ss_size  = (char*)calc_altstack_end(thread) - (char*)sigstack.ss_sp;
    if (sigaltstack(&sigstack, 0) < 0)
        lose("Cannot sigaltstack: %s", strerror(errno));
#endif
    return 1;
}

#ifdef RUN_MAIN_THREAD_ON_OS_STACK
static void determine_native_stack_range(struct thread* th, void *stack_end)
{
    pthread_t self = pthread_self();
    size_t stack_size = pthread_get_stacksize_np(self);
    // The initial thread can't have a larger stack than the OS gave it.
    // Fail if we have to, rather than do something other than requested.
    if (thread_control_stack_size >= stack_size)
        lose("Specified control stack size (%u bytes) must not exceed"
             " initial thread's stack size (%lu bytes)",
             thread_control_stack_size, (unsigned long)stack_size);
    th->control_stack_start =
        (lispobj*)((char*)pthread_get_stackaddr_np(self) - thread_control_stack_size);
    th->control_stack_end = stack_end;
#ifndef LISP_FEATURE_SB_THREAD
    SYMBOL(CONTROL_STACK_START)->value = (lispobj)th->control_stack_start;
    SYMBOL(CONTROL_STACK_END)->value = (lispobj)th->control_stack_end;
#endif
    protect_control_stack_hard_guard_page(1, th);
    protect_control_stack_guard_page(1, th);
}
#endif

void create_main_lisp_thread(lispobj function) {
#ifdef LISP_FEATURE_WIN32
    InitializeCriticalSection(&all_threads_lock);
    InitializeCriticalSection(&recyclebin_lock);
    InitializeCriticalSection(&in_gc_lock);
#endif
#ifdef RUN_MAIN_THREAD_ON_OS_STACK
    struct thread *th = alloc_thread_struct(0, 0);
#else
    struct thread *th = alloc_thread_struct(0, thread_control_stack_size);
#endif
    if (!th || !os_thread_init(th) || !init_shared_attr_object())
        lose("can't create initial thread");
    th->sprof_enable = make_fixnum(1);
#if defined LISP_FEATURE_SB_THREAD && !defined LISP_FEATURE_GCC_TLS && !defined LISP_FEATURE_WIN32
    pthread_key_create(&current_thread, 0);
#endif
#if defined LISP_FEATURE_DARWIN && defined LISP_FEATURE_SB_THREAD
    pthread_key_create(&ignore_stop_for_gc, 0);
#endif

    ASSOCIATE_OS_THREAD(th);
    ASSIGN_CURRENT_THREAD(th);
#if THREADS_USING_GCSIGNAL && \
    (defined LISP_FEATURE_PPC || defined LISP_FEATURE_PPC64 || defined LISP_FEATURE_ARM64 || defined LISP_FEATURE_RISCV) || defined(LISP_FEATURE_LOONGARCH64)
    /* SIG_STOP_FOR_GC defaults to blocked on PPC? */
    unblock_gc_stop_signal();
#endif
    link_thread(th);
#ifdef RUN_MAIN_THREAD_ON_OS_STACK
    // cons_lisp_thread copies the stack range to the SB-THREAD:THREAD so we need
    // the values to be valid now.
    determine_native_stack_range(th, __builtin_frame_address(0));
#endif
    th->lisp_thread = cons_lisp_thread(th);
    SET_LISPTHREAD_TID(LISPTHREAD(th));

#ifdef COLLECT_GC_STATS
    atexit(summarize_gc_stats);
#endif
    /* WIN32 has a special stack arrangement, calling
     * call_into_lisp_first_time will put the new stack in the middle
     * of the current stack */
#if (defined LISP_FEATURE_X86 || defined LISP_FEATURE_X86_64) \
    && !defined LISP_FEATURE_WIN32 && !defined RUN_MAIN_THREAD_ON_OS_STACK
    call_into_lisp_first_time(function, NULL, 0);
#else
    funcall0(function);
#endif
    // If we end up returning (when used as shared library), clean up the initial thread.
    unregister_thread(th, NULL);
}

void sb_posix_after_fork() { // for use by sb-posix:fork
    struct thread* th = get_sb_vm_thread();
    // There's no reason for a GC to occur, so this use of th->lisp_thread
    // is OK for precise GC.
    SET_LISPTHREAD_TID(LISPTHREAD(th));
#ifdef LISP_FEATURE_DARWIN
    extern void darwin_reinit();
    darwin_reinit();
#endif
#ifdef LISP_FEATURE_MARK_REGION_GC
    extern void thread_pool_init();
    thread_pool_init();
#endif
}

#ifdef LISP_FEATURE_SB_THREAD
/* Note: scribble must be stack-allocated */
static void
init_new_thread(struct thread *th,
                init_thread_data __attribute__((unused)) *scribble)
{

    ASSIGN_CURRENT_THREAD(th);
    if (!os_thread_init(th)) {
        /* FIXME: handle error */
        lose("os_thread_init failed");
    }

    /* Since GC can only know about this thread from the all_threads
     * list and we're just adding this thread to it, there is no
     * danger of deadlocking even with SIG_STOP_FOR_GC blocked (which
     * it is not). */
#if defined(LISP_FEATURE_SB_SAFEPOINT) || defined(LISP_FEATURE_NONSTOP_FOREIGN_CALL)
    csp_around_foreign_call(th) = (lispobj)scribble;
#endif
    __attribute__((unused)) int lock_ret = mutex_acquire(&all_threads_lock);
    gc_assert(lock_ret);
    link_thread(th);
    ignore_value(mutex_release(&all_threads_lock));

    /* Kludge: Changed the order of some steps between the safepoint/
     * non-safepoint versions of this code.  Can we unify this more?
     */
#ifdef LISP_FEATURE_SB_SAFEPOINT
    WITH_GC_STATE_LOCK {
        gc_state_wait(GC_NONE);
    }
    push_gcing_safety(&scribble->safety);
#endif
}

static void
unregister_thread(struct thread *th,
                  init_thread_data __attribute__((unused)) *scribble)
{
    block_blockable_signals(0);
#ifdef LISP_FEATURE_SB_EFFECTS
    // Also covers foreign threads whose thread struct can be recycled.
    free_cached_stack(th);
#endif
#ifdef LISP_FEATURE_PERMGEN
    lispobj my_remset = th->remset;
    if (my_remset) {
        lispobj tail = remset_transfer_list;
        while (1) {
            VECTOR(my_remset)->data[1] = tail;
            lispobj actual_old = __sync_val_compare_and_swap(
                &remset_transfer_list, tail, my_remset);
            if (actual_old == tail) break;
            tail = actual_old;
        }
        th->remset = 0;
    }
#endif
    /* Here's a thought: if this structure was for a native thread doing call-in
     * and so we're about to toss this into the recycle bin, what if we didn't
     * consume the remainder of all open regions but instead just kept them?
     * A subsequent call-in which reuses this structure could own the same open
     * regions if no GC ran in the meantime. If GC does need to run,
     * it should close TLABs of all thread structures in the recycle bin */
    gc_close_thread_regions(th, LOCK_PAGE_TABLE|CONSUME_REMAINDER);

#ifdef LISP_FEATURE_SB_SAFEPOINT
    if (scribble)
      pop_gcing_safety(&scribble->safety);
#else
    /* This state change serves to "acknowledge" any stop-the-world
     * signal received while the STOP_FOR_GC signal is blocked */
    set_thread_state(th, STATE_DEAD, 1);
#endif
    /* SIG_STOP_FOR_GC is blocked and GC might be waiting for this
     * thread, but since we are either exiting lisp code as a lisp
     * thread that is dying, or exiting lisp code to return to
     * former status as a C thread, it won't wait long. */
    __attribute__((unused)) int lock_ret = mutex_acquire(&all_threads_lock);
    gc_assert(lock_ret);
    unlink_thread(th);
    lock_ret = mutex_release(&all_threads_lock);
    gc_assert(lock_ret);

    arch_os_thread_cleanup(th);

    __attribute__((unused)) struct extra_thread_data *extra_data = thread_extra_data(th);
#ifdef LISP_FEATURE_UNIX
    os_sem_destroy(&extra_data->sprof_sem);
#endif
#if HAVE_GC_STW_SIGNAL
    os_sem_destroy(&extra_data->state_sem);
    os_sem_destroy(&extra_data->state_not_running_sem);
    os_sem_destroy(&extra_data->state_not_stopped_sem);
#endif

#if defined(LISP_FEATURE_WIN32)
    int i;
    for (i = 0; i<NUM_PRIVATE_EVENTS; ++i)
        CloseHandle(extra_data->private_events[i]);
    SOCKET wake_r = extra_data->wake_read;
    if (wake_r != INVALID_SOCKET) {
      closesocket(wake_r);
      closesocket(extra_data->wake_write);
      extra_data->wake_read = INVALID_SOCKET;
      extra_data->wake_write = INVALID_SOCKET;
    }
#endif
    /* Thread structs are reused and their guard pages are not
     * reestablished. */
    if (!th->state_word.control_stack_guard_page_protected)
        reset_thread_control_stack_guard_page(th);
    if (!th->state_word.alien_stack_guard_page_protected)
        reset_thread_alien_stack_guard_page(th);
    if (!th->state_word.binding_stack_guard_page_protected)
        reset_thread_binding_stack_guard_page(th);

    /* Undo the association of the current pthread to its `struct thread',
     * such that we can call get_sb_vm_thread() later in this
     * thread and cleanly get back NULL. */
    /* FIXME: what if, after we blocked signals, someone uses INTERRUPT-THREAD
     * on this thread? It's no longer a lisp thread; I suspect the signal
     * will be redirected to a lisp thread.
     * Can anything else go wrong with other signals? Nothing else should
     * direct signals specifically to this thread. Per-process signals are ok
     * because the kernel picks a thread in which a signal isn't blocked */
    ASSIGN_CURRENT_THREAD(NULL);
}

/* this is the first thing that runs in the child (which is why the
 * silly calling convention).  Basically it calls the user's requested
 * lisp function after doing arch_os_thread_init and whatever other
 * bookkeeping needs to be done
 */
#ifdef LISP_FEATURE_WIN32
__stdcall unsigned int new_thread_trampoline(LPVOID arg)
#else
void* new_thread_trampoline(void* arg)
#endif
{
    struct thread* th = arg;

    // done in create_lisp_thread, ASSOCIATE_OS_THREAD does DuplicateHandle, leaking the original
#ifndef LISP_FEATURE_WIN32
    ASSOCIATE_OS_THREAD(th);
#endif

#ifdef LISP_FEATURE_SB_SAFEPOINT
    init_thread_data scribble;
    // This "scribble" thing is really quite pointless because the original sigset_t
    // was passed in the thread's startup info (unless no signals at all were blocked).
    // And when terminating, why does anyone care what the signal mask was???
    // Well, there's a big "however": '&scribble' is no mere pass-by-reference arg-
    // it is actually used as an approximation of the C stack pointer.
#define SCRIBBLE &scribble
#else
#define SCRIBBLE 0
#endif
    // 'th->lisp_thread' remains valid despite not being in all_threads
    // due to the pinning via *STARTING-THREADS*.
    struct thread_instance *lispthread = (void*)native_pointer(th->lisp_thread);
    if (lispthread->ephemeral_p == LISP_T) th->state_word.user_thread_p = 0;

    struct vector* startup_info = VECTOR(lispthread->startup_info); // 'lispthread' is pinned
    gc_assert(header_widetag(startup_info->header) == SIMPLE_VECTOR_WIDETAG);
    lispobj startfun = startup_info->data[0]; // 'startup_info' is pinned
    gc_assert(functionp(startfun));
    // GC can benefit from knowing the _effective_ end of the ambiguous root range.
    // Nothing at a higher address than &arg needs to be scanned for ambiguous roots.
    // For x86 + linux this optimization skips over about 800 words in the stack scan,
    // and for x86-64 it skip about 550 words as observed via:
    // fprintf(stderr, "%d non-lisp stack words\n",
    //                 (int)((lispobj*)th->control_stack_end - (lispobj*)&arg));
    // ADDRESS_SANITIZER doesn't allow this optimization.
    // Both of these assertions fail with the sanitizer enabled:
    //    gc_assert(th->control_stack_start <= (lispobj*)&arg
    //              && (lispobj*)&arg <= th->control_stack_end);
    //    gc_assert(th->control_stack_start <= (lispobj*)&startup_info
    //              && (lispobj*)&startup_info <= th->control_stack_end);
    // It seems to subvert the "&" and "*" operators in a way that only it understands,
    // while the stack pointer register is unperturbed.
    // (gencgc takes '&raise' for the current thread, but it disables the sanitizers)
    //
    // A stop-for-GC signal that hits after init_new_thread() releases the all_threads lock
    // and returns control here needs to see in the interrupt context a stack pointer
    // strictly below the computed th->control_stack_end. So make sure the value we pick
    // is strictly above any value of SP that the interrupt context could have.
#if defined LISP_FEATURE_C_STACK_IS_CONTROL_STACK && !defined ADDRESS_SANITIZER \
    && !defined LISP_FEATURE_SB_SAFEPOINT
    th->control_stack_end = (lispobj*)&arg + 1;
#endif
    init_new_thread(th, SCRIBBLE);
    /* On any platform using MMU-based protection to track dirty GC cards, assigning
     * a slot of 'lispthread' MUST NOT occur until after init_new_thread so that this
     * thread is considered to be "in lisp". Otherwise, if GC occurs just prior to
     * new_thread_trampoline, and write-protects the thread instance, this store will
     * fault, and the SIGSEGV handler would consider it in foreign code, and croak */
    SET_LISPTHREAD_TID(LISPTHREAD(th));

    // Passing the untagged pointer ensures 2 things:
    // - that the pinning mechanism works as designed, and not just by accident.
    // - that the initial stack does not contain a lisp pointer after it is not needed.
    //   (a regression test asserts that not even a THREAD instance is on the stack)
    funcall1(startfun, (lispobj)lispthread); // both pinned
    // Close the GC region and unlink from all_threads
    unregister_thread(th, SCRIBBLE);

    return 0;
}


// This receives a VECTOR-SAP
void sb_set_os_thread_name(char* name)
{
    __attribute__((unused)) struct vector* v = (void*)(name - offsetof(struct vector,data));
    /* Potentially set the externally-visible name of this thread,
     * and for a whole pile of crazy, look at get_max_thread_name_length_impl() in
     * https://github.com/llvm-mirror/llvm/blob/394ea6522c69c2668bf328fc923e1a11cd785265/lib/Support/Unix/Threading.inc
     * which among other things, suggests that Linux might not even have the syscall */
#ifdef LISP_FEATURE_LINUX
    /* "The thread name is a meaningful C language string, whose length is
     *  restricted to 16 characters, including the terminating null byte ('\0').
     *  The pthread_setname_np() function can fail with the following error:
     *  ERANGE The length of the string ... exceeds the allowed limit." */
    if (vector_len(v) <= 15) pthread_setname_np(pthread_self(), name);
#endif
#ifdef LISP_FEATURE_NETBSD
    /* This constant is an upper bound on the length including the NUL.
     * Exceeding it will fail the call. It happens to be 32.
     * Also, don't want to printf-format a name containing a '%' */
    if (vector_len(v) < PTHREAD_MAX_NAMELEN_NP) pthread_setname_np(pthread_self(), "%s", name);
#endif
#if defined LISP_FEATURE_FREEBSD || defined LISP_FEATURE_OPENBSD
    /* Some places document that the length limit is either 16 or 32,
     * but my testing showed that 12.1 seems to accept any length */
    pthread_set_name_np(pthread_self(), name);
#endif
#if defined LISP_FEATURE_DARWIN && defined LISP_FEATURE_OS_PROVIDES_PTHREAD_SETNAME_NP
    if (vector_len(v) < 64) pthread_setname_np(name);
#endif
}

#ifdef LISP_FEATURE_OS_THREAD_STACK
extern void* funcall1_switching_stack(void*, void *(*fun)(void *));

void* new_thread_trampoline_switch_stack(void* th) {
    return funcall1_switching_stack(th, new_thread_trampoline);
}

#ifdef LISP_FEATURE_SB_EFFECTS
/* The bridge outlives individual calls of the Lisp driver. Exactly one
 * side is parked in the GC list. The other uses the thread's normal roots.
 * Native addresses stay private to the owning thread. */
struct stack_bridge {
    struct stack_segment parked;
    // NEWER and ROOT_NEWER are back links, so that a thread with many
    // parked stacks can unlink one without visiting the others.
    struct stack_bridge *previous, *newer, *owner;
    struct stack_segment *root_newer;
    lispobj *control_limit, *alien_start, *alien_pointer;
    lispobj catches, cleanups, entry, pins;
    void *sp;
    sigset_t mask;
    char *memory;
    size_t size;
    uword_t token;
    bool suspended, cacheable;
    // In the cache: how many mappings this one and its PREVIOUS chain hold.
    int cached;
    enum { STACK_RUNNING, STACK_RETURNING } state;
};

extern void switch_effect_stack(void **save_sp, void *new_sp, void (*start)(void));

/* The bridges that are not suspended come first, most recently attached
 * first. They form the chain of attached stacks. Suspended ones follow. */
static struct stack_bridge *active_bridge(struct thread *th)
{
    struct stack_bridge *b = th->stack_bridges;
    return b && !b->suspended ? b : NULL;
}

static void unlink_bridge(struct thread *th, struct stack_bridge *b)
{
    if (b->newer) b->newer->previous = b->previous;
    else th->stack_bridges = b->previous;
    if (b->previous) b->previous->newer = b->newer;
    b->previous = b->newer = NULL;
}

static void link_bridge_after(struct thread *th, struct stack_bridge *after,
                              struct stack_bridge *b)
{
    b->newer = after;
    b->previous = after ? after->previous : th->stack_bridges;
    if (b->previous) b->previous->newer = b;
    if (after) after->previous = b;
    else th->stack_bridges = b;
}

/* The running stack is the first bridge. Once suspended it goes behind
 * the stacks that stay attached, which are as many as handlers nest. */
static void demote_bridge(struct thread *th, struct stack_bridge *b)
{
    unlink_bridge(th, b);
    struct stack_bridge *last = NULL, *p = th->stack_bridges;
    while (p && !p->suspended) { last = p; p = p->previous; }
    link_bridge_after(th, last, b);
}

static bool stack_guards_up(struct thread *th)
{
    return th->state_word.control_stack_guard_page_protected &&
        th->state_word.binding_stack_guard_page_protected &&
        th->state_word.alien_stack_guard_page_protected;
}

/* A scheduler finishes and starts tasks in bursts. Keep that many
 * mappings, which hold no memory once reset. */
#define STACK_CACHE_LIMIT 32

static void free_cached_stack(struct thread *th)
{
    struct stack_bridge *b = th->cached_stack;
    th->cached_stack = NULL;
    while (b) {
        struct stack_bridge *next = b->previous;
        os_deallocate(b->memory, b->size);
        b = next;
    }
}

/* Called on the parent stack with GC excluded, after unlinking the
 * finished child. The guard pages stay in place. Reset every writable
 * page, including holes above the last CSP and the native register saves.
 * A failed or partial reset must never become a cache hit. */
static bool cache_stack(struct thread *th, struct stack_bridge *b)
{
#if defined(LISP_FEATURE_DARWIN) && defined(MADV_ZERO)
    struct stack_bridge *head = th->cached_stack;
    int cached = head ? head->cached : 0;
    if (cached >= STACK_CACHE_LIMIT || (head && head->size != b->size) || !b->cacheable)
        return false;
    char *memory = b->memory;
    char *bindings = (char*)b->parked.binding_start;
    struct thread child = {
        .control_stack_end = b->control_limit,
        .binding_stack_start = b->parked.binding_start,
        .alien_stack_start = b->alien_start
    };
    struct thread *layout = &child;
    char *native = (char*)ALIEN_STACK_RETURN_GUARD_PAGE(layout);
    if (madvise(memory, (char*)CONTROL_STACK_GUARD_PAGE(layout) - memory, MADV_ZERO) ||
        madvise(bindings, (char*)BINDING_STACK_GUARD_PAGE(layout) - bindings, MADV_ZERO) ||
        madvise(native, (char*)b - native, MADV_ZERO))
        return false;

    // Do not keep any root, owner, list link, saved SP or token.
    *b = (struct stack_bridge){ .memory = memory, .size = b->size,
                                .previous = head, .cached = cached + 1 };
    th->cached_stack = b;
    return true;
#else
    return false;
#endif
}

/* A binding normally contains the shadowed TLS value. On a suspended
 * child it contains the child's value instead. Repeated bindings of the
 * same symbol require opposite traversal orders on detach and attach. */
static void exchange_binding(struct thread *th, struct binding *binding)
{
    lispobj index = binding->symbol;
    if (index && index != UNBOUND_MARKER_WIDETAG) {
        lispobj *cell = (lispobj*)((char*)th + index);
        lispobj value = *cell;
        *cell = binding->value;
        binding->value = value;
    }
}

/* emit-c-call has spilled live descriptors and pushed [CFP, return PC].
 * No allocation, signal delivery or Lisp calls during the exchange. */
static void exchange_stacks(struct thread *th, struct stack_bridge *b,
                            bool entering, void (*start)(void))
{
    struct stack_segment *s = &b->parked;
    if (entering) {
        b->pins = read_TLS(PINNED_OBJECTS, th);
        for (struct binding *p = (void*)s->binding_start; p < (struct binding*)s->binding_end; ++p)
            exchange_binding(th, p);
    } else {
        // Neither the entry nor the driver's dynamic pin list is a root
        // after this call returns. Never retain them across a handoff.
        b->pins = b->entry = 0;
        struct binding *p = (void*)th->binding_stack_pointer;
        while (p > (struct binding*)th->binding_stack_start)
            exchange_binding(th, --p);
    }
    // A terminal stack will never expose another frame. Its unused tail
    // may even contain a protected return guard after a handled overflow.
    s->scrub_end = b->state == STACK_RUNNING ? (lispobj*)CONTROL_STACK_GUARD_PAGE(th) : NULL;
#define SWAP(a,b) do { __typeof__(a) tmp = (a); (a) = (b); (b) = tmp; } while (0)
    SWAP(th->control_stack_start, s->control_start);
    SWAP(th->control_stack_pointer, s->control_end);
    SWAP(th->control_frame_pointer, s->cfp);
    SWAP(th->binding_stack_start, s->binding_start);
    SWAP(th->binding_stack_pointer, s->binding_end);
    SWAP(th->control_stack_end, b->control_limit);
    SWAP(th->alien_stack_start, b->alien_start);
    SWAP(th->alien_stack_pointer, b->alien_pointer);
    SWAP(th->current_catch_block, b->catches);
    SWAP(th->current_unwind_protect_block, b->cleanups);
#undef SWAP
    b->suspended = !entering;
    if (!entering) demote_bridge(th, b);
    switch_effect_stack(&b->sp, b->sp, start);
}

static void run_on_child_stack(void)
{
    struct thread *th = get_sb_vm_thread();
    struct stack_bridge *b = active_bridge(th);
    thread_sigmask(SIG_SETMASK, &b->mask, NULL);
    // ENTER-HANDLER builds the boundary in its frame. Even a normal
    // return must use return_stack_segment to preserve that frame.
    funcall0(b->entry);
    lose("Effect entry returned without a terminal stack transfer");
}

/* A bridge address can immediately reappear on the same or another
 * thread. Issue a fresh capability for every suspension, even when
 * resuspending the very same computation. Zero means transfer refused. */
static uword_t last_stack_token = 1;

/* Only the parent can retire a mapping, with GC and interrupts excluded. */
static void retire_stack(struct thread *th, struct stack_bridge *b)
{
    // A clause can run another handler and resume its older sibling.
    // Keep every other parked stack linked until its own completion.
    unlink_bridge(th, b);
    // Each root is the first member of its bridge.
    struct stack_segment *next = b->parked.next;
    if (b->root_newer) b->root_newer->next = next;
    else th->inactive_stacks = next;
    if (next) ((struct stack_bridge*)next)->root_newer = b->root_newer;
    if (!cache_stack(th, b)) os_deallocate(b->memory, b->size);
}

static uword_t drive_stack(struct thread *th, struct stack_bridge *b, void (*start)(void))
{
    exchange_stacks(th, b, true, start);
    sigset_t mask = b->mask;
    if (b->state != STACK_RUNNING) {
        // Restore the parent's guard state before it can run, even when
        // the child must remain a root until its results are copied.
        b->cacheable = stack_guards_up(th);
        th->state_word.control_stack_guard_page_protected = 1;
        th->state_word.binding_stack_guard_page_protected = 1;
        th->state_word.alien_stack_guard_page_protected = 1;
    }
    uword_t token = __atomic_add_fetch(&last_stack_token, 1, __ATOMIC_RELAXED);
    if (token <= 1) lose("Exhausted effect stack tokens");
    b->token = token;
    thread_sigmask(SIG_SETMASK, &mask, NULL);
    return token;
}

/* The entry thunk has unwound all its dynamic bindings. Leave its boundary
 * and boxed return values on the GC root list until the driver is done.
 * This terminal transfer can only be released, never resumed or parked. */
void return_stack_segment(void)
{
    struct thread *th = get_sb_vm_thread();
    struct stack_bridge *b = active_bridge(th);
    gc_assert(b && th->binding_stack_pointer == th->binding_stack_start);
    block_blockable_signals(&b->mask);
    b->state = STACK_RETURNING;
    exchange_stacks(th, b, false, NULL);
    lose("Returned to a completed effect stack");
}

int release_stack_segment(uword_t token)
{
    struct thread *th = get_sb_vm_thread();
    // Unlike a stack exchange, this changes no active frame, register or
    // TLS binding. WITHOUT-GCING excludes the collector and interrupts
    // while we unlink and clear the completed mapping.
    if (read_TLS(GC_INHIBIT, th) == NIL || read_TLS(INTERRUPTS_ENABLED, th) != NIL)
        return 0;
    struct stack_bridge *b = th->stack_bridges;
    while (b && b->token != token) b = b->previous;
    if (!b || !b->suspended || b->state != STACK_RETURNING) return 0;
    retire_stack(th, b);
    return 1;
}

static bool transfer_allowed(struct thread *th)
{
    return stack_guards_up(th) && !get_pseudo_atomic_atomic(th)
        && !read_TLS(FREE_INTERRUPT_CONTEXT_INDEX, th)
        && read_TLS(GC_INHIBIT, th) == NIL && !th->arena;
}

/* Ask whether a suspended stack can outlive its driver, and detach it
 * from the stack that created it. Return its bridge for a later
 * resume_parked_stack_segment, or zero. A parked stack is reachable only from
 * its handle, so its creator can finish first. Any stacks suspended
 * beneath it stay linked to it. Nothing here looks for references to
 * the driver's stack. A computation that has
 * been resumed leaves stale words in its frames, such as the address of
 * a reply, so a scan would refuse valid handoffs. As for any object with
 * dynamic extent, such a reference is the program's responsibility. */
uword_t stack_segment_can_park(uword_t token)
{
    struct thread *th = get_sb_vm_thread();
    // A driver that is itself a child inherits the pins of its resumer.
    struct stack_bridge *driver = active_bridge(th);
    if (!transfer_allowed(th) ||
        read_TLS(PINNED_OBJECTS, th) != (driver ? driver->pins : NIL))
        return 0;
    struct stack_bridge *b = th->stack_bridges;
    while (b && b->token != token) b = b->previous;
    if (!b || !b->suspended || b->state != STACK_RUNNING) return 0;
    b->owner = NULL;
    return (uword_t)b;
}

/* The driver that created a suspended stack is leaving, and a driver on
 * another suspended stack takes the stack over. Nothing ties it to the
 * creator's stack from here on, as after stack_segment_can_park. */
int stack_segment_disown(uword_t token)
{
    struct thread *th = get_sb_vm_thread();
    for (struct stack_bridge *b = th->stack_bridges; b; b = b->previous)
        if (b->token == token) {
            b->owner = NULL;
            return 1;
        }
    return 0;
}

/* The bridges that are not suspended form the chain of attached stacks,
 * innermost first. Each one holds the saved state of the stack that
 * resumed it. Report how many drivers lie between the running stack and
 * the one owning a nonlocal exit target, or -1 when no attached stack
 * does. The target of a parked stack is unreachable from here. */
int stack_segment_catch_depth(lispobj tag)
{
    struct thread *th = get_sb_vm_thread();
    int depth = 0;
    for (struct stack_bridge *b = th->stack_bridges; b; b = b->previous) {
        if (b->suspended) continue;
        for (struct catch_block *c = (void*)b->catches; c; c = c->previous_catch)
            if (c->tag == tag) return depth;
        ++depth;
    }
    return -1;
}

int stack_segment_block_depth(lispobj *block)
{
    struct thread *th = get_sb_vm_thread();
    int depth = 0;
    for (struct stack_bridge *b = th->stack_bridges; b; b = b->previous) {
        if (b->suspended) continue;
        if (b->parked.control_start <= block && block < b->parked.control_end)
            return depth;
        ++depth;
    }
    return -1;
}

/* The debugger follows a call chain from a child stack into the stack
 * that resumed it. Both queries below see only attached stacks, which
 * cannot go away while a frame above them runs. Only the owning thread
 * may ask. */
static struct stack_bridge *next_attached(struct stack_bridge *b)
{
    b = b->previous;
    return b && !b->suspended ? b : NULL;
}

/* Whether ADDRESS lies in the live part of a stack that waits for the
 * running one. The running stack is the caller's to check. */
int stack_segment_frame_live(lispobj *address)
{
    struct thread *th = get_sb_vm_thread();
    for (struct stack_bridge *b = active_bridge(th); b; b = next_attached(b))
        if (b->parked.control_start <= address && address < b->parked.control_end)
            return 1;
    return 0;
}

/* ADDRESS is in a frame of the running stack or of an attached one.
 * Return the [frame pointer, return PC] pair that the resumer of that
 * stack pushed before the switch, or NULL for the thread's first stack
 * and for any other address. */
lispobj *stack_segment_resumer_frame(lispobj *address)
{
    struct thread *th = get_sb_vm_thread();
    struct stack_bridge *b = active_bridge(th);
    if (!b) return NULL;
    if (th->control_stack_start <= address && address < th->control_stack_end)
        return b->parked.cfp;
    for (; b; b = next_attached(b))
        if (b->parked.control_start <= address && address < b->parked.control_end) {
            b = next_attached(b);
            return b ? b->parked.cfp : NULL;
        }
    return NULL;
}

/* A suspended computation is on no call chain, but its frames are
 * intact. TOKEN names one suspension, as the Lisp boundary recorded it.
 * Return the [frame pointer, return PC] pair saved when its stack
 * suspended and the live range of that stack, or NULL when the token no
 * longer names a suspended stack. Only the owning thread may ask. */
lispobj *stack_segment_suspended_frame(uword_t token, uword_t *start, uword_t *end)
{
    struct thread *th = get_sb_vm_thread();
    *start = *end = 0;
    if (!token) return NULL;
    for (struct stack_bridge *b = th->stack_bridges; b; b = b->previous)
        if (b->token == token) {
            if (!b->suspended || b->state != STACK_RUNNING) return NULL;
            *start = (uword_t)b->parked.control_start;
            *end = (uword_t)b->parked.control_end;
            return b->parked.cfp;
        }
    return NULL;
}

/* The profiler's signal handler follows the same chain, one stack per
 * call. The attached bridges at the head of the list change only with
 * the blockable signals masked, SIGPROF among them, as does every stack
 * switch, so the handler sees that part whole. Retiring a completed
 * bridge can interleave, but that one is suspended and never visited.
 * *CURSOR starts as NULL. Return the resumer's
 * [frame pointer, return PC] pair and the live range it lies in, or
 * NULL after the thread's first stack. */
lispobj *stack_segment_next_resumer(struct thread *th, void **cursor,
                                    uword_t *start, uword_t *end)
{
    struct stack_bridge *b = *cursor ? next_attached(*cursor) : active_bridge(th);
    if (!b) return NULL;
    *cursor = b;
    *start = (uword_t)b->parked.control_start;
    *end = (uword_t)b->parked.control_end;
    return b->parked.cfp;
}

uword_t call_on_stack_segment(lispobj entry)
{
    struct thread *th = get_sb_vm_thread();
    if (!transfer_allowed(th)) return 0;
    size_t control_size = thread_control_stack_size;
    size_t stack_size = control_size + BINDING_STACK_SIZE + ALIEN_STACK_SIZE;
    size_t size = stack_size + sizeof(struct stack_bridge);
    sigset_t mask;
    block_blockable_signals(&mask);
    if (th->cached_stack && th->cached_stack->size != size)
        free_cached_stack(th);
    struct stack_bridge *b = th->cached_stack;
    char *memory;
    if (b) {
        th->cached_stack = b->previous;
        memory = b->memory;
    } else {
        memory = os_allocate(size);
        if (!memory) {
            thread_sigmask(SIG_SETMASK, &mask, NULL);
            return 0;
        }
        b = (void*)(memory + stack_size);
        struct thread child = {
            .control_stack_end = (lispobj*)(memory + control_size),
            .binding_stack_start = (lispobj*)(memory + control_size),
            .alien_stack_start = (lispobj*)(memory + control_size + BINDING_STACK_SIZE)
        };
        protect_control_stack_hard_guard_page(1, &child);
        protect_control_stack_guard_page(1, &child);
        protect_binding_stack_hard_guard_page(1, &child);
        protect_binding_stack_guard_page(1, &child);
        protect_alien_stack_hard_guard_page(1, &child);
        protect_alien_stack_guard_page(1, &child);
    }
    *b = (struct stack_bridge) {
        .entry = entry, .memory = memory, .size = size, .sp = b, .mask = mask,
        .parked = {
            .control_start = (lispobj*)memory,
            .control_end = (lispobj*)memory,
            .binding_start = (lispobj*)(memory + control_size),
            .binding_end = (lispobj*)(memory + control_size)
        },
        .control_limit = (lispobj*)(memory + control_size),
        .alien_start = (lispobj*)(memory + control_size + BINDING_STACK_SIZE),
        .alien_pointer = (lispobj*)b
    };
    b->owner = active_bridge(th);
    link_bridge_after(th, NULL, b);
    b->parked.next = th->inactive_stacks;
    if (b->parked.next) ((struct stack_bridge*)b->parked.next)->root_newer = &b->parked;
    th->inactive_stacks = &b->parked;
    return drive_stack(th, b, run_on_child_stack);
}

int suspend_stack_segment(void)
{
    struct thread *th = get_sb_vm_thread();
    struct stack_bridge *b = active_bridge(th);
    if (!b || !transfer_allowed(th) || read_TLS(PINNED_OBJECTS, th) != b->pins)
        return 0;
    block_blockable_signals(&b->mask);
    exchange_stacks(th, b, false, NULL);
    thread_sigmask(SIG_SETMASK, &b->mask, NULL);
    return 1;
}

static uword_t resume_bridge(struct thread *th, struct stack_bridge *b, uword_t token)
{
    if (!b || b->token != token || !b->suspended || b->state != STACK_RUNNING ||
        (b->owner && b->owner->suspended) || !transfer_allowed(th))
        return 0;
    block_blockable_signals(&b->mask);
    // The owning scope must still be active, but the clause can surround
    // RESUME with another handler. Make B the active bridge above that
    // resumer. Its parked descriptor stays linked in the GC list.
    unlink_bridge(th, b);
    link_bridge_after(th, NULL, b);
    return drive_stack(th, b, NULL);
}

/* A stack that was suspended a moment ago is near the front. */
uword_t resume_stack_segment(uword_t token)
{
    struct thread *th = get_sb_vm_thread();
    struct stack_bridge *b = th->stack_bridges;
    while (b && b->token != token) b = b->previous;
    return resume_bridge(th, b, token);
}

/* A parked stack can be anywhere among thousands. Its owner kept the
 * address that stack_segment_can_park returned, and vouches that the
 * mapping still exists. The token still has to match. */
uword_t resume_parked_stack_segment(struct stack_bridge *b, uword_t token)
{
    return resume_bridge(get_sb_vm_thread(), b, token);
}
#endif
#endif

static struct thread* recyclebin_threads;
static struct thread* get_recyclebin_item()
{
    struct thread* result = 0;
    __attribute__((unused)) int rc = mutex_acquire(&recyclebin_lock);
    gc_assert(rc);
    if (recyclebin_threads) {
        result = recyclebin_threads;
        recyclebin_threads = result->next;
    }
    ignore_value(mutex_release(&recyclebin_lock));
    if (result && THREAD_CONTROL_STACK_SIZE(result) != thread_control_stack_size) {
        free_thread_struct(result);
        return 0;
    }
    return result ? result->os_address : 0;
}
static void put_recyclebin_item(struct thread* th)
{
    __attribute__((unused)) int rc = mutex_acquire(&recyclebin_lock);
    gc_assert(rc);
    th->next = recyclebin_threads;
    recyclebin_threads = th;
    ignore_value(mutex_release(&recyclebin_lock));
}
void empty_thread_recyclebin()
{
    if (!recyclebin_threads) return;
    sigset_t old;
    block_deferrable_signals(&old);
    // no big deal if already locked (recursive GC?)
    if (TryEnterCriticalSection(&recyclebin_lock)) {
        struct thread* this = recyclebin_threads;
        while (this) {
            struct thread* next = this->next;
            free_thread_struct(this);
            this = next;
        }
        recyclebin_threads = 0;
        ignore_value(mutex_release(&recyclebin_lock));
    }
    thread_sigmask(SIG_SETMASK, &old, 0);
}

static void attach_os_thread(init_thread_data *scribble)
{
#ifndef LISP_FEATURE_WIN32 // native threads have no signal maskk
    block_deferrable_signals(&scribble->oldset);
#endif
    void* recycled_memory = get_recyclebin_item();
    struct thread *th = alloc_thread_struct(recycled_memory, thread_control_stack_size);

#if HAVE_GC_STW_SIGNAL
    /* new-lisp-thread-trampoline doesn't like when the GC signal is blocked */
    /* FIXME: could be done using a single call to pthread_sigmask
       together with blocking the deferrable signals above. */
    unblock_gc_stop_signal();
#endif

    /* win32: While ASSOCIATE_OS_THREAD performs a relatively expensive DuplicateHandle(),
     * simplicity here is preferable to the complexity entailed by memoizing the handle
     * in a TLS slot and registering a waiter on the foreign thread to close to handle.
     * In contrast to the previous approach, the new handle is closed in detach_os_thread(),
     * and if C calls lisp again in this thread... then lather, rinse, repeat.
     * A benchmark based on 'fcb-threads.impure' shows that we're still 8x faster
     * at callback entry than the code as it was prior to git rev 91f86339b4 */
    ASSOCIATE_OS_THREAD(th);

#if !defined(LISP_FEATURE_WIN32) && defined(LISP_FEATURE_C_STACK_IS_CONTROL_STACK)
    /* On windows, arch_os_thread_init will take care of finding the
     * stack. */
    void *stack_addr;
    size_t stack_size;
# ifdef LISP_FEATURE_OPENBSD
    stack_t stack;
    pthread_stackseg_np(th->os_thread, &stack);
    stack_size = stack.ss_size;
    stack_addr = (void*)((size_t)stack.ss_sp - stack_size);
# elif defined LISP_FEATURE_SUNOS
    #include "/usr/include/thread.h"
    #include <signal.h>
    stack_t stack;
    thr_stksegment(&stack);
    stack_size = stack.ss_size;
    stack_addr = (void*)((size_t)stack.ss_sp - stack_size);
# elif defined(LISP_FEATURE_DARWIN)
    stack_size = pthread_get_stacksize_np(th->os_thread);
    stack_addr = (char*)pthread_get_stackaddr_np(th->os_thread) - stack_size;
# else
    pthread_attr_t attr;
    pthread_attr_init(&attr);
#   if defined LISP_FEATURE_FREEBSD || defined LISP_FEATURE_DRAGONFLY
    pthread_attr_get_np(th->os_thread, &attr);
#   else
    int pthread_getattr_np(pthread_t, pthread_attr_t *);
    pthread_getattr_np(th->os_thread, &attr);
#   endif
    pthread_attr_getstack(&attr, &stack_addr, &stack_size);
    pthread_attr_destroy(&attr);
# endif
    th->control_stack_start = stack_addr;
    th->control_stack_end = (void *) (((uintptr_t) stack_addr) + stack_size);
#endif

    init_new_thread(th, scribble);
}

static void detach_os_thread(init_thread_data *scribble)
{
    struct thread *th = get_sb_vm_thread();

#if defined(LISP_FEATURE_WIN32)
    CloseHandle((HANDLE)th->os_thread);
#endif

    unregister_thread(th, scribble);

    /* We have to clear a STOP_FOR_GC signal if pending. Consider:
     *  - on entry to unregister_thread, we block all signals
     *  - simultaneously some other thread decides that it needs to initiate a GC
     *  - that thread observes that this thread exists in all_threads and sends
     *    STOP_FOR_GC, so it becomes pending but undeliverable in this thread
     *  - immediately after blocking signals, we change state to DEAD,
     *    which allows the GCing thread to ignore this thread
     *    (it sees the state change criterion as having been satisfied)
     *  - the GCing thread releases the all_threads lock
     *  - this thread acquires the lock and removes itself from all_threads,
     *    and indicates that it is no longer a lisp thread
     *  - but STOP_FOR_GC is pending because it was in the blocked set.
     * Bad things happen unless we clear the pending GC signal.
     */
#if HAVE_GC_STW_SIGNAL
    sigset_t pending;
    sigpending(&pending);
    if (sigismember(&pending, SIG_STOP_FOR_GC)) {
#ifdef LISP_FEATURE_DARWIN
        /* sigwait is not reliable on macOS, but sigsuspend is. It unfortunately
         * requires that the signal be delivered, so set a flag to ignore it.
         * If you don't believe the preceding statement, try enabling the other
         * branch of this #ifdef and running fcb-threads.impure.lisp which will
         * sporadically fail with "Can't handle sig31 in non-lisp thread".
         * So either sigpending was sometimes lying (hence we didn't try to clear
         * the signal), or else sigwait did not dequeue the signal. Clearly the
         * latter must be true, because if only the former were true, then we
         * would also see the test fail with sigsuspend */
        sigset_t blockmask;
        sigfillset(&blockmask);
        sigdelset(&blockmask, SIG_STOP_FOR_GC);
        pthread_setspecific(ignore_stop_for_gc, (void*)1);
        /* sigsuspend takes the mask of signals to block */
        sigsuspend(&blockmask);
        pthread_setspecific(ignore_stop_for_gc, 0);
        sigpending(&pending);
        if (sigismember(&pending, SIG_STOP_FOR_GC)) lose("clear stop-for-GC did not work");
#else
        __attribute__((unused)) int sig, rc;
        /* sigwait takes the mask of signals to allow through */
        rc = sigwait(&gc_sigset, &sig);
        gc_assert(rc == 0 && sig == SIG_STOP_FOR_GC);
#endif
    }
#endif
    put_recyclebin_item(th);
#ifndef LISP_FEATURE_WIN32 // native threads have no signal mask
    thread_sigmask(SIG_SETMASK, &scribble->oldset, 0);
#endif
}

#if defined(LISP_FEATURE_X86_64) && !defined(LISP_FEATURE_WIN32)
extern void funcall_alien_callback(lispobj arg0, lispobj arg1, lispobj arg2,
                                   struct thread* thread)
  __attribute__((sysv_abi));
#endif

/* This function's address is assigned into a static symbol's value slot,
 * so it has to look like a fixnum. lp#1991485 */
void __attribute__((aligned(8)))
callback_wrapper_trampoline(lispobj arg0, lispobj arg1, lispobj arg2)
{
    struct thread* th = get_sb_vm_thread();
    if (!th) {                  /* callback invoked in non-lisp thread */
        init_thread_data scribble;
        attach_os_thread(&scribble);

        WITH_GC_AT_SAFEPOINTS_ONLY()
        {
            funcall3(StaticSymbolFunction(ENTER_FOREIGN_CALLBACK), arg0,arg1,arg2);
        }
        detach_os_thread(&scribble);
        return;
    }

#ifdef LISP_FEATURE_WIN32
    /* arg2 is the pointer to a return value, which sits on the stack */
    thread_extra_data(th)->carried_base_pointer = (os_context_register_t) *(((void**)arg2)-1);
#endif

    WITH_GC_AT_SAFEPOINTS_ONLY()
    {
#if defined(LISP_FEATURE_X86_64) && !defined(LISP_FEATURE_WIN32)
        funcall_alien_callback(arg0, arg1, arg2, th);
#else
        funcall3(StaticSymbolFunction(ENTER_ALIEN_CALLBACK), arg0,arg1,arg2);
#endif
    }
}

#endif /* LISP_FEATURE_SB_THREAD */

#ifdef LISP_FEATURE_SB_THREAD
#ifdef LISP_FEATURE_WIN32
uword_t create_lisp_thread(struct thread* th)
{
    unsigned int tid;
    struct extra_thread_data *data = thread_extra_data(th);
    data->blocked_signal_set = deferrable_sigset;
    // It's somewhat customary in the win32 API to start threads as suspended.
    // Don't use STACK_SIZE_PARAM_IS_A_RESERVATION because
    // dx-allocation accesses the stack non-linearly.
    th->os_thread =
      _beginthreadex(NULL, THREAD_CONTROL_STACK_SIZE(th), new_thread_trampoline, th,
                     CREATE_SUSPENDED, &tid);
    bool success = th->os_thread != 0;
    if (success) {
        ResumeThread((HANDLE)th->os_thread);
    }
    return success;
}
#else
#ifdef LISP_FEATURE_OS_THREAD_STACK
# define START_ROUTINE new_thread_trampoline_switch_stack
#else
# define START_ROUTINE new_thread_trampoline
#endif
int create_lisp_thread(lispobj lispthread, struct thread* arg)
{
    struct thread_instance* instance = (void*)INSTANCE(lispthread);
    /* All pthread implementations SBCL runs on have sizeof (pthread_t) = sizeof (uintptr_t)
     * which is not a POSIX requirement. If pthread_t is larger than a word, we would have to
     * overlay it on >1 raw slot of 'struct thread_instance'. grovel-headers could output the
     * number of slots needed to hold the type. But we'd have other problems too: pthread_join
     * and pthread_kill are called from Lisp, but we can't pass structs by value. Anyway, the
     * cast to (pthread_t*) proves that monkey business was and is going on */
    return pthread_create((pthread_t*)&instance->uw_os_thread,
                          &new_lisp_thread_attr, START_ROUTINE, arg);
}
#endif

int try_acquire_gc_lock() { return TryEnterCriticalSection(&in_gc_lock); }
int release_gc_lock() { return mutex_release(&in_gc_lock); }

#ifndef LISP_FEATURE_WIN32
/* pthread_kill is not guaranteed to be reentrant, prevent
 * gc_stop_the_world from interrupting another pthread_kill */
int sb_thread_kill (pthread_t thread, int sig) {
    sigset_t old;
    block_blockable_signals(&old);
    int ret = pthread_kill(thread, sig);
    thread_sigmask(SIG_SETMASK, &old, NULL);
    return ret;
}
#endif
#endif

int
thread_yield()
{
#ifdef LISP_FEATURE_SB_THREAD
    return sched_yield();
#else
    return 0;
#endif
}

#ifdef LISP_FEATURE_ULTRAFUTEX
extern int futex_wake(int *lock_word, int n);
void lispmutex_wake_waiter()
{
    struct lispmutex* m = (void*)INSTANCE(read_TLS(CURRENT_MUTEX, get_sb_vm_thread()));
    // The lock word is in the least-significant half of the state word if 64-bit.
    // See the definition of MUTEX-STATE-ADDRESS which adds 4 if #+big-endian.
    int* word =
#ifdef LISP_FEATURE_BIG_ENDIAN
                     1 +
#endif
        (int*)&m->uw_state;
    *word = 0; // slam 0 in, meaning uncontended
    futex_wake(word, 1);
}
#endif
