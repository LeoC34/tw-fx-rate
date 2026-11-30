// 外幣匯率比價 Mac App
// 畫面用 SwiftUI；匯率抓取和排名全部交給 fxrank.py（Python），App 只負責顯示。
// 以後銀行改版、手續費調整，都只要更新 fxrank.py 或 fx_settings.json，不用重新編譯 App。

import SwiftUI
import AppKit
import WebKit
import MapKit
import CoreLocation

// MARK: - fxrank.py 輸出的 JSON 格式

struct FXResult: Decodable {
    let currency: String
    let rateTypeText: String
    let amount: Double?
    let withFee: Bool
    let area: String?
    let generatedAt: String
    let ranking: [RankRow]
    let totalBanksRanked: Int
    let spread: Double?
    let staleCount: Int?
    let noBranch: [String]
    let noRate: [String]
    let errors: [BankError]
}

struct RankRow: Decodable, Identifiable {
    var id: String { bank }
    let rank: Int
    let bank: String
    let rate: Double
    let source: String
    let twd: Double?
    let fee: Double?
    let feeText: String?
    let feeSure: Bool?
    let total: Double?
    let branchCount: Int?
    let branches: [Branch]?
    let rateTime: String?
    let freshness: String?
    let timeText: String?

    var isStale: Bool { freshness == "stale" }
}

struct Branch: Decodable, Identifiable {
    var id: String { name + address }
    let name: String
    let address: String
    let tel: String
    let fxStatus: String
    let fxText: String
    let locationGuessed: Bool
}

struct BankError: Decodable, Identifiable {
    var id: String { bank }
    let bank: String
    let message: String
}

struct ErrorBox: Decodable { let error: String }

struct AreaCity: Decodable, Identifiable {
    var id: String { city }
    let city: String
    let districts: [String]
}

// MARK: - 呼叫 Python

enum RunError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

enum Paths {
    /// App 內建的 Python（打包時放進 Resources/python/<架構>/），沒有的話用系統的 python3
    static var python: String {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        if let res = Bundle.main.resourcePath {
            let bundled = res + "/python/\(arch)/bin/python3"
            if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        }
        return "/usr/bin/python3"
    }

    static var usesBundledPython: Bool { python != "/usr/bin/python3" }

    /// App 內建的 fxrank.py
    static var bundledScript: String? { Bundle.main.path(forResource: "fxrank", ofType: "py") }

    /// 設定檔放在 ~/Library/Application Support/外幣匯率比價/fx_settings.json
    static var settingsFile: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("外幣匯率比價").appendingPathComponent("fx_settings.json")
    }

    /// 第一次使用時，把舊版放在「下載」資料夾的設定搬過來
    static func migrateOldSettings() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: settingsFile.path) else { return }
        let old = NSHomeDirectory() + "/Downloads/fx_settings.json"
        guard fm.fileExists(atPath: old) else { return }
        try? fm.createDirectory(at: settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.copyItem(atPath: old, toPath: settingsFile.path)
    }
}

enum Runner {
    static func run(script: String, args: [String]) async throws -> Data {
        guard FileManager.default.fileExists(atPath: script) else {
            throw RunError.message("找不到 fxrank.py：\(script)\n請按下方「選擇 fxrank.py…」指定位置，或按「改用內建」。")
        }
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: Paths.python)
                p.arguments = [script] + args
                var env = ProcessInfo.processInfo.environment
                env["PYTHONIOENCODING"] = "utf-8"
                env["PYTHONDONTWRITEBYTECODE"] = "1"
                env["FXRANK_SETTINGS"] = Paths.settingsFile.path
                // 內建 Python 不會自動讀 macOS 的憑證，指定系統的憑證檔，HTTPS 才連得上銀行網站
                if FileManager.default.fileExists(atPath: "/etc/ssl/cert.pem") {
                    env["SSL_CERT_FILE"] = "/etc/ssl/cert.pem"
                }
                p.environment = env
                let out = Pipe()
                let err = Pipe()
                p.standardOutput = out
                p.standardError = err
                do {
                    try p.run()
                } catch {
                    cont.resume(throwing: RunError.message("無法執行 python3：\(error.localizedDescription)"))
                    return
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                let errData = err.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if data.isEmpty {
                    let msg = String(data: errData, encoding: .utf8) ?? ""
                    cont.resume(throwing: RunError.message(msg.isEmpty ? "fxrank.py 沒有回傳任何資料" : msg))
                } else {
                    cont.resume(returning: data)
                }
            }
        }
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }
}


// MARK: - 臺灣銀行：用內建瀏覽器（WebKit）通過驗證後讀匯率

enum BotFetcher {
    /// 在頁面裡執行：先試著下載 CSV；不行就直接讀網頁上的匯率表格，轉成同樣的 CSV 格式。
    /// 回傳 JSON 字串，裡面附上診斷資訊。
    static let script = #"""
    const info = {url: location.href, title: document.title, csv: '', table: '', note: ''};
    try {
        const r = await fetch('/xrt/flcsv/0/day', {credentials: 'include'});
        const buf = await r.arrayBuffer();
        let t = new TextDecoder('utf-8').decode(buf);
        if (t.indexOf('本行買入') < 0) { try { t = new TextDecoder('big5').decode(buf); } catch (e) {} }
        info.csv = t;
        info.note += 'csv status ' + r.status + '; ';
    } catch (e) { info.note += 'csv error ' + e + '; '; }
    try {
        const lines = ['幣別,匯率,現金,即期,匯率,現金,即期'];
        document.querySelectorAll('table tbody tr').forEach(tr => {
            const cells = Array.from(tr.querySelectorAll('td')).map(td => td.innerText.trim());
            if (cells.length < 5) return;
            const m = cells[0].match(/\(([A-Z]{3})\)/);
            if (!m) return;
            const v = cells.slice(1, 5).map(x => (x.match(/^[\d.]+$/) ? x : '0'));
            // 網頁欄位順序：現金買入, 現金賣出, 即期買入, 即期賣出
            lines.push([m[1], '本行買入', v[0], v[2], '本行賣出', v[1], v[3]].join(','));
        });
        if (lines.length > 1) info.table = lines.join('\n');
    } catch (e) { info.note += 'table error ' + e + '; '; }
    const bodyText = document.body ? document.body.innerText : '';
    const tm = bodyText.match(/牌價最新掛牌時間[：:]\s*(\d{4}\/\d{1,2}\/\d{1,2} \d{1,2}:\d{2})/);
    if (tm) {
        if (info.csv) info.csv += '\nTIME,' + tm[1];
        if (info.table) info.table += '\nTIME,' + tm[1];
    }
    info.body = bodyText.slice(0, 800);
    return JSON.stringify(info);
    """#

    struct Info: Decodable {
        let url: String
        let title: String
        let csv: String
        let table: String
        let note: String
        let body: String?
    }

    /// 回傳 (CSV 文字或 nil, 診斷紀錄)。
    @MainActor
    static func fetch() async -> (String?, String) {
        // 放進一個看不見的視窗，避免系統把背景網頁暫停
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let webView = WKWebView(frame: window.contentView?.bounds ?? .zero)
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        window.contentView = webView
        window.orderBack(nil)
        webView.load(URLRequest(url: URL(string: "https://rate.bot.com.tw/xrt?Lang=zh-TW")!))

        var log = "臺灣銀行讀取紀錄 \(Date())\n"
        defer { webView.stopLoading(); window.orderOut(nil) }
        for i in 1...12 {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            do {
                let value = try await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
                guard let json = value as? String, let data = json.data(using: .utf8),
                      let info = try? JSONDecoder().decode(Info.self, from: data) else {
                    log += "第 \(i) 次：回傳格式不對\n"
                    continue
                }
                log += "第 \(i) 次：title=\(info.title) url=\(info.url) \(info.note)"
                    + "csv前段=\(info.csv.prefix(120).replacingOccurrences(of: "\n", with: "⏎")) "
                    + "表格列數=\(info.table.split(separator: "\n").count)\n"
                if info.csv.contains("本行買入") { return (info.csv, log) }
                if info.table.contains("本行買入") { return (info.table, log) }
                if i == 12 { log += "最後的網頁內容：\n\(info.body ?? "")\n" }
            } catch {
                log += "第 \(i) 次：JavaScript 錯誤 \(error.localizedDescription)\n"
            }
        }
        return (nil, log)
    }
}


// MARK: - 地圖：分行定位（地址轉座標，結果記在電腦裡）

struct BranchPin: Identifiable {
    var id: String { bank + "|" + branch.name + "|" + branch.address }
    let bank: String
    let rank: Int
    let isStale: Bool
    let totalText: String
    let branch: Branch
    let coordinate: CLLocationCoordinate2D
}

/// 地圖上的一個標記：一間分行，或幾間靠很近的分行合成一群
struct MapMarker: Identifiable {
    let id: String
    let coordinate: CLLocationCoordinate2D
    let pins: [BranchPin]
    var best: BranchPin { pins.min(by: { $0.rank < $1.rank })! }
    var isCluster: Bool { pins.count > 1 }
}

enum AddressTools {
    static func normalize(_ s: String) -> String {
        s.replacingOccurrences(of: "臺", with: "台").replacingOccurrences(of: " ", with: "")
    }

    /// 只留下「…號」之前的部分，地址轉座標比較準
    static func short(_ address: String) -> String {
        var s = normalize(address)
        if let r = s.range(of: "號") { s = String(s[..<r.upperBound]) }
        return s
    }

    /// 從地址讀出（縣市, 行政區），例如（台北市, 中正區）
    static func area(_ address: String) -> (String, String)? {
        let s = normalize(address)
        guard let re = try? NSRegularExpression(pattern: "^(?:\\d{3,6})?(..[市縣])(.{1,3}?[區鄉鎮市])") else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (ns.substring(with: m.range(at: 1)), ns.substring(with: m.range(at: 2)))
    }

    static func inTaiwan(_ c: CLLocationCoordinate2D) -> Bool {
        (21.8...26.5).contains(c.latitude) && (118.0...122.2).contains(c.longitude)
    }

    /// 轉出來的位置是不是在預期的行政區
    static func matches(_ mark: CLPlacemark, expected: (String, String)?) -> Bool {
        guard let loc = mark.location?.coordinate, inTaiwan(loc) else { return false }
        guard let exp = expected else { return true }
        let (city, district) = exp
        let parts = [mark.administrativeArea, mark.subAdministrativeArea, mark.locality,
                     mark.subLocality, mark.name, mark.thoroughfare].compactMap { $0 }
        let text = normalize(parts.joined(separator: " "))
        if text.contains(district) { return true }
        // 有寫到別的「XX區」，代表落在其他行政區 → 不採用
        if text.range(of: "[\\p{Han}]{1,3}[區鄉鎮]", options: .regularExpression) != nil { return false }
        // 沒有行政區資訊時，至少縣市要對
        return text.isEmpty || text.contains(city) || !text.contains("市") && !text.contains("縣")
    }
}

@MainActor
final class GeoStore: ObservableObject {
    @Published var pins: [BranchPin] = []
    @Published var done = 0
    @Published var total = 0
    @Published var failed = 0
    @Published var working = false
    @Published var limitedToTop: Int? = nil
    @Published var revision = 0        // 分行整批換掉時 +1，地圖會重新對焦

    private var cache: [String: [Double]] = [:]
    private let geocoder = CLGeocoder()
    private var task: Task<Void, Never>?
    private let cacheFile: URL

    nonisolated init() {
        // v2：加入行政區檢查後重新建立，避免沿用之前定位錯的座標
        let file = Paths.settingsFile.deletingLastPathComponent().appendingPathComponent("geocache_v2.json")
        cacheFile = file
        if let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([String: [Double]].self, from: data) {
            cache = saved
        }
    }

    private func saveCache() {
        try? FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(cache) { try? data.write(to: cacheFile) }
    }

    private var generation = 0

    func cancel() {
        generation += 1
        task?.cancel()
        geocoder.cancelGeocode()
        working = false
    }

    /// 查一個地址；先用簡短地址，不對再用完整地址
    private func geocode(_ address: String) async -> CLLocationCoordinate2D? {
        let expected = AddressTools.area(address)
        var queries = [AddressTools.short(address)]
        let full = AddressTools.normalize(address)
        if full != queries[0] { queries.append(full) }
        for q in queries {
            for attempt in 0..<2 {
                if Task.isCancelled { return nil }
                do {
                    // 指定繁體中文，回傳的行政區名稱才能跟地址比對
                    let marks = try await geocoder.geocodeAddressString(q, in: nil,
                                                                        preferredLocale: Locale(identifier: "zh_Hant_TW"))
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if let good = marks.prefix(3).first(where: { AddressTools.matches($0, expected: expected) }),
                       let c = good.location?.coordinate {
                        return c
                    }
                    break   // 有結果但位置不對 → 換下一種寫法
                } catch {
                    // 查不到或查太快被系統限制；被限制時等一下再試
                    if (error as NSError).code == CLError.network.rawValue && attempt == 0 {
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        continue
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    break
                }
            }
        }
        return nil
    }

    /// 依排名把分行放上地圖。districtLevel=false（整個縣市）時只放前 5 名銀行。
    func locate(_ r: FXResult, districtLevel: Bool) {
        cancel()
        let rows = districtLevel ? r.ranking : Array(r.ranking.prefix(5))
        limitedToTop = districtLevel ? nil : min(5, r.ranking.count)
        let gen = generation
        task = Task { [weak self] in
            _ = await self?.run(rows, generation: gen)
        }
    }

    /// 把所有分行定位完再回傳（「我的附近」用）
    func locateAll(_ r: FXResult) async -> [BranchPin] {
        cancel()
        limitedToTop = nil
        return await run(r.ranking, generation: generation)
    }

    private func run(_ rows: [RankRow], generation gen: Int) async -> [BranchPin] {
        pins = []
        failed = 0
        var jobs: [(RankRow, Branch)] = []
        for row in rows {
            for b in row.branches ?? [] { jobs.append((row, b)) }
        }
        total = jobs.count
        done = 0
        guard !jobs.isEmpty else { return [] }
        working = true
        var newlyFound = 0
        for (row, b) in jobs {
            if Task.isCancelled || gen != generation { return pins }
            let key = AddressTools.short(b.address)
            var coord: CLLocationCoordinate2D?
            if let c = cache[key], c.count == 2 {
                coord = CLLocationCoordinate2D(latitude: c[0], longitude: c[1])
            } else if let c = await geocode(b.address) {
                coord = c
                cache[key] = [c.latitude, c.longitude]
                newlyFound += 1
                if newlyFound % 10 == 0 { saveCache() }
            }
            if Task.isCancelled || gen != generation { return pins }
            if let coord = coord {
                let amount = row.total ?? row.twd
                pins.append(BranchPin(bank: row.bank, rank: row.rank, isStale: row.isStale,
                                      totalText: amount.map { money($0) } ?? rateText(row.rate),
                                      branch: b, coordinate: coord))
            } else {
                failed += 1
            }
            done += 1
        }
        saveCache()
        working = false
        return pins
    }

    /// 「我的附近」：換成篩選後的分行（排名重新編號）
    func replacePins(_ newPins: [BranchPin]) {
        pins = newPins
        revision += 1
        total = newPins.count
        done = newPins.count
        failed = 0
        working = false
    }
}

// MARK: - 我的位置

enum LocationError: LocalizedError {
    case denied, failed(String), timeout
    var errorDescription: String? {
        switch self {
        case .denied:
            return "沒有定位權限。請到「系統設定 → 隱私權與安全性 → 定位服務」，打開定位服務並允許「外幣匯率比價」使用。"
        case .failed(let m): return "取得位置失敗：\(m)"
        case .timeout: return "取得位置逾時，請確認 Wi‑Fi 已開啟後再試一次。"
        }
    }
}

@MainActor
final class LocationProvider: NSObject, CLLocationManagerDelegate {
    private let manager: CLLocationManager
    private var continuation: CheckedContinuation<CLLocation, Error>?

    nonisolated override init() {
        manager = CLLocationManager()
        super.init()
    }

    func current() async throws -> CLLocation {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        let loc: CLLocation = try await withCheckedThrowingContinuation { c in
            continuation = c
            switch manager.authorizationStatus {
            case .notDetermined:
                manager.requestWhenInUseAuthorization()
            case .denied, .restricted:
                finish(.failure(LocationError.denied))
            default:
                manager.requestLocation()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                Task { @MainActor in self?.finish(.failure(LocationError.timeout)) }
            }
        }
        return loc
    }

    private func finish(_ result: Result<CLLocation, Error>) {
        guard let c = continuation else { return }
        continuation = nil
        c.resume(with: result)
    }

    private func authorizationChanged() {
        guard continuation != nil else { return }
        switch manager.authorizationStatus {
        case .notDetermined: return
        case .denied, .restricted: finish(.failure(LocationError.denied))
        default: manager.requestLocation()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in self.authorizationChanged() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        let lat = last.coordinate.latitude, lon = last.coordinate.longitude
        Task { @MainActor in self.finish(.success(CLLocation(latitude: lat, longitude: lon))) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let msg = error.localizedDescription
        Task { @MainActor in self.finish(.failure(LocationError.failed(msg))) }
    }
}

enum Nearby {
    /// 圓心加上半徑邊緣的 8 個點
    static func ring(_ c: CLLocationCoordinate2D, km: Double) -> [CLLocation] {
        var pts = [CLLocation(latitude: c.latitude, longitude: c.longitude)]
        for i in 0..<8 {
            let ang = Double(i) * Double.pi / 4
            let d = km * 0.95
            let dLat = d * cos(ang) / 111.32
            let dLon = d * sin(ang) / (111.32 * cos(c.latitude * Double.pi / 180))
            pts.append(CLLocation(latitude: c.latitude + dLat, longitude: c.longitude + dLon))
        }
        return pts
    }

    /// 找出這個圓碰到哪些行政區（只回傳有分行資料的）
    @MainActor
    static func districts(around c: CLLocationCoordinate2D, km: Double, known: [AreaCity]) async -> [String] {
        let geocoder = CLGeocoder()
        var found: [String] = []
        for p in ring(c, km: km) {
            if Task.isCancelled { break }
            if let marks = try? await geocoder.reverseGeocodeLocation(p, preferredLocale: Locale(identifier: "zh_Hant_TW")),
               let m = marks.first {
                let text = AddressTools.normalize([m.administrativeArea, m.subAdministrativeArea, m.locality,
                                                   m.subLocality, m.name, m.thoroughfare]
                    .compactMap { $0 }.joined(separator: " "))
                for a in known where text.contains(a.city) {
                    for d in a.districts where text.contains(d) {
                        let name = a.city + d
                        if !found.contains(name) { found.append(name) }
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return found
    }

    static func distanceText(_ km: Double) -> String {
        km < 1 ? "\(Int((km * 1000 / 10).rounded()) * 10) 公尺" : String(format: "%.1f 公里", km)
    }
}

// MARK: - 地圖畫面

func rankFill(_ rank: Int, stale: Bool) -> AnyShapeStyle {
    rank <= 3 && !stale ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.gray)
}

@MainActor
struct PinView: View {
    let pin: BranchPin
    let selected: Bool
    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle()
                    .fill(rankFill(pin.rank, stale: pin.isStale))
                    .frame(width: selected ? 34 : 26, height: selected ? 34 : 26)
                    .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.3), radius: 3, y: 2)
                Text("\(pin.rank)")
                    .font(.system(size: selected ? 14 : 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
            Image(systemName: "triangle.fill")
                .font(.system(size: 7))
                .rotationEffect(.degrees(180))
                .foregroundStyle(.white)
                .offset(y: -2)
        }
        .opacity(pin.isStale && !selected ? 0.75 : 1)
        .animation(.spring(response: 0.25), value: selected)
    }
}

/// 合併後的圓圈：顯示有幾間，顏色跟著其中排名最好的銀行
@MainActor
struct ClusterView: View {
    let marker: MapMarker
    var body: some View {
        let best = marker.best
        ZStack {
            Circle()
                .fill(rankFill(best.rank, stale: best.isStale))
                .opacity(0.9)
            Circle().strokeBorder(.white, lineWidth: 2.5)
            VStack(spacing: -2) {
                Text("\(marker.pins.count)")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                Text("間").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(.white)
        }
        .frame(width: 38 + CGFloat(min(marker.pins.count, 10)) * 1.5,
               height: 38 + CGFloat(min(marker.pins.count, 10)) * 1.5)
        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
    }
}

@MainActor
struct BranchMapView: View {
    @ObservedObject var geo: GeoStore
    var userLocation: CLLocationCoordinate2D? = nil
    @State private var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 25.04, longitude: 121.55),
        span: MKCoordinateSpan(latitudeDelta: 0.08, longitudeDelta: 0.08))
    @State private var selectedID: String?
    @State private var listPins: [BranchPin] = []
    @State private var fittedCount = 0

    var selected: BranchPin? { geo.pins.first { $0.id == selectedID } }

    /// 依目前的縮放程度，把畫面上靠太近的分行合成一群
    var markers: [MapMarker] {
        // 合併距離約等於圓圈的大小，圓圈之間才不會互相重疊
        let tLat = region.span.latitudeDelta * 0.075
        let tLon = region.span.longitudeDelta * 0.055
        var groups: [[BranchPin]] = []
        for pin in geo.pins.sorted(by: { $0.rank < $1.rank }) {
            if let i = groups.firstIndex(where: {
                abs($0[0].coordinate.latitude - pin.coordinate.latitude) < tLat &&
                abs($0[0].coordinate.longitude - pin.coordinate.longitude) < tLon
            }) {
                groups[i].append(pin)
            } else {
                groups.append([pin])
            }
        }
        var out = groups.map { g -> MapMarker in
            let lat = g.map(\.coordinate.latitude).reduce(0, +) / Double(g.count)
            let lon = g.map(\.coordinate.longitude).reduce(0, +) / Double(g.count)
            return MapMarker(id: g.count == 1 ? g[0].id : "c:" + g.map(\.id).sorted().joined(),
                             coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon), pins: g)
        }
        if let me = userLocation {
            out.append(MapMarker(id: "me", coordinate: me, pins: []))
        }
        return out
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Map(coordinateRegion: $region, annotationItems: markers) { marker in
                MapAnnotation(coordinate: marker.coordinate,
                              anchorPoint: marker.isCluster ? CGPoint(x: 0.5, y: 0.5) : CGPoint(x: 0.5, y: 1)) {
                    Group {
                    if marker.id == "me" {
                        ZStack {
                            Circle().fill(Color.blue.opacity(0.2)).frame(width: 44, height: 44)
                            Circle().fill(Color.blue).frame(width: 16, height: 16)
                                .overlay(Circle().strokeBorder(.white, lineWidth: 3))
                                .shadow(color: .black.opacity(0.3), radius: 3)
                        }
                        .help("你的位置")
                    } else if marker.isCluster {
                        ClusterView(marker: marker)
                            .onTapGesture { tapCluster(marker) }
                            .help("\(marker.pins.count) 間分行，點一下放大")
                    } else {
                        let pin = marker.pins[0]
                        PinView(pin: pin, selected: pin.id == selectedID)
                            .onTapGesture { withAnimation { listPins = []; selectedID = pin.id } }
                            .help("\(pin.rank). \(pin.bank) \(pin.branch.name)")
                    }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.25), lineWidth: 1))

            VStack {
                HStack {
                    statusBadge
                    Spacer()
                    Button { fit(geo.pins) } label: { Label("顯示全部", systemImage: "scope") }
                        .buttonStyle(GlassButtonStyle())
                }
                Spacer()
            }
            .padding(12)

            if let p = selected {
                detailCard(p)
                    .padding(12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if !listPins.isEmpty {
                clusterList
                    .padding(12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: geo.pins.count) { n in
            if n == 0 { selectedID = nil; listPins = [] }
            // 第一個點出現時先對焦，之後每多 10 個再調整，定位完成時最後調整一次
            if n == 1 || n - fittedCount >= 10 { fit(geo.pins) }
        }
        .onChange(of: geo.working) { working in
            if !working { fit(geo.pins) }
        }
        .onChange(of: geo.revision) { _ in
            selectedID = nil
            listPins = []
            fit(geo.pins)
        }
        .onAppear { fit(geo.pins) }
    }

    var statusBadge: some View {
        HStack(spacing: 6) {
            if geo.working {
                ProgressView().controlSize(.small)
                Text("定位分行 \(geo.done)/\(geo.total)（第一次較慢，之後會記住）")
            } else if geo.total == 0 {
                Text("這一區沒有可顯示的分行")
            } else {
                Image(systemName: "mappin.and.ellipse")
                Text("\(geo.pins.count) 間分行" + (geo.failed > 0 ? "・\(geo.failed) 間無法確認位置，未標示" : ""))
            }
            if let top = geo.limitedToTop {
                Text("・只顯示前 \(top) 名銀行，選行政區可看全部").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }

    /// 點一群：分散的就放大；幾乎在同一個位置（例如同一棟大樓）就列出清單
    func tapCluster(_ m: MapMarker) {
        let lats = m.pins.map(\.coordinate.latitude), lons = m.pins.map(\.coordinate.longitude)
        let spread = max(lats.max()! - lats.min()!, lons.max()! - lons.min()!)
        if spread < 0.0006 || region.span.latitudeDelta < 0.004 {
            withAnimation { selectedID = nil; listPins = m.pins.sorted { $0.rank < $1.rank } }
        } else {
            withAnimation { selectedID = nil; listPins = [] }
            fit(m.pins, padding: 2.2)
        }
    }

    var clusterList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("這裡有 \(listPins.count) 間分行").font(.headline)
                Spacer()
                Button { withAnimation { listPins = [] } } label: { Image(systemName: "xmark") }
                    .buttonStyle(GlassButtonStyle())
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(listPins) { p in
                        Button {
                            withAnimation { listPins = []; selectedID = p.id }
                        } label: {
                            HStack(spacing: 10) {
                                ZStack {
                                    Circle().fill(rankFill(p.rank, stale: p.isStale))
                                    Text("\(p.rank)").font(.system(size: 11, weight: .bold, design: .rounded))
                                        .foregroundStyle(.white)
                                }
                                .frame(width: 24, height: 24)
                                Text("\(p.bank) \(p.branch.name)").font(.callout.weight(.semibold))
                                Spacer()
                                Text(p.totalText).font(.callout.monospacedDigit())
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(8)
                            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 220)
        }
        .glass(radius: 16, padding: 14)
    }

    func detailCard(_ p: BranchPin) -> some View {
        let ok = p.branch.fxStatus == "confirmed"
        return HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(rankFill(p.rank, stale: p.isStale))
                Text("\(p.rank)").font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(.white)
            }
            .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("\(p.bank) \(p.branch.name)").font(.headline)
                    Text(p.totalText).font(.headline.monospacedDigit()).foregroundStyle(Theme.teal)
                }
                Text(p.branch.address).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                HStack(spacing: 10) {
                    Text("☎ \(p.branch.tel)").font(.callout.monospacedDigit()).textSelection(.enabled)
                    Label(p.branch.fxText, systemImage: ok ? "checkmark.seal.fill" : "phone.circle.fill")
                        .font(.caption).foregroundStyle(ok ? Color.green : Color.orange)
                }
            }
            Spacer()
            Button {
                let q = (p.bank + p.branch.name + " " + AddressTools.short(p.branch.address))
                    .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
                if let url = URL(string: "http://maps.apple.com/?q=\(q)&ll=\(p.coordinate.latitude),\(p.coordinate.longitude)") {
                    NSWorkspace.shared.open(url)
                }
            } label: { Label("在地圖 App 開啟", systemImage: "map") }
            .buttonStyle(GlassButtonStyle())
            Button { withAnimation { selectedID = nil } } label: { Image(systemName: "xmark") }
                .buttonStyle(GlassButtonStyle())
        }
        .glass(radius: 16, padding: 14)
    }

    func fit(_ pins: [BranchPin], padding: Double = 1.4) {
        var pts = pins.map(\.coordinate)
        if pins.count == geo.pins.count, let me = userLocation { pts.append(me) }
        guard !pts.isEmpty else { return }
        if pins.count == geo.pins.count { fittedCount = pts.count }
        let lats = pts.map(\.latitude), lons = pts.map(\.longitude)
        let center = CLLocationCoordinate2D(latitude: (lats.min()! + lats.max()!) / 2,
                                            longitude: (lons.min()! + lons.max()!) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max((lats.max()! - lats.min()!) * padding, 0.004),
                                    longitudeDelta: max((lons.max()! - lons.min()!) * padding, 0.004))
        withAnimation(.easeInOut(duration: 0.4)) {
            region = MKCoordinateRegion(center: center, span: span)
        }
    }
}

// MARK: - 格式化

func money(_ v: Double) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.maximumFractionDigits = 0
    return "NT$ " + (f.string(from: NSNumber(value: v)) ?? String(Int(v)))
}

func rateText(_ v: Double) -> String {
    var s = String(format: "%.5f", v)
    while s.hasSuffix("0") { s.removeLast() }
    if s.hasSuffix(".") { s.removeLast() }
    return s
}

let currencies: [(String, String)] = [
    ("JPY", "日圓"), ("USD", "美金"), ("EUR", "歐元"), ("CNY", "人民幣"), ("HKD", "港幣"),
    ("KRW", "韓元"), ("GBP", "英鎊"), ("AUD", "澳幣"), ("CAD", "加幣"), ("SGD", "新加坡幣"),
    ("THB", "泰銖"), ("CHF", "瑞士法郎"), ("NZD", "紐西蘭幣"), ("ZAR", "南非幣"), ("SEK", "瑞典幣"),
]

// MARK: - 設計：毛玻璃＋湖水綠

enum Theme {
    static let teal = Color(red: 0.16, green: 0.72, blue: 0.70)       // 湖水綠
    static let tealDeep = Color(red: 0.05, green: 0.52, blue: 0.56)
    static let mint = Color(red: 0.55, green: 0.90, blue: 0.82)
    static let gradient = LinearGradient(colors: [mint, teal, tealDeep],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
}

/// macOS 原生的毛玻璃（透出桌面）
struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blending
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        v.material = material
        v.blendingMode = blending
    }
}

/// 毛玻璃卡片
struct Glass: ViewModifier {
    var radius: CGFloat = 18
    var padding: CGFloat = 16
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.05)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing),
                                  lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.12), radius: 14, x: 0, y: 6)
    }
}

extension View {
    func glass(radius: CGFloat = 18, padding: CGFloat = 16) -> some View {
        modifier(Glass(radius: radius, padding: padding))
    }
}

/// 背景：毛玻璃＋幾團柔和的湖水綠光暈
struct GlassBackground: View {
    var body: some View {
        ZStack {
            VisualEffect()
            Circle().fill(Theme.teal.opacity(0.35)).frame(width: 520, height: 520).blur(radius: 120)
                .offset(x: -320, y: -240)
            Circle().fill(Theme.mint.opacity(0.30)).frame(width: 460, height: 460).blur(radius: 120)
                .offset(x: 380, y: 260)
            Circle().fill(Theme.tealDeep.opacity(0.22)).frame(width: 380, height: 380).blur(radius: 110)
                .offset(x: 260, y: -300)
        }
        .ignoresSafeArea()
    }
}

/// 有小標題的欄位外框
struct Field<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 1))
        }
    }
}

/// 膠囊形狀的小標籤
struct Chip: View {
    let text: String
    var color: Color = Theme.teal
    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }
}

/// 現鈔／即期 切換
struct PillToggle: View {
    @Binding var isCash: Bool
    var body: some View {
        HStack(spacing: 2) {
            pill("現鈔", sub: "臨櫃換現金", on: isCash) { isCash = true }
            pill("即期", sub: "存外幣帳戶", on: !isCash) { isCash = false }
        }
        .padding(3)
        .background(.thinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
    }

    func pill(_ title: String, sub: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: { withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { action() } }) {
            HStack(spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(sub).font(.caption).opacity(0.8)
            }
            .padding(.horizontal, 14)
            .frame(height: 28)
            .foregroundStyle(on ? Color.white : Color.primary)
            .background {
                if on { Capsule().fill(Theme.gradient).shadow(color: Theme.teal.opacity(0.4), radius: 6, y: 2) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 湖水綠主按鈕
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 26)
            .frame(height: 36)
            .background(Theme.gradient, in: Capsule())
            .shadow(color: Theme.teal.opacity(configuration.isPressed ? 0.2 : 0.45), radius: 10, y: 4)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// 次要的毛玻璃按鈕
struct GlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(.thinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - 畫面

@main
struct FXRankApp: App {
    var body: some Scene {
        WindowGroup("外幣匯率比價") {
            ContentView()
                .frame(minWidth: 900, minHeight: 660)
                .tint(Theme.teal)
        }
        .windowStyle(.hiddenTitleBar)
    }
}

@MainActor
struct ContentView: View {
    /// 空字串＝用 App 內建的 fxrank.py；有值＝開發用，指定外部的 fxrank.py
    @AppStorage("customScriptPath") private var customScriptPath: String = ""

    var scriptPath: String {
        if !customScriptPath.isEmpty { return customScriptPath }
        return Paths.bundledScript ?? (NSHomeDirectory() + "/Downloads/fxrank.py")
    }
    @AppStorage("currency") private var currency: String = "JPY"
    @AppStorage("amountText") private var amountText: String = "50000"
    @AppStorage("isCash") private var isCash: Bool = true
    @AppStorage("customer") private var customer: Bool = false
    @AppStorage("city") private var city: String = "全台"
    @AppStorage("district") private var district: String = "全部"

    @State private var areas: [AreaCity] = []
    @State private var result: FXResult?
    @State private var errorMessage: String?
    @State private var loading = false
    @State private var status = ""
    @State private var expanded: Set<String> = []
    @State private var showMap = false
    @StateObject private var geo = GeoStore()

    // 我的附近
    @AppStorage("useNearby") private var useNearby: Bool = false
    @AppStorage("radiusKm") private var radiusKm: Double = 2
    @AppStorage("sortByDistance") private var sortByDistance: Bool = false
    @State private var locator = LocationProvider()
    @State private var nearbySource: FXResult?
    @State private var nearbyPins: [BranchPin] = []
    @State private var nearbyDist: [String: Double] = [:]      // 分行 id → 公里
    @State private var nearbyCenter: CLLocationCoordinate2D?

    var districts: [String] {
        ["全部"] + (areas.first(where: { $0.city == city })?.districts ?? [])
    }

    var body: some View {
        ZStack {
            GlassBackground()
            VStack(alignment: .leading, spacing: 14) {
                header
                controls
                content
                footer
            }
            .padding(.horizontal, 22)
            .padding(.top, 30)
            .padding(.bottom, 16)
        }
        .task {
            Paths.migrateOldSettings()
            await loadAreas()
        }
    }

    // 標題
    var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "dollarsign.arrow.circlepath")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Theme.gradient)
            Text("外幣匯率比價")
                .font(.system(size: 26, weight: .bold, design: .rounded))
            Text("台灣 17 家銀行・含臨櫃手續費・全台分行")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    // 查詢條件卡片
    var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .bottom, spacing: 14) {
                Field(title: "幣別") {
                    Picker("", selection: $currency) {
                        ForEach(currencies, id: \.0) { c in Text("\(c.1)  \(c.0)").tag(c.0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .buttonStyle(.borderless)
                }
                .frame(width: 160)

                Field(title: "金額") {
                    HStack(spacing: 6) {
                        TextField("50000", text: $amountText)
                            .textFieldStyle(.plain)
                            .font(.body.monospacedDigit())
                        Text(currency).font(.caption.weight(.semibold)).foregroundStyle(Theme.teal)
                    }
                }
                .frame(width: 150)

                VStack(alignment: .leading, spacing: 5) {
                    Text("類型").font(.caption).foregroundStyle(.secondary)
                    PillToggle(isCash: $isCash)
                }

                Spacer()

                Toggle(isOn: $customer) {
                    Text("我是該銀行客戶").font(.callout)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(.bottom, 6)
            }

            HStack(alignment: .bottom, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("地點").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $useNearby) {
                        Label("選擇地區", systemImage: "building.2").tag(false)
                        Label("我的附近", systemImage: "location.fill").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }

                if useNearby {
                    Field(title: "半徑") {
                        Picker("", selection: $radiusKm) {
                            Text("1 公里").tag(1.0)
                            Text("2 公里").tag(2.0)
                            Text("3 公里").tag(3.0)
                            Text("5 公里").tag(5.0)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .buttonStyle(.borderless)
                    }
                    .frame(width: 120)

                    VStack(alignment: .leading, spacing: 5) {
                        Text("排序").font(.caption).foregroundStyle(.secondary)
                        Picker("", selection: $sortByDistance) {
                            Text("總金額").tag(false)
                            Text("距離").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 140)
                        .onChange(of: sortByDistance) { _ in applyNearby() }
                    }
                } else {
                Field(title: "縣市") {
                    Picker("", selection: $city) {
                        Text("全台").tag("全台")
                        ForEach(areas) { a in Text(a.city).tag(a.city) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .buttonStyle(.borderless)
                    .onChange(of: city) { _ in district = "全部" }
                }
                .frame(width: 160)

                Field(title: "行政區") {
                    Picker("", selection: $district) {
                        ForEach(districts, id: \.self) { d in Text(d).tag(d) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .buttonStyle(.borderless)
                    .disabled(city == "全台")
                }
                .frame(width: 150)
                .opacity(city == "全台" ? 0.5 : 1)
                }

                Spacer()

                if loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(geo.working ? "\(status) \(geo.done)/\(geo.total)" : status)
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .transition(.opacity)
                }

                Button {
                    Task { await query() }
                } label: {
                    Label("查詢", systemImage: "magnifyingglass")
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(loading)
                .opacity(loading ? 0.6 : 1)
            }
        }
        .glass(radius: 22, padding: 18)
        .animation(.easeInOut(duration: 0.2), value: loading)
    }

    // 結果區
    @ViewBuilder
    var content: some View {
        if let msg = errorMessage {
            ScrollView {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(msg).textSelection(.enabled)
                    Spacer()
                }
                .glass()
            }
            .frame(maxHeight: .infinity)
        } else if let r = result {
            resultView(r)
        } else {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "sparkle.magnifyingglass")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(Theme.gradient)
                Text("選好條件後按「查詢」").font(.title3).foregroundStyle(.secondary)
                Text("大約需要 10–30 秒，會即時抓取各銀行最新牌告").font(.callout).foregroundStyle(.tertiary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    func resultView(_ r: FXResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(headline(r)).font(.headline)
                if let spread = r.spread {
                    Chip(text: "最便宜和最貴差 \(money(spread))")
                }
                Spacer()
                Label(r.generatedAt, systemImage: "clock")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)

            if r.area != nil {
                Picker("", selection: $showMap) {
                    Label("排名清單", systemImage: "list.number").tag(false)
                    Label("分行地圖", systemImage: "map").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)
            }

            if showMap && r.area != nil {
                BranchMapView(geo: geo, userLocation: nearbyCenter)
                    .transition(.opacity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(r.ranking) { row in
                            rankCard(row, r)
                        }
                        notes(r)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 2)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: showMap)
    }

    func headline(_ r: FXResult) -> String {
        let place = r.area ?? "全台"
        if r.withFee, let amt = r.amount {
            return "\(place)・換 \(Int(amt)) \(r.currency)・總花費由低到高"
        }
        return "\(place)・\(r.currency) \(r.rateTypeText)匯率由低到高"
    }

    func rankCard(_ row: RankRow, _ r: FXResult) -> some View {
        let isOpen = expanded.contains(row.bank)
        let hasBranches = !(row.branches ?? []).isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasBranches else { return }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    if isOpen { expanded.remove(row.bank) } else { expanded.insert(row.bank) }
                }
            } label: {
                HStack(spacing: 14) {
                    rankBadge(row.rank)
                        .saturation(row.isStale ? 0 : 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.bank).font(.system(size: 16, weight: .semibold))
                        HStack(spacing: 6) {
                            Text("匯率 \(rateText(row.rate))").font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if let count = row.branchCount {
                                Chip(text: nearbyCenter != nil ? "附近 \(count) 間" : "此區 \(count) 間", color: .secondary)
                            }
                            if nearbyCenter != nil, let first = row.branches?.first,
                               let d = nearbyDist[row.bank + "|" + first.name + "|" + first.address] {
                                Chip(text: "最近 " + Nearby.distanceText(d), color: Theme.teal)
                            }
                            if let tt = row.timeText {
                                Chip(text: tt, color: row.freshness == "fresh" ? Theme.teal : .secondary)
                            }
                            if !row.source.isEmpty {
                                Chip(text: "來源 \(row.source)", color: .orange)
                            }
                        }
                    }
                    Spacer()
                    if r.withFee {
                        Chip(text: row.fee == nil ? "手續費待確認" : "手續費 \(row.feeText ?? "")",
                             color: row.fee == nil ? .orange : Theme.teal)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(row.total.map(money) ?? "-")
                                .font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(row.rank == 1 ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(.primary))
                            if row.fee == nil {
                                Text("＋手續費").font(.caption2).foregroundStyle(.orange)
                            }
                        }
                        .frame(minWidth: 130, alignment: .trailing)
                    } else if let twd = row.twd {
                        Text(money(twd))
                            .font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
                            .frame(minWidth: 130, alignment: .trailing)
                    }
                    if hasBranches {
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isOpen ? 180 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen, let branches = row.branches {
                VStack(spacing: 8) {
                    ForEach(branches) { b in branchView(b, bank: row.bank) }
                }
                .padding(.top, 12)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .opacity(row.isStale ? 0.5 : 1)
        .glass(radius: 16, padding: 14)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(row.rank == 1 && !row.isStale ? Theme.teal.opacity(0.7) : .clear, lineWidth: 1.5)
        )
        .help(row.isStale ? "這是銀行最後一次掛牌的匯率（多為下午收盤價），不是最新報價" : "")
    }

    func rankBadge(_ rank: Int) -> some View {
        ZStack {
            if rank <= 3 {
                Circle().fill(Theme.gradient)
                    .shadow(color: Theme.teal.opacity(0.4), radius: 5, y: 2)
            } else {
                Circle().fill(.thinMaterial)
            }
            Text("\(rank)")
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundStyle(rank <= 3 ? Color.white : Color.secondary)
        }
        .frame(width: 32, height: 32)
    }

    func branchView(_ b: Branch, bank: String) -> some View {
        let ok = b.fxStatus == "confirmed"
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.seal.fill" : "phone.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(ok ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(b.name).font(.callout.weight(.semibold))
                    Text("☎ \(b.tel)").font(.callout.monospacedDigit()).textSelection(.enabled)
                    if b.locationGuessed { Chip(text: "位置推測", color: .secondary) }
                    if let d = nearbyDist[bank + "|" + b.name + "|" + b.address] {
                        Chip(text: Nearby.distanceText(d), color: Theme.teal)
                    }
                }
                Text(b.address).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text(b.fxText).font(.caption).foregroundStyle(ok ? Color.green : Color.orange)
            }
            Spacer()
        }
        .padding(10)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.leading, 46)
    }

    func notes(_ r: FXResult) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if !r.noBranch.isEmpty {
                Label("此區沒有分行：" + r.noBranch.joined(separator: "、"), systemImage: "mappin.slash")
            }
            if !r.noRate.isEmpty {
                Label("沒有\(r.rateTypeText)牌告：" + r.noRate.joined(separator: "、"), systemImage: "minus.circle")
            }
            ForEach(r.errors) { e in
                Label("\(e.bank)：\(e.message)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if r.withFee {
                Label("手續費為臨櫃用新台幣買現鈔；「手續費待確認」的銀行金額尚未含手續費，臨櫃前請先問清楚。", systemImage: "info.circle")
            }
            if r.area != nil {
                Label("橘色電話圖示：這間分行能不能換現鈔、有沒有你要的幣別，請先打電話確認。", systemImage: "phone")
            }
            if let n = r.staleCount, n > 0 {
                Label("灰色的 \(n) 家是銀行最後一次掛牌的匯率（多為下午收盤價），不是最新報價；跟標「最新」的銀行比較時要注意。「時間不明」代表銀行網頁沒有標出牌告時間。",
                      systemImage: "clock.arrow.circlepath")
            }
            Label("匯率僅供參考，實際以銀行臨櫃為準。", systemImage: "checkmark.shield")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(radius: 14, padding: 12)
    }

    // 底部列
    var footer: some View {
        HStack(spacing: 10) {
            Image(systemName: Paths.usesBundledPython ? "shippingbox" : "terminal").foregroundStyle(.secondary)
            Text(footerText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Button("選擇 fxrank.py…") { chooseScript() }
                .buttonStyle(GlassButtonStyle())
            if !customScriptPath.isEmpty && Paths.bundledScript != nil {
                Button("改用內建") {
                    customScriptPath = ""
                    errorMessage = nil
                    Task { await loadAreas() }
                }
                .buttonStyle(GlassButtonStyle())
            }
            Spacer()
            Button {
                openSettings()
            } label: {
                Label("編輯手續費設定", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(GlassButtonStyle())
        }
    }

    var footerText: String {
        let py = Paths.usesBundledPython ? "內建 Python" : "系統 Python"
        if customScriptPath.isEmpty && Paths.bundledScript != nil {
            return "使用內建 fxrank.py・\(py)"
        }
        return "\(scriptPath)・\(py)"
    }

    // MARK: - 動作

    func buildArgs(area: String? = nil) -> [String] {
        var args = [currency]
        let cleaned = amountText.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        if let v = Double(cleaned), v > 0 {
            args.append(cleaned)
        }
        if !isCash { args.append("--spot") }
        if customer { args.append("--customer") }
        if let area = area {
            args += ["--area", area]
        } else if city != "全台" {
            args += ["--area", district == "全部" ? city : city + district]
        }
        args.append("--json")
        return args
    }

    @MainActor
    func query() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            var nearbyArea: String?
            var here: CLLocation?
            if useNearby {
                status = "取得你的位置…"
                let loc = try await locator.current()
                here = loc
                status = "判斷附近的行政區…"
                let names = await Nearby.districts(around: loc.coordinate, km: radiusKm, known: areas)
                guard !names.isEmpty else {
                    throw RunError.message("附近 \(Int(radiusKm)) 公里內找不到有分行資料的行政區，請加大半徑或改用「選擇地區」。")
                }
                nearbyArea = names.joined(separator: ",")
            }
            var args = buildArgs(area: nearbyArea)
            status = "正在用內建瀏覽器讀取臺灣銀行…"
            let (csv, log) = await BotFetcher.fetch()
            if csv == nil {
                // 只有失敗時才留紀錄，放在 macOS 的 App 紀錄資料夾（~/Library/Logs/外幣匯率比價/）
                let dir = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/外幣匯率比價")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? log.write(to: dir.appendingPathComponent("bot_debug.txt"), atomically: true, encoding: .utf8)
            }
            if let csv = csv {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("bot_rates.csv")
                if (try? csv.write(to: file, atomically: true, encoding: .utf8)) != nil {
                    args += ["--bot-csv", file.path]
                }
            }
            status = "正在抓其他銀行的匯率…"
            let data = try await Runner.run(script: scriptPath, args: args)
            if let r = try? Runner.decoder().decode(FXResult.self, from: data) {
                expanded = []
                if let here = here {
                    // 我的附近：先把分行全部定位，再只留下半徑內的
                    status = "定位附近分行（第一次較慢）"
                    let pins = await geo.locateAll(r)
                    var dist: [String: Double] = [:]
                    for p in pins {
                        let d = here.distance(from: CLLocation(latitude: p.coordinate.latitude,
                                                               longitude: p.coordinate.longitude)) / 1000
                        dist[p.id] = d
                    }
                    nearbySource = r
                    nearbyPins = pins
                    nearbyDist = dist
                    nearbyCenter = here.coordinate
                    applyNearby()
                    return
                }
                nearbySource = nil
                nearbyPins = []
                nearbyDist = [:]
                nearbyCenter = nil
                withAnimation(.easeOut(duration: 0.25)) { result = r }
                if r.area != nil {
                    geo.locate(r, districtLevel: district != "全部")
                } else {
                    geo.cancel()
                    showMap = false
                }
            } else if let e = try? Runner.decoder().decode(ErrorBox.self, from: data) {
                result = nil
                errorMessage = e.error
            } else {
                result = nil
                errorMessage = "看不懂 fxrank.py 的回應，請確認 fxrank.py 是最新版。\n\n"
                    + (String(data: data, encoding: .utf8) ?? "")
            }
        } catch {
            result = nil
            errorMessage = error.localizedDescription
        }
    }

    /// 依半徑篩選、依總金額或距離排序，並重新編排名次
    @MainActor
    func applyNearby() {
        guard let r = nearbySource else { return }
        let km = radiusKm
        func id(_ bank: String, _ b: Branch) -> String { bank + "|" + b.name + "|" + b.address }
        var kept: [(RankRow, [Branch], Double)] = []
        var none: [String] = r.noBranch
        for row in r.ranking {
            let near = (row.branches ?? [])
                .compactMap { b -> (Branch, Double)? in
                    guard let d = nearbyDist[id(row.bank, b)], d <= km else { return nil }
                    return (b, d)
                }
                .sorted { $0.1 < $1.1 }
            if near.isEmpty { none.append(row.bank); continue }
            kept.append((row, near.map { $0.0 }, near[0].1))
        }
        if sortByDistance { kept.sort { $0.2 < $1.2 } }
        var rows: [RankRow] = []
        var newRank: [String: Int] = [:]
        for (i, item) in kept.enumerated() {
            let (row, branches, _) = item
            newRank[row.bank] = i + 1
            rows.append(RankRow(rank: i + 1, bank: row.bank, rate: row.rate, source: row.source,
                                twd: row.twd, fee: row.fee, feeText: row.feeText, feeSure: row.feeSure,
                                total: row.total, branchCount: branches.count, branches: branches,
                                rateTime: row.rateTime, freshness: row.freshness, timeText: row.timeText))
        }
        let totals = rows.compactMap { $0.fee != nil ? $0.total : nil }
        let filtered = FXResult(currency: r.currency, rateTypeText: r.rateTypeText, amount: r.amount,
                                withFee: r.withFee, area: "你附近 \(Int(km)) 公里",
                                generatedAt: r.generatedAt, ranking: rows, totalBanksRanked: rows.count,
                                spread: totals.count >= 2 ? totals.max()! - totals.min()! : nil,
                                staleCount: rows.filter { $0.isStale }.count,
                                noBranch: none, noRate: r.noRate, errors: r.errors)
        let pins = nearbyPins.compactMap { p -> BranchPin? in
            guard let rank = newRank[p.bank], let d = nearbyDist[p.id], d <= km else { return nil }
            return BranchPin(bank: p.bank, rank: rank, isStale: p.isStale, totalText: p.totalText,
                             branch: p.branch, coordinate: p.coordinate)
        }
        geo.replacePins(pins)
        withAnimation(.easeOut(duration: 0.25)) { result = filtered }
    }

    @MainActor
    func loadAreas() async {
        do {
            let data = try await Runner.run(script: scriptPath, args: ["--list-areas"])
            areas = try Runner.decoder().decode([AreaCity].self, from: data)
        } catch {
            errorMessage = "讀不到縣市清單：\(error.localizedDescription)"
        }
    }

    func chooseScript() {
        let panel = NSOpenPanel()
        panel.title = "選擇 fxrank.py"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            customScriptPath = url.path
            errorMessage = nil
            Task { await loadAreas() }
        }
    }

    func openSettings() {
        let url = Paths.settingsFile
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "還沒有手續費設定檔。先按一次「查詢」，程式會自動建立。"
            return
        }
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([url], withApplicationAt: textEdit,
                                configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }
}
