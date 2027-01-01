# Runtime, AppKit Event Loop, and Shutdown

## AppKit Event Loop for `run`

`havm run` enters `NSApplication.run()` as a `.regular` application before anything suspends. The loop is not for UI: loginwindow classifies a process by its activation policy and sweeps every UIElement app about 0.2 s after a logout or restart begins, killing the guest mid-halt without ever asking it to quit. A regular app is waited for, and `applicationShouldTerminate` returns `.terminateLater`, holding the quit until `ServiceRuntime` reports the guest stopped; `cleanupAndExit` then answers the pending quit instead of calling `exit()`.

### Dock Icon and Menu

The Dock icon is the unavoidable cost — no public API hides one while keeping the app regular, and `.accessory`, `.prohibited` and `LSBackgroundOnly` are exactly the kinds that get swept. It is drawn by `scripts/make-app-icon.swift` into `assets/AppIcon.icon` — an Icon Composer document, not a legacy `.icns`: a cyan house (Home Assistant's silhouette and colour family, not its logo) holding a white isometric box, the machine it runs, with a near-white light fill and a `system-dark` dark fill via `fill-specializations`. `scripts/build.sh` compiles it with `actool` into `Assets.car` (used via `CFBundleIconName` on macOS 26+ for light, dark, and tinted appearances) alongside `AppIcon.icns` (`CFBundleIconFile` fallback for macOS 15).

The Icon Composer document format is undocumented in two ways that matter:
- Layer images live in `Assets/` with `image-name` carrying the extension.
- Groups and layers are listed **front to back** — a layer listed after another is behind it, so the box must come first or the opaque house hides it.

The tile is also the only UI havm has, so it carries the only status: a `•` badge while `GuestStatus` is `.booting`, cleared when Home Assistant answers (or when the five-minute wait is given up on, which is a different failure and must not leave a badge claiming the guest is still booting). The Dock menu leads with that same status, then offers "Open Home Assistant" and "Copy SSH Command" — both enabled only once the guest has answered — and "Restart Home Assistant", which is left out entirely when no `ha.api_token` is configured rather than sitting there permanently greyed. The restart goes through the same REST client as the shutdown chain but is not part of it: Home Assistant Core restarts and the guest keeps running.

### Load-Bearing Details

1. **The entry point (`HavmEntry`) is synchronous.** ArgumentParser's async main parks the main thread in `dispatchMain()` once the command suspends, and a run loop entered from inside a main-queue drain never services the main queue again — the signal sources, the boot poll timer and the VM state callbacks all stop firing. Entering the loop from top-level code, before anything suspends, avoids it.
2. **`disableSuddenTermination()`** — sudden termination lets the system kill the process without asking, which is the one case the loop exists to handle.

`USBAccessoryCoordinator` used to call `setActivationPolicy(.accessory)` to satisfy `AAUSBAccessoryManager`; that demotion is what made havm killable on logout, so the policy belongs to the application layer now and the coordinator only registers its listener. The same loop runs in `--console` mode: a debugging session's guest deserves a clean halt too, and one loop means one shutdown path. The app has no menu bar: the only item worth having is Quit, and with the formula's `keep_alive true` quitting just has launchd start havm again.

## Instance Lock

`run`, `import-utm` and `cleanup --all` take an exclusive `flock(2)` on `<data dir>/vm/.lock` before touching the disk, so a second instance fails with "another havm is using … (pid N)" instead of opening the same `haos.img` and EFI store read-write.

- The lock is the *descriptor*, not the file: the kernel releases it however the process ends, so a crash or `SIGKILL` leaves nothing to clean up and no "remove the stale lock" step to document — verified by SIGKILLing a holder and acquiring again with no cleanup.
- The file is never unlinked, because unlinking it while a holder lives lets a third process lock a fresh inode and two processes each believe they hold it; a zero-byte `.lock` costs nothing.
- The pid is written for the error message only.
- A file system that cannot lock (a network volume) logs and continues — this guards against an accident, and refusing to start over a filesystem quirk would be worse than the risk it removes.

## Graceful Shutdown Chain

On Ctrl+C/SIGTERM, or on a quit request (logout, restart, or Quit from the Dock tile's context menu):

1. `POST /api/services/hassio/host_shutdown` — REST API service call, requires a token from `HAVM_HA_API_TOKEN`, `ha.api_token_file`, or `ha.api_token`; the address is the one the readiness probe found, else `HAEndpoint.probePorts`; supports custom CA via `ha.ca_cert` or `ha.insecure_skip_verify`, and refuses cross-host and `https` → non-`https` redirects so custom TLS trust and bearer credentials never apply to an unconfigured host or downgrade to cleartext.
2. QEMU Guest Agent (`guest-shutdown`) — zero-config, network-independent shutdown over the `org.qemu.guest_agent.0` virtio-serial port (`VZVirtioConsoleDeviceConfiguration`), using `guest-sync-delimited` (`0xFF` sentinel framing) before `guest-shutdown`. Enabled automatically on HA OS releases carrying PR #5196 (`ConditionVirtualization=|apple` on `qemu-guest.service`); skipped with zero delay on older HA OS releases where the guest never opens the port (`VZVirtioConsoleDeviceDelegate.didOpen`). Works even when the guest IP is unknown.
3. `ssh root@<ip> -p 22222 shutdown -h now` — debug SSH, requires `ssh.authorized_keys`; passes `ForwardAgent=no`, `ClearAllForwardings=yes`, `PermitLocalCommand=no`, `RequestTTY=no`, and `--`. Runs `shutdown -h now` directly as root on the host.
4. `ssh root@<ip> -p 22 ha host shutdown` — SSH add-on (only works if the SSH add-on is installed and running on port 22).
5. `vm.stop()` — force-stop fallback.

ACPI `requestStop()` is not used — `Virtualization.framework` delivers it as a `PNP0C0C` control-method power-button notify (an instantaneous short press in Linux's `drivers/acpi/button.c`), which HA OS `generic-aarch64` silently ignores because its `/etc/systemd/logind.conf` sets `HandlePowerKey=ignore` and `HandlePowerKeyLongPress=poweroff`.

### Shared Budget and Sequencing

All five steps share a **single deadline** (`shutdown.timeout_seconds`, default 90) rather than each getting a fresh timeout: the request attempts are capped inside it (10 s REST, 5 s guest agent, 5 s SSH connect) and the wait for `.stopped` consumes the rest. Restarting the budget per method used to force-stop a guest that was still halting cleanly after an accepted shutdown request (issue #11), and grew the total to `min(budget, 10) + 3 x budget`.

The sequencing lives in `ShutdownChain`, with the network calls injected: a method that accepts the request ends the chain whether or not the guest halts — the wait has spent the budget, so the remaining methods would never be reached anyway. That rule and the deadline are unit-tested against a scripted guest.

### launchd and Logout/Restart Behavior

Under `brew services` launchd silently caps `ExitTimeOut` at 60 s — in the `gui` and `system` domains alike — so a launchd-initiated stop gives the guest at most 60 s before SIGKILL, whatever the configured budget. `ExitTimeOut 0` is worse: launchd SIGKILLs immediately without sending SIGTERM at all, the man page's "zero is interpreted as infinity" notwithstanding. The default budget stays 90 s because a budget at or above the window lets the guest use all of it and lets launchd, not havm, end a shutdown that overruns; a guest that needs longer has to be stopped outside launchd, where a direct signal is not capped. With `KeepAlive true`, a `SIGKILL` mid-shutdown restarts havm onto a disk that was yanked mid-halt.

A logout or restart is asked for by loginwindow, which waits for the reply rather than applying `ExitTimeOut`. Measured on 1.1.0 — a foreground run and a `brew services` job, logged out of one after the other — the quit arrived alone, with no SIGTERM behind it (the one reported on 1.0.6 predates the app loop, when loginwindow was sweeping a UIElement process), the guest halted, and the reply was answered after 38 s and 10 s. `signalShutdown` still ignores signals while `terminationRequested` is set: it is three lines, and the alternative is a killed guest. It logs what it ignores, so a configuration where launchd does signal says so in its log. Whether launchd SIGKILLs 60 s into a logout is still untested — both guests here halted well inside that window. The quit reply logs the elapsed time (`Answering the quit after Ns`), so a quit that never logs one was cut short.

## Interactive Console Mode (`--console`)

`VZVirtioConsoleDeviceSerialPortConfiguration` with `VZFileHandleSerialPortAttachment(stdin, stdout)` maps the host terminal to the guest's `/dev/hvc0` virtio console. Terminal is set to raw mode (`cfmakeraw` + `ONLCR` for CR-LF translation) after VM start, restored on all exit paths. SIGINT is not intercepted — raw mode's cleared ISIG means Ctrl+C passes `0x03` to the guest. Shutdown is via `poweroff` in the guest, or SIGTERM from outside. Forces text log format (stderr) to keep stdout clean. Primarily a debugging tool, not a headline feature.
