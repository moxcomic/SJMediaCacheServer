//
//  MCSAssetDefines.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2020/6/3.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  说明: 由 MCSAssetDefines.h 转换而来。
//  这里定义的是 "协议" (内容/内容读取器相关的抽象)。
//  按照命名约定: 当协议与同名实现类发生冲突时, 协议名加 `_Protocol` 后缀,
//  实现类保持原名。涉及到的冲突协议:
//    MCSAssetContent        -> MCSAssetContent_Protocol
//    MCSAssetContentReader  -> MCSAssetContentReader_Protocol
//  其余 (Observer / Delegate / Subclass) 无类冲突, 保持原名。
//

import Foundation

// MARK: - 内容协议 (对应 ObjC `@protocol MCSAssetContent`)

/// 资源内容片段抽象 (对应 ObjC 协议 MCSAssetContent)。
/// 由于实现类 `MCSAssetContent` 占用原名, 协议改名为 `MCSAssetContent_Protocol`。
public protocol MCSAssetContent_Protocol: MCSReadwriteReference {
    /// 读取该内容在资源中 `positionInAsset` 位置、最多 `capacity` 字节的数据。
    func readData(atPosition positionInAsset: UInt64, capacity: UInt64) throws -> Data?
    /// 追加写入数据。
    func writeData(_ data: Data) throws
    func closeWrite()
    func closeRead()
    func close()
    /// 该内容在整个资源中的起始位置 (不是文件偏移量)。
    var startPositionInAsset: UInt64 { get }
    /// 当前已写入的内容长度。
    var length: UInt64 { get }

    func registerObserver(_ observer: MCSAssetContentObserver)
    func removeObserver(_ observer: MCSAssetContentObserver)
}

/// 内容写入观察者 (对应 ObjC 协议 MCSAssetContentObserver)。
public protocol MCSAssetContentObserver: AnyObject {
    /// 内容写入了新数据时回调。
    func content(_ content: MCSAssetContent_Protocol, didWriteDataWithLength length: UInt)
}

// MARK: - 内容读取器协议 (对应 ObjC `@protocol MCSAssetContentReader`)

/// 内容读取器抽象 (对应 ObjC 协议 MCSAssetContentReader)。
/// 由于实现类 `MCSAssetContentReader` 占用原名, 协议改名为 `MCSAssetContentReader_Protocol`。
public protocol MCSAssetContentReader_Protocol: AnyObject {
    var delegate: MCSAssetContentReaderDelegate? { get }

    func prepare()
    var content: MCSAssetContent_Protocol? { get }
    /// 在资源中的范围。
    var range: NSRange { get }
    var availableLength: UInt64 { get }
    var offset: UInt64 { get }
    var status: MCSReaderStatus { get }
    func readData(ofLength length: UInt64) -> Data?
    func seek(toOffset offset: UInt64) -> Bool
    func abort(with error: Error?)
}

/// 内容读取器委托 (对应 ObjC 协议 MCSAssetContentReaderDelegate)。
public protocol MCSAssetContentReaderDelegate: AnyObject {
    func readerWasReadyToRead(_ reader: MCSAssetContentReader_Protocol)
    func reader(_ reader: MCSAssetContentReader_Protocol, hasAvailableDataWithLength length: UInt)
    func reader(_ reader: MCSAssetContentReader_Protocol, didAbortWith error: Error?)
}

/// 内容读取器子类钩子 (对应 ObjC 协议 MCSAssetContentReaderSubclass)。
public protocol MCSAssetContentReaderSubclass: AnyObject {
    // hooks
    func prepareContent()
    func didAbort(with error: Error?)

    // subclass callback
    func preparationDidFinish(withContentReadwrite content: MCSAssetContent_Protocol, range: NSRange)
}

