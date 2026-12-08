import SwiftUI
import UniformTypeIdentifiers
import BandFaceKit

/// Сторонні застосунки на браслеті: список, видалення, встановлення .rpk і збірка з коду через GitHub.
struct AppsView: View {
    let authKey: String
    @EnvironmentObject var ble: BLEManager

    @State private var apps: [BandApp] = []
    @State private var loaded = false
    @State private var busy = false
    @State private var progress: Double?
    @State private var status = ""
    @State private var message: String?
    @State private var messageIsError = false
    @State private var pendingDelete: BandApp?
    @State private var showImporter = false
    @State private var builtFile: URL?
    @State private var promptCopied = false

    @AppStorage("ghRepo") private var repo = "timl000/bandface"
    @AppStorage("ghBranch") private var branch = "apps-build"
    @State private var token = KeychainStore.load(account: "githubToken") ?? ""

    private var key: [UInt8]? {
        guard let k = Hex.decode(authKey), k.count == 16 else { return nil }
        return k
    }

    private var canTalk: Bool { !busy && key != nil && ble.connectedID != nil }

    var body: some View {
        Form {
            Section {
                if ble.connectedID == nil {
                    Text("Пристрій не підключено").foregroundStyle(.secondary)
                } else if !loaded {
                    Text(busy ? "Завантаження…" : "Натисніть «Оновити список»").foregroundStyle(.secondary)
                } else if apps.isEmpty {
                    Text("Сторонніх застосунків немає").foregroundStyle(.secondary)
                }
                ForEach(apps) { app in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                            Text(verbatim: "\(app.packageName) · v\(app.versionCode)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if app.canRemove {
                            Button(role: .destructive) { pendingDelete = app } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .disabled(!canTalk)
                        }
                    }
                }
                Button("Оновити список") { Task { await refresh() } }
                    .disabled(!canTalk)
            } header: {
                Text("На пристрої")
            }

            Section {
                Button("Встановити .rpk або зібрати .zip") { showImporter = true }
                    .disabled(!canTalk)
                Button("Вставити код із буфера і зібрати") { buildFromClipboard() }
                    .disabled(!canTalk)
                Button(promptCopied ? "Скопійовано ✓" : "Скопіювати підказку для Claude") {
                    UIPasteboard.general.string = AppBuilder.claudePrompt
                    promptCopied = true
                }
                if let builtFile {
                    ShareLink(item: builtFile) { Label("Зберегти зібраний .rpk", systemImage: "square.and.arrow.up") }
                }
            } header: {
                Text("Встановлення")
            } footer: {
                Text("Код збирається в .rpk на GitHub (1–3 хв), потім одразу встановлюється. Формат коду: кожен файл починається рядком «=== шлях ===». Підказка для Claude пояснює формат.")
            }

            if busy || message != nil {
                Section {
                    if busy {
                        if let progress { ProgressView(value: progress) } else { ProgressView() }
                        Text(status).font(.callout).foregroundStyle(.secondary)
                    }
                    if let message {
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(messageIsError ? Color.red : Color.primary)
                            .textSelection(.enabled)
                    }
                }
            }

            Section {
                TextField("власник/репозиторій", text: $repo)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("гілка", text: $branch)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Токен (github_pat_…)", text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onChange(of: token) { KeychainStore.save($0.trimmingCharacters(in: .whitespacesAndNewlines), account: "githubToken") }
                Link("Створити токен на GitHub", destination: URL(string: "https://github.com/settings/personal-access-tokens/new")!)
            } header: {
                Text("GitHub для збірки")
            } footer: {
                Text("Fine-grained токен: доступ лише до цього репозиторію, Repository permissions → Contents: Read and write.")
            }
        }
        .navigationTitle("Застосунки")
        .navigationBarTitleDisplayMode(.inline)
        .task { if !loaded && canTalk { await refresh() } }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data, .zip]) { result in
            picked(result)
        }
        .confirmationDialog(pendingDelete.map { "Видалити «\($0.name)»?" } ?? "",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible, presenting: pendingDelete) { app in
            Button("Видалити", role: .destructive) { Task { await remove(app) } }
            Button("Скасувати", role: .cancel) {}
        }
    }

    // MARK: - Дії з браслетом

    @MainActor
    private func refresh() async {
        guard let key, !busy else { return }
        busy = true; progress = nil; status = "Читаю список застосунків…"
        defer { busy = false }
        do {
            apps = try await FaceInstaller(ble: ble).listApps(authKey: key)
            loaded = true
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    @MainActor
    private func remove(_ app: BandApp) async {
        guard let key, !busy else { return }
        busy = true; progress = nil; status = "Видаляю \(app.name)…"
        defer { busy = false }
        do {
            apps = try await FaceInstaller(ble: ble).removeApp(app, authKey: key)
            loaded = true
            if apps.contains(where: { $0.packageName == app.packageName }) {
                show("Пристрій не видалив «\(app.name)». Можливо, цей застосунок зараз відкритий на браслеті", error: true)
            } else {
                show("«\(app.name)» видалено", error: false)
            }
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    @MainActor
    private func install(_ data: Data, fileName: String) async {
        guard let key else { return }
        do {
            let app = try QuickAppFile(data: [UInt8](data), fileName: fileName)
            progress = 0
            let text = try await FaceInstaller(ble: ble).installApp(app, authKey: key) { value, text in
                progress = value
                status = text
            }
            ble.addLog("Готово: \(text)")
            show(text, error: false)
            busy = false
            await refresh()
        } catch {
            ble.addLog("Помилка: \(error.localizedDescription)")
            show(error.localizedDescription, error: true)
        }
    }

    // MARK: - Файли і збірка

    private func picked(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            show("Не вдалося прочитати файл", error: true)
            return
        }
        let ext = url.pathExtension.lowercased()
        if ext == "rpk" {
            busy = true; status = "Встановлення…"
            Task { @MainActor in
                await install(data, fileName: url.lastPathComponent)
                busy = false
            }
        } else if ext == "zip" {
            build(data, fileExtension: "zip")
        } else if let text = String(data: data, encoding: .utf8), text.contains("===") {
            build(data, fileExtension: "txt")
        } else {
            show("Підтримуються .rpk (встановлення), .zip з проєктом або текстовий файл з кодом", error: true)
        }
    }

    private func buildFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            show("Буфер обміну порожній. Скопіюйте весь код від Claude", error: true)
            return
        }
        guard text.contains("===") else {
            show("У буфері немає файлів у форматі «=== шлях ===». Скопіюйте підказку для Claude і попросіть його відповісти в цьому форматі", error: true)
            return
        }
        build(Data(text.utf8), fileExtension: "txt")
    }

    private func build(_ source: Data, fileExtension: String) {
        let builder = AppBuilder(repo: repo.trimmingCharacters(in: .whitespaces),
                                 branch: branch.trimmingCharacters(in: .whitespaces),
                                 token: token.trimmingCharacters(in: .whitespacesAndNewlines))
        busy = true; progress = nil; message = nil; status = "Надсилаю код на GitHub…"
        Task { @MainActor in
            do {
                let id = try await builder.submit(source, fileExtension: fileExtension)
                ble.addLog("Збірка \(id) надіслана")
                let rpk = try await builder.waitForResult(id: id) { text in
                    Task { @MainActor in status = text }
                }
                let app = try QuickAppFile(data: [UInt8](rpk))
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(app.packageName).rpk")
                try? rpk.write(to: file)
                builtFile = file
                ble.addLog("Зібрано \(app.packageName) (\(rpk.count / 1024) КБ)")
                status = "Встановлення на пристрій…"
                await install(rpk, fileName: file.lastPathComponent)
            } catch {
                show(error.localizedDescription, error: true)
            }
            busy = false
        }
    }

    private func show(_ text: String, error: Bool) {
        message = text
        messageIsError = error
    }
}
