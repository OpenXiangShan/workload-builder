/* Minimal NEMU trap helper for the BenchBase guest payload.
 *
 * Usage: nemu-trap [code]
 * The trap instruction is a custom NEMU trap; after the trap returns normally
 * on NEMU (for example code 257 starts profiling without stopping the CPU),
 * main returns 0 so the guest can continue running the measured workload.
 * Decimal and 0x-prefixed hexadecimal codes are both accepted.
 */
static int parse_int(const char *text) {
    int value = 0;
    int sign = 1;
    const char *p = text;
    if (!text) {
        return 0;
    }
    if (*p == '-') {
        sign = -1;
        ++p;
    }
    if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) {
        p += 2;
        for (; *p; ++p) {
            int digit;
            if (*p >= '0' && *p <= '9') {
                digit = *p - '0';
            } else if (*p >= 'a' && *p <= 'f') {
                digit = *p - 'a' + 10;
            } else if (*p >= 'A' && *p <= 'F') {
                digit = *p - 'A' + 10;
            } else {
                break;
            }
            value = value * 16 + digit;
        }
    } else {
        for (; *p; ++p) {
            value = value * 10 + (*p - '0');
        }
    }
    return sign * value;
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
