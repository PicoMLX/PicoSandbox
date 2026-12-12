import Foundation
import MCP
import Testing
@testable import SandboxCore

/// Covers edit_file matching, the Pi-style replies from read_file, grep, find and list_files,
/// how run captures command output, and what share_file sends.
@Suite struct FileToolsTests {

    // MARK: edit_file

    private func edit(_ content: String, _ edits: [(String, String)]) throws -> (content: String, reply: String) {
        try FileTools.apply(edits.map { FileTools.Edit(oldText: $0.0, newText: $0.1) }, to: content, path: "/root/a.py")
    }

    @Test func replacesTheOneMatchAndShowsTheLinesItChanged() throws {
        let (content, reply) = try edit("a = 1\nb = 2\nc = 3\n", [("b = 2", "b = 20")])
        #expect(content == "a = 1\nb = 20\nc = 3\n")
        #expect(reply == "Replaced 1 block in /root/a.py.\n@@ line 2\n-b = 2\n+b = 20\n")
    }

    @Test func matchesEveryEditAgainstTheOriginal() throws {
        // The second old text appears only once in the original; the first edit's new text
        // would make it appear twice if edits were applied one after another.
        let (content, reply) = try edit("x = 1\ny = 2\n", [("x = 1", "y = 2"), ("y = 2", "z = 3")])
        #expect(content == "y = 2\nz = 3\n")
        #expect(reply.hasPrefix("Replaced 2 blocks in /root/a.py.\n@@ line 1\n"))
    }

    @Test func refusesTextThatIsMissingRepeatedOrOverlapping() {
        #expect(throws: SpikeError.self) { try edit("a\n", [("b", "c")]) }
        do {
            _ = try edit("a\na\n", [("a", "b")])
            Issue.record("a repeated old text was accepted")
        } catch {
            #expect("\(error)".contains("matches 2 places"))
        }
        do {
            _ = try edit("abcdef", [("abc", "x"), ("cde", "y")])
            Issue.record("overlapping edits were accepted")
        } catch {
            #expect("\(error)".contains("edits[0] and edits[1] overlap"))
        }
        #expect(throws: SpikeError.self) { try edit("a", [("", "b")]) }
        #expect(throws: SpikeError.self) { try edit("a", [("a", "a")]) }
    }

    @Test func aFileWithCRLFTakesOldTextWrittenWithLF() throws {
        let (content, _) = try edit("one\r\ntwo\r\nthree\r\n", [("one\ntwo", "1\n2")])
        #expect(content == "1\r\n2\r\nthree\r\n")
    }

    @Test func overlappingMatchesCountAsMoreThanOne() {
        do {
            _ = try edit("aaa\n", [("aa", "b")])
            Issue.record("an old text that matches twice, overlapping, was accepted")
        } catch {
            #expect("\(error)".contains("matches 2 places"))
        }
    }

    @Test func aFileWithCRLFGetsCRLFInNewTextWhateverTheOldTextHolds() throws {
        let (content, _) = try edit("one\r\ntwo\r\n", [("one", "1\n1.5")])
        #expect(content == "1\r\n1.5\r\ntwo\r\n")
        // Old text that matched LF as written is in a part of the file that uses LF.
        let (mixed, _) = try edit("one\r\ntwo\nthree\n", [("two\nthree", "2\n3")])
        #expect(mixed == "one\r\n2\n3\n")
    }

    @Test func aByteOrderMarkStays() throws {
        let (content, _) = try edit("\u{FEFF}import os\n", [("import os", "import sys")])
        #expect(Array(content.utf8) == [0xEF, 0xBB, 0xBF] + Array("import sys\n".utf8))
    }

    @Test func aByteOrderMarkStaysFromTheFilesBytesToTheEdit() throws {
        let text = try #require(FileTools.text(Data([0xEF, 0xBB, 0xBF] + Array("import os\n".utf8))))
        let (content, _) = try edit(text, [("import os", "import sys")])
        #expect(Array(content.utf8) == [0xEF, 0xBB, 0xBF] + Array("import sys\n".utf8))
        #expect(FileTools.text(Data([0xFF, 0x41])) == nil)
    }

    @Test func takesTheFormsModelsSendEditsIn() throws {
        let one: Value = .object(["old_text": "a", "new_text": "b"])
        let expected = [FileTools.Edit(oldText: "a", newText: "b")]
        #expect(try FileTools.edits(from: ["edits": .array([one])]) == expected)
        #expect(try FileTools.edits(from: ["edits": one]) == expected)
        #expect(try FileTools.edits(from: ["edits": .string(#"[{"old_text":"a","new_text":"b"}]"#)]) == expected)
        #expect(try FileTools.edits(from: ["old_text": "a", "new_text": "b"]) == expected)
        #expect(throws: MCPError.self) { try FileTools.edits(from: [:]) }
    }

    // MARK: read_file

    private func numbered(_ count: Int, width: Int = 0) -> String {
        (1...count).map { String(repeating: "x", count: width) + "line \($0)\n" }.joined()
    }

    @Test func aShortFileComesBackAsItIs() throws {
        #expect(try FileTools.readReply("a\nb", first: 1, requested: nil, totalLines: 2, path: "/f") == "a\nb")
    }

    @Test func aLongFileStopsAt2000LinesAndSaysWhereToGoOn() throws {
        for requested in [nil, 10_000] {
            let reply = try FileTools.readReply(numbered(2000), first: 1, requested: requested, totalLines: 2500, path: "/f")
            #expect(reply.hasSuffix("line 2000\n\n[Showing lines 1-2000 of 2500. Use offset=2001 to continue.]"))
        }
    }

    @Test func wideLinesStopAt50KB() throws {
        let reply = try FileTools.readReply(numbered(100, width: 1000), first: 11, requested: nil, totalLines: 110, path: "/f")
        #expect(reply.hasSuffix("[Showing lines 11-60 of 110 (50 KB limit). Use offset=61 to continue.]"))
    }

    @Test func aLimitShortOfTheEndSaysHowManyLinesAreLeft() throws {
        let reply = try FileTools.readReply(numbered(10), first: 1, requested: 10, totalLines: 100, path: "/f")
        #expect(reply.hasSuffix("line 10\n\n[90 more lines in the file. Use offset=11 to continue.]"))
    }

    @Test func aFirstLineOver50KBPointsAtRun() throws {
        let text = String(repeating: "x", count: FileTools.readBytes)
        let reply = try FileTools.readReply(text, first: 3, requested: nil, totalLines: 3, path: "/f")
        #expect(reply.hasPrefix("[Line 3 is longer than 50 KB."))
    }

    @Test func anOffsetPastTheEndIsAnError() throws {
        #expect(throws: SpikeError.self) { try FileTools.readReply("", first: 5, requested: nil, totalLines: 4, path: "/f") }
        #expect(try FileTools.readReply("", first: 1, requested: nil, totalLines: 0, path: "/f") == "(empty file)")
    }

    // MARK: grep

    private func rg(_ type: String, _ path: String, _ line: Int, _ text: String) -> String {
        #"{"type":"\#(type)","data":{"path":{"text":"\#(path)"},"lines":{"text":"\#(text)\n"},"line_number":\#(line)}}"#
    }

    /// The event `rg --json` ends with, once it searched everything.
    private let summary = #"{"type":"summary","data":{}}"#

    @Test func grepShowsMatchesAndContextWithPathsAndLineNumbers() {
        let json = [
            #"{"type":"begin","data":{"path":{"text":"/root/a.py"}}}"#,
            rg("context", "/root/a.py", 1, "import os"),
            rg("match", "/root/a.py", 2, "def main():"),
            summary,
        ].joined(separator: "\n")
        #expect(FileTools.grepReply(json, folder: "/root", limit: 100, context: 1) == "/root/a.py-1- import os\n/root/a.py:2: def main():")
        #expect(FileTools.grepReply(summary, folder: "/root", limit: 100, context: 0) == nil)
    }

    @Test func grepPathsFromTheSearchFolderComeBackAbsolute() {
        let json = [rg("match", "./src/a.ts", 3, "hit"), summary].joined(separator: "\n")
        #expect(FileTools.grepReply(json, folder: "/root/app/", limit: 100, context: 0) == "/root/app/src/a.ts:3: hit")
        #expect(FileTools.grepReply(json, folder: "/", limit: 100, context: 0) == "/src/a.ts:3: hit")
    }

    @Test func grepStopsAtTheLimitWithTheLastMatchsContext() {
        let json = [
            rg("match", "/a", 1, "hit"), rg("match", "/a", 2, "hit"), rg("context", "/a", 3, "after"),
            rg("match", "/a", 9, "hit"),
        ].joined(separator: "\n")
        #expect(FileTools.grepReply(json, folder: "/", limit: 2, context: 1) == """
            /a:1: hit
            /a:2: hit
            /a-3- after

            [2 matches limit reached. Use limit=4 for more, or a narrower pattern]
            """)
    }

    @Test func grepCutsLongLinesAndReadsBase64Paths() {
        let path = Data("/root/b.txt".utf8).base64EncodedString()
        let json = #"{"type":"match","data":{"path":{"bytes":"\#(path)"},"lines":{"text":"\#(String(repeating: "y", count: 600))"},"line_number":7}}"#
            + "\n" + summary
        let reply = FileTools.grepReply(json, folder: "/root", limit: 100, context: 0) ?? ""
        #expect(reply.hasPrefix("/root/b.txt:7: " + String(repeating: "y", count: 500) + "…"))
        #expect(reply.hasSuffix("[Some lines were cut to 500 characters. Use read_file to see whole lines]"))
    }

    @Test func grepMarksALineTheVMCutShort() {
        // grepScript keeps a long line's first 600 bytes, which can end inside a character.
        let json = #"{"type":"match","data":{"path":{"text":"/a.min.js"},"lines":{"text":"var a=1;\#u{FFFD}"},"line_number":1,"cut":true}}"#
            + "\n" + summary
        #expect(FileTools.grepReply(json, folder: "/", limit: 100, context: 0) == """
            /a.min.js:1: var a=1;…

            [Some lines were cut to 500 characters. Use read_file to see whole lines]
            """)
    }

    @Test func grepSaysWhenTheSearchStoppedBeforeTheEnd() {
        // The 1 MB cut or the time limit stops ripgrep before its summary.
        let stopped = "[The search stopped before the end, so more matches may be missing. Use a narrower path, glob or pattern]"
        let json = [rg("match", "/a", 1, "hit"), #"{"type":"match","data":{"path":{"te"#].joined(separator: "\n")
        #expect(FileTools.grepReply(json, folder: "/", limit: 100, context: 0) == "/a:1: hit\n\n" + stopped)
        let nothing = #"{"type":"begin","data":{"path":{"text":"/a"}}}"# + "\n" + #"{"type":"match","da"#
        #expect(FileTools.grepReply(nothing, folder: "/", limit: 100, context: 0) == "No matches before the search stopped.\n\n" + stopped)
    }

    @Test func grepSaysWhenTheTimeLimitStoppedItBeforeItPrintedAnything() {
        let stopped = "[The search stopped before the end, so more matches may be missing. Use a narrower path, glob or pattern]"
        #expect(FileTools.grepReply("", folder: "/", limit: 100, context: 0, timedOut: true)
            == "No matches before the search stopped.\n\n" + stopped)
    }

    // MARK: find

    @Test func aNamePatternMatchesAtAnyDepth() {
        #expect(FileTools.findArguments(pattern: "*.py", path: "/root", limit: 10)
            == ["fd", "--color=never", "--hidden", "--glob", "--max-results", "11", "--", "*.py", "/root"])
    }

    @Test func aPathPatternStartsAtTheSearchFolder() {
        #expect(FileTools.findArguments(pattern: "./src/*.ts", path: "/root/my[app]/", limit: 10).suffix(5)
            == ["--full-path", "--ignore-case", "--", "/root/my\\[app\\]/src/*.ts", "/root/my[app]/"])
        #expect(!FileTools.findArguments(pattern: "Src/*.ts", path: "/root", limit: 10).contains("--ignore-case"))
        #expect(FileTools.findArguments(pattern: "src/*.ts", path: "/", limit: 10).suffix(2) == ["/src/*.ts", "/"])
        #expect(FileTools.findArguments(pattern: "/etc/*.conf", path: "/root", limit: 10).suffix(3)
            == ["--", "/etc/*.conf", "/root"])
    }

    @Test func findAndListSayWhenTheyHitTheLimit() {
        #expect(FileTools.findReply("", limit: 10) == "No files found matching the pattern.")
        #expect(FileTools.findReply("/a\n/b\n/c\n", limit: 2) == "/a\n/b\n\n[2 results limit reached. Use limit=4 for more, or a narrower pattern]")
        #expect(FileTools.listReply("", limit: 10) == "(empty folder)")
        #expect(FileTools.listReply("app.py\tf\nsrc\td\n.git\td\n", limit: 2) == "app.py\nsrc/\n\n[2 entries limit reached. Use limit=4 for more]")
    }

    @Test func findSaysWhenTheTimeLimitStoppedIt() {
        let stopped = "[The search stopped before the end, so more files may be missing. Use a narrower path or pattern]"
        #expect(FileTools.findReply("", limit: 10, timedOut: true) == "No files found before the search stopped.\n\n" + stopped)
        #expect(FileTools.findReply("/a\n", limit: 10, timedOut: true) == "/a\n\n" + stopped)
    }

    @Test func repliesStopAt50KB() {
        let paths = (1...2000).map { "/root/" + String(repeating: "p", count: 40) + "\($0)" }.joined(separator: "\n")
        #expect(FileTools.findReply(paths, limit: 5000).hasSuffix("[50 KB limit reached]"))
    }

    // MARK: run

    /// Runs `SandboxTools.runSupervisor` here on the Mac, with its captures in `captures`.
    private func supervise(_ command: String, captures: URL) throws -> (stdout: String, stderr: String, status: Int32) {
        let script = SandboxTools.runSupervisor.replacingOccurrences(of: "dir=/tmp/pico-run", with: "dir='\(captures.path)'")
        #expect(script != SandboxTools.runSupervisor)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", script, "pico-run", "10", command]
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self), process.terminationStatus)
    }

    @Test func runKeepsTheOutputOfACommandThatDeletesItsCaptures() throws {
        let captures = FileManager.default.temporaryDirectory.appending(path: "pico-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: captures) }
        let result = try supervise("echo before; rm -rf '\(captures.path)'; echo done; echo warning >&2", captures: captures)
        #expect(result.stdout == "before\ndone\n")
        #expect(result.stderr == "warning\n")
        #expect(result.status == 0)
    }

    // MARK: share_file

    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    @Test func shareFileSendsAnImageAsImageContentNamingItsPath() throws {
        let content = FileTools.sharedContent(path: "/root/chart.png", data: png)
        #expect(content.count == 2)
        #expect(content.first == .text(text: "Sent chart.png (8 bytes, image/png)."))
        guard case let .image(data, mimeType, _, meta) = content.last else {
            Issue.record("not image content: \(content)")
            return
        }
        #expect(Data(base64Encoded: data) == png)
        #expect(mimeType == "image/png")
        #expect(meta?["pico.ai/uri"] == .string("sandbox:///root/chart.png"))
    }

    @Test func shareFileSendsAudioAsAudioAndEverythingElseAsAResource() throws {
        let mp3 = FileTools.sharedContent(path: "/root/a.mp3", data: Data("ID3".utf8))
        guard case let .audio(_, mimeType, _, meta) = mp3.last else {
            Issue.record("not audio content: \(mp3)")
            return
        }
        #expect(mimeType == "audio/mpeg")
        #expect(meta?["pico.ai/uri"] == .string("sandbox:///root/a.mp3"))

        let pdf = Data("%PDF-1.7\n".utf8)
        for (path, type, uri) in [
            ("/root/out/my report.pdf", "application/pdf", "sandbox:///root/out/my%20report.pdf"),
            // SVG can carry scripts, so it's never image content.
            ("/root/logo.svg", "image/svg+xml", "sandbox:///root/logo.svg"),
        ] {
            let content = FileTools.sharedContent(path: path, data: pdf)
            guard case let .resource(resource, _, _) = content.last else {
                Issue.record("not a resource: \(content)")
                continue
            }
            #expect(resource.uri == uri)
            #expect(resource.mimeType == type)
            #expect(resource.blob.flatMap { Data(base64Encoded: $0) } == pdf)
        }
    }

    @Test func aFileWithoutAKnownExtensionGetsItsTypeFromItsFirstBytes() {
        #expect(FileTools.mimeType(path: "/root/plot", data: png) == "image/png")
        #expect(FileTools.mimeType(path: "/root/report", data: Data("%PDF-1.7".utf8)) == "application/pdf")
        #expect(FileTools.mimeType(path: "/root/clip", data: Data([0, 0, 0, 0x20]) + Data("ftypisom".utf8)) == "video/mp4")
        #expect(FileTools.mimeType(path: "/root/build.log", data: Data("ok\n".utf8)) == "text/plain")
        #expect(FileTools.mimeType(path: "/root/blob", data: Data([0x01, 0x00, 0xFE])) == "application/octet-stream")
        #expect(FileTools.mimeType(path: "/root/data.csv", data: Data()) == "text/csv")
        // Linux names that macOS reads as Mac formats.
        #expect(FileTools.mimeType(path: "/root/weights.bin", data: Data([0x01])) == "application/octet-stream")
        #expect(FileTools.mimeType(path: "/root/tone.WAV", data: Data()) == "audio/wav")
    }

    @Test func sizesReadTheWayTheChatShowsThem() {
        #expect(FileTools.sizeText(1) == "1 byte")
        #expect(FileTools.sizeText(1000) == "1000 bytes")
        #expect(FileTools.sizeText(48 * 1024) == "48 KB")
        #expect(FileTools.sizeText(25 << 20) == "25 MB")
        #expect(FileTools.sizeText(30 << 20 | 200 << 10) == "30.2 MB")
        #expect(FileTools.sizeText(25 << 20 + 1) == "25.1 MB")
        #expect(FileTools.tooBigToShare("/root/a.mp4", size: 30 << 20).hasPrefix("/root/a.mp4 is 30 MB, over the 25 MB a shared file can be."))
    }
}
