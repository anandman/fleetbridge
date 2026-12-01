# FleetBridge

Collectors and the shared Swift package used by [Wokintosh](https://github.com/anandman/wokintosh) and [Commandore](https://github.com/anandman/commandore).

The collectors observe Claude Code, Codex, Antigravity and OpenCode sessions plus system resources. Antigravity and OpenCode remain labelled Untested. Hooks are observational. This first extracted release adds no listening service or agent execution/control.

## Requirements and collection

Python 3.10+ on macOS or Linux; standard library only. SQLite support is recommended. Run a snapshot locally or over SSH:

    python3 collector/wokintosh_agent.py snapshot --json
    ssh example-host '~/.local/bin/wokintosh-agent snapshot --json'

Wokintosh bundles and installs this collector through its existing Machines settings. The executable name, observer markers, state paths and protocol version remain compatible with existing installations; they intentionally retain legacy Wokintosh identifiers during this structural extraction.

Provider setup and limitations are documented in [Providers](docs/PROVIDERS.md). Installing hooks is an explicit operation. Snapshot polling does not install integrations.

## Swift package

FleetBridgeCore contains the existing portable models, status/review tracking, feed/pairing contracts, client transport, and layout/presentation helpers. CollectorResources contains the canonical collector as a SwiftPM resource for Mac packaging. Minimum platforms: macOS 14 and iOS/iPadOS 17; Swift tools 6.0, Swift 5 language mode. No dependency on either application or Sparkle.

The existing 0.1.0 release retains its original CommandoreCore product and remains available through the old repository URL. The FleetBridge module/runtime work is on the development branch; a new immutable release will supply the renamed products.

Existing consumers pin the original package release:

    .package(url: "https://github.com/anandman/fleetbridge", exact: "0.1.0")

For the development version, use the FleetBridgeCore product in clients, and CollectorResources in Mac distributions. Fresh mobile routes use the commandore URL scheme. The existing JSON wire identifiers and schemaVersion 1 remain unchanged.

## Build and verify

    swift test --scratch-path /private/tmp/commandore-core-build
    python3 -m unittest discover -s collector/tests -v
    python3 -m unittest discover -s script/tests -v
    ./script/package.sh /private/tmp/commandore-collectors-dist

The distribution contains the executable canonical collector and public notices. collector-manifest.json records the collector version and source/archive SHA-256 checksums. Core release 0.1.0 retains collector version 2.1.2; these are separate version lines.

## Architecture and provenance

Initially extracted from anandman/wokintosh at commit 8466f16b0fc8f8f3a2ae798313383f100ee82ac5. Original collector source SHA-256: 85bb8785fcd1824771834732dd99355c1e4bc3a38c17c7247a93544a42805a3b. Public attribution and licenses are retained.

The portable package currently includes existing dashboard and phone layout helpers to keep this extraction mechanical. A later milestone adds a shared service here. Until then Wokintosh remains the collection/publishing/state authority. OSC 7501, Rex/Herdr/Collie adapters, notifications and conversational control are deferred.

See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
