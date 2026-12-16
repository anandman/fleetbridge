import XCTest
import FleetBridgeCore
@testable import FleetBridgeRuntime

@MainActor final class AgentStateEngineTests:XCTestCase {
    let now=Date(timeIntervalSince1970:1_000_000)
    func initial(controls:Bool=true,publishing:Bool=true)->FleetBridgeState {
        var state=FleetBridgeState()
        state.configuration.publishing.enabled=publishing
        state.configuration.publishing.allowAgentControls=controls
        return state
    }
    func feeds(_ status:AgentState = .working,at date:Date?=nil,id:String="session")->[String:FeedStatus] {
        let date=date ?? now
        let session=AgentSession(id:id,provider:"codex",title:"Fixture task",project:"/fixture/project",state:status,updatedAt:date)
        let snapshot=Snapshot(schemaVersion:1,host:HostInfo(id:"machine",name:"Fixture Mac",platform:"macos"),generatedAt:date,sessions:[session],system:SystemReading())
        return ["local":FeedStatus(name:"This Mac",snapshot:snapshot,refreshedAt:date)]
    }
    func testWireFeedCacheExpiresAndTracksNewState() throws {
        let engine = AgentStateEngine(state: initial())
        try engine.ingest(feeds(), at: now)
        let original = try engine.encodedFeed(at: now)
        XCTAssertEqual(try engine.encodedFeed(at: now.addingTimeInterval(1)), original)
        let expired = try engine.encodedFeed(at: now.addingTimeInterval(2))
        XCTAssertNotEqual(expired, original)
        try engine.ingest(feeds(.finished, at: now.addingTimeInterval(2)), at: now.addingTimeInterval(2))
        let updated = try engine.encodedFeed(at: now.addingTimeInterval(2))
        XCTAssertNotEqual(updated, expired)
        XCTAssertEqual(try PublishedWidgetFeed.decode(updated).widgets.first?.agents?.rows.first?.session.state, .finished)
    }

    func finished(_ engine:AgentStateEngine)throws {
        try engine.ingest(feeds(.working,at:now.addingTimeInterval(-1)),at:now.addingTimeInterval(-1))
        try engine.ingest(feeds(.finished),at:now)
    }
    func command(_ action:AgentControlAction,engine:AgentStateEngine,view:AgentView?=nil,local:Bool=false)throws->AgentControlCommand {
        let view=view ?? engine.state.configuration.views[0]
        let agents=engine.agents(for:view,local:local,at:now)
        let row=try XCTUnwrap(agents.rows.first)
        var c=AgentControlCommand(publisherID:engine.state.configuration.publishing.publisherID,widgetID:view.id,rowID:row.id,action:action,revision:try XCTUnwrap(row.controls).revision)
        c.issuedAt=now;return c
    }
    func testFleetFeedExistsWithoutDashboardWidgets()throws {
        let engine=AgentStateEngine(state:initial())
        try engine.ingest(feeds(),at:now)
        let feed=try engine.feed(at:now)
        XCTAssertEqual(feed.widgets.map(\.name),["Fleet"])
        XCTAssertEqual(feed.widgets.first?.agents?.rows.map(\.session.id),["session"])
        XCTAssertEqual(feed.widgets.first?.agents?.asOf,now)
        let decoded=try PublishedWidgetFeed.decode(feed.encoded())
        XCTAssertEqual(decoded.widgets.first?.agents?.rows.first?.session.project,"project")
    }
    func testClaudeHandoffClearsOnlyMirroredDoneNotice() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let worker = "00000000-0000-4000-8000-000000000002"
        let olderSource = "00000000-0000-4000-8000-000000000003"
        let engine = AgentStateEngine(state: initial())
        let host = HostInfo(id: "machine", name: "Fixture Mac", platform: "macos")
        func session(_ id: String, _ state: AgentState, at date: Date) -> AgentSession {
            AgentSession(id: id, provider: "claude", title: "Same name", project: "fixture", state: state, updatedAt: date)
        }
        func inventory(_ sessions: [AgentSession], at date: Date) -> Snapshot {
            Snapshot(schemaVersion: 1, host: host, generatedAt: date, sessions: sessions, system: SystemReading())
        }
        func ingest(_ snapshot: Snapshot) throws {
            try engine.ingest(["local": FeedStatus(name: "Fixture Mac", snapshot: snapshot,
                                                  refreshedAt: snapshot.generatedAt)], at: snapshot.generatedAt)
        }
        let start = now.addingTimeInterval(-10)
        let handoff = now.addingTimeInterval(-2)
        let later = now.addingTimeInterval(1)
        try ingest(inventory([source, worker, olderSource].map { session($0, .working, at: start) }, at: start))
        let previous = session(olderSource, .finished, at: now.addingTimeInterval(-5))
        let result = session(worker, .finished, at: now)
        try ingest(inventory([session(source, .finished, at: now), result, previous], at: now))
        XCTAssertEqual(Set(engine.state.completions.pending.map(\.session.id)), [source, worker, olderSource])

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(inventory([result], at: later))) as? [String: Any])
        let cutoff = ISO8601DateFormatter().string(from: handoff)
        json["continuedClaudeSessions"] = [source: cutoff, olderSource: cutoff]
        try ingest(Snapshot.decode(JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(Set(engine.state.completions.pending.map(\.session.id)), [worker, olderSource])
        XCTAssertEqual(Set(engine.rows(at: later).map(\.session.id)), [worker, olderSource])
    }
    func testFleetViewSurvivesRemovingOtherViewsAndRestart()throws {
        let engine=AgentStateEngine(state:initial())
        let fleetID=engine.state.configuration.fleetViewID
        var configuration=engine.state.configuration
        configuration.views.append(AgentView(name:"Temporary"))
        try engine.updateConfiguration(configuration,expectedRevision:configuration.revision)
        configuration=engine.state.configuration;configuration.views=[]
        try engine.updateConfiguration(configuration,expectedRevision:configuration.revision)
        let stored=try JSONEncoder().encode(engine.state)
        let restarted=AgentStateEngine(state:try JSONDecoder().decode(FleetBridgeState.self,from:stored))
        XCTAssertEqual(restarted.state.configuration.views.map(\.id),[fleetID])
    }
    func testReviewAndManualBlockedSurviveRestart()throws {
        var saved:Data?
        var configuration=initial();configuration.configuration.views[0].showFinished=true
        let engine=AgentStateEngine(state:configuration,persist:{saved=try JSONEncoder().encode($0)})
        try finished(engine)
        XCTAssertEqual(engine.state.completions.pending.count,1)
        try engine.apply(command(.reviewDone,engine:engine),at:now)
        XCTAssertTrue(engine.state.completions.pending.isEmpty)
        try engine.apply(command(.markBlocked,engine:engine),at:now)
        let restarted=AgentStateEngine(state:try JSONDecoder().decode(FleetBridgeState.self,from:XCTUnwrap(saved)))
        let row=try XCTUnwrap(restarted.rows(at:now).first)
        XCTAssertEqual(row.session.state,.blocked)
        XCTAssertTrue(restarted.state.blockedSessions.contains(row.id))
        XCTAssertTrue(restarted.state.completions.pending.isEmpty)
    }
    func testOnlyCommittedManualActionsMirrorUnreadAndKeepTheAutomaticReason() throws {
        var reject = false
        let engine = AgentStateEngine(state: initial(), persist: { _ in
            if reject { throw CocoaError(.fileWriteNoPermission) }
        })
        var changes: [Bool] = []
        engine.didChangeManualBlock = { row, isBlocked in
            XCTAssertEqual(row.session.id, "session")
            XCTAssertEqual(engine.state.blockedSessions.contains(row.id), isBlocked)
            changes.append(isBlocked)
        }
        try engine.ingest(feeds(.needsAttention), at: now)
        let mark = try command(.markBlocked, engine: engine)
        reject = true
        XCTAssertThrowsError(try engine.apply(mark, at: now))
        XCTAssertTrue(changes.isEmpty)
        reject = false
        try engine.apply(mark, at: now)
        try engine.apply(mark, at: now)
        XCTAssertEqual(changes, [true])
        XCTAssertEqual(engine.rows(at: now).first?.session.state, .needsAttention)
        XCTAssertEqual(try engine.feed(at: now).widgets.first?.agents?.rows.first?.session.state, .blocked)
        let view = engine.state.configuration.views[0]
        let clear = try command(.clearManualBlocked, engine: engine, view: view, local: true)
        try engine.apply(clear, origin: .local(view), at: now)
        XCTAssertEqual(changes, [true, false])
        XCTAssertEqual(try engine.feed(at: now).widgets.first?.agents?.rows.first?.session.state, .needsAttention)
    }

    func testFailedPersistenceDoesNotAcknowledgeOrMutateState()throws {
        var fail=false
        let engine=AgentStateEngine(state:initial(),persist:{_ in if fail {throw CocoaError(.fileWriteNoPermission)}})
        try finished(engine)
        let c=try command(.reviewDone,engine:engine)
        let before=engine.state;fail=true
        XCTAssertThrowsError(try engine.apply(c,at:now))
        XCTAssertEqual(engine.state,before)
        fail=false;try engine.apply(c,at:now)
        XCTAssertTrue(engine.state.completions.pending.isEmpty)
    }
    func testStaleAndDuplicateCommandsKeepExistingReceiptRules()throws {
        var configuration=initial();configuration.configuration.views[0].showFinished=true
        let engine=AgentStateEngine(state:configuration);try finished(engine)
        let c=try command(.reviewDone,engine:engine)
        try engine.apply(c,at:now);try engine.apply(c,at:now)
        XCTAssertTrue(engine.state.completions.pending.isEmpty)
        var changed=try command(.markBlocked,engine:engine);changed.id=c.id
        XCTAssertThrowsError(try engine.apply(changed,at:now))
        let stale=try command(.markBlocked,engine:engine)
        try engine.ingest(feeds(.working,at:now.addingTimeInterval(1)),at:now.addingTimeInterval(1))
        XCTAssertThrowsError(try engine.apply(stale,at:now.addingTimeInterval(1)))
        XCTAssertFalse(engine.state.blockedSessions.contains(try XCTUnwrap(engine.rows(at:now).first).id))
    }
    func testLocalControlsWorkWithMobileControlsAndPublishingDisabled()throws {
        let engine=AgentStateEngine(state:initial(controls:false,publishing:false));try finished(engine)
        let view=AgentView(name:"Local view")
        let c=try command(.reviewDone,engine:engine,view:view,local:true)
        XCTAssertThrowsError(try engine.apply(c,at:now))
        try engine.apply(c,origin:.local(view),at:now)
        XCTAssertTrue(engine.state.completions.pending.isEmpty)
        XCTAssertThrowsError(try engine.feed(at:now))
    }
    func testStaleConfigurationCannotReplaceNewerMachines()throws {
        let engine=AgentStateEngine(state:initial())
        let before=engine.state.configuration
        var first=before;first.machines=[RemoteHost(name:"Fixture",destination:"fixture-host")]
        try engine.updateConfiguration(first,expectedRevision:before.revision)
        var stale=before;stale.machines=[]
        XCTAssertThrowsError(try engine.updateConfiguration(stale,expectedRevision:before.revision))
        XCTAssertEqual(engine.state.configuration.machines.map(\.destination),["fixture-host"])
    }
    func testOfflineSourcesKeepTheirOriginalObservationTime()throws {
        let engine=AgentStateEngine(state:initial());try engine.ingest(feeds(),at:now)
        var retained=engine.state.feeds;retained["local"]?.error="Unavailable"
        try engine.ingest(retained,at:now.addingTimeInterval(3600))
        let agents=try XCTUnwrap(engine.feed(at:now.addingTimeInterval(3600)).widgets.first?.agents)
        XCTAssertEqual(agents.sourceObservedAt,now)
        XCTAssertEqual(agents.offlineSourceCount,1)
        XCTAssertEqual(agents.rows.first?.freshness(at:now.addingTimeInterval(3600)),.offline)
    }
    func testBackgroundRoleSurvivesRestartButDoesNotAffectANewTaskRun()throws {
        var saved:Data?
        let engine=AgentStateEngine(state:initial(),persist:{saved=try JSONEncoder().encode($0)})
        var inventory=feeds()
        let task=BackgroundTask(id:"task",kind:"shell",label:"Fixture runner",status:.running,startedAt:now.addingTimeInterval(-5),updatedAt:now.addingTimeInterval(-4),observedAt:now)
        inventory["local"]?.snapshot?.sessions[0].background=BackgroundTaskEvidence(foregroundState:.finished,foregroundUpdatedAt:now.addingTimeInterval(-2),tasks:[task])
        try engine.ingest(inventory,at:now)
        let view=engine.state.configuration.views[0]
        let row=try XCTUnwrap(engine.agents(for:view,at:now).rows.first)
        var c=AgentControlCommand(publisherID:engine.state.configuration.publishing.publisherID,widgetID:view.id,rowID:row.id,action:.setBackgroundTaskRole,revision:try XCTUnwrap(row.backgroundControls).revision,taskID:"task",taskRole:.monitor)
        c.issuedAt=now;try engine.apply(c,at:now)
        let restarted=AgentStateEngine(state:try JSONDecoder().decode(FleetBridgeState.self,from:XCTUnwrap(saved)))
        XCTAssertTrue(try XCTUnwrap(restarted.rows(at:now).first).session.isMonitoring)
        let current=try XCTUnwrap(restarted.agents(for:view,at:now).rows.first)
        var stale=AgentControlCommand(publisherID:c.publisherID,widgetID:view.id,rowID:row.id,action:.setBackgroundTaskRole,revision:try XCTUnwrap(current.backgroundControls).revision,taskID:"task",taskRole:.work)
        stale.issuedAt=now
        inventory["local"]?.snapshot?.sessions[0].background?.tasks[0].startedAt=now.addingTimeInterval(1)
        try restarted.ingest(inventory,at:now.addingTimeInterval(1))
        XCTAssertFalse(try XCTUnwrap(restarted.rows(at:now.addingTimeInterval(1)).first).session.isMonitoring)
        XCTAssertThrowsError(try restarted.apply(stale,at:now.addingTimeInterval(1)))
    }
    func testLocalBulkReviewCoversFullViewWhileMobileRemainsBounded()throws {
        let engine=AgentStateEngine(state:initial())
        var inventory=feeds()
        inventory["local"]?.snapshot?.sessions=(0..<160).map {AgentSession(id:"session-"+String($0),provider:"codex",title:"Fixture task",project:"fixture",state:.working,updatedAt:now.addingTimeInterval(-1))}
        try engine.ingest(inventory,at:now.addingTimeInterval(-1))
        for index in 0..<160 {inventory["local"]?.snapshot?.sessions[index].state = .finished;inventory["local"]?.snapshot?.sessions[index].updatedAt=now}
        try engine.ingest(inventory,at:now)
        XCTAssertEqual(engine.state.completions.pending.count,160)
        XCTAssertEqual(try engine.feed(at:now).widgets.first?.agents?.rows.count,128)
        let view=engine.state.configuration.views[0],local=engine.agents(for:engine.state.configuration.views[0],local:true,at:now)
        XCTAssertEqual(local.rows.count,160)
        var c=AgentControlCommand(publisherID:engine.state.configuration.publishing.publisherID,widgetID:view.id,rowID:nil,action:.reviewAllDone,revision:try XCTUnwrap(local.controls).revision)
        c.issuedAt=now;try engine.apply(c,origin:.local(view),at:now)
        XCTAssertTrue(engine.state.completions.pending.isEmpty)
    }

}
