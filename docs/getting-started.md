---
layout: default
title: Getting Started
---

<div class="doc-page" markdown="1">

<div class="doc-nav">
  <a href="{{ site.baseurl }}/">← Home</a>
  <a href="commands.html">Commands</a>
  <a href="configuration.html">Configuration</a>
  <a href="ssh-shutdown.html">SSH & Shutdown</a>
  <a href="usb-accessories.html">USB Accessories</a>
  <a href="metrics.html">Metrics</a>
  <a href="building.html">Building</a>
</div>

# Getting Started

## Prerequisites

- macOS 15 or later (USB accessory passthrough requires macOS 27)
- Apple Silicon Mac

## Installation

### Homebrew (recommended)

```bash
brew install ingmarstein/havm/havm
```

Verify the installation:

```bash
havm version
```

### Run in the foreground

```bash
havm run
```

The VM boots and stays attached to your terminal. Press Ctrl+C to stop.

While it runs, havm is a regular macOS application and shows a Dock icon. That
is what lets the Mac wait for it during a logout or restart instead of killing
the guest mid-shutdown. Right-click the icon for the guest's address, the web
UI, and the SSH command.

### Run as a background service

```bash
brew services start havm
```

The VM starts at login and restarts automatically if it exits. View logs with:

```bash
brew services info havm
```

### Without Homebrew

If you installed `Havm.app` from the releases page instead, add it under
**System Settings → General → Login Items → Open at Login**. A login launch
carries no arguments, and havm reads that as `run`.

This is not the same as `brew services` in two ways worth knowing: the app is
not supervised, so it stays down if it exits (a `poweroff` inside the guest, a
crash) until the next login; and a login launch has no terminal, so havm's log
lines are discarded unless you set `logging.file` in `config.yml`. The Dock menu
shows the guest's address once Home Assistant answers.

When running as a service, havm uses separate paths to avoid conflicts
with foreground runs:

| Purpose | Path |
|---------|------|
| VM data | `/opt/homebrew/var/lib/havm/` |
| Config (optional) | `/opt/homebrew/etc/havm/config.yml` |

Only one `havm` can use a data directory at a time: the disk and the EFI
variable store are opened for writing, and two processes on them would corrupt
the guest. A second instance exits with "Another havm is using this data
directory" and the pid of the one that holds it. The lock is held by the
running process, so nothing is left behind to clean up after a crash — the
next start simply takes it.

## First Run

On first run, `havm` handles everything automatically:

1. **Download** — finds the latest stable [Home Assistant OS][haos] release
   that ships a generic aarch64 image (`.img.xz`). A release published for other
   boards only — as 18.5 was, for Raspberry Pi and Yellow — is passed over. On
   the `stable` channel, `havm` prefers the matching
   [preloaded full image][full-images] (with Home Assistant already on disk so
   first boot skips pulling containers) and falls back to the standard image if
   none matches yet
2. **Decompress** — decompresses the XZ archive using the built-in liblzma
   wrapper and removes the compressed `.img.xz` once decompressed
3. **Copy & resize** — copies the raw disk image to `~/Library/Application
   Support/havm/vm/haos.img` and resizes it (default 32 GiB, configurable)
4. **Boot** — boots via UEFI from the GPT disk image

The decompressed image is cached in `~/Library/Caches/havm/`, so subsequent
installs or re-runs skip the fetch.

[haos]: https://github.com/home-assistant/operating-system
[full-images]: https://github.com/home-assistant/operating-system-full-images

## Next Steps

- [Configure](configuration.html) CPU, memory, disk, and network settings
- [Set up SSH access](ssh-shutdown.html) for debug shell and graceful shutdown
- [Enable Prometheus metrics](metrics.html) for monitoring
- [Attach USB accessories](usb-accessories.html) like Zigbee coordinators

## Updating HA OS

HA OS updates are handled from within Home Assistant itself (Settings →
System → Updates). `havm` only manages the VM; it doesn't re-download HA OS
after the initial setup unless you run `havm cleanup` first to clear the cache.

</div>
