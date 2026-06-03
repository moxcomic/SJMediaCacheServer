//
//  MCSAssetCacheManager.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2021/3/26.
//
//  本文件由 ObjC 版本 MCSAssetCacheManager.h/.m 转换而来, 行为严格等价。
//  缓存生命周期管理: 个数 / 过期 / 磁盘占用 / 剩余空间 四类清理策略, 以及资源常驻保护。
//
//  缓存的资源个数超出限制时, 可能会移除某些资源
//  保存的资源过期时, 可能会移除某些资源
//  缓存占用的磁盘空间超出限制时, 可能会移除某些资源
//  剩余磁盘空间小于限制时, 可能会移除某些资源
//
//  注意: SJUIKit 的 SJSQLite3 已由 Codable 重写, 全部增删改查方法均以 `error: NSErrorPointer`
//  形式返回错误(不再 throws)。本文件相应改用新 API: 调用时传 `error: nil`(等价 ObjC 的 NULL),
//  条件构造用静态工厂 `SJSQLite3Condition.condition(column:value:)`, 排序用 `SJSQLite3ColumnOrder.order(column:ascending:)`。
//

import Foundation
import SJUIKit

// MARK: - 清理触发原因
private enum MCSLimit: UInt {
    case none
    case count
    case cacheDiskSpace
    case freeDiskSpace
    case expires
}

// MARK: - 常驻保护项(SQLite 模型)
//
// 记录被标记为"受保护"(常驻, 不可被清理)的资源。使用 @objcMembers 以便 SJSQLite3 反射读写。
@objcMembers
final class MCSAssetCacheTmpProtectedItem: NSObject, MCSSaveable, @unchecked Sendable {
    var id: Int = 0
    var asset: Int = 0
    var assetType: MCSAssetType = .FILE

    static func sql_primaryKey() -> String? {
        return "id"
    }

    static func sql_autoincrementlist() -> [String]? {
        return ["id"]
    }

    override init() {
        super.init()
    }

    init(asset: MCSAsset) {
        super.init()
        self.asset = asset.id
        self.assetType = asset.type
    }
}

// MARK: - MCSAssetCacheManager 缓存管理者(单例)
//
// 持有内部定时器, 周期性检查缓存是否达到上限并清理。
// 全部可变状态(限制值、缓存大小快照、受保护资源计数)通过串行队列 mcs_queue 保护。
@objc(MCSAssetCacheManager)
public final class MCSAssetCacheManager: NSObject, @unchecked Sendable {

    @objc(shared)
    public static let shared = MCSAssetCacheManager()

    private var _cacheSize: UInt64 = 0
    private var _freeSize: UInt64 = 0
    private var _countOfProtectedAssets: Int = 0
    private let _sqlite3: SJSQLite3

    private var _cacheCountLimit: UInt = 0
    private var _maxDiskAgeForCache: TimeInterval = 0
    private var _maxDiskSizeForCache: UInt = 0
    private var _reservedFreeDiskSpace: UInt = 0
    private var _checkInterval: TimeInterval = 30
    private var _lastTimeLimit: TimeInterval = 60

    private override init() {
        _sqlite3 = MCSDatabase()
        super.init()
        _countOfProtectedAssets = Int(_sqlite3.countOfObjects(for: MCSAssetCacheTmpProtectedItem.self, conditions: nil, error: nil))
        _checkCachesRecursively()

        NotificationCenter.default.addObserver(self, selector: #selector(_fileWriteOutOfSpaceErrorWithNote(_:)), name: MCSFileWriteOutOfSpaceErrorNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 限制配置(全部在 mcs_queue 上同步存取)

    /// 缓存资源个数限制。0 表示无限制(默认)。非严格限制。
    @objc public var cacheCountLimit: UInt {
        get {
            var cacheCountLimit: UInt = 0
            mcs_queue_sync { cacheCountLimit = self._cacheCountLimit }
            return cacheCountLimit
        }
        set {
            mcs_queue_sync { self._cacheCountLimit = newValue }
        }
    }

    /// 资源保存时长限制(秒)。0 表示不过期(默认)。
    @objc public var maxDiskAgeForCache: TimeInterval {
        get {
            var maxDiskAgeForCache: TimeInterval = 0
            mcs_queue_sync { maxDiskAgeForCache = self._maxDiskAgeForCache }
            return maxDiskAgeForCache
        }
        set {
            mcs_queue_sync { self._maxDiskAgeForCache = newValue }
        }
    }

    /// 缓存占用的磁盘空间限制(字节)。0 表示无限制(默认)。
    @objc public var maxDiskSizeForCache: UInt {
        get {
            var maxDiskSizeForCache: UInt = 0
            mcs_queue_sync { maxDiskSizeForCache = self._maxDiskSizeForCache }
            return maxDiskSizeForCache
        }
        set {
            mcs_queue_sync { self._maxDiskSizeForCache = newValue }
        }
    }

    /// 设备剩余磁盘空间限制(字节)。当剩余空间小于等于该值时清理部分资源。0 表示无限制(默认)。
    @objc public var reservedFreeDiskSpace: UInt {
        get {
            var reservedFreeDiskSpace: UInt = 0
            mcs_queue_sync { reservedFreeDiskSpace = self._reservedFreeDiskSpace }
            return reservedFreeDiskSpace
        }
        set {
            mcs_queue_sync { self._reservedFreeDiskSpace = newValue }
        }
    }

    /// 自动检查间隔(秒), 默认 30。
    @objc public var checkInterval: TimeInterval {
        get {
            var checkInterval: TimeInterval = 0
            mcs_queue_sync { checkInterval = self._checkInterval }
            return checkInterval
        }
        set {
            mcs_queue_sync {
                if newValue != self._checkInterval {
                    self._checkInterval = newValue
                }
            }
        }
    }

    /// 删除资源时, 过滤掉该时间内读取过的资源, 默认 60s。
    @objc public var lastTimeLimit: TimeInterval {
        get { _lastTimeLimit }
        set { _lastTimeLimit = newValue }
    }

    // MARK: - 统计

    /// 全部缓存(含受保护)。
    @objc public var countOfBytesAllCaches: UInt64 {
        return MCSAssetManager.shared.countOfBytesAllAssets
    }

    /// 可移除缓存(不含受保护)。
    @objc public var countOfBytesRemovableCaches: UInt64 {
        var size: UInt64 = 0
        mcs_queue_sync {
            size = MCSAssetManager.shared.countOfBytesNotIn(self._allProtectedAssets())
        }
        return size
    }

    // MARK: - 可移除判断

    @objc public func isRemovableForCache(withURL URL: URL?) -> Bool {
        guard let URL = URL else { return false }
        return isRemovableForCache(withAsset: MCSAssetManager.shared.asset(with: URL))
    }

    public func isRemovableForCache(withAsset asset: MCSAsset?) -> Bool {
        var isRemovable = false
        if let asset = asset {
            mcs_queue_sync {
                isRemovable = self._isRemovableForCache(withAsset: asset)
            }
        }
        return isRemovable
    }

    // MARK: - 移除

    @objc public func removeCache(withURL URL: URL?) -> Bool {
        guard let URL = URL else { return false }
        return removeCache(withAsset: MCSAssetManager.shared.asset(with: URL))
    }

    public func removeCache(withAsset asset: MCSAsset?) -> Bool {
        var isRemoved = false
        if let asset = asset {
            mcs_queue_sync {
                let isRemovable = self._isRemovableForCache(withAsset: asset)
                if isRemovable {
                    MCSAssetManager.shared.removeAsset(asset)
                    isRemoved = true
                }
            }
        }
        return isRemoved
    }

    @objc public func removeAllRemovableCaches() {
        mcs_queue_sync {
            let protectedAssets = self._allProtectedAssets()
            MCSAssetManager.shared.removeAssetsNotIn(protectedAssets)
            self._countOfProtectedAssets = protectedAssets?.count ?? 0
        }
    }

    // MARK: - 常驻保护

    @objc public func setProtected(_ isProtected: Bool, forCacheWithURL URL: URL) {
        setProtected(isProtected, forCacheWithAsset: MCSAssetManager.shared.asset(with: URL))
    }

    public func setProtected(_ isProtected: Bool, forCacheWithAsset asset: MCSAsset?) {
        guard let asset = asset else { return }
        mcs_queue_sync {
            let item = self._sqlite3.objects(for: MCSAssetCacheTmpProtectedItem.self, conditions: [
                SJSQLite3Condition.condition(column: "assetType", value: NSNumber(value: asset.type.rawValue)),
                SJSQLite3Condition.condition(column: "asset", value: NSNumber(value: asset.id))
            ], orderBy: nil, error: nil)?.first as? MCSAssetCacheTmpProtectedItem

            if isProtected {
                // save
                if item == nil {
                    self._countOfProtectedAssets += 1
                    let newItem = MCSAssetCacheTmpProtectedItem(asset: asset)
                    self._sqlite3.save(newItem, error: nil)
                }
                // return
                return
            }

            // delete
            if let item = item {
                self._countOfProtectedAssets -= 1
                self._sqlite3.removeObject(for: MCSAssetCacheTmpProtectedItem.self, primaryKeyValue: NSNumber(value: item.id), error: nil)
            }
        }
    }

    // MARK: - 内部: 周期检查与清理

    private func _checkCachesRecursively() {
        if _checkInterval == 0 { return }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + _checkInterval) { [weak self] in
            guard let self = self else { return }
            mcs_queue_sync {
                self._trim()
            }
            self._checkCachesRecursively()
        }
    }

    private func _syncDiskSpace() {
        _freeSize = FileManager.default.mcs_freeDiskSpace()
        _cacheSize = MCSRootDirectory.size
    }

    private func _trim() {
        _syncDiskSpace()
        _removeAssets(forLimit: .freeDiskSpace)
        _removeAssets(forLimit: .cacheDiskSpace)
        _removeAssets(forLimit: .expires)
        _removeAssets(forLimit: .count)
    }

    // 空间不足
    @objc private func _fileWriteOutOfSpaceErrorWithNote(_ note: Notification) {
        mcs_queue_async {
            self._trim()
        }
    }

    private func _isRemovableForCache(withAsset asset: MCSAsset) -> Bool {
        let count = _sqlite3.objects(for: MCSAssetCacheTmpProtectedItem.self, conditions: [
            SJSQLite3Condition.condition(column: "assetType", value: NSNumber(value: asset.type.rawValue)),
            SJSQLite3Condition.condition(column: "asset", value: NSNumber(value: asset.id))
        ], orderBy: nil, error: nil)?.count ?? 0
        return count == 0
    }

    private func _removeAssets(forLimit limit: MCSLimit) {
        let count = MCSAssetManager.shared.countOfAllAssets - _countOfProtectedAssets

        switch limit {
        case .none:
            return
        case .count:
            if _cacheCountLimit == 0 { return }
            if count == 1 { return }
            // 资源数量少于限制的个数
            if _cacheCountLimit > count { return }
        case .freeDiskSpace:
            if _reservedFreeDiskSpace == 0 { return }
            if _freeSize > _reservedFreeDiskSpace { return }
        case .expires:
            if _maxDiskAgeForCache == 0 { return }
        case .cacheDiskSpace:
            if _maxDiskSizeForCache == 0 { return }
            // 获取已缓存的数据大小
            if _maxDiskSizeForCache > _cacheSize { return }
        }

        let protectedAssets = _allProtectedAssets()
        switch limit {
        case .none:
            break
        case .count, .cacheDiskSpace, .freeDiskSpace:
            // 清理 `lastTimeLimit` 之前的, 清理一半
            let timeLimit = Date().timeIntervalSince1970 - _lastTimeLimit
            let countLimit = Int(ceil(_cacheCountLimit != 0 ? (Double(count) - Double(_cacheCountLimit) * 0.5) : (Double(count) * 0.5)))
            MCSAssetManager.shared.removeAssets(forLastReadingTime: timeLimit, notIn: protectedAssets, countLimit: countLimit)
        case .expires:
            let timeLimit = Date().timeIntervalSince1970 - _maxDiskAgeForCache
            MCSAssetManager.shared.removeAssets(forLastReadingTime: timeLimit, notIn: protectedAssets)
        }
    }

    // MARK: - 内部: 受保护资源集合
    //
    // 返回 [资源类型号: [资源ID号]]; 对 HLS 还需展开其子资源(变体流)。
    private func _allProtectedAssets() -> [MCSAssetTypeNumber: [MCSAssetIDNumber]]? {
        let protectedHLSAssets = _sqlite3.queryData(for: MCSAssetCacheTmpProtectedItem.self, resultColumns: ["asset"], conditions: [
            SJSQLite3Condition.condition(column: "assetType", value: NSNumber(value: MCSAssetType.HLS.rawValue))
        ], orderBy: nil, error: nil) ?? []
        let protectedFILEAssets = _sqlite3.queryData(for: MCSAssetCacheTmpProtectedItem.self, resultColumns: ["asset"], conditions: [
            SJSQLite3Condition.condition(column: "assetType", value: NSNumber(value: MCSAssetType.FILE.rawValue))
        ], orderBy: nil, error: nil) ?? []

        var protectedAssets: [MCSAssetTypeNumber: [MCSAssetIDNumber]]? = nil
        if !protectedHLSAssets.isEmpty || !protectedFILEAssets.isEmpty {
            protectedAssets = [:]
        }

        if !protectedHLSAssets.isEmpty {
            let rootAssets = SJFoundationExtendedValuesForKey("asset", protectedHLSAssets as NSArray) as? [NSNumber] ?? []
            var array = rootAssets
            for root in rootAssets {
                let asset = MCSAssetManager.shared.asset(forAssetId: root.intValue, type: .HLS) as? HLSAsset
                if let subAssets = asset?.subAssets {
                    for subAsset in subAssets {
                        array.append(NSNumber(value: subAsset.id))
                    }
                }
            }
            protectedAssets?[NSNumber(value: MCSAssetType.HLS.rawValue)] = array
        }

        if !protectedFILEAssets.isEmpty {
            protectedAssets?[NSNumber(value: MCSAssetType.FILE.rawValue)] = SJFoundationExtendedValuesForKey("asset", protectedFILEAssets as NSArray) as? [NSNumber]
        }
        return protectedAssets
    }
}
