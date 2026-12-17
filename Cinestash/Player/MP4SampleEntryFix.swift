import Foundation

/// Apple's player only shows HEVC and Dolby Vision MP4/MOV video whose sample entry is
/// labelled `hvc1` or `dvh1`. Many files use `hev1` or `dvhe` for the same video, and then
/// Apple's player plays the sound with a QuickTime placeholder instead of the picture.
/// This finds those labels so they can be swapped as the file streams. The swap keeps
/// every size and offset the same.
enum MP4SampleEntryFix {
    struct Patch: Sendable {
        let offset: Int64
        let bytes: [UInt8]
    }

    private static let renames: [String: String] = ["hev1": "hvc1", "dvhe": "dvh1"]
    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]

    /// The byte patches the file needs; empty when it's already fine.
    static func patches(in source: RemuxByteSource) async throws -> [Patch] {
        guard let (moovStart, moovSize) = try await findMoov(source) else { return [] }
        guard moovSize > 8, moovSize <= 64 << 20 else { return [] }
        let moov = try await source.read(moovStart ..< moovStart + moovSize)
        var found: [Patch] = []
        walk([UInt8](moov), from: 8, to: moov.count, base: moovStart, into: &found)
        return found
    }

    /// Applies `patches` to `data`, which holds the file's bytes from `offset` on.
    static func apply(_ patches: [Patch], to data: Data, at offset: Int64) -> Data {
        let end = offset + Int64(data.count)
        guard patches.contains(where: { $0.offset < end && $0.offset + Int64($0.bytes.count) > offset }) else {
            return data
        }
        var out = data
        for patch in patches {
            for (i, byte) in patch.bytes.enumerated() {
                let position = patch.offset + Int64(i)
                guard position >= offset, position < end else { continue }
                out[out.startIndex + Int(position - offset)] = byte
            }
        }
        return out
    }

    /// Changes the labels in a file saved on the device.
    static func fixFile(at url: URL) async {
        guard let source = try? FileByteSource(url: url),
              let patches = try? await patches(in: source), !patches.isEmpty,
              let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        for patch in patches {
            try? handle.seek(toOffset: UInt64(patch.offset))
            try? handle.write(contentsOf: Data(patch.bytes))
        }
    }

    // MARK: - Box walking

    private static func findMoov(_ source: RemuxByteSource) async throws -> (Int64, Int64)? {
        var offset: Int64 = 0
        for _ in 0 ..< 64 {
            guard offset + 8 <= source.size else { return nil }
            let head = [UInt8](try await source.read(offset ..< min(offset + 16, source.size)))
            guard head.count >= 8 else { return nil }
            var size = Int64(be32(head, 0))
            let type = fourCC(head, 4)
            if size == 1 {
                guard head.count >= 16 else { return nil }
                size = Int64(bitPattern: be64(head, 8))
            } else if size == 0 {
                size = source.size - offset
            }
            guard size >= 8 else { return nil }
            if type == "moov" { return (offset, min(size, source.size - offset)) }
            offset += size
        }
        return nil
    }

    private static func walk(_ bytes: [UInt8], from start: Int, to end: Int, base: Int64, into found: inout [Patch]) {
        var offset = start
        while offset + 8 <= end {
            var size = Int(be32(bytes, offset))
            var header = 8
            if size == 1, offset + 16 <= end {
                size = Int(clamping: be64(bytes, offset + 8))
                header = 16
            } else if size == 0 {
                size = end - offset
            }
            guard size >= header, offset + size <= end else { return }
            let type = fourCC(bytes, offset + 4)
            if containers.contains(type) {
                walk(bytes, from: offset + header, to: offset + size, base: base, into: &found)
            } else if type == "stsd" {
                sampleEntries(bytes, from: offset + header + 8, to: offset + size, base: base, into: &found)
            }
            offset += size
        }
    }

    private static func sampleEntries(_ bytes: [UInt8], from start: Int, to end: Int, base: Int64, into found: inout [Patch]) {
        var offset = start
        while offset + 8 <= end {
            let size = Int(be32(bytes, offset))
            guard size >= 8, offset + size <= end else { return }
            let type = fourCC(bytes, offset + 4)
            if let rename = renames[type], hasParameterSets(bytes, from: offset + 86, to: offset + size) {
                found.append(Patch(offset: base + Int64(offset + 4), bytes: Array(rename.utf8)))
            }
            offset += size
        }
    }

    /// Renaming is only safe when the `hvcC` box itself holds the VPS/SPS/PPS.
    private static func hasParameterSets(_ bytes: [UInt8], from start: Int, to end: Int) -> Bool {
        var offset = start
        while offset + 8 <= end {
            let size = Int(be32(bytes, offset))
            guard size >= 8, offset + size <= end else { return false }
            if fourCC(bytes, offset + 4) == "hvcC" {
                // numOfArrays is the 23rd byte of the record.
                return size > 8 + 22 && bytes[offset + 8 + 22] > 0
            }
            offset += size
        }
        return false
    }

    private static func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    private static func be64(_ b: [UInt8], _ i: Int) -> UInt64 {
        UInt64(be32(b, i)) << 32 | UInt64(be32(b, i + 4))
    }

    private static func fourCC(_ b: [UInt8], _ i: Int) -> String {
        String(decoding: b[i ..< i + 4], as: UTF8.self)
    }
}
