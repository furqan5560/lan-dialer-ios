import Foundation
import Network
import Combine
import Darwin

@MainActor
final class LANDiscovery: NSObject, ObservableObject {
    @Published private(set) var hosts: [DiscoveredHost] = []
    var onHostDiscovered: ((DiscoveredHost) -> Void)?

    private var browser: NWBrowser?
    private var shouldRun = false
    private var restartTask: Task<Void, Never>?
    private var resolvingServices: Set<String> = []
    private var services: [String: NetService] = [:]
    private var fallbackResolveTasks: [String: Task<Void, Never>] = [:]

    func start() {
        shouldRun = true
        restartTask?.cancel()
        restartTask = nil
        startBrowser()
    }

    func restart() {
        shouldRun = true
        restartTask?.cancel()
        restartTask = nil
        teardownBrowserAndResolvers()
        hosts.removeAll()
        startBrowser()
    }

    func stop() {
        shouldRun = false
        restartTask?.cancel()
        restartTask = nil
        teardownBrowserAndResolvers()
    }

    private func startBrowser() {
        guard shouldRun, browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjour(type: "_landialer._tcp", domain: nil),
            using: NWParameters()
        )
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                AppLog.error("Bonjour browser failed: \(error)")
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.teardownBrowserAndResolvers()
                    guard self.shouldRun else { return }
                    self.restartTask?.cancel()
                    self.restartTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled else { return }
                        self?.startBrowser()
                    }
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var activeEndpoints = Set<String>()
                for result in results {
                    if case let .service(name, type, domain, _) = result.endpoint {
                        let serviceKey = "\(name).\(domain)"
                        activeEndpoints.insert(serviceKey)
                        self.resolve(name: name, type: type, domain: domain)
                    }
                }
                self.hosts.removeAll { !activeEndpoints.contains("\($0.name).\($0.domain)") }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    private func teardownBrowserAndResolvers() {
        browser?.cancel()
        browser = nil
        for task in fallbackResolveTasks.values {
            task.cancel()
        }
        fallbackResolveTasks.removeAll()
        for service in services.values {
            service.stop()
        }
        services.removeAll()
        resolvingServices.removeAll()
    }

    private func resolve(name: String, type: String, domain: String) {
        let key = "\(name).\(domain)"
        guard !resolvingServices.contains(key) else { return }
        if hosts.contains(where: { "\($0.name).\($0.domain)" == key && isNumericIPv4($0.host) }) {
            return
        }
        resolvingServices.insert(key)

        let serviceType = type.hasSuffix(".") ? type : "\(type)."
        let service = NetService(domain: domain, type: serviceType, name: name)
        service.delegate = self
        services[key] = service
        service.resolve(withTimeout: 8)
    }

    private func publishResolved(key: String, discovered: DiscoveredHost, finishResolve: Bool) {
        if finishResolve {
            fallbackResolveTasks[key]?.cancel()
            fallbackResolveTasks.removeValue(forKey: key)
            resolvingServices.remove(key)
            if let service = services.removeValue(forKey: key) {
                service.stop()
            }
        }
        if let existingIndex = hosts.firstIndex(where: { $0.id == discovered.id }) {
            let existing = hosts[existingIndex]
            if existing.host == discovered.host {
                return
            }
            if isNumericIPv4(existing.host) && !isNumericIPv4(discovered.host) {
                return
            }
            hosts[existingIndex] = discovered
            onHostDiscovered?(discovered)
            return
        }
        hosts.append(discovered)
        onHostDiscovered?(discovered)
    }
}

extension LANDiscovery: NetServiceDelegate {
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let name = sender.name
        let port = sender.port
        let domain = sender.domain
        let key = "\(name).\(domain)"
        let addresses = sender.addresses ?? []
        let ipv4 = addresses.compactMap { numericHost($0, family: sa_family_t(AF_INET)) }.first
        let ipv6 = addresses.compactMap { numericHost($0, family: sa_family_t(AF_INET6)) }.first
        let fallbackHost = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
        let resolvedHost = ipv4 ?? ipv6 ?? fallbackHost
        let hasIPv4 = ipv4 != nil

        Task { @MainActor [weak self] in
            guard let self, !resolvedHost.isEmpty, port > 0 else { return }
            let discovered = DiscoveredHost(name: name, host: resolvedHost, port: port, domain: domain)
            if hasIPv4 {
                self.publishResolved(key: key, discovered: discovered, finishResolve: true)
            } else {
                // Wait briefly for an IPv4 address callback before falling back to IPv6/.local.
                self.fallbackResolveTasks[key]?.cancel()
                self.fallbackResolveTasks[key] = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled, let self else { return }
                    self.publishResolved(key: key, discovered: discovered, finishResolve: true)
                }
            }
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        AppLog.error("Bonjour service resolution failed: \(errorDict)")
        let key = "\(sender.name).\(sender.domain)"
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.fallbackResolveTasks[key]?.cancel()
            self.fallbackResolveTasks.removeValue(forKey: key)
            self.resolvingServices.remove(key)
            if let service = self.services.removeValue(forKey: key) {
                service.stop()
            }
        }
    }
}

private func isNumericIPv4(_ host: String) -> Bool {
    var addr = in_addr()
    return host.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
}

private func numericHost(_ data: Data, family: sa_family_t) -> String? {
    data.withUnsafeBytes { bytes in
        guard let address = bytes.baseAddress?.assumingMemoryBound(to: sockaddr.self),
              address.pointee.sa_family == family else {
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
