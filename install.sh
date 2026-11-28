#!/bin/bash
#
# Installs Tailscale on a Knulli device (tested on Anbernic RG35XX H, Knulli
# Scarab) so the device can join an existing tailnet as a plain client.
#
# Nothing here turns the device into a subnet router or an exit node: no
# --advertise-routes, no IP forwarding, no SNAT changes, no overlay save.
#
# Pipe-friendly. The curl one-liner and its options are documented in README.md.

set -euo pipefail

TS_VERSION="${TS_VERSION:-1.104.7}"
TS_DIR=/userdata/tailscale
STATE_DIR="$TS_DIR/state"
PIDFILE=/var/run/tailscaled.pid
# Runtime directory shared by tailscaled and the tailscale CLI. The daemon
# default-sockets to $RUNDIR/tailscaled.sock and the CLI looks in the same
# place, so both stay in step without passing --socket.
RUNDIR=/var/run/tailscale
SOCK="$RUNDIR/tailscaled.sock"
LOG="$TS_DIR/tailscaled.log"
SERVICE=/userdata/system/services/tailscale
PKG_BASE=https://pkgs.tailscale.com/stable
TMPDIR_INSTALL=/userdata/temp

LOGIN_MODE=auto
ACCEPT_ROUTES_MODE=auto

die() {
    echo "error: $*" >&2
    exit 1
}

warn() {
    echo "warning: $*" >&2
}

# Retry a predicate once per second until it succeeds or <seconds> runs out.
wait_until() {
    local seconds=$1
    shift
    while [ "$seconds" -gt 0 ]; do
        "$@" && return 0
        seconds=$((seconds - 1))
        sleep 1
    done
    return 1
}

# True when no tailscaled process started from this install is left. The
# trailing space keeps the match off lookalikes such as a 'tail -f' on
# tailscaled.log, and the pidfile covers a daemon that was started with no
# arguments at all.
tailscaled_stopped() {
    if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE" 2>/dev/null)" 2>/dev/null; then
        return 1
    fi
    ! pgrep -f "$TS_DIR/tailscaled " > /dev/null 2>&1
}

socket_ready() {
    [ -S "$SOCK" ]
}

usage() {
    cat << EOF
Usage: install.sh [options]

Installs Tailscale on Knulli and registers a boot service that runs tailscaled.
Re-running it replaces the binaries and keeps the existing login.

Options:
  --version X.Y.Z       Tailscale version to install (default: $TS_VERSION)
  --login               Log in even if this device already has a login
                        (re-applies --accept-routes)
  --no-login            Do not log in; run 'tailscale up' yourself later
  --no-accept-routes    Do not accept routes advertised by other tailnet nodes
                        (needs --login when the node is already logged in)
  -h, --help            Show this help

Environment:
  TS_VERSION            Same as --version

Piped usage passes options after -s --, for example:
  curl -fsSL <url> | bash -s -- --version 1.104.7
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --version)
            [ $# -ge 2 ] || die "--version needs an argument"
            TS_VERSION="$2"
            shift 2
            ;;
        --login)
            LOGIN_MODE=force
            shift
            ;;
        --no-login)
            LOGIN_MODE=never
            shift
            ;;
        --no-accept-routes)
            ACCEPT_ROUTES_MODE=never
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1 (try --help)"
            ;;
    esac
done

cleanup() {
    [ -n "${WORKDIR:-}" ] && [ -d "$WORKDIR" ] && rm -rf "$WORKDIR"
    return 0
}

# --- preflight -------------------------------------------------------------

case "$TS_VERSION" in
    ''|*[!0-9.]*) die "invalid version '$TS_VERSION' (expected something like 1.104.7)" ;;
esac

[ "$(id -u)" -eq 0 ] || die "run this as root (Knulli's default root password is 'linux')"

OLD_VERSION=""
if [ -x "$TS_DIR/tailscale" ]; then
    OLD_VERSION=$("$TS_DIR/tailscale" version 2>/dev/null || true)
    OLD_VERSION=${OLD_VERSION%%$'\n'*}
fi

command -v uname > /dev/null || die "uname not found"
MACHINE=$(uname -m)

case "$MACHINE" in
    aarch64|arm64)     ARCH=arm64 ;;
    armv7l|armv8l|arm) ARCH=arm ;;
    *) die "unsupported architecture: $MACHINE (H700 devices report aarch64)" ;;
esac

command -v knulli-services > /dev/null || die "knulli-services not found; is this really Knulli?"
command -v wget > /dev/null || die "wget not found"
command -v tar > /dev/null || die "tar not found"
command -v pgrep > /dev/null || die "pgrep not found (busybox or procps is required to stop an old daemon)"
command -v pkill > /dev/null || die "pkill not found (busybox or procps is required to stop an old daemon)"
command -v sha256sum > /dev/null || warn "sha256sum not found, skipping download verification"

[ -w /userdata ] || die "/userdata is not writable"
[ -d /userdata/system ] || die "/userdata/system not found; is the SHARE partition mounted?"

# The tarball is ~38 MB and extracts to ~70 MB, so the temp copy peaks near
# 110 MB; leave headroom for the move into place.
NEEDED_KB=153600
AVAILABLE_KB=$(df -k /userdata 2>/dev/null | awk 'NR==2 {print $4}')
case "$AVAILABLE_KB" in
    ''|*[!0-9]*)
        warn "could not determine free space on /userdata"
        ;;
    *)
        if [ "$AVAILABLE_KB" -lt "$NEEDED_KB" ]; then
            die "/userdata has $((AVAILABLE_KB / 1024)) MB free, this install needs about 150 MB"
        fi
        ;;
esac

YEAR=$(date +%Y)
if [ "$YEAR" -lt 2024 ]; then
    warn "system clock reads $YEAR, HTTPS downloads may fail on certificate validation"
    warn "connect the device to WiFi, let the clock sync, then re-run"
fi

if ! ip -o -4 route show to default > /dev/null 2>&1 || [ -z "$(ip -o -4 route show to default)" ]; then
    warn "no default route yet; the login step needs internet access"
fi

TARBALL="tailscale_${TS_VERSION}_${ARCH}.tgz"
PKG_DIR="tailscale_${TS_VERSION}_${ARCH}"
URL="$PKG_BASE/$TARBALL"

echo "Installing Tailscale $TS_VERSION ($ARCH) into $TS_DIR"
if [ -n "$OLD_VERSION" ]; then
    echo "Currently installed: $OLD_VERSION"
fi

# --- stop anything already running ----------------------------------------

echo "Stopping any running tailscaled"
knulli-services stop tailscale > /dev/null 2>&1 || true
pkill -f "$TS_DIR/tailscaled " 2>/dev/null || true
if ! wait_until 10 tailscaled_stopped; then
    warn "tailscaled did not exit, sending SIGKILL"
    pkill -9 -f "$TS_DIR/tailscaled " 2>/dev/null || true
    wait_until 5 tailscaled_stopped || die "could not stop tailscaled; reboot the device and re-run"
fi

# Both belong to the daemon that just exited. The socket matters most: leaving
# it behind lets the readiness check below pass before the new daemon listens.
rm -f "$PIDFILE"
rm -rf "$RUNDIR"

# --- download and verify ---------------------------------------------------

WORKDIR="$TMPDIR_INSTALL/tailscale-install"
trap cleanup EXIT
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
cd "$WORKDIR"

echo "Downloading $URL"
wget -q -O "$TARBALL" "$URL" || die "download failed; check WiFi, DNS and the clock (try 'date')"

if command -v sha256sum > /dev/null; then
    if wget -q -O "$TARBALL.sha256" "$URL.sha256"; then
        EXPECTED=$(awk '{print $1}' "$TARBALL.sha256")
        ACTUAL=$(sha256sum "$TARBALL" | awk '{print $1}')
        [ "$EXPECTED" = "$ACTUAL" ] || die "checksum mismatch for $TARBALL"
        echo "Checksum OK"
    else
        warn "no checksum published for $TARBALL, skipping verification"
    fi
fi

echo "Extracting"
tar -xzf "$TARBALL" || die "extraction failed"

# --- install binaries ------------------------------------------------------

# The state directory is kept across runs: it holds the node identity and the
# login, so an upgrade does not re-register the device.
#
# A regular file at $STATE_DIR is the single-file state layout, in which the
# daemon ran with '-state <file>'. Move it into the directory layout used here
# so the node stays logged in.
if [ -f "$STATE_DIR" ]; then
    LEGACY_STATE="$TS_DIR/state.legacy.$$"
    mv -f "$STATE_DIR" "$LEGACY_STATE"
    mkdir -p "$STATE_DIR"
    mv -f "$LEGACY_STATE" "$STATE_DIR/tailscaled.state"
    echo "Migrated single-file state to $STATE_DIR/tailscaled.state"
fi
mkdir -p "$STATE_DIR"

for bin in tailscale tailscaled; do
    [ -f "$PKG_DIR/$bin" ] || die "$bin missing from the tarball"
    mv -f "$PKG_DIR/$bin" "$TS_DIR/$bin"
    chmod 755 "$TS_DIR/$bin"
done

if ! "$TS_DIR/tailscale" version > /dev/null 2>&1; then
    die "installed binary does not run; architecture ${ARCH} may not match this device"
fi
INSTALLED_VERSION=$("$TS_DIR/tailscale" version 2>/dev/null || true)
INSTALLED_VERSION=${INSTALLED_VERSION%%$'\n'*}
echo "Installed: ${INSTALLED_VERSION:-$TS_VERSION}"

# --- service ---------------------------------------------------------------

echo "Writing $SERVICE"
mkdir -p /userdata/system/services

{
    cat << 'HEADER'
#!/bin/bash
#
# Knulli user service: starts and stops tailscaled.
#
# Tailscale preferences (accept-routes, exit node, ...) live in the state
# directory, so this only needs to run the daemon.

HEADER
    printf 'TS_DIR=%s\n' "$TS_DIR"
    printf 'STATE_DIR=%s\n' "$STATE_DIR"
    printf 'LOG=%s\n' "$LOG"
    printf 'PIDFILE=%s\n' "$PIDFILE"
    cat << 'BODY'

# Print the daemon's pid, or fail when the pidfile is missing, stale, or points
# at a process that is no longer alive.
running_pid() {
    local pid
    [ -f "$PIDFILE" ] || return 1
    pid=$(cat "$PIDFILE")
    [ -n "$pid" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    echo "$pid"
}

ensure_tun() {
    mkdir -p /dev/net
    [ -c /dev/net/tun ] && return 0
    mknod /dev/net/tun c 10 200 || return 1
    chmod 600 /dev/net/tun
}

start() {
    ensure_tun || { echo "tailscale: cannot create /dev/net/tun" >&2; exit 1; }
    [ -x "$TS_DIR/tailscaled" ] || { echo "tailscale: $TS_DIR/tailscaled missing, run install.sh" >&2; exit 1; }
    running_pid > /dev/null && return 0

    # nohup keeps the daemon alive when the service is started from an
    # interactive SSH session. $! is the pid of tailscaled either way.
    launch=()
    if command -v nohup > /dev/null 2>&1; then
        launch=(nohup)
    fi
    "${launch[@]}" "$TS_DIR/tailscaled" -statedir "$STATE_DIR" >> "$LOG" 2>&1 &
    echo $! > "$PIDFILE"
}

stop() {
    local pid comm

    if ! pid=$(running_pid); then
        rm -f "$PIDFILE"
        return 0
    fi

    # Never signal a recycled pid: only kill it when it is still tailscaled.
    comm=$(cat "/proc/$pid/comm" 2>/dev/null || ps -p "$pid" -o comm= 2>/dev/null || true)
    comm=${comm%%$'\n'*}
    comm=${comm##*/}
    case "$comm" in
        tailscaled) ;;
        '')
            echo "tailscale: cannot identify pid $pid; not signalling it (kill $pid manually)" >&2
            rm -f "$PIDFILE"
            return 0
            ;;
        *)
            echo "tailscale: pid $pid is not tailscaled ($comm); dropping stale pidfile" >&2
            rm -f "$PIDFILE"
            return 0
            ;;
    esac

    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 10); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    kill -9 "$pid" 2>/dev/null || true
    rm -f "$PIDFILE"
}

status() {
    local pid

    if pid=$(running_pid); then
        echo "tailscaled running (pid $pid)"
        "$TS_DIR/tailscale" status
        return 0
    fi
    echo "tailscaled not running"
    return 1
}

case "$1" in
    start)  start ;;
    stop)   stop ;;
    status) status ;;
    *)      exit 0 ;;
esac
BODY
} > "$SERVICE"
chmod 755 "$SERVICE"

echo "Enabling the service"
knulli-services enable tailscale > /dev/null 2>&1 || die "knulli-services enable failed"

echo "Starting tailscaled"
knulli-services start tailscale > /dev/null 2>&1 || die "knulli-services start failed"

wait_until 30 socket_ready || die "tailscaled did not come up; see $LOG"

# --- log in ----------------------------------------------------------------

# Decide whether 'tailscale up' is needed: a fresh install and a node that lost
# its authorisation need it, an already logged-in node does not.
should_login() {
    local json

    case "$LOGIN_MODE" in
        never) return 1 ;;
        force) return 0 ;;
    esac

    [ -s "$STATE_DIR/tailscaled.state" ] || return 0

    json=$("$TS_DIR/tailscale" status --json 2>/dev/null | tr -d ' \n' || true)
    case "$json" in
        *'"BackendState":"NeedsLogin"'*|*'"BackendState":"NeedsMachineAuth"'*) return 0 ;;
    esac

    echo "Already logged in; skipping 'tailscale up' (use --login to force it)."
    return 1
}

if should_login; then
    UP_ARGS=""
    if [ "$ACCEPT_ROUTES_MODE" = auto ]; then
        UP_ARGS="--accept-routes"
    fi
    echo
    echo "Logging in. Open the URL below in a browser on any device, then this"
    echo "script continues once the node is authorised."
    echo
    # Blocks until the node is authorised (or the operator cancels with Ctrl-C).
    "$TS_DIR/tailscale" up $UP_ARGS || warn "'tailscale up' did not complete; re-run it manually"
    echo
else
    if [ "$ACCEPT_ROUTES_MODE" = never ]; then
        warn "--no-accept-routes only applies to 'tailscale up'; the login step was skipped"
    fi
fi

# --- client-only policy ----------------------------------------------------

# A client node must not advertise a LAN. The installer never advertises one,
# but a device that previously ran as a subnet router keeps routes in its stored
# preferences.
clear_advertised_routes() {
    if ! socket_ready; then
        warn "cannot check subnet route advertisement: tailscaled is not running"
        return 0
    fi

    if "$TS_DIR/tailscale" set --advertise-routes= > /dev/null 2>&1; then
        echo "Subnet route advertisement is off (client-only install)."
    else
        warn "could not turn off subnet route advertisement"
        warn "run 'tailscale set --advertise-routes=' once the node is logged in"
    fi
}

# IP forwarding belongs to a subnet router. This installer never enables it,
# but a previous subnet-router setup may have left it on.
warn_about_forwarding() {
    if grep -qs '^net\.ipv4\.ip_forward[[:space:]]*=[[:space:]]*1' /etc/sysctl.conf; then
        warn "net.ipv4.ip_forward=1 in /etc/sysctl.conf was left by a subnet-router install"
        warn "a client node does not need it; 'sysctl -w net.ipv4.ip_forward=0' reverts this boot"
    fi
}

clear_advertised_routes
warn_about_forwarding

# --- summary ---------------------------------------------------------------

echo "Done."
echo
echo "Next steps:"
echo "  - approve/key-expiry: in the Tailscale admin console, open this device"
echo "    and disable key expiry so it does not drop off the tailnet."
echo "  - check status:      knulli-services status tailscale"
echo "  - its address:       ip -4 addr show tailscale0"
echo "  - change 'up' flags: re-run this installer with --login"
echo "  - reach it from the tailnet with ssh root@<tailscale-ip> (Knulli's SSH"
echo "    service must be enabled in System Settings -> Services)."
echo
echo "Service control: knulli-services {status,start,stop,restart,enable,disable} tailscale"
