//
//  HLSPrefetcher.swift
//  CocoaAsyncSocket
//
//  Created by BlueDancer on 2020/6/11.
//
//  HLS 资源的预加载器。
//  并发: 所有可变状态都在串行队列 mcs_queue 上访问(忠实保留 ObjC 队列时序);
//        delegate 回调统一派发到 delegateQueue;
//        renditions(变体流)子任务用 DispatchGroup 汇聚, 完成后回到 mcs_queue。
//

import Foundation

// MARK: - HLSURIItemProvider

/// 顺序遍历 HLS 播放列表中的待加载项(跳过非变体的 Playlist)。
/// 仅在 mcs_queue 上访问, 故内部状态无需额外加锁。
private final class HLSURIItemProvider: NSObject {
    private weak var _asset: HLSAsset?
    private(set) var curTsIndex: UInt = UInt(NSNotFound)
    private(set) var curFragmentIndex: UInt = UInt(NSNotFound)

    var asset: HLSAsset? {
        get { _asset }
        set {
            if newValue !== _asset {
                newValue?.readwriteRetain()
                _asset?.readwriteRelease()

                _asset = newValue
                curFragmentIndex = UInt(NSNotFound)
                curTsIndex = UInt(NSNotFound)
            }
        }
    }

    deinit {
        _asset?.readwriteRelease()
    }

    var next: HLSURIItem? {
        guard let asset = _asset, let parser = asset.parser else {
            return nil
        }

        var nextIndex: UInt = UInt(NSNotFound)
        var item: HLSURIItem? = nil
        while true {
            nextIndex = (curFragmentIndex == UInt(NSNotFound)) ? 0 : (curFragmentIndex + 1)
            item = parser.item(at: nextIndex)
            if item?.type == .HLSPlaylist, let item = item, !parser.isVariantItem(item) {
                continue
            }
            if item?.type == .HLSTs {
                curTsIndex = (curTsIndex == UInt(NSNotFound)) ? 0 : (curTsIndex + 1)
            }
            curFragmentIndex = nextIndex
            break
        }
        return item
    }

    func isVariantItem(_ item: HLSURIItem) -> Bool {
        return _asset?.parser?.isVariantItem(item) ?? false
    }

    func renditionsItems(forVariantItem item: HLSURIItem) -> [HLSURIItem]? {
        return _asset?.parser?.renditionsItems(forVariantItem: item)
    }
}

// MARK: - HLSRenditionsPrefetcher

/// 变体流(rendition)的子预加载器, 内部持有一个 HLSPrefetcher。
private final class HLSRenditionsPrefetcher: NSObject, MCSPrefetcherDelegate {
    private var _prefetcher: HLSPrefetcher!
    private let _progressBlock: ((Float) -> Void)?
    private let _completionBlock: ((Error?) -> Void)?

    init(url URL: URL, numberOfPreloadedFiles num: UInt, progress progressBlock: ((Float) -> Void)?, completed completionBlock: ((Error?) -> Void)?) {
        _progressBlock = progressBlock
        _completionBlock = completionBlock
        super.init()
        _prefetcher = HLSPrefetcher(url: URL, numberOfPreloadedFiles: num, delegate: self, delegateQueue: DispatchQueue.main)
    }

    var progress: Float {
        return _prefetcher.progress
    }

    func prepare() {
        _prefetcher.prepare()
    }

    func close() {
        _prefetcher.close()
    }

    // MARK: MCSPrefetcherDelegate

    func prefetcher(_ prefetcher: MCSPrefetcher, progressDidChange progress: Float) {
        _progressBlock?(progress)
    }

    func prefetcher(_ prefetcher: MCSPrefetcher, didCompleteWithError error: Error?) {
        _completionBlock?(error)
    }
}

// MARK: - HLSPrefetcher

@objc(HLSPrefetcher)
public final class HLSPrefetcher: NSObject, MCSPrefetcher, MCSAssetReaderDelegate, @unchecked Sendable {

    // MARK: - 内部可变状态 (受 mcs_queue 串行队列保护)

    private var _reader: MCSAssetReader?
    private var _cur: HLSURIItem?
    private var _renditionsItems: [HLSURIItem]?
    private let _itemProvider: HLSURIItemProvider
    private var _TsLoadedLength: UInt = 0
    private var _TsResponsedSize: UInt = 0
    private var _TsProgress: Float = 0
    private var _renditionsProgress: Float = 0
    private let _URL: URL
    private let _preloadSize: UInt
    private let _numberOfPreloadedFiles: UInt
    private var _isCalledPrepare: Bool = false
    private var _isClosed: Bool = false
    private var _isDone: Bool = false

    // MARK: - MCSPrefetcher (delegate / delegateQueue)

    private weak var _delegate: MCSPrefetcherDelegate?
    private let _delegateQueue: DispatchQueue

    public var delegate: MCSPrefetcherDelegate? { _delegate }
    public var delegateQueue: DispatchQueue? { _delegateQueue }

    // MARK: - Init

    @objc(initWithURL:preloadSize:delegate:delegateQueue:)
    public init(url URL: URL, preloadSize bytes: UInt, delegate: MCSPrefetcherDelegate?, delegateQueue: DispatchQueue) {
        _URL = URL
        _preloadSize = bytes
        _numberOfPreloadedFiles = 0
        _delegate = delegate
        _delegateQueue = delegateQueue
        _itemProvider = HLSURIItemProvider()
        super.init()
    }

    // numberOfPreloadedFiles 指加载 ts 的数量, 而且还会存在如下情况的处理:
    //      - 当遇到 `VARIANT_STREAM` 时, 将会下载第一个 `STREAM` 中指定数量的 ts 文件.
    //      - 当遇到 `AES_KEY` 时, 也会一并下载, 不计入数量.
    @objc(initWithURL:numberOfPreloadedFiles:delegate:delegateQueue:)
    public init(url URL: URL, numberOfPreloadedFiles num: UInt, delegate: MCSPrefetcherDelegate?, delegateQueue: DispatchQueue) {
        _URL = URL
        _preloadSize = 0
        _numberOfPreloadedFiles = num
        _delegate = delegate
        _delegateQueue = delegateQueue
        _itemProvider = HLSURIItemProvider()
        super.init()
    }

    @objc(initWithURL:delegate:delegateQueue:)
    public convenience init(url URL: URL, delegate: MCSPrefetcherDelegate?, delegateQueue: DispatchQueue) {
        // NSNotFound 表示预加载全部文件
        self.init(url: URL, numberOfPreloadedFiles: UInt(NSNotFound), delegate: delegate, delegateQueue: delegateQueue)
    }

    public override var description: String {
        return "\(NSStringFromClass(type(of: self))):<\(Unmanaged.passUnretained(self).toOpaque())> { preloadSize: \(_preloadSize), numberOfPreloadedFiles: \(_numberOfPreloadedFiles) };\n"
    }

    deinit {
        MCSPrefetcherDebugLog("\(NSStringFromClass(HLSPrefetcher.self)): <\(Unmanaged.passUnretained(self).toOpaque())>.dealloc;\n")
    }

    // MARK: - MCSPrefetcher

    public func prepare() {
        mcs_queue_async {
            if self._isClosed || self._isCalledPrepare {
                return
            }

            MCSPrefetcherDebugLog("\(NSStringFromClass(type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.prepare { preloadSize: \(self._preloadSize), numberOfPreloadedFiles: \(self._numberOfPreloadedFiles) };\n")

            self._isCalledPrepare = true

            let proxyURL = MCSURL.shared.proxyURL(with: self._URL)
            let proxyRequest = URLRequest(url: proxyURL)
            self._reader = MCSAssetManager.shared.reader(withRequest: proxyRequest, networkTaskPriority: 0, delegate: self)
            self._reader?.prepare()
        }
    }

    public func close() {
        mcs_queue_sync {
            self._close()
        }
    }

    public var progress: Float {
        var progress: Float = 0
        mcs_queue_sync {
            progress = (self._TsProgress + self._renditionsProgress) / Float(1 + ((self._renditionsItems?.count ?? 0) != 0 ? 1 : 0))
        }
        return progress
    }

    private var renditionsProgress: Float {
        get {
            var progress: Float = 0
            mcs_queue_sync {
                progress = self._renditionsProgress
            }
            return progress
        }
        set {
            mcs_queue_sync {
                self._renditionsProgress = newValue
            }
        }
    }

    // MARK: - MCSAssetReaderDelegate

    public func reader(_ reader: MCSAssetReader, didReceiveResponse response: MCSResponse_Protocol) {
        mcs_queue_sync {
            if self._cur?.type == .HLSTs {
                self._TsResponsedSize += UInt(response.range.length)
            }
        }
    }

    public func reader(_ reader: MCSAssetReader, hasAvailableDataWithLength length: UInt) {
        nonisolated(unsafe) let reader = reader
        mcs_queue_async {
            self._reader(reader, hasAvailableDataWithLength: length)
        }
    }

    public func reader(_ reader: MCSAssetReader, didAbortWithError error: NSError?) {
        mcs_queue_sync {
            if self._isClosed {
                return
            }
            let err = error ?? (NSError.mcs_error(code: .abortError, userInfo: [
                MCSErrorUserInfoObjectKey: self,
                MCSErrorUserInfoReasonKey: "预加载已被终止!"
            ]) as Error)
            self._didCompleteWithError(err)
        }
    }

    // MARK: - Private (均在 mcs_queue 上执行)

    private func _prepareNextFragment() {
        // update asset
        _itemProvider.asset = _reader?.asset as? HLSAsset

        // next item
        _cur = _itemProvider.next

        // All items loaded
        if _cur == nil {
            _TsProgress = 1.0
            _prefetchRenditionsItems()
            return
        }

        if let cur = _cur, _itemProvider.isVariantItem(cur) {
            _renditionsItems = _itemProvider.renditionsItems(forVariantItem: cur)
        }

        // prepare for reader
        guard let cur = _cur else { return }
        let proxyURL = MCSURL.shared.HLS_proxyURL(withProxyURI: cur.URI)
        let request = NSURLRequest.mcs_request(with: proxyURL, headers: cur.HTTPAdditionalHeaders as? [String: String])
        _reader = MCSAssetManager.shared.reader(withRequest: request as URLRequest, networkTaskPriority: 0, delegate: self)
        _reader?.prepare()

        MCSPrefetcherDebugLog("\(NSStringFromClass(type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.prepareFragment { index:\(_itemProvider.curFragmentIndex), TsIndex: \(_itemProvider.curTsIndex), request: \(request) };\n")
    }

    private func _prefetchRenditionsItems() {
        guard let renditionsItems = _renditionsItems, !renditionsItems.isEmpty else {
            _didCompleteWithError(nil)
            return
        }

        let group = DispatchGroup()
        var prefetchers: [HLSRenditionsPrefetcher] = []
        prefetchers.reserveCapacity(renditionsItems.count)
        nonisolated(unsafe) let unsafeSelf = self
        // 与 ObjC 一致: 用 __block 共享 error, 在多个子任务回调中读写。
        // 这些回调由各子 prefetcher 的 main delegateQueue 串行触发。
        nonisolated(unsafe) var errorBox = ErrorBox()
        nonisolated(unsafe) var prefetchersBox = PrefetchersBox()

        for item in renditionsItems {
            group.enter()
            let URL = MCSURL.shared.HLS_url(withProxyURI: item.URI)
            let prefetcher = HLSRenditionsPrefetcher(url: URL, numberOfPreloadedFiles: _itemProvider.curTsIndex + 1, progress: { [weak unsafeSelf] _ in
                guard let self = unsafeSelf else { return }
                var allProgress: Float = 0
                for prefetcher in prefetchersBox.prefetchers {
                    allProgress += prefetcher.progress
                }
                self.renditionsProgress = allProgress
                if self.delegate != nil {
                    let delegateQueue = self._delegateQueue
                    delegateQueue.async {
                        let progress = self.progress
                        MCSPrefetcherDebugLog("\(NSStringFromClass(type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.preload { progress: \(progress) };\n")
                        self.delegate?.prefetcher(self, progressDidChange: progress)
                    }
                }
            }, completed: { err in
                if let err = err, errorBox.error == nil {
                    errorBox.error = err
                    for cur in prefetchersBox.prefetchers {
                        cur.close()
                    }
                }
                group.leave()
            })
            prefetcher.prepare()
            prefetchers.append(prefetcher)
            prefetchersBox.prefetchers = prefetchers
        }

        group.notify(queue: DispatchQueue.global(qos: .default)) {
            mcs_queue_sync {
                unsafeSelf._didCompleteWithError(errorBox.error)
            }
        }
    }

    private func _reader(_ reader: MCSAssetReader, hasAvailableDataWithLength length: UInt) {
        if _isClosed {
            reader.abort(with: nil)
            return
        }

        if reader.seek(toOffset: reader.offset + length) {
            let asset = reader.asset as? HLSAsset
            var progress: Float = 0

            // `Ts reader`
            if _cur?.type == .HLSTs {
                _TsLoadedLength += length

                let totalLength = reader.response?.range.length ?? 0
                // size mode
                if _preloadSize != 0 {
                    let all: UInt = _preloadSize > _TsResponsedSize ? _preloadSize : _TsResponsedSize
                    progress = all != 0 ? (Float(_TsLoadedLength) * 1.0 / Float(all)) : 0
                }
                // num mode
                else {
                    let location = reader.response?.range.location ?? 0
                    let curProgress: Float = totalLength != 0 ? (Float(reader.offset - UInt(location)) * 1.0 / Float(totalLength)) : 0
                    let tsCount = asset?.tsCount ?? 0
                    let all: UInt = tsCount > _numberOfPreloadedFiles ? _numberOfPreloadedFiles : tsCount
                    progress = all != 0 ? ((Float(_itemProvider.curTsIndex) + curProgress) / Float(all)) : 0
                }

                if progress > 1 { progress = 1 }
                _TsProgress = progress
            }

            if _delegate != nil {
                let progress = (_TsProgress + _renditionsProgress) / Float(1 + ((_renditionsItems?.count ?? 0) != 0 ? 1 : 0))
                let delegateQueue = _delegateQueue
                nonisolated(unsafe) let unsafeSelf = self
                delegateQueue.async {
                    MCSPrefetcherDebugLog("\(NSStringFromClass(type(of: unsafeSelf))): <\(Unmanaged.passUnretained(unsafeSelf).toOpaque())>.preload { progress: \(progress) };\n")
                    unsafeSelf._delegate?.prefetcher(unsafeSelf, progressDidChange: progress)
                }
            }

            if reader.status == .finished {
                if _TsProgress == 1 {
                    _prefetchRenditionsItems()
                } else {
                    _prepareNextFragment()
                }
            }
        }
    }

    private func _didCompleteWithError(_ error: Error?) {
        if _isClosed {
            return
        }

        _isDone = (error == nil)

        #if DEBUG
        if _isDone {
            MCSPrefetcherDebugLog("\(NSStringFromClass(type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.done;\n")
        } else {
            MCSPrefetcherErrorLog("\(NSStringFromClass(type(of: self))):  <\(Unmanaged.passUnretained(self).toOpaque())>.error { error: \(String(describing: error)) };\n")
        }
        #endif

        _close()

        if _delegate != nil {
            let delegateQueue = _delegateQueue
            nonisolated(unsafe) let unsafeSelf = self
            nonisolated(unsafe) let unsafeError = error
            delegateQueue.async {
                unsafeSelf._delegate?.prefetcher(unsafeSelf, didCompleteWithError: unsafeError)
            }
        }
    }

    private func _close() {
        if _isClosed {
            return
        }

        _isClosed = true

        _reader?.abort(with: nil)
        _reader = nil

        _reader = nil
        MCSPrefetcherDebugLog("\(NSStringFromClass(type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.close;\n")
    }
}

// MARK: - 跨域共享盒子 (用于在 DispatchGroup 子任务回调间共享可变引用, 模拟 ObjC __block)

private final class ErrorBox: @unchecked Sendable {
    var error: Error?
}

private final class PrefetchersBox: @unchecked Sendable {
    var prefetchers: [HLSRenditionsPrefetcher] = []
}
