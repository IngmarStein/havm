---
layout: default
title: SSH & Shutdown
---

<div class="doc-page" markdown="1">

<div class="doc-nav">
  <a href="{{ site.baseurl }}/">← Home</a>
  <a href="getting-started.html">Getting Started</a>
  <a href="commands.html">Commands</a>
  <a href="configuration.html">Configuration</a>
  <a href="usb-accessories.html">USB Accessories</a>
  <a href="metrics.html">Metrics</a>
  <a href="building.html">Building</a>
</div>

# SSH Access & Graceful Shutdown

## SSH Access

Add your public key to the config and HA OS will import it on boot, enabling
root SSH access on port 22222:

```yaml
ssh:
  authorized_keys: "~/.ssh/id_ed25519.pub"
```

`havm` creates a small MBR + FAT16 disk image with volume label `CONFIG` and
an `authorized_keys` file. HA OS auto-imports it on boot and starts `dropbear`
on port 22222. Without this file, HA OS disables the debug SSH server.

```bash
ssh root@<guest-ip> -p 22222
```

For the regular SSH add-on (Terminal & SSH or Advanced SSH & Web Terminal),
install the add-on via the HA web UI — it listens on port 22.

## Graceful Shutdown

On SIGTERM, Ctrl+C, or a quit — logging out, restarting the Mac, or **Quit** in
the Dock icon's context menu — `havm` tries these shutdown methods in order:

1. **HA REST API** — `POST <ha.url>/api/services/hassio/host_shutdown`, where the default
   address is probed: `http://<ip>` on HAOS 2026.8+, `http://<ip>:8123` before it
   (requires a [long-lived access token][token] via `HAVM_HA_API_TOKEN`,
   `ha.api_token_file`, or `ha.api_token`)
2. **QEMU Guest Agent** — `guest-shutdown` over the `org.qemu.guest_agent.0`
   virtio-serial port (zero-config and network-independent; active automatically
   on HAOS releases with Apple Virtualization support for `qemu-guest.service`)
3. **Debug SSH (port 22222)** — `ssh root@<ip> -p 22222 shutdown -h now`
   (requires `ssh.authorized_keys` for CONFIG disk import)
4. **SSH add-on (port 22)** — `ssh root@<ip> -p 22 ha host shutdown`
   (requires the SSH add-on installed in HA)
5. **Force-stop** — if all above fail, the VM is stopped immediately

A method that fails falls through to the next one. If the REST API request is
sent but no response comes back, `havm` treats the guest as already halting and
waits for it rather than moving on to SSH.

The SSH steps connect without host-key verification. The guest generates its
host keys on first boot and there is no out-of-band way to learn them, so a
first connection has nothing to check against; the channel carries one fixed
shutdown command with agent forwarding, port forwarding, local commands, and
TTY allocation disabled (`ForwardAgent=no`, `ClearAllForwardings=yes`,
`PermitLocalCommand=no`, `RequestTTY=no`), so what a man-in-the-middle could do
is swallow it, not obtain a credential — the private key never leaves the Mac
and SSH signatures are bound to the session.

`shutdown.timeout_seconds` is **one budget for the whole chain, not a
timeout per method**. Every request attempt and every wait for the guest to
halt is drawn from the same deadline, so falling through to the next method
does not restart the clock. When the budget runs out the VM is force-stopped —
even if a method accepted the shutdown request and the guest is still halting
cleanly. Under `brew services` launchd sends havm SIGTERM and kills it 60
seconds later — it silently caps the formula's `stop_timeout` at 60 whatever it
says — so a guest that halts within a minute does so cleanly, and the default 90
only matters outside launchd. A guest that needs longer has to be stopped
outside launchd: Ctrl+C on `havm run` in the foreground, or SIGTERM sent
directly to the process. A logout or restart asks havm to quit rather than
signalling it, and the system waits for the reply — but launchd may still send
a signal of its own while the session is being torn down. havm logs that
signal and carries on with the shutdown instead of treating it as a second
Ctrl+C, so the log shows what actually happened on your machine.

<div class="note">
ACPI <code>requestStop()</code> is not used — HA OS <code>generic-aarch64</code>
sets <code>HandlePowerKey=ignore</code> (long-press only) in
<code>logind.conf</code>, so it silently ignores the short ACPI power-button
event sent by Virtualization.framework.
</div>

### Configuration

```yaml
ha:
  api_token: "eyJ..."     # or use api_token_file / HAVM_HA_API_TOKEN
  api_token_file: "~/.config/havm/ha.token"
  url: "https://homeassistant.local:443"  # default: probed (see above)
  ca_cert: "~/.config/havm/ca.pem"        # optional PEM/DER custom CA cert
  insecure_skip_verify: false             # skip TLS verification for self-signed certs

shutdown:
  timeout_seconds: 90     # budget for the whole shutdown chain (default: 90)
```

### How to get an API token

1. In Home Assistant, go to your profile (click your username)
2. Scroll to **Long-Lived Access Tokens**
3. Click **Create Token**, give it a name (e.g., "havm shutdown"), and copy it
4. Supply it via the `HAVM_HA_API_TOKEN` environment variable, `ha.api_token_file`, or inline as `ha.api_token`

<div class="warning">
The token is a secret. Keep the file holding it restrictive
(<code>chmod 600 ~/.config/havm/config.yml</code> or your <code>api_token_file</code>).
On shared or untrusted LANs, set <code>ha.url</code> to HTTPS rather than relying on
the default plaintext HTTP mDNS probe.
</div>

### Guest IP detection

In bridge mode (the default) `havm` reaches the guest by its mDNS name —
`network.hostname`, defaulting to `homeassistant.local`. In NAT mode there is no
name, so it parses `/var/db/dhcpd_leases` and matches the VM's MAC address.

Set a static IP or a unique name to override the default:

```yaml
network:
  hostname: "192.168.1.42"
```

## Graceful Restart

Send `SIGHUP` to trigger a clean shutdown, config reload, and in-process VM
restart:

```bash
kill -HUP $(cat ~/Library/Application\ Support/havm/vm/havm.pid)
```

This runs the full shutdown chain (REST API → SSH → force-stop), reloads
`config.yml` (re-applying disk size, SSH keys, and metrics), and boots a new VM
instance without exiting. Useful after changing config settings that require a
VM restart (CPU, memory, disk size, network, USB).

[token]: https://www.home-assistant.io/docs/authentication/#your-account-profile

</div>
