//
//  MCSAssetContentReader.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2021/7/19.
//
//  说明: 由 MCSAssetContentReader.h / MCSAssetContentReader.m 转换而来。
//  `MCSAssetContentReader` 协议与同名类冲突, 协议改名为 `MCSAssetContentReader_Protocol`,
//  实现类保持原名 `MCSAssetContentReader` (本文件)。
//
//  包含三个类:
//    MCSAssetContentReader      抽象基类 (供子类继承, 维护状态机)
//    MCSAssetFileContentReader  从本地缓存文件读取
//    MCSAssetHTTPContentReader  从网络下载并写入缓存
//
//  并发: 严格保持原实现 —— 所有状态机与可变状态均在 `mcs_queue` 串行队列上访问。
//  非 Sendable 的局部值通过队列闭包内捕获 (nonisolated(unsafe)) 实现跨域。
//

import Foundation

// MARK: - 抽象基类 MCSAssetContentReader

/// 内容读取器抽象基类 (对应 ObjC 类 MCSAssetContentReader)。
///
/// 维护读取状态机 (Unknown / Preparing / ReadyToRead / Finished / Aborted),
/// 子类通过重写 `prepareContent()` 准备 content, 并在准备完成后调用
/// `preparationDidFinish(withContentReadwrite:range:)` 通知基类。
public class MCSAssetContentReader: NSObject, MCSAssetContentReader_Protocol, MCSAssetContentReaderSubclass, MCSAssetContentObserver, @unchecked Sendable {
    private var _mStatus: MCSReaderStatus = .unknown
    private let _mAsset: MCSAsset
    private var _mContent: MCSAssetContent_Protocol? = nil
    private var _mRange: NSRange = NSRange(location: 0, length: 0)
    private var _mAvailableLength: UInt64 = 0
    private var _mReadLength: UInt64 = 0

    private weak var _delegate: MCSAssetContentReaderDelegate?
    public var delegate: MCSAssetContentReaderDelegate? { return _delegate }

    public init(asset: MCSAsset, delegate: MCSAssetContentReaderDelegate) {
        _mAsset = asset
        _delegate = delegate
        super.init()
    }

    deinit {
        nonisolated(unsafe) let me = self
        mcs_queue_sync {
            me._delegate = nil
            me._abort(with: nil)
            MCSContentReaderDebugLog("\(String(describing: type(of: me))): <\(Unmanaged.passUnretained(me).toOpaque())>.dealloc;\n")
        }
    }

    public override var description: String {
        return "\(String(describing: type(of: self))):<\(Unmanaged.passUnretained(self).toOpaque())> { range: \(NSStringFromRange(_mRange))\n };"
    }

    public var content: MCSAssetContent_Protocol? {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) var content: MCSAssetContent_Protocol? = nil
        mcs_queue_sync {
            content = me._mContent
        }
        return content
    }

    public func prepare() {
        nonisolated(unsafe) let me = self
        mcs_queue_sync {
            switch me._mStatus {
            case .readyToRead, .preparing, .finished, .aborted:
                /* return */
                return
            case .unknown:
                me._mStatus = .preparing
                me.prepareContent()
            @unknown default:
                return
            }
        }
    }

    public func readData(ofLength lengthParam: UInt64) -> Data? {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) var data: Data? = nil
        mcs_queue_sync {
            switch me._mStatus {
            case .unknown, .preparing, .finished, .aborted:
                /* return */
                return
            case .readyToRead:
                let capacity = min(lengthParam, me._mAvailableLength - me._mReadLength)
                let position = UInt64(me._mRange.location) + me._mReadLength
                do {
                    data = try me._mContent?.readData(atPosition: position, capacity: capacity)
                } catch let error {
                    me._abort(with: error)
                    return
                }

                let readLength = UInt64(data?.count ?? 0)
                if readLength == 0 {
                    return
                }

                me._mReadLength += readLength
                let isReachedEndPosition = (me._mReadLength == UInt64(me._mRange.length))

                MCSContentReaderDebugLog("\(String(describing: type(of: me))): <\(Unmanaged.passUnretained(me).toOpaque())>.read { range: \(NSStringFromRange(me._mRange)), offset: \(position), length: \(readLength) };\n")

                if isReachedEndPosition { me._finish() }
            @unknown default:
                return
            }
        }
        return data
    }

    public func seek(toOffset offset: UInt64) -> Bool {
        nonisolated(unsafe) let me = self
        var result = false
        mcs_queue_sync {
            switch me._mStatus {
            case .unknown, .preparing, .finished, .aborted:
                /* return */
                return
            case .readyToRead:
                let range = NSRange(location: me._mRange.location, length: Int(me._mAvailableLength))
                if !NSLocationInRange(Int(offset) - 1, range) {
                    return
                }

                // offset     = range.location + readLength;
                // readLength = offset - range.location
                let readLength = offset - UInt64(me._mRange.location)
                if readLength != me._mReadLength {
                    me._mReadLength = readLength
                    let isReachedEndPosition = (me._mReadLength == UInt64(me._mRange.length))
                    if isReachedEndPosition {
                        me._finish()
                    }
                }
                result = true
            @unknown default:
                return
            }
        }
        return result
    }

    public func abort(with error: Error?) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let err = error
        mcs_queue_sync {
            me._abort(with: err)
        }
    }

    // MARK: -

    public var range: NSRange {
        nonisolated(unsafe) let me = self
        var range = NSRange(location: 0, length: 0)
        mcs_queue_sync {
            range = me._mRange
        }
        return range
    }

    public var availableLength: UInt64 {
        nonisolated(unsafe) let me = self
        var availableLength: UInt64 = 0
        mcs_queue_sync {
            availableLength = me._mAvailableLength
        }
        return availableLength
    }

    public var offset: UInt64 {
        nonisolated(unsafe) let me = self
        var offset: UInt64 = 0
        mcs_queue_sync {
            offset = UInt64(me._mRange.location) + me._mReadLength
        }
        return offset
    }

    public var status: MCSReaderStatus {
        nonisolated(unsafe) let me = self
        var status: MCSReaderStatus = .unknown
        mcs_queue_sync {
            status = me._mStatus
        }
        return status
    }

    // MARK: - subclass (子类需要实现/可重写的钩子)

    /// 子类准备内容。基类未实现, 子类必须重写。
    public func prepareContent() {
        let exception = NSException(name: NSExceptionName.internalInconsistencyException,
                                    reason: "You must override prepareContent in a subclass.",
                                    userInfo: nil)
        exception.raise()
    }

    /// 子类可以重写该方法去清理相关资源。
    public func didAbort(with error: Error?) {
        // nothing
    }

    /// 子类在完成准备后的回调。
    ///
    ///     调用前, 请对 `content` 做一次 readwriteRetain。
    ///
    public func preparationDidFinish(withContentReadwrite content: MCSAssetContent_Protocol, range: NSRange) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inContent = content
        let inRange = range
        mcs_queue_sync {
            switch me._mStatus {
            case .finished, .aborted, .readyToRead:
                /* return */
                return
            case .unknown, .preparing:
                me._mStatus = .readyToRead
                me._mRange = inRange
                me._mContent = inContent
                inContent.registerObserver(me)
                let contentRange = NSRange(location: Int(inContent.startPositionInAsset), length: Int(inContent.length))
                me._mAvailableLength = UInt64(NSIntersectionRange(contentRange, me._mRange).length)
                me._delegate?.readerWasReadyToRead(me)
                if me._mAvailableLength != 0 && me._mReadLength < me._mAvailableLength {
                    me._delegate?.reader(me, hasAvailableDataWithLength: UInt(me._mAvailableLength - me._mReadLength))
                }
            @unknown default:
                return
            }
        }
    }

    // MARK: - MCSAssetContentObserver

    public func content(_ content: MCSAssetContent_Protocol, didWriteDataWithLength length: UInt) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inContent = content
        mcs_queue_sync {
            guard let mContent = me._mContent else { return }
            let contentRange = NSRange(location: Int(mContent.startPositionInAsset), length: Int(inContent.length))
            me._mAvailableLength = UInt64(NSIntersectionRange(contentRange, me._mRange).length)
            me._delegate?.reader(me, hasAvailableDataWithLength: length)
        }
    }

    // MARK: -

    private func _abort(with error: Error?) {
        switch _mStatus {
        case .finished, .aborted:
            /* return */
            return
        case .unknown, .preparing, .readyToRead:
            _mStatus = .aborted
            _clean()
            didAbort(with: error)
            _delegate?.reader(self, didAbortWith: error)
            MCSContentReaderDebugLog("\(String(describing: type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.abort { error: \(String(describing: error)) };\n")
        @unknown default:
            return
        }
    }

    private func _finish() {
        switch _mStatus {
        case .finished, .aborted:
            /* return */
            return
        case .unknown, .preparing, .readyToRead:
            _mStatus = .finished
            _clean()
            MCSContentReaderDebugLog("\(String(describing: type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.finished { range: \(NSStringFromRange(_mRange)) , file: \(String(describing: _mContent)) };\n")
        @unknown default:
            return
        }
    }

    private func _clean() {
        _mContent?.removeObserver(self)
        _mContent?.readwriteRelease()
        _mContent?.closeRead()
    }
}

// MARK: - 文件内容读取器 MCSAssetFileContentReader

/// 从本地缓存文件读取内容 (对应 ObjC 类 MCSAssetFileContentReader)。
public final class MCSAssetFileContentReader: MCSAssetContentReader, @unchecked Sendable {
    private let mFileContent: MCSAssetContent_Protocol
    private let mReadRange: NSRange

    public init(asset: MCSAsset, fileContent content: MCSAssetContent_Protocol, rangeInAsset range: NSRange, delegate: MCSAssetContentReaderDelegate) {
        mFileContent = content
        mReadRange = range
        super.init(asset: asset, delegate: delegate)
    }

    public override func prepareContent() {
        MCSContentReaderDebugLog("\(String(describing: type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.prepareContent { range: \(NSStringFromRange(mReadRange)), file: \(String(describing: mFileContent)) };\n")

        if mReadRange.location < Int(mFileContent.startPositionInAsset) ||
            NSMaxRange(mReadRange) > Int(mFileContent.startPositionInAsset + mFileContent.length) {
            abort(with: NSError.mcs_error(code: .invalidParameterError, userInfo: [
                MCSErrorUserInfoObjectKey: self,
                MCSErrorUserInfoReasonKey: "请求范围错误, 请求范围未在内容范围中!"
            ]))
            return
        }

        mFileContent.readwriteRetain()
        preparationDidFinish(withContentReadwrite: mFileContent, range: mReadRange)
    }
}

// MARK: - HTTP 内容读取器 MCSAssetHTTPContentReader

/// 从网络下载内容并同时写入缓存 (对应 ObjC 类 MCSAssetHTTPContentReader)。
public final class MCSAssetHTTPContentReader: MCSAssetContentReader, MCSDownloadTaskDelegate, @unchecked Sendable {
    private let mAsset: MCSAsset
    private let mRequest: URLRequest
    private let mDataType: MCSDataType
    private let mReadRange: NSRange
    private var mHTTPContent: MCSAssetContent_Protocol?
    private var mTask: MCSDownloadTask?
    private let mNetworkTaskPriority: Float

    public convenience init(asset: MCSAsset, request: URLRequest, networkTaskPriority priority: Float, dataType: MCSDataType, delegate: MCSAssetContentReaderDelegate) {
        self.init(asset: asset, request: request, rangeInAsset: NSRange(location: 0, length: 0), contentReadwrite: nil, networkTaskPriority: priority, dataType: dataType, delegate: delegate)
    }

    /// - Parameter content: 如果 content 不存在将会通过 asset 进行创建。
    public init(asset: MCSAsset, request: URLRequest, rangeInAsset range: NSRange, contentReadwrite content: MCSAssetContent_Protocol?, networkTaskPriority priority: Float, dataType: MCSDataType, delegate: MCSAssetContentReaderDelegate) {
        mAsset = asset
        mRequest = request
        mDataType = dataType
        mHTTPContent = content
        mReadRange = range
        mNetworkTaskPriority = priority
        super.init(asset: asset, delegate: delegate)
    }

    public override var description: String {
        return "\(String(describing: type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())> { request: \((mRequest as NSURLRequest).mcs_description) };\n"
    }

    public override func prepareContent() {
        MCSContentReaderDebugLog("\(String(describing: type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.prepareContent { request: \(mRequest) };\n")

        if let httpContent = mHTTPContent {
            // 断点续传
            if UInt64(mReadRange.length) > httpContent.length {
                let start = UInt(mReadRange.location) + UInt(httpContent.length)
                let length = UInt(NSMaxRange(mReadRange)) - start
                let newRange = NSRange(location: Int(start), length: Int(length))
                let newRequest = mRequest.mcs_request(withRange: newRange)
                    .mcs_request(withHTTPAdditionalHeaders: mAsset.configuration.HTTPAdditionalHeaders(forDataRequestsOfType: mDataType))
                mTask = MCSDownload.shared.download(request: newRequest as URLRequest, priority: mNetworkTaskPriority, delegate: self)
            }
            preparationDidFinish(withContentReadwrite: httpContent, range: mReadRange)
        }
        // 下载 ts 全部内容
        else {
            let request = mRequest.mcs_request(withHTTPAdditionalHeaders: mAsset.configuration.HTTPAdditionalHeaders(forDataRequestsOfType: mDataType))
            mTask = MCSDownload.shared.download(request: request as URLRequest, priority: mNetworkTaskPriority, delegate: self)
        }
    }

    // MARK: - MCSDownloadTaskDelegate

    public func downloadTask(_ task: MCSDownloadTask, willPerformHTTPRedirectionWithNewRequest request: URLRequest) { }

    public func downloadTask(_ task: MCSDownloadTask, didReceiveResponse response: MCSDownloadResponse_Protocol) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inResponse = response
        mcs_queue_sync {
            switch me.status {
            case .finished, .aborted, .readyToRead:
                /* return */
                return
            case .unknown, .preparing:
                if me.mHTTPContent == nil {
                    me.mHTTPContent = me.mAsset.createContentReadwrite(dataType: me.mDataType, response: inResponse)

                    guard let httpContent = me.mHTTPContent else {
                        me.abort(with: NSError.mcs_error(code: .invalidResponseError, userInfo: [
                            MCSErrorUserInfoObjectKey: inResponse,
                            MCSErrorUserInfoReasonKey: "创建content失败!"
                        ]))
                        return
                    }

                    let range = inResponse.statusCode == 206 ? inResponse.range : NSRange(location: 0, length: Int(inResponse.totalLength))
                    me.preparationDidFinish(withContentReadwrite: httpContent, range: range)
                }
            @unknown default:
                return
            }
        }
    }

    public func downloadTask(_ task: MCSDownloadTask, didReceiveData data: Data) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inData = data
        mcs_queue_sync {
            switch me.status {
            case .finished, .aborted:
                /* return */
                return
            case .unknown, .preparing, .readyToRead:
                do {
                    try me.mHTTPContent?.writeData(inData)
                } catch let error {
                    me.abort(with: error)
                }
            @unknown default:
                return
            }
        }
    }

    public func downloadTask(_ task: MCSDownloadTask, didCompleteWithError error: NSError?) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inError = error
        mcs_queue_sync {
            switch me.status {
            case .finished, .aborted:
                /* return */
                return
            case .unknown, .preparing, .readyToRead:
                if let inError = inError {
                    me.abort(with: inError)
                }
                //    else {
                //        // finished download
                //    }
            @unknown default:
                return
            }
        }
    }

    public override func didAbort(with error: Error?) {
        mTask?.cancel()
        mTask = nil
    }
}
