//
//  MCSDefines.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/7/6.
//
//  说明: 由原 MCSDefines.h 转换而来。
//  这些枚举/选项需对外暴露给 ObjC 消费方, 因此使用 @objc 并保留原始名称与原始原始值。
//

import Foundation

/// 资源类型: 普通文件(MP4 等) 或 HLS 播放列表资源
@objc(MCSAssetType)
public enum MCSAssetType: UInt, Sendable {
    case FILE = 0   // MCSAssetTypeFILE
    case HLS  = 1   // MCSAssetTypeHLS
}

/// 数据类型选项(位掩码)。
/// 由于 ObjC 为 NS_OPTIONS, 这里使用 OptionSet, 并通过 @objc 常量保持各取值可被 ObjC 访问的等价表达。
public struct MCSDataType: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }

    public static let HLSMask     = MCSDataType(rawValue: 0xFF)
    public static let HLSPlaylist = MCSDataType(rawValue: 1)
    public static let HLSAESKey   = MCSDataType(rawValue: 2)
    public static let HLSTs       = MCSDataType(rawValue: 3)
    public static let HLS         = MCSDataType(rawValue: (1 << MCSDataType.HLSPlaylist.rawValue) | (1 << MCSDataType.HLSAESKey.rawValue) | (1 << MCSDataType.HLSTs.rawValue))

    public static let FILEMask    = MCSDataType(rawValue: 0xFF00)
    public static let FILE        = MCSDataType(rawValue: 1 << 8)
}

/// 日志选项(位掩码)
public struct MCSLogOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }

    public static let prefetcher     = MCSLogOptions(rawValue: 1 << 0)
    public static let assetReader    = MCSLogOptions(rawValue: 1 << 1)
    public static let contentReader  = MCSLogOptions(rawValue: 1 << 2)
    public static let downloader     = MCSLogOptions(rawValue: 1 << 3)
    public static let httpConnection = MCSLogOptions(rawValue: 1 << 4)
    public static let sqlite         = MCSLogOptions(rawValue: 1 << 5)
    public static let proxyTask      = MCSLogOptions(rawValue: 1 << 6)

    public static let `default`: MCSLogOptions = [.proxyTask, .prefetcher]
    public static let all: MCSLogOptions = [.prefetcher, .assetReader, .contentReader, .downloader, .httpConnection, .sqlite, .proxyTask]
}

/// 日志级别
@objc(MCSLogLevel)
public enum MCSLogLevel: UInt, Sendable {
    case debug = 0  // MCSLogLevelDebug
    case error = 1  // MCSLogLevelError
}

/// 读取器状态
@objc(MCSReaderStatus)
public enum MCSReaderStatus: UInt, Sendable {
    case unknown = 0      // MCSReaderStatusUnknown
    case preparing        // MCSReaderStatusPreparing
    case readyToRead      // MCSReaderStatusReadyToRead
    case finished         // MCSReaderStatusFinished
    case aborted          // MCSReaderStatusAborted
}

