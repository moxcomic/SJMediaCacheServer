//
//  MCSDatabase.swift
//  SJMediaCacheServer
//
//  Created by BD on 2021/3/20.
//
//  说明: 由原 MCSDatabase.h / MCSDatabase.m 转换而来。
//  返回基于缓存根目录数据库路径的 SJSQLite3 单例(来自 SJUIKit)。
//

import Foundation
import SJUIKit

// 数据库单例只创建一次, 之后只读, 故使用 nonisolated(unsafe)。
nonisolated(unsafe) private let mcs_sqlite3: SJSQLite3 = {
    return SJSQLite3(databasePath: MCSRootDirectory.databasePath())!
}()

/// 返回 SJMediaCacheServer 使用的 SQLite3 数据库单例。
public func MCSDatabase() -> SJSQLite3 {
    return mcs_sqlite3
}

