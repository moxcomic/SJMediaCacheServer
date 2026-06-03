//
//  HLSAssetContentProvider.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/11/25.
//
//  Swift 6.3 转换: HLS 资源文件组织/落盘 (原 HLSAssetContentProvider.h/.m)。
//
//  文件命名规则(与 ObjC 版严格一致):
//    hls_<totalLength>_<number>_<TsName>                          普通分片
//    hlsr_<totalLength>_<offset>_<length>_<number>_<TsName>      带 BYTERANGE 的分片
//

import Foundation

private let HLS_PREFIX_FILENAME  = "hls"
private let HLS_PREFIX_FILENAME1 = HLS_PREFIX_FILENAME   // "hls"
private let HLS_PREFIX_FILENAME2 = "hlsr"               // "hlsr"

// 该类仅在 mcs 串行队列内被 HLSAsset 持有/使用, 不跨域共享, 故无需额外加锁。
public final class HLSAssetContentProvider: NSObject {
    private let _directory: String

    @objc(initWithDirectory:)
    public init(directory: String) {
        _directory = directory
        super.init()
        if !FileManager.default.fileExists(atPath: _directory) {
            try? FileManager.default.createDirectory(atPath: _directory, withIntermediateDirectories: true, attributes: nil)
        }
    }

    @objc public func indexFilepath() -> String {
        return (_directory as NSString).appendingPathComponent(indexFileRelativePath())
    }

    @objc public func indexFileRelativePath() -> String {
        return "index\(HLS_SUFFIX_INDEX)"
    }

    @objc(AESKeyFilepathWithName:)
    public func AESKeyFilepath(name AESKeyName: String) -> String {
        return (_directory as NSString).appendingPathComponent(AESKeyName)
    }

    @objc public func TsContents() -> [HLSAssetTsContent]? {
        var m: [HLSAssetTsContent]? = nil
        let filenames = (try? FileManager.default.contentsOfDirectory(atPath: _directory)) ?? []
        for filename in filenames {
            if !filename.hasPrefix(HLS_PREFIX_FILENAME) {
                continue
            }
            if m == nil {
                m = []
            }
            let filepath = _TsContentFilepath(forFilename: filename)
            let name = _TsName(forFilename: filename)
            var ts: HLSAssetTsContent? = nil
            let totalLength = _TsTotalLength(forFilename: filename)
            if filename.hasPrefix(HLS_PREFIX_FILENAME2) {
                let length = Int64(FileManager.default.mcs_fileSize(atPath: filepath))
                let range = _TsRange(forFilename: filename)
                ts = HLSAssetTsContent(name: name, filepath: filepath, totalLength: UInt64(totalLength), length: UInt64(length), rangeInAsset: range)
            } else if filename.hasPrefix(HLS_PREFIX_FILENAME1) {
                let length = Int64(FileManager.default.mcs_fileSize(atPath: filepath))
                ts = HLSAssetTsContent(name: name, filepath: filepath, totalLength: UInt64(totalLength), length: UInt64(length))
            }

            if let ts = ts {
                m?.append(ts)
            }
        }
        return m
    }

    @objc(createTsContentWithName:totalLength:)
    public func createTsContent(name: String, totalLength: UInt) -> HLSAssetTsContent? {
        var number: UInt = 0
        while true {
            let filename = _TsFilename(name: name, totalLength: Int64(totalLength), number: Int(number))
            let filepath = _TsContentFilepath(forFilename: filename)
            if !FileManager.default.fileExists(atPath: filepath) {
                FileManager.default.createFile(atPath: filepath, contents: nil, attributes: nil)
                return HLSAssetTsContent(name: name, filepath: filepath, totalLength: UInt64(totalLength))
            }
            number += 1
        }
    }

    /// #EXTINF:3.951478,
    /// #EXT-X-BYTERANGE:1544984@1007868
    ///
    /// range
    @objc(createTsContentWithName:totalLength:rangeInAsset:)
    public func createTsContent(name: String, totalLength: UInt, rangeInAsset range: NSRange) -> HLSAssetTsContent? {
        var number: UInt = 0
        while true {
            let filename = _TsFilename(name: name, totalLength: totalLength, rangeInAsset: range, number: Int(number))
            let filepath = _TsContentFilepath(forFilename: filename)
            if !FileManager.default.fileExists(atPath: filepath) {
                FileManager.default.createFile(atPath: filepath, contents: nil, attributes: nil)
                return HLSAssetTsContent(name: name, filepath: filepath, totalLength: UInt64(totalLength), rangeInAsset: range)
            }
            number += 1
        }
    }

    @objc(TsContentFilepath:)
    public func TsContentFilepath(_ content: HLSAssetTsContent) -> String? {
        return content.filepath
    }

    @objc(removeTsContent:)
    public func removeTsContent(_ content: HLSAssetTsContent) {
        try? FileManager.default.removeItem(atPath: content.filepath)
    }

    // MARK: - mark

    private func _TsFilename(name: String, totalLength: Int64, number: Int) -> String {
        // _FILE_NAME1(__prefix__, __totalLength__, __number__, __TsName__)
        return "\(HLS_PREFIX_FILENAME1)_\(totalLength)_\(number)_\(name)"
    }

    private func _TsFilename(name: String, totalLength: UInt, rangeInAsset range: NSRange, number: Int) -> String {
        // _FILE_NAME2(__prefix__, __totalLength__, __offset__, __number__, __TsName__)
        return "\(HLS_PREFIX_FILENAME2)_\(totalLength)_\(range.location)_\(range.length)_\(number)_\(name)"
    }

    // MARK: -

    private func _TsContentFilepath(forFilename filename: String) -> String {
        return (_directory as NSString).appendingPathComponent(filename)
    }

    private func _TsName(forFilename filename: String) -> String {
        return filename.components(separatedBy: "_").last ?? ""
    }

    private func _TsTotalLength(forFilename filename: String) -> Int64 {
        let comps = filename.components(separatedBy: "_")
        return comps.count > 1 ? (Int64(comps[1]) ?? 0) : 0
    }

    private func _TsRange(forFilename filename: String) -> NSRange {
        let contents = filename.components(separatedBy: "_")
        let location = contents.count > 2 ? (Int64(contents[2]) ?? 0) : 0
        let length = contents.count > 3 ? (Int64(contents[3]) ?? 0) : 0
        return NSMakeRange(Int(location), Int(length))
    }
}

