//
//  MCSLogger.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/8.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  说明: 由原 MCSLogger.h / MCSLogger.m 转换而来。
//  原 ObjC 的可变参数日志宏(MCSDebugLog / MCSPrefetcherDebugLog 等)在 Swift 中以全局函数等价提供,
//  仅在 DEBUG 下输出, Release 下为空操作, 与原宏行为一致。
//

import Foundation
import SJUIKit

@objc(MCSLogger)
public class MCSLogger: NSObject, @unchecked Sendable {

    // 单例只创建一次, 全部可变状态由调用方在初始化期配置, 故 @unchecked Sendable。
    public static let shared = MCSLogger()

    /// 若为 YES, 日志会输出到控制台。默认 NO。
    @objc public var isEnabledConsoleLog: Bool = false

    private var _options: MCSLogOptions = .default
    /// 日志选项。默认 MCSLogOptionDefault。
    public var options: MCSLogOptions {
        get { _options }
        set {
            _options = newValue
            SJSQLite3Logger.shared.enabledConsoleLog = newValue.contains(.sqlite)
        }
    }

    /// 日志级别。默认 MCSLogLevelDebug。
    @objc public var level: MCSLogLevel = .debug

    private override init() {
        _options = .default
        super.init()
    }

    /// 添加日志。
    /// - Parameters:
    ///   - option: 日志选项
    ///   - level: 日志级别
    ///   - format: 已格式化好的日志内容
    public func option(_ option: MCSLogOptions, level: MCSLogLevel, addLog format: String?) {
        guard let format = format else { return }
        if level.rawValue < self.level.rawValue { return }

        if isEnabledConsoleLog && !_options.isDisjoint(with: option) {
            print(format, terminator: "")
        }
    }
}

#if DEBUG
@inlinable
public func MCSDebugLog(_ option: MCSLogOptions, _ format: String) {
    MCSLogger.shared.option(option, level: .debug, addLog: format)
}
@inlinable
public func MCSErrorLog(_ option: MCSLogOptions, _ format: String) {
    MCSLogger.shared.option(option, level: .error, addLog: format)
}

// prefetcher
@inlinable public func MCSPrefetcherDebugLog(_ format: String) { MCSDebugLog(.prefetcher, format) }
@inlinable public func MCSPrefetcherErrorLog(_ format: String) { MCSErrorLog(.prefetcher, format) }

// asset reader
@inlinable public func MCSAssetReaderDebugLog(_ format: String) { MCSDebugLog(.assetReader, format) }
@inlinable public func MCSAssetReaderErrorLog(_ format: String) { MCSErrorLog(.assetReader, format) }

// content reader
@inlinable public func MCSContentReaderDebugLog(_ format: String) { MCSDebugLog(.contentReader, format) }
@inlinable public func MCSContentReaderErrorLog(_ format: String) { MCSErrorLog(.contentReader, format) }

// downloader
@inlinable public func MCSDownloaderDebugLog(_ format: String) { MCSDebugLog(.downloader, format) }
@inlinable public func MCSDownloaderErrorLog(_ format: String) { MCSErrorLog(.downloader, format) }

// HTTP connection
@inlinable public func MCSHTTPConnectionDebugLog(_ format: String) { MCSDebugLog(.httpConnection, format) }
@inlinable public func MCSHTTPConnectionErrorLog(_ format: String) { MCSErrorLog(.httpConnection, format) }

// proxy Task
@inlinable public func MCSProxyTaskDebugLog(_ format: String) { MCSDebugLog(.proxyTask, format) }
@inlinable public func MCSProxyTaskErrorLog(_ format: String) { MCSErrorLog(.proxyTask, format) }
#else
@inlinable public func MCSDebugLog(_ option: MCSLogOptions, _ format: String) {}
@inlinable public func MCSErrorLog(_ option: MCSLogOptions, _ format: String) {}
@inlinable public func MCSPrefetcherDebugLog(_ format: String) {}
@inlinable public func MCSPrefetcherErrorLog(_ format: String) {}
@inlinable public func MCSAssetReaderDebugLog(_ format: String) {}
@inlinable public func MCSAssetReaderErrorLog(_ format: String) {}
@inlinable public func MCSContentReaderDebugLog(_ format: String) {}
@inlinable public func MCSContentReaderErrorLog(_ format: String) {}
@inlinable public func MCSDownloaderDebugLog(_ format: String) {}
@inlinable public func MCSDownloaderErrorLog(_ format: String) {}
@inlinable public func MCSHTTPConnectionDebugLog(_ format: String) {}
@inlinable public func MCSHTTPConnectionErrorLog(_ format: String) {}
@inlinable public func MCSProxyTaskDebugLog(_ format: String) {}
@inlinable public func MCSProxyTaskErrorLog(_ format: String) {}
#endif

