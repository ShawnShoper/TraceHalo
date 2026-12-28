import AppKit
import SwiftUI
import TraceHaloCore
import UniformTypeIdentifiers

enum LargeFilesText {
    static func text(_ key: String, locale: Locale) -> String {
        AppLocalization.string(key, defaultValue: key, locale: locale)
    }
    static func format(_ key: String, locale: Locale, _ arguments: CVarArg...) -> String {
        String(format: text(key, locale: locale), locale: locale, arguments: arguments)
    }
    static func bytes(_ count: UInt64, locale: Locale) -> String {
        Int64(clamping: count).formatted(ByteCountFormatStyle(style: .file).locale(locale))
    }
    static func date(_ value: Date?, locale: Locale) -> String {
        guard let value, value.timeIntervalSince1970.isFinite, value <= Date() else {
            return text("未知", locale: locale)
        }
        return value.formatted(Date.FormatStyle(date: .numeric, time: .omitted).locale(locale))
    }
    static func basis(_ basis: LargeFileTimeBasis) -> String {
        switch basis {
        case .modification: "最近修改"
        case .creation: "创建日期"
        case .lastOpened: "最近打开（系统记录）"
        }
    }
    static func type(_ type: LargeFileTypeFilter) -> String {
        switch type {
        case .all: "全部类型"
        case .video: "视频"
        case .archive: "压缩包"
        case .diskImage: "磁盘镜像"
        case .application: "应用程序"
        case .other: "其他文件"
        }
    }
    static func path(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.path
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        if path.hasPrefix("/Users/demo/") { return "~" + path.dropFirst("/Users/demo".count) }
        return path
    }
}

struct LargeFilesView: View {
    @Environment(\.locale) private var locale
    @State private var viewModel: LargeFilesViewModel
    @State private var showsDetails = false
    @State private var showsIssues = false
    @State private var showsResult = false
    @State private var directoryPanel: NSOpenPanel?
    @State private var customFilter: CustomFilter?
    let onOpenApplication: (URL) -> Void

    private enum CustomFilter: String, Identifiable { case size, days; var id: String { rawValue } }

    init(viewModel: LargeFilesViewModel? = nil, onOpenApplication: @escaping (URL) -> Void = { _ in }) {
        _viewModel = State(initialValue: viewModel ?? LargeFilesViewModel())
        self.onOpenApplication = onOpenApplication
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 960
            VStack(alignment: .leading, spacing: 16) {
                header
                toolbar(wide: wide)
                filters(wide: wide)
                statusLine
                workspace(wide: wide)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(CalmTheme.canvas)
        }
        .foregroundStyle(CalmTheme.primaryText)
        .navigationTitle(t("大文件与旧文件"))
        .sheet(isPresented: $showsDetails) {
            VStack(alignment: .trailing, spacing: 0) {
                Button(t("关闭")) { showsDetails = false }.padding()
                LargeFileInspector(item: viewModel.inspectedItem) { url in
                    showsDetails = false
                    onOpenApplication(url)
                }
            }
            .frame(width: 390, height: 510)
            .background(CalmTheme.surface)
        }
        .sheet(isPresented: $showsIssues) { issuesSheet }
        .sheet(isPresented: $showsResult) { resultSheet }
        .sheet(item: $customFilter) { kind in
            LargeFileNumericSheet(isSize: kind == .size,
                initialValue: kind == .size ? Int(viewModel.filter.minimumSizeBytes / 1_000_000) : viewModel.filter.olderThanDays ?? 180) { value in
                if kind == .size { viewModel.filter.minimumSizeBytes = UInt64(value) * 1_000_000 }
                else { viewModel.filter.olderThanDays = value }
                customFilter = nil
            }
        }
        .sheet(isPresented: Binding(get: { viewModel.pendingReview != nil }, set: {
            if !$0 { viewModel.cancelTrashReview() }
        })) {
            if let review = viewModel.pendingReview {
                LargeFileTrashReviewView(review: review, isPreview: viewModel.isPreview,
                    cancel: viewModel.cancelTrashReview,
                    confirm: { Task { await viewModel.confirmTrash() } })
            }
        }
        .onChange(of: viewModel.operationRevision) { _, _ in showsResult = true }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text(t("大文件与旧文件")).font(.system(size: 28, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text(t("查找文件，查看详情后再整理")).font(.system(size: 14)).foregroundStyle(CalmTheme.secondaryText)
            }
            Spacer(minLength: 8)
            if viewModel.isPreview {
                Text(t("设计预览 · 示例数据")).font(.caption).foregroundStyle(CalmTheme.tertiaryText)
            }
        }
    }

    private func toolbar(wide: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { scopeMenu; scanButton; Spacer(minLength: 8); searchField.frame(width: 280) }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) { scopeMenu; Spacer(minLength: 0); scanButton }
                searchField
            }
        }
        .disabled(viewModel.isTrashing || directoryPanel != nil)
    }

    private var scopeMenu: some View {
        Menu {
            Button(t("常用文件夹")) { viewModel.setRoots(LargeFilesViewModel.defaultRoots()) }
            Button(t("主目录")) {
                viewModel.setRoots([FileScanRoot(url: FileManager.default.homeDirectoryForCurrentUser, name: "主目录")])
            }
            Button(t("选择目录或磁盘…"), action: chooseDirectories)
        } label: {
            Label(scopeTitle, systemImage: "folder")
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 270, alignment: .leading)
        }
        .menuStyle(.borderlessButton)
        .padding(.horizontal, 12).frame(height: 36)
        .background(CalmTheme.surface, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(CalmTheme.hairline))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(t("扫描范围"))
        .help(viewModel.roots.map(\.url.path).joined(separator: "\n"))
    }

    private var scopeTitle: String {
        if viewModel.roots.count == 1 { return t("范围") + ": " + viewModel.roots[0].name }
        if viewModel.roots == LargeFilesViewModel.defaultRoots() || viewModel.isPreview { return t("范围：常用文件夹") }
        return f("范围：%lld 个位置", Int64(viewModel.roots.count))
    }

    private var scanButton: some View {
        Button {
            if viewModel.isScanning { viewModel.cancelScan() } else { viewModel.startScan() }
        } label: {
            Label(t(viewModel.isScanning ? "停止扫描" : viewModel.scanState == .idle ? "开始扫描" : "重新扫描"),
                  systemImage: viewModel.isScanning ? "stop.circle" : "arrow.clockwise")
                .padding(.horizontal, 8).frame(height: 28)
        }
        .disabled(viewModel.isPreview || viewModel.isTrashing)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(CalmTheme.secondaryText)
            TextField(t("搜索文件名或路径"), text: $viewModel.filter.searchText).textFieldStyle(.plain)
            if !viewModel.filter.searchText.isEmpty {
                Button { viewModel.filter.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(t("清除搜索"))
            }
        }
        .padding(.horizontal, 12).frame(height: 36)
        .background(CalmTheme.surface, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(CalmTheme.hairline))
    }

    private func filters(wide: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { sizeMenu; basisMenu; ageMenu; typeMenu; if !wide { locationMenu }; Spacer(minLength: 0) }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) { sizeMenu; basisMenu; Spacer(minLength: 0) }
                HStack(spacing: 8) { ageMenu; typeMenu; if !wide { locationMenu }; Spacer(minLength: 0) }
            }
        }
        .disabled(viewModel.isTrashing)
    }

    private var sizeMenu: some View {
        Menu {
            ForEach([100_000_000, 500_000_000, 1_000_000_000], id: \.self) { size in
                Button("≥ " + LargeFilesText.bytes(UInt64(size), locale: locale)) { viewModel.filter.minimumSizeBytes = UInt64(size) }
            }
            Divider()
            Button(t("自定义大小…")) { customFilter = .size }
        } label: { Text(t("大小") + " ≥ " + LargeFilesText.bytes(viewModel.filter.minimumSizeBytes, locale: locale)) }
        .largeFileFilterControl()
    }

    private var basisMenu: some View {
        Menu {
            ForEach(LargeFileTimeBasis.allCases) { basis in
                Button(t(LargeFilesText.basis(basis))) { viewModel.filter.timeBasis = basis }
            }
        } label: { Text(t(LargeFilesText.basis(viewModel.filter.timeBasis))) }
        .largeFileFilterControl()
        .help(t("未修改不代表未使用；最近打开仅供参考。"))
    }

    private var ageMenu: some View {
        Menu {
            Button(t("不限时间")) { viewModel.filter.olderThanDays = nil }
            ForEach([30, 90, 180, 365], id: \.self) { day in
                Button(f("超过 %lld 天", Int64(day))) { viewModel.filter.olderThanDays = day }
            }
            Divider()
            Button(t("自定义天数…")) { customFilter = .days }
        } label: {
            Text(viewModel.filter.olderThanDays.map { f("超过 %lld 天", Int64($0)) } ?? t("不限时间"))
        }
        .largeFileFilterControl()
    }

    private var typeMenu: some View {
        Menu {
            ForEach(LargeFileTypeFilter.allCases) { type in
                Button(t(LargeFilesText.type(type))) { viewModel.filter.type = type }
            }
        } label: { Text(t(LargeFilesText.type(viewModel.filter.type))) }
        .largeFileFilterControl()
    }

    private var locationMenu: some View {
        Menu {
            Button(t("全部位置")) { viewModel.filter.rootID = nil }
            ForEach(viewModel.roots) { root in
                Button(t(root.name)) { viewModel.filter.rootID = root.id }
            }
        } label: {
            Label(viewModel.roots.first { $0.id == viewModel.filter.rootID }.map { t($0.name) } ?? t("全部位置"), systemImage: "folder")
        }
        .largeFileFilterControl()
    }

    private var statusLine: some View {
        HStack(spacing: 8) {
            if viewModel.isScanning { ProgressView().controlSize(.small).scaleEffect(0.75) }
            Text(statusTitle).lineLimit(2)
            Spacer(minLength: 0)
            if viewModel.trashResult != nil {
                Button(t("查看整理结果")) { showsResult = true }
                    .buttonStyle(.plain).foregroundStyle(CalmTheme.accent)
            }
            if viewModel.issueCount > 0 {
                Button(f("%lld 项未读取", Int64(viewModel.issueCount))) { showsIssues = true }
                    .buttonStyle(.plain).foregroundStyle(CalmTheme.amber)
            }
        }
        .font(.system(size: 12)).foregroundStyle(CalmTheme.secondaryText)
        .frame(minHeight: 18)
        .accessibilityElement(children: .combine)
    }

    private var statusTitle: String {
        switch viewModel.scanState {
        case .idle: t("选择范围后开始扫描，不会自动清理文件。")
        case .scanning: f("扫描中 · 已检查 %lld 项 · 当前显示 %lld 项", Int64(viewModel.visitedCount), Int64(viewModel.visibleItems.count))
        case .complete:
            f(viewModel.issueCount > 0 ? "部分位置未读取 · 显示 %lld / %lld 项" : "扫描完成 · 显示 %lld / %lld 项",
              Int64(viewModel.visibleItems.count), Int64(viewModel.items.count))
        case .cancelled: f("扫描已停止 · 保留 %lld 项结果，扫描未完成", Int64(viewModel.items.count))
        case .limited: f("达到扫描上限 · 保留 %lld 项结果，请缩小范围继续", Int64(viewModel.items.count))
        }
    }

    private func workspace(wide: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if wide { locations.frame(width: 148); Divider() }
                fileList(wide: wide).frame(maxWidth: .infinity, maxHeight: .infinity)
                if wide {
                    Divider()
                    LargeFileInspector(item: viewModel.inspectedItem, onOpenApplication: onOpenApplication)
                        .frame(width: 268)
                        .disabled(viewModel.isTrashing)
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            bottomBar
        }
        .background(CalmTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(CalmTheme.hairline))
    }

    private var locations: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("位置")).font(.system(size: 14, weight: .semibold)).padding(.horizontal, 12).padding(.top, 18)
            ScrollView {
                VStack(spacing: 4) {
                    locationButton(title: t("全部位置"), icon: "folder", id: nil)
                    ForEach(viewModel.roots) { root in
                        locationButton(title: t(root.name), icon: rootSymbol(root), id: root.id)
                    }
                }.padding(.horizontal, 8)
            }
        }
        .disabled(viewModel.isTrashing)
    }

    private func locationButton(title: String, icon: String, id: String?) -> some View {
        Button { viewModel.filter.rootID = id } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: viewModel.filter.rootID == id ? .semibold : .regular))
                .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).frame(height: 34)
                .background(viewModel.filter.rootID == id ? CalmTheme.selectionBackground : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain).accessibilityAddTraits(viewModel.filter.rootID == id ? .isSelected : [])
    }

    private func fileList(wide: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: viewModel.toggleAllVisible) {
                    Image(systemName: viewModel.allVisibleSelected ? "checkmark.square.fill" : viewModel.selectedIDs.isEmpty ? "square" : "minus.square.fill")
                        .foregroundStyle(viewModel.selectedIDs.isEmpty ? CalmTheme.tertiaryText : CalmTheme.accent)
                }.buttonStyle(.plain).frame(width: 18)
                    .disabled(viewModel.isScanning || viewModel.isTrashing || viewModel.selectableItems.isEmpty)
                    .accessibilityLabel(t(viewModel.allVisibleSelected ? "取消全选" : "选择所有显示的文件"))
                Text(t("名称")).frame(maxWidth: .infinity, alignment: .leading)
                Text(t("大小") + " ↓").foregroundStyle(CalmTheme.accent).frame(width: 74, alignment: .trailing)
                if wide { Text(t(LargeFilesText.basis(viewModel.filter.timeBasis))).lineLimit(1).frame(width: 92, alignment: .trailing) }
            }
            .font(.system(size: 12, weight: .semibold)).padding(.horizontal, 14).frame(height: 46)
            Divider()
            if viewModel.visibleItems.isEmpty {
                emptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(viewModel.visibleItems) { item in
                            LargeFileRow(item: item, selected: viewModel.selectedIDs.contains(item.id),
                                inspected: viewModel.inspectedID == item.id, wide: wide,
                                basis: viewModel.filter.timeBasis,
                                disabled: viewModel.isScanning || viewModel.isTrashing,
                                toggle: { viewModel.toggleSelection(item) },
                                inspect: { viewModel.inspectedID = item.id; if !wide { showsDetails = true } },
                                uninstall: { onOpenApplication(item.url) })
                        }
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.text.magnifyingglass").font(.system(size: 34, weight: .light)).foregroundStyle(CalmTheme.tertiaryText)
            Text(t(viewModel.scanState == .idle ? "开始查找大文件" : viewModel.isScanning ? "正在查找文件…" : "没有符合条件的文件"))
                .font(.headline)
            Text(t(viewModel.scanState == .idle ? "选择目录或磁盘，按大小和时间查找。" : "可调整大小、时间、类型或位置筛选。"))
                .font(.system(size: 12)).foregroundStyle(CalmTheme.secondaryText).multilineTextAlignment(.center)
        }.padding(24)
    }

    private var bottomBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { selectionSummary; Spacer(minLength: 12); trashButton }
            VStack(alignment: .leading, spacing: 12) { selectionSummary; HStack { Spacer(); trashButton } }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private var selectionSummary: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 12) {
                Text(viewModel.selectedIDs.isEmpty ? t("尚未选择文件") : f("已选择 %lld 项 · %@", Int64(viewModel.selectedItems.count), LargeFilesText.bytes(viewModel.selectedBytes, locale: locale)))
                    .font(.system(size: 13, weight: .semibold))
                if !viewModel.selectedIDs.isEmpty {
                    Button(t("取消选择"), action: viewModel.clearSelection).buttonStyle(.plain).foregroundStyle(CalmTheme.accent).disabled(viewModel.isTrashing)
                }
            }
            Text(t("移到废纸篓后不会立即释放空间")).font(.system(size: 11)).foregroundStyle(CalmTheme.tertiaryText)
        }
    }

    private var trashButton: some View {
        Button(action: viewModel.requestTrashReview) {
            HStack(spacing: 8) {
                if viewModel.isTrashing { ProgressView().controlSize(.small) }
                Image(systemName: "trash")
                Text(t(viewModel.isTrashing ? "正在移到废纸篓…" : "移到废纸篓…"))
            }.padding(.horizontal, 16).frame(height: 34)
        }
        .buttonStyle(LargeFileTrashButtonStyle())
        .disabled(!viewModel.canReviewTrash)
    }

    private var issuesSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text(t("未读取的位置")).font(.title2.bold()); Spacer(); Button(t("关闭")) { showsIssues = false } }
            Text(t("结果仅包含已成功读取的内容。可以缩小扫描范围，或在系统设置中检查文件访问权限。"))
                .font(.callout).foregroundStyle(CalmTheme.secondaryText)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(viewModel.issues.enumerated()), id: \.offset) { _, issue in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(issue.url.path).font(.system(size: 12, weight: .medium)).textSelection(.enabled)
                            Text(t(issue.reason)).font(.caption).foregroundStyle(CalmTheme.secondaryText)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if viewModel.issueCount > viewModel.issues.count { Text(t("仅显示部分未读取位置。")).font(.caption) }
        }.padding(24).frame(width: 620, height: 440).background(CalmTheme.surface)
    }

    private var resultSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text(t("整理结果")).font(.title2.bold()); Spacer(); Button(t("关闭")) { showsResult = false } }
            if let result = viewModel.trashResult {
                Text(f("已移到废纸篓 %lld 项，未移动 %lld 项。", Int64(result.movedIDs.count), Int64(result.failures.count)))
                if result.cancelled { Text(t("操作已停止，未处理的文件保留原位。")) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(Array(result.failures.enumerated()), id: \.offset) { _, failure in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(failure.itemID).font(.system(size: 12, weight: .medium)).textSelection(.enabled)
                                Text(failure.message).font(.caption).foregroundStyle(CalmTheme.secondaryText)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(t("文件可从废纸篓恢复；此处不会清空废纸篓。")).font(.caption).foregroundStyle(CalmTheme.secondaryText)
            }
        }.padding(24).frame(width: 620, height: 380).background(CalmTheme.surface)
    }

    private func chooseDirectories() {
        guard directoryPanel == nil,
              let owner = NSApplication.shared.windows.first(where: { $0.identifier == TraceHaloWindowIdentity.main }),
              owner.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = t("选择扫描范围")
        panel.message = t("选择要查找文件的目录或磁盘")
        directoryPanel = panel
        Task { @MainActor in
            // Finish menu tracking before attaching the panel. An unowned
            // panel can remain behind the app after returning from Finder.
            await Task.yield()
            NSApplication.shared.activate()
            owner.makeKeyAndOrderFront(nil)
            let response = await panel.beginSheetModal(for: owner)
            directoryPanel = nil
            guard response == .OK else { return }
            viewModel.setRoots(panel.urls.map { FileScanRoot(url: $0, name: $0.lastPathComponent) })
        }
    }

    private func rootSymbol(_ root: FileScanRoot) -> String {
        switch root.url.lastPathComponent {
        case "Downloads": "arrow.down.to.line"
        case "Documents": "doc"
        case "Movies": "film"
        case "Desktop": "desktopcomputer"
        case "Applications": "square.grid.2x2"
        default: "folder"
        }
    }
    private func t(_ key: String) -> String { LargeFilesText.text(key, locale: locale) }
    private func f(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: t(key), locale: locale, arguments: arguments)
    }
}

private struct LargeFileTrashButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isEnabled ? (colorScheme == .dark ? Color.black : Color.white) : CalmTheme.tertiaryText)
            .padding(.vertical, 3)
            .background(isEnabled ? CalmTheme.rose : CalmTheme.controlBackground,
                        in: RoundedRectangle(cornerRadius: 8))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

private struct LargeFileRow: View {
    @Environment(\.locale) private var locale
    let item: LargeFileItem
    let selected: Bool
    let inspected: Bool
    let wide: Bool
    let basis: LargeFileTimeBasis
    let disabled: Bool
    let toggle: () -> Void
    let inspect: () -> Void
    let uninstall: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if item.canTrash {
                Button(action: toggle) {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 16)).foregroundStyle(selected ? CalmTheme.accent : CalmTheme.tertiaryText)
                }.buttonStyle(.plain).frame(width: 18).disabled(disabled)
                    .accessibilityLabel((selected ? t("取消选择") : t("选择")) + " " + item.name)
            } else { Color.clear.frame(width: 18, height: 18).accessibilityHidden(true) }
            LargeFileIcon(item: item).frame(width: 32, height: 36)
            Button(action: inspect) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    Text(LargeFilesText.path(item.url)).font(.system(size: 11)).foregroundStyle(CalmTheme.secondaryText).lineLimit(1).truncationMode(.middle)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(item.url.path)
            if item.kind == .application {
                Button(t("卸载…"), action: uninstall).controlSize(.small).disabled(disabled)
            }
            Text(LargeFilesText.bytes(item.sizeBytes, locale: locale)).font(.system(size: 12)).monospacedDigit().frame(width: 74, alignment: .trailing)
            if wide {
                Text(LargeFilesText.date(item.date(for: basis), locale: locale))
                    .font(.system(size: 11)).foregroundStyle(CalmTheme.secondaryText).monospacedDigit().frame(width: 92, alignment: .trailing)
            }
        }
        .padding(.horizontal, 14).frame(height: 66)
        .background(selected || inspected ? CalmTheme.selectionBackground.opacity(selected ? 1 : 0.45) : .clear)
        .overlay(alignment: .bottom) { Divider().padding(.leading, 14) }
        .accessibilityElement(children: .contain)
    }
    private func t(_ key: String) -> String { LargeFilesText.text(key, locale: locale) }
}

private struct LargeFileIcon: View {
    let item: LargeFileItem
    var body: some View {
        Image(nsImage: image).resizable().interpolation(.high).scaledToFit().accessibilityHidden(true)
    }
    private var image: NSImage {
        if FileManager.default.fileExists(atPath: item.url.path) { return NSWorkspace.shared.icon(forFile: item.url.path) }
        let type = item.kind == .application ? UTType.applicationBundle : UTType(filenameExtension: item.url.pathExtension) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }
}

private struct LargeFileInspector: View {
    @Environment(\.locale) private var locale
    let item: LargeFileItem?
    let onOpenApplication: (URL) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(t("文件详情")).font(.system(size: 14, weight: .semibold))
                if let item {
                    HStack(spacing: 12) {
                        LargeFileIcon(item: item).frame(width: 46, height: 52)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.name).font(.system(size: 16, weight: .semibold)).lineLimit(3).textSelection(.enabled)
                            Text(LargeFilesText.path(item.url)).font(.system(size: 11)).foregroundStyle(CalmTheme.secondaryText).lineLimit(4).textSelection(.enabled)
                        }
                    }
                    Divider()
                    VStack(spacing: 14) {
                        detail("文件大小", LargeFilesText.bytes(item.sizeBytes, locale: locale))
                        detail("磁盘占用", item.allocatedBytes.map { LargeFilesText.bytes($0, locale: locale) } ?? t("未知"))
                        detail("创建日期", LargeFilesText.date(item.creationDate, locale: locale))
                        detail("最近修改", LargeFilesText.date(item.modificationDate, locale: locale))
                        detail("最近打开", LargeFilesText.date(item.lastOpenedDate, locale: locale))
                    }
                    Label(t(item.lastOpenedDate == nil ? "系统未记录最近打开时间" : "最近打开仅供参考，不代表所有访问记录。"), systemImage: "info.circle")
                        .font(.system(size: 11)).foregroundStyle(CalmTheme.tertiaryText).fixedSize(horizontal: false, vertical: true)
                    Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: {
                        Label(t("在 Finder 中显示"), systemImage: "arrow.up.forward.app").frame(maxWidth: .infinity).frame(height: 27)
                    }
                    if item.kind == .application {
                        Button(t("前往应用管理")) { onOpenApplication(item.url) }.frame(maxWidth: .infinity)
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "doc.text.magnifyingglass").font(.system(size: 30, weight: .light))
                        Text(t("选择文件查看详情")).font(.system(size: 13))
                    }.frame(maxWidth: .infinity).padding(.top, 60).foregroundStyle(CalmTheme.tertiaryText)
                }
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func detail(_ name: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(t(name)).foregroundStyle(CalmTheme.secondaryText)
            Spacer(minLength: 4)
            Text(value).multilineTextAlignment(.trailing).monospacedDigit()
        }.font(.system(size: 12))
    }
    private func t(_ key: String) -> String { LargeFilesText.text(key, locale: locale) }
}

private struct LargeFileNumericSheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let isSize: Bool
    let initialValue: Int
    let apply: (Int) -> Void
    @State private var value = ""
    private var parsed: Int? {
        guard let parsed = Int(value), (1...1_000_000).contains(parsed) else { return nil }
        return parsed
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(t(isSize ? "自定义文件大小" : "自定义时间范围")).font(.title2.bold())
            HStack { TextField(t("数值"), text: $value).textFieldStyle(.roundedBorder); Text(t(isSize ? "MB 以上" : "天以上")) }
            Text(t("请输入 1 到 1,000,000 之间的整数。" )).font(.caption).foregroundStyle(CalmTheme.secondaryText)
            HStack { Spacer(); Button(t("取消")) { dismiss() }; Button(t("应用")) { if let parsed { apply(parsed) } }.buttonStyle(.borderedProminent).disabled(parsed == nil).keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 390).onAppear { value = String(initialValue) }
    }
    private func t(_ key: String) -> String { LargeFilesText.text(key, locale: locale) }
}

private struct LargeFileTrashReviewView: View {
    @Environment(\.locale) private var locale
    let review: LargeFilesViewModel.TrashReview
    let isPreview: Bool
    let cancel: () -> Void
    let confirm: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(t("确认移到废纸篓")).font(.title2.bold())
            Text(LargeFilesText.format("将移动 %lld 个文件，共 %@。", locale: locale,
                Int64(review.items.count), LargeFilesText.bytes(LargeFilesViewModel.totalBytes(review.items), locale: locale)))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(review.items) { item in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).font(.system(size: 13, weight: .medium))
                                Text(item.url.path).font(.system(size: 11)).foregroundStyle(CalmTheme.secondaryText).textSelection(.enabled)
                            }
                            Spacer(minLength: 12)
                            Text(LargeFilesText.bytes(item.sizeBytes, locale: locale)).font(.system(size: 12)).monospacedDigit()
                        }
                        Divider()
                    }
                }
            }
            Text(t("文件可从废纸篓恢复；此处不会清空废纸篓。")).font(.caption).foregroundStyle(CalmTheme.secondaryText)
            HStack {
                Spacer()
                Button(t("取消"), action: cancel).keyboardShortcut(.cancelAction)
                Button(t("确认移到废纸篓"), action: confirm).buttonStyle(.borderedProminent).tint(CalmTheme.rose).disabled(isPreview)
            }
        }.padding(24).frame(width: 660, height: 440).background(CalmTheme.surface)
    }
    private func t(_ key: String) -> String { LargeFilesText.text(key, locale: locale) }
}

private extension View {
    func largeFileFilterControl() -> some View {
        self.menuStyle(.borderlessButton).font(.system(size: 12))
            .padding(.horizontal, 12).frame(height: 34)
            .background(CalmTheme.surface, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(CalmTheme.hairline))
            .fixedSize(horizontal: true, vertical: false)
    }
}
