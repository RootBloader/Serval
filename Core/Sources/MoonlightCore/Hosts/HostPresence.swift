import Foundation

/// The machines Bonjour can see that this Mac keeps no record of, and which of
/// them belong on screen.
///
/// An advertisement is a claim, not a host. It carries no identity, it outlives
/// a PC that lost power by up to 75 minutes, and with client isolation on the
/// router it arrives from a machine nothing can reach. So a machine appears
/// under Discoverable once it has answered, and leaves when it stops answering
/// or stops advertising. moonlight-qt draws the same line: its mDNS results
/// only ever queue a serverinfo request, and the reply is what makes a row.
///
/// A sighting that turns out to be a host already on disk is never shown. It
/// stays here as the live source of that host's addresses.
///
/// Time is passed in and nothing here waits, so every rule can be tested.
public struct HostPresence: Sendable {
    public typealias Instant = ContinuousClock.Instant

    /// How long a machine keeps its row after its advertisement goes. A Wi-Fi
    /// roam withdraws every advertisement and brings them back moments later.
    public static let departureGrace = Duration.seconds(3)
    /// How long a machine may advertise without answering before the list says
    /// so. A PC that is starting up advertises before its server is ready.
    public static let silenceGrace = Duration.seconds(15)

    private enum Contact {
        /// Never answered since it appeared.
        case none
        case answered
        /// Answered, with a Caracal version Serval can't use.
        case incompatible
        /// Answered before, and has stopped. Asleep, most likely.
        case silent
        /// What answered is a machine another advertisement already stands for.
        /// A cached advertisement does this when its address has since gone to
        /// a different PC. It is hidden and still asked, so it can turn out to
        /// be its own machine again.
        case duplicate
    }

    private struct Sighting {
        /// `id` is the row's identity, kept across renames and address changes.
        var record: HostRecord
        /// The advertisement, with the proven uuid and answering address.
        var discovered: DiscoveredHost
        /// The service name, lowercased.
        var name: String
        var isAdvertised = true
        var firstHeard: Instant
        var lastHeard: Instant
        var contact = Contact.none
        var misses = 0
        /// Whether some advertised address has not been tied to this machine by
        /// an answer yet.
        var needsProof = true
        /// Taken off the Not answering list by the user, until it answers.
        var isHidden = false
        /// The stored record for this machine, when there is one.
        var ownerID: UUID?
    }

    private var sightings: [Sighting] = []
    /// Row ids of machines that left, by service name, so one that comes back
    /// is the same row.
    private var formerIDs: [String: UUID] = [:]

    public init() {}

    private mutating func remove(at index: Int) {
        let sighting = sightings.remove(at: index)
        formerIDs[sighting.name] = sighting.record.id
    }

    // MARK: - What discovery reports

    /// Takes in the current set of advertisements.
    ///
    /// - Returns: The ids to ask right away. Those are machines that are new,
    ///   are back, or have an address nobody has checked, & any whose
    ///   advertisement just went, where one question settles whether the
    ///   machine did too. For a stored host it is the stored record's id, so a
    ///   PC that shuts down or wakes changes status without waiting for a poll.
    public mutating func ingest(_ hosts: [DiscoveredHost], at now: Instant) -> [UUID] {
        var ask: [UUID] = []
        var heard = Set<UUID>()
        for host in hosts {
            let name = host.name.lowercased()
            guard let index = sightings.firstIndex(where: { $0.name == name }) else {
                var record = HostRecord(discovered: host)
                if let former = formerIDs.removeValue(forKey: name), !contains(former) {
                    record.id = former
                }
                sightings.append(Sighting(record: record, discovered: host, name: name,
                                          firstHeard: now, lastHeard: now))
                heard.insert(record.id)
                ask.append(record.id)
                continue
            }
            // The same service heard in two domains is one machine.
            guard heard.insert(sightings[index].record.id).inserted else { continue }

            var fresh = host
            let known = sightings[index].discovered
            let isNewAddress = !Set(host.addresses).isSubset(of: known.addresses)
            fresh.hostUUID = known.hostUUID
            if host.addresses.contains(known.host) {
                fresh.host = known.host
            }
            if !sightings[index].isAdvertised {
                sightings[index].isAdvertised = true
                if let owner = sightings[index].ownerID {
                    ask.append(owner)
                } else if sightings[index].contact != .answered {
                    ask.append(sightings[index].record.id)
                }
            }
            if isNewAddress {
                sightings[index].needsProof = true
                if !ask.contains(sightings[index].record.id) {
                    ask.append(sightings[index].record.id)
                }
            }
            sightings[index].discovered = fresh
            sightings[index].lastHeard = now
            sightings[index].record.apply(fresh)
            // Nothing is stored for this machine, so an address it gave up is
            // only a wrong place to ask.
            let addresses = sightings[index].record.addresses
            if let last = addresses.lastKnownGood, last != addresses.manual,
               !fresh.addresses.contains(last) {
                sightings[index].record.addresses.lastKnownGood = nil
            }
        }
        for index in sightings.indices
        where sightings[index].isAdvertised && !heard.contains(sightings[index].record.id) {
            sightings[index].isAdvertised = false
            sightings[index].lastHeard = now
            if let owner = sightings[index].ownerID {
                ask.append(owner)
            } else if sightings[index].contact == .answered {
                ask.append(sightings[index].record.id)
            }
        }
        return ask
    }

    // MARK: - What probes report

    /// The machine behind a sighting answered and said who it is.
    ///
    /// - Returns: The id the answer was filed under. It differs from `id` when
    ///   the uuid shows this is a machine already listed under another name,
    ///   which is what renaming a PC looks like. The older row's id survives,
    ///   so a selection made on it does too.
    @discardableResult
    public mutating func answered(_ id: UUID, serverInfo: ServerInfo, at address: String,
                                  mac: String? = nil) -> UUID? {
        guard var index = sightings.firstIndex(where: { $0.record.id == id }) else { return nil }
        var contact = Contact.answered
        if let uuid = serverInfo.uniqueID, !uuid.isEmpty,
           let other = sightings.firstIndex(where: {
               $0.discovered.hostUUID == uuid && $0.record.id != id && $0.contact != .duplicate
           }) {
            if sightings[other].isAdvertised {
                // Two live advertisements, one machine: the PC was renamed, or
                // one of them is a leftover at an address this PC now has. The
                // one that goes by the PC's own name speaks for it.
                let hostname = serverInfo.hostname?.lowercased()
                if sightings[index].name == hostname, sightings[other].name != hostname {
                    let newcomer = sightings[index].record
                    sightings[index].record = sightings[other].record
                    sightings[index].record.apply(sightings[index].discovered)
                    sightings[other].record = newcomer
                    sightings[other].contact = .duplicate
                } else {
                    contact = .duplicate
                }
            } else if sightings[index].isAdvertised {
                let newer = sightings.remove(at: index)
                index = other > index ? other - 1 : other
                sightings[index].name = newer.name
                sightings[index].discovered = newer.discovered
                sightings[index].isAdvertised = true
                sightings[index].lastHeard = newer.lastHeard
                sightings[index].record.apply(newer.discovered)
            }
        }
        sightings[index].contact = contact
        sightings[index].misses = 0
        sightings[index].isHidden = false
        sightings[index].needsProof = false
        sightings[index].discovered.hostUUID = serverInfo.uniqueID
        if sightings[index].discovered.addresses.contains(address) {
            sightings[index].discovered.host = address
        }
        sightings[index].record.absorb(serverInfo: serverInfo, respondingAddress: address, mac: mac)
        return sightings[index].record.id
    }

    /// The machine answered with a protocol version Serval can't use. It is
    /// there, and its row carries the reason.
    public mutating func answeredIncompatibly(_ id: UUID) {
        guard let index = sightings.firstIndex(where: { $0.record.id == id }) else { return }
        sightings[index].contact = .incompatible
        sightings[index].misses = 0
    }

    /// The machine did not answer, and the poll policy has given up on it for
    /// now. A row that has also stopped advertising is finished, unless it is
    /// `held` by something working on it. One that never answered has told us
    /// nothing new, so ``prune(at:holding:)`` decides about it.
    public mutating func missed(_ id: UUID, holding held: UUID? = nil) {
        guard let index = sightings.firstIndex(where: { $0.record.id == id }) else { return }
        guard sightings[index].isAdvertised || id == held
                || sightings[index].contact == .none else {
            remove(at: index)
            return
        }
        sightings[index].misses += 1
        if sightings[index].contact != .none {
            sightings[index].contact = .silent
        }
    }

    /// Forgets machines whose advertisement has been gone longer than
    /// ``departureGrace`` and that no longer answer. One that still answers
    /// keeps its row: it is there, whatever multicast on this network does.
    ///
    /// - Parameter held: A row something is working on, such as a pairing.
    public mutating func prune(at now: Instant, holding held: UUID? = nil) {
        for index in sightings.indices.reversed() {
            let sighting = sightings[index]
            if !sighting.isAdvertised, sighting.record.id != held,
               !(sighting.ownerID == nil && sighting.contact == .answered),
               sighting.lastHeard.duration(to: now) >= Self.departureGrace {
                remove(at: index)
            }
        }
    }

    /// This Mac's network is back. Losing it withdrew every advertisement, so
    /// each machine gets ``departureGrace`` from now to be heard again.
    public mutating func networkReturned(at now: Instant) {
        for index in sightings.indices where !sightings[index].isAdvertised {
            sightings[index].lastHeard = now
        }
    }

    // MARK: - Ownership

    /// Matches every sighting to the stored list. Run whenever that list
    /// changes: pairing with a host takes its row away, and removing one gives
    /// the row straight back, because the machine is still there.
    ///
    /// - Parameter answering: Ids of stored hosts that are online, so a removed
    ///   host that was offline doesn't come back as a row.
    public mutating func settleOwnership(among records: [HostRecord], answering: Set<UUID>) {
        let stored = Set(records.map(\.id))
        formerIDs = formerIDs.filter { !stored.contains($0.value) }
        for index in sightings.indices {
            let uuid = sightings[index].discovered.hostUUID
            let owner = records.first { $0.hostUUID != nil && $0.hostUUID == uuid }
                ?? records.first { $0.id == sightings[index].record.id }
            if let previous = sightings[index].ownerID, owner == nil {
                sightings[index].contact = answering.contains(previous) ? .answered : .silent
                sightings[index].needsProof = true
            }
            sightings[index].ownerID = owner?.id
            // Pairing saved this row under its own id. The sighting needs
            // another, or one id would name both.
            if owner?.id == sightings[index].record.id {
                sightings[index].record = HostRecord(discovered: sightings[index].discovered)
            }
        }
    }

    // MARK: - What to show and ask

    /// Rows for the Discoverable list, sorted by name.
    public func discoverable(holding held: UUID? = nil) -> [HostRecord] {
        sightings.filter { sighting in
            guard sighting.ownerID == nil else { return false }
            switch sighting.contact {
            case .answered, .incompatible: return true
            case .silent: return sighting.record.id == held
            case .none, .duplicate: return false
            }
        }
        .map(\.record)
        .sorted(by: Self.isOrderedByName)
    }

    private static func isOrderedByName(_ a: HostRecord, _ b: HostRecord) -> Bool {
        let order = a.name.localizedStandardCompare(b.name)
        return order == .orderedSame ? a.id.uuidString < b.id.uuidString
                                     : order == .orderedAscending
    }

    /// Machines that advertise and have never answered, sorted by name.
    ///
    /// Client isolation on a router looks like this, and so does a host
    /// firewall scoped to the wrong network profile: multicast gets through and
    /// nothing else does. A machine that answered earlier and stopped is not one
    /// of these. It went to sleep, and its advertisement hasn't expired.
    ///
    /// - Parameter stored: Hosts on disk. One that was asleep before Serval
    ///   opened has not proven it is the machine advertising, but a second row
    ///   under the same name would only say again that it's offline.
    public func unanswered(at now: Instant, besides stored: [HostRecord] = []) -> [HostRecord] {
        let taken = Set(stored.flatMap { [$0.name, $0.reportedName] }
            .compactMap { $0?.lowercased() })
        return sightings.filter {
            $0.ownerID == nil && $0.contact == .none && $0.misses >= 2 && !$0.isHidden
                && !taken.contains($0.name)
                && $0.firstHeard.duration(to: now) >= Self.silenceGrace
        }
        .map(\.record)
        .sorted(by: Self.isOrderedByName)
    }

    /// Takes a machine off the Not answering list. It is still asked, and
    /// answering puts it under Discoverable.
    public mutating func hide(_ id: UUID) {
        guard let index = sightings.firstIndex(where: { $0.record.id == id }) else { return }
        sightings[index].isHidden = true
    }

    /// Whether this is a machine that advertises and has never answered.
    public func hasNeverAnswered(_ id: UUID) -> Bool {
        sightings.first { $0.record.id == id }?.contact == Contact.none
    }

    /// Records to poll: every machine without a stored record, those with one
    /// while an advertised address is unproven, and leftovers, in case the
    /// machine they were for comes back.
    public var pollable: [HostRecord] {
        sightings.filter { $0.ownerID == nil || $0.needsProof || $0.contact == .duplicate }
            .map(\.record)
    }

    /// Advertisements an answer has tied to a machine, for the store to file.
    public var identified: [DiscoveredHost] {
        sightings.filter {
            $0.isAdvertised && !$0.needsProof && $0.contact == .answered
                && $0.discovered.hostUUID != nil
        }
            .map(\.discovered)
    }

    public func contains(_ id: UUID) -> Bool {
        sightings.contains { $0.record.id == id }
    }

    /// Where to ask a machine: everything it advertises, and an address the
    /// user typed for it.
    public func addresses(for id: UUID) -> [String] {
        guard let sighting = sightings.first(where: { $0.record.id == id }) else { return [] }
        let addresses = sighting.record.addresses
        let typed = ([addresses.manual].compactMap { $0 } + addresses.aliases)
            .filter { !sighting.discovered.addresses.contains($0) }
        return sighting.discovered.addresses + typed
    }

    /// Whether some other PC on this network has this uuid. A host is not
    /// "some other PC" to itself, so its own names are excluded.
    public func hasOtherMachine(uuid: String, besides names: [String?]) -> Bool {
        let own = Set(names.compactMap { $0?.lowercased() })
        return sightings.contains {
            $0.isAdvertised && $0.contact == .answered && $0.discovered.hostUUID == uuid
                && !own.contains($0.name)
        }
    }

    /// The stored record a sighting belongs to.
    public func owner(of id: UUID) -> UUID? {
        sightings.first { $0.record.id == id }?.ownerID
    }

    /// Files an address the user typed in for a machine already on screen.
    public mutating func file(address: String, for id: UUID) -> HostRecord? {
        guard let index = sightings.firstIndex(where: { $0.record.id == id }) else { return nil }
        sightings[index].record.addresses.absorb(address)
        return sightings[index].record
    }
}
