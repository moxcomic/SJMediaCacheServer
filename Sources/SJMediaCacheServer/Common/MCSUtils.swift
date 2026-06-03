//
//  MCSUtils.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/8.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  说明: 由原 MCSUtils.h / MCSUtils.m 转换而来。
//  其中 MCSResponseContentRange / MCSRequestContentRange 为 C struct, Swift 采用原生 struct 表达(无法 @objc)。
//  各全局 C 函数转换为 Swift 全局函数, 保留原始函数名与语义。
//

import Foundation
#if DEBUG
import Darwin.Mach.mach_time
#endif

// MARK: - Request

/// 判断请求是否为 Range 请求(含 Range / range 头)
public func MCSRequestIsRangeRequest(_ request: URLRequest) -> Bool {
    let requestHeaders = request.allHTTPHeaderFields
    return (requestHeaders?["Range"] ?? requestHeaders?["range"]) != nil
}

// MARK: - 响应 Content-Range

/// 响应内容范围。start == NSNotFound 表示未定义。
public struct MCSResponseContentRange: Equatable, Sendable {
    public var start: Int
    public var end: Int
    public var totalLength: Int
    public init(start: Int, end: Int, totalLength: Int) {
        self.start = start
        self.end = end
        self.totalLength = totalLength
    }
}

/// 未定义的响应内容范围常量。
public let MCSResponseContentRangeUndefined = MCSResponseContentRange(start: NSNotFound, end: NSNotFound, totalLength: NSNotFound)

/// 从 HTTP 响应解析 Content-Range。
public func MCSResponseGetContentRange(_ response: HTTPURLResponse) -> MCSResponseContentRange {
    if response.statusCode == MCS_RESPONSE_CODE_OK {
        let totalLength = MCSResponseGetContentLength(response)
        if totalLength != 0 {
            return MCSResponseContentRange(start: 0, end: totalLength, totalLength: totalLength)
        }
    } else if response.statusCode == MCS_RESPONSE_CODE_PARTIAL_CONTENT {
        let responseHeaders = response.allHeaderFields
        let bytes = (responseHeaders["Content-Range"] as? String) ?? (responseHeaders["content-range"] as? String)
        if let bytes = bytes, !bytes.isEmpty {
            let prefix = "bytes "
            // 与原始实现一致: substring(范围 = prefix.length ..< 末尾)
            let nsbytes = bytes as NSString
            let rangeString = nsbytes.substring(with: NSRange(location: (prefix as NSString).length, length: nsbytes.length - (prefix as NSString).length))
            let components = rangeString.components(separatedBy: "-")
            let start = Int((components.first as NSString?)?.longLongValue ?? 0)
            let end = Int((components.last as NSString?)?.longLongValue ?? 0)
            // totalLength 取最后一段以 "/" 分隔后的最后一部分(等价于 lastPathComponent)
            let totalLength = Int((((components.last ?? "") as NSString).lastPathComponent as NSString).longLongValue)
            return MCSResponseContentRange(start: start, end: end, totalLength: totalLength)
        }
    }
    return MCSResponseContentRange(start: NSNotFound, end: NSNotFound, totalLength: NSNotFound)
}

/// 将响应内容范围转换为 NSRange(end 为闭区间, 因此 length = end + 1 - start)。
public func MCSResponseRange(_ responseRange: MCSResponseContentRange) -> NSRange {
    return NSRange(location: responseRange.start, length: responseRange.end + 1 - responseRange.start)
}

/// 获取响应 Server 头。
public func MCSResponseGetServer(_ response: HTTPURLResponse) -> String? {
    let responseHeaders = response.allHeaderFields
    return (responseHeaders["Server"] as? String) ?? (responseHeaders["server"] as? String)
}

/// 获取响应 Content-Type 头。
public func MCSResponseGetContentType(_ response: HTTPURLResponse) -> String? {
    let responseHeaders = response.allHeaderFields
    return (responseHeaders["Content-Type"] as? String) ?? (responseHeaders["content-type"] as? String)
}

/// 获取响应 Content-Length 头。
public func MCSResponseGetContentLength(_ response: HTTPURLResponse) -> Int {
    let responseHeaders = response.allHeaderFields
    let contentLength = (responseHeaders["Content-Length"]) ?? (responseHeaders["content-length"])
    if let str = contentLength as? String {
        return Int((str as NSString).longLongValue)
    }
    if let num = contentLength as? NSNumber {
        return num.intValue
    }
    return 0
}

/// 判断响应内容范围是否未定义。
public func MCSResponseRangeIsUndefined(_ range: MCSResponseContentRange) -> Bool {
    return range.start == NSNotFound && range.end == NSNotFound && range.totalLength == NSNotFound
}

// MARK: - 请求 Content-Range

/// 请求内容范围。start == NSNotFound 表示未定义。
public struct MCSRequestContentRange: Equatable, Sendable {
    public var start: Int
    public var end: Int
    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }
}

/// 未定义的请求内容范围常量。
public let MCSRequestContentRangeUndefined = MCSRequestContentRange(start: NSNotFound, end: NSNotFound)

/// 从请求头解析 Range。详见 RFC7233 2.1 Byte Ranges。
public func MCSRequestGetContentRange(_ requestHeaders: [AnyHashable: Any]) -> MCSRequestContentRange {
    if requestHeaders.isEmpty {
        return MCSRequestContentRange(start: NSNotFound, end: NSNotFound)
    }

    /*
     https://tools.ietf.org/html/rfc7233#section-2.1

     2.1.  Byte Ranges
        bytes-unit       = "bytes"
        byte-ranges-specifier = bytes-unit "=" byte-range-set
        byte-range-set  = 1#( byte-range-spec / suffix-byte-range-spec )
        byte-range-spec = first-byte-pos "-" [ last-byte-pos ]
        first-byte-pos  = 1*DIGIT
        last-byte-pos   = 1*DIGIT

        e.g.
          bytes=0-499
          bytes=500-999
          bytes=-500
          bytes=9500-
     */
    guard let bytes = (requestHeaders["Range"] as? String) ?? (requestHeaders["range"] as? String) else {
        return MCSRequestContentRange(start: NSNotFound, end: NSNotFound)
    }
    let prefix = "bytes="
    let nsbytes = bytes as NSString
    let prefixLen = (prefix as NSString).length
    // 与原始实现保持一致的子串截取方式
    let rangeString = nsbytes.substring(with: NSRange(location: prefixLen, length: nsbytes.length - prefixLen))
    let components = rangeString.components(separatedBy: "-")

    var start = NSNotFound
    if let first = components.first, !first.isEmpty {
        start = Int((first as NSString).longLongValue)
    }

    var end = NSNotFound
    if let last = components.last, !last.isEmpty {
        end = Int((last as NSString).longLongValue)
    }

    return MCSRequestContentRange(start: start, end: end)
}

/// 将请求内容范围转换为 NSRange。
/// 若 start 或 end 为 NSNotFound, length 取 NSNotFound。
public func MCSRequestRange(_ requestRange: MCSRequestContentRange) -> NSRange {
    let length: Int
    if requestRange.start == NSNotFound || requestRange.end == NSNotFound {
        length = NSNotFound
    } else {
        length = requestRange.end + 1 - requestRange.start
    }
    return NSRange(location: requestRange.start, length: length)
}

/// 判断请求内容范围是否未定义。
public func MCSRequestRangeIsUndefined(_ range: MCSRequestContentRange) -> Bool {
    return range.start == NSNotFound && range.end == NSNotFound
}

// MARK: - NSRange 工具

/// 未定义的 NSRange 常量。
public let MCSNSRangeUndefined = NSRange(location: NSNotFound, length: NSNotFound)

/// 判断 NSRange 是否未定义。
public func MCSNSRangeIsUndefined(_ range: NSRange) -> Bool {
    return range.location == NSNotFound || range.length == NSNotFound
}

/// 判断 main 是否完全包含 sub。
public func MCSNSRangeContains(_ main: NSRange, _ sub: NSRange) -> Bool {
    return (main.location <= sub.location) && (main.location + main.length >= sub.location + sub.length)
}

/// 根据 HTTP 响应推断建议的文件扩展名。
public func MCSSuggestedFilepathExtension(_ response: HTTPURLResponse) -> String? {
    let ext = (response.suggestedFilename as NSString?)?.pathExtension
    if let ext = ext, !ext.isEmpty {
        return ext
    }
    let contentType = MCSResponseGetContentType(response)
    return (contentType as NSString?)?.lastPathComponent
}

// MARK: - DEBUG 计时

#if DEBUG
/// 起始时间(mach_absolute_time)
public func MCSStartTime() -> UInt64 {
    return mach_absolute_time()
}

// 时间换算 scale 只会初始化一次, 之后只读, 故使用 nonisolated(unsafe)。
nonisolated(unsafe) private var mcs_timebase_scale: Double = 0
private let mcs_timebase_once: Void = {
    var tbi = mach_timebase_info_data_t()
    mach_timebase_info(&tbi)
    var scale = Double(tbi.numer)
    scale = scale / Double(tbi.denom)
    mcs_timebase_scale = scale
}()

/// 计算自 elapsed_time 起经过的秒数。
public func MCSEndTime(_ elapsedTime: UInt64) -> TimeInterval {
    _ = mcs_timebase_once
    let now = mach_absolute_time() - elapsedTime
    var fTotalT = Double(now)
    fTotalT = fTotalT * mcs_timebase_scale   // 转为纳秒
    fTotalT = fTotalT / 1_000_000_000.0
    return fTotalT
}
#endif

// MARK: - 队列创建

// 注: 原 ObjC 通过 MCS_QUEUE_ENABLE_DEBUG 宏在 DEBUG 下做死锁检测, 默认关闭。
// 这里默认走普通的 DispatchQueue 创建路径, 与原始默认行为等价。

/// 创建队列(与原 mcs_dispatch_queue_create 宏等价: 默认即普通 DispatchQueue 创建)。
public func mcs_dispatch_queue_create(_ label: String?, _ attr: DispatchQueue.Attributes) -> DispatchQueue {
    return DispatchQueue(label: label ?? "", attributes: attr)
}

/// 获取 NSHashTable 全部对象(count 为 0 时返回 nil), 等价于原 MCSAllHashTableObjects。
public func MCSAllHashTableObjects<T>(_ table: NSHashTable<T>) -> [T]? where T: AnyObject {
    return table.count != 0 ? table.allObjects : nil
}

