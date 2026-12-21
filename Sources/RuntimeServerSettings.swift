import Foundation

/// JEER uses the owner's built-in server preset. The optional legacy mode
/// still reads its own saved endpoints. Baseline game files are not edited.
struct LoginEndpoint: Equatable {
    let host: String
    let port: UInt16
    var address: String { "\(host):\(port)" }
}

enum RuntimeServerSettings {
    static let cloudModeKey = "independent.runtime.jeerCloudMode.v1"
    static let defaultCloudMode = true
    static var isCloudMode: Bool {
        #if RESOURCE_UPDATE_TEST
        return false
        #else
        return (UserDefaults.standard.object(forKey: cloudModeKey) as? Bool) ?? defaultCloudMode
        #endif
    }
    static let jeerHost = "1.13.195.4"
    static let jeerLogin = LoginEndpoint(host: jeerHost, port: 22973)
    static let jeerResourceAddress = "http://" + jeerHost + ":41520/"
    static let jeerGamePort: UInt16 = 28610
    static var cloudReady: Bool { isLoginConfigured && resourceBaseURL != nil }
    static let loginKey = "independent.runtime.loginEndpoint.v1"
    static let resourceKey = "independent.runtime.resourceBaseURL.v1"
    // The legacy mode still rejects unset configuration.
    private static let unconfiguredSentinel = LoginEndpoint(host: "127.0.0.1", port: 1)

    static var storedLogin: LoginEndpoint? {
        parseLogin(UserDefaults.standard.string(forKey: loginKey) ?? "")
    }
    static var configuredLogin: LoginEndpoint? { isCloudMode ? jeerLogin : storedLogin }
    static var isLoginConfigured: Bool { configuredLogin != nil }
    static var login: LoginEndpoint { configuredLogin ?? unconfiguredSentinel }

    /// nil means no online fallback. The resource address must be explicitly
    /// configured; a URL observed in the Windows installer is not proof it is live.
    static var storedResourceBaseURL: URL? {
        guard let raw = UserDefaults.standard.string(forKey: resourceKey) else { return nil }
        return validateResourceURL(raw)
    }
    static var resourceBaseURL: URL? {
        isCloudMode ? validateResourceURL(jeerResourceAddress) : storedResourceBaseURL
    }

    static func parseLogin(_ input: String) -> LoginEndpoint? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = value.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2,
              let port = UInt16(pieces[1]), port > 0 else { return nil }
        // The game protocol encodes IPs in a fixed 16-byte field. No hostnames
        // or IPv6 until the channel rewrite supports those address families.
        let host = String(pieces[0])
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4,
              octets.allSatisfy({ $0.count <= 3 && UInt8($0) != nil && String(UInt8($0)!) == String($0) }) else {
            return nil
        }
        return LoginEndpoint(host: host, port: port)
    }

    static func validateResourceURL(_ raw: String) -> URL? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 500,
              var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        if let port = components.port, port <= 0 || port > 65535 { return nil }
        let segments = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(where: {
            let decoded = String($0).removingPercentEncoding ?? String($0)
            return decoded == ".." || decoded == "." || decoded.contains("\\")
        }) else { return nil }
        components.scheme = scheme
        if !components.path.hasSuffix("/") { components.path += "/" }
        return components.url
    }

    /// Test the URL currently typed on screen without persisting it.
    /// A successful HTTP connection does not imply desktop update compatibility.
    static func testResourceConnection(_ raw: String) async -> String {
        guard let origin = validateResourceURL(raw) else {
            return "请输入完整的 http:// 或 https:// 资源服务器地址。"
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var reachableCode: Int?
        var failureReason: String?
        var request = URLRequest(url: origin)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (_, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                reachableCode = http.statusCode
            }
        } catch {
            failureReason = error.localizedDescription
        }
        for path in ["_overlay/manifest.json", "manifest.json"] {
            let candidate = origin.appendingPathComponent(path)
            var probe = URLRequest(url: candidate)
            probe.cachePolicy = .reloadIgnoringLocalCacheData
            probe.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await session.data(for: probe)
                guard let http = response as? HTTPURLResponse else { continue }
                if reachableCode == nil { reachableCode = http.statusCode }
                guard (200...299).contains(http.statusCode),
                      data.count <= 4 * 1_048_576 else { continue }
                if let manifest = try? ResourceVersionManifest.parse(data) {
                    let verifiedCount = manifest.entries.filter { $0.verified }.count
                    return "连接成功（HTTP \(http.statusCode)）。识别远程版本 \(manifest.version)，清单文件 \(manifest.entries.count) 个，其中 SHA-256 可校验 \(verifiedCount) 个。请返回首页点“检查更新”；此处仅测试，不下载资源。"
                }
            } catch {
                if failureReason == nil { failureReason = error.localizedDescription }
            }
        }
        if let code = reachableCode {
            return "资源服务器已响应（HTTP \(code)），但未找到 iOS 支持的版本清单。电脑端可能使用不同更新协议；可按需补齐缺失资源，不代表已同步电脑端更新。"
        }
        return "连接失败：\(failureReason ?? "服务器无响应或网络不可用")。请核对 IP、端口和网络连接。"
    }

    /// Returns an explanatory error; never store a half-valid config.
    static func save(loginAddress: String, resourceAddress: String) -> String? {
        let game = loginAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let login = game.isEmpty ? nil : parseLogin(game)
        if !game.isEmpty && login == nil {
            return "游戏服格式错误，请填写 IPv4:端口，或者暂时留空。"
        }
        let value = resourceAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let resource = value.isEmpty ? nil : validateResourceURL(value)
        if !value.isEmpty && resource == nil {
            return "资源服请输入完整的 http:// 或 https:// 地址（可以留空以禁用热更新）。"
        }
        UserDefaults.standard.set(login?.address ?? "", forKey: loginKey)
        UserDefaults.standard.set(resource?.absoluteString ?? "", forKey: resourceKey)
        return nil
    }
}
