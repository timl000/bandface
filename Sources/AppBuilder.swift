import Foundation

/// Збірка застосунків Vela (.rpk) у хмарі: на iPhone компілятора aiot-toolkit немає,
/// тож код іде в репозиторій GitHub (гілка зі збиральним workflow), а готовий .rpk
/// з'являється у випуску «app-builds» під іменем завдання.
///
/// Формат коду — один текстовий файл, де кожен файл проєкту починається рядком
/// `=== шлях/до/файлу ===` (шляхи відносно src/). Або .zip з manifest.json усередині.
struct AppBuilder {
    var repo: String
    var branch: String
    var token: String

    static let releaseTag = "app-builds"

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)\(path)")!)
        r.httpMethod = method
        r.httpBody = body
        r.timeoutInterval = 30
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if !token.isEmpty { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if body != nil { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }

    /// Надсилає код на збірку; повертає ідентифікатор завдання.
    func submit(_ source: Data, fileExtension: String) async throws -> String {
        guard !token.isEmpty else { throw Failure("Додайте токен GitHub у розділі «GitHub для збірки»") }
        guard repo.contains("/") else { throw Failure("Репозиторій має бути у вигляді «власник/назва»") }
        let stamp = Int(Date().timeIntervalSince1970)
        let id = "\(stamp)-\(UUID().uuidString.prefix(6).lowercased())"
        let payload: [String: Any] = [
            "message": "build \(id)",
            "content": source.base64EncodedString(),
            "branch": branch,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request("/contents/jobs/\(id).\(fileExtension)", method: "PUT", body: body))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200, 201: return id
        case 401: throw Failure("GitHub не прийняв токен (401). Перевірте, чи він не застарів")
        case 403: throw Failure("Токен не має права запису в \(repo) (403). Потрібен доступ Contents: Read and write")
        case 404: throw Failure("Не знайдено репозиторій \(repo) або гілку \(branch) (404)")
        default:
            let text = String(data: data, encoding: .utf8) ?? ""
            throw Failure("GitHub відповів \(code): \(text.prefix(200))")
        }
    }

    /// Чекає, поки workflow збере завдання. Повертає вміст .rpk; якщо збірка впала — помилка з журналом.
    func waitForResult(id: String, timeout: TimeInterval = 600,
                       status: @escaping (String) -> Void) async throws -> Data {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            try Task.checkCancellation()
            let elapsed = Int(Date().timeIntervalSince(start))
            status("Збирається на GitHub… \(elapsed / 60):\(String(format: "%02d", elapsed % 60))")
            if let assets = try? await releaseAssets() {
                if let url = assets["\(id).rpk"] {
                    status("Завантаження .rpk…")
                    let (data, response) = try await URLSession.shared.data(from: url)
                    guard (response as? HTTPURLResponse)?.statusCode == 200, data.count > 4 else {
                        throw Failure("Не вдалося завантажити зібраний .rpk")
                    }
                    return data
                }
                if let url = assets["\(id).log.txt"] {
                    let (data, _) = try await URLSession.shared.data(from: url)
                    let log = String(data: data, encoding: .utf8) ?? ""
                    throw Failure("Збірка не вдалася:\n" + Self.tail(log))
                }
            }
            try await Task.sleep(nanoseconds: 6_000_000_000)
        }
        throw Failure("Збірка триває задовго. Перевірте вкладку Actions у репозиторії \(repo)")
    }

    /// Назва файлу → посилання для завантаження.
    private func releaseAssets() async throws -> [String: URL] {
        var r = request("/releases/tags/\(Self.releaseTag)")
        r.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: r)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let assets = obj["assets"] as? [[String: Any]] else { return [:] }
        var out: [String: URL] = [:]
        for a in assets {
            if let name = a["name"] as? String, let s = a["browser_download_url"] as? String, let url = URL(string: s) {
                out[name] = url
            }
        }
        return out
    }

    /// Останні змістовні рядки журналу збірки.
    private static func tail(_ log: String) -> String {
        let lines = log.split(separator: "\n", omittingEmptySubsequences: true)
        let errors = lines.filter { $0.localizedCaseInsensitiveContains("error") || $0.contains("ПОМИЛКА") }
        let pick = errors.isEmpty ? Array(lines.suffix(12)) : Array(errors.suffix(12))
        return pick.joined(separator: "\n")
    }

    /// Підказка, яку можна вставити в чат із Claude, щоб він писав код одразу в потрібному форматі.
    static let claudePrompt = """
    Напиши застосунок (quick app) для Xiaomi Smart Band 11 на HyperOS / Xiaomi Vela JS.
    Екран 212×520 пікселів, вертикальний, фон чорний. Керування — дотики (onclick, ontouchstart, ontouchmove, ontouchend) і свайпи; кнопок немає, свайп вправо закриває застосунок.
    Формат файлів .ux як у Vela/quickapp: <template> (div, text, image, stack, list, input type=button, progress…), <style> (CSS-підмножина, лише flex і position: absolute, розміри в px) і <script> (export default { private: {…}, onInit(), методи }). Без зовнішніх бібліотек, без npm.
    Доступні модулі: @system.router, @system.storage, @system.vibrator, @system.brightness, @system.prompt, @system.sensor, @system.battery, @system.device. Кожен використаний модуль додай у manifest.json → features.
    Дані з телефону (інтернету на браслеті немає): модуль @system.interconnect, BandFace відповідає на запити.
    import interconnect from '@system.interconnect'; var c = interconnect.instance(); c.onmessage = function (e) { /* e.data — JSON-текст */ }; c.send({ data: { id: 1, get: 'light' } })
    Запити: {id, get:'light'} — графік світла {region, group, upd, note, days:[{d:'2026-12-17', off:[[початок, кінець, 1 немає | 2 можливо]]}]} (хвилини від півночі); {id, get:'alert'} — тривога {region, on, since, upd, all}; {id, get:'url', url:'https://…', pick:'шлях.0.у.json'} або re:'регулярний вираз' замість pick — довільний сайт; {id, put:'назва', value:…} — зберегти дані на телефоні.
    Відповідь: {id, ok:1, data} або {id, ok:0, err}. Довга приходить шматками {id, i, n, d}: склей усі d за порядком i і зроби JSON.parse. Слати запит після onopen або коли getReadyState поверне status 1; став тайм-аут 15 с і зберігай останню відповідь у @system.storage.
    Якщо тривога не оновилася, показуй «немає даних», а не «тихо».
    Таймери: setInterval / setTimeout. Анімацію роби зміною стилів через дані (наприклад, style="left: {{x}}px").

    ВІДДАЙ ВЕСЬ ПРОЄКТ ОДНИМ ТЕКСТОВИМ БЛОКОМ, де кожен файл починається рядком
    === шлях/файлу ===
    Шляхи відносно src/. Обов'язково: manifest.json, app.ux, pages/index/index.ux.
    У manifest.json: "package" (наприклад "ua.my.game"), "name", "versionName", "versionCode", "icon": "/common/logo.png", "deviceTypeList": ["watch"], "config": {"designWidth": 212}, "router" з entry і pages.
    Картинки PNG можна додати як base64: рядок === common/назва.png (base64) === і далі сам base64. Якщо іконки немає, її згенерують автоматично.
    Без пояснень між файлами — лише файли.
    """
}
