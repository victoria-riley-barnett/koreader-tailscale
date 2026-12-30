# Tailscale Plugin for KOReader

[![CI](https://github.com/victoria-riley-barnett/koreader-tailscale/actions/workflows/ci.yml/badge.svg)](https://github.com/victoria-riley-barnett/koreader-tailscale/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/victoria-riley-barnett/koreader-tailscale)](https://github.com/victoria-riley-barnett/koreader-tailscale/releases)

A tailscale client for KOReader, allowing you to connect your e-reader to your tailnet.

I was extremely tired of looking up short-lived IP addresses and reconfiguring sync plugins. This plugin addresses the disposability problem head-on, virtualizing a persistent network connection by allowing KOReader traffic to go through Tailscale (or [Headscale](https://headscale.net)).

This connection enables services like Syncthing and SSH to work seamlessly across your tailnet as you and your devices change networks.

Most testing has been on two Kindles I own, but the community has been able to implement platform fixes (mostly file path variety or service swaps). See the [reference](docs/reference.md) for device-specific paths and behavior.

Please create an [issue](https://github.com/victoria-riley-barnett/koreader-tailscale/issues) if you have any problems. Feedback and contributions are welcome!

## Setup
1. Tailscale account (or a self-hosted [Headscale](https://headscale.net/stable/) server).
2. Download the plugin from the
[releases page](https://github.com/victoria-riley-barnett/koreader-tailscale/releases) and copy `tailscale.koplugin` into KOReader's `plugins` folder.
3. Restart KOReader and tap Network → Tailscale VPN → Plugin config → Install/Update Tailscale.
4. Sign in by scanning the QR code with your phone, or use an auth key file. See the [Sign in](#sign-in) section for details.

## Sign in

- Scan QR code: show a sign-in QR for pairing a new Tailscale device, it's tailscale's own check-in flow.
- Auth key: place a key in the plugin's `bin/auth.key` file, then tap **Use an auth key** → **Check again**.
   - The exact path varies by [platform](docs/reference.md#platform-paths).

The file should contain only the key: `tskey-...` or `hskey-auth-...`.

To use a self-hosted [Headscale](https://headscale.net/stable/) server instead of the official control plane, go to Network setup → **Control plane** and enter your server URL. See Headscale's [getting started](https://headscale.net/stable/usage/getting-started/) page.
## Networking

| Capability | Kernel TUN | Userspace networking |
| --- | --- | --- |
| Inbound to services (Syncthing `:22000`, KOReader SSH `:2222`) | Yes | Yes — TCP is accepted and re-dialed to localhost |
| Outbound from apps (KOReader, Syncthing) | Transparent | Only via `tailscaled`'s proxy, `127.0.0.1:1056` (in KOReader: Settings → Network → HTTP proxy, long-press) |
| Tailscale SSH (`:22`) | Yes | Yes |
| Taildrop (send/receive via the plugin menu) | Yes | Yes |
| HTTP proxy `127.0.0.1:1056` | Optional | Required for outbound traffic |

### On other devices
Remember your ports! An example address in my [syncthing client](https://apps.apple.com/us/app/synctrain/id6553985316) on iOS:

```text
tcp://<kindle.tailscalestuffhere>:22000
```

## Credits

Inspired by [mitanshu7/tailscale_kual](https://github.com/mitanshu7/tailscale_kual), who added the client to other kindle hacking internals. Our scripts to use the Tailscale binary are essentially the same.

MIT License.
