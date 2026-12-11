import AppKit
import SwiftUI

private enum DashboardColors {
    static let surface = rgb(0xFAFAF9)
    static let subtle = rgb(0xEAE8E4)
    static let sidebar = rgb(0xF3F2F1)
    static let line = rgb(0xDCD9D4)
    static let lineStrong = rgb(0xC2BEB8)
    static let accent = rgb(0x2563EB)
    static let accentSoft = rgb(0xE2ECFD)
    static let accentBorder = rgb(0x93C5FD)
    static let accentDark = rgb(0x1D4ED8)
    static let ink = rgb(0x1F2937)
    static let secondary = rgb(0x374151)
    static let muted = rgb(0x525866)
    static let up = rgb(0xBE123C)
    static let down = rgb(0x128A46)
    static let warn = rgb(0xB45309)
    static let warnDot = rgb(0xD97706)
    static let closeHover = rgb(0xFEE2E2)

    private static func rgb(_ value: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: 1
        )
    }
}

@MainActor
struct DashboardView: View {
    static let width: CGFloat = 426
    private static let titleHeight: CGFloat = 32
    private static let headerHeight: CGFloat = 28
    private static let groupHeight: CGFloat = 30
    private static let emptyHeight: CGFloat = 92
    private static let columns: [CGFloat] = [102, 68, 66, 46, 66, 76]
    private static let shanghaiClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    @ObservedObject var model: DashboardModel
    var onPopoverChange: (Bool) -> Void = { _ in }
    @State private var selectionOpen = false
    @State private var draft: Set<String> = []
    @State private var selectionWarning = false

    static func preferredHeight(for snapshot: MarketSnapshot?) -> CGFloat {
        let groups = snapshot?.groups ?? []
        var contentHeight: CGFloat = groups.isEmpty ? emptyHeight : 0
        for group in groups {
            contentHeight += groupHeight
            for row in group.rows {
                contentHeight += quoteHeight(row)
            }
        }
        return titleHeight + headerHeight + contentHeight + 2
    }

    private static func quoteHeight(_ row: MarketRow) -> CGFloat {
        row.nearDelivery ? 38 : 28
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            tableHeader
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 0) {
                    if let groups = model.snapshot?.groups, !groups.isEmpty {
                        ForEach(groups, id: \.code) { group in
                            groupHeader(group)
                            ForEach(group.rows, id: \.code) { row in
                                contractRow(row, group: group)
                            }
                        }
                    } else {
                        Text(model.errorMessage ?? "正在读取实时贴水行情…")
                            .font(.system(size: 12.5))
                            .foregroundColor(DashboardColors.muted)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                            .padding(.horizontal, 16)
                            .frame(maxWidth: .infinity)
                            .frame(height: Self.emptyHeight)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(1)
        .frame(width: Self.width)
        .background(DashboardColors.surface)
        .overlay {
            Rectangle()
                .strokeBorder(DashboardColors.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .preferredColorScheme(.light)
    }

    private var titleBar: some View {
        HStack(spacing: 2) {
            HStack(spacing: 5) {
                Circle()
                    .fill(signalColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text("贴水看板")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(DashboardColors.ink)
                    .fixedSize()
                Text("by 桃囍耶耶")
                    .font(.system(size: 11))
                    .foregroundColor(DashboardColors.muted)
                    .fixedSize()
                Text(statusTitle)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(DashboardColors.muted)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.titleHeight)
            .overlay(TitleDragSurface())
            .help(model.errorMessage ?? "拖动标题栏移动窗口")
            .layoutPriority(1)

            ToolbarButton(label: "标的", tooltip: "选择显示标的") {
                draft = Set(model.selected)
                selectionWarning = false
                selectionOpen = true
            }
            .popover(isPresented: $selectionOpen, arrowEdge: .bottom) {
                selectionPopover
                    .onAppear { onPopoverChange(true) }
                    .onDisappear { onPopoverChange(false) }
            }
            ToolbarButton(
                label: model.isRefreshing ? "刷新中" : "刷新",
                tooltip: "立即刷新当前已选标的贴水"
            ) { model.refresh(force: true) }
            .disabled(model.isRefreshing)
            ToolbarButton(
                label: model.pinned ? "已钉" : "钉住",
                tooltip: "钉住时贴边不自动隐藏",
                active: model.pinned
            ) { model.togglePinned() }
            ToolbarButton(label: "×", tooltip: "隐藏到菜单栏", close: true) { model.hide() }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: Self.titleHeight)
        .background(DashboardColors.sidebar)
        .overlay(alignment: .bottom) { separator }
    }

    private var statusTitle: String {
        guard let snapshot = model.snapshot else {
            return model.errorMessage == nil ? "连接中" : "行情不可用"
        }
        let date = snapshot.tradeDate.split(separator: "-").suffix(2).joined(separator: "-")
        let parts = [date, snapshot.mode].filter { !$0.isEmpty }
        return parts.isEmpty ? "连接中" : parts.joined(separator: " · ")
    }

    private var signalColor: Color {
        if model.errorMessage != nil || model.snapshot?.hasError == true { return DashboardColors.warn }
        return model.snapshot?.isLive == true ? DashboardColors.down : DashboardColors.lineStrong
    }

    private var tableHeader: some View {
        let labels = ["合约", "价格", "涨跌幅", "天数", "基差", "年化"]
        return HStack(spacing: 0) {
            ForEach(labels.indices, id: \.self) { index in
                Text(labels[index])
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DashboardColors.secondary)
                    .padding(.leading, index == 0 ? 10 : 4)
                    .padding(.trailing, index == 5 ? 10 : 6)
                    .frame(width: Self.columns[index], alignment: index == 0 ? .leading : .trailing)
            }
        }
        .frame(height: Self.headerHeight)
        .background(DashboardColors.subtle)
        .overlay(alignment: .bottom) { separator }
    }

    private func groupHeader(_ group: MarketGroup) -> some View {
        let label = group.referenceCode ?? group.code
        let digits = commodityDigits(group.code) ?? 2
        let timestamp = stamp(group.stamp)
        let status = group.warning || timestamp.isEmpty
            ? (group.status.isEmpty ? "暂无报价" : group.status) : String(timestamp.suffix(8))
        let fields = quoteFields(
            status: group.status, price: group.price, change: group.change, changePct: group.changePct,
            source: group.source, stampValue: group.stamp, tradeDate: group.tradeDate, digits: digits
        )
        return QuoteTarget(
            title: "\(group.name) \(label)",
            fields: fields,
            fill: DashboardColors.accentSoft,
            hoverFill: DashboardColors.accentSoft,
            onPopoverChange: onPopoverChange
        ) {
            HStack(spacing: 0) {
                HStack(spacing: 4) {
                    Text(group.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(DashboardColors.ink)
                    Text(label)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundColor(DashboardColors.secondary)
                }
                .lineLimit(1)
                .padding(.leading, 10)
                .frame(width: Self.columns[0], alignment: .leading)
                cell(number(group.price, digits), column: 1, bold: true)
                cell(number(group.changePct, 2, signed: true, suffix: "%"), column: 2, color: deltaColor(group.changePct))
                Text(status)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(group.warning ? DashboardColors.warn : DashboardColors.muted)
                    .lineLimit(1)
                    .padding(.trailing, 10)
                    .frame(width: Self.columns[3...5].reduce(0, +), alignment: .trailing)
            }
            .frame(height: Self.groupHeight)
        }
        .overlay(alignment: .top) { separator }
        .overlay(alignment: .bottom) { separator }
    }

    private func contractRow(_ row: MarketRow, group: MarketGroup) -> some View {
        let digits = commodityDigits(group.code)
        let dayText = row.days.map(String.init) ?? "—"
        let days = row.estimated && row.days != nil && digits == nil ? "\(dayText) 预估" : dayText
        return QuoteTarget(
            title: "\(group.name) · \(row.code)",
            fields: contractFields(row, group: group),
            fill: DashboardColors.surface,
            hoverFill: DashboardColors.subtle,
            onPopoverChange: onPopoverChange
        ) {
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    if row.highlightCode == true {
                        Text(row.code)
                            .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DashboardColors.accent))
                    } else {
                        Text(row.code)
                            .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                            .foregroundColor(DashboardColors.ink)
                    }
                    if row.stale || row.price == nil {
                        Circle()
                            .fill(DashboardColors.warnDot)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("报价待更新")
                    }
                }
                .padding(.leading, 10)
                .frame(width: Self.columns[0], alignment: .leading)
                cell(number(row.price, digits ?? 1), column: 1)
                cell(number(row.changePct, 2, signed: true, suffix: "%"), column: 2, color: deltaColor(row.changePct))
                cell(days, column: 3, size: row.estimated ? 11 : 12.5)
                cell(number(row.basis, digits ?? 2, signed: true), column: 4, bold: true)
                VStack(alignment: .trailing, spacing: 0) {
                    Text(number(row.annual, 2, signed: true, suffix: "%"))
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .foregroundColor(DashboardColors.ink)
                        .lineLimit(1)
                    if row.nearDelivery {
                        Text("临近交割")
                            .font(.system(size: 10))
                            .foregroundColor(DashboardColors.warn)
                    }
                }
                .padding(.trailing, 10)
                .frame(width: Self.columns[5], alignment: .trailing)
            }
            .frame(height: Self.quoteHeight(row))
        }
        .overlay(alignment: .bottom) { separator }
    }

    private var separator: some View {
        Rectangle()
            .fill(DashboardColors.line)
            .frame(height: 1)
            .allowsHitTesting(false)
    }

    private func cell(
        _ text: String,
        column: Int,
        color: Color = DashboardColors.ink,
        bold: Bool = false,
        size: CGFloat = 12.5
    ) -> some View {
        Text(text)
            .font(.system(size: size, weight: bold ? .semibold : .regular).monospacedDigit())
            .foregroundColor(color)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.leading, 4)
            .padding(.trailing, 6)
            .frame(width: Self.columns[column], alignment: .trailing)
    }

    private var selectionPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("显示标的")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(DashboardColors.ink)
            ForEach(DashboardModel.products.indices, id: \.self) { index in
                let (code, name) = DashboardModel.products[index]
                Toggle("\(name) (\(code))", isOn: Binding(
                    get: { draft.contains(code) },
                    set: { setDraft(code, enabled: $0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 12.5))
                .foregroundColor(DashboardColors.ink)
            }
            if selectionWarning {
                Text("至少保留 1 个显示标的")
                    .font(.system(size: 11))
                    .foregroundColor(DashboardColors.warn)
            }
            separator
            HStack {
                Button("恢复默认") { applySelection(DashboardModel.defaultSelection) }
                Spacer(minLength: 12)
                Button("取消") { selectionOpen = false }.keyboardShortcut(.cancelAction)
                Button("确定") {
                    applySelection(DashboardModel.products.map(\.code).filter(draft.contains))
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 264)
        .background(DashboardColors.surface)
        .preferredColorScheme(.light)
    }

    private func setDraft(_ code: String, enabled: Bool) {
        if enabled {
            draft.insert(code)
            selectionWarning = false
        } else if draft.count > 1 {
            draft.remove(code)
            selectionWarning = false
        } else {
            selectionWarning = true
        }
    }

    private func applySelection(_ selection: [String]) {
        model.setSelection(selection)
        selectionOpen = false
    }

    private func contractFields(_ row: MarketRow, group: MarketGroup) -> [QuoteField] {
        let productDigits = commodityDigits(group.code)
        let digits = productDigits ?? 2
        var fields = quoteFields(
            status: row.status, price: row.price, change: row.change, changePct: row.changePct,
            source: row.source, stampValue: row.stamp, tradeDate: row.tradeDate, digits: digits
        )
        fields += [
            QuoteField("基差", number(row.basis, digits, signed: true)),
            QuoteField("年化贴水", number(row.annual, 2, signed: true, suffix: "%"))
        ]
        if let basis = row.basis, let reference = row.referencePrice, reference > 0 {
            fields.append(QuoteField("贴水率", number(basis / reference * 100, 2, signed: true, suffix: "%")))
        }
        if !row.expiry.isEmpty {
            let label = productDigits == nil ? "交割日" : "个人持仓截止日"
            fields.append(QuoteField(label, row.expiry + (row.estimated ? "（预估）" : "")))
        }
        if let reference = row.referencePrice {
            let values = [row.referenceCode ?? "", number(reference, digits), row.referenceSource ?? "", stamp(row.referenceStamp)]
            fields.append(QuoteField(productDigits == nil ? "配对现货" : "配对近月", values.filter { !$0.isEmpty }.joined(separator: " · ")))
        }
        if let expiry = row.referenceExpiry {
            fields.append(QuoteField("近月持仓截止日", expiry))
        }
        return fields
    }

    private func quoteFields(
        status: String?,
        price: Double?,
        change: Double?,
        changePct: Double?,
        source: String?,
        stampValue: Double?,
        tradeDate: String?,
        digits: Int
    ) -> [QuoteField] {
        var fields = [QuoteField("价格", number(price, digits))]
        if let status, !status.isEmpty { fields.insert(QuoteField("状态", status), at: 0) }
        fields.append(QuoteField("涨跌额", number(change, digits == 0 ? 0 : 2, signed: true)))
        fields.append(QuoteField("涨跌幅", number(changePct, 2, signed: true, suffix: "%")))
        if let tradeDate, !tradeDate.isEmpty { fields.append(QuoteField("交易日", tradeDate)) }
        if let source, !source.isEmpty { fields.append(QuoteField("报价来源", source)) }
        let time = stamp(stampValue)
        if !time.isEmpty { fields.append(QuoteField("报价时间", time)) }
        return fields
    }

    private func commodityDigits(_ code: String) -> Int? {
        switch code {
        case "I": return 1
        case "M": return 0
        default: return nil
        }
    }

    private func deltaColor(_ value: Double?) -> Color {
        guard let value, value.isFinite, abs(value) >= 1e-9 else { return DashboardColors.ink }
        return value > 0 ? DashboardColors.up : DashboardColors.down
    }

    private func stamp(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "" }
        return Self.shanghaiClock.string(from: Date(timeIntervalSince1970: value / 1000))
    }

    private func number(_ value: Double?, _ digits: Int, signed: Bool = false, suffix: String = "") -> String {
        guard let value, value.isFinite else { return "—" }
        let factor = pow(10, Double(digits))
        let magnitude = (abs(value) * factor).rounded() / factor
        let sign = magnitude == 0 ? "" : (value < 0 ? "-" : (signed ? "+" : ""))
        return sign + String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), digits, magnitude) + suffix
    }
}

private struct QuoteField: Identifiable {
    let label: String
    let value: String
    var id: String { label }

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}

private struct QuoteTarget<Content: View>: View {
    let title: String
    let fields: [QuoteField]
    let fill: Color
    let hoverFill: Color
    let onPopoverChange: (Bool) -> Void
    @ViewBuilder var content: () -> Content
    @State private var hovering = false
    @State private var expanded = false

    var body: some View {
        Button { expanded.toggle() } label: {
            content()
                .background(hovering ? hoverFill : fill)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(fields.map { "\($0.label) \($0.value)" }.joined(separator: "\n"))
        .accessibilityHint("点击查看行情详情")
        .popover(isPresented: $expanded, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(DashboardColors.ink)
                Divider()
                ForEach(fields) { field in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(field.label)
                            .foregroundColor(DashboardColors.muted)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 8)
                        Text(field.value)
                            .foregroundColor(DashboardColors.ink)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                    .font(.system(size: 12).monospacedDigit())
                }
            }
            .padding(14)
            .frame(width: 332)
            .background(DashboardColors.surface)
            .preferredColorScheme(.light)
            .onAppear { onPopoverChange(true) }
            .onDisappear { onPopoverChange(false) }
        }
    }
}

private struct ToolbarButton: View {
    let label: String
    let tooltip: String
    var active = false
    var close = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: close ? 15 : 11.5, weight: close ? .semibold : .regular))
                .foregroundColor(foreground)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, close ? 7 : 6)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 4).fill(background))
                .overlay {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(border, lineWidth: 1)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tooltip)
        .accessibilityLabel(close ? "隐藏看板" : label)
    }

    private var foreground: Color {
        if active { return DashboardColors.accentDark }
        if close && hovering { return DashboardColors.up }
        return close || !enabled ? DashboardColors.muted : DashboardColors.secondary
    }

    private var background: Color {
        if active { return DashboardColors.accentSoft }
        if hovering && enabled { return close ? DashboardColors.closeHover : DashboardColors.subtle }
        return .clear
    }

    private var border: Color {
        if active { return DashboardColors.accentBorder }
        return hovering && enabled && !close ? DashboardColors.line : .clear
    }
}

private struct TitleDragSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DraggableTitleView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DraggableTitleView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}
