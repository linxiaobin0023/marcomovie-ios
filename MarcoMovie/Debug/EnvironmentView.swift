// MarcoMovie Debug · 环境信息
// 由验证套件迁入：设备/容器/权限相关环境信息汇总，可记录到日志。
// AppLogger 由 Logging 层提供（同名类型），本文件不重复定义。

import Foundation
import SwiftUI
import UIKit

struct EnvironmentView: View {
    @State private var rows: [(String, String)] = []

    var body: some View {
        MMFormPage {
            MMInfoSection {
                ForEach(Array(rows.enumerated()), id: \.offset) { pair in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pair.element.0)
                            .font(.system(size: 12.5))
                            .foregroundColor(MMDesign.textSecondary)
                        Text(pair.element.1)
                            .font(.system(size: 13, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle("环境信息")
        .mmNavigationBar()
        .mmHideTabBar()
        .toolbar {
            Button("刷新并记录") { refresh(logIt: true) }
        }
        .onAppear { refresh(logIt: false) }
    }

    private func refresh(logIt: Bool) {
        var result: [(String, String)] = []
        let device = UIDevice.current
        result.append(("iOS 版本", "\(device.systemName) \(device.systemVersion)"))
        result.append(("设备型号标识", Self.modelIdentifier()))
        result.append(("设备名", device.name))
        result.append(("Bundle ID", Bundle.main.bundleIdentifier ?? "?"))
        result.append(("Bundle 路径", Bundle.main.bundlePath))
        result.append(("Home/容器路径", NSHomeDirectory()))
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? "?"
        result.append(("Documents 路径", docs))

        // LiveContainer guest 身份迹象：容器路径通常含 LiveContainer 或 Data/Application
        let home = NSHomeDirectory()
        let guestHints = ["LiveContainer", "Data/Application", "livecontainer"]
            .filter { home.contains($0) || Bundle.main.bundlePath.contains($0) }
        result.append(("疑似 LiveContainer guest", guestHints.isEmpty ? "无明显迹象" : "是（命中：\(guestHints.joined(separator: ", "))）"))

        // guest 自己声明的后台模式（实际生效与否取决于 host，靠保活实测判定）
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        result.append(("guest 声明的后台模式", modes.isEmpty ? "无" : modes.joined(separator: ", ")))

        if let ats = Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any] {
            result.append(("guest ATS 声明", "\(ats)"))
        } else {
            result.append(("guest ATS 声明", "无"))
        }

        result.append(("本机局域网 IP", DLNAManager.localIPv4() ?? "未获取"))
        result.append(("本地网络权限", "系统无直接查询 API；以 DLNA 扫描是否弹框/能否发现为准"))
        result.append(("电量", KeepAliveManager.shared.batteryText()))

        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let free = attrs[.systemFreeSize] as? NSNumber {
            result.append(("可用存储", String(format: "%.1f GB", free.doubleValue / 1073741824.0)))
        }
        result.append(("时区/语言", "\(TimeZone.current.identifier) / \(Locale.current.identifier)"))
        result.append(("屏幕", "\(Int(UIScreen.main.bounds.width))x\(Int(UIScreen.main.bounds.height)) @\(Int(UIScreen.main.scale))x 最大帧率 \(UIScreen.main.maximumFramesPerSecond)"))

        rows = result
        if logIt {
            for (key, value) in result {
                AppLogger.shared.log("ENV", "\(key)：\(value)")
            }
        }
    }

    private static func modelIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        let identifier = mirror.children.reduce("") { partial, element in
            guard let value = element.value as? Int8, value != 0 else { return partial }
            return partial + String(UnicodeScalar(UInt8(value)))
        }
        return identifier.isEmpty ? UIDevice.current.model : identifier
    }
}
