# Homecast Community Edition

Control your Apple Home from any browser, AI assistant or script. It runs on your own Mac and needs no Homecast account.

<p>
  <a href="https://github.com/parob/homecast/actions/workflows/ci.yml"><img src="https://github.com/parob/homecast/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://apps.apple.com/us/app/homecast-app/id6759559232?platform=mac"><img src="https://img.shields.io/badge/Mac_App_Store-Download-blue?logo=apple&logoColor=white" alt="Mac App Store"></a>
  <a href="https://homecast.cloud"><img src="https://img.shields.io/badge/Homecast_Cloud-homecast.cloud-blue" alt="Homecast Cloud"></a>
  <a href="https://docs.homecast.cloud"><img src="https://img.shields.io/badge/Docs-docs.homecast.cloud-blue" alt="Documentation"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-green" alt="MIT License"></a>
</p>

## Install

### Option 1: Mac App Store (Easiest)

Download from the [Mac App Store](https://apps.apple.com/us/app/homecast-app/id6759559232?platform=mac). Launch the app, select **Community** on the mode selector, and you're ready to go.

### Option 2: Build from Source

**Prerequisites:** macOS 13+, Xcode 15+, Node.js 18+

```bash
# Clone both repos
git clone https://github.com/parob/homecast.git
git clone https://github.com/parob/homecast-web.git homecast/app-web

# Build the web app
cd homecast/app-web
npm install && npm run build

# Bundle into the Mac app
cd ../app-ios-macos
./scripts/bundle-web-app.sh

# Open in Xcode and build
open Homecast.xcodeproj
# Build for: My Mac (Mac Catalyst)
```

> **Note:** HomeKit requires a valid Apple Developer account with the `com.apple.developer.homekit` entitlement. App Store distribution is required — Developer ID builds won't work.

## What You Get

- **Control from any browser** — open `http://your-mac.local:5656` on your phone or tablet
- **Found automatically** — the iOS and Android apps list the Macs running Homecast on your network, so there's no address to type
- **REST API** — read and control accessories, scenes, rooms and recorded history
- **MCP for AI assistants** — connect Claude, ChatGPT, or any MCP client to `/mcp`
- **Real-time updates** — changes to accessories appear on every connected browser and app
- **Sharing** — share a home, room, accessory or collection with a link, with an optional passcode
- **Collections** — put accessories and rooms from any home on one page
- **Automations** — manage your Apple Home automations, or build your own in the visual editor, with schedules, webhooks, conditions, HTTP requests and code
- **Virtual accessories** — switches, modes, counters, timers and other values for your automations to use
- **Analytics** — charts of how your accessories change over time, recorded only if you turn it on and kept on your Mac
- **MQTT** — publish accessory state to any MQTT broker, with Home Assistant auto-discovery
- **No Homecast account** — your homes are served from your Mac, and what you set up is stored there

## How It Works

```
Your Mac (Homecast App)
├── HTTP server (port 5656) — web UI + REST API + MCP
├── WebSocket server (port 5657) — real-time updates
├── WKWebView — bundled web app with HomeKit bridge
└── HomeKit Framework — your accessories

Other devices connect to your Mac's IP:
  Phone browser  → http://your-mac.local:5656
  AI assistant   → http://your-mac.local:5656/mcp
  curl/scripts   → http://your-mac.local:5656/rest/accessories
```

## API

```bash
# Get the state of your accessories
curl http://your-mac.local:5656/rest/state

# Turn on a light (use slug keys from state response)
curl -X POST http://your-mac.local:5656/rest/state \
  -H "Content-Type: application/json" \
  -d '{"my_home_a1b2": {"bedroom_c3d4": {"lamp_e5f6": {"on": true}}}}'

# Run a scene
curl -X POST http://your-mac.local:5656/rest/scene \
  -H "Content-Type: application/json" \
  -d '{"home": "my_home_a1b2", "name": "Good Night"}'
```

### MCP (AI Assistants)

Point your MCP client at `http://your-mac.local:5656/mcp`.

| To | Tools |
|----|-------|
| Read and control accessories | `get_state`, `set_state` |
| Read recorded history | `get_history`, `query_history` |
| Run and edit scenes | `run_scene`, `create_scene`, `update_scene`, `delete_scene` |
| Manage Apple Home automations | `get_automations`, `create_automation`, `update_automation`, `delete_automation` |
| Manage Homecast automations | `get_hc_automations`, `create_hc_automation`, `update_hc_automation`, `delete_hc_automation`, `run_hc_automation`, `get_hc_automation_runs`, `get_hc_automation_versions`, `restore_hc_automation_version` |
| Manage virtual accessories | `create_virtual_accessory`, `update_virtual_accessory`, `delete_virtual_accessory` |

See [Connect an AI assistant](https://docs.homecast.cloud/guides/ai-assistant) for setup.

## Remote Access

Community Edition works on your local network. For access from outside your network, use a tunnel:

### Tailscale (Recommended)

[Tailscale](https://tailscale.com) creates a private VPN between your devices with zero configuration.

1. Install Tailscale on your Mac and the remote device
2. Sign in on both devices with the same account
3. Find your Mac's Tailscale IP: `tailscale ip -4` (e.g., `100.x.y.z`)
4. Access Homecast at `http://100.x.y.z:5656`

Tailscale provides encrypted connections, valid HTTPS certificates via MagicDNS, and works through firewalls without port forwarding.

### Cloudflare Tunnel

[Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/) exposes your local server through a Cloudflare domain.

1. Install `cloudflared`: `brew install cloudflare/cloudflare/cloudflared`
2. Authenticate: `cloudflared tunnel login`
3. Create a tunnel: `cloudflared tunnel create homecast`
4. Route traffic: `cloudflared tunnel route dns homecast homecast.yourdomain.com`
5. Write `~/.cloudflared/config.yml` — **`/ws` must go to its own port**, or the
   dashboard loads but never updates:

   ```yaml
   tunnel: homecast
   credentials-file: /Users/you/.cloudflared/<TUNNEL-ID>.json

   ingress:
     # Homecast serves WebSocket on its own listener, HTTP port + 1.
     - hostname: homecast.yourdomain.com
       path: ^/ws
       service: http://localhost:5657
     - hostname: homecast.yourdomain.com
       service: http://localhost:5656
     - service: http_status:404
   ```

6. Run: `cloudflared tunnel run homecast`

The web app automatically detects Community mode regardless of hostname, and
when it reaches Homecast on a plain `https://host` with no port it looks for
the WebSocket on that same origin at `/ws` — which is what the rule above
serves. Any reverse proxy (nginx, Caddy) needs the same split.

**Turn on authentication before doing this.** It is off by default, which is
tolerable on your own network and not at all tolerable on a public hostname.
The apps will warn you when you connect to an unprotected relay at a public
address, but the fix belongs on the relay: Settings → enable authentication.

### Port Forwarding

Forward ports **5656 and 5657** on your router to your Mac's local IP — the
second one carries the WebSocket, and without it the dashboard will load but
never update. This exposes your Mac directly to the internet: enable
authentication first, use strong passwords, and consider the security
implications. Tailscale is recommended instead — it needs no open ports at all.

### Homecast Cloud

Or use [Homecast Cloud](https://homecast.cloud) for built-in remote access, cloud sync, and managed relays — no tunnel setup needed.

## Project Structure

```
app-ios-macos/              Mac app (Swift, Mac Catalyst)
├── Sources/App/            App lifecycle, WebView, mode selector
├── Sources/HomeKit/        HomeKit bridge and manager
├── Sources/Server/         Local HTTP + WebSocket server
├── Sources/MenuBarPlugin/  macOS menu bar UI
└── scripts/                Build helpers

app-web/                    Web app (separate repo: parob/homecast-web)
├── src/server/             Community server modules
├── src/relay/              HomeKit bridge (JS side)
├── src/components/         UI components
└── src/pages/              Page components

app-android-windows-linux/  Tauri wrapper (Android, Windows, Linux)
```

## Documentation

Full documentation at **[docs.homecast.cloud](https://docs.homecast.cloud)**.

## Contributing

Contributions are welcome. Please open an issue first to discuss what you'd like to change.

## License

[MIT](LICENSE)
