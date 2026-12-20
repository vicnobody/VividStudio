import AppKit
import CoreImage
import Foundation
import ImageIO
import Observation

public struct EditHistoryEntry: Identifiable, Sendable {
    public let id = UUID()
    public let photoID: UUID
    public let label: String
    public let edits: EditParameters
    public let timestamp: Date
}

public enum AIToolMode: String, CaseIterable, Identifiable, Sendable {
    case none = "未啟用"
    case denoise = "GPU 降噪"
    case inpaint = "AI 去人物 / 移除"
    case outpaint = "AI 擴圖"
    case colorMatch = "參考照片色彩匹配"
    case healingBrush = "修復筆刷"

    public var id: String { rawValue }
}

public final class ThumbnailMemoryCache: @unchecked Sendable {
    public static let shared = ThumbnailMemoryCache()
    private let cache = NSCache<NSString, NSImage>()
    private init() {
        cache.countLimit = 400
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    /// O(1) memory-only cache lookup with zero disk I/O (safe to call from SwiftUI body).
    public func cachedImage(for url: URL) -> NSImage? {
        cache.object(forKey: url.path as NSString)
    }

    /// Asynchronous off-main-thread thumbnail decode + downsample (`CGImageSource`) with eager decompression.
    public func loadImage(for url: URL, maxPixelSize: Int = 320) async -> NSImage? {
        let key = url.path as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        return await Task.detached(priority: .userInitiated) { [weak self] () -> NSImage? in
            guard let self, !Task.isCancelled else { return nil }
            if let hit = self.cache.object(forKey: key) {
                return hit
            }
            guard let decoded = Self.decodeThumbnail(at: url, maxPixelSize: maxPixelSize) else {
                return nil
            }
            self.cache.setObject(decoded.image, forKey: key, cost: decoded.byteCost)
            return decoded.image
        }.value
    }

    /// Synchronous fallback kept for backwards compatibility.
    public func image(for url: URL) -> NSImage? {
        let key = url.path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        if let decoded = Self.decodeThumbnail(at: url, maxPixelSize: 320) {
            cache.setObject(decoded.image, forKey: key, cost: decoded.byteCost)
            return decoded.image
        }
        if let loaded = NSImage(contentsOf: url) {
            cache.setObject(loaded, forKey: key, cost: 320 * 240 * 4)
            return loaded
        }
        return nil
    }

    private static func decodeThumbnail(at url: URL, maxPixelSize: Int) -> (image: NSImage, byteCost: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        let cost = max(1, cgImage.width * cgImage.height * 4)
        return (image, cost)
    }
}

@MainActor
@Observable
public final class LibraryViewModel {
    private static let lastPrimaryPhotoDefaultsKey = "VividStudio.LastPrimaryPhotoID"

    public var catalog: CatalogStore?
    public var libraryRoot: URL = CatalogStore.defaultLibraryRoot
    public var photos: [PhotoAsset] = []
    public var selectedPhotoIDs: Set<UUID> = []
    public var primaryPhotoID: UUID?
    public var referencePhotoID: UUID?
    public var showReferenceSplit: Bool = false

    // Filters
    public var minimumRating: Int = 0 {
        didSet {
            if oldValue != minimumRating, !suppressCollectionRebuild {
                rebuildPhotoCollections()
            }
        }
    }
    public var searchQuery: String = "" {
        didSet {
            if oldValue != searchQuery, !suppressCollectionRebuild {
                rebuildPhotoCollections()
            }
        }
    }
    public var selectedDateFolder: String? = nil {
        didSet {
            if oldValue != selectedDateFolder, !suppressCollectionRebuild {
                rebuildPhotoCollections()
            }
        }
    }
    public var viewingTrash: Bool = false {
        didSet {
            if oldValue != viewingTrash, !suppressCollectionRebuild {
                rebuildPhotoCollections()
            }
        }
    }
    public var showEmptyTrashAlert: Bool = false

    // Cached filter/sidebar collections (avoid re-evaluating filmstrip & DateFormatter on every slider tick)
    public private(set) var dateFolders: [String] = []
    public private(set) var datePhotoCounts: [String: Int] = [:]
    public private(set) var filteredPhotos: [PhotoAsset] = []
    public private(set) var trashedPhotos: [PhotoAsset] = []
    public private(set) var trashedSizeMB: Double = 0.0
    public private(set) var activePhotoCount: Int = 0
    private var activePrimaryPhoto: PhotoAsset?
    public var activeStyleButtonID: String = MasterLook.appleNative.rawValue

    // Preview & Rendering
    public var previewCIImage: CIImage?
    public var beforeCIImage: CIImage?
    public var previewImage: NSImage?
    public var beforePreviewImage: NSImage?
    public var referenceImage: NSImage?
    public var histogram: HistogramData = .empty
    public var hdrPreviewEnabled: Bool = true
    public var isRenderingPreview: Bool = false

    public var displayedPreviewImage: NSImage? {
        showBeforeAfter ? (beforePreviewImage ?? previewImage) : previewImage
    }

    // Panels, Spatial Guides, Crop & Zoom
    public var showSidebar: Bool = false
    public var showHistogram: Bool = UserDefaults.standard.object(forKey: "VividStudio.ShowHistogram") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showHistogram, forKey: "VividStudio.ShowHistogram")
        }
    }
    public var showPanelLooks: Bool = UserDefaults.standard.object(forKey: "VividStudio.ShowPanel.Looks") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPanelLooks, forKey: "VividStudio.ShowPanel.Looks") }
    }
    public var showPanelLight: Bool = UserDefaults.standard.object(forKey: "VividStudio.ShowPanel.Light") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPanelLight, forKey: "VividStudio.ShowPanel.Light") }
    }
    public var showPanelColor: Bool = UserDefaults.standard.object(forKey: "VividStudio.ShowPanel.Color") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPanelColor, forKey: "VividStudio.ShowPanel.Color") }
    }
    public var showPanelCurveLevels: Bool = UserDefaults.standard.object(forKey: "VividStudio.ShowPanel.CurveLevels") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPanelCurveLevels, forKey: "VividStudio.ShowPanel.CurveLevels") }
    }
    public var showPanelDetail: Bool = UserDefaults.standard.object(forKey: "VividStudio.ShowPanel.Detail") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPanelDetail, forKey: "VividStudio.ShowPanel.Detail") }
    }
    public var showPanelHDR: Bool = UserDefaults.standard.object(forKey: "VividStudio.ShowPanel.HDR") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPanelHDR, forKey: "VividStudio.ShowPanel.HDR") }
    }
    public var showPanelLensBlur: Bool = UserDefaults.standard.object(forKey: "VividStudio.ShowPanel.LensBlur") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPanelLensBlur, forKey: "VividStudio.ShowPanel.LensBlur") }
    }
    public var showPanelGeometry: Bool = UserDefaults.standard.object(forKey: "VividStudio.ShowPanel.Geometry") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPanelGeometry, forKey: "VividStudio.ShowPanel.Geometry") }
    }
    public func showAllInspectorPanels() {
        showHistogram = true
        showPanelLooks = true
        showPanelLight = true
        showPanelColor = true
        showPanelCurveLevels = true
        showPanelDetail = true
        showPanelHDR = true
        showPanelLensBlur = true
        showPanelGeometry = true
    }
    public enum RightPanelMode: Equatable, Sendable {
        case none
        case develop
        case healingBrush
    }

    public var sidebarPinned: Bool = false
    public var rightPanelMode: RightPanelMode = .develop
    public var showInspector: Bool {
        get { rightPanelMode == .develop }
        set {
            if newValue {
                if activeAITool == .healingBrush {
                    activeAITool = .none
                    showHealingMaskOverlay = false
                }
                rightPanelMode = .develop
            } else if rightPanelMode == .develop {
                rightPanelMode = .none
            }
        }
    }
    public var showFilmstrip: Bool = true
    public var isPointerOverFilmstrip: Bool = false
    public var showCaptionEditor: Bool = false
    public var displayedPhotoWidth: CGFloat = 600
    public var isDualScreenMode: Bool = false
    public var showSpatialGuides: Bool = false
    public var isComputingAutoGeometry: Bool = false
    public var isCropping: Bool = false
    public var isRotatingGeometry: Bool = false
    public func setRotatingGeometry(_ rotating: Bool) {
        if isRotatingGeometry != rotating {
            isRotatingGeometry = rotating
            requestPreviewRender(interactive: rotating)
        }
    }
    public var backgroundPreAnalyzeStatus: String? = nil
    private var backgroundPreAnalyzeTask: Task<Void, Never>?
    private var lastPreAnalyzePhotoIDs: [UUID] = []
    public var showBeforeAfter: Bool = false
    public var zoomScale: CGFloat = 1.0
    public var panOffset: CGSize = .zero

    // Translucent HUD Toast
    public var toastMessage: String? = nil
    public var toastIcon: String? = nil

    private var selectionAnchorID: UUID?

    // AI On-Demand Tool State (Staged & Stackable)
    public var activeAITool: AIToolMode = .none

    public func setHealingBrushActive(_ active: Bool) {
        if active {
            guard primaryPhoto != nil else { return }
            activeAITool = .healingBrush
            showHealingMaskOverlay = true
            rightPanelMode = .healingBrush
        } else {
            activeAITool = .none
            showHealingMaskOverlay = false
            if rightPanelMode == .healingBrush {
                rightPanelMode = .none
            }
        }
    }

    public func toggleHealingBrushTool() {
        setHealingBrushActive(activeAITool != .healingBrush)
    }

    public func toggleDevelopPanel() {
        if rightPanelMode == .develop {
            rightPanelMode = .none
        } else {
            if activeAITool == .healingBrush {
                activeAITool = .none
                showHealingMaskOverlay = false
            }
            rightPanelMode = .develop
        }
    }

    public func promptImportFromFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("選擇匯入資料夾", "Choose Import Folder")
        if panel.runModal() == .OK, let url = panel.url {
            prepareImport(from: url)
        }
    }
    public var aiMaskBrushSize: CGFloat = 28
    public var aiMaskStrokes: [[CGPoint]] = []   // Normalized [0...1] in unscaled image coordinates
    public var aiMaskBox: CGRect? = nil          // Normalized [0...1] in unscaled image coordinates
    public var aiDenoiseStrength: Double = 0.5
    public var selectedAIStyleLook: MasterLook = .vicStyle
    public var colorMatchStrength: Double = 0.8
    public var colorMatchPreserveLuminance: Bool = false
    public var isMeasuringColorMatch: Bool = false
    private var colorMatchTargetCache: (photoID: UUID, edits: EditParameters, stats: ColorMatchStats)?
    public var stagedAIEdits: EditParameters? = nil
    public var stagedAIActionLabels: [String] = []
    public var isRunningAITask: Bool = false
    public var aiProgress: Double? = nil
    public var aiTaskLabel: String? = nil
    public var selectedInpaintTier: InpaintTier = .fine
    public var inpaintPrompt: String = ""
    public var inpaintSeed: Int = 0

    // Similar Photo Search (Vision ANE FeaturePrint)
    public var similarPhotoIDs: [UUID]? = nil
    public var isSearchingSimilar: Bool = false
    public var isIndexingSimilar: Bool = false
    public var similarSearchProgress: Double? = nil

    public var hasStagedAIEdits: Bool { stagedAIEdits != nil }

    // Vision Local Masks & ANE Focus Quality
    public var selectedMaskID: UUID? = nil
    public var showMaskOverlay: Bool = false
    public var faceQualityScores: [UUID: Double] = [:]
    public var isGeneratingMask: Bool = false
    public var isPickingFocusPoint: Bool = false
    public var isSelectingSAMObject: Bool = false

    // Healing / Clone Brush Tool State
    public var healingBrushMode: HealingBrushMode = .heal
    public var healingBrushSize: CGFloat = 34
    public var healingBrushFeather: Double = 0.45
    public var healingBrushOpacity: Double = 1.0
    public var selectedHealingStrokeID: UUID? = nil
    public var customHealingSourcePoint: HealingPoint? = nil
    public var showHealingMaskOverlay: Bool = true
    public var showHealingBrushCenterPreview: Bool = false
    private var healingBrushPreviewTask: Task<Void, Never>?

    public func flashHealingBrushPreview() {
        healingBrushPreviewTask?.cancel()
        showHealingBrushCenterPreview = true
        healingBrushPreviewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled, let self else { return }
            self.showHealingBrushCenterPreview = false
        }
    }

    public struct SD15PendingJob: Identifiable, Sendable {
        public let id: UUID
        public let photoID: UUID
        public let stroke: HealingStroke
        public let isReroll: Bool
    }

    // FLUX.2-klein-4B (4-step MMDiT, Apache 2.0, Apple Silicon MLX) State
    public var sd15ModelRevision: Int = 0
    public var isSD15InpaintAvailable: Bool {
        let _ = sd15ModelRevision
        return Flux2InpaintingEngine.isAvailable
    }
    public var healingSD15Steps: Int = 4
    public var healingSD15Prompt: String = ""
    public var healingSD15ROIScale: Double = 2.4
    public var isAdjustingSD15ROI: Bool = false
    public var useSeedVR2Upscale: Bool = false
    public var activeGenerativeHealingMode: HealingBrushMode {
        residentGenerativeEngine == .qwen ? .qwenGenerative : .flux2Generative
    }

    public var residentGenerativeEngine: ResidentGenerativeEngine = ResidentGenerativeEngine.current {
        didSet {
            guard oldValue != residentGenerativeEngine else { return }
            ResidentGenerativeEngine.current = residentGenerativeEngine
            if healingBrushMode.isGenerative {
                healingBrushMode = activeGenerativeHealingMode
            }
            applyResidentGenerativeEngineSelection()
        }
    }
    public var residentEngineStatusText: String = Flux2InpaintingEngine.shared.residentStatusSummary
    public var isSAMClickHealActive: Bool = false
    public var isSAMClickRunning: Bool = false
    public var samSelectionOverlayImage: CGImage? = nil
    public var samSelectionBox: CGRect? = nil
    public var samSelectionPhotoID: UUID? = nil
    public var idlePrefillStatus: String? = nil
    public var idlePrefilledPhotoID: UUID? = nil
    private var idlePrefillTask: Task<Void, Never>? = nil

    public func applyResidentGenerativeEngineSelection() {
        switch residentGenerativeEngine {
        case .flux2:
            if Flux2InpaintingEngine.isAvailable && Flux2InpaintingEngine.isModelCached {
                residentEngineStatusText = "正在背景預載 FLUX.2-klein-4B..."
                Flux2InpaintingEngine.shared.preloadResidentWorker { [weak self] ok, activeGB in
                    Task { @MainActor [weak self] in
                        guard let self, self.residentGenerativeEngine == .flux2 else { return }
                        if ok {
                            self.residentEngineStatusText = activeGB > 0.1
                                ? String(format: "FLUX.2 已常駐記憶體 ⚡ (%.1f GB)", activeGB)
                                : "FLUX.2 已常駐記憶體 ⚡"
                        } else {
                            self.residentEngineStatusText = Flux2InpaintingEngine.shared.residentStatusSummary
                        }
                    }
                }
            } else {
                residentEngineStatusText = Flux2InpaintingEngine.shared.residentStatusSummary
            }
        case .qwen:
            Flux2InpaintingEngine.shared.shutdownResidentWorker()
            residentEngineStatusText = QwenImageInpaintingEngine.isRuntimeInstalled
                ? "已切換為 Qwen 常駐模式（FLUX.2 記憶體已釋放）"
                : "已切換為 Qwen 模式（請確認本機 Qwen 服務已安裝）"
        }
    }

    public func refreshResidentEngineStatus() {
        switch residentGenerativeEngine {
        case .flux2:
            residentEngineStatusText = Flux2InpaintingEngine.shared.residentStatusSummary
        case .qwen:
            residentEngineStatusText = QwenImageInpaintingEngine.isRuntimeInstalled
                ? "Qwen 本地服務待命 / 常駐 ⚡"
                : "Qwen 本地服務未安裝"
        }
    }

    /// Automatically prefills SAM 3 vision backbone features in the background after the user
    /// stays on the same photo for 3 seconds, making subsequent click-to-remove instant (< 0.5s).
    public func scheduleIdleAIPrefill(for photoID: UUID?) {
        idlePrefillTask?.cancel()
        idlePrefillTask = nil
        guard let photoID, SAM3ServerClient.isAvailable else {
            idlePrefillStatus = nil
            return
        }
        if idlePrefilledPhotoID == photoID && SAM3ServerClient.shared.isPrepared(for: photoID) {
            idlePrefillStatus = "SAM 3 特徵已預熱 ⚡"
            return
        }
        idlePrefillStatus = nil

        idlePrefillTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.0))
            guard !Task.isCancelled, let self,
                  self.primaryPhotoID == photoID,
                  !self.isProcessingSD15Healing,
                  !self.isSAMClickRunning,
                  let asset = self.primaryPhoto,
                  asset.id == photoID,
                  let catalog = self.catalog else {
                return
            }

            self.idlePrefillStatus = "背景預熱 SAM 3 特徵中..."
            if self.residentGenerativeEngine == .flux2 {
                let promptToWarm = self.healingSD15Prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                Flux2InpaintingEngine.shared.prewarmPrompt(promptToWarm.isEmpty ? Flux2InpaintingEngine.defaultRemovalPrompt : promptToWarm)
            }
            let url: URL
            if let cached = self.photoURLCache[photoID] {
                url = cached
            } else {
                url = await catalog.fileURL(for: asset)
                self.photoURLCache[photoID] = url
            }
            guard !Task.isCancelled, self.primaryPhotoID == photoID else { return }

            let isHDR = self.hdrPreviewEnabled
            let edits = asset.edits
            let lensModel = asset.lensModel
            let focalLength = asset.focalLength
            let maskDir = self.masksDirectory

            let baseCI = await Task.detached(priority: .utility) {
                ImagePipeline.shared.renderCIImage(
                    from: url,
                    edits: edits,
                    maxLongEdge: 1024,
                    hdrEnabled: isHDR,
                    lensModel: lensModel,
                    focalLength: focalLength,
                    maskDirectory: maskDir
                )
            }.value

            guard !Task.isCancelled, self.primaryPhotoID == photoID, let baseCI else {
                if self.primaryPhotoID == photoID { self.idlePrefillStatus = nil }
                return
            }

            if let elapsedMs = await SAM3ServerClient.shared.prefillImage(photoID: photoID, baseImage: baseCI),
               !Task.isCancelled,
               self.primaryPhotoID == photoID {
                self.idlePrefilledPhotoID = photoID
                if elapsedMs > 1.0 {
                    self.idlePrefillStatus = "SAM 3 特徵已預熱 ⚡ (\(Int(elapsedMs.rounded())) ms)"
                } else {
                    self.idlePrefillStatus = "SAM 3 特徵已預熱 ⚡"
                }
            } else if self.primaryPhotoID == photoID {
                self.idlePrefillStatus = nil
            }
        }
    }

    // Qwen-Image-2.1-Turbo (Apple Silicon MLX) State
    public var qwenRuntimeRevision: Int = 0
    public var isQwenImageAvailable: Bool {
        let _ = qwenRuntimeRevision
        return QwenImageInpaintingEngine.isRuntimeInstalled
    }
    public var healingQwenSteps: Int = 6
    public var healingQwenPrompt: String = ""
    public var healingQwenROIScale: Double = 2.4
    public var healingQwenQuantBits: Int = QwenImageInpaintingEngine.appleSiliconProfile().recommendedQuantBits
    public var qwenDebugSnapshot: QwenDebugSnapshot? = nil
    public var showQwenDebugSheet: Bool = false

    public func updateSelectedSD15ROIScale(_ newScale: Double, reroll: Bool = false) {
        let clamped = max(1.5, min(4.0, newScale))
        if healingBrushMode == .qwenGenerative {
            healingQwenROIScale = clamped
        } else {
            healingSD15ROIScale = clamped
        }
        guard let asset = primaryPhoto,
              let selID = selectedHealingStrokeID,
              let idx = asset.edits.healingStrokes.firstIndex(where: { $0.id == selID && $0.mode.isGenerative }) else {
            return
        }
        let strokeMode = asset.edits.healingStrokes[idx].mode
        updatePrimaryEdits(label: strokeMode == .qwenGenerative ? "調整 Qwen 參考框範圍" : "調整 FLUX.2 參考框範圍") { edits in
            guard idx < edits.healingStrokes.count, edits.healingStrokes[idx].id == selID else { return }
            edits.healingStrokes[idx].roiScale = clamped
        }
        if reroll {
            if strokeMode == .qwenGenerative {
                rerollQwenStroke(id: selID)
            } else {
                rerollSD15Stroke(id: selID)
            }
        }
    }

    public func effectiveSD15Prompts() -> (positive: String, negative: String) {
        let pos = healingSD15Prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return (pos, "")
    }

    // Non-blocking Generative Healing Queue (FLUX.2-klein-4B & Qwen-Image-2.1-Turbo)
    public var sd15ActiveJob: SD15PendingJob? = nil
    public var sd15JobQueue: [SD15PendingJob] = []
    public var sd15Progress: Double = 0.0
    public var sd15StatusDetail: String = ""
    public var sd15StartedAt: Date? = nil
    public var flux2DebugSnapshot: Flux2DebugSnapshot? = nil
    public var showSD15DebugSheet: Bool = false
    private var sd15WorkerTask: Task<Void, Never>? = nil

    public var currentHealingBrushPhotoPixels: Int {
        let photoW = CGFloat(primaryPhoto?.width ?? 0)
        guard photoW > 10, displayedPhotoWidth > 10 else {
            return Int(healingBrushSize.rounded())
        }
        let px = (healingBrushSize / max(1.0, zoomScale)) * (photoW / displayedPhotoWidth)
        return max(1, Int(px.rounded()))
    }

    public var isProcessingSD15Healing: Bool {
        sd15ActiveJob != nil || !sd15JobQueue.isEmpty
    }

    public var pendingSD15StrokesForPrimaryPhoto: [HealingStroke] {
        guard let targetID = primaryPhotoID else { return [] }
        var result: [HealingStroke] = []
        if let active = sd15ActiveJob, active.photoID == targetID {
            result.append(active.stroke)
        }
        for job in sd15JobQueue where job.photoID == targetID {
            result.append(job.stroke)
        }
        return result
    }

    public func handleSAMClickHeal(at normPoint: CGPoint) {
        handleSAMSmartBrush(points: [normPoint])
    }

    /// Smart Object Brush: accepts either a single click or a dragged brush stroke across an object,
    /// expands the selection to the maximized connected object via SAM 3 (with tight pixel margin),
    /// renders the highlighted object contour + bounding frame on canvas, and queues generative removal.
    public func handleSAMSmartBrush(points normPoints: [CGPoint]) {
        guard !normPoints.isEmpty else { return }
        guard SAM3ServerClient.isAvailable, !isSAMClickRunning,
              let asset = primaryPhoto, let catalog = catalog else {
            showToast("找不到本機 SAM 3 服務", icon: "exclamationmark.triangle")
            return
        }
        let targetMode: HealingBrushMode = healingBrushMode.isGenerative ? healingBrushMode : activeGenerativeHealingMode
        let targetPhotoID = asset.id
        isSAMClickRunning = true
        statusMessage = normPoints.count > 1
            ? "SAM 3 智慧筆刷正在最大化相連物件輪廓..."
            : "SAM 3 正在分割點選物件..."

        Task { [weak self] in
            guard let self else { return }
            defer { self.isSAMClickRunning = false }

            let url: URL
            if let cached = self.photoURLCache[targetPhotoID] {
                url = cached
            } else {
                url = await catalog.fileURL(for: asset)
                self.photoURLCache[targetPhotoID] = url
            }

            let isHDR = self.hdrPreviewEnabled
            let edits = asset.edits
            let lensModel = asset.lensModel
            let focalLength = asset.focalLength
            let maskDir = self.masksDirectory

            let baseCI = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.renderCIImage(
                    from: url,
                    edits: edits,
                    maxLongEdge: 1600,
                    hdrEnabled: isHDR,
                    lensModel: lensModel,
                    focalLength: focalLength,
                    maskDirectory: maskDir
                )
            }.value

            guard let baseCI,
                  let result = await SAM3ServerClient.shared.segmentObjectAlongStroke(
                    photoID: targetPhotoID,
                    normalizedPoints: normPoints,
                    on: baseCI
                  ) else {
                self.statusMessage = "SAM 3 選取失敗，請直接塗抹或再試一次"
                self.showToast("SAM 3 選取失敗", icon: "exclamationmark.triangle")
                return
            }

            self.samSelectionPhotoID = targetPhotoID
            self.samSelectionOverlayImage = result.maskOverlayImage
            self.samSelectionBox = result.normalizedBox

            let stroke = HealingStroke(
                mode: targetMode,
                points: result.strokePoints,
                sourceOffset: HealingPoint(x: 0.0, y: 0.0),
                radius: result.suggestedRadius,
                feather: 0.10,
                opacity: 1.0,
                seed: UInt32.random(in: 1...UInt32.max),
                steps: targetMode == .qwenGenerative ? self.healingQwenSteps : self.healingSD15Steps,
                prompt: targetMode == .qwenGenerative ? self.healingQwenPrompt : self.healingSD15Prompt,
                roiScale: targetMode == .qwenGenerative ? self.healingQwenROIScale : self.healingSD15ROIScale
            )
            self.statusMessage = String(format: "SAM 3 已框選物件 (%.0f ms)，開始 %@ 修復...", result.elapsedMs, targetMode.rawValue)
            self.addHealingStroke(stroke)
        }
    }

    public func downloadQwenImageRuntime() {
        guard mlModalTask == nil else { return }
        mlModalTaskTitle = "下載 Qwen-Image 推論引擎 (Apple Silicon MLX)"
        mlModalDetail = "正在連線至 GitHub (mzbac/qwen.image.swift)..."
        mlModalProgress = 0.04

        mlModalTask = Task {
            do {
                try await QwenImageInpaintingEngine.downloadRuntime { [weak self] frac, detail in
                    Task { @MainActor [weak self] in
                        guard let self, self.mlModalTaskTitle != nil else { return }
                        self.mlModalProgress = frac
                        self.mlModalDetail = detail
                    }
                }
                guard !Task.isCancelled else { return }
                self.qwenRuntimeRevision &+= 1
                self.clearMLModal()
                self.statusMessage = "Qwen-Image 推論引擎安裝完成（首次生成將自動下載模型權重）"
                self.showToast("Qwen-Image 推論引擎已就緒，可輸入中英文指令塗抹生成", icon: "checkmark.circle.fill")
            } catch is CancellationError {
                self.clearMLModal()
                self.statusMessage = "已取消下載 Qwen-Image 推論引擎"
            } catch {
                self.clearMLModal()
                self.statusMessage = "下載 Qwen-Image 引擎失敗：\(error.localizedDescription)"
                self.showToast("下載失敗：\(error.localizedDescription)", icon: "exclamationmark.triangle.fill")
            }
        }
    }

    public func addHealingStroke(_ stroke: HealingStroke) {
        if stroke.mode == .qwenGenerative {
            guard isQwenImageAvailable else {
                statusMessage = "請先下載 Qwen-Image 推論引擎才能使用 Qwen 生成筆刷"
                showToast("請先下載 Qwen-Image 推論引擎", icon: "exclamationmark.triangle")
                return
            }
            var enriched = stroke
            if enriched.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                enriched.prompt = healingQwenPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if enriched.negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                enriched.negativePrompt = QwenImageInpaintingEngine.defaultNegativePrompt
            }
            enriched.steps = healingQwenSteps
            enriched.roiScale = healingQwenROIScale
            enriched.feather = 0.10
            enriched.opacity = 1.0
            enqueueSD15Stroke(enriched, isReroll: false)
            return
        }
        if stroke.mode == .flux2Generative {
            guard isSD15InpaintAvailable else {
                statusMessage = "找不到 mflux-generate-flux2-edit（請確認 mflux 環境）"
                showToast("找不到 FLUX.2-klein-4B 引擎", icon: "exclamationmark.triangle")
                return
            }
            var enriched = stroke
            let prompts = effectiveSD15Prompts()
            if enriched.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                enriched.prompt = prompts.positive
            }
            enriched.steps = healingSD15Steps
            enriched.roiScale = healingSD15ROIScale
            enriched.feather = 0.10
            enriched.opacity = 1.0
            enqueueSD15Stroke(enriched, isReroll: false)
            return
        }
        updatePrimaryEdits(label: "修復筆刷") { edits in
            edits.healingStrokes.append(stroke)
        }
        selectedHealingStrokeID = stroke.id
    }

    public func rerollSelectedSD15Stroke() {
        guard isSD15InpaintAvailable, let asset = primaryPhoto else { return }
        let targetStroke: HealingStroke?
        if let selID = selectedHealingStrokeID,
           let matched = asset.edits.healingStrokes.first(where: { $0.id == selID && $0.mode == .flux2Generative }) {
            targetStroke = matched
        } else {
            targetStroke = asset.edits.healingStrokes.last(where: { $0.mode == .flux2Generative })
        }
        guard let target = targetStroke else {
            showToast("請先用 FLUX.2 生成筆刷塗抹或用 SAM 點選目標", icon: "wand.and.stars")
            return
        }
        rerollSD15Stroke(id: target.id)
    }

    public func rerollSD15Stroke(id: UUID) {
        guard isSD15InpaintAvailable, let asset = primaryPhoto,
              var updated = asset.edits.healingStrokes.first(where: { $0.id == id && $0.mode == .flux2Generative }) else {
            return
        }
        updated.seed = UInt32.random(in: 1...UInt32.max)
        updated.steps = healingSD15Steps
        updated.roiScale = healingSD15ROIScale
        updated.feather = 0.10
        updated.opacity = 1.0
        let prompts = effectiveSD15Prompts()
        updated.prompt = prompts.positive
        updated.negativePrompt = prompts.negative
        enqueueSD15Stroke(updated, isReroll: true)
    }

    public func rerollSelectedQwenStroke() {
        guard isQwenImageAvailable, let asset = primaryPhoto else { return }
        let targetStroke: HealingStroke?
        if let selID = selectedHealingStrokeID,
           let matched = asset.edits.healingStrokes.first(where: { $0.id == selID && $0.mode == .qwenGenerative }) {
            targetStroke = matched
        } else {
            targetStroke = asset.edits.healingStrokes.last(where: { $0.mode == .qwenGenerative })
        }
        guard let target = targetStroke else {
            showToast("請先用 Qwen 生成筆刷塗抹目標區域", icon: "sparkles")
            return
        }
        rerollQwenStroke(id: target.id)
    }

    public func rerollQwenStroke(id: UUID) {
        guard isQwenImageAvailable, let asset = primaryPhoto,
              var updated = asset.edits.healingStrokes.first(where: { $0.id == id && $0.mode == .qwenGenerative }) else {
            return
        }
        updated.seed = UInt32.random(in: 1...UInt32.max)
        updated.steps = healingQwenSteps
        updated.roiScale = healingQwenROIScale
        updated.feather = 0.10
        updated.opacity = 1.0
        updated.prompt = healingQwenPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.negativePrompt = QwenImageInpaintingEngine.defaultNegativePrompt
        enqueueSD15Stroke(updated, isReroll: true)
    }

    public func toggleHealingStrokeVisibility(id: UUID) {
        updatePrimaryEdits(label: "切換修復筆劃顯示") { edits in
            guard let idx = edits.healingStrokes.firstIndex(where: { $0.id == id }) else { return }
            edits.healingStrokes[idx].isVisible.toggle()
        }
    }

    private func enqueueSD15Stroke(_ stroke: HealingStroke, isReroll: Bool) {
        let ready = (stroke.mode == .qwenGenerative) ? isQwenImageAvailable : isSD15InpaintAvailable
        guard ready, let asset = primaryPhoto, catalog != nil else { return }
        if isReroll {
            sd15JobQueue.removeAll { $0.stroke.id == stroke.id }
        }
        let job = SD15PendingJob(
            id: UUID(),
            photoID: asset.id,
            stroke: stroke,
            isReroll: isReroll
        )
        sd15JobQueue.append(job)
        let queuedAhead = (sd15ActiveJob != nil ? 1 : 0) + max(0, sd15JobQueue.count - 1)
        if queuedAhead > 0 {
            let tag = stroke.mode == .qwenGenerative ? "Qwen" : "FLUX.2"
            statusMessage = "已加入 \(tag) 生成佇列（前方尚有 \(queuedAhead) 項）"
        }
        startSD15QueueWorkerIfNeeded()
    }

    /// Mutates and persists edits for a specific `photoID` even if the user has already switched
    /// to another photo while a background ML / generative job was running.
    private func updatePhotoEdits(for photoID: UUID, label: String, mutate: (inout EditParameters) -> Void) {
        if primaryPhotoID == photoID {
            updatePrimaryEdits(label: label, mutate)
            return
        }
        guard let idx = photoIndexByID[photoID] ?? photos.firstIndex(where: { $0.id == photoID }),
              idx < photos.count else {
            return
        }
        var updated = photos[idx]
        mutate(&updated.edits)
        photos[idx] = updated
        if let catalog {
            let editsToSave = updated.edits
            Task.detached(priority: .utility) {
                try? await catalog.updateEdits(id: photoID, edits: editsToSave)
            }
        }
        scheduleMiniLibraryBackupIfLinked(photoID: photoID)
    }

    private func startSD15QueueWorkerIfNeeded() {
        guard sd15WorkerTask == nil, !sd15JobQueue.isEmpty else { return }
        sd15WorkerTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.sd15WorkerTask = nil
                self.sd15ActiveJob = nil
                self.sd15Progress = 0.0
                self.sd15StatusDetail = ""
                self.sd15StartedAt = nil
            }

            while !Task.isCancelled && !self.sd15JobQueue.isEmpty {
                let job = self.sd15JobQueue.removeFirst()
                self.sd15ActiveJob = job
                self.sd15Progress = 0.04
                self.sd15StartedAt = Date()
                self.sd15StatusDetail = job.isReroll ? "準備重新生成 ROI..." : "準備 1:1 ROI 與生成引擎..."

                guard let asset = (self.photoIndexByID[job.photoID].flatMap { $0 < self.photos.count ? self.photos[$0] : nil }
                                   ?? self.photos.first(where: { $0.id == job.photoID })),
                      let catalog = self.catalog else {
                    continue
                }

                let isHDR = self.hdrPreviewEnabled
                // Feed the clean PRE-GRADE base image WITH identical geometry (crop, rotation, perspective,
                // lens distortion) so coordinates match the cropped/rotated canvas 1:1 while subsequent tone,
                // color, Apple/Smart/ML style switches flow uniformly over both the photo and the healed patch.
                var baseEdits = EditParameters()
                // Always generate on the consistent pre-grade appleNative base (rawBoost=1.0);
                // when switched to unboosted CR3 無風格 (rawBoost=0.0), HealingBrushEngine dynamically matches tone.
                baseEdits.selectedLook = .appleNative
                baseEdits.lensCorrectionEnabled = asset.edits.lensCorrectionEnabled
                baseEdits.lensDistortion = asset.edits.lensDistortion
                baseEdits.perspectiveVertical = asset.edits.perspectiveVertical
                baseEdits.perspectiveHorizontal = asset.edits.perspectiveHorizontal
                baseEdits.rotationDegrees = asset.edits.rotationDegrees
                baseEdits.quarterTurns = asset.edits.quarterTurns
                baseEdits.cropRect = asset.edits.cropRect
                baseEdits.healingStrokes = asset.edits.healingStrokes.filter { $0.id != job.stroke.id }
                let lensModel = asset.lensModel
                let focalLength = asset.focalLength
                let maskDir = self.masksDirectory

                let url: URL
                if let cached = self.photoURLCache[job.photoID] {
                    url = cached
                } else {
                    url = await catalog.fileURL(for: asset)
                    self.photoURLCache[job.photoID] = url
                }

                let baseCI = await Task.detached(priority: .userInitiated) {
                    ImagePipeline.shared.renderCIImage(
                        from: url,
                        edits: baseEdits,
                        maxLongEdge: nil,
                        hdrEnabled: isHDR,
                        lensModel: lensModel,
                        focalLength: focalLength,
                        maskDirectory: maskDir
                    )
                }.value

                guard !Task.isCancelled, let baseCI else {
                    continue
                }

                let jobID = job.id
                let isQwen = (job.stroke.mode == .qwenGenerative)
                let qwenQuant = self.healingQwenQuantBits
                let useSeedVR2 = self.useSeedVR2Upscale
                let patch: CIImage?
                if isQwen {
                    patch = await QwenImageInpaintingEngine.shared.inpaint(
                        stroke: job.stroke,
                        on: baseCI,
                        quantBitsOverride: qwenQuant,
                        useSeedVR2: useSeedVR2
                    ) { [weak self] frac, detail in
                        Task { @MainActor [weak self] in
                            guard let self, self.sd15ActiveJob?.id == jobID else { return }
                            self.sd15Progress = frac
                            self.sd15StatusDetail = detail
                        }
                    }
                } else {
                    patch = await Flux2InpaintingEngine.shared.inpaint(
                        stroke: job.stroke,
                        on: baseCI,
                        useSeedVR2: useSeedVR2
                    ) { [weak self] frac, detail in
                        Task { @MainActor [weak self] in
                            guard let self, self.sd15ActiveJob?.id == jobID else { return }
                            self.sd15Progress = frac
                            self.sd15StatusDetail = detail
                        }
                    }
                }

                guard !Task.isCancelled else {
                    continue
                }

                if patch != nil {
                    let label = isQwen
                        ? (job.isReroll ? "Qwen 換一張" : "Qwen 生成修復")
                        : (job.isReroll ? "FLUX.2 換一張" : "FLUX.2 生成修復")
                    self.updatePhotoEdits(for: job.photoID, label: label) { edits in
                        if let idx = edits.healingStrokes.firstIndex(where: { $0.id == job.stroke.id }) {
                            edits.healingStrokes[idx] = job.stroke
                        } else {
                            edits.healingStrokes.append(job.stroke)
                        }
                    }

                    // Build Stage-4 styled debug composite showing the exact current style/edits applied over the healed patch
                    if isQwen {
                        self.qwenDebugSnapshot = QwenImageInpaintingEngine.shared.latestDebugSnapshot
                    } else if let rawSnap = Flux2InpaintingEngine.shared.latestDebugSnapshot {
                        let latestAsset = self.photos.first(where: { $0.id == job.photoID }) ?? asset
                        let currentEdits = latestAsset.edits
                        let styleSummary: String = {
                            if currentEdits.mlEnhance.enabled { return "ML 修圖" }
                            if currentEdits.smartEnhance.enabled { return "智慧修圖 (\(currentEdits.smartEnhance.preset.displayName))" }
                            if let look = currentEdits.selectedLook { return look.rawValue }
                            return "無風格（無修圖）"
                        }()
                        let styledROICG: CGImage? = await Task.detached(priority: .utility) {
                            guard let fullStyled = ImagePipeline.shared.renderCIImage(
                                from: url,
                                edits: currentEdits,
                                maxLongEdge: nil,
                                hdrEnabled: isHDR,
                                lensModel: lensModel,
                                focalLength: focalLength,
                                maskDirectory: maskDir
                            ),
                            let roiRect = Flux2InpaintingEngine.computeCIROIRect(for: job.stroke, extent: fullStyled.extent) else {
                                return nil
                            }
                            let zeroRect = CGRect(origin: .zero, size: roiRect.size)
                            let roiStyled = fullStyled
                                .cropped(to: roiRect)
                                .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                                .cropped(to: zeroRect)
                            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
                            return ImagePipeline.shared.context.createCGImage(roiStyled, from: zeroRect, format: .RGBA8, colorSpace: srgb)
                        }.value
                        self.flux2DebugSnapshot = rawSnap.withStyledComposite(styledROICG, summary: styleSummary)
                        self.refreshResidentEngineStatus()
                    }

                    // Notify Smart Enhance / ML Enhance to invalidate stale masks and re-analyze the healed image
                    self.invalidateAndRefreshSmartMLAfterHealingChange(for: job.photoID, url: url)
                    if self.samSelectionPhotoID == job.photoID {
                        self.samSelectionOverlayImage = nil
                        self.samSelectionBox = nil
                        self.samSelectionPhotoID = nil
                    }
                    if self.primaryPhotoID == job.photoID {
                        self.selectedHealingStrokeID = job.stroke.id
                    }
                    let engineName = isQwen ? "Qwen-2.1" : "FLUX.2"
                    let bgSuffix = (self.primaryPhotoID == job.photoID) ? "" : "（\(asset.fileName)）"
                    self.statusMessage = job.isReroll
                        ? "\(engineName) 重新生成完成\(bgSuffix) (seed \(job.stroke.seed))"
                        : "\(engineName) 生成修復完成\(bgSuffix)"
                    if self.primaryPhotoID != job.photoID {
                        self.showToast("\(engineName) 背景生成完成：\(asset.fileName)", icon: "sparkles")
                    }
                } else {
                    let engineName = isQwen ? "Qwen-2.1" : "FLUX.2"
                    self.statusMessage = "\(engineName) 生成失敗，請確認本機 MLX 環境"
                    self.showToast("\(engineName) 生成失敗", icon: "exclamationmark.triangle")
                }
            }
        }
    }

    public func cancelSD15Queue() {
        let hadWork = sd15WorkerTask != nil || sd15ActiveJob != nil || !sd15JobQueue.isEmpty
        Flux2InpaintingEngine.shared.cancelActiveProcess()
        QwenImageInpaintingEngine.shared.cancelActiveProcess()
        SeedVR2UpscalerEngine.shared.cancelActiveProcess()
        sd15WorkerTask?.cancel()
        sd15WorkerTask = nil
        sd15JobQueue.removeAll()
        sd15ActiveJob = nil
        sd15Progress = 0.0
        sd15StatusDetail = ""
        sd15StartedAt = nil
        samSelectionOverlayImage = nil
        samSelectionBox = nil
        samSelectionPhotoID = nil
        if hadWork {
            statusMessage = "已取消 SD 1.5 生成佇列"
        }
    }

    public func updateHealingStrokeSourceOffset(id: UUID, newOffset: HealingPoint) {
        updatePrimaryEdits(label: "調整修復取樣點") { edits in
            guard let idx = edits.healingStrokes.firstIndex(where: { $0.id == id }) else { return }
            edits.healingStrokes[idx].sourceOffset = newOffset
        }
    }

    public func deleteHealingStroke(id: UUID) {
        let targetID = primaryPhotoID
        updatePrimaryEdits(label: "刪除修復筆劃") { edits in
            edits.healingStrokes.removeAll { $0.id == id }
        }
        if selectedHealingStrokeID == id {
            selectedHealingStrokeID = nil
        }
        if let targetID {
            invalidateAndRefreshSmartMLAfterHealingChange(for: targetID, url: photoURLCache[targetID])
        }
    }

    public func undoLastHealingStroke() {
        guard let last = primaryPhoto?.edits.healingStrokes.last else { return }
        deleteHealingStroke(id: last.id)
    }

    public func clearAllHealingStrokes() {
        let targetID = primaryPhotoID
        cancelSD15Queue()
        guard !(primaryPhoto?.edits.healingStrokes.isEmpty ?? true) else { return }
        updatePrimaryEdits(label: "清除所有修復筆劃") { edits in
            edits.healingStrokes.removeAll()
        }
        selectedHealingStrokeID = nil
        customHealingSourcePoint = nil
        if let targetID {
            invalidateAndRefreshSmartMLAfterHealingChange(for: targetID, url: photoURLCache[targetID])
        }
    }

    /// Invalidates cached Smart Enhance & ML Enhance masks whenever healing strokes change on a photo,
    /// and automatically triggers a background re-analysis when Smart Enhance or ML Enhance is currently active
    /// so removed objects never leave ghost subject/depth masks behind.
    public func invalidateAndRefreshSmartMLAfterHealingChange(for photoID: UUID, url: URL?) {
        let resolvedURL: URL? = url ?? photoURLCache[photoID] ?? {
            guard let asset = photos.first(where: { $0.id == photoID }) else { return nil }
            return libraryRoot.appendingPathComponent(asset.relativePath)
        }()
        if let resolvedURL {
            SmartEnhanceEngine.shared.invalidate(for: resolvedURL)
            MLEnhanceEngine.shared.invalidate(for: resolvedURL)
        }
        guard primaryPhotoID == photoID,
              let asset = photos.first(where: { $0.id == photoID }) else {
            return
        }
        if asset.edits.mlEnhance.enabled && !isRunningMLEnhance {
            showToast("修復遮罩已更新，自動重算 ML 修圖遮罩...", icon: "brain")
            activateOrRerunMLEnhance(mode: .full, forceRerun: true)
        } else if asset.edits.smartEnhance.enabled && !isRunningSmartEnhance {
            showToast("修復遮罩已更新，自動重算智慧修圖遮罩...", icon: "bolt.fill")
            activateOrRerunSmartEnhance(forceRerun: true, applyPreset: false)
        }
    }

    public func adjustActiveBrushSize(delta: CGFloat) {
        if activeAITool == .healingBrush {
            healingBrushSize = max(4, min(160, healingBrushSize + delta))
            statusMessage = "修復筆刷大小：\(Int(healingBrushSize))pt (原圖 \(currentHealingBrushPhotoPixels)px)"
            flashHealingBrushPreview()
        } else if activeAITool == .inpaint {
            aiMaskBrushSize = max(8, min(80, aiMaskBrushSize + delta))
            statusMessage = "AI 塗抹筆刷大小：\(Int(aiMaskBrushSize))px"
        }
    }

    // Blocking ML Modal Progress State
    public var mlModalTaskTitle: String? = nil
    public var mlModalDetail: String? = nil
    public var mlModalProgress: Double? = nil
    private var mlModalTask: Task<Void, Never>?
    private var smartEnhanceTask: Task<Void, Never>?
    private var smartEnhanceToneBackupByPhotoID: [UUID: EditParameters] = [:]
    private var mlEnhanceTask: Task<Void, Never>?
    private var mlEnhanceBackupByPhotoID: [UUID: EditParameters] = [:]

    public var isGenerativeInpaintAvailable: Bool {
        AppleSiliconAIEngine.shared.isGenerativeInpaintAvailable
    }

    public var isGenerativeOutpaintAvailable: Bool {
        AppleSiliconAIEngine.shared.isGenerativeOutpaintAvailable
    }

    public var isVicLUTAvailable: Bool {
        AppleSiliconAIEngine.shared.isVicLUTAvailable
    }

    public var isSuperResModelAvailable: Bool {
        AppleSiliconAIEngine.shared.isSuperResModelAvailable
    }

    public var isSAMSelectionAvailable: Bool {
        SAM2CoreMLService.shared.isAvailable
    }

    public var isSmartEnhanceAvailable: Bool {
        SmartEnhanceEngine.isModelAvailable
    }

    public var isMLEnhanceAvailable: Bool {
        MLEnhanceEngine.isModelAvailable
    }

    private func clearMLModal() {
        mlModalTask = nil
        mlModalTaskTitle = nil
        mlModalDetail = nil
        mlModalProgress = nil
    }

    public func cancelMLModalTask() {
        mlModalTask?.cancel()
        mlModalTask = nil
        smartEnhanceTask?.cancel()
        smartEnhanceTask = nil
        clearMLModal()
        isGeneratingMask = false
        isRunningSmartEnhance = false
        isSearchingSimilar = false
        isIndexingSimilar = false
        similarSearchProgress = nil
        isRunningAITask = false
        isExporting = false
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
        statusMessage = "已取消模型運算"
        showToast("已取消模型運算", icon: "xmark.circle")
    }

    public func cancelSmartEnhance() {
        guard isRunningSmartEnhance || smartEnhanceTask != nil else { return }
        smartEnhanceTask?.cancel()
        smartEnhanceTask = nil
        mlModalTask?.cancel()
        mlModalTask = nil
        isRunningSmartEnhance = false
        clearMLModal()
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func cancelMLEnhance() {
        guard isRunningMLEnhance || mlEnhanceTask != nil || mlEnhanceProgress != nil else { return }
        mlEnhanceTask?.cancel()
        mlEnhanceTask = nil
        isRunningMLEnhance = false
        mlEnhanceProgress = nil
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
        statusMessage = "已取消 ML 修圖"
        showToast("已取消 ML 修圖", icon: "xmark.circle")
    }

    public var masksDirectory: URL? {
        catalog.map { VisionMaskService.masksDirectory(for: $0.libraryRoot) }
    }

    public var activeMaskOverlayCIImage: CIImage? {
        guard showMaskOverlay,
              let id = selectedMaskID,
              let layer = primaryPhoto?.edits.maskLayers.first(where: { $0.id == id }),
              let maskDir = masksDirectory else {
            return nil
        }
        let key = MaskOverlayCacheKey(
            maskID: id,
            fileName: layer.maskFileName,
            invert: layer.invert,
            feather: layer.feather,
            maskDirPath: maskDir.path
        )
        if cachedMaskOverlayKey == key, let cached = cachedMaskOverlayImage {
            return cached
        }
        guard var mask = VisionMaskService.loadMaskCIImage(fileName: layer.maskFileName, in: maskDir) else {
            return nil
        }
        if layer.invert {
            mask = mask.applyingFilter("CIColorInvert").cropped(to: mask.extent)
        }
        if layer.feather > 0.1 {
            let longEdge = max(mask.extent.width, mask.extent.height)
            let scaledRadius = layer.feather * Double(longEdge) / 2560.0
            if scaledRadius > 0.2 {
                mask = mask
                    .clampedToExtent()
                    .applyingGaussianBlur(sigma: scaledRadius)
                    .cropped(to: mask.extent)
            }
        }
        let cachedGPU = mask.insertingIntermediate(cache: true)
        cachedMaskOverlayKey = key
        cachedMaskOverlayImage = cachedGPU
        return cachedGPU
    }

    // Debug Performance Monitor (enabled by default)
    public var debugModeEnabled: Bool = true {
        didSet {
            if debugModeEnabled {
                SystemPerformanceMonitor.shared.startMonitoring()
            } else {
                SystemPerformanceMonitor.shared.stopMonitoring()
            }
        }
    }

    // Branching Persistent History Graph per Photo
    public var historyGraphs: [UUID: PhotoHistoryGraph] = [:]
    private var lastEditTimestamp: Date = .distantPast
    private var lastEditLabel: String = ""

    // Batch Grading Clipboard & Selective Sync
    public var copiedEdits: EditParameters?
    public var syncOptions: EditSyncOptions = .defaultLightAndColor

    // Import & Export State
    public var detectedCards: [URL] = []
    public var isScanningImport: Bool = false
    public var importSourceURL: URL?
    public var importExtensionFilter: ImportExtensionFilter = .cr3Only
    public var importCandidates: [ImportCandidate] = []
    public var showImportSheet: Bool = false
    public var showExportSheet: Bool = false
    public var isImporting: Bool = false
    public var importProgress: ImportProgress?
    private var importTask: Task<Void, Never>?
    public var isExporting: Bool = false
    public var statusMessage: String?

    // Library Maintenance & Cache
    public var libraryCacheMB: Double = 0.0
    public var lastCleanupSummary: String? = nil
    public var isCleaningLibrary: Bool = false

    // Library Duplicate Detection
    public var duplicateScanReport: DuplicateScanReport? = nil
    public var showDuplicateAlert: Bool = false
    public var isScanningDuplicates: Bool = false

    private struct BeforePreviewKey: Equatable {
        let photoID: UUID
        let longEdge: Int?
        let hdrPreview: Bool
    }

    private struct MaskOverlayCacheKey: Equatable {
        let maskID: UUID
        let fileName: String
        let invert: Bool
        let feather: Double
        let maskDirPath: String
    }

    private struct HistogramCacheKey: Equatable {
        let photoID: UUID
        let isBefore: Bool
        let hdrEnabled: Bool
        let edits: EditParameters
    }

    private static let folderDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    @ObservationIgnored private var suppressCollectionRebuild: Bool = false
    @ObservationIgnored private var cachedMaskOverlayKey: MaskOverlayCacheKey?
    @ObservationIgnored private var cachedMaskOverlayImage: CIImage?
    @ObservationIgnored private var lastHistogramKey: HistogramCacheKey?
    @ObservationIgnored private var lastTrashedPhotoIDs: [UUID] = []
    @ObservationIgnored private var trashedSizeTask: Task<Void, Never>?
    @ObservationIgnored private var photoIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var photoURLCache: [UUID: URL] = [:]
    @ObservationIgnored private var fileSizeTextCache: [UUID: String] = [:]
    @ObservationIgnored private var dirtyPrimaryEditsPhotoID: UUID?
    @ObservationIgnored private var pendingCoalescedHistoryNode: (photoID: UUID, node: HistoryNode)?
    @ObservationIgnored private var styleBaselineByPhotoID: [UUID: (edits: EditParameters, sceneBucket: String)] = [:]

    @ObservationIgnored private var previewRenderTask: Task<Void, Never>?
    @ObservationIgnored private var previewLoopGeneration: UInt64 = 0
    @ObservationIgnored private var photoSwitchCoalesceTask: Task<Void, Never>?
    @ObservationIgnored private var isPreviewLoopRunning: Bool = false
    @ObservationIgnored private var previewRenderDirty: Bool = false
    @ObservationIgnored private var previewRenderInteractive: Bool = false
    @ObservationIgnored private var settleHighResTask: Task<Void, Never>?
    @ObservationIgnored private var highResRenderTask: Task<Void, Never>?
    @ObservationIgnored private var beforeHighResRenderTask: Task<Void, Never>?
    @ObservationIgnored private var beforePreviewKey: BeforePreviewKey?
    @ObservationIgnored private var histogramTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var saveEditsTask: Task<Void, Never>?
    @ObservationIgnored private var saveCaptionTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCaptionSave: (id: UUID, caption: String)?
    @ObservationIgnored private var maintenanceTask: Task<Void, Never>?
    @ObservationIgnored private var toastDismissTask: Task<Void, Never>?
    @ObservationIgnored private var styleActionGeneration: Int = 0

    public init() {
        if debugModeEnabled {
            SystemPerformanceMonitor.shared.startMonitoring()
        }
    }

    public func bootstrap() async {
        if debugModeEnabled {
            SystemPerformanceMonitor.shared.startMonitoring()
        }
        applyResidentGenerativeEngineSelection()
        do {
            let store = try CatalogStore(libraryRoot: libraryRoot)
            self.catalog = store
            ImagePipeline.shared.configureDiskProxyCache(directory: store.proxiesDirectory)
            ImagePipeline.shared.refreshCacheBudget()
            self.photos = try await store.loadAllPhotos()
            self.photoURLCache.removeAll()
            self.fileSizeTextCache.removeAll()
            let savedID = UserDefaults.standard.string(forKey: Self.lastPrimaryPhotoDefaultsKey)
                .flatMap(UUID.init(uuidString:))
            let savedPhoto = savedID.flatMap { id in
                self.photos.first(where: { $0.id == id && !$0.isTrashed })
            }
            if let savedPhoto {
                batchCollectionUpdate {
                    self.viewingTrash = false
                    self.selectedDateFolder = Self.folderDateFormatter.string(from: savedPhoto.captureDate)
                }
                selectSinglePhoto(savedPhoto.id)
            } else {
                batchCollectionUpdate {
                    self.viewingTrash = false
                }
                if let latestDay = self.dateFolders.last {
                    self.selectedDateFolder = latestDay
                    if let first = self.filteredPhotos.first {
                        selectSinglePhoto(first.id)
                    }
                }
            }
            refreshMountedCards()
            runLibraryCleanup(silent: true)
            startPeriodicMaintenance()
        } catch {
            statusMessage = "初始化圖庫失敗：\(error.localizedDescription)"
        }
    }

    private func startPeriodicMaintenance() {
        maintenanceTask?.cancel()
        maintenanceTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(600))
                guard !Task.isCancelled else { return }
                runLibraryCleanup(silent: true)
            }
        }
    }

    public func runLibraryCleanup(silent: Bool = false) {
        guard let catalog, !isCleaningLibrary else { return }
        isCleaningLibrary = true
        Task {
            let reconciliation = await LibraryMaintenance.reconcileLibraryWithDisk(in: catalog)
            if reconciliation.didChange {
                if let reloaded = try? await catalog.loadAllPhotos() {
                    self.photos = reloaded
                    self.rebuildPhotoCollections()
                    if self.primaryPhotoID == nil, let first = self.filteredPhotos.first {
                        self.selectSinglePhoto(first.id)
                    }
                }
            }

            let report = await LibraryMaintenance.cleanupOrphanedArtifacts(in: catalog)
            let cacheMB = Double(report.totalCacheBytes) / (1024.0 * 1024.0)
            self.libraryCacheMB = cacheMB

            var notes: [String] = []
            if reconciliation.addedFromDisk > 0 {
                notes.append("補登 \(reconciliation.addedFromDisk) 張磁碟照片")
            }
            if reconciliation.removedMissingFromDisk > 0 {
                notes.append("移除 \(reconciliation.removedMissingFromDisk) 筆失蹤紀錄")
            }
            if report.removedFiles > 0 {
                let reclaimedMB = Double(report.reclaimedBytes) / (1024.0 * 1024.0)
                notes.append(String(format: "清理 %d 個孤立檔案 (釋放 %.1f MB)", report.removedFiles, reclaimedMB))
            }

            if !notes.isEmpty {
                let summary = notes.joined(separator: "、")
                self.lastCleanupSummary = summary
                if !silent || reconciliation.didChange {
                    self.statusMessage = String(format: "%@，目前快取 %.1f MB", summary, cacheMB)
                }
            } else {
                self.lastCleanupSummary = "目錄與資料庫一致（\(reconciliation.diskFileCount) 張）"
                if !silent {
                    self.statusMessage = String(format: "圖庫與資料夾一致（%d 張），快取 %.1f MB", reconciliation.diskFileCount, cacheMB)
                }
            }
            self.isCleaningLibrary = false
        }
    }

    public func updateCacheLimitGB(_ gb: Double) {
        ImagePipeline.cacheLimitGB = gb
        let maxBytes = ImagePipeline.maxCacheBytes
        guard let catalog else { return }
        Task {
            let report = await LibraryMaintenance.enforceCacheBudget(in: catalog, maxBytes: maxBytes)
            let cacheMB = Double(report.totalCacheBytes) / (1024.0 * 1024.0)
            self.libraryCacheMB = cacheMB
            if report.removedFiles > 0 {
                let reclaimedMB = Double(report.reclaimedBytes) / (1024.0 * 1024.0)
                self.lastCleanupSummary = String(
                    format: "已依快取上限清理 %d 個舊快取 (釋放 %.1f MB)",
                    report.removedFiles,
                    reclaimedMB
                )
            }
        }
    }

    public func scanForLibraryDuplicates() {
        guard let catalog, !isScanningDuplicates else { return }
        isScanningDuplicates = true
        statusMessage = "正在掃描圖庫中的重複照片..."

        Task {
            let report = await LibraryMaintenance.scanLibraryDuplicates(in: catalog)
            self.isScanningDuplicates = false
            if report.isEmpty {
                self.duplicateScanReport = nil
                self.showDuplicateAlert = false
                self.statusMessage = "圖庫中未發現重複照片"
            } else {
                self.duplicateScanReport = report
                self.showDuplicateAlert = true
                let mb = Double(report.reclaimableBytes) / (1024.0 * 1024.0)
                self.statusMessage = String(
                    format: "偵測到 %d 組共 %d 張重複照片（可釋放 %.1f MB）",
                    report.groups.count,
                    report.duplicateCount,
                    mb
                )
            }
        }
    }

    public func confirmResolveDuplicates() {
        guard let catalog, let report = duplicateScanReport, !isScanningDuplicates else { return }
        showDuplicateAlert = false
        duplicateScanReport = nil
        isScanningDuplicates = true
        statusMessage = "正在自動排除重複照片（保留較大檔）..."

        Task {
            let result = await LibraryMaintenance.resolveDuplicates(report, in: catalog)
            let removedIDs = Set(report.groups.flatMap { $0.duplicates.map(\.asset.id) })
            do {
                self.photos = try await catalog.loadAllPhotos()
            } catch {
                self.photos.removeAll { removedIDs.contains($0.id) }
            }
            for id in removedIDs {
                self.photoURLCache.removeValue(forKey: id)
                self.fileSizeTextCache.removeValue(forKey: id)
                self.historyGraphs.removeValue(forKey: id)
            }
            self.rebuildPhotoCollections()

            let remainingIDs = Set(self.photos.map(\.id))
            self.selectedPhotoIDs = self.selectedPhotoIDs.intersection(remainingIDs)
            if let refID = self.referencePhotoID, !remainingIDs.contains(refID) {
                self.referencePhotoID = nil
                self.referenceImage = nil
                self.showReferenceSplit = false
            }
            if let primaryID = self.primaryPhotoID, !remainingIDs.contains(primaryID) {
                if let fallback = self.filteredPhotos.first ?? self.photos.first {
                    self.selectSinglePhoto(fallback.id)
                } else {
                    self.selectedPhotoIDs.removeAll()
                    self.activatePrimaryPhoto(nil)
                }
            } else if let primaryID = self.primaryPhotoID,
                      let idx = self.photoIndexByID[primaryID],
                      idx < self.photos.count {
                self.activePrimaryPhoto = self.photos[idx]
                self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
            }

            let cacheBytes = await LibraryMaintenance.totalCacheSize(in: catalog)
            self.libraryCacheMB = Double(cacheBytes) / (1024.0 * 1024.0)

            let mb = Double(result.reclaimedBytes) / (1024.0 * 1024.0)
            self.statusMessage = String(
                format: "已自動排除 %d 張重複照片（釋放 %.1f MB，保留較大檔）",
                result.removedCount,
                mb
            )
            self.isScanningDuplicates = false
        }
    }

    public func refreshMountedCards() {
        detectedCards = PhotoImporter.detectMountedCards()
    }

    // MARK: - Computed Properties & Cached Collections

    private func batchCollectionUpdate(_ updates: () -> Void) {
        let previous = suppressCollectionRebuild
        suppressCollectionRebuild = true
        updates()
        suppressCollectionRebuild = previous
        if !suppressCollectionRebuild {
            rebuildPhotoCollections()
        }
    }

    nonisolated public static func matchesFuzzySearch(query: String, fileName: String, caption: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        let lowerName = fileName.lowercased()
        let lowerCaption = caption.lowercased()

        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for token in tokens {
            if token.contains("*") || token.contains("?") {
                var pattern = NSRegularExpression.escapedPattern(for: token)
                pattern = pattern.replacingOccurrences(of: "\\*", with: ".*")
                pattern = pattern.replacingOccurrences(of: "\\?", with: ".")
                if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                    let nameRange = NSRange(lowerName.startIndex..., in: lowerName)
                    let capRange = NSRange(lowerCaption.startIndex..., in: lowerCaption)
                    let mName = regex.firstMatch(in: lowerName, range: nameRange) != nil
                    let mCap = regex.firstMatch(in: lowerCaption, range: capRange) != nil
                    if !mName && !mCap { return false }
                    continue
                }
            }

            if lowerName.contains(token) || lowerCaption.contains(token) {
                continue
            }

            // Ordered subsequence fuzzy match (e.g. "v4688" matches "VIC_4688.CR3")
            func isSubsequence(_ needle: String, in haystack: String) -> Bool {
                var it = needle.makeIterator()
                guard var cur = it.next() else { return true }
                for ch in haystack {
                    if ch == cur {
                        if let next = it.next() {
                            cur = next
                        } else {
                            return true
                        }
                    }
                }
                return false
            }

            if !isSubsequence(token, in: lowerName) && !isSubsequence(token, in: lowerCaption) {
                return false
            }
        }
        return true
    }

    private func rebuildPhotoCollections() {
        var indexMap: [UUID: Int] = [:]
        indexMap.reserveCapacity(photos.count)
        var uniqueDates = Set<String>()
        var dateCounts: [String: Int] = [:]
        var filtered: [PhotoAsset] = []
        filtered.reserveCapacity(photos.count)
        var trashed: [PhotoAsset] = []
        var activeCount = 0

        let formatter = Self.folderDateFormatter
        let similarSet = similarPhotoIDs.map(Set.init)
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !trimmedQuery.isEmpty
        for (idx, photo) in photos.enumerated() {
            indexMap[photo.id] = idx
            if photo.isTrashed {
                trashed.append(photo)
                if viewingTrash && (!isSearching || Self.matchesFuzzySearch(query: trimmedQuery, fileName: photo.fileName, caption: photo.caption)) {
                    filtered.append(photo)
                }
                continue
            }

            activeCount += 1
            let dateStr = formatter.string(from: photo.captureDate)
            uniqueDates.insert(dateStr)
            dateCounts[dateStr, default: 0] += 1

            if viewingTrash { continue }
            if photo.rating < minimumRating { continue }
            if !isSearching, let dateFilter = selectedDateFolder, dateStr != dateFilter { continue }
            if isSearching && !Self.matchesFuzzySearch(query: trimmedQuery, fileName: photo.fileName, caption: photo.caption) {
                continue
            }
            if let similarSet, !similarSet.contains(photo.id) { continue }
            filtered.append(photo)
        }

        if !viewingTrash, let simIDs = similarPhotoIDs {
            var rank: [UUID: Int] = [:]
            rank.reserveCapacity(simIDs.count)
            for (i, id) in simIDs.enumerated() {
                rank[id] = i
            }
            filtered.sort { (rank[$0.id] ?? Int.max) < (rank[$1.id] ?? Int.max) }
        }

        photoIndexByID = indexMap
        dateFolders = uniqueDates.sorted(by: <)
        datePhotoCounts = dateCounts
        trashedPhotos = trashed
        activePhotoCount = activeCount
        filteredPhotos = filtered
        if selectionAnchorID == nil, let primaryPhotoID {
            selectionAnchorID = primaryPhotoID
        }
        refreshTrashedSizeIfNeeded(trashed: trashed)
        let newIDs = filtered.map(\.id)
        if !isImporting && newIDs != lastPreAnalyzePhotoIDs {
            lastPreAnalyzePhotoIDs = newIDs
            scheduleBackgroundPreAnalysis()
        }
    }

    public func cancelBackgroundPreAnalysis() {
        backgroundPreAnalyzeTask?.cancel()
        backgroundPreAnalyzeTask = nil
        backgroundPreAnalyzeStatus = nil
    }

    public func scheduleBackgroundPreAnalysis() {
        cancelBackgroundPreAnalysis()
        guard !viewingTrash, let catalog, !filteredPhotos.isEmpty else { return }
        guard SmartEnhanceEngine.isModelAvailable || MLEnhanceEngine.isModelAvailable else { return }

        let allVisible = filteredPhotos
        var ordered: [PhotoAsset] = []
        if let primaryID = primaryPhotoID, let idx = allVisible.firstIndex(where: { $0.id == primaryID }) {
            ordered.append(allVisible[idx])
            var offset = 1
            while ordered.count < min(60, allVisible.count) {
                let right = idx + offset
                let left = idx - offset
                if right < allVisible.count { ordered.append(allVisible[right]) }
                if ordered.count < min(60, allVisible.count), left >= 0 { ordered.append(allVisible[left]) }
                if right >= allVisible.count && left < 0 { break }
                offset += 1
            }
        } else {
            ordered = Array(allVisible.prefix(60))
        }
        let isHDR = hdrPreviewEnabled

        backgroundPreAnalyzeTask = Task(priority: .background) { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, let self else { return }

            func waitWhileForegroundBusy() async -> Bool {
                while !Task.isCancelled {
                    let busy = await MainActor.run {
                        self.isRunningSmartEnhance || self.isRunningMLEnhance || self.isRenderingPreview || self.isImporting
                    }
                    if !busy { return true }
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
                return false
            }

            if SmartEnhanceEngine.isModelAvailable {
                for photo in ordered {
                    guard await waitWhileForegroundBusy(), !Task.isCancelled else { return }
                    let url: URL
                    if let cachedURL = await MainActor.run(body: { self.photoURLCache[photo.id] }) {
                        url = cachedURL
                    } else {
                        url = await catalog.fileURL(for: photo)
                        await MainActor.run { self.photoURLCache[photo.id] = url }
                    }
                    if SmartEnhanceEngine.shared.cachedAnalysis(for: url) != nil { continue }

                    await MainActor.run {
                        self.backgroundPreAnalyzeStatus = "背景智慧預分析：\(photo.fileName)"
                    }
                    let baseCI: CIImage? = await Task.detached(priority: .background) {
                        ImagePipeline.shared.renderCIImage(
                            from: url,
                            edits: EditParameters(),
                            maxLongEdge: 768,
                            hdrEnabled: isHDR
                        )
                    }.value
                    guard !Task.isCancelled else { return }
                    if let baseCI {
                        _ = await SmartEnhanceEngine.shared.analyze(
                            url: url,
                            sourceImage: baseCI,
                            context: ImagePipeline.shared.context,
                            force: false
                        )
                    }
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }

            if MLEnhanceEngine.isModelAvailable && !ProcessInfo.processInfo.isLowPowerModeEnabled {
                let starred = ordered.filter { $0.rating >= 1 }
                for photo in starred {
                    guard await waitWhileForegroundBusy(), !Task.isCancelled else { return }
                    let url: URL
                    if let cachedURL = await MainActor.run(body: { self.photoURLCache[photo.id] }) {
                        url = cachedURL
                    } else {
                        url = await catalog.fileURL(for: photo)
                        await MainActor.run { self.photoURLCache[photo.id] = url }
                    }
                    if MLEnhanceEngine.shared.cachedAnalysis(for: url) != nil { continue }

                    await MainActor.run {
                        self.backgroundPreAnalyzeStatus = "背景 ML 預分析（★）：\(photo.fileName)"
                    }
                    var stage0Edits = EditParameters()
                    stage0Edits.exposure = photo.edits.exposure
                    stage0Edits.contrast = photo.edits.contrast
                    stage0Edits.highlights = photo.edits.highlights
                    stage0Edits.shadows = photo.edits.shadows
                    stage0Edits.whites = photo.edits.whites
                    stage0Edits.blacks = photo.edits.blacks
                    stage0Edits.temperatureShift = photo.edits.temperatureShift
                    stage0Edits.tintShift = photo.edits.tintShift
                    stage0Edits.vibrance = photo.edits.vibrance
                    stage0Edits.saturation = photo.edits.saturation
                    stage0Edits.selectedLook = .appleNative

                    let stage0CI: CIImage? = await Task.detached(priority: .background) {
                        ImagePipeline.shared.renderCIImage(
                            from: url,
                            edits: stage0Edits,
                            maxLongEdge: 1280,
                            hdrEnabled: isHDR
                        )
                    }.value
                    guard !Task.isCancelled else { return }
                    if let stage0CI {
                        _ = await MLEnhanceEngine.shared.analyze(
                            url: url,
                            sourceImage: stage0CI,
                            settings: photo.edits.mlEnhance,
                            mode: .full
                        )
                        await MainActor.run {
                            if self.primaryPhotoID == photo.id {
                                self.mlEnhanceAnalysisRevision &+= 1
                            }
                        }
                    }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }

            await MainActor.run {
                self.backgroundPreAnalyzeStatus = nil
            }
        }
    }

    private func refreshTrashedSizeIfNeeded(trashed: [PhotoAsset]) {
        let trashedIDs = trashed.map(\.id)
        guard trashedIDs != lastTrashedPhotoIDs else { return }
        lastTrashedPhotoIDs = trashedIDs
        trashedSizeTask?.cancel()
        if trashed.isEmpty {
            trashedSizeMB = 0.0
            return
        }
        let urls: [URL] = trashed.map { photo in
            photoURLCache[photo.id] ?? libraryRoot.appendingPathComponent(photo.relativePath)
        }
        trashedSizeTask = Task { [weak self] in
            let totalBytes = await Task.detached(priority: .utility) { () -> Int64 in
                var sum: Int64 = 0
                for url in urls {
                    if Task.isCancelled { return 0 }
                    let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    sum += Int64(bytes)
                }
                return sum
            }.value
            guard !Task.isCancelled, let self, self.lastTrashedPhotoIDs == trashedIDs else { return }
            self.trashedSizeMB = Double(totalBytes) / (1024.0 * 1024.0)
        }
    }

    public var activeScopeLabel: String {
        if viewingTrash { return "垃圾桶" }
        return selectedDateFolder ?? "全部"
    }

    public func selectDateScope(_ dateFolder: String?) {
        let wasViewingTrash = viewingTrash
        batchCollectionUpdate {
            viewingTrash = false
            selectedDateFolder = dateFolder
        }
        if wasViewingTrash || primaryPhotoID == nil || !filteredPhotos.contains(where: { $0.id == primaryPhotoID }) {
            if let first = filteredPhotos.first {
                selectSinglePhoto(first.id)
            } else {
                selectedPhotoIDs.removeAll()
                selectionAnchorID = nil
                activatePrimaryPhoto(nil)
            }
        }
    }

    public func enterTrashView() {
        viewingTrash = true
        if let first = filteredPhotos.first {
            selectSinglePhoto(first.id)
        } else {
            selectedPhotoIDs.removeAll()
            selectionAnchorID = nil
            activatePrimaryPhoto(nil)
        }
    }

    public func moveToTrash(targetID: UUID? = nil) {
        let rawTargets: Set<UUID>
        if let targetID {
            rawTargets = selectedPhotoIDs.contains(targetID) ? selectedPhotoIDs : [targetID]
        } else if !selectedPhotoIDs.isEmpty {
            rawTargets = selectedPhotoIDs
        } else if let primaryPhotoID {
            rawTargets = [primaryPhotoID]
        } else {
            return
        }

        let targetIDs = rawTargets.filter { id in
            guard let idx = photoIndexByID[id], idx < photos.count else { return false }
            return !photos[idx].isTrashed
        }
        guard !targetIDs.isEmpty else { return }

        let nextPhotoID = nextRemainingPhotoID(excluding: targetIDs)
        let now = Date()
        for id in targetIDs {
            if let idx = photoIndexByID[id], idx < photos.count {
                photos[idx].isTrashed = true
                photos[idx].trashedAt = now
            }
        }

        rebuildPhotoCollections()

        if let nextPhotoID {
            selectSinglePhoto(nextPhotoID)
        } else {
            selectedPhotoIDs.removeAll()
            selectionAnchorID = nil
            activatePrimaryPhoto(nil)
        }

        let idsArray = Array(targetIDs)
        let catalogRef = catalog
        Task {
            try? await catalogRef?.setTrashed(ids: idsArray, isTrashed: true)
        }
        showToast("已移至垃圾桶（可於垃圾桶復原）", icon: "trash")
    }

    public func restoreFromTrash(targetID: UUID? = nil) {
        let rawTargets: Set<UUID>
        if let targetID {
            rawTargets = selectedPhotoIDs.contains(targetID) ? selectedPhotoIDs : [targetID]
        } else if !selectedPhotoIDs.isEmpty {
            rawTargets = selectedPhotoIDs
        } else if let primaryPhotoID {
            rawTargets = [primaryPhotoID]
        } else {
            return
        }

        let targetIDs = rawTargets.filter { id in
            guard let idx = photoIndexByID[id], idx < photos.count else { return false }
            return photos[idx].isTrashed
        }
        guard !targetIDs.isEmpty else { return }

        let nextPhotoID = viewingTrash ? nextRemainingPhotoID(excluding: targetIDs) : nil
        for id in targetIDs {
            if let idx = photoIndexByID[id], idx < photos.count {
                photos[idx].isTrashed = false
                photos[idx].trashedAt = nil
            }
        }

        rebuildPhotoCollections()

        if viewingTrash {
            if let nextPhotoID {
                selectSinglePhoto(nextPhotoID)
            } else {
                selectedPhotoIDs.removeAll()
                selectionAnchorID = nil
                activatePrimaryPhoto(nil)
            }
        }

        let idsArray = Array(targetIDs)
        let catalogRef = catalog
        Task {
            try? await catalogRef?.setTrashed(ids: idsArray, isTrashed: false)
        }
        showToast("已從垃圾桶復原 \(targetIDs.count) 張照片", icon: "arrow.uturn.backward")
    }

    public func emptyTrash() {
        guard let catalog, !trashedPhotos.isEmpty else { return }
        let idsToDelete = trashedPhotos.map(\.id)
        let idSet = Set(idsToDelete)
        let trashedSnapshot = trashedPhotos
        let fallbackMB = trashedSizeMB

        Task {
            do {
                for photo in trashedSnapshot {
                    let url: URL
                    if let cached = self.photoURLCache[photo.id] {
                        url = cached
                    } else {
                        url = await catalog.fileURL(for: photo)
                    }
                    MLEnhanceEngine.shared.deleteDiskCache(for: url)
                    SmartEnhanceEngine.shared.invalidate(for: url)
                }
                let reclaimedBytes = try await catalog.permanentlyDeletePhotos(ids: idsToDelete)
                self.photos.removeAll { idSet.contains($0.id) }
                for id in idSet {
                    self.photoURLCache.removeValue(forKey: id)
                    self.fileSizeTextCache.removeValue(forKey: id)
                    self.historyGraphs.removeValue(forKey: id)
                }
                if let refID = self.referencePhotoID, idSet.contains(refID) {
                    self.referencePhotoID = nil
                    self.referenceImage = nil
                    self.showReferenceSplit = false
                }
                self.rebuildPhotoCollections()
                if let primaryID = self.primaryPhotoID, idSet.contains(primaryID) {
                    self.selectedPhotoIDs.removeAll()
                    self.selectionAnchorID = nil
                    self.activatePrimaryPhoto(nil)
                } else {
                    self.selectedPhotoIDs.subtract(idSet)
                }
                let report = await LibraryMaintenance.cleanupOrphanedArtifacts(in: catalog)
                self.libraryCacheMB = Double(report.totalCacheBytes) / (1024.0 * 1024.0)
                let totalReclaimed = reclaimedBytes + Int64(report.reclaimedBytes)
                let reclaimedMB = totalReclaimed > 0 ? Double(totalReclaimed) / (1024.0 * 1024.0) : fallbackMB
                self.showToast(String(format: "已清空垃圾桶，釋放 %.1f MB", reclaimedMB), icon: "trash.slash")
            } catch {
                self.statusMessage = "清空垃圾桶失敗：\(error.localizedDescription)"
            }
        }
    }

    private func nextRemainingPhotoID(excluding excluded: Set<UUID>) -> UUID? {
        let list = filteredPhotos
        guard !list.isEmpty else { return nil }
        let anchorIdx: Int
        if let primaryPhotoID, let idx = list.firstIndex(where: { $0.id == primaryPhotoID }) {
            anchorIdx = idx
        } else if let idx = list.firstIndex(where: { excluded.contains($0.id) }) {
            anchorIdx = idx
        } else {
            anchorIdx = 0
        }
        if anchorIdx + 1 < list.count {
            for idx in (anchorIdx + 1)..<list.count where !excluded.contains(list[idx].id) {
                return list[idx].id
            }
        }
        if anchorIdx > 0 {
            for idx in stride(from: anchorIdx - 1, through: 0, by: -1) where !excluded.contains(list[idx].id) {
                return list[idx].id
            }
        }
        return nil
    }

    private func flushPendingPrimaryEdits() {
        if let pending = pendingCoalescedHistoryNode {
            pendingCoalescedHistoryNode = nil
            if var graph = historyGraphs[pending.photoID],
               let curIdx = graph.nodes.firstIndex(where: { $0.id == pending.node.id }) {
                graph.nodes[curIdx] = pending.node
                historyGraphs[pending.photoID] = graph
            }
        }
        if let dirtyID = dirtyPrimaryEditsPhotoID,
           let active = activePrimaryPhoto,
           active.id == dirtyID,
           let idx = photoIndexByID[dirtyID],
           idx < photos.count,
           photos[idx].id == dirtyID {
            dirtyPrimaryEditsPhotoID = nil
            if photos[idx].edits != active.edits {
                photos[idx].edits = active.edits
            }
        } else {
            dirtyPrimaryEditsPhotoID = nil
        }
        if let pendingCaption = pendingCaptionSave {
            pendingCaptionSave = nil
            saveCaptionTask?.cancel()
            if let catalog {
                Task {
                    try? await catalog.updateCaption(id: pendingCaption.id, caption: pendingCaption.caption)
                }
            }
        }
    }

    public var primaryPhoto: PhotoAsset? {
        activePrimaryPhoto
    }

    /// Cached human-readable file size (e.g. "42.8 MB", "820 KB") per photo ID so SwiftUI body avoids repeated disk stat calls.
    public func fileSizeText(for photo: PhotoAsset) -> String? {
        if let cached = fileSizeTextCache[photo.id] {
            return cached.isEmpty ? nil : cached
        }
        let url = photoURLCache[photo.id]
            ?? (photo.linkedSourcePath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) })
            ?? libraryRoot.appendingPathComponent(photo.relativePath)
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        guard let bytes, bytes > 0 else {
            fileSizeTextCache[photo.id] = ""
            return nil
        }
        let formatted: String
        if bytes >= 1024 * 1024 * 1024 {
            formatted = String(format: "%.2f GB", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
        } else if bytes >= 1024 * 1024 {
            formatted = String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
        } else if bytes >= 1024 {
            formatted = String(format: "%.0f KB", Double(bytes) / 1024.0)
        } else {
            formatted = "\(bytes) B"
        }
        fileSizeTextCache[photo.id] = formatted
        return formatted
    }

    public func showToast(_ message: String, icon: String? = nil) {
        toastDismissTask?.cancel()
        toastMessage = message
        toastIcon = icon
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1350))
            guard !Task.isCancelled, let self else { return }
            self.toastMessage = nil
            self.toastIcon = nil
        }
    }

    public func isPhotoEdited(_ photo: PhotoAsset) -> Bool {
        if let active = activePrimaryPhoto, active.id == photo.id {
            return !active.edits.isDefault
        }
        if let idx = photoIndexByID[photo.id], idx < photos.count, photos[idx].id == photo.id {
            return !photos[idx].edits.isDefault
        }
        return !photo.edits.isDefault
    }

    public func photoEditCategories(_ photo: PhotoAsset) -> (toneColorStyle: Bool, geometryCrop: Bool, mlEnhanced: Bool, healed: Bool) {
        let edits: EditParameters
        if let active = activePrimaryPhoto, active.id == photo.id {
            edits = active.edits
        } else if let idx = photoIndexByID[photo.id], idx < photos.count, photos[idx].id == photo.id {
            edits = photos[idx].edits
        } else {
            edits = photo.edits
        }
        return (edits.hasToneColorOrStyleEdits, edits.hasGeometryOrCropEdits, edits.mlEnhance.enabled, !edits.healingStrokes.isEmpty)
    }

    public func editSummaryItems(for edits: EditParameters) -> [String] {
        var items: [String] = []
        let lang = AppLanguageManager.shared.language

        if let look = edits.selectedLook {
            items.append(L("風格 \(look.localizedTitle(for: lang))", "Look \(look.localizedTitle(for: lang))"))
        }
        if abs(edits.exposure) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("曝光", "Exp"), edits.exposure))
        }
        if abs(edits.contrast) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("對比", "Con"), edits.contrast))
        }
        if abs(edits.highlights) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("亮部", "Hi"), edits.highlights))
        }
        if abs(edits.shadows) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("暗部", "Sh"), edits.shadows))
        }
        if abs(edits.whites) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("白色", "Wh"), edits.whites))
        }
        if abs(edits.blacks) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("黑色", "Bl"), edits.blacks))
        }
        if abs(edits.temperatureShift) > 1.0 {
            items.append(String(format: "%@ %+.0fK", L("色溫", "WB"), edits.temperatureShift))
        }
        if abs(edits.tintShift) > 0.5 {
            items.append(String(format: "%@ %+.0f", L("色調", "Tint"), edits.tintShift))
        }
        if abs(edits.vibrance) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("鮮豔", "Vib"), edits.vibrance))
        }
        if abs(edits.saturation) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("飽和", "Sat"), edits.saturation))
        }
        if abs(edits.hueRotation) > 0.1 {
            items.append(String(format: "%@ %+.0f°", L("色相", "Hue"), edits.hueRotation))
        }
        if abs(edits.clarity) > 0.005 {
            items.append(String(format: "%@ %+.2f", L("清晰", "Clr"), edits.clarity))
        }
        if abs(edits.sharpness - 0.35) > 0.005 {
            items.append(String(format: "%@ %.2f", L("銳利", "Shp"), edits.sharpness))
        }
        if abs(edits.levelsBlack) > 0.005 || abs(edits.levelsGamma - 1.0) > 0.005 || abs(edits.levelsWhite - 1.0) > 0.005 {
            items.append(L("色階已調", "Levels"))
        }
        if edits.curvePoints != CurvePoint.defaultPoints
            || edits.curveRed != CurvePoint.defaultPoints
            || edits.curveGreen != CurvePoint.defaultPoints
            || edits.curveBlue != CurvePoint.defaultPoints {
            items.append(L("曲線已調", "Curve"))
        }
        if abs(edits.hdrHeadroom - 2.5) > 0.05 {
            items.append(String(format: "HDR %.1f", edits.hdrHeadroom))
        }
        if abs(edits.rotationDegrees) > 0.05 {
            items.append(String(format: "%@ %.1f°", L("旋轉", "Rot"), edits.rotationDegrees))
        }
        let turns = ((edits.quarterTurns % 4) + 4) % 4
        if turns != 0 {
            items.append("\(turns * 90)°")
        }
        if abs(edits.perspectiveVertical) > 0.005 || abs(edits.perspectiveHorizontal) > 0.005 {
            items.append(L("透視校正", "Upright"))
        }
        if edits.cropRect != nil {
            items.append(L("裁切", "Crop"))
        }
        if edits.aiDenoiseStrength > 0.01 {
            items.append(String(format: "%@ %d%%", L("AI降噪", "Denoise"), Int((edits.aiDenoiseStrength * 100).rounded())))
        }
        if edits.aiColorMatch != nil {
            items.append(L("色彩匹配", "Color Match"))
        }
        if !edits.aiInpaintStrokes.isEmpty || !edits.aiInpaintRegions.isEmpty {
            items.append(L("AI移除", "Inpaint"))
        }
        if edits.aiOutpaintPadding > 0.005 {
            items.append(L("AI擴圖", "Outpaint"))
        }
        if edits.lensBlur.enabled {
            items.append(L("景深", "Lens Blur"))
        }
        if !edits.maskLayers.isEmpty {
            items.append(L("遮罩 ×\(edits.maskLayers.count)", "Masks ×\(edits.maskLayers.count)"))
        }

        return items
    }

    private func syncActiveStyleButtonID(for edits: EditParameters?) {
        guard let edits else {
            activeStyleButtonID = ""
            return
        }
        if edits.mlEnhance.enabled {
            activeStyleButtonID = "mlEdit"
        } else if edits.smartEnhance.enabled {
            activeStyleButtonID = "smartEdit"
        } else if let look = edits.selectedLook {
            activeStyleButtonID = look.rawValue
        } else if edits.isDefault {
            activeStyleButtonID = "none"
        } else {
            activeStyleButtonID = ""
        }
    }

    public func swapDualScreens() {
        let msg = DualScreenWindowController.shared.swapScreens()
        statusMessage = msg
        showToast(msg, icon: "rectangle.2.swap")
    }

    public var referencePhoto: PhotoAsset? {
        guard let id = referencePhotoID else { return nil }
        if let idx = photoIndexByID[id], idx < photos.count, photos[idx].id == id {
            return photos[idx]
        }
        return photos.first(where: { $0.id == id })
    }

    public var selectedPhotos: [PhotoAsset] {
        photos.compactMap { photo -> PhotoAsset? in
            guard selectedPhotoIDs.contains(photo.id) else { return nil }
            if let active = activePrimaryPhoto, active.id == photo.id {
                return active
            }
            return photo
        }
    }

    // MARK: - Selection

    private func effectiveResolution(of photo: PhotoAsset) -> (width: Int, height: Int)? {
        guard photo.width > 0, photo.height > 0 else { return nil }
        let isOddTurn = ((photo.edits.quarterTurns % 2) + 2) % 2 == 1
        return isOddTurn ? (photo.height, photo.width) : (photo.width, photo.height)
    }

    private func activatePrimaryPhoto(_ id: UUID?) {
        let changed = (primaryPhotoID != id)
        let prevPhoto = activePrimaryPhoto
        if changed {
            // Do NOT cancel queued FLUX.2 / Qwen / ML jobs on photo switch; let them finish in background.
            flushPendingPrimaryEdits()
            recordLearnedPreferenceIfNeeded(for: activePrimaryPhoto ?? prevPhoto)
        }
        primaryPhotoID = id
        if let id {
            UserDefaults.standard.set(id.uuidString, forKey: Self.lastPrimaryPhotoDefaultsKey)
            if let idx = photoIndexByID[id], idx < photos.count, photos[idx].id == id {
                activePrimaryPhoto = photos[idx]
            } else {
                activePrimaryPhoto = photos.first(where: { $0.id == id })
            }
        } else {
            activePrimaryPhoto = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
        scheduleIdleAIPrefill(for: id)
        guard changed else {
            schedulePreviewRender()
            return
        }
        let sameResolution: Bool = {
            guard let prev = prevPhoto,
                  let next = activePrimaryPhoto,
                  let prevRes = effectiveResolution(of: prev),
                  let nextRes = effectiveResolution(of: next) else {
                return false
            }
            return prevRes.width == nextRes.width && prevRes.height == nextRes.height
        }()
        if !(sameResolution && zoomScale > 1.01) {
            zoomScale = 1.0
            panOffset = .zero
        }
        isCropping = false
        showBeforeAfter = false
        selectedMaskID = nil
        showMaskOverlay = false
        cachedMaskOverlayKey = nil
        cachedMaskOverlayImage = nil
        lastHistogramKey = nil
        stagedAIEdits = nil
        stagedAIActionLabels.removeAll()
        aiMaskStrokes.removeAll()
        aiMaskBox = nil
        beforePreviewImage = nil
        beforeCIImage = nil
        beforePreviewKey = nil
        photoSwitchCoalesceTask?.cancel()
        previewRenderTask?.cancel()
        isPreviewLoopRunning = false
        previewRenderDirty = false
        histogramTask?.cancel()
        prefetchTask?.cancel()
        highResRenderTask?.cancel()
        beforeHighResRenderTask?.cancel()
        settleHighResTask?.cancel()
        if let id {
            loadHistoryGraphIfNeeded(for: id)
            schedulePreviewRender(coalescePhotoSwitch: true)
            prefetchAdjacentPhotos(around: id)
        } else {
            previewCIImage = nil
            schedulePreviewRender()
        }
    }

    public func selectSinglePhoto(_ id: UUID) {
        cancelBackgroundPreAnalysis()
        // Keep user-initiated Smart Enhance / ML Enhance running in background across photo switches
        selectedPhotoIDs = [id]
        selectionAnchorID = id
        activatePrimaryPhoto(id)
    }

    public func selectRange(to id: UUID) {
        let list = filteredPhotos
        guard let targetIdx = list.firstIndex(where: { $0.id == id }) else {
            selectSinglePhoto(id)
            return
        }
        let anchorID = selectionAnchorID ?? primaryPhotoID ?? id
        guard let anchorIdx = list.firstIndex(where: { $0.id == anchorID }) else {
            selectSinglePhoto(id)
            return
        }
        let lower = min(anchorIdx, targetIdx)
        let upper = max(anchorIdx, targetIdx)
        selectedPhotoIDs = Set(list[lower...upper].map(\.id))
        selectionAnchorID = anchorID
        activatePrimaryPhoto(id)
        statusMessage = "已選取 \(selectedPhotoIDs.count) 張照片"
    }

    public func extendSelectionNext() {
        let list = filteredPhotos
        guard !list.isEmpty else { return }
        if selectionAnchorID == nil {
            selectionAnchorID = primaryPhotoID ?? list[0].id
        }
        if let current = primaryPhotoID,
           let idx = list.firstIndex(where: { $0.id == current }) {
            let nextIdx = min(list.count - 1, idx + 1)
            selectRange(to: list[nextIdx].id)
        } else {
            selectSinglePhoto(list[0].id)
        }
    }

    public func extendSelectionPrevious() {
        let list = filteredPhotos
        guard !list.isEmpty else { return }
        if selectionAnchorID == nil {
            selectionAnchorID = primaryPhotoID ?? list.last?.id
        }
        if let current = primaryPhotoID,
           let idx = list.firstIndex(where: { $0.id == current }) {
            let prevIdx = max(0, idx - 1)
            selectRange(to: list[prevIdx].id)
        } else if let last = list.last {
            selectSinglePhoto(last.id)
        }
    }

    private func loadHistoryGraphIfNeeded(for photoID: UUID) {
        guard historyGraphs[photoID] == nil, let catalog else { return }
        let currentEdits: EditParameters = {
            if let idx = photoIndexByID[photoID], idx < photos.count, photos[idx].id == photoID {
                return photos[idx].edits
            }
            return photos.first(where: { $0.id == photoID })?.edits ?? EditParameters()
        }()
        Task {
            if let loaded = try? await catalog.loadHistoryGraph(for: photoID) {
                self.historyGraphs[photoID] = loaded
                if let node = loaded.nodes.first(where: { $0.id == loaded.currentNodeID }),
                   let idx = self.photoIndexByID[photoID] ?? self.photos.firstIndex(where: { $0.id == photoID }),
                   idx < self.photos.count,
                   self.photos[idx].id == photoID {
                    self.photos[idx].edits = node.edits
                    if self.primaryPhotoID == photoID {
                        self.activePrimaryPhoto = self.photos[idx]
                        self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
                    }
                    self.schedulePreviewRender()
                }
            } else {
                let root = HistoryNode(photoID: photoID, parentID: nil, label: "原圖 (Initial)", edits: currentEdits)
                let graph = PhotoHistoryGraph(nodes: [root], currentNodeID: root.id, activeTipNodeID: root.id)
                self.historyGraphs[photoID] = graph
                try? await catalog.insertHistoryNode(root)
                try? await catalog.updateHistoryState(photoID: photoID, currentNodeID: root.id, activeTipNodeID: root.id)
            }
        }
    }

    public func selectNextPhoto() {
        let list = filteredPhotos
        guard !list.isEmpty else { return }
        if let current = primaryPhotoID,
           let idx = list.firstIndex(where: { $0.id == current }),
           idx + 1 < list.count {
            selectSinglePhoto(list[idx + 1].id)
        } else {
            selectSinglePhoto(list[0].id)
        }
    }

    public func selectPreviousPhoto() {
        let list = filteredPhotos
        guard !list.isEmpty else { return }
        if let current = primaryPhotoID,
           let idx = list.firstIndex(where: { $0.id == current }),
           idx - 1 >= 0 {
            selectSinglePhoto(list[idx - 1].id)
        } else if let last = list.last {
            selectSinglePhoto(last.id)
        }
    }

    public func toggleSelection(_ id: UUID) {
        if selectedPhotoIDs.contains(id) {
            selectedPhotoIDs.remove(id)
            if primaryPhotoID == id {
                let fallback = filteredPhotos.first(where: { selectedPhotoIDs.contains($0.id) })?.id ?? selectedPhotoIDs.first
                selectionAnchorID = fallback
                activatePrimaryPhoto(fallback)
            } else if selectionAnchorID == nil {
                selectionAnchorID = primaryPhotoID
            }
        } else {
            selectedPhotoIDs.insert(id)
            selectionAnchorID = id
            activatePrimaryPhoto(id)
        }
        if selectedPhotoIDs.count > 1 {
            statusMessage = "已選取 \(selectedPhotoIDs.count) 張照片"
        }
    }

    // MARK: - Zoom Controls

    public func zoomIn() {
        guard primaryPhoto != nil else { return }
        let next = min(8.0, ((zoomScale * 1.25) * 100).rounded() / 100)
        zoomScale = next
        scheduleHighResZoomRender()
    }

    public func zoomOut() {
        guard primaryPhoto != nil else { return }
        let next = max(1.0, ((zoomScale / 1.25) * 100).rounded() / 100)
        if next <= 1.01 {
            zoomScale = 1.0
            panOffset = .zero
        } else {
            zoomScale = next
        }
        scheduleHighResZoomRender()
    }

    public func resetZoom() {
        guard primaryPhoto != nil else { return }
        zoomScale = 1.0
        panOffset = .zero
        scheduleHighResZoomRender()
    }

    public func panBy(dx: CGFloat, dy: CGFloat) {
        guard primaryPhoto != nil, zoomScale > 1.01 else { return }
        panOffset = CGSize(
            width: panOffset.width + dx,
            height: panOffset.height + dy
        )
    }

    public func updatePrimaryCaption(_ text: String) {
        guard let id = primaryPhotoID,
              var active = activePrimaryPhoto,
              active.id == id else { return }
        guard active.caption != text else { return }
        active.caption = text
        activePrimaryPhoto = active
        if let idx = photoIndexByID[id], idx < photos.count, photos[idx].id == id {
            photos[idx].caption = text
        }
        pendingCaptionSave = (id, text)
        saveCaptionTask?.cancel()
        saveCaptionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, let catalog = self.catalog else { return }
            if self.pendingCaptionSave?.id == id {
                self.pendingCaptionSave = nil
            }
            try? await catalog.updateCaption(id: id, caption: text)
            self.scheduleMiniLibraryBackupIfLinked(photoID: id)
        }
    }

    public func selectAllFiltered() {
        let ids = filteredPhotos.map(\.id)
        guard !ids.isEmpty else { return }
        selectedPhotoIDs = Set(ids)
        if primaryPhotoID == nil || !selectedPhotoIDs.contains(primaryPhotoID!) {
            let first = ids.first
            selectionAnchorID = first
            activatePrimaryPhoto(first)
        } else {
            if selectionAnchorID == nil {
                selectionAnchorID = primaryPhotoID
            }
            schedulePreviewRender()
        }
        statusMessage = "已全選 \(ids.count) 張照片"
    }

    public func setAsReference(_ id: UUID) {
        referencePhotoID = id
        showReferenceSplit = true
        renderReferencePreview()
    }

    // MARK: - Ratings (1-5 Stars)

    public func setRating(_ rating: Int) {
        let clamped = min(5, max(0, rating))
        let targetIDs = selectedPhotoIDs.isEmpty ? (primaryPhotoID.map { [$0] } ?? []) : Array(selectedPhotoIDs)
        guard !targetIDs.isEmpty else { return }

        flushPendingPrimaryEdits()
        for id in targetIDs {
            if let idx = photoIndexByID[id], idx < photos.count, photos[idx].id == id {
                photos[idx].rating = clamped
                if id == primaryPhotoID {
                    activePrimaryPhoto?.rating = clamped
                }
            }
        }
        rebuildPhotoCollections()

        if clamped > 0 {
            showToast(L("★ \(clamped) 顆星", "★ \(clamped) Star\(clamped > 1 ? "s" : "")"), icon: "star.fill")
        } else {
            showToast(L("清除星等", "Cleared Rating"), icon: "star.slash")
        }

        Task {
            guard let catalog else { return }
            for id in targetIDs {
                try? await catalog.updateRating(id: id, rating: clamped)
            }
            for id in targetIDs {
                self.scheduleMiniLibraryBackupIfLinked(photoID: id)
            }
        }
    }

    // MARK: - Branching History Graph, Undo / Redo & Batch Sync

    public var currentHistoryGraph: PhotoHistoryGraph? {
        guard let id = primaryPhotoID else { return nil }
        return historyGraphs[id]
    }

    public var canUndo: Bool {
        guard let graph = currentHistoryGraph,
              let current = graph.nodes.first(where: { $0.id == graph.currentNodeID }) else {
            return false
        }
        return current.parentID != nil
    }

    public var canRedo: Bool {
        guard let graph = currentHistoryGraph else { return false }
        return nextRedoNode(in: graph) != nil
    }

    private func nextRedoNode(in graph: PhotoHistoryGraph) -> HistoryNode? {
        guard graph.currentNodeID != graph.activeTipNodeID else { return nil }
        var cursorID: UUID? = graph.activeTipNodeID
        while let cid = cursorID, let node = graph.nodes.first(where: { $0.id == cid }) {
            if node.parentID == graph.currentNodeID {
                return node
            }
            cursorID = node.parentID
        }
        return nil
    }

    public func updatePrimaryEdits(label: String = "調整參數", _ update: (inout EditParameters) -> Void) {
        guard let id = primaryPhotoID,
              var active = activePrimaryPhoto,
              active.id == id else { return }

        let previous = active.edits
        var next = previous
        update(&next)
        guard next != previous else { return }

        var graph = historyGraphs[id] ?? {
            let root = HistoryNode(photoID: id, parentID: nil, label: "原圖 (Initial)", edits: previous)
            return PhotoHistoryGraph(nodes: [root], currentNodeID: root.id, activeTipNodeID: root.id)
        }()

        let now = Date()
        let shouldCoalesce = (lastEditLabel == label) &&
                             (now.timeIntervalSince(lastEditTimestamp) < 1.2) &&
                             (graph.currentNodeID == graph.activeTipNodeID) &&
                             (graph.nodes.first(where: { $0.id == graph.currentNodeID })?.parentID != nil)

        let savedNode: HistoryNode
        if shouldCoalesce, let curIdx = graph.nodes.firstIndex(where: { $0.id == graph.currentNodeID }) {
            let existing = graph.nodes[curIdx]
            let updated = HistoryNode(
                id: existing.id,
                photoID: id,
                parentID: existing.parentID,
                label: label,
                edits: next,
                timestamp: now
            )
            // Defer historyGraphs mutation until idle settle to avoid triggering toolbar/history re-renders at 60-120Hz
            pendingCoalescedHistoryNode = (id, updated)
            savedNode = updated
        } else {
            flushPendingPrimaryEdits()
            if let fresh = historyGraphs[id] { graph = fresh }
            let newNode = HistoryNode(
                photoID: id,
                parentID: graph.currentNodeID,
                label: label,
                edits: next,
                timestamp: now
            )
            graph.nodes.append(newNode)
            graph.currentNodeID = newNode.id
            graph.activeTipNodeID = newNode.id
            historyGraphs[id] = graph
            savedNode = newNode
        }

        lastEditLabel = label
        lastEditTimestamp = now

        // Update only activePrimaryPhoto during rapid slider drags so filmstrip & sidebar do NOT re-render
        active.edits = next
        activePrimaryPhoto = active
        dirtyPrimaryEditsPhotoID = id
        validateSelectedMask()
        if next.selectedLook == nil && activeStyleButtonID == "none" && !next.isDefault {
            activeStyleButtonID = ""
        }

        requestPreviewRender(interactive: true)
        debouncedSaveEdits(id: id, edits: next, node: savedNode, currentID: graph.currentNodeID, tipID: graph.activeTipNodeID)
    }

    public func undo() {
        flushPendingPrimaryEdits()
        guard let id = primaryPhotoID,
              var graph = historyGraphs[id],
              let current = graph.nodes.first(where: { $0.id == graph.currentNodeID }),
              let parentID = current.parentID,
              let parentNode = graph.nodes.first(where: { $0.id == parentID }),
              let idx = photoIndexByID[id] ?? photos.firstIndex(where: { $0.id == id }) else { return }

        graph.currentNodeID = parentID
        historyGraphs[id] = graph
        photos[idx].edits = parentNode.edits
        activePrimaryPhoto = photos[idx]
        validateSelectedMask()
        syncActiveStyleButtonID(for: parentNode.edits)
        schedulePreviewRender()
        persistHistoryPointer(photoID: id, edits: parentNode.edits, currentID: parentID, tipID: graph.activeTipNodeID)
        showToast(L("復原：\(current.label)", "Undo: \(current.label)"), icon: "arrow.uturn.backward")
    }

    public func redo() {
        flushPendingPrimaryEdits()
        guard let id = primaryPhotoID,
              var graph = historyGraphs[id],
              let nextNode = nextRedoNode(in: graph),
              let idx = photoIndexByID[id] ?? photos.firstIndex(where: { $0.id == id }) else { return }

        graph.currentNodeID = nextNode.id
        historyGraphs[id] = graph
        photos[idx].edits = nextNode.edits
        activePrimaryPhoto = photos[idx]
        validateSelectedMask()
        syncActiveStyleButtonID(for: nextNode.edits)
        schedulePreviewRender()
        persistHistoryPointer(photoID: id, edits: nextNode.edits, currentID: nextNode.id, tipID: graph.activeTipNodeID)
        showToast(L("重做：\(nextNode.label)", "Redo: \(nextNode.label)"), icon: "arrow.uturn.forward")
    }

    public func jumpToHistoryNode(_ node: HistoryNode) {
        flushPendingPrimaryEdits()
        let id = node.photoID
        guard var graph = historyGraphs[id],
              let idx = photoIndexByID[id] ?? photos.firstIndex(where: { $0.id == id }) else { return }

        graph.currentNodeID = node.id
        // If jumping to a node not on the current activeTip lineage, update activeTip to deepest descendant of this node
        if nextRedoNode(in: graph) == nil && graph.activeTipNodeID != node.id {
            graph.activeTipNodeID = deepestDescendantID(from: node.id, in: graph.nodes)
        }
        historyGraphs[id] = graph
        photos[idx].edits = node.edits
        if primaryPhotoID == id {
            activePrimaryPhoto = photos[idx]
            validateSelectedMask()
            syncActiveStyleButtonID(for: node.edits)
        }
        schedulePreviewRender()
        persistHistoryPointer(photoID: id, edits: node.edits, currentID: node.id, tipID: graph.activeTipNodeID)
        showToast(L("已跳至：\(node.label)", "Jumped to: \(node.label)"), icon: "clock.arrow.circlepath")
    }

    private func deepestDescendantID(from rootID: UUID, in nodes: [HistoryNode]) -> UUID {
        var current = rootID
        while let child = nodes.last(where: { $0.parentID == current }) {
            current = child.id
        }
        return current
    }

    private func persistHistoryPointer(photoID: UUID, edits: EditParameters, currentID: UUID, tipID: UUID) {
        Task {
            guard let catalog else { return }
            try? await catalog.updateEdits(id: photoID, edits: edits)
            try? await catalog.updateHistoryState(photoID: photoID, currentNodeID: currentID, activeTipNodeID: tipID)
        }
    }

    private func debouncedSaveEdits(id: UUID, edits: EditParameters, node: HistoryNode, currentID: UUID, tipID: UUID) {
        saveEditsTask?.cancel()
        saveEditsTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self.flushPendingPrimaryEdits()
            guard let catalog else { return }
            try? await catalog.updateEdits(id: id, edits: edits)
            try? await catalog.insertHistoryNode(node)
            try? await catalog.updateHistoryState(photoID: id, currentNodeID: currentID, activeTipNodeID: tipID)
            self.scheduleMiniLibraryBackupIfLinked(photoID: id)
        }
    }

    // MARK: - Portable Mini Library (`<sourceFolder>/photos.vs`) Background Backup

    private var miniLibraryBackupTasks: [String: Task<Void, Never>] = [:]

    private func scheduleMiniLibraryBackupIfLinked(photoID: UUID) {
        if let active = activePrimaryPhoto, active.id == photoID, let folder = active.linkedSourceFolderURL {
            scheduleMiniLibraryBackup(for: folder)
            return
        }
        if let idx = photoIndexByID[photoID], idx < photos.count, let folder = photos[idx].linkedSourceFolderURL {
            scheduleMiniLibraryBackup(for: folder)
        }
    }

    /// Schedules a low-priority idle backup of all linked photos belonging to `folderURL`
    /// into `<folderURL>/photos.vs/` (edits manifest + local masks + FLUX.2/Qwen healing patches).
    public func scheduleMiniLibraryBackup(for folderURL: URL, delaySeconds: Double = 5.0) {
        let folderKey = folderURL.standardizedFileURL.path
        miniLibraryBackupTasks[folderKey]?.cancel()
        miniLibraryBackupTasks[folderKey] = Task { [weak self] in
            if delaySeconds > 0 {
                try? await Task.sleep(for: .seconds(delaySeconds))
            }
            guard !Task.isCancelled, let self else { return }
            self.flushPendingPrimaryEdits()
            let matchingAssets = self.photos.filter { asset in
                !asset.isTrashed && asset.linkedSourceFolderURL?.standardizedFileURL.path == folderKey
            }
            guard !matchingAssets.isEmpty else {
                self.miniLibraryBackupTasks.removeValue(forKey: folderKey)
                return
            }
            let localMasksDir = self.masksDirectory
            _ = await Task.detached(priority: .utility) {
                MiniLibraryStore.shared.backupFolderSync(
                    folderURL,
                    assets: matchingAssets,
                    localMasksDirectory: localMasksDir
                )
            }.value
            self.miniLibraryBackupTasks.removeValue(forKey: folderKey)
        }
    }

    public func copyEditsFromPrimary() {
        guard let primary = primaryPhoto else { return }
        copiedEdits = primary.edits
        statusMessage = "已複製「\(primary.fileName)」的調色與校正參數"
        showToast(L("已複製參數", "Copied Edits"), icon: "doc.on.doc")
    }

    public func pasteEditsToSelected(options: EditSyncOptions? = nil) {
        guard let sourceEdits = copiedEdits else { return }
        let opts = options ?? syncOptions
        guard opts.hasAnySelection else { return }
        applyEditsToSelected(sourceEdits, options: opts)
        statusMessage = L("已將所選參數套用至 \(selectedPhotoIDs.count) 張照片", "Applied selected edits to \(selectedPhotoIDs.count) photos")
        showToast(L("已貼上參數（\(selectedPhotoIDs.count) 張）", "Pasted Edits (\(selectedPhotoIDs.count))"), icon: "doc.on.clipboard")
    }

    public func syncPrimaryEditsToSelected(options: EditSyncOptions? = nil) {
        guard let primary = primaryPhoto else { return }
        let opts = options ?? syncOptions
        guard opts.hasAnySelection else { return }
        applyEditsToSelected(primary.edits, options: opts)
        statusMessage = L("已將「\(primary.fileName)」的所選參數批次同步至 \(selectedPhotoIDs.count) 張照片", "Synced selected edits from \(primary.fileName) to \(selectedPhotoIDs.count) photos")
        showToast(L("已同步參數至 \(selectedPhotoIDs.count) 張照片", "Synced Edits to \(selectedPhotoIDs.count) Photos"), icon: "arrow.triangle.2.circlepath")
    }

    public func resetPrimaryEdits() {
        styleActionGeneration &+= 1
        activeStyleButtonID = MasterLook.appleNative.rawValue
        updatePrimaryEdits(label: "重設全部") { edits in
            edits = EditParameters()
        }
    }

    public func resetLookAndTone() {
        cancelBackgroundPreAnalysis()
        cancelSmartEnhance()
        cancelMLEnhance()
        styleActionGeneration &+= 1
        if let asset = primaryPhoto, asset.edits.mlEnhance.enabled {
            mlEnhanceBackupByPhotoID[asset.id] = asset.edits
        }
        activeStyleButtonID = "none"
        smartEnhanceOverlay = .none
        mlEnhanceOverlay = .none
        updatePrimaryEdits(label: "無風格（原圖）") { edits in
            edits = ImagePipeline.shared.resetToneAndColor(preservingGeometryFrom: edits)
            edits.selectedLook = nil
            edits.styleIntensity = 1.0
            edits.smartEnhance.enabled = false
            edits.mlEnhance.enabled = false
            edits.aiColorMatch = nil
            edits.aiColorMatchSourceId = nil
        }
        statusMessage = "已切換為無風格（純淨 RAW 原圖，關閉 Apple 優化）"
        showToast("已切換為無風格（原圖）", icon: "arrow.counterclockwise")
    }

    // MARK: - Per-Section Reset & Auto

    public func resetLight() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "重設光影") { e in
            e.exposure = 0; e.contrast = 0; e.highlights = 0
            e.shadows = 0; e.whites = 0; e.blacks = 0
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func autoLight() {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        Task {
            let url = await catalog.fileURL(for: asset)
            let base = asset.edits
            let auto = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoTone(from: url, baseEdits: base)
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            self.updatePrimaryEdits(label: "自動光影") { e in
                e.exposure = auto.exposure
                e.contrast = auto.contrast
                e.highlights = auto.highlights
                e.shadows = auto.shadows
                e.whites = auto.whites
                e.blacks = auto.blacks
            }
            self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
        }
    }

    public func resetColor() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "重設色彩") { e in
            e.temperatureShift = 0; e.tintShift = 0
            e.vibrance = 0; e.saturation = 0
            e.hueRotation = 0.0
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func autoColor() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "自動色彩") { e in
            e.temperatureShift = 0
            e.tintShift = 0
            e.vibrance = 0.16
            e.saturation = 0.04
            e.hueRotation = 0.0
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func resetLevelsAndCurve() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "重設色階與曲線") { e in
            e.levelsBlack = 0; e.levelsGamma = 1.0; e.levelsWhite = 1.0
            e.curvePoints = CurvePoint.defaultPoints
            e.curveRed = CurvePoint.defaultPoints
            e.curveGreen = CurvePoint.defaultPoints
            e.curveBlue = CurvePoint.defaultPoints
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func autoLevels() {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        Task {
            let url = await catalog.fileURL(for: asset)
            let base = asset.edits
            let auto = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoLevels(from: url, baseEdits: base)
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            self.updatePrimaryEdits(label: "自動色階") { e in
                e.levelsBlack = auto.levelsBlack
                e.levelsGamma = auto.levelsGamma
                e.levelsWhite = auto.levelsWhite
                e.selectedLook = nil
            }
            self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
        }
    }

    public func resetDetail() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "重設細節") { e in
            e.clarity = 0; e.sharpness = 0.35
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func autoDetail() {
        styleActionGeneration &+= 1
        updatePrimaryEdits(label: "自動細節") { e in
            e.clarity = 0.14; e.sharpness = 0.45
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
    }

    public func resetHDR() {
        updatePrimaryEdits(label: "重設 HDR") { e in
            e.hdrHeadroom = 2.5
        }
    }

    public func resetLensBlur() {
        isPickingFocusPoint = false
        updatePrimaryEdits(label: "重設鏡頭景深") { e in
            e.lensBlur = LensBlurConfig()
        }
    }

    public func pickFocusPoint(at normalizedPoint: CGPoint) {
        isPickingFocusPoint = false
        guard let asset = primaryPhoto, let catalog else { return }
        let targetID = asset.id
        let lensEnabled = asset.edits.lensCorrectionEnabled
        let clampedX = max(0.0, min(1.0, Double(normalizedPoint.x)))
        let clampedY = max(0.0, min(1.0, Double(normalizedPoint.y)))
        let clampedPoint = CGPoint(x: clampedX, y: clampedY)
        mlModalTaskTitle = "正在計算景深對焦圖"
        mlModalDetail = "使用 Core ML 深度估測模型分析對焦平面..."
        mlModalProgress = nil

        mlModalTask?.cancel()
        mlModalTask = Task {
            defer {
                self.clearMLModal()
                self.mlModalTask = nil
            }
            let url: URL
            if let cached = photoURLCache[targetID] {
                url = cached
            } else {
                let resolved = await catalog.fileURL(for: asset)
                self.photoURLCache[targetID] = resolved
                url = resolved
            }
            guard !Task.isCancelled else { return }

            let sampledDepth = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.sampleFocusDepth(
                    from: url,
                    at: clampedPoint,
                    lensCorrectionEnabled: lensEnabled
                )
            }.value

            guard !Task.isCancelled, self.primaryPhotoID == targetID else { return }

            self.updatePrimaryEdits(label: "設定景深對焦") { e in
                e.lensBlur.enabled = true
                e.lensBlur.focusX = clampedX
                e.lensBlur.focusY = clampedY
                if let sampledDepth {
                    e.lensBlur.focusDepth = max(0.0, min(1.0, sampledDepth))
                }
            }

            if let sampledDepth {
                let pct = Int((max(0.0, min(1.0, sampledDepth)) * 100).rounded())
                self.showToast(
                    L("已設定景深對焦（深度 \(pct)%）", "Lens Blur Focus Set (\(pct)%)"),
                    icon: "camera.aperture"
                )
            } else {
                self.showToast(
                    L("已設定景深對焦", "Lens Blur Focus Set"),
                    icon: "camera.aperture"
                )
            }
        }
    }

    public func resetGeometry() {
        updatePrimaryEdits(label: "重設空間與裁切") { e in
            e.lensCorrectionEnabled = true
            e.lensDistortion = 0; e.lensVignette = 0
            e.perspectiveVertical = 0; e.perspectiveHorizontal = 0
            e.rotationDegrees = 0; e.quarterTurns = 0
            e.cropRect = nil; e.cropAspectRatio = .free
        }
    }

    public func applyAutoGeometry() {
        guard let asset = primaryPhoto, let catalog, !isComputingAutoGeometry else { return }
        let targetID = asset.id
        let lensEnabled = asset.edits.lensCorrectionEnabled
        isComputingAutoGeometry = true
        statusMessage = L("正在分析畫面水平與垂直透視...", "Analyzing horizon & vertical perspective...")

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAutoGeometry(from: url, lensCorrectionEnabled: lensEnabled)
            }.value
            self.isComputingAutoGeometry = false
            guard self.primaryPhotoID == targetID else { return }

            self.updatePrimaryEdits(label: "自動空間校正") { edits in
                edits.rotationDegrees = max(-45, min(45, result.rotationDegrees))
                edits.perspectiveVertical = max(-1, min(1, result.perspectiveVertical))
                edits.perspectiveHorizontal = max(-1, min(1, result.perspectiveHorizontal))
            }
            self.statusMessage = result.summary
            self.showToast(result.summary, icon: "wand.and.rays")
        }
    }

    public func applyAIRecommendation() {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        let base = asset.edits
        let isHDR = hdrPreviewEnabled
        let meta = PhotoImporter.ExtractedMetadata(
            captureDate: asset.captureDate,
            cameraModel: asset.cameraModel,
            lensModel: asset.lensModel,
            iso: asset.iso,
            shutterSpeed: asset.shutterSpeed,
            aperture: asset.aperture,
            focalLength: asset.focalLength,
            width: asset.width,
            height: asset.height
        )
        activeStyleButtonID = "aiRecommend"
        statusMessage = L("正在進行 AI 影像分析與參數建議...", "Analyzing image for AI suggestions...")

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.computeAIRecommendedEditsWithSceneBucket(
                    from: url,
                    metadata: meta,
                    currentEdits: base,
                    hdrEnabled: isHDR
                )
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            self.updatePrimaryEdits(label: "AI 建議") { edits in
                edits = result.edits
            }
            self.styleBaselineByPhotoID[targetID] = (result.edits, result.sceneBucket)
            self.activeStyleButtonID = "aiRecommend"
            self.statusMessage = result.summary
            self.showToast(L("已套用 AI 建議", "Applied AI Suggestion"), icon: "sparkles")
        }
    }

    public var customStylesRevision: Int = 0
    public var showStyleEditorMode: Bool = false
    public var isRunningSmartEnhance: Bool = false
    public var smartEnhanceOverlay: SmartEnhanceOverlayMode = .none {
        didSet {
            if oldValue != smartEnhanceOverlay {
                requestPreviewRender(interactive: true)
            }
        }
    }

    public var isRunningMLEnhance: Bool = false
    public var mlEnhanceProgress: MLEnhanceProgressState? = nil
    public var mlEnhanceOverlay: MLEnhanceDebugOverlay = .none {
        didSet {
            if oldValue != mlEnhanceOverlay {
                requestPreviewRender(interactive: true)
            }
        }
    }
    public var mlEnhanceAnalysisRevision: Int = 0

    public var currentMLEnhanceAnalysis: MLEnhanceAnalysis? {
        let _ = mlEnhanceAnalysisRevision
        guard let asset = primaryPhoto else { return nil }
        let url = photoURLCache[asset.id] ?? libraryRoot.appendingPathComponent(asset.relativePath)
        return MLEnhanceEngine.shared.cachedAnalysis(for: url)
    }

    public var experienceSampleCount: Int {
        VicPreferenceLearner.shared.totalAbstractSamples
    }

    public func notifyCustomStylesChanged() {
        customStylesRevision &+= 1
    }

    public func applyCustomAbstractStyle(_ style: CustomAbstractStyle) {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        let isHDR = hdrPreviewEnabled
        activeStyleButtonID = "custom_\(style.slotIndex)"
        statusMessage = "正在套用自訂風格「\(style.name)」..."

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) { () -> (edits: EditParameters, summary: String, bucket: String) in
                let sourceKind: ImageSourceKind = ImagePipeline.isRawURL(url) ? .linearRAW : .developedSDR
                let baseImage = ImagePipeline.shared.renderCIImage(
                    from: url,
                    edits: EditParameters(),
                    maxLongEdge: 512,
                    hdrEnabled: isHDR
                )
                let stats: ImageAnalysisStats = baseImage.map {
                    AdaptiveStyleEngine.analyze(linearImage: $0, url: url, metadata: nil, context: ImagePipeline.shared.context)
                } ?? .fallback(sourceKind: sourceKind)
                let solved = VicPreferenceLearner.shared.synthesizeEdits(
                    for: stats,
                    target: style.target,
                    styleName: style.name,
                    hdrEnabled: isHDR
                )
                return (solved.edits, solved.summary, VicPreferenceLearner.sceneBucket(for: stats))
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            self.updatePrimaryEdits(label: "風格：\(style.name)") { edits in
                edits.exposure = result.edits.exposure
                edits.contrast = result.edits.contrast
                edits.highlights = result.edits.highlights
                edits.shadows = result.edits.shadows
                edits.whites = result.edits.whites
                edits.blacks = result.edits.blacks
                edits.temperatureShift = result.edits.temperatureShift
                edits.tintShift = result.edits.tintShift
                edits.vibrance = result.edits.vibrance
                edits.saturation = result.edits.saturation
                edits.selectedLook = nil
            }
            self.styleBaselineByPhotoID[targetID] = (result.edits, result.bucket)
            self.activeStyleButtonID = "custom_\(style.slotIndex)"
            self.statusMessage = result.summary
            self.showToast("已套用自訂風格「\(style.name)」", icon: "wand.and.stars")
        }
    }

    /// Apply the user's learned abstract "經驗" style by dynamically solving per-photo parameters
    /// so the current image reaches the learned visual signature.
    public func applyExperienceStyle() {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        let isHDR = hdrPreviewEnabled
        activeStyleButtonID = "experience"
        statusMessage = "正在分析影像並套用「經驗」風格..."

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) { () -> (edits: EditParameters, summary: String, bucket: String) in
                let sourceKind: ImageSourceKind = ImagePipeline.isRawURL(url) ? .linearRAW : .developedSDR
                let baseImage = ImagePipeline.shared.renderCIImage(
                    from: url,
                    edits: EditParameters(),
                    maxLongEdge: 512,
                    hdrEnabled: isHDR
                )
                let stats: ImageAnalysisStats
                if let img = baseImage {
                    stats = AdaptiveStyleEngine.analyze(linearImage: img, url: url, metadata: nil, context: ImagePipeline.shared.context)
                } else {
                    stats = .fallback(sourceKind: sourceKind)
                }
                let solved = VicPreferenceLearner.shared.synthesizeExperienceEdits(for: stats, hdrEnabled: isHDR)
                let bucket = VicPreferenceLearner.sceneBucket(for: stats)
                return (solved.edits, solved.summary, bucket)
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            self.updatePrimaryEdits(label: "經驗風格") { edits in
                // Only apply tone/color style fields; preserve spatial geometry, crop, lens correction, detail, and masks!
                edits.exposure = result.edits.exposure
                edits.contrast = result.edits.contrast
                edits.highlights = result.edits.highlights
                edits.shadows = result.edits.shadows
                edits.whites = result.edits.whites
                edits.blacks = result.edits.blacks
                edits.temperatureShift = result.edits.temperatureShift
                edits.tintShift = result.edits.tintShift
                edits.vibrance = result.edits.vibrance
                edits.saturation = result.edits.saturation
                edits.selectedLook = nil
            }
            self.styleBaselineByPhotoID[targetID] = (result.edits, result.bucket)
            self.activeStyleButtonID = "experience"
            self.statusMessage = result.summary
            self.showToast("已套用「經驗」風格", icon: "brain.head.profile")
        }
    }

    public func activateOrRerunSmartEnhance(forceRerun: Bool = false, applyPreset: Bool = true) {
        guard !isRunningSmartEnhance, let asset = primaryPhoto, let catalog else { return }
        guard isSmartEnhanceAvailable else {
            statusMessage = "無法啟動智慧修圖：請先於 AI 模型管理員下載 DepthAnythingV2Small 模型"
            showToast("請先下載 DepthAnythingV2Small 模型以啟用智慧修圖", icon: "exclamationmark.triangle")
            return
        }
        if asset.edits.mlEnhance.enabled {
            mlEnhanceBackupByPhotoID[asset.id] = asset.edits
        }
        mlEnhanceOverlay = .none
        cancelBackgroundPreAnalysis()
        cancelSmartEnhance()
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        let isHDR = hdrPreviewEnabled
        let existing = asset.edits.smartEnhance

        isRunningSmartEnhance = true
        activeStyleButtonID = "smartEdit"
        statusMessage = "正在執行智慧修圖 Stage A（ANE / Guided Filter 遮罩與水平分析）..."

        let task = Task {
            let url = await catalog.fileURL(for: asset)
            guard !Task.isCancelled else {
                self.isRunningSmartEnhance = false
                self.smartEnhanceTask = nil
                self.clearMLModal()
                return
            }

            let needsAnalysis = forceRerun || SmartEnhanceEngine.shared.cachedAnalysis(for: url) == nil
            if needsAnalysis {
                self.mlModalTaskTitle = "正在執行智慧修圖"
                self.mlModalDetail = "使用 ANE 與 Metal Guided Filter 分析地平線、深度、主體與膚色遮罩..."
                self.mlModalProgress = 0.25
            }

            var smartBaseEdits = EditParameters()
            smartBaseEdits.lensCorrectionEnabled = asset.edits.lensCorrectionEnabled
            smartBaseEdits.lensDistortion = asset.edits.lensDistortion
            smartBaseEdits.perspectiveVertical = asset.edits.perspectiveVertical
            smartBaseEdits.perspectiveHorizontal = asset.edits.perspectiveHorizontal
            smartBaseEdits.rotationDegrees = asset.edits.rotationDegrees
            smartBaseEdits.quarterTurns = asset.edits.quarterTurns
            smartBaseEdits.cropRect = asset.edits.cropRect
            smartBaseEdits.healingStrokes = asset.edits.healingStrokes
            let smartLensModel = asset.lensModel
            let smartFocalLength = asset.focalLength
            let baseCI = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.renderCIImage(
                    from: url,
                    edits: smartBaseEdits,
                    maxLongEdge: 1024,
                    hdrEnabled: isHDR,
                    lensModel: smartLensModel,
                    focalLength: smartFocalLength
                )
            }.value
            guard !Task.isCancelled else {
                self.isRunningSmartEnhance = false
                self.smartEnhanceTask = nil
                self.clearMLModal()
                return
            }

            if needsAnalysis {
                self.mlModalProgress = 0.65
            }

            let analysis: SmartEnhanceAnalysis
            if let baseCI {
                analysis = await SmartEnhanceEngine.shared.analyze(
                    url: url,
                    sourceImage: baseCI,
                    context: ImagePipeline.shared.context,
                    force: forceRerun,
                    onProgress: { [weak self] progress, detail in
                        guard needsAnalysis else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.isRunningSmartEnhance else { return }
                            self.mlModalProgress = progress
                            self.mlModalDetail = detail
                        }
                    }
                )
            } else {
                analysis = SmartEnhanceAnalysis()
            }

            guard !Task.isCancelled, self.styleActionGeneration == gen else {
                self.isRunningSmartEnhance = false
                self.smartEnhanceTask = nil
                self.clearMLModal()
                return
            }

            let preset = existing.preset
            let intensity = existing.styleIntensity
            let savedBackup = (!forceRerun) ? self.smartEnhanceToneBackupByPhotoID[targetID] : nil
            self.updatePhotoEdits(for: targetID, label: forceRerun ? "重新智慧修圖" : "智慧修圖") { edits in
                if let backup = savedBackup {
                    edits.exposure = backup.exposure
                    edits.contrast = backup.contrast
                    edits.highlights = backup.highlights
                    edits.shadows = backup.shadows
                    edits.whites = backup.whites
                    edits.blacks = backup.blacks
                    edits.temperatureShift = backup.temperatureShift
                    edits.tintShift = backup.tintShift
                    edits.vibrance = backup.vibrance
                    edits.saturation = backup.saturation
                    edits.hueRotation = backup.hueRotation
                    var next = backup.smartEnhance
                    next.enabled = true
                    next.autoLevelDegrees = analysis.autoLevelDegrees
                    edits.smartEnhance = next
                } else {
                    var next: SmartEnhanceSettings
                    if applyPreset {
                        next = preset.buildSettings(intensity: intensity)
                        next.autoLevelEnabled = existing.autoLevelEnabled
                    } else {
                        next = existing
                        next.enabled = true
                    }
                    next.autoLevelDegrees = analysis.autoLevelDegrees
                    edits.smartEnhance = next
                }
                edits.mlEnhance.enabled = false
                edits.selectedLook = nil
            }

            self.isRunningSmartEnhance = false
            self.smartEnhanceTask = nil
            self.clearMLModal()
            if self.primaryPhotoID == targetID {
                self.activeStyleButtonID = "smartEdit"
                self.scheduleHistogramRender()
            }
            self.statusMessage = String(
                format: "智慧修圖就緒：水平 %.1f°、人臉 %d 個（ANE + Guided Filter）",
                analysis.autoLevelDegrees, analysis.faceCount
            )
            self.showToast(self.primaryPhotoID == targetID ? "已啟用智慧修圖" : "背景智慧修圖完成：\(asset.fileName)", icon: "bolt.fill")
        }
        smartEnhanceTask = task
        mlModalTask = task
    }

    public func selectSmartEnhancePreset(_ preset: SmartEnhanceStylePreset) {
        guard let asset = primaryPhoto else { return }
        let current = asset.edits.smartEnhance
        let intensity = current.styleIntensity
        updatePrimaryEdits(label: "智慧修圖：\(preset.displayName)") { edits in
            var next = preset.buildSettings(intensity: intensity)
            next.autoLevelEnabled = current.autoLevelEnabled
            next.autoLevelDegrees = current.autoLevelDegrees
            edits.smartEnhance = next
            edits.selectedLook = nil
        }
        activeStyleButtonID = "smartEdit"
    }

    private func applyCachedMLEnhance(
        _ cached: MLEnhanceAnalysis,
        targetID: UUID,
        existing: MLEnhanceSettings
    ) {
        let savedBackup = !existing.enabled ? mlEnhanceBackupByPhotoID[targetID] : nil
        updatePrimaryEdits(label: "ML 修圖（快取）") { edits in
            if let backup = savedBackup {
                edits.mlEnhance = backup.mlEnhance
                edits.mlEnhance.enabled = true
            } else {
                var next = existing
                next.enabled = true
                if next.lastRecommendation == nil {
                    next.apply(cached.recommendation)
                }
                edits.mlEnhance = next
            }
            edits.smartEnhance.enabled = false
            edits.selectedLook = nil
        }
        mlEnhanceAnalysisRevision &+= 1
        activeStyleButtonID = "mlEdit"
        scheduleHistogramRender()
        statusMessage = "已載入快取的 ML 修圖：" + cached.recommendation.diagnosisSummary
    }

    public func activateOrRerunMLEnhance(mode: MLEnhanceRerunMode = .full, forceRerun: Bool = false) {
        guard !isRunningMLEnhance, let asset = primaryPhoto, let catalog else { return }
        guard isMLEnhanceAvailable else {
            statusMessage = "無法啟動 ML 修圖：請確認模型已放置於 ~/Library/Application Support/R5Studio/Models/"
            showToast("缺少 ML 修圖模型（SegFormer / RMBG-2 / DepthAnything）", icon: "exclamationmark.triangle")
            return
        }
        cancelBackgroundPreAnalysis()
        cancelSmartEnhance()
        cancelMLEnhance()
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        let isHDR = hdrPreviewEnabled
        let existing = asset.edits.mlEnhance

        if mode == .full && !forceRerun {
            let candidateURL = photoURLCache[targetID] ?? libraryRoot.appendingPathComponent(asset.relativePath)
            if let cached = MLEnhanceEngine.shared.cachedAnalysis(for: candidateURL) {
                applyCachedMLEnhance(cached, targetID: targetID, existing: existing)
                return
            }
        }

        let task = Task {
            let url = await catalog.fileURL(for: asset)
            self.photoURLCache[targetID] = url
            guard !Task.isCancelled, self.styleActionGeneration == gen else {
                self.isRunningMLEnhance = false
                self.mlEnhanceProgress = nil
                self.mlEnhanceTask = nil
                return
            }

            if mode == .full && !forceRerun, let cached = MLEnhanceEngine.shared.cachedAnalysis(for: url) {
                self.applyCachedMLEnhance(cached, targetID: targetID, existing: existing)
                self.mlEnhanceTask = nil
                return
            }

            self.isRunningMLEnhance = true
            self.activeStyleButtonID = "mlEdit"
            self.mlEnhanceProgress = MLEnhanceProgressState(progress: 0.05, startTime: Date(), currentPhase: "正在準備 ML 修圖 4 層引擎...")

            var stage0Edits = EditParameters()
            stage0Edits.exposure = asset.edits.exposure
            stage0Edits.contrast = asset.edits.contrast
            stage0Edits.highlights = asset.edits.highlights
            stage0Edits.shadows = asset.edits.shadows
            stage0Edits.whites = asset.edits.whites
            stage0Edits.blacks = asset.edits.blacks
            stage0Edits.temperatureShift = asset.edits.temperatureShift
            stage0Edits.tintShift = asset.edits.tintShift
            stage0Edits.vibrance = asset.edits.vibrance
            stage0Edits.saturation = asset.edits.saturation
            stage0Edits.selectedLook = .appleNative
            stage0Edits.lensCorrectionEnabled = asset.edits.lensCorrectionEnabled
            stage0Edits.lensDistortion = asset.edits.lensDistortion
            stage0Edits.perspectiveVertical = asset.edits.perspectiveVertical
            stage0Edits.perspectiveHorizontal = asset.edits.perspectiveHorizontal
            stage0Edits.rotationDegrees = asset.edits.rotationDegrees
            stage0Edits.quarterTurns = asset.edits.quarterTurns
            stage0Edits.cropRect = asset.edits.cropRect
            stage0Edits.healingStrokes = asset.edits.healingStrokes
            let mlLensModel = asset.lensModel
            let mlFocalLength = asset.focalLength

            let stage0CI = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.renderCIImage(
                    from: url,
                    edits: stage0Edits,
                    maxLongEdge: 1280,
                    hdrEnabled: isHDR,
                    lensModel: mlLensModel,
                    focalLength: mlFocalLength
                )
            }.value

            guard !Task.isCancelled else {
                self.isRunningMLEnhance = false
                self.mlEnhanceProgress = nil
                self.mlEnhanceTask = nil
                return
            }

            let analysis: MLEnhanceAnalysis
            if let stage0CI {
                analysis = await MLEnhanceEngine.shared.analyze(
                    url: url,
                    sourceImage: stage0CI,
                    settings: existing,
                    mode: mode,
                    onProgress: { [weak self] progressState in
                        Task { @MainActor [weak self] in
                            guard let self, self.isRunningMLEnhance else { return }
                            self.mlEnhanceProgress = progressState
                        }
                    }
                )
            } else {
                analysis = MLEnhanceAnalysis()
            }

            guard !Task.isCancelled, self.styleActionGeneration == gen else {
                self.isRunningMLEnhance = false
                self.mlEnhanceProgress = nil
                self.mlEnhanceTask = nil
                return
            }

            let savedBackup = (mode == .full && !existing.enabled) ? self.mlEnhanceBackupByPhotoID[targetID] : nil
            self.updatePhotoEdits(for: targetID, label: mode == .full ? "ML 修圖" : "ML 重跑") { edits in
                if let backup = savedBackup {
                    edits.mlEnhance = backup.mlEnhance
                    edits.mlEnhance.enabled = true
                } else if mode == .full || mode == .gradingOnly {
                    var next = existing
                    next.enabled = true
                    next.apply(analysis.recommendation)
                    edits.mlEnhance = next
                } else {
                    edits.mlEnhance.enabled = true
                }
                edits.smartEnhance.enabled = false
                edits.selectedLook = nil
            }

            self.mlEnhanceAnalysisRevision &+= 1
            self.isRunningMLEnhance = false
            self.mlEnhanceProgress = nil
            self.mlEnhanceTask = nil
            if self.primaryPhotoID == targetID {
                self.activeStyleButtonID = "mlEdit"
                self.scheduleHistogramRender()
            }
            self.statusMessage = "ML 修圖完成：" + analysis.recommendation.diagnosisSummary
            self.showToast(self.primaryPhotoID == targetID ? "已完成 ML 修圖分析" : "背景 ML 修圖完成：\(asset.fileName)", icon: "brain")
        }
        mlEnhanceTask = task
    }

    public func applyMLAutoRecommendation() {
        guard let analysis = currentMLEnhanceAnalysis else { return }
        updatePrimaryEdits(label: "套用 ML AI 建議") { edits in
            edits.mlEnhance.enabled = true
            edits.mlEnhance.apply(analysis.recommendation)
        }
        showToast("已套用 ML 光度建議", icon: "sparkles")
    }

    public func resetMLEnhanceSettings() {
        updatePrimaryEdits(label: "重設 ML 參數") { edits in
            var next = MLEnhanceSettings()
            next.enabled = true
            next.subtractSubjectFromLandscape = edits.mlEnhance.subtractSubjectFromLandscape
            next.overlayOnOriginal = edits.mlEnhance.overlayOnOriginal
            next.lastRecommendation = edits.mlEnhance.lastRecommendation
            edits.mlEnhance = next
        }
    }

    /// Record the finished visual signature of the currently edited photo into the "經驗" style library.
    public func learnCurrentPhotoToExperience() {
        guard let asset = primaryPhoto, let catalog else { return }
        let edits = asset.edits
        let isHDR = hdrPreviewEnabled
        statusMessage = "正在學習目前照片的目標視覺風格..."

        Task {
            let url = await catalog.fileURL(for: asset)
            let sampleCount = await Task.detached(priority: .userInitiated) { () -> Int in
                let sourceKind: ImageSourceKind = ImagePipeline.isRawURL(url) ? .linearRAW : .developedSDR
                let rawBase = ImagePipeline.shared.renderCIImage(
                    from: url,
                    edits: EditParameters(),
                    maxLongEdge: 512,
                    hdrEnabled: isHDR
                )
                let rawStats = rawBase.map {
                    AdaptiveStyleEngine.analyze(linearImage: $0, url: url, metadata: nil, context: ImagePipeline.shared.context)
                } ?? .fallback(sourceKind: sourceKind)
                let bucket = VicPreferenceLearner.sceneBucket(for: rawStats)

                let rendered = ImagePipeline.shared.renderCIImage(
                    from: url,
                    edits: edits,
                    maxLongEdge: 512,
                    hdrEnabled: isHDR
                )
                let afterStats = rendered.map {
                    AdaptiveStyleEngine.analyze(linearImage: $0, url: url, metadata: nil, context: ImagePipeline.shared.context)
                } ?? rawStats
                VicPreferenceLearner.shared.recordAbstractStyleExample(afterStats: afterStats, sceneBucket: bucket)
                return VicPreferenceLearner.shared.totalAbstractSamples
            }.value
            self.statusMessage = "已學習至「經驗」風格庫（累計 \(sampleCount) 張）"
            self.showToast("已學習至「經驗」風格庫（共 \(sampleCount) 張）", icon: "checkmark.seal.fill")
        }
    }

    public func applyAutoTone() {
        guard let asset = primaryPhoto, let catalog else { return }
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        let targetID = asset.id
        Task {
            let url = await catalog.fileURL(for: asset)
            let base = asset.edits
            let result = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.applyAdaptiveMasterLookWithSceneBucket(
                    .vicStyle,
                    from: url,
                    metadata: nil,
                    currentEdits: base
                )
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            var autoEdits = result.edits
            autoEdits.selectedLook = nil
            self.updatePrimaryEdits(label: "自動曝光") { edits in
                edits = autoEdits
            }
            self.styleBaselineByPhotoID[targetID] = (autoEdits, result.sceneBucket)
            self.syncActiveStyleButtonID(for: self.activePrimaryPhoto?.edits)
            self.statusMessage = L("已套用自動曝光調整", "Applied Auto Tone")
        }
    }

    public func applyMasterLook(_ look: MasterLook) {
        guard let asset = primaryPhoto else { return }
        cancelBackgroundPreAnalysis()
        cancelSmartEnhance()
        cancelMLEnhance()
        styleActionGeneration &+= 1
        let gen = styleActionGeneration
        activeStyleButtonID = look.rawValue

        if look == .appleNative {
            smartEnhanceOverlay = .none
            mlEnhanceOverlay = .none
            if asset.edits.smartEnhance.enabled {
                smartEnhanceToneBackupByPhotoID[asset.id] = asset.edits
            }
            if asset.edits.mlEnhance.enabled {
                mlEnhanceBackupByPhotoID[asset.id] = asset.edits
            }
            updatePrimaryEdits(label: "風格：Apple") { edits in
                edits = EditParameters.appleStylePreset(preservingFrom: edits)
                edits.smartEnhance.enabled = false
                edits.mlEnhance.enabled = false
            }
            activeStyleButtonID = MasterLook.appleNative.rawValue
            statusMessage = "已套用 Apple 風格"
            return
        }

        guard let catalog else {
            var next = ImagePipeline.shared.applyMasterLook(look, to: asset.edits)
            next.selectedLook = look
            updatePrimaryEdits(label: "風格：\(look.rawValue)") { edits in
                edits = next
            }
            activeStyleButtonID = look.rawValue
            statusMessage = L("已套用色調風格：\(look.rawValue)", "Applied look: \(look.localizedTitle(for: .english))")
            showToast(L("風格：\(look.rawValue)", "Look: \(look.localizedTitle(for: .english))"), icon: "paintpalette")
            return
        }

        let targetID = asset.id
        let base = asset.edits
        let isHDR = hdrPreviewEnabled
        let meta = PhotoImporter.ExtractedMetadata(
            captureDate: asset.captureDate,
            cameraModel: asset.cameraModel,
            lensModel: asset.lensModel,
            iso: asset.iso,
            shutterSpeed: asset.shutterSpeed,
            aperture: asset.aperture,
            focalLength: asset.focalLength,
            width: asset.width,
            height: asset.height
        )
        statusMessage = L("正在分析影像並套用風格：\(look.rawValue)...", "Analyzing image & applying \(look.localizedTitle(for: .english))...")

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.applyAdaptiveMasterLookWithSceneBucket(
                    look,
                    from: url,
                    metadata: meta,
                    currentEdits: base,
                    hdrEnabled: isHDR
                )
            }.value
            guard self.primaryPhotoID == targetID, self.styleActionGeneration == gen else { return }
            var finalEdits = result.edits
            finalEdits.selectedLook = look
            self.updatePrimaryEdits(label: "風格：\(look.rawValue)") { edits in
                edits = finalEdits
            }
            self.styleBaselineByPhotoID[targetID] = (finalEdits, result.sceneBucket)
            self.activeStyleButtonID = look.rawValue
            self.statusMessage = result.summary
            self.showToast(L("風格：\(look.rawValue)", "Look: \(look.localizedTitle(for: .english))"), icon: "paintpalette")
        }
    }

    public func recordLearnedPreferenceIfNeeded(for photo: PhotoAsset?) {
        guard let photo,
              let baseline = styleBaselineByPhotoID.removeValue(forKey: photo.id) else {
            return
        }
        VicPreferenceLearner.shared.recordUserAdjustment(
            from: baseline.edits,
            to: photo.edits,
            sceneBucket: baseline.sceneBucket
        )
    }

    private func applyEditsToSelected(_ sourceEdits: EditParameters, options: EditSyncOptions) {
        flushPendingPrimaryEdits()
        let targets = selectedPhotoIDs
        guard !targets.isEmpty else { return }

        var updatedEntries: [(id: UUID, edits: EditParameters)] = []
        updatedEntries.reserveCapacity(targets.count)

        for id in targets {
            guard let idx = photoIndexByID[id], idx < photos.count, photos[idx].id == id else { continue }
            let merged = photos[idx].edits.applying(sourceEdits, options: options)
            photos[idx].edits = merged
            updatedEntries.append((id, merged))
            if id == primaryPhotoID {
                activePrimaryPhoto = photos[idx]
                syncActiveStyleButtonID(for: merged)
            }
        }
        schedulePreviewRender()

        Task {
            guard let catalog else { return }
            for entry in updatedEntries {
                try? await catalog.updateEdits(id: entry.id, edits: entry.edits)
            }
        }
    }

    // MARK: - Preview Rendering

    public func setBeforeAfter(_ enabled: Bool) {
        guard showBeforeAfter != enabled else { return }
        showBeforeAfter = enabled
        if enabled {
            ensureBeforePreviewRendered()
            showToast(L("對比模式：按住看原圖", "Compare Mode: Hold for Original"), icon: "eye")
        } else {
            showToast(L("關閉對比模式", "Compare Mode Off"), icon: "eye.slash")
        }
        scheduleHistogramRender()
    }

    public func toggleBeforeAfter() {
        setBeforeAfter(!showBeforeAfter)
    }

    public func schedulePreviewRender(coalescePhotoSwitch: Bool = false) {
        requestPreviewRender(interactive: false, coalescePhotoSwitch: coalescePhotoSwitch)
    }

    private func startPreviewRenderLoopIfNeeded() {
        guard !isPreviewLoopRunning else { return }
        isPreviewLoopRunning = true
        previewLoopGeneration &+= 1
        let loopGen = previewLoopGeneration
        previewRenderTask = Task { [weak self] in
            await self?.runPreviewRenderLoop(generation: loopGen)
        }
    }

    private func requestPreviewRender(interactive: Bool, coalescePhotoSwitch: Bool = false) {
        highResRenderTask?.cancel()
        settleHighResTask?.cancel()
        histogramTask?.cancel()

        guard primaryPhoto != nil, catalog != nil else {
            photoSwitchCoalesceTask?.cancel()
            previewRenderTask?.cancel()
            isPreviewLoopRunning = false
            previewRenderDirty = false
            previewCIImage = nil
            beforeCIImage = nil
            previewImage = nil
            beforePreviewImage = nil
            beforePreviewKey = nil
            histogram = .empty
            return
        }

        if coalescePhotoSwitch && !interactive {
            photoSwitchCoalesceTask?.cancel()
            previewRenderTask?.cancel()
            isPreviewLoopRunning = false
            previewRenderDirty = true
            previewRenderInteractive = false
            photoSwitchCoalesceTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, let self else { return }
                self.startPreviewRenderLoopIfNeeded()
                self.scheduleHistogramRender()
            }
            return
        }

        // Latest-wins non-blocking render loop: zero artificial sleep, zero queued backlog
        photoSwitchCoalesceTask?.cancel()
        previewRenderDirty = true
        previewRenderInteractive = interactive
        startPreviewRenderLoopIfNeeded()

        if interactive && zoomScale <= 1.05 {
            scheduleSettleHighResRender()
        }
        scheduleHistogramRender()
    }

    private func runPreviewRenderLoop(generation: UInt64) async {
        while previewRenderDirty && !Task.isCancelled {
            previewRenderDirty = false
            let interactive = previewRenderInteractive

            guard let asset = activePrimaryPhoto, let catalog else {
                if self.previewLoopGeneration == generation {
                    isPreviewLoopRunning = false
                }
                return
            }

            let targetID = asset.id
            let hdr = hdrPreviewEnabled
            let settledEdge = currentHighResLongEdge()
            let renderEdge: Int? = interactive ? currentInteractiveLongEdge() : settledEdge
            let beforeKey = BeforePreviewKey(photoID: targetID, longEdge: settledEdge, hdrPreview: hdr)
            let needsBeforeRender = showBeforeAfter && !interactive && (beforePreviewKey != beforeKey || beforeCIImage == nil)

            let showSpinner = (previewCIImage == nil)
            if showSpinner {
                isRenderingPreview = true
            }

            let url: URL
            if let cachedURL = photoURLCache[targetID] {
                url = cachedURL
            } else {
                let resolved = await catalog.fileURL(for: asset)
                photoURLCache[targetID] = resolved
                url = resolved
            }

            var edits = stagedAIEdits ?? asset.edits
            if isCropping || isRotatingGeometry {
                edits.cropRect = nil
            }

            let lensModel = asset.lensModel
            let focalLength = asset.focalLength
            let maskDir = self.masksDirectory
            let start = CFAbsoluteTimeGetCurrent()
            let overlay = self.smartEnhanceOverlay
            let mlOverlay = self.mlEnhanceOverlay
            let preserveRot = self.isCropping || self.isRotatingGeometry
            let renderedCI: CIImage? = await Task.detached(priority: .userInitiated) {
                if let edge = renderEdge {
                    return ImagePipeline.shared.renderProxyCIImage(from: url, edits: edits, maxLongEdge: edge, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength, maskDirectory: maskDir, smartEnhanceOverlay: overlay, mlEnhanceOverlay: mlOverlay, preserveUncroppedRotation: preserveRot)
                } else {
                    return ImagePipeline.shared.renderCIImage(from: url, edits: edits, maxLongEdge: nil, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength, maskDirectory: maskDir, smartEnhanceOverlay: overlay, mlEnhanceOverlay: mlOverlay, preserveUncroppedRotation: preserveRot)
                }
            }.value
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

            if Task.isCancelled {
                if showSpinner { self.isRenderingPreview = false }
                break
            }

            if self.primaryPhotoID != targetID {
                if showSpinner { self.isRenderingPreview = false }
                continue
            }

            if let renderedCI {
                self.previewCIImage = renderedCI
            }
            if showSpinner { self.isRenderingPreview = false }
            SystemPerformanceMonitor.shared.recordAppGpuRender(durationMs: elapsedMs)

            if needsBeforeRender {
                ensureBeforePreviewRendered()
            }
        }

        if self.previewLoopGeneration == generation {
            isPreviewLoopRunning = false
        }
    }

    private func scheduleSettleHighResRender() {
        settleHighResTask?.cancel()
        settleHighResTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.requestPreviewRender(interactive: false)
        }
    }

    private func currentInteractiveLongEdge() -> Int? {
        zoomScale > 1.05 ? currentHighResLongEdge() : 1600
    }

    private func scheduleHistogramRender() {
        histogramTask?.cancel()
        guard let asset = primaryPhoto, let catalog else {
            lastHistogramKey = nil
            histogram = .empty
            return
        }

        let targetID = asset.id
        let isBefore = showBeforeAfter
        let effectiveEdits = isBefore ? EditParameters() : (stagedAIEdits ?? asset.edits)
        let isHDR = hdrPreviewEnabled
        let histKey = HistogramCacheKey(
            photoID: targetID,
            isBefore: isBefore,
            hdrEnabled: isHDR,
            edits: effectiveEdits
        )
        if lastHistogramKey == histKey, !histogram.isEmpty {
            return
        }

        let cachedURL = photoURLCache[targetID]
        // Throttled RGB Histogram so sliders stay 60fps
        histogramTask = Task {
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let url: URL
            if let cachedURL {
                url = cachedURL
            } else {
                let resolved = await catalog.fileURL(for: asset)
                self.photoURLCache[targetID] = resolved
                url = resolved
            }
            let maskDir = self.masksDirectory
            let hist = await Task.detached(priority: .utility) {
                ImagePipeline.shared.computeHistogram(from: url, edits: effectiveEdits, hdrEnabled: isHDR, maskDirectory: maskDir)
            }.value
            guard !Task.isCancelled, self.primaryPhotoID == targetID else { return }
            self.lastHistogramKey = histKey
            self.histogram = hist
        }
    }

    private func currentHighResLongEdge() -> Int? {
        zoomScale >= 2.2 ? nil : (zoomScale > 1.05 ? 4096 : 2560)
    }

    private func ensureBeforePreviewRendered() {
        guard let asset = primaryPhoto, let catalog else { return }
        let hdr = hdrPreviewEnabled
        let longEdge = currentHighResLongEdge()
        let key = BeforePreviewKey(photoID: asset.id, longEdge: longEdge, hdrPreview: hdr)
        if beforePreviewKey == key, beforeCIImage != nil {
            return
        }

        let lensModel = asset.lensModel
        let focalLength = asset.focalLength
        beforeHighResRenderTask?.cancel()
        beforeHighResRenderTask = Task {
            let url = await catalog.fileURL(for: asset)
            let beforeCI: CIImage? = await Task.detached(priority: .userInitiated) {
                if let edge = longEdge {
                    return ImagePipeline.shared.renderProxyCIImage(from: url, edits: EditParameters(), maxLongEdge: edge, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                } else {
                    return ImagePipeline.shared.renderCIImage(from: url, edits: EditParameters(), maxLongEdge: nil, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                }
            }.value
            guard !Task.isCancelled, let beforeCI, self.primaryPhotoID == asset.id else { return }
            self.beforeCIImage = beforeCI
            self.beforePreviewKey = key
        }
    }

    public func scheduleHighResZoomRender() {
        highResRenderTask?.cancel()
        guard let asset = primaryPhoto, let catalog else { return }

        let hdr = hdrPreviewEnabled
        let longEdge = currentHighResLongEdge()
        let key = BeforePreviewKey(photoID: asset.id, longEdge: longEdge, hdrPreview: hdr)
        let needsBeforeRender = (beforePreviewKey != key || beforeCIImage == nil)
        let lensModel = asset.lensModel
        let focalLength = asset.focalLength

        highResRenderTask = Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }

            let url = await catalog.fileURL(for: asset)
            var edits = stagedAIEdits ?? asset.edits
            if isCropping || isRotatingGeometry {
                edits.cropRect = nil
            }

            if showBeforeAfter && needsBeforeRender {
                let beforeCI: CIImage? = await Task.detached(priority: .userInitiated) {
                    if let edge = longEdge {
                        return ImagePipeline.shared.renderProxyCIImage(from: url, edits: EditParameters(), maxLongEdge: edge, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                    } else {
                        return ImagePipeline.shared.renderCIImage(from: url, edits: EditParameters(), maxLongEdge: nil, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength)
                    }
                }.value
                guard !Task.isCancelled, self.primaryPhotoID == asset.id else { return }
                if let beforeCI {
                    self.beforeCIImage = beforeCI
                    self.beforePreviewKey = key
                }
            }

            let maskDir = self.masksDirectory
            let overlay = self.smartEnhanceOverlay
            let mlOverlay = self.mlEnhanceOverlay
            let preserveRot = self.isCropping || self.isRotatingGeometry
            let sharpCI: CIImage? = await Task.detached(priority: .userInitiated) {
                if let edge = longEdge {
                    return ImagePipeline.shared.renderProxyCIImage(from: url, edits: edits, maxLongEdge: edge, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength, maskDirectory: maskDir, smartEnhanceOverlay: overlay, mlEnhanceOverlay: mlOverlay, preserveUncroppedRotation: preserveRot)
                } else {
                    return ImagePipeline.shared.renderCIImage(from: url, edits: edits, maxLongEdge: nil, hdrEnabled: hdr, lensModel: lensModel, focalLength: focalLength, maskDirectory: maskDir, smartEnhanceOverlay: overlay, mlEnhanceOverlay: mlOverlay, preserveUncroppedRotation: preserveRot)
                }
            }.value

            guard !Task.isCancelled, self.primaryPhotoID == asset.id else { return }
            if let sharpCI {
                self.previewCIImage = sharpCI
            }
        }
    }

    private func prefetchAdjacentPhotos(around id: UUID) {
        prefetchTask?.cancel()
        let list = filteredPhotos
        guard let idx = list.firstIndex(where: { $0.id == id }), let catalog else { return }

        let neighbor: PhotoAsset?
        if idx + 1 < list.count {
            neighbor = list[idx + 1]
        } else if idx - 1 >= 0 {
            neighbor = list[idx - 1]
        } else {
            neighbor = nil
        }
        guard let neighbor else { return }
        let hdr = hdrPreviewEnabled

        prefetchTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
            let url = await catalog.fileURL(for: neighbor)
            if Task.isCancelled { return }
            ImagePipeline.shared.prefetchProxy(
                url: url,
                maxLongEdge: 2560,
                hdrEnabled: hdr,
                lensCorrectionEnabled: neighbor.edits.lensCorrectionEnabled
            )
        }
    }

    private func renderReferencePreview() {
        guard let refID = referencePhotoID,
              let refAsset = photos.first(where: { $0.id == refID }),
              let catalog else {
            referenceImage = nil
            return
        }

        let hdr = hdrPreviewEnabled
        Task {
            let url = await catalog.fileURL(for: refAsset)
            let edits = refAsset.edits
            let rendered = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.renderPreviewNSImage(from: url, edits: edits, maxLongEdge: 1400, hdrPreview: hdr)
            }.value
            self.referenceImage = rendered
        }
    }

    // MARK: - Import & Export

    public func prepareImport(from sourceURL: URL) {
        guard !isScanningImport, !isImporting else { return }
        importSourceURL = sourceURL
        importCandidates = []
        isScanningImport = true
        showImportSheet = true

        let root = libraryRoot
        let filter = importExtensionFilter
        Task {
            let candidates = await Task.detached(priority: .userInitiated) {
                PhotoImporter.scanImportCandidates(
                    from: sourceURL,
                    libraryRoot: root,
                    extensionFilter: filter,
                    skipCatalogCheck: true
                )
            }.value
            self.importCandidates = candidates
            self.isScanningImport = false
        }
    }

    public func rescanImport(extensionFilter: ImportExtensionFilter) {
        importExtensionFilter = extensionFilter
        guard let sourceURL = importSourceURL, !isScanningImport, !isImporting else { return }
        importCandidates = []
        isScanningImport = true

        let root = libraryRoot
        Task {
            let candidates = await Task.detached(priority: .userInitiated) {
                PhotoImporter.scanImportCandidates(
                    from: sourceURL,
                    libraryRoot: root,
                    extensionFilter: extensionFilter,
                    skipCatalogCheck: true
                )
            }.value
            self.importCandidates = candidates
            self.isScanningImport = false
        }
    }

    public func pickAndPrepareImportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            prepareImport(from: url)
        }
    }

    public func quickExport(format: ExportFormat) {
        guard !selectedPhotoIDs.isEmpty else {
            statusMessage = "請先選取要匯出的照片"
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "匯出至此資料夾"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            let options = ExportOptions(
                format: format,
                sizePreset: .large,
                jpegQuality: 0.92,
                destinationDirectory: url
            )
            exportSelected(options: options)
        }
    }

    public func cancelImport() {
        importTask?.cancel()
        importTask = nil
        isImporting = false
        importProgress = nil
        importCandidates = []
        statusMessage = "已取消匯入（已同步部分匯入照片）"
        showToast("已取消匯入", icon: "xmark.circle")
        refreshCatalogAfterPartialImport()
    }

    private func refreshCatalogAfterPartialImport() {
        guard let catalog else { return }
        Task {
            _ = await LibraryMaintenance.reconcileLibraryWithDisk(in: catalog)
            if let reloaded = try? await catalog.loadAllPhotos() {
                self.photos = reloaded
                self.batchCollectionUpdate {
                    if self.viewingTrash {
                        self.viewingTrash = false
                    }
                }
                if let latestDay = self.dateFolders.last,
                   self.selectedDateFolder == nil || !self.dateFolders.contains(self.selectedDateFolder!) {
                    self.selectedDateFolder = latestDay
                }
                if self.primaryPhotoID == nil, let first = self.filteredPhotos.first {
                    self.selectSinglePhoto(first.id)
                }
            }
        }
    }

    @discardableResult
    private func ensureAndJumpToImportDateFolder(
        for candidates: [ImportCandidate],
        skipExisting: Bool,
        libraryRoot: URL
    ) -> String? {
        let toImport = candidates.filter { $0.isSelected && (!skipExisting || !$0.alreadyExists) }
        guard let first = toImport.first else { return nil }

        var createdDirs: Set<String> = []
        for candidate in toImport {
            let dir = libraryRoot.appendingPathComponent(candidate.targetRelativeDir, isDirectory: true)
            if createdDirs.insert(dir.path).inserted {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }

        let targetFolder = Self.folderDateFormatter.string(from: first.metadata.captureDate)
        batchCollectionUpdate {
            if viewingTrash {
                viewingTrash = false
            }
            selectedDateFolder = targetFolder
        }
        if !dateFolders.contains(targetFolder) {
            dateFolders = (dateFolders + [targetFolder]).sorted(by: <)
            datePhotoCounts[targetFolder] = datePhotoCounts[targetFolder] ?? 0
        }
        if filteredPhotos.isEmpty {
            primaryPhotoID = nil
            activePrimaryPhoto = nil
            selectedPhotoIDs.removeAll()
        }
        return targetFolder
    }

    private func appendStreamedImportedPhoto(_ asset: PhotoAsset, autoSelectIfFirst: Bool) {
        guard photoIndexByID[asset.id] == nil else { return }
        if let insertIdx = photos.firstIndex(where: { $0.captureDate > asset.captureDate }) {
            photos.insert(asset, at: insertIdx)
        } else {
            photos.append(asset)
        }
        rebuildPhotoCollections()
        if autoSelectIfFirst, primaryPhotoID == nil || !filteredPhotos.contains(where: { $0.id == primaryPhotoID }) {
            selectSinglePhoto(asset.id)
        }
    }

    public func executeSelectedImport(
        skipExisting: Bool,
        autoApplyVicStyle: Bool = false,
        autoApplyAppleStyle: Bool = true,
        autoApplyGeometry: Bool = false,
        linkInPlace: Bool = false
    ) {
        guard let catalog, !isImporting else { return }
        cancelBackgroundPreAnalysis()
        let candidates = importCandidates
        showImportSheet = false
        isImporting = true
        if linkInPlace {
            statusMessage = autoApplyAppleStyle
                ? "正在連結原檔並套用 Apple 風格（不複製原檔）..."
                : "正在連結原檔（不複製原檔）..."
        } else {
            statusMessage = autoApplyAppleStyle
                ? "正在匯入並套用 Apple 風格..."
                : "正在匯入已選取的照片（無風格）..."
        }

        let jumpedFolder = ensureAndJumpToImportDateFolder(
            for: candidates,
            skipExisting: skipExisting,
            libraryRoot: catalog.libraryRoot
        )
        let shouldAutoSelectFirst = (jumpedFolder != nil && filteredPhotos.isEmpty) || primaryPhotoID == nil

        importTask?.cancel()
        importTask = Task {
            do {
                let imported = try await PhotoImporter.importCandidates(
                    candidates,
                    into: catalog,
                    skipExisting: skipExisting,
                    autoApplyVicStyle: autoApplyVicStyle,
                    autoApplyAppleStyle: autoApplyAppleStyle && !autoApplyVicStyle,
                    linkInPlace: linkInPlace,
                    onPhotoImported: { [weak self] asset in
                        Task { @MainActor [weak self] in
                            guard let self, self.isImporting else { return }
                            let autoSelect = shouldAutoSelectFirst && self.primaryPhotoID == nil
                            self.appendStreamedImportedPhoto(asset, autoSelectIfFirst: autoSelect)
                        }
                    },
                    onProgress: { [weak self] progress in
                        Task { @MainActor in
                            guard let self, self.isImporting else { return }
                            self.importProgress = progress
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                if autoApplyGeometry && !imported.isEmpty {
                    for var photo in imported {
                        guard !Task.isCancelled else { return }
                        let url = await catalog.fileURL(for: photo)
                        let geo = await Task.detached(priority: .userInitiated) { () -> AutoGeometryResult? in
                            guard let base = ImagePipeline.shared.renderCIImage(
                                from: url,
                                edits: EditParameters(),
                                maxLongEdge: 768,
                                hdrEnabled: false
                            ) else { return nil }
                            return AutoGeometryEngine.analyze(image: base, context: ImagePipeline.shared.context)
                        }.value
                        if let geo {
                            if abs(geo.rotationDegrees) > 0.15 {
                                photo.edits.rotationDegrees = geo.rotationDegrees
                            }
                            if abs(geo.perspectiveVertical) > 0.02 {
                                photo.edits.perspectiveVertical = geo.perspectiveVertical
                            }
                        }
                        try? await catalog.upsertPhoto(photo)
                    }
                }
                self.photos = try await catalog.loadAllPhotos()
                self.batchCollectionUpdate {
                    if self.viewingTrash {
                        self.viewingTrash = false
                    }
                    if self.selectedDateFolder == nil, let firstImported = imported.first {
                        self.selectedDateFolder = Self.folderDateFormatter.string(from: firstImported.captureDate)
                    }
                }
                if let currentID = self.primaryPhotoID,
                   let idx = self.photoIndexByID[currentID],
                   idx < self.photos.count {
                    self.activePrimaryPhoto = self.photos[idx]
                }
                if self.primaryPhotoID == nil, let first = imported.first ?? self.filteredPhotos.first {
                    self.selectSinglePhoto(first.id)
                }
                let skippedCount = candidates.filter { $0.isSelected && skipExisting && $0.alreadyExists }.count
                self.statusMessage = (linkInPlace ? "連結完成：新增 \(imported.count) 張（不複製原檔）" : "匯入完成：新增 \(imported.count) 張") + (skippedCount > 0 ? "，略過已存在 \(skippedCount) 張" : "")

                if linkInPlace && !imported.isEmpty {
                    var linkedFolders: [String: URL] = [:]
                    for asset in imported {
                        if let folder = asset.linkedSourceFolderURL {
                            linkedFolders[folder.standardizedFileURL.path] = folder
                        }
                    }
                    for folder in linkedFolders.values {
                        self.scheduleMiniLibraryBackup(for: folder, delaySeconds: 3.0)
                    }
                }

                if !imported.isEmpty {
                    Task.detached(priority: .utility) { [weak self] in
                        let report = await LibraryMaintenance.scanLibraryDuplicates(in: catalog)
                        guard !report.isEmpty else { return }
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.duplicateScanReport = report
                            self.showDuplicateAlert = true
                        }
                    }
                }
            } catch is CancellationError {
                self.statusMessage = "已取消匯入"
                self.refreshCatalogAfterPartialImport()
            } catch {
                if Task.isCancelled {
                    self.statusMessage = "已取消匯入"
                } else {
                    self.statusMessage = "匯入失敗：\(error.localizedDescription)"
                }
                self.refreshCatalogAfterPartialImport()
            }
            if !Task.isCancelled {
                self.isImporting = false
                self.importProgress = nil
                self.importCandidates = []
                self.lastPreAnalyzePhotoIDs = self.filteredPhotos.map(\.id)
                self.scheduleBackgroundPreAnalysis()
            }
            self.importTask = nil
        }
    }

    public func detectPersonWithNPU() {
        guard !isRunningAITask, (previewImage != nil || previewCIImage != nil) else { return }
        isRunningAITask = true
        aiTaskLabel = "NPU 人物偵測中..."
        aiProgress = 0.25
        statusMessage = "正在使用 Apple Neural Engine 偵測人物..."

        let existingNSImage = previewImage
        let ciSource = previewCIImage
        Task {
            let imageForNPU: NSImage?
            if let existingNSImage {
                imageForNPU = existingNSImage
            } else if let ciSource {
                imageForNPU = await Task.detached(priority: .userInitiated) {
                    guard let cg = ImagePipeline.shared.context.createCGImage(
                        ciSource,
                        from: ciSource.extent,
                        format: .RGBA8,
                        colorSpace: ImagePipeline.shared.srgbColorSpace
                    ) else { return nil }
                    return NSImage(cgImage: cg, size: ciSource.extent.size)
                }.value
            } else {
                imageForNPU = nil
            }

            guard let image = imageForNPU else {
                self.isRunningAITask = false
                self.aiProgress = nil
                self.aiTaskLabel = nil
                return
            }

            aiProgress = 0.6
            SystemPerformanceMonitor.shared.npuActive = true
            SystemPerformanceMonitor.shared.npuStatus = "NPU 推論中..."
            let start = CFAbsoluteTimeGetCurrent()
            if let normBox = await AppleSiliconAIEngine.shared.detectPersonBoundingBox(in: image) {
                let npuMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                SystemPerformanceMonitor.shared.npuActive = false
                SystemPerformanceMonitor.shared.markNpuInference(durationMs: npuMs)
                SystemPerformanceMonitor.shared.npuStatus = "上次 \(Int(npuMs)) ms"
                self.aiMaskBox = normBox
                self.aiProgress = 1.0
                self.statusMessage = String(format: "NPU 已標記人物遮罩 (%.0f%% × %.0f%%)", normBox.width * 100, normBox.height * 100)
            } else {
                SystemPerformanceMonitor.shared.npuActive = false
                SystemPerformanceMonitor.shared.npuStatus = "閒置 (未偵測)"
                self.statusMessage = "未偵測到明顯人物，可直接使用筆刷塗抹或 Shift+框選"
            }
            try? await Task.sleep(for: .milliseconds(250))
            self.isRunningAITask = false
            self.aiProgress = nil
            self.aiTaskLabel = nil
        }
    }

    private func stageAIEdits(categoryPrefix: String, label: String, _ mutate: (inout EditParameters) -> Void) {
        guard let asset = primaryPhoto else { return }
        var base = stagedAIEdits ?? asset.edits
        mutate(&base)
        stagedAIEdits = base
        stagedAIActionLabels.removeAll { $0.hasPrefix(categoryPrefix) }
        stagedAIActionLabels.append(label)
        schedulePreviewRender()
    }

    public func commitStagedAIEdits() {
        guard let staged = stagedAIEdits else { return }
        let label = stagedAIActionLabels.isEmpty ? "AI 編輯" : stagedAIActionLabels.joined(separator: " + ")
        stagedAIEdits = nil
        stagedAIActionLabels.removeAll()
        updatePrimaryEdits(label: label) { edits in
            edits = staged
        }
        statusMessage = "已確認套用：\(label)"
    }

    public func cancelStagedAIEdits() {
        guard stagedAIEdits != nil || !aiMaskStrokes.isEmpty || aiMaskBox != nil else { return }
        stagedAIEdits = nil
        stagedAIActionLabels.removeAll()
        aiMaskStrokes.removeAll()
        aiMaskBox = nil
        schedulePreviewRender()
        statusMessage = "已取消暫存的 AI 效果"
    }

    public func rerollInpaintSeed() {
        inpaintSeed = Int.random(in: 1...999_999)
        if stagedAIEdits != nil {
            stageAIEdits(categoryPrefix: "AI 去人物", label: "AI 去人物 (\(selectedInpaintTier.rawValue))") { e in
                e.inpaintTier = self.selectedInpaintTier
                e.inpaintPrompt = self.inpaintPrompt
                e.inpaintSeed = self.inpaintSeed
            }
        }
        statusMessage = "已更換生成式隨機種子 (#\(inpaintSeed))"
    }

    public func applyAIInpaint() {
        guard isGenerativeInpaintAvailable else {
            showToast("無法啟動：尚未安裝本機生成式推論環境 (.venv/r5_ai_runner.py)", icon: "exclamationmark.triangle.fill")
            return
        }
        guard !isRunningAITask, (!aiMaskStrokes.isEmpty || aiMaskBox != nil) else { return }
        isRunningAITask = true
        let tier = selectedInpaintTier
        let prompt = inpaintPrompt
        let seed = inpaintSeed
        aiTaskLabel = "AI 去人物 / 移除 (\(tier.rawValue)) 預覽中..."
        aiProgress = 0.2

        let strokesToSave = aiMaskStrokes.map { stroke in
            stroke.map { [Double($0.x), Double($0.y)] }
        }
        let boxToSave = aiMaskBox.map {
            NormalizedRect(x: $0.origin.x, y: $0.origin.y, width: $0.width, height: $0.height)
        }

        Task {
            aiProgress = 0.55
            self.stageAIEdits(categoryPrefix: "AI 去人物", label: "AI 去人物 (\(tier.rawValue))") { e in
                e.aiInpaintStrokes.append(contentsOf: strokesToSave)
                if let boxToSave {
                    e.aiInpaintRegions.append(boxToSave)
                }
                e.inpaintTier = tier
                e.inpaintPrompt = prompt
                e.inpaintSeed = seed
            }
            self.aiMaskStrokes.removeAll()
            self.aiMaskBox = nil
            self.aiProgress = 1.0
            self.statusMessage = "已暫存 AI 區域移除預覽（\(tier.rawValue)，可繼續疊加或點「確認套用」）"
            try? await Task.sleep(for: .milliseconds(200))
            self.isRunningAITask = false
            self.aiProgress = nil
            self.aiTaskLabel = nil
        }
    }

    public func applyAIDenoise() {
        guard primaryPhoto != nil else { return }
        let strength = aiDenoiseStrength
        stageAIEdits(categoryPrefix: "GPU 降噪", label: "GPU 降噪 (\(Int(strength * 100))%)") { e in
            e.aiDenoiseStrength = strength
        }
        statusMessage = "已暫存 GPU 降噪預覽 (\(Int(strength * 100))%)"
    }

    public func applyAIOutpaint() {
        guard isGenerativeOutpaintAvailable else {
            showToast("無法啟動：尚未安裝本機生成式推論環境 (.venv/r5_ai_runner.py)", icon: "exclamationmark.triangle.fill")
            return
        }
        guard primaryPhoto != nil else { return }
        stageAIEdits(categoryPrefix: "AI 擴圖", label: "AI 擴圖 (+12%)") { e in
            e.aiOutpaintPadding = 0.12
        }
        statusMessage = "已暫存 AI 擴圖預覽 (+12%)"
    }

    public func applyAIStyleTransfer() {
        guard let asset = primaryPhoto else { return }
        let look = selectedAIStyleLook
        guard let catalog else {
            stageAIEdits(categoryPrefix: "AI 風格", label: "AI 風格：\(look.rawValue)") { e in
                e = ImagePipeline.shared.applyMasterLook(look, to: e)
            }
            statusMessage = "已暫存 AI 風格預覽：\(look.rawValue)"
            return
        }

        let targetID = asset.id
        let base = stagedAIEdits ?? asset.edits
        let isHDR = hdrPreviewEnabled
        let meta = PhotoImporter.ExtractedMetadata(
            captureDate: asset.captureDate,
            cameraModel: asset.cameraModel,
            lensModel: asset.lensModel,
            iso: asset.iso,
            shutterSpeed: asset.shutterSpeed,
            aperture: asset.aperture,
            focalLength: asset.focalLength,
            width: asset.width,
            height: asset.height
        )
        statusMessage = "正在分析影像並暫存 AI 風格：\(look.rawValue)..."

        Task {
            let url = await catalog.fileURL(for: asset)
            let result = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.applyAdaptiveMasterLook(
                    look,
                    from: url,
                    metadata: meta,
                    currentEdits: base,
                    hdrEnabled: isHDR
                )
            }.value
            guard self.primaryPhotoID == targetID else { return }
            self.stageAIEdits(categoryPrefix: "AI 風格", label: "AI 風格：\(look.rawValue)") { e in
                e = result.edits
            }
            self.statusMessage = "已暫存 \(result.summary)"
        }
    }

    public func resetAIEdits() {
        aiMaskStrokes.removeAll()
        aiMaskBox = nil
        stagedAIEdits = nil
        stagedAIActionLabels.removeAll()
        updatePrimaryEdits(label: "清除 AI 效果") { e in
            e.aiDenoiseStrength = 0
            e.aiInpaintRegions.removeAll()
            e.aiInpaintStrokes.removeAll()
            e.aiOutpaintPadding = 0
            e.aiColorMatch = nil
            e.aiColorMatchSourceId = nil
            e.selectedLook = nil
        }
        syncActiveStyleButtonID(for: activePrimaryPhoto?.edits)
        statusMessage = L("已清除此照片的 AI 效果", "Cleared AI edits for this photo")
    }

    // MARK: - Reference Color Match (staged)

    /// Sets `referenceID` as the reference photo and stages a color match on the primary photo.
    public func matchPrimaryColors(toReference referenceID: UUID) {
        guard referenceID != primaryPhotoID else {
            statusMessage = "參考照片不能與目前編輯的照片相同"
            return
        }
        if referencePhotoID != referenceID {
            setAsReference(referenceID)
        }
        activeAITool = .colorMatch
        applyColorMatch()
    }

    /// Stages (or re-stages) the reference color match with the current strength / luminance options.
    public func applyColorMatch() {
        guard primaryPhoto != nil, let catalog else { return }
        guard let refAsset = referencePhoto else {
            statusMessage = "請先在縮圖列按右鍵「設為參考照片」"
            return
        }
        guard refAsset.id != primaryPhotoID else {
            statusMessage = "參考照片不能與目前編輯的照片相同"
            return
        }

        let strength = colorMatchStrength
        let preserveLuminance = colorMatchPreserveLuminance

        let stage: (ColorMatchStats) -> Void = { [weak self] target in
            guard let self else { return }
            let settings = ColorMatchSettings(
                referencePhotoID: refAsset.id,
                referenceName: refAsset.fileName,
                target: target,
                strength: strength,
                preserveLuminance: preserveLuminance
            )
            self.stageAIEdits(
                categoryPrefix: "色彩匹配",
                label: "色彩匹配：\(refAsset.fileName) (\(Int(strength * 100))%)"
            ) { e in
                e.aiColorMatch = settings
                e.aiColorMatchSourceId = refAsset.id
            }
            self.statusMessage = "已暫存色彩匹配預覽（參考：\(refAsset.fileName)）"
        }

        if let cached = colorMatchTargetCache, cached.photoID == refAsset.id, cached.edits == refAsset.edits {
            stage(cached.stats)
            return
        }

        guard !isMeasuringColorMatch else { return }
        isMeasuringColorMatch = true
        statusMessage = "正在分析參考照片色彩..."
        Task {
            let url = await catalog.fileURL(for: refAsset)
            let refEdits = refAsset.edits
            let target = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.measureColorMatchTarget(from: url, edits: refEdits)
            }.value
            self.isMeasuringColorMatch = false
            guard let target else {
                self.statusMessage = "無法分析參考照片「\(refAsset.fileName)」"
                return
            }
            self.colorMatchTargetCache = (refAsset.id, refEdits, target)
            stage(target)
        }
    }

    public func exportSelected(options: ExportOptions) {
        flushPendingPrimaryEdits()
        guard let catalog, !isExporting else { return }
        let targets = selectedPhotos
        guard !targets.isEmpty else {
            statusMessage = "請先選取要匯出的照片"
            return
        }

        isExporting = true
        statusMessage = "正在匯出 \(targets.count) 張照片 (\(options.format.rawValue))..."
        let usesMLSuperRes = options.superResScale != .none
        if usesMLSuperRes {
            mlModalTaskTitle = "正在執行 \(options.superResScale.label) 超解析匯出"
            mlModalDetail = "正在處理 \(targets.count) 張相片..."
            mlModalProgress = 0.0
        }
        let maskDir = self.masksDirectory

        let exportTask = Task {
            defer {
                if usesMLSuperRes {
                    self.clearMLModal()
                    self.mlModalTask = nil
                }
            }
            var successCount = 0
            var failCount = 0

            let maxConcurrentExports = usesMLSuperRes
                ? 1
                : max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))

            await withTaskGroup(of: Bool.self) { group in
                var inFlight = 0
                for asset in targets {
                    if Task.isCancelled { break }
                    if inFlight >= maxConcurrentExports, let ok = await group.next() {
                        inFlight -= 1
                        if ok { successCount += 1 } else { failCount += 1 }
                        if usesMLSuperRes {
                            self.mlModalProgress = Double(successCount + failCount) / Double(max(1, targets.count))
                        }
                    }
                    if Task.isCancelled { break }
                    let sourceURL = await catalog.fileURL(for: asset)
                    inFlight += 1
                    group.addTask(priority: .userInitiated) {
                        guard !Task.isCancelled else { return false }
                        return (try? ImagePipeline.shared.export(asset: asset, sourceURL: sourceURL, options: options, maskDirectory: maskDir)) != nil
                    }
                }
                for await ok in group {
                    if Task.isCancelled { break }
                    if ok { successCount += 1 } else { failCount += 1 }
                    if usesMLSuperRes {
                        self.mlModalProgress = Double(successCount + failCount) / Double(max(1, targets.count))
                    }
                }
            }
            guard !Task.isCancelled else { return }
            self.isExporting = false
            self.statusMessage = "匯出完成：成功 \(successCount) 張" + (failCount > 0 ? "，失敗 \(failCount) 張" : "")
        }
        if usesMLSuperRes {
            mlModalTask?.cancel()
            mlModalTask = exportTask
        }
    }

    // MARK: - Vision Local Masks & ANE Focus Quality

    private func validateSelectedMask() {
        guard let id = selectedMaskID else { return }
        let exists = activePrimaryPhoto?.edits.maskLayers.contains(where: { $0.id == id }) ?? false
        if !exists {
            selectedMaskID = nil
            showMaskOverlay = false
        }
    }

    public var activeQuickEditTargetMode: String {
        guard let maskID = selectedMaskID,
              let layer = primaryPhoto?.edits.maskLayers.first(where: { $0.id == maskID }) else {
            return "global"
        }
        if layer.kind == .subject {
            return layer.invert ? "background" : "subject"
        }
        return "other"
    }

    public func selectOrCreateEditTarget(mode: String) {
        switch mode {
        case "global":
            selectedMaskID = nil
        case "subject":
            if let existing = primaryPhoto?.edits.maskLayers.first(where: { $0.kind == .subject && !$0.invert }) {
                selectedMaskID = existing.id
            } else {
                createVisionMask(kind: .subject, inverted: false, customName: "主體")
            }
        case "background":
            if let existing = primaryPhoto?.edits.maskLayers.first(where: { $0.kind == .subject && $0.invert }) {
                selectedMaskID = existing.id
            } else {
                createVisionMask(kind: .subject, inverted: true, customName: "背景")
            }
        default:
            selectedMaskID = nil
        }
    }

    public func createVisionMask(kind: MaskKind, inverted: Bool = false, customName: String? = nil) {
        guard !isGeneratingMask,
              let asset = primaryPhoto,
              let catalog,
              let maskDir = masksDirectory else { return }

        let targetID = asset.id
        let lensModel = asset.lensModel
        let focalLength = asset.focalLength
        isGeneratingMask = true
        statusMessage = "正在使用 ANE 產生\(kind.rawValue)遮罩..."
        mlModalTaskTitle = "正在執行 Apple Vision 遮罩運算"
        mlModalDetail = "使用 Apple Neural Engine 偵測\(kind.rawValue)區域..."
        mlModalProgress = 0.25

        mlModalTask?.cancel()
        mlModalTask = Task {
            defer {
                self.clearMLModal()
                self.mlModalTask = nil
            }
            let url: URL
            if let cached = photoURLCache[targetID] {
                url = cached
            } else {
                let resolved = await catalog.fileURL(for: asset)
                self.photoURLCache[targetID] = resolved
                url = resolved
            }

            do {
                try Task.checkCancellation()
                let cgImage: CGImage? = await Task.detached(priority: .userInitiated) {
                    ImagePipeline.shared.renderProxyCIImage(
                        from: url,
                        edits: EditParameters(),
                        maxLongEdge: 1600,
                        hdrEnabled: false,
                        lensModel: lensModel,
                        focalLength: focalLength
                    ).flatMap { ci in
                        ImagePipeline.shared.context.createCGImage(
                            ci,
                            from: ci.extent,
                            format: .RGBA8,
                            colorSpace: ImagePipeline.shared.srgbColorSpace
                        )
                    }
                }.value

                try Task.checkCancellation()
                guard let cgImage else {
                    self.isGeneratingMask = false
                    self.showToast("無法讀取影像以產生遮罩", icon: "exclamationmark.triangle")
                    return
                }

                self.mlModalProgress = 0.6
                guard let maskCI = try await VisionMaskService.generateMask(kind: kind, from: cgImage) else {
                    guard !Task.isCancelled else { return }
                    self.isGeneratingMask = false
                    self.statusMessage = "未偵測到\(kind.rawValue)區域"
                    self.showToast("未偵測到\(kind.rawValue)區域", icon: "eye.slash")
                    return
                }
                try Task.checkCancellation()

                let layerID = UUID()
                let fileName = "\(targetID.uuidString)_\(layerID.uuidString).png"
                try await Task.detached(priority: .userInitiated) {
                    try VisionMaskService.saveMaskCIImage(maskCI, fileName: fileName, in: maskDir)
                }.value

                guard !Task.isCancelled, self.primaryPhotoID == targetID else {
                    self.isGeneratingMask = false
                    return
                }

                let newLayer = MaskLayerConfig(
                    id: layerID,
                    name: customName ?? kind.rawValue,
                    kind: kind,
                    maskFileName: fileName,
                    invert: inverted
                )
                self.updatePrimaryEdits(label: "新增遮罩：\(kind.rawValue)") { edits in
                    edits.maskLayers.append(newLayer)
                }
                self.selectedMaskID = newLayer.id
                self.showMaskOverlay = true
                self.isGeneratingMask = false
                self.statusMessage = "已新增\(kind.rawValue)遮罩"
                self.showToast("已新增\(kind.rawValue)遮罩", icon: "theatermasks.fill")
            } catch is CancellationError {
                self.isGeneratingMask = false
            } catch {
                guard !Task.isCancelled else {
                    self.isGeneratingMask = false
                    return
                }
                self.isGeneratingMask = false
                self.statusMessage = "產生遮罩失敗：\(error.localizedDescription)"
                self.showToast("產生遮罩失敗", icon: "exclamationmark.triangle")
            }
        }
    }

    public func toggleSAMObjectSelection() {
        guard isSAMSelectionAvailable else {
            showToast(
                "無法啟動：請至「輔助說明 → AI 模型與開源授權」下載完整 SAM 2.1 Tiny (含 PromptEncoder / MaskDecoder)",
                icon: "exclamationmark.triangle.fill"
            )
            return
        }
        isSelectingSAMObject.toggle()
        if isSelectingSAMObject {
            isPickingFocusPoint = false
            showSpatialGuides = false
            statusMessage = "SAM 2.1 選取模式：點擊物件或拖曳框選"
        } else {
            statusMessage = "已退出 SAM 2.1 物件選取模式"
        }
    }

    public func selectSAMObject(points: [(point: CGPoint, label: Int)] = [], box: CGRect? = nil) {
        guard isSAMSelectionAvailable else {
            showToast(
                "無法啟動：請至「輔助說明 → AI 模型與開源授權」下載完整 SAM 2.1 Tiny (含 PromptEncoder / MaskDecoder)",
                icon: "exclamationmark.triangle.fill"
            )
            return
        }
        guard !points.isEmpty || box != nil else { return }
        guard !isGeneratingMask,
              let asset = primaryPhoto,
              let catalog,
              let maskDir = masksDirectory else { return }

        let targetID = asset.id
        let lensModel = asset.lensModel
        let focalLength = asset.focalLength
        isGeneratingMask = true
        statusMessage = "正在執行 SAM 2.1 物件分割..."
        mlModalTaskTitle = "正在執行 SAM 2.1 物件分割..."
        mlModalDetail = "使用 Core ML (SAM 2.1 Tiny) 計算物件遮罩..."
        mlModalProgress = 0.25

        mlModalTask?.cancel()
        mlModalTask = Task {
            defer {
                self.clearMLModal()
                self.mlModalTask = nil
            }
            let url: URL
            if let cached = photoURLCache[targetID] {
                url = cached
            } else {
                let resolved = await catalog.fileURL(for: asset)
                self.photoURLCache[targetID] = resolved
                url = resolved
            }

            do {
                try Task.checkCancellation()
                let baseCI: CIImage? = await Task.detached(priority: .userInitiated) {
                    ImagePipeline.shared.renderProxyCIImage(
                        from: url,
                        edits: EditParameters(),
                        maxLongEdge: 1600,
                        hdrEnabled: false,
                        lensModel: lensModel,
                        focalLength: focalLength
                    )
                }.value

                try Task.checkCancellation()
                guard let baseCI else {
                    self.isGeneratingMask = false
                    self.showToast("無法讀取影像以執行 SAM 2.1 分割", icon: "exclamationmark.triangle")
                    return
                }

                self.mlModalProgress = 0.55
                guard let maskCI = try await SAM2CoreMLService.shared.segment(
                    in: baseCI,
                    points: points,
                    box: box,
                    cacheKey: targetID.uuidString
                ) else {
                    guard !Task.isCancelled else { return }
                    self.isGeneratingMask = false
                    self.statusMessage = "未偵測到物件區域"
                    self.showToast("未偵測到物件區域", icon: "eye.slash")
                    return
                }
                try Task.checkCancellation()

                self.mlModalProgress = 0.85
                let layerID = UUID()
                let fileName = "\(targetID.uuidString)_\(layerID.uuidString).png"
                try await Task.detached(priority: .userInitiated) {
                    try VisionMaskService.saveMaskCIImage(maskCI, fileName: fileName, in: maskDir)
                }.value

                guard !Task.isCancelled, self.primaryPhotoID == targetID else {
                    self.isGeneratingMask = false
                    return
                }

                let existingCount = (self.primaryPhoto?.edits.maskLayers.filter { $0.kind == .samObject }.count ?? 0) + 1
                let layerName = "物件 \(existingCount)"
                let newLayer = MaskLayerConfig(
                    id: layerID,
                    name: layerName,
                    kind: .samObject,
                    maskFileName: fileName
                )
                self.updatePrimaryEdits(label: "SAM 2.1 選取：\(layerName)") { edits in
                    edits.maskLayers.append(newLayer)
                }
                self.selectedMaskID = newLayer.id
                self.showMaskOverlay = true
                self.isSelectingSAMObject = false
                self.isGeneratingMask = false
                self.statusMessage = "已選取物件遮罩：\(layerName)（可調色或移除）"
                self.showToast("已選取物件遮罩（可調色或移除）", icon: "sparkles")
            } catch is CancellationError {
                self.isGeneratingMask = false
            } catch {
                guard !Task.isCancelled else {
                    self.isGeneratingMask = false
                    return
                }
                self.isGeneratingMask = false
                self.statusMessage = "SAM 2.1 物件分割失敗：\(error.localizedDescription)"
                self.showToast("SAM 2.1 物件分割失敗", icon: "exclamationmark.triangle")
            }
        }
    }

    public func removeAndInpaintSelectedMask(_ maskID: UUID) {
        guard isGenerativeInpaintAvailable else {
            showToast(
                "無法啟動生成式移除：尚未安裝本機生成式推論環境 (.venv/r5_ai_runner.py) 與 LaMa 模型",
                icon: "exclamationmark.triangle.fill"
            )
            return
        }
        guard !isRunningAITask,
              let asset = primaryPhoto,
              let layer = asset.edits.maskLayers.first(where: { $0.id == maskID }),
              let maskDir = masksDirectory else { return }

        guard var maskCI = VisionMaskService.loadMaskCIImage(fileName: layer.maskFileName, in: maskDir) else {
            showToast("無法讀取選取的遮罩檔案", icon: "exclamationmark.triangle")
            return
        }
        if layer.invert {
            maskCI = maskCI.applyingFilter("CIColorInvert").cropped(to: maskCI.extent)
        }

        guard let normBox = Self.normalizedBoundingBox(of: maskCI) else {
            showToast("遮罩區域為空，無法移除", icon: "exclamationmark.triangle")
            return
        }

        let tier = selectedInpaintTier
        let prompt = inpaintPrompt
        let seed = inpaintSeed
        stageAIEdits(categoryPrefix: "AI 去人物", label: "AI 去人物 (\(tier.rawValue))") { e in
            e.aiInpaintRegions.append(normBox)
            e.inpaintTier = tier
            e.inpaintPrompt = prompt
            e.inpaintSeed = seed
        }
        showMaskOverlay = false
        statusMessage = "已將「\(layer.name)」加入生成式移除預覽（\(tier.rawValue)，可點「確認套用」）"
        showToast("已將「\(layer.name)」加入生成式移除預覽", icon: "wand.and.stars")
    }

    private static func normalizedBoundingBox(of maskCI: CIImage) -> NormalizedRect? {
        let extent = maskCI.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let longEdge = max(extent.width, extent.height)
        let scale = longEdge > 256.0 ? (256.0 / longEdge) : 1.0
        let scaled = scale < 1.0
            ? maskCI.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : maskCI
        let targetExtent = scaled.extent
        guard let cgImage = ImagePipeline.shared.context.createCGImage(
            scaled,
            from: targetExtent,
            format: .RGBA8,
            colorSpace: ImagePipeline.shared.srgbColorSpace
        ),
        let dataProvider = cgImage.dataProvider,
        let cfData = dataProvider.data,
        let ptr = CFDataGetBytePtr(cfData) else {
            return nil
        }

        let w = cgImage.width
        let h = cgImage.height
        let bpr = cgImage.bytesPerRow
        let bpp = max(1, cgImage.bitsPerPixel / 8)
        var minX = w
        var maxX = -1
        var minY = h
        var maxY = -1

        for y in 0..<h {
            let row = ptr + y * bpr
            for x in 0..<w {
                let lum = row[x * bpp]
                if lum >= 128 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else { return nil }
        let nx = max(0.0, min(1.0, Double(minX) / Double(w)))
        let ny = max(0.0, min(1.0, Double(minY) / Double(h)))
        let nw = max(0.01, min(1.0 - nx, Double(maxX - minX + 1) / Double(w)))
        let nh = max(0.01, min(1.0 - ny, Double(maxY - minY + 1) / Double(h)))
        return NormalizedRect(x: nx, y: ny, width: nw, height: nh)
    }

    public func deleteMaskLayer(_ id: UUID) {
        updatePrimaryEdits(label: "刪除遮罩") { edits in
            edits.maskLayers.removeAll { $0.id == id }
        }
        if selectedMaskID == id {
            selectedMaskID = nil
            showMaskOverlay = false
        }
        showToast("已刪除遮罩", icon: "trash")
    }

    public func evaluatePrimaryFaceFocusQuality() {
        guard let asset = primaryPhoto, let catalog else { return }
        let targetID = asset.id
        let lensModel = asset.lensModel
        let focalLength = asset.focalLength
        statusMessage = "正在評估人臉對焦品質..."
        mlModalTaskTitle = "正在評估人臉對焦品質"
        mlModalDetail = "使用 Apple Vision ANE 分析臉部區域與銳利度..."
        mlModalProgress = 0.35

        mlModalTask?.cancel()
        mlModalTask = Task {
            defer {
                self.clearMLModal()
                self.mlModalTask = nil
            }
            let url: URL
            if let cached = photoURLCache[targetID] {
                url = cached
            } else {
                let resolved = await catalog.fileURL(for: asset)
                self.photoURLCache[targetID] = resolved
                url = resolved
            }
            guard !Task.isCancelled else { return }

            let score: Double? = await Task.detached(priority: .userInitiated) {
                guard let ci = ImagePipeline.shared.renderProxyCIImage(
                    from: url,
                    edits: EditParameters(),
                    maxLongEdge: 1600,
                    hdrEnabled: false,
                    lensModel: lensModel,
                    focalLength: focalLength
                ),
                let cg = ImagePipeline.shared.context.createCGImage(
                    ci,
                    from: ci.extent,
                    format: .RGBA8,
                    colorSpace: ImagePipeline.shared.srgbColorSpace
                ) else { return nil }
                return VisionMaskService.detectFaceFocusQuality(in: cg)
            }.value
            guard !Task.isCancelled else { return }

            if let score {
                self.faceQualityScores[targetID] = score
                let pct = Int((score * 100).rounded())
                self.statusMessage = "人臉對焦品質：\(pct)%"
                self.showToast("人臉對焦品質：\(pct)%", icon: "face.smiling")
            } else {
                self.statusMessage = "未偵測到人臉"
                self.showToast("未偵測到人臉", icon: "person.slash")
            }
        }
    }

    // MARK: - Similar Photo Search (Vision ANE)

    public func findSimilarPhotos() {
        guard !isSearchingSimilar, let target = primaryPhoto, let catalog else { return }
        isSearchingSimilar = true
        isIndexingSimilar = true
        similarSearchProgress = 0.0
        statusMessage = "正在透過 ANE 分析相似照片..."
        mlModalTaskTitle = "正在分析相似照片 (Vision FeaturePrint)"
        mlModalDetail = "正在建立或比對相片特徵向量..."
        mlModalProgress = 0.0

        let allAssets = photos
        let targetID = target.id

        mlModalTask?.cancel()
        mlModalTask = Task {
            defer {
                self.clearMLModal()
                self.mlModalTask = nil
            }
            let prints = await SimilarPhotoIndexer.shared.indexMissingPhotos(
                assets: allAssets,
                catalog: catalog
            ) { done, total in
                Task { @MainActor [weak self] in
                    guard let self, self.isSearchingSimilar else { return }
                    let p = Double(done) / Double(max(1, total))
                    self.similarSearchProgress = p
                    self.mlModalProgress = p
                    self.mlModalDetail = "已索引 \(done) / \(total) 張相片..."
                }
            }
            guard !Task.isCancelled else {
                self.isIndexingSimilar = false
                self.isSearchingSimilar = false
                self.similarSearchProgress = nil
                return
            }
            self.mlModalDetail = "正在比對相似度..."

            let results = await Task.detached(priority: .userInitiated) {
                SimilarPhotoIndexer.shared.findSimilarPhotos(
                    to: targetID,
                    featurePrints: prints,
                    limit: 20,
                    maxDistance: nil
                )
            }.value
            guard !Task.isCancelled else {
                self.isIndexingSimilar = false
                self.isSearchingSimilar = false
                self.similarSearchProgress = nil
                return
            }

            self.isIndexingSimilar = false
            self.isSearchingSimilar = false
            self.similarSearchProgress = nil

            if results.isEmpty {
                self.statusMessage = "未找到其他相似照片"
                self.showToast("未找到其他相似照片", icon: "photo.stack")
                return
            }

            self.similarPhotoIDs = [targetID] + results.map(\.id)
            self.rebuildPhotoCollections()
            let msg = "找到 \(results.count) 張相似照片"
            self.statusMessage = msg
            self.showToast(msg, icon: "sparkles.rectangle.stack")
        }
    }

    public func clearSimilarFilter() {
        guard similarPhotoIDs != nil else { return }
        similarPhotoIDs = nil
        rebuildPhotoCollections()
        statusMessage = "已清除相似照片篩選"
        showToast("已清除相似照片篩選", icon: "line.3.horizontal.decrease.circle")
    }
}
