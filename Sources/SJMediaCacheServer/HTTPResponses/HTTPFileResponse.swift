//
//  HTTPFileResponse.swift
//  SJMediaCacheServer
//
//  KTVCocoaHTTPServer — Responses
//  由 ObjC 版 HTTPFileResponse.h/.m 转写为 Swift。
//
//  说明:
//  - HTTPResponse 协议来自核心块(HTTPConnection 所在块), 同 module 直接引用, @objc 原名。
//  - HTTPConnection 通过 respondsToSelector: 检测可选方法, 故本类须为 @objc NSObject 子类。
//  - 同步文件响应: 不预先打开文件(HEAD 请求只需 fileLength), 首次读取/seek 时才 open。
//

import Foundation

/// 同步文件响应。直接通过 POSIX 文件描述符读取文件数据返回给连接。
///
/// 与 ObjC 版严格等价: 仅在需要时(setOffset:/readDataOfLength:)才打开文件,
/// 读取使用按需重分配的 C 缓冲区(reallocf), 读到 EOF 或出错时 abort。
@objc(HTTPFileResponse)
public final class HTTPFileResponse: NSObject, HTTPResponse {

    // 父连接不被 children 持有(Parents retain children, children do NOT retain parents)。
    private weak var connection: HTTPConnection?

    private let filePath: String
    private var fileLength: UInt64
    private var fileOffset: UInt64

    private var aborted: Bool

    // -1 表示文件尚未打开 (NULL_FD)。
    private var fileFD: Int32
    // 读取用的临时缓冲区(C 堆内存), 按需重分配, 不过度分配。
    private var buffer: UnsafeMutableRawPointer?
    private var bufferSize: Int

    private static let NULL_FD: Int32 = -1

    // MARK: - Init

    /// - Parameters:
    ///   - filePath: 文件路径(会解析符号链接)。
    ///   - connection: 父连接(不被持有)。
    /// 若路径为空或无法获取文件属性, 返回 nil。
    @objc(initWithFilePath:forConnection:)
    init?(filePath fpath: String, forConnection parent: HTTPConnection) {
        self.connection = parent // children 不 retain parents
        self.fileFD = HTTPFileResponse.NULL_FD
        self.fileLength = 0
        self.fileOffset = 0
        self.aborted = false
        self.buffer = nil
        self.bufferSize = 0

        // 解析符号链接
        let resolved = (fpath as NSString).resolvingSymlinksInPath
        self.filePath = resolved
        super.init()

        guard let fileAttributes = try? FileManager.default.attributesOfItem(atPath: resolved) else {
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
        if fileFD != HTTPFileResponse.NULL_FD {
            close(fileFD)
        }
        if let buffer = buffer {
            free(buffer)
        }
    }

    // MARK: - Abort / Open

    private func abort() {
        connection?.responseDidAbort(self)
        aborted = true
    }

    private func openFile() -> Bool {
        fileFD = filePath.withCString { open($0, O_RDONLY) }
        if fileFD == HTTPFileResponse.NULL_FD {
            abort()
            return false
        }
        return true
    }

    private func openFileIfNeeded() -> Bool {
        if aborted {
            // 文件操作已被中断(打开失败或读取过程失败)。
            return false
        }
        if fileFD != HTTPFileResponse.NULL_FD {
            // 文件已打开。
            return true
        }
        return openFile()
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

        let result = lseek(fileFD, off_t(offset), SEEK_SET)
        if result == -1 {
            abort()
        }
    }

    public func readData(ofLength length: UInt) -> Data? {
        guard openFileIfNeeded() else {
            // 文件打开失败, 或响应已因其它错误中断。
            return nil
        }

        // 确定应读取多少数据。
        // 请求读取超过文件大小的字节数是允许的;
        // 但是过度分配缓冲区是不允许的。
        let bytesLeftInFile = fileLength - fileOffset
        let bytesToRead = Int(min(UInt64(length), bytesLeftInFile))

        // 确保缓冲区足够大以容纳读取请求。不过度分配。
        if buffer == nil || bufferSize < bytesToRead {
            bufferSize = bytesToRead
            // reallocf: 失败时释放原指针
            buffer = reallocf(buffer, bufferSize)
            if buffer == nil {
                abort()
                return nil
            }
        }

        // 执行读取
        let result = read(fileFD, buffer, bytesToRead)

        // 检查结果
        if result < 0 {
            abort()
            return nil
        } else if result == 0 {
            // 读到文件结尾
            abort()
            return nil
        } else { // result > 0
            fileOffset += UInt64(result)
            return Data(bytes: buffer!, count: result)
        }
    }

    public func isDone() -> Bool {
        return fileOffset == fileLength
    }

    // MARK: - Public

    @objc public func filePathValue() -> String {
        return filePath
    }
}

