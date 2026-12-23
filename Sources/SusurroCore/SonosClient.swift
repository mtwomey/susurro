import Foundation
import Network

/// Talks to Sonos speakers on the local network: Bonjour to find them, UPnP
/// SOAP over HTTP to control them. No cloud, no login. Creating one does
/// nothing on the network; only the calls do.
public final class SonosClient: SonosSpeakers {
    private let session: URLSession
    private let discoveryTimeout: TimeInterval
    private let simulatedOnly: Bool

    /// `simulatedOnly` ignores speakers on the real Sonos port, for tests.
    public init(requestTimeout: TimeInterval = 1, discoveryTimeout: TimeInterval = 2, simulatedOnly: Bool = false) {
        self.simulatedOnly = simulatedOnly
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = requestTimeout
        config.waitsForConnectivity = false
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config)
        self.discoveryTimeout = discoveryTimeout
    }

    // MARK: - Commands

    public func groups(from host: String) async throws -> [SonosGroup] {
        let body = try await soap(host, "/ZoneGroupTopology/Control", "ZoneGroupTopology", "GetZoneGroupState")
        return try Self.parseGroups(body)
    }

    public func state(of host: String) async throws -> String {
        let body = try await transport(host, "GetTransportInfo")
        guard let state = Self.text("CurrentTransportState", in: body) else { throw SonosError.badResponse }
        return state
    }

    public func pause(_ host: String) async throws { _ = try await transport(host, "Pause") }
    public func play(_ host: String) async throws { _ = try await transport(host, "Play", "<Speed>1</Speed>") }

    private func transport(_ host: String, _ action: String, _ args: String = "") async throws -> Data {
        try await soap(host, "/MediaRenderer/AVTransport/Control", "AVTransport", action,
                       "<InstanceID>0</InstanceID>" + args)
    }

    private func soap(_ host: String, _ path: String, _ service: String, _ action: String,
                      _ args: String = "") async throws -> Data {
        guard let url = URL(string: "http://\(host)\(path)") else { throw SonosError.badResponse }
        let urn = "urn:schemas-upnp-org:service:\(service):1"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(urn)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.httpBody = Data("""
            <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
            s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>\
            <u:\(action) xmlns:u="\(urn)">\(args)</u:\(action)></s:Body></s:Envelope>
            """.utf8)
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch {
            // Code only: the full error text carries the speaker's address.
            throw SonosError.unreachable("\((error as NSError).domain) \((error as NSError).code)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw SonosError.rejected(status: status, code: Self.text("errorCode", in: data))
        }
        return data
    }

    // MARK: - Parsing

    private static func document(_ data: Data) -> XMLDocument? {
        try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever)
    }

    static func text(_ element: String, in data: Data) -> String? {
        try? document(data)?.nodes(forXPath: "//*[local-name()='\(element)']").first?.stringValue
    }

    /// The reply holds a second XML document as escaped text.
    static func parseGroups(_ data: Data) throws -> [SonosGroup] {
        guard let inner = text("ZoneGroupState", in: data), let doc = document(Data(inner.utf8)),
              let groups = try? doc.nodes(forXPath: "//ZoneGroup") else { throw SonosError.badResponse }
        return groups.compactMap { node in
            guard let group = node as? XMLElement,
                  let id = group.attribute(forName: "Coordinator")?.stringValue else { return nil }
            let members = group.elements(forName: "ZoneGroupMember")
            guard let lead = members.first(where: { $0.attribute(forName: "UUID")?.stringValue == id }),
                  let location = lead.attribute(forName: "Location")?.stringValue,
                  let host = hostPort(location) else { return nil }
            // Invisible: the second speaker of a stereo pair, a Sub, a Boost.
            let visible = members.filter { $0.attribute(forName: "Invisible")?.stringValue != "1" }
            return SonosGroup(coordinator: host,
                              rooms: Set(visible.compactMap { $0.attribute(forName: "ZoneName")?.stringValue }))
        }
    }

    static func hostPort(_ location: String) -> String? {
        guard let url = URLComponents(string: location), let host = url.host, !host.isEmpty else { return nil }
        return "\(host):\(url.port ?? 1400)"
    }

    // MARK: - Discovery

    /// Speakers advertise `_sonos._tcp` with their address in the TXT record.
    /// Returns shortly after the answers stop arriving.
    public func search() async -> SonosSearch {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_sonos._tcp", domain: nil), using: .tcp)
        let (updates, feed) = AsyncStream.makeStream(of: SonosSearch.self)
        browser.browseResultsChangedHandler = { results, _ in
            feed.yield(SonosSearch(hosts: results.compactMap { result in
                guard case .bonjour(let txt) = result.metadata else { return nil }
                return txt["location"].flatMap(Self.hostPort)
            }))
        }
        browser.stateUpdateHandler = { state in
            switch state {
            case .waiting(let error), .failed(let error):
                // Local network access denied or not answered yet ends up here.
                Log.sonos.failure("discovery unavailable (is Local Network allowed for Susurro?): \(error)")
                feed.yield(SonosSearch(hosts: [], blocked: true))
                feed.finish()
            default: break
            }
        }
        browser.start(queue: DispatchQueue(label: "susurro.sonos.discovery"))
        defer { browser.cancel() }

        let limit = Task { [discoveryTimeout] in
            try? await Task.sleep(for: .seconds(discoveryTimeout))
            feed.finish()
        }
        defer { limit.cancel() }
        var answer = SonosSearch(hosts: [])
        var settle: Task<Void, Never>?
        for await found in updates {
            answer = found
            settle?.cancel()
            guard !found.hosts.isEmpty else { continue }
            settle = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { feed.finish() }
            }
        }
        settle?.cancel()
        answer.hosts = Set(answer.hosts).filter { !simulatedOnly || !$0.hasSuffix(":1400") }.sorted()
        return answer
    }
}
