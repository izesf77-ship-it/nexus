//
//  ProfileQR.swift
//  NEXUS
//
//  Ссылка на профиль и QR-код к ней. Формат повторяет привычный по Telegram:
//  короткий адрес /u/<username> открывает приложение и чат с человеком, а QR
//  нужен для встречи вживую — навёл камеру и не диктуешь имя по буквам.
//
//  Матрицу считает NXQRCode (общий слой), здесь только отрисовка: один Path
//  на весь код, поэтому экран не зависит от количества модулей.
//

import SwiftUI
import UIKit

enum NexusProfileLink {
    /// Публичный адрес сайта. Тот же хост, что зашит в APIClient.
    static let host = "https://nexus.valhalla.zoomix-one.ru"

    static func url(for username: String) -> URL? {
        let clean = username
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !clean.isEmpty else { return nil }
        return URL(string: "\(host)/u/\(clean)")
    }

    static func string(for username: String) -> String {
        url(for: username)?.absoluteString ?? "\(host)/u/"
    }

    /// Разбирает и внешнюю ссылку, и внутреннюю схему:
    /// nexus://u/name (здесь «u» — host) и https://…/u/name.
    static func username(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let name: String
        if url.scheme?.lowercased() == "nexus", url.host?.lowercased() == "u" {
            guard let first = parts.first else { return nil }
            name = first.lowercased()
        } else {
            guard parts.count >= 2, parts[0].lowercased() == "u" else { return nil }
            name = parts[1].lowercased()
        }
        guard name.count >= 2 else { return nil }
        return name
    }
}

/// QR-код как один путь: на экране 25–45 модулей, отдельные View на каждый
/// модуль тут не нужны и заметно дороже.
struct NXQRCodeView: View {
    let text: String
    let side: CGFloat

    var body: some View {
        let matrix = NXQRCode.matrix(for: text) ?? []
        let count = CGFloat(max(matrix.count, 1))
        let module = (side / count).rounded(.down)
        let inset = (side - module * count) / 2

        return Path { path in
            for (row, line) in matrix.enumerated() {
                for (column, dark) in line.enumerated() where dark {
                    path.addRect(CGRect(x: inset + CGFloat(column) * module,
                                        y: inset + CGFloat(row) * module,
                                        width: module,
                                        height: module))
                }
            }
        }
        .fill(Color.black)
        .frame(width: side, height: side)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityLabel("QR-код профиля")
    }
}

struct ProfileQRSheet: View {
    let username: String
    let displayName: String
    var verified: Bool = false
    @Environment(\.dismiss) private var dismiss

    @State private var copied = false

    private var link: String { NexusProfileLink.string(for: username) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    VStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Text(displayName)
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(NXColor.text)
                            if verified {
                                NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 20))
                            }
                        }
                        Text("@\(username)")
                            .font(NXFont.captionMedium)
                            .foregroundStyle(NXColor.accent)
                    }
                    .padding(.top, 8)

                    NXQRCodeView(text: link, side: 250)
                        .padding(14)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .shadow(color: Color.black.opacity(0.18), radius: 24, y: 10)

                    Text("Наведите камеру — откроется чат со мной в Nexus.")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)

                    VStack(spacing: 10) {
                        HStack(spacing: 8) {
                            Text(link)
                                .font(NXFont.monoSmall)
                                .foregroundStyle(NXColor.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            Button {
                                UIPasteboard.general.string = link
                                copied = true
                                Haptics.tap()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                                    copied = false
                                }
                            } label: {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(NXColor.accent)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 46)
                        .background(NXColor.field, in: RoundedRectangle(cornerRadius: 13, style: .continuous))

                        HStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = link
                                copied = true
                                Haptics.tap()
                            } label: {
                                Label(copied ? "Скопировано" : "Копировать",
                                      systemImage: copied ? "checkmark" : "link")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(NXColor.accent)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 48)
                                    .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            ShareLink(item: link,
                                      subject: Text("Мой профиль в Nexus"),
                                      message: Text("Напишите мне в Nexus: @\(username)")) {
                                Label("Поделиться", systemImage: "square.and.arrow.up")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(NXColor.accentText)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 48)
                                    .background(NXColor.accentSolid, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                    }
                    .padding(.top, 4)

                    Text("Ссылка открывает приложение на Android и iPhone. Если Nexus ещё не установлен, человек увидит страницу с кнопкой загрузки.")
                        .font(.system(size: 12))
                        .foregroundStyle(NXColor.textTertiary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 24)
                }
                .padding(.horizontal, NXMetric.screenPadding)
            }
            .background(NXScreenBackground())
            .navigationTitle("QR-код профиля")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") { dismiss() }
                }
            }
        }
    }
}
