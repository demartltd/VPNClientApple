#if os(iOS) || os(macOS)
import Foundation

final class NativeVpnService: VpnControlling, @unchecked Sendable {
    private let controller = VpnTunnelController.shared

    func connect(server: ServerProfile) async throws {
        let tunName = "utun0"
        let isFree = await MainActor.run { Self.isFreeSubscription() }
        if TunSettingsStore.currentCatalog.siteGroups.isEmpty {
            await MainActor.run { AppLog.shared.append("[tun] catalog empty — soft-fetch") }
            if let payload = await TunGroupsApi.fetch() {
                TunSettingsStore.cacheGroups(
                    payload.catalog,
                    raw: payload.raw,
                    userId: await MainActor.run { AuthSessionStore.session?.userId }
                )
            }
        }
        let wlMode = server.serverProtocol.usesWhiteListVpnMode
        let ofx = server.profile.openflux
        let bypassHosts: [String] = {
            var hosts = TunSettingsStore.effectiveBypassHosts(isFree: isFree, whiteListVpnMode: wlMode)
            guard ofx != nil else { return hosts }
            var seen = Set(hosts)
            for d in SingBoxConnectPlan.openfluxAntiLoopDomains where seen.insert(d).inserted {
                hosts.append(d)
            }
            hosts.sort()
            return hosts
        }()
        let adBlock = TunSettingsStore.effectiveAdBlockEnabled(isFree: isFree)
        let tunFp = TunSettingsStore.fingerprint(isFree: isFree, whiteListVpnMode: wlMode)
        let refreshAssets = Self.shouldRefreshAssets()
        if let ofx {
            try VpnSharedStore.saveOpenFluxSidecar(
                link: ofx.openfluxLink,
                socksHost: ofx.server,
                socksPort: ofx.port
            )
            // Host in-process liboflux (same idea as Libbox). Not Packet Tunnel:
            // spawn is EPERM; liboflux+Libbox in one process = dual Go abort.
            do {
                try await OpenFluxHostProcess.start(
                    link: ofx.openfluxLink,
                    socksHost: ofx.server,
                    socksPort: ofx.port
                )
            } catch {
                VpnSharedStore.clearOpenFluxSidecar()
                OpenFluxHostProcess.stop()
                throw error
            }
        } else {
            VpnSharedStore.clearOpenFluxSidecar()
            OpenFluxHostProcess.stop()
        }
        let built: (SingBoxConnectPlan, [String], [String], String, String?, [String])
        do {
            built = try await Task.detached(priority: .userInitiated) {
            let base = server.connectPlan
            let ips: [String]
            var plan: SingBoxConnectPlan
            if ofx != nil {
                ips = []
                plan = base
            } else {
                ips = try UplinkIPv4Resolver.resolve(base.uplinkHost)
                guard !ips.isEmpty else {
                    throw NSError(domain: "DemarVpn", code: 10, userInfo: [
                        NSLocalizedDescriptionKey: "VPN endpoint has no IPv4 address.",
                    ])
                }
                plan = base.pinEndpoint(to: ips)
            }
            var exclude = BypassExcludeIPCache.load(fingerprint: tunFp) ?? []
            if ofx != nil {
                // First WL connect must exclude carrier A-records before TUN capture.
                let anti = Self.resolveBypassExcludeIPs(SingBoxConnectPlan.openfluxAntiLoopDomains)
                exclude = Array(Set(exclude + anti + OpenFluxHostProcess.snapshotCarrierIPs())).sorted()
                BypassExcludeIPCache.save(fingerprint: tunFp, ips: exclude)
            }
            let assetDir = try VpnAppGroup.assetDirectoryURL()
            try FileManager.default.createDirectory(at: assetDir, withIntermediateDirectories: true)
            let geositeTags = plan.bypassRuleSets.filter(\.isGeosite).map(\.tag)
            let readyGeosite = Set(CoreBundleAssets.ensureRuleSets(tags: geositeTags, in: assetDir))
            let missing = geositeTags.filter { !readyGeosite.contains($0) }
            if !missing.isEmpty {
                plan = plan.withBypassRuleSets(
                    plan.bypassRuleSets.filter { !$0.isGeosite || readyGeosite.contains($0.tag) }
                )
            }
            var adsPath: String?
            if adBlock {
                adsPath = CoreBundleAssets.ensureRuleSet(file: CoreBundleAssets.adsFile, in: assetDir)
            }
            let json = try SingBoxConfigBuilder.buildTunConfigJson(
                plan: plan,
                tunName: tunName,
                bypassHosts: bypassHosts,
                bypassExcludeIPs: exclude,
                adsPath: adsPath
            )
            return (plan, ips, exclude, json, adsPath, missing)
            }.value
        } catch {
            if ofx != nil {
                VpnSharedStore.clearOpenFluxSidecar()
                OpenFluxHostProcess.stop()
            }
            throw error
        }
        let (plan, endpointAddresses, bypassExcludeIPs, configJson, adsPath, missingGeosite) = built
        try VpnSharedStore.saveBypassGeoipTags(plan.geoipBypassTags)
        Self.noteExcludeIPs(bypassExcludeIPs + endpointAddresses)
        let sessionId = Self.newSessionId()
        await MainActor.run {
            if adBlock, adsPath == nil {
                AppLog.shared.append("[app] ads rule-set asset missing")
            }
            if !missingGeosite.isEmpty {
                AppLog.shared.append("[app] geosite rule-set missing: \(missingGeosite.joined(separator: ","))")
            }
            if case .vlessReality(let v) = server.profile {
                AppLog.shared.append("[vpn] vless sni=\(v.tlsServerName) flow=\(v.flow ?? "-")")
            }
            if let ofx {
                AppLog.shared.append("[vpn] openflux socks=\(ofx.server):\(ofx.port)")
            }
            AppLog.shared.append(
                "[vpn] connect tun=\(tunFp) hosts=\(bypassHosts.count) "
                    + "excludeIPs=\(bypassExcludeIPs.count) rs=\(plan.bypassRuleSets.count) "
                    + "adblock=\(adsPath != nil) assetsRefresh=\(refreshAssets)"
            )
        }
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                controller.connect(
                    configJson: configJson,
                    uplinkHost: plan.uplinkHost,
                    uplinkIPv4s: endpointAddresses,
                    vpnSessionId: sessionId,
                    connectTriggerSource: "swiftApp",
                    refreshAssetsFromBundle: refreshAssets,
                    savePayload: true
                ) { c.resume(with: $0) }
            }
        } catch {
            if ofx != nil { OpenFluxHostProcess.stop() }
            throw error
        }
        Self.refreshBypassExcludes(hosts: bypassHosts, fingerprint: tunFp, uplinkIPs: endpointAddresses)
    }

    func disconnect() async throws {
        // stopVPNTunnel returns before the extension fully tears down; SOCKS must stay
        // up until NE is idle or the tunnel floods core.log with 127.0.0.1:11080 refused.
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                controller.disconnect(triggerSource: "swiftApp") { c.resume(with: $0) }
            }
        } catch {
            await Self.waitUntilDisconnectedThenStopOpenFlux(controller: controller)
            throw error
        }
        await Self.waitUntilDisconnectedThenStopOpenFlux(controller: controller)
    }

    private static func waitUntilDisconnectedThenStopOpenFlux(controller: VpnTunnelController) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            controller.waitUntilDisconnected(timeout: 8) { _ in c.resume() }
        }
        OpenFluxHostProcess.stop()
        noteExcludeIPs([])
    }

    /// Telemost ICE / media IPs learned after TUN is up — merge, never replace site excludes.
    static func mergeCarrierExcludes(_ ips: [String]) {
        guard !ips.isEmpty else { return }
        excludeLock.lock()
        let before = lastExcludeIPs
        lastExcludeIPs.formUnion(ips)
        let merged = lastExcludeIPs.sorted()
        let changed = lastExcludeIPs != before
        excludeLock.unlock()
        guard changed else { return }
        VpnTunnelController.shared.sendProviderCommand(
            "reapplyExcludes:" + merged.joined(separator: ",")
        ) { _ in }
    }

    private static let excludeLock = NSLock()
    private static var lastExcludeIPs = Set<String>()

    private static func noteExcludeIPs(_ ips: [String]) {
        excludeLock.lock()
        lastExcludeIPs = Set(ips)
        excludeLock.unlock()
    }

    private static func shouldRefreshAssets() -> Bool {
        guard let dir = try? VpnAppGroup.assetDirectoryURL() else { return true }
        return CoreBundleAssets.needsRefresh(in: dir)
    }

    @MainActor
    private static func isFreeSubscription() -> Bool {
        let raw = (AuthSessionStore.session?.vpnSubscription ?? "free")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty || raw.caseInsensitiveCompare("free") == .orderedSame
    }

    private static func newSessionId() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// Off hot path: resolve site A → cache → reapply NE excludes if still connected.
    private static func refreshBypassExcludes(hosts: [String], fingerprint: String, uplinkIPs: [String]) {
        guard !hosts.isEmpty else { return }
        let ctrl = VpnTunnelController.shared
        Task.detached(priority: .utility) {
            let fresh = resolveBypassExcludeIPs(hosts)
            BypassExcludeIPCache.save(fingerprint: fingerprint, ips: fresh)
            let merged = Array(Set(uplinkIPs + fresh + OpenFluxHostProcess.snapshotCarrierIPs())).sorted()
            noteExcludeIPs(merged)
            guard !merged.isEmpty else { return }
            ctrl.sendProviderCommand("reapplyExcludes:" + merged.joined(separator: ",")) { result in
                Task { @MainActor in
                    switch result {
                    case .success:
                        AppLog.shared.append("[vpn] bypass reapply excludeIPs=\(fresh.count)")
                    case .failure(let e):
                        AppLog.shared.append("[vpn] bypass reapply skip: \(e.localizedDescription)")
                    }
                }
            }
        }
    }

    private static func resolveBypassExcludeIPs(_ hosts: [String], maxIPs: Int = 128) -> [String] {
        let names = TunEffective.excludeResolveHosts(hosts)
        guard !names.isEmpty else { return [] }
        let lock = NSLock()
        var out = Set<String>()
        DispatchQueue.concurrentPerform(iterations: names.count) { i in
            guard let ips = try? UplinkIPv4Resolver.resolve(names[i]) else { return }
            lock.lock()
            for ip in ips where out.count < maxIPs { out.insert(ip) }
            lock.unlock()
        }
        return out.sorted()
    }
}
#endif
