import Foundation

/// The graphic equalizer Acouplet applies to LDAC audio: bands at chosen frequencies with a level each,
/// and a preamp that is automatic unless it is set by hand.
struct GraphicEqualizerSettings: Equatable, Sendable {
    /// A band for each third of an octave.
    static let defaultFrequencies: [Double] = [
        20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1_000, 1_250, 1_600, 2_000, 2_500,
        3_150, 4_000, 5_000, 6_300, 8_000, 10_000, 12_500, 16_000, 20_000,
    ]
    static let levelRange = -12.0...12.0
    static let preampRange = -24.0...12.0

    var isEnabled = false
    /// The bands' centres, from low to high.
    private(set) var frequencies = defaultFrequencies
    private(set) var levels = Array(repeating: 0.0, count: defaultFrequencies.count)
    var manualPreamp: Double? {
        didSet { manualPreamp = manualPreamp.map { Self.rounded($0, in: Self.preampRange) } }
    }

    init() {}

    private init(frequencies: [Double], levels: [Double]) {
        self.frequencies = frequencies
        self.levels = levels.map { Self.rounded($0, in: Self.levelRange) }
    }

    init(levels: [Double]) {
        for (band, level) in levels.prefix(self.levels.count).enumerated() { self[band] = level }
    }

    subscript(band: Int) -> Double {
        get { levels[band] }
        set { levels[band] = Self.rounded(newValue, in: Self.levelRange) }
    }

    /// Sets every band to 0 dB and keeps the preamp.
    mutating func reset() {
        levels = Array(repeating: 0, count: levels.count)
    }

    /// A tenth of a decibel is finer than anyone hears, and keeps the shown and applied levels equal.
    private static func rounded(_ value: Double, in range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return 0 }
        return (min(max(value, range.lowerBound), range.upperBound) * 10).rounded() / 10
    }
}

extension GraphicEqualizerSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case isEnabled, frequencies, levels, manualPreamp
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let levels = try container.decode([Double].self, forKey: .levels)
        // Settings from before the bands could change don't list them.
        let frequencies = try container.decodeIfPresent([Double].self, forKey: .frequencies) ?? Self.defaultFrequencies
        guard Self.areUsable(frequencies), levels.count == frequencies.count else {
            throw DecodingError.dataCorruptedError(forKey: .levels, in: container, debugDescription: "Unexpected bands")
        }
        self.init(frequencies: frequencies, levels: levels)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        manualPreamp = try container.decodeIfPresent(Double.self, forKey: .manualPreamp)
            .map { Self.rounded($0, in: Self.preampRange) }
    }
}

#if !ACOUPLET_PUBLIC_APIS_ONLY
// MARK: - Built-in presets

extension SavedGraphicEqualizer {
    /// Curves for the WH-1000XM3 that come with the app.
    static let builtIn = [
        SavedGraphicEqualizer(id: UUID(uuidString: "C47E41D9-E984-4C3B-BAE7-F6685168BC6E")!, name: "XM3 oratory1990", settings: .preset(
            frequencies: GraphicEqualizerSettings.defaultFrequencies,
            levels: [-3.3, -3.7, -3.8, -3.7, -3.6, -3.9, -4.7, -5.5, -6.3, -5.4, -3.9, -2, -0.8, -0.5, -1.4, -0.4, 0.2, 2.7, 6.2, 6.3, 4.7,
                     3.7, 3.5, 5.4, 4.6, 3, 1.1, 0.7, 0.5, 2.6, 3]
        )),
        SavedGraphicEqualizer(id: UUID(uuidString: "89151590-20D7-4305-8C66-EF2F62D9E68F")!, name: "XM3", settings: .preset(
            frequencies: [31, 62, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000],
            levels: [-4.8, -2.6, -7.1, -1.1, -2.4, 2.3, 3.3, 3.8, -0.4, 2.4]
        )),
    ]
}

private extension GraphicEqualizerSettings {
    static func preset(frequencies: [Double], levels: [Double]) -> Self {
        var settings = Self(frequencies: frequencies, levels: levels)
        settings.isEnabled = true
        return settings
    }
}
#endif

// MARK: - Bands

extension GraphicEqualizerSettings {
    static let bandCounts = 2...31
    static let frequencyRange = 20.0...20_000.0
    /// Bands closer than a semitone work against each other more than they shape the sound.
    private static let closestBands = 1.059

    static func areUsable(_ frequencies: [Double]) -> Bool {
        bandCounts.contains(frequencies.count) && frequencies.allSatisfy(frequencyRange.contains)
            && zip(frequencies, frequencies.dropFirst()).allSatisfy { $1 >= $0 * closestBands }
    }

    /// The usual bands of graphic equalizers with this many bands, if there are any.
    static func standardFrequencies(count: Int) -> [Double]? {
        switch count {
        case 5: [60, 230, 910, 3_600, 14_000]
        case 10: [31.5, 63, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
        case 15: [25, 40, 63, 100, 160, 250, 400, 630, 1_000, 1_600, 2_500, 4_000, 6_300, 10_000, 16_000]
        case 31: defaultFrequencies
        default: nil
        }
    }

    /// Bands at equal musical distances, or nil if they don't fit in the range.
    static func evenFrequencies(count: Int, from low: Double, to high: Double) -> [Double]? {
        guard bandCounts.contains(count), frequencyRange.contains(low), frequencyRange.contains(high), low < high else { return nil }
        let step = pow(high / low, 1 / Double(count - 1))
        let frequencies = (0..<count).map { band in
            if band == 0 { return low }
            if band == count - 1 { return high }
            let hz = low * pow(step, Double(band))
            // The familiar third-octave frequencies are easier to read than the exact ones next to them.
            if step > 1.19, let familiar = defaultFrequencies.first(where: { abs($0 / hz - 1) < 0.015 }) { return familiar }
            return tidied(hz)
        }
        return areUsable(frequencies) ? frequencies : nil
    }

    private static func tidied(_ hz: Double) -> Double {
        hz < 100 ? (hz * 10).rounded() / 10 : hz.rounded()
    }

    /// Reads a typed frequency, such as "440", "31.5 Hz" or "1,25k". Without a unit, numbers that are too
    /// low to be a band in hertz are kilohertz.
    static func frequency(from text: String) -> Double? {
        let text = text.lowercased().filter { !$0.isWhitespace }
        guard let match = text.wholeMatch(of: /(\d{1,5})(?:[.,](\d+))?(k?)(hz)?/) else { return nil }
        let isKilohertz = !match.3.isEmpty, fraction = match.2 ?? ""
        let hz: Double?
        if !isKilohertz, match.1.count <= 2, fraction.count == 3 {
            hz = Double(match.1 + fraction)  // A thousands separator.
        } else {
            hz = Double("\(match.1).\(fraction.isEmpty ? "0" : fraction)").map {
                isKilohertz || (match.4 == nil && $0 < frequencyRange.lowerBound) ? $0 * 1_000 : $0
            }
        }
        return hz.flatMap { frequencyRange.contains($0) ? $0 : nil }
    }

    /// Moves a band to another frequency with its level. Returns false, changing nothing, if the frequency
    /// is out of range or too close to another band.
    mutating func move(band: Int, to hz: Double) -> Bool {
        guard hz.isFinite else { return false }
        var bands = Array(zip(frequencies, levels))
        bands[band].0 = Self.tidied(hz)
        bands.sort { $0.0 < $1.0 }
        let moved = bands.map(\.0)
        guard Self.areUsable(moved) else { return false }
        frequencies = moved
        levels = bands.map(\.1)
        return true
    }

    /// The same sound, as closely as other bands can follow it.
    func respaced(to frequencies: [Double]) -> GraphicEqualizerSettings {
        guard frequencies != self.frequencies, Self.areUsable(frequencies) else { return self }
        let response = response(at: Self.averagingGrid(for: frequencies))
        var settings = Self(frequencies: frequencies, reaching: Self.averages(response.levels.map { $0 - response.preamp }))
        settings.isEnabled = isEnabled
        settings.manualPreamp = manualPreamp
        return settings
    }

    // MARK: Following a curve

    private static let averagingSteps = 8

    /// Frequencies around each band, halfway to its neighbours or half an octave at most.
    static func averagingGrid(for bands: [Double]) -> [Double] {
        bands.indices.flatMap { band in
            let below = band > 0 ? log2(bands[band] / bands[band - 1]) : nil
            let above = band + 1 < bands.count ? log2(bands[band + 1] / bands[band]) : nil
            let low = min((below ?? above!) / 2, 0.5), high = min((above ?? below!) / 2, 0.5)
            return (0...averagingSteps).map { step in
                let octaves = Double(step) / Double(averagingSteps) * (low + high) - low
                return min(max(bands[band] * pow(2, octaves), frequencyRange.lowerBound), frequencyRange.upperBound)
            }
        }
    }

    /// The average for each band of levels at the frequencies of the averaging grid.
    static func averages(_ levels: [Double]) -> [Double] {
        stride(from: 0, to: levels.count, by: averagingSteps + 1).map { start in
            levels[start...(start + averagingSteps)].reduce(0, +) / Double(averagingSteps + 1)
        }
    }

    /// Finds the levels whose response averages out to the wanted level around each band.
    init(frequencies: [Double], reaching wanted: [Double]) {
        let grid = Self.averagingGrid(for: frequencies)
        var fitted = wanted
        self.init(frequencies: frequencies, levels: fitted)
        for _ in 0..<12 {
            let response = response(at: grid)
            let reached = Self.averages(response.levels.map { $0 - response.preamp })
            // The highest bands are cut off by the end of the audible range, so an average misleads there.
            for band in frequencies.indices where frequencies[band] <= 10_000 {
                fitted[band] = min(max(fitted[band] + 0.6 * (wanted[band] - reached[band]), Self.levelRange.lowerBound),
                                   Self.levelRange.upperBound)
            }
            self.init(frequencies: frequencies, levels: fitted)
        }
    }
}

/// Changes the bands starting from the curve as it was before the first of several changes in a row, so
/// that trying out a few layouts doesn't wear the curve down.
struct EqualizerBandChanges {
    private var original: GraphicEqualizerSettings?
    private var latest: GraphicEqualizerSettings?

    mutating func respace(_ current: GraphicEqualizerSettings, to frequencies: [Double]) -> GraphicEqualizerSettings {
        var source = current
        if let original, let latest, latest.frequencies == current.frequencies, latest.levels == current.levels {
            source = original
            source.isEnabled = current.isEnabled
            source.manualPreamp = current.manualPreamp
        }
        let result = source.respaced(to: frequencies)
        original = source
        latest = result
        return result
    }
}

// MARK: - Response

extension GraphicEqualizerSettings {
    struct Response: Equatable, Sendable {
        /// The level at each requested frequency, with the preamp.
        var levels: [Double]
        var preamp = 0.0
        /// The highest level at any frequency, with the preamp. Above 0 dB, the limiter holds back loud passages.
        var peak = 0.0
    }

    /// The curve in the LDAC media helper's `eq` format.
    var command: String {
        guard levels.contains(where: { $0 != 0 }) || (manualPreamp ?? 0) != 0 else { return "off" }
        let preamp = manualPreamp.map { [String(format: "preamp=%.1f", $0)] } ?? []
        return (preamp + ["q=auto"] + zip(frequencies, levels).map { String(format: "%g=%.1f", $0, $1) })
            .joined(separator: " ")
    }

    /// What the media helper does with this curve, worked out by the helper's own filter code.
    func response(at frequencies: [Double]) -> Response {
        var response = Response(levels: Array(repeating: 0, count: frequencies.count))
        _ = LDACEqualizerDescribe(command, 48_000, frequencies, &response.levels, Int32(frequencies.count),
                                  &response.preamp, &response.peak)
        return response
    }
}
