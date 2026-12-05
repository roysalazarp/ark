/*
 * A small app for testing the assembly kernel. On its first update it
 * prints two lines, one through each tier:
 *
 *   1. The easy tier: the platform's log function, which most apps use.
 *   2. The hardware itself: the app writes to the serial port directly,
 *      with inline assembly, without asking the kernel.
 *
 * Then it logs once a second using input->now_ms, to show the timer and
 * the update loop work. In between it asks to sleep until the next line
 * (output->wake_at_ms), so the kernel calls it about once a second, not
 * every millisecond.
 *
 * Build and run it with:
 *   ./build_os.sh asm test run
 */

#include <ark/platform.h>

/* COM1, the serial port QEMU prints to this terminal. The kernel has
 * already set it up (speed, 8 bits per byte), so the app only sends bytes. */
#define COM1 0x3F8
#define COM1_LINE_STATUS (COM1 + 5)
/* Line status bit: the port is ready for the next byte. */
#define COM1_TX_EMPTY 0x20

/* A small machine: 1 MiB of each kind of memory, a tenth of a core. */
ARK_APP_RESOURCES(1, 1, 10);

/* The x86 "in" and "out" instructions read and write I/O ports, which
 * C has no way to say. "a" puts the byte in al, "Nd" the port in dx. */
static unsigned char port_read(unsigned short port) {
    unsigned char value;

    __asm__ __volatile__("inb %1, %0" : "=a"(value) : "Nd"(port));
    return value;
}

static void port_write(unsigned short port, unsigned char value) {
    __asm__ __volatile__("outb %0, %1" : : "a"(value), "Nd"(port));
}

/* Sends each byte once the port is ready, then ends the line. */
static void serial_print_line(const char *text) {
    const char *end_of_line = "\r\n";
    const char *p;

    for (p = text; *p != '\0'; p++) {
        while (!(port_read(COM1_LINE_STATUS) & COM1_TX_EMPTY)) {
        }
        port_write(COM1, (unsigned char)*p);
    }
    for (p = end_of_line; *p != '\0'; p++) {
        while (!(port_read(COM1_LINE_STATUS) & COM1_TX_EMPTY)) {
        }
        port_write(COM1, (unsigned char)*p);
    }
}

/* Lives in permanent memory: the app has no globals. */
typedef struct {
    unsigned long seconds;
    unsigned long next_log_ms;
} TestState;

/* Logs "test app: <seconds> s". */
static void log_seconds(ArkAppMemory *memory, unsigned long seconds) {
    static const char prefix[] = "test app: ";
    char line[40];
    char digits[20];
    size_t length = 0;
    size_t digit_count = 0;
    size_t i;

    for (i = 0; i < sizeof(prefix) - 1; i++) {
        line[length++] = prefix[i];
    }
    do {
        digits[digit_count++] = (char)('0' + seconds % 10);
        seconds /= 10;
    } while (seconds > 0);
    while (digit_count > 0) {
        line[length++] = digits[--digit_count];
    }
    line[length++] = ' ';
    line[length++] = 's';
    memory->platform.log(line, length);
}

ARK_APP_UPDATE(ark_app_update) {
    TestState *state = (TestState *)memory->permanent;

    if (!memory->is_initialized) {
        static const char message[] = "test app: hello through the platform";

        memory->platform.log(message, sizeof(message) - 1);
        serial_print_line("test app: hello straight to the serial port");
        state->next_log_ms = input->now_ms + 1000;
        memory->is_initialized = 1;
    } else if (input->now_ms >= state->next_log_ms) {
        state->seconds++;
        log_seconds(memory, state->seconds);
        state->next_log_ms += 1000;
    }

    /* Nothing to do until the next line: sleep till then. */
    output->wake_at_ms = state->next_log_ms;
}
