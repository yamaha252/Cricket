# Окружение разработки

Проверено на macOS (Apple Silicon), Homebrew.

## Плата (KiCad)

```bash
brew install --cask kicad          # KiCad 10.x, просит пароль администратора
brew install poppler               # pdftotext для чтения datasheet
```

Проекты в `hardware/` созданы в формате KiCad 8. KiCad 10 открывает их и при сохранении переводит в свой формат — это ожидаемо, коммитить после первого сохранения.

CLI для проверок без GUI (`kicad-cli` слинкован Homebrew в `/opt/homebrew/bin`):

```bash
KICAD_CLI=kicad-cli
$KICAD_CLI sch erc  hardware/cricket-tag/cricket-tag.kicad_sch -o /tmp/erc.rpt
$KICAD_CLI pcb drc  --schematic-parity hardware/cricket-tag/cricket-tag.kicad_pcb -o /tmp/drc.rpt
```

Выходные файлы для заводов (gerber-zip; `bom.csv`, `cpl.csv` для JLCPCB; `bom-mpn.csv`, `cpl-kicad.csv`/`.zip` для NextPCB и других, в `hardware/cricket-tag/fab/`) делает один скрипт. Внутри — те же `kicad-cli pcb export gerbers/drill/pos` и `sch export bom`, плюс перевод форматов, поправки поворота JLCPCB по номеру LCSC, номера производителей и ASCII в BOM ([manufacturing.md](manufacturing.md#выходные-файлы)). Gerber при каждом запуске меняются только датой в заголовке:

```bash
hardware/cricket-tag/make_fab.sh
```

Разводка платы — Freerouting 2.5 (`freerouting-2.5.0.jar` из релизов github.com/freerouting/freerouting) под OpenJDK 27 из Homebrew (`brew install openjdk`, keg-only: вызывается как `/opt/homebrew/opt/openjdk/bin/java`, системная Java не меняется). Запуск — `hardware/cricket-tag/route.sh`, см. README платы.

Плагины KiCad ставятся через Plugin and Content Manager в GUI: Interactive HTML BOM, Fabrication Toolkit (JLCPCB BOM/CPL), библиотека Espressif (для seeker, если понадобится ESP32).

## Прошивка (nRF Connect SDK, Zephyr)

```bash
brew install --cask nrfutil        # Nordic nrfutil
nrfutil install sdk-manager device
nrfutil sdk-manager install v3.4.2 # SDK + toolchain в /opt/nordic/ncs (несколько ГБ), на нём ведётся прошивка (D-32)
brew install dtc probe-rs-tools
brew install --cask segger-jlink   # просит пароль администратора
```

VS Code: расширение `nordic-semiconductor.nrf-connect-extension-pack` (ставится командой `code --install-extension`).

Сборка из командной строки идёт внутри toolchain-окружения, чтобы не зависеть от системного Python:

```bash
nrfutil sdk-manager toolchain launch --ncs-version v3.4.2 --shell
```

Внутри этого shell:

```bash
cd /opt/nordic/ncs/v3.4.2
west build -b nrf54l15dk/nrf54l15/cpuapp nrf/samples/bluetooth/peripheral_lbs -d /tmp/build-lbs
```

Проверено 2026-11-09: сборка проходит, образ `/tmp/build-lbs/peripheral_lbs/zephyr/zephyr.hex` (sysbuild кладёт артефакты в подпапку с именем приложения), FLASH 13 %, RAM 11 %.

Без интерактивного shell одной командой:

```bash
nrfutil sdk-manager toolchain launch --ncs-version v3.4.2 -- west build -b nrf54l15dk/nrf54l15/cpuapp <app> -d <build-dir>
```

Цели для `firmware/`: своя плата `cricket_tag/nrf54l15/cpuapp` (board definition в `firmware/boards/cricket/cricket_tag`, ISP2454-LX, D-29) и отладочная nRF54L15 DK `nrf54l15dk/nrf54l15/cpuapp`; обе собирает `firmware/build.sh [board]`, см. [firmware/README.md](../firmware/README.md).

## Прошивка на устройство

- J-Link (включая встроенный в nRF54L15 DK): `west flash` или `nrfutil device program --firmware build/zephyr/zephyr.hex`.
- Любой CMSIS-DAP / J-Link через probe-rs: `probe-rs run --chip nRF54L15_xxAA build/zephyr/zephyr.elf`.
- У cricket-tag площадки SWD J3 снизу под аккумулятором: 1 VDD, 2 SWDIO, 3 SWCLK, 4 GND, шаг 2,54 мм, без отверстий. Прошивать до пайки аккумулятора, подпружиненными контактами или временными проводами (D-26).

## Отладочный набор

Заказан на Taobao 2026-11-12, пришёл 2026-11-30, всего ~490 ¥.

| Что | Цена | Зачем |
|---|---|---|
| Nordic nRF54L15-DK | 350 ¥ | проверка прошивки до прихода плат (цель `nrf54l15dk/nrf54l15/cpuapp`, сценарии в [firmware/README.md](../firmware/README.md#проверка-на-nrf54l15-dk)); встроенный J-Link через разъём Debug out прошивает и cricket-tag |
| Nordic nRF52840 Dongle | 78 ¥ | BLE-сниффер: nRF Sniffer for Bluetooth LE + Wireshark, видны оба набора Cricket (Coded S8 и 1M), интервалы и адреса — телефон этого не покажет. Ещё — второй сканер для проверки дальности |
| Прищепка с подпружиненными контактами, 4P в один ряд, шаг 2,54 мм, с проводами Dupont | 14,8 ¥ | к площадкам SWD J3 |
| Переходник JTAG 20P 2,54 мм ↔ 10P 1,27 мм со шлейфом 1,27 мм | 23,8 ¥ | от разъёма Debug out DK (10P 1,27) к штырям 2,54 мм, на них провода прищепки |
| Провода Dupont мама-мама 20 см (3 × 10), шлейф 40 жил, провода с крокодилами, лопатка для вскрытия | 17,5 ¥ | полётник к UART30 DK (`msp-dk.overlay`), перемычки, питание |

Измерителя тока (Nordic PPK2 или аналог), отдельных LIS2DH12 и PAM8904E с излучателем в наборе нет: на DK удар имитирует кнопка, пищалку — LED1; ток и громкость меряются уже на платах.

Прошивка cricket-tag от DK: Debug out DK → шлейф 10P 1,27 → переходник → провода на штыри 20P → прищепка → J3. По стандартной раскладке ARM 20P: 1 — VTref → J3.1 (VDD), 7 — SWDIO → J3.2, 9 — SWCLK → J3.3, 4 — GND → J3.4. Перед первым подключением сверить с руководством nRF54L15 DK раскладку Debug out и то, как DK переключается на внешнюю плату (по напряжению на VTref или по выводу обнаружения). DK по Debug out плату не питает: VDD на J3 — выход LDO маячка, поэтому маячок при прошивке питается сам — от Li-Po на крокодилах к J2 или 5 В на J1. Такая связка ещё не проверялась.

## Приложение (Flutter)

Flutter 3.44+, Android SDK 36, JDK 17+; для iOS — Xcode (проверено с 27.2), плагины через Swift Package Manager, CocoaPods не нужен. Сборка, тесты и известная ошибка `flutter build ios --simulator` с Xcode 27 — в [app/README.md](../app/README.md#сборка).

## Что установлено (проверено 2026-11-09, приложение — 2026-11-16)

| Инструмент | Версия | Где |
|---|---|---|
| KiCad | 10.0.8 | `/Applications/KiCad`, `kicad-cli` в PATH |
| nrfutil | 9.0.0 | `/opt/homebrew/bin/nrfutil`, плагины sdk-manager, device |
| nRF Connect SDK + toolchain | v3.4.2 и v2.8.0 | через `nrfutil sdk-manager`; прошивка на v3.4.2 (D-32); v2.8.0 ставился для Everytag и не используется |
| SEGGER J-Link | 9.92 | `/Applications/SEGGER/JLink`, `JLinkExe` в `/usr/local/bin` |
| probe-rs | 0.32 | поддерживает nRF54L15 |
| dtc, poppler | brew | |
| Flutter | 3.44.6 stable | для `app/` |
| Xcode | 27.2 | сборка iOS |
| Android SDK | платформы 36 и 37 | `~/Library/Android/sdk` |
| JDK для Android | OpenJDK 21 | сборка `flutter build apk` |
| VS Code | nRF Connect extension pack | |

Casks `kicad` и `segger-jlink` вызывают `sudo` и требуют ввода пароля в терминале, автоматизировать это нельзя.
