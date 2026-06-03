//
//  MCSAssetContent.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2021/7/19.
//
//  说明: 由 MCSAssetContent.h / MCSAssetContent.m 转换而来。
//  `MCSAssetContent` 协议与同名类冲突, 协议改名为 `MCSAssetContent_Protocol`,
//  实现类保持原名 `MCSAssetContent` (本文件)。
//
//  并发: 严格保持原实现 —— 所有可变状态 (mLength / mWriter / mReader / mObservers)
//  均在 `mcs_queue` 串行队列上访问, 使用 mcs_queue_sync / mcs_queue_async。
//  非 Sendable 的局部值通过队列闭包内捕获实现跨域 (与原 GCD 语义一致)。
//

import Foundation

/// 封装单个缓存文件片段的读写 (对应 ObjC 类 MCSAssetContent)。
///
/// 继承 MCSReadwrite 以支持读写引用计数; 支持在资源内任意起始偏移读写, 以满足 Range 请求。
public class MCSAssetContent: MCSReadwrite, MCSAssetContent_Protocol, @unchecked Sendable {
    private let mFilepath: String
    private var mLength: UInt64
    private let mStartPositionInAsset: UInt64
    private var mObservers: NSHashTable<AnyObject>? = nil

    private var mWriter: FileHandle? = nil
    private var mReader: FileHandle? = nil

    /// 用于已存在的文件。
    /// - Parameter position: 不是文件偏移量, 是该内容在整个资源中的位置。
    public init(filepath: String, startPositionInAsset position: UInt64, length: UInt64) {
        mFilepath = filepath
        mStartPositionInAsset = position
        mLength = length
        super.init()
    }

    /// 用于新创建的文件。
    public convenience init(filepath: String, startPositionInAsset position: UInt64) {
        self.init(filepath: filepath, startPositionInAsset: position, length: 0)
    }

    public override var description: String {
        nonisolated(unsafe) let me = self
        var description = ""
        mcs_queue_sync {
            description = "\(String(describing: type(of: me))): <\(Unmanaged.passUnretained(me).toOpaque())> { startPosisionInAsset: \(me.mStartPositionInAsset), lenth: \(me.mLength), readwriteCount: \(me.readwriteCount), filepath: \(me.mFilepath) };\n"
        }
        return description
    }

    deinit {
        // 与原实现一致: 释放时在队列上关闭读写句柄。
        nonisolated(unsafe) let writer = mWriter
        nonisolated(unsafe) let reader = mReader
        let count = self.readwriteCount
        mcs_queue_sync {
            if count == 0, let w = writer {
                try? w.mcs_synchronize()
                try? w.mcs_close()
            }
            if count == 0, let r = reader {
                try? r.mcs_close()
            }
        }
    }

    public func registerObserver(_ observer: MCSAssetContentObserver) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let obs = observer
        mcs_queue_sync {
            if me.mObservers == nil {
                me.mObservers = NSHashTable<AnyObject>.weakObjects()
            }
            me.mObservers?.add(obs)
        }
    }

    public func removeObserver(_ observer: MCSAssetContentObserver) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let obs = observer
        mcs_queue_sync {
            me.mObservers?.remove(obs)
        }
    }

    public func readData(atPosition posInAsset: UInt64, capacity: UInt64) throws -> Data? {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) var data: Data? = nil
        nonisolated(unsafe) var error: Error? = nil
        mcs_queue_sync {
            if posInAsset < me.mStartPositionInAsset {
                return
            }

            let endPos = me.mStartPositionInAsset + me.mLength
            if posInAsset >= endPos {
                return
            }

            if me.mReader == nil {
                do {
                    me.mReader = try FileHandle.mcs_fileHandleForReading(from: URL(fileURLWithPath: me.mFilepath))
                } catch let e {
                    error = e
                }
            }
            guard let reader = me.mReader else {
                return
            }

            do {
                try reader.mcs_seek(toOffset: UInt64(posInAsset - me.mStartPositionInAsset))
            } catch let e {
                error = e
                return
            }

            do {
                data = try reader.mcs_readData(upToLength: Int(capacity))
            } catch let e {
                error = e
            }
        }

        if let error = error {
            throw error
        }
        return data
    }

    public var startPositionInAsset: UInt64 {
        return mStartPositionInAsset
    }

    public var length: UInt64 {
        nonisolated(unsafe) let me = self
        var length: UInt64 = 0
        mcs_queue_sync {
            length = me.mLength
        }
        return length
    }

    public var filepath: String {
        return mFilepath
    }

    // MARK: - 写入

    public func writeData(_ data: Data) throws {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inData = data
        nonisolated(unsafe) var error: Error? = nil
        mcs_queue_sync {
            if me.mWriter == nil {
                do {
                    me.mWriter = try FileHandle.mcs_fileHandleForWriting(to: URL(fileURLWithPath: me.mFilepath))
                    if let w = me.mWriter {
                        do {
                            _ = try w.mcs_seekToEndReturningOffset()
                        } catch let e {
                            error = e
                            try? w.mcs_close()
                            me.mWriter = nil
                        }
                    }
                } catch let e {
                    error = e
                }
            }

            guard let writer = me.mWriter else {
                return
            }

            do {
                try writer.mcs_write(inData)
            } catch let e {
                error = e
                return
            }

            let length = UInt64(inData.count)
            me.mLength += length
            mcs_queue_async {
                if let observers = me.mObservers {
                    for obj in observers.allObjects {
                        if let observer = obj as? MCSAssetContentObserver {
                            observer.content(me, didWriteDataWithLength: UInt(length))
                        }
                    }
                }
            }
        }

        if let error = error {
            throw error
        }
    }

    /// 读取计数为 0 时才会生效。
    public func closeWrite() {
        nonisolated(unsafe) let me = self
        mcs_queue_sync {
            if me.readwriteCount == 0, let writer = me.mWriter {
                try? writer.mcs_synchronize()
                try? writer.mcs_close()
                me.mWriter = nil
            }
        }
    }

    /// 读取计数为 0 时才会生效。
    public func closeRead() {
        nonisolated(unsafe) let me = self
        mcs_queue_sync {
            if me.readwriteCount == 0, let reader = me.mReader {
                try? reader.mcs_close()
                me.mReader = nil
            }
        }
    }

    /// 读取计数为 0 时才会生效。
    public func close() {
        closeWrite()
        closeRead()
    }
}

