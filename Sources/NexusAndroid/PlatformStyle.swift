import SwiftUI

/// Same tint and endpoints as iOS NXScreenBackground, using the active chat theme.
struct NXScreenBackground: View {
    @Environment(\.nx) private var p
    var body: some View {
        ZStack {
            p.bg
            LinearGradient(colors: [p.accent.opacity(0.055), Color.clear],
                           startPoint: .top, endPoint: .center)
        }.ignoresSafeArea()
    }
}

struct NXCircleAction: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @Environment(\.nx) private var p

    var body: some View {
        Button {
            AndroidBridge.tapFeedback()
            action()
        } label: {
            Image(systemName: symbol).font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(symbol == "person.2" ? p.textSecondary : p.text)
                .frame(width: 38, height: 38)
                .background(p.field.opacity(0.78), in: Circle())
                .overlay { Circle().stroke(p.hairline, lineWidth: 1) }
                .frame(width: 44, height: 44)
        }.buttonStyle(.plain).accessibilityLabel(Text(label))
    }
}

struct NXToolbarLabel: View {
    let title: String
    @Environment(\.nx) private var p
    var body: some View {
        Text(title).font(.system(size: 15, weight: .medium))
            .lineLimit(1).minimumScaleFactor(0.78)
            .foregroundStyle(p.text).padding(.horizontal, 14).frame(height: 40)
            .background(p.card.opacity(0.94), in: Capsule())
            .overlay { Capsule().stroke(p.hairline, lineWidth: 0.6) }
            .shadow(color: Color.black.opacity(0.06), radius: 7, y: 3)
    }
}
