import Foundation

public enum ACPProtocolConstants: Sendable, Equatable {
    public static func == (lhs: ACPProtocolConstants, rhs: ACPProtocolConstants) -> Bool {
        true
    }

    public static let protocolVersion: Int = 1
    public static let heliumHighModelID: String = "gemini-helium-high"
    public static let requiredModelID: String = "gemini-helium-medium"
    public static let heliumLowModelID: String = "gemini-helium-low"
    public static let defaultMaxFrameBytes: Int = 256 * 1024
    public static let defaultMaxResponseBytes: Int = 64 * 1024
}

public enum AgyEffort: String, CaseIterable, Sendable, Equatable, Identifiable {
    public static let preferenceKey = "agyEffort"

    case high = "High"
    case medium = "Medium"
    case low = "Low"

    public var id: String { rawValue }

    public static func saved(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .medium
    }

    public static var saved: Self {
        saved(from: .standard)
    }

    public var modelID: String {
        switch self {
        case .high: ACPProtocolConstants.heliumHighModelID
        case .medium: ACPProtocolConstants.requiredModelID
        case .low: ACPProtocolConstants.heliumLowModelID
        }
    }
}

public enum ACPRPCID: Hashable, Sendable {
    case int(Int64)
    case string(String)

    internal var jsonValue: ACPJSONValue {
        switch self {
        case .int(let value):
            return .int(value)
        case .string(let value):
            return .string(value)
        }
    }

    internal init?(jsonValue: ACPJSONValue) {
        switch jsonValue {
        case .int(let value):
            self = .int(value)
        case .string(let value):
            self = .string(value)
        default:
            return nil
        }
    }
}

public struct ACPGenerationToken: Hashable, Sendable {
    public let command: UInt64
    public let incarnation: UInt64
    public let turn: UInt64

    public init(command: UInt64, incarnation: UInt64, turn: UInt64 = 0) {
        self.command = command
        self.incarnation = incarnation
        self.turn = turn
    }
}

public enum ACPJSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([ACPJSONValue])
    case object([String: ACPJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([ACPJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: ACPJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var int64Value: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .int(let value) = self { return Int(exactly: value) }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [ACPJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: ACPJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

public struct ACPRPCError: Sendable, Equatable {
    public let code: Int
    public let message: String
    public let data: ACPJSONValue?

    public init(code: Int, message: String, data: ACPJSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public enum ACPRPCErrorCategory: Sendable, Equatable {
    case loggedOut
    case offline
    case quotaExceeded
    case cancelled
    case protocolFailure
}

public enum ACPFrame: Sendable, Equatable {
    case request(id: ACPRPCID, method: String, params: ACPJSONValue?)
    case notification(method: String, params: ACPJSONValue?)
    case response(id: ACPRPCID, result: ACPJSONValue)
    case errorResponse(id: ACPRPCID?, error: ACPRPCError)
}

public struct ACPDecodedFrame: Sendable, Equatable {
    public let frame: ACPFrame
    public let startTag: UInt64

    public init(frame: ACPFrame, startTag: UInt64) {
        self.frame = frame
        self.startTag = startTag
    }
}

public enum ACPFrameError: Error, Sendable, Equatable {
    case frameTooLarge
    case invalidUTF8
    case invalidJSON
    case invalidEnvelope
    case incompleteFrame
}

public enum ACPHandshakeError: Error, Sendable, Equatable {
    case invalidInitializeResult
    case missingSessionID
    case unexpectedModel(String)
    case invalidSetModelResult
}

public struct ACPFrameDecoder: Sendable, Equatable {
    public let maxFrameBytes: Int
    private var buffer: [UInt8] = []
    private var bufferedStartTag: UInt64? = nil

    public init(maxFrameBytes: Int = ACPProtocolConstants.defaultMaxFrameBytes) {
        self.maxFrameBytes = max(1, maxFrameBytes)
    }

    public var bufferedByteCount: Int {
        buffer.count
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        bufferedStartTag = nil
    }

    public mutating func append(_ chunk: Data) throws -> [ACPFrame] {
        try append(chunk, arrivalTag: 0).map(\.frame)
    }

    public mutating func append(_ chunk: Data, arrivalTag: UInt64) throws -> [ACPDecodedFrame] {
        guard !chunk.isEmpty else {
            return []
        }

        var frames: [ACPDecodedFrame] = []
        let bytes = Array(chunk)
        var sliceStart = 0

        for index in 0..<bytes.count {
            if bytes[index] == 0x0A { // LF
                let segmentCount = index - sliceStart
                var lineLength = buffer.count + segmentCount
                let hasTrailingCR: Bool
                if segmentCount > 0 {
                    hasTrailingCR = bytes[index - 1] == 0x0D
                } else if let lastBuffered = buffer.last {
                    hasTrailingCR = lastBuffered == 0x0D
                } else {
                    hasTrailingCR = false
                }
                if hasTrailingCR {
                    lineLength -= 1
                }

                if lineLength > maxFrameBytes {
                    buffer.removeAll(keepingCapacity: false)
                    bufferedStartTag = nil
                    throw ACPFrameError.frameTooLarge
                }

                let frameStartTag: UInt64
                if !buffer.isEmpty {
                    frameStartTag = bufferedStartTag ?? arrivalTag
                } else {
                    frameStartTag = arrivalTag
                }

                var lineBytes: [UInt8] = []
                lineBytes.reserveCapacity(max(0, lineLength))
                if !buffer.isEmpty {
                    lineBytes.append(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                    bufferedStartTag = nil
                }
                if segmentCount > 0 {
                    lineBytes.append(contentsOf: bytes[sliceStart..<index])
                }
                if hasTrailingCR, !lineBytes.isEmpty {
                    lineBytes.removeLast()
                }

                sliceStart = index + 1

                if lineBytes.isEmpty {
                    continue
                }

                do {
                    let frame = try Self.decodeLine(Data(lineBytes))
                    frames.append(ACPDecodedFrame(frame: frame, startTag: frameStartTag))
                } catch {
                    buffer.removeAll(keepingCapacity: false)
                    bufferedStartTag = nil
                    throw error
                }
            }
        }

        if sliceStart < bytes.count {
            let remainingCount = bytes.count - sliceStart
            // Allow one extra byte only if the final byte is a pending CR before LF.
            let effectiveLimit = bytes.last == 0x0D ? maxFrameBytes + 1 : maxFrameBytes
            if buffer.count + remainingCount > effectiveLimit {
                buffer.removeAll(keepingCapacity: false)
                bufferedStartTag = nil
                throw ACPFrameError.frameTooLarge
            }
            if buffer.isEmpty {
                bufferedStartTag = arrivalTag
            }
            buffer.append(contentsOf: bytes[sliceStart..<bytes.count])
        }

        return frames
    }

    public mutating func finish() throws {
        defer {
            buffer.removeAll(keepingCapacity: false)
            bufferedStartTag = nil
        }
        guard !buffer.isEmpty else {
            return
        }
        // Ignore a lone trailing whitespace-free empty check; any buffered bytes without LF are incomplete.
        if buffer.count == 1 && buffer[0] == 0x0D {
            return
        }
        throw ACPFrameError.incompleteFrame
    }

    public static func decodeLine(_ data: Data) throws -> ACPFrame {
        guard String(data: data, encoding: .utf8) != nil else {
            throw ACPFrameError.invalidUTF8
        }

        let decoded: ACPJSONValue
        do {
            decoded = try JSONDecoder().decode(ACPJSONValue.self, from: data)
        } catch {
            throw ACPFrameError.invalidJSON
        }

        guard case .object(let root) = decoded else {
            throw ACPFrameError.invalidEnvelope
        }

        guard root["jsonrpc"] == .string("2.0") else {
            throw ACPFrameError.invalidEnvelope
        }

        let hasMethod = root["method"] != nil
        let hasResult = root["result"] != nil
        let hasError = root["error"] != nil
        let idValue = root["id"]

        if hasMethod {
            guard !hasResult, !hasError else {
                throw ACPFrameError.invalidEnvelope
            }
            guard case .string(let method) = root["method"], !method.isEmpty else {
                throw ACPFrameError.invalidEnvelope
            }
            let params = root["params"]
            if let params {
                switch params {
                case .object, .array, .null:
                    break
                default:
                    throw ACPFrameError.invalidEnvelope
                }
            }
            if let idValue {
                guard let rpcID = ACPRPCID(jsonValue: idValue) else {
                    throw ACPFrameError.invalidEnvelope
                }
                return .request(id: rpcID, method: method, params: params)
            } else {
                return .notification(method: method, params: params)
            }
        }

        if hasResult {
            guard !hasError else {
                throw ACPFrameError.invalidEnvelope
            }
            guard let idValue, let rpcID = ACPRPCID(jsonValue: idValue) else {
                throw ACPFrameError.invalidEnvelope
            }
            guard let result = root["result"] else {
                throw ACPFrameError.invalidEnvelope
            }
            return .response(id: rpcID, result: result)
        }

        if hasError {
            guard case .object(let errorDict) = root["error"],
                  let code = errorDict["code"]?.intValue,
                  let message = errorDict["message"]?.stringValue else {
                throw ACPFrameError.invalidEnvelope
            }

            let rpcID: ACPRPCID?
            if let idValue {
                if case .null = idValue {
                    rpcID = nil
                } else if let parsedID = ACPRPCID(jsonValue: idValue) {
                    rpcID = parsedID
                } else {
                    throw ACPFrameError.invalidEnvelope
                }
            } else {
                rpcID = nil
            }

            let error = ACPRPCError(code: code, message: message, data: errorDict["data"])
            return .errorResponse(id: rpcID, error: error)
        }

        throw ACPFrameError.invalidEnvelope
    }
}

public enum ACPFrameEncoder: Sendable, Equatable {
    public static func == (lhs: ACPFrameEncoder, rhs: ACPFrameEncoder) -> Bool {
        true
    }

    public static func encodeInitialize(
        id: ACPRPCID,
        clientName: String = "InterviewNoteHelper",
        clientVersion: String = "1.0.0"
    ) throws -> Data {
        let payload: ACPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id.jsonValue,
            "method": .string("initialize"),
            "params": .object([
                "protocolVersion": .int(Int64(ACPProtocolConstants.protocolVersion)),
                "clientCapabilities": .object([
                    "fs": .object([
                        "readTextFile": .bool(false),
                        "writeTextFile": .bool(false),
                    ]),
                    "terminal": .bool(false),
                ]),
                "clientInfo": .object([
                    "name": .string(clientName),
                    "version": .string(clientVersion),
                ]),
            ]),
        ])
        return try encodeLine(payload)
    }

    public static func encodeSessionNew(id: ACPRPCID, cwd: String) throws -> Data {
        let payload: ACPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id.jsonValue,
            "method": .string("session/new"),
            "params": .object([
                "cwd": .string(cwd),
                "mcpServers": .array([]),
            ]),
        ])
        return try encodeLine(payload)
    }

    public static func encodeSessionSetModel(
        id: ACPRPCID,
        sessionID: String,
        modelID: String = ACPProtocolConstants.requiredModelID
    ) throws -> Data {
        let payload: ACPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id.jsonValue,
            "method": .string("session/set_model"),
            "params": .object([
                "sessionId": .string(sessionID),
                "modelId": .string(modelID),
            ]),
        ])
        return try encodeLine(payload)
    }

    public static func encodeSessionPrompt(
        id: ACPRPCID,
        sessionID: String,
        text: String
    ) throws -> Data {
        let payload: ACPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id.jsonValue,
            "method": .string("session/prompt"),
            "params": .object([
                "sessionId": .string(sessionID),
                "prompt": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string(text),
                    ]),
                ]),
            ]),
        ])
        return try encodeLine(payload)
    }

    public static func encodeSessionCancel(sessionID: String) throws -> Data {
        let payload: ACPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("session/cancel"),
            "params": .object([
                "sessionId": .string(sessionID),
            ]),
        ])
        return try encodeLine(payload)
    }

    public static func encodePermissionDenied(id: ACPRPCID) throws -> Data {
        let payload: ACPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id.jsonValue,
            "result": .object([
                "outcome": .object([
                    "outcome": .string("cancelled"),
                ]),
            ]),
        ])
        return try encodeLine(payload)
    }

    public static func encodeMethodNotSupportedError(
        id: ACPRPCID,
        message: String = "Client does not support tool requests."
    ) throws -> Data {
        let payload: ACPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id.jsonValue,
            "error": .object([
                "code": .int(-32601),
                "message": .string(message),
            ]),
        ])
        return try encodeLine(payload)
    }

    private static func encodeLine(_ value: ACPJSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }
}

public enum ACPHandshakeParser: Sendable, Equatable {
    public static func == (lhs: ACPHandshakeParser, rhs: ACPHandshakeParser) -> Bool {
        true
    }

    public static func parseInitializeResult(_ result: ACPJSONValue) throws -> Int {
        guard case .object(let dict) = result,
              let versionValue = dict["protocolVersion"],
              let version = versionValue.intValue,
              version == ACPProtocolConstants.protocolVersion else {
            throw ACPHandshakeError.invalidInitializeResult
        }
        return version
    }

    public static func parseSessionNewResult(_ result: ACPJSONValue) throws -> String {
        guard case .object(let dict) = result,
              let sessionID = dict["sessionId"]?.stringValue,
              !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ACPHandshakeError.missingSessionID
        }
        return sessionID
    }

    public static func validateSetModelResult(
        _ result: ACPJSONValue,
        expectedModelID: String = ACPProtocolConstants.requiredModelID
    ) throws {
        switch result {
        case .null:
            return
        case .object(let dict):
            if let modelIDValue = dict["modelId"] {
                guard let modelID = modelIDValue.stringValue else {
                    throw ACPHandshakeError.invalidSetModelResult
                }
                guard modelID == expectedModelID else {
                    throw ACPHandshakeError.unexpectedModel(modelID)
                }
            }
            if let currentModelIDValue = dict["currentModelId"] {
                guard let currentModelID = currentModelIDValue.stringValue else {
                    throw ACPHandshakeError.invalidSetModelResult
                }
                guard currentModelID == expectedModelID else {
                    throw ACPHandshakeError.unexpectedModel(currentModelID)
                }
            }
            return
        default:
            throw ACPHandshakeError.invalidSetModelResult
        }
    }

    public static func classifyError(_ error: ACPRPCError) -> ACPRPCErrorCategory {
        var fragments: [String] = [error.message]
        collectTextFragments(from: error.data, into: &fragments)
        let combined = fragments.joined(separator: " ").lowercased()

        if error.code == -32000
            || error.code == 401
            || combined.contains("auth_required")
            || combined.contains("authentication required")
            || combined.contains("unauthenticated")
            || combined.contains("not logged in")
            || combined.contains("logged out")
            || combined.contains("login required")
            || combined.contains("please log in")
            || combined.contains("unauthorized")
            || combined.contains("sign in") {
            return .loggedOut
        }

        if error.code == 429
            || combined.contains("429")
            || combined.contains("quota")
            || combined.contains("rate limit")
            || combined.contains("rate_limit")
            || combined.contains("resource_exhausted")
            || combined.contains("too many requests")
            || combined.contains("usage limit")
            || combined.contains("limit exceeded") {
            return .quotaExceeded
        }

        if combined.contains("offline")
            || combined.contains("no internet")
            || combined.contains("network")
            || combined.contains("no such host")
            || combined.contains("econnrefused")
            || combined.contains("enotfound")
            || combined.contains("eai_again")
            || combined.contains("host unreachable")
            || combined.contains("connection refused")
            || combined.contains("connection reset")
            || combined.contains("dial tcp")
            || combined.contains("i/o timeout")
            || combined.contains("connection timed out")
            || combined.contains("dns")
            || combined.contains("tls handshake") {
            return .offline
        }

        if error.code == -32800
            || combined.contains("cancelled")
            || combined.contains("canceled") {
            return .cancelled
        }

        return .protocolFailure
    }

    private static func collectTextFragments(from value: ACPJSONValue?, into output: inout [String]) {
        guard let value else { return }
        switch value {
        case .string(let text):
            output.append(text)
        case .array(let items):
            for item in items {
                collectTextFragments(from: item, into: &output)
            }
        case .object(let dict):
            for key in dict.keys.sorted() {
                collectTextFragments(from: dict[key], into: &output)
            }
        case .int(let number):
            output.append(String(number))
        case .null, .bool, .double:
            break
        }
    }
}
