import SwiftUI
import BandFaceKit

/// «Дані для застосунків»: увімкнення моста, вибір регіонів, дозволені сайти й останні запити.
struct BridgeView: View {
    let keyValid: Bool
    @ObservedObject private var bridge = BridgeService.shared

    @AppStorage("bridgeLightRegion") private var lightRegion = ""
    @AppStorage("bridgeLightGroup") private var lightGroup = ""
    @AppStorage("bridgeAlertRegion") private var alertRegion = ""
    @State private var groups: [String] = []
    @State private var groupsError: String?
    @State private var checking = false
    @State private var checkResult: String?
    @State private var newHost = ""

    var body: some View {
        Form {
            Section {
                Toggle("Віддавати дані браслету", isOn: $bridge.enabled)
                    .disabled(!keyValid && !bridge.enabled)
                HStack {
                    Text("Стан")
                    Spacer()
                    Text(verbatim: bridge.status)
                        .foregroundStyle(bridge.online ? Color.okGreen : Color.secondary)
                        .multilineTextAlignment(.trailing)
                }
            } footer: {
                Text("BandFace тримає зв'язок із браслетом і у фоні. Не змахуйте його зі списку застосунків, інакше міст зупиниться. Якщо Mi Fitness перестане синхронізуватися, вимкніть міст.")
            }

            Section {
                Picker("Регіон", selection: $lightRegion) {
                    Text("Не вибрано").tag("")
                    ForEach(OutageSource.regions, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
                }
                Picker("Черга", selection: $lightGroup) {
                    Text("Не вибрано").tag("")
                    // Збережена черга лишається у списку, поки решта завантажується
                    ForEach(groups.contains(lightGroup) || lightGroup.isEmpty ? groups : [lightGroup] + groups, id: \.self) {
                        Text(verbatim: $0).tag($0)
                    }
                }
                .disabled(lightRegion.isEmpty)
                if let groupsError { Text(verbatim: groupsError).font(.callout).foregroundStyle(.red) }
            } header: {
                Text("Світло")
            } footer: {
                Text("Графіки обленерго з відкритого сховища outage-data-ua.")
            }

            Section {
                Picker("Область", selection: $alertRegion) {
                    Text("Не вибрано").tag("")
                    ForEach(AlertSource.regions, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            } header: {
                Text("Тривоги")
            } footer: {
                Text("Неофіційне джерело, може запізнюватися. Не покладайтеся лише на нього.")
            }

            Section {
                Button("Перевірити джерела") { check() }.disabled(checking)
                if checking { ProgressView() }
                if let checkResult { Text(verbatim: checkResult).font(.callout).textSelection(.enabled) }
            }

            Section {
                ForEach(bridge.askedHosts, id: \.self) { host in
                    HStack {
                        Text(verbatim: host)
                        Spacer()
                        Button("Дозволити") { bridge.allow(host) }.buttonStyle(.borderless)
                    }
                }
                ForEach(bridge.allowedHosts, id: \.self) { Text(verbatim: $0) }
                    .onDelete { bridge.allowedHosts.remove(atOffsets: $0) }
                HStack {
                    TextField("api.example.com", text: $newHost)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    Button("Додати") { addHost() }.buttonStyle(.borderless).disabled(newHost.isEmpty)
                }
            } header: {
                Text("Дозволені сайти")
            } footer: {
                Text("Застосунки на браслеті можуть відкривати через телефон лише ці сайти.")
            }

            if !bridge.entries.isEmpty {
                Section("Останні запити") {
                    ForEach(bridge.entries) { e in
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: e.text).foregroundStyle(e.isError ? Color.red : Color.primary)
                            Spacer()
                            Text(e.time, style: .time).foregroundStyle(.secondary)
                        }
                        .font(.callout)
                    }
                }
            }
        }
        .navigationTitle("Дані для застосунків")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: lightRegion) { await loadGroups() }
    }

    private func loadGroups() async {
        groups = []; groupsError = nil
        guard !lightRegion.isEmpty else { return }
        do {
            let list = try OutageSource.groups(try await bridge.lightData(region: lightRegion))
            guard !Task.isCancelled else { return }
            groups = list
            if !list.contains(lightGroup) { lightGroup = "" }
        } catch {
            guard !Task.isCancelled else { return }
            groupsError = Self.text(error)
        }
    }

    private func check() {
        checking = true; checkResult = nil
        Task { @MainActor in
            var lines: [String] = []
            for (name, action) in [("Світло", BridgeRequest.Action.light(region: nil, group: nil)), ("Тривога", .alert(region: nil))] {
                do { lines.append("\(name): \(try await bridge.fulfil(action, package: "BandFace"))") }
                catch { lines.append("\(name): \(Self.text(error))") }
            }
            checkResult = lines.joined(separator: "\n\n")
            checking = false
        }
    }

    private func addHost() {
        let raw = newHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let host = URL(string: raw.contains("://") ? raw : "https://\(raw)")?.host ?? ""
        guard !host.isEmpty else { return }
        bridge.allow(host)
        newHost = ""
    }

    private static func text(_ error: Error) -> String {
        (error as? BridgeError)?.text ?? error.localizedDescription
    }
}
