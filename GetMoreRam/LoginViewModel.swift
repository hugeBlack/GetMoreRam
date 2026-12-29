//
//  LoginViewModel.swift
//  GetMoreRam
//
//  Created by s s on 2025/3/15.
//
import SwiftUI
import SideSign
import AnisetteKit

@MainActor
class LoginViewModel: ObservableObject {
    @Published var appleID = ""
    @Published var password = ""
    @Published var needVerificationCode = false
    @Published var verificationCode = ""
    @Published var loginModalShow = false
    @Published var teamSelectionShow = false
    @Published var isLoginInProgress = false
    @Published private(set) var isVerificationCodeSubmitting = false
    @Published var logs = ""
    @Published var signInStatus = ""
    @Published var availableTeams: [Team] = []
    
    private var verificationCodeContinuation: CheckedContinuation<TwoFactorResponse, Never>?
    private var isAuthenticationCancellationRequested = false
    private var signInTask: Task<AuthSession, Error>?
    
    func submitVerificationCode() {
        guard !isVerificationCodeSubmitting,
              let verificationCodeContinuation else { return }

        self.verificationCodeContinuation = nil
        isVerificationCodeSubmitting = true
        verificationCodeContinuation.resume(returning: .verificationCode(verificationCode))
    }

    func cancelAuthentication() {
        guard isLoginInProgress else { return }

        isAuthenticationCancellationRequested = true
        signInTask?.cancel()
        signInTask = nil

        let verificationCodeContinuation = verificationCodeContinuation
        self.verificationCodeContinuation = nil
        needVerificationCode = false
        verificationCode = ""
        isVerificationCodeSubmitting = false

        verificationCodeContinuation?.resume(returning: .cancel)
    }
    
    func authenticate() async throws -> Bool {
        if isLoginInProgress {
            return false
        }
        
        logs = ""
        signInStatus = "Preparing sign-in..."
        isLoginInProgress = true
        isAuthenticationCancellationRequested = false
        
        defer {
            signInTask = nil
            verificationCodeContinuation = nil
            appleID = ""
            password = ""
            needVerificationCode = false
            verificationCode = ""
            isLoginInProgress = false
            isVerificationCodeSubmitting = false
            isAuthenticationCancellationRequested = false
            signInStatus = ""
        }

        do {
            let email = appleID
            let pwd = password
            let model = DataManager.shared.model
            let selectedServerRaw = model.anisetteServerURL
            let customClient = model.customClient()

            var saved: (server: URL, client: SignInClient)?
            if Keychain.shared.anisetteDeviceIdentifier != nil,
               let encodedBlob = Keychain.shared.adiPb,
               let blob = Data(base64Encoded: encodedBlob),
               !blob.isEmpty,
               let server = DataManager.normalizedServerURL(from: selectedServerRaw) {
                saved = (server, model.signInClient ?? customClient ?? .currentMac)
            }

            let servers = await DataManager.signInServers(selectedServerURL: selectedServerRaw)
            try checkAuthenticationCancelled()

            if servers.isEmpty {
                throw SideSign.AnisetteError.noServersConfigured
            }
            logs += "Anisette servers (\(servers.count)): \(servers.map(\.absoluteString).joined(separator: ", "))\n"

            // Keep GrandSlam User-Agent at its default so SideSign uses anisetteData.userAgent per attempt.
            DeveloperPortal.shared.customHeaders.grandSlam.userAgent = Constants.GrandSlam.userAgent

            let clientSelector: @Sendable (SignInClient) -> [SignInClient] = { advertised in
                let defaults = SignInFailover.defaultClients(advertised)
                guard let customClient else { return defaults }
                var list = [customClient]
                for candidate in defaults where !list.contains(candidate) {
                    list.append(candidate)
                }
                return list
            }

            let task = Task<AuthSession, Error> {
                try await SignInFailover.run(
                    servers: servers,
                    saved: saved,
                    clients: clientSelector
                ) { attempt in
                    try self.checkAuthenticationCancelled()
                    if attempt.number == 1 {
                        self.signInStatus = "Signing in..."
                    } else {
                        self.signInStatus = "Attempt \(attempt.number). This can take a few minutes."
                    }
                    self.logs += "Attempt \(attempt.number): \(attempt.server.absoluteString) (\(attempt.client.clientInfo))\n"

                    do {
                        let (anisetteData, identity) = try await DataManager.fetchAnisetteForSignIn(attempt)
                        try self.checkAuthenticationCancelled()

                        DeveloperPortal.shared.customHeaders.appleAuth.userAgent = anisetteData.userAgent
                        let authSession = try await DeveloperPortal.shared.authenticate(
                            appleID: email,
                            password: pwd,
                            anisetteData: anisetteData,
                            xcodeVersion: "26.0",
                            verificationHandler: { [weak self] request in
                                guard let self else { return .cancel }
                                return await self.respondToVerification(request)
                            }
                        )
                        try self.checkAuthenticationCancelled()

                        DataManager.saveSignInIdentity(identity, from: attempt)
                        return authSession
                    } catch {
                        let classification = SignInFailure.classify(error)
                        self.logs += "Attempt \(attempt.number) failed (\(classification)): \(error.localizedDescription)\n"
                        throw error
                    }
                }
            }
            signInTask = task
            let authentication = try await task.value
            signInTask = nil

            try checkAuthenticationCancelled()
            logs += "Successfully signed in\n"
            signInStatus = "Fetching teams..."

            let teams = try await DeveloperPortal.shared.fetchTeams(
                for: authentication.account,
                session: authentication.session
            )
            try checkAuthenticationCancelled()

            DataManager.shared.model.account = authentication.account
            DataManager.shared.model.session = authentication.session
            Keychain.shared.appleIDEmailAddress = email
            Keychain.shared.appleIDPassword = pwd
            logs += "Successfully fetched teams\n"
            availableTeams = teams

            return true
        } catch {
            if isAuthenticationCancellationRequested || error is CancellationError {
                throw CancellationError()
            }
            print(error)
            throw error
        }
    }

    private func checkAuthenticationCancelled() throws {
        if Task.isCancelled || isAuthenticationCancellationRequested {
            throw CancellationError()
        }
    }

    private func respondToVerification(_ request: TwoFactorRequest) async -> TwoFactorResponse {
        guard !isAuthenticationCancellationRequested else { return .cancel }

        if case .selectDeliveryMethod(let preferredMode, let phoneNumbers) = request {
            switch preferredMode {
            case .trustedDevice:
                return .requestTrustedDevice
            case .sms:
                return .requestSMS(phoneID: phoneNumbers.first?.id ?? "1")
            case .voice:
                return .requestVoice(phoneID: phoneNumbers.first?.id ?? "1")
            }
        }

        if let error = request.error {
            logs += "\(error)\n"
        }
        return await withCheckedContinuation { continuation in
            verificationCodeContinuation = continuation
            verificationCode = ""
            needVerificationCode = true
            isVerificationCodeSubmitting = false
        }
    }


    
}
