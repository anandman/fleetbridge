# Published API

Paths are relative to the private HTTPS origin selected by the operator. Set `FLEETBRIDGE_ORIGIN` to the approved origin, with any trailing `/wokintosh/v1/widgets` removed. The publisher may expose a subset of these paths. A paired client sends its pairing credential as `Authorization: Bearer <token>` to that publisher.

## Read feeds

| Method and path | Data |
| --- | --- |
| `GET /wokintosh/v1/widgets` | Published Agent lists under `widgets[].payload`, with rows, earlier completions, counts, and advertised controls |
| `GET /wokintosh/v1/device-widgets` | Current `music[]` and `systems[]` with source status and observation time |
| `GET /wokintosh/v1/system-history?hostID=…&range=24h` | Recorded CPU, RAM and per-disk capacity for one published machine, on hubs that publish history |
| `GET /wokintosh/v1/usage` | CodexBar quota reports under `sources[].providers[].windows[]` |
| `GET /wokintosh/v1/gitea-issues` | Read-only project issues with a feed `state`, `observedAt`, and canonical issue URLs |

In protocol 1 these reads also support `HEAD` where the path is published. The operator can enable token-free reads per feed. A dedicated widget host might expose only `device-widgets` even when a paired publisher exposes other reads.

### Now Playing and system shapes

- A `music` row has `hostID`, `name`, `state`, and `isPlaying`, and may have `observedAt`, title, artist, album, artwork, position, duration, and `controlID`. Artwork is base64 when supplied. Position and duration are seconds, anchored to the observation.
- A `systems` row has a host identity, state, and optional CPU percent, memory bytes, and drive capacities in bytes. Use the reported drive names and capacities.
- Device feed times are numeric seconds since 2001-01-01 UTC. Convert to Unix seconds by adding `978307200`. Device states are `ready`, `notShared`, `unavailable`, `stale`, and `offline`. A paused player can be `ready` with `isPlaying: false`. Keep such rows selectable.
- Use `hostID` for selection after the user selects by name. On Sonos-enabled builds, a `sonos:` host ID identifies a playback group and may cover several speakers. A display name can change when the group changes.

### Current System and System history

Read `/wokintosh/v1/device-widgets` first. Use the current `systems[]` row's name, `hostID`, `state`, and `observedAt` for the readout and stale/offline status. Keep using the current feed for those values if you also show charts.

For graphs, call `GET /wokintosh/v1/system-history`. URL-encode `hostID` and request `range=1h`, `range=24h` (default), or `range=7d`. The hub returns up to one retained observation per one-, five-, or thirty-minute interval, respectively. Each reading carries the timestamp of the actual collector observation. This endpoint uses **ISO 8601 UTC strings** for `generatedAt` and `samples[].observedAt`. The current Device Widget feed uses numeric Apple-epoch dates.

```json
{
  "version": 1,
  "publisherID": "504337AE-E331-40B2-AED3-3D532AFA691E",
  "hostID": "9bfad974-c031-4b97-826b-2c925dfbcc86",
  "range": "24h",
  "generatedAt": "2026-12-19T18:05:00Z",
  "samples": [
    {
      "observedAt": "2026-12-19T18:00:12Z",
      "cpuPercent": 22.8,
      "memoryUsedBytes": 13743895347,
      "memoryTotalBytes": 25769803776,
      "drives": [
        {"id": "8a5edab282632443219e051e", "name": "Startup disk",
         "freeBytes": 102005473280, "totalBytes": 512110190592}
      ]
    }
  ]
}
```

Group disks by `drives[].id` within a host. Graph CPU as the reported percent, RAM as `100 × used / total`, and disk capacity used as `100 × (total − free) / total`. Keep missing metrics and periods without observations as gaps. A newly enabled source may return an empty `samples` array while its history builds. A removed or unpublished machine returns 404. An older hub or a private proxy without a history mount may also return 404; continue using the current feed. Token-free access must include `system-history` independently of `device-widgets`.

### Usage and issues

- Quota `remaining` is a percentage from 0 to 100 when known. Preserve provider and window labels, including model-specific windows. `unavailable` or an omitted number indicates missing evidence. Usage `observedAt` and `resetsAt` are Unix seconds.
- Gitea feed states are `disabled`, `waiting`, `current`, and `offline`. An offline feed may contain the last successful issue list. Its numeric date fields use seconds since 2001-01-01 UTC.
- Use each issue's canonical `url` for navigation. The feed represents enrolled project columns and the configured decision assignee. Use Gitea and its own permissions for changes to issues or workflow status.

## Playback commands

The read path is `GET /wokintosh/v1/device-widgets`. The command path is **`POST /wokintosh/v1/music-actions`**, with `Content-Type: application/json`. Pick the playback origin and credential from the selected source and the deployment's configuration.

| Selected source and route | Credential |
| --- | --- |
| `sonos:` group on a dedicated private widget origin configured for Sonos playback | Omit the `Authorization` header, including when FleetBridge runs on a Mac |
| `sonos:` group on the paired publisher's playback route | Use that publisher's bearer pairing token |
| Mac or Linux computer player on the paired publisher's playback route | Use that publisher's bearer pairing token |

Sonos requires an enabled source and controls on a compatible build. Computer playback requires controls on the source and publisher. When the widget origin publishes both token-free paths, keep that same origin for reads and Sonos commands.

Select the matching `music[]` row first. Use its current `hostID` and `controlID` together and take `publisherID` from the same feed. If that row has no `controlID`, display its state and leave controls disabled. Supported actions are `play`, `pause`, `next`, and `previous`.

```json
{
  "publisherID": "<publisherID from the feed>",
  "command": {
    "hostID": "<selected music row hostID>",
    "controlID": "<selected music row controlID>",
    "action": "play"
  },
  "includeObservation": true
}
```

On a private Sonos widget origin that serves both token-free paths, this example sends one authorized Play command. Set `FLEETBRIDGE_ROOM` to the selected room name.

```sh
payload=$(curl --fail-with-body --silent --show-error --max-time 8 \
  "$FLEETBRIDGE_ORIGIN/wokintosh/v1/device-widgets" |
  jq -ce --arg name "$FLEETBRIDGE_ROOM" '
    .publisherID as $publisher
    | [.music[] | select(.name == $name and .state == "ready"
        and (.hostID | startswith("sonos:")) and .controlID)]
    | if length == 1 then .[0] else error("need one controllable room") end
    | {publisherID: $publisher,
       command: {hostID, controlID, action: "play"}, includeObservation: true}
  ') &&
curl --fail-with-body --silent --show-error --max-time 18 \
  "$FLEETBRIDGE_ORIGIN/wokintosh/v1/music-actions" \
  -H 'Content-Type: application/json' --data "$payload"
```

When supported and confirmed, `includeObservation: true` returns a Device Widget envelope with the updated source. Other successful commands return `{"status":"ok"}`. Refresh the feed to show the actual result. Surface network and HTTP errors in the widget. Check the resulting state before retrying `next` or `previous` after a timeout.

| Status | What to check |
| --- | --- |
| `400` | JSON body, command shape, media type, and method |
| `401` | Record the actual method and resolved URL. A POST to the Device Widget read path or the paired playback origin can produce this response. Keep a token-free Sonos widget on the dedicated playback route |
| `403` | Publisher/source opt-in, published selection, and eligibility for the access path |
| `404` | Exact path, deployment version, and private proxy mount |
| `409` | Refresh the source and rebuild the command with current IDs |
| `429` | A command is already in progress |
| `503` or timeout | Read current state before deciding whether a retry is needed |
