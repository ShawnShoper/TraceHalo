import AppKit
import Foundation
import SwiftUI
import XCTest
import TraceHaloCore
@testable import TraceHaloApp

final class LargeFilesRenderingTests: XCTestCase {
    @MainActor
    func testLargeFilesRootRendersSelectedLayoutInBothLanguagesAndCompactWidth() async throws {
        let targets: [(String, CGSize, String, ColorScheme)] = [
            ("large-files-zh-light", CGSize(width: 1320, height: 840), "zh-Hans", .light),
            ("large-files-zh-compact", CGSize(width: 720, height: 840), "zh-Hans", .light),
            ("large-files-en-dark", CGSize(width: 1320, height: 840), "en", .dark)
        ]
        for (name, size, language, appearance) in targets {
            let files = LargeFilesViewModel.previewFixture()
            let model = AppModel(largeFilesViewModel: files)
            await model.refreshAll()
            let router = AppNavigationRouter(destination: .largeFiles)
            let view = RootView()
                .environment(model)
                .environment(router)
                .environment(\.locale, Locale(identifier: language))
                .preferredColorScheme(appearance)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer {
                window.contentView = nil
                window.close()
            }
            window.appearance = NSAppearance(named: appearance == .light ? .aqua : .darkAqua)
            window.contentView = host
            window.orderOut(nil)
            await InMemoryHostingRenderer.settleUI(host, milliseconds: 90)
            let data = try InMemoryHostingRenderer.bitmapData(for: host)
            XCTAssertFalse(data.isEmpty)
            XCTAssertEqual(router.destination, .largeFiles)
            XCTAssertEqual(files.visibleItems.count, 6)
            XCTAssertEqual(files.selectedItems.first?.name, "归档备份.zip")
            XCTAssertFalse(files.isScanning)
            if let output = ProcessInfo.processInfo.environment["TRACEHALO_LARGE_FILES_SNAPSHOT_OUTPUT"] {
                let folder = URL(fileURLWithPath: output, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: folder.appendingPathComponent(name + ".png"))
            }
        }
    }

    func testLargeFilesCriticalTextAndPlaceholderContractsResolveInBothLanguages() {
        let keys = [
            "大文件与旧文件", "查找文件，查看详情后再整理", "常用文件夹",
            "最近打开（系统记录）", "选择目录或磁盘…", "确认移到废纸篓",
            "已选择 %lld 项 · %@", "部分位置未读取 · 显示 %lld / %lld 项",
            "文件可从废纸篓恢复；此处不会清空废纸篓。"
        ]
        for key in keys {
            let english = LargeFilesText.text(key, locale: Locale(identifier: "en"))
            let chinese = LargeFilesText.text(key, locale: Locale(identifier: "zh-Hans"))
            XCTAssertNotEqual(english, key, "Missing English translation: \(key)")
            XCTAssertEqual(chinese, key)
            XCTAssertEqual(english.components(separatedBy: "%lld").count, key.components(separatedBy: "%lld").count)
            XCTAssertEqual(english.components(separatedBy: "%@").count, key.components(separatedBy: "%@").count)
        }
        XCTAssertEqual(LargeFilesText.text("sidebar.title.largeFiles", locale: Locale(identifier: "en")), "Large & Old Files")
        XCTAssertEqual(LargeFilesText.text("sidebar.title.largeFiles", locale: Locale(identifier: "zh-Hans")), "大文件与旧文件")
    }
}
