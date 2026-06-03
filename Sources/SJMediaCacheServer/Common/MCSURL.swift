//
//  MCSURL.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/2.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  说明: 由原 MCSURL.h / MCSURL.m 转换而来。
//  代理 URL 与原始 URL 互转。HLS m3u8 内的相对 URL 同样需要改写为代理 URL。
//
//  并发: serverURL / resolveAssetIdentifier 在原始实现中即由外部在初始化阶段配置,
//  这里保持单例语义。回调闭包标注 @Sendable 以满足 Swift 6 并发要求。
//

import Foundation
import CommonCrypto

private let mcsproxy = "mcsproxy"

// 计算字符串的 MD5(小写十六进制), 与原始实现完全一致。
private func MCSMD5(_ str: String) -> String {
    let data = str.data(using: .utf8) ?? Data()
    var result = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        _ = CC_MD5(bytes.baseAddress, CC_LONG(data.count), &result)
    }
    return String(format:
        "%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x",
        result[0], result[1], result[2], result[3],
        result[4], result[5], result[6], result[7],
        result[8], result[9], result[10], result[11],
        result[12], result[13], result[14], result[15])
}

// MARK: - String / URL 文件名(fname)扩展

extension String {
    /// 对应原 NSString (MCSFileManagerExtended) -mcs_fname
    var mcs_fname: String {
        return MCSMD5(self)
    }
}

extension URL {
    /// 对应原 NSURL (MCSFileManagerExtended) -mcs_fname
    var mcs_fname: String {
        return self.absoluteString.mcs_fname
    }
}

// MARK: - MCSURL

@objc(MCSURL)
public class MCSURL: NSObject, @unchecked Sendable {

    // 单例只创建一次, serverURL / resolveAssetIdentifier 由外部在初始化期配置, 故 @unchecked Sendable。
    public static let shared = MCSURL()

    /// 代理服务器地址。
    @objc public var serverURL: URL?

    /// 自定义资源标识解析闭包。
    public var resolveAssetIdentifier: (@Sendable (_ URL: URL) -> String?)?

    private override init() {
        super.init()
    }

    public var proxyPath: String {
        return mcsproxy
    }

    /// 原始 URL -> 代理 URL。
    @objc(proxyURLWithURL:)
    public func proxyURL(with URL: URL) -> URL {
        assert(serverURL != nil, "The serverURL can't be nil!")
        guard let serverURL = serverURL else { return URL }

        if URL.host == serverURL.host {
            return URL
        }

        var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)
        components?.path = URL.path
        let url = encodeUrl(URL.absoluteString)
        components?.query = "url=\(url)"
        return components?.url ?? URL
    }

    /// 代理 URL -> 原始 URL。
    @objc(URLWithProxyURL:)
    public func url(withProxyURL proxyURL: URL) -> URL {
        let components = URLComponents(url: proxyURL, resolvingAgainstBaseURL: false)
        if let queryItems = components?.queryItems {
            for query in queryItems {
                if query.name == "url" {
                    let url = decodeUrl(query.value ?? "")
                    return Foundation.URL(string: url) ?? proxyURL
                }
            }
        }
        return proxyURL
    }

    /// 此处的 URL 参数可能为代理 URL 也可能为原始 URL。
    @objc(assetNameForURL:)
    public func assetName(for URL: URL) -> String {
        assert(serverURL != nil, "The serverURL can't be nil!")
        assert(URL.host != nil)

        var URL = URL
        var url = URL.absoluteString

        // 判断是否为代理 URL
        if URL.host == serverURL?.host {
            // 包含 mcsproxy 为 HLS 内部资源的请求, 此处返回 path 后面资源的名字
            if url.contains(mcsproxy) {
                // format: mcsproxy/asset/name.extension?url=base64EncodedUrl
                return ((URL.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            } else {
                // 不包含 mcsproxy 时, 将代理 URL 转换为原始的 URL
                URL = self.url(withProxyURL: URL)
                url = URL.absoluteString
            }
        }

        let str = resolveAssetIdentifier != nil ? resolveAssetIdentifier!(URL) : url
        assert(str != nil)
        return MCSMD5(str ?? url)
    }

    @objc(assetTypeForURL:)
    public func assetType(for URL: URL) -> MCSAssetType {
        let path = URL.path
        return (path.contains(HLS_SUFFIX_INDEX) ||
                path.contains(HLS_SUFFIX_TS) ||
                path.contains(HLS_SUFFIX_AES_KEY)) ? .HLS : .FILE
    }

    // 返回值 MCSDataType 为 OptionSet(Swift 原生类型), 无法表达为 Objective-C, 故不加 @objc。
    public func dataType(forProxyURL proxyURL: URL) -> MCSDataType {
        let last = proxyURL.lastPathComponent
        if last.contains(HLS_SUFFIX_INDEX) {
            return .HLSPlaylist
        }
        if last.contains(HLS_SUFFIX_AES_KEY) {
            return .HLSAESKey
        }
        if last.contains(HLS_SUFFIX_TS) {
            return .HLSTs
        }
        return .FILE
    }

    @objc(nameWithUrl:suffix:)
    public func name(withUrl url: String, suffix: String) -> String {
        var filename = url.mcs_fname
        // 添加扩展名
        if !filename.hasSuffix(suffix) {
            filename = filename + suffix
        }
        return filename
    }

    @objc(proxyURLWithRelativePath:inAsset:)
    public func proxyURL(withRelativePath path: String, inAsset assetName: String) -> URL {
        // format: mcsproxy/asset/path
        guard let serverURL = serverURL else {
            fatalError("The serverURL can't be nil!")
        }
        return serverURL.appendingPathComponent("\(mcsproxy)/\(assetName)/\(path)")
    }

    fileprivate func encodeUrl(_ url: String) -> String {
        return (url.data(using: .utf8) ?? Data()).base64EncodedString(options: [])
    }

    fileprivate func decodeUrl(_ url: String) -> String {
        guard let data = Data(base64Encoded: url, options: []) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    fileprivate func encodedURLQueryItem(withUrl url: String) -> URLQueryItem {
        return URLQueryItem(name: "url", value: encodeUrl(url))
    }
}

// MARK: - MCSURL (HLS)

extension MCSURL {
    // format: mcsproxy/asset/name.extension?url=base64EncodedUrl
    @objc(HLS_proxyURIWithURL:suffix:inAsset:)
    public func HLS_proxyURI(withURL url: String, suffix: String, inAsset asset: String) -> String {
        let fname = name(withUrl: url, suffix: suffix)
        let query = encodedURLQueryItem(withUrl: url)
        let URI = "\(mcsproxy)/\(asset)/\(fname)?\(query.name)=\(query.value ?? "")"
        return URI
    }

    @objc(HLS_URLWithProxyURI:)
    public func HLS_url(withProxyURI proxyURI: String) -> URL {
        let proxy = URL(string: proxyURI) ?? URL(fileURLWithPath: proxyURI)
        return url(withProxyURL: proxy)
    }

    @objc(HLS_proxyURLWithProxyURI:)
    public func HLS_proxyURL(withProxyURI uri: String) -> URL {
        assert(serverURL != nil, "The serverURL can't be nil!")
        guard let serverURL = serverURL else {
            fatalError("The serverURL can't be nil!")
        }
        return serverURL.mcs_URLByAppendingPathComponent(uri)
    }
}

// MARK: - NSURL (MCSExtended)

extension URL {
    // URL 为 Swift 结构体, 其扩展成员不能标注 @objc。
    public func mcs_URLByAppendingPathComponent(_ pathComponent: String) -> URL {
        if pathComponent == "/" {
            return self
        }
        var url = self.absoluteString
        while url.hasSuffix("/") { url = String(url.dropLast()) }
        var path = pathComponent
        while path.hasPrefix("/") { path = String(path.dropFirst()) }
        return URL(string: "\(url)/\(path)") ?? self
    }

    // URL 为 Swift 结构体, 其扩展成员不能标注 @objc。
    public func mcs_URLByDeletingLastPathComponentAndQuery() -> URL {
        let query = self.query
        if let query = query, !query.isEmpty {
            let absoluteString = self.absoluteString
            // 去掉 "?query" 部分 (减去 query 长度再减去 '?')
            let endIndex = absoluteString.count - query.count - 1
            let url = String(absoluteString.prefix(endIndex))
            return (URL(string: url) ?? self).deletingLastPathComponent()
        }
        return self.deletingLastPathComponent()
    }
}
