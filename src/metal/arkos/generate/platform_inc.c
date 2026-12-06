/*
 * Writes platform.inc: the structs from include/ark/platform.h as byte
 * offsets and sizes, so the assembly kernel can fill them in for the app.
 *
 * Assembly doesn't know C struct layouts, but the C compiler does. So
 * instead of typing the numbers by hand, build_os.sh compiles this file to
 * assembly text (-S, nothing is run or linked) and keeps each line that
 * starts with "#>". Each LINE below puts one such line in that text, with
 * the number the compiler worked out, like
 *   #> ARK_APP_MEMORY_PERMANENT equ 8
 * build_os.sh drops the "#> " and saves the rest as debug/arkos/platform.inc,
 * which kernel.asm includes. Change platform.h and the numbers follow.
 *
 * To give the kernel a new field, add a LINE here.
 *
 * Nothing here ends up in the kernel.
 */

#include <stddef.h>

#include <ark/platform.h>

/* "i": the value must be a constant the compiler knows. %c0 writes it as
 * a plain number (without the $ that AT&T syntax puts before constants). */
#define LINE(name, value) __asm__ volatile("\n#> " #name " equ %c0" : : "i"(value))
#define OFFSET(name, type, field) LINE(name, offsetof(type, field))
#define SIZE(name, type) LINE(name, sizeof(type))

void platform_inc(void);

void platform_inc(void) {
    OFFSET(ARK_APP_MEMORY_IS_INITIALIZED, ArkAppMemory, is_initialized);
    OFFSET(ARK_APP_MEMORY_PERMANENT, ArkAppMemory, permanent);
    OFFSET(ARK_APP_MEMORY_PERMANENT_SIZE, ArkAppMemory, permanent_size);
    OFFSET(ARK_APP_MEMORY_TRANSIENT, ArkAppMemory, transient);
    OFFSET(ARK_APP_MEMORY_TRANSIENT_SIZE, ArkAppMemory, transient_size);
    OFFSET(ARK_APP_MEMORY_LOG, ArkAppMemory, platform.log);
    OFFSET(ARK_APP_MEMORY_CONFIG, ArkAppMemory, config);
    SIZE(ARK_APP_MEMORY_SIZE, ArkAppMemory);

    OFFSET(ARK_INPUT_NOW_MS, ArkInput, now_ms);
    OFFSET(ARK_INPUT_EVENTS, ArkInput, events);
    OFFSET(ARK_INPUT_EVENT_COUNT, ArkInput, event_count);
    SIZE(ARK_INPUT_SIZE, ArkInput);

    OFFSET(ARK_OUTPUT_SENDS, ArkOutput, sends);
    OFFSET(ARK_OUTPUT_SEND_COUNT, ArkOutput, send_count);
    OFFSET(ARK_OUTPUT_SEND_CAPACITY, ArkOutput, send_capacity);
    OFFSET(ARK_OUTPUT_CONNECTS, ArkOutput, connects);
    OFFSET(ARK_OUTPUT_CONNECT_COUNT, ArkOutput, connect_count);
    OFFSET(ARK_OUTPUT_CONNECT_CAPACITY, ArkOutput, connect_capacity);
    OFFSET(ARK_OUTPUT_WAKE_AT_MS, ArkOutput, wake_at_ms);
    SIZE(ARK_OUTPUT_SIZE, ArkOutput);

    SIZE(ARK_SEND_SIZE, ArkSend);
    SIZE(ARK_CONNECT_SIZE, ArkConnect);

    LINE(ARK_MAX_UPSTREAMS, ARK_MAX_UPSTREAMS);

    OFFSET(ARK_APP_RESOURCES_PERMANENT, ArkAppResources, permanent_memory_size);
    OFFSET(ARK_APP_RESOURCES_TRANSIENT, ArkAppResources, transient_memory_size);
    OFFSET(ARK_APP_RESOURCES_CPU_PERCENT, ArkAppResources, cpu_percent);
    SIZE(ARK_APP_RESOURCES_SIZE, ArkAppResources);
}
