import Foundation

public enum AppInfo {
    public static let version = "0.8.1"
    public static let build = "2026.12.17.1"
    public static var displayVersion: String { "v\(version) (\(build))" }
}

public struct HistoryNode: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let photoID: UUID
    public let parentID: UUID?
    public let label: String
    public let edits: EditParameters
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        photoID: UUID,
        parentID: UUID?,
        label: String,
        edits: EditParameters,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.photoID = photoID
        self.parentID = parentID
        self.label = label
        self.edits = edits
        self.timestamp = timestamp
    }
}

public struct PhotoHistoryGraph: Codable, Equatable, Sendable {
    public var nodes: [HistoryNode]
    public var currentNodeID: UUID
    public var activeTipNodeID: UUID

    public init(nodes: [HistoryNode], currentNodeID: UUID, activeTipNodeID: UUID) {
        self.nodes = nodes
        self.currentNodeID = currentNodeID
        self.activeTipNodeID = activeTipNodeID
    }
}

public struct NormalizedRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public static let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = max(0, min(1, x))
        self.y = max(0, min(1, y))
        self.width = max(0.05, min(1 - self.x, width))
        self.height = max(0.05, min(1 - self.y, height))
    }
}

public enum CropAspectRatio: String, Codable, CaseIterable, Identifiable, Sendable {
    case free = "Free"
    case original = "Original (3:2)"
    case ratio16x9 = "16:9"
    case ratio4x5 = "4:5"
    case ratio1x1 = "1:1"

    public var id: String { rawValue }

    public var numericRatio: Double? {
        switch self {
        case .free: return nil
        case .original: return 3.0 / 2.0
        case .ratio16x9: return 16.0 / 9.0
        case .ratio4x5: return 4.0 / 5.0
        case .ratio1x1: return 1.0
        }
    }
}

public struct CurvePoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = max(0, min(1, x))
        self.y = max(0, min(1, y))
    }

    public static let defaultPoints: [CurvePoint] = [
        CurvePoint(x: 0.0, y: 0.0),
        CurvePoint(x: 1.0, y: 1.0)
    ]
}

public enum MasterLook: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleNative = "Apple"
    case vicStyle = "Vic 風格"
    case vicNeuralLUT = "Vic AI 3D LUT"
    case natural = "自然現實"
    case leicaClassic = "Leica 經典"
    case sonyCrisp = "Sony 通透"
    case fujiChrome = "富士正片"
    case dramaticHDR = "高動態 HDR"
    case blackAndWhite = "黑白"

    public var id: String { rawValue }
}

public struct LocalToneParameters: Codable, Equatable, Sendable {
    public var exposure: Double = 0.0          // EV: -4.0 ... +4.0
    public var contrast: Double = 0.0          // -1.0 ... +1.0
    public var highlights: Double = 0.0        // -1.0 ... +1.0
    public var shadows: Double = 0.0           // -1.0 ... +1.0
    public var whites: Double = 0.0            // -1.0 ... +1.0
    public var blacks: Double = 0.0            // -1.0 ... +1.0
    public var temperatureShift: Double = 0.0  // -2000 ... +2000 K
    public var tintShift: Double = 0.0         // -150 ... +150
    public var vibrance: Double = 0.0          // -1.0 ... +1.0
    public var saturation: Double = 0.0        // -1.0 ... +1.0
    public var clarity: Double = 0.0           // -1.0 ... +1.0
    public var sharpness: Double = 0.0         // 0.0 ... +1.0

    public init(
        exposure: Double = 0.0,
        contrast: Double = 0.0,
        highlights: Double = 0.0,
        shadows: Double = 0.0,
        whites: Double = 0.0,
        blacks: Double = 0.0,
        temperatureShift: Double = 0.0,
        tintShift: Double = 0.0,
        vibrance: Double = 0.0,
        saturation: Double = 0.0,
        clarity: Double = 0.0,
        sharpness: Double = 0.0
    ) {
        self.exposure = exposure
        self.contrast = contrast
        self.highlights = highlights
        self.shadows = shadows
        self.whites = whites
        self.blacks = blacks
        self.temperatureShift = temperatureShift
        self.tintShift = tintShift
        self.vibrance = vibrance
        self.saturation = saturation
        self.clarity = clarity
        self.sharpness = sharpness
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = LocalToneParameters()
        self.exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? d.exposure
        self.contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? d.contrast
        self.highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? d.highlights
        self.shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? d.shadows
        self.whites = try c.decodeIfPresent(Double.self, forKey: .whites) ?? d.whites
        self.blacks = try c.decodeIfPresent(Double.self, forKey: .blacks) ?? d.blacks
        self.temperatureShift = try c.decodeIfPresent(Double.self, forKey: .temperatureShift) ?? d.temperatureShift
        self.tintShift = try c.decodeIfPresent(Double.self, forKey: .tintShift) ?? d.tintShift
        self.vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance) ?? d.vibrance
        self.saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? d.saturation
        self.clarity = try c.decodeIfPresent(Double.self, forKey: .clarity) ?? d.clarity
        self.sharpness = try c.decodeIfPresent(Double.self, forKey: .sharpness) ?? d.sharpness
    }

    public var isDefault: Bool {
        self == LocalToneParameters()
    }

    public var hasEdits: Bool {
        abs(exposure) > 0.001
            || abs(contrast) > 0.001
            || abs(highlights) > 0.001
            || abs(shadows) > 0.001
            || abs(whites) > 0.001
            || abs(blacks) > 0.001
            || abs(temperatureShift) > 1.0
            || abs(tintShift) > 0.5
            || abs(vibrance) > 0.001
            || abs(saturation) > 0.001
            || abs(clarity) > 0.005
            || abs(sharpness) > 0.005
    }
}

public enum MaskKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case subject = "主體"
    case person = "人像"
    case sky = "天空"
    case brush = "筆刷"
    case samObject = "物件"

    public var id: String { rawValue }
}

public struct MaskLayerConfig: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var kind: MaskKind
    public var maskFileName: String
    public var feather: Double = 8.0
    public var invert: Bool = false
    public var opacity: Double = 1.0
    public var enabled: Bool = true
    public var tone: LocalToneParameters = LocalToneParameters()

    public init(
        id: UUID = UUID(),
        name: String,
        kind: MaskKind,
        maskFileName: String,
        feather: Double = 8.0,
        invert: Bool = false,
        opacity: Double = 1.0,
        enabled: Bool = true,
        tone: LocalToneParameters = LocalToneParameters()
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.maskFileName = maskFileName
        self.feather = feather
        self.invert = invert
        self.opacity = opacity
        self.enabled = enabled
        self.tone = tone
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.kind = try c.decode(MaskKind.self, forKey: .kind)
        self.maskFileName = try c.decode(String.self, forKey: .maskFileName)
        self.feather = try c.decodeIfPresent(Double.self, forKey: .feather) ?? 8.0
        self.invert = try c.decodeIfPresent(Bool.self, forKey: .invert) ?? false
        self.opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 1.0
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.tone = try c.decodeIfPresent(LocalToneParameters.self, forKey: .tone) ?? LocalToneParameters()
    }
}

public struct LensBlurConfig: Codable, Equatable, Sendable {
    public var enabled: Bool = false
    public var blurAmount: Double = 0.45       // 0.0 ... 1.0
    public var focusDepth: Double = 0.5        // 0.0 ... 1.0 (0 = near/foreground, 1 = far/background)
    public var focusX: Double = 0.5            // 0.0 ... 1.0
    public var focusY: Double = 0.5            // 0.0 ... 1.0
    public var bokehBoost: Double = 0.25       // 0.0 ... 1.0

    public init(
        enabled: Bool = false,
        blurAmount: Double = 0.45,
        focusDepth: Double = 0.5,
        focusX: Double = 0.5,
        focusY: Double = 0.5,
        bokehBoost: Double = 0.25
    ) {
        self.enabled = enabled
        self.blurAmount = blurAmount
        self.focusDepth = focusDepth
        self.focusX = focusX
        self.focusY = focusY
        self.bokehBoost = bokehBoost
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = LensBlurConfig()
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        self.blurAmount = try c.decodeIfPresent(Double.self, forKey: .blurAmount) ?? d.blurAmount
        self.focusDepth = try c.decodeIfPresent(Double.self, forKey: .focusDepth) ?? d.focusDepth
        self.focusX = try c.decodeIfPresent(Double.self, forKey: .focusX) ?? d.focusX
        self.focusY = try c.decodeIfPresent(Double.self, forKey: .focusY) ?? d.focusY
        self.bokehBoost = try c.decodeIfPresent(Double.self, forKey: .bokehBoost) ?? d.bokehBoost
    }
}

public enum InpaintTier: String, Codable, CaseIterable, Identifiable, Sendable {
    case fast = "極速"
    case fine = "精細"
    case generative = "生成式"

    public var id: String { rawValue }
}

public enum HSLColorBand: String, Codable, CaseIterable, Sendable, Hashable {
    case red, orange, yellow, green, aqua, blue, purple, magenta

    public var displayName: String {
        switch self {
        case .red: return "紅"
        case .orange: return "橙"
        case .yellow: return "黃"
        case .green: return "綠"
        case .aqua: return "青"
        case .blue: return "藍"
        case .purple: return "紫"
        case .magenta: return "洋紅"
        }
    }

    public var centerHueDegrees: Float {
        switch self {
        case .red: return 0
        case .orange: return 30
        case .yellow: return 60
        case .green: return 120
        case .aqua: return 180
        case .blue: return 240
        case .purple: return 285
        case .magenta: return 330
        }
    }
}

public struct HSLChannelAdjustment: Codable, Equatable, Sendable {
    public var hue: Double = 0.0        // -1.0 ... +1.0
    public var saturation: Double = 0.0 // -1.0 ... +1.0
    public var luminance: Double = 0.0  // -1.0 ... +1.0
    public init(hue: Double = 0, saturation: Double = 0, luminance: Double = 0) {
        self.hue = hue
        self.saturation = saturation
        self.luminance = luminance
    }
    public var isZero: Bool {
        abs(hue) < 0.001 && abs(saturation) < 0.001 && abs(luminance) < 0.001
    }
}

public enum SmartEnhanceOverlayMode: String, CaseIterable, Codable, Sendable {
    case none
    case depth
    case subjectMask
    case skinMask

    public var displayName: String {
        switch self {
        case .none: return "正常"
        case .depth: return "深度圖"
        case .subjectMask: return "主體"
        case .skinMask: return "膚色"
        }
    }
}

public enum SmartEnhanceStylePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case balanced, cinematic, analogFilm, vividHDR, softPortrait, bwDrama

    public static let uiPresets: [SmartEnhanceStylePreset] = [.balanced, .softPortrait, .vividHDR]

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .balanced: return "均衡"
        case .cinematic: return "電影青橙"
        case .analogFilm: return "底片暖調"
        case .vividHDR: return "風景"
        case .softPortrait: return "柔美"
        case .bwDrama: return "黑白高反差"
        }
    }

    public func buildSettings(intensity: Double = 1.0) -> SmartEnhanceSettings {
        let t = min(max(intensity, 0.0), 1.5)
        switch self {
        case .balanced:
            return SmartEnhanceSettings(
                enabled: true, preset: .balanced, styleIntensity: t,
                subjectPop: 0.50 * t, landscapeClarity: 0.20 * t,
                trueToLifeSkin: 0.25 * t, warmGlow: 0.15 * t,
                vibrance: 0.10 * t, contrast: 1.0, warmth: 0.0
            )
        case .cinematic:
            return SmartEnhanceSettings(
                enabled: true, preset: .cinematic, styleIntensity: t,
                subjectPop: 0.65 * t, landscapeClarity: 0.35 * t,
                trueToLifeSkin: 0.20 * t, warmGlow: 0.30 * t,
                vibrance: -0.18 * t, contrast: 1.0 + 0.12 * t, warmth: -0.12 * t
            )
        case .analogFilm:
            return SmartEnhanceSettings(
                enabled: true, preset: .analogFilm, styleIntensity: t,
                subjectPop: 0.40 * t, landscapeClarity: 0.15 * t,
                trueToLifeSkin: 0.30 * t, warmGlow: 0.45 * t,
                vibrance: -0.15 * t, contrast: 1.0 + 0.05 * t, warmth: 0.18 * t
            )
        case .vividHDR:
            return SmartEnhanceSettings(
                enabled: true, preset: .vividHDR, styleIntensity: t,
                subjectPop: 0.30 * t, landscapeClarity: 0.40 * t,
                trueToLifeSkin: 0.15 * t, warmGlow: 0.10 * t,
                vibrance: 0.28 * t, contrast: 1.0 + 0.03 * t, warmth: 0.0
            )
        case .softPortrait:
            return SmartEnhanceSettings(
                enabled: true, preset: .softPortrait, styleIntensity: t,
                subjectPop: 0.70 * t, landscapeClarity: 0.10 * t,
                trueToLifeSkin: 0.45 * t, warmGlow: 0.55 * t,
                vibrance: 0.05 * t, contrast: 1.0 - 0.04 * t, warmth: 0.08 * t
            )
        case .bwDrama:
            return SmartEnhanceSettings(
                enabled: true, preset: .bwDrama, styleIntensity: t,
                subjectPop: 0.65 * t, landscapeClarity: 0.50 * t,
                trueToLifeSkin: 0.10 * t, warmGlow: 0.0,
                vibrance: -1.0, contrast: 1.0 + 0.22 * t, warmth: 0.0, isMonochrome: true
            )
        }
    }
}

public struct SmartEnhanceSettings: Equatable, Codable, Sendable {
    public var enabled: Bool = false
    public var preset: SmartEnhanceStylePreset = .balanced
    public var styleIntensity: Double = 1.0
    public var autoLevelEnabled: Bool = true
    public var autoLevelDegrees: Double = 0.0
    public var subjectPop: Double = 0.50
    public var landscapeClarity: Double = 0.20
    public var trueToLifeSkin: Double = 0.25
    public var warmGlow: Double = 0.15
    public var vibrance: Double = 0.10
    public var exposure: Double = 0.0
    public var contrast: Double = 1.0
    public var highlights: Double = 1.0
    public var shadows: Double = 0.0
    public var warmth: Double = 0.0
    public var isMonochrome: Bool = false

    public init(
        enabled: Bool = false,
        preset: SmartEnhanceStylePreset = .balanced,
        styleIntensity: Double = 1.0,
        autoLevelEnabled: Bool = true,
        autoLevelDegrees: Double = 0.0,
        subjectPop: Double = 0.50,
        landscapeClarity: Double = 0.20,
        trueToLifeSkin: Double = 0.25,
        warmGlow: Double = 0.15,
        vibrance: Double = 0.10,
        exposure: Double = 0.0,
        contrast: Double = 1.0,
        highlights: Double = 1.0,
        shadows: Double = 0.0,
        warmth: Double = 0.0,
        isMonochrome: Bool = false
    ) {
        self.enabled = enabled
        self.preset = preset
        self.styleIntensity = styleIntensity
        self.autoLevelEnabled = autoLevelEnabled
        self.autoLevelDegrees = autoLevelDegrees
        self.subjectPop = subjectPop
        self.landscapeClarity = landscapeClarity
        self.trueToLifeSkin = trueToLifeSkin
        self.warmGlow = warmGlow
        self.vibrance = vibrance
        self.exposure = exposure
        self.contrast = contrast
        self.highlights = highlights
        self.shadows = shadows
        self.warmth = warmth
        self.isMonochrome = isMonochrome
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SmartEnhanceSettings()
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        self.preset = try c.decodeIfPresent(SmartEnhanceStylePreset.self, forKey: .preset) ?? d.preset
        self.styleIntensity = try c.decodeIfPresent(Double.self, forKey: .styleIntensity) ?? d.styleIntensity
        self.autoLevelEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoLevelEnabled) ?? d.autoLevelEnabled
        self.autoLevelDegrees = try c.decodeIfPresent(Double.self, forKey: .autoLevelDegrees) ?? d.autoLevelDegrees
        self.subjectPop = try c.decodeIfPresent(Double.self, forKey: .subjectPop) ?? d.subjectPop
        self.landscapeClarity = try c.decodeIfPresent(Double.self, forKey: .landscapeClarity) ?? d.landscapeClarity
        self.trueToLifeSkin = try c.decodeIfPresent(Double.self, forKey: .trueToLifeSkin) ?? d.trueToLifeSkin
        self.warmGlow = try c.decodeIfPresent(Double.self, forKey: .warmGlow) ?? d.warmGlow
        self.vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance) ?? d.vibrance
        self.exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? d.exposure
        self.contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? d.contrast
        self.highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? d.highlights
        self.shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? d.shadows
        self.warmth = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? d.warmth
        self.isMonochrome = try c.decodeIfPresent(Bool.self, forKey: .isMonochrome) ?? d.isMonochrome
    }
}

public enum MLEnhanceRerunMode: String, Sendable {
    case full
    case gradingOnly
    case postOnly
}

public enum MLEnhanceDebugOverlay: String, CaseIterable, Identifiable, Codable, Sendable {
    case none
    case p1Skin
    case p2Subject
    case p3SkyRaw
    case p3SkyGuided
    case p3SkyFinal
    case p3FoliageRaw
    case p3FoliageFinal
    case p3WaterFinal
    case p3ArchFinal
    case p4Background
    case p4Depth
    case segFormerMap
    case stage0
    case stage1
    case stage2
    case stage3

    public var id: String { rawValue }

    public static var maskCases: [MLEnhanceDebugOverlay] {
        [
            .segFormerMap, .p1Skin, .p2Subject,
            .p3SkyRaw, .p3SkyGuided, .p3SkyFinal,
            .p3FoliageRaw, .p3FoliageFinal,
            .p3WaterFinal, .p3ArchFinal,
            .p4Background, .p4Depth
        ]
    }

    public static var stageCases: [MLEnhanceDebugOverlay] {
        [.none, .stage0, .stage1, .stage2, .stage3]
    }

    public var displayName: String {
        switch self {
        case .none: return "正常"
        case .p1Skin: return "P1 BiSeNet 皮膚"
        case .p2Subject: return "P2 BiRefNet 主體"
        case .p3SkyRaw: return "P3 天空 (原始)"
        case .p3SkyGuided: return "P3 天空 (GuidedFilter)"
        case .p3SkyFinal: return "P3 天空 (最終扣主體)"
        case .p3FoliageRaw: return "P3 草地 (原始)"
        case .p3FoliageFinal: return "P3 草地 (最終)"
        case .p3WaterFinal: return "P3 水景"
        case .p3ArchFinal: return "P3 建築"
        case .p4Background: return "P4 背景"
        case .p4Depth: return "P4 Depth 景深圖"
        case .segFormerMap: return "SegFormer 語意全圖"
        case .stage0: return "Stage 0 原圖"
        case .stage1: return "Stage 1 降噪"
        case .stage2: return "Stage 2 調色"
        case .stage3: return "Stage 3 銳化"
        }
    }

    public var shortTitle: String {
        switch self {
        case .none: return "正常"
        case .p1Skin: return "P1 皮膚"
        case .p2Subject: return "P2 主體"
        case .p3SkyRaw: return "P3 天空(原)"
        case .p3SkyGuided: return "P3 天空(柔邊)"
        case .p3SkyFinal: return "P3 天空(最終)"
        case .p3FoliageRaw: return "P3 草地(原)"
        case .p3FoliageFinal: return "P3 草地(最終)"
        case .p3WaterFinal: return "P3 水景"
        case .p3ArchFinal: return "P3 建築"
        case .p4Background: return "P4 背景"
        case .p4Depth: return "P4 景深"
        case .segFormerMap: return "語意全圖"
        case .stage0: return "S0 原圖"
        case .stage1: return "S1 降噪"
        case .stage2: return "S2 調色"
        case .stage3: return "S3 銳化"
        }
    }
}

public struct MLAutoRecommendation: Equatable, Codable, Sendable {
    public var skinRefine: Double = 0.0
    public var subjectRelativeEV: Double = 0.0
    public var skyBoost: Double = 0.0
    public var foliageBoost: Double = 0.0
    public var backgroundDim: Double = 0.0
    public var landscapeVibrance: Double = 0.0
    public var denoiseStrength: Double = 0.0
    public var diagnosisSummary: String = ""

    public init(
        skinRefine: Double = 0.0,
        subjectRelativeEV: Double = 0.0,
        skyBoost: Double = 0.0,
        foliageBoost: Double = 0.0,
        backgroundDim: Double = 0.0,
        landscapeVibrance: Double = 0.0,
        denoiseStrength: Double = 0.0,
        diagnosisSummary: String = ""
    ) {
        self.skinRefine = skinRefine
        self.subjectRelativeEV = subjectRelativeEV
        self.skyBoost = skyBoost
        self.foliageBoost = foliageBoost
        self.backgroundDim = backgroundDim
        self.landscapeVibrance = landscapeVibrance
        self.denoiseStrength = denoiseStrength
        self.diagnosisSummary = diagnosisSummary
    }
}

public struct MLEnhanceSettings: Equatable, Codable, Sendable {
    public var enabled: Bool = false
    public var skinRefine: Double = 0.0
    public var subjectRelativeEV: Double = 0.0
    public var skyBoost: Double = 0.0
    public var foliageBoost: Double = 0.0
    public var backgroundDim: Double = 0.0
    public var landscapeVibrance: Double = 0.0
    public var lutStrength: Double = 1.0
    public var denoiseStrength: Double = 0.0
    public var sharpenStrength: Double = 0.25
    public var subtractSubjectFromLandscape: Bool = true
    public var overlayOnOriginal: Bool = true
    public var lastRecommendation: MLAutoRecommendation? = nil

    public init(
        enabled: Bool = false,
        skinRefine: Double = 0.0,
        subjectRelativeEV: Double = 0.0,
        skyBoost: Double = 0.0,
        foliageBoost: Double = 0.0,
        backgroundDim: Double = 0.0,
        landscapeVibrance: Double = 0.0,
        lutStrength: Double = 1.0,
        denoiseStrength: Double = 0.0,
        sharpenStrength: Double = 0.25,
        subtractSubjectFromLandscape: Bool = true,
        overlayOnOriginal: Bool = true,
        lastRecommendation: MLAutoRecommendation? = nil
    ) {
        self.enabled = enabled
        self.skinRefine = skinRefine
        self.subjectRelativeEV = subjectRelativeEV
        self.skyBoost = skyBoost
        self.foliageBoost = foliageBoost
        self.backgroundDim = backgroundDim
        self.landscapeVibrance = landscapeVibrance
        self.lutStrength = lutStrength
        self.denoiseStrength = denoiseStrength
        self.sharpenStrength = sharpenStrength
        self.subtractSubjectFromLandscape = subtractSubjectFromLandscape
        self.overlayOnOriginal = overlayOnOriginal
        self.lastRecommendation = lastRecommendation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MLEnhanceSettings()
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        self.skinRefine = try c.decodeIfPresent(Double.self, forKey: .skinRefine) ?? d.skinRefine
        self.subjectRelativeEV = try c.decodeIfPresent(Double.self, forKey: .subjectRelativeEV) ?? d.subjectRelativeEV
        self.skyBoost = try c.decodeIfPresent(Double.self, forKey: .skyBoost) ?? d.skyBoost
        self.foliageBoost = try c.decodeIfPresent(Double.self, forKey: .foliageBoost) ?? d.foliageBoost
        self.backgroundDim = try c.decodeIfPresent(Double.self, forKey: .backgroundDim) ?? d.backgroundDim
        self.landscapeVibrance = try c.decodeIfPresent(Double.self, forKey: .landscapeVibrance) ?? d.landscapeVibrance
        self.lutStrength = try c.decodeIfPresent(Double.self, forKey: .lutStrength) ?? d.lutStrength
        self.denoiseStrength = try c.decodeIfPresent(Double.self, forKey: .denoiseStrength) ?? d.denoiseStrength
        self.sharpenStrength = try c.decodeIfPresent(Double.self, forKey: .sharpenStrength) ?? d.sharpenStrength
        self.subtractSubjectFromLandscape = try c.decodeIfPresent(Bool.self, forKey: .subtractSubjectFromLandscape) ?? d.subtractSubjectFromLandscape
        self.overlayOnOriginal = try c.decodeIfPresent(Bool.self, forKey: .overlayOnOriginal) ?? d.overlayOnOriginal
        self.lastRecommendation = try c.decodeIfPresent(MLAutoRecommendation.self, forKey: .lastRecommendation)
    }

    public mutating func apply(_ rec: MLAutoRecommendation) {
        self.skinRefine = rec.skinRefine
        self.subjectRelativeEV = rec.subjectRelativeEV
        self.skyBoost = rec.skyBoost
        self.foliageBoost = rec.foliageBoost
        self.backgroundDim = rec.backgroundDim
        self.landscapeVibrance = rec.landscapeVibrance
        self.denoiseStrength = rec.denoiseStrength
        self.lastRecommendation = rec
    }
}

public enum HealingBrushMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case heal = "無縫修復"
    case clone = "仿製圖章"
    case flux2Generative = "FLUX.2 生成"
    case qwenGenerative = "Qwen 生成"
    public var id: String { rawValue }

    public var isGenerative: Bool {
        self == .flux2Generative || self == .qwenGenerative
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let matched = HealingBrushMode(rawValue: raw) {
            self = matched
        } else if raw == "SD 1.5 生成" {
            // Migrate legacy SD 1.5 strokes seamlessly to FLUX.2-klein-4B
            self = .flux2Generative
        } else {
            self = .heal
        }
    }
}

public struct QwenPromptPreset: Identifiable, Sendable {
    public let id: String
    public let label: String
    public let prompt: String

    public static let all: [QwenPromptPreset] = [
        QwenPromptPreset(id: "remove_obj", label: "移除物件", prompt: ""),
        QwenPromptPreset(id: "remove_bokeh", label: "失焦背景", prompt: "移除遮罩內物件，無縫延續周圍焦外失焦的柔和背景散景與光影過渡，維持相同淺景深模糊程度與微弱顆粒，絕不產生銳利邊緣或清晰紋理"),
        QwenPromptPreset(id: "remove_person", label: "移除人物", prompt: "完全移除圖中人物，自然無縫延續後方建築、地面與背景環境，嚴格匹配周圍光線、色彩與景深模糊程度，攝影寫實"),
        QwenPromptPreset(id: "extend_bg", label: "延續背景", prompt: "自然延續周圍背景紋理與結構，嚴格匹配原本光影方向、景深與清晰或失焦程度，攝影寫實"),
        QwenPromptPreset(id: "grass", label: "草地花叢", prompt: "自然茂密的綠色草地與植物，嚴格符合周圍光影、景深與焦外模糊程度，攝影寫實"),
        QwenPromptPreset(id: "wall", label: "建築牆面", prompt: "乾淨自然的建築牆面與石磚紋理，保持原有光影、景深與質感，攝影寫實"),
        QwenPromptPreset(id: "water", label: "自然水面", prompt: "自然的水面波紋與倒影，嚴格匹配周圍水色、光線與景深模糊程度（焦外維持柔和失焦），攝影寫實")
    ]
}

public struct DiffusionPromptPreset: Identifiable, Sendable {
    public let id: String
    public let label: String
    public let prompt: String

    public static let all: [DiffusionPromptPreset] = [
        DiffusionPromptPreset(id: "auto", label: "自動延續", prompt: ""),
        DiffusionPromptPreset(id: "bokeh", label: "失焦背景", prompt: "seamless out-of-focus soft bokeh background matching surrounding blur level, shallow depth of field, soft defocused texture, matching grain and lighting, no sharp edges"),
        DiffusionPromptPreset(id: "remove", label: "移除人物/雜物", prompt: "empty clean natural background, seamless matching surrounding texture, lighting, grain, and exact depth of field blur level, photorealistic"),
        DiffusionPromptPreset(id: "grass", label: "草地", prompt: "natural green grass and foliage matching surrounding depth of field and focus blur, photorealistic"),
        DiffusionPromptPreset(id: "water", label: "水面", prompt: "natural water surface matching surrounding ripples, reflections, and exact focus or out-of-focus blur level, photorealistic"),
        DiffusionPromptPreset(id: "sand", label: "泥土石礫", prompt: "natural wet sand, pebbles and riverbank ground texture matching surrounding depth of field, photorealistic"),
        DiffusionPromptPreset(id: "sky", label: "天空", prompt: "natural sky with soft clouds, seamless lighting and focus softness, photorealistic"),
        DiffusionPromptPreset(id: "skin", label: "皮膚", prompt: "natural skin texture matching surrounding focus softness and lighting, photorealistic"),
        DiffusionPromptPreset(id: "wall", label: "建築牆面", prompt: "clean natural wall and architectural surface texture matching surrounding lighting and depth of field, photorealistic")
    ]
}

public struct HealingPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct HealingStroke: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var mode: HealingBrushMode
    public var points: [HealingPoint]
    public var sourceOffset: HealingPoint
    public var radius: Double
    public var feather: Double
    public var opacity: Double
    public var seed: UInt32
    public var steps: Int
    public var isVisible: Bool
    public var prompt: String
    public var negativePrompt: String
    public var roiScale: Double

    public init(
        id: UUID = UUID(),
        mode: HealingBrushMode = .heal,
        points: [HealingPoint],
        sourceOffset: HealingPoint,
        radius: Double = 0.025,
        feather: Double = 0.45,
        opacity: Double = 1.0,
        seed: UInt32 = 42,
        steps: Int = 4,
        isVisible: Bool = true,
        prompt: String = "",
        negativePrompt: String = "",
        roiScale: Double = 2.4
    ) {
        self.id = id
        self.mode = mode
        self.points = points
        self.sourceOffset = sourceOffset
        self.radius = radius
        self.feather = feather
        self.opacity = opacity
        self.seed = seed
        self.steps = steps
        self.isVisible = isVisible
        self.prompt = prompt
        self.negativePrompt = negativePrompt
        self.roiScale = roiScale
    }

    private enum CodingKeys: String, CodingKey {
        case id, mode, points, sourceOffset, radius, feather, opacity, seed, steps, isVisible, prompt, negativePrompt, roiScale
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.mode = try c.decodeIfPresent(HealingBrushMode.self, forKey: .mode) ?? .heal
        self.points = try c.decodeIfPresent([HealingPoint].self, forKey: .points) ?? []
        self.sourceOffset = try c.decodeIfPresent(HealingPoint.self, forKey: .sourceOffset) ?? HealingPoint(x: 0.08, y: 0.0)
        self.radius = try c.decodeIfPresent(Double.self, forKey: .radius) ?? 0.025
        self.feather = try c.decodeIfPresent(Double.self, forKey: .feather) ?? 0.45
        self.opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 1.0
        self.seed = try c.decodeIfPresent(UInt32.self, forKey: .seed) ?? 42
        self.steps = try c.decodeIfPresent(Int.self, forKey: .steps) ?? 4
        self.isVisible = try c.decodeIfPresent(Bool.self, forKey: .isVisible) ?? true
        self.prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        self.negativePrompt = try c.decodeIfPresent(String.self, forKey: .negativePrompt) ?? ""
        self.roiScale = try c.decodeIfPresent(Double.self, forKey: .roiScale) ?? 2.4
    }
}

public struct EditParameters: Codable, Equatable, Sendable {
    // Tone & Color
    public var exposure: Double = 0.0          // EV: -4.0 ... +4.0
    public var contrast: Double = 0.0          // -1.0 ... +1.0
    public var highlights: Double = 0.0        // -1.0 ... +1.0
    public var shadows: Double = 0.0           // -1.0 ... +1.0
    public var whites: Double = 0.0            // -1.0 ... +1.0
    public var blacks: Double = 0.0            // -1.0 ... +1.0
    public var temperatureShift: Double = 0.0  // -2000 ... +2000 K
    public var tintShift: Double = 0.0         // -150 ... +150
    public var vibrance: Double = 0.0          // -1.0 ... +1.0
    public var saturation: Double = 0.0        // -1.0 ... +1.0
    public var hueRotation: Double = 0.0       // -180.0 ... +180.0 degrees

    // Levels (色階) & RGB Tone Curves (曲線) & Detail
    public var levelsBlack: Double = 0.0       // 0.0 ... 0.5
    public var levelsGamma: Double = 1.0       // 0.4 ... 2.2
    public var levelsWhite: Double = 1.0       // 0.5 ... 1.0
    public var curvePoints: [CurvePoint] = CurvePoint.defaultPoints
    public var curveRed: [CurvePoint] = CurvePoint.defaultPoints
    public var curveGreen: [CurvePoint] = CurvePoint.defaultPoints
    public var curveBlue: [CurvePoint] = CurvePoint.defaultPoints
    public var colorMixer: [HSLColorBand: HSLChannelAdjustment] = [:]
    public var clarity: Double = 0.0           // -1.0 ... +1.0
    public var sharpness: Double = 0.35        // 0.0 ... +1.0 (default subtle RAW sharpen)
    public var selectedLook: MasterLook? = .appleNative
    public var styleIntensity: Double = 1.0    // 0.0 ... 1.0 (style strength)

    /// Deterministic, editable Apple baseline tone/color values shared by import and the Apple style button.
    public static func appleStylePreset(preservingFrom base: EditParameters = EditParameters()) -> EditParameters {
        var e = base
        e.exposure = 0.25
        e.contrast = 0.10
        e.highlights = 0.15
        e.shadows = -0.18
        e.whites = 0.06
        e.blacks = -0.05
        e.temperatureShift = 0.0
        e.tintShift = 0.0
        e.vibrance = 0.12
        e.saturation = 0.02
        e.hueRotation = 0.0
        e.curvePoints = CurvePoint.defaultPoints
        e.curveRed = CurvePoint.defaultPoints
        e.curveGreen = CurvePoint.defaultPoints
        e.curveBlue = CurvePoint.defaultPoints
        e.selectedLook = .appleNative
        return e
    }

    // HDR Rendering
    public var hdrHeadroom: Double = 2.5       // 1.0 ... 4.0 stops

    // Lens & Spatial Geometry
    public var lensCorrectionEnabled: Bool = true
    public var lensDistortion: Double = 0.0        // -0.5 ... +0.5
    public var lensVignette: Double = 0.0          // -1.0 ... +1.0
    public var perspectiveVertical: Double = 0.0   // -1.0 ... +1.0
    public var perspectiveHorizontal: Double = 0.0 // -1.0 ... +1.0
    public var rotationDegrees: Double = 0.0       // -45 ... +45
    public var quarterTurns: Int = 0               // 0, 1, 2, 3
    public var cropRect: NormalizedRect? = nil
    public var cropAspectRatio: CropAspectRatio = .free

    // AI Edits (applied only when user runs an AI tool)
    public var aiDenoiseStrength: Double = 0.0 // 0.0 ... 1.0
    public var aiInpaintRegions: [NormalizedRect] = []
    public var aiInpaintStrokes: [[[Double]]] = [] // Array of strokes, each stroke is [[x, y], ...] normalized
    public var aiInpaintBrushNormalized: Double = 0.025
    public var inpaintTier: InpaintTier = .fine
    public var inpaintPrompt: String = ""
    public var inpaintSeed: Int = 0
    public var aiOutpaintPadding: Double = 0.0 // 0.0 ... 0.20

    // Reference Color Match (MKL color transfer; target statistics are embedded so export
    // never depends on the reference photo still existing)
    public var aiColorMatchSourceId: UUID? = nil
    // Optional so catalogs/sidecars written before v0.5.0 still decode (missing key -> nil)
    public var aiColorMatch: ColorMatchSettings? = nil

    // Local Masking Layers (non-destructive; mask PNGs stored in .r5studio/masks/)
    public var maskLayers: [MaskLayerConfig] = []

    // AI Depth Lens Blur / Bokeh
    public var lensBlur: LensBlurConfig = LensBlurConfig()

    // Smart Enhance (MLXStudio 2-stage AI semantic color/tone pipeline)
    public var smartEnhance: SmartEnhanceSettings = SmartEnhanceSettings()

    // ML Enhance (4-Layer Priority Multi-Model Engine)
    public var mlEnhance: MLEnhanceSettings = MLEnhanceSettings()

    // Non-Destructive Healing / Clone Brush Strokes (Stage 0.5)
    public var healingStrokes: [HealingStroke] = []

    private enum CodingKeys: String, CodingKey {
        case exposure
        case contrast
        case highlights
        case shadows
        case whites
        case blacks
        case temperatureShift
        case tintShift
        case vibrance
        case saturation
        case hueRotation
        case levelsBlack
        case levelsGamma
        case levelsWhite
        case curvePoints
        case curveRed
        case curveGreen
        case curveBlue
        case colorMixer
        case clarity
        case sharpness
        case selectedLook
        case styleIntensity
        case hdrHeadroom
        case lensCorrectionEnabled
        case lensDistortion
        case lensVignette
        case perspectiveVertical
        case perspectiveHorizontal
        case rotationDegrees
        case quarterTurns
        case cropRect
        case cropAspectRatio
        case aiDenoiseStrength
        case aiInpaintRegions
        case aiInpaintStrokes
        case aiInpaintBrushNormalized
        case inpaintTier
        case inpaintPrompt
        case inpaintSeed
        case aiOutpaintPadding
        case aiColorMatchSourceId
        case aiColorMatch
        case maskLayers
        case lensBlur
        case smartEnhance
        case mlEnhance
        case healingStrokes
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EditParameters()
        self.exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? d.exposure
        self.contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? d.contrast
        self.highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? d.highlights
        self.shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? d.shadows
        self.whites = try c.decodeIfPresent(Double.self, forKey: .whites) ?? d.whites
        self.blacks = try c.decodeIfPresent(Double.self, forKey: .blacks) ?? d.blacks
        self.temperatureShift = try c.decodeIfPresent(Double.self, forKey: .temperatureShift) ?? d.temperatureShift
        self.tintShift = try c.decodeIfPresent(Double.self, forKey: .tintShift) ?? d.tintShift
        self.vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance) ?? d.vibrance
        self.saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? d.saturation
        self.hueRotation = try c.decodeIfPresent(Double.self, forKey: .hueRotation) ?? d.hueRotation
        self.levelsBlack = try c.decodeIfPresent(Double.self, forKey: .levelsBlack) ?? d.levelsBlack
        self.levelsGamma = try c.decodeIfPresent(Double.self, forKey: .levelsGamma) ?? d.levelsGamma
        self.levelsWhite = try c.decodeIfPresent(Double.self, forKey: .levelsWhite) ?? d.levelsWhite
        self.curvePoints = try c.decodeIfPresent([CurvePoint].self, forKey: .curvePoints) ?? d.curvePoints
        self.curveRed = try c.decodeIfPresent([CurvePoint].self, forKey: .curveRed) ?? d.curveRed
        self.curveGreen = try c.decodeIfPresent([CurvePoint].self, forKey: .curveGreen) ?? d.curveGreen
        self.curveBlue = try c.decodeIfPresent([CurvePoint].self, forKey: .curveBlue) ?? d.curveBlue
        self.colorMixer = try c.decodeIfPresent([HSLColorBand: HSLChannelAdjustment].self, forKey: .colorMixer) ?? [:]
        self.clarity = try c.decodeIfPresent(Double.self, forKey: .clarity) ?? d.clarity
        self.sharpness = try c.decodeIfPresent(Double.self, forKey: .sharpness) ?? d.sharpness
        self.selectedLook = try c.decodeIfPresent(MasterLook.self, forKey: .selectedLook)
        self.styleIntensity = try c.decodeIfPresent(Double.self, forKey: .styleIntensity) ?? 1.0
        self.hdrHeadroom = try c.decodeIfPresent(Double.self, forKey: .hdrHeadroom) ?? d.hdrHeadroom
        self.lensCorrectionEnabled = try c.decodeIfPresent(Bool.self, forKey: .lensCorrectionEnabled) ?? d.lensCorrectionEnabled
        self.lensDistortion = try c.decodeIfPresent(Double.self, forKey: .lensDistortion) ?? d.lensDistortion
        self.lensVignette = try c.decodeIfPresent(Double.self, forKey: .lensVignette) ?? d.lensVignette
        self.perspectiveVertical = try c.decodeIfPresent(Double.self, forKey: .perspectiveVertical) ?? d.perspectiveVertical
        self.perspectiveHorizontal = try c.decodeIfPresent(Double.self, forKey: .perspectiveHorizontal) ?? d.perspectiveHorizontal
        self.rotationDegrees = try c.decodeIfPresent(Double.self, forKey: .rotationDegrees) ?? d.rotationDegrees
        self.quarterTurns = try c.decodeIfPresent(Int.self, forKey: .quarterTurns) ?? d.quarterTurns
        self.cropRect = try c.decodeIfPresent(NormalizedRect.self, forKey: .cropRect)
        self.cropAspectRatio = try c.decodeIfPresent(CropAspectRatio.self, forKey: .cropAspectRatio) ?? d.cropAspectRatio
        self.aiDenoiseStrength = try c.decodeIfPresent(Double.self, forKey: .aiDenoiseStrength) ?? d.aiDenoiseStrength
        self.aiInpaintRegions = try c.decodeIfPresent([NormalizedRect].self, forKey: .aiInpaintRegions) ?? d.aiInpaintRegions
        self.aiInpaintStrokes = try c.decodeIfPresent([[[Double]]].self, forKey: .aiInpaintStrokes) ?? d.aiInpaintStrokes
        self.aiInpaintBrushNormalized = try c.decodeIfPresent(Double.self, forKey: .aiInpaintBrushNormalized) ?? d.aiInpaintBrushNormalized
        self.inpaintTier = try c.decodeIfPresent(InpaintTier.self, forKey: .inpaintTier) ?? d.inpaintTier
        self.inpaintPrompt = try c.decodeIfPresent(String.self, forKey: .inpaintPrompt) ?? d.inpaintPrompt
        self.inpaintSeed = try c.decodeIfPresent(Int.self, forKey: .inpaintSeed) ?? d.inpaintSeed
        self.aiOutpaintPadding = try c.decodeIfPresent(Double.self, forKey: .aiOutpaintPadding) ?? d.aiOutpaintPadding
        self.aiColorMatchSourceId = try c.decodeIfPresent(UUID.self, forKey: .aiColorMatchSourceId)
        self.aiColorMatch = try c.decodeIfPresent(ColorMatchSettings.self, forKey: .aiColorMatch)
        self.maskLayers = try c.decodeIfPresent([MaskLayerConfig].self, forKey: .maskLayers) ?? d.maskLayers
        self.lensBlur = try c.decodeIfPresent(LensBlurConfig.self, forKey: .lensBlur) ?? d.lensBlur
        self.smartEnhance = try c.decodeIfPresent(SmartEnhanceSettings.self, forKey: .smartEnhance) ?? d.smartEnhance
        self.mlEnhance = try c.decodeIfPresent(MLEnhanceSettings.self, forKey: .mlEnhance) ?? d.mlEnhance
        self.healingStrokes = try c.decodeIfPresent([HealingStroke].self, forKey: .healingStrokes) ?? []
    }

    public var isDefault: Bool {
        self == EditParameters()
    }

    public var hasToneColorOrStyleEdits: Bool {
        selectedLook != .appleNative
            || abs(styleIntensity - 1.0) > 0.005
            || abs(exposure) > 0.001
            || abs(contrast) > 0.001
            || abs(highlights) > 0.001
            || abs(shadows) > 0.001
            || abs(whites) > 0.001
            || abs(blacks) > 0.001
            || abs(temperatureShift) > 1.0
            || abs(tintShift) > 0.5
            || abs(vibrance) > 0.001
            || abs(saturation) > 0.001
            || abs(hueRotation) > 0.1
            || abs(clarity) > 0.005
            || abs(sharpness - 0.35) > 0.005
            || abs(levelsBlack) > 0.001
            || abs(levelsGamma - 1.0) > 0.005
            || abs(levelsWhite - 1.0) > 0.001
            || curvePoints != CurvePoint.defaultPoints
            || curveRed != CurvePoint.defaultPoints
            || curveGreen != CurvePoint.defaultPoints
            || curveBlue != CurvePoint.defaultPoints
            || abs(hdrHeadroom - 2.5) > 0.01
            || aiColorMatch != nil
            || !maskLayers.isEmpty
            || lensBlur.enabled
            || smartEnhance.enabled
            || mlEnhance.enabled
            || !healingStrokes.isEmpty
    }

    public var hasGeometryOrCropEdits: Bool {
        cropRect != nil
            || ((quarterTurns % 4) + 4) % 4 != 0
            || abs(rotationDegrees) > 0.01
            || abs(perspectiveVertical) > 0.001
            || abs(perspectiveHorizontal) > 0.001
            || abs(lensDistortion) > 0.001
            || abs(lensVignette) > 0.001
            || !lensCorrectionEnabled
    }

    public func applying(_ source: EditParameters, options: EditSyncOptions) -> EditParameters {
        var result = self

        if options.light {
            result.exposure = source.exposure
            result.contrast = source.contrast
            result.highlights = source.highlights
            result.shadows = source.shadows
            result.whites = source.whites
            result.blacks = source.blacks
        }

        if options.color {
            result.temperatureShift = source.temperatureShift
            result.tintShift = source.tintShift
            result.vibrance = source.vibrance
            result.saturation = source.saturation
            result.hueRotation = source.hueRotation
        }

        if options.styleAndLook {
            result.selectedLook = source.selectedLook
            result.aiColorMatchSourceId = source.aiColorMatchSourceId
            result.aiColorMatch = source.aiColorMatch
        }

        if options.levelsAndCurves {
            result.levelsBlack = source.levelsBlack
            result.levelsGamma = source.levelsGamma
            result.levelsWhite = source.levelsWhite
            result.curvePoints = source.curvePoints
            result.curveRed = source.curveRed
            result.curveGreen = source.curveGreen
            result.curveBlue = source.curveBlue
        }

        if options.detailAndHDR {
            result.clarity = source.clarity
            result.sharpness = source.sharpness
            result.hdrHeadroom = source.hdrHeadroom
        }

        if options.geometryAndCrop {
            result.lensCorrectionEnabled = source.lensCorrectionEnabled
            result.lensDistortion = source.lensDistortion
            result.lensVignette = source.lensVignette
            result.perspectiveVertical = source.perspectiveVertical
            result.perspectiveHorizontal = source.perspectiveHorizontal
            result.rotationDegrees = source.rotationDegrees
            result.quarterTurns = source.quarterTurns
            result.cropRect = source.cropRect
            result.cropAspectRatio = source.cropAspectRatio
        }

        if options.aiEdits {
            result.aiDenoiseStrength = source.aiDenoiseStrength
            result.aiInpaintRegions = source.aiInpaintRegions
            result.aiInpaintStrokes = source.aiInpaintStrokes
            result.aiInpaintBrushNormalized = source.aiInpaintBrushNormalized
            result.inpaintTier = source.inpaintTier
            result.inpaintPrompt = source.inpaintPrompt
            result.inpaintSeed = source.inpaintSeed
            result.aiOutpaintPadding = source.aiOutpaintPadding
        }

        return result
    }
}

public struct EditSyncOptions: Codable, Equatable, Sendable {
    public var light: Bool = true
    public var color: Bool = true
    public var styleAndLook: Bool = true
    public var levelsAndCurves: Bool = false
    public var detailAndHDR: Bool = false
    public var geometryAndCrop: Bool = false
    public var aiEdits: Bool = false

    public init(
        light: Bool = true,
        color: Bool = true,
        styleAndLook: Bool = true,
        levelsAndCurves: Bool = false,
        detailAndHDR: Bool = false,
        geometryAndCrop: Bool = false,
        aiEdits: Bool = false
    ) {
        self.light = light
        self.color = color
        self.styleAndLook = styleAndLook
        self.levelsAndCurves = levelsAndCurves
        self.detailAndHDR = detailAndHDR
        self.geometryAndCrop = geometryAndCrop
        self.aiEdits = aiEdits
    }

    public static let defaultLightAndColor = EditSyncOptions()

    public static let all = EditSyncOptions(
        light: true,
        color: true,
        styleAndLook: true,
        levelsAndCurves: true,
        detailAndHDR: true,
        geometryAndCrop: true,
        aiEdits: true
    )

    public var hasAnySelection: Bool {
        light || color || styleAndLook || levelsAndCurves || detailAndHDR || geometryAndCrop || aiEdits
    }

    public var isAllSelected: Bool {
        light && color && styleAndLook && levelsAndCurves && detailAndHDR && geometryAndCrop && aiEdits
    }
}

/// Mean and covariance of perceptual (gamma-encoded) RGB, measured at a small proxy size.
public struct ColorMatchStats: Codable, Equatable, Sendable {
    public var mean: [Double]        // [R, G, B]
    public var covariance: [Double]  // 3x3 row-major
    public var sampleCount: Int

    public init(mean: [Double], covariance: [Double], sampleCount: Int) {
        self.mean = mean
        self.covariance = covariance
        self.sampleCount = sampleCount
    }

    public var isValid: Bool {
        mean.count == 3 && covariance.count == 9 && sampleCount > 0
            && mean.allSatisfy(\.isFinite) && covariance.allSatisfy(\.isFinite)
    }
}

public struct ColorMatchSettings: Codable, Equatable, Sendable {
    public var referencePhotoID: UUID
    public var referenceName: String
    public var target: ColorMatchStats
    public var strength: Double          // 0.0 ... 1.0
    public var preserveLuminance: Bool

    public init(
        referencePhotoID: UUID,
        referenceName: String,
        target: ColorMatchStats,
        strength: Double = 0.8,
        preserveLuminance: Bool = false
    ) {
        self.referencePhotoID = referencePhotoID
        self.referenceName = referenceName
        self.target = target
        self.strength = max(0, min(1, strength))
        self.preserveLuminance = preserveLuminance
    }
}

public struct PhotoAsset: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var relativePath: String
    public var fileName: String
    public var captureDate: Date
    public var importDate: Date
    public var rating: Int
    public var cameraModel: String?
    public var lensModel: String?
    public var iso: Int?
    public var shutterSpeed: String?
    public var aperture: Double?
    public var focalLength: Double?
    public var width: Int
    public var height: Int
    public var edits: EditParameters
    public var caption: String = ""
    public var isTrashed: Bool = false
    public var trashedAt: Date? = nil
    /// Non-nil when imported in "Link Only (No Copy)" mode; points to the original file on disk.
    public var linkedSourcePath: String? = nil

    public var isLinked: Bool {
        guard let p = linkedSourcePath else { return false }
        return !p.isEmpty
    }

    public var linkedSourceFolderURL: URL? {
        guard let p = linkedSourcePath, !p.isEmpty else { return nil }
        return URL(fileURLWithPath: p).deletingLastPathComponent()
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case relativePath
        case fileName
        case captureDate
        case importDate
        case rating
        case cameraModel
        case lensModel
        case iso
        case shutterSpeed
        case aperture
        case focalLength
        case width
        case height
        case edits
        case caption
        case isTrashed
        case trashedAt
        case linkedSourcePath
    }

    public init(
        id: UUID = UUID(),
        relativePath: String,
        fileName: String,
        captureDate: Date,
        importDate: Date = Date(),
        rating: Int = 0,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        iso: Int? = nil,
        shutterSpeed: String? = nil,
        aperture: Double? = nil,
        focalLength: Double? = nil,
        width: Int = 0,
        height: Int = 0,
        edits: EditParameters = EditParameters(),
        caption: String = "",
        isTrashed: Bool = false,
        trashedAt: Date? = nil,
        linkedSourcePath: String? = nil
    ) {
        self.id = id
        self.relativePath = relativePath
        self.fileName = fileName
        self.captureDate = captureDate
        self.importDate = importDate
        self.rating = min(5, max(0, rating))
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.iso = iso
        self.shutterSpeed = shutterSpeed
        self.aperture = aperture
        self.focalLength = focalLength
        self.width = width
        self.height = height
        self.edits = edits
        self.caption = caption
        self.isTrashed = isTrashed
        self.trashedAt = trashedAt
        self.linkedSourcePath = linkedSourcePath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.relativePath = try c.decode(String.self, forKey: .relativePath)
        self.fileName = try c.decode(String.self, forKey: .fileName)
        self.captureDate = try c.decode(Date.self, forKey: .captureDate)
        self.importDate = try c.decode(Date.self, forKey: .importDate)
        self.rating = min(5, max(0, try c.decode(Int.self, forKey: .rating)))
        self.cameraModel = try c.decodeIfPresent(String.self, forKey: .cameraModel)
        self.lensModel = try c.decodeIfPresent(String.self, forKey: .lensModel)
        self.iso = try c.decodeIfPresent(Int.self, forKey: .iso)
        self.shutterSpeed = try c.decodeIfPresent(String.self, forKey: .shutterSpeed)
        self.aperture = try c.decodeIfPresent(Double.self, forKey: .aperture)
        self.focalLength = try c.decodeIfPresent(Double.self, forKey: .focalLength)
        self.width = try c.decode(Int.self, forKey: .width)
        self.height = try c.decode(Int.self, forKey: .height)
        self.edits = try c.decode(EditParameters.self, forKey: .edits)
        self.caption = try c.decodeIfPresent(String.self, forKey: .caption) ?? ""
        self.isTrashed = try c.decodeIfPresent(Bool.self, forKey: .isTrashed) ?? false
        self.trashedAt = try c.decodeIfPresent(Date.self, forKey: .trashedAt)
        self.linkedSourcePath = try c.decodeIfPresent(String.self, forKey: .linkedSourcePath)
    }
}

public enum ExportFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case hdrJPEG = "HDR JPEG (Gain Map)"
    case sdrJPEG = "SDR JPEG"
    case png8 = "PNG (8-bit)"
    case tiff16 = "TIFF (16-bit)"
    case png16 = "PNG (16-bit)"

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .hdrJPEG, .sdrJPEG: return "jpg"
        case .png8, .png16: return "png"
        case .tiff16: return "tiff"
        }
    }

    public var supportsQualitySlider: Bool {
        self == .hdrJPEG || self == .sdrJPEG
    }
}

public enum ExportSizePreset: Hashable, Identifiable, Sendable {
    case large
    case medium
    case small
    case custom(Int)

    public var id: String {
        switch self {
        case .large: return "large"
        case .medium: return "medium"
        case .small: return "small"
        case .custom(let px): return "custom_\(px)"
        }
    }

    public var label: String {
        switch self {
        case .large: return "大圖 (原尺寸)"
        case .medium: return "中圖 (長邊 4096px)"
        case .small: return "小圖 (長邊 2048px)"
        case .custom(let px): return "自訂 (長邊 \(px)px)"
        }
    }

    public var maxLongEdge: Int? {
        switch self {
        case .large: return nil
        case .medium: return 4096
        case .small: return 2048
        case .custom(let px): return max(256, px)
        }
    }
}

public enum SuperResScale: Int, Codable, CaseIterable, Identifiable, Sendable {
    case none = 1
    case x2 = 2
    case x4 = 4

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .none: return "1x (原尺寸)"
        case .x2: return "2x 超解析度"
        case .x4: return "4x 超解析度"
        }
    }
}

public struct ExportOptions: Sendable {
    public var format: ExportFormat = .hdrJPEG
    public var sizePreset: ExportSizePreset = .large
    public var jpegQuality: Double = 0.92
    public var superResScale: SuperResScale = .none
    public var destinationDirectory: URL

    public init(
        format: ExportFormat = .hdrJPEG,
        sizePreset: ExportSizePreset = .large,
        jpegQuality: Double = 0.92,
        superResScale: SuperResScale = .none,
        destinationDirectory: URL
    ) {
        self.format = format
        self.sizePreset = sizePreset
        self.jpegQuality = min(1.0, max(0.1, jpegQuality))
        self.superResScale = superResScale
        self.destinationDirectory = destinationDirectory
    }
}
