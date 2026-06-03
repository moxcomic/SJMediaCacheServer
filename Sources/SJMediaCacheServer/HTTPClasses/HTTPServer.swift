//
//  HTTPServer.swift
//  CocoaHTTPServer
//
//  Swift 6.3 移植: 由 KTVCocoaHTTPServer 的 HTTPServer.h/.m 转换而来。
//  使用 CocoaAsyncSocket 的 GCDAsyncSocket 监听 TCP 连接, 每个连接交由 HTTPConnection 处理。
//  忠实保留原 serverQueue / connectionQueue 双队列时序与 GCDAsyncSocket 用法。
//

import Foundation
import CocoaAsyncSocket

// MARK: - HTTPServer

/// HTTPServer: 嵌入式 HTTP 服务器核心。
///
/// 并发说明: 所有可变配置状态(documentRoot/port/interface/bonjour 等)均通过 `serverQueue`
/// 串行队列保护读写; 连接数组通过 NSLock 保护。GCDAsyncSocket 的委托回调在 serverQueue 上,
/// 忠实保留原 ObjC 队列语义。
///
/// 标注 @objc + 继承 NSObject 以满足 GCDAsyncSocketDelegate / NSNetServiceDelegate 需求。
class HTTPServer: NSObject, @unchecked Sendable {

    // 底层异步 TCP socket
    private var _asyncSocket: GCDAsyncSocket!

    // 派发队列
    private let serverQueue: DispatchQueue
    private let connectionQueue: DispatchQueue
    // 队列归属标识 key(用于断言当前是否在 serverQueue 上)
    private let IsOnServerQueueKey = DispatchSpecificKey<UnsafeMutableRawPointer>()
    private let IsOnConnectionQueueKey = DispatchSpecificKey<UnsafeMutableRawPointer>()

    // HTTP 服务器配置(均在 serverQueue 上访问)
    private var documentRoot: String?
    private var connectionClass: AnyClass
    private var interface: String?
    private var port: UInt16

    // NSNetService 相关
    private var netService: NetService?
    private var domain: String
    private var type: String?
    private var name: String
    private var publishedName: String?
    private var txtRecordDictionary: [String: Data]?

    // 连接管理
    private var connections: [HTTPConnection]
    private var webSockets: [WebSocket]
    private let connectionsLock = NSLock()
    private let webSocketsLock = NSLock()

    private var isRunning: Bool

    /// 对外暴露底层 socket。对应 `@property (readonly) GCDAsyncSocket *asyncSocket`。
    var asyncSocket: GCDAsyncSocket {
        return _asyncSocket
    }

    // MARK: - Init / Deinit

    /// 标准构造器。实例化服务器但不启动。对应 `- (id)init`。
    override init() {
        // 创建底层串行队列
        serverQueue = DispatchQueue(label: "HTTPServer")
        connectionQueue = DispatchQueue(label: "HTTPConnection")

        connectionClass = HTTPConnection.self
        interface = nil
        port = 0
        // Bonjour 域默认 local.
        domain = "local."
        // 空名让系统自动使用 "Computer Name"
        name = ""
        connections = []
        webSockets = []
        isRunning = false

        super.init()

        HTTPLogTrace()

        // 设置队列归属标识(non-null 指针即可, 用 self 的不透明指针)
        let nonNullUnusedPointer = Unmanaged.passUnretained(self).toOpaque()
        serverQueue.setSpecific(key: IsOnServerQueueKey, value: nonNullUnusedPointer)
        connectionQueue.setSpecific(key: IsOnConnectionQueueKey, value: nonNullUnusedPointer)

        // 初始化基于 GCD 的 TCP socket, 委托队列为 serverQueue
        _asyncSocket = GCDAsyncSocket(delegate: self, delegateQueue: serverQueue)

        // 监听连接关闭通知
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(connectionDidDie(_:)),
                                               name: NSNotification.Name(HTTPConnectionDidDieNotification),
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(webSocketDidDie(_:)),
                                               name: NSNotification.Name(WebSocketDidDieNotification),
                                               object: nil)
    }

    /// 标准析构: 停止服务并释放资源。对应 `- (void)dealloc`。
    deinit {
        HTTPLogTrace()
        NotificationCenter.default.removeObserver(self)
        stop()
        _asyncSocket.setDelegate(nil, delegateQueue: nil)
    }

    // MARK: - Server Configuration

    /// 文档根目录(webserver 文件系统根)。对应 `- (NSString *)documentRoot`。
    func getDocumentRoot() -> String? {
        var result: String?
        serverQueue.sync {
            result = documentRoot
        }
        return result
    }

    /// 设置文档根目录。对应 `- (void)setDocumentRoot:`。
    func setDocumentRoot(_ value: String?) {
        HTTPLogTrace()
        let valueCopy = value
        serverQueue.async {
            self.documentRoot = valueCopy
        }
    }

    /// 处理连接所用的类。对应 `- (Class)connectionClass`。
    func getConnectionClass() -> AnyClass {
        var result: AnyClass!
        serverQueue.sync {
            result = connectionClass
        }
        return result
    }

    /// 设置连接处理类。对应 `- (void)setConnectionClass:`。
    func setConnectionClass(_ value: AnyClass) {
        HTTPLogTrace()
        serverQueue.async {
            self.connectionClass = value
        }
    }

    /// 监听 socket 绑定的网络接口。对应 `- (NSString *)interface`。
    func getInterface() -> String? {
        var result: String?
        serverQueue.sync {
            result = interface
        }
        return result
    }

    /// 设置监听接口。对应 `- (void)setInterface:`。
    func setInterface(_ value: String?) {
        let valueCopy = value
        serverQueue.async {
            self.interface = valueCopy
        }
    }

    /// 监听端口; 默认 0 表示由内核分配。对应 `- (UInt16)port`。
    func getPort() -> UInt16 {
        var result: UInt16 = 0
        serverQueue.sync {
            result = port
        }
        return result
    }

    /// 当前运行中服务器实际监听的端口; 未运行返回 0。对应 `- (UInt16)listeningPort`。
    func listeningPort() -> UInt16 {
        var result: UInt16 = 0
        serverQueue.sync {
            if isRunning {
                result = _asyncSocket.localPort
            } else {
                result = 0
            }
        }
        return result
    }

    /// 设置端口。对应 `- (void)setPort:`。
    func setPort(_ value: UInt16) {
        HTTPLogTrace()
        serverQueue.async {
            self.port = value
        }
    }

    /// Bonjour 广播域; 默认 "local."。对应 `- (NSString *)domain`。
    func getDomain() -> String {
        var result = ""
        serverQueue.sync {
            result = domain
        }
        return result
    }

    /// 设置 Bonjour 域。对应 `- (void)setDomain:`。
    func setDomain(_ value: String) {
        HTTPLogTrace()
        let valueCopy = value
        serverQueue.async {
            self.domain = valueCopy
        }
    }

    /// Bonjour 服务名; 默认空串。对应 `- (NSString *)name`。
    func getName() -> String {
        var result = ""
        serverQueue.sync {
            result = name
        }
        return result
    }

    /// 已发布的 Bonjour 名(运行中才有)。对应 `- (NSString *)publishedName`。
    func getPublishedName() -> String? {
        var result: String?
        serverQueue.sync {
            if let service = self.netService {
                let bonjourBlock: () -> Void = {
                    result = service.name
                }
                HTTPServer.performBonjourBlock(bonjourBlock)
            } else {
                result = nil
            }
        }
        return result
    }

    /// 设置 Bonjour 名。对应 `- (void)setName:`。
    func setName(_ value: String) {
        let valueCopy = value
        serverQueue.async {
            self.name = valueCopy
        }
    }

    /// Bonjour 服务类型; 默认 nil(不设置则不发布)。对应 `- (NSString *)type`。
    func getType() -> String? {
        var result: String?
        serverQueue.sync {
            result = type
        }
        return result
    }

    /// 设置 Bonjour 类型。对应 `- (void)setType:`。
    func setType(_ value: String?) {
        let valueCopy = value
        serverQueue.async {
            self.type = valueCopy
        }
    }

    /// Bonjour TXT 记录字典。对应 `- (NSDictionary *)TXTRecordDictionary`。
    func getTXTRecordDictionary() -> [String: Data]? {
        var result: [String: Data]?
        serverQueue.sync {
            result = txtRecordDictionary
        }
        return result
    }

    /// 设置 TXT 记录; 若服务已发布则同步更新。对应 `- (void)setTXTRecordDictionary:`。
    func setTXTRecordDictionary(_ value: [String: Data]?) {
        HTTPLogTrace()
        let valueCopy = value
        serverQueue.async {
            self.txtRecordDictionary = valueCopy
            if let theNetService = self.netService {
                var txtRecordData: Data?
                if let dict = self.txtRecordDictionary {
                    txtRecordData = NetService.data(fromTXTRecord: dict)
                }
                let bonjourBlock: () -> Void = {
                    if let data = txtRecordData {
                        theNetService.setTXTRecord(data)
                    }
                }
                HTTPServer.performBonjourBlock(bonjourBlock)
            }
        }
    }

    // MARK: - Server Control

    /// 启动服务: 在配置的接口/端口上开始监听。对应 `- (BOOL)start:`。
    /// 失败返回 false 并通过 throws 抛出错误。
    @discardableResult
    func start() throws -> Bool {
        HTTPLogTrace()

        var success = true
        var err: Error?

        serverQueue.sync {
            autoreleasepool {
                do {
                    try _asyncSocket.accept(onInterface: interface, port: port)
                    success = true
                } catch let e {
                    success = false
                    err = e
                }
                if success {
                    HTTPLogInfo("Started HTTP server on port %hu", _asyncSocket.localPort)
                    isRunning = true
                    publishBonjour()
                } else {
                    HTTPLogError("Failed to start HTTP Server")
                }
            }
        }

        if let err = err {
            throw err
        }
        return success
    }

    /// 停止服务(关闭已有连接)。对应 `- (void)stop`。
    func stop() {
        stop(false)
    }

    /// 停止服务。对应 `- (void)stop:(BOOL)keepExistingConnections`。
    func stop(_ keepExistingConnections: Bool) {
        HTTPLogTrace()

        serverQueue.sync {
            autoreleasepool {
                // 先停止 bonjour 发布
                unpublishBonjour()
                // 停止监听
                _asyncSocket.disconnect()
                isRunning = false

                if !keepExistingConnections {
                    // 停止所有 HTTP 连接
                    connectionsLock.lock()
                    for connection in connections {
                        connection.stop()
                    }
                    connections.removeAll()
                    connectionsLock.unlock()

                    // 停止所有 WebSocket 连接
                    webSocketsLock.lock()
                    for webSocket in webSockets {
                        webSocket.stop()
                    }
                    webSockets.removeAll()
                    webSocketsLock.unlock()
                }
            }
        }
    }

    /// 是否运行中。对应 `- (BOOL)isRunning`。
    func getIsRunning() -> Bool {
        var result = false
        serverQueue.sync {
            result = isRunning
        }
        return result
    }

    /// 添加一个 WebSocket。对应 `- (void)addWebSocket:`。
    func addWebSocket(_ ws: WebSocket) {
        webSocketsLock.lock()
        HTTPLogTrace()
        webSockets.append(ws)
        webSocketsLock.unlock()
    }

    // MARK: - Server Status

    /// 当前 HTTP 连接数。对应 `- (NSUInteger)numberOfHTTPConnections`。
    func numberOfHTTPConnections() -> UInt {
        var result: UInt = 0
        connectionsLock.lock()
        result = UInt(connections.count)
        connectionsLock.unlock()
        return result
    }

    /// 当前 WebSocket 连接数。对应 `- (NSUInteger)numberOfWebSocketConnections`。
    func numberOfWebSocketConnections() -> UInt {
        var result: UInt = 0
        webSocketsLock.lock()
        result = UInt(webSockets.count)
        webSocketsLock.unlock()
        return result
    }

    // MARK: - Incoming Connections

    /// 为新连接生成配置。对应 `- (HTTPConfig *)config`。
    /// 可被子类覆盖以提供自定义配置。
    func config() -> HTTPConfig {
        return HTTPConfig(server: self, documentRoot: documentRoot, queue: connectionQueue)
    }

    // MARK: - Bonjour

    /// 通过 Bonjour 发布服务(必须在 serverQueue 上调用)。对应 `- (void)publishBonjour`。
    private func publishBonjour() {
        HTTPLogTrace()
        assert(DispatchQueue.getSpecific(key: IsOnServerQueueKey) != nil, "Must be on serverQueue")

        guard let type = type else { return }

        let service = NetService(domain: domain, type: type, name: name, port: Int32(_asyncSocket.localPort))
        service.delegate = self
        netService = service

        var txtRecordData: Data?
        if let dict = txtRecordDictionary {
            txtRecordData = NetService.data(fromTXTRecord: dict)
        }

        let bonjourBlock: () -> Void = {
            service.remove(from: RunLoop.main, forMode: .common)
            service.schedule(in: RunLoop.current, forMode: .common)
            service.publish()
            // 切勿在 publish 之前设置 txtRecord, 否则会导致系统崩溃!
            if let data = txtRecordData {
                service.setTXTRecord(data)
            }
        }

        HTTPServer.startBonjourThreadIfNeeded()
        HTTPServer.performBonjourBlock(bonjourBlock)
    }

    /// 取消 Bonjour 发布(必须在 serverQueue 上调用)。对应 `- (void)unpublishBonjour`。
    private func unpublishBonjour() {
        HTTPLogTrace()
        assert(DispatchQueue.getSpecific(key: IsOnServerQueueKey) != nil, "Must be on serverQueue")

        if let theNetService = netService {
            let bonjourBlock: () -> Void = {
                theNetService.stop()
            }
            HTTPServer.performBonjourBlock(bonjourBlock)
            netService = nil
        }
    }

    /// 重新发布 Bonjour 服务(运行中时)。对应 `- (void)republishBonjour`。
    func republishBonjour() {
        HTTPLogTrace()
        serverQueue.async {
            self.unpublishBonjour()
            self.publishBonjour()
        }
    }

    // MARK: - Notifications

    /// 收到 HTTPConnectionDidDieNotification 时移除对应连接。对应 `- (void)connectionDidDie:`。
    @objc private func connectionDidDie(_ notification: Notification) {
        // 在发出通知的连接队列上被调用
        connectionsLock.lock()
        HTTPLogTrace()
        if let object = notification.object as? HTTPConnection,
           let index = connections.firstIndex(where: { $0 === object }) {
            connections.remove(at: index)
        }
        connectionsLock.unlock()
    }

    /// 收到 WebSocketDidDieNotification 时移除对应 WebSocket。对应 `- (void)webSocketDidDie:`。
    @objc private func webSocketDidDie(_ notification: Notification) {
        webSocketsLock.lock()
        HTTPLogTrace()
        if let object = notification.object as? WebSocket,
           let index = webSockets.firstIndex(where: { $0 === object }) {
            webSockets.remove(at: index)
        }
        webSocketsLock.unlock()
    }

    // MARK: - Bonjour Thread
    //
    // NSNetService 基于 runloop, 需要一个带 runloop 的线程。这里使用专用线程,
    // 以避免使用主线程导致同步访问 netservice 时死锁。

    /// 专用 bonjour 线程(全局静态)。
    nonisolated(unsafe) private static var bonjourThread: Thread?
    // 仅作锁对象占位; 实际加锁使用 bonjourThreadLock(NSLock), 标记 nonisolated(unsafe) 以满足并发安全。
    nonisolated(unsafe) private static let bonjourThreadOnce = NSObject()
    nonisolated(unsafe) private static var bonjourThreadStarted = false
    private static let bonjourThreadLock = NSLock()

    /// 按需启动 bonjour 线程。对应 `+ (void)startBonjourThreadIfNeeded`。
    private static func startBonjourThreadIfNeeded() {
        HTTPLogTrace()
        bonjourThreadLock.lock()
        defer { bonjourThreadLock.unlock() }
        if !bonjourThreadStarted {
            bonjourThreadStarted = true
            HTTPLogVerbose("Starting bonjour thread...")
            let thread = Thread(target: HTTPServer.self, selector: #selector(HTTPServer.bonjourThread(_:)), object: nil)
            bonjourThread = thread
            thread.start()
        }
    }

    /// bonjour 线程主体: 跑一个永不结束的 runloop。对应 `+ (void)bonjourThread`。
    @objc private static func bonjourThread(_ unused: Any?) {
        autoreleasepool {
            HTTPLogVerbose("BonjourThread: Started")
            // 创建一个几乎永不触发的定时器以保持 runloop 存活。
            let timer = Timer(fireAt: Date.distantFuture,
                              interval: 0,
                              target: HTTPServer.self,
                              selector: #selector(HTTPServer.donothingatall(_:)),
                              userInfo: nil,
                              repeats: true)
            RunLoop.current.add(timer, forMode: .common)
            RunLoop.current.run()
            HTTPLogVerbose("BonjourThread: Aborted")
        }
    }

    /// 永不触发的定时器选择器占位(与原 donothingatall: 对应)。
    @objc private static func donothingatall(_ timer: Timer) {
        // 什么也不做。
    }

    /// 在 bonjour 线程上执行 block。对应 `+ (void)executeBonjourBlock:`。
    @objc private static func executeBonjourBlock(_ block: () -> Void) {
        HTTPLogTrace()
        assert(Thread.current == bonjourThread, "Executed on incorrect thread")
        block()
    }

    /// 同步将 block 派发到 bonjour 线程执行。对应 `+ (void)performBonjourBlock:`。
    private static func performBonjourBlock(_ block: @escaping () -> Void) {
        HTTPLogTrace()
        guard let thread = bonjourThread else { return }
        // 使用与原 ObjC 一致的 performSelector:onThread:withObject:waitUntilDone: 语义。
        // block 通过 BonjourBlockBox 包装以满足 withObject: 的对象需求。
        let box = BonjourBlockBox(block)
        HTTPServer.self.perform(#selector(HTTPServer.executeBonjourBox(_:)),
                                on: thread,
                                with: box,
                                waitUntilDone: true)
    }

    /// 在 bonjour 线程上拆箱并执行(配合 performSelector 的对象参数)。
    @objc private static func executeBonjourBox(_ box: BonjourBlockBox) {
        HTTPLogTrace()
        assert(Thread.current == bonjourThread, "Executed on incorrect thread")
        box.block()
    }
}

// MARK: - BonjourBlockBox

/// 将无参 block 包装为对象, 以便通过 performSelector:onThread:withObject: 传递。
private final class BonjourBlockBox: NSObject {
    let block: () -> Void
    init(_ block: @escaping () -> Void) {
        self.block = block
    }
}

// MARK: - GCDAsyncSocketDelegate / NetServiceDelegate

extension HTTPServer: GCDAsyncSocketDelegate, NetServiceDelegate {

    /// 接受到新连接。对应 `- (void)socket:didAcceptNewSocket:`。
    /// 该回调在 serverQueue 上执行。
    func socket(_ sock: GCDAsyncSocket, didAcceptNewSocket newSocket: GCDAsyncSocket) {
        // 使用配置的 connectionClass 创建连接对象。
        // 与原 ObjC 一致: connectionClass 须为 HTTPConnection 或其子类。
        let newConnection: HTTPConnection
        if let cls = connectionClass as? HTTPConnection.Type {
            newConnection = cls.init(asyncSocket: newSocket, configuration: config())
        } else {
            newConnection = HTTPConnection(asyncSocket: newSocket, configuration: config())
        }

        connectionsLock.lock()
        connections.append(newConnection)
        connectionsLock.unlock()

        newConnection.start()
    }

    /// Bonjour 服务发布成功回调。对应 `- (void)netServiceDidPublish:`。
    /// 注意: 在 bonjour 线程上被调用。
    func netServiceDidPublish(_ sender: NetService) {
        HTTPLogInfo("Bonjour Service Published: domain(%@) type(%@) name(%@)", sender.domain, sender.type, sender.name)
    }

    /// Bonjour 服务发布失败回调。对应 `- (void)netService:didNotPublish:`。
    /// 注意: 在 bonjour 线程上被调用。
    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        HTTPLogWarn("Failed to Publish Service: domain(%@) type(%@) name(%@)", sender.domain, sender.type, sender.name)
    }
}
