//
//  MCSRootDirectory.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/11/26.
//
//  说明: 由原 MCSRootDirectory.h / MCSRootDirectory.m 转换而来。
//  缓存根目录管理。根目录在首次访问时创建(并排除 iCloud 备份)。
//

import Foundation

@objc(MCSRootDirectory)
public class MCSRootDirectory: NSObject {

    // 根目录路径只初始化一次, 之后只读, 故使用 nonisolated(unsafe)。
    nonisolated(unsafe) private static var mcs_path: String = {
        let base = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).last ?? ""
        let path = (base as NSString).appendingPathComponent("com.SJMediaCacheServer.cache")
        FileManager.default.mcs_createDirectory(atPath: path, backupable: false)
        return path
    }()

    /// 缓存根目录。
    @objc public class var path: String {
        return mcs_path
    }

    /// 缓存根目录总大小。
    @objc public class var size: UInt64 {
        return FileManager.default.mcs_directorySize(atPath: mcs_path)
    }

    /// 数据库文件大小。
    @objc public class var databaseSize: UInt64 {
        return FileManager.default.mcs_fileSize(atPath: self.databasePath())
    }

    /// 根据文件名返回资源完整路径。
    @objc(assetPathForFilename:)
    public class func assetPath(forFilename filename: String) -> String {
        return (mcs_path as NSString).appendingPathComponent(filename)
    }

    /// 数据库文件路径。
    @objc public class func databasePath() -> String {
        return (mcs_path as NSString).appendingPathComponent("mcs.db")
    }
}

