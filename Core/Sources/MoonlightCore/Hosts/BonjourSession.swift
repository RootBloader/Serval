import Darwin
import dnssd
import Foundation

/// One running browse: which machines advertise the service, and what each
/// one's addresses are.
///
/// Three queries, all left open. The browse says which instances exist, a
/// resolve per instance says which hostname and port it points at, and an
/// address query per hostname reports every A and AAAA record as it comes and
/// goes. That last one is why this uses the system's C API: `NWBrowser` reports
/// instances and never addresses, so a PC that kept its name while its address
/// changed, or that lost its IPv6 address, looked the same as before.
///
/// Every property belongs to `queue`, where the system also delivers its
/// callbacks. That confinement is what the unchecked conformance stands on.
final class BonjourSession: @unchecked Sendable {
    /// How long an address query has to be quiet before a missing address
    /// family counts as missing.
    static let settleDelay = DispatchTimeInterval.milliseconds(1500)
    /// Gathers a burst of callbacks into one snapshot. An address that is
    /// refreshed can arrive as a removal and an addition back to back.
    private static let publishDelay = DispatchTimeInterval.milliseconds(100)
    /// How long a reopened browse has to go without a refusal before it counts
    /// as working. An open browse with nothing to report says nothing at all.
    private static let refusalWindow = DispatchTimeInterval.seconds(2)
    /// Seconds before each attempt to reopen a browse the system dropped.
    private static let reopenDelays = [1, 2, 5, 10]

    private let queue = DispatchQueue(label: "serval.host-discovery")
    private let serviceType: String
    private let interfaceIndex: UInt32
    private let deliver: @Sendable (DiscoverySnapshot) -> Void

    /// How long after opening the first snapshot goes out, whatever has been
    /// heard. "Nothing out there" is news too: a reader holding a list from
    /// before the browse was stopped learns from it who has left.
    private static let firstPublishDelay = DispatchTimeInterval.seconds(1)

    private var browseRef: DNSServiceRef?
    private var openings = 0
    /// Whether the machines the browse opened with have had time to resolve.
    private var isPastFirstPublish = false
    private var services: [String: Service] = [:]
    private var state = DiscoverySnapshot.State.searching
    private var published: DiscoverySnapshot?
    private var publishScheduled = false
    private var failures = 0
    private var isCancelled = false

    init(serviceType: String, interfaceIndex: UInt32,
         deliver: @escaping @Sendable (DiscoverySnapshot) -> Void) {
        self.serviceType = serviceType
        self.interfaceIndex = interfaceIndex
        self.deliver = deliver
    }

    func start() {
        queue.async { self.open() }
    }

    /// The block keeps this object alive until the queries that point at it
    /// are closed. They have to be closed on the queue they report to.
    func cancel() {
        queue.async {
            self.isCancelled = true
            self.close()
        }
    }

    /// Ends the browse the way the system does, for tests.
    func fail(with error: DNSServiceErrorType) {
        queue.async { self.failed(error) }
    }

    // MARK: - Browse

    private func open() {
        guard !isCancelled, browseRef == nil else { return }
        var ref: DNSServiceRef?
        let error = DNSServiceBrowse(&ref, 0, interfaceIndex, serviceType, nil, { _, flags, interface, error, name, type, domain, context in
            guard let context else { return }
            let session = Unmanaged<BonjourSession>.fromOpaque(context).takeUnretainedValue()
            guard error == kDNSServiceErr_NoError else { return session.failed(error) }
            guard let name, let type, let domain else { return }
            session.browsed(added: flags & UInt32(kDNSServiceFlagsAdd) != 0, interface: interface,
                            name: String(cString: name), type: String(cString: type),
                            domain: String(cString: domain))
        }, Unmanaged.passUnretained(self).toOpaque())
        guard error == kDNSServiceErr_NoError, let ref else { return failed(error) }
        browseRef = ref
        openings += 1
        let opening = openings
        let queued = DNSServiceSetDispatchQueue(ref, queue)
        guard queued == kDNSServiceErr_NoError else { return failed(queued) }
        queue.asyncAfter(deadline: .now() + Self.firstPublishDelay) {
            self.isPastFirstPublish = true
            self.publish()
        }
        guard state != .searching else { return }
        queue.asyncAfter(deadline: .now() + Self.refusalWindow) {
            guard self.openings == opening, self.browseRef != nil, self.state != .searching else { return }
            self.recovered()
            self.schedulePublish()
        }
    }

    private func recovered() {
        failures = 0
        state = .searching
    }

    private func close() {
        for service in services.values { service.close() }
        services.removeAll()
        if let browseRef { DNSServiceRefDeallocate(browseRef) }
        browseRef = nil
    }

    private func browsed(added: Bool, interface: UInt32, name: String, type: String, domain: String) {
        recovered()
        let key = name + "." + domain
        if added {
            let service: Service
            if let known = services[key] {
                service = known
            } else {
                service = Service(name: name, type: type, domain: domain, session: self)
                services[key] = service
            }
            service.interfaces.insert(interface)
            service.resolve()
        } else if let service = services[key] {
            // One machine can be seen through several interfaces. It has gone
            // when the last of them stops reporting it.
            service.interfaces.remove(interface)
            if service.interfaces.isEmpty {
                service.close()
                services[key] = nil
            }
        }
        schedulePublish()
    }

    /// Closes everything and tries again later.
    ///
    /// Two causes. macOS denies the local network until the user allows it, and
    /// the system's Bonjour service can restart under a running app. A browse
    /// that has failed never recovers by itself, and nothing used to reopen it:
    /// the list kept showing whatever it held when the browse died.
    private func failed(_ error: DNSServiceErrorType) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isCancelled else { return }
        close()
        let blocked = error == kDNSServiceErr_PolicyDenied
        let newState = blocked ? DiscoverySnapshot.State.blocked : .interrupted
        // Once per outage: a denial is retried for as long as it stands.
        if state != newState {
            ServalLog.failure(blocked ? .localNetworkDenied : .discoveryInterrupted,
                              blocked ? "macOS denied Serval's Bonjour browse"
                                      : "the Bonjour browse failed (\(error)); reopening it")
        }
        state = newState
        let delay = Self.reopenDelays[min(failures, Self.reopenDelays.count - 1)]
        failures += 1
        queue.asyncAfter(deadline: .now() + .seconds(delay)) { self.open() }
        schedulePublish()
    }

    // MARK: - Snapshots

    fileprivate func schedulePublish() {
        guard !publishScheduled, !isCancelled else { return }
        publishScheduled = true
        queue.asyncAfter(deadline: .now() + Self.publishDelay) {
            self.publishScheduled = false
            self.publish()
        }
    }

    private func publish() {
        guard !isCancelled else { return }
        // A name with no address yet would read as a machine that isn't there.
        if !isPastFirstPublish, state == .searching,
           services.values.contains(where: { $0.host == nil }) { return }
        let hosts = state == .interrupted
            ? published?.hosts ?? []
            : services.values.compactMap(\.host).sorted { $0.name < $1.name }
        let snapshot = DiscoverySnapshot(hosts: hosts, state: state)
        guard snapshot != published else { return }
        published = snapshot
        deliver(snapshot)
    }

    // MARK: - One advertised service

    /// Confined to the session's queue, like the session itself.
    private final class Service: @unchecked Sendable {
        let name: String
        let type: String
        let domain: String
        unowned let session: BonjourSession
        var interfaces: Set<UInt32> = []

        private struct Sighted: Hashable {
            let address: String
            let interface: UInt32
        }

        private var resolveRef: DNSServiceRef?
        private var addressRef: DNSServiceRef?
        private var target: String?
        private var port: UInt16 = 0
        /// The address to connect to, by the record it came from. A link-local one
        /// carries its interface's name, which can no longer be looked up when the
        /// interface is what went away.
        private var addresses: [Sighted: String] = [:]
        private var isSettled = false
        private var settleToken = 0

        init(name: String, type: String, domain: String, session: BonjourSession) {
            self.name = name
            self.type = type
            self.domain = domain
            self.session = session
        }

        /// Nil until the machine has told us where it is.
        var host: DiscoveredHost? {
            guard port == CaracalProtocol.apiPort else { return nil }
            return DiscoveredHost(name: name, addresses: Array(addresses.values),
                                  complete: isSettled)
        }

        func close() {
            if let resolveRef { DNSServiceRefDeallocate(resolveRef) }
            if let addressRef { DNSServiceRefDeallocate(addressRef) }
            resolveRef = nil
            addressRef = nil
            settleToken += 1
        }

        func resolve() {
            guard resolveRef == nil else { return }
            var ref: DNSServiceRef?
            let error = DNSServiceResolve(&ref, 0, session.interfaceIndex, name, type, domain, { _, _, _, error, _, target, port, _, _, context in
                guard let context, error == kDNSServiceErr_NoError, let target else { return }
                Unmanaged<Service>.fromOpaque(context).takeUnretainedValue()
                    .resolved(target: String(cString: target), port: UInt16(bigEndian: port))
            }, Unmanaged.passUnretained(self).toOpaque())
            guard error == kDNSServiceErr_NoError, let ref else { return }
            resolveRef = ref
            DNSServiceSetDispatchQueue(ref, session.queue)
        }

        private func resolved(target: String, port: UInt16) {
            self.port = port
            session.schedulePublish()
            guard self.target?.caseInsensitiveCompare(target) != .orderedSame else { return }
            self.target = target
            if let addressRef { DNSServiceRefDeallocate(addressRef) }
            addressRef = nil
            addresses.removeAll()

            var ref: DNSServiceRef?
            let families = DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6)
            let error = DNSServiceGetAddrInfo(&ref, 0, session.interfaceIndex, families, target, { _, flags, interface, error, _, address, _, context in
                guard let context else { return }
                let service = Unmanaged<Service>.fromOpaque(context).takeUnretainedValue()
                // "No such record" is an answer too: that family is empty.
                let text = error == kDNSServiceErr_NoError
                    ? address.flatMap { DiscoveredAddress.text($0) } : nil
                service.heard(text, added: flags & UInt32(kDNSServiceFlagsAdd) != 0,
                              interface: interface)
            }, Unmanaged.passUnretained(self).toOpaque())
            guard error == kDNSServiceErr_NoError, let ref else { return }
            addressRef = ref
            DNSServiceSetDispatchQueue(ref, session.queue)
            settle()
        }

        private func heard(_ address: String?, added: Bool, interface: UInt32) {
            if let address {
                let sighted = Sighted(address: address, interface: interface)
                if added {
                    addresses[sighted] = DiscoveredAddress.zoned(address, interfaceIndex: interface)
                } else {
                    addresses[sighted] = nil
                }
            }
            settle()
            session.schedulePublish()
        }

        /// Restarts the quiet period. The set is incomplete until it ends, so
        /// a record that lapses and comes straight back is not read as gone.
        private func settle() {
            isSettled = false
            settleToken += 1
            let token = settleToken
            session.queue.asyncAfter(deadline: .now() + BonjourSession.settleDelay) { [weak self] in
                guard let self, self.settleToken == token else { return }
                self.isSettled = true
                self.session.schedulePublish()
            }
        }
    }
}
