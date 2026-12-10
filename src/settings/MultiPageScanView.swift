import SwiftUI
import UniformTypeIdentifiers

private extension ScanMode {
    var label: String {
        switch self {
        case .grayscale: return "灰度"
        case .color: return "彩色"
        case .blackAndWhite: return "黑白文稿"
        }
    }
}

@MainActor
struct MultiPageScanView: View {
    @ObservedObject var model: MultiPageScanModel

    var body: some View {
        VStack(spacing: 0) {
            captureControls
            Divider()
            HSplitView {
                pageList
                    .frame(minWidth: 175, idealWidth: 205, maxWidth: 245)
                preview
                    .frame(minWidth: 365, maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .underPageBackgroundColor))
            }
            Divider()
            HStack(spacing: 10) {
                if model.busy { ProgressView().controlSize(.small) }
                if !model.feedback.isEmpty {
                    Text(model.feedback)
                        .font(.subheadline)
                        .foregroundStyle(model.hasError ? Color.red : Color.secondary)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                Spacer()
                Button("导出 PDF…", action: chooseDestination)
                    .disabled(model.busy || model.pages.isEmpty)
                if model.isScanning {
                    Button("取消扫描", action: model.cancelScan)
                        .disabled(model.isCanceling)
                } else {
                    Button(model.pages.isEmpty ? "扫描一页" : "扫描下一页") {
                        Task { await model.scan() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(minWidth: 680, minHeight: 450)
        .onDisappear { model.cancelScan() }
        .onChange(of: model.selection) {
            model.cropping = false
            model.cropDraft = nil
        }
    }

    private var captureControls: some View {
        HStack(spacing: 16) {
            Picker("色彩", selection: $model.mode) {
                ForEach(ScanMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .fixedSize()
            Picker("分辨率", selection: $model.dpi) {
                ForEach(resolutions, id: \.self) { dpi in
                    Text(scanResolutionLabel(dpi)).tag(dpi)
                }
            }
            .fixedSize()
            if model.mode == .blackAndWhite {
                Stepper("黑白阈值 \(model.threshold)", value: $model.threshold, in: 0...255)
                    .fixedSize()
            }
            Spacer()
        }
        .disabled(model.busy)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var pageList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("已扫描")
                    .fontWeight(.semibold)
                Spacer()
                Text("\(model.pages.count) 页").monospacedDigit()
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            List(selection: $model.selection) {
                ForEach(Array(model.pages.enumerated()), id: \.element.id) { index, page in
                    HStack(spacing: 12) {
                        Image(decorative: page.thumbnail, scale: 1)
                            .resizable()
                            .aspectRatio(210.0 / 297.0, contentMode: .fit)
                            .frame(width: 38, height: 50)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("第 \(index + 1) 页")
                            Text("\(page.mode.label) · \(scanResolutionLabel(page.dpi))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                    .tag(page.id)
                }
            }
            .listStyle(.sidebar)
            .accessibilityLabel("已扫描的页")
            Divider()
            HStack {
                Button(action: { model.moveSelection(by: -1) }) {
                    Image(systemName: "arrow.up")
                }
                .help("上移所选页")
                .accessibilityLabel("上移所选页")
                .disabled(!model.canMove(by: -1))
                Button(action: { model.moveSelection(by: 1) }) {
                    Image(systemName: "arrow.down")
                }
                .help("下移所选页")
                .accessibilityLabel("下移所选页")
                .disabled(!model.canMove(by: 1))
                Spacer()
                Button(action: model.deleteSelection) {
                    Image(systemName: "trash")
                }
                .help("删除所选页")
                .accessibilityLabel("删除所选页")
                .disabled(model.busy || model.selectedIndex == nil)
            }
            .padding(9)
        }
    }

    @ViewBuilder private var preview: some View {
        if let index = model.selectedIndex {
            let page = model.pages[index]
            VStack(spacing: 0) {
                HStack {
                    Text(model.cropping ? "拖选要保留的区域" : "第 \(index + 1) 页")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(model.cropping ? "取消裁剪" : "裁剪…") {
                        model.cropping.toggle()
                        model.cropDraft = nil
                    }
                    Button("恢复整页") { model.clearCrop() }
                        .disabled(page.crop == nil)
                }
                .disabled(model.busy)
                .padding(12)
                GeometryReader { geometry in
                    let width = min(geometry.size.width, geometry.size.height * 210 / 297)
                    let paper = CGSize(width: width, height: width * 297 / 210)
                    ZStack {
                        Image(decorative: page.thumbnail, scale: 1)
                            .resizable()
                        if let crop = model.cropDraft ?? page.crop {
                            let rect = CGRect(x: crop.minX * paper.width, y: crop.minY * paper.height,
                                              width: crop.width * paper.width, height: crop.height * paper.height)
                            Path { path in
                                path.addRect(CGRect(origin: .zero, size: paper))
                                path.addRect(rect)
                            }
                            .fill(.black.opacity(0.52), style: FillStyle(eoFill: true))
                            Path { $0.addRect(rect) }.stroke(.white, lineWidth: 1)
                        }
                    }
                    .frame(width: paper.width, height: paper.height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            guard model.cropping, !model.busy, paper.width > 0 else { return }
                            model.cropDraft = cropRect(drag.startLocation, drag.location, on: paper)
                        }
                        .onEnded { _ in
                            if model.cropping { model.finishCrop() }
                        })
                    .accessibilityLabel("第 \(index + 1) 页预览")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding([.horizontal, .bottom], 16)
            }
        } else if model.pages.isEmpty {
            ContentUnavailableView("放入原稿", systemImage: "scanner",
                                   description: Text("将文稿字面朝下放在玻璃上，再点「扫描一页」。"))
        } else {
            ContentUnavailableView("请选择要预览的页", systemImage: "doc")
        }
    }

    private func cropRect(_ start: CGPoint, _ end: CGPoint, on paper: CGSize) -> CGRect {
        let left = max(0, min(paper.width, min(start.x, end.x)))
        let right = max(0, min(paper.width, max(start.x, end.x)))
        let top = max(0, min(paper.height, min(start.y, end.y)))
        let bottom = max(0, min(paper.height, max(start.y, end.y)))
        return CGRect(x: left / paper.width, y: top / paper.height,
                      width: (right - left) / paper.width, height: (bottom - top) / paper.height)
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "M1520D 扫描.pdf"
        panel.canCreateDirectories = true
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await model.export(to: url) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}
