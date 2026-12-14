import Foundation

/// One macOS process currently holding audio input and/or output.
public struct AudioAppActivity: Equatable, Sendable {
    public let pid: Int32
    public let bundleID: String
    public let name: String
    public let isInputRunning: Bool
    public let isOutputRunning: Bool

    public init(pid: Int32, bundleID: String, name: String, isInputRunning: Bool, isOutputRunning: Bool) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.isInputRunning = isInputRunning
        self.isOutputRunning = isOutputRunning
    }
}

/// Lightweight window metadata used to recognize browser-hosted meetings (Google Meet, Teams web, Zoom web, etc.).
public struct VisibleWindowInfo: Equatable, Sendable {
    public let ownerPID: Int32
    public let bundleID: String?
    public let title: String
    public let place: String?

    public init(ownerPID: Int32, bundleID: String?, title: String, place: String? = nil) {
        self.ownerPID = ownerPID
        self.bundleID = bundleID
        self.title = title
        self.place = place
    }
}

/// Snapshot fed into `MeetingDetector` on each tick (or audio-state change).
public struct MeetingProbe: Equatable, Sendable {
    public let now: Date
    public let activeAudioApps: [AudioAppActivity]
    public let visibleWindows: [VisibleWindowInfo]
    public let ownPID: Int32
    public let excludedBundleIDs: Set<String>
    public let mutedBundleIDs: Set<String>
    public let isLocked: Bool
    public let isDictating: Bool
    /// Normalized 0...1 audio levels while recording, used for dual-silence check.
    public let micLevel: Float
    public let systemLevel: Float

    public init(
        now: Date,
        activeAudioApps: [AudioAppActivity],
        visibleWindows: [VisibleWindowInfo] = [],
        ownPID: Int32 = 0,
        excludedBundleIDs: Set<String> = [],
        mutedBundleIDs: Set<String> = [],
        isLocked: Bool = false,
        isDictating: Bool = false,
        micLevel: Float = 0,
        systemLevel: Float = 0
    ) {
        self.now = now
        self.activeAudioApps = activeAudioApps
        self.visibleWindows = visibleWindows
        self.ownPID = ownPID
        self.excludedBundleIDs = excludedBundleIDs
        self.mutedBundleIDs = mutedBundleIDs
        self.isLocked = isLocked
        self.isDictating = isDictating
        self.micLevel = micLevel
        self.systemLevel = systemLevel
    }
}

public struct DetectedMeeting: Equatable, Sendable {
    public let appName: String
    public let bundleID: String
    public let pid: Int32
    public let windowTitle: String?
    public let isBrowserCall: Bool

    public init(appName: String, bundleID: String, pid: Int32, windowTitle: String?, isBrowserCall: Bool) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.isBrowserCall = isBrowserCall
    }
}

public enum MeetingStopReason: String, Codable, Equatable, Sendable {
    case ended
    case silence
    case locked
    case maxDuration
    case manual
}

public enum MeetingDetectorAction: Equatable, Sendable {
    case none
    case showPrompt(DetectedMeeting)
    case dismissPrompt
    case askStillGoing
    case stopRecording(reason: MeetingStopReason)
}

/// Pure meeting-detection and active-recording lifecycle state machine.
/// Never auto-starts recording — only asks the user with `.showPrompt`.
public struct MeetingDetector: Equatable, Sendable {
    public static let knownCallBundles: Set<String> = [
        "us.zoom.xos",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.apple.FaceTime",
        "com.apple.avconferenced",
        "com.apple.telephonyutilities.callservicesd",
        "com.cisco.webexmeetingsapp",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "com.loom.desktop",
        "com.brave.Browser.app.meet",
        "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan", // Google Meet PWA
    ]

    /// Messenger apps where short voice notes are common; require full duplex (mic + output) or call window.
    public static let messengerBundles: Set<String> = [
        "net.whatsapp.WhatsApp",
        "desktop.WhatsApp",
        "ru.keepcoder.Telegram",
    ]

    public static let browserBundles: Set<String> = [
        "com.google.Chrome",
        "com.apple.Safari",
        "company.thebrowser.Browser", // Arc
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "app.zen-browser.zen",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
    ]

    public static let browserMeetingMarkers: [String] = [
        "meet.google.com",
        "google meet",
        "meet - ",
        "meet – ",
        "zoom.us",
        "zoom meeting",
        "teams.microsoft.com",
        "teams.live.com",
        "microsoft teams",
        "app.slack.com/huddle",
        "huddle",
        "discord.com/channels",
        "whereby.com",
        "around.co",
        "cal.com/video",
        "webex.com",
        "riverside.fm",
        "gather.town",
        "daily.co",
        "livekit",
    ]

    public let sustainSeconds: TimeInterval
    public let browserFallbackSustainSeconds: TimeInterval
    public let promptTimeoutSeconds: TimeInterval
    public let dismissResetSilenceSeconds: TimeInterval
    public let endGraceSeconds: TimeInterval
    public let silenceCheckSeconds: TimeInterval
    public let maxRecordingSeconds: TimeInterval

    private enum Phase: Equatable, Sendable {
        case idle
        case sustaining(candidate: DetectedMeeting, since: Date, requiredSustain: TimeInterval)
        case prompting(candidate: DetectedMeeting, shownAt: Date)
        case dismissed(bundleID: String, lastSeenActiveAt: Date)
        case recording(
            manual: Bool,
            startedAt: Date,
            activeBundleID: String?,
            disconnectedSince: Date?,
            silentSince: Date?,
            stillGoingAsked: Bool
        )
    }

    private var phase: Phase = .idle

    public init(
        sustainSeconds: TimeInterval = 8,
        browserFallbackSustainSeconds: TimeInterval = 10,
        promptTimeoutSeconds: TimeInterval = 20,
        dismissResetSilenceSeconds: TimeInterval = 30,
        endGraceSeconds: TimeInterval = 25,
        silenceCheckSeconds: TimeInterval = 300,
        maxRecordingSeconds: TimeInterval = 10_800
    ) {
        self.sustainSeconds = sustainSeconds
        self.browserFallbackSustainSeconds = browserFallbackSustainSeconds
        self.promptTimeoutSeconds = promptTimeoutSeconds
        self.dismissResetSilenceSeconds = dismissResetSilenceSeconds
        self.endGraceSeconds = endGraceSeconds
        self.silenceCheckSeconds = silenceCheckSeconds
        self.maxRecordingSeconds = maxRecordingSeconds
    }

    public mutating func userStartedRecording(manual: Bool, bundleID: String? = nil, at now: Date) {
        let activeBundle: String?
        if let bundleID {
            activeBundle = bundleID
        } else if case .prompting(let candidate, _) = phase {
            activeBundle = candidate.bundleID
        } else {
            activeBundle = nil
        }
        phase = .recording(
            manual: manual,
            startedAt: now,
            activeBundleID: activeBundle,
            disconnectedSince: nil,
            silentSince: nil,
            stillGoingAsked: false
        )
    }

    public mutating func userDismissedPrompt(at now: Date) {
        if case .prompting(let candidate, _) = phase {
            phase = .dismissed(bundleID: candidate.bundleID, lastSeenActiveAt: now)
        }
    }

    public mutating func userConfirmedStillGoing(at now: Date) {
        if case .recording(let manual, let startedAt, let bundleID, let disconnectedSince, _, _) = phase {
            phase = .recording(
                manual: manual,
                startedAt: startedAt,
                activeBundleID: bundleID,
                disconnectedSince: disconnectedSince,
                silentSince: nil,
                stillGoingAsked: false
            )
        }
    }

    public mutating func userStoppedRecording(at now: Date) {
        if case .recording(_, _, let bundleID?, _, _, _) = phase {
            phase = .dismissed(bundleID: bundleID, lastSeenActiveAt: now)
        } else {
            phase = .idle
        }
    }

    public enum ProbeScope: Sendable {
        case levels, microphone, candidates
    }

    public var probeScope: ProbeScope {
        switch phase {
        case .recording(let manual, _, _, _, _, _): return manual ? .levels : .microphone
        case .dismissed: return .microphone
        default: return .candidates
        }
    }

    public mutating func tick(_ probe: MeetingProbe) -> MeetingDetectorAction {

        switch phase {
        case .recording(let manual, let startedAt, let activeBundleID, var disconnectedSince, var silentSince, var stillGoingAsked):
            if probe.isLocked {
                phase = .idle
                return .stopRecording(reason: .locked)
            }
            if probe.now.timeIntervalSince(startedAt) >= maxRecordingSeconds {
                phase = .idle
                return .stopRecording(reason: .maxDuration)
            }

            // Auto-detected recordings stop gracefully once the meeting app releases the mic for `endGraceSeconds`.
            if !manual {
                let appStillUsingMic = probe.activeAudioApps.contains { app in
                    app.pid != probe.ownPID && app.isInputRunning && (activeBundleID == nil || app.bundleID == activeBundleID)
                }
                if appStillUsingMic {
                    disconnectedSince = nil
                } else {
                    if disconnectedSince == nil { disconnectedSince = probe.now }
                    if let disconnectedSince, probe.now.timeIntervalSince(disconnectedSince) >= endGraceSeconds {
                        phase = .idle
                        return .stopRecording(reason: .ended)
                    }
                }
            }

            // Dual-channel silence backstop ("Still in a meeting?") for forgotten recordings.
            let isSilent = probe.micLevel < 0.03 && probe.systemLevel < 0.03
            if isSilent {
                if silentSince == nil { silentSince = probe.now }
                if let silentSince, !stillGoingAsked, probe.now.timeIntervalSince(silentSince) >= silenceCheckSeconds {
                    stillGoingAsked = true
                    phase = .recording(
                        manual: manual,
                        startedAt: startedAt,
                        activeBundleID: activeBundleID,
                        disconnectedSince: disconnectedSince,
                        silentSince: silentSince,
                        stillGoingAsked: true
                    )
                    return .askStillGoing
                }
            } else {
                silentSince = nil
                stillGoingAsked = false
            }

            phase = .recording(
                manual: manual,
                startedAt: startedAt,
                activeBundleID: activeBundleID,
                disconnectedSince: disconnectedSince,
                silentSince: silentSince,
                stillGoingAsked: stillGoingAsked
            )
            return .none

        case .dismissed(let dismissedBundleID, let lastSeenActiveAt):
            let stillActive = probe.activeAudioApps.contains { $0.pid != probe.ownPID && $0.bundleID == dismissedBundleID && $0.isInputRunning }
            if stillActive {
                phase = .dismissed(bundleID: dismissedBundleID, lastSeenActiveAt: probe.now)
                return .none
            }
            if probe.now.timeIntervalSince(lastSeenActiveAt) >= dismissResetSilenceSeconds {
                phase = .idle
            }
            return .none

        case .prompting(let candidate, let shownAt):
            if probe.isLocked || probe.isDictating {
                phase = .idle
                return .dismissPrompt
            }
            guard let info = detectCandidate(from: probe), info.candidate.bundleID == candidate.bundleID else {
                phase = .idle
                return .dismissPrompt
            }
            if probe.now.timeIntervalSince(shownAt) >= promptTimeoutSeconds {
                phase = .dismissed(bundleID: candidate.bundleID, lastSeenActiveAt: probe.now)
                return .dismissPrompt
            }
            return .none

        case .sustaining(let existing, let since, let required):
            if probe.isLocked || probe.isDictating {
                phase = .idle
                return .none
            }
            guard let info = detectCandidate(from: probe) else {
                phase = .idle
                return .none
            }
            if info.candidate.bundleID != existing.bundleID {
                phase = .sustaining(candidate: info.candidate, since: probe.now, requiredSustain: info.requiredSustain)
                return .none
            }
            if probe.now.timeIntervalSince(since) >= required {
                phase = .prompting(candidate: info.candidate, shownAt: probe.now)
                return .showPrompt(info.candidate)
            }
            return .none

        case .idle:
            if probe.isLocked || probe.isDictating { return .none }
            guard let info = detectCandidate(from: probe) else { return .none }
            phase = .sustaining(candidate: info.candidate, since: probe.now, requiredSustain: info.requiredSustain)
            return .none
        }
    }

    private func detectCandidate(from probe: MeetingProbe) -> (candidate: DetectedMeeting, requiredSustain: TimeInterval)? {
        let inputApps = probe.activeAudioApps.filter { app in
            app.isInputRunning
                && app.pid != probe.ownPID
                && !probe.excludedBundleIDs.contains(app.bundleID)
                && !probe.mutedBundleIDs.contains(app.bundleID)
        }
        guard !inputApps.isEmpty else { return nil }

        // 1. Dedicated call apps (Zoom, Teams, FaceTime, iPhone Continuity, Slack, Discord, Webex, Meet PWA).
        if let app = inputApps.first(where: { Self.knownCallBundles.contains($0.bundleID) }) {
            let win = probe.visibleWindows.first { $0.bundleID == app.bundleID || $0.ownerPID == app.pid }
            let friendlyName = Self.friendlyName(for: app)
            return (
                DetectedMeeting(appName: friendlyName, bundleID: app.bundleID, pid: app.pid, windowTitle: win?.title, isBrowserCall: false),
                sustainSeconds
            )
        }

        // 2. Messenger apps (WhatsApp, Telegram): require duplex audio (input + output) to ignore voice-note recording.
        if let app = inputApps.first(where: { Self.messengerBundles.contains($0.bundleID) && $0.isOutputRunning }) {
            let win = probe.visibleWindows.first { $0.bundleID == app.bundleID || $0.ownerPID == app.pid }
            return (
                DetectedMeeting(appName: app.name, bundleID: app.bundleID, pid: app.pid, windowTitle: win?.title, isBrowserCall: false),
                sustainSeconds
            )
        }

        // 3. Browsers: explicit meeting URL/title match OR 10s full-duplex fallback for unknown WebRTC sites.
        if let browser = inputApps.first(where: { Self.browserBundles.contains($0.bundleID) }) {
            let browserWindows = probe.visibleWindows.filter { $0.bundleID == browser.bundleID || $0.ownerPID == browser.pid }
            if let meetingWindow = browserWindows.first(where: Self.isBrowserMeetingWindow) {
                let name = Self.browserMeetingName(window: meetingWindow, fallbackApp: browser.name)
                return (
                    DetectedMeeting(appName: name, bundleID: browser.bundleID, pid: browser.pid, windowTitle: meetingWindow.title, isBrowserCall: true),
                    sustainSeconds
                )
            }
            if browser.isOutputRunning {
                let firstTitle = browserWindows.first?.title
                return (
                    DetectedMeeting(appName: browser.name, bundleID: browser.bundleID, pid: browser.pid, windowTitle: firstTitle, isBrowserCall: true),
                    browserFallbackSustainSeconds
                )
            }
        }

        return nil
    }

    private static func isBrowserMeetingWindow(_ window: VisibleWindowInfo) -> Bool {
        let haystack = "\(window.title) \(window.place ?? "")".lowercased()
        return browserMeetingMarkers.contains { haystack.contains($0) }
    }

    private static func browserMeetingName(window: VisibleWindowInfo, fallbackApp: String) -> String {
        let haystack = "\(window.title) \(window.place ?? "")".lowercased()
        if haystack.contains("meet.google.com") || haystack.contains("google meet") || haystack.contains("meet - ") || haystack.contains("meet – ") {
            return "Google Meet"
        }
        if haystack.contains("teams.microsoft.com") || haystack.contains("teams.live.com") || haystack.contains("microsoft teams") {
            return "Microsoft Teams"
        }
        if haystack.contains("zoom.us") || haystack.contains("zoom meeting") {
            return "Zoom"
        }
        if haystack.contains("huddle") { return "Slack Huddle" }
        if haystack.contains("discord.com") { return "Discord" }
        return fallbackApp
    }

    private static func friendlyName(for app: AudioAppActivity) -> String {
        switch app.bundleID {
        case "com.apple.avconferenced", "com.apple.telephonyutilities.callservicesd":
            return "Phone / FaceTime"
        case "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan":
            return "Google Meet"
        default:
            return app.name
        }
    }
}
