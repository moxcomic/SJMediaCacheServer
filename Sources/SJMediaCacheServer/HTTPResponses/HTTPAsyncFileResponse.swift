//
//  HTTPAsyncFileResponse.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer — Responses
//  由 ObjC 版 HTTPAsyncFileResponse.h/.m 转写为 Swift。
//
//  架构说明(忠实保留 ObjC 版语义):
//  - HTTPConnection 调用 readDataOfLength: 获取数据。本类返回 nil, 然后在自有 readQueue 上
//    通过 readSource 异步读取文件。读够请求字节后挂起 readSource, 并通知连接有可用数据。
//  - 读取期间连接不会调用其它方法(connectionDidClose 除外)。connectionDidClose 时在 readQueue
//    上同步派发, 置空 connection 并取消 readSource。
//  - 为减少 HEAD 请求的资源消耗, 直到连接开始请求数据时才打开文件。
//
//  并发注意:
//  - readQueue 是本响应自有的串行队列, readSource 的事件处理块在该队列执行。
//  - 事件块内访问可变状态(self->...) 均在 readQueue 上, 忠实保留 ObjC 的队列语义。
//

import Foundation

/// HTTPFileResponse 的异步版本。通过 GCD 异步从文件读取数据。
///
/// 可被子类重写以对从文件读出的数据做自定义后处理(processReadBuffer), 例如 HTTPDynamicFileResponse。
///
/// 变量说明(摘自 ObjC 注释):
/// - fileOffset: 已通过 readDataOfLength 返回给连接的字节数, 用于 isDone 计算。
/// - readOffset: 文件描述符的读取位置(可能因 setOffset/lseek 跳跃)。
/// - readBuffer: 持有从文件读出数据的堆缓冲区。
/// - readBufferSize: 缓冲区的分配大小。
/// - readBufferOffset: 缓冲区中应写入新字节的位置。
/// - readRequestLength: 连接请求的总字节数(返回更少 OK, 更多则破坏 range 支持; chunked 时无所谓)。
@objc(HTTPAsyncFileResponse)
public class HTTPAsyncFileResponse: NSObject, HTTPResponse {

    // 父连接不被 children 持有。connectionDidClose 时会被置空。
    var connection: HTTPConnection?

    let filePath: String
    var fileLength: UInt64
    var fileOffset: UInt64  // 已交付给连接的数据偏移
    var readOffset: UInt64  // 已从文件读取的数据偏移(未必已交付给连接)

    var aborted: Bool

    var data: Data?

    var fileFD: Int32
    var readBuffer: UnsafeMutableRawPointer?
    var readBufferSize: Int        // readBuffer 的分配大小
    var readBufferOffset: Int      // readBuffer 中已存在数据末尾的偏移
    var readRequestLength: Int
    var readQueue: DispatchQueue?
    var readSource: DispatchSourceRead?
    var readSourceSuspended: Bool

    static let NULL_FD: Int32 = -1

    // MARK: - Init

    // 注: HTTPConnection 是 internal 类型, 故本 init 不能声明为 public(与同 module 的
    //     HTTPFileResponse 一致, 仅保留 @objc selector 供 ObjC 风格调用)。
    @objc(initWithFilePath:forConnection:)
    init?(filePath fpath: String, forConnection parent: HTTPConnection) {
        self.connection = parent // children 不 retain parents
        self.fileFD = HTTPAsyncFileResponse.NULL_FD
        self.filePath = fpath
        self.fileLength = 0
        self.fileOffset = 0
        self.readOffset = 0
        self.aborted = false
        self.data = nil
        self.readBuffer = nil
        self.readBufferSize = 0
        self.readBufferOffset = 0
        self.readRequestLength = 0
        self.readQueue = nil
        self.readSource = nil
        self.readSourceSuspended = false
        super.init()

        guard let fileAttributes = try? FileManager.default.attributesOfItem(atPath: fpath) else {
            // 无法获取文件属性, 初始化失败
            return nil
        }

        let size = (fileAttributes[.size] as? NSNumber)?.uint64Value ?? 0
        self.fileLength = size
        self.fileOffset = 0
        self.aborted = false

        // 这里不打开文件。若是 HEAD 请求, 只需要 fileLength。
    }

    deinit {
        if let readBuffer = readBuffer {
            free(readBuffer)
        }
    }

    // MARK: - Abort

    func abort() {
        connection?.responseDidAbort(self)
        aborted = true
    }

    // MARK: - Read buffer processing (可被子类重写)

    /// 允许子类对读出的数据做后处理。基类实现: 拷贝 readBuffer 中的数据并通知连接有可用数据。
    ///
    /// 调用时 readBuffer 中已有 readBufferOffset 字节可用, 本方法负责更新 readBufferOffset,
    /// 否则 readBuffer 会增长到 fileLength(想象一个 1GB 文件)。
    func processReadBuffer() {
        // 从临时 readBuffer 拷出数据。
        if let readBuffer = readBuffer {
            data = Data(bytes: readBuffer, count: readBufferOffset)
        } else {
            data = Data()
        }

        // 重置读缓冲区。
        readBufferOffset = 0

        // 通知连接有可用数据。
        connection?.responseHasAvailableData(self)
    }

    // MARK: - Read source control

    func pauseReadSource() {
        if !readSourceSuspended {
            readSourceSuspended = true
            readSource?.suspend()
        }
    }

    func resumeReadSource() {
        if readSourceSuspended {
            readSourceSuspended = false
            readSource?.resume()
        }
    }

    func cancelReadSource() {
        readSource?.cancel()

        // 取消处于挂起状态的 dispatch source 不会触发 cancel handler,
        // 因此需先恢复。
        if readSourceSuspended {
            readSourceSuspended = false
            readSource?.resume()
        }
    }

    // MARK: - Open + setup read source

    func openFileAndSetupReadSource() -> Bool {
        fileFD = filePath.withCString { open($0, O_RDONLY | O_NONBLOCK) }
        if fileFD == HTTPAsyncFileResponse.NULL_FD {
            return false
        }

        let queue = DispatchQueue(label: "HTTPAsyncFileResponse")
        readQueue = queue
        let source = DispatchSource.makeReadSource(fileDescriptor: fileFD, queue: queue)
        readSource = source

        source.setEventHandler { [weak self] in
            guard let self = self else { return }

            // 确定应读取多少数据。
            // 请求读取超过文件大小的字节数是允许的; 但是过度分配缓冲区是不允许的。
            let bytesAvailableOnFDRaw = source.data
            let bytesLeftInFileRaw = self.fileLength - self.readOffset

            let uintMax = UInt(Int.max) // 与 ObjC 的 NSUIntegerMax 上界对齐到平台 Int 范围
            let bytesAvailableOnFD: Int = bytesAvailableOnFDRaw > UInt(uintMax) ? Int(uintMax) : Int(bytesAvailableOnFDRaw)
            let bytesLeftInFile: Int = bytesLeftInFileRaw > UInt64(uintMax) ? Int(uintMax) : Int(bytesLeftInFileRaw)

            let bytesLeftInRequest = self.readRequestLength - self.readBufferOffset
            let bytesLeft = min(bytesLeftInRequest, bytesLeftInFile)
            let bytesToRead = min(bytesAvailableOnFD, bytesLeft)

            // 确保缓冲区足够大以容纳读取请求。不过度分配。
            if self.readBuffer == nil || bytesToRead > (self.readBufferSize - self.readBufferOffset) {
                self.readBufferSize = bytesToRead
                self.readBuffer = reallocf(self.readBuffer, bytesToRead)
                if self.readBuffer == nil {
                    self.pauseReadSource()
                    self.abort()
                    return
                }
            }

            // 执行读取(写入 readBuffer 当前偏移处)
            let dst = self.readBuffer!.advanced(by: self.readBufferOffset)
            let result = read(self.fileFD, dst, bytesToRead)

            // 检查结果
            if result < 0 {
                self.pauseReadSource()
                self.abort()
            } else if result == 0 {
                // 读到文件结尾
                self.pauseReadSource()
                self.abort()
            } else { // result > 0
                self.readOffset += UInt64(result)
                self.readBufferOffset += result

                self.pauseReadSource()
                self.processReadBuffer()
            }
        }

        // cancel handler 内绝不可访问 self(包括任何 iVar)。
        // 用局部捕获 fd 关闭文件。
        let theFileFD = fileFD
        source.setCancelHandler {
            close(theFileFD)
        }

        readSourceSuspended = true
        return true
    }

    func openFileIfNeeded() -> Bool {
        if aborted {
            // 文件操作已被中断(打开失败或读取过程失败)。
            return false
        }
        if fileFD != HTTPAsyncFileResponse.NULL_FD {
            // 文件已打开。
            return true
        }
        return openFileAndSetupReadSource()
    }

    // MARK: - HTTPResponse

    public func contentLength() -> UInt64 {
        return fileLength
    }

    public func offset() -> UInt64 {
        return fileOffset
    }

    public func setOffset(_ offset: UInt64) {
        guard openFileIfNeeded() else {
            // 文件打开失败, 或响应已因其它错误中断。
            return
        }

        fileOffset = offset
        readOffset = offset

        let result = lseek(fileFD, off_t(offset), SEEK_SET)
        if result == -1 {
            abort()
        }
    }

    public func readData(ofLength length: UInt) -> Data? {
        if let available = data {
            let dataLength = available.count
            fileOffset += UInt64(dataLength)
            data = nil
            return available
        } else {
            guard openFileIfNeeded() else {
                // 文件打开失败, 或响应已因其它错误中断。
                return nil
            }

            readQueue?.sync {
                assert(readSourceSuspended, "Invalid logic - perhaps HTTPConnection has changed.")
                readRequestLength = Int(length)
                resumeReadSource()
            }

            return nil
        }
    }

    public func isDone() -> Bool {
        return fileOffset == fileLength
    }

    // MARK: - Public

    @objc public func filePathValue() -> String {
        return filePath
    }

    // MARK: - HTTPResponse (optional)

    /// 注: ObjC 版保留该方法但实际未被 HTTPConnection 调用(异步通过 readDataOfLength 返回 nil
    /// 配合 responseHasAvailableData 实现)。忠实保留。
    @objc public func isAsynchronous() -> Bool {
        return true
    }

    public func connectionDidClose() {
        if fileFD != HTTPAsyncFileResponse.NULL_FD {
            readQueue?.sync {
                // 阻止后续对连接的任何调用
                connection = nil

                // 取消 readSource。
                // 这里取消是因为 readSource 的事件块持有了 self,
                // 若不取消, self 永远不会被释放。
                cancelReadSource()
            }
        }
    }
}
