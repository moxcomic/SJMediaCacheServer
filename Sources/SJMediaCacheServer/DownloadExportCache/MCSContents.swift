//
//  MCSContents.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/7/7.
//
//  本文件由 ObjC 版本 MCSContents.h/.m 转换而来, 行为严格等价。
//  以同步阻塞方式从网络拉取一段完整数据(供解析等内部场景使用)。
//

import Foundation

// MARK: - MCSContents 同步下载助手
//
// 通过 MCSDownload 发起下载, 使用信号量等待完成后返回完整数据。
// request 方法本身异步: 在全局并发队列上同步拉取后回调 completionHandler。
@objc(MCSContents)
public final class MCSContents: NSObject, MCSDownloadTaskDelegate, @unchecked Sendable {
    
    private var _semaphore: DispatchSemaphore!
    private let _m: NSMutableData = NSMutableData()
    private var _error: NSError?
    private var _willPerformHTTPRedirection: ((URLRequest) -> Void)?
    
    @objc(request:networkTaskPriority:willPerformHTTPRedirection:completed:)
    public static func request(_ request: URLRequest,
                               networkTaskPriority: Float,
                               willPerformHTTPRedirection block: ((URLRequest) -> Void)?,
                               completed completionHandler: @escaping (Data?, Error?) -> Void) {
        // 非 Sendable 的 block / completionHandler 跨入全局队列闭包, 局部以 nonisolated(unsafe) 标注。
        // request 为 Sendable 类型(URLRequest), 直接捕获即可。
        let unsafeRequest = request
        nonisolated(unsafe) let unsafeBlock = block
        nonisolated(unsafe) let unsafeCompletion = completionHandler
        DispatchQueue.global().async {
            autoreleasepool {
                var error: NSError? = nil
                let data = MCSContents.dataWithContents(of: unsafeRequest,
                                                        networkTaskPriority: networkTaskPriority,
                                                        error: &error,
                                                        willPerformHTTPRedirection: unsafeBlock)
                unsafeCompletion(data, error)
            }
        }
    }
    
    private static func dataWithContents(of request: URLRequest,
                                         networkTaskPriority: Float,
                                         error: inout NSError?,
                                         willPerformHTTPRedirection block: ((URLRequest) -> Void)?) -> Data? {
        let contents = MCSContents(contentsOf: request,
                                   networkTaskPriority: networkTaskPriority,
                                   error: &error,
                                   willPerformHTTPRedirection: block)
        return contents != nil ? (contents!._m as Data) : nil
    }
    
    private init?(contentsOf request: URLRequest,
                  networkTaskPriority: Float,
                  error: inout NSError?,
                  willPerformHTTPRedirection block: ((URLRequest) -> Void)?) {
        super.init()
        _willPerformHTTPRedirection = block
        _ = MCSDownload.shared.download(request: request, priority: networkTaskPriority, delegate: self)
        _semaphore = DispatchSemaphore(value: 0)
        _semaphore.wait()
        if let e = _error {
            error = e
        }
    }
    
    // MARK: - MCSDownloadTaskDelegate
    
    public func downloadTask(_ task: MCSDownloadTask, willPerformHTTPRedirectionWithNewRequest request: URLRequest) {
        _willPerformHTTPRedirection?(request)
    }
    
    public func downloadTask(_ task: MCSDownloadTask, didReceiveResponse response: MCSDownloadResponse_Protocol) {
    }
    
    public func downloadTask(_ task: MCSDownloadTask, didReceiveData data: Data) {
        _m.append(data)
    }
    
    public func downloadTask(_ task: MCSDownloadTask, didCompleteWithError error: NSError?) {
        // 与 ObjC 基线一致: 直接赋值 error(成功完成时为 nil)。
        _error = error
        _semaphore.signal()
    }
}
