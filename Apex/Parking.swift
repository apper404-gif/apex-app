import SwiftUI
import MapKit
import CoreLocation

// MARK: - 停车记录（老大定：以发动机熄火为准）
// 转速 >0 变 0（熄火）时记 GPS 位置 + 时间；TripAutoRefresh 熄火判定处触发。
// 位置存 GCJ02（与轨迹/地图展示一致），只存本机 UserDefaults，最多保留 50 条。

struct ParkingRecord: Codable, Identifiable {
    var id: String
    var date: Date
    var latitude: Double   // GCJ02
    var longitude: Double  // GCJ02
    var address: String?
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

@MainActor
final class ParkingStore: NSObject, ObservableObject {
    static let shared = ParkingStore()
    @Published private(set) var records: [ParkingRecord] = []
    @Published private(set) var statusText: String?

    private let manager = CLLocationManager()
    private let defaultsKey = "apex.parkingRecords"
    private var pendingRecord = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        load()
    }

    /// 熄火触发：取一次定位记停车位置。无定位权限/取不到不伪造，只记状态。
    func recordOnEngineOff() {
        switch manager.authorizationStatus {
        case .notDetermined:
            pendingRecord = true
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            statusText = "定位权限未开启，未能记录停车位置"
        default:
            pendingRecord = true
            manager.requestLocation()
        }
    }

    func delete(_ record: ParkingRecord) {
        records.removeAll { $0.id == record.id }
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([ParkingRecord].self, from: data)
        else { return }
        records = decoded.sorted { $0.date > $1.date }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    private func add(location: CLLocation) {
        let gcj = CoordTransform.wgs84ToGcj02(lat: location.coordinate.latitude,
                                              lon: location.coordinate.longitude)
        // 5 分钟内同一位置（<50m）不重复记，避免熄火抖动刷屏
        if let last = records.first,
           Date().timeIntervalSince(last.date) < 300 {
            let prev = CLLocation(latitude: last.latitude, longitude: last.longitude)
            let cur = CLLocation(latitude: gcj.latitude, longitude: gcj.longitude)
            if prev.distance(from: cur) < 50 { return }
        }
        let record = ParkingRecord(id: UUID().uuidString, date: Date(),
                                   latitude: gcj.latitude, longitude: gcj.longitude,
                                   address: nil)
        records.insert(record, at: 0)
        if records.count > 50 { records = Array(records.prefix(50)) }
        save()
        statusText = nil
        OpLogStore.log(.trail, "已记录停车位置")
        reverseGeocode(record)
    }

    private func reverseGeocode(_ record: ParkingRecord) {
        let loc = CLLocation(latitude: record.latitude, longitude: record.longitude)
        CLGeocoder().reverseGeocodeLocation(loc) { [weak self] placemarks, _ in
            guard let p = placemarks?.first else { return }
            let parts = [p.locality, p.subLocality, p.thoroughfare, p.subThoroughfare, p.name]
                .compactMap { $0 }.filter { !$0.isEmpty }
            // 去掉相邻重复（如 name 与 thoroughfare 相同）
            var deduped: [String] = []
            for part in parts where deduped.last != part { deduped.append(part) }
            guard !deduped.isEmpty else { return }
            Task { @MainActor in
                guard let self,
                      let idx = self.records.firstIndex(where: { $0.id == record.id })
                else { return }
                self.records[idx].address = deduped.joined()
                self.save()
            }
        }
    }
}

extension ParkingStore: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard self.pendingRecord else { return }
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                manager.requestLocation()
            case .denied, .restricted:
                self.pendingRecord = false
                self.statusText = "定位权限未开启，未能记录停车位置"
            default:
                break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            guard self.pendingRecord, let loc = locations.last else { return }
            self.pendingRecord = false
            // 精度太差的点不记，宁缺毋滥
            guard loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 100 else {
                self.statusText = "定位精度不足，未能记录停车位置"
                return
            }
            self.add(location: loc)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {
        Task { @MainActor in
            guard self.pendingRecord else { return }
            self.pendingRecord = false
            self.statusText = "定位失败，未能记录停车位置"
        }
    }
}

// MARK: - 停车记录列表（设置页入口进入）

struct ParkingListView: View {
    @ObservedObject private var store = ParkingStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: DT.cardSpacing) {
                PageHeader(title: "停车记录", subtitle: "熄火时自动记录停车位置")
                if let status = store.statusText {
                    Text(status).font(.caption).foregroundColor(DT.warn)
                }
                if store.records.isEmpty {
                    GlassCard(radius: 24) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("暂无停车记录").foregroundColor(.white).bold()
                            Text("开车熄火后会自动记下停车位置和时间（需定位权限、OBD 连着读到转速）。")
                                .font(.caption).foregroundColor(DT.textSub)
                        }
                    }
                }
                ForEach(store.records) { record in
                    NavigationLink {
                        ParkingMapView(record: record)
                    } label: {
                        GlassCard(radius: 24) {
                            HStack(spacing: 12) {
                                Image(systemName: "parkingsign.circle.fill")
                                    .font(.system(size: 30)).foregroundColor(DT.accent)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(record.address ?? "停车位置")
                                        .foregroundColor(.white).bold()
                                        .lineLimit(2).multilineTextAlignment(.leading)
                                    Text(zhDate(record.date))
                                        .font(.caption).foregroundColor(DT.textSub)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundColor(DT.textAux)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) { store.delete(record) } label: {
                            Label("删除这条记录", systemImage: "trash")
                        }
                    }
                }
            }
            .padding(DT.pagePadding)
        }
        .background(ApexBackground())
        .navigationBarHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { dismiss() }.foregroundColor(DT.accent)
            }
        }
    }
}

// MARK: - 停车位置地图

struct ParkingMapView: View {
    let record: ParkingRecord
    @State private var cameraPosition: MapCameraPosition

    init(record: ParkingRecord) {
        self.record = record
        _cameraPosition = State(initialValue: .region(MKCoordinateRegion(
            center: record.coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.004, longitudeDelta: 0.004))))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DT.cardSpacing) {
            PageHeader(title: "停车位置", subtitle: zhDate(record.date))
            Map(position: $cameraPosition, interactionModes: [.pan, .zoom]) {
                Annotation("停车", coordinate: record.coordinate) {
                    ZStack {
                        Circle().fill(DT.accent).frame(width: 36, height: 36)
                            .shadow(color: DT.accent.opacity(0.7), radius: 8)
                        Text("P").font(.system(size: 18, weight: .heavy))
                            .foregroundColor(.black)
                    }
                }
            }
            .mapStyle(.standard(elevation: .flat))
            .frame(height: 420)
            .clipShape(RoundedRectangle(cornerRadius: DT.cardRadius, style: .continuous))
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(record.address ?? "暂无地址信息").foregroundColor(.white).bold()
                    Text("停车时间 \(zhDate(record.date))")
                        .font(.caption).foregroundColor(DT.textSub)
                    Button {
                        let item = MKMapItem(placemark: MKPlacemark(coordinate: record.coordinate))
                        item.name = "停车位置"
                        item.openInMaps(launchOptions: [
                            MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking
                        ])
                    } label: {
                        Text("在地图中步行导航过去")
                            .font(.subheadline).bold().foregroundColor(.black)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(DT.accent, in: Capsule())
                    }
                    .padding(.top, 4)
                }
            }
            Spacer()
        }
        .padding(DT.pagePadding)
        .background(ApexBackground())
        .navigationBarTitleDisplayMode(.inline)
    }
}
