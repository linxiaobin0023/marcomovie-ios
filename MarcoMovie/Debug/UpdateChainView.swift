// MarcoMovie Debug · 更新链测试
// 由验证套件迁入：livecontainer://install 安装链接与分享文件导入。
// AppLogger / ShareSheet 由 Logging 层提供（同名类型），本文件不重复定义。

import Foundation
import SwiftUI
import UIKit

struct UpdateChainView: View {
    @State private var ipaURLText = ""
    @State private var schemeIndex = 0
    @State private var showShare = false
    @State private var shareItems: [Any] = []

    private let schemes = ["livecontainer", "livecontainer2", "livecontainer3"]

    var body: some View {
        MMFormPage {
            MMInfoSection(title: "livecontainer://install 更新链测试") {
                TextField("测试 IPA 直链 URL（https://…/app.ipa）", text: $ipaURLText)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(.caption, design: .monospaced))
                Picker("LiveContainer 实例", selection: $schemeIndex) {
                    ForEach(Array(schemes.enumerated()), id: \.offset) { pair in
                        Text(pair.element).tag(pair.offset)
                    }
                }
                Button("打开安装链接") { openInstallLink() }
                Text("预期：跳到 LiveContainer 并开始下载安装该 IPA。注意本 App 正在 LiveContainer 里运行，打开自身 host 的 scheme 可能被拦截。若被拦，备选是分享文件导入（下一节）或用第二个 LiveContainer 实例。")
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
            }
            MMInfoSection(title: "备选 · 分享文件导入") {
                Button("分享一个测试文件（测试分享路径）") { shareTestFile() }
                Button("打开 LiveContainer 主界面") { openHostUI() }
            }
            MMInfoSection(title: "使用要点") {
                Text("1. 安装链接能否从 guest 内打开；2. 安装覆盖后本 App 数据（日志文件）是否保留；3. 全程步数与安卓系统安装确认是否等价。结果可在「日志」页查看。")
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
            }
        }
        .navigationTitle("更新链测试")
        .mmNavigationBar()
        .mmHideTabBar()
        .sheet(isPresented: $showShare) {
            ShareSheet(items: shareItems)
        }
    }

    private func openInstallLink() {
        let trimmed = ipaURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            AppLogger.shared.log("UPDATE", "IPA URL 为空，未打开")
            return
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? trimmed
        let link = "\(schemes[schemeIndex])://install?url=\(encoded)"
        guard let url = URL(string: link) else {
            AppLogger.shared.log("UPDATE", "构造链接失败：\(link)")
            return
        }
        AppLogger.shared.log("UPDATE", "打开 \(link)")
        UIApplication.shared.open(url, options: [:]) { success in
            AppLogger.shared.log("UPDATE", "open 结果 success=\(success)")
        }
    }

    private func openHostUI() {
        let link = "\(schemes[schemeIndex])://livecontainer-launch?bundle-name=ui"
        guard let url = URL(string: link) else { return }
        AppLogger.shared.log("UPDATE", "打开 \(link)")
        UIApplication.shared.open(url, options: [:]) { success in
            AppLogger.shared.log("UPDATE", "打开 host 界面结果 success=\(success)")
        }
    }

    private func shareTestFile() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let file = docs.appendingPathComponent("share-test.txt")
        let content = "MarcoMovie share sheet 测试文件\n生成时间：\(Date())\n"
        try? content.write(to: file, atomically: true, encoding: .utf8)
        shareItems = [file]
        showShare = true
        AppLogger.shared.log("UPDATE", "弹出分享面板，文件 \(file.lastPathComponent)（看分享目标里有没有 LiveContainer）")
    }
}
