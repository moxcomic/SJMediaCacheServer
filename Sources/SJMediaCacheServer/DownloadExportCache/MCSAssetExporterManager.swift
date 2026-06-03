//
//  MCSAssetExporterManager.swift
//  SJMediaCacheServer
//
//  Created by BD on 2021/3/10.
//
//  本文件由 ObjC 版本 MCSAssetExporterManager.h/.m 转换而来, 行为严格等价。
//  导出器(MCSAssetExporter) + 导出器管理者(MCSAssetExporterManager)。
//  导出基于预加载(MCSPrefetcherManager)实现, 进度从缓存中同步计算。
//

import Foundation
import SJUIKit

// MARK: - 内部通知名
private let MCSAssetExporterProgressDidChangeNotification = Notification.Name("MCSAssetExporterProgressDidChangeNotification")
private let MCSAssetExporterStatusDidChangeNotification = Notification.Name("MCSAssetExporterStatusDidChangeNotification")
private let MCSAssetExporterErrorUserInfoKey = "MCSAssetExporterErrorUserInfoKey"

// MARK: - MCSAssetExporter 导出器(SQLite 持久化模型 + 导出器)
//
// 该类既是 SQLite 模型(MCSSaveable), 又实现导出器协议。
// 使用 @objcMembers 以便 SJSQLite3 通过运行时反射读写属性。
// 内部以信号量(_semaphore)做互斥, 保护 _status / _progress / _task / _URL 等可变状态。
@objcMembers
public final class MCSAssetExporter: NSObject, MCSSaveable, MCSAssetExporter_Protocol, @unchecked Sendable {
    
    // SQLite 字段(主键自增)
    public var id: Int = 0
    public var name: String = ""      // asset name
    public var URLString: String = ""
    public var type: MCSAssetType = .FILE
    
    // 运行时状态(不入库的 URL / progress 见 sql_blacklist)
    private var _URL: URL?
    private var _status: MCSAssetExportStatus = .suspended
    private var _progress: Float = 0
    private var _progressDidChangeExecuteBlock: ((MCSAssetExporter_Protocol) -> Void)?
    private var _statusDidChangeExecuteBlock: ((MCSAssetExporter_Protocol) -> Void)?
    
    private let _semaphore = DispatchSemaphore(value: 1)
    private var _task: MCSPrefetchTask?
    
    // 状态原始值入库字段(SJSQLite3 反射会读取 status 属性), 这里以计算属性桥接 _status。
    public var status: MCSAssetExportStatus {
        get {
            var status: MCSAssetExportStatus = .unknown
            _lockInBlock { status = self._status }
            return status
        }
        set {
            _lockInBlock { self._status = newValue }
        }
    }
    
    public override init() {
        super.init()
        // _semaphore 初值为 1; _status 默认 Suspended。
        _status = .suspended
    }
    
    @objc(initWithURLString:name:type:)
    public init(URLString: String, name: String, type: MCSAssetType) {
        super.init()
        _status = .suspended
        self.URLString = URLString
        self.name = name
        self.type = type
    }
    
    // MARK: - SQLite 模型协议
    
    public static func sql_primaryKey() -> String? {
        return "id"
    }
    
    public static func sql_autoincrementlist() -> [String]? {
        return [sql_primaryKey()!]
    }
    
    public static func sql_blacklist() -> [String]? {
        return ["URL", "progress"]
    }
    
    // MARK: - 导出器协议
    
    public var URL: URL {
        var url: URL = Foundation.URL(fileURLWithPath: "")
        _lockInBlock {
            if self._URL == nil {
                self._URL = Foundation.URL(string: self.URLString)
            }
            if let u = self._URL { url = u }
        }
        return url
    }
    
    public var progress: Float {
        var progress: Float = 0
        _lockInBlock {
            progress = self._status == .finished ? 1.0 : self._progress
        }
        return progress
    }
    
    public var progressDidChangeExecuteBlock: ((MCSAssetExporter_Protocol) -> Void)? {
        get { _progressDidChangeExecuteBlock }
        set { _progressDidChangeExecuteBlock = newValue }
    }
    
    public var statusDidChangeExecuteBlock: ((MCSAssetExporter_Protocol) -> Void)? {
        get { _statusDidChangeExecuteBlock }
        set { _statusDidChangeExecuteBlock = newValue }
    }
    
    public func synchronize() {
        let asset = MCSAssetManager.shared.asset(withName: name, type: type)
        switch type {
        case .FILE:
            _synchronizeForFILEAsset(asset as? FILEAsset)
        case .HLS:
            _synchronizeForHLSAsset(asset as? HLSAsset)
        @unknown default:
            break
        }
    }
    
    public func resume() {
        var isChanged = false
        _lockInBlock {
            switch self._status {
            case .finished, .waiting, .exporting, .cancelled:
                return
            case .unknown, .failed, .suspended:
                if self._URL == nil {
                    self._URL = Foundation.URL(string: self.URLString)
                }
                if self._task != nil {
                    return
                }
                guard let url = self._URL else { return }
                weak var weakSelf = self
                self._task = MCSPrefetcherManager.shared.prefetch(with: url, progress: nil, completed: { error in
                    guard let self = weakSelf else { return }
                    self._prefetchTaskDidComplete(withError: error)
                })
                self._task?.startedExecuteBlock = { _ in
                    guard let self = weakSelf else { return }
                    self._prefetchTaskDidStart()
                }
                self._status = .waiting
                isChanged = true
            @unknown default:
                return
            }
        }
        if isChanged {
            NotificationCenter.default.post(name: MCSAssetExporterStatusDidChangeNotification, object: self)
        }
    }
    
    public func suspend() {
        var isChanged = false
        _lockInBlock {
            switch self._status {
            case .finished, .failed, .cancelled, .suspended:
                return
            case .unknown, .waiting, .exporting:
                if let task = self._task {
                    task.cancel()
                    self._task = nil
                }
                self._status = .suspended
                isChanged = true
            @unknown default:
                return
            }
        }
        if isChanged {
            NotificationCenter.default.post(name: MCSAssetExporterStatusDidChangeNotification, object: self)
        }
    }
    
    public func cancel() {
        var isChanged = false
        _lockInBlock {
            switch self._status {
            case .finished, .cancelled:
                return
            case .unknown, .failed, .suspended, .waiting, .exporting:
                if let task = self._task {
                    task.cancel()
                    self._task = nil
                }
                self._status = .cancelled
                isChanged = true
            @unknown default:
                return
            }
        }
        if isChanged {
            NotificationCenter.default.post(name: MCSAssetExporterStatusDidChangeNotification, object: self)
        }
    }
    
    func willBeRemoved() {
        _lockInBlock {
            if let task = self._task {
                task.cancel()
                self._task = nil
            }
        }
    }
    
    // MARK: - 内部
    
    private func _syncProgress() {
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            switch self._status {
            case .unknown, .waiting, .failed, .suspended, .cancelled, .finished:
                break
            case .exporting:
                self.synchronize()
                DispatchQueue.main.async {
                    self.perform(#selector(self._syncProgressEntry), with: nil, afterDelay: 0.5, inModes: [.common])
                }
            @unknown default:
                break
            }
        }
    }
    
    // 供 perform(_:with:afterDelay:inModes:) 使用的 @objc 入口。
    @objc private func _syncProgressEntry() {
        _syncProgress()
    }
    
    private func _prefetchTaskDidStart() {
        _lockInBlock {
            self._status = .exporting
        }
        _syncProgress()
        NotificationCenter.default.post(name: MCSAssetExporterStatusDidChangeNotification, object: self)
    }
    
    private func _prefetchTaskDidComplete(withError error: Error?) {
        synchronize()
        _lockInBlock {
            self._task = nil
            self._status = error != nil ? .failed : .finished
        }
        var userInfo: [AnyHashable: Any]? = nil
        if let error = error {
            userInfo = [MCSAssetExporterErrorUserInfoKey: error]
        }
        NotificationCenter.default.post(name: MCSAssetExporterStatusDidChangeNotification, object: self, userInfo: userInfo)
    }
    
    private func _lockInBlock(_ task: () -> Void) {
        _semaphore.wait()
        task()
        _semaphore.signal()
    }
    
    private func _synchronizeForFILEAsset(_ asset: FILEAsset?) {
        var isChanged = false
        _lockInBlock {
            if self._status == .finished {
                return
            }
            var progress = self._progress
            let totalLength = asset?.totalLength ?? 0
            if totalLength != 0 {
                var prev: MCSAssetContent_Protocol? = nil
                var length: UInt64 = 0
                asset?.enumerateContentNodes { node, _ in
                    guard let cur = node.longestContent else { return }
                    length += cur.length
                    let prevPosition = (prev?.startPositionInAsset ?? 0) + (prev?.length ?? 0)
                    if prevPosition > cur.startPositionInAsset {
                        length -= (prevPosition - cur.startPositionInAsset)
                    }
                    prev = cur
                }
                progress = Float(length) * 1.0 / Float(totalLength)
            }
            isChanged = progress != self._progress
            if isChanged { self._progress = progress }
        }
        if isChanged {
            NotificationCenter.default.post(name: MCSAssetExporterProgressDidChangeNotification, object: self)
        }
    }
    
    private func _synchronizeForHLSAsset(_ asset: HLSAsset?) {
        var isChanged = false
        _lockInBlock {
            if self._status == .finished {
                return
            }
            var progress = self._progress
            if let asset = asset, asset.parser != nil {
                // 获取所有相关的 asset, 计算进度
                var allAssets: [HLSAsset] = [asset]
                if let subAssets = asset.subAssets {
                    allAssets.append(contentsOf: subAssets)
                }
                var all: Float = 0
                for a in allAssets {
                    all += self._calculateProgress(withHLSAsset: a)
                }
                progress = all / Float(allAssets.count)
            }
            isChanged = progress != self._progress
            if isChanged { self._progress = progress }
        }
        if isChanged {
            NotificationCenter.default.post(name: MCSAssetExporterProgressDidChangeNotification, object: self)
        }
    }
    
    private func _calculateProgress(withHLSAsset asset: HLSAsset) -> Float {
        if asset.parser != nil && asset.tsCount == 0 {
            return 1.0
        }
        guard let tsContents = asset.TsContents(), !tsContents.isEmpty else {
            return 0.0
        }
        var contents = tsContents
        contents.sort { obj1, obj2 in
            if obj1.name == obj2.name && NSEqualRanges(obj1.rangeInAsset, obj2.rangeInAsset) {
                if obj1.length == obj2.length { return false }
                return obj1.length > obj2.length
            }
            return false
        }
        var progress: Float = 0
        var pre: HLSAssetTsContent? = nil
        for content in contents {
            if pre == nil || !(content.name == pre!.name && NSEqualRanges(content.rangeInAsset, pre!.rangeInAsset)) {
                progress += Float(content.length) * 1.0 / Float(content.rangeInAsset.length)
            }
            pre = content
        }
        return progress / Float(asset.tsCount)
    }
}

// MARK: - MCSAssetExporterManager 导出器管理者(单例)
//
// 维护内存中的导出器列表 + SQLite 持久化, 统一管理增删查与状态/进度同步。
// 使用信号量(_semaphore)互斥, 与 ObjC 版严格一致。
@objc(MCSAssetExporterManager)
public final class MCSAssetExporterManager: NSObject, MCSAssetExporterManager_Protocol, @unchecked Sendable {
    
    @objc(shared)
    public static let shared = MCSAssetExporterManager()
    
    private let _sqlite3: SJSQLite3
    private var _observers: NSHashTable<AnyObject>?
    private let _semaphore = DispatchSemaphore(value: 1)
    private var _exporters: [MCSAssetExporter] = []
    
    private var _progressDidChangeToken: NSObjectProtocol?
    private var _statusDidChangeToken: NSObjectProtocol?
    
    private override init() {
        _sqlite3 = MCSDatabase()
        super.init()
        
        _progressDidChangeToken = NotificationCenter.default.addObserver(forName: MCSAssetExporterProgressDidChangeNotification, object: nil, queue: .main) { [weak self] note in
            nonisolated(unsafe) let object = note.object
            DispatchQueue.global().async {
                guard let self = self else { return }
                if let exporter = object as? MCSAssetExporter {
                    self._progressDidChange(exporter)
                }
            }
        }
        _statusDidChangeToken = NotificationCenter.default.addObserver(forName: MCSAssetExporterStatusDidChangeNotification, object: nil, queue: .main) { [weak self] note in
            nonisolated(unsafe) let object = note.object
            nonisolated(unsafe) let userInfo = note.userInfo
            DispatchQueue.global().async {
                guard let self = self else { return }
                let error = userInfo?[MCSAssetExporterErrorUserInfoKey] as? Error
                if let exporter = object as? MCSAssetExporter {
                    self._statusDidChange(exporter, error: error)
                }
            }
        }
    }
    
    deinit {
        if let token = _progressDidChangeToken {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = _statusDidChangeToken {
            NotificationCenter.default.removeObserver(token)
        }
    }
    
    // MARK: - 并发数(直接桥接 prefetch 管理者)
    
    @objc public var maxConcurrentExportCount: Int {
        get { MCSPrefetcherManager.shared.maxConcurrentPrefetchCount }
        set { MCSPrefetcherManager.shared.maxConcurrentPrefetchCount = newValue }
    }
    
    @objc public var allExporters: [MCSAssetExporter_Protocol]? {
        var allExporters: [MCSAssetExporter_Protocol]? = nil
        _lockInBlock {
            // memory
            var exporterIdsInMemory: [NSNumber]? = nil
            if !self._exporters.isEmpty {
                exporterIdsInMemory = self._exporters.map { NSNumber(value: $0.id) }
            }
            // disk
            var conditions: [SJSQLite3Condition]? = nil
            if let ids = exporterIdsInMemory, !ids.isEmpty {
                conditions = [SJSQLite3Condition.condition(column: "id", notIn: ids)]
            }
            let exportersInDisk = self._sqlite3.objects(for: MCSAssetExporter.self, conditions: conditions, orderBy: nil, error: nil) as? [MCSAssetExporter]
            if let disk = exportersInDisk, !disk.isEmpty {
                self._exporters.append(contentsOf: disk)
            }
            // results
            if !self._exporters.isEmpty {
                allExporters = self._exporters
            }
        }
        return allExporters
    }
    
    @objc public var countOfBytesAllExportedAssets: UInt64 {
        return MCSAssetCacheManager.shared.countOfBytesAllCaches - MCSAssetCacheManager.shared.countOfBytesRemovableCaches
    }
    
    /// 注册观察者。导出的相关回调会通知该观察者。
    @objc public func registerObserver(_ observer: MCSAssetExportObserver) {
        _lockInBlock {
            if self._observers == nil {
                self._observers = NSHashTable.weakObjects()
            }
            self._observers?.add(observer)
        }
    }
    
    /// 移除观察。监听是自动移除的, 在观察者释放时并不需要显式调用该方法。
    @objc public func removeObserver(_ observer: MCSAssetExportObserver) {
        _lockInBlock {
            self._observers?.remove(observer)
        }
    }
    
    /// 添加一个导出任务。
    @objc public func exportAsset(withURL URL: URL) -> MCSAssetExporter_Protocol? {
        if URL.absoluteString.isEmpty {
            return nil
        }
        var exporter: MCSAssetExporter? = nil
        _lockInBlock {
            exporter = self._exportAsset(withURL: URL)
        }
        exporter?.synchronize()
        return exporter
    }
    
    /// 删除导出的资源。
    @objc public func removeAsset(withURL URL: URL) {
        if URL.absoluteString.isEmpty {
            return
        }
        var isRemoved = false
        _lockInBlock {
            let name = MCSURL.shared.assetName(for: URL)
            if let exporter = self._exporterInCaches(forName: name) {
                exporter.willBeRemoved()
                if let idx = self._exporters.firstIndex(where: { $0 === exporter }) {
                    self._exporters.remove(at: idx)
                }
                _ = self._sqlite3.removeObject(for: MCSAssetExporter.self, primaryKeyValue: NSNumber(value: exporter.id), error: nil)
                MCSAssetCacheManager.shared.setProtected(false, forCacheWithURL: URL)
                _ = MCSAssetCacheManager.shared.removeCache(withURL: URL)
                isRemoved = true
            }
        }
        if isRemoved {
            for case let observer as MCSAssetExportObserver in (_observers?.allObjects ?? []) {
                observer.exporterManager?(self, didRemoveAssetWithURL: URL)
            }
        }
    }
    
    /// 删除全部。
    @objc public func removeAllAssets() {
        var isRemoved = false
        _lockInBlock {
            var exporterIdsInMemory: [NSNumber]? = nil
            if !self._exporters.isEmpty {
                exporterIdsInMemory = self._exporters.map { NSNumber(value: $0.id) }
            }
            var conditions: [SJSQLite3Condition]? = nil
            if let ids = exporterIdsInMemory, !ids.isEmpty {
                conditions = [SJSQLite3Condition.condition(column: "id", notIn: ids)]
            }
            let exportersInDisk = self._sqlite3.objects(for: MCSAssetExporter.self, conditions: conditions, orderBy: nil, error: nil) as? [MCSAssetExporter] ?? []
            let exportersInMemory = self._exporters
            
            var allExporters: [MCSAssetExporter] = []
            if !exportersInDisk.isEmpty {
                allExporters.append(contentsOf: exportersInDisk)
            }
            if !exportersInMemory.isEmpty {
                allExporters.append(contentsOf: exportersInMemory)
            }
            
            if !allExporters.isEmpty {
                self._exporters.removeAll()
                _ = self._sqlite3.removeAllObjects(for: MCSAssetExporter.self, error: nil)
                for exporter in allExporters {
                    exporter.willBeRemoved()
                    let asset = MCSAssetManager.shared.asset(withName: exporter.name, type: exporter.type)
                    MCSAssetCacheManager.shared.setProtected(false, forCacheWithAsset: asset)
                    if let asset = asset {
                        _ = MCSAssetCacheManager.shared.removeCache(withAsset: asset)
                    }
                }
                isRemoved = true
            }
        }
        if isRemoved {
            for case let observer as MCSAssetExportObserver in (_observers?.allObjects ?? []) {
                observer.exporterManagerDidRemoveAllAssets?(self)
            }
        }
    }
    
    /// 查询状态。
    @objc public func status(withURL URL: URL) -> MCSAssetExportStatus {
        var status: MCSAssetExportStatus = .unknown
        if !URL.absoluteString.isEmpty {
            _lockInBlock {
                let name = MCSURL.shared.assetName(for: URL)
                let exporter = self._exporterInCaches(forName: name)
                status = exporter?.status ?? .unknown
            }
        }
        return status
    }
    
    /// 查询进度。
    @objc public func progress(withURL URL: URL) -> Float {
        var progress: Float = 0.0
        if !URL.absoluteString.isEmpty {
            _lockInBlock {
                let name = MCSURL.shared.assetName(for: URL)
                let exporter = self._exporterInCaches(forName: name)
                progress = exporter?.progress ?? 0.0
            }
        }
        return progress
    }
    
    /// 同步缓存, 更新缓存进度。
    @objc public func synchronizeForExporter(withAssetURL URL: URL) {
        if !URL.absoluteString.isEmpty {
            _lockInBlock {
                let name = MCSURL.shared.assetName(for: URL)
                let exporter = self._exporterInCaches(forName: name)
                exporter?.synchronize()
            }
        }
    }
    
    @objc public func synchronize() {
        _lockInBlock {
            for exporter in self._exporters {
                exporter.synchronize()
            }
        }
    }
    
    public func exports(forMask mask: MCSAssetExportStatusQueryMask) -> [MCSAssetExporter_Protocol]? {
        var retv: [MCSAssetExporter_Protocol]? = nil
        _lockInBlock {
            retv = self._exportersInCaches(forMask: mask)
        }
        return retv
    }
    
    // MARK: - 内部
    
    private func _lockInBlock(_ task: () -> Void) {
        _semaphore.wait()
        task()
        _semaphore.signal()
    }
    
    private func _exportAsset(withURL URL: URL) -> MCSAssetExporter {
        let name = MCSURL.shared.assetName(for: URL)
        if let exporter = _exporterInCaches(forName: name) {
            return exporter
        }
        let type = MCSURL.shared.assetType(for: URL)
        let exporter = MCSAssetExporter(URLString: URL.absoluteString, name: name, type: type)
        MCSAssetCacheManager.shared.setProtected(true, forCacheWithURL: URL)
        _ = _sqlite3.save(exporter, error: nil)
        _exporters.append(exporter)
        return exporter
    }
    
    // memory + disk
    private func _exporterInCaches(forName name: String) -> MCSAssetExporter? {
        // memory
        var exporter = _exporterInMemory(forName: name)
        if exporter == nil {
            // disk
            exporter = _sqlite3.objects(for: MCSAssetExporter.self, conditions: [
                SJSQLite3Condition.condition(column: "name", value: name)
            ], orderBy: nil, error: nil)?.first as? MCSAssetExporter
            // add into memory
            if let exporter = exporter {
                _exporters.append(exporter)
            }
        }
        return exporter
    }
    
    private func _exporterInMemory(forName name: String) -> MCSAssetExporter? {
        for exporter in _exporters {
            if exporter.name == name {
                return exporter
            }
        }
        return nil
    }
    
    // memory + disk
    private func _exportersInCaches(forMask mask: MCSAssetExportStatusQueryMask) -> [MCSAssetExporter]? {
        // memory
        let mem = _exportersInMemory(forMask: mask)
        var notIn: [NSNumber] = [NSNumber(value: 0)]
        for exporter in mem ?? [] {
            notIn.append(NSNumber(value: exporter.id))
        }
        
        // disk
        var queryStatus: [NSNumber] = []
        if mask.contains(.unknown)   { queryStatus.append(NSNumber(value: MCSAssetExportStatus.unknown.rawValue)) }
        if mask.contains(.waiting)   { queryStatus.append(NSNumber(value: MCSAssetExportStatus.waiting.rawValue)) }
        if mask.contains(.exporting) { queryStatus.append(NSNumber(value: MCSAssetExportStatus.exporting.rawValue)) }
        if mask.contains(.finished)  { queryStatus.append(NSNumber(value: MCSAssetExportStatus.finished.rawValue)) }
        if mask.contains(.failed)    { queryStatus.append(NSNumber(value: MCSAssetExportStatus.failed.rawValue)) }
        if mask.contains(.suspended) { queryStatus.append(NSNumber(value: MCSAssetExportStatus.suspended.rawValue)) }
        if mask.contains(.cancelled) { queryStatus.append(NSNumber(value: MCSAssetExportStatus.cancelled.rawValue)) }
        
        let disk = _sqlite3.objects(for: MCSAssetExporter.self, conditions: [
            SJSQLite3Condition.condition(column: "id", notIn: notIn),
            SJSQLite3Condition.condition(column: "status", in: queryStatus)
        ], orderBy: nil, error: nil) as? [MCSAssetExporter] ?? []
        // add into memory
        if !disk.isEmpty {
            _exporters.append(contentsOf: disk)
        }
        
        var retv: [MCSAssetExporter]? = nil
        let memCount = mem?.count ?? 0
        if memCount != 0 || !disk.isEmpty {
            retv = []
            if let mem = mem, !mem.isEmpty {
                retv?.append(contentsOf: mem)
            }
            if !disk.isEmpty {
                retv?.append(contentsOf: disk)
            }
        }
        return retv
    }
    
    private func _exportersInMemory(forMask mask: MCSAssetExportStatusQueryMask) -> [MCSAssetExporter]? {
        var retv: [MCSAssetExporter]? = nil
        for exporter in _exporters {
            if mask.contains(MCSAssetExportStatusQueryMask(rawValue: 1 << exporter.status.rawValue)) {
                if retv == nil { retv = [] }
                retv?.append(exporter)
            }
        }
        return retv
    }
    
    private func _statusDidChange(_ exporter: MCSAssetExporter, error: Error?) {
        let status = exporter.status
        if status == .cancelled {
            _lockInBlock {
                let asset = MCSAssetManager.shared.asset(withName: exporter.name, type: exporter.type)
                MCSAssetCacheManager.shared.setProtected(false, forCacheWithAsset: asset)
                if let idx = self._exporters.firstIndex(where: { $0 === exporter }) {
                    self._exporters.remove(at: idx)
                }
                _ = self._sqlite3.removeObject(for: MCSAssetExporter.self, primaryKeyValue: NSNumber(value: exporter.id), error: nil)
            }
        }
        else {
            // 将状态同步数据库。
            // 状态处于 Waiting, Exporting 时不需要同步至数据库, 仅维护 exporter 在内存中的状态即可。
            // 当再次启动 App 时, 状态将在 Suspended, Failed, Finished 之间。
            switch exporter.status {
            case .finished, .failed, .suspended:
                _ = _sqlite3.updateObjects([exporter], forKeys: ["status"], error: nil)
            case .unknown, .cancelled, .waiting, .exporting:
                break
            @unknown default:
                break
            }
        }
        DispatchQueue.main.async {
            if let block = exporter.statusDidChangeExecuteBlock {
                block(exporter)
            }
            for case let observer as MCSAssetExportObserver in (self._observers?.allObjects ?? []) {
                observer.exporter?(exporter, statusDidChange: status)
            }
            if status == .failed {
                for case let observer as MCSAssetExportObserver in (self._observers?.allObjects ?? []) {
                    observer.exporter?(exporter, failedWithError: error)
                }
            }
        }
    }
    
    private func _progressDidChange(_ exporter: MCSAssetExporter) {
        DispatchQueue.main.async {
            if let block = exporter.progressDidChangeExecuteBlock {
                block(exporter)
            }
            for case let observer as MCSAssetExportObserver in (self._observers?.allObjects ?? []) {
                observer.exporter?(exporter, progressDidChange: exporter.progress)
            }
        }
    }
}

/*
 v2:
    - 需要对缓存管理进行改造
        - asset 增加常驻标记
        - removeAllCaches 将不可用
        - 需要重新提供删除相关的方法
        - 需要提供常驻资源占用的缓存
        - 需要提供正常请求占用的缓存
    - 增加 syncFromCache 方法, 用于同步进度
    - 增加自己的状态
 */
