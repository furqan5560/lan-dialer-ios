import SwiftUI

struct GlassButtonStyle: ButtonStyle {
    var tint: Color = .primary
    var cornerRadius: CGFloat = 18

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        configuration.label
            .background(.ultraThinMaterial, in: shape)
            .background(tint.opacity(configuration.isPressed ? 0.24 : 0.12), in: shape)
            .overlay {
                shape.strokeBorder(.white.opacity(configuration.isPressed ? 0.62 : 0.36), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}
