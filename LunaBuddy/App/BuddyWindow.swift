import AppKit
import SwiftUI

struct BuddyWindow: View {
    @Bindable var model: BuddyModel
    @State private var confirmImport = false
    @State private var confirmClose = false
    @State private var confirmDrop = false
    @State private var showHistory = false

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                header
                Divider()
                if model.step == .scan {
                    stepContent.frame(maxHeight: .infinity, alignment: .top)
                } else {
                    ScrollView { stepContent }
                }
                Divider()
                footer
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification).receive(on: RunLoop.main)) { notification in
            if let root = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                model.volumeDidUnmount(at: root)
            }
        }
        .sheet(item: $model.removalPreview) { preview in removalSheet(preview) }
        .sheet(isPresented: $showHistory) { historySheet }
        .confirmationDialog("导入到系统照片图库？", isPresented: $confirmImport, titleVisibility: .visible) {
            Button("导入 \(model.stagedCount) 项", action: model.importPrepared)
            Button("取消", role: .cancel) {}
        } message: {
            Text("Photos 会保存自己的副本。整批入库并确认后，Luna Buddy 才清理待导入目录。这一步不会删除设备文件。")
        }
        .confirmationDialog("结束这个批次？", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("结束并保留设备文件", action: model.close)
            Button("取消", role: .cancel) {}
        } message: {
            Text("不会删除剩余设备文件。未确认的入库记录和暂存文件将保留，App 不会自动重试，避免重复导入。")
        }
        .confirmationDialog("跳过本批尚未准备好的文件？", isPresented: $confirmDrop, titleVisibility: .visible) {
            Button("跳过并继续", action: model.continueWithPrepared)
            Button("取消", role: .cancel) {}
        } message: {
            Text("这些文件仍留在 Luna 上，也不会进入本批删除清单。")
        }
    }

    private var stepContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let error = model.error { banner(error, icon: "exclamationmark.triangle", color: .orange) }
            if let notice = model.notice { banner(notice, icon: "info.circle", color: .accentColor) }
            if model.engine == nil {
                Text("为避免重复导入或误删，App 已停在此处。请检查 Application Support 中的 Luna Buddy 导入台账。")
                    .foregroundStyle(.secondary)
            } else {
                switch model.step {
                case .device: deviceContent
                case .scan: scanContent
                case .prepare: prepareContent
                case .photos: photosContent
                case .delete: deleteContent
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 30)
        .padding(.vertical, 20)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 11) {
                Image(systemName: "moon.stars.fill")
                    .font(.system(size: 25, weight: .medium))
                    .foregroundStyle(.tint)
                    .frame(width: 42, height: 42)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Luna Buddy").font(.title3.weight(.semibold))
                    Text("LUNA ULTRA · 本地导入").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 5) {
                ForEach(BuddyModel.Step.allCases) { step in
                    HStack(spacing: 10) {
                        ZStack {
                            Circle().fill(step == model.step ? Color.accentColor : Color.secondary.opacity(0.12))
                            if step.rawValue < model.step.rawValue {
                                Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                            } else {
                                Text("\(step.rawValue)").font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(step == model.step ? .white : .secondary)
                            }
                        }
                        .frame(width: 23, height: 23)
                        Text(step.title).font(.callout.weight(step == model.step ? .semibold : .regular))
                        Spacer(minLength: 0)
                    }
                    .padding(8)
                    .background(step == model.step ? Color.accentColor.opacity(0.11) : .clear,
                                in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityAddTraits(step == model.step ? [.isSelected] : [])
                }
            }
            Spacer()
            Button { showHistory = true } label: {
                Label("导入记录", systemImage: "clock.arrow.circlepath")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 9)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: model.volume == nil ? "externaldrive" : "externaldrive.fill")
                    .foregroundStyle(model.volume == nil ? Color.secondary : Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.volume?.name ?? "未选择设备").font(.callout.weight(.medium))
                    Text(model.volume?.root.path ?? "使用 USB 连接 Luna 后刷新")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if model.volume != nil {
                    Spacer(minLength: 0)
                    Button(action: model.ejectDevice) { Image(systemName: "eject") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("弹出设备")
                        .help("弹出设备")
                        .disabled(!model.canEjectDevice)
                }
            }
            .padding(9)
        }
        .padding(18)
        .frame(width: 225)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("第 \(model.step.rawValue) 步 / 共 5 步")
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(Color.accentColor)
            Text(model.step.title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 30)
        .padding(.vertical, 23)
    }

    private var subtitle: String {
        switch model.step {
        case .device: "从 Luna 的 USB 存储读取照片和视频，无需修改相机目录。"
        case .scan: "点击素材查看设备原件。只有勾选的文件才会进入本批。"
        case .prepare: "照片原样复制，视频使用 Mac 的媒体引擎转码。不会改动设备文件。"
        case .photos: "导入目标：系统照片图库。确认入库后，才清理本批待导入目录。"
        case .delete: "已完成入库。可以保留设备文件，或确认永久删除本批列出的文件。"
        }
    }

    @ViewBuilder private var deviceContent: some View {
        if model.volumes.isEmpty {
            emptyState("尚未找到 Luna Ultra", hint: "请用 USB 连接相机，切换为可在 Finder 中打开的存储模式，然后点击「刷新设备」。",
                       icon: "externaldrive.badge.questionmark")
        } else {
            group("可导入设备") {
                ForEach(model.volumes) { volume in
                    HStack(spacing: 12) {
                        Image(systemName: "externaldrive.fill").foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Luna Ultra · \(volume.name)").font(.headline)
                            Text(volume.root.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("选择并扫描") { model.connect(volume) }
                            .buttonStyle(.borderedProminent).disabled(model.busy)
                    }
                    .padding(12)
                }
            }
        }
    }

    @ViewBuilder private var scanContent: some View {
        if let report = model.report {
            HStack(spacing: 10) {
                metric("未处理", "\(report.candidates.count) 项")
                metric("已在台账", "\(report.alreadyRecorded) 项")
                metric("不参与导入", "\(report.ignored) 项")
            }
            if report.candidates.isEmpty {
                emptyState("没有新增素材", hint: "已在台账中的文件不会重复导入。", icon: "checkmark.circle")
            } else if let loader = model.previewLoader {
                HStack(alignment: .top, spacing: 12) {
                    scanList(report.candidates, loader: loader)
                        .frame(minWidth: 200, idealWidth: 245, maxWidth: 290)
                    scanPreview(loader)
                        .frame(minWidth: 220, maxWidth: .infinity, maxHeight: .infinity)
                        .padding(10)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                }
            }
        } else if !model.busy {
            if model.previewVolumeUnavailable {
                emptyState("设备已断开", hint: "重新连接 Luna 后，请重新扫描。", icon: "externaldrive.badge.questionmark")
            } else {
                emptyState("尚无扫描结果", hint: "请检查连接后重新扫描。", icon: "arrow.clockwise")
            }
        }
    }

    private func scanList(_ items: [ScannedMedia], loader: MediaPreviewLoader) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("选择素材").font(.headline)
                Spacer(minLength: 4)
                Button("全选") { model.selection = Set(items.map(\.id)) }
                Button("清空") { model.selection = [] }
            }
            .controlSize(.small)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(items) { item in
                        let source = model.previewSource(for: item)
                        let isPreviewed = source != nil && source == model.previewed
                        HStack(spacing: 6) {
                            Toggle(isOn: Binding(get: { model.selection.contains(item.id) }, set: { enabled in
                                if enabled { model.selection.insert(item.id) } else { model.selection.remove(item.id) }
                            })) { Text("导入 \(item.source.name)") }
                                .labelsHidden().toggleStyle(.checkbox)
                            Button { model.inspect(item) } label: {
                                HStack(spacing: 6) {
                                    MediaThumbnailView(kind: item.kind, source: source, loader: loader).id(source)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.source.name).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                                        Text(bytes(item.source.size)).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("预览 \(item.source.name)")
                            .accessibilityAddTraits(isPreviewed ? [.isSelected] : [])
                            .help(item.source.name)
                            .disabled(source == nil)
                        }
                        .padding(.horizontal, 7).padding(.vertical, 5)
                        .background(isPreviewed ? Color.accentColor.opacity(0.14) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(3)
            }
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        }
        .disabled(model.busy)
    }

    @ViewBuilder private func scanPreview(_ loader: MediaPreviewLoader) -> some View {
        if model.previewVolumeUnavailable {
            ContentUnavailableView("设备已断开", systemImage: "externaldrive.badge.questionmark",
                                   description: Text("重新连接 Luna 后，请重新扫描。"))
        } else if model.needsRescan, !model.busy {
            ContentUnavailableView("需要重新扫描", systemImage: "arrow.clockwise",
                                   description: Text("扫描成功后才能继续。"))
        } else if let source = model.previewed {
            MediaPreviewView(source: source, loader: loader) { player in
                model.attachPreviewPlayer(player, to: source)
            } onVolumeUnavailable: {
                guard model.previewed == source else { return }
                model.previewVolumeDidUnmount(at: source.volume.root)
            }
            .id(source)
        } else {
            ContentUnavailableView("预览原件", systemImage: "photo.on.rectangle",
                                   description: Text("点击左侧素材查看，不会改变勾选。"))
        }
    }

    @ViewBuilder private var prepareContent: some View {
        if let batch = model.batch {
            batchRows(batch)
            if !model.connectedToBatch {
                banner("重新连接此批次使用的 Luna 后，才能继续准备。", icon: "externaldrive", color: .orange)
            }
        } else {
            HStack(spacing: 10) {
                metric("素材", "\(model.chosen.count) 项")
                metric("原文件大小", bytes(model.selectedSize))
                metric("建议预留空间", bytes(model.estimatedSpace))
            }
            group("本次准备") {
                ForEach(model.chosen) { item in mediaRow(item.source, kind: item.kind).padding(12) }
            }
        }
        Text("支持普通 SDR、HLG 和 Dolby Vision 8.4 视频。转码保留原始色彩、帧率、拍摄时间与音频。")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var photosContent: some View {
        if let batch = model.batch { batchRows(batch) }
        if model.pendingCount > 0 {
            banner("有 \(model.pendingCount) 项入库结果不明。可重新核对，但不会自动重新导入或删除设备原件。",
                   icon: "exclamationmark.circle", color: .orange)
        }
        if model.batch?.fullyImported == true {
            banner("所有项目均已入库；仍需核对图库并清理待导入目录。", icon: "photo.on.rectangle", color: .accentColor)
        }
        Text("如果 macOS 询问权限，请授予 Luna Buddy 照片图库的完整访问权限，这样 App 才能核验是否入库。")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var deleteContent: some View {
        if let batch = model.batch { batchRows(batch) }
        if model.batch?.hasDeletionWork == true {
            if !model.connectedToBatch {
                banner("确认删除前，请重新连接创建此批次的 Luna 并刷新设备。", icon: "externaldrive", color: .orange)
            }
            banner("Photos 中只保留转码视频。设备原视频永久删除后，不能用转码版恢复 Insta360 Studio 的原片后期能力。",
                   icon: "exclamationmark.shield", color: .orange)
        } else {
            banner("本批次已完成设备清理。", icon: "checkmark.circle", color: .accentColor)
        }
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if model.busy {
                if let progress = model.progress {
                    ProgressView(value: progress).frame(width: 105).accessibilityLabel("当前文件进度")
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(model.activity).lineLimit(1).truncationMode(.middle).font(.callout).foregroundStyle(.secondary)
                Spacer()
                if model.canCancel { Button("停止", action: model.cancel) }
            } else if model.engine != nil {
                switch model.step {
                case .device:
                    Spacer()
                    Button("刷新设备", action: model.refreshDevices).buttonStyle(.borderedProminent)
                case .scan:
                    Button("切换设备", action: model.disconnectSelection)
                    Button("重新扫描", action: model.scan)
                    Spacer()
                    Text("已选 \(model.chosen.count) 项").font(.callout).foregroundStyle(.secondary)
                    Button("继续", action: model.review).buttonStyle(.borderedProminent).disabled(!model.canReviewSelection)
                case .prepare:
                    if model.batch == nil {
                        Button("返回选择", action: model.backToScan)
                    } else {
                        Button("结束批次") { confirmClose = true }
                        if !model.connectedToBatch { Button("刷新设备", action: model.refreshDevices) }
                        if model.stagedCount > 0 && model.unpreparedCount > 0 {
                            Button("跳过未准备项") { confirmDrop = true }
                        }
                    }
                    Spacer()
                    Button(model.batch == nil ? "确认并准备" : "继续准备", action: model.prepare)
                        .buttonStyle(.borderedProminent).disabled(model.volume == nil)
                case .photos:
                    Button("结束批次") { confirmClose = true }
                    if !model.connectedToBatch { Button("刷新设备", action: model.refreshDevices) }
                    if let staged = model.stagedURL, FileManager.default.fileExists(atPath: staged.path) {
                        Button("显示待导入目录") { NSWorkspace.shared.open(staged) }
                    }
                    Spacer()
                    if model.pendingCount > 0 || model.batch?.fullyImported == true {
                        Button("核对入库结果", action: model.reconcile)
                    }
                    if model.stagedCount > 0 {
                        Button("确认导入…") { confirmImport = true }.buttonStyle(.borderedProminent)
                    }
                case .delete:
                    if model.batch?.hasDeletionWork == true {
                        Button("保留剩余设备文件", action: model.close)
                        Spacer()
                        if !model.connectedToBatch { Button("刷新设备", action: model.refreshDevices) }
                        Button("查看删除清单…", action: model.previewRemoval)
                            .buttonStyle(.borderedProminent).disabled(!model.connectedToBatch)
                    } else {
                        if !model.connectedToBatch { Button("刷新设备", action: model.refreshDevices) }
                        Spacer()
                        Button("完成", action: model.close).buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(.horizontal, 30)
        .frame(height: 57)
    }

    private func removalSheet(_ preview: RemovalPreview) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("永久删除 Luna 上的文件？").font(.title2.weight(.semibold))
            Text("目标：\(preview.volume.name) · \(preview.volume.root.path)")
                .foregroundStyle(.secondary)
            banner("不会删除 Photos 中的副本。转码视频不能用于恢复 Insta360 Studio 的原片素材。",
                   icon: "exclamationmark.triangle", color: .orange)
            Text("\(preview.entries.filter { !$0.isProxy }.count) 个原件 · \(preview.entries.filter(\.isProxy).count) 个配对代理 · \(bytes(preview.entries.reduce(0) { $0 + $1.stamp.size }))")
                .font(.headline)
            ScrollView {
                group(nil) {
                    ForEach(preview.entries) { entry in
                        HStack {
                            Text(entry.stamp.name).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(entry.isProxy ? "配对代理" : "设备原件").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(9)
                    }
                }
            }
            .frame(maxHeight: 250)
            HStack {
                Spacer()
                Button("取消") { model.removalPreview = nil }.keyboardShortcut(.cancelAction)
                Button("永久删除", role: .destructive) { model.delete(preview) }
                    .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .frame(width: 590)
    }

    private var historySheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导入记录").font(.title2.weight(.semibold))
            if model.history.isEmpty {
                emptyState("还没有批次", hint: "确认准备后，App 会逐项记录状态。", icon: "tray")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        ForEach(model.history.reversed()) { batch in
                            Text("\(batch.volumeName) · \(batch.closed ? "已结束" : "进行中") · \(batch.id.uuidString.prefix(8))")
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                            batchRows(batch)
                        }
                    }
                }
            }
            HStack {
                if let root = model.engine?.store.root {
                    Button("在 Finder 中显示台账") { NSWorkspace.shared.open(root) }
                }
                Spacer()
                Button("关闭") { showHistory = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(23)
        .frame(width: 610, height: 480)
    }

    private func batchRows(_ batch: ImportBatch) -> some View {
        group("批次文件 · \(batch.items.count) 项") {
            ForEach(batch.items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        mediaRow(item.source, kind: item.kind, outputSize: item.outputSize)
                        Text(status(item, batchClosed: batch.closed)).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                    if let problem = item.problem {
                        Text(problem).font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(11)
            }
        }
    }

    private func status(_ item: BatchItem, batchClosed: Bool) -> String {
        if item.removalComplete { return "已清理" }
        if item.original == .deleted { return "原件已清理" }
        if item.original == .pending { return "待核对清理结果" }
        switch item.phase {
        case .unprepared: return item.problem == nil ? "待准备" : "准备未完成"
        case .prepared: return "待导入"
        case .pending: return "待核对"
        case .imported: return batchClosed ? "已入库 · 保留设备文件" : "已入库"
        }
    }

    private func group<Content: View>(_ title: String?, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title { Text(title).font(.headline).accessibilityAddTraits(.isHeader) }
            VStack(alignment: .leading, spacing: 1, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func mediaRow(_ stamp: FileStamp, kind: MediaKind, outputSize: Int64? = nil) -> some View {
        let original = bytes(stamp.size)
        let output = outputSize.map { bytes($0) }
        return HStack(spacing: 9) {
            Image(systemName: kind == .photo ? "photo" : "film").foregroundStyle(.secondary).frame(width: 19)
                .accessibilityHidden(true)
            Text(stamp.name).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 5)
            Text("\(original) → \(output ?? "—")")
                .accessibilityLabel("原始大小 \(original)，成品大小 \(output ?? "未知")")
                .help("原始大小 → 成品大小")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
    }

    private func banner(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(11)
            .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
    }

    private func emptyState(_ title: String, hint: String, icon: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 33)).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            Text(title).font(.title3.weight(.semibold))
            Text(hint).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 45)
        .padding(.horizontal, 18)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }

    private func bytes(_ size: Int64) -> String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
}
