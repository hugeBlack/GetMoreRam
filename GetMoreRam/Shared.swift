//
//  Shared.swift
//  GetMoreRam
//
//  Created by s s on 2025/3/15.
//
import SwiftUI
import SideSign
import AnisetteKit

class AlertHelper<T> : ObservableObject {
    @Published var show = false
    private var result : T?
    private var c : CheckedContinuation<Void, Never>? = nil
    
    func open() async -> T? {
        await withCheckedContinuation { c in
            self.c = c
            Task { await MainActor.run {
                self.show = true
            }}
        }
        return self.result
    }
    
    func close(result: T?) {
        if let c {
            self.result = result
            c.resume()
            self.c = nil
        }
        DispatchQueue.main.async {
            self.show = false
        }

    }
}
typealias YesNoHelper = AlertHelper<Bool>

class InputHelper : AlertHelper<String> {
    @Published var initVal = ""
    
    func open(initVal: String) async -> String? {
        self.initVal = initVal
        return await super.open()
    }
    
    override func open() async -> String? {
        self.initVal = ""
        return await super.open()
    }
}

extension String: @retroactive Error {}
extension String: @retroactive LocalizedError {
    public var errorDescription: String? { return self }
        
//    private static var enBundle : Bundle? = {
//        let language = "en"
//        let path = Bundle.main.path(forResource:language, ofType: "lproj")
//        let bundle = Bundle(path: path!)
//        return bundle
//    }()
    
    var loc: String {
//        let message = NSLocalizedString(self, comment: "")
//        if message != self {
//            return message
//        }
//
//        if let forcedString = String.enBundle?.localizedString(forKey: self, value: nil, table: nil){
//            return forcedString
//        }else {
            return self
//        }
    }
    
    func localizeWithFormat(_ arguments: CVarArg...) -> String{
        String.localizedStringWithFormat(self.loc, arguments)
    }
    
}

class SharedModel: ObservableObject {
    static let defaultAnisetteServerURL = "https://ani.sidestore.io"
    static let legacyDefaultAnisetteClientInfo = "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    static let defaultAnisetteClientInfo = SignInClient.currentMac.clientInfo
    static let defaultAnisetteUA = SignInClient.currentMac.userAgent
    static let serverListSourceURL = URL(string: "https://servers.sidestore.io/servers.json")!
    static let preferredSignInServers = [
        "https://ani.sidestore.io",
        "https://new.ani.sidestore.io",
        "https://mac-ani.jkcoxson.com",
        "https://ani.sidestore.app",
        "https://ani.sidestore.zip",
        "https://ani.846969.xyz"
    ]

    @Published var isLogin = false
    @AppStorage("AnisetteServer") var anisetteServerURL = SharedModel.defaultAnisetteServerURL
    @AppStorage("AnisetteClientInfo") var anisetteClientInfo = SharedModel.defaultAnisetteClientInfo
    @AppStorage("AnisetteUA") var anisetteUA = SharedModel.defaultAnisetteUA
    @AppStorage("SignInAnisetteClientInfo") var signInAnisetteClientInfo = ""
    @AppStorage("SignInAnisetteUserAgent") var signInAnisetteUserAgent = ""
    var anisetteHeader: AnisetteRequestHeaders?
    var session: Session?
    var account: Account?
    var team: Team?

    var signInClient: SignInClient? {
        get {
            let info = signInAnisetteClientInfo.trimmingCharacters(in: .whitespacesAndNewlines)
            let agent = signInAnisetteUserAgent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !info.isEmpty, !agent.isEmpty else { return nil }
            return SignInClient(clientInfo: info, userAgent: agent)
        }
        set {
            signInAnisetteClientInfo = newValue?.clientInfo ?? ""
            signInAnisetteUserAgent = newValue?.userAgent ?? ""
        }
    }

    func customClient() -> SignInClient? {
        let rawInfo = anisetteClientInfo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawInfo.isEmpty else { return nil }
        let rawUA = anisetteUA.trimmingCharacters(in: .whitespacesAndNewlines)
        let client = SignInClient(
            clientInfo: rawInfo,
            userAgent: rawUA.isEmpty ? SignInClient.currentMac.userAgent : rawUA
        )
        if client.clientInfo == SignInClient.currentMac.clientInfo ||
            client.clientInfo == Self.legacyDefaultAnisetteClientInfo ||
            client.clientInfo == signInClient?.clientInfo ||
            client.usesAndroidADI {
            return nil
        }
        return client
    }

    func resetAnisetteSettings() {
        anisetteServerURL = Self.defaultAnisetteServerURL
        anisetteClientInfo = Self.defaultAnisetteClientInfo
        anisetteUA = Self.defaultAnisetteUA
        signInClient = nil
        anisetteHeader = nil
        AnisetteDataManager.shared.clearCache()
    }
}

struct SignInIdentity: Sendable {
    let identifier: UUID
    let adiBlob: Data
}

class DataManager {
    static let shared = DataManager()
    let model = SharedModel()

    static func normalizedServerURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmed),
              url.host != nil,
              let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme) else {
            return nil
        }
        return url
    }

    private static func serverDedupeKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString.lowercased()
        }
        let lowerScheme = components.scheme?.lowercased()
        let lowerHost = components.host?.lowercased()
        let normalizedPath = components.path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        components.scheme = lowerScheme
        components.host = lowerHost
        components.path = normalizedPath
        return components.url?.absoluteString ?? url.absoluteString.lowercased()
    }

    private static func fetchActiveServerURLs() async -> [URL] {
        var request = URLRequest(url: SharedModel.serverListSourceURL)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let httpResp = response as? HTTPURLResponse,
              httpResp.isSuccess,
              let serverData = try? JSONDecoder().decode(AnisetteServerData.self, from: data) else {
            return []
        }

        return serverData.servers
            .filter { !$0.isHidden }
            .compactMap { normalizedServerURL(from: $0.address) }
    }

    static func signInServers(selectedServerURL: String) async -> [URL] {
        let preferred = SharedModel.preferredSignInServers.compactMap { normalizedServerURL(from: $0) }
        let preferredKeys = Set(preferred.map(serverDedupeKey(for:)))

        var active = await fetchActiveServerURLs()
        if active.isEmpty {
            active = preferred
        }
        let activeKeys = Set(active.map(serverDedupeKey(for:)))

        var ordered: [URL] = []
        var seen = Set<String>()

        func appendUnique(_ url: URL) {
            let key = serverDedupeKey(for: url)
            if seen.insert(key).inserted {
                ordered.append(url)
            }
        }

        if let selected = normalizedServerURL(from: selectedServerURL) {
            appendUnique(selected)
        }
        for url in preferred where activeKeys.contains(serverDedupeKey(for: url)) {
            appendUnique(url)
        }
        for url in active where !preferredKeys.contains(serverDedupeKey(for: url)) {
            appendUnique(url)
        }
        for url in preferred {
            appendUnique(url)
        }
        return ordered
    }

    static func fetchAnisetteForSignIn(_ attempt: SignInAttempt) async throws -> (data: AnisetteData, identity: SignInIdentity) {
        let keychain = Keychain.shared
        var identifier = UUID()
        var savedBlob: Data?
        if attempt.reusesSavedIdentity,
           let savedIdentifier = keychain.anisetteDeviceIdentifier,
           let encodedBlob = keychain.adiPb,
           let blob = Data(base64Encoded: encodedBlob),
           !blob.isEmpty {
            identifier = savedIdentifier
            savedBlob = blob
        }

        var headers = AnisetteRequestHeaders().with {
            $0.clientInfo = attempt.client.clientInfo
            $0.userAgent = attempt.client.userAgent
        }
        let signInSerial = headers.serialNumber ?? AnisetteConstants.defaultSerialNumber
        if savedBlob == nil && attempt.sendsSetUpSerial && headers.serialNumber == nil {
            headers.serialNumber = SignInFailover.setUpSerial
        }

        let manager = AnisetteDataManager.shared
        manager.clearCache()
        var (data, newBlob) = try await manager.fetchAnisetteData(
            mode: .remote(server: attempt.server),
            identifier: identifier,
            existingAdiBlob: savedBlob,
            headers: headers
        )
        // Only provisioning needs the placeholder serial; sign-in and later requests send the usual one.
        data.serialNumber = signInSerial
        guard let blob = newBlob ?? savedBlob else {
            throw SideSign.AnisetteError.invalidAnisetteData
        }
        return (data, SignInIdentity(identifier: identifier, adiBlob: blob))
    }

    @MainActor
    static func saveSignInIdentity(_ identity: SignInIdentity, from attempt: SignInAttempt) {
        let keychain = Keychain.shared
        keychain.identifier = withUnsafeBytes(of: identity.identifier.uuid) { Data($0).base64EncodedString() }
        keychain.adiPb = identity.adiBlob.base64EncodedString()

        let model = DataManager.shared.model
        model.signInClient = attempt.client
        model.anisetteServerURL = attempt.server.absoluteString
        model.anisetteClientInfo = attempt.client.clientInfo
        model.anisetteUA = attempt.client.userAgent
        model.anisetteHeader = AnisetteRequestHeaders().with {
            $0.clientInfo = attempt.client.clientInfo
            $0.userAgent = attempt.client.userAgent
        }
        AnisetteDataManager.shared.clearCache()
    }

    public static func fetchAnisetteData(logger: (((String) async -> Void))? = nil) async throws -> AnisetteData {
        let (serverRaw, clientInfoRaw, userAgentRaw, fallbackClient) = await MainActor.run {
            let model = DataManager.shared.model
            return (
                model.anisetteServerURL,
                model.anisetteClientInfo,
                model.anisetteUA,
                model.signInClient ?? .currentMac
            )
        }

        guard let url = normalizedServerURL(from: serverRaw) else {
            throw AnisetteError.invalidURL
        }
        await logger?("Anisette URL: \(url.absoluteString)\n")

        let trimmedInfo = clientInfoRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUA = userAgentRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedClientInfo = SignInClient.normalize(trimmedInfo.isEmpty ? fallbackClient.clientInfo : trimmedInfo)
        let resolvedUA = trimmedUA.isEmpty ? fallbackClient.userAgent : trimmedUA

        let keychain = Keychain.shared
        let savedIdentifier = keychain.anisetteDeviceIdentifier
        let identifier = savedIdentifier ?? UUID()
        let savedBlob: Data? = savedIdentifier == nil ? nil : keychain.adiPb.flatMap {
            let decoded = Data(base64Encoded: $0)
            return decoded?.isEmpty == false ? decoded : nil
        }

        let baseHeaders = AnisetteRequestHeaders().with {
            $0.clientInfo = resolvedClientInfo
            $0.userAgent = resolvedUA
        }
        let signInSerial = baseHeaders.serialNumber ?? AnisetteConstants.defaultSerialNumber
        await MainActor.run {
            DataManager.shared.model.anisetteHeader = baseHeaders
        }

        let manager = AnisetteDataManager.shared
        var requestHeaders = baseHeaders
        if savedBlob == nil && requestHeaders.serialNumber == nil {
            requestHeaders.serialNumber = SignInFailover.setUpSerial
            manager.clearCache()
        }

        var result: (data: AnisetteData, newAdiBlob: Data?)
        var effectiveIdentifier = identifier
        do {
            result = try await manager.fetchAnisetteData(
                mode: .remote(server: url),
                identifier: identifier,
                existingAdiBlob: savedBlob,
                headers: requestHeaders
            )
        } catch SideSign.AnisetteError.badServerResponse(_, let payload)
            where savedBlob != nil && payload.contains("-45061") && !Task.isCancelled {
            await logger?("Anisette provisioning expired. Retrying…\n")
            effectiveIdentifier = UUID()
            var retryHeaders = baseHeaders
            if retryHeaders.serialNumber == nil {
                retryHeaders.serialNumber = SignInFailover.setUpSerial
            }
            manager.clearCache()
            result = try await manager.fetchAnisetteData(
                mode: .remote(server: url),
                identifier: effectiveIdentifier,
                existingAdiBlob: nil,
                headers: retryHeaders
            )
        }

        result.data.serialNumber = signInSerial
        guard !Task.isCancelled else { throw CancellationError() }
        if let newBlob = result.newAdiBlob {
            keychain.identifier = withUnsafeBytes(of: effectiveIdentifier.uuid) { Data($0).base64EncodedString() }
            keychain.adiPb = newBlob.base64EncodedString()
        }
        await logger?("Successfully fetched Anisette data\n")
        return result.data
    }
}

extension Error {
    var detailedDescription: String {
        let localizedError = self as? LocalizedError
        var lines: [String] = []
        
        if let description = localizedError?.errorDescription, !description.isEmpty {
            lines.append(description)
        } else {
            let nsError = self as NSError
            lines.append(nsError.localizedDescription)
        }
        
        if let failureReason = localizedError?.failureReason, !failureReason.isEmpty {
            lines.append("Reason: \(failureReason)")
        }
        
        if let recoverySuggestion = localizedError?.recoverySuggestion, !recoverySuggestion.isEmpty {
            lines.append("Suggestion: \(recoverySuggestion)")
        }
        
        let nsError = self as NSError
        if nsError.domain != NSCocoaErrorDomain || nsError.code != 0 {
            lines.append("Domain: \(nsError.domain)")
            lines.append("Code: \(nsError.code)")
        }
        
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            lines.append("Underlying: \(underlying.detailedDescription)")
        }
        
        return lines.joined(separator: "\n")
    }
}
