//
//  FILEAssetContentProvider.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/11/24.
//
//  Swift 6.3 重写: MP4/普通文件资源的内容文件组织管理.
//

import Foundation

/// 普通文件资源(FILE)的内容提供者.
///
/// 负责在资源目录内, 以 `前缀_偏移量_序号.扩展名` 的形式组织缓存分片文件,
/// 提供创建/枚举/删除等能力. 行为与 ObjC 版严格等价.
///
/// 线程语义: 所有调用均由 `FILEAsset` 在 `mcs_queue` 串行队列内发起,
/// 因此其内部状态(`directory`)在构造后不再改变, 标记为 `@unchecked Sendable`.
final class FILEAssetContentProvider: NSObject, @unchecked Sendable {
    // file 前缀
    private static let FILE_PREFIX_CONTENT = "file"

    private let directory: String

    private init(directory: String) {
        self.directory = directory
        super.init()
    }

    class func contentProvider(withDirectory directory: String) -> FILEAssetContentProvider {
        return FILEAssetContentProvider(directory: directory)
    }

    /// 扫描资源目录, 还原已有的内容分片(以 `file` 为前缀的文件).
    func contents() -> [MCSAssetContent_Protocol]? {
        var m: [MCSAssetContent_Protocol]? = nil
        let filenames = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        for filename in filenames {
            if !filename.hasPrefix(Self.FILE_PREFIX_CONTENT) { continue }
            if m == nil { m = [] }
            guard let filepath = _contentFilepath(forFilename: filename) else { continue }
            let offset = _offset(forFilename: filename)
            let length = UInt(FileManager.default.mcs_fileSize(atPath: filepath))
            let content = MCSAssetContent(filepath: filepath, startPositionInAsset: UInt64(offset), length: UInt64(length))
            m?.append(content)
        }
        return m
    }

    /// 在指定偏移处创建一个新的内容分片文件.
    func createContent(atOffset offset: UInt, pathExtension: String?) -> MCSAssetContent_Protocol? {
        if !FileManager.default.fileExists(atPath: directory) {
            do {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: nil)
            } catch {
                return nil
            }
        }

        var number: Int = 0
        while true {
            let filename = _filename(withOffset: offset, number: number, pathExtension: pathExtension)
            guard let filepath = _contentFilepath(forFilename: filename) else { return nil }
            if !FileManager.default.fileExists(atPath: filepath) {
                FileManager.default.createFile(atPath: filepath, contents: nil, attributes: nil)
                return MCSAssetContent(filepath: filepath, startPositionInAsset: UInt64(offset))
            }
            number += 1
        }
    }

    func contentFilepath(_ content: MCSAssetContent_Protocol) -> String? {
        return (content as? MCSAssetContent)?.filepath
    }

    func removeContent(_ content: MCSAssetContent_Protocol) {
        if let filepath = (content as? MCSAssetContent)?.filepath {
            try? FileManager.default.removeItem(atPath: filepath)
        }
    }

    // MARK: - 前缀_偏移量_序号.扩展名

    private func _contentFilepath(forFilename filename: String) -> String? {
        return filename.count != 0 ? (directory as NSString).appendingPathComponent(filename) : nil
    }

    private func _filename(withOffset offset: UInt, number: Int, pathExtension: String?) -> String {
        // _FILE_NAME(__prefix__, __offset__, __number__, __extension__)
        var filename = "\(Self.FILE_PREFIX_CONTENT)_\(offset)_\(number)"
        if let ext = pathExtension, ext.count != 0 {
            filename = (filename as NSString).appendingPathExtension(ext) ?? filename
        }
        return filename
    }

    private func _offset(forFilename filename: String) -> UInt {
        let components = filename.components(separatedBy: "_")
        guard components.count > 1 else { return 0 }
        return UInt(Int64(components[1]) ?? 0)
    }
}

