import Foundation

public struct GGUFHeader: Hashable, Sendable {
    public let architecture: String
    public let name: String?
    public let layers: Int?
    public let width: Int?
    public let heads: Int?
    public let keyValueHeads: Int?
    public let headDimension: Int?
    public let contextLength: Int?
    public let mtpLayers: Int
    /// Whether Splash knows the types of its tensors. Nil when their table cannot be read.
    public let isReadable: Bool?
    let feedForward: Int?
    let experts: Int?
    let expertsUsed: Int?
    let expertWidth: Int?
    let sharedWidth: Int?
    /// The layers that keep a cache, of a model that goes several times through those in the middle.
    private let looped: Looped?
    private struct Looped: Hashable { let layers: Int, passes: ModelShape.Passes }

    public enum Failure: Error, Hashable, Sendable {
        case notGGUF
        case unsupportedVersion(UInt32)
        case truncated
        case invalid
    }

    public init(contentsOf file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        guard fileSize >= 4 else { throw Failure.notGGUF }

        let reader = BufferedReader(handle: handle, fileSize: fileSize)

        let magic = try reader.readBytes(count: 4)
        guard magic == [0x47, 0x47, 0x55, 0x46] else { throw Failure.notGGUF } // "GGUF"

        let version = try reader.readUInt32()
        guard version == 2 || version == 3 else {
            throw Failure.unsupportedVersion(version)
        }

        let tensorCount = try reader.readUInt64()
        guard tensorCount <= fileSize else { throw Failure.invalid }

        let keyValueCount = try reader.readUInt64()
        guard keyValueCount <= fileSize else { throw Failure.invalid }

        var state = MetadataState()

        for _ in 0..<keyValueCount {
            let keyLength = try reader.readUInt64()
            guard keyLength <= 65535, keyLength <= fileSize else { throw Failure.invalid }
            guard let keyByteCount = Int(exactly: keyLength) else { throw Failure.invalid }

            let keyBytes = try reader.readBytes(count: keyByteCount)
            guard let key = String(bytes: keyBytes, encoding: .utf8) else {
                throw Failure.invalid
            }

            let isFirst = state.seenKeys.insert(key).inserted
            try decodeValue(reader: reader, key: key, isFirst: isFirst, state: &state)
        }

        guard let architecture = state.architecture, !architecture.isEmpty else {
            throw Failure.invalid
        }

        func positive(_ value: Int?) -> Int? {
            guard let value, value > 0 else { return nil }
            return value
        }

        self.architecture = architecture
        self.name = state.name
        self.layers = positive(state.scalars["\(architecture).block_count"])
        self.width = positive(state.scalars["\(architecture).embedding_length"])
        self.heads = positive(state.scalars["\(architecture).attention.head_count"])

        let kvKey = "\(architecture).attention.head_count_kv"
        self.keyValueHeads = positive(state.scalars[kvKey] ?? state.arrayMaxima[kvKey])

        self.headDimension = positive(state.scalars["\(architecture).attention.key_length"])
        self.contextLength = positive(state.scalars["\(architecture).context_length"])

        let mtp = state.scalars["\(architecture).nextn_predict_layers"] ?? 0
        self.mtpLayers = mtp > 0 ? mtp : 0
        self.feedForward = positive(state.scalars["\(architecture).feed_forward_length"])
        self.experts = positive(state.scalars["\(architecture).expert_count"])
        self.expertsUsed = positive(state.scalars["\(architecture).expert_used_count"])
        self.expertWidth = positive(state.scalars["\(architecture).expert_feed_forward_length"])
        self.sharedWidth = positive(state.scalars["\(architecture).expert_shared_feed_forward_length"])
        // A letter for each layer, a star where it is one of attention.
        if let pattern = state.layerPattern, pattern.count == layers, let recipe = LlamaRecipe.of(architecture), let first = state.scalars["\(architecture).input_layer_count"],
           let middle = state.scalars["\(architecture).recurrent_layer_count"], first >= 0, middle >= 0, first <= pattern.count, middle <= pattern.count - first {
            let stars = pattern.map { $0 == "*" }, each = stars.dropFirst(first).prefix(middle).count(where: \.self)
            looped = Looped(layers: stars.count(where: \.self) + (recipe.usualLoops - 1) * each, passes: .init(layers: each, usual: recipe.usualLoops))
        } else { looped = nil }
        self.isReadable = try? Self.readsTensors(reader, count: tensorCount, isRotated: state.seenKeys.contains(EngineSupport.rotatedTableKey))
    }
}

extension GGUFHeader {
    /// The table of the tensors follows the metadata: a name, the dimensions, the type and the offset of each.
    private static func readsTensors(_ reader: BufferedReader, count: UInt64, isRotated: Bool) throws -> Bool {
        for _ in 0..<count {
            let length = try reader.readUInt64()
            guard length <= 65535 else { throw Failure.invalid }
            let name = try reader.readBytes(count: Int(length))
            let dimensions = try reader.readUInt32()
            guard dimensions <= 4 else { throw Failure.invalid }
            try reader.skip(UInt64(dimensions) * 8)
            let type = try reader.readUInt32()
            try reader.skip(8)
            if !EngineSupport.tensorTypes.contains(type) { return false }
            if isRotated, type != EngineSupport.rotatedTableType, name.elementsEqual("token_embd.weight".utf8) { return false }
        }
        return true
    }
}

// MARK: - Buffered reader

private final class BufferedReader {
    private let handle: FileHandle
    let fileSize: UInt64
    private let chunkSize = 1 << 20 // 1 MiB
    private var chunk: [UInt8] = []
    private var chunkStart: UInt64 = 0
    private var position: UInt64 = 0

    init(handle: FileHandle, fileSize: UInt64) {
        self.handle = handle
        self.fileSize = fileSize
    }

    var remaining: UInt64 {
        fileSize >= position ? fileSize - position : 0
    }

    private var chunkEnd: UInt64 {
        let (end, overflow) = chunkStart.addingReportingOverflow(UInt64(chunk.count))
        return overflow ? UInt64.max : end
    }

    private func ensureBuffered() throws {
        if position >= chunkStart && position < chunkEnd { return }
        guard position < fileSize else { throw GGUFHeader.Failure.truncated }

        try handle.seek(toOffset: position)
        let toRead = Int(min(UInt64(chunkSize), fileSize - position))
        let data = try handle.read(upToCount: toRead) ?? Data()
        guard !data.isEmpty else { throw GGUFHeader.Failure.truncated }

        chunk = [UInt8](data)
        chunkStart = position
    }

    func readByte() throws -> UInt8 {
        try ensureBuffered()
        let index = Int(position - chunkStart)
        let byte = chunk[index]
        position += 1
        return byte
    }

    func readBytes(count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        guard UInt64(count) <= remaining else { throw GGUFHeader.Failure.truncated }

        var result: [UInt8] = []
        result.reserveCapacity(count)
        var left = count

        while left > 0 {
            try ensureBuffered()
            let start = Int(position - chunkStart)
            let available = min(left, chunk.count - start)
            result.append(contentsOf: chunk[start..<(start + available)])
            position += UInt64(available)
            left -= available
        }
        return result
    }

    // Advances without reading; uses seek when leaving the buffered chunk.
    func skip(_ count: UInt64) throws {
        guard count > 0 else { return }
        let (newPosition, overflow) = position.addingReportingOverflow(count)
        guard !overflow, newPosition <= fileSize else { throw GGUFHeader.Failure.truncated }
        position = newPosition

        if position < chunkStart || position >= chunkEnd {
            chunk = []
            chunkStart = position
            try handle.seek(toOffset: position)
        }
    }

    /// From the chunk at once; byte by byte only across two chunks.
    private func readInteger<T: FixedWidthInteger & UnsignedInteger>(_ type: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        try ensureBuffered()
        let start = Int(position - chunkStart)
        if chunk.count - start >= size {
            position += UInt64(size)
            return T(littleEndian: chunk.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: start, as: T.self) })
        }
        var value: T = 0
        for index in 0..<size { value |= T(try readByte()) << T(index * 8) }
        return value
    }

    func readUInt16() throws -> UInt16 { try readInteger(UInt16.self) }
    func readUInt32() throws -> UInt32 { try readInteger(UInt32.self) }
    func readUInt64() throws -> UInt64 { try readInteger(UInt64.self) }
}

// MARK: - Metadata decoding

private struct MetadataState {
    var scalars: [String: Int] = [:]
    var arrayMaxima: [String: Int] = [:]
    var architecture: String?
    var name: String?
    var layerPattern: String?
    var seenKeys: Set<String> = []
}

private func isIntegerType(_ type: UInt32) -> Bool {
    switch type {
    case 0, 1, 2, 3, 4, 5, 10, 11: return true
    default: return false
    }
}

private func readInteger(reader: BufferedReader, type: UInt32) throws -> Int? {
    switch type {
    case 0:
        return Int(try reader.readByte())
    case 1:
        let raw = try reader.readByte()
        return Int(Int8(bitPattern: raw))
    case 2:
        let raw = try reader.readUInt16()
        return Int(raw)
    case 3:
        let raw = try reader.readUInt16()
        return Int(Int16(bitPattern: raw))
    case 4:
        let raw = try reader.readUInt32()
        return Int(exactly: raw)
    case 5:
        let raw = try reader.readUInt32()
        return Int(exactly: Int32(bitPattern: raw))
    case 10:
        let raw = try reader.readUInt64()
        return Int(exactly: raw)
    case 11:
        let raw = try reader.readUInt64()
        return Int(exactly: Int64(bitPattern: raw))
    default:
        throw GGUFHeader.Failure.invalid
    }
}

private func decodeValue(
    reader: BufferedReader,
    key: String,
    isFirst: Bool,
    state: inout MetadataState
) throws {
    let type = try reader.readUInt32()

    switch type {
    case 0, 1, 2, 3, 4, 5, 10, 11:
        let value = try readInteger(reader: reader, type: type)
        if isFirst, let value {
            state.scalars[key] = value
        }
    case 6:
        _ = try reader.readUInt32() // float32
    case 7:
        _ = try reader.readByte() // bool
    case 8:
        try decodeString(reader: reader, key: key, isFirst: isFirst, state: &state)
    case 9:
        try decodeArray(reader: reader, key: key, isFirst: isFirst, state: &state)
    case 12:
        _ = try reader.readUInt64() // float64
    default:
        throw GGUFHeader.Failure.invalid
    }
}

private func decodeString(
    reader: BufferedReader,
    key: String,
    isFirst: Bool,
    state: inout MetadataState
) throws {
    let length = try reader.readUInt64()
    guard length <= reader.fileSize else { throw GGUFHeader.Failure.invalid }

    let wanted = isFirst && (key == "general.architecture" || key == "general.name" || key.hasSuffix(".layer_pattern"))

    if wanted {
        // A damaged file must not ask for gigabytes of memory.
        guard length <= 65535 else { throw GGUFHeader.Failure.invalid }
        guard let count = Int(exactly: length) else { throw GGUFHeader.Failure.invalid }
        let bytes = try reader.readBytes(count: count) // also rejects truncation before allocating
        guard let string = String(bytes: bytes, encoding: .utf8) else {
            throw GGUFHeader.Failure.invalid
        }

        if key == "general.architecture" {
            state.architecture = string
        } else if key.hasSuffix(".layer_pattern") {
            state.layerPattern = string
        } else {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            state.name = trimmed.isEmpty ? nil : trimmed
        }
    } else {
        try reader.skip(length)
    }
}

private func decodeArray(
    reader: BufferedReader,
    key: String,
    isFirst: Bool,
    state: inout MetadataState
) throws {
    let elementType = try reader.readUInt32()
    let count = try reader.readUInt64()

    guard elementType != 9 else { throw GGUFHeader.Failure.invalid } // arrays of arrays
    guard count <= reader.fileSize else { throw GGUFHeader.Failure.invalid }

    if elementType == 8 {
        // Array of strings: skip each string without allocating.
        let (minimumBytes, overflow) = count.multipliedReportingOverflow(by: 8)
        guard !overflow else { throw GGUFHeader.Failure.invalid }
        guard minimumBytes <= reader.remaining else { throw GGUFHeader.Failure.truncated }

        for _ in 0..<count {
            let length = try reader.readUInt64()
            guard length <= reader.fileSize else { throw GGUFHeader.Failure.invalid }
            try reader.skip(length)
        }
        return
    }

    let elementSize: UInt64
    switch elementType {
    case 0, 1, 7: elementSize = 1
    case 2, 3: elementSize = 2
    case 4, 5, 6: elementSize = 4
    case 10, 11, 12: elementSize = 8
    default: throw GGUFHeader.Failure.invalid // unknown type
    }

    let (totalBytes, overflow) = count.multipliedReportingOverflow(by: elementSize)
    guard !overflow else { throw GGUFHeader.Failure.invalid }
    guard totalBytes <= reader.remaining else { throw GGUFHeader.Failure.truncated }

    if isFirst, key.hasSuffix(".attention.head_count_kv"), isIntegerType(elementType) {
        var maximum: Int?
        for _ in 0..<count {
            if let value = try readInteger(reader: reader, type: elementType) {
                if let current = maximum {
                    maximum = max(current, value)
                } else {
                    maximum = value
                }
            }
        }
        if let maximum {
            state.arrayMaxima[key] = maximum
        }
    } else {
        // Large fixed-size arrays are skipped without reading their contents.
        try reader.skip(totalBytes)
    }
}

extension GGUFHeader {
    /// Nil when the file does not state what the memory estimate needs.
    public var shape: ModelShape? {
        guard let layers, let heads = keyValueHeads ?? heads else { return nil }
        guard let dimension = headDimension ?? width.flatMap({ width in self.heads.map { width / $0 } }), dimension > 0 else { return nil }
        let own = max(layers - mtpLayers, 1)
        // Qwen3.5 to 3.8 keep a cache for one layer in four; the file does not say so.
        let attention = architecture.hasPrefix("qwen35") ? max(own / 4, 1) : looped.map { max($0.layers, 1) } ?? own
        var shape = ModelShape(attentionLayers: attention, keyValueHeads: heads, headDimension: dimension, maximumContext: contextLength, width: width,
                          activeParameters: ModelShape.active(layers: own, width: width, heads: self.heads, keyValueHeads: heads, headDimension: dimension, feedForward: feedForward,
                                                              experts: experts, expertsUsed: expertsUsed, expertWidth: expertWidth, sharedWidth: sharedWidth))
        shape.passes = looped?.passes
        return shape
    }
}
