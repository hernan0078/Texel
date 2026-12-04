import AuthenticationServices
import CryptoKit
import Security
import UIKit

enum SyncService: String, Codable, CaseIterable {
    case folder, google, dropbox

    var title: String {
        switch self { case .folder: "iCloud Drive / Files".localized; case .google: "Google Drive"; case .dropbox: "Dropbox" }
    }
    private var registration: String {
        let key = self == .google ? "TexelGoogleClientPrefix" : "TexelDropboxAppKey"
        return Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
    }
    var configured: Bool { self != .folder && !registration.isEmpty && registration != "unconfigured" && !registration.contains("$") }
    var clientID: String { self == .google ? registration + ".apps.googleusercontent.com" : registration }
    var scheme: String { self == .google ? "com.googleusercontent.apps." + registration : "db-" + registration }
    var redirect: String { self == .google ? scheme + ":/oauthredirect" : scheme + "://2/token" }
    var tokenURL: URL {
        URL(string: self == .google ? "https://oauth2.googleapis.com/token" : "https://api.dropboxapi.com/oauth2/token")!
    }
}

struct SyncConnection: Codable {
    var id = UUID()
    let service: SyncService
    var bookmark: Data?
    var folderName: String?
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

enum SyncCredentials {
    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.texel.cloudsync",
         kSecAttrAccount as String: id.uuidString]
    }
    static func save(_ token: String, id: UUID) throws {
        var values = query(id)
        values[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        values[kSecValueData as String] = Data(token.utf8)
        guard SecItemAdd(values as CFDictionary, nil) == errSecSuccess else { throw SyncProblem("The account could not be saved in Keychain.") }
    }
    static func read(_ id: UUID) throws -> String {
        var values = query(id)
        values[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(values as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
            throw SyncProblem("Reconnect your cloud account in Settings to continue syncing.")
        }
        return token
    }
    static func forget(_ id: UUID) { SecItemDelete(query(id) as CFDictionary) }
}

struct CloudToken: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Int?

    static func request(_ service: SyncService, fields: [String: String], session: URLSession = .shared) async throws -> Self {
        var parts = URLComponents()
        parts.queryItems = fields.merging(["client_id": service.clientID]) { first, _ in first }.map(URLQueryItem.init)
        var request = URLRequest(url: service.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data((parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SyncProblem(String(format: "%@ could not authorize Texel. Check the connection or reconnect your account.".localized, service.title))
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

@MainActor
final class CloudSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }

    func connect(_ service: SyncService) async throws -> SyncConnection {
        guard service.configured else { throw SyncProblem(String(format: "Direct %@ sign-in needs a Texel app registration.".localized, service.title)) }
        func nonce() throws -> String {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw SyncProblem("Sign-in could not start.") }
            return Data(bytes).base64URL
        }
        let verifier = try nonce(), state = try nonce()
        var url = URLComponents(string: service == .google ? "https://accounts.google.com/o/oauth2/v2/auth" : "https://www.dropbox.com/oauth2/authorize")!
        var fields = ["client_id": service.clientID, "redirect_uri": service.redirect, "state": state,
                      "response_type": "code", "code_challenge_method": "S256",
                      "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).base64URL]
        if service == .google {
            fields["scope"] = "https://www.googleapis.com/auth/drive.appdata"
            fields["access_type"] = "offline"
            fields["prompt"] = "consent"
        } else {
            fields["scope"] = "files.metadata.read files.content.read files.content.write"
            fields["token_access_type"] = "offline"
        }
        url.queryItems = fields.map(URLQueryItem.init)
        guard let authorization = url.url else { throw SyncProblem("The sign-in address is invalid.") }
        defer { session = nil }
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let auth = ASWebAuthenticationSession(url: authorization, callbackURLScheme: service.scheme) { url, error in
                if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: error ?? CancellationError()) }
            }
            auth.presentationContextProvider = self
            session = auth
            if !auth.start() { continuation.resume(throwing: SyncProblem("The sign-in window could not open.")) }
        }
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard callback.absoluteString.components(separatedBy: "?").first == service.redirect,
              items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value else {
            throw SyncProblem("Sign-in was not completed.")
        }
        let token = try await CloudToken.request(service, fields: ["grant_type": "authorization_code", "code": code,
                                                     "code_verifier": verifier, "redirect_uri": service.redirect])
        guard let refresh = token.refresh_token else { throw SyncProblem("Allow offline access so Texel can sync between sessions.") }
        let connection = SyncConnection(service: service)
        try SyncCredentials.save(refresh, id: connection.id)
        return connection
    }
}
