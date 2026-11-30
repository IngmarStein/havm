# Metrics and Readiness

## Readiness Is a Gauge, Not an Endpoint

`/health` answers 200 whatever the guest is doing; it is liveness for the process, which is what it always claimed. Whether Home Assistant is up is exposed as `havm_guest_ready` (`0`/`1`, no labels) plus `havm_guest_info{url="…"}`, recorded from `GuestStatus` so the Dock badge and the scrape cannot disagree.

- The address is a label on its own metric rather than on the ready gauge: a DHCP lease change would otherwise end one time series and start another, which is exactly the churn that breaks alerts.
- The old address's info series is **removed**, not zeroed — "gone" is what Prometheus reports as stale, where a zero would say the address is current and the guest is not ready there.
- `/ready` was considered and dropped: it would ride the same opt-in metrics server, so it reaches nobody the gauge does not, and a second source of truth for readiness can disagree with the first.

## Metrics Over a Unix Socket and `NWListener` Quirks

`metrics.prometheus.host` takes `unix://<path>` entries next to TCP hosts; a socket-only list serves no TCP port at all (the port is then unused). No entitlement is involved — the tiers are unchanged.

Four things in `MetricsServer` are load-bearing:

1. **`newConnectionHandler` before `start()`**: `NWListener.start()` fails with `POSIXErrorCode(rawValue: 22)` (`EINVAL`) when no `newConnectionHandler` is set *before* start. `makeListener` always sets one, so the product never hits this — but every throwaway probe does, and it looks like an environment or sandbox problem rather than a missing handler.
2. **104-byte Unix socket path cap**: `sockaddr_un.sun_path` is 104 bytes on Darwin, and Network.framework does *not* report a longer path as an error: the listener reaches `.ready` and silently creates no socket file. havm rejects overlength paths up front against `maxSocketPathBytes` (104) so the failure names the byte count.
3. **Async bind + permissions**: `start()` binds asynchronously on its own queue, so `ListenerStartupSignal` waits on `stateUpdateHandler` for `.ready` and then checks `fileExists` (rather than racing the listener's queue right after `start()` returns). Bound sockets are restricted to `0o600` (`chmod`) so other local users cannot scrape metrics.
4. **Numeric host enforcement on TCP**: `requiredLocalEndpoint` is honoured only for a *numeric* host entry. For anything else — `localhost`, a name, a `host:port` pair — the listener reaches `.ready` with no `.failed` and no `.waiting` while binding a wildcard ephemeral port, leaving the configured port unbound: a silent unauthenticated `/metrics` on every interface (issue #12). `listener.port` is the evidence, the TCP counterpart of the socket file, so `ListenerStartupSignal` waits for `.ready` and `start()` throws `portNotBound` when it reports a different port. Measured on macOS 27: `127.0.0.1`, `::1`, `0.0.0.0` and `::` all report the requested port; `localhost` reports the ephemeral one. `PrometheusConfig.validate()` refuses the shapes that are wrong on their face — a bracketed literal, a `host:port` pair, a port outside 1–65535 — but not plain names, whose verdict is the framework's to give, not config validation's to predict.

### Socket Lifecycle

- On start a leftover socket file is unlinked and rebound; a *regular* file at the path is refused rather than deleted.
- `cleanupAndExit` calls `stop()` so a clean exit removes the files it created (a crash or `SIGKILL` leaves them for the next start to replace).
- Config hot-reload rebinds: the new socket appears, the old one is removed.
