/* Run an unchanged workload while handling the copied image's NEMU markers. */
#define _GNU_SOURCE
#include <asm/ptrace.h>
#include <elf.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ptrace.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

static void finish(int status)
{
    printf("VIRT_WORKLOAD_EXIT=%d\n", status);
    fflush(stdout);
    /* The Host stops QEMU after consuming the marker. */
    for (;;)
        pause();
}

static void fail(const char *operation)
{
    perror(operation);
    finish(1);
}

int main(int argc, char **argv)
{
    if (argc < 2)
        return 1;

    pid_t child = fork();
    if (child < 0)
        fail("fork");
    if (!child) {
        if (ptrace(PTRACE_TRACEME, 0, NULL, NULL) < 0) {
            perror("PTRACE_TRACEME");
            _exit(1);
        }
        raise(SIGSTOP);
        execvp(argv[1], argv + 1);
        perror("execvp");
        _exit(1);
    }

    int status;
    if (waitpid(child, &status, 0) != child || !WIFSTOPPED(status))
        fail("waitpid");
    unsigned long options = PTRACE_O_TRACEFORK | PTRACE_O_TRACEVFORK |
        PTRACE_O_TRACECLONE | PTRACE_O_TRACEEXEC | PTRACE_O_EXITKILL;
    if (ptrace(PTRACE_SETOPTIONS, child, NULL, (void *)options) < 0 ||
        ptrace(PTRACE_CONT, child, NULL, NULL) < 0)
        fail("ptrace setup");

    int result = 1;
    for (;;) {
        pid_t pid = waitpid(-1, &status, __WALL);
        if (pid < 0) {
            if (errno == EINTR)
                continue;
            if (errno == ECHILD)
                finish(result);
            fail("waitpid");
        }
        if (WIFEXITED(status) || WIFSIGNALED(status)) {
            if (pid == child)
                result = WIFEXITED(status) ? WEXITSTATUS(status) :
                    128 + WTERMSIG(status);
            continue;
        }
        if (!WIFSTOPPED(status))
            continue;
        int signal = WSTOPSIG(status);
        if (signal == SIGILL) {
            struct user_regs_struct regs;
            struct iovec iov = { &regs, sizeof(regs) };
            if (ptrace(PTRACE_GETREGSET, pid, (void *)NT_PRSTATUS, &iov) < 0)
                fail("PTRACE_GETREGSET");
            errno = 0;
            long word = ptrace(PTRACE_PEEKTEXT, pid, (void *)regs.pc, NULL);
            if (errno)
                fail("PTRACE_PEEKTEXT");
            uint32_t insn = (uint32_t)word;
            if (insn == 0x0005000b || insn == 0x0000000b) {
                unsigned long code = insn == 0x0000000b ? 0 : regs.a0;
                if (code != 256 && code != 257 && code != 258) {
                    finish(code <= 255 ? (int)code : 1);
                }
                /* NEMU accepts 256/257; 258 must not terminate a NEMU run. */
                if (code != 258) {
                    register unsigned long a0 asm("a0") = code;
                    asm volatile(".word 0x0005006b" : : "r"(a0));
                }
                regs.pc += 4;
                if (ptrace(PTRACE_SETREGSET, pid, (void *)NT_PRSTATUS, &iov) < 0)
                    fail("PTRACE_SETREGSET");
                signal = 0;
            }
        } else if (signal == SIGSTOP || (signal == SIGTRAP && status >> 16)) {
            signal = 0;
        }
        if (ptrace(PTRACE_CONT, pid, NULL, (void *)(long)signal) < 0 && errno != ESRCH)
            fail("PTRACE_CONT");
    }
}
