#if !ACOUPLET_PUBLIC_APIS_ONLY
import SwiftUI
import XCTest
@testable import Acouplet

final class GraphicEqualizerTests: XCTestCase {
    private let frequencies = GraphicEqualizerSettings.standardFrequencies(count: 31)!

    private func band(_ hz: Double) -> Int { frequencies.firstIndex(of: hz)! }

    // MARK: Settings

    func testFlatSettingsLeaveTheAudioAlone() {
        XCTAssertEqual(frequencies.count, 31)
        XCTAssertEqual(GraphicEqualizerSettings().command, "off")
        var settings = GraphicEqualizerSettings()
        settings.manualPreamp = 0
        XCTAssertEqual(settings.command, "off")
    }

    func testCommandListsEveryBandAndOnlyAManualPreamp() {
        var settings = GraphicEqualizerSettings()
        settings[band(31.5)] = -1.25
        settings[band(16_000)] = 10
        XCTAssertTrue(settings.command.hasPrefix("q=auto 20=0.0 25=0.0 31.5=-1.3 40=0.0 "), settings.command)
        XCTAssertTrue(settings.command.hasSuffix(" 16000=10.0 20000=0.0"), settings.command)
        settings.manualPreamp = -4.5
        XCTAssertTrue(settings.command.hasPrefix("preamp=-4.5 q=auto 20=0.0 "), settings.command)
        settings.reset()
        XCTAssertTrue(settings.command.hasPrefix("preamp=-4.5 q=auto 20=0.0 "), "A preamp works without any band")
    }

    func testLevelsStayInRangeInTenthsOfADecibel() {
        var settings = GraphicEqualizerSettings()
        settings[0] = 99
        settings[1] = -99
        settings[2] = 3.14159
        settings[3] = .nan
        XCTAssertEqual(Array(settings.levels.prefix(4)), [12, -12, 3.1, 0])
        settings.manualPreamp = 40
        XCTAssertEqual(settings.manualPreamp, 12)
        settings.manualPreamp = -40
        XCTAssertEqual(settings.manualPreamp, -24)
    }

    func testResponseShowsWhatTheAudioHelperPlays() throws {
        var settings = GraphicEqualizerSettings()
        settings[band(16_000)] = 10
        var response = settings.response(at: [1_000, 16_000])
        XCTAssertEqual(response.preamp, 0, accuracy: 0.5, "A treble boost leaves the rest alone")
        XCTAssertEqual(response.levels[0], response.preamp, accuracy: 0.1)
        XCTAssertEqual(response.levels[1], 10 + response.preamp, accuracy: 0.1)
        settings.manualPreamp = -3
        response = settings.response(at: [1_000, 16_000])
        XCTAssertEqual(response.levels, [-3, 7], accuracy: 0.1)
        XCTAssertEqual(response.peak, 7, accuracy: 0.1)
        XCTAssertEqual(GraphicEqualizerSettings().response(at: [50]).levels, [0])
    }

    func testSettingsSurviveCodingAndDamagedOnesAreRejected() throws {
        var settings = GraphicEqualizerSettings()
        settings.isEnabled = true
        settings[4] = 2.5
        settings.manualPreamp = -6
        XCTAssertEqual(try JSONDecoder().decode(GraphicEqualizerSettings.self, from: JSONEncoder().encode(settings)), settings)
        settings = settings.respaced(to: [50, 440.4, 5_000])
        XCTAssertEqual(try JSONDecoder().decode(GraphicEqualizerSettings.self, from: JSONEncoder().encode(settings)), settings)
        for damaged in [#"{"isEnabled":true,"levels":[1,2]}"#, #"{"isEnabled":true}"#,
                        #"{"isEnabled":true,"levels":[1,2],"frequencies":[100]}"#,
                        #"{"isEnabled":true,"levels":[1,2],"frequencies":[200,100]}"#,
                        #"{"isEnabled":true,"levels":[1,2],"frequencies":[100,101]}"#,
                        #"{"isEnabled":true,"levels":[1,2],"frequencies":[1,100]}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(GraphicEqualizerSettings.self, from: Data(damaged.utf8)))
        }
    }

    // MARK: Bands

    func testSettingsSavedBeforeBandsCouldChangeKeepTheStandardBands() throws {
        let levels = (0..<31).map { "\($0 % 5)" }.joined(separator: ",")
        let settings = try JSONDecoder().decode(GraphicEqualizerSettings.self, from: Data("{\"isEnabled\":true,\"levels\":[\(levels)]}".utf8))
        XCTAssertEqual(settings.frequencies, frequencies)
        XCTAssertEqual(settings[4], 4)
    }

    func testEvenlySpacedBandsUseFamiliarFrequencies() {
        XCTAssertEqual(GraphicEqualizerSettings.evenFrequencies(count: 31, from: 20, to: 20_000), frequencies)
        XCTAssertEqual(GraphicEqualizerSettings.evenFrequencies(count: 10, from: 31.5, to: 16_000),
                       [31.5, 63, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000])
        XCTAssertEqual(GraphicEqualizerSettings.evenFrequencies(count: 3, from: 50, to: 5_000), [50, 500, 5_000])
        for count in GraphicEqualizerSettings.bandCounts {
            for (low, high) in [(20.0, 20_000.0), (100, 1_000), (3_000, 20_000)] {
                guard let bands = GraphicEqualizerSettings.evenFrequencies(count: count, from: low, to: high) else {
                    XCTFail("\(count) bands fit between \(low) and \(high)")
                    continue
                }
                XCTAssertEqual(bands.count, count)
                XCTAssertEqual(bands.first, low)
                XCTAssertEqual(bands.last, high)
                XCTAssertTrue(GraphicEqualizerSettings.areUsable(bands), "\(count) \(low) \(high) \(bands)")
            }
        }
        XCTAssertNil(GraphicEqualizerSettings.evenFrequencies(count: 31, from: 1_000, to: 2_000), "Too close together")
        XCTAssertNil(GraphicEqualizerSettings.evenFrequencies(count: 5, from: 2_000, to: 1_000))
        XCTAssertNil(GraphicEqualizerSettings.evenFrequencies(count: 5, from: 10, to: 1_000))
    }

    func testChangingTheBandsKeepsTheSound() {
        var settings = GraphicEqualizerSettings()
        for (band, hz) in frequencies.enumerated() { settings[band] = 6 * exp(-pow(log2(hz / 100) / 1.5, 2)) - 4 * exp(-pow(log2(hz / 3_000) / 1.5, 2)) }
        settings.isEnabled = true
        settings.manualPreamp = -3
        let checks = [50.0, 100, 300, 1_000, 3_000, 8_000]
        let expected = settings.response(at: checks).levels
        for count in [10, 15, 20, 30] {
            let changed = settings.respaced(to: GraphicEqualizerSettings.evenFrequencies(count: count, from: 20, to: 20_000)!)
            XCTAssertEqual(changed.levels.count, count)
            XCTAssertEqual(changed.manualPreamp, -3)
            XCTAssertTrue(changed.isEnabled)
            XCTAssertEqual(changed.response(at: checks).levels, expected, accuracy: 1, "\(count) bands")
        }
        XCTAssertEqual(settings.respaced(to: frequencies), settings)
        var loud = GraphicEqualizerSettings()
        for band in frequencies.indices { loud[band] = 12 }
        XCTAssertEqual(loud.respaced(to: [50, 500, 5_000]).levels, [12, 12, 12], accuracy: 0.6, "The level is kept, not only the shape")
    }

    func testTryingOutLayoutsDoesNotWearTheCurveDown() {
        var original = GraphicEqualizerSettings()
        for band in frequencies.indices { original[band] = Double(band % 7) - 3 }
        var changes = EqualizerBandChanges()
        var settings = original
        for count in [20, 5, 10] {
            settings = changes.respace(settings, to: GraphicEqualizerSettings.evenFrequencies(count: count, from: 20, to: 20_000)!)
        }
        settings.manualPreamp = -4
        settings = changes.respace(settings, to: frequencies)
        XCTAssertEqual(settings.levels, original.levels)
        XCTAssertEqual(settings.manualPreamp, -4)

        settings = changes.respace(settings, to: [100, 1_000, 10_000])
        settings[1] = 9
        settings = changes.respace(settings, to: frequencies)
        XCTAssertEqual(settings[band(1_000)], 9, accuracy: 1, "A level set in between counts")
    }

    func testMovingABandKeepsItsLevelAndTheOrder() {
        var settings = GraphicEqualizerSettings().respaced(to: [100, 1_000, 10_000])
        settings[0] = 1
        settings[1] = 2
        settings[2] = 3
        XCTAssertTrue(settings.move(band: 1, to: 1_234.4))
        XCTAssertEqual(settings.frequencies, [100, 1_234, 10_000])
        XCTAssertTrue(settings.move(band: 0, to: 2_000))
        XCTAssertEqual(settings.frequencies, [1_234, 2_000, 10_000])
        XCTAssertEqual(settings.levels, [2, 1, 3])
        XCTAssertTrue(settings.move(band: 0, to: 31.54))
        XCTAssertEqual(settings.frequencies, [31.5, 2_000, 10_000])
        let before = settings
        for hz in [2_010, 19.9, 20_001, .nan] { XCTAssertFalse(settings.move(band: 0, to: hz), "\(hz)") }
        XCTAssertEqual(settings, before)
        XCTAssertTrue(settings.command.hasSuffix(" 31.5=2.0 2000=1.0 10000=3.0"), settings.command)
    }

    func testFrequenciesAreReadTheWayPeopleTypeThem() {
        let readings: [String: Double?] = [
            "440": 440, "1000": 1_000, "1k": 1_000, "1.25k": 1_250, "1,25 kHz": 1_250, "12.5 KHZ": 12_500, "31.5": 31.5, "31,5 Hz": 31.5,
            "16": 16_000, "2.5": 2_500, "1,250": 1_250, "12.500": 12_500, "20,000": 20_000, "20": 20, " 63 hz ": 63,
            "16 Hz": nil, "25k": nil, "": nil, "abc": nil, "k": nil, "nan": nil, "-100": nil, "1e3": nil,
        ]
        for (text, hz) in readings { XCTAssertEqual(GraphicEqualizerSettings.frequency(from: text), hz, text) }
    }

    // MARK: Storage and routing

    @MainActor
    func testSettingsAndPresetsAreRestored() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.graphicEqualizer, GraphicEqualizerSettings())
        settings.graphicEqualizer[3] = 4.5
        settings.graphicEqualizer.manualPreamp = -2
        let night = settings.saveGraphicEqualizerPreset(named: "  Night ")
        XCTAssertEqual(night.name, "Night")
        settings.graphicEqualizer.reset()
        let first = settings.saveGraphicEqualizerPreset(named: "")
        let second = settings.saveGraphicEqualizerPreset(named: "")
        XCTAssertNotEqual(first.name, second.name)
        settings.graphicEqualizer[0] = 1
        let replaced = settings.saveGraphicEqualizerPreset(named: "NIGHT")
        XCTAssertEqual(replaced.id, night.id)
        settings.deleteGraphicEqualizerPreset(id: first.id)

        let restored = SettingsStore(defaults: defaults)
        XCTAssertEqual(restored.graphicEqualizer, settings.graphicEqualizer)
        XCTAssertEqual(restored.graphicEqualizerPresets.map(\.id), [night.id, second.id])
        XCTAssertFalse(restored.graphicEqualizer.isEnabled)
        restored.graphicEqualizer.reset()
        restored.applyGraphicEqualizerPreset(replaced)
        XCTAssertEqual(restored.graphicEqualizer[0], 1)
        XCTAssertEqual(restored.graphicEqualizer.manualPreamp, -2)
        XCTAssertTrue(restored.graphicEqualizer.isEnabled, "Choosing a preset is meant to be heard")
        defaults.set(Data("{}".utf8), forKey: "preferences.graphicEqualizer")
        XCTAssertEqual(SettingsStore(defaults: defaults).graphicEqualizer, GraphicEqualizerSettings())
    }

    @MainActor
    func testEnvironmentSendsTheLatestCurveWithoutFloodingAndYieldsToHeadphonePresets() async throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = SonyHeadphonesController(startAutomatically: false, simulated: true)
        controller.simulateDeviceConnection(named: "WH-1000XM3")
        defer { controller.simulateControlLoss() }
        let environment = AppEnvironment(settings: SettingsStore(defaults: defaults), headphones: controller,
                                         audioRoute: MacAudioRouteObserver(startAutomatically: false))
        let settings = environment.settings
        var commands: [String?] = []
        let observation = controller.$graphicEqualizerCommand.dropFirst().sink { commands.append($0) }
        defer { observation.cancel() }
        settings.graphicEqualizer[17] = 1
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(commands, [], "An equalizer that is off changes nothing")
        settings.graphicEqualizer.isEnabled = true
        for step in 1...50 { settings.graphicEqualizer[17] = Double(step) / 10 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(controller.graphicEqualizerCommand, settings.graphicEqualizer.command)
        XCTAssertLessThan(commands.count, 10)
        controller.headphoneEqualizerChoices.send()
        XCTAssertFalse(settings.graphicEqualizer.isEnabled)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(controller.graphicEqualizerCommand)
        XCTAssertEqual(settings.graphicEqualizer[17], 5, "Turning it off keeps the curve")
    }

    // MARK: Built-in presets

    private static let oratory1990Levels = [
        -3.3, -3.7, -3.8, -3.7, -3.6, -3.9, -4.7, -5.5, -6.3, -5.4, -3.9, -2, -0.8, -0.5, -1.4, -0.4, 0.2, 2.7, 6.2, 6.3, 4.7,
        3.7, 3.5, 5.4, 4.6, 3, 1.1, 0.7, 0.5, 2.6, 3,
    ]
    private static let xm3Levels = [-4.8, -2.6, -7.1, -1.1, -2.4, 2.3, 3.3, 3.8, -0.4, 2.4]
    private static let xm3Frequencies: [Double] = [31, 62, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]

    @MainActor
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(defaults)
    }

    @MainActor
    func testTheAppComesWithTwoXM3Presets() throws {
        try withDefaults { defaults in
            let settings = SettingsStore(defaults: defaults)
            let presets = settings.builtInGraphicEqualizerPresets
            XCTAssertEqual(presets.map(\.name), ["XM3 oratory1990", "XM3"])
            guard presets.count == 2 else { return }
            XCTAssertEqual(presets[0].settings.frequencies, frequencies)
            XCTAssertEqual(presets[0].settings.levels, Self.oratory1990Levels)
            XCTAssertEqual(presets[1].settings.frequencies, Self.xm3Frequencies)
            XCTAssertEqual(presets[1].settings.levels, Self.xm3Levels)
            XCTAssertTrue(presets.allSatisfy { $0.settings.manualPreamp == nil })
            XCTAssertEqual(settings.graphicEqualizerPresets, [], "They are not saved presets, so they cannot be deleted")
            settings.applyGraphicEqualizerPreset(presets[1])
            XCTAssertTrue(settings.graphicEqualizer.command.hasPrefix("q=auto 31=-4.8 62=-2.6 125=-7.1 "), settings.graphicEqualizer.command)
        }
    }

    /// The presets were saved on a Mac before they came with the app.
    @MainActor
    func testSavedCopiesOfTheBuiltInPresetsAreNotShownTwice() throws {
        func saved(_ id: String, _ name: String, _ frequencies: [Double], _ levels: [Double]) -> [String: Any] {
            ["id": id, "name": name, "settings": ["isEnabled": true, "frequencies": frequencies, "levels": levels] as [String: Any]]
        }
        let flat = saved("C47E41D9-E984-4C3B-BAE7-F6685168BC6E", "XM3 Flat", frequencies, Self.oratory1990Levels)
        let xm3 = saved("89151590-20D7-4305-8C66-EF2F62D9E68F", "XM3", Self.xm3Frequencies, Self.xm3Levels)
        let copy = saved(UUID().uuidString, "My copy", Self.xm3Frequencies, Self.xm3Levels)
        try withDefaults { defaults in
            defaults.set(try JSONSerialization.data(withJSONObject: [flat, xm3, copy]), forKey: "preferences.graphicEqualizerPresets")
            let settings = SettingsStore(defaults: defaults)
            XCTAssertEqual(settings.graphicEqualizerPresets.map(\.name), ["My copy"], "A preset saved separately stays")
            XCTAssertEqual(settings.builtInGraphicEqualizerPresets.map(\.name), ["XM3 oratory1990", "XM3"])
        }
        try withDefaults { defaults in
            let changed = saved("89151590-20D7-4305-8C66-EF2F62D9E68F", "XM3", Self.xm3Frequencies, Self.xm3Levels.map { $0 + 1 })
            defaults.set(try JSONSerialization.data(withJSONObject: [flat, changed]), forKey: "preferences.graphicEqualizerPresets")
            XCTAssertEqual(SettingsStore(defaults: defaults).graphicEqualizerPresets.map(\.name), ["XM3"], "A changed preset is kept")
        }
    }

    @MainActor
    func testASavedPresetTakesThePlaceOfTheBuiltInOneWithItsName() throws {
        try withDefaults { defaults in
            let settings = SettingsStore(defaults: defaults)
            settings.graphicEqualizer[0] = 5
            let own = settings.saveGraphicEqualizerPreset(named: "xm3")
            XCTAssertEqual(settings.builtInGraphicEqualizerPresets.map(\.name), ["XM3 oratory1990"])
            settings.deleteGraphicEqualizerPreset(id: own.id)
            XCTAssertEqual(settings.builtInGraphicEqualizerPresets.map(\.name), ["XM3 oratory1990", "XM3"])
        }
    }

    @MainActor
    func testTheWindowOffersTheBuiltInPresetsWithoutDeletingThem() throws {
        try openWindow { settings, _, view in
            settings.saveGraphicEqualizerPreset(named: "Mine")
            view.window?.orderBack(nil)
            settle(view)
            func attribute(_ element: AXUIElement, _ name: String) -> Any? {
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
            }
            func buttons(in element: AXUIElement) -> [String: AXUIElement] {
                var found: [String: AXUIElement] = [:]
                if attribute(element, kAXRoleAttribute) as? String == kAXButtonRole {
                    for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
                        if let label = attribute(element, name) as? String, !label.isEmpty { found[label] = element }
                    }
                }
                for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    found.merge(buttons(in: child)) { first, _ in first }
                }
                return found
            }
            let shown = buttons(in: AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier))
            XCTAssertNotNil(shown["Delete Mine"], "\(shown.keys.sorted())")
            XCTAssertNotNil(shown["XM3"])
            XCTAssertNil(shown["Delete XM3"])
            XCTAssertNil(shown["Delete XM3 oratory1990"])
            let button = try XCTUnwrap(shown["XM3 oratory1990"], "\(shown.keys.sorted())")
            XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
            settle(view)
            XCTAssertEqual(settings.graphicEqualizer.levels, Self.oratory1990Levels)
            XCTAssertTrue(settings.graphicEqualizer.isEnabled)
        }
    }

    // MARK: Window

    @MainActor
    private func openWindow(streaming: Bool = true, prepare: (SettingsStore) -> Void = { _ in },
                            check: (SettingsStore, SonyHeadphonesController, NSView) throws -> Void) throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = SonyHeadphonesController(startAutomatically: false, simulated: true)
        controller.simulateDeviceConnection(named: "WH-1000XM3")
        defer { controller.simulateControlLoss() }
        controller.setLDACStreaming(streaming)
        let settings = SettingsStore(defaults: defaults)
        prepare(settings)
        controller.graphicEqualizerCommand = settings.graphicEqualizer.isEnabled ? settings.graphicEqualizer.command : nil
        let view = NSHostingView(rootView: EqualizerWindowView().environmentObject(settings).environmentObject(controller))
        let window = NSWindow(contentRect: NSRect(x: -5_000, y: -5_000, width: 1_080, height: 900), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        settle(view)
        try check(settings, controller, view)
    }

    @MainActor
    private func settle(_ view: NSView) {
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    @MainActor
    private func sliders(in view: NSView) -> [String: NSSlider] {
        var found: [String: NSSlider] = [:]
        func search(_ view: NSView) {
            if let slider = view as? NSSlider { found[slider.accessibilityLabel() ?? ""] = slider }
            view.subviews.forEach(search)
        }
        search(view)
        return found
    }

    @MainActor
    func testMovingASliderTurnsTheEqualizerOnAndSetsItsBand() throws {
        try openWindow { settings, _, view in
            let sliders = sliders(in: view)
            XCTAssertEqual(sliders.count, 32, "31 bands and the preamp")
            XCTAssertFalse(try XCTUnwrap(sliders["Preamp"]).isEnabled, "The automatic preamp only shows its level")
            for (title, level) in [("16 kHz", 7.26), ("31.5 Hz", -4)] {
                let slider = try XCTUnwrap(sliders[title], "\(sliders.keys)")
                slider.doubleValue = level
                slider.sendAction(slider.action, to: slider.target)
            }
            XCTAssertTrue(settings.graphicEqualizer.isEnabled)
            XCTAssertEqual(settings.graphicEqualizer[band(16_000)], 7.3)
            XCTAssertEqual(settings.graphicEqualizer[band(31.5)], -4)
            XCTAssertEqual(settings.graphicEqualizer.levels.filter { $0 != 0 }.count, 2)
        }
    }

    @MainActor
    func testWindowShowsASliderForEachBand() throws {
        try openWindow(prepare: { $0.graphicEqualizer = $0.graphicEqualizer.respaced(to: [50, 440, 5_000]) }) { settings, _, view in
            XCTAssertEqual(Set(sliders(in: view).keys), ["Preamp", "50 Hz", "440 Hz", "5 kHz"])
            settings.graphicEqualizer = settings.graphicEqualizer.respaced(to: [100, 1_000])
            settle(view)
            let shown = sliders(in: view)
            XCTAssertEqual(Set(shown.keys), ["Preamp", "100 Hz", "1 kHz"])
            let slider = try XCTUnwrap(shown["1 kHz"])
            slider.doubleValue = 5
            slider.sendAction(slider.action, to: slider.target)
            XCTAssertEqual(settings.graphicEqualizer.levels, [0, 5])
        }
    }

    /// Replaces the text of a field and submits it, as typing and pressing Return do.
    @MainActor
    private func type(_ text: String, into field: NSTextField) throws {
        let window = try XCTUnwrap(field.window)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        editor.insertNewline(nil)
    }

    @MainActor
    private func textFields(in view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap { textFields(in: $0) }
    }

    @MainActor
    func testTypingTheLowestAndHighestFrequencySpreadsTheBands() throws {
        try openWindow(prepare: { $0.graphicEqualizer = $0.graphicEqualizer.respaced(to: [50, 500, 5_000]) }) { settings, _, view in
            @MainActor func field(_ text: String) throws -> NSTextField {
                let fields = textFields(in: view)
                return try XCTUnwrap(fields.first { $0.stringValue == text }, "\(fields.map { $0.stringValue })")
            }
            try type("20k", into: field("5 kHz"))
            settle(view)
            XCTAssertEqual(settings.graphicEqualizer.frequencies, [50, 1_000, 20_000])
            XCTAssertTrue(settings.graphicEqualizer.isEnabled)
            try type("200", into: field("50 Hz"))
            settle(view)
            XCTAssertEqual(settings.graphicEqualizer.frequencies, [200, 2_000, 20_000])
            for refused in ["30k", "bass", "100"] {
                try type(refused, into: field("20 kHz"))
                settle(view)
                XCTAssertEqual(settings.graphicEqualizer.frequencies, [200, 2_000, 20_000], refused)
            }
            XCTAssertNoThrow(try field("20 kHz"), "A refused frequency is put back")
        }
    }

    @MainActor
    func testClickingAFrequencyLetsAnotherOneBeTyped() throws {
        try openWindow(prepare: { settings in
            settings.graphicEqualizer = settings.graphicEqualizer.respaced(to: [50, 440, 5_000])
            settings.graphicEqualizer[1] = 4
        }) { settings, _, view in
            let window = try XCTUnwrap(view.window)
            window.orderBack(nil)
            settle(view)
            func attribute(_ element: AXUIElement, _ name: String) -> Any? {
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
            }
            func press(_ label: String, in element: AXUIElement) -> Bool {
                if attribute(element, kAXDescriptionAttribute) as? String == label {
                    return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
                }
                return (attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains { press(label, in: $0) }
            }
            XCTAssertTrue(press("Frequency: 440 Hz", in: AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)))
            settle(view)
            @MainActor func popoverField() throws -> NSTextField {
                let fields = (window.childWindows ?? []).compactMap { $0.contentView }.flatMap { textFields(in: $0) }
                return try XCTUnwrap(fields.first, "The popover has a field")
            }
            XCTAssertEqual(try popoverField().stringValue, "440 Hz")
            try type("5.1k", into: popoverField())
            settle(view)
            XCTAssertEqual(settings.graphicEqualizer.frequencies, [50, 440, 5_000], "Too close to another band")
            try type("1.2k", into: popoverField())
            settle(view)
            XCTAssertEqual(settings.graphicEqualizer.frequencies, [50, 1_200, 5_000])
            XCTAssertEqual(settings.graphicEqualizer.levels, [0, 4, 0])
            XCTAssertTrue(settings.graphicEqualizer.isEnabled)
        }
    }

    @MainActor
    func testManualPreampSliderSetsThePreamp() throws {
        try openWindow(prepare: { $0.graphicEqualizer.manualPreamp = -3 }) { settings, _, view in
            let preamp = try XCTUnwrap(sliders(in: view)["Preamp"])
            XCTAssertTrue(preamp.isEnabled)
            XCTAssertEqual(preamp.doubleValue, -3)
            preamp.doubleValue = -8
            preamp.sendAction(preamp.action, to: preamp.target)
            XCTAssertEqual(settings.graphicEqualizer.manualPreamp, -8)
            XCTAssertTrue(settings.graphicEqualizer.isEnabled)
        }
    }

    @MainActor
    func testWindowStartsWithTheHeadphoneBandsOutsideLDAC() throws {
        try openWindow(streaming: false) { _, _, view in XCTAssertNil(sliders(in: view)["Preamp"]) }
        try openWindow(streaming: false, prepare: { $0.graphicEqualizer.isEnabled = true }) { _, _, view in
            XCTAssertNotNil(sliders(in: view)["Preamp"])
        }
    }

    @MainActor
    func testTurningTheEqualizerOffKeepsItsSlidersInView() throws {
        try openWindow(streaming: false, prepare: { $0.graphicEqualizer.isEnabled = true }) { settings, _, view in
            settings.graphicEqualizer.isEnabled = false
            settle(view)
            XCTAssertNotNil(sliders(in: view)["Preamp"])
        }
    }

    // MARK: Import

    private static let parametric = """
        Preamp: -5.3 dB
        Filter 1: ON LSC Fc 105 Hz Gain -4.1 dB Q 0.70
        Filter 2: ON PK Fc 1411 Hz Gain 6.2 dB Q 1.10
        Filter 3: OFF PK Fc 4315 Hz Gain 11 dB Q 1.98
        Filter 4: ON HSC Fc 10000 Hz Gain 1.4 dB Q 0.70
        """

    /// A measurement of headphones that hit the target except for the given error at each frequency.
    private func measurement(separator: String = ",", header: String? = "frequency,raw", offset: Double = 0,
                             range: ClosedRange<Double> = 20...20_000, error: (Double) -> Double) -> String {
        let count = 600
        let rows = (0...count).map { index -> String in
            let hz = range.lowerBound * pow(range.upperBound / range.lowerBound, Double(index) / Double(count))
            return String(format: "%.2f%@%.2f", hz, separator, EqualizerImport.target(at: hz) + error(hz) + offset)
        }
        return ([header].compactMap { $0 } + rows).joined(separator: "\n")
    }

    private func bump(_ centre: Double, _ level: Double) -> (Double) -> Double {
        { hz in level * exp(-pow(log2(hz / centre) / 0.7, 2)) }
    }

    func testMeasurementOnTargetNeedsNoCorrection() throws {
        let result = try EqualizerImport(measurement(offset: 85) { _ in 0 })
        XCTAssertEqual(result.kind, .measurement(points: 601))
        XCTAssertEqual(result.levels, Array(repeating: 0, count: 31), accuracy: 0.2)
    }

    func testMeasurementIsCorrectedInTheOppositeDirection() throws {
        let levels = try EqualizerImport(measurement(error: bump(100, 8))).levels
        XCTAssertEqual(levels[band(100)] - levels[band(1_000)], -8, accuracy: 1)
        XCTAssertEqual(levels[band(1_000)], levels[band(4_000)], accuracy: 0.3)
        let dip = try EqualizerImport(measurement(error: bump(1_600, -5))).levels
        XCTAssertEqual(dip[band(1_600)] - dip[band(100)], 5, accuracy: 0.7)
    }

    func testMeasurementCorrectionStaysSmallAboveTenKilohertz() throws {
        let levels = try EqualizerImport(measurement { $0 > 10_500 ? -30 : 0 }).levels
        XCTAssertTrue(levels.suffix(3).allSatisfy { (-3...3).contains($0) }, "\(levels)")
        XCTAssertEqual(levels[band(16_000)], 3)
    }

    func testMeasurementLayouts() throws {
        let error = bump(100, 6)
        let expected = try EqualizerImport(measurement(error: error)).levels
        let extraColumns = "name,frequency,smoothed,raw\n" + measurement(header: nil, error: error).split(separator: "\n")
            .map { let row = $0.split(separator: ","); return "x,\(row[0]),99,\(row[1])" }.joined(separator: "\n")
        let decimalCommas = "Frequenz;Pegel\n" + measurement(separator: ";", header: nil, error: error).replacingOccurrences(of: ".", with: ",")
        let layouts = [
            "windows line ends": "\u{FEFF}" + measurement(error: error).replacingOccurrences(of: "\n", with: "\r\n"),
            "no header": measurement(header: nil, error: error),
            "tabs and comments": "* Measured today\n# 20 to 20000\n" + measurement(separator: "\t", header: nil, error: error),
            "spaces": measurement(separator: "   ", header: "* Freq(Hz) SPL(dB)", error: error),
            "extra columns": extraColumns,
            "decimal commas": decimalCommas,
            "out of order": measurement(header: nil, error: error).split(separator: "\n").reversed().joined(separator: "\n"),
        ]
        for (name, text) in layouts {
            XCTAssertEqual(try EqualizerImport(text).levels, expected, accuracy: 0.11, name)
        }
    }

    func testMeasurementThatStopsShortExtendsItsNearestCorrection() throws {
        let levels = try EqualizerImport(measurement(range: 60...9_000, error: bump(80, 6))).levels
        XCTAssertEqual(levels[band(20)], levels[band(40)], accuracy: 0.2)
        XCTAssertEqual(levels[band(20)], levels[band(63)], accuracy: 1)
        XCTAssertLessThan(levels[band(20)], -2)
        XCTAssertThrowsError(try EqualizerImport(measurement(range: 500...4_000) { _ in 0 })) {
            XCTAssertEqual($0 as? EqualizerImport.Failure, .incomplete)
        }
    }

    func testGraphicEQFollowsItsCurveWithoutItsPreamp() throws {
        let points = stride(from: 0.0, through: 1, by: 0.01).map { position -> String in
            let hz = 20 * pow(1_000, position)
            return String(format: "%.0f %.1f", hz, bump(100, -6)(hz) + bump(3_000, 4)(hz) - 9)
        }
        let result = try EqualizerImport("GraphicEQ: " + points.joined(separator: "; "))
        XCTAssertEqual(result.kind, .graphicEQ)
        XCTAssertEqual(result.levels[band(100)] - result.levels[band(500)], -6, accuracy: 0.6)
        XCTAssertEqual(result.levels[band(3_150)] - result.levels[band(500)], 4, accuracy: 0.6)
        XCTAssertEqual(result.levels.reduce(0, +) / 31, 0, accuracy: 0.6)
    }

    func testFiltersFollowTheirResponse() throws {
        let result = try EqualizerImport(Self.parametric)
        XCTAssertEqual(result.kind, .filters(count: 3))
        XCTAssertEqual(result.levels[band(20)], -4.1, accuracy: 0.4)
        XCTAssertEqual(result.levels[band(1_250)], 5.9, accuracy: 0.6)
        XCTAssertEqual(result.levels[band(20_000)], 1.4, accuracy: 0.5)
        XCTAssertLessThan(result.levels[band(4_000)], 2, "A filter that is off must not count")
    }

    func testUnsupportedFilterIsNamed() {
        XCTAssertThrowsError(try EqualizerImport("Filter 1: ON NO Fc 50 Hz\nFilter 2: ON PK Fc 100 Hz Gain 1 dB Q 1")) {
            XCTAssertEqual($0 as? EqualizerImport.Failure, .unsupportedFilter("NO"))
        }
    }

    func testOtherTextIsRejected() {
        let junk = ["", "   \n", "hello world", "frequency,raw", "frequency,raw\n1000,3", "GraphicEQ:", "GraphicEQ: 20 x; 30 y",
                    "GraphicEQ: 100 3", "Filter 1: ON PK Fc 0 Hz Gain 3 dB Q 1", "Filter 1: ON PK Fc 100 Hz Gain 3 dB Q 0",
                    "Filter 1: OFF PK Fc 100 Hz Gain 3 dB Q 1", "https://example.com/1/2/3",
                    (1...40).map { "Paragraph \($0) of a document, with 2 or 3 numbers." }.joined(separator: "\n"),
                    (1...40).map { "2026-12-\($0),\($0)" }.joined(separator: "\n"),
                    (1...40).map { "\($0 * 500),nan" }.joined(separator: "\n"), "\u{0}\u{1}\u{2}"]
        for text in junk {
            XCTAssertThrowsError(try EqualizerImport(text), text.prefix(60).description)
        }
    }
}

private func XCTAssertEqual(_ actual: [Double], _ expected: [Double], accuracy: Double, _ message: String = "",
                            file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(actual.count, expected.count, message, file: file, line: line)
    for (index, pair) in zip(actual, expected).enumerated() where abs(pair.0 - pair.1) > accuracy {
        XCTFail("\(message) differs at \(index): \(pair.0) is not \(pair.1)", file: file, line: line)
    }
}
#endif
