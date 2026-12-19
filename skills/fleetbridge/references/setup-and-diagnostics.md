# Setup and diagnostics

## Hub, collectors, and clients

The hub is a per-user macOS background service. Wokintosh manages machines, published Agent lists, local dashboard widgets, and mobile publishing. Commandore uses private pairing and displays published Agents, System, Now Playing, usage, and issues where the client's build supports them. Collectors run on macOS and Linux. Use the established SSH destination and installed collector for each machine.

- Read the installed runtime with `fleetbridge --version` and obtain redacted service health with `fleetbridge status --data-dir "$HOME/Library/Application Support/FleetBridge/data"` on the hub.
- Run `wokintosh-agent snapshot --json` on the relevant collector to inspect its original source observation. Share redacted fields when diagnosing.
- Check collector and provider versions and [provider setup](https://github.com/anandman/fleetbridge/blob/main/docs/PROVIDERS.md) before changing a provider integration. Rex/OSC, hooks, and passive discovery supply different evidence. Hook installation and managed-observer refresh are explicit setup actions. Preserve current sessions while diagnosing.
- Use the installed app's version-matched packaging workflow for updates. Keep hub state, signing identity, pairing, and source settings intact. Use a private temporary profile for standalone tests.

## Source configuration

| Feature | Setup and health evidence |
| --- | --- |
| Apple Music | Open FleetBridge Sources as the source user, connect Apple Music, grant Automation, and choose sharing and playback preferences. Enable the login item for background collection. Select which computers publish to mobile in Wokintosh |
| Linux playback | Use the source user's MPRIS session. `wokintosh-agent now-playing-source status` shows readiness. `enable` and optional `--allow-controls` change that user's sharing |
| Sonos | On Sonos-enabled builds, use the hub's Sonos configuration and an authorized FleetBridge Sources app. Verify group rows and current control IDs in the Device Widget feed |
| Calendar | Connect Calendar in FleetBridge Sources, grant access, and select calendars if sharing is intended. Read selected calendars through the desktop client or collectors' shared-source data |
| Weather | Configure locations and units in Wokintosh. The service fetches forecasts for configured locations and searches locations through its local administration interface |
| Subscription usage | Opt in with `wokintosh-agent usage-source enable` on a configured CodexBar source. Check the CLI or its eligible local usage cache, then the hub's usage feed |
| Gitea | Enroll boards with a scoped read credential in owner-only `gitea-issues.json`. Use the canonical Gitea origin for issue links and the optional feed prefix for read requests |
| Notifications | Configure APNs for the actual Commandore build, environment, and team. Follow the repository's push setup, then check the device's alert preferences and registration receipt |

The repository [README](https://github.com/anandman/fleetbridge/blob/main/README.md) documents these setups. Check the deployed runtime, collector, and client versions independently.

### Sonos and private widget publishing

On Sonos-enabled deployments, the hub's private data directory holds an owner-only `sonos.json` file with one to four private IPv4 speaker `seeds`. A compatible FleetBridge Sources app needs macOS **Local Network** access on the hub. On builds with Sonos playback, `"allowControls":true` enables commands for the published groups. A build with the dedicated private playback listener can use a separate opt-in `tailnet-music-access.json` with `{"port":8788,"allowSonos":true}` to bind it to loopback. Forward only the exact music-actions path from the configured private HTTPS proxy. Check the installed build before provisioning this route.

The owner-only `widget-read-access.json` lists the feeds that can be read without a pairing token. To expose all four reads to the authorized private widget audience, add the following allowlist on the hub and configure the private proxy to forward each intended path. To require pairing for a specific read, leave its name out of the allowlist.

```json
{"withoutToken":["widgets","device-widgets","usage","gitea-issues"]}
```

A proxy can expose a narrower set of paths. The read policy covers GET and HEAD. The dedicated Sonos playback route has its own configuration. Local administration uses its own loopback listener and credential. The per-user data directory, service registry, pairing material, and APNs and Gitea settings belong outside source control.

## Troubleshoot from the source to the client

1. Confirm the deployment's URL and installed versions. Try a safe GET on the same origin as the client.
2. Compare source readings with the published feed. If a row is absent, check source sharing, publishing selection, permission on the collector or hub, and proxy mounts. If it is stale or offline, compare the original observation time.
3. For playback, inspect the selected feed row and the button's actual request. Check that it uses the playback path, a JSON POST, and matching live IDs. A wrong path can fail before a playback callback runs. An eligible paused source remains selectable.
4. For an unconfirmed command, compare the HTTP result with a fresh observation. Builds with playback diagnostics may log receipts on the dedicated listener. Check for an HTTP response or network error on the client when the listener shows no receipt.
5. For alerts, distinguish a current feed, a valid device registration, configured APNs, and presentation on the device. For navigation, distinguish the published session row, collector route lookup, and opening the link on the client.

For authorized local integrations, the [service client](https://github.com/anandman/fleetbridge/blob/main/Sources/FleetBridgeCore/ServiceClient.swift) and [HTTP router](https://github.com/anandman/fleetbridge/blob/main/Sources/FleetBridgeRuntime/ServiceHTTP.swift) define the administration interface. Use its redacted CLI when that suffices. Local endpoints cover health and state, shared and local Now Playing, usage, weather and location search, configuration, and agent bookkeeping. Keep administrative access on loopback.

| Local capability | Interface |
| --- | --- |
| Health and state | `GET /v1/status`, `GET /v1/state` |
| Pairing and key rotation | `GET /v1/pairing`, `POST /v1/access-key` |
| Configuration and migration | `POST /v1/configuration` with the expected revision, and `POST /v1/migration` for the version-matched client's migration workflow |
| Desktop Now Playing | `GET` and `POST` on `/v1/now-playing` or `/v1/shared-now-playing`. Use the local `fleetbridge now-playing` CLI or the collector's trusted SSH client when applicable |
| Desktop usage and weather | `GET /v1/usage`, `GET` and `POST` on `/v1/weather`, `POST /v1/weather/search` |
| Local Agent controls | `POST /v1/agent-actions` with the local view and command |

Use explicit authorization before rotating keys, modifying configuration or migration state, installing hooks, changing source consent, or sending a control. Refer to the model and client implementation at the target version for the local request body.


### System history on a collector

The collector's `snapshot --json` command still returns the current `system` reading. History-capable collectors also keep a bounded local journal as snapshots run. To inspect that machine's recorded readings locally, run `wokintosh-agent system-history --json --range 24h`. The optional ranges are `1h`, `24h`, and `7d`. The hub imports the local journal for published machines and also records current observations from older collectors. See [Published API](published-api.md#current-system-and-system-history) for the separate HTTPS routes. Unobserved periods remain gaps.
