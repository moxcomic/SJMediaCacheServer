//
//  HTTPDynamicFileResponse.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer — Responses
//  由 ObjC 版 HTTPDynamicFileResponse.h/.m 转写为 Swift。
//
//  本类用于辅助动态内容: 在读取文件数据的同时, 即时将形如 %%KEY%% 的占位符替换为字典中的值。
//  例如以 separator = "%%", replacementDictionary = { "ComputerName":"Black MacBook" } 构造,
//  即可把文件里的 %%ComputerName%% 替换为对应值。
//  本类异步, 使用自有 GCD 队列做文件 IO; 由于内容长度不可预知, 采用 chunked 传输。
//
//  replacementDictionary 的 key 必须是 NSString; value 可以是 NSString,
//  或任何在 description 时返回期望文本的对象。
//

import Foundation

/// 动态文件响应。继承自异步文件响应, 在 processReadBuffer 中对读出的缓冲区做占位符替换。
@objc(HTTPDynamicFileResponse)
public final class HTTPDynamicFileResponse: HTTPAsyncFileResponse {

    private let separator: Data
    private let replacementDict: [AnyHashable: Any]

    // MARK: - Init

    @objc(initWithFilePath:forConnection:separator:replacementDictionary:)
    init?(filePath fpath: String,
                 forConnection parent: HTTPConnection,
                 separator separatorStr: String,
                 replacementDictionary dict: [AnyHashable: Any]) {
        self.separator = separatorStr.data(using: .utf8) ?? Data()
        self.replacementDict = dict
        super.init(filePath: fpath, forConnection: parent)
    }

    // MARK: - HTTPResponse overrides

    public func isChunked() -> Bool {
        return true
    }

    public override func contentLength() -> UInt64 {
        // 使用 chunked 响应时本方法不应被调用, 这里重写仅为安全起见。
        return 0
    }

    public override func setOffset(_ offset: UInt64) {
        // 使用 chunked 响应时本方法不应被调用, 这里重写仅为安全起见。
    }

    public override func isDone() -> Bool {
        return (readOffset == fileLength) && (readBufferOffset == 0)
    }

    // MARK: - Read buffer processing (占位符替换)

    override func processReadBuffer() {
        // 此时 readBuffer 中有 readBufferOffset 字节可用, 本方法负责更新 readBufferOffset。
        guard let readBuffer = readBuffer else {
            // 无缓冲区, 无可替换内容; 直接交付空数据。
            data = Data()
            readBufferOffset = 0
            connection?.responseHasAvailableData(self)
            return
        }

        var bufLen = readBufferOffset
        let sepLen = separator.count

        // 从缓冲区起始处查找分隔符, 直到剩余空间不足以容纳一个分隔符为止。
        var offset = 0
        var stopOffset = (bufLen > sepLen) ? (bufLen - sepLen + 1) : 0

        // 替换需要找到起始与结束两个分隔符。例如 %%USER_NAME%%, 其中 "%%" 为分隔符。
        var found1 = false
        var found2 = false
        var s1 = 0
        var s2 = 0

        // 当前用于替换处理的可变缓冲区指针(可能因 reallocf 变化)。
        var workingBuffer = readBuffer

        // 将 separator 拷入连续内存以便 memcmp。
        separator.withUnsafeBytes { (sepRawBuffer: UnsafeRawBufferPointer) in
            let sep = sepRawBuffer.baseAddress!

            while offset < stopOffset {
                let subBuffer = workingBuffer.advanced(by: offset)

                if memcmp(subBuffer, sep, sepLen) == 0 {
                    if !found1 {
                        // 找到第一个分隔符
                        found1 = true
                        s1 = offset
                        offset += sepLen
                    } else {
                        // 找到第二个分隔符
                        found2 = true
                        s2 = offset
                        offset += sepLen
                    }

                    if found1 && found2 {
                        // 找到了一对分隔符, 提取两者之间的字符串。
                        let fullRange = NSRange(location: s1, length: (s2 - s1 + sepLen))
                        let strRange = NSRange(location: s1 + sepLen, length: (s2 - s1 - sepLen))

                        // 出于性能考虑直接在缓冲区上操作, 避免拷贝。
                        let strBuf = workingBuffer.advanced(by: strRange.location)
                        let strLen = strRange.length

                        if let key = String(bytes: UnsafeRawBufferPointer(start: strBuf, count: strLen), encoding: .utf8) {
                            // 该 key 是否有对应替换值?
                            if let value = self.replacementDict[key] {
                                // 找到替换值, 在缓冲区中执行替换。
                                let valueString = String(describing: value)
                                let v = valueString.data(using: .utf8) ?? Data()
                                let vLength = v.count

                                v.withUnsafeBytes { (vRawBuffer: UnsafeRawBufferPointer) in
                                    let vBytes = vRawBuffer.baseAddress

                                    if fullRange.length == vLength {
                                        // 替换内容与被替换内容大小完全相同
                                        if let vBytes = vBytes {
                                            memcpy(workingBuffer.advanced(by: fullRange.location), vBytes, vLength)
                                        }
                                    } else { // fullRange.length != vLength
                                        let diff = vLength - fullRange.length

                                        if diff > 0 {
                                            // 替换内容比被替换内容大, 确保缓冲区有足够空间。
                                            if diff > (self.readBufferSize - bufLen) {
                                                let inc = max(diff, 256)
                                                self.readBufferSize += inc
                                                self.readBuffer = reallocf(self.readBuffer, self.readBufferSize)
                                                workingBuffer = self.readBuffer!
                                            }
                                        }

                                        // 移动替换位置之后的数据。
                                        // 替换更小 -> 向缓冲区起始方向收缩;
                                        // 替换更大 -> 向缓冲区末尾方向扩张。
                                        // memmove 允许重叠区域的非破坏性拷贝。
                                        let src = workingBuffer.advanced(by: fullRange.location + fullRange.length)
                                        let dst = workingBuffer.advanced(by: fullRange.location + vLength)
                                        let remaining = bufLen - (fullRange.location + fullRange.length)
                                        memmove(dst, src, remaining)

                                        // 把替换内容拷到目标位置。
                                        if let vBytes = vBytes {
                                            memcpy(workingBuffer.advanced(by: fullRange.location), vBytes, vLength)
                                        }

                                        // 更新各项索引。
                                        bufLen += diff
                                        offset += diff
                                        stopOffset += diff
                                    }
                                }
                            }
                        }

                        found1 = false
                        found2 = false
                    }
                } else {
                    offset += 1
                }
            }
        }

        // 已遍历完缓冲区并尽可能完成替换, 现在更新可用数据量。
        if readOffset == fileLength {
            // 整个文件已读完, 不会再有替换。
            data = Data(bytes: workingBuffer, count: bufLen)
            readBufferOffset = 0
        } else {
            // 需要考虑两种情况。以文件 "My name is %%USER_NAME%%" 为例:
            //
            // 情况 1: 第一块数据是 "My name is %%", 找到了第一个分隔符但没找到第二个,
            //         此时只能返回第一个分隔符之前的数据。
            // 情况 2: 第一块数据是 "My name is %", 没找到分隔符, 但缓冲区里可能含半个分隔符。
            let available: Int
            if found1 {
                // 情况 1
                available = s1
            } else {
                // 情况 2
                available = stopOffset
            }

            // 拷贝可用数据。
            data = Data(bytes: workingBuffer, count: available)

            // 从缓冲区中移除已拷贝的数据: 将剩余数据向缓冲区起始处移动。
            let remaining = bufLen - available
            memmove(workingBuffer, workingBuffer.advanced(by: available), remaining)
            readBufferOffset = remaining
        }

        connection?.responseHasAvailableData(self)
    }
}

