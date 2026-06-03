//
//  MultipartMessageHeader.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer - Mime/MultipartMessageHeader
//  由 Objective-C 版 MultipartMessageHeader.h / .m 等价转换而来。
//
//  Created by Валерий Гаврилов on 29.03.12.
//  Copyright (c) 2012 LLC "Online Publishing Partners" (onlinepp.ru). All rights reserved.
//
//  说明:
//  - 解析一个 MIME part 的多行头部(各字段以 \r\n 分隔), 并支持头部续行(folding)。
//  - 忠实复刻原 ObjC 的字节级解析逻辑与默认值处理。
//  - contentTransferEncoding 枚举沿用原始 C 枚举值定义。
//

import Foundation

// MARK: - Content-Transfer-Encoding 枚举(对应原 C 匿名枚举)

/// 内容传输编码(数值与原 ObjC C 枚举完全一致)。
public enum ContentTransferEncoding: Int, Sendable {
    case unknown = 0          // contentTransferEncoding_unknown
    case sevenBit             // contentTransferEncoding_7bit
    case eightBit             // contentTransferEncoding_8bit
    case binary               // contentTransferEncoding_binary
    case base64               // contentTransferEncoding_base64
    case quotedPrintable      // contentTransferEncoding_quotedPrintable
}

// 提供与原 C 标识符同名的整型常量, 方便逐字翻译的调用点使用。
let contentTransferEncoding_unknown = ContentTransferEncoding.unknown.rawValue
let contentTransferEncoding_7bit = ContentTransferEncoding.sevenBit.rawValue
let contentTransferEncoding_8bit = ContentTransferEncoding.eightBit.rawValue
let contentTransferEncoding_binary = ContentTransferEncoding.binary.rawValue
let contentTransferEncoding_base64 = ContentTransferEncoding.base64.rawValue
let contentTransferEncoding_quotedPrintable = ContentTransferEncoding.quotedPrintable.rawValue

// MARK: - 本地日志辅助(对应原 HTTPLogging 宏, 本库实现为 no-op)

@inline(__always)
private func HTTPLogWarn(_ message: @autoclosure () -> String) { }
@inline(__always)
private func HTTPLogVerbose(_ message: @autoclosure () -> String) { }

// MARK: - MultipartMessageHeader

@objc(MultipartMessageHeader)
public class MultipartMessageHeader: NSObject {

    private var _fields: NSMutableDictionary
    private var _encoding: Int
    // 原 ObjC 声明了 contentDispositionName 实例变量, 但未实际使用, 这里保留为占位。
    private var contentDispositionName: String?

    @objc public var fields: NSDictionary? { _fields }
    @objc public var encoding: Int { _encoding }

    // 注意: formEncoding 为 String.Encoding(ObjC NSStringEncoding), 无法 @objc 暴露,
    // 该类型仅在同 module 内被使用, 因此构造器以 Swift 原生形式提供。
    public init(data: Data, formEncoding: String.Encoding) {
        _fields = NSMutableDictionary(capacity: 1)
        // 若未指明编码, 默认 unknown
        _encoding = contentTransferEncoding_unknown
        super.init()

        let fieldsLocal = _fields

        data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
            guard let base = rawBuffer.bindMemory(to: CChar.self).baseAddress else {
                return
            }
            var bytes = base
            var length = data.count
            var offset = 0

            // 按 \r\n 把头部切分为多个字段
            let fields_separator: UInt16 = 0x0A0D // \r\n

            while offset < length - 2 {
                // !isspace 条件用于支持头部续行(unfolding)
                let pair = UnsafeRawPointer(bytes + offset).loadUnaligned(as: UInt16.self)
                let nextIsSpace = mcs_isspace(bytes[offset + 2])
                if pair == fields_separator && ((offset == length - 2) || !nextIsSpace) {
                    let fieldData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: UnsafeRawPointer(bytes)),
                                         count: offset,
                                         deallocator: .none)
                    if let field = MultipartMessageHeaderField(data: fieldData, contentEncoding: formEncoding),
                       let name = field.name {
                        fieldsLocal.setObject(field, forKey: name as NSString)
                        HTTPLogVerbose("MultipartFormDataParser: Processed Header field '\(name)'")
                    } else {
                        HTTPLogWarn("MultipartFormDataParser: Failed to parse MIME header field.")
                    }

                    // 移动到下一个头字段
                    bytes += offset + 2
                    length -= offset + 2
                    offset = 0
                    continue
                }
                offset += 1
            }
        }

        if _fields.count == 0 {
            // 空头部: 设置默认值(默认头)。
            _fields.setObject("text/plain", forKey: "Content-Type" as NSString)
        }
    }

    public override var description: String {
        return "\(_fields)"
    }
}

// MARK: - isspace 等价(C `isspace`)

/// 判断字符是否为空白(空格 / \t / \n / \v / \f / \r), 与 C `isspace` 等价。
@inline(__always)
func mcs_isspace(_ c: CChar) -> Bool {
    switch c {
    case CChar(bitPattern: UInt8(ascii: " ")),
         CChar(0x09), // \t
         CChar(0x0A), // \n
         CChar(0x0B), // \v
         CChar(0x0C), // \f
         CChar(0x0D): // \r
        return true
    default:
        return false
    }
}

