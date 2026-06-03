//
//  DDRange.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer - Categories/DDRange
//  由 Objective-C 版 DDRange.h / DDRange.m 等价转换而来。
//
//  DDRange 是 64 位版的 NSRange。HTTP Server 需要支持超大文件:
//  - 32 位架构(ppc / i386)上 NSRange 使用 32 位无符号整数, 最大仅 4GB;
//  - 自定义 DDRange 用 UInt64, 可支持到 16EB。
//  其全部行为与 NSRange 保持一致。
//
//  说明:
//  - 原 C struct `DDRange` 在 Swift 中以 struct 表示(Sendable)。
//  - 原内联函数 DDMakeRange / DDMaxRange / DDLocationInRange / DDEqualRanges 与
//    全局函数 DDUnionRange / DDIntersectionRange / DDStringFromRange / DDRangeFromString /
//    DDRangeCompare 全部保留为同名全局函数。
//  - NSValue 的 DDRange 装箱扩展(valueWithDDRange: / ddrangeValue / ddrangeCompare:)
//    以 @objc 保留, 以便 HTTPConnection 中的 `[ranges sortUsingSelector:@selector(ddrangeCompare:)]`
//    等选择器调用在同 module 内继续可用。
//

import Foundation

// MARK: - DDRange 结构体

/// 64 位版 NSRange
public struct DDRange: Sendable, Equatable {
    public var location: UInt64
    public var length: UInt64

    public init(location: UInt64 = 0, length: UInt64 = 0) {
        self.location = location
        self.length = length
    }
}

// MARK: - 内联函数等价物

/// 构造 DDRange
@inline(__always)
public func DDMakeRange(_ loc: UInt64, _ len: UInt64) -> DDRange {
    return DDRange(location: loc, length: len)
}

/// range 的上界(location + length)
@inline(__always)
public func DDMaxRange(_ range: DDRange) -> UInt64 {
    return range.location &+ range.length
}

/// 判断 loc 是否落在 range 内
@inline(__always)
public func DDLocationInRange(_ loc: UInt64, _ range: DDRange) -> Bool {
    return (loc &- range.location) < range.length
}

/// 判断两个 range 是否相等
@inline(__always)
public func DDEqualRanges(_ range1: DDRange, _ range2: DDRange) -> Bool {
    return (range1.location == range2.location) && (range1.length == range2.length)
}

// MARK: - 全局函数

/// 两个 range 的并集(覆盖二者的最小 range)
public func DDUnionRange(_ range1: DDRange, _ range2: DDRange) -> DDRange {
    var result = DDRange()
    result.location = min(range1.location, range2.location)
    result.length = max(DDMaxRange(range1), DDMaxRange(range2)) - result.location
    return result
}

/// 两个 range 的交集(无交集时返回 {0, 0})
public func DDIntersectionRange(_ range1: DDRange, _ range2: DDRange) -> DDRange {
    var result = DDRange()
    if (DDMaxRange(range1) < range2.location) || (DDMaxRange(range2) < range1.location) {
        return DDMakeRange(0, 0)
    }
    result.location = max(range1.location, range2.location)
    result.length = min(DDMaxRange(range1), DDMaxRange(range2)) - result.location
    return result
}

/// 将 range 序列化为字符串 "{location, length}"
public func DDStringFromRange(_ range: DDRange) -> String {
    return String(format: "{%qu, %qu}", range.location, range.length)
}

/// 从字符串还原 range(忽略 '-', 解析前两个数值分别为 location / length)
public func DDRangeFromString(_ aString: String) -> DDRange {
    var result = DDMakeRange(0, 0)

    // NSRange 会忽略 '-' 字符, 但不忽略 '+' 字符
    let cset = CharacterSet(charactersIn: "+0123456789")

    let scanner = Scanner(string: aString)
    scanner.charactersToBeSkipped = cset.inverted

    let str1 = scanner.scanCharacters(from: cset)
    let str2 = scanner.scanCharacters(from: cset)

    if let str1 = str1 {
        var loc: UInt64 = 0
        NSNumber.parseString(str1, intoUInt64: &loc)
        result.location = loc
    }
    if let str2 = str2 {
        var len: UInt64 = 0
        NSNumber.parseString(str2, intoUInt64: &len)
        result.length = len
    }

    return result
}

/// 比较两个 DDRange:
/// 基准 - 从 0 走向无穷, 谁先遇到; 同时遇到则谁先结束。
public func DDRangeCompare(_ r1: DDRange, _ r2: DDRange) -> ComparisonResult {
    if r1.location < r2.location { return .orderedAscending }
    if r1.location > r2.location { return .orderedDescending }
    if r1.length < r2.length { return .orderedAscending }
    if r1.length > r2.length { return .orderedDescending }
    return .orderedSame
}

// MARK: - NSValue (NSValueDDRangeExtensions)

extension NSValue {

    /// 将 DDRange 装箱为 NSValue(以原始字节方式存储 location + length)
    /// 注意: DDRange 为 Swift struct, 无法 @objc 暴露; 同 module 内调用方直接以
    /// Swift 原生方式调用 `NSValue.value(withDDRange:)` 即可。
    static func value(withDDRange range: DDRange) -> NSValue {
        let fields: [UInt64] = [range.location, range.length]
        // @encode(DDRange) 对应两个 UInt64 字段, 这里直接以字节装箱以保证布局一致。
        return fields.withUnsafeBytes { rawBuffer in
            NSValue(bytes: rawBuffer.baseAddress!, objCType: "{_DDRange=QQ}")
        }
    }

    /// 从 NSValue 取出 DDRange(同上, Swift 原生调用)
    func ddrangeValue() -> DDRange {
        var fields: [UInt64] = [0, 0]
        fields.withUnsafeMutableBytes { rawBuffer in
            self.getValue(rawBuffer.baseAddress!)
        }
        return DDRange(location: fields[0], length: fields[1])
    }

    /// 选择器排序入口: [ranges sortUsingSelector:@selector(ddrangeCompare:)]
    @objc(ddrangeCompare:)
    func ddrangeCompare(_ other: NSValue) -> ComparisonResult {
        let r1 = self.ddrangeValue()
        let r2 = other.ddrangeValue()
        return DDRangeCompare(r1, r2)
    }
}

