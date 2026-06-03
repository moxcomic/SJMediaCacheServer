//
//  MCSPrefetcherManager.swift
//  CocoaAsyncSocket
//
//  Created by BlueDancer on 2020/6/12.
//
//  预加载管理器(单例)。用一个 OperationQueue 调度多个预加载任务。
//  每个 MCSPrefetchOperation 是一个异步 NSOperation, 内部持有 FILE / HLS prefetcher。
//

import Foundation

// MARK: - MCSPrefetchOperation

/// 异步预加载操作。对外作为 MCSPrefetchTask 返回。
/// 并发: 用 DispatchSemaphore 保护 isCancelled / isExecuting / isFinished 等状态,
///        与 ObjC 版逐字对应。
private final class MCSPrefetchOperation: Operation, MCSPrefetchTask, MCSPrefetcherDelegate, @unchecked Sendable {

    private var _prefetcher: MCSPrefetcher?
    private let _isPrefetchAllMode: Bool
    private let _semaphore: DispatchSemaphore
    private var _isCancelled: Bool = false
    private var _isExecuting: Bool = false
    private var _isFinished: Bool = false

    private let _preloadSize: UInt
    private let _numberOfPreloadedFiles: UInt
    private let _URL: URL
    private let _mcs_progressBlock: ((Float) -> Void)?
    private let _mcs_completionBlock: ((Error?) -> Void)?

    private var _startedExecuteBlock: ((MCSPrefetchTask) -> Void)?

    // MARK: MCSPrefetchTask

    var preloadSize: UInt { _preloadSize }
    var URL: URL { _URL }
    var startedExecuteBlock: ((MCSPrefetchTask) -> Void)? {
        get { _startedExecuteBlock }
        set { _startedExecuteBlock = newValue }
    }

    // MARK: Init

    init(url URL: URL, preloadSize bytes: UInt, progress progressBlock: ((Float) -> Void)?, completed completionBlock: ((Error?) -> Void)?) {
        _semaphore = DispatchSemaphore(value: 1)
        _URL = URL
        _preloadSize = bytes
        _numberOfPreloadedFiles = 0
        _isPrefetchAllMode = false
        _mcs_progressBlock = progressBlock
        _mcs_completionBlock = completionBlock
        super.init()
    }

    init(url URL: URL, numberOfPreloadedFiles num: UInt, progress progressBlock: ((Float) -> Void)?, completed completionBlock: ((Error?) -> Void)?) {
        _semaphore = DispatchSemaphore(value: 1)
        _URL = URL
        _preloadSize = 0
        _numberOfPreloadedFiles = num
        _isPrefetchAllMode = false
        _mcs_progressBlock = progressBlock
        _mcs_completionBlock = completionBlock
        super.init()
    }

    init(url URL: URL, progress progressBlock: ((Float) -> Void)?, completed completionBlock: ((Error?) -> Void)?) {
        _semaphore = DispatchSemaphore(value: 1)
        _URL = URL
        _preloadSize = 0
        _numberOfPreloadedFiles = 0
        _isPrefetchAllMode = true
        _mcs_progressBlock = progressBlock
        _mcs_completionBlock = completionBlock
        super.init()
    }

    // MARK: MCSPrefetcherDelegate

    func prefetcher(_ prefetcher: MCSPrefetcher, progressDidChange progress: Float) {
        if let block = _mcs_progressBlock {
            block(progress)
        }
    }

    func prefetcher(_ prefetcher: MCSPrefetcher, didCompleteWithError error: Error?) {
        _completeOperationIfExecuting()

        if let block = _mcs_completionBlock {
            block(error)
        }
    }

    // MARK: NSOperation

    override func start() {
        willChangeValue(forKey: "isExecuting")
        _isExecuting = true
        didChangeValue(forKey: "isExecuting")

        _semaphore.wait()
        if _isCancelled {
            _semaphore.signal()
            _completeOperationIfExecuting()
            return
        }
        _semaphore.signal()

        let type = MCSURL.shared.assetType(for: _URL)
        switch type {
        case .FILE:
            _prefetcher = (_isPrefetchAllMode || _numberOfPreloadedFiles != 0) ?
                FILEPrefetcher(url: _URL, delegate: self, delegateQueue: DispatchQueue.main) :
                FILEPrefetcher(url: _URL, preloadSize: _preloadSize, delegate: self, delegateQueue: DispatchQueue.main)
        case .HLS:
            if _isPrefetchAllMode {
                _prefetcher = HLSPrefetcher(url: _URL, delegate: self, delegateQueue: DispatchQueue.main)
            } else {
                _prefetcher = _numberOfPreloadedFiles != 0 ?
                    HLSPrefetcher(url: _URL, numberOfPreloadedFiles: _numberOfPreloadedFiles, delegate: self, delegateQueue: DispatchQueue.main) :
                    HLSPrefetcher(url: _URL, preloadSize: _preloadSize, delegate: self, delegateQueue: DispatchQueue.main)
            }
        @unknown default:
            break
        }
        _prefetcher?.prepare()

        if let block = _startedExecuteBlock {
            block(self)
        }
    }

    override func cancel() {
        _semaphore.wait()
        _isCancelled = true
        _semaphore.signal()
        _completeOperationIfExecuting()
    }

    private func _completeOperationIfExecuting() {
        if !_isExecuting || _isFinished { return }

        willChangeValue(forKey: "isFinished")
        willChangeValue(forKey: "isExecuting")

        var isChanged = false
        _semaphore.wait()
        if !_isFinished {
            _prefetcher?.close()
            _prefetcher = nil
            _isExecuting = false
            _isFinished = true
            isChanged = true
        }
        _semaphore.signal()

        if isChanged {
            didChangeValue(forKey: "isExecuting")
            didChangeValue(forKey: "isFinished")
        }
    }

    override var isAsynchronous: Bool {
        return true
    }

    override var isExecuting: Bool {
        return _isExecuting
    }

    override var isFinished: Bool {
        return _isFinished
    }

    override var isCancelled: Bool {
        return false
    }

    override var description: String {
        return "\(NSStringFromClass(type(of: self))):<\(Unmanaged.passUnretained(self).toOpaque())> { isExecuting: \(_isExecuting), isFinished: \(_isFinished), isCancelled: \(_isCancelled) };"
    }
}

// MARK: - MCSPrefetcherManager

@objc(MCSPrefetcherManager)
public final class MCSPrefetcherManager: NSObject, @unchecked Sendable {

    private let operationQueue: OperationQueue

    @objc(shared)
    public static let shared = MCSPrefetcherManager()

    private override init() {
        operationQueue = OperationQueue()
        operationQueue.maxConcurrentOperationCount = 1
        operationQueue.qualityOfService = .background
        super.init()
    }

    @objc public var maxConcurrentPrefetchCount: Int {
        get { operationQueue.maxConcurrentOperationCount }
        set { operationQueue.maxConcurrentOperationCount = newValue }
    }

    @objc(prefetchWithURL:progress:completed:)
    @discardableResult
    public func prefetch(with URL: URL?, progress progressBlock: ((Float) -> Void)?, completed completionBlock: ((Error?) -> Void)?) -> MCSPrefetchTask? {
        guard let URL = URL else { return nil }
        let operation = MCSPrefetchOperation(url: URL, progress: progressBlock, completed: completionBlock)
        operationQueue.addOperation(operation)
        return operation
    }

    @objc(prefetchWithURL:preloadSize:)
    @discardableResult
    public func prefetch(with URL: URL?, preloadSize: UInt) -> MCSPrefetchTask? {
        return prefetch(with: URL, preloadSize: preloadSize, progress: nil, completed: nil)
    }

    @objc(prefetchWithURL:preloadSize:progress:completed:)
    @discardableResult
    public func prefetch(with URL: URL?, preloadSize: UInt, progress progressBlock: ((Float) -> Void)?, completed completionBlock: ((Error?) -> Void)?) -> MCSPrefetchTask? {
        guard let URL = URL, preloadSize != 0 else { return nil }
        let operation = MCSPrefetchOperation(url: URL, preloadSize: preloadSize, progress: progressBlock, completed: completionBlock)
        operationQueue.addOperation(operation)
        return operation
    }

    @objc(prefetchWithURL:numberOfPreloadedFiles:progress:completed:)
    @discardableResult
    public func prefetch(with URL: URL?, numberOfPreloadedFiles num: UInt, progress progressBlock: ((Float) -> Void)?, completed completionBlock: ((Error?) -> Void)?) -> MCSPrefetchTask? {
        guard let URL = URL, num != 0 else { return nil }
        let operation = MCSPrefetchOperation(url: URL, numberOfPreloadedFiles: num, progress: progressBlock, completed: completionBlock)
        operationQueue.addOperation(operation)
        return operation
    }

    @objc public func cancelAllPrefetchTasks() {
        operationQueue.cancelAllOperations()
    }
}
