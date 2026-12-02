import Foundation

/// Minimal networking the extension needs to originate its own VPN session when started standalone
/// (no `options` from the app — e.g. iOS Settings > VPN toggle). Deliberately not a reuse of the
/// app's APIClient.swift: this only needs a few calls, and keeping it separate avoids pulling the
/// app's full networking/decoding surface into the extension's tighter memory budget.
enum TunnelAPIError: Error {
    case unauthorized
    case requestFailed(Int)
    case networkError(Error)
    case decodingFailed
    /// The backend said no, with a reason worth showing the user.
    case refused(String)
}

enum TunnelAccessStatus {
    case active(until: Date?)
    case ended(TunnelAccessEndedReason)
    /// The backend could not be asked, or its answer made no sense. Never ends a tunnel.
    case unknown
}

struct TunnelConnectResult {
    let wgConfig: String
    let sessionId: String
    let exitIp: String?
}

enum TunnelAPIClient {
    // Tighter than the app's own request timeouts — startTunnel/stopTunnel both run under a
    // constrained time budget from iOS before the extension process can be reclaimed.
    private static let connectTimeout: TimeInterval = 15
    private static let disconnectTimeout: TimeInterval = 8

    static func connect(token: String, serverId: String, dedicatedIpId: Int? = nil, ipv6Enabled: Bool = true, blockAds: Bool = true, blockMalware: Bool = true) async throws -> TunnelConnectResult {
        var request = URLRequest(url: TunnelConfig.apiBaseURL.appendingPathComponent("/vpn/connect"))
        request.httpMethod = "POST"
        request.timeoutInterval = connectTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        // The toggles are the ones the app saved to the App Group.
        var body: [String: Any] = [
            "serverId": serverId,
            "localMode": false,
            "blockAds": blockAds,
            "blockMalware": blockMalware
        ]
        if let dedicatedIpId {
            body["dedicatedIpId"] = dedicatedIpId
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw TunnelAPIError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw TunnelAPIError.requestFailed(-1)
        }

        if httpResponse.statusCode == 401 {
            throw TunnelAPIError.unauthorized
        }
        // 403 and the device-limit 429 explain themselves. (429 is also plain rate limiting.)
        if httpResponse.statusCode == 403 || httpResponse.statusCode == 429,
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let message = json["error"] as? String,
           httpResponse.statusCode == 403 || message.contains("Connection limit exceeded") {
            throw TunnelAPIError.refused(httpResponse.statusCode == 429
                ? "You've reached your 5-device limit. Disconnect another device to continue."
                : message)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw TunnelAPIError.requestFailed(httpResponse.statusCode)
        }

        saveRefreshedToken(from: httpResponse, sentWith: token)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionId = json["sessionId"] as? String,
              let config = json["config"] as? [String: Any],
              let wgConfig = buildWgQuickConfig(from: config, ipv6Enabled: ipv6Enabled) else {
            throw TunnelAPIError.decodingFailed
        }

        let exitIp = (json["server"] as? [String: Any])?["exitIp"] as? String
        return TunnelConnectResult(wgConfig: wgConfig, sessionId: sessionId, exitIp: exitIp)
    }

    private static func saveRefreshedToken(from response: HTTPURLResponse, sentWith token: String) {
        guard let refreshed = response.value(forHTTPHeaderField: "X-Refreshed-Token") else { return }
        TunnelKeychain.replaceAuthToken(refreshed, ifStillStored: token)
    }

    /// Asks /auth/me whether this account may still use the service. The entitlement rule mirrors
    /// UserProfile.hasEntitlement in the app; keep the two in step.
    static func accessStatus(token: String) async -> TunnelAccessStatus {
        var request = URLRequest(url: TunnelConfig.apiBaseURL.appendingPathComponent("/auth/me"))
        request.timeoutInterval = connectTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let httpResponse = response as? HTTPURLResponse else {
            return .unknown
        }
        if httpResponse.statusCode == 401 { return .ended(.signIn) }

        saveRefreshedToken(from: httpResponse, sentWith: token)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        // A deleted account. Matched on the backend's own message, so that a stray 404 from a bad
        // deploy or a proxy cannot disconnect everyone.
        if httpResponse.statusCode == 404, json?["error"] as? String == "Account not found" {
            return .ended(.signIn)
        }
        guard httpResponse.statusCode == 200, let json, json["id"] != nil else { return .unknown }

        if json["subscriptionManagedByOrganization"] as? Bool == true {
            return (json["isActive"] as? Bool ?? true) ? .active(until: nil) : .ended(.subscription)
        }
        guard let expiryString = json["subscriptionExpiresAt"] as? String else { return .ended(.subscription) }
        guard let expiry = parseDate(expiryString) else { return .unknown }
        return expiry > Date() ? .active(until: expiry) : .ended(.subscription)
    }

    private static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    static func disconnect(token: String, sessionId: String) async throws {
        var request = URLRequest(url: TunnelConfig.apiBaseURL.appendingPathComponent("/vpn/disconnect"))
        request.httpMethod = "POST"
        request.timeoutInterval = disconnectTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["sessionId": sessionId])

        let response: URLResponse
        do {
            (_, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw TunnelAPIError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            throw TunnelAPIError.requestFailed((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    /// Extension-local equivalent of TunnelConfigService.buildWgQuickConfig(from:ipv6Enabled:) — kept
    /// separate for the same reason as the rest of this file. With IPv6 off, only the IPv4 address is
    /// kept and AllowedIPs is left alone, as the app does.
    private static func buildWgQuickConfig(from config: [String: Any], ipv6Enabled: Bool) -> String? {
        guard let privateKey = config["privateKey"] as? String,
              let address = config["address"] as? String,
              let dns = config["dns"] as? String,
              let peer = config["peer"] as? [String: Any],
              let publicKey = peer["publicKey"] as? String,
              let endpoint = peer["endpoint"] as? String,
              let allowedIPs = peer["allowedIPs"] as? String,
              let persistentKeepalive = peer["persistentKeepalive"] as? Int,
              let awg = config["awg"] as? [String: Any],
              let jc = awg["Jc"] as? Int, let jmin = awg["Jmin"] as? Int, let jmax = awg["Jmax"] as? Int,
              let s1 = awg["S1"] as? Int, let s2 = awg["S2"] as? Int,
              let h1 = awg["H1"] as? Int, let h2 = awg["H2"] as? Int,
              let h3 = awg["H3"] as? Int, let h4 = awg["H4"] as? Int else {
            return nil
        }

        let interfaceAddress = ipv6Enabled ? address : address
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.contains(":") }
            .joined(separator: ", ")

        return """
        [Interface]
        PrivateKey = \(privateKey)
        Address = \(interfaceAddress)
        DNS = \(dns)
        Jc = \(jc)
        Jmin = \(jmin)
        Jmax = \(jmax)
        S1 = \(s1)
        S2 = \(s2)
        H1 = \(h1)
        H2 = \(h2)
        H3 = \(h3)
        H4 = \(h4)

        [Peer]
        PublicKey = \(publicKey)
        Endpoint = \(endpoint)
        AllowedIPs = \(allowedIPs)
        PersistentKeepalive = \(persistentKeepalive)
        """
    }
}
