// APEX 核心层：复用自 ct5_ipa obd-platform d32f2dc3 已验证代码，协议逻辑未改。
import Foundation
import SwiftUI
import CoreLocation
import SQLite3

// MARK: - APEX 第四阶段：本地行程系统
// 存储选型：系统 SQLite3 C API（单一方案）。理由：项目原为
// UserDefaults/AppGroup/文件，无数据库；SQLite 无第三方依赖、
// 轨迹点批量写入与按时间查询成熟、文件可备份导出；SwiftData
// 需引入 ModelContainer 并改造现有 ObservableObject 数据流，
// 融合成本高且与 Widget 共享需额外配置，故不用。
// GPS 与 OBD 完全解耦：OBD 事件仅作辅助提示，永不结束 GPS 行程。

struct LocalTrip: Identifiable {
    var id: String
    var vehicleID: String?
    var source: String            // legacy_trail / local_gps
    var legacyID: String?
    var startTime: Date
    var endTime: Date?
    var durationSec: Double?
    var distanceKm: Double?
    var startLocation: String?
    var endLocation: String?
    var startAddress: String?
    var endAddress: String?
    var averageSpeedKmh: Double?
    var maxSpeedKmh: Double?
    var fuelConsumptionL: Double? // 无可信来源时为 nil，不估算填充
    var harshAccel: Int?
    var harshBrake: Int?
    var incomplete: Bool
    var createdAt: Date
    var updatedAt: Date
    /// 跨源合并后被吸收的 GPS 行程 id（仅展示层，不入库）：
    /// 轨迹点/OBD 遥测仍在该 id 下，详情与缩略图据此读取。
    var mergedGPSID: String? = nil

    var sourceLabel: String {
        if mergedGPSID != nil { return "安吉星+GPS" }
        return source == "legacy_trail" ? "安吉星" : "GPS"
    }

    /// 适配原行程 UI 模型（界面不重做，只换数据层）
    var asOnStarTrip: OnStarTrip {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd:HH:mm:ss"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return OnStarTrip(
            tripID: id,
            date: df.string(from: startTime),
            mileageKm: distanceKm ?? 0,
            durationMs: (durationSec ?? 0) * 1000,
            speedAverage: averageSpeedKmh ?? 0,
            speedMaximum: maxSpeedKmh ?? 0,
            harshAccel: harshAccel ?? 0,
            harshBrake: harshBrake ?? 0,
            startTime: f.string(from: startTime),
            endTime: f.string(from: endTime ?? startTime),
            startPOI: startLocation ?? "未知起点",
            endPOI: endLocation ?? "未知终点",
            startAddress: startAddress ?? "",
            endAddress: endAddress ?? "",
            source: source,
            harshKnown: harshAccel != nil && harshBrake != nil,
            incomplete: incomplete)
    }
}

struct LocalTripPoint {
    var tripID: String
    var latitude: Double
    var longitude: Double
    var altitude: Double?
    var speedKmh: Double?
    var timestamp: Date
}

struct LocalTripTelemetry {
    var tripID: String
    var parameter: String
    var value: Double
    var unit: String
    var timestamp: Date
    var source: String   // obd_ad20 / gps / local_calc
    var quality: String  // valid / stale
}

// MARK: - SQLite 数据库

final class TripDatabase {
    static let shared = TripDatabase()
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "autora.tripdb")

    private init() {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let path = dir.appendingPathComponent("autora-trips.sqlite").path
        if sqlite3_open(path, &db) == SQLITE_OK {
            // 阶段5.2：BUSY 等待5s + WAL 读写并行（四表结构不变）
            sqlite3_busy_timeout(db, 5000)
            exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
            exec("""
            CREATE TABLE IF NOT EXISTS trip(
              id TEXT PRIMARY KEY, vehicle_id TEXT, source TEXT NOT NULL,
              legacy_id TEXT UNIQUE, start_time REAL NOT NULL, end_time REAL,
              duration REAL, distance_km REAL, start_location TEXT,
              end_location TEXT, start_address TEXT, end_address TEXT,
              average_speed REAL, max_speed REAL, fuel_consumption REAL,
              harsh_accel INTEGER, harsh_brake INTEGER,
              incomplete INTEGER NOT NULL DEFAULT 0,
              created_at REAL NOT NULL, updated_at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_trip_start ON trip(start_time DESC);
            CREATE TABLE IF NOT EXISTS trip_point(
              id INTEGER PRIMARY KEY AUTOINCREMENT, trip_id TEXT NOT NULL,
              latitude REAL NOT NULL, longitude REAL NOT NULL,
              altitude REAL, speed REAL, timestamp REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_point_trip ON trip_point(trip_id, timestamp);
            CREATE TABLE IF NOT EXISTS trip_telemetry(
              id INTEGER PRIMARY KEY AUTOINCREMENT, trip_id TEXT NOT NULL,
              parameter TEXT NOT NULL, value REAL NOT NULL, unit TEXT,
              timestamp REAL NOT NULL, source TEXT, quality TEXT);
            CREATE INDEX IF NOT EXISTS idx_telemetry_trip ON trip_telemetry(trip_id, timestamp);
            CREATE TABLE IF NOT EXISTS migration_log(
              id INTEGER PRIMARY KEY AUTOINCREMENT, started_at REAL,
              finished_at REAL, status TEXT, fetched INTEGER,
              inserted INTEGER, skipped INTEGER, message TEXT);
            """)
        }
    }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        var err: UnsafeMutablePointer<CChar>?
        return sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK
    }

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ v: String?) {
        if let v { sqlite3_bind_text(stmt, idx, v, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        else { sqlite3_bind_null(stmt, idx) }
    }
    private func bindDouble(_ stmt: OpaquePointer?, _ idx: Int32, _ v: Double?) {
        if let v { sqlite3_bind_double(stmt, idx, v) } else { sqlite3_bind_null(stmt, idx) }
    }
    private func bindInt(_ stmt: OpaquePointer?, _ idx: Int32, _ v: Int?) {
        if let v { sqlite3_bind_int64(stmt, idx, Int64(v)) } else { sqlite3_bind_null(stmt, idx) }
    }

    /// 插入行程；legacy_id 冲突时跳过（去重、可重复迁移）。返回是否新插入。
    @discardableResult
    func insertTrip(_ t: LocalTrip) -> Bool {
        queue.sync {
            let sql = """
            INSERT OR IGNORE INTO trip(id,vehicle_id,source,legacy_id,start_time,end_time,
            duration,distance_km,start_location,end_location,start_address,end_address,
            average_speed,max_speed,fuel_consumption,harsh_accel,harsh_brake,incomplete,
            created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, t.id); bindText(stmt, 2, t.vehicleID)
            bindText(stmt, 3, t.source); bindText(stmt, 4, t.legacyID)
            bindDouble(stmt, 5, t.startTime.timeIntervalSince1970)
            bindDouble(stmt, 6, t.endTime?.timeIntervalSince1970)
            bindDouble(stmt, 7, t.durationSec); bindDouble(stmt, 8, t.distanceKm)
            bindText(stmt, 9, t.startLocation); bindText(stmt, 10, t.endLocation)
            bindText(stmt, 11, t.startAddress); bindText(stmt, 12, t.endAddress)
            bindDouble(stmt, 13, t.averageSpeedKmh); bindDouble(stmt, 14, t.maxSpeedKmh)
            bindDouble(stmt, 15, t.fuelConsumptionL)
            bindInt(stmt, 16, t.harshAccel); bindInt(stmt, 17, t.harshBrake)
            bindInt(stmt, 18, t.incomplete ? 1 : 0)
            bindDouble(stmt, 19, t.createdAt.timeIntervalSince1970)
            bindDouble(stmt, 20, t.updatedAt.timeIntervalSince1970)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            return sqlite3_changes(db) > 0
        }
    }

    func updateTrip(_ t: LocalTrip) {
        queue.sync {
            let sql = """
            UPDATE trip SET end_time=?,duration=?,distance_km=?,end_location=?,
            average_speed=?,max_speed=?,incomplete=?,updated_at=? WHERE id=?
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindDouble(stmt, 1, t.endTime?.timeIntervalSince1970)
            bindDouble(stmt, 2, t.durationSec); bindDouble(stmt, 3, t.distanceKm)
            bindText(stmt, 4, t.endLocation)
            bindDouble(stmt, 5, t.averageSpeedKmh); bindDouble(stmt, 6, t.maxSpeedKmh)
            bindInt(stmt, 7, t.incomplete ? 1 : 0)
            bindDouble(stmt, 8, Date().timeIntervalSince1970)
            bindText(stmt, 9, t.id)
            sqlite3_step(stmt)
        }
    }

    func allTrips(limit: Int = 2000) -> [LocalTrip] {
        queue.sync {
            var result: [LocalTrip] = []
            var stmt: OpaquePointer?
            let sql = "SELECT id,vehicle_id,source,legacy_id,start_time,end_time,duration,distance_km,start_location,end_location,start_address,end_address,average_speed,max_speed,fuel_consumption,harsh_accel,harsh_brake,incomplete,created_at,updated_at FROM trip ORDER BY start_time DESC LIMIT ?"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(limit))
            func text(_ i: Int32) -> String? {
                guard let c = sqlite3_column_text(stmt, i) else { return nil }
                return String(cString: c)
            }
            func dbl(_ i: Int32) -> Double? {
                sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, i)
            }
            func int(_ i: Int32) -> Int? {
                sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, i))
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append(LocalTrip(
                    id: text(0) ?? "", vehicleID: text(1), source: text(2) ?? "",
                    legacyID: text(3),
                    startTime: Date(timeIntervalSince1970: dbl(4) ?? 0),
                    endTime: dbl(5).map { Date(timeIntervalSince1970: $0) },
                    durationSec: dbl(6), distanceKm: dbl(7),
                    startLocation: text(8), endLocation: text(9),
                    startAddress: text(10), endAddress: text(11),
                    averageSpeedKmh: dbl(12), maxSpeedKmh: dbl(13),
                    fuelConsumptionL: dbl(14), harshAccel: int(15), harshBrake: int(16),
                    incomplete: (int(17) ?? 0) != 0,
                    createdAt: Date(timeIntervalSince1970: dbl(18) ?? 0),
                    updatedAt: Date(timeIntervalSince1970: dbl(19) ?? 0)))
            }
            return result
        }
    }

    func tripCount(source: String? = nil) -> Int {
        queue.sync {
            var stmt: OpaquePointer?
            let sql = source == nil ? "SELECT COUNT(*) FROM trip"
                                    : "SELECT COUNT(*) FROM trip WHERE source=?"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            if let source { bindText(stmt, 1, source) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }
    }

    func insertPoints(_ points: [LocalTripPoint]) {
        guard !points.isEmpty else { return }
        queue.sync {
            var failures = 0
            exec("BEGIN")
            var stmt: OpaquePointer?
            let sql = "INSERT INTO trip_point(trip_id,latitude,longitude,altitude,speed,timestamp) VALUES(?,?,?,?,?,?)"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                for p in points {
                    sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                    bindText(stmt, 1, p.tripID)
                    bindDouble(stmt, 2, p.latitude); bindDouble(stmt, 3, p.longitude)
                    bindDouble(stmt, 4, p.altitude); bindDouble(stmt, 5, p.speedKmh)
                    bindDouble(stmt, 6, p.timestamp.timeIntervalSince1970)
                    if sqlite3_step(stmt) != SQLITE_DONE { failures += 1 }
                }
            } else { failures += points.count }
            sqlite3_finalize(stmt)
            if failures > 0 { exec("ROLLBACK"); OBDLogger.shared.log(device: "tripdb", kind: OBDLogKind.dbWriteFailure.rawValue, result: "轨迹点写入失败\(failures)条已回滚") }
            else { exec("COMMIT") }
        }
    }

    func points(tripID: String) -> [LocalTripPoint] {
        queue.sync {
            var result: [LocalTripPoint] = []
            var stmt: OpaquePointer?
            let sql = "SELECT latitude,longitude,altitude,speed,timestamp FROM trip_point WHERE trip_id=? ORDER BY timestamp"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, tripID)
            while sqlite3_step(stmt) == SQLITE_ROW {
                func dbl(_ i: Int32) -> Double? {
                    sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, i)
                }
                result.append(LocalTripPoint(
                    tripID: tripID, latitude: dbl(0) ?? 0, longitude: dbl(1) ?? 0,
                    altitude: dbl(2), speedKmh: dbl(3),
                    timestamp: Date(timeIntervalSince1970: dbl(4) ?? 0)))
            }
            return result
        }
    }

    /// 合并行程轨迹：GPS 实测轨迹优先，其次安吉星缓存轨迹。
    func points(for trip: LocalTrip) -> [LocalTripPoint] {
        if let gpsID = trip.mergedGPSID {
            let gps = points(tripID: gpsID)
            if gps.count >= 2 { return gps }
        }
        return points(tripID: trip.id)
    }

    func insertTelemetry(_ rows: [LocalTripTelemetry]) {
        guard !rows.isEmpty else { return }
        queue.sync {
            var failures = 0
            exec("BEGIN")
            var stmt: OpaquePointer?
            let sql = "INSERT INTO trip_telemetry(trip_id,parameter,value,unit,timestamp,source,quality) VALUES(?,?,?,?,?,?,?)"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                for r in rows {
                    sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                    bindText(stmt, 1, r.tripID); bindText(stmt, 2, r.parameter)
                    bindDouble(stmt, 3, r.value); bindText(stmt, 4, r.unit)
                    bindDouble(stmt, 5, r.timestamp.timeIntervalSince1970)
                    bindText(stmt, 6, r.source); bindText(stmt, 7, r.quality)
                    if sqlite3_step(stmt) != SQLITE_DONE { failures += 1 }
                }
            } else { failures += rows.count }
            sqlite3_finalize(stmt)
            if failures > 0 { exec("ROLLBACK"); OBDLogger.shared.log(device: "tripdb", kind: OBDLogKind.dbWriteFailure.rawValue, result: "遥测写入失败\(failures)条已回滚") }
            else { exec("COMMIT") }
        }
    }

    func logMigration(started: Date, status: String, fetched: Int,
                      inserted: Int, skipped: Int, message: String) {
        queue.sync {
            var stmt: OpaquePointer?
            let sql = "INSERT INTO migration_log(started_at,finished_at,status,fetched,inserted,skipped,message) VALUES(?,?,?,?,?,?,?)"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindDouble(stmt, 1, started.timeIntervalSince1970)
            bindDouble(stmt, 2, Date().timeIntervalSince1970)
            bindText(stmt, 3, status)
            bindInt(stmt, 4, fetched); bindInt(stmt, 5, inserted); bindInt(stmt, 6, skipped)
            bindText(stmt, 7, message)
            sqlite3_step(stmt)
        }
    }
}

// MARK: - 历史行程迁移（legacy_trail → 本地库）

@MainActor
final class TripMigrationService: ObservableObject {
    static let shared = TripMigrationService()
    @Published private(set) var statusText: String?
    @Published private(set) var migrating = false

    /// 拉取全部历史行程页 → 原始响应备份 → 转换入库（去重）。
    /// 可重复执行；失败记录 migration_log 并可重试；不覆盖本地新行程。
    func migrateIfNeeded(force: Bool = false) async {
        guard !migrating else { return }
        guard let cred = TrailCredentials.load() else {
            statusText = "未填历史行程凭据，跳过历史迁移"
            return
        }
        migrating = true
        defer { migrating = false }
        let started = Date()
        var fetched = 0, inserted = 0, skipped = 0
        do {
            var page = 0, pageCount = 1
            let backupDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("trail-backup", isDirectory: true)
            try? FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
            let stamp = Int(started.timeIntervalSince1970)
            while page < 20 {
                let next = page + 1
                let (groups, pages, _, raw) = try await TrailHistoryClient.shared
                    .tripsWithRaw(cred: cred, page: next)
                if let raw {
                    try? raw.write(to: backupDir.appendingPathComponent("\(stamp)-page\(next).json"))
                }
                page = next
                pageCount = max(pages, 1)
                for g in groups {
                    for t in g.trips {
                        fetched += 1
                        if TripDatabase.shared.insertTrip(Self.convert(t)) { inserted += 1 }
                        else { skipped += 1 }
                    }
                }
                if page >= pageCount || groups.isEmpty { break }
            }
            let local = TripDatabase.shared.tripCount(source: "legacy_trail")
            let msg = "迁移完成：拉取\(fetched)条，新入库\(inserted)条，已存在跳过\(skipped)条，本地历史行程共\(local)条"
            statusText = msg
            TripDatabase.shared.logMigration(started: started, status: "success",
                fetched: fetched, inserted: inserted, skipped: skipped, message: msg)
            OpLogStore.log(.trail, msg)
        } catch {
            let msg = "历史行程迁移失败：\((error as? LocalizedError)?.errorDescription ?? "网络异常")（已入库\(inserted)条，可重试）"
            statusText = msg
            TripDatabase.shared.logMigration(started: started, status: "failed",
                fetched: fetched, inserted: inserted, skipped: skipped, message: msg)
            OpLogStore.log(.error, msg, result: "失败")
        }
    }

    static func convert(_ t: OnStarTrip) -> LocalTrip {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd:HH:mm:ss"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        let start = f.date(from: t.startTime) ?? Date()
        let end = f.date(from: t.endTime)
        // 稳定去重键：服务端 tripID；缺失时用开始时间+距离哈希
        let legacyID = t.tripID.isEmpty
            ? "hash-\(t.startTime)-\(String(format: "%.3f", t.mileageKm))"
            : t.tripID
        return LocalTrip(
            id: "legacy-\(legacyID)", vehicleID: nil, source: "legacy_trail",
            legacyID: legacyID, startTime: start, endTime: end,
            durationSec: t.durationMs / 1000, distanceKm: t.mileageKm,
            startLocation: t.startPOI, endLocation: t.endPOI,
            startAddress: t.startAddress, endAddress: t.endAddress,
            averageSpeedKmh: t.speedAverage, maxSpeedKmh: t.speedMaximum,
            fuelConsumptionL: nil, // trail 无耗油字段，不造假
            harshAccel: t.harshAccel, harshBrake: t.harshBrake,
            incomplete: end == nil, createdAt: Date(), updatedAt: Date())
    }
}

// MARK: - GPS 本地行程记录（与 OBD 解耦）

enum TripRecordState: String {
    case idle = "未记录"
    case waitingLocation = "等待定位"
    case recording = "正在记录"
    case locationInterrupted = "定位中断"
    case saving = "保存中"
    case finished = "已完成"
    case failed = "记录失败"
}

@MainActor
final class TripRecorder: NSObject, ObservableObject {
    static let shared = TripRecorder()
    @Published private(set) var state: TripRecordState = .idle
    @Published private(set) var distanceKm: Double = 0
    @Published private(set) var currentSpeedKmh: Double?
    @Published private(set) var statusText: String?
    /// 自动记录需用户明确授权开启（默认关），状态在行程页明示
    @Published var autoRecordEnabled: Bool {
        didSet { UserDefaults.standard.set(autoRecordEnabled, forKey: "gpsAutoRecordEnabled") }
    }

    private let manager = CLLocationManager()
    private var tripID: String?
    private var startAt: Date?
    private var lastPoint: CLLocation?
    private var maxSpeedKmh: Double = 0
    private var pointBuffer: [LocalTripPoint] = []
    private var telemetryTimer: Timer?
    private var stationarySince: Date?
    private var autoStarted = false

    override init() {
        autoRecordEnabled = UserDefaults.standard.bool(forKey: "gpsAutoRecordEnabled")
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
    }

    var isRecording: Bool {
        state == .recording || state == .waitingLocation || state == .locationInterrupted
    }

    func start(auto: Bool = false) {
        guard !isRecording else { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            state = .waitingLocation
            manager.requestWhenInUseAuthorization()
            statusText = "等待定位授权"
            pendingAuto = auto
            return
        case .denied, .restricted:
            state = .failed
            statusText = "定位权限未开启，无法记录行程（去系统设置开启定位）"
            return
        default:
            break
        }
        begin(auto: auto)
    }
    private var pendingAuto = false

    private func begin(auto: Bool) {
        let id = "gps-\(UUID().uuidString)"
        tripID = id
        startAt = Date()
        distanceKm = 0
        maxSpeedKmh = 0
        lastPoint = nil
        pointBuffer = []
        stationarySince = nil
        autoStarted = auto
        // 先建行（incomplete=1），点与遥测实时落库，强杀也不丢已记部分
        TripDatabase.shared.insertTrip(LocalTrip(
            id: id, vehicleID: nil, source: "local_gps", legacyID: nil,
            startTime: startAt!, endTime: nil, durationSec: nil, distanceKm: 0,
            startLocation: nil, endLocation: nil, startAddress: nil, endAddress: nil,
            averageSpeedKmh: nil, maxSpeedKmh: nil, fuelConsumptionL: nil,
            harshAccel: nil, harshBrake: nil, incomplete: true,
            createdAt: Date(), updatedAt: Date()))
        state = .waitingLocation
        statusText = auto ? "自动记录已开始，等待定位" : "记录已开始，等待定位"
        manager.allowsBackgroundLocationUpdates =
            manager.authorizationStatus == .authorizedAlways
        manager.startUpdatingLocation()
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleTelemetry() }
        }
        OpLogStore.log(.trail, "GPS行程开始记录（\(auto ? "自动" : "手动")）")
    }

    func stop() {
        guard isRecording, let id = tripID, let start = startAt else { return }
        state = .saving
        manager.stopUpdatingLocation()
        telemetryTimer?.invalidate(); telemetryTimer = nil
        flushPoints()
        let end = Date()
        let duration = end.timeIntervalSince(start)
        let avg = duration > 0 ? distanceKm / (duration / 3600) : nil
        let hasPoints = !TripDatabase.shared.points(tripID: id).isEmpty
        TripDatabase.shared.updateTrip(LocalTrip(
            id: id, vehicleID: nil, source: "local_gps", legacyID: nil,
            startTime: start, endTime: end, durationSec: duration,
            distanceKm: distanceKm, startLocation: nil, endLocation: nil,
            startAddress: nil, endAddress: nil, averageSpeedKmh: avg,
            maxSpeedKmh: maxSpeedKmh > 0 ? maxSpeedKmh : nil,
            fuelConsumptionL: nil, harshAccel: nil, harshBrake: nil,
            incomplete: !hasPoints, createdAt: start, updatedAt: end))
        state = .finished
        statusText = hasPoints
            ? String(format: "行程已保存：%.1f km", distanceKm)
            : "行程已保存（无定位数据，已标记不完整）"
        OpLogStore.log(.trail, statusText ?? "GPS行程保存")
        tripID = nil; startAt = nil; lastPoint = nil
        currentSpeedKmh = nil
    }

    /// OBD 辅助事件：仅在用户开启自动记录时用于开始；
    /// 熄火/断开永不结束 GPS 行程（解耦），结束靠手动或长时间静止。
    func obdEngineHint(running: Bool) {
        guard autoRecordEnabled else { return }
        if running && !isRecording {
            start(auto: true)
        }
    }

    private func flushPoints() {
        TripDatabase.shared.insertPoints(pointBuffer)
        pointBuffer = []
    }

    /// OBD 遥测采样（5 秒，阶段4逻辑不变）：经统一 TelemetryStore 读取，
    /// 只写实际读到且质量 valid 的参数，来源如实标记；OBD 断开直接跳过。
    private func sampleTelemetry() {
        guard isRecording, let id = tripID else { return }
        guard TelemetryStore.shared.isConnected else { return }
        let store = TelemetryStore.shared
        let now = Date()
        var rows: [LocalTripTelemetry] = []
        for param in TelemetryParameter.allCases {
            let v = store.value(param)
            // 只存实测：估算值（如 MAF 换算油耗）不入行程遥测库
            guard let value = v.value, v.quality == .valid, v.source != .estimated else { continue }
            rows.append(LocalTripTelemetry(tripID: id, parameter: param.rawValue,
                value: value, unit: v.unit, timestamp: v.timestamp ?? now,
                source: v.source.rawValue, quality: v.quality.rawValue))
        }
        TripDatabase.shared.insertTelemetry(rows)
    }
}

extension TripRecorder: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                if self.state == .waitingLocation && self.tripID == nil {
                    self.begin(auto: self.pendingAuto)
                }
            case .denied, .restricted:
                if self.isRecording {
                    self.state = .failed
                    self.statusText = "定位权限被关闭，记录中断（已记部分已保存）"
                    self.stop()
                }
            default:
                break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            guard self.isRecording, let id = self.tripID else { return }
            for loc in locations {
                // 过滤：精度差、过期点
                guard loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 65,
                      abs(loc.timestamp.timeIntervalSinceNow) < 10 else { continue }
                if let last = self.lastPoint {
                    let dt = loc.timestamp.timeIntervalSince(last.timestamp)
                    let dist = loc.distance(from: last)
                    if dt > 0 {
                        let implied = dist / dt // m/s
                        if implied > 70 { continue }        // 跳点（>252km/h）
                        if dist < 3 && (loc.speed < 1) {     // 重复/静止抖动
                            self.noteStationary()
                            continue
                        }
                        self.distanceKm += dist / 1000
                    }
                }
                self.lastPoint = loc
                self.stationarySince = nil
                if loc.speed >= 0, loc.speed <= 75 {
                    let kmh = loc.speed * 3.6
                    self.currentSpeedKmh = kmh
                    self.maxSpeedKmh = max(self.maxSpeedKmh, kmh)
                }
                // 存 GCJ02 与原轨迹展示一致（原 trail 坐标为 GCJ02）
                let gcj = CoordTransform.wgs84ToGcj02(lat: loc.coordinate.latitude,
                                                      lon: loc.coordinate.longitude)
                self.pointBuffer.append(LocalTripPoint(
                    tripID: id, latitude: gcj.latitude, longitude: gcj.longitude,
                    altitude: loc.verticalAccuracy >= 0 ? loc.altitude : nil,
                    speedKmh: loc.speed >= 0 ? loc.speed * 3.6 : nil,
                    timestamp: loc.timestamp))
                if self.pointBuffer.count >= 20 { self.flushPoints() }
                if self.state != .recording {
                    self.state = .recording
                    self.statusText = "正在记录行程"
                }
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {
        Task { @MainActor in
            guard self.isRecording else { return }
            // 定位中断不结束行程，等恢复；已记部分在库中
            self.state = .locationInterrupted
            self.statusText = "定位中断，等待恢复（行程继续）"
        }
    }

    @MainActor
    private func noteStationary() {
        if stationarySince == nil { stationarySince = Date() }
        // 自动记录且静止满 3 分钟才结束；手动记录不自动结束
        if autoStarted, let since = stationarySince,
           Date().timeIntervalSince(since) >= 180 {
            stop()
        }
    }
}

// MARK: - 本地行程读取（列表/详情/月报/评分统一数据源）

/// 跨源去重：同一趟车程会被安吉星 trail 与本地 GPS 各记一条。
/// 判定同一趟：两段时间重叠 ≥ 较短一段的 50%，且里程接近
/// （差 ≤ max(0.5km, 较大里程的 25%)；一方无里程时要求开始时间差 ≤10 分钟）。
/// 合并后只显一条：起终点名/地址/里程/急加减速用安吉星，
/// GPS 轨迹与 OBD 遥测保留在原 GPS 行程 id 下（mergedGPSID 指向），
/// 最高车速取两源较大者。原始两条记录不删库，只在展示/统计层合并，
/// 本周里程与趟数因此不重复计。正在记录的 GPS 行程不参与合并。
/// 安吉星重复刷新仍靠 legacy_id 唯一键去重，与本合并互不影响。
enum TripMerger {
    static func merge(_ trips: [LocalTrip]) -> [LocalTrip] {
        let legacy = trips.filter { $0.source == "legacy_trail" }
        let gpsTrips = trips.filter { $0.source == "local_gps" && $0.endTime != nil }
        var usedLegacy = Set<String>()
        var absorbedGPS = Set<String>()
        var mergedByLegacyID: [String: LocalTrip] = [:]
        for gps in gpsTrips.sorted(by: { $0.startTime < $1.startTime }) {
            var best: (trip: LocalTrip, score: Double)?
            for leg in legacy where !usedLegacy.contains(leg.id) {
                guard let score = matchScore(legacy: leg, gps: gps) else { continue }
                if best == nil || score > best!.score { best = (leg, score) }
            }
            guard let leg = best?.trip else { continue }
            usedLegacy.insert(leg.id)
            absorbedGPS.insert(gps.id)
            var m = leg
            m.mergedGPSID = gps.id
            m.maxSpeedKmh = [leg.maxSpeedKmh, gps.maxSpeedKmh].compactMap { $0 }.max()
            if m.fuelConsumptionL == nil { m.fuelConsumptionL = gps.fuelConsumptionL }
            if m.averageSpeedKmh == nil { m.averageSpeedKmh = gps.averageSpeedKmh }
            m.incomplete = leg.incomplete && gps.incomplete
            mergedByLegacyID[leg.id] = m
        }
        return trips.compactMap { t in
            if absorbedGPS.contains(t.id) { return nil }
            return mergedByLegacyID[t.id] ?? t
        }.sorted { $0.startTime > $1.startTime }
    }

    private static func interval(_ t: LocalTrip) -> (start: Date, end: Date) {
        let end = t.endTime ?? t.startTime.addingTimeInterval(t.durationSec ?? 0)
        return (t.startTime, max(end, t.startTime))
    }

    /// 匹配分（越大越像同一趟）；不匹配返回 nil
    private static func matchScore(legacy: LocalTrip, gps: LocalTrip) -> Double? {
        let a = interval(legacy), b = interval(gps)
        let overlap = min(a.end, b.end).timeIntervalSince(max(a.start, b.start))
        let shorter = min(a.end.timeIntervalSince(a.start), b.end.timeIntervalSince(b.start))
        guard shorter > 0, overlap >= shorter * 0.5 else { return nil }
        var distanceScore = 0.0
        if let d1 = legacy.distanceKm, let d2 = gps.distanceKm, d1 > 0, d2 > 0 {
            let diff = abs(d1 - d2)
            guard diff <= max(0.5, max(d1, d2) * 0.25) else { return nil }
            distanceScore = 1 - diff / max(d1, d2)
        } else {
            guard abs(legacy.startTime.timeIntervalSince(gps.startTime)) <= 600 else { return nil }
        }
        return overlap / shorter + distanceScore
    }
}

enum TripLocalStore {
    /// 全部行程按开始时间倒序（跨源去重合并后），适配原 UI 模型
    static func allAsOnStarTrips() -> [OnStarTrip] {
        TripMerger.merge(TripDatabase.shared.allTrips()).map { $0.asOnStarTrip }
    }

    static func grouped() -> [(date: String, trips: [OnStarTrip])] {
        var order: [String] = []
        var map: [String: [OnStarTrip]] = [:]
        for t in allAsOnStarTrips() {
            if map[t.date] == nil { order.append(t.date) }
            map[t.date, default: []].append(t)
        }
        return order.sorted(by: >).map { (date: $0, trips: map[$0] ?? []) }
    }

    static func trackPoints(tripID: String) -> [OnStarTrackPoint] {
        TripDatabase.shared.points(tripID: tripID).map {
            OnStarTrackPoint(lat: $0.latitude, lon: $0.longitude,
                             speed: $0.speedKmh ?? 0, time: "")
        }
    }

    static func saveTrackPoints(tripID: String, points: [OnStarTrackPoint]) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        TripDatabase.shared.insertPoints(points.map {
            LocalTripPoint(tripID: tripID, latitude: $0.lat, longitude: $0.lon,
                           altitude: nil, speedKmh: $0.speed,
                           timestamp: f.date(from: $0.time) ?? Date())
        })
    }
}

// MARK: - 行程记录卡（行程页顶部，状态明示）

struct TripRecordCard: View {
    @ObservedObject private var recorder = TripRecorder.shared
    @ObservedObject private var migration = TripMigrationService.shared

    var body: some View {
        DCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "location.circle")
                        .foregroundColor(DT.accent)
                    Text("GPS 行程记录").font(.subheadline).bold().foregroundColor(.white)
                    Spacer()
                    Text(recorder.state.rawValue)
                        .font(.caption).foregroundColor(
                            recorder.isRecording ? DT.accent : DT.textSub)
                }
                if recorder.isRecording {
                    Text(String(format: "已记录 %.1f km", recorder.distanceKm)
                         + (recorder.currentSpeedKmh.map { String(format: " · %.0f km/h", $0) } ?? ""))
                        .font(.caption).foregroundColor(DT.textSub)
                }
                if let t = recorder.statusText {
                    Text(t).font(.caption2).foregroundColor(DT.textAux)
                }
                HStack(spacing: 12) {
                    Button(recorder.isRecording ? "结束并保存" : "开始记录") {
                        if recorder.isRecording { recorder.stop() }
                        else { recorder.start() }
                    }
                    .font(.subheadline).bold()
                    .foregroundColor(.black)
                    .padding(.horizontal, 18).padding(.vertical, 9)
                    .background(DT.accent).clipShape(Capsule())
                    Toggle("OBD连接自动记录", isOn: $recorder.autoRecordEnabled)
                        .font(.caption).foregroundColor(DT.textSub)
                        .tint(DT.accent)
                }
                if let m = migration.statusText {
                    Text(m).font(.caption2).foregroundColor(DT.textAux)
                }
            }
        }
    }
}
