// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// A streaming FLAC encoder (spec §21.3, §38): buffers interchannel PCM into
/// fixed-size blocks, encodes each frame — CONSTANT / VERBATIM / FIXED 0–4 /
/// LPC 1–32 with Rice-coded residuals, and the full §34 linear-prediction
/// pipeline — optionally evaluates stereo decorrelation, and writes the
/// metadata region — STREAMINFO, VORBIS_COMMENT, PICTUREs, SEEKTABLE,
/// PADDING — with the seek-table and STREAMINFO fields backfilled at
/// `finish`.
///
/// Two write strategies (§38.1): with a `SeekableByteSink` the header
/// placeholders are written first and frames stream out as they are encoded
/// (strategy A, bounded memory); with a plain `ByteSink` the encoded frames
/// are buffered and written, metadata first, at `finish` (strategy B). The
/// strategy is fixed by the first sink used; mixing sink kinds throws.
///
/// Deterministic: the same input and options produce byte-identical output
/// (spec NFR-3). Not `Sendable`: create one per stream and use it from a
/// single task.
public struct FLACStreamEncoder {
    private let format: FLACStreamFormat
    private let options: FLACEncodeOptions
    private let resolved: ResolvedEncodeOptions

    // Block assembly.
    private var pending: [[Int32]] = []
    private var pendingCount = 0

    // Stream statistics.
    private var totalSamples: Int64 = 0
    private var minFrameSize = Int.max
    private var maxFrameSize = 0
    private var frameNumber: UInt64 = 0
    private var md5 = MD5()
    private var isFinished = false

    // Seek-table bookkeeping (§38.3).
    private var seekPlan: SeekTablePlan
    private var seekPoints: [SeekPoint] = []
    private var nextSeekSample: Int64 = 0
    private var explicitTargetIndex = 0
    private var denseFrameStarts: [(firstSample: Int64, byteOffset: Int64, blockSize: Int)] = []

    // Write strategy.
    private var started = false
    private var streaming = false // strategy A (seekable sink)
    private var streamInfoBodyOffset: Int64 = 0
    private var seekTableBodyOffset: Int64 = 0
    private var firstFrameOffset: Int64 = 0
    private var bufferedFrames: [[UInt8]] = []

    /// Creates an encoder for `format`, validating the options: block size in
    /// 16...65535, the subset block-size cap for rates ≤ 48 kHz, and (when
    /// subset mode is forced) the requirement that depth and rate have
    /// frame-header codes (spec §18, Appendix H).
    public init(format: FLACStreamFormat, options: FLACEncodeOptions) throws {
        try Self.validate(format: format, options: options)
        self.format = format
        self.options = options
        self.resolved = Self.resolve(format: format, options: options)
        self.seekPlan = options.seekTable ?? .none
        self.pending = [[Int32]](repeating: [], count: format.channelCount)
    }

    // MARK: - Public API

    /// Pushes a block of interchannel PCM (strategy B). Full blocks are
    /// encoded into in-memory frames; metadata and all frames are written at
    /// `finish`.
    public mutating func encode(_ block: PCMBlock, to sink: inout some ByteSink) throws {
        guard !isFinished else {
            throw FLACError.unsupported("encode after finish")
        }
        if started, streaming {
            throw FLACError.unsupported("encoder already streaming to a seekable sink")
        }
        streaming = false
        started = true
        try appendPCM(block)
        while pendingCount >= resolved.blockSize {
            let samples = takeBlock(resolved.blockSize)
            let relOffset = Int64(bufferedFrames.reduce(0) { $0 + $1.count })
            try deliverFrame(
                samples: samples, blockSize: resolved.blockSize, relOffset: relOffset,
                to: &sink, buffered: true
            )
        }
    }

    /// Pushes a block of interchannel PCM (strategy A): the metadata header is
    /// written on the first call and each full block is streamed to the
    /// seekable sink immediately.
    public mutating func encode(_ block: PCMBlock, to sink: inout some SeekableByteSink) throws {
        guard !isFinished else {
            throw FLACError.unsupported("encode after finish")
        }
        if started, !streaming {
            throw FLACError.unsupported("encoder already buffering to a non-seekable sink")
        }
        streaming = true
        if !started {
            try writeStreamingHeader(into: &sink)
        }
        try appendPCM(block)
        while pendingCount >= resolved.blockSize {
            let samples = takeBlock(resolved.blockSize)
            try deliverFrame(
                samples: samples, blockSize: resolved.blockSize,
                relOffset: sink.byteOffset - firstFrameOffset,
                to: &sink, buffered: false
            )
        }
    }

    /// Flushes the final (possibly short) block and writes metadata plus all
    /// buffered frames (strategy B).
    public mutating func finish(to sink: inout some ByteSink) throws {
        guard !isFinished else { return }
        if started, streaming {
            throw FLACError.unsupported("encoder is streaming; finish needs a seekable sink")
        }
        streaming = false
        try flushShortBlock(
            relOffset: Int64(bufferedFrames.reduce(0) { $0 + $1.count }),
            into: &sink, buffered: true
        )
        try writeBufferedRegion(into: &sink)
        isFinished = true
    }

    /// Flushes the final (possibly short) block and backfills STREAMINFO and
    /// the seek table in place (strategy A).
    public mutating func finish(to sink: inout some SeekableByteSink) throws {
        guard !isFinished else { return }
        if started, !streaming {
            throw FLACError.unsupported("encoder is buffering; finish needs the same sink kind")
        }
        streaming = true
        if !started {
            try writeStreamingHeader(into: &sink)
        }
        try flushShortBlock(relOffset: sink.byteOffset - firstFrameOffset, into: &sink, buffered: false)
        try backfill(into: &sink)
        isFinished = true
    }

    /// Convenience: encodes an entire in-memory signal in one call (spec
    /// §21.3). Uses the buffered strategy so the seek table is sized exactly
    /// and any `ByteSink` (seekable or not) is accepted.
    public static func encode(
        _ pcm: PCMBlock,
        options: FLACEncodeOptions,
        to sink: inout some ByteSink
    ) throws {
        var encoder = try FLACStreamEncoder(format: pcm.format, options: options)
        try encoder.encode(pcm, to: &sink)
        try encoder.finish(to: &sink)
    }

    // MARK: - Shared flush paths

    private mutating func appendPCM(_ block: PCMBlock) throws {
        guard block.channels.count == format.channelCount else {
            throw FLACError.inputOutOfRange(
                "block channel count \(block.channels.count) != \(format.channelCount)"
            )
        }
        for c in 0..<format.channelCount {
            pending[c].append(contentsOf: block.channels[c])
        }
        pendingCount += block.channels[0].count
    }

    private mutating func takeBlock(_ size: Int) -> [[Int32]] {
        var out = [[Int32]](repeating: [], count: format.channelCount)
        for c in 0..<format.channelCount {
            out[c] = Array(pending[c][0..<size])
            pending[c].removeFirst(size)
        }
        pendingCount -= size
        return out
    }

    private mutating func flushShortBlock(
        relOffset: Int64, into sink: inout some ByteSink, buffered: Bool
    ) throws {
        guard pendingCount > 0 else { return }
        let samples = takeBlock(pendingCount)
        try deliverFrame(
            samples: samples, blockSize: samples[0].count,
            relOffset: relOffset, to: &sink, buffered: buffered
        )
    }

    /// Encodes one frame, records its seek point, updates statistics and the
    /// running MD5, and delivers the bytes (to the sink, or into the in-memory
    /// buffer for strategy B).
    private mutating func deliverFrame(
        samples: [[Int32]],
        blockSize: Int,
        relOffset: Int64,
        to sink: inout some ByteSink,
        buffered: Bool
    ) throws {
        let bytes = try encodeFrame(channels: samples, blockSize: blockSize)
        let frameSize = bytes.count
        if frameSize < minFrameSize { minFrameSize = frameSize }
        if frameSize > maxFrameSize { maxFrameSize = frameSize }

        recordSeekPoints(firstSample: totalSamples, relOffset: relOffset, blockSize: blockSize)

        if buffered {
            bufferedFrames.append(bytes)
        } else {
            try Self.writeBytes(bytes, to: &sink)
        }
        if resolved.computeMD5 {
            md5AppendPlanar(samples, bitDepth: format.bitDepth, into: &md5)
        }
        totalSamples += Int64(blockSize)
        frameNumber += 1
    }

    /// Encodes one frame: the stereo-decorrelation decision (§36.2), the
    /// frame header (§31.2), the subframes, and the footer CRC-16. Each
    /// channel's subframe is costed exactly once (the LPC pipeline is the
    /// hot path); the winning blocks are written directly.
    private func encodeFrame(channels: [[Int32]], blockSize: Int) throws -> [UInt8] {
        let assignment: ChannelAssignment
        var blocks: [SubframeEncoder.Block]
        if format.channelCount == 2, resolved.evaluateStereoDecorrelation,
           format.bitDepth <= 30 {
            (assignment, blocks) = try bestStereoBlocks(channels: channels, blockSize: blockSize)
        } else {
            assignment = .independent(channelCount: format.channelCount)
            blocks = []
            blocks.reserveCapacity(format.channelCount)
            for channel in channels {
                blocks.append(try SubframeEncoder.costBlock(
                    samples: channel, bitDepth: format.bitDepth,
                    blockSize: blockSize, options: resolved
                ))
            }
        }

        var w = BitWriter()
        try FrameEncoder.writeHeader(
            blockSize: blockSize,
            sampleRate: format.sampleRate,
            channelAssignment: assignment,
            bitDepth: format.bitDepth,
            frameNumber: frameNumber,
            into: &w
        )
        for block in blocks {
            SubframeEncoder.write(block, into: &w)
        }
        w.alignToByte()
        var crc = CRC16()
        crc.update(w.bytes)
        w.writeBits(UInt64(crc.value), 16)
        return w.bytes
    }

    /// The stereo pairing with the smallest sum of the two subframe costs
    /// (spec §36.2): independent, left-side, side-right, or mid-side. The
    /// four channels are costed once each and reused across the pairings, and
    /// the winning pair's blocks are returned ready to write.
    private func bestStereoBlocks(
        channels: [[Int32]], blockSize: Int
    ) throws -> (ChannelAssignment, [SubframeEncoder.Block]) {
        let depth = format.bitDepth
        func cost(_ samples: [Int32], _ d: Int) throws -> SubframeEncoder.Block {
            try SubframeEncoder.costBlock(
                samples: samples, bitDepth: d, blockSize: blockSize,
                options: resolved
            )
        }
        let lc = try cost(channels[0], depth)
        let rc = try cost(channels[1], depth)
        let mc = try cost(mid(channels), depth)
        let sc = try cost(side(channels), depth + 1)

        var best = (lc.totalBits + rc.totalBits, ChannelAssignment.independent(channelCount: 2), [lc, rc])
        let leftSide = lc.totalBits + sc.totalBits
        if leftSide < best.0 { best = (leftSide, .leftSide, [lc, sc]) }
        let sideRight = sc.totalBits + rc.totalBits
        if sideRight < best.0 { best = (sideRight, .sideRight, [sc, rc]) }
        let midSide = mc.totalBits + sc.totalBits
        if midSide < best.0 { best = (midSide, .midSide, [mc, sc]) }
        return (best.1, best.2)
    }

    private func mid(_ channels: [[Int32]]) -> [Int32] {
        let l = channels[0], r = channels[1]
        return l.indices.map { Int32((Int64(l[$0]) + Int64(r[$0])) >> 1) }
    }

    private func side(_ channels: [[Int32]]) -> [Int32] {
        let l = channels[0], r = channels[1]
        return l.indices.map { Int32(Int64(l[$0]) - Int64(r[$0])) }
    }

    // MARK: - Seek points (spec §38.3)

    private mutating func recordSeekPoints(
        firstSample: Int64, relOffset: Int64, blockSize: Int
    ) {
        switch seekPlan {
        case .none:
            break
        case .everySeconds(let seconds):
            let spacing = max(1, Int((seconds * Double(format.sampleRate)).rounded()))
            recordAtSpacing(spacing, firstSample: firstSample, relOffset: relOffset, blockSize: blockSize)
        case .everyNSamples(let n):
            recordAtSpacing(max(1, n), firstSample: firstSample, relOffset: relOffset, blockSize: blockSize)
        case .explicit(let targets):
            while explicitTargetIndex < targets.count,
                  targets[explicitTargetIndex] < firstSample + Int64(blockSize) {
                appendSeekPoint(firstSample: firstSample, relOffset: relOffset, blockSize: blockSize)
                explicitTargetIndex += 1
            }
        case .pointCount:
            // Dense per-frame record; the evenly spaced points are selected
            // at finish once the total is known.
            denseFrameStarts.append((firstSample, relOffset, blockSize))
        }
    }

    private mutating func recordAtSpacing(
        _ spacing: Int, firstSample: Int64, relOffset: Int64, blockSize: Int
    ) {
        while nextSeekSample < firstSample + Int64(blockSize) {
            appendSeekPoint(firstSample: firstSample, relOffset: relOffset, blockSize: blockSize)
            nextSeekSample += Int64(spacing)
        }
    }

    private mutating func appendSeekPoint(
        firstSample: Int64, relOffset: Int64, blockSize: Int
    ) {
        // A frame may contain several planned targets; record it once.
        guard seekPoints.last?.sampleNumber != UInt64(firstSample) else { return }
        seekPoints.append(SeekPoint(
            sampleNumber: UInt64(firstSample),
            byteOffset: UInt64(relOffset),
            frameSamples: UInt16(blockSize)
        ))
    }

    private func finalSeekTable() -> SeekTable {
        if case .pointCount(let k) = seekPlan, k > 0 {
            return SeekTable(points: Self.selectPointCountSeekPoints(
                dense: denseFrameStarts, totalSamples: totalSamples, count: k
            ))
        }
        return SeekTable(points: seekPoints)
    }

    /// The evenly spaced points for a `.pointCount(k)` plan: target
    /// `i·total/k` lands in the frame recorded in the dense list.
    private static func selectPointCountSeekPoints(
        dense: [(firstSample: Int64, byteOffset: Int64, blockSize: Int)],
        totalSamples: Int64, count: Int
    ) -> [SeekPoint] {
        var points: [SeekPoint] = []
        points.reserveCapacity(count)
        for i in 0..<count {
            let target = Int64(i) * totalSamples / Int64(count)
            for entry in dense where entry.firstSample <= target
                && target < entry.firstSample + Int64(entry.blockSize) {
                points.append(SeekPoint(
                    sampleNumber: UInt64(entry.firstSample),
                    byteOffset: UInt64(entry.byteOffset),
                    frameSamples: UInt16(entry.blockSize)
                ))
                break
            }
        }
        return points
    }

    // MARK: - Header region (strategy A)

    private static func writeBytes(_ bytes: [UInt8], to sink: inout some ByteSink) throws {
        try bytes.withUnsafeBytes { raw in
            try sink.write(raw)
        }
    }

    private mutating func writeStreamingHeader(into sink: inout some SeekableByteSink) throws {
        var bytes = [UInt8]([0x66, 0x4C, 0x61, 0x43]) // "fLaC"
        bytes.append(contentsOf: try placeholderMetadataBlocks())
        try Self.writeBytes(bytes, to: &sink)
        firstFrameOffset = sink.byteOffset
        started = true
    }

    /// The metadata blocks written up front when streaming: STREAMINFO and
    /// SEEKTABLE placeholders (backfilled at finish), then VORBIS_COMMENT,
    /// PICTUREs, and PADDING (spec §38.1).
    private mutating func placeholderMetadataBlocks() throws -> [UInt8] {
        let streamInfo = StreamInfo(
            minBlockSize: resolved.blockSize,
            maxBlockSize: resolved.blockSize,
            minFrameSize: 0, maxFrameSize: 0,
            sampleRate: format.sampleRate,
            channelCount: format.channelCount,
            bitDepth: format.bitDepth,
            totalSamples: 0,
            md5: [UInt8](repeating: 0, count: 16)
        )
        let hasComment = resolved.vorbisComment != nil
        let hasPictures = !resolved.pictures.isEmpty
        let hasSeekTable = seekPlan != .none
        let hasPadding = resolved.paddingBytes > 0

        var out = [UInt8]()
        let streamInfoBody = MetadataWriter.streamInfoBody(streamInfo)
        out.append(contentsOf: MetadataWriter.blockHeader(
            type: 0, length: streamInfoBody.count,
            isLast: !(hasComment || hasPictures || hasSeekTable || hasPadding)
        ))
        streamInfoBodyOffset = 4 + 4 // fLaC + block header
        out.append(contentsOf: streamInfoBody)

        if let comment = resolved.vorbisComment {
            let body = MetadataWriter.vorbisCommentBody(comment)
            out.append(contentsOf: MetadataWriter.blockHeader(
                type: 4, length: body.count, isLast: !(hasPictures || hasSeekTable || hasPadding)
            ))
            out.append(contentsOf: body)
        }
        for (index, picture) in resolved.pictures.enumerated() {
            let body = MetadataWriter.pictureBody(picture)
            let isLast = !(hasSeekTable || hasPadding) && index == resolved.pictures.count - 1
            out.append(contentsOf: MetadataWriter.blockHeader(type: 6, length: body.count, isLast: isLast))
            out.append(contentsOf: body)
        }
        if hasSeekTable {
            let body = MetadataWriter.seekTableBody(SeekTable(
                points: [SeekPoint](repeating: .placeholder, count: reservedSeekCount())
            ))
            out.append(contentsOf: MetadataWriter.blockHeader(type: 3, length: body.count, isLast: !hasPadding))
            seekTableBodyOffset = 4 + Int64(out.count)
            out.append(contentsOf: body)
        }
        if hasPadding {
            let body = MetadataWriter.paddingBody(resolved.paddingBytes)
            out.append(contentsOf: MetadataWriter.blockHeader(type: 1, length: body.count, isLast: true))
            out.append(contentsOf: body)
        }
        return out
    }

    /// The number of seek points the header reserves (spec §38.3). Known
    /// totals reserve exactly; unknown totals (streaming before the last
    /// block) reserve a safe upper bound, filling the remainder with
    /// placeholders.
    private func reservedSeekCount() -> Int {
        switch seekPlan {
        case .none:
            return 0
        case .everySeconds(let seconds):
            return countForSpacing(max(1, Int((seconds * Double(format.sampleRate)).rounded())))
        case .everyNSamples(let n):
            return countForSpacing(max(1, n))
        case .pointCount(let k):
            return max(0, k)
        case .explicit(let targets):
            return targets.count
        }
    }

    private func countForSpacing(_ spacing: Int) -> Int {
        if totalSamples > 0 {
            return Int((totalSamples + Int64(spacing) - 1) / Int64(spacing))
        }
        // Unknown total while streaming: a generous, bounded reservation.
        return 65_535
    }

    // MARK: - Finish

    private mutating func finalStreamInfo() -> StreamInfo {
        StreamInfo(
            minBlockSize: resolved.blockSize,
            maxBlockSize: resolved.blockSize,
            minFrameSize: minFrameSize == Int.max ? 0 : minFrameSize,
            maxFrameSize: maxFrameSize,
            sampleRate: format.sampleRate,
            channelCount: format.channelCount,
            bitDepth: format.bitDepth,
            totalSamples: totalSamples,
            md5: resolved.computeMD5 ? md5.finalize() : [UInt8](repeating: 0, count: 16)
        )
    }

    /// Strategy A: overwrite the STREAMINFO and SEEKTABLE placeholders in
    /// place, then restore the write position (spec §38.1).
    private mutating func backfill(into sink: inout some SeekableByteSink) throws {
        let table = finalSeekTable()
        let reserved = reservedSeekCount()
        guard table.points.count <= reserved else {
            throw FLACError.unsupported(
                "seek table outgrew its reservation; use .pointCount or encode with a known total"
            )
        }
        let padded = table.points
            + [SeekPoint](repeating: .placeholder, count: reserved - table.points.count)
        let end = sink.byteOffset

        try sink.seek(toByteOffset: streamInfoBodyOffset)
        try Self.writeBytes(MetadataWriter.streamInfoBody(finalStreamInfo()), to: &sink)
        if seekPlan != .none {
            try sink.seek(toByteOffset: seekTableBodyOffset)
            try Self.writeBytes(MetadataWriter.seekTableBody(SeekTable(points: padded)), to: &sink)
        }
        try sink.seek(toByteOffset: end)
    }

    /// Strategy B: write the final metadata region (exact values), then all
    /// buffered frames.
    private mutating func writeBufferedRegion(into sink: inout some ByteSink) throws {
        var out = [UInt8]([0x66, 0x4C, 0x61, 0x43])
        out.append(contentsOf: finalMetadataBlocks())
        try Self.writeBytes(out, to: &sink)
        for frame in bufferedFrames {
            try Self.writeBytes(frame, to: &sink)
        }
    }

    private mutating func finalMetadataBlocks() -> [UInt8] {
        let hasComment = resolved.vorbisComment != nil
        let hasPictures = !resolved.pictures.isEmpty
        let hasSeekTable = seekPlan != .none
        let hasPadding = resolved.paddingBytes > 0

        var out = [UInt8]()
        let streamInfoBody = MetadataWriter.streamInfoBody(finalStreamInfo())
        out.append(contentsOf: MetadataWriter.blockHeader(
            type: 0, length: streamInfoBody.count,
            isLast: !(hasComment || hasPictures || hasSeekTable || hasPadding)
        ))
        out.append(contentsOf: streamInfoBody)

        if let comment = resolved.vorbisComment {
            let body = MetadataWriter.vorbisCommentBody(comment)
            out.append(contentsOf: MetadataWriter.blockHeader(
                type: 4, length: body.count, isLast: !(hasPictures || hasSeekTable || hasPadding)
            ))
            out.append(contentsOf: body)
        }
        for (index, picture) in resolved.pictures.enumerated() {
            let body = MetadataWriter.pictureBody(picture)
            let isLast = !(hasSeekTable || hasPadding) && index == resolved.pictures.count - 1
            out.append(contentsOf: MetadataWriter.blockHeader(type: 6, length: body.count, isLast: isLast))
            out.append(contentsOf: body)
        }
        if hasSeekTable {
            let body = MetadataWriter.seekTableBody(finalSeekTable())
            out.append(contentsOf: MetadataWriter.blockHeader(type: 3, length: body.count, isLast: !hasPadding))
            out.append(contentsOf: body)
        }
        if hasPadding {
            let body = MetadataWriter.paddingBody(resolved.paddingBytes)
            out.append(contentsOf: MetadataWriter.blockHeader(type: 1, length: body.count, isLast: true))
            out.append(contentsOf: body)
        }
        return out
    }

    // MARK: - Validation & resolution

    private static func validate(format: FLACStreamFormat, options: FLACEncodeOptions) throws {
        guard (16...FrameCoding.maxBlockSize).contains(options.blockSize) else {
            throw FLACError.inputOutOfRange(
                "block size \(options.blockSize) must be in 16...65535"
            )
        }
        guard options.paddingBytes >= 0 else {
            throw FLACError.inputOutOfRange("paddingBytes must be non-negative")
        }
        if let order = options.maxLPCOrder, !(0...32).contains(order) {
            throw FLACError.inputOutOfRange("maxLPCOrder must be in 0...32")
        }
        if let precision = options.qlpCoeffPrecision, !(1...15).contains(precision) {
            throw FLACError.inputOutOfRange("qlpCoeffPrecision must be in 1...15")
        }
        let subset = options.forceSubset ?? (format.sampleRate <= 48_000)
        if subset, format.sampleRate <= 48_000, options.blockSize > 4608 {
            throw FLACError.unsupported(
                "subset: block size \(options.blockSize) > 4608 for a rate ≤ 48 kHz"
            )
        }
        if options.forceSubset == true {
            if FrameCoding.bitDepthCode(for: format.bitDepth) == nil {
                throw FLACError.unsupported(
                    "subset: bit depth \(format.bitDepth) has no frame-header code"
                )
            }
            if FrameCoding.sampleRateCode(for: format.sampleRate) == nil {
                throw FLACError.unsupported(
                    "subset: sample rate \(format.sampleRate) has no frame-header code"
                )
            }
        }
        switch options.seekTable {
        case .some(.pointCount(let k)) where k < 0:
            throw FLACError.inputOutOfRange("invalid seek-table plan")
        case .some(.everyNSamples(let n)) where n < 1:
            throw FLACError.inputOutOfRange("invalid seek-table plan")
        case .some(.everySeconds(let t)) where t <= 0:
            throw FLACError.inputOutOfRange("invalid seek-table plan")
        default:
            break
        }
    }

    private static func resolve(format: FLACStreamFormat, options: FLACEncodeOptions) -> ResolvedEncodeOptions {
        // Preset levers (spec §39, Appendix D). `.maximum` targets `flac -8`
        // parity: exhaustive order search, a window set, exhaustive precision
        // search, and the full Rice partition-order budget.
        let presetLPCOrder: Int
        let presetRiceOrder: Int
        let presetExactOrders: Int
        let presetExactLPCOrders: Int
        let presetWindows: [Apodization]
        let presetExhaustiveModel: Bool
        let presetExhaustivePrecision: Bool
        switch options.preset {
        case .fastest:
            presetLPCOrder = 0
            presetRiceOrder = 3
            presetExactOrders = 1
            presetExactLPCOrders = 1
            presetWindows = []
            presetExhaustiveModel = false
            presetExhaustivePrecision = false
        case .fast:
            presetLPCOrder = 8
            presetRiceOrder = 4
            presetExactOrders = 1
            presetExactLPCOrders = 1
            presetWindows = [.tukey(0.5)]
            presetExhaustiveModel = false
            presetExhaustivePrecision = false
        case .default:
            presetLPCOrder = 8
            presetRiceOrder = 5
            presetExactOrders = 2
            presetExactLPCOrders = 1
            presetWindows = [.tukey(0.5)]
            presetExhaustiveModel = false
            presetExhaustivePrecision = false
        case .high:
            presetLPCOrder = 12
            presetRiceOrder = 6
            presetExactOrders = 3
            presetExactLPCOrders = 3
            presetWindows = [.tukey(0.5)]
            presetExhaustiveModel = false
            presetExhaustivePrecision = false
        case .maximum:
            presetLPCOrder = 32
            presetRiceOrder = 8
            presetExactOrders = 5
            presetExactLPCOrders = 1
            presetWindows = [.tukey(0.5), .subdivideTukey(parts: 2)]
            presetExhaustiveModel = true
            presetExhaustivePrecision = true
        }
        var lpcOrder = options.maxLPCOrder ?? presetLPCOrder
        var riceOrder = options.maxRicePartitionOrder ?? presetRiceOrder
        let subset = options.forceSubset ?? (format.sampleRate <= 48_000)
        if subset {
            // Streamable-subset caps (spec §18, Appendix H): order ≤ 12 and
            // partition order ≤ 8 for rates ≤ 48 kHz, regardless of preset.
            if format.sampleRate <= 48_000 { lpcOrder = min(lpcOrder, 12) }
            riceOrder = min(riceOrder, 8)
        }
        lpcOrder = max(0, lpcOrder)
        return ResolvedEncodeOptions(
            blockSize: options.blockSize,
            maxLPCOrder: lpcOrder,
            apodizations: options.apodization ?? presetWindows,
            exhaustiveModelSearch: options.exhaustiveModelSearch ?? presetExhaustiveModel,
            qlpCoeffPrecision: options.qlpCoeffPrecision,
            exhaustivePrecisionSearch: options.exhaustivePrecisionSearch ?? presetExhaustivePrecision,
            maxRicePartitionOrder: max(0, riceOrder),
            exactFixedOrderCount: max(1, presetExactOrders),
            exactLPCOrderCount: max(1, presetExactLPCOrders),
            use5BitRiceParameters: options.use5BitRiceParametersWhenSmaller,
            evaluateStereoDecorrelation: options.evaluateStereoDecorrelation,
            subset: subset,
            seekPlan: options.seekTable ?? .none,
            vorbisComment: options.vorbisComment,
            pictures: options.pictures,
            paddingBytes: options.paddingBytes,
            computeMD5: options.computeMD5
        )
    }
}
