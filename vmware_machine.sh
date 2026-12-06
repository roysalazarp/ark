#!/usr/bin/env bash
# Usage: ./vmware_machine.sh IMAGE FOLDER NAME MEMORY_MIB
#                                make a VMware Fusion machine, FOLDER (ending
#                                in .vmwarevm), that boots the disk IMAGE
#        ./vmware_machine.sh IMAGE FOLDER NAME MEMORY_MIB debug PORT
#                                the same, then start it without a window,
#                                waiting for GDB on PORT, and show its serial
#                                port until it's turned off
#
# build_hypervisor.sh and build_arkos.sh use it for their "vmware" modes.
# For debugging, the image's program must be built with -D VMWARE_DEBUG, so
# it waits for the debugger (src/metal/shared/debugger.inc). macOS only.
set -euo pipefail

IMAGE="$1"
VM="$2"
NAME="$3"
MEMORY="$4"
MODE="${5:-}"
PORT="${6:-}"

VMRUN="/Applications/VMware Fusion.app/Contents/Library/vmrun"
VMX="$VM/machine.vmx"

# A machine still running from last time would hold on to its files.
# One stopped in the debugger may not answer vmrun: end its process.
"$VMRUN" -T fusion stop "$VMX" hard > /dev/null 2>&1 ||
    pkill -f "vmware-vmx.*$VMX" || true
rm -rf "$VM"
mkdir -p "$VM"

# A VMware disk (VMDK) with the same bytes, on an IDE controller, which the
# BIOS reads like any disk. VMware wants whole MiB: pad a copy.
cp "$IMAGE" "$VM/disk.img"
truncate -s 1M "$VM/disk.img"
qemu-img convert -f raw -O vmdk -o adapter_type=ide "$VM/disk.img" "$VM/disk.vmdk"
rm "$VM/disk.img"

# The machine: BIOS, one core, and
#   vhv.enable  VT-x and EPT inside the machine, for the hypervisor
#   serial0     the serial port, written to serial.log in this folder
cat > "$VMX" <<VMX
.encoding = "UTF-8"
config.version = "8"
virtualHW.version = "21"
displayName = "$NAME"
guestOS = "other-64"
firmware = "bios"
memsize = "$MEMORY"
numvcpus = "1"
vhv.enable = "TRUE"
ide0:0.present = "TRUE"
ide0:0.fileName = "disk.vmdk"
serial0.present = "TRUE"
serial0.fileType = "file"
serial0.fileName = "serial.log"
floppy0.present = "FALSE"
VMX

if [[ "$MODE" != "debug" ]]; then
    echo "Made $VM"
    echo "Open it in VMware Fusion, start it, then watch the serial port with:"
    echo "  tail -f $VM/serial.log"
    exit 0
fi

# VMware's GDB connection, on PORT of this Mac only. It uses the CPU's 4
# breakpoint registers, so at most 4 breakpoints at once, and it can only
# connect once the CPU is in 64-bit mode.
cat >> "$VMX" <<VMX
debugStub.listen.guest64 = "TRUE"
debugStub.port.guest64 = "$PORT"
debugStub.hideBreakpoints = "TRUE"
VMX
# nogui: no window; the serial port still goes to serial.log.
"$VMRUN" -T fusion start "$VMX" nogui
# Connecting before the CPU is in 64-bit mode would freeze the machine, so
# wait for the program to say it's waiting at its first line.
for _ in $(seq 60); do
    grep -q "waiting for the debugger" "$VM/serial.log" 2>/dev/null && break
    sleep 0.5
done
# VS Code waits for this exact line before it connects.
echo "VMware is waiting for the debugger on port $PORT"
# Then show the serial port until the machine is turned off. Don't end
# before: the machine would get the hangup signal of our terminal closing,
# and go with it.
tail -n +1 -f "$VM/serial.log" &
TAIL=$!
while "$VMRUN" -T fusion list | grep -qF "$VMX"; do
    sleep 1
done
kill "$TAIL"
