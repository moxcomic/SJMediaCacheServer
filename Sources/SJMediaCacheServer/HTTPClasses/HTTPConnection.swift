//
//  HTTPConnection.swift
//  CocoaHTTPServer
//
//  Swift 6.3 移植: 由 KTVCocoaHTTPServer 的 HTTPConnection.h/.m 转换而来。
//  GCDAsyncSocket 的委托对象, 处理单个 HTTP 连接: 解析请求头、Range 请求、
//  分块传输, 并支持异步响应。忠实保留原 connectionQueue 队列时序与 socket tag 协议。
//

import Foundation
import CocoaAsyncSocket

// MARK: - 通知名

/// 连接死亡通知名。对应 `#define HTTPConnectionDidDieNotification @"HTTPConnectionDidDie"`。
let HTTPConnectionDidDieNotification = "HTTPConnectionDidDie"

// MARK: - 各类内部常量 (与原 ObjC 宏一一对应)

// 读取响应数据的分块大小(从磁盘一次读入 RAM 的量)
#if os(iOS)
private let READ_CHUNKSIZE: UInt = (1024 * 256)
private let POST_CHUNKSIZE: UInt = (1024 * 256)
#else
private let READ_CHUNKSIZE: UInt = (1024 * 512)
private let POST_CHUNKSIZE: UInt = (1024 * 512)
#endif

// 各阶段超时(秒)
private let TIMEOUT_READ_FIRST_HEADER_LINE: TimeInterval = 30
private let TIMEOUT_READ_SUBSEQUENT_HEADER_LINE: TimeInterval = 30
private let TIMEOUT_READ_BODY: TimeInterval = -1
private let TIMEOUT_WRITE_HEAD: TimeInterval = 30
private let TIMEOUT_WRITE_BODY: TimeInterval = -1
private let TIMEOUT_WRITE_ERROR: TimeInterval = 30
private let TIMEOUT_NONCE: TimeInterval = 300

// 限制
private let MAX_HEADER_LINE_LENGTH: UInt = 8190
private let MAX_HEADER_LINES: UInt = 100
private let MAX_CHUNK_LINE_LENGTH: UInt = 200

// 区分当前 socket 读写操作的 tag
private let HTTP_REQUEST_HEADER: Int = 10
private let HTTP_REQUEST_BODY: Int = 11
private let HTTP_REQUEST_CHUNK_SIZE: Int = 12
private let HTTP_REQUEST_CHUNK_DATA: Int = 13
private let HTTP_REQUEST_CHUNK_TRAILER: Int = 14
private let HTTP_REQUEST_CHUNK_FOOTER: Int = 15
private let HTTP_PARTIAL_RESPONSE: Int = 20
private let HTTP_PARTIAL_RESPONSE_HEADER: Int = 21
private let HTTP_PARTIAL_RESPONSE_BODY: Int = 22
private let HTTP_CHUNKED_RESPONSE_HEADER: Int = 30
private let HTTP_CHUNKED_RESPONSE_BODY: Int = 31
private let HTTP_CHUNKED_RESPONSE_FOOTER: Int = 32
private let HTTP_PARTIAL_RANGE_RESPONSE_BODY: Int = 40
private let HTTP_PARTIAL_RANGES_RESPONSE_BODY: Int = 50
private let HTTP_RESPONSE: Int = 90
private let HTTP_FINAL_RESPONSE: Int = 91

// MARK: - HTTPConfig

/// HTTPConfig: 传给每个连接的配置对象。对应原 HTTPConfig 类。
///
/// 并发说明: 创建后只读, 持有 server 的弱(unowned/unsafe)引用。
final class HTTPConfig: NSObject, @unchecked Sendable {
    /// 所属服务器(unowned unsafe, 与原 __unsafe_unretained 等价)。
    unowned(unsafe) let server: HTTPServer
    /// 文档根目录。
    let documentRoot: String?
    /// 连接处理队列。
    let queue: DispatchQueue?

    /// 对应 `- (id)initWithServer:documentRoot:`。
    init(server: HTTPServer, documentRoot: String?) {
        self.server = server
        self.documentRoot = documentRoot
        self.queue = nil
        super.init()
    }

    /// 对应 `- (id)initWithServer:documentRoot:queue:`。
    /// 与原 ObjC 一致: 标准化路径并确保以 "/" 结尾。
    init(server: HTTPServer, documentRoot: String?, queue: DispatchQueue?) {
        self.server = server
        if var root = documentRoot {
            root = (root as NSString).standardizingPath
            if root.hasSuffix("/") {
                root = root + "/"
            }
            self.documentRoot = root
        } else {
            self.documentRoot = nil
        }
        self.queue = queue
        super.init()
    }
}

// MARK: - HTTPConnection

/// HTTPConnection: 处理单个 HTTP 连接。GCDAsyncSocket 的委托对象。
///
/// 并发说明: 所有委托回调与内部状态访问均在 connectionQueue 串行队列上,
/// 忠实保留原 ObjC 队列语义。可被子类覆盖以提供自定义响应。
class HTTPConnection: NSObject, @unchecked Sendable {

    // 连接处理队列
    private(set) var connectionQueue: DispatchQueue
    // 底层 socket(可能在 dealloc/WebSocket 接管时置空)
    private var asyncSocket: GCDAsyncSocket?
    // 配置
    private let config: HTTPConfig

    private var started = false

    // 当前正在解析的请求
    private var request: HTTPMessage?
    private var numHeaderLines: UInt = 0

    private var sentResponseHeaders = false

    // 摘要认证相关
    private var nonce: String?
    private var lastNC: Int = 0

    // 当前响应对象
    private var httpResponse: HTTPResponse?

    // Range 请求相关。原 ObjC 用 NSValue 包装 DDRange, 这里直接用 DDRange 数组, 行为等价。
    private var ranges: [DDRange]?
    private var ranges_headers: [Data]?
    private var ranges_boundry: String?
    private var rangeIndex: Int = 0

    // 请求体长度跟踪
    private var requestContentLength: UInt64 = 0
    private var requestContentLengthReceived: UInt64 = 0
    private var requestChunkSize: UInt64 = 0
    private var requestChunkSizeReceived: UInt64 = 0

    // asyncSocket 写队列中未发送响应体的各段大小
    private var responseDataSizes: [UInt] = []

    // MARK: - Nonce 类静态状态

    nonisolated(unsafe) private static var recentNonceQueue: DispatchQueue = DispatchQueue(label: "HTTPConnection-Nonce")
    nonisolated(unsafe) private static var recentNonces: [String] = []
    private static let nonceInitOnce: Void = {
        // 与原 +initialize 中的 dispatch_once 等价(静态属性惰性初始化即一次性)。
        return ()
    }()

    // MARK: - Init / Deinit

    /// 唯一构造器。接管给定 socket 并成为其委托。
    /// 对应 `- (id)initWithAsyncSocket:configuration:`。
    required init(asyncSocket newSocket: GCDAsyncSocket, configuration aConfig: HTTPConfig) {
        _ = HTTPConnection.nonceInitOnce

        if let q = aConfig.queue {
            connectionQueue = q
        } else {
            connectionQueue = DispatchQueue(label: "HTTPConnection")
        }

        asyncSocket = newSocket
        config = aConfig
        lastNC = 0
        request = HTTPMessage() // 空请求
        numHeaderLines = 0
        responseDataSizes = []

        super.init()

        HTTPLogTrace()
        // 接管 socket 所有权: 设为委托并指定连接队列。
        newSocket.setDelegate(self, delegateQueue: connectionQueue)
    }

    /// 标准析构。对应 `- (void)dealloc`。
    deinit {
        HTTPLogTrace()
        asyncSocket?.setDelegate(nil, delegateQueue: nil)
        asyncSocket?.disconnect()
        if let resp = httpResponse, resp.responds(to: #selector(HTTPResponse.connectionDidClose)) {
            resp.connectionDidClose?()
        }
    }

    // MARK: - Nonce

    /// 生成认证 nonce。对应 `+ (NSString *)generateNonce`。
    class func generateNonce() -> String {
        let theUUID = CFUUIDCreate(nil)
        let newNonce = CFUUIDCreateString(nil, theUUID) as String

        // HTTP 是无状态协议, 为支持 QuickTime 等客户端, nonce 在近期内对其它连接也应有效。
        recentNonceQueue.async {
            autoreleasepool {
                recentNonces.append(newNonce)
            }
        }
        let delayInSeconds = TIMEOUT_NONCE
        let popTime = DispatchTime.now() + delayInSeconds
        recentNonceQueue.asyncAfter(deadline: popTime) {
            autoreleasepool {
                if let idx = recentNonces.firstIndex(of: newNonce) {
                    recentNonces.remove(at: idx)
                }
            }
        }
        return newNonce
    }

    /// 判断 nonce 是否在近期生成列表中。对应 `+ (BOOL)hasRecentNonce:`。
    class func hasRecentNonce(_ recentNonce: String) -> Bool {
        var result = false
        recentNonceQueue.sync {
            autoreleasepool {
                result = recentNonces.contains(recentNonce)
            }
        }
        return result
    }

    // MARK: - Method Support

    /// 是否支持给定方法+路径。对应 `- (BOOL)supportsMethod:atPath:`。
    func supportsMethod(_ method: String, atPath path: String?) -> Bool {
        HTTPLogTrace()
        if method == "GET" { return true }
        if method == "HEAD" { return true }
        return false
    }

    /// 给定方法是否期望请求体(POST/PUT)。对应 `- (BOOL)expectsRequestBodyFromMethod:atPath:`。
    func expectsRequestBodyFromMethod(_ method: String, atPath path: String?) -> Bool {
        HTTPLogTrace()
        if method == "POST" { return true }
        if method == "PUT" { return true }
        return false
    }

    // MARK: - HTTPS

    /// 是否为安全(HTTPS)服务器。对应 `- (BOOL)isSecureServer`。
    func isSecureServer() -> Bool {
        HTTPLogTrace()
        return false
    }

    /// SSL 身份与证书数组。对应 `- (NSArray *)sslIdentityAndCertificates`。
    func sslIdentityAndCertificates() -> [Any]? {
        HTTPLogTrace()
        return nil
    }

    // MARK: - Password Protection

    /// 资源是否需要密码保护。对应 `- (BOOL)isPasswordProtected:`。
    func isPasswordProtected(_ path: String?) -> Bool {
        HTTPLogTrace()
        return false
    }

    /// 是否使用摘要认证。对应 `- (BOOL)useDigestAccessAuthentication`。
    func useDigestAccessAuthentication() -> Bool {
        HTTPLogTrace()
        return true
    }

    /// 认证 realm。对应 `- (NSString *)realm`。
    func realm() -> String {
        HTTPLogTrace()
        return "defaultRealm@host.com"
    }

    /// 指定用户的密码。对应 `- (NSString *)passwordForUser:`。
    func passwordForUser(_ username: String?) -> String? {
        HTTPLogTrace()
        return nil
    }

    /// 用户是否已正确认证。对应 `- (BOOL)isAuthenticated`。
    func isAuthenticated() -> Bool {
        HTTPLogTrace()
        guard let request = request else { return false }
        let auth = HTTPAuthenticationRequest(request: request)

        if useDigestAccessAuthentication() {
            // 摘要认证 (RFC 2617)
            if !auth.isDigest() { return false }
            guard let username = auth.username() else { return false }
            guard let password = passwordForUser(username) else { return false }

            let url = request.url()?.relativeString
            if url != auth.uri() { return false }

            // 客户端提供的 nonce 通常与本地缓存的 nonce 相同。
            if nonce != auth.nonce() {
                if let authNonce = auth.nonce(), HTTPConnection.hasRecentNonce(authNonce) {
                    nonce = authNonce
                    lastNC = 0
                } else {
                    return false
                }
            }

            let authNC = strtol((auth.nc() ?? ""), nil, 16)
            if authNC <= lastNC { return false }
            lastNC = authNC

            let HA1str = "\(auth.username() ?? ""):\(auth.realm() ?? ""):\(password)"
            let HA2str = "\(request.method() ?? ""):\(auth.uri() ?? "")"

            let HA1 = (HA1str.data(using: .utf8)?.md5Digest())?.hexStringValue() ?? ""
            let HA2 = (HA2str.data(using: .utf8)?.md5Digest())?.hexStringValue() ?? ""

            let responseStr = "\(HA1):\(auth.nonce() ?? ""):\(auth.nc() ?? ""):\(auth.cnonce() ?? ""):\(auth.qop() ?? ""):\(HA2)"
            let response = (responseStr.data(using: .utf8)?.md5Digest())?.hexStringValue() ?? ""

            return response == auth.response()
        } else {
            // 基础认证
            if !auth.isBasic() { return false }
            guard let base64Credentials = auth.base64Credentials(),
                  let temp = base64Credentials.data(using: .utf8)?.base64Decoded(),
                  let credentials = String(data: temp, encoding: .utf8) else {
                return false
            }
            // 形如 "username:password"
            guard let colonRange = credentials.range(of: ":") else {
                return false
            }
            let credUsername = String(credentials[credentials.startIndex..<colonRange.lowerBound])
            let credPassword = String(credentials[colonRange.upperBound...])

            guard let password = passwordForUser(credUsername) else { return false }
            return password == credPassword
        }
    }

    /// 向响应添加摘要认证挑战。对应 `- (void)addDigestAuthChallenge:`。
    private func addDigestAuthChallenge(_ response: HTTPMessage) {
        HTTPLogTrace()
        let authInfo = "Digest realm=\"\(realm())\", qop=\"auth\", nonce=\"\(HTTPConnection.generateNonce())\""
        response.setHeaderField("WWW-Authenticate", value: authInfo)
    }

    /// 向响应添加基础认证挑战。对应 `- (void)addBasicAuthChallenge:`。
    private func addBasicAuthChallenge(_ response: HTTPMessage) {
        HTTPLogTrace()
        let authInfo = "Basic realm=\"\(realm())\""
        response.setHeaderField("WWW-Authenticate", value: authInfo)
    }

    // MARK: - Core

    /// 连接完全初始化后的起点(由 HTTPServer 调用)。对应 `- (void)start`。
    func start() {
        connectionQueue.async {
            autoreleasepool {
                if !self.started {
                    self.started = true
                    self.startConnection()
                }
            }
        }
    }

    /// 被 HTTPServer 要求停止时调用。对应 `- (void)stop`。
    func stop() {
        connectionQueue.async {
            autoreleasepool {
                // 断开 socket; 其余由 socketDidDisconnect 处理。
                self.asyncSocket?.disconnect()
            }
        }
    }

    /// 连接起点(可被子类覆盖)。对应 `- (void)startConnection`。
    func startConnection() {
        HTTPLogTrace()
        if isSecureServer() {
            // 配置为 HTTPS 服务器: 通信前先用 SSL/TLS 加固连接。
            let certificates = sslIdentityAndCertificates()
            if let certs = certificates, certs.count > 0 {
                var settings: [String: NSObject] = [:]
                settings[kCFStreamSSLIsServer as String] = NSNumber(value: true)
                settings[kCFStreamSSLCertificates as String] = certs as NSArray
                settings[kCFStreamSSLLevel as String] = kCFStreamSocketSecurityLevelNegotiatedSSL as NSString
                asyncSocket?.startTLS(settings)
            }
        }
        startReadingRequest()
    }

    /// 开始读取 HTTP 请求。对应 `- (void)startReadingRequest`。
    private func startReadingRequest() {
        HTTPLogTrace()
        asyncSocket?.readData(to: GCDAsyncSocket.crlfData(),
                              withTimeout: TIMEOUT_READ_FIRST_HEADER_LINE,
                              maxLength: MAX_HEADER_LINE_LENGTH,
                              tag: HTTP_REQUEST_HEADER)
    }

    /// 解析 query 字符串为字典。对应 `- (NSDictionary *)parseParams:`。
    func parseParams(_ query: String) -> [String: Any] {
        let components = query.components(separatedBy: "&")
        var result: [String: Any] = [:]
        for component in components {
            if component.count > 0 {
                if let range = component.range(of: "=") {
                    let escapedKey = String(component[component.startIndex..<range.lowerBound])
                    let escapedValue = String(component[range.upperBound...])
                    if escapedKey.count > 0 {
                        let k = CFURLCreateStringByReplacingPercentEscapes(nil, escapedKey as CFString, "" as CFString) as String?
                        let v = CFURLCreateStringByReplacingPercentEscapes(nil, escapedValue as CFString, "" as CFString) as String?
                        if let key = k {
                            if let value = v {
                                result[key] = value
                            } else {
                                result[key] = NSNull()
                            }
                        }
                    }
                }
            }
        }
        return result
    }

    /// 解析请求 URI 中的 query 参数。对应 `- (NSDictionary *)parseGetParams`。
    func parseGetParams() -> [String: Any]? {
        guard let request = request, request.isHeaderComplete() else { return nil }
        var result: [String: Any]?
        if let url = request.url(), let query = url.query {
            result = parseParams(query)
        }
        return result
    }

    /// 解析 Range 请求头为一组有序不重叠区间; 成功更新 ranges/rangeIndex 并返回 true。
    /// 对应 `- (BOOL)parseRangeRequest:withContentLength:`。
    private func parseRangeRequest(_ rangeHeader: String, withContentLength contentLength: UInt64) -> Bool {
        HTTPLogTrace()

        guard let eqsignRange = rangeHeader.range(of: "=") else { return false }

        var rangeType = String(rangeHeader[rangeHeader.startIndex..<eqsignRange.lowerBound])
        var rangeValue = String(rangeHeader[eqsignRange.upperBound...])

        rangeType = rangeType.trimmingCharacters(in: .whitespaces)
        rangeValue = rangeValue.trimmingCharacters(in: .whitespaces)

        if rangeType.caseInsensitiveCompare("bytes") != .orderedSame { return false }

        let rangeComponents = rangeValue.components(separatedBy: ",")
        if rangeComponents.count == 0 { return false }

        var newRanges: [DDRange] = []
        newRanges.reserveCapacity(rangeComponents.count)
        rangeIndex = 0

        for rangeComponent in rangeComponents {
            if let dashRange = rangeComponent.range(of: "-") {
                let r1str = String(rangeComponent[rangeComponent.startIndex..<dashRange.lowerBound])
                let r2str = String(rangeComponent[dashRange.upperBound...])

                var r1: UInt64 = 0
                var r2: UInt64 = 0
                let hasR1 = NSNumber.parseString(r1str, intoUInt64: &r1)
                let hasR2 = NSNumber.parseString(r2str, intoUInt64: &r2)

                if !hasR1 {
                    // "-[#]" 范围: r2 是末尾字节数
                    if !hasR2 { return false }
                    if r2 > contentLength { return false }
                    let startIndex = contentLength - r2
                    newRanges.append(DDMakeRange(startIndex, r2))
                } else if !hasR2 {
                    // "[#]-" 范围: 从 r1 到末尾
                    if r1 >= contentLength { return false }
                    newRanges.append(DDMakeRange(r1, contentLength - r1))
                } else {
                    // 普通 "[#]-[#]" 范围(闭区间)
                    if r1 > r2 { return false }
                    if r2 >= contentLength { return false }
                    newRanges.append(DDMakeRange(r1, r2 - r1 + 1))
                }
            } else {
                // 单个字节号
                var byteIndex: UInt64 = 0
                if !NSNumber.parseString(rangeComponent, intoUInt64: &byteIndex) { return false }
                if byteIndex >= contentLength { return false }
                newRanges.append(DDMakeRange(byteIndex, 1))
            }
        }

        if newRanges.count == 0 { return false }

        // 确保各区间互不重叠
        if newRanges.count >= 1 {
            var i = 0
            while i < newRanges.count - 1 {
                let range1 = newRanges[i]
                var j = i + 1
                while j < newRanges.count {
                    let range2 = newRanges[j]
                    let iRange = DDIntersectionRange(range1, range2)
                    if iRange.length != 0 {
                        return false
                    }
                    j += 1
                }
                i += 1
            }
        }

        // 排序(按 location 升序, 与原 ddrangeCompare 等价)
        newRanges.sort { (a, b) -> Bool in
            if a.location < b.location { return true }
            if a.location > b.location { return false }
            return a.length < b.length
        }

        ranges = newRanges
        return true
    }

    /// 请求 URI。对应 `- (NSString *)requestURI`。
    func requestURI() -> String? {
        guard let request = request else { return nil }
        return request.url()?.relativeString
    }

    /// 接收到完整 HTTP 请求后调用。对应 `- (void)replyToHTTPRequest`。
    func replyToHTTPRequest() {
        HTTPLogTrace()
        guard let request = request else { return }

        // 仅支持 HTTP 1.0 / 1.1
        let version = request.version()
        if version != HTTPVersion1_1 && version != HTTPVersion1_0 {
            handleVersionNotSupported(version)
            return
        }

        let uri = requestURI()

        // 检查 WebSocket 请求
        if WebSocket.isWebSocketRequest(request) {
            HTTPLogVerbose("isWebSocket")
            let ws = webSocketForURI(uri)
            if ws == nil {
                handleResourceNotFound()
            } else if let ws = ws {
                ws.start()
                config.server.addWebSocket(ws)

                // WebSocket 现应成为底层 socket 的委托。若其忘记设置则优雅处理。
                if let sock = asyncSocket, sock.delegate as? HTTPConnection === self {
                    HTTPLogWarn("WebSocket forgot to set itself as socket delegate")
                    sock.disconnect()
                } else {
                    // WebSocket 正在使用该 socket, 确保 dealloc 时不断开。
                    asyncSocket = nil
                    die()
                    // 注意: 此处的 die 在极少数情况下会被调用两次(见原注释)。
                }
            }
            return
        }

        // 认证检查(如需)
        if isPasswordProtected(uri) && !isAuthenticated() {
            handleAuthenticationFailed()
            return
        }

        // 提取方法
        let method = request.method() ?? ""

        // 响应 GET / HEAD
        httpResponse = httpResponseForMethod(method, uri: uri)
        if httpResponse == nil {
            handleResourceNotFound()
            return
        }
        sendResponseHeadersAndBody()
    }

    /// 准备单区间 206 响应。对应 `- (HTTPMessage *)newUniRangeResponse:`。
    private func newUniRangeResponse(_ contentLength: UInt64) -> HTTPMessage {
        HTTPLogTrace()
        let response = HTTPMessage(statusCode: 206, description: nil, version: HTTPVersion1_1)
        let range = ranges![0]
        let contentLengthStr = "\(range.length)"
        response.setHeaderField("Content-Length", value: contentLengthStr)
        let rangeStr = "\(range.location)-\(DDMaxRange(range) - 1)"
        let contentRangeStr = "bytes \(rangeStr)/\(contentLength)"
        response.setHeaderField("Content-Range", value: contentRangeStr)
        return response
    }

    /// 准备多区间 206 响应(multipart/byteranges)。对应 `- (HTTPMessage *)newMultiRangeResponse:`。
    private func newMultiRangeResponse(_ contentLength: UInt64) -> HTTPMessage {
        HTTPLogTrace()
        let response = HTTPMessage(statusCode: 206, description: nil, version: HTTPVersion1_1)

        var headers: [Data] = []
        let theUUID = CFUUIDCreate(nil)
        let boundry = CFUUIDCreateString(nil, theUUID) as String
        ranges_boundry = boundry

        let startingBoundryStr = "\r\n--\(boundry)\r\n"
        let endingBoundryStr = "\r\n--\(boundry)--\r\n"

        var actualContentLength: UInt64 = 0
        let theRanges = ranges ?? []
        for range in theRanges {
            let rangeStr = "\(range.location)-\(DDMaxRange(range) - 1)"
            let contentRangeVal = "bytes \(rangeStr)/\(contentLength)"
            let contentRangeStr = "Content-Range: \(contentRangeVal)\r\n\r\n"
            let fullHeader = startingBoundryStr + contentRangeStr
            let fullHeaderData = fullHeader.data(using: .utf8) ?? Data()
            headers.append(fullHeaderData)
            actualContentLength += UInt64(fullHeaderData.count)
            actualContentLength += range.length
        }

        let endingBoundryData = endingBoundryStr.data(using: .utf8) ?? Data()
        actualContentLength += UInt64(endingBoundryData.count)
        ranges_headers = headers

        let contentLengthStr = "\(actualContentLength)"
        response.setHeaderField("Content-Length", value: contentLengthStr)
        let contentTypeStr = "multipart/byteranges; boundary=\(boundry)"
        response.setHeaderField("Content-Type", value: contentTypeStr)
        return response
    }

    /// 分块传输的尺寸行(十六进制长度 + CRLF)。对应 `- (NSData *)chunkedTransferSizeLineForLength:`。
    private func chunkedTransferSizeLine(forLength length: UInt) -> Data {
        return String(format: "%lx\r\n", length).data(using: .utf8) ?? Data()
    }

    /// 分块传输结束标记。对应 `- (NSData *)chunkedTransferFooter`。
    private func chunkedTransferFooter() -> Data {
        return "\r\n0\r\n\r\n".data(using: .utf8) ?? Data()
    }

    /// 发送响应头与响应体。对应 `- (void)sendResponseHeadersAndBody`。
    private func sendResponseHeadersAndBody() {
        guard let httpResponse = httpResponse, let request = request else { return }

        if httpResponse.responds(to: #selector(HTTPResponse.delayResponseHeaders)) {
            if httpResponse.delayResponseHeaders?() == true {
                return
            }
        }

        var isChunked = false
        if httpResponse.responds(to: #selector(HTTPResponse.isChunked)) {
            isChunked = httpResponse.isChunked?() ?? false
        }

        var contentLength: UInt64 = 0
        if !isChunked {
            contentLength = httpResponse.contentLength()
        }

        // 检查 Range 请求
        let rangeHeader = request.headerField("Range")
        var isRangeRequest = false
        if !isChunked, let rangeHeader = rangeHeader {
            if parseRangeRequest(rangeHeader, withContentLength: contentLength) {
                isRangeRequest = true
            }
        }

        let response: HTTPMessage
        if !isRangeRequest {
            var status = 200
            if httpResponse.responds(to: #selector(HTTPResponse.status)) {
                status = httpResponse.status?() ?? 200
            }
            response = HTTPMessage(statusCode: status, description: nil, version: HTTPVersion1_1)
            if isChunked {
                response.setHeaderField("Transfer-Encoding", value: "chunked")
            } else {
                response.setHeaderField("Content-Length", value: "\(contentLength)")
            }
        } else {
            if (ranges?.count ?? 0) == 1 {
                response = newUniRangeResponse(contentLength)
            } else {
                response = newMultiRangeResponse(contentLength)
            }
        }

        let isZeroLengthResponse = !isChunked && (contentLength == 0)

        // HEAD 不发送实体; GET 需要发送实体
        if request.method() == "HEAD" || isZeroLengthResponse {
            let responseData = preprocessResponse(response)
            asyncSocket?.write(responseData, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_RESPONSE)
            sentResponseHeaders = true
        } else {
            // 写头部
            let responseData = preprocessResponse(response)
            asyncSocket?.write(responseData, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_PARTIAL_RESPONSE_HEADER)
            sentResponseHeaders = true

            // 发送响应体
            if !isRangeRequest {
                // 常规请求
                if let data = httpResponse.readData(ofLength: READ_CHUNKSIZE), data.count > 0 {
                    responseDataSizes.append(UInt(data.count))
                    if isChunked {
                        let chunkSize = chunkedTransferSizeLine(forLength: UInt(data.count))
                        asyncSocket?.write(chunkSize, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_CHUNKED_RESPONSE_HEADER)
                        asyncSocket?.write(data, withTimeout: TIMEOUT_WRITE_BODY, tag: HTTP_CHUNKED_RESPONSE_BODY)
                        if httpResponse.isDone() {
                            let footer = chunkedTransferFooter()
                            asyncSocket?.write(footer, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_RESPONSE)
                        } else {
                            let footer = GCDAsyncSocket.crlfData()
                            asyncSocket?.write(footer, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_CHUNKED_RESPONSE_FOOTER)
                        }
                    } else {
                        let tag = httpResponse.isDone() ? HTTP_RESPONSE : HTTP_PARTIAL_RESPONSE_BODY
                        asyncSocket?.write(data, withTimeout: TIMEOUT_WRITE_BODY, tag: tag)
                    }
                }
            } else {
                // 客户端指定了 Range
                if (ranges?.count ?? 0) == 1 {
                    // 单区间
                    let range = ranges![0]
                    httpResponse.setOffset(range.location)
                    let bytesToRead = range.length < UInt64(READ_CHUNKSIZE) ? UInt(range.length) : READ_CHUNKSIZE
                    if let data = httpResponse.readData(ofLength: bytesToRead), data.count > 0 {
                        responseDataSizes.append(UInt(data.count))
                        let tag = UInt64(data.count) == range.length ? HTTP_RESPONSE : HTTP_PARTIAL_RANGE_RESPONSE_BODY
                        asyncSocket?.write(data, withTimeout: TIMEOUT_WRITE_BODY, tag: tag)
                    }
                } else {
                    // 多区间(multipart/byteranges)
                    // 写区间头
                    let rangeHeaderData = ranges_headers![0]
                    asyncSocket?.write(rangeHeaderData, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_PARTIAL_RESPONSE_HEADER)
                    // 开始写区间体
                    let range = ranges![0]
                    httpResponse.setOffset(range.location)
                    let bytesToRead = range.length < UInt64(READ_CHUNKSIZE) ? UInt(range.length) : READ_CHUNKSIZE
                    if let data = httpResponse.readData(ofLength: bytesToRead), data.count > 0 {
                        responseDataSizes.append(UInt(data.count))
                        asyncSocket?.write(data, withTimeout: TIMEOUT_WRITE_BODY, tag: HTTP_PARTIAL_RANGES_RESPONSE_BODY)
                    }
                }
            }
        }
    }

    /// asyncSocket 写队列中未发送响应体的字节数。对应 `- (NSUInteger)writeQueueSize`。
    private func writeQueueSize() -> UInt {
        var result: UInt = 0
        for size in responseDataSizes {
            result += size
        }
        return result
    }

    /// 在不超过写队列上限的前提下继续发送(常规响应)。对应 `- (void)continueSendingStandardResponseBody`。
    private func continueSendingStandardResponseBody() {
        HTTPLogTrace()
        guard let httpResponse = httpResponse else { return }

        let queueSize = writeQueueSize()
        if queueSize >= READ_CHUNKSIZE { return }

        let available = READ_CHUNKSIZE - queueSize
        if let data = httpResponse.readData(ofLength: available), data.count > 0 {
            responseDataSizes.append(UInt(data.count))
            var isChunked = false
            if httpResponse.responds(to: #selector(HTTPResponse.isChunked)) {
                isChunked = httpResponse.isChunked?() ?? false
            }
            if isChunked {
                let chunkSize = chunkedTransferSizeLine(forLength: UInt(data.count))
                asyncSocket?.write(chunkSize, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_CHUNKED_RESPONSE_HEADER)
                asyncSocket?.write(data, withTimeout: TIMEOUT_WRITE_BODY, tag: HTTP_CHUNKED_RESPONSE_BODY)
                if httpResponse.isDone() {
                    let footer = chunkedTransferFooter()
                    asyncSocket?.write(footer, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_RESPONSE)
                } else {
                    let footer = GCDAsyncSocket.crlfData()
                    asyncSocket?.write(footer, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_CHUNKED_RESPONSE_FOOTER)
                }
            } else {
                let tag = httpResponse.isDone() ? HTTP_RESPONSE : HTTP_PARTIAL_RESPONSE_BODY
                asyncSocket?.write(data, withTimeout: TIMEOUT_WRITE_BODY, tag: tag)
            }
        }
    }

    /// 继续发送(单区间响应)。对应 `- (void)continueSendingSingleRangeResponseBody`。
    private func continueSendingSingleRangeResponseBody() {
        HTTPLogTrace()
        guard let httpResponse = httpResponse, let ranges = ranges else { return }

        let queueSize = writeQueueSize()
        if queueSize >= READ_CHUNKSIZE { return }

        let range = ranges[0]
        let offset = httpResponse.offset()
        let bytesRead = offset - range.location
        let bytesLeft = range.length - bytesRead

        if bytesLeft > 0 {
            let available = READ_CHUNKSIZE - queueSize
            let bytesToRead = bytesLeft < UInt64(available) ? UInt(bytesLeft) : available
            if let data = httpResponse.readData(ofLength: bytesToRead), data.count > 0 {
                responseDataSizes.append(UInt(data.count))
                let tag = UInt64(data.count) == bytesLeft ? HTTP_RESPONSE : HTTP_PARTIAL_RANGE_RESPONSE_BODY
                asyncSocket?.write(data, withTimeout: TIMEOUT_WRITE_BODY, tag: tag)
            }
        }
    }

    /// 继续发送(多区间响应)。对应 `- (void)continueSendingMultiRangeResponseBody`。
    private func continueSendingMultiRangeResponseBody() {
        HTTPLogTrace()
        guard let httpResponse = httpResponse, let ranges = ranges else { return }

        let queueSize = writeQueueSize()
        if queueSize >= READ_CHUNKSIZE { return }

        var range = ranges[rangeIndex]
        let offset = httpResponse.offset()
        let bytesRead = offset - range.location
        let bytesLeft = range.length - bytesRead

        if bytesLeft > 0 {
            let available = READ_CHUNKSIZE - queueSize
            let bytesToRead = bytesLeft < UInt64(available) ? UInt(bytesLeft) : available
            if let data = httpResponse.readData(ofLength: bytesToRead), data.count > 0 {
                responseDataSizes.append(UInt(data.count))
                asyncSocket?.write(data, withTimeout: TIMEOUT_WRITE_BODY, tag: HTTP_PARTIAL_RANGES_RESPONSE_BODY)
            }
        } else {
            rangeIndex += 1
            if rangeIndex < ranges.count {
                // 写区间头
                if let headers = ranges_headers {
                    let rangeHeader = headers[rangeIndex]
                    asyncSocket?.write(rangeHeader, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_PARTIAL_RESPONSE_HEADER)
                }
                // 开始写区间体
                range = ranges[rangeIndex]
                httpResponse.setOffset(range.location)
                let available = READ_CHUNKSIZE - queueSize
                let bytesToRead = range.length < UInt64(available) ? UInt(range.length) : available
                if let data = httpResponse.readData(ofLength: bytesToRead), data.count > 0 {
                    responseDataSizes.append(UInt(data.count))
                    asyncSocket?.write(data, withTimeout: TIMEOUT_WRITE_BODY, tag: HTTP_PARTIAL_RANGES_RESPONSE_BODY)
                }
            } else {
                // 仍需发送收尾 boundry 标记
                let endingBoundryStr = "\r\n--\(ranges_boundry ?? "")--\r\n"
                let endingBoundryData = endingBoundryStr.data(using: .utf8) ?? Data()
                asyncSocket?.write(endingBoundryData, withTimeout: TIMEOUT_WRITE_HEAD, tag: HTTP_RESPONSE)
            }
        }
    }

    // MARK: - Responses

    /// 可能的索引页文件名。对应 `- (NSArray *)directoryIndexFileNames`。
    func directoryIndexFileNames() -> [String] {
        HTTPLogTrace()
        return ["index.html", "index.htm"]
    }

    /// URI -> 文件系统路径。对应 `- (NSString *)filePathForURI:`。
    func filePathForURI(_ path: String) -> String? {
        return filePathForURI(path, allowDirectory: false)
    }

    /// 将相对 URI 转为完整文件路径。对应 `- (NSString *)filePathForURI:allowDirectory:`。
    func filePathForURI(_ path: String, allowDirectory: Bool) -> String? {
        HTTPLogTrace()

        guard var documentRoot = config.documentRoot else {
            HTTPLogWarn("No configured document root")
            return nil
        }

        let docRoot = URL(fileURLWithPath: documentRoot, isDirectory: true)

        let relativePath = URL(string: path, relativeTo: docRoot)?.relativePath ?? ""

        var fullPath = ((documentRoot as NSString).appendingPathComponent(relativePath) as NSString).standardizingPath
        if relativePath == "/" {
            fullPath = fullPath + "/"
        }

        // 防止越出文档根目录
        if !documentRoot.hasSuffix("/") {
            documentRoot = documentRoot + "/"
        }
        if !fullPath.hasPrefix(documentRoot) {
            HTTPLogWarn("Request for file outside document root")
            return nil
        }

        // 若指向目录则查找索引页
        if !allowDirectory {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDir) && isDir.boolValue {
                let indexFileNames = directoryIndexFileNames()
                for indexFileName in indexFileNames {
                    let indexFilePath = (fullPath as NSString).appendingPathComponent(indexFileName)
                    var isSubDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: indexFilePath, isDirectory: &isSubDir) && !isSubDir.boolValue {
                        return indexFilePath
                    }
                }
                return nil
            }
        }
        return fullPath
    }

    /// 为请求返回响应对象(可被子类覆盖)。对应 `- (NSObject<HTTPResponse> *)httpResponseForMethod:URI:`。
    func httpResponseForMethod(_ method: String, uri path: String?) -> HTTPResponse? {
        HTTPLogTrace()
        guard let path = path else { return nil }
        let filePath = filePathForURI(path, allowDirectory: false)
        var isDir: ObjCBool = false
        if let filePath = filePath,
           FileManager.default.fileExists(atPath: filePath, isDirectory: &isDir),
           !isDir.boolValue {
            return HTTPFileResponse(filePath: filePath, forConnection: self)
        }
        return nil
    }

    /// 为 URI 返回 WebSocket(可被子类覆盖)。对应 `- (WebSocket *)webSocketForURI:`。
    func webSocketForURI(_ path: String?) -> WebSocket? {
        HTTPLogTrace()
        return nil
    }

    // MARK: - Uploads

    /// 收到全部头后、读取请求体前调用。对应 `- (void)prepareForBodyWithSize:`。
    func prepareForBody(withSize contentLength: UInt64) {
        // 可被子类覆盖以分配缓冲/文件句柄等。
    }

    /// 处理 POST/PUT 请求体数据块。对应 `- (void)processBodyData:`。
    func processBodyData(_ postDataChunk: Data) {
        // 可被子类覆盖以处理上传数据。
    }

    /// 请求体读取完毕、处理请求前调用。对应 `- (void)finishBody`。
    func finishBody() {
        // 可被子类覆盖以完成上传的收尾操作。
    }

    // MARK: - Errors

    /// HTTP 版本不支持。对应 `- (void)handleVersionNotSupported:`。
    func handleVersionNotSupported(_ version: String?) {
        HTTPLogWarn("HTTP Server: Error 505 - Version Not Supported")
        let response = HTTPMessage(statusCode: 505, description: nil, version: HTTPVersion1_1)
        response.setHeaderField("Content-Length", value: "0")
        let responseData = preprocessErrorResponse(response)
        asyncSocket?.write(responseData, withTimeout: TIMEOUT_WRITE_ERROR, tag: HTTP_RESPONSE)
    }

    /// 认证失败。对应 `- (void)handleAuthenticationFailed`。
    func handleAuthenticationFailed() {
        HTTPLogInfo("HTTP Server: Error 401 - Unauthorized")
        let response = HTTPMessage(statusCode: 401, description: nil, version: HTTPVersion1_1)
        response.setHeaderField("Content-Length", value: "0")
        if useDigestAccessAuthentication() {
            addDigestAuthChallenge(response)
        } else {
            addBasicAuthChallenge(response)
        }
        let responseData = preprocessErrorResponse(response)
        asyncSocket?.write(responseData, withTimeout: TIMEOUT_WRITE_ERROR, tag: HTTP_RESPONSE)
    }

    /// 收到畸形 HTTP 请求。对应 `- (void)handleInvalidRequest:`。
    func handleInvalidRequest(_ data: Data?) {
        HTTPLogWarn("HTTP Server: Error 400 - Bad Request")
        let response = HTTPMessage(statusCode: 400, description: nil, version: HTTPVersion1_1)
        response.setHeaderField("Content-Length", value: "0")
        response.setHeaderField("Connection", value: "close")
        let responseData = preprocessErrorResponse(response)
        // 用 HTTP_FINAL_RESPONSE 在发送后断开: 无法解析请求, 无法继续处理后续请求。
        asyncSocket?.write(responseData, withTimeout: TIMEOUT_WRITE_ERROR, tag: HTTP_FINAL_RESPONSE)
    }

    /// 收到非 GET/HEAD 的方法。对应 `- (void)handleUnknownMethod:`。
    func handleUnknownMethod(_ method: String) {
        HTTPLogWarn("HTTP Server: Error 405 - Method Not Allowed")
        let response = HTTPMessage(statusCode: 405, description: nil, version: HTTPVersion1_1)
        response.setHeaderField("Content-Length", value: "0")
        response.setHeaderField("Connection", value: "close")
        let responseData = preprocessErrorResponse(response)
        asyncSocket?.write(responseData, withTimeout: TIMEOUT_WRITE_ERROR, tag: HTTP_FINAL_RESPONSE)
    }

    /// 资源未找到。对应 `- (void)handleResourceNotFound`。
    func handleResourceNotFound() {
        HTTPLogInfo("HTTP Server: Error 404 - Not Found")
        let response = HTTPMessage(statusCode: 404, description: nil, version: HTTPVersion1_1)
        response.setHeaderField("Content-Length", value: "0")
        let responseData = preprocessErrorResponse(response)
        asyncSocket?.write(responseData, withTimeout: TIMEOUT_WRITE_ERROR, tag: HTTP_RESPONSE)
    }

    // MARK: - Headers

    /// 将日期格式化为 RFC 规定的 HTTP 头格式。对应 `- (NSString *)dateAsString:`。
    private func dateAsString(_ date: Date) -> String {
        return HTTPConnection.httpDateFormatter.string(from: date)
    }

    /// 静态缓存的日期格式化器(NSDateFormatter 创建昂贵, 与原 ObjC 一致缓存为静态)。
    nonisolated(unsafe) private static let httpDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.timeZone = TimeZone(abbreviation: "GMT")
        df.dateFormat = "EEE, dd MMM y HH:mm:ss 'GMT'"
        df.locale = Locale(identifier: "en_US")
        return df
    }()

    /// 发送响应头前预处理: 添加标准头并序列化。对应 `- (NSData *)preprocessResponse:`。
    func preprocessResponse(_ response: HTTPMessage) -> Data {
        HTTPLogTrace()
        let now = dateAsString(Date())
        response.setHeaderField("Date", value: now)
        response.setHeaderField("Accept-Ranges", value: "bytes")
        if let httpResponse = httpResponse, httpResponse.responds(to: #selector(HTTPResponse.httpHeaders)) {
            if let responseHeaders = httpResponse.httpHeaders?() {
                for (key, value) in responseHeaders {
                    response.setHeaderField(key, value: value)
                }
            }
        }
        return response.messageData() ?? Data()
    }

    /// 发送错误响应头前预处理。对应 `- (NSData *)preprocessErrorResponse:`。
    func preprocessErrorResponse(_ response: HTTPMessage) -> Data {
        HTTPLogTrace()
        let now = dateAsString(Date())
        response.setHeaderField("Date", value: now)
        response.setHeaderField("Accept-Ranges", value: "bytes")
        if let httpResponse = httpResponse, httpResponse.responds(to: #selector(HTTPResponse.httpHeaders)) {
            if let responseHeaders = httpResponse.httpHeaders?() {
                for (key, value) in responseHeaders {
                    response.setHeaderField(key, value: value)
                }
            }
        }
        return response.messageData() ?? Data()
    }

    // MARK: - Post Request

    /// 每个响应完整发送后调用。对应 `- (void)finishResponse`。
    func finishResponse() {
        HTTPLogTrace()
        request = nil
        httpResponse = nil
        ranges = nil
        ranges_headers = nil
        ranges_boundry = nil
    }

    /// 判断响应发送完后是否应关闭连接。对应 `- (BOOL)shouldDie`。
    func shouldDie() -> Bool {
        HTTPLogTrace()
        var shouldDie = false
        guard let request = request else { return false }
        let version = request.version()
        if version == HTTPVersion1_1 {
            // HTTP 1.1: 仅当包含 "Connection: close" 时关闭
            let connection = request.headerField("Connection")
            shouldDie = (connection != nil && connection!.caseInsensitiveCompare("close") == .orderedSame)
        } else if version == HTTPVersion1_0 {
            // HTTP 1.0: 除非包含 "Connection: Keep-Alive" 否则关闭
            let connection = request.headerField("Connection")
            if connection == nil {
                shouldDie = true
            } else {
                shouldDie = connection!.caseInsensitiveCompare("Keep-Alive") != .orderedSame
            }
        }
        return shouldDie
    }

    /// 连接关闭。对应 `- (void)die`。
    /// 注意: 极少数情况下可能被调用两次。
    func die() {
        HTTPLogTrace()
        if let resp = httpResponse, resp.responds(to: #selector(HTTPResponse.connectionDidClose)) {
            resp.connectionDidClose?()
        }
        httpResponse = nil
        // 发出死亡通知, 让 server 从连接数组中移除自己。
        NotificationCenter.default.post(name: NSNotification.Name(HTTPConnectionDidDieNotification), object: self)
    }
}

// MARK: - GCDAsyncSocketDelegate

extension HTTPConnection: GCDAsyncSocketDelegate {

    /// socket 读取到数据(到达 CRLF 或读满指定长度后回调)。对应 `- (void)socket:didReadData:withTag:`。
    func socket(_ sock: GCDAsyncSocket, didRead data: Data, withTag tag: Int) {
        if tag == HTTP_REQUEST_HEADER {
            guard let request = request else { return }
            // 将头行追加到 http 消息
            let result = request.appendData(data)
            if !result {
                HTTPLogWarn("Malformed request")
                handleInvalidRequest(data)
            } else if !request.isHeaderComplete() {
                // 头部尚未完整
                numHeaderLines += 1
                if numHeaderLines > MAX_HEADER_LINES {
                    // 单请求头行数超限, 可能是 DOS 攻击
                    asyncSocket?.disconnect()
                    return
                } else {
                    asyncSocket?.readData(to: GCDAsyncSocket.crlfData(),
                                          withTimeout: TIMEOUT_READ_SUBSEQUENT_HEADER_LINE,
                                          maxLength: MAX_HEADER_LINE_LENGTH,
                                          tag: HTTP_REQUEST_HEADER)
                }
            } else {
                // 已收到完整请求头
                let method = request.method() ?? ""
                let uri = requestURI()

                let transferEncoding = request.headerField("Transfer-Encoding")
                let contentLength = request.headerField("Content-Length")

                // 上传方法(POST/PUT)必须有 Content-Length, 其它方法不应有。
                let expectsUpload = expectsRequestBodyFromMethod(method, atPath: uri)

                if expectsUpload {
                    if let te = transferEncoding, te.caseInsensitiveCompare("Chunked") == .orderedSame {
                        requestContentLength = UInt64.max // 与原 ObjC "-1" 等价: chunked 传输
                    } else {
                        guard let contentLength = contentLength else {
                            HTTPLogWarn("Method expects request body, but had no specified Content-Length")
                            handleInvalidRequest(nil)
                            return
                        }
                        var parsed: UInt64 = 0
                        if !NSNumber.parseString(contentLength, intoUInt64: &parsed) {
                            HTTPLogWarn("Unable to parse Content-Length header into a valid number")
                            handleInvalidRequest(nil)
                            return
                        }
                        requestContentLength = parsed
                    }
                } else {
                    if let contentLength = contentLength {
                        var parsed: UInt64 = 0
                        if !NSNumber.parseString(contentLength, intoUInt64: &parsed) {
                            HTTPLogWarn("Unable to parse Content-Length header into a valid number")
                            handleInvalidRequest(nil)
                            return
                        }
                        requestContentLength = parsed
                        if requestContentLength > 0 {
                            HTTPLogWarn("Method not expecting request body had non-zero Content-Length")
                            handleInvalidRequest(nil)
                            return
                        }
                    }
                    requestContentLength = 0
                    requestContentLengthReceived = 0
                }

                // 检查方法是否支持
                if !supportsMethod(method, atPath: uri) {
                    handleUnknownMethod(method)
                    return
                }

                if expectsUpload {
                    requestContentLengthReceived = 0
                    prepareForBody(withSize: requestContentLength)

                    if requestContentLength > 0 {
                        if requestContentLength == UInt64.max {
                            // chunked 传输
                            asyncSocket?.readData(to: GCDAsyncSocket.crlfData(),
                                                  withTimeout: TIMEOUT_READ_BODY,
                                                  maxLength: MAX_CHUNK_LINE_LENGTH,
                                                  tag: HTTP_REQUEST_CHUNK_SIZE)
                        } else {
                            let bytesToRead: UInt
                            if requestContentLength < UInt64(POST_CHUNKSIZE) {
                                bytesToRead = UInt(requestContentLength)
                            } else {
                                bytesToRead = POST_CHUNKSIZE
                            }
                            asyncSocket?.readData(toLength: bytesToRead,
                                                  withTimeout: TIMEOUT_READ_BODY,
                                                  tag: HTTP_REQUEST_BODY)
                        }
                    } else {
                        // 空上传
                        finishBody()
                        replyToHTTPRequest()
                    }
                } else {
                    replyToHTTPRequest()
                }
            }
        } else {
            var doneReadingRequest = false

            if tag == HTTP_REQUEST_CHUNK_SIZE {
                // 刚读取了一行: chunk 数据大小(十六进制) + 可选参数 + CRLF
                let sizeLine = String(data: data, encoding: .utf8) ?? ""
                errno = 0
                requestChunkSize = UInt64(strtoull(sizeLine, nil, 16))
                requestChunkSizeReceived = 0
                if errno != 0 {
                    HTTPLogWarn("Method expects chunk size, but received something else")
                    handleInvalidRequest(nil)
                    return
                }
                if requestChunkSize > 0 {
                    let bytesToRead = (requestChunkSize < UInt64(POST_CHUNKSIZE)) ? UInt(requestChunkSize) : POST_CHUNKSIZE
                    asyncSocket?.readData(toLength: bytesToRead,
                                          withTimeout: TIMEOUT_READ_BODY,
                                          tag: HTTP_REQUEST_CHUNK_DATA)
                } else {
                    // "0" 行, 后随可选 footers 与空行
                    asyncSocket?.readData(to: GCDAsyncSocket.crlfData(),
                                          withTimeout: TIMEOUT_READ_BODY,
                                          maxLength: MAX_HEADER_LINE_LENGTH,
                                          tag: HTTP_REQUEST_CHUNK_FOOTER)
                }
                return
            } else if tag == HTTP_REQUEST_CHUNK_DATA {
                // 读取了部分实际数据
                requestContentLengthReceived += UInt64(data.count)
                requestChunkSizeReceived += UInt64(data.count)
                processBodyData(data)

                let bytesLeft = requestChunkSize - requestChunkSizeReceived
                if bytesLeft > 0 {
                    let bytesToRead = (bytesLeft < UInt64(POST_CHUNKSIZE)) ? UInt(bytesLeft) : POST_CHUNKSIZE
                    asyncSocket?.readData(toLength: bytesToRead,
                                          withTimeout: TIMEOUT_READ_BODY,
                                          tag: HTTP_REQUEST_CHUNK_DATA)
                } else {
                    // 本 chunk 数据读完, 后随 CRLF(读取并忽略)
                    asyncSocket?.readData(toLength: 2,
                                          withTimeout: TIMEOUT_READ_BODY,
                                          tag: HTTP_REQUEST_CHUNK_TRAILER)
                }
                return
            } else if tag == HTTP_REQUEST_CHUNK_TRAILER {
                // 应为数据后的 CRLF, 校验之
                if data != GCDAsyncSocket.crlfData() {
                    HTTPLogWarn("Method expects chunk trailer, but is missing")
                    handleInvalidRequest(nil)
                    return
                }
                // 继续下一个 chunk
                asyncSocket?.readData(to: GCDAsyncSocket.crlfData(),
                                      withTimeout: TIMEOUT_READ_BODY,
                                      maxLength: MAX_CHUNK_LINE_LENGTH,
                                      tag: HTTP_REQUEST_CHUNK_SIZE)
            } else if tag == HTTP_REQUEST_CHUNK_FOOTER {
                numHeaderLines += 1
                if numHeaderLines > MAX_HEADER_LINES {
                    asyncSocket?.disconnect()
                    return
                }
                if data.count > 2 {
                    // 读到一个 footer, 暂时忽略, 继续读取 footers 直到最终空行
                    asyncSocket?.readData(to: GCDAsyncSocket.crlfData(),
                                          withTimeout: TIMEOUT_READ_BODY,
                                          maxLength: MAX_HEADER_LINE_LENGTH,
                                          tag: HTTP_REQUEST_CHUNK_FOOTER)
                } else {
                    doneReadingRequest = true
                }
            } else {
                // HTTP_REQUEST_BODY: POST 实体的数据块
                requestContentLengthReceived += UInt64(data.count)
                processBodyData(data)
                if requestContentLengthReceived < requestContentLength {
                    let bytesLeft = requestContentLength - requestContentLengthReceived
                    let bytesToRead = bytesLeft < UInt64(POST_CHUNKSIZE) ? UInt(bytesLeft) : POST_CHUNKSIZE
                    asyncSocket?.readData(toLength: bytesToRead,
                                          withTimeout: TIMEOUT_READ_BODY,
                                          tag: HTTP_REQUEST_BODY)
                } else {
                    doneReadingRequest = true
                }
            }

            // 整个请求体接收完毕, 回复请求
            if doneReadingRequest {
                finishBody()
                replyToHTTPRequest()
            }
        }
    }

    /// socket 写入完成回调。对应 `- (void)socket:didWriteDataWithTag:`。
    func socket(_ sock: GCDAsyncSocket, didWriteDataWithTag tag: Int) {
        var doneSendingResponse = false

        if tag == HTTP_PARTIAL_RESPONSE_BODY {
            if responseDataSizes.count > 0 { responseDataSizes.remove(at: 0) }
            continueSendingStandardResponseBody()
        } else if tag == HTTP_CHUNKED_RESPONSE_BODY {
            if responseDataSizes.count > 0 { responseDataSizes.remove(at: 0) }
            // 暂不继续发送; 由其后的 chunked footer 决定是否还有数据。
        } else if tag == HTTP_CHUNKED_RESPONSE_FOOTER {
            continueSendingStandardResponseBody()
        } else if tag == HTTP_PARTIAL_RANGE_RESPONSE_BODY {
            if responseDataSizes.count > 0 { responseDataSizes.remove(at: 0) }
            continueSendingSingleRangeResponseBody()
        } else if tag == HTTP_PARTIAL_RANGES_RESPONSE_BODY {
            if responseDataSizes.count > 0 { responseDataSizes.remove(at: 0) }
            continueSendingMultiRangeResponseBody()
        } else if tag == HTTP_RESPONSE || tag == HTTP_FINAL_RESPONSE {
            if responseDataSizes.count > 0 { responseDataSizes.remove(at: 0) }
            doneSendingResponse = true
        }

        if doneSendingResponse {
            // 通知 http response 我们已完成
            if let resp = httpResponse, resp.responds(to: #selector(HTTPResponse.connectionDidClose)) {
                resp.connectionDidClose?()
            }

            if tag == HTTP_FINAL_RESPONSE {
                finishResponse()
                asyncSocket?.disconnect()
                return
            } else {
                if shouldDie() {
                    // 注意: 在 shouldDie 之前不要 finishResponse, 因其仍需 request 对象。
                    finishResponse()
                    asyncSocket?.disconnect()
                } else {
                    finishResponse()
                    // 准备下一个请求
                    assert(request == nil, "Request not properly released in finishBody")
                    request = HTTPMessage()
                    numHeaderLines = 0
                    sentResponseHeaders = false
                    startReadingRequest()
                }
            }
        }
    }

    /// socket 断开后回调。对应 `- (void)socketDidDisconnect:withError:`。
    func socketDidDisconnect(_ sock: GCDAsyncSocket, withError err: Error?) {
        HTTPLogTrace()
        asyncSocket = nil
        die()
    }
}

// MARK: - AsynchronousHTTPResponse (异步响应通知)

extension HTTPConnection {

    /// 异步 HTTPResponse 通知: 有新数据可发送。对应 `- (void)responseHasAvailableData:`。
    func responseHasAvailableData(_ sender: HTTPResponse) {
        HTTPLogTrace()
        // 始终异步派发到 connectionQueue(即便当前已在该队列), 以便 HTTPResponse
        // 可在 readDataOfLength 等任意位置调用本方法。
        connectionQueue.async {
            autoreleasepool {
                guard sender === self.httpResponse else {
                    HTTPLogWarn("Sender is not current httpResponse")
                    return
                }
                if !self.sentResponseHeaders {
                    self.sendResponseHeadersAndBody()
                } else {
                    if self.ranges == nil {
                        self.continueSendingStandardResponseBody()
                    } else {
                        if (self.ranges?.count ?? 0) == 1 {
                            self.continueSendingSingleRangeResponseBody()
                        } else {
                            self.continueSendingMultiRangeResponseBody()
                        }
                    }
                }
            }
        }
    }

    /// 异步 HTTPResponse 通知: 遇到致命错误无法完成请求。对应 `- (void)responseDidAbort:`。
    func responseDidAbort(_ sender: HTTPResponse) {
        HTTPLogTrace()
        connectionQueue.async {
            autoreleasepool {
                guard sender === self.httpResponse else {
                    HTTPLogWarn("Sender is not current httpResponse")
                    return
                }
                self.asyncSocket?.disconnectAfterWriting()
            }
        }
    }
}

