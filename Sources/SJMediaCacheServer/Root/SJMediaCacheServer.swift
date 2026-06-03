//
//  SJMediaCacheServer.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/5/30.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  Github: https://github.com/changsanjiang/SJMediaCacheServer.git
//
//  QQGroup: 930508201
//
//  说明: 门面单例。本类是对外主入口, 负责:
//   - 代理 URL 生成 (playbackURLWithURL:)
//   - 激活/停止缓存服务 (setActive:)
//   - 转发到各管理器单例的配置与缓存控制 (Prefetch / Request / Convert / Log / Cache / Export)
//   - 作为 MCSProxyServer 的代理, 创建 MCSProxyTask 并在任务失败时发出通知
//
//  并发说明:
//   本类绝大多数方法只是把调用透传给已经各自做了线程保护(串行队列/锁)的管理器单例,
//   本身几乎不持有可变状态, 唯一持有的 `server` 在 init 内创建并保持不变。
//   按 ObjC 基线, 本类对外方法可在任意线程调用; 各管理器内部自行保证线程安全。
//   `MCSProxyServerDelegate` 回调发生在代理服务器的 socket 队列, 这里只做无状态的工厂创建与通知派发。
//

import Foundation

// MARK: - 通知常量

/// MCSPlayBackRequestTaskDidFailedNotification:
///     播放请求失败时通过该通知派发。
///     一个播放项可能存在多个请求任务, 因此该通知可能被多次发送。
/// MCSPlayBackRequestURLUserInfoKey:
///     该 key 下携带请求 URL, 类型为 URL。
/// MCSPlayBackRequestFailureUserInfoKey:
///     该 key 下携带请求错误, 类型为 NSError。
public let MCSPlayBackRequestTaskDidFailedNotification: NSNotification.Name = NSNotification.Name("MCSPlayBackRequestTaskDidFailedNotification")
public let MCSPlayBackRequestURLUserInfoKey: String = "MCSPlayBackRequestURLUserInfoKey"
public let MCSPlayBackRequestFailureUserInfoKey: String = "MCSPlayBackRequestFailureUserInfoKey"

// MARK: - SJMediaCacheServer 门面单例

@objc(SJMediaCacheServer)
public final class SJMediaCacheServer: NSObject, @unchecked Sendable {
    
    /// 单例。与 ObjC 的 `+ (instancetype)shared` 选择器一致。
    @objc(shared)
    public static let shared = SJMediaCacheServer()
    
    private let server: MCSProxyServer
    
    private override init() {
        // 先初始化串行队列基础设施
        mcs_queue_init()
        
        server = MCSProxyServer()
        super.init()
        
        server.delegate = self
        server.start()
        
        MCSURL.shared.serverURL = server.serverURL
        
        // 默认的资源唯一标识解析: 去掉 query 部分。
        // URL 参数不固定时, 业务方可通过 resolveAssetIdentifier 覆盖该实现。
        MCSURL.shared.resolveAssetIdentifier = { url in
            var retv = url.absoluteString
            if let query = url.query, !query.isEmpty {
                let dropCount = query.count + 1 // 1 表示 '?' 的长度
                retv = String(retv.dropLast(dropCount))
            }
            return retv
        }
    }
    
    /// 将原始 URL 转换为播放地址。
    ///
    /// - Parameter url: 引用某个媒体资源的 URL。
    /// - Returns: 可能返回 HTTP 代理 URL; 当代理服务未运行时, 返回参数本身的 URL。URL 为 nil 时返回 nil。
    @objc(playbackURLWithURL:)
    public func playbackURL(with url: URL?) -> URL? {
        guard let url = url else { return nil }
        
        if url.isFileURL {
            return url
        }
        
        if !server.running {
            server.start()
        }
        
        // 代理 URL
        if server.running {
            return MCSURL.shared.proxyURL(with: url)
        }
        
        // 参数 URL
        return url
    }
    
    /// 服务是否处于激活(运行)状态。getter 选择器为 isActive, 与 ObjC 一致。
    @objc(isActive)
    public var isActive: Bool {
        return server.running
    }
    
    /// App 进入后台后, 当所有链接关闭时 `CacheServer` 将会停止服务。请在播放时激活 `CacheServer`。
    @objc(setActive:)
    public func setActive(_ active: Bool) {
        if active {
            server.start()
        } else {
            server.stop()
        }
    }
}

// MARK: - MCSProxyServerDelegate

extension SJMediaCacheServer: MCSProxyServerDelegate {
    
    public func server(_ server: MCSProxyServer, taskWithRequest request: URLRequest, delegate: MCSProxyTaskDelegate) -> MCSProxyTask_Protocol {
        return MCSProxyTask(request: request, delegate: delegate)
    }
    
    public func server(_ server: MCSProxyServer, perform task: MCSProxyTask_Protocol, failure error: Error) {
        var userInfo = [String: Any]()
        let proxyURL = task.request.url
        if let proxyURL = proxyURL {
            let url = MCSURL.shared.url(withProxyURL: proxyURL)
            userInfo[MCSPlayBackRequestURLUserInfoKey] = url
        }
        userInfo[MCSPlayBackRequestFailureUserInfoKey] = error
        
        NotificationCenter.default.post(name: MCSPlayBackRequestTaskDidFailedNotification,
                                        object: nil,
                                        userInfo: userInfo)
    }
}

// MARK: - Prefetch (预加载)

extension SJMediaCacheServer {
    
    /// 同一时刻可并发执行的预加载任务上限。默认值为 1。
    @objc public var maxConcurrentPrefetchCount: Int {
        get { MCSPrefetcherManager.shared.maxConcurrentPrefetchCount }
        set { MCSPrefetcherManager.shared.maxConcurrentPrefetchCount = newValue }
    }
    
    /// 预加载指定资源的全部数据。
    ///
    /// - Returns: 用于取消当前预加载的任务。URL 为 nil 时返回 nil。
    @objc(prefetchWithURL:progress:completed:)
    public func prefetch(with url: URL?,
                         progress progressBlock: ((Float) -> Void)?,
                         completed completionBlock: ((Error?) -> Void)?) -> MCSPrefetchTask? {
        guard let url = url else { return nil }
        return MCSPrefetcherManager.shared.prefetch(with: url, progress: progressBlock, completed: completionBlock)
    }
    
    /// 预加载指定大小(字节)的数据。资源以低优先级下载。
    ///
    /// - Returns: 用于取消当前预加载的任务。URL 为 nil 时返回 nil。
    @objc(prefetchWithURL:preloadSize:)
    public func prefetch(with url: URL?, preloadSize: UInt) -> MCSPrefetchTask? {
        guard let url = url else { return nil }
        return MCSPrefetcherManager.shared.prefetch(with: url, preloadSize: preloadSize)
    }
    
    /// 预加载指定大小(字节)的数据, 并提供进度与完成回调。资源以低优先级下载。
    ///
    /// - Returns: 用于取消当前预加载的任务。URL 为 nil 时返回 nil。
    @objc(prefetchWithURL:preloadSize:progress:completed:)
    public func prefetch(with url: URL?,
                         preloadSize: UInt,
                         progress progressBlock: ((Float) -> Void)?,
                         completed completionBlock: ((Error?) -> Void)?) -> MCSPrefetchTask? {
        guard let url = url else { return nil }
        return MCSPrefetcherManager.shared.prefetch(with: url, preloadSize: preloadSize, progress: progressBlock, completed: completionBlock)
    }
    
    /// 预加载指定数量的文件。HLS 媒体通常包含多个 ts 文件, 可指定需要预加载的文件个数。
    ///
    /// - Returns: 用于取消当前预加载的任务。URL 为 nil 时返回 nil。
    @objc(prefetchWithURL:numberOfPreloadedFiles:progress:completed:)
    public func prefetch(with url: URL?,
                         numberOfPreloadedFiles num: UInt,
                         progress progressBlock: ((Float) -> Void)?,
                         completed completionBlock: ((Error?) -> Void)?) -> MCSPrefetchTask? {
        guard let url = url else { return nil }
        return MCSPrefetcherManager.shared.prefetch(with: url, numberOfPreloadedFiles: num, progress: progressBlock, completed: completionBlock)
    }
    
    /// 取消所有排队与执行中的预加载任务。
    @objc(cancelAllPrefetchTasks)
    public func cancelAllPrefetchTasks() {
        MCSPrefetcherManager.shared.cancelAllPrefetchTasks()
    }
}

// MARK: - Request (请求)

extension SJMediaCacheServer {
    
    /// 为下载请求添加请求头或做一些其他事情。下载服务创建新的下载任务时会调用该 block。
    @objc public var requestHandler: ((NSMutableURLRequest) -> NSMutableURLRequest?)? {
        get { MCSDownload.shared.requestHandler }
        set { MCSDownload.shared.requestHandler = newValue }
    }
    
    /// 为某个资源数据请求设置请求头的值。
    ///
    /// - Parameters:
    ///   - url: 引用某个媒体资源的 URL。
    ///   - value: 请求头字段的新值; 若字段已存在, 旧值会被替换。
    ///   - field: 要设置的请求头字段名。按 HTTP RFC, 字段名大小写不敏感。
    ///   - type: 资源中某部分内容的数据类型。例如 MCSDataTypeHLSPlaylist 表示为 m3u8 播放列表文件的请求设置请求头。
    // 参数 type 为 MCSDataType(OptionSet), 无法表达为 @objc, 故本方法为 Swift 原生 API。
    public func assetURL(_ url: URL?, setValue value: String?, forHTTPAdditionalHeaderField field: String, ofType type: MCSDataType) {
        guard let url = url else { return }
        let asset = MCSAssetManager.shared.asset(with: url)
        asset?.configuration.setValue(value, forHTTPAdditionalHeaderField: field, ofType: type)
    }
    
    /// 随资源数据请求一并发送的附加请求头字典。
    ///
    /// 注意: 这些请求头仅在请求中尚未存在时才会被加入。
    // 参数 type 为 MCSDataType(OptionSet), 无法表达为 @objc, 故本方法为 Swift 原生 API。
    public func assetURL(_ url: URL?, httpAdditionalHeadersForDataRequestsOfType type: MCSDataType) -> [String: String]? {
        guard let url = url else { return nil }
        let asset = MCSAssetManager.shared.asset(with: url)
        return asset?.configuration.HTTPAdditionalHeaders(forDataRequestsOfType: type)
    }
    
    /// 自定义 URLSessionConfiguration。
    /// - Parameter config: 待自定义的配置。
    @objc(customSessionConfig:)
    public func customSessionConfig(_ config: ((URLSessionConfiguration) -> Void)?) {
        MCSDownload.shared.customSessionConfig(config)
    }
}

// MARK: - Convert (转换)

extension SJMediaCacheServer {
    
    /// 在该 block 中访问网络指标。可能不在主线程执行。
    @objc public var didFinishCollectingMetrics: ((URLSession, URLSessionTask, URLSessionTaskMetrics) -> Void)? {
        get { MCSDownload.shared.didFinishCollectingMetrics }
        set { MCSDownload.shared.didFinishCollectingMetrics = newValue }
    }
    
    /// 解析 URL 所引用资源的唯一标识符。
    ///
    /// 资源标识符代表一个唯一资源。当不同 URL 引用同一资源时, 可在 block 中返回相同的标识符。
    /// 该标识符用于标识本地缓存; 相同的标识符引用相同的缓存。
    // 闭包类型携带 @Sendable 且返回可空字符串, 故为 Swift 原生 API(不暴露 @objc)。
    public var resolveAssetIdentifier: (@Sendable (URL) -> String?)? {
        get { MCSURL.shared.resolveAssetIdentifier }
        set { MCSURL.shared.resolveAssetIdentifier = newValue }
    }
    
    /// 对接收到的数据进行编码。下载服务接收到数据时会调用该 block, 可在其中对数据进行编码(加密)操作。
    @objc public var writeDataEncoder: ((URLRequest, UInt, Data) -> Data)? {
        get { MCSDownload.shared.dataEncoder }
        set { MCSDownload.shared.dataEncoder = newValue }
    }
    
    /// 对读取的数据进行解码。读取器读取数据时会调用该 block, 可在其中对数据进行解码操作。
    @objc public var readDataDecoder: ((URLRequest, UInt, Data) -> Data)? {
        get { MCSAssetManager.shared.readDataDecoder }
        set { MCSAssetManager.shared.readDataDecoder = newValue }
    }
}

// MARK: - Log (日志)

extension SJMediaCacheServer {
    
    /// 是否开启控制台日志, 仅在 DEBUG 模式有效; release 模式不会产生任何日志。
    /// 为 true 时, 日志会输出到控制台。默认值为 false。getter 选择器为 isEnabledConsoleLog。
    @objc(isEnabledConsoleLog)
    public var isEnabledConsoleLog: Bool {
        get { MCSLogger.shared.isEnabledConsoleLog }
        set { MCSLogger.shared.isEnabledConsoleLog = newValue }
    }
    
    /// 设置日志选项, 以输出更详细的日志。默认值为 MCSLogOptionDefault。
    // MCSLogOptions 为 OptionSet(位掩码), 无法表达为 @objc, 故为 Swift 原生 API。
    public var logOptions: MCSLogOptions {
        get { MCSLogger.shared.options }
        set { MCSLogger.shared.options = newValue }
    }
    
    /// 日志级别。
    @objc public var logLevel: MCSLogLevel {
        get { MCSLogger.shared.level }
        set { MCSLogger.shared.level = newValue }
    }
}

// MARK: - Cache (缓存)

extension SJMediaCacheServer {
    
    /// 缓存应保存的资源个数上限。为 0 时无个数限制, 默认值为 0。
    /// 这并非严格限制——超限时, 缓存中的某个资源可能被立即、稍后或永不删除, 取决于该资源的使用细节。
    @objc public var cacheCountLimit: UInt {
        get { MCSAssetCacheManager.shared.cacheCountLimit }
        set { MCSAssetCacheManager.shared.cacheCountLimit = newValue }
    }
    
    /// 资源在缓存中保留的最长时间(秒)。为 0 时无过期限制, 默认值为 0。
    @objc public var maxDiskAgeForCache: TimeInterval {
        get { MCSAssetCacheManager.shared.maxDiskAgeForCache }
        set { MCSAssetCacheManager.shared.maxDiskAgeForCache = newValue }
    }
    
    /// 磁盘缓存的最大大小(字节)。为 0 时无大小限制, 默认值为 0。
    @objc public var maxDiskSizeForCache: UInt {
        get { MCSAssetCacheManager.shared.maxDiskSizeForCache }
        set { MCSAssetCacheManager.shared.maxDiskSizeForCache = newValue }
    }
    
    /// 设备应预留的最小可用磁盘空间(字节)。当设备可用磁盘空间小于等于该值时, 会删除部分资源。
    /// 为 0 时无磁盘空间限制, 默认值为 0。
    @objc public var reservedFreeDiskSpace: UInt {
        get { MCSAssetCacheManager.shared.reservedFreeDiskSpace }
        set { MCSAssetCacheManager.shared.reservedFreeDiskSpace = newValue }
    }
    
    /// 可被删除的缓存所占用的大小(不含受保护缓存)。
    @objc public var countOfBytesRemovableCaches: UInt64 {
        return MCSAssetCacheManager.shared.countOfBytesRemovableCaches
    }
    
    /// 删除指定 URL 的缓存。若该资源缓存受保护, 则不会被删除。
    @objc(removeCacheForURL:)
    public func removeCache(for url: URL) -> Bool {
        return MCSAssetCacheManager.shared.removeCache(withURL: url)
    }
    
    /// 删除所有未受保护的资源缓存。受保护的缓存不会被删除。
    /// 该方法可能阻塞调用线程, 直到文件删除完成。
    @objc(removeAllRemovableCaches)
    public func removeAllRemovableCaches() {
        MCSPrefetcherManager.shared.cancelAllPrefetchTasks()
        MCSAssetCacheManager.shared.removeAllRemovableCaches()
    }
    
    /// 指定 URL 的资源是否已完整存储。
    @objc(isStoredForURL:)
    public func isStored(for url: URL?) -> Bool {
        guard let url = url else { return false }
        return MCSAssetManager.shared.isAssetStored(forURL: url)
    }
}

// MARK: - Export (导出)
//
// export 与 prefetch 有何区别?
//   MCSAssetExporterManager 管理导出的资源。
//   MCSAssetCacheManager 管理播放过程中产生的缓存以及预加载的资源。
//   因此, 若要删除一个导出的资源, 必须通过 MCSAssetExporterManager 删除。

extension SJMediaCacheServer {
    
    /// 注册一个观察者以监听导出相关事件。
    /// 你无需手动注销观察者; 若你忘记或无法移除观察者, 管理器会自动移除它。
    @objc(registerExportObserver:)
    public func registerExportObserver(_ observer: MCSAssetExportObserver) {
        MCSAssetExporterManager.shared.registerObserver(observer)
    }
    
    /// 移除监听。
    /// 你无需手动注销观察者; 若你忘记或无法移除观察者, 管理器会自动移除它。
    @objc(removeExportObserver:)
    public func removeExportObserver(_ observer: MCSAssetExportObserver) {
        MCSAssetExporterManager.shared.removeObserver(observer)
    }
    
    /// 同一时刻可并发执行的导出任务上限。默认值为 1。
    /// 实际上它是 `maxConcurrentPrefetchCount` 的变体, 会间接设置 `maxConcurrentPrefetchCount`。
    @objc public var maxConcurrentExportCount: Int {
        get { MCSAssetExporterManager.shared.maxConcurrentExportCount }
        set { MCSAssetExporterManager.shared.maxConcurrentExportCount = newValue }
    }
    
    /// 所有导出器。
    @objc public var allExporters: [MCSAssetExporter_Protocol]? {
        return MCSAssetExporterManager.shared.allExporters
    }

    /// 按状态掩码查询导出器。
    // 参数 mask 为 OptionSet, 无法表达为 @objc, 故为 Swift 原生 API。
    public func exports(for mask: MCSAssetExportStatusQueryMask) -> [MCSAssetExporter_Protocol]? {
        return MCSAssetExporterManager.shared.exports(forMask: mask)
    }
    
    /// 获取指定 URL 的导出器, 不存在时会创建。
    @objc(exportAssetWithURL:)
    public func exportAsset(with url: URL) -> MCSAssetExporter_Protocol? {
        return exportAsset(with: url, resumes: false)
    }
    
    /// 获取指定 URL 的导出器, 不存在时会创建。
    /// - Parameter resumes: 为 true 时立即恢复(开始)导出。
    @objc(exportAssetWithURL:resumes:)
    public func exportAsset(with url: URL, resumes: Bool) -> MCSAssetExporter_Protocol? {
        let exporter = MCSAssetExporterManager.shared.exportAsset(withURL: url)
        if resumes {
            exporter?.resume()
        }
        return exporter
    }
    
    /// 当前导出状态。
    @objc(exportStatusWithURL:)
    public func exportStatus(with url: URL) -> MCSAssetExportStatus {
        return MCSAssetExporterManager.shared.status(withURL: url)
    }
    
    /// 当前导出进度。
    @objc(exportProgressWithURL:)
    public func exportProgress(with url: URL) -> Float {
        return MCSAssetExporterManager.shared.progress(withURL: url)
    }
    
    /// 将缓存同步到导出器(同步进度)。
    @objc(synchronizeForExporterWithAssetURL:)
    public func synchronizeForExporter(withAssetURL url: URL) {
        MCSAssetExporterManager.shared.synchronizeForExporter(withAssetURL: url)
    }
    
    /// 同步内存中所有导出器的进度。
    @objc(synchronizeForExporters)
    public func synchronizeForExporters() {
        MCSAssetExporterManager.shared.synchronize()
    }
    
    /// 返回所有导出资源占用的缓存大小。
    @objc public var countOfBytesAllExportedAssets: UInt64 {
        return MCSAssetExporterManager.shared.countOfBytesAllExportedAssets
    }
    
    /// 删除指定 URL 的导出资源。
    @objc(removeExportAssetWithURL:)
    public func removeExportAsset(with url: URL) {
        MCSAssetExporterManager.shared.removeAsset(withURL: url)
    }
    
    /// 删除所有导出资源。
    @objc(removeAllExportAssets)
    public func removeAllExportAssets() {
        MCSAssetExporterManager.shared.removeAllAssets()
    }
}

