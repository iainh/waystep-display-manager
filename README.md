# waystep-dm

`waystep-dm` is WayStep's display manager: a login screen for Wayland
sessions, drawn with WayStep's toolkit in the same look as its panels,
and a small root daemon that starts the session you log in to.

The login screen lists the users with their pictures in WayStep's icon
tiles, asks for whatever PAM asks for (a password, a new password, a
second factor), and offers the installed Wayland sessions and Sleep,
Restart and Shut Down. Choose "Other…" to type a name instead. The
panel wears a title bar naming the computer, in the window theme of the
login screen's WayStep, and stays centred on each screen: it cannot be
moved.

## From login to desktop

The login screen fades in from black. When the password is right, the
daemon draws your own desktop background, as you, exactly as WayStep
draws it; the login panel fades out and your background fades in over
every screen. The daemon then stops the login screen's compositor, which
leaves that last frame on the screen, and starts your session on the same
virtual terminal. WayStep starts on the same background and fades your
windows in, so the login screen turns into your desktop.

A wrong password shakes the panel. When a session ends the login screen
comes back; when one fails to start, it comes back and says so.

At boot the boot splash stays on screen until the login screen or your
desktop draws over it: waystep-dm tells Plymouth to let go of the
display and keep its last frame, and to quit once something else is on
screen, so the console never shows between them.

## How it is built

| Program | Runs as | What it does |
| --- | --- | --- |
| `waystep-dm` | root | Starts the login screen, passes messages between it and the login workers, and owns the switch to a session |
| login worker | root, forked per login | Holds one PAM handle: authenticates, then opens the session and runs it through your login shell |
| preview child | you | Draws your desktop background from your WayStep settings |
| `waystep-greeter` | `waystep-greeter` | The login screen: a session-lock client in `waystep --locked` |

It needs WayStep with `--locked` (start locked, black until a lock
client draws) and the alpha-modifier protocol, both in WayStep's tree
beside this one. Without alpha-modifier the screens change without
fading.

## How it stays secure

- The login screen runs as its own unprivileged user. It only reaches the
  daemon through `/run/waystep-dm/greeter.sock`, which only that user may
  open, and the daemon checks the connecting user and refuses everything
  once a session is starting or running.
- The compositor starts locked, so nothing but the login screen shows or
  takes input, also if the login screen crashes.
- The daemon never runs PAM. Each login has its own worker process,
  which keeps every descriptor of the daemon's closed.
- The command a session runs comes from the session file the daemon
  looks up itself; the login screen only names the session. Session
  names that could leave the sessions directories are refused.
- Your files and pictures are read only with your rights: the background
  is drawn in a child that has become you, and the login screen reads
  pictures with its own rights only.
- The password is kept in locked memory, left out of core dumps, edited
  in place and wiped after each try, after 30 seconds without typing,
  and on exit, as in waystep-lock. The daemon and the worker wipe their
  copies too.

## Building

It builds against [wstk](https://github.com/iainh/wstk), the WayStep Toolkit, which `zig build`
fetches at the version `build.zig.zon` pins (`zig build --fork=../wstk`
uses a checkout instead). Beyond wstk's requirements it
needs
`wayland-client`, `wayland-protocols` and Linux-PAM, and at run time
systemd-logind.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

`zig build install` puts these under the prefix:

| Path | What |
| --- | --- |
| `bin/waystep-dm`, `bin/waystep-greeter` | The daemon and the login screen |
| `etc/waystep-dm.conf` | The settings, all commented out at their defaults |
| `etc/pam.d/waystep-dm`, `etc/pam.d/waystep-greeter` | The PAM services for logins and for the login screen |
| `lib/systemd/system/waystep-dm.service` | The service, an alias of `display-manager.service` |
| `lib/sysusers.d/waystep-dm.conf`, `lib/tmpfiles.d/waystep-dm.conf` | The `waystep-greeter` user and its home, `/var/lib/waystep-dm` |

## Installing

PAM, systemd and `sysusers` read only their own directories, so with a
prefix other than `/usr`, copy the files there:

```sh
install -m 644 data/pam/waystep-dm data/pam/waystep-greeter /etc/pam.d/
install -m 644 zig-out/lib/systemd/system/waystep-dm.service /etc/systemd/system/
install -m 644 data/systemd/waystep-dm.sysusers /etc/sysusers.d/waystep-dm.conf
install -m 644 data/systemd/waystep-dm.tmpfiles /etc/tmpfiles.d/waystep-dm.conf
systemd-sysusers && systemd-tmpfiles --create
```

Then replace your current display manager, such as SDDM:

```sh
systemctl disable sddm
systemctl enable waystep-dm
```

and reboot, or `systemctl stop sddm && systemctl start waystep-dm` from
a console. If it does not come up, `journalctl -u waystep-dm` says why;
switch to another console with Ctrl+Alt+F2 to log in there.

## Settings

`waystep-dm.conf` takes `key = value` lines:

| Key | Default | What it sets |
| --- | --- | --- |
| `vt` | `1` | The virtual terminal the login screen and sessions use |
| `greeter_user` | `waystep-greeter` | Who the login screen runs as |
| `compositor` | `waystep --locked --no-xwayland` | The login screen's compositor; it must start locked |
| `default_session` | `waystep` | The session chosen until you pick another (a `wayland-sessions` file's name) |
| `show_users` | `yes` | List users with pictures; with `no`, only ask for a name |
| `min_uid`, `max_uid` | `1000`, `59999` | Which accounts with a login shell are listed |
| `path` | `/usr/local/sbin:…:/sbin` | PATH for sessions before your login shell sets its own |

Sessions are the desktop entries in `PREFIX/share/wayland-sessions`,
`/usr/local/share/wayland-sessions` and `/usr/share/wayland-sessions`.
A user's picture is `/var/lib/AccountsService/icons/NAME`, which GNOME
and KDE set, else a `~/.face` the login screen may read. The login
screen remembers the last user and session in `/var/lib/waystep-dm`, and
takes its look (fonts, icon tile, background) from WayStep's settings in
that home, which are the installed defaults until you change them with
WayStep's tools as that user.

## Testing

`zig build test` runs the unit tests. `scripts/greeter-test.sh` runs the
login screen in a headless `waystep --locked` with two screens, one at
scale 2, against `scripts/fake-daemon.py`: it types a wrong password and
the right one, chooses "Other…" and types a name, and checks that the
screen fades to the preview the daemon sends, cropped to each screen. It
needs WayStep built in `../waystep/zig-out` and Python 3.

The daemon itself needs root, logind and a real console, so it can only
be tried on a machine where it is installed.

## Known limits

- The handover keeps the last frame on screen with the kernel's
  `DRM_IOCTL_MODE_CLOSEFB` (Linux 6.8 and later), which wlroots uses when
  the compositor exits. The daemon holds the display devices open from
  then until the session ends, so the kernel does not put its console
  back on screen in between. On older kernels, or when the session sets
  a different mode, the screen goes black for a moment before the
  desktop appears.
- Only Wayland sessions are offered.
- If the daemon itself crashes during a session, systemd starts it
  again and the login screen takes the virtual terminal from the session.

Licence: GPL-2.0-or-later, like WayStep. See `COPYING`.
