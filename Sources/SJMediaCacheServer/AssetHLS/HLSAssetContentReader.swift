//
//  HLSAssetContentReader.swift
//  SJMediaCacheServer
//
//  Created by 畅三江 on 2021/7/19.
//
//  Swift 6.3 转换: HLS 的 AES Key / Index(m3u8) 内容读取器 (原 HLSAssetContentReader.h/.m)。
//  二者均继承 MCSAssetContentReader, 复用其状态机与 preparationDidFinishWithContentReadwrite:range: 回调。
//

import Foundation

// MARK: - HLSAssetAESKeyContentReader
//
// 负责读取 AES-128 密钥: 本地存在则直接读取, 否则下载到本地后读取。
public final class HLSAssetAESKeyContentReader: MCSAssetContentReader, @unchecked Sendable {
    private let mAsset: HLSAsset
    private let mRequest: NSURLRequest
    private let mPriority: Float

    // 注意: delegate 形参为 Swift 原生协议 MCSAssetContentReaderDelegate, 无法在 Objective-C 中表达,
    // 因此该初始化方法不能标注 @objc。
    public init(asset: HLSAsset, request: NSURLRequest, networkTaskPriority priority: Float, delegate: MCSAssetContentReaderDelegate) {
        mAsset = asset
        mRequest = request
        mPriority = priority
        super.init(asset: asset, delegate: delegate)
    }

    public override func prepareContent() {
        MCSContentReaderDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.prepare { request: \(mRequest.mcs_description)\n };\n")

        let filepath = mAsset.AESKeyFilepath(withURL: mRequest.url!)
        if FileManager.default.fileExists(atPath: filepath) {
            _prepareContent(atPath: filepath)
            return
        }

        MCSContentReaderDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.download { request: \(mRequest.mcs_description)\n };\n")
        _downloadToFile(filepath)
    }

    private func _downloadToFile(_ filepath: String) {
        let headers = mAsset.configuration.HTTPAdditionalHeaders(forDataRequestsOfType: .HLSAESKey)
        let request = mRequest.mcs_request(withHTTPAdditionalHeaders: headers)
        // 下载完成回调在后台线程, 通过 mcs_queue_sync 串行化访问读取器状态。
        nonisolated(unsafe) let unsafeSelf = self
        MCSContents.request(request as URLRequest, networkTaskPriority: mPriority, willPerformHTTPRedirection: nil, completed: { data, downloadError in
            mcs_queue_sync {
                if unsafeSelf.status == .aborted {
                    return
                }

                var writeError: Error? = nil
                // write to file
                if downloadError == nil && !FileManager.default.fileExists(atPath: filepath) {
                    do {
                        try data?.write(to: URL(fileURLWithPath: filepath), options: .atomic)
                    } catch {
                        writeError = error
                    }
                }

                let error = downloadError ?? writeError
                if let error = error {
                    unsafeSelf.abort(with: NSError.mcs_error(code: .fileError, userInfo: [
                        MCSErrorUserInfoErrorKey: error,
                        MCSErrorUserInfoReasonKey: "下载失败或写入文件失败!"
                    ]))
                    return
                }

                unsafeSelf._prepareContent(atPath: filepath)
            }
        })
    }

    private func _prepareContent(atPath filepath: String) {
        let fileSize = UInt64(FileManager.default.mcs_fileSize(atPath: filepath))
        let content = MCSAssetContent(filepath: filepath, startPositionInAsset: 0, length: fileSize)
        content.readwriteRetain()
        preparationDidFinish(withContentReadwrite: content, range: NSMakeRange(0, Int(content.length)))
    }
}

// MARK: - HLSAssetIndexContentReader
//
// 负责读取 m3u8 索引文件: 若 asset 已有 parser 直接读取本地, 否则临时启动 parser 解析后读取。
public final class HLSAssetIndexContentReader: MCSAssetContentReader, HLSAssetParserDelegate, @unchecked Sendable {
    private let mAsset: HLSAsset
    private let mRequest: NSURLRequest
    private let mPriority: Float
    private var mTempParser: HLSAssetParser?

    // 注意: delegate 形参为 Swift 原生协议 MCSAssetContentReaderDelegate, 无法在 Objective-C 中表达,
    // 因此该初始化方法不能标注 @objc。
    public init(asset: HLSAsset, request: NSURLRequest, networkTaskPriority priority: Float, delegate: MCSAssetContentReaderDelegate) {
        mAsset = asset
        mRequest = request
        mPriority = priority
        super.init(asset: asset, delegate: delegate)
    }

    public override func prepareContent() {
        if let parser = mAsset.parser {
            _prepareContent(forParser: parser)
        } else {
            let headers = mAsset.configuration.HTTPAdditionalHeaders(forDataRequestsOfType: .HLSPlaylist)
            let request = mRequest.mcs_request(withHTTPAdditionalHeaders: headers)
            mTempParser = HLSAssetParser(asset: mAsset, request: request, networkTaskPriority: mPriority, delegate: self)
            mTempParser?.prepare()
        }
    }

    // MARK: - HLSAssetParserDelegate

    public func parserParseDidFinish(_ parser: HLSAssetParser) {
        mcs_queue_sync {
            self._prepareContent(forParser: parser)
        }
    }

    public func parser(_ parser: HLSAssetParser, anErrorOccurred error: Error) {
        abort(with: error)
    }

    // MARK: - mark

    private func _prepareContent(forParser parser: HLSAssetParser) {
        switch status {
        case .finished, .aborted, .readyToRead:
            break
        case .unknown, .preparing:
            if mAsset.parser == nil {
                mAsset.parser = parser
            }

            let filepath = mAsset.indexFilepath()
            let fileSize = UInt64(FileManager.default.mcs_fileSize(atPath: filepath))
            let content = MCSAssetContent(filepath: filepath, startPositionInAsset: 0, length: fileSize)
            content.readwriteRetain()
            preparationDidFinish(withContentReadwrite: content, range: NSMakeRange(0, Int(fileSize)))
        @unknown default:
            break
        }
    }
}
