import Foundation
import NoteCore
import Observation
import SwiftUI

@MainActor
@Observable
final class AgyConnection {
    enum State {
        case unchecked, checking, verified, failed, notInstalled
    }

    private(set) var state: State = .unchecked
    private var attempt: Task<Void, Never>?

    func check(cliPath: String?) {
        attempt?.cancel()
        state = .checking
        let client = ACPClient(modelID: AgyEffort.saved.modelID)
        attempt = Task {
            let result: State = await withTaskCancellationHandler {
                let statuses = await client.start(generation: 1, cliPath: cliPath)
                var outcome = State.failed
                for await status in statuses {
                    if Task.isCancelled { break }
                    if status == .starting { continue }
                    switch status {
                    case .ready: outcome = .verified
                    case .missingCLI: outcome = .notInstalled
                    default: outcome = .failed
                    }
                    break
                }
                await client.stop(generation: 2)
                return outcome
            } onCancel: {
                Task { await client.stop(generation: 2) }
            }
            guard !Task.isCancelled else { return }
            state = result
        }
    }

    func observeLiveStatus(_ status: ACPStatus) {
        switch status {
        case .starting:
            attempt?.cancel()
            attempt = nil
            state = .checking
        case .ready:
            attempt?.cancel()
            attempt = nil
            state = .verified
        case .missingCLI:
            attempt?.cancel()
            attempt = nil
            state = .notInstalled
        case .loggedOut, .offline, .quota, .error:
            attempt?.cancel()
            attempt = nil
            state = .failed
        case .stopped:
            break
        }
    }

    func cancel() {
        attempt?.cancel()
        attempt = nil
    }
}

struct AgyConnectionLabel: View {
    let state: AgyConnection.State

    var body: some View {
        switch state {
        case .unchecked: Label("agy · Not checked", systemImage: "questionmark.circle")
        case .checking: Label("agy · Checking", systemImage: "ellipsis.circle")
        case .verified:
            Label {
                Text("agy · Verified")
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case .failed: Label("agy · Connection failed", systemImage: "exclamationmark.circle")
        case .notInstalled: Label("agy · Not installed", systemImage: "xmark.circle")
        }
    }
}
