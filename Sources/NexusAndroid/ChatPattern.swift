// Android Foundation and SkipSwiftUI both define geometry types.
// Use the SwiftUI versions throughout, including GeometryReader and Path.
import SwiftUI
import NexusCore

struct NXChatBackgroundView: View {
    let preset: NXChatBackgroundPreset
    var dark: Bool

    private var colors: [UInt32] { dark ? preset.dark : preset.light }

    private var tint: Color {
        dark ? Color.white.opacity(0.16) : Color(hex: 0x4F46E5).opacity(0.10)
    }

    var body: some View {
        LinearGradient(colors: colors.map { Color(hex: $0) },
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                GeometryReader { geo in
                    pattern(size: geo.size)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .opacity(preset.isDark ? 0.5 : 0.65)
                }.clipped().allowsHitTesting(false)
            }
            .ignoresSafeArea(edges: .bottom)
    }

    @ViewBuilder private func pattern(size: CGSize) -> some View {
        switch preset.pattern {
        case .none:
            EmptyView()
        case .dots:
            patternPath(size).fill(tint)
        case .waves:
            patternPath(size).stroke(tint, lineWidth: 1.2)
        case .lines:
            patternPath(size).stroke(tint, lineWidth: 0.9)
        case .grid:
            patternPath(size).stroke(tint, lineWidth: 0.8)
        case .contours:
            patternPath(size).stroke(tint.opacity(0.7), lineWidth: 1)
        }
    }

    // The paths follow iOS NXPatternView. Use a single path per wallpaper
    // so the pattern contributes no extra rows to the scrolling message list.
    private func patternPath(_ size: CGSize) -> Path {
        var path = Path()
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return path }
        switch preset.pattern {
        case .none: break
        case .dots:
            for row in 0..<14 {
                for col in 0..<9 {
                    let x = CGFloat(col) * size.width / 8 + (row % 2 == 0 ? 0 : 12)
                    let y = CGFloat(row) * size.height / 13
                    path.addEllipse(in: CGRect(x: x, y: y, width: 2.6, height: 2.6))
                }
            }
        case .grid:
            var x: CGFloat = 0
            while x < size.width {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                x += 34
            }
            var y: CGFloat = 0
            while y < size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += 34
            }
        case .lines:
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 26
            }
        case .waves:
            for row in 0..<5 {
                let y = size.height * (0.18 + CGFloat(row) * 0.17)
                var x: CGFloat = -20
                path.move(to: CGPoint(x: x, y: y))
                while x < size.width + 20 {
                    path.addQuadCurve(to: CGPoint(x: x + 80, y: y),
                                      control: CGPoint(x: x + 40, y: y + (row % 2 == 0 ? 26 : -26)))
                    x += 80
                }
            }
        case .contours:
            for index in 0..<7 {
                let inset = CGFloat(index) * 26
                let width = size.width * 1.3 - inset * 2
                let height = size.height * 1.2 - inset * 2
                if width > 0 && height > 0 {
                    let x = -size.width * 0.15 + inset
                    let y = -size.height * 0.1 + inset
                    path.addEllipse(in: CGRect(x: x, y: y, width: width, height: height))
                }
            }
        }
        return path
    }
}
