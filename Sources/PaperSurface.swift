import SwiftUI

extension View {
    func paperGlass(cornerRadius: CGFloat = 16, interactive: Bool = false) -> some View {
        modifier(PaperGlass(radius: cornerRadius, interactive: interactive))
    }

    func paperCanvas() -> some View {
        background { PaperCanvas() }
    }

    func paperRoundAction() -> some View {
        labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .paperAction()
    }

    @ViewBuilder func paperAction(primary: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if primary { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if primary { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
        #else
        if primary { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        #endif
    }
}

/// The system may coalesce adjacent toolbar groups. Give standalone actions
/// their own circular surface and opt out of the system's shared backdrop.
struct PaperToolbarCircle<Content: View>: ToolbarContent {
    @ViewBuilder let content: () -> Content

    var body: some ToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            ToolbarItem(placement: .primaryAction) {
                content().paperRoundAction()
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction, content: content)
        }
        #else
        ToolbarItem(placement: .primaryAction, content: content)
        #endif
    }
}

/// Only the released choice is bound to the model. A panel change can clear a
/// PDF selection or start a translation, so previews must stay local.
struct PaperGlassPicker<Choice: Hashable>: View {
    let label: String
    let choices: [Choice]
    @Binding var selection: Choice
    let title: KeyPath<Choice, String>
    var compact = false

    @GestureState private var contact: DragGesture.Value?
    @FocusState private var focus: Choice?
    @ViewState private var hovered: Choice?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutDirection) private var direction

    private var solid: Bool { reduceTransparency || contrast == .increased }

    var body: some View {
        GeometryReader { proxy in
            let track = GlassTrack(width: proxy.size.width, height: proxy.size.height,
                                   count: choices.count, rightToLeft: direction == .rightToLeft)
            let preview = contact.flatMap { track.target(at: $0.location) }
            let index = preview ?? choices.firstIndex(of: selection) ?? 0
            ZStack {
                Capsule()
                    .fill(solid ? AnyShapeStyle(.background) : AnyShapeStyle(.thinMaterial))
                    .overlay { Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.075 : 0.055)) }
                    .overlay { Capsule().strokeBorder(Color.primary.opacity(solid ? 0.35 : 0.10)) }
                lens(track: track, index: index, pressed: preview != nil)
                HStack(spacing: 0) {
                    ForEach(choices, id: \.self) { choice in
                        segment(choice, highlighted: choices[index] == choice)
                    }
                }
                .padding(GlassTrack.inset)
            }
            .overlay {
                // One pointer handler for a click and a scrub. The buttons
                // underneath continue to own keyboard and VoiceOver actions.
                Color.clear
                    .contentShape(Capsule())
                    .gesture(pointerGesture(track))
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            hovered = track.target(at: point).map { choices[$0] }
                        case .ended: hovered = nil
                        }
                    }
                    .accessibilityHidden(true)
            }
        }
        .frame(height: (compact ? 23 : 28) + 2 * GlassTrack.inset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard let focus, let start = choices.firstIndex(of: focus),
                  press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else {
                return .ignored
            }
            let forward = (press.key == .rightArrow) == (direction == .leftToRight)
            let next = start + (forward ? 1 : -1)
            if choices.indices.contains(next) {
                self.focus = choices[next]
                choose(choices[next])
            }
            return .handled
        }
    }

    private func choose(_ choice: Choice) {
        guard choice != selection else { return }
        selection = choice
    }

    private func pointerGesture(_ track: GlassTrack) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .updating($contact) { value, state, _ in state = value }
            .onEnded { value in
                guard let index = track.target(at: value.location) else { return }
                choose(choices[index])
            }
    }

    private func segment(_ choice: Choice, highlighted: Bool) -> some View {
        Button { choose(choice) } label: {
            Text(choice[keyPath: title])
                .font(.system(size: compact ? 12 : 13, weight: highlighted ? .semibold : .medium))
                .foregroundStyle(Color.primary.opacity(highlighted || solid ? 1 : 0.8))
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if contact == nil, !highlighted, hovered == choice {
                        Capsule().fill(Color.primary.opacity(0.07))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($focus, equals: choice)
        .accessibilityAddTraits(selection == choice ? .isSelected : [])
    }

    private func lens(track: GlassTrack, index: Int, pressed: Bool) -> some View {
        let lifted = pressed && !reduceMotion
        let center = track.center(of: index)
        let point = lifted ? contact?.location : nil
        let x = point.map { track.position(at: $0) } ?? center
        let progress = x / max(1, track.width)
        let stretch = min(1, 2 * abs(x - center) / max(1, track.slotWidth))
        let height = track.height - 2 * GlassTrack.inset
        let shape = Capsule()

        // A single glass lens over a material track. Its rim catches the light
        // as it crosses the gaps. Only lift and settling use a spring.
        return Color.clear
            .frame(width: track.slotWidth, height: height)
            .paperGlass(cornerRadius: height / 2, interactive: true)
            .overlay {
                shape.fill(Color.white.opacity(scheme == .dark ? 0.16 : 0.55))
                if lifted && !solid {
                    shape.strokeBorder(
                        RadialGradient(colors: [.white.opacity(0.85), .white.opacity(0.12)],
                                       center: UnitPoint(x: 1 - progress, y: 0.1),
                                       startRadius: 0, endRadius: track.slotWidth * 0.74),
                        lineWidth: 1.2
                    )
                } else {
                    shape.strokeBorder(Color.primary.opacity(solid ? 0.65 : 0.10))
                }
            }
            .shadow(color: .black.opacity(lifted ? 0.22 : 0.10), radius: lifted ? 4 : 1.5, y: lifted ? 2 : 1)
            .scaleEffect(x: lifted ? 1.04 + 0.08 * stretch : 1, y: lifted ? 1.14 - 0.06 * stretch : 1)
            .position(x: x, y: track.height / 2)
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: pressed)
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: selection)
            .allowsHitTesting(false)
    }
}

private struct PaperGlass: ViewModifier {
    let radius: CGFloat
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency || contrast == .increased {
            content.background(.background, in: shape)
                .overlay { shape.strokeBorder(Color.primary.opacity(0.25)).allowsHitTesting(false) }
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            } else {
                content.background(.regularMaterial, in: shape)
            }
            #else
            content.background(.regularMaterial, in: shape)
            #endif
        }
    }
}

private struct PaperCanvas: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            if !reduceTransparency {
                LinearGradient(colors: [
                    Color.blue.opacity(scheme == .dark ? 0.16 : 0.10),
                    Color.cyan.opacity(0.025), Color.indigo.opacity(0.09)
                ], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .allowsHitTesting(false)
    }
}
