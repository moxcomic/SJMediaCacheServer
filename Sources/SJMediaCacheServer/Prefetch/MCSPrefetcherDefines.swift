//
//  MCSPrefetcherDefines.swift
//  Pods
//
//  Created by BlueDancer on 2020/6/11.
//
//  预加载相关的协议定义。
//  说明: 这些协议由门面类 SJMediaCacheServer / MCSPrefetcherManager 使用,
//        且 ObjC 消费方可能引用, 因此用 @objc 暴露并保留原 ObjC 协议名与选择器。
//

import Foundation

/// 预加载器协议。一个 MCSPrefetcher 表示一次具体的预加载实现(FILE / HLS)。
@objc(MCSPrefetcher)
public protocol MCSPrefetcher: NSObjectProtocol {
    @objc var delegate: MCSPrefetcherDelegate? { get }
    @objc var delegateQueue: DispatchQueue? { get }

    @objc func prepare()
    @objc func close()

    @objc var progress: Float { get }
}

/// 预加载器回调协议。回调在 prefetcher 的 delegateQueue 上派发。
@objc(MCSPrefetcherDelegate)
public protocol MCSPrefetcherDelegate: NSObjectProtocol {
    @objc func prefetcher(_ prefetcher: MCSPrefetcher, progressDidChange progress: Float)
    @objc func prefetcher(_ prefetcher: MCSPrefetcher, didCompleteWithError error: Error?)
}

/// 预加载任务句柄。对外返回, 用于取消与观察。
@objc(MCSPrefetchTask)
public protocol MCSPrefetchTask: NSObjectProtocol {
    @objc var preloadSize: UInt { get }
    @objc var URL: URL { get }
    @objc var startedExecuteBlock: ((MCSPrefetchTask) -> Void)? { get set }
    @objc func cancel()
}

