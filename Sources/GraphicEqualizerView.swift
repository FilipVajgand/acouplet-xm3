import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Equalizer window: the graphic equalizer for LDAC, or the headphones' own bands.
struct EqualizerWindowView: View {
    @EnvironmentObject private var headphones: SonyHeadphonesController
    @EnvironmentObject private var settings: SettingsStore
    @State private var showsHeadphoneBands: Bool?

    var body: some View {
        // Opens on the equalizer that is in use, and then only changes when asked to.
        let startsWithHeadphoneBands = !(headphones.isStreamingLDAC || settings.graphicEqualizer.isEnabled)
        let binding = Binding(get: { showsHeadphoneBands ?? startsWithHeadphoneBands }, set: { showsHeadphoneBands = $0 })
        Group {
            if !headphones.supportsGraphicEqualizer {
                EqualizerEditorView()
            } else if binding.wrappedValue {
                EqualizerEditorView(showsHeadphoneBands: binding)
            } else {
                GraphicEqualizerView(showsHeadphoneBands: binding)
            }
        }
        .onAppear { showsHeadphoneBands = startsWithHeadphoneBands }
        .onDisappear { showsHeadphoneBands = nil }
    }
}

struct EqualizerKindPicker: View {
    @Binding var showsHeadphoneBands: Bool

    var body: some View {
        Picker("Equalizer", selection: $showsHeadphoneBands) {
            Text("Graphic EQ").tag(false)
            Text("Headphone EQ").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("equalizer.kind")
    }
}

struct GraphicEqualizerView: View {
    @EnvironmentObject private var headphones: SonyHeadphonesController
    @EnvironmentObject private var settings: SettingsStore
    @Binding var showsHeadphoneBands: Bool
    @State private var presetName = ""
    @State private var presetToReplace: SavedGraphicEqualizer?
    @State private var presetToDelete: SavedGraphicEqualizer?
    @State private var choosesFile = false
    @State private var importMessage: String?
    @State private var beforeImport: GraphicEqualizerSettings?
    @State private var bandChanges = EqualizerBandChanges()
    @State private var bandsAreRefused = false
    @State private var availableSize = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1_080, height: 720)

    private static let preampWidth: CGFloat = 72

    private var bandFont: Font {
        // The widest labels, such as "+12.0" and "12.5k", just fit a thirty-first of the window at the small size.
        .system(size: settings.graphicEqualizer.levels.count > 20 ? 9.5 : 11)
    }

    var body: some View {
        let equalizer = settings.graphicEqualizer
        let response = equalizer.response(at: EqualizerResponsePlot.frequencies)
        ScrollView {
            VStack(spacing: 16) {
                EqualizerKindPicker(showsHeadphoneBands: $showsHeadphoneBands)
                card {
                    Toggle(isOn: $settings.graphicEqualizer.isEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Graphic EQ").font(.headline)
                            Text(status).font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("graphicEqualizer.status")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("graphicEqualizer.enabled")
                    EqualizerResponsePlot(levels: response.levels, bands: equalizer.frequencies, color: Color(nsColor: settings.controlAccentColor))
                        .frame(height: 170)
                        .padding(.leading, Self.preampWidth)
                        .padding(.top, 8)
                        .opacity(equalizer.isEnabled ? 1 : 0.45)
                    HStack(alignment: .top, spacing: 0) {
                        preampColumn(response.preamp)
                            .frame(width: Self.preampWidth)
                        ForEach(equalizer.levels.indices, id: \.self) { band in
                            bandColumn(band, level: equalizer[band])
                                .frame(maxWidth: .infinity)
                        }
                    }
                    if equalizer.manualPreamp != nil, response.peak > 0.05 {
                        Label("Boosts can reach \(Self.decibels(response.peak)) over full volume, so loud passages will be held back. Lower the preamp to avoid that.",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .accessibilityIdentifier("graphicEqualizer.preampWarning")
                    }
                    Divider()
                    bandControls
                }
                card {
                    HStack {
                        Text(importMessage ?? String(localized: "Paste or open a headphone measurement (frequency,raw) or an AutoEq GraphicEQ, ParametricEQ or FixedBandEQ file. A measurement is corrected towards a neutral sound. Importing uses 31 bands."))
                            .font(.caption)
                            .foregroundStyle(importMessage == nil ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("graphicEqualizer.importMessage")
                        if let beforeImport {
                            Button("Undo") {
                                settings.graphicEqualizer = beforeImport
                                clearImport()
                            }
                        }
                        Button("Paste", action: paste)
                            .help("Paste a headphone measurement or an AutoEq equalizer.")
                            .accessibilityIdentifier("graphicEqualizer.paste")
                        Button("Open File…") { choosesFile = true }
                            .help("Open a headphone measurement or an AutoEq equalizer.")
                            .accessibilityIdentifier("graphicEqualizer.open")
                        Button("Reset Flat") { edit { $0.reset() } }
                            .disabled(equalizer.levels.allSatisfy { $0 == 0 })
                    }
                    .tint(.primary)
                }
                presets
            }
            .padding(20)
        }
        .accentColor(settings.tintColor)
        .tint(settings.tintColor)
        .frame(width: min(1_080, availableSize.width), height: min(830, availableSize.height))
        .windowResizeAnchorIfAvailable(.topLeading)
        .background(EqualizerScreenSizeReader { availableSize = $0 }.frame(width: 0, height: 0).accessibilityHidden(true))
        .fileImporter(isPresented: $choosesFile, allowedContentTypes: [.text]) { result in
            read { try EqualizerImport(contentsOf: result.get()) }
        }
        .alert("Replace Preset?", isPresented: isPresented($presetToReplace), presenting: presetToReplace) { preset in
            Button("Replace", role: .destructive) { save(named: preset.name) }
            Button("Cancel", role: .cancel) {}
        } message: { preset in
            Text("The saved settings for “\(preset.name)” will be replaced. This cannot be undone.")
        }
        .alert("Delete Preset?", isPresented: isPresented($presetToDelete), presenting: presetToDelete) { preset in
            Button("Delete", role: .destructive) { settings.deleteGraphicEqualizerPreset(id: preset.id) }
            Button("Cancel", role: .cancel) {}
        } message: { preset in
            Text("The saved preset “\(preset.name)” will be deleted from this Mac. This cannot be undone.")
        }
        .accessibilityIdentifier("graphicEqualizer.editor")
    }

    private var status: String {
        if headphones.isPlayingGraphicEqualizer { return String(localized: "Applied to LDAC audio.") }
        if !headphones.isStreamingLDAC {
            return String(localized: "Works while LDAC plays. Over AAC and SBC, the headphones use their own equalizer.")
        }
        guard let preset = headphones.equalizer.presetTitle else {
            return String(localized: "Off. The headphones’ own equalizer is used instead.")
        }
        return String(localized: "Off. The headphones’ preset “\(preset)” is used instead.")
    }

    // MARK: Sliders

    private func preampColumn(_ preamp: Double) -> some View {
        let isManual = settings.graphicEqualizer.manualPreamp != nil
        return VStack(spacing: 6) {
            Text(Self.level(preamp)).font(bandFont).monospacedDigit()
            LevelFader(value: Binding(get: { preamp }, set: { value in edit { $0.manualPreamp = value } }),
                       range: GraphicEqualizerSettings.preampRange, title: String(localized: "Preamp"),
                       color: settings.controlAccentColor)
                .frame(width: 22, height: 200)
                .disabled(!isManual)
            Text("Preamp").font(bandFont)
            Toggle("Auto", isOn: Binding(
                get: { !isManual },
                set: { automatic in edit { $0.manualPreamp = automatic ? nil : preamp } }
            ))
            .toggleStyle(.checkbox)
            .controlSize(.mini)
            .font(.caption2)
            .help("Lowers the sound only by what the boosts add to typical music. A limiter catches the peaks.")
            .accessibilityLabel("Automatic preamp")
            .accessibilityIdentifier("graphicEqualizer.automaticPreamp")
        }
    }

    private func bandColumn(_ band: Int, level: Double) -> some View {
        let hz = settings.graphicEqualizer.frequencies[band]
        return VStack(spacing: 6) {
            Text(Self.level(level)).font(bandFont).monospacedDigit()
                .foregroundStyle(level == 0 ? .secondary : .primary)
            LevelFader(value: Binding(get: { level }, set: { value in edit { $0[band] = value } }),
                       range: GraphicEqualizerSettings.levelRange, title: Self.frequency(hz), color: settings.controlAccentColor)
                .frame(width: 22, height: 200)
            BandFrequencyButton(hz: hz) { newHz in
                var moved = settings.graphicEqualizer
                guard moved.move(band: band, to: newHz) else { return false }
                edit { $0 = moved }
                return true
            }
            .font(bandFont)
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: Bands

    private var bandControls: some View {
        let frequencies = settings.graphicEqualizer.frequencies
        return HStack(spacing: 12) {
            Menu("\(frequencies.count) Bands") {
                ForEach([5, 10, 15, 31], id: \.self) { count in
                    Button("\(count) Bands") { setBands(GraphicEqualizerSettings.standardFrequencies(count: count)) }
                }
                Divider()
                Menu("Other Number") {
                    ForEach(GraphicEqualizerSettings.bandCounts, id: \.self) { count in
                        let bands = GraphicEqualizerSettings.evenFrequencies(count: count, from: frequencies.first!, to: frequencies.last!)
                        Button("\(count) Bands") { setBands(bands) }.disabled(bands == nil)
                    }
                }
            }
            .menuStyle(.button)
            .tint(nil)
            .fixedSize()
            .accessibilityIdentifier("graphicEqualizer.bandCount")
            Text("Lowest")
            FrequencyField(title: "Lowest", hz: frequencies.first!) { hz in
                spreadBands { _, highest in (hz, highest) }
            }
            .accessibilityIdentifier("graphicEqualizer.lowestBand")
            Text("Highest")
            FrequencyField(title: "Highest", hz: frequencies.last!) { hz in
                spreadBands { lowest, _ in (lowest, hz) }
            }
            .accessibilityIdentifier("graphicEqualizer.highestBand")
            Group {
                if bandsAreRefused {
                    Text(FrequencyField.refusal)
                } else {
                    Text("Click a frequency under a slider to move that band.").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("graphicEqualizer.bandMessage")
        }
        .controlSize(.small)
        .tint(.primary)
    }

    /// Spreads the same number of bands evenly over another range. A text field can submit after the bands
    /// it was drawn for have changed, so the range starts from the current ones.
    private func spreadBands(over range: (Double, Double) -> (Double, Double)) -> Bool {
        let frequencies = settings.graphicEqualizer.frequencies
        let (lowest, highest) = range(frequencies.first!, frequencies.last!)
        return setBands(GraphicEqualizerSettings.evenFrequencies(count: frequencies.count, from: lowest, to: highest))
    }

    /// Moves to other bands and keeps the sound as close as they allow. Nil bands are refused.
    @discardableResult
    private func setBands(_ frequencies: [Double]?) -> Bool {
        bandsAreRefused = frequencies == nil
        guard let frequencies else { return false }
        edit { $0 = bandChanges.respace($0, to: frequencies) }
        return true
    }

    /// Changes the equalizer and turns it on, so that every change is heard.
    private func edit(_ change: (inout GraphicEqualizerSettings) -> Void) {
        var equalizer = settings.graphicEqualizer
        change(&equalizer)
        equalizer.isEnabled = true
        if equalizer != settings.graphicEqualizer { settings.graphicEqualizer = equalizer }
    }

    static func level(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false)))
    }

    static func decibels(_ value: Double) -> String {
        String(localized: "\(level(value)) dB")
    }

    static func frequency(_ hz: Double) -> String {
        hz < 1_000 ? "\(hz.formatted(.number.precision(.significantDigits(1...3)))) Hz"
            : "\((hz / 1_000).formatted(.number.precision(.significantDigits(1...3)))) kHz"
    }

    /// The frequency in full, for editing.
    static func exactFrequency(_ hz: Double) -> String {
        let short = frequency(hz)
        return GraphicEqualizerSettings.frequency(from: short) == hz ? short : "\(hz.formatted(.number.grouping(.never))) Hz"
    }

    // MARK: Import

    private func paste() {
        let pasteboard = NSPasteboard.general
        if let file = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first {
            read { try EqualizerImport(contentsOf: file) }
        } else if let text = pasteboard.string(forType: .string) {
            read { try EqualizerImport(text) }
        } else {
            clearImport()
            importMessage = String(localized: "Nothing to paste. Copy a measurement or an equalizer first.")
        }
    }

    private func read(_ load: () throws -> EqualizerImport) {
        clearImport()
        do {
            let imported = try load()
            beforeImport = settings.graphicEqualizer
            var equalizer = GraphicEqualizerSettings(levels: imported.levels)
            equalizer.isEnabled = true
            settings.graphicEqualizer = equalizer
            importMessage = imported.summary
        } catch {
            importMessage = error.localizedDescription
        }
    }

    private func clearImport() {
        importMessage = nil
        beforeImport = nil
    }

    // MARK: Presets

    private var presets: some View {
        card {
            Text("Saved Presets").font(.headline)
            HStack {
                TextField("Preset name", text: $presetName)
                    .accessibilityLabel("Preset name")
                    .onSubmit(savePreset)
                Button("Save", action: savePreset).tint(.primary)
            }
            ForEach(settings.builtInGraphicEqualizerPresets) { preset in
                HStack {
                    Button(preset.name) { settings.applyGraphicEqualizerPreset(preset) }.tint(.primary)
                    Spacer()
                    Text("Built-in").font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(settings.graphicEqualizerPresets) { preset in
                HStack {
                    Button(preset.name) { settings.applyGraphicEqualizerPreset(preset) }.tint(.primary)
                    Spacer()
                    Button(role: .destructive) { presetToDelete = preset } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete \(preset.name)")
                }
            }
            Text("Saved on this Mac.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func card(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.quinary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func savePreset() {
        if let existing = settings.graphicEqualizerPreset(named: presetName) {
            presetToReplace = existing
        } else {
            save(named: presetName)
        }
    }

    private func save(named name: String) {
        settings.saveGraphicEqualizerPreset(named: name)
        presetName = ""
    }

    private func isPresented(_ preset: Binding<SavedGraphicEqualizer?>) -> Binding<Bool> {
        Binding(get: { preset.wrappedValue != nil }, set: { if !$0 { preset.wrappedValue = nil } })
    }
}

/// A text field for a frequency, which takes effect when it is submitted or left.
private struct FrequencyField: View {
    let title: LocalizedStringKey
    let hz: Double
    /// Returns whether the frequency can be used.
    let commit: (Double) -> Bool
    @State private var text = ""
    @FocusState private var isFocused: Bool

    static let refusal: LocalizedStringKey = "Use 20 Hz to 20 kHz, with at least a semitone between bands."

    var body: some View {
        TextField(title, text: $text)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: 74)
            .focused($isFocused)
            .onAppear { text = GraphicEqualizerView.exactFrequency(hz) }
            .onChange(of: hz) { text = GraphicEqualizerView.exactFrequency(hz) }
            .onSubmit(submit)
            .onChange(of: isFocused) { if !isFocused { submit() } }
    }

    private func submit() {
        guard text != GraphicEqualizerView.exactFrequency(hz) else { return }
        // Zero is never a usable frequency, so text that isn't one is refused in the same way.
        if !commit(GraphicEqualizerSettings.frequency(from: text) ?? 0) { text = GraphicEqualizerView.exactFrequency(hz) }
    }
}

/// A band's frequency under its slider. Clicking it lets another one be typed.
private struct BandFrequencyButton: View {
    let hz: Double
    /// Returns whether the band can move there.
    let move: (Double) -> Bool
    @State private var isEditing = false
    @State private var isRefused = false
    @State private var text = ""

    var body: some View {
        Button {
            text = GraphicEqualizerView.exactFrequency(hz)
            isRefused = false
            isEditing = true
        } label: {
            Text(hz < 1_000 ? hz.formatted() : (hz / 1_000).formatted(.number.precision(.significantDigits(1...3))) + "k")
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Change this band’s frequency")
        .accessibilityLabel("Frequency: \(GraphicEqualizerView.frequency(hz))")
        .popover(isPresented: $isEditing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Band Frequency").font(.headline)
                HStack {
                    TextField("Band Frequency", text: $text)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                        .onSubmit(submit)
                    Button("Change", action: submit)
                }
                if isRefused {
                    Text(FrequencyField.refusal)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 190, alignment: .leading)
                }
            }
            .font(.body)
            .padding(12)
        }
    }

    private func submit() {
        guard let typed = GraphicEqualizerSettings.frequency(from: text), typed == hz || move(typed) else {
            isRefused = true
            return
        }
        isEditing = false
    }
}

/// The response the media helper applies, on a logarithmic frequency scale. With the standard 31 bands,
/// each band's centre is above its slider.
private struct EqualizerResponsePlot: View {
    /// Eight points for each third of an octave, from a sixth below 20 Hz to a sixth above 20 kHz.
    static let frequencies = (0...248).map { frequency(at: Double($0) / 248) }
    let levels: [Double]
    let bands: [Double]
    let color: Color
    @State private var pointer: Double?

    private static func frequency(at position: Double) -> Double {
        20 * pow(2, (position * 31 - 0.5) / 3)
    }

    private static func position(of hz: Double) -> Double {
        (log2(hz / 20) * 3 + 0.5) / 31
    }

    private func level(at position: Double) -> Double {
        let place = min(max(position, 0), 1) * Double(levels.count - 1)
        let index = min(Int(place), levels.count - 2)
        return levels[index] + (levels[index + 1] - levels[index]) * (place - Double(index))
    }

    private var range: ClosedRange<Double> {
        min(-15, ((levels.min() ?? 0) / 5).rounded(.down) * 5)...max(15, ((levels.max() ?? 0) / 5).rounded(.up) * 5)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size, range = range
            let y = { (level: Double) in size.height * (range.upperBound - level) / (range.upperBound - range.lowerBound) }
            ZStack(alignment: .topLeading) {
                ForEach(Array(stride(from: range.lowerBound, through: range.upperBound, by: 5)), id: \.self) { level in
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: y(level)))
                        path.addLine(to: CGPoint(x: size.width, y: y(level)))
                    }
                    .stroke(.primary.opacity(level == 0 ? 0.35 : 0.1), lineWidth: 1)
                    Text(level.formatted(.number.sign(strategy: .always(includingZero: false))))
                        .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 32, alignment: .trailing)
                        .position(x: -22, y: y(level))
                }
                ForEach([100.0, 1_000, 10_000], id: \.self) { hz in
                    Path { path in
                        let x = size.width * Self.position(of: hz)
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    .stroke(.primary.opacity(0.1), lineWidth: 1)
                    Text(GraphicEqualizerView.frequency(hz))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize()
                        .position(x: size.width * Self.position(of: hz) + 22, y: size.height - 8)
                }
                Path { path in
                    for (index, level) in levels.enumerated() {
                        let point = CGPoint(x: size.width * Double(index) / Double(levels.count - 1), y: y(level))
                        if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                ForEach(bands, id: \.self) { hz in
                    let position = Self.position(of: hz)
                    Circle().fill(color).frame(width: 6, height: 6).position(x: size.width * position, y: y(level(at: position)))
                }
                if let pointer {
                    let index = min(levels.count - 1, max(0, Int((pointer * Double(levels.count - 1)).rounded())))
                    let x = size.width * Double(index) / Double(levels.count - 1)
                    Path { path in
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    .stroke(.primary.opacity(0.35), lineWidth: 1)
                    Circle().fill(color).frame(width: 8, height: 8).position(x: x, y: y(levels[index]))
                    Text(verbatim: "\(GraphicEqualizerView.frequency(Self.frequencies[index])), \(GraphicEqualizerView.decibels(levels[index]))")
                        .font(.caption).monospacedDigit()
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                        .fixedSize()
                        .position(x: min(max(x, 60), size.width - 60), y: 12)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case let .active(location) = phase { pointer = location.x / size.width } else { pointer = nil }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Equalizer response")
        .accessibilityValue("From \(GraphicEqualizerView.decibels(levels.min() ?? 0)) to \(GraphicEqualizerView.decibels(levels.max() ?? 0))")
        .accessibilityIdentifier("graphicEqualizer.response")
    }
}

/// A vertical slider in tenths of a decibel. Double-clicking it goes back to 0 dB.
private struct LevelFader: NSViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let title: String
    let color: NSColor
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSSlider {
        let slider = ResettingSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound,
                                     target: context.coordinator, action: #selector(Coordinator.changeValue(_:)))
        slider.isVertical = true
        slider.controlSize = .small
        if #available(macOS 26.0, *) {
            slider.neutralValue = 0
            slider.tintProminence = .primary
        }
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.value = $value
        slider.setAccessibilityLabel(title)
        slider.setAccessibilityValueDescription(GraphicEqualizerView.decibels(value))
        // While the slider is dragged it is ahead of the rounded level, and must not be pulled back.
        if abs(slider.doubleValue - value) > 0.051 { slider.doubleValue = value }
        slider.trackFillColor = color
        slider.isEnabled = isEnabled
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

    private final class ResettingSlider: NSSlider {
        override func mouseDown(with event: NSEvent) {
            guard event.clickCount == 2, isEnabled else { return super.mouseDown(with: event) }
            doubleValue = 0
            sendAction(action, to: target)
        }
    }
}
