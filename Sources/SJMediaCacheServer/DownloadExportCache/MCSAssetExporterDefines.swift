//
//  MCSAssetExporterDefines.swift
//  SJMediaCacheServer
//
//  Created by BD on 2021/3/20.
//
//  本文件由 ObjC 版本 MCSAssetExporterDefines.h 转换而来。
//  导出相关的枚举、状态查询掩码与协议定义。
//

import Foundation

// MARK: - 导出状态
//
// 与 ObjC NS_ENUM(MCSAssetExportStatus) 严格对应。
@objc(MCSAssetExportStatus)
public enum MCSAssetExportStatus: UInt, Sendable {
    case unknown
    case waiting
    case exporting
    case finished
    case failed
    case suspended
    case cancelled
}

// MARK: - 导出状态查询掩码
//
// 原为 NS_OPTIONS, 按状态索引位移。Swift 无法以 @objc 表达带位运算的 OptionSet,
// 这里采用 Swift 原生 OptionSet(注意: 此类型不能 @objc 暴露)。
public struct MCSAssetExportStatusQueryMask: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    
    public static let unknown   = MCSAssetExportStatusQueryMask(rawValue: 1 << MCSAssetExportStatus.unknown.rawValue)
    public static let waiting   = MCSAssetExportStatusQueryMask(rawValue: 1 << MCSAssetExportStatus.waiting.rawValue)
    public static let exporting = MCSAssetExportStatusQueryMask(rawValue: 1 << MCSAssetExportStatus.exporting.rawValue)
    public static let finished  = MCSAssetExportStatusQueryMask(rawValue: 1 << MCSAssetExportStatus.finished.rawValue)
    public static let failed    = MCSAssetExportStatusQueryMask(rawValue: 1 << MCSAssetExportStatus.failed.rawValue)
    public static let suspended = MCSAssetExportStatusQueryMask(rawValue: 1 << MCSAssetExportStatus.suspended.rawValue)
    public static let cancelled = MCSAssetExportStatusQueryMask(rawValue: 1 << MCSAssetExportStatus.cancelled.rawValue)
}

// MARK: - 导出器管理者协议
//
// 撞名处理: 协议名加 _Protocol 后缀(保留 @objc 原名 MCSAssetExporterManager), 类保持原名。
@objc(MCSAssetExporterManager)
public protocol MCSAssetExporterManager_Protocol: NSObjectProtocol {
    @objc func registerObserver(_ observer: MCSAssetExportObserver)
    @objc func removeObserver(_ observer: MCSAssetExportObserver)
    
    @objc var maxConcurrentExportCount: Int { get set }
    
    @objc var allExporters: [MCSAssetExporter_Protocol]? { get }

    // 注意: exports(forMask:) 的参数 MCSAssetExportStatusQueryMask 为 OptionSet, 无法置于 @objc 协议中,
    // 故不作为协议要求(仅在具体类 MCSAssetExporterManager 上提供), 调用方通过具体单例访问。

    @objc func exportAsset(withURL URL: URL) -> MCSAssetExporter_Protocol?
    @objc func removeAsset(withURL URL: URL)
    @objc func removeAllAssets()
    
    @objc func status(withURL URL: URL) -> MCSAssetExportStatus
    @objc func progress(withURL URL: URL) -> Float
    
    @objc func synchronizeForExporter(withAssetURL URL: URL)
    @objc func synchronize()
}

// MARK: - 导出器协议
//
// 撞名处理: 协议名加 _Protocol 后缀(保留 @objc 原名 MCSAssetExporter)。
@objc(MCSAssetExporter)
public protocol MCSAssetExporter_Protocol: NSObjectProtocol {
    @objc var URL: URL { get }
    @objc var status: MCSAssetExportStatus { get }
    @objc var progress: Float { get }
    @objc func synchronize() // 同步进度(由于存在边播边缓存, 导出进度可能会发生变动)
    @objc func resume()      // 恢复
    @objc func suspend()     // 暂停, 缓存文件不会被删除
    @objc func cancel()      // 取消, 缓存可能会被资源管理器删除
    
    @objc var progressDidChangeExecuteBlock: ((MCSAssetExporter_Protocol) -> Void)? { get set }
    @objc var statusDidChangeExecuteBlock: ((MCSAssetExporter_Protocol) -> Void)? { get set }
}

// MARK: - 导出观察者协议
@objc(MCSAssetExportObserver)
public protocol MCSAssetExportObserver: NSObjectProtocol {
    @objc optional func exporter(_ exporter: MCSAssetExporter_Protocol, statusDidChange status: MCSAssetExportStatus)
    @objc optional func exporter(_ exporter: MCSAssetExporter_Protocol, failedWithError error: Error?)
    @objc optional func exporter(_ exporter: MCSAssetExporter_Protocol, progressDidChange progress: Float)
    @objc optional func exporterManager(_ manager: MCSAssetExporterManager_Protocol, didRemoveAssetWithURL URL: URL)
    @objc optional func exporterManagerDidRemoveAllAssets(_ manager: MCSAssetExporterManager_Protocol)
}

