public extension Blueprint {
    /// Byte-level scanner for Swift source. Comments are dropped; strings become
    /// literal segments with the code of each interpolation scanned in between.
    /// Handles nested block comments, multiline and raw strings (`#"…"#`, `\#(…)`),
    /// backtick identifiers, `$0` names and extended regex literals (`#/…/#`).
    struct Scanner {
        private let bytes: [UInt8]
        private var pos = 0
        private var line: Int32 = 1
        private var lineStart = 0
        private var tokens: [Token] = []
        private var frames: [Interpolation] = []

        private struct Interpolation {
            var depth: Int
            var hashes: Int
            var multiline: Bool
        }

        public static func scan(_ bytes: [UInt8]) -> [Token] {
            var scanner = Scanner(bytes)
            scanner.run()
            return scanner.tokens
        }

        private init(_ bytes: [UInt8]) {
            self.bytes = bytes
            self.tokens.reserveCapacity(bytes.count / 4)
        }

        private var count: Int { bytes.count }

        private func peek(_ offset: Int) -> UInt8 {
            let index = pos + offset
            return index < count ? bytes[index] : 0
        }

        private var column: Int32 { Int32(pos - lineStart + 1) }

        private mutating func newLine() {
            line += 1
            lineStart = pos
        }

        private mutating func emit(
            _ kind: Token.Kind,
            from start: Int,
            to end: Int,
            line tokenLine: Int32,
            column tokenColumn: Int32,
            flags: UInt8 = 0
        ) {
            tokens.append(
                Token(
                    kind: kind,
                    start: start,
                    end: end,
                    line: tokenLine,
                    column: tokenColumn,
                    flags: flags
                )
            )
        }

        private mutating func emitSingle(_ kind: Token.Kind) {
            emit(kind, from: pos, to: pos + 1, line: line, column: column)
            pos += 1
        }

        private mutating func run() {
            if count >= 2, bytes[0] == 0x23, bytes[1] == 0x21 {
                skipLine()
            }
            while pos < count {
                let c = bytes[pos]
                switch c {
                case 0x20, 0x09, 0x0D, 0x0C, 0x0B:
                    pos += 1
                case 0x0A:
                    emitSingle(.newline)
                    newLine()
                case 0x2F:
                    if peek(1) == 0x2F {
                        skipLine()
                    } else if peek(1) == 0x2A {
                        skipBlockComment()
                    } else {
                        scanOperator()
                    }
                case 0x22:
                    scanString(hashes: 0)
                case 0x23:
                    scanHash()
                case 0x60:
                    scanBacktick()
                case 0x24:
                    scanIdentifier()
                case 0x30...0x39:
                    scanNumber()
                case 0x28:
                    if !frames.isEmpty {
                        frames[frames.count - 1].depth += 1
                    }
                    emitSingle(.punctuation)
                case 0x29:
                    if let top = frames.last {
                        if top.depth == 0 {
                            frames.removeLast()
                            emitSingle(.punctuation)
                            continueString(hashes: top.hashes, multiline: top.multiline, interpolated: true)
                            continue
                        }
                        frames[frames.count - 1].depth -= 1
                    }
                    emitSingle(.punctuation)
                case 0x7B, 0x7D, 0x5B, 0x5D, 0x2C, 0x3A, 0x3B, 0x40, 0x5C:
                    emitSingle(.punctuation)
                case 0x2E:
                    if peek(1) == 0x2E {
                        scanOperator()
                    } else {
                        emitSingle(.punctuation)
                    }
                default:
                    if Self.isIdentifierStart(c) {
                        scanIdentifier()
                    } else if Self.isOperatorCharacter(c) {
                        scanOperator()
                    } else {
                        pos += 1
                    }
                }
            }
        }

        private mutating func skipLine() {
            while pos < count, bytes[pos] != 0x0A {
                pos += 1
            }
        }

        private mutating func skipBlockComment() {
            let startLine = line
            let startColumn = column
            var depth = 0
            var sawNewline = false
            while pos < count {
                if bytes[pos] == 0x2F, peek(1) == 0x2A {
                    depth += 1
                    pos += 2
                    continue
                }
                if bytes[pos] == 0x2A, peek(1) == 0x2F {
                    depth -= 1
                    pos += 2
                    if depth == 0 {
                        break
                    }
                    continue
                }
                if bytes[pos] == 0x0A {
                    pos += 1
                    newLine()
                    sawNewline = true
                    continue
                }
                pos += 1
            }
            if sawNewline {
                emit(.newline, from: pos, to: pos, line: startLine, column: startColumn)
            }
        }

        private mutating func scanIdentifier() {
            let start = pos
            let startColumn = column
            pos += 1
            while pos < count, Self.isIdentifierContinue(bytes[pos]) {
                pos += 1
            }
            emit(.identifier, from: start, to: pos, line: line, column: startColumn)
        }

        private mutating func scanBacktick() {
            let startColumn = column
            pos += 1
            let start = pos
            while pos < count, bytes[pos] != 0x60, bytes[pos] != 0x0A {
                pos += 1
            }
            emit(.identifier, from: start, to: pos, line: line, column: startColumn)
            if pos < count, bytes[pos] == 0x60 {
                pos += 1
            }
        }

        private mutating func scanNumber() {
            let start = pos
            let startColumn = column
            pos += 1
            while pos < count {
                let c = bytes[pos]
                if Self.isIdentifierContinue(c) {
                    pos += 1
                } else if c == 0x2E, pos + 1 < count, (0x30...0x39).contains(bytes[pos + 1]) {
                    pos += 1
                } else {
                    break
                }
            }
            emit(.number, from: start, to: pos, line: line, column: startColumn)
        }

        private mutating func scanOperator() {
            let start = pos
            let startColumn = column
            let dotted = bytes[pos] == 0x2E
            pos += 1
            while pos < count {
                let c = bytes[pos]
                if c == 0x2F, peek(1) == 0x2F || peek(1) == 0x2A {
                    break
                }
                if c == 0x2E ? dotted : Self.isOperatorCharacter(c) {
                    pos += 1
                } else {
                    break
                }
            }
            emit(.op, from: start, to: pos, line: line, column: startColumn)
        }

        private mutating func scanHash() {
            var hashes = 0
            while pos + hashes < count, bytes[pos + hashes] == 0x23 {
                hashes += 1
            }
            let next = pos + hashes
            if next < count, bytes[next] == 0x22 {
                pos = next
                scanString(hashes: hashes)
                return
            }
            if next < count, bytes[next] == 0x2F {
                skipExtendedRegex(hashes: hashes)
                return
            }
            if hashes == 1, next < count, Self.isIdentifierStart(bytes[next]) {
                let start = pos
                let startColumn = column
                pos = next
                while pos < count, Self.isIdentifierContinue(bytes[pos]) {
                    pos += 1
                }
                emit(.directive, from: start, to: pos, line: line, column: startColumn)
                return
            }
            emitSingle(.punctuation)
        }

        private mutating func skipExtendedRegex(hashes: Int) {
            let startColumn = column
            let startLine = line
            let start = pos
            pos += hashes + 1
            while pos < count {
                if bytes[pos] == 0x0A {
                    pos += 1
                    newLine()
                    continue
                }
                if bytes[pos] == 0x5C {
                    pos += 2
                    continue
                }
                if bytes[pos] == 0x2F {
                    var closing = 0
                    while closing < hashes, pos + 1 + closing < count, bytes[pos + 1 + closing] == 0x23 {
                        closing += 1
                    }
                    if closing == hashes {
                        pos += 1 + hashes
                        break
                    }
                }
                pos += 1
            }
            emit(.string, from: start, to: pos, line: startLine, column: startColumn)
        }

        private mutating func scanString(hashes: Int) {
            if peek(1) == 0x22, peek(2) == 0x22 {
                pos += 3
                continueString(hashes: hashes, multiline: true, interpolated: false)
            } else {
                pos += 1
                continueString(hashes: hashes, multiline: false, interpolated: false)
            }
        }

        private mutating func continueString(
            hashes: Int,
            multiline: Bool,
            interpolated: Bool
        ) {
            let segmentStart = pos
            let segmentLine = line
            let segmentColumn = column
            while pos < count {
                let c = bytes[pos]
                if c == 0x5C {
                    var probe = pos + 1
                    var matched = 0
                    while matched < hashes, probe < count, bytes[probe] == 0x23 {
                        matched += 1
                        probe += 1
                    }
                    if matched == hashes {
                        if probe < count, bytes[probe] == 0x28 {
                            emit(.string, from: segmentStart, to: pos, line: segmentLine, column: segmentColumn)
                            frames.append(Interpolation(depth: 0, hashes: hashes, multiline: multiline))
                            pos = probe
                            emitSingle(.punctuation)
                            return
                        }
                        if probe < count, bytes[probe] == 0x0A {
                            pos = probe + 1
                            newLine()
                            continue
                        }
                        pos = probe + 1
                        continue
                    }
                    pos += 1
                    continue
                }
                if c == 0x0A {
                    if !multiline {
                        emit(.string, from: segmentStart, to: pos, line: segmentLine, column: segmentColumn)
                        return
                    }
                    pos += 1
                    newLine()
                    continue
                }
                if c == 0x22 {
                    var probe = pos
                    if multiline {
                        guard probe + 2 < count, bytes[probe + 1] == 0x22, bytes[probe + 2] == 0x22 else {
                            pos += 1
                            continue
                        }
                        probe += 3
                    } else {
                        probe += 1
                    }
                    var matched = 0
                    while matched < hashes, probe < count, bytes[probe] == 0x23 {
                        matched += 1
                        probe += 1
                    }
                    if matched == hashes {
                        emit(
                            .string,
                            from: segmentStart,
                            to: pos,
                            line: segmentLine,
                            column: segmentColumn,
                            flags: interpolated ? 0 : Token.simpleString
                        )
                        pos = probe
                        return
                    }
                    pos += 1
                    continue
                }
                pos += 1
            }
            emit(.string, from: segmentStart, to: pos, line: segmentLine, column: segmentColumn)
        }

        static func isIdentifierStart(_ c: UInt8) -> Bool {
            (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || c == 0x5F || c >= 0x80
        }

        static func isIdentifierContinue(_ c: UInt8) -> Bool {
            isIdentifierStart(c) || (c >= 0x30 && c <= 0x39) || c == 0x24
        }

        static func isOperatorCharacter(_ c: UInt8) -> Bool {
            switch c {
            case 0x2F, 0x3D, 0x2D, 0x2B, 0x21, 0x2A, 0x25, 0x3C, 0x3E, 0x26, 0x7C, 0x5E, 0x7E, 0x3F:
                return true
            default:
                return false
            }
        }
    }
}
