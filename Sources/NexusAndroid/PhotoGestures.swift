// SkipSwiftUI and Foundation provide different CGSize types on Android.
// Keep gesture values in the same module as GeometryReader.
import SwiftUI

struct NXZoomablePhoto: View {
    let image: Image
    let dismiss: () -> Void
    let turn: (Int) -> Void
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var pan = CGSize.zero
    @State private var origin = CGSize.zero

    var body: some View {
        GeometryReader { geo in
            image.resizable().scaledToFit()
                .scaleEffect(scale).offset(x: pan.width, y: pan.height)
                .frame(width: geo.size.width, height: geo.size.height)
                .background(Color.black.opacity(0.001))
                .gesture(magnify(in: geo.size))
                .simultaneousGesture(drag(in: geo.size))
                .onTapGesture(count: 2) {
                    scale = scale > 1 ? 1 : 2.5
                    lastScale = scale
                    pan = .zero
                    origin = .zero
                }
        }
    }

    private func magnify(in size: CGSize) -> some Gesture {
        MagnifyGesture().onChanged { value in
            scale = min(4, max(1, lastScale * value.magnification))
            pan = NXPhotoMotion.clamped(pan, in: size, scale: scale)
        }.onEnded { _ in
            lastScale = scale
            origin = pan
        }
    }

    private func drag(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 12).onChanged { value in
            if scale > 1 {
                let proposed = CGSize(width: origin.width + value.translation.width,
                                      height: origin.height + value.translation.height)
                pan = NXPhotoMotion.clamped(proposed, in: size, scale: scale)
            } else if abs(value.translation.height) > abs(value.translation.width) {
                pan = CGSize(width: 0, height: max(0, value.translation.height))
            }
        }.onEnded { value in
            if scale > 1 { origin = pan; return }
            pan = .zero
            switch NXPhotoMotion.action(value.translation) {
            case .dismiss: dismiss()
            case .previous: turn(-1)
            case .next: turn(1)
            case .none: break
            }
        }
    }
}

enum NXPhotoMotion {
    enum Action { case dismiss, previous, next, none }
    static func action(_ delta: CGSize) -> Action {
        if abs(delta.height) > abs(delta.width) { return delta.height > 130 ? .dismiss : .none }
        if abs(delta.width) < 60 { return .none }
        return delta.width < 0 ? .next : .previous
    }

    static func clamped(_ value: CGSize, in size: CGSize, scale: CGFloat) -> CGSize {
        let maxX = max(0, size.width * (scale - 1) / 2)
        let maxY = max(0, size.height * (scale - 1) / 2)
        return CGSize(width: min(max(value.width, -maxX), maxX),
                      height: min(max(value.height, -maxY), maxY))
    }
}
