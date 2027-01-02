import Foundation
import SwiftUI

enum OfficeMotion {
    static let snappy = Animation.spring(response: 0.22, dampingFraction: 0.88, blendDuration: 0.04)
    static let fast = Animation.spring(response: 0.16, dampingFraction: 0.86, blendDuration: 0.03)
    static let gentle = Animation.spring(response: 0.26, dampingFraction: 0.90)
    static let sidebar = Animation.spring(response: 0.30, dampingFraction: 0.88, blendDuration: 0.05)
}

struct SnappyPressButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.95
    var elevated: Bool = true

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        let base = configuration.label
            .offset(y: configuration.isPressed ? 0.8 : 0.0)
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .brightness(configuration.isPressed ? -0.03 : 0.0)
        if elevated {
            base
                .shadow(
                    color: Color.black.opacity(configuration.isPressed ? 0.04 : 0.10),
                    radius: configuration.isPressed ? 1 : 3,
                    x: 0,
                    y: configuration.isPressed ? 0.5 : 1.5
                )
                .animation(OfficeMotion.fast, value: configuration.isPressed)
        } else {
            base
                .animation(OfficeMotion.fast, value: configuration.isPressed)
        }
    }
}
