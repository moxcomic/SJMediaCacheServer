//
//  HTTPErrorResponse.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer — Responses
//  由 ObjC 版 HTTPErrorResponse.h/.m 转写为 Swift。
//

import Foundation

/// 仅返回 HTTP 状态码的错误响应, 不含响应体。
@objc(HTTPErrorResponse)
public final class HTTPErrorResponse: NSObject, HTTPResponse {

    private let statusValue: Int

    // MARK: - Init

    @objc(initWithErrorCode:)
    public init(errorCode httpErrorCode: Int32) {
        self.statusValue = Int(httpErrorCode)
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

    public func status() -> Int {
        return statusValue
    }
}

