import SwiftUI

/// 期货贴水页与 ETF 期权页共用的表格骨架：列标题、行高、字号，
/// 两页只允许在「列的内容与宽度分配」上不同，视觉参数必须来自这里。
enum TableStyle {
    static let headerHeight: CGFloat = 28
    static let groupHeight: CGFloat = 30
    static let rowHeight: CGFloat = 28
    static let emptyHeight: CGFloat = 92

    static let headerFont = Font.system(size: 12, weight: .medium)
    static let groupNameFont = Font.system(size: 13, weight: .semibold)
    static let groupCodeFont = Font.system(size: 11, weight: .medium).monospacedDigit()
    static let statusFont = Font.system(size: 11).monospacedDigit()
    static let codeFont = Font.system(size: 12.5, weight: .medium).monospacedDigit()
    static let cellFont = Font.system(size: 12.5).monospacedDigit()
    static let cellStrongFont = Font.system(size: 12.5, weight: .semibold).monospacedDigit()

    static var separator: some View {
        Rectangle().fill(DashboardColors.line).frame(height: 1)
    }
}

struct TableHeaderBar: View {
    let labels: [String]
    let widths: [CGFloat]
    /// 第一列标题右侧的附件视图（如设置入口），由调用方传入
    var firstColumnAccessory: AnyView? = nil

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 3) {
                Text(labels[0])
                    .font(TableStyle.headerFont)
                    .foregroundColor(DashboardColors.secondary)
                    .fixedSize()
                if let accessory = firstColumnAccessory {
                    accessory
                }
            }
            .padding(.leading, 10)
            .frame(width: widths[0], alignment: .leading)

            ForEach(1 ..< labels.count, id: \.self) { index in
                Text(labels[index])
                    .font(TableStyle.headerFont)
                    .foregroundColor(DashboardColors.secondary)
                    .padding(.trailing, index == labels.count - 1 ? 10 : 6)
                    .frame(width: widths[index], alignment: .trailing)
            }
        }
        .frame(height: TableStyle.headerHeight)
        .background(DashboardColors.subtle)
        .overlay(alignment: .bottom) { TableStyle.separator }
    }
}
