# Knulli Tailscale (client-only)

Installs [Tailscale](https://tailscale.com) on a Knulli handheld so it can join an
existing tailnet as a regular node. Written for and tested on the devices in
[Tested on](#tested-on); the same setup should apply to other Knulli devices
with an internet connection.

This is a client install. The device gets a `100.x` tailnet address; other
devices on your tailnet can reach its SSH/SFTP and any service it runs, and it
can reach the rest of the tailnet.

> [!WARNING]
> **Use at your own risk.** This is an unofficial script, not something Anbernic,
> the KNULLI team or Tailscale supports. It runs as `root` on your handheld,
> downloads a third-party binary, replaces the files in `/userdata/tailscale/`,
> and registers a service that starts at boot. It has only been run on the
> devices listed under [Tested on](#tested-on) and comes with no warranty of any
> kind.
>
> Read it before you run it rather than piping it blind, back up your SD card's
> `/userdata` if you care about what is on it, and know your way out beforehand:
> see [Uninstall](#uninstall) and the recovery note at the end of
> [Troubleshooting](#troubleshooting).
>
> If a downloaded `curl | bash` as `root` is not something you are comfortable
> with, use the [copy it over and read it first](#install) route instead. Nothing
> here is urgent enough to skip that.

## Tested on

| Device | Firmware | State |
|---|---|---|
| Anbernic RG35XX H | KNULLI Scarab | Working |

Other Knulli devices that report `aarch64` or `armv7l` and ship
`knulli-services` should behave the same way. If you run it on something else,
a row here is a useful pull request.

## What this does not do

- No `--advertise-routes`: the device is not a subnet router. The installer
  actively clears routes a previous subnet-router setup left behind (see
  [Updating](#updating)).
- No exit node, no SNAT flags.
- No `net.ipv4.ip_forward`, no `/etc/sysctl.conf` writes, no overlay save. The
  root filesystem is left untouched; `/etc/sysctl.conf` is only read, to warn
  about forwarding left by another install.
- No `tailscale up` on every boot. Preferences live in the state directory, so
  the boot service only starts `tailscaled`.

The subnet-router installers circulating for Batocera and Knulli are built
around `--advertise-routes` and rewrite `/etc/sysctl.conf`, which is more than a
client node needs. This script does none of that.

## Requirements

- Knulli Scarab (uses `knulli-services`; other Knulli releases that ship it work too).
- A working internet connection on the device (WiFi).
- SSH access to the device. In Scarab, SSH is a toggle: **System Settings ->
  Services -> SSH**. Default credentials are `root` / `linux`.
- Roughly 150 MB free on the SHARE partition during install (38 MB tarball plus
  ~70 MB extracted; the temp copy is removed when the script exits). The
  installed footprint is ~70 MB. The installer checks this up front and stops
  before downloading if there is not enough room.

## Install

Run it straight from the pipe. The script is self-contained and needs no
arguments; it is read-only on your shell and does not `cd` anywhere you care
about.

```bash
curl -fsSL https://raw.githubusercontent.com/jboguanzon/knulli-tailscale/main/install.sh \
  | bash
```

Options go after `bash -s --`, otherwise your local shell eats them:

```bash
curl -fsSL https://raw.githubusercontent.com/jboguanzon/knulli-tailscale/main/install.sh \
  | bash -s -- --version 1.104.7 --no-login
```

The raw URL only resolves once this branch is pushed to GitHub. Until then use
the `scp` route, or point the URL at wherever the file actually lives.

Or copy it over and run it locally (useful when you want to read it first, or if
the device has no internet yet):

```bash
scp install.sh root@<handheld-ip>:/userdata/
ssh root@<handheld-ip> 'chmod +x /userdata/install.sh && /userdata/install.sh'
```

The script:

1. Detects the architecture (`aarch64` -> `arm64` on H700 devices).
2. Stops any running `tailscaled` and removes the old binaries. The daemon is
   matched by command line and by its pidfile, and the match requires the
   binary path to be followed by a space, so a `tail -f` on `tailscaled.log` or
   a stale pid is not signalled.
3. Downloads `tailscale_<version>_<arch>.tgz` from `pkgs.tailscale.com`, verifies
   the published SHA-256, and installs `tailscale` + `tailscaled` to
   `/userdata/tailscale/`. Existing state (node identity, login) is preserved.
4. Writes `/userdata/system/services/tailscale`, which creates `/dev/net/tun`
   when missing and runs the daemon, and enables it with
   `knulli-services enable tailscale`.
5. Starts the daemon and, if the node is not logged in yet, runs
   `tailscale up --accept-routes`, printing a login URL. That call blocks until
   you authorise the node in a browser.
6. Applies the client-only policy: turns off subnet route advertisement and
   warns about `net.ipv4.ip_forward=1` left in `/etc/sysctl.conf` by an earlier
   subnet-router setup.

Options:

| Flag | Effect |
|---|---|
| `--version X.Y.Z` | Install a specific Tailscale version (default `1.104.7`) |
| `--login` | Force `tailscale up` even when the node is already logged in. This also re-applies the installer's default `--accept-routes` |
| `--no-login` | Skip `tailscale up`; do the login yourself later |
| `--no-accept-routes` | Do not accept routes advertised by other tailnet nodes. Only takes effect when the login step runs, so add `--login` to apply it to an existing login |
| `-h`, `--help` | Usage |

The same version can be set with the `TS_VERSION` environment variable:
`TS_VERSION=1.105.0 ./install.sh`.

After the node is authorised, open the Tailscale admin console, select the
device and **disable key expiry**. Handhelds sit powered off for weeks and will
otherwise drop off the tailnet.

## Verify

```bash
/userdata/tailscale/tailscale status
ip -4 addr show tailscale0      # should show a 100.x.y.z address
/userdata/tailscale/tailscale ping <another-node>
```

From another machine on the tailnet:

```bash
ssh root@<tailscale-ip>          # needs Knulli's SSH service enabled
sftp root@<tailscale-ip>         # /userdata/roms, /userdata/saves, ...
```

## Service control

The boot service is a normal Knulli user service:

```bash
knulli-services status tailscale   # pid + 'tailscale status' output, or 'not running'
knulli-services start tailscale
knulli-services stop tailscale
knulli-services restart tailscale
knulli-services disable tailscale   # keep installed, do not start at boot
knulli-services enable tailscale
```

`tailscaled` logs to `/userdata/tailscale/tailscaled.log`.

## Changing preferences later

Anything that is a `tailscale up` flag can be re-applied at any time; the
daemon does not need restarting:

```bash
TS=/userdata/tailscale/tailscale
$TS up --accept-routes                       # default from the installer
$TS up --accept-routes --exit-node=<name>    # route this device's traffic via an exit node
$TS set --exit-node=                        # stop using the exit node
$TS up --accept-routes --accept-dns=false    # see DNS note below
```

If a command needs tags or re-authentication, add `--auth-key=...` or just run
`$TS up` and follow the printed URL.

Advertised subnet routes are the one exception: the installer clears them on
every run. If you want this device to advertise a LAN, set it here and skip the
installer until the next version bump, then set it again afterwards.

```bash
$TS up --advertise-routes=192.168.1.0/24
$TS set --advertise-routes=                # what a rerun of install.sh does
```

### Optional: Tailscale SSH

`$TS up --ssh` lets tailnet members log in over the tailnet identity instead of
Knulli's password. Turn Knulli's SSH service off first, otherwise both try to
listen on port 22.

## Updating

Re-run the same command with `--version X.Y.Z` (or no flag, which reinstalls the
pinned default). Tarball installs have no `tailscale update` path, so this is
how you upgrade.

Rerunning is safe:

- The daemon is stopped before the binaries are replaced, then started again
  from the service, so the new `tailscaled` is in use immediately. Expect a
  couple of seconds of downtime.
- `/userdata/tailscale/state/` is kept, so the node stays logged in and keeps
  its `100.x` address. `tailscaled.state` in there holds the node identity; the
  tailnet sees an upgrade, not a new machine.
- `tailscale up` is skipped when that state file exists, so an upgrade does not
  re-run it and the preferences you set by hand (exit node, `--accept-dns=false`,
  ...) survive. Flags that only feed `up` (such as `--no-accept-routes`) are not
  applied in that case and the script says so; pass `--login` when you want them
  applied to an existing login. Note that `--login` re-applies the default
  `--accept-routes` as well.
- Every run clears advertised subnet routes with
  `tailscale set --advertise-routes=`. That is the only preference the
  installer writes on its own, and it applies to reruns, not just to migrations
  from the upstream scripts: if you set a route by hand, rerunning the installer
  removes it. Re-add it afterwards, or stay on the installed version. On a plain
  client node the step prints `Subnet route advertisement is off` every run; if
  the daemon is not running or the node is not authorised it warns instead, with
  the command to run once you are logged in.
- A single-file state at `/userdata/tailscale/state` (from the old
  `-state <file>` layout) is migrated into `state/` automatically, so you are not
  logged out.
- If `/etc/sysctl.conf` still contains `net.ipv4.ip_forward=1`, that came from a
  subnet-router setup and the script warns about it. It does not edit the file.

Downgrading works the same way, but the older `tailscaled` may refuse a state
file written by a newer version. If that happens, remove
`/userdata/tailscale/state/tailscaled.state` and log in again.

## Uninstall

```bash
knulli-services disable tailscale
knulli-services stop tailscale
rm -f /userdata/system/services/tailscale
rm -rf /userdata/tailscale
```

Then remove the device from the admin console. No system files or overlay
changes need reverting.

## Troubleshooting

**No `tailscale0` interface / `tailscale status` says stopped**
Start with `knulli-services status tailscale`. If the daemon is not running,
check `/userdata/tailscale/tailscaled.log`. The usual causes are a stale
pidfile (the service drops it and refuses to signal a recycled PID), a missing
`/dev/net/tun` (recreated on start), or the daemon being killed before WiFi came
up. `knulli-services restart tailscale` after connecting.

**`tailscale status` says "Logged out" / the node never comes online**
The node was removed from the tailnet, or the key expired. Re-running the
installer detects this and runs `tailscale up` again; you can also just run
`/userdata/tailscale/tailscale up --accept-routes` directly.

**Download fails**
Knulli handhelds have no RTC, so a cold boot may start with a 1970 clock until
NTP syncs; HTTPS certificate validation then fails. Connect WiFi, check `date`,
re-run.

**DNS breaks on the device**
Tailscale's MagicDNS rewrites `/etc/resolv.conf`, which can conflict with
ConnMan. Re-apply with `--accept-dns=false` and use `100.x` addresses for
tailnet hosts.

**Throughput is modest**
The H700 runs kernel 4.9, which has no in-kernel WireGuard, so tailscaled uses
the userspace implementation on a 4x Cortex-A53 with 1 GB RAM. Fine for SSH,
SFTP and small transfers; not fast enough to be a good exit node.

**`tailscale up` hangs after printing a URL**
It is waiting for you to authorise the node. Open the URL, log in, approve, then
the command returns. Use `--no-login` next time if you prefer to do it manually.

**Getting back out if something goes wrong**
Nothing this script writes lives outside `/userdata`, so a bad install can always
be undone without reflashing. If SSH still works:

```bash
knulli-services disable tailscale
knulli-services stop tailscale
rm -f /userdata/system/services/tailscale
```

If SSH does not come back, power the device off, put the SD card in a computer
and delete `system/services/tailscale` from the `SHARE` partition (`/userdata`).
The device boots without it. Delete `/userdata/tailscale` too if you want the
binaries gone.

## Files

| Path | Purpose |
|---|---|
| `/userdata/tailscale/tailscale`, `tailscaled` | Static binaries |
| `/userdata/tailscale/state/` | Node identity and preferences (keep this) |
| `/userdata/tailscale/tailscaled.log` | Daemon log |
| `/userdata/system/services/tailscale` | Boot service |
| `/var/run/tailscaled.pid` | Runtime pidfile |
