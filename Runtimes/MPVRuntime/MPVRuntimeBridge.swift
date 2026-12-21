import Foundation
import Libmpv

// MARK: - MPVRuntime 动态插件 C ABI 桥接层
//
// 本文件编译进独立动态框架 MPVRuntime.framework（由宿主按需 dlopen 加载，
// 冷启动不链接、不映射 MPVKit ~27MB 静态库）。
// 所有函数以 @_cdecl 导出为平坦 C ABI，宿主侧无需 import Libmpv、无需维护
// mpv_event/mpv_event_property 结构体内存布局，避免任何跨版本 ABI 漂移。

@_cdecl("mm_mpv_create")
public func mm_mpv_create() -> UnsafeMutableRawPointer? {
    guard let handle = mpv_create() else { return nil }
    return UnsafeMutableRawPointer(handle)
}

@_cdecl("mm_mpv_initialize")
public func mm_mpv_initialize(_ ctx: UnsafeMutableRawPointer?) -> Int32 {
    guard let ctx else { return -1 }
    return mpv_initialize(OpaquePointer(ctx))
}

@_cdecl("mm_mpv_terminate_destroy")
public func mm_mpv_terminate_destroy(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    mpv_terminate_destroy(OpaquePointer(ctx))
}

@_cdecl("mm_mpv_set_option_int64")
public func mm_mpv_set_option_int64(_ ctx: UnsafeMutableRawPointer?,
                                    _ name: UnsafePointer<CChar>?,
                                    _ value: Int64) -> Int32 {
    guard let ctx, let name else { return -1 }
    var v = value
    return mpv_set_option(OpaquePointer(ctx), name, MPV_FORMAT_INT64, &v)
}

@_cdecl("mm_mpv_set_option_string")
public func mm_mpv_set_option_string(_ ctx: UnsafeMutableRawPointer?,
                                     _ name: UnsafePointer<CChar>?,
                                     _ value: UnsafePointer<CChar>?) -> Int32 {
    guard let ctx, let name, let value else { return -1 }
    return mpv_set_option_string(OpaquePointer(ctx), name, value)
}

@_cdecl("mm_mpv_set_property_double")
public func mm_mpv_set_property_double(_ ctx: UnsafeMutableRawPointer?,
                                       _ name: UnsafePointer<CChar>?,
                                       _ value: Double) -> Int32 {
    guard let ctx, let name else { return -1 }
    var v = value
    return mpv_set_property(OpaquePointer(ctx), name, MPV_FORMAT_DOUBLE, &v)
}

@_cdecl("mm_mpv_set_property_flag")
public func mm_mpv_set_property_flag(_ ctx: UnsafeMutableRawPointer?,
                                     _ name: UnsafePointer<CChar>?,
                                     _ flag: Int32) -> Int32 {
    guard let ctx, let name else { return -1 }
    var v = flag
    return mpv_set_property(OpaquePointer(ctx), name, MPV_FORMAT_FLAG, &v)
}

@_cdecl("mm_mpv_set_property_string")
public func mm_mpv_set_property_string(_ ctx: UnsafeMutableRawPointer?,
                                       _ name: UnsafePointer<CChar>?,
                                       _ value: UnsafePointer<CChar>?) -> Int32 {
    guard let ctx, let name, let value else { return -1 }
    return mpv_set_property_string(OpaquePointer(ctx), name, value)
}

@_cdecl("mm_mpv_get_property_string")
public func mm_mpv_get_property_string(_ ctx: UnsafeMutableRawPointer?,
                                       _ name: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let ctx, let name else { return nil }
    return mpv_get_property_string(OpaquePointer(ctx), name)
}

@_cdecl("mm_mpv_get_property_int64")
public func mm_mpv_get_property_int64(_ ctx: UnsafeMutableRawPointer?,
                                      _ name: UnsafePointer<CChar>?,
                                      _ outVal: UnsafeMutablePointer<Int64>?) -> Int32 {
    guard let ctx, let name, let outVal else { return -1 }
    var v: Int64 = 0
    let rc = mpv_get_property(OpaquePointer(ctx), name, MPV_FORMAT_INT64, &v)
    if rc >= 0 { outVal.pointee = v }
    return rc
}

@_cdecl("mm_mpv_free")
public func mm_mpv_free(_ ptr: UnsafeMutableRawPointer?) {
    guard let ptr else { return }
    mpv_free(ptr)
}

@_cdecl("mm_mpv_request_log_messages")
public func mm_mpv_request_log_messages(_ ctx: UnsafeMutableRawPointer?,
                                        _ level: UnsafePointer<CChar>?) -> Int32 {
    guard let ctx, let level else { return -1 }
    return mpv_request_log_messages(OpaquePointer(ctx), level)
}

@_cdecl("mm_mpv_set_wakeup_callback")
public func mm_mpv_set_wakeup_callback(
    _ ctx: UnsafeMutableRawPointer?,
    _ cb: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?,
    _ userdata: UnsafeMutableRawPointer?
) {
    guard let ctx else { return }
    mpv_set_wakeup_callback(OpaquePointer(ctx), cb, userdata)
}

/// formatKind: 1 = MPV_FORMAT_FLAG, 2 = MPV_FORMAT_DOUBLE, 3 = MPV_FORMAT_INT64
@_cdecl("mm_mpv_observe_property")
public func mm_mpv_observe_property(_ ctx: UnsafeMutableRawPointer?,
                                    _ replyUserdata: UInt64,
                                    _ name: UnsafePointer<CChar>?,
                                    _ formatKind: Int32) -> Int32 {
    guard let ctx, let name else { return -1 }
    let format: mpv_format
    switch formatKind {
    case 1: format = MPV_FORMAT_FLAG
    case 3: format = MPV_FORMAT_INT64
    default: format = MPV_FORMAT_DOUBLE
    }
    return mpv_observe_property(OpaquePointer(ctx), replyUserdata, name, format)
}

@_cdecl("mm_mpv_command")
public func mm_mpv_command(_ ctx: UnsafeMutableRawPointer?,
                           _ args: UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32 {
    guard let ctx, let args else { return -1 }
    return mpv_command(OpaquePointer(ctx), args)
}

@_cdecl("mm_mpv_error_string")
public func mm_mpv_error_string(_ code: Int32) -> UnsafePointer<CChar>? {
    mpv_error_string(code)
}

/// 轮询单个事件（非阻塞 timeout=0）。
/// 返回 1 表示收到有效事件（调用方继续循环），返回 0 表示队列已空（MPV_EVENT_NONE）。
///
/// outKind 约定：
/// - 0: 其他事件（忽略，继续轮询）
/// - 1: PROPERTY_CHANGE（outReplyUserdata=id, outFormatKind=1 FLAG / 2 DOUBLE / 3 INT64, outIntVal/outDoubleVal/outInt64Val）
/// - 2: FILE_LOADED
/// - 3: PLAYBACK_RESTART
/// - 4: END_FILE（outIntVal=1 EOF / 2 ERROR / 0 other, outFormatKind=endFile.error）
/// - 5: LOG_MESSAGE（outStrVal=log.text，有效期至下次 poll）
@_cdecl("mm_mpv_poll_event")
public func mm_mpv_poll_event(
    _ ctx: UnsafeMutableRawPointer?,
    _ outKind: UnsafeMutablePointer<Int32>?,
    _ outReplyUserdata: UnsafeMutablePointer<UInt64>?,
    _ outFormatKind: UnsafeMutablePointer<Int32>?,
    _ outIntVal: UnsafeMutablePointer<Int32>?,
    _ outDoubleVal: UnsafeMutablePointer<Double>?,
    _ outInt64Val: UnsafeMutablePointer<Int64>?,
    _ outStrVal: UnsafeMutablePointer<UnsafePointer<CChar>?>?
) -> Int32 {
    guard let ctx, let evPtr = mpv_wait_event(OpaquePointer(ctx), 0) else { return 0 }
    let event = evPtr.pointee
    if event.event_id == MPV_EVENT_NONE { return 0 }

    outKind?.pointee = 0
    outReplyUserdata?.pointee = event.reply_userdata
    outFormatKind?.pointee = 0
    outIntVal?.pointee = 0
    outDoubleVal?.pointee = 0
    outInt64Val?.pointee = 0
    outStrVal?.pointee = nil

    switch event.event_id {
    case MPV_EVENT_PROPERTY_CHANGE:
        guard let data = event.data else { return 1 }
        let prop = data.assumingMemoryBound(to: mpv_event_property.self).pointee
        guard prop.format != MPV_FORMAT_NONE, let value = prop.data else { return 1 }
        outKind?.pointee = 1
        if prop.format == MPV_FORMAT_FLAG {
            outFormatKind?.pointee = 1
            outIntVal?.pointee = value.assumingMemoryBound(to: Int32.self).pointee
        } else if prop.format == MPV_FORMAT_DOUBLE {
            outFormatKind?.pointee = 2
            outDoubleVal?.pointee = value.assumingMemoryBound(to: Double.self).pointee
        } else if prop.format == MPV_FORMAT_INT64 {
            outFormatKind?.pointee = 3
            outInt64Val?.pointee = value.assumingMemoryBound(to: Int64.self).pointee
        }
    case MPV_EVENT_FILE_LOADED:
        outKind?.pointee = 2
    case MPV_EVENT_PLAYBACK_RESTART:
        outKind?.pointee = 3
    case MPV_EVENT_END_FILE:
        guard let data = event.data else { return 1 }
        let endFile = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
        outKind?.pointee = 4
        outFormatKind?.pointee = endFile.error
        switch endFile.reason {
        case MPV_END_FILE_REASON_EOF:
            outIntVal?.pointee = 1
        case MPV_END_FILE_REASON_ERROR:
            outIntVal?.pointee = 2
        default:
            outIntVal?.pointee = 0
        }
    case MPV_EVENT_LOG_MESSAGE:
        guard let data = event.data else { return 1 }
        let log = data.assumingMemoryBound(to: mpv_event_log_message.self).pointee
        outKind?.pointee = 5
        outStrVal?.pointee = log.text
    default:
        outKind?.pointee = 0
    }
    return 1
}
