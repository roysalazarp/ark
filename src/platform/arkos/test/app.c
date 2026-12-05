/*
 * A small app for testing the assembly kernel. It prints two lines, one
 * through each tier:
 *
 *   1. The easy tier: the platform's log function, which most apps use.
 *   2. The hardware itself: the app writes to the serial port directly,
 *      with inline assembly, without asking the kernel.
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

ARK_APP_UPDATE(ark_app_update) {
    static const char message[] = "test app: hello through the platform";

    (void)input;
    (void)output;

    memory->platform.log(message, sizeof(message) - 1);
    serial_print_line("test app: hello straight to the serial port");
}
