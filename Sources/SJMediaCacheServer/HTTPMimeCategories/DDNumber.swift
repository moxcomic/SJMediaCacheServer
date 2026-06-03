//
//  DDNumber.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer - Categories/DDNumber
//  由 Objective-C 版 DDNumber.h / DDNumber.m 等价转换而来。
//
//  说明:
//  - 原 ObjC 为 `NSNumber (DDNumber)` 分类, 提供把字符串解析到 SInt64 / UInt64 /
//    NSInteger / NSUInteger 的工具方法(通过 inout 指针返回数值, 返回值表示是否成功)。
//  - Swift 中保留 NSNumber 上的同名静态方法(选择器 parseString:intoUInt64: 等),
//    供同 module 内的调用点(HTTPConnection)按原名引用。
//  - 解析逻辑忠实复刻原 ObjC: 用 C 标准库 strtoll / strtoull / strtol / strtoul, 并检测 errno。
//

import Foundation

// MARK: - NSNumber (DDNumber)

extension NSNumber {

    /// 解析字符串到 SInt64
    /// - Returns: 成功返回 true; str 为 nil 或解析出错返回 false。
    @discardableResult
    static func parseString(_ str: String?, intoSInt64 pNum: UnsafeMutablePointer<Int64>) -> Bool {
        guard let str = str else {
            pNum.pointee = 0
            return false
        }
        errno = 0
        // 在 32 位与 64 位机器上, long long 均为 64 位
        pNum.pointee = strtoll(str, nil, 10)
        return errno == 0
    }

    /// 解析字符串到 UInt64
    @discardableResult
    static func parseString(_ str: String?, intoUInt64 pNum: UnsafeMutablePointer<UInt64>) -> Bool {
        guard let str = str else {
            pNum.pointee = 0
            return false
        }
        errno = 0
        // 在 32 位与 64 位机器上, unsigned long long 均为 64 位
        pNum.pointee = strtoull(str, nil, 10)
        return errno == 0
    }

    /// 解析字符串到 NSInteger
    @discardableResult
    static func parseString(_ str: String?, intoNSInteger pNum: UnsafeMutablePointer<Int>) -> Bool {
        guard let str = str else {
            pNum.pointee = 0
            return false
        }
        errno = 0
        // LP64 上 NSInteger = long = 64 位; 否则 = int = 32 位
        pNum.pointee = Int(strtol(str, nil, 10))
        return errno == 0
    }

    /// 解析字符串到 NSUInteger
    @discardableResult
    static func parseString(_ str: String?, intoNSUInteger pNum: UnsafeMutablePointer<UInt>) -> Bool {
        guard let str = str else {
            pNum.pointee = 0
            return false
        }
        errno = 0
        // LP64 上 NSUInteger = unsigned long = 64 位; 否则 = unsigned int = 32 位
        pNum.pointee = UInt(strtoul(str, nil, 10))
        return errno == 0
    }
}

