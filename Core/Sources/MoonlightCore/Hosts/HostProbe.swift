import Foundation

/// Finds which of a host's addresses actually answers.
public enum HostProbe {
    /// The address that answered, and what it said.
    public struct Result: Sendable, Equatable {
        public let address: String
        public let serverInfo: ServerInfo

        public init(address: String, serverInfo: ServerInfo) {
            self.address = address
            self.serverInfo = serverInfo
        }
    }

    /// Asks every candidate at once and keeps the answer from the address this
    /// client would rather use, not the one that happened to arrive first.
    ///
    /// Racing rather than walking the list in order is what keeps a dead
    /// address cheap: a machine that moved from one address to another would
    /// otherwise cost a full connect timeout per stale entry before anything
    /// worked, and a host list of four addresses would take most of a minute
    /// to decide it was reachable.
    ///
    /// The grace window is what keeps the race from deciding anything. A
    /// machine on the LAN answers on its LAN address, on whatever name was
    /// typed in, and on its global v6, all within microseconds, so whichever
    /// arrives first is scheduling noise. That winner is what gets written to
    /// `lastKnownGood`, so it fronts the candidates, decides the address the
    /// next stream connects by, and in the v6 case scopes the host `.remote`
    /// and caps a wired stream at the away-from-home bitrate. So an answer
    /// that is not from the best candidate is held for `preferenceGrace` while
    /// the rest finish, and anything better that answers inside the window
    /// takes its place. Only a host whose better addresses stay silent reports
    /// one of the others, which is then genuinely the address to connect by. A
    /// store-level veto was tried first and reverted: refusing to record the
    /// v6 answer stranded every connection on a dead v4 while the row showed
    /// online, the exact away-from-home case where v6 is all that works.
    ///
    /// Preference is the caller's `candidates` order, with LAN addresses ahead
    /// of routable ones and a global v6 last, so passing
    /// ``HostAddresses/probeOrder`` gets the LAN address of a host that has
    /// one. Nothing waits on the grace window once every candidate has
    /// reported, and the best candidate answering returns at once.
    ///
    /// A host is offline only when every candidate has failed.
    public static func firstResponding(
        candidates: [String],
        preferenceGrace: Duration = .milliseconds(250),
        probe: @escaping @Sendable (String) async -> ServerInfo?
    ) async -> Result? {
        guard !candidates.isEmpty else { return nil }
        let rank = ranking(of: candidates)

        enum Event: Sendable {
            case answer(Result)
            case graceExpired
        }
        return await withTaskGroup(of: Event?.self) { group in
            for address in candidates {
                group.addTask {
                    guard let info = await probe(address) else { return nil }
                    return .answer(Result(address: address, serverInfo: info))
                }
            }
            var held: Result?
            var heldRank = Int.max
            var outstanding = candidates.count
            var waitingOnGrace = false
            for await event in group {
                switch event {
                case .answer(let result):
                    outstanding -= 1
                    let answerRank = rank[result.address] ?? .max
                    if answerRank == 0 {
                        // The one nothing can beat answered; waiting gains
                        // nothing, and a cancelled probe frees its connection.
                        group.cancelAll()
                        return result
                    }
                    if answerRank < heldRank {
                        held = result
                        heldRank = answerRank
                    }
                    if !waitingOnGrace {
                        waitingOnGrace = true
                        group.addTask {
                            try? await Task.sleep(for: preferenceGrace)
                            return .graceExpired
                        }
                    }
                    if outstanding == 0 {
                        group.cancelAll()
                        return held
                    }
                case .graceExpired:
                    group.cancelAll()
                    return held
                case nil:
                    outstanding -= 1
                    if outstanding == 0 {
                        group.cancelAll()
                        return held
                    }
                }
            }
            return held
        }
    }

    /// Whether this is the answer the probe would keep if every candidate
    /// replied at once.
    ///
    /// Position of each candidate in preference order, best first. Duplicates
    /// keep their earliest position, so a repeated address cannot outrank
    /// itself.
    private static func ranking(of candidates: [String]) -> [String: Int] {
        let ordered = candidates.enumerated().sorted { lhs, rhs in
            let (left, right) = (tier(lhs.element), tier(rhs.element))
            return left == right ? lhs.offset < rhs.offset : left < right
        }
        var rank: [String: Int] = [:]
        for (position, entry) in ordered.enumerated() where rank[entry.element] == nil {
            rank[entry.element] = position
        }
        return rank
    }

    /// Whether no other candidate is a better kind of address than this one.
    static func isBestPath(_ address: String, among candidates: [String]) -> Bool {
        !candidates.contains { tier($0) < tier(address) }
    }

    /// How much an address is worth waiting for, before the caller's own
    /// order breaks the tie. A LAN address is the fast path and the one the
    /// automatic bitrate is chosen for; a global v6 comes last because on a
    /// dual-stack LAN it is the same machine by a slower name, and taking it
    /// would scope a wired stream as if it were going out to the internet.
    private static func tier(_ address: String) -> Int {
        if HostDiscovery.globalUnicastIPv6(address) != nil { return 2 }
        return HostAddresses.scope(of: address) == .local ? 0 : 1
    }
}
