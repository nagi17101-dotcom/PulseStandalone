# Pulse Standalone · Faz 1

iOS 17 ve üzeri iPhone’lar için SwiftUI paneli, Rust çekirdeği ve 3 Hz Picture in Picture göstergesi. Tek ürün `Pulse.app`. Projede uzantı, VPN sağlayıcısı, imzalama profili veya özel entitlement yok. `PulseDVT.xcframework` statik bağlanır. Uygulamanın içinde ikinci bir ürün olarak taşınmaz.

## Hızlı başlangıç

1. Depo kökünü, gizli `.github` diziniyle birlikte GitHub'a gönderin. Actions sekmesindeki **Pulse unsigned IPA** her push'ta çalışır. Elle de başlatılabilir. Apple hesabı, sertifika ve pairing kaydı CI'a girmez.
2. Başarılı çalışmanın **Pulse-unsigned** artifact'ını indirin, ZIP'i açın ve içindeki `Pulse-unsigned.ipa` dosyasını Sideloadly'ye verin. İmzalama Sideloadly'de kendi ücretsiz Apple ID'nizle yapılır. IPA imzasız hâliyle doğrudan kurulamaz. Yenilemelerde aynı Apple ID ve paket kimliğini kullanın. [Apple'ın ücretsiz hesap sınırlarına](https://developer.apple.com/support/compare-memberships/) göre cihaz başına 3 uygulama ve 10 App ID sınırı vardır. [Sideloadly](https://sideloadly.io/) ücretsiz imzanın 7 gün sonra yenilenmesini gerektirir.
3. iOS'ta Geliştirici Modu'nu etkinleştirin ve sistemin istediği güven adımlarını tamamlayın. İlk deneme için **Ayar simgesi → Mock modu** seçin. **Canlı → PiP aç** ile önizlemeyi yüzer pencereye taşıyın ve başka bir uygulamaya geçin. Mock etiketi PiP içinde de görünür.
4. Gerçek bağlantı için Mock'u kapatın. StikDebug'da **Settings → Pair a Device** ile bu iPhone'u eşleştirin, **Export Pairing File** ile dosyayı kaydedin. Pulse'ta **Ayar simgesi → Pairing dosyası seç** ile içe aktarın. Clash Mi'de `loopback.yaml` profilini bağlayın. Portu boş bırakıp **Bağlantıyı test et ve izle** düğmesine dokunun, ardından **Canlı paneli aç** ile izleyin.

## Bağlantının sınırları

- Pulse, bu iPhone'un Remote Pairing servisine bağlanır. Lockdown (`62078`) kullanılmaz. `10.7.0.1` adresini Clash Mi gibi harici bir loopback VPN sağlar. iOS bu adresi kendiliğinden oluşturmaz. Güzergâh, `createListener` ile bildirilen dinamik tünel portuna da erişmelidir.
- Port boşsa Bonjour üzerinden `_remotepairing._tcp` aranır ve loopback arayüzündeki servis tercih edilir. Bulunamazsa `49152` denenir.
- Doğrulamadan sonra TLS-PSK üzerinden CDTunnel kurulur. RSD, Instruments, Diagnostics Relay ve Heartbeat trafiğini uygulama içi TCP adaptörü bu tünelden taşır. Pulse sistem VPN'i kurmaz.
- Geliştirici Modu ve bağlı geliştirici disk görüntüsü dış önkoşullardır. Pulse görüntüyü bağlamaz. E413 alınırsa StikDebug'ı bir kez açın.
- Cihaz içi ölçüm varsayımıyla Mach zaman tabanı yerel iPhone'dan alınır. Başka bir cihazı hedeflemeyin. CoreProfile ölçümü birleşik ekran olaylarını kapsar. Belirli bir oyunun GPU sunumları veya yalnız o işlemin kareleri olarak yorumlanmamalıdır. PiP içeriği de ekran kompozisyonunu etkileyebilir.
- Eşleştirme kaydı telefona erişim sağlayan özel anahtar içerir. Kimseyle paylaşmayın. Uygulama en çok 1 MiB XML veya ikili plist kabul eder, `private_key`, `public_key` ve `identifier` alanlarını ve anahtar çiftinin uyumunu denetler. Eski lockdown kayıtları E103 ile reddedilir. Kayıt tanınmazsa Pulse kendiliğinden yeni eşleştirme başlatmaz.
- Kayıt `Documents/Pulse.mobiledevicepairing` konumunda tam dosya koruması ve yedekleme dışlama işaretiyle saklanır. Yeni kayıt doğrulanmadan eskisi değiştirilmez. **Kaydı sil** yalnızca Pulse içindeki kopyayı kaldırır. IP ve port UserDefaults'ta kalır. Ölçümler bellektedir.
- Pulse, TCP bağlantısından önce ön planda kısa bir Bonjour araması yapar. İzin penceresini iOS yönetir. Önceden verilen karar için pencere tekrar açılmayabilir. Bonjour engellense bile loopback çalışabileceğinden Rust hedefi dener. Bonjour sonuçlarından yalnızca port alınır, adres alınmaz.
- IP ve port alanları kenar boşluklarından ve görünmez biçimlendirme işaretlerinden arındırılır. `49.152` portu `49152` olarak kaydedilir. IPv6 hedefi `[::1]:49152` biçiminde gösterilir. `127.0.0.1` ve `::1` kabul edilir. Bu adreslerde bir servisin dinlemesi gerekir.
- PiP, iOS'un yönettiği oynatma penceresidir. Sistem veya diğer uygulamalar PiP'yi durdurabilir. Arka planda yürütme ve her oyunun üzerinde sürekli görünme garantisi yoktur. `UIBackgroundModes` içinde yalnızca PiP için `audio` bulunur. Ses oturumu diğer seslerle karışır, sahte sessiz ses oynatılmaz. PiP kapalıyken arka plana geçen Pulse ölçümü durdurur. Uygulama tekrar açıldığında yeni oturum başlatın.

## Ölçüm yöntemi

| Gösterge | Hesap veya kaynak |
| --- | --- |
| FPS | CoreProfileSessionTap, 64 baytlık kd_buf kayıtları ve 0x31800318 ekran olayları. Son yaklaşık bir saniyede aralık sayısı × 1000 / süre (ms). |
| %1 ve %5 Low | Son 10 saniyedeki en yavaş yüzde diliminin ortalama süresinin tersi. Dilim boyutu yukarı yuvarlanır. Sırasıyla en az 100 ve 20 aralık gerekir. |
| Jitter | 100 × ortalama(|ΔFT|) / ortalama(FT), son 10 saniye. FT, karenin ekranda kaldığı süredir. |
| Tazeleme adımı | Olay zamanlarında yaklaşık 0,2 ms gürültü vardır. Canlı Low ve jitter ile rapordaki karşılıkları, kare süresi 1/240 saniyelik adımlara yuvarlandıktan sonra hesaplanır. Ham süreler kayıtta kalır ve raporda "PC hesabı" olarak ayrıca gösterilir. |
| Jank | Önceki üç karenin ortalamasının iki katını ve 83,3 ms'yi aşan kare. Büyük jank 125 ms'yi de aşar. |
| Tekil kare modu | Açıkken her kare kaydedilir. Kapalıyken DVT Graphics'ten saniyelik ortalama alınır. |
| Grafik | En fazla 90 güncelleme. Kare görünümü son 600 karenin her birini çizer. |
| Toplu FPS | Tekil kare modu kapalıysa, ham akış açılamaz veya kesilirse ayrı DVT Graphics bağlantısından Core Animation FPS. Low, jitter ve kare süresi gösterilmez. Kesilen ham akış 30 saniye sonra yeniden denenir. |
| Oyunlar | Liste installation_proxy servisinden, açma Instruments processcontrol kanalından yapılır. PiP önce açılır. Simgeler springboardservices servisinden bir kez alınır, önbellekte tutulur ve haftada bir yenilenir. |
| Yalnızca oyunun kareleri | Deneme aşamasında. Oyun, görünmez Metal HUD ve HUD günlüğü açık olarak yeniden başlatılır. Kare süreleri oyunun processcontrol kanalından gelen çıktısından okunur. Gelmezse veya 5 saniye kesilirse ekran olaylarına dönülür. Raporda oyundan gelmeyen saniyelerin FPS ve kareleri sayılmaz. |
| Güç | Diagnostics Relay üzerinden IOPMPowerSource, yoksa AppleSmartBattery. `SystemLoad` telefonun toplam gücüdür. Şarjdayken `SystemPowerIn` şarj aletinden çekilen güçtür, yoksa pile giren V × A gösterilir. Mutlak V × A pil uçlarındaki anlık güçtür. İşleme özgü güç değildir. Eksik veriler çizgiyle gösterilir. |
| Güç kalibrasyonu | Boşta, CPU ve GPU yükünde en az ikişer pil ölçümü alınır. En küçük karelerle ekran ve diğer, CPU ve GPU tam yük gücü bulunur, telefonda saklanır. CPU ve GPU wattı yine tahmindir. |
| CPU, GPU, RAM | Instruments sysmontap ve Graphics kanalları, saniyede bir. Uygulama satırı o anda işlemciyi en çok kullanan uygulamadır. |
| Pil ve termal durum | UIDevice ve ProcessInfo. Mock sırasında da gerçektir. |
| PiP | 1080 × 270 (Genel), 351 veya 459 (Çekirdek), 621 veya 729 (İkisi) BGRA havuzu. Yalnızca görüntü değişince, arka planda en fazla 2 Hz çizilir, en fazla beş tampon. CPU ve GPU maliyeti gerçek cihazda profillenmelidir. |

Kronolojik olmayan olaylar ve 1 ms altındaki yinelenen aralıklar yok sayılır. Üç saniyeyi aşan kopuklukta pencere sıfırlanır. Son güncelleme üç saniyeden eskiyse FPS gizlenir. DVT protokolleri iOS sürümlerine göre değişebilir.

## Derleme zinciri

Doğrudan bağımlılıklar `idevice =0.1.68`, `plist =1.8.0`, `tokio =1.49.0`. idevice varsayılan TLS özellikleri kapalıdır, `ring` seçilir. Ring'in yerel C ve ARM64 assembly bileşenleri Xcode araç zinciriyle derlenir. OpenSSL, native-tls ve AWS-LC bağımlılık ağacı denetiminde reddedilir.

İlk çalışmada Cargo.lock yoksa oluşturulur. O çalışmanın test ve derlemesi `--locked` ile yürür. **Pulse-Cargo-lock** artifact'ı çözülmüş sürümleri saklar. Çalışmalar arasında geçişli bağımlılıkları da sabitlemek için başarılı çalışmadan çıkan Cargo.lock dosyasını `rust/pulse-dvt-core/` altında sürümleyin.

| Yol | Görev |
| --- | --- |
| `.github/workflows/build-ipa.yml` | macos-latest, rustup, XcodeGen, generic/platform=iOS, imzasız Release ve artifact yükleme |
| `project.yml` | Tek iPhone hedefi, statik XCFramework ve C başlığı arama yolu |
| `rust/pulse-dvt-core/src/lib.rs` | C ABI, iptal edilebilir oturum ve anlık durum |
| `pairing.rs`, `transport.rs`, `dtx.rs`, `metrics.rs`, `load.rs`, `power.rs`, `apps.rs` | Eşleştirme, servisler, DTX çerçeveleri ve ölçümler |
| `rust/pulse-dvt-core/include/PulseDVT.h` | On iki işlev, sabit genişlikli 336 baytlık PulseSnapshot |
| `ios/PulseApp/` | SwiftUI, içe aktarma, tanılama, PiP, bridging header ve plist dosyaları |
| `scripts/build-core.sh` | Cargo testleri, iOS ARM64, sembol ve başlık doğrulama |
| `scripts/verify.py sources` | Plist ve FFI sözleşmesi ile uygulama simgesi üretimi |
| `scripts/package.sh` ve `scripts/verify.py ipa` | Zip bütünlüğü, tek Payload/Pulse.app, çalıştırma biti, kimlik, ARM64 Mach-O, imza ve uzantı kontrolü |

Xcode projesi, simge kataloğu ve XCFramework CI sırasında üretilir. Paket çıkışı `build/Pulse-unsigned.ipa` olur. Dağıtım için tek uygulama hedefi vardır. Rust birim testleri macOS üzerinde çalışır.

## Tanılama kodları

| Kod | Anlam |
| --- | --- |
| E100–103, E106 | Dosya erişimi, boyutu, plist, eski lockdown kaydı, anahtar |
| E200, E201, E203, E204 | Geçersiz IP/port, TCP erişim izni hatası, TCP bağlantı hatası, zaman aşımı |
| E300, E301, E305 | Eşleştirme doğrulaması zaman aşımı, yanıt biçimi, kaydın reddi |
| E400, E402–405 | Tünel zaman aşımı, dinleyici isteği, dinamik port, tünel anlaşması, TCP adaptörü |
| E410–413 | RSD zaman aşımı, port, RemoteXPC, eksik dtservicehub |
| E500–506 | Yapılandırma, DVT zaman aşımı, bağlantı, Graphics kanalı, örneklemeyi başlatma, veri zaman aşımı, akış kesintisi |
| E511–514 | CoreProfile bağlantısı, DTX zarfı, istek reddi, ekran olayı zaman aşımı |
| E900–901 | Rust iş parçacığı veya yakalanan çalışma zamanı hatası |

`source` değerleri sırasıyla 0 kapalı, 1 ham DVT, 2 toplu Graphics, 3 Mock. `power` değerleri −1 erişilemiyor, 0 bekleniyor, 1 pilde, 2 Mock, 3 şarjda. `load` değerleri −1 erişilemiyor, 0 bekleniyor, 1 gerçek.

Kayıtlar `Documents/Sessions` içinde tutulur. `.json` özet, `.rows` satır başına bir saniyedir. Dışa aktarılan JSON, PC sürümünün seans karşılaştırmasında da açılır. Rapor hesabı `scripts/ReportTests.swift` ile PC sürümünün sayılarına karşı sınanır.

Frekans, CPU/GPU gücü ve CPU/GPU sıcaklığı için sensör yoktur. `e_mhz` ile `gpu_c` arasındaki alanlar model tahminidir.

`live_w` bir ölçüm değildir. Sensör yaklaşık 20 saniyede bir yenilenir. Aradaki saniyeler çekirdek, GPU ve tiler yükünden, A19 Pro frekans ve voltaj tablosuyla tahmin edilir ve her yeni `SystemLoad` ölçümünde düzeltilir. Arayüzde `≈` ile gösterilir. `live_error` son sekiz ölçümdeki ortalama sapmadır. Tahmin yalnızca altı çekirdekli yongada ve pildeyken çalışır.

 Ölçülmemiş sayılar NaN'dır. `warning` ham kanalın kapanma nedenini, `detail` varsa Rust TCP hatasının errno değerini taşır.

TCP hatalarında hedef, Rust hata türü ve mevcutsa işletim sisteminin sayısal ve simgesel errno değeri Tanılama bölümünde gösterilir. Uygulamanın 9 saniyelik süresi dolarsa işletim sistemi errno üretmemiş olabilir. Bu durum sistemden gelen ETIMEDOUT hatasından ayrı gösterilir.

## Cihazda kabul testi

- Türkçe klavyeyle portu değiştirip klavyeyi kapatmadan teste dokunun. `49.152` ve `49152` için aynı hedefi doğrulayın. İzin penceresi açıksa yanıt vermeden bekleyip TCP süresinin bu sırada dolmadığını kontrol edin.

- Mock açıkken 30 saniye izleyin. Düşük yüzdelikleri, grafik geçişini, PiP başlatma/durdurmayı ve ses karışımını sınayın.
- Sağlam kayıt varken hatalı dosya seçin. Sağlam kopyanın korunduğunu doğrulayın. Ulaşılamayan port ve reddedilen ağ izninin farklı tanılar verdiğini kontrol edin.
- Canlı bağlantıda yedi adımı gözleyin. Ham veri gelirse Low değerlerinin yeterli örnekten sonra dolduğunu kontrol edin. Toplu FPS'te kare tabanlı alanların boş kaldığını doğrulayın.
- PiP açıkken bir oyuna geçin. Pencerenin güncellendiğini ve ağ kesildiğinde eski ölçümün kaybolduğunu kontrol edin. Aynı sahnede Pulse kapalı ve açıkken yükü Instruments ile karşılaştırın.

## Teknik kaynaklar

[idevice özellikleri](https://idevice.wiki/docs/installation/features/) · [ring ARM64 kaynakları](https://docs.rs/crate/ring/0.17.14/source/pregenerated/) · [CoreProfileSessionTap](https://github.com/doronz88/pymobiledevice3/blob/master/pymobiledevice3/services/dvt/instruments/core_profile_session_tap.py) · [Ekran olayları](https://github.com/YueChen-C/py-ios-device/blob/main/ios_device/util/display_stats.py) · [Apple TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) · [Apple PiP](https://developer.apple.com/documentation/avfoundation/configuring-your-app-for-media-playback) · [Sideloadly](https://sideloadly.io/)
