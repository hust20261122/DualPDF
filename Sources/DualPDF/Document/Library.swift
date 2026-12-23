import AppKit
import PDFKit
import SwiftUI

/// Where the reader left a document.
struct ReadingRecord: Codable, Equatable {
    var page = 0
    var pages = 0
    var translated: String?
    var opened = Date()
    /// the exact place, which can start on the page before
    var place: ReadingPlace?
    /// nil = the page fills the width
    var zoom: Double?
    var mode: String?

    /// How far the reader got, 0…1.
    var progress: Double { pages > 1 ? Double(page) / Double(pages - 1) : 0 }
}

/// The documents on the welcome page.
@MainActor
@Observable
final class Recents {
    static let shared = Recents()
    private(set) var urls: [URL] = []
    private(set) var records: [String: ReadingRecord] = [:]
    @ObservationIgnored private var pendingSave: Task<Void, Never>?

    private init() {
        let paths = UserDefaults.standard.stringArray(forKey: SettingsKey.recentFiles) ?? []
        urls = paths.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        if let data = UserDefaults.standard.data(forKey: SettingsKey.readingRecords),
           let saved = try? JSONDecoder().decode([String: ReadingRecord].self, from: data) {
            records = saved
        }
    }

    func record(_ url: URL) -> ReadingRecord? { records[url.path] }

    func add(_ url: URL) {
        urls.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        urls.insert(url, at: 0)
        urls = Array(urls.prefix(24))
        UserDefaults.standard.set(urls.map(\.path), forKey: SettingsKey.recentFiles)
        note(url) { $0.opened = Date() }
    }

    /// Changes a document's record; written to disk a moment later, because
    /// turning pages changes it all the time.
    func note(_ url: URL, _ change: (inout ReadingRecord) -> Void) {
        var r = records[url.path] ?? ReadingRecord()
        change(&r)
        guard r != records[url.path] else { return }
        records[url.path] = r
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { self?.save() }
        }
    }

    func save() {
        pendingSave?.cancel()
        let kept = Set(urls.map(\.path))
        records = records.filter { kept.contains($0.key) }
        if let data = try? JSONEncoder().encode(records) { UserDefaults.standard.set(data, forKey: SettingsKey.readingRecords) }
    }

    func remove(_ url: URL) {
        urls.removeAll { $0 == url }
        UserDefaults.standard.set(urls.map(\.path), forKey: SettingsKey.recentFiles)
        CoverStore.shared.forget(url)
        save()
    }

    func clear() { urls.forEach(remove) }
}

/// First pages, for the welcome page. Kept as small images next to the
/// translations, so that the list never has to open the documents themselves.
@MainActor
final class CoverStore {
    static let shared = CoverStore()
    private let cache = NSCache<NSString, NSImage>()
    private let dir = EngineManager.appSupport.appendingPathComponent("covers", isDirectory: true)

    private func file(_ url: URL) -> URL { dir.appendingPathComponent(StableHash.hex(url.path, length: 24) + ".png") }

    func cover(for url: URL) async -> NSImage? {
        if let hit = cache.object(forKey: url.path as NSString) { return hit }
        let file = file(url)
        let image = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            if let saved = NSImage(contentsOf: file) { return saved }
            // opened with an earlier version, which kept no covers
            guard let page = PDFDocument(url: url)?.page(at: 0) else { return nil }
            LinkBorders.hide(on: page)
            return Self.render(page, to: file)
        }.value
        if let image { cache.setObject(image, forKey: url.path as NSString) }
        return image
    }

    func keep(_ page: PDFPage, for url: URL) {
        let file = file(url)
        Task {
            let image = await Task.detached(priority: .utility) { Self.render(page, to: file) }.value
            if let image { cache.setObject(image, forKey: url.path as NSString) }
        }
    }

    func forget(_ url: URL) {
        cache.removeObject(forKey: url.path as NSString)
        try? FileManager.default.removeItem(at: file(url))
    }

    private nonisolated static func render(_ page: PDFPage, to file: URL) -> NSImage? {
        let image = page.thumbnail(of: CGSize(width: 480, height: 640), for: .cropBox)
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: file, options: .atomic)
        return image
    }
}
