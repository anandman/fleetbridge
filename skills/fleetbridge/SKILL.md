---
name: fleetbridge
description: >-
  Integrate with or operate FleetBridge for Wokintosh, Commandore, widgets,
  and automations. Use for agent status and review, Rex links, current system readings and history,
  Now Playing and playback, CodexBar usage, Gitea issues, calendar and weather
  sources, device notifications, collector setup, or FleetBridge diagnostics.
---

# FleetBridge

FleetBridge collects from a macOS hub and macOS or Linux sources. Wokintosh and Commandore use the same hub. Work from the requested deployment's configured endpoint, installed version, and published data.

## Choose the right interface

- For agents, widgets, and automations on the private network, use the deployment's HTTPS publisher. Start with a read from the relevant feed. The host, port, allowed paths, and need for pairing depend on the deployment. If those details are missing, ask for the publisher URL and access method.
- For source setup or hub administration, use Wokintosh, Commandore, FleetBridge Sources, or the local FleetBridge CLI on the relevant machine. Keep the administration listener, state files, and credentials local to the publisher. Use a separate fixture profile for development.
- For a widget on a private publisher configured for token-free access, send reads without an `Authorization` header. A paired client uses its publisher's bearer pairing token. A Sonos group identified by a `sonos:` source ID uses the configured Sonos playback route even when the hub is a Mac. The dedicated private Sonos route accepts commands without a bearer token. Keep pairing tokens out of widget code, URLs, examples, and repository files.
- Read the selected playback source using `GET /wokintosh/v1/device-widgets` and send playback only to `POST /wokintosh/v1/music-actions`. Use the feed's `publisherID` and that row's `hostID` and `controlID`. Enable the button only when the current row advertises the capability and the configured interface supports it. Keep the configured widget origin on the POST when it serves the dedicated Sonos route. Display the resolved method, URL, and HTTP status on a playback error.
- For live CPU, RAM, and disk capacity use `GET /wokintosh/v1/device-widgets` and read `systems[]`. For graphs, pass that machine's `hostID` to `GET /wokintosh/v1/system-history?hostID=…&range=24h`. History is available on hubs with System history enabled; use the current feed for the latest labels, values, and source state even when graphing older readings.
- Keep a reading's original timestamp and availability when answering or rendering it. Refresh before a write and check the observation after an ambiguous result before retrying.

## Read the reference for the task

| Task | Reference |
| --- | --- |
| Published feeds, machine metrics, quota windows, Gitea, and playback payloads | [Published API](references/published-api.md) |
| Agent state, review and blocking, background task roles, Rex routing, alerts, and widget refresh | [Agents and device registration](references/agents.md) |
| Hub and collectors, Apple Music, MPRIS, Sonos, calendar, weather, CodexBar and Gitea setup, and troubleshooting | [Setup and diagnostics](references/setup-and-diagnostics.md) |

Network access, pairing, and source permissions come from the deployment. A cloud agent can use this skill as a reference for generating an on-device integration even if it cannot reach the private publisher itself.
