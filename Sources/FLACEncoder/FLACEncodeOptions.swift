// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel

/// Options for `FLACStreamEncoder` (spec §21.3, §39).
///
/// Phase 4 resolves every preset to the full lever set of §39/Appendix D:
/// LPC order, apodization windows, order search (estimate vs. exhaustive),
/// coefficient precision (adaptive vs. exhaustive search), and the Rice
/// partition-order budget. `.maximum` targets `flac -8` ratio parity.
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
    /// Maximum LPC order; 0 disables LPC (fixed-only) (spec §34).
    public var maxLPCOrder: Int? = nil
    /// The apodization window set evaluated per subframe; nil derives the set
    /// from the preset (spec §34.1, §39).
    public var apodization: [Apodization]? = nil
    /// Exhaustive model search (spec §34.5): cost every LPC order exactly
    /// (`flac -e` analogue) instead of ranking by the bit estimate. `.maximum`
    /// enables it; nil derives from the preset.
    public var exhaustiveModelSearch: Bool? = nil
    /// The LPC coefficient precision in bits, or nil for the adaptive
    /// heuristic `clamp(2 + depth/2 + floor(log2(blockSize))/2, 5, 15)`
    /// (spec §34.4).
    public var qlpCoeffPrecision: Int? = nil
    /// Exhaustive precision search (`flac -p` analogue): try several
    /// precisions per order and keep the smallest subframe. `.maximum`
    /// enables it; nil derives from the preset.
    public var exhaustivePrecisionSearch: Bool? = nil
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
        apodization: [Apodization]? = nil,
        exhaustiveModelSearch: Bool? = nil,
        qlpCoeffPrecision: Int? = nil,
        exhaustivePrecisionSearch: Bool? = nil,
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
        self.apodization = apodization
        self.exhaustiveModelSearch = exhaustiveModelSearch
        self.qlpCoeffPrecision = qlpCoeffPrecision
        self.exhaustivePrecisionSearch = exhaustivePrecisionSearch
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

/// Options resolved against the preset and validated (spec §39, Appendix D).
struct ResolvedEncodeOptions: Sendable {
    var blockSize: Int
    var maxLPCOrder: Int
    /// The apodization window set evaluated per subframe (spec §34.1).
    var apodizations: [Apodization]
    /// Cost every LPC order exactly (spec §34.5); false ranks by estimate.
    var exhaustiveModelSearch: Bool
    /// Fixed coefficient precision, or nil for the adaptive heuristic
    /// (spec §34.4).
    var qlpCoeffPrecision: Int?
    /// Try several precisions per order and keep the smallest (spec §34.4).
    var exhaustivePrecisionSearch: Bool
    var maxRicePartitionOrder: Int
    /// How many of the five fixed orders get an exact Rice cost (spec §33.2):
    /// lower presets preselect by the `Σ|residual|` estimate, higher presets
    /// evaluate more (or all) exactly.
    var exactFixedOrderCount: Int
    /// How many (window, order) LPC pairs get an exact Rice cost after the
    /// §34.5 estimate pass (1 for `.fast`/`.default`, 3 for `.high`, and all
    /// when `exhaustiveModelSearch`).
    var exactLPCOrderCount: Int
    var use5BitRiceParameters: Bool
    var evaluateStereoDecorrelation: Bool
    var subset: Bool
    var seekPlan: SeekTablePlan
    var vorbisComment: VorbisComment?
    var pictures: [Picture]
    var paddingBytes: Int
    var computeMD5: Bool
}
