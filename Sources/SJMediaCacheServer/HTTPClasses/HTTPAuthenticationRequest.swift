//
//  HTTPAuthenticationRequest.swift
//  SJMediaCacheServer
//
//  由 KTVCocoaHTTPServer 的 HTTPAuthenticationRequest.{h,m} 转换而来, 行为严格等价。
//  解析 HTTP `Authorization` 头, 支持 Basic 与 Digest(RFC 2617) 两种认证方式。
//

import Foundation

final class HTTPAuthenticationRequest: NSObject {

    private let _isBasic: Bool
    private let _isDigest: Bool

    private let _base64Credentials: String?

    private let _username: String?
    private let _realm: String?
    private let _nonce: String?
    private let _uri: String?
    private let _qop: String?
    private let _nc: String?
    private let _cnonce: String?
    private let _response: String?

    init(request: HTTPMessage) {
        let authInfo = request.headerField("Authorization") ?? ""

        var isBasic = false
        if authInfo.count >= 6 {
            let prefix = String(authInfo.prefix(6))
            isBasic = prefix.caseInsensitiveCompare("Basic ") == .orderedSame
        }

        var isDigest = false
        if authInfo.count >= 7 {
            let prefix = String(authInfo.prefix(7))
            isDigest = prefix.caseInsensitiveCompare("Digest ") == .orderedSame
        }

        var base64Credentials: String? = nil
        if isBasic {
            // 去掉 "Basic " 前缀并修剪首尾空白。
            let temp = String(authInfo.dropFirst(6))
            base64Credentials = temp.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var username: String? = nil
        var realm: String? = nil
        var nonce: String? = nil
        var uri: String? = nil
        var qop: String? = nil
        var nc: String? = nil
        var cnonce: String? = nil
        var response: String? = nil

        if isDigest {
            username = HTTPAuthenticationRequest.quotedSubHeaderFieldValue("username", fromHeaderFieldValue: authInfo)
            realm    = HTTPAuthenticationRequest.quotedSubHeaderFieldValue("realm", fromHeaderFieldValue: authInfo)
            nonce    = HTTPAuthenticationRequest.quotedSubHeaderFieldValue("nonce", fromHeaderFieldValue: authInfo)
            uri      = HTTPAuthenticationRequest.quotedSubHeaderFieldValue("uri", fromHeaderFieldValue: authInfo)

            // RFC 2617 中 qop 应不带引号; Firefox 如此, 但 Safari 会带引号。
            // 因此先按非引号取值, 若其以引号开头, 再按引号取值。
            qop = HTTPAuthenticationRequest.nonquotedSubHeaderFieldValue("qop", fromHeaderFieldValue: authInfo)
            if let q = qop, let first = q.first, first == "\"" {
                qop = HTTPAuthenticationRequest.quotedSubHeaderFieldValue("qop", fromHeaderFieldValue: authInfo)
            }

            nc       = HTTPAuthenticationRequest.nonquotedSubHeaderFieldValue("nc", fromHeaderFieldValue: authInfo)
            cnonce   = HTTPAuthenticationRequest.quotedSubHeaderFieldValue("cnonce", fromHeaderFieldValue: authInfo)
            response = HTTPAuthenticationRequest.quotedSubHeaderFieldValue("response", fromHeaderFieldValue: authInfo)
        }

        _isBasic = isBasic
        _isDigest = isDigest
        _base64Credentials = base64Credentials
        _username = username
        _realm = realm
        _nonce = nonce
        _uri = uri
        _qop = qop
        _nc = nc
        _cnonce = cnonce
        _response = response

        super.init()
    }

    // MARK: - Accessors

    func isBasic() -> Bool { _isBasic }
    func isDigest() -> Bool { _isDigest }

    func base64Credentials() -> String? { _base64Credentials }

    func username() -> String? { _username }
    func realm() -> String? { _realm }
    func nonce() -> String? { _nonce }
    func uri() -> String? { _uri }
    func qop() -> String? { _qop }
    func nc() -> String? { _nc }
    func cnonce() -> String? { _cnonce }
    func response() -> String? { _response }

    // MARK: - Private API

    /// 从 header 值中取出带引号的子字段值。
    /// 例如 `Digest username="Mufasa", ...` 中 username 的值为 `Mufasa`。
    private static func quotedSubHeaderFieldValue(_ param: String, fromHeaderFieldValue header: String) -> String? {
        let ns = header as NSString
        let startRange = ns.range(of: "\(param)=\"")
        if startRange.location == NSNotFound { return nil }

        let postStartLocation = startRange.location + startRange.length
        let postStartLength = ns.length - postStartLocation
        let postStartRange = NSRange(location: postStartLocation, length: postStartLength)

        let endRange = ns.range(of: "\"", options: [], range: postStartRange)
        if endRange.location == NSNotFound { return nil }

        let subHeaderRange = NSRange(location: postStartLocation, length: endRange.location - postStartLocation)
        return ns.substring(with: subHeaderRange)
    }

    /// 从 header 值中取出不带引号的子字段值。
    /// 例如 `Digest ..., qop=auth, ...` 中 qop 的值为 `auth`。
    private static func nonquotedSubHeaderFieldValue(_ param: String, fromHeaderFieldValue header: String) -> String? {
        let ns = header as NSString
        let startRange = ns.range(of: "\(param)=")
        if startRange.location == NSNotFound { return nil }

        let postStartLocation = startRange.location + startRange.length
        let postStartLength = ns.length - postStartLocation
        let postStartRange = NSRange(location: postStartLocation, length: postStartLength)

        let endRange = ns.range(of: ",", options: [], range: postStartRange)
        if endRange.location == NSNotFound {
            // 末尾没有逗号: 仅当其后无空格时, 取剩余全部。
            let endRange2 = ns.range(of: " ", options: [], range: postStartRange)
            if endRange2.location != NSNotFound {
                return nil
            } else {
                return ns.substring(with: postStartRange)
            }
        } else {
            let subHeaderRange = NSRange(location: postStartLocation, length: endRange.location - postStartLocation)
            return ns.substring(with: subHeaderRange)
        }
    }
}
