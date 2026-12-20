import CoreImage
import Foundation
import ImageIO
import Metal
import VividStudioCore

@main
struct VerifyMain {
    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            print("   FAILED: \(message)")
            exit(1)
        }
    }

    /// Deterministic pseudo-random RGBA samples around a given mean with channel correlation.
    static func syntheticRGBA(count: Int, mean: [Float], spread: [Float], seed: UInt64) -> [Float] {
        var state = seed
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float((state >> 33) % 10_000) / 10_000.0 - 0.5
        }
        var out = [Float]()
        out.reserveCapacity(count * 4)
        for _ in 0..<count {
            let shared = next()
            for c in 0..<3 {
                out.append(mean[c] + spread[c] * (0.7 * shared + 0.3 * next()))
            }
            out.append(1)
        }
        return out
    }

    static func verifyColorMatch(tempRoot: URL) async throws {
        // a) Pure math: MKL maps source mean/covariance onto target (no GPU required)
        let srcRGBA = syntheticRGBA(count: 4096, mean: [0.35, 0.45, 0.60], spread: [0.20, 0.25, 0.30], seed: 1)
        let tgtRGBA = syntheticRGBA(count: 4096, mean: [0.62, 0.48, 0.30], spread: [0.30, 0.18, 0.12], seed: 2)
        guard let src = ColorMatchEngine.stats(fromRGBA: srcRGBA),
              let tgt = ColorMatchEngine.stats(fromRGBA: tgtRGBA) else {
            check(false, "Could not compute color stats")
            return
        }

        let full = ColorMatchEngine.transform(source: src, target: tgt, strength: 1.0, preserveLuminance: false)
        var mapped = [Float]()
        mapped.reserveCapacity(srcRGBA.count)
        for i in 0..<(srcRGBA.count / 4) {
            let out = full.apply([Double(srcRGBA[i * 4]), Double(srcRGBA[i * 4 + 1]), Double(srcRGBA[i * 4 + 2])])
            mapped.append(contentsOf: out.map(Float.init))
            mapped.append(1)
        }
        guard let mappedStats = ColorMatchEngine.stats(fromRGBA: mapped) else {
            check(false, "Could not compute mapped stats")
            return
        }
        let meanErr = zip(mappedStats.mean, tgt.mean).map { abs($0 - $1) }.max() ?? 1
        let covErr = zip(mappedStats.covariance, tgt.covariance).map { abs($0 - $1) }.max() ?? 1
        print(String(format: "   MKL mean error=%.5f, covariance error=%.6f", meanErr, covErr))
        check(meanErr < 0.01, "Matched mean should equal target mean (err \(meanErr))")
        check(covErr < 0.002, "Matched covariance should equal target covariance (err \(covErr))")

        let none = ColorMatchEngine.transform(source: src, target: tgt, strength: 0.0, preserveLuminance: false)
        check(none == .identity, "Zero strength must be identity")

        let selfMatch = ColorMatchEngine.transform(source: src, target: src, strength: 1.0, preserveLuminance: false)
        let selfErr = zip(selfMatch.matrix, ColorMatchEngine.AffineTransform.identity.matrix).map { abs($0 - $1) }.max() ?? 1
        check(selfErr < 1e-4, "Self-match should be ~identity (err \(selfErr))")

        let lumaKeep = ColorMatchEngine.transform(source: src, target: tgt, strength: 1.0, preserveLuminance: true)
        let probe: [Double] = [0.3, 0.5, 0.7]
        let probeOut = lumaKeep.apply(probe)
        let luma: ([Double]) -> Double = { 0.2126 * $0[0] + 0.7152 * $0[1] + 0.0722 * $0[2] }
        check(abs(luma(probe) - luma(probeOut)) < 1e-6, "Preserve-luminance must keep BT.709 luma")
        print("   MKL math OK (exact stats transfer, identity, luminance preservation)")

        // b) Edits backward compatibility: pre-v0.5 JSON without aiColorMatch must still decode
        var legacyJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(EditParameters())) as! [String: Any]
        legacyJSON.removeValue(forKey: "aiColorMatch")
        let legacy = try JSONDecoder().decode(EditParameters.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        check(legacy.aiColorMatch == nil, "Legacy edits should decode with aiColorMatch == nil")

        var matchEdits = EditParameters()
        let refID = UUID()
        matchEdits.aiColorMatch = ColorMatchSettings(referencePhotoID: refID, referenceName: "REF.CR3", target: tgt, strength: 0.75)
        matchEdits.aiColorMatchSourceId = refID
        let roundTrip = try JSONDecoder().decode(EditParameters.self, from: JSONEncoder().encode(matchEdits))
        check(roundTrip == matchEdits, "ColorMatchSettings must round-trip through JSON")
        print("   Codable backward compatibility OK")

        // c) GPU render: a cool photo matched to a warm reference must get warmer
        guard ImagePipeline.shared.metalDevice != nil else {
            print("   (No Metal device: skipping GPU color match render check)")
            return
        }
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        func writeGradient(_ name: String, _ a: CIColor, _ b: CIColor) throws -> URL {
            let url = tempRoot.appendingPathComponent(name)
            let gradient = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0),
                "inputPoint1": CIVector(x: 640, y: 480),
                "inputColor0": a,
                "inputColor1": b
            ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))
            try ImagePipeline.shared.context.writePNGRepresentation(of: gradient, to: url, format: .RGBA16, colorSpace: cs, options: [:])
            return url
        }
        let coolURL = try writeGradient("cool.png", CIColor(red: 0.05, green: 0.12, blue: 0.30), CIColor(red: 0.35, green: 0.55, blue: 0.85))
        let warmURL = try writeGradient("warm.png", CIColor(red: 0.30, green: 0.12, blue: 0.04), CIColor(red: 0.90, green: 0.65, blue: 0.35))

        guard let target = ImagePipeline.shared.measureColorMatchTarget(from: warmURL, edits: EditParameters()),
              let before = ImagePipeline.shared.measureColorMatchTarget(from: coolURL, edits: EditParameters()) else {
            check(false, "Failed to measure reference / source photos")
            return
        }
        var gpuEdits = EditParameters()
        gpuEdits.aiColorMatch = ColorMatchSettings(referencePhotoID: UUID(), referenceName: "warm.png", target: target, strength: 1.0)
        guard let after = ImagePipeline.shared.measureColorMatchTarget(from: coolURL, edits: gpuEdits) else {
            check(false, "Failed to measure matched render")
            return
        }
        let warmthBefore = before.mean[0] - before.mean[2]
        let warmthAfter = after.mean[0] - after.mean[2]
        let warmthTarget = target.mean[0] - target.mean[2]
        print(String(format: "   R-B warmth: before=%.3f after=%.3f reference=%.3f", warmthBefore, warmthAfter, warmthTarget))
        check(warmthAfter > warmthBefore + 0.2, "Matched render should be noticeably warmer")
        check(abs(warmthAfter - warmthTarget) < 0.08, "Matched render warmth should approach the reference")

        let matchedExport = PhotoAsset(relativePath: "cool.png", fileName: "cool.png", captureDate: Date(), width: 640, height: 480, edits: gpuEdits)
        let exported = try ImagePipeline.shared.export(
            asset: matchedExport,
            sourceURL: coolURL,
            options: ExportOptions(format: .hdrJPEG, sizePreset: .large, destinationDirectory: tempRoot)
        )
        check(FileManager.default.fileExists(atPath: exported.path), "Color-matched HDR export missing")
        print("   GPU color match render & HDR export OK")
    }

    static func main() async throws {
        if let idx = CommandLine.arguments.firstIndex(of: "--diagnose-color") {
            let imgPath = (idx + 1 < CommandLine.arguments.count)
                ? CommandLine.arguments[idx + 1]
                : "/Users/hsucw/.gemini/antigravity/brain/c4804972-44ef-40b7-a768-6f99441a8373/.user_uploaded/media_1797347216858_6495adb9.jpg"
            try await runColorSeamDiagnostic(imagePath: imgPath)
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--benchmark-50-desktop") {
            let count = (idx + 1 < CommandLine.arguments.count) ? (Int(CommandLine.arguments[idx + 1]) ?? 50) : 50
            try await runDesktop50PhotoBenchmark(targetCount: count)
            return
        }
        print("1. Testing CatalogStore...")
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("VividStudioVerify_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let catalog = try CatalogStore(libraryRoot: tempRoot)
        var edits = EditParameters()
        edits.exposure = 1.25
        edits.contrast = 0.2
        edits.perspectiveVertical = 0.15

        let asset = PhotoAsset(
            relativePath: "2026/2026-12-10/IMG_0001.CR3",
            fileName: "IMG_0001.CR3",
            captureDate: Date(timeIntervalSince1970: 1_765_368_000),
            rating: 4,
            cameraModel: "Canon EOS R5",
            lensModel: "RF24-70mm F2.8 L IS USM",
            iso: 400,
            shutterSpeed: "1/500s",
            aperture: 2.8,
            focalLength: 50.0,
            width: 8192,
            height: 5464,
            edits: edits
        )

        try await catalog.upsertPhoto(asset)
        try await catalog.updateRating(id: asset.id, rating: 5)
        let loaded = try await catalog.loadAllPhotos()
        assert(loaded.count == 1, "Expected 1 photo")
        assert(loaded[0].rating == 5, "Expected rating 5")
        assert(loaded[0].edits.exposure == 1.25, "Expected exposure 1.25")
        print("   CatalogStore OK")

        print("2. Testing ImagePipeline (HDR Gain Map JPEG, SDR JPEG, PNG, 16-bit TIFF)...")
        print("   Metal device: \(String(describing: ImagePipeline.shared.metalDevice?.name))")
        let sourceURL = tempRoot.appendingPathComponent("test_source.png")
        let ciInput = CIImage(color: CIColor(red: 1.8, green: 0.9, blue: 0.4, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        do {
            try ImagePipeline.shared.context.writePNGRepresentation(
                of: ciInput,
                to: sourceURL,
                format: .RGBA16,
                colorSpace: cs,
                options: [:]
            )
            print("   Created test_source.png")
        } catch {
            print("   FAILED creating test_source.png: \(error)")
            exit(1)
        }

        var exportEdits = EditParameters()
        exportEdits.exposure = 0.2
        exportEdits.rotationDegrees = 1.5
        exportEdits.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
        let exportAsset = PhotoAsset(
            relativePath: "test_source.tiff",
            fileName: "test_source.tiff",
            captureDate: Date(),
            width: 640,
            height: 480,
            edits: exportEdits
        )

        let hdrURL = try ImagePipeline.shared.export(
            asset: exportAsset,
            sourceURL: sourceURL,
            options: ExportOptions(format: .hdrJPEG, sizePreset: .small, jpegQuality: 0.9, destinationDirectory: tempRoot)
        )
        let cgSource = CGImageSourceCreateWithURL(hdrURL as CFURL, nil)!
        let aux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(cgSource, 0, kCGImageAuxiliaryDataTypeHDRGainMap)
            ?? CGImageSourceCopyAuxiliaryDataInfoAtIndex(cgSource, 0, kCGImageAuxiliaryDataTypeISOGainMap)
        assert(aux != nil, "HDR Gain Map auxiliary data missing!")
        print("   HDR Gain Map JPEG OK (\(hdrURL.lastPathComponent))")

        let sdrURL = try ImagePipeline.shared.export(
            asset: exportAsset,
            sourceURL: sourceURL,
            options: ExportOptions(format: .sdrJPEG, sizePreset: .small, jpegQuality: 0.85, destinationDirectory: tempRoot)
        )
        assert(FileManager.default.fileExists(atPath: sdrURL.path))
        print("   SDR JPEG OK")

        let pngURL = try ImagePipeline.shared.export(
            asset: exportAsset,
            sourceURL: sourceURL,
            options: ExportOptions(format: .png8, sizePreset: .large, destinationDirectory: tempRoot)
        )
        assert(FileManager.default.fileExists(atPath: pngURL.path))
        print("   PNG 8-bit OK")

        let tiffURL = try ImagePipeline.shared.export(
            asset: exportAsset,
            sourceURL: sourceURL,
            options: ExportOptions(format: .tiff16, sizePreset: .large, destinationDirectory: tempRoot)
        )
        assert(FileManager.default.fileExists(atPath: tiffURL.path))
        print("   TIFF 16-bit OK")

        print("3. Testing PhotoImporter duplicate detection...")
        let cardDir = tempRoot.appendingPathComponent("MockCard", isDirectory: true)
        let libDir = tempRoot.appendingPathComponent("MockLibrary", isDirectory: true)
        try FileManager.default.createDirectory(at: cardDir, withIntermediateDirectories: true)
        let sampleFile = cardDir.appendingPathComponent("IMG_9999.png")
        try FileManager.default.copyItem(at: pngURL, to: sampleFile)

        let firstScan = PhotoImporter.scanImportCandidates(from: cardDir, libraryRoot: libDir)
        assert(firstScan.count == 1 && !firstScan[0].alreadyExists && firstScan[0].isSelected)

        let mockCatalog = try CatalogStore(libraryRoot: libDir)
        final class StreamCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            func increment() { lock.lock(); _count += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
        }
        let streamedBox = StreamCounter()
        let imported = try await PhotoImporter.importCandidates(
            firstScan,
            into: mockCatalog,
            autoApplyAppleStyle: true,
            onPhotoImported: { _ in
                streamedBox.increment()
            }
        )
        check(imported.count == 1 && streamedBox.count == 1 && imported[0].edits.selectedLook == .appleNative,
              "Streaming import must fire onPhotoImported once and apply Apple style")

        let secondScan = PhotoImporter.scanImportCandidates(from: cardDir, libraryRoot: libDir)
        assert(secondScan.count == 1 && secondScan[0].alreadyExists && !secondScan[0].isSelected)
        print("   Duplicate detection OK (auto-unselected existing file)")

        print("4. Testing Auto Tone, RGB Histogram, Master Looks & RGB Curve LUT...")
        let autoEdits = ImagePipeline.shared.computeAutoTone(from: pngURL, baseEdits: EditParameters())
        let hist = ImagePipeline.shared.computeHistogram(from: pngURL, edits: autoEdits)
        assert(hist.red.count == 64 && hist.green.count == 64 && hist.blue.count == 64, "Expected 64 RGB histogram bins")
        let leftHalf = hist.green[0..<32].reduce(0, +)
        let rightHalf = hist.green[32..<64].reduce(0, +)
        print("   Histogram green leftHalf=\(leftHalf), rightHalf=\(rightHalf)")

        for look in MasterLook.allCases {
            let lookEdits = ImagePipeline.shared.applyMasterLook(look, to: EditParameters())
            let lookImg = ImagePipeline.shared.renderPreviewNSImage(from: pngURL, edits: lookEdits, maxLongEdge: 320, hdrPreview: false)
            assert(lookImg != nil, "Look \(look.rawValue) failed to render")
        }

        var curveEdits = ImagePipeline.shared.applyMasterLook(.leicaClassic, to: EditParameters())
        curveEdits.levelsBlack = 0.05
        curveEdits.levelsGamma = 1.1
        curveEdits.curveRed = [
            CurvePoint(x: 0.0, y: 0.0),
            CurvePoint(x: 0.25, y: 0.22),
            CurvePoint(x: 0.5, y: 0.53),
            CurvePoint(x: 0.75, y: 0.80),
            CurvePoint(x: 1.0, y: 1.0)
        ]
        let rendered = ImagePipeline.shared.renderPreviewNSImage(from: pngURL, edits: curveEdits, maxLongEdge: 640)
        assert(rendered != nil, "Expected rendered preview image")
        print("   Auto Tone, RGB Histogram, Master Looks & RGB Curve LUT OK")

        print("5. Testing Real AI Inpainting, Denoise & Outpainting...")
        var aiEdits = EditParameters()
        aiEdits.aiDenoiseStrength = 0.6
        aiEdits.aiInpaintRegions = [NormalizedRect(x: 0.3, y: 0.3, width: 0.2, height: 0.2)]
        aiEdits.aiInpaintStrokes = [[[0.1, 0.1], [0.2, 0.2]]]
        aiEdits.aiOutpaintPadding = 0.12
        let aiImg = ImagePipeline.shared.renderPreviewNSImage(from: pngURL, edits: aiEdits, maxLongEdge: 640, hdrPreview: false)
        assert(aiImg != nil && aiImg!.size.width > 0, "Expected AI-processed image")
        print("   Real AI Inpainting, Denoise & Outpainting OK")

        print("6. Testing Persistent Branching History Graph...")
        let rootNode = HistoryNode(photoID: asset.id, parentID: nil, label: "原圖", edits: EditParameters())
        var branchAEdits = EditParameters(); branchAEdits.exposure = 0.5
        let branchANode = HistoryNode(photoID: asset.id, parentID: rootNode.id, label: "曝光 +0.5", edits: branchAEdits)
        var branchBEdits = EditParameters(); branchBEdits.exposure = -0.3
        let branchBNode = HistoryNode(photoID: asset.id, parentID: rootNode.id, label: "曝光 -0.3 (分支)", edits: branchBEdits)

        try await catalog.insertHistoryNode(rootNode)
        try await catalog.insertHistoryNode(branchANode)
        try await catalog.insertHistoryNode(branchBNode)
        try await catalog.updateHistoryState(photoID: asset.id, currentNodeID: branchBNode.id, activeTipNodeID: branchBNode.id)

        // Reopen CatalogStore to confirm persistence after app restart
        let reopenedCatalog = try CatalogStore(libraryRoot: tempRoot)
        let loadedGraph = try await reopenedCatalog.loadHistoryGraph(for: asset.id)
        assert(loadedGraph != nil && loadedGraph!.nodes.count == 3, "Expected 3 persisted history nodes")
        assert(loadedGraph!.currentNodeID == branchBNode.id && loadedGraph!.activeTipNodeID == branchBNode.id)
        print("   Persistent Branching History Graph OK")

        print("7. Testing Managed Metadata Sidecars & Orphaned Artifact Cleanup...")
        let metaDir = await reopenedCatalog.metadataDirectory
        let thumbsDir = await reopenedCatalog.thumbnailsDirectory
        let proxiesDir = await reopenedCatalog.proxiesDirectory
        let tempDir = await reopenedCatalog.tempDirectory

        let validSidecar = metaDir.appendingPathComponent("\(asset.id.uuidString).json")
        assert(FileManager.default.fileExists(atPath: validSidecar.path), "Expected metadata sidecar for valid asset")

        let validThumb = thumbsDir.appendingPathComponent("\(asset.id.uuidString).jpg")
        try Data("valid-thumb".utf8).write(to: validThumb)

        let orphanID = UUID()
        let orphanThumb = thumbsDir.appendingPathComponent("\(orphanID.uuidString).jpg")
        let orphanProxy = proxiesDir.appendingPathComponent("\(orphanID.uuidString)_2560.jpg")
        let orphanMeta = metaDir.appendingPathComponent("\(orphanID.uuidString).json")
        let staleTemp = tempDir.appendingPathComponent("stale_render.tmp")
        try Data("orphan-thumb".utf8).write(to: orphanThumb)
        try Data("orphan-proxy".utf8).write(to: orphanProxy)
        try Data("orphan-meta".utf8).write(to: orphanMeta)
        try Data("stale-temp".utf8).write(to: staleTemp)

        let cleanupReport = await LibraryMaintenance.cleanupOrphanedArtifacts(in: reopenedCatalog)
        assert(cleanupReport.removedFiles == 4, "Expected 4 orphaned/temp files removed, got \(cleanupReport.removedFiles)")
        assert(cleanupReport.reclaimedBytes > 0, "Expected positive reclaimedBytes")
        assert(!FileManager.default.fileExists(atPath: orphanThumb.path), "Orphan thumb should be removed")
        assert(!FileManager.default.fileExists(atPath: orphanProxy.path), "Orphan proxy should be removed")
        assert(!FileManager.default.fileExists(atPath: orphanMeta.path), "Orphan metadata should be removed")
        assert(!FileManager.default.fileExists(atPath: staleTemp.path), "Stale temp should be removed")
        assert(FileManager.default.fileExists(atPath: validSidecar.path), "Valid sidecar must be preserved")
        assert(FileManager.default.fileExists(atPath: validThumb.path), "Valid thumb must be preserved")
        print("   Managed Metadata Sidecars & Orphan Cleanup OK (removed=\(cleanupReport.removedFiles), reclaimed=\(cleanupReport.reclaimedBytes)B)")

        print("8. Testing Reference Color Match (MKL transfer)...")
        try await verifyColorMatch(tempRoot: tempRoot)

        print("9. Testing Highlights/Shadows Direction, SDR/HDR Histogram & AdaptiveStyleEngine...")
        try verifyHighlightsShadowsHistogramAndAdaptiveStyle(tempRoot: tempRoot)

        print("10. Testing Fast Two-Tier Duplicate Detection (Metadata + Perceptual Thumbnail dHash)...")
        try await verifyFastDuplicateDetection(tempRoot: tempRoot)

        print("11. Testing GPU Render Timing & Fast Interactive Pipeline...")
        try verifyFastGPURenderPipeline(tempRoot: tempRoot)

        print("12. Testing HDR Preservation Under Styles, Dynamic AI 建議 & Import Default...")
        try await verifyHDRStylesDynamicAIAndImportDefault(tempRoot: tempRoot)

        print("13. Testing LR/PS ToneCurveSpline (PCHIP) & Intra-Batch / Library Deduplication...")
        try await verifyToneCurveSplineAndDeduplication(tempRoot: tempRoot)

        print("14. Testing Black & White Monochrome/HDR Style & AppLanguage Localization...")
        try await verifyBlackAndWhiteAndLocalization(tempRoot: tempRoot)

        print("15. Testing Edit Categories, Rotation Auto-Scale Crop & AutoGeometryEngine...")
        try verifyEditCategoriesRotationCropAndAutoGeometry(tempRoot: tempRoot)

        print("16. Testing LensProfileEngine Radial Distortion & Caption Persistence/Export...")
        try await verifyLensProfileDistortionAndCaptionExport(tempRoot: tempRoot)

        print("17. Testing Hue Rotation, HDR Preservation & EditParameters Backward Compatibility...")
        try verifyHueRotationAndBackwardCompat(tempRoot: tempRoot)

        print("18. Testing v0.6.0 Selective Batch Sync & Fast O(1) Hash-Map Import...")
        try await verifySelectiveSyncAndFastHashMapImport(tempRoot: tempRoot)

        print("19. Testing Phase 1 Local Mask Rendering, Backward Compatibility & Mask Maintenance...")
        try await verifyPhase1VisionMasksAndMaintenance(tempRoot: tempRoot)

        print("20. Testing Phase 2 Lens Blur, Backward Compatibility & ModelRegistry...")
        try verifyPhase2LensBlurAndModelRegistry(tempRoot: tempRoot)

        print("21. Testing Phase 3 & 4 InpaintTier, SimilarPhotoIndexer & SuperResScale 2x Export...")
        try verifyPhase3And4InpaintSimilarAndSuperRes(tempRoot: tempRoot)

        print("22. Testing Disk Proxy Cache (.r5proxy) & LRU Budget Eviction...")
        try await verifyDiskProxyCacheAndLRUBudget(tempRoot: tempRoot)

        print("23. Testing SDR-Aware Auto Style (SDR vs HDR Highlight Protection)...")
        try verifySDRAwareAutoStyle(tempRoot: tempRoot)

        print("24. Testing CR3 Default Import Filter & VicPreferenceLearner...")
        try verifyCR3ImportFilterAndVicLearner(tempRoot: tempRoot)

        print("25. Testing PhotoAsset Trash Backward-Compat & CatalogStore Trash Lifecycle...")
        try await verifyTrashLifecycleAndBackwardCompat(tempRoot: tempRoot)

        print("26. Testing SAM 2.1 MaskKind.samObject Codable & ModelRegistry Sub-Packages...")
        try verifySAM2ObjectMaskAndRegistry()

        print("27. Testing Idempotent Auto Light & 強化/現實 Style Tuning...")
        try verifyIdempotentAutoToneAndStyleTuning(tempRoot: tempRoot)

        print("28. Testing Disk <-> Catalog Reconciliation (Partial Import Sync)...")
        try await verifyDiskCatalogReconciliation(tempRoot: tempRoot, sampleImageURL: pngURL)

        print("29. Testing CR3 Highlight Defringe (Purple Fringe & Magenta Clipping Suppression)...")
        verifyHighlightDefringe()

        print("30. Testing Smart Enhance (Presets, Codable Compat, Stage B DAG & MPSImageGuidedFilter)...")
        verifySmartEnhance()

        print("31. Testing ML Enhance (Codable Compat, Photometric Auto-Rec & 3-Stage ISP DAG)...")
        verifyMLEnhance()

        print("32. Testing Non-Destructive Healing Brush (Clone, Freq-Sep Heal & Codable)...")
        try await verifyHealingBrushAndMetalKernels()

        print("33. Testing Real End-to-End AI Healing Performance (FLUX.2, Cache Hit, Upscaler & LaMa)...")
        try await verifyAIHealingPerformanceBenchmarks()

        print("34. Testing Link-Only Import (No Copy) & Portable Mini Library (photos.vs)...")
        try await verifyLinkedImportAndMiniLibrary(tempRoot: tempRoot, sampleImageURL: pngURL)

        print("ALL VERIFICATION CHECKS PASSED!")
    }

    static func verifyDiskCatalogReconciliation(tempRoot: URL, sampleImageURL: URL) async throws {
        let root = tempRoot.appendingPathComponent("ReconcileLib", isDirectory: true)
        let dayFolder = root.appendingPathComponent("2026/2026-12-12", isDirectory: true)
        try FileManager.default.createDirectory(at: dayFolder, withIntermediateDirectories: true)

        let catalog = try CatalogStore(libraryRoot: root)
        let orphanDiskPhoto = dayFolder.appendingPathComponent("IMG_PARTIAL.png")
        try FileManager.default.copyItem(at: sampleImageURL, to: orphanDiskPhoto)

        let report1 = await LibraryMaintenance.reconcileLibraryWithDisk(in: catalog)
        check(report1.addedFromDisk == 1 && report1.removedMissingFromDisk == 0 && report1.diskFileCount == 1,
              "Expected 1 untracked disk photo synced to catalog, got added=\(report1.addedFromDisk)")
        let loaded = try await catalog.loadAllPhotos()
        check(loaded.count == 1 && loaded[0].fileName == "IMG_PARTIAL.png", "Catalog must contain IMG_PARTIAL.png after reconciliation")

        try FileManager.default.removeItem(at: orphanDiskPhoto)
        let report2 = await LibraryMaintenance.reconcileLibraryWithDisk(in: catalog)
        check(report2.removedMissingFromDisk == 1 && report2.diskFileCount == 0,
              "Expected stale missing row pruned from catalog, got removed=\(report2.removedMissingFromDisk)")
        let afterPrune = try await catalog.loadAllPhotos()
        check(afterPrune.isEmpty, "Catalog must be empty after missing file pruned")
        print("   Disk <-> Catalog reconciliation OK (addedFromDisk=1, removedMissingFromDisk=1)")
    }

    static func measureMeanLuma(url: URL, edits: EditParameters) -> Double {
        guard let ci = ImagePipeline.shared.renderCIImage(from: url, edits: edits, maxLongEdge: 256, hdrEnabled: true) else {
            check(false, "renderCIImage returned nil")
            return 0
        }
        let extent = ci.extent.integral
        let w = Int(extent.width)
        let h = Int(extent.height)
        let pixelCount = w * h
        var buf = [Float](repeating: 0, count: pixelCount * 4)
        ImagePipeline.shared.context.render(
            ci,
            toBitmap: &buf,
            rowBytes: w * 4 * MemoryLayout<Float>.size,
            bounds: extent,
            format: .RGBAf,
            colorSpace: nil
        )
        func linToSRGB(_ v: Double) -> Double {
            if v <= 0 { return 0 }
            if v <= 0.0031308 { return v * 12.92 }
            return 1.055 * pow(v, 1.0 / 2.4) - 0.055
        }
        var sum = 0.0
        for i in 0..<pixelCount {
            let b = i * 4
            let r = linToSRGB(Double(max(0, buf[b])))
            let g = linToSRGB(Double(max(0, buf[b + 1])))
            let bl = linToSRGB(Double(max(0, buf[b + 2])))
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * bl
        }
        return sum / Double(max(1, pixelCount))
    }

    static func verifyHighlightsShadowsHistogramAndAdaptiveStyle(tempRoot: URL) throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let rampURL = tempRoot.appendingPathComponent("tone_ramp.jpg")
        let ramp = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 256, y: 0),
            "inputColor0": CIColor(red: 0.06, green: 0.06, blue: 0.06),
            "inputColor1": CIColor(red: 0.94, green: 0.94, blue: 0.94)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 128))
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: ramp,
            to: rampURL,
            colorSpace: cs,
            options: [:]
        )

        // 9a. Highlights & Shadows direction
        // Highlights: < 0 (LEFT) = brighter, > 0 (RIGHT) = darker
        // Shadows:    < 0 (LEFT) = brighter, > 0 (RIGHT) = darker
        let baseLuma = measureMeanLuma(url: rampURL, edits: EditParameters())

        var hLeft = EditParameters(); hLeft.highlights = -0.6
        var hRight = EditParameters(); hRight.highlights = 0.6
        let hLeftLuma = measureMeanLuma(url: rampURL, edits: hLeft)
        let hRightLuma = measureMeanLuma(url: rampURL, edits: hRight)
        print(String(format: "   Highlights luma: left(-0.6)=%.4f, base(0)=%.4f, right(+0.6)=%.4f", hLeftLuma, baseLuma, hRightLuma))
        check(hLeftLuma > baseLuma + 0.01, "Negative highlights (left) must be brighter than 0")
        check(hRightLuma < baseLuma - 0.01, "Positive highlights (right) must be darker than 0")

        var sLeft = EditParameters(); sLeft.shadows = -0.6
        var sRight = EditParameters(); sRight.shadows = 0.6
        let sLeftLuma = measureMeanLuma(url: rampURL, edits: sLeft)
        let sRightLuma = measureMeanLuma(url: rampURL, edits: sRight)
        print(String(format: "   Shadows luma:    left(-0.6)=%.4f, base(0)=%.4f, right(+0.6)=%.4f", sLeftLuma, baseLuma, sRightLuma))
        check(sLeftLuma > baseLuma + 0.01, "Negative shadows (left) must be brighter than 0")
        check(sRightLuma < baseLuma - 0.005, "Positive shadows (right) must be darker than 0")

        // 9b. SDR vs HDR Histogram metadata
        let sdrHist = ImagePipeline.shared.computeHistogram(from: rampURL, edits: EditParameters())
        check(sdrHist.red.count == 64 && sdrHist.sdrCutoffBin == 48, "Expected 64 bins with sdrCutoffBin == 48")
        check(abs(sdrHist.sdrFraction - 0.75) < 0.001, "Expected sdrFraction == 0.75")
        check(!sdrHist.hasHDRContent, "Pure SDR JPEG at 0 EV should have hasHDRContent == false")

        var hdrBoostEdits = EditParameters(); hdrBoostEdits.exposure = 1.6
        let hdrHist = ImagePipeline.shared.computeHistogram(from: rampURL, edits: hdrBoostEdits)
        let hdrZoneSum = hdrHist.green[hdrHist.sdrCutoffBin..<64].reduce(0, +)
        print(String(format: "   Histogram HDR: hasHDR=%@, peak=+%.2f EV, hdrZoneSum=%.3f", String(hdrHist.hasHDRContent), hdrHist.peakHeadroomStops, hdrZoneSum))
        check(hdrHist.hasHDRContent, "Exposure-boosted image should report hasHDRContent == true")
        check(hdrHist.peakHeadroomStops > 0.5, "Expected peakHeadroomStops > 0.5 EV")
        check(hdrZoneSum > 0.05, "Expected non-zero pixel distribution in HDR bins 48..<64")

        // 9c. AdaptiveStyleEngine: SDR JPG vs linear RAW
        let jpgRec = ImagePipeline.shared.recommendAIStyleBaseline(from: rampURL)
        check(jpgRec.stats.sourceKind == .developedSDR, "JPG should be detected as .developedSDR")
        let (jpgVicEdits, jpgSummary) = ImagePipeline.shared.applyAdaptiveMasterLook(
            .vicStyle,
            from: rampURL,
            metadata: nil,
            currentEdits: EditParameters()
        )
        print(String(format: "   Adaptive Vic on JPG: exp=%+.2f, hi=%+.2f, sh=%+.2f | %@", jpgVicEdits.exposure, jpgVicEdits.highlights, jpgVicEdits.shadows, jpgSummary))
        check(!jpgSummary.isEmpty, "Adaptive look summary should be non-empty")
        check(jpgVicEdits.exposure < 0.5 && abs(jpgVicEdits.exposure) < 0.90, "JPG must not receive blind +1.15 EV RAW boost (got \(jpgVicEdits.exposure))")

        // Compare RAW vs JPG recommendation on identical dim linear stats
        let darkRawStats = ImageAnalysisStats.fallback(sourceKind: .linearRAW) // medianLuma = 0.24
        let darkRawRec = AdaptiveStyleEngine.recommendBaseline(stats: darkRawStats, metadata: nil)
        let (rawVicEdits, _) = AdaptiveStyleEngine.applyLook(.vicStyle, recommendation: darkRawRec, currentEdits: EditParameters())
        let balancedJpgStats = ImageAnalysisStats.fallback(sourceKind: .developedSDR) // medianLuma = 0.46
        let balancedJpgRec = AdaptiveStyleEngine.recommendBaseline(stats: balancedJpgStats, metadata: nil)
        let (sdrVicEdits, _) = AdaptiveStyleEngine.applyLook(.vicStyle, recommendation: balancedJpgRec, currentEdits: EditParameters())
        print(String(format: "   Adaptive Vic compare: RAW exp=%+.2f vs balanced JPG exp=%+.2f", rawVicEdits.exposure, sdrVicEdits.exposure))
        check(rawVicEdits.exposure > sdrVicEdits.exposure + 0.4, "Linear RAW should receive stronger exposure lift than already-developed JPG")
        let sdrLearnedBias = VicPreferenceLearner.shared.learnedBias(for: VicPreferenceLearner.sceneBucket(for: balancedJpgStats))
        let sdrBaselineExp = sdrVicEdits.exposure - sdrLearnedBias.exposure
        check(abs(sdrBaselineExp) < 0.25, "Balanced JPG baseline should stay near 0 EV (got \(sdrBaselineExp), raw=\(sdrVicEdits.exposure), learned=\(sdrLearnedBias.exposure))")
    }

    static func verifyFastDuplicateDetection(tempRoot: URL) async throws {
        let cardDir = tempRoot.appendingPathComponent("FastDupCard", isDirectory: true)
        let libDir = tempRoot.appendingPathComponent("FastDupLib", isDirectory: true)
        try FileManager.default.createDirectory(at: cardDir, withIntermediateDirectories: true)

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!

        // Image A: rich left-to-right bright gradient + top-left radial highlight (strong horizontal dHash)
        let gradA = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 512, y: 384),
            "inputColor0": CIColor(red: 0.05, green: 0.08, blue: 0.15),
            "inputColor1": CIColor(red: 0.95, green: 0.85, blue: 0.65)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 512, height: 384))
        let spotA = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: 120, y: 280),
            "inputRadius0": 20.0,
            "inputRadius1": 180.0,
            "inputColor0": CIColor(red: 0.98, green: 0.92, blue: 0.70, alpha: 0.85),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 512, height: 384))
        let imgA = spotA.composited(over: gradA)

        // Image B: reversed dark-to-light right-to-left + high-frequency checkerboard (visually distinct)
        let checker = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputCenter": CIVector(x: 256, y: 192),
            "inputColor0": CIColor(red: 0.92, green: 0.25, blue: 0.15),
            "inputColor1": CIColor(red: 0.08, green: 0.15, blue: 0.45),
            "inputWidth": 72.0,
            "inputSharpness": 0.9
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 512, height: 384))
        let gradB = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 512, y: 384),
            "inputPoint1": CIVector(x: 0, y: 0),
            "inputColor0": CIColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 0.7),
            "inputColor1": CIColor(red: 0.92, green: 0.95, blue: 0.98, alpha: 0.2)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 512, height: 384))
        let imgB = gradB.composited(over: checker)

        let origAURL = cardDir.appendingPathComponent("IMG_A_0001.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: imgA,
            to: origAURL,
            colorSpace: cs,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]
        )

        // Initial scan & import into library
        let initialScan = PhotoImporter.scanImportCandidates(from: cardDir, libraryRoot: libDir)
        check(initialScan.count == 1 && !initialScan[0].alreadyExists && initialScan[0].duplicateMatch == .none,
              "Initial scan should treat IMG_A_0001.jpg as new")

        let dupCatalog = try CatalogStore(libraryRoot: libDir)
        let imported = try await PhotoImporter.importCandidates(initialScan, into: dupCatalog, autoApplyVicStyle: false)
        check(imported.count == 1, "Expected 1 imported asset")

        let fps = try await dupCatalog.loadFingerprints()
        check(fps.count == 1 && (fps[0].fileSize ?? 0) > 0 && fps[0].thumbDHash != nil,
              "CatalogStore should persist file_size and thumb_dhash on import")

        // Create:
        // 1) Renamed re-encoded visual duplicate (different filename + different file size -> forces Tier 2 dHash)
        let renamedVisualURL = cardDir.appendingPathComponent("RENAMED_VISUAL_COPY.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: imgA,
            to: renamedVisualURL,
            colorSpace: cs,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.65]
        )
        // 2) Visually distinct photo (must NOT false-positive)
        let distinctURL = cardDir.appendingPathComponent("IMG_B_DISTINCT.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: imgB,
            to: distinctURL,
            colorSpace: cs,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.90]
        )

        guard let hashA = PhotoImporter.computeThumbnailDHash(from: origAURL),
              let hashRenamed = PhotoImporter.computeThumbnailDHash(from: renamedVisualURL),
              let hashB = PhotoImporter.computeThumbnailDHash(from: distinctURL) else {
            check(false, "Failed to compute thumbnail dHash for test images")
            return
        }
        let distSame = PhotoImporter.hammingDistance(hashA, hashRenamed)
        let distDiff = PhotoImporter.hammingDistance(hashA, hashB)
        print("   dHash Hamming distances: visualCopy=\(distSame), distinct=\(distDiff) (threshold=\(PhotoImporter.maxDHashHammingDistance))")
        check(distSame <= PhotoImporter.maxDHashHammingDistance, "Re-encoded visual copy dHash distance should be <= \(PhotoImporter.maxDHashHammingDistance) (got \(distSame))")
        check(distDiff > PhotoImporter.maxDHashHammingDistance, "Distinct photo dHash distance should be > \(PhotoImporter.maxDHashHammingDistance) (got \(distDiff))")

        let scanStart = CFAbsoluteTimeGetCurrent()
        let secondScan = PhotoImporter.scanImportCandidates(from: cardDir, libraryRoot: libDir)
        let scanMs = (CFAbsoluteTimeGetCurrent() - scanStart) * 1000.0
        check(secondScan.count == 3, "Expected 3 candidates in second scan, got \(secondScan.count)")

        let byName = Dictionary(uniqueKeysWithValues: secondScan.map { ($0.fileName, $0) })
        guard let cExact = byName["IMG_A_0001.jpg"],
              let cVisual = byName["RENAMED_VISUAL_COPY.jpg"],
              let cDistinct = byName["IMG_B_DISTINCT.jpg"] else {
            check(false, "Missing expected candidates in second scan")
            return
        }

        check(cExact.alreadyExists && !cExact.isSelected && cExact.duplicateMatch == .exactMetadata,
              "Same-name duplicate should match .exactMetadata (got \(cExact.duplicateMatch))")
        check(cVisual.alreadyExists && !cVisual.isSelected && cVisual.duplicateMatch == .thumbnailPerceptual,
              "Renamed re-encoded visual copy should match .thumbnailPerceptual (got \(cVisual.duplicateMatch))")
        check(!cDistinct.alreadyExists && cDistinct.isSelected && cDistinct.duplicateMatch == .none,
              "Visually distinct photo must NOT false-positive (got \(cDistinct.duplicateMatch))")
        print(String(format: "   Fast duplicate detection OK (exact + renamed visual dHash + distinct non-match in %.1f ms)", scanMs))
    }

    static func verifyFastGPURenderPipeline(tempRoot: URL) throws {
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let testURL = tempRoot.appendingPathComponent("gpu_bench_1600.jpg")
        let grad = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 1600, y: 1200),
            "inputColor0": CIColor(red: 0.12, green: 0.18, blue: 0.28),
            "inputColor1": CIColor(red: 0.88, green: 0.72, blue: 0.52)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 1600, height: 1200))
        try ImagePipeline.shared.context.writeJPEGRepresentation(of: grad, to: testURL, colorSpace: cs, options: [:])

        // Warm up 2560px GPU proxy intermediate
        ImagePipeline.shared.prefetchProxy(url: testURL, maxLongEdge: 2560, hdrEnabled: true)

        // Rapid interactive slider ticks (should derive 1600px from cached intermediate without disk re-decode)
        let ticks = 12
        let t0 = CFAbsoluteTimeGetCurrent()
        var lastCI: CIImage?
        for i in 0..<ticks {
            var e = EditParameters()
            e.exposure = -0.5 + Double(i) * 0.1
            e.contrast = 0.15
            e.highlights = 0.2
            e.shadows = -0.2
            e.vibrance = 0.18
            lastCI = ImagePipeline.shared.renderProxyCIImage(from: testURL, edits: e, maxLongEdge: 1600, hdrEnabled: true)
            check(lastCI != nil && !lastCI!.extent.isEmpty, "Interactive renderProxyCIImage returned nil/empty")
        }
        let avgGraphMs = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0) / Double(ticks)
        print(String(format: "   Interactive CIImage graph build avg: %.2f ms/frame (%d ticks)", avgGraphMs, ticks))
        check(avgGraphMs < 50.0, "Interactive CIImage graph build too slow: \(avgGraphMs) ms")

        // Verify actual Metal .rgba16Float texture bake (interactive non-mipmapped path)
        guard let device = ImagePipeline.shared.metalDevice,
              let queue = device.makeCommandQueue(),
              let ci = lastCI else {
            print("   (No Metal device: skipping GPU texture bake timing check)")
            return
        }

        let w = Int(ci.extent.width)
        let h = Int(ci.extent.height)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else {
            check(false, "Failed to allocate .rgba16Float private MTLTexture")
            return
        }

        // Warm-up bake + timed interactive bake
        var bakeTimesMs: [Double] = []
        for i in 0..<4 {
            var e = EditParameters()
            e.exposure = Double(i) * 0.15
            e.contrast = 0.12
            guard let frameCI = ImagePipeline.shared.renderProxyCIImage(from: testURL, edits: e, maxLongEdge: 1600, hdrEnabled: true),
                  let cb = queue.makeCommandBuffer() else {
                check(false, "Failed to prepare GPU bake")
                return
            }
            let dest = CIRenderDestination(
                width: w,
                height: h,
                pixelFormat: .rgba16Float,
                commandBuffer: cb,
                mtlTextureProvider: { tex }
            )
            dest.colorSpace = ImagePipeline.shared.workingColorSpace
            let bStart = CFAbsoluteTimeGetCurrent()
            try ImagePipeline.shared.context.startTask(
                toRender: frameCI,
                from: CGRect(x: 0, y: 0, width: w, height: h),
                to: dest,
                at: .zero
            )
            cb.commit()
            cb.waitUntilCompleted()
            let bMs = (CFAbsoluteTimeGetCurrent() - bStart) * 1000.0
            if i > 0 { bakeTimesMs.append(bMs) }
        }
        let avgBakeMs = bakeTimesMs.reduce(0, +) / Double(max(1, bakeTimesMs.count))
        print(String(format: "   Metal .rgba16Float 1600x1200 interactive bake avg: %.2f ms (target < 100 ms)", avgBakeMs))
        check(avgBakeMs < 100.0, "GPU interactive bake too slow: \(avgBakeMs) ms")
    }

    static func verifyHDRStylesDynamicAIAndImportDefault(tempRoot: URL) async throws {
        // 12a. HDR Preservation Under Styles (Vic 風格, Leica 經典, AI 建議)
        let hdrDir = tempRoot.appendingPathComponent("HDRStyleCheck", isDirectory: true)
        try FileManager.default.createDirectory(at: hdrDir, withIntermediateDirectories: true)

        // Generate an HDR Gain Map JPEG with genuine linear specular headroom (> 1.0, peak ~3.0)
        let baseGrad = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 320, y: 0),
            "inputColor0": CIColor(red: 0.04, green: 0.04, blue: 0.05),
            "inputColor1": CIColor(red: 0.95, green: 0.88, blue: 0.78)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 320, height: 200))
        let hdrLinear = baseGrad.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.8])

        let sdrToneMap = CIFilter(name: "CIToneMapHeadroom", parameters: [
            kCIInputImageKey: hdrLinear,
            "inputSourceHeadroom": 4.0,
            "inputTargetHeadroom": 1.0
        ])!.outputImage!

        let hdrSourceURL = hdrDir.appendingPathComponent("hdr_specular_source.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: sdrToneMap,
            to: hdrSourceURL,
            colorSpace: ImagePipeline.shared.displayP3ColorSpace,
            options: [
                CIImageRepresentationOption.hdrImage: hdrLinear,
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95
            ]
        )

        let baseHDRHist = ImagePipeline.shared.computeHistogram(from: hdrSourceURL, edits: EditParameters())
        print(String(format: "   HDR baseline: hasHDR=%@, peak=+%.2f EV", String(baseHDRHist.hasHDRContent), baseHDRHist.peakHeadroomStops))
        check(baseHDRHist.hasHDRContent && baseHDRHist.peakHeadroomStops > 0.3,
              "HDR source baseline must have peakHeadroomStops > 0.3 (got \(baseHDRHist.peakHeadroomStops))")

        let (vicEdits, _) = ImagePipeline.shared.applyAdaptiveMasterLook(.vicStyle, from: hdrSourceURL, currentEdits: EditParameters())
        let (leicaEdits, _) = ImagePipeline.shared.applyAdaptiveMasterLook(.leicaClassic, from: hdrSourceURL, currentEdits: EditParameters())
        let (aiRecEdits, _) = ImagePipeline.shared.computeAIRecommendedEdits(from: hdrSourceURL, currentEdits: EditParameters())

        let styleCases: [(String, EditParameters)] = [
            ("Vic 風格", vicEdits),
            ("Leica 經典", leicaEdits),
            ("AI 建議", aiRecEdits)
        ]
        for (name, styledEdits) in styleCases {
            let h = ImagePipeline.shared.computeHistogram(from: hdrSourceURL, edits: styledEdits)
            print(String(format: "   HDR under %@: hasHDR=%@, peak=+%.2f EV", name, String(h.hasHDRContent), h.peakHeadroomStops))
            check(h.hasHDRContent && h.peakHeadroomStops > 0.0,
                  "HDR headroom must be preserved under \(name) (hasHDR=\(h.hasHDRContent), peak=\(h.peakHeadroomStops))")
        }

        // 12b. Dynamic AI 建議: Dark/Cool vs Bright/Warm images must produce measurably different edits
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        func writeTestJPG(_ name: String, _ c0: CIColor, _ c1: CIColor) throws -> URL {
            let url = hdrDir.appendingPathComponent(name)
            let img = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0),
                "inputPoint1": CIVector(x: 256, y: 192),
                "inputColor0": c0,
                "inputColor1": c1
            ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 192))
            try ImagePipeline.shared.context.writeJPEGRepresentation(of: img, to: url, colorSpace: srgb, options: [:])
            return url
        }

        let darkCoolURL = try writeTestJPG(
            "dark_cool.jpg",
            CIColor(red: 0.03, green: 0.06, blue: 0.14),
            CIColor(red: 0.14, green: 0.20, blue: 0.34)
        )
        let brightWarmURL = try writeTestJPG(
            "bright_warm.jpg",
            CIColor(red: 0.72, green: 0.56, blue: 0.36),
            CIColor(red: 0.96, green: 0.84, blue: 0.60)
        )

        let darkAI = ImagePipeline.shared.computeAIRecommendedEdits(from: darkCoolURL, currentEdits: EditParameters())
        let brightAI = ImagePipeline.shared.computeAIRecommendedEdits(from: brightWarmURL, currentEdits: EditParameters())
        print(String(format: "   AI 建議 Dark/Cool:   exp=%+.2f, temp=%+.0fK | %@", darkAI.edits.exposure, darkAI.edits.temperatureShift, darkAI.summary))
        print(String(format: "   AI 建議 Bright/Warm: exp=%+.2f, temp=%+.0fK | %@", brightAI.edits.exposure, brightAI.edits.temperatureShift, brightAI.summary))
        check(darkAI.edits.selectedLook == nil && brightAI.edits.selectedLook == nil,
              "AI 建議 must leave selectedLook == nil")
        check(darkAI.edits.exposure > brightAI.edits.exposure + 0.3,
              "Dark image must receive higher AI exposure than bright image (dark=\(darkAI.edits.exposure), bright=\(brightAI.edits.exposure))")
        check(darkAI.edits.temperatureShift > brightAI.edits.temperatureShift + 100.0,
              "Cool image must receive warmer AI temp shift than warm image (cool=\(darkAI.edits.temperatureShift), warm=\(brightAI.edits.temperatureShift))")
        check(!darkAI.summary.isEmpty && !brightAI.summary.isEmpty && darkAI.summary != brightAI.summary,
              "AI 建議 summaries must be non-empty and image-specific")

        // 12c. Import Default: PhotoImporter.importCandidates default must NOT apply Vic style
        let importSrcDir = tempRoot.appendingPathComponent("ImportDefaultSrc", isDirectory: true)
        let importLibDir = tempRoot.appendingPathComponent("ImportDefaultLib", isDirectory: true)
        try FileManager.default.createDirectory(at: importSrcDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: darkCoolURL, to: importSrcDir.appendingPathComponent("DEFAULT_CHECK.jpg"))

        let scan = PhotoImporter.scanImportCandidates(from: importSrcDir, libraryRoot: importLibDir)
        check(scan.count == 1, "Expected 1 candidate for import default check")
        let defaultCatalog = try CatalogStore(libraryRoot: importLibDir)
        let importedDefault = try await PhotoImporter.importCandidates(scan, into: defaultCatalog)
        check(importedDefault.count == 1, "Expected 1 imported photo")
        check(importedDefault[0].edits.selectedLook == .appleNative,
              "Default import must apply Apple native style (got selectedLook=\(String(describing: importedDefault[0].edits.selectedLook)))")
        check(importedDefault[0].edits == EditParameters(),
              "Default import edits must equal clean EditParameters()")
        print("   Import default OK (selectedLook == .appleNative, clean EditParameters)")
    }

    static func verifyToneCurveSplineAndDeduplication(tempRoot: URL) async throws {
        // 13a. ToneCurveSpline (Fritsch–Carlson PCHIP)
        let defaultPts = CurvePoint.defaultPoints
        var maxDiagErr = 0.0
        for i in 0...100 {
            let x = Double(i) / 100.0
            let y = ToneCurveSpline.evaluate(defaultPts, at: x)
            maxDiagErr = max(maxDiagErr, abs(y - x))
        }
        print(String(format: "   ToneCurveSpline diagonal maxErr=%.2e", maxDiagErr))
        check(maxDiagErr < 1e-6, "Default diagonal max error must be < 1e-6 (got \(maxDiagErr))")

        let sCurve: [CurvePoint] = [
            CurvePoint(x: 0.0, y: 0.0),
            CurvePoint(x: 0.25, y: 0.20),
            CurvePoint(x: 0.50, y: 0.50),
            CurvePoint(x: 0.75, y: 0.80),
            CurvePoint(x: 1.0, y: 1.0)
        ]
        var prevY = -1.0
        for i in 0...100 {
            let x = Double(i) / 100.0
            let y = ToneCurveSpline.evaluate(sCurve, at: x)
            check(y > prevY, "S-curve must be strictly monotonic at x=\(x) (prev=\(prevY), y=\(y))")
            prevY = y
        }
        let eps = 1e-4
        for interiorX in [0.25, 0.50, 0.75] {
            let slope = (ToneCurveSpline.evaluate(sCurve, at: interiorX + eps) -
                         ToneCurveSpline.evaluate(sCurve, at: interiorX - eps)) / (2.0 * eps)
            check(slope > 0.5, "S-curve interior slope at x=\(interiorX) must be smooth and non-zero (got \(slope))")
        }
        let lut = ToneCurveSpline.buildLUT(sCurve, count: 256)
        check(lut.count == 256 && abs(Double(lut[128]) - ToneCurveSpline.evaluate(sCurve, at: 128.0 / 255.0)) < 1e-5,
              "ToneCurveSpline.buildLUT must match evaluate")
        print("   ToneCurveSpline OK (exact diagonal, strictly monotonic S-curve with smooth interior slopes)")

        // 13b. Intra-Batch Subfolder Deduplication (parent larger vs sub smaller -> keep larger, no _1.png)
        let batchSrcDir = tempRoot.appendingPathComponent("IntraBatchSrc", isDirectory: true)
        let batchSubDir = batchSrcDir.appendingPathComponent("sub", isDirectory: true)
        let batchLibDir = tempRoot.appendingPathComponent("IntraBatchLib", isDirectory: true)
        try FileManager.default.createDirectory(at: batchSubDir, withIntermediateDirectories: true)

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let largeImg = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 640, y: 480),
            "inputColor0": CIColor(red: 0.10, green: 0.20, blue: 0.40),
            "inputColor1": CIColor(red: 0.90, green: 0.75, blue: 0.55)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))
        let smallImg = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 160, y: 120),
            "inputColor0": CIColor(red: 0.10, green: 0.20, blue: 0.40),
            "inputColor1": CIColor(red: 0.90, green: 0.75, blue: 0.55)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 160, height: 120))

        let parentFile = batchSrcDir.appendingPathComponent("IMG_0001.png")
        let subFile = batchSubDir.appendingPathComponent("IMG_0001.png")
        try ImagePipeline.shared.context.writePNGRepresentation(of: largeImg, to: parentFile, format: .RGBA8, colorSpace: cs, options: [:])
        try ImagePipeline.shared.context.writePNGRepresentation(of: smallImg, to: subFile, format: .RGBA8, colorSpace: cs, options: [:])

        let parentSize = (try FileManager.default.attributesOfItem(atPath: parentFile.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let subSize = (try FileManager.default.attributesOfItem(atPath: subFile.path)[.size] as? NSNumber)?.uint64Value ?? 0
        check(parentSize > subSize && subSize > 0, "Expected parent IMG_0001.png (\(parentSize)B) > sub/IMG_0001.png (\(subSize)B)")

        let batchScan = PhotoImporter.scanImportCandidates(from: batchSrcDir, libraryRoot: batchLibDir)
        check(batchScan.count == 2, "Expected 2 scanned candidates, got \(batchScan.count)")
        let selectedInBatch = batchScan.filter { $0.isSelected }
        check(selectedInBatch.count == 1, "Expected ONLY 1 selected candidate in intra-batch dedupe, got \(selectedInBatch.count)")
        check(selectedInBatch[0].sourceURL.standardizedFileURL == parentFile.standardizedFileURL,
              "Selected candidate must be the larger parent file")
        let deselectedInBatch = batchScan.filter { !$0.isSelected }
        check(deselectedInBatch.count == 1 && deselectedInBatch[0].alreadyExists && deselectedInBatch[0].duplicateMatch == .intraBatchDuplicate,
              "Smaller subfolder duplicate must be marked alreadyExists + .intraBatchDuplicate")

        let batchCatalog = try CatalogStore(libraryRoot: batchLibDir)
        let batchImported = try await PhotoImporter.importCandidates(batchScan, into: batchCatalog)
        check(batchImported.count == 1, "Expected 1 imported photo, got \(batchImported.count)")
        check(batchImported[0].fileName == "IMG_0001.png", "Imported filename must be IMG_0001.png (got \(batchImported[0].fileName))")
        let libFiles = PhotoImporter.scanImageFiles(in: batchLibDir)
        check(libFiles.count == 1 && !libFiles.contains { $0.lastPathComponent.contains("_1.") },
              "Library must contain 1 file and NO _1.png (got \(libFiles.map(\.lastPathComponent)))")
        print("   Intra-batch subfolder deduplication OK (kept larger \(parentSize)B, skipped smaller \(subSize)B, no _1.png)")

        // 13c. Library-Wide Duplicate Detection & Resolution
        let libDupRoot = tempRoot.appendingPathComponent("LibraryDupTest", isDirectory: true)
        let dayRelDir = "2026/2026-12-10"
        let dayDir = libDupRoot.appendingPathComponent(dayRelDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

        let origURL = dayDir.appendingPathComponent("IMG_0002.png")
        let dupURL = dayDir.appendingPathComponent("IMG_0002_1.png")
        let otherURL = dayDir.appendingPathComponent("IMG_0003.png")

        let distinctImg = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputCenter": CIVector(x: 160, y: 120),
            "inputColor0": CIColor(red: 0.90, green: 0.20, blue: 0.15),
            "inputColor1": CIColor(red: 0.10, green: 0.15, blue: 0.50),
            "inputWidth": 48.0,
            "inputSharpness": 0.95
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 320, height: 240))

        try ImagePipeline.shared.context.writePNGRepresentation(of: largeImg, to: origURL, format: .RGBA8, colorSpace: cs, options: [:])
        try ImagePipeline.shared.context.writePNGRepresentation(of: smallImg, to: dupURL, format: .RGBA8, colorSpace: cs, options: [:])
        try ImagePipeline.shared.context.writePNGRepresentation(of: distinctImg, to: otherURL, format: .RGBA8, colorSpace: cs, options: [:])

        let libDupCatalog = try CatalogStore(libraryRoot: libDupRoot)
        let captureDate = Date(timeIntervalSince1970: 1_765_368_000)
        let origAsset = PhotoAsset(
            relativePath: "\(dayRelDir)/IMG_0002.png",
            fileName: "IMG_0002.png",
            captureDate: captureDate,
            width: 640,
            height: 480
        )
        let dupAsset = PhotoAsset(
            relativePath: "\(dayRelDir)/IMG_0002_1.png",
            fileName: "IMG_0002_1.png",
            captureDate: captureDate,
            width: 160,
            height: 120
        )
        let otherAsset = PhotoAsset(
            relativePath: "\(dayRelDir)/IMG_0003.png",
            fileName: "IMG_0003.png",
            captureDate: captureDate.addingTimeInterval(30),
            width: 320,
            height: 240
        )
        try await libDupCatalog.upsertPhoto(origAsset)
        try await libDupCatalog.upsertPhoto(dupAsset)
        try await libDupCatalog.upsertPhoto(otherAsset)

        let dupReport = await LibraryMaintenance.scanLibraryDuplicates(in: libDupCatalog)
        check(dupReport.groups.count == 1, "Expected 1 duplicate group (IMG_0002 + IMG_0002_1, not IMG_0003), got \(dupReport.groups.count)")
        check(dupReport.groups[0].kept.id == origAsset.id, "Expected larger IMG_0002.png to be kept")
        check(dupReport.groups[0].duplicates.count == 1 && dupReport.groups[0].duplicates[0].asset.id == dupAsset.id,
              "Expected smaller IMG_0002_1.png to be flagged as duplicate")

        let resolution = await LibraryMaintenance.resolveDuplicates(dupReport, in: libDupCatalog)
        check(resolution.removedCount == 1 && resolution.reclaimedBytes > 0,
              "Expected 1 duplicate removed with positive reclaimedBytes (got removed=\(resolution.removedCount), bytes=\(resolution.reclaimedBytes))")
        check(!FileManager.default.fileExists(atPath: dupURL.path), "IMG_0002_1.png should be removed from disk")
        check(FileManager.default.fileExists(atPath: origURL.path), "Larger IMG_0002.png must remain on disk")
        check(FileManager.default.fileExists(atPath: otherURL.path), "Distinct IMG_0003.png must remain on disk")
        let remaining = try await libDupCatalog.loadAllPhotos()
        check(remaining.count == 2 && remaining.contains { $0.id == origAsset.id } && remaining.contains { $0.id == otherAsset.id },
              "Catalog must retain IMG_0002.png and IMG_0003.png after resolution (got \(remaining.map(\.fileName)))")
        print("   Library duplicate scan & resolution OK (removed=1, reclaimed=\(resolution.reclaimedBytes)B, kept larger + distinct)")
    }

    static func verifyBlackAndWhiteAndLocalization(tempRoot: URL) async throws {
        let bwDir = tempRoot.appendingPathComponent("BWAndLocalization", isDirectory: true)
        try FileManager.default.createDirectory(at: bwDir, withIntermediateDirectories: true)

        func measureMaxChromaDiff(ci: CIImage) -> (maxRG: Float, maxGB: Float, maxLinear: Float) {
            let extent = ci.extent.integral
            let w = Int(extent.width)
            let h = Int(extent.height)
            let pixelCount = w * h
            var buf = [Float](repeating: 0, count: pixelCount * 4)
            ImagePipeline.shared.context.render(
                ci,
                toBitmap: &buf,
                rowBytes: w * 4 * MemoryLayout<Float>.size,
                bounds: extent,
                format: .RGBAf,
                colorSpace: nil
            )
            var maxRG: Float = 0
            var maxGB: Float = 0
            var maxLin: Float = 0
            for i in 0..<pixelCount {
                let r = buf[i * 4]
                let g = buf[i * 4 + 1]
                let b = buf[i * 4 + 2]
                maxRG = max(maxRG, abs(r - g))
                maxGB = max(maxGB, abs(g - b))
                maxLin = max(maxLin, max(r, max(g, b)))
            }
            return (maxRG, maxGB, maxLin)
        }

        // 14a. MasterLook.blackAndWhite on a strongly colorful SDR image
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let colorfulImg = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 256, y: 192),
            "inputColor0": CIColor(red: 0.95, green: 0.12, blue: 0.18),
            "inputColor1": CIColor(red: 0.08, green: 0.65, blue: 0.95)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 192))
        let colorURL = bwDir.appendingPathComponent("colorful_sdr.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: colorfulImg,
            to: colorURL,
            colorSpace: srgb,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95]
        )

        let presetBW = ImagePipeline.shared.applyMasterLook(.blackAndWhite, to: EditParameters())
        check(presetBW.selectedLook == .blackAndWhite, "Preset B&W must set selectedLook == .blackAndWhite")
        let (adaptiveBW, bwSummary) = ImagePipeline.shared.applyAdaptiveMasterLook(.blackAndWhite, from: colorURL, currentEdits: EditParameters())
        check(adaptiveBW.selectedLook == .blackAndWhite, "Adaptive B&W must set selectedLook == .blackAndWhite")
        check(!bwSummary.isEmpty, "Adaptive B&W summary must be non-empty")

        guard let bwCI = ImagePipeline.shared.renderCIImage(from: colorURL, edits: adaptiveBW, maxLongEdge: 256, hdrEnabled: true) else {
            check(false, "renderCIImage returned nil for B&W colorful SDR")
            return
        }
        let sdrDiff = measureMaxChromaDiff(ci: bwCI)
        print(String(format: "   B&W SDR monochrome: max|R-G|=%.5f, max|G-B|=%.5f", sdrDiff.maxRG, sdrDiff.maxGB))
        check(sdrDiff.maxRG < 0.02 && sdrDiff.maxGB < 0.02,
              "B&W SDR render must be true monochrome (max|R-G|=\(sdrDiff.maxRG), max|G-B|=\(sdrDiff.maxGB))")

        // 14b. MasterLook.blackAndWhite on a colorful HDR Gain Map input (must preserve HDR headroom AND stay monochrome)
        let hdrGrad = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 320, y: 0),
            "inputColor0": CIColor(red: 0.05, green: 0.15, blue: 0.45),
            "inputColor1": CIColor(red: 0.98, green: 0.72, blue: 0.25)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 320, height: 200))
        let hdrLinear = hdrGrad.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.8])
        let sdrToneMap = CIFilter(name: "CIToneMapHeadroom", parameters: [
            kCIInputImageKey: hdrLinear,
            "inputSourceHeadroom": 4.0,
            "inputTargetHeadroom": 1.0
        ])!.outputImage!
        let hdrColorURL = bwDir.appendingPathComponent("colorful_hdr_gainmap.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: sdrToneMap,
            to: hdrColorURL,
            colorSpace: ImagePipeline.shared.displayP3ColorSpace,
            options: [
                CIImageRepresentationOption.hdrImage: hdrLinear,
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95
            ]
        )

        let (bwHDREdits, _) = ImagePipeline.shared.applyAdaptiveMasterLook(.blackAndWhite, from: hdrColorURL, currentEdits: EditParameters())
        check(bwHDREdits.selectedLook == .blackAndWhite, "Adaptive HDR B&W must set selectedLook == .blackAndWhite")
        let bwHDRHist = ImagePipeline.shared.computeHistogram(from: hdrColorURL, edits: bwHDREdits)
        guard let bwHDRCI = ImagePipeline.shared.renderCIImage(from: hdrColorURL, edits: bwHDREdits, maxLongEdge: 256, hdrEnabled: true) else {
            check(false, "renderCIImage returned nil for B&W HDR")
            return
        }
        let hdrDiff = measureMaxChromaDiff(ci: bwHDRCI)
        print(String(format: "   B&W HDR monochrome: hasHDR=%@, peak=+%.2f EV, maxLin=%.2f, max|R-G|=%.5f, max|G-B|=%.5f",
                     String(bwHDRHist.hasHDRContent), bwHDRHist.peakHeadroomStops, hdrDiff.maxLinear, hdrDiff.maxRG, hdrDiff.maxGB))
        check(bwHDRHist.hasHDRContent && bwHDRHist.peakHeadroomStops > 0.0,
              "B&W must preserve hasHDRContent == true on HDR input (hasHDR=\(bwHDRHist.hasHDRContent), peak=\(bwHDRHist.peakHeadroomStops))")
        check(hdrDiff.maxRG < 0.02 && hdrDiff.maxGB < 0.02,
              "B&W HDR highlights must stay pure monochrome without color tinting (max|R-G|=\(hdrDiff.maxRG), max|G-B|=\(hdrDiff.maxGB))")

        // 14c. AppLanguage default (.zhHant) & L(_:_:) localization toggle
        await MainActor.run {
            let manager = AppLanguageManager.shared
            check(manager.language == .zhHant, "AppLanguage must default to .zhHant (got \(manager.language))")
            check(L("繁體中文", "English") == "繁體中文", "L() must return Traditional Chinese when language == .zhHant")
            check(MasterLook.blackAndWhite.localizedTitle == "黑白", "MasterLook.blackAndWhite.localizedTitle must be 黑白 in .zhHant")

            manager.language = .english
            check(L("繁體中文", "English") == "English", "L() must return English when language == .english")
            check(MasterLook.blackAndWhite.localizedTitle == "Black & White", "MasterLook.blackAndWhite.localizedTitle must be Black & White in .english")

            manager.language = .zhHant
            check(L("繁體中文", "English") == "繁體中文", "L() must return Traditional Chinese after switching back")
            UserDefaults.standard.removeObject(forKey: "VividStudio.AppLanguage")
        }
        print("   AppLanguage & L(_:_:) OK (default .zhHant, live toggle to .english and back)")
    }

    static func verifyEditCategoriesRotationCropAndAutoGeometry(tempRoot: URL) throws {
        let geomDir = tempRoot.appendingPathComponent("GeometryAndCategories", isDirectory: true)
        try FileManager.default.createDirectory(at: geomDir, withIntermediateDirectories: true)

        // 15a. EditParameters two-category edit indicators
        let clean = EditParameters()
        check(!clean.hasToneColorOrStyleEdits && !clean.hasGeometryOrCropEdits,
              "Default EditParameters must have both edit categories false")

        var toneOnly = EditParameters()
        toneOnly.exposure = 0.4
        check(toneOnly.hasToneColorOrStyleEdits && !toneOnly.hasGeometryOrCropEdits,
              "Exposure edit must set hasToneColorOrStyleEdits=true and hasGeometryOrCropEdits=false")

        var styleOnly = EditParameters()
        styleOnly.selectedLook = .leicaClassic
        check(styleOnly.hasToneColorOrStyleEdits && !styleOnly.hasGeometryOrCropEdits,
              "MasterLook edit must set hasToneColorOrStyleEdits=true and hasGeometryOrCropEdits=false")

        var geomOnly = EditParameters()
        geomOnly.rotationDegrees = 3.5
        check(!geomOnly.hasToneColorOrStyleEdits && geomOnly.hasGeometryOrCropEdits,
              "Rotation edit must set hasGeometryOrCropEdits=true and hasToneColorOrStyleEdits=false")

        var cropOnly = EditParameters()
        cropOnly.cropRect = NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        check(!cropOnly.hasToneColorOrStyleEdits && cropOnly.hasGeometryOrCropEdits,
              "Crop edit must set hasGeometryOrCropEdits=true and hasToneColorOrStyleEdits=false")

        var both = EditParameters()
        both.vibrance = 0.25
        both.perspectiveVertical = -0.15
        check(both.hasToneColorOrStyleEdits && both.hasGeometryOrCropEdits,
              "Combined edits must set both edit categories true")
        print("   EditParameters categories OK (clean, tone/style-only, geometry/crop-only, both)")

        // 15b. Rotation auto-scale inscribed crop: zero black corners & preserved aspect ratio
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let solidW = 360
        let solidH = 240
        let solidCI = CIImage(color: CIColor(red: 0.8, green: 0.7, blue: 0.6, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: solidW, height: solidH))
        let solidURL = geomDir.appendingPathComponent("solid_bright.png")
        try ImagePipeline.shared.context.writePNGRepresentation(
            of: solidCI,
            to: solidURL,
            format: .RGBA8,
            colorSpace: srgb,
            options: [:]
        )

        var rotEdits = EditParameters()
        rotEdits.rotationDegrees = 12.0
        guard let rotCI = ImagePipeline.shared.renderCIImage(
            from: solidURL,
            edits: rotEdits,
            maxLongEdge: 360,
            hdrEnabled: false
        ) else {
            check(false, "renderCIImage returned nil for 12° rotated image")
            return
        }

        let rotExt = rotCI.extent.integral
        let rw = Int(rotExt.width)
        let rh = Int(rotExt.height)
        let inputAspect = Double(solidW) / Double(solidH)
        let outputAspect = Double(rw) / Double(max(1, rh))
        check(abs(outputAspect - inputAspect) < 0.02,
              "Rotated output aspect ratio must match input (expected \(inputAspect), got \(outputAspect) for \(rw)x\(rh))")

        var rgba = [UInt8](repeating: 0, count: rw * rh * 4)
        ImagePipeline.shared.context.render(
            rotCI,
            toBitmap: &rgba,
            rowBytes: rw * 4,
            bounds: rotExt,
            format: .RGBA8,
            colorSpace: srgb
        )
        func cornerLuma(x: Int, y: Int) -> Double {
            let idx = (y * rw + x) * 4
            let r = Double(rgba[idx]) / 255.0
            let g = Double(rgba[idx + 1]) / 255.0
            let b = Double(rgba[idx + 2]) / 255.0
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        let corners = [
            ("TL", cornerLuma(x: 2, y: 2)),
            ("TR", cornerLuma(x: rw - 3, y: 2)),
            ("BL", cornerLuma(x: 2, y: rh - 3)),
            ("BR", cornerLuma(x: rw - 3, y: rh - 3))
        ]
        let minCornerLuma = corners.map(\.1).min() ?? 0
        print(String(format: "   Rotation 12° auto-crop: %dx%d (aspect=%.3f), minCornerLuma=%.3f", rw, rh, outputAspect, minCornerLuma))
        for (name, luma) in corners {
            check(luma > 0.5, "Rotated 12° corner \(name) must have non-black luminance > 0.5 (got \(luma))")
        }

        // 15c. AutoGeometryEngine on synthetic image with crisp +6° tilted horizontal lines
        // Create horizontal stripes tilted +6° CCW (sloping upward to the right in y-up / visual coords),
        // so corrective rotation must be POSITIVE (clockwise) to level them back to 0°.
        let synthW = 512
        let synthH = 340
        let tiltDeg = 6.0
        guard let synthCtx = CGContext(
            data: nil,
            width: synthW,
            height: synthH,
            bitsPerComponent: 8,
            bytesPerRow: synthW * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            check(false, "Failed to create CGContext for synthetic tilted lines")
            return
        }
        synthCtx.setFillColor(red: 0.85, green: 0.88, blue: 0.92, alpha: 1.0)
        synthCtx.fill(CGRect(x: 0, y: 0, width: synthW, height: synthH))

        synthCtx.saveGState()
        synthCtx.translateBy(x: CGFloat(synthW) / 2.0, y: CGFloat(synthH) / 2.0)
        // In CGContext (y-up), positive rotation angle rotates CCW -> lines slope upward to the right
        synthCtx.rotate(by: CGFloat(tiltDeg) * .pi / 180.0)
        // Draw crisp dark horizon band + several parallel horizontal architectural lines
        synthCtx.setFillColor(red: 0.15, green: 0.22, blue: 0.30, alpha: 1.0)
        synthCtx.fill(CGRect(x: -400, y: -250, width: 800, height: 250))
        synthCtx.setStrokeColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1.0)
        synthCtx.setLineWidth(4.0)
        for yOff in stride(from: -100.0, through: 100.0, by: 40.0) {
            synthCtx.move(to: CGPoint(x: -360, y: yOff))
            synthCtx.addLine(to: CGPoint(x: 360, y: yOff))
        }
        synthCtx.strokePath()
        synthCtx.restoreGState()

        guard let tiltedCG = synthCtx.makeImage() else {
            check(false, "Failed to make synthetic tilted CGImage")
            return
        }
        let tiltedCI = CIImage(cgImage: tiltedCG)
        let autoResult = AutoGeometryEngine.analyze(image: tiltedCI, context: ImagePipeline.shared.context)
        print(String(format: "   AutoGeometryEngine (+6° CCW tilted): rot=%+.2f°, perspV=%+.2f, summary=%@",
                     autoResult.rotationDegrees, autoResult.perspectiveVertical, autoResult.summary))
        check(autoResult.rotationDegrees > 2.0 && autoResult.rotationDegrees < 10.0,
              "AutoGeometryEngine must detect positive clockwise corrective rotation (~+6°) for +6° CCW tilted lines (got \(autoResult.rotationDegrees)°)")
    }

    static func verifyLensProfileDistortionAndCaptionExport(tempRoot: URL) async throws {
        let dir = tempRoot.appendingPathComponent("LensAndCaptionVerify", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 16a. LensProfileEngine profile matching
        guard let matched = LensProfileEngine.matchProfile(
            lensModel: "RF24-70mm F2.8 L IS USM",
            focalLength: 24.0
        ) else {
            check(false, "LensProfileEngine.matchProfile must match RF24-70mm F2.8 L IS USM at 24mm")
            return
        }
        check(matched.distortionCorrection > 0.01 && matched.vignetteCorrection > 0.05 && !matched.summary.isEmpty,
              "Matched RF 24-70mm profile must provide non-zero distortion/vignette and summary (got \(matched))")
        print("   LensProfileEngine match OK: \(matched.summary)")

        // 16b. Radial distortion warp: zero black corners (minCornerLuma > 0.4) & visible pixel shift
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let gridW = 320
        let gridH = 240
        let checkerCI = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputCenter": CIVector(x: Double(gridW) / 2.0, y: Double(gridH) / 2.0),
            "inputColor0": CIColor(red: 0.95, green: 0.92, blue: 0.88),
            "inputColor1": CIColor(red: 0.58, green: 0.62, blue: 0.68),
            "inputWidth": 28.0,
            "inputSharpness": 0.95
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: gridW, height: gridH))
        let checkerURL = dir.appendingPathComponent("lens_grid.png")
        try ImagePipeline.shared.context.writePNGRepresentation(
            of: checkerCI,
            to: checkerURL,
            format: .RGBA8,
            colorSpace: srgb,
            options: [:]
        )

        var baseEdits = EditParameters()
        baseEdits.lensCorrectionEnabled = false
        baseEdits.lensDistortion = 0.0

        var distEdits = baseEdits
        distEdits.lensDistortion = 0.25

        guard let baseCI = ImagePipeline.shared.renderCIImage(
            from: checkerURL,
            edits: baseEdits,
            maxLongEdge: 320,
            hdrEnabled: false
        ),
        let warpedCI = ImagePipeline.shared.renderCIImage(
            from: checkerURL,
            edits: distEdits,
            maxLongEdge: 320,
            hdrEnabled: false
        ) else {
            check(false, "renderCIImage returned nil for lens distortion verification")
            return
        }

        let ext = warpedCI.extent.integral
        let rw = Int(ext.width)
        let rh = Int(ext.height)
        var baseRGBA = [UInt8](repeating: 0, count: rw * rh * 4)
        var warpedRGBA = [UInt8](repeating: 0, count: rw * rh * 4)
        ImagePipeline.shared.context.render(
            baseCI,
            toBitmap: &baseRGBA,
            rowBytes: rw * 4,
            bounds: ext,
            format: .RGBA8,
            colorSpace: srgb
        )
        ImagePipeline.shared.context.render(
            warpedCI,
            toBitmap: &warpedRGBA,
            rowBytes: rw * 4,
            bounds: ext,
            format: .RGBA8,
            colorSpace: srgb
        )

        func pixelLuma(_ buf: [UInt8], x: Int, y: Int) -> Double {
            let idx = (y * rw + x) * 4
            let r = Double(buf[idx]) / 255.0
            let g = Double(buf[idx + 1]) / 255.0
            let b = Double(buf[idx + 2]) / 255.0
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        let cornerLumas = [
            pixelLuma(warpedRGBA, x: 2, y: 2),
            pixelLuma(warpedRGBA, x: rw - 3, y: 2),
            pixelLuma(warpedRGBA, x: 2, y: rh - 3),
            pixelLuma(warpedRGBA, x: rw - 3, y: rh - 3)
        ]
        let minCornerLuma = cornerLumas.min() ?? 0.0

        var sumDiff = 0.0
        let totalChannels = rw * rh * 3
        for i in 0..<(rw * rh) {
            let off = i * 4
            sumDiff += abs(Double(warpedRGBA[off]) - Double(baseRGBA[off])) / 255.0
            sumDiff += abs(Double(warpedRGBA[off + 1]) - Double(baseRGBA[off + 1])) / 255.0
            sumDiff += abs(Double(warpedRGBA[off + 2]) - Double(baseRGBA[off + 2])) / 255.0
        }
        let meanPixelDiff = sumDiff / Double(max(1, totalChannels))
        print(String(format: "   Radial distortion (0.25): minCornerLuma=%.3f, meanPixelDiff=%.4f", minCornerLuma, meanPixelDiff))
        check(minCornerLuma > 0.4, "Radial distortion must produce non-black corners (minCornerLuma=\(minCornerLuma))")
        check(meanPixelDiff > 0.015, "Radial distortion must visibly shift pixel geometry (meanPixelDiff=\(meanPixelDiff))")

        // 16c. PhotoAsset.caption persistence across catalog reload & JPEG IPTC/TIFF metadata embedding
        let capLibRoot = dir.appendingPathComponent("CaptionLib", isDirectory: true)
        try FileManager.default.createDirectory(at: capLibRoot, withIntermediateDirectories: true)
        let capPhotoURL = capLibRoot.appendingPathComponent("caption_test.png")
        try FileManager.default.copyItem(at: checkerURL, to: capPhotoURL)

        let capCatalog = try CatalogStore(libraryRoot: capLibRoot)
        let capAsset = PhotoAsset(
            relativePath: "caption_test.png",
            fileName: "caption_test.png",
            captureDate: Date(),
            lensModel: "RF24-70mm F2.8 L IS USM",
            focalLength: 24.0,
            width: gridW,
            height: gridH
        )
        try await capCatalog.upsertPhoto(capAsset)

        let expectedCaption = "Canon EOS R5 台北夜景測試 — RF 24-70mm F2.8L"
        try await capCatalog.updateCaption(id: capAsset.id, caption: expectedCaption)

        // Reload catalog from disk to verify SQLite persistence
        let reloadedCatalog = try CatalogStore(libraryRoot: capLibRoot)
        let reloadedPhotos = try await reloadedCatalog.loadAllPhotos()
        guard let reloadedAsset = reloadedPhotos.first(where: { $0.id == capAsset.id }) else {
            check(false, "Reloaded catalog missing caption test asset")
            return
        }
        check(reloadedAsset.caption == expectedCaption,
              "Reloaded caption mismatch (expected '\(expectedCaption)', got '\(reloadedAsset.caption)')")

        let exportDir = dir.appendingPathComponent("CaptionExports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let exportedJPEG = try ImagePipeline.shared.export(
            asset: reloadedAsset,
            sourceURL: capPhotoURL,
            options: ExportOptions(
                format: .sdrJPEG,
                sizePreset: .small,
                jpegQuality: 0.9,
                destinationDirectory: exportDir
            )
        )
        guard let imgSrc = CGImageSourceCreateWithURL(exportedJPEG as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(imgSrc, 0, nil) as? [CFString: Any] else {
            check(false, "Failed to read metadata properties from exported JPEG")
            return
        }
        let iptcCaption = (props[kCGImagePropertyIPTCDictionary] as? [CFString: Any])?[kCGImagePropertyIPTCCaptionAbstract] as? String
        let tiffDesc = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFImageDescription] as? String
        print("   Caption export OK: IPTC='\(iptcCaption ?? "nil")', TIFF='\(tiffDesc ?? "nil")'")
        check(iptcCaption == expectedCaption,
              "Exported JPEG kCGImagePropertyIPTCCaptionAbstract mismatch (got '\(iptcCaption ?? "nil")')")
        check(tiffDesc == expectedCaption,
              "Exported JPEG kCGImagePropertyTIFFImageDescription mismatch (got '\(tiffDesc ?? "nil")')")
    }

    static func verifyHueRotationAndBackwardCompat(tempRoot: URL) throws {
        // 17a. Backward-compatible EditParameters decoding when "hueRotation" is missing from JSON
        var legacyJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(EditParameters())) as! [String: Any]
        legacyJSON.removeValue(forKey: "hueRotation")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let decodedLegacy = try JSONDecoder().decode(EditParameters.self, from: legacyData)
        check(decodedLegacy.hueRotation == 0.0,
              "Legacy EditParameters JSON without hueRotation must decode with hueRotation == 0.0 (got \(decodedLegacy.hueRotation))")

        var roundTripEdits = EditParameters()
        roundTripEdits.hueRotation = -45.0
        let decodedRT = try JSONDecoder().decode(EditParameters.self, from: JSONEncoder().encode(roundTripEdits))
        check(abs(decodedRT.hueRotation - (-45.0)) < 1e-6,
              "hueRotation must round-trip through Codable (got \(decodedRT.hueRotation))")
        print("   Backward-compatible hueRotation JSON decoding OK")

        // 17b. hasToneColorOrStyleEdits flag
        let cleanEdits = EditParameters()
        check(!cleanEdits.hasToneColorOrStyleEdits, "Default EditParameters must have hasToneColorOrStyleEdits == false")
        var hueOnlyEdits = EditParameters()
        hueOnlyEdits.hueRotation = 30.0
        check(hueOnlyEdits.hasToneColorOrStyleEdits,
              "hasToneColorOrStyleEdits must be true when only hueRotation = 30.0 is set")
        let resetEdits = ImagePipeline.shared.resetToneAndColor(preservingGeometryFrom: hueOnlyEdits)
        check(resetEdits.hueRotation == 0.0,
              "resetToneAndColor must reset hueRotation to 0.0 (got \(resetEdits.hueRotation))")
        print("   hasToneColorOrStyleEdits & resetToneAndColor OK")

        // 17c. Hue rotation = 120° on saturated red shifts color cleanly toward green/blue
        let dir = tempRoot.appendingPathComponent("HueRotationVerify", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let redImg = CIImage(color: CIColor(red: 0.90, green: 0.15, blue: 0.12))
            .cropped(to: CGRect(x: 0, y: 0, width: 128, height: 128))
        let redURL = dir.appendingPathComponent("saturated_red.png")
        try ImagePipeline.shared.context.writePNGRepresentation(
            of: redImg,
            to: redURL,
            format: .RGBA8,
            colorSpace: srgb,
            options: [:]
        )

        var baseEdits = EditParameters()
        baseEdits.sharpness = 0.0
        baseEdits.lensCorrectionEnabled = false

        var rot120Edits = baseEdits
        rot120Edits.hueRotation = 120.0

        guard let baseCI = ImagePipeline.shared.renderCIImage(from: redURL, edits: baseEdits, maxLongEdge: 128, hdrEnabled: false),
              let rotCI = ImagePipeline.shared.renderCIImage(from: redURL, edits: rot120Edits, maxLongEdge: 128, hdrEnabled: false) else {
            check(false, "renderCIImage returned nil for hue rotation verification")
            return
        }

        func sampleCenterRGB(_ ci: CIImage) -> (r: Double, g: Double, b: Double) {
            let ext = ci.extent.integral
            let cx = Int(ext.midX)
            let cy = Int(ext.midY)
            var rgba = [UInt8](repeating: 0, count: 4)
            ImagePipeline.shared.context.render(
                ci,
                toBitmap: &rgba,
                rowBytes: 4,
                bounds: CGRect(x: cx, y: cy, width: 1, height: 1),
                format: .RGBA8,
                colorSpace: srgb
            )
            return (Double(rgba[0]) / 255.0, Double(rgba[1]) / 255.0, Double(rgba[2]) / 255.0)
        }

        let baseRGB = sampleCenterRGB(baseCI)
        let rotRGB = sampleCenterRGB(rotCI)
        print(String(format: "   Hue +120° on red: base=(%.2f, %.2f, %.2f) -> rotated=(%.2f, %.2f, %.2f)",
                     baseRGB.r, baseRGB.g, baseRGB.b, rotRGB.r, rotRGB.g, rotRGB.b))
        check(baseRGB.r > baseRGB.g + 0.3 && baseRGB.r > baseRGB.b + 0.3,
              "Baseline red image must be predominantly red")
        check((rotRGB.g > rotRGB.r + 0.15 || rotRGB.b > rotRGB.r + 0.15),
              "hueRotation = 120° on saturated red must shift dominant channel to green/blue (got r=\(rotRGB.r), g=\(rotRGB.g), b=\(rotRGB.b))")

        // 17d. Hue rotation = 120° preserves HDR headroom (hasHDRContent == true) on an HDR input
        let hdrBase = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 256, y: 0),
            "inputColor0": CIColor(red: 0.20, green: 0.05, blue: 0.05),
            "inputColor1": CIColor(red: 0.95, green: 0.35, blue: 0.25)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 256, height: 160))
        let hdrLinear = hdrBase.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.8])
        let sdrToneMap = CIFilter(name: "CIToneMapHeadroom", parameters: [
            kCIInputImageKey: hdrLinear,
            "inputSourceHeadroom": 4.0,
            "inputTargetHeadroom": 1.0
        ])!.outputImage!
        let hdrURL = dir.appendingPathComponent("hdr_hue_source.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: sdrToneMap,
            to: hdrURL,
            colorSpace: ImagePipeline.shared.displayP3ColorSpace,
            options: [
                CIImageRepresentationOption.hdrImage: hdrLinear,
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95
            ]
        )

        var hdrHueEdits = EditParameters()
        hdrHueEdits.hueRotation = 120.0
        let hdrHueHist = ImagePipeline.shared.computeHistogram(from: hdrURL, edits: hdrHueEdits)
        print(String(format: "   HDR +120° hue rotation: hasHDR=%@, peak=+%.2f EV",
                     String(hdrHueHist.hasHDRContent), hdrHueHist.peakHeadroomStops))
        check(hdrHueHist.hasHDRContent && hdrHueHist.peakHeadroomStops > 0.2,
              "hueRotation = 120° must preserve HDR headroom (hasHDR=\(hdrHueHist.hasHDRContent), peak=\(hdrHueHist.peakHeadroomStops))")
    }

    static func verifySelectiveSyncAndFastHashMapImport(tempRoot: URL) async throws {
        // 18a. Version check
        check(AppInfo.version == "0.8.1", "AppInfo.version must be 0.8.1 (got \(AppInfo.version))")

        // 18b. EditSyncOptions.defaultLightAndColor & EditParameters.applying(_:options:)
        let defaultOpts = EditSyncOptions.defaultLightAndColor
        check(defaultOpts.light && defaultOpts.color && defaultOpts.styleAndLook,
              "defaultLightAndColor must enable light, color, and styleAndLook")
        check(!defaultOpts.levelsAndCurves && !defaultOpts.detailAndHDR && !defaultOpts.geometryAndCrop && !defaultOpts.aiEdits,
              "defaultLightAndColor must disable levelsAndCurves, detailAndHDR, geometryAndCrop, and aiEdits")

        var source = EditParameters()
        source.exposure = 0.85
        source.highlights = 0.40
        source.temperatureShift = 650.0
        source.hueRotation = 22.0
        source.selectedLook = .leicaClassic
        source.cropRect = NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
        source.rotationDegrees = -4.5
        source.perspectiveVertical = 0.20
        source.aiDenoiseStrength = 0.75

        var target = EditParameters()
        let targetCrop = NormalizedRect(x: 0.15, y: 0.20, width: 0.70, height: 0.60)
        target.cropRect = targetCrop
        target.rotationDegrees = 3.25
        target.perspectiveVertical = -0.12
        target.aiDenoiseStrength = 0.30

        let merged = target.applying(source, options: .defaultLightAndColor)
        check(abs(merged.exposure - 0.85) < 1e-6, "Selective sync must copy exposure")
        check(abs(merged.highlights - 0.40) < 1e-6, "Selective sync must copy highlights")
        check(abs(merged.temperatureShift - 650.0) < 1e-6, "Selective sync must copy temperatureShift")
        check(abs(merged.hueRotation - 22.0) < 1e-6, "Selective sync must copy hueRotation")
        check(merged.selectedLook == .leicaClassic, "Selective sync must copy selectedLook")
        check(merged.cropRect == targetCrop, "Selective sync (.defaultLightAndColor) must preserve target cropRect")
        check(abs(merged.rotationDegrees - 3.25) < 1e-6, "Selective sync (.defaultLightAndColor) must preserve target rotationDegrees")
        check(abs(merged.perspectiveVertical - (-0.12)) < 1e-6, "Selective sync (.defaultLightAndColor) must preserve target perspectiveVertical")
        check(abs(merged.aiDenoiseStrength - 0.30) < 1e-6, "Selective sync (.defaultLightAndColor) must preserve target aiDenoiseStrength")

        let mergedAll = target.applying(source, options: .all)
        check(mergedAll.cropRect == source.cropRect && abs(mergedAll.rotationDegrees - (-4.5)) < 1e-6,
              "EditSyncOptions.all must copy cropRect and rotationDegrees")
        print("   Selective Batch Sync OK (copies Light/Color/Style, preserves target cropRect & rotationDegrees)")

        // 18c. Fast O(1) Hash-Map Import Scan on a 20-file batch
        let batchSrc = tempRoot.appendingPathComponent("FastHashMapBatchSrc", isDirectory: true)
        let batchLib = tempRoot.appendingPathComponent("FastHashMapBatchLib", isDirectory: true)
        try FileManager.default.createDirectory(at: batchSrc, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: batchLib, withIntermediateDirectories: true)

        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let baseDate = Date(timeIntervalSince1970: 1_765_400_000)
        for i in 0..<20 {
            let w = 160 + i * 8
            let h = 120 + (i % 5) * 6
            let r = Double((i * 37) % 100) / 100.0
            let g = Double((i * 53 + 20) % 100) / 100.0
            let b = Double((i * 71 + 40) % 100) / 100.0
            let flip = (i % 2 == 0)
            let grad = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: flip ? 0 : Double(w), y: 0),
                "inputPoint1": CIVector(x: flip ? Double(w) : 0, y: Double(h)),
                "inputColor0": CIColor(red: r * 0.4, green: g * 0.4, blue: b * 0.4),
                "inputColor1": CIColor(red: 0.5 + r * 0.5, green: 0.5 + g * 0.5, blue: 0.5 + b * 0.5)
            ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
            let spot = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: Double((i * 41) % w), y: Double((i * 29) % h)),
                "inputRadius0": 8.0,
                "inputRadius1": 45.0,
                "inputColor0": CIColor(red: 1.0 - r * 0.5, green: 1.0 - g * 0.5, blue: 0.9, alpha: 0.9),
                "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
            let combined = spot.composited(over: grad)
            let fileURL = batchSrc.appendingPathComponent(String(format: "BATCH_%02d.jpg", i))
            try ImagePipeline.shared.context.writeJPEGRepresentation(
                of: combined,
                to: fileURL,
                colorSpace: srgb,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85]
            )
            let fileDate = baseDate.addingTimeInterval(Double(i * 15))
            try FileManager.default.setAttributes(
                [.creationDate: fileDate, .modificationDate: fileDate],
                ofItemAtPath: fileURL.path
            )
        }

        let catalog = try CatalogStore(libraryRoot: batchLib)
        let firstScan = PhotoImporter.scanImportCandidates(from: batchSrc, libraryRoot: batchLib)
        check(firstScan.count == 20, "Expected 20 candidates in initial batch scan, got \(firstScan.count)")
        check(firstScan.allSatisfy { !$0.alreadyExists && $0.isSelected },
              "All 20 initial batch files should be new and selected")

        // Import first 10 files via parallel importCandidates
        let firstTen = Array(firstScan.prefix(10))
        let importedTen = try await PhotoImporter.importCandidates(firstTen, into: catalog)
        check(importedTen.count == 10, "Expected 10 imported assets in first half, got \(importedTen.count)")

        // Re-scan all 20 files: first 10 must hit O(1) (fileName, fileSize) exactMetadata skip-ImageIO path
        let rescanStart = CFAbsoluteTimeGetCurrent()
        let secondScan = PhotoImporter.scanImportCandidates(from: batchSrc, libraryRoot: batchLib)
        let rescanMs = (CFAbsoluteTimeGetCurrent() - rescanStart) * 1000.0
        check(secondScan.count == 20, "Expected 20 candidates in rescan, got \(secondScan.count)")

        let skippedExact = secondScan.filter { $0.alreadyExists && !$0.isSelected && $0.duplicateMatch == .exactMetadata }
        let remainingNew = secondScan.filter { !$0.alreadyExists && $0.isSelected && $0.duplicateMatch == .none }
        print(String(format: "   Fast 20-file hash-map rescan: %.1f ms (skippedExact=%d, remainingNew=%d)", rescanMs, skippedExact.count, remainingNew.count))
        check(skippedExact.count == 10, "Expected 10 existing files skipped as .exactMetadata, got \(skippedExact.count)")
        check(remainingNew.count == 10, "Expected 10 new files selected, got \(remainingNew.count)")
        check(rescanMs < 2000.0, "20-file hash-map rescan should be fast (< 2000 ms, got \(rescanMs) ms)")

        // Import remaining 10 files via parallel importCandidates
        let importedRest = try await PhotoImporter.importCandidates(secondScan, into: catalog)
        check(importedRest.count == 10, "Expected 10 remaining assets imported, got \(importedRest.count)")
        let totalInCatalog = try await catalog.loadAllPhotos()
        check(totalInCatalog.count == 20, "Catalog should contain all 20 assets after second import (got \(totalInCatalog.count))")
        print("   Fast O(1) hash-map scan & parallel 20-file batch import OK")
    }

    static func verifyPhase1VisionMasksAndMaintenance(tempRoot: URL) async throws {
        // 19a. Backward-compatible EditParameters decoding without "maskLayers"
        let legacyJSON = #"{"exposure": 0.4, "contrast": 0.1}"#.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(EditParameters.self, from: legacyJSON)
        check(decodedLegacy.maskLayers.isEmpty, "Legacy EditParameters JSON without maskLayers should decode to []")
        check(abs(decodedLegacy.exposure - 0.4) < 0.001, "Legacy exposure should still decode properly")

        // 19b. Local mask rendering: left-half white / right-half black mask with +1.5 EV exposure
        let maskLibRoot = tempRoot.appendingPathComponent("Phase1MaskLib", isDirectory: true)
        let masksDir = VisionMaskService.masksDirectory(for: maskLibRoot)
        try FileManager.default.createDirectory(at: masksDir, withIntermediateDirectories: true)

        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let photoURL = tempRoot.appendingPathComponent("phase1_mask_test_gray.jpg")
        let imgWidth = 128
        let imgHeight = 64
        let midGray = CIImage(color: CIColor(red: 0.25, green: 0.25, blue: 0.25, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: imgWidth, height: imgHeight))
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: midGray,
            to: photoURL,
            colorSpace: srgb,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95]
        )

        let leftWhite = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: imgWidth / 2, height: imgHeight))
        let rightBlack = CIImage(color: .black).cropped(to: CGRect(x: imgWidth / 2, y: 0, width: imgWidth / 2, height: imgHeight))
        let splitMask = leftWhite.composited(over: rightBlack).cropped(to: CGRect(x: 0, y: 0, width: imgWidth, height: imgHeight))
        let activeMaskFile = "active_split_mask.png"
        try VisionMaskService.saveMaskCIImage(splitMask, fileName: activeMaskFile, in: masksDir)

        var edits = EditParameters()
        let layer = MaskLayerConfig(
            name: "主體",
            kind: .subject,
            maskFileName: activeMaskFile,
            feather: 0.0,
            invert: false,
            opacity: 1.0,
            enabled: true,
            tone: LocalToneParameters(exposure: 1.5)
        )
        edits.maskLayers = [layer]

        guard let rendered = ImagePipeline.shared.renderCIImage(
            from: photoURL,
            edits: edits,
            maxLongEdge: 256,
            hdrEnabled: false,
            maskDirectory: masksDir
        ) else {
            check(false, "renderCIImage with maskDirectory returned nil")
            return
        }

        let extent = rendered.extent.integral
        let w = Int(extent.width)
        let h = Int(extent.height)
        var buf = [Float](repeating: 0, count: w * h * 4)
        ImagePipeline.shared.context.render(
            rendered,
            toBitmap: &buf,
            rowBytes: w * 4 * MemoryLayout<Float>.size,
            bounds: extent,
            format: .RGBAf,
            colorSpace: nil
        )

        var leftSum = 0.0
        var leftCount = 0
        var rightSum = 0.0
        var rightCount = 0
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                let luma = 0.2126 * Double(buf[idx]) + 0.7152 * Double(buf[idx + 1]) + 0.0722 * Double(buf[idx + 2])
                if x < w / 3 {
                    leftSum += luma
                    leftCount += 1
                } else if x > (2 * w) / 3 {
                    rightSum += luma
                    rightCount += 1
                }
            }
        }
        let leftMean = leftSum / Double(max(1, leftCount))
        let rightMean = rightSum / Double(max(1, rightCount))
        print(String(format: "   Local mask split luma: left=%.4f, right=%.4f", leftMean, rightMean))
        check(leftMean > rightMean * 1.8, "Left half (mask=white, +1.5 EV) should be significantly brighter than right half (mask=black)")

        // 19c. LibraryMaintenance preserves referenced mask PNGs and removes orphaned mask PNGs
        let maskCatalog = try CatalogStore(libraryRoot: maskLibRoot)
        let asset = PhotoAsset(
            relativePath: photoURL.lastPathComponent,
            fileName: photoURL.lastPathComponent,
            captureDate: Date(),
            width: imgWidth,
            height: imgHeight,
            edits: edits
        )
        try await maskCatalog.upsertPhoto(asset)

        let orphanMaskFile = "orphan_unused_mask.png"
        try VisionMaskService.saveMaskCIImage(splitMask, fileName: orphanMaskFile, in: masksDir)

        let activeURL = masksDir.appendingPathComponent(activeMaskFile)
        let orphanURL = masksDir.appendingPathComponent(orphanMaskFile)
        check(FileManager.default.fileExists(atPath: activeURL.path), "Active mask PNG should exist before cleanup")
        check(FileManager.default.fileExists(atPath: orphanURL.path), "Orphan mask PNG should exist before cleanup")

        let cleanupReport = await LibraryMaintenance.cleanupOrphanedArtifacts(in: maskCatalog)
        check(FileManager.default.fileExists(atPath: activeURL.path), "Active mask PNG must be preserved after cleanup")
        check(!FileManager.default.fileExists(atPath: orphanURL.path), "Orphan mask PNG must be removed by cleanup")
        check(cleanupReport.removedFiles >= 1, "Cleanup report should record removed orphan mask file")
        print("   Phase 1 backward compatibility, local mask rendering & orphan cleanup OK")
    }

    static func verifyPhase2LensBlurAndModelRegistry(tempRoot: URL) throws {
        // 20a. LensBlurConfig backward-compatible JSON decoding
        let legacyJSON = #"{"exposure": 0.25, "contrast": 0.15}"#.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(EditParameters.self, from: legacyJSON)
        check(!decodedLegacy.lensBlur.enabled, "Legacy EditParameters JSON without lensBlur should decode enabled == false")
        check(decodedLegacy.hasToneColorOrStyleEdits && abs(decodedLegacy.exposure - 0.25) < 0.001,
              "Legacy exposure should still decode cleanly")

        // 20b. DepthBlurEngine + ImagePipeline on a high-frequency checkerboard image (preserving dimensions & HDR)
        let w = 256
        let h = 192
        let checker = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputCenter": CIVector(x: 128, y: 96),
            "inputColor0": CIColor(red: 0.95, green: 0.95, blue: 0.95),
            "inputColor1": CIColor(red: 0.05, green: 0.05, blue: 0.05),
            "inputWidth": 12.0,
            "inputSharpness": 1.0
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        let hdrChecker = checker.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.2])
        let sdrChecker = CIFilter(name: "CIToneMapHeadroom", parameters: [
            kCIInputImageKey: hdrChecker,
            "inputSourceHeadroom": 3.0,
            "inputTargetHeadroom": 1.0
        ])!.outputImage!

        let checkerURL = tempRoot.appendingPathComponent("phase2_lens_blur_checker.jpg")
        try ImagePipeline.shared.context.writeJPEGRepresentation(
            of: sdrChecker,
            to: checkerURL,
            colorSpace: ImagePipeline.shared.displayP3ColorSpace,
            options: [
                CIImageRepresentationOption.hdrImage: hdrChecker,
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95
            ]
        )

        let sharpEdits = EditParameters()
        var nearFocusEdits = EditParameters()
        nearFocusEdits.lensBlur.enabled = true
        nearFocusEdits.lensBlur.blurAmount = 0.8
        nearFocusEdits.lensBlur.focusDepth = 0.1

        var farFocusEdits = EditParameters()
        farFocusEdits.lensBlur.enabled = true
        farFocusEdits.lensBlur.blurAmount = 0.8
        farFocusEdits.lensBlur.focusDepth = 0.9

        guard let sharpCI = ImagePipeline.shared.renderCIImage(from: checkerURL, edits: sharpEdits, maxLongEdge: 256, hdrEnabled: true),
              let nearCI = ImagePipeline.shared.renderCIImage(from: checkerURL, edits: nearFocusEdits, maxLongEdge: 256, hdrEnabled: true),
              let farCI = ImagePipeline.shared.renderCIImage(from: checkerURL, edits: farFocusEdits, maxLongEdge: 256, hdrEnabled: true) else {
            check(false, "renderCIImage returned nil during Phase 2 lens blur verification")
            return
        }

        let sharpExt = sharpCI.extent.integral
        let nearExt = nearCI.extent.integral
        let farExt = farCI.extent.integral
        check(sharpExt.size == nearExt.size && sharpExt.size == farExt.size,
              "Lens blur must preserve image dimensions (sharp=\(sharpExt.size), near=\(nearExt.size), far=\(farExt.size))")

        func renderFloatRGBA(_ ci: CIImage, extent: CGRect) -> [Float] {
            let rw = Int(extent.width)
            let rh = Int(extent.height)
            var buf = [Float](repeating: 0, count: rw * rh * 4)
            ImagePipeline.shared.context.render(
                ci,
                toBitmap: &buf,
                rowBytes: rw * 4 * MemoryLayout<Float>.size,
                bounds: extent,
                format: .RGBAf,
                colorSpace: nil
            )
            return buf
        }

        let sharpBuf = renderFloatRGBA(sharpCI, extent: sharpExt)
        let nearBuf = renderFloatRGBA(nearCI, extent: nearExt)
        let farBuf = renderFloatRGBA(farCI, extent: farExt)

        func meanAbsDiff(_ a: [Float], _ b: [Float]) -> Double {
            let count = min(a.count, b.count) / 4
            var total = 0.0
            for i in 0..<count {
                let dr = abs(Double(a[i * 4]) - Double(b[i * 4]))
                let dg = abs(Double(a[i * 4 + 1]) - Double(b[i * 4 + 1]))
                let db = abs(Double(a[i * 4 + 2]) - Double(b[i * 4 + 2]))
                total += (dr + dg + db) / 3.0
            }
            return total / Double(max(1, count))
        }

        let nearDiff = meanAbsDiff(sharpBuf, nearBuf)
        let farDiff = meanAbsDiff(sharpBuf, farBuf)
        let nearMaxVal = nearBuf.max() ?? 0
        let farMaxVal = farBuf.max() ?? 0
        print(String(format: "   Lens blur checkerboard (ImagePipeline): nearMeanDiff=%.4f (max=%.2f), farMeanDiff=%.4f (max=%.2f)",
                     nearDiff, nearMaxVal, farDiff, farMaxVal))
        check(max(nearDiff, farDiff) > 0.01 && abs(farDiff - nearDiff) > 0.01,
              "ImagePipeline lens blur must respond to focusDepth and differ measurably from sharp (near=\(nearDiff), far=\(farDiff))")
        check(nearMaxVal > 1.0 && farMaxVal > 1.0,
              "Lens blur must preserve HDR headroom > 1.0 (nearMax=\(nearMaxVal), farMax=\(farMaxVal))")

        // Also verify DepthBlurEngine.applyLensBlur directly with a 0..1 depth gradient for both near (0.1) and far (0.9) focus
        let depthGrad = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: Double(sharpExt.width), y: 0),
            "inputColor0": CIColor(red: 0.0, green: 0.0, blue: 0.0),
            "inputColor1": CIColor(red: 1.0, green: 1.0, blue: 1.0)
        ])!.outputImage!.cropped(to: sharpExt)
        let gradNearCI = DepthBlurEngine.applyLensBlur(
            to: sharpCI,
            depthMap: depthGrad,
            config: nearFocusEdits.lensBlur,
            context: ImagePipeline.shared.context
        )
        let gradFarCI = DepthBlurEngine.applyLensBlur(
            to: sharpCI,
            depthMap: depthGrad,
            config: farFocusEdits.lensBlur,
            context: ImagePipeline.shared.context
        )
        let gradNearDiff = meanAbsDiff(sharpBuf, renderFloatRGBA(gradNearCI, extent: sharpExt))
        let gradFarDiff = meanAbsDiff(sharpBuf, renderFloatRGBA(gradFarCI, extent: sharpExt))
        print(String(format: "   Lens blur gradient (DepthBlurEngine): nearMeanDiff=%.4f, farMeanDiff=%.4f",
                     gradNearDiff, gradFarDiff))
        check(gradNearDiff > 0.01 && gradFarDiff > 0.01,
              "Both near-focus (0.1) and far-focus (0.9) must blur out-of-focus regions (near=\(gradNearDiff), far=\(gradFarDiff))")

        // 20c. ModelRegistry completeness & non-empty license/hardware
        check(!ModelRegistry.allModels.isEmpty, "ModelRegistry.allModels must be non-empty")
        for spec in ModelRegistry.allModels {
            check(!spec.license.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  "Model \(spec.id) must have a non-empty license")
            check(!spec.hardware.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  "Model \(spec.id) must have a non-empty hardware")
        }
        print("   Phase 2 LensBlurConfig, DepthBlurEngine HDR bokeh & ModelRegistry (\(ModelRegistry.allModels.count) models) OK")
    }

    static func verifyPhase3And4InpaintSimilarAndSuperRes(tempRoot: URL) throws {
        // 21a. InpaintTier & EditParameters backward-compatible decoding + round-trip
        let legacyJSON = """
        {
            "exposure": 0.45,
            "contrast": 1.1
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(EditParameters.self, from: legacyJSON)
        check(decodedLegacy.inpaintTier == .fine, "Legacy EditParameters should default inpaintTier to .fine")
        check(decodedLegacy.inpaintPrompt.isEmpty, "Legacy EditParameters should default inpaintPrompt to empty")
        check(decodedLegacy.inpaintSeed == 0, "Legacy EditParameters should default inpaintSeed to 0")

        var genEdits = EditParameters()
        genEdits.inpaintTier = .generative
        genEdits.inpaintPrompt = "clean grass background"
        genEdits.inpaintSeed = 4242
        let encodedGen = try JSONEncoder().encode(genEdits)
        let decodedGen = try JSONDecoder().decode(EditParameters.self, from: encodedGen)
        check(decodedGen.inpaintTier == .generative, "Round-trip inpaintTier should preserve .generative")
        check(decodedGen.inpaintPrompt == "clean grass background", "Round-trip inpaintPrompt mismatch")
        check(decodedGen.inpaintSeed == 4242, "Round-trip inpaintSeed mismatch")

        // 21b. SimilarPhotoIndexer (VNGenerateImageFeaturePrintRequest)
        let ctx = ImagePipeline.shared.context
        let extent640 = CGRect(x: 0, y: 0, width: 640, height: 480)

        let baseGradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 640, y: 480),
            "inputColor0": CIColor(red: 0.15, green: 0.35, blue: 0.85),
            "inputColor1": CIColor(red: 0.90, green: 0.60, blue: 0.20)
        ])!.outputImage!.cropped(to: extent640)

        let nearIdenticalCI = baseGradient.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 0.08]).cropped(to: extent640)

        let checker = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputCenter": CIVector(x: 320, y: 240),
            "inputColor0": CIColor(red: 0.02, green: 0.02, blue: 0.02),
            "inputColor1": CIColor(red: 0.98, green: 0.98, blue: 0.98),
            "inputWidth": 28.0,
            "inputSharpness": 1.0
        ])!.outputImage!.cropped(to: extent640)

        guard let cgA = ctx.createCGImage(baseGradient, from: extent640),
              let cgB = ctx.createCGImage(nearIdenticalCI, from: extent640),
              let cgC = ctx.createCGImage(checker, from: extent640) else {
            check(false, "Failed to render CGImages for SimilarPhotoIndexer verification")
            return
        }

        let indexer = SimilarPhotoIndexer.shared
        guard let fpA = indexer.computeFeaturePrint(for: cgA),
              let fpB = indexer.computeFeaturePrint(for: cgB),
              let fpC = indexer.computeFeaturePrint(for: cgC) else {
            check(false, "SimilarPhotoIndexer.computeFeaturePrint returned nil")
            return
        }

        guard let distNear = indexer.computeDistance(between: fpA, and: fpB),
              let distDistinct = indexer.computeDistance(between: fpA, and: fpC) else {
            check(false, "SimilarPhotoIndexer.computeDistance returned nil")
            return
        }

        print(String(format: "   SimilarPhotoIndexer distances: near=%.4f, distinct=%.4f", distNear, distDistinct))
        check(distNear < distDistinct, "Near-identical images must have smaller feature distance than distinct images (\(distNear) vs \(distDistinct))")

        // 21c. SuperResScale.x2 export (640x480 -> 1280x960)
        let superResInputURL = tempRoot.appendingPathComponent("superres_input_640x480.png")
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        try ctx.writePNGRepresentation(of: baseGradient, to: superResInputURL, format: .RGBA8, colorSpace: srgb, options: [:])

        let srAsset = PhotoAsset(
            relativePath: "superres_input_640x480.png",
            fileName: "superres_input_640x480.png",
            captureDate: Date(),
            width: 640,
            height: 480
        )
        let exportDir = tempRoot.appendingPathComponent("superres_exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        let srOptions = ExportOptions(
            format: .png8,
            sizePreset: .large,
            superResScale: .x2,
            destinationDirectory: exportDir
        )
        let exportedURL = try ImagePipeline.shared.export(asset: srAsset, sourceURL: superResInputURL, options: srOptions)
        guard let imgSource = CGImageSourceCreateWithURL(exportedURL as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(imgSource, 0, nil) as? [CFString: Any],
              let outW = props[kCGImagePropertyPixelWidth] as? Int,
              let outH = props[kCGImagePropertyPixelHeight] as? Int else {
            check(false, "Failed to read exported 2x super-res image dimensions")
            return
        }
        print("   SuperResScale.x2 export dimensions: \(outW)x\(outH) (from 640x480)")
        check(outW == 1280 && outH == 960, "SuperResScale.x2 export must produce 1280x960, got \(outW)x\(outH)")
        print("   Phase 3 & 4 InpaintTier, SimilarPhotoIndexer & SuperResScale 2x export OK")
    }

    static func verifyDiskProxyCacheAndLRUBudget(tempRoot: URL) async throws {
        check(ImagePipeline.cacheLimitUserDefaultsKey == "VividStudio.CacheLimitGB", "CacheLimitGB key mismatch")
        check(ImagePipeline.defaultCacheLimitGB == 2.0, "Default cache limit should be 2.0 GB")

        let ctx = ImagePipeline.shared.context
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let superResInputURL = tempRoot.appendingPathComponent("superres_input_640x480.png")

        let proxyCacheTestDir = tempRoot.appendingPathComponent("proxy_cache_roundtrip", isDirectory: true)
        try FileManager.default.createDirectory(at: proxyCacheTestDir, withIntermediateDirectories: true)

        ImagePipeline.shared.clearCache()
        ImagePipeline.shared.configureDiskProxyCache(directory: proxyCacheTestDir)
        defer {
            ImagePipeline.shared.configureDiskProxyCache(directory: nil)
        }

        let neutralEdits = EditParameters()
        guard let initialProxyCI = ImagePipeline.shared.renderProxyCIImage(
            from: superResInputURL,
            edits: neutralEdits,
            maxLongEdge: 320,
            hdrEnabled: true
        ) else {
            check(false, "renderProxyCIImage returned nil on initial decode")
            return
        }

        let proxyW = Int(initialProxyCI.extent.width.rounded())
        let proxyH = Int(initialProxyCI.extent.height.rounded())
        check(proxyW == 320 && proxyH == 240, "Expected 320x240 proxy extent, got \(proxyW)x\(proxyH)")

        let proxyBytesPerRow = proxyW * 4
        var initialPixels = [UInt8](repeating: 0, count: proxyBytesPerRow * proxyH)
        initialPixels.withUnsafeMutableBytes { buf in
            ctx.render(
                initialProxyCI,
                toBitmap: buf.baseAddress!,
                rowBytes: proxyBytesPerRow,
                bounds: CGRect(x: 0, y: 0, width: proxyW, height: proxyH),
                format: .RGBA8,
                colorSpace: srgb
            )
        }

        var proxyFiles: [URL] = []
        for _ in 0..<60 {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: proxyCacheTestDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            proxyFiles = contents.filter { $0.pathExtension == "r5proxy" }
            if !proxyFiles.isEmpty { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        check(proxyFiles.count == 1, "Expected 1 .r5proxy file written to disk, found \(proxyFiles.count)")

        // Clear RAM baseCache and re-load from .r5proxy disk cache
        ImagePipeline.shared.clearCache()
        guard let reloadedProxyCI = ImagePipeline.shared.renderProxyCIImage(
            from: superResInputURL,
            edits: neutralEdits,
            maxLongEdge: 320,
            hdrEnabled: true
        ) else {
            check(false, "renderProxyCIImage returned nil when loading from .r5proxy disk cache")
            return
        }

        let reloadedW = Int(reloadedProxyCI.extent.width.rounded())
        let reloadedH = Int(reloadedProxyCI.extent.height.rounded())
        check(reloadedW == proxyW && reloadedH == proxyH, "Disk proxy extent mismatch: \(reloadedW)x\(reloadedH) vs \(proxyW)x\(proxyH)")

        var reloadedPixels = [UInt8](repeating: 0, count: proxyBytesPerRow * proxyH)
        reloadedPixels.withUnsafeMutableBytes { buf in
            ctx.render(
                reloadedProxyCI,
                toBitmap: buf.baseAddress!,
                rowBytes: proxyBytesPerRow,
                bounds: CGRect(x: 0, y: 0, width: proxyW, height: proxyH),
                format: .RGBA8,
                colorSpace: srgb
            )
        }

        var maxChannelDiff = 0
        for i in 0..<initialPixels.count {
            let diff = abs(Int(initialPixels[i]) - Int(reloadedPixels[i]))
            if diff > maxChannelDiff { maxChannelDiff = diff }
        }
        print("   .r5proxy disk cache round-trip max RGBA8 channel diff: \(maxChannelDiff)")
        check(maxChannelDiff <= 1, "Disk proxy round-trip pixel parity failed (max diff \(maxChannelDiff))")

        // 22b. LibraryMaintenance.enforceCacheBudget LRU eviction
        let budgetLibRoot = tempRoot.appendingPathComponent("cache_budget_lib", isDirectory: true)
        let budgetCatalog = try CatalogStore(libraryRoot: budgetLibRoot)
        let proxiesDir = await budgetCatalog.proxiesDirectory
        try FileManager.default.createDirectory(at: proxiesDir, withIntermediateDirectories: true)

        let dummyPayload = Data(repeating: 0x5A, count: 4096)
        let now = Date()
        let dummySpecs: [(name: String, ageSeconds: TimeInterval)] = [
            ("proxy_oldest.r5proxy", -400),
            ("proxy_second.r5proxy", -300),
            ("proxy_third.r5proxy", -200),
            ("proxy_newest.r5proxy", -100)
        ]
        for spec in dummySpecs {
            let fileURL = proxiesDir.appendingPathComponent(spec.name)
            try dummyPayload.write(to: fileURL)
            let stamp = now.addingTimeInterval(spec.ageSeconds)
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: fileURL.path)
        }

        let budgetReport = await LibraryMaintenance.enforceCacheBudget(in: budgetCatalog, maxBytes: 9000)
        let oldestURL = proxiesDir.appendingPathComponent("proxy_oldest.r5proxy")
        let newestURL = proxiesDir.appendingPathComponent("proxy_newest.r5proxy")
        print("   LRU eviction removed \(budgetReport.removedFiles) files, remaining cache=\(budgetReport.totalCacheBytes) bytes")
        check(budgetReport.removedFiles >= 2, "Expected at least 2 LRU files evicted, got \(budgetReport.removedFiles)")
        check(budgetReport.totalCacheBytes <= 9000, "Remaining cache \(budgetReport.totalCacheBytes) exceeds 9000 byte budget")
        check(!FileManager.default.fileExists(atPath: oldestURL.path), "Oldest proxy file must be evicted")
        check(FileManager.default.fileExists(atPath: newestURL.path), "Newest proxy file must be retained")
        print("   Disk Proxy Cache & LRU Budget Eviction OK")
    }

    static func verifySDRAwareAutoStyle(tempRoot: URL) throws {
        let ctx = ImagePipeline.shared.context
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let w = 256
        let h = 256
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        // Bright high-contrast scene: 65% dark shadows (~0.10 sRGB) + 35% bright highlights (~0.88-0.94 sRGB)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                let isBrightSky = y < Int(Double(h) * 0.35)
                if isBrightSky {
                    let v: UInt8 = ((x + y) % 3 == 0) ? 240 : 226 // ~0.89 - 0.94 sRGB
                    pixels[idx] = v
                    pixels[idx + 1] = v
                    pixels[idx + 2] = min(255, v + 4)
                    pixels[idx + 3] = 255
                } else {
                    let v: UInt8 = ((x + y) % 4 == 0) ? 32 : 24 // ~0.09 - 0.13 sRGB
                    pixels[idx] = v
                    pixels[idx + 1] = v
                    pixels[idx + 2] = v + 2
                    pixels[idx + 3] = 255
                }
            }
        }

        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let cgImg = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!

        let brightHCURL = tempRoot.appendingPathComponent("bright_high_contrast_sdr_test.png")
        let ciBright = CIImage(cgImage: cgImg)
        try ctx.writePNGRepresentation(of: ciBright, to: brightHCURL, format: .RGBA8, colorSpace: srgb, options: [:])

        let baseEdits = EditParameters()
        let hdrResult = ImagePipeline.shared.computeAIRecommendedEdits(
            from: brightHCURL,
            currentEdits: baseEdits,
            hdrEnabled: true
        )
        let sdrResult = ImagePipeline.shared.computeAIRecommendedEdits(
            from: brightHCURL,
            currentEdits: baseEdits,
            hdrEnabled: false
        )

        print("   HDR AI exposure=\(hdrResult.edits.exposure), highlights=\(hdrResult.edits.highlights), whites=\(hdrResult.edits.whites)")
        print("   SDR AI exposure=\(sdrResult.edits.exposure), highlights=\(sdrResult.edits.highlights), whites=\(sdrResult.edits.whites)")

        check(
            sdrResult.edits.exposure <= hdrResult.edits.exposure &&
            (sdrResult.edits.exposure < hdrResult.edits.exposure || sdrResult.edits.highlights >= hdrResult.edits.highlights),
            "SDR Auto Style must cap exposure lower and/or apply stronger highlight recovery than HDR"
        )
        check(sdrResult.summary.contains("SDR 防過曝"), "SDR summary should mention SDR 防過曝, got: \(sdrResult.summary)")
        check(hdrResult.summary.contains("HDR"), "HDR summary should mention HDR, got: \(hdrResult.summary)")

        guard let renderedSDR = ImagePipeline.shared.renderCIImage(
            from: brightHCURL,
            edits: sdrResult.edits,
            maxLongEdge: 256,
            hdrEnabled: false
        ) else {
            check(false, "renderCIImage returned nil for SDR-recommended edits")
            return
        }

        let rw = Int(renderedSDR.extent.width.rounded())
        let rh = Int(renderedSDR.extent.height.rounded())
        var outBytes = [UInt8](repeating: 0, count: rw * rh * 4)
        outBytes.withUnsafeMutableBytes { buf in
            ctx.render(
                renderedSDR,
                toBitmap: buf.baseAddress!,
                rowBytes: rw * 4,
                bounds: CGRect(x: 0, y: 0, width: rw, height: rh),
                format: .RGBA8,
                colorSpace: srgb
            )
        }

        var lumas: [Double] = []
        lumas.reserveCapacity(rw * rh)
        for i in stride(from: 0, to: outBytes.count, by: 4) {
            let r = Double(outBytes[i]) / 255.0
            let g = Double(outBytes[i + 1]) / 255.0
            let b = Double(outBytes[i + 2]) / 255.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            lumas.append(luma)
        }
        lumas.sort()
        let p95Index = min(lumas.count - 1, Int(Double(lumas.count) * 0.95))
        let renderedSDRP95 = lumas[p95Index]
        print(String(format: "   Rendered SDR AI p95 luma: %.4f (limit < 0.96)", renderedSDRP95))
        check(renderedSDRP95 < 0.96, "Rendered SDR p95 luma \(renderedSDRP95) exceeded clipping threshold 0.96")

        let sdrLookResult = ImagePipeline.shared.applyAdaptiveMasterLook(
            .natural,
            from: brightHCURL,
            currentEdits: baseEdits,
            hdrEnabled: false
        )
        check(sdrLookResult.edits.exposure <= hdrResult.edits.exposure + 0.05, "applyAdaptiveMasterLook in SDR should respect SDR exposure cap")
        print("   SDR-Aware Auto Style OK")
    }

    static func verifyCR3ImportFilterAndVicLearner(tempRoot: URL) throws {
        // 24a. ImportExtensionFilter.cr3Only vs .allSupported vs nil
        let filterSrcDir = tempRoot.appendingPathComponent("CR3FilterSrc", isDirectory: true)
        let filterLibDir = tempRoot.appendingPathComponent("CR3FilterLib", isDirectory: true)
        try FileManager.default.createDirectory(at: filterSrcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: filterLibDir, withIntermediateDirectories: true)

        let cr3File = filterSrcDir.appendingPathComponent("A.CR3")
        let jpgFile = filterSrcDir.appendingPathComponent("B.JPG")
        try Data("mock-cr3-payload".utf8).write(to: cr3File)
        try Data("mock-jpg-payload".utf8).write(to: jpgFile)

        let cr3OnlyCandidates = PhotoImporter.scanImportCandidates(
            from: filterSrcDir,
            libraryRoot: filterLibDir,
            extensionFilter: .cr3Only
        )
        check(cr3OnlyCandidates.count == 1 && cr3OnlyCandidates[0].sourceURL.lastPathComponent == "A.CR3",
              "Expected only A.CR3 under .cr3Only, got \(cr3OnlyCandidates.map { $0.sourceURL.lastPathComponent })")

        let allSupportedCandidates = PhotoImporter.scanImportCandidates(
            from: filterSrcDir,
            libraryRoot: filterLibDir,
            extensionFilter: .allSupported
        )
        let allNames = Set(allSupportedCandidates.map { $0.sourceURL.lastPathComponent })
        check(allSupportedCandidates.count == 2 && allNames == ["A.CR3", "B.JPG"],
              "Expected A.CR3 and B.JPG under .allSupported, got \(allNames)")

        let defaultNilCandidates = PhotoImporter.scanImportCandidates(
            from: filterSrcDir,
            libraryRoot: filterLibDir,
            allowedExtensions: nil
        )
        check(defaultNilCandidates.count == 2,
              "Expected 2 candidates when allowedExtensions is nil, got \(defaultNilCandidates.count)")
        print("   ImportExtensionFilter (.cr3Only vs .allSupported vs nil) OK")

        // 24b. VicPreferenceLearner EMA & persistence across reload
        let learnerURL = tempRoot.appendingPathComponent("vic_learned_profile_test.json")
        let learner = VicPreferenceLearner(storageURL: learnerURL)
        check(learner.totalSamples == 0, "Fresh temp VicPreferenceLearner must start with 0 samples")

        var baseline = EditParameters()
        baseline.exposure = 0.2
        baseline.temperatureShift = 0.0

        var tweaked = baseline
        tweaked.exposure += 0.4
        tweaked.temperatureShift += 250.0

        for _ in 0..<3 {
            learner.recordUserAdjustment(from: baseline, to: tweaked, sceneBucket: "bright")
        }

        let bias = learner.learnedBias(for: "bright")
        print(String(format: "   VicPreferenceLearner after 3 tweaks: samples=%d, exp=%+.3f, temp=%+.1f",
                     bias.sampleCount, bias.exposure, bias.temperatureShift))
        check(bias.sampleCount == 3, "Expected sampleCount == 3, got \(bias.sampleCount)")
        check(bias.exposure > 0.10, "Expected positive exposure bias > 0.10, got \(bias.exposure)")
        check(bias.temperatureShift > 50.0, "Expected positive temperatureShift bias > 50, got \(bias.temperatureShift)")

        let reloadedLearner = VicPreferenceLearner(storageURL: learnerURL)
        let reloadedBias = reloadedLearner.learnedBias(for: "bright")
        check(reloadedBias == bias, "Reloaded VicPreferenceLearner bias must match persisted bias")

        reloadedLearner.reset()
        check(reloadedLearner.totalSamples == 0, "VicPreferenceLearner.reset() must clear totalSamples to 0")
        print("   VicPreferenceLearner EMA, reload persistence & reset OK")
    }

    static func verifyTrashLifecycleAndBackwardCompat(tempRoot: URL) async throws {
        // 25a. Backward-compatible PhotoAsset decoding without "isTrashed" / "trashedAt"
        let sampleAsset = PhotoAsset(
            relativePath: "2026/2026-12-12/LEGACY.CR3",
            fileName: "LEGACY.CR3",
            captureDate: Date()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var legacyJSON = try JSONSerialization.jsonObject(with: encoder.encode(sampleAsset)) as! [String: Any]
        legacyJSON.removeValue(forKey: "isTrashed")
        legacyJSON.removeValue(forKey: "trashedAt")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let decodedLegacy = try decoder.decode(PhotoAsset.self, from: legacyData)
        check(decodedLegacy.isTrashed == false && decodedLegacy.trashedAt == nil,
              "Legacy PhotoAsset JSON without isTrashed must decode with isTrashed == false and trashedAt == nil")
        print("   PhotoAsset backward-compatible Codable decoding OK")

        // 25b. Trash lifecycle: upsert -> setTrashed(true) -> reopen -> restore -> setTrashed(true) -> permanentlyDeletePhotos
        let trashLibDir = tempRoot.appendingPathComponent("TrashLifecycleLib", isDirectory: true)
        let dayRelDir = "2026/2026-12-12"
        let dayDir = trashLibDir.appendingPathComponent(dayRelDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

        let dummyRelPath = "\(dayRelDir)/TRASH_TEST.jpg"
        let dummyURL = trashLibDir.appendingPathComponent(dummyRelPath)
        let dummyPayload = Data(repeating: 0xAB, count: 4096)
        try dummyPayload.write(to: dummyURL)

        let asset = PhotoAsset(
            relativePath: dummyRelPath,
            fileName: "TRASH_TEST.jpg",
            captureDate: Date(),
            width: 640,
            height: 480
        )

        do {
            let store = try CatalogStore(libraryRoot: trashLibDir)
            try await store.upsertPhoto(asset)
            try await store.setTrashed(ids: [asset.id], isTrashed: true)
        }

        // Reopen catalog and verify isTrashed == true persists
        do {
            let reopened = try CatalogStore(libraryRoot: trashLibDir)
            let loaded = try await reopened.loadAllPhotos()
            guard let trashedRow = loaded.first(where: { $0.id == asset.id }) else {
                check(false, "Reopened catalog missing trashed asset")
                return
            }
            check(trashedRow.isTrashed == true && trashedRow.trashedAt != nil,
                  "setTrashed(true) must persist isTrashed == true and trashedAt != nil across reopen")

            // Restore from trash
            try await reopened.setTrashed(ids: [asset.id], isTrashed: false)
        }

        // Reopen catalog and verify restore persists, then trash and permanently delete
        do {
            let reopened2 = try CatalogStore(libraryRoot: trashLibDir)
            let loaded2 = try await reopened2.loadAllPhotos()
            guard let restoredRow = loaded2.first(where: { $0.id == asset.id }) else {
                check(false, "Reopened catalog missing restored asset")
                return
            }
            check(restoredRow.isTrashed == false && restoredRow.trashedAt == nil,
                  "setTrashed(false) must persist isTrashed == false and trashedAt == nil across reopen")

            try await reopened2.setTrashed(ids: [asset.id], isTrashed: true)
            let reclaimedBytes = try await reopened2.permanentlyDeletePhotos(ids: [asset.id])
            check(reclaimedBytes == Int64(dummyPayload.count),
                  "permanentlyDeletePhotos must return reclaimedBytes == \(dummyPayload.count) (got \(reclaimedBytes))")
            check(!FileManager.default.fileExists(atPath: dummyURL.path),
                  "permanentlyDeletePhotos must remove the original file on disk")
            let sidecarURL = await reopened2.metadataDirectory.appendingPathComponent("\(asset.id.uuidString).json")
            check(!FileManager.default.fileExists(atPath: sidecarURL.path),
                  "permanentlyDeletePhotos must remove the metadata sidecar JSON")
        }

        // Final reopen: verify SQLite row is deleted
        let finalStore = try CatalogStore(libraryRoot: trashLibDir)
        let finalPhotos = try await finalStore.loadAllPhotos()
        check(!finalPhotos.contains(where: { $0.id == asset.id }),
              "permanentlyDeletePhotos must delete the row from SQLite")
        print("   Trash lifecycle (trash -> reopen -> restore -> permanentlyDeletePhotos) OK")
    }

    static func verifySAM2ObjectMaskAndRegistry() throws {
        // 26a. MaskKind.samObject round-trips through Codable MaskLayerConfig & EditParameters
        let samLayer = MaskLayerConfig(
            name: "物件 1",
            kind: .samObject,
            maskFileName: "sam_object_1.png",
            feather: 10.0,
            invert: false,
            tone: LocalToneParameters(exposure: 0.45, saturation: 0.15)
        )
        var edits = EditParameters()
        edits.maskLayers.append(samLayer)

        let encoded = try JSONEncoder().encode(edits)
        let decoded = try JSONDecoder().decode(EditParameters.self, from: encoded)
        check(decoded.maskLayers.count == 1, "EditParameters must preserve 1 maskLayer after Codable round-trip")
        if let decodedLayer = decoded.maskLayers.first {
            check(decodedLayer.id == samLayer.id, "MaskLayerConfig.id must round-trip")
            check(decodedLayer.kind == .samObject, "MaskKind.samObject must round-trip through Codable")
            check(decodedLayer.name == "物件 1", "MaskLayerConfig.name must round-trip")
            check(decodedLayer.maskFileName == "sam_object_1.png", "MaskLayerConfig.maskFileName must round-trip")
            check(abs(decodedLayer.tone.exposure - 0.45) < 1e-6, "MaskLayerConfig.tone.exposure must round-trip")
        }

        // 26b. ModelRegistry.model(for: "coreml-sam2.1-tiny") lists all required SAM 2.1 sub-packages
        guard let samSpec = ModelRegistry.model(for: "coreml-sam2.1-tiny") else {
            check(false, "ModelRegistry.model(for: \"coreml-sam2.1-tiny\") must exist")
            return
        }
        check(samSpec.fileName == "SAM2.1Tiny.mlpackage",
              "coreml-sam2.1-tiny primary fileName must reuse SAM2.1Tiny.mlpackage")
        check(samSpec.repoDirectoryPath == "SAM2_1TinyImageEncoderFLOAT16.mlpackage",
              "coreml-sam2.1-tiny repoDirectoryPath must point to SAM2_1TinyImageEncoderFLOAT16.mlpackage")
        check(samSpec.additionalDirectoryPaths.contains("SAM2_1TinyPromptEncoderFLOAT16.mlpackage"),
              "coreml-sam2.1-tiny additionalDirectoryPaths must include SAM2_1TinyPromptEncoderFLOAT16.mlpackage")
        check(samSpec.additionalDirectoryPaths.contains("SAM2_1TinyMaskDecoderFLOAT16.mlpackage"),
              "coreml-sam2.1-tiny additionalDirectoryPaths must include SAM2_1TinyMaskDecoderFLOAT16.mlpackage")
        print("   MaskKind.samObject Codable & coreml-sam2.1-tiny 3-package registry OK")
    }

    static func verifyIdempotentAutoToneAndStyleTuning(tempRoot: URL) throws {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let w = 256
        let h = 256
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                let base = UInt8(60 + ((x + y) % 45)) // ~0.24 - 0.41 sRGB mid-dark scene
                pixels[idx] = base
                pixels[idx + 1] = min(255, base + 10)
                pixels[idx + 2] = min(255, base + 22)
                pixels[idx + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let cgImg = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        let imgURL = tempRoot.appendingPathComponent("step27_sample.jpg")
        let ci = CIImage(cgImage: cgImg)
        try ImagePipeline.shared.context.writeJPEGRepresentation(of: ci, to: imgURL, colorSpace: srgb, options: [:])

        // 27a. Idempotent computeAutoTone (SDR & HDR)
        let auto1 = ImagePipeline.shared.computeAutoTone(from: imgURL, baseEdits: EditParameters(), hdrEnabled: false)
        let auto2 = ImagePipeline.shared.computeAutoTone(from: imgURL, baseEdits: auto1, hdrEnabled: false)
        check(abs(auto1.exposure - auto2.exposure) < 1e-5,
              "computeAutoTone SDR must be idempotent: exp1=\(auto1.exposure), exp2=\(auto2.exposure)")
        check(abs(auto1.highlights - auto2.highlights) < 1e-5 && abs(auto1.shadows - auto2.shadows) < 1e-5,
              "computeAutoTone SDR highlights/shadows must be idempotent")

        let hdrAuto1 = ImagePipeline.shared.computeAutoTone(from: imgURL, baseEdits: EditParameters(), hdrEnabled: true)
        let hdrAuto2 = ImagePipeline.shared.computeAutoTone(from: imgURL, baseEdits: hdrAuto1, hdrEnabled: true)
        check(abs(hdrAuto1.exposure - hdrAuto2.exposure) < 1e-5,
              "computeAutoTone HDR must be idempotent: exp1=\(hdrAuto1.exposure), exp2=\(hdrAuto2.exposure)")

        // 27b. 強化 vs 現實 tuning and brightness
        let enhanced = ImagePipeline.shared.computeAIRecommendedEdits(
            from: imgURL,
            currentEdits: EditParameters(),
            hdrEnabled: false
        ).edits
        let natural = ImagePipeline.shared.applyAdaptiveMasterLook(
            .natural,
            from: imgURL,
            currentEdits: EditParameters(),
            hdrEnabled: false
        ).edits

        check(enhanced.vibrance > natural.vibrance,
              "強化 vibrance (\(enhanced.vibrance)) must be higher than 現實 (\(natural.vibrance))")
        check(enhanced.contrast < natural.contrast,
              "強化 contrast (\(enhanced.contrast)) must be lower than 現實 (\(natural.contrast))")
        check(enhanced.saturation < natural.saturation,
              "強化 saturation (\(enhanced.saturation)) must be lower than 現實 (\(natural.saturation))")

        let baseLuma = measureMeanLuma(url: imgURL, edits: EditParameters())
        let enhancedLuma = measureMeanLuma(url: imgURL, edits: enhanced)
        let naturalLuma = measureMeanLuma(url: imgURL, edits: natural)
        check(enhancedLuma > baseLuma,
              "強化 must brighten mid-dark scene (base=\(baseLuma), enhanced=\(enhancedLuma))")
        check(naturalLuma > baseLuma,
              "現實 must brighten mid-dark scene (base=\(baseLuma), natural=\(naturalLuma))")
        print("   Idempotent Auto Light & 強化/現實 style tuning OK (exp1=\(auto1.exposure), exp2=\(auto2.exposure), enhLuma=\(String(format: "%.3f", enhancedLuma)), natLuma=\(String(format: "%.3f", naturalLuma)))")
    }

    static func verifyHighlightDefringe() {
        let ctx = ImagePipeline.shared.context
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        // High-luminance purple fringe (R=1.1, G=0.55, B=1.15)
        let purpleCI = CIImage(color: CIColor(red: 1.1, green: 0.55, blue: 1.15, alpha: 1.0)).cropped(to: rect)
        let defringedPurple = ImagePipeline.applyHighlightDefringe(purpleCI)
        var pBuf = [Float](repeating: 0, count: 4)
        ctx.render(
            defringedPurple,
            toBitmap: &pBuf,
            rowBytes: 16,
            bounds: CGRect(x: 4, y: 4, width: 1, height: 1),
            format: .RGBAf,
            colorSpace: nil
        )
        let purpleExcessAfter = min(pBuf[0], pBuf[2]) - pBuf[1]
        check(purpleExcessAfter < 0.02,
              "Highlight defringe must suppress purple fringe (before=0.55, after=\(purpleExcessAfter), rgb=\(pBuf[0]),\(pBuf[1]),\(pBuf[2]))")

        // Normal green foliage (R=0.18, G=0.52, B=0.16) must remain unaffected
        let greenCI = CIImage(color: CIColor(red: 0.18, green: 0.52, blue: 0.16, alpha: 1.0)).cropped(to: rect)
        let defringedGreen = ImagePipeline.applyHighlightDefringe(greenCI)
        var gOrig = [Float](repeating: 0, count: 4)
        var gBuf = [Float](repeating: 0, count: 4)
        ctx.render(greenCI, toBitmap: &gOrig, rowBytes: 16, bounds: CGRect(x: 4, y: 4, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        ctx.render(defringedGreen, toBitmap: &gBuf, rowBytes: 16, bounds: CGRect(x: 4, y: 4, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        check(abs(gBuf[0] - gOrig[0]) < 0.002 && abs(gBuf[1] - gOrig[1]) < 0.002 && abs(gBuf[2] - gOrig[2]) < 0.002,
              "Highlight defringe must preserve green foliage (orig=\(gOrig), after=\(gBuf))")
        print(String(format: "   Highlight Defringe OK (purple excess: 0.55 -> %.4f, green delta: %.5f)", purpleExcessAfter, abs(gBuf[1] - gOrig[1])))
    }

    static func verifySmartEnhance() {
        // 30a. Preset table & intensity scaling
        let bal = SmartEnhanceStylePreset.balanced.buildSettings(intensity: 1.0)
        check(abs(bal.subjectPop - 0.50) < 1e-6 && abs(bal.landscapeClarity - 0.20) < 1e-6 &&
              abs(bal.trueToLifeSkin - 0.25) < 1e-6 && abs(bal.warmGlow - 0.15) < 1e-6 &&
              abs(bal.vibrance - 0.10) < 1e-6 && abs(bal.contrast - 1.0) < 1e-6,
              "Balanced preset mismatch")
        let cin = SmartEnhanceStylePreset.cinematic.buildSettings(intensity: 1.0)
        check(abs(cin.subjectPop - 0.65) < 1e-6 && abs(cin.vibrance - (-0.18)) < 1e-6 &&
              abs(cin.contrast - 1.12) < 1e-6 && abs(cin.warmth - (-0.12)) < 1e-6,
              "Cinematic preset mismatch")
        let bw = SmartEnhanceStylePreset.bwDrama.buildSettings(intensity: 1.0)
        check(bw.isMonochrome && abs(bw.vibrance - (-1.0)) < 1e-6 && abs(bw.contrast - 1.22) < 1e-6,
              "B&W Drama preset mismatch")

        // 30b. Backward-compatible EditParameters decoding without smartEnhance key
        let legacyJSON = #"{"exposure": 0.25}"#.data(using: .utf8)!
        let decoded = try! JSONDecoder().decode(EditParameters.self, from: legacyJSON)
        check(!decoded.smartEnhance.enabled && abs(decoded.exposure - 0.25) < 1e-6,
              "Legacy EditParameters must decode with smartEnhance.enabled == false")

        // 30c. Stage B DAG: Subject Pop + Warm Glow + B&W Monochrome + MPSImageGuidedFilter
        let ctx = ImagePipeline.shared.context
        let rect = CGRect(x: 0, y: 0, width: 64, height: 64)
        let midGray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)).cropped(to: rect)
        let leftWhite = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 64))
        let rightBlack = CIImage(color: .black).cropped(to: CGRect(x: 32, y: 0, width: 32, height: 64))
        let splitMask = leftWhite.composited(over: rightBlack).cropped(to: rect)
        let analysis = SmartEnhanceAnalysis(autoLevelDegrees: 0, depthMap: splitMask, subjectMask: splitMask, skinMask: splitMask, faceCount: 1)

        var popSettings = SmartEnhanceSettings(enabled: true, autoLevelEnabled: false, subjectPop: 1.0, landscapeClarity: 0, trueToLifeSkin: 0, warmGlow: 0, vibrance: 0)
        let popOut = SmartEnhanceEngine.shared.apply(to: midGray, settings: popSettings, analysis: analysis)
        var subjPx = [Float](repeating: 0, count: 4)
        var bgPx = [Float](repeating: 0, count: 4)
        ctx.render(popOut, toBitmap: &subjPx, rowBytes: 16, bounds: CGRect(x: 8, y: 32, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        ctx.render(popOut, toBitmap: &bgPx, rowBytes: 16, bounds: CGRect(x: 48, y: 32, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        check(subjPx[0] > bgPx[0] + 0.04,
              "Subject Pop must brighten subject (\(subjPx[0])) vs background (\(bgPx[0]))")

        // Warm Glow midtone curve preserves endpoints & warms midtone (R > G > B)
        popSettings = SmartEnhanceSettings(enabled: true, autoLevelEnabled: false, subjectPop: 0, landscapeClarity: 0, trueToLifeSkin: 0, warmGlow: 1.0, vibrance: 0)
        let warmOut = SmartEnhanceEngine.shared.apply(to: midGray, settings: popSettings, analysis: analysis)
        var warmPx = [Float](repeating: 0, count: 4)
        ctx.render(warmOut, toBitmap: &warmPx, rowBytes: 16, bounds: CGRect(x: 8, y: 32, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        check(warmPx[0] > warmPx[1] && warmPx[1] > warmPx[2],
              "Warm Glow must warm midtone skin (R=\(warmPx[0]), G=\(warmPx[1]), B=\(warmPx[2]))")

        // B&W Drama monochrome
        let colored = CIImage(color: CIColor(red: 0.7, green: 0.3, blue: 0.2, alpha: 1.0)).cropped(to: rect)
        let bwOut = SmartEnhanceEngine.shared.apply(to: colored, settings: bw, analysis: nil)
        var bwPx = [Float](repeating: 0, count: 4)
        ctx.render(bwOut, toBitmap: &bwPx, rowBytes: 16, bounds: CGRect(x: 8, y: 32, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        check(abs(bwPx[0] - bwPx[1]) < 0.002 && abs(bwPx[1] - bwPx[2]) < 0.002,
              "bwDrama must output pure monochrome (rgb=\(bwPx[0]),\(bwPx[1]),\(bwPx[2]))")

        // MPSImageGuidedFilter skin refinement on Metal GPU
        let refined = SmartEnhanceEngine.refineSkinMaskWithGuidedFilter(coarseMask: splitMask, guidanceImage: midGray, context: ctx)
        var refPx = [Float](repeating: 0, count: 4)
        ctx.render(refined, toBitmap: &refPx, rowBytes: 16, bounds: CGRect(x: 8, y: 32, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        check(refPx[0].isFinite && refPx[0] > 0.5,
              "MPSImageGuidedFilter must produce finite soft mask (got \(refPx[0]))")

        print("   Smart Enhance OK (6 presets, Anti-Sticker Subject Pop, Warm Glow, B&W & MPSImageGuidedFilter)")
    }

    static func verifyMLEnhance() {
        // 31a. Backward-compatible EditParameters decoding without mlEnhance key
        let legacyJSON = #"{"exposure": 0.15}"#.data(using: .utf8)!
        let decoded = try! JSONDecoder().decode(EditParameters.self, from: legacyJSON)
        check(!decoded.mlEnhance.enabled && abs(decoded.exposure - 0.15) < 1e-6,
              "Legacy EditParameters must decode with mlEnhance.enabled == false")

        // 31b. Photometric Auto-Recommendation (clean flat image -> denoise == 0, backlit white sky -> skyBoost == 0.08)
        let ctx = ImagePipeline.shared.context
        let rect = CGRect(x: 0, y: 0, width: 64, height: 64)
        let whiteCI = CIImage(color: CIColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)).cropped(to: rect)
        let fullMask = CIImage(color: .white).cropped(to: rect)
        let rec = MLEnhanceEngine.computeAutoRecommendation(
            sourceCI: whiteCI,
            skinMask: nil,
            subjectMask: nil,
            backgroundMask: nil,
            skyMask: fullMask,
            foliageMask: nil,
            context: ctx
        )
        check(abs(rec.denoiseStrength) < 1e-6,
              "Clean flat image must recommend denoiseStrength == 0.0 (got \(rec.denoiseStrength))")
        check(abs(rec.skyBoost - 0.08) < 1e-6,
              "Backlit white sky must protect highlights with skyBoost == 0.08 (got \(rec.skyBoost))")

        // 31c. Stage B 3-stage ISP rendering: P4 highlight protection + P3 sky LUT + Stage 3 sharpen + debug overlay
        let bgBright = CIImage(color: CIColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1.0)).cropped(to: rect)
        let analysis = MLEnhanceAnalysis(
            p1SkinMask: nil,
            p2SubjectMask: nil,
            p4DepthMap: fullMask,
            p3SkyFinal: fullMask,
            p4BackgroundMask: fullMask
        )
        let settings = MLEnhanceSettings(
            enabled: true,
            skyBoost: 0.6,
            backgroundDim: 0.8,
            lutStrength: 1.0,
            denoiseStrength: 0.0,
            sharpenStrength: 0.3
        )
        let out = MLEnhanceEngine.shared.apply(to: bgBright, settings: settings, analysis: analysis, debugOverlay: .none)
        var px = [Float](repeating: 0, count: 4)
        ctx.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 16, y: 16, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        check(px[0].isFinite && px[2].isFinite && px[0] > 0.75,
              "Stage B must preserve bright highlights and output finite pixels (rgb=\(px[0]),\(px[1]),\(px[2]))")

        let overlayOut = MLEnhanceEngine.shared.apply(to: bgBright, settings: settings, analysis: analysis, debugOverlay: .p3SkyFinal)
        var oPx = [Float](repeating: 0, count: 4)
        ctx.render(overlayOut, toBitmap: &oPx, rowBytes: 16, bounds: CGRect(x: 16, y: 16, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        check(oPx[2] > oPx[0],
              "Debug sky overlay must tint sky blue (rgb=\(oPx[0]),\(oPx[1]),\(oPx[2]))")

        // 31d. Debug mask thumbnail rendering & water/arch overlay mapping
        let fullAnalysis = MLEnhanceAnalysis(
            p4DepthMap: fullMask,
            p3SkyFinal: fullMask,
            p3WaterFinal: fullMask,
            p3ArchFinal: fullMask,
            p4BackgroundMask: fullMask
        )
        let skyThumb = MLEnhanceEngine.shared.renderDebugThumbnail(for: .p3SkyFinal, analysis: fullAnalysis)
        check(skyThumb != nil, "renderDebugThumbnail(.p3SkyFinal) must return a non-nil NSImage")
        check(fullAnalysis.maskImage(for: .p3WaterFinal) != nil && fullAnalysis.maskImage(for: .p3ArchFinal) != nil,
              "maskImage(for:) must map water & arch masks")
        let waterOverlay = MLEnhanceEngine.shared.apply(to: bgBright, settings: settings, analysis: fullAnalysis, debugOverlay: .p3WaterFinal)
        let archOverlay = MLEnhanceEngine.shared.apply(to: bgBright, settings: settings, analysis: fullAnalysis, debugOverlay: .p3ArchFinal)
        check(waterOverlay.extent.width > 0 && archOverlay.extent.width > 0,
              "Water and arch debug overlays must render valid extents")

        // 31e. Persistent ML disk cache round-trip & delete cleanup
        let cacheTestURL = FileManager.default.temporaryDirectory.appendingPathComponent("ml_disk_cache_verify_\(UUID().uuidString).cr3")
        MLEnhanceEngine.shared.persistAnalysisToDisk(fullAnalysis, for: cacheTestURL)
        MLEnhanceEngine.shared.invalidate(for: cacheTestURL)
        let reloaded = MLEnhanceEngine.shared.cachedAnalysis(for: cacheTestURL)
        check(reloaded != nil && reloaded?.p3SkyFinal != nil && reloaded?.p4BackgroundMask != nil,
              "ML disk cache must reload persisted analysis & masks after memory eviction")
        MLEnhanceEngine.shared.deleteDiskCache(for: cacheTestURL)
        check(MLEnhanceEngine.shared.cachedAnalysis(for: cacheTestURL) == nil,
              "deleteDiskCache must remove both memory and disk cache")

        // 31f. Inscribed rotation crop geometry math
        let fracs = RotationCropGeometry.inscribedFractions(aspectRatio: 1.5, rotationDegrees: 15.0)
        check(fracs.widthFraction > 0.4 && fracs.widthFraction < 1.0 && fracs.heightFraction > 0.4 && fracs.heightFraction < 1.0,
              "Inscribed rotation crop fractions must be strictly inside (0.4, 1.0), got \(fracs)")

        print("   ML Enhance OK (Codable compat, Auto-Rec skyBoost=\(rec.skyBoost), 3-stage ISP, debug overlay, disk cache & rotation crop)")
    }

    static func verifyHealingBrushAndMetalKernels() async throws {
        let ctx = ImagePipeline.shared.context

        // 32a. EditParameters.healingStrokes Codable backward compatibility & round-trip
        let legacyData = "{}".data(using: .utf8)!
        let decodedLegacy = try? JSONDecoder().decode(EditParameters.self, from: legacyData)
        check(decodedLegacy != nil && decodedLegacy?.healingStrokes.isEmpty == true,
              "Legacy EditParameters JSON must default healingStrokes to empty")

        let stroke = HealingStroke(
            mode: .heal,
            points: [HealingPoint(x: 0.25, y: 0.5)],
            sourceOffset: HealingPoint(x: 0.5, y: 0.0),
            radius: 0.08,
            feather: 0.3,
            opacity: 1.0
        )
        var params = EditParameters()
        params.healingStrokes = [stroke]
        check(params.hasToneColorOrStyleEdits, "EditParameters with healingStrokes must mark hasToneColorOrStyleEdits")
        let roundTrip = try? JSONDecoder().decode(EditParameters.self, from: JSONEncoder().encode(params))
        check(roundTrip?.healingStrokes == [stroke], "HealingStroke Codable round-trip must preserve stroke")

        // 32b. Clone & Frequency-Separation Heal on synthetic blemish (left dark spot at x=0.25, clean white right at x=0.75)
        let extent = CGRect(x: 0, y: 0, width: 128, height: 128)
        let bg = CIImage(color: CIColor(red: 0.8, green: 0.8, blue: 0.8, alpha: 1.0)).cropped(to: extent)
        let darkSpot = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0))
            .cropped(to: CGRect(x: 24, y: 56, width: 16, height: 16))
        let blemished = darkSpot.composited(over: bg).cropped(to: extent)

        let cloneStroke = HealingStroke(
            mode: .clone,
            points: [HealingPoint(x: 0.25, y: 0.5)],
            sourceOffset: HealingPoint(x: 0.5, y: 0.0),
            radius: 0.09,
            feather: 0.2,
            opacity: 1.0
        )
        let cloned = HealingBrushEngine.shared.apply(strokes: [cloneStroke], to: blemished)
        let healed = HealingBrushEngine.shared.apply(strokes: [stroke], to: blemished)

        var clonePx = [Float](repeating: 0, count: 4)
        var healPx = [Float](repeating: 0, count: 4)
        ctx.render(cloned, toBitmap: &clonePx, rowBytes: 16, bounds: CGRect(x: 32, y: 64, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        ctx.render(healed, toBitmap: &healPx, rowBytes: 16, bounds: CGRect(x: 32, y: 64, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        check(clonePx[0].isFinite && clonePx[0] > 0.55, "Clone brush must sample clean neighbor (got \(clonePx[0]))")
        check(healPx[0].isFinite && healPx[0] > 0.15, "Heal brush must lift dark spot via frequency separation (got \(healPx[0]))")

        // 32c. NAS / SMB @eaDir directory, #recycle, and AppleDouble ._*.CR3 filtering
        let nasRoot = FileManager.default.temporaryDirectory.appendingPathComponent("nas_scan_verify_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: nasRoot) }
        let eaDirCR3 = nasRoot.appendingPathComponent("@eaDir/IMG_0001.CR3", isDirectory: true)
        let recycleDir = nasRoot.appendingPathComponent("#recycle", isDirectory: true)
        try? FileManager.default.createDirectory(at: eaDirCR3, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: recycleDir, withIntermediateDirectories: true)
        try? Data("real".utf8).write(to: nasRoot.appendingPathComponent("IMG_0001.CR3"))
        try? Data("appledouble".utf8).write(to: nasRoot.appendingPathComponent("._IMG_0001.CR3"))
        try? Data("thumb".utf8).write(to: eaDirCR3.appendingPathComponent("SYNOFILE_THUMB_M.jpg"))
        try? Data("trashed".utf8).write(to: recycleDir.appendingPathComponent("IMG_0001.CR3"))
        let scanned = PhotoImporter.scanImageFiles(in: nasRoot, allowedExtensions: ["cr3"])
        check(scanned.count == 1 && scanned.first?.lastPathComponent == "IMG_0001.CR3",
              "NAS scanImageFiles must exclude @eaDir/*.CR3, #recycle, and ._*.CR3 (got \(scanned.map(\.path)))")

        // 32d. Trashed photo exclusion in loadFingerprintsReadOnly & relocateTrashedPhotoIfOccupying
        let trashTestLib = FileManager.default.temporaryDirectory.appendingPathComponent("trash_reimport_verify_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: trashTestLib) }
        let trashTestCatalog = try CatalogStore(libraryRoot: trashTestLib)
        let rel = "2026/2026-11-23/VIC_4688.CR3"
        let diskDest = trashTestLib.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: diskDest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old-trashed-cr3".utf8).write(to: diskDest)
        let trashedAsset = PhotoAsset(
            relativePath: rel,
            fileName: "VIC_4688.CR3",
            captureDate: Date(),
            width: 8192,
            height: 5464,
            isTrashed: true,
            trashedAt: Date()
        )
        try await trashTestCatalog.upsertPhoto(trashedAsset, fileSize: 15)
        let activeFps = CatalogStore.loadFingerprintsReadOnly(libraryRoot: trashTestLib)
        check(activeFps.isEmpty, "loadFingerprintsReadOnly must exclude trashed photos (got \(activeFps.count))")
        let relocated = try await trashTestCatalog.relocateTrashedPhotoIfOccupying(relativePath: rel)
        check(relocated && !FileManager.default.fileExists(atPath: diskDest.path),
              "relocateTrashedPhotoIfOccupying must move trashed disk file out of the way so re-import avoids _1")

        // 32e. Fuzzy wildcard & subsequence file search
        check(LibraryViewModel.matchesFuzzySearch(query: "vic_", fileName: "VIC_4688.CR3", caption: ""),
              "Prefix search 'vic_' must match 'VIC_4688.CR3'")
        check(LibraryViewModel.matchesFuzzySearch(query: "vic_*88", fileName: "VIC_4688.CR3", caption: ""),
              "Wildcard search 'vic_*88' must match 'VIC_4688.CR3'")
        check(LibraryViewModel.matchesFuzzySearch(query: "v4688", fileName: "VIC_4688.CR3", caption: ""),
              "Subsequence fuzzy search 'v4688' must match 'VIC_4688.CR3'")
        check(!LibraryViewModel.matchesFuzzySearch(query: "xyz_999", fileName: "VIC_4688.CR3", caption: ""),
              "Unrelated query 'xyz_999' must not match 'VIC_4688.CR3'")

        // 32f. Legacy SD 1.5 -> FLUX.2-klein-4B Codable migration & hidden stroke check
        let legacyStrokeJSON = "{\"mode\":\"SD 1.5 生成\",\"points\":[{\"x\":0.5,\"y\":0.5}]}".data(using: .utf8)!
        let decodedLegacyStroke = try? JSONDecoder().decode(HealingStroke.self, from: legacyStrokeJSON)
        check(decodedLegacyStroke?.mode == .flux2Generative && decodedLegacyStroke?.seed == 42 && decodedLegacyStroke?.steps == 4 && decodedLegacyStroke?.isVisible == true,
              "Legacy SD 1.5 HealingStroke JSON must migrate to .flux2Generative with seed=42, steps=4, isVisible=true")
        var hiddenStroke = cloneStroke
        hiddenStroke.isVisible = false
        let hiddenOut = HealingBrushEngine.shared.apply(strokes: [hiddenStroke], to: blemished)
        var hiddenPx = [Float](repeating: 0, count: 4)
        ctx.render(hiddenOut, toBitmap: &hiddenPx, rowBytes: 16, bounds: CGRect(x: 32, y: 64, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        check(hiddenPx[0] < 0.05, "Hidden healing stroke (isVisible=false) must not modify pixels (got \(hiddenPx[0]))")

        // 32g. FLUX.2-klein-4B (MMDiT), SeedVR2-3B (1-step DiT SR) & SAM 3 availability + ROI + disk cache checks
        let flux2Stroke = HealingStroke(
            mode: .flux2Generative,
            points: [HealingPoint(x: 0.28, y: 0.22)],
            sourceOffset: HealingPoint(x: 0.0, y: 0.0),
            radius: 0.04,
            feather: 0.10,
            opacity: 1.0,
            seed: 1234,
            steps: 4,
            prompt: "移除人物，自然延續背景",
            roiScale: 2.4
        )
        let fluxROI = Flux2InpaintingEngine.computeCIROIRect(for: flux2Stroke, extent: CGRect(x: 0, y: 0, width: 4096, height: 2732))
        let fluxNormROI = Flux2InpaintingEngine.normalizedDisplayROIRect(for: flux2Stroke, imageSize: CGSize(width: 4096, height: 2732))
        check(fluxROI != nil && (fluxROI?.width ?? 0) >= 512 && fluxNormROI != nil,
              "FLUX.2 ROI computation must produce valid >=512px ROI and normalized display rect")

        if let dummyFluxCG = ctx.createCGImage(CIImage(color: CIColor(red: 0.15, green: 0.55, blue: 0.75)).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)), from: CGRect(x: 0, y: 0, width: 64, height: 64)) {
            Flux2InpaintingEngine.shared.storePatchForTesting(
                stroke: flux2Stroke,
                cgImage: dummyFluxCG,
                normalizedCIROIRect: CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.3)
            )
            Flux2InpaintingEngine.shared.clearMemoryCacheForTesting()
            let reloadedFlux = Flux2InpaintingEngine.shared.cachedPatch(for: flux2Stroke, extent: CGRect(x: 0, y: 0, width: 1024, height: 682))
            check(reloadedFlux != nil, "FLUX.2 patch must persist on disk and reload after RAM eviction")
        }

        // 32h. Qwen-Image-2.1-Turbo (Apple Silicon MLX) mode, hardware profiles & persistent disk cache check
        let qwenStroke = HealingStroke(
            mode: .qwenGenerative,
            points: [HealingPoint(x: 0.45, y: 0.55)],
            sourceOffset: HealingPoint(x: 0.0, y: 0.0),
            radius: 0.05,
            feather: 0.10,
            opacity: 1.0,
            seed: 4242,
            steps: 6,
            prompt: "移除圖中人物，自然延續背景",
            roiScale: 2.4
        )
        let qwenEnc = try JSONEncoder().encode(qwenStroke)
        let qwenDec = try JSONDecoder().decode(HealingStroke.self, from: qwenEnc)
        check(qwenDec.mode == .qwenGenerative && qwenDec.mode.isGenerative && qwenDec.prompt == qwenStroke.prompt && !QwenPromptPreset.all.isEmpty,
              "Qwen generative stroke Codable round-trip & Chinese presets must succeed")

        let prof16 = QwenImageInpaintingEngine.appleSiliconProfile(memoryBytes: 16 * 1024 * 1024 * 1024)
        let prof32 = QwenImageInpaintingEngine.appleSiliconProfile(memoryBytes: 32 * 1024 * 1024 * 1024)
        let prof64 = QwenImageInpaintingEngine.appleSiliconProfile(memoryBytes: 64 * 1024 * 1024 * 1024)
        check(prof16.recommendedQuantBits == 4 && prof16.recommendedWorkSize == 512 && prof16.isMemoryConstrained,
              "Qwen 16GB profile must use 4-bit / 512px / constrained flag")
        check(prof32.recommendedQuantBits == 4 && prof32.recommendedWorkSize == 768 && !prof32.isMemoryConstrained,
              "Qwen 32GB profile must use 4-bit / 768px")
        check(prof64.recommendedQuantBits == 8 && prof64.recommendedWorkSize == 1024 && !prof64.isMemoryConstrained,
              "Qwen 64GB profile must use 8-bit / 1024px")

        if let dummyCG = ctx.createCGImage(CIImage(color: CIColor(red: 0.2, green: 0.6, blue: 0.8)).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)), from: CGRect(x: 0, y: 0, width: 64, height: 64)) {
            QwenImageInpaintingEngine.shared.storePatchForTesting(
                stroke: qwenStroke,
                cgImage: dummyCG,
                normalizedCIROIRect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
            )
            QwenImageInpaintingEngine.shared.clearMemoryCacheForTesting()
            let reloadedQwen = QwenImageInpaintingEngine.shared.cachedPatch(for: qwenStroke, extent: CGRect(x: 0, y: 0, width: 512, height: 512))
            check(reloadedQwen != nil, "Qwen patch must persist on disk and reload after RAM eviction")
        }

        print("   Healing Brush (LaMa=\(HealingBrushEngine.isLaMaAvailable), FLUX.2=\(Flux2InpaintingEngine.isAvailable), Qwen=\(QwenImageInpaintingEngine.isRuntimeInstalled), SeedVR2=\(SeedVR2UpscalerEngine.isAvailable), SAM3=\(SAM3ServerClient.isAvailable)), Metal Kernels, NAS Filter, Fuzzy Search & Trash Dedup OK (clone=\(String(format: "%.2f", clonePx[0])), heal=\(String(format: "%.2f", healPx[0])))")
    }

    static func verifyAIHealingPerformanceBenchmarks() async throws {
        let ctx = ImagePipeline.shared.context
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let extent = CGRect(x: 0, y: 0, width: 1200, height: 800)

        // Build a realistic textured 1200x800 scene with a dark foreground object in the center
        let bgGrad = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 0, y: 800),
            "inputColor0": CIColor(red: 0.55, green: 0.45, blue: 0.38),
            "inputColor1": CIColor(red: 0.42, green: 0.62, blue: 0.85)
        ])!.outputImage!.cropped(to: extent)
        let wall = CIImage(color: CIColor(red: 0.82, green: 0.80, blue: 0.76))
            .cropped(to: CGRect(x: 200, y: 120, width: 800, height: 480))
        let blob = CIImage(color: CIColor(red: 0.08, green: 0.12, blue: 0.22))
            .cropped(to: CGRect(x: 540, y: 260, width: 120, height: 220))
        let scene = blob.composited(over: wall.composited(over: bgGrad)).cropped(to: extent)

        // 33a. SeedVR2 uncached guard check (must never silently stall downloading multi-GB weights)
        if !SeedVR2UpscalerEngine.isModelCached {
            check(!SeedVR2UpscalerEngine.isAvailable,
                  "SeedVR2UpscalerEngine.isAvailable must be false when model weights are not cached locally")
        }

        // 33a-1. Pre-grade generative healing invariance test:
        // Switching styles (Apple / Smart Enhance / None) or tweaking Exposure/Temp after healing must leave ZERO circular seam!
        do {
            let tmpImg = FileManager.default.temporaryDirectory.appendingPathComponent("pregrade_heal_test_\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: tmpImg) }
            let baseGreen = CIImage(color: CIColor(red: 0.25, green: 0.42, blue: 0.22))
                .cropped(to: CGRect(x: 0, y: 0, width: 256, height: 256))
            if let baseCG = ctx.createCGImage(baseGreen, from: baseGreen.extent, format: .RGBA8, colorSpace: srgb),
               let dest = CGImageDestinationCreateWithURL(tmpImg as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, baseCG, nil)
                CGImageDestinationFinalize(dest)

                let preStroke = HealingStroke(
                    id: UUID(),
                    mode: .flux2Generative,
                    points: [HealingPoint(x: 0.5, y: 0.5)],
                    sourceOffset: HealingPoint(x: 0, y: 0),
                    radius: 0.14,
                    feather: 0.10,
                    opacity: 1.0,
                    seed: 99,
                    steps: 4,
                    prompt: "",
                    roiScale: 2.2
                )
                Flux2InpaintingEngine.shared.storePatchForTesting(
                    stroke: preStroke,
                    cgImage: baseCG,
                    normalizedCIROIRect: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)
                )
                defer {
                    let k = Flux2InpaintingEngine.cacheKeyString(for: preStroke)
                    try? FileManager.default.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(k).png"))
                    try? FileManager.default.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(k).json"))
                }

                var gradedEdits = EditParameters()
                gradedEdits.selectedLook = .appleNative
                gradedEdits.exposure = 0.85
                gradedEdits.contrast = 0.25
                gradedEdits.temperatureShift = 450
                gradedEdits.healingStrokes = [preStroke]

                var unstyledEdits = EditParameters()
                unstyledEdits.selectedLook = nil
                unstyledEdits.exposure = -0.45
                unstyledEdits.healingStrokes = [preStroke]

                for (label, ed) in [("HeavyGraded", gradedEdits), ("UnstyledDark", unstyledEdits)] {
                    if let outCI = ImagePipeline.shared.renderCIImage(from: tmpImg, edits: ed, maxLongEdge: 256, hdrEnabled: false) {
                        var centerPx = [Float](repeating: 0, count: 4)
                        var outerPx = [Float](repeating: 0, count: 4)
                        ctx.render(outCI, toBitmap: &centerPx, rowBytes: 16, bounds: CGRect(x: 128, y: 128, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                        ctx.render(outCI, toBitmap: &outerPx, rowBytes: 16, bounds: CGRect(x: 20, y: 20, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                        let maxDiff = max(abs(centerPx[0] - outerPx[0]), max(abs(centerPx[1] - outerPx[1]), abs(centerPx[2] - outerPx[2])))
                        check(maxDiff < 0.015, "Pre-grade generative patch must match surrounding photo under \(label) edits (maxDiff=\(maxDiff))")
                    }
                }
                print("   Pre-Grade Generative Healing Style/Tone Invariance OK (zero circular seam across style switches)")
            }
        }

        // 33a-1b. Cropped + Rotated + Style-Switched coordinate alignment test:
        // Left half gravel-brown, right half lake-blue; crop strictly inside the right lake half + rotate 3.5°.
        // Healing stroke at post-crop center (0.5, 0.5) must stay 100% lake-blue (never stamp gravel from uncropped left half!).
        do {
            let tmpSplit = FileManager.default.temporaryDirectory.appendingPathComponent("crop_rot_heal_test_\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: tmpSplit) }
            let leftGravel = CIImage(color: CIColor(red: 0.72, green: 0.45, blue: 0.20)).cropped(to: CGRect(x: 0, y: 0, width: 256, height: 512))
            let rightLake = CIImage(color: CIColor(red: 0.12, green: 0.30, blue: 0.55)).cropped(to: CGRect(x: 256, y: 0, width: 256, height: 512))
            let splitImg = leftGravel.composited(over: rightLake).cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512))
            if let splitCG = ctx.createCGImage(splitImg, from: splitImg.extent, format: .RGBA8, colorSpace: srgb),
               let dest = CGImageDestinationCreateWithURL(tmpSplit as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, splitCG, nil)
                CGImageDestinationFinalize(dest)

                var geomBase = EditParameters()
                geomBase.selectedLook = .appleNative
                geomBase.cropRect = NormalizedRect(x: 0.58, y: 0.15, width: 0.36, height: 0.70)
                geomBase.rotationDegrees = 3.5

                if let croppedBaseCI = ImagePipeline.shared.renderCIImage(from: tmpSplit, edits: geomBase, maxLongEdge: 512, hdrEnabled: false),
                   let patchCG = ctx.createCGImage(croppedBaseCI, from: croppedBaseCI.extent, format: .RGBA8, colorSpace: srgb) {
                    let cropStroke = HealingStroke(
                        id: UUID(),
                        mode: .flux2Generative,
                        points: [HealingPoint(x: 0.5, y: 0.5)],
                        sourceOffset: HealingPoint(x: 0, y: 0),
                        radius: 0.15,
                        feather: 0.10,
                        opacity: 1.0,
                        seed: 101,
                        steps: 4,
                        prompt: "",
                        roiScale: 2.2
                    )
                    Flux2InpaintingEngine.shared.storePatchForTesting(
                        stroke: cropStroke,
                        cgImage: patchCG,
                        normalizedCIROIRect: CGRect(x: 0, y: 0, width: 1, height: 1)
                    )
                    defer {
                        let k = Flux2InpaintingEngine.cacheKeyString(for: cropStroke)
                        try? FileManager.default.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(k).png"))
                        try? FileManager.default.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(k).json"))
                    }

                    var finalEdits = geomBase
                    finalEdits.exposure = 0.65
                    finalEdits.temperatureShift = -300
                    finalEdits.healingStrokes = [cropStroke]
                    if let outCI = ImagePipeline.shared.renderCIImage(from: tmpSplit, edits: finalEdits, maxLongEdge: 512, hdrEnabled: false) {
                        var centerPx = [Float](repeating: 0, count: 4)
                        var outerPx = [Float](repeating: 0, count: 4)
                        let cx = Int(outCI.extent.midX)
                        let cy = Int(outCI.extent.midY)
                        ctx.render(outCI, toBitmap: &centerPx, rowBytes: 16, bounds: CGRect(x: cx, y: cy, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                        ctx.render(outCI, toBitmap: &outerPx, rowBytes: 16, bounds: CGRect(x: Int(outCI.extent.minX) + 12, y: Int(outCI.extent.minY) + 12, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                        let maxDiff = max(abs(centerPx[0] - outerPx[0]), max(abs(centerPx[1] - outerPx[1]), abs(centerPx[2] - outerPx[2])))
                        check(centerPx[2] > centerPx[0] && maxDiff < 0.015,
                              "Cropped+rotated generative healing must align 1:1 with post-crop lake pixels (center=\(centerPx), outer=\(outerPx), maxDiff=\(maxDiff))")
                        print("   Cropped+Rotated Pre-Grade Generative Healing Alignment OK (maxDiff=\(String(format: "%.4f", maxDiff)))")
                    }
                }
            }
        }

        // 33a-2. Spatially-varying 24px border-ring color harmonization check (eliminates sky/lake blue shift & seam)
        do {
            let sz = 128
            var refBuf = [UInt8](repeating: 255, count: sz * sz * 4)
            var genBuf = [UInt8](repeating: 255, count: sz * sz * 4)
            var mBuf = [UInt8](repeating: 0, count: sz * sz)
            for y in 0..<sz {
                for x in 0..<sz {
                    let i = y * sz + x
                    let isTop = y < sz / 2
                    let r0: UInt8 = isTop ? 160 : 95
                    let g0: UInt8 = isTop ? 158 : 96
                    let b0: UInt8 = isTop ? 154 : 92
                    refBuf[i * 4] = r0; refBuf[i * 4 + 1] = g0; refBuf[i * 4 + 2] = b0
                    // Simulate spatially-varying cool/bright drift: top +12B, bottom +28B -10R
                    let dr = isTop ? -4 : -10
                    let dg = isTop ? 2 : 6
                    let db = isTop ? 12 : 28
                    genBuf[i * 4] = UInt8(max(0, min(255, Int(r0) + dr)))
                    genBuf[i * 4 + 1] = UInt8(max(0, min(255, Int(g0) + dg)))
                    genBuf[i * 4 + 2] = UInt8(max(0, min(255, Int(b0) + db)))
                    if x >= 44 && x < 84 && y >= 28 && y < 100 {
                        mBuf[i] = 255
                    }
                }
            }
            if let rCtx = CGContext(data: &refBuf, width: sz, height: sz, bitsPerComponent: 8, bytesPerRow: sz * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
               let gCtx = CGContext(data: &genBuf, width: sz, height: sz, bitsPerComponent: 8, bytesPerRow: sz * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
               let refCG = rCtx.makeImage(), let genCG = gCtx.makeImage() {
                let (harmCG, summary) = Flux2InpaintingEngine.harmonizeBorderColor(
                    generatedCG: genCG, referenceCG: refCG, maskBytes: mBuf, size: sz, srgb: srgb
                )
                var outBuf = [UInt8](repeating: 255, count: sz * sz * 4)
                if let oCtx = CGContext(data: &outBuf, width: sz, height: sz, bitsPerComponent: 8, bytesPerRow: sz * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    oCtx.draw(harmCG, in: CGRect(x: 0, y: 0, width: sz, height: sz))
                    // Measure bottom-interior blue error (was +28 before harmonization, must drop < 6)
                    let idxBottom = (80 * sz + 64) * 4
                    let errB = abs(Int(outBuf[idxBottom + 2]) - Int(refBuf[idxBottom + 2]))
                    let idxTop = (40 * sz + 64) * 4
                    let errTopB = abs(Int(outBuf[idxTop + 2]) - Int(refBuf[idxTop + 2]))
                    print("   Border Color Harmonization OK: \(summary) | topΔB=\(errTopB), bottomΔB=\(errB)")
                    check(errB <= 6 && errTopB <= 6, "Spatially-varying border harmonization must eliminate local color shifts (got topΔB=\(errTopB), bottomΔB=\(errB))")
                }
            }
        }

        // 33b. Real-ESRGAN / fallback 512 -> 1024 upscaler latency benchmark (< 3.0s)
        if let test512 = ctx.createCGImage(
            scene.transformed(by: CGAffineTransform(scaleX: 512.0 / 1200.0, y: 512.0 / 800.0))
                .cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512)),
            from: CGRect(x: 0, y: 0, width: 512, height: 512),
            format: .RGBA8,
            colorSpace: srgb
        ) {
            let srStart = CFAbsoluteTimeGetCurrent()
            let srOut = ImagePipeline.shared.upscalePatchWithRealESRGAN(test512, targetSize: CGSize(width: 1024, height: 1024))
            let srElapsed = CFAbsoluteTimeGetCurrent() - srStart
            print(String(format: "   Real-ESRGAN 512->1024 upscaler: %.3fs (ok=%@)", srElapsed, srOut != nil ? "true" : "false"))
            check(srElapsed < 3.0, "Real-ESRGAN 512->1024 upscale took too long: \(srElapsed)s (budget < 3.0s)")
        }

        // 33c. LaMa / Seamless Heal end-to-end latency benchmark (< 2.5s)
        let seamlessStroke = HealingStroke(
            mode: .heal,
            points: [HealingPoint(x: 0.50, y: 0.52), HealingPoint(x: 0.50, y: 0.44)],
            sourceOffset: HealingPoint(x: 0.0, y: 0.0),
            radius: 0.05,
            feather: 0.20,
            opacity: 1.0
        )
        let healStart = CFAbsoluteTimeGetCurrent()
        let healOut = HealingBrushEngine.shared.apply(strokes: [seamlessStroke], to: scene)
        var healSample = [Float](repeating: 0, count: 4)
        ctx.render(healOut, toBitmap: &healSample, rowBytes: 16, bounds: CGRect(x: 600, y: 370, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        let healElapsed = CFAbsoluteTimeGetCurrent() - healStart
        print(String(format: "   Seamless Heal (LaMa=%@) 1200x800 render: %.3fs (centerLuma=%.2f)",
                     HealingBrushEngine.isLaMaAvailable ? "true" : "false", healElapsed,
                     0.2126 * healSample[0] + 0.7152 * healSample[1] + 0.0722 * healSample[2]))
        check(healElapsed < 2.5, "Seamless heal took too long: \(healElapsed)s (budget < 2.5s)")

        // 33d. Resident generative engine default & persistence check (default = .flux2)
        let savedResidentPref = ResidentGenerativeEngine.current
        UserDefaults.standard.removeObject(forKey: ResidentGenerativeEngine.userDefaultsKey)
        check(ResidentGenerativeEngine.current == .flux2, "Default ResidentGenerativeEngine must be .flux2")
        ResidentGenerativeEngine.current = .qwen
        check(ResidentGenerativeEngine.current == .qwen, "ResidentGenerativeEngine must persist .qwen")
        ResidentGenerativeEngine.current = savedResidentPref

        // 33e. Real end-to-end resident FLUX.2-klein-4B (4-bit FP16, 4 steps) benchmark + warm 2nd run + cache hit
        if Flux2InpaintingEngine.isAvailable && Flux2InpaintingEngine.isModelCached {
            defer { Flux2InpaintingEngine.shared.shutdownResidentWorker() }

            let benchStroke = HealingStroke(
                id: UUID(),
                mode: .flux2Generative,
                points: [HealingPoint(x: 0.50, y: 0.54), HealingPoint(x: 0.50, y: 0.46)],
                sourceOffset: HealingPoint(x: 0.0, y: 0.0),
                radius: 0.05,
                feather: 0.10,
                opacity: 1.0,
                seed: 777,
                steps: 4,
                prompt: "",
                roiScale: 2.2
            )
            let fluxStart = CFAbsoluteTimeGetCurrent()
            let fluxPatch = await Flux2InpaintingEngine.shared.inpaint(
                stroke: benchStroke,
                on: scene,
                useSeedVR2: true
            )
            let fluxElapsed = CFAbsoluteTimeGetCurrent() - fluxStart
            let snap = Flux2InpaintingEngine.shared.latestDebugSnapshot
            print(String(format: "   FLUX.2-klein-4B resident run #1 (incl. load): %.2fs (resident=%@, active=%.2fGB, upscaler=%@)",
                         fluxElapsed,
                         Flux2InpaintingEngine.shared.isResidentLoaded ? "true" : "false",
                         Flux2InpaintingEngine.shared.residentActiveGB,
                         snap?.upscalerUsed ?? "nil"))
            check(fluxPatch != nil, "FLUX.2-klein-4B real end-to-end inpaint must succeed")
            check(snap != nil && snap?.strokeID == benchStroke.id, "FLUX.2 debug snapshot must be recorded")
            check(Flux2InpaintingEngine.shared.isResidentLoaded, "FLUX.2 worker must remain resident in memory after run #1")
            check(fluxElapsed < 35.0, "FLUX.2-klein-4B run #1 exceeded 35s budget (got \(String(format: "%.2f", fluxElapsed))s)")

            if let patch = fluxPatch {
                var px = [Float](repeating: 0, count: 4)
                let midX = Int(patch.extent.midX)
                let midY = Int(patch.extent.midY)
                ctx.render(patch, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: midX, y: midY, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                let luma = 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2]
                check(luma > 0.02, "FLUX.2 generated patch must be non-black (got luma=\(luma))")
            }

            // Warm run #2 with different seed (no disk cache hit, reuses resident model + cached prompt embeddings)
            let benchStroke2 = HealingStroke(
                id: UUID(),
                mode: .flux2Generative,
                points: [HealingPoint(x: 0.50, y: 0.54), HealingPoint(x: 0.50, y: 0.46)],
                sourceOffset: HealingPoint(x: 0.0, y: 0.0),
                radius: 0.05,
                feather: 0.10,
                opacity: 1.0,
                seed: 778,
                steps: 4,
                prompt: "",
                roiScale: 2.2
            )
            let warmStart = CFAbsoluteTimeGetCurrent()
            let warmPatch = await Flux2InpaintingEngine.shared.inpaint(
                stroke: benchStroke2,
                on: scene,
                useSeedVR2: true
            )
            let warmElapsed = CFAbsoluteTimeGetCurrent() - warmStart
            print(String(format: "   FLUX.2-klein-4B resident run #2 (warm, zero reload): %.2fs (resident=%@)",
                         warmElapsed,
                         Flux2InpaintingEngine.shared.isResidentLoaded ? "true" : "false"))
            check(warmPatch != nil && Flux2InpaintingEngine.shared.isResidentLoaded, "Warm resident run #2 must succeed and stay resident")
            check(warmElapsed < 35.0, "FLUX.2-klein-4B warm resident run #2 exceeded 35s budget (got \(String(format: "%.2f", warmElapsed))s)")

            // Cache hit latency benchmark (< 50ms)
            let cacheStart = CFAbsoluteTimeGetCurrent()
            let cachedPatch = await Flux2InpaintingEngine.shared.inpaint(stroke: benchStroke, on: scene, useSeedVR2: true)
            let cacheMs = (CFAbsoluteTimeGetCurrent() - cacheStart) * 1000.0
            print(String(format: "   FLUX.2 cache hit latency: %.2f ms", cacheMs))
            check(cachedPatch != nil && cacheMs < 50.0, "FLUX.2 cache hit must be < 50 ms (got \(cacheMs) ms)")

            // Clean up benchmark stroke disk caches so next verification run always measures real inference
            let cacheDir = Flux2InpaintingEngine.diskPatchCacheFolder
            for s in [benchStroke, benchStroke2] {
                let key = Flux2InpaintingEngine.cacheKeyString(for: s)
                try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent("\(key).png"))
                try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent("\(key).json"))
            }

            Flux2InpaintingEngine.shared.shutdownResidentWorker()
            check(!Flux2InpaintingEngine.shared.isResidentLoaded, "shutdownResidentWorker must release resident worker cleanly")
        } else {
            print("   (Skipping live FLUX.2 inference benchmark: CLI or cached weights not present)")
        }
        print("   Real AI Healing Performance Benchmarks OK")
    }

    static func runColorSeamDiagnostic(imagePath: String) async throws {
        defer { Flux2InpaintingEngine.shared.shutdownResidentWorker() }
        let url = URL(fileURLWithPath: imagePath)
        let ctx = ImagePipeline.shared.context
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!

        func extractRGBA(_ cg: CGImage, width: Int, height: Int, space: CGColorSpace) -> [UInt8] {
            var buf = [UInt8](repeating: 255, count: width * height * 4)
            if let c = CGContext(data: &buf, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                c.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            return buf
        }

        func diffStats(_ a: [UInt8], _ b: [UInt8], strideStep: Int = 1) -> (dR: Double, dG: Double, dB: Double, meanAbs: Double, maxAbs: Int) {
            let n = min(a.count, b.count) / 4
            var sR = 0.0, sG = 0.0, sB = 0.0, sAbs = 0.0, mx = 0, cnt = 0
            var i = 0
            while i < n {
                let r = Int(b[i * 4]) - Int(a[i * 4])
                let g = Int(b[i * 4 + 1]) - Int(a[i * 4 + 1])
                let bl = Int(b[i * 4 + 2]) - Int(a[i * 4 + 2])
                sR += Double(r); sG += Double(g); sB += Double(bl)
                let ma = (abs(r) + abs(g) + abs(bl)) / 3
                sAbs += Double(abs(r) + abs(g) + abs(bl)) / 3.0
                if abs(r) > mx { mx = abs(r) }
                if abs(g) > mx { mx = abs(g) }
                if abs(bl) > mx { mx = abs(bl) }
                _ = ma
                cnt += 1
                i += strideStep
            }
            let d = max(1.0, Double(cnt))
            return (sR / d, sG / d, sB / d, sAbs / d, mx)
        }

        print("=== COLOR SEAM DIAGNOSTIC EXPERIMENT ===")
        print("Source photo: \(imagePath)")

        // Test both SDR and HDR + adjusted edits (warmth, exposure, contrast, appleNative)
        for isHDR in [false, true] {
            var edits = EditParameters()
            edits.selectedLook = .appleNative
            edits.exposure = 0.35
            edits.contrast = 0.15
            edits.temperatureShift = 300
            edits.vibrance = 0.15

            guard let baseCI = ImagePipeline.shared.renderCIImage(from: url, edits: edits, maxLongEdge: nil, hdrEnabled: isHDR) else {
                print("Failed to render baseCI")
                return
            }
            let extent = baseCI.extent
            print("\n--- Mode: \(isHDR ? "HDR" : "SDR") | Extent: \(Int(extent.width))x\(Int(extent.height)) ---")

            // EXPERIMENT 1: Identity Replace Test (zero AI change -> isolate color space / Real-ESRGAN / HDR bugs)
            let idStroke = HealingStroke(
                id: UUID(),
                mode: .flux2Generative,
                points: [HealingPoint(x: 0.60, y: 0.50)],
                sourceOffset: HealingPoint(x: 0, y: 0),
                radius: 0.08,
                feather: 0.10,
                opacity: 1.0,
                seed: 111,
                steps: 4,
                prompt: "",
                roiScale: 2.2
            )
            if let roiRect = Flux2InpaintingEngine.computeCIROIRect(for: idStroke, extent: extent) {
                let roiZero = CGRect(origin: .zero, size: roiRect.size)
                let roiCI = baseCI.cropped(to: roiRect)
                    .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                    .cropped(to: roiZero)
                let workRect = CGRect(x: 0, y: 0, width: 512, height: 512)
                let roi512CI = roiCI.transformed(by: CGAffineTransform(scaleX: 512.0 / roiRect.width, y: 512.0 / roiRect.height)).cropped(to: workRect)

                if let origROICG_srgb = ctx.createCGImage(roiCI, from: roiZero, format: .RGBA8, colorSpace: srgb),
                   let origROICG_p3 = ctx.createCGImage(roiCI, from: roiZero, format: .RGBA8, colorSpace: p3),
                   let work512CG = ctx.createCGImage(roi512CI, from: workRect, format: .RGBA8, colorSpace: srgb) {

                    // 1a. Check Real-ESRGAN color drift on exact identity 512->ROI
                    if let esrCG = ImagePipeline.shared.upscalePatchWithRealESRGAN(work512CG, targetSize: roiRect.size) {
                        let refBuf = extractRGBA(origROICG_srgb, width: origROICG_srgb.width, height: origROICG_srgb.height, space: srgb)
                        let esrBuf = extractRGBA(esrCG, width: origROICG_srgb.width, height: origROICG_srgb.height, space: srgb)
                        let st = diffStats(refBuf, esrBuf, strideStep: 4)
                        print(String(format: "  [Exp 1a] Real-ESRGAN Identity Drift (sRGB): ΔRGB=(%+.2f, %+.2f, %+.2f) meanAbs=%.2f max=%d", st.dR, st.dG, st.dB, st.meanAbs, st.maxAbs))
                    }

                    // 1b. Check CIImage(cgImage: sRGB) -> HealingBrushEngine.apply onto baseCI (extendedLinearDisplayP3)
                    let normCI = CGRect(
                        x: (roiRect.minX - extent.minX) / extent.width,
                        y: (roiRect.minY - extent.minY) / extent.height,
                        width: roiRect.width / extent.width,
                        height: roiRect.height / extent.height
                    )
                    Flux2InpaintingEngine.shared.storePatchForTesting(stroke: idStroke, cgImage: origROICG_srgb, normalizedCIROIRect: normCI)
                    let compCI = HealingBrushEngine.shared.apply(strokes: [idStroke], to: baseCI)
                    let compROICI = compCI.cropped(to: roiRect)
                        .transformed(by: CGAffineTransform(translationX: -roiRect.origin.x, y: -roiRect.origin.y))
                        .cropped(to: roiZero)
                    if let compCG_p3 = ctx.createCGImage(compROICI, from: roiZero, format: .RGBA8, colorSpace: p3) {
                        let refP3 = extractRGBA(origROICG_p3, width: origROICG_p3.width, height: origROICG_p3.height, space: p3)
                        let compP3 = extractRGBA(compCG_p3, width: origROICG_p3.width, height: origROICG_p3.height, space: p3)
                        let st = diffStats(refP3, compP3, strideStep: 4)
                        print(String(format: "  [Exp 1b] sRGB Patch -> LinearP3 Composite Identity Drift (P3): ΔRGB=(%+.2f, %+.2f, %+.2f) meanAbs=%.2f max=%d", st.dR, st.dG, st.dB, st.meanAbs, st.maxAbs))
                    }
                    // Clean up test cache
                    let k = Flux2InpaintingEngine.cacheKeyString(for: idStroke)
                    try? FileManager.default.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(k).png"))
                    try? FileManager.default.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(k).json"))
                }
            }

            // EXPERIMENT 2: Real FLUX.2-klein-4B replace on lake/mountain region (run once in HDR mode)
            if isHDR {
                let realStroke = HealingStroke(
                    id: UUID(),
                    mode: .flux2Generative,
                    points: [HealingPoint(x: 0.62, y: 0.44), HealingPoint(x: 0.65, y: 0.50)],
                    sourceOffset: HealingPoint(x: 0, y: 0),
                    radius: 0.06,
                    feather: 0.10,
                    opacity: 1.0,
                    seed: 4242,
                    steps: 4,
                    prompt: "",
                    roiScale: 2.2
                )
                let _ = await Flux2InpaintingEngine.shared.inpaint(stroke: realStroke, on: baseCI, useSeedVR2: false)
                if let snap = Flux2InpaintingEngine.shared.latestDebugSnapshot {
                    let w = 512
                    let ref512 = extractRGBA(snap.roiInput, width: w, height: w, space: srgb)
                    let raw512 = extractRGBA(snap.flux2RawOutput, width: w, height: w, space: srgb)
                    let mat512 = extractRGBA(snap.colorMatchedOutput, width: w, height: w, space: srgb)
                    let fin512 = extractRGBA(snap.finalComposited, width: w, height: w, space: srgb)
                    let stRaw = diffStats(ref512, raw512)
                    let stMat = diffStats(ref512, mat512)
                    let stFin = diffStats(ref512, fin512)
                    print("  [Exp 2] Real FLUX.2 Snapshot (upscaler=\(snap.upscalerUsed), \(snap.borderMatchSummary)):")
                    print(String(format: "     rawFlux vs ref:      ΔRGB=(%+.2f, %+.2f, %+.2f) meanAbs=%.2f max=%d", stRaw.dR, stRaw.dG, stRaw.dB, stRaw.meanAbs, stRaw.maxAbs))
                    print(String(format: "     aligned+SR vs ref:   ΔRGB=(%+.2f, %+.2f, %+.2f) meanAbs=%.2f max=%d", stMat.dR, stMat.dG, stMat.dB, stMat.meanAbs, stMat.maxAbs))
                    print(String(format: "     finalComp vs ref:    ΔRGB=(%+.2f, %+.2f, %+.2f) meanAbs=%.2f max=%d", stFin.dR, stFin.dG, stFin.dB, stFin.meanAbs, stFin.maxAbs))

                    // Measure exact color step RIGHT AT THE MASK BOUNDARY in finalComposited vs ref!
                    // Compare unmasked outer strip (x in 0..80) vs center masked area (x in 220..292)
                    var outR = 0.0, outG = 0.0, outB = 0.0, outN = 0.0
                    var inR = 0.0, inG = 0.0, inB = 0.0, inN = 0.0
                    for y in 200..<312 {
                        for x in 10..<90 {
                            let i = (y * w + x) * 4
                            outR += Double(fin512[i]) - Double(ref512[i])
                            outG += Double(fin512[i+1]) - Double(ref512[i+1])
                            outB += Double(fin512[i+2]) - Double(ref512[i+2])
                            outN += 1
                        }
                        for x in 220..<292 {
                            let i = (y * w + x) * 4
                            inR += Double(fin512[i]) - Double(ref512[i])
                            inG += Double(fin512[i+1]) - Double(ref512[i+1])
                            inB += Double(fin512[i+2]) - Double(ref512[i+2])
                            inN += 1
                        }
                    }
                    print(String(format: "     Outer unmasked ΔRGB: (%+.2f, %+.2f, %+.2f)", outR/outN, outG/outN, outB/outN))
                    print(String(format: "     Inner masked   ΔRGB: (%+.2f, %+.2f, %+.2f)", inR/inN, inG/inN, inB/inN))

                    // Save visual artifacts to scratch so we can inspect them directly
                    let scratch = URL(fileURLWithPath: "/Users/hsucw/.gemini/antigravity/brain/c4804972-44ef-40b7-a768-6f99441a8373/scratch")
                    try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                    func savePNG(_ cg: CGImage, _ name: String) {
                        let u = scratch.appendingPathComponent(name)
                        if let d = CGImageDestinationCreateWithURL(u as CFURL, "public.png" as CFString, 1, nil) {
                            CGImageDestinationAddImage(d, cg, nil)
                            CGImageDestinationFinalize(d)
                        }
                    }
                    savePNG(snap.roiInput, "diag_1_roi_input.png")
                    savePNG(snap.flux2RawOutput, "diag_2_flux2_raw.png")
                    savePNG(snap.colorMatchedOutput, "diag_3_harmonized_sr.png")
                    savePNG(snap.finalComposited, "diag_4_final_composited.png")
                }
                let k = Flux2InpaintingEngine.cacheKeyString(for: realStroke)
                try? FileManager.default.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(k).png"))
                try? FileManager.default.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(k).json"))
            }
        }
        print("=== DIAGNOSTIC COMPLETE ===")
    }

    static func runDesktop50PhotoBenchmark(targetCount: Int = 50) async throws {
        defer { Flux2InpaintingEngine.shared.shutdownResidentWorker() }
        let fm = FileManager.default
        let desktop = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let exts: Set<String> = ["jpg", "jpeg", "png", "cr3"]
        func collectDesktopPhotos() -> [URL] {
            var seenStems: Set<String> = []
            var list: [URL] = []
            if let enumerator = fm.enumerator(at: desktop, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                for case let fileURL as URL in enumerator {
                    let ext = fileURL.pathExtension.lowercased()
                    guard exts.contains(ext) else { continue }
                    let stem = fileURL.deletingPathExtension().lastPathComponent.lowercased()
                    guard !seenStems.contains(stem) else { continue }
                    seenStems.insert(stem)
                    list.append(fileURL)
                }
            }
            list.sort { $0.path < $1.path }
            return list
        }
        let allCandidates = collectDesktopPhotos()

        // Evenly sample across all unique Desktop photos for maximum scene diversity
        var selected: [URL] = []
        if allCandidates.count <= targetCount {
            selected = allCandidates
        } else {
            let step = Double(allCandidates.count) / Double(targetCount)
            for i in 0..<targetCount {
                let idx = min(allCandidates.count - 1, Int(Double(i) * step))
                selected.append(allCandidates[idx])
            }
        }

        let artifactDir = URL(fileURLWithPath: "/Users/hsucw/.gemini/antigravity/brain/c4804972-44ef-40b7-a768-6f99441a8373")
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

        func extractGray(_ cg: CGImage, size: Int) -> [Float] {
            var rgba = [UInt8](repeating: 255, count: size * size * 4)
            if let c = CGContext(data: &rgba, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                c.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
            }
            var gray = [Float](repeating: 0, count: size * size)
            for i in 0..<(size * size) {
                gray[i] = 0.2126 * Float(rgba[i * 4]) + 0.7152 * Float(rgba[i * 4 + 1]) + 0.0722 * Float(rgba[i * 4 + 2])
            }
            return gray
        }

        func laplacianStd(_ gray: [Float], size: Int, x0: Int, y0: Int, x1: Int, y1: Int) -> Double {
            var sum = 0.0, sum2 = 0.0, cnt = 0.0
            let minX = max(1, x0), maxX = min(size - 2, x1)
            let minY = max(1, y0), maxY = min(size - 2, y1)
            for y in minY..<maxY {
                let row = y * size
                for x in minX..<maxX {
                    let lap = Double(4.0 * gray[row + x] - gray[row + x - 1] - gray[row + x + 1] - gray[row - size + x] - gray[row + size + x])
                    sum += lap
                    sum2 += lap * lap
                    cnt += 1.0
                }
            }
            guard cnt > 10 else { return 1.0 }
            let mean = sum / cnt
            return sqrt(max(0.0, sum2 / cnt - mean * mean))
        }

        func extractRGB(_ cg: CGImage, size: Int) -> [UInt8] {
            var rgba = [UInt8](repeating: 255, count: size * size * 4)
            if let c = CGContext(data: &rgba, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                c.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
            }
            return rgba
        }

        print("=== DESKTOP \(selected.count)-PHOTO GENERATIVE HEALING BENCHMARK ===")
        print("Found \(allCandidates.count) unique photos on ~/Desktop, sampled \(selected.count) diverse photos.")
        fflush(stdout)

        struct PhotoResult {
            let index: Int
            let name: String
            let elapsed: Double
            let seamDeltaRGB: Double
            let texRatio: Double
            let passed: Bool
            let beforeCG: CGImage
            let afterCG: CGImage
        }

        var results: [PhotoResult] = []
        let spots: [(Double, Double)] = [
            (0.50, 0.50), (0.38, 0.48), (0.62, 0.52), (0.50, 0.38), (0.45, 0.62)
        ]

        var totalElapsed = 0.0
        var passCount = 0
        var smudgeCount = 0
        var seamFailCount = 0

        for (idx, fileURL) in selected.enumerated() {
            var edits = EditParameters()
            edits.selectedLook = .appleNative
            guard let baseCI = ImagePipeline.shared.renderCIImage(from: fileURL, edits: edits, maxLongEdge: 1600, hdrEnabled: true) else {
                print("[\(idx + 1)/\(selected.count)] SKIP (failed decode): \(fileURL.lastPathComponent)")
                continue
            }
            let pt = spots[idx % spots.count]
            let stroke = HealingStroke(
                id: UUID(),
                mode: .flux2Generative,
                points: [
                    HealingPoint(x: pt.0 - 0.03, y: pt.1),
                    HealingPoint(x: pt.0 + 0.03, y: pt.1)
                ],
                sourceOffset: HealingPoint(x: 0, y: 0),
                radius: 0.055,
                feather: 0.10,
                opacity: 1.0,
                seed: UInt32(1000 + idx),
                steps: 4,
                prompt: "",
                roiScale: 2.2
            )

            let t0 = CFAbsoluteTimeGetCurrent()
            let patch = await Flux2InpaintingEngine.shared.inpaint(stroke: stroke, on: baseCI, useSeedVR2: false)
            let dt = CFAbsoluteTimeGetCurrent() - t0
            totalElapsed += dt

            // Clean disk cache for this test stroke right away
            let key = Flux2InpaintingEngine.cacheKeyString(for: stroke)
            try? fm.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(key).png"))
            try? fm.removeItem(at: Flux2InpaintingEngine.diskPatchCacheFolder.appendingPathComponent("\(key).json"))

            guard patch != nil, let snap = Flux2InpaintingEngine.shared.latestDebugSnapshot else {
                print(String(format: "[%02d/%02d] FAIL (nil output) %.1fs | %@", idx + 1, selected.count, dt, fileURL.lastPathComponent))
                fflush(stdout)
                continue
            }

            let sz = 256
            let refRGB = extractRGB(snap.roiInput, size: sz)
            let finRGB = extractRGB(snap.finalComposited, size: sz)
            let refGray = extractGray(snap.roiInput, size: sz)
            let finGray = extractGray(snap.finalComposited, size: sz)

            // Measure seam color delta between outer ring (margin 24..64) and inner masked center (96..160)
            var outDiff = 0.0, outN = 0.0
            var inDiff = 0.0, inN = 0.0
            for y in 96..<160 {
                for x in 24..<64 {
                    let i = (y * sz + x) * 4
                    outDiff += Double(abs(Int(finRGB[i]) - Int(refRGB[i])) + abs(Int(finRGB[i+1]) - Int(refRGB[i+1])) + abs(Int(finRGB[i+2]) - Int(refRGB[i+2]))) / 3.0
                    outN += 1.0
                }
                for x in 96..<160 {
                    let i = (y * sz + x) * 4
                    inDiff += Double(abs(Int(finRGB[i]) - Int(refRGB[i])) + abs(Int(finRGB[i+1]) - Int(refRGB[i+1])) + abs(Int(finRGB[i+2]) - Int(refRGB[i+2]))) / 3.0
                    inN += 1.0
                }
            }
            // Also measure exact mean color jump right across the mask edge (border band vs center)
            var inR = 0.0, inG = 0.0, inB = 0.0, bR = 0.0, bG = 0.0, bB = 0.0, bn = 0.0
            for y in 96..<160 {
                for x in 96..<160 {
                    let i = (y * sz + x) * 4
                    inR += Double(finRGB[i]); inG += Double(finRGB[i+1]); inB += Double(finRGB[i+2])
                }
                for x in [64, 68, 72, 184, 188, 192] {
                    let i = (y * sz + x) * 4
                    bR += Double(refRGB[i]); bG += Double(refRGB[i+1]); bB += Double(refRGB[i+2])
                    bn += 1.0
                }
            }
            let seamDelta = (abs(inR / inN - bR / bn) + abs(inG / inN - bG / bn) + abs(inB / inN - bB / bn)) / 3.0

            // Measure texture / focus-softness ratio: generated center Laplacian vs surrounding ring Laplacian
            let refSurroundTex = (
                laplacianStd(refGray, size: sz, x0: 24, y0: 24, x1: 232, y1: 72) +
                laplacianStd(refGray, size: sz, x0: 24, y0: 184, x1: 232, y1: 232)
            ) * 0.5
            let genCenterTex = laplacianStd(finGray, size: sz, x0: 96, y0: 96, x1: 160, y1: 160)
            let texRatio = genCenterTex / max(1.5, refSurroundTex)

            let isSmudge = (refSurroundTex > 4.0 && texRatio < 0.28)
            let isSeamBad = (seamDelta > 28.0)
            let ok = !isSmudge && !isSeamBad
            if ok { passCount += 1 }
            if isSmudge { smudgeCount += 1 }
            if isSeamBad { seamFailCount += 1 }

            print(String(format: "[%02d/%02d] %@ | %.1fs | seamΔ=%.1f | texRatio=%.2f (surr=%.1f, gen=%.1f) | %@",
                         idx + 1, selected.count, ok ? "PASS" : "WARN", dt, seamDelta, texRatio, refSurroundTex, genCenterTex, fileURL.lastPathComponent))
            fflush(stdout)

            results.append(PhotoResult(
                index: idx + 1,
                name: fileURL.lastPathComponent,
                elapsed: dt,
                seamDeltaRGB: seamDelta,
                texRatio: texRatio,
                passed: ok,
                beforeCG: snap.roiInput,
                afterCG: snap.finalComposited
            ))
        }

        // Render contact sheets (10 before|after pairs per sheet -> 5 sheets for 50 photos)
        let perSheet = 10
        let cellW = 240
        let cellH = 240
        let pad = 8
        let cols = 2 // 2 pairs per row (4 images wide)
        let rows = 5
        let sheetW = cols * (cellW * 2 + pad) + pad
        let sheetH = rows * (cellH + pad) + pad

        var sheetIdx = 0
        var offset = 0
        while offset < results.count {
            sheetIdx += 1
            let slice = Array(results[offset..<min(results.count, offset + perSheet)])
            offset += perSheet

            if let sheetCtx = CGContext(
                data: nil, width: sheetW, height: sheetH, bitsPerComponent: 8, bytesPerRow: sheetW * 4,
                space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                sheetCtx.setFillColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
                sheetCtx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))
                for (j, item) in slice.enumerated() {
                    let r = j / cols
                    let c = j % cols
                    let x0 = pad + c * (cellW * 2 + pad)
                    let y0 = sheetH - pad - (r + 1) * cellH - r * pad
                    sheetCtx.draw(item.beforeCG, in: CGRect(x: x0, y: y0, width: cellW, height: cellH))
                    sheetCtx.draw(item.afterCG, in: CGRect(x: x0 + cellW, y: y0, width: cellW, height: cellH))
                    // Draw thin divider line between Before & After
                    sheetCtx.setStrokeColor(red: 0.0, green: 0.9, blue: 1.0, alpha: 0.8)
                    sheetCtx.setLineWidth(2.0)
                    sheetCtx.move(to: CGPoint(x: x0 + cellW, y: y0))
                    sheetCtx.addLine(to: CGPoint(x: x0 + cellW, y: y0 + cellH))
                    sheetCtx.strokePath()
                }
                if let sheetCG = sheetCtx.makeImage() {
                    let outURL = artifactDir.appendingPathComponent("desktop50_sheet_\(sheetIdx).png")
                    if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, "public.png" as CFString, 1, nil) {
                        CGImageDestinationAddImage(dest, sheetCG, nil)
                        CGImageDestinationFinalize(dest)
                    }
                    print("Saved contact sheet: \(outURL.path)")
                }
            }
        }

        let avgTime = results.isEmpty ? 0 : totalElapsed / Double(results.count)
        let avgSeam = results.isEmpty ? 0 : results.map(\.seamDeltaRGB).reduce(0, +) / Double(results.count)
        let avgTex = results.isEmpty ? 0 : results.map(\.texRatio).reduce(0, +) / Double(results.count)
        print(String(format: "\n=== SUMMARY: %d/%d PASSED (%.1f%%) | avgTime=%.2fs | avgSeamΔ=%.2f | avgTexRatio=%.2f | smudges=%d | seamWarns=%d ===",
                     passCount, results.count,
                     results.isEmpty ? 0 : (Double(passCount) / Double(results.count) * 100.0),
                     avgTime, avgSeam, avgTex, smudgeCount, seamFailCount))
    }

    static func verifyLinkedImportAndMiniLibrary(tempRoot: URL, sampleImageURL: URL) async throws {
        let fm = FileManager.default
        let sourceFolder = tempRoot.appendingPathComponent("LinkedSourceFolder", isDirectory: true)
        let lib1Root = tempRoot.appendingPathComponent("LinkedLib1", isDirectory: true)
        let lib2Root = tempRoot.appendingPathComponent("LinkedLib2", isDirectory: true)
        try fm.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: lib1Root, withIntermediateDirectories: true)
        try fm.createDirectory(at: lib2Root, withIntermediateDirectories: true)

        let srcPhoto1 = sourceFolder.appendingPathComponent("LINK_001.png")
        let srcPhoto2 = sourceFolder.appendingPathComponent("LINK_002.png")
        try fm.copyItem(at: sampleImageURL, to: srcPhoto1)
        let distinctCI = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 320, y: 240),
            "inputColor0": CIColor(red: 0.1, green: 0.2, blue: 0.8),
            "inputColor1": CIColor(red: 0.2, green: 0.85, blue: 0.3)
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 320, height: 240))
        try ImagePipeline.shared.context.writePNGRepresentation(
            of: distinctCI,
            to: srcPhoto2,
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [:]
        )

        // 34a. Link-only import (0-byte copy: creates symlink + stores linkedSourcePath)
        let candidates1 = PhotoImporter.scanImportCandidates(
            from: sourceFolder,
            libraryRoot: lib1Root,
            allowedExtensions: ["png"]
        )
        check(candidates1.count == 2, "Expected 2 PNG candidates in LinkedSourceFolder, got \(candidates1.count)")

        let catalog1 = try CatalogStore(libraryRoot: lib1Root)
        let imported1 = try await PhotoImporter.importCandidates(
            candidates1,
            into: catalog1,
            skipExisting: true,
            autoApplyAppleStyle: false,
            linkInPlace: true
        )
        check(imported1.count == 2, "Expected 2 linked photos imported, got \(imported1.count)")
        guard var linkedAsset = imported1.first(where: { $0.fileName == "LINK_001.png" }) else {
            check(false, "Missing LINK_001.png in imported linked assets")
            return
        }
        check(linkedAsset.isLinked, "Imported photo with linkInPlace=true must have isLinked == true")
        let linkedURL = linkedAsset.linkedSourcePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
        check(linkedURL == srcPhoto1.resolvingSymlinksInPath(),
              "linkedSourcePath must point to original file: expected \(srcPhoto1.resolvingSymlinksInPath().path), got \(String(describing: linkedURL?.path))")

        let destLinkURL = lib1Root.appendingPathComponent(linkedAsset.relativePath)
        let linkAttrs = try fm.attributesOfItem(atPath: destLinkURL.path)
        check((linkAttrs[.type] as? FileAttributeType) == .typeSymbolicLink,
              "Destination inside libraryRoot must be a symbolic link, not a copied regular file")
        let resolvedURL = await catalog1.fileURL(for: linkedAsset)
        check(resolvedURL.standardizedFileURL == srcPhoto1.standardizedFileURL,
              "CatalogStore.fileURL(for:) must resolve linked photo to original source path")

        // Reconciliation must preserve linked photos and must NOT re-import symlinks
        let reconcile = await LibraryMaintenance.reconcileLibraryWithDisk(in: catalog1)
        check(reconcile.removedMissingFromDisk == 0 && reconcile.addedFromDisk == 0,
              "reconcileLibraryWithDisk must preserve linked photos (removed=\(reconcile.removedMissingFromDisk), added=\(reconcile.addedFromDisk))")

        // 34b. Attach edits, rating, caption, local mask PNG, and FLUX.2 patch, then backup to `<sourceFolder>/photos.vs/`
        let lib1MasksDir = lib1Root.appendingPathComponent(".r5studio/masks", isDirectory: true)
        try fm.createDirectory(at: lib1MasksDir, withIntermediateDirectories: true)
        let maskFileName = "test_minilib_mask_\(UUID().uuidString).png"
        let maskData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x42, 0x99])
        try maskData.write(to: lib1MasksDir.appendingPathComponent(maskFileName))

        let fluxStroke = HealingStroke(
            mode: .flux2Generative,
            points: [HealingPoint(x: 0.4, y: 0.4), HealingPoint(x: 0.5, y: 0.5)],
            sourceOffset: HealingPoint(x: 0.0, y: 0.0),
            radius: 0.04,
            feather: 0.1,
            opacity: 1.0,
            seed: 4242,
            steps: 4,
            prompt: "minilib test prompt",
            roiScale: 2.4
        )
        let patchKey = Flux2InpaintingEngine.cacheKeyString(for: fluxStroke)
        let patchDir = Flux2InpaintingEngine.diskPatchCacheFolder
        try fm.createDirectory(at: patchDir, withIntermediateDirectories: true)
        let localPatchPNG = patchDir.appendingPathComponent("\(patchKey).png")
        let localPatchJSON = patchDir.appendingPathComponent("\(patchKey).json")
        let patchPNGBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02, 0x03, 0x04])
        let patchJSONBytes = Data("{\"originX\":10,\"originY\":20,\"width\":64,\"height\":64}".utf8)
        try patchPNGBytes.write(to: localPatchPNG)
        try patchJSONBytes.write(to: localPatchJSON)
        defer {
            try? fm.removeItem(at: localPatchPNG)
            try? fm.removeItem(at: localPatchJSON)
        }

        linkedAsset.edits.exposure = 0.65
        linkedAsset.edits.maskLayers = [
            MaskLayerConfig(name: "主體", kind: .subject, maskFileName: maskFileName)
        ]
        linkedAsset.edits.healingStrokes = [fluxStroke]
        linkedAsset.rating = 4
        linkedAsset.caption = "MiniLib Test"
        try await catalog1.upsertPhoto(linkedAsset)

        guard let backupSummary = MiniLibraryStore.shared.backupFolderSync(
            sourceFolder,
            assets: [linkedAsset],
            localMasksDirectory: lib1MasksDir
        ) else {
            check(false, "MiniLibraryStore.backupFolderSync returned nil on writable folder")
            return
        }
        check(backupSummary.backedUpPhotos == 1 && backupSummary.copiedMasks == 1 && backupSummary.copiedPatches == 1,
              "MiniLibrary backup expected 1 photo, 1 mask, 1 patch; got photos=\(backupSummary.backedUpPhotos) masks=\(backupSummary.copiedMasks) patches=\(backupSummary.copiedPatches)")

        let miniDir = sourceFolder.appendingPathComponent("photos.vs", isDirectory: true)
        check(fm.fileExists(atPath: miniDir.appendingPathComponent("manifest.json").path), "photos.vs/manifest.json missing")
        check(fm.fileExists(atPath: miniDir.appendingPathComponent("masks/\(maskFileName)").path), "photos.vs/masks PNG missing")
        check(fm.fileExists(atPath: miniDir.appendingPathComponent("patches/\(patchKey).png").path), "photos.vs/patches PNG missing")
        check(fm.fileExists(atPath: miniDir.appendingPathComponent("patches/\(patchKey).json").path), "photos.vs/patches JSON missing")

        // Scanner must skip `photos.vs/` so backup mask/patch PNGs are NEVER listed as import candidates
        let rescanAfterBackup = PhotoImporter.scanImportCandidates(
            from: sourceFolder,
            libraryRoot: lib2Root,
            allowedExtensions: ["png"]
        )
        check(rescanAfterBackup.count == 2,
              "scanImportCandidates must skip photos.vs/ (expected 2 source PNGs, got \(rescanAfterBackup.count))")

        // 34c. Wipe local FLUX.2 patch cache and re-import into a brand-new CatalogStore to verify full restore
        try? fm.removeItem(at: localPatchPNG)
        try? fm.removeItem(at: localPatchJSON)
        check(!fm.fileExists(atPath: localPatchPNG.path), "Local FLUX.2 patch must be cleared before restore test")

        let catalog2 = try CatalogStore(libraryRoot: lib2Root)
        let imported2 = try await PhotoImporter.importCandidates(
            rescanAfterBackup,
            into: catalog2,
            skipExisting: true,
            autoApplyAppleStyle: true,
            linkInPlace: true
        )
        guard let restoredAsset = imported2.first(where: { $0.fileName == "LINK_001.png" }) else {
            check(false, "Missing restored LINK_001.png in brand-new catalog")
            return
        }
        check(abs(restoredAsset.edits.exposure - 0.65) < 0.001,
              "Restored exposure expected 0.65, got \(restoredAsset.edits.exposure)")
        check(restoredAsset.rating == 4, "Restored rating expected 4, got \(restoredAsset.rating)")
        check(restoredAsset.caption == "MiniLib Test", "Restored caption mismatch: \(restoredAsset.caption)")
        check(restoredAsset.edits.maskLayers.first?.maskFileName == maskFileName, "Restored mask config missing")
        let restoredMaskURL = lib2Root.appendingPathComponent(".r5studio/masks/\(maskFileName)")
        check((try? Data(contentsOf: restoredMaskURL)) == maskData, "Restored local mask PNG bytes mismatch")
        check((try? Data(contentsOf: localPatchPNG)) == patchPNGBytes, "Restored FLUX.2 patch PNG bytes mismatch")
        check((try? Data(contentsOf: localPatchJSON)) == patchJSONBytes, "Restored FLUX.2 patch JSON bytes mismatch")

        // 34d. Safe deletion of linked photo: removes symlink + DB row, NEVER touches original file
        let reclaimed = try await catalog1.permanentlyDeletePhotos(ids: [linkedAsset.id])
        check(reclaimed == 0, "Permanently deleting a linked photo should reclaim 0 bytes of original file, got \(reclaimed)")
        check(!fm.fileExists(atPath: destLinkURL.path), "Symlink inside libraryRoot must be removed on permanent delete")
        check(fm.fileExists(atPath: srcPhoto1.path), "Original source file MUST remain untouched after deleting linked photo!")
        let remaining1 = try await catalog1.loadAllPhotos()
        check(!remaining1.contains(where: { $0.id == linkedAsset.id }), "Deleted linked photo row must be removed from SQLite")
        print("   Link-Only Import (0-byte copy), photos.vs Backup & Restore, and Safe Deletion OK")
    }
}
