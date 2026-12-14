import Foundation
import Testing
@testable import JournalCore

struct MeetingDetectorTests {
    private let t0 = Date(timeIntervalSince1970: 10_000)

    @Test func onlyLooksUpWindowsWhileIdentifyingACall() {
        var detector = MeetingDetector()
        #expect(detector.probeScope == .candidates)
        detector.userStartedRecording(manual: true, at: t0)
        #expect(detector.probeScope == .levels)
        detector.userStoppedRecording(at: t0)
        #expect(detector.probeScope == .candidates)
        detector.userStartedRecording(manual: false, bundleID: "us.zoom.xos", at: t0)
        #expect(detector.probeScope == .microphone)
        detector.userStoppedRecording(at: t0)
        #expect(detector.probeScope == .microphone)
        _ = detector.tick(MeetingProbe(now: t0.addingTimeInterval(31), activeAudioApps: []))
        #expect(detector.probeScope == .candidates)
    }

    @Test func promptsAfterSustainedKnownCallAppAndNeverAutoRecords() {
        var detector = MeetingDetector(sustainSeconds: 8, promptTimeoutSeconds: 20)
        let zoom = AudioAppActivity(pid: 42, bundleID: "us.zoom.xos", name: "zoom.us", isInputRunning: true, isOutputRunning: true)

        #expect(detector.tick(MeetingProbe(now: t0, activeAudioApps: [zoom])) == .none)
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(7), activeAudioApps: [zoom])) == .none)

        let action = detector.tick(MeetingProbe(now: t0.addingTimeInterval(8), activeAudioApps: [zoom]))
        #expect(action == .showPrompt(DetectedMeeting(appName: "zoom.us", bundleID: "us.zoom.xos", pid: 42, windowTitle: nil, isBrowserCall: false)))

        // Prompt times out cleanly after 20s if ignored.
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(28), activeAudioApps: [zoom])) == .dismissPrompt)
        // Does not re-nag while the same call is still going.
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(50), activeAudioApps: [zoom])) == .none)
    }

    @Test func detectsGoogleMeetInBrowserAndIgnoresRandomVoiceNotes() {
        var detector = MeetingDetector(sustainSeconds: 8)
        let chrome = AudioAppActivity(pid: 99, bundleID: "com.google.Chrome", name: "Google Chrome", isInputRunning: true, isOutputRunning: false)
        let meetWin = VisibleWindowInfo(ownerPID: 99, bundleID: "com.google.Chrome", title: "Meet - abc-defg-hij", place: "https://meet.google.com/abc-defg-hij")
        let waVoiceNote = AudioAppActivity(pid: 77, bundleID: "net.whatsapp.WhatsApp", name: "WhatsApp", isInputRunning: true, isOutputRunning: false)

        // WhatsApp mic-only (voice note) must NOT trigger.
        #expect(detector.tick(MeetingProbe(now: t0, activeAudioApps: [waVoiceNote])) == .none)
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(15), activeAudioApps: [waVoiceNote])) == .none)

        // Chrome with Meet tab triggers after sustain.
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(20), activeAudioApps: [chrome], visibleWindows: [meetWin])) == .none)
        let shown = detector.tick(MeetingProbe(now: t0.addingTimeInterval(28), activeAudioApps: [chrome], visibleWindows: [meetWin]))
        #expect(shown == .showPrompt(DetectedMeeting(appName: "Google Meet", bundleID: "com.google.Chrome", pid: 99, windowTitle: "Meet - abc-defg-hij", isBrowserCall: true)))
    }

    @Test func ignoresOwnProcessDictationExcludedAndMutedApps() {
        var detector = MeetingDetector(sustainSeconds: 2)
        let own = AudioAppActivity(pid: 10, bundleID: "us.zoom.xos", name: "Self", isInputRunning: true, isOutputRunning: true)
        let muted = AudioAppActivity(pid: 11, bundleID: "com.hnc.Discord", name: "Discord", isInputRunning: true, isOutputRunning: true)

        #expect(detector.tick(MeetingProbe(now: t0, activeAudioApps: [own], ownPID: 10)) == .none)
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(5), activeAudioApps: [own], ownPID: 10)) == .none)

        #expect(detector.tick(MeetingProbe(now: t0, activeAudioApps: [muted], mutedBundleIDs: ["com.hnc.Discord"])) == .none)
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(5), activeAudioApps: [muted], mutedBundleIDs: ["com.hnc.Discord"])) == .none)
    }

    @Test func stopsAfterDisconnectGraceAndAsksOnExtendedSilence() {
        var detector = MeetingDetector(sustainSeconds: 2, endGraceSeconds: 25, silenceCheckSeconds: 300)
        let zoom = AudioAppActivity(pid: 42, bundleID: "us.zoom.xos", name: "Zoom", isInputRunning: true, isOutputRunning: true)
        detector.userStartedRecording(manual: false, bundleID: "us.zoom.xos", at: t0)

        // Brief 10s disconnect (e.g. call reconnect) must NOT stop recording.
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(10), activeAudioApps: [], micLevel: 0.2, systemLevel: 0.2)) == .none)
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(20), activeAudioApps: [zoom], micLevel: 0.2, systemLevel: 0.2)) == .none)

        // 25s sustained disconnect stops recording cleanly.
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(30), activeAudioApps: [], micLevel: 0.2, systemLevel: 0.2)) == .none)
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(55), activeAudioApps: [], micLevel: 0.2, systemLevel: 0.2)) == .stopRecording(reason: .ended))

        // Manual recording ignores mic-drop disconnect, asks after 5 minutes of dual silence, and stops on lock.
        detector.userStartedRecording(manual: true, at: t0.addingTimeInterval(100))
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(101), activeAudioApps: [], micLevel: 0.0, systemLevel: 0.0)) == .none)
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(401), activeAudioApps: [], micLevel: 0.0, systemLevel: 0.0)) == .askStillGoing)
        #expect(detector.tick(MeetingProbe(now: t0.addingTimeInterval(405), activeAudioApps: [], isLocked: true)) == .stopRecording(reason: .locked))
    }
}
