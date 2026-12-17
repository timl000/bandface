// SPDX-License-Identifier: MIT
//
// Готові джерела моста: графік відключень світла і повітряні тривоги.

import Foundation

enum KyivTime {
    static let zone = TimeZone(identifier: "Europe/Kyiv") ?? TimeZone(identifier: "Europe/Kiev")!
    static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = format
        return f
    }
}

/// Графік відключень з відкритого репозиторію outage-data-ua (дані обленерго).
public enum OutageSource {
    public static let regions: [(id: String, name: String)] = [
        ("kyiv", "Київ"), ("kyiv-region", "Київська область"), ("odesa", "Одеська область"),
        ("dnipro", "Дніпропетровська область"), ("poltava", "Полтавська область"),
    ]

    public static func url(region: String) throws -> URL {
        guard regions.contains(where: { $0.id == region }) else { throw BridgeError("немає графіка для «\(region)»") }
        return URL(string: "https://raw.githubusercontent.com/Baskerville42/outage-data-ua/main/data/\(region).json")!
    }

    private static func root(_ data: Data) throws -> (o: [String: Any], days: [String: [String: [String: String]]]) {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fact = o["fact"] as? [String: Any],
              let days = fact["data"] as? [String: [String: [String: String]]]
        else { throw BridgeError("джерело графіка змінило формат") }
        return (o, days)
    }

    /// Черги, для яких є графік: «1.1», «1.2», «2.1»…
    public static func groups(_ data: Data) throws -> [String] {
        let all = Set(try root(data).days.values.flatMap { $0.keys })
        return all.map { $0.replacingOccurrences(of: "GPV", with: "") }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
    }

    /// Стан пів годин: 0 — світло є, 1 — немає, 2 — можливо немає.
    static func halves(_ code: String?) -> (Int, Int) {
        switch code {
        case "yes": return (0, 0)
        case "no": return (1, 1)
        case "first": return (1, 0)
        case "second": return (0, 1)
        case "mfirst": return (2, 0)
        case "msecond": return (0, 2)
        default: return (2, 2) // «maybe», нове або відсутнє значення: не обіцяємо, що світло є
        }
    }

    /// [[початок, кінець, стан]] у хвилинах від півночі, лише відключення.
    static func spans(_ hours: [String: String]) -> [[Int]] {
        let slots = (1...24).flatMap { h -> [Int] in let p = halves(hours["\(h)"]); return [p.0, p.1] }
        var out: [[Int]] = []
        for (i, kind) in slots.enumerated() where kind != 0 {
            if let last = out.last, last[1] == i * 30, last[2] == kind { out[out.count - 1][1] = (i + 1) * 30 }
            else { out.append([i * 30, (i + 1) * 30, kind]) }
        }
        return out
    }

    /// {"region","group","upd","note","days":[{"d":"2026-12-17","off":[[60,270,1]…]}]} — лише сьогодні й далі.
    public static func json(_ data: Data, region: String, group: String, now: Date = Date()) throws -> String {
        let (o, days) = try root(data)
        let key = "GPV" + group
        guard days.values.contains(where: { $0[key] != nil }) else { throw BridgeError("немає черги \(group)") }
        let day = KyivTime.formatter("yyyy-MM-dd")
        let today = day.string(from: now)
        let list = days.compactMap { stamp, groups -> (String, [[Int]])? in
            guard let t = TimeInterval(stamp), let hours = groups[key] else { return nil }
            let d = day.string(from: Date(timeIntervalSince1970: t))
            return d >= today ? (d, spans(hours)) : nil
        }.sorted { $0.0 < $1.0 }
        var out: [String: Any] = [
            "region": regions.first { $0.id == region }?.name ?? region,
            "group": group,
            "upd": (o["fact"] as? [String: Any])?["update"] as? String ?? "",
            "days": list.map { ["d": $0.0, "off": $0.1] as [String: Any] },
        ]
        if let note = (o["attention"] as? [String: Any])?["text"] as? String {
            out["note"] = String(note.replacingOccurrences(of: "\u{200B}", with: "").prefix(220))
        }
        return BridgeReply.text(out)
    }
}

/// Тривоги по областях: ubilling.net.ua/aerialalerts (без ключа).
public enum AlertSource {
    public static let url = URL(string: "https://ubilling.net.ua/aerialalerts/")!
    /// Старіші дані не віддаємо: «тихо» з застарілого джерела небезпечніше за помилку.
    public static let maxAge: TimeInterval = 180

    public static let regions = [
        "м. Київ", "Вінницька область", "Волинська область", "Дніпропетровська область", "Донецька область",
        "Житомирська область", "Закарпатська область", "Запорізька область", "Івано-Франківська область",
        "Київська область", "Кіровоградська область", "Луганська область", "Львівська область",
        "Миколаївська область", "Одеська область", "Полтавська область", "Рівненська область", "Сумська область",
        "Тернопільська область", "Харківська область", "Херсонська область", "Хмельницька область",
        "Черкаська область", "Чернівецька область", "Чернігівська область",
    ]

    /// {"region","on","since":"2026-12-17 14:45","upd":"15:15","all":["…"]}
    public static func json(_ data: Data, region: String, now: Date = Date()) throws -> String {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let states = o["states"] as? [String: [String: Any]],
              let stamp = o["cachedat"] as? String,
              let updated = KyivTime.formatter("yyyy-MM-dd HH:mm:ss").date(from: stamp)
        else { throw BridgeError("джерело тривог змінило формат") }
        guard now.timeIntervalSince(updated) < maxAge else { throw BridgeError("дані про тривоги застаріли") }
        guard let mine = states[region], let on = mine["alertnow"] as? Bool else {
            throw BridgeError("немає області «\(region)»")
        }
        var out: [String: Any] = [
            "region": region, "on": on, "upd": String(stamp.dropFirst(11).prefix(5)),
            "all": states.filter { $0.value["alertnow"] as? Bool == true }.keys.sorted(),
        ]
        if on, let since = mine["changed"] as? String { out["since"] = String(since.prefix(16)) }
        return BridgeReply.text(out)
    }
}
