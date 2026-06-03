//
//  MCSReadwrite.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2021/7/19.
//
//  说明: 由原 MCSReadwrite.h / MCSReadwrite.m 转换而来。
//  读写引用计数基类。所有对计数的访问均在 mcs 串行队列上完成, 保证线程安全。
//

import Foundation

@objc(MCSReadwrite)
public class MCSReadwrite: NSObject, MCSReadwriteReference {

    // 受 mcs 串行队列保护的可变状态。
    private var mReadwriteCount: Int = 0

    public override init() {
        super.init()
    }

    /// 读写引用计数(KVO 可观察)。读取在 mcs 串行队列上完成。
    @objc public var readwriteCount: Int {
        var readwriteCount = 0
        mcs_queue_sync {
            readwriteCount = self.mReadwriteCount
        }
        return readwriteCount
    }

    @objc public func readwriteRetain() {
        mcs_queue_sync {
            self.mReadwriteCount += 1
            self.readwriteCountDidChange(self.mReadwriteCount)
        }
    }

    @objc public func readwriteRelease() {
        mcs_queue_sync {
            if self.mReadwriteCount > 0 {
                self.mReadwriteCount -= 1
                self.readwriteCountDidChange(self.mReadwriteCount)
            }
        }
    }

    // MARK: - 子类 Hook

    /// 计数变更钩子(子类重写)。调用时处于 mcs 串行队列上。
    @objc public func readwriteCountDidChange(_ count: Int) {}
}

