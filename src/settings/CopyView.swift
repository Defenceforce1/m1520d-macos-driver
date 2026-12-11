import SwiftUI

@MainActor
struct CopyView: View {
    @ObservedObject var model: CopyJobModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("复印模式", selection: $model.options.kind) {
                        ForEach(CopyKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    CopiesStepper(copies: $model.options.copies)
                    Picker("原稿类型", selection: $model.options.imageMode) {
                        ForEach(CopyImageMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if model.options.kind == .duplex {
                        Picker("双面翻转", selection: $model.options.binding) {
                            ForEach(CopyBindingEdge.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                    if model.options.kind == .nUp {
                        Picker("每面页数", selection: $model.options.perSheet) {
                            ForEach([2, 4, 9], id: \.self) { Text("\($0) 页").tag($0) }
                        }
                    }
                }
                .disabled(model.busy || !model.pages.isEmpty)

                Section {
                    DisclosureGroup("更多设置") {
                        advancedSettings
                    }
                }
                .disabled(model.busy || !model.pages.isEmpty)

                Section {
                    Text(instruction)
                        .foregroundStyle(.secondary)
                    if let image = model.sheetPreview {
                        HStack {
                            Spacer()
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .scaledToFit()
                                .frame(height: 180)
                                .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
                                .accessibilityLabel("身份证正反面排在同一面的复印预览")
                            Spacer()
                        }
                        .padding(.vertical, 5)
                    } else if !model.pages.isEmpty && model.options.kind != .standard {
                        thumbnails
                    }
                }
            }
            .formStyle(.grouped)
            .disclosureGroupStyle(SettingsDisclosureStyle())

            Divider()
            HStack(spacing: 12) {
                if model.busy { ProgressView().controlSize(.small) }
                if !model.status.isEmpty {
                    Text(model.status)
                        .foregroundStyle(model.hasError ? Color.red : Color.secondary)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                Spacer()
                if model.isScanning { Button("取消扫描") { model.cancelScan() } }
                if !model.pages.isEmpty {
                    Button("清除") { model.clear() }
                        .disabled(model.busy)
                }
                if model.pages.count < model.options.capacity {
                    Button(scanLabel) { Task { await model.scanNext() } }
                        .disabled(!model.canScan)
                        .keyboardShortcut(model.pages.isEmpty ? .defaultAction : nil)
                }
                if !model.pages.isEmpty && (model.canPrint || model.busy) {
                    Button("打印复印件") {
                        Task { await model.printCaptured() }
                    }
                    .disabled(!model.canPrint)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(minWidth: 475, minHeight: 395)
        .onChange(of: model.options.kind) { _, value in
            if value == .duplex {
                if !model.options.paper.automaticDuplex { model.options.paper = JobPaper.sizes[0] }
                if model.options.stock == .heavy { model.options.stock = .plain }
            }
        }
        .onDisappear { model.windowClosed() }
    }

    private var scanLabel: String {
        switch model.options.kind {
        case .standard: "开始复印"
        case .idCard: model.pages.isEmpty ? "扫描正面" : "扫描背面"
        case .duplex, .nUp: "扫描第 \(model.pages.count + 1) 页"
        }
    }

    private var instruction: String {
        let pages = model.pages.count
        switch model.options.kind {
        case .standard:
            return "将原稿字面朝下放在玻璃上，点「开始复印」。"
        case .duplex:
            if pages == 2 { return "两面已就绪，将印在同一张纸的正反面。" }
            return pages == 0 ? "先放第 1 页原稿，字面朝下。" : "放上第 2 页原稿，字面朝下。"
        case .idCard:
            if pages == 2 { return "正反面将按预览排在同一张纸的同一面。" }
            return pages == 0 ? "将证件横放在玻璃的原稿定位角，正面朝下。" : "把证件翻到背面，仍放在同一个定位角。"
        case .nUp:
            return pages == 0 ? "每次放一页原稿，字面朝下。每张输出纸最多排 \(model.options.perSheet) 页。" :
                "已扫描 \(pages) / \(model.options.perSheet) 页。可以打印已扫描的页面。"
        }
    }

    private var advancedSettings: some View {
        Group {
            if model.options.kind == .standard || model.options.kind == .duplex {
                Stepper("缩放  \(model.options.scale)%", value: $model.options.scale, in: 25...200, step: 5)
            }
            Stepper("浓度  \(densityLabel)",
                    value: $model.options.density, in: -2...2)
            if model.options.kind != .idCard {
                Picker("原稿尺寸", selection: $model.options.original) {
                    ForEach(CopyOptions.originals, id: \.self) { Text($0.title).tag($0) }
                }
            }
            Picker("输出纸张", selection: $model.options.paper) {
                ForEach(JobPaper.sizes.filter { model.options.kind != .duplex || $0.automaticDuplex }, id: \.self) {
                    Text($0.title).tag($0)
                }
            }
            Picker("纸张类型", selection: $model.options.stock) {
                ForEach(CopyStock.allCases.filter { model.options.kind != .duplex || $0 != .heavy }, id: \.self) {
                    Text($0.label).tag($0)
                }
            }
            Picker("扫描分辨率", selection: $model.options.dpi) {
                ForEach([150, 300, 600], id: \.self) { Text("\($0) dpi").tag($0) }
            }
        }
    }

    private var densityLabel: String {
        model.options.density == 0 ? "标准" : model.options.density.formatted(.number.sign(strategy: .always()))
    }

    private var thumbnails: some View {
        let isCard = model.options.kind == .idCard
        let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: isCard ? 1 : 3)
        return LazyVGrid(columns: columns, spacing: 10) {
            ForEach(Array(model.pages.enumerated()), id: \.element.id) { index, page in
                VStack(spacing: 4) {
                    Image(decorative: page.thumbnail, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 123, maxHeight: isCard ? 55 : 78)
                    Text(isCard ? (index == 0 ? "正面" : "背面") : "第 \(index + 1) 页")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
