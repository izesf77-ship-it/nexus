//
//  QRCode.swift
//  Nexus
//
//  QR-код для ссылки на профиль. Своя реализация вместо CoreImage: на Android
//  CoreImage нет, а тащить ради одного экрана стороннюю библиотеку в общий
//  слой не хочется. Здесь только байтовый режим (URL — всегда ASCII), уровень
//  коррекции M и версии 1–10: этого хватает на ссылку до 213 байт, а матрица
//  остаётся достаточно мелкой, чтобы рисоваться одним Path на обоих клиентах.
//
//  Алгоритм — ISO/IEC 18004: кодирование, Рида–Соломон над GF(256),
//  перестановка блоков, маска с выбором по штрафу. Файл не зависит от UI и
//  платформы, поэтому лежит в общем слое.
//

import Foundation

enum NXQRCode {
    /// Уровень коррекции. M — 15%: ссылка на профиль не печатается на
    /// футболках, но экран телефона и пересъёмка камерой должны читаться.
    enum Level {
        case m

        /// Два бита уровня в формате (M = 00).
        var formatBits: Int { 0 }
    }

    /// Матрица модулей: `true` — тёмный. `nil`, если текст не помещается.
    static func matrix(for text: String, level: Level = .m, forcedMask: Int? = nil) -> [[Bool]]? {
        let bytes = Array(text.utf8)
        guard let version = smallestVersion(for: bytes.count, level: level) else { return nil }

        let codewords = dataCodewords(bytes: bytes, version: version, level: level)
        let blocks = splitIntoBlocks(codewords, version: version)
        let ecc = blocks.map { reedSolomon($0.data, ecCount: $0.ecCount) }
        let final = interleave(blocks: blocks, ecc: ecc)

        var matrix = Matrix(version: version)
        matrix.drawFunctionPatterns(level: level)
        matrix.drawCodewords(final)

        if let forcedMask {
            var candidate = matrix
            candidate.apply(mask: forcedMask)
            candidate.drawFormat(level: level, mask: forcedMask)
            return candidate.modules
        }

        var best: [[Bool]]?
        var bestPenalty = Int.max
        for mask in 0..<8 {
            var candidate = matrix
            candidate.apply(mask: mask)
            candidate.drawFormat(level: level, mask: mask)
            let penalty = candidate.penalty()
            if penalty < bestPenalty {
                bestPenalty = penalty
                best = candidate.modules
            }
        }
        return best
    }

    // MARK: - Ёмкость

    /// Количество кодовых слов данных для версии и уровня M.
    private static func dataCodewordCount(version: Int) -> Int {
        switch version {
        case 1: return 16
        case 2: return 28
        case 3: return 44
        case 4: return 64
        case 5: return 86
        case 6: return 108
        case 7: return 124
        case 8: return 154
        case 9: return 182
        case 10: return 216
        default: return 0
        }
    }

    private static func smallestVersion(for byteCount: Int, level: Level) -> Int? {
        for version in 1...10 {
            // 4 бита режима + счётчик (8 бит до v9, 16 бит с v10).
            let headerBits = 4 + (version <= 9 ? 8 : 16)
            let capacityBits = dataCodewordCount(version: version) * 8
            if headerBits + byteCount * 8 <= capacityBits { return version }
        }
        return nil
    }

    // MARK: - Данные

    private static func dataCodewords(bytes: [UInt8], version: Int, level: Level) -> [UInt8] {
        var bits: [Bool] = []
        func append(_ value: Int, _ count: Int) {
            for shift in stride(from: count - 1, through: 0, by: -1) {
                bits.append((value >> shift) & 1 == 1)
            }
        }

        append(0b0100, 4)                                   // байтовый режим
        append(bytes.count, version <= 9 ? 8 : 16)          // длина
        for byte in bytes { append(Int(byte), 8) }

        let capacity = dataCodewordCount(version: version) * 8
        // Терминатор: до четырёх нулей, но не больше свободного места.
        append(0, min(4, capacity - bits.count))
        while bits.count % 8 != 0 { bits.append(false) }

        var codewords: [UInt8] = []
        var index = 0
        while index < bits.count {
            var value: UInt8 = 0
            for offset in 0..<8 {
                value = (value << 1) | (bits[index + offset] ? 1 : 0)
            }
            codewords.append(value)
            index += 8
        }
        // Заполнитель: 0xEC, 0x11 по кругу.
        var pad: UInt8 = 0xEC
        while codewords.count < dataCodewordCount(version: version) {
            codewords.append(pad)
            pad = pad == 0xEC ? 0x11 : 0xEC
        }
        return codewords
    }

    // MARK: - Блоки и коррекция

    private struct Block {
        var data: [UInt8]
        var ecCount: Int
    }

    /// Структура блоков для уровня M, версии 1–10.
    private static func blockLayout(version: Int) -> (ec: Int, groups: [(blocks: Int, data: Int)]) {
        switch version {
        case 1: return (10, [(1, 16)])
        case 2: return (16, [(1, 28)])
        case 3: return (26, [(1, 44)])
        case 4: return (18, [(2, 32)])
        case 5: return (24, [(2, 43)])
        case 6: return (16, [(4, 27)])
        case 7: return (18, [(4, 31)])
        case 8: return (22, [(2, 38), (2, 39)])
        case 9: return (22, [(3, 36), (2, 37)])
        case 10: return (26, [(4, 43), (1, 44)])
        default: return (0, [])
        }
    }

    private static func splitIntoBlocks(_ codewords: [UInt8], version: Int) -> [Block] {
        let layout = blockLayout(version: version)
        var blocks: [Block] = []
        var offset = 0
        for group in layout.groups {
            for _ in 0..<group.blocks {
                let end = min(offset + group.data, codewords.count)
                blocks.append(Block(data: Array(codewords[offset..<end]), ecCount: layout.ec))
                offset = end
            }
        }
        return blocks
    }

    private static func interleave(blocks: [Block], ecc: [[UInt8]]) -> [UInt8] {
        var output: [UInt8] = []
        let maxData = blocks.map(\.data.count).max() ?? 0
        for index in 0..<maxData {
            for block in blocks where index < block.data.count {
                output.append(block.data[index])
            }
        }
        let ecCount = ecc.first?.count ?? 0
        for index in 0..<ecCount {
            for block in ecc where index < block.count {
                output.append(block[index])
            }
        }
        return output
    }

    // MARK: - GF(256)

    private static let expTable: [Int] = {
        var table = [Int](repeating: 0, count: 512)
        var value = 1
        for index in 0..<255 {
            table[index] = value
            value <<= 1
            if value & 0x100 != 0 { value ^= 0x11D }
        }
        for index in 255..<512 { table[index] = table[index - 255] }
        return table
    }()

    private static let logTable: [Int] = {
        var table = [Int](repeating: 0, count: 256)
        var value = 1
        for index in 0..<255 {
            table[value] = index
            value <<= 1
            if value & 0x100 != 0 { value ^= 0x11D }
        }
        return table
    }()

    private static func multiply(_ a: Int, _ b: Int) -> Int {
        if a == 0 || b == 0 { return 0 }
        return expTable[logTable[a] + logTable[b]]
    }

    private static func reedSolomon(_ data: [UInt8], ecCount: Int) -> [UInt8] {
        guard ecCount > 0 else { return [] }
        // Порождающий многочлен: (x - a^0)(x - a^1)...(x - a^(ecCount-1)).
        var generator = [1]
        for index in 0..<ecCount {
            var next = [Int](repeating: 0, count: generator.count + 1)
            for (position, coefficient) in generator.enumerated() {
                next[position] ^= coefficient
                next[position + 1] ^= multiply(coefficient, expTable[index])
            }
            generator = next
        }

        var remainder = [Int](repeating: 0, count: ecCount)
        for byte in data {
            let factor = Int(byte) ^ remainder[0]
            remainder.removeFirst()
            remainder.append(0)
            if factor != 0 {
                for index in 0..<ecCount {
                    remainder[index] ^= multiply(generator[index + 1], factor)
                }
            }
        }
        return remainder.map { UInt8($0 & 0xFF) }
    }

    // MARK: - Матрица

    private struct Matrix {
        let version: Int
        let size: Int
        var modules: [[Bool]]
        var reserved: [[Bool]]

        init(version: Int) {
            self.version = version
            self.size = 17 + version * 4
            self.modules = Array(repeating: Array(repeating: false, count: size), count: size)
            self.reserved = Array(repeating: Array(repeating: false, count: size), count: size)
        }

        mutating func set(_ row: Int, _ column: Int, _ dark: Bool) {
            guard row >= 0, row < size, column >= 0, column < size else { return }
            modules[row][column] = dark
            reserved[row][column] = true
        }

        mutating func drawFunctionPatterns(level: Level) {
            // Тайминг.
            for index in 0..<size {
                set(6, index, index % 2 == 0)
                set(index, 6, index % 2 == 0)
            }

            // Три поисковых узора с разделителями.
            for (row, column) in [(0, 0), (0, size - 7), (size - 7, 0)] {
                for deltaRow in -1...7 {
                    for deltaColumn in -1...7 {
                        let r = row + deltaRow
                        let c = column + deltaColumn
                        guard r >= 0, r < size, c >= 0, c < size else { continue }
                        let inRing = (deltaRow >= 0 && deltaRow <= 6 && (deltaColumn == 0 || deltaColumn == 6))
                            || (deltaColumn >= 0 && deltaColumn <= 6 && (deltaRow == 0 || deltaRow == 6))
                        let inCore = deltaRow >= 2 && deltaRow <= 4 && deltaColumn >= 2 && deltaColumn <= 4
                        set(r, c, inRing || inCore)
                    }
                }
            }

            // Выравнивание. Три угловых позиции заняты поисковыми узорами,
            // остальные рисуются поверх тайминга — так требует стандарт.
            let centers = alignmentCenters(version: version)
            for (rowIndex, row) in centers.enumerated() {
                for (columnIndex, column) in centers.enumerated() {
                    let corner = (rowIndex == 0 && columnIndex == 0)
                        || (rowIndex == 0 && columnIndex == centers.count - 1)
                        || (rowIndex == centers.count - 1 && columnIndex == 0)
                    if corner { continue }
                    for deltaRow in -2...2 {
                        for deltaColumn in -2...2 {
                            let ring = max(abs(deltaRow), abs(deltaColumn))
                            set(row + deltaRow, column + deltaColumn, ring != 1)
                        }
                    }
                }
            }

            // Резерв под формат.
            for index in 0..<9 {
                if !reserved[8][index] { set(8, index, false) }
                if !reserved[index][8] { set(index, 8, false) }
            }
            for index in 0..<8 {
                set(8, size - 1 - index, false)
                set(size - 1 - index, 8, false)
            }

            // Тёмный модуль: всегда тёмный и не участвует в маске.
            set(size - 8, 8, true)

            // Версия (7+): два блока 3×6.
            if version >= 7 {
                let bits = versionInformation(version)
                for index in 0..<18 {
                    let bit = (bits >> index) & 1 == 1
                    let row = index / 3
                    let column = index % 3
                    set(size - 11 + column, row, bit)
                    set(row, size - 11 + column, bit)
                }
            }
        }

        mutating func drawCodewords(_ codewords: [UInt8]) {
            var bitIndex = 0
            let totalBits = codewords.count * 8
            var upward = true
            var column = size - 1
            while column > 0 {
                if column == 6 { column -= 1 }   // вертикальная полоса тайминга
                for step in 0..<size {
                    let row = upward ? size - 1 - step : step
                    for offset in 0..<2 {
                        let c = column - offset
                        guard !reserved[row][c] else { continue }
                        var dark = false
                        if bitIndex < totalBits {
                            let byte = codewords[bitIndex / 8]
                            let shift = 7 - (bitIndex % 8)
                            dark = (byte >> shift) & 1 == 1
                            bitIndex += 1
                        }
                        modules[row][c] = dark
                    }
                }
                upward.toggle()
                column -= 2
            }
        }

        mutating func apply(mask: Int) {
            for row in 0..<size {
                for column in 0..<size {
                    guard !reserved[row][column] else { continue }
                    let invert: Bool
                    switch mask {
                    case 0: invert = (row + column) % 2 == 0
                    case 1: invert = row % 2 == 0
                    case 2: invert = column % 3 == 0
                    case 3: invert = (row + column) % 3 == 0
                    case 4: invert = (row / 2 + column / 3) % 2 == 0
                    case 5: invert = (row * column) % 2 + (row * column) % 3 == 0
                    case 6: invert = ((row * column) % 2 + (row * column) % 3) % 2 == 0
                    default: invert = ((row + column) % 2 + (row * column) % 3) % 2 == 0
                    }
                    if invert { modules[row][column].toggle() }
                }
            }
        }

        mutating func drawFormat(level: Level, mask: Int) {
            let data = (level.formatBits << 3) | mask
            var remainder = data
            for _ in 0..<10 { remainder = (remainder << 1) ^ ((remainder >> 9) * 0x537) }
            let bits = ((data << 10) | remainder) ^ 0x5412

            for index in 0..<15 {
                // Биты формата идут от старшего к младшему: 14-й — в (8,0).
                let bit = (bits >> (14 - index)) & 1 == 1
                // Вокруг левого верхнего узора.
                if index < 6 { set(8, index, bit) }
                else if index == 6 { set(8, 7, bit) }
                else if index == 7 { set(8, 8, bit) }
                else if index == 8 { set(7, 8, bit) }
                else { set(14 - index, 8, bit) }

                // Дубликат вдоль правого и нижнего краёв.
                if index < 7 { set(size - 1 - index, 8, bit) }
                else { set(8, size - 15 + index, bit) }
            }
        }

        func penalty() -> Int {
            var score = 0

            // Правило 1: серии одинаковых модулей от 5.
            for line in 0..<size {
                var runRow = 1
                var runColumn = 1
                for index in 1..<size {
                    if modules[line][index] == modules[line][index - 1] { runRow += 1 } else { runRow = 1 }
                    if modules[index][line] == modules[index - 1][line] { runColumn += 1 } else { runColumn = 1 }
                    if runRow == 5 { score += 3 } else if runRow > 5 { score += 1 }
                    if runColumn == 5 { score += 3 } else if runColumn > 5 { score += 1 }
                }
            }

            // Правило 2: блоки 2×2 одного цвета.
            for row in 0..<(size - 1) {
                for column in 0..<(size - 1) {
                    let value = modules[row][column]
                    if modules[row][column + 1] == value,
                       modules[row + 1][column] == value,
                       modules[row + 1][column + 1] == value {
                        score += 3
                    }
                }
            }

            // Правило 3: узор 1:1:3:1:1 с полосой из четырёх светлых.
            let patternA: [Bool] = [true, false, true, true, true, false, true, false, false, false, false]
            let patternB: [Bool] = [false, false, false, false, true, false, true, true, true, false, true]
            for line in 0..<size {
                let row = (0..<size).map { modules[line][$0] }
                let column = (0..<size).map { modules[$0][line] }
                for start in 0...(size - 11) {
                    let sliceRow = Array(row[start..<(start + 11)])
                    let sliceColumn = Array(column[start..<(start + 11)])
                    if sliceRow == patternA || sliceRow == patternB { score += 40 }
                    if sliceColumn == patternA || sliceColumn == patternB { score += 40 }
                }
            }

            // Правило 4: перекос тёмного/светлого.
            let dark = modules.reduce(0) { $0 + $1.filter { $0 }.count }
            let percent = dark * 100 / (size * size)
            score += abs(percent - 50) / 5 * 10

            return score
        }
    }

    private static func alignmentCenters(version: Int) -> [Int] {
        switch version {
        case 1: return []
        case 2: return [6, 18]
        case 3: return [6, 22]
        case 4: return [6, 26]
        case 5: return [6, 30]
        case 6: return [6, 34]
        case 7: return [6, 22, 38]
        case 8: return [6, 24, 42]
        case 9: return [6, 26, 46]
        case 10: return [6, 28, 50]
        default: return []
        }
    }

    private static func versionInformation(_ version: Int) -> Int {
        var remainder = version
        for _ in 0..<12 { remainder = (remainder << 1) ^ ((remainder >> 11) * 0x1F25) }
        return (version << 12) | remainder
    }
}
