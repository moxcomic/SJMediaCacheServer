//
//  WebSocket.swift  (极简占位 / minimal stub)
//
//  SJMediaCacheServer 的本地 HTTP 代理服务器只用于边播边缓存的 HTTP(Range) 转发,
//  不提供 WebSocket 服务。原 KTVCocoaHTTPServer 携带的 WebSocket.{h,m}(完整 RFC6455 实现)
//  在本库无任何实际用途, 故不移植, 仅以此占位满足 HTTPServer / HTTPConnection 中对
//  WebSocket 的类型/方法引用, 保证编译。isWebSocketRequest 恒返回 false ⇒ 永不进入 WS 分支,
//  行为与"不支持 WebSocket"一致。
//

import Foundation

/// 对应原 ObjC 常量 WebSocketDidDieNotification。
let WebSocketDidDieNotification = "WebSocketDidDieNotification"

final class WebSocket: NSObject, @unchecked Sendable {
    /// 本代理不识别任何 WebSocket 升级请求。
    static func isWebSocketRequest(_ request: HTTPMessage) -> Bool { return false }

    func start() { /* no-op: 不支持 WebSocket */ }

    func stop() { /* no-op: 不支持 WebSocket */ }
}
