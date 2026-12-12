import Foundation
import QuarkFSCore

private struct IdentityCheckError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// This protocol handles every URL inside the test session: no account or network.
private final class IdentityFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.value(forHTTPHeaderField: "User-Agent") == "QuarkFS",
              request.value(forHTTPHeaderField: "Origin") == nil,
              request.value(forHTTPHeaderField: "Referer") == nil else {
            client?.urlProtocol(self, didFailWithError: IdentityCheckError("unexpected public client identity"))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

func runRequestIdentityChecks() async throws {
    // Captured independently from the 1.2.2 engine configuration.
    let quarkPCUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch"
    let expected = "[quark]\ntype = quark\ncookie = nonsecret-fixture\nuser_agent = \(quarkPCUserAgent)\n"
    guard try RuntimeConfiguration.text(obscuredCookie: "nonsecret-fixture") == expected else {
        throw IdentityCheckError("file request profile differs from 1.2.2")
    }
    let inherited = ["PATH": "/usr/bin", "LANG": "C", "RCLONE_DRY_RUN": "true", "rclone_log_level": "DEBUG",
                     "RCLONE_CONFIG_QUARK_USER_AGENT": "stale", "RCLONE_QUARK_USER_AGENT": "stale"]
    guard RuntimeConfiguration.engineEnvironment(inheriting: inherited) == ["PATH": "/usr/bin", "LANG": "C"] else {
        throw IdentityCheckError("launch inherited stale engine options")
    }
    let settings = try JSONDecoder().decode(AppSettings.self, from:
        Data(#"{"infusePort":8888,"automaticUpdateCheck":false,"profile":"balanced","clientIdentity":"unused"}"#.utf8))
    guard settings.infusePort == 8888, settings.profile == .balanced, !settings.automaticUpdateCheck,
          let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any],
          saved["clientIdentity"] == nil else { throw IdentityCheckError("unrelated preferences must survive the upgrade") }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [IdentityFixtureProtocol.self]
    do {
        _ = try await QuarkLoginClient(configuration: config).start()
        throw IdentityCheckError("a denied login must not be reported as successful")
    } catch QuarkLoginError.httpStatus(403) {}
    print("PASS: 1.2.2 file profile, native QR identity, service refusal, legacy preferences (offline)")
}
