import Foundation

@main
struct CheckGlassTrack {
    static func main() {
        for rtl in [false, true] {
            // Standard and narrow panel tabs, then both translation switches.
            check(width: 370, height: 34, centers: [48.5, 139.5, 230.5, 321.5], rtl: rtl)
            check(width: 181, height: 34, centers: [24.875, 68.625, 112.375, 156.125], rtl: rtl)
            check(width: 108, height: 29, centers: [28.5, 79.5], rtl: rtl)
            check(width: 103, height: 29, centers: [27.25, 75.75], rtl: rtl)
        }
        let empty = GlassTrack(width: 0, height: 0, count: 0, rightToLeft: false)
        precondition(empty.target(at: CGPoint(x: 0, y: 0)) == nil)
        print("Glass picker drag checks passed.")
    }

    private static func check(width: CGFloat, height: CGFloat, centers: [CGFloat], rtl: Bool) {
        let track = GlassTrack(width: width, height: height, count: centers.count, rightToLeft: rtl)
        let y = height / 2
        func logical(_ slot: Int) -> Int { rtl ? centers.count - 1 - slot : slot }

        for (slot, center) in centers.enumerated() {
            precondition(abs(track.center(of: logical(slot)) - center) < 0.001)
        }

        // Move across every boundary and back. The thumb must follow the
        // pointer continuously even when the prospective selection changes.
        var stops: [(CGFloat, Int)] = [(0, 0), (1, 0)]
        for slot in centers.indices {
            stops.append((centers[slot], slot))
            if slot + 1 < centers.count {
                let boundary = (centers[slot] + centers[slot + 1]) / 2
                stops.append((boundary - 0.25, slot))
                stops.append((boundary + 0.25, slot + 1))
            }
        }
        stops.append((width - 1, centers.count - 1))
        stops.append((width, centers.count - 1))
        for (x, slot) in stops + stops.reversed() {
            let point = CGPoint(x: x, y: y)
            precondition(track.index(at: x) == logical(slot))
            precondition(track.target(at: point) == logical(slot))
            let clamped = min(centers.last!, max(centers.first!, x))
            precondition(abs(track.position(at: point) - clamped) < 0.001)
        }

        // Clamping the visual position must not commit an off-track release.
        precondition(track.index(at: -40) == logical(0))
        precondition(track.index(at: width + 40) == logical(centers.count - 1))
        for point in [CGPoint(x: -40, y: y), CGPoint(x: width + 40, y: y),
                      CGPoint(x: width / 2, y: -40), CGPoint(x: width / 2, y: height + 40)] {
            precondition(track.target(at: point) == nil)
        }
        precondition(track.target(at: CGPoint(x: centers[1], y: y)) == logical(1))
        precondition(track.target(at: CGPoint(x: 1, y: 1)) == nil)
        precondition(track.target(at: CGPoint(x: width/2, y: height + 1)) == nil)
        precondition(track.target(at: CGPoint(x: width/2, y: -1)) == nil)
    }
}
