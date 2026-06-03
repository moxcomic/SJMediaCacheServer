//
//  DDData.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer - Categories/DDData
//  由 Objective-C 版 DDData.h / DDData.m 等价转换而来。
//
//  说明:
//  - 原 ObjC 为 `NSData (DDData)` 分类, 提供 md5/sha1 摘要、十六进制字符串、Base64 编解码。
//  - 这里保留对 NSData 的扩展以保证同 module 内调用点(HTTPConnection / WebSocket)
//    的方法名与选择器与原 ObjC 完全一致(md5Digest / sha1Digest / hexStringValue /
//    base64Encoded / base64Decoded)。
//  - Base64 编解码忠实复刻原始手写算法逻辑(逐字节状态机), 不替换为系统实现, 以保证行为严格等价。
//

import Foundation
import CommonCrypto

// MARK: - NSData (DDData)

extension NSData {

    /// Base64 编码表(与原 ObjC `encodingTable` 完全一致)
    private static let dd_encodingTable: [CChar] = [
        0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F, 0x50, // A-P
        0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, // Q-Z a-f
        0x67, 0x68, 0x69, 0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x6F, 0x70, 0x71, 0x72, 0x73, 0x74, 0x75, 0x76, // g-v
        0x77, 0x78, 0x79, 0x7A, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x2B, 0x2F  // w-z 0-9 + /
    ]

    /// MD5 摘要
    @objc(md5Digest)
    func md5Digest() -> NSData {
        var result = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        CC_MD5(self.bytes, CC_LONG(self.length), &result)
        return NSData(bytes: result, length: Int(CC_MD5_DIGEST_LENGTH))
    }

    /// SHA1 摘要
    @objc(sha1Digest)
    func sha1Digest() -> NSData {
        var result = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        CC_SHA1(self.bytes, CC_LONG(self.length), &result)
        return NSData(bytes: result, length: Int(CC_SHA1_DIGEST_LENGTH))
    }

    /// 十六进制字符串
    @objc(hexStringValue)
    func hexStringValue() -> String {
        let dataBuffer = self.bytes.assumingMemoryBound(to: UInt8.self)
        var stringBuffer = ""
        stringBuffer.reserveCapacity(self.length * 2)
        for i in 0..<self.length {
            stringBuffer += String(format: "%02x", UInt32(dataBuffer[i]))
        }
        return stringBuffer
    }

    /// Base64 编码(忠实复刻原 ObjC 手写算法)
    @objc(base64Encoded)
    func base64Encoded() -> String {
        let bytes = self.bytes.assumingMemoryBound(to: UInt8.self)
        var result = ""
        result.reserveCapacity(self.length)
        var ixtext = 0
        let lentext = self.length
        var inbuf = [UInt8](repeating: 0, count: 3)
        var outbuf = [UInt8](repeating: 0, count: 4)

        while true {
            let ctremaining = lentext - ixtext
            if ctremaining <= 0 { break }

            for i in 0..<3 {
                let ix = ixtext + i
                if ix < lentext { inbuf[i] = bytes[ix] }
                else { inbuf[i] = 0 }
            }

            outbuf[0] = (inbuf[0] & 0xFC) >> 2
            outbuf[1] = ((inbuf[0] & 0x03) << 4) | ((inbuf[1] & 0xF0) >> 4)
            outbuf[2] = ((inbuf[1] & 0x0F) << 2) | ((inbuf[2] & 0xC0) >> 6)
            outbuf[3] = inbuf[2] & 0x3F
            var ctcopy = 4

            switch ctremaining {
            case 1: ctcopy = 2
            case 2: ctcopy = 3
            default: break
            }

            var i = 0
            while i < ctcopy {
                let c = NSData.dd_encodingTable[Int(outbuf[i])]
                result += String(format: "%c", Int32(c))
                i += 1
            }

            i = ctcopy
            while i < 4 {
                result += "="
                i += 1
            }

            ixtext += 3
        }

        return result
    }

    /// Base64 解码(忠实复刻原 ObjC 手写算法)
    @objc(base64Decoded)
    func base64Decoded() -> NSData {
        let bytes = self.bytes.assumingMemoryBound(to: UInt8.self)
        let result = NSMutableData(capacity: self.length) ?? NSMutableData()

        var ixtext = 0
        let lentext = self.length
        var ch: UInt8 = 0
        var inbuf: [UInt8] = [0, 0, 0, 0]
        var outbuf: [UInt8] = [0, 0, 0]
        var ixinbuf = 0
        var flignore = false
        var flendtext = false

        while true {
            if ixtext >= lentext { break }
            ch = bytes[ixtext]
            ixtext += 1
            flignore = false

            if ch >= UInt8(ascii: "A") && ch <= UInt8(ascii: "Z") {
                ch = ch &- UInt8(ascii: "A")
            } else if ch >= UInt8(ascii: "a") && ch <= UInt8(ascii: "z") {
                ch = ch &- UInt8(ascii: "a") &+ 26
            } else if ch >= UInt8(ascii: "0") && ch <= UInt8(ascii: "9") {
                ch = ch &- UInt8(ascii: "0") &+ 52
            } else if ch == UInt8(ascii: "+") {
                ch = 62
            } else if ch == UInt8(ascii: "=") {
                flendtext = true
            } else if ch == UInt8(ascii: "/") {
                ch = 63
            } else {
                flignore = true
            }

            if !flignore {
                var ctcharsinbuf = 3
                var flbreak = false

                if flendtext {
                    if ixinbuf == 0 { break }
                    if ixinbuf == 1 || ixinbuf == 2 { ctcharsinbuf = 1 }
                    else { ctcharsinbuf = 2 }
                    ixinbuf = 3
                    flbreak = true
                }

                inbuf[ixinbuf] = ch
                ixinbuf += 1

                if ixinbuf == 4 {
                    ixinbuf = 0
                    outbuf[0] = (inbuf[0] << 2) | ((inbuf[1] & 0x30) >> 4)
                    outbuf[1] = ((inbuf[1] & 0x0F) << 4) | ((inbuf[2] & 0x3C) >> 2)
                    outbuf[2] = ((inbuf[2] & 0x03) << 6) | (inbuf[3] & 0x3F)

                    var i = 0
                    while i < ctcharsinbuf {
                        var b = outbuf[i]
                        result.append(&b, length: 1)
                        i += 1
                    }
                }

                if flbreak { break }
            }
        }

        return NSData(data: result as Data)
    }
}

// MARK: - Data 便捷桥接

extension Data {
    /// MD5 摘要
    func md5Digest() -> Data {
        (self as NSData).md5Digest() as Data
    }
    /// SHA1 摘要
    func sha1Digest() -> Data {
        (self as NSData).sha1Digest() as Data
    }
    /// 十六进制字符串
    func hexStringValue() -> String {
        (self as NSData).hexStringValue()
    }
    /// Base64 编码
    func base64Encoded() -> String {
        (self as NSData).base64Encoded()
    }
    /// Base64 解码
    func base64Decoded() -> Data {
        (self as NSData).base64Decoded() as Data
    }
}

