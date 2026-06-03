//
//  HTTPRedirectResponse.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer — Responses
//  由 ObjC 版 HTTPRedirectResponse.h/.m 转写为 Swift。
//

import Foundation

/// 302 重定向响应。通过 Location 头返回重定向目标路径, 无响应体。
@objc(HTTPRedirectResponse)
public final class HTTPRedirectResponse: NSObject, HTTPResponse {

    private let redirectPath: String

    // MARK: - Init

    @objc(initWithPath:)
    public init(path: String) {
        self.redirectPath = path
        super.init()
    }

    // MARK: - HTTPResponse

    public func contentLength() -> UInt64 {
        return 0
    }

    public func offset() -> UInt64 {
        return 0
    }

    public func setOffset(_ offset: UInt64) {
        // 无需处理
    }

    public func readData(ofLength length: UInt) -> Data? {
        return nil
    }

    public func isDone() -> Bool {
        return true
    }

    // MARK: - HTTPResponse (optional)

    public func httpHeaders() -> [AnyHashable: Any] {
        return ["Location": redirectPath]
    }

    public func status() -> Int {
        return 302
    }
}

