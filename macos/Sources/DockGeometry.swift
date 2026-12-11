import CoreGraphics

enum DockEdge: String {
    case none, left, right, top
}

struct DockDisplay {
    let id: String
    let frame: CGRect
    let visibleFrame: CGRect
}

enum DockGeometry {
    private static let snapDistance: CGFloat = 18
    private static let seamDistance: CGFloat = 14

    static func display(for frame: CGRect, among displays: [DockDisplay]) -> DockDisplay? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let containing = displays.first(where: { $0.frame.contains(center) }) { return containing }
        return displays.max { lhs, rhs in
            let leftArea = overlapArea(frame, lhs.frame)
            let rightArea = overlapArea(frame, rhs.frame)
            if leftArea != rightArea { return leftArea < rightArea }
            return distanceSquared(from: center, to: lhs.frame) > distanceSquared(from: center, to: rhs.frame)
        }
    }

    static func isExternal(_ edge: DockEdge, of display: DockDisplay, among displays: [DockDisplay]) -> Bool {
        let frame = display.frame
        return !displays.contains { other in
            guard other.id != display.id else { return false }
            let neighbor = other.frame
            let verticallyAligned = min(frame.maxY, neighbor.maxY) > max(frame.minY, neighbor.minY)
            let horizontallyAligned = min(frame.maxX, neighbor.maxX) > max(frame.minX, neighbor.minX)
            switch edge {
            case .left:
                return verticallyAligned && abs(neighbor.maxX - frame.minX) <= seamDistance
            case .right:
                return verticallyAligned && abs(neighbor.minX - frame.maxX) <= seamDistance
            case .top:
                return horizontallyAligned && abs(neighbor.minY - frame.maxY) <= seamDistance
            case .none:
                return false
            }
        }
    }

    static func edge(for frame: CGRect, on display: DockDisplay, among displays: [DockDisplay]) -> DockEdge {
        let bounds = display.visibleFrame
        let left = frame.minX - bounds.minX
        let right = bounds.maxX - frame.maxX
        let nearLeft = left <= snapDistance && isExternal(.left, of: display, among: displays)
        let nearRight = right <= snapDistance && isExternal(.right, of: display, among: displays)
        if nearLeft && nearRight { return left <= right ? .left : .right }
        if nearLeft { return .left }
        if nearRight { return .right }
        if bounds.maxY - frame.maxY <= snapDistance && isExternal(.top, of: display, among: displays) { return .top }
        return .none
    }

    static func positioned(_ frame: CGRect, in bounds: CGRect, on edge: DockEdge) -> CGRect {
        let width = min(max(1, frame.width), bounds.width)
        let height = min(max(1, frame.height), bounds.height)
        var x = min(max(frame.minX, bounds.minX), bounds.maxX - width)
        var y = min(max(frame.minY, bounds.minY), bounds.maxY - height)
        switch edge {
        case .left: x = bounds.minX
        case .right: x = bounds.maxX - width
        case .top: y = bounds.maxY - height
        case .none: break
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func band(for frame: CGRect, edge: DockEdge, thickness: CGFloat) -> CGRect {
        switch edge {
        case .left:
            return CGRect(x: frame.minX, y: frame.minY, width: min(thickness, frame.width), height: frame.height)
        case .right:
            let width = min(thickness, frame.width)
            return CGRect(x: frame.maxX - width, y: frame.minY, width: width, height: frame.height)
        case .top:
            let height = min(thickness, frame.height)
            return CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
        case .none:
            return .zero
        }
    }

    static func relativeOrigin(of frame: CGRect, in bounds: CGRect) -> CGPoint {
        let width = bounds.width - frame.width
        let height = bounds.height - frame.height
        return CGPoint(
            x: width > 0 ? (frame.minX - bounds.minX) / width : 0,
            y: height > 0 ? (frame.minY - bounds.minY) / height : 0
        )
    }

    static func frame(of size: CGSize, at relativeOrigin: CGPoint, in bounds: CGRect) -> CGRect {
        let x = bounds.minX + min(max(relativeOrigin.x, 0), 1) * max(0, bounds.width - size.width)
        let y = bounds.minY + min(max(relativeOrigin.y, 0), 1) * max(0, bounds.height - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private static func overlapArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let overlap = lhs.intersection(rhs)
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }

    private static func distanceSquared(from point: CGPoint, to frame: CGRect) -> CGFloat {
        let x = max(frame.minX - point.x, 0, point.x - frame.maxX)
        let y = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return x * x + y * y
    }
}
