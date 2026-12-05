import Foundation
import Network
import Combine
import Darwin

@MainActor
final class LANDiscovery: NSObject, ObservableObject {
    @Published private(set) var hosts: [DiscoveredHost] = []
    var onHostDiscovered: ((DiscoveredHost) -> Void)?

    private var browser: NWBrowser?
    private var resolvingServices: Set<String> = []
    private var services: [String: NetService] = [:]

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjour(type: "_landialer._tcp", domain: nil),
            using: NWParameters()
        )
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                print("Bonjour browser failed: \(error)")
                Task { @MainActor in self?.stop() }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                guard let self else { return }
                for result in results {
                    if case let .service(name, type, domain, _) = result.endpoint {
                        self.resolve(name: name, type: type, domain: domain)
                    }
                }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        for service in services.values {
            service.stop()
        }
        services.removeAll()
        resolvingServices.removeAll()
    }

    private func resolve(name: String, type: String, domain: String) {
        let key = "\(name).\(domain)"
        guard !resolvingServices.contains(key) else { return }
        resolvingServices.insert(key)

        let serviceType = type.hasSuffix(".") ? type : "\(type)."
        let service = NetService(domain: domain, type: serviceType, name: name)
        service.delegate = self
        services[key] = service
        service.resolve(withTimeout: 8)
    }
}

extension LANDiscovery: NetServiceDelegate {
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let name = sender.name
        let host = sender.addresses?.compactMap(numericIPv4Address).first
            ?? sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            ?? ""
        let port = sender.port
        let domain = sender.domain
        Task { @MainActor in
            guard !host.isEmpty, port > 0 else {
                print("Resolved Bonjour service has no usable host or port: \(name)")
                return
            }
            let discovered = DiscoveredHost(name: name, host: host, port: port, domain: domain)
            guard !self.hosts.contains(where: { $0.id == discovered.id }) else { return }
            self.hosts.append(discovered)
            self.onHostDiscovered?(discovered)
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        print("Bonjour service resolution failed: \(errorDict)")
        let key = "\(sender.name).\(sender.domain)"
        Task { @MainActor in
            self.resolvingServices.remove(key)
            self.services.removeValue(forKey: key)
        }
    }
}

private func numericIPv4Address(_ data: Data) -> String? {
    data.withUnsafeBytes { bytes in
        guard let address = bytes.baseAddress?.assumingMemoryBound(to: sockaddr.self),
              address.pointee.sa_family == sa_family_t(AF_INET) else {
            return nil
        }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = getnameinfo(
            address,
            socklen_t(data.count),
            &host,
            socklen_t(host.count),
            nil,
            0,
            NI_NUMERICHOST
        )
        guard result == 0 else { return nil }
        return String(cString: host)
    }
}
