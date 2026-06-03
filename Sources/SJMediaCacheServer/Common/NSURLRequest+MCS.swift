//
//  NSURLRequest+MCS.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/9.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  说明: 由原 NSURLRequest+MCS.h / .m 转换而来。
//  原 ObjC 工厂方法与实例方法返回 NSMutableURLRequest, 这里对应到 NSMutableURLRequest 扩展 + NSURLRequest 扩展。
//  为了让本 module 内其它代码可以用 Swift 值类型 URLRequest 调用工厂, 同时提供 NSMutableURLRequest 工厂以与 ObjC 一致。
//

import Foundation

// 可被设置到请求里的请求头白名单(只初始化一次, 只读, 故 nonisolated(unsafe))。
nonisolated(unsafe) private let mcs_availableHeaderKeys: [String] = [
    "User-Agent", "user-agent",
    "Connection", "connection",
    "Accept", "accept",
    "Accept-Encoding", "accept-encoding",
    "Accept-Language", "accept-language",
    "Range", "range"
]

extension NSURLRequest {

    // MARK: - 工厂方法

    @objc(mcs_requestWithURL:headers:)
    public class func mcs_request(with URL: URL, headers: [String: String]?) -> NSMutableURLRequest {
        let request = NSMutableURLRequest(url: URL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if let headers = headers {
            for (key, obj) in headers {
                if mcs_availableHeaderKeys.contains(key) {
                    request.setValue(obj, forHTTPHeaderField: key)
                }
            }
        }
        return request
    }

    @objc(mcs_requestWithURL:range:)
    public class func mcs_request(with URL: URL, range: NSRange) -> NSMutableURLRequest {
        return mcs_request(with: URL, headers: nil, range: range)
    }

    @objc(mcs_requestWithURL:headers:range:)
    public class func mcs_request(with URL: URL, headers: [String: String]?, range: NSRange) -> NSMutableURLRequest {
        let request = mcs_request(with: URL, headers: headers)
        return request.mcs_request(withRange: range)
    }

    // MARK: - 实例方法

    /// 解析请求的 Range -> NSRange。
    @objc public var mcs_range: NSRange {
        return MCSRequestRange(MCSRequestGetContentRange(mcs_headers))
    }

    /// 请求头字典。
    @objc public var mcs_headers: [AnyHashable: Any] {
        return self.allHTTPHeaderFields ?? [:]
    }

    /// 调试描述。
    @objc public var mcs_description: String {
        return "\(NSStringFromClass(type(of: self))):<\(Unmanaged.passUnretained(self).toOpaque())> { URL: \(String(describing: self.url)), headers: \(String(describing: self.allHTTPHeaderFields))\n };"
    }

    /// 在请求上设置 Range 头, 返回可变副本。
    @objc(mcs_requestWithRange:)
    public func mcs_request(withRange range: NSRange) -> NSMutableURLRequest {
        // swiftlint:disable:next force_cast
        let request = self.mutableCopy() as! NSMutableURLRequest
        if NSMaxRange(range) == NSNotFound {
            if range.location != NSNotFound {
                request.setValue("bytes=\(range.location)-", forHTTPHeaderField: "Range")
            } else {
                request.setValue("bytes=-\(range.length)", forHTTPHeaderField: "Range")
            }
        } else {
            request.setValue("bytes=\(range.location)-\(NSMaxRange(range) - 1)", forHTTPHeaderField: "Range")
        }
        return request
    }

    @objc(mcs_requestWithRedirectURL:range:)
    public func mcs_request(withRedirectURL URL: URL, range: NSRange) -> NSMutableURLRequest {
        return NSURLRequest.mcs_request(with: URL, headers: self.allHTTPHeaderFields, range: range)
    }

    @objc(mcs_requestWithRedirectURL:)
    public func mcs_request(withRedirectURL URL: URL) -> NSMutableURLRequest {
        return NSURLRequest.mcs_request(with: URL, headers: self.allHTTPHeaderFields)
    }

    @objc(mcs_requestWithHTTPAdditionalHeaders:)
    public func mcs_request(withHTTPAdditionalHeaders HTTPAdditionalHeaders: [String: String]?) -> NSMutableURLRequest {
        let request: NSMutableURLRequest
        if let mutable = self as? NSMutableURLRequest {
            request = mutable
        } else {
            // swiftlint:disable:next force_cast
            request = self.mutableCopy() as! NSMutableURLRequest
        }

        if let HTTPAdditionalHeaders = HTTPAdditionalHeaders {
            let current = request.allHTTPHeaderFields
            for (key, obj) in HTTPAdditionalHeaders {
                if current?[key] == nil {
                    request.setValue(obj, forHTTPHeaderField: key)
                }
            }
        }
        return request
    }
}

// MARK: - URLRequest(值类型) 便捷封装
//
// 本 module 内 Swift 代码大量以值类型 URLRequest 流转, 这里提供等价的便捷入口,
// 内部委托给上面的 NSURLRequest 扩展, 保持行为一致。

extension URLRequest {
    /// 解析请求的 Range -> NSRange。
    public var mcs_range: NSRange {
        return MCSRequestRange(MCSRequestGetContentRange(self.allHTTPHeaderFields ?? [:]))
    }

    /// 请求头字典。
    public var mcs_headers: [AnyHashable: Any] {
        return self.allHTTPHeaderFields ?? [:]
    }

    /// 在请求上设置 Range 头, 返回新的请求。
    public func mcs_request(withRange range: NSRange) -> URLRequest {
        var request = self
        if NSMaxRange(range) == NSNotFound {
            if range.location != NSNotFound {
                request.setValue("bytes=\(range.location)-", forHTTPHeaderField: "Range")
            } else {
                request.setValue("bytes=-\(range.length)", forHTTPHeaderField: "Range")
            }
        } else {
            request.setValue("bytes=\(range.location)-\(NSMaxRange(range) - 1)", forHTTPHeaderField: "Range")
        }
        return request
    }

    public func mcs_request(withRedirectURL URL: URL, range: NSRange) -> URLRequest {
        return NSURLRequest.mcs_request(with: URL, headers: self.allHTTPHeaderFields, range: range) as URLRequest
    }

    public func mcs_request(withRedirectURL URL: URL) -> URLRequest {
        return NSURLRequest.mcs_request(with: URL, headers: self.allHTTPHeaderFields) as URLRequest
    }

    public func mcs_request(withHTTPAdditionalHeaders HTTPAdditionalHeaders: [String: String]?) -> URLRequest {
        var request = self
        if let HTTPAdditionalHeaders = HTTPAdditionalHeaders {
            let current = request.allHTTPHeaderFields
            for (key, obj) in HTTPAdditionalHeaders {
                if current?[key] == nil {
                    request.setValue(obj, forHTTPHeaderField: key)
                }
            }
        }
        return request
    }
}

