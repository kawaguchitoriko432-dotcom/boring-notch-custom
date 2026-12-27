//
//  ShelfView.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-24.
//  Дополнено: панель быстрых действий (Сжать, -> JPG/PNG, В PDF) и просмотр последних Загрузок.
//

import AppKit
import SwiftUI

private enum ShelfMode: String, CaseIterable, Identifiable {
    case shelf = "Полка"
    case downloads = "Загрузки"

    var id: String { rawValue }
}

struct ShelfView: View {
    @EnvironmentObject var vm: BoringViewModel
    @StateObject var tvm = ShelfStateViewModel.shared
    @StateObject var selection = ShelfSelectionModel.shared
    @StateObject private var quickLookService = QuickLookService()
    @ObservedObject private var downloads = RecentDownloadsService.shared

    @State private var mode: ShelfMode = .shelf
    @State private var isProcessing = false
    @State private var statusText: String?
    @State private var statusIsError = false
    @State private var statusClearTask: DispatchWorkItem?

    private let spacing: CGFloat = 8

    /// Файлы, на которые действуют кнопки: выделенные или все файлы на полке.
    private var targetFileURLs: [URL] {
        let selected = selection.selectedItems(in: tvm.items)
        let source = selected.isEmpty ? tvm.items : selected
        return source.compactMap { $0.fileURL }
    }

    private var hasCompressible: Bool {
        targetFileURLs.contains { ShelfFileProcessor.isCompressible($0) }
    }

    private var imageTargetURLs: [URL] {
        targetFileURLs.filter { ShelfFileProcessor.isImage($0) }
    }

    var body: some View {
        HStack(spacing: 10) {
            FileShareView()
                .aspectRatio(1, contentMode: .fit)
                .environmentObject(vm)
            panel
                .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .data], isTargeted: $vm.dragDetectorTargeting) { providers in
                    handleDrop(providers: providers)
                }
        }
        .onChange(of: selection.selectedIDs) {
            updateQuickLookSelection()
        }
        .quickLookPresenter(using: quickLookService)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !selection.isDragging else { return false }
        mode = .shelf
        vm.dropEvent = true
        ShelfStateViewModel.shared.load(providers)
        return true
    }

    private func updateQuickLookSelection() {
        guard quickLookService.isQuickLookOpen && !selection.selectedIDs.isEmpty else { return }

        let selectedItems = selection.selectedItems(in: tvm.items)
        let urls: [URL] = selectedItems.compactMap { item in
            if let fileURL = item.fileURL { return fileURL }
            if case .link(let url) = item.kind { return url }
            return nil
        }

        if !urls.isEmpty {
            quickLookService.updateSelection(urls: urls)
        }
    }

    var panel: some View {
        VStack(spacing: 6) {
            topBar
            RoundedRectangle(cornerRadius: 14)
                .stroke(
                    vm.dragDetectorTargeting
                        ? Color.accentColor.opacity(0.9)
                        : Color.white.opacity(0.1),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [8])
                )
                .overlay {
                    content
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .transaction { transaction in
                    transaction.animation = vm.animation
                }
                .contentShape(Rectangle())
                .onTapGesture { selection.clear() }
        }
    }

    private var topBar: some View {
        HStack(spacing: 5) {
            // Переключатель Полка / Загрузки
            HStack(spacing: 2) {
                ForEach(ShelfMode.allCases) { m in
                    let active = mode == m
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { mode = m }
                        if m == .downloads { downloads.refresh() }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: m == .shelf ? "tray.fill" : "arrow.down.circle")
                            Text(m == .shelf && !tvm.items.isEmpty ? "\(m.rawValue) (\(tvm.items.count))" : m.rawValue)
                        }
                        .font(.system(size: 10, weight: active ? .semibold : .regular))
                        .foregroundStyle(active ? .white : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(active ? Color.white.opacity(0.16) : Color.clear))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 4)

            if isProcessing {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Обработка…")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            } else if let statusText {
                Text(statusText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(statusIsError ? .orange : .green)
                    .lineLimit(1)
                    .transition(.opacity)
            } else if mode == .shelf && !tvm.isEmpty {
                actionButtons
            } else if mode == .downloads {
                Button {
                    downloads.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Обновить список Загрузок")
            }
        }
        .padding(.horizontal, 2)
        .frame(height: 20)
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 4) {
            if hasCompressible {
                actionPill(title: "Сжать", icon: "arrow.down.right.and.arrow.up.left", tint: Color(red: 0.30, green: 0.85, blue: 0.45)) {
                    runProcessor { await ShelfFileProcessor.compress(urls: targetFileURLs) }
                }
            }
            if !imageTargetURLs.isEmpty {
                actionPill(title: "JPG", icon: "photo", tint: Color(red: 0.35, green: 0.75, blue: 1.00)) {
                    runProcessor { await ShelfFileProcessor.convertImages(urls: imageTargetURLs, to: .jpeg) }
                }
                actionPill(title: "PNG", icon: "photo.on.rectangle", tint: Color(red: 0.55, green: 0.60, blue: 1.00)) {
                    runProcessor { await ShelfFileProcessor.convertImages(urls: imageTargetURLs, to: .png) }
                }
                actionPill(title: "В PDF", icon: "doc.richtext", tint: Color(red: 0.95, green: 0.55, blue: 0.30)) {
                    runProcessor { await ShelfFileProcessor.mergeImagesToPDF(urls: imageTargetURLs) }
                }
            }
            Button {
                clearShelf()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .help("Очистить полку")
        }
    }

    private func actionPill(title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(tint.opacity(0.16)))
        }
        .buttonStyle(.plain)
    }

    private func runProcessor(_ work: @escaping () async -> ShelfProcessOutcome) {
        guard !isProcessing else { return }
        isProcessing = true
        statusText = nil
        Task {
            let outcome = await work()
            var newShelfItems: [ShelfItem] = []
            for url in outcome.createdURLs {
                if let bookmark = try? Bookmark(url: url) {
                    newShelfItems.append(ShelfItem(kind: .file(bookmark: bookmark.data), isTemporary: true))
                }
            }
            if !newShelfItems.isEmpty {
                ShelfStateViewModel.shared.add(newShelfItems)
            }
            isProcessing = false
            showStatus(outcome.statusMessage, isError: outcome.isError)
        }
    }

    private func showStatus(_ text: String, isError: Bool) {
        statusClearTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) {
            statusText = text
            statusIsError = isError
        }
        let task = DispatchWorkItem {
            withAnimation(.easeIn(duration: 0.2)) {
                statusText = nil
            }
        }
        statusClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: task)
    }

    private func clearShelf() {
        let all = tvm.items
        for item in all {
            ShelfStateViewModel.shared.remove(item)
        }
        selection.clear()
    }

    var content: some View {
        Group {
            if mode == .downloads {
                downloadsContent
            } else if tvm.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down")
                        .symbolVariant(.fill)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.white, .gray)
                        .font(.system(size: 20))

                    Text("Перетащите файлы сюда")
                        .foregroundStyle(.gray)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                    Text("Сжатие фото/PDF/DOCX/PPTX/MP4 · JPG/PNG · Склейка в PDF")
                        .foregroundStyle(.secondary.opacity(0.75))
                        .font(.system(size: 9.5))
                        .lineLimit(1)
                }
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: spacing) {
                        ForEach(tvm.items) { item in
                            ShelfItemView(item: item)
                                .environmentObject(quickLookService)
                        }
                    }
                }
                .padding(-4)
                .scrollIndicators(.never)
                .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .data], isTargeted: $vm.dragDetectorTargeting) { providers in
                    handleDrop(providers: providers)
                }
            }
        }
        .onAppear {
            ShelfStateViewModel.shared.cleanupInvalidItems()
            if mode == .downloads { downloads.refresh() }
        }
    }

    @ViewBuilder
    private var downloadsContent: some View {
        if downloads.isLoading && downloads.items.isEmpty {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if downloads.items.isEmpty {
            Text("В папке «Загрузки» пока нет файлов")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(downloads.items) { file in
                        RecentDownloadCard(file: file) {
                            addDownloadToShelf(file)
                        }
                    }
                }
            }
        }
    }

    private func addDownloadToShelf(_ file: RecentDownloadItem) {
        if let bookmark = try? Bookmark(url: file.url) {
            let item = ShelfItem(kind: .file(bookmark: bookmark.data), isTemporary: false)
            ShelfStateViewModel.shared.add([item])
            withAnimation(.easeInOut(duration: 0.15)) {
                mode = .shelf
            }
            showStatus("Добавлено на полку", isError: false)
        }
    }
}

private struct RecentDownloadCard: View {
    let file: RecentDownloadItem
    let onSendToShelf: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 3) {
            Image(nsImage: file.icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 38, height: 38)
            Text(file.name)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .frame(height: 26, alignment: .top)
            Text(file.sizeText)
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .frame(width: 92, height: 88)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(hovering ? 0.14 : 0.06))
        )
        .overlay(alignment: .topTrailing) {
            if hovering {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)
                    .padding(4)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { onSendToShelf() }
        .onDrag {
            NSItemProvider(contentsOf: file.url) ?? NSItemProvider(object: file.url as NSURL)
        }
        .help("\(file.name) — тяни наружу или кликни, чтобы перенести на полку для сжатия/конвертации")
    }
}
