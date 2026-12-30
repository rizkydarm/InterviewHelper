import Foundation

public enum MatchResponseParser: Sendable, Equatable {
    public static func == (lhs: MatchResponseParser, rhs: MatchResponseParser) -> Bool {
        true
    }

    public static func parse(_ json: String, allowedIDs: Set<NoteID>) throws -> MatchSelection {
        var scanner = JSONScanner(bytes: Array(json.utf8))
        let root = try scanner.parseDocument()

        guard case .object(let pairs) = root else {
            throw MatchResponseError.invalidShape
        }

        var matchedIDValue: JSONValue?
        var alternativesValue: JSONValue?
        var confidenceValue: JSONValue?

        for (key, value) in pairs {
            switch key {
            case "matched_id":
                guard matchedIDValue == nil else {
                    throw MatchResponseError.invalidShape
                }
                matchedIDValue = value
            case "alternatives":
                guard alternativesValue == nil else {
                    throw MatchResponseError.invalidShape
                }
                alternativesValue = value
            case "confidence":
                guard confidenceValue == nil else {
                    throw MatchResponseError.invalidShape
                }
                confidenceValue = value
            default:
                throw MatchResponseError.invalidShape
            }
        }

        guard let matchedIDValue, let alternativesValue, let confidenceValue else {
            throw MatchResponseError.invalidShape
        }

        guard case .string(let matchedRaw) = matchedIDValue,
              let matchedID = NoteID(rawValue: matchedRaw),
              allowedIDs.contains(matchedID) else {
            throw MatchResponseError.invalidMatchedID
        }

        guard case .array(let rawAlternatives) = alternativesValue,
              rawAlternatives.count <= 2 else {
            throw MatchResponseError.invalidAlternatives
        }

        var alternatives: [NoteID] = []
        alternatives.reserveCapacity(rawAlternatives.count)
        var seenIDs: Set<NoteID> = [matchedID]

        for item in rawAlternatives {
            guard case .string(let rawID) = item,
                  let altID = NoteID(rawValue: rawID),
                  allowedIDs.contains(altID),
                  seenIDs.insert(altID).inserted else {
                throw MatchResponseError.invalidAlternatives
            }
            alternatives.append(altID)
        }

        guard case .number(let numberLexeme) = confidenceValue,
              let rawConfidence = Double(numberLexeme),
              rawConfidence.isFinite,
              rawConfidence >= 0.0,
              rawConfidence <= 1.0 else {
            throw MatchResponseError.invalidConfidence
        }

        let normalizedConfidence = rawConfidence == 0.0 ? 0.0 : rawConfidence
        return MatchSelection(
            matchedID: matchedID,
            alternatives: alternatives,
            confidence: normalizedConfidence
        )
    }

    // MARK: - Strict RFC 8259 JSON Scanner

    private enum JSONValue {
        case object([(String, JSONValue)])
        case array([JSONValue])
        case string(String)
        case number(String)
        case bool(Bool)
        case null
    }

    private struct JSONScanner {
        private static let maxDepth = 128

        let bytes: [UInt8]
        var index: Int = 0

        mutating func parseDocument() throws -> JSONValue {
            skipWhitespace()
            guard index < bytes.count else {
                throw MatchResponseError.invalidJSON
            }
            let value = try parseValue(depth: 0)
            skipWhitespace()
            guard index == bytes.count else {
                throw MatchResponseError.invalidJSON
            }
            return value
        }

        private mutating func skipWhitespace() {
            while index < bytes.count {
                switch bytes[index] {
                case 0x20, 0x09, 0x0A, 0x0D:
                    index += 1
                default:
                    return
                }
            }
        }

        private func peek() -> UInt8? {
            index < bytes.count ? bytes[index] : nil
        }

        private mutating func consume(_ expected: UInt8) -> Bool {
            guard index < bytes.count && bytes[index] == expected else {
                return false
            }
            index += 1
            return true
        }

        private mutating func consumeLiteral(_ literal: [UInt8]) throws {
            guard index + literal.count <= bytes.count else {
                throw MatchResponseError.invalidJSON
            }
            for offset in 0..<literal.count {
                guard bytes[index + offset] == literal[offset] else {
                    throw MatchResponseError.invalidJSON
                }
            }
            index += literal.count
        }

        private mutating func parseValue(depth: Int) throws -> JSONValue {
            guard depth <= Self.maxDepth else {
                throw MatchResponseError.invalidJSON
            }
            guard let byte = peek() else {
                throw MatchResponseError.invalidJSON
            }

            switch byte {
            case 0x7B: // {
                return try parseObject(depth: depth + 1)
            case 0x5B: // [
                return try parseArray(depth: depth + 1)
            case 0x22: // "
                return .string(try parseString())
            case 0x74: // t
                try consumeLiteral([0x74, 0x72, 0x75, 0x65]) // true
                return .bool(true)
            case 0x66: // f
                try consumeLiteral([0x66, 0x61, 0x6C, 0x73, 0x65]) // false
                return .bool(false)
            case 0x6E: // n
                try consumeLiteral([0x6E, 0x75, 0x6C, 0x6C]) // null
                return .null
            case 0x2D, 0x30...0x39: // - or 0-9
                return .number(try parseNumber())
            default:
                throw MatchResponseError.invalidJSON
            }
        }

        private mutating func parseObject(depth: Int) throws -> JSONValue {
            guard consume(0x7B) else {
                throw MatchResponseError.invalidJSON
            }
            skipWhitespace()
            if consume(0x7D) {
                return .object([])
            }

            var pairs: [(String, JSONValue)] = []
            while true {
                skipWhitespace()
                guard peek() == 0x22 else {
                    throw MatchResponseError.invalidJSON
                }
                let key = try parseString()
                skipWhitespace()
                guard consume(0x3A) else { // :
                    throw MatchResponseError.invalidJSON
                }
                skipWhitespace()
                let value = try parseValue(depth: depth)
                pairs.append((key, value))
                skipWhitespace()
                if consume(0x2C) { // ,
                    continue
                }
                if consume(0x7D) { // }
                    break
                }
                throw MatchResponseError.invalidJSON
            }

            return .object(pairs)
        }

        private mutating func parseArray(depth: Int) throws -> JSONValue {
            guard consume(0x5B) else {
                throw MatchResponseError.invalidJSON
            }
            skipWhitespace()
            if consume(0x5D) {
                return .array([])
            }

            var items: [JSONValue] = []
            while true {
                skipWhitespace()
                let value = try parseValue(depth: depth)
                items.append(value)
                skipWhitespace()
                if consume(0x2C) { // ,
                    continue
                }
                if consume(0x5D) { // ]
                    break
                }
                throw MatchResponseError.invalidJSON
            }

            return .array(items)
        }

        private mutating func parseString() throws -> String {
            guard consume(0x22) else {
                throw MatchResponseError.invalidJSON
            }
            var out: [UInt8] = []

            while index < bytes.count {
                let byte = bytes[index]
                index += 1

                if byte == 0x22 { // "
                    return String(decoding: out, as: UTF8.self)
                }

                if byte < 0x20 {
                    throw MatchResponseError.invalidJSON
                }

                if byte == 0x5C { // \
                    guard index < bytes.count else {
                        throw MatchResponseError.invalidJSON
                    }
                    let escaped = bytes[index]
                    index += 1

                    switch escaped {
                    case 0x22: out.append(0x22) // "
                    case 0x5C: out.append(0x5C) // \
                    case 0x2F: out.append(0x2F) // /
                    case 0x62: out.append(0x08) // b
                    case 0x66: out.append(0x0C) // f
                    case 0x6E: out.append(0x0A) // n
                    case 0x72: out.append(0x0D) // r
                    case 0x74: out.append(0x09) // t
                    case 0x75: // uXXXX
                        let unit = try parseHex4()
                        if unit >= 0xD800 && unit <= 0xDBFF {
                            guard consume(0x5C), consume(0x75) else {
                                throw MatchResponseError.invalidJSON
                            }
                            let low = try parseHex4()
                            guard low >= 0xDC00 && low <= 0xDFFF else {
                                throw MatchResponseError.invalidJSON
                            }
                            let combined = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
                            guard let scalar = UnicodeScalar(combined) else {
                                throw MatchResponseError.invalidJSON
                            }
                            out.append(contentsOf: String(scalar).utf8)
                        } else if unit >= 0xDC00 && unit <= 0xDFFF {
                            throw MatchResponseError.invalidJSON
                        } else {
                            guard let scalar = UnicodeScalar(unit) else {
                                throw MatchResponseError.invalidJSON
                            }
                            out.append(contentsOf: String(scalar).utf8)
                        }
                    default:
                        throw MatchResponseError.invalidJSON
                    }
                } else {
                    out.append(byte)
                }
            }

            throw MatchResponseError.invalidJSON
        }

        private mutating func parseHex4() throws -> UInt32 {
            guard index + 4 <= bytes.count else {
                throw MatchResponseError.invalidJSON
            }
            var value: UInt32 = 0
            for _ in 0..<4 {
                let byte = bytes[index]
                index += 1
                let digit: UInt32
                if byte >= 0x30 && byte <= 0x39 {
                    digit = UInt32(byte - 0x30)
                } else if byte >= 0x41 && byte <= 0x46 {
                    digit = UInt32(byte - 0x41) + 10
                } else if byte >= 0x61 && byte <= 0x66 {
                    digit = UInt32(byte - 0x61) + 10
                } else {
                    throw MatchResponseError.invalidJSON
                }
                value = (value << 4) | digit
            }
            return value
        }

        private mutating func parseNumber() throws -> String {
            let start = index
            if index < bytes.count && bytes[index] == 0x2D { // -
                index += 1
            }

            guard index < bytes.count else {
                throw MatchResponseError.invalidJSON
            }

            if bytes[index] == 0x30 { // 0
                index += 1
                if index < bytes.count && isDigit(bytes[index]) {
                    throw MatchResponseError.invalidJSON
                }
            } else if bytes[index] >= 0x31 && bytes[index] <= 0x39 {
                index += 1
                while index < bytes.count && isDigit(bytes[index]) {
                    index += 1
                }
            } else {
                throw MatchResponseError.invalidJSON
            }

            if index < bytes.count && bytes[index] == 0x2E { // .
                index += 1
                guard index < bytes.count && isDigit(bytes[index]) else {
                    throw MatchResponseError.invalidJSON
                }
                while index < bytes.count && isDigit(bytes[index]) {
                    index += 1
                }
            }

            if index < bytes.count && (bytes[index] == 0x65 || bytes[index] == 0x45) { // e / E
                index += 1
                if index < bytes.count && (bytes[index] == 0x2B || bytes[index] == 0x2D) { // + / -
                    index += 1
                }
                guard index < bytes.count && isDigit(bytes[index]) else {
                    throw MatchResponseError.invalidJSON
                }
                while index < bytes.count && isDigit(bytes[index]) {
                    index += 1
                }
            }

            return String(decoding: bytes[start..<index], as: UTF8.self)
        }

        private func isDigit(_ byte: UInt8) -> Bool {
            byte >= 0x30 && byte <= 0x39
        }
    }
}
