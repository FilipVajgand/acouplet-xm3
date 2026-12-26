import AppKit
import Combine
import SwiftUI

struct EqualizerEditorView: View {
    @EnvironmentObject private var headphones: SonyHeadphonesController
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Set when the window can switch between these bands and the graphic equalizer.
    var showsHeadphoneBands: Binding<Bool>?
    @State private var profileName = ""
    @State private var presetChange: PresetChange?
    @State private var confirmationWidth: CGFloat?
    @State private var syncDraft: EqualizerSettings?
    @State private var ultDraft: EqualizerSettings?
    @State private var availableSize = NSScreen.main?.visibleFrame.size ?? CGSize(width: 720, height: 720)

    struct PresetChange: Identifiable {
        let id = UUID()
        let profile: SavedEqualizerProfile
        let replacement: EqualizerSettings?

        @MainActor
        func makeAlert() -> NSAlert {
            let alert = NSAlert()
            alert.messageText = replacement == nil ? String(localized: "Delete Preset?") : String(localized: "Replace Preset?")
            alert.informativeText = replacement == nil
                ? String(localized: "The saved preset “\(profile.name)” will be deleted from this Mac. This cannot be undone.")
                : String(localized: "The saved settings for “\(profile.name)” will be replaced. This cannot be undone.")
            let confirm = alert.addButton(withTitle: replacement == nil ? String(localized: "Delete") : String(localized: "Replace"))
            confirm.hasDestructiveAction = true
            confirm.keyEquivalent = ""
            let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
            cancel.keyEquivalent = "\u{1B}"
            alert.window.defaultButtonCell = nil
            return alert
        }
    }

    var body: some View {
        Form {
            Section {
                #if !ACOUPLET_PUBLIC_APIS_ONLY
                if let showsHeadphoneBands { EqualizerKindPicker(showsHeadphoneBands: showsHeadphoneBands) }
                #endif
                LabeledContent("Device") {
                    Text(headphones.deviceName).foregroundStyle(.primary)
                }
                if headphones.equalizer.supportsULT {
                    if let preset = headphones.equalizer.presetTitle {
                        LabeledContent("Equalizer", value: preset)
                    }
                    Picker("ULT Mode", selection: Binding(
                        get: { headphones.equalizer.ultMode },
                        set: { if let mode = $0 { headphones.setEqualizerULTMode(mode) } }
                    )) {
                        if headphones.equalizer.ultMode == nil {
                            Text("Loading…").tag(nil as SonyEqualizerULTMode?).disabled(true)
                        }
                        ForEach(SonyEqualizerULTMode.allCases) { mode in
                            Text(mode.title).tag(Optional(mode))
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(!canRead || !headphones.equalizer.canEdit || headphones.listeningModeExcludesEqualizer
                              || headphones.isEqualizerUpdatePending
                              || headphones.pendingChanges[.equalizerReadback] != nil)
                    .accessibilityIdentifier("equalizer.ultMode")
                }
                equalizerStatus
            }
            Section("Custom Equalizer") {
                let displayedDraft = editorDraft
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 56), spacing: 8, alignment: .top),
                                         count: bandColumns), alignment: .leading, spacing: 16) {
                    ForEach(displayedDraft.layout.indices, id: \.self) { index in
                        equalizerColumn(displayedDraft.layout[index].title, range: displayedDraft.levelRange, value: Binding(
                            get: { Double(headphones.equalizer.displayedLevel(displayedDraft[index], at: index)) },
                            set: { value in
                                var draft = editorDraft
                                guard draft.layout == displayedDraft.layout,
                                      draft.levelSteps == displayedDraft.levelSteps else { return }
                                let level = Int(value)
                                guard level != headphones.equalizer.displayedLevel(draft[index], at: index) else { return }
                                draft[index] = headphones.equalizer.settingLevel(level, at: index)
                                apply(draft)
                            }
                        ))
                    }
                }
                .padding(.vertical, 8)
                .accessibilityIdentifier("equalizer.bands")
                Button("Reset Flat") {
                    var draft = editorDraft
                    draft.values = Array(repeating: 0, count: draft.layout.count)
                    apply(draft)
                }
                    .tint(.primary)
            }
            .disabled(ultEditingUnavailable)
            Section {
                HStack {
                    TextField("Preset name", text: $profileName)
                        .accessibilityLabel("Preset name")
                        .onSubmit(saveProfile)
                    Button("Save", action: saveProfile)
                        .tint(.primary)
                }
                ForEach(settings.equalizerProfiles) { profile in
                    HStack {
                        Button(profile.name) { apply(profile.settings) }
                            .tint(.primary)
                            .disabled(ultEditingUnavailable
                                      || (headphones.isReady && headphones.equalizer.settingsPayload(profile.settings) == nil))
                        Spacer()
                        Button(role: .destructive) {
                            confirmationWidth = editorWidth
                            presetChange = PresetChange(profile: profile, replacement: nil)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete \(profile.name)")
                    }
                }
            } header: {
                Text("Saved Presets")
            } footer: {
                Text("Saved on this Mac.")
            }
        }
        .formStyle(.grouped)
        .disabled(headphones.multipointTransition?.isFinished == false || headphones.deviceActionTransition?.isFinished == false)
        .accentColor(settings.tintColor)
        .tint(settings.tintColor)
        .transaction { $0.animation = nil }
        .frame(width: editorWidth, height: editorHeight)
        .windowResizeAnchorIfAvailable(.topLeading)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: editorWidth)
        .toolbar {
            Button(action: syncEqualizer) { Label("Sync Equalizer", systemImage: "arrow.clockwise") }
                .tint(.primary)
                .help("Read the headphone equalizer into this draft.")
                .disabled(!canRead || headphones.isEqualizerUpdatePending || headphones.pendingChanges[.equalizerReadback] != nil)
        }
        .onChange(of: headphones.equalizerReadbackID) { _, _ in finishSync() }
        .onChange(of: settings.customEqualizerDraft) { _, _ in syncDraft = nil }
        .onChange(of: headphones.isEqualizerUpdatePending) { _, pending in
            if !pending { ultDraft = nil }
        }
        .onChange(of: headphones.equalizer.presetID) { _, _ in ultDraft = nil }
        .onChange(of: headphones.equalizer.ultMode) { _, _ in ultDraft = nil }
        .onChange(of: presetChange?.id) { _, id in
            if id == nil { confirmationWidth = nil }
        }
        .onChange(of: headphones.isReady) { _, ready in
            if !ready {
                syncDraft = nil
                ultDraft = nil
            }
        }
        .onChange(of: headphones.settingErrors[.equalizerReadback]) { _, error in
            if error != nil { syncDraft = nil }
        }
        .background(EqualizerPresetConfirmation(change: $presetChange) { change in
            if let replacement = change.replacement {
                settings.customEqualizerDraft = replacement
                saveProfile(named: change.profile.name)
            } else {
                settings.deleteEqualizerProfile(id: change.profile.id)
            }
        }.frame(width: 0, height: 0).accessibilityHidden(true))
        .background(EqualizerScreenSizeReader { availableSize = $0 }
            .frame(width: 0, height: 0).accessibilityHidden(true))
        .accessibilityIdentifier("equalizer.editor")
    }

    private var editorDraft: EqualizerSettings {
        if headphones.equalizer.supportsULT,
           let curve = ultDraft ?? headphones.equalizer.settings ?? headphones.equalizer.flatSettings { return curve }
        return settings.customEqualizerDraft
    }

    private var ultEditingUnavailable: Bool {
        headphones.equalizer.supportsULT && (!canRead || !headphones.equalizer.canEdit
            || headphones.isULTEqualizerSelectionPending || headphones.pendingChanges[.equalizerReadback] != nil)
    }

    private var editorWidth: CGFloat {
        let bandCount = editorDraft.layout.count
        let preferred = max(bandCount > 6 ? 720 : 520, CGFloat(bandCount) * 64 + 64)
        return min(confirmationWidth ?? preferred, availableSize.width)
    }

    private var bandColumns: Int {
        max(1, min(editorDraft.layout.count, Int((editorWidth - 64) / 64)))
    }

    private var editorHeight: CGFloat {
        let rows = (editorDraft.layout.count + bandColumns - 1) / bandColumns
        return min(620 + CGFloat(rows - 1) * 240, availableSize.height)
    }

    private var canRead: Bool {
        headphones.isReady && headphones.powerOffState == nil && !headphones.isRunningHeadphoneTest && headphones.connectionTransition?.isFinished != false && headphones.multipointTransition?.isFinished != false
            && headphones.deviceActionTransition?.isFinished != false && headphones.equalizer.parameterQueryPayload != nil
    }

    private var canApply: Bool {
        canRead && !ultEditingUnavailable && headphones.equalizer.settingsPayload(editorDraft) != nil
    }

    /// The graphic equalizer replaces these bands until one of them is applied.
    private var isReplacedByGraphicEqualizer: Bool {
        #if ACOUPLET_PUBLIC_APIS_ONLY
        false
        #else
        headphones.isPlayingGraphicEqualizer
        #endif
    }

    private var isApplied: Bool {
        !isReplacedByGraphicEqualizer && (headphones.equalizer.supportsULT || headphones.equalizerPreset == .manual)
            && headphones.equalizer.settings == editorDraft
    }

    private var equalizerStatus: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                if headphones.isRunningHeadphoneTest {
                    Text("Finish the current headphone test before applying changes.")
                } else if headphones.powerOffState != nil {
                    Text("Draft saved on this Mac. Reconnect the headphones before applying changes.")
                } else if !headphones.isReady {
                    Text("Draft saved on this Mac. Headphones unavailable.")
                } else if headphones.isEqualizerUpdatePending {
                    Text("Applying equalizer…")
                } else if headphones.pendingChanges[.equalizerReadback] != nil {
                    Text("Reading equalizer…")
                } else if let error = headphones.settingErrors[.equalizer] ?? headphones.settingErrors[.equalizerReadback] {
                    Text(error)
                } else if headphones.equalizer.available == false || headphones.listeningModeExcludesEqualizer {
                    Text("Equalizer is unavailable in the current headphone mode.")
                } else if headphones.equalizer.requiresManualSelection {
                    Text("Choose Manual to apply this draft.")
                } else if !headphones.equalizer.canEdit {
                    Text("Custom equalizer controls are not available for this device.")
                } else if !canApply {
                    Text("This draft uses a different equalizer layout. Sync to use this device’s settings.")
                } else if isReplacedByGraphicEqualizer {
                    Text("The graphic EQ is playing instead. Choose Apply to use these bands.")
                } else if isApplied {
                    Text("Applied to headphones.")
                } else {
                    Text("Draft saved on this Mac.")
                    if let title = headphones.equalizer.presetTitle { Text("Headphones: \(title)") }
                }
            }
            .padding(.trailing, 20)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .overlay(alignment: .trailing) {
                if headphones.isEqualizerUpdatePending || headphones.pendingChanges[.equalizerReadback] != nil {
                    ProgressView().controlSize(.mini)
                        .accessibilityLabel(headphones.isEqualizerUpdatePending ? String(localized: "Applying equalizer") : String(localized: "Reading equalizer"))
                }
            }
            if headphones.isReady, !headphones.equalizer.supportsULT {
                if headphones.equalizer.requiresManualSelection {
                    Button("Use Manual") { headphones.setEqualizerPreset(.manual) }
                        .disabled(!canRead || headphones.isEqualizerUpdatePending
                                  || headphones.pendingChanges[.equalizerReadback] != nil)
                        .tint(.primary)
                } else {
                    Button(headphones.settingErrors[.equalizer] == nil ? String(localized: "Apply") : String(localized: "Retry")) {
                        apply(editorDraft)
                    }
                    .accessibilityLabel("Apply equalizer to headphones")
                    .disabled(!canApply || headphones.isEqualizerUpdatePending
                              || headphones.pendingChanges[.equalizerReadback] != nil
                              || (isApplied && headphones.settingErrors[.equalizer] == nil))
                    .tint(.primary)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.primary)
        .accessibilityIdentifier("equalizer.status")
    }

    private func syncEqualizer() {
        syncDraft = settings.customEqualizerDraft
        headphones.refreshEqualizer(trackConfirmation: true)
    }

    private func finishSync() {
        guard let syncDraft, settings.customEqualizerDraft == syncDraft,
              !headphones.isEqualizerUpdatePending, headphones.pendingChanges[.equalizerReadback] == nil,
              headphones.settingErrors[.equalizerReadback] == nil else { return }
        self.syncDraft = nil
        if headphones.equalizer.supportsULT || headphones.equalizerPreset == .manual, let curve = headphones.equalizer.settings {
            settings.customEqualizerDraft = curve
        }
    }

    private func equalizerColumn(_ title: String, range: ClosedRange<Int>?, value: Binding<Double>) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.primary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            EqualizerFader(value: value, title: title, range: range,
                           color: settings.controlAccentColor)
                .frame(width: 28, height: 180)
            Text(Int(value.wrappedValue).formatted(.number.sign(strategy: .always())))
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
        .frame(minWidth: 56, maxWidth: .infinity)
    }

    private func apply(_ equalizer: EqualizerSettings) {
        guard !ultEditingUnavailable else { return }
        syncDraft = nil
        settings.customEqualizerDraft = equalizer
        if headphones.equalizer.canEdit, !headphones.listeningModeExcludesEqualizer {
            headphones.setCustomEqualizer(equalizer)
            if headphones.equalizer.supportsULT, headphones.isEqualizerUpdatePending { ultDraft = equalizer }
        }
    }

    private func saveProfile() {
        let name = settings.equalizerProfileName(for: profileName)
        if let profile = settings.equalizerProfiles.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            confirmationWidth = editorWidth
            presetChange = PresetChange(profile: profile, replacement: editorDraft)
        } else {
            settings.customEqualizerDraft = editorDraft
            saveProfile(named: name)
        }
    }

    private func saveProfile(named name: String) {
        let profile = settings.saveEqualizerProfile(named: name)
        profileName = ""
        apply(profile.settings)
    }
}

struct EqualizerScreenSizeReader: NSViewRepresentable {
    let onChange: (CGSize) -> Void

    func makeNSView(context: Context) -> ScreenSizeView {
        let view = ScreenSizeView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ScreenSizeView, context: Context) {
        nsView.onChange = onChange
    }

    final class ScreenSizeView: NSView {
        var onChange: ((CGSize) -> Void)?
        private var observation: AnyCancellable?
        private var lastSize: CGSize?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = nil
            lastSize = nil
            guard let window else { return }
            let names = [NSWindow.didChangeScreenNotification, NSWindow.didResizeNotification,
                         NSApplication.didChangeScreenParametersNotification]
            observation = Publishers.MergeMany(names.map { NotificationCenter.default.publisher(for: $0) })
                .filter { [weak window] notification in
                    notification.name == NSApplication.didChangeScreenParametersNotification
                        || notification.object as? NSWindow === window
                }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.reportSize() }
            DispatchQueue.main.async { [weak self] in self?.reportSize() }
        }

        private func reportSize() {
            guard let window, let screen = window.screen else { return }
            let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
            onChange?(window.contentRect(forFrameRect: bounds).size)
            let shouldCenter = lastSize.map { window.frame.width > $0.width || window.frame.height > $0.height } ?? true
            lastSize = window.frame.size
            let origin = shouldCenter
                ? CGPoint(x: bounds.midX - window.frame.width / 2, y: bounds.midY - window.frame.height / 2)
                : CGPoint(x: min(max(window.frame.minX, bounds.minX), max(bounds.minX, bounds.maxX - window.frame.width)),
                          y: min(max(window.frame.minY, bounds.minY), max(bounds.minY, bounds.maxY - window.frame.height)))
            if window.frame.origin != origin { window.setFrameOrigin(origin) }
        }
    }
}

struct EqualizerPresetConfirmation: NSViewRepresentable {
    @Binding var change: EqualizerEditorView.PresetChange?
    let onConfirm: (EqualizerEditorView.PresetChange) -> Void

    func makeNSView(context: Context) -> ConfirmationView {
        ConfirmationView()
    }

    func updateNSView(_ nsView: ConfirmationView, context: Context) {
        nsView.change = $change
        nsView.onConfirm = onConfirm
        if change == nil {
            nsView.cancel()
        } else {
            nsView.schedulePresentation()
        }
    }

    static func dismantleNSView(_ nsView: ConfirmationView, coordinator: ()) {
        nsView.cancel()
        nsView.change = nil
        nsView.onConfirm = nil
    }

    final class ConfirmationView: NSView {
        var change: Binding<EqualizerEditorView.PresetChange?>?
        var onConfirm: ((EqualizerEditorView.PresetChange) -> Void)?
        private var alert: NSAlert?
        private var closeObservation: AnyCancellable?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            closeObservation = nil
            guard let window else {
                cancel()
                return
            }
            closeObservation = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
                .filter { [weak window] notification in notification.object as? NSWindow === window }
                .sink { [weak self] _ in self?.cancel() }
            schedulePresentation()
        }

        func schedulePresentation() {
            DispatchQueue.main.async { [weak self] in self?.present() }
        }

        private func present() {
            guard let request = change?.wrappedValue else {
                cancel()
                return
            }
            guard alert == nil, let window, window.isVisible else { return }
            let alert = request.makeAlert()
            self.alert = alert
            alert.beginSheetModal(for: window) { [weak self, weak alert] response in
                guard let self, let alert, self.alert === alert else { return }
                self.alert = nil
                self.finish(response, for: request)
                self.schedulePresentation()
            }
        }

        func finish(_ response: NSApplication.ModalResponse, for request: EqualizerEditorView.PresetChange) {
            guard change?.wrappedValue?.id == request.id else { return }
            change?.wrappedValue = nil
            if response == .alertFirstButtonReturn { onConfirm?(request) }
        }

        func cancel() {
            let presented = alert
            alert = nil
            if let presented, let parent = presented.window.sheetParent {
                parent.endSheet(presented.window, returnCode: .cancel)
            }
            let binding = change
            guard let requestID = binding?.wrappedValue?.id else { return }
            DispatchQueue.main.async {
                if binding?.wrappedValue?.id == requestID { binding?.wrappedValue = nil }
            }
        }
    }
}

private struct EqualizerFader: NSViewRepresentable {
    @Binding var value: Double
    let title: String
    let range: ClosedRange<Int>?
    let color: NSColor
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(value: value, minValue: Double(range?.lowerBound ?? 0), maxValue: Double(range?.upperBound ?? 0),
                              target: context.coordinator, action: #selector(Coordinator.changeValue(_:)))
        slider.isVertical = true
        if #available(macOS 26.0, *) {
            slider.neutralValue = 0
            slider.tintProminence = .primary
        }
        slider.numberOfTickMarks = range?.count ?? 0
        slider.allowsTickMarkValuesOnly = true
        slider.setAccessibilityLabel(title)
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.value = $value
        slider.setAccessibilityLabel(title)
        slider.minValue = Double(range?.lowerBound ?? 0)
        slider.maxValue = Double(range?.upperBound ?? 0)
        slider.numberOfTickMarks = range?.count ?? 0
        slider.doubleValue = value
        slider.trackFillColor = color
        slider.isEnabled = isEnabled && range != nil
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(value: $value)
    }

    @MainActor
    final class Coordinator: NSObject {
        var value: Binding<Double>

        init(value: Binding<Double>) {
            self.value = value
        }

        @objc func changeValue(_ slider: NSSlider) {
            value.wrappedValue = slider.doubleValue
        }
    }
}
