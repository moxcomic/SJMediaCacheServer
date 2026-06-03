//
//  MCSAssetUsageLog.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2020/6/9.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  说明: 由 MCSAssetUsageLog.h / MCSAssetUsageLog.m 转换而来。
//  该类是 SQLite 表模型 (实现 SJSQLiteTableModelProtocol, 即 MCSSaveable),
//  用于记录资源的使用次数 / 最近更新时间, 供缓存淘汰策略使用。
//
//  注意: SJSQLite3 通过 KVC / runtime 读写这些属性, 所以属性必须对 ObjC 可见,
//  类与属性均加 @objc 暴露; 主键 id 自增。
//
//  并发: 这些字段的读写都在 `mcs_queue` 串行队列上完成 (见 MCSAssetManager),
//  故此处不额外加锁; 标注 @unchecked Sendable 以满足跨域捕获要求。
//

import Foundation
import SJUIKit

@objc(MCSAssetUsageLog)
public final class MCSAssetUsageLog: NSObject, MCSSaveable, @unchecked Sendable {
    // 数据库主键 (自增)
    @objc public internal(set) var id: Int = 0
    // 关联资源主键
    @objc public internal(set) var asset: Int = 0
    // 关联资源类型
    @objc public internal(set) var assetType: MCSAssetType = .FILE
    // 使用次数
    @objc public internal(set) var usageCount: UInt = 0
    // 最近更新时间
    @objc public internal(set) var updatedTime: TimeInterval = 0
    // 创建时间
    @objc public internal(set) var createdTime: TimeInterval = 0

    public override init() {
        super.init()
    }

    // 注意: 入参 MCSAsset 现为 Swift 原生协议, 无法在 ObjC 中表示, 故该 init 不能标注 @objc。
    public init(asset: MCSAsset) {
        super.init()
        self.asset = asset.id
        self.assetType = asset.type
        let now = Date().timeIntervalSince1970
        self.updatedTime = now
        self.createdTime = now
    }

    // MARK: - SJSQLiteTableModelProtocol

    public static func sql_primaryKey() -> String? {
        return "id"
    }

    public static func sql_autoincrementlist() -> [String]? {
        return ["id"]
    }
}
