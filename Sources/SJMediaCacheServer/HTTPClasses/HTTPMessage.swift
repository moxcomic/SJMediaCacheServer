//
//  HTTPMessage.swift
//  CocoaHTTPServer
//
//  Swift 6.3 移植: 由 KTVCocoaHTTPServer 的 HTTPMessage.h/.m 转换而来。
//  HTTPMessage 是对 Apple CFHTTPMessage 的简单封装。
//

import Foundation
import CFNetwork

// MARK: - HTTP 版本常量 (与原 ObjC 宏 HTTPVersion1_0 / HTTPVersion1_1 等价)

/// 对应原宏 `#define HTTPVersion1_0 ((NSString *)kCFHTTPVersion1_0)`
let HTTPVersion1_0: String = kCFHTTPVersion1_0 as String
/// 对应原宏 `#define HTTPVersion1_1 ((NSString *)kCFHTTPVersion1_1)`
let HTTPVersion1_1: String = kCFHTTPVersion1_1 as String

// MARK: - HTTPMessage

/// HTTPMessage: 对 Apple CFHTTPMessage 的 Objective-C/Swift 简单封装。
///
/// 说明: CFHTTPMessageRef 本身非 Sendable, 本类的实例只在单个连接所属的串行队列
/// (connectionQueue) 或 serverQueue 上使用, 不跨线程共享可变状态, 队列语义由调用方保证。
final class HTTPMessage {
    /// 底层 CFHTTPMessage 引用。
    private let message: CFHTTPMessage

    /// 创建一个空的请求消息。对应 `- (id)initEmptyRequest`。
    init() {
        message = CFHTTPMessageCreateEmpty(nil, true).takeRetainedValue()
    }

    /// 以指定方法/URL/版本创建请求消息。
    /// 对应 `- (id)initRequestWithMethod:URL:version:`。
    init(method: String, url: URL, version: String) {
        message = CFHTTPMessageCreateRequest(nil,
                                             method as CFString,
                                             url as CFURL,
                                             version as CFString).takeRetainedValue()
    }

    /// 以指定状态码/描述/版本创建响应消息。
    /// 对应 `- (id)initResponseWithStatusCode:description:version:`。
    /// description 可空(原 ObjC 允许传 nil)。
    init(statusCode code: Int, description: String?, version: String) {
        message = CFHTTPMessageCreateResponse(nil,
                                              CFIndex(code),
                                              description as CFString?,
                                              version as CFString).takeRetainedValue()
    }

    // CFHTTPMessage 自动管理生命周期(takeRetainedValue 已持有), 无需手动 dealloc。

    /// 向消息追加字节流(用于增量解析)。对应 `- (BOOL)appendData:`。
    @discardableResult
    func appendData(_ data: Data) -> Bool {
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                // 空数据: CFHTTPMessageAppendBytes 对长度 0 也安全, 但 baseAddress 可能为 nil。
                var dummy: UInt8 = 0
                return CFHTTPMessageAppendBytes(message, &dummy, 0)
            }
            return CFHTTPMessageAppendBytes(message, base, raw.count)
        }
    }

    /// 头部是否已完整接收。对应 `- (BOOL)isHeaderComplete`。
    func isHeaderComplete() -> Bool {
        return CFHTTPMessageIsHeaderComplete(message)
    }

    /// HTTP 版本。对应 `- (NSString *)version`。
    func version() -> String? {
        return CFHTTPMessageCopyVersion(message).takeRetainedValue() as String?
    }

    /// 请求方法(GET/HEAD/POST...)。对应 `- (NSString *)method`。
    func method() -> String? {
        return CFHTTPMessageCopyRequestMethod(message)?.takeRetainedValue() as String?
    }

    /// 请求 URL。对应 `- (NSURL *)url`。
    func url() -> URL? {
        return CFHTTPMessageCopyRequestURL(message)?.takeRetainedValue() as URL?
    }

    /// 响应状态码。对应 `- (NSInteger)statusCode`。
    func statusCode() -> Int {
        return Int(CFHTTPMessageGetResponseStatusCode(message))
    }

    /// 所有头字段。对应 `- (NSDictionary *)allHeaderFields`。
    func allHeaderFields() -> [String: String]? {
        guard let dict = CFHTTPMessageCopyAllHeaderFields(message)?.takeRetainedValue() else {
            return nil
        }
        return dict as? [String: String]
    }

    /// 读取指定头字段值。对应 `- (NSString *)headerField:`。
    func headerField(_ headerField: String) -> String? {
        return CFHTTPMessageCopyHeaderFieldValue(message, headerField as CFString)?.takeRetainedValue() as String?
    }

    /// 设置头字段值。对应 `- (void)setHeaderField:value:`。
    func setHeaderField(_ headerField: String, value: String) {
        CFHTTPMessageSetHeaderFieldValue(message,
                                         headerField as CFString,
                                         value as CFString)
    }

    /// 序列化为完整报文数据。对应 `- (NSData *)messageData`。
    func messageData() -> Data? {
        return CFHTTPMessageCopySerializedMessage(message)?.takeRetainedValue() as Data?
    }

    /// 消息体。对应 `- (NSData *)body`。
    func body() -> Data? {
        return CFHTTPMessageCopyBody(message)?.takeRetainedValue() as Data?
    }

    /// 设置消息体。对应 `- (void)setBody:`。
    func setBody(_ body: Data) {
        CFHTTPMessageSetBody(message, body as CFData)
    }
}

