import AppKit
import SwiftUI

enum DashboardColors {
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

/// 界面层：只读 QuoteStore，不参与任何行情计算。
/// 页签、设置项、表格全部由容器里的 section 描述驱动。
@MainActor
struct DashboardView: View {
    static let width: CGFloat = 470
    private static let titleHeight: CGFloat = 32
    private static let tabHeight: CGFloat = 30

    @ObservedObject var store: QuoteStore
    var onPopoverChange: (Bool) -> Void = { _ in }

    @State private var settingsSectionID: String?
    @State private var facetDraft: [String: Set<String>] = [:]
    @State private var facetWarning = false

    static func preferredHeight(for section: QuoteSection) -> CGFloat {
        titleHeight + tabHeight + QuoteTableView.height(for: section)
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            tabBar
            QuoteTableView(
                section: store.activeSection,
                emptyText: emptyText,
                onPopoverChange: onPopoverChange,
                settingsSlot: settingsSlot(for: store.activeSection)
            )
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

    private var emptyText: String {
        let section = store.activeSection
        if let error = store.errors[section.id] { return error }
        if section.status.level == .idle { return "正在读取\(section.title)行情…" }
        return "该页面暂无标的，可在设置中选择"
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(store.board.sections) { section in
                tabChip(section)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .frame(height: Self.tabHeight)
        .background(DashboardColors.sidebar)
        .overlay(alignment: .bottom) { separator }
    }

    private func tabChip(_ section: QuoteSection) -> some View {
        let selected = section.id == store.activeSectionID
        return Button { store.selectSection(section.id) } label: {
            Text(section.title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? DashboardColors.accentDark : DashboardColors.secondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 9)
                .frame(height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("切换到\(section.title)")
        .padding(.trailing, 0)
        .background(RoundedRectangle(cornerRadius: 5)
            .fill(selected ? DashboardColors.accentSoft : .clear))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(selected ? DashboardColors.accentBorder : .clear, lineWidth: 1)
        }
    }

    private var titleBar: some View {
        HStack(spacing: 2) {
            HStack(spacing: 5) {
                Circle()
                    .fill(signalColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text("个人关注行情")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(DashboardColors.ink)
                    .fixedSize()
                Text("by Brant")
                    .font(.system(size: 11))
                    .foregroundColor(DashboardColors.muted)
                    .fixedSize()
                Text(store.activeSection.status.text)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(DashboardColors.muted)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.titleHeight)
            .overlay(TitleDragSurface())
            .help(store.errorMessage ?? "拖动标题栏移动窗口")
            .layoutPriority(1)

            ToolbarButton(
                label: store.isRefreshing ? "刷新中" : "刷新",
                tooltip: "立即刷新行情"
            ) { store.refresh(force: true) }
            .disabled(store.isRefreshing)
            ToolbarButton(
                label: store.pinned ? "已钉" : "钉住",
                tooltip: "钉住时贴边不自动隐藏",
                active: store.pinned
            ) { store.togglePinned() }
            ToolbarButton(label: "×", tooltip: "隐藏到菜单栏", close: true) { store.hide() }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: Self.titleHeight)
        .background(DashboardColors.sidebar)
        .overlay(alignment: .bottom) { separator }
    }

    private var signalColor: Color {
        switch store.activeSection.status.level {
        case .error: return DashboardColors.warn
        case .live: return DashboardColors.down
        case .stale, .idle: return DashboardColors.lineStrong
        }
    }

    // MARK: - 设置弹层（完全由 section.facets 驱动，入口在表头第一列右侧）

    private func settingsSlot(for section: QuoteSection) -> QuoteSettingsSlot? {
        guard !section.facets.isEmpty else { return nil }
        return QuoteSettingsSlot(
            visible: Binding(
                get: { settingsSectionID == section.id },
                set: { shown in
                    if shown { openSettings(section) } else { settingsSectionID = nil }
                }
            ),
            content: AnyView(
                facetPopover(section)
                    .onAppear { onPopoverChange(true) }
                    .onDisappear { onPopoverChange(false) }
            )
        )
    }

    private func openSettings(_ section: QuoteSection) {
        var draft: [String: Set<String>] = [:]
        for facet in section.facets {
            draft[facet.id] = Set(facet.options.filter(\.selected).map(\.id))
        }
        facetDraft = draft
        facetWarning = false
        settingsSectionID = section.id
    }

    private func facetPopover(_ section: QuoteSection) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("\(section.title) · 显示设置")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(DashboardColors.ink)
            ForEach(section.facets) { facet in
                facetRow(facet)
            }
            if facetWarning {
                Text("至少保留 1 个显示标的")
                    .font(.system(size: 11))
                    .foregroundColor(DashboardColors.warn)
            }
            separator
            HStack {
                Button("恢复默认") {
                    store.resetFacets(sectionID: section.id)
                    settingsSectionID = nil
                }
                Spacer(minLength: 12)
                Button("取消") { settingsSectionID = nil }
                    .keyboardShortcut(.cancelAction)
                Button("确定") { applyFacets(section) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 268)
        .background(DashboardColors.surface)
        .preferredColorScheme(.light)
    }

    @ViewBuilder
    private func facetRow(_ facet: QuoteFacet) -> some View {
        if facet.kind == .multi {
            VStack(alignment: .leading, spacing: 6) {
                facetTitle(facet.title)
                ForEach(facet.options) { option in
                    Toggle(option.title, isOn: Binding(
                        get: { facetDraft[facet.id]?.contains(option.id) ?? false },
                        set: { setDraft(facet.id, option.id, enabled: $0) }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12.5))
                    .foregroundColor(DashboardColors.ink)
                }
            }
        } else if facet.options.count <= 3 {
            HStack(spacing: 5) {
                facetTitle(facet.title)
                ForEach(facet.options) { option in
                    let active = facetDraft[facet.id]?.contains(option.id) ?? false
                    Button { facetDraft[facet.id] = [option.id] } label: {
                        Text(option.title)
                            .font(.system(size: 11, weight: active ? .semibold : .regular))
                            .foregroundColor(active ? .white : DashboardColors.secondary)
                            .padding(.horizontal, 7)
                            .frame(height: 21)
                            .background(RoundedRectangle(cornerRadius: 4)
                                .fill(active ? DashboardColors.accent : DashboardColors.subtle))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
        } else {
            HStack(spacing: 5) {
                facetTitle(facet.title)
                Menu {
                    ForEach(facet.options) { option in
                        Button(option.title) { facetDraft[facet.id] = [option.id] }
                    }
                } label: {
                    Text(selectedTitle(facet))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(DashboardColors.ink)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer(minLength: 0)
            }
        }
    }

    private func facetTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11.5))
            .foregroundColor(DashboardColors.muted)
    }

    private func selectedTitle(_ facet: QuoteFacet) -> String {
        let selected = facet.options.filter { facetDraft[facet.id]?.contains($0.id) == true }
        return selected.first?.title ?? facet.options.first?.title ?? "—"
    }

    private func setDraft(_ facetID: String, _ optionID: String, enabled: Bool) {
        var values = facetDraft[facetID] ?? []
        if enabled {
            values.insert(optionID)
            facetWarning = false
        } else if values.count > 1 {
            values.remove(optionID)
            facetWarning = false
        } else {
            facetWarning = true
            return
        }
        facetDraft[facetID] = values
    }

    private func applyFacets(_ section: QuoteSection) {
        let multi = section.facets.filter { $0.kind == .multi }
        for facet in multi where (facetDraft[facet.id]?.isEmpty ?? true) {
            facetWarning = true
            return
        }
        store.applyFacets(sectionID: section.id, facets: facetDraft.mapValues { Array($0) })
        settingsSectionID = nil
    }

    private var separator: some View {
        Rectangle()
            .fill(DashboardColors.line)
            .frame(height: 1)
            .allowsHitTesting(false)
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
