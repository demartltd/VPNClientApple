import XCTest
@testable import Demar_Proxy

final class OpenFluxTests: XCTestCase {
    /// Same fixture as Android `ServersApiParseTest.parseOpenFlux_fromClientConfigJson`.
    private let fixtureLink =
        "openflux://v1/lY1bCsIwEEXX0vvdNtZH1WxF_IjJQJCahJkptJTuXSq6AP8OXM49C4Q8k8J-oen6xkfHUlWo4XNSmrY1qhaxxigN9Mqi7exSoKnl0TxNtz8cT_35ct1t9PECeVg8nPpIATWUXZKSWQX2tkDnQrD4vaHGyMOfmfW-vgE"
    private let telemostUrl = "https://telemost.yandex.ru/j/12345678901234"
    private let boardsFixtureLink =
        "openflux://v1/rY5RCoMwEETP4n6rMa01MSA9SOnHJllJoagkK1XEuxelR-jfMA_ezAaJXCQG8wuFbAoXMKYsgxzcODAtBw3MUzJC2BGjT-WKg6eljLP4hBfT2Yp7wBS6-tairRX2lZS2aTVdVN9qVelayqt26tR6cmDAIrtAHnLgiEOaxsgJzGMDXic6-DkGOczx_d8P-3P_Ag"

    func testDecodeOpenFluxLink() throws {
        let cfg = try OpenFluxLink.decode(fixtureLink)
        XCTAssertEqual(cfg.secret, "secret-16-chars!!")
        XCTAssertEqual(cfg.carrierUrl, telemostUrl)
        XCTAssertEqual(cfg.transport, "telemost")
    }

    func testDecodeBoardsLinkFallback() throws {
        let cfg = try OpenFluxLink.decode(boardsFixtureLink)
        XCTAssertEqual(cfg.transport, "boards")
        XCTAssertEqual(
            cfg.carrierUrl,
            "https://boards.yandex.ru/whiteboard/?hash=459ab47af011b698e27f9870841138c7"
        )
    }

    func testCarrierEndpointsFromTelemostLog() {
        let log = """
        [Telemost] joined: room=1 peer=2 media=wss://mss.rtc.yandex.net/sfu
        [Telemost] lane 0 publisher path: host 192.168.1.4:5000 -> srflx 203.0.113.40:3478 [client]
        ice stun:stun.rtc.yandex.net:3478 turn:198.51.100.9:443
        """
        let parsed = OpenFluxLink.carrierEndpoints(in: log)
        XCTAssertTrue(parsed.hosts.contains("mss.rtc.yandex.net"))
        XCTAssertTrue(parsed.hosts.contains("stun.rtc.yandex.net"))
        XCTAssertTrue(parsed.ips.contains("203.0.113.40"))
        XCTAssertTrue(parsed.ips.contains("198.51.100.9"))
        XCTAssertFalse(parsed.ips.contains("192.168.1.4"))
    }

    func testJournalLinesKeepTelemostWsAndIce() {
        let log = """
        [ANDROID] Запуск прокси-транспорта
        [Telemost] WS dial -> wss://mss.rtc.yandex.net/sfu
        [Telemost] WS dial failed (status 0): i/o timeout
        [Telemost] publisher ICE state=failed [CLIENT]
        [ERROR] Ошибка запуска прокси: timeout
        [BRIDGE] start: failed
        noise without a tag
        """
        let lines = OpenFluxLink.journalLines(in: log)
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines.contains("[Telemost] WS dial -> wss://mss.rtc.yandex.net/sfu"))
        XCTAssertTrue(lines.contains("[Telemost] WS dial failed (status 0): i/o timeout"))
        XCTAssertTrue(lines.contains("[Telemost] publisher ICE state=failed [CLIENT]"))
        XCTAssertFalse(lines.contains(where: { $0.contains("noise") }))
    }

    func testParseOpenFluxFromClientConfigJson() throws {
        let config: [String: Any] = [
            "engine": "openflux_socks",
            "openfluxLink": fixtureLink,
            "socks": ["host": "127.0.0.1", "port": 11080],
        ]
        let configData = try JSONSerialization.data(withJSONObject: config)
        let configStr = String(data: configData, encoding: .utf8)!
        let item: [String: Any] = [
            "id": "ofx1",
            "name": "RU-TESTER-1",
            "protocol": "openflux",
            "city": "Moscow",
            "clientConfigJson": configStr,
        ]
        let profile = try XCTUnwrap(ServersApi.parseServerItem(item))
        XCTAssertEqual(profile.serverProtocol, .openflux)
        XCTAssertTrue(profile.serverProtocol.usesWhiteListVpnMode)
        XCTAssertFalse(profile.serverProtocol.showsUplinkPing)
        XCTAssertEqual(profile.protocolBadges().map(\.label), ["White", "SCK"])
        XCTAssertTrue(profile.protocolBadges()[0].whiteList)
        guard case .openflux(let ofx) = profile.profile else {
            return XCTFail("expected openflux")
        }
        XCTAssertEqual(ofx.openfluxLink, fixtureLink)
        XCTAssertEqual(ofx.port, 11080)
        XCTAssertTrue(ofx.hasCredentials)
    }

    func testParseOpenFluxPreviewLocked() {
        let item: [String: Any] = [
            "id": "ofx-preview",
            "name": "RU-TESTER-2",
            "protocol": "openflux",
        ]
        let profile = ServersApi.parseServerItem(item)
        XCTAssertNotNil(profile)
        XCTAssertTrue(profile!.isLocked)
        XCTAssertEqual(profile!.serverProtocol, .openflux)
    }

    func testSocksOutboundAndAntiLoopDomains() throws {
        let ofx = OpenFluxSocksProfile(displayName: "RU-TESTER-1", openfluxLink: fixtureLink)
        let plan = SingBoxConnectPlan.openfluxSocks(ofx)
        XCTAssertEqual(plan.uplinkHost, "127.0.0.1")
        XCTAssertTrue(plan.directIPs.isEmpty)
        XCTAssertTrue(plan.tun.uplinkDomains.isEmpty)
        XCTAssertEqual(
            SingBoxConnectPlan.openfluxAntiLoopDomains,
            [
                "boards.yandex.ru",
                "cloud-api.yandex.ru",
                "rtc.yandex.net",
                "telemost.yandex.ru",
                "yandex.net",
                "yandex.ru",
            ]
        )
        let json = try SingBoxConfigBuilder.buildTunConfigJson(
            plan: plan,
            bypassHosts: SingBoxConnectPlan.openfluxAntiLoopDomains
        )
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(json.data(using: .utf8))) as? [String: Any]
        )
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        let proxy = try XCTUnwrap(outbounds.first { ($0["tag"] as? String) == "proxy" })
        XCTAssertEqual(proxy["type"] as? String, "socks")
        XCTAssertEqual(proxy["server"] as? String, "127.0.0.1")
        XCTAssertEqual(proxy["server_port"] as? Int, 11080)
        XCTAssertEqual(proxy["version"] as? String, "5")
        let dns = try XCTUnwrap(root["dns"] as? [String: Any])
        let dnsRules = try XCTUnwrap(dns["rules"] as? [[String: Any]])
        let suffixes = dnsRules.compactMap { $0["domain_suffix"] as? [String] }.flatMap { $0 }
        XCTAssertTrue(suffixes.contains("telemost.yandex.ru"))
        XCTAssertTrue(suffixes.contains("cloud-api.yandex.ru"))
    }

    func testBlankSocksUsesDefaults() {
        let p = OpenFluxSocksProfile(
            displayName: "RU-TESTER-1",
            openfluxLink: "x",
            socksHost: "  ",
            socksPort: 0
        )
        XCTAssertEqual(p.server, OpenFluxSocksProfile.defaultSocksHost)
        XCTAssertEqual(p.port, OpenFluxSocksProfile.defaultSocksPort)
        let plan = SingBoxConnectPlan.openfluxSocks(p)
        XCTAssertEqual(plan.uplinkHost, OpenFluxSocksProfile.defaultSocksHost)
        XCTAssertEqual(plan.proxyOutbound["server_port"] as? Int, OpenFluxSocksProfile.defaultSocksPort)
    }

    func testListPingHiddenForOpenFlux() {
        let online = ServerReachState(status: .online, latencyMs: 10, tlsMs: 20)
        XCTAssertEqual(ServerReachState.formatListLabel(online, protocol: .openflux), "")
        XCTAssertEqual(ServerReachState.formatListLabel(online, protocol: .trojan), "~20ms")
    }

    func testProbeOpenFluxOnlineWithoutMs() async {
        let profile = ServerProfile(
            profile: .openflux(OpenFluxSocksProfile(displayName: "RU-TESTER-1", openfluxLink: fixtureLink)),
            id: "ofx1"
        )
        let state = await UplinkProbe.probe(profile)
        XCTAssertEqual(state.status, .online)
        XCTAssertNil(state.latencyMs)
        XCTAssertNil(state.tlsMs)
    }
}
