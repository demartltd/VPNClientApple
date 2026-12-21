# Ядро VPN: Sing-box (мультипротокол) — Demar Proxy (Apple)

Сокращённая версия [`demar_vpn/readme-core.md`](../demar_vpn/readme-core.md) для нативного клиента **iOS 18+ / macOS 15+** (`demar_vpn_apple`).

Целевая версия core: **sing-box 1.14.1**, зафиксированная в [`singbox-version.txt`](singbox-version.txt). Оба build-скрипта и `bundled_version.txt` обязаны использовать эту версию.

Поддерживаемые протоколы (API `protocol` → outbound): **Hysteria2** (`hysteria2`), **Trojan** (`trojan`), **VLESS Reality** (`vless_reality` → type `vless`), **OpenFlux / White List** (`openflux` → local SOCKS sidecar + `socks` outbound).

Документация Sing-box:

- [Hysteria2 outbound](https://sing-box.sagernet.org/configuration/outbound/hysteria2/)
- [Trojan outbound](https://sing-box.sagernet.org/configuration/outbound/trojan/)
- [VLESS outbound](https://sing-box.sagernet.org/configuration/outbound/vless/)
- [SOCKS outbound](https://sing-box.sagernet.org/configuration/outbound/socks/)
- [TUN inbound](https://sing-box.sagernet.org/configuration/inbound/tun/)
- [TLS outbound](https://sing-box.sagernet.org/configuration/shared/tls/) (uTLS / Reality)
- [Multiplex](https://sing-box.sagernet.org/configuration/shared/multiplex/)
- [Dial fields](https://sing-box.sagernet.org/configuration/shared/dial/)
- [DNS rule action](https://sing-box.sagernet.org/configuration/dns/rule_action/)
- [CLI](https://sing-box.sagernet.org/command/)

---

## Идея

Sing-box используется как proxy-core. **Device-wide VPN** строится через **TUN inbound** в `config.json`; маршруты и utun создаёт **Network Extension** (`NEPacketTunnelProvider`), extension запускает Libbox in-process.

Pipeline: `ServerProfile` → [`ProxyProfile`](DemarVPN/Core/Vpn/ProxyProfile.swift) → [`SingBoxConnectPlan`](DemarVPN/Core/Vpn/SingBoxConnectPlan.swift) → [`SingBoxConfigBuilder`](DemarVPN/Core/Vpn/SingBoxConfigBuilder.swift) → `config.json`. Extension мержит runtime-resolved uplink IPv4 в bypass rules перед стартом Libbox; TUN fd создаёт NE platform interface. TUN/DNS/route/NE протокольно-нейтральны — меняется только `proxy` outbound.

Формат config.json соответствует sing-box **1.12+ / 1.14** (legacy DNS `address:` удалён в 1.14):

| Legacy (≤1.11) | Текущий формат |
|----------------|----------------|
| `routing` | `route` |
| `inet4_address` | `address` |
| `inbound.sniff` | `route.rules` → `action: sniff` |
| `outbound: block` | `action: reject` |
| DNS `address: local` | DNS `type: local` |
| `domain_strategy` на outbound | `domain_resolver: { server, strategy }` |
| — | `route.default_domain_resolver` (обязателен с 1.12) |

Проверка: `sing-box check -c config.json` (тесты `SingBoxConfigTests`).

---

## Профили и outbounds

### App model — `ProxyProfile`

[`ProxyProfile`](DemarVPN/Core/Vpn/ProxyProfile.swift) — enum `hysteria2` / `trojan` / `vlessReality` / `openflux`. API key в [`ServerProtocol`](DemarVPN/Core/Models/ServerProfile.swift): `hysteria2` / `trojan` / `vless_reality` / `openflux` (UI `White` / `White List` + `SCK`/`SOCKS`). Parse: [`ServersApi`](DemarVPN/Core/Network/ServersApi.swift). Тестовые HY2: [`TestServers.swift`](DemarVPN/Core/Models/TestServers.swift).

### OpenFlux (White List)

Локальный SOCKS5: **host app** поднимает OpenFlux **in-process** через `liboflux` (`OpenFluxHostProcess` → `OpenFluxNative`, порт `11080`) → Packet Tunnel / Libbox `socks` outbound. Транспорт и URL берутся из `openflux://v1` (`telemost`, для старого кэша ещё `boards`). Старт ждёт SOCKS и `OpenFluxIsConnected`, не блокируя UI: ожидание на detached executor через `Task.sleep`. На iOS нельзя `posix_spawn` (ни в app, ни в NE); `liboflux` рядом с Libbox в одном процессе даёт второй Go runtime и abort — поэтому lib только в host (iOS device + macOS), в туннеле ждём SOCKS. **iOS keep-alive:** пока WL/OpenFlux запущен, host крутит silent `silent.wav` (`UIBackgroundModes=audio`), иначе процесс усыпляется ~30 с и SOCKS мёртв при живом NE. Reconnect / CC: host hook `VpnHostHooks.ensureOpenFluxForReconnect` поднимает SOCKS из sidecar до `startTunnel`. Anti-loop: `telemost.yandex.ru` / `cloud-api.yandex.ru` / `rtc.yandex.net` / `boards.yandex.ru` / `yandex.ru` / `yandex.net` в `bypassHosts`; A-записи резолвятся до `startTunnel`. Пока WL жив, host читает лог liboflux и добавляет публичные IPv4 Telemost/ICE в NE `excludedRoutes` (нужно и на Wi‑Fi, и на LTE: WebRTC UDP иначе попадает в TUN). Строки `[Telemost]` / `[ERROR]` / `[BRIDGE]` пишутся в journal как `[ofx] …` на старте и при таймауте. Apple-сборка liboflux патчит Telemost HTTP/WS на `dialIPv4First` (как Boards). OpenFlux на смене сети не рестартует. Сборка liboflux: `iphoneos/` (`GOOS=ios -tags ios`) + `macosx/` (**pure `GOOS=darwin` без `-tags ios`** — иначе SIGABRT `runtime.raise_trampoline`, golang/go#52299).

| Протокол | App model | Outbound type | Ключевые поля |
|----------|-----------|---------------|---------------|
| Hysteria2 | `Hysteria2Profile` | `hysteria2` | password, tls+alpn h3, optional obfs, up/down_mbps (≥10 floor) |
| Trojan | `TrojanProfile` | `trojan` | password, tls.server_name, `multiplex.enabled` |
| VLESS Reality | `VlessRealityProfile` | `vless` | uuid, flow `xtls-rprx-vision`, tls.utls chrome, tls.reality public_key/short_id |

**VLESS:** bootstrap DNS/route domains = только uplink host (Reality SNI вроде `www.cloudflare.com` — не dial target). Не эмитить `network` / `multiplex` (Vision ∌ mux). Libbox Apple уже с `with_utls`.

### Outbound factories (`SingBoxConnectPlan`)

Один `proxy` outbound + `direct`:

| Outbound | tag | Role |
|----------|-----|------|
| hysteria2 / trojan / vless | `proxy` | route final / DoH detour; `domain_resolver` → `dns-direct` |
| direct | `direct` | bypass |

Pin endpoint / `mergeDirectIPs` целят **`proxy`**.

### API geo-bypass (из `clientConfigJson`)

Servermaster кладёт `route.rule_set` (RU/IR/CN) в `clientConfigJson`. Клиент парсит tags в `ApiBypassRuleSet` (URL на Apple не качается — geosite из бандла).

**Apple dataplane** (не копия Android JSON — нет `VpnService.protect`):

| Источник | Применение |
|----------|------------|
| `geoip-*` | bundled `geoip-*.cidrs.json` → NE `excludedRoutes` (`TunBypassCidrs` в `openTun`) |
| `geosite-*` | bundled `Resources/RuleSets/<tag>.srs` → local `route.rule_set` + DNS → `dns-direct` (UDP `1.1.1.1`); API `url` ignored |
| API `route_exclude_address_set` | **игнор** (no-op под Libbox `platformInterface`) |
| geo*/geosite → `outbound:direct` | **не эмитим** (`ENETUNREACH` внутри TUN) |

`dns-direct` остаётся `type: local`, пока нет geosite bypass; при geosite — UDP `1.1.1.1` + `route_exclude_address` `1.1.1.1/32`. CIDR sidecars — **не** raw dump: coarsen ≤`/20` + lossless aggregate (~9.8k combined vs ~16k raw). Floor `/20` (не `/16`): слепой `/16` invent’ил покрытие дырявых блоков и уводил чужие платформы (в т.ч. Telegram DC) в NE `excludedRoutes` мимо TUN.

### Site-группы TUN (`GET /tun`)

Каталог `sites[]` с API (массив `windows[]` на Apple игнорируется). Disk cache в `SessionCacheStore` рядом с servers (hydrate при старте, UI disk-first). Plus/VIP: свои сайты (`bypassHosts`, Enter / CSV·space → apex host) мержатся с группами в effective bypass. Включённая группа / свой host → `domain_suffix` в DNS → `dns-direct`; A-записи резолвятся на Connect (apex + `www.`) и кладутся в TUN `route_exclude_address` → NE `excludedRoutes` (как geoip). **Не** эмитим `route` → `outbound:direct` для site-hosts — внутри full tunnel на Apple NE это даёт `ENETUNREACH` на en0. Новые CDN IP вне exclude-списка идут в `proxy` и всё равно грузятся. `dns.reverse_mapping=true` оставлен. `route.final` = `proxy`. Free: группы по defaults, ввод своих сайтов disabled (список сохраняется, в bypass не применяется); Plus/VIP — overrides + мастер-тоггл + custom hosts. Применение на следующем Connect.

Группы с `isWhiteList=true`: в обычном режиме — в bypass (мимо TUN); на OpenFlux (`whiteListVpnMode`) — **не** в bypass (через VPN). Классический bypass (`isWhiteList=false`) всегда мимо TUN. Fingerprint включает `wl=`.

**Нельзя:** из‑за site-hosts переключать `dns-direct` на UDP `1.1.1.1` или добавлять `route_exclude` `1.1.1.1/32` — это **только** для geosite. Site-hosts идут в уже существующий `dns-direct` (`local` без geosite).

### Ad block (DNS + route)

Отдельный тоггл в TUN settings. Free: всегда off. Plus/VIP: default **on**, иначе сохранённый выбор пользователя. При on: bundled ads rule-set (`type: local`, tag `geosite-category-ads`, relative `path` к App Group `core_assets`) + DNS и route `action: reject`. Упаковка: ads + geosite-ru/ir/cn → `DemarVPN/Resources/RuleSets/` (локально перед релизом). Runtime — `CoreBundleAssets.ensureRuleSet` / `ensureRuleSets` (bundle → App Group). Новые rule-set — только с релизом приложения (без runtime HTTP). DNS: ads `reject` **раньше** site-bypass `domain_suffix` (иначе bypass `yandex.ru` пропускает `an.yandex.ru` / metrica). Path-реклама на first-party URL (напр. `yandex.ru/ads/...`) DNS не режет. **Не** флипает `dns-direct`. Ads **не** в `plan.bypassRuleSets`. Применение на следующем Connect.

### TUN / DNS / route

| Параметр | Значение | Эффект |
|----------|----------|--------|
| `dns.final` | `dns-remote` | DNS через proxy |
| `dns-remote` | `https` DoH, `detour: proxy` | DNS через proxy |
| `dns-direct` | `local` / UDP `1.1.1.1` | без bypass — Darwin; с geosite — вне TUN |
| PTR | `action: reject` (`drop`) | отсев локальных reverse/DNS-SD floods в NE |
| `experimental.cache_file` | `enabled` + `store_dns` | persist DNS (1.14); local rule-sets from bundle |
| DNS bootstrap | HY2/Trojan: `[tlsServerName, server]`; VLESS: uplink host only | Reality SNI не в bootstrap |
| `strict_route` | `false` (NE) | не конфликтует с excludedRoutes на iOS 26 |
| `stack` | `gvisor` | как первый Hysteria2 (`9f0c3cc`) |
| `dns.optimistic` | `true` | stale-while-revalidate (1.14) |
| UDP NAT | `udp_mapping`/`udp_filtering` = `endpoint_independent`, `udp_nat_max` 4096 | 1.14 fields; `endpoint_independent_nat` no-op |
| `address` | IPv4 `/30` only | IPv4-only TUN |
| `route_address` | v4 `/1` + `/1` | полный IPv4 tunnel |
| AAAA DNS | нет отдельного reject | `strategy: ipv4_only` |
| IPv6 route | late `reject` | как `9f0c3cc` (v6 не в TUN) |
| UDP/443 | `reject` + `method: default` | форс TCP: QUIC-in-QUIC над H2 вешает App Store; bare reject = blackhole |
| Hysteria2 `udp_fragment` | `true` | QUIC/MTU на Apple NE |
| TUN `mtu` | `4064` | Apple utun default; low 1400 cap starved bulk TCP |
| `uplinkDomains` | HY2/Trojan: SNI+host; VLESS: host only | DNS bootstrap + route direct |
| `directIPs` | IPv4 literal или runtime merge | exclude/route bypass |

На Apple endpoint IP сначала исключается из `NEPacketTunnelNetworkSettings`, затем применяется новый config. Hysteria2 (UDP/QUIC) dial'ит uplink напрямую — без TCP hairpin/relay. Libbox Apple уже с `with_quic`.

Старт туннеля: deferred capture (routes пустые) → короткий path wait → `activateTrafficCapture` → `resumeDefaultInterfaceAfterCapture`. После full routes NE path часто остаётся `.unsatisfied` при живом `en0` — **не** ждать satisfied (раньше это давало ~15 с на каждый connect). На iOS 26 pre-capture BSD `connect` к diagnostic mixed inbound даёт `EADDRNOTAVAIL`, поэтому старт **не** гейтится TCP data probe.

### Default interface monitor (NE, iOS + macOS)

Libbox закрывает **все** соединения при пустом default interface (`updateDefaultInterface("", -1)`). Hysteria2 uplink (QUIC/UDP) и long-lived TCP (в т.ч. Telegram MTProto на DC IP literals) умирают с `broken pipe` / `no recent network activity`. Поэтому:

- `activateTrafficCapture` **не** шлёт `.lost` — только hold reports, пока path flapping после full routes.
- После capture **не** `reportFilter.reset()`; `resumeDefaultInterfaceAfterCapture` разрешает first-report при `.unsatisfied` (steady state на iOS после full routes) — live `en0` всегда уходит в libbox, `.lost` — нет.
- Потеря iface **никогда** не форвардится в libbox, пока туннель жив (иначе Hysteria2 + Telegram MTProto → `broken pipe`).
- `DefaultInterfaceReportFilter` — дедуп; pending loss abort'ится.
- `DefaultInterfaceResolver` — **sticky**: пока last-known uplink ещё в candidates, Wi‑Fi↔LTE не rebind'ит libbox. Новый iface — когда sticky ушёл. Если path satisfied, но phys скрыт за TUN — last-known uplink.
- macOS: transient `.unsatisfied` не потеря, пока в `availableInterfaces` есть phys iface.
- `TunnelLifecycle`: soft-restart только после реального empty-phys outage → `pathRecoveredAfterLoss` (≥3s) или смены excluded-маршрутов; `.unsatisfied` при живом `en0` **не** arm'ит recovery (иначе reload убивает MTProto). Wake здоровый туннель не перезапускает.
- `includeAllNetworks` выключен; IPv4-only TUN (`ipv6=off`) — как первый Hysteria2 `9f0c3cc`.
- `excludeAPNs` / `excludeCellularServices` / `excludeLocalNetworks` **no-op** без `includeAllNetworks` ([Apple NE](https://developer.apple.com/documentation/networkextension/nevpnprotocol/excludeapns)) — не выставляем; bypass только через NE `excludedRoutes`.
- Endpoint резолвится до старта NE (`getaddrinfo` ∥ UDP A `1.1.1.1`, затем `8.8.8.8`) и пинится в dial-outbound; site exclude IPs — cache-first + async reapply (не блокируют startTunnel); TLS SNI остаётся доменным; `udp_fragment: true` на Hysteria2.
- `dns-direct: local` — Darwin `getaddrinfo` (ipv4_only). PTR → drop; IPv6 / UDP/443 → reject `method: default` (ICMP/RST → App Store TCP fallback).
- Core log: `log.level=info` + timestamp (UI Share / App Group `core.log`).

Проверка (только iOS): в журнале/core.log ищите `ipv6=off`; App Store без `outbound packet …:443` на apple CDN (только TCP); Telegram ок.

### Postmortem: Telegram iOS infinite refresh (2026-07-21)

Сайт `telegram.org` через VPN работал, приложение — бесконечное обновление. Hysteria2 outbound (server/password/tls/`alpn: h3`) **не** был причиной: он почти не менялся с первого H2 (`9f0c3cc`).

**Симптом в логах (только iOS):** при живом web через `outbound/hysteria2` — **ноль** dials на DC `149.154.*` / `91.108.*` / `2001:b28:*` в `core.log`. Telegram не доходил до IPv4 MTProto через TUN.

**Корневая причина:** Telegram iOS предпочитает **hardcoded DC IPv6**. Web идёт hostname → A → TCP/443 через proxy. Любая поломка IPv6-пути (blackhole / кривой RST / asymmetric NE routes) вешает приложение, пока IPv4 DC даже не пробуется — в core.log тишина по Telegram при работающих сайтах.

| Эксперимент | Результат |
|-------------|-----------|
| ULA + `::/1` + IPv6 **RST** before sniff + AAAA `reject method drop` | Hang. Silent DNS drop → retry ~1s; RST/HE на Apple NE/gvisor не спасал |
| IPv4-only TUN + AAAA REFUSED (`ipv6=off`) | Hang остался — v6 DC на physical (цензура/blackhole), IPv4 DC не dial'ились |
| Dual-stack + **proxy** IPv6 + снятие UDP/443 reject | Hang; DC в логах всё ещё не было |
| `includeAllNetworks=true` + `stack: system` | **Connect fail**: `system`/`mixed` запрещены с includeAll ([sing-tun#25](https://github.com/SagerNet/sing-tun/issues/25)) |
| Откат TUN/route к первому H2 `9f0c3cc` | **Telegram работает** |

**Рабочая формула (зафиксирована):**

- IPv4-only TUN: `172.19.0.1/30`, `route_address` v4 `/1`, `stack: gvisor`, `ipv6=off` в NE
- `includeAllNetworks=false`, `enforceRoutes=false`
- Route: sniff → hijack-dns → UDP/443 reject **`method: default`** → private/direct → reject IPv6 `method: default` → proxy
- DNS: `strategy: ipv4_only`, PTR drop; **без** AAAA drop/REFUSED-экспериментов
- H2: `udp_fragment: true`, pin endpoint; протокол не трогать ради Telegram

**Не повторять:** тянуть IPv6 в TUN «чтобы RST → Happy Eyeballs»; AAAA `method: drop`; `includeAllNetworks` без обязательного `gvisor`; bare UDP/443 `reject` без `method: default` (blackhole → App Store hang); пускать QUIC в H2 (QUIC-in-QUIC → App Store hang); считать багом поля Hysteria2 outbound.

---

## Общий стек (iOS + macOS)

| Компонент | Путь |
|-----------|------|
| Connect plan | `DemarVPN/Core/Vpn/SingBoxConnectPlan.swift` |
| Config builder | `DemarVPN/Core/Vpn/SingBoxConfigBuilder.swift` |
| App Group, пути | `ios/Shared/VpnAppGroup.swift` |
| Connect/disconnect | `ios/Shared/VpnTunnelController.swift` |
| UI VPN API | `DemarVPN/Core/Services/NativeVpnService.swift` |
| Статус NE | `DemarVPN/Core/Services/VpnStatusMonitor.swift` |
| Packet tunnel | `ios/DemarPacketTunnel/PacketTunnelProvider.swift` |

Clash API `127.0.0.1:19090` (`experimental.clash_api`) — Home throughput via extension stream `GET /traffic` → App Group (host не видит localhost Packet Tunnel). На macOS App Sandbox bind этих listener'ов (Clash + diagnostic mixed) требует `com.apple.security.network.server` **только** в `DemarPacketTunnel.entitlements`; host остаётся client-only.

**App Group:** `group.com.demar.adblock`  
**Bundle tunnel:** `com.demar.adblock.packet-tunnel`  
**Журнал (dev):** см. [`readme.md`](readme.md) § Журнал.

Assets: `sing-box` из release + `geoip.db`/`geosite.db` из [sing-geoip](https://github.com/SagerNet/sing-geoip) и [sing-geosite](https://github.com/SagerNet/sing-geosite) (локальная подготовка, не в git).

### macOS

| Компонент | Путь |
|-----------|------|
| Libbox in-process | `ios/Frameworks/Libbox.xcframework` |
| Platform interface | `ios/DemarPacketTunnel/DemarLibboxPlatform.swift` |
| Запуск core | `ios/DemarPacketTunnel/IOSLibboxCore.swift` |

Libbox: stock Apple `build_libbox` tags минус `with_naive_outbound`.

Connect: `NativeVpnService` → `VpnTunnelController` → extension → Libbox (тот же путь, что iOS).

---

## Чеклист интеграции

- [x] `DemarPacketTunnel` + `NativeVpnService`
- [x] Multi-protocol → config (`ProxyProfile`, HY2 / Trojan / VLESS Reality)
- [x] Geo в bundle iOS / macOS
- [x] `AppState` + `VpnStatusMonitor` (iOS + macOS)
- [x] macOS Network Extension + Libbox in-process

---

## Текущее состояние

**iOS:** SwiftUI + Network Extension + App Group + Sing-box config pipeline.  
**macOS:** SwiftUI + Network Extension + Libbox in-process (Apple Silicon).

См. [`readme.md`](readme.md).

---

## macOS/App Store preflight (обязательно)

Для предсказуемого старта `NEPacketTunnelProvider` на macOS:

- Оба App ID (`com.demar.adblock`, `com.demar.adblock.packet-tunnel`) имеют `App Groups` и `Network Extensions (Packet Tunnel Provider)`.
- В обоих используется один `App Group`: `group.com.demar.adblock`.
- Provisioning profiles после изменений capabilities обновлены и применены.
- Хост `.app` и `DemarPacketTunnel.appex` подписаны одной Team ID.
- Пользователь один раз включил расширение в `System Settings → Login Items & Extensions → Network Extensions`.

Для App Store-ветки не используем root/helper-модель повышения привилегий; Packet Tunnel работает в рамках entitlement-модели Network Extension.

### TestFlight / Mac: native vs iOS-on-Mac

При общем Bundle ID multiplatform-таргет по умолчанию отдаёт iOS-билд на Apple Silicon Mac (`SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD`). External TestFlight тогда ставит iOS-on-Mac, internal видит native macOS. В проекте флаг выключен; `upload-testflight.ps1` после upload (или `-AscConfigureOnly`) через ASC API линкует macOS-билд и гасит `iosBuildsAvailableForAppleSiliconMac` (нужен API key App Manager/Admin; иначе — вручную в ASC). Разово: Pricing → *Don't Make Available*; имя листинга — App Information. Подробнее: [`readme.md`](readme.md) § TestFlight.
