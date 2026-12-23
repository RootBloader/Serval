import Foundation

/// How one indirect trackpad contact changed.
public enum TrackpadTouchPhase: String, Codable, Sendable {
    case down
    case move
    case up
    case cancel
}

/// One indirect trackpad contact in the protocol's top-left coordinate space.
public struct TrackpadTouchSample: Sendable, Equatable {
    public var pointerID: UInt32
    public var phase: TrackpadTouchPhase
    public var normalizedX: Float
    public var normalizedY: Float
    public var pressure: Float?

    public init(pointerID: UInt32,
                phase: TrackpadTouchPhase,
                normalizedX: Float,
                normalizedY: Float,
                pressure: Float? = nil) {
        self.pointerID = pointerID
        self.phase = phase
        self.normalizedX = Self.normalized(normalizedX)
        self.normalizedY = Self.normalized(normalizedY)
        if let pressure, pressure.isFinite {
            self.pressure = min(max(pressure, 0), 1)
        } else {
            self.pressure = nil
        }
    }

    private static func normalized(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

/// The fields passed to `LiSendTouchEvent`.
public struct EncodedTrackpadTouch: Sendable, Equatable {
    public var eventType: UInt8
    public var pointerID: UInt32
    public var normalizedX: Float
    public var normalizedY: Float
    public var pressure: Float

    public init(eventType: UInt8,
                pointerID: UInt32,
                normalizedX: Float,
                normalizedY: Float,
                pressure: Float) {
        self.eventType = eventType
        self.pointerID = pointerID
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
        self.pressure = pressure
    }
}

/// Assigns compact protocol IDs to AppKit touch identities.
///
/// AppKit can replace an `NSTouch` object during a gesture, but its identity
/// remains equal until the contact ends. The key is therefore the identity,
/// not the touch object.
public struct TrackpadTouchIDAllocator<Key: Hashable & Sendable>: Sendable {
    private var active: [Key: UInt32] = [:]
    private var reusable: [UInt32] = []
    private var nextID: UInt32 = 1

    public init() {}

    public var activeCount: Int { active.count }

    public mutating func pointerID(for key: Key) -> UInt32 {
        if let existing = active[key] {
            return existing
        }

        let assigned: UInt32
        if let reused = reusable.popLast() {
            assigned = reused
        } else {
            assigned = nextID
            if nextID < UInt32.max {
                nextID += 1
            }
        }
        active[key] = assigned
        return assigned
    }

    public func existingPointerID(for key: Key) -> UInt32? {
        active[key]
    }

    @discardableResult
    public mutating func release(_ key: Key) -> UInt32? {
        guard let released = active.removeValue(forKey: key) else { return nil }
        reusable.append(released)
        return released
    }

    /// Releases every identity after the caller sends one cancel-all event.
    public mutating func removeAll() {
        reusable.append(contentsOf: active.values)
        active.removeAll(keepingCapacity: true)
    }
}
