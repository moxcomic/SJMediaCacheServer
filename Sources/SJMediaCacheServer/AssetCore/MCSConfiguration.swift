//
//  MCSConfiguration.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/7/6.
//
//  说明: 由 MCSConfiguration.h / MCSConfiguration.m 转换而来。
//  `MCSConfiguration` 协议与同名类冲突, 协议改名为 `MCSConfiguration_Protocol`,
//  实现类保持原名 `MCSConfiguration`。
//
//  并发: 保持原实现的语义 —— 使用一个串行锁 (NSLock, 等价于原 dispatch_semaphore_t)
//  保护内部可变字典。该类是内部基础设施, 不需要 @objc 暴露。
//

import Foundation

// MARK: - 配置协议 (对应 ObjC `@protocol MCSConfiguration`)


// MARK: - 配置实现类

/// 资源的请求头配置实现 (对应 ObjC 类 MCSConfiguration)。
///
/// 维护一个 `MCSDataType -> (HTTPHeaderField -> value)` 的映射,
/// 支持按 HLS 各子类型 (playlist / aeskey / ts) 设置或继承。
public final class MCSConfiguration: NSObject, MCSConfiguration_Protocol, @unchecked Sendable {
    // 等价于原 dispatch_semaphore_create(1)
    private let lock = NSLock()
    private var map: [NSNumber: [String: String]]? = nil

    public override init() { }

    public func setValue(_ value: String?, forHTTPAdditionalHeaderField HTTPHeaderField: String, ofType type: MCSDataType) {
        var fallThrough = false
        // 处理 HLS 各子类型 (含 HLS 总开关向下继承)
        switch MCSDataType(rawValue: type.rawValue & MCSDataType.HLSMask.rawValue) {
        case .HLSMask, .FILEMask, .FILE:
            break
        case .HLS:
            _setValue(value, forHTTPAdditionalHeaderField: HTTPHeaderField, of: .HLS, fallThrough: fallThrough)
            fallThrough = true
            fallthrough
        case .HLSPlaylist:
            _setValue(value, forHTTPAdditionalHeaderField: HTTPHeaderField, of: .HLSPlaylist, fallThrough: fallThrough)
            if !fallThrough { break }
            fallthrough
        case .HLSAESKey:
            _setValue(value, forHTTPAdditionalHeaderField: HTTPHeaderField, of: .HLSAESKey, fallThrough: fallThrough)
            if !fallThrough { break }
            fallthrough
        case .HLSTs:
            _setValue(value, forHTTPAdditionalHeaderField: HTTPHeaderField, of: .HLSTs, fallThrough: fallThrough)
            if !fallThrough { break }
        default:
            break
        }

        // 处理 FILE 类型
        switch MCSDataType(rawValue: type.rawValue & MCSDataType.FILEMask.rawValue) {
        case .HLSMask, .HLSPlaylist, .HLSAESKey, .HLSTs, .HLS, .FILEMask:
            break
        case .FILE:
            _setValue(value, forHTTPAdditionalHeaderField: HTTPHeaderField, of: .FILE, fallThrough: fallThrough)
        default:
            break
        }
    }

    public func HTTPAdditionalHeaders(forDataRequestsOfType type: MCSDataType) -> [String: String]? {
        lock.lock()
        let headers = map?[NSNumber(value: type.rawValue)]
        lock.unlock()
        return headers
    }

    private func _setValue(_ value: String?, forHTTPAdditionalHeaderField HTTPHeaderField: String, of type: MCSDataType, fallThrough: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if map == nil { map = [:] }

        let key = NSNumber(value: type.rawValue)
        if map?[key]?[HTTPHeaderField] == nil || !fallThrough {
            if map?[key] == nil { map?[key] = [:] }
            map?[key]?[HTTPHeaderField] = value
        }
    }
}
