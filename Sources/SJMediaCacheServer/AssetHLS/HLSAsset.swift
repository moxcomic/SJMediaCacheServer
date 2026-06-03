//
//  HLSAsset.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/9.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  Swift 6.3 转换: HLS 资源实现 (原 HLSAsset.h/.m)。
//  线程模型: 所有可变状态(mProvider/mTsContents/mIsPrepared/_TsContentType/_parser/_root/_isStored)
//  均在 mcs 串行队列内访问, 与 ObjC 版保持一致。
//

import Foundation

// 原 ObjC: @interface HLSAsset : MCSReadwrite<MCSAsset>
// MCSAsset 协议不与具体类同名, 保留原名(其在 SJ 数据库模型与 readwrite 协议族中)。
public final class HLSAsset: MCSReadwrite, MCSAsset {
    // MARK: - 私有实例变量(对应 ObjC 的 {} 区块 + 队列保护)
    private var mProvider: HLSAssetContentProvider?
    private var mTsContents: [HLSAssetTsContent] = []
    private var mIsPrepared: Bool = false

    // saveable 字段
    @objc public internal(set) var id: Int = 0      // saveable
    @objc public internal(set) var name: String = "" // saveable
    private var _TsContentType: String?              // saveable
    private weak var _root: HLSAsset?

    private var _configuration: MCSConfiguration_Protocol?
    private var _parser: HLSAssetParser?
    private var _isStored: Bool = false

    // MARK: - SJSQLiteTableModelProtocol

    @objc public class func sql_primaryKey() -> String? {
        return "id"
    }

    @objc public class func sql_autoincrementlist() -> [String]? {
        return ["id"]
    }

    @objc public class func sql_blacklist() -> [String]? {
        return ["readwriteCount", "isStored", "configuration", "contents", "parser", "root"]
    }

    // MARK: - init

    @objc(initWithName:)
    public required init(name: String) {
        self.name = name
        super.init()
    }

    public override init() {
        super.init()
    }

    @objc public func prepare() {
        mcs_queue_sync {
            assert(!self.name.isEmpty)
            if self.mIsPrepared {
                return
            }
            self.mIsPrepared = true

            let directory = MCSRootDirectory.assetPath(forFilename: self.name)
            self._configuration = MCSConfiguration()
            self.mProvider = HLSAssetContentProvider(directory: directory)
            self._parser = HLSAssetParser.parser(inAsset: self)
            self.mTsContents = self.mProvider?.TsContents() ?? []
            self._mergeContents()
        }
    }

    @objc public var path: String {
        return MCSRootDirectory.assetPath(forFilename: name)
    }

    // MARK: - mark

    @objc public var parser: HLSAssetParser? {
        get {
            var parser: HLSAssetParser? = nil
            mcs_queue_sync {
                parser = self._parser
            }
            return parser
        }
        set {
            mcs_queue_sync {
                self._parser = newValue
            }
        }
    }

    @objc public var type: MCSAssetType {
        return .HLS
    }

    // MCSConfiguration_Protocol 为 Swift 原生协议(因 MCSDataType 是 OptionSet 无法 @objc), 故此属性不标 @objc。
    public var configuration: MCSConfiguration_Protocol {
        // _configuration 在 prepare 内被赋值; 与 ObjC 一致, prepare 前不会被读取。
        return _configuration!
    }

    @objc public func TsContents() -> [HLSAssetTsContent]? {
        var contents: [HLSAssetTsContent] = []
        mcs_queue_sync {
            contents = self.mTsContents
        }
        return contents
    }

    @objc public var isStored: Bool {
        var isStored = false
        mcs_queue_sync {
            isStored = self._isStored
        }
        return isStored
    }

    @objc public func indexFilepath() -> String {
        return mProvider?.indexFilepath() ?? ""
    }

    @objc public func indexFileRelativePath() -> String {
        return mProvider?.indexFileRelativePath() ?? ""
    }

    @objc(AESKeyFilepathWithURL:)
    public func AESKeyFilepath(withURL URL: URL) -> String {
        let name = MCSURL.shared.name(withUrl: URL.absoluteString, suffix: HLS_SUFFIX_AES_KEY)
        return mProvider?.AESKeyFilepath(name: name) ?? ""
    }

    @objc public var TsContentType: String? {
        var v: String? = nil
        mcs_queue_sync {
            v = self._TsContentType
        }
        return v
    }

    @objc public var tsCount: UInt {
        return parser?.tsCount ?? 0
    }

    @objc public var root: HLSAsset? {
        get {
            var root: HLSAsset? = nil
            mcs_queue_sync {
                root = self._root
            }
            return root
        }
        set {
            mcs_queue_sync {
                self._root = newValue
            }
        }
    }

    @objc(createTsContentWithResponse:)
    public func createTsContent(withResponse response: MCSDownloadResponse_Protocol) -> HLSAssetTsContent? {
        let TsContentType = response.contentType
        var isUpdated = false
        var content: HLSAssetTsContent? = nil
        mcs_queue_sync {
            if TsContentType != self._TsContentType {
                self._TsContentType = TsContentType
                isUpdated = true
            }

            let name = MCSURL.shared.name(withUrl: response.URL.absoluteString, suffix: HLS_SUFFIX_TS)

            if response.statusCode == MCS_RESPONSE_CODE_PARTIAL_CONTENT {
                content = self.mProvider?.createTsContent(name: name, totalLength: response.totalLength, rangeInAsset: response.range)
            } else {
                content = self.mProvider?.createTsContent(name: name, totalLength: response.totalLength)
            }

            if let content = content {
                self.mTsContents.append(content)
            }
        }

        if isUpdated {
            NotificationCenter.default.post(name: MCSAssetMetadataDidLoadNotification, object: self)
        }
        return content
    }

    @objc(TsContentForRequest:)
    public func TsContent(forRequest request: NSURLRequest) -> HLSAssetTsContent? {
        let name = MCSURL.shared.name(withUrl: request.url!.absoluteString, suffix: HLS_SUFFIX_TS)
        var ts: HLSAssetTsContent? = nil
        mcs_queue_sync {
            // range
            var r = NSMakeRange(0, 0)
            let isRangeRequest = MCSRequestIsRangeRequest(request as URLRequest)
            if isRangeRequest {
                let range = MCSRequestGetContentRange(request.allHTTPHeaderFields ?? [:])
                r = MCSRequestRange(range)
            }

            for content in self.mTsContents {
                if content.name != name { continue }
                if isRangeRequest && !NSEqualRanges(r, content.rangeInAsset) { continue }

                if Int(content.length) == content.rangeInAsset.length {
                    ts = content
                    break
                }
            }
        }
        return ts
    }

    /// 将返回如下两种 content, 如果未满足条件, 则返回 nil
    ///
    ///     - 如果 ts 已缓存完毕, 则返回完整的 content
    ///
    ///     - 如果 ts 被缓存了一部分(可能存在多个), 则将返回长度最长的并且 readwrite 为 0 的 content
    ///
    /// 该操作将会对 content 进行一次 readwriteRetain, 请在不需要时, 调用一次 readwriteRelease.
    @objc(TsContentReadwriteForRequest:)
    public func TsContentReadwrite(forRequest request: NSURLRequest) -> HLSAssetTsContent? {
        let name = MCSURL.shared.name(withUrl: request.url!.absoluteString, suffix: HLS_SUFFIX_TS)
        var _ts: HLSAssetTsContent? = nil
        mcs_queue_sync {
            // range
            let isRangeRequest = MCSRequestIsRangeRequest(request as URLRequest)
            var requestRange = NSMakeRange(0, 0)
            if isRangeRequest {
                let contentRange = MCSRequestGetContentRange(request.allHTTPHeaderFields ?? [:])
                requestRange = MCSRequestRange(contentRange)
            }

            for cur in self.mTsContents {
                if cur.name != name {
                    continue
                }
                if isRangeRequest && !NSEqualRanges(requestRange, cur.rangeInAsset) {
                    continue
                }

                // 已缓存完毕
                if Int(cur.length) == cur.rangeInAsset.length {
                    _ts = cur
                    break
                }

                // 未缓存完成的, 则返回 length 最长的 content
                if cur.readwriteCount == 0 {
                    if (_ts?.length ?? 0) < cur.length {
                        _ts = cur
                    }
                }
            }

            if let ts = _ts {
                ts.readwriteRetain()
            }
        }
        return _ts
    }

    // MCSAsset 为 Swift 原生协议(MCSDataType 是 OptionSet, 无法用 @objc 表达), 故此方法不标 @objc;
    // 同时参数标签须与协议完全一致(dataType:, 不是 withDataType:)。
    public func createContentReadwrite(dataType: MCSDataType, response: MCSDownloadResponse_Protocol) -> MCSAssetContent_Protocol? {
        switch dataType {
        case .HLSMask, .HLSPlaylist, .HLSAESKey, .HLS, .FILEMask, .FILE:
            // return
            return nil
        case .HLSTs:
            break
        default:
            return nil
        }

        let TsContentType = response.contentType
        var isUpdated = false
        var content: HLSAssetTsContent? = nil
        mcs_queue_sync {
            if TsContentType != self._TsContentType {
                self._TsContentType = TsContentType
                isUpdated = true
            }

            let name = MCSURL.shared.name(withUrl: response.URL.absoluteString, suffix: HLS_SUFFIX_TS)

            if response.statusCode == MCS_RESPONSE_CODE_PARTIAL_CONTENT {
                content = self.mProvider?.createTsContent(name: name, totalLength: response.totalLength, rangeInAsset: response.range)
            } else {
                content = self.mProvider?.createTsContent(name: name, totalLength: response.totalLength)
            }
            content?.readwriteRetain()
            if let content = content {
                self.mTsContents.append(content)
            }
        }

        if isUpdated {
            NotificationCenter.default.post(name: MCSAssetMetadataDidLoadNotification, object: self)
        }
        return content
    }

    // MARK: - readwrite

    public override func readwriteCountDidChange(_ count: Int) {
        if count == 0 {
            _mergeContents()
        }
    }

    // 合并文件
    private func _mergeContents() {
        if let root = _root, root.readwriteCount != 0 { return }
        if self.readwriteCount != 0 { return }
        if _isStored { return }
        if mTsContents.count == 0 { return }

        let contents = mTsContents
        var deletes: [HLSAssetTsContent] = []
        for i in 0..<contents.count {
            let obj1 = contents[i]
            var j = i + 1
            while j < contents.count {
                let obj2 = contents[j]
                if obj1.name == obj2.name && NSEqualRanges(obj1.rangeInAsset, obj2.rangeInAsset) {
                    deletes.append(obj1.length >= obj2.length ? obj2 : obj1)
                }
                j += 1
            }
        }

        if deletes.count != 0 {
            for content in deletes {
                mProvider?.removeTsContent(content)
            }
            mTsContents.removeAll { d in deletes.contains { $0 === d } }
        }

        if mTsContents.count == Int(_parser?.tsCount ?? 0) {
            var isStoredAllContents = true
            for content in mTsContents {
                if content.length != content.totalLength {
                    isStoredAllContents = false
                    break
                }
            }
            _isStored = isStoredAllContents
        }
    }
}
