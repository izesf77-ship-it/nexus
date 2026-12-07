//
//  QRCodeView.swift
//  NexusAndroid
//
//  QR-код профиля. Матрицу считает общий NXQRCode, здесь только отрисовка:
//  один Path на весь код, поэтому 25–45 модулей не превращаются в сотни View.
//

import SwiftUI
import NexusCore

enum NexusProfileLink {
    static let host = "https://nexus.valhalla.zoomix-one.ru"

    static func string(for username: String) -> String {
        "\(host)/u/\(username.lowercased())"
    }
}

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
    }
}
