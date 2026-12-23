import Foundation

/// A JSON value from the host's `/config` document.
///
/// Schema defaults are heterogeneous: `qp` carries an int, `key_repeat_frequency`
/// a double, `keybindings` an array, `dd_mode_remapping` an object, and eleven
/// keys carry nothing at all. One enum holds all of it without flattening
/// anything to a string, and the same shape goes back out in a POST body.
public indirect enum HostConfigJSON: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([HostConfigJSON])
    case object([String: HostConfigJSON])
}

extension HostConfigJSON: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([HostConfigJSON].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: HostConfigJSON].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container,
                                                   debugDescription: "not a JSON value")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension HostConfigJSON {
    /// The value as the text an editing control starts from. Containers render
    /// as compact JSON, which is also what the raw editors for `keybindings`
    /// and `dd_mode_remapping` accept back.
    public var editableText: String {
        switch self {
        case .null: return ""
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .double(let value):
            // 24.9 stays "24.9", not "24.900000000000002".
            return value == value.rounded() && abs(value) < 1e15
                ? String(Int(value)) : String(value)
        case .string(let value): return value
        case .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(self) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

/// How a schema entry says it takes effect.
public enum HostConfigEffect: Sendable, Hashable {
    /// Applies immediately, even mid-stream.
    case live
    /// Read when the next stream starts.
    case nextStream
    /// Read when the host process restarts.
    case restart
    /// An effect class this client predates. Rendered with the raw text
    /// rather than guessed into one of the known three.
    case unknown(String)

    init(wire: String) {
        switch wire {
        case "live": self = .live
        case "next-stream": self = .nextStream
        case "restart": self = .restart
        default: self = .unknown(wire)
        }
    }

    /// The badge on the row. Live keys carry none; their copy says
    /// "applies immediately" instead.
    public var badge: String? {
        switch self {
        case .live: return nil
        case .nextStream: return "next stream"
        case .restart: return "after restart"
        case .unknown(let raw): return raw
        }
    }
}

/// The control a schema type renders as.
public enum HostConfigKeyType: Sendable, Hashable {
    case int
    case double
    case bool
    case string
    case path
    case choice
    /// Enum whose options come from `enums[enum_source]`.
    case dynamicChoice
    case json
    case intMap
    case stringList
    /// A command, not a stored value: the row is a button, and pressing it
    /// posts `true` for the key through the same write path a setting uses.
    /// The host runs it and persists nothing, so there is no value to show,
    /// no default to fall back to, and nothing to stage.
    case action
    /// A type this client predates. Rendered read-only.
    case unknown(String)

    init(wire: String) {
        switch wire {
        case "int": self = .int
        case "double": self = .double
        case "bool": self = .bool
        case "string": self = .string
        case "path": self = .path
        case "enum": self = .choice
        case "enum_dynamic": self = .dynamicChoice
        case "json": self = .json
        case "int_map": self = .intMap
        case "string_list": self = .stringList
        case "action": self = .action
        default: self = .unknown(wire)
        }
    }
}

/// One entry from the host schema's `keys` array.
public struct HostConfigKey: Sendable, Hashable {
    public var name: String
    public var type: HostConfigKeyType
    public var group: String
    public var effect: HostConfigEffect
    /// Closed or half-open numeric bounds; `nil` in a slot is an open bound.
    public var lowerBound: Double?
    public var upperBound: Double?
    /// Options for `.choice`.
    public var values: [String]?
    /// Which `enums` list feeds a `.dynamicChoice`.
    public var enumSource: String?
    /// Compile-time default, absent for the runtime-computed keys.
    public var defaultValue: HostConfigJSON?
    public var writable: Bool
    public var executesCommand: Bool
    public var lockout: Bool
    public var deprecated: Bool

    public init(name: String, type: HostConfigKeyType, group: String,
                effect: HostConfigEffect, lowerBound: Double? = nil,
                upperBound: Double? = nil, values: [String]? = nil,
                enumSource: String? = nil, defaultValue: HostConfigJSON? = nil,
                writable: Bool = true, executesCommand: Bool = false,
                lockout: Bool = false, deprecated: Bool = false) {
        self.name = name
        self.type = type
        self.group = group
        self.effect = effect
        self.lowerBound = lowerBound
        self.upperBound = upperBound
        self.values = values
        self.enumSource = enumSource
        self.defaultValue = defaultValue
        self.writable = writable
        self.executesCommand = executesCommand
        self.lockout = lockout
        self.deprecated = deprecated
    }

    /// The host refuses writes, or the client refuses to send them:
    /// `global_prep_cmd` runs as SYSTEM on a service install.
    public var isReadOnly: Bool {
        !writable || executesCommand
    }

    /// Whether this row is a command rather than a stored value. An action
    /// has nothing to display, never joins the dirty set, and never rides
    /// along on a general write; it is sent on its own when pressed.
    public var isAction: Bool {
        type == .action
    }

    /// Whether a numeric text entry sits inside the schema's bounds.
    public func inRange(_ value: Double) -> Bool {
        if let lowerBound, value < lowerBound { return false }
        if let upperBound, value > upperBound { return false }
        return true
    }
}

extension HostConfigKey: Decodable {
    private enum CodingKeys: String, CodingKey {
        case name, type, group, effect, range, values
        case enumSource = "enum_source"
        case defaultValue = "default"
        case writable
        case executesCommand = "executes_command"
        case lockout, deprecated
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        type = HostConfigKeyType(wire: try container.decode(String.self, forKey: .type))
        group = try container.decode(String.self, forKey: .group)
        effect = HostConfigEffect(wire: try container.decode(String.self, forKey: .effect))
        // `range` is a two-slot array whose open bounds are JSON null.
        let range = try container.decodeIfPresent([Double?].self, forKey: .range)
        lowerBound = range?.first ?? nil
        upperBound = range?.count ?? 0 > 1 ? range?[1] : nil
        values = try container.decodeIfPresent([String].self, forKey: .values)
        enumSource = try container.decodeIfPresent(String.self, forKey: .enumSource)
        defaultValue = try container.decodeIfPresent(HostConfigJSON.self, forKey: .defaultValue)
        writable = try container.decodeIfPresent(Bool.self, forKey: .writable) ?? true
        executesCommand = try container.decodeIfPresent(Bool.self, forKey: .executesCommand) ?? false
        lockout = try container.decodeIfPresent(Bool.self, forKey: .lockout) ?? false
        deprecated = try container.decodeIfPresent(Bool.self, forKey: .deprecated) ?? false
    }
}

/// One monitor from `enums.displays`.
public struct HostConfigDisplay: Sendable, Hashable, Decodable {
    public var id: String
    public var friendlyName: String
    public var outputName: String

    private enum CodingKeys: String, CodingKey {
        case id
        case friendlyName = "friendly_name"
        case outputName = "output_name"
    }
}

/// The live option lists the host serves beside the schema.
public struct HostConfigEnums: Sendable, Hashable, Decodable {
    public var displays: [HostConfigDisplay]
    public var gamepads: [String]

    public init(displays: [HostConfigDisplay] = [], gamepads: [String] = []) {
        self.displays = displays
        self.gamepads = gamepads
    }

    private enum CodingKeys: String, CodingKey {
        case displays, gamepads
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        displays = try container.decodeIfPresent([HostConfigDisplay].self, forKey: .displays) ?? []
        gamepads = try container.decodeIfPresent([String].self, forKey: .gamepads) ?? []
    }
}

/// The whole `GET /config` document: the schema, the file's raw values, the
/// live enum sources, and the version token every write must carry.
public struct HostConfigDocument: Sendable, Hashable {
    public var schemaVersion: Int
    /// SHA-256 of the config file bytes, lowercase hex. Carried on every POST;
    /// the host answers 409 when the file moved underneath it.
    public var configVersion: String
    /// Schema entries, in the order the host serves them.
    public var keys: [HostConfigKey]
    /// Every key=value in the file, as raw strings. Entries with no schema row
    /// are never rendered and never sent; the host preserves them through
    /// every write.
    public var values: [String: String]
    public var enums: HostConfigEnums

    public init(schemaVersion: Int, configVersion: String, keys: [HostConfigKey],
                values: [String: String], enums: HostConfigEnums) {
        self.schemaVersion = schemaVersion
        self.configVersion = configVersion
        self.keys = keys
        self.values = values
        self.enums = enums
    }

    public func key(named name: String) -> HostConfigKey? {
        keys.first { $0.name == name }
    }

    public static func decode(_ data: Data) throws -> HostConfigDocument {
        try JSONDecoder().decode(Wire.self, from: data).document
    }

    private struct Wire: Decodable {
        var schemaVersion: Int
        var configVersion: String
        var keys: [HostConfigKey]
        var values: [String: String]?
        var enums: HostConfigEnums?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case configVersion = "config_version"
            case keys, values, enums
        }

        var document: HostConfigDocument {
            HostConfigDocument(schemaVersion: schemaVersion, configVersion: configVersion,
                               keys: keys, values: values ?? [:],
                               enums: enums ?? HostConfigEnums())
        }
    }
}
