//
//  HTTPLogging.swift
//  CocoaHTTPServer
//
//  Created by Single on 2018/5/18.
//  Copyright © 2018年 Single. All rights reserved.
//
//  Swift 6.3 移植: 由 KTVCocoaHTTPServer 的 HTTPLogging.h/.m 转换而来。
//  保持原日志接口名与等价行为(原实现为空, 仅占位)。
//

import Foundation

// MARK: - 日志级别标志 (与原 ObjC 宏 HTTP_LOG_FLAG_* 等价)

/// 日志标志位。原 ObjC 中以宏定义, 这里用整型常量保持数值一致。
let HTTP_LOG_FLAG_ERROR: Int   = (1 << 0)
let HTTP_LOG_FLAG_WARN: Int    = (1 << 1)
let HTTP_LOG_FLAG_INFO: Int    = (1 << 2)
let HTTP_LOG_FLAG_VERBOSE: Int = (1 << 3)
let HTTP_LOG_FLAG_TRACE: Int   = (1 << 4)

// MARK: - 日志级别 (与原 ObjC 宏 HTTP_LOG_LEVEL_* 等价)

let HTTP_LOG_LEVEL_OFF: Int     = 0
let HTTP_LOG_LEVEL_ERROR: Int   = (HTTP_LOG_LEVEL_OFF   | HTTP_LOG_FLAG_ERROR)
let HTTP_LOG_LEVEL_WARN: Int    = (HTTP_LOG_LEVEL_ERROR | HTTP_LOG_FLAG_WARN)
let HTTP_LOG_LEVEL_INFO: Int    = (HTTP_LOG_LEVEL_WARN  | HTTP_LOG_FLAG_INFO)
let HTTP_LOG_LEVEL_VERBOSE: Int = (HTTP_LOG_LEVEL_INFO  | HTTP_LOG_FLAG_VERBOSE)

// MARK: - HTTPLogging

/// 原 HTTPLogging 类的 Swift 等价实现。
/// 原 ObjC 实现体为空(不做任何输出), 这里忠实保留: 所有调用均为无操作。
/// 通过下方的 KTVCHSLog / HTTPLog* 内联函数被调用, 与原宏调用点一一对应。
final class HTTPLogging {
    /// 与原 `+ (void)log:(int)level format:(NSString *)format, ...` 等价(空实现)。
    class func log(_ level: Int, format: String, _ args: CVarArg...) {
        // 原实现为空, 保持无操作。
    }
}

// MARK: - 日志便捷函数 (替代原 ObjC 宏 KTVCHSLog / HTTPLog*)
//
// 原 ObjC 通过宏在调用点拼接 THIS_FILE / THIS_METHOD。Swift 无对应宏,
// 这里提供内联函数, 由于 HTTPLogging.log 为空实现, 这些函数同样无副作用,
// 仅为保留调用点结构、保证行为等价(无日志输出)。

@inline(__always)
func KTVCHSLog(_ level: Int, _ format: String, _ args: CVarArg...) {
    // 转发到空实现, 不产生输出。
}

@inline(__always)
func HTTPLogError(_ format: String, _ args: CVarArg...) { }

@inline(__always)
func HTTPLogWarn(_ format: String, _ args: CVarArg...) { }

@inline(__always)
func HTTPLogInfo(_ format: String, _ args: CVarArg...) { }

@inline(__always)
func HTTPLogVerbose(_ format: String, _ args: CVarArg...) { }

@inline(__always)
func HTTPLogTrace() { }

@inline(__always)
func HTTPLogTrace2(_ format: String, _ args: CVarArg...) { }

