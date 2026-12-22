/* Minimal NEMU trap helper for the BenchBase guest payload.
 *
 * Usage: nemu-trap [code]
 * The trap instruction is a custom NEMU trap; after the trap returns normally
 * on NEMU (for example code 257 starts profiling without stopping the CPU),
 * main returns 0 so the guest can continue running the measured workload.
 */
static int parse_int(const char *text) {
    int value = 0;
    if (!text) {
        return 0;
    }
    if (text[0] == '-') {
        for (int i = 1; text[i]; ++i) {
            value = value * 10 - (text[i] - '0');
        }
    } else {
        for (int i = 0; text[i]; ++i) {
            value = value * 10 + (text[i] - '0');
        }
    }
    return value;
}

static void nemu_trap(int code) {
    __asm__ volatile("mv a0, %0\n\t.word 0x0005006b" : : "r"(code) : "a0", "memory");
}

int main(int argc, char **argv) {
    int code = 0;
    if (argc > 1) {
        code = parse_int(argv[1]);
    }
    nemu_trap(code);
    return 0;
}
