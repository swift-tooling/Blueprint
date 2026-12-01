public extension Blueprint {
    struct Token: Sendable, Hashable {
        public enum Kind: UInt8, Sendable, Hashable {
            case identifier
            case number
            /// One literal segment of a string; interpolated code sits between segments.
            case string
            /// One of `{ } ( ) [ ] , : ; @ # \ .`
            case punctuation
            case op
            case newline
            /// `#if`, `#available`, `#selector`, …
            case directive
        }

        public var kind: Kind
        /// Byte range. For strings, the content between the delimiters.
        public var start: Int32
        public var end: Int32
        public var line: Int32
        public var column: Int32
        public var flags: UInt8

        /// A complete string literal without interpolation.
        public static let simpleString: UInt8 = 1

        public init(
            kind: Kind,
            start: Int,
            end: Int,
            line: Int32,
            column: Int32,
            flags: UInt8 = 0
        ) {
            self.kind = kind
            self.start = Int32(start)
            self.end = Int32(end)
            self.line = line
            self.column = column
            self.flags = flags
        }
    }
}
