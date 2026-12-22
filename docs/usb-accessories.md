---
layout: default
title: USB Accessories
---

<div class="doc-page" markdown="1">

<div class="doc-nav">
  <a href="{{ site.baseurl }}/">← Home</a>
  <a href="getting-started.html">Getting Started</a>
  <a href="commands.html">Commands</a>
  <a href="configuration.html">Configuration</a>
  <a href="ssh-shutdown.html">SSH & Shutdown</a>
  <a href="metrics.html">Metrics</a>
  <a href="building.html">Building</a>
</div>

# USB Accessories

USB accessory passthrough lets you attach physical devices — Zigbee
coordinators, Z-Wave sticks, Bluetooth dongles — directly to the
Home Assistant VM.

> [!NOTE]
> Requires macOS 27 (Golden Gate) or later. On macOS 15–26, `havm run`
> logs a message and continues without USB accessory passthrough.

## Enabling

USB accessories are enabled by default. You can explicitly toggle it:

```yaml
usb:
  enabled: true
```

## Usage

When `havm run` starts, macOS shows a menu bar item. Click it and select
the device you want to attach — it's hot-plugged to the running VM
immediately. No restart needed.

Devices are remembered and re-attached automatically shortly after boot
on the next run.

### App name in the menu bar

The menu bar lists each passed-through accessory together with the name of
the app that macOS attributes it to. That name follows the launching app
rather than havm:

| How havm runs | Name shown next to a passed-through accessory |
|---|---|
| Opened from Finder | "Havm" |
| As a launchd / Homebrew service | "Havm" |
| From a terminal | The terminal app (e.g. "Terminal", "Ghostty") |
| Accessory connected to the host (not passed through) | "This Mac" |

The name follows the app macOS holds responsible, which for a service is the
process's own bundle. A process started through a path outside its bundle — the
`bin/havm` symlink earlier formula versions used — has no bundle identity and
shows as "unknown app".

This label is decided by macOS — the AccessoryAccess framework offers no
way for an app to set it — so havm can't influence which name is shown.

### Fast User Switching and console sessions

Apple's AccessoryAccess framework ties USB accessory access to the active
graphical console user. When you switch to another macOS account with Fast
User Switching — or log out of the console session, even if remote sessions
remain open — macOS automatically disconnects all passed-through USB
accessories and reconnects them only when the owning account regains the
console.

On a multiuser Mac running Home Assistant continuously with USB dongles:

- Keep the account running `havm` as the active console session (it can stay
  at the lock screen) and perform administrative work over SSH rather than
  Fast User Switching — SSH logins do not change the console user.
- Alternatively, use network-attached (Ethernet/PoE) Zigbee or Thread
  coordinators, which do not depend on USB passthrough or console sessions.

## Troubleshooting

**Menu bar item doesn't appear:**
- Make sure `usb.enabled` is `true` (it is by default)

**Device doesn't show in the list:**
- The device must be connected before you open the menu
- Some devices may need to be unplugged and re-plugged to be discovered

</div>
