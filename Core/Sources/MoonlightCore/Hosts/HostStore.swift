import Foundation

/// JSON-backed persistence for the host list. One in-memory array, saved on
/// every mutation; no cache layers. The default location is
/// `~/Library/Application Support/Serval/hosts.json`; tests inject a
/// temporary directory instead.
public actor HostStore {

    private let directory: URL
    private let fileURL: URL
    private var records: [HostRecord] = []
    /// Whether `records` reflects the file. Every mutation saves the whole
    /// array, so mutating before the first read would write an empty list over
    /// the user's paired hosts and their pinned certificates. Actor calls from
    /// independent tasks are not delivered in call order, so "the caller loads
    /// first" is not something this type can assume.
    private var didLoad = false

    /// - Parameter directory: Where `hosts.json` lives. Pass nil for the
    ///   default Application Support location.
    public init(directory: URL? = nil) {
        let resolved = directory
            ?? URL.applicationSupportDirectory.appending(path: "Serval", directoryHint: .isDirectory)
        self.directory = resolved
        self.fileURL = resolved.appending(path: "hosts.json")
    }

    /// Reads the host list from disk, replacing the in-memory copy. A missing
    /// file means an empty list, not an error.
    ///
    /// `didLoad` turns true only once `records` mirrors the file, or the file
    /// has been set aside. A read that throws leaves it false, so the next
    /// mutation reads again and throws too, instead of saving the empty array
    /// over a `hosts.json` that holds every paired host's pinned certificate.
    /// Bytes that arrive but are not a host list are moved to
    /// `hosts.json.unreadable` for the same reason, and the list starts empty
    /// so one bad file does not stop the app pairing anything again.
    public func load() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            records = []
            didLoad = true
            return
        }
        let data = try Data(contentsOf: fileURL)
        do {
            records = try JSONDecoder().decode([HostRecord].self, from: data)
        } catch {
            let aside = directory.appending(path: "hosts.json.unreadable")
            try? FileManager.default.removeItem(at: aside)
            try FileManager.default.moveItem(at: fileURL, to: aside)
            records = []
            didLoad = true
            throw error
        }
        didLoad = true
        if repairStoredAddresses() {
            // Best effort. The repaired list is what this process uses either
            // way, and the next successful save writes it out. Throwing here
            // hid a list that had loaded fine.
            try? save()
        }
    }

    /// Whether a record is one of the entries an older build wrote for every
    /// machine it saw.
    ///
    /// Discovery used to save a record for each host it found, so one visit to
    /// somebody else's network left permanent rows that could not be paired
    /// with and would not come back after being removed. Those records are
    /// identifiable: nothing else ever created one that is unpaired, was not
    /// added by hand, and holds no certificate.
    private static func isUnpairedDiscovery(_ record: HostRecord) -> Bool {
        record.pairState == .unpaired && !record.manuallyAdded && record.pinnedServerCertDER == nil
    }

    /// Throws out unpaired discovery leftovers that discovery cannot see.
    ///
    /// Presence is the test, not pairing. This used to run at ``load()``, where
    /// nothing has browsed yet and every such record therefore looked absent, so
    /// a host sitting on the network was deleted on the way in and had to be
    /// found again from scratch. Worse, a host that lost its pairing (its
    /// certificate was replaced, so ``HostRecord/revocation(from:authenticated:)``
    /// unpaired it) became indistinguishable from the legacy rows and was
    /// dropped along with its addresses on the next launch.
    ///
    /// Now it runs from ``merge(discovered:)``, which is the only moment that
    /// knows what is actually out there, and it keeps anything discovery
    /// vouched for.
    ///
    /// - Parameter seen: ids discovery matched this pass, reachable or not.
    /// - Returns: whether anything was dropped.
    private func dropUnpairedDiscoveries(keeping seen: Set<UUID>) -> Bool {
        let stale = records.filter { Self.isUnpairedDiscovery($0) && !seen.contains($0.id) }
        guard !stale.isEmpty else { return false }
        ServalLog.event(.hostStoreDroppedStale, """
            dropping \(stale.count) stored host\(stale.count == 1 ? "" : "s") \
            that discovery saved without a pairing and can no longer see: \
            \(stale.map(\.name).joined(separator: ", "))
            """)
        records.removeAll { record in stale.contains { $0.id == record.id } }
        return true
    }

    /// Rewrites addresses an older build stored in a form no request can use.
    /// Returns whether anything changed.
    private func repairStoredAddresses() -> Bool {
        var changed = false
        for index in records.indices {
            let before = records[index].addresses
            var repaired = before
            repaired.local = before.local.map(DiscoveredAddress.normalizedStoredAddress)
            repaired.ipv6 = before.ipv6.map(DiscoveredAddress.normalizedStoredAddress)
            repaired.remote = before.remote.map(DiscoveredAddress.normalizedStoredAddress)
            repaired.manual = before.manual.map(DiscoveredAddress.normalizedStoredAddress)
            repaired.lastKnownGood = before.lastKnownGood.map(DiscoveredAddress.normalizedStoredAddress)
            repaired.aliases = before.aliases.map(DiscoveredAddress.normalizedStoredAddress)

            // A record written before v0.4.0 could only have put an IPv6-only
            // host's address in `local`, because nothing ever wrote `ipv6`. A
            // paired record is never rebuilt, so without this it keeps that
            // shape forever and the detail view never shows the row.
            if let local = repaired.local,
               let global = HostDiscovery.globalUnicastIPv6(local) {
                repaired.ipv6 = repaired.ipv6 ?? global
                repaired.local = nil
            }

            // A store written while the probe race had no family preference
            // could put a global v6 into `lastKnownGood` and stay poisoned
            // forever on its own, because a paired record is never rebuilt:
            // the v6 fronts the candidates, scopes the host remote, and caps
            // every wired stream at the away-from-home bitrate. Put the LAN
            // or hand-typed address back in front when one exists; the v6
            // answer is still held in `ipv6`, and if that address is the one
            // that is actually dead, the next refresh's grace-window probe
            // (`HostProbe.firstResponding`) re-earns the v6 honestly.
            if let lastKnownGood = repaired.lastKnownGood,
               HostDiscovery.globalUnicastIPv6(lastKnownGood) != nil,
               let preferred = repaired.local ?? repaired.manual {
                repaired.lastKnownGood = preferred
            }

            if repaired != before {
                records[index].addresses = repaired
                changed = true
            }
        }
        return changed
    }

    /// Reads the file once if nobody has yet, so a mutation can never save an
    /// empty array over a populated file.
    private func loadIfNeeded() throws {
        guard !didLoad else { return }
        try load()
    }

    /// All known hosts, in stored order. Empty until `load()` has run.
    public func all() -> [HostRecord] {
        records
    }

    /// Inserts the record, or replaces the existing record with the same `id`.
    public func upsert(_ record: HostRecord) throws {
        try loadIfNeeded()
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        try save()
    }

    /// Removes the record with the given `id`. Removing an unknown id is a
    /// no-op and does not rewrite the file.
    public func remove(id: UUID) throws {
        try loadIfNeeded()
        let before = records.count
        records.removeAll { $0.id == id }
        if records.count != before {
            try save()
        }
    }

    /// Folds discovery results into the stored list.
    ///
    /// Each discovered host is matched against existing records on `hostUUID`
    /// first, then on (address, port). A match fills blank fields; a manual
    /// record's name and port are never overwritten, while any other record
    /// tracks the advertised name, address, and port.
    ///
    /// A host nothing is stored for does not become a stored record here. It
    /// comes back in ``DiscoveryResult/discoverable``, in memory, and stays
    /// there: seeing a PC on the network is not a reason to write it down and
    /// keep it forever, and doing that was how one visit to a friend's Wi-Fi
    /// left a permanent entry nobody could pair with. Pairing is what saves a
    /// host; until then this file is not touched.
    public func merge(discovered: [DiscoveredHost]) throws -> DiscoveryResult {
        try loadIfNeeded()
        var changed = false
        var unknown: [HostRecord] = []
        var unresolved: [DiscoveredHost] = []
        // Records discovery vouched for on this pass. Matched before the
        // reachability guard on purpose: a host whose advertisement did not
        // resolve is still a host that is there, and letting it fall through to
        // the sweep below would delete the row for a PC in the next room whose
        // AP happens to be isolating clients this second.
        var seen = Set<UUID>()
        for host in discovered {
            if let index = HostRecord.index(matching: host, in: records) {
                seen.insert(records[index].id)
            }
            // An advertisement nothing could connect to has no address to match
            // on and no address to store, so it never becomes a record. It is
            // still worth reporting; see `DiscoveryResult.unresolved`.
            guard host.reachable else {
                unresolved.append(host)
                continue
            }
            if let index = HostRecord.index(matching: host, in: records) {
                changed = records[index].apply(host) || changed
            } else if let index = HostRecord.index(matching: host, in: unknown) {
                // Two advertisements for one machine in the same batch. They
                // used to fold together because the first one had already been
                // appended to `records`; they have to keep folding together
                // now that it has not.
                unknown[index].apply(host)
            } else {
                unknown.append(HostRecord(discovered: host))
            }
        }
        // Only on a pass that actually heard something. Bonjour reports an empty
        // set while the browser is still starting and whenever the interface
        // moves, and treating that silence as "nothing is out there" would clear
        // the list on every network change.
        if !discovered.isEmpty {
            changed = dropUnpairedDiscoveries(keeping: seen) || changed
        }
        if changed {
            try save()
        }
        // A machine that answered on one pass and is blocked on the next should
        // read as the host it already is, not as an anonymous blocked
        // advertisement beside itself. Bonjour hands out the same instance name
        // either way, so a name already spoken for by a row is dropped here.
        let named = Set((records + unknown).map(\.name))
        return DiscoveryResult(records: records, discoverable: unknown,
                               unresolved: unresolved.filter { !named.contains($0.name) })
    }

    /// Files away what a host reported about itself and returns the updated
    /// list.
    ///
    /// This is where a machine stops being several entries. serverinfo carries
    /// the host's `uniqueid` plus the addresses it knows itself by, so a
    /// record typed in as an IP and a record discovered by name are recognized
    /// here as one PC and folded together, keeping whichever half holds the
    /// pairing.
    @discardableResult
    public func record(serverInfo: ServerInfo, respondingAddress: String,
                       for id: UUID, mac: String? = nil) throws -> [HostRecord] {
        try loadIfNeeded()
        guard let index = records.firstIndex(where: { $0.id == id }) else { return records }

        let changed = records[index].absorb(serverInfo: serverInfo,
                                            respondingAddress: respondingAddress, mac: mac)
        let collapsed = collapseDuplicates()
        if changed || collapsed {
            try save()
        }
        return records
    }

    /// Hands a discovered row to the stored record that turns out to own it,
    /// and returns that record. Nil when nothing on disk claims the uuid, which
    /// is the ordinary case for a machine this Mac has never paired with.
    ///
    /// Bonjour advertisements carry no uuid, so ``merge(discovered:)`` can only
    /// match a discovery against a stored record by address, and a record added
    /// by name shares no address string with the same machine advertised as
    /// `192.168.1.43`. The probe that follows is what settles it: serverinfo
    /// names the machine, and a uuid already on disk means the row is a host
    /// this Mac keeps, reached at an address its record did not know. Filing
    /// those addresses here is what lets the caller retire the duplicate row,
    /// and what stops the same address being typed in again as a new host.
    ///
    /// Only addresses and the MAC cross over. The row is unpaired by
    /// definition, since pairing is what would have written it down, so it
    /// holds no certificate and no pairing worth keeping.
    @discardableResult
    public func claim(_ discovered: HostRecord) throws -> HostRecord? {
        try loadIfNeeded()
        guard let uuid = discovered.hostUUID,
              let index = records.firstIndex(where: { $0.hostUUID == uuid }) else { return nil }

        let original = records[index]
        records[index].addresses.fillBlanks(from: discovered.addresses)
        if records[index].mac == nil {
            records[index].mac = discovered.mac
        }
        if records[index] != original {
            ServalLog.event(.hostStoreFoldedAddress, """
                \(discovered.name) is \(original.name) at \
                another address; folding it into the stored record
                """)
            try save()
        }
        return records[index]
    }

    /// Folds records that describe the same machine into one.
    ///
    /// Two records are the same machine when they report the same `uniqueid`,
    /// or when they share an address on the same port and neither has claimed
    /// a different uuid. The survivor is whichever one carries the pairing,
    /// because that is the half holding the pinned certificate; a manual
    /// record wins the tie so the name the user chose survives.
    private func collapseDuplicates() -> Bool {
        var survivors: [HostRecord] = []
        var changed = false

        for record in records {
            guard let existing = survivors.firstIndex(where: { isSameMachine($0, record) }) else {
                survivors.append(record)
                continue
            }
            survivors[existing] = merged(survivors[existing], record)
            changed = true
        }

        if changed {
            records = survivors
        }
        return changed
    }

    private func isSameMachine(_ a: HostRecord, _ b: HostRecord) -> Bool {
        if let left = a.hostUUID, let right = b.hostUUID {
            return left == right
        }
        return a.port == b.port && a.addresses.intersects(b.addresses)
    }

    private func merged(_ a: HostRecord, _ b: HostRecord) -> HostRecord {
        // The paired half owns the pinned certificate, so it has to survive;
        // otherwise the user would silently need to pair again.
        let paired = a.pairState == .paired ? a : (b.pairState == .paired ? b : nil)
        let manual = a.manuallyAdded ? a : (b.manuallyAdded ? b : nil)
        var winner = paired ?? manual ?? a
        let other = winner.id == a.id ? b : a
        // Both halves paired is a state only the late dedupe reaches: two
        // records added while the host was silent, each paired before a probe
        // learned they were one machine. `a` is the older record and wins the
        // `paired` pick above; the younger pairing is dropped, and one line
        // says so because a pinned certificate is going away.
        if a.pairState == .paired, b.pairState == .paired {
            ServalLog.event(.hostStoreMergedPaired, """
                \(a.name) and \(b.name) describe the same \
                machine and both paired; keeping the older record \
                \(winner.name) and its pairing
                """)
        }

        winner.addresses.fillBlanks(from: other.addresses)
        winner.hostUUID = winner.hostUUID ?? other.hostUUID
        winner.pinnedServerCertDER = winner.pinnedServerCertDER ?? other.pinnedServerCertDER
        winner.iconSymbolName = winner.iconSymbolName ?? other.iconSymbolName
        if winner.pinnedServerCertDER != nil, other.pairState == .paired {
            winner.pairState = .paired
        }
        winner.manuallyAdded = a.manuallyAdded || b.manuallyAdded
        // An address makes a poor label next to a name the host advertises.
        if winner.name.isEmpty || winner.addresses.candidates.contains(winner.name) {
            winner.name = other.name
        }
        return winner
    }

    /// Serializes the list and swaps it into place: write a temp file in the
    /// same directory, then rename over `hosts.json` so readers never see a
    /// half-written file.
    private func save() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(records)
        // Unique temp name: a fixed one lets two stores over the same
        // directory write each other's half-serialized bytes before either
        // renames.
        let tempURL = directory.appending(path: ".hosts.json.\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL)
            guard rename(tempURL.path, fileURL.path) == 0 else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                throw POSIXError(code)
            }
        } catch {
            // A full disk or a refused rename would otherwise leave a stray
            // temp file behind on every attempt.
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
