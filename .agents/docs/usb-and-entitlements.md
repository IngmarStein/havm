# USB Accessories and Entitlements

## Entitlements

Three tiers map to account types. Select via `ENTITLEMENTS_TIER` in `build.xcconfig`.

| Tier | File | Account | USB | Bridge |
|------|------|---------|-----|--------|
| 1 | `entitlements-tier1.plist` | Free | No | No |
| 2 | `entitlements-tier2.plist` | Paid | Yes | No |
| 3 | `entitlements.plist` | Paid + Apple approval | Yes | Yes |

All tiers include `com.apple.security.network.server` for metrics HTTP serving.

| Entitlement | Restriction |
|---|---|
| `com.apple.security.virtualization` | Unrestricted |
| `com.apple.security.hypervisor` | Unrestricted |
| `com.apple.security.network.server` | Unrestricted — present in all tiers for metrics HTTP serving |
| `com.apple.security.device.usb` | Unrestricted (Hardened Runtime) |
| `com.apple.developer.accessory-access.usb` | Restricted — provisioning profile required. Works with Personal Team. |
| `com.apple.vm.networking` | Restricted — requires Apple approval. Tier 3 only. |

`havm-profile/entitlements-helper.plist` has `device.usb` + `accessory-access.usb`. `havm.xcodeproj` is a minimal command-line tool target whose sole purpose is to generate a provisioning profile for `ch.ingmar.havm`. Open `havm.xcodeproj` and build once (⌘B), then `scripts/build.sh` picks up the profile automatically.

## USB Accessories

USB accessory passthrough uses `AAUSBAccessoryManager` (macOS 27 only). It is on by default: `Config.effectiveUSBEnabled` reads `usb.enabled` from `config.yml` and defaults to true when the key is absent, so on macOS 27+ `havm run` registers a listener and macOS shows a menu bar item with no flag or environment variable to set. On macOS 15–26, USB discovery is skipped with a log message. The user selects which devices to attach — they are hot-attached to the running VM via `VZUSBPassthroughDevice`.

### Architecture

- **Weak linking**: all AccessoryAccess/`VZUSBPassthroughDevice` code lives in `USBAccessorySupport.swift` (`USBAccessoryCoordinator`, `USBAccessoryDescriptor`), annotated `@available(macOS 27.0, *)`; `AccessoryAccess` is imported `@_weakLinked` so the binary runs on macOS 15+.
- **Bundle identity & attribution**: `AAUSBAccessoryManager` names the app macOS holds responsible for a passed-through accessory: the terminal for a shell run, and "Havm" when the bundle was opened from Finder or started by launchd from a path inside it. The identity comes from the executable path, so a job started through a symlink has none: `brew services` ran `bin/havm`, so LaunchServices listed the process as "havm" with no bundle ID and every accessory was attributed to "unknown app". The Dock tile still resolved its icon from the bundle path, so that part looked normal — the identity matters for naming, not for the icon. Fixed by running `libexec/Havm.app/Contents/MacOS/havm` (`homebrew-havm@0214000`); `bin/havm` stays for the CLI. Becoming a regular application did not change the rule, only which app is named.
- **Discovery & event loop**: `ServiceRuntime.setupUSBDiscovery()` gates on `#available(macOS 27.0, *)`, then `USBAccessoryCoordinator.start()` registers `AAUSBAccessoryListener`; the framework's menu bar item is the user's selection UI. It needs a running `NSApplication`, which the app loop provides — it no longer needs, and must not ask for, a UI-element activation policy (see [runtime-and-shutdown.md](runtime-and-shutdown.md)).
- **Attach flow**: on connect, the listener hot-attaches via `VZUSBPassthroughDevice` + `usbControllers.first?.attach(device:)` with fresh registryIDs. On boot, the listener registers after VM start and hot-attaches discovery results.
- **VM label vs. accessory prompt**: `VMController.createConfiguration` sets `VZVirtualMachineConfiguration.label` (macOS 27, hence the `#available`) to `havm` — the framework's documented hook for naming a VM in system services. It is **not** what the accessory prompt credits: that follows the executable's identity (the terminal for a shell run, "Havm" from inside the bundle, per above), which is decided by how havm is launched. Don't advertise the label as a fix for the prompt.
- **Read-only attach diagnostics**: a failed attach is diagnosed by **reading, never writing**. On the `VZUSBPassthroughDevice` error path `VMController` logs the framework's error and a census of `accessory.configurationDescriptorData`; when that is empty — an accessory macOS never sent `SET_CONFIGURATION` to, which is what `VZErrorDomain -6` reports without saying — `USBAccessoryDescriptor.read` opens the accessory and reads the descriptor straight from the device, so the census still gets taken. Nothing in havm writes host USB state: the configuration request is one the stack has already lost (issue #13's device answers the retry with `IOUSBHostErrorDomain -536870184`, `kIOReturnNotReady`), it would be havm's only write to a device macOS owns, and it cannot help the devices that need explaining anyway — the framework refuses isochronous endpoints by design ("A USB passthrough device with isochronous endpoints is not supported." is its own message). `Census.isochronousNote` says so for the devices the framework never inspected, and stays silent for devices with no isochronous endpoints. Every device seen to attach — mass storage, Z-Wave, ZigBee — did so without it, on a build predating it.
- **Console session ownership (Fast User Switching)**: `AAUSBAccessoryListener.h` documents that on a Fast User Switch or console logout (even with active remote sessions), `accessoryaccessd` automatically disconnects all connected USB accessories (delivering `usbAccessoryDidDisconnect:` and terminating the host IOService) and restores them via `usbAccessoryDidConnect:` only when the user regains the console. `AAUSBAccessoryManager` requires an ordinary Aqua GUI app (`com.apple.accessoryaccess.uiagent` has `LimitLoadToSessionType: [Aqua]`), so there is no way to retain USB passthrough across Fast User Switching or from a session-independent daemon (issue #44).
- **Minimal app bundle**: the CLI builds as a minimal `Havm.app` bundle so Xcode's provisioning profile covers the restricted `accessory-access.usb` entitlement.
