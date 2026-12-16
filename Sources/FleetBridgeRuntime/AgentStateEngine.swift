import Foundation
import FleetBridgeCore

public enum AgentControlOrigin {case mobile,local(AgentView)}

/// One serialized owner commits state before acknowledging either client surface.
@MainActor public final class AgentStateEngine {
    public private(set) var state:FleetBridgeState
    private var epoch=UUID()
    private let authorityID=UUID()
    private var sequence:UInt64=0
    // Even without a commit, the same rows can age into another display section.
    private var wireCache: (sequence: UInt64, builtAt: Date, bytes: Data)?
    private var versions:[String:UUID]=[:]
    private var applied:[UUID:(AgentControlCommand,AgentView,Date)]=[:]
    private let persist:(FleetBridgeState)throws->Void
    var didCommit: ((FleetBridgeSnapshot, Date) -> Void)?
    var didChangeManualBlock: ((PublishedAgentRow, Bool) -> Void)?
    public var snapshot:FleetBridgeSnapshot {FleetBridgeSnapshot(state:state,epoch:epoch,versions:versions,authorityID:authorityID,sequence:sequence)}
    public init(state:FleetBridgeState=FleetBridgeState(),persist:@escaping(FleetBridgeState)throws->Void={_ in}) {
        var state=state;state.configuration.ensureFleetView();self.state=state;self.persist=persist
    }
    func recordPlayback(_ reading: SharedMusic, hostID: String, key: String) throws -> Bool {
        guard var feed = FleetMusicRouting.feeds(in: state)[key],
              feed.snapshot?.host.id == hostID, var publication = feed.snapshot?.sharedSources,
              let previous = publication.music, reading.updatedAt > previous.updatedAt else { return false }
        var music = reading
        if previous.controlID == reading.controlID {
            music.artworkBase64 = previous.artworkBase64
        }
        publication.replaceMusic(music, generatedAt: music.updatedAt)
        feed.snapshot?.sharedSources = publication
        var next = state
        next.feeds[key] = feed
        try commit(next)
        return true
    }

    public func ingest(_ collected:[String:FeedStatus],at now:Date=Date())throws {
        var feeds = collected
        for (key, incoming) in collected {
            guard incoming.connected, var publication = incoming.snapshot?.sharedSources,
                  let oldReading = publication.music, oldReading.available,
                  let previous = state.feeds[key]?.snapshot, previous.host.id == incoming.snapshot?.host.id,
                  let latest = previous.sharedSources?.music, latest.available,
                  latest.updatedAt > oldReading.updatedAt else { continue }
            // A poll already in flight can finish after a playback command.
            var music = latest
            if oldReading.controlID == nil { music.controlID = nil }
            publication.replaceMusic(music, generatedAt: latest.updatedAt)
            feeds[key]?.snapshot?.sharedSources = publication
        }
        var next=state;next.feeds=feeds
        let raw=FleetBridgeSnapshot(state:next,epoch:epoch).sourceRows(at:now)
        let complete=Set(feeds.values.filter{$0.connected && ($0.snapshot?.errors?.isEmpty ?? true)}.compactMap{$0.snapshot?.host.id})
        let connected=Set(feeds.values.filter(\.connected).compactMap{$0.snapshot?.host.id})
        next.reportedBlockedSessions.ingest(raw,connectedHostIDs:complete)
        let reported=next.reportedBlockedSessions.applying(to:raw,connectedHostIDs:complete)
        let completionRows=next.blockedSessions.applying(to:reported,connectedHostIDs:connected)
        next.completions.ingest(completionRows,connectedHostIDs:Array(connected),at:now)
        // A Done receipt stamped after the pane handed off is a mirrored
        // completion. Earlier receipts belong to work the pane actually did.
        for feed in feeds.values where feed.connected {
            guard let snapshot = feed.snapshot, let handoffs = snapshot.continuedClaudeSessions,
                  !handoffs.isEmpty else { continue }
            for receipt in next.completions.pending where receipt.hostID == snapshot.host.id && receipt.session.provider == "claude" {
                if let handoff = handoffs[receipt.session.id], receipt.session.updatedAt > handoff {
                    next.completions.review(receipt.id)
                }
            }
        }
        try commit(next)
    }
    public func migrate(_ imported:FleetBridgeState,id:UUID,sourceDigest:String,at now:Date=Date())throws {
        if let receipt=state.migration {
            guard receipt.id==id,receipt.sourceDigest==sourceDigest else {throw FleetBridgeError.conflict};return
        }
        guard imported.version==1,imported.configuration.isValid,imported.migration==nil else {throw FleetBridgeError.invalid}
        var next=imported;next.migration=ServiceMigrationReceipt(id:id,sourceDigest:sourceDigest,appliedAt:now)
        try commit(next);epoch=UUID();versions.removeAll();applied.removeAll();wireCache=nil
    }
    private func seal(_ next:inout FleetBridgeState,at now:Date=Date()) {
        if next.migration==nil {next.migration=ServiceMigrationReceipt(id:UUID(),sourceDigest:"initialized",appliedAt:now)}
    }
    public func updateConfiguration(_ configuration:FleetBridgeConfiguration,expectedRevision:UUID)throws {
        guard expectedRevision==state.configuration.revision else {throw FleetBridgeError.conflict}
        var next=state;var config=configuration
        config.fleetViewID=state.configuration.fleetViewID;config.publishing.publisherID=state.configuration.publishing.publisherID
        // Older clients omit device widgets from full configuration writes.
        if config.publishing.deviceWidgets == nil {
            config.publishing.deviceWidgets = state.configuration.publishing.deviceWidgets
        }
        config.ensureFleetView();guard config.isValid else {throw FleetBridgeError.invalid}
        config.revision=UUID();next.configuration=config;seal(&next)
        try commit(next);epoch=UUID();versions.removeAll();applied.removeAll();wireCache=nil
    }
    public func rows(for view:AgentView?=nil,at now:Date=Date())->[SessionRow] {snapshot.rows(for:view,at:now)}
    public func agents(for view:AgentView,local:Bool=false,at now:Date=Date())->PublishedAgents {snapshot.agents(for:view,local:local,at:now)}
    public func feed(at now:Date=Date())throws->PublishedWidgetFeed {
        try PublishedWidgetFeed.decode(buildWireFeed(at: now))
    }

    func encodedFeed(at now: Date) throws -> Data {
        guard state.configuration.publishing.enabled else { throw AgentControlError.disabled }
        if let cached = wireCache, cached.sequence == sequence,
           (0..<2).contains(now.timeIntervalSince(cached.builtAt)) {
            return cached.bytes
        }
        let bytes = try buildWireFeed(at: now)
        wireCache = (sequence, now, bytes)
        return bytes
    }

    private func buildWireFeed(at now: Date) throws -> Data {
        guard state.configuration.publishing.enabled else {throw AgentControlError.disabled}
        let current=snapshot
        let views=state.configuration.views.filter(\.published)
        let widgets=views.map{PublishedWidget(id:$0.id,name:$0.name,agents:current.agents(for:$0,at:now))}
        let name=state.feeds["local"]?.displayName ?? "FleetBridge"
        let source=PublishedWidgetFeed(publisherID:state.configuration.publishing.publisherID,publisherName:name,publishedAt:now,widgets:widgets)
        return try source.encoded(finalize:{feed in
            for index in feed.widgets.indices {
                guard var agents=feed.widgets[index].agents,let view=views.first(where:{$0.id==feed.widgets[index].id}) else {continue}
                current.updateBulkControls(&agents,view:view);feed.widgets[index].agents=agents
            }
        })
    }
    public func apply(_ command:AgentControlCommand,origin:AgentControlOrigin = .mobile,at now:Date=Date())throws {
        guard command.isValid,abs(now.timeIntervalSince(command.issuedAt))<=60 else {throw AgentControlError.conflict}
        guard command.publisherID==state.configuration.publishing.publisherID else {throw AgentControlError.disabled}
        let view:AgentView;let agents:PublishedAgents
        switch origin {
        case .mobile:
            guard state.configuration.publishing.enabled,state.configuration.publishing.allowAgentControls,
                  let selected=state.configuration.views.first(where:{$0.id==command.widgetID && $0.published}) else {throw AgentControlError.disabled}
            view=selected
            guard let current=try feed(at:now).widgets.first(where:{$0.id==selected.id})?.agents else {throw AgentControlError.conflict}
            agents=current
        case .local(let selected):
            guard selected.isValid,selected.id==command.widgetID else {throw AgentControlError.invalid}
            view=selected;agents=snapshot.agents(for:selected,local:true,at:now)
        }
        applied=applied.filter{now.timeIntervalSince($0.value.2)<=120}
        if let previous=applied[command.id] {
            guard previous.0==command,previous.1==view else {throw AgentControlError.conflict};return
        }
        let represented=agents.rows+(agents.earlierRows ?? [])
        var next=state
        let targets:[PublishedAgentRow]
        if command.action == .setBackgroundTaskRole {
            guard let row=represented.first(where:{$0.id==command.rowID}),let controls=row.backgroundControls,
                  controls.revision==command.revision,let taskID=command.taskID,controls.taskIDs.contains(taskID),
                  let role=command.taskRole,let task=row.session.background?.tasks.first(where:{$0.id==taskID && $0.status.isActive}),
                  snapshot.currentBackgroundTaskIDs(hostID:row.hostID,session:row.session).contains(taskID) else {throw AgentControlError.conflict}
            next.backgroundRoles.set(role,for:task,rowID:row.id);targets=[row]
        } else {
            if command.action == .reviewAllDone {
                guard agents.controls?.revision==command.revision,agents.controls?.allowed.contains(.reviewAllDone)==true else {throw AgentControlError.conflict}
                targets=represented.filter(\.completionPending)
            } else if command.action == .reviewEarlierDone {
                guard agents.earlierControls?.revision==command.revision,agents.earlierControls?.allowed.contains(.reviewEarlierDone)==true else {throw AgentControlError.conflict}
                targets=(agents.earlierRows ?? []).filter(\.completionPending)
            } else {
                guard let row=represented.first(where:{$0.id==command.rowID}),row.controls?.revision==command.revision,row.controls?.allowed.contains(command.action)==true else {throw AgentControlError.conflict}
                targets=[row]
            }
            let current=Dictionary(rows(for:view,at:now).map{($0.id,$0)},uniquingKeysWith:{a,_ in a})
            for target in targets {
                guard let row=current[target.id] else {throw AgentControlError.conflict}
                switch command.action {
                case .reviewDone,.reviewAllDone,.reviewEarlierDone:next.completions.review(row.id)
                case .markBlocked:next.blockedSessions.mark(row);next.completions.review(row.id)
                case .clearManualBlocked:next.blockedSessions.clear(row.id)
                case .setBackgroundTaskRole:throw AgentControlError.invalid
                }
            }
        }
        seal(&next,at:now);try commit(next)
        for row in targets {invalidate(row.id)}
        if applied.count>=2048 {applied.removeAll()}
        applied[command.id]=(command,view,now)
        if let row = targets.first, [.markBlocked, .clearManualBlocked].contains(command.action) {
            didChangeManualBlock?(row, command.action == .markBlocked)
        }
    }
    private func commit(_ next:FleetBridgeState)throws {
        try persist(next)
        state=next
        sequence &+= 1
        didCommit?(snapshot, Date())
    }
    private func invalidate(_ id:String) {
        wireCache=nil
        if versions.count>=2048 {epoch=UUID();versions.removeAll();applied.removeAll()}
        versions[id]=UUID()
    }
}

private extension SharedSourcesSnapshot {
    mutating func replaceMusic(_ reading: SharedMusic, generatedAt date: Date) {
        if calendar != nil, calendarGeneratedAt == nil { calendarGeneratedAt = generatedAt }
        music = reading
        generatedAt = max(generatedAt, date)
    }
}
