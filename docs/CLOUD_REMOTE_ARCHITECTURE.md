# Архитектура и Роадмап: AMR Cloud Remote (`remote.amraudio.app` & Self-Hosted)

Инженерная спецификация облачного удаленного управления **AMR — Audio & Music Remote** через единую HTTPS PWA (`https://remote.amraudio.app` или Self-Hosted инстанс) со сквозным шифрованием (**Zero-Knowledge E2EE**), бесшовным локальным ускорителем (**Direct LAN WebRTC**), разделением нескольких пользователей на одном аккаунте, гранулярным RBAC и полноценным Headless-администрированием.

---

## Оглавление

1. [Архитектурные инварианты](#1-архитектурные-инварианты)
2. [Топология системы и маршрутизация трафика](#2-топология-системы-и-маршрутизация-трафика)
3. [Модель идентификации: Мульти-Юзер и Мульти-Девайс на одном аккаунте](#3-модель-идентификации-мульти-юзер-и-мульти-девайс-на-одном-аккаунте)
4. [Матрица ролей, доступов и сетевого контекста (`RBAC`)](#4-матрица-ролей-доступов-и-сетевого-контекста-rbac)
5. [Безопасность, криптопротокол `E2EE` и модель угроз](#5-безопасность-криптопротокол-e2ee-и-модель-угроз)
6. [Одновременная работа множества устройств и разрешение конфликтов](#6-одновременная-работа-множества-устройств-и-разрешение-конфликтов)
7. [Облачная инфраструктура (Cloudflare Worker + Durable Objects) и Self-Hosted](#7-облачная-инфраструктура-cloudflare-worker--durable-objects-и-self-hosted)
8. [Хирургическая интеграция в кодовую базу Swift и Web PWA](#8-хирургическая-интеграция-в-кодовую-базу-swift-и-web-pwa)
9. [Инженерный Роадмап реализации (Этапы 1–5)](#9-инженерный-роадмап-реализации-этапы-15)

---

## 1. Архитектурные инварианты

1. **Строго управление домашним трактом (без облачного аудиостриминга)** — аудиопоток всегда воспроизводится локально на Mac mini в режиме `100% Bit-Perfect Passthrough` или через `64-Bit Studio DSP` (`DSD256 DoP` / `HQ PCM NOS 768 kHz`) напрямую на внешний USB ЦАП или локальный `BluOS / DLNA` стример.
2. **Zero-Account & Zero-Knowledge Relay** — облачный релей не содержит базы пользователей, логинов, паролей или email-адресов и технически видит только слепой шифротекст `AES-256-GCM`.
3. **Нулевое потребление в простое (`~0% CPU` на Mac, `$0` в облаке)** — пока ни один удаленный пульт не открыт, Mac mini не отправляет телеметрию в туннель (`0 байт/с`), а облачная комната спит в режиме **WebSocket Hibernation** с обработкой keepalive-пингов на уровне C++ рантайма Cloudflare без пробуждения JS-кода.
4. **Аппаратная и акустическая безопасность** — сетевой контекст (`Direct LAN` vs `Cloud WAN`) жестко ограничивает скачки громкости внешнего усилителя (`Rotel / Hegel / NAD / Denon / Lyngdorf`), блокирует удаленный запуск розового шума `Room Auto-PEQ` и запрещает root-эскалацию прав из внешней сети.
5. **Нулевые внешние зависимости в `Package.swift`** — на стороне macOS используются исключительно системные фреймворки Apple (`CryptoKit`, `Network`, `Security`, `Foundation`) без сторонних SDK и без всплывающих окон связки ключей macOS Keychain (`AppSecretStore` на `AES-256-GCM`).

---

## 2. Топология системы и маршрутизация трафика

```text
┌──────────────────────────────────────────────────────────────────────────────────────┐
│                    📱 Единая HTTPS PWA (https://remote.amraudio.app)                  │
│                                                                                      │
│  • OLED UI + Multi-Host свитчер ("Гостиная Mac mini" ↔ "Кабинет Mac Studio")         │
│  • Headless Owner Admin UI + Свитчер плейлистов ("Медиатека Mac" ↔ "Мои Family")     │
│  • WebCrypto E2EE (P-256 ECDH + HKDF-SHA256 + AES-256-GCM)                           │
│  • IndexedDB Non-Extractable Device Key (ECDSA P-256, extractable: false)            │
│  • Service Worker (sw.js): перехват /api/artwork/* и /api/booklet/* в E2EE + Cache   │
└───────────────────────────┬─────────────────────────────────────────┬────────────────┘
                            │                                         │
   (1) Холодный старт и WAN │ E2EE поверх WSS                         │ (2) Дома в Wi-Fi (< 1 мс)
       (~25–45 мс RTT)      ▼                                         ▼     Make-Before-Break апгрейд
         ┌─────────────────────────────────────────┐                  │     в прямой UDP/DTLS WebRTC
         │ ☁️ Один Cloudflare Worker (или Docker)   │                  │     (0 байт через облако)
         │  • Workers Static Assets (CDN статики)  │                  │
         │  • Durable Object AMRRelayRoom          │                  │
         │  • WebSocket Hibernation + Auto-Ping    │                  │
         └────────────────────┬────────────────────┘                  │
                              │ Постоянный исходящий WSS              │
                              │ (без проброса портов и белого IP)     │
                              ▼                                       ▼
┌──────────────────────────────────────────────────────────────────────────────────────┐
│                                🖥 Mac mini (AMRMac)                                   │
│                                                                                      │
│  ┌──────────────────────────┐          ┌──────────────────────────────────────────┐  │
│  │ AMRCloudRelayClient      │─────────►│ CryptoKit E2EE + Virtual Session Router  │  │
│  ├──────────────────────────┤          └─────────────────────┬────────────────────┘  │
│  │ AMRWebRTCLanServer       │────────────────────────────────┘                       │
│  │ (ICE-Lite + DTLS + SCTP) │                                │                       │
│  └──────────────────────────┘                                ▼                       │
│  ┌────────────────────────────────────────────────────────────────────────────────┐  │
│  │ WebSocketServer + ClientDeviceManager + AMRUserProfileManager                  │  │
│  │  • RBAC (Owner / Member / Kiosk / Guest) + Обязательный WAN 6-Digit PIN        │  │
│  │  • Системный AppleMusicUserToken + Изолированные слоты Apple Music Family      │  │
│  │  • Cloud Volume Guard • WAN Pink Noise Lock • Optimistic Queue Revision        │  │
│  └────────────────────────────────────────────────────────────────────────────────┘  │
└──────────────────────────────────────────────────────────────────────────────────────┘
```

---

## 3. Модель идентификации: Мульти-Юзер и Мульти-Девайс на одном аккаунте

Для поддержки семейного и студийного использования одного тракта (несколько людей на одном аккаунте Mac mini + несколько устройств у каждого человека) вводится 4-уровневая иерархия сущностей:

```text
[AMRHostNode] (1 физический Mac = 1 уникальный самосертифицирующийся server_id)
   │
   ├──► [AMRUserProfile: "Кирилл" | role: owner]
   │       ├──► [ClientDeviceRecord: "iPhone 16 Pro"]  ──► (Session: Cloud WAN 5G)
   │       └──► [ClientDeviceRecord: "MacBook Pro"]    ──► (Session: Direct LAN WebRTC)
   │
   ├──► [AMRUserProfile: "Анна" | role: member | Family Token Slot]
   │       ├──► [ClientDeviceRecord: "iPhone 15"]      ──► (Session: Direct LAN WebRTC)
   │       └──► [ClientDeviceRecord: "iPad Air"]       ──► (Offline)
   │
   ├──► [AMRUserProfile: "Гостиная" | role: kiosk]
   │       └──► [ClientDeviceRecord: "Wall iPad / TV"] ──► (Session: LAN-only, Cloud запрещен)
   │
   └──► [AMRUserProfile: "Вечеринка" | role: guest | TTL: 6h]
           ├──► [ClientDeviceRecord: "Гость #1"]       ──► (Session: Party Queue Mode)
           └──► [ClientDeviceRecord: "Гость #2"]       ──► (Session: Party Queue Mode)
```

### 3.1. Общий системный аккаунт Apple Music без передачи пароля Apple ID
* На headless Mac mini запущен один экземпляр `Music.app` под основным Apple ID. Владелец (`Owner`) один раз привязывает системный `AppleMusicUserToken` (хранится зашифрованным в `AppSecretStore` на Mac и никогда не отдается клиентам).
* Резидентам (`Member`), комнатным панелям (`Kiosk`) и гостям (`Guest`) **не нужно входить в хозяйский Apple ID** на своих устройствах: все запросы к каталогу, AI-курация (`NativeMusicCuratorService`) и воспроизведение выполняются самим Mac.
* Перезапись системного `AppleMusicUserToken` (`set_user_token`) жестко ограничена уровнем `Owner + Direct LAN`, исключая случайную поломку синхронизации со стороны гостевых или семейных браузеров.

### 3.2. Персональный слот Apple Music Family для роли `Member`
* Каждый профиль `AMRUserProfile` с ролью `Member` имеет опциональный изолированный слот в `AppSecretStore` (`profile.music_token.<userId>`).
* Член семьи с собственной подпиской (или местом в *Apple Music Family*) может авторизовать свой личный `Music-User-Token` через MusicKit JS в PWA.
* Во вкладке **Playlists** у такого пользователя появляется переключатель **`Общая медиатека Mac` ↔ `Мои плейлисты`**:
  * Чтение списка личных плейлистов (`/v1/me/library/playlists`) и их треков идет с использованием персонального токена профиля.
  * Воспроизведение выбранных треков выполняется через штатный zero-pollution буфер `PlaybackRouter` в `Bit-Perfect ALAC / Hi-Res` **без добавления треков в медиатеку владельца Mac и без затрагивания системного токена**.

### 3.3. Изоляция персонального контекста и Multi-Host
* У каждого `AMRUserProfile` изолированы собственные закрепленные `★ Favorite Vibes` (`pinnedPrompts`), история AI-промптов и недавних поисков, а элементы очереди несут метку автора (`added_by: "Анна"`).
* Приватные ключи самого узла (`HostIdentityKey`, `HostStaticKemKey`) хранятся строго локально на конкретном Mac и **не синхронизируются через iCloud Drive**, чтобы компрометация одного компьютера не затрагивала другие серверы владельца. В шапке PWA доступен переключатель между всеми привязанными Mac (*Дом*, *Офис*, *Дача*).

---

## 4. Матрица ролей, доступов и сетевого контекста (`RBAC`)

Итоговое разрешение на выполнение любой команды вычисляется на Mac как пересечение трех политик:

```text
Allow(cmd) = RolePolicy(profile.role) AND DeviceFlags(device) AND ContextGate(LAN vs Cloud WAN)
```

| Действие / Ресурс | `Owner` | `Member` | `Kiosk / TV` | `Guest` | Правило для `Cloud WAN` (вне дома) |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **Просмотр статуса, сигнала, очереди и буклетов** | ✅ | ✅ | ✅ | ✅ | Фоновый `60 fps` RTA отключен (экономия трафика) |
| **Транспорт (`Play / Pause / Next / Seek`) и запуск альбомов** | ✅ | ✅ | ✅ | ⚙️ По режиму | Только при `allowCloudAccess == true` |
| **Пополнение очереди (`Add to Queue`), поиск, AI Wave** | ✅ | ✅ | ✅ | ✅ (с rate-limit) | Разрешено |
| **Личный слот Apple Music Family (`Мои плейлисты`)** | ✅ | ✅ | ❌ | ❌ | Токен пишется только в изолированный слот своего `userId` |
| **Управление громкостью (вкл. TCP усилители `Rotel/Hegel/...`)** | ✅ | ✅ | ✅ | ❌ | **`Cloud Volume Guard`**: запрет прыжка `> +10%` за команду + потолок `maxCloudVolumeCap` |
| **Переключение готовых DSP-пресетов и `Late-Night DRC`** | ✅ | ⚙️ Флаг девайса | ⚙️ Флаг девайса | ❌ | Разрешено по флагу устройства |
| **Выбор физического ЦАПа / `Exclusive Hog Mode`** | ✅ | ❌ | ❌ | ❌ | По умолчанию выключено из `Cloud WAN` |
| **Замер акустики комнаты (`Room Auto-PEQ` розовый шум)** | ✅ | ❌ | ❌ | ❌ | **Всегда жестко заблокировано из `Cloud WAN`** |
| **Удаление из общей медиатеки / общих плейлистов Mac** | ✅ | ❌ | ❌ | ❌ | Только `Owner` при `allowLibraryModification == true` |
| **Headless Admin: профили, права, QR-инвайты, `Kill Switch`** | ✅ | ❌ | ❌ | ❌ | **Разрешено из `Cloud WAN` для `Owner`** |
| **Root-операции: выдача роли `Owner`, смена мастер-токена Apple ID** | ✅ | ❌ | ❌ | ❌ | **Строго только из `Direct LAN` или окна настроек macOS** |
| **Вход через облачный релей (`allowCloudAccess`)** | ✅ | ✅ (отключаемо) | ❌ (`LAN-only`) | ⚙️ По инвайту (`TTL`) | Настенные панели и ТВ физически отрезаны от облака |

---

## 5. Безопасность, криптопротокол `E2EE` и модель угроз

### 5.1. Самосертифицирующийся `server_id` (защита комнаты от захвата без аккаунтов)
При активации Cloud Remote Mac генерирует две ключевые пары в `AppSecretStore`:
1. **`HostIdentityKey` (`Ed25519`)**:
   * Идентификатор сервера вычисляется детерминированно: `server_id = "amr_" + base32(SHA256(Ed25519_pub)[0..<16])`.
   * При подключении к `wss://remote.amraudio.app/v1/host?s=<server_id>` Durable Object отправляет случайный `32-byte challenge` + `timestamp`. Mac отвечает публичным ключом и подписью `Ed25519(challenge || server_id)`.
   * Релей проверяет совпадение хеша ключа с `server_id` и валидность подписи. Занять чужой `server_id` невозможно без приватного ключа Mac, при этом на стороне облака не требуется хранение учетных записей.
2. **`HostStaticKemKey` (`ECDH P-256`)**:
   * Статический ключ сквозного шифрования Mac. Стандарт `P-256` выбран для 100% аппаратной совместимости `WebCrypto` (`crypto.subtle`) со всеми браузерами, включая старые настенные iPad (iOS 15/16) и ТВ-панели.

### 5.2. Двухфакторный Pairing: `#fragment` пиннинг + обязательный 6-значный `WAN Pairing PIN`
1. **Генерация ролевого инвайта**: `Owner` выпускает ссылку (на Mac или из Headless-админки на своем телефоне) с целевой ролью, `TTL = 15 минут` и `maxUses = 1` для личных устройств (либо многоразовый с `TTL` сессии для `Guest Party Mode`):
   ```text
   https://remote.amraudio.app/#s=amr_6x9k2m...&i=<256bit_invite>&k=<base64url(HostStaticPubKey)>&r=<optional_custom_relay>
   ```
2. **Невидимость секретов для облака и защита от MITM**:
   * Всё содержимое после `#` (**URL Fragment**) никогда не передается браузером по HTTP ни на сервер статики, ни на релей.
   * Клиент сохраняет и жестко пиннит `HostStaticPubKey` (`k`) для данного `server_id`. Попытка подмены ключа на релее приводит к немедленному обрыву хендшейка.
3. **Обязательный 6-значный `WAN Pairing PIN`**:
   * При погашении любого `Owner` или `Member` инвайта через `Cloud WAN` (например, при пересылке ссылки родственнику в мессенджере) устройство переводится в карантин `pending_wan_pin = true`.
   * Mac генерирует криптостойкий 6-значный код (`SecRandomCopyBytes`, `TTL = 10 мин`, не более `5` неверных попыток ввода — при исчерпании сгорают и сессия, и инвайт), отображает его в меню-баре / окне настроек macOS и **отправляет live-уведомлением на уже авторизованные `Owner`-смартфоны**.

### 5.3. Неизвлекаемый ключ устройства (`Non-Extractable Key`) и `Channel Binding`
1. При первой привязке PWA генерирует пару ключей `crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, false, ["sign"])` с флагом **`extractable: false`** и сохраняет нативный объект `CryptoKey` в `IndexedDB`.
2. Экспортировать приватный ключ в виде байтов невозможно даже из JS-контекста самой страницы (защита от клонирования устройства при краже `localStorage` или XSS).
3. В каждом соединении команда `register_device` подписывает `TranscriptHash` текущей E2EE-сессии:
   ```text
   Sig = ECDSA_Sign_DevicePrivKey("amr-auth-v1|" + server_id + "|" + hex(TranscriptHash))
   ```
   Перехваченный пакет авторизации криптографически непригоден для любого другого соединения (**Perfect Forward Secrecy + Channel Binding**).

### 5.4. Сессионный E2EE-хендшейк и конвейер кадров
```text
📱 Клиент (PWA)                     ☁️ Релей (Durable Object)               🖥 Mac (AMR Host)
      │                                         │                                   │
      │─── 1. WSS /v1/client?s=amr_6x9k... ────►│─── ctrl: peer_join(p_42) ────────►│
      │─── 2. [p_42] ClientHello(EphPub_C) ────►│─── [p_42] ClientHello ───────────►│
      │                                         │     ECDH(Eph_M, Eph_C) ||         │
      │                                         │     ECDH(Static_M, Eph_C)         │
      │                                         │     HKDF-SHA256 -> K_c2m, K_m2c   │
      │◄── 3. [p_42] ServerHello(EphPub_M, ─────│◄── [p_42] ServerHello ────────────│
      │       AEAD_m2c[TranscriptProof])        │                                   │
      │                                         │                                   │
      │ [Проверка пиннинга StaticPub_M из #k]   │                                   │
      │                                         │                                   │
      │═══ 4. AEAD_c2m(seq=1): register_device + ECDSA_Sign(TranscriptHash) ═══════►│
      │◄══ 5. AEAD_m2c(seq=1): device_auth_status + PlayerSnapshot (или WAN PIN) ═══│
      │                                         │                                   │
      │    (Если за 5 сек пир не авторизовался:)│◄── ctrl: kick_peer(p_42) ─────────│
      │◄── Close 4403 + IP Rate-Limit ──────────│                                   │
```

* **Раздельные однонаправленные ключи**: `K_client_to_mac != K_mac_to_client` (исключает атаку отражением пакетов обратно отправителю).
* **Защита от Replay и перестановки**: 96-битный `AES-GCM Nonce` формируется из 32-битного префикса направления и строго монотонного 64-битного `seq`; в `AAD` включаются `version || server_id || peer_id || direction`.
* **Слепое туннелирование обложек и буклетов**: Service Worker (`sw.js`) перехватывает локальные запросы `/api/artwork/*` и `/api/booklet/*`, запрашивает их через E2EE-канал чанками по `64 КБ` и сохраняет в `CacheStorage`. Каталожные обложки и видео `*.mzstatic.com` загружаются браузером напрямую с CDN Apple.

### 5.5. Сводная матрица угроз и контрмер

| Вектор угрозы | Архитектурная защита |
| :--- | :--- |
| **Компрометация / прослушка Cloudflare или VPS релея** | Двойной `ECDH` + пиннинг `HostStaticPubKey` из `#fragment` + `AES-256-GCM` + туннелирование `/api/*` через `sw.js`. Релей видит только зашифрованные байты. |
| **Перехват инвайт-ссылки в чужом чате** | Одноразовый токен (`maxUses = 1`, `TTL 15 мин`) + обязательный 6-значный `WAN Pairing PIN` (с лимитом `5` попыток) при подключении извне LAN. |
| **Кража `localStorage` / попытка клонирования девайса** | Неизвлекаемый `CryptoKey` (`extractable: false`) в `IndexedDB` + подпись одноразового `TranscriptHash` сессии. |
| **Захват чужого `server_id` или DDoS комнаты** | Доказательство владения `server_id` подписью `Ed25519`, лимит `<= 16` клиентов на комнату, `<= 128 КБ` на фрейм и 5-секундный таймер отстрела `kick_peer`. |
| **Перехват локального WebRTC в публичном/отельном Wi-Fi** | Обмен SDP `offer/answer`, `ice-pwd` и `SHA-256 fingerprint` самоподписанного DTLS-сертификата происходит **строго внутри уже установленного E2EE-туннеля**. |
| **Эскалация привилегий со смартфона в WAN** | Выдача роли `Owner` другому профилю и замена системного `AppleMusicUserToken` заблокированы для `Cloud WAN` даже у самого `Owner` (требуется `Direct LAN` или физический доступ к Mac). |
| **Потеря смартфона / бывший гость** | Мгновенный `Kill Switch` на Mac или из Headless-админки телефона `Owner` рвет все `LAN` и `Cloud` сессии устройства и ставит `revokedAt`. Гости отключаются по `expiresAt`. |
| **Случайный свайп громкости до 100% в кармане по LTE** | `Cloud Volume Guard` отклоняет разовые прыжки вверх `> +10%` (убавление вниз работает мгновенно без ограничений!), держит потолок `maxCloudVolumeCap` и блокирует розовый шум `Room Auto-PEQ`. |

---

## 6. Одновременная работа множества устройств и разрешение конфликтов

1. **Бесшовный мультипуть `Make-Before-Break` (`Cloud Relay ↔ Direct LAN WebRTC`)**:
   * При открытии PWA сначала мгновенно (`~30–45 мс`) поднимается E2EE-соединение через релей — интерфейс сразу готов к работе.
   * Параллельно внутри E2EE-канала проходит сигналинг `WebRTC DataChannel` (`ICE-Lite` на Mac без внешних библиотек и без Let's Encrypt сертификатов, что полностью обходит запрет *Mixed Content* и фильтры *DNS Rebinding* на домашних роутерах).
   * Если клиент находится дома в локальной сети, сессия прозрачно переключается на прямой `UDP/DTLS` канал (`< 1 мс` RTT, `0` байт через облако). При выходе из дома на 5G/LTE транспорт без потери состояния возвращается на `Cloud Relay`.
2. **Адаптивный профиль вещания (`Per-Peer Fanout`)**:
   * Пиры `Direct LAN` получают полный поток событий и `60 fps` 32-полосный RTA-спектр.
   * Пиры `Cloud WAN` получают коалесцированные срезы состояния (не чаще `4–5 Гц` при быстром изменении громкости/позиции) и `0` фонового RTA-трафика. Пока список `cloudPeers` пуст, Mac отправляет в туннель `0` пакетов.
3. **Защита очереди при параллельных кликах (`Optimistic Queue Revision`)**:
   * Каждый трек в очереди получает стабильный `queue_item_uid`, а состояние очереди — монотонный `queue_revision: UInt64`. Команды перемещения и удаления работают по `queue_item_uid`, исключая гонки индексов при одновременном управлении с нескольких телефонов.
4. **Защита CarPlay и AirPods вне дома (`WAN Lock Screen Guard`)**:
   * Настройка удержания системного экрана блокировки iOS (`silentAudioEl` + `MediaSession`) по умолчанию работает в режиме **`Только дома (Direct LAN)`**. При переходе на `Cloud WAN` PWA автоматически освобождает аудиофокус iOS, чтобы не перебивать звук в автомобиле (**CarPlay**) или наушниках (**AirPods**).

---

## 7. Облачная инфраструктура (Cloudflare Worker + Durable Objects) и Self-Hosted

1. **Единый Cloudflare Worker на `remote.amraudio.app`**:
   * **Статика PWA**: встроенный механизм **Workers Static Assets** бесплатно раздает сборку `AMRMac/Web` напрямую с глобального CDN Cloudflare на том же домене `remote.amraudio.app` (единый origin упрощает `CSP`, `Service Worker` и идентичен Self-Hosted конфигурации).
   * **Маршрутизация комнат**: класс `AMRRelayRoom` на базе **Durable Objects (`new_sqlite_classes`)** с **WebSocket Hibernation API**.
   * **Сохранение состояния при гибернации**: метаданные подключенных сокетов (`role`, `peerId`, `connectedAt`, `authenticatedByHost`) сохраняются через `ws.serializeAttachment(...)` и теги `this.ctx.acceptWebSocket(ws, [...])`, позволяя мгновенно маршрутизировать кадры при пробуждении изолята без обращений к БД.
   * **Нулевая тарификация простоя**: `this.ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"))` обрабатывает keepalive-пинги без пробуждения Durable Object (`$0/мес` на Free-плане для старта и `$5/мес` на Workers Paid для продакшена на тысячи серверов).
   * **STUN без платного TURN**: локальный WebRTC соединяется по прямым LAN-кандидатам без внешних серверов; для пробития простых NAT используется бесплатный `stun:stun.cloudflare.com:3478`, а роль универсального фоллбэка выполняет сам WebSocket-релей.
2. **Self-Hosted поставка**:
   * Открытый автономный сервер (`Dockerfile` на базе `Bun` / `Node` ~150 строк без внешних СУБД), реализующий идентичный протокол `/v1/host` и `/v1/client` + раздачу статики `Web/` для размещения на собственном мини-ПК, NAS или VPS за `Caddy` / `Nginx`.

---

## 8. Хирургическая интеграция в кодовую базу Swift и Web PWA

* **Нулевой рефакторинг бизнес-логики экшенов на Mac**: все 35+ обработчиков команд в `WebSocketServer+*Actions.swift` сходятся в две финальные точки отправки в `WebSocketServer+Broadcast.swift`: `sendText(_:to:)` и `sendBinary(_:to:)`. Регистрация виртуальных сессий (`virtualPeers`) на этом уровне позволяет подключить `AMRCloudRelayClient` и `AMRWebRTCLanServer` **без переписывания 114 мест вызова и с сохранением всех 410+ существующих `XCTest`**.
* **Активация строго по желанию пользователя (`Opt-In`)**: тумблер **Cloud Remote** в настройках macOS по умолчанию выключен (`Off`), сохраняя 100% автономный локальный режим AMR из коробки до явного включения владельцем.

---

## 9. Инженерный Роадмап реализации (Этапы 1–5)

| Этап | Модули | Ключевые результаты и критерии приемки |
| :--- | :--- | :--- |
| **Этап 1: Multi-User, RBAC, Family-слоты & Safety Guards** | `AMRUserProfile.swift`, `ClientDeviceRecord.swift`, `ClientDeviceManager`, `MusicKitManager+Playlists.swift` | 1. Профили `Owner / Member / Kiosk / Guest`, миграция `v3.0` девайсов в `Owner`, изоляция `★ Favorite Vibes` и `added_by` в очереди.<br>2. Изолированный слот `Music-User-Token` для `Member` (*Apple Music Family*) + защита системного `set_user_token` и выдачи `Owner` (`Owner + Direct LAN`).<br>3. Одноразовые ролевые инвайты, обязательный 6-значный `WAN Pairing PIN` (`<= 5` попыток), проверка `ECDSA P-256 Channel Binding`, `Cloud Volume Guard` и блок розового шума из WAN.<br>✅ *Приемка:* полный набор unit-тестов RBAC, миграции, брутфорса PIN и лимитов громкости. |
| **Этап 2: Криптодвижок E2EE, Виртуальные пиры & `AMRCloudRelayClient`** | `Server/CloudRelay/*`, `WebSocketServer`, `Server/Actions/WebSocketServer+AdminActions.swift` | 1. Генерация `HostIdentityKey (Ed25519)` и `HostStaticKemKey (P-256)` в `AppSecretStore`.<br>2. Сессионный 1-RTT протокол `ECDH + HKDF-SHA256 + AES-256-GCM` со счетчиками `seq`.<br>3. Подключение `virtualPeers` к `WebSocketServer`, коалесценция WAN-событий, 5-сек таймер `kick_peer`, бинарный `http_rpc` мост обложек/буклетов и Headless Admin API.<br>4. Исходящий `AMRCloudRelayClient` с `NWPathMonitor` и авто-реконнектом после сна Mac.<br>✅ *Приемка:* интеграционные тесты шифрования, чанкинга обложек и отсечения неавторизованных пиров. |
| **Этап 3: Облачный релей `CloudRelay/` & Self-Hosted Docker** | `CloudRelay/wrangler.jsonc`, `src/relay-room.ts`, `self-hosted/Dockerfile`, `.github/workflows` | 1. Воркер `remote.amraudio.app` (`Workers Static Assets` + Durable Object `AMRRelayRoom` с WebSocket Hibernation, `setWebSocketAutoResponse`, `serializeAttachment` и проверкой `Ed25519` `server_id`).<br>2. Автономный Docker-образ для Self-Hosted инсталляций + CI/CD пайплайн деплоя.<br>✅ *Приемка:* тесты гибернации DO, защиты от угона `server_id` и нагрузочных лимитов. |
| **Этап 4: Единая HTTPS PWA, Headless Admin & macOS Settings UI** | `Web/src/js/*`, `Web/sw.js`, `UI/Settings/SettingsWindow+*` | 1. Модуль `WebCrypto` E2EE, пиннинг `#k=...`, генерация `extractable: false` ключей в `IndexedDB`, мульти-серверный свитчер и модалка `WAN Pairing PIN`.<br>2. Headless-админка `Owner` на смартфоне (профили, права, ролевые QR-инвайты, `Kill Switch`) и переключатель личных плейлистов *Apple Music Family* у `Member`.<br>3. Перехват `/api/artwork/*` и `/api/booklet/*` в `sw.js` поверх E2EE + `CarPlay / AirPods WAN Lock Screen Guard`.<br>4. Карточка **Cloud Remote** и настройки ролей/облака в нативном `SettingsWindow` на Mac.<br>✅ *Приемка:* E2E-тесты привязки, семейных плейлистов, админки и кэширования буклетов. |
| **Этап 5: Прямой локальный ускоритель `Direct LAN WebRTC`** | `Server/WebRTC/*`, `Web/src/js/*` | 1. Нативный чистый Swift-стек `ICE-Lite STUN` + локальный UDP/DTLS демультиплексор поверх `NWListener(using: .dtls)` + компактный `SCTPDataChannelEngine`.<br>2. Автоматический фоновый апгрейд `Cloud Relay → Direct LAN WebRTC` (`Make-Before-Break`) дома (`< 1 мс` RTT, `60 fps` RTA, `0` облачного трафика) и бесшовный фоллбэк на `Cloud Relay` при выходе на LTE/5G.<br>✅ *Приемка:* стресс-тесты переключения `Wi-Fi ↔ 5G` на живом воспроизведении и замер `Room Auto-PEQ` с iPhone по HTTPS. |
