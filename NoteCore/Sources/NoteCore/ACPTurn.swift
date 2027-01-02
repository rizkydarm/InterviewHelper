import Foundation

public enum ACPRequestValidationError: Error, Sendable, Equatable {
    case blankTranscript
    case emptyQuestions
    case duplicateQuestionID(NoteID)
}

public struct ACPValidatedMatchRequest: Sendable, Equatable {
    public let promptText: String
    public let allowedIDs: Set<NoteID>

    public init(promptText: String, allowedIDs: Set<NoteID>) {
        self.promptText = promptText
        self.allowedIDs = allowedIDs
    }
}

public enum ACPRequestValidator: Sendable, Equatable {
    public static func == (lhs: ACPRequestValidator, rhs: ACPRequestValidator) -> Bool {
        true
    }

    public static func validate(_ request: MatchRequest) throws -> ACPValidatedMatchRequest {
        guard !request.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ACPRequestValidationError.blankTranscript
        }
        guard !request.questions.isEmpty else {
            throw ACPRequestValidationError.emptyQuestions
        }

        var allowedIDs: Set<NoteID> = []
        allowedIDs.reserveCapacity(request.questions.count)
        for entry in request.questions {
            guard allowedIDs.insert(entry.id).inserted else {
                throw ACPRequestValidationError.duplicateQuestionID(entry.id)
            }
        }

        let promptText = MatchPromptBuilder.build(
            transcript: request.transcript,
            questions: request.questions
        )
        return ACPValidatedMatchRequest(promptText: promptText, allowedIDs: allowedIDs)
    }
}

public enum ACPTurnFailure: Error, Sendable, Equatable {
    case responseTooLarge
    case toolOrPermissionRejected(method: String)
    case rpcError(ACPRPCErrorCategory)
    case unexpectedStopReason(String)
    case invalidTerminalResult
    case malformedNotification
    case responseValidation(MatchResponseError)
}

public enum ACPWireReply: Sendable, Equatable {
    case denyPermission(id: ACPRPCID)
    case rejectMethod(id: ACPRPCID)
}

public enum ACPTurnOutcome: Sendable, Equatable {
    case ignored
    case appendedText(String)
    case completed(MatchSelection)
    case completedTranscript(String)
    case failed(ACPTurnFailure)
    case cancelled
}

public struct ACPTurnStep: Sendable, Equatable {
    public let outcome: ACPTurnOutcome
    public let reply: ACPWireReply?

    public init(outcome: ACPTurnOutcome, reply: ACPWireReply? = nil) {
        self.outcome = outcome
        self.reply = reply
    }
}

public enum ACPTurnState: Sendable, Equatable {
    case running
    case cancelling
    case completed(MatchSelection)
    case completedTranscript(String)
    case failed(ACPTurnFailure)
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .running, .cancelling:
            return false
        case .completed, .completedTranscript, .failed, .cancelled:
            return true
        }
    }
}

public struct ACPTurnReducer: Sendable, Equatable {
    public let generation: ACPGenerationToken
    public let sessionID: String
    public let rpcID: ACPRPCID
    public let allowedIDs: Set<NoteID>
    public let maxResponseBytes: Int
    private let acceptsTranscript: Bool

    public private(set) var state: ACPTurnState = .running
    public private(set) var assembledText: String = ""
    public private(set) var assembledByteCount: Int = 0

    public init(
        generation: ACPGenerationToken,
        sessionID: String,
        rpcID: ACPRPCID,
        allowedIDs: Set<NoteID>,
        maxResponseBytes: Int = ACPProtocolConstants.defaultMaxResponseBytes,
        acceptsTranscript: Bool = false
    ) {
        self.generation = generation
        self.sessionID = sessionID
        self.rpcID = rpcID
        self.allowedIDs = allowedIDs
        self.maxResponseBytes = max(1, maxResponseBytes)
        self.acceptsTranscript = acceptsTranscript
    }

    public mutating func beginCancellation() {
        guard state == .running else {
            return
        }
        state = .cancelling
        assembledText.removeAll(keepingCapacity: false)
        assembledByteCount = 0
    }

    public mutating func receive(_ frame: ACPFrame, generation incomingGeneration: ACPGenerationToken) -> ACPTurnStep {
        guard incomingGeneration == generation else {
            return ACPTurnStep(outcome: .ignored)
        }
        guard !state.isTerminal else {
            return ACPTurnStep(outcome: .ignored)
        }

        switch frame {
        case .request(let requestID, let method, _):
            let reply: ACPWireReply = method == "session/request_permission"
                ? .denyPermission(id: requestID)
                : .rejectMethod(id: requestID)
            if state == .cancelling {
                return ACPTurnStep(outcome: .ignored, reply: reply)
            }
            let failure = ACPTurnFailure.toolOrPermissionRejected(method: method)
            state = .failed(failure)
            assembledText.removeAll(keepingCapacity: false)
            assembledByteCount = 0
            return ACPTurnStep(outcome: .failed(failure), reply: reply)

        case .notification(let method, let params):
            return handleNotification(method: method, params: params)

        case .response(let id, let result):
            guard id == rpcID else {
                return ACPTurnStep(outcome: .ignored)
            }
            if state == .cancelling {
                state = .cancelled
                return ACPTurnStep(outcome: .cancelled)
            }
            return handleTerminalResponse(result: result)

        case .errorResponse(let id, let error):
            // Uncorrelated (absent/null) or mismatched IDs can never serve as a terminal for this turn.
            guard let id, id == rpcID else {
                return ACPTurnStep(outcome: .ignored)
            }
            if state == .cancelling {
                state = .cancelled
                return ACPTurnStep(outcome: .cancelled)
            }
            let category = ACPHandshakeParser.classifyError(error)
            if category == .cancelled {
                state = .cancelled
                return ACPTurnStep(outcome: .cancelled)
            }
            let failure = ACPTurnFailure.rpcError(category)
            state = .failed(failure)
            assembledText.removeAll(keepingCapacity: false)
            assembledByteCount = 0
            return ACPTurnStep(outcome: .failed(failure))
        }
    }

    private mutating func handleNotification(method: String, params: ACPJSONValue?) -> ACPTurnStep {
        guard method == "session/update" else {
            return ACPTurnStep(outcome: .ignored)
        }
        guard let paramsDict = params?.objectValue else {
            return ACPTurnStep(outcome: .ignored)
        }

        if let sessionIDValue = paramsDict["sessionId"] {
            guard let incomingSessionID = sessionIDValue.stringValue else {
                if state == .cancelling {
                    return ACPTurnStep(outcome: .ignored)
                }
                let failure = ACPTurnFailure.malformedNotification
                state = .failed(failure)
                assembledText.removeAll(keepingCapacity: false)
                assembledByteCount = 0
                return ACPTurnStep(outcome: .failed(failure))
            }
            guard incomingSessionID == sessionID else {
                return ACPTurnStep(outcome: .ignored)
            }
        }

        if let taggedRPCIDValue = paramsDict["rpcId"] ?? paramsDict["requestId"] {
            guard let taggedRPCID = ACPRPCID(jsonValue: taggedRPCIDValue) else {
                if state == .cancelling {
                    return ACPTurnStep(outcome: .ignored)
                }
                let failure = ACPTurnFailure.malformedNotification
                state = .failed(failure)
                assembledText.removeAll(keepingCapacity: false)
                assembledByteCount = 0
                return ACPTurnStep(outcome: .failed(failure))
            }
            guard taggedRPCID == rpcID else {
                return ACPTurnStep(outcome: .ignored)
            }
        }

        if state == .cancelling {
            return ACPTurnStep(outcome: .ignored)
        }

        guard let updateDict = paramsDict["update"]?.objectValue,
              let updateKind = updateDict["sessionUpdate"]?.stringValue else {
            return ACPTurnStep(outcome: .ignored)
        }

        switch updateKind {
        case "agent_message_chunk":
            let chunks = extractTextChunks(from: updateDict["content"])
            guard !chunks.isEmpty else {
                return ACPTurnStep(outcome: .ignored)
            }

            var appended = ""
            for piece in chunks {
                let pieceBytes = piece.utf8.count
                if assembledByteCount + pieceBytes > maxResponseBytes {
                    let failure = ACPTurnFailure.responseTooLarge
                    state = .failed(failure)
                    assembledText.removeAll(keepingCapacity: false)
                    assembledByteCount = 0
                    return ACPTurnStep(outcome: .failed(failure))
                }
                assembledText.append(piece)
                assembledByteCount += pieceBytes
                appended.append(piece)
            }
            return ACPTurnStep(outcome: .appendedText(appended))

        case "tool_call", "tool_call_update":
            let failure = ACPTurnFailure.toolOrPermissionRejected(method: updateKind)
            state = .failed(failure)
            assembledText.removeAll(keepingCapacity: false)
            assembledByteCount = 0
            return ACPTurnStep(outcome: .failed(failure))

        default:
            return ACPTurnStep(outcome: .ignored)
        }
    }

    private mutating func handleTerminalResponse(result: ACPJSONValue) -> ACPTurnStep {
        guard case .object(let resultDict) = result else {
            let failure = ACPTurnFailure.invalidTerminalResult
            state = .failed(failure)
            assembledText.removeAll(keepingCapacity: false)
            assembledByteCount = 0
            return ACPTurnStep(outcome: .failed(failure))
        }

        guard let stopReason = resultDict["stopReason"]?.stringValue else {
            let failure = ACPTurnFailure.invalidTerminalResult
            state = .failed(failure)
            assembledText.removeAll(keepingCapacity: false)
            assembledByteCount = 0
            return ACPTurnStep(outcome: .failed(failure))
        }

        switch stopReason {
        case "end_turn":
            break
        case "cancelled":
            state = .cancelled
            assembledText.removeAll(keepingCapacity: false)
            assembledByteCount = 0
            return ACPTurnStep(outcome: .cancelled)
        default:
            let failure = ACPTurnFailure.unexpectedStopReason(stopReason)
            state = .failed(failure)
            assembledText.removeAll(keepingCapacity: false)
            assembledByteCount = 0
            return ACPTurnStep(outcome: .failed(failure))
        }

        if acceptsTranscript {
            let transcript = assembledText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else {
                state = .failed(.invalidTerminalResult)
                return ACPTurnStep(outcome: .failed(.invalidTerminalResult))
            }
            state = .completedTranscript(transcript)
            return ACPTurnStep(outcome: .completedTranscript(transcript))
        }

        do {
            let selection = try MatchResponseParser.parse(assembledText, allowedIDs: allowedIDs)
            state = .completed(selection)
            return ACPTurnStep(outcome: .completed(selection))
        } catch let responseError as MatchResponseError {
            let failure = ACPTurnFailure.responseValidation(responseError)
            state = .failed(failure)
            return ACPTurnStep(outcome: .failed(failure))
        } catch {
            let failure = ACPTurnFailure.responseValidation(.invalidJSON)
            state = .failed(failure)
            return ACPTurnStep(outcome: .failed(failure))
        }
    }

    private func extractTextChunks(from content: ACPJSONValue?) -> [String] {
        guard let content else { return [] }
        switch content {
        case .object(let block):
            if block["type"] == .string("text"), let text = block["text"]?.stringValue {
                return [text]
            }
            return []
        case .array(let blocks):
            var result: [String] = []
            for item in blocks {
                if let block = item.objectValue,
                   block["type"] == .string("text"),
                   let text = block["text"]?.stringValue {
                    result.append(text)
                }
            }
            return result
        default:
            return []
        }
    }
}
