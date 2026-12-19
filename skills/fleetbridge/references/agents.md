# Agents, navigation, notifications, and widget refresh

## Agent lists and status

Read `GET /wokintosh/v1/widgets` from the configured publisher. It emits `format: "dev.wokintosh.widgets"`, `version: 1`, a `publisherID`, and published `widgets`. Each Agents widget has an `id`, `name`, and `payload` containing `rows`, optional `earlierRows`, counts, and controls. Use each list's own payload and counts. Agent feed dates are ISO 8601.

A row includes `hostID`, `hostName`, `session`, `connected`, `completionPending`, and optional source observation and controls. Session states include `working`, `needsAttention`, `blocked`, `idle`, `finished`, and `unknown`. Use `completionPending` for an outstanding Done review. Manual Blocked and reviewed completion are bookkeeping on the hub. Report the connection and freshness separately from the last observed session state.

Background evidence can qualify an idle session as Monitoring when all verified active background tasks are monitors. A selected task role can be `automatic`, `work`, or `monitor`. Use only current task IDs and revisions. For a client that needs `rowID` outside Swift, concatenate the host ID, provider, and session ID in order, prefixing each with its UTF-8 byte count and a colon. For example, `abc`, `codex`, `123` becomes `3:abc5:codex3:123`.

## Agent controls

Use paired `POST /wokintosh/v1/agent-actions` when an advertised action matches the user's request. The command includes `version: 1`, a new UUID `id`, ISO 8601 `issuedAt`, `publisherID`, `widgetID`, `action`, and the current advertised `revision`. Supply `rowID` for a particular session.

- Row controls include `reviewDone`, `markBlocked`, and `clearManualBlocked`. Take the revision from that row's `controls`.
- Bulk actions `reviewAllDone` and `reviewEarlierDone` use list `controls` and `earlierControls` respectively, with the row ID omitted. Run bulk actions only when the request includes that scope.
- `setBackgroundTaskRole` uses the selected row's `backgroundControls.revision`, a matching `taskID`, and `taskRole`.
- A successful action returns the updated Agent feed. A rejected revision requires a new read. After an unconfirmed action, inspect the current state before retrying.

See the [Agent control model](https://github.com/anandman/fleetbridge/blob/main/Sources/FleetBridgeCore/AgentControls.swift) and [published widget model](https://github.com/anandman/fleetbridge/blob/main/Sources/FleetBridgeCore/PublishedWidgets.swift) for the wire fields.

## Rex and native session links

Resolve the exact published row. A paired client can send `{"publisherID":"<id>","widgetID":"<id>","rowID":"<id>"}` to `POST /wokintosh/v1/rex-tab`. A verified single-pane tab returns `windowID`. An unavailable or ambiguous target can return JSON `null`. Commandore builds `rex://tab/<windowID>` from a validated result. Device support and Rex hosts depend on the client's setup. For native navigation, use the provider links published by the collector and validated by the client. Agent messaging and permissions belong to the agent platform.

## Device registrations

These paired POSTs are for installed clients with push capabilities and the app's real APNs device token. Use the app's stored device ID, increasing `revision`, live APNs device token, and the publisher ID. Both schemas use `schemaVersion: 1`. Send `options: null` to unregister that device's corresponding registration.

- `POST /wokintosh/v1/notifications` uses [AgentNotificationRegistration](https://github.com/anandman/fleetbridge/blob/main/Sources/FleetBridgeCore/AgentNotifications.swift). Its options include `deviceToken`, `environment`, `viewID`, `needsYou`, `done`, and optional `decisions`. User settings control alert preferences. Decision alerts follow the configured Gitea assignee and board state.
- `POST /wokintosh/v1/widget-refresh` uses [WidgetRefreshRegistration](https://github.com/anandman/fleetbridge/blob/main/Sources/FleetBridgeCore/WidgetRefresh.swift). Options supply `deviceToken`, `environment`, and `kinds` drawn from `agents`, `nowPlaying`, and `system`. The notification signals an invalidation. The client then reads the appropriate feed. The OS schedules widget updates.
- A receipt reports `registered` and `deliveryConfigured`. Check APNs and device presentation independently of registration. Treat tokens and encrypted alert artifacts as private.
