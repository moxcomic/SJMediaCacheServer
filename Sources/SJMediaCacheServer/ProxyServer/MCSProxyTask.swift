//
//  MCSProxyTask.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/2.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  代理任务: 把一个 HTTP 请求路由到 MCSAssetManager 的读取器(MCSAssetReader),
//  反复读取数据并通过 delegate 回报响应/可用数据/中断。
//

import Foundation

/// MCSProxyTask 协议的具体实现。
///
/// 注意: 协议 `MCSProxyTask` 因与本类同名, 在 Common 块中以 `MCSProxyTask_Protocol`
/// (保留 @objc(MCSProxyTask) 原名) 暴露; 本类保持原类名 `MCSProxyTask`。
///
/// 并发: 本类的读写时序由上游(MCSProxyServer / KTVCocoaHTTPServer 的连接队列)统一驱动,
/// 与 ObjC 版严格等价: 不在内部额外加锁, 忠实保留外部队列语义。
public final class MCSProxyTask: NSObject, MCSProxyTask_Protocol, MCSAssetReaderDelegate {
    
    public let request: URLRequest
    private weak var delegate: MCSProxyTaskDelegate?
    private var reader: MCSAssetReader?
    
    #if DEBUG
    private var startTime: UInt64 = 0
    #endif
    
    public init(request: URLRequest, delegate: MCSProxyTaskDelegate) {
        assert((request.url?.absoluteString.count ?? 0) != 0)
        
        self.request = request
        self.delegate = delegate
        super.init()
        
        #if DEBUG
        MCSProxyTaskDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.init { URL: \(String(describing: MCSURL.shared.url(withProxyURL: request.url!))), proxyURL: \(String(describing: request.url)), headers: \(String(describing: request.allHTTPHeaderFields)) };\n")
        #endif
    }
    
    public func prepare() {
        #if DEBUG
        MCSProxyTaskDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.prepare;\n")
        startTime = MCSStartTime()
        #endif
        
        reader = MCSAssetManager.shared.reader(withRequest: request, networkTaskPriority: 1.0, delegate: self)
        autoreleasepool {
            reader?.prepare()
        }
    }
    
    public func readData(ofLength length: UInt) -> Data? {
        #if DEBUG
        let offset = UInt64(reader?.offset ?? 0)
        #endif
        let data = reader?.readData(ofLength: length)
        #if DEBUG
        if let data = data, data.count != 0 {
            MCSProxyTaskDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.read { offset: \(offset), length: \(data.count) };\n")
            if reader?.status == .finished {
                MCSProxyTaskDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.done { after (\(MCSEndTime(startTime))) seconds };\n")
            }
        }
        #endif
        return data
    }
    
    public var offset: UInt {
        return reader?.offset ?? 0
    }
    
    public var response: MCSResponse_Protocol? {
        return reader?.response
    }
    
    public var isPrepared: Bool {
        switch reader?.status {
        case .unknown, .preparing, .aborted, .none:
            return false
        case .readyToRead, .finished:
            return true
        @unknown default:
            return false
        }
    }
    
    public var isDone: Bool {
        return reader?.status == .finished
    }
    
    public func close() {
        #if DEBUG
        MCSProxyTaskDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.close { after (\(MCSEndTime(startTime))) seconds };\n\n")
        #endif
        reader?.abort(with: nil)
    }
    
    // MARK: - MCSAssetReaderDelegate
    
    public func reader(_ reader: MCSAssetReader, didReceiveResponse response: MCSResponse_Protocol) {
        if reader.status != .aborted {
            delegate?.task(self, didReceiveResponse: response)
        }
    }
    
    public func reader(_ reader: MCSAssetReader, hasAvailableDataWithLength length: UInt) {
        if reader.status != .aborted {
            delegate?.task(self, hasAvailableDataWithLength: length)
        }
    }
    
    public func reader(_ reader: MCSAssetReader, didAbortWithError error: NSError?) {
        #if DEBUG
        MCSProxyTaskErrorLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.error { error: \(String(describing: error)) };\n\n")
        #endif
        delegate?.task(self, didAbortWithError: error)
    }
}

