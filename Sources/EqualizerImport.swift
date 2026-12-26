import Foundation

/// Graphic equalizer levels read from text: a measurement of headphones, which is corrected towards
/// a neutral sound, or an equalizer that AutoEq or Equalizer APO wrote.
struct EqualizerImport: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case measurement(points: Int)
        case graphicEQ
        case filters(count: Int)
    }

    enum Failure: LocalizedError, Equatable {
        case unrecognized
        case incomplete
        case unsupportedFilter(String)

        var errorDescription: String? {
            switch self {
            case .unrecognized:
                String(localized: "This isn’t a headphone measurement or an AutoEq equalizer. The sliders have not changed.")
            case .incomplete:
                String(localized: "The curve has to cover at least 100 Hz to 8 kHz. The sliders have not changed.")
            case let .unsupportedFilter(type):
                String(localized: "The filter type “\(type)” is not supported. The sliders have not changed.")
            }
        }
    }

    let kind: Kind
    let levels: [Double]

    /// What was imported, for the user.
    var summary: String {
        switch kind {
        case .measurement:
            String(localized: "Imported a headphone measurement, corrected towards a neutral sound.")
        case .graphicEQ, .filters:
            String(localized: "Imported an equalizer.")
        }
    }

    init(contentsOf file: URL) throws {
        let isScoped = file.startAccessingSecurityScopedResource()
        defer { if isScoped { file.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.sizeLimit + 1) ?? Data()
        // Measurement tools on Windows also write UTF-16, which starts with a byte order mark.
        let isUTF16 = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        guard let text = String(data: data, encoding: isUTF16 ? .utf16 : .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw Failure.unrecognized
        }
        try self.init(text)
    }

    private static let sizeLimit = 4_000_000

    init(_ text: String) throws {
        guard text.utf8.count <= Self.sizeLimit else { throw Failure.unrecognized }
        let lines = text.replacingOccurrences(of: "\u{FEFF}", with: "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let line = lines.first(where: { $0.lowercased().hasPrefix("graphiceq:") }) {
            let points = try Self.points(line.dropFirst("graphiceq:".count).split(separator: ";").map {
                $0.split(whereSeparator: \.isWhitespace).map { Double($0) }
            })
            kind = .graphicEQ
            levels = Self.levels(covering: points.first!.hz...points.last!.hz, centred: true) { Self.level(of: points, at: $0) }
        } else if lines.contains(where: { Self.isFilter($0) && $0.wholeMatch(of: Self.filterLine) != nil }) {
            let filters = try lines.compactMap(Self.filter)
            guard !filters.isEmpty else { throw Failure.unrecognized }
            kind = .filters(count: filters.count)
            levels = Self.levels(covering: 20...20_000, centred: false) { hz in filters.reduce(0) { $0 + $1.level(at: hz) } }
        } else {
            let points = try Self.table(lines)
            kind = .measurement(points: points.count)
            levels = Self.levels(covering: points.first!.hz...points.last!.hz, centred: true, trebleLimit: 3) {
                Self.target(at: $0) - Self.level(of: points, at: $0)
            }
        }
    }

    // MARK: Target

    /// How neutral over-ear headphones measure, relative to 1 kHz: the sound that AutoEq's results for
    /// the WH-1000XM3 aim at, close to the Harman over-ear target.
    static func target(at hz: Double) -> Double {
        level(of: targetPoints, at: hz)
    }

    private static let targetPoints = zip(GraphicEqualizerSettings.defaultFrequencies, [
        4.0, 4.0, 3.9, 3.7, 3.3, 2.7, 1.9, 1.1, -0.1, -1.1, -1.9, -2.0, -1.6, -1.1, -0.8, -0.5, -0.2, 0.0, 0.9, 2.7, 5.2,
        7.3, 8.4, 8.1, 6.2, 4.5, 2.3, -0.7, -3.3, -10.8, -17.3,
    ]).map { Point(hz: $0, level: $1) }

    // MARK: Curves

    private struct Point {
        var hz: Double
        var level: Double
    }

    /// Reads a frequency and a level from each row. Curves must cover most of the audible range.
    private static func points(_ rows: [[Double?]]) throws -> [Point] {
        var points: [Point] = []
        for row in rows {
            guard row.count == 2, let hz = row[0], let level = row[1], hz.isFinite, hz > 0, level.isFinite, abs(level) <= 300 else {
                throw Failure.unrecognized
            }
            points.append(Point(hz: hz, level: level))
        }
        points.sort { $0.hz < $1.hz }
        guard points.count >= 10, points.last!.hz <= 200_000 else { throw Failure.unrecognized }
        guard points.first!.hz <= 100, points.last!.hz >= 8_000 else { throw Failure.incomplete }
        return points
    }

    /// The level at a frequency, between the points around it on a logarithmic frequency scale.
    private static func level(of points: [Point], at hz: Double) -> Double {
        var low = 0, high = points.count - 1
        if hz <= points[low].hz { return points[low].level }
        if hz >= points[high].hz { return points[high].level }
        while high - low > 1 {
            let middle = (low + high) / 2
            if points[middle].hz <= hz { low = middle } else { high = middle }
        }
        let span = log(points[high].hz / points[low].hz)
        guard span > 0 else { return points[low].level }
        return points[low].level + (points[high].level - points[low].level) * log(hz / points[low].hz) / span
    }

    /// Finds the levels of the standard bands whose response follows a curve.
    /// - Parameters:
    ///   - range: Where the curve is known. Bands outside it take the nearest known level.
    ///   - centred: Whether only the curve's shape counts, not its overall level.
    ///   - trebleLimit: The largest change above 10 kHz, where measurements are unreliable.
    private static func levels(covering range: ClosedRange<Double>, centred: Bool, trebleLimit: Double? = nil,
                               curve: (Double) -> Double) -> [Double] {
        let bands = GraphicEqualizerSettings.defaultFrequencies
        var wanted = GraphicEqualizerSettings.averages(GraphicEqualizerSettings.averagingGrid(for: bands).map {
            curve(min(max($0, range.lowerBound), range.upperBound))
        })
        let limits = GraphicEqualizerSettings.levelRange
        if centred || wanted.contains(where: { !limits.contains($0) }) {
            let middle = centred ? wanted.reduce(0, +) / Double(wanted.count) : (wanted.min()! + wanted.max()!) / 2
            wanted = wanted.map { $0 - middle }
        }
        if let trebleLimit {
            for band in bands.indices where bands[band] > 10_000 {
                wanted[band] = min(max(wanted[band], -trebleLimit), trebleLimit)
            }
        }
        return GraphicEqualizerSettings(frequencies: bands, reaching: wanted).levels
    }

    // MARK: Tables

    /// Reads rows of numbers under an optional header, which can name the columns, among comments.
    private static func table(_ lines: [String]) throws -> [Point] {
        var columns = (hz: 0, level: 1)
        var rows: [[Double?]] = []
        for line in lines where !line.hasPrefix("*") && !line.hasPrefix("#") {
            // A semicolon between columns means commas are decimal points.
            let text = line.contains(";") ? line.replacingOccurrences(of: ",", with: ".") : line
            let fields = text.contains(where: { ",;\t".contains($0) })
                ? text.split(omittingEmptySubsequences: false) { ",;\t".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
                : text.split(whereSeparator: \.isWhitespace).map(String.init)
            if rows.isEmpty, fields.allSatisfy({ Double($0) == nil }) {
                let names = fields.map { $0.lowercased() }
                if let hz = names.firstIndex(where: { $0.hasPrefix("freq") }), let level = names.firstIndex(of: "raw") {
                    columns = (hz, level)
                }
                continue
            }
            guard fields.count > max(columns.hz, columns.level) else { throw Failure.unrecognized }
            rows.append([Double(fields[columns.hz]), Double(fields[columns.level])])
        }
        return try points(rows)
    }

    // MARK: Filters

    private static var filterLine: Regex<(Substring, Substring, Substring, Substring)> {
        /Filter\s*\d*\s*:\s*(ON|OFF)\s+(\w+)(.*)/.ignoresCase()
    }

    /// A quick check first, because matching the pattern on every row of a measurement is slow.
    private static func isFilter(_ line: String) -> Bool {
        line.prefix(6).lowercased() == "filter"
    }

    private struct Filter {
        enum Shape { case peak, lowShelf, highShelf }
        var shape: Shape
        var hz: Double
        var gain: Double
        var q: Double

        /// The filter's level at a frequency, from the usual audio equalizer formulas at 96 kHz.
        func level(at frequency: Double) -> Double {
            let rate = 96_000.0, a = pow(10, gain / 40), w0 = 2 * Double.pi * min(hz, rate * 0.45) / rate
            let cosine = cos(w0), alpha = sin(w0) / (2 * q), root = 2 * a.squareRoot() * alpha
            let b: [Double], c: [Double]
            switch shape {
            case .peak:
                b = [1 + alpha * a, -2 * cosine, 1 - alpha * a]
                c = [1 + alpha / a, -2 * cosine, 1 - alpha / a]
            case .lowShelf, .highShelf:
                let side = shape == .lowShelf ? 1.0 : -1.0
                b = [a * ((a + 1) - side * (a - 1) * cosine + root), side * 2 * a * ((a - 1) - side * (a + 1) * cosine),
                     a * ((a + 1) - side * (a - 1) * cosine - root)]
                c = [(a + 1) + side * (a - 1) * cosine + root, -side * 2 * ((a - 1) + side * (a + 1) * cosine),
                     (a + 1) + side * (a - 1) * cosine - root]
            }
            let w = 2 * Double.pi * frequency / rate
            func power(_ terms: [Double]) -> Double {
                let real = terms[0] + terms[1] * cos(w) + terms[2] * cos(2 * w)
                let imaginary = terms[1] * sin(w) + terms[2] * sin(2 * w)
                return real * real + imaginary * imaginary
            }
            return 10 * log10(power(b) / power(c))
        }
    }

    /// Reads a line such as "Filter 1: ON PK Fc 105 Hz Gain -4.1 dB Q 0.70", or nil for a filter that is
    /// off and for any other line. The preamp line is one of those: the graphic equalizer has its own.
    private static func filter(_ line: String) throws -> Filter? {
        guard isFilter(line), let match = line.wholeMatch(of: filterLine), match.1.uppercased() == "ON" else { return nil }
        let type = match.2.uppercased()
        let shape: Filter.Shape
        switch type {
        case "NONE": return nil
        case "PK", "PEQ": shape = .peak
        case "LSC", "LS", "LSQ": shape = .lowShelf
        case "HSC", "HS", "HSQ": shape = .highShelf
        default: throw Failure.unsupportedFilter(type)
        }
        let words = match.3.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        func value(_ name: String) -> Double? {
            words.firstIndex(of: name).flatMap { words.indices.contains($0 + 1) ? Double(words[$0 + 1]) : nil }
        }
        let q = value("q") ?? (shape == .peak ? nil : 0.5.squareRoot())
        guard let hz = value("fc"), let gain = value("gain"), let q, hz.isFinite, gain.isFinite, q.isFinite,
              (1...96_000).contains(hz), abs(gain) <= 60, (0.01...1_000).contains(q) else { throw Failure.unrecognized }
        return Filter(shape: shape, hz: hz, gain: gain, q: q)
    }
}
