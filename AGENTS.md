# AGENTS.md

## Project

`havm` — Zero-config CLI for running Home Assistant OS on Apple Silicon using the native Virtualization framework. macOS 15 minimum (USB accessory passthrough requires macOS 27). Swift 6.4, built with Xcode 27+ — see Build & Test.

## Build & Test

```bash
./scripts/build.sh release                  # Release build: -O + strip → ~2.1 MB binary
swift test                                  # Unit tests (HavmCoreTests)
./.build/Havm.app/Contents/MacOS/havm run   # Run the VM (blocks; Ctrl+C to stop)
./.build/release/havm run --console         # Interactive serial console (hvc0)
```

- Binary size is reduced via `strip` (removes ~2.4 MB of symbol tables from LINKEDIT) before codesigning. Default `-O` is kept (`-Osize` only saves ~300 KB more).
- Building needs Xcode 27+ for Swift 6.4 and the macOS 27 SDK. The deployment target is macOS 15 and macOS 27 APIs are weakly linked, so the binary still runs on macOS 15.
- `scripts/select-xcode.sh` picks the toolchain by bundle version (`$DEVELOPER_DIR` if it qualifies, else newest stable, else newest beta); both CI workflows and `publish.sh` use it. Both workflows pin Xcode 27.3 via `DEVELOPER_DIR=/Applications/Xcode_27.3.app/Contents/Developer`, with fallback if the image drops that path.

## Architecture

```
Havm (CLI, synchronous @main)
├── RunCommand       → NSApplication loop → HAOSSetup → VMController → ServiceRuntime
├── CleanupCommand   → FileManager
├── ImportUTMCommand → UTMImport
└── VersionCommand

HavmCore
├── Config           YAML config, paths, parsing (Yams), MemorySize
├── HAOSSetup        GitHub release fetch, download .img.xz, xz decompress (CXZ/liblzma),
│                    copy+resize disk, SSH CONFIG disk
├── VMController     VZEFIBootLoader + VZEFIVariableStore, storage, network, USB,
│                    machine identifier persistence, console mode, @MainActor on start()
├── ServiceRuntime   Signals & quit requests → shutdown chain → force-stop fallback,
│                    boot poll, HA readiness, config hot-reload, metrics rebinding,
│                    in-process SIGHUP restart, USB discovery
├── HAClient         Home Assistant HTTP(S) client: observer ping, manifest probe,
│                    REST shutdown/restart, custom CA / TLS delegate, redirect guard
├── GuestAgent       QEMU Guest Agent JSON-RPC client over org.qemu.guest_agent.0
│                    virtio-serial port (zero-config graceful shutdown on HA OS with PR #5196)
├── ShutdownChain    ShutdownPolicy (method order, shared deadline, per-attempt caps)
├── InstanceLock     Exclusive flock(2) on <data dir>/vm/.lock (never unlinked)
├── DHCPLeases       NAT-mode guest IP: parse /var/db/dhcpd_leases by MAC
├── NetworkInterfaceCapabilities  SIOCGIFCAP query and bridge TSO4/TSO6 startup warning
├── ConfigWatcher    Directory + file dispatch sources, re-armed after a rename
├── TerminalMode     Raw terminal for --console, restored on every exit path
├── PIDFile          PID record external tooling reads (not a lock)
├── ConfigDiskBuilder MBR + FAT16 with VFAT LFN, volume label "CONFIG", authorized_keys
├── DiskImageSupport ASIF format detection, virtual size, resize, block attach
├── LayeredDisk      UTM snapshot layers: chain by UUID, stack attachment (macOS 27+)
├── USBAccessorySupport AAUSBAccessoryListener + VZUSBPassthroughDevice (macOS 27+)
├── Metrics          MetricsServer (NWListener HTTP over TCP and/or Unix socket)
└── GuestStatusMetrics havm_guest_ready and havm_guest_info{url}

CXZ (C target)
└── xz_decompress    Statically links liblzma (-llzma) for XZ decompression
```

## Data Layout

```
~/Library/Caches/havm/           Cached downloads (can be deleted)
~/Library/Application Support/havm/vm/
  haos.img                       32 GiB raw GPT disk (APFS sparse)
  config.img                     2 MB FAT16 SSH key import disk (optional)
  .lock                          Instance lock (flock; never removed)
  NVRAM                          EFI variable store
  MachineIdentifier              Stable machine ID
~/.config/havm/config.yml        Optional overrides
```

## Core Invariants

- **`VZEFIBootLoader`** — boots directly from the GPT disk via UEFI (no kernel extraction, cmdline, or initrd).
- **`@MainActor` on VM start** — `VZVirtualMachine.start()` has `dispatch_assert_queue` requiring the main queue.
- **Synchronous `@main` + `.regular` AppKit loop** — `havm run` enters `NSApplication.run()` before anything suspends and calls `disableSuddenTermination()` so loginwindow waits for a clean halt on logout/restart instead of sweeping it.
- **Bridge networking by default** — falls back to NAT at runtime if `com.apple.vm.networking` is missing; `network.type: nat` overrides manually.
- **Persistent VM identity** — `VZGenericMachineIdentifier` (`MachineIdentifier`) keeps MAC addresses stable; `VZEFIVariableStore` (`NVRAM`) preserves GRUB state across reboots.
- **Raw disks stay raw, ASIF tolerated, foreign containers refused** — never `ftruncate` an ASIF, qcow2, or VMDK file; never degrade a layered ASIF stack to a plain URL attachment.
- **No ACPI shutdown** — HA OS `generic-aarch64` sets `HandlePowerKey=ignore` in `logind.conf` (requiring a long press), so it silently ignores the short `PNP0C0C` power-button pulse from `VZVirtualMachine.requestStop()`. Shutdown uses REST API → QEMU guest agent (`org.qemu.guest_agent.0`) → debug SSH (22222) → SSH add-on (22) → `vm.stop()` under a single shared deadline.
- **2 MB CONFIG disk** — `Data(count: 67108864)` crashes on macOS 27; VFAT LFN `0x40` must be on the highest sequence number.
- **No Secure Boot** — HA OS ships an unsigned GRUB2; revisit only if HA OS ships a Microsoft-signed boot chain.

## Detailed Guides (Read on Demand)

Read the relevant guide before modifying a subsystem — these hold the non-obvious framework quirks, measured behaviors, and design rationale:

| Topic | Read when working on… | Guide |
|---|---|---|
| **Runtime, AppKit Loop & Shutdown** | `ApplicationLoop`, `ServiceRuntime`, `ShutdownChain`, `InstanceLock`, `--console`, Dock icon/menu, launchd/logout behavior | [.agents/docs/runtime-and-shutdown.md](.agents/docs/runtime-and-shutdown.md) |
| **Disk Images & UTM Import** | `DiskImageSupport`, `LayeredDisk`, `UTMImport`, `VMController` storage, APFS sparse, ASIF, qcow2/VMDK refusal, snapshot stacks | [.agents/docs/disk-images.md](.agents/docs/disk-images.md) |
| **HAOS Setup, Guest Addressing & CONFIG Disk** | `HAOSSetup`, `HAClient`, `DHCPLeases`, `ConfigDiskBuilder`, release selection, SHA256 digest verification, mDNS hostname, port 80/8123 probing | [.agents/docs/haos-setup-and-guest.md](.agents/docs/haos-setup-and-guest.md) |
| **Metrics & Readiness** | `Metrics`, `GuestStatusMetrics`, `/health`, `/metrics`, Unix sockets, `NWListener` quirks | [.agents/docs/metrics.md](.agents/docs/metrics.md) |
| **USB Accessories & Entitlements** | `USBAccessorySupport`, `entitlements*.plist`, `havm.xcodeproj`, `AAUSBAccessoryManager`, bundle identity, descriptor diagnostics | [.agents/docs/usb-and-entitlements.md](.agents/docs/usb-and-entitlements.md) |
| **Release Process & CI Signing** | `release.yml`, `publish.sh`, tagging, notarization, provisioning profiles, CI secrets | [.agents/docs/release-process.md](.agents/docs/release-process.md) |
| **Secure Boot** | UEFI Secure Boot, `VZEFIVariableStore` signatures, why havm does not offer it | [.agents/docs/secure-boot.md](.agents/docs/secure-boot.md) |
