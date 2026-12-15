import Foundation

/// Coordinates are local to the entire control, including the inset.
struct GlassTrack {
    static let inset: CGFloat = 3
    let width: CGFloat
    let height: CGFloat
    let count: Int
    let rightToLeft: Bool

    var slotWidth: CGFloat { max(0, width - 2 * Self.inset) / CGFloat(max(count, 1)) }

    private func mirror(_ slot: Int) -> Int { rightToLeft ? count - 1 - slot : slot }

    func center(of index: Int) -> CGFloat {
        Self.inset + (CGFloat(mirror(index)) + 0.5) * slotWidth
    }

    func index(at x: CGFloat) -> Int {
        guard slotWidth > 0, count > 0 else { return 0 }
        let slot = (min(width, max(0, x)) - Self.inset) / slotWidth
        return mirror(min(count - 1, max(0, Int(slot))))
    }

    // The lens stops at the outer labels. Releasing beyond the capsule cancels
    // instead of letting clamping inadvertently choose the first or last tab.
    func position(at point: CGPoint) -> CGFloat {
        let edge = Self.inset + slotWidth / 2
        return min(width - edge, max(edge, point.x))
    }

    func target(at point: CGPoint) -> Int? {
        guard count > 0, width >= height, height > 0, slotWidth > 0 else { return nil }
        let radius = height / 2
        let dx = point.x - min(width - radius, max(radius, point.x))
        let dy = point.y - radius
        guard dx * dx + dy * dy <= radius * radius else { return nil }
        return index(at: point.x)
    }
}
