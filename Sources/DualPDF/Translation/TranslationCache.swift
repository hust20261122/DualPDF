import Foundation

/// Per-document cache: re-translating (or resuming after a failure) never pays
/// for the same paragraph twice with the same engine and languages.
@MainActor
final class TranslationCache {
    private var map: [String: String]
    private let url: URL
    private var dirty = false
    private var saved = Date()
    /// files are written here, one after the other
    private static let disk = DispatchQueue(label: "dualpdf.cache", qos: .utility)

    init(url: URL) {
        self.url = url
        Self.waitUntilSaved()
        map = [:]
        guard let data = try? Data(contentsOf: url) else { return }
        do {
            map = try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            Log.error("cache", "cannot be read, starting a new one: \(error)")
        }
    }

    /// Everything saved so far is on the disk.
    static func waitUntilSaved() { disk.sync {} }

    private func key(_ text: String, _ signature: String) -> String {
        StableHash.hex(signature + "\u{1}" + text, length: 32)
    }

    func get(_ text: String, signature: String) -> String? {
        map[key(text, signature)]
    }

    func set(_ translation: String, for text: String, signature: String) {
        map[key(text, signature)] = translation
        dirty = true
    }

    /// The whole file is written each time: not after every paragraph.
    func saveSometimes() {
        if Date().timeIntervalSince(saved) > 3 { save() }
    }

    func save() {
        guard dirty else { return }
        saved = Date()
        dirty = false
        Self.disk.async { [map, url] in
            do {
                try JSONEncoder().encode(map).write(to: url, options: .atomic)
            } catch {
                Log.error("cache", "cannot be saved: \(error.localizedDescription)")
            }
        }
    }
}
