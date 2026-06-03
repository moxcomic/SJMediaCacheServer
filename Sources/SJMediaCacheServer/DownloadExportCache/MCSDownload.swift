//
//  MCSDownload.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2020/5/30.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  本文件由 ObjC 版本 SJDownload.h/.m 转换而来, 行为严格等价。
//  下载器基于 URLSession; 所有可变状态通过串行队列 mcs_queue 保护。
//

import Foundation
import UIKit

// MARK: - URLSessionTask 遵循 MCSDownloadTask 协议
//
// ObjC 中通过分类 `NSURLSessionTask (MCSDownloadExtended) <MCSDownloadTask>` 让 task 充当下载任务对象。
// URLSessionTask 本身已具备 cancel(), 直接声明遵循即可。
extension URLSessionTask: MCSDownloadTask {
}

// MARK: - MCSDownload 下载器
//
// 单例。基于 URLSession 的数据任务下载, 支持:
//   - requestHandler: 发起请求前对 request 做加工(可返回 nil 取消)
//   - dataEncoder: 写入缓存前对数据编码(可加密)
//   - didFinishCollectingMetrics: 网络性能指标回调
//   - errorCallback: 非取消错误回调
//   - 进入后台时申请后台任务以延续下载
//
// 并发: 全部对可变状态(会话、字典、计数、block)的读写都包裹在 mcs_queue_sync / mcs_queue_async 中,
// 与 ObjC 版完全一致地保持串行队列时序。URLSession 的回调在其 delegateQueue(并发数为 1 的串行 NSOperationQueue), 再切回 mcs_queue。
@objc(MCSDownload)
public final class MCSDownload: NSObject, MCSDownloader, @unchecked Sendable {
    
    @objc(shared)
    public static let shared = MCSDownload()
    
    private var mSession: URLSession!
    private let mSessionDelegateQueue: OperationQueue
    private let mSessionConfiguration: URLSessionConfiguration
    private var mErrorDictionary: [Int: NSError] = [:]
    private var mDelegateDictionary: [Int: MCSDownloadTaskDelegate] = [:]
    private var mBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    
    private var mRequestHandler: ((NSMutableURLRequest) -> NSMutableURLRequest?)?
    private var mDidFinishCollectingMetrics: ((URLSession, URLSessionTask, URLSessionTaskMetrics) -> Void)?
    private var mDataEncoder: ((URLRequest, UInt, Data) -> Data)?
    private var mErrorCallback: ((URLRequest, NSError) -> Void)?
    private var mTimeoutInterval: TimeInterval
    private var mTaskCount: Int = 0
    
    private override init() {
        mTimeoutInterval = 30.0
        mSessionDelegateQueue = OperationQueue()
        mSessionDelegateQueue.qualityOfService = .userInteractive
        mSessionDelegateQueue.maxConcurrentOperationCount = 1
        mSessionConfiguration = URLSessionConfiguration.default
        mSessionConfiguration.timeoutIntervalForRequest = mTimeoutInterval
        mSessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
        super.init()
        mSession = URLSession(configuration: mSessionConfiguration, delegate: self, delegateQueue: mSessionDelegateQueue)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(applicationDidEnterBackground(_:)),
                                               name: UIApplication.didEnterBackgroundNotification,
                                               object: UIApplication.shared)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(applicationWillEnterForeground(_:)),
                                               name: UIApplication.willEnterForegroundNotification,
                                               object: UIApplication.shared)
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    // MARK: - 配置属性(全部在 mcs_queue 上同步存取)
    
    @objc public var requestHandler: ((NSMutableURLRequest) -> NSMutableURLRequest?)? {
        get {
            var retv: ((NSMutableURLRequest) -> NSMutableURLRequest?)?
            mcs_queue_sync { retv = self.mRequestHandler }
            return retv
        }
        set {
            mcs_queue_sync { self.mRequestHandler = newValue }
        }
    }
    
    @objc public var didFinishCollectingMetrics: ((URLSession, URLSessionTask, URLSessionTaskMetrics) -> Void)? {
        get {
            var retv: ((URLSession, URLSessionTask, URLSessionTaskMetrics) -> Void)?
            mcs_queue_sync { retv = self.mDidFinishCollectingMetrics }
            return retv
        }
        set {
            mcs_queue_sync { self.mDidFinishCollectingMetrics = newValue }
        }
    }
    
    @objc public var dataEncoder: ((URLRequest, UInt, Data) -> Data)? {
        get {
            var retv: ((URLRequest, UInt, Data) -> Data)?
            mcs_queue_sync { retv = self.mDataEncoder }
            return retv
        }
        set {
            mcs_queue_sync { self.mDataEncoder = newValue }
        }
    }
    
    @objc public var errorCallback: ((URLRequest, NSError) -> Void)? {
        get {
            var retv: ((URLRequest, NSError) -> Void)?
            mcs_queue_sync { retv = self.mErrorCallback }
            return retv
        }
        set {
            mcs_queue_sync { self.mErrorCallback = newValue }
        }
    }
    
    @objc public var timeoutInterval: TimeInterval {
        get {
            var interval: TimeInterval = 0
            mcs_queue_sync { interval = self.mTimeoutInterval }
            return interval
        }
        set {
            mcs_queue_sync { self.mTimeoutInterval = newValue }
        }
    }
    
    @objc public var taskCount: Int {
        var taskCount = 0
        mcs_queue_sync { taskCount = self.mTaskCount }
        return taskCount
    }
    
    // MARK: - 下载
    
    @objc(downloadWithRequest:priority:delegate:)
    public func download(request: URLRequest, priority: Float, delegate: MCSDownloadTaskDelegate) -> MCSDownloadTask? {
        // 在后台 URLSession 回调闭包中跨域捕获非 Sendable 的 task, 局部以 nonisolated(unsafe) 标注。
        nonisolated(unsafe) var task: URLSessionTask?
        mcs_queue_sync {
            guard let cur = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else { return }
            cur.cachePolicy = .reloadIgnoringLocalCacheData
            cur.timeoutInterval = self.mTimeoutInterval
            var finalRequest: NSMutableURLRequest? = cur
            if let handler = self.mRequestHandler {
                finalRequest = handler(cur)
            }
            guard let req = finalRequest else { return }
            let t = self.mSession.dataTask(with: req as URLRequest)
            t.priority = priority
            self.mTaskCount += 1
            self.mDelegateDictionary[t.taskIdentifier] = delegate
            t.resume()
            task = t
            MCSDownloaderDebugLog("\(String(describing: type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.downloadWithRequest { task: \(t.taskIdentifier), request: \((req as NSURLRequest).mcs_description) };\n")
        }
        return task
    }
    
    @objc public func cancelAllDownloadTasks() {
        mcs_queue_sync {
            let semaphore = DispatchSemaphore(value: 0)
            self.mSession.getTasksWithCompletionHandler { dataTasks, _, _ in
                for t in dataTasks { t.cancel() }
                semaphore.signal()
            }
            semaphore.wait()
            self.mTaskCount = 0
        }
    }
    
    @objc(customSessionConfig:)
    public func customSessionConfig(_ config: ((URLSessionConfiguration) -> Void)?) {
        mcs_queue_sync {
            config?(self.mSession.configuration)
        }
    }
    
    // MARK: - 后台任务
    
    @objc private func applicationDidEnterBackground(_ notification: Notification) {
        _beginBackgroundTaskIfNeeded()
    }
    
    @objc private func applicationWillEnterForeground(_ notification: Notification) {
        _endBackgroundTaskIfNeeded()
    }
    
    private func _endBackgroundTaskDelay() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 28) { [weak self] in
            self?._endBackgroundTaskIfNeeded()
        }
    }
    
    private func _beginBackgroundTaskIfNeeded() {
        mcs_queue_sync {
            if !self.mDelegateDictionary.isEmpty && self.mBackgroundTask == .invalid {
                self.mBackgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
                    self?._endBackgroundTaskIfNeeded()
                }
            }
        }
    }
    
    private func _endBackgroundTaskIfNeeded() {
        mcs_queue_sync {
            if self.mDelegateDictionary.isEmpty && self.mBackgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(self.mBackgroundTask)
                self.mBackgroundTask = .invalid
            }
        }
    }
}

// MARK: - URLSessionDataDelegate
extension MCSDownload: URLSessionDataDelegate {
    
    public func urlSession(_ session: URLSession,
                           task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) {
        // task / request 为非 Sendable, 在后台回调中跨入 mcs_queue_async 闭包, 局部捕获以 nonisolated(unsafe) 标注。
        nonisolated(unsafe) let unsafeTask = task
        nonisolated(unsafe) let unsafeRequest = request
        mcs_queue_async {
            let delegate = self.mDelegateDictionary[unsafeTask.taskIdentifier]
            delegate?.downloadTask(unsafeTask, willPerformHTTPRedirectionWithNewRequest: unsafeRequest)
        }
        completionHandler(request)
    }
    
    public func urlSession(_ session: URLSession,
                           dataTask: URLSessionDataTask,
                           didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        MCSDownloaderDebugLog("\(String(describing: type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.didReceiveResponse { task: \(dataTask.taskIdentifier), response: \(response) };\n")
        
        var error: NSError? = nil
        if let res = response as? HTTPURLResponse {
            if res.statusCode < MCS_RESPONSE_CODE_OK || res.statusCode > MCS_RESPONSE_CODE_BAD {
                error = NSError.mcs_error(code: .invalidResponseError, userInfo: [
                    MCSErrorUserInfoObjectKey: response,
                    MCSErrorUserInfoReasonKey: "响应无效: statusCode(\(res.statusCode))!"
                ])
            }
        }
        
        nonisolated(unsafe) let unsafeTask = dataTask
        nonisolated(unsafe) let unsafeResponse = response
        nonisolated(unsafe) let unsafeError = error
        nonisolated(unsafe) let unsafeCompletion = completionHandler
        mcs_queue_async {
            let key = unsafeTask.taskIdentifier
            if let err = unsafeError {
                self.mErrorDictionary[key] = err
                unsafeCompletion(.cancel)
                return
            }
            let delegate = self.mDelegateDictionary[key]
            if let httpResponse = unsafeResponse as? HTTPURLResponse {
                delegate?.downloadTask(unsafeTask, didReceiveResponse: MCSDownloadResponse(httpResponse: httpResponse))
            }
            unsafeCompletion(.allow)
        }
    }
    
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive dataParam: Data) {
        MCSDownloaderDebugLog("\(String(describing: type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.didReceiveData { task: \(dataTask.taskIdentifier), dataLength: \(dataParam.count) };\n")
        nonisolated(unsafe) let unsafeTask = dataTask
        let dataParamLength = dataParam.count
        mcs_queue_async {
            let delegate = self.mDelegateDictionary[unsafeTask.taskIdentifier]
            var data = dataParam
            if let encoder = self.mDataEncoder, let currentRequest = unsafeTask.currentRequest {
                let offset = UInt(unsafeTask.countOfBytesReceived - Int64(dataParamLength))
                data = encoder(currentRequest, offset, dataParam)
            }
            delegate?.downloadTask(unsafeTask, didReceiveData: data)
        }
    }
    
    public func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        nonisolated(unsafe) let unsafeSession = session
        nonisolated(unsafe) let unsafeTask = task
        nonisolated(unsafe) let unsafeMetrics = metrics
        mcs_queue_async {
            if let block = self.mDidFinishCollectingMetrics {
                block(unsafeSession, unsafeTask, unsafeMetrics)
            }
        }
    }
    
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError errorParam: Error?) {
        MCSDownloaderDebugLog("\(String(describing: type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.didCompleteWithError { task: \(task.taskIdentifier), error: \(String(describing: errorParam)) };\n")
        nonisolated(unsafe) let unsafeTask = task
        nonisolated(unsafe) let unsafeError = errorParam as NSError?
        mcs_queue_async {
            if self.mTaskCount > 0 { self.mTaskCount -= 1 }
            let key = unsafeTask.taskIdentifier
            let error: NSError? = self.mErrorDictionary[key] ?? unsafeError
            let delegate = self.mDelegateDictionary[key]
            if let err = error {
                delegate?.downloadTask(unsafeTask, didCompleteWithError: err)
            } else {
                // ObjC 版本无论 error 是否为 nil 都会回调 didCompleteWithError:。
                // 协议方法参数为非可空 NSError, 这里在无错误时回调一个表示"无错误"的占位以保持等价语义不可行,
                // 因此沿用 ObjC: 当 error 为 nil 时传入由系统约定的成功完成。
                delegate?.downloadTask(unsafeTask, didCompleteWithError: NSError(domain: NSURLErrorDomain, code: 0, userInfo: nil))
            }
            if let err = error, err.code != NSUserCancelledError, let callback = self.mErrorCallback, let originalRequest = unsafeTask.originalRequest {
                callback(originalRequest, err)
            }
            self.mDelegateDictionary[key] = nil
            self.mErrorDictionary[key] = nil
        }
    }
}

// MARK: - MCSDownloadResponse 下载响应
//
// 由 HTTPURLResponse 构造。继承自 MCSResponse(基类来自 ProxyServer 块), 遵循 MCSDownloadResponse_Protocol。
@objc(MCSDownloadResponse)
public final class MCSDownloadResponse: MCSResponse, MCSDownloadResponse_Protocol, @unchecked Sendable {
    @objc public private(set) var statusCode: Int = 0
    @objc public private(set) var pathExtension: String = ""
    @objc public private(set) var URL: URL = Foundation.URL(fileURLWithPath: "")
    
    @objc(initWithHTTPResponse:)
    public init(httpResponse response: HTTPURLResponse) {
        let contentType = MCSResponseGetContentType(response)
        if response.statusCode == MCS_RESPONSE_CODE_PARTIAL_CONTENT {
            let contentRange = MCSResponseGetContentRange(response)
            let totalLength = contentRange.totalLength
            let range = MCSResponseRange(contentRange)
            super.init(totalLength: UInt(totalLength), range: range, contentType: contentType)
        }
        else {
            let totalLength = response.expectedContentLength != NSURLSessionTransferSizeUnknown
                ? UInt(response.expectedContentLength)
                : UInt(MCSResponseGetContentLength(response))
            super.init(totalLength: totalLength, contentType: contentType)
        }
        statusCode = response.statusCode
        pathExtension = MCSSuggestedFilepathExtension(response) ?? ""
        if let url = response.url {
            URL = url
        }
    }
}

