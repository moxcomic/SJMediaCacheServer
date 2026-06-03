//
//  HTTPResponse.swift
//  CocoaHTTPServer
//
//  Swift 6.3 移植: 由 KTVCocoaHTTPServer 的 HTTPResponse.h 转换而来。
//  这是 HTTP 响应对象需遵循的协议。
//

import Foundation

/// HTTPResponse 协议。
///
/// 该名仅作为协议存在(对应实现类是 HTTPFileResponse / HTTPDataResponse 等,
/// 不与协议同名), 因此无需加 `_Protocol` 后缀, 直接保留原名 `HTTPResponse`。
///
/// 标注 @objc 以保留 Objective-C 选择器一致性, 并允许在运行时通过
/// `responds(to:)` 探测可选方法(HTTPConnection 大量依赖该能力)。
@objc protocol HTTPResponse: NSObjectProtocol {

    /// 数据总长度(字节)。若事先未知, 应实现 isChunked 并返回 true。
    @objc func contentLength() -> UInt64

    /// 当前读取偏移(支持 Range 请求 / 断点续传)。
    @objc func offset() -> UInt64
    /// 设置读取偏移。
    @objc func setOffset(_ offset: UInt64)

    /// 读取指定长度的数据。
    /// 允许返回小于请求长度的数据, 但不得返回大于请求长度的数据。
    @objc func readData(ofLength length: UInt) -> Data?

    /// 是否已读取完所有数据。
    @objc func isDone() -> Bool

    // MARK: - 可选

    /// 是否需要延迟发送响应头(用于异步计算头部)。
    @objc optional func delayResponseHeaders() -> Bool

    /// 响应状态码(如重定向 301 等)。
    @objc optional func status() -> Int

    /// 额外的 HTTP 响应头。
    @objc optional func httpHeaders() -> [String: String]

    /// 是否使用分块传输(Transfer-Encoding: chunked); 内容长度未知时返回 true。
    @objc optional func isChunked() -> Bool

    /// 连接关闭或响应结束时回调; 异步响应应实现此方法以避免在连接释放后回调。
    @objc optional func connectionDidClose()
}

