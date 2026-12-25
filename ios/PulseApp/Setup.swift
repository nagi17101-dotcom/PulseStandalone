import SwiftUI
import UniformTypeIdentifiers

struct Setup: View {
    @ObservedObject var model: Telemetry
    @State private var importing = false
    @State private var deleting = false
    private enum Field: Hashable { case address, port }
    @FocusState private var editing: Field?
    private let steps = [
        "Eşleştirme kaydı", "Yerel ağ ve TCP", "Eşleştirme doğrulaması",
        "Şifreli tünel", "RSD · Instruments", "DVT kanalı", "Telemetri akışı"
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: Binding(get: { model.mock }, set: { model.setMock($0) })) {
                        Label("Mock modu", systemImage: "waveform")
                    }
                } footer: {
                    Text("Kare ve güç verilerini çevrimdışı üretir. Pil ve termal durum cihazdan okunur.")
                }
                CalibrationSection(model: model, calibrator: model.calibrator)
                Section {
                    Button { importing = true } label: {
                        Label(model.paired ? "Kaydı değiştir" : "Pairing dosyası seç", systemImage: "doc.badge.plus")
                    }
                    if model.paired {
                        Label("Kayıt cihazda saklanıyor", systemImage: "checkmark.shield.fill")
                            .font(.subheadline)
                        Button("Kaydı sil", role: .destructive) { deleting = true }
                    }
                }
                header: { Text("Eşleştirme") } footer: {
                    Text("StikDebug → Settings → Pair a Device ile eşleştirin. Tamamlanınca Export Pairing File ile Dosyalar’a kaydedip buradan seçin.")
                }
                .disabled(model.running)
                Section {
                    HStack {
                        Text("Tünel IP")
                        TextField("IP adresi", text: $model.address)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($editing, equals: .address)
                    }
                    HStack {
                        Text("Port")
                        TextField("Otomatik", text: $model.port)
                            .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                            .focused($editing, equals: .port)
                    }
                } header: { Text("Uç nokta") } footer: {
                    Text("Önce Clash Mi’de loopback.yaml profilini bağlayın. Portu boş bırakın, Pulse kendisi bulur. Açılışta kendiliğinden bağlanır.")
                }
                .disabled(model.running)
                Section {
                    if model.running {
                        Button("Durdur", role: .destructive) { model.stopByUser() }
                    } else {
                        Button {
                            editing = nil
                            // Flush the text field's final edit before reading both bindings.
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                            to: nil, from: nil, for: nil)
                            DispatchQueue.main.async {
                                model.startByUser()
                            }
                        } label: {
                            Label("Bağlantıyı test et ve izle", systemImage: "play.fill").bold()
                        }
                    }
                    if model.mock {
                        Text("Mock açık · Ağ testi yapılmadı.").foregroundStyle(.orange)
                    } else {
                        ForEach(1...steps.count, id: \.self) { n in
                            HStack {
                                let current = n == model.stage
                                let done = n < model.stage || (current && model.error == 0 &&
                                    (n == steps.count || !model.running))
                                if current && model.error != 0 {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                                } else if current && !done {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: done ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(done ? Color.pulse : .secondary)
                                }
                                Text(steps[n - 1]).font(.subheadline)
                            }
                        }
                    }
                    if !model.target.isEmpty {
                        Text(verbatim: "TCP · " + model.target)
                            .font(.callout.monospaced()).textSelection(.enabled)
                    }
                    if model.error != 0 {
                        Text(verbatim: "E\(model.error) · \(diagnosis(model.error))")
                            .foregroundStyle(.orange).font(.callout)
                        if !model.detail.isEmpty {
                            Text(verbatim: model.detail).font(.footnote.monospaced())
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                        if model.error == 201 || model.networkDenied {
                            Link("Ayarları aç", destination: URL(string: UIApplication.openSettingsURLString)!)
                        }
                    }
                    if model.sample.warning != 0 {
                        Text("E\(model.sample.warning) · \(diagnosis(model.sample.warning)) Toplu FPS yedeğine geçildi.")
                            .font(.callout).foregroundStyle(.orange)
                    }
                    if model.sample.power == -1 {
                        Text("Güç · Diagnostics Relay pil akımını veya voltajını iletmedi.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if model.sample.source > 0 {
                        Button("Canlı paneli aç") {
                            model.setup = false
                            model.tab = 0
                        }
                    }
                } header: { Text("Tanılama") }
            }
            .navigationTitle("Kurulum")
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Kapat") { model.setup = false } }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Bitti") { editing = nil }
                }
            }
            .confirmationDialog("Eşleştirme kaydı silinsin mi?", isPresented: $deleting) {
                Button("Sil", role: .destructive) { model.removeRecord() }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
                switch result {
                case .success(let url): model.importRecord(url)
                case .failure: model.fail(100)
                }
            }
        }
    }
}

private func diagnosis(_ code: Int32) -> String {
    switch code {
    case 100: return "Dosya okunamadı veya kaydedilemedi. Kaydı yeniden seçin."
    case 101: return "Dosya 1 MiB sınırını aşıyor."
    case 102: return "Bu bir eşleştirme dosyası değil. StikDebug’dan dışa aktarılan dosyayı seçin."
    case 103: return "Bu eski tür (lockdown) kayıt. StikDebug’dan dışa aktarılan dosyayı seçin."
    case 106: return "Eşleştirme anahtarı bozuk. Dosyayı yeniden dışa aktarın."
    case 200: return "Sayısal IPv4 / IPv6 adresi ve 1–65535 arası port girin."
    case 201: return "TCP erişimi reddedildi. Yerel ağ iznini ve ağ kurallarını kontrol edin."
    case 203: return "TCP bağlantısı kurulamadı. Clash Mi’nin bağlı olduğunu kontrol edin."
    case 204: return "TCP zaman aşımı. Clash Mi’nin bağlı olduğunu kontrol edin."
    case 300: return "Eşleştirme doğrulaması zaman aşımına uğradı."
    case 301: return "Eşleştirme servisi yanıtı eksik veya bozuk."
    case 305: return "iPhone bu kaydı tanımadı. StikDebug’da yeniden eşleştirip dosyayı değiştirin."
    case 400: return "Tünel zaman aşımı."
    case 402: return "iPhone tüneli açmadı. Geliştirici Modu’nu kontrol edin."
    case 403: return "Tünel portuna erişilemiyor."
    case 404: return "Şifreli tünel görüşmesi başarısız."
    case 405: return "Uygulama içi TCP adaptörü başlatılamadı."
    case 410: return "RSD zaman aşımı."
    case 411: return "RSD portuna erişilemiyor."
    case 412: return "RemoteXPC görüşmesi başarısız."
    case 413: return "Geliştirici disk görüntüsü bağlı değil. StikDebug’ı açıp uygulama listesini bekleyin, sonra yeniden deneyin."
    case 500: return "İzleme yapılandırması oluşturulamadı."
    case 501: return "DVT görüşmesi zaman aşımı."
    case 502: return "DVT servisine bağlanılamadı."
    case 503: return "Grafik kanalı açılamadı."
    case 504: return "FPS örneklemesi başlatılamadı."
    case 505: return "Grafik kanalından veri gelmedi."
    case 506: return "Grafik akışı kesildi."
    case 511: return "CoreProfile bağlantısı kesildi."
    case 512: return "DTX mesaj biçimi desteklenmiyor."
    case 513: return "CoreProfile isteği reddedildi."
    case 514: return "Ekran kare olayları alınamadı."
    case 900: return "Rust çalışma zamanı başlatılamadı."
    default: return "Telemetri çekirdeği durdu."
    }
}
