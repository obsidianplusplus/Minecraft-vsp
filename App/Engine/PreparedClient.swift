import CryptoKit
import Foundation

/// Reproduces the pinned native-image build's prepared resource JAR. Its baked
/// classes share packages with the game's resources. The original download stays intact.
nonisolated enum PreparedClient {
    private struct Hashes {
        let source: String
        let prepared: String
    }

    private static let hashes = [
        "26.2": Hashes(source: "40896ee9f1e2bec3c934daac7e93d41e9e3d9c2f8ae0ca366d52ffbfd1afa290",
                       prepared: "a5a268e45d6a29d4669bee53d20848fa8aec4baceee130dec552e883267b26d2"),
        "26.3": Hashes(source: "4508d006323f24fa02876310c192d739af56516eb259000ac50f0909a68c9a2d",
                       prepared: "cd91fa1c9c1671a9da18f06537416b20a80f804bbe886801c3e4444420479d13")
    ]

    private enum Failure: LocalizedError {
        case source, format, output

        var errorDescription: String? {
            switch self {
            case .source: "下载的客户端与此版本的 Mojang 原件不一致，请重新下载。"
            case .format: "客户端归档格式与此游戏镜像不匹配。"
            case .output: "准备的游戏资源校验失败，请重新安装对应版本。"
            }
        }
    }

    static func materialize(source: Data, version: String, to destination: URL) throws {
        guard let pins = hashes[version], digest(source) == pins.source else { throw Failure.source }
        // The local copy is immutable for a pinned client. Verify its digest before reusing it.
        if let existing = try? Data(contentsOf: destination, options: .mappedIfSafe),
           digest(existing) == pins.prepared { return }
        let prepared = try source.withUnsafeBytes(project)
        guard digest(prepared) == pins.prepared else { throw Failure.output }
        try prepared.write(to: destination, options: .atomic)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// These two fixed ZIP32 archives use data descriptors and have no archive
    /// comment. Keep compressed contents verbatim and mirror Info-ZIP's header updates.
    private static func project(_ bytes: UnsafeRawBufferPointer) throws -> Data {
        func u16(_ offset: Int) -> Int { Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))) }
        func u32(_ offset: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }

        let eocd = bytes.count - 22
        guard eocd >= 0, u32(eocd) == 0x06054b50, u32(eocd + 4) == 0, u16(eocd + 20) == 0 else { throw Failure.format }
        let centralStart = u32(eocd + 16)
        guard centralStart + u32(eocd + 12) == eocd else { throw Failure.format }

        let raw = bytes.bindMemory(to: UInt8.self)
        var locals = Data(capacity: centralStart)
        var directory = Data(capacity: eocd - centralStart)
        var cursor = centralStart
        var kept = 0

        for _ in 0..<u16(eocd + 10) {
            guard cursor + 46 <= eocd, u32(cursor) == 0x02014b50 else { throw Failure.format }
            let nameEnd = cursor + 46 + u16(cursor + 28)
            let end = nameEnd + u16(cursor + 30) + u16(cursor + 32)
            guard end <= eocd else { throw Failure.format }
            let name = String(decoding: raw[(cursor + 46)..<nameEnd], as: UTF8.self)
            if name != "META-INF/MOJANGCS.SF" && name != "META-INF/MOJANGCS.RSA" {
                let local = u32(cursor + 42)
                guard local + 30 <= centralStart, u32(local) == 0x04034b50 else { throw Failure.format }
                let dataStart = local + 30 + u16(local + 26) + u16(local + 28)
                let dataEnd = dataStart + u32(cursor + 20)
                guard dataEnd <= centralStart else { throw Failure.format }

                let relativeOffset = locals.count
                let flags = UInt16(u16(cursor + 8) & ~0x0008)
                locals.append(contentsOf: raw[local..<(local + 6)])
                append(flags, to: &locals)
                locals.append(contentsOf: raw[(local + 8)..<(local + 14)])
                // CRC-32, compressed size and uncompressed size from the central record.
                locals.append(contentsOf: raw[(cursor + 16)..<(cursor + 28)])
                locals.append(contentsOf: raw[(local + 26)..<dataEnd])

                directory.append(contentsOf: raw[cursor..<(cursor + 8)])
                append(flags, to: &directory)
                directory.append(contentsOf: raw[(cursor + 10)..<(cursor + 42)])
                append(UInt32(relativeOffset), to: &directory)
                directory.append(contentsOf: raw[(cursor + 46)..<end])
                kept += 1
            }
            cursor = end
        }
        guard cursor == eocd, kept + 2 == u16(eocd + 10) else { throw Failure.format }
        let directoryOffset = UInt32(locals.count)
        locals.append(directory)
        locals.append(contentsOf: raw[eocd..<(eocd + 8)])
        append(UInt16(kept), to: &locals)
        append(UInt16(kept), to: &locals)
        append(UInt32(directory.count), to: &locals)
        append(directoryOffset, to: &locals)
        append(UInt16(0), to: &locals)
        return locals
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}
