import Foundation
import Testing
@testable import Soundcore_Utilities

@MainActor
struct AudioSourceChangeTests {
    final class Link {
        var reads: [Result<SoundcorePacket.AudioSource?, A30Error>]
        var writeErrors: [A30Error?]
        var events: [String] = []

        init(_ reads: [Result<SoundcorePacket.AudioSource?, A30Error>], writeErrors: [A30Error?] = []) {
            self.reads = reads
            self.writeErrors = writeErrors
        }

        func run() async throws {
            try await AudioSourceChange.run(to: .local, read: {
                self.events.append("read")
                guard !self.reads.isEmpty else { throw A30Error.noResponse("unexpected read") }
                return try self.reads.removeFirst().get()
            }, write: { source in
                self.events.append("write \(source.title)")
                if !self.writeErrors.isEmpty, let error = self.writeErrors.removeFirst() { throw error }
            }, reconnect: {
                self.events.append("reconnect")
            })
        }
    }

    @Test func alreadyLocalNeedsFreshReadButNoWrite() async throws {
        let link = Link([.success(.local)])
        try await link.run()
        #expect(link.events == ["read"])
    }

    @Test func successfulAckStillRequiresReadback() async throws {
        let link = Link([.success(.bluetooth), .success(.local)])
        try await link.run()
        #expect(link.events == ["read", "write Local", "read"])
    }

    @Test func lostAckIsVerifiedWithoutRepeatingWrite() async throws {
        let link = Link([.success(.bluetooth), .success(.local)], writeErrors: [.noResponse("Local")])
        try await link.run()
        #expect(link.events == ["read", "write Local", "read"])
    }

    @Test func staleConnectionIsReconnectedBeforeWriting() async throws {
        let link = Link([.failure(.noResponse("state")), .success(.bluetooth), .success(.local)])
        try await link.run()
        #expect(link.events == ["read", "reconnect", "read", "write Local", "read"])
    }

    @Test func unchangedModeRetriesOnlyOnce() async throws {
        let link = Link([.success(.bluetooth), .success(.bluetooth), .success(.bluetooth), .success(.bluetooth)])
        do {
            try await link.run()
            Issue.record("Unchanged mode must not be reported as success")
        } catch A30Error.noResponse { }
        #expect(link.events == ["read", "write Local", "read", "reconnect", "read", "write Local", "read"])
    }

    @Test func disconnectAfterWriteChecksStateBeforeRepeating() async throws {
        let link = Link([.success(.bluetooth), .success(.local)], writeErrors: [.connectionFailed("disconnected")])
        try await link.run()
        #expect(link.events == ["read", "write Local", "reconnect", "read"])
    }

    @Test func expiredBackgroundBudgetDoesNotRetry() async throws {
        let link = Link([.failure(.backgroundExpired)])
        do {
            try await link.run()
            Issue.record("Expired operation must fail")
        } catch A30Error.backgroundExpired { }
        #expect(link.events == ["read"])
    }

    @Test func deniedBluetoothDoesNotRetry() async throws {
        let link = Link([.failure(.unauthorized)])
        do {
            try await link.run()
            Issue.record("Denied Bluetooth must fail")
        } catch A30Error.unauthorized { }
        #expect(link.events == ["read"])
    }

    @Test func cancellationDoesNotReconnectOrWrite() async throws {
        var events: [String] = []
        do {
            try await AudioSourceChange.run(to: .local, read: { throw CancellationError() }, write: { _ in
                events.append("write")
            }, reconnect: {
                events.append("reconnect")
            })
            Issue.record("Cancelled operation must fail")
        } catch is CancellationError { }
        #expect(events.isEmpty)
    }

    @Test func audioConfirmationChecksValueDirectionAndChecksum() {
        let local = SoundcorePacket.Parsed(direction: .inbound, command: SoundcorePacket.CommandID.audioSourceState,
                                          declaredLength: 11, body: [1], checksumValid: true)
        #expect(SoundcorePacket.response(local, confirms: .audioSource(.local)))
        #expect(!SoundcorePacket.response(local, confirms: .audioSource(.bluetooth)))
        let corrupt = SoundcorePacket.Parsed(direction: .inbound, command: local.command,
                                            declaredLength: 11, body: [1], checksumValid: false)
        #expect(!SoundcorePacket.response(corrupt, confirms: .audioSource(.local)))
        let outbound = SoundcorePacket.parse(SoundcorePacket.setAudioSource(.local))!
        #expect(!SoundcorePacket.response(outbound, confirms: .audioSource(.local)))
    }

    @Test func truncatedStateReplyCannotConfirmFreshRead() {
        let reply = SoundcorePacket.Parsed(direction: .inbound, command: SoundcorePacket.CommandID.requestState,
                                          declaredLength: 10, body: [], checksumValid: true)
        #expect(!SoundcorePacket.response(reply, confirms: .requestState))
        #expect(!SoundcorePacket.response(reply, confirms: .audioSource(.local)))
        #expect(SoundcorePacket.StateDump(body: Array(repeating: 0, count: 148)) == nil)
        var body = Array(repeating: UInt8(0), count: 149)
        body[65] = 1
        let complete = SoundcorePacket.Parsed(direction: .inbound, command: reply.command,
                                             declaredLength: 159, body: body, checksumValid: true)
        #expect(SoundcorePacket.response(complete, confirms: .requestState))
        #expect(SoundcorePacket.response(complete, confirms: .audioSource(.local)))
        #expect(!SoundcorePacket.response(complete, confirms: .audioSource(.bluetooth)))
    }

    @Test func capturedEmptyWriteAckIsAcceptedButReadbackIsStillRequired() throws {
        let ack = try #require(SoundcorePacket.parse(Data(hexString: "09 FF 00 00 01 01 A9 0A 00 BD")!))
        #expect(SoundcorePacket.response(ack, confirms: .audioSource(.local)))
        #expect(!SoundcorePacket.response(ack, confirms: .requestState))
    }

    @Test func timerReadRequiresCompleteFreshState() {
        let empty = SoundcorePacket.Parsed(direction: .inbound, command: SoundcorePacket.CommandID.sleepTimerStatus,
                                          declaredLength: 10, body: [], checksumValid: true)
        #expect(!SoundcorePacket.response(empty, confirms: .querySleepTimer))
        let complete = SoundcorePacket.Parsed(direction: .inbound, command: empty.command,
                                             declaredLength: 18, body: [1, 30, 0, 0, 60, 0, 0, 0], checksumValid: true)
        #expect(SoundcorePacket.response(complete, confirms: .querySleepTimer))
    }
}
