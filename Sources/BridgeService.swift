import Foundation
import UIKit
import BandFaceKit

/// Міст для застосунків на браслеті: тримає сесію, приймає запити й віддає дані з інтернету.
/// Протокол і розбір джерел — у BandFaceKit (PhoneBridge, BridgeSources).
@MainActor
final class BridgeService: ObservableObject {
    static let shared = BridgeService()

    struct Entry: Identifiable {
        let id = UUID()
        let time = Date()
        let text: String
        let isError: Bool
    }

    @Published var enabled = UserDefaults.standard.bool(forKey: "bridgeOn") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "bridgeOn")
            if enabled { start() } else { status = "Вимкнено" }
        }
    }
    @Published private(set) var status = "Вимкнено"
    @Published private(set) var online = false
    @Published private(set) var entries: [Entry] = []
    /// Сайти, до яких застосунки можуть звертатися через get:"url"
    @Published var allowedHosts = UserDefaults.standard.stringArray(forKey: "bridgeHosts") ?? [] {
        didSet { UserDefaults.standard.set(allowedHosts, forKey: "bridgeHosts") }
    }
    /// Сайти, які застосунки просили, але дозволу ще немає
    @Published private(set) var askedHosts: [String] = []

    private weak var ble: BLEManager?
    private var loop: Task<Void, Never>?
    private var holds = 0
    private var sessionActive = false
    private var session: BandSession?
    private var otherApp = false
    private var cache: [URL: (at: Date, data: Data)] = [:]

    func attach(_ ble: BLEManager) {
        self.ble = ble
        if enabled { start() }
    }

    // MARK: - Поступитися іншій операції (встановлення, список циферблатів)

    func hold() async {
        holds += 1
        while sessionActive { try? await Task.sleep(nanoseconds: 100_000_000) }
    }

    func release() { holds -= 1 }

    // MARK: - Сесія

    private func start() {
        guard loop == nil, ble != nil else { return }
        loop = Task { [weak self] in
            await self?.run()
            self?.loop = nil
            // Перемикач могли ввімкнути знову, поки цикл завершувався
            if self?.enabled == true { self?.start() }
        }
    }

    private func run() async {
        var failures = 0
        while enabled, let ble {
            guard let key = Hex.decode(KeychainStore.load(account: "authKey") ?? ""), key.count == 16 else {
                status = "Немає ключа браслета"
                await pause(3); continue
            }
            guard ble.connectedID != nil, ble.servicesReady else {
                status = "Чекаю на браслет…"
                if ble.connectedID == nil, !ble.isConnecting { ble.reconnectLast() }
                await pause(1); continue
            }
            guard holds == 0 else { await pause(0.3); continue }

            sessionActive = true
            status = "Підключаюся…"
            otherApp = false
            var failure: Error?
            do {
                try await FaceInstaller(ble: ble).runBridge(
                    authKey: key,
                    onCommand: { command in
                        guard let event = BridgeEvent(command) else { return }
                        Task { @MainActor in BridgeService.shared.handle(event) }
                    },
                    onOtherApp: { Task { @MainActor in BridgeService.shared.otherApp = true } }
                ) { session in
                    self.session = session
                    self.online = true
                    self.status = "Працює"
                    failures = 0
                    try await self.stay(session)
                }
            } catch { failure = error }
            session = nil
            online = false
            sessionActive = false

            if let failure, enabled {
                failures += 1
                // Браслет міг перейти до Mi Fitness: не смикаємо його щосекунди
                let wait = min(5 * failures, 60)
                status = "\(failure.localizedDescription). Повтор за \(wait) с"
                await pause(Double(wait))
            }
        }
        status = "Вимкнено"
    }

    /// Тримає сесію. Час від часу питає заряд: якщо браслет мовчить, сесія вже не наша.
    private func stay(_ session: BandSession) async throws {
        var lastPing = Date()
        while enabled, holds == 0 {
            guard await session.state == .authenticated else { throw BandError.disconnected }
            let interval: TimeInterval = otherApp ? 20 : 120
            if Date().timeIntervalSince(lastPing) > interval {
                _ = try await session.command(Command.batteryRequest(), timeout: .seconds(6))
                lastPing = Date()
            }
            await pause(0.5)
        }
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: - Запити

    private func handle(_ event: BridgeEvent) {
        guard let session else { return }
        // У фоні iOS дає на відповідь кілька секунд; просимо не зупиняти, поки не відповімо
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        Task { @MainActor in
            defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
            do {
                switch event {
                case .hello(let peer):
                    try await session.send(Command.bridgeStatus(peer, connected: true))
                    note("\(peer.package): на зв'язку")
                case .message(let peer, let content):
                    for part in await answer(peer, content) {
                        try await session.send(Command.bridgeMessage(peer, content: part))
                    }
                }
            } catch {
                note("Відповідь не надіслано: \(error.localizedDescription)", error: true)
            }
        }
    }

    private func answer(_ peer: BridgePeer, _ content: [UInt8]) async -> [[UInt8]] {
        let (id, parsed) = BridgeRequest.parse(content)
        do {
            let request = try parsed.get()
            let json = try await fulfil(request.action, package: peer.package)
            note("\(peer.package): \(Self.title(request.action))")
            return BridgeReply.success(id: id, json: json)
        } catch {
            let text = (error as? BridgeError)?.text ?? error.localizedDescription
            note("\(peer.package): \(text)", error: true)
            return BridgeReply.failure(id: id, text)
        }
    }

    func fulfil(_ action: BridgeRequest.Action, package: String) async throws -> String {
        let defaults = UserDefaults.standard
        switch action {
        case .light(let region, let group):
            guard let region = region ?? defaults.string(forKey: "bridgeLightRegion"),
                  let group = group ?? defaults.string(forKey: "bridgeLightGroup"), !group.isEmpty
            else { throw BridgeError("вибери регіон і чергу в BandFace") }
            return try OutageSource.json(try await lightData(region: region), region: region, group: group)
        case .alert(let region):
            guard let region = region ?? defaults.string(forKey: "bridgeAlertRegion"), !region.isEmpty
            else { throw BridgeError("вибери область тривог у BandFace") }
            return try AlertSource.json(try await fetch(AlertSource.url, fresh: 10), region: region)
        case .url(let url, let pick, let regex):
            try checkHost(url)
            let data = try await fetch(url, fresh: 15, hosts: Set(allowedHosts))
            return try BridgeExtract.json(from: data, pick: pick, regex: regex)
        case .put(let key, let json):
            try save(json, key: key, package: package)
            return "true"
        }
    }

    func lightData(region: String) async throws -> Data {
        try await fetch(try OutageSource.url(region: region), fresh: 300)
    }

    private static func title(_ action: BridgeRequest.Action) -> String {
        switch action {
        case .light: return "графік світла"
        case .alert: return "тривога"
        case .url(let url, _, _): return url.host ?? "сайт"
        case .put(let key, _): return "зберіг «\(key)»"
        }
    }

    private func note(_ text: String, error: Bool = false) {
        entries.insert(Entry(text: text, isError: error), at: 0)
        if entries.count > 30 { entries.removeLast(entries.count - 30) }
    }

    // MARK: - Мережа

    private func checkHost(_ url: URL) throws {
        let host = url.host?.lowercased() ?? ""
        guard !allowedHosts.contains(host) else { return }
        if !askedHosts.contains(host) { askedHosts.append(host) }
        throw BridgeError("дозволь \(host) у BandFace")
    }

    func allow(_ host: String) {
        askedHosts.removeAll { $0 == host }
        if !allowedHosts.contains(host) { allowedHosts.append(host) }
    }

    /// `hosts` — куди дозволено переспрямування; nil — без обмежень (вбудовані джерела).
    private func fetch(_ url: URL, fresh: TimeInterval, hosts: Set<String>? = nil) async throws -> Data {
        if let hit = cache[url], Date().timeIntervalSince(hit.at) < fresh { return hit.data }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("BandFace", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request, delegate: RedirectGuard(hosts: hosts))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw BridgeError("\(url.host ?? "сайт") відповів \(code)") }
        guard data.count <= 2_000_000 else { throw BridgeError("сторінка завелика") }
        cache = cache.filter { Date().timeIntervalSince($0.value.at) < 600 }
        cache[url] = (Date(), data)
        return data
    }

    // MARK: - Дані від браслета

    /// Documents/Bridge/<пакет>.json — видно в застосунку «Файли».
    private func save(_ json: String, key: String, package: String) throws {
        guard json.utf8.count <= 64_000 else { throw BridgeError("забагато даних") }
        let name = String(package.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" ? $0 : "_" }.prefix(100))
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Bridge")
        let file = dir.appendingPathComponent("\(name).json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var all = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        all[key] = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        guard all.count <= 200 else { throw BridgeError("забагато записів") }
        try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
    }
}

/// Не дає дозволеному сайту переспрямувати запит на недозволений.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    private let hosts: Set<String>?
    init(hosts: Set<String>?) { self.hosts = hosts }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let ok = request.url?.scheme == "https" && (hosts?.contains(request.url?.host?.lowercased() ?? "") ?? true)
        completionHandler(ok ? request : nil)
    }
}
