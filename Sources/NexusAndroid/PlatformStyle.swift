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
            Image(systemName: symbol == "ellipsis" ? "nx.more" : (symbol == "video" ? "nx.video" : symbol)).font(.system(size: 15.5, weight: .semibold))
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

struct NXAuthBack: View {
    let action: () -> Void
    @Environment(\.nx) private var p
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                Text("Назад").font(.system(size: 14, weight: .medium))
            }.foregroundStyle(p.textSecondary).frame(minWidth: 68, minHeight: 44, alignment: .leading)
        }.buttonStyle(.plain)
    }
}

struct NXAuthButton: View {
    let title: String
    var primary = true
    var enabled = true
    var busy = false
    let action: () -> Void
    @Environment(\.nx) private var p
    var body: some View {
        Button(action: action) {
            ZStack {
                if busy { ProgressView().tint(p.accentText) }
                else {
                    Text(title).font(.system(size: primary ? 17 : 16.5, weight: .semibold))
                        .foregroundStyle(primary ? p.accentText : p.text)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 52)
            .background(primary ? p.accentSolid.opacity(enabled || busy ? 1 : 0.32) : p.card,
                        in: RoundedRectangle(cornerRadius: 15))
            .overlay {
                if !primary { RoundedRectangle(cornerRadius: 15).stroke(p.hairline, lineWidth: 1) }
            }
            .shadow(color: p.accent.opacity(primary && enabled ? 0.22 : 0), radius: 14, y: 7)
        }.buttonStyle(.plain).disabled(!enabled || busy)
    }
}

extension View {
    /// Material defaults to 56 dp even inside a plain field. Set the inner
    /// insets instead of clipping the editor so wrapped text can still grow.
    func nxCompactInput(leading: Double = 4) -> some View {
        #if os(Android)
        return self.textFieldContentPadding(top: 10, leading: leading, bottom: 10, trailing: 4)
            .frame(minHeight: 44)
        #else
        return self
        #endif
    }
}

/// Shared search chrome for sheets with scrollable results.
struct NXSheetSearch: View {
    @Binding var query: String
    let placeholder: String
    var submit: () -> Void = {}
    @Environment(\.nx) private var p

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(p.textSecondary)
            TextField(placeholder, text: $query)
                .textFieldStyle(.plain).font(p.font(16)).foregroundStyle(p.text)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search).onSubmit { submit() }
                .nxCompactInput()
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(p.textSecondary).frame(width: 40, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Очистить поиск")
            }
        }
        .padding(.leading, 14).padding(.trailing, 6).frame(minHeight: 44)
        .background(p.field, in: RoundedRectangle(cornerRadius: 13))
    }
}
