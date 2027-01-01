#!/bin/bash
# A Windows 11 VM under QEMU, for testing the client on Windows.
set -eu

usage() {
    cat >&2 <<'USAGE'
Usage: vm.sh <vm-dir> install <windows-iso> <account> <public-key> <address>
       vm.sh <vm-dir> start <address>
       vm.sh <vm-dir> stop
       vm.sh <vm-dir> screen <file.ppm>
       vm.sh <vm-dir> monitor <command>...

Run it with sudo, on an x86-64 Linux PC with KVM, 12 GB of free memory and 120 GB
of free disk. It requires these Debian packages:
  qemu-system-x86 qemu-system-data qemu-utils ovmf swtpm swtpm-tools genisoimage
  ipxe-qemu seabios python3

install creates the VM in an empty <vm-dir>. It takes about an hour, and accepts
the licence terms of everything it installs. C:\setup.log ends with "Tools
installed" when it has finished.

<windows-iso>  Windows 11 Enterprise evaluation, English (GB)
<account>      The administrator account it creates, with no password
<public-key>   File of SSH public keys that can log in
<address>      Address SSH listens on, at port 2222

The VM's screen is on VNC at 127.0.0.1:5901, with no password.
USAGE
    exit 1
}

# Sends one command to QEMU's monitor and prints the reply.
monitor() {
    python3 - "$VM/monitor.sock" "$*" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
def read():
    b = b''
    while not b.endswith(b'(qemu) '):
        b += s.recv(4096)
    return b.decode(errors='replace')
read()
s.sendall((sys.argv[2] + '\n').encode())
# The first line is the monitor's echo of the command.
print(read().partition('\n')[2].removesuffix('(qemu) '), end='')
PY
}

# Starts QEMU in the background. $1 is the address SSH listens on, and the
# remaining arguments are added to QEMU's.
boot() {
    local address=$1
    shift
    mkdir -p "$VM/tpm"
    swtpm socket --tpm2 --tpmstate dir="$VM/tpm" --ctrl type=unixio,path="$VM/tpm.sock" --daemon --terminate
    qemu-system-x86_64 -name winvm -daemonize -pidfile "$VM/qemu.pid" \
        -machine q35,accel=kvm,smm=on -cpu host,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time \
        -smp 8 -m 12G -rtc base=localtime \
        -global driver=cfi.pflash01,property=secure,value=on \
        -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd \
        -drive if=pflash,format=raw,file="$VM/vars.fd" \
        -chardev socket,id=tpm,path="$VM/tpm.sock" -tpmdev emulator,id=tpm0,chardev=tpm -device tpm-tis,tpmdev=tpm0 \
        -drive file="$VM/disk.qcow2",if=none,id=hd0,discard=unmap -device ide-hd,drive=hd0,bus=ide.0 \
        -netdev user,id=net0,hostfwd=tcp:"$address":2222-:22 -device e1000e,netdev=net0 \
        -device qemu-xhci,id=xhci -device usb-tablet,bus=xhci.0 \
        -display none -vnc 127.0.0.1:1 -monitor unix:"$VM/monitor.sock",server,nowait \
        "$@"
}

install_windows() {
    local iso=$1 account=$2 key=$3 address=$4 tmp
    [ -f "$iso" ] || { echo "$iso: not found" >&2; exit 1; }
    [ -f "$key" ] || { echo "$key: not found" >&2; exit 1; }
    [[ $account =~ ^[A-Za-z][A-Za-z0-9_-]{0,19}$ ]] || { echo "$account: not a usable account name" >&2; exit 1; }
    [ ! -e "$VM/disk.qcow2" ] || { echo "$VM already contains a VM" >&2; exit 1; }

    tmp=$(mktemp -d)
    sed "s/@ACCOUNT@/$account/g" "$HERE/autounattend.xml" > "$tmp/autounattend.xml"
    cp "$HERE/setup.ps1" "$tmp/"
    cp "$key" "$tmp/vm.pub"
    genisoimage -quiet -J -r -V UNATTEND -o "$VM/unattend.iso" "$tmp"
    rm -r "$tmp"

    qemu-img create -q -f qcow2 "$VM/disk.qcow2" 120G
    cp /usr/share/OVMF/OVMF_VARS_4M.ms.fd "$VM/vars.fd"
    boot "$address" \
        -drive file="$iso",if=none,id=cd0,media=cdrom,readonly=on -device ide-cd,drive=cd0,bus=ide.1 \
        -drive file="$VM/unattend.iso",if=none,id=cd1,media=cdrom,readonly=on -device ide-cd,drive=cd1,bus=ide.2
    # The ISO boots only if a key is pressed within a few seconds.
    for _ in $(seq 15); do
        sleep 1
        monitor sendkey ret > /dev/null
    done
}

[ $# -ge 2 ] || usage
HERE=$(cd "$(dirname "$0")" && pwd)
VM=$(realpath "$1")
command=$2
shift 2
case "$command" in
install) [ $# = 4 ] || usage; install_windows "$@" ;;
start)   [ $# = 1 ] || usage; boot "$1" ;;
stop)    monitor system_powerdown > /dev/null ;;
screen)  [ $# = 1 ] || usage; monitor screendump "$(realpath -m "$1")" > /dev/null ;;
monitor) [ $# -ge 1 ] || usage; monitor "$@" ;;
*)       usage ;;
esac
