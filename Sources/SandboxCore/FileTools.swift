import Foundation
import MCP
import UniformTypeIdentifiers

/// The parts of the file tools that don't need a VM: matching edits, turning what ripgrep, fd,
/// find and sed print into replies, and the content `share_file` returns. Limits and wording
/// follow Pi's coding agent
/// (earendil-works/pi, packages/coding-agent/src/core/tools), so a model that knows Pi's tools
/// knows these.
enum FileTools {
    /// The most a reply shows of a file, a search or a listing: whichever limit comes first.
    static let maxLines = 2000
    static let maxBytes = 50 * 1024
    static let maxGrepLineLength = 500
    /// The most `share_file` sends of one file, as Pico Server keeps at most.
    static let maxShareBytes = 25 << 20

    // MARK: edit_file

    struct Edit: Equatable {
        var oldText: String
        var newText: String
    }

    /// `edit_file`'s edits. Besides a list, accepts what models send instead: one edit object,
    /// the list as a JSON string, or `old_text` and `new_text` at the top level.
    static func edits(from arguments: [String: Value]) throws -> [Edit] {
        func edit(_ value: Value) throws -> Edit {
            guard let object = value.objectValue,
                  let oldText = object["old_text"]?.stringValue, let newText = object["new_text"]?.stringValue else {
                throw MCPError.invalidParams("Each edit needs old_text and new_text.")
            }
            return Edit(oldText: oldText, newText: newText)
        }
        var list: [Value] = []
        switch arguments["edits"] {
        case .array(let values):
            list = values
        case .object:
            list = [arguments["edits"]!]
        case .string(let json):
            let decoded = try? JSONDecoder().decode(Value.self, from: Data(json.utf8))
            if case .array(let values) = decoded { list = values } else if let decoded { list = [decoded] }
        default:
            break
        }
        var edits = try list.map(edit)
        if let oldText = arguments["old_text"]?.stringValue, let newText = arguments["new_text"]?.stringValue {
            edits.append(Edit(oldText: oldText, newText: newText))
        }
        guard !edits.isEmpty else { throw MCPError.invalidParams("edits needs at least one {old_text, new_text}.") }
        return edits
    }

    /// A file's bytes as text for `edit_file`, or nil when they aren't UTF-8. Unlike
    /// `String(data:encoding:)`, it keeps a leading byte-order mark, so an edit writes it back.
    static func text(_ data: Data) -> String? {
        String(validating: data, as: UTF8.self)
    }

    /// Applies `edits` to a file's text. Each old text must match exactly one place in the
    /// original, counting matches that overlap, and no two edits may overlap: all are matched
    /// against the original, not one after another. In a file with CRLF line endings, an old text
    /// written with LF also matches, and line breaks in the new text become CRLF, unless the old
    /// text matched LF line breaks as written. Returns the new text and a reply with a line diff
    /// of each change.
    static func apply(_ edits: [Edit], to content: String, path: String) throws -> (content: String, reply: String) {
        let original = Array(content.utf8)
        let usesCRLF = find([13, 10], in: original) != nil
        let label = { (index: Int) in edits.count == 1 ? "old_text" : "edits[\(index)].old_text" }

        var matches: [(index: Int, start: Int, length: Int, replacement: [UInt8])] = []
        for (index, edit) in edits.enumerated() {
            guard !edit.oldText.isEmpty else { throw SpikeError("\(label(index)) is empty in \(path).") }
            var old = Array(edit.oldText.utf8)
            var new = Array(edit.newText.utf8)
            var start = find(old, in: original)
            if start == nil, usesCRLF, old.contains(10) {
                old = withCRLF(old)
                start = find(old, in: original)
            }
            if usesCRLF, withCRLF(old) == old { new = withCRLF(new) }
            guard let start else {
                throw SpikeError("""
                    Could not find \(label(index)) in \(path). It must match the file exactly, \
                    including whitespace and line breaks.
                    """)
            }
            let count = occurrences(of: old, in: original)
            guard count == 1 else {
                throw SpikeError("""
                    \(label(index)) matches \(count) places in \(path). Add surrounding lines \
                    until it matches one.
                    """)
            }
            matches.append((index, start, old.count, new))
        }
        matches.sort { $0.start < $1.start }
        for (previous, next) in zip(matches, matches.dropFirst()) where previous.start + previous.length > next.start {
            throw SpikeError("""
                edits[\(previous.index)] and edits[\(next.index)] overlap in \(path). Merge them into \
                one edit.
                """)
        }

        var result = original
        for match in matches.reversed() {
            result.replaceSubrange(match.start..<match.start + match.length, with: match.replacement)
        }
        guard result != original else { throw SpikeError("No changes made to \(path): the new text is the same.") }

        let blocks = matches.count == 1 ? "1 block" : "\(matches.count) blocks"
        let diff = matches.map { hunk(original, start: $0.start, length: $0.length, replacement: $0.replacement) }
        return (String(decoding: result, as: UTF8.self), "Replaced \(blocks) in \(path).\n" + capped(diff.joined()))
    }

    /// The whole lines one replacement touches, before and after.
    private static func hunk(_ text: [UInt8], start: Int, length: Int, replacement: [UInt8]) -> String {
        let lineStart = text[..<start].lastIndex(of: 10).map { $0 + 1 } ?? 0
        let lineEnd = text[(start + length)...].firstIndex(of: 10) ?? text.count
        let lineNumber = text[..<start].count { $0 == 10 } + 1
        let before = Array(text[lineStart..<lineEnd])
        let after = Array(text[lineStart..<start]) + replacement + Array(text[(start + length)..<lineEnd])
        func lines(_ bytes: [UInt8], _ sign: String) -> String {
            bytes.isEmpty ? "" : String(decoding: bytes, as: UTF8.self)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { sign + $0 + "\n" }.joined()
        }
        return "@@ line \(lineNumber)\n" + lines(before, "-") + lines(after, "+")
    }

    private static func capped(_ diff: String, limit: Int = 4000) -> String {
        guard diff.utf8.count > limit else { return diff }
        return String(decoding: Array(diff.utf8.prefix(limit)), as: UTF8.self) + "\n[diff cut short]\n"
    }

    private static func find(_ needle: [UInt8], in haystack: [UInt8], from start: Int = 0) -> Int? {
        guard !needle.isEmpty, haystack.count - start >= needle.count else { return nil }
        let first = needle[0]
        var index = start
        let last = haystack.count - needle.count
        while index <= last {
            if haystack[index] == first, haystack[index..<index + needle.count].elementsEqual(needle) { return index }
            index += 1
        }
        return nil
    }

    private static func occurrences(of needle: [UInt8], in haystack: [UInt8]) -> Int {
        var count = 0
        var start = 0
        while let index = find(needle, in: haystack, from: start) {
            count += 1
            start = index + 1
        }
        return count
    }

    /// LF line breaks as CRLF, leaving any CRLF as it is.
    private static func withCRLF(_ bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        for (index, byte) in bytes.enumerated() {
            if byte == 10, index == 0 || bytes[index - 1] != 13 { result.append(13) }
            result.append(byte)
        }
        return result
    }

    // MARK: read_file

    /// How many bytes of the requested lines the VM sends: more than `maxBytes`, so a line
    /// that ends past the limit is seen to.
    static let readBytes = maxBytes + 8192

    /// `read_file`'s reply. `text` is what sed printed of the lines from line `first`, cut at
    /// `readBytes`; `requested` is the limit the model asked for, if any, and `totalLines` counts
    /// the whole file. Shows the whole lines that fit `maxLines` and `maxBytes`, and a last line
    /// saying how to go on.
    static func readReply(_ text: String, first: Int, requested: Int?, totalLines: Int, path: String) throws -> String {
        if first > totalLines {
            if totalLines == 0 { return "(empty file)" }
            throw SpikeError("offset \(first) is past the end of \(path), which has \(totalLines) lines.")
        }
        let bytes = Array(text.utf8)
        var end = 0  // bytes shown
        var shown = 0
        var index = 0
        while shown < maxLines, index < bytes.count {
            let lineEnd = bytes[index...].firstIndex(of: 10).map { $0 + 1 } ?? bytes.count
            // A line that ends past `maxBytes` doesn't fit. The VM sends more bytes than that,
            // so a line it cut short never fits either.
            guard lineEnd <= maxBytes else { break }
            end = lineEnd
            shown += 1
            index = lineEnd
        }
        guard shown > 0 else {
            return """
                [Line \(first) is longer than 50 KB. Use run: sed -n '\(first)p' \(path) | head -c \(maxBytes)]
                """
        }
        let content = String(decoding: bytes[..<end], as: UTF8.self)
        let last = first + shown - 1
        let available = min(requested ?? .max, totalLines - first + 1)
        let note: String
        if shown < available {
            let limit = shown == maxLines ? "" : " (50 KB limit)"
            note = "[Showing lines \(first)-\(last) of \(totalLines)\(limit). Use offset=\(last + 1) to continue.]"
        } else if last < totalLines {
            note = "[\(totalLines - last) more lines in the file. Use offset=\(last + 1) to continue.]"
        } else {
            return content
        }
        return content + (content.hasSuffix("\n") ? "\n" : "\n\n") + note
    }

    // MARK: grep

    /// One line of `rg --json`. Text that isn't UTF-8 comes as base64 in `bytes`.
    private struct RipgrepEvent: Decodable {
        struct Text: Decodable {
            var text: String?
            var bytes: String?
            var string: String {
                if let text { return text }
                return bytes.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
            }
        }
        struct Payload: Decodable {
            var path: Text?
            var lines: Text?
            var line_number: Int?
            /// Set by `grepScript` when it kept only the line's start.
            var cut: Bool?
        }
        var type: String
        var data: Payload?
    }

    /// Runs `rg` with the arguments after `$1` on `$1`. In a folder it searches `.` from there, so
    /// that a glob with a slash, such as `src/**/*.ts`, starts at the folder, as `find`'s does.
    /// awk shortens an event over 2,000 bytes to the first 600 bytes of its line, without cutting
    /// a JSON escape, and marks it `"cut":true`, so that one long line can't use up the 1 MB.
    static let grepScript = #"""
        p=$1; shift
        [ -d "$p" ] && cd "$p" && p=.
        rg "$@" "$p" | awk '
        length($0) > 2000 && (i = index($0, "\"lines\":{\"")) && (j = index($0, "\"line_number\":")) > i &&
            match(substr($0, j), /^"line_number":[0-9]+/) {
            i += substr($0, i + 10, 4) == "text" ? 17 : 18
            cut = j - 3 - i > 600
            t = substr($0, i, cut ? 600 : j - 3 - i)
            if (cut) {
                for (n = length(t) - 4; n <= length(t); n++) if (substr(t, n, 1) == "\\") t = substr(t, 1, n - 1)
                sub(/\\+$/, "", t)
            }
            $0 = substr($0, 1, i - 1) t "\"}," substr($0, j, RLENGTH) (cut ? ",\"cut\":true" : "") "}}"
        }
        { print }' | head -c 1000000
        """#

    /// `grep`'s reply from `grepScript`'s output: `path:line: text` for a match and
    /// `path-line- text` for context, up to `limit` matches with the context after the last one.
    /// Paths that start with `./` are in `folder`. Nil when nothing matched and ripgrep finished.
    /// `timedOut` says the time limit stopped the search, perhaps before ripgrep printed anything.
    static func grepReply(_ json: String, folder: String, limit: Int, context: Int, timedOut: Bool = false) -> String? {
        var lines: [String] = []
        var matches = 0
        var moreMatches = false
        var cutLines = false
        var lastFile: String?
        var contextEnd = 0
        let decoder = JSONDecoder()
        var root = folder
        while root.hasSuffix("/") { root.removeLast() }
        let events = json.split(separator: "\n")
        for line in events {
            guard let event = try? decoder.decode(RipgrepEvent.self, from: Data(line.utf8)),
                  event.type == "match" || event.type == "context",
                  let data = event.data, var path = data.path?.string, let number = data.line_number else { continue }
            if path.hasPrefix("./") { path = root + path.dropFirst() }
            func show(asMatch: Bool) {
                var text = data.lines?.string ?? ""
                while text.hasSuffix("\n") || text.hasSuffix("\r") { text.removeLast() }
                if data.cut == true {
                    // The cut can split a character, which decodes as U+FFFD.
                    while text.hasSuffix("\u{FFFD}") { text.removeLast() }
                }
                if data.cut == true || text.count > maxGrepLineLength {
                    text = String(text.prefix(maxGrepLineLength)) + "…"
                    cutLines = true
                }
                lines.append(asMatch ? "\(path):\(number): \(text)" : "\(path)-\(number)- \(text)")
                lastFile = path
            }
            let isMatch = event.type == "match"
            guard matches >= limit else {
                show(asMatch: isMatch)
                if isMatch {
                    matches += 1
                    if matches == limit { contextEnd = number + context }
                }
                continue
            }
            // Past the limit, as Pi does: the lines after the last match shown, up to its
            // context, and a note once another match turns up.
            let inWindow = path == lastFile && number <= contextEnd
            if inWindow { show(asMatch: false) }
            if isMatch { moreMatches = true }
            if moreMatches, !(inWindow && number < contextEnd) { break }
        }
        // ripgrep ends with a summary, unless the 1 MB cut or the time limit stopped it.
        let finished = events.last.flatMap { try? decoder.decode(RipgrepEvent.self, from: Data($0.utf8)) }?.type == "summary"
        let stopped = "The search stopped before the end, so more matches may be missing. Use a narrower path, glob or pattern"
        let complete = !timedOut && (finished || events.isEmpty)
        guard matches > 0 else { return complete ? nil : "No matches before the search stopped.\n\n[\(stopped)]" }
        var notes: [String] = []
        if moreMatches { notes.append("\(limit) matches limit reached. Use limit=\(limit * 2) for more, or a narrower pattern") }
        if !moreMatches, !complete { notes.append(stopped) }
        if cutLines { notes.append("Some lines were cut to \(maxGrepLineLength) characters. Use read_file to see whole lines") }
        return withinLimits(lines, notes: notes)
    }

    // MARK: find

    /// fd's arguments for `find`. A pattern with a slash matches the path: a relative one from
    /// `path`, so `src/*.ts` finds `src/a.ts` but not `pkg/src/b.ts`. A lowercase pattern ignores
    /// case, as fd's smart case would if the search path weren't part of it.
    static func findArguments(pattern: String, path: String, limit: Int) -> [String] {
        var pattern = pattern
        while pattern.hasPrefix("./") { pattern.removeFirst(2) }
        var arguments = ["fd", "--color=never", "--hidden", "--glob", "--max-results", String(limit + 1)]
        if pattern.contains("/") {
            arguments.append("--full-path")
            if !pattern.hasPrefix("/") {
                var root = path
                while root.count > 1, root.hasSuffix("/") { root.removeLast() }
                let escaped = root.map { "\\*?[]{}".contains($0) ? "\\\($0)" : String($0) }.joined()
                if pattern == pattern.lowercased() { arguments.append("--ignore-case") }
                pattern = (escaped == "/" ? "" : escaped) + "/" + pattern
            }
        }
        return arguments + ["--", pattern, path]
    }

    /// `find`'s reply from fd's output, which lists at most `limit + 1` paths. `timedOut` says the
    /// time limit stopped fd, so the list may be incomplete.
    static func findReply(_ output: String, limit: Int, timedOut: Bool = false) -> String {
        var paths = output.split(separator: "\n").map(String.init)
        let stopped = "The search stopped before the end, so more files may be missing. Use a narrower path or pattern"
        guard !paths.isEmpty else {
            return timedOut ? "No files found before the search stopped.\n\n[\(stopped)]" : "No files found matching the pattern."
        }
        var notes: [String] = []
        if paths.count > limit {
            paths = Array(paths.prefix(limit))
            notes.append("\(limit) results limit reached. Use limit=\(limit * 2) for more, or a narrower pattern")
        } else if timedOut {
            notes.append(stopped)
        }
        return withinLimits(paths, notes: notes)
    }

    // MARK: list_files

    /// Prints a folder's entries as `name<TAB>type`, sorted ignoring case, at most `$2` of them;
    /// `type` is `d` for a folder, following links. `-H` lists the folder a link at `$1` points to.
    static let listScript = """
        [ -e "$1" ] || { echo "No such file or folder: $1" >&2; exit 1; }
        [ -d "$1" ] || { echo "Not a folder: $1" >&2; exit 1; }
        find -H "$1" -mindepth 1 -maxdepth 1 -printf '%f\\t%Y\\n' | LC_ALL=C sort -f | head -n "$2"
        """

    /// `list_files`'s reply from `listScript`'s output, which lists at most `limit + 1` entries.
    static func listReply(_ output: String, limit: Int) -> String {
        var entries = output.split(separator: "\n").map { line -> String in
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && parts[1] == "d" ? parts[0] + "/" : String(parts[0])
        }
        guard !entries.isEmpty else { return "(empty folder)" }
        var notes: [String] = []
        if entries.count > limit {
            entries = Array(entries.prefix(limit))
            notes.append("\(limit) entries limit reached. Use limit=\(limit * 2) for more")
        }
        return withinLimits(entries, notes: notes)
    }

    // MARK: share_file

    /// `share_file`'s result: a line for the model, then the file as MCP image content for an
    /// image, audio content for audio, and otherwise an embedded resource with a blob. SVG goes
    /// as a resource, since it can carry scripts. Every file block names its sandbox path in a
    /// `sandbox://` URI: a resource's `uri`, or `_meta["pico.ai/uri"]` on image and audio.
    static func sharedContent(path: String, data: Data) -> [Tool.Content] {
        let name = URL(filePath: path).lastPathComponent
        let type = mimeType(path: path, data: data)
        let uri = "sandbox://" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
        let meta = Metadata(additionalFields: ["pico.ai/uri": .string(uri)])
        let file: Tool.Content = switch type {
        case "image/svg+xml": .resource(resource: .binary(data, uri: uri, mimeType: type))
        case _ where type.hasPrefix("image/"): .image(data: data.base64EncodedString(), mimeType: type, _meta: meta)
        case _ where type.hasPrefix("audio/"): .audio(data: data.base64EncodedString(), mimeType: type, _meta: meta)
        default: .resource(resource: .binary(data, uri: uri, mimeType: type))
        }
        return [.text(text: "Sent \(name) (\(sizeText(data.count)), \(type))."), file]
    }

    /// The type from the file's extension, or, without a known one, from its first bytes.
    static func mimeType(path: String, data: Data) -> String {
        let pathExtension = URL(filePath: path).pathExtension.lowercased()
        if let type = linuxTypes[pathExtension] { return type }
        if !pathExtension.isEmpty, let type = UTType(filenameExtension: pathExtension)?.preferredMIMEType { return type }
        let head = Array(data.prefix(12))
        func starts(_ signature: [UInt8], at offset: Int = 0) -> Bool {
            head.count >= offset + signature.count && Array(head[offset..<offset + signature.count]) == signature
        }
        let signatures: [(bytes: [UInt8], offset: Int, type: String)] = [
            ([0x89, 0x50, 0x4E, 0x47], 0, "image/png"), ([0xFF, 0xD8, 0xFF], 0, "image/jpeg"),
            (Array("GIF8".utf8), 0, "image/gif"), (Array("WEBP".utf8), 8, "image/webp"),
            (Array("WAVE".utf8), 8, "audio/wav"), (Array("ID3".utf8), 0, "audio/mpeg"),
            (Array("OggS".utf8), 0, "audio/ogg"), (Array("fLaC".utf8), 0, "audio/flac"),
            (Array("ftyp".utf8), 4, "video/mp4"), ([0x1A, 0x45, 0xDF, 0xA3], 0, "video/webm"),
            (Array("%PDF".utf8), 0, "application/pdf"), ([0x50, 0x4B, 0x03, 0x04], 0, "application/zip"),
        ]
        if let match = signatures.first(where: { starts($0.bytes, at: $0.offset) }) { return match.type }
        return !data.contains(0) && String(data: data, encoding: .utf8) != nil ? "text/plain" : "application/octet-stream"
    }

    /// Extensions macOS knows as Mac formats (`.bin` is MacBinary) or by names browsers don't use.
    private static let linuxTypes = ["bin": "application/octet-stream", "wav": "audio/wav"]

    static func tooBigToShare(_ path: String, size: Int) -> String {
        """
        \(path) is \(sizeText(size)), over the \(sizeText(maxShareBytes)) a shared file can be. Make it \
        smaller, such as a lower resolution, a shorter clip or a compressed copy, and share that.
        """
    }

    static func sizeText(_ bytes: Int) -> String {
        if bytes == 1 { return "1 byte" }
        if bytes < 1024 { return "\(bytes) bytes" }
        if bytes < 1 << 20 { return "\((bytes + 512) / 1024) KB" }
        // Up, so that a file just over a limit doesn't read as the limit.
        let tenths = (bytes * 10 + (1 << 20) - 1) >> 20
        return tenths % 10 == 0 ? "\(tenths / 10) MB" : "\(tenths / 10).\(tenths % 10) MB"
    }

    // MARK: Shared

    /// `lines` up to `maxBytes`, then the notes in brackets.
    private static func withinLimits(_ lines: [String], notes: [String]) -> String {
        var notes = notes
        var kept: [String] = []
        var bytes = 0
        for line in lines {
            bytes += line.utf8.count + 1
            if bytes > maxBytes {
                notes.append("50 KB limit reached")
                break
            }
            kept.append(line)
        }
        let text = kept.joined(separator: "\n")
        return notes.isEmpty ? text : text + "\n\n[" + notes.joined(separator: ". ") + "]"
    }
}
