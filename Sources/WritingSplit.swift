import AppKit
import SwiftUI

/// Keep the editor mounted even when the other panels cover it. Only a user
/// adjustment changes the stored ratio, never the height of a hidden panel.
struct WritingSplit<Source: View, Draft: View>: View {
    let showsDraft: Bool
    @ViewBuilder let source: () -> Source
    @ViewBuilder let draft: () -> Draft
    @AppStorage("writingDraftHeightFraction") private var fraction = 0.60
    @GestureState private var drag: CGFloat = 0
    private let minimumSource: CGFloat = 98
    private let minimumDraft: CGFloat = 288
    private let grip: CGFloat = 11

    var body: some View {
        GeometryReader { geometry in
            let available = max(1, geometry.size.height - grip)
            let minimum = min(minimumDraft, available)
            let maximum = max(minimum, available - minimumSource)
            let resting = min(maximum, max(minimum, available * fraction))
            let active = min(maximum, max(minimum, resting - drag))

            VStack(spacing: 0) {
                source().frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsDraft {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor))
                        .frame(height: 1)
                        .overlay {
                            Capsule().fill(.secondary.opacity(0.6)).frame(width: 34, height: 3)
                        }
                        .frame(height: grip)
                        .background(.windowBackground)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active: NSCursor.rowResize.set()
                            case .ended: NSCursor.arrow.set()
                            }
                        }
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                            .updating($drag) { value, offset, _ in offset = value.translation.height }
                            .onEnded { value in
                                let height = min(maximum, max(minimum, resting - value.translation.height))
                                if height != resting { fraction = height / available }
                            })
                        .help("上下拖动以调整源码和中译英面板的高度")
                        .accessibilityLabel("中译英面板高度")
                        .accessibilityValue("\(Int(active.rounded()))")
                        .accessibilityAdjustableAction { direction in
                            let step: CGFloat = direction == .increment ? 32 : -32
                            let height = min(maximum, max(minimum, resting + step))
                            if height != resting { fraction = height / available }
                        }
                    draft().frame(height: active)
                }
            }
        }
        .frame(minHeight: minimumSource + (showsDraft ? grip + minimumDraft : 0))
    }
}
