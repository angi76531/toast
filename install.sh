#!/bin/bash
set -Eeuo pipefail

# Toast - ChromeOS Linux environment installer

installdir="/usr/local/toast"
rootfs="$installdir/rootfs"
staging="$installdir/rootfs.tmp"
suite="trixie"
archive=""
mounted=()

if [ "$EUID" -ne 0 ]; then
    echo "Run this installer as root."
    exit 1
fi

for cmd in curl tar chroot mount umount; do
    command -v "$cmd" >/dev/null || {
        echo "Missing command: $cmd"
        exit 1
    }
done

case "$(uname -m)" in
    aarch64) arch="arm64"; dist="arm64v8" ;;
    x86_64)  arch="amd64"; dist="amd64" ;;
    *)
        echo "Unsupported architecture: $(uname -m)"
        exit 1
        ;;
esac

if [ -e "$rootfs" ] || [ -e "$staging" ]; then
    echo "Toast rootfs or staging directory already exists."
    exit 1
fi

read -r -p "Toast username [debian]: " toast_user
toast_user=${toast_user:-debian}

read -r -p "Start Toast automatically after ChromeOS boots? [y/N]: " toast_autostart
toast_autostart=${toast_autostart:-N}

case "$toast_autostart" in
    [Yy]|[Yy][Ee][Ss]) toast_autostart=true ;;
    *) toast_autostart=false ;;
esac

if [[ ! "$toast_user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    echo "Invalid username. Use lowercase letters, digits, underscores or hyphens."
    exit 1
fi

while true; do
    read -r -s -p "Password for $toast_user: " toast_password
    echo
    read -r -s -p "Confirm password: " toast_password_confirm
    echo

    if [ -z "$toast_password" ]; then
        echo "Password cannot be empty."
    elif [ "$toast_password" != "$toast_password_confirm" ]; then
        echo "Passwords do not match."
    else
        break
    fi
done

mkdir -p "$installdir"

cleanup() {
    echo "Cleaning up..."

    for ((i=${#mounted[@]}-1; i>=0; i--)); do
        if ! umount -R "${mounted[i]}"; then
            echo "WARNING: Could not unmount ${mounted[i]}."
            echo "Leaving rootfs intact for safety."
            return 1
        fi
    done

    rm -f "$rootfs/usr/sbin/policy-rc.d" 2>/dev/null || true
    [ -z "$archive" ] || rm -f "$archive"
    rm -rf "$staging"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Download Debian rootfs
archive=$(mktemp /tmp/toast-XXXXXX.tar.gz)
url="https://raw.githubusercontent.com/debuerreotype/docker-debian-artifacts/dist-$dist/$suite/oci/blobs/rootfs.tar.gz"

echo "Downloading Debian $arch rootfs..."
curl -fL --retry 3 "$url" -o "$archive"

# Extract rootfs
echo "Extracting rootfs..."
mkdir -p "$staging"
tar --numeric-owner -xzf "$archive" -C "$staging"

if [ ! -s "$staging/usr/lib/os-release" ] || [ ! -x "$staging/usr/bin/dash" ]; then
    echo "Invalid rootfs archive."
    exit 1
fi

mv "$staging" "$rootfs"
echo "Rootfs installed."

# Configure repositories
rm -f "$rootfs/etc/apt/sources.list.d/debian.sources"

cat > "$rootfs/etc/apt/sources.list" <<EOF
deb http://deb.debian.org/debian $suite main contrib non-free non-free-firmware
deb http://deb.debian.org/debian ${suite}-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security ${suite}-security main contrib non-free non-free-firmware
EOF

# Configure hostname and DNS
echo "toast" > "$rootfs/etc/hostname"

cat > "$rootfs/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 toast
::1 localhost ip6-localhost ip6-loopback
EOF

rm -f "$rootfs/etc/resolv.conf"
cp /etc/resolv.conf "$rootfs/etc/resolv.conf"

# Prepare chroot
echo "Preparing chroot..."
for dir in dev proc sys run; do
    mkdir -p "$rootfs/$dir"
done

mount --rbind /dev "$rootfs/dev"
mounted+=("$rootfs/dev")
mount --make-rslave "$rootfs/dev"

mount -t proc proc "$rootfs/proc"
mounted+=("$rootfs/proc")

mount --rbind /sys "$rootfs/sys"
mounted+=("$rootfs/sys")
mount --make-rslave "$rootfs/sys"

# Prevent package scripts from starting services
cat > "$rootfs/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod +x "$rootfs/usr/sbin/policy-rc.d"

# Install packages
echo "Updating package lists..."
chroot "$rootfs" apt-get update

echo "Installing XFCE, Firefox and Wayland components..."
DEBIAN_FRONTEND=noninteractive chroot "$rootfs" \
    apt-get install -y --no-install-recommends \
    python3 \
    passwd \
    sudo \
    dbus \
    dbus-bin \
    dbus-x11 \
    seatd \
    libseat1 \
    xfce4 \
    xfce4-goodies \
    xfce4-terminal \
    firefox-esr \
    labwc \
    xwayland \
    wayland-utils

# Create user
echo "Creating Debian user..."

if ! chroot "$rootfs" getent group "$toast_user" >/dev/null; then
    chroot "$rootfs" groupadd -g 1001 "$toast_user"
fi

chroot "$rootfs" useradd -m -u 1001 -g "$toast_user" -s /bin/bash "$toast_user"

printf '%s:%s\n' "$toast_user" "$toast_password" | chroot "$rootfs" chpasswd
unset toast_password toast_password_confirm

chroot "$rootfs" usermod -aG sudo "$toast_user"
chroot "$rootfs" chown -R 1001:1001 "/home/$toast_user"

# Install session controller
echo "Installing seatd session controller..."
mkdir -p "$rootfs/usr/local/bin"

cat > "$rootfs/usr/local/bin/modmium-seat-controller.py" <<'CONTROLLER'
#!/usr/bin/python3
import ctypes as C
import os
import select
import struct
import subprocess
import time
import signal

lib = C.CDLL("libseat.so.1", use_errno=True)

ENABLE = C.CFUNCTYPE(None, C.c_void_p, C.c_void_p)
DISABLE = C.CFUNCTYPE(None, C.c_void_p, C.c_void_p)

class Listener(C.Structure):
    _fields_ = [("enable_seat", ENABLE), ("disable_seat", DISABLE)]

lib.libseat_open_seat.argtypes = [C.POINTER(Listener), C.c_void_p]
lib.libseat_open_seat.restype = C.c_void_p
lib.libseat_disable_seat.argtypes = [C.c_void_p]
lib.libseat_disable_seat.restype = C.c_int
lib.libseat_close_seat.argtypes = [C.c_void_p]
lib.libseat_close_seat.restype = C.c_int
lib.libseat_switch_session.argtypes = [C.c_void_p, C.c_int]
lib.libseat_switch_session.restype = C.c_int
lib.libseat_dispatch.argtypes = [C.c_void_p, C.c_int]
lib.libseat_dispatch.restype = C.c_int

def display_method(method):
    if method == "ReleaseOwnership":
        try:
            with open("/run/frecon/vt1", "w") as frecon:
                frecon.write("\033]drmdropmaster\007")
            time.sleep(1)
        except OSError as e:
            print("[display] Frecon release failed: " + str(e),
                  flush=True)
    try:
        p = subprocess.run([
            "/usr/bin/dbus-send",
            "--bus=unix:path=/run/dbus/system_bus_socket",
            "--print-reply",
            "--dest=org.chromium.DisplayService",
            "/org/chromium/DisplayService",
            "org.chromium.DisplayServiceInterface." + method
        ], capture_output=True, text=True, timeout=5)
        output = (p.stdout + p.stderr).strip()
        print("[display] " + method + ": " + output, flush=True)
        return p.returncode == 0 and "boolean true" in p.stdout
    except Exception as e:
        print("[display] " + method + " failed: " + str(e), flush=True)
        return False

class SeatClient:
    def __init__(self, name, controller=False):
        self.name = name
        self.controller = controller
        self.enabled = False
        self.handle = None
        self.keyboard_fd = None
        self.modifiers = set()
        self.ever_enabled = False
        self.first_disable = True
        self.desktop_seen = False
        self.enable_cb = ENABLE(self.on_enable)
        self.disable_cb = DISABLE(self.on_disable)
        self.listener = Listener(self.enable_cb, self.disable_cb)
        self.handle = lib.libseat_open_seat(C.byref(self.listener), None)
        if not self.handle:
            raise OSError(C.get_errno(), "libseat_open_seat failed")

    def on_enable(self, seat, data):
        self.handle = seat
        if self.controller and self.ever_enabled:
            display_method("TakeOwnership")
        self.ever_enabled = True
        self.enabled = True
        self.modifiers.clear()
        if self.controller:
            try:
                self.keyboard_fd = os.open(
                    "/dev/input/event0", os.O_RDONLY | os.O_NONBLOCK
                )
            except OSError as e:
                print("[controller] keyboard open failed: " + str(e), flush=True)
        print("[" + self.name + "] ENABLED", flush=True)

    def on_disable(self, seat, data):
        self.enabled = False
        self.modifiers.clear()
        self.desktop_seen = True
        if self.keyboard_fd is not None:
            os.close(self.keyboard_fd)
            self.keyboard_fd = None
        if self.controller:
            display_method("ReleaseOwnership")
        result = lib.libseat_disable_seat(seat)
        print("[" + self.name + "] DISABLED; ack=" + str(result), flush=True)

    def close(self):
        if self.keyboard_fd is not None:
            os.close(self.keyboard_fd)
            self.keyboard_fd = None
        if self.handle:
            lib.libseat_close_seat(self.handle)
            self.handle = None

def wait_enabled(client):
    deadline = time.monotonic() + 5
    while not client.enabled and time.monotonic() < deadline:
        if lib.libseat_dispatch(client.handle, 100) < 0:
            raise RuntimeError("libseat dispatch failed")
    if not client.enabled:
        raise TimeoutError(client.name + " did not activate")

def main():
    print("Reserving seatd session 0.", flush=True)
    dummy = SeatClient("reservation")
    wait_enabled(dummy)
    dummy.close()

    controller = SeatClient("controller", controller=True)
    wait_enabled(controller)
    print("Controller is session 1; labwc should become session 2.", flush=True)

    event_format = struct.Struct("@llHHi")
    ctrl_codes = {29, 97}
    alt_codes = {56, 100}
    shift_codes = {42, 54}

    try:
        while True:
            timeout = 25 if controller.enabled else 100
            if lib.libseat_dispatch(controller.handle, timeout) < 0:
                raise RuntimeError("libseat dispatch failed")
            fd = controller.keyboard_fd
            if not controller.enabled or fd is None:
                continue
            ready, _, _ = select.select([fd], [], [], 0)
            if not ready:
                continue
            data = os.read(fd, event_format.size * 64)

            for offset in range(0, len(data) - event_format.size + 1,
                               event_format.size):
                _, _, typ, code, value = event_format.unpack_from(data, offset)
                if typ != 1:
                    continue
                if code in ctrl_codes | alt_codes | shift_codes:
                    if value == 0:
                        controller.modifiers.discard(code)
                    elif value == 1:
                        controller.modifiers.add(code)
                    continue
                if code == 57 and value == 1:
                    mods = controller.modifiers
                    if (mods & ctrl_codes and mods & alt_codes
                            and not (mods & shift_codes)):
                        print("[controller] Ctrl+Alt+Space: requesting Toast session",
                              flush=True)
                        result = lib.libseat_switch_session(controller.handle, 2)
                        print("[controller] switch result: " + str(result),
                              flush=True)
    finally:
        controller.close()

if __name__ == "__main__":
    signal.signal(signal.SIGTERM,
                  lambda *_: (_ for _ in ()).throw(SystemExit(0)))
    main()
CONTROLLER

chmod 755 "$rootfs/usr/local/bin/modmium-seat-controller.py"

# Install XKB configuration
echo "Installing keyboard configuration..."
mkdir -p "$rootfs/home/$toast_user/.config/xkb/rules"
mkdir -p "$rootfs/home/$toast_user/.config/xkb/symbols"

cat > "$rootfs/home/$toast_user/.config/xkb/rules/evdev" <<'XKB_RULES'
! include %S/evdev

! option = symbols
  modmium:seat-switch = +modmium(switch)
XKB_RULES

cat > "$rootfs/home/$toast_user/.config/xkb/symbols/modmium" <<'XKB_SYMBOLS'
partial alphanumeric_keys
xkb_symbols "switch" {
    key <SPCE> {
        type[Group1] = "CTRL+ALT",
        symbols[Group1] = [
            space,
            space,
            space,
            space,
            XF86Switch_VT_1
        ]
    };
};
XKB_SYMBOLS

chown -R 1001:1001 "$rootfs/home/$toast_user/.config"

# Remove temporary package policy
rm -f "$rootfs/usr/sbin/policy-rc.d"

# Save selected account configuration
printf 'TOAST_USER=%s\nTOAST_AUTOSTART=%s\n' "$toast_user" "$toast_autostart" > "$installdir/config"
chmod 600 "$installdir/config"

# Configure sudo access
mkdir -p "$rootfs/etc/sudoers.d"
printf '%s ALL=(ALL:ALL) ALL\n' "$toast_user" > "$rootfs/etc/sudoers.d/90-toast-user"
chmod 0440 "$rootfs/etc/sudoers.d/90-toast-user"
chroot "$rootfs" visudo -cf /etc/sudoers.d/90-toast-user


# Install launcher
echo "Installing Toast launcher..."

cat > "$installdir/launcher.sh" <<'LAUNCHER'
#!/bin/bash
set -u

TOAST_ROOT="/usr/local/toast"
R="$TOAST_ROOT/rootfs"
TOAST_USER="debian"
. "$TOAST_ROOT/config"

released=0
mounted=""
seatd_pid=""
controller_pid=""

SESSION_SCRIPT="$R/tmp/toast-session.sh"
RUNTIME_NAME="toast-runtime-$$"
RUNTIME_DIR="$R/tmp/$RUNTIME_NAME"

mkdir -p "$R/run" "$R/tmp"
chmod 1777 "$R/tmp"

cleanup() {
    [ -n "$controller_pid" ] && kill "$controller_pid" 2>/dev/null || true
    [ -n "$seatd_pid" ] && kill "$seatd_pid" 2>/dev/null || true

    for p in $mounted; do
        umount -R "$R$p" 2>/dev/null || true
    done

    rm -f "$SESSION_SCRIPT"
    rm -rf "$RUNTIME_DIR"

    if [ "$released" = 1 ]; then
        dbus-send --system --type=method_call \
            --dest=org.chromium.DisplayService \
            /org/chromium/DisplayService \
            org.chromium.DisplayServiceInterface.TakeOwnership \
            >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$(id -u)" != 0 ]; then
    echo "Run Toast as root."
    exit 1
fi

if [ ! -x "$R/usr/bin/startxfce4" ] ||
   [ ! -x "$R/usr/sbin/seatd" ] ||
   [ ! -f "$R/usr/local/bin/modmium-seat-controller.py" ]; then
    echo "Toast rootfs is missing required components."
    exit 1
fi

ensure_bind() {
    local source="$1"
    local target="$R$1"

    mkdir -p "$target"

    if mountpoint -q "$target"; then
        return
    fi

    mount --rbind "$source" "$target"
    mount --make-rslave "$target"
    mounted="$1 $mounted"
}

ensure_bind /dev
ensure_bind /proc
ensure_bind /sys
ensure_bind /run/udev
ensure_bind /run/dbus
ensure_bind /run/frecon

CARD_GID=$(stat -c "%g" "$R/dev/dri/card0")
INPUT_GID=$(stat -c "%g" "$R/dev/input/event0")

ensure_group() {
    local gid="$1"
    local preferred="$2"
    local existing
    local next_gid=60000

    existing=$(awk -F: -v gid="$gid" '$3 == gid {print $1; exit}' "$R/etc/group")

    if [ "$preferred" = "host-video" ] && [ "$existing" = "sudo" ]; then
        chroot "$R" groupmod -n host-video sudo

        while awk -F: -v gid="$next_gid" '$3 == gid {found=1} END {exit !found}' "$R/etc/group"; do
            next_gid=$((next_gid - 1))
        done

        chroot "$R" groupadd -g "$next_gid" sudo
        echo host-video
    elif [ -n "$existing" ]; then
        echo "$existing"
    else
        chroot "$R" groupadd -g "$gid" "$preferred"
        echo "$preferred"
    fi
}

VIDEO_GROUP=$(ensure_group "$CARD_GID" host-video)
INPUT_GROUP=$(ensure_group "$INPUT_GID" host-input)

DEBIAN_UID=$(chroot "$R" id -u "$TOAST_USER")
DEBIAN_GID=$(chroot "$R" id -g "$TOAST_USER")

chroot "$R" usermod -aG "$VIDEO_GROUP,$INPUT_GROUP,sudo" "$TOAST_USER"
chown -R "$DEBIAN_UID:$DEBIAN_GID" "$R/home/$TOAST_USER"

cp /etc/resolv.conf "$R/etc/resolv.conf"

mkdir -p "$RUNTIME_DIR"
chmod 700 "$RUNTIME_DIR"
chown "$DEBIAN_UID:$DEBIAN_GID" "$RUNTIME_DIR"

cat > "$SESSION_SCRIPT" <<'SESSION'
#!/bin/sh
set -eu
cd "$HOME"
echo "Starting Toast XFCE Wayland session."
echo "Renderer: Pixman"
echo "Toggle environments with Ctrl+Alt+Space."
exec dbus-run-session -- startxfce4 --wayland
SESSION
chmod 755 "$SESSION_SCRIPT"

nohup chroot "$R" /usr/bin/env SEATD_VTBOUND=0 \
    /usr/sbin/seatd -g "$VIDEO_GROUP" -l info \
    >/tmp/toast-seatd.log 2>&1 &
seatd_pid=$!

for i in $(seq 1 50); do
    [ -S "$R/run/seatd.sock" ] && break
    sleep 0.1
done

if [ ! -S "$R/run/seatd.sock" ]; then
    echo "seatd failed. See /tmp/toast-seatd.log"
    exit 1
fi

nohup chroot "$R" /usr/bin/env \
    LIBSEAT_BACKEND=seatd \
    SEATD_SOCK=/run/seatd.sock \
    /usr/bin/python3 /usr/local/bin/modmium-seat-controller.py \
    >/tmp/toast-seat-controller.log 2>&1 &
controller_pid=$!

for i in $(seq 1 50); do
    grep -q "Controller is session 1" /tmp/toast-seat-controller.log 2>/dev/null && break
    sleep 0.1
done

if ! grep -q "Controller is session 1" /tmp/toast-seat-controller.log 2>/dev/null; then
    echo "Session controller failed. See /tmp/toast-seat-controller.log"
    exit 1
fi

released=1

chroot --userspec="$DEBIAN_UID:$DEBIAN_GID" \
    --groups="$CARD_GID,$INPUT_GID" "$R" \
    /usr/bin/env \
    HOME=/home/$TOAST_USER USER=$TOAST_USER LOGNAME=$TOAST_USER \
    PATH=/usr/local/bin:/usr/bin:/bin \
    XDG_RUNTIME_DIR="/tmp/$RUNTIME_NAME" \
    XDG_SESSION_TYPE=wayland \
    XDG_CURRENT_DESKTOP=XFCE \
    LIBSEAT_BACKEND=seatd \
    SEATD_SOCK=/run/seatd.sock \
    SEATD_VTBOUND=0 \
    XKB_DEFAULT_RULES=evdev \
    XKB_DEFAULT_MODEL=pc105 \
    XKB_DEFAULT_LAYOUT=us \
    XKB_DEFAULT_OPTIONS=modmium:seat-switch \
    WLR_RENDERER=pixman \
    /bin/sh /tmp/toast-session.sh

status=$?
echo "Toast session ended with status $status"
exit "$status"
LAUNCHER

chmod 755 "$installdir/launcher.sh"

cat > /usr/local/bin/toast <<'WRAPPER'
#!/bin/sh
exec /usr/local/toast/launcher.sh "$@"
WRAPPER

chmod 755 /usr/local/bin/toast

# Configure optional ChromeOS auto-start
if [ "$toast_autostart" = true ]; then
    cat > /etc/init/toast.conf <<'UPSTART'
description "Start Toast Linux desktop"

start on started boot-complete

console log
exec /usr/local/bin/toast
UPSTART

    echo "Toast auto-start enabled."
else
    rm -f /etc/init/toast.conf
    echo "Toast auto-start disabled."
fi

if command -v initctl >/dev/null 2>&1; then
    initctl reload-configuration
fi

echo
# Verify generated files and flush them to persistent storage.
for file in "$installdir/config" "$installdir/launcher.sh" /usr/local/bin/toast; do
    if [ ! -s "$file" ]; then
        echo "ERROR: Generated file is missing or empty: $file"
        exit 1
    fi
done

if [ "$toast_autostart" = true ] && [ ! -s /etc/init/toast.conf ]; then
    echo "ERROR: Auto-start job is missing or empty."
    exit 1
fi

sync

echo "Toast installation completed!"
echo "Rootfs: $rootfs"
echo "Launcher: /usr/local/bin/toast"
echo "Architecture: $arch"
echo "Debian release: $suite"
echo "run /usr/local/bin/toast to start or just type toast"
