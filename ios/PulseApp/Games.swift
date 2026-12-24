import SwiftUI

struct InstalledApp: Identifiable, Equatable {
    let id: String
    let name: String
    let game: Bool
}

struct Games: View {
    @ObservedObject var model: Telemetry
    @State private var search = ""
    @AppStorage("launchRecord") private var record = true
    @AppStorage("launchOwnFrames") private var own = false
    @AppStorage("launchMirror") private var mirror = false
    @AppStorage("launchRecent") private var recent = ""

    private var found: [InstalledApp] {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return model.apps }
        return model.apps.filter { ($0.name + " " + $0.id).localizedCaseInsensitiveContains(text) }
    }

    var body: some View {
        let order = recent.split(separator: "\n").map(String.init)
        let last = order.compactMap { id in found.first { $0.id == id } }
        let rest = found.filter { !order.contains($0.id) }
        NavigationStack {
            List {
                Section {
                    Toggle("Açınca kaydı da başlat", isOn: $record)
                    Toggle("Yalnızca oyunun kareleri (deneme)", isOn: $own)
                    if own { Toggle("2. yöntem", isOn: $mirror) }
                } footer: {
                    Text(own ? "Oyun açıksa kapatılıp yeniden başlatılır, kaydedilmemiş ilerleme kaybolabilir. Oyun kendi karelerini vermezse ekranın tamamı sayılır. Canlı sekmesi sonucu yazar. Olmazsa 2. yöntemi dene."
                            : "Dokununca PiP açılır, sonra oyun gelir. Açık bir oyun kaldığı yerden sürer.")
                }
                group("Son açılanlar", last)
                group("Oyunlar", rest.filter(\.game))
                group(rest.contains(where: \.game) ? "Diğer uygulamalar" : "Uygulamalar", rest.filter { !$0.game })
            }
            .searchable(text: $search, prompt: "Oyun veya uygulama ara")
            .overlay {
                if model.apps.isEmpty {
                    ContentUnavailableView(model.running ? "Uygulamalar alınıyor" : "Bağlantı yok",
                        systemImage: "gamecontroller",
                        description: Text(model.running ? "Birkaç saniye sürebilir." : "Clash Mi bağlıyken Canlı sekmesinden bağlan."))
                }
            }
            .navigationTitle("Oyunlar")
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ apps: [InstalledApp]) -> some View {
        if !apps.isEmpty {
            Section(title) {
                ForEach(apps) { app in
                    Button { open(app) } label: {
                        HStack(spacing: 12) {
                            if let icon = model.icons[app.id] {
                                Image(uiImage: icon).resizable().frame(width: 38, height: 38)
                                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            } else {
                                Text(app.name.prefix(1).uppercased()).font(.headline).foregroundStyle(Color.pulse)
                                    .frame(width: 38, height: 38)
                                    .background(Color.pulse.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name).foregroundStyle(.white)
                                Text(app.id).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "play.fill").foregroundStyle(Color.pulse)
                        }
                    }
                }
            }
            .disabled(!model.running || model.launching != nil)
        }
    }

    private func open(_ app: InstalledApp) {
        let others = recent.split(separator: "\n").map(String.init).filter { $0 != app.id }
        recent = ([app.id] + others).prefix(5).joined(separator: "\n")
        model.open(app, record: record, mode: own ? (mirror ? 2 : 1) : 0)
    }
}
