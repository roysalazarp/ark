# Decisions

What we decided about where Ark is going, and why. Change this file when a
decision changes.

## Goal

A cloud where the customer's program is the whole machine: no Linux, no
containers. The program and the kernel boot as one image, so each machine is
small, boots in milliseconds, has a tiny attack surface, and many fit on one
host.

It's a 10-15 year project, in stages:

- **Years 1-3:** customers write C apps against Ark's API.
- **Years 3-7:** a full cloud: storage, a built-in database, and Rust.
- **Year 7 and on:** our own language and toolchain.

## Program model

One program per machine. There are no processes, threads, `fork` or POSIX.

The app is what `src/app/app.c` is today: freestanding C89 with no libc. The
kernel calls it through `include/ark/platform.h` (`ark_app_update`). Ark's
modules (`http`, `postgres`, `upstream`, `memory`, `text`) are the SDK.

The kernel gives the app its memory, and the app never allocates.

The app doesn't link to the platform's functions. The platform hands them
over as a table of function pointers, `ArkPlatformApi` (today only `log`),
inside `ArkAppMemory`, the struct it passes on every update. We do it this
way because that's how Handmade Hero does it. What it gets us:

- **The same app on every platform.** Linux puts its own `log` in the table,
  and Ark OS puts in one that writes to the serial port.
- **Hot reload.** The app links to nothing in the platform, so the Linux
  server can swap it while running. A freshly loaded app has empty globals,
  but it gets the table again on its next update.
- **No globals, no libc.** Everything the app can call is in one place.

The app owns the machine. The platform is the easy tier: a very thin layer
that does the common work, which most apps rely on. Under it, the app may use
the hardware directly (other cores, interrupts, devices, page tables) from C
with inline assembly, or from assembly. Nothing in Ark stops it. That's safe
because the hypervisor, not Ark, keeps customers apart. Going around the
platform means the app takes over that part, and the platform can't help with
it.

Multicore comes later, still without threads: either one copy of the app per
core, sharing nothing, or the kernel handing handlers out to cores. An app
that wants something else can start and run the other cores itself.

## Build

The app and the kernel are linked into one image. The kernel doesn't load
the app at boot. `./build_os.sh asm` does it in three steps:

1. Compile the app (every `.c` file in `src/` outside `src/platform/`) and
   bundle it into a static library, `debug/arkos/app.a`. This is the program a
   customer writes; it knows nothing about the kernel.
2. Assemble the kernel.
3. Link the kernel and `app.a` into `kernel.elf`.

Calling something Ark doesn't have, like `fork` or `printf`, fails at compile
or link time, on purpose.

Later an `ark build` tool does this for customers. Customers send us source,
not finished images.

## Local equals production

What runs locally is what runs in the cloud: the same image byte for byte,
the same virtio hardware, and the same limits, set in one config file. Cloud
services have local stand-ins.

Emulation is slow on ARM Macs. That's acceptable: being correct matters more
than being fast.

## Hardware

x86-64 first, ARM later.

Today Ark OS boots through the BIOS in QEMU. For the cloud it needs:

- a network driver and TCP/IP
- virtio-net and virtio-block
- direct 64-bit boot, like Firecracker's

Booting on EC2 through the BIOS would need ENA and NVMe drivers instead, so
virtio comes first.

## Other languages

- **Rust** fits: `#![no_std]`, the `x86_64-unknown-none` target, and a crate
  we ship that wraps `include/ark/`.
- **Go** is harder. TinyGo could work, but its reflection is partial and it
  runs on one core.
- **Python and Node** need Linux compatibility, which we're not building now.

## Our own language (later)

Close to assembly, not to C. It has real instructions (`mov`, `add`, `mul`),
plus what makes assembly hard to read: named variables instead of registers,
`if` and `while`, structs, and typed functions. Each line maps to about one
instruction.

It has its own small backend, not LLVM.

The compiler is written in assembly: single-pass, with macros, and designed
from the output we want. Later it's rewritten in the language itself. It lives
in its own folder, such as `compiler/`.

Things to learn from: PL/360, HLA, MASM's `.if`/`.while`, C--, and QBE's IL.

## Config and secrets (an idea, still investigating)

This isn't decided yet. We don't know yet how we'll do it, or whether this
is the right way. It's an idea.

The app gets its settings, like the database's address and password,
through `ArkConfig`. On Linux they come from an environment variable. Ark OS
has nothing like that, so today the list is empty.

Secrets shouldn't be compiled into the image. Anyone who gets a copy of the
image, from a registry or a snapshot, could read them. Wiping them from
memory after boot doesn't help, because the image file still has them. So
the image stays the same everywhere and holds no secrets, and each machine
gets its own settings when it starts.

Where the kernel could read them from:

- **A slot on the disk, after the image.** A disk is a row of 512-byte
  sectors. When we install on a machine, we pad the image to a fixed size,
  say 1 MiB, and put that machine's settings right after it. The kernel
  reads those sectors at boot, like the boot sector reads the kernel. This
  works anywhere we boot from a disk: QEMU, a USB stick, or an EBS volume on
  AWS bare metal. Anyone who can read the disk can still read the settings.
- **Later, the network.** Once Ark OS has one, it could ask at boot,
  for example from AWS's metadata service, and nothing is stored on the disk.

Either way the app sees the same `ArkConfig`. Only the kernel knows where
it came from.

## Open questions

- What's the first paying product, and who buys it?
- How do we spread work across cores?
- Where does data live between requests?
- When do we add ARM?
