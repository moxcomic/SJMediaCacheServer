//
//  HLSAssetReader.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/9.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  Swift 6.3 转换: HLS 资源读取器 (原 HLSAssetReader.h/.m)。
//  状态机(MCSReaderStatus)与底层 content reader 的派发逻辑保持与 ObjC 版严格一致, 所有访问都在 mcs 串行队列。
//

import Foundation

// 原 ObjC: @interface HLSAssetReader : NSObject<MCSAssetReader>
// MCSAssetReader 协议不与具体类同名(FILEAssetReader/HLSAssetReader 实现它), 保留原名。
public final class HLSAssetReader: NSObject, MCSAssetReader, MCSAssetContentReaderDelegate {
    // MARK: - 私有状态(mcs 队列保护)
    private var mDataType: MCSDataType = []
    private var mStatus: MCSReaderStatus = .unknown
    private let mRequest: NSURLRequest
    private weak var mAsset: HLSAsset?
    private var mReader: (any MCSAssetContentReader_Protocol)?
    // MCSAssetReaderObserver 现为 Swift 原生协议, 不是 ObjC 类类型, NSHashTable 泛型需类类型,
    // 故以 AnyObject 弱引用集合保存, 取用时再向下转型为 MCSAssetReaderObserver(语义不变: 弱引用、不重复)。
    private var mObservers: NSHashTable<AnyObject>?
    private var mOffset: UInt64 = 0

    private var _readDataDecoder: ((URLRequest, UInt, Data) -> Data)?
    private var _response: MCSResponse_Protocol?
    private var _networkTaskPriority: Float = 0
    private weak var _delegate: MCSAssetReaderDelegate?

    public init(asset: HLSAsset?, request: NSURLRequest, dataType: MCSDataType, networkTaskPriority: Float, readDataDecoder: ((_ request: URLRequest, _ offset: UInt, _ data: Data) -> Data)?, delegate: MCSAssetReaderDelegate) {
        mRequest = request
        super.init()
        #if DEBUG
        MCSAssetReaderDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.init { URL: \(String(describing: request.url)), asset: \(String(describing: asset)), headers: \(String(describing: request.allHTTPHeaderFields)) };\n")
        #endif

        mAsset = asset
        _networkTaskPriority = networkTaskPriority
        _readDataDecoder = readDataDecoder
        _delegate = delegate
        mDataType = dataType

        mAsset?.readwriteRetain()
    }

    public override var description: String {
        return "\(type(of: self)):<\(Unmanaged.passUnretained(self).toOpaque())> { request: \(mRequest.mcs_description)\n };"
    }

    deinit {
        // dealloc 在 ObjC 中通过 mcs_queue_sync 清理; Swift deinit 不持有 self 之外强引用,
        // 这里直接清理本地状态, 与 ObjC 行为等价(此时已无外部引用)。
        nonisolated(unsafe) let unsafeSelf = self
        mcs_queue_sync {
            unsafeSelf._delegate = nil
            unsafeSelf.mObservers?.removeAllObjects()
            unsafeSelf._abort(with: nil)
            MCSAssetReaderDebugLog("HLSAssetReader: <\(Unmanaged.passUnretained(unsafeSelf).toOpaque())>.dealloc;\n")
        }
    }

    @objc public func prepare() {
        mcs_queue_sync {
            switch self.mStatus {
            case .preparing, .finished, .aborted, .readyToRead:
                // return
                return
            case .unknown:
                break
            @unknown default:
                break
            }

            self.mStatus = .preparing
            MCSAssetReaderDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.prepare { asset: \(String(describing: self.mAsset?.name)), request: \(self.mRequest) };\n")
            self._notifyObservers(withStatus: self.mStatus)

            if self.mDataType == .HLSTs || self.mDataType == .HLSAESKey {
                if self.mAsset?.parser == nil {
                    self._abort(with: NSError.mcs_error(code: .unknownError, userInfo: [
                        MCSErrorUserInfoObjectKey: self.mRequest,
                        MCSErrorUserInfoReasonKey: "解析器为空, 索引文件可能未解析!"
                    ]))
                    return
                }
            }

            guard let asset = self.mAsset else {
                self._abort(with: NSError.mcs_error(code: .fileError, userInfo: [
                    MCSErrorUserInfoObjectKey: self.mRequest,
                    MCSErrorUserInfoReasonKey: "资源已释放!"
                ]))
                return
            }

            switch self.mDataType {
            case .HLSPlaylist:
                self.mReader = HLSAssetIndexContentReader(asset: asset, request: self.mRequest, networkTaskPriority: self._networkTaskPriority, delegate: self)
            case .HLSAESKey:
                self.mReader = HLSAssetAESKeyContentReader(asset: asset, request: self.mRequest, networkTaskPriority: self._networkTaskPriority, delegate: self)
            case .HLSTs:
                let content = asset.TsContentReadwrite(forRequest: self.mRequest)
                if content == nil {
                    self.mReader = MCSAssetHTTPContentReader(asset: asset, request: self.mRequest as URLRequest, networkTaskPriority: self._networkTaskPriority, dataType: .HLSTs, delegate: self)
                } else if let content = content, content.length == content.totalLength {
                    self.mReader = MCSAssetFileContentReader(asset: asset, fileContent: content, rangeInAsset: content.rangeInAsset, delegate: self)
                } else if let content = content {
                    self.mReader = MCSAssetHTTPContentReader(asset: asset, request: self.mRequest as URLRequest, rangeInAsset: content.rangeInAsset, contentReadwrite: content, networkTaskPriority: self._networkTaskPriority, dataType: .HLSTs, delegate: self)
                }
            default:
                self._abort(with: NSError.mcs_error(code: .fileError, userInfo: [
                    MCSErrorUserInfoObjectKey: self.mRequest,
                    MCSErrorUserInfoReasonKey: "不支持的格式!"
                ]))
                return
            }
            self.mReader?.prepare()
        }
    }

    @objc(readDataOfLength:)
    public func readData(ofLength length: UInt) -> Data? {
        var data: Data? = nil
        mcs_queue_sync {
            switch self.mStatus {
            case .unknown, .preparing, .finished, .aborted:
                // return
                return
            case .readyToRead:
                guard let reader = self.mReader else { return }
                let position = reader.offset
                data = reader.readData(ofLength: UInt64(length))
                self.mOffset = reader.offset

                if let d = data, let decoder = self._readDataDecoder {
                    data = decoder(self.mRequest as URLRequest, UInt(position), d)
                }

                if reader.status == .finished {
                    self._finish()
                }
            @unknown default:
                break
            }
        }
        return data
    }

    @objc(seekToOffset:)
    public func seek(toOffset offset: UInt) -> Bool {
        var result = false
        mcs_queue_sync {
            switch self.mStatus {
            case .unknown, .preparing, .finished, .aborted:
                // return
                return
            case .readyToRead:
                guard let reader = self.mReader else { return }
                result = reader.seek(toOffset: UInt64(offset))
                self.mOffset = reader.offset
                if reader.status == .finished {
                    self._finish()
                }
            @unknown default:
                break
            }
        }
        return result
    }

    @objc(abortWithError:)
    public func abort(with error: NSError?) {
        mcs_queue_sync {
            self._abort(with: error)
        }
    }

    public func registerObserver(_ observer: MCSAssetReaderObserver) {
        mcs_queue_sync {
            if self.mObservers == nil {
                self.mObservers = NSHashTable<AnyObject>.weakObjects()
            }
            self.mObservers?.add(observer)
        }
    }

    public func removeObserver(_ observer: MCSAssetReaderObserver) {
        mcs_queue_sync {
            self.mObservers?.remove(observer)
        }
    }

    // MARK: -

    @objc public var response: MCSResponse_Protocol? {
        var response: MCSResponse_Protocol? = nil
        mcs_queue_sync {
            response = self._response
        }
        return response
    }

    @objc public var availableLength: UInt {
        var availableLength: UInt = 0
        mcs_queue_sync {
            availableLength = UInt(self.mReader?.availableLength ?? 0)
        }
        return availableLength
    }

    @objc public var offset: UInt {
        var offset: UInt = 0
        mcs_queue_sync {
            offset = UInt(self.mOffset)
        }
        return offset
    }

    @objc public var status: MCSReaderStatus {
        var status: MCSReaderStatus = .unknown
        mcs_queue_sync {
            status = self.mStatus
        }
        return status
    }

    public var asset: MCSAsset? {
        return mAsset
    }

    public var readDataDecoder: ((URLRequest, UInt, Data) -> Data)? {
        return _readDataDecoder
    }

    // delegate 类型 MCSAssetReaderDelegate 现为 Swift 原生协议, 无法表达为 @objc。
    public var delegate: MCSAssetReaderDelegate? {
        return _delegate
    }

    @objc public var networkTaskPriority: Float {
        return _networkTaskPriority
    }

    // MARK: -

    private func _abort(with error: NSError?) {
        switch mStatus {
        case .finished, .aborted:
            // return
            return
        case .unknown, .preparing, .readyToRead:
            mStatus = .aborted
            _clean()
            _delegate?.reader(self, didAbortWithError: error)
            MCSAssetReaderDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.abort { error: \(String(describing: error)) };\n")
            _notifyObservers(withStatus: mStatus)
        @unknown default:
            break
        }
    }

    private func _finish() {
        switch mStatus {
        case .finished, .aborted:
            // return
            return
        case .unknown, .preparing, .readyToRead:
            _clean()
            mStatus = .finished
            MCSAssetReaderDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.finished;\n")
            _notifyObservers(withStatus: mStatus)
        @unknown default:
            break
        }
    }

    private func _clean() {
        mReader?.abort(with: nil)
        mReader = nil
        mAsset?.readwriteRelease()
        MCSAssetReaderDebugLog("\(type(of: self)): <\(Unmanaged.passUnretained(self).toOpaque())>.clean;\n")
    }

    private func _notifyObservers(withStatus status: MCSReaderStatus) {
        // mObservers 以 AnyObject 弱引用集合保存, 取用时向下转型为 MCSAssetReaderObserver(Swift 原生协议)。
        let observers = (mObservers?.allObjects ?? []).compactMap { $0 as? MCSAssetReaderObserver }
        for observer in observers {
            observer.reader(self, statusDidChange: mStatus)
        }
    }

    // MARK: - MCSAssetContentReaderDelegate

    public func readerWasReadyToRead(_ reader: any MCSAssetContentReader_Protocol) {
        mcs_queue_sync {
            switch self.mStatus {
            case .preparing:
                self.mStatus = .readyToRead
                self.mOffset = reader.offset
                switch self.mDataType {
                case .HLSTs:
                    let content = reader.content as? HLSAssetTsContent
                    self._response = MCSResponse(totalLength: UInt(content?.totalLength ?? 0), range: reader.range, contentType: self.mAsset?.TsContentType)
                case .HLSMask, .HLSPlaylist, .HLSAESKey, .HLS, .FILEMask, .FILE:
                    self._response = MCSResponse(totalLength: UInt(reader.range.length))
                default:
                    self._response = MCSResponse(totalLength: UInt(reader.range.length))
                }
                if let response = self._response {
                    self._delegate?.reader(self, didReceiveResponse: response)
                }
                self._notifyObservers(withStatus: self.mStatus)
            default:
                break
            }
        }
    }

    public func reader(_ reader: any MCSAssetContentReader_Protocol, hasAvailableDataWithLength length: UInt) {
        _delegate?.reader(self, hasAvailableDataWithLength: length)
    }

    public func reader(_ reader: any MCSAssetContentReader_Protocol, didAbortWith error: Error?) {
        mcs_queue_sync {
            self._abort(with: error as NSError?)
        }
    }
}
