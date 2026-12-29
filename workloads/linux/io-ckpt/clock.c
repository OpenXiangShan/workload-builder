#include <sys/syscall.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

/* Use the kernel timekeeping path across the GCPT clock-domain change. */
int __wrap_clock_gettime(clockid_t id, struct timespec *tp)
{
    return syscall(SYS_clock_gettime, id, tp);
}

int __wrap_gettimeofday(struct timeval *tv, void *tz)
{
    return syscall(SYS_gettimeofday, tv, tz);
}
