import Foundation
import Network

/// The device's own public address and city, shown while disconnected. Asked of our own backend
/// (`GET /app/whoami`), never of a third party. Callers must only ask while no tunnel is up:
/// through a tunnel the answer would be the exit address, not the user's.
class IPService {
    static let shared = IPService()

    private let apiClient: APIClient
    private let session: URLSession

    private init() {
        // Ephemeral: the user's address is never written to a URL cache on disk.
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        self.session = session
        self.apiClient = APIClient(session: session)
    }

    struct Location {
        let ip: String
        /// "City, ST" in the US, "City, CC" elsewhere, nil when the backend has no city.
        let place: String?
    }

    private struct WhoamiResponse: Decodable {
        let ip: String
        let city: String?
        let region: String?
        let country: String?
    }

    /// nil on any failure, including a cancelled request.
    func lookUp() async -> Location? {
        // Event only, never the IP.
        LogService.shared.logApp("[IPService] whoami lookup")
        // IPv4 is easier to read, so ask over IPv4 first. A network without IPv4 falls back to
        // whatever the system picks.
        var response = await lookUpOverIPv4()
        if response == nil, !Task.isCancelled {
            response = try? await apiClient.request(endpoint: .whoami)
        }
        guard let response else { return nil }
        return Location(ip: response.ip, place: Self.place(from: response))
    }

    /// URLSession cannot be told which IP version to use, and the backend reports the address the
    /// request arrived from, so this one request is made on a Network.framework connection.
    private func lookUpOverIPv4() async -> WhoamiResponse? {
        let url = Config.apiBaseURL.appendingPathComponent(APIEndpoint.whoami.path)
        guard url.scheme == "https", let host = url.host else { return nil }

        let parameters = NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
        guard let ipOptions = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options else {
            return nil
        }
        ipOptions.version = .v4

        let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 443)) ?? .https
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        // HTTP/1.0 so the reply is never chunked and ends when the server closes.
        let request = "GET \(url.path) HTTP/1.0\r\nHost: \(host)\r\nAccept: application/json\r\n"
            + "User-Agent: WireDogVPN\r\nConnection: close\r\n\r\n"

        let data = await Self.exchange(Data(request.utf8), over: connection, timeout: 4)
        guard let data, let body = Self.body(ofHTTPResponse: data) else { return nil }
        return try? JSONDecoder().decode(WhoamiResponse.self, from: body)
    }

    /// Sends `request` and returns everything received until the server closes. nil on failure,
    /// timeout or cancellation.
    private static func exchange(_ request: Data, over connection: NWConnection, timeout: TimeInterval) async -> Data? {
        let queue = DispatchQueue(label: "com.wiredog.vpn.whoami")
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                var received = Data()
                var finished = false
                // Only ever called on `queue`, so the continuation resumes exactly once.
                func finish(_ result: Data?) {
                    guard !finished else { return }
                    finished = true
                    connection.cancel()
                    continuation.resume(returning: result)
                }
                func receive() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { chunk, _, isComplete, error in
                        if let chunk { received.append(chunk) }
                        if isComplete {
                            finish(received)
                        } else if error != nil || received.count > 65_536 {
                            finish(nil)
                        } else {
                            receive()
                        }
                    }
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: request, completion: .contentProcessed { error in
                            if error != nil { finish(nil) } else { receive() }
                        })
                    // `.waiting` means no IPv4 route right now: give up and let the caller fall back.
                    case .waiting, .failed, .cancelled:
                        finish(nil)
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) { finish(nil) }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// The body of a 200 response, nil for anything else.
    static func body(ofHTTPResponse data: Data) -> Data? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)),
              let statusLine = String(data: data[..<headerEnd.lowerBound], encoding: .isoLatin1)?
                  .components(separatedBy: "\r\n").first,
              statusLine.split(separator: " ").dropFirst().first == "200" else {
            return nil
        }
        return data.subdata(in: headerEnd.upperBound..<data.endIndex)
    }

    /// Drops any pooled/keep-alive connections. Must be called after the VPN tunnel connects or
    /// disconnects, or a lookup can reuse a socket opened over the old network interface and keep
    /// returning the address from before the change.
    func resetConnections() async {
        await withCheckedContinuation { continuation in
            session.reset { continuation.resume() }
        }
    }

    private static func place(from response: WhoamiResponse) -> String? {
        guard let city = response.city, !city.isEmpty else { return nil }
        if response.country == "US", let region = response.region, !region.isEmpty {
            return "\(city), \(region)"
        }
        if let country = response.country, !country.isEmpty {
            return "\(city), \(country)"
        }
        return city
    }
}
