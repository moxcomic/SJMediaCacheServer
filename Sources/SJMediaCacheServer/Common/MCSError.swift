//
//  MCSError.swift
//  SJMediaCacheServer_Example
//
//  Created by 畅三江 on 2020/6/8.
//  Copyright © 2020 changsanjiang@gmail.com. All rights reserved.
//
//  说明: 由原 MCSError.h / MCSError.m 转换而来。
//

import Foundation

/// 错误码
@objc(MCSErrorCode)
public enum MCSErrorCode: UInt, Sendable {
    case unknownError = 100000   // MCSUnknownError
    case exceptionError          // MCSExceptionError
    case fileError               // MCSFileError
    case invalidRequestError     // MCSInvalidRequestError
    case invalidResponseError    // MCSInvalidResponseError
    case invalidParameterError   // MCSInvalidParameterError
    case abortError              // MCSAbortError
}

// MARK: - 错误相关常量

/// 错误域
public let MCSErrorDomain = "lib.changsanjiang.SJMediaCacheServer.error"
public let MCSErrorUserInfoObjectKey = "object"
public let MCSErrorUserInfoReasonKey = "reason"
public let MCSErrorUserInfoExceptionKey = "exception"
public let MCSErrorUserInfoErrorKey = "error"

// MARK: - NSError 扩展

extension NSError {
    /// 创建 MCS 错误。
    /// - Parameters:
    ///   - code: 错误码
    ///   - userInfo: 附加信息
    @objc(mcs_errorWithCode:userInfo:)
    public static func mcs_error(code: MCSErrorCode, userInfo: [String: Any]) -> NSError {
        return NSError(domain: MCSErrorDomain, code: Int(code.rawValue), userInfo: userInfo)
    }
}

