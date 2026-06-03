//
//  MultipartFormDataParser.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer - Mime/MultipartFormDataParser
//  由 Objective-C 版 MultipartFormDataParser.h / .m 等价转换而来。
//
//  参考规范:
//  Part one:   http://tools.ietf.org/html/rfc2045 (Format of Internet Message Bodies)
//  Part two:   http://tools.ietf.org/html/rfc2046 (Media Types)
//  Part three: http://tools.ietf.org/html/rfc2047 (Message Header Extensions for Non-ASCII Text)
//  Part four:  http://tools.ietf.org/html/rfc4289 (Registration Procedures)
//  Part five:  http://tools.ietf.org/html/rfc2049 (Conformance Criteria and Examples)
//  Internet message format: http://tools.ietf.org/html/rfc2822
//  Multipart/form-data:     http://tools.ietf.org/html/rfc2388
//
//  说明:
//  - 增量解析 multipart/form-data 流, 通过 delegate 回调分发各 part 的头/内容/边界事件。
//  - 忠实复刻原 ObjC 的字节级状态机, 包括 pending 缓冲推进、boundary 查找、
//    base64 / quoted-printable 边界保护等所有细节(含原始实现的边界行为)。
//  - 原日志宏在本库的 HTTPLogging 实现中为空操作, 这里以本地 no-op 辅助函数保留语义。
//

import Foundation

// MARK: - 本地日志辅助(对应原 HTTPLogging 宏, 本库实现为 no-op)

@inline(__always)
private func HTTPLogError(_ message: @autoclosure () -> String) { }
@inline(__always)
private func HTTPLogWarn(_ message: @autoclosure () -> String) { }
@inline(__always)
private func HTTPLogVerbose(_ message: @autoclosure () -> String) { }

// MARK: - protocol MultipartFormDataParserDelegate

@objc(MultipartFormDataParserDelegate)
public protocol MultipartFormDataParserDelegate: NSObjectProtocol {
    @objc optional func processContent(_ data: Data, withHeader header: MultipartMessageHeader)
    @objc optional func processEndOfPart(withHeader header: MultipartMessageHeader)
    @objc optional func processPreambleData(_ data: Data)
    @objc optional func processEpilogueData(_ data: Data)
    @objc optional func processStartOfPart(withHeader header: MultipartMessageHeader)
}

// MARK: - MultipartFormDataParser

@objc(MultipartFormDataParser)
public class MultipartFormDataParser: NSObject {

    private var pendingData: NSMutableData
    private var boundaryData: Data?
    private var currentHeader: MultipartMessageHeader?

    private var waitingForCRLF: Bool = false
    private var reachedEpilogue: Bool = false
    private var processedPreamble: Bool = false
    private var checkForContentEnd: Bool = false

    @objc public weak var delegate: MultipartFormDataParserDelegate?
    private var currentEncoding: Int = 0
    // 注意: String.Encoding 无法 @objc 暴露(ObjC 为 NSStringEncoding=UInt);
    // 本类型仅在同 module 内被使用, 因此该属性/构造器以 Swift 原生形式提供。
    public var formEncoding: String.Encoding

    public init?(boundary: String?, formEncoding: String.Encoding) {
        self.pendingData = NSMutableData()
        self.formEncoding = formEncoding
        super.init()

        guard let boundary = boundary else {
            HTTPLogWarn("MultipartFormDataParser: init with zero boundary")
            return nil
        }
        boundaryData = ("\r\n--" + boundary).data(using: .ascii)

        currentEncoding = contentTransferEncoding_binary
        currentHeader = nil

        reachedEpilogue = false
        processedPreamble = false
    }

    // MARK: - appendData

    @discardableResult
    @objc(appendData:)
    public func appendData(_ data: Data) -> Bool {
        // 没有 boundary 无法解析
        guard let boundaryData = boundaryData else {
            HTTPLogError("MultipartFormDataParser: Trying to parse multipart without specifying a valid boundary")
            assert(false)
            return false
        }

        var workingData = data

        if pendingData.length != 0 {
            pendingData.append(data)
            workingData = pendingData as Data
        }

        // 解析器把状态保存在 offset 变量里, 表示当前已接收 chunk 中未处理部分的偏移。
        // 返回前总是丢弃 offset 之前的数据, 只把未处理部分留给下一次调用。
        var offset = 0

        // 数据长度不超过 boundary 长度时不解析, 以免 boundary 被拆分到不同 chunk 时误判。
        let sizeToLeavePending = boundaryData.count

        if !reachedEpilogue && workingData.count <= sizeToLeavePending {
            // 数据还不足以开始解析, 存入 pending。
            if pendingData.length == 0 {
                pendingData.append(data)
            }
            if checkForContentEnd {
                if pendingData.length >= 2 {
                    let isDashDash: Bool = pendingData.bytes.withMemoryRebound(to: UInt8.self, capacity: pendingData.length) { p -> Bool in
                        return UnsafeRawPointer(p + offset).loadUnaligned(as: UInt16.self) == 0x2D2D
                    }
                    if isDashDash {
                        // 找到 multipart 结尾, 之后全是 epilogue。
                        HTTPLogVerbose("MultipartFormDataParser: End of multipart message")
                        waitingForCRLF = true
                        reachedEpilogue = true
                        offset += 2
                    } else {
                        checkForContentEnd = false
                        waitingForCRLF = true
                        return true
                    }
                } else {
                    return true
                }
            } else {
                return true
            }
        }

        // 在闭包内访问 workingData 的原始字节(对应原 ObjC 的 char* workingData.bytes)
        var result = true

        workingData.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
            let bytesBase = rawBuffer.bindMemory(to: UInt8.self).baseAddress!
            let workingLength = workingData.count

            while true {
                if checkForContentEnd {
                    // 抬起该标志以检查上一个 part 是否为最后一个。
                    if offset < workingLength - 1 {
                        let isDashDash = UnsafeRawPointer(bytesBase + offset).loadUnaligned(as: UInt16.self) == 0x2D2D
                        if isDashDash {
                            // 找到 multipart 结尾, 之后全是 epilogue。
                            HTTPLogVerbose("MultipartFormDataParser: End of multipart message")
                            checkForContentEnd = false
                            reachedEpilogue = true
                            // 仍要等待 boundary 之后、epilogue 之前的 CRLF。
                            waitingForCRLF = true
                            offset += 2
                        } else {
                            // 不是内容结尾, 需要等到分隔行结束才进入下一个 part。
                            waitingForCRLF = true
                            checkForContentEnd = false
                        }
                    } else {
                        // 数据不够以检查内容结尾。
                        // 把当前未处理数据(可能 1 字节)存入 pending, 下个 chunk 再检查。
                        if offset < workingLength {
                            self.pendingData.setData(Data(bytes: bytesBase + workingLength - 1, count: 1))
                        } else {
                            // 当前没有未处理数据, 等待更多 chunk。
                            self.pendingData.setData(Data())
                        }
                        result = true
                        return
                    }
                }

                if waitingForCRLF {
                    // 该标志在下方代码中抬起, 表示已读到 boundary, 但还没找到 boundary 行的结尾。
                    offset = self.offsetTillNewline(sinceOffset: offset, inBytes: bytesBase, length: workingLength)
                    if offset == -1 {
                        // 又没找到换行。
                        // 仍需保存未处理数据(可能是 1 字节 CR)。
                        // 注意: 原 ObjC 此处条件 `if( offset )` 中 offset 已为 -1(非 0), 故进入。
                        if (bytesBase + workingLength - 1).pointee == UInt8(ascii: "\r") {
                            self.pendingData.setData(Data(bytes: bytesBase + workingLength - 1, count: 1))
                        } else {
                            // 否则什么都不存。
                            self.pendingData.setData(Data())
                        }
                        result = true
                        return
                    }
                    waitingForCRLF = false
                }

                if !processedPreamble {
                    // 在真正内容开始前, 必须先找到第一个 boundary。
                    offset = self.processPreamble(bytes: bytesBase, length: workingLength)
                    // 等待更多数据以处理 preamble
                    if offset == -1 {
                        result = true
                        return
                    }
                    // continue 以跳过 boundary 之后的换行。
                    continue
                }

                if reachedEpilogue {
                    // 把所有 epilogue 数据交给 delegate。
                    if let delegate = self.delegate, delegate.responds(to: #selector(MultipartFormDataParserDelegate.processEpilogueData(_:))) {
                        let epilogueData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytesBase + offset),
                                                count: workingLength - offset,
                                                deallocator: .none)
                        delegate.processEpilogueData?(epilogueData)
                    }
                    result = true
                    return
                }

                if currentHeader == nil {
                    // currentHeader == nil 是状态标志, 表示正在等待头部。
                    // 每当一个 part 结束, currentHeader 被置 nil。

                    // 尝试在数据中查找 CRLFCRLF 字节, 它标志着头部结束。
                    // 头部不会太大, 这里不分块解析。
                    let headerEnd = self.findHeaderEnd(bytes: bytesBase, length: workingLength, fromOffset: offset)
                    if headerEnd == -1 {
                        // 还没收到完整头部。
                        if self.pendingData.length == 0 {
                            // 存储未处理数据, 等待后续 chunk。
                            data.withUnsafeBytes { (dataRaw: UnsafeRawBufferPointer) in
                                let dataBase = dataRaw.bindMemory(to: UInt8.self).baseAddress!
                                self.pendingData.append(dataBase + offset, length: data.count - offset)
                            }
                        } else {
                            if offset != 0 {
                                // 保存当前解析状态: 丢弃已处理数据, 仅保留未处理部分。
                                self.pendingData = NSMutableData(bytes: bytesBase + offset, length: workingLength - offset)
                            }
                        }
                        result = true
                        return
                    } else {
                        // 从这里开始交给头部解析器处理。
                        let headerData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytesBase + offset),
                                              count: headerEnd + 2 - offset,
                                              deallocator: .none)
                        self.currentHeader = MultipartMessageHeader(data: headerData, formEncoding: self.formEncoding)

                        // 注意: 本库的 MultipartMessageHeader 初始化不返回 nil,
                        // 但忠实保留原 ObjC 的 nil 判定分支语义。
                        if self.currentHeader == nil {
                            // 发现数据格式错误。
                            HTTPLogError("MultipartFormDataParser: wrong input format, coulnd't get a valid header")
                            result = false
                            return
                        }
                        if let delegate = self.delegate, delegate.responds(to: #selector(MultipartFormDataParserDelegate.processStartOfPart(withHeader:))) {
                            delegate.processStartOfPart?(withHeader: self.currentHeader!)
                        }

                        HTTPLogVerbose("MultipartFormDataParser: Retrieved part header.")
                    }
                    // 跳过整个头部以及紧随的两个 \r\n。
                    offset = headerEnd + 4
                }

                // 拿到头部后, 尝试在数据中找到 boundary。
                let contentEnd = self.findContentEnd(bytes: bytesBase, length: workingLength, fromOffset: offset)

                if contentEnd == -1 {
                    // 此情形下没找到 boundary, 数据属于当前 part。
                    // 保留 sizeToLeavePending 字节, 确保不把 boundary 片段算进已处理数据。
                    var sizeToPass = workingLength - offset - sizeToLeavePending

                    // 若解析 BASE64 或 Quoted-Printable 数据, 确保不破坏格式。
                    let leaveTrailing = self.numberOfBytesToLeavePending(data: data, length: sizeToPass, encoding: self.currentEncoding)
                    sizeToPass -= leaveTrailing

                    if sizeToPass <= 0 {
                        // 等待更多数据!
                        if offset != 0 {
                            self.pendingData.setData(Data(bytes: bytesBase + offset, count: workingLength - offset))
                        }
                        result = true
                        return
                    }
                    // 解码该 chunk 并交给 delegate(例如存到文件)。
                    let chunk = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytesBase + offset),
                                     count: workingLength - offset - sizeToLeavePending,
                                     deallocator: .none)
                    let decodedData = MultipartFormDataParser.decodedData(from: chunk, encoding: self.currentEncoding)

                    if let delegate = self.delegate, delegate.responds(to: #selector(MultipartFormDataParserDelegate.processContent(_:withHeader:))) {
                        HTTPLogVerbose("MultipartFormDataParser: Processed \(sizeToPass) bytes of body")
                        delegate.processContent?(decodedData, withHeader: self.currentHeader!)
                    }

                    // 保存未处理数据, 等待后续 chunk。
                    self.pendingData.setData(Data(bytes: bytesBase + workingLength - sizeToLeavePending, count: sizeToLeavePending))
                    result = true
                    return
                } else {
                    // 这里找到了 boundary。
                    // 让 delegate 处理它, 然后继续解析下一个 part。
                    if let delegate = self.delegate, delegate.responds(to: #selector(MultipartFormDataParserDelegate.processContent(_:withHeader:))) {
                        let content = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytesBase + offset),
                                           count: contentEnd - offset,
                                           deallocator: .none)
                        delegate.processContent?(content, withHeader: self.currentHeader!)
                    }

                    if let delegate = self.delegate, delegate.responds(to: #selector(MultipartFormDataParserDelegate.processEndOfPart(withHeader:))) {
                        delegate.processEndOfPart?(withHeader: self.currentHeader!)
                        HTTPLogVerbose("MultipartFormDataParser: End of body part")
                    }
                    self.currentHeader = nil

                    // 设置 offset 以继续处理剩余数据(如果有)。
                    offset = contentEnd + boundaryData.count
                    checkForContentEnd = true
                    // 抬起该标志, 告诉解析器跳过到 CRLF 为止的所有数据。
                }
            }
        }

        return result
    }

    // MARK: - private methods

    /// 自 offset 起寻找换行(\r\n)结束位置; 找不到返回 -1。
    private func offsetTillNewline(sinceOffset offsetIn: Int, inBytes bytes: UnsafePointer<UInt8>, length: Int) -> Int {
        var offset = offsetIn
        if offset >= length - 1 {
            return -1
        }

        while UnsafeRawPointer(bytes + offset).loadUnaligned(as: UInt16.self) != 0x0A0D {
            // boundary 之后寻找尾随的 \r\n。根据 rfc2046, boundary 行在 CRLF 前可有任意空白。
            #if DEBUG
            if !mcs_isspace_u8(bytes[offset]) {
                HTTPLogWarn("MultipartFormDataParser: Warning, non-whitespace character between boundary bytes and CRLF")
            }
            if !mcs_isspace_u8(bytes[offset + 1]) {
                HTTPLogWarn("MultipartFormDataParser: Warning, non-whitespace character between boundary bytes and CRLF")
            }
            #endif
            offset += 1
            if offset >= length {
                // 当前数据内没有换行
                return -1
            }
        }

        offset += 2
        return offset
    }

    /// 处理 preamble: 找到第一个(不带前导 CRLF 的)boundary。
    private func processPreamble(bytes dataBytes: UnsafePointer<UInt8>, length dataLengthIn: Int) -> Int {
        guard let boundaryData = boundaryData else { return -1 }
        var offset = 0

        // 第一个 boundary 前不会有 CRLF, 因此 boundary 字节从 +2 开始, 长度 -2。
        let boundaryLength = boundaryData.count - 2
        let dataLength = dataLengthIn

        let found: Bool = boundaryData.withUnsafeBytes { (bRaw: UnsafeRawBufferPointer) -> Bool in
            let boundaryBytes = bRaw.bindMemory(to: UInt8.self).baseAddress! + 2

            // 查找不带前导 CRLF 的 boundary。
            while offset < dataLength - boundaryLength + 1 {
                var i = 0
                while i < boundaryLength {
                    if boundaryBytes[i] != dataBytes[offset + i] {
                        break
                    }
                    i += 1
                }
                if i == boundaryLength {
                    return true
                }
                offset += 1
            }
            return false
        }
        _ = found

        if offset == dataLength {
            // 当前 chunk 内没找到 preamble 结尾。
            let sizeToProcess = dataLength - boundaryLength
            if sizeToProcess > 0 {
                if let delegate = self.delegate, delegate.responds(to: #selector(MultipartFormDataParserDelegate.processPreambleData(_:))) {
                    let preambleData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: dataBytes),
                                            count: dataLength - offset - boundaryLength,
                                            deallocator: .none)
                    delegate.processPreambleData?(preambleData)
                    HTTPLogVerbose("MultipartFormDataParser: processed preamble")
                }
                pendingData = NSMutableData(bytes: dataBytes + dataLength - boundaryLength, length: boundaryLength)
            }
            return -1
        } else {
            if offset != 0, let delegate = self.delegate, delegate.responds(to: #selector(MultipartFormDataParserDelegate.processPreambleData(_:))) {
                let preambleData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: dataBytes),
                                        count: offset,
                                        deallocator: .none)
                delegate.processPreambleData?(preambleData)
            }
            offset += boundaryLength
            // 告诉后续跳过 boundary 之后的 CRLF。
            processedPreamble = true
            waitingForCRLF = true
        }
        return offset
    }

    /// 自 offset 起寻找头部结束位置(CRLFCRLF), 找不到返回 -1。
    private func findHeaderEnd(bytes: UnsafePointer<UInt8>, length inputLength: Int, fromOffset offsetIn: Int) -> Int {
        var offset = offsetIn
        let separatorBytes: UInt16 = 0x0A0D

        while true {
            if inputLength < offset + 3 {
                // 等待更多数据
                return -1
            }
            let first = UnsafeRawPointer(bytes + offset).loadUnaligned(as: UInt16.self)
            let second = UnsafeRawPointer(bytes + offset + 2).loadUnaligned(as: UInt16.self)
            if first == separatorBytes && second == separatorBytes {
                return offset
            }
            offset += 1
        }
    }

    /// 自 offset 起寻找内容结束位置(完整 boundary), 找不到返回 -1。
    private func findContentEnd(bytes dataBytes: UnsafePointer<UInt8>, length dataLengthIn: Int, fromOffset offsetIn: Int) -> Int {
        guard let boundaryData = boundaryData else { return -1 }
        var offset = offsetIn
        let boundaryLength = boundaryData.count
        let dataLength = dataLengthIn

        return boundaryData.withUnsafeBytes { (bRaw: UnsafeRawBufferPointer) -> Int in
            let boundaryBytes = bRaw.bindMemory(to: UInt8.self).baseAddress!

            while offset < dataLength - boundaryLength + 1 {
                var i = 0
                while i < boundaryLength {
                    if boundaryBytes[i] != dataBytes[offset + i] {
                        break
                    }
                    i += 1
                }
                if i == boundaryLength {
                    return offset
                }
                offset += 1
            }
            return -1
        }
    }

    /// 计算 BASE64 / Quoted-Printable 数据需要留待下次的字节数, 以免破坏编码格式。
    /// 忠实复刻原 ObjC 实现(含其中原始的循环与掩码细节)。
    private func numberOfBytesToLeavePending(data: Data, length: Int, encoding: Int) -> Int {
        var sizeToLeavePending = 0

        if encoding == contentTransferEncoding_base64 {
            return data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> Int in
                let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress!
                // 忠实复刻原 ObjC: `for( i = length - 1; i > 0; i++ )`(注意原版为 i++)。
                var i = length - 1
                while i > 0 {
                    if UnsafeRawPointer(bytes + i).loadUnaligned(as: UInt16.self) == 0x0A0D {
                        break
                    }
                    i += 1
                }
                // 确保自上一行起传出的数据长度是 4 的倍数。
                // size to leave pending = length-i - (length-i) % 4; (原始掩码为 & ~0x11)
                sizeToLeavePending = (length - i) & ~0x11
                return sizeToLeavePending
            }
        }

        if encoding == contentTransferEncoding_quotedPrintable {
            // 无论如何不会少传 3 个字节。
            if length <= 2 {
                return length
            }
            // 检查末尾字节是否为编码符号起始。
            return data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> Int in
                let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress!
                let bytes = base + length - 2
                if bytes[0] == UInt8(ascii: "=") {
                    return 2
                }
                if bytes[1] == UInt8(ascii: "=") {
                    return 1
                }
                return 0
            }
        }
        return 0
    }

    // MARK: - decoding

    /// 根据编码解码数据。
    private static func decodedData(from data: Data, encoding: Int) -> Data {
        switch encoding {
        case contentTransferEncoding_base64:
            return (data as NSData).base64Decoded() as Data
        case contentTransferEncoding_quotedPrintable:
            return decodedDataFromQuotedPrintableData(data)
        default:
            return data
        }
    }

    /// 解码 Quoted-Printable 数据(http://tools.ietf.org/html/rfc2045#section-6.7)。
    /// 忠实复刻原 ObjC 字节级实现。
    private static func decodedDataFromQuotedPrintableData(_ data: Data) -> Data {
        let hex: [UInt8] = Array("0123456789ABCDEF".utf8)

        let result = NSMutableData(length: data.count) ?? NSMutableData()

        return data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> Data in
            var bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress!
            var count = 0
            var length = data.count

            while count < length {
                if bytes[count] == UInt8(ascii: "=") {
                    result.append(bytes, length: count)
                    bytes = bytes + count + 1
                    length -= count + 1
                    count = 0

                    if length < 3 {
                        HTTPLogWarn("MultipartFormDataParser: warning, trailing '=' in quoted printable data")
                    }
                    // 软换行
                    if bytes[0] == UInt8(ascii: "\r") {
                        bytes += 1
                        if bytes[1] == UInt8(ascii: "\n") {
                            bytes += 2
                        }
                        continue
                    }
                    var encodedByte: UInt8 = 0

                    for i in 0..<hex.count {
                        if hex[i] == bytes[0] {
                            encodedByte = encodedByte &+ UInt8(truncatingIfNeeded: i << 4)
                        }
                        if hex[i] == bytes[1] {
                            encodedByte = encodedByte &+ UInt8(truncatingIfNeeded: i)
                        }
                    }
                    var eb = encodedByte
                    result.append(&eb, length: 1)
                    bytes += 2
                }

                #if DEBUG
                if bytes[count] > 126 {
                    HTTPLogWarn("MultipartFormDataParser: Warning, character with code above 126 appears in quoted printable encoded data")
                }
                #endif

                count += 1
            }
            return result as Data
        }
    }
}

// MARK: - isspace(UInt8) 等价

/// 判断字节是否为空白, 与 C `isspace` 等价。
@inline(__always)
func mcs_isspace_u8(_ c: UInt8) -> Bool {
    switch c {
    case UInt8(ascii: " "), 0x09, 0x0A, 0x0B, 0x0C, 0x0D:
        return true
    default:
        return false
    }
}

