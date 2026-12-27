//
//  RecentDownloadsService.swift
//  boringNotch
//
//  Читает последние скачанные файлы из ~/Downloads (через штатное право
//  com.apple.security.files.downloads.read-only в App Sandbox) для быстрого
//  перетаскивания из чёлки или отправки на полку обработки.
//

import AppKit
import Foundation

struct RecentDownloadItem: Identifiable, Equatable {
    let url: URL
    let name: String
    let sizeBytes: Int64
    let modified: Date

    var id: String { url.path }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var icon: NSImage {
        NSWorkspace.shared.icon(forFile: url.path)
    }
}

@MainActor
final class RecentDownloadsService: ObservableObject {
    static let shared = RecentDownloadsService()

    @Published private(set) var items: [RecentDownloadItem] = []
    @Published private(set) var isLoading = false

    private let ignoredExtensions: Set<String> = ["download", "crdownload", "part", "tmp"]
    private let maxItems = 12

    private init() {}

    func refresh() {
        guard !isLoading else { return }
        isLoading = true
        let downloadsURL = LimitsReader.realHome.appendingPathComponent("Downloads", isDirectory: true)
        let ignored = ignoredExtensions
        let limit = maxItems

        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = Self.scan(directory: downloadsURL, ignoredExtensions: ignored, limit: limit)
            DispatchQueue.main.async {
                self.items = loaded
                self.isLoading = false
            }
        }
    }

    private nonisolated static func scan(
        directory: URL,
        ignoredExtensions: Set<String>,
        limit: Int
    ) -> [RecentDownloadItem] {
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .addedToDirectoryDateKey,
        ]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var found: [RecentDownloadItem] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ignoredExtensions.contains(ext) { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  values.isDirectory != true else { continue }
            let modified = values.addedToDirectoryDate ?? values.contentModificationDate ?? .distantPast
            let size = Int64(values.fileSize ?? 0)
            found.append(RecentDownloadItem(
                url: url,
                name: url.lastPathComponent,
                sizeBytes: size,
                modified: modified
            ))
        }
        found.sort { $0.modified > $1.modified }
        return Array(found.prefix(limit))
    }
}
