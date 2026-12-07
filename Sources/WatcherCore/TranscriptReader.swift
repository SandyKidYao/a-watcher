import Foundation
import CZstd

/// One entry point for transcript bytes. Plain JSONL keeps line offsets;
/// Zstandard logs advance only across complete, verified frames.
public enum TranscriptReader {
    public static func isCompressed(_ url: URL) -> Bool { url.pathExtension == "zstd" }
    public static func read(_ url: URL, cursor: ReadCursor, byteBudget: Int = 8 * 1024 * 1024,
                            lineLimit: Int = 2 * 1024 * 1024,
                            consume: (Data, UInt64) throws -> Void) throws -> ReadResult {
        isCompressed(url)
            ? try ZstdLineReader.read(url, cursor: cursor, byteBudget: byteBudget, lineLimit: lineLimit, consume: consume)
            : try LineReader.read(url, cursor: cursor, byteBudget: byteBudget, lineLimit: lineLimit, consume: consume)
    }
    /// A resume point covering roughly the last `keep` bytes. Plain logs drop
    /// the first partial line; compressed logs start at a frame boundary.
    static func tailCursor(_ url: URL, size: UInt64, keep: UInt64) -> ReadCursor? {
        guard size > keep else { return ReadCursor() }
        guard isCompressed(url) else { return ReadCursor(offset: size - keep, dropping: true) }
        return ZstdLineReader.boundary(url, atOrAfter: size - keep).map { ReadCursor(offset: $0) }
    }
}

/// Reads concatenated Zstandard frames such as DeepSeek Harness session logs.
/// A torn final frame waits for its writer; a damaged frame is skipped and
/// counted. `dropping` marks a structurally unreadable remainder.
enum ZstdLineReader {
    static let compressedFrameLimit = 32 * 1024 * 1024
    static let decodedFrameLimit = 64 * 1024 * 1024
    private static let windowLogMax: Int32 = 26
    private static let frameScanLimit = 1_000_000

    enum Span: Equatable { case frame(end: UInt64), skippable(end: UInt64), torn, corrupt }

    static func read(_ url: URL, cursor: ReadCursor, byteBudget: Int, lineLimit: Int,
                     consume: (Data, UInt64) throws -> Void) throws -> ReadResult {
        var result = ReadResult(cursor: cursor)
        guard !cursor.dropping else { return result }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        var offset = cursor.offset
        guard let context = ZSTD_createDCtx() else { return result }
        defer { ZSTD_freeDCtx(context) }
        while result.bytesRead < byteBudget, offset < size {
            switch try span(file, at: offset, size: size) {
            case .torn: return result
            case .corrupt:
                // DeepSeek Harness itself refuses a log with a damaged frame
                // structure, so nothing valid follows. The dropping cursor is
                // counted once as skipped by the index.
                result.cursor = ReadCursor(offset: size, dropping: true)
                return result
            case .skippable(let end):
                result.bytesRead += Int(end - offset); offset = end
                result.cursor = ReadCursor(offset: offset)
            case .frame(let end):
                let length = Int(end - offset)
                if length > compressedFrameLimit { result.skipped += 1 }
                else {
                    try file.seek(toOffset: offset)
                    let bytes = try file.read(upToCount: length) ?? Data()
                    guard bytes.count == length else { return result }
                    let frameStart = offset
                    switch autoreleasepool(invoking: { decode(bytes, context: context, lineLimit: lineLimit) }) {
                    case .failure: result.skipped += 1
                    case .success(let decoded):
                        result.skipped += decoded.skipped
                        for line in decoded.lines { try consume(line, frameStart) }
                    }
                }
                result.bytesRead += length; offset = end
                result.cursor = ReadCursor(offset: offset)
            }
        }
        return result
    }

    private struct Decoded { var lines: [Data] = []; var skipped = 0 }
    private struct DecodeFailure: Error {}

    /// Lines are released only once the frame decodes completely and its
    /// checksum verifies, so a retried frame never yields a line twice.
    private static func decode(_ frame: Data, context: OpaquePointer, lineLimit: Int) -> Result<Decoded, DecodeFailure> {
        ZSTD_DCtx_reset(context, ZSTD_reset_session_and_parameters)
        guard ZSTD_isError(ZSTD_DCtx_setParameter(context, ZSTD_d_windowLogMax, windowLogMax)) == 0 else { return .failure(DecodeFailure()) }
        var decoded = Decoded(), pending = Data(), dropping = false, total = 0
        var output = [UInt8](repeating: 0, count: 128 * 1024)
        let finished: Bool = frame.withUnsafeBytes { raw in
            var input = ZSTD_inBuffer(src: raw.baseAddress, size: raw.count, pos: 0)
            while true {
                let (status, produced) = output.withUnsafeMutableBytes { out -> (Int, Int) in
                    var buffer = ZSTD_outBuffer(dst: out.baseAddress, size: out.count, pos: 0)
                    let code = ZSTD_decompressStream(context, &buffer, &input)
                    return (ZSTD_isError(code) != 0 ? -1 : Int(code), buffer.pos)
                }
                if status < 0 { return false }
                total += produced
                if total > decodedFrameLimit { return false }
                var begin = 0
                while let newline = output[begin..<produced].firstIndex(of: 10) {
                    if !dropping, pending.count + newline - begin <= lineLimit {
                        pending.append(contentsOf: output[begin..<newline])
                        if !pending.isEmpty { decoded.lines.append(pending) }
                    } else { decoded.skipped += 1 }
                    pending = Data(); dropping = false; begin = newline + 1
                }
                if !dropping {
                    if pending.count + produced - begin > lineLimit { dropping = true; pending = Data() }
                    else { pending.append(contentsOf: output[begin..<produced]) }
                }
                if status == 0 { return input.pos == input.size }
                if input.pos == input.size && produced < output.count { return false }
            }
        }
        guard finished else { return .failure(DecodeFailure()) }
        // The writer terminates every record; an unterminated tail is damage.
        if dropping || !pending.isEmpty { decoded.skipped += 1 }
        return .success(decoded)
    }

    /// Locate a frame's end from its header and block headers without decoding.
    static func span(_ file: FileHandle, at start: UInt64, size: UInt64) throws -> Span {
        func bytes(_ offset: UInt64, _ count: Int) throws -> [UInt8]? {
            guard offset + UInt64(count) <= size else { return nil }
            try file.seek(toOffset: offset)
            let data = try file.read(upToCount: count) ?? Data()
            return data.count == count ? [UInt8](data) : nil
        }
        func little(_ b: [UInt8]) -> UInt64 { b.enumerated().reduce(0) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) } }
        guard let magicBytes = try bytes(start, 4) else { return .torn }
        let magic = UInt32(little(magicBytes))
        if magic & 0xFFFF_FFF0 == 0x184D_2A50 {
            guard let length = try bytes(start + 4, 4) else { return .torn }
            let end = start + 8 + little(length)
            return end <= size ? .skippable(end: end) : .torn
        }
        guard magic == 0xFD2F_B528 else { return .corrupt }
        guard let descriptor = try bytes(start + 4, 1)?.first else { return .torn }
        guard descriptor & 0x08 == 0 else { return .corrupt }
        let single = descriptor & 0x20 != 0
        let dictionary = [0, 1, 2, 4][Int(descriptor & 0x03)]
        let content = [single ? 1 : 0, 2, 4, 8][Int(descriptor >> 6)]
        var offset = start + 5 + UInt64((single ? 0 : 1) + dictionary + content)
        while true {
            guard let header = try bytes(offset, 3) else { return .torn }
            let value = little(header)
            let last = value & 1 == 1, type = (value >> 1) & 3, length = value >> 3
            guard type != 3, length <= 128 * 1024 else { return .corrupt }
            offset += 3 + (type == 1 ? 1 : length)
            guard offset <= size else { return .torn }
            if last { break }
        }
        if descriptor & 0x04 != 0 { offset += 4 }
        return offset <= size ? .frame(end: offset) : .torn
    }

    /// The first frame boundary at or after `target`, found by walking headers.
    static func boundary(_ url: URL, atOrAfter target: UInt64) -> UInt64? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        var offset: UInt64 = 0
        for _ in 0..<frameScanLimit {
            if offset >= target || offset >= size { return offset }
            switch try? span(file, at: offset, size: size) {
            case .frame(let end), .skippable(let end): offset = end
            case .torn: return offset
            case .corrupt, nil: return nil
            }
        }
        return nil
    }
}
