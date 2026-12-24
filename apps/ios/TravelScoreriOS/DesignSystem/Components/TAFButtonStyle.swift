//
//  TAFButtonStyle.swift
//  TravelScoreriOS
//
//  Created by Lama Yassine on 3/4/26.
//

import SwiftUI

enum TAFButtonVariant {
    case primary
    case secondary
    case ghost
}

struct TAFButtonStyle: ButtonStyle {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    let variant: TAFButtonVariant

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .frame(minHeight: 52)
            .background(background(configuration: configuration))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(isEnabled ? 1 : 0.56)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }

    private var foreground: Color {
        switch variant {
        case .primary: return .white
        case .secondary: return TAFColor.textPrimary
        case .ghost: return TAFColor.ocean
        }
    }

    @ViewBuilder
    private func background(configuration: Configuration) -> some View {
        switch variant {
        case .primary:
            LinearGradient(
                colors: [TAFColor.ocean, TAFColor.oceanSoft],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

        case .secondary:
            TAFColor.surfaceAlt

        case .ghost:
            Color.clear
        }
    }
}
