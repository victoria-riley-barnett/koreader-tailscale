# Reference

## Platform paths

| Platform | Plugin folder | Auth key | State |
| --- | --- | --- | --- |
| Kindle | `/mnt/us/koreader/plugins/` | `<plugin>/bin/auth.key` | `/var/local/koreader-tailscale/` |
| Kobo | `/mnt/onboard/.adds/koreader/plugins/` | `<plugin>/bin/auth.key` | `/usr/local/koreader-tailscale/` |
| PocketBook | `/mnt/ext1/koreader/plugins/` | `/mnt/ext1/tailscale/bin/auth.key` | `/var/lib/koreader-tailscale/` |
| Other | `<koreader>/plugins/` | `<plugin>/bin/auth.key` | `/var/lib/koreader-tailscale/` |

PocketBook keeps the binaries and auth key at `/mnt/ext1/tailscale/bin/` so plugin updates leave them alone. Devices loading plugins through `extra_plugin_paths` (reMarkable) keep everything under that path; the plugin derives its own location.

`tailscaled.state` holds the node keys, so on Kindle, Kobo and PocketBook it lives in the root-only state directory rather than the USB-readable plugin folder. If none can be made the plugin falls back to `/tmp/tailscale` and copies state back on a clean stop; that state does not survive a reboot. `ssh/` host keys and `logs/` sit beside it.

## Networking modes

**Kernel TUN** creates a `tailscale0` interface; host traffic is routed normally, and on Kindle the plugin opens the firewall for it. **Userspace** keeps connections inside `tailscaled`: outbound needs the proxy below, inbound TCP is re-dialed to `127.0.0.1:<port>`, and UDP is not forwarded. The plugin picks the mode by capability, not device name; **Force userspace mode** overrides it on the next start. Userspace carries HTTP outbound only: HTTPS through KOReader's proxy is blocked upstream ([koreader/koreader#14693](https://github.com/koreader/koreader/issues/14693)).

## Outbound proxy

| Proxy | Address |
| --- | --- |
| SOCKS5 | `127.0.0.1:1055` |
| HTTP | `127.0.0.1:1056` |

In userspace mode, set KOReader's proxy to `http://127.0.0.1:1056` (Settings → Network → HTTP proxy, long-press) and clear it when you disconnect. Programs run from a shell take the proxy as an argument (`curl -x http://127.0.0.1:1056 …`).

## Control plane

Network setup → **Control plane** takes a Headscale URL and applies on the next connect. Headscale pre-auth keys (`hskey-auth-…`) go in the same auth-key file as `tskey-…`.

## Tailscale SSH

Plugin config → **Enable Tailscale SSH** passes `--ssh`, serving port `22` on the tailnet address under your ACLs, in either mode; host keys go under `<state dir>/ssh/`. It is independent of KOReader's SSH server on `2222`. From another machine: `tailscale ssh <user>@<device>`.

## Exit nodes and subnet routes

Plugin config → Exit node, and **Accept subnet routes** (on by default). Both apply on the next connect, and in userspace mode they cover only traffic sent through the proxy. Accepted routes outrank the local network, so a route covering the device's own LAN takes it off that LAN while connected.
