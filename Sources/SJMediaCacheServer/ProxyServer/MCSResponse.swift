//
//  MCSResponse.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/11/18.
//
//  HTTP 响应包装: 持有总长度/有效范围/内容类型, 供代理任务向 HTTP 连接回报响应信息。
//

import Foundation

/// MCSResponse 协议的具体实现。
///
/// 注意: 协议 `MCSResponse` 因与本类同名, 在 Common 块中以 `MCSResponse_Protocol`
/// (保留 @objc(MCSResponse) 原名) 暴露; 本类保持原类名 `MCSResponse`。
public class MCSResponse: NSObject, MCSResponse_Protocol {
    
    /// 资源总长度。
    public let totalLength: UInt
    /// 206 请求时 length 不为 0。
    public let range: NSRange
    private let _contentType: String?
    
    /// default is "application/octet-stream"
    public var contentType: String {
        return _contentType ?? "application/octet-stream"
    }
    
    public convenience init(totalLength: UInt) {
        self.init(totalLength: totalLength, range: NSRange(location: 0, length: Int(totalLength)))
    }
    
    public convenience init(totalLength: UInt, contentType: String?) {
        self.init(totalLength: totalLength, range: NSRange(location: 0, length: Int(totalLength)), contentType: contentType)
    }
    
    public convenience init(totalLength: UInt, range: NSRange) {
        self.init(totalLength: totalLength, range: range, contentType: nil)
    }
    
    public init(totalLength: UInt, range: NSRange, contentType: String?) {
        self.totalLength = totalLength
        self.range = range
        self._contentType = contentType ?? "application/octet-stream"
        super.init()
    }
    
    public override var description: String {
        return "\(type(of: self)):<\(Unmanaged.passUnretained(self).toOpaque())> { totalLength: \(totalLength), range: \(NSStringFromRange(range)), contentType: \(_contentType ?? "nil") };\n"
    }
}

