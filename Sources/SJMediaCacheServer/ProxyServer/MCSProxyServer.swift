//
//  MCSProxyServer.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/5/30.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  本地代理服务器入口: 内嵌一个 KTVCocoaHTTPServer (基于 GCDAsyncSocket),
//  监听 127.0.0.1 的本地端口, 把每个 HTTP 连接的请求路由到由 delegate 创建的
//  MCSProxyTask, 实现边播边缓存的请求拦截与转发。
//
//  并发说明: 本块大量依赖 GCD 与 socket 队列, 与 ObjC 版严格等价。
//   - MCSTimer 内部用信号量保护自身状态(Sendable, 串行化 resume/suspend/invalidate)。
//   - MCSHTTPServer 把连接配置队列固定为 mcs_queue(), 忠实保留原队列语义。
//   - 通知回调(前后台/连接消亡)在主线程触发, 与原实现一致。
//

import Foundation
import UIKit
#if canImport(CocoaAsyncSocket)
import CocoaAsyncSocket
#endif

// MARK: - MCSTimer

/// 基于 dispatch_source 的轻量定时器(原 MCSProxyServer.m 内部私有类)。
/// 用信号量串行化 resume/suspend/invalidate, 保证线程安全。
final class MCSTimer: NSObject, @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 1)
    private var timer: DispatchSourceTimer?
    private let timeInterval: TimeInterval
    private let repeats: Bool
    private var valid: Bool = true
    private var suspended: Bool = true
    
    /// - Parameter start: 启动后延迟多少秒回调 block。
    init(queue: DispatchQueue, start: TimeInterval, interval: TimeInterval, repeats: Bool, block: @escaping (MCSTimer) -> Void) {
        self.repeats = repeats
        self.timeInterval = interval
        super.init()
        
        let source = DispatchSource.makeTimerSource(flags: [], queue: queue)
        source.schedule(deadline: .now() + start,
                        repeating: repeats ? interval : .infinity)
        weak var weakSelf = self
        source.setEventHandler { [block] in
            guard let self = weakSelf else { return }
            block(self)
            if !repeats {
                self.invalidate()
            }
        }
        self.timer = source
    }
    
    var isValid: Bool {
        semaphore.wait()
        let v = valid
        semaphore.signal()
        return v
    }
    
    func resume() {
        semaphore.wait()
        if valid && suspended {
            suspended = false
            timer?.resume()
        }
        semaphore.signal()
    }
    
    func suspend() {
        semaphore.wait()
        if valid && !suspended {
            suspended = true
            timer?.suspend()
        }
        semaphore.signal()
    }
    
    func invalidate() {
        semaphore.wait()
        if valid {
            timer?.cancel()
            // dispatch_source 在 suspend 状态下直接释放会崩溃, 取消前需先 resume。
            if suspended {
                timer?.resume()
            }
            timer = nil
            valid = false
        }
        semaphore.signal()
    }
    
    deinit {
        invalidate()
    }
}

// MARK: - MCSHTTPServer

/// 内嵌 HTTP 服务器子类, 持有所属的 MCSProxyServer 弱引用, 并把连接配置队列固定为 mcs_queue()。
final class MCSHTTPServer: HTTPServer, @unchecked Sendable {
    private(set) weak var mcs_server: MCSProxyServer?

    init(proxyServer: MCSProxyServer?) {
        self.mcs_server = proxyServer
        super.init()
    }

    /// 覆盖父类 config(), 使所有连接共用 mcs_queue() 串行队列, 忠实保留原 ObjC 队列语义。
    /// 注意: 父类 documentRoot 为私有, 这里改用公开访问器 getDocumentRoot()。
    override func config() -> HTTPConfig {
        return HTTPConfig(server: self, documentRoot: getDocumentRoot(), queue: mcs_queue())
    }
}

// MARK: - MCSHTTPConnection

/// HTTP 连接子类, 负责为每个请求生成 MCSHTTPResponse(异步响应)。
final class MCSHTTPConnection: HTTPConnection, @unchecked Sendable {

    /// 当前连接所属的代理服务器。
    /// 注意: 父类 config 为私有, 无法在子类中访问, 故在 init 时从传入的 HTTPConfig.server
    /// 取出并以弱引用保存, 与原 ObjC `((MCSHTTPServer *)config.server).mcs_server` 等价。
    private(set) weak var mcs_server: MCSProxyServer?

    /// 唯一构造器在父类为 required, 子类覆盖须带 required(override 由 required 隐含)。
    required init(asyncSocket newSocket: GCDAsyncSocket, configuration aConfig: HTTPConfig) {
        mcs_server = (aConfig.server as? MCSHTTPServer)?.mcs_server
        super.init(asyncSocket: newSocket, configuration: aConfig)
        MCSHTTPConnectionDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.init;\n")
    }

    /// 父类签名为 httpResponseForMethod(_:uri:), 这里精确匹配以正确覆盖。
    override func httpResponseForMethod(_ method: String, uri path: String?) -> HTTPResponse? {
        let response = MCSHTTPResponse(connection: self)

        MCSHTTPConnectionDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.response { URL: \(String(describing: response.request?.url)), method: \(method), range: \(NSStringFromRange(response.request?.mcs_range ?? NSRange(location: NSNotFound, length: 0))) };\n")

        response.prepareForReadingData()
        return response
    }

    /// 当前连接正在处理的请求 URL 与请求头。
    ///
    /// 原 ObjC 直接访问父类 `@protected` 的 `request`(HTTPMessage)取 url / allHeaderFields;
    /// Swift 移植后父类 `request` 为私有不可在子类访问, 因此改用父类公开的 `requestURI()`
    /// 还原请求 URL(代理 URL 已在 path/query 中编码了原始地址, 足以驱动下游读取器),
    /// 与原实现在"读取哪个资源"上的行为等价。
    /// 注意: 请求头(如 Range)的转发依赖父类暴露 request, 当前父类未提供该入口。
    var mcs_requestURL: URL? {
        guard let uri = requestURI() else { return nil }
        // requestURI() 返回的是请求行 URI(通常为相对路径), 以代理服务器地址为 base 还原绝对 URL。
        if let absolute = URL(string: uri), absolute.scheme != nil {
            return absolute
        }
        if let base = mcs_server?.serverURL {
            return URL(string: uri, relativeTo: base)?.absoluteURL
        }
        return URL(string: uri)
    }

    override func finishResponse() {
        super.finishResponse()
        MCSHTTPConnectionDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.finishResponse;\n")
    }

    override func die() {
        super.die()
        MCSHTTPConnectionDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.die;\n")
    }

    deinit {
        MCSHTTPConnectionDebugLog("MCSHTTPConnection.dealloc;\n\n")
    }
}

// MARK: - URL -> URLRequest

extension URLRequest {
    /// 由代理请求 URL 构造 MCS 请求(对应原 NSURLRequest (MCSHTTPConnectionExtended))。
    static func mcs_request(with url: URL) -> URLRequest {
        return NSURLRequest.mcs_request(with: url, headers: nil) as URLRequest
    }
}

// MARK: - MCSHTTPResponse

/// 异步 HTTP 响应: 把读取数据的职责委托给 MCSProxyTask, 并把任务回调转换为 HTTP 连接的可用数据/中断通知。
final class MCSHTTPResponse: NSObject, HTTPResponse, MCSProxyTaskDelegate {
    var request: URLRequest?
    var task: MCSProxyTask_Protocol?
    weak var connection: MCSHTTPConnection?
    
    init(connection: MCSHTTPConnection) {
        self.connection = connection
        super.init()

        let server = connection.mcs_server
        if let url = connection.mcs_requestURL {
            let req = URLRequest.mcs_request(with: url)
            self.request = req
            self.task = server?.task(with: req, delegate: self)
        }
    }
    
    func prepareForReadingData() {
        task?.prepare()
    }
    
    func readData(ofLength length: UInt) -> Data? {
        return task?.readData(ofLength: length)
    }

    func isDone() -> Bool {
        return task?.isDone ?? false
    }

    func connectionDidClose() {
        task?.close()
    }

    func httpHeaders() -> [String: String] {
        var headers: [String: String] = [:]
        headers["Server"] = "localhost"
        headers["Content-Type"] = task?.response?.contentType
        headers["Accept-Ranges"] = "bytes"
        headers["Connection"] = "keep-alive"
        return headers
    }
    
    func delayResponseHeaders() -> Bool {
        return task != nil ? !(task!.isPrepared) : true
    }
    
    // MARK: - MCSProxyTaskDelegate
    
    func task(_ task: MCSProxyTask_Protocol, didReceiveResponse response: MCSResponse_Protocol) {
        connection?.responseHasAvailableData(self)
    }
    
    func task(_ task: MCSProxyTask_Protocol, hasAvailableDataWithLength length: UInt) {
        connection?.responseHasAvailableData(self)
    }
    
    func task(_ task: MCSProxyTask_Protocol, didAbortWithError error: NSError?) {
        connection?.responseDidAbort(self)
        if let server = connection?.mcs_server {
            server.delegate?.server(server, perform: task, failure: error ?? NSError(domain: "MCSProxyServer", code: -1))
        }
    }
    
    // MARK: - Chunked
    
    func contentLength() -> UInt64 {
        if task?.isPrepared == true {
            assert((task?.response?.totalLength ?? 0) != 0)
        }
        return UInt64(task?.response?.totalLength ?? 0)
    }
    
    func offset() -> UInt64 {
        return UInt64(task?.offset ?? 0)
    }
    
    func setOffset(_ offset: UInt64) { }
}

// MARK: - MCSProxyServerDelegate

@objc(MCSProxyServerDelegate)
public protocol MCSProxyServerDelegate: NSObjectProtocol {
    @objc(server:taskWithRequest:delegate:)
    func server(_ server: MCSProxyServer, taskWithRequest request: URLRequest, delegate: MCSProxyTaskDelegate) -> MCSProxyTask_Protocol
    
    @objc(server:performTask:failure:)
    func server(_ server: MCSProxyServer, perform task: MCSProxyTask_Protocol, failure error: Error)
}

// MARK: - MCSProxyServer

/// 本地代理服务器: 启动/停止内嵌 HTTP 服务器, 选择可用端口, 管理前后台后台任务与连接消亡时的自动停止。
@objc(MCSProxyServer)
public final class MCSProxyServer: NSObject, @unchecked Sendable {
    
    @objc public weak var delegate: MCSProxyServerDelegate?
    
    private var _running: Bool = false
    private var _serverURL: URL?
    private var localServer: MCSHTTPServer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var timer: MCSTimer?
    
    /// return 0 if the server is not running.
    @objc public var port: UInt16 {
        return localServer?.listeningPort() ?? 0
    }
    
    @objc(isRunning)
    public var running: Bool {
        return _running
    }
    
    @objc public var serverURL: URL {
        return _serverURL ?? URL(string: "http://127.0.0.1:0")!
    }
    
    @objc public override init() {
        super.init()
        backgroundTask = .invalid
        NotificationCenter.default.addObserver(self, selector: #selector(applicationWillEnterForeground(_:)), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDidEnterBackground(_:)), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(httpConnectionDidDie(_:)), name: NSNotification.Name(HTTPConnectionDidDieNotification), object: nil)
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    @objc public func start() {
        _running = true
        if _serverURL == nil {
            let server = MCSHTTPServer(proxyServer: self)
            server.setConnectionClass(MCSHTTPConnection.self)
            server.setType("_http._tcp")
            localServer = server
            
            var port: UInt16 = 2000
            for _ in 0..<10 {
                server.setPort(port)
                if _start(nil) {
                    _serverURL = URL(string: "http://127.0.0.1:\(port)")
                    break
                }
                port += UInt16(arc4random() % 1000 + 1)
            }
        }
        else {
            _ = _start(nil)
        }
    }
    
    @objc public func stop() {
        _running = false
        _stop()
    }
    
    func task(with request: URLRequest, delegate: MCSProxyTaskDelegate) -> MCSProxyTask_Protocol? {
        return self.delegate?.server(self, taskWithRequest: request, delegate: delegate)
    }
    
    // MARK: - Notifications
    
    @objc private func applicationDidEnterBackground(_ note: Notification) {
        beginBackgroundTask()
    }
    
    @objc private func applicationWillEnterForeground(_ note: Notification) {
        if _running {
            _ = _start(nil)
        }
        endBackgroundTaskIfNeeded()
    }
    
    @objc private func httpConnectionDidDie(_ note: Notification) {
        timer?.invalidate()
        let t = MCSTimer(queue: .main, start: 1.0, interval: 0, repeats: false) { [weak self] timer in
            guard let self = self else { return }
            if self.localServer?.getIsRunning() == true,
               UIApplication.shared.applicationState == .background,
               self.localServer?.numberOfHTTPConnections() == 0 {
                self._stop()
            }
            timer.invalidate()
            self.timer = nil
        }
        timer = t
        t.resume()
    }
    
    // MARK: - Private
    
    @discardableResult
    private func _start(_ errorPtr: NSErrorPointer) -> Bool {
        guard let localServer = localServer else { return false }
        if localServer.getIsRunning() && localServer.numberOfHTTPConnections() == 0 {
            _stop()
        }
        do {
            try localServer.start()
            return true
        } catch {
            errorPtr?.pointee = error as NSError
            return false
        }
    }
    
    private func _stop() {
        timer?.invalidate()
        timer = nil
        localServer?.stop()
        endBackgroundTaskIfNeeded()
    }
    
    private func beginBackgroundTask() {
        endBackgroundTaskIfNeeded()
        if UIApplication.shared.applicationState == .background {
            backgroundTask = UIApplication.shared.beginBackgroundTask(expirationHandler: { [weak self] in
                self?.endBackgroundTaskIfNeeded()
            })
        }
    }
    
    private func endBackgroundTaskIfNeeded() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }
}
