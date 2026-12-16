import Foundation
import CryptoKit

public extension FleetBridgeSnapshot {
    func sourceRows(at now:Date)->[SessionRow] {
        var rows:[String:SessionRow]=[:]
        for key in state.feeds.keys.sorted() {
            guard let feed=state.feeds[key],let snapshot=feed.snapshot else {continue}
            for session in snapshot.sessions {
                let row=state.backgroundRoles.applying(to:SessionRow(hostID:snapshot.host.id,hostName:feed.displayName,session:session,connected:feed.connected),at:now)
                if let old=rows[row.id],old.connected && !row.connected {continue}
                rows[row.id]=row
            }
        }
        return Array(rows.values)
    }
    func rows(for view:AgentView?=nil,at now:Date)->[SessionRow] {
        let connectedHosts=Set(state.feeds.values.filter(\.connected).compactMap{$0.snapshot?.host.id})
        var raw=Dictionary(sourceRows(at:now).map{($0.id,$0)},uniquingKeysWith:{a,_ in a})
        for completion in state.completions.pending where !state.blockedSessions.contains(completion.id) && !state.reportedBlockedSessions.contains(completion.id) {
            if let current=raw[completion.id],current.session.state == .blocked || current.session.goalBlocked == true {continue}
            raw[completion.id]=completion.overlay(on:raw[completion.id],hostConnected:connectedHosts.contains(completion.hostID))
        }
        let completeHosts=Set(state.feeds.values.filter{$0.connected && ($0.snapshot?.errors?.isEmpty ?? true)}.compactMap{$0.snapshot?.host.id})
        let reported=state.reportedBlockedSessions.applying(to:Array(raw.values),connectedHostIDs:completeHosts)
        let rows=state.blockedSessions.applying(to:reported,connectedHostIDs:connectedHosts)
        guard let view else {return rows}
        return rows.filter {row in
            if let host=view.hostID,host != row.hostID {return false}
            if let provider=view.provider,provider != row.session.provider {return false}
            if !view.showHelpers && (row.session.isHelper || row.session.parentId != nil) {return false}
            if row.completionPending || row.session.state == .blocked || row.session.goalBlocked == true || state.blockedSessions.contains(row.id) {return true}
            if row.session.isMonitoring || !(row.session.background?.activeTasks.isEmpty ?? true) {return true}
            let age=now.timeIntervalSince(row.session.updatedAt)
            if !view.showFinished && (row.session.state == .finished || row.session.state == .idle || (row.session.state == .unknown && age>7200)) {return false}
            return !view.showFinished || age<86400
        }
    }
    var sourceObservations:[String:Date] {
        var result:[String:Date]=[:]
        for feed in state.feeds.values {
            guard let snapshot=feed.snapshot else {continue}
            result[snapshot.host.id]=max(result[snapshot.host.id] ?? .distantPast,snapshot.generatedAt)
        }
        return result
    }
    func currentBackgroundTaskIDs(hostID:String,session:AgentSession)->Set<String> {
        guard let shown = session.background?.tasks, !shown.isEmpty else { return [] }
        let displayed=Dictionary(uniqueKeysWithValues:shown.map{($0.id,$0.startedAt)})
        let tasks=state.feeds.values.filter(\.connected).compactMap(\.snapshot).filter{$0.host.id==hostID}
            .flatMap(\.sessions).filter{$0.id==session.id && $0.provider==session.provider}.flatMap{$0.background?.activeTasks ?? []}
        return Set(tasks.filter{displayed[$0.id]==$0.startedAt}.map(\.id))
    }
    func rowRevision(_ row:PublishedAgentRow,viewID:UUID)->String {
        Self.digest("\(epoch)|\(viewID)|\(row.id)|\(row.session.updatedAt.timeIntervalSinceReferenceDate)|\(row.session.state.rawValue)|\(row.completionPending)|\(row.session.goalBlocked == true)|\(state.blockedSessions.contains(row.id))|\(versions[row.id]?.uuidString ?? "initial")")
    }
    func backgroundRevision(_ row:PublishedAgentRow,viewID:UUID)->String {
        let encoder=JSONEncoder();encoder.outputFormatting = .sortedKeys
        var background=row.session.background
        if background != nil {
            background?.foregroundObservedAt = nil
            for i in background!.tasks.indices {background!.tasks[i].observedAt=background!.tasks[i].updatedAt}
        }
        let evidence=(try? encoder.encode(background)).map{String(decoding:$0,as:UTF8.self)} ?? "none"
        return Self.digest("\(epoch)|\(viewID)|\(row.id)|\(row.connected)|\(evidence)|\(versions[row.id]?.uuidString ?? "initial")")
    }
    func bulkRevision(_ rows:[PublishedAgentRow],viewID:UUID)->String {
        Self.digest("\(epoch)|\(viewID)|"+rows.filter(\.completionPending).map{$0.id+":"+($0.controls?.revision ?? "")}.sorted().joined(separator:"|"))
    }
    func decorate(_ agents:inout PublishedAgents,view:AgentView,local:Bool=false) {
        agents.controls=nil;agents.earlierControls=nil
        let allowControls = local || state.configuration.publishing.allowAgentControls
        func decorate(_ row:PublishedAgentRow)->PublishedAgentRow {
            var copy=row
            let manual=state.blockedSessions.contains(row.id)
            if manual { copy.showManualBlock() }
            guard allowControls else { return copy }
            var allowed:[AgentControlAction]=[]
            if row.completionPending {allowed.append(.reviewDone)}
            if manual {allowed.append(.clearManualBlocked)}
            else if row.session.state != .blocked && row.session.goalBlocked != true {allowed.append(.markBlocked)}
            if !allowed.isEmpty {copy.controls=PublishedAgentControls(revision:rowRevision(copy,viewID:view.id),allowed:allowed)}
            if row.connected {
                let tasks=currentBackgroundTaskIDs(hostID:row.hostID,session:row.session).sorted()
                if !tasks.isEmpty {
                    copy.backgroundControls=PublishedBackgroundControls(revision:backgroundRevision(row,viewID:view.id),taskIDs:tasks)
                }
            }
            return copy
        }
        agents.rows=agents.rows.map(decorate);agents.earlierRows=agents.earlierRows?.map(decorate)
        updateBulkControls(&agents, view: view)
    }
    public func updateBulkControls(_ agents: inout PublishedAgents, view: AgentView) {
        agents.controls = nil
        agents.earlierControls = nil
        if let earlier=agents.earlierRows,earlier.contains(where:{$0.completionPending}) {agents.earlierControls=PublishedAgentControls(revision:bulkRevision(earlier,viewID:view.id),allowed:[.reviewEarlierDone])}
        let represented=agents.rows+(agents.earlierRows ?? [])
        if represented.contains(where:{$0.completionPending}) {agents.controls=PublishedAgentControls(revision:bulkRevision(represented,viewID:view.id),allowed:[.reviewAllDone])}
    }
    func agents(for view:AgentView,local:Bool=false,at now:Date)->PublishedAgents {
        let offline:Int
        if let host=view.hostID {offline=state.feeds.values.contains{$0.snapshot?.host.id==host && $0.connected} ? 0 : 1}
        else {offline=state.feeds.values.filter{!$0.connected}.count}
        let scoped=rows(for:view,at:now)
        var agents:PublishedAgents
        if local {
            // Local snapshots render the full desktop scope. The mobile wire
            // limit must never silently narrow a desktop bulk-review action.
            let completion=CompletionPresentation.make(rows:scoped,interval:view.doneCollapseInterval,at:now)
            let page=completion.page(capacity:completion.main.count,showFinished:view.showFinished)
            agents=PublishedAgents(rows:page.visible.map{PublishedAgentRow(row:$0,observedAt:sourceObservations[$0.hostID])},
                                   totalCount:page.visible.count+page.hiddenCount,earlierDoneCount:completion.earlier.count,
                                   attentionCount:page.attentionCount,workingCount:page.workingCount,doneCount:page.doneCount,
                                   sourceObservedAt:sourceObservations.values.min(),offlineSourceCount:offline)
            agents.earlierRows=completion.earlier.map{PublishedAgentRow(row:$0,observedAt:sourceObservations[$0.hostID])}
        } else {
            agents=PublishedAgents.make(rows:scoped,sourceObservations:sourceObservations,interval:view.doneCollapseInterval,showFinished:view.showFinished,offlineSourceCount:offline,at:now)
        }
        decorate(&agents,view:view,local:local)
        return agents
    }
    private static func digest(_ value:String)->String {SHA256.hash(data:Data(value.utf8)).map{String(format:"%02x",$0)}.joined()}
}
