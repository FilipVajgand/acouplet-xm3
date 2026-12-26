#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <pthread.h>

// Under full CPU load a user-interactive thread can still wait 150 ms or more for a core, which
// lets the LDAC backlog grow until the stream runs dry. The threads that carry the audio wake about
// every millisecond and do well under a millisecond of work per wake, so a time-constraint policy fits.
static kern_return_t LDACMakeThreadRealtime(void) {
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.numer == 0) return KERN_FAILURE;
    double ticksPerMillisecond = 1000000.0 * timebase.denom / timebase.numer;
    thread_time_constraint_policy_data_t policy = {
        .period = 0,
        .computation = (uint32_t)(1 * ticksPerMillisecond),
        .constraint = (uint32_t)(5 * ticksPerMillisecond),
        .preemptible = TRUE,
    };
    return thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                             (thread_policy_t)&policy, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
}
