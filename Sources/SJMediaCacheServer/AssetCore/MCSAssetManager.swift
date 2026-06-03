//
//  MCSAssetManager.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2020/6/3.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  说明: 由 MCSAssetManager.h / MCSAssetManager.m 转换而来。
//  资源管理器单例: 负责资源 (FILEAsset / HLSAsset) 的创建、缓存、查询、删除,
//  以及使用日志 (MCSAssetUsageLog) 的维护与定期落库。
//
//  并发: 严格保持原实现 —— 所有可变状态 (mAssets / mUsageLogs / mReaders /
//  mCountOfAllAssets) 与数据库读写均在 `mcs_queue` 串行队列上访问。
//  非 Sendable 的局部值通过队列闭包内捕获 (nonisolated(unsafe)) 实现跨域。
//

import Foundation
import SJUIKit

// 与 ObjC 的 typedef 对齐 (用于 notIn: 字典的 key/value 语义说明)。
public typealias MCSAssetTypeNumber = NSNumber
public typealias MCSAssetIDNumber = NSNumber

public final class MCSAssetManager: NSObject, MCSAssetReaderObserver, @unchecked Sendable {
    public static let shared = MCSAssetManager()

    private var mCountOfAllAssets: UInt = 0
    private var mAssets: [String: MCSAsset] = [:]
    private var mUsageLogs: [String: MCSAssetUsageLog] = [:]
    private var mReaders: NSHashTable<AnyObject>? = nil
    private let mSqlite3: SJSQLite3

    /// 读取数据时的解码回调 (可用于解密)。
    public var readDataDecoder: ((URLRequest, UInt, Data) -> Data)? = nil

    private override init() {
        mSqlite3 = MCSDatabase()
        super.init()
        mCountOfAllAssets = UInt(mSqlite3.countOfObjects(for: MCSAssetUsageLog.self, conditions: nil, error: nil))

        NotificationCenter.default.addObserver(self, selector: #selector(_assetMetadataDidLoad(_:)), name: MCSAssetMetadataDidLoadNotification, object: nil)

        _syncUsageLogsRecursively()
    }

    // MARK: -

    public func asset(with URL: URL) -> MCSAsset? {
        let type = MCSURL.shared.assetType(for: URL)
        let name = MCSURL.shared.assetName(for: URL)
        return _createAsset(withName: name, type: type)
    }

    public func asset(withName name: String, type: MCSAssetType) -> MCSAsset? {
        return _createAsset(withName: name, type: type)
    }

    public func asset(forAssetId assetId: Int, type: MCSAssetType) -> MCSAsset? {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) var asset: MCSAsset? = nil
        mcs_queue_sync {
            asset = me._asset(forAssetId: assetId, type: type)
        }
        return asset
    }

    public func isAssetStored(forURL URL: URL) -> Bool {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) var asset: MCSAsset? = nil
        mcs_queue_sync {
            let name = MCSURL.shared.assetName(for: URL)
            let type = MCSURL.shared.assetType(for: URL)
            asset = me._asset(forName: name, type: type)
        }
        return asset?.isStored ?? false
    }

    public func reader(withRequest proxyRequest: URLRequest, networkTaskPriority: Float, delegate: MCSAssetReaderDelegate) -> MCSAssetReader? {
        guard let proxyURL = proxyRequest.url else { return nil }
        let URL = MCSURL.shared.url(withProxyURL: proxyURL)
        let type = MCSURL.shared.assetType(for: proxyURL)
        let request = (proxyRequest as NSURLRequest).mcs_request(withRedirectURL: URL)
        var reader: MCSAssetReader? = nil
        switch type {
        case .FILE:
            if let asset = asset(with: proxyURL) as? FILEAsset {
                reader = FILEAssetReader(asset: asset, request: request as URLRequest, networkTaskPriority: networkTaskPriority, readDataDecoder: readDataDecoder, delegate: delegate)
            }
        case .HLS:
            // 如果 proxyURL 带有播放列表后缀, 则该 proxyRequest 可能在请求一个 sub-asset。
            let isPlaylistRequest = proxyURL.lastPathComponent.hasSuffix(HLS_SUFFIX_INDEX)
            if let asset = asset(with: isPlaylistRequest ? URL : proxyURL) as? HLSAsset {
                if isPlaylistRequest {
                    let root = self.asset(with: proxyURL) as? HLSAsset
                    let isRootAsset = root !== asset
                    if isRootAsset { asset.root = root }
                }
                let dataType = MCSURL.shared.dataType(forProxyURL: proxyURL)
                reader = HLSAssetReader(asset: asset, request: request as NSURLRequest, dataType: dataType, networkTaskPriority: networkTaskPriority, readDataDecoder: readDataDecoder, delegate: delegate)
            }
        @unknown default:
            break
        }
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let outReader = reader
        mcs_queue_sync {
            if let r = outReader {
                if me.mReaders == nil {
                    me.mReaders = NSHashTable<AnyObject>(options: [.strongMemory, .opaquePersonality], capacity: 0)
                }
                r.registerObserver(me)
                me.mReaders?.add(r)
            }
        }
        return reader
    }

    public func removeAsset(forURL URL: URL) {
        if URL.absoluteString.isEmpty {
            return
        }
        nonisolated(unsafe) let me = self
        mcs_queue_sync {
            let type = MCSURL.shared.assetType(for: URL)
            let name = MCSURL.shared.assetName(for: URL)
            if let asset = me._asset(forName: name, type: type) {
                me._removeAssets(in: [asset])
            }
        }
    }

    public func removeAsset(_ asset: MCSAsset?) {
        guard let asset = asset else {
            return
        }
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inAsset = asset
        mcs_queue_sync {
            me._removeAssets(in: [inAsset])
        }
    }

    public func removeAssets(in array: [MCSAsset]) {
        if array.isEmpty {
            return
        }
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inArray = array
        mcs_queue_sync {
            me._removeAssets(in: inArray)
        }
    }

    public var countOfBytesAllAssets: UInt64 {
        return MCSRootDirectory.size - MCSRootDirectory.databaseSize
    }

    public var countOfAllAssets: Int {
        nonisolated(unsafe) let me = self
        var count = 0
        mcs_queue_sync {
            count = Int(me.mCountOfAllAssets)
        }
        return count
    }

    public func countOfBytesNotIn(_ assets: [MCSAssetTypeNumber: [MCSAssetIDNumber]]?) -> UInt64 {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inAssets = assets
        var size: UInt64 = 0
        mcs_queue_sync {
            let results = me._assetsNotIn(inAssets)
            for asset in results ?? [] {
                size += FileManager.default.mcs_directorySize(atPath: asset.path)
            }
        }
        return size
    }

    /// 读取中的资源不会被删除。
    public func removeAssets(forLastReadingTime timeLimit: TimeInterval, notIn assets: [MCSAssetTypeNumber: [MCSAssetIDNumber]]?) {
        removeAssets(forLastReadingTime: timeLimit, notIn: assets, countLimit: NSNotFound)
    }

    /// 读取中的资源不会被删除。
    public func removeAssets(forLastReadingTime timeLimit: TimeInterval, notIn assets: [MCSAssetTypeNumber: [MCSAssetIDNumber]]?, countLimit: Int) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inAssets = assets
        mcs_queue_sync {
            // 过滤被使用中的资源
            var readwriteFileAssets = Set<NSNumber>()
            var readwriteHLSAssets = Set<NSNumber>()
            for (_, asset) in me.mAssets {
                if asset.readwriteCount > 0 {
                    if asset.type == .FILE {
                        readwriteFileAssets.insert(NSNumber(value: asset.id))
                    } else {
                        readwriteHLSAssets.insert(NSNumber(value: asset.id))
                    }
                }
            }

            // not in
            if let inAssets = inAssets {
                for (key, obj) in inAssets {
                    if key.intValue == MCSAssetType.FILE.rawValue {
                        readwriteFileAssets.formUnion(obj)
                    } else {
                        readwriteHLSAssets.formUnion(obj)
                    }
                }
            }

            // 全部处于使用中
            let count = readwriteFileAssets.count + readwriteHLSAssets.count
            if count == Int(me.mCountOfAllAssets) {
                return
            }

            me._syncUsageLogs()

            readwriteFileAssets.insert(NSNumber(value: 0))
            readwriteHLSAssets.insert(NSNumber(value: 0))

            let s0 = readwriteFileAssets.map { $0.stringValue }.joined(separator: ",")
            let s1 = readwriteHLSAssets.map { $0.stringValue }.joined(separator: ",")

            var rows: [SJSQLite3RowData]? = nil
            if countLimit != NSNotFound {
                rows = me.mSqlite3.exec("SELECT * FROM MCSAssetUsageLog WHERE ( (asset NOT IN (\(s0)) AND assetType = 0) OR (asset NOT IN (\(s1)) AND assetType = 1) )  AND updatedTime <= \(timeLimit)  ORDER BY updatedTime ASC, usageCount ASC  LIMIT 0, \(countLimit);", error: nil)
            } else {
                rows = me.mSqlite3.exec("SELECT * FROM MCSAssetUsageLog WHERE ( (asset NOT IN (\(s0)) AND assetType = 0) OR (asset NOT IN (\(s1)) AND assetType = 1) )  AND updatedTime <= \(timeLimit);", error: nil)
            }
            guard let rows = rows,
                  let logs = me.mSqlite3.objects(for: MCSAssetUsageLog.self, rowDatas: rows, error: nil) as? [MCSAssetUsageLog],
                  !logs.isEmpty else {
                return
            }

            // 删除
            var results: [MCSAsset] = []
            for log in logs {
                if let asset = me._asset(forAssetId: log.asset, type: log.assetType) {
                    results.append(asset)
                }
            }

            me._removeAssets(in: results)
        }
    }

    public func removeAssetsNotIn(_ assets: [MCSAssetTypeNumber: [MCSAssetIDNumber]]?) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inAssets = assets
        mcs_queue_sync {
            let results = me._assetsNotIn(inAssets)
            // 删除
            me._removeAssets(in: results ?? [])
        }
    }

    // MARK: - MCSAssetReaderObserver

    public func reader(_ reader: MCSAssetReader, statusDidChange status: MCSReaderStatus) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let inReader = reader
        mcs_queue_sync {
            switch status {
            case .unknown, .preparing:
                break
            case .readyToRead:
                guard let asset = inReader.asset else { return }
                var log = me.mUsageLogs[asset.name]
                if log == nil {
                    log = (me.mSqlite3.objects(for: MCSAssetUsageLog.self, conditions: [
                        SJSQLite3Condition.condition(column: "asset", value: NSNumber(value: asset.id)),
                        SJSQLite3Condition.condition(column: "assetType", value: NSNumber(value: asset.type.rawValue))
                    ], orderBy: nil, error: nil) as? [MCSAssetUsageLog])?.first
                    me.mUsageLogs[asset.name] = log
                }

                if let log = log {
                    log.usageCount += 1
                    log.updatedTime = Date().timeIntervalSince1970
                }
            case .finished, .aborted:
                inReader.removeObserver(me)
                me.mReaders?.remove(inReader)
            @unknown default:
                break
            }
        }
    }

    // MARK: -

    private func _syncToDatabase(_ saveable: MCSSaveable?) {
        if let saveable = saveable {
            _ = mSqlite3.save(saveable, error: nil)
        }
    }

    private func _syncUsageLogs() {
        if !mUsageLogs.isEmpty {
            _ = mSqlite3.updateObjects(Array(mUsageLogs.values), forKeys: ["usageCount", "updatedTime"], error: nil)
            mUsageLogs.removeAll()
        }
    }

    private func _syncUsageLogsRecursively() {
        nonisolated(unsafe) let me = self
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 30) {
            mcs_queue_sync {
                me._syncUsageLogs()
            }
            me._syncUsageLogsRecursively()
        }
    }

    // MARK: -

    private func _asset(forName name: String, type: MCSAssetType) -> MCSAsset? {
        var asset = mAssets[name]
        if asset == nil {
            asset = _assetInTable(forType: type, conditions: [
                SJSQLite3Condition.condition(column: "name", value: name)
            ])
        }
        return asset
    }

    private func _asset(forAssetId assetId: Int, type: MCSAssetType) -> MCSAsset? {
        var asset: MCSAsset? = nil
        for (_, obj) in mAssets {
            if obj.type == type && obj.id == assetId {
                asset = obj
                break
            }
        }

        if asset == nil {
            asset = _assetInTable(forType: type, conditions: [
                SJSQLite3Condition.condition(column: "id", value: NSNumber(value: assetId))
            ])
        }
        return asset
    }

    private func _assetInTable(forType type: MCSAssetType, conditions: [SJSQLite3Condition]) -> MCSAsset? {
        let cls: AnyClass = _assetClass(forType: type)
        let asset = (mSqlite3.objects(for: cls, conditions: conditions, orderBy: nil, error: nil) as? [MCSAsset])?.first

        if let asset = asset {
            asset.prepare()
            mAssets[asset.name] = asset
        }
        return asset
    }

    private func _createAsset(withName name: String, type: MCSAssetType) -> MCSAsset? {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) var asset: MCSAsset? = nil
        mcs_queue_sync {
            asset = me._asset(forName: name, type: type)
            if asset == nil {
                let cls: AnyClass = me._assetClass(forType: type)
                // create asset
                let assetType = cls as! MCSAsset.Type
                let newAsset = assetType.init(name: name)
                asset = newAsset
                me._syncToDatabase(newAsset) // save asset
                me.mCountOfAllAssets += 1

                newAsset.prepare()
                me.mAssets[name] = newAsset

                var log = (me.mSqlite3.objects(for: MCSAssetUsageLog.self, conditions: [
                    SJSQLite3Condition.condition(column: "asset", value: NSNumber(value: newAsset.id)),
                    SJSQLite3Condition.condition(column: "assetType", value: NSNumber(value: type.rawValue))
                ], orderBy: nil, error: nil) as? [MCSAssetUsageLog])?.first
                // create log
                if log == nil {
                    let newLog = MCSAssetUsageLog(asset: newAsset)
                    log = newLog
                    me._syncToDatabase(newLog) // save log
                }
                me.mUsageLogs[name] = log
            }
        }
        return asset
    }

    @objc private func _assetMetadataDidLoad(_ note: Notification) {
        nonisolated(unsafe) let me = self
        nonisolated(unsafe) let object = note.object as? MCSSaveable
        mcs_queue_async {
            me._syncToDatabase(object)
        }
    }

    private func _removeAssets(in assets: [MCSAsset]) {
        if assets.isEmpty {
            return
        }

        for r in assets {
            if let readers = mReaders {
                for obj in readers.allObjects {
                    if let reader = obj as? MCSAssetReader, reader.asset === r {
                        reader.abort(with: NSError.mcs_error(code: .abortError, userInfo: [
                            MCSErrorUserInfoObjectKey: r,
                            MCSErrorUserInfoReasonKey: "资源缓存将要被删除!"
                        ]))
                    }
                }
            }

            try? FileManager.default.removeItem(atPath: r.path)
            _ = mSqlite3.removeObject(for: type(of: r), primaryKeyValue: NSNumber(value: r.id), error: nil)
            _ = mSqlite3.removeAllObjects(for: MCSAssetUsageLog.self, conditions: [
                SJSQLite3Condition.condition(column: "asset", value: NSNumber(value: r.id)),
                SJSQLite3Condition.condition(column: "assetType", value: NSNumber(value: r.type.rawValue))
            ], error: nil)
            mAssets.removeValue(forKey: r.name)
            mUsageLogs.removeValue(forKey: r.name)
        }

        mCountOfAllAssets -= UInt(assets.count)
    }

    private func _assetClass(forType type: MCSAssetType) -> AnyClass {
        return type == .FILE ? FILEAsset.self : HLSAsset.self
    }

    private func _assetsNotIn(_ assets: [MCSAssetTypeNumber: [MCSAssetIDNumber]]?) -> [MCSAsset]? {
        var FILEAssets = Set<NSNumber>()
        var HLSAssets = Set<NSNumber>()
        // not in
        if let assets = assets {
            for (key, obj) in assets {
                if key.intValue == MCSAssetType.FILE.rawValue {
                    FILEAssets.formUnion(obj)
                } else {
                    HLSAssets.formUnion(obj)
                }
            }
        }

        FILEAssets.insert(NSNumber(value: 0))
        HLSAssets.insert(NSNumber(value: 0))

        let s0 = FILEAssets.map { $0.stringValue }.joined(separator: ",")
        let s1 = HLSAssets.map { $0.stringValue }.joined(separator: ",")

        let rows = mSqlite3.exec("SELECT * FROM MCSAssetUsageLog WHERE (asset NOT IN (\(s0)) AND assetType = 0)  OR (asset NOT IN (\(s1)) AND assetType = 1);", error: nil)
        guard let rows = rows,
              let logs = mSqlite3.objects(for: MCSAssetUsageLog.self, rowDatas: rows, error: nil) as? [MCSAssetUsageLog],
              !logs.isEmpty else {
            return nil
        }

        var results: [MCSAsset] = []
        for log in logs {
            if let asset = _asset(forAssetId: log.asset, type: log.assetType) {
                results.append(asset)
            }
        }
        return results
    }
}

// MARK: - HLSAsset 扩展 (MCSAssetManagerExtended)

extension HLSAsset {
    /// 当资源是多码率主播放列表时, 返回其子资源 (各码率对应的 HLSAsset)。
    public var subAssets: [HLSAsset]? {
        guard let parser = self.parser else {
            return nil
        }
        var subAssets: [HLSAsset]? = nil
        for i in 0..<parser.allItemsCount {
            guard let item = parser.item(at: i) else { continue }
            if parser.isVariantItem(item) {
                var collected: [HLSAsset] = []

                let URL = MCSURL.shared.HLS_url(withProxyURI: item.URI)
                if let asset = MCSAssetManager.shared.asset(with: URL) as? HLSAsset {
                    collected.append(asset)
                }

                let renditionsItems = parser.renditionsItems(forVariantItem: item) ?? []
                for item in renditionsItems {
                    let URL = MCSURL.shared.HLS_url(withProxyURI: item.URI)
                    if let asset = MCSAssetManager.shared.asset(with: URL) as? HLSAsset {
                        collected.append(asset)
                    }
                }

                subAssets = collected
                // break
                break
            }
        }
        return subAssets
    }
}

