import SwiftUI

/// Liquid Glass came with macOS 26. Older systems get plain surfaces of the same shape.
/// It's for controls that float over content: lists, diffs and forms stay solid so they're easy to read.
extension View {
    @ViewBuilder func glassSurface(_ radius: CGFloat, isActive: Bool = true) -> some View {
        if #available(macOS 26, *) {
            glassEffect(isActive ? .regular : .identity, in: .rect(cornerRadius: radius))
        } else {
            background(isActive ? Theme.border.opacity(0.35) : .clear, in: RoundedRectangle(cornerRadius: radius))
        }
    }

    /// For the views inside, unless they pick a style of their own.
    @ViewBuilder func glassButtons() -> some View {
        if #available(macOS 26, *) { buttonStyle(NeutralGlass()) } else { self }
    }

    /// The main action of a view.
    @ViewBuilder func prominentButton() -> some View {
        if #available(macOS 26, *) { buttonStyle(.glassProminent).tint(Theme.fill) } else { buttonStyle(.borderedProminent) }
    }
}

/// Glass takes on the tint around it, which would make every button look like the main one.
@available(macOS 26, *)
private struct NeutralGlass: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Button(configuration).buttonStyle(.glass).tint(nil) }
}

/// Lets neighbouring glass surfaces share what's behind them, as the system's own toolbars do.
struct GlassGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if #available(macOS 26, *) { GlassEffectContainer(spacing: 0) { content } } else { content }
    }
}

/// Behind the toolbar. On macOS 26 the graph scrolls through underneath, faded enough to keep the buttons readable.
struct ToolbarBackdrop: View {
    static var isClear: Bool { if #available(macOS 26, *) { true } else { false } }
    var body: some View {
        LinearGradient(stops: [.init(color: Theme.background.opacity(0.94), location: 0), .init(color: Theme.background.opacity(0.7), location: 1)], startPoint: .top, endPoint: .bottom)
            .allowsHitTesting(false)
    }
}
