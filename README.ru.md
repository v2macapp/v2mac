<p align="center"><img src="docs/images/banner.jpg" alt="V2Mac — нативный клиент Xray-core для macOS с поддержкой VLESS, VMess, Trojan, Shadowsocks и Hysteria2" width="720"></p>

<h1 align="center">V2Mac</h1>

<p align="center"><b>Нативный клиент Xray-core и V2Ray для macOS.</b><br>
VLESS, REALITY, VMess, Trojan, Shadowsocks, Hysteria2 и WireGuard в быстром приложении для строки меню на SwiftUI для Apple Silicon / Intel.</p>

<p align="center">
  <a href="https://github.com/v2macapp/v2mac/releases/latest"><img src="https://img.shields.io/github/v/release/v2macapp/v2mac?label=release&color=0A84FF" alt="Последний релиз"></a>
  <a href="https://github.com/v2macapp/v2mac/releases"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fv2macapp%2Fv2mac%2Fbadges%2Fdownloads.json" alt="Загрузки"></a>
  <a href="https://github.com/v2macapp/v2mac/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/v2macapp/v2mac/ci.yml?branch=main&label=CI" alt="Статус CI"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple" alt="macOS 14 или новее">
  <img src="https://img.shields.io/badge/architecture-arm64%20%7C%20x86__64-555555" alt="Apple Silicon / Intel">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/v2macapp/v2mac?color=blue" alt="Лицензия GPL-3.0"></a>
  <a href="https://github.com/v2macapp/v2mac/stargazers"><img src="https://img.shields.io/github/stars/v2macapp/v2mac?style=flat&color=FFCC00" alt="Звёзды на GitHub"></a>
</p>

<p align="center"><a href="https://github.com/v2macapp/v2mac/releases/latest/download/V2Mac.dmg"><img src="docs/images/download-apple-silicon.svg" alt="Download V2Mac for Apple Silicon" width="300"></a> <a href="https://github.com/v2macapp/v2mac/releases/latest/download/V2Mac-Intel.dmg"><img src="docs/images/download-intel.svg" alt="Download V2Mac for Intel" width="300"></a></p>

<p align="center"><a href="README.md">English</a> | <a href="README.fa.md">فارسی</a> | <a href="README.zh.md">简体中文</a> | <a href="README.zh-Hant.md">繁體中文</a> | Русский | <a href="README.de.md">Deutsch</a></p>

<p align="center">
  <a href="#установка">Установка</a> ·
  <a href="#возможности">Возможности</a> ·
  <a href="https://v2macapp.github.io"><b>Сайт</b></a> ·
  <a href="https://github.com/v2macapp/v2mac/wiki/ru-Home"><b>Документация</b></a> ·
  <a href="#сборка-из-исходников">Сборка</a>
</p>

<p align="center"><img src="docs/images/screenshots/server-browsing.gif" alt="Главное окно V2Mac: сортировка серверов по задержке, избранное и поиск" width="760"></p>

Вставьте ссылку подписки, выберите сервер — и у вас локальный прокси SOCKS5 + HTTP; или включите режим TUN, чтобы через него шёл весь Mac. V2Mac — бесплатная **альтернатива v2rayN / V2RayX для macOS** с открытым кодом, написанная нативно на SwiftUI с Liquid Glass. Без Electron, без аналитики, без телеметрии.

## Установка

<p align="center"><a href="https://github.com/v2macapp/v2mac/releases/latest/download/V2Mac.dmg"><img src="docs/images/download-apple-silicon.svg" alt="Download V2Mac for Apple Silicon" width="300"></a> <a href="https://github.com/v2macapp/v2mac/releases/latest/download/V2Mac-Intel.dmg"><img src="docs/images/download-intel.svg" alt="Download V2Mac for Intel" width="300"></a></p>

<p align="center"><sub>Не знаете, какой выбрать? Меню Apple → <b>Об этом Mac</b>: строка <b>Чип</b> означает Apple Silicon, <b>Процессор</b> — Intel.</sub></p>

Или установите через **Homebrew** — он сам выберет сборку для вашего Mac:

```sh
brew install --cask v2macapp/tap/v2mac
```

> [!NOTE]
> V2Mac пока не нотаризована, поэтому macOS блокирует первый запуск. Откройте **Системные настройки → Конфиденциальность и безопасность** и нажмите **Всё равно открыть**. Подробнее в [руководстве по установке](https://github.com/v2macapp/v2mac/wiki/ru-Installation).

Дальше V2Mac обновляется сама: загружает только изменившиеся файлы и устанавливает их при выходе. Предыдущие версии — на странице [Releases](https://github.com/v2macapp/v2mac/releases).

### Быстрый старт

1. Нажмите **Add Subscription** и вставьте ссылку.
2. Дважды щёлкните сервер, чтобы подключиться.
3. Укажите в приложениях `127.0.0.1:10808` (SOCKS5 и HTTP) или включите **System Proxy** или **TUN**, чтобы пустить через него весь Mac.

### Требования

| | Apple Silicon | Intel |
|---|:---:|:---:|
| V2Mac (macOS 14 Sonoma или новее) | ✓ | ✓ |
| Поиск серверов в Spotlight (macOS 15 или новее) | ✓ | ✓ |
| Liquid Glass и Пункт управления (macOS 26) | ✓ | ✓ |
| Подсказки доменов Apple Intelligence (macOS 26) | ✓ | — |
| Безопасная песочница (macOS 26) | ✓ | — |

В macOS 14 и 15 вместо Liquid Glass используются стандартные элементы управления.

## Возможности

- **Протоколы:** VLESS (REALITY, XTLS Vision), VMess, Trojan, Shadowsocks, Hysteria2, WireGuard, SOCKS, HTTP и полные JSON-конфиги Xray.
- **Подписки:** автообновление, трафик и срок действия, избранное, импорт по QR и в один щелчок, полный редактор серверов.
- **Подключение:** тесты реальной задержки и скорости, автовыбор сервера, смена сервера без перезапуска, страна выхода в строке меню.
- **Весь Mac:** TUN, системный прокси и kill switch на основе pf.
- **Маршрутизация:** Global, Bypass regions (Иран, Китай, Россия), Rules Only и Direct, плюс правила Proxy / Direct / Block по сайтам и приложениям.
- **Замена Proxifier:** правила для приложений с условиями «Только когда», правила через другой сервер или группу, импорт профилей `.ppx` и живой список соединений.
- **Менеджер прокси:** дополнительные локальные прокси, каждый на своём порту со своим сервером и правилами, для расширения браузера, Telegram или второго браузера.
- **Cloudflare WARP:** как отдельный сервер или в цепочке за вашим.
- **Безопасная песочница (бета):** приложения в мини-ВМ, у каждой свой сервер и без утечек при обрыве; каждое приложение — отдельное приложение Mac. Скачивается только при первом открытии.
- **macOS:** панель в строке меню, Команды, Siri, Spotlight, Пункт управления, виджет на рабочем столе, подсказки доменов Apple Intelligence, Touch ID, уведомления, резервное копирование. Интерфейс доступен на 13 языках.

## Скриншоты

<p align="center"><img src="docs/images/screenshots/main.png" alt="Главное окно V2Mac: группы подписок, задержка и скорость серверов, инспектор и панель подключения" width="760"></p>

<table>
  <tr>
    <td align="center"><img src="docs/images/screenshots/rule-editor-simple.png" alt="Правила" width="380"><br><sub>Правила для приложений и сайтов</sub></td>
    <td align="center"><img src="docs/images/screenshots/connections.png" alt="Окно Connections" width="380"><br><sub>Каждое соединение и его правило</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/images/screenshots/rule-builder-countries.png" alt="Карта стран" width="380"><br><sub>Страны на карте</sub></td>
    <td align="center"><img src="docs/images/screenshots/proxifier-import.png" alt="Импорт профиля Proxifier" width="380"><br><sub>Импорт из Proxifier</sub></td>
  </tr>
</table>

## Документация

**[Вики V2Mac](https://github.com/v2macapp/v2mac/wiki/ru-Home)** описывает всё подробно:

| | |
|---|---|
| [Установка](https://github.com/v2macapp/v2mac/wiki/ru-Installation) | Homebrew, DMG, первый запуск, обновления |
| [Серверы и подписки](https://github.com/v2macapp/v2mac/wiki/ru-Servers-and-Subscriptions) | Добавление, обновление, редактирование, тесты задержки |
| [Подключение](https://github.com/v2macapp/v2mac/wiki/ru-Connecting) | TUN, системный прокси, kill switch, проверка выхода, WARP |
| [Маршрутизация](https://github.com/v2macapp/v2mac/wiki/ru-Routing) | Режимы, окно «Правила», серверы Via, импорт из Proxifier |
| [Соединения](https://github.com/v2macapp/v2mac/wiki/ru-Connections) | Живой список соединений |
| [Безопасная песочница](https://github.com/v2macapp/v2mac/wiki/ru-Sandbox) | Мини-ВМ, приложения песочницы, выходы, магазин |
| [Строка меню и быстрые команды](https://github.com/v2macapp/v2mac/wiki/ru-Menu-Bar-and-Shortcuts) | Панель, клавиатура, Команды, уведомления |
| [Справочник настроек](https://github.com/v2macapp/v2mac/wiki/ru-Settings-Reference) | Все настройки, резервная копия, приватность |
| [Решение проблем и FAQ](https://github.com/v2macapp/v2mac/wiki/ru-Troubleshooting-and-FAQ) | Частые проблемы и вопросы |
| [Известные ограничения](https://github.com/v2macapp/v2mac/wiki/ru-Known-Limitations) | Что покрывает каждый режим, а что нет; как сообщить об уязвимости |

Для защиты от утечек в Chrome используйте V2Mac вместе с [**noleaker**](https://github.com/v2macapp/noleaker), бесплатным расширением того же автора.

## Сборка из исходников

```sh
Scripts/fetch-core.sh
xcodegen generate
xcodebuild -project v2mac.xcodeproj -scheme v2mac -configuration Debug build
```

Для сборки Intel Debug загрузите ядро командой `ARCH=x86_64 Scripts/fetch-core.sh` и добавьте `ARCHS=x86_64` к `xcodebuild`. Для Intel DMG используйте `ARCH=x86_64 Scripts/make-dmg.sh`.

Нужны Xcode 26+ и [XcodeGen](https://github.com/yonaskolb/XcodeGen). Дизайн: [docs/SPEC.md](docs/SPEC.md). Тесты: `cd Packages/V2MacCore && swift test`. Сообщения об ошибках и pull request — в [Issues](https://github.com/v2macapp/v2mac/issues).

## Лицензия

[GPL-3.0](LICENSE). Включает [Xray-core](https://github.com/XTLS/Xray-core) (MPL-2.0); см. [THIRD_PARTY.md](THIRD_PARTY.md).

<p align="center"><sub>Если V2Mac вам помогает, ⭐ поможет другим его найти.</sub></p>
