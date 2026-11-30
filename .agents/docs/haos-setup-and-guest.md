# HAOS Setup, Guest Addressing, and CONFIG Disk

## Release Chosen by Asset, Not by "latest"

GitHub's `/releases/latest` answers "newest release", which is not the question: HA OS publishes board-specific releases, and 18.5 shipped images for Raspberry Pi and Yellow only (issue #31). `HAOSReleaseSelection` takes the newest release in the list that carries a `haos_generic-aarch64*.img.xz` and logs the ones it passed over.

- The stable channel filters prereleases *before* that selection — otherwise a board-only stable release would fall back onto an RC — so stable gets 18.4 while pre-release gets 18.5.rc1.
- The list costs one request (the same as `/latest`) and a ~400 KB response at `per_page=10`, ETag-cached and fetched once on first setup.
- No manual version pin: the selection removes the need, and setup only runs when `haos.img` is absent, which would make a pin a first-install-only setting.

## Download Verified Against GitHub's Asset Digest

HA OS publishes no per-file `.sha256` assets, so the old lookup for `haos_generic-aarch64-<version>.img.xz.sha256` never found anything and every install logged "No SHA256 checksum found" and went ahead unverified. What a release does carry is a `digest` on each asset in GitHub's API — the `sha256:…` the release page shows beside it — with the release's `SHA256SUMS` file as a second source.

- The digest is preferred; `SHA256SUMS` is fetched only when an asset has none; a release with neither still installs, with a warning, so a GitHub change cannot brick setup.
- The digest is GitHub's record of what was uploaded, not a signature from Home Assistant OS — the official installer verifies the `SHA256SUMS` Sigstore bundle, which would mean a Sigstore verifier in havm for a threat (a compromised GitHub) that would also serve the image itself. What the check catches is corruption and truncation, which is what it always claimed to do.
- A cached `.xz` is not re-verified: downloads are verified in `.downloads/` *before* being renamed into the cache atomically, so a file there is a verified, completed download (decompression and persistent disk copies are atomic too).

## Guest Addressed by Name, Not by a Resolved Address

Readiness checks, SSH shutdown, and HA API calls all target `network.hostname` (bridge-mode default `homeassistant.local`) and let the resolver try a name's addresses at connect time. Resolving once and committing to the first result pins a stale address when mDNS serves records from an earlier DHCP lease (issue #10).

NAT mode has no name and parses `/var/db/dhcpd_leases` by MAC address instead (no ping/ARP scanning).

## HA Port Probed, Not Assumed

HAOS 2026.8 moved *new* installations to an address that leaves the port out (`http://homeassistant.local`, which is port 80, `http`'s default) and left existing ones on 8123: the port lives in the guest's own web-server config, not in the OS version, so an OTA-updated `haos.img` keeps 8123 while a fresh guest — which is all `HAOSSetup` ever produces, since it always installs a current release — gets the new default.

- havm therefore probes `HAEndpoint.probePorts` (port 80 first), records the address that answered in `resolvedHAURL`, and reuses it for the REST shutdown call.
- A wrong candidate costs one refused connection, which returns at once; a *successful* probe on port 80 is why `resolvedHAURL` stores a URL rather than an `Int?` port, where `nil` would be indistinguishable from "not known yet".
- `ha.url` overrides the whole probe.
- The banner names no port for the same reason — it prints before the guest can answer.

## SSH Key Import (CONFIG Disk)

`ConfigDiskBuilder` creates a 2 MB MBR + FAT16 disk with volume label `CONFIG` and VFAT LFN entries for `authorized_keys`. HA OS auto-imports from USB mass storage on boot for root SSH on port 22222.

- **VFAT LFN**: the `0x40` (`LAST_LONG_ENTRY`) flag must be on the highest sequence number (end of filename), not the lowest (beginning). Getting this wrong causes both macOS and Linux to truncate the filename.
- **macOS 27 `Data` crash**: `Data(count: 67108864)` crashes the process on macOS 27. The CONFIG disk builder uses 2 MB instead of 64 MB to avoid this.
