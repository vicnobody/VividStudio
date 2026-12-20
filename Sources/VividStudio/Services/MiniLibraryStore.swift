import Foundation

/// Portable per-folder mini-library (`<sourceFolder>/photos.vs/`).
/// Stores a lightweight backup of edits, ratings, captions, local masks (`masks/`), and generative healing
/// patches (`patches/`) directly inside the source folder so linked folders remain self-contained and portable
/// across Macs or re-imports while active editing runs at full speed from local SSD cache.
public final class MiniLibraryStore: @unchecked Sendable {
    public static let shared = MiniLibraryStore()
    public static let folderName = "photos.vs"
    public static let manifestFileName = "manifest.json"

    public struct Entry: Codable, Equatable, Sendable {
        public let fileName: String
        public var rating: Int
        public var caption: String
        public var edits: EditParameters
        public var maskFileNames: [String]
        public var flux2PatchKeys: [String]
        public var qwenPatchKeys: [String]
        public var updatedAt: Date

        public init(
            fileName: String,
            rating: Int,
            caption: String,
            edits: EditParameters,
            maskFileNames: [String],
            flux2PatchKeys: [String],
            qwenPatchKeys: [String],
            updatedAt: Date = Date()
        ) {
            self.fileName = fileName
            self.rating = rating
            self.caption = caption
            self.edits = edits
            self.maskFileNames = maskFileNames
            self.flux2PatchKeys = flux2PatchKeys
            self.qwenPatchKeys = qwenPatchKeys
            self.updatedAt = updatedAt
        }
    }

    public struct Manifest: Codable, Equatable, Sendable {
        public let format: String
        public let version: Int
        public var updatedAt: Date
        public var entries: [Entry]

        public init(
            format: String = "VividStudio.MiniLibrary",
            version: Int = 1,
            updatedAt: Date = Date(),
            entries: [Entry]
        ) {
            self.format = format
            self.version = version
            self.updatedAt = updatedAt
            self.entries = entries
        }
    }

    public struct BackupSummary: Sendable {
        public let folderURL: URL
        public let miniLibraryURL: URL
        public let backedUpPhotos: Int
        public let copiedMasks: Int
        public let copiedPatches: Int
    }

    public struct RestoredEntry: Sendable {
        public let rating: Int
        public let caption: String
        public let edits: EditParameters
        public let restoredMasks: Int
        public let restoredPatches: Int
    }

    private let ioQueue = DispatchQueue(label: "com.vividstudio.minilibrary.io", qos: .utility)

    private init() {}

    public static func miniLibraryURL(in folderURL: URL) -> URL {
        folderURL.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Synchronously backs up all linked assets belonging to `folderURL` into `<folderURL>/photos.vs/`.
    /// Safe on read-only / disconnected volumes (returns nil without throwing).
    @discardableResult
    public func backupFolderSync(
        _ folderURL: URL,
        assets: [PhotoAsset],
        localMasksDirectory: URL?
    ) -> BackupSummary? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir),
              isDir.boolValue,
              fm.isWritableFile(atPath: folderURL.path) else {
            return nil
        }

        let matching = assets.filter { !$0.isTrashed }
        guard !matching.isEmpty else { return nil }

        let miniDir = Self.miniLibraryURL(in: folderURL)
        let masksOutDir = miniDir.appendingPathComponent("masks", isDirectory: true)
        let patchesOutDir = miniDir.appendingPathComponent("patches", isDirectory: true)
        do {
            try fm.createDirectory(at: miniDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        var entries: [Entry] = []
        entries.reserveCapacity(matching.count)
        var copiedMasks = 0
        var copiedPatches = 0

        let fluxCacheDir = Flux2InpaintingEngine.diskPatchCacheFolder
        let qwenCacheDir = QwenImageInpaintingEngine.diskPatchCacheFolder

        for asset in matching {
            let maskNames = Array(Set(asset.edits.maskLayers.map(\.maskFileName))).sorted()
            var fluxKeys: [String] = []
            var qwenKeys: [String] = []
            for stroke in asset.edits.healingStrokes {
                if stroke.mode == .flux2Generative {
                    fluxKeys.append(Flux2InpaintingEngine.cacheKeyString(for: stroke))
                } else if stroke.mode == .qwenGenerative {
                    qwenKeys.append(QwenImageInpaintingEngine.cacheKeyString(for: stroke))
                }
            }

            if let localMasksDirectory, !maskNames.isEmpty {
                try? fm.createDirectory(at: masksOutDir, withIntermediateDirectories: true)
                for mName in maskNames {
                    let src = localMasksDirectory.appendingPathComponent(mName)
                    let dst = masksOutDir.appendingPathComponent(mName)
                    if fm.fileExists(atPath: src.path), copyIfNewer(from: src, to: dst, fm: fm) {
                        copiedMasks += 1
                    }
                }
            }

            if !fluxKeys.isEmpty || !qwenKeys.isEmpty {
                try? fm.createDirectory(at: patchesOutDir, withIntermediateDirectories: true)
                for key in fluxKeys {
                    if copyPatchPair(key: key, from: fluxCacheDir, to: patchesOutDir, fm: fm) {
                        copiedPatches += 1
                    }
                }
                for key in qwenKeys {
                    if copyPatchPair(key: key, from: qwenCacheDir, to: patchesOutDir, fm: fm) {
                        copiedPatches += 1
                    }
                }
            }

            entries.append(Entry(
                fileName: asset.fileName,
                rating: asset.rating,
                caption: asset.caption,
                edits: asset.edits,
                maskFileNames: maskNames,
                flux2PatchKeys: fluxKeys,
                qwenPatchKeys: qwenKeys
            ))
        }

        entries.sort { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
        let manifest = Manifest(entries: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(manifest) else { return nil }
        let manifestURL = miniDir.appendingPathComponent(Self.manifestFileName)
        do {
            try data.write(to: manifestURL, options: .atomic)
        } catch {
            return nil
        }

        return BackupSummary(
            folderURL: folderURL,
            miniLibraryURL: miniDir,
            backedUpPhotos: entries.count,
            copiedMasks: copiedMasks,
            copiedPatches: copiedPatches
        )
    }

    public func backupFolderAsync(
        _ folderURL: URL,
        assets: [PhotoAsset],
        localMasksDirectory: URL?,
        completion: (@Sendable (BackupSummary?) -> Void)? = nil
    ) {
        ioQueue.async {
            let summary = self.backupFolderSync(folderURL, assets: assets, localMasksDirectory: localMasksDirectory)
            completion?(summary)
        }
    }

    /// Loads `<folderURL>/photos.vs/manifest.json` if present (cached per folder during import).
    public func loadManifest(in folderURL: URL) -> Manifest? {
        let manifestURL = Self.miniLibraryURL(in: folderURL).appendingPathComponent(Self.manifestFileName)
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Manifest.self, from: data)
    }

    /// Restores edits, rating, caption, local masks, and generative healing patches from `<folderURL>/photos.vs/`
    /// into VividStudio's local SSD caches when importing a photo from that folder.
    public func restoreEntryIfPresent(
        in folderURL: URL,
        fileName: String,
        manifest: Manifest? = nil,
        localMasksDirectory: URL?
    ) -> RestoredEntry? {
        guard let resolvedManifest = manifest ?? loadManifest(in: folderURL),
              let entry = resolvedManifest.entries.first(where: { $0.fileName.caseInsensitiveCompare(fileName) == .orderedSame }) else {
            return nil
        }

        let fm = FileManager.default
        let miniDir = Self.miniLibraryURL(in: folderURL)
        let masksSrcDir = miniDir.appendingPathComponent("masks", isDirectory: true)
        let patchesSrcDir = miniDir.appendingPathComponent("patches", isDirectory: true)

        var restoredMasks = 0
        if let localMasksDirectory, !entry.maskFileNames.isEmpty {
            try? fm.createDirectory(at: localMasksDirectory, withIntermediateDirectories: true)
            for mName in entry.maskFileNames {
                let src = masksSrcDir.appendingPathComponent(mName)
                let dst = localMasksDirectory.appendingPathComponent(mName)
                if fm.fileExists(atPath: src.path), copyIfNewer(from: src, to: dst, fm: fm) {
                    restoredMasks += 1
                }
            }
        }

        var restoredPatches = 0
        if !entry.flux2PatchKeys.isEmpty {
            let dstDir = Flux2InpaintingEngine.diskPatchCacheFolder
            try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
            for key in entry.flux2PatchKeys {
                if copyPatchPair(key: key, from: patchesSrcDir, to: dstDir, fm: fm) {
                    restoredPatches += 1
                }
            }
        }
        if !entry.qwenPatchKeys.isEmpty {
            let dstDir = QwenImageInpaintingEngine.diskPatchCacheFolder
            try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
            for key in entry.qwenPatchKeys {
                if copyPatchPair(key: key, from: patchesSrcDir, to: dstDir, fm: fm) {
                    restoredPatches += 1
                }
            }
        }

        return RestoredEntry(
            rating: entry.rating,
            caption: entry.caption,
            edits: entry.edits,
            restoredMasks: restoredMasks,
            restoredPatches: restoredPatches
        )
    }

    private func copyPatchPair(key: String, from srcDir: URL, to dstDir: URL, fm: FileManager) -> Bool {
        let srcPNG = srcDir.appendingPathComponent("\(key).png")
        let srcJSON = srcDir.appendingPathComponent("\(key).json")
        guard fm.fileExists(atPath: srcPNG.path), fm.fileExists(atPath: srcJSON.path) else {
            return false
        }
        let dstPNG = dstDir.appendingPathComponent("\(key).png")
        let dstJSON = dstDir.appendingPathComponent("\(key).json")
        let a = copyIfNewer(from: srcPNG, to: dstPNG, fm: fm)
        let b = copyIfNewer(from: srcJSON, to: dstJSON, fm: fm)
        return a || b
    }

    private func copyIfNewer(from src: URL, to dst: URL, fm: FileManager) -> Bool {
        if fm.fileExists(atPath: dst.path) {
            let srcDate = (try? fm.attributesOfItem(atPath: src.path)[.modificationDate] as? Date) ?? .distantPast
            let dstDate = (try? fm.attributesOfItem(atPath: dst.path)[.modificationDate] as? Date) ?? .distantPast
            let srcSize = (try? fm.attributesOfItem(atPath: src.path)[.size] as? Int64) ?? -1
            let dstSize = (try? fm.attributesOfItem(atPath: dst.path)[.size] as? Int64) ?? -2
            if srcSize == dstSize && dstDate >= srcDate {
                return false
            }
            try? fm.removeItem(at: dst)
        }
        do {
            try fm.copyItem(at: src, to: dst)
            return true
        } catch {
            return false
        }
    }
}
