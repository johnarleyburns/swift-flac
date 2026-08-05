// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel

/// Options for `FLACStreamEncoder` (spec §21.3, §39).
///
/// Phase 3 encodes with the fixed predictors only (CONSTANT, VERBATIM,
/// FIXED 0–4, with Rice-coded residuals) — lossless and correct, but not yet
/// ratio-competitive. The LPC pipeline (Phase 4) will add the linear
/// predictors; `maxLPCOrder` is accepted here and resolved to 0 for now.
public struct FLACEncodeOptions: Sendable, Equatable {
    /// Compression presets (spec §39). Phase 3 resolves every preset to the
    /// fixed-only predictor set; the difference between presets is the Rice
    /// partition-order budget.
    public enum Preset: Sendable, Equatable {
        case fastest
        case fast
        case `default`
        case high
        case maximum
    }

    public var preset: Preset = .default
    /// Block size in samples (16...65535). Default 4096.
    public var blockSize: Int = 4096
    /// `nil` = auto: subset-mode constraints apply when the sample rate is
    /// ≤ 48 kHz (spec §18). `true` forces them, `false` disables them.
    public var forceSubset: Bool? = nil

    // Fine overrides (nil = derive from preset):
    /// Maximum LPC order; 0 disables LPC (fixed-only). Resolved to 0 until
    /// the Phase 4 LPC pipeline lands.
    public var maxLPCOrder: Int? = nil
    /// Maximum Rice partition order (0...8 in subset mode).
    public var maxRicePartitionOrder: Int? = nil
    /// Whether to prefer 5-bit Rice parameters when they cost fewer bits.
    public var use5BitRiceParametersWhenSmaller: Bool = true
    /// Whether to evaluate mid/side interchannel decorrelation for stereo.
    public var evaluateStereoDecorrelation: Bool = true

    // Metadata & structure:
    /// Seek-table plan; `.everySeconds(10)` by default.
    public var seekTable: SeekTablePlan? = .everySeconds(10)
    /// A VORBIS_COMMENT block, if any.
    public var vorbisComment: VorbisComment? = nil
    /// PICTURE blocks, in order.
    public var pictures: [Picture] = []
    /// Trailing PADDING block size in bytes (room for later metadata edits).
    public var paddingBytes: Int = 8192
    /// Whether to compute and write the STREAMINFO MD5 of the audio.
    public var computeMD5: Bool = true

    public init(
        preset: Preset = .default,
        blockSize: Int = 4096,
        forceSubset: Bool? = nil,
        maxLPCOrder: Int? = nil,
        maxRicePartitionOrder: Int? = nil,
        use5BitRiceParametersWhenSmaller: Bool = true,
        evaluateStereoDecorrelation: Bool = true,
        seekTable: SeekTablePlan? = .everySeconds(10),
        vorbisComment: VorbisComment? = nil,
        pictures: [Picture] = [],
        paddingBytes: Int = 8192,
        computeMD5: Bool = true
    ) {
        self.preset = preset
        self.blockSize = blockSize
        self.forceSubset = forceSubset
        self.maxLPCOrder = maxLPCOrder
        self.maxRicePartitionOrder = maxRicePartitionOrder
        self.use5BitRiceParametersWhenSmaller = use5BitRiceParametersWhenSmaller
        self.evaluateStereoDecorrelation = evaluateStereoDecorrelation
        self.seekTable = seekTable
        self.vorbisComment = vorbisComment
        self.pictures = pictures
        self.paddingBytes = paddingBytes
        self.computeMD5 = computeMD5
    }
}

/// How the encoder plans seek points (spec §38.3).
public enum SeekTablePlan: Sendable, Equatable {
    /// No SEEKTABLE block.
    case none
    /// One point per `t` seconds of audio.
    case everySeconds(Double)
    /// One point every `n` samples.
    case everyNSamples(Int)
    /// Exactly `k` points, evenly spaced across the audio.
    case pointCount(Int)
    /// Points at the given sample numbers, ascending.
    case explicit([Int64])
}

/// Options resolved against the preset and validated (spec §39).
struct ResolvedEncodeOptions: Sendable {
    var blockSize: Int
    var maxLPCOrder: Int
    var maxRicePartitionOrder: Int
    /// How many of the five fixed orders get an exact Rice cost (spec §33.2):
    /// lower presets preselect by the `Σ|residual|` estimate, higher presets
    /// evaluate more (or all) exactly.
    var exactFixedOrderCount: Int
    var use5BitRiceParameters: Bool
    var evaluateStereoDecorrelation: Bool
    var subset: Bool
    var seekPlan: SeekTablePlan
    var vorbisComment: VorbisComment?
    var pictures: [Picture]
    var paddingBytes: Int
    var computeMD5: Bool
}
