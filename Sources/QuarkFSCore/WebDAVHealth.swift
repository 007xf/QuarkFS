import Foundation
import Darwin

public enum WebDAVHealth: Equatable, Sendable {
    case ready
    case waiting
    case failed(String)

    public static func isPortAvailable(_ port: Int) -> Bool {
        guard (1024...65535).contains(port) else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    public static func check(
        url: URL = URL(string: "http://127.0.0.1:8686/")!,
        session: URLSession,
        authorization: String? = nil
    ) async -> WebDAVHealth {
        guard url.scheme == "http", url.host == "127.0.0.1",
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            return .failed("本机目录检查只支持本机回环地址")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        request.httpMethod = "PROPFIND"
        // Keep the directory-list probe: a depth-zero check can succeed on a
        // cached root even when the backend cannot list it. Do not ask for size,
        // timestamps, display names, etags, etc. for every entry on startup.
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"<D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/></D:prop></D:propfind>"#.utf8)
        if let authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await session.data(for: request, delegate: NoProbeRedirects.shared)
            guard let http = response as? HTTPURLResponse else { return .waiting }
            return evaluate(status: http.statusCode, data: data, requested: url)
        } catch { return .waiting }
    }

    public static func evaluate(status: Int, data: Data,
                                requested url: URL = URL(string: "http://127.0.0.1:8686/")!) -> WebDAVHealth {
        if status == 207 {
            let parser = XMLParser(data: data)
            let properties = WebDAVPropertiesParser(requested: url)
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            parser.delegate = properties
            if parser.parse(), properties.ready { return .ready }
        }
        if status == 429 {
            return .failed("目录请求被限流（HTTP 429），请稍后重试")
        }
        if [502, 503, 504].contains(status) {
            return .failed("本机连接已响应，但目录服务暂不可用（HTTP \(status)），请稍后重试")
        }
        if status == 401 || status == 403 {
            return .failed("本机连接无权读取目录，请检查登录状态或端口是否被占用")
        }
        return .failed("本机目录检查失败（HTTP \(status)），请检查登录状态或连接端口")
    }
}

private final class NoProbeRedirects: NSObject, URLSessionTaskDelegate {
    static let shared = NoProbeRedirects()
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// A child can be readable even when the requested root failed. Only a single
/// matching response with resourcetype=collection and HTTP 200 in the *same*
/// DAV propstat is a successful probe; require the complete XML document.
private final class WebDAVPropertiesParser: NSObject, XMLParserDelegate {
    private let url: URL
    private let expectedPath: String
    // The recognized DAV paths form a tiny tree with a single parent per node.
    // Skip unknown subtrees without allocating a path or comparing six arrays at
    // every XML callback. XMLParser still validates the entire response; never
    // stop early after finding a readable root.
    private enum Node {
        case document, multistatus, response, href, propstat, status, prop, resourceType, collection

        var parent: Node {
            switch self {
            case .document, .multistatus: return .document
            case .response: return .multistatus
            case .href, .propstat: return .response
            case .status, .prop: return .propstat
            case .resourceType: return .prop
            case .collection: return .resourceType
            }
        }
    }

    private var node = Node.document
    private var ignoredDepth = 0
    private var requestedHref = false
    private var href = "", status = ""
    private var hrefCount = 0, statusCount = 0, matches = 0
    private var collection = false, success = false, validRoot = false
    var ready: Bool { matches == 1 && validRoot }

    init(requested: URL) {
        url = requested
        expectedPath = requested.path(percentEncoded: true).isEmpty ? "/" : requested.path(percentEncoded: true)
    }

    private func matchesRequest(_ value: String) -> Bool {
        let candidate = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate == expectedPath { return true }
        // A conforming server can emit an absolute URI instead of an absolute path.
        guard !candidate.hasPrefix("/"), let remote = URLComponents(string: candidate),
              remote.scheme?.lowercased() == url.scheme?.lowercased(), remote.host?.lowercased() == url.host?.lowercased(),
              remote.user == nil, remote.password == nil, (remote.port ?? 80) == (url.port ?? 80),
              remote.query == nil, remote.fragment == nil else { return false }
        return (remote.percentEncodedPath.isEmpty ? "/" : remote.percentEncodedPath) == expectedPath
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        if ignoredDepth > 0 { ignoredDepth += 1; return }
        guard namespaceURI == "DAV:" else { ignoredDepth = 1; return }
        switch (node, elementName) {
        case (.document, "multistatus"): node = .multistatus
        case (.multistatus, "response"):
            node = .response; hrefCount = 0; href = ""; requestedHref = false; success = false
        case (.response, "href"):
            node = .href; hrefCount += 1; href = ""
        case (.response, "propstat") where hrefCount == 0 || (hrefCount == 1 && requestedHref):
            // Servers may put the href last; only skip properties when it is
            // already certain this response cannot be the uniquely requested root.
            node = .propstat; statusCount = 0; status = ""; collection = false
        case (.propstat, "status"): node = .status; statusCount += 1; status = ""
        case (.propstat, "prop"): node = .prop
        case (.prop, "resourcetype"): node = .resourceType
        case (.resourceType, "collection"): node = .collection; collection = true
        default: ignoredDepth = 1
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard ignoredDepth == 0 else { return }
        switch node {
        case .href: href += string
        case .status: status += string
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if ignoredDepth > 0 { ignoredDepth -= 1; return }
        switch node {
        case .href: requestedHref = hrefCount == 1 && matchesRequest(href)
        case .propstat where collection && statusCount == 1:
            let parts = status.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2 && parts[0].hasPrefix("HTTP/") && parts[1] == "200" { success = true }
        case .response where hrefCount == 1 && requestedHref:
            matches += 1; validRoot = success
        default: break
        }
        node = node.parent
    }
}
