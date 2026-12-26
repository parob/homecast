# Homecast Community Edition

> `AGENTS.md` and `CLAUDE.md` are identical. Keep them in sync.

Homecast connects Apple HomeKit smart home devices to open standards (REST, MCP, WebSocket), enabling remote control, API access, and AI assistant integration.

The Community Edition runs entirely on a Mac — no cloud server needed.

## Multi-Repo Product

Homecast is a single product split across multiple repos. When working in any one repo, **search across all of them** — features, bugs, and context frequently span repos.

| Repo | Path | Description |
|------|------|-------------|
| [parob/homecast](https://github.com/parob/homecast) | `homecast/` | Mac app (Swift) + this CLAUDE.md (PUBLIC, MIT) |
| [parob/homecast-web](https://github.com/parob/homecast-web) | `homecast/app-web/` | Web app — nested inside homecast as a subdir (PUBLIC, MIT) |
| [parob/homecast-cloud](https://github.com/parob/homecast-cloud) | `homecast-cloud/` | Cloud server (Python) + cloud UI + docs site (PRIVATE) |
| [parob/homecast-hass](https://github.com/parob/homecast-hass) | `homecast-hass/` | Home Assistant integration, distributed via HACS (PUBLIC) |
| [parob/pyhomecast](https://github.com/parob/pyhomecast) | `pyhomecast/` | Python client library used by the HA integration (PyPI, PUBLIC) |

All repos live as siblings under `~/Documents/GitHub/`. The web app is a separate git repo checked out inside `homecast/app-web/`.

## Reporting problems, and what happens next

Users file reports from inside the app — shake the phone, or `⌃⇧R` — and they become GitHub issues that a scheduled cloud agent then reproduces, diagnoses and opens pull requests for.

  - The sheet is `app-web/src/components/report/` (`ShakeToReport`, `ReportSheet`), capture is `app-web/src/lib/report/`.
  - The browser never holds the reporting credential: it posts a multipart form to `POST /rest/issue-report` on **homecast-cloud**, which attaches the API key server-side.
  - Reports land on **parob/homecast-cloud** regardless of which repo the fault is in. Repeat reports of the same fault are grouped onto one issue by a `fp-…` fingerprint label.
  - The **Homecast issue routine** then works them. It may change code in `homecast`, `homecast-web` and `homecast-cloud`, must reproduce a fault before touching it, opens pull requests but never merges, and files upstream faults against the project that owns them rather than working around them here. Labels it writes: `claude-attempted`, `claude-pr-open`, `blocked-upstream`.
  - Its debug connector points at **production and is read-only**.

The whole loop — sources, dedup, the label vocabulary, both routine modes, and the operational traps — is documented in **[parob/issue-reporter › docs/lifecycle.md](https://github.com/parob/issue-reporter/blob/main/docs/lifecycle.md)**. Read that before changing anything about how reports are filed or triaged.

## Project Structure

| Directory | Description |
|-----------|-------------|
| `app-ios-macos/` | Mac app (Swift/SwiftUI, Mac Catalyst) — HomeKit relay + local server |
| `app-android-windows-linux/` | Tauri app wrapper (Android, Windows, Linux) |
| `app-web/` | Web app (React 18/Vite) — runs inside Mac app's WKWebView + served to LAN clients |
| `docs/` | Documentation build output (source in `homecast-cloud/docs/`) |

## How It Works

The Mac app acts as both the HomeKit relay and the server:

```
Your Mac                         LAN / Tunnel          External
┌──────────────────────┐    ┌──────────────────┐    ┌─────────────┐
│ HomeKit Framework    │    │ Browser           │    │ MQTT Broker │
│      ▲               │    │ iOS App           │    └──────▲──────┘
│ HomeKitManager       │    │ AI Assistant      │           │ MQTT
│      ▲               │    └────────┬─────────┘           │
│ WKWebView (web app)  │             │                     │
│      ▲               │     HTTP/WS │                     │
│ LocalHTTPServer ─────┼─────────────┘                     │
│ MQTTBridge ──────────┼───────────────────────────────────┘
│  (port 5656/5657)    │
└──────────────────────┘
```

1. Mac app starts a local HTTP server (NWListener, port 5656) and WebSocket server (NWProtocolWebSocket, port 5657)
2. WKWebView loads the bundled web app from `http://localhost:5656`
3. Web app talks to HomeKit via the native JavaScript bridge (`window.homekit`)
4. External clients connect to the Mac's IP/hostname for device control
5. All data persists locally in IndexedDB

## Key Technologies

| Component | Stack |
|-----------|-------|
| **Mac app** | Swift/SwiftUI, Mac Catalyst, HomeKit Framework, NWListener |
| **Web app** | React 18, Vite, Tailwind CSS, Radix UI (shadcn/ui) |
| **Persistence** | IndexedDB (in WKWebView) |
| **Tauri app** | Rust, wraps web app |

## API Endpoints (Local Server)

| Endpoint | Purpose |
|----------|---------|
| `GET /rest/homes` | List HomeKit homes |
| `GET /rest/state` | Get simplified device state (`?home=X&room=X&type=X&name=X`) |
| `POST /rest/state` | Control devices |
| `GET /rest/accessories` | List accessories (filter: `?home=X&room=X`) |
| `GET /rest/accessories/:id` | Get single accessory |
| `GET /rest/scenes` | List scenes (`?home=X`) |
| `POST /rest/scenes` | Create a scene (`{homeId, name, actions}`) |
| `PATCH /rest/scenes/:id` | Update a scene (`{name?, actions?}`) |
| `POST /rest/scenes/:id/execute` | Execute a scene by ID |
| `DELETE /rest/scenes/:id` | Delete a scene by ID |
| `POST /rest/scene` | Execute a scene by name (`{home, name}`) |
| `GET /rest/rooms` | List rooms (`?home=X`) |
| `POST /mcp` | MCP endpoint (23 tools). Devices/scenes: `get_state`, `set_state`, history: `get_history`, `query_history`, `run_scene`, `create_scene`, `update_scene`, `delete_scene`. **HomeKit** automations: `get_automations`, `create_automation`, `update_automation`, `delete_automation`. **Homecast engine** automations: `get_hc_automations`, `create_hc_automation`, `update_hc_automation`, `delete_hc_automation`, `run_hc_automation`, `get_hc_automation_runs`, `get_hc_automation_versions`, `restore_hc_automation_version`, `create_virtual_accessory`, `update_virtual_accessory`, `delete_virtual_accessory`. Every step type the editor builds can be written and read back whole (`homecast-cloud/docs/public/reference/mcp.md`) |
| `WebSocket :5657` | Real-time updates |

`/rest/*` and `/mcp` are handled by JS (`local-rest.ts`, `local-mcp.ts`) via the Swift→JS bridge. `/health` and `/config.json` are served directly by `LocalHTTPServer.swift` (they respond before the web app is loaded) and return `{mode, version, port, wsPort, mqtt}`.

## MQTT

Homecast publishes device state to MQTT brokers and accepts commands via MQTT. Follows the Zigbee2MQTT convention: base topic is state, `/set` for commands.

### Topic Structure

```
homecast/{home}/{room}/{accessory}              # retained device state (JSON, sorted keys)
homecast/{home}/{room}/{accessory}/set          # publish here to control a device
homecast/{home}/{room}/{accessory}/availability # "online" or "offline"
homecast/{home}/{room}/{group}                  # service group state
homecast/{home}/{room}/{group}/set              # control all devices in group
homecast/{home}/{room}/{group}/members          # JSON array of member accessory slugs
homecast/{home}/{accessory}                     # accessory that belongs to the home, not a room
homecast/{home}/{accessory}/set                 # ... and its command topic, one level up too
homecast/{home}/status                          # home online/offline (LWT)
homeassistant/{component}/homecast_{id}/config  # HA auto-discovery
```

Slugs: `{name}-{first 4 hex of UUID}` (e.g., `county-hall-2d10`, `kitchen-dfee`).

An accessory with no room publishes directly under the home rather than inside a
room segment — a virtual accessory (engine-owned, roomless by design) or one in
HomeKit's default room, which `home.rooms` does not enumerate. Roomless service
groups already used that shape. Both bridges subscribe at both depths, and the
MQTT browser renders home-level rows above the rooms.

### Community Mode

Mac app connects as MQTT client to user-configured broker(s). Per-home, stored in UserDefaults. Settings at: Settings → Homes → [Home] → Features for this home → MQTT (requires Developer Mode).

### Cloud Mode

Managed broker at `mqtt.homecast.cloud` (EMQX on GCE). Per-home `mqtt_enabled` toggle. Auth via API access token as MQTT password (username blank). Custom brokers stored in DB via GraphQL.

MQTT Browser at `mqtt.homecast.cloud` — real-time topic viewer, laid out as one frame: a top bar (filter, connection menu, Connection details), a topic table, an inspector, and a status bar along the bottom with the broker, client id, message count, rate and uptime.

- **The table** is a home → room → group → accessory tree on one grid, so Topic, State, Updates and Last line up down every row. Hierarchy is indentation and icons — there are no type badges. **Every home the account has gets a header**, whether or not it has published: its status there (relay standing, or "MQTT off") is the way into its details. Group members nest under an always-available chevron, independent of selection.
- **The inspector always shows something**: the selected topic, a home, or — with neither — this browser's *session* (connection facts, the homes it covers, and everything published from here). A topic's inspector is the real Dashboard `AccessoryWidget` (via `mqtt-browser/widget-adapter.ts`, which builds a synthetic HomeKitAccessory from the flat MQTT payload), a live JSON editor that publishes to `/set`, and what was published to that topic. It is a fixed right pane on desktop (✕/Esc returns to the session) and a bottom drawer on mobile, where the session opens from the connection menu or the status bar.
- **Search looks inside groups and opens what it finds.** A group is a match when one of its members is; while a search is on, every header found is open (and still folds), and clearing it puts the tree back as it was left.

Auto-connects via cross-subdomain cookie.

**Dev mode:** append `?mock=1` (e.g. `http://localhost:8081/mqtt?mock=1`) to seed realistic fake topics (light/fan/thermostat/lock/sensor/group across two homes, a roomless accessory, and a third home with MQTT off) — no broker, login, or relay needed. Publishes mutate local state so controls are interactive offline.

### Cloud publish/control behavior (non-obvious)

- The cloud bridge (`homecast-cloud/server/homecast/mqtt/bridge.py`) serves each home from **the pod the relay is connected to**, keyed by a TTL-refreshed (`_HOME_INFO_TTL` / `_SLUG_TTL`) slug map. A home's live broker status is fetched cross-pod via `/internal/mqtt-status` and exposed as the `homeMqttStatus` GraphQL field.
- HomeKit does **not** fire its observer for writes the relay itself initiated, so a `/set` (from MQTT or a web/iOS client) would otherwise never propagate. The server **optimistically echoes** every write to both MQTT and WS subscribers via `connection_manager.broadcast_state_change` / `broadcast_service_group_change`. The group variant emits a `service_group_update` (the web group tile ignores per-member `characteristic_update`s).
- UUIDs are case-insensitive (RFC 4122) but sources disagree: the relay/HomeKit/dashboard cache use **UPPERCASE**, the cloud bridge resolves home IDs **lowercase**. Match home/group IDs case-insensitively when reconciling.

### Authentication

Auth depends on which broker is being used:

- **Community mode (user-configured broker):** whatever the broker accepts. `MQTTBrokerConfig` takes arbitrary `username`/`password`; Homecast passes them through unchanged. If the broker requires no auth, leave both blank.
- **Cloud mode (`mqtt.homecast.cloud`):** Homecast API access token (`hc_...`) as the password, username blank.
- **Port:** 8883 (TLS) or 1883 in both modes.

## Finding a relay

The Mac advertises `_homecast._tcp` over Bonjour whenever the Community server
is running, and every client browses for it: iOS via `NWBrowser`
(`RelayDiscovery.swift`), Android via the system `NsdManager` behind a
`@JavascriptInterface` bridge in `MainActivity.kt`, Windows/Linux via `mdns-sd`
behind the `discover_relays` Tauri command, and Home Assistant via its own
zeroconf. Discovery only ever *offers* a relay — selection is always an
explicit tap, and the manual address field is never hidden.

### TXT record

The SRV record carries the HTTP port and the instance name is the display name,
so TXT carries only what a browser cannot otherwise learn:

| Key | Meaning |
|-----|---------|
| `v` | TXT schema version (`1`) |
| `id` | Stable relay id, kept in UserDefaults. Survives renames and new DHCP leases — clients key "the relay I paired with" on this, **not** the name |
| `ws` | WebSocket port. **Not derivable** — the WS listener does not advertise |
| `md` | `community` |
| `vs` | App version |
| `au` | `1` when the relay requires a login. Unknown reads as `0`, so an unreported relay is flagged rather than trusted |

`au` is pushed down from the web app (the setting lives in IndexedDB, which
Swift cannot read) through the `advertise` bridge action, and mirrored on
`/health` as `authEnabled`.

Ports are tried in a **stride-2 ladder** — 5656, 5658, 5660… — because the WS
listener binds HTTP+1, and a contiguous ladder would hand the next HTTP attempt
the port WS just took. HTTP and WS bind as a pair; if either fails the pair is
torn down and the ladder moves on.

### Addresses are origins, not host:port

Every client stores a full origin (`http://192.168.1.5:5656`,
`https://home.example.com`), so a relay reached over a mesh VPN, a tunnel or a
public HTTPS host works the same as one on the LAN. A stored value with no
scheme is read as `http://` — that is what older installs meant.

The WebSocket URL follows from the origin's shape (`config.ts` `communityWsUrl`):

| Origin | WebSocket |
|--------|-----------|
| explicit port (LAN, VPN) | same host, the reported `wsPort`, else HTTP+1 |
| no port (443/80 — proxied) | **same-origin `/ws`** |

The proxied case is a deployment contract: the front end must route `/ws` to
the WS port and everything else to the HTTP port. `NWListener` cannot serve
HTTP and WebSocket on one port, so the two-port split is not going away without
hand-rolling RFC 6455.

## Relay Protocol (WebSocket)

Messages use this JSON format:

```json
{"id": "uuid", "type": "request|response", "action": "action.name", "payload": {}}
```

### Actions

| Action | Description |
|--------|-------------|
| `homes.list` | List all HomeKit homes |
| `rooms.list` | List rooms in a home |
| `zones.list` | List zones in a home |
| `accessories.list` | List accessories |
| `accessory.get` | Get single accessory |
| `accessory.refresh` | Force-refresh accessory state |
| `characteristic.get` | Read a characteristic value |
| `characteristic.set` | Control device |
| `scenes.list` | List scenes |
| `scene.execute` | Execute a scene |
| `serviceGroups.list` | List service groups |
| `serviceGroup.set` | Update a service group |
| `automations.list` | List automations |
| `automation.get` | Get single automation |
| `automation.create` | Create automation |
| `automation.update` | Update automation |
| `automation.delete` | Delete automation |
| `automation.enable` | Enable automation |
| `automation.disable` | Disable automation |
| `state.set` | Bulk state updates |
| `observe.start` | Start observing characteristic changes |
| `observe.stop` | Stop observing |
| `observe.reset` | Reset all observers |
| `ping` | Heartbeat / keepalive |

### Relay connection recovery

The cloud relay has two independent opening deadlines. `NativeRelayWebSocket`
expires an unanswered opening after 30 seconds, closes the native task and emits
one terminal close so `ServerWebSocket` can apply its normal reconnect backoff.
Late callbacks cannot reopen a retired adapter, and a deliberate close removes
it from the page registry even if Swift never answers.

`RelayWebSocketBridge` also checks opening age on a native five-second watchdog,
independent of JavaScript and URLSession callbacks. Two consecutive opening
failures invalidate the URLSession; the next attempt creates a fresh one. A
successful open resets that counter. All native lifecycle events run on the
transport queue and validate task identity, so callbacks from the discarded
session cannot affect its replacement. Each page owns one relay socket; a new
connect retires any socket left by a previous page load.

The dashboard's ten-minute page reload is only a final UI fallback. It does not
reset the native networking session. Native `relay-ws` lifecycle logs now ship
at INFO, including connectivity waits; failures include error domain/code and
attempt age. Never log the authenticated WebSocket URL.

Run `bash app-ios-macos/scripts/test-relay-websocket.sh` for native cleanup and
recovery tests, and the web `native-relay-ws` / `relay-connecting-recovery` tests
for silent handshakes, reconnects, explicit closes and late callbacks.

## Key Files

| File | Purpose |
|------|---------|
| `app-ios-macos/Sources/Server/LocalHTTPServer.swift` | NWListener HTTP + WS server |
| `app-ios-macos/Sources/Server/LocalNetworkBridge.swift` | Swift ↔ JS bridge for external clients |
| `app-ios-macos/Sources/Server/RelayDiscovery.swift` | NWBrowser — finds relays on the LAN (iOS; no-op on the Mac) |
| `app-ios-macos/Sources/VirtualCamera/HAPAccessoryServer.swift` | A HomeKit accessory served by the Mac: announcing, pairing, encrypted sessions |
| `app-ios-macos/Sources/VirtualCamera/HAPPrimitives.swift` | TLV8, SRP-6a and the modular arithmetic it needs, key derivation and sealing |
| `app-ios-macos/Sources/VirtualCamera/VirtualCamera.swift` | The camera accessory, its picture sources, and the clock test card |
| `app-ios-macos/Sources/Server/AppleHomeManager.swift` | The HomeKit bridges this Mac hosts for Apple Home, one per home |
| `app-ios-macos/Sources/Server/MQTTBridge.swift` | HomeKit ↔ MQTT bridge (state publish, command subscribe) |
| `app-ios-macos/Sources/Server/MQTTClient.swift` | MQTT 3.1.1 client (NWConnection-based) |
| `app-ios-macos/Sources/Server/MQTTDiscovery.swift` | Home Assistant MQTT auto-discovery config generator |
| `app-ios-macos/Sources/Server/NotificationManager.swift` | Local + remote push notifications |
| `app-ios-macos/Sources/App/HomecastApp.swift` | SwiftUI app, WKWebView, mode selector |
| `app-ios-macos/Sources/MenuBarPlugin/MenuBarPlugin.swift` | The AppKit plugin shows relay status on the menu bar icon and offers Open Homecast and Quit. It manages Dock visibility and the camera engine window’s level. Accessory controls live in the main window. |
| `app-ios-macos/Sources/HomeKit/HomeKitBridge.swift` | JS-to-native HomeKit bridge |
| `app-ios-macos/Sources/HomeKit/HomeKitManager.swift` | Central HomeKit operations |
| `app-web/src/server/local-server.ts` | WebSocket request handler |
| `app-web/src/server/local-graphql.ts` | GraphQL resolver (IndexedDB-backed) |
| `app-web/src/server/local-db.ts` | IndexedDB persistence layer |
| `app-web/src/server/local-access.ts` | **The** Community permission check: who is asking (account, app, `hc_` token) and which homes and changes they get. GraphQL, REST, MCP and WS all go through it; a new action or operation must be classified there |
| `app-web/src/server/local-auth.ts` | Local authentication (PBKDF2 + JWT) |
| `app-web/src/server/local-rest.ts` | REST API endpoints |
| `app-web/src/server/local-mcp.ts` | MCP endpoint (tool defs for both automation engines) |
| `app-web/src/server/local-automations.ts` | HomeKit-native automation MCP handlers |
| `app-web/src/server/local-hc-automations.ts` | Homecast-engine automation + virtual accessory MCP handlers |
| `app-web/src/server/local-broadcast.ts` | Event broadcasting to clients |
| `app-web/src/relay/local-handler.ts` | HomeKit action execution |
| `app-web/src/lib/config.ts` | Mode detection (Community vs Cloud) |
| `app-web/src/contexts/HistoryContext.tsx` | **The** Analytics gate — every affordance reads it. `HistoryProvider` (signed in, polls per home) and `SharedHistoryProvider` (`/s/:hash`, one flag, no query) |
| `app-web/src/components/home-analytics/AnalyticsContent.tsx` | The whole Analytics surface. Never fetches relay data — accessories arrive as props |
| `homecast-cloud/server/homecast/sharing/scope.py` | What a share link expands to, resolved once and cached (cloud) |
| `app-web/src/pages/SharedEntityPage.tsx` | A share link's page: the gate (loading, passcode, each failure), then the real `Dashboard` on the share |
| `app-web/src/share/mode.ts` | `isShare` — decided for the whole document before the app starts |
| `app-web/src/share/household.ts` | What a link grants, laid out as the one home the dashboard draws — pure, unit-tested |
| `app-web/src/share/backend.ts` | What the dashboard is told on a share link: GraphQL by name, relay requests by action |
| `app-web/src/share/ShareSession.tsx` | The share's session context, and the **Shared** label and status dot that read it |
| `app-web/src/server/local-mode.ts` | Local Mode policy — pure, unit-tested (when to serve HomeKit from this device) |
| `app-web/src/server/local-mode-controller.ts` | Local Mode runtime: tick, write publisher, observation keep-alive |
| `app-web/src/server/local-identity.ts` | This device's live HomeKit UUIDs ↔ the account's stable hc_ids |
| `app-web/src/components/layout/LocalModeBadge.tsx` | The "Local Mode" badge (left of the search icon) |
| `app-web/src/pages/MQTTBrowser.tsx` | MQTT browser page (`/mqtt` and `mqtt.homecast.cloud`; `?mock=1` dev mode) |
| `app-web/src/pages/mqtt-browser/widget-adapter.ts` | MQTT payload ↔ synthetic HomeKitAccessory (drives the real widgets in the browser) |
| `app-web/src/pages/mqtt-browser/topic-tree.ts` | Pure tree builder, home headers, search (`filterTopics`, `expandAll`) + slug→topic resolution (unit-tested) |
| `app-web/src/pages/mqtt-browser/TreePane.tsx` | The topic table: home/room/group headers and `TreeRow.tsx` rows on one shared grid (`ROW_GRID`) |
| `app-web/src/pages/mqtt-browser/InspectorPanel.tsx` | Selected-topic inspector (widget, publish editor, publishes to this topic; pane/sheet variants) |
| `app-web/src/pages/mqtt-browser/SessionPanel.tsx` | What the inspector shows with nothing selected: connection, homes, the full publish log |
| `app-web/src/pages/mqtt-browser/HomePanel.tsx` | A home in the inspector: MQTT on/off, relay standing, topic and room counts |
| `app-web/src/pages/mqtt-browser/StatusBar.tsx` | Bottom bar: broker, client id, messages, rate, uptime |
| `app-web/src/components/settings/SettingsDialog.tsx` | The Settings shell: which page is showing, the desktop menu (the open home's pages under its name), the phone's index and push stack. See **Settings** below |
| `app-web/src/lib/settings-nav.ts` | Pure catalog of Settings pages, their groups and gates, where old links land, and the search entries (unit-tested) |
| `app-web/src/components/settings/kit.tsx` | What every Settings page is built from (page header, group, row, switch row, fact, segmented control) and the layout context pages navigate through |
| `app-web/src/lib/settings-tones.ts` | The colours of Settings' icon tiles on a phone; a page's colour is written once, here and in the two catalogs |
| `app-web/src/lib/connected-apps.ts` | What an app or a token may reach, in words, from its per-home roles; short dates and displayed addresses (pure, unit-tested) |
| `app-web/src/components/settings/HomesSection.tsx` | Settings → Homes: the setup card, a row per home (status, how it connects, who has it), homes shared with you. **Add a home** opens `AddHomeChooser` — the three ways in; only the cloud relay's has a setup |
| `app-web/src/lib/homes-list.ts` | Pure join of homes and cloud-relay enrolments, and the three setup steps (unit-tested) |
| `app-web/src/components/settings/HomeDetailView.tsx` | One home's settings: the live-home poll, and a router over the home's **pages** (Overview, Sharing, one per feature). With no page asked for (a phone) it draws the home's menu |
| `app-web/src/components/settings/home/HomeMenu.tsx` | A home's menu as a page, for a phone: a row per page, each saying how things stand |
| `app-web/src/components/settings/home/useHomePages.ts` | The pages one home has. The menu and the page both ask here, so a row always has a page behind it |
| `app-web/src/components/settings/home/` | The parts of a home's pages (overview, the notifications switch, cameras, Apple Home, MQTT, the setup card, cloud-relay removal) |
| `app-web/src/lib/home-settings-sections.ts` | Pure catalog + gates for what a home has, and `homeSettingsPages` / `resolveHomePage` for its pages (unit-tested) |
| `app-web/src/components/settings/HelpSection.tsx` | Settings → Help & About: tutorial and setup replays, version and legal, then Developer Mode. What was left of Advanced |
| `app-web/src/lib/apple-home/shown.ts` | How a tile or virtual accessory is named in a home's Apple Home list: from the accessory it reads, never by taking its saved name apart (pure, unit-tested) |
| `app-web/src/components/settings/ShareLinks.tsx` | A home's share links, under its People on its Sharing page; collection links (they span homes) on Account |
| `app-web/src/lib/home-connection-words.ts` | A home's Connection card in plain words ("Connected through Your Mac · Online", "Can add and edit accessories") — "relay" is said only on the relay page |
| `app-web/src/components/settings/IntegrationsSection.tsx` | Settings → Connected apps (id `integrations`): connected apps always; endpoints, access tokens and webhooks with Developer Mode |
| `app-web/src/components/home-members/` | A home's members list (`HomeMembers`) and its data hook (`useHomeMembers`) — the same component in Settings → Homes → *home* and in the Share dialog |
| `app-web/src/lib/home-members.ts` | Pure member rows + the one-line summary on the homes list (unit-tested) |
| `app-web/src/lib/create-options.ts` | Pure catalog for the top-right menu's Create chooser (unit-tested) |
| `app-web/src/lib/setup-options.ts` | The welcome screen's question: answers, wording and order for every account variant (pure, unit-tested). Read by both `OnboardingOverlay` and the empty dashboard's `SetupState` |
| `app-web/src/lib/marketing-routes.ts` | Which paths are the website, not the app — pure, unit-tested (collapsed to the dashboard inside the native shell) |
| `app-web/src/lib/swipe.ts` | Left-menu swipe decisions — axis lock, travel/flick thresholds, what yields to a scroller (pure, unit-tested) |
| `app-web/src/hooks/useDrawerSwipe.ts` | The listeners: `useEdgeSwipeOpen` (edge → open, scoped to its dialog) and `useSwipeToClose` (wired into every `side="left"` sheet) |
| `app-web/src/components/scenes/ScenesSection.tsx` | `useSceneCards`: both kinds of scene card, run state, and every scene dialog |
| `app-web/src/components/scenes/SceneTile.tsx` | The one tile both kinds are drawn with — the press layer, the corner control, the lit state |
| `app-web/src/components/scenes/SceneCard.tsx` | One Apple Home scene: a press runs it |
| `app-web/src/components/actions/ActionCard.tsx` | One Homecast scene (derived, not authored): a button, or a switch that opens a panel |
| `app-web/src/components/scenes/scene-state.ts` | Pure: whether the home matches a scene, its summary, default icon, snapshot, what can join one (unit-tested) |
| `app-web/src/lib/scene-style.ts` | Pure: a scene's stored icon and colour over its default (unit-tested) |
| `app-web/src/components/scenes/SceneDetailsDialog.tsx` | The details sheet a press on a scene tile opens, for either kind |
| `app-web/src/components/scenes/AddSceneDialog.tsx` | Add a scene: make your own, Homecast's catalogue, hidden scenes; the one-time introduction card |
| `app-web/src/components/actions/catalogue-copy.ts` | What each Homecast scene is called and says about itself |
| `app-web/src/components/actions/useHomeActionRunner.ts` | Shortcut run state: what's running, how far, which way |
| `app-web/src/lib/home-cards.ts` | Pure ordering for the merged grid — prefixed keys, unknown keys skipped (unit-tested) |
| `app-web/src/lib/summary-sections.ts` | Pure catalog + visibility for the summary row and both scene kinds (unit-tested) |

### Scenes: two kinds, one tile

There are two kinds of scene and they share a grid. An **Apple Home scene** is
authored and saved in Apple Home. A **Homecast scene** (`action` in the code) is
derived from what the home contains — All lights, Lock up, Everything off — and
is never saved anywhere: `deriveHomeActions` in `actions/catalog.ts` rebuilds it
from the accessory list.

Both are drawn by `SceneTile`, on `WidgetWrapper`, the glass an accessory tile
stands on. The rule the tile enforces:

**The tile explains. The button in its corner acts.**

| Scene | A press on the tile | The corner |
|---|---|---|
| Apple Home scene | opens the details sheet (Edit is one step further in) | a play button that runs it |
| One-way Homecast scene (Lock up) | opens the details sheet | a play button that runs it |
| Two-way Homecast scene (All lights) | opens the group panel; **About** is a pill at its foot | a switch |

The play button is there **only while a run is possible**: not while the scene
is running, while the layout is being arranged, when there is nothing left to
do ("All locked"), or for a view-only member. The tile still opens in all of
those but editing, which is when the "why can't I run this?" question comes up.
A pinned tab has no sheet to open, so there the whole row runs too.

It has been both other ways. The tile used to open the editor, with a 24px play
arrow as the only way to run; then for a day the whole tile ran the scene and
three dots opened the details — which made a tile that runs look exactly like
one that does not, and made running, the press that sets several accessories
at once, the easy one to make by accident (Rob, 2026-12-02).

**The tile's press target is a layer under its content, beside the corner
control, not a wrapper round it.** A button inside a button is presentational to
a screen reader, and `aria-disabled` reaches every focusable descendant. Tests
reach the body through `[data-scene-press]` (labelled "*name* details") and the
play button through `[data-scene-play]` ("Run *name*"); `data-testid="scene-…"` /
`"action-…"` is the tile.

**"On" is derived, not stored.** `sceneMatch` (`scene-state.ts`) compares a
scene's target values with the accessories' current ones, and a scene the home
matches is lit exactly like a lamp that is on. A one-way Homecast scene with
nothing left to do is lit too — it used to be drawn at half strength, which read
as broken.

`scene.execute` returns only `{success, sceneId}`, and HomeKit fires no observer
for writes the relay made itself, so nothing tells the client what a scene
changed. After a successful run `useSceneCards` writes the scene's own targets
into this client's Apollo cache (`updateCharacteristicInCache`); other clients
catch up when they next refresh. For the same reason a failure can only say
**Did not run** — there are no per-accessory results to show.

**A scene's default icon comes from structure, never its name**:
`defaultSceneStyle` reads `actionSetType` (Wake Up, Sleep, Home Departure…) or,
failing that, the one kind of accessory the scene sets. What someone picks
instead is stored per home.

| `HomeLayoutData` key | Holds |
|---|---|
| `sceneStyles` | Chosen icon and colour per scene id; only the pieces that differ from the default |
| `actionExclusions` | Accessories left out of a Homecast scene, per scene id |
| `scenesIntroDismissed` | The one-time introduction card was put away — the card is gone, the key is no longer read |

`HomeLayoutData` is declared twice — `hooks/useEntityLayout.ts` and
`lib/graphql/types.ts` — and a new key goes in both. `updateLayout` computes
from the layout it captured, so two writes in one tick clobber each other: the
editor saves icon and placement in **one** write.

**Scene copy is counts and names; explanations are behind ⓘ** — the rule
Settings follows (`InfoButton`, `settings/kit.tsx`). A details sheet's "what
it does" is an ⓘ beside its title; a catalogue row is a count ("5 lights"),
or what the home would need ("Needs a thermostat").

**Add a scene** is one sheet, opened by the plus on the Scenes heading, the
Create chooser's Scene, and the tile an empty Scenes shelf leaves behind. It
offers New scene, *From how the home is now* (`snapshotActions`: what is on,
with its brightness), Homecast's catalogue with a switch each, and any hidden
Apple Home scenes with a way back. **Settings → Homes → *home* → Home Screen →
Choose scenes** opens the same catalogue; it is a door to that list, not a
second one. Hiding from a tile raises a toast with Undo.

Things that are load-bearing:

- **A virtual accessory cannot join an Apple Home scene** (`canJoinScene`, by
  its `isVirtual` flag). It has no characteristic in Apple Home to write to, so
  the editor's picker and the snapshot both leave it out.
- **Nothing in the Scenes shelf leaves the layout when Edit Layout starts.**
  The introduction card stays with its buttons off and the heading's plus stays
  in place, invisible — the mode begins on the press that starts a drag, and
  anything removed then moves every drop target under the finger.
- **A share link gets none of the managing affordances** (`canManageScenes` in
  `Dashboard`): no plus, no introduction, no layout writes.
- A group reports its size as "5 accessories" (`ServiceGroupWidget`), not
  devices.

### Room scenes, status, and Automations

The dashboard places scenes directly in the device grids. A scene targeting one
known room appears in that room; multi-room scenes, roomless targets, and incomplete
or unknown targets appear in the home’s **Scenes** row.

The home has two sections of its own before the rooms. **Scenes** (`SCENES_ROW`, stored
as `scenes`) holds what you run — Apple Home scenes and the one-way Homecast scenes —
drawn as buttons (`SceneTile`'s `pill`). A press opens the scene's details and ▶ runs
it — the full tiles' rule, kept by Rob on 2026-12-03 (`SCENE_PRESS_RUNS = false` in
`components/scenes/scene-press.ts`). **Whole home** (`HOME_LEVEL_ROOM`, stored as
`home-level`) holds the two-way Homecast scenes (All lights, All fans — switches, not
runs) and accessories with no room. They were one shelf headed Scenes with four kinds
of card in it. The Scenes row's order falls back to the one saved under `home-level`,
where scene cards were arranged before the split. There is no intro card and no
catalogue in Add a scene any more; hiding a Homecast scene is Edit's job, and the old
per-home switch for the whole kind (`hiddenSummarySections: ['actions']`) is not read.

`app-web/src/lib/scene-rooms.ts` resolves the targets (arrays from Community,
JSON from Cloud) and matches UUIDs case-insensitively. A scene's **Show in** selector
writes `HomeLayoutData.sceneRooms`: absent means automatic, `null` means the home’s Scenes section,
and a room ID overrides placement. This changes presentation only. A deleted room
falls back to the home’s Scenes section, keeping its scenes reachable.

`useSceneCards` in `ScenesSection.tsx` supplies the cards, execution state, and dialogs.
Dashboard uses it above its own LayoutEditProvider, so it passes `layoutEditState`
explicitly; hidden cards are revealed only after a lift ends. The existing
ScenesSection wrapper remains for standalone consumers.

Whole-home and ungrouped orders live in `HomeLayoutData.dashboardItemOrder`,
keeping them separate for each home. Like a room's `itemOrder`, they are read
**from the Apollo cache, re-rendered in the drop's own turn** (`itemOrderVersion`),
not from the home layout query: dnd-kit measures the dropped tile to aim its
landing animation before a query hears about the cache write, and reading the
query flew every drop on the home shelf back to where it began
(`screenshots/home-shelf-drop.spec.ts`). `SceneGridSizing` measures natural content
to give visible scene cards one shared height while keeping their full names.

Room `itemOrder` now mixes accessory IDs, `group-<id>`, `action:<id>`, and
`scene:<uuid>`. The old home `sceneCardOrder` remains the fallback order for scenes
that have not been arranged in their room. Visible reorders retain absent IDs so
hidden or offline cards keep their places. Dragging a scene between rooms points
to its Show in selector; it never rewrites HomeKit targets.

Status is a wrapping row beneath the heading, with tap/hover details and the
existing Analytics gate: **readings, then only what needs you.** Temperature,
humidity and motion-while-there-is-some are in the page's ink; unlocked or
jammed locks, open doors and windows, and low batteries are amber, in the same
icon-and-text style. Good news ("All closed", "Locked", "No motion") is not
said, and there is no row-level chart button — each reading's panel has its
own, and Analytics is in ⋯. Whether it shows is an **app-wide** Display
setting (`showHomeStatus`, per device like the other display prefs), not a
per-home one. Automations is a **page of the home** (`?view=automations`),
opened from **Automations in the top-right ⋯ menu** — the general section, so a
room's ⋯ reaches it too. It holds both engines, ordering, and hide/unhide
controls. It was a dialog behind ⋯, then a row among the rooms in the left menu
and the phone's heading menu, where it read as one more room. A **share link**
keeps that row (`automationsAmongRooms`): its capsule has no ⋯ menu, so the row
is a link holder's only route. The tutorial and Agent's pointing ring the ⋯
item (`automations-menu-item`).

The top-right menu has one **Create**, which opens a chooser for an automation,
a scene, a collection or a virtual accessory (`lib/create-options.ts`). It
replaced separate Create Scene, Add Room Group and Add Accessory items there.

**Quiet unless something needs you** (homecast-web#355). The same rule runs
through the rest of the page:

- **No status dot while all is well.** `StatusBadge` draws nothing until it has
  words ("Offline", "Standing in"); the iOS native bar gets `statusColor: null`.
  Its card is **⋯ → Connection** (`ConnectionDialog`) on every home and room
  page. A share link keeps its always-present `ShareStatusDot`: it has no ⋯.
- **Lit means something is on.** A one-way scene in effect — Apple Home's or a
  Homecast one like "Everything off" — stays a dark tile ("In effect", "All
  off"); a two-way one (All lights) lights while anything in it is on.
- **A lock says what it will do.** A Lock / Unlock button, not a switch; the
  circle (`iconNeedsYou`, full strength) and "Unlocked" are amber, the tile is
  never lit, the battery shows only when low.
- **One control style in the header.** ☰ sits on the capsule's plate (the glass
  on a `p-[2px]` wrapper — both glass classes on one button lose the fill to
  `!bg-transparent`), the chevron after a name is a bare glyph, and there is no
  + beside Scenes (⋯ → Create → Scene). The iOS native bar still draws a disc
  chevron until the Swift side follows.
- **The page title is laid out the same on every device** (homecast-web#357):
  the path — the home — small on its own line and a plain link back, the
  page's name large beneath (34px on a phone, 30px on a desktop). There is one
  ⌄ on the line, after the page you are on, and only where it opens the
  switcher (`pageNameIsSwitcher`: a phone, or a desktop with the left menu
  hidden). A desktop with the menu hidden also gets ‹ in the ☰ capsule
  (`desktop-back`) on a room or Automations page, where the phone has its ‹.
  There is no "/" anywhere; the home's ⌄ beside a › was #356's mistake.

**There is one kind of group you make: a Collection, and it can hold whole rooms**
as well as single accessories, from any home (`lib/collection-items.ts`). A room
item follows what is in the room — resolved at render time, never copied — and the
cloud expands it in a collection share (`public_entity_accessories`). Room Groups
and groups inside collections are gone (no non-admin account had either); old
`room_group`/`collection_group` share links show "No Longer Available", and the
server refuses to create them.

**The left menu is for getting around; ⋯ is where you act on the page you are
on.** A home or room row's right-click menu offers only **Hide** (and **Remove**
for a home nothing serves any more); a collection row has no menu. Share,
Analytics, Background, Rename, Delete and Add Rooms & Accessories are in ⋯ once the
page is open. The room's name on the page is the switcher wherever the left
menu is not there to do it — a phone, or a desktop with the menu hidden — and
plain words otherwise (`pageTitle`), with no actions under it.
**Sign Out** is in Settings → Account only.

**Hide means hidden everywhere** — left menu, home view, the room's own view, a
share link. Rooms used to have three hides (menu only, home
only, both) and accessories two (home view, room view); `lib/room-visibility.ts`
and `lib/accessory-visibility.ts` now read the **union** of every list a layout
may carry (`hiddenRoomsOf`, `hiddenAccessoriesOf`) — that read is the migration —
and a toggle writes the same list to all of them, because a Community Mac on an
older bundled build, and the cloud's `homes_extras.apply_hidden`, read the
per-surface keys.

A tile's right-click menu is headed by the tile's name and where it is, then
lists actions. The readout of raw characteristic values that used to open it
shows only with **Developer Mode** on, which reaches the tiles through
`contexts/DeveloperModeContext.tsx` (off by default, so the MQTT browser gets
the plain menu).

The left menu has **no "Collections" heading until the account has a
collection**; the first is made from Create (`CollectionList`'s `showWhenEmpty`
keeps the heading up for the tour's step). **Settings → Appearance** is two groups: how text and tiles are sized
(Text size, Compact tiles, Tab bar on a phone, Full width in a browser window),
then **Home screen** (Group by room, Show counts, Home status, Hide info-only
accessories, Room pictures). For a week (web#351) six of those were not
offered and `getDeviceSettings` overrode them with their defaults; it reads
what was stored again. The layout picker and icon style were retired before
that and are still not offered — their props survive, their other looks have
not been kept up.

A relay that is connected but has no homes gets its own page ("Your relay has
no homes yet", with Check again and Set up a different way). Do not gate an
empty state on `filteredRooms.length === 0` for a whole-home page: the
home-level section is always in that list, so it is never empty there.

### The left menu can be hidden, on a desktop

A ☰ at the top of the menu hides it completely and the same ☰ at the left of
the header brings it back. The choice is **per device** (`localStorage`, via
`lib/left-menu-preference.ts`), not synced. While it is hidden the page's name
is the home and room switcher, the way it is on a phone (`showWebHomeMenu`).

`leftMenuIsHidden` decides whether the preference applies, and the rule is
"only where there is a way back": never on a phone-width screen (the menu is a
drawer there), never under the iOS native bar (the header button is not on
screen), never while the tour runs (it points at rows in the menu).

### Agent's window, docked

Where the window has room, Agent is a column beside the page. The column
**starts under the header's buttons**, which do not move when it opens
(`rightInset` is only used under the iOS native bar now, where the old
top-aligned column remains), and the page narrows to make room for it.

**The window in the column is the ⋯ menu's material, and opens like the menu**
(`.agent-window` in `index.css`, beside `.menu-native`). It shares the menu's
fill, glass, rim, shadow and continuous corners, light and dark, and its
reduced-motion and reduced-transparency fallbacks — but none of the menu's
layout (250px, padding, 17pt type). It plays the menu's own keyframes,
`mn-open` and `mn-close`, growing out of the Agent button: the dashboard
measures the button against the column (`agentMorph`) and hands over
`--mn-sx0`/`--mn-sy0`/`--mn-r0x`/`--mn-r0y` and an origin chosen so the first
frame's outline *is* the button. The close is played on the window itself,
kept for its 260ms (`agentClosing`) before the column lets go of its width.

- The window element is **always in the tree** — `display: contents` while
  closed or drawn as a phone's sheet — so the Agent host is never remounted;
  it holds the conversation and asks whether Agent exists.
- `AgentHost` is told `glass={!agentDocked}`: docked, the page draws the glass.
- The column is lifted to `z-[10000]` while attached, level with the page's top
  scrim and after it in the document, or the window's top is washed twice.

Until 2026-12-02 the window was joined to the button by a tab drawn as one
clipped piece of glass, with a slot masked out of the header capsule
(`agentGlassPath`, `.agent-capsule-glass`). Asked for the menu's look and
motion instead, the tab and the slot went. `agentGlassPath` is still in
`lib/agent-launch.ts` with its tests, unused.

**Opening Agent does not resize the tiles.** The tile grid fills whatever width
it has (`repeat(auto-fill, minmax(180px, 1fr))`), so a column of arbitrary
width beside it changes how many fit and stretches the rest. `openAgent`
measures the grid first and `agentColumnWidthFor` sizes the column to **whole
tile-columns**, which leaves every remaining tile the width it was. Every way
of opening Agent must go through `openAgent`, or there is nothing measured and
the column falls back to the fixed widths (`agentPaneIsRoomy` picks which).

| File | Purpose |
|------|---------|
| `app-web/src/lib/left-menu-preference.ts` | The per-device hide preference and when it applies (pure, unit-tested) |
| `app-web/src/lib/agent-launch.ts` | Agent's column widths: `agentColumnWidthFor`, `agentPaneIsRoomy` (pure, unit-tested) |
| `app-web/src/index.css` | `.agent-window` — the menu's material and keyframes, for Agent's window |

Visibility remains stored as hidden lists, so missing means shown:

| Flag | Hides |
|------|-------|
| `hiddenSummarySections: ['actions']` | Derived Homecast scene cards |
| `hiddenActions` / `hiddenScenes` | Individual cards |
| `hiddenAutomations` | Individual automation cards |

Apple Home scenes have **no** section switch — the user made them, so they show
unless hidden one by one. Old `scenes` and `status` entries in
`hiddenSummarySections` are left in the blob and no longer read.

Keep `actions` and the legacy `scenes`, `status` and `automations` values in
`SUMMARY_SECTION_ORDER`: normalising a write must not silently discard old
settings. The old Automations section switch no longer controls access to its
menu. There is no Homecast-scenes switch in Settings any more. Individual cards are revealed through
**Edit** (⋯, every device), then unhidden on the card.
`hiddenScenes` must not be normalised against the currently fetched scene list:
that list can be empty while the relay is offline.

### The dashboard's two menus are the system's, drawn on the web

The home's name and the header's ⋯ open real `UIMenu`s in the iOS app
(`NativeHeaderBar.swift`) and Radix dropdowns everywhere else. `native` on
`DropdownMenuContent` makes the web's the same object. **Every number in
`.menu-native` (`index.css`) was measured off the system menu** in the iOS 26.5
simulator — accessibility frames, pixel traces, a 60fps recording — and the
comment above each rule says what was measured. Do not tune them by eye;
re-measure. The method that worked: a throwaway app that builds the two menus
exactly as `buildTitleMenu` / `buildMenu` do, shown over test images (a grey
ramp, colour bars, hard edges, photographs, a screenshot of the dashboard), with
the web menu rendered over the same image at the same place.

| Part | What iOS does, and so what this does |
|------|--------------------------------------|
| Columns | Icons centred 40pt in, labels at 64pt. A tick gets its own 15pt column **only in a menu that has a ticked row** — `:has()` decides, written as the exception so a browser without it keeps the column |
| Homes | A row of cells side by side (`data-menu-row`), the current one on a filled cell and never ticked. Three across at most (`HOMES_PER_MENU_ROW`); a fourth is an ordinary row straight after, no hairline between |
| Glass | ~27% of the backdrop comes through, lightly blurred, colour pushed up: a 73% fill over `blur(10px) saturate()`. Lighter over a bright wallpaper, near-black over a dark one — that is the glass, not a bug |
| Open / close | **The control becomes the menu.** The first frame is the control's own outline, the control is hidden while the menu is up (`data-menu-morphed`), and the menu overshoots its size by ~5% before settling at 420ms. Closing shrinks back onto the control in 260ms, on a copy (below) |
| Rows | The row under a finger, pointer or keyboard is a capsule 10pt in from each side, not a bar. Under a press the **dark** glass also lights up around the finger |
| Refresh | An ordinary last row of the titled section, as `nativeMenu` appends it — not a button beside the title |

`cover` picks how the menu sits on its control: `"bar"` for a button on a plate
(mark the plate `data-menu-source`; the whole capsule is replaced, not just ⋯),
`"text"` for a heading that is its own trigger (the menu's corner lands on the
words' corner; the call site says how far inside the trigger's box they start).
The component measures the control and hands the stylesheet `--mn-sx0`,
`--mn-sy0`, `--mn-r0x`, `--mn-r0y` and `--mn-fill0`; the keyframes are progress
from those to the menu, so nothing about the morph is hard-coded to one button.

Traps, each of which cost a wrong turn:

- **A covering menu opens under the pointer**, and Radix chooses an item on a
  pointer-up it did not see go down. With a mouse, the click that opened the
  home menu chose a home. `handlePointerUpCapture` drops a release that comes at
  once, where the press was. The spec proves it fails without the guard — but
  only when the click is *held* ~150ms as a hand holds one; an instant
  down-and-up lands before the menu is positioned and proves nothing.
- **The close plays on a copy, and that is load-bearing.** While a menu is
  mounted it is one of Radix's layers. Played on the menu itself, the 260ms
  close let the menu outlive a dialog opened from one of its rows, and that
  order leaves `pointer-events: none` on the body for good — choose Settings,
  dismiss it within a few frames, and nothing on the page can be clicked. So
  the closed state carries no animation (Radix unmounts at once) and
  `prepareClose` shrinks an inert clone instead. The clone is only shown once
  the commit confirms the menu left: Radix re-attaches a composed ref while the
  menu is still open, so **a ref going null is not an unmount**.
- **Measure the trigger at rest.** `beginMorph` runs mid-press, when the button
  is drawn slightly smaller; its painted box put the menu two thirds of a point
  off its capsule. It uses the layout size about the painted centre.
- **Do not put `brightness()` or `contrast()` in the backdrop filter.** The
  system darkens before it saturates, and that order needs one of them — but
  with a blur in the same chain Chromium fades the backdrop out along the
  menu's right and bottom edges. The fill does the tone curve instead, at the
  cost of pure primaries behind the menu greying slightly.
- **Captures over plain black and white say nothing about glass.** They fix the
  fill at two points and leave its opacity free; the first version was 80%
  opaque with a 30pt blur and matched both. Measure over content.
- **Liquid Glass picks dark or light from what is behind it** at the extremes
  (a dark-mode menu over a mostly white page goes light). The web picks from
  `isDarkBackground`, which `NativeHeaderBar` also follows, so they agree in
  ordinary use.
- **Playwright's emulated device scale snaps boxes and text to whole CSS
  pixels**, so a third of a point cannot be checked in a screenshot there.
  Trust `getBoundingClientRect` for those; the pixels are right on a real 3×
  screen.
- **iOS caps a menu at 520pt and scrolls the rest.** Applied under
  `(pointer: coarse)` only: with a mouse a hidden scroll is easy to miss.

Left out on purpose: the lens bend along the rim, the liquid outline mid-morph,
and Apple's own symbols (the web draws its icon set; positions, sizes and stroke
weight match, shapes do not).

| File | Purpose |
|------|---------|
| `app-web/src/components/ui/dropdown-menu.tsx` | `native`, `cover`, `beginMorph`, `prepareClose`, the opening-click guard, the press glow's position |
| `app-web/src/index.css` (`.menu-native`) | Every measurement, with what it was measured from |
| `app-web/src/components/shared/HouseFilled.tsx` | The current home's icon in the row of homes |
| `app-web/screenshots/native-style-menus.spec.ts` | The layout, the placement, the capsule highlight and the mouse guard, on phone and desktop |

## The blog

`homecast.cloud/blog/` lives in the web app: posts are markdown in
`app-web/content/blog/`, images in `app-web/public/blog/<slug>/`. The build
prerenders each post to `dist/blog/<slug>/index.html` (title, Open Graph,
article body), plus `sitemap.xml` and `blog/feed.xml` — see
`src/lib/blog/prerender.ts`. Firebase answers a directory's `index.html` only
at the slashed URL, so `/blog/<slug>/` is canonical everywhere.

A guide's code is tested from the published text: every
`<!-- snippet: name -->` block runs in `src/lib/blog/__tests__/snippets.test.ts`
against recorded API responses. App screenshots come from the mock home
(`screenshots/blog.spec.ts`), never a real one.

## A share link is the app

A share link (`/s/{hash}`) shows the same `Dashboard` a signed-in customer has — the
wallpaper, the left menu, the title and status row, the compact tiles and their expanded
panels — drawn by the same components, on what the link grants. It used to be six
`Shared*View` components on a layout of their own, which drifted from the app a little
further with every change to the app. They are gone.

The only thing that says "this is someone else's home" is the label in the header
capsule, where a signed-in dashboard has search and its ⋯ menu: **Shared · Can control**
or **Shared · View only**. It opens a card with the name, the access level, the
accessory count and whether the page is live. A view-only link that a passcode can
upgrade carries **Unlock** beside the label, never inside the card.

**Share mode is decided before the app starts**, the way demo mode is (see *The home
page is the app*). An inline script in `index.html` acts only at `/s/{hash}`: it gives
the document a `localStorage` of its own, because the dashboard keeps the selected home
and a copy of the home itself there, and a link opened in a browser that is also signed
in must neither read that session nor leave someone else's home in it. `isShare`
(`app-web/src/share/mode.ts`) is true only if that storage took; otherwise the page says
it cannot open here. `sessionStorage` is left real — the boot-recovery guard has to
survive a reload — and three keys that belong to the browser rather than an account
(`cookie-consent` and the two relay WebSocket hints) pass through.

Three seams answer what the dashboard asks:

| Seam | Answers | From |
|------|---------|------|
| `shareLink`, second in the Apollo chain | every GraphQL operation except the public ones | `app-web/src/share/backend.ts` |
| `ShareWebSocket`, chosen in `app-web/src/server/websocket.ts` | relay requests and broadcasts | `app-web/src/share/backend.ts` |
| `useSharedWebSocket`, run by the page | the share's real socket (`/ws/shared`) | the server; forwarded as broadcasts |

**Only the public share operations reach the server** — `publicEntity`,
`publicEntityAccessories`, the two `publicEntitySet…` mutations, the two public
history queries and the two public automation queries — and they carry the hash and
passcode, never a token. Everything else is
answered from the share or refused with `SHARE_ONLY`; a layout or setting the dashboard
writes is kept for the visit and never sent. `share/__tests__/backend.test.ts` holds
`PUBLIC_OPERATIONS` to exactly the documents that select only `publicEntity…` fields, so
a new public operation fails there until it is listed.

**Every kind of share becomes one home** (`share/household.ts`), so one code path draws
all seven:

| Link to | Drawn as |
|---|---|
| a home | that home, with the owner's room order, hidden items and wallpaper |
| a room, an accessory, an accessory group | a home with one room |
| a collection | a home whose rooms are the collection's rooms; single accessories sit on the home itself |
| a room group or collection group (old links only) | "No Longer Available" |

Layouts are stored against the id the owner's account knows a room by, while accessories
name it by whatever the relay answered with, so `household.ts` re-keys them
(case- and dash-insensitively) — otherwise the owner's order and hidden items are
silently dropped.

### What a link holder does not get, and where each is switched off

| Not offered | Switched off in |
|---|---|
| Search, the ⋯ menu, Settings, Agent | `Dashboard.tsx` — the capsule renders `ShareHeaderLabel` instead |
| Automations, on anything narrower than a whole home | `Dashboard.tsx` — `automationsOffered` gates the row, the menu item and `?view=automations` |
| Creating, editing, switching or arranging an automation | `AutomationsSection`'s `readOnly` (passed down to the card and the detail dialog) |
| Scenes and the whole-home shortcuts | `household.ts` — added to the home layout's `hiddenSummarySections`, the way an owner hides them |
| Every right-click menu | `components/ui/context-menu.tsx` — the trigger is disabled, so a menu added later is covered too |
| Reordering and Edit Layout | `Dashboard.tsx` — the drag sensors are an empty set and the background hold is off |
| Share, hide, wallpaper under a room's name | `Dashboard.tsx` — `sharePageTitle` |
| Pinning | `Dashboard.tsx` — `PinnedTabsActions.enabled` |
| Collections, other homes, members | `backend.ts` answers each with nothing |

Scenes are not a styling choice: the server does not send them on a share, and running
one through a link would be a new permission. Adding them is a homecast-cloud change and
a decision about what "control" covers.

### Automations, on a link to a whole home

A link to a whole home has the home's Automations page, read-only; a narrower link has
none, because an automation reaches across every room and a room has no honest subset of
them. The share answers the page's own `GetAutomations` and `HcAutomations` from
`publicEntityAutomations` and `publicEntityHcAutomations` (homecast-cloud), so the section,
its cards and the Apple Home detail dialog are the app's.

**The server decides what a link is sent of an automation, not the page.** An Apple Home
automation's location trigger arrives without its latitude, longitude and radius — a link
is anonymous and forwardable, and must not say where the home is. A Homecast automation
arrives as its card only: name, on or off, and each trigger and action as its id and type
(`shared_hc_automation` in `api.py`). A webhook trigger's id is enough to fire it and HTTP
nodes carry URLs, headers and bodies, so none of that leaves; which is also why a Homecast
automation's card does not open on a link. Do not widen either answer to make a richer
page — add a field to the reduction and say why it is safe.

A link to one place (`shareIsOnePlace`: at most one room, and not a whole home — a home
always has its Automations page to go to) has no left menu and no switcher on its name,
and a room heading that only repeats the page's name is dropped.

### Rules that are load-bearing

- **Unlock remounts the dashboard, not the providers.** `AuthProvider` closes the
  connection 100ms after it unmounts — by which time a replacement has already seen it
  open and decided not to open another. Keying `WebSocketProvider` left every write
  failing with "your home isn't connected".
- **The connection dot is the share's.** `ServerWebSocket` is a stand-in that is always
  "connected"; `ShareStatusDot` reports `useSharedWebSocket`, and reads `unknown` until
  the socket has actually subscribed.
- **`isCommunity` is false on a share link's page, even on a relay.** A Community relay
  serves share links too, and the page must run the cloud code paths (no local login, no
  relay duties) while still talking to the relay that served it. `config.isCommunityHost`
  is "this origin is a relay"; `isCommunity` is that *and not a share*. Use the first for
  where requests go, the second for which behaviour runs.
- **No `HistoryProvider`.** `DashboardHistory` picks `SharedHistoryProvider` on a share;
  see below for why that is a second component and not a flag.

`screenshots/shared-page.spec.ts` runs every kind of link with **no account mocked at
all**, and fails if anything but a public operation is asked of the server, or if the
dashboard asks the share for something it has no answer to.

## Settings

Settings is one catalog read three ways. `lib/settings-nav.ts` lists the pages,
their groups and their gates; the desktop menu, the phone's index and search all
read it, so they cannot disagree about what exists or what it is called.

**Every page is in the menu. Nothing opens from inside another page.** For a
while it was the homes and four pages, with Plan inside Account and Agent,
Integrations and the relay page inside Advanced: a short menu, and four real
destinations nothing in it mentioned.

| Group | Pages |
|-------|-------|
| Homes (the only heading) | **Every home, always listed** with the dashboard's own status dot, then Add a home |
| — | Appearance, Notifications, Agent |
| — | Plan, Account |
| — | Connected apps, This Mac, Help & About |

It opens on the first home. Notifications, Agent and Plan are cloud-only; Plan
also needs the cloud package's pane to be built in. The relay page ("This Mac",
or "Relay" on a Community client) shows on a relay-capable Mac in Cloud and on
every device in Community. There is no Advanced: Developer Mode is the last
group on Help & About, and Open at Login is on This Mac (`startupOnRelayPage`),
falling back to Help & About on a Mac with no relay page.

### A home is a few pages, not one

A home's settings were one page of ten groups — two and a half screens on a
desktop, five on a phone. They are pages now: **Overview** (Connection, and
Remove), **Sharing** (People, then its share links), then one per feature
(Analytics, Cameras, Apple Home, Notifications, MQTT).

- `homeSettingsPages(sections, facts)` decides them. Two of the gates are the
  server's answer about that one home — Apple Home is offered for it, it has
  share links — so `useHomePages` reads them from the caches the pages
  themselves fill. **Never list a page that would render empty**: Apple Home
  draws nothing where it is not offered, and Sharing has nothing for a member
  who cannot see People when there are no links.
- A desktop lists **the open home's** pages under its name in the menu. Only
  the open one: every home's at once is the long list this replaced. The row
  that is showing is the one lit, not the home's name.
- A phone has no side menu, so a home opens on `HomeMenu`: the same pages as
  rows, each with a value ("Recording", "3 people · 2 links"). Back steps
  page → the home's menu → the index.
- The shell holds `homePage` beside `homeId`. `navigate('homes', { homeId,
  homePage })` goes to one; with no `homeId` it is the first home's (a search
  result is about "a home"). A page the home does not have resolves to its
  Overview (`resolveHomePage`).
- A feature's page is its rows in one card under the page's title, with no
  group heading repeating the title.

**A page is always the same three things**, from `components/settings/kit.tsx`:
a `SettingsPageHeader`, `SettingsGroup`s under plain headings, and rows inside
each group's card. Every page draws its own header. A group's `id` is its
anchor (`data-settings-group`) — search and links between pages scroll to it.

**Explanations live behind ⓘ, not on the page.** A page's `description`, a
group's `description` and a row's `info` render as a small info button beside
the title (`InfoButton` in the kit). What stays visible under a row is a few
words at most, or a value that changes — a status, a count, the chosen option.
The same rule now holds outside Settings — scenes, the Share dialog, people,
automations and the editor, Analytics, onboarding — with the same
`InfoButton`. It reads the z-index of the dialog it opens in and sits one above
it (`levelAbove`, measured on pointer-down because Radix copies the level onto
its positioning wrapper once); popovers are at 10020 and every dialog but
Settings' at 10050 or higher, so before that it opened unseen in any dialog.
Use `subtitle` on a page header for a fact about the thing the page is about
("Room in County Hall · 14 accessories"). Phones show a group's ⓘ but not a
page's, so anything a person must be able to find on a phone (Agent's "always
asks before…") goes on a group, not the page title. Live state — Local Mode's
status, a relay that is offline — stays in view.

**Pages reach the shell through context, not props.** `useSettingsLayout()`
gives `{ phone, navigate(tab, { anchor?, homeId? }) }`. On a phone the dialog's
own bar already carries the page's name and the way back, so the header drops
its title there. Do not thread navigation callbacks through page props.

**Add a home is a pop-up, not a page.** `navigate('homes', { add: true })`
opens the ways to add one over whatever is showing — from the menu, the phone's
index and search alike. The shell mounts `HomesSection` with `dialogsOnly` on
the first press; it does not change the selection.

**A connected app's row says what it reaches, not its scopes.** The six OAuth
scopes are granted to every app alike and are only advertised by the server;
what differs, and what the owner can change, is the per-home role (`view` /
`control`). `lib/connected-apps.ts` turns those into the row's two words
("Full access", "2 of 3 homes", "No homes") and is shared with access tokens.
An app opens as a page of its own — an `item` on the `integrations` page, as a
share link is on a home — where each home is one choice of Off / View /
Control, staged and saved together.

**For an app or a token, no list of homes and an empty one both mean no
homes.** Its sign-in carries `home_permissions or {}`, and only `None` — a
person's own session — is unrestricted. Three places once read "empty" as
"everything" and no longer do: the MQTT scope (`mqtt/auth.py`: a scope with no
homes is `SCOPED_TO_NOTHING`, never the empty string, which the broker reads as
unscoped; unresolvable homes and a failed lookup are the empty scope too), an
API token whose stored list cannot be read (`auth.py`), and a Community relay's
`GET /rest/state` (`homesAllowedBy`). The keys of a stored list are whichever of
a home's ids it was saved under, so resolve them through `oauth/reach.py`
(`homes_reached`), never against the `homes` table alone.

**A page's own items open as pages, never in a second sidebar.** A share link
opens from a home's Sharing page (or from Account, for a collection's) as a
page of its own. The shell holds which one is open (`item`, set through
`navigate(tab, { item: { key, title } })`), so a desktop draws a breadcrumb back
and keeps Sharing lit, and a phone's bar names the item and steps back to
Sharing.

**Two layouts.** A desktop gets the menu beside the page. A phone gets a
full-screen push stack — index → page, or index → a home's menu → one of its
pages → (a share link) — and the index rows carry a summary of what is behind
them. Both are seeded when the dialog opens, because `useIsMobile()` starts
undefined; guard the seed on it and a deep link lands on the index.

**Settings is drawn the way iOS draws its own**: a grey page, white cards with
no outline, and a colour tile for each page — at the head of each row on a
phone, and in the side menu on a desktop (`SettingsIconTile size="rail"`). The
surface is shared: `SettingsCard`, a group's heading and the row rule do not
branch on `phone`. Only structure does — a desktop has its menu, page headers
and breadcrumbs and keeps the page to a column; a phone has its index, heroes
and back bar.

- The colours are **token overrides scoped to the dialog** — `.settings-grouped`
  in `index.css`, a class on Settings' `DialogContent` in both layouts. Pages inside follow
  without knowing; a menu or dialog opened from Settings is portaled outside
  the sheet and keeps the app's own. The sheet's background must stay a plain
  `background-color`: iOS Safari colours its bars from it and
  `useSurfaceThemeColor` reads it.
- **There is no dark version, because the app has no dark mode**: nothing
  applies `.dark`, so that token block and every `dark:` utility are inert.
- A page's colour is written once: `SETTINGS_PAGE_TONE` and `HOME_PAGE_TONE`,
  over `lib/settings-tones.ts`. Rows that open a page are `SettingsNavRow`
  (tile, name, value, arrow); a row that is an action and not a page (Add a
  home) passes `action` and is written in the accent colour with no arrow.
- A row's dividing line starts at its words. The line is the card's
  (`divide-y`); the row covers it as far as the words (`INSET_RULE` in the
  kit), so it needs no knowledge of how wide the icon is.
- Whoever is signed in heads the index and opens Account. The card names the
  plan and **the plan itself is on the phone's Account page** — the cloud
  package's `PlanSummary` (name, price where one is being paid, What's
  included, Manage Subscription or the upgrade) — so neither Account nor Plan
  is a row of the index (`settingsPhoneIndex`). The Plan page behind "What's
  included" is told so (`summaryOnAccount`) and is then only what the plan
  includes; it steps back to Account. A cloud package from before the summary
  gets a plain row instead. With nobody to name, both are rows of the index. A
  desktop keeps Plan in the menu, with the plan's name beside it.
  Read the name through `useAccountName`, not the auth context: the context is
  not refreshed by a save.
- A home's menu is headed by the home itself, so the dialog's bar leaves the
  name to that card.
- The cloud package's pages (Plan, Agent, the relay page) are built from the
  same kit and take the look with it. A card given a tint of its own to stand
  apart from a white page is now grey on grey: leave cards white.

**Old page ids still resolve.** `advanced` and `app` land on Help & About,
`local-mode` on its Local Mode group, `api-access` and `webhooks` on Connected
apps, `display` on Appearance, `sharing` on the homes, and Community's `plan`
on Help & About → About (`resolveSettingsTab`). The ids the cloud package uses
(`plan`, `agent`, `self-hosted-relay`, `integrations`) have never changed.
`?settings=` values are typed by people and outlive builds; anything unknown
lands on the homes rather than on nothing.

**Search is a filter over on-screen names**, not an interpreter: each entry is a
setting's own name, its group and its page. There is deliberately no synonym
list. When a setting is added, renamed or moved, update `SETTINGS_SEARCH_ENTRIES`.
An entry for something a home has names its `homePage`, and picking it opens
the first home there.

Where things moved, for anyone following an old note:

| Was | Now |
|-----|-----|
| Advanced → Integrations, Agent, This Mac | The menu: Connected apps, Agent, This Mac |
| Account → Plan | The menu: Plan |
| Advanced → Developer Mode, Help, About, Local Mode | Help & About |
| Advanced → Open at Login | This Mac (Help & About where there is no relay page) |
| A home's one page: Connection, Remove | The home → Overview |
| A home's one page: People, Share links | The home → Sharing |
| A home's one page: Analytics, Cameras, Apple Home, Notifications, MQTT | A page each, under the home |
| Appearance → Automatic backgrounds | Appearance → Room pictures |
| Notifications → Test notification row, Recent notifications table | "Send a test" beside the title; a Recent row that opens the list |
| Account → Profile group, "This session", "Delete" group | Name and address at the top with Edit; Sign out row; Delete account link |
| All homes → Collection links | Account |
| Display → Smart Deals | Plan |

### The cloud panes are a second repo

Plan, Agent and the cloud Relay pane live in `@homecast/cloud` and are built
from the host's kit (`@/components/settings/kit`). The two repos deploy
separately, so each redesigned pane carries a static `settingsKit = true`. A
pane without it is an older package: the host draws that page's header itself,
and draws the Smart Deals switch under Plan, because the switch has left Display
and an older Plan pane has no row for it. The host no longer hands a pane a
`parent` to draw a breadcrumb back to: no page is inside another. **Ship the web half first** — the
cloud panes import files that only exist once it has.

## Analytics on a share link

A public share (`/s/{hash}`) can show Analytics for what it shares, but only if the
home's owner says so. Under **Analytics** in **Settings → Homes → *home* → Features for this home** sits a second switch,
**Analytics on shared links**, nested under the recording toggle and **off by default**.

The two flags are separate and **ANDed at read time** (`history_enabled AND
shared_analytics_enabled`). Turning recording off does not clear the sharing flag —
otherwise switching recording back on would silently re-publish.

**Home members are not governed by this.** `_find_home_with_access` grants them the
history the owner sees and always has; this is about anonymous link holders only.

### The gate is the context, not the absence of one

Before this existed, a shared page hid its analytics buttons **by accident**: `/s/:hash`
mounts outside `MainRoutes`, so no `HistoryProvider` was rendered, `useHistory()` fell
through to the module default and every predicate answered false. Nothing had decided it,
nothing tested it, and it was one hoisted provider away from leaking. It now mounts the
real `Dashboard`, which would have been exactly that hoist: `DashboardHistory` in
`Dashboard.tsx` chooses the provider, and on a share it is never `HistoryProvider`.

`SharedHistoryProvider` (same file, same context) now answers with a real flag from
`publicEntity.analyticsEnabled`. Every consumer — `WidgetCard`'s menu and expanded-panel
button, `ServiceGroupWidget`'s, `AreaSummary`'s status charts, `HistoryDialog`'s "Open in
Analytics" — is covered **without being touched**, and so is anything added later.

It is a second provider rather than a `mode` prop for one structural reason:
`HistoryProvider` polls `GET_HISTORY_STORAGE_STATS`, which is authenticated. On an
anonymous page that must not merely be skipped — it must be absent.

### The data path

`HistoryContextValue.transport` picks the documents. The whole Analytics surface fetches
in exactly **two** places — `useRecordedSeries` and `useMultiSeriesHistory` — so swapping
the transport there covers the entire screen with no component forks.

| Signed in | Share link |
|---|---|
| `historySeries` | `publicEntityHistorySeries` |
| `history` | `publicEntityHistory` |

Both public resolvers verify the share **on every call** (`verify_access_by_hash`, which
also re-evaluates the access schedule), re-check both flags, and test every
client-supplied accessory id against the share's scope. **A ref outside the scope is
refused, not skipped** — an empty answer is indistinguishable from "recorded nothing" and
would let a link holder enumerate a home by asking.

There is deliberately **no** public `exportHistory` (dumps the whole home, past the
share's scope), `purgeHistory` or `setHistorySeriesConfig` (administration; a share hash
is not an admin credential).

Scope resolution is not re-derived: `homecast/sharing/scope.py` calls
`public_entity_accessories` and reads the answer, because a room share, an accessory-group
share or a collection holding rooms can only be expanded **by the relay** — the server holds no
accessory→room map (`entity_identity.parent_hc_id` points at the *home*). The result is
cached per share (60s); a wide Analytics view is 100+ chunked queries and a relay round
trip each would be unusable. Permission is never cached, only membership.

## The status bar is told, on every screen

Both apps draw the page under a transparent status bar, and the shell cannot
see the page — so the page has to say what is painted there, or the glyphs end
up white on white. `app-web/src/native/status-bar.ts` holds the rule once,
watched from the app root (`NativeStatusBar`):

1. a cover reaching the top of the screen decides (`coverAppearance`); a centred
   dialog leaves the dark scrim under the status bar;
2. else a page that knows better claims — the dashboard, because its wallpaper
   is an image no background colour describes (`claimStatusBarPage`);
3. else whatever is actually painted at the top of the screen (`paintAtTop`).

Android hears every answer (`HomecastAndroid.setStatusBarDarkIcons`). iOS hears
it only while no header has installed the bar's bridge; a header speaks for
itself through `appearance` and its cover watcher. **Both shells keep the last
word across a reload**, which is why a screen that says nothing is a bug: a
sign-out from a dark wallpaper used to leave white glyphs on the white sign-in
page.

App Store build 79 reads only `appearance` (homecast#71, which reads
`coverAppearance`, came after it), so while a cover is up the web sends the
cover's paint as `appearance` too and hands the page's back on close. Drop that
once no supported build predates #71. The browser and home-screen web app are
a third route: iOS picks the glyphs from `theme-color`, which a full-screen
dialog claims with `ownsThemeColor`.

## Edit, and long press on touch

**Edit** (⋯ → Edit, then Done) is one mode on every device: badges to hide and
resize, hidden things shown dimmed with Unhide, drag to arrange. The Mac used
to have "Show Hidden Items" instead and never entered the mode; that is gone, so
`editMode` is no longer gated on `isTouchDevice` anywhere. With a mouse, drag
stays live outside Edit and right-click Hide stays as a shortcut; the hold
gesture and `beginLift` remain touch-only.

A hold on a touch device enters **Edit** and picks the held thing up in
the same gesture — tiles, group tiles, scene and shortcut cards, sidebar rows,
tab-bar tabs and automations. A hold on empty dashboard background enters the
mode with nothing lifted. On anything with a mouse (the Mac app, a browser, the
Windows/Linux build) the gesture never fires.

The discriminator is the device-level `touchMode` from `LayoutEditContext`, not
per-gesture `pointerType`.

**Touch has no context menus at all.** Not a timing choice: Radix opens one on a
native `contextmenu` as well as on its own 700ms hold timer, and an open menu
puts `pointer-events: none` on the body — which kills the drag the press just
started. There is no delay that separates them, so every trigger is gated on
`!touchMode`. The actions that lived only there moved to the tile's expanded
panel (`ExpandedActionBar`): Analytics, Price & Deals, Edit, Share, **Pin**, and
**Delete** for a virtual accessory. Sidebar rows keep no menu on touch. Share,
Analytics and Background for the page you are on are in the top-right menu, and
so is Create (which is how a virtual accessory is made on touch); only acting on
a row *other* than the current page has no touch route — a deliberate trade.
A share link's page has no context menus on any device, for a different reason —
see *A share link is the app*.

### The lift

`LayoutEditState` carries `beginLift`/`endLift`; **every `DndContext` must call
`beginLift` from `onDragStart` and `endLift` from both `onDragEnd` and
`onDragCancel`** (a missing cancel is what the 8s watchdog in Dashboard exists
for). `beginLift` is a no-op on desktop — without that guard a mouse drag would
switch the mode on, and `CollectionDetail` reads `editMode` raw.

Edit mode splits in two while a lift is in flight:

| Flips at the lift | Waits for the drop (`liftInFlight`) |
|---|---|
| wiggle, badges, inert tiles, the toolbar, pull-to-refresh | sidebar width, the summary edit pills, revealing hidden items |

Anything that changes the *layout* under the finger has to wait: new droppables
make dnd-kit re-measure every rect, so the grid moves and the drop lands
somewhere else. `setEditModeAndTidy` (menu and background routes) is unchanged
and still collapses the pills; a lift **never** collapses them — arriving from a
card inside a section means that section is where you are working.

Holds are `LIFT_DELAY_IDLE` (500ms) before the mode is running and
`LIFT_DELAY_EDITING` (250ms) after, both in `src/lib/long-press.ts` so the tile
sensors and the background handler resolve at the same moment. `tolerance: 5`
is what keeps scrolling intact. There is **no haptic** — no bridge exists in
either the web app or the Swift app.

| File | Purpose |
|------|---------|
| `app-web/src/lib/long-press.ts` | Delays, slop, and what counts as background — pure, unit-tested |
| `app-web/src/hooks/useBackgroundLongPress.ts` | The listeners for the empty-space hold |
| `app-web/src/lib/automation-cards.ts` | Automations ordering + visibility (pure, mirrors `home-cards.ts`) |
| `app-web/src/components/automations/AutomationCard.tsx` | One automation row — the badge on touch, the right-click menu on a desktop |

### Automations are arrangeable

The Automations list drags and hides like the Scenes grid, across both
engines. `HomeLayoutData.automationCardOrder` is a flat list of prefixed keys
(`hk:<uuid>`, `hc:<id>`) because the two share no id space, and
`visibility.hiddenAutomations` is a *hidden* list so absent means shown. An
unresolvable key is skipped, not pruned — the Homecast half is only fetched once
the section is open, so that is the normal state, not an edge case.

Hiding is offered on the card: the badge in Edit on every device, and a
desktop's right-click as a shortcut — the same menu a scene card has always had.
A hidden card has nothing to right-click, so it comes back through Edit, which
reveals hidden cards (`AutomationsSection`'s `showHidden` prop).

There used to be a **Settings → Homes → *home* → Automations** page of switches,
which was the desktop way back before the card had a menu. It is gone, and so is
the Scenes equivalent (`HomeActionsSection`) that followed it. Both grids now
reveal on `editMode || showHidden`.

(Home Screen settings has a **Choose scenes** row again, but it is not that page
back: it opens the Add a scene sheet's catalogue — see *Scenes: two kinds, one
tile*.)

The Scenes one closed a wider hole than this: `visibleActions` took no reveal
argument at all, so a hidden **Homecast** scene came back on no platform — not
even in Edit Layout — and `ActionCard`'s badge was one-way (`kind: 'remove'`,
not `kind: 'hide'`). Hiding a shortcut was a one-way door everywhere, and that
settings screen was genuinely the only route back.

### The Automations page and its two editors

The page is one glass list. A row leads with a picture of its **trigger**,
reads the trigger as a sentence ("Every day at 07:00", "When Front Door opens"),
names the engine in a coloured label (`EngineLabel`: Apple Home orange, Homecast
blue, after each app's icon; the same label heads each editor) and ends with
when it last ran: Apple Home reports
`lastFireDate`; a Homecast row asks for its newest stored trace, which is also
the only place a failure is recorded (amber). Wide, a row's lines are aligned
columns; narrow, they stack. That follows the **list's** width (a container
query), not the window's: the left menu takes a third of a small laptop.

Every sentence is built from the trigger's own fields, in
`components/automations/summary.ts` (list rows, the Apple Home editor's rows)
and `automation-editor/step-text.ts` (the outline and the Flow view).
**Never from the automation's name.** Two copies of a fallback that searched
the name for the word "when" are gone; a trigger nothing can read says so. A
row or node never shows an id where a name belongs: before the home's
accessories arrive it says "an accessory", and once they have, a step whose
accessory, group or scene is gone says so in amber.

**Apple Home editor** (`AutomationFormDialog`) is one page, not a wizard: a
name card with the on/off switch, then When, Only if and Do as rows that open
their controls in place, one at a time. A list row opens it directly; the
read-only detail dialog that used to sit in between is gone.

**Homecast editor** is one outline on every screen (`panels/OutlineView.tsx`):
When, Only if, then Do in order. If, Choose one path, At the same time,
Repeat, and a Wait with something to do if it times out are **blocks** that
hold their own paths, indented under them, each path with its own "+". What
follows a block sits back at the outer level: it runs whichever path was
taken. Settings open beside the steps on a desktop and over them on a phone;
the header carries the name, on/off, Outline/Flow, undo/redo, **History**
(runs and saved versions, one panel), **Test** and Save.

The outline is not a simplification. A saved automation *is* a list of steps
in which those blocks hold lists (`if_then_else.then/else`,
`choose.choices/default`, `parallel.branches`, `repeat.sequence`,
`wait_*.onTimeout`), and `outline/model.ts` is exactly that shape. The
**Flow view** (`panels/FlowView.tsx`, `outline/layout.ts`) draws the same
outline, laid out for you, edited with the same "+" and settings: nothing to
drag or wire, so nothing can be left unconnected and nothing exists that the
outline cannot show.

Adding asks in one set of plain words on both screens (`panels/StepPicker.tsx`:
a panel on a desktop, a sheet of tiles on a phone), with search. Merge and
Sticky Note are not offered: the step after a block already runs whichever path
ran, a later step can use any earlier step's value, and a note lives on its
step (under More). Values from earlier steps are picked by name and shown as
chips — "Agent's answer" rather than `{{ nodes['ag'].data.text }}` —
(`outline/earlier-values.ts`, `panels/TemplateField.tsx`); the saved text is
still the engine's template. **Test** asks which trigger to act out when there
are several, and marks the run on the outline itself: done, failed and why,
paths not taken. Opening a run from History does the same.

Traps, each of which shipped once:

- **Opening and saving changes nothing.** `outline/convert.ts` rebuilds each
  step from the one it loaded (`raw`), replacing only the fields its settings
  own (`MODELED` in `serialization/step-convert.ts`) and putting back saved
  values the form still shows unchanged (a condition's ids, an offset written in
  seconds, an object body). The canvas this replaced saved Choose, At the same
  time and Repeat **empty**, a Wait that waited for nothing, only the first
  condition, and no sun offsets or error handling on reopen. Pinned by
  `outline/__tests__/round-trip.test.ts`, which round-trips every step type.
- **No layout is saved.** `uiState` keeps only old sticky notes. A saved
  layout referenced step ids, and an edit over MCP gives steps new ids, so the
  editor opened an agent-edited automation with its steps unconnected and a save
  dropped them. MCP updates now clear it too.
- **The editor holds `enabled`** and the automation's own fields (description,
  mode) by building on the automation as last saved; saving used to switch a
  paused automation back on and reset its mode.
- **Both editors are light**, in the app's own palette. They were dark for a
  while; if a surface is ever made dark again, put `dark` on the dialog itself,
  not on it after mount: `useSurfaceThemeColor` and the native
  `coverAppearance` read the cover's colour the moment it opens, so a class
  added later leaves iOS drawing black glyphs over a dark header.
- **The editor's header folds by measuring itself** (`useToolbarFit`,
  `toolbar-layout.ts`): while it overflows, one more thing gives way — the
  last run, Delete into ⋯, words, History then Test into ⋯, the Homecast
  label, Save's word, undo/redo — and it settles before paint. ⋯ is only
  there when something is in it. Fixed width thresholds were wrong
  the first time the text size or a name changed, and clipped Save. Below `sm`
  the editor fills the window and pads its top by the safe area **and**
  `--mac-app-inset`; leaving out the second put the header under the Mac's
  traffic lights.
- **Removing a block keeps its steps** (`removeStep`), in the order of its
  paths, where the block was — as deleting an If does in Shortcuts. "Remove
  with its N steps" is the separate, explicit choice. It used to take them all:
  the Flow view draws a block's steps under it, so removing one card read as
  deleting everything after it, and an automation the old canvas saved as one
  trigger-splitting Choose emptied completely.
- **A Wait's "if it times out" steps need the new engine** (`onTimeout`, run by
  `ActionExecutor` before carry-on/stop). A relay runs the engine from the web
  bundle it loaded, so it ignores them until it restarts.
- **An Apple Home automation reaches the client in hc_ids**, like the accessory
  list it is looked up in (homecast-cloud `parse_automation_*` → `_hc`). Its
  events, conditions and actions used to keep the relay's live UUIDs, so the
  editor found none of its accessories: no room on any Do row, and an empty
  property menu. A row whose accessory really is missing now says so (or says
  it is loading) instead of drawing empty controls.
- **Opening is ready before the tap.** The Automations page fetches the
  home's accessories, groups and scenes (the same documents and variables both
  editors use, so they answer from the cache) and mounts the lazy Homecast
  editor, closed, once the browser is idle. Both editors build their contents
  before the first paint: the Homecast editor's outline in a `useState` initialiser, the
  Apple Home form in a layout effect. There used to be a 100ms "Loading
  editor…", then an empty frame, then generic names, then the real ones a relay
  round trip later. The Apple Home form also no longer focuses its name field
  on open, which raised the keyboard on a phone.
- **An MCP-made automation stores hc_ids** (homecast-cloud
  `store_automation` → `stable_ids`). It used to store the relay's live UUIDs;
  it still ran, but the editor could not find its accessory.

| File | Purpose |
|------|---------|
| `app-web/src/components/automations/summary.ts` | Trigger, condition and action sentences; last-run text — pure, unit-tested |
| `app-web/src/components/automation-editor/step-text.ts` | A step as a sentence, and whether its target has gone — pure, unit-tested |
| `app-web/src/components/automation-editor/outline/` | The outline: `model` (the shape), `convert` (automation ↔ outline), `ops` (edits), `layout` (the Flow view), `labels`, `earlier-values` — pure, unit-tested |
| `app-web/src/components/automation-editor/serialization/step-convert.ts` | One step ↔ its settings, keeping every field the settings do not own |
| `app-web/src/components/automation-editor/panels/OutlineView.tsx` | The outline, desktop and phone |
| `app-web/src/components/automation-editor/panels/FlowView.tsx` | The Flow view |
| `app-web/src/components/automation-editor/panels/TemplateField.tsx` | Text with earlier values as chips, and the picker |
| `app-web/src/components/automations/EngineLabel.tsx` | Which engine runs an automation, as a coloured label |
| `app-web/src/components/automation-editor/toolbar-layout.ts` | What the header gives up, step by step — pure, unit-tested (`useToolbarFit` measures) |
| `app-web/src/lib/automation-webhook.ts` | Webhook trigger ids and addresses, for both editions |

## Advanced Automation Engine

The web app includes an n8n-style visual automation engine with data flow between nodes.

### Architecture

```
app-web/src/automation/           # Engine core
├── engine/
│   ├── AutomationEngine.ts       # Orchestrator: lifecycle, trigger → condition → action
│   ├── ActionExecutor.ts         # Executes actions, captures per-node output, error handling
│   ├── TriggerManager.ts         # Registers triggers, service group support
│   ├── ConditionEvaluator.ts     # AND/OR/NOT condition trees
│   ├── ExecutionContext.ts       # Per-run state: nodeOutputs, variables, trace
│   └── ScriptRunner.ts           # Reusable script execution
├── expression/
│   ├── ExpressionEngine.ts       # Template resolution: {{ nodes.http1.data.body }}
│   ├── ExpressionLexer.ts        # Tokenizer
│   ├── ExpressionParser.ts       # AST parser
│   ├── ExpressionEval.ts         # AST evaluator with nodes/trigger/variables context
│   └── functions.ts              # Built-in: states(), is_state(), now(), min/max, etc.
├── state/StateStore.ts           # Reactive device state tracking
├── types/automation.ts           # All type definitions (triggers, actions, conditions)
└── types/execution.ts            # ExecutionTrace, TraceStep, StateChangeEvent

app-web/src/components/automation-editor/  # The editor
├── AutomationEditorDialog.tsx    # Header, outline/flow, settings, history, test, undo
├── constants.ts                  # Step kinds, output schemas, categories
├── outline/                      # The automation's own shape, its edits and its layout
├── panels/
│   ├── OutlineView.tsx           # When / Only if / Do, blocks and their paths
│   ├── FlowView.tsx              # The same, drawn as a flow
│   ├── StepPicker.tsx            # Adding a trigger, condition or step
│   ├── NodeConfigPanel.tsx       # A step's settings (per-kind forms, More)
│   ├── HistoryPanel.tsx          # Runs and saved versions
│   └── ExecutionHistoryPanel.tsx # Run list and trace viewer
└── serialization/step-convert.ts # One step ↔ its settings
```

### Data Flow Model

Every node captures output accessible to downstream nodes via expressions:
- `{{ nodes.http1.data.body.temperature }}` — access HTTP response body
- `{{ nodes.code1.data.result }}` — access code node return value
- `{{ trigger.to_value }}` — access trigger data
- Node IDs with hyphens require bracket notation: `{{ nodes['http-1'].data.status }}`

Output schemas are defined in `NODE_OUTPUT_SCHEMAS` in `constants.ts`.

### What Add offers

| In the editor | Engine type | Notes |
|---|---|---|
| An accessory changes | `state` / `numeric_state` | Accessory or service group |
| A time of day | `time` / `time_pattern` / `sun` | |
| An accessory stops responding | `device_availability` | |
| A web address is called | `webhook` | Its address: `/rest/hooks/<128-bit id>` (below) |
| Another automation fails | `event` `automation.error` | |
| Set an accessory / Run a scene / Set a virtual accessory | `set_characteristic`, `set_service_group` / `execute_scene` / `virtual` | |
| Send a notification / Ask the Agent | `notify` / `agent` | |
| Wait a while / Wait until something happens | `delay` / `wait_for_trigger` | A wait can have "if it times out" steps (`onTimeout`) |
| If, otherwise / Choose one path / Stop here | `if_then_else` / `choose` / `stop` | |
| Do things at the same time / Repeat | `parallel` / `repeat` | |
| Send a web request / Run code / Run another automation / Remember a value | `fire_webhook` / `code` / `call_script` / `variables` | |

Only if offers an accessory's state, a time of day, daylight and a formula.
Kinds that are kept but not offered — Merge, a wait on a formula, a "started
by" condition — open, run and save as they are.

### Webhook triggers

A webhook trigger's id is its only credential (callers cannot log in), so it is
minted with 128 random bits (`newWebhookId`), and an id shorter than 24
characters gets no address. The cloud serves
`https://api.homecast.cloud/rest/hooks/<id>` (homecast-cloud
`automation_webhook.py`: per-id and per-caller rate limits, 64 KB bodies, a
plain 404 for anything unknown) and sends the relay an
`automation.webhook_trigger` **request**, which crosses pods. Community serves
the same path on the Mac, ahead of its login gate. The body is
`{{ trigger.webhook_payload }}`.

### Service Group Triggers

Triggers can reference a service group instead of individual accessory:
- `serviceGroupId` on `StateTrigger`/`NumericStateTrigger` (mutually exclusive with `accessoryId`)
- `TriggerManager` uses `ServiceGroupResolver.getGroupsForAccessory()` for dynamic reverse-index lookup
- Group membership changes reflected immediately (no re-registration needed)

### Per-Node Error Handling

Actions support `onError: 'stop' | 'continue' | 'retry'`:
- `stop` (default): error propagates, automation halts
- `continue`: error logged in node output, next action proceeds
- `retry`: exponential backoff up to `maxRetries`, then continues

### Persistence (IndexedDB)

| Store | Key | Purpose |
|-------|-----|---------|
| `hc_automations` | `id` | Automation definitions (JSON) |
| `execution_traces` | `id` (index: `automationId`) | Execution history (100 per automation) |
| `automation_versions` | `id` (index: `automationId`) | Version snapshots (50 per automation, auto-created on save) |
| `credentials` | `id` | Encrypted credentials for HTTP nodes |

### Push Notifications (Cloud Only)

The Notify action node delivers push only (email notifications were removed):

| Channel | Mechanism | Recipient | Configurable |
|---------|-----------|-----------|-------------|
| Relay alert | Community: local `UNUserNotificationCenter`. Cloud: APNs round trip to the relay Mac, with a local-banner fallback when the cloud WS is down | Relay owner | Always on |
| Push | APNs to Mac/iOS apps + FCM to the Android app (NO browser web push — that path was removed) | You + home members | Per-device mutes |

**Per-device mutes** replace the old account-wide preference hierarchy: a `NotificationMute` row (user, device_fingerprint, scope device/home/automation) means muted; default is everything on. Settings → Notifications configures **the device it is open on** — the master switch, then a switch per home that opens onto a switch for each of that home's automations containing a Notify action (detected by `src/automation/utils/actionWalker.ts`). A home's own page repeats only its one switch. Enforcement is server-side at push-token selection. Device identity is a stable localStorage fingerprint (`app-web/src/lib/device-identity.ts`) — never derive it from the push token.

**Key files:**

| File | Purpose |
|------|---------|
| `app-web/src/lib/device-identity.ts` | Stable per-device fingerprint (macos-/android- localStorage UUID) |
| `app-web/src/hooks/useAndroidPush.ts` | Android FCM token registration (the only web-side push code) |
| `app-web/src/components/settings/NotificationsSection.tsx` | Settings → Notifications: this device's master mute and test send, the homes-and-automations tree, history |
| `app-web/src/components/settings/home/HomeNotificationsSection.tsx` | The one per-home switch, on the home's Notifications page, with the link to the automations on Notifications |
| `app-web/src/hooks/useNotificationMutes.ts` | Shared mute state for both screens (one Apollo cache entry) |
| `app-ios-macos/Sources/Server/NotificationManager.swift` | Local + remote notifications |
| `app-ios-macos/Sources/NotificationService/` | Notification Service Extension (icon attachments) |

**Rate limits:** 30 push/hr per automation, 200 push/day per user.

**Bridge methods:** `notification.show`, `notification.requestPermission`, `notification.getAPNsToken`

### Testing

```bash
cd app-web
npm test              # Run all tests
npm run test:watch    # Watch mode
npx vitest run src/automation/  # Automation tests only
```

## Adding New Swift Files

New `.swift` files must be added to `Homecast.xcodeproj/project.pbxproj` in 4 places: PBXBuildFile, PBXFileReference, PBXGroup children, PBXSourcesBuildPhase. Use the next available ID in the `C1` prefix range for Server files.

## Common Tasks

```bash
# Build web app
cd app-web && npm run build

# Bundle web app into Mac app
cd app-ios-macos && ./scripts/bundle-web-app.sh

# Build Mac app (command line)
cd app-ios-macos && xcodebuild -project Homecast.xcodeproj \
  -scheme Homecast -destination 'platform=macOS,variant=Mac Catalyst' \
  -configuration Debug build

# Run docs dev server (source lives in homecast-cloud/docs/)
cd ../homecast-cloud/docs && npm run docs:dev
```

## Community Mode Architecture

The web app detects Community mode via:
1. `window.__HOMECAST_COMMUNITY__` (injected by local server into HTML)
2. Hostname fallback (localhost, .local, private IPs)

When in Community mode:
- `CommunityAuthProvider` handles local auth (username + password, JWT in localStorage)
- `communityRequest()` in `connection.ts` caches HomeKit data (5-min TTL, stale-while-revalidate)
- `local-server.ts` handles WebSocket requests from external clients
- `local-broadcast.ts` pushes HomeKit events to all connected clients
- GraphQL operations route to `local-graphql.ts` (IndexedDB-backed)
- `communityLocalLink` in Apollo Client bypasses HTTP on the relay Mac

## Local Mode

When the relay can't serve a home, a device with its own Apple Home access serves
it directly. Targets iPhone/iPad and **non-relay** Macs; the relay Mac never uses it.

**Two capability flags, and they are not interchangeable:**

| Flag | Means | Set on |
|------|-------|--------|
| `window.isHomeKitRelayCapable` | "can **be** the relay" — drives relay claim, relay duties, `RelayStatusBadge`, the Settings relay pane, the `mac_` device-id prefix | Mac only |
| `window.isHomeKitLocalCapable` | "can serve **its own** HomeKit" | Mac **and** iOS |

Setting the first on an iPhone would make phones claim relay duty and suppress genuine
offline warnings. Use `isLocalCapable()` (`native/homekit-bridge.ts`) for Local Mode.

**Rules that are load-bearing:**
- **Never start the automation engine in Local Mode.** `setRelayWritePublisher` is separable
  from `initAutomationEngine`; two engines fire every automation more than once. Local Mode
  registers a *trimmed* publisher — `emitBroadcast` only, no LAN broadcast, no local history.
- **Re-claim the write publisher each tick.** `stopRelayDuties` nulls it unconditionally.
- **Re-arm observation on `visibilitychange`.** iOS suspends the WebView, so the 30s
  keep-alive stops and native observation (90s ceiling) lapses.
- **`homes.list` stays with the cloud** while the cloud is reachable (it dedupes
  cloud-managed homes); answered locally only when the cloud is unreachable. Hence
  `local-mode.ts` has its own action policy rather than reusing `SERVER_ONLY_ACTIONS`.
- **Do NOT widen `communityLocalLink`** — for a cloud user the local IndexedDB is empty, and
  `local-graphql.ts` writes, so offline edits would land somewhere with no path back.

**Identity.** A phone's HomeKit context mints different live UUIDs than the relay's, while
cloud storage is keyed by hc_id. `reconcileLocalTopology` (GraphQL) →
`homecast/identity/match.py::match_topology` resolves them. It **cannot mint and cannot
stale** — it reuses `reconcile_kind`'s extracted `load_match_context()`/`pick_match()` and
implements no writing at all.

## Cloud plan capacity: one home, and a chosen relay

HomeKit caps an Apple ID at 10 homes, so managed capacity is 10 × relay Apple IDs
and it is scarce. Two rules follow, both enforced on the server (homecast-cloud):

- **Homes per customer.** `CLOUD_MANAGED_MAX_HOMES_PER_USER` (1) unless an admin set
  the customer's own `users.cloud_home_limit` (Admin → user → *Cloud homes*). An
  enrollment in `awaiting_relay`, `pending`, `invite_sent`, `needs_home_id` or `active`
  counts. Customers already over the limit keep their homes; they just can't add more.
- **Which relay.** The add-home dialog preselects the relay the server recommends and
  offers **Change** to pick another (`availableCloudRelays`: region label, soft
  availability, online). Omitting `relayId` gets the same relay, because auto-pick and
  the recommendation are one ranking (`homecast/utils/relay_choice.py`). A chosen relay
  is row-locked and recounted, so two customers can't take its last slot.

**One slot count:** `CloudManagedRepository.relay_loads` — homes on the relay's Apple ID
plus outstanding invitations (`pending`, `invite_sent`). Every capacity number (picker,
auto-pick, relay-connect assignment, admin, signup pause) reads it; don't count again.

Paying no longer creates an enrollment. The customer adds the home afterwards (Stripe
returns to the add dialog; an in-app purchase opens it). The signup pause
(`CLOUD_SIGNUP_MIN_SLOTS`) gates **buying** the plan only; a paid customer takes a free
slot or queues.

The web half degrades on an older server: the relay list, the allowance and the
`relayId` mutation are separate documents, so a missing field fails only them and the
dialog falls back to its region dropdown.

## Apple Home: Homecast's own things in the Home app

Apple's Home app shows an arbitrary picture in exactly one place: a camera tile. So a
**tile** is a HomeKit camera accessory that Homecast itself serves, whose picture is
whatever Homecast draws. Virtual accessories can be served the same way, as a switch, a
sensor, a set of switches or a slider. They all sit behind one **bridge** per home,
which is the thing a person adds; after that Homecast adds and removes what the bridge
holds and Apple Home follows by itself.

This is the opposite direction from the Cameras feature below. That one *reads* real
cameras out of Apple Home; this one *adds* things to it. (The code still says
`VirtualCamera` in places: that names where it started.)

It is built behind a flag that is off (`APPLE_HOME` on the server). Design note, the
measurements and the customer pages waiting to be published:
`homecast-cloud/docs/internal/apple-home/`.

### Three separate things

1. **Tiles and virtual accessories are Homecast's own.** Made, changed and deleted in
   Homecast whether or not the home is in Apple Home.
2. **Showing one in Apple Home is a flag on it** (`appleHome: true`).
3. **The connection** is made once per home, by a person at home, and the bridge is
   added **empty** (tried 2026-12-09: it pairs with nothing in it, and what is added
   afterwards appears).

### Where a person meets it in the web app

A tile used to exist only as a row under Settings › *home* › Apple Home, and then as a
row of its own at the top of the home. Neither is where Apple Home has it. Now:

- **A tile is in a room, as a camera is.** `lib/apple-home/tile-rooms.ts` gives each tile
  a stand-in accessory, and the dashboard lays it out in its room's own grid with
  everything that already orders, sizes, hides and drags a grid. `TileWidget` draws it
  the way `CameraWidget` draws a camera: the picture is the card, the name at its foot,
  and opened it has the panel with the room's accessories under it (`CameraRoomRows`).
  There is no Tiles row and no `tileOrder` / `hiddenTiles`.
- **Which room** (`placeTile`): Apple Home's, once the tile is shown there and a person
  has put it in a room (`appleHomeRoomId`, which only the server writes, from the
  `appleHome.rooms` report); else the room chosen in Homecast (`roomId`); else worked out,
  the one room everything on it is in (`automaticRoomId`, which the editor shows as
  "Automatic"); else the home itself, with the other things that have no room.
- **The stand-in is only ever in a grid.** It has no services, so anything that reads
  accessories for another purpose must leave it out: it is exempt from the "nothing to
  control" filter, kept out of the Status readings, and never pinned to the tab bar. The
  grid redraws a card only when its accessory's values change, which a stand-in's never
  do, so the tile as it is now reaches its card through `HomeTilesContext`.
- **A tile is made of parts, not chosen from kinds.** `kind: 'parts'` with up to eight
  `parts` in any mix: a `reading` (no `characteristicType` means the accessory's main
  one), a virtual `timer`, `text` (a virtual text accessory's words, or words typed in),
  the `clock`, and a `summary` worked out when drawn (lights on, open, unlocked, motion,
  low battery, not responding; of the home or one room). The five old kinds are read
  through `partsOf` and saved back as parts. The keys inside a part are the ones the
  server rewrites on the way to the relay (`accessoryId`, `roomId`); a new key that holds
  an id must be added to `ID_KEYS` in homecast-cloud or the relay cannot find the thing.
- **One layout, three paintings.** `layoutParts` decides what fits (cells up to four, rows
  beyond, a band for words, "+N" for what does not). `paintTile` paints Apple Home's two
  drawings; `paintTileCard` paints Homecast's, for any size, with an inset to keep clear.
  **The inset is measured from the card** (`useCardInset`), not assumed: where a card
  writes its name differs by layout and grows with the reader's text size, and guessed,
  the figure ran under the name. The canvas is measured by its laid-out size
  (`clientWidth`), because a panel that is opening is scaled and a drawing made then is
  small and stretched.
- **Made from Create.** "Tile" is in the dashboard's Create chooser where tiles are
  offered, and starts in the room you are in. The editor (`TileDialog`) is one screen:
  suggested tiles worked out from this home to start from, what it shows, its name, its
  room, and the switch.
- **Names.** A tile is named for what it shows (`tileAutoName`) unless a person types a
  name. Once Apple Home has said what it calls a shown tile or virtual accessory
  (`nameFromAppleHome`, which only the server writes), the name is set there and both
  editors show it without offering to change it, as they do the room.
- **The switch is on each thing.** "Show in Apple Home" is in every accessory's ⋯ menu and
  right-click menu, through `AppleHomeShowContext`. A virtual accessory is shown as itself;
  a real accessory, which is in Apple Home already, gets a tile of the reading it is mostly
  for (`mainReading`), and switching it off keeps the tile. **The gate is the context**: a
  share link, a collection and Community mount no provider, so the switch is absent there
  by construction.
- **Adding the home is met at the first switch.** Switching something on in a home that is
  not in Apple Home yet opens the connect dialog with `thing` set: "Add *home* to Apple
  Home first", the check already run, and the thing saved either way.
- **One line, only when something is wrong.** `AppleHomeLine` says "Not showing in Apple
  Home" once the hub has been away five minutes (`saysNotShowing`, the moment the server
  sends its notification). There is no toast on a disconnect or a reconnect: a hub drops
  for a second whenever what is shown changes.

Settings keeps the connection, the list of everything shown, and the history.

Rules found while drawing tiles in Homecast, each of which drew a wrong picture:

- **Values arrive as text on a dashboard** ("true", "20.5") and as values on the relay.
  `tileContent` reads both; read as text, a light that was on drew as Off.
- **A reading has two spellings.** A tile made from a chart names it the way history does
  (`relative_humidity`), the accessory may not (`current_relative_humidity`). Match on
  `canonicalHistoryType`, never on the raw string.
- **A state is a word.** A lock reads "Locked", not 1 (`stateWord`).
- **The relay draws from virtual accessories too.** `HomeKit.listAccessories` does not
  include them; `apple-home-host.ts` adds `listVirtualAccessories` before drawing.
- **A relay draws with the web app it loaded** until it restarts, so a tile of a new kind
  reads "No reading" in Apple Home until then.
- **A phone at home announces a change.** A connected hub learns that the list changed only
  from an announcement; with none the bridge drops its connection after eight seconds to
  make it read again. `listChanged` has a device at home say the new version (`c#`) once.

### Who hosts the bridge, and where it is reached

The relay Mac hosts it. Who the bridge is (its id, setup code, signing key) is minted and
kept by the **server**, sealed, and handed to whichever relay is the home's operator, so a
standby that takes over is the same accessory to Apple.

- **A relay in the house** listens and announces on its own network.
- **A relay Homecast runs** is not in the house. HomeKit only *discovers* accessories on
  the home's own network, but it will *connect* to wherever the announcement points. So
  the bridge listens on nothing, dials out to the **front door** (a public address, one
  port per home), leaves spare connections waiting there, and serves whichever hub the
  front door joins to one. Only the announcement happens in the house, made by the
  Homecast app on an iPhone or iPad there. (An Apple TV app that does the same with no
  sign-in is parked on the branch `feat/apple-home-tv`.)

Measured with real home hubs in two households (December 2026): a hub finds the bridge
from an iPhone app's announcement alone, within a second of it being added; held at the
front door, it does not notice a relay restart of up to 40 seconds; cut for longer, it
came back by itself every time in one household and three times in five in the other,
which is why something in the house must be able to announce.

### A Mac cannot add it; a person with an iPhone does

Hosting an accessory and adding one are different things. No Mac can add an accessory to
a home, macOS 27 included. The customer adds it from an iPhone or iPad by typing the
setup code into Apple's sheet, which the app can open (`appleHome.addAccessory`) and
cannot fill in. Apple warns that the accessory is uncertified.

### Rules that are load-bearing

- **The setup code and what a bridge remembers are secrets.** Never logged. The Mac does
  not hand the code out at all (the server shows it to an admin while a home is being
  added); the calls that carry a bridge's state are recorded without their contents in
  the Mac's log, the web app's activity log and the server's debug log.
- **Homecast's own accessories come back from Apple.** A relay lists a home's accessories
  from HomeKit, and the bridge's are among them. `HMHome.listedAccessories` leaves them
  out (by serial number, `AppleHomeOwnRule`). Use it, never `.accessories`, or every
  virtual switch shows twice and tiles are captured as cameras.
- **A hub cannot be recognised by who it is.** Every device on the owner's Apple Account
  connects with the same identity, and the controllers a home registers afterwards are
  its other members. "The hub is connected" is read from a session that stays
  (`steadySessionCount`), not from a count of controllers.
- **A changed list reaches the hub only if it is told.** It learns from the announcement.
  Where nothing announces, the bridge drops the connections still holding the old list
  eight seconds after a change, and the hub is back within a second and reads it
  (`dropThoseHoldingAnOldList`).
- **A refused dial must be given up on.** `NWConnection` leaves a refused connection
  `.waiting` for the network to change, which a front door coming back is not.
- **The front-door pass is asked for when used, never kept.** It is replaced every time
  the relay is told what to host and expires after two days.
- **Checked before anything is made.** `appleHome.readiness` says whether the home has a
  hub and whether it is connected (Apple reports that outright), whether the phone is on
  Wi-Fi, and which Apple TVs and HomePods are on this network, matched by name against
  the home. Only what is *known* to be wrong stops the add. Which network a hub is on is
  not something Apple says, so that part asks and never refuses.
- **One bridge is hosted once.** A home has more than one id; the same bridge under two
  is two accessories claiming to be one.
- **Stopped is not forgotten.** `appleHome.serveAll` replaces what a Mac hosts, and a
  bridge it leaves out is stopped with everything kept (`AppleHomeKept`: who it is, the
  things it had, the number each was given), marked so it is not hosted again at launch.
  Only being told it is gone deletes it: `appleHome.stop` (sent when the home is removed
  from Apple Home in Homecast) or a home id in `serveAll`'s `forget`. On 2026-12-10 a
  list made before the server had matched a restarted relay's homes left County Hall's
  bridge out; the Mac deleted its folder, and it came back 47 minutes later holding
  nothing. A home that reads an empty bridge drops its accessories and forgets their
  rooms. What is kept also follows the bridge when its home is named by another id
  (`AppleHomeKept.bring`), since the relay's own ids change when it restarts.
- **The setup code may be tried wrong 100 times, ever.** One controller tries at a time
  (another is answered "busy"); each wrong proof is counted in the identity, so the
  count survives a restart and travels to the server with what the bridge remembers;
  at 100 every attempt is refused (`MaxTries`) until the home is removed and added
  again, which makes a new bridge and a new code. A bridge behind the front door is on
  a public address while it waits to be added. `failedAttempts` and `locked` are in
  every report.
- **A stream ends with the controller that asked for it.** A controller that goes away
  never says "end". The bridge names the connection that set a stream up and says when
  that connection closes (`controllerLeft`); the thirty-second silence timer is only
  for a controller whose connection is still open.
- **Apple Home decides which room a shown thing is in, and what it is called.**
  `appleHome.rooms {homeId}` answers `{rooms: [{id, room, roomId, default?, name?}]}`
  for the things a hosted bridge holds, read from the home on the relay Mac by serial
  number (`<bridge serial>-<accessory number>`). Read only: nothing is moved or renamed
  from Homecast. A thing whose serial the home has not read yet is left out until it
  has. `name` is what the person sees in the Home app, read by `userFacingName` like
  any other accessory's; the server stores it and marks the thing `nameFromAppleHome`,
  after which Homecast's editors show the name and do not offer to change it. A tile is
  placed in Homecast by the room reported here (`appleHomeRoomId`), in that room's own
  grid, drawn like a camera.

### Tiles drawn by a program (the tile engine)

A tile is either a list of parts (above) or, since 2026-12-11, `kind: 'program'`: a
small JavaScript program is handed the home as plain data and returns HTML, which is
drawn as the tile's picture. What such a tile can show is whatever its program can
work out. Ready-made tiles and tiles Agent writes are the same kind of thing.

**Two folders, and the line between them is tested.**

| Folder | What it is |
|--------|------------|
| `app-web/src/tile-engine/` | The engine. Knows nothing about Homecast: a program and plain data in, a picture and a list of problems out. Its `README.md` is the contract |
| `app-web/src/tiles/` | The seam, the only code that knows both sides: the home as a snapshot, when states changed, history, outside data, the card, the code view |

`tile-engine/__tests__/isolation.test.ts` reads every import in the app. Nothing in the
engine may import from outside its folder, and nothing outside may import deeper than
`@/tile-engine`. A new kind of integration is a new field in `TileInput`, filled in by
the seam; it is never an import into the engine.

**How a tile is drawn.**

1. The program runs **sealed**, in QuickJS compiled to WebAssembly (`runner.ts`). There
   is no page, network or storage inside. Input goes in as JSON, HTML comes out as a
   string. Each run is a new engine with a limit on time (250 ms, counted from when the
   program starts, not from when the kit loads) and memory (8 MB).
2. It returns HTML built from the house style's pieces (`kit/prelude.js`: `tile`,
   `faces`, `figure`, `words`, `line`, `rows`, `bars`, `columns`, `ring`, `cells`,
   `blocks`, `dots`), or its own. `html` escapes everything put into it, so words from a
   home or from outside can never become markup.
3. The HTML is painted **with no browser** by Takumi, also WebAssembly (`painter.ts`):
   SVG for the app, JPEG for Apple Home. That is why a tile is the same picture on the
   relay, on a phone and in a test. The layout is measured, so "does not fit", "too
   small to read" and "no font draws this" are reported, not just drawn.

In the app all of it runs in **one worker** (`engine.worker.ts`, through `browser.ts`),
started the first time a tile is drawn. Nothing of the engine is in the app's own
bundle; its two WebAssembly files (about 5 MB, 2.2 MB compressed) load on first use.

**Rules that are load-bearing.**

- **A tile has no buttons and keeps nothing between pictures.** Where one needs
  pressing or remembering, it reads a virtual accessory (a switch, a counter, a mode,
  a timer) that is in the home in its own right. The test for making one is whether it
  is worth having without the tile. Do not add tile-private state to the contract.
- **The engine never fetches.** Outside data is named by the program
  (`export const sources`) and fetched by the **server** (`tileSources`), which is the
  one place that refuses an address it should not call. A phone fetching it would let a
  page call anything on the network it is on. Where the server does not know
  the question (an older server, Community), a program is told "Not available here"
  and the server is left alone for ten minutes (`tiles/sources.ts`).
- **Agent writes programs through its ordinary tile tools** (`create_tile`,
  `update_tile` with `program`), and nothing is kept until it has been **tried on the
  relay** (`tile.try`, `tiles/try.ts`): drawn as a whole picture, as Apple Home's glance
  and as a small card, with what is wrong said in words. The reference Agent reads
  before writing one is `homecast-cloud/server/homecast/api/tile_program_guide.py`; the
  names a program can call are pinned on both sides
  (`tile-engine/__tests__/prelude-names.test.ts`), so adding a helper means changing
  that list and that reference together. A relay still on a web app from before
  `tile.try` answers that it cannot try, and nothing is saved.
- **A program is handed, for each source, the data or why there is none**
  (`{ ok: true, data, at }` or `{ ok: false, reason }`), and for a state, the time it
  changed or `null`. Every ready-made tile draws something sensible with nothing.
- **Sizes are in em, and the frame says what an em is** (a hundredth of the picture's
  width). A program that writes pixels is wrong at every size but one. A card is drawn
  as large as what it shows allows (two layout passes in `painter.ts`), not at a fixed
  scale: at a fixed scale a one-line tile drew at 5px.
- **A chosen room or accessory is stored as `{ roomId }` or `{ accessoryId }`**, never a
  bare id under the setting's own name. The server rewrites ids for the relay by the
  name of the key that holds them (`ID_KEYS`), so a bare id reaches the relay as an id
  it has never heard of. `chosenSettings` hands the program the id itself.
- **When a state changed is only known to a device that was watching.**
  `tiles/changes.ts` stamps a state the first time it is seen to differ, and keeps the
  stamps in browser storage. What was already so at first sight has no time. The relay
  looks every half minute, so Apple Home's pictures have the times; a phone knows only
  what changed while it was open.
- **Apple Home pulls a still, it is never pushed one:** about every 10 seconds on the
  home's network and every 60 away. A tile that changes faster than that is not seen
  to.
- **History is asked for, never fetched by the program.** A program names up to four
  stretches (`export const history = { day: { reading, of, span, as } }`); the seam
  (`tiles/history.ts`) reads them through the same layer Analytics uses
  (`src/history/fetch.ts`) and hands each over as at most 96 points. A stretch is
  **always** handed over: with its lines, or `missing: true` and a `reason` (`off`,
  `none`, `waiting`, `unavailable`). A first drawing does not wait for history; it says
  `waiting` and the tile is drawn again when it arrives. The Analytics gate
  (`HistoryContext`) decides whether there is any, so a share link with analytics off
  gets `off` and asks the server nothing.
- **The relay asks for history by the ids HomeKit gave it, the app by stable ids.** The
  server's `find_series_batch` (`homecast-cloud/server/homecast/history/query.py`)
  matches the stable id first and resolves what is left. Before that, a graph tile
  drew in the app and said "No history yet" in Apple Home.
- **A program is stored with the kit it was made with** (`program.kit`,
  `tile-engine/kit/version.ts`). Raise `KIT_VERSION` whenever a program could be written
  that an older engine cannot run: a new helper, a new field in what `draw` is handed.
  A device whose engine is older says "Reload Homecast to see this" and does not run
  it; the relay hands Apple Home nothing, so it keeps the last picture. Without the
  number, a new tile was an error on every device that had not reloaded, the relay
  first among them (it reloads once a day).
- **"Runs with nothing flagged" is not "says the right thing".** The trial on the relay
  catches a program that stops, is slow, or does not fit. It cannot tell a tile that
  says "All shut" with a door open. Test the reference the way it was tested on
  2026-12-11: give a fresh model **only** `tile_program_guide()` and its parts, with a
  dozen asks in a person's words, have it write each program once without running
  anything, then try them through the real seam in a throwaway vitest (mock
  `@/tile-engine`'s `tileEngine` to `createCoreEngine(TEST_ASSETS)`, switch mock history
  on, stub `../sources`) against a home with contact sensors, virtual accessories and
  something unreachable, and **look at the pictures**. Thirty-six programs: thirty-five
  ran first time, and the first round still had two that were wrong, each from a line
  in the reference (doors looked for by kind, when a door with a sensor is `contact`;
  `zone: [a, b]`, which the kit did not read), plus `band: true`, which the reference
  taught and which switched the band off. Whatever the reference teaches, the kit must
  take, and a test in `test_tile_program_guide.py` pins each correction.
- **Test the ready-made tiles against a home shaped like a real one.** The first real
  relay to try them (2026-12-11: eight rooms, 82 accessories, names like "Bedroom 2 Air
  Conditioner Power") said three did not fit, after every test had passed against a
  fixture of short names. `BUSY_HOME` in `tile-engine/__tests__/assets.ts` is that home,
  and every ready-made tile is tested against it at every size down to the card a
  program is tried at (172 × 105 with the name across its foot).
- **A small card says its main thing before it says everything.** `line(text, { spare:
  true })` marks a line a card may leave out. A card that would have to shrink its
  words below three quarters of their size to keep it leaves it out (`painter.ts`); the
  whole picture and the glance always have it. Mark the second line of a tile so, never
  the first.
- **A trial is given the home's id, and waits.** The relay once tried a program against
  a home with no id (`tryTile`), so a trial had no history, no outside data and no time
  on any state, and Agent was told a graph tile said "No history yet" of a home with 543
  recorded series. A picture never waits for history; a trial does, up to
  `SETTLE_MS` (12 s), because it is read once by whoever is judging what the tile says.
- **Fonts are Inter, in parts.** The letters English uses load with the engine. Accented
  Latin, Vietnamese, Cyrillic and Greek are each fetched the first time a tile has a
  character from one (`kit/fonts.ts`, `EngineAssets.moreFonts`), registered under a
  family of their own and listed after `Inter`. Chinese, Japanese, Korean, Arabic,
  Hebrew, Thai and emoji have no font and say `cannot_draw`.
- **Every face of `faces` is built before one is chosen.** JavaScript works out each
  entry's `body` as the list is written, so `hazards[0].name` in a face that is not shown
  still stops the program. The reference says to write `hazards[0]?.name`.
- **Agent's reference is in parts.** One tool result holds about 12,000 characters, so
  graphs, outside data and virtual accessories are parts asked for by name
  (`get_tile_guide` with `part`),
  and a test fails when any part outgrows a result. Do not grow the main part past
  that; add a part.

**Traps met building it.**

- Takumi's own types add to React's `CSSProperties` for the whole program, which broke
  the typecheck of an unrelated file. `tsconfig.app.json` maps `@takumi-rs/wasm` to
  `tile-engine/vendor/takumi.d.ts`, which declares only what the engine uses.
- The worker loads WebAssembly on demand, which splits it into chunks, so
  `vite.config.ts` has `worker: { format: 'es' }`.
- The engine's libraries are named in `optimizeDeps.include`. Found only when the first
  tile was drawn, the dev server prepared them then and **reloaded every open page**,
  which failed whatever browser test was running beside the tile one. It looked like
  two unrelated flaky specs in one shard.
- A big native call inside QuickJS (`'x'.repeat(1e6)`) takes seconds and cannot be
  interrupted from within. That is why the engine is in a worker with a watch on it
  that ends the worker.
- The font has no tick mark. A character no font here draws is reported
  (`cannot_draw`); marks and icons are drawings.
- To look at tiles without a browser or a server, draw them in a test: the engine runs
  in vitest, so a throwaway test can write every ready-made tile as PNGs in each
  shape. Doing that found four faults no assertion had (a one-line card drawn at 5px,
  names cut off, a wide short card overflowing, a degree sign drawn tiny).
- `figure(20.5, '°')` once drew the sign as a small unit beside the number: a speck. A
  lone sign that belongs to its number (`°`, `%`) is drawn with it, at its size.
- A picture holds letters as shapes, not text, so a test cannot read what was drawn.
  Count the shapes (`<use ` in the SVG) against the same tile without the words in
  question.
- To ask a real relay what a tile would say without saving anything, call
  `homes_tile_programs.try_on_relay(device_id, home_id, source, {})` from the debug
  connector. That is how the faults above were found.
- iCloud leaves copies beside files it cannot reconcile ("batteries 2.js"), and
  `git add -A` commits them. Five reached a branch. The isolation test now fails on a
  copy in either folder; look at `git status` before adding everything.
- `relay_pull_logs` does not work on the managed relay. The build a relay runs is in
  the WebSocket connect line in Cloud Logging (`app_build=<commit>`).

### Files

| File | Purpose |
|------|---------|
| `Sources/VirtualCamera/HAPAccessoryServer.swift` | The accessory protocol: pairing, sessions, the list, the front door |
| `Sources/VirtualCamera/VirtualCamera.swift` | `VirtualBridge`: one pairing, any number of items, what it remembers |
| `Sources/VirtualCamera/AppleHomeItems.swift` | Tiles, switches, sensors, modes, numbers; which accessories are Homecast's own |
| `Sources/VirtualCamera/LiveStill.swift` | Live video of a still picture, direct or through the front door |
| `Sources/VirtualCamera/AppleHomeKept.swift` | What a Mac keeps on disk for each bridge, hosted or stopped; forgetting one |
| `Sources/Server/AppleHomeManager.swift` | One bridge per home: told what to host, reports how it stands |
| `Sources/Server/AppleHomeAnnouncer.swift` | The announcement made on a bridge's behalf; Apple's sheet |
| `scripts/virtual-camera/main.swift` | Command-line harness built from the same files (`HOMECAST_FRONT_DOOR` hosts through a front door) |

Bridge methods: `appleHome.serveAll|serve|stop|setThings|setValue|setPicture|setOwnSerials|status|rooms`
(a relay hosting; `stop` means the bridge was removed and is forgotten), `appleHome.announce|stopAnnouncing|addAccessory|readiness` (a device in
the house). Events: `appleHome.changed`, `appleHome.write`.

Not yet tried on real devices: hosting from inside the app (every measurement used the
harness), Apple's sheet opened from inside Homecast, and the app woken by a push to
announce.

### One bridge, many accessories (measured 2026-12-05)

`VirtualBridge.setItems(_:)` replaces what the bridge holds. A home that has the bridge
reads the new list and adds or removes accessories itself: a camera appeared in Apple
Home 8 seconds after it was listed and left 13 seconds after it was dropped, with nobody
near a phone. 146 accessories on one bridge were accepted (Apple's limit is 150); adding
110 at once took 13 seconds.

What that makes true, and each of these was seen rather than read:

- **A removed accessory loses its room.** Apple Home keeps its identity
  (`uniqueIdentifier` is the same when it returns) but it comes back in the bridge's
  room, and anything in Apple Home that used it has lost it. So "hide" and "remove" are
  the same thing and neither is free.
- **So the bridge must start with the list it had.** If it ever comes up holding fewer
  items than the home knows, Apple Home deletes the missing ones within about 12
  seconds. The list has to be kept by the Mac, in full, and be in place before
  `start()`. It cannot wait for the web app to load and say what the tiles are. A bridge
  that is simply not running is harmless: stopped for over a minute, all 46 accessories
  read "No Response", none was removed, and they were back in their rooms within
  seconds of it starting.
- **An item's number is its own for ever.** `bridge.items.json` never gives a number to
  something else, including after the item is removed.
- **Homecast can put an accessory in its room.** The relay Mac has HomeKit access, and
  `HMHome.assignAccessory(_:to:)` works on our own bridged accessories (a probe signed as
  Homecast moved two). That is how a tile lands in the right room when it is added, and
  how its room can be put back after a removal.
- **A rename follows until a person renames it.** A new name reaches Apple Home in
  seconds, because names are part of the fingerprint below. Once someone renames the
  accessory in Apple Home, theirs wins and ours is ignored.
- **The relay will see its own accessories.** They are part of the home, so
  `HomeKitManager` lists them like any other: without a filter (manufacturer `Homecast`,
  serial starting with the bridge's id) a virtual switch shows twice in Homecast,
  publishes twice to MQTT, and a write can echo. Nothing filters them yet.
- **Events reach only controllers that are connected.** A phone or a Mac hangs up after
  five idle seconds, so a doorbell press with nobody connected is told to nobody (the
  trace says `sent to 0 controller(s)`). A home hub stays connected. Notifications,
  Apple automations that start from one of our sensors, and viewing away from home all
  need a hub, and **none of those has been tried**: there was no hub on the test network.
  Apple will not even create such an automation without one (`HMErrorDomain 91`, "No
  HomeHub"). A scene needs no hub: one made in the test home set a bridged switch when run.

Other kinds, tried in the harness only (`scripts/virtual-camera/main.swift`), all accepted
by Apple Home with the right service and value: switch, outlet, button, doorbell on a
camera, motion, occupancy, contact, leak, smoke, temperature, humidity, light, air
quality, CO2, lightbulb with brightness, thermostat, valve, fan, window covering, lock,
garage door, security system, and several switches in one accessory. Values set from the
Apple side reached the bridge. Two things found on the way:

- Since iOS 16 Home names every service after its accessory. A switch inside a
  multi-switch accessory needs **Configured Name** (`E3`) as well as Name, or all of
  them are called the same thing.
- Locks, garage doors and security systems are refused, read and write, with
  `HMErrorCodeDeviceLocked` (82) while the device asking is locked. That is Apple's
  guard on those kinds, not a fault in the accessory.

### Opening a tile: an experiment, in the harness only

Opening a camera tile asks for live video. As the app is built, the camera answers the
setup request with an error and Apple gives up within a tenth of a second
(`HMErrorDomain 14` from `HMCameraStreamControl`), rather than hanging.

**Error 14 is `HMErrorCodeAccessoryIsBusy`, and the Home app says so.** Seen by a person on
2026-12-06: a tile that declines shows a message that the camera is in use and can be
viewed by one device at a time. The trace for it is four or five setup requests to the
same camera inside a second, each declined and each followed by Apple's "end". So a
decline is not a quiet no: every tile in the app as built would open to a message that
is untrue. Live video is therefore part of the feature, not an extra. Whether the other
statuses a camera may answer with (`busy` is 1, we send 2) read any better has not been
tried.

`scripts/virtual-camera/LiveStill.swift` answers it instead, with the tile's own picture
sent as H.264 at four frames a second: VideoToolbox for the encoding, RFC 6184
packetisation, and SRTP/SRTCP written out by hand because nothing in the SDK does them
(its key derivation is checked against RFC 3711's vectors: `hap-harness x
--srtp-self-test`). An item listed with `"live": true` uses it. Apple started the stream,
kept it open for as long as it was wanted, and its receiver reports, which only open with
the session's keys, said it had accepted 565 of the 567 packets sent and lost none.

**Nobody has seen it in the Home app.** The Mac's screen was locked when it ran, and a
photograph of the `HMCameraView` comes out blank either way. What stands in for a look:
`--stream-self-test <out.png>` runs the real encoder and packetiser, puts the packets
back together as a receiver would, decodes them and writes the picture, and the picture
is right. `check.sh` runs both self-tests. So the stream carries the picture and Apple
accepts the stream; the one link not yet seen is the Home app drawing it.

Left running (2026-12-05), one stream lasted 2 hours 5 minutes and 119,763 packets with
none lost, while Apple also fetched a picture from each of 26 cameras every 30 seconds:
6,526 pictures, none failed, memory between 100 and 175 MB with no steady climb. That
stream crossed the 16-bit sequence wrap, which is where SRTP's rollover counter comes
in. **The counter belongs to the stream, not the streamer:** each stream has new keys and
the home counts wraps from nought, so `startLocked` resets it. Before that fix a stream
opened after one of 65,536 packets or more would have failed every packet's check. The
fix has not been run against Apple; `LIVE_FIRST_SEQUENCE=65500` starts the counter just
short of the wrap so that takes seconds instead of an hour.

A controller that vanishes never says "end", so the streamer stops itself after thirty
seconds without a receiver report.

**The still and the video are seen in different places, so they can be different drawings.**
A room's Cameras strip in the Mac's Home app shows the still, cropped to fill its cell from
the centre: a tall cell (about 4:3) keeps the middle three quarters of the width, a short
one (about 8:3) the middle two thirds of the height, and the picture's age is printed over
the bottom left (measured from a screenshot, 2026-12-06; the request is 1280x720 whatever
the cell). A drawing that uses the whole frame is cut off there. So the still should keep
everything inside the centre 960x480 of 1280x720, clear of that corner, and the video,
which is what an opened tile shows, can use the whole frame. The harness does this with
an item's `"glance"` path. What an iPhone crops has not been measured.

The app reaches it through one seam: `BridgedItem.camera(…, streamer:)` and the
`VirtualCameraStreamer` protocol. With no streamer, which is all the app passes, a camera
declines exactly as before. Moving the experiment into the app means doing AES counter
mode without CommonCrypto if `Sources/VirtualCamera/` is to keep its four dependencies.

### What Apple Home insists on (found on a real iPhone, 2026-12-05)

**Home pairs with a thinly declared camera and then never asks it for a picture.** The
tile reads "No Response" and nothing in the pairing fails. Declared with one stream,
three sizes at 15 frames a second and no microphone, Home paired, read the description,
wrote "active", and went quiet; so did a hap-nodejs camera declared the same way. Declared
the way homebridge-camera-ffmpeg declares one — two stream services, eleven sizes at 30
frames a second, AAC-ELD audio and the Microphone service that comes with it — Home
fetched a still within seconds and then every ten. Which of those differences it actually
requires has not been separated; keep all of them. A home hub is **not** needed for this:
it was measured in a new home with none.

**Numbers are positions, and a home remembers them.** Every service and characteristic
gets its instance id from where it sits in the list in `VirtualCamera.swift`. Inserting
one above existing entries renumbers what follows, and a home that already holds the
camera then stops asking for pictures. Add new services at the end and new
characteristics at the end of their service.

**A changed declaration has to be announced.** A controller rereads what an accessory
offers only when the configuration number in its Bonjour record goes up. The server keeps
a fingerprint of the declaration in the identity file and raises the number itself when
a paired accessory starts with a different one, so a Homecast update that changes the
camera reaches homes that already have it. The fingerprint is the shape and the names,
and no other value: a temperature changing must not move the number, a rename must.

**What is normal and looks like a fault.** A controller hangs up five seconds after its
last request and reconnects when it wants something; that is Apple's idle timer.

**Seeing what happened.** `VirtualCamera.trace` reports every connection, request and
reply without their contents. It is off in the app (a home polls) and on in the harness.
On the Mac, Apple's side is visible with
`/usr/bin/log stream --level debug --predicate 'process == "homed" AND subsystem == "com.apple.HomeKit"'`
— the full path matters, `log` alone is a zsh builtin that prints nothing, and these
lines are not kept, so `log show` afterwards finds none. A phone that sits on "setting
up" with **no connection in the trace** cannot reach the Mac: guest and hotel Wi-Fi pass
the announcement and block the connection.

### Nothing here depends on the app, on purpose

`Sources/VirtualCamera/` uses Foundation, CryptoKit, Network and Core Graphics only. That
is what lets the same files build three ways: into the app, into the `VirtualCameraCore`
package target for `swift test`, and into a command-line harness. CryptoKit has no
big-integer arithmetic and SRP needs a 3072-bit modular exponentiation, so
`HAPMontgomery` supplies exactly that and no more.

The answer key is not ours. The unit tests compare against values produced by
fast-srp-hap and hap-nodejs, and `scripts/virtual-camera/check.sh` has a controller built
on those libraries pair with the real server, open a session and fetch a picture. Run it
after any change to pairing or framing; it needs Homebridge installed for its libraries
and is not part of CI. What neither covers is Apple's own Home app, which is the only
judge that matters: check a change on a real iPhone before calling it working. Both
passed while Home was showing "No Response".

## Cameras are a managed-relay feature

Camera stills and live view come from the relay's **engine window** (`CameraEngine.swift`):
a second, always-ordered-in Mac window that the `HMCameraView`s render into and that the
relay captures through the window server. It exists **only on a cloud-managed relay** — a
Mac Homecast operates. A customer's own Mac never opens it, whether it is a self-hosted
primary, a standby, or Community, and refuses every `camera.*` bridge method with
`CAMERA_UNAVAILABLE`.

The Swift side cannot tell the two apart: the only difference is the account signed in.
So the web app decides and tells it — `hooks/useCameraEngine.ts` calls
`camera.engine.set {enabled}` once the user is known, `enabled` iff
`accountType === 'managed'`. The Mac keeps the answer in UserDefaults
(`AppConfig.cameraEngineEnabled`) so the next launch opens the window before the page has
loaded, and clears it on the web's `logout` message. An off **orders the window out**
through the AppKit plugin (`closeEngineWindow`), the same route that pins it —
`requestSceneSessionDestruction` is a silent no-op on Catalyst, measured 2026-09-18. A
hidden window is still a window, so the bridge's refusal while the flag is off is what keeps
it from ever being captured.

The per-home gate is `isCloudManagedHome(home, accountType)` (`lib/camera-snapshot.ts`):
`home.isCloudManaged` — which the cloud sets **only on membership rows**, so the managed
relay's own account (which *owns* those homes) is recognised by its `accountType` instead.
The plan is deliberately not consulted: Standard covers a relay on your own Mac as well as
the cloud relay, so paying says nothing about which one a home is on. The Cameras settings
page is offered for these homes and no others; the cloud refuses camera requests and the
`camerasEnabled` toggle for every other home.

## Plans

Three versions, and only one of them is paid:

| Version | Account | Relay | Limits |
|---------|---------|-------|--------|
| **Community** | none | your own Mac, local network only | none |
| **Basic** (`accountType: 'free'`) | Homecast Cloud | your own Mac | 10 accessories, ad-supported |
| **Standard** (`'standard'`) | Homecast Cloud | your own Mac **or** the cloud relay | none |

There used to be a second paid plan, Cloud, and it was the only one with the cloud relay.
It was merged into Standard. Accounts that bought it still report `accountType: 'cloud'`
until their row is rewritten, so **`cloud` and `standard` mean the same thing** — use
`isPaidPlan()` (`app-web/src/lib/plan.ts`; `homecast/plans.py` on the server) and never
branch on which of the two it is.

**The plan does not say whose relay a home is on.** That used to be read off
`accountType === 'cloud'`; it now comes from the home (`isCloudManaged`, the server's
serving `kind`) and, as the fallback that survives Local Mode and a cloud outage, from the
account's cloud-relay enrolments (`app-web/src/lib/cloud-relay-homes.ts`).

Capacity on the cloud relays gates **adding a home**, never checkout: someone can always
buy Standard and run their own Mac. The web price is one Stripe price in two currencies
(£7.99 in the UK, $9.99 elsewhere; `app-web/src/lib/pricing.ts` must match it); the
App Store sells `cloud.homecast.app.standard.monthly` and the server reads the retired
`…cloud.monthly` product as Standard too.

## The home page is the app

The hero on `homecast.cloud` is not a picture of the dashboard. It is the dashboard:
`app-web/src/pages/Index.tsx` frames `/demo`, where the real app runs with the real Agent panel open,
on a made-up home. A visitor can press anything.

**Demo mode is decided before the app starts, and cannot be half on.** An inline script at
the top of `index.html` acts only at `/demo`: it replaces `localStorage` and
`sessionStorage` with in-memory ones (so a signed-in visitor's real token and cache on the
same origin are never read or written), switches analytics off, and writes a content
policy limiting the page to its own origin. `isDemo` (`app-web/src/demo/mode.ts`) is true only if
the path is `/demo` **and** that storage took; otherwise the route is a 404. Do not test
`isDemo` loosely or set the flag anywhere else.

**It is also first run's way in for someone with nothing to connect yet.** The welcome
question's fourth answer, **None of these yet**, navigates to `/demo` (`app-web/src/demo/entry.ts`),
the same sandbox — so nothing in it can reach the person's own session, server or relay,
and everything is thrown away on exit. `DemoHomeBar` (`components/layout/DemoHomeBar.tsx`)
draws **Demo home** and **Connect yours ›**, which replaces the location with `/portal` and
the question again. Not offered in the Mac app (it is the relay) or Community (no `/demo`).

Nothing leaves the page. Three seams answer what the app would have sent:

| Seam | Answers | From |
|------|---------|------|
| `demoLink`, first in the Apollo chain | every GraphQL operation | `app-web/src/demo/backend.ts` |
| `DemoWebSocket`, chosen in `app-web/src/server/websocket.ts` | relay requests and broadcasts | `app-web/src/demo/backend.ts` |
| `installDemoFetch` (`app-web/src/demo/fetch.ts`) | the few direct `fetch` calls (Agent settings, uploads, reports) | the sandbox, or a plain refusal |

The sandbox is **stateful**: a collection, scene, automation, share link or virtual
accessory a visitor makes is there on the next read. Whatever needs a real account behind
it (a password, a payment, deleting the account) answers `DEMO_ONLY`, a sentence saying
this is a demo, so nothing appears to have failed.

**A new GraphQL operation must be answered on the demo.** `app-web/src/demo/__tests__/coverage.test.ts`
reads `app-web/src/lib/graphql/queries.ts` and `mutations.ts` and fails for any operation that has no
answer, or whose answer lacks a field the document selects, unless it is listed there as
unreachable with a reason. An answer read through a fragment needs its `__typename`, or
Apollo drops the fragment's fields.

**Agent on the demo reads nobody's words.** There is no model behind it. The panel takes an
optional `demo` source (`components/agent/demo.ts` in homecast-cloud) in place of the
server: a fixed list of requests, each a button that sends an **id**, answered by
`app-web/src/demo/agent.ts` from the sandbox in the server's own message shapes. The message box is
replaced by a link to sign up. Keep it that way: mapping typed text to a scripted answer
would be exactly the word matching the workspace rules forbid.

The frame (`app-web/src/components/marketing/home/RealApp.tsx`) lays the app out at 1280 wide so Agent
has its docked column, scales it down only when the window is narrower, and keeps it out
of sight until it has stopped moving. One frame serves both shapes: the Desktop / Mobile
switch only changes the room the app is given.

## Cloud Features (`@homecast/cloud`)

Cloud-specific UI components (admin panel, billing, cloud relay management) live in the `homecast-cloud` repo's `app-web/` package. The Vite alias `@homecast/cloud` resolves to `src/cloud/index.ts` if present (copied in by CI during cloud builds), otherwise falls back to `src/cloud-stub.ts` which exports `CLOUD_AVAILABLE = false`.

**Community builds use the stub by default** — no `src/cloud/` directory exists in this repo.

## Deployment & Environments

The web app (`app-web/`) runs in **two different ways** depending on mode:

| Mode | Where web app loads from | How to deploy |
|------|-------------------------|---------------|
| **Community** | Bundled in Mac app (`Resources/web-dist/`) | `./scripts/bundle-web-app.sh` → rebuild Mac app |
| **Cloud** | Served from Firebase Hosting (`homecast.cloud`) | Merge to `app-web` main → CI ships it to production |

### Cloud deployment pipeline

**A merge to `app-web` main goes to production.** There is no promotion step and no
human in the loop, and by default production does not wait for staging:

```
app-web push to main
  → tests (typecheck, vitest --coverage, build, browser) — skipped when this exact
    content already passed on its pull request; the dispatch below is gated on one or the other
  → "Deploy Web App to Staging" on homecast-cloud: one build, deployed to
    homecast.cloud and staging.homecast.cloud in the same job, each checked to be serving it
  → "Deploy Web App to Production" runs as the record only: already there, nothing to do
```

**Tests are not run twice.** GitHub tests a pull request as it would look merged into
main, and the web CI records every tree that passes (`attest`, an artifact named
`tested-tree-<hash>`). When main has not moved between that run and the merge, the merged
commit has the same tree: main's run skips its tests (`attested`) and the deploy starts
at once — a few minutes from merge to production instead of about twenty. **When main
moved first the tree differs and the tests run on main as before**, so merge soon after
the pull request goes green, and rebase a stale one first if speed matters. The deploy
does not take the web workflow's word for it: `tested-web-source.py` in homecast-cloud
finds the record and checks the run behind it, and only a run from a branch of this
repo counts (a fork's pull request runs its own copy of the workflow).

**Staging first, when a change wants it.** Put this line, on its own, in the squash
commit's message when merging (web or cloud):

```
Web-Deploy: staging-first
```

Staging is then deployed and checked alone, and "Deploy Web App to Production" promotes
that exact build afterwards — the old chain. It holds for every commit production does
not have yet, so a later merge cannot carry a staged change straight out.

A hand-run staging deploy stays on staging until promoted. To ship or roll back by hand:
`gh workflow run "Deploy Web App to Production" --repo parob/homecast-cloud -f confirm=deploy`
(`-f staging_run_id=RUN_ID` for an older build).

**Critical:** Changes to relay code (`src/relay/local-handler.ts`, `src/server/`) affect the Mac app's WKWebView behavior. In cloud mode, the Mac app loads this code from `homecast.cloud`, NOT from the local bundle — so a merge to main changes relay behaviour in production. Rebuilding the Mac app alone is NOT sufficient for cloud mode; conversely, a running relay keeps its old bundle until the app **restarts**.

**The server now follows too, but not at the same speed.** A merge to `homecast-cloud`
main ships the server to production on its own — gated on Server Tests passing and on
staging carrying and serving that exact commit — so there is no promotion step there
either. It is simply *slower* than the web: a Cloud Build, a staging rollout, health
checks, then a second rollout, against the web's build-and-release.

So the ordering rule survives automation: **a web change that needs new API surface must
not be merged until the server carrying it is in production** — merged is not deployed.
Check before merging the web half:

```bash
curl -s https://api.homecast.cloud/ -H 'Content-Type: application/json' \
  -d '{"query":"{ __type(name:\"HistorySeriesData\"){fields{name}} }"}'
```

Better still, gate the web half so it degrades when the field is missing; that is the
only version that survives both halves being merged together. On 2026-09-05 they were
merged 23 seconds apart, the web won the race, and `GetHistory` failed validation —
every history chart and the whole Analytics surface went empty for cloud users until
the server landed.

### Verify deployment

**`version.json` reports the `homecast-cloud` commit, not the web content** — it can be
unchanged by a web deploy, or change without one. To prove *specific code* shipped, grep the
served bundle for a symbol only your change introduces:

```bash
ENTRY=$(curl -s https://homecast.cloud/ | grep -oE '/assets/index-[A-Za-z0-9_-]+\.js' | head -1)
curl -s "https://homecast.cloud$ENTRY" | grep -c "YourNewSymbol"   # 1 = shipped
```

Lazy route chunks aren't linked from `index.html` — find the chunk name inside the entry JS
first (e.g. `grep -oE 'Dashboard-[A-Za-z0-9_-]+\.js'`), then fetch that.

```bash
# version.json = homecast-cloud SHA (useful for the server, not the web bundle)
curl -s https://homecast.cloud/version.json
curl -s https://staging.homecast.cloud/version.json

# Check CI status
# The staging workflow is the one that deploys both; the production one is the record
# (and the deploy itself, for a staging-first change).
cd ~/Documents/GitHub/homecast-cloud && gh run list --workflow "Deploy Web App to Staging" --limit 3
```

### Environments

| Environment | Web App | API Server | Mac App Relay |
|-------------|---------|------------|---------------|
| **Production** | `homecast.cloud` | `api.homecast.cloud` | Connects via WS to `api.homecast.cloud`, loads UI from `homecast.cloud` |
| **Staging** | `staging.homecast.cloud` | `staging.api.homecast.cloud` | Connects via WS to `staging.api.homecast.cloud`, loads UI from `staging.homecast.cloud` |
| **Community** | Bundled in Mac app | N/A (all local) | Serves from `localhost:5656`, uses bundled `web-dist/` |

The Mac app's environment is set via `AppConfig.isStaging` (UserDefaults) and `AppConfig.isCommunity`. The relay MUST be connected to the same environment that the client (HA, browser) is using.

## Releasing the apps

The web app and server deploy continuously (above). The **apps do not** — they ship through
Apple and Google review, on their own version numbers.

### Never trust the local version number

Both stores reject a build whose number doesn't exceed everything previously uploaded, and
both local files drift from reality. Query the store, every time:

```bash
# Apple — highest build ever uploaded, across BOTH platforms (they share a numbering train)
#   ASC API, ES256 JWT from ~/.appstoreconnect/private_keys/AuthKey_MCT467448G.p8
#   issuer 69a6de76-2a9a-47e3-e053-5b8c7c11a4d1, app id 6759559232
#   GET /v1/builds?filter[app]=6759559232&sort=-uploadedDate&include=preReleaseVersion

# Google — live versionCode per track (needs PLAY_JSON_KEY, see scripts/play/README.md)
#   POST .../edits then GET .../edits/{id}/tracks
```

`app-android-windows-linux/src-tauri/gen/android/tauri.properties` is **not** regenerated by a
normal build and goes stale — it read `1.0.1 / 1000001` while Play production was actually
serving `1001001`. Tauri's versionCode is `major*1000000 + minor*1000 + patch`.

### Mac + iOS (App Store / TestFlight)

1. Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Homecast.xcodeproj/project.pbxproj`.
   They appear **6× each** (3 targets × Debug/Release). `grep -c` to confirm the count rather
   than trusting this number — every new target adds two more, and an app-extension version that
   doesn't match the app gets the upload **rejected**. Finish with `plutil -lint project.pbxproj`.

   The drift is real and it is not small: on 2026-08-26 the file said **53** while the highest
   build Apple had was **56**, so the next usable number was 57 and anything lower would have
   been rejected on upload. Nothing keeps the file in step with the store — the build number is
   not the previous number plus one, it is *the store's highest* plus one, across **both**
   platforms. Query it (above) before every release.
2. Bundle the web app: `./scripts/bundle-web-app.sh`. ⚠️ That script builds from your **working
   tree**. If it contains unfinished work, that work ships inside the binary for Community-mode
   users. To bundle only committed code, build in a clean worktree and copy `dist/` to
   `Resources/web-dist/` yourself:
   ```bash
   git -C app-web worktree add --detach /tmp/web-clean origin/main
   ln -s "$PWD/app-web/node_modules" /tmp/web-clean/node_modules
   (cd /tmp/web-clean && npm run build)
   rm -rf app-ios-macos/Resources/web-dist && cp -r /tmp/web-clean/dist app-ios-macos/Resources/web-dist
   ```
3. Archive **each platform separately, never in parallel** — concurrent `xcodebuild archive`
   runs share DerivedData and corrupt each other's intermediates:
   `-destination 'generic/platform=macOS,variant=Mac Catalyst'` then `'generic/platform=iOS'`.
   Delete any stale `build/*.xcarchive` first so you can't export yesterday's build.
4. Export with `ExportOptions.plist` (`app-store`, team `3HMH4559WD`), then upload with
   `xcrun altool --upload-app -t <macos|ios> --apiKey MCT467448G --apiIssuer <ISSUER>`.
5. TestFlight needs nothing further for internal testers. The App Store needs the
   appStoreVersion → build → localization → reviewSubmission dance via the ASC API.

**Only the native Swift code needs a release.** In cloud mode the app loads its UI from
`homecast.cloud`, so web fixes reach installed apps without one — but the WKWebView keeps its
old bundle until the **app restarts**, so "I deployed and nothing changed" usually means the
relay hasn't been restarted.

**CI builds both Mac Catalyst and iOS** (`ci.yml`), because they are different compilations
and it used to build only the first. Anything behind `#if targetEnvironment(macCatalyst)` —
which is most of the relay — is absent on iOS, so an unguarded reference to it passed CI and
failed only at the App Store archive. That cost build 57 on 2026-08-26 (`cannot find
'relayWSBridge' in scope`, after a green run). Both are unsigned compile checks; signing and
upload stay in `testflight.yml`.

### Reproducing iOS reports from the cloud routine

The routine's sandbox being Linux does **not** mean an iOS report is untestable.
Push a test-first `ios-repro/<issue>-<description>` branch in `parob/homecast`:
`.github/workflows/ios-reproduction.yml` builds and runs the actual app with
XCTest UI automation on a hosted Mac. It keeps screenshots, a screen recording,
accessibility trees, logs, and `.xcresult` on failure as well as success. No
Actions dispatch, TestFlight upload, Apple credentials, or merge is needed.

Read **[app-ios-macos/UITests/README.md](app-ios-macos/UITests/README.md)** before
classifying a native UI report as `needs-device-check`. Add an issue-specific
reproduction first, push it, inspect the failing run, then fix and rerun the
same scenario. The included local-page smoke test only proves the harness and
native bridge work; it is not verification of another report. Cite the actual
native/web revisions and simulator OS with before/after evidence. An unavailable
reported OS, real HomeKit requirement, or inaccessible artifact is a specific
remaining limitation, not a reason to claim the issue was reproduced or fixed.
The production debug connector stays read-only.

Local equivalent: `python3 app-ios-macos/scripts/reproduce-ios.py --output /tmp/homecast-repro`.
The default fixture needs no account; a reproduction may select a web revision
and test/OS through `.github/ios-repro.json`. Evidence expires after 30 days;
copy selected media through the existing report-attachment path for permanent
inline previews. Keep unverified fixes draft; opening a PR never authorizes a
release or a merge.

### Triggering a build from a GitHub App token (the issue routine)

**The routine ships a build by editing a file, because it cannot call an API.**

`gh workflow run testflight.yml …` needs **Actions: write**. The routine acts through a
GitHub App whose token has **Contents: write** (it pushes branches and opens PRs) but not
that, so it gets `403 Resource not accessible by integration`.

`repository_dispatch` was added to work around that, on the theory that creating a dispatch
event needs only Contents: write. That is true of the token and **beside the point** — the
routine has no route to `api.github.com` at all. Every call it makes goes through the GitHub
MCP server, which exposes no repository-dispatch tool, and a direct request never reaches
GitHub:

```
$ curl https://api.github.com/repos/parob/homecast
403 {"message":"GitHub access is not enabled for this session."}
```

So **neither dispatch trigger is reachable, whatever the token holds**. Don't reach for
`repository_dispatch` from a routine and expect it to work; it is kept only for a caller that
really can POST. The one write primitive the routine has is a **git push**, so `testflight.yml`
also triggers on a push to `main` touching `.github/ship/testflight.json`:

```json
{"confirm": "ship", "platforms": "both", "notes": "why", "requested_at": "2026-08-31T00:00:00Z"}
```

The routine opens a PR editing that file; **merging the PR starts the build**. A human still
grants every ship — the routine can only ask. `requested_at` is what makes two identical ships
two distinct pushes. Set `confirm` to anything but `ship` to disarm the file without deleting
it: that is a clean no-op, not a failed run. See `.github/ship/README.md`.

Deliberately **not** a `ship/**` branch trigger, which would need no merge: GitHub runs the
workflow file from the ref that triggered it, so a pushed branch would control the workflow
that uploads to Apple. Triggering on `main` means the workflow is always main's reviewed copy.

All three doors are validated identically by the `gate` job, which resolves `confirm`,
`platforms` and `notes` from whichever place they arrived in and hands `build` one answer.

**Android has no ship file yet.** `play.yml` still listens only for the two dispatch triggers,
so the routine cannot start it either; mirror this pattern when an Android build is blocked.

### Why CI does not create a certificate per build

Automatic signing on an empty keychain makes Xcode mint a **new Development certificate via
the ASC API for every build** — that is how the account once hit Apple's certificate cap
(eleven, ten of them `Created via API`). The cleanup that followed then emailed the account
holder *"null null has revoked your certificate"* after every run; "null null" is Apple's
template failing to name an API key.

So `testflight.yml` restores a **CI-only Development certificate** into a temporary keychain
before archiving (`IOS_SIGNING_CERT_P12` + `IOS_SIGNING_CERT_PASSWORD`). A certificate already
in the keychain is reused rather than replaced, so nothing is created and nothing needs
revoking. It signs the **archive** only; the uploaded build is re-signed at export with the
cloud-managed distribution certificate Apple holds.

**It expires 2027-09-02.** To reissue: generate a key and CSR, `POST /v1/certificates` with
`certificateType: DEVELOPMENT`, build a `.p12` from the key plus the returned certificate and
the WWDR G3 intermediate, then replace both secrets. Revoke the old one afterwards — it is
separate from any laptop identity, which is the point of it being CI-only.

### Android (Play)

```bash
cd app-android-windows-linux
export PLAY_JSON_KEY=~/.config/play/homecast-play-publisher.json
PLAY_TRACK=internal PLAY_NOTES="..." npm run play:release   # default track is internal
```

See `scripts/play/README.md` for credential setup. Do **not** run `tauri android init` — it
regenerates `MainActivity.kt` and `AndroidManifest.xml`, both of which are hand-edited and
committed.

## License

MIT — see [LICENSE](LICENSE).
