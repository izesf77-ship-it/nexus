//
//  RecoveryKeyCodec.swift
//  Nexus
//
//  Ключ восстановления: 20 байт энтропии и их текстовое представление base32
//  без padding — ровно 32 символа. Разбор, форматирование и генерация не
//  зависят от платформы, поэтому живут в общем слое: человек должен уметь
//  ввести один и тот же ключ на iPhone и на Android и попасть в один аккаунт.
//

import Foundation

enum RecoveryKeyError: LocalizedError, Equatable {
    case malformedKey
    case randomSource(String)

    var errorDescription: String? {
        switch self {
        case .malformedKey:
            return "Ключ состоит из 32 символов: латинские буквы и цифры 2–7"
        case .randomSource(let detail):
            return "Нет источника случайных чисел: \(detail)"
        }
    }
}

struct RecoveryKey: Equatable {
    static let rawByteCount = 20
    static let textLength = 32

    private static let alphabet: [Character] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    let text: String
    let raw: Data

    /// Группы по четыре символа — так ключ читается и диктуется.
    var grouped: String {
        stride(from: 0, to: text.count, by: 4).map { offset in
            let start = text.index(text.startIndex, offsetBy: offset)
            let end = text.index(start, offsetBy: min(4, text.count - offset))
            return String(text[start..<end])
        }.joined(separator: " ")
    }

    static func generate(using store: SecretStore) throws -> RecoveryKey {
        let raw = try store.random(rawByteCount)
        guard raw.count == rawByteCount else {
            throw RecoveryKeyError.randomSource("длина \(raw.count) вместо \(rawByteCount)")
        }
        return RecoveryKey(text: encode(raw), raw: raw)
    }

    /// Разбирает то, что человек ввёл или вставил. Пробелы и дефисы — это
    /// форматирование, а не данные; 0 и 1 в алфавите не встречаются, поэтому
    /// их можно честно считать опечатками вместо O и I.
    static func parse(_ input: String) -> RecoveryKey? {
        var cleaned = ""
        for character in input.uppercased() {
            switch character {
            case " ", "-", "\n", "\t", "\u{00A0}":
                continue
            case "0":
                cleaned.append("O")
            case "1":
                cleaned.append("I")
            default:
                cleaned.append(character)
            }
        }
        guard cleaned.count == textLength, let raw = decode(cleaned), raw.count == rawByteCount else {
            return nil
        }
        return RecoveryKey(text: cleaned, raw: raw)
    }

    // MARK: base32 (RFC 4648, без padding)

    static func encode(_ data: Data) -> String {
        var output = ""
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                let index = Int((buffer >> UInt32(bits - 5)) & 0x1F)
                output.append(alphabet[index])
                bits -= 5
            }
            buffer = bits > 0 ? buffer & ((1 << UInt32(bits)) - 1) : 0
        }
        if bits > 0 {
            let index = Int((buffer << UInt32(5 - bits)) & 0x1F)
            output.append(alphabet[index])
        }
        return output
    }

    static func decode(_ text: String) -> Data? {
        var output = Data()
        var buffer: UInt32 = 0
        var bits = 0
        for character in text {
            guard let index = alphabet.firstIndex(of: character) else { return nil }
            buffer = (buffer << 5) | UInt32(index)
            bits += 5
            if bits >= 8 {
                output.append(UInt8((buffer >> UInt32(bits - 8)) & 0xFF))
                bits -= 8
            }
            buffer = bits > 0 ? buffer & ((1 << UInt32(bits)) - 1) : 0
        }
        return output
    }
}
