import Foundation
import Testing
@testable import JournalCore

struct AwakeClosedLidTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Sessions that follow agents

    @Test func aSessionFollowingAgentsLastsOneGracePastTheirLastWork() {
        let session = AwakeSession.followingAgents(now: now)
        #expect(session.followsAgents)
        #expect(session.remaining(at: now) == AwakeSession.agentIdleGrace)

        let later = now.addingTimeInterval(300)
        let held = session.heldByAgents(at: later)
        #expect(held.endsAt == later.addingTimeInterval(AwakeSession.agentIdleGrace))
        #expect(held.followsAgents)
        #expect(held.heldByAgents(at: now).endsAt == held.endsAt)
    }

    @Test func agentsNeverHoldASessionPastTheLongestAllowed() {
        let session = AwakeSession.followingAgents(now: now)
        let nearTheCap = now.addingTimeInterval(AwakeSession.maxDuration - 60)
        #expect(session.heldByAgents(at: nearTheCap).endsAt == now.addingTimeInterval(AwakeSession.maxDuration))
    }

    @Test func aSessionOrJournalSavedByAnOlderVersionStillDecodes() throws {
        let decoder = JSONDecoder()
        let session = try decoder.decode(AwakeSession.self, from: Data(#"{"startedAt":0,"endsAt":60,"keepDisplayAwake":true}"#.utf8))
        #expect(session.keepDisplayAwake && !session.followsAgents)
        let journal = try decoder.decode(AwakeJournal.self, from: Data(#"{"sleepDisabledByUs":true,"lowPowerSetByUs":false}"#.utf8))
        #expect(journal.sleepDisabledByUs && journal.frozen.isEmpty && !journal.mutedByUs)
    }

    @Test func lidChangesMakeTheJournalDirty() {
        #expect(!AwakeJournal().isDirty)
        #expect(AwakeJournal(mutedByUs: true).isDirty)
        #expect(AwakeJournal(frozen: [FrozenProcess(pid: 9, startedAt: 1)]).hasLidChanges)
        #expect(!AwakeJournal(sleepDisabledByUs: true).hasLidChanges)
    }

    // MARK: - Heat in a bag

    @Test func seriousHeatEndsTheSessionOnlyWhenClosedOnBattery() {
        let config = AwakeConfig()
        func actions(lidClosed: Bool, charging: Bool, thermal: AwakeThermalState = .serious, config: AwakeConfig = config) -> [AwakeFloorAction] {
            AwakeFloorRules.evaluate(
                batteryPercent: 80, isCharging: charging, thermal: thermal, wasHot: false,
                lidClosed: lidClosed, lowPowerSetByUs: false, config: config
            )
        }
        #expect(actions(lidClosed: true, charging: false) == [.endSession(.closedLidHeat)])
        #expect(actions(lidClosed: true, charging: true) == [.enableLowPower])
        #expect(actions(lidClosed: false, charging: false) == [.enableLowPower])
        #expect(actions(lidClosed: true, charging: false, thermal: .fair) == [.enableLowPower])
        var unprotected = config
        unprotected.thermalRules = false
        unprotected.lowPowerOnLidClose = false
        #expect(actions(lidClosed: true, charging: false, config: unprotected) == [])
        #expect(AwakeEndReason.closedLidHeat.sleepsClosedLid)
    }

    // MARK: - Pausing apps

    private let processes = [
        RunningProcess(pid: 1, parent: 0, startedAt: 1, name: "launchd"),
        RunningProcess(pid: 10, parent: 1, startedAt: 10, name: "Slack"),
        RunningProcess(pid: 11, parent: 10, startedAt: 11, name: "Slack Helper"),
        RunningProcess(pid: 12, parent: 11, startedAt: 12, name: "Slack Helper (GPU)"),
        RunningProcess(pid: 20, parent: 1, startedAt: 20, name: "ghostty"),
        RunningProcess(pid: 21, parent: 20, startedAt: 21, name: "zsh"),
        RunningProcess(pid: 22, parent: 21, startedAt: 22, name: "claude"),
        RunningProcess(pid: 30, parent: 1, startedAt: 30, name: "Notes"),
        RunningProcess(pid: 40, parent: 1, startedAt: 40, name: "Finder"),
        RunningProcess(pid: 50, parent: 1, startedAt: 50, name: "ScreenJournal"),
    ]
    private let apps = [
        GUIApp(bundleID: "com.tinyspeck.slackmacgap", pid: 10),
        GUIApp(bundleID: "com.unlisted.terminal", pid: 20),
        GUIApp(bundleID: "com.apple.Notes", pid: 30),
        GUIApp(bundleID: "com.apple.finder", pid: 40),
        GUIApp(bundleID: "com.filippofantozzi.ScreenJournal", pid: 50),
    ]

    private func paused(_ policy: AwakeFreezePolicy) -> [Int32] {
        AppFreezer.targets(apps: apps, processes: processes, policy: policy, ownPID: 50, agentNames: ["Claude"]).map(\.pid)
    }

    @Test func aListedAppPausesWithEverythingItStarted() {
        #expect(paused(AwakeFreezePolicy(mode: .listed)) == [10, 11, 12])
        #expect(paused(AwakeFreezePolicy(mode: .off)) == [])
    }

    @Test func pausingAllButTheKeptAppsSparesAgentsFinderAndItself() {
        #expect(paused(AwakeFreezePolicy(mode: .allExcept, keptApps: [])) == [10, 11, 12, 30])
        #expect(paused(AwakeFreezePolicy(mode: .allExcept, keptApps: ["com.tinyspeck.slackmacgap"])) == [30])
    }

    @Test func anAppRunningAnAgentKeepsRunningEvenWhenListed() {
        let policy = AwakeFreezePolicy(mode: .listed, frozenApps: ["com.unlisted.terminal", "com.apple.finder"])
        #expect(paused(policy) == [])
    }

    @Test func aPausedProcessRemembersItsStartTime() {
        let targets = AppFreezer.targets(apps: apps, processes: processes, policy: AwakeFreezePolicy(), ownPID: 50, agentNames: [])
        #expect(targets.first == FrozenProcess(pid: 10, startedAt: 10))
    }

    @Test func aProcessTreeSurvivesAParentLoop() {
        let looped = [
            RunningProcess(pid: 0, parent: 0, startedAt: 0, name: "kernel_task"),
            RunningProcess(pid: 5, parent: 6, startedAt: 0, name: "a"),
            RunningProcess(pid: 6, parent: 5, startedAt: 0, name: "b"),
        ]
        let tree = ProcessTree(looped)
        #expect(tree.family(of: 5).map(\.pid) == [5, 6])
        #expect(tree.family(of: 0).map(\.pid) == [0])
        #expect(!tree.hasAncestor(looped[1]) { $0.name == "missing" })
        #expect(tree.family(of: 99).isEmpty)
    }

    // MARK: - Agents

    private func agents(claude: Double, build: Double = 0, codex: Double = 0) -> [RunningProcess] {
        [
            RunningProcess(pid: 22, parent: 1, startedAt: 22, name: "claude", cpuSeconds: claude),
            RunningProcess(pid: 23, parent: 22, startedAt: 23, name: "swift-build", cpuSeconds: build),
            RunningProcess(pid: 24, parent: 22, startedAt: 24, name: "codex", cpuSeconds: 0),
            RunningProcess(pid: 60, parent: 1, startedAt: 60, name: "codex", cpuSeconds: codex),
        ]
    }

    @Test func anAgentIsBusyWhenItsFamilyUsesTheProcessor() {
        var activity = AgentActivity()
        let names = AgentActivity.defaultNames
        #expect(activity.observe(processes: agents(claude: 100), names: names, now: now) == [])
        #expect(activity.observe(processes: agents(claude: 100.15), names: names, now: now.addingTimeInterval(15)) == [])
        #expect(activity.observe(processes: agents(claude: 101.15), names: names, now: now.addingTimeInterval(30)) == ["claude"])
        #expect(activity.observe(processes: agents(claude: 101.15, build: 9), names: names, now: now.addingTimeInterval(45)) == ["claude"])
        #expect(activity.observe(processes: agents(claude: 101.15, build: 9, codex: 5), names: names, now: now.addingTimeInterval(60)) == ["codex"])
        #expect(activity.busy == ["codex"])
    }

    @Test func aTerminalIsBusyWithItsOtherWorkButNotItsDrawingOrItsAgents() {
        func terminal(drawing: Double = 0, claude: Double = 0, build: Double = 0) -> [RunningProcess] {
            [
                RunningProcess(pid: 70, parent: 1, startedAt: 70, name: "ghostty", cpuSeconds: drawing),
                RunningProcess(pid: 71, parent: 70, startedAt: 71, name: "zsh"),
                RunningProcess(pid: 72, parent: 71, startedAt: 72, name: "claude", cpuSeconds: claude),
                RunningProcess(pid: 73, parent: 71, startedAt: 73, name: "swift-build", cpuSeconds: build),
            ]
        }
        var activity = AgentActivity()
        func look(_ processes: [RunningProcess], at seconds: TimeInterval) -> [String] {
            activity.observe(processes: processes, names: ["claude"], terminals: ["Ghostty", "claude"], now: now.addingTimeInterval(seconds))
        }
        #expect(look(terminal(), at: 0) == [])
        #expect(look(terminal(drawing: 9), at: 15) == [])
        #expect(look(terminal(drawing: 9, claude: 5), at: 30) == ["claude"])
        #expect(look(terminal(drawing: 9, claude: 5, build: 4), at: 45) == ["ghostty"])
        #expect(look(terminal(drawing: 9, claude: 9, build: 8), at: 60) == ["claude", "ghostty"])
    }

    @Test func anAgentAppIsBusyExactlyWhileItsFamilyHoldsSleepOff() {
        let processes = [
            RunningProcess(pid: 80, parent: 1, startedAt: 80, name: "T3 Code (Beta)", cpuSeconds: 0),
            RunningProcess(pid: 81, parent: 80, startedAt: 81, name: "T3 Code (Beta) Helper (Renderer)"),
            RunningProcess(pid: 82, parent: 80, startedAt: 82, name: "caffeinate"),
            RunningProcess(pid: 90, parent: 1, startedAt: 90, name: "sharingd"),
        ]
        var drawing = processes
        drawing[0] = RunningProcess(pid: 80, parent: 1, startedAt: 80, name: "T3 Code (Beta)", cpuSeconds: 50)
        var activity = AgentActivity()
        func look(_ processes: [RunningProcess], holding: Set<Int32>, at seconds: TimeInterval) -> [String] {
            activity.observe(processes: processes, names: [], apps: AgentActivity.holdingApps, holdingSleep: holding, now: now.addingTimeInterval(seconds))
        }
        #expect(look(processes, holding: [82, 80], at: 0) == ["T3 Code (Beta)"])
        #expect(look(drawing, holding: [90], at: 15) == [])
        #expect(look(processes, holding: [81], at: 30) == ["T3 Code (Beta)"])
    }

    @Test func t3CodeAlwaysKeepsTheMacAwakeButOtherAgentsOnlyWhenAskedFor() {
        let t3 = RunningProcess(pid: 80, parent: 1, startedAt: 80, name: "T3 Code (Beta)")
        var activity = AgentActivity()
        func look(claude: Double, holding: Set<Int32>, at seconds: TimeInterval) {
            activity.observe(
                processes: agents(claude: claude) + [t3], names: ["claude"], apps: AgentActivity.holdingApps,
                holdingSleep: holding, now: now.addingTimeInterval(seconds)
            )
        }
        look(claude: 0, holding: [80], at: 0)
        #expect(activity.keepsAwake(countingAllAgents: false) && activity.keepsAwake(countingAllAgents: true))
        look(claude: 9, holding: [], at: 15)
        #expect(!activity.keepsAwake(countingAllAgents: false) && activity.keepsAwake(countingAllAgents: true))
        look(claude: 9, holding: [], at: 30)
        #expect(!activity.keepsAwake(countingAllAgents: false) && !activity.keepsAwake(countingAllAgents: true))
    }

    @Test func stopAndSafetyFloorsWinOverWorkButAnExpiredTimerDoesNot() {
        for reason in [AwakeEndReason.user, .batteryFloor, .thermalCritical, .closedLidHeat] {
            #expect(reason.holdsBackAutoStart)
        }
        for reason in [AwakeEndReason.timer, .backstop] {
            #expect(!reason.holdsBackAutoStart)
        }
    }

    @Test func aTimedSessionOutlastsItsTimerWhileWorkHoldsIt() {
        let session = AwakeSession.start(duration: 7200, now: now)
        #expect(session.heldByAgents(at: now.addingTimeInterval(60)).endsAt == session.endsAt)
        let atTheEnd = now.addingTimeInterval(7200)
        let held = session.heldByAgents(at: atTheEnd)
        #expect(held.endsAt == atTheEnd.addingTimeInterval(AwakeSession.agentIdleGrace))
        #expect(!held.followsAgents)
    }

    @Test func anAppHoldingSleepOffKeepsRunningWhenTheLidCloses() {
        let held = AppFreezer.targets(
            apps: apps, processes: processes, policy: AwakeFreezePolicy(mode: .listed), ownPID: 50, agentNames: [], holdingSleep: [12]
        )
        #expect(held.isEmpty)
    }

    @Test func aChildThatExitsDoesNotCountAsWork() {
        var activity = AgentActivity()
        activity.observe(processes: agents(claude: 100, build: 50), names: ["claude"], now: now)
        let withoutTheBuild = [RunningProcess(pid: 22, parent: 1, startedAt: 22, name: "claude", cpuSeconds: 100)]
        #expect(activity.observe(processes: withoutTheBuild, names: ["claude"], now: now.addingTimeInterval(15)) == [])
    }

    @Test func anAgentHasFinishedOnceItSettlesAfterWorking() {
        var activity = AgentActivity()
        let closedAt = now
        activity.observe(processes: agents(claude: 100), names: ["claude"], now: now)
        activity.observe(processes: agents(claude: 105), names: ["claude"], now: now.addingTimeInterval(15))
        #expect(activity.finished(since: closedAt, now: now.addingTimeInterval(30)) == [])
        activity.observe(processes: [], names: ["claude"], now: now.addingTimeInterval(120))
        #expect(activity.finished(since: closedAt, now: now.addingTimeInterval(120)) == ["claude"])
        #expect(activity.finished(since: now.addingTimeInterval(60), now: now.addingTimeInterval(120)) == [])
    }

    // MARK: - Network

    private func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }
    private let hotspot = "Filippo's iPhone"

    @Test func joinsTheHotspotOnlyAfterStayingOfflineAndRetriesSlowly() {
        var handoff = NetworkHandoff()
        #expect(handoff.observe(.init(online: true, network: "Home"), hotspot: hotspot, now: at(0)) == [])
        #expect(handoff.observe(.init(online: false), hotspot: hotspot, now: at(15)) == [])
        #expect(handoff.observe(.init(online: false), hotspot: hotspot, now: at(30)) == [])
        #expect(handoff.observe(.init(online: false), hotspot: hotspot, now: at(45)) == [.joinHotspot])
        #expect(handoff.observe(.init(online: false), hotspot: hotspot, now: at(60)) == [])
        #expect(handoff.observe(.init(online: false), hotspot: hotspot, now: at(75)) == [.joinHotspot])
        #expect(handoff.drops == 1)
    }

    @Test func neverJoinsWithoutAHotspotOrWithWiFiOff() {
        var handoff = NetworkHandoff()
        _ = handoff.observe(.init(online: false), hotspot: " ", now: at(0))
        #expect(handoff.observe(.init(online: false), hotspot: " ", now: at(60)) == [])
        #expect(handoff.observe(.init(online: false, wifiOn: false), hotspot: hotspot, now: at(120)) == [])
    }

    @Test func returnsHomeWhenItIsHeardWellAndCountsHotspotTime() {
        var handoff = NetworkHandoff()
        _ = handoff.observe(.init(online: true, network: "Home"), hotspot: hotspot, now: at(0))
        _ = handoff.observe(.init(online: false), hotspot: hotspot, now: at(15))
        #expect(handoff.homeToLookFor(at: at(15)) == nil)
        _ = handoff.observe(.init(online: true, network: "Filippo’s iPhone"), hotspot: hotspot, now: at(60))
        #expect(handoff.homeToLookFor(at: at(60)) == "Home")

        #expect(handoff.observe(.init(online: true, network: hotspot, homeSignal: -85), hotspot: hotspot, now: at(75)) == [])
        #expect(handoff.homeToLookFor(at: at(90)) == nil)
        #expect(handoff.homeToLookFor(at: at(135)) == "Home")
        #expect(handoff.observe(.init(online: true, network: hotspot, homeSignal: -60), hotspot: hotspot, now: at(135)) == [.returnHome("Home")])

        _ = handoff.observe(.init(online: true, network: "Home"), hotspot: hotspot, now: at(150))
        #expect(handoff.hotspotTime(at: at(500)) == 90)
    }

    @Test func aLookThatHearsNothingWaitsBeforeLookingAgain() {
        var handoff = NetworkHandoff()
        _ = handoff.observe(.init(online: true, network: "Home"), hotspot: hotspot, now: at(0))
        #expect(handoff.homeToLookFor(at: at(10)) == nil)
        _ = handoff.observe(.init(online: true, network: hotspot), hotspot: hotspot, now: at(15))
        #expect(handoff.homeToLookFor(at: at(15)) == "Home")
        _ = handoff.observe(.init(online: true, network: hotspot, lookedForHome: true), hotspot: hotspot, now: at(20))
        #expect(handoff.homeToLookFor(at: at(25)) == nil)
        #expect(handoff.homeToLookFor(at: at(80)) == "Home")
    }

    @Test func aHomeNetworkThatDropsRightAfterReturningIsLeftAloneForAWhile() {
        var handoff = NetworkHandoff()
        _ = handoff.observe(.init(online: true, network: "Home"), hotspot: hotspot, now: at(0))
        _ = handoff.observe(.init(online: true, network: hotspot), hotspot: hotspot, now: at(100))
        #expect(handoff.observe(.init(online: true, network: hotspot, homeSignal: -50), hotspot: hotspot, now: at(200)) == [.returnHome("Home")])
        _ = handoff.observe(.init(online: false, network: "Home"), hotspot: hotspot, now: at(230))
        #expect(handoff.observe(.init(online: false, network: "Home"), hotspot: hotspot, now: at(260)) == [.joinHotspot])
        _ = handoff.observe(.init(online: true, network: hotspot), hotspot: hotspot, now: at(280))
        #expect(handoff.homeToLookFor(at: at(600)) == nil)
        #expect(handoff.homeToLookFor(at: at(230 + NetworkHandoff.homeDistrust)) == "Home")
        #expect(handoff.drops == 1)
    }

    @Test func nudgesAgentsOnlyAfterALongOutage() {
        var handoff = NetworkHandoff()
        _ = handoff.observe(.init(online: false), hotspot: "", now: at(0))
        #expect(handoff.observe(.init(online: true), hotspot: "", now: at(60)) == [])
        _ = handoff.observe(.init(online: false), hotspot: "", now: at(100))
        #expect(handoff.observe(.init(online: true), hotspot: "", now: at(190)) == [.nudgeAgents])
        #expect(handoff.observe(.init(online: true), hotspot: "", now: at(205)) == [])
        #expect(handoff.drops == 2)
    }

    @Test func aPhonesCurlyApostropheMatchesATypedOne() {
        #expect(NetworkHandoff.sameNetwork("Filippo’s iPhone", "Filippo's iPhone "))
        #expect(!NetworkHandoff.sameNetwork("", ""))
        #expect(!NetworkHandoff.sameNetwork("Home", "Home 5G"))
    }

    @Test func findsOnlyThePanesMarkedOn() {
        let listing = "%0 \n%1 on\n%2 off\n%13 on\nstray line on\n"
        #expect(TmuxNudge.markedPanes(in: listing) == ["%1", "%13"])
    }

    // MARK: - Report

    @Test func theReportTellsOnlyWhatHappened() {
        let quiet = ClosedLidReport(
            closedAt: now, openedAt: at(7800), batteryAtClose: 80, batteryAtOpen: 80,
            networkDrops: 0, hotspotTime: 0, finishedAgents: []
        )
        #expect(quiet.summary(in: .english) == "Closed 2h 10m")

        let eventful = ClosedLidReport(
            closedAt: now, openedAt: at(7800), batteryAtClose: 80, batteryAtOpen: 66,
            networkDrops: 2, hotspotTime: 2400, finishedAgents: ["claude", "codex"], endReason: .batteryFloor
        )
        #expect(eventful.summary(in: .english)
            == "Closed 2h 10m · battery −14% · hotspot 40m · 2 network drops · claude, codex finished · stopped on low battery")
        #expect(eventful.summary(in: .portuguese).hasPrefix("Fechado 2h 10m · bateria −14%"))
    }

    @Test func aLidTappedShutIsNotWorthTelling() {
        let tap = ClosedLidReport(closedAt: now, openedAt: at(20), batteryAtClose: nil, batteryAtOpen: nil, networkDrops: 0, hotspotTime: 0, finishedAgents: [])
        #expect(!tap.isWorthTelling)
        #expect(ClosedLidReport(closedAt: now, openedAt: at(20), batteryAtClose: nil, batteryAtOpen: nil, networkDrops: 0, hotspotTime: 0, finishedAgents: [], endReason: .timer).isWorthTelling)
    }

    // MARK: - CLI

    @Test func parsesFollowingAgentsAndNudgeCommands() {
        #expect(AwakeCLIParser.parse(subcommandArguments: ["start", "agents"]) == .success(.follow))
        #expect(AwakeCLIParser.parse(subcommandArguments: ["start", "2h"]) == .success(.start(seconds: 7200)))
        #expect(AwakeCLIParser.parse(subcommandArguments: ["nudge", "on"]) == .success(.nudge(true)))
        #expect(AwakeCLIParser.parse(subcommandArguments: ["nudge", "off"]) == .success(.nudge(false)))
        #expect((try? AwakeCLIParser.parse(subcommandArguments: ["nudge"]).get()) == nil)
    }
}
