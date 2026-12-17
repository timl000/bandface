// SPDX-License-Identifier: MIT
//
// Міст «застосунок на браслеті ↔ телефон» (@system.interconnect у Vela).
//
//   20/6  браслет питає, чи є застосунок на телефоні: 22.5 = { 1: пакет, 2: відбиток }
//   20/7  відповідь телефону: 22.8 = { 1: { пакет, відбиток }, 2: стан (1 — підключено) }
//   20/9  повідомлення від браслета: 22.9 = { 1: { пакет, відбиток }, 2: вміст }
//   20/8  повідомлення від телефону: те саме поле 22.9
//
// Вміст — JSON. Запит:     {"id":1,"get":"light"} | {"id":2,"get":"url","url":"https://…","pick":"a.0.b"}
//                          {"id":3,"put":"назва","value":…}
//           Відповідь:     {"id":1,"ok":1,"data":…} | {"id":1,"ok":0,"err":"…"}
//           Довга відповідь ріжеться: {"id":1,"i":0,"n":3,"d":"шматок JSON-тексту відповіді"}

import Foundation

/// Застосунок на браслеті, з яким іде розмова. Відбиток повертаємо той, що назвав сам браслет.
public struct BridgePeer: Sendable, Equatable {
    public let package: String
    public let fingerprint: [UInt8]

    init?(_ m: ProtoMessage?) {
        guard let m, let p = m.string(1), !p.isEmpty else { return nil }
        package = p
        fingerprint = m.bytes(2) ?? []
    }
}

public enum BridgeEvent: Sendable, Equatable {
    /// Застосунок відкрив з'єднання і питає, чи є телефон
    case hello(BridgePeer)
    case message(BridgePeer, [UInt8])

    public init?(_ command: Command) {
        guard command.type == Command.Kind.thirdpartyApp else { return nil }
        switch command.subtype {
        case 6:
            guard let peer = BridgePeer(command.root.message(at: [22, 5])) else { return nil }
            self = .hello(peer)
        case 9:
            guard let m = command.root.message(at: [22, 9]), let peer = BridgePeer(m.message(1)) else { return nil }
            self = .message(peer, m.bytes(2) ?? [])
        default:
            return nil
        }
    }
}

public extension Command {
    /// 20/7 — стан застосунку на телефоні.
    static func bridgeStatus(_ peer: BridgePeer, connected: Bool) -> [UInt8] {
        build(Kind.thirdpartyApp, 7) { w in
            w.message(22) { t in
                t.message(8) { s in
                    s.message(1) { $0.string(1, peer.package); $0.bytes(2, peer.fingerprint) }
                    s.varint(2, connected ? 1 : 2)
                }
            }
        }
    }

    /// 20/8 — повідомлення застосунку на браслеті.
    static func bridgeMessage(_ peer: BridgePeer, content: [UInt8]) -> [UInt8] {
        build(Kind.thirdpartyApp, 8) { w in
            w.message(22) { t in
                t.message(9) { m in
                    m.message(1) { $0.string(1, peer.package); $0.bytes(2, peer.fingerprint) }
                    m.bytes(2, content)
                }
            }
        }
    }
}

public struct BridgeError: Error, Equatable, Sendable {
    public let text: String
    public init(_ text: String) { self.text = text }
}

public struct BridgeRequest: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case light(region: String?, group: String?)
        case alert(region: String?)
        /// `pick` — шлях у JSON («a.0.b»), `regex` — усі збіги в тексті сторінки (перша група або весь збіг)
        case url(URL, pick: String?, regex: String?)
        /// Дані від браслета; `json` — значення як JSON-текст
        case put(key: String, json: String)
    }

    public let id: Int
    public let action: Action

    /// Номер запиту відомий навіть тоді, коли решта запиту помилкова, — щоб відповісти помилкою.
    public static func parse(_ content: [UInt8]) -> (id: Int, result: Result<BridgeRequest, BridgeError>) {
        guard let o = object(content) else { return (0, .failure(BridgeError("запит не є JSON"))) }
        let id = (o["id"] as? NSNumber)?.intValue ?? 0
        func fail(_ s: String) -> (Int, Result<BridgeRequest, BridgeError>) { (id, .failure(BridgeError(s))) }
        func done(_ a: Action) -> (Int, Result<BridgeRequest, BridgeError>) { (id, .success(BridgeRequest(id: id, action: a))) }

        if let key = o["put"] as? String {
            guard !key.isEmpty, key.count <= 64 else { return fail("погана назва для put") }
            return done(.put(key: key, json: BridgeReply.text(o["value"] ?? NSNull())))
        }
        switch o["get"] as? String {
        case "light": return done(.light(region: o["region"] as? String, group: o["group"] as? String))
        case "alert": return done(.alert(region: o["region"] as? String))
        case "url":
            guard let s = o["url"] as? String, let u = URL(string: s), u.scheme?.lowercased() == "https", u.host != nil
            else { return fail("потрібна адреса https://") }
            return done(.url(u, pick: o["pick"] as? String, regex: o["re"] as? String))
        case let other?: return fail("невідоме джерело: \(other)")
        case nil: return fail("немає get або put")
        }
    }

    /// Прошивка може загорнути об'єкт у {"data": …} або передати його рядком — розгортаємо.
    private static func object(_ content: [UInt8]) -> [String: Any]? {
        var value = try? JSONSerialization.jsonObject(with: Data(content), options: [.fragmentsAllowed])
        for _ in 0..<4 {
            if let s = value as? String {
                value = try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed])
            } else if let o = value as? [String: Any] {
                if o["get"] == nil, o["put"] == nil, let inner = o["data"] { value = inner } else { return o }
            } else {
                return nil
            }
        }
        return value as? [String: Any]
    }
}

public enum BridgeReply {
    /// Скільки байтів JSON-тексту вміщати в одне повідомлення.
    public static let chunkBytes = 900
    /// Більше браслету не віддаємо: у застосунків там мало пам'яті.
    public static let maxBytes = 24_000

    /// JSON-текст будь-якого значення, зокрема рядка чи числа.
    public static func text(_ value: Any) -> String {
        let wrapped = JSONSerialization.isValidJSONObject([value]) ? [value] : [NSNull()]
        guard let d = try? JSONSerialization.data(withJSONObject: wrapped, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "null" }
        return String(String(decoding: d, as: UTF8.self).dropFirst().dropLast())
    }

    public static func success(id: Int, json: String) -> [[UInt8]] {
        let body = "{\"id\":\(id),\"ok\":1,\"data\":\(json)}"
        guard body.utf8.count <= maxBytes else {
            return failure(id: id, "завелика відповідь (\(body.utf8.count / 1024) КБ), звузь через pick або re")
        }
        return messages(id: id, body: body)
    }

    public static func failure(id: Int, _ error: String) -> [[UInt8]] {
        messages(id: id, body: "{\"id\":\(id),\"ok\":0,\"err\":\(text(String(error.prefix(200))))}")
    }

    static func messages(id: Int, body: String) -> [[UInt8]] {
        guard body.utf8.count > chunkBytes else { return [Array(body.utf8)] }
        // Ріжемо між символами, щоб кожен шматок лишався коректним UTF-8
        var parts: [String] = []
        var current = "", size = 0
        for ch in body {
            let n = ch.utf8.count
            if size + n > chunkBytes { parts.append(current); current = ""; size = 0 }
            current.append(ch); size += n
        }
        if !current.isEmpty { parts.append(current) }
        return parts.enumerated().map { i, p in
            Array("{\"id\":\(id),\"i\":\(i),\"n\":\(parts.count),\"d\":\(text(p))}".utf8)
        }
    }
}

/// Власні «парсери» застосунків: дістати потрібне з відповіді сайту.
public enum BridgeExtract {
    public static func json(from data: Data, pick: String?, regex: String?) throws -> String {
        if let regex {
            guard let re = try? NSRegularExpression(pattern: regex, options: [.dotMatchesLineSeparators]) else {
                throw BridgeError("помилка у виразі re")
            }
            let s = String(decoding: data, as: UTF8.self)
            let found = re.matches(in: s, range: NSRange(s.startIndex..., in: s)).prefix(100).compactMap { m -> String? in
                Range(m.range(at: m.numberOfRanges > 1 ? 1 : 0), in: s).map { String(s[$0]) }
            }
            return BridgeReply.text(found)
        }
        guard var value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            if pick != nil { throw BridgeError("сайт віддав не JSON") }
            return BridgeReply.text(String(decoding: data, as: UTF8.self))
        }
        for key in (pick ?? "").split(separator: ".").map(String.init) {
            if let o = value as? [String: Any], let v = o[key] {
                value = v
            } else if let a = value as? [Any], let i = Int(key), a.indices.contains(i) {
                value = a[i]
            } else {
                throw BridgeError("немає «\(key)» у відповіді")
            }
        }
        return BridgeReply.text(value)
    }
}
