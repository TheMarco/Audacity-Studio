import Foundation

/// Errors thrown while parsing or expanding an RFC 6570 URI template.
///
/// Only the scalar subset used by `resources/templates/list` is supported:
/// simple (`{x}`), reserved (`{+x}`), fragment (`{#x}`), label (`{.x}`),
/// path (`{/x}`), path-parameter (`{;x}`), query (`{?x}`) and continuation
/// (`{&x}`) expressions, plus the scalar prefix modifier (`{x:3}`).
enum MCPResourceTemplateError: LocalizedError {
    case emptyExpression
    case unterminatedExpression(String)
    case unbalancedBrace
    case nestedExpression
    case invalidOperator(Character)
    case emptyVariableList
    case emptyVariableName(String)
    case invalidVariableName(String)
    case invalidPrefix(String)

    var errorDescription: String? {
        switch self {
        case .emptyExpression:
            return "Malformed URI template: empty expression \"{}\"."
        case .unterminatedExpression(let text):
            return "Malformed URI template: unterminated expression \"{\(text)\"."
        case .unbalancedBrace:
            return "Malformed URI template: unbalanced \"}\" without matching \"{\"."
        case .nestedExpression:
            return "Malformed URI template: nested \"{\" inside an expression."
        case .invalidOperator(let op):
            return "Malformed URI template: unsupported operator \"\(op)\"."
        case .emptyVariableList:
            return "Malformed URI template: expression has no variables."
        case .emptyVariableName(let raw):
            return "Malformed URI template: empty variable name in \"{\(raw)}\"."
        case .invalidVariableName(let name):
            return "Malformed URI template: invalid variable name \"\(name)\"."
        case .invalidPrefix(let spec):
            return "Malformed URI template: invalid prefix modifier in \"\(spec)\" (expected \":1\"…\":9999\")."
        }
    }
}

/// RFC 6570 URI template for MCP `resources/templates/list`.
///
/// Foundation-only scalar subset (no composite list/map expansion, no
/// network access). Undefined arguments are omitted; the UI prompts for
/// the ordered field names in ``variables``.
struct MCPResourceTemplate {
    /// The original template string.
    let template: String
    /// Ordered unique variable names, for prompting in order of appearance.
    let variables: [String]

    private struct VarSpec {
        var name: String
        var prefix: Int?
    }

    private struct Expression {
        var op: Character?
        var specs: [VarSpec]
    }

    private enum Segment {
        case literal(String)
        case expression(Expression)
    }

    private let segments: [Segment]

    init(_ template: String) throws {
        var segments: [Segment] = []
        var ordered: [String] = []
        var seen = Set<String>()
        var index = template.startIndex
        while index != template.endIndex {
            let char = template[index]
            if char == "{" {
                guard let close = template[index...].firstIndex(of: "}") else {
                    throw MCPResourceTemplateError.unterminatedExpression(String(template[index...]))
                }
                let next = template.index(after: index)
                let raw = String(template[next..<close])
                if raw.contains("{") {
                    throw MCPResourceTemplateError.nestedExpression
                }
                let expression = try Self.parseExpression(raw)
                for spec in expression.specs where !seen.contains(spec.name) {
                    seen.insert(spec.name)
                    ordered.append(spec.name)
                }
                segments.append(.expression(expression))
                index = template.index(after: close)
            } else if char == "}" {
                throw MCPResourceTemplateError.unbalancedBrace
            } else {
                let start = index
                while index != template.endIndex && template[index] != "{" && template[index] != "}" {
                    index = template.index(after: index)
                }
                segments.append(.literal(String(template[start..<index])))
            }
        }
        self.template = template
        self.variables = ordered
        self.segments = segments
    }

    func expand(_ arguments: [String: String]) throws -> String {
        var result = ""
        for segment in segments {
            switch segment {
            case .literal(let text):
                result += text
            case .expression(let expression):
                result += Self.expandExpression(expression, with: arguments)
            }
        }
        return result
    }

    // MARK: - Parsing

    private static func parseExpression(_ raw: String) throws -> Expression {
        if raw.isEmpty {
            throw MCPResourceTemplateError.emptyExpression
        }
        let operators: Set<Character> = ["+", "#", ".", "/", ";", "?", "&"]
        var op: Character?
        var body = raw
        if let first = raw.first, operators.contains(first) {
            op = first
            body = String(raw.dropFirst())
        } else if let first = raw.first, first == "!" || first == "=" || first == "|" || first == "@" {
            throw MCPResourceTemplateError.invalidOperator(first)
        }
        if body.isEmpty {
            throw MCPResourceTemplateError.emptyVariableList
        }
        let parts = body.split(separator: ",", omittingEmptySubsequences: false)
        var specs: [VarSpec] = []
        for part in parts {
            let spec = try parseVarSpec(String(part), raw: raw)
            specs.append(spec)
        }
        return Expression(op: op, specs: specs)
    }

    private static func parseVarSpec(_ part: String, raw: String) throws -> VarSpec {
        if part.isEmpty {
            throw MCPResourceTemplateError.emptyVariableName(raw)
        }
        var work = part
        if work.hasSuffix("*") {
            // Explode modifier: accepted for compatibility; scalars expand identically.
            work = String(work.dropLast())
            if work.isEmpty {
                throw MCPResourceTemplateError.emptyVariableName(raw)
            }
        }
        var prefix: Int?
        if let colon = work.firstIndex(of: ":") {
            let namePart = String(work[..<colon])
            let after = work.index(after: colon)
            let numPart = after < work.endIndex ? String(work[after...]) : ""
            if namePart.isEmpty {
                throw MCPResourceTemplateError.emptyVariableName(raw)
            }
            if part.hasSuffix("*") || numPart.first == "0" || !numPart.allSatisfy({ $0.isASCII && $0.isNumber }) {
                throw MCPResourceTemplateError.invalidPrefix(part)
            }
            guard let value = Int(numPart), value > 0, value <= 9_999 else {
                throw MCPResourceTemplateError.invalidPrefix(part)
            }
            prefix = value
            work = namePart
        }
        try validateName(work)
        return VarSpec(name: work, prefix: prefix)
    }

    private static func validateName(_ name: String) throws {
        if name.isEmpty {
            throw MCPResourceTemplateError.emptyVariableName(name)
        }
        if name.hasPrefix(".") || name.hasSuffix(".") || name.contains("..") {
            throw MCPResourceTemplateError.invalidVariableName(name)
        }
        var index = name.startIndex
        while index != name.endIndex {
            let char = name[index]
            if char == "%" {
                let first = name.index(after: index)
                guard first != name.endIndex else {
                    throw MCPResourceTemplateError.invalidVariableName(name)
                }
                let second = name.index(after: first)
                guard second != name.endIndex else {
                    throw MCPResourceTemplateError.invalidVariableName(name)
                }
                if !name[first].isHexDigit || !name[second].isHexDigit {
                    throw MCPResourceTemplateError.invalidVariableName(name)
                }
                index = name.index(after: second)
                continue
            }
            let scalar = String(char)
            let allowed = scalar.rangeOfCharacter(from: .alphanumerics) != nil || char == "_" || char == "."
            if !allowed {
                throw MCPResourceTemplateError.invalidVariableName(name)
            }
            index = name.index(after: index)
        }
    }

    // MARK: - Expansion

    private static func expandExpression(_ expression: Expression, with arguments: [String: String]) -> String {
        let config = config(for: expression.op)
        var parts: [String] = []
        for spec in expression.specs {
            guard let value = arguments[spec.name] else { continue }
            let truncated: String
            if let prefix = spec.prefix {
                truncated = String(value.prefix(prefix))
            } else {
                truncated = value
            }
            let encoded = pctEncode(truncated, allowReserved: config.allowReserved)
            if config.named {
                if encoded.isEmpty {
                    parts.append(spec.name + config.ifemp)
                } else {
                    parts.append(spec.name + "=" + encoded)
                }
            } else {
                parts.append(encoded)
            }
        }
        if parts.isEmpty {
            return ""
        }
        return config.prefix + parts.joined(separator: config.separator)
    }

    private static func config(for op: Character?) -> (prefix: String, separator: String, named: Bool, ifemp: String, allowReserved: Bool) {
        switch op {
        case "+":
            return ("", ",", false, "", true)
        case "#":
            return ("#", ",", false, "", true)
        case ".":
            return (".", ".", false, "", false)
        case "/":
            return ("/", "/", false, "", false)
        case ";":
            return (";", ";", true, "", false)
        case "?":
            return ("?", "&", true, "=", false)
        case "&":
            return ("&", "&", true, "=", false)
        default:
            return ("", ",", false, "", false)
        }
    }

    private static func pctEncode(_ value: String, allowReserved: Bool) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let reserved: Set<UInt8> = Set(":/?#[]@!$&'()*+,;=".utf8)
        var output = ""
        output.reserveCapacity(value.utf8.count)
        var index = value.startIndex
        while index != value.endIndex {
            let char = value[index]
            if allowReserved && char == "%" {
                let first = value.index(after: index)
                if first != value.endIndex {
                    let second = value.index(after: first)
                    if second != value.endIndex && value[first].isHexDigit && value[second].isHexDigit {
                        output.append("%")
                        output.append(value[first])
                        output.append(value[second])
                        index = value.index(after: second)
                        continue
                    }
                }
                output.append("%25")
                index = value.index(after: index)
                continue
            }
            if char.isASCII {
                guard let byte = char.asciiValue else {
                    index = value.index(after: index)
                    continue
                }
                if unreserved.contains(Unicode.Scalar(byte)) || (allowReserved && reserved.contains(byte)) {
                    output.append(char)
                } else {
                    output.append(String(format: "%%%02X", byte))
                }
                index = value.index(after: index)
            } else {
                for byte in String(char).utf8 {
                    output.append(String(format: "%%%02X", byte))
                }
                index = value.index(after: index)
            }
        }
        return output
    }
}
