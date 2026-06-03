//
//  MultipartMessageHeaderField.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer - Mime/MultipartMessageHeaderField
//  由 Objective-C 版 MultipartMessageHeaderField.h / .m 等价转换而来。
//
//  说明:
//  - 解析单个 MIME 头字段(形如 `name: value; param1=...; param2="..."`)。
//  - 忠实复刻原 ObjC 的字节级解析逻辑(findChar / extractParamValue / parseHeaderValueBytes)。
//  - 原日志宏(HTTPLogError 等)在本库的 HTTPLogging 实现中为空操作; 这里以本地
//    no-op 辅助函数保留语义, 不引入跨块耦合, 行为与原版严格等价。
//

import Foundation

// MARK: - 本地日志辅助(对应原 HTTPLogging 宏, 本库实现为 no-op)

@inline(__always)
private func HTTPLogError(_ message: @autoclosure () -> String) { }
@inline(__always)
private func HTTPLogWarn(_ message: @autoclosure () -> String) { }
@inline(__always)
private func HTTPLogVerbose(_ message: @autoclosure () -> String) { }

// MARK: - C 辅助函数等价物

/// 在 [str, str+length) 中查找字符 c, 返回偏移; 未找到返回 -1。
func findChar(_ str: UnsafePointer<CChar>, _ length: Int, _ c: CChar) -> Int {
    var offset = 0
    while offset < length {
        if str[offset] == c {
            return offset
        }
        offset += 1
    }
    return -1
}

/// 提取参数值(去除两端引号、还原转义符)。
func extractParamValue(_ bytes: UnsafePointer<CChar>, _ length: Int, _ encoding: String.Encoding) -> String? {
    if length == 0 {
        return nil
    }
    var value: NSMutableString?

    let quote = CChar(bitPattern: UInt8(ascii: "\""))
    if bytes[0] == quote {
        // 值可能被引号包裹, 去掉引号取得真正内容。
        value = NSMutableString(bytes: bytes + 1, length: length - 2, encoding: encoding.rawValue)
    } else {
        value = NSMutableString(bytes: bytes, length: length, encoding: encoding.rawValue)
    }

    guard let value = value else {
        return nil
    }

    // 还原被转义的字符
    var range = value.range(of: "\\")
    while range.length != 0 {
        value.deleteCharacters(in: range)
        range.location += 1
        range = value.range(of: "\\", options: .literal, range: range)
    }
    return value as String
}

// MARK: - MultipartMessageHeaderField

@objc(MultipartMessageHeaderField)
public class MultipartMessageHeaderField: NSObject {

    private var _name: String?
    private var _value: String?
    private var _params: NSMutableDictionary

    @objc public var name: String? { _name }
    @objc public var value: String? { _value }
    @objc public var params: NSDictionary? { _params }

    /// 解析失败时返回 nil(对应 ObjC `init` 返回 nil)。
    /// 注意: contentEncoding 为 String.Encoding(ObjC NSStringEncoding), 无法 @objc 暴露,
    /// 该类型仅在同 module 内被使用, 因此构造器以 Swift 原生形式提供。
    public init?(data: Data, contentEncoding encoding: String.Encoding) {
        _params = NSMutableDictionary(capacity: 1)
        super.init()

        // 用可变本地状态持有指针 + 长度, 模拟原 ObjC 的 char* / length 推进
        let success: Bool = data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> Bool in
            guard let base = rawBuffer.bindMemory(to: CChar.self).baseAddress else {
                return false
            }
            var bytes = base
            var length = data.count

            var separatorOffset = findChar(bytes, length, CChar(bitPattern: UInt8(ascii: ":")))
            if (separatorOffset == -1) || (separatorOffset >= length - 2) {
                HTTPLogError("MultipartFormDataParser: Bad format.No colon in field header.")
                return false
            }

            // 头字段名总是 ASCII 编码
            guard let nm = NSString(bytes: bytes, length: separatorOffset, encoding: String.Encoding.ascii.rawValue) as String? else {
                HTTPLogError("MultipartFormDataParser: Bad MIME header name.")
                return false
            }
            _name = nm

            // 跳过分隔符以及紧随其后的 ' '
            bytes += separatorOffset + 2
            length -= separatorOffset + 2

            separatorOffset = findChar(bytes, length, CChar(bitPattern: UInt8(ascii: ";")))
            if separatorOffset == -1 {
                // 找不到 ';', 表示没有额外参数。
                guard let v = NSString(bytes: bytes, length: length, encoding: encoding.rawValue) as String? else {
                    HTTPLogError("MultipartFormDataParser: Bad MIME header value for header name: '\(nm)'")
                    return false
                }
                _value = v
                return true
            }

            guard let v = NSString(bytes: bytes, length: separatorOffset, encoding: encoding.rawValue) as String? else {
                HTTPLogError("MultipartFormDataParser: Bad MIME header value for header name: '\(nm)'")
                return false
            }
            _value = v
            HTTPLogVerbose("MultipartFormDataParser: Processing  header field '\(nm)' : '\(v)'")

            // 跳过分隔符以及紧随其后的 ' '
            bytes += separatorOffset + 2
            length -= separatorOffset + 2

            // 解析头部 value 后的 "params" 部分
            if !self.parseHeaderValueBytes(bytes, length: length, encoding: encoding) {
                HTTPLogError("MultipartFormDataParser: Bad params for header with name '\(nm)' and value '\(v)'")
                return false
            }
            return true
        }

        if !success {
            return nil
        }
    }

    /// 解析 value 之后的参数键值对部分(忠实复刻原 ObjC 字节级状态机)。
    private func parseHeaderValueBytes(_ bytesIn: UnsafePointer<CChar>, length lengthIn: Int, encoding: String.Encoding) -> Bool {
        var bytes = bytesIn
        var length = lengthIn
        var offset = 0
        var currentParam: String?
        var insideQuote = false

        let quote = CChar(bitPattern: UInt8(ascii: "\""))
        let backslash = CChar(bitPattern: UInt8(ascii: "\\"))
        let equal = CChar(bitPattern: UInt8(ascii: "="))
        let semicolon = CChar(bitPattern: UInt8(ascii: ";"))

        while offset < length {
            if bytes[offset] == quote {
                if offset == 0 || bytes[offset - 1] != backslash {
                    insideQuote = !insideQuote
                }
            }

            // 跳过引号内的字符
            if insideQuote {
                offset += 1
                continue
            }

            if bytes[offset] == equal {
                if currentParam != nil {
                    // 在上一个参数结束前就遇到 '='。
                    return false
                }
                currentParam = NSString(bytes: bytes, length: offset, encoding: String.Encoding.ascii.rawValue) as String?

                bytes += offset + 1
                length -= offset + 1
                offset = 0
                continue
            }

            if bytes[offset] == semicolon {
                guard let cp = currentParam else {
                    // 在 '=' 之前就遇到 ';'。
                    HTTPLogError("MultipartFormDataParser: Unexpected ';' when parsing header")
                    return false
                }
                let paramValue = extractParamValue(bytes, offset, encoding)
                if paramValue == nil {
                    HTTPLogWarn("MultipartFormDataParser: Failed to exctract paramValue for key \(cp) in header \(_name ?? "")")
                } else {
                    #if DEBUG
                    if _params.object(forKey: cp) != nil {
                        HTTPLogWarn("MultipartFormDataParser: param \(cp) mentioned more then once in header \(_name ?? "")")
                    }
                    #endif
                    _params.setObject(paramValue!, forKey: cp as NSString)
                    HTTPLogVerbose("MultipartFormDataParser: header param: \(cp) = \(paramValue!)")
                }

                currentParam = nil

                // ';' 分隔符后跟着 ' ', 一并跳过。
                bytes += offset + 2
                length -= offset + 2
                offset = 0
            }
            offset += 1
        }

        // 添加最后一个参数
        if insideQuote {
            HTTPLogWarn("MultipartFormDataParser: unterminated quote in header \(_name ?? "")")
            // return YES;
        }
        if let cp = currentParam {
            let paramValue = extractParamValue(bytes, length, encoding) ?? ""

            // 原 ObjC: extractParamValue ?: @"", 因此 paramValue 永不为 nil。
            #if DEBUG
            if _params.object(forKey: cp) != nil {
                HTTPLogWarn("MultipartFormDataParser: param \(cp) mentioned more then once in one header")
            }
            #endif
            _params.setObject(paramValue, forKey: cp as NSString)
            HTTPLogVerbose("MultipartFormDataParser: header param: \(cp) = \(paramValue)")
            currentParam = nil
        }

        return true
    }

    public override var description: String {
        return "\(_name ?? ""):\(_value ?? "")\n params: \(_params)"
    }
}

