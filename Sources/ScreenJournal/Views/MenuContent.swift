import JournalCore
import SwiftUI

struct StatusIcon: View {
    let model: AppModel
    let awake: AwakeController
    let meetings: MeetingController

    var body: some View {
        if meetings.isRecording {
            HStack(spacing: 4) {
                Image(systemName: "record.circle.fill")
                Text(meetings.recordingClockText)
                    .monospacedDigit()
            }
        } else if awake.isActive, !awake.countdownText.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                Text(awake.countdownText)
                    .monospacedDigit()
            }
        } else {
            Image(systemName: symbol)
        }
    }

    private var symbol: String {
        switch model.status {
        case .recording, .starting: "camera.aperture"
        case .paused: "pause.circle"
        case .resting: "moon.zzz"
        case .needsScreenAccess, .failing: "exclamationmark.triangle"
        }
    }
}

struct MenuContent: View {
    let model: AppModel
    let windows: WindowPresenter
    @Environment(\.language) private var language

    private var awake: AwakeController { windows.awake }
    private var meetings: MeetingController { windows.meetings }

    var body: some View {
        journalSection
        Divider()
        meetingSection
        Divider()
        showSection
        Divider()
        awakeSection
        Divider()
        Button(language("Settings…")) { windows.showSettings() }
            .keyboardShortcut(",")
        if model.updater.isAvailable {
            Button(language("Check for Updates…"), action: model.updater.checkForUpdates)
        }
        Button(language("Quit Screen Journal")) { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    @ViewBuilder
    private var journalSection: some View {
        if model.status == .paused {
            Button(language("%@ · Resume", pausedLine)) { model.resume() }
        } else {
            Text(headline)
            if model.status == .needsScreenAccess {
                Button(language("Turn Screen Access Back On…")) { windows.showOnboarding(at: .screenAccess) }
            }
            if model.pausedUntil == nil {
                Menu(language("Pause")) {
                    Button(language("For 15 Minutes")) { model.pause(for: 15 * 60) }
                    Button(language("For 1 Hour")) { model.pause(for: 60 * 60) }
                    Button(language("Until I Resume")) { model.pause(for: nil) }
                }
            } else {
                Button(language("Resume")) { model.resume() }
            }
        }
    }

    @ViewBuilder
    private var meetingSection: some View {
        if meetings.isRecording {
            Button(language("Stop Recording · %@", meetings.recordingClockText)) {
                Task { await meetings.stopRecordingAndProcess() }
            }
        } else {
            Button(language("Record Meeting")) {
                meetings.startManualRecording()
            }
        }
        Button(language("Meetings…")) { windows.showMeetings() }
    }

    @ViewBuilder
    private var showSection: some View {
        let show = windows.showAndTell
        if show.isRecording {
            Button(language("Finish Show & Tell")) { show.toggle() }
        } else {
            Button(language("Show & Tell")) { show.toggle() }
        }
    }

    @ViewBuilder
    private var awakeSection: some View {
        awakeMenu
        if let error = awake.lastError {
            Text(error)
        }
    }

    @ViewBuilder
    private var awakeMenu: some View {
        if awake.isActive {
            Menu(language("Keep Awake · %@", awake.countdownText)) {
                awakeStatus
                Button(language("Extend +30 Minutes")) {
                    Task { _ = await awake.extendSession(by: 30 * 60) }
                }
                Button(language("Extend +1 Hour")) {
                    Task { _ = await awake.extendSession(by: 60 * 60) }
                }
                Button(language("Extend +2 Hours")) {
                    Task { _ = await awake.extendSession(by: 2 * 60 * 60) }
                }
                Divider()
                Button(language("Stop Keeping Awake")) {
                    Task { _ = await awake.endSession(reason: .user) }
                }
            }
        } else {
            Menu(language("Keep Awake")) {
                awakeStatus
                Button(language("While Agents Work")) {
                    Task { _ = await awake.startFollowingAgents() }
                }
                Divider()
                Button(language("30 Minutes")) {
                    Task { _ = await awake.startSession(duration: 30 * 60) }
                }
                Button(language("1 Hour")) {
                    Task { _ = await awake.startSession(duration: 60 * 60) }
                }
                Button(language("2 Hours")) {
                    Task { _ = await awake.startSession(duration: 2 * 60 * 60) }
                }
                Button(language("4 Hours")) {
                    Task { _ = await awake.startSession(duration: 4 * 60 * 60) }
                }
                Button(language("8 Hours")) {
                    Task { _ = await awake.startSession(duration: 8 * 60 * 60) }
                }
            }
        }
    }

    @ViewBuilder
    private var awakeStatus: some View {
        if let awakeLine {
            Text(awakeLine)
        }
        if let report = awake.lastReport {
            Text(report.summary(in: language))
        }
        if awakeLine != nil || awake.lastReport != nil {
            Divider()
        }
    }

    private var awakeLine: String? {
        guard let session = awake.session else { return nil }
        if session.followsAgents, !awake.busyAgents.isEmpty {
            return language("Awake · %@ working", awake.busyAgents.joined(separator: ", "))
        }
        let until = session.endsAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(language.locale))
        return language("Awake · %@ left (until %@)", awake.countdownText, until)
    }

    private var headline: String {
        switch model.status {
        case .starting: language("Starting…")
        case .recording: recordingLine
        case .paused: pausedLine
        case .resting: language("Resting while you're away")
        case .needsScreenAccess: language("Needs Screen Recording access")
        case .failing: language("Can't capture right now")
        }
    }

    private var recordingLine: String {
        let moments = model.momentsToday == 1 ? language("1 moment") : language("%@ moments", model.momentsToday.formatted(.number.locale(language.locale)))
        guard model.bytesToday > 0 else { return language("Recording · %@ today", moments) }
        return language("Recording · %@ today · %@", moments, ByteCountFormatter.string(fromByteCount: model.bytesToday, countStyle: .file))
    }

    private var pausedLine: String {
        guard let until = model.pausedUntil, until < .distantFuture else { return language("Paused") }
        return language("Paused until %@", until.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(language.locale)))
    }
}
