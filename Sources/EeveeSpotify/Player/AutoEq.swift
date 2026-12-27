import Foundation
import EeveeSpotifyC

// headphone corrections from AutoEq (github.com/jaakkopasanen/AutoEq, MIT, Jaakko Pasanen), read from its public
// repository when asked for: the index of its results, cached for a month, and a headphone's parametric file.
//
// results/INDEX.md is a heading and a note, then a line per result:
//     - [Sennheiser HD 650](./oratory1990/over-ear/Sennheiser%20HD%20650) by oratory1990
// and the folder holds "<folder's last part> ParametricEQ.txt": a "Preamp: -6.1 dB" line, then lines like
//     Filter 1: ON LSC Fc 105 Hz Gain 6.4 dB Q 0.70
enum AutoEq {
    struct Headphone: Identifiable {
        let name: String
        let source: String
        let path: String
        // name, then name and source, folded, as UTF-8: searched as bytes, 8,850 of them each keystroke.
        fileprivate let foldedName: [UInt8]
        fileprivate let folded: [UInt8]

        var id: String { path }
    }

    struct ParametricProfile: Equatable {
        let filters: [ParametricFilter]
        let preamp: Double?
    }

    private static let results = "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/"
    private static let indexLife: TimeInterval = 30 * 24 * 3600

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration)
    }()

    private static var cacheFile: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("EeveeSpotify/AutoEq/INDEX.md")
    }

    private static func fold(_ text: String) -> [UInt8] {
        Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).utf8)
    }

    private static func holds(_ text: [UInt8], _ word: [UInt8]) -> Bool {
        text.withUnsafeBytes { text in
            word.withUnsafeBytes { word in memmem(text.baseAddress, text.count, word.baseAddress, word.count) != nil }
        }
    }

    static func parseIndex(_ markdown: String) -> [Headphone] {
        var headphones = [Headphone]()
        markdown.enumerateLines { line, _ in
            guard line.hasPrefix("- [") else { return }
            guard let link = line.range(of: "](./", options: .backwards),
                  let by = line.range(of: ") by ", options: .backwards),
                  by.lowerBound > link.upperBound else { return }
            let name = String(line[line.index(line.startIndex, offsetBy: 3)..<link.lowerBound])
            let path = String(line[link.upperBound..<by.lowerBound])
            let source = String(line[by.upperBound...])
            guard !name.isEmpty, !path.isEmpty else { return }
            headphones.append(Headphone(name: name, source: source, path: path, foldedName: fold(name), folded: fold("\(name) \(source)")))
        }
        return headphones
    }

    static func search(_ all: [Headphone], _ query: String) -> [Headphone] {
        let words = query.split(whereSeparator: \.isWhitespace).map { fold(String($0)) }
        guard !words.isEmpty else { return [] }
        var byName = [Headphone](), bySource = [Headphone]()
        for headphone in all where words.allSatisfy({ holds(headphone.folded, $0) }) {
            if words.allSatisfy({ holds(headphone.foldedName, $0) }) {
                byName.append(headphone)
            } else {
                bySource.append(headphone)
            }
        }
        return byName + bySource
    }

    static func loadIndex(refresh: Bool = false, done: @escaping ([Headphone], String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let cached = cacheFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map(parseIndex) ?? []
            let age = cacheFile.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
                .map { -$0.timeIntervalSinceNow } ?? .infinity
            if !refresh, !cached.isEmpty, age < indexLife {
                DispatchQueue.main.async {
                    equalizerLog("AutoEq list: %d headphones from the cache, %.1f days old", cached.count, age / 86400)
                    done(cached, nil)
                }
                return
            }
            guard let url = URL(string: results + "INDEX.md") else { return }
            session.dataTask(with: url) { data, response, error in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let ok = status == 200
                let text = ok ? data.flatMap { String(data: $0, encoding: .utf8) } : nil
                let fetched = text.map(parseIndex) ?? []
                if let text, !fetched.isEmpty, let file = cacheFile {
                    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? text.write(to: file, atomically: true, encoding: .utf8)
                }
                let why = fetched.isEmpty ? (error?.localizedDescription ?? "autoeq_list_failed".localized) : nil
                DispatchQueue.main.async {
                    if let why {
                        equalizerLog("AutoEq list: GitHub failed (%@, HTTP %d), %d headphones from the cache",
                                     why, status, cached.count)
                    } else {
                        equalizerLog("AutoEq list: %d headphones from GitHub", fetched.count)
                    }
                    done(fetched.isEmpty ? cached : fetched, why)
                }
            }.resume()
        }
    }

    private static let unescaped = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")

    static func parametricURL(_ path: String) -> URL? {
        let folder = path.removingPercentEncoding ?? path
        let file = "\(folder)/\((folder as NSString).lastPathComponent) ParametricEQ.txt"
        return file.addingPercentEncoding(withAllowedCharacters: unescaped).flatMap { URL(string: results + $0) }
    }

    // Parses an AutoEq parametric file strictly: validates Preamp (if present), every enabled filter's kind,
    // finite ranges (0 < Fc < 22 kHz, 0.05 <= Q <= 50, -30 <= Gain <= 30), and max section count (16).
    // Returns nil rather than silently dropping unsupported/corrupt filters while claiming the profile applied.
    static func parseParametric(_ text: String) -> ParametricProfile? {
        let preampRegex = try? NSRegularExpression(pattern: #"^Preamp:\s*([+-]?[0-9]+(?:\.[0-9]+)?)\s*dB\b"#, options: [.caseInsensitive])
        let filterPattern = #"^Filter\s+\d+:\s+ON\s+([A-Z]+)\s+Fc\s+([0-9]+(?:\.[0-9]+)?)\s*Hz\s+Gain\s+([+-]?[0-9]+(?:\.[0-9]+)?)\s*dB\s+Q\s+([0-9]+(?:\.[0-9]+)?)\b"#
        guard let filterRegex = try? NSRegularExpression(pattern: filterPattern, options: []) else { return nil }

        var preamp: Double?
        var filters = [ParametricFilter]()
        var enabledCount = 0

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.lowercased().hasPrefix("preamp:") {
                let nsRange = NSRange(line.startIndex..., in: line)
                guard let match = preampRegex?.firstMatch(in: line, range: nsRange),
                      let valueRange = Range(match.range(at: 1), in: line),
                      let value = Double(line[valueRange]),
                      value.isFinite, (-30.0...12.0).contains(value) else {
                    return nil
                }
                preamp = value
                continue
            }

            if line.range(of: #"^Filter\s+\d+:\s+ON\b"#, options: .regularExpression) != nil {
                enabledCount += 1
                let nsRange = NSRange(line.startIndex..., in: line)
                guard let match = filterRegex.firstMatch(in: line, range: nsRange) else { return nil }
                let field = { (index: Int) in Range(match.range(at: index), in: line).map { String(line[$0]) } ?? "" }
                let kind: ParametricFilter.Kind
                switch field(1) {
                case "PK": kind = .peak
                case "LSC": kind = .lowShelf
                case "HSC": kind = .highShelf
                default: return nil
                }
                guard let frequency = Double(field(2)),
                      let gain = Double(field(3)),
                      let q = Double(field(4)),
                      frequency.isFinite, frequency > 0, frequency < 22000,
                      gain.isFinite, (-30.0...30.0).contains(gain),
                      q.isFinite, (0.05...50.0).contains(q) else {
                    return nil
                }
                filters.append(ParametricFilter(kind: kind, frequency: frequency, gain: gain, q: q))
            }
        }

        guard !filters.isEmpty,
              filters.count == enabledCount,
              filters.count <= Int(EeveeEqualizerMaxCorrection) else {
            return nil
        }
        return ParametricProfile(filters: filters, preamp: preamp)
    }

    // downloaded since launch, so trying corrections back and forth fetches each once. main queue only.
    private static var downloaded = [String: ParametricProfile]()

    static func download(_ headphone: Headphone, done: @escaping (Result<ParametricProfile, DownloadError>) -> Void) {
        if let profile = downloaded[headphone.path] {
            equalizerLog("AutoEq %@ (%@): %d filters (preamp %@), downloaded before",
                         headphone.name, headphone.source, profile.filters.count,
                         profile.preamp.map { String(format: "%+.1f dB", $0) } ?? "none")
            done(.success(profile))
            return
        }
        guard let url = parametricURL(headphone.path) else {
            done(.failure(DownloadError(message: "autoeq_unreadable".localized)))
            return
        }
        session.dataTask(with: url) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let profile = status == 200 ? data.flatMap { String(data: $0, encoding: .utf8) }.flatMap(parseParametric) : nil
            DispatchQueue.main.async {
                if let profile {
                    downloaded[headphone.path] = profile
                    equalizerLog("AutoEq %@ (%@): %d filters (preamp %@)",
                                 headphone.name, headphone.source, profile.filters.count,
                                 profile.preamp.map { String(format: "%+.1f dB", $0) } ?? "none")
                    done(.success(profile))
                } else {
                    equalizerLog("AutoEq %@ (%@) failed: HTTP %d, %@", headphone.name, headphone.source, status,
                                 error?.localizedDescription ?? (status == 200 ? "unreadable or unsupported filters" : "no file"))
                    done(.failure(DownloadError(message: error?.localizedDescription
                        ?? (status == 404 ? "autoeq_no_parametric".localized : "autoeq_unreadable".localized))))
                }
            }
        }.resume()
    }

    struct DownloadError: Error {
        let message: String
    }
}
