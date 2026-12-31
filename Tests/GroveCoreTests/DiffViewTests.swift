import Foundation
import Testing
@testable import GroveCore

/// Every coloured token as "kind:text", in order.
private func tokens(_ path: String, _ source: String) throws -> [String] {
    var lexer = Lexer([UInt8](source.utf8))
    lexer.run(try #require(Syntax.language(path)))
    return lexer.tokens.map { "\($0.kind):\(String(decoding: lexer.bytes[$0.range], as: UTF8.self))" }
}

@Suite struct SyntaxTests {
    @Test func swift() throws {
        #expect(try tokens("a.swift", #"@State let n: Int = 0x1F + 2.5 // é"#)
            == ["attribute:@State", "keyword:let", "type:Int", "number:0x1F", "number:2.5", "comment:// é"])
        #expect(try tokens("a.swift", #"let s = "a \(f("x") + 1) b"; x.default"#)
            == ["keyword:let", #"string:"a \("#, "function:f", #"string:"x""#, "number:1", #"string:) b""#])
        #expect(try tokens("a.swift", "/* a /* b */ c */ if") == ["comment:/* a /* b */ c */", "keyword:if"])
        // An unfinished string ends with its line.
        #expect(try tokens("a.swift", "\"abc\nlet") == ["string:\"abc", "keyword:let"])
        #expect(try tokens("a.swift", "\"\"\"\na \"b\"\n\"\"\"\nlet") == ["string:\"\"\"\na \"b\"\n\"\"\"", "keyword:let"])
        #expect(try tokens("a.swift", "0..<10") == ["number:0", "number:10"])
    }

    @Test func javascriptTellsPatternsFromDivision() throws {
        #expect(try tokens("a.ts", #"const r = /["'\/]/g; a / b / c"#) == ["keyword:const", #"string:/["'\/]/g"#])
        #expect(try tokens("a.js", "return /x/.test(y)") == ["keyword:return", "string:/x/", "function:test"])
        #expect(try tokens("a.js", "`a ${b ? `c` : {d: 1}} e` + 2") == ["string:`a ${", "string:`c`", "number:1", "string:} e`", "number:2"])
        #expect(try tokens("a.jsx", "<b>don't</b>\nlet") == ["string:'t</b>", "keyword:let"])
    }

    @Test func otherLanguages() throws {
        #expect(try tokens("a.py", "@cache\ndef f(x): # hi\n  '''a\nb''' None") == ["attribute:@cache", "keyword:def", "function:f", "comment:# hi", "string:'''a\nb'''", "keyword:None"])
        #expect(try tokens("a.rs", "fn f<'a>(c: char) { 'x'; '\\n' } #[test]") == ["keyword:fn", "attribute:'a", "type:char", "string:'x'", "string:'\\n'", "attribute:#[test]"])
        #expect(try tokens("a.sql", "SELECT a FROM b -- c") == ["keyword:SELECT", "keyword:FROM", "comment:-- c"])
        #expect(try tokens("a.go", "x := `a\\` + \"b\"") == ["string:`a\\`", "string:\"b\""])
        #expect(try tokens("Dockerfile", "FROM node:20\nRUN echo $HOME") == ["keyword:FROM", "number:20", "keyword:RUN", "attribute:$HOME"])
        #expect(try tokens("a.json", #"{"a" : "b", "c": [1, true]}"#) == [#"attribute:"a""#, #"string:"b""#, #"attribute:"c""#, "number:1", "keyword:true"])
        #expect(try tokens("a.php", "#[Pure] $a = 1; # b") == ["attribute:#[Pure]", "attribute:$a", "number:1", "comment:# b"])
    }

    @Test func shellHeredocsAndHashes() throws {
        #expect(try tokens("a.sh", "echo $# it\\'s # c") == ["comment:# c"])
        // The apostrophe in the text must not start a string.
        #expect(try tokens("a.sh", "cat <<'EOF'\ndon't\nEOF\nif") == ["string:<<'EOF'", "string:don't\nEOF", "keyword:if"])
        #expect(try tokens("a.sh", "cat <<EOF\ndon") == [])
        #expect(try tokens("a.rb", "list << NAME\nend") == ["type:NAME", "keyword:end"])
    }

    @Test func markupAndStyles() throws {
        #expect(try tokens("a.html", "<!-- x --><a href=\"y\">don't &amp;</a>")
            == ["comment:<!-- x -->", "keyword:<a", "attribute:href", "string:\"y\"", "keyword:>", "number:&amp;", "keyword:</a", "keyword:>"])
        #expect(try tokens("a.html", "<script>let a</script><style>a{color:#fff}</style>")
            == ["keyword:<script", "keyword:>", "keyword:let", "keyword:</script", "keyword:>", "keyword:<style", "keyword:>",
                "keyword:a", "attribute:color", "number:#fff", "keyword:</style", "keyword:>"])
        #expect(try tokens("a.css", "a:hover .b { margin: -1.5em var(--x); } @media") == ["keyword:a", "keyword:hover", "type:.b", "attribute:margin", "number:-1.5em", "function:var", "attribute:--x", "keyword:@media"])
    }

    @Test func settingsFiles() throws {
        #expect(try tokens("a.yml", "- a: don't # c\n  b: 12\n  c: |\n    x: y\nd: \"#e\"")
            == ["attribute:a", "string:don't", "comment:# c", "attribute:b", "number:12", "attribute:c", "keyword:|", "string:x: y", "attribute:d", "string:\"#e\""])
        #expect(try tokens("a.toml", "[a]\nb = true # c\nd = \"e\"") == ["type:[a]", "attribute:b ", "keyword:true", "comment:# c", "attribute:d ", "string:\"e\""])
        #expect(try tokens("a.md", "# T\na `b` [c](d)\n```\nx\n```\ny") == ["keyword:# T", "string:`b`", "attribute:d", "string:```", "string:x", "string:```"])
        #expect(Syntax.language("a.unknown") == nil)
    }

    /// Cut-off and garbled files must neither crash nor give overlapping colours, and stay fast.
    @Test func survivesAnything() throws {
        let paths = ["a.swift", "a.c", "a.cs", "a.java", "a.kt", "a.scala", "a.dart", "a.js", "a.go", "a.rs", "a.zig", "a.py", "a.rb", "a.php", "a.lua", "a.sh", "a.sql",
                     "a.hs", "a.ex", "a.r", "a.tf", "a.proto", "a.graphql", "a.json", "Makefile", "Dockerfile", "a.cmake", "a.html", "a.css", "a.scss", "a.yml", "a.toml", "a.md"]
        let pieces = ["\"", "'", "`", "\"\"\"", "\\", "\\(", "${", "#{", "{", "}", "(", ")", "/*", "*/", "//", "#", "<<EOF", "EOF", "<", ">", "<script>", "</script>", "<!--", "-->",
                      "\n", " ", "let", "é", "1e", "+", "-", "=", ":", "|", "[", "]", "[[", "@", "$", "R\"(", "#[", "/", "\r", ";", "\t", "\u{1F600}", "```", "&", "."]
        var seed: UInt64 = 7
        func random(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
        for path in paths {
            let language = try #require(Syntax.language(path))
            for _ in 0..<150 {
                var bytes = [UInt8]((0..<random(60)).map { _ in pieces[random(pieces.count)] }.joined().utf8)
                if random(4) == 0 { bytes = Array(bytes.dropLast(random(4))) + [0xff, 0xc3] }
                var lexer = Lexer(bytes)
                lexer.run(language)
                var last = 0
                for token in lexer.tokens {
                    #expect(token.range.lowerBound >= last && token.range.upperBound <= bytes.count, "\(path): \(String(decoding: bytes, as: UTF8.self))")
                    last = token.range.upperBound
                }
            }
        }
    }

    @Test func colorsFollowLinesAndStateFromAbove() async throws {
        let s = try await Sandbox()
        let top = "/*\n" + (1...20).map { "note \($0)\n" }.joined()
        try await s.commit("a.swift", top + "old\n*/\nlet a = 1\n", "one")
        try s.write("a.swift", top + "new\n*/\nlet a = 2\n")
        let file = try #require(try await s.repo.status().unstaged.first)
        let diff = try await s.repo.diff(workingFile: file, staged: false)
        let both = try await s.repo.versions(of: file, in: .unstaged, limit: Syntax.sizeLimit)
        var colors = Syntax.colors(for: diff, path: "a.swift", old: both.old, new: both.new)
        let lines = diff.hunks.flatMap(\.lines)
        let old = try #require(lines.first { $0.text == "old" }), new = try #require(lines.first { $0.text == "new" })
        #expect(colors[old.id] == [SyntaxSpan(range: 0..<3, kind: .comment)] && colors[new.id] == [SyntaxSpan(range: 0..<3, kind: .comment)])
        let code = try #require(lines.first { $0.text == "let a = 2" })
        #expect(colors[code.id] == [SyntaxSpan(range: 0..<3, kind: .keyword), SyntaxSpan(range: 8..<9, kind: .number)])
        // Lines that no longer match the file get no colours instead of wrong ones.
        colors = Syntax.colors(for: diff, path: "a.swift", old: nil, new: Data("let x\n".utf8) + (both.new ?? Data()))
        #expect(colors[old.id] == nil && colors[code.id] == nil)
    }
}

@Suite struct DiffOptionTests {
    @Test func whitespaceCanBeHidden() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "one\ntwo\nthree\n", "base")
        try s.write("a.txt", "  one\ntwo\nTHREE\n")
        let file = try #require(try await s.repo.status().unstaged.first)
        let plain = try await s.repo.diff(file, in: .unstaged)
        #expect(plain.additions == 2 && !plain.ignoresWhitespace)
        let hidden = try await s.repo.diff(file, in: .unstaged, ignoringWhitespace: true)
        #expect(hidden.additions == 1 && hidden.deletions == 1 && hidden.ignoresWhitespace && !hidden.hasOnlyWhitespaceChanges)
        // Nothing may be staged from it.
        await #expect(throws: CommandError.self) { try await s.repo.apply(.stage, lines: Set(hidden.hunks[0].lines.map(\.id)), of: hidden, file: file) }
        #expect(try await s.indexed("a.txt") == "one\ntwo\nthree\n")

        try s.write("a.txt", "\tone\ntwo \r\nthree\n")
        let only = try await s.repo.diff(file, in: .unstaged, ignoringWhitespace: true)
        #expect(only.hunks.isEmpty && only.hasOnlyWhitespaceChanges)
        try await s.repo.stageAll()
        #expect(try await s.repo.diff(file, in: .staged, ignoringWhitespace: true).hasOnlyWhitespaceChanges)
        try await s.repo.commit(message: "spaces")
        #expect(try await s.repo.diff(file, in: .commit(try await s.head()), ignoringWhitespace: true).hasOnlyWhitespaceChanges)
    }

    @Test func newFilesStayStageableWithWhitespaceHidden() async throws {
        let s = try await Sandbox()
        try s.write("n.txt", "a\n\n b\n")
        let file = try #require(try await s.repo.status().unstaged.first)
        let diff = try await s.repo.diff(file, in: .unstaged, ignoringWhitespace: true)
        #expect(diff.additions == 3 && !diff.ignoresWhitespace)
    }

    @Test func versionsOfAFile() async throws {
        let s = try await Sandbox()
        func versions(_ file: FileChange, _ c: GitRepository.Comparison, limit: Int = 100) async throws -> [String?] {
            let v = try await s.repo.versions(of: file, in: c, limit: limit)
            return [v.old, v.new].map { $0.map { String(decoding: $0, as: UTF8.self) } }
        }
        let first = try await s.commit("dir/a b.png", "1", "one")
        let a = FileChange(path: "dir/a b.png", oldPath: nil, kind: .modified)
        #expect(try await versions(FileChange(path: a.path, oldPath: nil, kind: .added), .commit(first)) == [nil, "1"])
        try s.write(a.path, "22")
        try await s.repo.stageAll()
        try s.write(a.path, "333")
        #expect(try await versions(a, .staged) == ["1", "22"])
        #expect(try await versions(a, .unstaged) == ["22", "333"])
        #expect(try await versions(a, .since(first)) == ["1", "333"])
        #expect(try await versions(a, .unstaged, limit: 2) == ["22", nil])
        try await s.repo.commit(message: "two")
        #expect(try await versions(a, .commit(try await s.head())) == ["1", "22"])
        try s.write("n.png", "n")
        #expect(try await versions(FileChange(path: "n.png", oldPath: nil, kind: .untracked), .unstaged) == [nil, "n"])
        #expect(try await versions(FileChange(path: a.path, oldPath: nil, kind: .deleted), .staged) == ["22", nil])
        #expect(try await versions(FileChange(path: "moved.png", oldPath: a.path, kind: .renamed), .staged) == ["22", nil])

        // A link shows nothing: what it points to isn't part of the repository.
        try FileManager.default.createSymbolicLink(atPath: s.repo.root.appendingPathComponent("l.png").path, withDestinationPath: "n.png")
        #expect(try await versions(FileChange(path: "l.png", oldPath: nil, kind: .untracked), .unstaged) == [nil, nil])
    }

    /// Git LFS keeps a small pointer in the repository. A filter swaps it for the real file.
    @Test func versionsCanBeConverted() async throws {
        let s = try await Sandbox()
        try await s.repo.run("config", "filter.fake.clean", "tr a-z A-Z")
        try await s.repo.run("config", "filter.fake.smudge", "tr A-Z a-z")
        try s.write(".gitattributes", "*.png filter=fake\n")
        try await s.commit("p.png", "real", "one")
        try s.write("p.png", "newer")
        let file = FileChange(path: "p.png", oldPath: nil, kind: .modified)
        #expect(try await s.repo.versions(of: file, in: .unstaged, limit: 100).old == Data("REAL".utf8))
        let v = try await s.repo.versions(of: file, in: .unstaged, converted: true, limit: 100)
        #expect(v.old == Data("real".utf8) && v.new == Data("newer".utf8))
    }
}
