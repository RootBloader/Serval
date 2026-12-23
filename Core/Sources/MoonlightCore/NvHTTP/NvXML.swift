import Foundation

/// Value tree for GameStream XML responses. Every endpoint answers with a
/// `<root status_code="...">` element whose children are flat key/value
/// fields such as serverinfo, pairing, launch, resume, and cancel.
struct NvXMLElement: Sendable, Hashable {
    var name: String
    var attributes: [String: String]
    var text: String
    var children: [NvXMLElement]

    /// Text of the first direct child with the given element name,
    /// whitespace-trimmed; nil when absent.
    func child(_ name: String) -> String? {
        children.first { $0.name == name }?.trimmedText
    }

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension NvXMLElement {
    /// Parses a complete XML document into an element tree.
    /// - Throws: `NvHTTPError.malformedResponse` when the body is truncated
    ///   or not XML at all.
    static func parse(_ data: Data) throws -> NvXMLElement {
        let builder = TreeBuilder()
        let parser = XMLParser(data: data)
        parser.delegate = builder
        guard parser.parse(), let root = builder.root else {
            throw NvHTTPError.malformedResponse
        }
        return root
    }

    /// Parses a response body and enforces the root `status_code`: 200 passes
    /// through, 401 means the host does not recognize this client as paired,
    /// anything else is a host-reported failure.
    static func validatedResponseRoot(_ data: Data) throws -> NvXMLElement {
        let root = try parse(data)
        guard let code = root.statusCode else {
            throw NvHTTPError.malformedResponse
        }
        switch code {
        case 200:
            return root
        case 401:
            throw NvHTTPError.unpaired
        default:
            throw NvHTTPError.serverError(code: code, message: root.statusMessage)
        }
    }

    /// Status-checks a response and flattens its leaf children into a
    /// name-to-text dictionary, the shape launch/resume/cancel replies take.
    static func validatedFields(_ data: Data) throws -> [String: String] {
        try validatedResponseRoot(data).leafFields
    }

    /// Root `status_code` attribute, when present and numeric.
    var statusCode: Int? {
        attributes["status_code"].flatMap(Int.init)
    }

    /// Root `status_message` attribute; empty strings read as absent.
    var statusMessage: String? {
        attributes["status_message"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Direct children that carry text rather than nested elements,
    /// as a name-to-trimmed-text dictionary.
    var leafFields: [String: String] {
        var fields: [String: String] = [:]
        for child in children where child.children.isEmpty {
            fields[child.name] = child.trimmedText
        }
        return fields
    }
}

/// XMLParser delegate that folds the document into `NvXMLElement` values.
/// Used synchronously inside `NvXMLElement.parse`; never crosses isolation.
private final class TreeBuilder: NSObject, XMLParserDelegate {
    var root: NvXMLElement?
    private var stack: [NvXMLElement] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        stack.append(NvXMLElement(name: elementName, attributes: attributeDict, text: "", children: []))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !stack.isEmpty else { return }
        stack[stack.count - 1].text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        guard let finished = stack.popLast() else { return }
        if stack.isEmpty {
            root = finished
        } else {
            stack[stack.count - 1].children.append(finished)
        }
    }
}
