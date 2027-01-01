import Foundation
import SideSign

/// SideSign owns the authentication exchange but doesn't expose its client
/// dictionary. Adapt just the GrandSlam POSTs on the sign-in session.
final class GrandSlamProtocol: URLProtocol, @unchecked Sendable {

    private var forwardingTask: URLSessionDataTask?

    override class func canInit(with request: URLRequest) -> Bool {
        request.httpMethod == "POST" && request.url == SideSign.Constants.URLs.grandSlamAuth
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    static func prepare(_ request: URLRequest) throws -> (request: URLRequest, operation: String) {
        let body: Any
        if let data = request.httpBody {
            body = try PropertyListSerialization.propertyList(from: data, format: nil)
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            body = try PropertyListSerialization.propertyList(with: stream, options: [], format: nil)
        } else {
            throw URLError(.requestBodyStreamExhausted)
        }

        guard var envelope = body as? [String: Any],
              var parameters = envelope["Request"] as? [String: Any],
              let operation = parameters["o"] as? String,
              ["init", "complete", "apptokens"].contains(operation),
              let cpd = parameters["cpd"] as? [String: Any],
              let deviceID = cpd["X-Mme-Device-Id"] as? String,
              let otp = cpd["X-Apple-I-MD"] as? String,
              let machineID = cpd["X-Apple-I-MD-M"] as? String else {
            throw URLError(.cannotParseResponse)
        }

        // Match isideload's get_client_provided_data, including plist string types.
        parameters["cpd"] = [
            "bootstrap": "true", "icscrec": "true", "pbe": "false", "prkgen": "true",
            "loc": "en_US", "svct": "iCloud", "capp": "Xcode",
            "X-Mme-Device-Id": deviceID, "X-Apple-I-MD": otp, "X-Apple-I-MD-M": machineID
        ]
        envelope["Request"] = parameters

        var result = request
        result.httpBody = try PropertyListSerialization.data(fromPropertyList: envelope, format: .xml, options: 0)
        result.setValue(nil, forHTTPHeaderField: "Content-Length")
        result.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        result.setValue(DataManager.shared.model.gsaClientAppName, forHTTPHeaderField: "X-Apple-Client-App-Name")
        result.setValue(DataManager.shared.model.gsaClientBundleID, forHTTPHeaderField: "X-Apple-I-Client-Bundle-Id")
        result.setValue(DataManager.shared.model.gsaXcodeVersion, forHTTPHeaderField: "X-Xcode-Version")
        result.setValue(SideSign.Constants.GrandSlam.authApp, forHTTPHeaderField: "X-Apple-App-Info")
        result.setValue(cpd["X-Apple-I-SRL-NO"] as? String, forHTTPHeaderField: "X-Apple-I-SRL-NO")
        return (result, operation)
    }

    override func startLoading() {
        do {
            let (adapted, operation) = try Self.prepare(request)
            // This protocol is only registered on the private sign-in session.
            forwardingTask = URLSession.shared.dataTask(with: adapted) { [weak self] data, response, error in
                guard let self else { return }
                guard let response, let data, error == nil else {
                    client?.urlProtocol(self, didFailWithError: error ?? URLError(.badServerResponse))
                    return
                }
                // SideSign otherwise discards which operation returned this code.
                if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   let reply = plist["Response"] as? [String: Any],
                   let status = reply["Status"] as? [String: Any],
                   let code = status["ec"] as? Int, code == GrandSlamAuthErrorCodes.unknownAccount {
                    let message = status["em"] as? String ?? "Sign-in failed."
                    let reason = "GrandSlam \(operation) (\(code)): \(message)"
                    client?.urlProtocol(self, didFailWithError: NSError(domain: "GrandSlam", code: code,
                        userInfo: [NSLocalizedDescriptionKey: reason]))
                    return
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
            forwardingTask?.resume()
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        forwardingTask?.cancel()
    }
}
