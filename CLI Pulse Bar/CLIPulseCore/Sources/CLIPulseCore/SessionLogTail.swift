#if os(macOS)
import Foundation

/// Bounded reads of one plain session log, for the session digest (1.66).
///
/// The digest needs a few records near the end of a log: the session's title,
/// its last prompt, the last answer, where it stands. Logs grow to hundreds of
/// MB and single lines to several MB (a pasted screenshot, a large tool
/// result), so neither the whole file nor a whole line is ever read on trust:
///
/// * `backward` reads from the end in `chunkSize` blocks, newest line first,
///   until the caller has what it needs or `tailCap` bytes are read. Measured
///   on 2,009 real Claude Code logs (2026-12-08): every title that a log has
///   is in its last 2 MB, and 94% are in the last 256 KB.
/// * `forward` reads only what was appended since an offset, so a log that is
///   being written is followed without reading it again.
///
/// Both skip a line longer than `maxLineLength` without assembling it, and
/// neither delivers the last line of the file while it has no newline yet: it
/// is still being written. Files are opened for reading only.
enum SessionLogTail {
    static let chunkSize = 256 * 1024
    static let tailCap = 2 * 1024 * 1024
    static let maxLineLength = 512 * 1024

    /// What a read did: how many bytes it read, and whether it stopped
    /// because the visitor asked it to.
    struct BackwardResult: Equatable {
        var bytesRead: Int
        var stoppedByVisitor: Bool
        /// Whether the read reached the first byte of the file.
        var reachedStart: Bool
        /// The offset just after the file's last newline: where a read of
        /// what is appended later starts (`forward`). nil when no newline was
        /// read, or the file changed under the read.
        var completeEnd: UInt64? = nil
    }

    /// Complete lines from the end of the file towards its start, newest
    /// first, without their newline. `visit` returns true to stop.
    ///
    /// Not delivered: the bytes after the file's last newline (a line still
    /// being written), any line longer than `maxLine`, empty lines, and the
    /// line the cap cuts through (its start was not read).
    @discardableResult
    static func backward(
        url: URL,
        chunk: Int = chunkSize,
        cap: Int = tailCap,
        maxLine: Int = maxLineLength,
        _ visit: (Data) -> Bool
    ) throws -> BackwardResult {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        var position = size
        var bytesRead = 0
        // The bytes, from the start of the last block read up to the first
        // newline in it, plus whatever came before that newline in later
        // blocks: the newest line whose start has not been read yet.
        var head = Data()
        // Whether `head` is the file's unterminated last line, which is never
        // delivered.
        var headIsUnterminated = true
        // Whether the line in `head` grew past `maxLine`: its bytes are
        // dropped and the line is skipped when its start is found.
        var headIsOverlong = false
        var completeEnd: UInt64?

        while position > 0, bytesRead < cap {
            let count = Int(min(UInt64(min(chunk, cap - bytesRead)), position))
            position -= UInt64(count)
            try handle.seek(toOffset: position)
            let block = try handle.read(upToCount: count) ?? Data()
            // A short read means the file shrank or was replaced while it was
            // read: stitching it in would join unrelated bytes.
            guard block.count == count else {
                return BackwardResult(bytesRead: bytesRead, stoppedByVisitor: false, reachedStart: false)
            }
            bytesRead += block.count

            var buffer = block
            if !headIsOverlong { buffer.append(head) }
            let blockEnd = buffer.startIndex + block.count
            var lineEnd = buffer.endIndex
            var index = blockEnd
            while index > buffer.startIndex {
                index -= 1
                guard buffer[index] == 0x0A else { continue }
                let lineStart = index + 1
                if headIsUnterminated {
                    completeEnd = position + UInt64(lineStart - buffer.startIndex)
                }
                if headIsUnterminated || headIsOverlong {
                    // The first is the line still being written, the second
                    // the tail of a line too long to keep: neither counts.
                    headIsUnterminated = false
                    headIsOverlong = false
                } else if lineStart < lineEnd, lineEnd - lineStart <= maxLine {
                    if visit(Data(buffer[lineStart..<lineEnd])) {
                        return BackwardResult(bytesRead: bytesRead, stoppedByVisitor: true, reachedStart: false, completeEnd: completeEnd)
                    }
                }
                lineEnd = index
            }
            head = Data(buffer[buffer.startIndex..<lineEnd])
            if head.count > maxLine {
                head = Data()
                headIsOverlong = true
            }
        }

        let reachedStart = position == 0
        // At the start of the file, `head` is the first line, complete on both
        // sides unless it is also the unterminated last one.
        if reachedStart, !headIsUnterminated, !headIsOverlong, !head.isEmpty, head.count <= maxLine {
            if visit(head) {
                return BackwardResult(bytesRead: bytesRead, stoppedByVisitor: true, reachedStart: true, completeEnd: completeEnd)
            }
        }
        return BackwardResult(bytesRead: bytesRead, stoppedByVisitor: false, reachedStart: reachedStart, completeEnd: completeEnd)
    }

    /// Every line of `reader`'s content, oldest first, without its newline:
    /// for a compressed log, which can only be read front to back. The log is
    /// finished, so a last line without a newline counts. A line longer than
    /// `maxLine` is skipped. Stops when its task is cancelled: unlike the other
    /// two, nothing bounds how much it reads.
    static func all(
        _ reader: LogByteReader,
        chunk: Int = chunkSize,
        maxLine: Int = maxLineLength,
        _ visit: (Data) -> Void
    ) throws {
        var pending = Data()
        var skipping = false
        while true {
            try Task.checkCancellation()
            let block = try reader.read(upToCount: chunk)
            if block.isEmpty { break }
            var start = block.startIndex
            while let newline = block[start...].firstIndex(of: 0x0A) {
                if !skipping {
                    pending.append(block[start..<newline])
                    if !pending.isEmpty, pending.count <= maxLine { visit(pending) }
                }
                skipping = false
                pending = Data()
                start = newline + 1
            }
            if !skipping {
                pending.append(block[start...])
                if pending.count > maxLine {
                    pending = Data()
                    skipping = true
                }
            }
        }
        if !skipping, !pending.isEmpty { visit(pending) }
    }

    /// Complete lines appended after `offset`, oldest first, without their
    /// newline. Returns the offset to start from next time: just after the
    /// last newline read, so a line still being written is read whole later.
    /// A line longer than `maxLine` is skipped; when one is still unterminated
    /// at the end of the file, the next read starts at it again.
    ///
    /// Reads everything after `offset`: the caller bounds it, reading the
    /// tail with `backward` instead when much more was appended. A file now
    /// shorter than `offset` was truncated or replaced, which the caller finds
    /// by its size; this then reads nothing and returns the size.
    static func forward(
        url: URL,
        from offset: UInt64,
        chunk: Int = chunkSize,
        maxLine: Int = maxLineLength,
        _ visit: (Data) -> Void
    ) throws -> UInt64 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard offset < size else { return min(offset, size) }
        try handle.seek(toOffset: offset)

        var blockOffset = offset       // file offset of the block being read
        var next = offset              // just after the last newline handled
        var pending = Data()           // the line read so far, without its start's newline
        var skipping = false           // inside a line longer than `maxLine`
        while true {
            let block = try handle.read(upToCount: chunk) ?? Data()
            if block.isEmpty { break }
            var start = block.startIndex
            while let newline = block[start...].firstIndex(of: 0x0A) {
                if skipping {
                    skipping = false
                } else {
                    pending.append(block[start..<newline])
                    if !pending.isEmpty, pending.count <= maxLine { visit(pending) }
                }
                pending = Data()
                start = newline + 1
                next = blockOffset + UInt64(start - block.startIndex)
            }
            if !skipping {
                pending.append(block[start...])
                if pending.count > maxLine {
                    pending = Data()
                    skipping = true
                }
            }
            blockOffset += UInt64(block.count)
        }
        return next
    }
}
#endif
