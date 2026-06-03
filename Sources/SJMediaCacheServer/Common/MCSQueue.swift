//
//  MCSQueue.swift
//  Pods
//
//  Created by 畅三江 on 2020/7/14.
//
//  说明: 由原 MCSQueue.h / MCSQueue.m 转换而来。
//  忠实保留原始 GCD 串行队列语义:
//    - 单一串行队列保护所有可变状态;
//    - mcs_queue_sync 通过 dispatch_queue_set_specific 检测"当前是否已在该队列", 若是则直接执行 block 以避免死锁;
//    - mcs_queue_async 异步派发。
//

import Foundation

// 队列标识 key, 用于检测当前是否处于 mcs 串行队列上。
private let mQueueKey = DispatchSpecificKey<Void>()

// mcs 串行队列。一旦 mcs_queue_init() 调用后即被赋值且不再变更, 因此使用 nonisolated(unsafe) 修饰。
nonisolated(unsafe) private var mQueue: DispatchQueue! = nil

private let mQueueOnce: Void = {
    let queue = mcs_dispatch_queue_create("queue.SJMediaCacheServer", DispatchQueue.Attributes())
    queue.setSpecific(key: mQueueKey, value: ())
    mQueue = queue
}()

/// 初始化 mcs 串行队列(只会真正初始化一次)。
public func mcs_queue_init() {
    _ = mQueueOnce
}

/// 在 mcs 串行队列上同步执行。
/// 若调用方已处于该队列上, 则直接执行 block 以避免死锁。
public func mcs_queue_sync(_ block: () -> Void) {
    mcs_queue_init()
    if DispatchQueue.getSpecific(key: mQueueKey) != nil {
        block()
    } else {
        mQueue.sync(execute: block)
    }
}

/// 在 mcs 串行队列上异步执行。
public func mcs_queue_async(_ block: @escaping @Sendable () -> Void) {
    mcs_queue_init()
    mQueue.async(execute: block)
}

/// 获取 mcs 串行队列。
public func mcs_queue() -> DispatchQueue {
    mcs_queue_init()
    return mQueue
}

