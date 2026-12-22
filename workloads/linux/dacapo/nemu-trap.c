/* Minimal steady-state RV64 NEMU trap helper. */
static inline void nemu_trap(long code)
{
    register long a0 __asm__("a0") = code;
    __asm__ volatile(".word 0x0005006b" : : "r"(a0) : "memory");
}

static long parse_code(const char *text)
{
    long value = 0;
    int negative = 0;

    if (*text == '-') {
        negative = 1;
        ++text;
    }
    while (*text >= '0' && *text <= '9') {
        value = value * 10 + (*text - '0');
        ++text;
    }
    return negative ? -value : value;
}

int main(int argc, char **argv)
{
    long code = 0;

    if (argc > 1) {
        code = parse_code(argv[1]);
    }
    nemu_trap(code);
    return 0;
}
