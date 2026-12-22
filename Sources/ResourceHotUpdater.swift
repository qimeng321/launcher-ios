import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Lazy resource completion: packaged game -> verified disk cache -> remote URL.
/// Never mutates the original .srom installation or the active mobile patch.
/// A remote manifest is not assumed: unknown Windows update protocols must not
/// be silently fabricated. Only files actually requested by the game are fetched.
final class ResourceHotUpdater {
    enum DownloadFailure: LocalizedError {
        case invalidPath, noResourceServer, invalidResponse, tooLarge, invalidAsset
        var errorDescription: String? {
            switch self {
            case .invalidPath: return "非法资源路径"
            case .noResourceServer: return "资源服务器未设置"
            case .invalidResponse: return "资源服未返回有效文件 (HTTP/跳转失败)"
            case .tooLarge: return "资源文件超过 80 MiB 限制"
            case .invalidAsset: return "资源内容校验失败"
            }
        }
    }

    static let maxAssetBytes: Int64 = 80 * 1_048_576
    private static let rootFolderName = "ResourceHotCache"
    private let cloudMode: Bool
    private let endpoint: URL
    let cacheRoot: URL
    private let session: URLSession
    private let lock = NSLock()
    private var pending: [String: [(Result<URL, Error>) -> Void]] = [:]
    private let activatedOverlay: (root: URL, files: Set<String>, verifiedFiles: Set<String>, version: String)?
    let lazyCacheRoot: URL

    private static func supportDirectory() -> URL {
        #if RESOURCE_UPDATE_TEST
        if let location = ProcessInfo.processInfo.environment["RESOURCE_UPDATE_TEST_CACHE_ROOT"],
           !location.isEmpty { return URL(fileURLWithPath: location, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    init?(gameRoot: URL, revision: String?, cloudMode: Bool = false) {
        guard let endpoint = RuntimeServerSettings.resourceBaseURL else { return nil }
        self.endpoint = endpoint
        self.cloudMode = cloudMode
        self.cacheRoot = Self.cacheLocation(endpoint: endpoint, revision: revision)
        // Snapshot the active version for this game session. Do not reload a
        // potentially large manifest JSON on every HTTP asset request.
        self.activatedOverlay = ResourceVersionUpdater.activeOverlay(cacheRoot: self.cacheRoot)
        let lazyRevision = self.activatedOverlay?.version ?? "pre-manifest"
        self.lazyCacheRoot = self.cacheRoot.appendingPathComponent("lazy", isDirectory: true)
            .appendingPathComponent(lazyRevision, isDirectory: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 90
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    private static func cacheLocation(endpoint: URL, revision: String?) -> URL {
        let safeRevision = (revision ?? "unknown").filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let revisionFolder = safeRevision.isEmpty ? "unknown" : String(safeRevision.prefix(72))
        let appSupport = Self.supportDirectory()
        // Isolate different resource origins even when they advertise the
        // same game revision. A server switch must never reuse old-host files.
        var originFingerprint: UInt64 = 14_695_981_039_346_656_037
        for byte in endpoint.absoluteString.utf8 {
            originFingerprint = (originFingerprint ^ UInt64(byte)) &* 1_099_511_628_211
        }
        let originFolder = String(originFingerprint, radix: 16)
        return appSupport.appendingPathComponent(Self.rootFolderName, isDirectory: true)
            .appendingPathComponent(revisionFolder, isDirectory: true)
            .appendingPathComponent(originFolder, isDirectory: true)
    }

    private static func cloudCacheLocation() throws -> URL {
        guard let endpoint = RuntimeServerSettings.resourceBaseURL, RuntimeServerSettings.isCloudMode else {
            throw DownloadFailure.noResourceServer
        }
        return cacheLocation(endpoint: endpoint, revision: RuntimeServerSettings.cloudScope)
    }

    static func clearCurrentCloudCache() throws {
        let root = try cloudCacheLocation()
        // Preserve the small bootstrap comparison snapshot so a manual
        // cache clear cannot hide a later server revision change.
        let lazy = root.appendingPathComponent("lazy", isDirectory: true)
        if FileManager.default.fileExists(atPath: lazy.path) {
            try FileManager.default.removeItem(at: lazy)
        }
    }

    static func currentCloudCacheBytes() -> Int64 {
        guard let root = try? cloudCacheLocation(),
              let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in iterator {
            if let v = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true {
                total += Int64(v.fileSize ?? 0)
            }
        }
        return total
    }

    // Probe real bootstrap bytes, not only version strings. No claim that
    // unchanged bootstrap files prove all remote assets are unchanged.
    static func refreshCloudBootstrap() async throws -> Bool {
        guard let endpoint = RuntimeServerSettings.resourceBaseURL else { throw DownloadFailure.noResourceServer }
        let root = try cloudCacheLocation()
        let scope = RuntimeServerSettings.cloudScope
        let fm = FileManager.default
        let snapshot = root.appendingPathComponent("bootstrap", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 45
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let paths = ["base.version", "core.version", "version.swf", "Client.swf", "login/Login.swf", "config/dll.xml"]
        var files: [String: Data] = [:]
        for relative in paths {
            var url = endpoint
            for part in relative.split(separator: "/") { url.appendPathComponent(String(part)) }
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (temporary, response) = try await session.download(for: request)
            defer { try? fm.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url?.host?.lowercased() == endpoint.host?.lowercased() else { throw DownloadFailure.invalidResponse }
            let size = (try fm.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else { throw DownloadFailure.invalidAsset }
            guard size <= 20 * 1_048_576 else { throw DownloadFailure.tooLarge }
            let bytes = try Data(contentsOf: temporary)
            if relative.hasSuffix(".swf") && relative != "version.swf" {
                guard ["FWS", "CWS", "ZWS"].contains(String(data: bytes.prefix(3), encoding: .ascii) ?? "") else { throw DownloadFailure.invalidAsset }
            }
            if relative == "version.swf" {
                let b = Array(bytes.prefix(6))
                guard b.count == 6, Int(b[4]) * 256 + Int(b[5]) <= 2048,
                      6 + (Int(b[4]) * 256 + Int(b[5])) * 24 <= bytes.count,
                      !["<ht", "<!D", "<?x", "<HT"].contains(String(data: bytes.prefix(3), encoding: .ascii) ?? "") else { throw DownloadFailure.invalidAsset }
            }
            if relative.hasSuffix(".version") {
                guard bytes.count <= 128, let version = String(data: bytes, encoding: .utf8),
                      !version.contains("<"), !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DownloadFailure.invalidAsset }
            }
            if relative == "config/dll.xml" {
                guard let xml = String(data: bytes, encoding: .utf8), !xml.lowercased().contains("<html"), xml.contains("<") else { throw DownloadFailure.invalidAsset }
            }
            files[relative] = bytes
        }
        guard scope == RuntimeServerSettings.cloudScope, RuntimeServerSettings.isCloudMode else { throw DownloadFailure.invalidResponse }
        let lazy = root.appendingPathComponent("lazy/pre-manifest", isDirectory: true)
        let changed = files.contains { relative, data in
            let previous = (try? Data(contentsOf: snapshot.appendingPathComponent(relative))) ??
                (try? Data(contentsOf: lazy.appendingPathComponent(relative)))
            return previous.map { $0 != data } ?? false
        }
        if changed {
            RuntimeServerSettings.cloudPatchSuspended = true
            if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
        }
        for (relative, data) in files {
            for base in [snapshot, lazy] {
                let file = base.appendingPathComponent(relative)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            }
        }
        return changed
    }

    static func clearAllCachedResources() throws {
        let base = supportDirectory().appendingPathComponent(rootFolderName, isDirectory: true)
        if FileManager.default.fileExists(atPath: base.path) {
            try FileManager.default.removeItem(at: base)
        }
    }

    /// Allow only game resource directories. Reject traversal and URL metacharacters.
    static func isAllowedResource(_ relative: String) -> Bool {
        guard !relative.isEmpty, relative.count <= 700,
              !relative.hasPrefix("/"), !relative.contains("\\"), !relative.contains("?"),
              !relative.contains("#"), !relative.contains(":"), !relative.contains("%") else { return false }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 1 && parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
        return ["resource", "module", "config", "dll", "login", "assets", "ext", "flash", "images", "nono"].contains(String(parts[0]).lowercased())
    }

    // Cloud boot requires a small, explicit set of top-level assets.
    // The old local-package allowlist remains unchanged.
    func allowsResource(_ relative: String) -> Bool {
        if Self.isAllowedResource(relative) { return true }
        return cloudMode && ["Client.swf", "version.swf", "base.version", "core.version", "crossdomain.xml"].contains(relative)
    }

    /// A downloaded update generation is read only after an atomic activation.
    func activeOverlayRoot(for relative: String) -> URL? {
        guard let active = activatedOverlay, active.files.contains(relative) else { return nil }
        let file = active.root.appendingPathComponent(relative)
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return active.root
    }

    /// A verified manifest may declare the ORIGINAL base file correct. In that
    /// case an older mobile patch must not override it.
    func preferVerifiedBaseline(for relative: String) -> Bool {
        guard let current = activatedOverlay else { return false }
        return current.verifiedFiles.contains(relative) && !current.files.contains(relative)
    }

    func cachedFile(_ relative: String) -> URL? {
        guard allowsResource(relative) else { return nil }
        let file = lazyCacheRoot.appendingPathComponent(relative)
        guard file.standardizedFileURL.path.hasPrefix(lazyCacheRoot.standardizedFileURL.path + "/"),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return file
    }

    func fetch(_ relative: String, completion: @escaping (Result<URL, Error>) -> Void) {
        guard allowsResource(relative) else { completion(.failure(DownloadFailure.invalidPath)); return }
        if let cached = cachedFile(relative) { completion(.success(cached)); return }
        lock.lock()
        if pending[relative] != nil {
            pending[relative]?.append(completion)
            lock.unlock()
            return
        }
        pending[relative] = [completion]
        lock.unlock()

        // URL.appendingPathComponent encodes each segment; the path has already
        // been checked so the remote host cannot be changed by an asset request.
        var remote = endpoint
        for segment in relative.split(separator: "/") {
            remote.appendPathComponent(String(segment), isDirectory: false)
        }
        var request = URLRequest(url: remote)
        request.httpMethod = "GET"
        request.setValue("application/octet-stream, */*", forHTTPHeaderField: "Accept")
        session.downloadTask(with: request) { [weak self] temporary, response, error in
            guard let self else { return }
            let result: Result<URL, Error>
            do {
                if let error { throw error }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url?.host?.lowercased() == self.endpoint.host?.lowercased() else {
                    throw DownloadFailure.invalidResponse
                }
                guard http.expectedContentLength < 0 || http.expectedContentLength <= Self.maxAssetBytes else {
                    throw DownloadFailure.tooLarge
                }
                guard let temporary else { throw DownloadFailure.invalidResponse }
                let attrs = try FileManager.default.attributesOfItem(atPath: temporary.path)
                let n = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                guard n > 0 else { throw DownloadFailure.invalidAsset }
                guard n <= Self.maxAssetBytes else { throw DownloadFailure.tooLarge }
                if relative.lowercased().hasSuffix(".swf") {
                    let handle = try FileHandle(forReadingFrom: temporary)
                    let sample = try handle.read(upToCount: 6) ?? Data()
                    try? handle.close()
                    let signature = String(data: Data(sample.prefix(3)), encoding: .ascii) ?? ""
                    let bytes = Array(sample)
                    // version.swf is sometimes a PVM container, not a SWF movie.
                    let validPVM = self.cloudMode && relative == "version.swf" && bytes.count == 6
                        && Int(bytes[4]) * 256 + Int(bytes[5]) <= 2048
                        && Int64(6 + (Int(bytes[4]) * 256 + Int(bytes[5])) * 24) <= n
                        && !["<ht", "<!D", "<?x", "<HT"].contains(signature)
                    guard ["CWS", "FWS", "ZWS"].contains(signature) || validPVM else {
                        throw DownloadFailure.invalidAsset
                    }
                }
                let final = self.lazyCacheRoot.appendingPathComponent(relative)
                try FileManager.default.createDirectory(at: final.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                // Keep the baseline untouched. An atomic, same-volume rename
                // ensures Flash never receives a half-downloaded resource.
                let staging = final.appendingPathExtension("part-\(UUID().uuidString)")
                try FileManager.default.moveItem(at: temporary, to: staging)
                if !FileManager.default.fileExists(atPath: final.path) {
                    try FileManager.default.moveItem(at: staging, to: final)
                } else {
                    try? FileManager.default.removeItem(at: staging)
                }
                result = .success(final)
            } catch { result = .failure(error) }
            self.lock.lock()
            let callbacks = self.pending.removeValue(forKey: relative) ?? []
            self.lock.unlock()
            for callback in callbacks { callback(result) }
        }.resume()
    }
}
