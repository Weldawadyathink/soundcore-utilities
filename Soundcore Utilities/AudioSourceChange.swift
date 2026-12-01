import Foundation

extension SoundcorePacket {
    static func response(_ reply: Parsed, confirms command: Command) -> Bool {
        guard reply.direction == .inbound, reply.checksumValid else { return false }
        switch command {
        case .requestState:
            return reply.command == CommandID.requestState && StateDump(body: reply.body) != nil
        case .querySleepTimer:
            return reply.command == CommandID.sleepTimerStatus && SleepTimerStatus(body: reply.body) != nil
        case .audioSource(let expected):
            // The captured 01 A9 acknowledgement has no body. It completes the
            // write wait; AudioSourceChange still performs a fresh state read.
            if reply.command == CommandID.setAudioSource, reply.body.isEmpty { return true }
            if reply.command == CommandID.audioSourceState || reply.command == CommandID.setAudioSource {
                return reply.body.first == expected.rawValue
            }
            if reply.command == CommandID.requestState {
                return StateDump(body: reply.body)?.audioSource == expected
            }
            return false
        default:
            return reply.command == command.commandID
        }
    }
}

/// A set operation is safe to retry once. Fresh readback, never a cached UI
/// value or a transport acknowledgement alone, determines success.
enum AudioSourceChange {
    static func run(
        to source: SoundcorePacket.AudioSource,
        read: () async throws -> SoundcorePacket.AudioSource?,
        write: (SoundcorePacket.AudioSource) async throws -> Void,
        reconnect: () async throws -> Void
    ) async throws {
        for attempt in 0..<2 {
            try Task.checkCancellation()
            do {
                if try await read() == source { return }
                do {
                    try await write(source)
                } catch A30Error.noResponse {
                    // A mode change can lose its acknowledgement. Ask the earbuds
                    // what actually happened before writing the same setting again.
                }
                if try await read() == source { return }
                throw A30Error.noResponse("audio source \(source.title)")
            } catch let error as A30Error {
                guard attempt == 0, error.canRetryConnection else { throw error }
                try Task.checkCancellation()
                try await reconnect()
            }
        }
    }
}

extension A30Error {
    var canRetryConnection: Bool {
        switch self {
        case .noResponse, .connectionFailed, .timedOut, .notFound: return true
        case .bluetoothOff, .unauthorized, .backgroundExpired: return false
        }
    }
}
