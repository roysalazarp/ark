#ifndef ARK_PLATFORM_H
#define ARK_PLATFORM_H

/*
 * The contract between a platform layer and the app.
 *
 * The platform layer owns main(), the OS, the event loop and all memory.
 * Every tick it collects what happened into an ArkInput, calls the app's
 * update function, then carries out the work the app left in ArkOutput.
 *
 * The app never calls the OS; it only reaches back through ArkPlatformApi.
 * This header is shared by both sides, so it must stay freestanding.
 */

#include <stddef.h>

#include <ark/bytes.h>

#define ARK_MAX_CONNECTIONS 1024
/* Outbound connections use the ids right after the inbound ones. */
#define ARK_MAX_UPSTREAMS 128

typedef struct {
    void (*log)(const char *message, size_t length);
} ArkPlatformApi;

#define ARK_MAX_ENDPOINTS 16
#define ARK_ENDPOINT_NAME_SIZE 32
/* Room for "255.255.255.255". */
#define ARK_ADDRESS_SIZE 16

/*
 * Somewhere the app can connect to, like a database or an API, found by name.
 * The platform has already looked up any host name, so host is always an IPv4
 * address: looking up a name can block, so the app never has to.
 */
typedef struct {
    char name[ARK_ENDPOINT_NAME_SIZE];
    char host[ARK_ADDRESS_SIZE];
    unsigned short port;
} ArkEndpoint;

/* Set up by the platform before the first update. Each platform decides how. */
typedef struct {
    ArkEndpoint endpoints[ARK_MAX_ENDPOINTS];
    size_t endpoint_count;
} ArkConfig;

typedef struct {
    int is_initialized;

    /* Survives across ticks and app reloads. Zeroed by the platform at startup. */
    void *permanent;
    size_t permanent_size;

    /* Scratch space the app may throw away every tick. Zeroed by the platform at startup. */
    void *transient;
    size_t transient_size;

    ArkPlatformApi platform;
    ArkConfig config;
} ArkAppMemory;

typedef enum {
    ARK_EVENT_OPEN,
    ARK_EVENT_DATA,
    ARK_EVENT_CLOSE
} ArkEventType;

/*
 * conn_id is in [0, ARK_MAX_CONNECTIONS) for clients, and in
 * [ARK_MAX_CONNECTIONS, ARK_MAX_CONNECTIONS + ARK_MAX_UPSTREAMS) for outbound
 * connections the app asked for with ArkConnect. An id is never reused before
 * the app has received the CLOSE event for it.
 *
 * For an outbound connection, OPEN means it connected. A connection that
 * could not be made gets CLOSE without an OPEN.
 */
typedef struct {
    ArkEventType type;
    unsigned long conn_id;

    /* ARK_EVENT_DATA only. Valid until the update call returns. */
    ArkBytes bytes;
} ArkEvent;

typedef struct {
    /* Monotonic milliseconds. Only differences are meaningful. */
    unsigned long now_ms;

    const ArkEvent *events;
    size_t event_count;
} ArkInput;

typedef struct {
    unsigned long conn_id;

    /* Must stay valid until the next update call; the platform copies it. */
    ArkBytes bytes;

    /*
     * Close the connection once everything queued for it has been sent.
     * A send with length 0 and close_after set just closes the connection.
     */
    int close_after;
} ArkSend;

/* Open an outbound connection. It never blocks: the result arrives as an event. */
typedef struct {
    /* A free outbound id, chosen by the app. */
    unsigned long conn_id;

    /* An IPv4 address, not a name, because looking up a name can block. */
    const char *host;
    unsigned short port;
} ArkConnect;

typedef struct {
    ArkSend *sends;
    size_t send_count;
    size_t send_capacity;

    ArkConnect *connects;
    size_t connect_count;
    size_t connect_capacity;

    /*
     * When to call update again if nothing happens, as an input->now_ms
     * value. Until then the platform may let the CPU sleep, which is how
     * an idle app costs (almost) nothing. It may call earlier, for example
     * when an event comes in, so the app still checks the time itself.
     * 0, the value at the start of every update, means "soon": on the
     * next tick, about a millisecond. A time already past means "now".
     */
    unsigned long wake_at_ms;
} ArkOutput;

#define ARK_APP_UPDATE(name) void name(ArkAppMemory *memory, const ArkInput *input, ArkOutput *output)
typedef ARK_APP_UPDATE(ArkAppUpdate);

/*
 * What the app asks for, like the size of a cloud machine. Every app states
 * it once, at file scope, with ARK_APP_RESOURCES:
 *
 *   ARK_APP_RESOURCES(64, 64, 25);   64 MiB + 64 MiB, a quarter of a core
 *
 * Memory is in whole MiB. CPU is a whole percent of one core, from 1 to
 * 100: below 1%, a guest's turns would be so few and short that switching
 * to it would waste much of them. Whole numbers only: a fraction like 0.5,
 * or a CPU share outside 1-100, stops the build (the typedef below),
 * instead of quietly becoming 0.
 *
 * Ark OS gives the app exactly this much permanent and transient memory.
 * The Ark hypervisor reads it from the kernel image before starting it as
 * a guest: it reserves the memory (plus 1 MiB for the kernel) and lets the
 * guest use at most that share of one CPU core. A guest that doesn't fit
 * in what's left isn't started.
 */
typedef struct {
    unsigned long permanent_memory_size; /* Bytes. */
    unsigned long transient_memory_size; /* Bytes. */
    unsigned long cpu_percent;           /* 1 to 100: a share of one core. */
} ArkAppResources;

#define ARK_MIB(n) ((unsigned long)(n) * 1024ul * 1024ul)

/* x % 1 only compiles for whole numbers, so a fraction like 0.5 is an
 * error. A false check makes the array's size -1, also an error, whose
 * message names the typedef. */
#define ARK_APP_RESOURCES(permanent_mib, transient_mib, cpu_percent) \
    typedef char ark_app_resources_must_be_whole_numbers_and_cpu_1_to_100[ \
        ((permanent_mib) % 1 == 0 && (transient_mib) % 1 == 0 && \
         (cpu_percent) % 1 == 0 && \
         (cpu_percent) >= 1 && (cpu_percent) <= 100) ? 1 : -1]; \
    const ArkAppResources ark_app_resources = { ARK_MIB(permanent_mib), ARK_MIB(transient_mib), (cpu_percent) }

extern const ArkAppResources ark_app_resources;

#endif
