import Foundation

/// Low-level ConnectRPC unary transport against a local Language Server / Hub loopback port.
enum ConnectRPC {

    private struct LocalUserConfig: Decodable {
        struct UserConfig: Decodable {
            struct UserSettings: Decodable {
                let queuedMessageDeliveryStrategy: String?
            }
            let userSettings: UserSettings?
        }
        let userConfig: UserConfig?
        let userSettings: UserConfig.UserSettings?
    }

    static func rpc(
        conn: CascadeConnection,
        method: String,
        body: Data,
        timeout: TimeInterval
    ) async throws -> Data {
        try await serviceRPC(
            conn: conn,
            service: "exa.language_server_pb.LanguageServerService",
            method: method,
            body: body,
            timeout: timeout
        )
    }

    static func serviceRPC(
        conn: CascadeConnection,
        service: String,
        method: String,
        body: Data,
        timeout: TimeInterval
    ) async throws -> Data {
        guard let url = URL(string: "http://127.0.0.1:\(conn.port)/\(service)/\(method)") else {
            throw CascadeClient.ClientError.rpcError(0, "Invalid loopback RPC URL")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(conn.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        req.setValue(conn.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")
        req.httpBody = body

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw CancellationError()
        } catch {
            throw CascadeClient.ClientError.rpcError(0, error.localizedDescription)
        }

        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return try validateHTTPResponse(data: data, statusCode: code)
    }

    static func validateHTTPResponse(data: Data, statusCode: Int) throws -> Data {
        guard (200..<300).contains(statusCode) else {
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw CascadeClient.ClientError.rpcError(
                statusCode,
                text.isEmpty ? "HTTP \(statusCode)" : String(text.prefix(240))
            )
        }
        return data
    }

    static func readLocalConfigDeliveryStrategy() -> String? {
        let cfgURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config/config.json")
        guard let data = try? Data(contentsOf: cfgURL),
              let decoded = try? JSONDecoder().decode(LocalUserConfig.self, from: data) else {
            return nil
        }
        return decoded.userConfig?.userSettings?.queuedMessageDeliveryStrategy
            ?? decoded.userSettings?.queuedMessageDeliveryStrategy
    }
}
