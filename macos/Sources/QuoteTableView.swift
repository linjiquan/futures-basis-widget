import SwiftUI

/// 表头设置入口的插槽：按钮渲染在表头第一列标题右侧，popover 内容由上层提供
struct QuoteSettingsSlot {
    let visible: Binding<Bool>
    let content: AnyView
}

/// 通用表格渲染器：期货页与期权页共用同一套表头/分组行/数据行/详情弹层。
/// 它只读 QuoteSection，不知道数据来自期货还是期权。
@MainActor
struct QuoteTableView: View {
    let section: QuoteSection
    var emptyText: String = "暂无数据"
    var onPopoverChange: (Bool) -> Void = { _ in }
    var settingsSlot: QuoteSettingsSlot? = nil

    @State private var detailRow: QuoteRow?

    static func height(for section: QuoteSection) -> CGFloat {
        var content = TableStyle.headerHeight + 2
        let groups = section.groups.filter { !$0.rows.isEmpty }
        if groups.isEmpty {
            content += TableStyle.emptyHeight
            return content
        }
        for group in groups {
            content += TableStyle.groupHeight
            for row in group.rows { content += rowHeight(row) }
        }
        return content
    }

    private static func rowHeight(_ row: QuoteRow) -> CGFloat {
        row.cells.contains { $0.note != nil } ? 38 : TableStyle.rowHeight
    }

    private var widths: [CGFloat] {
        section.columns.map { CGFloat($0.width) }
    }

    /// 表头第一列「代码」右侧的设置入口，section.facets 为空时不显示
    private var headerAccessory: AnyView? {
        guard let settingsSlot, !section.facets.isEmpty else { return nil }
        return AnyView(
            Button {
                settingsSlot.visible.wrappedValue = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(DashboardColors.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("设置\(section.title)页显示的内容")
            .popover(isPresented: settingsSlot.visible, arrowEdge: .bottom) {
                settingsSlot.content
            }
        )
    }

    var body: some View {
        // 列宽固定、不压缩：放不下时整张表横向滚动，表头与数据行同步移动。
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(spacing: 0) {
                    TableHeaderBar(
                        labels: section.columns.map(\.title),
                        widths: widths,
                        firstColumnAccessory: headerAccessory
                    )
                    .id(leadingAnchor)
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 0) {
                            if section.groups.allSatisfy({ $0.rows.isEmpty }) {
                                Text(emptyText)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(DashboardColors.muted)
                                    .multilineTextAlignment(.center)
                                    .lineLimit(3)
                                    .padding(.horizontal, 16)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: TableStyle.emptyHeight)
                            } else {
                                ForEach(section.groups) { group in
                                    if !group.rows.isEmpty {
                                        groupRow(group)
                                        ForEach(group.rows) { row in
                                            rowView(row, group: group)
                                        }
                                    }
                                }
                            }
                        }
                        .frame(width: totalWidth, alignment: .leading)
                    }
                    .frame(maxHeight: .infinity)
                }
                .frame(minWidth: totalWidth, alignment: .leading)
            }
            // 弹出设置面板时 AppKit 会把锚点滚进视野，面板收起后回正，
            // 否则「代码」列会被推到视口外。
            .onChange(of: settingsVisible) { _ in
                proxy.scrollTo(leadingAnchor, anchor: .leading)
            }
        }
        // 表格区域填满窗口剩余空间；窗口高度由 App 层按屏幕上限截断，
        // 内容超高时 ScrollView 自然出现纵向滚动条。
        .frame(maxHeight: .infinity)
        .alwaysVisibleHorizontalScroller()
        // 切页签时回到左上角，否则新页面会沿用上一页的横向偏移
        .id(section.id)
    }

    private var leadingAnchor: String { "\(section.id)-leading" }

    private var settingsVisible: Bool {
        settingsSlot?.visible.wrappedValue ?? false
    }

    private var totalWidth: CGFloat {
        widths.reduce(0, +)
    }

    private func groupRow(_ group: QuoteGroup) -> some View {
        let sizes = cellWidths(group.cells, from: 1)
        return HStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(group.name)
                    .font(TableStyle.groupNameFont)
                    .foregroundColor(DashboardColors.ink)
                Text(group.subtitle)
                    .font(TableStyle.groupCodeFont)
                    .foregroundColor(DashboardColors.secondary)
            }
            .lineLimit(1)
            .padding(.leading, 10)
            .frame(width: widths.first ?? 0, alignment: .leading)

            ForEach(Array(group.cells.enumerated()), id: \.offset) { index, cell in
                cellView(cell, width: sizes[index], leading: false, last: index == group.cells.count - 1)
            }
        }
        .frame(height: TableStyle.groupHeight)
        .background(DashboardColors.accentSoft)
        .overlay(alignment: .top) { TableStyle.separator }
        .overlay(alignment: .bottom) { TableStyle.separator }
    }

    private func rowView(_ row: QuoteRow, group: QuoteGroup) -> some View {
        let sizes = cellWidths(row.cells, from: 0)
        return Button {
            detailRow = row
        } label: {
            QuoteRowLabel(height: Self.rowHeight(row)) {
                HStack(spacing: 0) {
                    ForEach(Array(row.cells.enumerated()), id: \.offset) { index, cell in
                        cellView(cell, width: sizes[index], leading: index == 0, last: index == row.cells.count - 1)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .popover(isPresented: Binding(
            get: { detailRow?.id == row.id },
            set: { if !$0 { detailRow = nil } }
        ), arrowEdge: .trailing) {
            detail(row, group: group)
                .onAppear { onPopoverChange(true) }
                .onDisappear { onPopoverChange(false) }
        }
    }

    private func cellView(_ cell: QuoteCell, width: CGFloat, leading: Bool, last: Bool) -> some View {
        VStack(alignment: leading ? .leading : .trailing, spacing: 0) {
            HStack(spacing: 4) {
                if leading && cell.badge {
                    Text(cell.text)
                        .font(TableStyle.codeFont)
                        .foregroundColor(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DashboardColors.accent))
                } else {
                    Text(cell.text)
                        .font(font(cell, leading: leading))
                        .foregroundColor(color(cell.tone))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                if cell.dot {
                    Circle()
                        .fill(DashboardColors.warnDot)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("报价待更新")
                }
            }
            if let note = cell.note {
                Text(note)
                    .font(.system(size: 10))
                    .foregroundColor(color(cell.noteTone ?? .warn))
                    .lineLimit(1)
            }
        }
        .padding(.leading, leading ? 10 : 4)
        .padding(.trailing, last ? 10 : 6)
        .frame(width: width, alignment: leading ? .leading : .trailing)
    }

    private func detail(_ row: QuoteRow, group: QuoteGroup) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("\(group.name) · \(row.cells.first?.text ?? row.id)")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(DashboardColors.ink)
            TableStyle.separator
            ForEach(row.detail) { field in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(field.label)
                        .foregroundColor(DashboardColors.muted)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    Text(field.value)
                        .foregroundColor(DashboardColors.ink)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                .font(.system(size: 12).monospacedDigit())
            }
        }
        .padding(14)
        .frame(width: 320)
        .background(DashboardColors.surface)
        .preferredColorScheme(.light)
    }

    /// 把 cell 的 span 折算成实际像素宽度；分组行从第 2 列开始排。
    private func cellWidths(_ cells: [QuoteCell], from start: Int) -> [CGFloat] {
        var result: [CGFloat] = []
        var index = start
        for cell in cells {
            let span = max(1, cell.span)
            let end = min(widths.count, index + span)
            result.append(widths[index ..< end].reduce(0, +))
            index = end
        }
        return result
    }

    private func font(_ cell: QuoteCell, leading: Bool) -> Font {
        if leading { return TableStyle.codeFont }
        if cell.small { return TableStyle.statusFont }
        return cell.strong ? TableStyle.cellStrongFont : TableStyle.cellFont
    }

    private func color(_ tone: QuoteTone) -> Color {
        switch tone {
        case .normal: return DashboardColors.ink
        case .muted: return DashboardColors.muted
        case .up: return DashboardColors.up
        case .down: return DashboardColors.down
        case .warn: return DashboardColors.warn
        case .accent: return DashboardColors.accentDark
        }
    }
}

private struct QuoteRowLabel<Content: View>: View {
    let height: CGFloat
    @ViewBuilder var content: () -> Content
    @State private var hovering = false

    var body: some View {
        content()
            .frame(height: height)
            .background(hovering ? DashboardColors.subtle : DashboardColors.surface)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

private extension View {
    /// 列数多到放不下时，横向滚动条要一直可见（macOS 13 起可显式指定，
    /// 12 上退回系统默认：滚动时才显示）。
    @ViewBuilder
    func alwaysVisibleHorizontalScroller() -> some View {
        if #available(macOS 13.0, *) {
            scrollIndicators(.visible, axes: .horizontal)
        } else {
            self
        }
    }
}
