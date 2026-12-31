import Foundation

/// A coloured part of one line, counted in bytes of UTF-8.
public struct SyntaxSpan: Hashable, Sendable {
    public enum Kind: Hashable, Sendable, CaseIterable { case keyword, string, comment, number, type, function, attribute }
    public let range: Range<Int>
    public let kind: Kind
}

/// Colours source code by its words, strings and comments. It doesn't parse, so it copes with
/// unfinished code, but can't tell what a name refers to.
public enum Syntax {
    /// Bigger files are shown without colours.
    public static let sizeLimit = 1_000_000

    /// Whether there are colours for this file, going by its name.
    public static func supports(_ path: String) -> Bool { language(path) != nil }

    /// The colours of each line of a diff, by line id. The whole file is read, because a comment or string
    /// can start far above the change.
    public static func colors(for diff: FileDiff, path: String, old: Data?, new: Data?) -> [Int: [SyntaxSpan]] {
        guard let language = language(path) else { return [:] }
        var removed: [Int: DiffLine] = [:], present: [Int: DiffLine] = [:]
        for line in diff.hunks.lazy.flatMap(\.lines) {
            if line.kind == .deletion { removed[line.oldNumber ?? 0] = line } else { present[line.newNumber ?? 0] = line }
        }
        var result = colors(for: present, in: new, language)
        result.merge(colors(for: removed, in: old, language)) { $1 }
        return result
    }

    private static func colors(for lines: [Int: DiffLine], in content: Data?, _ language: Language) -> [Int: [SyntaxSpan]] {
        guard !lines.isEmpty, let content, content.count <= sizeLimit else { return [:] }
        var lexer = Lexer([UInt8](content))
        lexer.run(language)
        var result: [Int: [SyntaxSpan]] = [:]
        var start = 0, number = 1, next = 0
        let bytes = lexer.bytes, tokens = lexer.tokens
        while start <= bytes.count {
            let end = bytes[start...].firstIndex(of: newline) ?? bytes.count
            while next < tokens.count, tokens[next].range.upperBound <= start { next += 1 }
            // The file may have been saved again since the diff was made, so only trust a line that's still the same.
            if let line = lines[number], line.raw.elementsEqual(bytes[start..<end]) || withoutReturn(line.raw).elementsEqual(withoutReturn(bytes[start..<end])) {
                var spans: [SyntaxSpan] = [], i = next
                while i < tokens.count, tokens[i].range.lowerBound < end {
                    let range = tokens[i].range.clamped(to: start..<end)
                    if !range.isEmpty { spans.append(SyntaxSpan(range: range.lowerBound - start..<range.upperBound - start, kind: tokens[i].kind)) }
                    i += 1
                }
                if !spans.isEmpty { result[line.id] = spans }
            }
            start = end + 1
            number += 1
        }
        return result
    }

    /// Git leaves out the carriage return when it converts line endings.
    private static func withoutReturn<C: BidirectionalCollection>(_ line: C) -> C.SubSequence where C.Element == UInt8 {
        line.last == 0x0d ? line.dropLast() : line[...]
    }

    // MARK: Languages

    enum Language { case code(Grammar), markup, css(lineComments: Bool), yaml, settings, markdown }

    static func language(_ path: String) -> Language? {
        let name = (path as NSString).lastPathComponent.lowercased()
        if let known = names[name] { return known }
        if name.hasPrefix("dockerfile.") { return .code(.docker) }
        if name.hasPrefix(".env") { return .settings }
        return extensions[(name as NSString).pathExtension]
    }

    private static let names: [String: Language] = [
        "dockerfile": .code(.docker), "containerfile": .code(.docker), "makefile": .code(.make), "gnumakefile": .code(.make),
        "gemfile": .code(.ruby), "rakefile": .code(.ruby), "podfile": .code(.ruby), "fastfile": .code(.ruby), "brewfile": .code(.ruby),
        ".bashrc": .code(.shell), ".zshrc": .code(.shell), ".profile": .code(.shell), ".zprofile": .code(.shell), ".bash_profile": .code(.shell),
        ".gitconfig": .settings, ".editorconfig": .settings, ".npmrc": .settings, "cargo.lock": .settings, "poetry.lock": .settings,
        "package.resolved": .code(.json), "composer.lock": .code(.json), ".prettierrc": .code(.json), ".eslintrc": .code(.json),
        "cmakelists.txt": .code(.cmake), "jenkinsfile": .code(.java), "podfile.lock": .yaml, ".clang-format": .yaml,
    ]

    private static let extensions: [String: Language] = {
        var all: [String: Language] = [:]
        func add(_ list: String, _ language: Language) { for name in list.split(separator: " ") { all[String(name)] = language } }
        add("swift", .code(.swift)); add("c h m mm cc cpp cxx hh hpp hxx ino metal glsl vert frag", .code(.c)); add("cs", .code(.csharp))
        add("java groovy gradle", .code(.java)); add("kt kts", .code(.kotlin)); add("scala sbt", .code(.scala)); add("dart", .code(.dart))
        add("js jsx mjs cjs ts tsx mts cts", .code(.javascript)); add("go", .code(.go)); add("rs", .code(.rust)); add("zig", .code(.zig))
        add("py pyi pyw", .code(.python)); add("rb rake gemspec podspec", .code(.ruby)); add("php", .code(.php)); add("lua", .code(.lua))
        add("sh bash zsh ksh command", .code(.shell)); add("sql", .code(.sql)); add("hs", .code(.haskell)); add("ex exs", .code(.elixir))
        add("r", .code(.r)); add("tf tfvars hcl", .code(.terraform)); add("proto", .code(.proto)); add("graphql gql", .code(.graphql))
        add("json jsonc json5 webmanifest geojson ipynb", .code(.json)); add("mk", .code(.make)); add("cmake", .code(.cmake))
        add("html htm xhtml xml svg plist storyboard xib vue svelte entitlements xsd xsl csproj props targets", .markup)
        add("css", .css(lineComments: false)); add("scss sass less", .css(lineComments: true))
        add("yml yaml", .yaml); add("toml ini cfg conf properties env xcconfig", .settings); add("md markdown mdx", .markdown)
        return all
    }()

    /// How to split a programming language into words, strings and comments.
    struct Grammar {
        struct Quote {
            var open: [UInt8], close: [UInt8]
            var escapes = true, spansLines = false
            /// What starts code inside the string, such as `${`.
            var code: [UInt8]?
            var kind = SyntaxSpan.Kind.string
            init(_ open: String, _ close: String? = nil, escapes: Bool = true, spansLines: Bool = false, code: String? = nil, kind: SyntaxSpan.Kind = .string) {
                self.open = Array(open.utf8); self.close = Array((close ?? open).utf8); self.code = code.map { Array($0.utf8) }
                self.escapes = escapes; self.spansLines = spansLines; self.kind = kind
            }
        }
        var keywords: Set<String>
        var types: Set<String> = []
        var line: [[UInt8]] = [Array("//".utf8)]
        var block: ([UInt8], [UInt8])? = (Array("/*".utf8), Array("*/".utf8))
        var nests = false
        /// The first match wins, so longer ones come first.
        var quotes = [Quote("\""), Quote("'")]
        /// Characters that make the name after them an attribute, such as `@` in `@State`.
        var markers = Set<UInt8>()
        var ignoresCase = false
        /// Names starting with a capital letter are types.
        var capitalTypes = true
        /// `'` is only for single characters. Rust also uses it for lifetimes.
        var characters = false
        var regex = false
        var heredocs = false
        /// `#` is a comment and `\` an escape only where a shell would read them that way.
        var shell = false
        /// A string before a colon is a key.
        var keys = false

        init(_ keywords: String, types: String = "") {
            self.keywords = Set(keywords.split(separator: " ").map(String.init))
            self.types = Set(types.split(separator: " ").map(String.init))
        }
        func with(_ change: (inout Grammar) -> Void) -> Grammar { var copy = self; change(&copy); return copy }
        private static let hash = [Array("#".utf8)]

        static let swift = Grammar("actor any as associatedtype async await break case catch class continue convenience default defer deinit do else enum extension fallthrough false fileprivate final for func get guard if import in indirect init inout internal is isolated lazy let mutating nil nonisolated nonmutating open operator override package private protocol public repeat required rethrows return self set some static struct subscript super switch throw throws true try typealias unowned var weak where while willSet didSet Self").with {
            $0.nests = true; $0.markers = [at, pound]
            $0.quotes = [Quote("\"\"\"", spansLines: true, code: "\\("), Quote("#\"", "\"#", escapes: false), Quote("\"", code: "\\(")]
        }
        static let c = Grammar("alignas alignof asm auto break case catch class concept const consteval constexpr constinit const_cast continue co_await co_return co_yield decltype default delete do dynamic_cast else enum explicit export extern false final for friend goto if inline mutable namespace new nil noexcept nonatomic NULL nullptr operator override private protected public register reinterpret_cast requires restrict return self sizeof static static_assert static_cast strong struct super switch template this throw true try typedef typeid typename union using virtual volatile weak while YES NO",
                              types: "bool char char8_t char16_t char32_t double float id int int8_t int16_t int32_t int64_t long ptrdiff_t short signed size_t ssize_t uint8_t uint16_t uint32_t uint64_t uintptr_t unsigned void wchar_t").with {
            $0.markers = [at, pound]; $0.characters = true
            $0.quotes = [Quote("R\"(", ")\"", escapes: false, spansLines: true), Quote("@\""  , "\""), Quote("\"")]
        }
        static let csharp = Grammar("abstract as async await base break case catch checked class const continue default delegate do else enum event explicit extern false finally fixed for foreach get goto if implicit in init interface internal is lock namespace new null operator out override params partial private protected public readonly record ref required return sealed set sizeof stackalloc static struct switch this throw true try typeof unchecked unsafe using value var virtual volatile when where while with yield",
                                   types: "bool byte char decimal double dynamic float int long nint nuint object sbyte short string uint ulong ushort void").with {
            $0.markers = [pound]; $0.characters = true
            $0.quotes = [Quote("\"\"\"", escapes: false, spansLines: true), Quote("@\"", "\"", escapes: false, spansLines: true), Quote("\"")]
        }
        static let java = Grammar("abstract assert break case catch class const continue def default do else enum extends false final finally for goto if implements import in instanceof interface native new non-sealed null package permits private protected public record return sealed static strictfp super switch synchronized this throw throws trait transient true try var volatile while yield",
                                 types: "boolean byte char double float int long short void").with {
            $0.markers = [at]; $0.quotes = [Quote("\"\"\"", spansLines: true), Quote("\""), Quote("'")]
        }
        static let kotlin = Grammar("abstract actual annotation as break by catch class companion const constructor continue crossinline data do else enum expect external false final finally for fun get if import in infix init inline inner interface internal is lateinit noinline null object open operator out override package private protected public reified return sealed set super suspend tailrec this throw true try typealias val value var vararg when where while").with {
            $0.nests = true; $0.markers = [at]; $0.characters = true
            $0.quotes = [Quote("\"\"\"", escapes: false, spansLines: true, code: "${"), Quote("\"", code: "${")]
        }
        static let scala = Grammar("abstract case catch class def do else enum export extends extension false final finally for given if implicit import inline lazy match new null object opaque open override package private protected return sealed super then this throw trait transparent true try type using val var while with yield").with {
            $0.nests = true; $0.markers = [at]; $0.characters = true
            $0.quotes = [Quote("\"\"\"", escapes: false, spansLines: true, code: "${"), Quote("\"", code: "${")]
        }
        static let dart = Grammar("abstract as assert async await base break case catch class const continue covariant default deferred do dynamic else enum export extends extension external factory false final finally for get hide if implements import in interface is late library mixin new null on operator part required rethrow return sealed set show static super switch sync this throw true try typedef var when while with yield",
                                 types: "bool double int num void").with {
            $0.nests = true; $0.markers = [at]
            $0.quotes = [Quote("\"\"\"", spansLines: true, code: "${"), Quote("'''", spansLines: true, code: "${"), Quote("\"", code: "${"), Quote("'", code: "${")]
        }
        static let javascript = Grammar("abstract as async await break case catch class const continue debugger declare default delete do else enum export extends false finally for from function get if implements import in infer instanceof interface is keyof let module namespace new null of override private protected public readonly return satisfies set static super switch this throw true try type typeof undefined unique var void while with yield",
                                       types: "any bigint boolean never number object string symbol unknown").with {
            $0.markers = [at, pound]; $0.regex = true
            $0.quotes = [Quote("`", spansLines: true, code: "${"), Quote("\""), Quote("'")]
        }
        static let go = Grammar("break case chan const continue default defer else fallthrough false for func go goto if import interface iota map nil package range return select struct switch true type var",
                               types: "any bool byte comparable complex64 complex128 error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr").with {
            $0.quotes = [Quote("`", escapes: false, spansLines: true), Quote("\""), Quote("'")]
        }
        static let rust = Grammar("as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self static struct super trait true type union unsafe use where while Self",
                                 types: "bool char f32 f64 i8 i16 i32 i64 i128 isize str u8 u16 u32 u64 u128 usize").with {
            $0.nests = true; $0.characters = true
            $0.quotes = [Quote("r#\"", "\"#", escapes: false, spansLines: true), Quote("r\"", "\"", escapes: false, spansLines: true), Quote("\"", spansLines: true),
                         Quote("#[", "]", kind: .attribute), Quote("#![", "]", kind: .attribute)]
        }
        static let zig = Grammar("align allowzero and anyframe anytype asm async await break callconv catch comptime const continue defer else enum errdefer error export extern false fn for if inline noalias null opaque or orelse packed pub resume return struct suspend switch test threadlocal true try undefined union unreachable var volatile while",
                                types: "anyerror anyopaque bool f16 f32 f64 f128 i8 i16 i32 i64 i128 isize noreturn type u8 u16 u32 u64 u128 usize void").with {
            $0.block = nil; $0.markers = [at]; $0.quotes = [Quote("\\\\", "\n", escapes: false), Quote("\""), Quote("'")]
        }
        static let python = Grammar("and as assert async await break case class continue def del elif else except False finally for from global if import in is lambda match None nonlocal not or pass raise return self True try while with yield",
                                   types: "bool bytes dict float frozenset int list object set str tuple").with {
            $0.line = hash; $0.block = nil; $0.markers = [at]
            $0.quotes = [Quote("\"\"\"", spansLines: true), Quote("'''", spansLines: true), Quote("\""), Quote("'")]
        }
        static let ruby = Grammar("alias and begin break case class def defined? do else elsif end ensure extend false for if in include module next nil not or private protected public raise redo require require_relative rescue retry return self super then true undef unless until when while yield").with {
            $0.line = hash; $0.block = (Array("=begin".utf8), Array("=end".utf8)); $0.markers = [at]; $0.regex = true; $0.heredocs = true
            $0.quotes = [Quote("\"", spansLines: true, code: "#{"), Quote("'", spansLines: true), Quote("`", code: "#{")]
        }
        static let php = Grammar("abstract and array as break callable case catch class clone const continue declare default do echo else elseif empty enddeclare endfor endforeach endif endswitch endwhile enum exit extends false final finally fn for foreach function global goto if implements include include_once instanceof insteadof interface isset list match namespace new null or print private protected public readonly require require_once return static switch throw trait true try unset use var while xor yield",
                                types: "bool float int iterable mixed never object self string void").with {
            $0.line = [Array("//".utf8), Array("#".utf8)]; $0.markers = [dollar]; $0.heredocs = true
            $0.quotes = [Quote("#[", "]", kind: .attribute), Quote("\""), Quote("'")]
        }
        static let lua = Grammar("and break do else elseif end false for function goto if in local nil not or repeat return self then true until while").with {
            $0.line = [Array("--".utf8)]; $0.block = (Array("--[[".utf8), Array("]]".utf8)); $0.capitalTypes = false
            $0.quotes = [Quote("[[", "]]", escapes: false, spansLines: true), Quote("\""), Quote("'")]
        }
        static let shell = Grammar("break case continue declare do done elif else esac eval exec exit export false fi for function if in local readonly return select set shift source then trap true typeset unset until while").with {
            $0.line = hash; $0.block = nil; $0.capitalTypes = false; $0.markers = [dollar]; $0.shell = true; $0.heredocs = true
            $0.quotes = [Quote("\"", spansLines: true, code: "$("), Quote("'", escapes: false, spansLines: true), Quote("${", "}", kind: .attribute)]
        }
        static let sql = Grammar("add all alter analyze and any as asc begin between by cascade case cast check column commit constraint create cross database default delete desc distinct drop else end except exists explain false for foreign from full function grant group having if ilike in index inner insert intersect into is join key left like limit materialized not null offset on or order outer over partition primary procedure recursive references replace returning revoke right rollback row rows schema select sequence set table then to transaction trigger true truncate union unique update using values view when where window with",
                                types: "bigint bigserial blob boolean bytea char date datetime decimal double float int integer interval json jsonb money numeric real serial smallint text time timestamp timestamptz uuid varchar").with {
            $0.line = [Array("--".utf8)]; $0.ignoresCase = true; $0.capitalTypes = false
            $0.quotes = [Quote("'", escapes: false, spansLines: true), Quote("\"", escapes: false, kind: .attribute), Quote("`", escapes: false, kind: .attribute)]
        }
        static let haskell = Grammar("as case class data default deriving do else family forall foreign hiding if import in infix infixl infixr instance let mdo module newtype of pattern proc qualified rec then type where").with {
            $0.line = [Array("--".utf8)]; $0.block = (Array("{-".utf8), Array("-}".utf8)); $0.nests = true; $0.characters = true; $0.quotes = [Quote("\"")]
        }
        static let elixir = Grammar("after alias and case catch cond def defdelegate defexception defguard defimpl defmacro defmodule defp defprotocol defstruct do else end false fn for if import in nil not or quote raise receive require rescue true try unless unquote use when with").with {
            $0.line = hash; $0.block = nil; $0.markers = [at]
            $0.quotes = [Quote("\"\"\"", spansLines: true, code: "#{"), Quote("\"", spansLines: true, code: "#{"), Quote("'", code: "#{")]
        }
        static let r = Grammar("break else FALSE for function if in Inf NA NaN next NULL repeat return TRUE while").with { $0.line = hash; $0.block = nil; $0.capitalTypes = false }
        static let terraform = Grammar("data dynamic else false for for_each if in locals module moved null output provider resource terraform true variable",
                                      types: "any bool list map number object set string tuple").with {
            $0.line = [Array("#".utf8), Array("//".utf8)]; $0.heredocs = true; $0.quotes = [Quote("\"", code: "${")]
        }
        static let proto = Grammar("enum extend extensions false import map message oneof option optional package public repeated required reserved returns rpc service stream syntax to true weak",
                                  types: "bool bytes double fixed32 fixed64 float int32 int64 sfixed32 sfixed64 sint32 sint64 string uint32 uint64")
        static let graphql = Grammar("directive enum extend false fragment implements input interface mutation null on query repeatable scalar schema subscription true type union").with {
            $0.line = hash; $0.block = nil; $0.markers = [at, dollar]; $0.quotes = [Quote("\"\"\"", spansLines: true), Quote("\"")]
        }
        static let json = Grammar("false null true").with { $0.capitalTypes = false; $0.keys = true }
        static let docker = Grammar("add arg as cmd copy entrypoint env expose from healthcheck label maintainer onbuild run shell stopsignal user volume workdir").with {
            $0.line = hash; $0.block = nil; $0.ignoresCase = true; $0.capitalTypes = false; $0.markers = [dollar]; $0.shell = true
            $0.quotes = [Quote("\""), Quote("'", escapes: false), Quote("${", "}", kind: .attribute)]
        }
        static let make = Grammar("define else endef endif export ifdef ifeq ifndef ifneq include override unexport vpath").with {
            $0.line = hash; $0.block = nil; $0.capitalTypes = false; $0.markers = [dollar]; $0.shell = true
            $0.quotes = [Quote("$(", ")", kind: .attribute), Quote("${", "}", kind: .attribute), Quote("\""), Quote("'", escapes: false)]
        }
        static let cmake = Grammar("and break continue else elseif endforeach endfunction endif endmacro endwhile exists false foreach function if include macro not off on or project return set true while").with {
            $0.line = hash; $0.block = nil; $0.ignoresCase = true; $0.capitalTypes = false; $0.quotes = [Quote("\"", spansLines: true), Quote("${", "}", kind: .attribute)]
        }
    }
}

private let newline = UInt8(ascii: "\n"), at = UInt8(ascii: "@"), pound = UInt8(ascii: "#"), dollar = UInt8(ascii: "$"), dash = UInt8(ascii: "-")
private let backslash = UInt8(ascii: "\\"), dot = UInt8(ascii: "."), colon = UInt8(ascii: ":"), slash = UInt8(ascii: "/"), apostrophe = UInt8(ascii: "'")

private extension UInt8 {
    var isDigit: Bool { self >= 0x30 && self <= 0x39 }
    var isSpace: Bool { self == 0x20 || self == 0x09 || self == 0x0d }
    var isUpper: Bool { self >= 0x41 && self <= 0x5a }
    /// Every byte of a non-ASCII letter counts, so spans never cut a character in half.
    var startsName: Bool { isUpper || (self >= 0x61 && self <= 0x7a) || self == 0x5f || self >= 0x80 }
    var continuesName: Bool { startsName || isDigit }
}

/// Splits a file into coloured tokens, in order and without overlaps.
struct Lexer {
    typealias Kind = SyntaxSpan.Kind
    typealias Grammar = Syntax.Grammar
    let bytes: [UInt8]
    private(set) var tokens: [(range: Range<Int>, kind: Kind)] = []
    private var i = 0
    private var end: Int
    /// The last thing read that wasn't a space, and whether it was a keyword.
    private var previous: UInt8 = 0
    private var afterKeyword = false
    private var openHeredocs: [[UInt8]] = []
    private var failedHeredocs = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes; end = bytes.count }

    mutating func run(_ language: Syntax.Language) {
        switch language {
        case .code(let grammar): code(grammar)
        case .markup: markup()
        case .css(let lineComments): css(lineComments: lineComments)
        case .yaml: yaml()
        case .settings: settings()
        case .markdown: markdown()
        }
    }

    // MARK: Helpers

    private func byte(_ index: Int) -> UInt8 { index >= 0 && index < end ? bytes[index] : 0 }
    private func matches(_ text: [UInt8], at index: Int) -> Bool {
        guard index + text.count <= end, bytes[index] == text[0] else { return false }
        for k in 1..<max(1, text.count) where bytes[index + k] != text[k] { return false }
        return true
    }
    private mutating func add(_ from: Int, _ to: Int, _ kind: Kind) { if to > from { tokens.append((from..<to, kind)) } }
    private func lineEnd(_ from: Int) -> Int {
        var k = from
        while k < end, bytes[k] != newline { k += 1 }
        return k
    }
    private func skipSpaces(_ from: Int) -> Int {
        var k = from
        while k < end, bytes[k].isSpace { k += 1 }
        return k
    }
    private func find(_ text: [UInt8], from: Int, to limit: Int? = nil) -> Int? {
        let stop = min(end, limit ?? end)
        var k = from
        while k + text.count <= stop { if matches(text, at: k) { return k }; k += 1 }
        return nil
    }
    private func text(_ from: Int, _ to: Int) -> String { String(decoding: bytes[from..<to], as: UTF8.self) }

    // MARK: Programming languages

    /// Reads code up to `closing`, when it's inside a string.
    private mutating func code(_ g: Grammar, opening: UInt8 = 0, closing: UInt8? = nil, oneLine: Bool = false, depth: Int = 0) {
        var nesting = 0
        while i < end {
            let c = bytes[i]
            if c == newline {
                if oneLine { return }
                i += 1
                previous = newline
                readHeredocs()
                continue
            }
            if c.isSpace { i += 1; continue }
            if let closing {
                if c == opening { nesting += 1 } else if c == closing {
                    if nesting == 0 { return }
                    nesting -= 1
                }
            }
            if comment(g) || heredoc(g) || quote(g, depth) || character(g) || regex(g) || number() || marker(g) || name(g) { continue }
            i += g.shell && c == backslash ? 2 : 1
            previous = c
            afterKeyword = false
        }
        i = min(i, end)
    }

    private mutating func comment(_ g: Grammar) -> Bool {
        let start = i
        if let (open, close) = g.block, matches(open, at: i) {
            i += open.count
            var depth = 1
            while i < end, depth > 0 {
                if matches(close, at: i) { depth -= 1; i += close.count } else if g.nests, matches(open, at: i) { depth += 1; i += open.count } else { i += 1 }
            }
            add(start, i, .comment)
            return true
        }
        guard g.line.contains(where: { matches($0, at: i) }) else { return false }
        if g.shell, i > 0, !bytes[i - 1].isSpace, ![newline, UInt8(ascii: ";"), UInt8(ascii: "("), UInt8(ascii: "&")].contains(bytes[i - 1]) { return false }
        if g.quotes.contains(where: { $0.open.count > 1 && $0.kind == .attribute && matches($0.open, at: i) }) { return false }  // PHP's #[…]
        i = lineEnd(i)
        add(start, i, .comment)
        return true
    }

    private mutating func quote(_ g: Grammar, _ depth: Int) -> Bool {
        guard let q = g.quotes.first(where: { matches($0.open, at: i) }) else { return false }
        // The r in `var"` isn't the start of a raw string.
        if q.open[0].startsName, byte(i - 1).continuesName { return false }
        var start = i
        i += q.open.count
        while i < end {
            if matches(q.close, at: i) { if q.close != [newline] { i += q.close.count }; break }
            if !q.spansLines, bytes[i] == newline { break }
            if let open = q.code, depth < 8, matches(open, at: i) {
                i += open.count
                add(start, i, q.kind)
                previous = 0
                let bracket = open[open.count - 1]
                code(g, opening: bracket, closing: bracket == UInt8(ascii: "(") ? UInt8(ascii: ")") : UInt8(ascii: "}"), oneLine: !q.spansLines, depth: depth + 1)
                start = i
                if byte(i) != newline { i = min(i + 1, end) }
                continue
            }
            i += q.escapes && bytes[i] == backslash && byte(i + 1) != newline ? 2 : 1
        }
        i = min(i, end)
        add(start, i, g.keys && byte(skipSpaces(i)) == colon ? .attribute : q.kind)
        previous = apostrophe
        afterKeyword = false
        return true
    }

    /// `'x'` is a character. In Rust, `'x` without the second quote is a lifetime.
    private mutating func character(_ g: Grammar) -> Bool {
        guard g.characters, bytes[i] == apostrophe else { return false }
        let start = i
        var k = i + 1
        if byte(k) == backslash {
            k += 2
            while k < min(end, start + 14), bytes[k] != apostrophe, bytes[k] != newline { k += 1 }
        } else if k < end, bytes[k] != newline {
            k += 1
            while k < end, bytes[k] & 0xC0 == 0x80 { k += 1 }
        }
        if byte(k) == apostrophe, k > start + 1 { i = k + 1; add(start, i, .string) } else {
            i += 1
            while i < end, bytes[i].continuesName { i += 1 }
            add(start, i, i > start + 1 ? .attribute : .string)
        }
        previous = apostrophe
        return true
    }

    /// A slash starts a pattern where a value is expected, and divides anywhere else.
    private mutating func regex(_ g: Grammar) -> Bool {
        guard g.regex, bytes[i] == slash, afterKeyword || previous == 0 || previous == newline || "(,=:[!&|?{;+~".utf8.contains(previous) else { return false }
        var k = i + 1, inClass = false
        while k < min(end, i + 500), bytes[k] != newline {
            switch bytes[k] {
            case backslash: k += 1
            case UInt8(ascii: "["): inClass = true
            case UInt8(ascii: "]"): inClass = false
            case slash where !inClass:
                k += 1
                while k < end, bytes[k].continuesName { k += 1 }
                add(i, k, .string)
                i = k
                previous = apostrophe
                afterKeyword = false
                return true
            default: break
            }
            k += 1
        }
        return false
    }

    private mutating func number() -> Bool {
        guard bytes[i].isDigit else { return false }
        let start = i
        while i < end {
            let c = bytes[i]
            if c.continuesName || (c == dot && byte(i + 1).isDigit) { i += 1 }
            else if c == UInt8(ascii: "+") || c == dash, "eEpP".utf8.contains(bytes[i - 1]), byte(start + 1) != UInt8(ascii: "x"), byte(i + 1).isDigit { i += 1 }
            else { break }
        }
        add(start, i, .number)
        previous = UInt8(ascii: "0")
        afterKeyword = false
        return true
    }

    private mutating func marker(_ g: Grammar) -> Bool {
        guard g.markers.contains(bytes[i]) else { return false }
        var k = i + 1
        while byte(k) == bytes[i] { k += 1 }  // Ruby's @@name
        guard byte(k).startsName || (g.shell && byte(k).isDigit) else { return false }
        while k < end, bytes[k].continuesName { k += 1 }
        add(i, k, .attribute)
        i = k
        previous = UInt8(ascii: "a")
        afterKeyword = false
        return true
    }

    private mutating func name(_ g: Grammar) -> Bool {
        guard bytes[i].startsName else { return false }
        let start = i
        while i < end, bytes[i].continuesName { i += 1 }
        // `foo.default` is a name, not a keyword.
        let isMember = previous == dot
        previous = UInt8(ascii: "a")
        afterKeyword = false
        if i - start <= 24 {
            var word = text(start, i)
            if g.ignoresCase { word = word.lowercased() }
            if !isMember, g.keywords.contains(word) { add(start, i, .keyword); afterKeyword = true; return true }
            if !isMember, g.types.contains(word) { add(start, i, .type); return true }
        }
        if g.capitalTypes, bytes[start].isUpper { add(start, i, .type) }
        else if byte(i) == UInt8(ascii: "(") { add(start, i, .function) }
        return true
    }

    // MARK: Here-documents

    private mutating func heredoc(_ g: Grammar) -> Bool {
        guard g.heredocs, failedHeredocs < 20, openHeredocs.count < 5, bytes[i] == UInt8(ascii: "<"), byte(i + 1) == UInt8(ascii: "<") else { return false }
        var k = i + 2
        if byte(k) == UInt8(ascii: "<") {
            guard g.markers.contains(dollar), !g.shell else { i = k + 1; return true }  // the shell's <<<
            k += 1
        }
        if byte(k) == dash || byte(k) == UInt8(ascii: "~") { k += 1 }
        // Ruby's `list << NAME` adds to a list.
        if g.shell || g.markers.contains(dollar) { k = skipSpaces(k) }
        let mark = byte(k)
        let isQuoted = mark == apostrophe || mark == UInt8(ascii: "\"")
        if isQuoted { k += 1 }
        let start = k
        while k < end, bytes[k].continuesName { k += 1 }
        guard k > start, bytes[start].startsName else { return false }
        let word = Array(bytes[start..<k])
        guard terminator(word, from: lineEnd(k)) != nil else { failedHeredocs += 1; return false }
        if isQuoted, byte(k) == mark { k += 1 }
        add(i, k, .string)
        openHeredocs.append(word)
        i = k
        previous = apostrophe
        return true
    }

    /// Where the line holding only `word` starts.
    private func terminator(_ word: [UInt8], from: Int) -> Int? {
        var line = from + 1
        while line < end {
            let start = skipSpaces(line)
            if matches(word, at: start), !byte(start + word.count).continuesName { return start }
            line = lineEnd(line) + 1
        }
        return nil
    }

    private mutating func readHeredocs() {
        for word in openHeredocs {
            guard let close = terminator(word, from: i - 1) else { break }
            add(i, close + word.count, .string)
            i = close + word.count
        }
        openHeredocs = []
    }

    // MARK: HTML and XML

    private mutating func markup() {
        let open = UInt8(ascii: "<"), close = UInt8(ascii: ">")
        func blockEnd(_ text: String, _ from: Int) -> Int { find(Array(text.utf8), from: from).map { $0 + text.utf8.count } ?? end }
        while i < end {
            let start = i
            if bytes[i] == UInt8(ascii: "&") {
                i += 1
                while i < min(end, start + 12), bytes[i].continuesName || bytes[i] == pound { i += 1 }
                if byte(i) == UInt8(ascii: ";") { i += 1; add(start, i, .number) }
                continue
            }
            guard bytes[i] == open else { i += 1; continue }
            if matches(Array("<!--".utf8), at: i) { i = blockEnd("-->", i); add(start, i, .comment); continue }
            if matches(Array("<![CDATA[".utf8), at: i) { i = blockEnd("]]>", i); add(start, i, .string); continue }
            i += 1
            if byte(i) == slash || byte(i) == UInt8(ascii: "?") || byte(i) == UInt8(ascii: "!") { i += 1 }
            guard byte(i).startsName else { continue }
            let name = i
            while i < end, bytes[i].continuesName || bytes[i] == colon || bytes[i] == dash || bytes[i] == dot { i += 1 }
            add(start, i, .keyword)
            let tag = text(name, min(i, name + 12)).lowercased(), opens = name == start + 1
            var isTypeScript = false
            while i < end, bytes[i] != close {
                let c = bytes[i], from = i
                if c == UInt8(ascii: "\"") || c == apostrophe {
                    i += 1
                    while i < end, bytes[i] != c { i += 1 }
                    i = min(i + 1, end)
                    add(from, i, .string)
                } else if c.startsName || c == colon || c == at || c == pound {
                    while i < end, !bytes[i].isSpace, ![newline, close, slash, UInt8(ascii: "="), UInt8(ascii: "\""), apostrophe].contains(bytes[i]) { i += 1 }
                    if i == from { i += 1 }
                    add(from, i, .attribute)
                } else if c == open { break } else { i += 1 }  // an unfinished tag
            }
            guard byte(i) == close else { continue }
            let selfClosing = bytes[i - 1] == slash
            add(selfClosing ? i - 1 : i, i + 1, .keyword)
            i += 1
            isTypeScript = tag == "script"
            guard opens, !selfClosing, isTypeScript || tag == "style" else { continue }
            // Scripts and styles are in their own language until their closing tag.
            let whole = end
            end = find(Array("</\(tag)".utf8), from: i) ?? whole
            previous = 0
            if isTypeScript { code(.javascript) } else { css(lineComments: false) }
            i = end
            end = whole
        }
    }

    // MARK: CSS

    private mutating func css(lineComments: Bool) {
        var depth = 0, startsItem = true
        func continues(_ c: UInt8) -> Bool { c.continuesName || c == dash }
        while i < end {
            let start = i, c = bytes[i]
            if c == newline || c.isSpace { i += 1; continue }
            if c == slash, byte(i + 1) == UInt8(ascii: "*") {
                i = find(Array("*/".utf8), from: i + 2).map { $0 + 2 } ?? end
                add(start, i, .comment)
                continue
            }
            if lineComments, c == slash, byte(i + 1) == slash { i = lineEnd(i); add(start, i, .comment); continue }
            let wasStart = startsItem
            startsItem = false
            if c == UInt8(ascii: "\"") || c == apostrophe {
                i += 1
                while i < end, bytes[i] != c, bytes[i] != newline { i += bytes[i] == backslash ? 2 : 1 }
                i = min(i + 1, end)
                add(start, i, .string)
            } else if c == UInt8(ascii: "{") { depth += 1; startsItem = true; i += 1 }
            else if c == UInt8(ascii: "}") { depth = max(0, depth - 1); startsItem = true; i += 1 }
            else if c == UInt8(ascii: ";") { startsItem = true; i += 1 }
            else if c.isDigit || ((c == dot || c == dash) && byte(i + 1).isDigit) {
                i += 1
                while i < end, bytes[i].continuesName || bytes[i] == UInt8(ascii: "%") || (bytes[i] == dot && byte(i + 1).isDigit) { i += 1 }
                add(start, i, .number)
            } else if c == at || c == UInt8(ascii: "!") || c == dollar {
                i += 1
                while i < end, continues(bytes[i]) { i += 1 }
                add(start, i, c == dollar ? .attribute : .keyword)
            } else if (c == dot || c == pound), continues(byte(i + 1)) {
                i += 1
                while i < end, continues(bytes[i]) { i += 1 }
                // In a rule's body, #fff is a colour. Outside, #name picks an element.
                add(start, i, c == pound && depth > 0 && !wasStart ? .number : .type)
            } else if continues(c) {
                while i < end, continues(bytes[i]) { i += 1 }
                let after = skipSpaces(i)
                if byte(i) == UInt8(ascii: "(") { add(start, i, .function) }
                else if start + 2 < i, bytes[start] == dash, bytes[start + 1] == dash { add(start, i, .attribute) }
                else if wasStart, depth > 0, byte(after) == colon, !byte(after + 1).startsName || byte(after + 1).isSpace { add(start, i, .attribute) }
                else if depth == 0 { add(start, i, .keyword) }
            } else { i += 1 }
        }
        i = min(i, end)
    }

    // MARK: Settings files

    /// Colours a plain value: a quoted string, a number or a word such as `true`.
    private mutating func value(_ from: Int, _ to: Int, words: Set<String>) {
        var last = to
        while last > from, bytes[last - 1].isSpace { last -= 1 }
        guard last > from else { return }
        if words.contains(text(from, min(last, from + 8)).lowercased()), last - from <= 8 { add(from, last, .keyword) }
        else if Double(text(from, min(last, from + 32))) != nil, last - from <= 32 { add(from, last, .number) }
        else { add(from, last, .string) }
    }

    /// The end of a value: where a comment starts, or the end of the line. Quotes hide a `#`.
    private func valueEnd(_ from: Int, _ line: Int, marks: [UInt8]) -> Int {
        var k = from
        var quote: UInt8?
        while k < line {
            let c = bytes[k]
            if let open = quote {
                if c == backslash, open != apostrophe { k += 1 } else if c == open { quote = nil }
            } else if (c == UInt8(ascii: "\"") || c == apostrophe), k == from || !byte(k - 1).continuesName { quote = c }
            else if marks.contains(c), k == from || byte(k - 1).isSpace { return k }
            k += 1
        }
        return line
    }

    private mutating func yaml() {
        let words: Set<String> = ["true", "false", "null", "yes", "no", "on", "off", "~"]
        var block: Int?  // the indentation of the key that owns the text below it
        while i < end {
            let line = lineEnd(i), first = skipSpaces(i), indent = first - i
            defer { i = line + 1 }
            if let owner = block {
                if first >= line || indent > owner { add(first, line, .string); continue }
                block = nil
            }
            guard first < line else { continue }
            if bytes[first] == pound { add(first, line, .comment); continue }
            if matches(Array("---".utf8), at: first) { add(first, first + 3, .keyword); continue }
            var k = first
            while byte(k) == dash, byte(k + 1).isSpace, k < line { k = skipSpaces(k + 1) }
            let stop = valueEnd(k, line, marks: [pound])
            // A key ends at a colon followed by a space.
            var split: Int?, quote: UInt8?
            for j in k..<max(k, stop) {
                let c = bytes[j]
                if let open = quote { if c == open { quote = nil } }
                else if c == UInt8(ascii: "\"") || c == apostrophe, j == k { quote = c }
                else if c == colon, j + 1 >= stop || byte(j + 1).isSpace { split = j; break }
            }
            if let split { add(k, split, .attribute); k = skipSpaces(split + 1) }
            if k < stop {
                if bytes[k] == UInt8(ascii: "|") || bytes[k] == UInt8(ascii: ">") { block = indent; add(k, stop, .keyword) }
                else if "&*!".utf8.contains(bytes[k]) {
                    let from = k
                    while k < stop, !bytes[k].isSpace { k += 1 }
                    add(from, k, .type)
                    value(skipSpaces(k), stop, words: words)
                } else { value(k, stop, words: words) }
            }
            add(stop, line, .comment)
        }
        i = min(i, end)
    }

    /// TOML, INI and similar: `[section]` and `key = value`.
    private mutating func settings() {
        let marks = [pound, UInt8(ascii: ";")]
        var multiline: [UInt8]?
        while i < end {
            let line = lineEnd(i), first = skipSpaces(i)
            defer { i = line + 1 }
            if let close = multiline {
                add(i, line, .string)
                if find(close, from: i, to: line) != nil { multiline = nil }
                continue
            }
            guard first < line else { continue }
            if marks.contains(bytes[first]) || matches([slash, slash], at: first) { add(first, line, .comment); continue }
            if bytes[first] == UInt8(ascii: "["), !bytes[first..<line].contains(UInt8(ascii: ",")) {
                let stop = valueEnd(first, line, marks: marks)
                add(first, stop, .type)
                add(stop, line, .comment)
                continue
            }
            guard let equals = bytes[first..<line].firstIndex(where: { $0 == UInt8(ascii: "=") }) else {
                value(first, valueEnd(first, line, marks: marks), words: [])
                continue
            }
            add(first, equals, .attribute)
            let from = skipSpaces(equals + 1)
            if let mark = [Array("\"\"\"".utf8), Array("'''".utf8)].first(where: { matches($0, at: from) }), find(mark, from: from + 3, to: line) == nil {
                multiline = mark
                add(from, line, .string)
                continue
            }
            let stop = valueEnd(from, line, marks: marks)
            value(from, stop, words: ["true", "false", "yes", "no", "on", "off"])
            add(stop, line, .comment)
        }
        i = min(i, end)
    }

    // MARK: Markdown

    private mutating func markdown() {
        let tick = UInt8(ascii: "`")
        var fence: [UInt8]?
        while i < end {
            let line = lineEnd(i), first = skipSpaces(i)
            defer { i = line + 1 }
            guard first < line else { continue }
            if let open = fence {
                add(i, line, .string)
                if matches(open, at: first) { fence = nil }
                continue
            }
            if let open = [Array("```".utf8), Array("~~~".utf8)].first(where: { matches($0, at: first) }) { fence = open; add(first, line, .string); continue }
            if bytes[first] == pound {
                var k = first
                while byte(k) == pound { k += 1 }
                if byte(k).isSpace { add(first, line, .keyword); continue }
            }
            if bytes[first] == UInt8(ascii: ">") { add(first, line, .comment); continue }
            var k = first
            if "-*+".utf8.contains(bytes[k]), byte(k + 1).isSpace { add(k, k + 1, .keyword); k += 1 }
            while k < line {
                if bytes[k] == tick, let close = bytes[(k + 1)..<line].firstIndex(of: tick) { add(k, close + 1, .string); k = close + 1 }
                else if bytes[k] == UInt8(ascii: "]"), byte(k + 1) == UInt8(ascii: "("), let close = bytes[(k + 1)..<min(line, k + 2000)].firstIndex(of: UInt8(ascii: ")")) {
                    add(k + 2, close, .attribute)
                    k = close + 1
                } else { k += 1 }
            }
        }
        i = min(i, end)
    }
}
