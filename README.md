# Oversetter

Norveççe ile Türkçe arasında DeepL kullanarak otomatik çeviri yapan native bir macOS uygulaması (AppKit, Electron yok, yaklaşık 1 MB).

```bash
./build-native.sh
open dist/Oversetter.app
```

Betik, macOS 13 ve sonrası için Apple Silicon ile Intel'i birlikte destekleyen (universal) bir uygulama derler, ad-hoc imzalar ve `Applications` kısayolu içeren `dist/Oversetter-<sürüm>.dmg` dosyasını oluşturur.

## Özellikler

- Yazarken otomatik çeviri yapar. Yazdığınız dili algılayıp çeviri yönünü kendiliğinden değiştirebilir (Ayarlar'dan kapatılabilir).
- `⌥B` tuşu pencereyi her yerden açar ve kapatır. `Esc` ile pencereyi gizleyince odak önceki uygulamaya geri döner.
- Menü çubuğu simgesi, Dock simgesi ve tam uygulama menüsü vardır: Geri Al/Yinele, `⌘↩` Şimdi Çevir, `⌘D` Dilleri Değiştir, `⇧⌘C` Çeviriyi Kopyala, `⌘K` Temizle, `⌘,` Ayarlar.
- **Servisler:** Herhangi bir uygulamada metni seçip sağ tıklayın ve *Servisler › Oversetter ile Çevir* öğesini seçin.
- DeepL API anahtarı macOS Anahtar Zinciri'nde saklanır. Free (`:fx`) ve Pro anahtarlar otomatik tanınır. Ayarlar'daki *Doğrula* düğmesi kalan kotanızı gösterir.
- Oturum açılışında başlatma ve "her zaman üstte" seçenekleri vardır. Pencerenin konumu ve boyutu hatırlanır.

## Notlar

- Uygulama ad-hoc imzalandığı için her yeni derlemeden sonra macOS bir kez Anahtar Zinciri erişim izni ister. *Her Zaman İzin Ver* seçerseniz bu derleme için bir daha sormaz.
- Servisler menüsünün görünmesi için uygulamanın `/Applications` klasöründe olması ve en az bir kez açılmış olması gerekir.
