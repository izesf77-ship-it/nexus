import SwiftUI
#if os(iOS)
import UIKit
#endif

// Both applications supply the same theme tokens, including the contrast
// colour for user-defined accents. No fixed white labels on tinted buttons.
extension EnvironmentValues {
    var nxTools: NXPalette {
        #if canImport(NexusCore)
        nx
        #else
        NXThemeStore.shared.palette
        #endif
    }
}

extension NXPalette {
    // Composited over the actual field, card or sheet rather than assuming
    // every secondary label sits on the main application background.
    var toolSecondary: Color { text.opacity(0.75) }
}

struct NXToolHeader: View {
    let title: String
    var action = "Готово"
    let close: () -> Void
    @Environment(\.nxTools) private var p
    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.title2.bold()).foregroundStyle(p.text)
            Spacer(minLength: 0)
            Button(action: close) {
                Text(action).font(.subheadline.bold()).padding(.horizontal, 12)
                    .padding(.vertical, 8).background(p.card, in: Capsule())
                    .foregroundStyle(p.text).frame(minHeight: 44)
            }.buttonStyle(.plain)
        }
    }
}

struct NXToolTabs: View {
    let titles: [String]
    let selected: Int
    let choose: (Int) -> Void
    @Environment(\.nxTools) private var p
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<titles.count, id: \.self) { i in
                Button { choose(i) } label: {
                    Text(titles[i]).font(.subheadline.bold()).multilineTextAlignment(.center)
                        .padding(.horizontal, 3).frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(selected == i ? p.text : p.toolSecondary)
                        .background(selected == i ? p.card : Color.clear, in: Capsule())
                }.buttonStyle(.plain)
                .accessibilityLabel(Text(titles[i] + (selected == i ? ", выбрано" : "")))
            }
        }.padding(3).background(p.text.opacity(0.07), in: Capsule())
    }
}

struct NXToolSearch: View {
    let hint: String
    @Binding var query: String
    @Environment(\.nxTools) private var p
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(p.toolSecondary)
            TextField(hint, text: $query).textFieldStyle(.plain).foregroundStyle(p.text)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(p.toolSecondary)
                        .frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel(Text("Очистить поиск"))
            }
        }.padding(.leading, 14).frame(minHeight: 46).background(p.field, in: RoundedRectangle(cornerRadius: 15))
    }
}

struct NXToolAction: View {
    let title: String
    let icon: String
    var primary = false
    let perform: () -> Void
    @Environment(\.nxTools) private var p
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: perform) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                Text(title).multilineTextAlignment(.center)
            }.font(.headline).padding(.horizontal, 10).padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 50)
                .foregroundStyle(primary ? p.accentText : p.text)
                .background(primary ? p.accentSolid : p.card, in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain).opacity(enabled ? 1 : 0.48)
    }
}

struct NXToolHint: View {
    let icon: String
    let text: String
    @Environment(\.nxTools) private var p
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
        }.font(.footnote).foregroundStyle(p.toolSecondary).padding(.horizontal, 4)
    }
}

struct NXToolEmpty: View {
    let icon: String
    let title: String
    let hint: String
    @Environment(\.nxTools) private var p
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.title2).foregroundStyle(p.accentText)
                .frame(width: 52, height: 52).background(p.accentSolid, in: Circle()).padding(.bottom, 4)
            Text(title).font(.headline).foregroundStyle(p.text)
            Text(hint).font(.subheadline).foregroundStyle(p.toolSecondary)
        }.multilineTextAlignment(.center).padding(18).frame(maxWidth: .infinity)
    }
}

struct NXToolText: View {
    let text: String
    let copyable: Bool
    @State private var copied = false
    @Environment(\.nxTools) private var p
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(iOS)
            Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            #else
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
            #endif
            if copyable {
                Divider()
                Button {
                    #if os(iOS)
                    UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                    #else
                    UIPasteboard.general.string = text
                    #endif
                    copied = true
                } label: {
                    Label(copied ? "Скопировано" : "Копировать", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.plain)
            }
        }.foregroundStyle(p.text).padding(16).background(p.card, in: RoundedRectangle(cornerRadius: 18))
        .onChange(of: text) { _, _ in copied = false }
    }
}

struct NXTranscriptPanel: View {
    let russian: Bool
    let choose: (Int) -> Void
    let status: String
    let busy: Bool
    var progress: Double? = nil
    var download: String? = nil
    let retry: () -> Void
    let words: String
    let close: () -> Void
    @Environment(\.nxTools) private var p
    var body: some View {
        VStack(spacing: 12) {
            NXToolHeader(title: "Расшифровка", close: close)
            NXToolTabs(titles: ["Русский", "English"], selected: russian ? 0 : 1, choose: choose)
            ScrollView {
                VStack(spacing: 14) {
                    if !status.isEmpty {
                        VStack(spacing: 12) {
                            if let progress { ProgressView(value: progress) }
                            else if busy { ProgressView() }
                            else { Image(systemName: download == nil ? "mic" : "arrow.down.circle").font(.title2) }
                            Text(status).font(.subheadline).multilineTextAlignment(.center)
                        }.foregroundStyle(p.toolSecondary).padding(18).frame(maxWidth: .infinity)
                            .background(p.card, in: RoundedRectangle(cornerRadius: 18))
                        if !busy {
                            NXToolAction(title: download ?? "Повторить",
                                icon: download == nil ? "arrow.clockwise" : "arrow.down",
                                primary: download != nil, perform: retry)
                        }
                    }
                    if !words.isEmpty { NXToolText(text: words, copyable: !busy) }
                    NXToolHint(icon: "lock.fill", text: "Речь распознаётся на устройстве. Текст не сохраняется в истории.")
                }.padding(.vertical, 4)
            }
        }.padding(16).background(p.bg).tint(p.accent)
    }
}
