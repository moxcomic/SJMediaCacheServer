//
//  MCSConsts.swift
//  SJMediaCacheServer
//
//  Created by BlueDancer on 2020/11/25.
//
//  说明: 由原 MCSConsts.h / MCSConsts.m 转换而来。
//

import Foundation

// MARK: - 通知名称

/// 资源元数据加载完成通知
public let MCSAssetMetadataDidLoadNotification = Notification.Name("MCSAssetMetadataDidLoadNotification")
/// 文件写入磁盘空间不足错误通知
public let MCSFileWriteOutOfSpaceErrorNotification = Notification.Name("MCSFileWriteOutOfSpaceErrorNotification")

// MARK: - HLS 文件后缀

public let HLS_SUFFIX_INDEX   = ".m3u8"
public let HLS_SUFFIX_TS      = ".ts"
public let HLS_SUFFIX_AES_KEY = ".key"

// MARK: - 响应状态码

public let MCS_RESPONSE_CODE_OK: Int = 200
public let MCS_RESPONSE_CODE_PARTIAL_CONTENT: Int = 206
public let MCS_RESPONSE_CODE_BAD: Int = 400

// MARK: - 其它

public let kLength = "length"

