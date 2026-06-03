//
//  FILEAsset.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/2.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  Swift 6.3 重写: MP4/普通文件边播边缓存的资源实现.
//

import Foundation

// MARK: - FILEAssetContentNode 协议

/// 内容节点协议(原 ObjC `FILEAssetContentNode` 协议).
///
/// 由于协议名与实现类 `FILEAssetContentNode` 撞名, 协议加 `_Protocol` 后缀.
public protocol FILEAssetContentNode_Protocol: AnyObject {
    var startPositionInAsset: UInt64 { get }
    var allContents: [MCSAssetContent_Protocol]? { get }
    var longestContent: MCSAssetContent_Protocol? { get }
}

// MARK: - FILEAssetContentNode 实现

/// 内容节点: 同一 `startPositionInAsset` 起点的一组内容分片集合.
///
/// 通过双向链表(`prev`/`next`)按起始位置有序串联. 全部访问均在 `mcs_queue` 内.
final class FILEAssetContentNode: NSObject, FILEAssetContentNode_Protocol, @unchecked Sendable {
    private var mContents: [MCSAssetContent_Protocol]

    // unsafe_unretained 语义: 链表前后指针不持有, 避免循环引用.
    weak var prev: FILEAssetContentNode?
    weak var next: FILEAssetContentNode?

    init(content: MCSAssetContent_Protocol) {
        mContents = [content]
        super.init()
    }

    var startPositionInAsset: UInt64 {
        return mContents.first?.startPositionInAsset ?? 0
    }

    /// 该节点中长度最长(下载最完整)的内容分片.
    var longestContent: MCSAssetContent_Protocol? {
        guard var retv = mContents.first else { return nil }
        var i = 1
        while i < mContents.count {
            let content = mContents[i]
            if content.length > retv.length {
                retv = content
            }
            i += 1
        }
        return retv
    }

    var allContents: [MCSAssetContent_Protocol]? {
        return mContents
    }

    func addContent(_ content: MCSAssetContent_Protocol) {
        mContents.append(content)
    }

    func removeContent(at index: Int) {
        mContents.remove(at: index)
    }

    override var description: String {
        return String(format: "%@: <%p> { startPositionInAsset: %llu, maximumLength: %llu, contents: %lu };\n",
                      NSStringFromClass(type(of: self)), self, startPositionInAsset, longestContent?.length ?? 0, UInt(mContents.count))
    }
}

// MARK: - FILEAssetContentNodeList

/// 内容节点链表: 维护全部内容节点, 按起始位置有序.
final class FILEAssetContentNodeList: NSObject, @unchecked Sendable {
    private var mNodes: [NSNumber: FILEAssetContentNode] = [:]
    private(set) var head: FILEAssetContentNode?
    private(set) var tail: FILEAssetContentNode?

    init(contents: [MCSAssetContent_Protocol]?) {
        super.init()
        if let contents = contents {
            for content in contents {
                bringContentToNode(content)
            }
        }
    }

    var count: Int {
        return mNodes.count
    }

    /// 将内容归入对应的节点; 若节点不存在则创建并按位置插入链表.
    func bringContentToNode(_ content: MCSAssetContent_Protocol) {
        let curNodePosition = content.startPositionInAsset
        let curNodeKey = NSNumber(value: curNodePosition)
        if mNodes[curNodeKey] == nil {
            // 创建新节点
            let curNode = FILEAssetContentNode(content: content)
            mNodes[curNodeKey] = curNode

            // 重建节点位置
            //
            // prevNode.position < curNode.position < nextNode.position
            //
            // preNode.next = curNode; curNode.prev = prevNode, curNode.next = nextNode; nextNode.prev = curNode;
            //
            var prevNode: FILEAssetContentNode? = tail
            var nextNode: FILEAssetContentNode? = nil
            while let p = prevNode, p.startPositionInAsset > curNodePosition {
                nextNode = p
                prevNode = p.prev
            }

            prevNode?.next = curNode
            curNode.prev = prevNode
            curNode.next = nextNode
            nextNode?.prev = curNode

            if head == nil || (head?.startPositionInAsset ?? 0) > curNodePosition {
                head = curNode
            }

            if tail == nil || (tail?.startPositionInAsset ?? 0) < curNodePosition {
                tail = curNode
            }
        } else {
            mNodes[curNodeKey]?.addContent(content)
        }
    }

    func enumerateContentNodes(usingBlock block: (FILEAssetContentNode_Protocol, inout Bool) -> Void) {
        var stop = false
        var cur = head
        while let node = cur {
            block(node, &stop)
            cur = node.next
            if stop { break }
        }
    }

    func removeNode(_ node: FILEAssetContentNode) {
        let prevNode = node.prev
        let nextNode = node.next
        nextNode?.prev = prevNode
        prevNode?.next = nextNode

        if head === node { head = nextNode }
        if tail === node { tail = prevNode }

        let nodeKey = NSNumber(value: node.startPositionInAsset)
        mNodes.removeValue(forKey: nodeKey)
    }
}

// MARK: - FILEAsset

/// 普通文件资源(MP4 等)边播边缓存的资源实现.
///
/// 实现 `MCSAsset` 协议; 继承 `MCSReadwrite` 以支持读写引用计数.
/// 通过 `FILEAssetContentProvider` 在本地组织分片文件, 支持断点续传(Range 请求).
///
/// 线程语义: 全部可变状态由 `mcs_queue` 串行队列保护, 标记 `@unchecked Sendable`.
final class FILEAsset: MCSReadwrite, MCSAsset, @unchecked Sendable {
    private var mProvider: FILEAssetContentProvider?
    private var mNodeList: FILEAssetContentNodeList?
    private var mIsPrepared: Bool = false

    // MARK: saveable 字段

    var id: Int = 0 // saveable
    private var _name: String // saveable
    var name: String { _name }
    private var _pathExtension: String? // saveable
    private var _contentType: String?   // saveable
    private var _totalLength: UInt = 0   // saveable

    private var _configuration: MCSConfiguration_Protocol?
    private var _isStored: Bool = false

    // MARK: - SJSQLite 模型协议

    static func sql_primaryKey() -> String? {
        return "id"
    }

    static func sql_autoincrementlist() -> [String]? {
        return ["id"]
    }

    static func sql_blacklist() -> [String]? {
        return ["readwriteCount", "isStored", "configuration", "contents", "provider"]
    }

    required init(name: String) {
        _name = name
        super.init()
    }

    func prepare() {
        mcs_queue_sync {
            assert(self._name.isEmpty == false)
            if self.mIsPrepared { return }
            self.mIsPrepared = true
            let directory = MCSRootDirectory.assetPath(forFilename: self._name)
            self._configuration = MCSConfiguration()
            self.mProvider = FILEAssetContentProvider.contentProvider(withDirectory: directory)
            self.mNodeList = FILEAssetContentNodeList(contents: self.mProvider?.contents())
            self._restructureContents()
        }
    }

    var path: String {
        return MCSRootDirectory.assetPath(forFilename: _name)
    }

    // MARK: -

    var type: MCSAssetType {
        return .FILE
    }

    var configuration: MCSConfiguration_Protocol {
        // 仅在 prepare 之后访问, 与 ObjC 一致(未做保护读取).
        return _configuration!
    }

    func enumerateContentNodes(usingBlock block: (FILEAssetContentNode_Protocol, inout Bool) -> Void) {
        mcs_queue_sync {
            self.mNodeList?.enumerateContentNodes(usingBlock: block)
        }
    }

    var isStored: Bool {
        var isStored = false
        mcs_queue_sync {
            isStored = self._isStored
        }
        return isStored
    }

    func filepath(forContent content: MCSAssetContent_Protocol) -> String? {
        return mProvider?.contentFilepath(content)
    }

    var pathExtension: String? {
        var pathExtension: String? = nil
        mcs_queue_sync {
            pathExtension = self._pathExtension
        }
        return pathExtension
    }

    var contentType: String? {
        var contentType: String? = nil
        mcs_queue_sync {
            contentType = self._contentType
        }
        return contentType
    }

    var totalLength: UInt {
        var totalLength: UInt = 0
        mcs_queue_sync {
            totalLength = self._totalLength
        }
        return totalLength
    }

    /// 该操作将会对 content 进行一次 readwriteRetain, 请在不需要时, 调用一次 readwriteRelease.
    func createContentReadwrite(dataType: MCSDataType, response: MCSDownloadResponse_Protocol) -> MCSAssetContent_Protocol? {
        switch dataType {
        case .HLSMask, .HLSPlaylist, .HLSAESKey, .HLSTs, .HLS, .FILEMask:
            // return
            return nil
        case .FILE:
            break
        default:
            return nil
        }
        let pathExtension = response.pathExtension
        let contentType = response.contentType
        let totalLength = response.totalLength
        let offset = response.range.location
        var content: MCSAssetContent_Protocol? = nil
        var isUpdated = false
        mcs_queue_sync {
            if self._totalLength != totalLength || self._pathExtension != pathExtension || self._contentType != contentType {
                self._totalLength = totalLength
                self._pathExtension = pathExtension
                self._contentType = contentType
                isUpdated = true
            }

            content = self.mProvider?.createContent(atOffset: UInt(offset), pathExtension: self._pathExtension)
            content?.readwriteRetain()
            if let content = content {
                self.mNodeList?.bringContentToNode(content)
            }
        }

        if isUpdated {
            NotificationCenter.default.post(name: MCSAssetMetadataDidLoadNotification, object: self)
        }
        return content
    }

    override func readwriteCountDidChange(_ count: Int) {
        if count == 0 {
            _restructureContents()
        }
    }

    // 拆分重组内容. 将内容按指定字节拆分重组
    private func _restructureContents() {
        if _isStored || readwriteCount != 0 { return }
        let capacity: UInt64 = 1 * 1024 * 1024
        var curNode = mNodeList?.head
        while let node = curNode {
            _removeExcessContents(forNode: node)
            guard let nextNode = node.next else { break }
            _removeExcessContents(forNode: nextNode)

            guard let write = node.longestContent, let read = nextNode.longestContent else {
                curNode = node.next
                continue
            }

            let curRange = NSRange(location: Int(write.startPositionInAsset), length: Int(write.length))
            let nextRange = NSRange(location: Int(read.startPositionInAsset), length: Int(read.length))
            if MCSNSRangeContains(curRange, nextRange) {
                mProvider?.removeContent(read)
                mNodeList?.removeNode(nextNode)
            } else if NSIntersectionRange(curRange, nextRange).location != NSNotFound { // 连续的, 存在交集
                // 读取 read 中未相交的部分
                let readRange = NSRange(location: NSMaxRange(curRange), length: NSMaxRange(nextRange) - NSMaxRange(curRange))
                write.readwriteRetain()
                read.readwriteRetain()
                var error: NSError? = nil
                var position = UInt64(readRange.location)
                while true {
                    autoreleasepool {
                        var data: Data? = nil
                        do { data = try read.readData(atPosition: position, capacity: capacity) }
                        catch let e { error = e as NSError }
                        if error != nil || (data?.count ?? 0) == 0 {
                            position = UInt64.max // 标记跳出
                            return
                        }
                        if let data = data {
                            do {
                                try write.writeData(data)
                            } catch let e {
                                error = e as NSError
                                position = UInt64.max
                                return
                            }
                        }
                        position += UInt64(data?.count ?? 0)
                    }
                    if position == UInt64.max { break }
                    if position == UInt64(NSMaxRange(readRange)) { break }
                }
                read.readwriteRelease()
                read.closeRead()
                write.readwriteRelease()
                write.closeWrite()

                if error == nil {
                    mProvider?.removeContent(read)
                    mNodeList?.removeNode(nextNode)
                }
            }
            curNode = node.next
        }

        _isStored = (mNodeList?.head?.longestContent?.length == UInt64(_totalLength))
    }

    private func _removeExcessContents(forNode node: FILEAssetContentNode) {
        guard let contents = node.allContents else { return }
        // 同一段位置可能存在多个文件
        // 删除多余的无用的 content
        if contents.count > 1 {
            // 逆序遍历
            var idx = contents.count - 1
            while idx >= 0 {
                let obj = contents[idx]
                if idx != 0 && obj.readwriteCount == 0 {
                    mProvider?.removeContent(obj)
                    node.removeContent(at: idx)
                }
                idx -= 1
            }
        }
    }
}
