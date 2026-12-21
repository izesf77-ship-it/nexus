import SwiftUI

/// Shared by the profile and settings tabs on both platforms.
struct NXAccountBackdrop: View {
    let base: Color
    let accent: Color

    var body: some View {
        ZStack {
            base
            RadialGradient(colors: [accent.opacity(0.19), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 345)
            RadialGradient(colors: [Color(hex: 0x8B6CFF).opacity(0.15), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 315)
        }
        .ignoresSafeArea()
    }
}

/// Keep equivalent SF Symbols and Android icon aliases in the same colour family.
struct NXAccountIcon: View {
    let symbol: String
    let fallback: Color

    private var tone: Color {
        switch symbol {
        case "person.crop.circle", "info.circle": return Color(hex: 0x206FE3)
        case "envelope", "photo", "photo.on.rectangle.angled": return Color(hex: 0x008BAB)
        case "lock", "key.horizontal", "lock.square.stack", "bell", "bell.badge": return Color(hex: 0xDE5440)
        case "shield", "shield.lefthalf.filled", "hand.tap": return Color(hex: 0xD67416)
        case "iphone", "iphone.gen3", "laptopcomputer", "lock.shield": return Color(hex: 0x079770)
        case "paintpalette", "sparkles", "hand.raised": return Color(hex: 0x8051D6)
        case "lifepreserver", "questionmark.circle": return Color(hex: 0xD13B7B)
        case "internaldrive", "folder", "doc.text": return Color(hex: 0x596C89)
        default: return fallback
        }
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(tone, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .fill(LinearGradient(colors: [Color.white.opacity(0.14), .clear],
                                         startPoint: .top, endPoint: .bottom))
                    .allowsHitTesting(false)
            }
    }
}

struct NXAccountIdentity: View {
    let name: String
    let username: String
    let bio: String?
    let verified: Bool
    let text: Color
    let secondary: Color
    let accent: Color

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                Text(name)
                    .font(.system(size: 23, weight: .bold))
                    .foregroundStyle(text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if verified { NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 23)) }
            }
            HStack(spacing: 6) {
                Text(username.isEmpty ? "Профиль" : "@" + username)
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(accent)
            if let bio, !bio.isEmpty {
                Text(bio)
                    .font(.system(size: 14))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
