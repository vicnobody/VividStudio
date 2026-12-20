import AppKit
import SwiftUI

private final class ImportThumbnailCache: @unchecked Sendable {
    static let shared = ImportThumbnailCache()

    static let defaultMaxPixelSize: Int = 240

    private final class WaiterBox: @unchecked Sendable {
        var continuation: CheckedContinuation<NSImage?, Never>?
        var isFinished: Bool = false
    }

    private let cache: NSCache<NSURL, NSImage> = {
        let c = NSCache<NSURL, NSImage>()
        c.countLimit = 1200
        c.totalCostLimit = 96 * 1024 * 1024 // ~96 MB
        return c
    }()

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(
        label: "com.r5studio.import.thumb-io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    // Bounded 4–6 concurrent I/O workers; reserve 2 slots for high-priority visible cells.
    private let maxConcurrentIO: Int = min(6, max(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    private var maxPrefetchIO: Int { max(2, maxConcurrentIO - 2) }

    private var activeCount: Int = 0
    private var highPriorityQueue: [(url: URL, maxPixelSize: Int)] = []
    private var queuedHighSet: Set<URL> = []
    private var lowPriorityQueue: [(url: URL, maxPixelSize: Int, generation: UInt64)] = []
    private var queuedLowSet: Set<URL> = []
    private var inFlightSet: Set<URL> = []
    private var inFlightWaiters: [URL: [(id: UUID, box: WaiterBox)]] = [:]
    private var prefetchGeneration: UInt64 = 0

    func cachedThumbnail(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    func cancelPrefetch() {
        lock.lock()
        prefetchGeneration &+= 1
        lowPriorityQueue.removeAll(keepingCapacity: false)
        queuedLowSet.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func prefetchAll(urls: [URL], maxPixelSize: Int = ImportThumbnailCache.defaultMaxPixelSize) {
        let cap = min(urls.count, cache.countLimit)
        guard cap > 0 else {
            cancelPrefetch()
            return
        }

        // Filter out already-cached URLs before acquiring the scheduler lock.
        var missing: [URL] = []
        missing.reserveCapacity(min(cap, 256))
        for url in urls.prefix(cap) {
            if cache.object(forKey: url as NSURL) == nil {
                missing.append(url)
            }
        }

        lock.lock()
        prefetchGeneration &+= 1
        let gen = prefetchGeneration
        lowPriorityQueue.removeAll(keepingCapacity: true)
        queuedLowSet.removeAll(keepingCapacity: true)

        for url in missing {
            if !inFlightSet.contains(url) && !queuedHighSet.contains(url) && queuedLowSet.insert(url).inserted {
                lowPriorityQueue.append((url: url, maxPixelSize: maxPixelSize, generation: gen))
            }
        }
        drainLocked()
        lock.unlock()
    }

    func thumbnail(for url: URL, maxPixelSize: Int = ImportThumbnailCache.defaultMaxPixelSize) async -> NSImage? {
        let key = url as NSURL
        if let cached = cache.object(forKey: key) {
            return cached
        }

        let waiterID = UUID()
        let box = WaiterBox()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<NSImage?, Never>) in
                lock.lock()
                if box.isFinished {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                if let cached = cache.object(forKey: key) {
                    box.isFinished = true
                    lock.unlock()
                    continuation.resume(returning: cached)
                    return
                }

                box.continuation = continuation
                inFlightWaiters[url, default: []].append((id: waiterID, box: box))

                if !inFlightSet.contains(url) && !queuedHighSet.contains(url) {
                    // Promote out of low-priority prefetch queue if present.
                    if queuedLowSet.remove(url) != nil {
                        lowPriorityQueue.removeAll { $0.url == url }
                    }
                    queuedHighSet.insert(url)
                    highPriorityQueue.append((url: url, maxPixelSize: maxPixelSize))
                }
                drainLocked()
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            if box.isFinished {
                lock.unlock()
                return
            }
            box.isFinished = true
            let cont = box.continuation
            box.continuation = nil

            if var list = inFlightWaiters[url] {
                list.removeAll { $0.id == waiterID }
                if list.isEmpty {
                    inFlightWaiters.removeValue(forKey: url)
                    // If not yet started on disk, drop from high-priority queue so scrolled-past cells skip I/O.
                    if queuedHighSet.remove(url) != nil {
                        highPriorityQueue.removeAll { $0.url == url }
                    }
                } else {
                    inFlightWaiters[url] = list
                }
            }
            lock.unlock()
            cont?.resume(returning: nil)
        }
    }

    private func drainLocked() {
        while activeCount < maxConcurrentIO {
            let nextWork: (url: URL, maxPixelSize: Int, generation: UInt64?)?
            if !highPriorityQueue.isEmpty {
                let item = highPriorityQueue.removeFirst()
                queuedHighSet.remove(item.url)
                nextWork = (item.url, item.maxPixelSize, nil)
            } else if activeCount < maxPrefetchIO, !lowPriorityQueue.isEmpty {
                let item = lowPriorityQueue.removeFirst()
                queuedLowSet.remove(item.url)
                if item.generation != prefetchGeneration {
                    continue
                }
                nextWork = (item.url, item.maxPixelSize, item.generation)
            } else {
                nextWork = nil
            }

            guard let work = nextWork else { break }
            if inFlightSet.contains(work.url) {
                continue
            }

            inFlightSet.insert(work.url)
            activeCount += 1

            let url = work.url
            let maxPixelSize = work.maxPixelSize
            let generation = work.generation
            ioQueue.async { [weak self] in
                guard let self else { return }

                let image: NSImage?
                if let cached = self.cache.object(forKey: url as NSURL) {
                    image = cached
                } else if let generation, !self.shouldRunPrefetch(generation: generation, for: url) {
                    image = nil
                } else {
                    let loaded = PhotoImporter.loadFastPreviewThumbnail(from: url, maxPixelSize: maxPixelSize)
                    if let loaded {
                        self.cache.setObject(loaded, forKey: url as NSURL, cost: Self.byteCost(for: loaded))
                    }
                    image = loaded
                }

                self.finishWork(for: url, image: image)
            }
        }
    }

    private func shouldRunPrefetch(generation: UInt64, for url: URL) -> Bool {
        lock.lock()
        let shouldRun = (prefetchGeneration == generation) || !(inFlightWaiters[url]?.isEmpty ?? true)
        lock.unlock()
        return shouldRun
    }

    private func finishWork(for url: URL, image: NSImage?) {
        lock.lock()
        activeCount = max(0, activeCount - 1)
        inFlightSet.remove(url)

        var continuations: [CheckedContinuation<NSImage?, Never>] = []
        if let waiters = inFlightWaiters.removeValue(forKey: url) {
            continuations.reserveCapacity(waiters.count)
            for entry in waiters where !entry.box.isFinished {
                entry.box.isFinished = true
                if let cont = entry.box.continuation {
                    entry.box.continuation = nil
                    continuations.append(cont)
                }
            }
        }

        drainLocked()
        lock.unlock()

        for cont in continuations {
            cont.resume(returning: image)
        }
    }

    private static func byteCost(for image: NSImage) -> Int {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return max(1, cg.bytesPerRow * cg.height)
        }
        return max(1, Int(image.size.width * image.size.height) * 4)
    }
}

struct ImportSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var viewModel: LibraryViewModel

    @State private var skipExisting: Bool = true
    @State private var hideExisting: Bool = false
    @State private var autoApplyAppleStyle: Bool = true
    @State private var autoApplyGeometry: Bool = true
    @AppStorage("VividStudio.importLinkInPlace") private var linkInPlace: Bool = false
    @State private var extensionFilter: ImportExtensionFilter = .cr3Only
    @State private var lastClickedVisiblePos: Int? = nil

    private let columns = [
        GridItem(.adaptive(minimum: 112, maximum: 122), spacing: 8)
    ]

    private var visibleIndices: [Int] {
        viewModel.importCandidates.indices.filter { idx in
            if hideExisting && viewModel.importCandidates[idx].alreadyExists {
                return false
            }
            return true
        }
    }

    private var selectedCount: Int {
        viewModel.importCandidates.filter { $0.isSelected && !(skipExisting && $0.alreadyExists) }.count
    }

    private var estimatedImportTimeText: String? {
        let selected = viewModel.importCandidates.filter { $0.isSelected && !(skipExisting && $0.alreadyExists) }
        guard !selected.isEmpty else { return nil }
        let totalMB = Double(selected.reduce(UInt64(0)) { $0 + $1.fileSize }) / (1024.0 * 1024.0)
        // Link mode skips file copy (only EXIF + thumbnail); copy mode estimates ~120 MB/s + per-file overhead.
        let seconds: Int
        if linkInPlace {
            seconds = max(1, Int((Double(selected.count) * 0.12).rounded()))
        } else {
            seconds = max(1, Int((totalMB / 120.0 + Double(selected.count) * 0.18).rounded()))
        }
        if seconds < 60 {
            return "預估匯入時間：約 \(seconds) 秒"
        }
        let mins = seconds / 60
        let secs = seconds % 60
        return secs > 0 ? "預估匯入時間：約 \(mins) 分 \(secs) 秒" : "預估匯入時間：約 \(mins) 分"
    }

    private var newCount: Int {
        viewModel.importCandidates.filter { !$0.alreadyExists }.count
    }

    private var existingCount: Int {
        viewModel.importCandidates.filter { $0.alreadyExists }.count
    }

    private var thumbnailMatchCount: Int {
        viewModel.importCandidates.filter { $0.duplicateMatch == .thumbnailPerceptual }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("選擇要匯入的照片")
                            .font(.title3.bold())
                        Text("快速比對：Metadata + 縮圖")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    if let source = viewModel.importSourceURL {
                        let visualNote = thumbnailMatchCount > 0 ? "，含畫面相似 \(thumbnailMatchCount) 張" : ""
                        Text("來源：\(source.path)（共 \(viewModel.importCandidates.count) 張：新照片 \(newCount) 張，已存在 \(existingCount) 張\(visualNote)）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Picker("格式過濾", selection: $extensionFilter) {
                    ForEach(ImportExtensionFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 200)
                .disabled(viewModel.isScanningImport)

                Button("重新偵測") {
                    ImportThumbnailCache.shared.cancelPrefetch()
                    viewModel.rescanImport(extensionFilter: extensionFilter)
                }
                .controlSize(.small)
                .disabled(viewModel.isScanningImport || viewModel.importSourceURL == nil)
            }
            .padding(16)

            Divider()

            // Action Bar
            HStack(spacing: 12) {
                Toggle("略過資料夾內已存在的照片", isOn: $skipExisting)
                    .controlSize(.small)
                    .onChange(of: skipExisting) { _, newValue in
                        if newValue {
                            for idx in viewModel.importCandidates.indices where viewModel.importCandidates[idx].alreadyExists {
                                viewModel.importCandidates[idx].isSelected = false
                            }
                        }
                    }

                Toggle("隱藏已存在", isOn: $hideExisting)
                    .controlSize(.small)

                Toggle("匯入時自動套用 Apple 風格", isOn: $autoApplyAppleStyle)
                    .controlSize(.small)

                Toggle("自動空間校正", isOn: $autoApplyGeometry)
                    .controlSize(.small)

                Toggle("連結原檔（不複製，備份 photos.vs）", isOn: $linkInPlace)
                    .controlSize(.small)
                    .help("不複製原始照片，僅建立檔案連結；遮罩與修圖參數存於本機快取，閒置時自動備份迷你圖庫至原資料夾的 photos.vs")

                Spacer()

                Button("全選新照片") {
                    for idx in viewModel.importCandidates.indices {
                        viewModel.importCandidates[idx].isSelected = !viewModel.importCandidates[idx].alreadyExists
                    }
                }
                .controlSize(.small)

                Button("全選全部") {
                    for idx in viewModel.importCandidates.indices {
                        viewModel.importCandidates[idx].isSelected = true
                    }
                }
                .controlSize(.small)

                Button("全部取消") {
                    for idx in viewModel.importCandidates.indices {
                        viewModel.importCandidates[idx].isSelected = false
                    }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            // Content Grid
            if viewModel.isScanningImport {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在並行掃描照片（快速 Metadata 與縮圖畫面比對）...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.importCandidates.isEmpty {
                ContentUnavailableView(
                    "找不到支援的照片",
                    systemImage: "photo.badge.exclamationmark",
                    description: Text(extensionFilter == .cr3Only
                        ? "目前僅載入 .CR3 檔案，可切換上方「格式過濾」檢視所有 RAW 或全部支援格式"
                        : "支援 Canon CR3 / CR2 / DNG / JPG / HEIF / PNG / TIFF")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    let vis = visibleIndices
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(Array(vis.enumerated()), id: \.element) { pos, idx in
                            ImportCandidateCell(
                                candidate: $viewModel.importCandidates[idx],
                                skipExisting: skipExisting,
                                onSelectTap: { isShift in
                                    let current = viewModel.importCandidates[idx]
                                    if current.alreadyExists && skipExisting { return }
                                    if isShift, let anchor = lastClickedVisiblePos {
                                        let lo = min(anchor, pos)
                                        let hi = max(anchor, pos)
                                        let targetState = !current.isSelected
                                        for p in lo...hi where vis.indices.contains(p) {
                                            let targetIdx = vis[p]
                                            if !(viewModel.importCandidates[targetIdx].alreadyExists && skipExisting) {
                                                viewModel.importCandidates[targetIdx].isSelected = targetState
                                            }
                                        }
                                    } else {
                                        viewModel.importCandidates[idx].isSelected.toggle()
                                    }
                                    lastClickedVisiblePos = pos
                                }
                            )
                        }
                    }
                    .padding(14)
                }
            }

            Divider()

            // Footer
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(linkInPlace
                        ? "已勾選 \(selectedCount) 張準備連結（不複製原檔，參數與遮罩存本機快取並備份 photos.vs）"
                        : "已勾選 \(selectedCount) 張準備匯入至 ~/Pictures/VividStudio")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let etaText = estimatedImportTimeText {
                        Text(etaText)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(linkInPlace ? "連結匯入 (\(selectedCount))" : "匯入 (\(selectedCount))") {
                    viewModel.executeSelectedImport(
                        skipExisting: skipExisting,
                        autoApplyAppleStyle: autoApplyAppleStyle,
                        autoApplyGeometry: autoApplyGeometry,
                        linkInPlace: linkInPlace
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedCount == 0 || viewModel.isScanningImport)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(minWidth: 960, idealWidth: 1240, maxWidth: .infinity, minHeight: 640, idealHeight: 820, maxHeight: .infinity)
        .background(ResizableSheetWindowAccessor())
        .onAppear {
            if viewModel.importExtensionFilter != extensionFilter {
                ImportThumbnailCache.shared.cancelPrefetch()
                viewModel.rescanImport(extensionFilter: extensionFilter)
            } else if !viewModel.importCandidates.isEmpty {
                prefetchVisibleCandidates()
            }
        }
        .onDisappear {
            ImportThumbnailCache.shared.cancelPrefetch()
        }
        .onChange(of: extensionFilter) { _, newValue in
            ImportThumbnailCache.shared.cancelPrefetch()
            viewModel.rescanImport(extensionFilter: newValue)
        }
        .onChange(of: viewModel.isScanningImport) { _, isScanning in
            if isScanning {
                ImportThumbnailCache.shared.cancelPrefetch()
            } else if !viewModel.importCandidates.isEmpty {
                prefetchVisibleCandidates()
            }
        }
        .onChange(of: hideExisting) { _, _ in
            if !viewModel.isScanningImport && !viewModel.importCandidates.isEmpty {
                prefetchVisibleCandidates()
            }
        }
        .onChange(of: viewModel.importCandidates.count) { _, _ in
            if !viewModel.isScanningImport && !viewModel.importCandidates.isEmpty {
                prefetchVisibleCandidates()
            }
        }
    }

    private func prefetchVisibleCandidates() {
        let urls = visibleIndices.map { viewModel.importCandidates[$0].sourceURL }
        ImportThumbnailCache.shared.prefetchAll(urls: urls, maxPixelSize: ImportThumbnailCache.defaultMaxPixelSize)
    }
}

struct ImportCandidateCell: View {
    @Binding var candidate: ImportCandidate
    let skipExisting: Bool
    var onSelectTap: ((Bool) -> Void)? = nil

    @State private var thumbnail: NSImage?
    @State private var didLoadThumbnail: Bool = false

    var body: some View {
        let isDimmed = candidate.alreadyExists && skipExisting
        let displayThumbnail = thumbnail ?? ImportThumbnailCache.shared.cachedThumbnail(for: candidate.sourceURL)

        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let displayThumbnail {
                        Image(nsImage: displayThumbnail)
                            .resizable()
                            .scaledToFill()
                    } else if didLoadThumbnail {
                        Rectangle()
                            .fill(Color.gray.opacity(0.2))
                            .overlay {
                                Image(systemName: "photo")
                                    .foregroundStyle(.secondary)
                            }
                    } else {
                        Rectangle()
                            .fill(Color.gray.opacity(0.16))
                            .overlay {
                                Image(systemName: "photo")
                                    .foregroundStyle(.tertiary)
                            }
                    }
                }
                .frame(width: 112, height: 76)
                .clipped()
                .opacity(isDimmed ? 0.45 : 1.0)

                // Checkbox
                Image(systemName: candidate.isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(candidate.isSelected ? Color.accentColor : .white)
                    .shadow(radius: 2)
                    .padding(6)

                if candidate.alreadyExists {
                    let isIntraBatch = candidate.duplicateMatch == .intraBatchDuplicate
                    let isPerceptual = candidate.duplicateMatch == .thumbnailPerceptual
                    let badgeText = isIntraBatch ? "資料夾重複" : (isPerceptual ? "畫面重複" : "資料庫已存在")
                    let badgeColor: Color = isIntraBatch ? .blue : (isPerceptual ? .orange : .green)
                    let helpText = isIntraBatch
                        ? "同一匯入資料夾內有重複檔案（保留較大檔）"
                        : (isPerceptual ? "透過縮圖畫面比對偵測為資料庫重複照片" : "資料庫中已存在相同檔案")
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.85))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .help(helpText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(candidate.isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.fileName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text(candidate.targetRelativeDir)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            let isShift = NSEvent.modifierFlags.contains(.shift)
            if let onSelectTap {
                onSelectTap(isShift)
            } else if !(candidate.alreadyExists && skipExisting) {
                candidate.isSelected.toggle()
            }
        }
        .task(id: candidate.sourceURL) {
            let url = candidate.sourceURL
            if let cached = ImportThumbnailCache.shared.cachedThumbnail(for: url) {
                if self.thumbnail !== cached {
                    self.thumbnail = cached
                }
                if !self.didLoadThumbnail {
                    self.didLoadThumbnail = true
                }
                return
            }
            if self.thumbnail != nil {
                self.thumbnail = nil
            }
            if self.didLoadThumbnail {
                self.didLoadThumbnail = false
            }
            let img = await ImportThumbnailCache.shared.thumbnail(
                for: url,
                maxPixelSize: ImportThumbnailCache.defaultMaxPixelSize
            )
            guard !Task.isCancelled else { return }
            self.thumbnail = img
            self.didLoadThumbnail = true
        }
    }
}

/// Enables native macOS window resizing on SwiftUI `.sheet` presentations.
struct ResizableSheetWindowAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                window.styleMask.insert(.resizable)
                window.minSize = NSSize(width: 880, height: 600)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window {
                window.styleMask.insert(.resizable)
            }
        }
    }
}
