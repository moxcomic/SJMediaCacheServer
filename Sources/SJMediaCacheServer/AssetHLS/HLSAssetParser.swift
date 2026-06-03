//
//  HLSAssetParser.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/9.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  Swift 6.3 转换: HLS(m3u8) 播放列表解析器 (原 HLSAssetParser.h/.m)。
//  职责:
//    1. 下载 m3u8, 将其中的 TS/AESKey/子播放列表 URI 改写为代理 URI 并落盘;
//    2. 仅保留第一个 #EXT-X-STREAM-INF 变体流;
//    3. 解析出 URIItems / TS 列表供上层使用。
//
//  https://tools.ietf.org/html/rfc8216
//

import Foundation

// MARK: - 常量(与 ObjC 宏一致)

private let HLS_PREFIX_TAG               = "#"
private let HLS_SUFFIX_CONTINUE          = "\\"

private let HLS_PREFIX_FILE_FIRST_LINE   = "#EXTM3U"
private let HLS_PREFIX_TS_DURATION       = "#EXTINF:"
private let HLS_PREFIX_TS_BYTERANGE      = "#EXT-X-BYTERANGE:"
private let HLS_PREFIX_AESKEY            = "#EXT-X-KEY:METHOD=AES-128"
private let HLS_PREFIX_MEDIA            = "#EXT-X-MEDIA:"
private let HLS_PREFIX_VARIANT_STREAM    = "#EXT-X-STREAM-INF:"
private let HLS_PREFIX_I_FRAME_STREAM    = "#EXT-X-I-FRAME-STREAM-INF:"

// #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="English stereo",LANGUAGE="en",AUTOSELECT=YES,URI="audio.m3u8"
private let HLS_MEDIA_TYPE_AUDIO           = "AUDIO"
private let HLS_MEDIA_TYPE_VIDEO           = "VIDEO"
private let HLS_MEDIA_TYPE_SUBTITLES       = "SUBTITLES"
private let HLS_MEDIA_TYPE_CLOSED_CAPTIONS = "CLOSED-CAPTIONS"

private let HLS_REGEX_MEDIA_URI            = "#EXT-X-MEDIA:.+URI=\"(.*)\"[^\\s]*"
private let HLS_INDEX_MEDIA_URI            = 1
private let HLS_REGEX_MEDIA_TYPE_AND_GROUP_ID = "TYPE=([^,]+)|GROUP-ID=\\\"([^\\\"]+)\\\""
private let HLS_INDEX_MEDIA_TYPE           = 1
private let HLS_INDEX_MEDIA_GROUP_ID       = 2

// #EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=3359000,RESOLUTION=608x1080,CODECS="avc1.4d001f,mp4a.40.5",AUDIO="...",SUBTITLES="...",VIDEO="..."
// video.m3u8
private let HLS_REGEX_VARIANT_STREAM       = "#EXT-X-STREAM-INF.+\\s(.+)\\s"
private let HLS_INDEX_VARIANT_STREAM       = 1
private let HLS_REGEX_RENDITIONS           = "AUDIO=\"([^\"]+)\"|VIDEO=\"([^\"]+)\"|SUBTITLES=\"([^\"]+)\"|CLOSED-CAPTIONS=\"([^\"]+)\""
private let HLS_INDEX_RENDITIONS_AUDIO     = 1
private let HLS_INDEX_RENDITIONS_VIDEO     = 2
private let HLS_INDEX_RENDITIONS_SUBTITLES = 3
private let HLS_INDEX_RENDITIONS_CLOSED_CAPTIONS = 4

// #EXT-X-I-FRAME-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=42029000,CODECS="avc1.4d001f",URI="iframe.m3u8"
private let HLS_REGEX_I_FRAME_STREAM       = "#EXT-X-I-FRAME-STREAM-INF:.+URI=\"(.*)\"[^\\s]*"
private let HLS_INDEX_I_FRAME_STREAM       = 1

// #EXT-X-KEY:METHOD=AES-128,URI="...",IV=...
private let HLS_REGEX_AESKEY               = "#EXT-X-KEY:METHOD=AES-128,URI=\"(.*)\""
private let HLS_INDEX_AESKEY_URI           = 1

// #EXTINF:10,
// #EXT-X-BYTERANGE:1007868@0
// 000000.ts
// #EXT-X-BYTERANGE:1234567
private let HLS_REGEX_TS_BYTERANGE_START   = "#EXT-X-BYTERANGE:.+@(.+)"
private let HLS_REGEX_TS_BYTERANGE_LENGTH  = "#EXT-X-BYTERANGE:([^@]+)"
private let HLS_INDEX_TS_BYTERANGE_START   = 1
private let HLS_INDEX_TS_BYTERANGE_LENGTH  = 1

// MARK: - HLSAssetParserDelegate

// 原 ObjC: @protocol HLSAssetParserDelegate <NSObject>
// 不与任何类同名, 保留原名。
@objc(HLSAssetParserDelegate)
public protocol HLSAssetParserDelegate: AnyObject {
    @objc(parserParseDidFinish:)
    func parserParseDidFinish(_ parser: HLSAssetParser)
    @objc(parser:anErrorOccurred:)
    func parser(_ parser: HLSAssetParser, anErrorOccurred error: Error)
}

// MARK: - HLSURIItem 协议

// 原 ObjC: @protocol HLSURIItem <NSObject>
// type 属性的类型为 MCSDataType(OptionSet), 无法表达为 Objective-C, 故本协议为
// Swift 原生协议(不暴露 @objc); 实现类命名为 HLSURIItemImpl 以避免 Swift 名冲突。
public protocol HLSURIItem: AnyObject {
    var type: MCSDataType { get }
    var URI: String { get }
    var HTTPAdditionalHeaders: [AnyHashable: Any]? { get }
}

// MARK: - HLSURIItem 实现(内部)

final class HLSURIItemImpl: NSObject, HLSURIItem {
    /// MCSDataTypeHLSAESKey    = 2,
    /// MCSDataTypeHLSTs        = 3,
    var type: MCSDataType
    var URI: String
    var HTTPAdditionalHeaders: [AnyHashable: Any]?

    // #EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=3359000,RESOLUTION=608x1080,CODECS="avc1.4d001f,mp4a.40.5",AUDIO="...",SUBTITLES="...",VIDEO="..."
    var isVariantItem: Bool = false
    var groupId: String?
    var audioRenditions: HLSURIItemImpl?
    var videoRenditions: HLSURIItemImpl?
    var subtitleRenditions: HLSURIItemImpl?
    var closedCaptionsRenditions: HLSURIItemImpl?

    init(type: MCSDataType, URI: String, HTTPAdditionalHeaders: [AnyHashable: Any]?) {
        self.type = type
        self.URI = URI
        self.HTTPAdditionalHeaders = HTTPAdditionalHeaders
        super.init()
    }

    override var description: String {
        return "\(Swift.type(of: self)):<\(Unmanaged.passUnretained(self).toOpaque())> { type: \(type.rawValue), URI: \(URI), HTTPAdditionalHeaders: \(String(describing: HTTPAdditionalHeaders))\n };"
    }
}

// MARK: - HLS_EXT_X_URI(内部, 表示一个待改写的 URI 在原文中的 range)

private final class HLS_EXT_X_URI {
    var type: MCSDataType
    var range: NSRange

    init(type: MCSDataType, inRange range: NSRange) {
        self.type = type
        self.range = range
    }
}

// MARK: - HLSAssetParser

public final class HLSAssetParser: NSObject, @unchecked Sendable {
    // 以下可变状态全部在 mcs 串行队列内访问, 与 ObjC 版一致。
    private weak var _asset: HLSAsset?
    private var _networkTaskPriority: Float = 0
    private var _isCalledPrepare: Bool = false
    private var _request: NSURLRequest?
    private var _URIItems: [HLSURIItemImpl]?
    private var _TsArray: [HLSURIItemImpl]?
    private weak var _delegate: HLSAssetParserDelegate?
    private var _isDone: Bool = false
    private var _isClosed: Bool = false

    @objc(parserInAsset:)
    public class func parser(inAsset asset: HLSAsset) -> HLSAssetParser? {
        let filepath = asset.indexFilepath()
        // 已解析过, 将直接读取本地
        if FileManager.default.fileExists(atPath: filepath) {
            let parser = HLSAssetParser()
            parser._asset = asset
            parser._finished()
            return parser
        }
        return nil
    }

    public override init() {
        super.init()
    }

    @objc(initWithAsset:request:networkTaskPriority:delegate:)
    public init(asset: HLSAsset, request: NSURLRequest, networkTaskPriority: Float, delegate: HLSAssetParserDelegate) {
        super.init()
        _asset = asset
        _networkTaskPriority = networkTaskPriority
        _request = request
        _delegate = delegate
    }

    @objc public weak var asset: HLSAsset? {
        return _asset
    }

    @objc public var allItemsCount: UInt {
        var count: UInt = 0
        mcs_queue_sync {
            count = UInt(self._URIItems?.count ?? 0)
        }
        return count
    }

    @objc public var tsCount: UInt {
        var count: UInt = 0
        mcs_queue_sync {
            count = UInt(self._TsArray?.count ?? 0)
        }
        return count
    }

    // 返回类型 HLSURIItem 为 Swift 原生协议(因 type 属性是 MCSDataType OptionSet 无法 @objc),
    // 故此方法为 Swift 原生 API, 不标 @objc。
    public func item(at index: UInt) -> HLSURIItem? {
        var item: HLSURIItemImpl? = nil
        mcs_queue_sync {
            if let items = self._URIItems, Int(index) < items.count {
                item = items[Int(index)]
            }
        }
        return item
    }

    // 参数 HLSURIItem 为 Swift 原生协议, 故此方法为 Swift 原生 API, 不标 @objc。
    public func isVariantItem(_ item: HLSURIItem) -> Bool {
        return (item as? HLSURIItemImpl)?.isVariantItem ?? false
    }

    // AUDIO="...",SUBTITLES="...",VIDEO="..."
    // 参数/返回值 HLSURIItem 为 Swift 原生协议, 故此方法为 Swift 原生 API, 不标 @objc。
    public func renditionsItems(forVariantItem item: HLSURIItem) -> [HLSURIItem]? {
        guard let obj = item as? HLSURIItemImpl else { return nil }
        // https://tools.ietf.org/html/rfc8216#section-4.3.4.2
        if obj.isVariantItem {
            var m: [HLSURIItemImpl] = []
            m.reserveCapacity(3)
            if let r = obj.audioRenditions { m.append(r) }
            if let r = obj.videoRenditions { m.append(r) }
            if let r = obj.subtitleRenditions { m.append(r) }
            if let r = obj.closedCaptionsRenditions { m.append(r) }
            return m.count > 0 ? m : nil
        }
        return nil
    }

    private func ts(at index: UInt) -> HLSURIItem? {
        var item: HLSURIItemImpl? = nil
        mcs_queue_sync {
            if let arr = self._TsArray, Int(index) < arr.count {
                item = arr[Int(index)]
            }
        }
        return item
    }

    @objc public func prepare() {
        mcs_queue_async {
            if self._isClosed || self._isCalledPrepare {
                return
            }
            self._isCalledPrepare = true
            self._start()
        }
    }

    @objc public func close() {
        mcs_queue_sync {
            self._close()
        }
    }

    @objc public var isDone: Bool {
        var v = false
        mcs_queue_sync {
            v = self._isDone
        }
        return v
    }

    @objc public var isClosed: Bool {
        var v = false
        mcs_queue_sync {
            v = self._isClosed
        }
        return v
    }

    // MARK: -

    private func _start() {
        let indexFilepath = _asset?.indexFilepath() ?? ""
        // 已解析过, 将直接读取本地
        if FileManager.default.fileExists(atPath: indexFilepath) {
            _finished()
            return
        }

        guard let asset = _asset, let request = _request else {
            _close()
            return
        }
        _ = asset

        // currRequest 在重定向回调中被更新, 在下载完成回调中读取; 二者均在后台线程,
        // 通过 mcs_queue_sync 串行化, 故用 nonisolated(unsafe) 引用类型盒子承载。
        nonisolated(unsafe) var currRequest: NSURLRequest = request
        nonisolated(unsafe) weak var _self = self
        MCSContents.request(currRequest as URLRequest, networkTaskPriority: _networkTaskPriority, willPerformHTTPRedirection: { newRequest in
            currRequest = newRequest as NSURLRequest
        }, completed: { data, error in
            mcs_queue_sync {
                guard let self = _self else { return }
                self._parseContents(withRequest: currRequest, data: data, error: error)
            }
        })
    }

    private func _parseContents(withRequest currRequest: NSURLRequest, data: Data?, error: Error?) {
        if _isClosed {
            return
        }

        guard let asset = _asset else {
            _close()
            return
        }

        if let error = error {
            // 直接抛出原始错误, 不再二次封装
            _onError(error)
            return
        }

        // encoding:1 即 NSASCIIStringEncoding
        let contents: String? = data != nil ? String(data: data!, encoding: .ascii) : nil

        guard let contents = contents, contents.hasPrefix(HLS_PREFIX_FILE_FIRST_LINE) else {
            _onError(NSError.mcs_error(code: .fileError, userInfo: [
                MCSErrorUserInfoObjectKey: contents ?? "",
                MCSErrorUserInfoReasonKey: "数据为空或格式不正确!"
            ]))
            return
        }

        let components = (contents as NSString).components(separatedBy: CharacterSet.newlines)
        let indexFileContents = NSMutableString()
        for str in components where str.count != 0 {
            indexFileContents.appendFormat("%@\n", str)
        }

        let uris = indexFileContents.mcs_URIs() ?? []
        for (idx, obj) in uris.enumerated().reversed() {
            _ = idx
            let URI = indexFileContents.substring(with: obj.range)
            let url = (URI as NSString).mcs_convertToUrl(byContentsURL: currRequest.url!)
            var suffix: String? = nil
            switch obj.type {
            case .HLSPlaylist:
                suffix = HLS_SUFFIX_INDEX
            case .HLSAESKey:
                suffix = HLS_SUFFIX_AES_KEY
            case .HLSTs:
                suffix = HLS_SUFFIX_TS
            default:
                break
            }
            if let suffix = suffix, suffix.count != 0 {
                let proxy = MCSURL.shared.HLS_proxyURI(withURL: url, suffix: suffix, inAsset: asset.name)
                indexFileContents.replaceCharacters(in: obj.range, with: proxy)
            }
        }

        ///
        /// 仅保留最前面的 stream
        ///
        ///     #EXT-X-STREAM-INF:BANDWIDTH=928000,CODECS="avc1.42c00d,mp4a.40.2",RESOLUTION=480x270,AUDIO="audio"
        ///     video.m3u8
        let variantResults = indexFileContents.mcs_textCheckingResults(byMatchPattern: HLS_REGEX_VARIANT_STREAM, options: []) ?? []
        for (idx, obj) in variantResults.enumerated().reversed() {
            if idx != 0 {
                indexFileContents.deleteCharacters(in: obj.range)
            }
        }

        let indexFilepath = asset.indexFilepath()
        if !FileManager.default.fileExists(atPath: indexFilepath) {
            do {
                try (indexFileContents as String).write(toFile: indexFilepath, atomically: true, encoding: .utf8)
            } catch {
                _onError(error)
                return
            }
        }

        _finished()
    }

    private func _onError(_ error: Error) {
        _close()
        _delegate?.parser(self, anErrorOccurred: error)
    }

    private func _finished() {
        if _isClosed {
            return
        }

        let indexFilepath = _asset?.indexFilepath() ?? ""
        let content: String?
        do {
            content = try String(contentsOfFile: indexFilepath, encoding: .utf8)
        } catch {
            _onError(error)
            return
        }
        guard let content = content else {
            _onError(NSError.mcs_error(code: .fileError, userInfo: [:]))
            return
        }

        _URIItems = (content as NSString).mcs_URIItems()
        var TsItems: [HLSURIItemImpl] = []
        if let items = _URIItems {
            for item in items where item.type == .HLSTs {
                TsItems.append(item)
            }
        }
        _TsArray = TsItems.count != 0 ? TsItems : nil
        _isDone = true

        _delegate?.parserParseDidFinish(self)
    }

    private func _close() {
        if _isClosed { return }
        _isClosed = true
    }
}

// MARK: - NSString (MCSRegexMatching)

extension NSString {
    func mcs_ranges(byMatchingPattern pattern: String, options: NSRegularExpression.Options) -> [NSValue]? {
        var m: [NSValue] = []
        for result in (mcs_textCheckingResults(byMatchPattern: pattern, options: options) ?? []) {
            m.append(NSValue(range: result.range))
        }
        return m.count != 0 ? m : nil
    }

    func mcs_textCheckingResults(byMatchPattern pattern: String, options: NSRegularExpression.Options) -> [NSTextCheckingResult]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return nil
        }
        var m: [NSTextCheckingResult] = []
        regex.enumerateMatches(in: self as String, options: [], range: NSMakeRange(0, self.length)) { result, _, _ in
            if let result = result {
                m.append(result)
            }
        }
        return m.count != 0 ? m : nil
    }
}

// MARK: - NSString (MCSHLSContents)

extension NSString {
    func mcs_urls(byMatchingPattern pattern: String, contentsURL: URL, options: NSRegularExpression.Options) -> [String]? {
        return mcs_urls(byMatchingPattern: pattern, atIndex: 0, contentsURL: contentsURL, options: options)
    }

    func mcs_urls(byMatchingPattern pattern: String, atIndex index: Int, contentsURL: URL, options: NSRegularExpression.Options) -> [String]? {
        var m: [String] = []
        for obj in (mcs_textCheckingResults(byMatchPattern: pattern, options: options) ?? []) {
            // The range at index 0 always matches the range property. Additional ranges, if any,
            // will have indexes from 1 to numberOfRanges-1.
            let range = obj.range(at: index)
            let matched = self.substring(with: range)
            let url = (matched as NSString).mcs_convertToUrl(byContentsURL: contentsURL)
            m.append(url)
        }
        return m.count != 0 ? m : nil
    }

    /// 将路径转换为 url
    func mcs_convertToUrl(byContentsURL URL: URL) -> String {
        let HLS_PREFIX_LOCALHOST   = "http://localhost"
        let HLS_PREFIX_DIR_ROOT    = "/"
        let HLS_PREFIX_DIR_PARENT  = "../"
        let HLS_PREFIX_DIR_CURRENT = "./"

        let selfStr = self as String
        var url: String

        /// /video/name.m3u8
        if selfStr.hasPrefix(HLS_PREFIX_DIR_ROOT) {
            let rootDir = Foundation.URL(string: "\(URL.scheme ?? "")://\(URL.host ?? "")")
            let subpath = selfStr
            url = (rootDir?.mcs_URLByAppendingPathComponent(subpath))?.absoluteString ?? ""
        }
        /// ../video/name.m3u8
        /// ../../video/name.m3u8
        else if selfStr.hasPrefix(HLS_PREFIX_DIR_PARENT) {
            let curDir = URL.mcs_URLByDeletingLastPathComponentAndQuery()
            var parentDir: Foundation.URL? = curDir
            var subpath = selfStr
            while subpath.hasPrefix(HLS_PREFIX_DIR_PARENT) {
                parentDir = parentDir?.mcs_URLByDeletingLastPathComponentAndQuery()
                subpath = String(subpath.dropFirst(HLS_PREFIX_DIR_PARENT.count))
            }
            url = (parentDir?.mcs_URLByAppendingPathComponent(subpath))?.absoluteString ?? ""
        }
        /// ./video/name.m3u8
        else if selfStr.hasPrefix(HLS_PREFIX_DIR_CURRENT) {
            let curDir = URL.mcs_URLByDeletingLastPathComponentAndQuery()
            let subpath = String(selfStr.dropFirst(HLS_PREFIX_DIR_CURRENT.count))
            url = curDir.mcs_URLByAppendingPathComponent(subpath).absoluteString
        }
        /// http://localhost
        else if selfStr.hasPrefix(HLS_PREFIX_LOCALHOST) {
            let rootDir = Foundation.URL(string: "\(URL.scheme ?? "")://\(URL.host ?? "")")
            let subpath = String(selfStr.dropFirst(HLS_PREFIX_LOCALHOST.count))
            url = (rootDir?.mcs_URLByAppendingPathComponent(subpath))?.absoluteString ?? ""
        }
        else if selfStr.contains("://") {
            url = selfStr
        }
        else {
            let curDir = URL.mcs_URLByDeletingLastPathComponentAndQuery()
            let subpath = selfStr
            url = curDir.mcs_URLByAppendingPathComponent(subpath).absoluteString
        }
        return url
    }

    func mcs_URIItems() -> [HLSURIItemImpl]? {
        let lines = (self as String).components(separatedBy: CharacterSet.newlines)
        var m: [HLSURIItemImpl] = []
        var audioRenditionsArray: [HLSURIItemImpl]? = nil
        var videoRenditionsArray: [HLSURIItemImpl]? = nil
        var subtitleRenditionsArray: [HLSURIItemImpl]? = nil
        var closedCaptionsRenditionsArray: [HLSURIItemImpl]? = nil
        var tsFlag = false
        var vsFlag = false
        var audioGroupId: String? = nil
        var videoGroupId: String? = nil
        var subtitleGroupId: String? = nil
        var closedCaptionsGroupId: String? = nil
        var bytesRange = NSMakeRange(0, 0)
        var bytesNextPosition = 0

        for lineStr in lines {
            let line = lineStr as NSString
            // #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="English stereo",LANGUAGE="en",AUTOSELECT=YES,URI="audio.m3u8"
            if line.hasPrefix(HLS_PREFIX_MEDIA) {
                let results = line.mcs_textCheckingResults(byMatchPattern: HLS_REGEX_MEDIA_TYPE_AND_GROUP_ID, options: []) ?? []
                let typeCheckingResult = results.first
                let typeRange = typeCheckingResult?.range(at: HLS_INDEX_MEDIA_TYPE) ?? NSMakeRange(NSNotFound, 0)
                let type = typeRange.location != NSNotFound ? line.substring(with: typeRange) : ""

                let groupIdCheckingResult = results.last
                let groupIdRange = groupIdCheckingResult?.range(at: HLS_INDEX_MEDIA_GROUP_ID) ?? NSMakeRange(NSNotFound, 0)
                let groupId = groupIdRange.location != NSNotFound ? line.substring(with: groupIdRange) : ""

                let URICheckingResult = line.mcs_textCheckingResults(byMatchPattern: HLS_REGEX_MEDIA_URI, options: [])?.first
                let URIRange = URICheckingResult?.range(at: HLS_INDEX_MEDIA_URI) ?? NSMakeRange(NSNotFound, 0)
                let URI = URIRange.location != NSNotFound ? line.substring(with: URIRange) : ""

                let item = HLSURIItemImpl(type: .HLSPlaylist, URI: URI, HTTPAdditionalHeaders: nil)
                item.groupId = groupId
                if type == HLS_MEDIA_TYPE_AUDIO {
                    if audioRenditionsArray == nil { audioRenditionsArray = [] }
                    audioRenditionsArray?.append(item)
                } else if type == HLS_MEDIA_TYPE_VIDEO {
                    if videoRenditionsArray == nil { videoRenditionsArray = [] }
                    videoRenditionsArray?.append(item)
                } else if type == HLS_MEDIA_TYPE_SUBTITLES {
                    if subtitleRenditionsArray == nil { subtitleRenditionsArray = [] }
                    subtitleRenditionsArray?.append(item)
                } else if type == HLS_MEDIA_TYPE_CLOSED_CAPTIONS {
                    if closedCaptionsRenditionsArray == nil { closedCaptionsRenditionsArray = [] }
                    closedCaptionsRenditionsArray?.append(item)
                }
            }
            // #EXT-X-STREAM-INF:BANDWIDTH=928000,CODECS="avc1.42c00d,mp4a.40.2",RESOLUTION=480x270,AUDIO="...",SUBTITLES="...",VIDEO="..."
            else if line.hasPrefix(HLS_PREFIX_VARIANT_STREAM) {
                vsFlag = true
                audioGroupId = nil; videoGroupId = nil; subtitleGroupId = nil; closedCaptionsGroupId = nil
                for result in (line.mcs_textCheckingResults(byMatchPattern: HLS_REGEX_RENDITIONS, options: []) ?? []) {
                    let audioGroupIdRange = result.range(at: HLS_INDEX_RENDITIONS_AUDIO)
                    let videoGroupIdRange = result.range(at: HLS_INDEX_RENDITIONS_VIDEO)
                    let subtitleGroupIdRange = result.range(at: HLS_INDEX_RENDITIONS_SUBTITLES)
                    let closedCaptionsGroupIdRange = result.range(at: HLS_INDEX_RENDITIONS_CLOSED_CAPTIONS)
                    if audioGroupIdRange.length != 0 { audioGroupId = line.substring(with: audioGroupIdRange) }
                    if videoGroupIdRange.length != 0 { videoGroupId = line.substring(with: videoGroupIdRange) }
                    if subtitleGroupIdRange.length != 0 { subtitleGroupId = line.substring(with: subtitleGroupIdRange) }
                    if closedCaptionsGroupIdRange.length != 0 { closedCaptionsGroupId = line.substring(with: closedCaptionsGroupIdRange) }
                }
            }
            else if vsFlag {
                if !line.hasPrefix(HLS_PREFIX_TAG) && !line.hasSuffix(HLS_SUFFIX_CONTINUE) {
                    let URI = line as String
                    let item = HLSURIItemImpl(type: .HLSPlaylist, URI: URI, HTTPAdditionalHeaders: nil)
                    item.isVariantItem = true
                    item.audioRenditions = audioRenditionsArray?.first { ($0.groupId ?? "") == (audioGroupId ?? "") }
                    item.videoRenditions = videoRenditionsArray?.first { ($0.groupId ?? "") == (videoGroupId ?? "") }
                    item.subtitleRenditions = subtitleRenditionsArray?.first { ($0.groupId ?? "") == (subtitleGroupId ?? "") }
                    item.closedCaptionsRenditions = closedCaptionsRenditionsArray?.first { ($0.groupId ?? "") == (closedCaptionsGroupId ?? "") }
                    m.append(item)
                    vsFlag = false
                }
            }
            //    #EXT-X-KEY:METHOD=AES-128,URI="key1.php"
            //
            //    #EXTINF:2.833,
            //    example/0.ts
            //    #EXTINF:15.0,
            //    example/1.ts
            //
            //    #EXT-X-KEY:METHOD=AES-128,URI="key2.php"
            //
            else if line.hasPrefix(HLS_PREFIX_AESKEY) {
                let result = line.mcs_textCheckingResults(byMatchPattern: HLS_REGEX_AESKEY, options: [])?.first
                let range = result?.range(at: HLS_INDEX_AESKEY_URI) ?? NSMakeRange(NSNotFound, 0)
                let URI = range.location != NSNotFound ? line.substring(with: range) : ""
                m.append(HLSURIItemImpl(type: .HLSAESKey, URI: URI, HTTPAdditionalHeaders: nil))
            }
            else if line.hasPrefix(HLS_PREFIX_TS_DURATION) {
                tsFlag = true
            }
            else if tsFlag {
                if line.hasPrefix(HLS_PREFIX_TS_BYTERANGE) {
                    let startCheckingResult = line.mcs_textCheckingResults(byMatchPattern: HLS_REGEX_TS_BYTERANGE_START, options: [])?.first
                    let startRange = startCheckingResult?.range(at: HLS_INDEX_TS_BYTERANGE_START) ?? NSMakeRange(NSNotFound, 0)
                    let start: Int64
                    if startRange.length != 0 && startRange.location != NSNotFound {
                        start = Int64(line.substring(with: startRange)) ?? 0
                    } else {
                        start = Int64(bytesNextPosition)
                    }

                    let lengthCheckingResult = line.mcs_textCheckingResults(byMatchPattern: HLS_REGEX_TS_BYTERANGE_LENGTH, options: [])?.first
                    let lengthRange = lengthCheckingResult?.range(at: HLS_INDEX_TS_BYTERANGE_LENGTH) ?? NSMakeRange(NSNotFound, 0)
                    let length: Int64 = (lengthRange.location != NSNotFound) ? (Int64(line.substring(with: lengthRange)) ?? 0) : 0

                    bytesRange = NSMakeRange(Int(start), Int(length))
                    bytesNextPosition = Int(start) + Int(length)
                }
                else if !line.hasPrefix(HLS_PREFIX_TAG) && !line.hasSuffix(HLS_SUFFIX_CONTINUE) {
                    let URI = line as String
                    var headers: [AnyHashable: Any]? = nil
                    if bytesRange.length != 0 {
                        headers = [
                            "Range": "bytes=\(bytesRange.location)-\(NSMaxRange(bytesRange) - 1)"
                        ]
                    }
                    m.append(HLSURIItemImpl(type: .HLSTs, URI: URI, HTTPAdditionalHeaders: headers))
                    tsFlag = false
                }
            }
        }
        return m.count != 0 ? m : nil
    }

    fileprivate func mcs_URIs() -> [HLS_EXT_X_URI]? {
        let lines = (self as String).components(separatedBy: "\n")
        var m: [HLS_EXT_X_URI] = []
        var linePos = 0
        var vsFlag = false
        var tsFlag = false
        for lineStr in lines {
            let line = lineStr as NSString
            // #EXT-X-MEDIA:TYPE=AUDIO,...,URI="audio.m3u8"
            // #EXT-X-I-FRAME-STREAM-INF:...,URI="iframe.m3u8"
            if line.hasPrefix(HLS_PREFIX_MEDIA) || line.hasPrefix(HLS_PREFIX_I_FRAME_STREAM) {
                var URIRange = line.mcs_range(byFrontStr: "URI=\"", rearStr: "\"", isRearStrOptional: false)
                URIRange.location += linePos
                let obj = HLS_EXT_X_URI(type: .HLSPlaylist, inRange: URIRange)
                m.append(obj)
            }
            // #EXT-X-STREAM-INF:...
            else if line.hasPrefix(HLS_PREFIX_VARIANT_STREAM) {
                vsFlag = true
            }
            else if vsFlag {
                if !line.hasPrefix(HLS_PREFIX_TAG) && !line.hasSuffix(HLS_SUFFIX_CONTINUE) {
                    let URIRange = NSMakeRange(linePos, line.length)
                    let obj = HLS_EXT_X_URI(type: .HLSPlaylist, inRange: URIRange)
                    m.append(obj)
                    vsFlag = false
                }
            }
            //    #EXT-X-KEY:METHOD=AES-128,URI="key1.php"
            else if line.hasPrefix(HLS_PREFIX_AESKEY) {
                var URIRange = line.mcs_range(byFrontStr: "URI=\"", rearStr: "\"", isRearStrOptional: false)
                URIRange.location += linePos
                let obj = HLS_EXT_X_URI(type: .HLSAESKey, inRange: URIRange)
                m.append(obj)
            }
            // #EXTINF:10,
            // #EXT-X-BYTERANGE:1007868@0
            // 000000.ts
            else if line.hasPrefix(HLS_PREFIX_TS_DURATION) {
                tsFlag = true
            }
            else if tsFlag {
                if !line.hasPrefix(HLS_PREFIX_TAG) && !line.hasSuffix(HLS_SUFFIX_CONTINUE) {
                    let URIRange = NSMakeRange(linePos, line.length)
                    let obj = HLS_EXT_X_URI(type: .HLSTs, inRange: URIRange)
                    m.append(obj)
                    tsFlag = false
                }
            }

            linePos += line.length + 1 /* \n */
        }
        return m.count != 0 ? m : nil
    }

    fileprivate func mcs_range(byFrontStr front: String, rearStr rear: String, isRearStrOptional: Bool) -> NSRange {
        var retv = NSMakeRange(NSNotFound, NSNotFound)
        let frontRange = self.range(of: front)
        if frontRange.length != NSNotFound && frontRange.location != NSNotFound {
            var isRetvValid = false
            let rearStr = self.substring(from: NSMaxRange(frontRange)) as NSString
            let rearRange = rearStr.range(of: rear)
            if rearRange.length != NSNotFound && rearRange.location != NSNotFound {
                retv = NSMakeRange(NSMaxRange(frontRange), rearRange.location)
                isRetvValid = true
            }

            if !isRetvValid && (isRearStrOptional || rear.count == 0) {
                retv = NSMakeRange(NSMaxRange(frontRange), self.length - NSMaxRange(frontRange))
            }
        }
        return retv
    }

    var mcs_hasVariantStream: Bool {
        return mcs_textCheckingResults(byMatchPattern: HLS_PREFIX_VARIANT_STREAM, options: []) != nil
    }
}

/*

 https://www.toptal.com/apple/introduction-to-http-live-streaming-hls

 Here is an example of such an M3U8 file:

 ```
 #EXTM3U
 #EXT-X-STREAM-INF:BANDWIDTH=1296,RESOLUTION=640x360
 https://.../640x360_1200.m3u8
 #EXT-X-STREAM-INF:BANDWIDTH=264,RESOLUTION=416x234
 https://.../416x234_200.m3u8
 #EXT-X-STREAM-INF:BANDWIDTH=464,RESOLUTION=480x270
 https://.../480x270_400.m3u8
 #EXT-X-STREAM-INF:BANDWIDTH=1628,RESOLUTION=960x540
 https://.../960x540_1500.m3u8
 #EXT-X-STREAM-INF:BANDWIDTH=2628,RESOLUTION=1280x720
 https://.../1280x720_2500.m3u8

    These are called variants of the same video prepared for different network speeds and screen
    resolutions. The video player will usually start playing from the first stream variant.
    For that reason, you must take special care to decide which variant will be the first in the list.

 */
