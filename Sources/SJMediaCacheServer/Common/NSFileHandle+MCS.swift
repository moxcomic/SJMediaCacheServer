//
//  NSFileHandle+MCS.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/7/9.
//
//  说明: 由原 NSFileHandle+MCS.h / .m 转换而来。
//  最低部署目标为 iOS 15, 因此原 @available(iOS 13.0) 的旧分支不再需要, 统一走 iOS 13+ 的可抛错 API。
//  写入磁盘空间不足时, 在全局队列异步发出 MCSFileWriteOutOfSpaceErrorNotification, 与原始行为一致。
//

import Foundation

extension FileHandle {

    /// 用于读取的文件句柄。
    @objc(mcs_fileHandleForReadingFromURL:error:)
    public class func mcs_fileHandleForReading(from url: URL) throws -> FileHandle {
        do {
            return try FileHandle(forReadingFrom: url)
        } catch let error {
            throw NSError.mcs_error(code: .fileError, userInfo: [
                MCSErrorUserInfoErrorKey: error,
                MCSErrorUserInfoReasonKey: "`FileHandle`初始化失败, 文件不存在或其他错误!"
            ])
        }
    }

    /// 用于写入的文件句柄。
    @objc(mcs_fileHandleForWritingToURL:error:)
    public class func mcs_fileHandleForWriting(to url: URL) throws -> FileHandle {
        do {
            return try FileHandle(forWritingTo: url)
        } catch let error {
            throw NSError.mcs_error(code: .fileError, userInfo: [
                MCSErrorUserInfoErrorKey: error,
                MCSErrorUserInfoReasonKey: "`FileHandle`初始化失败, 文件不存在或其他错误!"
            ])
        }
    }

    /// 跳转到指定偏移。
    @objc(mcs_seekToOffset:error:)
    public func mcs_seek(toOffset offset: UInt64) throws {
        do {
            try self.seek(toOffset: offset)
        } catch let error {
            throw NSError.mcs_error(code: .fileError, userInfo: [
                MCSErrorUserInfoErrorKey: error,
                MCSErrorUserInfoReasonKey: "文件跳转失败!"
            ])
        }
    }

    /// 跳转到文件末尾并返回偏移。
    // throws 且返回 UInt64, 无法 , 为 Swift 原生 API。
    public func mcs_seekToEndReturningOffset() throws -> UInt64 {
        do {
            let offsetInFile = try self.seekToEnd()
            return offsetInFile
        } catch let error {
            throw NSError.mcs_error(code: .fileError, userInfo: [
                MCSErrorUserInfoErrorKey: error,
                MCSErrorUserInfoReasonKey: "文件跳转失败!"
            ])
        }
    }

    /// 读取最多 length 字节。
    // throws 且返回 Data?, 无法 , 为 Swift 原生 API。
    public func mcs_readData(upToLength length: Int) throws -> Data? {
        do {
            let data = try self.read(upToCount: length)
            return data
        } catch let error {
            throw NSError.mcs_error(code: .fileError, userInfo: [
                MCSErrorUserInfoErrorKey: error,
                MCSErrorUserInfoReasonKey: "文件读取失败!"
            ])
        }
    }

    /// 写入数据。写入磁盘不足时发出通知。
    @objc(mcs_writeData:error:)
    public func mcs_write(_ data: Data) throws {
        do {
            try self.write(contentsOf: data)
        } catch let error {
            let nserror = error as NSError
            // 磁盘空间不足: 异步在全局队列发出通知, 与原始实现一致。
            if nserror.code == NSFileWriteOutOfSpaceError {
                DispatchQueue.global().async {
                    NotificationCenter.default.post(name: MCSFileWriteOutOfSpaceErrorNotification, object: nil)
                }
            }
            throw NSError.mcs_error(code: .fileError, userInfo: [
                MCSErrorUserInfoErrorKey: nserror,
                MCSErrorUserInfoReasonKey: "文件写入失败!"
            ])
        }
    }

    /// 同步落盘。
    @objc(mcs_synchronizeAndReturnError:)
    public func mcs_synchronize() throws {
        do {
            try self.synchronize()
        } catch let error {
            throw NSError.mcs_error(code: .fileError, userInfo: [
                MCSErrorUserInfoErrorKey: error,
                MCSErrorUserInfoReasonKey: "文件同步失败!"
            ])
        }
    }

    /// 关闭文件句柄。
    @objc(mcs_closeAndReturnError:)
    public func mcs_close() throws {
        do {
            try self.close()
        } catch let error {
            throw NSError.mcs_error(code: .fileError, userInfo: [
                MCSErrorUserInfoErrorKey: error,
                MCSErrorUserInfoReasonKey: "文件关闭失败!"
            ])
        }
    }
}
