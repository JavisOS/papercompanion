import SwiftUI

extension View {
    func paperGlass(cornerRadius: CGFloat = 16, interactive: Bool = false) -> some View {
        modifier(PaperGlass(radius: cornerRadius, interactive: interactive))
    }

    func paperCanvas() -> some View {
        background { PaperCanvas() }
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
