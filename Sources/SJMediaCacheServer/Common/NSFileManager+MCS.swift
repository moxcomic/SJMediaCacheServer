//
//  NSFileManager+MCS.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/11/26.
//
//  说明: 由原 NSFileManager+MCS.h / .m 转换而来。
//

import Foundation

extension FileManager {

    /// 文件大小。
    @objc(mcs_fileSizeAtPath:)
    public func mcs_fileSize(atPath path: String) -> UInt64 {
        guard !path.isEmpty else { return 0 }
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        return size
    }

    /// 目录总大小(递归子路径)。
    @objc(mcs_directorySizeAtPath:)
    public func mcs_directorySize(atPath path: String) -> UInt64 {
        guard !path.isEmpty else { return 0 }
        var size: UInt64 = 0
        let subpaths = FileManager.default.subpaths(atPath: path) ?? []
        for subpath in subpaths {
            size += mcs_fileSize(atPath: (path as NSString).appendingPathComponent(subpath))
        }
        return size
    }

    /// 可用磁盘空间。
    @objc public func mcs_freeDiskSpace() -> UInt64 {
        let attrs = try? self.attributesOfFileSystem(forPath: NSHomeDirectory())
        return (attrs?[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
    }

    /// 创建目录, backupable 为 NO 时排除 iCloud 备份。
    @objc(mcs_createDirectoryAtPath:backupable:)
    public func mcs_createDirectory(atPath path: String, backupable: Bool) {
        if !FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
            if !backupable {
                var fileURL = URL(fileURLWithPath: path)
                do {
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try fileURL.setResourceValues(values)
                } catch {
                    #if DEBUG
                    print("mcs_error: \(error)")
                    #endif
                }
            }
        }
    }
}

