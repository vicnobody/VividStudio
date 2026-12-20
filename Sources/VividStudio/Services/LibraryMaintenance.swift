import Foundation

public struct LibraryCleanupReport: Sendable, Equatable {
    public let removedFiles: Int
    public let reclaimedBytes: UInt64
    public let totalCacheBytes: UInt64

    public init(removedFiles: Int, reclaimedBytes: UInt64, totalCacheBytes: UInt64) {
        self.removedFiles = removedFiles
        self.reclaimedBytes = reclaimedBytes
        self.totalCacheBytes = totalCacheBytes
    }
}

public struct LibraryReconciliationReport: Sendable, Equatable {
    public let addedFromDisk: Int
    public let removedMissingFromDisk: Int
    public let diskFileCount: Int
    public let catalogCount: Int

    public init(addedFromDisk: Int, removedMissingFromDisk: Int, diskFileCount: Int, catalogCount: Int) {
        self.addedFromDisk = addedFromDisk
        self.removedMissingFromDisk = removedMissingFromDisk
        self.diskFileCount = diskFileCount
        self.catalogCount = catalogCount
    }

    public var didChange: Bool {
        addedFromDisk > 0 || removedMissingFromDisk > 0
    }
}

public struct DuplicateGroup: Identifiable, Sendable {
    public var id: UUID { kept.id }
    public let kept: PhotoAsset
    public let keptFileSize: Int64
    public let duplicates: [(asset: PhotoAsset, fileSize: Int64, reason: String)]

    public init(
        kept: PhotoAsset,
        keptFileSize: Int64,
        duplicates: [(asset: PhotoAsset, fileSize: Int64, reason: String)]
    ) {
        self.kept = kept
        self.keptFileSize = keptFileSize
        self.duplicates = duplicates
    }
}

public struct DuplicateScanReport: Sendable {
    public let groups: [DuplicateGroup]
    public let totalScanned: Int

    public init(groups: [DuplicateGroup], totalScanned: Int) {
        self.groups = groups
        self.totalScanned = totalScanned
    }

    public var duplicateCount: Int {
        groups.reduce(0) { $0 + $1.duplicates.count }
    }

    public var reclaimableBytes: Int64 {
        groups.reduce(0) { total, group in
            total + group.duplicates.reduce(Int64(0)) { $0 + $1.fileSize }
        }
    }

    public var isEmpty: Bool {
        groups.isEmpty
    }
}

public enum LibraryMaintenance {
    public static var maxCacheBytes: Int64 {
        ImagePipeline.maxCacheBytes
    }
    /// Scans the catalog for duplicate photos:
    /// 1) `_1`/`_2` suffix stripped base filename matches on the same date (e.g. `IMG_0001.JPG` & `IMG_0001_1.JPG`)
    /// 2) Same `(captureDate ±1s, fileSize)`
    /// 3) Visually identical thumbnail `dHash` (Hamming distance <= 6)
    /// For each duplicate group, keeps the largest file (tie-breaking by non-`_N` filename, then higher rating).
    public static func scanLibraryDuplicates(in catalog: CatalogStore) async -> DuplicateScanReport {
        let photos = ((try? await catalog.loadAllPhotos()) ?? []).filter { !$0.isTrashed }
        guard photos.count > 1 else {
            return DuplicateScanReport(groups: [], totalScanned: photos.count)
        }
        let fingerprints = (try? await catalog.loadFingerprints()) ?? []
        let libraryRoot = catalog.libraryRoot
        let thumbsDir = catalog.thumbnailsDirectory

        return await Task.detached(priority: .userInitiated) {
            let fpByID = Dictionary(uniqueKeysWithValues: fingerprints.map { ($0.id, $0) })
            let dayFormatter = DateFormatter()
            dayFormatter.dateFormat = "yyyy-MM-dd"
            dayFormatter.locale = Locale(identifier: "en_US_POSIX")

            struct ScanEntry {
                let asset: PhotoAsset
                let fileSize: Int64
                let lowercasedFileName: String
                let baseNameKey: String
                let hasDuplicateSuffix: Bool
                let captureDay: String
                let captureSecond: Int64
                let dHash: UInt64?
            }

            var entries: [ScanEntry] = []
            entries.reserveCapacity(photos.count)

            for asset in photos {
                let fileURL = libraryRoot.appendingPathComponent(asset.relativePath)
                let fp = fpByID[asset.id]

                let diskSize = Int64(clamping: fileSize(at: fileURL))
                let resolvedSize: Int64
                if diskSize > 0 {
                    resolvedSize = diskSize
                } else if let fpSize = fp?.fileSize, fpSize > 0 {
                    resolvedSize = Int64(clamping: fpSize)
                } else {
                    resolvedSize = 0
                }

                let resolvedDHash: UInt64?
                if let persisted = fp?.thumbDHash {
                    resolvedDHash = persisted
                } else {
                    let thumbURL = thumbsDir.appendingPathComponent("\(asset.id.uuidString).jpg")
                    if FileManager.default.fileExists(atPath: thumbURL.path),
                       let h = PhotoImporter.computeThumbnailDHash(from: thumbURL) {
                        resolvedDHash = h
                    } else if FileManager.default.fileExists(atPath: fileURL.path) {
                        resolvedDHash = PhotoImporter.computeThumbnailDHash(from: fileURL)
                    } else {
                        resolvedDHash = nil
                    }
                }

                let stripped = stripDuplicateSuffix(from: asset.fileName)
                let captureDay = dayFormatter.string(from: asset.captureDate)
                let captureSec = Int64(asset.captureDate.timeIntervalSince1970.rounded())

                entries.append(ScanEntry(
                    asset: asset,
                    fileSize: resolvedSize,
                    lowercasedFileName: asset.fileName.lowercased(),
                    baseNameKey: stripped.baseKey,
                    hasDuplicateSuffix: stripped.hasSuffix,
                    captureDay: captureDay,
                    captureSecond: captureSec,
                    dHash: resolvedDHash
                ))
            }

            let count = entries.count
            var parent = Array(0..<count)
            func find(_ x: Int) -> Int {
                var cur = x
                while parent[cur] != cur {
                    parent[cur] = parent[parent[cur]]
                    cur = parent[cur]
                }
                return cur
            }
            func union(_ a: Int, _ b: Int) {
                let ra = find(a)
                let rb = find(b)
                if ra != rb {
                    parent[rb] = ra
                }
            }

            // 1) Base filename (stripping _1/_2 suffix) on same date
            struct BaseNameDayKey: Hashable {
                let baseNameKey: String
                let captureDay: String
            }
            var byBaseNameDay: [BaseNameDayKey: [Int]] = [:]
            for idx in 0..<count {
                let key = BaseNameDayKey(baseNameKey: entries[idx].baseNameKey, captureDay: entries[idx].captureDay)
                byBaseNameDay[key, default: []].append(idx)
            }
            for indices in byBaseNameDay.values where indices.count > 1 {
                for iPos in 0..<indices.count {
                    let i = indices[iPos]
                    for jPos in (iPos + 1)..<indices.count {
                        let j = indices[jPos]
                        let a = entries[i]
                        let b = entries[j]
                        let closeInTime = abs(a.asset.captureDate.timeIntervalSince(b.asset.captureDate)) <= 1.0
                        let exactSameName = (a.lowercasedFileName == b.lowercasedFileName)
                        let oneSuffixedMatchingOriginal =
                            (a.hasDuplicateSuffix && !b.hasDuplicateSuffix && a.baseNameKey == b.lowercasedFileName) ||
                            (b.hasDuplicateSuffix && !a.hasDuplicateSuffix && b.baseNameKey == a.lowercasedFileName)
                        let bothSuffixedCloseInTime = a.hasDuplicateSuffix && b.hasDuplicateSuffix && closeInTime
                        if exactSameName || oneSuffixedMatchingOriginal || bothSuffixedCloseInTime {
                            union(i, j)
                        }
                    }
                }
            }

            // 2) Same (captureDate ±1s, fileSize)
            struct DateSizeKey: Hashable {
                let captureSecond: Int64
                let fileSize: Int64
            }
            var byDateSize: [DateSizeKey: [Int]] = [:]
            for idx in 0..<count {
                let e = entries[idx]
                guard e.fileSize > 0 else { continue }
                for delta: Int64 in -1...1 {
                    let key = DateSizeKey(captureSecond: e.captureSecond + delta, fileSize: e.fileSize)
                    if let existing = byDateSize[key] {
                        for other in existing {
                            if abs(e.asset.captureDate.timeIntervalSince(entries[other].asset.captureDate)) <= 1.0 {
                                union(idx, other)
                            }
                        }
                    }
                }
                byDateSize[DateSizeKey(captureSecond: e.captureSecond, fileSize: e.fileSize), default: []].append(idx)
            }

            // 3) Visually identical thumbnail dHash (<= 3), avoiding false positives across burst shots
            var hashEntries: [(index: Int, hash: UInt64)] = []
            hashEntries.reserveCapacity(count)
            for idx in 0..<count {
                if let h = entries[idx].dHash {
                    hashEntries.append((idx, h))
                }
            }
            let threshold = min(3, PhotoImporter.maxDHashHammingDistance)
            if hashEntries.count > 1 {
                for iPos in 0..<hashEntries.count {
                    let (idxA, hashA) = hashEntries[iPos]
                    for jPos in (iPos + 1)..<hashEntries.count {
                        let (idxB, hashB) = hashEntries[jPos]
                        guard find(idxA) != find(idxB) else { continue }
                        let dist = PhotoImporter.hammingDistance(hashA, hashB)
                        guard dist <= threshold else { continue }

                        let eA = entries[idxA]
                        let eB = entries[idxB]
                        let sameBaseName = (eA.baseNameKey == eB.baseNameKey)
                        let sameSize = (eA.fileSize > 0 && eA.fileSize == eB.fileSize)
                        let sameCameraSameDay = (eA.asset.cameraModel != nil && eA.asset.cameraModel == eB.asset.cameraModel && eA.captureDay == eB.captureDay)
                        // Different filename stem + different file size on the same camera & day with non-identical hash (> 1)
                        // is a burst/similar frame (e.g. VIC_4688 vs VIC_4689), not a duplicate file.
                        if !sameBaseName && !sameSize && sameCameraSameDay && dist > 1 {
                            continue
                        }
                        union(idxA, idxB)
                    }
                }
            }

            var components: [Int: [Int]] = [:]
            for idx in 0..<count {
                components[find(idx), default: []].append(idx)
            }

            var groups: [DuplicateGroup] = []
            for component in components.values where component.count > 1 {
                // Pick largest fileSize; tie-break by non-_N filename, then higher rating, then earlier importDate
                let bestIdx = component.max { lhs, rhs in
                    let a = entries[lhs]
                    let b = entries[rhs]
                    if a.fileSize != b.fileSize {
                        return a.fileSize < b.fileSize
                    }
                    if a.hasDuplicateSuffix != b.hasDuplicateSuffix {
                        return a.hasDuplicateSuffix && !b.hasDuplicateSuffix
                    }
                    if a.asset.rating != b.asset.rating {
                        return a.asset.rating < b.asset.rating
                    }
                    if a.asset.importDate != b.asset.importDate {
                        return a.asset.importDate > b.asset.importDate
                    }
                    return a.asset.fileName > b.asset.fileName
                }!

                let keeper = entries[bestIdx]
                var duplicates: [(asset: PhotoAsset, fileSize: Int64, reason: String)] = []
                for idx in component where idx != bestIdx {
                    let dup = entries[idx]
                    let reason: String
                    if dup.baseNameKey == keeper.baseNameKey && dup.hasDuplicateSuffix {
                        reason = "重複副本檔名（保留較大原檔）"
                    } else if dup.baseNameKey == keeper.baseNameKey {
                        reason = "同日重複檔名（保留較大檔）"
                    } else if dup.fileSize > 0 && dup.fileSize == keeper.fileSize &&
                              abs(dup.asset.captureDate.timeIntervalSince(keeper.asset.captureDate)) <= 1.0 {
                        reason = "拍攝時間與檔案大小相同"
                    } else if let ha = dup.dHash, let hb = keeper.dHash,
                              PhotoImporter.hammingDistance(ha, hb) <= threshold {
                        reason = "畫面內容重複（縮圖比對）"
                    } else {
                        reason = "重複照片（保留較大檔）"
                    }
                    duplicates.append((asset: dup.asset, fileSize: dup.fileSize, reason: reason))
                }

                duplicates.sort { $0.asset.fileName < $1.asset.fileName }
                groups.append(DuplicateGroup(
                    kept: keeper.asset,
                    keptFileSize: keeper.fileSize,
                    duplicates: duplicates
                ))
            }

            groups.sort {
                if $0.kept.captureDate != $1.kept.captureDate {
                    return $0.kept.captureDate < $1.kept.captureDate
                }
                return $0.kept.fileName < $1.kept.fileName
            }

            return DuplicateScanReport(groups: groups, totalScanned: count)
        }.value
    }

    /// Safely moves redundant duplicate photo files to Trash (falling back to removeItem only if Trash
    /// fails in temporary/unsupported directories), deletes them from the catalog, and cleans up orphaned artifacts.
    public static func resolveDuplicates(
        _ report: DuplicateScanReport,
        in catalog: CatalogStore
    ) async -> (removedCount: Int, reclaimedBytes: Int64) {
        var removedCount = 0
        var reclaimedBytes: Int64 = 0

        for group in report.groups {
            for dup in group.duplicates {
                let fileURL = await catalog.fileURL(for: dup.asset)
                let actualSize = Int64(clamping: fileSize(at: fileURL))
                let effectiveSize = actualSize > 0 ? actualSize : dup.fileSize

                if FileManager.default.fileExists(atPath: fileURL.path) {
                    do {
                        try FileManager.default.trashItem(at: fileURL, resultingItemURL: nil)
                    } catch {
                        try? FileManager.default.removeItem(at: fileURL)
                    }
                }

                try? await catalog.deletePhoto(id: dup.asset.id)
                removedCount += 1
                reclaimedBytes += effectiveSize
            }
        }

        _ = await cleanupOrphanedArtifacts(in: catalog)
        return (removedCount, reclaimedBytes)
    }

    /// Strips trailing `_1`, `_2`, ... duplicate suffixes (1-3 digits, no leading zero, matching
    /// `uniqueDestinationURL`) from a filename stem so Canon camera numbers like `IMG_0001.JPG` are preserved.
    internal static func stripDuplicateSuffix(from fileName: String) -> (baseKey: String, hasSuffix: Bool) {
        let url = URL(fileURLWithPath: fileName)
        let ext = url.pathExtension.lowercased()
        let stem = url.deletingPathExtension().lastPathComponent
        let lowerStem = stem.lowercased()

        if let underscoreIdx = lowerStem.lastIndex(of: "_"),
           underscoreIdx > lowerStem.startIndex {
            let suffixStart = lowerStem.index(after: underscoreIdx)
            let suffix = lowerStem[suffixStart...]
            if (1...3).contains(suffix.count),
               suffix.first != "0",
               suffix.allSatisfy({ $0.isASCII && $0.isNumber }) {
                let baseStem = String(lowerStem[..<underscoreIdx])
                let key = ext.isEmpty ? baseStem : "\(baseStem).\(ext)"
                return (key, true)
            }
        }

        let key = ext.isEmpty ? lowerStem : "\(lowerStem).\(ext)"
        return (key, false)
    }

    /// Removes orphaned thumbnail/proxy/metadata/mask files whose UUID or mask reference is no longer in `catalog`,
    /// clears stale files in `.r5studio/temp`, and returns the reclaimed + remaining cache bytes.
    /// Trashed assets remain in `photos` (preserving their thumbnails, proxies, masks, and metadata for restore)
    /// until `CatalogStore.permanentlyDeletePhotos(ids:)` removes them, after which this cleanup reclaims their artifacts.
    public static func cleanupOrphanedArtifacts(in catalog: CatalogStore) async -> LibraryCleanupReport {
        let validIDs = (try? await catalog.allPhotoIDs()) ?? []
        let referencedMaskFileNames: Set<String>?
        if let photos = try? await catalog.loadAllPhotos() {
            referencedMaskFileNames = Set(photos.flatMap { $0.edits.maskLayers.map(\.maskFileName) })
        } else {
            referencedMaskFileNames = nil
        }
        let thumbsDir = catalog.thumbnailsDirectory
        let proxiesDir = catalog.proxiesDirectory
        let metadataDir = catalog.metadataDirectory
        let tempDir = catalog.tempDirectory
        let masksDir = VisionMaskService.masksDirectory(for: catalog.libraryRoot)

        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var removedFiles = 0
            var reclaimedBytes: UInt64 = 0

            for dir in [thumbsDir, proxiesDir, metadataDir] {
                guard let items = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                for fileURL in items {
                    let stem = fileURL.deletingPathExtension().lastPathComponent
                    if let uuid = extractLeadingUUID(from: stem), !validIDs.contains(uuid) {
                        let size = fileSize(at: fileURL)
                        if (try? fm.removeItem(at: fileURL)) != nil {
                            removedFiles += 1
                            reclaimedBytes += size
                        }
                    }
                }
            }

            if let referencedMasks = referencedMaskFileNames,
               let maskItems = try? fm.contentsOfDirectory(
                   at: masksDir,
                   includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                   options: [.skipsHiddenFiles]
               ) {
                for fileURL in maskItems {
                    let fileName = fileURL.lastPathComponent
                    if !referencedMasks.contains(fileName) {
                        let size = fileSize(at: fileURL)
                        if (try? fm.removeItem(at: fileURL)) != nil {
                            removedFiles += 1
                            reclaimedBytes += size
                            VisionMaskService.invalidateCachedMask(fileName: fileName, in: masksDir)
                        }
                    }
                }
            }

            if let tempItems = try? fm.contentsOfDirectory(
                at: tempDir,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: []
            ) {
                for itemURL in tempItems {
                    let size = directoryOrFileSize(at: itemURL, fm: fm)
                    if (try? fm.removeItem(at: itemURL)) != nil {
                        removedFiles += 1
                        reclaimedBytes += size
                    }
                }
            }

            let budgetEviction = evictProxiesOverBudget(
                proxiesDir: proxiesDir,
                thumbsDir: thumbsDir,
                masksDir: masksDir,
                maxBytes: maxCacheBytes,
                fm: fm
            )
            removedFiles += budgetEviction.removedFiles
            reclaimedBytes += budgetEviction.reclaimedBytes

            let totalCacheBytes = [thumbsDir, proxiesDir, metadataDir, tempDir, masksDir]
                .reduce(UInt64(0)) { $0 + directoryOrFileSize(at: $1, fm: fm) }

            return LibraryCleanupReport(
                removedFiles: removedFiles,
                reclaimedBytes: reclaimedBytes,
                totalCacheBytes: totalCacheBytes
            )
        }.value
    }

    /// Enforces the disk cache budget across `.r5studio/proxies`, `.r5studio/thumbnails`, and `.r5studio/masks`.
    /// When total size exceeds `maxBytes`, evicts the least-recently-accessed proxy files down to 85% of `maxBytes`.
    public static func enforceCacheBudget(
        in catalog: CatalogStore,
        maxBytes: Int64 = LibraryMaintenance.maxCacheBytes
    ) async -> LibraryCleanupReport {
        let thumbsDir = catalog.thumbnailsDirectory
        let proxiesDir = catalog.proxiesDirectory
        let metadataDir = catalog.metadataDirectory
        let tempDir = catalog.tempDirectory
        let masksDir = VisionMaskService.masksDirectory(for: catalog.libraryRoot)

        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let eviction = evictProxiesOverBudget(
                proxiesDir: proxiesDir,
                thumbsDir: thumbsDir,
                masksDir: masksDir,
                maxBytes: maxBytes,
                fm: fm
            )
            let totalCacheBytes = [thumbsDir, proxiesDir, metadataDir, tempDir, masksDir]
                .reduce(UInt64(0)) { $0 + directoryOrFileSize(at: $1, fm: fm) }
            return LibraryCleanupReport(
                removedFiles: eviction.removedFiles,
                reclaimedBytes: eviction.reclaimedBytes,
                totalCacheBytes: totalCacheBytes
            )
        }.value
    }

    private static func evictProxiesOverBudget(
        proxiesDir: URL,
        thumbsDir: URL,
        masksDir: URL,
        maxBytes: Int64,
        fm: FileManager
    ) -> (removedFiles: Int, reclaimedBytes: UInt64) {
        let clampedLimit = UInt64(max(0, maxBytes))
        var trackedTotal = [proxiesDir, thumbsDir, masksDir]
            .reduce(UInt64(0)) { $0 + directoryOrFileSize(at: $1, fm: fm) }

        guard trackedTotal > clampedLimit else {
            return (0, 0)
        }

        let targetBytes = UInt64(Double(clampedLimit) * 0.85)
        guard let proxyItems = try? fm.contentsOfDirectory(
            at: proxiesDir,
            includingPropertiesForKeys: [
                .fileSizeKey,
                .isRegularFileKey,
                .contentAccessDateKey,
                .contentModificationDateKey
            ],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }

        struct ProxyEntry {
            let url: URL
            let size: UInt64
            let lastUsed: Date
        }

        var entries: [ProxyEntry] = []
        entries.reserveCapacity(proxyItems.count)
        for url in proxyItems {
            let vals = try? url.resourceValues(forKeys: [
                .fileSizeKey,
                .isRegularFileKey,
                .contentAccessDateKey,
                .contentModificationDateKey
            ])
            guard vals?.isRegularFile == true else { continue }
            let size = UInt64(max(0, vals?.fileSize ?? 0))
            let accessDate = vals?.contentAccessDate ?? .distantPast
            let modDate = vals?.contentModificationDate ?? .distantPast
            let lastUsed = max(accessDate, modDate)
            entries.append(ProxyEntry(url: url, size: size, lastUsed: lastUsed))
        }

        entries.sort { $0.lastUsed < $1.lastUsed }

        var removedFiles = 0
        var reclaimedBytes: UInt64 = 0
        for entry in entries {
            if trackedTotal <= targetBytes { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                removedFiles += 1
                reclaimedBytes += entry.size
                trackedTotal = trackedTotal > entry.size ? (trackedTotal - entry.size) : 0
            }
        }

        return (removedFiles, reclaimedBytes)
    }

    public static func totalCacheSize(in catalog: CatalogStore) async -> UInt64 {
        let dirs = [
            catalog.thumbnailsDirectory,
            catalog.proxiesDirectory,
            catalog.metadataDirectory,
            catalog.tempDirectory,
            VisionMaskService.masksDirectory(for: catalog.libraryRoot)
        ]
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            return dirs.reduce(UInt64(0)) { $0 + directoryOrFileSize(at: $1, fm: fm) }
        }.value
    }

    /// Reconciles image files in `libraryRoot` (e.g. `YYYY/YYYY-MM-DD/*`, skipping `.r5studio`)
    /// with `CatalogStore`, registering any untracked disk files (such as partial/interrupted imports)
    /// and pruning stale non-trashed catalog rows whose source files are missing on disk.
    public static func reconcileLibraryWithDisk(in catalog: CatalogStore) async -> LibraryReconciliationReport {
        let libraryRoot = catalog.libraryRoot
        let existingPhotos = (try? await catalog.loadAllPhotos()) ?? []
        let thumbsDir = catalog.thumbnailsDirectory

        let scanResult = await Task.detached(priority: .utility) {
            scanDiskReconciliation(
                libraryRoot: libraryRoot,
                thumbsDir: thumbsDir,
                existingPhotos: existingPhotos
            )
        }.value

        for (asset, fSize, dHash) in scanResult.newEntries {
            try? await catalog.upsertPhoto(asset, fileSize: fSize, thumbDHash: dHash)
        }

        var removedCount = 0
        for asset in existingPhotos where !asset.isTrashed && !asset.isLinked {
            if scanResult.diskFilesByRelPath[asset.relativePath] == nil {
                try? await catalog.deletePhoto(id: asset.id)
                removedCount += 1
            }
        }

        let addedCount = scanResult.newEntries.count
        let finalCount = existingPhotos.count + addedCount - removedCount
        return LibraryReconciliationReport(
            addedFromDisk: addedCount,
            removedMissingFromDisk: removedCount,
            diskFileCount: scanResult.diskFilesByRelPath.count,
            catalogCount: finalCount
        )
    }

    private static func scanDiskReconciliation(
        libraryRoot: URL,
        thumbsDir: URL,
        existingPhotos: [PhotoAsset]
    ) -> (diskFilesByRelPath: [String: URL], newEntries: [(PhotoAsset, UInt64?, UInt64?)]) {
        let fm = FileManager.default
        let rootStdPath = libraryRoot.standardizedFileURL.path
        let rootPrefix = rootStdPath.hasSuffix("/") ? rootStdPath : rootStdPath + "/"
        let r5DirPath = libraryRoot.appendingPathComponent(".r5studio", isDirectory: true).standardizedFileURL.path

        var diskFilesByRelPath: [String: URL] = [:]
        if let enumerator = fm.enumerator(
            at: libraryRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                let stdPath = fileURL.standardizedFileURL.path
                if stdPath == r5DirPath || stdPath.hasPrefix(r5DirPath + "/") || fileURL.lastPathComponent.lowercased() == MiniLibraryStore.folderName {
                    enumerator.skipDescendants()
                    continue
                }
                let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard vals?.isRegularFile == true, vals?.isSymbolicLink != true else { continue }
                let ext = fileURL.pathExtension.lowercased()
                guard PhotoImporter.supportedExtensions.contains(ext) else { continue }
                if stdPath.hasPrefix(rootPrefix) {
                    let relPath = String(stdPath.dropFirst(rootPrefix.count))
                    diskFilesByRelPath[relPath] = fileURL
                }
            }
        }

        let catalogByRelPath = Dictionary(uniqueKeysWithValues: existingPhotos.map { ($0.relativePath, $0) })
        var newEntries: [(PhotoAsset, UInt64?, UInt64?)] = []

        for (relPath, fileURL) in diskFilesByRelPath where catalogByRelPath[relPath] == nil {
            let meta = PhotoImporter.extractMetadata(from: fileURL)
            let asset = PhotoAsset(
                relativePath: relPath,
                fileName: fileURL.lastPathComponent,
                captureDate: meta.captureDate,
                cameraModel: meta.cameraModel,
                lensModel: meta.lensModel,
                iso: meta.iso,
                shutterSpeed: meta.shutterSpeed,
                aperture: meta.aperture,
                focalLength: meta.focalLength,
                width: meta.width,
                height: meta.height
            )
            let thumbURL = thumbsDir.appendingPathComponent("\(asset.id.uuidString).jpg")
            PhotoImporter.generateThumbnail(from: fileURL, to: thumbURL, maxPixelSize: 480)
            let fSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { UInt64(max(0, $0)) }
            let dHash = (fm.fileExists(atPath: thumbURL.path) ? PhotoImporter.computeThumbnailDHash(from: thumbURL) : nil)
                ?? PhotoImporter.computeThumbnailDHash(from: fileURL)
            newEntries.append((asset, fSize, dHash))
        }
        return (diskFilesByRelPath, newEntries)
    }

    private static func extractLeadingUUID(from stem: String) -> UUID? {
        if let exact = UUID(uuidString: stem) {
            return exact
        }
        if stem.count > 36 {
            let prefix = String(stem.prefix(36))
            if let uuid = UUID(uuidString: prefix) {
                return uuid
            }
        }
        if let firstPart = stem.split(separator: "_").first,
           let uuid = UUID(uuidString: String(firstPart)) {
            return uuid
        }
        return nil
    }

    private static func fileSize(at url: URL) -> UInt64 {
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard vals?.isRegularFile == true else { return 0 }
        return UInt64(max(0, vals?.fileSize ?? 0))
    }

    private static func directoryOrFileSize(at url: URL, fm: FileManager) -> UInt64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return fileSize(at: url)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            total += fileSize(at: fileURL)
        }
        return total
    }
}
