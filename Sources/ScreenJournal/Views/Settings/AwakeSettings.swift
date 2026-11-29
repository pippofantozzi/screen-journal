import JournalCore
import SwiftUI

/// Controls closed-lid sleep prevention, optional display-awake hold, battery/thermal floors, and sudoers setup.
struct AwakeSettings: View {
    let awake: AwakeController
    @AppStorage(Preferences.awakeKeepDisplay) private var keepDisplay = false
    @AppStorage(Preferences.awakeLowPowerOnLidClose) private var lowPowerOnLidClose = true
    @AppStorage(Preferences.awakeLowPowerFloor) private var lowPowerFloor = 40
    @AppStorage(Preferences.awakeEndFloor) private var endFloor = 10
    @AppStorage(Preferences.awakeThermalRules) private var thermalRules = true
    @AppStorage(Preferences.awakeMuteOnLidClose) private var muteOnLidClose = true
    @AppStorage(Preferences.awakeLockOnLidClose) private var lockOnLidClose = false
    @AppStorage(Preferences.awakeFreezeMode) private var freezeMode = AwakeFreezeMode.listed
    @AppStorage(Preferences.awakeStartWithAgents) private var startsWithAgents = false
    @AppStorage(Preferences.awakeHotspotName) private var hotspotName = ""
    @AppStorage(Preferences.awakeNudgeTmux) private var nudgesTmux = false
    @Environment(\.language) private var language
    @State private var copiedCommand = false
    @State private var frozenApps = Preferences.currentAwakeConfig.freeze.frozenApps
    @State private var keptApps = Preferences.currentAwakeConfig.freeze.keptApps
    @State private var agentNames = Preferences.currentAwakeConfig.agentNames.joined(separator: ", ")
    @State private var terminalNames = Preferences.currentAwakeConfig.terminalNames.joined(separator: ", ")
    @State private var hotspotPassword = ""
    @State private var hotspotPasswordSaved = HotspotPassword.secret.isSaved
    @State private var location = LocationAccess()

    var body: some View {
        Form {
            Section {
                LabeledContent(language("Status")) {
                    if let session = awake.session {
                        let until = session.endsAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(language.locale))
                        HStack(spacing: 8) {
                            Text(language("%@ left (until %@)", awake.countdownText, until))
                                .foregroundStyle(.secondary)
                            Button(language("Stop")) {
                                Task { _ = await awake.endSession(reason: .user) }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Text(language("Idle"))
                                .foregroundStyle(.secondary)
                            Button(language("Start 4 Hours")) {
                                Task { _ = await awake.startSession(duration: AwakeSession.defaultDuration) }
                            }
                        }
                    }
                }

                if awake.isActive {
                    LabeledContent(language("Closed-lid access")) {
                        Text(awake.closedLidProtected ? language("Closed-lid protected") : language("Lid-open only"))
                            .foregroundStyle(awake.closedLidProtected ? .green : .orange)
                    }
                }
            }

            Section {
                Toggle(language("Keep screen on and unlocked"), isOn: $keepDisplay)
            } header: {
                Text(language("Display"))
            } footer: {
                Text(language("Holds the display awake so screen-driving agents don't hit the lock screen. macOS restores normal idle sleep when the session ends."))
            }

            Section(language("When the lid closes")) {
                Toggle(language("Low Power Mode"), isOn: $lowPowerOnLidClose)
                Toggle(language("Mute sound"), isOn: $muteOnLidClose)
                Toggle(language("Lock screen"), isOn: $lockOnLidClose)
                Picker(language("Pause apps"), selection: $freezeMode) {
                    Text(language("None")).tag(AwakeFreezeMode.off)
                    Text(language("Chosen apps")).tag(AwakeFreezeMode.listed)
                    Text(language("All but chosen apps")).tag(AwakeFreezeMode.allExcept)
                }
                switch freezeMode {
                case .off: EmptyView()
                case .listed: AppChips(title: language("Paused until the lid opens"), apps: $frozenApps)
                case .allExcept: AppChips(title: language("Keep running"), apps: $keptApps)
                }
            }

            Section(language("Agents")) {
                Toggle(language("Stay awake while agents work"), isOn: $startsWithAgents)
                TextField(language("Agent commands"), text: $agentNames, prompt: Text(verbatim: "claude, codex"))
                TextField(language("Terminals"), text: $terminalNames, prompt: Text(verbatim: "ghostty, tmux"))
            }

            Section(language("If Wi-Fi drops")) {
                TextField(language("Phone hotspot"), text: $hotspotName, prompt: Text(verbatim: "iPhone"))
                if !hotspotName.isEmpty {
                    LabeledContent(language("Password")) {
                        HStack(spacing: 8) {
                            if hotspotPasswordSaved {
                                Text(language("Saved")).foregroundStyle(.green)
                                Button(language("Remove"), action: removeHotspotPassword)
                            } else {
                                SecureField("", text: $hotspotPassword)
                                    .labelsHidden()
                                    .onSubmit(saveHotspotPassword)
                                Button(language("Save"), action: saveHotspotPassword)
                                    .disabled(hotspotPassword.isEmpty)
                            }
                        }
                    }
                    if !location.isGranted {
                        LabeledContent(language("Return to Wi-Fi when back in range")) {
                            Button(language("Allow Location…"), action: location.request)
                        }
                    }
                }
                Toggle(language("Tell marked tmux panes to continue"), isOn: $nudgesTmux)
            }

            Section {
                Stepper(
                    lowPowerFloor > 0
                        ? language("Low Power Mode below %@%%", "\(lowPowerFloor)")
                        : language("Low Power Mode on battery: Off"),
                    value: $lowPowerFloor,
                    in: 0...80,
                    step: 5
                )
                Stepper(
                    endFloor > 0
                        ? language("End session below %@%%", "\(endFloor)")
                        : language("Battery end floor: Off"),
                    value: $endFloor,
                    in: 0...50,
                    step: 5
                )
                Toggle(language("Thermal protection"), isOn: $thermalRules)
            } header: {
                Text(language("Battery & Heat"))
            } footer: {
                Text(language("Turns on Low Power Mode when hot or on low battery, and ends the session before the battery runs dry or the Mac overheats."))
            }

            Section {
                LabeledContent(language("Passwordless pmset")) {
                    HStack(spacing: 8) {
                        Text(awake.sudoersReady ? language("Ready") : language("Not configured"))
                            .foregroundStyle(awake.sudoersReady ? .green : .orange)
                        if !awake.sudoersReady {
                            Button(action: copySetupCommand) {
                                Label(
                                    copiedCommand ? language("Copied") : language("Copy Setup Command"),
                                    systemImage: copiedCommand ? "checkmark" : "doc.on.doc"
                                )
                                .contentTransition(.symbolEffect(.replace))
                            }
                            Button(language("Recheck"), action: awake.recheckSudoers)
                        }
                    }
                }
            } header: {
                Text(language("Closed-lid access"))
            } footer: {
                Text(language("Lets Screen Journal disable lid-close sleep safely via pmset and restore it automatically when the timer ends or the app quits."))
            }
        }
        .formStyle(.grouped)
        .onChange(of: keepDisplay) { awake.applySettingsChange() }
        .onChange(of: lowPowerOnLidClose) { awake.applySettingsChange() }
        .onChange(of: lowPowerFloor) { awake.applySettingsChange() }
        .onChange(of: endFloor) { awake.applySettingsChange() }
        .onChange(of: thermalRules) { awake.applySettingsChange() }
        .onChange(of: frozenApps) { UserDefaults.standard.set(frozenApps, forKey: Preferences.awakeFrozenApps) }
        .onChange(of: keptApps) { UserDefaults.standard.set(keptApps, forKey: Preferences.awakeKeptApps) }
        .onChange(of: agentNames) { UserDefaults.standard.set(Self.names(in: agentNames), forKey: Preferences.awakeAgentNames) }
        .onChange(of: terminalNames) { UserDefaults.standard.set(Self.names(in: terminalNames), forKey: Preferences.awakeTerminalNames) }
        .onAppear { awake.recheckSudoers() }
    }

    private static func names(in list: String) -> [String] {
        list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func saveHotspotPassword() {
        guard !hotspotPassword.isEmpty, case .success = HotspotPassword.secret.save(hotspotPassword) else { return }
        hotspotPassword = ""
        hotspotPasswordSaved = true
    }

    private func removeHotspotPassword() {
        HotspotPassword.secret.remove()
        hotspotPasswordSaved = false
    }

    private func copySetupCommand() {
        Clipboard.write(PmsetBridge.sudoersSetupCommand())
        withAnimation(.spring(duration: 0.3)) { copiedCommand = true }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            withAnimation(.spring(duration: 0.3)) { copiedCommand = false }
        }
    }
}
