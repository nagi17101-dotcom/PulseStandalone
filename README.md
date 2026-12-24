# Pulse Standalone · Faz 1

iOS 17 ve üzeri iPhone’lar için SwiftUI paneli, Rust çekirdeği ve 3 Hz Picture in Picture göstergesi. Tek ürün `Pulse.app`. Projede uzantı, VPN sağlayıcısı, imzalama profili veya özel entitlement yok. `PulseDVT.xcframework` statik bağlanır. Uygulamanın içinde ikinci bir ürün olarak taşınmaz.

## Hızlı başlangıç

1. Depo kökünü, gizli `.github` diziniyle birlikte GitHub'a gönderin. Actions sekmesindeki **Pulse unsigned IPA** her push'ta çalışır. Elle de başlatılabilir. Apple hesabı, sertifika ve pairing kaydı CI'a girmez.
2. Başarılı çalışmanın **Pulse-unsigned** artifact'ını indirin, ZIP'i açın ve içindeki `Pulse-unsigned.ipa` dosyasını Sideloadly'ye verin. İmzalama Sideloadly'de kendi ücretsiz Apple ID'nizle yapılır. IPA imzasız hâliyle doğrudan kurulamaz. Yenilemelerde aynı Apple ID ve paket kimliğini kullanın. [Apple'ın ücretsiz hesap sınırlarına](https://developer.apple.com/support/compare-memberships/) göre cihaz başına 3 uygulama ve 10 App ID sınırı vardır. [Sideloadly](https://sideloadly.io/) ücretsiz imzanın 7 gün sonra yenilenmesini gerektirir.
3. iOS'ta Geliştirici Modu'nu etkinleştirin ve sistemin istediği güven adımlarını tamamlayın. İlk deneme için **Kurulum → Mock modu** seçin. **Canlı → PiP aç** ile önizlemeyi yüzer pencereye taşıyın ve başka bir uygulamaya geçin. Mock etiketi PiP içinde de görünür.
4. Gerçek bağlantı için Mock'u kapatın. **Kurulum → Pairing dosyası seç** üzerinden bu iPhone'a ait `.mobiledevicepairing` kaydını içe aktarın. Sayısal tünel IP'si ile lockdownd portunu girip **Bağlantıyı test et ve izle** düğmesine dokunun. Yerel ağ izni istenirse uygulama ön plandayken yanıtlayın. **Canlı paneli aç** ile ölçümü izleyin.

## Bağlantının sınırları

- `10.7.0.1:62078` örnek bir lockdownd adresidir. iOS bu adresi kendiliğinden oluşturmaz. Harici olarak hazırlanmış bir güzergâhın hem bu porta hem de StartService ile bildirilen dinamik portlara erişmesi gerekir. Yalnızca 62078 yönlendirmesi yeterli değildir. Doğrudan RSD portu bu alana girilmez.
- Pulse bir sistem VPN'i kurmaz. Ulaşılabilen lockdownd üzerinden CoreDeviceProxy başlatır. Uygulama içi TCP adaptörü yalnızca bu bağlantının altındaki RSD ve Instruments trafiğini taşır. Kablosuz eşleştirme, etkin geliştirici servisleri ve gerektiğinde cihaz sürümüyle uyumlu bağlı geliştirici disk görüntüsü dış önkoşullardır. Sideloadly kurulumu bunları sağlamaz.
- Cihaz içi ölçüm varsayımıyla Mach zaman tabanı yerel iPhone'dan alınır. Başka bir cihazı hedeflemeyin. CoreProfile ölçümü birleşik ekran olaylarını kapsar. Belirli bir oyunun GPU sunumları veya yalnız o işlemin kareleri olarak yorumlanmamalıdır. PiP içeriği de ekran kompozisyonunu etkileyebilir.
- Eşleştirme kaydı hassas anahtarlar içerir. Yalnızca güvenilir kaydı ve yerel uç noktayı kullanın. Uygulama en çok 1 MiB XML veya ikili plist kabul eder. HostID ve SystemBUID biçimi, sertifikaların ayrıştırılması ve host anahtarı kontrol edilir. Dosyada UDID varsa denetlenir. Eksikse TLS sonrası cihazdan alınır. Eşleştirme güveni, kayıtlı cihaz sertifikasının birebir eşleşmesi ve rustls'in TLS imza doğrulamasına dayanır. Kök sertifika biçim kontrolünden geçer. Kök özel anahtarı kullanılmaz.
- Kayıt `Documents/Pulse.mobiledevicepairing` konumunda tam dosya koruması ve yedekleme dışlama işaretiyle saklanır. Yeni kayıt doğrulanmadan eskisi değiştirilmez. **Kaydı sil** yalnızca Pulse içindeki kopyayı kaldırır. IP ve port UserDefaults'ta kalır. Ölçümler bellektedir.
- Pulse, TCP bağlantısından önce ön planda kısa bir Bonjour araması yapar. İzin penceresini iOS yönetir. Önceden verilen karar için pencere tekrar açılmayabilir. Bonjour engellense bile tünel veya loopback çalışabileceğinden Rust girilen hedefi dener. Bonjour sonuçlarından otomatik hedef seçilmez.
- IP ve port alanları kenar boşluklarından ve görünmez biçimlendirme işaretlerinden arındırılır. `62.078` portu `62078` olarak kaydedilir. IPv6 hedefi `[::1]:62078` biçiminde gösterilir. `127.0.0.1` ve `::1` kabul edilir. Bu adreslerde bir servisin dinlemesi gerekir.
- PiP, iOS'un yönettiği oynatma penceresidir. Sistem veya diğer uygulamalar PiP'yi durdurabilir. Arka planda yürütme ve her oyunun üzerinde sürekli görünme garantisi yoktur. `UIBackgroundModes` içinde yalnızca PiP için `audio` bulunur. Ses oturumu diğer seslerle karışır, sahte sessiz ses oynatılmaz. PiP kapalıyken arka plana geçen Pulse ölçümü durdurur. Uygulama tekrar açıldığında yeni oturum başlatın.

## Ölçüm yöntemi

| Gösterge | Hesap veya kaynak |
| --- | --- |
| FPS | CoreProfileSessionTap, 64 baytlık kd_buf kayıtları ve 0x31800318 ekran olayları. Son yaklaşık bir saniyede aralık sayısı × 1000 / süre (ms). |
| %1 ve %5 Low | Son 10 saniyedeki en yavaş yüzde diliminin ortalama süresinin tersi. Dilim boyutu yukarı yuvarlanır. Sırasıyla en az 100 ve 20 aralık gerekir. |
| Jitter | Aynı 10 saniyelik penceredeki kare sürelerinin popülasyon standart sapması (ms). |
| Grafik | En fazla 90 güncelleme. FPS ve güncelleme anındaki son kare süresi arasında geçiş yapılır. Her ham olay grafiğe ayrı ayrı çizilmez. |
| Toplu FPS | Ham akış açılamaz veya kesilirse ayrı DVT Graphics bağlantısından Core Animation FPS. Low, jitter ve kare süresi gösterilmez. |
| Güç | Diagnostics Relay üzerinden AppleSmartBattery voltajı ve anlık akım veya Amperage. Mutlak V × A pil uçlarındaki güçtür. İşleme özgü güç değildir. Şarj sırasında yorum değişir. Eksik veriler çizgiyle gösterilir. |
| Pil ve termal durum | UIDevice ve ProcessInfo. Mock sırasında da gerçektir. |
| PiP | 640 × 256 BGRA havuzu, 3 Hz, en fazla beş tampon. CPU ve GPU maliyeti gerçek cihazda profillenmelidir. |

Kronolojik olmayan olaylar ve 1 ms altındaki yinelenen aralıklar yok sayılır. Üç saniyeyi aşan kopuklukta pencere sıfırlanır. Son güncelleme üç saniyeden eskiyse FPS gizlenir. DVT protokolleri iOS sürümlerine göre değişebilir.

## Derleme zinciri

Doğrudan bağımlılıklar `idevice =0.1.68`, `plist =1.8.0`, `tokio =1.49.0`, `tokio-rustls =0.26.4`, `rustls =0.23.37`, `ring =0.17.14`. Rustls ve idevice varsayılan TLS özellikleri kapalıdır. Ring'in yerel C ve ARM64 assembly bileşenleri Xcode araç zinciriyle derlenir. OpenSSL, native-tls ve AWS-LC bağımlılık ağacı denetiminde reddedilir.

İlk çalışmada Cargo.lock yoksa oluşturulur. O çalışmanın test ve derlemesi `--locked` ile yürür. **Pulse-Cargo-lock** artifact'ı çözülmüş sürümleri saklar. Çalışmalar arasında geçişli bağımlılıkları da sabitlemek için başarılı çalışmadan çıkan Cargo.lock dosyasını `rust/pulse-dvt-core/` altında sürümleyin.

| Yol | Görev |
| --- | --- |
| `.github/workflows/build-ipa.yml` | macos-latest, rustup, XcodeGen, generic/platform=iOS, imzasız Release ve artifact yükleme |
| `project.yml` | Tek iPhone hedefi, statik XCFramework ve C başlığı arama yolu |
| `rust/pulse-dvt-core/src/lib.rs` | C ABI, iptal edilebilir oturum ve anlık durum |
| `pairing.rs`, `transport.rs`, `dtx.rs`, `metrics.rs` | Eşleştirme, servisler, DTX çerçeveleri ve ölçümler |
| `rust/pulse-dvt-core/include/PulseDVT.h` | Altı işlev, sabit genişlikli 96 baytlık PulseSnapshot |
| `ios/PulseApp/` | SwiftUI, içe aktarma, tanılama, PiP, bridging header ve plist dosyaları |
| `scripts/build-core.sh` | Cargo testleri, iOS ARM64, sembol ve başlık doğrulama |
| `scripts/verify.py sources` | Plist ve FFI sözleşmesi ile uygulama simgesi üretimi |
| `scripts/package.sh` ve `scripts/verify.py ipa` | Zip bütünlüğü, tek Payload/Pulse.app, çalıştırma biti, kimlik, ARM64 Mach-O, imza ve uzantı kontrolü |

Xcode projesi, simge kataloğu ve XCFramework CI sırasında üretilir. Paket çıkışı `build/Pulse-unsigned.ipa` olur. Dağıtım için tek uygulama hedefi vardır. Rust birim testleri macOS üzerinde çalışır.

## Tanılama kodları

| Kod | Anlam |
| --- | --- |
| E100–106 | Dosya erişimi, boyutu, plist, kimlikler, UDID, sertifikalar, host anahtarı |
| E200, E201, E203, E204 | Geçersiz IP/port, TCP erişim izni hatası, TCP bağlantı hatası, zaman aşımı |
| E300–307 | Lockdown zaman aşımı, yanıt biçimi, ret, TLS, sertifika uyuşmazlığı, HostID reddi, kilit, cihaz kimliği |
| E400, E402–405 | Proxy zaman aşımı, servis başlatma, dinamik port, tünel anlaşması, TCP adaptörü |
| E410–413 | RSD zaman aşımı, port, RemoteXPC, eksik dtservicehub |
| E500–506 | Yapılandırma, DVT zaman aşımı, bağlantı, Graphics kanalı, örneklemeyi başlatma, veri zaman aşımı, akış kesintisi |
| E511–514 | CoreProfile bağlantısı, DTX zarfı, istek reddi, ekran olayı zaman aşımı |
| E900–901 | Rust iş parçacığı veya yakalanan çalışma zamanı hatası |

`source` değerleri sırasıyla 0 kapalı, 1 ham DVT, 2 toplu Graphics, 3 Mock. `power` değerleri −1 erişilemiyor, 0 bekleniyor, 1 gerçek, 2 Mock. Ölçülmemiş sayılar NaN'dır. `warning` ham kanalın kapanma nedenini, `detail` varsa Rust TCP hatasının errno değerini taşır.

TCP hatalarında hedef, Rust hata türü ve mevcutsa işletim sisteminin sayısal ve simgesel errno değeri Tanılama bölümünde gösterilir. Uygulamanın 9 saniyelik süresi dolarsa işletim sistemi errno üretmemiş olabilir. Bu durum sistemden gelen ETIMEDOUT hatasından ayrı gösterilir.

## Cihazda kabul testi

- Türkçe klavyeyle portu değiştirip klavyeyi kapatmadan teste dokunun. `62.078` ve `62078` için aynı hedefi doğrulayın. İzin penceresi açıksa yanıt vermeden bekleyip TCP süresinin bu sırada dolmadığını kontrol edin.

- Mock açıkken 30 saniye izleyin. Düşük yüzdelikleri, grafik geçişini, PiP başlatma/durdurmayı ve ses karışımını sınayın.
- Sağlam kayıt varken hatalı dosya seçin. Sağlam kopyanın korunduğunu doğrulayın. Ulaşılamayan port ve reddedilen ağ izninin farklı tanılar verdiğini kontrol edin.
- Canlı bağlantıda yedi adımı gözleyin. Ham veri gelirse Low değerlerinin yeterli örnekten sonra dolduğunu kontrol edin. Toplu FPS'te kare tabanlı alanların boş kaldığını doğrulayın.
- PiP açıkken bir oyuna geçin. Pencerenin güncellendiğini ve ağ kesildiğinde eski ölçümün kaybolduğunu kontrol edin. Aynı sahnede Pulse kapalı ve açıkken yükü Instruments ile karşılaştırın.

## Teknik kaynaklar

[idevice özellikleri](https://idevice.wiki/docs/installation/features/) · [ring ARM64 kaynakları](https://docs.rs/crate/ring/0.17.14/source/pregenerated/) · [CoreProfileSessionTap](https://github.com/doronz88/pymobiledevice3/blob/master/pymobiledevice3/services/dvt/instruments/core_profile_session_tap.py) · [Ekran olayları](https://github.com/YueChen-C/py-ios-device/blob/main/ios_device/util/display_stats.py) · [Apple TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) · [Apple PiP](https://developer.apple.com/documentation/avfoundation/configuring-your-app-for-media-playback) · [Sideloadly](https://sideloadly.io/)
