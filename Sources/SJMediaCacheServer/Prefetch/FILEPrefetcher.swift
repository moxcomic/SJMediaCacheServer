//
//  FILEPrefetcher.swift
//  CocoaAsyncSocket
//
//  Created by BlueDancer on 2020/6/11.
//
//  普通文件(MP4 等)的预加载器。
//  并发: 所有可变状态都在串行队列 mcs_queue 上访问(忠实保留 ObjC 队列时序);
//        delegate 回调统一派发到 delegateQueue。
//

import Foundation

@objc(FILEPrefetcher)
public final class FILEPrefetcher: NSObject, MCSPrefetcher, MCSAssetReaderDelegate, @unchecked Sendable {

    // MARK: - 内部可变状态 (受 mcs_queue 串行队列保护)

    private var isCalledPrepare: Bool = false
    private var isClosed: Bool = false
    private var isDone: Bool = false

    private var reader: MCSAssetReader?
    private var loadedLength: UInt = 0

    private let _URL: URL
    private let _preloadSize: UInt
    private var _progress: Float = 0

    // MARK: - MCSPrefetcher (delegate / delegateQueue)

    private weak var _delegate: MCSPrefetcherDelegate?
    private let _delegateQueue: DispatchQueue

    public var delegate: MCSPrefetcherDelegate? { _delegate }
    public var delegateQueue: DispatchQueue? { _delegateQueue }

    // MARK: - Init

    @objc(initWithURL:preloadSize:delegate:delegateQueue:)
    public init(url URL: URL, preloadSize bytes: UInt, delegate: MCSPrefetcherDelegate?, delegateQueue queue: DispatchQueue) {
        _delegate = delegate
        _delegateQueue = queue
        _URL = URL
        _preloadSize = bytes
        super.init()
    }

    @objc(initWithURL:delegate:delegateQueue:)
    public convenience init(url URL: URL, delegate: MCSPrefetcherDelegate?, delegateQueue queue: DispatchQueue) {
        // NSNotFound 表示预加载整个文件
        self.init(url: URL, preloadSize: UInt(NSNotFound), delegate: delegate, delegateQueue: queue)
    }

    public override var description: String {
        return "\(NSStringFromClass(type(of: self))):<\(Unmanaged.passUnretained(self).toOpaque())> { preloadSize: \(_preloadSize) };\n"
    }

    deinit {
        MCSPrefetcherDebugLog("\(NSStringFromClass(FILEPrefetcher.self)): <\(Unmanaged.passUnretained(self).toOpaque())>.dealloc;\n")
    }

    // MARK: - MCSPrefetcher

    public func prepare() {
        mcs_queue_sync {
            if self.isClosed || self.isCalledPrepare {
                return
            }

            MCSPrefetcherDebugLog("\(NSStringFromClass(type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.prepare { preloadSize: \(self._preloadSize) };\n")

            self.isCalledPrepare = true

            let request = NSURLRequest.mcs_request(with: self._URL, range: NSRange(location: 0, length: Int(self._preloadSize)))
            self.reader = MCSAssetManager.shared.reader(withRequest: request as URLRequest, networkTaskPriority: 0, delegate: self)
            self.reader?.prepare()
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
            progress = self._progress
        }
        return progress
    }

    // MARK: - MCSAssetReaderDelegate

    public func reader(_ reader: MCSAssetReader, didReceiveResponse response: MCSResponse_Protocol) {
        /* nothing */
    }

    public func reader(_ reader: MCSAssetReader, hasAvailableDataWithLength length: UInt) {
        nonisolated(unsafe) let reader = reader
        mcs_queue_async {
            self._reader(reader, hasAvailableDataWithLength: length)
        }
    }

    public func reader(_ reader: MCSAssetReader, didAbortWithError error: NSError?) {
        mcs_queue_sync {
            if self.isClosed {
                return
            }
            let err: Error = error ?? (NSError.mcs_error(code: .abortError, userInfo: [
                MCSErrorUserInfoObjectKey: self,
                MCSErrorUserInfoReasonKey: "预加载已被终止!"
            ]) as Error)
            self._didCompleteWithError(err)
        }
    }

    // MARK: - Private (均在 mcs_queue 上执行)

    private func _reader(_ reader: MCSAssetReader, hasAvailableDataWithLength length: UInt) {
        if isDone || isClosed {
            return
        }

        if reader.seek(toOffset: reader.offset + length) {
            loadedLength += length

            let rangeLength = reader.response?.range.length ?? 0
            var progress: Float = rangeLength != 0 ? (Float(loadedLength) * 1.0 / Float(rangeLength)) : 0
            if progress >= 1 { progress = 1 }
            _progress = progress

            MCSPrefetcherDebugLog("\(NSStringFromClass(type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.preload { preloadSize: \(_preloadSize), total: \(reader.response?.totalLength ?? 0), progress: \(progress) };\n")

            if _delegate != nil {
                let delegateQueue = _delegateQueue
                nonisolated(unsafe) let unsafeSelf = self
                delegateQueue.async {
                    unsafeSelf._delegate?.prefetcher(unsafeSelf, progressDidChange: progress)
                }
            }

            if _progress >= 1 || self.reader?.status == .finished {
                _didCompleteWithError(nil)
            }
        }
    }

    private func _didCompleteWithError(_ error: Error?) {
        if isClosed {
            return
        }

        isDone = (error == nil)

        #if DEBUG
        if isDone {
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
        if isClosed {
            return
        }

        isClosed = true
        reader?.abort(with: nil)
        reader = nil

        MCSPrefetcherDebugLog("\(NSStringFromClass(type(of: self))): <\(Unmanaged.passUnretained(self).toOpaque())>.close;\n")
    }
}
