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
                Text("\(model.pages.count) 页")
                    .monospacedDigit()
                Text(model.feedback)
                    .foregroundStyle(model.hasError ? Color.red : Color.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
                Spacer()
                Button("导出 PDF…", action: chooseDestination)
                    .disabled(model.busy || model.pages.isEmpty)
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .frame(minWidth: 680, minHeight: 450)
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
            Spacer()
            Button("扫描一页") { Task { await model.scan() } }
                .buttonStyle(.borderedProminent)
        }
        .disabled(model.busy)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private var pageList: some View {
        VStack(spacing: 0) {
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
            Image(decorative: model.pages[index].thumbnail, scale: 1)
                .resizable()
                .scaledToFit()
                .accessibilityLabel("第 \(index + 1) 页预览")
                .padding(18)
        } else if model.pages.isEmpty {
            ContentUnavailableView("多页扫描", systemImage: "doc.viewfinder",
                                   description: Text("将文稿字面朝下放在玻璃上，点按「扫描一页」。"))
        } else {
            ContentUnavailableView("请选择要预览的页", systemImage: "doc")
        }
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
