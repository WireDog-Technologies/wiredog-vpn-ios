import Foundation

// MARK: - Server from API

struct APIServer: Codable, Identifiable {
    let id: String
    let state: String
    let stateCode: String
    let city: String
    let latitude: Double
    let longitude: Double
    let isRecommended: Bool
    let latency: Int?
    let load: Int
    let host: String
    // Set only on an organization member's "gateway" entry: their own named Dedicated IP on this
    // node. `id` is still the node's real server id; gatewayId is passed back when connecting.
    let gatewayId: Int?
    let gatewayName: String?

    enum CodingKeys: String, CodingKey {
        case id
        case state
        case stateCode
        case city
        case latitude
        case longitude
        case isRecommended
        case latency
        case load
        case host
        case gatewayId
        case gatewayName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        state = try container.decode(String.self, forKey: .state)
        stateCode = try container.decode(String.self, forKey: .stateCode)
        city = try container.decode(String.self, forKey: .city)
        latitude = try container.decodeIfPresent(Double.self, forKey: .latitude) ?? 0.0
        longitude = try container.decodeIfPresent(Double.self, forKey: .longitude) ?? 0.0
        isRecommended = try container.decodeIfPresent(Bool.self, forKey: .isRecommended) ?? false
        latency = try container.decodeIfPresent(Int.self, forKey: .latency)
        load = try container.decodeIfPresent(Int.self, forKey: .load) ?? 0
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        gatewayId = try container.decodeIfPresent(Int.self, forKey: .gatewayId)
        gatewayName = try container.decodeIfPresent(String.self, forKey: .gatewayName)
    }
}

// MARK: - Connect Request

struct ConnectRequest: Encodable {
    let serverId: String
    let localMode: Bool
    let blockAds: Bool
    let blockMalware: Bool
    // Which of the organization's named Dedicated IP gateways was picked. Omitted for the shared
    // network.
    let dedicatedIpId: Int?
    // Set only when retrying an in-tunnel server switch refused at the device limit: the old
    // session is released right after, so the backend allows one extra slot. Omitted otherwise.
    let isSwitch: Bool?

    init(serverId: String, localMode: Bool = false, blockAds: Bool = true, blockMalware: Bool = true, dedicatedIpId: Int? = nil, isSwitch: Bool? = nil) {
        self.serverId = serverId
        self.localMode = localMode
        self.blockAds = blockAds
        self.blockMalware = blockMalware
        self.dedicatedIpId = dedicatedIpId
        self.isSwitch = isSwitch
    }
}

// MARK: - Connect Response

struct ConnectResponse: Decodable {
    let config: WireGuardConfigResponse
    let sessionId: String
    let server: ServerInfo?
}

struct AwgParams: Decodable {
    let jc: Int
    let jmin: Int
    let jmax: Int
    let s1: Int
    let s2: Int
    let h1: Int
    let h2: Int
    let h3: Int
    let h4: Int

    enum CodingKeys: String, CodingKey {
        case jc = "Jc", jmin = "Jmin", jmax = "Jmax"
        case s1 = "S1", s2 = "S2"
        case h1 = "H1", h2 = "H2", h3 = "H3", h4 = "H4"
    }
}

struct WireGuardConfigResponse: Decodable {
    let privateKey: String
    let address: String
    let dns: String
    let peer: PeerConfig
    let awg: AwgParams
}

struct PeerConfig: Decodable {
    let publicKey: String
    let endpoint: String
    let allowedIPs: String
    let persistentKeepalive: Int
}

struct ServerInfo: Decodable {
    let id: String
    let city: String?
    let stateCode: String?
    // The server's own endpoint address — not what websites see. Use exitIp for that.
    let ipAddress: String?
    // The exit IP the backend assigned to this session (shared pool or Dedicated IP). Optional so
    // an older backend that omits it still decodes.
    let exitIp: String?
}

// MARK: - Disconnect Request

struct DisconnectRequest: Encodable {
    let sessionId: String
}

// MARK: - VPN Status

/// GET /vpn/status — the backend's active_connection_counter for this account. Only used for diagnostic logging.
struct VPNStatusResponse: Decodable {
    let isConnected: Bool
    let activeConnections: Int
    let maxConnections: Int
}

// MARK: - Tunnel Statistics

struct TunnelStatistics: Codable, Equatable {
    let bytesReceived: UInt64
    let bytesSent: UInt64
    let lastHandshake: Date?
    // The tunnel has no network. nil from an extension that doesn't report it.
    let isPaused: Bool?

    init(bytesReceived: UInt64 = 0, bytesSent: UInt64 = 0, lastHandshake: Date? = nil, isPaused: Bool? = nil) {
        self.bytesReceived = bytesReceived
        self.bytesSent = bytesSent
        self.lastHandshake = lastHandshake
        self.isPaused = isPaused
    }
}

// MARK: - Tunnel Message (App <-> Extension communication)

struct TunnelMessage: Codable {
    let type: MessageType
    let data: Data?

    enum MessageType: String, Codable {
        case getStatistics
        case updateConfiguration
    }

    init(type: MessageType, data: Data? = nil) {
        self.type = type
        self.data = data
    }
}
