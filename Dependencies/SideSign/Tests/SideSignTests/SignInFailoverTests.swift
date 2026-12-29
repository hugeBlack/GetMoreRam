import Foundation
import Testing
import AnisetteKit
@testable import SideSign

@Suite("Sign-in failover")
struct SignInFailoverTests {
    let a = URL(string: "https://a.example")!
    let b = URL(string: "https://b.example")!
    let c = URL(string: "https://c.example")!
    let mac = SignInClient(clientInfo: "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <x>", userAgent: "akd/1.0")

    final class Log: @unchecked Sendable { var attempts: [SignInAttempt] = [] }

    private func apple(_ code: Int) -> ServerError { .underlyingError(code: code, message: "test") }

    /// Runs with `answer` deciding each attempt; nil means signed in.
    private func run(
        _ servers: [URL],
        saved: (server: URL, client: SignInClient)? = nil,
        identities: Int = 3,
        advertised: (@Sendable (URL) async throws -> SignInClient)? = nil,
        answer: (SignInAttempt) -> Error?
    ) async -> (attempts: [SignInAttempt], error: Error?) {
        let log = Log(), mac = self.mac
        do {
            _ = try await SignInFailover.run(
                servers: servers, saved: saved, identitiesPerServer: identities,
                advertised: advertised ?? { _ in mac }
            ) { attempt -> Bool in
                log.attempts.append(attempt)
                if let error = answer(attempt) { throw error }
                return true
            }
            return (log.attempts, nil)
        } catch {
            return (log.attempts, error)
        }
    }

    @Test func defaultClientIsNotTheRefusedSpelling() {
        #expect(!Constants.Anisette.defaultClientInfo.contains("<macOS;"))
        #expect(SignInClient(clientInfo: "<Mac15,7> <macOS;27.0;26A5378j> <x>", userAgent: "").clientInfo
                == "<Mac15,7> <Mac OS X;27.0;26A5378j> <x>")
    }

    @Test func mismatchGetsNewIdentitiesOnTheSameServer() async {
        let r = await run([a, b]) { $0.number < 3 ? self.apple(-29004) : nil }
        #expect(r.error == nil)
        #expect(r.attempts.map(\.server) == [a, a, a])
        #expect(r.attempts.allSatisfy { !$0.reusesSavedIdentity })
    }

    @Test func mismatchStopsAfterTwoServers() async {
        let r = await run([a, b, c]) { _ in self.apple(-29004) }
        #expect(r.attempts.map(\.server) == [a, a, a, b, b, b])
        #expect(r.error != nil)
    }

    @Test func onlyServerGetsBothShares() async {
        let r = await run([a]) { _ in self.apple(-29004) }
        #expect(r.attempts.count == 6)
    }

    @Test func serviceUnavailableTriesTheOtherClientThenServers() async {
        let r = await run([a, b, c]) { _ in self.apple(503) }
        #expect(r.attempts.map(\.server) == [a, a, b, b])
        #expect(r.attempts.map(\.client) == [.currentMac, mac, .currentMac, mac])
    }

    @Test(arguments: [429, -20970, -22411, -21668]) func accountProblemsStopAtOnce(code: Int) async {
        let r = await run([a, b]) { _ in self.apple(code) }
        #expect(r.attempts.count == 1)
    }

    @Test func wrongPasswordAndCancelStopAtOnce() async {
        let wrong = await run([a, b]) { _ in DeveloperPortalError.incorrectCredentials() }
        #expect(wrong.attempts.count == 1)
        let cancelled = await run([a, b]) { _ in CancellationError() }
        #expect(cancelled.attempts.count == 1)
    }

    @Test func savedIdentityIsTriedOnceAndFirst() async {
        let r = await run([a, b], saved: (b, mac)) { $0.number == 1 ? self.apple(-22410) : nil }
        #expect(r.attempts.map(\.server) == [b, b])
        #expect(r.attempts.map(\.reusesSavedIdentity) == [true, false])
        #expect(r.attempts.map(\.client) == [mac, mac])
    }

    @Test func setUpSerialIsDroppedAfterTwoRefusals() async {
        let r = await run([a]) { _ in self.apple(-29004) }
        #expect(r.attempts.map(\.sendsSetUpSerial) == [true, true, false, false, false, false])
    }

    @Test func refusedSavedIdentityDoesNotCountAgainstTheSerial() async {
        let r = await run([a], saved: (a, mac)) { _ in self.apple(-29004) }
        #expect(r.attempts.map(\.sendsSetUpSerial) == [true, true, true, false, false, false])
    }

    @Test func refusedSetUpIsTriedAgainWithoutTheSerial() async {
        let r = await run([a]) { $0.sendsSetUpSerial ? AnisetteKit.AnisetteError.httpError(statusCode: 401, message: "") : nil }
        #expect(r.error == nil)
        #expect(r.attempts.map(\.sendsSetUpSerial) == [true, false])
        #expect(r.attempts.map(\.client) == [.currentMac, .currentMac])
    }

    @Test func deadAndAndroidServersAreSkippedWithoutHidingApplesAnswer() async {
        let mac = self.mac, a = self.a, b = self.b
        let r = await run([a, b, c], advertised: { url in
            if url == a { return mac }
            if url == b { return SignInClient(clientInfo: "<MacBookPro13,2> <macOS;13.1;22C65> <x>", userAgent: "") }
            throw URLError(.timedOut)
        }) { _ in self.apple(-80046) }
        #expect(r.attempts.map(\.server) == [a, a])
        #expect((r.error as? ServerError)?.errorDescription?.contains("-80046") == true)
    }
}
