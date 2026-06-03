//
//  HLSAssetTsContent.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/11/25.
//
//  Swift 6.3 转换: HLS TS 分片内容 (原 HLSAssetTsContent.h/.m)。
//

import Foundation

// 原 ObjC: @interface HLSAssetTsContent : MCSAssetContent<HLSAssetTsContent>
// 类与协议同名: 类保留原名 HLSAssetTsContent, 协议在本 module 中名为 HLSAssetTsContent(protocol)。
// Swift 中类型同名(class 与 protocol)是允许的, 因为引用点上下文可区分; 但为避免歧义,
// 这里类直接遵循 HLSAssetTsContent 协议。
@objc(HLSAssetTsContent)
public final class HLSAssetTsContent: MCSAssetContent, HLSAssetTsContent_Protocol {
    @objc public private(set) var name: String
    /// #EXT-X-BYTERANGE:1544984@1007868
    @objc public private(set) var rangeInAsset: NSRange
    /// `asset(EXT-X-BYTERANGE) or ts` total length
    @objc public private(set) var totalLength: UInt64

    @objc(initWithName:filepath:totalLength:length:)
    public convenience init(name: String, filepath: String, totalLength: UInt64, length: UInt64) {
        self.init(name: name, filepath: filepath, totalLength: totalLength, length: length, rangeInAsset: NSMakeRange(0, Int(totalLength)))
    }

    @objc(initWithName:filepath:totalLength:)
    public convenience init(name: String, filepath: String, totalLength: UInt64) {
        self.init(name: name, filepath: filepath, totalLength: totalLength, length: 0)
    }

    @objc(initWithName:filepath:totalLength:length:rangeInAsset:)
    public init(name: String, filepath: String, totalLength: UInt64, length: UInt64, rangeInAsset range: NSRange) {
        self.name = name
        self.rangeInAsset = range
        self.totalLength = totalLength
        super.init(filepath: filepath, startPositionInAsset: UInt64(range.location), length: length)
    }

    @objc(initWithName:filepath:totalLength:rangeInAsset:)
    public convenience init(name: String, filepath: String, totalLength: UInt64, rangeInAsset range: NSRange) {
        self.init(name: name, filepath: filepath, totalLength: totalLength, length: 0, rangeInAsset: range)
    }
}

