/*
 * Minimal static NEMU trap helper packaged into /opt/debian/usr/bin/nemu-trap.
 * Usage: nemu-trap [code] (defaults to 0, the GOOD TRAP code).
 * The trap instruction keeps timer interrupts enabled; workload markers use
 * code 0x101 (257) and never touch 0x100.
 */
static int parse_code(const char *text)
{
    int result = 0;
    int sign = 1;
    int i = 0;

    if (text[0] == '-') {
        sign = -1;
        i = 1;
    }
    for (; text[i] != '\0'; ++i) {
        result = result * 10 + (text[i] - '0');
    }
    return result * sign;
}

static void trap(int code)
{
    __asm__ volatile("mv a0, %0; .word 0x0005006b" : : "r"(code));
}

int main(int argc, char **argv)
{
    int code = 0;

    if (argc > 1) {
        code = parse_code(argv[1]);
    }
    trap(code);
    return 0;
}
