//
//  HTTPDataResponse.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer — Responses
//  由 ObjC 版 HTTPDataResponse.h/.m 转写为 Swift。
//

import Foundation

/// NSData 包装的同步响应。可用于发送自定义的内存数据响应。
@objc(HTTPDataResponse)
public final class HTTPDataResponse: NSObject, HTTPResponse {

    private var offsetValue: Int
    private let data: Data

    // MARK: - Init

    @objc(initWithData:)
    public init(data dataParam: Data) {
        self.offsetValue = 0
        self.data = dataParam
        super.init()
    }

    // MARK: - HTTPResponse

    public func contentLength() -> UInt64 {
        return UInt64(data.count)
    }

    public func offset() -> UInt64 {
        return UInt64(offsetValue)
    }

    public func setOffset(_ offset: UInt64) {
        offsetValue = Int(offset)
    }

    public func readData(ofLength length: UInt) -> Data? {
        let remaining = data.count - offsetValue
        let lengthInt = Int(length)
        let readLength = lengthInt < remaining ? lengthInt : remaining

        // 等价于 ObjC 的 dataWithBytesNoCopy:length:freeWhenDone:NO,
        // 返回 [offset, offset+readLength) 子区间的数据。
        let start = offsetValue
        offsetValue += readLength
        return data.subdata(in: start..<(start + readLength))
    }

    public func isDone() -> Bool {
        return offsetValue == data.count
    }
}

