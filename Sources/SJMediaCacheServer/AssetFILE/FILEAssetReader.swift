//
//  FILEAssetReader.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/3.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  Swift 6.3 重写: 普通文件资源(FILE)的读取器, 串联本地分片读取与网络下载.
//

import Foundation

/// 普通文件资源(FILE)的读取器.
///
/// 根据请求 Range 将读取拆分为若干子读取器(`MCSAssetFileContentReader` 读本地缓存 /
/// `MCSAssetHTTPContentReader` 下载并写缓存), 顺序串联读取并对外提供统一的 `MCSAssetReader` 接口.
///
/// 线程语义: 全部可变状态由 `mcs_queue` 串行队列保护; 子读取器回调亦在该队列内处理.
/// 标记 `@unchecked Sendable`.
final class FILEAssetReader: NSObject, MCSAssetReader, MCSAssetContentReaderDelegate, @unchecked Sendable {
    // MCSAssetReaderObserver 已是 Swift 原生协议, 不再是 ObjC 类类型,
    // 故无法作为 NSHashTable 的泛型实参; 改用 NSHashTable<AnyObject> 弱引用存储,
    // 取用时再 compactMap 还原为 MCSAssetReaderObserver。
    private var mObservers: NSHashTable<AnyObject>?
    private var mStatus: MCSReaderStatus = .unknown
    private let mAsset: FILEAsset
    private var mCurrentIndex: Int = NSNotFound
    private let mRequest: URLRequest
    private var mSubreaders: [MCSAssetContentReader_Protocol]? = nil
    private var mReadLength: UInt64 = 0
    private var mResponse: MCSResponse_Protocol? = nil
    private weak var mDelegate: MCSAssetReaderDelegate?
    private let mReadDataDecoder: ((URLRequest, UInt, Data) -> Data)?
    private let mNetworkTaskPriority: Float
    private var mFixedRange: NSRange

    init(asset: FILEAsset,
         request: URLRequest,
         networkTaskPriority: Float,
         readDataDecoder: ((_ request: URLRequest, _ offset: UInt, _ data: Data) -> Data)?,
         delegate: MCSAssetReaderDelegate) {
        mAsset = asset
        mRequest = request
        mDelegate = delegate
        mNetworkTaskPriority = networkTaskPriority
        mReadDataDecoder = readDataDecoder
        mCurrentIndex = NSNotFound
        mFixedRange = MCSNSRangeUndefined
        super.init()
#if DEBUG
        MCSAssetReaderDebugLog(String(format: "%@: <%p>.init { URL: %@, asset: %@, headers: %@ };\n",
                                      NSStringFromClass(type(of: self)), self,
                                      (request.url?.absoluteString ?? ""),
                                      asset,
                                      (request.allHTTPHeaderFields ?? [:]) as NSDictionary))
#endif
        mAsset.readwriteRetain()
    }

    deinit {
        mcs_queue_sync {
            self.mDelegate = nil
            self.mObservers?.removeAllObjects()
            self._abortWithError(nil)
            MCSAssetReaderDebugLog(String(format: "%@: <%p>.dealloc;\n", NSStringFromClass(type(of: self)), self))
        }
    }

    override var description: String {
        return String(format: "%@:<%p> { request: %@\n };", NSStringFromClass(type(of: self)), self, (mRequest as NSURLRequest).mcs_description)
    }

    func prepare() {
        mcs_queue_sync {
            switch self.mStatus {
            case .preparing, .finished, .aborted, .readyToRead:
                // return
                return
            case .unknown:
                self.mStatus = .preparing
                MCSAssetReaderDebugLog(String(format: "%@: <%p>.prepare { asset: %@ };\n", NSStringFromClass(type(of: self)), self, self.mAsset.name))
                self._notifyObservers(withStatus: self.mStatus)
                self._prepare()
            @unknown default:
                return
            }
        }
    }

    func readData(ofLength length: UInt) -> Data? {
        var data: Data? = nil
        mcs_queue_sync {
            switch self.mStatus {
            case .unknown, .preparing, .finished, .aborted:
                // return
                return
            case .readyToRead:
                guard let current = self.current else { return }
                if current.status != .readyToRead { return }
                data = current.readData(ofLength: UInt64(length))
                let readLength = UInt64(data?.count ?? 0)
                if let decoder = self.mReadDataDecoder, let d = data {
                    let base = UInt(self.mSubreaders?.first?.range.location ?? 0) + UInt(self.mReadLength)
                    data = decoder(self.mRequest, base, d)
                }
                self.mReadLength += readLength

                if current.status == .finished {
                    self._prepareNextReader()
                }
            @unknown default:
                return
            }
        }
        return data
    }

    func seek(toOffset offset: UInt) -> Bool {
        var result = false
        mcs_queue_sync {
            switch self.mStatus {
            case .unknown, .preparing, .finished, .aborted:
                // return
                return
            case .readyToRead:
                guard let subreaders = self.mSubreaders else { return }
                var i = 0
                while i < subreaders.count {
                    let reader = subreaders[i]
                    if NSLocationInRange(Int(offset) - 1, reader.range) {
                        self.mCurrentIndex = i
                        result = reader.seek(toOffset: UInt64(offset))
                        if result {
                            self.mReadLength = UInt64(offset) - UInt64(self.mResponse?.range.location ?? 0)
                            if reader.status == .finished {
                                self._prepareNextReader()
                            }
                        }
                        break
                    }
                    i += 1
                }
            @unknown default:
                return
            }
        }
        return result
    }

    func abort(with error: NSError?) {
        mcs_queue_sync {
            self._abortWithError(error)
        }
    }

    func registerObserver(_ observer: MCSAssetReaderObserver) {
        mcs_queue_sync {
            if self.mObservers == nil {
                self.mObservers = NSHashTable<AnyObject>.weakObjects()
            }
            self.mObservers?.add(observer)
        }
    }

    func removeObserver(_ observer: MCSAssetReaderObserver) {
        mcs_queue_sync {
            self.mObservers?.remove(observer)
        }
    }

    // MARK: -

    var response: MCSResponse_Protocol? {
        var response: MCSResponse_Protocol? = nil
        mcs_queue_sync {
            response = self.mResponse
        }
        return response
    }

    var availableLength: UInt {
        var availableLength: UInt = 0
        mcs_queue_sync {
            if let current = self.current {
                availableLength = UInt(current.range.location) + UInt(current.availableLength)
            }
        }
        return availableLength
    }

    var offset: UInt {
        var offset: UInt = 0
        mcs_queue_sync {
            offset = UInt(self.mResponse?.range.location ?? 0) + UInt(self.mReadLength)
        }
        return offset
    }

    var status: MCSReaderStatus {
        var status: MCSReaderStatus = .unknown
        mcs_queue_sync {
            status = self.mStatus
        }
        return status
    }

    var asset: MCSAsset? {
        return mAsset
    }

    var networkTaskPriority: Float {
        return mNetworkTaskPriority
    }

    var readDataDecoder: ((URLRequest, UInt, Data) -> Data)? {
        return mReadDataDecoder
    }

    var delegate: MCSAssetReaderDelegate? {
        return mDelegate
    }

    // MARK: -

    private func _prepare() {
        let totalLength = mAsset.totalLength
        if totalLength == 0 {
            // 创建单个子读取器, 用于加载资源的总长度
            guard let URL = mRequest.url else { return }
            let request = (mRequest as NSURLRequest).mcs_request(withRedirectURL: URL)
            mSubreaders = [
                MCSAssetHTTPContentReader(asset: mAsset, request: request as URLRequest, networkTaskPriority: mNetworkTaskPriority, dataType: .FILE, delegate: self)
            ]
        } else {
            let requestRange = MCSRequestGetContentRange((mRequest as NSURLRequest).mcs_headers)
            var fixed = NSRange(location: 0, length: 0)
            // 200
            if requestRange.start == NSNotFound && requestRange.end == NSNotFound {
                fixed = NSRange(location: 0, length: Int(totalLength))
            }
            // bytes=100-500
            else if requestRange.start != NSNotFound && requestRange.end != NSNotFound {
                let location = requestRange.start
                let length = (Int(totalLength) > requestRange.end ? (requestRange.end + 1) : Int(totalLength)) - location
                fixed = NSRange(location: location, length: length)
            }
            // bytes=-500
            else if requestRange.start == NSNotFound && requestRange.end != NSNotFound {
                let length = Int(totalLength) > requestRange.end ? (requestRange.end + 1) : 0
                let location = Int(totalLength) - length
                fixed = NSRange(location: location, length: length)
            }
            // bytes=500-
            else if requestRange.start != NSNotFound && requestRange.end == NSNotFound {
                let location = requestRange.start
                let length = Int(totalLength) > location ? (Int(totalLength) - location) : 0
                fixed = NSRange(location: location, length: length)
            }

            if fixed.length == 0 {
                _abortWithError(NSError.mcs_error(code: .invalidRequestError, userInfo: [
                    MCSErrorUserInfoObjectKey: mRequest,
                    MCSErrorUserInfoReasonKey: "请求range参数错误!"
                ]))
                return
            }

            var curr = fixed
            var subreaders: [MCSAssetContentReader_Protocol] = []
            mAsset.enumerateContentNodes { [weak self] node, stop in
                guard let self = self else { return }
                guard let content = node.longestContent else { return }
                let available = NSRange(location: Int(content.startPositionInAsset), length: Int(content.length))
                let intersection = NSIntersectionRange(curr, available)
                if intersection.length != 0 {
                    // 未下载部分
                    let leftRange = NSRange(location: curr.location, length: intersection.location - curr.location)
                    if leftRange.length != 0 {
                        let reader = self._HTTPContentReader(withRange: leftRange)
                        subreaders.append(reader)
                    }

                    // 已下载部分
                    let matchedRange = NSRange(location: NSMaxRange(leftRange), length: intersection.length)
                    let reader = MCSAssetFileContentReader(asset: self.mAsset, fileContent: content, rangeInAsset: matchedRange, delegate: self)
                    subreaders.append(reader)

                    // 下一段
                    curr = NSRange(location: NSMaxRange(intersection), length: NSMaxRange(fixed) - NSMaxRange(intersection))
                }

                // stop
                if curr.length == 0 || available.location > NSMaxRange(curr) {
                    stop = true
                }
            }

            if curr.length != 0 {
                // 未下载部分
                let reader = _HTTPContentReader(withRange: curr)
                subreaders.append(reader)
            }

            mSubreaders = subreaders
            mFixedRange = fixed
        }

        MCSAssetReaderDebugLog(String(format: "%@: <%p>.createSubreaders { count: %lu };\n", NSStringFromClass(type(of: self)), self, UInt(mSubreaders?.count ?? 0)))

        _prepareNextReader()
    }

    private func _prepareNextReader() {
        if let current = current, let last = mSubreaders?.last, current === last {
            _finish()
            return
        }
        // current 为 nil 但 subreaders 也为空时, 视为已到末尾
        if current == nil, (mSubreaders?.isEmpty ?? true) {
            _finish()
            return
        }

        if mCurrentIndex == NSNotFound {
            mCurrentIndex = 0
        } else {
            mCurrentIndex += 1
        }

        MCSAssetReaderDebugLog("\(NSStringFromClass(type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.subreader.prepare { index: \(mCurrentIndex), sub: \(String(describing: current)), count: \(mSubreaders?.count ?? 0) };\n")

        current?.prepare()
    }

    private var current: MCSAssetContentReader_Protocol? {
        if mCurrentIndex != NSNotFound, let subreaders = mSubreaders, mCurrentIndex < subreaders.count {
            return subreaders[mCurrentIndex]
        }
        return nil
    }

    private func _abortWithError(_ error: NSError?) {
        switch mStatus {
        case .finished, .aborted:
            // return
            return
        case .unknown, .preparing, .readyToRead:
            mStatus = .aborted
            _clean()
            mDelegate?.reader(self, didAbortWithError: error)
            MCSAssetReaderDebugLog(String(format: "%@: <%p>.abort { error: %@ };\n", NSStringFromClass(type(of: self)), self, (error as NSError?) ?? ("nil" as NSString)))
            _notifyObservers(withStatus: mStatus)
        @unknown default:
            return
        }
    }

    private func _finish() {
        switch mStatus {
        case .finished, .aborted:
            // return
            return
        case .unknown, .preparing, .readyToRead:
            _clean()
            mStatus = .finished
            MCSAssetReaderDebugLog(String(format: "%@: <%p>.finished;\n", NSStringFromClass(type(of: self)), self))
            _notifyObservers(withStatus: mStatus)
        @unknown default:
            return
        }
    }

    private func _clean() {
        mSubreaders?.forEach { $0.abort(with: nil) }
        mSubreaders = nil

        mAsset.readwriteRelease()

        MCSAssetReaderDebugLog(String(format: "%@: <%p>.clean;\n", NSStringFromClass(type(of: self)), self))
    }

    private func _notifyObservers(withStatus status: MCSReaderStatus) {
        guard let table = mObservers else { return }
        let observers = MCSAllHashTableObjects(table)?.compactMap { $0 as? MCSAssetReaderObserver } ?? []
        for observer in observers {
            observer.reader(self, statusDidChange: mStatus)
        }
    }

    // MARK: - MCSAssetContentReaderDelegate

    func readerWasReadyToRead(_ reader: MCSAssetContentReader_Protocol) {
        mcs_queue_sync {
            switch self.mStatus {
            // first reader
            case .preparing:
                let first = reader
                let range = (self.mSubreaders?.count == 1) ? first.range : self.mFixedRange
                self.mResponse = MCSResponse(totalLength: self.mAsset.totalLength, range: range, contentType: self.mAsset.contentType)
                self.mStatus = .readyToRead
                self.mDelegate?.reader(self, didReceiveResponse: self.mResponse!)
                self._notifyObservers(withStatus: self.mStatus)
            default:
                break
            }
        }
    }

    func reader(_ reader: MCSAssetContentReader_Protocol, hasAvailableDataWithLength length: UInt) {
        mDelegate?.reader(self, hasAvailableDataWithLength: length)
    }

    func reader(_ reader: MCSAssetContentReader_Protocol, didAbortWith error: Error?) {
        mcs_queue_sync {
            self._abortWithError(error as NSError?)
        }
    }

    private func _HTTPContentReader(withRange range: NSRange) -> MCSAssetHTTPContentReader {
        let request = (mRequest as NSURLRequest).mcs_request(withRange: range)
        return MCSAssetHTTPContentReader(asset: mAsset, request: request as URLRequest, networkTaskPriority: mNetworkTaskPriority, dataType: .FILE, delegate: self)
    }
}
