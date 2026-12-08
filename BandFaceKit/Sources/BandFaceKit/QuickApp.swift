// SPDX-License-Identifier: MIT
//
// Встановлення сторонніх застосунків Vela (.rpk) на браслет.
//
// Порядок (за схемою protobuf «ThirdpartyApp», wear_thirdparty_app.proto):
//   20/1  PREPARE_INSTALL_APP: 22.2 = { 1: пакет, 2: versionCode, 3: розмір }
//         відповідь 20/1: 22.3 = { 1: PrepareStatus (0 — готовий), 2: розмір шматка }
//   22/0  запит на завантаження, тип даних 64 (0x40); далі файл каналом 2, як циферблат
//   20/2  REPORT_INSTALL_RESULT від браслета: 22.4.1 = код (0 — встановлено, 1 — помилка, 2 — не пройшла перевірка)

import Foundation
#if canImport(Compression)
import Compression
#endif

public extension Command.Kind {
    static let thirdpartyApp: UInt64 = 20
}

public extension Command {
    /// Тип даних «сторонній застосунок» для запиту 22/0 і заголовка потоку файлу.
    static let uploadTypeApp: UInt64 = 64

    /// 20/1 — підготувати встановлення застосунку.
    static func appInstallRequest(package: String, versionCode: UInt64, size: Int) -> [UInt8] {
        build(Kind.thirdpartyApp, 1) { w in
            w.message(22) { t in
                t.message(2) { m in
                    m.string(1, package)
                    m.varint(2, versionCode)
                    m.varint(3, UInt64(size))
                }
            }
        }
    }

    /// 20/0 — список встановлених застосунків.
    static func appListRequest() -> [UInt8] { build(Kind.thirdpartyApp, 0) }

    /// 20/3 — видалити застосунок: 22.5 = { 1: пакет, 2: відбиток }.
    static func appRemoveRequest(package: String, fingerprint: [UInt8]) -> [UInt8] {
        build(Kind.thirdpartyApp, 3) { w in
            w.message(22) { t in
                t.message(5) { m in
                    m.string(1, package)
                    m.bytes(2, fingerprint)
                }
            }
        }
    }
}

/// Застосунок на браслеті (AppItem: 1 пакет, 2 відбиток, 3 версія, 4 чи можна видалити, 5 назва).
public struct BandApp: Sendable, Equatable, Identifiable {
    public let packageName: String
    public let fingerprint: [UInt8]
    public let versionCode: UInt64
    public let canRemove: Bool
    public let name: String

    public var id: String { packageName }

    init?(message m: ProtoMessage) {
        guard let pkg = m.string(1), !pkg.isEmpty else { return nil }
        packageName = pkg
        fingerprint = m.bytes(2) ?? []
        versionCode = m.varint(3) ?? 0
        canRemove = m.bool(4) ?? true
        let n = m.string(5) ?? ""
        name = n.isEmpty ? pkg : n
    }

    /// Відповідь 20/0: 22.1 = { repeated 1: AppItem }.
    static func list(from command: Command) -> [BandApp] {
        command.root.message(at: [22, 1])?.messages(1).compactMap(BandApp.init(message:)) ?? []
    }
}

/// Файл .rpk: zip з manifest.json, звідки береться назва пакета.
public struct QuickAppFile: Sendable, Equatable {
    public let data: [UInt8]
    public let packageName: String
    public let versionCode: UInt64

    public var size: Int { data.count }
    public var md5: [UInt8] { BandCrypto.md5(data) }

    /// `fileName` — запасний спосіб дізнатися пакет: aiot-toolkit називає файл «пакет.debug.1.0.0.rpk».
    public init(data: [UInt8], fileName: String? = nil) throws {
        guard data.count > 4, data[0] == 0x50, data[1] == 0x4B else {
            throw BandError.invalidFaceFile("це не .rpk (не zip-архів)")
        }
        self.data = data
        var package: String?
        var version: UInt64 = 1
        if let json = Zip.read(data, name: "manifest.json"),
           let obj = try? JSONSerialization.jsonObject(with: Data(json)) as? [String: Any] {
            package = obj["package"] as? String
            if let v = obj["versionCode"] as? Int, v > 0 { version = UInt64(v) }
        }
        if package == nil, let fileName {
            let base = (fileName as NSString).deletingPathExtension
            if let r = base.range(of: ".debug.") ?? base.range(of: ".release.") {
                package = String(base[..<r.lowerBound])
            }
        }
        guard let package, !package.isEmpty else {
            throw BandError.invalidFaceFile("у .rpk не знайдено назву пакета")
        }
        packageName = package
        versionCode = version
    }
}

/// Мінімальне читання zip: знайти файл за назвою в центральному каталозі і розпакувати.
enum Zip {
    static func read(_ z: [UInt8], name: String) -> [UInt8]? {
        func le16(_ o: Int) -> Int { Int(z[o]) | Int(z[o + 1]) << 8 }
        func le32(_ o: Int) -> Int { le16(o) | le16(o + 2) << 16 }
        // кінець центрального каталогу
        guard z.count >= 22 else { return nil }
        var eocd = -1
        var i = z.count - 22
        while i >= max(0, z.count - 22 - 0xFFFF) {
            if z[i] == 0x50, z[i + 1] == 0x4B, z[i + 2] == 0x05, z[i + 3] == 0x06 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return nil }
        let count = le16(eocd + 10)
        var p = le32(eocd + 16)
        for _ in 0..<count {
            guard p + 46 <= z.count, le32(p) == 0x0201_4B50 else { return nil }
            let method = le16(p + 10)
            let csize = le32(p + 20), usize = le32(p + 24)
            let nlen = le16(p + 28), elen = le16(p + 30), clen = le16(p + 32)
            let local = le32(p + 42)
            guard p + 46 + nlen <= z.count else { return nil }
            let fname = String(decoding: z[(p + 46)..<(p + 46 + nlen)], as: UTF8.self)
            p += 46 + nlen + elen + clen
            guard fname == name else { continue }
            guard local + 30 <= z.count else { return nil }
            let start = local + 30 + le16(local + 26) + le16(local + 28)
            guard start + csize <= z.count else { return nil }
            let body = Array(z[start..<(start + csize)])
            switch method {
            case 0: return body
            case 8: return inflate(body, size: usize)
            default: return nil
            }
        }
        return nil
    }

    static func inflate(_ data: [UInt8], size: Int) -> [UInt8]? {
        #if canImport(Compression)
        // COMPRESSION_ZLIB в Apple — «сирий» deflate, саме те, що в zip
        var out = [UInt8](repeating: 0, count: max(size, 1))
        let n = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                          src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        return n == size ? out : nil
        #else
        return nil
        #endif
    }
}

extension BandSession {
    func installedApps(timeout: Duration = .seconds(8)) async throws -> [BandApp] {
        BandApp.list(from: try await command(Command.appListRequest(), timeout: timeout))
    }
}

public enum AppInstallPhase: Sendable, Equatable {
    case connecting
    case authenticating
    case requestingInstall
    case uploading(sent: Int, total: Int)
    case waitingResult
    case done
}

/// Повний сценарій: сесія → автентифікація → 20/1 → 22/0 → файл → 20/2 → закриття.
public struct QuickAppInstaller: Sendable {
    public var phoneModel = "iPhone"
    public var region = "UK"
    public var phoneInfo: [UInt8]?
    public var commandsAfterAuth: [[UInt8]] = []
    public var pauseAfterAuth: Duration = .milliseconds(500)
    /// Скільки чекати відповідь на 20/1. Браслет без підтримки застосунків мовчить.
    public var prepareTimeout: Duration = .seconds(8)
    /// Скільки чекати результат 20/2 після передачі файлу (браслет перевіряє підпис і розпаковує).
    public var resultTimeout: Duration = .seconds(30)

    public init() {}

    public func install(
        _ app: QuickAppFile,
        authKey: [UInt8],
        session: BandSession,
        onPhase: (@Sendable (AppInstallPhase) -> Void)? = nil
    ) async throws {
        onPhase?(.connecting)
        try await session.open()
        do {
            onPhase?(.authenticating)
            try await session.authenticate(authKey: authKey, phoneModel: phoneModel, region: region, phoneInfo: phoneInfo)
            for body in commandsAfterAuth {
                _ = try? await session.command(body, timeout: .seconds(3))
            }
            try await Task.sleep(for: pauseAfterAuth)
            _ = try? await session.command(Command.deviceInfoRequest())
            _ = try? await session.command(Command.batteryRequest())

            onPhase?(.requestingInstall)
            let prepare = try await session.command(
                Command.appInstallRequest(package: app.packageName, versionCode: app.versionCode, size: app.size),
                timeout: prepareTimeout
            )
            let status = prepare.root.varint(at: [22, 3, 1]) ?? 0
            guard status == 0 else { throw BandError.installRejected(status: status) }

            let md5 = app.md5
            let response = UploadResponse(command: try await session.command(
                Command.uploadRequest(type: Command.uploadTypeApp, md5: md5, size: app.size)))
            guard response.status == 0 else { throw BandError.uploadRejected(status: response.status) }
            var chunk = response.chunkSize
            if let hint = prepare.root.varint(at: [22, 3, 2]), hint > 4, response.chunkSize <= 4 { chunk = Int(hint) }
            guard chunk > 4 else { throw BandError.malformedResponse("chunk size \(chunk)") }

            let parts = FileTransfer.parts(file: app.data, md5: md5, resumePosition: response.resumePosition,
                                           chunkSize: chunk, dataType: UInt8(Command.uploadTypeApp))
            onPhase?(.uploading(sent: 0, total: parts.count))
            try await session.sendFileParts(parts) { sent, total in
                onPhase?(.uploading(sent: sent, total: total))
            }

            onPhase?(.waitingResult)
            if await session.waitFor(Command.Kind.thirdpartyApp, 2, timeout: resultTimeout),
               let result = await session.lastUnsolicited["\(Command.Kind.thirdpartyApp)/2"] {
                let code = result.root.varint(at: [22, 4, 1]) ?? 0
                guard code == 0 else { throw BandError.installAborted(status: code) }
            }
            // Без 20/2 вважаємо, що встановлено: файл браслет підтвердив повністю
            await session.close()
            onPhase?(.done)
        } catch {
            await session.close()
            throw error
        }
    }
}

extension QuickAppInstaller {
    /// Відкрити сесію, автентифікуватися, виконати дію і завжди закрити сесію.
    private func withSession<T>(authKey: [UInt8], session: BandSession,
                                _ body: () async throws -> T) async throws -> T {
        try await session.open()
        do {
            try await session.authenticate(authKey: authKey, phoneModel: phoneModel, region: region, phoneInfo: phoneInfo)
            for cmd in commandsAfterAuth {
                _ = try? await session.command(cmd, timeout: .seconds(3))
            }
            try await Task.sleep(for: pauseAfterAuth)
            let result = try await body()
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    /// Сторонні застосунки, встановлені на браслеті (20/0).
    public func listApps(authKey: [UInt8], session: BandSession) async throws -> [BandApp] {
        try await withSession(authKey: authKey, session: session) {
            try await session.installedApps(timeout: prepareTimeout)
        }
    }

    /// Видаляє застосунок (20/3) і повертає оновлений список.
    /// Браслет на видалення може не відповідати, тож результат перевіряємо повторним списком.
    public func removeApp(_ app: BandApp, authKey: [UInt8], session: BandSession) async throws -> [BandApp] {
        try await withSession(authKey: authKey, session: session) {
            _ = try? await session.command(
                Command.appRemoveRequest(package: app.packageName, fingerprint: app.fingerprint),
                timeout: .seconds(3))
            try await Task.sleep(for: .milliseconds(700))
            return try await session.installedApps(timeout: prepareTimeout)
        }
    }
}
