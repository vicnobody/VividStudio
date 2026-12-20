import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct PhotoFingerprint: Sendable, Equatable {
    public let id: UUID
    public let relativePath: String
    public let fileName: String
    public let captureDate: Date
    public let width: Int
    public let height: Int
    public let cameraModel: String?
    public let fileSize: UInt64?
    public let thumbDHash: UInt64?

    public init(
        id: UUID,
        relativePath: String,
        fileName: String,
        captureDate: Date,
        width: Int,
        height: Int,
        cameraModel: String?,
        fileSize: UInt64?,
        thumbDHash: UInt64?
    ) {
        self.id = id
        self.relativePath = relativePath
        self.fileName = fileName
        self.captureDate = captureDate
        self.width = width
        self.height = height
        self.cameraModel = cameraModel
        self.fileSize = fileSize
        self.thumbDHash = thumbDHash
    }
}

public actor CatalogStore {
    public let libraryRoot: URL
    public let catalogDirectory: URL
    public let thumbnailsDirectory: URL
    public let metadataDirectory: URL
    public let proxiesDirectory: URL
    public let tempDirectory: URL
    private let dbURL: URL
    private let connection: SQLiteConnection

    private final class SQLiteConnection: @unchecked Sendable {
        let handle: OpaquePointer
        init(handle: OpaquePointer) { self.handle = handle }
        deinit { sqlite3_close(handle) }
    }

    private var db: OpaquePointer { connection.handle }

    public static var defaultLibraryRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures", isDirectory: true)
            .appendingPathComponent("VividStudio", isDirectory: true)
    }

    public init(libraryRoot: URL = CatalogStore.defaultLibraryRoot) throws {
        self.libraryRoot = libraryRoot
        self.catalogDirectory = libraryRoot.appendingPathComponent(".r5studio", isDirectory: true)
        self.thumbnailsDirectory = catalogDirectory.appendingPathComponent("thumbnails", isDirectory: true)
        self.metadataDirectory = catalogDirectory.appendingPathComponent("metadata", isDirectory: true)
        self.proxiesDirectory = catalogDirectory.appendingPathComponent("proxies", isDirectory: true)
        self.tempDirectory = catalogDirectory.appendingPathComponent("temp", isDirectory: true)
        self.dbURL = catalogDirectory.appendingPathComponent("catalog.sqlite")

        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: catalogDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: proxiesDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        let handle = try Self.openDatabase(at: dbURL)
        self.connection = SQLiteConnection(handle: handle)
        try Self.createTables(on: handle)
    }

    private static func openDatabase(at dbURL: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        if sqlite3_open(dbURL.path, &handle) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
            throw NSError(domain: "VividStudio.Catalog", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        guard let handle else {
            throw NSError(domain: "VividStudio.Catalog", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to open SQLite database"])
        }
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        return handle
    }

    private static func createTables(on db: OpaquePointer) throws {
        let sql = """
        CREATE TABLE IF NOT EXISTS photos (
            id TEXT PRIMARY KEY,
            relative_path TEXT UNIQUE NOT NULL,
            file_name TEXT NOT NULL,
            capture_date REAL NOT NULL,
            import_date REAL NOT NULL,
            rating INTEGER NOT NULL DEFAULT 0,
            camera_model TEXT,
            lens_model TEXT,
            iso INTEGER,
            shutter_speed TEXT,
            aperture REAL,
            focal_length REAL,
            width INTEGER NOT NULL DEFAULT 0,
            height INTEGER NOT NULL DEFAULT 0,
            edits_json TEXT NOT NULL,
            file_size INTEGER,
            thumb_dhash INTEGER,
            caption TEXT NOT NULL DEFAULT '',
            feature_print BLOB,
            is_trashed INTEGER NOT NULL DEFAULT 0,
            trashed_at REAL
        );
        CREATE INDEX IF NOT EXISTS idx_photos_capture_date ON photos(capture_date DESC);
        CREATE INDEX IF NOT EXISTS idx_photos_rating ON photos(rating);

        CREATE TABLE IF NOT EXISTS history_nodes (
            id TEXT PRIMARY KEY,
            photo_id TEXT NOT NULL,
            parent_id TEXT,
            label TEXT NOT NULL,
            edits_json TEXT NOT NULL,
            timestamp REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_history_photo ON history_nodes(photo_id, timestamp ASC);

        CREATE TABLE IF NOT EXISTS history_state (
            photo_id TEXT PRIMARY KEY,
            current_node_id TEXT NOT NULL,
            active_tip_node_id TEXT NOT NULL
        );
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "Failed to create tables"
            sqlite3_free(errMsg)
            throw NSError(domain: "VividStudio.Catalog", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        try migrateSchemaIfNeeded(on: db)
    }

    private static func tableColumns(on db: OpaquePointer, table: String) -> Set<String> {
        var cols: Set<String> = []
        var stmt: OpaquePointer?
        let sql = "PRAGMA table_info(\(table));"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return cols }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let namePtr = sqlite3_column_text(stmt, 1) {
                cols.insert(String(cString: namePtr))
            }
        }
        return cols
    }

    private static func migrateSchemaIfNeeded(on db: OpaquePointer) throws {
        let cols = tableColumns(on: db, table: "photos")
        var migrations: [String] = []
        if !cols.contains("file_size") {
            migrations.append("ALTER TABLE photos ADD COLUMN file_size INTEGER;")
        }
        if !cols.contains("thumb_dhash") {
            migrations.append("ALTER TABLE photos ADD COLUMN thumb_dhash INTEGER;")
        }
        if !cols.contains("caption") {
            migrations.append("ALTER TABLE photos ADD COLUMN caption TEXT NOT NULL DEFAULT '';")
        }
        if !cols.contains("feature_print") {
            migrations.append("ALTER TABLE photos ADD COLUMN feature_print BLOB;")
        }
        if !cols.contains("is_trashed") {
            migrations.append("ALTER TABLE photos ADD COLUMN is_trashed INTEGER NOT NULL DEFAULT 0;")
        }
        if !cols.contains("trashed_at") {
            migrations.append("ALTER TABLE photos ADD COLUMN trashed_at REAL;")
        }
        if !cols.contains("linked_source_path") {
            migrations.append("ALTER TABLE photos ADD COLUMN linked_source_path TEXT;")
        }
        migrations.append("CREATE INDEX IF NOT EXISTS idx_photos_file_name_size ON photos(file_name, file_size);")

        for stmtSQL in migrations {
            var errMsg: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, stmtSQL, nil, nil, &errMsg) != SQLITE_OK {
                let msg = errMsg.map { String(cString: $0) } ?? "Schema migration failed"
                sqlite3_free(errMsg)
                throw NSError(domain: "VividStudio.Catalog", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }
    }

    public func fileURL(for asset: PhotoAsset) -> URL {
        if let linked = asset.linkedSourcePath, !linked.isEmpty {
            return URL(fileURLWithPath: linked)
        }
        return libraryRoot.appendingPathComponent(asset.relativePath)
    }

    public func thumbnailURL(for assetID: UUID) -> URL {
        thumbnailsDirectory.appendingPathComponent("\(assetID.uuidString).jpg")
    }

    public func loadAllPhotos() throws -> [PhotoAsset] {
        let sql = """
        SELECT id, relative_path, file_name, capture_date, import_date, rating,
               camera_model, lens_model, iso, shutter_speed, aperture, focal_length,
               width, height, edits_json, caption, is_trashed, trashed_at, linked_source_path
        FROM photos
        ORDER BY capture_date ASC, file_name ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        let decoder = JSONDecoder()
        var results: [PhotoAsset] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let idCStr = sqlite3_column_text(stmt, 0),
                let id = UUID(uuidString: String(cString: idCStr)),
                let relPathCStr = sqlite3_column_text(stmt, 1),
                let fileNameCStr = sqlite3_column_text(stmt, 2),
                let editsCStr = sqlite3_column_text(stmt, 14)
            else { continue }

            let relPath = String(cString: relPathCStr)
            let fileName = String(cString: fileNameCStr)
            let captureDate = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            let importDate = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            let rating = Int(sqlite3_column_int(stmt, 5))

            let cameraModel = columnString(stmt, index: 6)
            let lensModel = columnString(stmt, index: 7)
            let iso = sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 8))
            let shutterSpeed = columnString(stmt, index: 9)
            let aperture = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 10)
            let focalLength = sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 11)
            let width = Int(sqlite3_column_int(stmt, 12))
            let height = Int(sqlite3_column_int(stmt, 13))

            let editsStr = String(cString: editsCStr)
            let edits = (try? decoder.decode(EditParameters.self, from: Data(editsStr.utf8))) ?? EditParameters()
            let caption = columnString(stmt, index: 15) ?? ""
            let isTrashed = sqlite3_column_int(stmt, 16) != 0
            let trashedAt = sqlite3_column_type(stmt, 17) == SQLITE_NULL
                ? nil
                : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 17))
            let linkedSourcePath = columnString(stmt, index: 18)

            results.append(PhotoAsset(
                id: id,
                relativePath: relPath,
                fileName: fileName,
                captureDate: captureDate,
                importDate: importDate,
                rating: rating,
                cameraModel: cameraModel,
                lensModel: lensModel,
                iso: iso,
                shutterSpeed: shutterSpeed,
                aperture: aperture,
                focalLength: focalLength,
                width: width,
                height: height,
                edits: edits,
                caption: caption,
                isTrashed: isTrashed,
                trashedAt: trashedAt,
                linkedSourcePath: linkedSourcePath
            ))
        }
        return results
    }

    public func upsertPhoto(_ asset: PhotoAsset, fileSize: UInt64? = nil, thumbDHash: UInt64? = nil) throws {
        let sql = """
        INSERT INTO photos (
            id, relative_path, file_name, capture_date, import_date, rating,
            camera_model, lens_model, iso, shutter_speed, aperture, focal_length,
            width, height, edits_json, file_size, thumb_dhash, caption, is_trashed, trashed_at, linked_source_path
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(relative_path) DO UPDATE SET
            file_name = excluded.file_name,
            capture_date = excluded.capture_date,
            rating = excluded.rating,
            camera_model = excluded.camera_model,
            lens_model = excluded.lens_model,
            iso = excluded.iso,
            shutter_speed = excluded.shutter_speed,
            aperture = excluded.aperture,
            focal_length = excluded.focal_length,
            width = excluded.width,
            height = excluded.height,
            edits_json = excluded.edits_json,
            file_size = COALESCE(excluded.file_size, photos.file_size),
            thumb_dhash = COALESCE(excluded.thumb_dhash, photos.thumb_dhash),
            caption = excluded.caption,
            is_trashed = excluded.is_trashed,
            trashed_at = excluded.trashed_at,
            linked_source_path = COALESCE(excluded.linked_source_path, photos.linked_source_path);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        let editsData = try JSONEncoder().encode(asset.edits)
        let editsJSON = String(data: editsData, encoding: .utf8) ?? "{}"

        sqlite3_bind_text(stmt, 1, asset.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, asset.relativePath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, asset.fileName, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 4, asset.captureDate.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 5, asset.importDate.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 6, Int32(asset.rating))
        bindOptionalText(stmt, index: 7, value: asset.cameraModel)
        bindOptionalText(stmt, index: 8, value: asset.lensModel)
        bindOptionalInt(stmt, index: 9, value: asset.iso)
        bindOptionalText(stmt, index: 10, value: asset.shutterSpeed)
        bindOptionalDouble(stmt, index: 11, value: asset.aperture)
        bindOptionalDouble(stmt, index: 12, value: asset.focalLength)
        sqlite3_bind_int(stmt, 13, Int32(asset.width))
        sqlite3_bind_int(stmt, 14, Int32(asset.height))
        sqlite3_bind_text(stmt, 15, editsJSON, -1, SQLITE_TRANSIENT)
        if let fileSize {
            sqlite3_bind_int64(stmt, 16, Int64(clamping: fileSize))
        } else {
            sqlite3_bind_null(stmt, 16)
        }
        if let thumbDHash {
            sqlite3_bind_int64(stmt, 17, Int64(bitPattern: thumbDHash))
        } else {
            sqlite3_bind_null(stmt, 17)
        }
        sqlite3_bind_text(stmt, 18, asset.caption, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 19, asset.isTrashed ? 1 : 0)
        bindOptionalDouble(stmt, index: 20, value: asset.trashedAt?.timeIntervalSince1970)
        bindOptionalText(stmt, index: 21, value: asset.linkedSourcePath)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteError()
        }
        writeMetadataSidecar(
            id: asset.id,
            relativePath: asset.relativePath,
            rating: asset.rating,
            edits: asset.edits,
            caption: asset.caption,
            isTrashed: asset.isTrashed,
            trashedAt: asset.trashedAt
        )
    }

    public func updateFingerprint(id: UUID, fileSize: UInt64?, thumbDHash: UInt64?) throws {
        let sql = """
        UPDATE photos
        SET file_size = COALESCE(?, file_size),
            thumb_dhash = COALESCE(?, thumb_dhash)
        WHERE id = ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        if let fileSize {
            sqlite3_bind_int64(stmt, 1, Int64(clamping: fileSize))
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        if let thumbDHash {
            sqlite3_bind_int64(stmt, 2, Int64(bitPattern: thumbDHash))
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        sqlite3_bind_text(stmt, 3, id.uuidString, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteError()
        }
    }

    public func loadFingerprints() throws -> [PhotoFingerprint] {
        Self.readFingerprints(from: db)
    }

    /// Fast read-only snapshot of stored photo fingerprints for duplicate detection during import scanning.
    public static func loadFingerprintsReadOnly(libraryRoot: URL) -> [PhotoFingerprint] {
        let dbURL = libraryRoot
            .appendingPathComponent(".r5studio", isDirectory: true)
            .appendingPathComponent("catalog.sqlite")
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            return []
        }

        var handle: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let dbHandle = handle else {
            if let handle { sqlite3_close(handle) }
            return []
        }
        defer { sqlite3_close(dbHandle) }
        sqlite3_busy_timeout(dbHandle, 500)
        return readFingerprints(from: dbHandle)
    }

    /// If a trashed photo in the catalog still occupies `relativePath` on disk, moves it
    /// to `.r5studio/trash/<id>_<fileName>` and updates its SQLite `relative_path` so a
    /// newly imported photo can keep its clean original filename without `_1`.
    public func relocateTrashedPhotoIfOccupying(relativePath: String) throws -> Bool {
        let cols = Self.tableColumns(on: db, table: "photos")
        guard cols.contains("is_trashed") else { return false }

        let query = "SELECT id, file_name FROM photos WHERE relative_path = ? AND COALESCE(is_trashed, 0) = 1 LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, relativePath, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let idCStr = sqlite3_column_text(stmt, 0),
              let nameCStr = sqlite3_column_text(stmt, 1) else {
            sqlite3_finalize(stmt)
            return false
        }
        let photoID = String(cString: idCStr)
        let fileName = String(cString: nameCStr)
        sqlite3_finalize(stmt)

        let trashDir = libraryRoot
            .appendingPathComponent(".r5studio", isDirectory: true)
            .appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)

        let oldURL = libraryRoot.appendingPathComponent(relativePath)
        let newRelPath = ".r5studio/trash/\(photoID)_\(fileName)"
        let newURL = libraryRoot.appendingPathComponent(newRelPath)

        if FileManager.default.fileExists(atPath: oldURL.path) {
            if FileManager.default.fileExists(atPath: newURL.path) {
                try? FileManager.default.removeItem(at: newURL)
            }
            try FileManager.default.moveItem(at: oldURL, to: newURL)
        }

        let update = "UPDATE photos SET relative_path = ? WHERE id = ?;"
        var upStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, update, -1, &upStmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(upStmt) }
        sqlite3_bind_text(upStmt, 1, newRelPath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(upStmt, 2, photoID, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(upStmt) == SQLITE_DONE else { return false }
        return true
    }

    private static func readFingerprints(from db: OpaquePointer) -> [PhotoFingerprint] {
        let cols = tableColumns(on: db, table: "photos")
        let hasFileSize = cols.contains("file_size")
        let hasThumbDHash = cols.contains("thumb_dhash")
        let hasIsTrashed = cols.contains("is_trashed")

        let sql = """
        SELECT id, relative_path, file_name, capture_date, width, height, camera_model,
               \(hasFileSize ? "file_size" : "NULL"),
               \(hasThumbDHash ? "thumb_dhash" : "NULL")
        FROM photos
        \(hasIsTrashed ? "WHERE COALESCE(is_trashed, 0) = 0" : "");
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var results: [PhotoFingerprint] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let idCStr = sqlite3_column_text(stmt, 0),
                let id = UUID(uuidString: String(cString: idCStr)),
                let relPathCStr = sqlite3_column_text(stmt, 1),
                let fileNameCStr = sqlite3_column_text(stmt, 2)
            else { continue }

            let relPath = String(cString: relPathCStr)
            let fileName = String(cString: fileNameCStr)
            let captureDate = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            let width = Int(sqlite3_column_int(stmt, 4))
            let height = Int(sqlite3_column_int(stmt, 5))
            let cameraModel: String? = sqlite3_column_type(stmt, 6) == SQLITE_NULL
                ? nil
                : sqlite3_column_text(stmt, 6).map { String(cString: $0) }
            let fileSize: UInt64? = sqlite3_column_type(stmt, 7) == SQLITE_NULL
                ? nil
                : UInt64(max(0, sqlite3_column_int64(stmt, 7)))
            let thumbDHash: UInt64? = sqlite3_column_type(stmt, 8) == SQLITE_NULL
                ? nil
                : UInt64(bitPattern: sqlite3_column_int64(stmt, 8))

            results.append(PhotoFingerprint(
                id: id,
                relativePath: relPath,
                fileName: fileName,
                captureDate: captureDate,
                width: width,
                height: height,
                cameraModel: cameraModel,
                fileSize: fileSize,
                thumbDHash: thumbDHash
            ))
        }
        return results
    }

    public func updateRating(id: UUID, rating: Int) throws {
        let clamped = min(5, max(0, rating))
        let sql = "UPDATE photos SET rating = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(clamped))
        sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteError()
        }
        syncMetadataSidecarFromDB(id: id)
    }

    public func updateEdits(id: UUID, edits: EditParameters) throws {
        let sql = "UPDATE photos SET edits_json = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        let editsData = try JSONEncoder().encode(edits)
        let editsJSON = String(data: editsData, encoding: .utf8) ?? "{}"

        sqlite3_bind_text(stmt, 1, editsJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteError()
        }
        syncMetadataSidecarFromDB(id: id)
    }

    public func updateCaption(id: UUID, caption: String) throws {
        let sql = "UPDATE photos SET caption = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, caption, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteError()
        }
        syncMetadataSidecarFromDB(id: id)
    }

    public func setTrashed(ids: [UUID], isTrashed: Bool) throws {
        guard !ids.isEmpty else { return }
        let sql = "UPDATE photos SET is_trashed = ?, trashed_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        let trashedTimestamp: Double? = isTrashed ? Date().timeIntervalSince1970 : nil
        for id in ids {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_int(stmt, 1, isTrashed ? 1 : 0)
            bindOptionalDouble(stmt, index: 2, value: trashedTimestamp)
            sqlite3_bind_text(stmt, 3, id.uuidString, -1, SQLITE_TRANSIENT)

            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw lastSQLiteError()
            }
        }
        for id in ids {
            syncMetadataSidecarFromDB(id: id)
        }
    }

    public func permanentlyDeletePhotos(ids: [UUID]) throws -> Int64 {
        guard !ids.isEmpty else { return 0 }
        var reclaimedBytes: Int64 = 0
        let fm = FileManager.default

        for id in ids {
            let lookupSQL = "SELECT relative_path FROM photos WHERE id = ? LIMIT 1;"
            var lookupStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, lookupSQL, -1, &lookupStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(lookupStmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
                if sqlite3_step(lookupStmt) == SQLITE_ROW,
                   let relPath = columnString(lookupStmt, index: 0) {
                    let fileURL = libraryRoot.appendingPathComponent(relPath)
                    if let attrs = try? fm.attributesOfItem(atPath: fileURL.path) {
                        let isSymlink = (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
                        let size = isSymlink ? 0 : ((attrs[.size] as? Int64) ?? 0)
                        if (try? fm.removeItem(at: fileURL)) != nil {
                            reclaimedBytes += size
                        }
                    }
                }
                sqlite3_finalize(lookupStmt)
            }
            try deletePhoto(id: id)
        }
        return reclaimedBytes
    }

    public func deletePhoto(id: UUID) throws {
        let statements = [
            "DELETE FROM photos WHERE id = ?;",
            "DELETE FROM history_nodes WHERE photo_id = ?;",
            "DELETE FROM history_state WHERE photo_id = ?;"
        ]
        for sql in statements {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw lastSQLiteError()
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw lastSQLiteError()
            }
        }
        let sidecarURL = metadataDirectory.appendingPathComponent("\(id.uuidString).json")
        if FileManager.default.fileExists(atPath: sidecarURL.path) {
            try? FileManager.default.removeItem(at: sidecarURL)
        }
    }

    public func allPhotoIDs() throws -> Set<UUID> {
        let sql = "SELECT id FROM photos;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        var ids: Set<UUID> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0),
               let uuid = UUID(uuidString: String(cString: cStr)) {
                ids.insert(uuid)
            }
        }
        return ids
    }

    public func updateFeaturePrint(id: UUID, data: Data) throws {
        let sql = "UPDATE photos SET feature_print = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        _ = data.withUnsafeBytes { rawBuffer in
            sqlite3_bind_blob(stmt, 1, rawBuffer.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
        }
        sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteError()
        }
    }

    public func loadFeaturePrints() throws -> [UUID: Data] {
        let sql = "SELECT id, feature_print FROM photos WHERE feature_print IS NOT NULL;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        var results: [UUID: Data] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idCStr = sqlite3_column_text(stmt, 0),
                  let id = UUID(uuidString: String(cString: idCStr)),
                  let blobPtr = sqlite3_column_blob(stmt, 1) else {
                continue
            }
            let byteCount = Int(sqlite3_column_bytes(stmt, 1))
            if byteCount > 0 {
                results[id] = Data(bytes: blobPtr, count: byteCount)
            }
        }
        return results
    }

    private struct MetadataSidecar: Codable {
        let id: UUID
        let relativePath: String
        let rating: Int
        let edits: EditParameters
        let caption: String
        let isTrashed: Bool
        let trashedAt: Date?
        let updatedAt: Date

        private enum CodingKeys: String, CodingKey {
            case id, relativePath, rating, edits, caption, isTrashed, trashedAt, updatedAt
        }

        init(
            id: UUID,
            relativePath: String,
            rating: Int,
            edits: EditParameters,
            caption: String,
            isTrashed: Bool,
            trashedAt: Date?,
            updatedAt: Date
        ) {
            self.id = id
            self.relativePath = relativePath
            self.rating = rating
            self.edits = edits
            self.caption = caption
            self.isTrashed = isTrashed
            self.trashedAt = trashedAt
            self.updatedAt = updatedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try c.decode(UUID.self, forKey: .id)
            self.relativePath = try c.decode(String.self, forKey: .relativePath)
            self.rating = try c.decode(Int.self, forKey: .rating)
            self.edits = try c.decode(EditParameters.self, forKey: .edits)
            self.caption = try c.decodeIfPresent(String.self, forKey: .caption) ?? ""
            self.isTrashed = try c.decodeIfPresent(Bool.self, forKey: .isTrashed) ?? false
            self.trashedAt = try c.decodeIfPresent(Date.self, forKey: .trashedAt)
            self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        }
    }

    private func writeMetadataSidecar(
        id: UUID,
        relativePath: String,
        rating: Int,
        edits: EditParameters,
        caption: String,
        isTrashed: Bool,
        trashedAt: Date?
    ) {
        let sidecar = MetadataSidecar(
            id: id,
            relativePath: relativePath,
            rating: rating,
            edits: edits,
            caption: caption,
            isTrashed: isTrashed,
            trashedAt: trashedAt,
            updatedAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(sidecar) else { return }
        let url = metadataDirectory.appendingPathComponent("\(id.uuidString).json")
        try? data.write(to: url, options: .atomic)
    }

    private func syncMetadataSidecarFromDB(id: UUID) {
        let sql = "SELECT relative_path, rating, edits_json, caption, is_trashed, trashed_at FROM photos WHERE id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let pathPtr = sqlite3_column_text(stmt, 0),
              let editsPtr = sqlite3_column_text(stmt, 2) else { return }

        let relativePath = String(cString: pathPtr)
        let rating = Int(sqlite3_column_int(stmt, 1))
        let editsStr = String(cString: editsPtr)
        let edits = (try? JSONDecoder().decode(EditParameters.self, from: Data(editsStr.utf8))) ?? EditParameters()
        let caption = columnString(stmt, index: 3) ?? ""
        let isTrashed = sqlite3_column_int(stmt, 4) != 0
        let trashedAt = sqlite3_column_type(stmt, 5) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
        writeMetadataSidecar(
            id: id,
            relativePath: relativePath,
            rating: rating,
            edits: edits,
            caption: caption,
            isTrashed: isTrashed,
            trashedAt: trashedAt
        )
    }

    public func exists(relativePath: String) -> Bool {
        let sql = "SELECT 1 FROM photos WHERE relative_path = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, relativePath, -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    // MARK: - Persistent Branching History

    public func loadHistoryGraph(for photoID: UUID) throws -> PhotoHistoryGraph? {
        let sql = """
        SELECT id, parent_id, label, edits_json, timestamp
        FROM history_nodes
        WHERE photo_id = ?
        ORDER BY timestamp ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, photoID.uuidString, -1, SQLITE_TRANSIENT)

        let decoder = JSONDecoder()
        var nodes: [HistoryNode] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnString(stmt, index: 0),
                  let id = UUID(uuidString: idStr),
                  let label = columnString(stmt, index: 2),
                  let editsJSON = columnString(stmt, index: 3) else { continue }
            let parentID = columnString(stmt, index: 1).flatMap { UUID(uuidString: $0) }
            let edits = (try? decoder.decode(EditParameters.self, from: Data(editsJSON.utf8))) ?? EditParameters()
            let ts = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            nodes.append(HistoryNode(id: id, photoID: photoID, parentID: parentID, label: label, edits: edits, timestamp: ts))
        }

        guard !nodes.isEmpty else { return nil }

        let stateSQL = "SELECT current_node_id, active_tip_node_id FROM history_state WHERE photo_id = ? LIMIT 1;"
        var stateStmt: OpaquePointer?
        var currentID = nodes.last!.id
        var tipID = nodes.last!.id
        if sqlite3_prepare_v2(db, stateSQL, -1, &stateStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stateStmt) }
            sqlite3_bind_text(stateStmt, 1, photoID.uuidString, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stateStmt) == SQLITE_ROW {
                if let cStr = columnString(stateStmt, index: 0), let cUUID = UUID(uuidString: cStr) {
                    currentID = cUUID
                }
                if let tStr = columnString(stateStmt, index: 1), let tUUID = UUID(uuidString: tStr) {
                    tipID = tUUID
                }
            }
        }
        return PhotoHistoryGraph(nodes: nodes, currentNodeID: currentID, activeTipNodeID: tipID)
    }

    public func insertHistoryNode(_ node: HistoryNode) throws {
        let sql = """
        INSERT OR REPLACE INTO history_nodes (id, photo_id, parent_id, label, edits_json, timestamp)
        VALUES (?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        let editsData = try JSONEncoder().encode(node.edits)
        let editsJSON = String(data: editsData, encoding: .utf8) ?? "{}"

        sqlite3_bind_text(stmt, 1, node.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, node.photoID.uuidString, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, index: 3, value: node.parentID?.uuidString)
        sqlite3_bind_text(stmt, 4, node.label, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, editsJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 6, node.timestamp.timeIntervalSince1970)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteError()
        }
    }

    public func updateHistoryState(photoID: UUID, currentNodeID: UUID, activeTipNodeID: UUID) throws {
        let sql = """
        INSERT INTO history_state (photo_id, current_node_id, active_tip_node_id)
        VALUES (?, ?, ?)
        ON CONFLICT(photo_id) DO UPDATE SET
            current_node_id = excluded.current_node_id,
            active_tip_node_id = excluded.active_tip_node_id;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteError()
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, photoID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, currentNodeID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, activeTipNodeID.uuidString, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteError()
        }
    }

    // MARK: - Helpers

    private func columnString(_ stmt: OpaquePointer?, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, index: Int32, value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer?, index: Int32, value: Int?) {
        if let value {
            sqlite3_bind_int(stmt, index, Int32(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer?, index: Int32, value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func lastSQLiteError() -> NSError {
        let msg = String(cString: sqlite3_errmsg(db))
        return NSError(domain: "VividStudio.Catalog", code: 3, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}
