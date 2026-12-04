import Foundation

/// Drive's private appDataFolder and a Dropbox App Folder both expose a flat collection to Texel.
/// ROMs travel from disk or in bounded chunks, including disc images larger than 4 GB.
final class AccountSyncStorage: SyncStorage {
    private let connection: SyncConnection
    private let session: URLSession
    private let refreshToken: (UUID) throws -> String
    private var access: (token: String, expires: Date)?
    private var google: Bool { connection.service == .google }
    private let drive = "https://www.googleapis.com/drive/v3/files"
    private let rpc = "https://api.dropboxapi.com/2/files/"
    private let content = "https://content.dropboxapi.com/2/files/"

    init(_ connection: SyncConnection, session: URLSession = .shared, refreshToken: @escaping (UUID) throws -> String = SyncCredentials.read) {
        self.connection = connection
        self.session = session
        self.refreshToken = refreshToken
    }

    private func authorized(_ url: URL, method: String = "GET") async throws -> URLRequest {
        if access == nil || access!.expires <= Date() {
            let token = try await CloudToken.request(connection.service, fields: [
                "grant_type": "refresh_token", "refresh_token": try refreshToken(connection.id)
            ], session: session)
            access = (token.access_token, Date().addingTimeInterval(TimeInterval((token.expires_in ?? 3600) - 60)))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + access!.token, forHTTPHeaderField: "Authorization")
        return request
    }

    private func checked(_ response: URLResponse, allowing: Set<Int> = []) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw SyncProblem("The cloud service returned an unreadable response.") }
        guard (200..<300).contains(http.statusCode) || allowing.contains(http.statusCode) else {
            if http.statusCode == 401 { access = nil }
            throw SyncProblem(String(format: "%@ returned HTTP %lld. Check the account and available storage, then sync again.".localized, connection.service.title, http.statusCode))
        }
        return http
    }

    private func dropboxJSON(_ endpoint: String, _ body: [String: Any]) async throws -> Data {
        var request = try await authorized(URL(string: rpc + endpoint)!, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        _ = try checked(response)
        return data
    }

    private struct DriveFile: Decodable { var id: String; var name: String; var version: String? }
    private struct DropboxFile: Decodable { var name: String; var rev: String? }
    private func object(_ file: DriveFile) -> CloudObject { CloudObject(name: file.name, id: file.id, revision: file.version) }
    private func object(_ file: DropboxFile) -> CloudObject { CloudObject(name: file.name, id: "/" + file.name, revision: file.rev) }

    func list() async throws -> [CloudObject] {
        var result: [CloudObject] = []
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            if google {
                struct Page: Decodable { var files: [DriveFile]; var nextPageToken: String? }
                var url = URLComponents(string: drive)!
                var fields = ["spaces": "appDataFolder", "q": "trashed = false", "pageSize": "1000",
                              "fields": "nextPageToken,files(id,name,version)"]
                fields["pageToken"] = cursor
                url.queryItems = fields.map(URLQueryItem.init)
                let (data, response) = try await session.data(for: authorized(url.url!))
                _ = try checked(response)
                let page = try JSONDecoder().decode(Page.self, from: data)
                result.append(contentsOf: page.files.map(object))
                cursor = page.nextPageToken
            } else {
                struct Page: Decodable { var entries: [DropboxFile]; var has_more: Bool; var cursor: String }
                let data = try await dropboxJSON(cursor == nil ? "list_folder" : "list_folder/continue",
                                                 cursor.map { ["cursor": $0] } ?? ["path": ""])
                let page = try JSONDecoder().decode(Page.self, from: data)
                result.append(contentsOf: page.entries.filter { $0.rev != nil }.map(object))
                cursor = page.has_more ? page.cursor : nil
            }
        } while cursor != nil
        return result
    }

    private func dropboxRequest(_ endpoint: String, _ args: [String: Any]) async throws -> URLRequest {
        var request = try await authorized(URL(string: content + endpoint)!, method: "POST")
        let data = try JSONSerialization.data(withJSONObject: args)
        request.setValue(String(decoding: data, as: UTF8.self), forHTTPHeaderField: "Dropbox-API-Arg")
        return request
    }

    func download(_ object: CloudObject, to destination: URL) async throws {
        let request: URLRequest
        if google {
            var url = URLComponents(url: URL(string: drive)!.appendingPathComponent(object.id), resolvingAgainstBaseURL: false)!
            url.queryItems = [URLQueryItem(name: "alt", value: "media")]
            request = try await authorized(url.url!)
        } else {
            request = try await dropboxRequest("download", ["path": object.id])
        }
        let (temp, response) = try await session.download(for: request)
        _ = try checked(response)
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    func upload(_ file: URL, name: String, replacing previous: CloudObject?) async throws -> CloudObject {
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw SyncProblem("Cannot determine the upload size.") }
        if google {
            var url = URL(string: "https://www.googleapis.com/upload/drive/v3/files")!
            if let previous { url.appendPathComponent(previous.id) }
            url.append(queryItems: [.init(name: "uploadType", value: "resumable"), .init(name: "fields", value: "id,name,version")])
            var request = try await authorized(url, method: previous == nil ? "POST" : "PATCH")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
            request.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
            var metadata: [String: Any] = ["name": name]
            if previous == nil { metadata["parents"] = ["appDataFolder"] }
            request.httpBody = try JSONSerialization.data(withJSONObject: metadata)
            let (_, response) = try await session.data(for: request)
            guard let location = try checked(response).value(forHTTPHeaderField: "Location"), let target = URL(string: location),
                  target.scheme == "https", target.host?.hasSuffix(".googleapis.com") == true else {
                throw SyncProblem("Google Drive could not start the upload.")
            }
            var put = URLRequest(url: target)
            put.httpMethod = "PUT"
            put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (data, finished) = try await session.upload(for: put, fromFile: file)
            _ = try checked(finished)
            return object(try JSONDecoder().decode(DriveFile.self, from: data))
        }

        let mode: Any = previous?.revision.map { [".tag": "update", "update": $0] as Any } ?? ("add" as Any)
        let commit: [String: Any] = ["path": "/" + name, "mode": mode, "autorename": false, "mute": true]
        let chunkSize = 8 << 20
        if size <= chunkSize {
            var request = try await dropboxRequest("upload", commit)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await session.upload(for: request, fromFile: file)
            _ = try checked(response)
            return object(try JSONDecoder().decode(DropboxFile.self, from: data))
        }

        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var sessionID: String?
        var offset = 0
        while offset < size {
            try Task.checkCancellation()
            guard let bytes = try input.read(upToCount: min(chunkSize, size - offset)), !bytes.isEmpty else {
                throw SyncProblem("A file changed during upload. Sync again.")
            }
            let last = offset + bytes.count == size
            var args: [String: Any] = [:]
            if let sessionID { args["cursor"] = ["session_id": sessionID, "offset": offset] as [String: Any] }
            if last { args["commit"] = commit }
            let endpoint = sessionID == nil ? "start" : (last ? "finish" : "append_v2")
            var request = try await dropboxRequest("upload_session/" + endpoint, args)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await session.upload(for: request, from: bytes)
            _ = try checked(response)
            if last { return object(try JSONDecoder().decode(DropboxFile.self, from: data)) }
            if sessionID == nil {
                struct Started: Decodable { let session_id: String }
                sessionID = try JSONDecoder().decode(Started.self, from: data).session_id
            }
            offset += bytes.count
        }
        throw SyncProblem("Dropbox did not finish the upload.")
    }

    func remove(_ object: CloudObject) async throws {
        if google {
            let request = try await authorized(URL(string: drive)!.appendingPathComponent(object.id), method: "DELETE")
            let (_, response) = try await session.data(for: request)
            _ = try checked(response, allowing: [404])
        } else {
            _ = try await dropboxJSON("delete_v2", ["path": object.id])
        }
    }
}
