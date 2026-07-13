import SwiftUI

/// Shared visual language for every rescuer-facing surface.
///
/// Semantic colours are intentionally small and strict:
/// red = SOS/danger/destructive, blue = operational emphasis, purple = mesh,
/// grey = unavailable/lost. Ordinary controls keep the system primary colour.
/// Liquid Glass is system-rendered so Reduce
/// Transparency and the other accessibility appearance preferences remain
/// authoritative.
enum SoteriaDesign {
    static let emergency = Color.red
    static let normal = Color.blue
    static let mesh = Color.purple
    static let unavailable = Color.gray
    static let cardRadius: CGFloat = 22
    static let pagePadding: CGFloat = 14
}

private struct SoteriaGlassCard: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency {
            content
                .background(Color(.secondarySystemGroupedBackground), in: shape)
                .overlay(shape.strokeBorder(.quaternary))
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

extension View {
    func soteriaGlassCard(radius: CGFloat = SoteriaDesign.cardRadius) -> some View {
        modifier(SoteriaGlassCard(radius: radius))
    }

    /// Canonical band-row bubble used by the list and map sheet.
    func soteriaBandBubble() -> some View {
        padding(14).soteriaGlassCard()
    }
}

struct SoteriaBackdrop: View {
    var body: some View {
        LinearGradient(
            colors: [
                Color(.systemGroupedBackground),
                SoteriaDesign.normal.opacity(0.08),
                SoteriaDesign.mesh.opacity(0.06),
                Color(.systemGroupedBackground)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }
}
