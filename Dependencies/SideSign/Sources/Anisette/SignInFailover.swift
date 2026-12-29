//
//  SignInFailover.swift
//  SideSign
//
//  Sign-in retry rules ported from BariStore (baristore/apple/gsa.py, anisette.py).
//  Copyright (c) 2026 BariStore contributors, MIT License.
//

import Foundation
import AnisetteKit

/// The computer Apple is told it is talking to.
public struct SignInClient: Sendable, Codable, Equatable, Hashable {
    public let clientInfo: String
    public let userAgent: String

    public init(clientInfo: String, userAgent: String) {
        self.clientInfo = Self.normalize(clientInfo.trimmingCharacters(in: .whitespacesAndNewlines))
        self.userAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static let currentMac = SignInClient(
        clientInfo: Constants.Anisette.defaultClientInfo,
        userAgent: Constants.Anisette.defaultUserAgent
    )

    /// Since November 2026 GrandSlam answers `<macOS;...>` with HTTP 503 and takes the same Mac as `<Mac OS X;...>`.
    public static func normalize(_ clientInfo: String) -> String {
        clientInfo.replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
    }

    public var namesMac: Bool {
        clientInfo.contains("<Mac OS X;")
    }

    /// Stock client infos of servers that run Apple's Android ADI library, whose tokens Apple refuses (-80046).
    public var usesAndroidADI: Bool {
        let stock = ["<MacBookPro13,2> <Mac OS X;13.1;22C65>", "<MacBookPro15,1> <Mac OS X;10.15.2;19C57>"]
        return clientInfo.contains("<Android;") || stock.contains { clientInfo.hasPrefix($0) }
    }

    /// What `server` says it is (`/v3/client_info`).
    public static func advertised(by server: URL) async throws -> SignInClient {
        let base = server.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/v3/client_info") else { throw AnisetteError.invalidURL }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            throw AnisetteError.badServerResponse(statusCode: status, payload: server.host ?? base)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = json["client_info"] as? String, !info.isEmpty else {
            throw AnisetteError.invalidAnisetteData
        }
        let agent = json["user_agent"] as? String ?? ""
        return SignInClient(
            clientInfo: info,
            userAgent: agent.isEmpty ? Constants.Anisette.defaultUserAgent : agent
        )
    }
}

/// What a failed sign-in attempt says about the next one.
public enum SignInFailure: Sendable, Equatable {
    /// -29004: Apple refuses most new identities before it looks at the account. Another one has a new chance.
    case identityMismatch
    /// Apple refused this kind of identity: try the next client or server.
    case identityRefused
    /// HTTP 503 from Apple: it did not accept this client.
    case serviceUnavailable
    /// Wrong password, rate limit, locked account, cancelled: another attempt cannot help and may do harm.
    case stop
    case other

    public static func classify(_ error: Error) -> SignInFailure {
        if error is CancellationError { return .stop }

        if let error = error as? ServerError {
            guard case .underlyingError(let code, _) = error else { return .other }
            switch code {
            case GrandSlamAuthErrorCodes.environmentMismatch:       return .identityMismatch
            case -80045, -80046, -23782, -22410:                    return .identityRefused
            case HTTPStatusCodes.serviceUnavailable:                return .serviceUnavailable
            case HTTPStatusCodes.tooManyRequests,
                 GrandSlamAuthErrorCodes.unknownAccount,
                 GrandSlamAuthErrorCodes.rateLimited,
                 GrandSlamAuthErrorCodes.tooManyAttempts,
                 GrandSlamAuthErrorCodes.tooManyCodesRequested:     return .stop
            default:                                                return .other
            }
        }

        if let error = error as? DeveloperPortalError {
            // Everything SideSign gives a name to is about the account or the person signing in.
            if case .authenticationHandshakeFailed = error { return .other }
            return .stop
        }

        if let error = error as? AnisetteKit.AnisetteError,
           case .httpError(let status, _) = error, status == HTTPStatusCodes.tooManyRequests {
            return .stop
        }
        return .other
    }
}

public struct SignInAttempt: Sendable, Equatable {
    public let server: URL
    public let client: SignInClient
    /// Counts from 1.
    public let number: Int
    /// The first attempt may go on with the identity that signed in last. Every other one needs a new identity.
    public let reusesSavedIdentity: Bool
    /// Whether to set the new identity up with `SignInFailover.setUpSerial`.
    public let sendsSetUpSerial: Bool
}

public enum SignInFailover {
    /// New identities offered on each of at most two servers.
    public static let identitiesPerServer = 20

    /// Serial number sent while a new identity is set up. Measured by Sidelight (docs/apple-changes.md) on
    /// 26 December 2026: Apple took 43 of 43 identities set up with it and 0 of 26 without (-29004).
    /// It is nobody's: the fourth character of a real 12-character serial is a letter.
    public static let setUpSerial = "C02000000000"
    /// Apple can stop taking the serial at any time. After this many refusals identities are set up without it.
    static let refusalsWithSetUpSerial = 2

    /// Signs in through every server and client in turn until one works.
    ///
    /// - `clients`: what to sign in as, for a server that advertises the given client.
    /// - `saved`: the server and client of the identity that signed in last.
    public static func run<Value: Sendable>(
        servers: [URL],
        saved: (server: URL, client: SignInClient)? = nil,
        identitiesPerServer: Int = SignInFailover.identitiesPerServer,
        advertised: @Sendable (URL) async throws -> SignInClient = { try await SignInClient.advertised(by: $0) },
        clients: @Sendable (SignInClient) -> [SignInClient] = SignInFailover.defaultClients,
        attempt: (SignInAttempt) async throws -> Value
    ) async throws -> Value {
        var lastError: Error = AnisetteError.noServersConfigured
        var refusals: [SignInClient: Int] = [:]
        var number = 0
        var mismatches = 0
        var refusedWithSerial = 0

        var ordered = servers
        if let saved, let index = ordered.firstIndex(of: saved.server) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }

        for server in ordered {
            guard mismatches < 2 * identitiesPerServer else { break }
            try Task.checkCancellation()

            let serverClient: SignInClient
            do {
                serverClient = try await advertised(server)
                if serverClient.usesAndroidADI {
                    throw AnisetteError.providerNotReady("\(server.host ?? "server") uses Apple's Android library, which Apple refuses")
                }
            } catch {
                debugLog("[SignInFailover] Skipping \(server.absoluteString): \(error.localizedDescription)")
                // A server that is down says nothing about the sign-in: keep Apple's answer to an earlier one.
                if number == 0 { lastError = error }
                continue
            }

            var candidates = clients(serverClient)
            let savedClient = saved.flatMap { $0.server == server ? $0.client : nil }
            if let savedClient, let index = candidates.firstIndex(of: savedClient) {
                candidates.insert(candidates.remove(at: index), at: 0)
            }

            let share = servers.count > 1 ? identitiesPerServer : 2 * identitiesPerServer
            let limit = min(2 * identitiesPerServer, mismatches + share)

            nextClient: for client in candidates {
                while refusals[client, default: 0] < 2 {
                    try Task.checkCancellation()
                    number += 1
                    let current = SignInAttempt(
                        server: server,
                        client: client,
                        number: number,
                        reusesSavedIdentity: number == 1 && client == savedClient,
                        sendsSetUpSerial: refusedWithSerial < refusalsWithSetUpSerial
                    )
                    debugLog("[SignInFailover] Attempt \(number): \(server.absoluteString) as \(client.clientInfo)")

                    do {
                        return try await attempt(current)
                    } catch {
                        lastError = error
                        let failure = SignInFailure.classify(error)
                        debugLog("[SignInFailover] Attempt \(number) failed (\(failure)): \(error.localizedDescription)")

                        switch failure {
                        case .stop:
                            throw error
                        case .identityMismatch:
                            mismatches += 1
                            if current.sendsSetUpSerial && !current.reusesSavedIdentity { refusedWithSerial += 1 }
                            if mismatches >= limit { break nextClient }
                            continue
                        case .serviceUnavailable:
                            refusals[client, default: 0] += 1
                            continue nextClient
                        case .identityRefused, .other:
                            // A saved identity can simply be too old: make a new one before moving on.
                            if current.reusesSavedIdentity { continue }
                            // Apple refused the set-up itself: once more without the serial.
                            if current.sendsSetUpSerial, refusedSetUp(error) {
                                refusedWithSerial = refusalsWithSetUpSerial
                                continue
                            }
                            continue nextClient
                        }
                    }
                }
            }
        }
        throw lastError
    }

    private static func refusedSetUp(_ error: Error) -> Bool {
        guard let error = error as? AnisetteKit.AnisetteError else { return false }
        switch error {
        case .httpError(let status, _): return (400..<500).contains(status)
        case .invalidResponse:          return true
        default:                        return false
        }
    }

    /// A current Mac first, then exactly what the server advertises.
    public static let defaultClients: @Sendable (SignInClient) -> [SignInClient] = { advertised in
        guard advertised.namesMac, advertised != .currentMac else { return [advertised] }
        return [.currentMac, advertised]
    }
}
