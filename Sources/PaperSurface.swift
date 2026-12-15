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

/// One shared glass surface. Only the selection moves, so adjacent segments
/// don't stack glass layers or change the layout as the user switches tabs.
struct PaperGlassPicker<Choice: Hashable>: View {
    let label: String
    let choices: [Choice]
    @Binding var selection: Choice
    let title: KeyPath<Choice, String>
    var compact = false

    @Namespace private var track
    @FocusState private var focus: Choice?
    @ViewState private var hovered: Choice?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        HStack(spacing: 0) {
            ForEach(choices, id: \.self) { choice in
                let selected = selection == choice
                Button {
                    if !selected { selection = choice }
                } label: {
                    Text(choice[keyPath: title])
                        .font(.system(size: compact ? 12 : 13, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.8))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: compact ? 23 : 28)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .background {
                    if selected {
                        Capsule()
                            .fill(Color.white.opacity(scheme == .dark ? 0.22 : 0.85))
                            .overlay {
                                Capsule().strokeBorder(contrast == .increased ? Color.primary : Color.primary.opacity(0.12))
                            }
                            .shadow(color: .black.opacity(0.13), radius: 2, y: 1)
                            .matchedGeometryEffect(id: "selection", in: track)
                    } else if hovered == choice {
                        Capsule().fill(Color.primary.opacity(0.07))
                    }
                }
                .onHover { inside in
                    if inside { hovered = choice }
                    else if hovered == choice { hovered = nil }
                }
                .focused($focus, equals: choice)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .paperGlass(cornerRadius: compact ? 14.5 : 17)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: selection)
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
                if choices[next] != selection { selection = choices[next] }
            }
            return .handled
        }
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
