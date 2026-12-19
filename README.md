# FleetBridge

FleetBridge collects machine and coding-agent status and provides one shared agent-state authority for [Wokintosh](https://github.com/anandman/wokintosh) and [Commandore](https://github.com/anandman/commandore). The macOS background service keeps running when either client closes. No dashboard widget is required.

## Agent integrations

Use the [FleetBridge skill](skills/fleetbridge/SKILL.md) for agents, widgets, and automations. It covers the published feeds, playback and Agent controls, source setup, and diagnostics. Import the entire [skill folder](skills/fleetbridge) to keep its references together.

## What runs where

- **Service:** macOS 14+, Swift tools 6, Swift 5 language mode. One per-user LaunchAgent owns SSH connections, snapshots, review/manual-Blocked/background-role bookkeeping, independent Agent lists and private mobile publishing.
- **Collectors:** Python 3.10+ standard library, macOS or Linux. Observe Claude Code, Codex, Antigravity and OpenCode plus CPU, RAM and disks. Antigravity/OpenCode remain Untested. Collector and hook identifiers stay compatible with existing installations; polling never installs hooks.
- **Clients:** Wokintosh is the Mac dashboard. Commandore Alpha is the iPhone/iPad app and widgets. Both use the same state. Collectors automatically discover a running local Rex server on macOS and Linux and can read OSC 7501 status. Opt-in Needs You and Done push alerts are available in push-enabled Commandore builds.

FleetBridge collects machine, agent, Now Playing, Calendar, and weather data. FleetBridge Sources has macOS permission controls for Apple Music and Calendar and can start in the source user’s login session. Linux Now Playing uses MPRIS. The hub fetches weather for the dashboard's configured locations and keeps collecting while Wokintosh is closed.

## Packages and versions

`FleetBridgeCore` contains portable models, rendering/tracking, protocol-1 mobile contracts and clients. `FleetBridgeMacTransport` contains SSH/process/Python and explicit collector installation transport. `FleetBridgeRuntime` contains the authority, polling and HTTP service. `FleetBridgeHosting` installs and connects to the shared user service. `CollectorResources` contains the canonical Python collector. The `fleetbridge` executable is macOS-only; iOS clients depend only on Core.

Clients pin an immutable FleetBridge revision or release from `https://github.com/anandman/fleetbridge.git`. Minimum iOS/iPadOS version is 17. The original 0.1.0 release retains its `CommandoreCore` product through the old repository URL redirect. FleetBridge 0.3.7 bundles collector 2.1.9. Encrypted alert previews can identify a session for Commandore. The collector provides a private, on-demand Rex pane lookup for Mac navigation. The collector also keeps goal records compact and recovers older automatic records that included background tasks. Claude background handoffs keep a single active session and suppress mirrored completions from the original terminal. The collector snapshot and mobile protocols remain version 1.

## Automatic installation

Wokintosh bundles the service and collector from the same pinned checkout. On first live startup it installs to `~/Library/Application Support/FleetBridge/versions`, with private state under `data`, and loads `~/Library/LaunchAgents/dev.fleetbridge.service.plist`. It starts at login and restarts after a crash, without root. Compatible newer installations are reused; an older client cannot silently downgrade one. Installation verifies runtime signatures and manifest hashes before switching launch configuration, retaining the previous version for rollback.

First migration backs up legacy client inputs privately, preserves the publisher identity/access key, machines, review state and selected list IDs, then records a durable one-time receipt. A default **Fleet** list exists independently of the dashboard. Publishing stays off if it was off. A later client adopts established service state rather than importing its older layout. Setup exports do not contain service secrets, consent or bookkeeping.

## Interfaces and privacy

The service has two **loopback-only** listeners:

- Mobile: `127.0.0.1:8787`, existing `/wokintosh/v1/widgets` and `/wokintosh/v1/agent-actions` routes, plus `/wokintosh/v1/notifications`, `/wokintosh/v1/device-widgets`, `/wokintosh/v1/music-actions`, and `/wokintosh/v1/widget-refresh` for paired devices. Publish only over private Tailscale Serve HTTPS 9443. No Funnel. Publishing and remote bookkeeping controls are opt-in.
- Local administration: an ephemeral loopback port and a separate random credential in private `data/service.json`. The phone key cannot read administration/state/configuration or install collectors. Never expose this port through Serve.

Existing Tailscale configuration and pairing continue to work after migration. Credentials stay in Keychain. Bootstrap, registry, cache and state files are private; do not share them or commit them. The CLI `status` output omits credentials. Feed 1 MiB/action 16 KiB/admin-request 1 MiB limits and stale/idempotent action checks are enforced. State commits finish before successful acknowledgement. A disconnected source retains its original observation time and is reported offline.

### Widget feeds for trusted networks

To let Scriptable or a widget read selected feeds without a pairing key, create `widget-read-access.json` in the hub's private FleetBridge `data` directory, set its permissions to `0600`, and restart FleetBridge. For example, to share System and Now Playing:

```json
{"withoutToken":["device-widgets"]}
```

The eligible feed names are `device-widgets` (System and Now Playing), `widgets` (published Agent lists), `usage` (subscription usage), and `gitea-issues` (published issues). They correspond to `/wokintosh/v1/<name>` on the existing private HTTPS publisher. Each selected feed accepts `GET` and `HEAD` from anyone who can reach that publisher. Use this only with a trusted private proxy such as Tailscale Serve. FleetBridge still applies the existing selections for which data is published.

An absent file, an empty list, or invalid settings require pairing for all reads. Actions and administration always require their existing credentials. Commandore can continue using its current pairing. This file lives on the hub and is excluded from setup exports.

## Now Playing on Mac and Linux

A fleet with a Mac FleetBridge hub can read playback from Macs and MPRIS-compatible Linux players. Configure the source machine in Wokintosh's Machines tab and update its collector. Machines shows collector startup and Now Playing health independently.

- **Mac source.** Open FleetBridge Sources on the source Mac. Open Apple Music, connect it from the source app and approve the macOS Automation prompt. Enable playback control there if other desktop clients should be able to send commands. With startup enabled, the source app opens in the background when that account logs in.
- **Linux source.** From the account and session that owns your MPRIS player, run `wokintosh-agent now-playing-source enable`. The source starts as a systemd user service. Add `--allow-controls` to opt in to remote playback. Run `wokintosh-agent now-playing-source status` to inspect it. The source requires a systemd user session and `busctl`.

Select the machine in a Wokintosh Now Playing widget. On a Linux machine that can SSH into the FleetBridge hub's owner account, use the same collector as a desktop client. The listing includes source IDs, current track, playback state, and when each source last updated.

```sh
wokintosh-agent now-playing --hub example-hub
wokintosh-agent now-playing --hub example-hub --host-id SOURCE_ID --action pause
```

Available actions are `play`, `pause`, `next`, and `previous`. A source can enable metadata sharing on its own. It handles each requested action only while controls remain enabled and the selected source is current. The hub uses its local administration interface for these desktop requests. Linux reaches it through the existing trusted SSH login. No pairing or administration key needs to be copied to Linux. Native source settings stay on the source account and outside setup exports.

## Commandore Now Playing and System widgets

On the hub, select the sources in Wokintosh **Settings → iPhone & iPad**. The existing private pairing serves only the chosen Now Playing and System hosts. To permit playback from a paired device, enable it both on the source and in the hub’s publishing settings. System readings include CPU, memory, disk space and their observation time. Calendar and Weather stay in the desktop dashboard.

## Calendar and weather

To supply calendars on a Mac, open FleetBridge Sources on that Mac, connect Calendar, and grant full Calendar access when asked. Choose which calendars to share through the collector. Widgets on the same Mac can display locally available calendars without enabling sharing. Remote snapshots contain only selected calendars and upcoming event titles and times. The FleetBridge Sources login item continues collection when Wokintosh is closed.

Add or edit a Weather widget in Wokintosh to choose a location and units. FleetBridge remembers those choices privately and reads forecasts in the background. The weather provider receives the chosen location or search terms when a forecast or place lookup is requested.

## Commandore automatic widget refresh

On iOS and iPadOS 26 or later, a paired device can opt in to automatic Home Screen widget refresh. FleetBridge uses the existing APNs configuration to send a content-changed signal for Agent list changes, track or playback changes, and System health or pressure changes. It groups changes per device. The signal contains only an invalidation. Agent, music, and machine readings are fetched over the private tailnet feed. WidgetKit continues to schedule timeline refreshes and decides when to deliver signals.

## Opening mobile sessions in Rex

On iPhone and iPad, **Rex when available** uses an authenticated lookup for one session in a published Agent list. The source collector checks the live session association and returns a tab identifier only when the tab contains that one pane. The service leaves Rex targets out of the widget feed. The device uses its installed Rex app and existing Rex host connections. Update the source collector to 2.1.11 or later for this lookup.

## Gitea issue publishing

Enroll Gitea project boards with an owner-only `gitea-issues.json` in the FleetBridge service data directory. Use file mode `0600` and a dedicated Gitea token with read access to the enrolled projects. Keep the file outside your source checkout. For example:

```json
{
  "origin": "https://gitea.example.com",
  "token": "YOUR_READ_ONLY_FEED_TOKEN",
  "feedPathPrefix": "/feeds/commandore",
  "decisionAssignee": "owner-login",
  "boards": [
    {"owner": "team", "projectID": 1, "name": "Team Operations"},
    {"owner": "team", "repository": "app", "projectID": 2, "name": "Application"}
  ]
}
```

Use `feedPathPrefix` when a server-gated issue feed serves the Gitea column and issue endpoints under a prefix. Requests and the feed credential go to that prefix. Issue links still use the canonical `origin`. Omit the prefix for a direct Gitea API token and omit `repository` for an organization board. FleetBridge recognizes the coordination columns Needs Anand, Ready, Doing, Waiting, and Done. Needs Anand includes open issues assigned to `decisionAssignee`. A project-sourced issue opens at its canonical repository URL. FleetBridge polls approximately every 30 seconds and serves its read-only view to paired Commandore clients. A poll failure keeps the previous view marked offline. Remove the enrollment file to stop sharing.

Commandore’s Needs Anand Decisions toggle opts that device into a generic Lock Screen alert independent of its widget filters. The first successful poll establishes a baseline. Subsequent transitions into the decision list alert once per opted-in device. Gitea decides when an issue drops off the list through its column, assignee, or open state. FleetBridge sends the sealed route through APNs and does not submit issue comments or change workflow status.


## Commandore push notifications

FleetBridge can send Apple Push Notification service (APNs) alerts when an agent newly needs attention or gets a new unread Done notice. Each category is off by default and opted into separately on each device, for its selected published Agent list. The first snapshot after startup or reconnection establishes a baseline. Alerts already reviewed or no longer current are dropped before sending. FleetBridge does not request delayed delivery from Apple. A device that has been away for 30 days renews its registration when Commandore next opens.

APNs receives the device token, a generic alert and an encrypted preview. Commandore 1.0.3 decodes the agent name and a short verified status on the device using the existing pairing. Older clients and devices that cannot decode the preview show the generic alert. The preview omits transcripts and raw commands. Push credentials and subscriptions live in owner-only files in the service's data directory and are excluded from exports. Disabling publishing or rotating the pairing key revokes the current subscriptions.

To enable delivery, use a push-enabled Commandore build you sign with an Apple developer team and create an APNs key for its exact application identifier and environment. Use `sandbox` for an Apple Development build and `production` for distribution. Keep the downloaded key outside the repository and protect it with `chmod 600`.

```sh
fleetbridge configure-push --data-dir "/absolute/path/to/FleetBridge/data" \
  --environment sandbox --team-id TEAM_ID --key-id KEY_ID \
  --topic dev.commandore.mobile --key-file /absolute/private/path/AuthKey.p8
```

Use the installed FleetBridge binary. Restart its LaunchAgent after adding or replacing the key. To stop push delivery at the service, remove the locally installed `apns.json` from the data directory and restart FleetBridge. The private feed can run independently of APNs.

## Development and checks

    swift test --scratch-path /private/tmp/fleetbridge-build
    swift build --product fleetbridge --scratch-path /private/tmp/fleetbridge-build
    FLEETBRIDGE_TEST_BINARY="$(swift build --scratch-path /private/tmp/fleetbridge-build --show-bin-path)/fleetbridge" swift test --scratch-path /private/tmp/fleetbridge-build --filter ServiceInstallerTests
    FLEETBRIDGE_TEST_BINARY="$(swift build --scratch-path /private/tmp/fleetbridge-build --show-bin-path)/fleetbridge" python3 -m unittest discover -s integration/tests -v
    python3 -m unittest discover -s collector/tests -v
    python3 -m unittest discover -s script/tests -v
    ./script/package.sh /private/tmp/fleetbridge-collectors-dist

Tests use temporary profiles, fixture collectors and ephemeral ports, without real launchd, Keychain, SSH hosts or provider sessions. The integration suite copies the executable outside its build tree and checks continued collection, restart, authentication boundaries and migration retry. The temporary installation test uses its own child process rather than the real LaunchAgent.

For a deliberate standalone development instance, use an owned private directory and an explicit collector path:

    fleetbridge serve --data-dir /absolute/private/profile --collector /absolute/path/wokintosh_agent.py --mobile-port 0
    fleetbridge status --data-dir /absolute/private/profile
    fleetbridge stop --data-dir /absolute/private/profile
    fleetbridge --version

Development profiles publish nothing by default. `--mobile-port 0` selects an ephemeral port if publishing is explicitly enabled. Do not point experimental instances at live service data. `stop` is for standalone instances; launchd restarts a managed service. To unload the managed service deliberately, run `launchctl bootout gui/$(id -u)/dev.fleetbridge.service`; re-opening Wokintosh restores it. Uninstalling a client does not delete shared service data.

Collector snapshots can also be read directly:

    python3 collector/wokintosh_agent.py snapshot --json
    ssh example-host '~/.local/bin/wokintosh-agent snapshot --json'

See [provider setup](docs/PROVIDERS.md), [LICENSE](LICENSE) and [third-party notices](THIRD_PARTY_NOTICES.md). Initially extracted from anandman/wokintosh at 8466f16b0fc8f8f3a2ae798313383f100ee82ac5. The collector archive includes a SHA-256 manifest.

### CodexBar subscription usage

With FleetBridge private publishing enabled, run `wokintosh-agent usage-source enable` on a collector that has CodexBar. Commandore shows the active account’s quota windows for each enabled provider, including model-specific windows supplied by CodexBar. The FleetBridge hub checks the source every five minutes. `wokintosh-agent usage-source disable` withdraws that collector’s readings.

If the CodexBar menu shows quota but its CLI cannot read the provider from SSH, CodexBar can publish a private local quota cache with its `shareUsageWithCLI` setting. FleetBridge uses eligible cached readings when an enabled provider’s CLI query fails or returns only Antigravity’s offline conversation count. Cached quota windows retain their original observation time. See the [CodexBar SSH session guide](https://github.com/steipete/CodexBar/blob/main/docs/cli.md#ssh-sessions-macos).
