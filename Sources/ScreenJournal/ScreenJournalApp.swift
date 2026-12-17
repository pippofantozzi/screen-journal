import AppKit
import JournalCore
import SwiftUI

struct ScreenJournalApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            Localized { MenuContent(model: delegate.model, windows: delegate.windows) }
        } label: {
            StatusIcon(model: delegate.model, awake: delegate.windows.awake, meetings: delegate.windows.meetings)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    lazy var windows = WindowPresenter(model: model)
    private var terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if RunningApp.anotherIsRunning {
            NSApp.terminate(nil)
            return
        }
        quitGracefullyOnSIGTERM()
        windows.useWhatsAppShortcut(Preferences.currentWhatsAppShortcut)
        windows.startDictation()
        windows.startShowAndTell()
        windows.startAwake()
        windows.startMeetings()
        if model.isOnboarded {
            model.start()
            if model.shouldAskForContext {
                model.markAskedForContext()
                windows.showOnboarding(at: .context)
            }
        } else {
            windows.showOnboarding()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        windows.stopMeetings()
        windows.stopAwake()
        model.stop()
    }

    /// `kill`/`pkill` would otherwise drop the open frames; route them through a normal quit so they're written.
    private func quitGracefullyOnSIGTERM() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        terminationSignal = source
    }
}

/// Owns the app's few AppKit windows; a menu-bar app has no window scene to lean on.
@MainActor
final class WindowPresenter {
    private let model: AppModel
    private var windows: [String: NSWindow] = [:]
    private var closeTokens: [String: NSObjectProtocol] = [:]
    private var whatsappHotKey: GlobalHotKey?
    private var whatsappTap: KeyWatcher?
    private var waitForWhatsAppTrust: Task<Void, Never>?
    let dictation = DictationController()
    let showAndTell = ShowController()
    let awake = AwakeController()
    let meetings: MeetingController
    let navigation = MainNavigation()

    init(model: AppModel) {
        self.model = model
        self.meetings = MeetingController(journalStore: model.store)
    }

    func showOnboarding(at step: OnboardingView.Step? = nil) {
        if let step { UserDefaults.standard.set(step.rawValue, forKey: OnboardingView.stepKey) }
        show("onboarding", title: language("Welcome"), size: CGSize(width: 520, height: 480), chromeless: true) {
            OnboardingView(
                model: self.model,
                onFinish: { [weak self] in self?.close("onboarding") }
            )
        }
    }

    func showSettings() {
        showMain(pane: navigation.lastSettingsPane)
    }

    func showMeetings() {
        showMain(pane: .meetings)
    }

    /// One window for everything she opens the app to do: her meetings on top, each setting's pane below.
    private func showMain(pane: MainView.Pane) {
        navigation.pane = pane
        show("main", title: "Screen Journal", size: CGSize(width: 940, height: 660)) {
            MainView(
                model: self.model,
                dictation: self.dictation,
                showAndTell: self.showAndTell,
                awake: self.awake,
                meetings: self.meetings,
                navigation: self.navigation,
                useWhatsAppShortcut: { [weak self] in self?.useWhatsAppShortcut($0) }
            )
        }
    }

    /// Off, ⇧⌥E from any app, or a bare Left ⌘ tap while WhatsApp is in front.
    func useWhatsAppShortcut(_ shortcut: WhatsApp.Shortcut) {
        whatsappHotKey = nil
        whatsappTap = nil
        waitForWhatsAppTrust?.cancel()
        switch shortcut {
        case .off: break
        case .hotKey:
            let key = GlobalHotKey.whatsappExport
            whatsappHotKey = GlobalHotKey(keyCode: key.keyCode, modifiers: key.modifiers) { [weak self] in self?.showWhatsAppExport() }
        case .leftCommand: startWhatsAppTap()
        }
    }

    /// Like dictation, waits for the Accessibility grant if it wasn't given yet.
    private func startWhatsAppTap() {
        guard WindowContext.isTrusted else {
            waitForWhatsAppTrust = Task { [weak self] in
                while !Task.isCancelled, !WindowContext.isTrusted { try? await Task.sleep(for: .seconds(2)) }
                if !Task.isCancelled { self?.startWhatsAppTap() }
            }
            return
        }
        let key = KeyWatcher.leftCommand
        whatsappTap = KeyWatcher(keyCode: key.keyCode, deviceMask: key.deviceMask) { [weak self] in
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == WhatsAppWindow.bundleID else { return }
            self?.showWhatsAppExport()
        }
    }

    func startDictation() {
        // Any Keychain prompt shows now, not in the middle of her first dictation.
        _ = GatewayKey.current()
        dictation.use(Preferences.currentDictationKey)
        dictation.startPolishShortcut()
    }

    /// Dictation and Show & Tell share the microphone, one at a time.
    func startShowAndTell() {
        showAndTell.isDictating = { [weak self] in self?.dictation.isRecording == true }
        dictation.isMicrophoneBusy = { [weak self] in self?.showAndTell.isRecording == true }
        showAndTell.startShortcut()
    }

    func startAwake() {
        awake.start()
    }

    func stopAwake() {
        awake.stopSync()
    }

    func startMeetings() {
        meetings.start(
            isDictating: { [weak self] in self?.dictation.isRecording == true || self?.showAndTell.isRecording == true },
            onOpenMeetings: { [weak self] in self?.showMeetings() }
        )
    }

    func stopMeetings() {
        meetings.stopSyncForQuit()
    }

    /// Over WhatsApp without activating Screen Journal, with the chat open there already picked.
    func showWhatsAppExport() {
        if let existing = windows["whatsapp"] {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let chats = WhatsAppStore.chats()
        let open = WhatsApp.chat(named: WhatsAppWindow.openChatName(), among: (try? chats.get()) ?? [])
        let panel = TypingPanel(
            contentRect: CGRect(origin: .zero, size: CGSize(width: 780, height: 550)),
            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = language("Export WhatsApp chat")
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: Localized {
            WhatsAppExportView(chats: chats, open: open) { [weak self] in self?.close("whatsapp") }
        })
        panel.center()
        track(panel, as: "whatsapp")
        panel.makeKeyAndOrderFront(nil)
    }

    /// Window titles are AppKit's, read once when a window opens.
    private var language: Language { Preferences.currentLanguage }

    private func show<Content: View>(_ id: String, title: String, size: CGSize, chromeless: Bool = false, content: () -> Content) {
        if let existing = windows[id] {
            bringForward(existing)
            return
        }
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: chromeless ? [.titled, .closable, .fullSizeContentView] : [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        if !chromeless { window.minSize = CGSize(width: 780, height: 520) }
        window.title = title
        window.titlebarAppearsTransparent = chromeless
        window.titleVisibility = chromeless ? .hidden : .visible
        let root = content()
        window.contentView = NSHostingView(rootView: Localized { root })
        window.center()
        track(window, as: id)
        bringForward(window)
    }

    /// In front even when macOS declines to activate the app, as it may while another app is in use.
    private func bringForward(_ window: NSWindow) {
        window.orderFrontRegardless()
        window.makeKey()
        NSApp.activate()
    }

    private func track(_ window: NSWindow, as id: String) {
        window.isReleasedWhenClosed = false
        windows[id] = window
        if let old = closeTokens.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(old)
        }
        closeTokens[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                _ = self.windows.removeValue(forKey: id)
                if let token = self.closeTokens.removeValue(forKey: id) {
                    NotificationCenter.default.removeObserver(token)
                }
            }
        }
    }

    private func close(_ id: String) {
        windows[id]?.close()
    }
}

/// Panels only become key for text fields when asked to; this one always may.
private final class TypingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
