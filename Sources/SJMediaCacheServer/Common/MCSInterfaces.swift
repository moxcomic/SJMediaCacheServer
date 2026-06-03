//
//  MCSInterfaces.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2020/5/30.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  说明: 由原 MCSInterfaces.h 转换而来 —— 这是契约层, 类型名务必准确。
//  撞名处理(协议与同名类共存): 协议名加 `_Protocol` 后缀, 但仍以 @objc(原名) 暴露给 ObjC。
//    MCSResponse           -> 协议 MCSResponse_Protocol           (@objc(MCSResponse))
//    MCSDownloadResponse   -> 协议 MCSDownloadResponse_Protocol   (@objc(MCSDownloadResponse))
//    MCSConfiguration      -> 协议 MCSConfiguration_Protocol      (@objc(MCSConfiguration))
//    MCSProxyTask          -> 协议 MCSProxyTask_Protocol          (@objc(MCSProxyTask))
//    MCSAssetContent       -> 协议 MCSAssetContent_Protocol       (@objc(MCSAssetContent))  [定义于 Asset 块, 此处仅前向使用]
//  无同名类的协议(MCSAsset / MCSAssetReader / MCSReadwriteReference / MCSSaveable / MCSDownloader / MCSDownloadTask 等)保留原名。
//

import Foundation
import SJUIKit

// MARK: - 前向声明引用说明
//
// 以下协议在本 module 其它块中定义:
//   MCSAssetContent_Protocol (@objc MCSAssetContent) —— 定义于 Asset 块。
// 本文件直接以最终 Swift 名引用它们。

// MARK: - MCSProxyTask (协议)

@objc(MCSProxyTask)
public protocol MCSProxyTask_Protocol: NSObjectProtocol {
    init(request: URLRequest, delegate: MCSProxyTaskDelegate)

    func prepare()
    func readData(ofLength length: UInt) -> Data?
    var request: URLRequest { get }
    var response: MCSResponse_Protocol? { get }
    var offset: UInt { get }
    var isPrepared: Bool { get }
    var isDone: Bool { get }
    func close()
}

@objc(MCSProxyTaskDelegate)
public protocol MCSProxyTaskDelegate: NSObjectProtocol {
    func task(_ task: MCSProxyTask_Protocol, didReceiveResponse response: MCSResponse_Protocol)
    func task(_ task: MCSProxyTask_Protocol, hasAvailableDataWithLength length: UInt)
    func task(_ task: MCSProxyTask_Protocol, didAbortWithError error: NSError?)
}

// MARK: - MCSResponse (协议)

@objc(MCSResponse)
public protocol MCSResponse_Protocol: NSObjectProtocol {
    var totalLength: UInt { get }
    var range: NSRange { get } // 206 请求时 length 不为 0
    var contentType: String { get } // default is "application/octet-stream"
}

// MARK: - MCSSaveable (协议)

@objc(MCSSaveable)
public protocol MCSSaveable: SJSQLiteTableModelProtocol {
}

// MARK: - MCSReadwriteReference (协议)

@objc(MCSReadwriteReference)
public protocol MCSReadwriteReference: NSObjectProtocol {
    var readwriteCount: Int { get } // kvo

    func readwriteRetain()
    func readwriteRelease()
}

// MARK: - MCSAsset (协议)

// 含 configuration(MCSConfiguration_Protocol, 非 @objc) 与 createContentReadwrite(dataType: MCSDataType, OptionSet)
// 两个无法用 @objc 表达的成员, 故本协议为 Swift 原生协议(不暴露 @objc)。
public protocol MCSAsset: MCSReadwriteReference, MCSSaveable {
    init(name: String)
    var id: Int { get }
    var name: String { get }
    var type: MCSAssetType { get }
    var path: String { get }
    var configuration: MCSConfiguration_Protocol { get }
    var isStored: Bool { get }
    func prepare()
    func createContentReadwrite(dataType: MCSDataType, response: MCSDownloadResponse_Protocol) -> MCSAssetContent_Protocol?
}

// MARK: - MCSConfiguration (协议)

// MCSDataType 为 OptionSet(位掩码), 无法表达为 @objc, 故本协议为 Swift 原生协议(不暴露 @objc)。
public protocol MCSConfiguration_Protocol: NSObjectProtocol {
    func HTTPAdditionalHeaders(forDataRequestsOfType type: MCSDataType) -> [String: String]?
    func setValue(_ value: String?, forHTTPAdditionalHeaderField key: String, ofType type: MCSDataType)
}

// MARK: - MCSAssetReader (协议)

// asset 成员类型 MCSAsset 为 Swift 原生协议, 故本协议同为 Swift 原生协议(不暴露 @objc)。
public protocol MCSAssetReader: NSObjectProtocol {
    func prepare()
    var status: MCSReaderStatus { get }
    var readDataDecoder: ((_ request: URLRequest, _ offset: UInt, _ data: Data) -> Data)? { get }
    var delegate: MCSAssetReaderDelegate? { get }
    var asset: MCSAsset? { get }
    var networkTaskPriority: Float { get }
    var response: MCSResponse_Protocol? { get }
    var availableLength: UInt { get }
    var offset: UInt { get }
    func readData(ofLength length: UInt) -> Data?
    func seek(toOffset offset: UInt) -> Bool
    func abort(with error: NSError?)

    func registerObserver(_ observer: MCSAssetReaderObserver)
    func removeObserver(_ observer: MCSAssetReaderObserver)
}

// 方法参数类型 MCSAssetReader 为 Swift 原生协议, 故本协议同为 Swift 原生协议(不暴露 @objc)。
public protocol MCSAssetReaderDelegate: NSObjectProtocol {
    func reader(_ reader: MCSAssetReader, didReceiveResponse response: MCSResponse_Protocol)
    func reader(_ reader: MCSAssetReader, hasAvailableDataWithLength length: UInt)
    func reader(_ reader: MCSAssetReader, didAbortWithError error: NSError?)
}

// 引用 MCSAssetReader(Swift 原生协议), 故本协议同为 Swift 原生协议; 原 @objc optional 方法
// 改为带默认空实现以保留"可选实现"语义。
public protocol MCSAssetReaderObserver: NSObjectProtocol {
    func reader(_ reader: MCSAssetReader, statusDidChange status: MCSReaderStatus)
}

public extension MCSAssetReaderObserver {
    func reader(_ reader: MCSAssetReader, statusDidChange status: MCSReaderStatus) { }
}

// MARK: - Download

// MARK: MCSDownloadResponse (协议)

@objc(MCSDownloadResponse)
public protocol MCSDownloadResponse_Protocol: MCSResponse_Protocol {
    var statusCode: Int { get }
    var pathExtension: String { get }
    var URL: URL { get }
}

// MARK: MCSDownloadTask (协议)

@objc(MCSDownloadTask)
public protocol MCSDownloadTask: NSObjectProtocol {
    func cancel()
}

@objc(MCSDownloadTaskDelegate)
public protocol MCSDownloadTaskDelegate: NSObjectProtocol {
    func downloadTask(_ task: MCSDownloadTask, didReceiveResponse response: MCSDownloadResponse_Protocol)
    func downloadTask(_ task: MCSDownloadTask, didReceiveData data: Data)
    func downloadTask(_ task: MCSDownloadTask, didCompleteWithError error: NSError?)
    func downloadTask(_ task: MCSDownloadTask, willPerformHTTPRedirectionWithNewRequest request: URLRequest)
}

// MARK: MCSDownloader (协议)

@objc(MCSDownloader)
public protocol MCSDownloader: NSObjectProtocol {
    func download(request: URLRequest, priority: Float, delegate: MCSDownloadTaskDelegate) -> MCSDownloadTask?
    func cancelAllDownloadTasks()
}

