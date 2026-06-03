//
//  HLSAssetDefines.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2021/7/19.
//
//  Swift 6.3 转换: HLS 资源相关协议定义 (原 HLSAssetDefines.h)。
//

import Foundation

// MARK: - HLSAssetTsContent (TS 分片内容协议)
//
// 原 ObjC: @protocol HLSAssetTsContent <MCSAssetContent>
// 该协议 refine 了 MCSAssetContent_Protocol。由于 MCSAssetContent_Protocol 已是
// Swift 原生协议(非 @objc), 本协议也必须为 Swift 原生协议, 因此去掉 @objc(HLSAssetTsContent),
// 其成员上的 @objc 同样去掉。
public protocol HLSAssetTsContent_Protocol: MCSAssetContent_Protocol {
    /// `ts name`
    var name: String { get }
    /// #EXT-X-BYTERANGE:1544984@1007868
    var rangeInAsset: NSRange { get }
    /// `asset(EXT-X-BYTERANGE) or ts` total length
    var totalLength: UInt64 { get }
}
