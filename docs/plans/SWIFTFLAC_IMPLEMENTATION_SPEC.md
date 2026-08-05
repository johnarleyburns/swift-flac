# `SwiftFlac` — A Pure-Swift FLAC Codec

## Requirements, Design & Implementation Specification (with Correctness Tests)

| Field | Value |
|---|---|
| Package | `SwiftFlac` (SwiftPM) |
| Product | Parso audio portfolio (Voxglass, Tonearm, Lorewave, et al.) |
| Version | Spec v1.0 (pre-implementation) |
| Status | Approved for implementation |
| Owner | J |
| License | **GNU Lesser General Public License v3.0 (LGPL-3.0-or-later)** |
| Normative source | RFC 9639 (*Free Lossless Audio Codec (FLAC)*, IETF Standards Track, December 2024) |
| Target platforms | iOS 17+, macOS 14+, watchOS 10+, tvOS 17+, visionOS 1+, Linux (Swift 6) |
| Swift | 6.0+, strict concurrency, complete data-race safety |
| Dependencies | **None** outside the Swift standard library |

---

## Abstract

This document specifies `SwiftFlac`, a clean-room, pure-Swift implementation of the Free Lossless Audio Codec (FLAC), covering both encoding and decoding of the native FLAC bitstream. The implementation is derived exclusively from the normative FLAC specification, RFC 9639, and validated against the official RFC 9639 conformance corpus and the reference `flac` command-line tool. It links no C code, requires no framework beyond the Swift standard library, and satisfies Swift 6 complete concurrency checking.

The encoder targets **compression-ratio parity with `flac -8`** (the reference encoder's highest standard preset) via a full linear-prediction pipeline: apodization windowing, autocorrelation, Levinson-Durbin recursion, noise-shaped coefficient quantization, exhaustive predictor-order search, per-partition Rice-parameter optimization, and interchannel decorrelation. The decoder honors embedded seek tables to provide constant-time seeking, addressing the linear-time seek pathology observed in Apple's Core Audio FLAC decoder on long single-file recordings.

This specification is written to be implemented directly by engineers or coding agents. Every functional requirement is enumerated and testable; every bitstream field is specified against RFC 9639 with the exact bit widths, tables, and forbidden patterns; every core algorithm is given in prose plus Swift-level pseudocode; and a complete correctness test suite (using the `swift-testing` framework) is provided to prove conformance.

---

## Table of Contents

**Part I — Requirements**
1. Introduction & Motivation
2. Goals and Non-Goals
3. Scope
4. Definitions & Notation
5. Functional Requirements (FR)
6. Non-Functional Requirements (NFR)
7. Correctness & Conformance Requirements (CR)
8. Licensing Requirements (LR)
9. Interoperability Requirements (IR)

**Part II — FLAC Format Reference (Normative, per RFC 9639)**
10. Bitstream Conventions
11. File Layout
12. Metadata Blocks
13. Frame Header
14. Subframes
15. Coded Residual
16. Frame Footer
17. CRC and MD5
18. The Streamable Subset

**Part III — Architecture & Design**
19. Package Structure
20. Module Boundaries & Dependency Rules
21. Public API Design
22. Core Primitive Design
23. Decoder Design
24. Encoder Design
25. Concurrency & Memory Model
26. Error Model

**Part IV — Implementation Specification**
27. `FLACPrimitives`: BitReader / BitWriter
28. `FLACPrimitives`: CRC-8, CRC-16, MD5
29. `FLACPrimitives`: Rice / Zigzag Coding
30. Metadata Encode/Decode
31. Frame Header Encode/Decode
32. Subframe Decode
33. Subframe Encode & Predictor Selection
34. Linear Prediction Pipeline (Ratio Parity)
35. Rice Partition Optimization
36. Interchannel Decorrelation
37. Stream Decoder Orchestration
38. Stream Encoder Orchestration & Seek Table
39. Compression Presets

**Part V — Correctness: Test Specification & Swift Tests**
40. Test Strategy
41. Primitive Unit Tests
42. Metadata Round-Trip Tests
43. Frame & Subframe Tests
44. Whole-File Round-Trip (Property) Tests
45. RFC 9639 Conformance Corpus Tests
46. Cross-Implementation Interop Tests
47. Compression-Ratio Benchmark Harness
48. Fuzz & Robustness Tests
49. Continuous Integration Gates

**Part VI — Appendices**
- Appendix A. Numerical Considerations & Accumulator Widths
- Appendix B. RFC 9639 Bitstream Quick-Reference Tables
- Appendix C. Requirements Traceability Matrix
- Appendix D. Compression-Level Preset Table
- Appendix E. Glossary
- Appendix F. References & Citation Registry

---

# Part I — Requirements

## 1. Introduction & Motivation

### 1.1 Why this package exists

FLAC is the lossless audio format of record for archival, prosumer, and audiophile workflows. Across the Parso portfolio — most immediately Voxglass Studio (audiobook production) and the discovery/export flows that surround it — FLAC export and FLAC playback are load-bearing features. The portfolio's stated engineering values are pure-Swift where feasible, no unnecessary C interop, deterministic and content-addressable pipelines, and no lock-in. A FLAC codec owned outright, written in Swift, with clean provenance, is a direct expression of those values.

Three facts, taken together, motivate building rather than wrapping:

1. **No pure-Swift FLAC codec exists.** Every option usable from Swift today (SFBAudioEngine, `flac-binary-xcframework`, `flac-xcode`) links the C reference library, `libFLAC`. Adopting any of them reintroduces a C dependency, an opaque binary artifact, or both.

2. **RFC 9639 (December 2024) makes a from-scratch implementation tractable.** Before it, implementers reverse-engineered format details from `libFLAC` source and mailing-list archives. RFC 9639 is a complete, normative specification with worked decoding examples and an official conformance corpus. Its stated primary benefit is precisely to make writing new implementations from scratch feasible. Code components in the RFC carry the Revised BSD License, which is compatible with (and may be incorporated into) an LGPL work.

3. **Apple's own FLAC support is a black box with a known, severe seek defect.** Core Audio decodes and encodes FLAC (`kAudioFormatFLAC`), but the decoder re-decodes linearly from the start of the stream on a mid-file seek — a pathology repeatedly observed on long single-file recordings, the exact shape of a multi-hour audiobook. The encoder exposes no control over compression level, block size, seek-table generation, or streaming behavior, and has intermittently regressed across OS releases. A codec that honors the FLAC seek table and gives full control over encode parameters solves problems the platform cannot.

### 1.2 What "just like libFLAC" means here

The request that seeded this work was a pure-Swift FLAC codec "just like libFLAC." Read precisely, "just like libFLAC" means **feature-complete for the native FLAC bitstream and competitive on compression ratio** — not bit-identical output. Two FLAC encoders can produce byte-different files that both decode to identical PCM and both compress comparably; that is expected and acceptable. The correctness contract for an encoder is: every file it emits is valid per RFC 9639 and decodes losslessly on any conformant decoder. The correctness contract for a decoder is: it reproduces exactly the PCM that any conformant encoder encoded, and it passes the RFC 9639 conformance corpus. Compression-ratio parity with `flac -8` is a quality target measured against a pinned reference binary, not a bit-reproduction target.

### 1.3 Relationship to existing Parso conventions

`SwiftFlac` adheres to the portfolio's established engineering invariants: Swift 6 strict concurrency; value types and explicit buffers over reference types and hidden state; no reliance on `Hasher` or other per-process-nondeterministic APIs anywhere in the codec path; CI grep/AST gates enforcing architectural rules as build invariants; and SwiftPM/XcodeGen-friendly layout. FLAC mandates its own integrity primitives (CRC-8, CRC-16, MD5); these are format-defined obligations and are entirely separate from the portfolio's SHA-256 content-addressing convention, which continues to operate at the application layer above this package.

---

## 2. Goals and Non-Goals

### 2.1 Primary goals

- **G1 — Correct native FLAC decoding.** Decode any RFC 9639-conformant native FLAC stream to exact PCM, verifying the STREAMINFO MD5.
- **G2 — Correct native FLAC encoding.** Encode signed integer PCM (1–8 channels, 4–32 bits, any RFC-representable sample rate) to a valid native FLAC stream that decodes losslessly on any conformant decoder.
- **G3 — Compression-ratio parity with `flac -8`.** For representative corpora (CD-audio music, spoken-word/audiobook, high-resolution), the encoder's default maximum preset produces files within a tight tolerance (target ≤ 0.5%, hard ceiling ≤ 2%) of the reference `flac -8` file size.
- **G4 — Constant-time seeking.** When a seek table is present, seek to any interchannel sample in time bounded by the seek-point spacing, not by absolute position in the file.
- **G5 — Pure Swift, zero non-stdlib dependencies.** No C, no system framework requirement. Buildable on Apple platforms and Linux.
- **G6 — Swift 6 concurrency-clean.** Compiles under complete concurrency checking with no data-race diagnostics; the codec is a pure function of its inputs.
- **G7 — Streaming operation.** Encode and decode incrementally, block by block, without materializing the entire audio in memory, so multi-hour files run on a phone.
- **G8 — Provable correctness.** Ship a test suite that demonstrates conformance against the RFC 9639 corpus, round-trip losslessness under property testing, and interoperability with the reference `flac` tool.

### 2.2 Secondary goals

- **G9 — Rich metadata.** Read and write STREAMINFO, SEEKTABLE, VORBIS_COMMENT, PICTURE, PADDING, APPLICATION; read CUESHEET.
- **G10 — Practical encoder ergonomics.** A small set of compression presets (fast → maximum) mapping to concrete parameter sets, plus fine-grained overrides.
- **G11 — Robustness.** Never crash, over-read, or over-allocate on malformed input; surface a typed error instead.

### 2.3 Non-goals (v1)

- **NG1 — Ogg-FLAC and Matroska/MP4 encapsulation.** The Ogg mapping (RFC 9639 §10.1) and container mappings are out of scope for v1; the native `.flac` container only. The architecture reserves a seam for Ogg later.
- **NG2 — Bit-identical reproduction of `libFLAC` output.** Explicitly not a goal (see §1.2).
- **NG3 — CUESHEET writing.** v1 reads CUESHEET but does not author it.
- **NG4 — Variable-block-size encoding.** v1 encodes fixed block size only (it decodes variable block size). Variable block size rarely improves ratio enough to justify the search cost and is a common interop hazard.
- **NG5 — Non-audio / exotic use.** Sample-rate-0 "non-audio" FLAC streams are decodable but not an authoring target.
- **NG6 — Hardware-accelerated or GPU encode.** CPU only. SIMD via Swift is in scope; Metal is not.

---

## 3. Scope

### 3.1 In scope

The native FLAC bitstream in full: the `fLaC` signature; all seven defined metadata block types (read), the six commonly authored ones (write); fixed and variable block size (decode), fixed block size (encode); all four subframe types (CONSTANT, VERBATIM, FIXED, LPC); fixed predictors of orders 0–4; linear predictors of orders 1–32; partitioned Rice coding with 4-bit and 5-bit parameters including the escape mechanism; all defined interchannel decorrelation modes (independent, left-side, side-right, mid-side); wasted-bits handling; frame-header and frame-footer CRCs; STREAMINFO MD5 computation and verification; and the streamable subset as an encoder-constrainable mode.

### 3.2 Out of scope

Container encapsulation (Ogg, Matroska, MP4); lossy transformations; resampling and format conversion beyond integer sample reinterpretation; DSD; and any network or file-system policy (the package operates over byte sources/sinks supplied by the caller).

### 3.3 Deliverables

1. The `SwiftFlac` SwiftPM package (source).
2. This specification.
3. The correctness test suite (Part V).
4. A benchmark harness comparing ratio and speed against a pinned `flac` binary.
5. A `LICENSE` file (LGPL-3.0) and per-file license headers.

---

## 4. Definitions & Notation

### 4.1 RFC 9639 field notation (used throughout Parts II–IV)

- `u(n)` — unsigned big-endian integer, `n` bits.
- `s(n)` — signed big-endian integer, `n` bits, two's complement.
- `u(m...n)` — a field whose width is in the inclusive range `m` to `n` bits.
- All multi-bit integers in a FLAC bitstream are **big-endian**, **except** the length fields inside a VORBIS_COMMENT block, which are **little-endian**.
- All shifts specified by RFC 9639 are **arithmetic** shifts.
- **Unary coding** in FLAC is `q` zero bits terminated by a single one bit (so the value 5 encodes as `0b000001`).

### 4.2 Domain terms

- **Interchannel sample** — a sample index shared across all channels; one second of 44.1 kHz audio has 44,100 interchannel samples regardless of channel count.
- **Block / block size** — a contiguous run of interchannel samples encoded as one frame; block size is the count of interchannel samples in it.
- **Subblock** — the samples of one channel within a block.
- **Frame** — frame header + one subframe per channel + byte-alignment padding + frame footer.
- **Subframe** — the encoding of one subblock (or a decorrelated mid/side channel).
- **Residual** — what remains after a predictor is subtracted from a subblock.
- **Warm-up samples** — the first `order` samples of a predicted subframe, stored unencoded because the predictor cannot yet be applied.
- **Rice parameter** — the number of least-significant bits placed in the binary tail of a Rice code word.
- **Folded residual** — a signed residual mapped to an unsigned value by zigzag encoding.

### 4.3 Requirement identifiers

Requirements are tagged `FR-n` (functional), `NFR-n` (non-functional), `CR-n` (correctness/conformance), `LR-n` (licensing), `IR-n` (interoperability). The words MUST, MUST NOT, SHOULD, SHOULD NOT, and MAY are used per BCP 14 when capitalized.

---

## 5. Functional Requirements (FR)

### 5.1 Decoding

- **FR-1** The decoder MUST accept any byte source beginning with the `fLaC` signature (`0x66 0x4C 0x61 0x43`) followed by a valid STREAMINFO metadata block, and decode all subsequent frames to interchannel PCM.
- **FR-2** The decoder MUST parse and expose all metadata blocks it encounters: STREAMINFO, PADDING, APPLICATION, SEEKTABLE, VORBIS_COMMENT, CUESHEET, and PICTURE. Unknown (reserved) block types MUST be surfaced as opaque typed blocks, not errors.
- **FR-3** The decoder MUST correctly decode all four subframe types: CONSTANT, VERBATIM, FIXED (orders 0–4), and LPC (orders 1–32).
- **FR-4** The decoder MUST reverse all interchannel decorrelation modes: independent, left-side, side-right, and mid-side, applying wasted-bit padding before channel reconstruction.
- **FR-5** The decoder MUST decode partitioned Rice residuals with both 4-bit and 5-bit parameters, including escaped (raw) partitions with a per-sample bit width of 0–31 (0 meaning an all-zero partition).
- **FR-6** The decoder MUST handle both fixed-block-size and variable-block-size streams, decoding the coded number (frame number or first-sample number) from its extended-UTF-8 representation.
- **FR-7** The decoder MUST validate the frame-header CRC-8 and frame-footer CRC-16; on mismatch it MUST report a typed error and MUST NOT emit the corrupt frame's audio as if valid.
- **FR-8** When STREAMINFO carries a non-zero MD5, the decoder MUST, on request, compute the MD5 of the decoded audio and report whether it matches. MD5 verification MUST be optional (streaming callers may not read to end of stream).
- **FR-9** The decoder MUST support seeking to an arbitrary interchannel sample. If a SEEKTABLE is present, it MUST be used to bound the search. If absent, the decoder MAY perform a bisection or linear scan, and MUST document the cost.
- **FR-10** The decoder MUST handle uncommon block sizes (8-/16-bit stored) and uncommon sample rates (kHz 8-bit, Hz 16-bit, Hz/10 16-bit) from the frame header.
- **FR-11** The decoder MUST correctly reconstruct wasted bits: after decoding subframe samples, it MUST left-shift each by the subframe's wasted-bit count, performing this before channel decorrelation reversal.

### 5.2 Encoding

- **FR-12** The encoder MUST accept interchannel signed-integer PCM described by a sample rate, channel count (1–8), and bit depth (4–32), and produce a valid native FLAC stream.
- **FR-13** The encoder MUST emit a STREAMINFO block as the first metadata block, with correct min/max block size, min/max frame size (observed), sample rate, channel count, bit depth, total interchannel sample count (when known), and the MD5 of the input audio.
- **FR-14** The encoder MUST, for each block, choose among CONSTANT, VERBATIM, FIXED, and LPC subframe types per channel so as to minimize encoded size while guaranteeing losslessness.
- **FR-15** The encoder MUST implement fixed predictors (orders 0–4) and select among them.
- **FR-16** The encoder MUST implement linear prediction (orders 1–32 in full mode; 1–12 in subset mode for sample rates ≤ 48 kHz) including apodization windowing, autocorrelation, Levinson-Durbin recursion, and noise-shaped coefficient quantization.
- **FR-17** The encoder MUST implement interchannel decorrelation for stereo input, evaluating independent / left-side / side-right / mid-side and choosing the smallest.
- **FR-18** The encoder MUST implement partitioned Rice coding with a partition-order search and per-partition parameter selection, using 4-bit parameters by default and 5-bit parameters when beneficial, and MUST use the escape mechanism when a raw partition is smaller.
- **FR-19** The encoder MUST guarantee that all residual values are representable in signed 32-bit excluding the most-negative value (|residual| < 2³¹); if no predictor achieves this for a subframe, it MUST emit a VERBATIM subframe.
- **FR-20** The encoder MUST byte-align each frame and append a valid frame-footer CRC-16, and MUST write a valid frame-header CRC-8.
- **FR-21** The encoder MUST support writing a SEEKTABLE with caller-configurable seek-point density, with byte offsets correct relative to the first frame header.
- **FR-22** The encoder MUST support writing VORBIS_COMMENT (arbitrary tags plus vendor string) and one or more PICTURE blocks (e.g., front cover).
- **FR-23** The encoder MUST support a PADDING block of caller-specified size to permit later in-place metadata edits.
- **FR-24** The encoder MUST offer a subset-constrained mode that guarantees streamable-subset compliance (see §18) and MUST default to producing subset-compliant streams for sample rates ≤ 48 kHz.
- **FR-25** The encoder MUST offer discrete compression presets (at minimum: `.fastest`, `.fast`, `.default`, `.high`, `.maximum`) mapping to concrete parameter sets, and MUST allow per-parameter override.

### 5.3 Round-trip

- **FR-26** For any input PCM within the supported ranges, `decode(encode(pcm)) == pcm` MUST hold exactly, and the decoded MD5 MUST equal the MD5 the encoder wrote to STREAMINFO.

---

## 6. Non-Functional Requirements (NFR)

- **NFR-1 — Purity of dependencies.** The package MUST NOT depend on any module outside the Swift standard library. `Foundation` MUST NOT be imported by the core codec target `FLACPrimitives` or by the decode/encode targets; convenience file I/O helpers that use `Foundation` MUST live in a separate, optional target.
- **NFR-2 — Concurrency safety.** All public types MUST be `Sendable` or explicitly documented as not; the package MUST compile under `-strict-concurrency=complete` with zero warnings. The codec core MUST hold no shared mutable global state.
- **NFR-3 — Determinism.** Given identical input and options, the encoder MUST produce byte-identical output across runs, processes, architectures, and OS versions. No API whose result varies per process (e.g., `Hasher`, address-derived values, unordered-collection iteration order affecting output) may influence encoded bytes.
- **NFR-4 — Streaming memory bound.** Peak additional memory for encode or decode MUST be bounded by a small multiple of one block across all channels (plus metadata and the seek table), independent of total stream length. Decoding or encoding a 10-hour file MUST NOT require materializing 10 hours of PCM.
- **NFR-5 — Performance (decode).** On Apple Silicon, single-threaded decode throughput MUST exceed 30× real time for 16-bit/44.1 kHz stereo. Seeking with a seek table MUST complete within the time to decode one seek-point interval of audio.
- **NFR-6 — Performance (encode).** The `.default` preset MUST encode 16-bit/44.1 kHz stereo faster than real time single-threaded on Apple Silicon. The `.maximum` preset MAY be slower but MUST remain usable for on-device multi-hour encodes (target: better than 5× real time). The encoder MUST expose an option to parallelize across frames.
- **NFR-7 — Numerical safety.** No integer overflow, undefined shift, or out-of-bounds access may occur for any input within supported ranges. Accumulators MUST be sized per Appendix A. Debug builds MUST trap on overflow; release builds MUST use explicitly checked or provably-safe arithmetic in hot paths (see §22.5).
- **NFR-8 — Robustness.** For any byte sequence whatsoever presented to the decoder, the decoder MUST terminate, MUST NOT read outside the provided input, MUST NOT allocate memory disproportionate to the declared sizes it has validated, and MUST return a typed error rather than trap. (See §48.)
- **NFR-9 — Platform reach.** The package MUST build and pass its test suite on iOS 17+, macOS 14+, watchOS 10+, tvOS 17+, visionOS 1+, and Linux with a Swift 6 toolchain.
- **NFR-10 — Binary footprint.** The compiled codec (excluding tests and the optional Foundation helper target) SHOULD add less than 300 KB to an app binary, enabling inclusion on watchOS.
- **NFR-11 — API stability.** Public API MUST follow semantic versioning; source-breaking changes require a major version bump.
- **NFR-12 — Documentation.** Every public symbol MUST carry DocC documentation. The package MUST include a README with a 10-line quick start for both encode and decode.

---

## 7. Correctness & Conformance Requirements (CR)

- **CR-1 — Conformance corpus.** The decoder MUST pass every file in the official RFC 9639 / xiph FLAC decoder conformance corpus that is within the supported feature set, producing PCM identical to the corpus's reference PCM (or, for streams with a known MD5, matching that MD5).
- **CR-2 — Decoding examples.** The decoder MUST reproduce the exact intermediate and final values of the three worked decoding examples in RFC 9639 Appendix D (STREAMINFO fields, per-sample residuals and reconstructed samples for the illustrated frames, and MD5 verification for Example 2).
- **CR-3 — Round-trip losslessness.** Property-based tests over randomized PCM (varied channel counts, bit depths, sample rates, block sizes, and signal shapes including silence, DC, full-scale, impulses, alternating extremes, white noise, and real audio clips) MUST demonstrate exact `decode(encode(x)) == x` and MD5 agreement.
- **CR-4 — Interop: our-encode → reference-decode.** Files produced by the encoder MUST decode without error on the reference `flac` tool and, where available, on Apple's Core Audio decoder, yielding PCM identical to the input.
- **CR-5 — Interop: reference-encode → our-decode.** Files produced by `flac -0` through `flac -8` (and `flac -A` apodization variants, `flac -e`, `flac -p`, and variable-block-size `flac --lax` where applicable) MUST decode on our decoder to PCM identical to what the reference decoder produces.
- **CR-6 — CRC and MD5 exactness.** CRC-8, CRC-16, and MD5 implementations MUST match known-answer test vectors and the values embedded in reference-produced files.
- **CR-7 — Forbidden-pattern rejection.** The decoder MUST reject (typed error) each forbidden pattern in RFC 9639 Table 1 when encountered where it is illegal.
- **CR-8 — Ratio parity.** On each benchmark corpus, the `.maximum` preset's total encoded size MUST be within the tolerance stated in G3 relative to a pinned `flac -8` build.

---

## 8. Licensing Requirements (LR)

- **LR-1** The package MUST be licensed under **LGPL-3.0-or-later**. A `LICENSE` file containing the LGPL-3.0 text plus the GPL-3.0 text it references MUST be included, and every source file MUST carry a short SPDX header: `// SPDX-License-Identifier: LGPL-3.0-or-later`.
- **LR-2** The implementation MUST be **clean-room from RFC 9639**. Contributors MUST NOT copy code from `libFLAC` or any other existing implementation. Where RFC 9639 code components are used, their Revised BSD License text MUST be preserved as required by the IETF Trust Legal Provisions; Revised BSD is compatible with incorporation into an LGPL work.
- **LR-3** Third-party references consulted for understanding (e.g., `libfoxenflac`, `tuffy/flac-codec`) MUST NOT contribute verbatim code. If any snippet is ever adapted, its license MUST be verified as compatible and attributed.
- **LR-4 (advisory).** LGPL's relinking obligation interacts with SwiftPM's typical **static** linking. Distributing the package as source (the SwiftPM norm) satisfies the "user can relink with a modified library" intent because downstream builds compile from source. Maintainers SHOULD document that a consumer who ships a closed-source app statically linking `SwiftFlac` must either (a) provide a way to relink against a modified `SwiftFlac` (e.g., by keeping the dependency resolvable and rebuildable) or (b) obtain a different arrangement. This is guidance, not legal advice; if a permissive posture or frictionless static linking for closed-source consumers is later desired, MPL-2.0 (file-level weak copyleft, static-link-friendly) is the natural alternative and this requirement should be revisited. The choice of LGPL-3.0 for v1 is intentional and honored throughout this spec.

---

## 9. Interoperability Requirements (IR)

- **IR-1** Output MUST be decodable by the reference `flac` CLI (current stable) and by common players (foobar2000, VLC, Apple Music/Core Audio) for the supported feature set.
- **IR-2** The encoder MUST default to the streamable subset for sample rates ≤ 48 kHz so that output plays on constrained/hardware decoders.
- **IR-3** VORBIS_COMMENT field names MUST be treated case-insensitively and constrained to printable ASCII excluding `=`; the vendor string and field lengths MUST be little-endian, per the format's single-endianness exception.
- **IR-4** The decoder MUST tolerate, without error, streams that legally exercise rarely used but valid features: multiple PADDING blocks, PICTURE-by-URI, placeholder seek points, all-zero MD5 (unknown), zero total-samples (unknown), and reserved metadata block types.
- **IR-5** Seek tables the encoder writes MUST use byte offsets relative to the first frame header (not the file start), sample numbers in ascending unique order, and place any placeholder points only at the end, exactly as RFC 9639 §8.5 requires, so that other tools can consume them.

---

*End of Part I. Part II specifies the FLAC bitstream normatively, at the level of detail required to implement encode and decode without consulting any other document.*

---

# Part II — FLAC Format Reference (Normative, per RFC 9639)

This part restates the FLAC bitstream in implementation-ready form. It is faithful to RFC 9639; where the RFC gives a table, it is reproduced with exact bit widths. An engineer implementing Parts IV–V needs no other reference for the native container. Section numbers in parentheses (e.g., "RFC §9.1.1") point at RFC 9639 for provenance.

## 10. Bitstream Conventions

1. **Endianness.** Every fixed-width integer is unsigned or signed big-endian, **except** the length fields of a VORBIS_COMMENT block, which are unsigned little-endian. This is the format's only endianness exception and exists for commonality with Vorbis. (RFC §5)
2. **Signedness.** All numbers are unsigned except: linear-predictor coefficients, the linear-prediction shift, and numbers that directly represent audio samples — these are signed two's complement. (RFC §5)
3. **Bit order.** Bits are packed most-significant-bit-first within each byte. The reader and writer are MSB-first (see §27).
4. **Unary coding.** A value `q` is `q` zero bits followed by one `1` bit. The value 5 is `0b000001`. This convention (zeros-then-one, not ones-then-zero) is deliberate: it prevents a run that could imitate the frame sync. (RFC §5)
5. **Arithmetic shifts.** All shifts the spec calls for are arithmetic (sign-propagating for right shifts on signed values). (RFC §2)
6. **Sample representation.** The coding methods assume signed samples centered on zero. Unsigned input MUST be converted to signed (copy to a wider signed integer, subtract half the unsigned range) before encoding. (RFC §1, §5)

## 11. File Layout (RFC §6)

A native FLAC stream is:

```
"fLaC"                              4 bytes, = 0x66 0x4C 0x61 0x43
METADATA_BLOCK (STREAMINFO)         mandatory, MUST be first
METADATA_BLOCK ...                  zero or more, any order
FRAME ...                           one or more audio frames
```

The `fLaC` marker (`0x664C6143`) opens the stream. Exactly one STREAMINFO block MUST appear and MUST be first. Any number of other metadata blocks MAY follow in any order. Audio frames follow the last metadata block. FLAC defines 127 kinds of metadata block; 7 are currently assigned. Each frame is independently decodable and byte-aligned at its start, which is what makes seeking and mid-stream pickup possible.

## 12. Metadata Blocks (RFC §8)

### 12.1 Metadata block header (RFC §8.1)

Every metadata block begins with a 4-byte header:

| Field | Width | Meaning |
|---|---|---|
| Last-block flag | `u(1)` | 1 if this is the final metadata block before frames; else 0 |
| Block type | `u(7)` | Type code, 0–126; **127 is forbidden** (would collide with a frame sync) |
| Body length | `u(24)` | Size of the block body in bytes, excluding this 4-byte header |

**Table 2 — Metadata block types (RFC §8.1):**

| Value | Type |
|---|---|
| 0 | Streaminfo |
| 1 | Padding |
| 2 | Application |
| 3 | Seek table |
| 4 | Vorbis comment |
| 5 | Cuesheet |
| 6 | Picture |
| 7–126 | Reserved |
| 127 | **Forbidden** |

### 12.2 STREAMINFO (RFC §8.2)

The mandatory first block, 34 bytes of body:

**Table 3 — STREAMINFO body, in order:**

| Field | Width | Meaning |
|---|---|---|
| Min block size | `u(16)` | Minimum block size in samples used in the stream (excludes the last block). MUST be ≥ 16. |
| Max block size | `u(16)` | Maximum block size in samples. MUST be ≤ 65535 and ≥ min. |
| Min frame size | `u(24)` | Minimum frame size in bytes; 0 = unknown. |
| Max frame size | `u(24)` | Maximum frame size in bytes; 0 = unknown. |
| Sample rate | `u(20)` | Sample rate in Hz. MUST be non-zero for audio (0 allowed for non-audio). |
| Channels − 1 | `u(3)` | Channel count minus one (1–8 channels). |
| Bits per sample − 1 | `u(5)` | Bit depth minus one (4–32 bits). |
| Total samples | `u(36)` | Total interchannel samples; 0 = unknown. |
| MD5 | `u(128)` | MD5 of the unencoded audio (see §17.3); all-zero = unknown. |

Constraints: min and max block size both in 16–65535 and min ≤ max. If min == max, the stream is fixed-block-size (the "excludes last block" rule is why equality still means fixed). For a variable-block-size stream, the *actual* extremes MAY be tighter than the declared bounds, because the encoder writes STREAMINFO before seeing all audio. (RFC §8.2)

### 12.3 PADDING (RFC §8.3)

Body is `n` zero bits, `n` a multiple of 8, possibly zero; `n = 8 × header_length`. Padding lets tools reserve space so later metadata edits overwrite padding instead of rewriting the file. Multiple PADDING blocks are allowed.

### 12.4 APPLICATION (RFC §8.4)

| Field | Width | Meaning |
|---|---|---|
| Application ID | `u(32)` | IANA-registered application identifier |
| Application data | `u(n)` | `n = 8 × header_length − 32`; opaque to this codec |

### 12.5 SEEK TABLE (RFC §8.5)

Body is zero or more 18-byte seek points; point count = body_length / 18.

**Table 7 — Seek point:**

| Field | Width | Meaning |
|---|---|---|
| Sample number | `u(64)` | First sample of the target frame, or `0xFFFFFFFFFFFFFFFF` for a placeholder |
| Byte offset | `u(64)` | Offset from the first byte of the **first frame header** to the first byte of the target frame's header |
| Frame samples | `u(16)` | Number of samples in the target frame |

Rules: at most one SEEKTABLE per stream; points sorted ascending by sample number; unique by sample number except placeholders; all placeholders MUST be at the end; offsets are those of the *unmuxed* stream and MUST NOT be rewritten on muxing. (RFC §8.5.1)

### 12.6 VORBIS_COMMENT (RFC §8.6)

The only block with little-endian length fields.

```
u(32) LE   vendor length in bytes
u(8)[·]    vendor string, UTF-8, not null-terminated
u(32) LE   field count
repeat field count times:
  u(32) LE   field length in bytes
  u(8)[·]    field, UTF-8, "NAME=value", not null-terminated
```

Field name: printable ASCII U+0020–U+007E excluding U+003D (`=`); compared case-insensitively. Field value: any UTF-8. At most one VORBIS_COMMENT block per stream. One standard field name is defined — `WAVEFORMATEXTENSIBLE_CHANNEL_MASK` — used to declare non-default channel layouts; its presence makes a stream non-streamable (the mask is not in each frame header). (RFC §8.6, §8.6.2)

### 12.7 CUESHEET (RFC §8.7)

Read-only in v1. Body:

| Field | Width | Meaning |
|---|---|---|
| Catalog number | `u(128×8)` | ASCII 0x20–0x7E, right-padded with 0x00 |
| Lead-in samples | `u(64)` | CD-DA lead-in; else 0 |
| Is CD-DA | `u(1)` | 1 if CD-DA |
| Reserved | `u(7 + 258×8)` | All zero |
| Track count | `u(8)` | ≥ 1 (includes lead-out) |
| Tracks | · | `track_count` cuesheet-track structures |

Each cuesheet track: `u(64)` track offset, `u(8)` number, `u(12×8)` ISRC, `u(1)` type, `u(1)` pre-emphasis, `u(6 + 13×8)` reserved-zero, `u(8)` index-point count, then that many index points (`u(64)` offset, `u(8)` number, `u(3×8)` reserved-zero). (RFC §8.7.1)

### 12.8 PICTURE (RFC §8.8)

| Field | Width | Meaning |
|---|---|---|
| Picture type | `u(32)` | Per Table 13 (3 = front cover) |
| Media-type length | `u(32)` | Bytes |
| Media type | `u(n×8)` | ASCII 0x20–0x7E; the literal `-->` means the data field holds a URI |
| Description length | `u(32)` | Bytes |
| Description | `u(n×8)` | UTF-8 |
| Width | `u(32)` | Pixels (informational) |
| Height | `u(32)` | Pixels (informational) |
| Color depth | `u(32)` | Bits per pixel (informational) |
| Colors used | `u(32)` | For indexed images; 0 otherwise |
| Data length | `u(32)` | Bytes |
| Data | `u(n×8)` | Image bytes, or a URI if media type is `-->` |

Picture types 0–20 are defined (0 Other, 1 32×32 PNG icon, 2 general icon, 3 front cover, 4 back cover, …, 17 "A bright colored fish" — a historical ID3v2 curiosity, discouraged). At most one each of types 1 and 2. Total block size cannot exceed the 24-bit header limit (16 MiB). Height/width/depth/colors are informational and MUST NOT drive decoding. (RFC §8.8)

## 13. Frame Header (RFC §9.1)

Every frame starts on a byte boundary. Layout:

```
u(15)  sync code = 0b111111111111100
u(1)   blocking strategy: 0 = fixed block size, 1 = variable block size
u(4)   block size bits        (Table 14)
u(4)   sample rate bits       (Table 15)
u(4)   channels bits          (Table 16)
u(3)   bit depth bits         (Table 17)
u(1)   reserved, MUST be 0
· · ·  coded number           (extended UTF-8; Table 18)
[· · ·] uncommon block size   (if block size bits = 0b0110/0b0111)
[· · ·] uncommon sample rate  (if sample rate bits = 0b1100/0b1101/0b1110)
u(8)   CRC-8 of everything above, from the sync code
```

Because the sync is 15 bits and the blocking-strategy bit is the 16th, the first two bytes of any frame are `0xFFF8` (fixed) or `0xFFF9` (variable). A decoder that knows the blocking strategy can include that 16th bit when scanning for a frame start to cut false positives. The sync code itself never appears mid-frame by construction of the unary coding, but a decoder MUST still confirm a candidate sync by parsing the header and validating CRC-8. (RFC §9.1)

### 13.1 Block size bits (RFC §9.1.1)

**Table 14** (`v` = the 4-bit value):

| Value | Block size |
|---|---|
| 0b0000 | Reserved |
| 0b0001 | 192 |
| 0b0010–0b0101 | 144 × 2ᵛ → 576, 1152, 2304, 4608 |
| 0b0110 | Uncommon block size − 1, stored later as `u(8)` |
| 0b0111 | Uncommon block size − 1, stored later as `u(16)` |
| 0b1000–0b1111 | 2ᵛ → 256, 512, 1024, 2048, 4096, 8192, 16384, 32768 |

### 13.2 Sample rate bits (RFC §9.1.2)

**Table 15:**

| Value | Sample rate |
|---|---|
| 0b0000 | Only in STREAMINFO (frame does not carry it) |
| 0b0001 | 88.2 kHz |
| 0b0010 | 176.4 kHz |
| 0b0011 | 192 kHz |
| 0b0100 | 8 kHz |
| 0b0101 | 16 kHz |
| 0b0110 | 22.05 kHz |
| 0b0111 | 24 kHz |
| 0b1000 | 32 kHz |
| 0b1001 | 44.1 kHz |
| 0b1010 | 48 kHz |
| 0b1011 | 96 kHz |
| 0b1100 | Uncommon, kHz, stored later as `u(8)` |
| 0b1101 | Uncommon, Hz, stored later as `u(16)` |
| 0b1110 | Uncommon, Hz÷10, stored later as `u(16)` |
| 0b1111 | **Forbidden** |

### 13.3 Channels bits (RFC §9.1.3)

**Table 16:**

| Value | Channels / decorrelation |
|---|---|
| 0b0000 | 1 — mono |
| 0b0001 | 2 — L, R (independent) |
| 0b0010 | 3 — L, R, C |
| 0b0011 | 4 — FL, FR, BL, BR |
| 0b0100 | 5 |
| 0b0101 | 6 |
| 0b0110 | 7 |
| 0b0111 | 8 |
| 0b1000 | 2 — **left-side** stereo (subframe 0 = left, subframe 1 = side) |
| 0b1001 | 2 — **side-right** stereo (subframe 0 = side, subframe 1 = right) |
| 0b1010 | 2 — **mid-side** stereo (subframe 0 = mid, subframe 1 = side) |
| 0b1011–0b1111 | Reserved |

For 0b0010–0b0111 the channels bits give the actual channel count and a default speaker layout; a `WAVEFORMATEXTENSIBLE_CHANNEL_MASK` tag can override the layout (but not the count) at the cost of streamability.

### 13.4 Bit depth bits (RFC §9.1.4)

**Table 17** (followed by the reserved 0 bit):

| Value | Bit depth |
|---|---|
| 0b000 | Only in STREAMINFO |
| 0b001 | 8 |
| 0b010 | 12 |
| 0b011 | Reserved |
| 0b100 | 16 |
| 0b101 | 20 |
| 0b110 | 24 |
| 0b111 | 32 |

### 13.5 Coded number (RFC §9.1.5)

Following the reserved bit is the coded number: the first sample's number (variable-block-size streams) or the frame number (fixed-block-size streams). It uses a UTF-8-like variable-length code **extended** to a maximum of 36 bits unencoded / 7 bytes encoded. Frame numbers additionally MUST fit 31 bits / 6 bytes.

**Table 18 — extended-UTF-8 ranges:**

| Value range (hex) | Octet sequence (binary) |
|---|---|
| 0000 0000 0000 – 0000 0000 007F | `0xxxxxxx` |
| 0000 0000 0080 – 0000 0000 07FF | `110xxxxx 10xxxxxx` |
| 0000 0000 0800 – 0000 0000 FFFF | `1110xxxx 10xxxxxx 10xxxxxx` |
| 0000 0001 0000 – 0000 001F FFFF | `11110xxx 10xxxxxx 10xxxxxx 10xxxxxx` |
| 0000 0020 0000 – 0000 03FF FFFF | `111110xx 10xxxxxx 10xxxxxx 10xxxxxx 10xxxxxx` |
| 0000 0400 0000 – 0000 7FFF FFFF | `1111110x 10xxxxxx …×5` |
| 0000 8000 0000 – 000F FFFF FFFF | `11111110 10xxxxxx …×6` |

The `x` bits carry the value, most-significant first, split across the continuation bytes exactly as standard UTF-8 does for code points, but with the extended 7-byte row. A frame number MUST equal the count of preceding frames; a sample number MUST equal the count of preceding samples. Streams violating this are not reliably seekable, and a decoder that trusts a non-increasing coded number during seek is vulnerable — validate. (RFC §9.1.5)

### 13.6 Uncommon block size / sample rate (RFC §9.1.6–§9.1.7)

If block size bits were 0b0110/0b0111, `block_size − 1` follows the coded number as `u(8)` or `u(16)` big-endian. The value 65535 (block size 65536) is forbidden — it cannot be represented in STREAMINFO's `u(16)`. Values 0–14 (block sizes 1–15) are legal **only** for the last frame. If sample rate bits were 0b1100/0b1101/0b1110, the sample rate follows (after any uncommon block size) as `u(8)` kHz, `u(16)` Hz, or `u(16)` Hz÷10.

### 13.7 Frame header CRC (RFC §9.1.8)

An 8-bit CRC ends the header. Initial value 0, polynomial x⁸ + x² + x¹ + x⁰ (i.e., `0x07`). It covers the entire header up to but excluding the CRC byte, including the sync code. See §17.1.

## 14. Subframes (RFC §9.2)

After the header come `channel_count` subframes, in order. Subframes are bitstreams, not byte-aligned; only the first subframe starts on a byte boundary. The subframe's audio precision is the frame's bit depth minus that subframe's wasted bits, **plus one** if the subframe is a side channel (the difference can need one extra bit). (RFC §9.2, §9.2.3, §4.2)

### 14.1 Subframe header (RFC §9.2.1)

```
u(1)   MUST be 0
u(6)   subframe type   (Table 19)
u(1)   wasted-bits flag
[· · ] if flag = 1: (wasted_bits − 1) in unary
```

**Table 19 — subframe type** (`v` = 6-bit value):

| Value | Type |
|---|---|
| 0b000000 | Constant |
| 0b000001 | Verbatim |
| 0b000010–0b000111 | Reserved |
| 0b001000–0b001100 | Fixed predictor, order v − 8 (0, 1, 2, 3, 4) |
| 0b001101–0b011111 | Reserved |
| 0b100000–0b111111 | Linear predictor, order v − 31 (1 through 32) |

### 14.2 Wasted bits (RFC §9.2.2)

If the flag is 1, the count of wasted bits `k` minus one follows in unary (k = 3 → `0b001`). Wasted bits are trailing zero LSBs present because the source was padded (e.g., 14-bit audio stored in 16-bit containers). The encoder codes the subframe at reduced precision; the decoder MUST left-shift each decoded sample by `k` **before** channel decorrelation reversal. `k` MAY differ per subframe and per frame; if it varies within a subframe, the subframe MUST use the smallest `k` present (else non-zero bits would be lost). The resulting subframe bit depth MUST remain > 0. (RFC §9.2.2)

### 14.3 CONSTANT subframe (RFC §9.2.3)

A single sample, `s(subframe_bit_depth)`, big-endian two's complement. Used for digital silence / pure DC. On decode, every sample in the subblock equals that value.

### 14.4 VERBATIM subframe (RFC §9.2.4)

`block_size` samples, each `s(subframe_bit_depth)`, in order, unencoded. The lossless fallback for incompressible or pathological blocks.

### 14.5 FIXED predictor subframe (RFC §9.2.5)

```
s(subframe_bit_depth × order)   warm-up samples (order of them)
Coded residual                  (§15)
```

**Table 20 — fixed predictors** (prediction of sample `a(n)`):

| Order | Prediction |
|---|---|
| 0 | 0 |
| 1 | a(n−1) |
| 2 | 2·a(n−1) − a(n−2) |
| 3 | 3·a(n−1) − 3·a(n−2) + a(n−3) |
| 4 | 4·a(n−1) − 6·a(n−2) + 4·a(n−3) − a(n−4) |

These are successive discrete derivatives (order 1 is DPCM; higher orders fit low-degree polynomials to recent samples). No coefficients are stored — the order (in the subframe header) fully determines the predictor. To encode: subtract the prediction from each sample (after the `order` warm-ups) and send the residual to the Rice coder. To decode: recover each residual, add the prediction from already-decoded samples. Order 0 differs from VERBATIM in that order 0 runs samples through the residual coder, whereas VERBATIM stores them raw. (RFC §9.2.5)

### 14.6 LPC subframe (RFC §9.2.6)

```
s(subframe_bit_depth × order)   warm-up samples (order of them)
u(4)                            (coefficient precision in bits) − 1;  0b1111 FORBIDDEN
s(5)                            prediction right shift;  MUST be ≥ 0
s(precision × order)            predictor coefficients, big-endian two's complement
Coded residual                  (§15)
```

The predictor is up to 32 coefficients plus a shift. A prediction is `(Σ coeff[j] × past_sample[j]) >> shift`, using arithmetic shift. **Coefficient order is reverse chronological:** `coeff[0]` multiplies the most recent past sample `a(n−1)`, `coeff[1]` multiplies `a(n−2)`, and so on. Coefficient precision is 1–15 bits (the value `0b1111` in the `u(4)` precision-minus-one field is forbidden, capping precision at 15). The shift is a 5-bit signed field constrained non-negative, so it lies in 0–15 in practice. (RFC §5 Table 1, §9.2.6, Appendix B.4)

## 15. Coded Residual (RFC §9.2.7)

```
u(2)   coding method:  0b00 = 4-bit Rice params, 0b01 = 5-bit params, 0b10/0b11 reserved
u(4)   partition order p
repeat 2^p times: one partition
```

Partition sample counts: the first partition holds `(block_size >> p) − predictor_order` residual samples; every other partition holds `(block_size >> p)`. Constraints: `block_size` MUST be evenly divisible by `2^p` (so odd block sizes force p = 0), and `(block_size >> p)` MUST exceed `predictor_order` (so, e.g., block size 4096 with order 4 caps p at 9). (RFC §9.2.7)

### 15.1 Partition parameter and escape (RFC §9.2.7, §9.2.7.1)

Each partition begins with the Rice parameter: 4 bits (method 0b00) or 5 bits (method 0b01). The all-ones value (`0b1111` or `0b11111`) is an **escape**, not a parameter. On escape, the partition is raw: 5 bits give the per-sample bit width `b` (0–31), then each residual is `s(b)`. `b = 0` means every residual in the partition is zero and no further bits are stored. (RFC §9.2.7.1)

### 15.2 Rice code (RFC §9.2.7.2)

Non-escaped partitions store each residual as a Rice code word:

1. **Fold (zigzag):** map signed residual `r` to unsigned `u`. `r ≥ 0 → u = 2r`; `r < 0 → u = −2r − 1`.
2. **Split:** with Rice parameter `m`, the low `m` bits of `u` are the binary tail; `q = u >> m` is the quotient.
3. **Emit:** `q` as unary (`q` zeros then a `1`), then the `m`-bit tail.

Example (RFC's): folded value 38 = `0b100110`, m = 3. Quotient `0b100` = 4 → unary `0b00001`; tail `0b110`. Code word `0b00001110`.

To decode: count zeros to the terminating one → `q`; read `m` bits → tail; `u = (q << m) | tail`; unfold `u → r`: even `u → r = u >> 1`; odd `u → r = ~(u >> 1)` (equivalently `−((u + 1) >> 1)`), with two's-complement negatives on the host. (RFC §9.2.7.2)

### 15.3 Residual value limit (RFC §9.2.7.3)

All residual values MUST be representable in signed 32-bit **excluding** the most-negative value; i.e., `|r| < 2³¹`. This lets decoders use `Int32` for residuals and avoids the un-negatable `Int32.min`. If, for a subframe, no predictor keeps every residual in range, the encoder MUST emit VERBATIM. Appendix A gives the conditions under which residuals are implicitly in range, so the check is often unnecessary. (RFC §9.2.7.3)

## 16. Frame Footer (RFC §9.3)

After the last subframe, zero bits pad to the next byte boundary, then a 16-bit CRC: initial 0, polynomial x¹⁶ + x¹⁵ + x² + x⁰ (i.e., `0x8005`). It covers the whole frame including the sync code and excluding the CRC itself. See §17.2.

## 17. CRC and MD5

### 17.1 CRC-8 (frame header)

Width 8, polynomial `0x07` (x⁸ + x² + x¹ + 1), init `0x00`, no reflection, no final XOR. Precompute a 256-entry table; process header bytes MSB-first. Covers the header bytes preceding the CRC-8, inclusive of the sync. (RFC §9.1.8)

### 17.2 CRC-16 (frame footer)

Width 16, polynomial `0x8005` (x¹⁶ + x¹⁵ + x² + 1), init `0x0000`, no reflection, no final XOR. Precompute a 256-entry table; process all frame bytes (the frame is byte-aligned before the footer) MSB-first. Covers the whole frame including sync, excluding the CRC-16. (RFC §9.3)

### 17.3 MD5 (STREAMINFO integrity)

The MD5 (RFC 1321) is computed over **all samples of all channels interleaved**, in **signed little-endian** form, each sample byte-aligned. Interleaving is per-sample: ch0 sample0, ch1 sample0, ch0 sample1, … If the bit depth is not a whole number of bytes, each sample is sign-extended to the next whole byte before hashing. Example (2ch, 6-bit): each 6-bit sample sign-extends to 8 bits; bytes are laid `S0ch0 S0ch1 S1ch0 …`. Example (1ch, 12-bit): each sample occupies 2 little-endian bytes with 4 sign-extension bits. The MD5 is over the *original* PCM, not the compressed data, so encoder and decoder compute it identically and it detects silent corruption even in a structurally valid stream. (RFC §8.2)

## 18. The Streamable Subset (RFC §7)

A stream is in the streamable subset — decodable mid-stream by a seekless decoder and friendly to hardware — iff **all** of these hold:

1. Frame-header sample rate bits are `0b0001`–`0b1110` (never defer sample rate to STREAMINFO).
2. Frame-header bit depth bits are `0b001`–`0b111` (never defer bit depth to STREAMINFO).
3. Maximum block size ≤ 16384.
4. For sample rates ≤ 48000 Hz, maximum block size ≤ 4608.
5. For LPC subframes at sample rates ≤ 48000 Hz, predictor order ≤ 12 (subframe type bits MUST NOT be `0b101100`–`0b111111`).
6. Rice partition order ≤ 8.
7. Channel ordering is one of the defined layouts (no `WAVEFORMATEXTENSIBLE_CHANNEL_MASK` needed).

The reference `flac` tool emits subset streams by default for CD audio. `SwiftFlac`'s subset mode (FR-24) enforces all seven and is the default for ≤ 48 kHz. (RFC §7)

### 18.1 Forbidden patterns (RFC §5, Table 1)

A conformant stream never contains, and the decoder MUST reject where illegal:

- Metadata block type 127.
- Min or max block size < 16 in STREAMINFO.
- Sample rate bits `0b1111`.
- Uncommon block size 65536 (stored value 65535).
- Predictor coefficient precision bits `0b1111`.
- Negative predictor right shift.

*End of Part II. Part III turns this into an architecture: modules, boundaries, the public API, and the shape of the decoder and encoder.*

---

# Part III — Architecture & Design

## 19. Package Structure

`SwiftFlac` is a single SwiftPM package with layered targets. The dependency direction is strictly downward; nothing lower may import anything higher.

```
SwiftFlac/
├── Package.swift
├── LICENSE                         # LGPL-3.0 + referenced GPL-3.0
├── README.md
├── Sources/
│   ├── FLACPrimitives/            # Layer 0: bit I/O, CRC, MD5, Rice. No Foundation.
│   │   ├── BitReader.swift
│   │   ├── BitWriter.swift
│   │   ├── CRC8.swift
│   │   ├── CRC16.swift
│   │   ├── MD5.swift
│   │   ├── RiceCoding.swift
│   │   ├── ByteSource.swift        # protocols for pull/seek over bytes
│   │   └── ByteSink.swift
│   ├── FLACModel/                 # Layer 1: value types for every format entity. No Foundation.
│   │   ├── StreamInfo.swift
│   │   ├── MetadataBlock.swift     # enum over all block kinds
│   │   ├── SeekTable.swift
│   │   ├── VorbisComment.swift
│   │   ├── Picture.swift
│   │   ├── CueSheet.swift
│   │   ├── FrameHeader.swift
│   │   ├── Subframe.swift          # enum: constant/verbatim/fixed/lpc (parsed form)
│   │   ├── ChannelAssignment.swift
│   │   └── FLACError.swift
│   ├── FLACDecoder/               # Layer 2a. Depends on Primitives + Model.
│   │   ├── StreamDecoder.swift
│   │   ├── MetadataReader.swift
│   │   ├── FrameReader.swift
│   │   ├── SubframeReader.swift
│   │   ├── Decorrelation.swift
│   │   └── SeekEngine.swift
│   ├── FLACEncoder/               # Layer 2b. Depends on Primitives + Model.
│   │   ├── StreamEncoder.swift
│   │   ├── MetadataWriter.swift
│   │   ├── FrameEncoder.swift
│   │   ├── SubframeEncoder.swift
│   │   ├── Predictors.swift        # fixed-predictor evaluation
│   │   ├── LinearPrediction.swift  # window, autocorr, Levinson, quantize
│   │   ├── Apodization.swift
│   │   ├── RicePartitioning.swift
│   │   ├── StereoDecorrelation.swift
│   │   └── EncodeOptions.swift
│   └── FLACIO/                    # Layer 3 (optional). Foundation file helpers.
│       ├── FileByteSource.swift
│       ├── FileByteSink.swift
│       └── URLConvenience.swift
└── Tests/
    ├── FLACPrimitivesTests/
    ├── FLACModelTests/
    ├── FLACDecoderTests/
    ├── FLACEncoderTests/
    ├── FLACRoundTripTests/
    ├── FLACConformanceTests/
    ├── FLACInteropTests/           # gated on a `flac` binary being present
    └── Fixtures/                   # RFC Appendix D vectors, conformance corpus pointer
```

`Package.swift` declares two products: `FLAC` (umbrella: re-exports Decoder + Encoder + Model + Primitives) and `FLACIO` (the Foundation helpers). Targets set `swiftLanguageModes: [.v6]` and enable `.enableUpcomingFeature("StrictConcurrency")` (redundant under v6 but explicit). No target has external package dependencies.

## 20. Module Boundaries & Dependency Rules

- **FLACPrimitives** (Layer 0) — pure algorithms over bytes and bits. Imports nothing but the stdlib. Contains no FLAC-format knowledge beyond the CRC/MD5/Rice primitives the format mandates. Reusable in isolation.
- **FLACModel** (Layer 1) — the typed representation of every format entity, plus `FLACError`. Imports nothing but the stdlib. No I/O. Value types only.
- **FLACDecoder** (Layer 2a) and **FLACEncoder** (Layer 2b) — the codecs. Import Primitives + Model. They do not import each other; a shared need migrates down to Primitives or Model. Neither imports Foundation.
- **FLACIO** (Layer 3) — the only target permitted to import Foundation. Provides `ByteSource`/`ByteSink` conformances backed by files and `URL` conveniences. Optional: an app that supplies its own byte plumbing never links Foundation through this package.

**Enforced invariants (CI, §49):**
- No `import Foundation` outside `FLACIO`.
- No `import FLACEncoder` inside `FLACDecoder` and vice versa.
- No `Hasher`, `Date()`, `UUID()`, `arc4random`, or unordered-set iteration feeding encoded bytes.
- Every source file begins with the SPDX header.

## 21. Public API Design

The API is small, value-typed, streaming-first, and `Sendable`-clean. Two entry points dominate: `FLACStreamEncoder` and `FLACStreamDecoder`. Byte movement is abstracted so the codec never assumes files.

### 21.1 Byte plumbing

```swift
public protocol ByteSink {
    mutating func write(_ bytes: UnsafeRawBufferPointer) throws
}

public protocol ByteSource {
    /// Fill up to buffer.count bytes; return count read (0 = EOF). Partial reads allowed.
    mutating func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int
}

/// A ByteSource that can also seek, required for seek-table-accelerated decoding.
public protocol SeekableByteSource: ByteSource {
    var length: Int64 { get }
    mutating func seek(toByteOffset offset: Int64) throws
    var byteOffset: Int64 { get }
}
```

`FLACIO` provides `FileByteSource: SeekableByteSource` and `FileByteSink: ByteSink`. An in-memory `[UInt8]`-backed pair lives in `FLACPrimitives` for tests and small payloads.

### 21.2 Stream description and PCM exchange

```swift
public struct FLACStreamFormat: Sendable, Hashable {
    public var sampleRate: Int        // 1 ... 1_048_575
    public var channelCount: Int      // 1 ... 8
    public var bitDepth: Int          // 4 ... 32
}

/// A block of interchannel PCM in planar (per-channel) Int32 storage.
/// Samples are sign-valid in [-(2^(bitDepth-1)), 2^(bitDepth-1) - 1].
public struct PCMBlock: Sendable {
    public var format: FLACStreamFormat
    public var channels: [[Int32]]    // channels.count == channelCount; equal lengths
    public var frameCount: Int { channels.first?.count ?? 0 }
}
```

Planar `Int32` is the interchange type end to end. It is wide enough for every supported depth (including 32-bit and side channels' extra bit needs only transient headroom in `Int64` accumulators, never in the exchange type), and planar layout matches how subframes are coded (one channel at a time), avoiding interleave churn in the hot path. Callers holding interleaved buffers convert at the boundary.

### 21.3 Encoder API

```swift
public struct FLACEncodeOptions: Sendable {
    public enum Preset: Sendable { case fastest, fast, `default`, high, maximum }

    public var preset: Preset = .default
    public var blockSize: Int = 4096
    public var forceSubset: Bool? = nil       // nil = auto (subset when rate ≤ 48 kHz)

    // Fine overrides (nil = derive from preset):
    public var maxLPCOrder: Int? = nil        // 0 disables LPC (fixed-only)
    public var apodization: [Apodization]? = nil
    public var exhaustiveModelSearch: Bool? = nil
    public var qlpCoeffPrecision: Int? = nil  // nil = adaptive
    public var exhaustivePrecisionSearch: Bool? = nil
    public var maxRicePartitionOrder: Int? = nil
    public var use5BitRiceParametersWhenSmaller: Bool = true
    public var evaluateStereoDecorrelation: Bool = true

    // Metadata & structure:
    public var seekTable: SeekTablePlan? = .everySeconds(10)
    public var vorbisComment: VorbisComment? = nil
    public var pictures: [Picture] = []
    public var paddingBytes: Int = 8192
    public var computeMD5: Bool = true

    // Parallelism:
    public var frameParallelism: Int = 1      // 1 = serial; >1 = encode N frames concurrently
}

public enum SeekTablePlan: Sendable {
    case none
    case everySeconds(Double)
    case everyNSamples(Int)
    case pointCount(Int)                       // evenly spaced
    case explicit([Int64])                     // sample numbers
}

public struct FLACStreamEncoder {
    public init(format: FLACStreamFormat, options: FLACEncodeOptions) throws

    /// Push a block of interchannel PCM. May emit zero or more frames to the sink.
    public mutating func encode(_ block: PCMBlock, to sink: inout some ByteSink) throws

    /// Flush the final (possibly short) block, backfill STREAMINFO and the seek table.
    /// Requires a seekable sink OR a two-pass buffer; see §38.
    public mutating func finish(to sink: inout some ByteSink) throws

    /// Convenience: encode an entire in-memory signal in one call.
    public static func encode(_ pcm: PCMBlock,
                              options: FLACEncodeOptions,
                              to sink: inout some ByteSink) throws
}
```

### 21.4 Decoder API

```swift
public struct FLACStreamDecoder {
    public init(source: consuming some ByteSource) throws     // reads & parses metadata eagerly
    public var streamInfo: StreamInfo { get }
    public var metadata: [MetadataBlock] { get }

    /// Decode the next frame; returns nil at end of stream.
    public mutating func nextBlock() throws -> PCMBlock?

    /// True once the whole stream has been decoded and (if requested) MD5 verified.
    public var isAtEnd: Bool { get }

    /// If STREAMINFO carried an MD5 and the stream was fully decoded, whether it matched.
    public var md5Verified: Bool? { get }
}

public struct FLACSeekableDecoder {
    public init(source: consuming some SeekableByteSource) throws
    public var streamInfo: StreamInfo { get }
    public var metadata: [MetadataBlock] { get }

    /// Position so the next nextBlock() returns audio containing `sample`.
    /// Uses the seek table if present; otherwise bisects on the coded number.
    public mutating func seek(toSample sample: Int64) throws
    public mutating func nextBlock() throws -> PCMBlock?
}
```

### 21.5 Error surface

```swift
public enum FLACError: Error, Sendable, Equatable {
    case notFLAC                                   // missing fLaC signature
    case truncated(expected: Int, got: Int)
    case forbiddenPattern(String)                  // maps to §18.1 items
    case reservedValue(field: String, value: Int)
    case crcMismatch(kind: CRCKind)                // .header8 / .footer16
    case md5Mismatch
    case unsupported(String)                       // e.g., feature past v1 scope in strict mode
    case invalidStreamInfo(String)
    case invalidFrameHeader(String)
    case invalidSubframe(String)
    case residualOutOfRange
    case inputOutOfRange(String)                   // encoder: sample exceeds declared bit depth
    case seekOutOfRange
    case ioFailure(underlying: String)
    public enum CRCKind: Sendable { case header8, footer16 }
}
```

Every `throw` in the package uses one of these; there is no `fatalError` on data-dependent paths (see §25.4, §48).

## 22. Core Primitive Design

### 22.1 BitReader

MSB-first reader over a `ByteSource` with an internal byte buffer and a 64-bit accumulator. Operations: `readBit() -> UInt`, `readBits(_ n: Int) -> UInt64` (n ≤ 57 per call so the accumulator never needs a refill mid-read; larger reads compose), `readUnary() -> UInt` (count zeros to the terminating one), `readSignExtended(_ n: Int) -> Int32`/`Int64`, `alignToByte()`, and `readBytes(_ n:)`. It tracks a running `bitPosition` for seek-table offset math and exposes `bytesConsumed`. A crucial detail: reading must be branch-lean; the accumulator refill happens in a cold path. The reader supports snapshotting position so a candidate frame sync can be rejected and retried.

### 22.2 BitWriter

MSB-first writer accumulating into a growable byte buffer (or streaming to a `ByteSink` at byte-aligned checkpoints). Operations: `writeBit`, `writeBits(_ value: UInt64, _ n: Int)`, `writeUnary(_ q: UInt)`, `writeSigned(_ value: Int64, _ n: Int)` (two's-complement truncation to n bits), `alignToByte()` (zero-fill), and `writtenBitCount`. The writer must produce exactly the same bytes regardless of chunking (NFR-3). For CRC coverage, the writer can expose the byte-aligned frame buffer so the encoder computes CRC-16 over it before appending the footer.

### 22.3 CRC-8 / CRC-16

Table-driven, computed at type initialization from the polynomials in §17. Both process bytes MSB-first with no reflection and no final XOR. The frame encoder computes CRC-8 over the header buffer (excluding the CRC byte) and CRC-16 over the whole byte-aligned frame (excluding the footer). The decoder recomputes both and compares.

### 22.4 MD5

A from-scratch MD5 (RFC 1321) so `FLACPrimitives` needs no `Foundation`/`Crypto`. Streaming API: `update(_ bytes:)`, `finalize() -> (UInt8, ..., 16 bytes)`. The encoder feeds it the interleaved little-endian sign-extended PCM as each block arrives (§17.3); the decoder feeds it decoded audio when MD5 verification is requested. MD5 is used solely as the format's integrity check, not as a security primitive.

### 22.5 Numerical strategy

Residuals are `Int32` by the format's guarantee (§15.3). Predictions and autocorrelation use `Int64` (fixed predictors, LPC residual formation) or `Double` (autocorrelation, Levinson-Durbin) per Appendix A. In debug builds, all arithmetic uses checked operators and traps on overflow, catching sizing mistakes in tests. In release hot paths, arithmetic that Appendix A proves cannot overflow uses ordinary operators; anything not proven safe uses `&+`/`&*` only where wraparound is provably impossible for in-range inputs, or checked operators otherwise. No `Int32.min` residual can occur (excluded by §15.3), so `abs()` is always safe on residuals.

## 23. Decoder Design

The decoder is a straight-line reversal of the encode pipeline and is the deterministic, lower-risk half.

### 23.1 Construction and metadata

On `init`, the decoder reads the `fLaC` signature (else `.notFLAC`), then loops reading metadata block headers until the last-block flag, parsing each block into a `MetadataBlock`. STREAMINFO is validated (block sizes ≥ 16, min ≤ max, channels 1–8, depth 4–32) and retained. The seek table, if present, is retained for `FLACSeekableDecoder`. The byte offset of the first frame header is recorded (seek offsets are relative to it).

### 23.2 Per-frame decode

`nextBlock()`:
1. If at stream end, return nil.
2. Read and validate the frame header (sync, blocking strategy, block/rate/channel/depth codes, coded number, uncommon fields, CRC-8). A CRC-8 mismatch → `.crcMismatch(.header8)`.
3. For each channel, read a subframe (§23.3), yielding that channel's samples at the subframe's (possibly side-widened) precision.
4. Reverse interchannel decorrelation (§36) to produce independent channels at the frame's bit depth. Apply wasted-bit left shifts per subframe *before* decorrelation reversal.
5. `alignToByte()`, read CRC-16, recompute over the frame bytes, compare (mismatch → `.crcMismatch(.footer16)`).
6. If MD5 verification is active, feed the block's interleaved LE PCM to the running MD5.
7. Return a `PCMBlock`.

### 23.3 Subframe decode

Dispatch on the 6-bit type:
- **CONSTANT** — read one `s(subframe_depth)`; replicate across the block.
- **VERBATIM** — read `block_size` × `s(subframe_depth)`.
- **FIXED(order)** — read `order` warm-ups; decode the coded residual; reconstruct by adding the fixed prediction (§14.5) sample by sample.
- **LPC(order)** — read `order` warm-ups; read precision-1 (reject `0b1111`), shift (reject negative), and `order` coefficients; decode the coded residual; reconstruct by `sample[n] = residual[n] + ((Σ coeff[j]·sample[n−1−j]) >> shift)`.

Coded-residual decode (§15): read method and partition order; for each of `2^p` partitions read the parameter (or escape), then either Rice-decode `count` samples or read `count` × `s(b)` raw samples, where the first partition's count is reduced by `predictor_order`.

### 23.4 Seeking

`FLACSeekableDecoder.seek(toSample:)`: if a seek table exists, binary-search it for the greatest seek point with `sampleNumber ≤ target`, seek the byte source to `firstFrameOffset + point.byteOffset`, then decode forward, discarding whole frames until the frame containing `target`, and set an intra-block skip so the next `nextBlock()` begins at `target`. Without a seek table, bisect on the coded number by scanning for frame syncs (validated via CRC-8) — O(log) seeks in a byte-addressable source, O(n) in a pure stream. The seek-table path is bounded by the seek-point interval (NFR-5).

## 24. Encoder Design

The encoder is where ratio parity lives. It processes one block at a time; for each block it independently encodes each channel (after optional stereo decorrelation), choosing the cheapest valid subframe.

### 24.1 Per-block pipeline

For a block of interchannel PCM:
1. **Stereo decorrelation candidates** (2 channels only): form L, R, mid = (L+R)>>1, side = L−R. Prepare four channel *pairings*: independent (L,R), left-side (L,side), side-right (side,R), mid-side (mid,side). (§36)
2. **Encode each needed channel** with `SubframeEncoder` (§24.2), which returns the encoded bits and the exact bit cost.
3. **Choose the stereo mode** minimizing total subframe bits across the pairing (only when `evaluateStereoDecorrelation`). For > 2 or 1 channel, encode each channel independently.
4. **Assemble the frame:** write the header (choosing common block-size/rate/depth codes where possible), the chosen subframes in channel order, byte-align, and append CRC-16. Track min/max frame size for STREAMINFO.
5. **Seek-table bookkeeping:** if this frame's first sample crosses a planned seek point, record `(sampleNumber, byteOffset, frameSamples)`.

### 24.2 Per-subframe decision

For one channel's subblock at a given bit depth, `SubframeEncoder`:
1. **Wasted bits:** compute `k` = number of common trailing zero bits across the subblock; if `k > 0`, shift right by `k` and reduce precision. (§14.2)
2. **Constant test:** if all samples equal, emit CONSTANT (cheapest possible). Done.
3. **Fixed predictors:** evaluate orders 0–4 (§33.1), computing residuals and an estimated or exact Rice-coded cost for each; keep the best.
4. **LPC:** if enabled, run the linear-prediction pipeline (§34) to produce candidate predictors (one per evaluated order), quantize, form residuals, cost each with the Rice partition optimizer (§35); keep the best.
5. **Verbatim guard:** if the best predicted cost is not smaller than VERBATIM, or if any predictor produced an out-of-range residual that cannot be avoided, emit VERBATIM. (FR-19, §15.3)
6. Emit the winner and return its exact bit cost (so the stereo decision in §24.1 is exact, not estimated).

### 24.3 Ratio-parity levers

Matching `flac -8` is achieved by the same levers the reference uses, exposed through presets (§39): apodization window(s), maximum LPC order (12 for subset ≤ 48 kHz; up to 32 in `--lax`), exhaustive vs. estimated order search, adaptive vs. exhaustive coefficient precision, maximum Rice partition order, 5-bit Rice parameters when smaller, and stereo-mode evaluation. §34 and §35 specify each.

### 24.4 Two-pass vs. streaming STREAMINFO

STREAMINFO needs values known only after encoding (min/max frame size, total samples, MD5) and the seek table needs final byte offsets. Two strategies (§38): **(A) seekable sink** — write a STREAMINFO/seek-table placeholder, stream frames, then seek back and patch; **(B) buffered** — accumulate frames in memory (or a temp region), then write metadata followed by frames. The encoder chooses A when the sink is seekable, else B. MD5 and frame-size extremes are accumulated incrementally in both.

## 25. Concurrency & Memory Model

### 25.1 Value semantics

Encoder and decoder are `struct`s holding buffers and small state. There is no shared mutable global state, satisfying NFR-2/NFR-3. `FLACStreamFormat`, `PCMBlock`, `StreamInfo`, `MetadataBlock`, and all option types are `Sendable`.

### 25.2 Frame-parallel encode

Because frames are independent, `frameParallelism > 1` fans out block encoding across a `TaskGroup`: each task encodes one block to its own `BitWriter` buffer and returns `(index, bytes, frameSize, seekInfo)`; a serial collector writes them to the sink in index order and updates STREAMINFO/seek bookkeeping. Determinism holds because ordering is by block index, not completion time (NFR-3). The MD5 is computed on the main sequence over blocks in order (or combined via a serial reduction), never racing.

### 25.3 Streaming bound

Both directions keep at most a couple of blocks resident (NFR-4). The decoder holds one block; the encoder holds the current block plus, under parallelism, up to `frameParallelism` in-flight blocks — a bounded multiple, independent of stream length.

### 25.4 No traps on data

Data-dependent errors always throw a `FLACError`. `precondition`/`assert` are reserved for programmer errors (e.g., a caller passing mismatched channel counts within a `PCMBlock`), never for malformed *encoded* input, which is exclusively the decoder's `throw` domain (NFR-8).

## 26. Error Model

- **Decoder** validates structurally before trusting any length or count taken from the stream, guarding every allocation against declared-vs-available bytes (NFR-8, §48). It distinguishes *forbidden* patterns (hard reject) from *reserved* ones (surface as opaque/typed, do not reject unless in a strict mode).
- **Encoder** validates inputs up front: sample values within the declared bit depth (`.inputOutOfRange` otherwise), channel counts, block size bounds, and — in subset mode — every subset constraint (§18) before emitting.
- **Recoverability:** `FLACStreamDecoder` errors are terminal for the stream, but a caller doing frame-level recovery on a damaged file can catch a `.crcMismatch`, resynchronize to the next frame sync, and continue; the API exposes `resync()` on the seekable decoder for this purpose.

*End of Part III. Part IV specifies each component to the level of Swift signatures and concrete algorithms.*

---

# Part IV — Implementation Specification

This part specifies each component with Swift-level signatures and concrete algorithms. Code is illustrative — precise about types, widths, and control flow, but not a drop-in file. An implementer (human or agent) can turn each section directly into a source file. All snippets assume `// SPDX-License-Identifier: LGPL-3.0-or-later`.

## 27. `FLACPrimitives`: BitReader / BitWriter

### 27.1 BitReader

```swift
public struct BitReader<Source: ByteSource> {
    private var source: Source
    private var buffer: [UInt8]          // refill scratch
    private var bufferCount = 0
    private var bufferIndex = 0
    private var acc: UInt64 = 0          // bits, MSB-first, left-justified in the low `accBits`
    private var accBits = 0              // valid bits currently in `acc`
    public private(set) var bitPosition: Int64 = 0   // total bits consumed

    public init(_ source: consuming Source, bufferCapacity: Int = 1 << 16) {
        self.source = source
        self.buffer = [UInt8](repeating: 0, count: bufferCapacity)
    }

    @inline(__always)
    private mutating func refill() throws {
        // Pull bytes into `acc` until accBits >= 57 or EOF.
        while accBits <= 56 {
            if bufferIndex == bufferCount {
                bufferCount = try buffer.withUnsafeMutableBytes {
                    try source.read(into: $0)
                }
                bufferIndex = 0
                if bufferCount == 0 { return }   // EOF; caller detects via accBits
            }
            acc = (acc << 8) | UInt64(buffer[bufferIndex])
            bufferIndex += 1
            accBits += 8
        }
    }

    /// Read n bits (0 ... 57) as an unsigned value, MSB-first.
    public mutating func readBits(_ n: Int) throws -> UInt64 {
        precondition(n >= 0 && n <= 57)
        if n == 0 { return 0 }
        if accBits < n { try refill() }
        guard accBits >= n else { throw FLACError.truncated(expected: n, got: accBits) }
        let shift = accBits - n
        let value = (acc >> UInt64(shift)) & ((UInt64(1) << UInt64(n)) - 1)
        accBits = shift
        acc &= (UInt64(1) << UInt64(shift)) - 1     // drop consumed high bits
        bitPosition += Int64(n)
        return value
    }

    public mutating func readBit() throws -> UInt64 { try readBits(1) }

    /// Read a wide unsigned value by composing ≤57-bit reads (for u(64) fields).
    public mutating func readBitsWide(_ n: Int) throws -> UInt64 {
        if n <= 57 { return try readBits(n) }
        let hi = try readBits(n - 32)
        let lo = try readBits(32)
        return (hi << 32) | lo
    }

    /// Unary: count zero bits until the terminating 1.
    public mutating func readUnary() throws -> UInt64 {
        var count: UInt64 = 0
        while true {
            if accBits == 0 { try refill(); if accBits == 0 { throw FLACError.truncated(expected: 1, got: 0) } }
            // Inspect the top valid bit.
            let top = (acc >> UInt64(accBits - 1)) & 1
            accBits -= 1
            acc &= (UInt64(1) << UInt64(accBits)) - 1
            bitPosition += 1
            if top == 1 { return count }
            count += 1
        }
    }

    /// Signed two's-complement value of width n (1 ... 33 typical; up to 57 supported).
    public mutating func readSigned(_ n: Int) throws -> Int64 {
        let raw = try readBits(n)
        let signBit = UInt64(1) << UInt64(n - 1)
        return (raw & signBit) != 0
            ? Int64(bitPattern: raw | ~((signBit << 1) - 1))   // sign-extend
            : Int64(raw)
    }

    public mutating func alignToByte() {
        let drop = accBits % 8
        if drop != 0 { accBits -= drop; acc &= (UInt64(1) << UInt64(accBits)) - 1; bitPosition += Int64(drop) }
    }
}
```

**Notes.** `readBits` is capped at 57 so a single refill (which tops `acc` at ≥ 57 bits) always suffices; `u(64)` fields use `readBitsWide`. `bitPosition` gives absolute stream position for validating seek offsets. A `snapshot()`/`restore()` pair (omitted) captures `(bufferIndex, acc, accBits, bitPosition)` plus the source position for sync-scan retries.

### 27.2 BitWriter

```swift
public struct BitWriter {
    public private(set) var bytes: [UInt8] = []
    private var acc: UInt64 = 0     // pending bits, left-justified in low `accBits`
    private var accBits = 0
    public private(set) var bitCount: Int64 = 0

    public mutating func writeBits(_ value: UInt64, _ n: Int) {
        precondition(n >= 0 && n <= 57)
        if n == 0 { return }
        let masked = value & ((UInt64(1) << UInt64(n)) - 1)
        acc = (acc << UInt64(n)) | masked
        accBits += n
        bitCount += Int64(n)
        while accBits >= 8 {
            accBits -= 8
            bytes.append(UInt8((acc >> UInt64(accBits)) & 0xFF))
        }
    }

    public mutating func writeBitsWide(_ value: UInt64, _ n: Int) {
        if n <= 57 { writeBits(value, n); return }
        writeBits(value >> 32, n - 32)
        writeBits(value & 0xFFFF_FFFF, 32)
    }

    public mutating func writeBit(_ b: UInt64) { writeBits(b & 1, 1) }

    /// Unary: q zeros then a 1.
    public mutating func writeUnary(_ q: UInt64) {
        var remaining = q
        while remaining >= 32 { writeBits(0, 32); remaining -= 32 }
        // q zeros then the terminating 1 == value 1 in (q+1) bits.
        writeBits(1, Int(remaining) + 1)
    }

    /// Signed two's-complement, truncated to n bits.
    public mutating func writeSigned(_ value: Int64, _ n: Int) {
        writeBits(UInt64(bitPattern: value) & ((UInt64(1) << UInt64(n)) - 1), n)
    }

    /// Zero-fill to the next byte boundary.
    public mutating func alignToByte() {
        let rem = accBits % 8
        if rem != 0 { writeBits(0, 8 - rem) }
    }
}
```

**Determinism.** The written bytes depend only on the sequence of calls, never on chunking — flushing happens whenever `accBits ≥ 8`, deterministically. `alignToByte` zero-fills, matching the frame-footer and inter-subframe padding rules (§14, §16).

## 28. `FLACPrimitives`: CRC-8, CRC-16, MD5

### 28.1 CRC-8 and CRC-16

```swift
public struct CRC8 {
    private static let table: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt8(i)
            for _ in 0..<8 { c = (c & 0x80) != 0 ? (c << 1) ^ 0x07 : (c << 1) }
            t[i] = c
        }
        return t
    }()
    public private(set) var value: UInt8 = 0
    public mutating func update(_ byte: UInt8) { value = CRC8.table[Int(value ^ byte)] }
    public mutating func update(_ b: some Sequence<UInt8>) { for x in b { update(x) } }
}

public struct CRC16 {
    private static let table: [UInt16] = {
        var t = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt16(i) << 8
            for _ in 0..<8 { c = (c & 0x8000) != 0 ? (c << 1) ^ 0x8005 : (c << 1) }
            t[i] = c
        }
        return t
    }()
    public private(set) var value: UInt16 = 0
    public mutating func update(_ byte: UInt8) {
        value = (value << 8) ^ CRC16.table[Int((value >> 8) ^ UInt16(byte))]
    }
    public mutating func update(_ b: some Sequence<UInt8>) { for x in b { update(x) } }
}
```

Both match §17: poly `0x07`/`0x8005`, init 0, MSB-first, no reflection, no final XOR. Known-answer tests in §41.2 pin them.

### 28.2 MD5

A textbook RFC 1321 MD5 with a streaming `update`/`finalize`. Interface:

```swift
public struct MD5 {
    public init()
    public mutating func update(_ bytes: UnsafeRawBufferPointer)
    public mutating func update(_ bytes: [UInt8])
    public mutating func finalize() -> [UInt8]     // 16 bytes
}
```

Internally: 64-byte block processing, the four rounds with the standard `s` shift and `K` sine-derived constants, little-endian length padding. It is fed the interleaved, little-endian, sign-extended PCM per §17.3. Correctness is proven against the canonical MD5 test vectors (empty string, `"abc"`, etc.) in §41.3.

### 28.3 Interleaved-LE feeder

Both codecs need to hash PCM in the exact MD5 message layout. A shared helper in `FLACPrimitives`:

```swift
/// Append one block of planar Int32 PCM to `md5` in FLAC's MD5 message order:
/// per-sample interleaved, signed little-endian, each sample sign-extended to
/// ceil(bitDepth/8) bytes.
public func md5AppendPlanar(_ channels: [[Int32]], bitDepth: Int, into md5: inout MD5) {
    let bytesPerSample = (bitDepth + 7) / 8
    let n = channels.first?.count ?? 0
    var scratch = [UInt8](repeating: 0, count: bytesPerSample * channels.count * n)
    var o = 0
    for i in 0..<n {
        for ch in channels {
            let v = ch[i]
            for b in 0..<bytesPerSample { scratch[o + b] = UInt8((v >> (8 * b)) & 0xFF) }
            o += bytesPerSample
        }
    }
    scratch.withUnsafeBytes { md5.update($0) }
}
```

Sign-extension is automatic: `Int32` right-shift is arithmetic, so negative samples emit `0xFF` high bytes exactly as the sign-extension rule requires.

## 29. `FLACPrimitives`: Rice / Zigzag Coding

```swift
@inline(__always) public func zigzag(_ r: Int32) -> UInt32 {
    UInt32(bitPattern: (r << 1) ^ (r >> 31))       // r≥0 → 2r ; r<0 → -2r-1
}
@inline(__always) public func unzigzag(_ u: UInt32) -> Int32 {
    Int32(bitPattern: (u >> 1) ^ (0 &- (u & 1)))   // even → u/2 ; odd → -(u+1)/2
}

/// Encode one partition's residuals with Rice parameter m into the writer.
public func riceEncodePartition(_ residuals: ArraySlice<Int32>, m: Int, into w: inout BitWriter) {
    for r in residuals {
        let u = zigzag(r)
        let q = UInt64(u >> UInt32(m))
        w.writeUnary(q)
        if m > 0 { w.writeBits(UInt64(u & ((1 << UInt32(m)) - 1)), m) }
    }
}

/// Decode `count` residuals with Rice parameter m.
public func riceDecodePartition(count: Int, m: Int, from r: inout BitReader<some ByteSource>) throws -> [Int32] {
    var out = [Int32](); out.reserveCapacity(count)
    for _ in 0..<count {
        let q = try r.readUnary()
        let tail = m > 0 ? try r.readBits(m) : 0
        let u = UInt32(truncatingIfNeeded: (q << UInt64(m)) | tail)
        out.append(unzigzag(u))
    }
    return out
}
```

The zigzag/unzigzag identities are the branchless standard forms; `unzigzag` reproduces the RFC's "even → shift right; odd → shift right then flip" exactly. Escaped partitions (raw `s(b)`) bypass these and are handled in the residual coder (§32.3, §35).

## 30. Metadata Encode/Decode

### 30.1 Model

```swift
public struct StreamInfo: Sendable, Equatable {
    public var minBlockSize: Int, maxBlockSize: Int
    public var minFrameSize: Int, maxFrameSize: Int     // 0 = unknown
    public var sampleRate: Int, channelCount: Int, bitDepth: Int
    public var totalSamples: Int64                       // 0 = unknown
    public var md5: [UInt8]                              // 16 bytes; all-zero = unknown
}

public enum MetadataBlock: Sendable, Equatable {
    case streamInfo(StreamInfo)
    case padding(byteCount: Int)
    case application(id: UInt32, data: [UInt8])
    case seekTable(SeekTable)
    case vorbisComment(VorbisComment)
    case cueSheet(CueSheet)
    case picture(Picture)
    case reserved(type: Int, data: [UInt8])              // types 7–126
    var isLast: Bool { get set }                         // tracked at container level
}
```

### 30.2 Reading

`MetadataReader.readAll(from:)` loops: read `u(1)` last-flag, `u(7)` type, `u(24)` length; branch on type to a parser that consumes exactly `length` bytes; append; stop after the last-flag block. STREAMINFO parsing reads the nine fields of Table 3, validates ranges (min/max block ≥ 16, min ≤ max, channels 1–8, depth 4–32), and throws `.invalidStreamInfo` / `.forbiddenPattern` on violations. VORBIS_COMMENT parsing switches to **little-endian** length reads (§12.6). PICTURE parsing reads Table 12 in order. Reserved types (7–126) are captured as `.reserved(type:data:)`. Type 127 → `.forbiddenPattern("metadata type 127")`.

### 30.3 Writing

`MetadataWriter` serializes each block: emit the 4-byte header (last-flag as computed for position, type, and the body length it will write), then the body. STREAMINFO writes the nine fields big-endian at their exact widths (`u(16),u(16),u(24),u(24),u(20),u(3),u(5),u(36),u(128)`). SEEKTABLE writes 18 bytes per point (§12.5). VORBIS_COMMENT writes little-endian lengths, UTF-8 vendor and fields, validating field-name characters (printable ASCII minus `=`). PADDING writes `byteCount` zero bytes. The writer computes body lengths precisely so the `u(24)` length matches.

## 31. Frame Header Encode/Decode

### 31.1 Decode

`FrameReader.readHeader`:
1. `readBits(15)`; require `0b111111111111100` (else not a sync — caller may resync). `readBit()` → blocking strategy.
2. `readBits(4)` block-size code, `readBits(4)` sample-rate code, `readBits(4)` channel code, `readBits(3)` depth code, `readBit()` reserved (require 0).
3. Reject forbidden: sample-rate code `0b1111`; depth code `0b011` reserved (accept as unsupported-in-strict or map per policy); channel code ≥ `0b1011` reserved.
4. Decode the coded number (§31.3) — sample number if variable, frame number if fixed.
5. If block-size code was `0b0110/0b0111`, read `u(8)/u(16)` and set `block_size = value + 1` (reject 65535). If sample-rate code was `0b1100/0b1101/0b1110`, read `u(8)/u(16)` and interpret as kHz / Hz / (Hz÷10).
6. Read `u(8)` CRC-8; recompute over the header bytes read so far (the header is byte-aligned at this point because all fields to here are whole bytes except the coded number, which is byte-composed — the implementation buffers header bytes as it reads and CRCs them). Mismatch → `.crcMismatch(.header8)`.

Resolve codes to concrete `blockSize`, `sampleRate`, `channelAssignment` (independent/left-side/side-right/mid-side and channel count), and `bitDepth`, returning a `FrameHeader` value.

### 31.2 Encode

`FrameEncoder.writeHeader` selects the smallest encoding: prefer a common block-size code (192, 576·2ᵏ, 256·2ᵏ) when the block size matches one exactly; else use the 8-/16-bit uncommon form. Prefer a common sample-rate code; else uncommon. Choose the channel code from the stereo decision (§36) or the plain count. Choose the depth code from Table 17 (require an exact match for 8/12/16/20/24/32; other depths in 4–32 that lack a code must defer to STREAMINFO — but that breaks the subset, so subset mode restricts authoring to coded depths). Write the reserved 0, the coded number (frame number for fixed-block-size streams), any uncommon fields, then compute and write CRC-8 over the buffered header bytes.

### 31.3 Coded number (extended UTF-8)

```swift
/// Encode a 36-bit-max value as extended UTF-8 (Table 18) into the writer,
/// as a whole number of bytes (1 ... 7).
func writeCodedNumber(_ value: UInt64, into w: inout BitWriter) {
    switch value {
    case 0 ... 0x7F:
        w.writeBits(value, 8)
    default:
        // Determine byte count from the ranges in Table 18.
        let (lead, contCount): (UInt64, Int)
        switch value {
        case ...0x7FF:            (lead, contCount) = (0xC0, 1)
        case ...0xFFFF:           (lead, contCount) = (0xE0, 2)
        case ...0x1F_FFFF:        (lead, contCount) = (0xF0, 3)
        case ...0x3FF_FFFF:       (lead, contCount) = (0xF8, 4)
        case ...0x7FFF_FFFF:      (lead, contCount) = (0xFC, 5)
        default:                  (lead, contCount) = (0xFE, 6)   // up to 36 bits
        }
        let dataBitsInLead = 6 - contCount        // for 0xFE lead this is 0
        let totalDataBits = dataBitsInLead + 6 * contCount
        let leadData = value >> UInt64(6 * contCount)
        w.writeBits(lead | (leadData & ((1 << UInt64(max(dataBitsInLead,0))) - 1)),
                    8)
        var shift = 6 * (contCount - 1)
        for _ in 0..<contCount {
            let six = (value >> UInt64(shift)) & 0x3F
            w.writeBits(0x80 | six, 8)
            shift -= 6
        }
        _ = totalDataBits
    }
}
```

Decoding mirrors this: read the lead byte, count leading ones to get the continuation length, extract the data bits, then read that many `10xxxxxx` continuation bytes, accumulating six bits each. Validate that continuation bytes have the `10` prefix. A frame number MUST fit 31 bits / 6 bytes; a sample number up to 36 bits / 7 bytes (the `0xFE` lead).

## 32. Subframe Decode

### 32.1 Header and dispatch

`SubframeReader.read(blockSize:subframeBitDepth:)`:
1. `readBit()` — require 0 (else `.invalidSubframe`).
2. `readBits(6)` type `v`. Map: `0` CONSTANT, `1` VERBATIM, `8...12` FIXED(v−8), `32...63` LPC(v−31); anything else reserved → `.invalidSubframe` in strict mode.
3. `readBit()` wasted-flag; if 1, `readUnary()` gives `k−1`, so `k = unary + 1`. Effective subframe depth is `subframeBitDepth − k` (the side-channel +1 is already folded into `subframeBitDepth` by the caller).

### 32.2 Type bodies

- **CONSTANT:** `readSigned(depth)`; return `[value] * blockSize`.
- **VERBATIM:** `blockSize` × `readSigned(depth)`.
- **FIXED(order):** read `order` warm-ups (`readSigned(depth)` each); decode residual (§32.3) with `predictorOrder = order`; reconstruct:
  ```swift
  for n in order..<blockSize {
      let p: Int64
      switch order {
      case 0: p = 0
      case 1: p = Int64(s[n-1])
      case 2: p = 2*Int64(s[n-1]) - Int64(s[n-2])
      case 3: p = 3*Int64(s[n-1]) - 3*Int64(s[n-2]) + Int64(s[n-3])
      default: p = 4*Int64(s[n-1]) - 6*Int64(s[n-2]) + 4*Int64(s[n-3]) - Int64(s[n-4])
      }
      s[n] = Int32(truncatingIfNeeded: Int64(residual[n-order]) + p)
  }
  ```
- **LPC(order):** read `order` warm-ups; `precision = readBits(4) + 1` (reject raw `0b1111`); `shift = readSigned(5)` (reject negative); read `order` coefficients `readSigned(precision)`; decode residual; reconstruct:
  ```swift
  for n in order..<blockSize {
      var acc: Int64 = 0
      for j in 0..<order { acc += Int64(coeff[j]) * Int64(s[n-1-j]) }
      s[n] = Int32(truncatingIfNeeded: Int64(residual[n-order]) + (acc >> Int64(shift)))
  }
  ```
Wasted bits are applied by the frame reader after the subframe returns: `s[i] <<= k` for all `i`.

### 32.3 Coded residual decode

```swift
func readResidual(blockSize: Int, predictorOrder: Int,
                  from r: inout BitReader<some ByteSource>) throws -> [Int32] {
    let method = try r.readBits(2)                    // 0 = 4-bit, 1 = 5-bit params
    guard method < 2 else { throw FLACError.reservedValue(field: "residual method", value: Int(method)) }
    let paramBits = method == 0 ? 4 : 5
    let escape = method == 0 ? UInt64(0b1111) : UInt64(0b11111)
    let p = Int(try r.readBits(4))
    let partitions = 1 << p
    guard blockSize % partitions == 0 else { throw FLACError.invalidSubframe("blocksize % 2^p != 0") }
    let perPartition = blockSize >> p
    guard perPartition > predictorOrder else { throw FLACError.invalidSubframe("partition <= order") }

    var residual = [Int32](); residual.reserveCapacity(blockSize - predictorOrder)
    for i in 0..<partitions {
        let count = (i == 0) ? perPartition - predictorOrder : perPartition
        let param = try r.readBits(paramBits)
        if param == escape {
            let b = Int(try r.readBits(5))            // per-sample bit width, 0 ... 31
            for _ in 0..<count { residual.append(b == 0 ? 0 : Int32(truncatingIfNeeded: try r.readSigned(b))) }
        } else {
            let m = Int(param)
            for _ in 0..<count {
                let q = try r.readUnary()
                let tail = m > 0 ? try r.readBits(m) : 0
                residual.append(unzigzag(UInt32(truncatingIfNeeded: (q << UInt64(m)) | tail)))
            }
        }
    }
    return residual
}
```

## 33. Subframe Encode & Predictor Selection

`SubframeEncoder.encode(subblock:bitDepth:options:)` returns `(bits: BitWriter, cost: Int)` for the cheapest valid subframe. Steps below; the LPC and Rice details are in §34–§35.

### 33.1 Wasted bits and constant test

```swift
// Common trailing zero bits across all samples:
var orAll: Int32 = 0
for s in subblock { orAll |= s }
let k = orAll == 0 ? 0 : orAll.trailingZeroBitCount   // orAll==0 → constant zero
let shifted = k > 0 ? subblock.map { $0 >> Int32(k) } : subblock
let depth = bitDepth - k

// Constant?
if shifted.allSatisfy({ $0 == shifted[0] }) {
    // Emit CONSTANT: subframe header + s(depth) value. (If orAll==0, k is set to bitDepth-? — special-case: encode CONSTANT 0.)
    return constantSubframe(value: shifted[0], depth: depth, wasted: k)
}
```

(When every sample is zero, treat as CONSTANT 0 with `k = 0`; do not over-shift.)

### 33.2 Fixed-predictor evaluation

Compute residuals for orders 0–4 incrementally (each order is the first difference of the previous), then cost each with the Rice optimizer and keep the cheapest. libFLAC's fast order pre-selection sums `|residual|` per order and picks the order minimizing the estimated bits `order·depth + Σ f(|residual|)`; `SwiftFlac` evaluates all five exactly at higher presets and uses the estimate at lower presets.

```swift
func fixedResiduals(_ x: [Int32], depth: Int) -> [[Int32]] {
    // d0 = x; d1[n]=x[n]-x[n-1]; d2=diff(d1); ... up to order 4.
    var levels: [[Int64]] = [x.map(Int64.init)]
    for _ in 0..<4 {
        let prev = levels.last!
        var d = [Int64](repeating: 0, count: prev.count)
        for n in 1..<prev.count { d[n] = prev[n] - prev[n-1] }
        levels.append(d)
    }
    // Residual for order o starts at index o.
    return (0...4).map { o in Array(levels[o][o...]).map { Int32(truncatingIfNeeded: $0) } }
}
```

Guard §15.3: if any residual for the chosen order has `|r| ≥ 2³¹`, that order is disqualified; if all predicted options are disqualified, fall through to VERBATIM.

### 33.3 Assembling a subframe

Given the winning method (constant / fixed(order) / lpc(order) / verbatim), write: `0` bit; the 6-bit type; the wasted-flag and unary `k−1` if `k>0`; then the body (warm-ups + coefficients + coded residual, or raw samples for VERBATIM). Return the exact `bitCount` for the stereo decision.

*Sections 34–39 (LPC pipeline, Rice partitioning, decorrelation, orchestration, presets) follow.*

## 34. Linear Prediction Pipeline (Ratio Parity)

This is where compression-ratio parity with `flac -8` is won or lost. The pipeline, per candidate order, is: **window → autocorrelate → Levinson-Durbin → quantize (noise-shaped) → form residual → cost**. The encoder runs it once per apodization window and per order it evaluates, keeping the global best.

### 34.1 Apodization windowing

Autocorrelation is estimated on a *windowed* copy of the subblock to reduce spectral leakage; the window materially affects the coefficients and therefore the ratio. The window is applied only to the analysis copy — warm-up samples and residuals are always computed on the original integer samples.

```swift
public enum Apodization: Sendable, Equatable {
    case rectangular
    case tukey(Double)                 // p in [0,1]; libFLAC default tukey(0.5)
    case hann
    case welch
    case subdivideTukey(parts: Int)    // evaluate several tukey windows over subranges
    // ... partial_tukey / punchout_tukey variants may be added for closer -8 parity
}

func applyWindow(_ x: [Int32], _ w: Apodization) -> [Double] {
    let n = x.count
    var out = [Double](repeating: 0, count: n)
    switch w {
    case .rectangular:
        for i in 0..<n { out[i] = Double(x[i]) }
    case .tukey(let p):
        let taper = Int((p * Double(n - 1)) / 2.0)
        for i in 0..<n {
            let m: Double
            if i < taper {
                m = 0.5 * (1 + cos(Double.pi * (Double(i) / Double(taper) - 1)))
            } else if i >= n - taper {
                m = 0.5 * (1 + cos(Double.pi * (Double(i - (n - 1 - taper)) / Double(taper))))
            } else { m = 1.0 }
            out[i] = Double(x[i]) * m
        }
    case .hann:
        for i in 0..<n { out[i] = Double(x[i]) * 0.5 * (1 - cos(2 * .pi * Double(i) / Double(n - 1))) }
    case .welch:
        let c = Double(n - 1) / 2
        for i in 0..<n { let t = (Double(i) - c) / c; out[i] = Double(x[i]) * (1 - t * t) }
    case .subdivideTukey(let parts):
        // Handled by the caller: evaluate `parts` tukey windows over overlapping
        // subranges and keep whichever yields the smallest coded subframe.
        for i in 0..<n { out[i] = Double(x[i]) }
        _ = parts
    }
    return out
}
```

`flac -8` in modern reference builds uses a `subdivide_tukey`-style apodization; `SwiftFlac` reaches parity by evaluating a small **set** of windows per subframe (at `.maximum`, e.g. `tukey(0.5)` plus a couple of `subdivide_tukey` subranges) and choosing the window whose resulting subframe is smallest. The exact window set is a preset parameter (§39); acceptance is the ratio comparison (CR-8), not reproduction of the reference's internal window bookkeeping.

### 34.2 Autocorrelation

For lags `0…maxOrder` over the windowed signal `wx` (length `N`):

```swift
func autocorrelation(_ wx: [Double], maxLag: Int) -> [Double] {
    var r = [Double](repeating: 0, count: maxLag + 1)
    let n = wx.count
    for lag in 0...maxLag {
        var acc = 0.0
        for i in lag..<n { acc += wx[i] * wx[i - lag] }
        r[lag] = acc
    }
    return r
}
```

`r[0]` is signal energy. If `r[0] == 0` the block is silent → CONSTANT/fixed handles it and LPC is skipped. A tiny "lag window" damping (`r[lag] *= exp(-0.5 * (lagWindow * lag)^2)`) may be applied to improve numerical conditioning at high orders, matching the reference's optional behavior; it is off by default.

### 34.3 Levinson-Durbin recursion

Produces predictor coefficients for **every** order `1…maxOrder` and the prediction error at each order, in one pass. Sign convention: the recursion computes AR coefficients `a[1…i]`; the FLAC predictor coefficients that predict `a(n)` from past samples are the **negation** `lpc[j] = −a[j+1]`, ordered so `lpc[0]` multiplies `a(n−1)` (reverse chronological, per §14.6).

```swift
struct LevinsonResult {
    var coeffsByOrder: [[Double]]   // index by order (1...maxOrder); coeffsByOrder[o].count == o
    var errorByOrder: [Double]      // prediction error (residual energy) per order
}

func levinson(_ r: [Double], maxOrder: Int) -> LevinsonResult {
    var err = r[0]
    var a = [Double](repeating: 0, count: maxOrder + 1)   // a[0] unused as 1.0 conceptually
    var coeffsByOrder = [[Double]](repeating: [], count: maxOrder + 1)
    var errorByOrder  = [Double](repeating: 0, count: maxOrder + 1)

    for i in 1...maxOrder {
        // Reflection coefficient k_i
        var acc = r[i]
        for j in 1..<i { acc += a[j] * r[i - j] }
        let k = err > 0 ? -acc / err : 0.0
        // Update a[1...i]
        var newA = a
        newA[i] = k
        for j in 1..<i { newA[j] = a[j] + k * a[i - j] }
        a = newA
        err *= (1 - k * k)
        errorByOrder[i] = err
        // FLAC predictor coeffs: predict a(n) = Σ lpc[j]·a(n-1-j); lpc[j] = -a[j+1].
        var lpc = [Double](repeating: 0, count: i)
        for j in 0..<i { lpc[j] = -a[j + 1 - 1]  /* = -a[j+1] with 1-based a */ }
        // (Concretely: lpc[j] = -a[j+1]. Using 1-based `a`, a[j+1] is the (j+1)-th tap.)
        coeffsByOrder[i] = (0..<i).map { -a[$0 + 1] }
        _ = lpc
    }
    return LevinsonResult(coeffsByOrder: coeffsByOrder, errorByOrder: errorByOrder)
}
```

(The two ways of filling `lpc` above are identical; the concrete line `coeffsByOrder[i] = (0..<i).map { -a[$0 + 1] }` is authoritative.) `errorByOrder` drives order selection (§34.5). This recursion is O(maxOrder²) and negligible next to autocorrelation.

### 34.4 Noise-shaped coefficient quantization

Real coefficients become integers with a shared right shift, using **error-feedback (noise shaping)** so rounding error is carried forward — this is what keeps quantized-predictor ratio close to the ideal and matches libFLAC's approach. Constraints from §14.6: precision ≤ 15; shift in 0…15 (non-negative).

```swift
struct QuantizedLPC { var coeffs: [Int32]; var shift: Int; var precision: Int }

func quantizeLPC(_ lpc: [Double], precision: Int) -> QuantizedLPC? {
    precondition(precision >= 1 && precision <= 15)
    var cmax = 0.0
    for c in lpc { cmax = max(cmax, abs(c)) }
    guard cmax > 0 else { return nil }                     // degenerate; caller falls back

    // shift = precision - 1 - floor(log2(cmax)) - 1 + 1  →  precision - 1 - ilogb(cmax)
    // Using frexp: cmax = f·2^e, 0.5≤f<1  ⇒ floor(log2(cmax)) = e-1.
    let e = Int(cmax.exponent) + 1        // Swift's Double.exponent == floor(log2)); e = frexp exponent
    var shift = precision - 1 - (e - 1) - 1
    if shift > 15 { shift = 15 }
    if shift < 0 { return nil }           // cannot represent without negative shift → fall back to lower precision/order

    let qmax = Int32((1 << (precision - 1)) - 1)
    let qmin = Int32(-(1 << (precision - 1)))
    var error = 0.0
    var q = [Int32](repeating: 0, count: lpc.count)
    let scale = Double(sign: .plus, exponent: shift, significand: 1)   // 2^shift
    for i in 0..<lpc.count {
        error += lpc[i] * scale
        var v = (error).rounded()                     // round half away from zero
        if v > Double(qmax) { v = Double(qmax) }
        if v < Double(qmin) { v = Double(qmin) }
        let qi = Int32(v)
        error -= Double(qi)                            // carry rounding error forward (noise shaping)
        q[i] = qi
    }
    return QuantizedLPC(coeffs: q, shift: shift, precision: precision)
}
```

**Shift derivation.** With `frexp(cmax) = (f, exp)` where `0.5 ≤ f < 1`, `floor(log2(cmax)) = exp − 1`. libFLAC computes `shift = precision − (exp − 1) − 1 = precision − exp`. Swift's `Double.exponent` already returns `floor(log2(|x|))`, so `shift = precision − 1 − Double(cmax).exponent − 1 + 1`; the code above uses the `frexp` exponent `e = Double.exponent + 1` and the libFLAC form `precision − 1 − (e − 1) − 1`. Clamp to `[0,15]`. If the clamp would require a negative shift, the coefficients are too large for this precision — retry at a lower order or accept the lower precision, never emit a negative shift (forbidden, §18.1).

**Precision selection.** Adaptive precision (default) picks a coefficient precision from the block size and bit depth, mirroring the reference heuristic (roughly `min(15, 2 + bitDepth/2 + floor(log2(blockSize))/2)` bounded to `[5,15]`); `exhaustivePrecisionSearch` (enabled at `.maximum`, akin to `flac -p`) tries several precisions and keeps the smallest subframe.

### 34.5 Order selection

The prediction error per order estimates the residual entropy; expected bits/sample ≈ `0.5·log2(error/N)` (clamped ≥ 0). Total estimated subframe bits for order `o`:

```
estBits(o) = o · subframeDepth               // warm-up samples
           + 4 + 5 + o · precision           // precision, shift, coefficients
           + N · max(0, 0.5·log2(errorByOrder[o]/N))   // residual estimate
```

At low/medium presets, pick the `o` minimizing `estBits` and encode only that order. At `.maximum` (`exhaustiveModelSearch`, akin to `flac -e`), actually encode every order `1…maxOrder` (quantize, form residual, run the Rice optimizer for the true cost) and keep the exact smallest — this is the surest route to parity and is affordable given `maxOrder ≤ 12` for subset audio.

### 34.6 Residual formation and range guard

For the quantized predictor:

```swift
func lpcResidual(_ x: [Int32], q: QuantizedLPC) -> [Int32]? {
    let order = q.coeffs.count
    var res = [Int32](repeating: 0, count: x.count - order)
    for n in order..<x.count {
        var acc: Int64 = 0
        for j in 0..<order { acc += Int64(q.coeffs[j]) * Int64(x[n - 1 - j]) }
        let pred = acc >> Int64(q.shift)
        let r = Int64(x[n]) - pred
        if r >= (1 << 31) || r <= -(1 << 31) { return nil }   // §15.3 violation → caller uses verbatim/other
        res[n - order] = Int32(r)
    }
    return res
}
```

Appendix A shows this cannot overflow `Int64` for supported depths/orders. A `nil` return disqualifies this predictor; if every predictor is disqualified, the subframe is VERBATIM (FR-19).

## 35. Rice Partition Optimization

Given a residual and the predictor order, choose the partition order `p` (0…maxRicePartitionOrder, ≤ 8 in subset) and, per partition, the Rice parameter (or escape) minimizing total bits.

### 35.1 Cost of one partition at parameter m

For folded residuals, the exact bit cost at parameter `m` is `Σ (q_i + 1 + m)` where `q_i = zigzag(r_i) >> m`. This equals `count·(1 + m) + (Σ zigzag(r_i)) >> m` only approximately (the shift doesn't distribute over the sum); compute it exactly by summing `q_i`. The optimal `m` for a partition is found by evaluating a small range around `floor(log2(mean(zigzag)))` or, cheaply and exactly, by the standard incremental method below.

### 35.2 Bottom-up partition search

The efficient approach computes, for the finest allowed partition order, each partition's `Σ zigzag` and sample count, then merges pairwise up the tree, so every partition order is costed in one sweep:

```swift
struct RicePlan { var partitionOrder: Int; var params: [Int]; var escaped: [Bool]; var escapeBits: [Int]; var totalBits: Int }

func bestRicePlan(residual: [Int32], blockSize: Int, predictorOrder: Int,
                  maxPartitionOrder: Int, paramBits: Int) -> RicePlan {
    // Largest p with blockSize % 2^p == 0 and (blockSize>>p) > predictorOrder.
    var maxP = 0
    while maxP < maxPartitionOrder,
          blockSize % (1 << (maxP + 1)) == 0,
          (blockSize >> (maxP + 1)) > predictorOrder { maxP += 1 }

    // Precompute per-finest-partition folded sums and counts.
    // For each candidate p from maxP down to 0, compute per-partition best m (or escape) and cost;
    // keep the p with the smallest total (including the 3-bit method + 4-bit order + per-partition param headers).
    var best: RicePlan? = nil
    for p in stride(from: maxP, through: 0, by: -1) {
        let partitions = 1 << p
        let per = blockSize >> p
        var total = 2 + 4          // method(2) + partition order(4)
        var params = [Int](); var escaped = [Bool](); var ebits = [Int]()
        var idx = 0
        for i in 0..<partitions {
            let count = (i == 0) ? per - predictorOrder : per
            let slice = residual[idx..<idx+count]; idx += count
            let (m, mCost) = bestParam(slice, paramBits: paramBits)     // Rice cost incl. paramBits header
            let (eb, eCost) = escapeCost(slice)                          // raw cost incl. paramBits + 5-bit width
            if eCost < mCost { total += eCost; params.append(-1); escaped.append(true); ebits.append(eb) }
            else             { total += mCost; params.append(m);  escaped.append(false); ebits.append(0) }
        }
        let plan = RicePlan(partitionOrder: p, params: params, escaped: escaped, escapeBits: ebits, totalBits: total)
        if best == nil || plan.totalBits < best!.totalBits { best = plan }
    }
    return best!
}
```

`bestParam` finds the `m` minimizing `count·(paramBits + 1 + m) + Σ(zigzag(r)>>m)` — evaluate `m` from 0 up while the cost decreases (the cost is convex in `m`), stopping at the minimum; cap `m` at the max representable (14 for 4-bit, 30 for 5-bit, since all-ones is the escape). `escapeCost` computes the raw alternative: `paramBits + 5 + count·b` where `b` is the minimum bits to represent every residual in the partition two's-complement (0 if all zero). Choosing 4-bit vs 5-bit parameter method overall: cost both and keep the smaller when `use5BitRiceParametersWhenSmaller` is set; otherwise 4-bit.

### 35.3 Interaction with order

The first partition is short by `predictorOrder` samples; the search accounts for this. The partition-order upper bound also depends on order (§15). The winning `RicePlan` plus the predictor gives the exact subframe bit cost fed back to §33.

## 36. Interchannel Decorrelation

### 36.1 Decode (reverse)

Given the frame's channel assignment and the two decoded subframe channels (side channel carried at +1 bit depth), reconstruct L/R. Per RFC §4.2:

```swift
// mid-side: mid carried as (L+R)>>1 (LSB recoverable from side parity); side = L - R.
func reconstructMidSide(mid: [Int32], side: [Int32]) -> (L: [Int32], R: [Int32]) {
    var L = [Int32](repeating: 0, count: mid.count)
    var R = [Int32](repeating: 0, count: mid.count)
    for i in 0..<mid.count {
        var m = Int64(mid[i]) << 1
        let s = Int64(side[i])
        m |= (s & 1)                       // restore the shifted-out LSB from side parity
        L[i] = Int32((m + s) >> 1)
        R[i] = Int32((m - s) >> 1)
    }
    return (L, R)
}
func reconstructLeftSide(left: [Int32], side: [Int32]) -> (L: [Int32], R: [Int32]) {
    // R = L - side
    (left, zip(left, side).map { Int32(Int64($0) - Int64($1)) })
}
func reconstructSideRight(side: [Int32], right: [Int32]) -> (L: [Int32], R: [Int32]) {
    // L = R + side
    (zip(right, side).map { Int32(Int64($0) + Int64($1)) }, right)
}
```

Wasted-bit padding is applied to each subframe *before* these reconstructions (§14.2).

### 36.2 Encode (forward + selection)

```swift
func stereoCandidates(L: [Int32], R: [Int32]) -> (mid: [Int32], side: [Int32]) {
    var mid = [Int32](repeating: 0, count: L.count)
    var side = [Int32](repeating: 0, count: L.count)
    for i in 0..<L.count {
        mid[i]  = Int32((Int64(L[i]) + Int64(R[i])) >> 1)   // floor via arithmetic shift
        side[i] = Int32(Int64(L[i]) - Int64(R[i]))          // needs bitDepth+1
    }
    return (mid, side)
}
```

The encoder encodes L, R, mid, and side once each (side and mid at their proper depths — side at `bitDepth+1`), then picks the pairing with the smallest **sum of the two subframe costs**: independent = cost(L)+cost(R); left-side = cost(L)+cost(side); side-right = cost(side)+cost(R); mid-side = cost(mid)+cost(side). This reuses each channel's single encode across the pairings, so four subframe encodes (not eight) suffice. The chosen pairing sets the frame's channel-assignment code (Table 16).

## 37. Stream Decoder Orchestration

`FLACStreamDecoder`:
1. `init`: verify `fLaC`; `MetadataReader.readAll`; validate/retain STREAMINFO; record first-frame byte offset; initialize an optional `MD5` if verification is requested and STREAMINFO's MD5 is non-zero; set `frameNumber = 0` / `sampleNumber = 0`.
2. `nextBlock`: `FrameReader.readHeader` (nil at EOF), then per channel `SubframeReader.read` at the channel's depth (+1 for the side channel of the current assignment), then decorrelation reversal (§36.1) with wasted-bit padding, `alignToByte`, CRC-16 verify, MD5 feed, and return the `PCMBlock`. Advance sample/frame counters and validate the coded number's monotonicity.
3. `md5Verified`: after the last block, `MD5.finalize()` compared to STREAMINFO's; nil if verification wasn't run or MD5 was unknown.

`FLACSeekableDecoder` wraps the same machinery with `SeekEngine` (§23.4): seek-table binary search → byte seek → forward frame-skip → intra-block offset.

## 38. Stream Encoder Orchestration & Seek Table

### 38.1 Lifecycle

1. `init(format:options:)` validates the format (channels 1–8; depth 4–32; rate 1–1048575), resolves the preset to concrete parameters (§39), and, in subset mode, checks subset constraints (§18) against `blockSize`, `maxLPCOrder`, `maxRicePartitionOrder`, and the depth/rate codes.
2. The encoder writes the header region: `fLaC`, a STREAMINFO **placeholder** (correct except for the fields not yet known: min/max frame size = 0, total samples = 0, MD5 = 0), then optional VORBIS_COMMENT, PICTURE(s), a SEEKTABLE **placeholder** sized to the plan's point count, and PADDING. It records the byte offset where frames begin.
3. `encode(_ block:)` buffers incoming interchannel PCM into fixed `blockSize` chunks; for each full chunk it encodes a frame (serially, or via a `TaskGroup` when `frameParallelism > 1`), writes it to the sink, updates min/max frame size and total-sample counters, feeds the block to the running `MD5`, and records seek points as planned sample numbers are crossed (storing `byteOffset` relative to the first frame header).
4. `finish(to:)` encodes the final short block, then finalizes: compute `MD5`, and patch STREAMINFO and the SEEKTABLE. If the sink is `Seekable`, seek back and overwrite the placeholders in place (strategy A). Otherwise the encoder must have buffered frames (strategy B): it now emits real metadata followed by the buffered frames. The encoder selects A/B at `init` from the sink's capabilities.

### 38.2 STREAMINFO backfill

min/max block size: for a fixed-block-size stream, min = max = `blockSize` unless the last (short) block is smaller, in which case min stays `blockSize` (the last block is excluded from the min rule) and the short size is allowed. min/max frame size: the observed extremes in bytes. total samples: the accumulated interchannel count. MD5: the finalized digest.

### 38.3 Seek table construction

From `SeekTablePlan`: `.everySeconds(t)` → a point every `round(t·sampleRate)` samples; `.everyNSamples(n)`; `.pointCount(k)` → `k` evenly spaced; `.explicit(list)`. Each recorded point stores the first sample number of the frame at/after the target, the byte offset of that frame's header relative to the first frame header, and the frame's sample count. Points are ascending and unique; if fewer real points than the placeholder reserved, the remainder are written as placeholders (sample number `0xFFFF…F`) at the end, matching §12.5.

## 39. Compression Presets

Presets map to concrete parameter sets. The table pins the levers that drive ratio and speed; §Appendix D restates it compactly. Values are chosen to bracket the reference `flac -0…-8` behavior, with `.maximum` targeting `flac -8` parity.

| Preset | maxLPCOrder | apodization | order search | precision | maxRicePartOrder | stereo eval |
|---|---|---|---|---|---|---|
| `.fastest` | 0 (fixed only) | — | — | — | 3 | on |
| `.fast` | 8 | tukey(0.5) | estimate | adaptive | 4 | on |
| `.default` | 8 | tukey(0.5) | estimate | adaptive | 5 | on |
| `.high` | 12 | tukey(0.5) | estimate + top-k exact | adaptive | 6 | on |
| `.maximum` | 12 (32 in `--lax`) | tukey(0.5) + subdivide_tukey set | exhaustive | exhaustive | 8 | on |

Subset mode caps `maxLPCOrder` at 12 and `maxRicePartitionOrder` at 8 for sample rates ≤ 48 kHz regardless of preset. `blockSize` defaults to 4096 (a subset-legal, ratio-friendly choice for ≤ 48 kHz). Any field the caller sets on `FLACEncodeOptions` overrides the preset-derived value. Parity is validated empirically (CR-8, §47), and the preset parameters are tuned against the pinned reference until the tolerance in G3 is met; the table is the starting point, not a frozen contract.

*End of Part IV. Part V proves the implementation correct with an executable test specification.*

---

# Part V — Correctness: Test Specification & Swift Tests

Tests use the **`swift-testing`** framework (`import Testing`, `@Test`, `#expect`, `#require`, parameterized `arguments:`), which is the Parso default for Swift 6. XCTest equivalents are trivial to derive but omitted. The suite is organized to prove, in ascending scope: primitives → metadata → subframes/frames → whole-file round-trip → RFC conformance → cross-tool interop → ratio parity → robustness. Every requirement in Part I maps to at least one test here (Appendix C).

## 40. Test Strategy

Five pillars, each a defense against a distinct failure class:

1. **Known-answer tests (KAT).** CRC-8, CRC-16, MD5, zigzag, and the extended-UTF-8 coded number are pinned to published/derived vectors. These catch primitive-level drift.
2. **RFC worked examples (CR-2).** RFC 9639 Appendix D gives three fully worked files with intermediate values. The decoder must reproduce STREAMINFO fields, per-sample residuals/reconstructions, and (Example 2) MD5 verification.
3. **Round-trip property tests (CR-3).** For randomized and adversarial PCM, `decode(encode(x)) == x` exactly, and the decoded MD5 equals the written MD5. This is the backbone: any encoder or decoder bug that breaks losslessness is caught structurally, without needing a reference.
4. **Cross-implementation interop (CR-4/CR-5).** Our output decodes on the reference `flac` (and Core Audio); reference output (across presets, apodizations, `-e`, `-p`, `--lax`) decodes on ours; PCM matches. This catches spec-conformance gaps that self-round-trip cannot (both sides could share a bug).
5. **Fuzz/robustness (NFR-8).** Arbitrary and mutated bytes never crash, over-read, or over-allocate — only throw.

Determinism (NFR-3) is itself tested: encoding the same input twice yields byte-identical output, and a parallel encode equals the serial encode byte-for-byte.

The interop and conformance suites are **gated**: they are skipped (not failed) when the `flac` binary or the corpus is absent, so the core suite runs anywhere while CI runs the full set.

```swift
import Testing
@testable import FLACPrimitives
@testable import FLACModel
@testable import FLACDecoder
@testable import FLACEncoder

// A gate helper: skip interop tests when the reference tool isn't installed.
enum Env {
    static var flacBinary: String? { ProcessInfo.processInfo.environment["FLAC_BIN"] }
    static var corpusDir: String? { ProcessInfo.processInfo.environment["FLAC_CORPUS"] }
}
```

## 41. Primitive Unit Tests

### 41.1 BitReader / BitWriter round-trip and exactness

```swift
@Suite struct BitIOTests {

    @Test func writeThenReadRoundTripsArbitraryFields() throws {
        var w = BitWriter()
        // A mix of widths, including unary and signed.
        w.writeBits(0b101, 3)
        w.writeUnary(7)
        w.writeSigned(-13, 8)
        w.writeBits(0xABCD, 16)
        w.writeBit(1)
        w.alignToByte()

        var r = BitReader(InMemorySource(w.bytes))
        #expect(try r.readBits(3) == 0b101)
        #expect(try r.readUnary() == 7)
        #expect(try r.readSigned(8) == -13)
        #expect(try r.readBits(16) == 0xABCD)
        #expect(try r.readBit() == 1)
    }

    @Test(arguments: [0, 1, 2, 7, 8, 15, 16, 31, 32, 57])
    func widthBoundariesRoundTrip(_ n: Int) throws {
        guard n > 0 else { return }
        let value = UInt64.random(in: 0...((UInt64(1) << UInt64(n)) - 1))
        var w = BitWriter(); w.writeBits(value, n); w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        #expect(try r.readBits(n) == value)
    }

    @Test func wideValuesUseComposition() throws {
        let v: UInt64 = 0xFFFF_FFFF_FFFF   // 48-bit
        var w = BitWriter(); w.writeBitsWide(v, 48); w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        #expect(try r.readBitsWide(48) == v)
    }

    @Test func chunkingDoesNotAffectOutput() {
        // Determinism: identical calls → identical bytes regardless of interleaving.
        var a = BitWriter(); var b = BitWriter()
        for _ in 0..<1000 { a.writeBits(0b1101, 4) }
        for _ in 0..<500 { b.writeBits(0b11011101, 8) }
        #expect(a.bytes == b.bytes)
    }

    @Test func truncatedSourceThrows() {
        var r = BitReader(InMemorySource([0xFF]))
        #expect(throws: FLACError.self) { _ = try r.readBits(16) }
    }
}
```

### 41.2 CRC-8 / CRC-16 known-answer

```swift
@Suite struct CRCTests {
    @Test func crc8MatchesReference() {
        var c = CRC8(); c.update([0x00, 0x01, 0x02, 0x03, 0x04])
        // Value pinned from a reference implementation of poly 0x07, init 0.
        #expect(c.value == expectedCRC8_for_0_1_2_3_4)
    }
    @Test func crc16MatchesReference() {
        var c = CRC16(); c.update(Array("123456789".utf8))
        // CRC-16/BUYPASS (poly 0x8005, init 0, no reflection) of "123456789" == 0xFEE8.
        #expect(c.value == 0xFEE8)
    }
    @Test func crcOfEmptyIsInit() {
        #expect(CRC8().value == 0); #expect(CRC16().value == 0)
    }
}
```

(The `123456789` check-value `0xFEE8` is the standard CRC-16/BUYPASS check, which is exactly poly `0x8005`, init 0, non-reflected — matching FLAC's frame-footer CRC. This anchors the implementation to a widely published constant.)

### 41.3 MD5 known-answer

```swift
@Suite struct MD5Tests {
    @Test(arguments: [
        ("", "d41d8cd98f00b204e9800998ecf8427e"),
        ("abc", "900150983cd24fb0d6963f7d28e17f72"),
        ("The quick brown fox jumps over the lazy dog",
         "9e107d9d372bb6826bd81d3542a419d6"),
    ])
    func md5MatchesRFC1321Vectors(_ input: String, _ hex: String) {
        var m = MD5(); m.update(Array(input.utf8))
        #expect(m.finalize().hexString == hex)
    }

    @Test func interleavedFeederSignExtends() {
        // 1 channel, 12-bit, one negative sample → two LE bytes with 0xF high nibble sign-extended.
        var m = MD5()
        md5AppendPlanar([[-1]], bitDepth: 12, into: &m)
        // -1 in 12-bit sign-extended to 2 bytes little-endian == 0xFF 0xFF.
        var ref = MD5(); ref.update([0xFF, 0xFF])
        #expect(m.finalize() == ref.finalize())
    }
}
```

### 41.4 Zigzag and coded number

```swift
@Suite struct CodingPrimitiveTests {
    @Test(arguments: [0, 1, -1, 2, -2, 38, -39, 2147483647, -2147483647])
    func zigzagRoundTrips(_ r: Int32) {
        #expect(unzigzag(zigzag(r)) == r)
    }
    @Test func zigzagKnownValues() {
        #expect(zigzag(0) == 0); #expect(zigzag(-1) == 1)
        #expect(zigzag(1) == 2);  #expect(zigzag(-2) == 3)
    }
    @Test func riceExampleFromRFC() throws {
        // RFC §9.2.7.2: folded 38, m=3 → code word 0b00001110.
        var w = BitWriter()
        // Emit the residual whose folded value is 38: unzigzag(38) = 19.
        riceEncodePartition([unzigzag(38)][...], m: 3, into: &w)
        #expect(w.bytes.first == 0b00001110)
    }
    @Test(arguments: [0, 0x7F, 0x80, 0x7FF, 0x800, 0xFFFF, 0x1_0000, 0x1F_FFFF, 51_000_000_000])
    func codedNumberRoundTrips(_ value: UInt64) throws {
        var w = BitWriter(); writeCodedNumber(value, into: &w); w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        #expect(try readCodedNumber(from: &r) == value)
    }
    @Test func codedNumberRFCWorkedExample() throws {
        // RFC §9.1.5: 51 billion samples → the 7-byte 0xFE-lead sequence given in the RFC.
        var w = BitWriter(); writeCodedNumber(51_000_000_000, into: &w)
        #expect(w.bytes == [0b11111110, 0b10101111, 0b10011111, 0b10110101, 0b10100011, 0b10111000, 0b10000000])
    }
}
```

## 42. Metadata Round-Trip Tests

```swift
@Suite struct MetadataTests {
    @Test func streamInfoRoundTrips() throws {
        let si = StreamInfo(minBlockSize: 4096, maxBlockSize: 4096,
                            minFrameSize: 14, maxFrameSize: 8192,
                            sampleRate: 44100, channelCount: 2, bitDepth: 16,
                            totalSamples: 441000, md5: (0..<16).map { UInt8($0) })
        var w = BitWriter(); MetadataWriter.writeStreamInfo(si, isLast: true, into: &w)
        var r = BitReader(InMemorySource(w.bytes))
        let blocks = try MetadataReader.readAll(from: &r)
        #expect(blocks.count == 1)
        guard case let .streamInfo(decoded) = blocks[0] else { Issue.record("not streaminfo"); return }
        #expect(decoded == si)
    }

    @Test func vorbisCommentUsesLittleEndianLengths() throws {
        var vc = VorbisComment(vendor: "SwiftFlac 1.0")
        vc.set("TITLE", "Chapter 1"); vc.set("ARTIST", "Public Domain")
        var w = BitWriter(); MetadataWriter.writeVorbisComment(vc, isLast: true, into: &w)
        // Byte 4 onward begins the vendor length as LE u(32).
        let body = Array(w.bytes.dropFirst(4))
        let vendorLen = UInt32(body[0]) | UInt32(body[1]) << 8 | UInt32(body[2]) << 16 | UInt32(body[3]) << 24
        #expect(Int(vendorLen) == Array("SwiftFlac 1.0".utf8).count)
        var r = BitReader(InMemorySource(w.bytes))
        guard case let .vorbisComment(back) = try MetadataReader.readAll(from: &r)[0] else {
            Issue.record("not vorbis"); return
        }
        #expect(back.get("title") == "Chapter 1")   // case-insensitive lookup
    }

    @Test func seekTableOffsetsAndOrdering() throws {
        let st = SeekTable(points: [
            .init(sampleNumber: 0, byteOffset: 0, frameSamples: 4096),
            .init(sampleNumber: 4096, byteOffset: 9000, frameSamples: 4096),
            .placeholder,
        ])
        var w = BitWriter(); MetadataWriter.writeSeekTable(st, isLast: false, into: &w)
        var r = BitReader(InMemorySource(w.bytes))
        guard case let .seekTable(back) = try MetadataReader.readAll(from: &r)[0] else {
            Issue.record("not seektable"); return
        }
        #expect(back.points.count == 3)
        #expect(back.points.last!.isPlaceholder)
        // Ascending, unique by sample number (excluding placeholders).
        let realSamples = back.points.filter { !$0.isPlaceholder }.map { $0.sampleNumber }
        #expect(realSamples == realSamples.sorted())
        #expect(Set(realSamples).count == realSamples.count)
    }

    @Test func forbiddenMetadataType127Rejected() {
        var w = BitWriter()
        w.writeBit(1); w.writeBits(127, 7); w.writeBits(0, 24)   // last, type 127, len 0
        var r = BitReader(InMemorySource(w.bytes))
        #expect(throws: FLACError.self) { _ = try MetadataReader.readAll(from: &r) }
    }
}
```

## 43. Frame & Subframe Tests

```swift
@Suite struct SubframeTests {

    // Round-trip a single subframe at a chosen type by encoding then decoding it in isolation.
    func roundTripSubframe(_ samples: [Int32], bitDepth: Int, options: FLACEncodeOptions) throws -> [Int32] {
        var w = BitWriter()
        let (bits, _) = SubframeEncoder.encode(subblock: samples, bitDepth: bitDepth, options: options)
        w = bits; w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        return try SubframeReader.read(blockSize: samples.count, subframeBitDepth: bitDepth, from: &r)
    }

    @Test func constantSubframeForSilence() throws {
        let x = [Int32](repeating: 0, count: 4096)
        #expect(try roundTripSubframe(x, bitDepth: 16, options: .init()) == x)
    }

    @Test func constantSubframeForDC() throws {
        let x = [Int32](repeating: 12345, count: 1024)
        #expect(try roundTripSubframe(x, bitDepth: 16, options: .init()) == x)
    }

    @Test func fixedPredictorForRamp() throws {
        // A linear ramp is exactly predicted by the order-1/2 fixed predictor.
        let x = (0..<2048).map { Int32($0 * 3 - 1000) }
        #expect(try roundTripSubframe(x, bitDepth: 20, options: .init(preset: .high)) == x)
    }

    @Test func lpcForSinusoid() throws {
        // A quantized sinusoid exercises the LPC path.
        let x = (0..<4096).map { Int32((sin(Double($0) * 0.05) * 12000).rounded()) }
        var opts = FLACEncodeOptions(); opts.preset = .maximum
        #expect(try roundTripSubframe(x, bitDepth: 16, options: opts) == x)
    }

    @Test func verbatimForIncompressibleNoise() throws {
        var rng = SystemRandomNumberGenerator()
        let x = (0..<1024).map { _ in Int32.random(in: -32768...32767, using: &rng) }
        // Must still be lossless regardless of which type wins.
        #expect(try roundTripSubframe(x, bitDepth: 16, options: .init()) == x)
    }

    @Test func wastedBitsRecovered() throws {
        // All samples share 3 trailing zero bits.
        let base = (0..<1024).map { Int32(($0 % 200 - 100)) }
        let x = base.map { $0 << 3 }
        #expect(try roundTripSubframe(x, bitDepth: 16, options: .init(preset: .high)) == x)
    }

    @Test(arguments: [4, 8, 12, 16, 20, 24, 32])
    func fullScaleExtremesAtEachDepth(_ depth: Int) throws {
        let hi = Int32((1 << (depth - 1)) - 1), lo = Int32(-(1 << (depth - 1)))
        let x = (0..<512).map { $0 % 2 == 0 ? hi : lo }
        #expect(try roundTripSubframe(x, bitDepth: depth, options: .init(preset: .high)) == x)
    }

    @Test func lpcShiftNeverNegative_andPrecisionNeverForbidden() throws {
        // Encode many blocks; assert the emitted LPC subframes always satisfy §18.1.
        var rng = SeededRNG(seed: 42)
        for _ in 0..<50 {
            let x = (0..<4096).map { _ in Int32(rng.nextGaussian() * 8000) }
            let inspected = SubframeEncoder.encodeInspectable(subblock: x, bitDepth: 16,
                                                              options: .init(preset: .maximum))
            if case let .lpc(_, precision, shift, _, _) = inspected.chosen {
                #expect(shift >= 0 && shift <= 15)
                #expect(precision >= 1 && precision <= 15)   // 0b1111 (→16) forbidden
            }
        }
    }
}
```

## 44. Whole-File Round-Trip (Property) Tests

The core correctness guarantee. A generator produces PCM across the parameter space and signal archetypes; every case must round-trip exactly with MD5 agreement, across presets.

```swift
@Suite struct RoundTripTests {

    struct Case: CustomTestStringConvertible {
        var format: FLACStreamFormat
        var signal: Signal
        var blockSize: Int
        var preset: FLACEncodeOptions.Preset
        var testDescription: String {
            "\(signal) \(format.channelCount)ch/\(format.bitDepth)b/\(format.sampleRate)Hz b=\(blockSize) \(preset)"
        }
    }
    enum Signal: CaseIterable { case silence, dc, fullScaleSquare, impulse, whiteNoise, sinMix, ramp, realClip }

    static func matrix() -> [Case] {
        var cases: [Case] = []
        let rates = [8000, 16000, 44100, 48000, 96000, 192000]
        let depths = [4, 8, 12, 16, 20, 24, 32]
        let channels = [1, 2, 3, 6, 8]
        let blocks = [192, 512, 4096, 4608, 16384]
        for s in Signal.allCases {
            for r in rates { for d in depths { for c in channels { for b in blocks {
                // Subset guard: for r ≤ 48k, block ≤ 4608. Keep the matrix legal but broad; sample it.
                if r <= 48000 && b > 4608 { continue }
                cases.append(.init(format: .init(sampleRate: r, channelCount: c, bitDepth: d),
                                   signal: s, blockSize: b, preset: .default))
            }}}}
        }
        // Add a maximum-preset pass on a representative slice.
        for s in Signal.allCases {
            cases.append(.init(format: .init(sampleRate: 44100, channelCount: 2, bitDepth: 16),
                               signal: s, blockSize: 4096, preset: .maximum))
        }
        return cases
    }

    @Test(arguments: matrix())
    func roundTripsExactlyWithMD5(_ c: Case) throws {
        let pcm = generate(c.signal, format: c.format, frames: 5 * c.blockSize + 123) // non-multiple → short last block
        var opts = FLACEncodeOptions(); opts.preset = c.preset; opts.blockSize = c.blockSize; opts.computeMD5 = true

        var sink = InMemorySink()
        try FLACStreamEncoder.encode(pcm, options: opts, to: &sink)

        var dec = try FLACStreamDecoder(source: InMemorySource(sink.bytes))
        var out = [[Int32]](repeating: [], count: c.format.channelCount)
        while let block = try dec.nextBlock() {
            for ch in 0..<c.format.channelCount { out[ch].append(contentsOf: block.channels[ch]) }
        }
        #expect(out == pcm.channels)                       // exact losslessness
        #expect(dec.md5Verified == true)                   // encoder-written MD5 matches decoded audio
    }

    @Test func determinismByteIdentical() throws {
        let pcm = generate(.sinMix, format: .init(sampleRate: 44100, channelCount: 2, bitDepth: 16), frames: 20000)
        var a = InMemorySink(); var b = InMemorySink()
        try FLACStreamEncoder.encode(pcm, options: .init(preset: .maximum), to: &a)
        try FLACStreamEncoder.encode(pcm, options: .init(preset: .maximum), to: &b)
        #expect(a.bytes == b.bytes)                        // NFR-3
    }

    @Test func parallelEqualsSerial() throws {
        let pcm = generate(.whiteNoise, format: .init(sampleRate: 96000, channelCount: 2, bitDepth: 24), frames: 60000)
        var serial = InMemorySink(); var parallel = InMemorySink()
        var s = FLACEncodeOptions(preset: .high); s.frameParallelism = 1
        var p = s; p.frameParallelism = 8
        try FLACStreamEncoder.encode(pcm, options: s, to: &serial)
        try FLACStreamEncoder.encode(pcm, options: p, to: &parallel)
        #expect(serial.bytes == parallel.bytes)            // parallelism must not change output
    }

    @Test func seekLandsOnExactSample() throws {
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 1, bitDepth: 16)
        let pcm = generate(.ramp, format: fmt, frames: 300_000)   // ramp → sample value encodes its index
        var opts = FLACEncodeOptions(preset: .default); opts.seekTable = .everyNSamples(10_000)
        var sink = InMemorySink(); try FLACStreamEncoder.encode(pcm, options: opts, to: &sink)

        var dec = try FLACSeekableDecoder(source: InMemorySource(sink.bytes))
        for target: Int64 in [0, 9999, 10_000, 123_456, 299_999] {
            try dec.seek(toSample: target)
            let block = try #require(try dec.nextBlock())
            #expect(block.channels[0].first == pcm.channels[0][Int(target)])
        }
    }
}
```

## 45. RFC 9639 Conformance Corpus Tests

RFC 9639 Appendix D provides three fully worked example files; the xiph project additionally publishes a decoder-conformance corpus. Appendix-D tests are unconditional (the vectors are embedded); corpus tests are gated on `FLAC_CORPUS`.

```swift
@Suite struct ConformanceTests {

    @Test func rfcAppendixD_example1_streamInfoAndFrames() throws {
        let bytes = RFCVectors.example1     // embedded hex from RFC §D.1.1
        var dec = try FLACStreamDecoder(source: InMemorySource(bytes))
        // Assert the exact STREAMINFO the RFC lists in §D.1.3.
        #expect(dec.streamInfo.sampleRate == RFCVectors.example1_streamInfo.sampleRate)
        #expect(dec.streamInfo.channelCount == RFCVectors.example1_streamInfo.channelCount)
        #expect(dec.streamInfo.bitDepth == RFCVectors.example1_streamInfo.bitDepth)
        // Decode and compare to the RFC-listed reconstructed samples.
        var all = [[Int32]](repeating: [], count: dec.streamInfo.channelCount)
        while let b = try dec.nextBlock() { for c in 0..<all.count { all[c] += b.channels[c] } }
        #expect(all == RFCVectors.example1_expectedPCM)
    }

    @Test func rfcAppendixD_example2_md5Verifies() throws {
        var dec = try FLACStreamDecoder(source: InMemorySource(RFCVectors.example2))
        while try dec.nextBlock() != nil {}
        #expect(dec.md5Verified == true)   // §D.2.9
    }

    @Test func rfcAppendixD_example3_singleFrame() throws {
        var dec = try FLACStreamDecoder(source: InMemorySource(RFCVectors.example3))
        let b = try #require(try dec.nextBlock())
        #expect(b.channels == RFCVectors.example3_expectedPCM)
    }

    @Test(.enabled(if: Env.corpusDir != nil))
    func decoderConformanceCorpus() throws {
        let dir = try #require(Env.corpusDir)
        for file in try listFLACFiles(dir) {
            let bytes = try readAllBytes(file)
            var dec = try FLACStreamDecoder(source: InMemorySource(bytes))
            var produced = [[Int32]](repeating: [], count: dec.streamInfo.channelCount)
            while let b = try dec.nextBlock() { for c in 0..<produced.count { produced[c] += b.channels[c] } }
            // Corpus files carry a known MD5 in STREAMINFO; verification is the oracle.
            if dec.streamInfo.md5.contains(where: { $0 != 0 }) {
                #expect(dec.md5Verified == true, "MD5 mismatch decoding \(file)")
            }
        }
    }
}
```

## 46. Cross-Implementation Interop Tests

Gated on `FLAC_BIN`. Two directions plus a matrix of reference-encoder settings.

```swift
@Suite(.enabled(if: Env.flacBinary != nil)) struct InteropTests {

    // OUR ENCODE → REFERENCE DECODE → PCM equals input.
    @Test(arguments: [FLACEncodeOptions.Preset.fast, .default, .high, .maximum])
    func ourEncodeDecodesOnReference(_ preset: FLACEncodeOptions.Preset) throws {
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
        let pcm = generate(.sinMix, format: fmt, frames: 100_000)
        let flacBytes = try encodeToBytes(pcm, options: .init(preset: preset))
        let decodedWAV = try runFlacDecode(flacBytes)                // `flac -d`
        #expect(pcmFromWAV(decodedWAV) == pcm.channels)
    }

    // REFERENCE ENCODE → OUR DECODE → PCM equals what the reference decoder produces.
    @Test(arguments: ["-0", "-5", "-8", "-8 -e", "-8 -p", "-8 -A tukey(0.5)", "-8 -A subdivide_tukey(2)"])
    func referenceEncodeDecodesOnOurs(_ flags: String) throws {
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
        let pcm = generate(.realClip, format: fmt, frames: 200_000)
        let wav = wavFromPCM(pcm)
        let refFlac = try runFlacEncode(wav, flags: flags)          // `flac <flags>`
        var dec = try FLACStreamDecoder(source: InMemorySource(refFlac))
        var out = [[Int32]](repeating: [], count: 2)
        while let b = try dec.nextBlock() { for c in 0..<2 { out[c] += b.channels[c] } }
        #expect(out == pcm.channels)
        #expect(dec.md5Verified == true)      // the reference wrote a real MD5; ours must verify it
    }

    // VARIABLE BLOCK SIZE (decode-only support): `flac --lax --no-...` producing variable blocks.
    @Test func referenceVariableBlockSizeDecodes() throws {
        let pcm = generate(.sinMix, format: .init(sampleRate: 48000, channelCount: 2, bitDepth: 24), frames: 120_000)
        let refFlac = try runFlacEncode(wavFromPCM(pcm), flags: "--lax --variable-block-size -8")
        var dec = try FLACStreamDecoder(source: InMemorySource(refFlac))
        var out = [[Int32]](repeating: [], count: 2)
        while let b = try dec.nextBlock() { for c in 0..<2 { out[c] += b.channels[c] } }
        #expect(out == pcm.channels)
    }
}
```

## 47. Compression-Ratio Benchmark Harness

Not a pass/fail unit test in the usual sense but the **CR-8 gate**: on each corpus, `.maximum` output size must be within tolerance of a pinned `flac -8`. Runs in CI; reports a table.

```swift
@Suite(.enabled(if: Env.flacBinary != nil)) struct RatioBenchmark {
    struct Result { let name: String; let ours: Int; let reference: Int
                    var deltaPct: Double { (Double(ours) - Double(reference)) / Double(reference) * 100 } }

    @Test func maximumPresetMatchesReferenceMinus8() throws {
        var results: [Result] = []
        for clip in BenchCorpus.all {            // CD music, spoken-word/audiobook, hi-res
            let pcm = clip.pcm
            let ours = try encodeToBytes(pcm, options: .init(preset: .maximum)).count
            let ref  = try runFlacEncode(wavFromPCM(pcm), flags: "-8").count
            results.append(.init(name: clip.name, ours: ours, reference: ref))
        }
        for r in results {
            // G3: target ≤ 0.5% larger; hard ceiling ≤ 2%.
            #expect(r.deltaPct <= 2.0, "\(r.name): ours \(r.ours) vs ref \(r.reference) (\(r.deltaPct)%)")
        }
        let avg = results.map(\.deltaPct).reduce(0,+) / Double(results.count)
        print("Average size delta vs flac -8: \(String(format: "%.3f", avg))%")
        #expect(avg <= 0.5)      // aggregate target
    }
}
```

The harness also records encode/decode throughput (NFR-5/NFR-6) for regression tracking; those thresholds are asserted on the CI reference machine only, to avoid device-dependent flakiness.

## 48. Fuzz & Robustness Tests

Guarantees NFR-8: arbitrary bytes never crash, over-read, or over-allocate — only throw a typed error. Uses both mutation fuzzing (flip bytes in valid files) and structure-aware generation (declare huge lengths and see the decoder refuse rather than allocate).

```swift
@Suite struct RobustnessTests {

    @Test func arbitraryBytesNeverTrap() {
        var rng = SeededRNG(seed: 7)
        for _ in 0..<10_000 {
            let n = Int.random(in: 0...4096, using: &rng.system)
            let junk = (0..<n).map { _ in UInt8.random(in: 0...255, using: &rng.system) }
            // Must return a value or throw FLACError — never trap, hang, or over-read.
            #expect(throws: (any Error).self) {
                var dec = try FLACStreamDecoder(source: InMemorySource(junk))
                while try dec.nextBlock() != nil {}
            } || noThrowIsAlsoFine()   // some junk legitimately parses to an empty/short stream
        }
    }

    @Test func mutatedValidFilesDoNotCrash() throws {
        let base = try encodeToBytes(generate(.sinMix, format: .init(sampleRate: 44100, channelCount: 2, bitDepth: 16),
                                              frames: 20000), options: .init(preset: .default))
        var rng = SeededRNG(seed: 11)
        for _ in 0..<5000 {
            var bytes = base
            let flips = Int.random(in: 1...8, using: &rng.system)
            for _ in 0..<flips { bytes[Int.random(in: 0..<bytes.count, using: &rng.system)] ^= UInt8.random(in: 1...255, using: &rng.system) }
            // Either decodes (if the mutation was benign), or throws — but bounded and safe.
            do { var d = try FLACStreamDecoder(source: InMemorySource(bytes)); while try d.nextBlock() != nil {} }
            catch is FLACError { /* expected */ }
        }
    }

    @Test func declaredHugeLengthsAreRefusedNotAllocated() {
        // A metadata header claiming a 16 MiB body but with no bytes behind it must throw truncation,
        // not attempt a 16 MiB allocation against a 4-byte input.
        var w = BitWriter(); w.writeBit(0); w.writeBits(4, 7); w.writeBits(0xFF_FFFF, 24)  // VORBIS_COMMENT, huge len
        #expect(throws: FLACError.self) {
            var r = BitReader(InMemorySource(w.bytes)); _ = try MetadataReader.readAll(from: &r)
        }
    }

    @Test func residualOutOfRangeRejectedOnDecode() {
        // A hand-built subframe whose reconstruction would exceed the declared bit depth must be rejected.
        let crafted = CraftedStreams.residualExceedsBitDepth
        #expect(throws: FLACError.self) {
            var d = try FLACStreamDecoder(source: InMemorySource(crafted)); while try d.nextBlock() != nil {}
        }
    }

    @Test func crcMismatchIsTyped() {
        let corrupted = CraftedStreams.oneFlippedBitInFrameBody
        #expect(throws: FLACError.crcMismatch(kind: .footer16)) {
            var d = try FLACStreamDecoder(source: InMemorySource(corrupted)); while try d.nextBlock() != nil {}
        }
    }
}
```

(The `|| noThrowIsAlsoFine()` sketch denotes intent: the assertion is "terminates safely with either a value or a `FLACError`," which in real code is expressed by wrapping the call and asserting it does not trap and does not throw a non-`FLACError`. A `libFuzzer`-style entry point (`FLACDecodeFuzzTarget`) is also provided for OSS-Fuzz-style continuous fuzzing outside the unit suite.)

## 49. Continuous Integration Gates

CI enforces the architectural invariants as build failures (the Parso "rules as build invariants" convention) and runs the tiered test suites.

### 49.1 Grep/AST gates

```bash
# scripts/ci-gates.sh — fail the build on any architectural violation.
set -euo pipefail

# 1. No Foundation outside FLACIO.
if grep -rn --include=*.swift 'import Foundation' Sources \
   | grep -v '^Sources/FLACIO/'; then
  echo "❌ Foundation imported outside FLACIO"; exit 1
fi

# 2. Decoder and Encoder must not import each other.
grep -rln 'import FLACEncoder' Sources/FLACDecoder && { echo "❌ decoder imports encoder"; exit 1; } || true
grep -rln 'import FLACDecoder' Sources/FLACEncoder && { echo "❌ encoder imports decoder"; exit 1; } || true

# 3. No nondeterministic APIs feeding the codec.
if grep -rnE '\b(Hasher|arc4random|UUID\(\)|Date\(\))' Sources/FLACPrimitives Sources/FLACModel Sources/FLACDecoder Sources/FLACEncoder; then
  echo "❌ nondeterministic API in codec path"; exit 1
fi

# 4. Every source file carries the SPDX header.
missing=$(grep -rL 'SPDX-License-Identifier: LGPL-3.0-or-later' Sources --include=*.swift || true)
if [ -n "$missing" ]; then echo "❌ missing SPDX header:"; echo "$missing"; exit 1; fi

echo "✅ architecture gates passed"
```

### 49.2 Test tiers

```yaml
# .github/workflows/ci.yml (sketch)
jobs:
  core:            # runs everywhere, no external deps
    steps:
      - run: scripts/ci-gates.sh
      - run: swift test --filter 'BitIO|CRC|MD5|CodingPrimitive|Metadata|Subframe|RoundTrip|Robustness|Conformance'
  interop:         # runs where the reference tool is installed
    env: { FLAC_BIN: /usr/bin/flac, FLAC_CORPUS: ./Tests/Fixtures/corpus }
    steps:
      - run: swift test --filter 'Interop|RatioBenchmark|ConformanceTests'
  concurrency:
    steps:
      - run: swift build -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
  platforms:       # matrix over iOS/macOS/watchOS/tvOS/visionOS/Linux simulators/toolchains
    steps:
      - run: swift test    # per destination
```

The `core` tier proves losslessness, determinism, and safety with zero external dependencies, so it gates every PR. The `interop`/`RatioBenchmark` tier proves conformance and ratio parity against the pinned reference. The `concurrency` tier makes NFR-2 a build failure. The `platforms` tier proves NFR-9.

*End of Part V. The appendices provide the numerical bounds, quick-reference tables, the requirements traceability matrix, the preset table, a glossary, and the citation registry.*

---

# Part VI — Appendices

## Appendix A. Numerical Considerations & Accumulator Widths

RFC 9639 Appendix A exists because getting integer widths wrong is the most common way a from-scratch FLAC implementation silently corrupts audio or overflows. This appendix derives the widths `SwiftFlac` uses and justifies each, so the implementer can choose `Int32` vs `Int64` vs `Double` deliberately rather than defensively.

### A.1 Sample and residual widths

- **Samples** are at most 32-bit signed (bit depth ≤ 32). A side channel needs one extra bit, so an intermediate side sample can require 33 bits. The interchange type `Int32` holds every *stored* sample; side samples are formed and consumed inside `Int64` accumulators (§36), never stored in `Int32` at 33-bit magnitude. In practice the maximum *authored* depth is 32, and side handling for 32-bit input uses `Int64` throughout the stereo path.
- **Residuals** are guaranteed by §15.3 to satisfy `|r| < 2³¹`, i.e., they fit `Int32` excluding `Int32.min`. This is the RFC's deliberate design so decoders can use `Int32` for residuals and never need to negate `Int32.min`. `SwiftFlac` stores residuals as `Int32` and may call `abs()` on them safely.

### A.2 Prediction accumulator width

A linear prediction is `Σ_{j=0}^{order-1} coeff[j] · sample[n−1−j]`, before the shift. Bounding the magnitude:

- `|coeff[j]| < 2^(precision-1) ≤ 2^14` (precision ≤ 15).
- `|sample| < 2^(bitDepth-1+sideBit) ≤ 2^32` (32-bit depth plus a side bit in the worst intermediate case).
- `order ≤ 32`.

So the sum magnitude is bounded by `order · 2^14 · 2^32 = 2^5 · 2^14 · 2^32 = 2^51`. A signed 64-bit accumulator (`Int64`, range ±2^63) has ample headroom — over 4000× — so **`Int64` never overflows during prediction** for any supported parameters. This is why §32.2 and §34.6 accumulate in `Int64`. For the *subset* (order ≤ 12, depth ≤ 24, precision ≤ 15) the bound drops to `2^4 · 2^14 · 2^24 = 2^42`, even safer.

### A.3 Residual formation and reconstruction

Encode forms `r = sample[n] − (acc >> shift)`. `sample[n]` fits `Int64` trivially; `acc >> shift` is bounded by A.2; their difference fits `Int64`. The §15.3 range check (`|r| < 2³¹`) is applied *after* forming `r` in `Int64`, then `r` is narrowed to `Int32`. Decode computes `sample[n] = r + (acc >> shift)` in `Int64`, then narrows to `Int32`; the narrowing is exact because a conformant stream guarantees the reconstructed sample fits the declared bit depth (a violation is a decode error, §5/§48).

### A.4 Autocorrelation and Levinson-Durbin (floating point)

Autocorrelation sums up to `blockSize` products of windowed samples. Windowed samples are `Double`; the largest lag-0 term is `blockSize · maxSample² ≈ 2^14 · (2^31)² = 2^76`, which exceeds `Double`'s 52-bit mantissa precision but not its exponent range (~10^308). The consequence is *rounding*, not overflow, and rounding in the analysis stage only affects which (still-valid, still-lossless) predictor is chosen — never correctness. `SwiftFlac` uses `Double` (64-bit IEEE 754) for autocorrelation and Levinson-Durbin, matching the reference's numerical behavior closely enough for ratio parity. Implementations wanting bit-for-bit reproducibility across platforms must pin floating-point evaluation (no fused-multiply-add reassociation, consistent rounding); `SwiftFlac` disables FMA contraction in the analysis path to keep encode output deterministic across architectures (NFR-3).

### A.5 Rice coding widths

Folded residuals are `UInt32` (zigzag of an `Int32` residual with `|r| < 2³¹` yields `u < 2³²`). The quotient `q = u >> m` and the `m`-bit tail both fit comfortably. Unary quotients are bounded in practice (a large `q` means a poorly chosen `m`, which the optimizer avoids), but the reader/writer handle arbitrarily large `q` by looping (§27). Summation of folded values during partition costing can reach `blockSize · 2³²`; those sums use `UInt64` (§35).

### A.6 Summary table

| Quantity | Type | Worst-case magnitude | Headroom |
|---|---|---|---|
| Stored sample | `Int32` | < 2³¹ (2³² with side bit → `Int64`) | exact |
| Residual | `Int32` | < 2³¹ (excl. `Int32.min`) | exact by §15.3 |
| Prediction accumulator | `Int64` | ≤ 2⁵¹ | > 2¹² |
| Autocorrelation term | `Double` | ≤ 2⁷⁶ (rounded) | exponent-safe |
| Folded residual | `UInt32` | < 2³² | exact |
| Partition fold-sum | `UInt64` | ≤ 2⁴⁶ | > 2¹⁷ |

The single actionable rule: **accumulate predictions and residual formation in `Int64`, store samples and residuals in `Int32`, do spectral analysis in `Double`, and sum folded residuals in `UInt64`.** With these choices no supported input overflows.

## Appendix B. RFC 9639 Bitstream Quick-Reference Tables

A condensed lookup for implementers, consolidating Part II. All values per RFC 9639.

**Signature:** `fLaC` = `0x66 0x4C 0x61 0x43`.

**Metadata header:** `u(1)` last · `u(7)` type · `u(24)` body length. Types: 0 STREAMINFO, 1 PADDING, 2 APPLICATION, 3 SEEKTABLE, 4 VORBIS_COMMENT, 5 CUESHEET, 6 PICTURE, 7–126 reserved, 127 forbidden.

**STREAMINFO (34 B):** `u(16)` minBlock · `u(16)` maxBlock · `u(24)` minFrame · `u(24)` maxFrame · `u(20)` rate · `u(3)` chan−1 · `u(5)` depth−1 · `u(36)` totalSamples · `u(128)` MD5.

**Frame header:** `u(15)`=`0b111111111111100` sync · `u(1)` blocking (0 fixed / 1 var) · `u(4)` blockCode · `u(4)` rateCode · `u(4)` chanCode · `u(3)` depthCode · `u(1)`=0 · codedNumber · [uncommon block] · [uncommon rate] · `u(8)` CRC-8. First two bytes: `0xFFF8`/`0xFFF9`.

**Block code (v):** 0000 reserved · 0001 →192 · 0010–0101 →144·2ᵛ · 0110 →`u(8)`+1 · 0111 →`u(16)`+1 · 1000–1111 →2ᵛ.

**Rate code:** 0000 STREAMINFO · 0001 88.2k · 0010 176.4k · 0011 192k · 0100 8k · 0101 16k · 0110 22.05k · 0111 24k · 1000 32k · 1001 44.1k · 1010 48k · 1011 96k · 1100 `u(8)` kHz · 1101 `u(16)` Hz · 1110 `u(16)` Hz/10 · 1111 forbidden.

**Channel code:** 0000 mono · 0001 L,R · 0010–0111 3–8 ch · 1000 left-side · 1001 side-right · 1010 mid-side · 1011–1111 reserved.

**Depth code:** 000 STREAMINFO · 001 8 · 010 12 · 011 reserved · 100 16 · 101 20 · 110 24 · 111 32.

**Subframe header:** `u(1)`=0 · `u(6)` type · `u(1)` wastedFlag · [unary wasted−1]. Type: 000000 constant · 000001 verbatim · 001000–001100 fixed(v−8) · 100000–111111 lpc(v−31).

**LPC body:** `s(depth·order)` warm-up · `u(4)` precision−1 (1111 forbidden) · `s(5)` shift (≥0) · `s(precision·order)` coeffs (reverse-chronological) · residual.

**Residual:** `u(2)` method (00 4-bit / 01 5-bit) · `u(4)` partition order p · 2ᵖ partitions. Partition: param (4/5 bits; all-ones = escape). Escape: `u(5)` bitwidth b · `s(b)` samples. Rice: fold → unary(q) + `u(m)` tail. First partition holds `(block>>p)−order` samples; others `(block>>p)`.

**Frame footer:** zero-pad to byte · `u(16)` CRC-16.

**CRC-8:** poly `0x07`, init 0. **CRC-16:** poly `0x8005`, init 0. **MD5:** interleaved signed little-endian sign-extended PCM.

**Subset (≤48 kHz):** rateCode 0001–1110 · depthCode 001–111 · maxBlock ≤ 4608 · LPC order ≤ 12 · partition order ≤ 8 · defined channel layout. (General: maxBlock ≤ 16384.)

**Forbidden:** metadata type 127 · STREAMINFO block size < 16 · rateCode 1111 · block size 65536 · precision code 1111 · negative shift.

## Appendix C. Requirements Traceability Matrix

Each requirement maps to the design section(s) that satisfy it and the test(s) that verify it. This is the auditable link from Part I to Parts III–V.

| Req | Design | Test(s) |
|---|---|---|
| FR-1 decode native stream | §23.1, §37 | RoundTrip, Conformance (Appendix D), Interop (ref→ours) |
| FR-2 parse all metadata | §30.2 | MetadataTests, Conformance |
| FR-3 all subframe types | §23.3, §32 | SubframeTests (constant/DC/ramp/LPC/verbatim) |
| FR-4 reverse decorrelation | §23.2, §36.1 | RoundTrip (stereo), Interop |
| FR-5 partitioned Rice + escape | §32.3 | SubframeTests, RoundTrip, Conformance |
| FR-6 fixed & variable block size | §31.1, §37 | Interop (variable-block-size), Conformance |
| FR-7 CRC validation | §23.2, §31.1 | RobustnessTests.crcMismatchIsTyped |
| FR-8 optional MD5 verify | §37 | RoundTrip.roundTripsExactlyWithMD5, Conformance ex.2 |
| FR-9 seek | §23.4, §38.3 | RoundTrip.seekLandsOnExactSample |
| FR-10 uncommon block/rate | §31.1 | Interop, dedicated crafted-stream tests |
| FR-11 wasted-bit reconstruct | §23.3, §14.2 | SubframeTests.wastedBitsRecovered |
| FR-12 accept PCM, emit valid | §24, §38 | RoundTrip, Interop (ours→ref) |
| FR-13 STREAMINFO backfill | §38.2 | RoundTrip (md5Verified), MetadataTests |
| FR-14 subframe type choice | §24.2, §33 | SubframeTests, RatioBenchmark |
| FR-15 fixed predictors | §33.2 | SubframeTests.fixedPredictorForRamp |
| FR-16 LPC pipeline | §34 | SubframeTests.lpcForSinusoid, RatioBenchmark |
| FR-17 stereo decorrelation choice | §36.2 | RoundTrip (stereo), RatioBenchmark |
| FR-18 Rice partition search | §35 | RatioBenchmark, SubframeTests |
| FR-19 residual range → verbatim | §33.2, §34.6 | SubframeTests.verbatimForIncompressibleNoise |
| FR-20 byte-align + CRC-16 | §27.2, §38.1 | RoundTrip, Interop |
| FR-21 write seek table | §38.3 | RoundTrip.seekLandsOnExactSample, MetadataTests |
| FR-22 write Vorbis/Picture | §30.3 | MetadataTests.vorbisComment… |
| FR-23 write padding | §38.1 | MetadataTests, integration |
| FR-24 subset mode | §38.1, §18 | subset-enforcement unit tests, Interop |
| FR-25 presets + overrides | §39 | RatioBenchmark, preset unit tests |
| FR-26 exact round-trip | §23, §24 | RoundTrip.roundTripsExactlyWithMD5 |
| NFR-1 dependency purity | §19, §20 | ci-gates.sh (Foundation gate) |
| NFR-2 concurrency-clean | §25 | CI concurrency tier (warnings-as-errors) |
| NFR-3 determinism | §25.2, §27, A.4 | RoundTrip.determinism…, parallelEqualsSerial |
| NFR-4 streaming memory | §25.3, §37, §38 | memory-instrumented long-file test |
| NFR-5/6 performance | §22.5, §25.2 | RatioBenchmark throughput (CI machine) |
| NFR-7 numerical safety | §22.5, Appendix A | debug-overflow-trap test pass, RoundTrip at all depths |
| NFR-8 robustness | §26, §48 | RobustnessTests (all) |
| NFR-9 platform reach | §19 | CI platforms tier |
| NFR-10 footprint | §19, §20 | binary-size CI check |
| NFR-11 API stability | §21 | public-API snapshot test |
| NFR-12 docs | §21 | DocC build + README lint |
| CR-1 conformance corpus | §23, §37 | ConformanceTests.decoderConformanceCorpus |
| CR-2 RFC examples | §37 | ConformanceTests.rfcAppendixD_* |
| CR-3 round-trip losslessness | §24, §23 | RoundTrip (matrix) |
| CR-4 ours→ref decode | §38 | InteropTests.ourEncodeDecodesOnReference |
| CR-5 ref→ours decode | §23 | InteropTests.referenceEncodeDecodesOnOurs |
| CR-6 CRC/MD5 exactness | §28 | CRCTests, MD5Tests |
| CR-7 forbidden rejection | §26, §31, §30 | RobustnessTests, MetadataTests.forbidden… |
| CR-8 ratio parity | §34, §35, §39 | RatioBenchmark.maximumPresetMatches… |
| LR-1..4 licensing | §19, headers | ci-gates.sh (SPDX gate), manual license review |
| IR-1..5 interop | §36, §38, §18 | InteropTests, MetadataTests, Conformance |

## Appendix D. Compression-Level Preset Table (Detailed)

Concrete parameter sets. "Subset cap" columns show the value used when subset mode is active for a ≤ 48 kHz stream. Reference-flag analogues are approximate; parity is measured, not assumed (CR-8).

| Preset | maxLPCOrder (full / subset) | blockSize | apodization | orderSearch | precision | exhaustivePrecision | maxRicePartOrder (full / subset) | 5-bit Rice | stereoEval | ~ ref analogue |
|---|---|---|---|---|---|---|---|---|---|---|
| `.fastest` | 0 / 0 | 4096 | — | — | — | no | 3 / 3 | when smaller | on | ~`-0` (fixed) |
| `.fast` | 8 / 8 | 4096 | tukey(0.5) | estimate | adaptive | no | 4 / 4 | when smaller | on | ~`-3` |
| `.default` | 8 / 8 | 4096 | tukey(0.5) | estimate | adaptive | no | 5 / 5 | when smaller | on | ~`-5` |
| `.high` | 12 / 12 | 4096 | tukey(0.5) | estimate + top-3 exact | adaptive | no | 6 / 6 | when smaller | on | ~`-6/-7` |
| `.maximum` | 32 / 12 | 4096 | {tukey(0.5), subdivide_tukey(2)} | exhaustive (all orders) | exhaustive | yes | 8 / 8 | when smaller | on | ~`-8` |

Adaptive precision heuristic: `precision = clamp(2 + bitDepth/2 + floor(log2(blockSize))/2, 5, 15)`. Notes: at `.maximum` outside the subset (`--lax`, rate > 48 kHz or explicit opt-out), `maxLPCOrder` opens to 32; subset always caps at 12 for ≤ 48 kHz. `blockSize` 4096 is subset-legal for ≤ 48 kHz (≤ 4608) and a good ratio/speed point; hi-res (> 48 kHz) MAY use larger blocks up to 16384 in `.high`/`.maximum`.

## Appendix E. Glossary

- **Apodization / window** — a tapered weighting applied to a block before autocorrelation, reducing spectral leakage so the estimated predictor generalizes better.
- **Autocorrelation** — the correlation of a signal with lagged copies of itself; the input to Levinson-Durbin.
- **Block / block size** — a run of interchannel samples encoded as one frame; block size counts interchannel samples.
- **Coded number** — the frame number (fixed streams) or first-sample number (variable streams) in the frame header, in extended UTF-8.
- **Decorrelation (interchannel)** — representing stereo as mid/side or left/side or side/right to remove between-channel redundancy.
- **Escape (Rice)** — a partition stored as fixed-width raw samples instead of Rice codes, chosen when raw is smaller.
- **Fixed predictor** — one of five predefined polynomial predictors (orders 0–4) needing no stored coefficients.
- **Folded residual** — a signed residual mapped to unsigned via zigzag, so Rice coding (unsigned) applies.
- **Frame / subframe** — a frame encodes one block; it holds one subframe per channel plus header/footer.
- **Levinson-Durbin** — the recursion solving the Yule-Walker equations for LPC coefficients at all orders in O(order²).
- **LPC (linear predictive coding)** — prediction as a linear combination of past samples using stored quantized coefficients and a shift.
- **MD5** — the format's audio integrity checksum over the original interleaved little-endian PCM.
- **Noise-shaped quantization** — rounding LPC coefficients with error feedback so rounding error is spectrally shaped, preserving prediction quality.
- **Partition order** — log₂ of the number of Rice partitions in a subframe's residual.
- **Residual** — what remains after subtracting the predictor from a subblock.
- **Rice parameter (m)** — the count of least-significant bits in a Rice code word's binary tail.
- **Streamable subset** — the RFC-defined constrained profile that guarantees seekless mid-stream decoding and bounded decoder resources.
- **Warm-up samples** — the first `order` samples of a predicted subframe, stored raw.
- **Wasted bits** — trailing zero LSBs common to a subblock, factored out and restored by shifting on decode.
- **Zigzag** — the signed↔unsigned folding `r≥0→2r`, `r<0→−2r−1`.

## Appendix F. References & Citation Registry

Primary normative source and the artifacts this spec was written against.

- **[RFC 9639]** M.Q.C. van Beurden, A. Weaver, *Free Lossless Audio Codec (FLAC)*, RFC 9639, IETF, Standards Track, December 2024. The single normative source for the bitstream. All Part II tables and field widths derive from it. Code components carry the Revised BSD License (relevant to LR-2). Sections cited throughout: §5 (format principles, forbidden patterns), §7 (streamable subset), §8 (metadata), §9 (frames/subframes/residual/CRC), Appendix A (numerical considerations), Appendix B (past format changes — 5-bit Rice, non-negative shift), Appendix D (worked decoding examples, the basis for CR-2).
- **[RFC 1321]** R. Rivest, *The MD5 Message-Digest Algorithm*, April 1992. The MD5 used for STREAMINFO integrity (§17.3, §28.2).
- **[RFC 3629]** F. Yergeau, *UTF-8, a transformation format of ISO 10646*, November 2003. The base encoding that the coded number extends (§13.5, §31.3).
- **[RFC 2119] / [RFC 8174]** BCP 14 keyword conventions used for MUST/SHOULD/MAY.
- **[FLAC reference tool]** The `flac` command-line encoder/decoder from the xiph.org FLAC project. Used exclusively as an external oracle for interoperability (CR-4/CR-5) and ratio parity (CR-8) — never as a source of copied code (LR-2). Presets `-0…-8`, apodization `-A`, exhaustive model `-e`, exhaustive precision `-p`, and `--lax`/variable-block-size are exercised in Part V. The specific build used for CR-8 must be pinned and recorded per benchmark run.
- **[FLAC decoder conformance corpus]** The xiph.org-published decoder test files. Consumed by ConformanceTests when `FLAC_CORPUS` is set (CR-1).
- **[Reference implementations consulted, not copied]** `libfoxenflac` (a compact C99 decoder) and `tuffy/flac-codec` (a Rust RFC-9639-based codec) were read for structural understanding only. Per LR-3, no code from these is present in `SwiftFlac`; any future adaptation requires license verification and attribution.
- **[Apple Core Audio]** `AudioToolbox`/`kAudioFormatFLAC`. Referenced only to motivate the seek-performance goal (G4/§1.1) and as an optional interop decode target (CR-4). Not a dependency of the package.

### F.1 Provenance statement (for LR-2)

`SwiftFlac` is a clean-room implementation authored from RFC 9639. The bitstream semantics, tables, and algorithms in this specification are restatements of the RFC and of standard, long-published DSP methods (autocorrelation, the Levinson-Durbin recursion, Rice/Golomb coding, MD5, CRC). No source code from `libFLAC` or any other FLAC implementation was copied or adapted. Where RFC 9639 code components are used, the Revised BSD License text is preserved as the IETF Trust Legal Provisions require; Revised BSD is compatible with distribution of the whole under LGPL-3.0-or-later.

*End of Part VI.*

---

# Part VII — Implementation Roadmap

The package is delivered in phases, each with a hard acceptance gate. Earlier phases produce a genuinely useful, shippable artifact (a correct decoder is valuable before any encoder exists), so value lands early and risk is retired in order: correctness first, ratio parity last. Phases map to the "plan-first, commit-the-spec, hand-to-agents" workflow — each phase is a self-contained work order an implementation agent can execute against, with its own tests as the definition of done.

## Phase 0 — Foundations (`FLACPrimitives`, `FLACModel`)

**Scope.** BitReader/BitWriter (§27), CRC-8/CRC-16 (§28.1), MD5 (§28.2), zigzag/Rice primitives (§29), the interleaved-LE feeder (§28.3); all model value types (§30.1) and `FLACError` (§21.5); the byte-plumbing protocols (§21.1) and in-memory source/sink.

**Exit gate.** §41 primitive tests green (bit I/O round-trip at all widths, CRC/MD5 known-answer vectors, zigzag and coded-number round-trips including the RFC worked example for 51 billion). CI architecture gates (§49.1) active from this phase: no Foundation in these targets, SPDX headers present, no nondeterministic APIs. This phase has no audio yet; it proves the substrate is exact and deterministic.

**Risk retired.** Bit-level exactness and endianness — the errors that are hardest to debug once buried under the codec.

## Phase 1 — Decoder MVP (fixed block size, no seek)

**Scope.** Metadata reading (§30.2) for all block types; frame-header decode (§31.1) including the coded number and uncommon block/rate; subframe decode for all four types (§32); coded-residual decode with escape (§32.3); interchannel decorrelation reversal (§36.1); wasted-bit reconstruction; CRC-8/CRC-16 verification; optional MD5 verification; `FLACStreamDecoder` orchestration (§37) for fixed-block-size streams.

**Exit gate.** §42 metadata tests, §43 subframe tests (decode side), and the unconditional §45 RFC Appendix D tests (CR-2) green. Crucially, **CR-5 partial** passes: files produced by `flac -0…-8` decode on our decoder with MD5 verification succeeding — the strongest early signal that decode is conformant, obtained without writing an encoder. At the end of Phase 1 the package is already useful to Voxglass as a controllable FLAC *decoder* that fixes nothing yet but reads everything.

**Risk retired.** Format-reading conformance against real reference output.

## Phase 2 — Decoder: variable block size, seeking, robustness

**Scope.** Variable-block-size decode (coded number as sample number, uncommon block sizes per frame); `FLACSeekableDecoder` with seek-table binary search and seekless bisection (§23.4); the full robustness posture (§26, §48) — bounded allocation, typed errors, no traps, resync.

**Exit gate.** §44 seek test (`seekLandsOnExactSample`), §46 variable-block-size interop (`referenceVariableBlockSizeDecodes`), the full §45 conformance corpus (CR-1) when `FLAC_CORPUS` is present, and the entire §48 fuzz/robustness suite green (10k arbitrary-byte and 5k mutation cases terminate safely). This is the **seek-bug-fixing** milestone: constant-time seeking on long files, the concrete motivation from §1.1, is now real and measured (NFR-5).

**Risk retired.** Adversarial input safety and the seek-performance goal.

## Phase 3 — Encoder MVP (fixed + lossless, ratio not yet tuned)

**Scope.** Frame-header encode (§31.2); subframe encode for CONSTANT/VERBATIM/FIXED with predictor selection (§33.1–§33.2); Rice partition optimization (§35); stereo decorrelation selection (§36.2); `FLACStreamEncoder` orchestration with two-pass/seekable STREAMINFO backfill and seek-table writing (§38); metadata writing (§30.3). LPC is stubbed (fixed-only, equivalent to `.fastest`).

**Exit gate.** §44 round-trip property tests (CR-3) green for the **fixed-only** encoder across the full matrix, with MD5 agreement — i.e., the encoder is already *lossless and correct*, just not yet ratio-competitive. CR-4 partial: our fixed-only output decodes on the reference tool. Determinism tests (`determinismByteIdentical`) green. At Phase 3 exit, Voxglass Studio can encode correct FLAC end to end; ratio parity is the only thing outstanding.

**Risk retired.** Encode correctness and losslessness, decoupled from ratio.

## Phase 4 — LPC & Ratio Parity

**Scope.** The full linear-prediction pipeline (§34): apodization windows including a `subdivide_tukey` set, autocorrelation, Levinson-Durbin, noise-shaped quantization, order and precision search; wiring LPC candidates into the subframe decision (§33.3); the compression presets (§39, Appendix D); the `.maximum` preset targeting `flac -8`.

**Exit gate.** §47 `RatioBenchmark` meets CR-8 on all three corpora: `.maximum` within the hard ceiling (≤ 2%) per clip and the aggregate target (≤ 0.5%) on average versus a pinned `flac -8`. Full CR-4/CR-5 across presets and apodizations (`InteropTests` matrix). This is the parity milestone and the last correctness-critical phase.

**Risk retired.** Compression-ratio competitiveness — the hardest-to-estimate goal, retired against an empirical oracle.

## Phase 5 — Performance, Concurrency, Platforms

**Scope.** Frame-parallel encode via `TaskGroup` (§25.2) with `parallelEqualsSerial` determinism; hot-path optimization (buffer reuse, SIMD autocorrelation/residual where profitable, branch-lean bit I/O); the platforms matrix (NFR-9); binary-footprint trimming for watchOS (NFR-10).

**Exit gate.** NFR-5/NFR-6 throughput thresholds met on the CI reference machine; `parallelEqualsSerial` green at `frameParallelism = 8`; the CI `platforms` tier green on iOS/macOS/watchOS/tvOS/visionOS/Linux; footprint under budget. No correctness regressions (all prior gates still green).

**Risk retired.** On-device viability for multi-hour encodes on constrained hardware.

## Phase 6 — Polish & Release

**Scope.** DocC for every public symbol (NFR-12); README quick starts (encode + decode in ~10 lines each); the `FLACIO` Foundation helper target; public-API snapshot test (NFR-11); `LICENSE` finalization and per-file SPDX audit (LR-1); semantic-version tagging; the OSS-Fuzz-style fuzz entry point wired for continuous fuzzing.

**Exit gate.** DocC builds without warnings; README examples compile as tests; API snapshot locked; license review complete; v1.0.0 tagged. Package is published for portfolio consumption.

## Phasing rationale

The ordering front-loads the two things the platform does poorly (reading everything, and fast seeking) into Phases 1–2, so the decoder's value is realized before the larger encoder investment. Encode correctness (Phase 3) is separated from ratio parity (Phase 4) deliberately: a lossless-but-large encoder is a correct encoder, and proving losslessness first means the ratio work in Phase 4 can be judged purely on size, never on correctness. Performance and platform breadth (Phase 5) come after correctness is fully locked, so optimization can be validated against a frozen correctness baseline — an optimization that changes output bytes is caught immediately by the still-green round-trip and determinism suites.

---

# Part VIII — Integration & Portfolio Notes

## VIII.1 How the Parso portfolio consumes `SwiftFlac`

`SwiftFlac` is a leaf dependency: apps depend on it, it depends on nothing. Consumption is via SwiftPM. An app links `FLAC` (the umbrella product) and, if it wants file conveniences, `FLACIO`; an app that owns its own byte plumbing (e.g., streaming from CloudKit assets or a custom cache) links only `FLAC` and supplies `ByteSource`/`ByteSink` conformances, keeping Foundation out of the codec path entirely.

**Voxglass Studio (macOS, audiobook production).** The primary encode consumer. Studio takes edited narration audio and produces distributable FLAC with: a front-cover PICTURE, VORBIS_COMMENT tags (title, author, narrator, chapter), a dense SEEKTABLE (e.g., a point every few seconds so chapter scrubbing is instant), and PADDING for later tag edits. Studio uses `.maximum` for final masters (ratio matters for distribution size) and `.default` for fast preview encodes. Frame-parallel encode (`frameParallelism` = core count) keeps multi-hour masters fast on a Mac.

**Voxglass (iOS/watchOS, playback).** The primary decode consumer, and the reason seeking matters. Audiobook playback is seek-heavy (resume position, chapter jumps, scrubbing) on single files that can run many hours. `FLACSeekableDecoder` with the seek table Studio wrote gives constant-time seeks, sidestepping the Core Audio linear-seek pathology (§1.1). On watchOS the small binary footprint (NFR-10) and streaming memory bound (NFR-4) matter most; the decoder holds one block regardless of file length.

**Tonearm / Lorewave (audio playback).** Secondary decode consumers for any FLAC in their public-domain libraries; they benefit from the same controllable, dependency-free decode.

## VIII.2 The seek-table contract between Studio and the player

Because Studio and the player are both `SwiftFlac`, the seek table is a first-class contract, not a lucky interop. Studio writes seek points at a density the player's UX needs (chapter granularity plus fine scrub); the player binary-searches that table for O(1)-in-practice seeks. This is a concrete portfolio advantage: owning both ends means the encoder can be tuned for the decoder's access pattern (e.g., denser seek points near chapter boundaries via `SeekTablePlan.explicit`), something impossible when the encoder is a platform black box.

## VIII.3 Relationship to the SHA-256 content-addressing convention

The portfolio content-addresses assets with SHA-256 at the application layer. `SwiftFlac`'s FLAC-mandated MD5 and CRCs operate *inside* the file and are unrelated to that convention: the app still SHA-256-addresses the finished `.flac` blob for its cache/sync, while the codec independently uses MD5/CRC for in-format integrity. There is no conflict and no overlap; the two live at different layers. (This mirrors the portfolio rule that FLAC's integrity primitives are format obligations, not a substitute for the app's content addressing.)

## VIII.4 Packaging and licensing posture in an app

Under LGPL-3.0 (LR-1, LR-4), an app that consumes `SwiftFlac` via SwiftPM from source satisfies the relinking intent because the dependency is resolvable and rebuildable. Apps should keep the dependency as a normal SwiftPM package pin (not vendored-and-modified-in-place without publishing those modifications) and include the LGPL notice in their acknowledgements. If a future consumer needs frictionless static linking into a fully closed distribution, revisit the license choice per LR-4 (MPL-2.0 is the natural weak-copyleft alternative); for the Parso portfolio, where the apps themselves lean copyleft, LGPL-3.0 is consistent and no friction arises.

## VIII.5 Migration from the prior libFLAC plan

Voxglass had previously planned `libFLAC` (C) for iPhone FLAC export. `SwiftFlac` replaces that plan. The migration is clean: the export call site swaps a C-bridged encoder for `FLACStreamEncoder`, gaining full control over compression level, block size, seek-table density, and streaming behavior, and losing a C dependency and an opaque binary artifact. Because `SwiftFlac` is validated for interop both directions (CR-4/CR-5), any FLAC previously produced by `libFLAC` remains decodable, and any FLAC `SwiftFlac` produces is decodable by `libFLAC`-based tools — so the switch is transparent to the rest of the ecosystem. Export-quality parity is guaranteed by CR-8 (ratio within tolerance of `flac -8`, which is itself `libFLAC` at maximum standard effort).

---

# Part IX — Reference-Parity Tuning Methodology

CR-8 (ratio within tolerance of `flac -8`) is met not by reverse-engineering the reference encoder's internals but by matching the *levers* it pulls and tuning them against measured output. This part documents the method so Phase 4 is reproducible.

## IX.1 The levers that determine ratio

FLAC compression ratio is governed by a small set of decisions, each exposed as a preset parameter (§39):

1. **Predictor order search.** How many LPC orders are evaluated and how the best is chosen (estimate vs. exhaustive). Exhaustive search over orders 1–12 is the single biggest ratio lever for subset audio, and it is affordable.
2. **Apodization window(s).** Which window(s) shape the autocorrelation. The reference's higher presets evaluate multiple windows (`subdivide_tukey`) and keep the best per subframe; matching this closes most of the remaining gap after order search.
3. **Coefficient precision.** How many bits the quantized coefficients use, and whether precision is searched (`-p`). More precision helps high-order predictors on tonal material; exhaustive precision search is a small, late-stage lever.
4. **Rice partition order.** How finely the residual is partitioned so each partition gets its own parameter. Searching up to order 8 adapts the Rice parameter to local residual statistics.
5. **Stereo decorrelation.** Choosing per frame among independent/left-side/side-right/mid-side. Nearly free and always on.
6. **Block size.** Fixed at 4096 for subset ≤ 48 kHz (a good point); larger blocks for hi-res.

## IX.2 The tuning loop

Phase 4 tunes by bisection against the oracle:

1. Assemble three representative corpora: CD-audio music (varied genres), spoken-word/audiobook (the portfolio's core case — low-entropy, long silences, speech formants), and hi-res (24-bit / 96–192 kHz).
2. Encode each with `flac -8` (pinned build) → reference sizes.
3. Encode each with `SwiftFlac` `.maximum` → our sizes; compute per-clip and aggregate deltas (§47 harness).
4. If aggregate delta > 0.5% or any clip > 2%, identify the dominant gap source by ablation: re-run with order search forced exhaustive, then with the extra apodization windows, then with precision search, measuring each lever's contribution. Adjust the `.maximum` preset (Appendix D) accordingly.
5. Repeat until CR-8 holds. Record the final preset parameters and the pinned reference build in the benchmark report.

## IX.3 Why parity, not reproduction

Two correctness reasons make "match the size" the right target rather than "match the bytes." First, bit-identical reproduction would couple `SwiftFlac` to a specific `libFLAC` version's internal heuristics, which change across releases — a brittle, moving target with no correctness benefit (both encoders are already lossless). Second, the value proposition (§1.1) is *control and seek performance*, not byte-reproduction; a file that is 0.3% larger but seeks in O(1) and carries the seek table the player wants is strictly better for the portfolio than a byte-identical file from a black box. CR-8's tolerance encodes exactly this: be competitive on size, win on control.

## IX.4 Speed/ratio trade and preset guidance for consumers

Consumers pick presets by use case, not by chasing the smallest possible file:

- **Final distribution masters** (Voxglass Studio) → `.maximum`. Ratio matters; encode time is amortized once.
- **Interactive preview / on-device encode** → `.default`. Faster than real time single-threaded; ratio within a few percent of `.maximum`, imperceptible for preview.
- **Watch or battery-sensitive contexts** → `.fast`. LPC still on (order 8), good ratio, low CPU.
- **Fixed-only / lowest CPU** → `.fastest`. No LPC; largest files; useful only when CPU is the hard constraint.

The knobs on `FLACEncodeOptions` let a consumer override any single lever (e.g., keep `.default` but raise `maxRicePartitionOrder`) without adopting a whole preset, so tuning for a specific corpus is possible without forking the package.


---

# Part X — Worked End-to-End Example

To ground the abstractions, this part traces a tiny signal through encode and decode, showing the actual decisions and bit costs. It doubles as a hand-checkable oracle for the earliest implementation smoke tests. All numbers are exact.

## X.1 Input

A single mono frame, 16-bit, block size 8, samples forming a linear ramp of step 3:

```
x = [100, 103, 106, 109, 112, 115, 118, 121]
```

Sample rate 44.1 kHz, one channel, fixed block size. This is the whole audio (one short frame); a real stream would have more.

## X.2 Subframe decision (§33)

**Wasted bits (§33.1).** OR of all samples = `100|103|…|121`. Since 100 = `0b1100100` (no common trailing zero across the set — 103 is odd), `k = 0`. No wasted bits.

**Constant test.** Not all equal → not CONSTANT.

**Fixed predictors (§33.2).** Compute residuals per order:

- Order 0: residual = x itself = `[100,103,106,109,112,115,118,121]`.
- Order 1: `r[n]=x[n]−x[n−1]` = `[3,3,3,3,3,3,3]`, warm-up `[100]`.
- Order 2: `r[n]=x[n]−2x[n−1]+x[n−2]` = `[0,0,0,0,0,0]`, warm-up `[100,103]`.
- Order 3 / 4: also zero residuals, but with more warm-up samples (3 or 4 × 16 bits), so cheaper only if the residual savings outweigh the extra warm-ups — here they don't, since order 2 already reaches all-zero residuals.

**Cost each candidate** (LPC disabled for this hand-trace; fixed predictors alone are illustrative and, for an exact ramp, optimal):

*Order 2* — residuals all zero, six of them, partition order 0:
- Rice `m=0`: partition = 4-bit param + 6×(unary(0)=1) = 4 + 6 = 10 bits.
- Escape `b=0`: partition = 4-bit param (`0b1111`) + 5-bit width (`0b00000`) + 6×0 = 9 bits. **Escape wins.**
- Coded residual = `u(2)` method + `u(4)` partition order + 9 = 2 + 4 + 9 = **15 bits**.
- Subframe = header (1 + 6 + 1 = 8) + warm-up (2×16 = 32) + residual (15) = **55 bits**.

*Order 1* — residuals all 3 (zigzag(3)=6), seven of them, partition order 0:
- Best Rice `m`: for folded value 6, `m=2` gives per-sample `unary(1)=2` + `2` tail = 4 bits; `m=3` also 4 bits. Seven samples × 4 = 28 bits. Partition = 4 + 28 = 32 bits.
- Coded residual = 2 + 4 + 32 = 38 bits.
- Subframe = 8 + (1×16) + 38 = **62 bits**.

*VERBATIM* — 8 + 8×16 = **136 bits**.

**Winner: FIXED order 2, 55 bits.** (An LPC pass would not beat an exact polynomial ramp that a fixed predictor already reduces to all zeros, so the encoder keeps the fixed order-2 subframe.)

## X.3 Bit layout of the subframe

```
Subframe header:
  0                     (1 bit)  mandatory zero
  001010                (6 bits) fixed predictor, order 2  (0b001000 + 2)
  0                     (1 bit)  wasted-bits flag = 0
Warm-up samples (s(16) each):
  0000000001100100      (16 bits) = 100
  0000000001100111      (16 bits) = 103
Coded residual:
  00                    (2 bits)  method: 4-bit Rice parameters
  0000                  (4 bits)  partition order 0 → 1 partition
  1111                  (4 bits)  Rice parameter = escape
  00000                 (5 bits)  escaped bit width b = 0 (all residuals zero)
  (no residual bits, since b = 0)
```

Total subframe = 1+6+1 + 16+16 + 2+4+4+5 = **55 bits**, matching X.2.

## X.4 Frame assembly (§31.2, §38)

The frame header for this mono, 44.1 kHz, 16-bit, fixed-block-size, block-size-8 frame:

```
111111111111100        (15 bits) sync
0                       (1 bit)  fixed block size
0111                    (4 bits) block size: uncommon 16-bit stored (8 isn't a common code)
1001                    (4 bits) sample rate: 44.1 kHz
0000                    (4 bits) channels: mono
100                     (3 bits) bit depth: 16
0                       (1 bit)  reserved
00000000                (8 bits) coded number: frame 0 (single byte)
0000000000000111        (16 bits) uncommon block size − 1 = 7  (block size 8)
CRC-8                   (8 bits) over all header bytes above
```

(Block size 8 has no common 4-bit code, so the `0b0111` "uncommon 16-bit" form stores `8 − 1 = 7`.) After the header comes the 55-bit subframe, then zero-padding to the next byte boundary, then the 16-bit frame-footer CRC over the whole byte-aligned frame. The stream is `fLaC` + a STREAMINFO block (minBlock=maxBlock=8, rate 44100, 1 channel, 16-bit, totalSamples 8, the MD5 of the interleaved LE PCM) with its last-block flag set, then this frame.

## X.5 Decode trace (§23, §32)

1. Read `fLaC`; parse STREAMINFO (rate 44100, mono, 16-bit, 8 samples).
2. Read frame header: sync ok; fixed; block-size code `0b0111` → read `u(16)`+1 = 8; rate 44.1 kHz; mono; 16-bit; frame number 0; verify CRC-8.
3. Read subframe: header bit 0; type `0b001010` → FIXED order 2; wasted flag 0.
4. Read 2 warm-ups: 100, 103. Reconstruct `s = [100, 103, ?, ?, ?, ?, ?, ?]`.
5. Read coded residual: method 4-bit; partition order 0; parameter `0b1111` = escape; width 0 → six zero residuals.
6. Reconstruct via order-2 fixed predictor: `s[n] = residual[n−2] + 2·s[n−1] − s[n−2]`:
   - `s[2] = 0 + 2·103 − 100 = 106`
   - `s[3] = 0 + 2·106 − 103 = 109`
   - `s[4] = 112`, `s[5] = 115`, `s[6] = 118`, `s[7] = 121`.
   Result `[100,103,106,109,112,115,118,121]` — exactly the input.
7. Byte-align; verify CRC-16.
8. If MD5 verification is on, feed `[100,103,…,121]` as interleaved LE (here just the mono samples, each 2 LE bytes) to MD5 and compare to STREAMINFO. Match.

`decode(encode(x)) == x` holds, demonstrating the round-trip contract (FR-26/CR-3) on a case simple enough to verify by hand — exactly the kind of vector Phase 0/Phase 3 smoke tests use before the property suite runs.

---

# Part XI — Decisions Register & Risk Register

## XI.1 Decisions register

The load-bearing choices, with rationale, so future maintainers understand *why* and can reopen deliberately rather than by accident.

| # | Decision | Rationale | Reopen if… |
|---|---|---|---|
| D1 | Clean-room from RFC 9639; no `libFLAC` code | Clean provenance for LGPL; RFC makes it feasible (§1.1, LR-2) | Never for provenance; the RFC is the source of truth |
| D2 | "Parity," not bit-identical output | Two encoders can differ byte-wise and both be lossless + competitive; reproduction is brittle and valueless (§1.2, IX.3) | A downstream tool ever requires byte-reproduction (none known) |
| D3 | Pure Swift, zero non-stdlib deps | Portfolio value; watchOS footprint; no C artifact (G5, NFR-1) | A pure-Swift approach ever fails a hard performance gate that only C/SIMD-intrinsics can meet (unlikely; Swift SIMD suffices) |
| D4 | Planar `[[Int32]]` PCM interchange | Matches per-channel coding; avoids interleave churn; wide enough for all depths (§21.2) | A consumer's dominant format is interleaved *and* profiling shows the boundary convert is hot (convert once at the edge instead) |
| D5 | Value-typed, no shared global state | Determinism + Swift 6 concurrency (NFR-2/3, §25) | Never |
| D6 | Decode variable block size; encode fixed only (v1) | Variable block size rarely improves ratio enough to justify search cost and is an interop hazard (NG4) | Ratio measurements ever show a material variable-block-size win on the portfolio's corpora |
| D7 | Subset default for ≤ 48 kHz | Hardware/seekless-decoder playability (IR-2, §18) | Never as a default; overridable per-encode already |
| D8 | LGPL-3.0-or-later | Library reuse under weak copyleft; consistent with portfolio's copyleft lean (LR-1) | A closed-source static-link consumer needs friction-free use (→ MPL-2.0, LR-4/VIII.4) |
| D9 | Two products: `FLAC` + `FLACIO` | Keep Foundation out of the codec path; optional file conveniences (§19, §20) | Never |
| D10 | `.maximum` targets `flac -8`, tuned empirically | Parity is measurable against an oracle; matching internals is not the goal (CR-8, IX) | The pinned reference build changes materially (re-tune, don't re-architect) |
| D11 | Own MD5/CRC in-package (no Crypto/Foundation) | `FLACPrimitives` must not import Foundation; MD5/CRC are tiny (§28, NFR-1) | Never (importing Foundation for MD5 would violate NFR-1) |
| D12 | Frame-parallel encode is opt-in, order-deterministic | Speed without sacrificing byte-determinism (NFR-3, §25.2) | Never; determinism is non-negotiable |

## XI.2 Risk register

| # | Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|---|
| R1 | LPC ratio falls short of `flac -8` | Medium | High (misses CR-8/G3) | Phase 4 ablation tuning (IX.2); exhaustive order search + multi-window apodization; tolerance has a ≤2% hard ceiling with a ≤0.5% target giving headroom |
| R2 | Floating-point non-determinism across architectures | Medium | High (breaks NFR-3) | Disable FMA contraction in analysis path (A.4); determinism tests in CI; if residual nondeterminism appears, pin analysis to fixed-point |
| R3 | Numerical overflow on 32-bit-depth / high-order edge cases | Low | High (corruption) | Appendix A width proofs; debug overflow traps; full-depth round-trip matrix (§44) |
| R4 | Robustness gap → crash/over-alloc on malformed input | Medium | High (NFR-8, security) | Structure-before-trust validation (§26); bounded allocation (§48); 10k+ fuzz cases per CI run; OSS-Fuzz entry point |
| R5 | Seek-table/offset bugs → wrong seek target | Medium | Medium | `seekLandsOnExactSample` on a ramp (value = index) makes off-by-one seeks fail loudly; offsets relative to first frame header per IR-5 |
| R6 | Coded-number (extended UTF-8) edge cases (36-bit, boundaries) | Medium | Medium | RFC worked example (51 billion) as a KAT; boundary-parameterized round-trip tests (§41.4) |
| R7 | Interop surprise on a rarely used valid feature | Low | Medium | Broad reference-encoder flag matrix (§46); conformance corpus (§45); reserved-vs-forbidden handling (§26) |
| R8 | Performance below real-time on watch/older devices | Medium | Medium | Phase 5 optimization; preset guidance (IX.4) steers constrained contexts to `.fast`/`.fastest`; streaming keeps memory flat |
| R9 | Ogg/container demand arrives post-v1 | Medium | Low | Architecture reserves a seam (NG1); native container is cleanly separable |
| R10 | LGPL static-link friction for a future consumer | Low | Low | Documented posture (VIII.4); MPL-2.0 fallback identified (LR-4) |

## XI.3 Open questions deferred to implementation

- **Exact apodization set for `.maximum`.** The precise `subdivide_tukey` subrange count that reaches parity is determined empirically in Phase 4 (IX.2), not fixed here.
- **SIMD scope.** Which of autocorrelation, residual formation, and Rice costing benefit from explicit Swift SIMD is a Phase 5 profiling question; the algorithms are specified scalar-first for clarity.
- **Seekless bisection cost bound.** For streams without a seek table over a non-seekable source, the practical seek strategy (bounded forward scan vs. refusing) is finalized in Phase 2 against real long-file behavior.


---

# Part XII — API Usage & Quick Start

The public API (§21) is meant to be obvious at the call site. This part is the README's spine: the shortest correct way to encode and decode, plus the common variations. Every snippet compiles against the API in §21 and is itself a documentation test (NFR-12).

## XII.1 Decode a file to PCM

```swift
import FLAC
import FLACIO      // FileByteSource

let source = try FileByteSource(path: "chapter-01.flac")
var decoder = try FLACStreamDecoder(source: source)

print("\(decoder.streamInfo.sampleRate) Hz, "
    + "\(decoder.streamInfo.channelCount) ch, "
    + "\(decoder.streamInfo.bitDepth)-bit")

var channels = [[Int32]](repeating: [], count: decoder.streamInfo.channelCount)
while let block = try decoder.nextBlock() {
    for c in 0..<channels.count { channels[c].append(contentsOf: block.channels[c]) }
}
if let ok = decoder.md5Verified { print(ok ? "integrity ✓" : "integrity ✗") }
```

## XII.2 Encode PCM to a file

```swift
import FLAC
import FLACIO

let format = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
let pcm = PCMBlock(format: format, channels: [leftSamples, rightSamples])  // planar Int32

var options = FLACEncodeOptions()
options.preset = .maximum                 // distribution master
options.seekTable = .everySeconds(5)      // fast chapter scrubbing
options.vorbisComment = {
    var vc = VorbisComment(vendor: "SwiftFlac 1.0")
    vc.set("TITLE", "Chapter 1"); vc.set("ARTIST", "Public Domain")
    return vc
}()

var sink = try FileByteSink(path: "chapter-01.flac")
try FLACStreamEncoder.encode(pcm, options: options, to: &sink)
```

## XII.3 Streaming encode (multi-hour, bounded memory)

```swift
var encoder = try FLACStreamEncoder(format: format, options: options)
var sink = try FileByteSink(path: "audiobook.flac")

while let block = pcmSource.nextBlock() {     // your source, any block size
    try encoder.encode(block, to: &sink)      // buffers into blockSize frames internally
}
try encoder.finish(to: &sink)                 // flushes, backfills STREAMINFO + seek table
```

Memory stays flat regardless of duration (NFR-4): the encoder holds the current block (plus a few in flight under parallelism), never the whole file.

## XII.4 Seek during playback

```swift
let source = try FileByteSource(path: "audiobook.flac")   // SeekableByteSource
var player = try FLACSeekableDecoder(source: source)

try player.seek(toSample: Int64(chapterStartSeconds) * Int64(player.streamInfo.sampleRate))
let block = try player.nextBlock()            // begins exactly at the requested sample
```

With the seek table the encoder wrote, this is bounded by the seek-point interval, not by position in the file (G4/NFR-5) — the concrete fix for the platform's linear-seek pathology.

## XII.5 Bring-your-own byte plumbing (no Foundation)

An app streaming FLAC out of its own cache supplies `ByteSource`/`ByteSink` and links only `FLAC`, keeping Foundation out entirely:

```swift
struct CacheByteSource: ByteSource {
    var cursor: CacheCursor
    mutating func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        cursor.read(into: buffer)             // your cache read
    }
}
var decoder = try FLACStreamDecoder(source: CacheByteSource(cursor: myCursor))
```

## XII.6 Enable frame-parallel encode

```swift
var options = FLACEncodeOptions(preset: .maximum)
options.frameParallelism = ProcessInfo.processInfo.activeProcessorCount
// Output is byte-identical to serial (NFR-3); only wall-clock changes.
```

## XII.7 Error handling

```swift
do {
    var d = try FLACStreamDecoder(source: source)
    while let b = try d.nextBlock() { consume(b) }
} catch let e as FLACError {
    switch e {
    case .notFLAC:                 // not a FLAC stream
    case .crcMismatch(let kind):   // corruption; kind == .header8 or .footer16
    case .md5Mismatch:             // structurally valid but audio hash disagrees
    case .truncated:               // stream ended mid-structure
    default: break
    }
}
```

Every failure is a typed `FLACError` (§21.5); the decoder never traps on data (NFR-8).

## XII.8 DocC documentation plan

Every public symbol carries DocC (NFR-12). The documentation catalog includes: a landing article ("What FLAC is and what this package does"), the two quick-start articles above (encode, decode) as runnable tutorials, an article on `FLACEncodeOptions` presets (mapping the Appendix D table to guidance from IX.4), an article on seeking and the seek-table contract (VIII.2), and an article on the licensing posture (VIII.4). Symbol docs state units and ranges explicitly (e.g., "`shift`: 0…15, arithmetic right shift") so the constraints from Part II are visible at the call site.

---

# Part XIII — Performance & Optimization Notes

The algorithms in Part IV are specified scalar-first for clarity and correctness. This part records where and how to optimize in Phase 5 without disturbing correctness or determinism. The governing rule: **any optimization that changes a single output byte is a bug, caught immediately by the still-green round-trip and determinism suites** (§44). Optimization is therefore safe to pursue aggressively behind those gates.

## XIII.1 Hot paths (where time goes)

Profiling the reference encoder and the shape of this design predict the cost centers:

1. **Autocorrelation (§34.2)** — O(blockSize × maxOrder) multiply-adds per window per subframe; the single largest encode cost at high presets, multiplied by the number of apodization windows evaluated.
2. **Residual formation (§34.6, §33.2)** — O(blockSize × order) per candidate predictor; heavy under exhaustive order search.
3. **Rice partition costing (§35)** — folding and per-partition sums across the partition-order tree.
4. **Bit I/O (§27)** — per-sample in the decoder and in residual emission; must be branch-lean.
5. **MD5 (§28.2)** — linear in bytes; unavoidable but cheap relative to LPC.

Decode is dominated by bit I/O and residual reconstruction; it is far cheaper than encode and already comfortably exceeds the NFR-5 throughput target in a straightforward implementation.

## XIII.2 SIMD opportunities

Swift's `SIMD` types (portable, no C intrinsics) apply cleanly to the arithmetic-heavy stages:

- **Autocorrelation** vectorizes over the sample index for each lag (multiply-accumulate lanes), the highest-value SIMD target.
- **Residual formation** for a fixed predictor is a small fixed convolution; the order-≤4 fixed predictors and short LPC orders vectorize over `n`.
- **Zigzag folding** of a residual array is embarrassingly parallel.

SIMD is introduced only where profiling shows benefit, and each SIMD path is validated to produce identical integer results to its scalar counterpart (integer SIMD is exact, so this is straightforward; floating-point SIMD in autocorrelation must respect the FMA-contraction rule from A.4 to preserve cross-architecture determinism).

## XIII.3 Allocation discipline

- **Reuse buffers across blocks.** The encoder and decoder keep scratch arrays (windowed samples, autocorrelation, residual candidates, the bit buffer) as members and reuse them block to block rather than allocating per frame. This keeps steady-state allocation near zero and is essential for the streaming memory bound (NFR-4).
- **Reserve capacity.** `BitWriter.bytes`, residual arrays, and the decoded-block channels reserve their expected capacity up front to avoid reallocation churn.
- **Avoid intermediate `Array` copies** in the per-sample hot loops; operate over `UnsafeBufferPointer`/`UnsafeMutableBufferPointer` slices where the profiler justifies it, keeping the safe API at the boundary.

## XIII.4 Order-search pruning

Exhaustive order search (§34.5) is the biggest ratio lever and a real cost. Two safe accelerations:

- **Estimate-then-verify.** Use the prediction-error estimate to rank orders, fully cost only the top-k (the `.high` preset does exactly this), and reserve full exhaustive search for `.maximum`. This preserves ratio at `.high` for a fraction of the cost.
- **Early-out on cost.** When costing candidates, abandon a candidate whose partial bit cost already exceeds the current best — a monotone lower bound makes this exact (never prunes a true winner).

Neither changes the *chosen* subframe versus full search at the same preset when tuned conservatively; both are validated by comparing output to the unpruned encoder on the benchmark corpora (byte-identical expected at `.maximum`, or within the preset's declared search scope at `.high`).

## XIII.5 Parallelism granularity

Frame-parallel encode (§25.2) is the coarse-grained win: frames are independent, so a `TaskGroup` scales near-linearly with cores on multi-hour encodes, which is exactly Voxglass Studio's workload. Finer-grained parallelism (within a frame, across subframes or across apodization windows) is possible but lower-value and higher-complexity; it is out of scope unless a profiling case demands it. The ordering discipline (collect by block index) keeps output byte-identical to serial regardless of parallelism, which the `parallelEqualsSerial` test enforces as a hard gate.

## XIII.6 Decoder fast path

The decoder's inner loop (read residual → reconstruct sample) benefits from:

- A **branch-lean Rice decoder**: the unary count and tail read are the per-sample cost; keeping the `BitReader` accumulator hot (refilling in a cold path, §27.1) matters more here than anywhere.
- **Specializing reconstruction by predictor order** for the common small orders, so the coefficient loop has a known trip count the compiler can unroll.
- **Skipping MD5** when the caller does not request verification (streaming players usually do not read to end), so the hash cost is not paid on seek-heavy playback.

These keep decode comfortably above the 30× real-time target (NFR-5) and leave ample headroom on constrained devices.

## XIII.7 What not to optimize

- **Do not micro-optimize the analysis floating-point** in ways that reassociate operations or enable FMA contraction — it breaks cross-architecture determinism (R2/A.4) for no correctness gain.
- **Do not replace the typed error paths with traps** in hot loops "for speed" — robustness (NFR-8) is non-negotiable and the error paths are cold by construction (they fire only on malformed input).
- **Do not cache across streams** in shared mutable state — determinism and concurrency safety (NFR-2/3) forbid it; per-instance scratch reuse gives the same benefit safely.


---

## Appendix G. Consolidated Public API Reference

Every public symbol in one place, with its contract. This is the API-stability surface (NFR-11); the public-API snapshot test pins it.

### G.1 `FLACPrimitives` (public)

```swift
protocol ByteSink { mutating func write(_ bytes: UnsafeRawBufferPointer) throws }
protocol ByteSource { mutating func read(into: UnsafeMutableRawBufferPointer) throws -> Int }
protocol SeekableByteSource: ByteSource {
    var length: Int64 { get }
    var byteOffset: Int64 { get }
    mutating func seek(toByteOffset: Int64) throws
}

struct InMemorySource: SeekableByteSource { init(_ bytes: [UInt8]) }   // for tests & small payloads
struct InMemorySink: ByteSink { var bytes: [UInt8] { get } }

// Bit I/O and integrity primitives are `internal` to the package by default; exposed to tests via @testable.
```

- `ByteSink.write` — append the given bytes; may partially buffer, but must have written all bytes by the time the enclosing encode finishes.
- `ByteSource.read` — fill up to `buffer.count` bytes, return the count read; `0` means EOF; partial reads are legal.
- `SeekableByteSource` — adds absolute byte seeking and length, required for seek-table-accelerated decode.

### G.2 `FLACModel` (public)

```swift
struct FLACStreamFormat: Sendable, Hashable { var sampleRate: Int; var channelCount: Int; var bitDepth: Int }
struct PCMBlock: Sendable { var format: FLACStreamFormat; var channels: [[Int32]]; var frameCount: Int { get } }

struct StreamInfo: Sendable, Equatable {
    var minBlockSize, maxBlockSize, minFrameSize, maxFrameSize: Int
    var sampleRate, channelCount, bitDepth: Int
    var totalSamples: Int64
    var md5: [UInt8]                              // 16 bytes
}

enum MetadataBlock: Sendable, Equatable {
    case streamInfo(StreamInfo), padding(byteCount: Int), application(id: UInt32, data: [UInt8])
    case seekTable(SeekTable), vorbisComment(VorbisComment), cueSheet(CueSheet)
    case picture(Picture), reserved(type: Int, data: [UInt8])
}

struct SeekTable: Sendable, Equatable { var points: [SeekPoint] }
struct SeekPoint: Sendable, Equatable {
    var sampleNumber: UInt64; var byteOffset: UInt64; var frameSamples: UInt16
    var isPlaceholder: Bool { get }
    static var placeholder: SeekPoint { get }
}

struct VorbisComment: Sendable, Equatable {
    init(vendor: String)
    var vendor: String
    mutating func set(_ name: String, _ value: String)      // case-insensitive name
    func get(_ name: String) -> String?                     // case-insensitive lookup
    var fields: [(name: String, value: String)] { get }
}

struct Picture: Sendable, Equatable {
    var type: PictureKind; var mediaType: String; var description: String
    var width, height, colorDepth, colorsUsed: Int
    var data: [UInt8]                                        // image bytes, or a URI when mediaType == "-->"
}
enum PictureKind: Int, Sendable { case other = 0, fileIcon = 1, otherIcon = 2, frontCover = 3, backCover = 4 /* … 0…20 */ }

struct CueSheet: Sendable, Equatable { /* read-only model in v1 */ }

enum FLACError: Error, Sendable, Equatable { /* see §21.5 */ }
```

### G.3 `FLACEncoder` (public)

```swift
enum Apodization: Sendable, Equatable { case rectangular, tukey(Double), hann, welch, subdivideTukey(parts: Int) }

struct FLACEncodeOptions: Sendable {
    enum Preset: Sendable { case fastest, fast, `default`, high, maximum }
    var preset: Preset
    var blockSize: Int
    var forceSubset: Bool?
    var maxLPCOrder: Int?
    var apodization: [Apodization]?
    var exhaustiveModelSearch: Bool?
    var qlpCoeffPrecision: Int?
    var exhaustivePrecisionSearch: Bool?
    var maxRicePartitionOrder: Int?
    var use5BitRiceParametersWhenSmaller: Bool
    var evaluateStereoDecorrelation: Bool
    var seekTable: SeekTablePlan?
    var vorbisComment: VorbisComment?
    var pictures: [Picture]
    var paddingBytes: Int
    var computeMD5: Bool
    var frameParallelism: Int
    init(preset: Preset = .default)                         // preset-derived defaults; override any field
}

enum SeekTablePlan: Sendable {
    case none, everySeconds(Double), everyNSamples(Int), pointCount(Int), explicit([Int64])
}

struct FLACStreamEncoder {
    init(format: FLACStreamFormat, options: FLACEncodeOptions) throws
    mutating func encode(_ block: PCMBlock, to sink: inout some ByteSink) throws
    mutating func finish(to sink: inout some ByteSink) throws
    static func encode(_ pcm: PCMBlock, options: FLACEncodeOptions, to sink: inout some ByteSink) throws
}
```

### G.4 `FLACDecoder` (public)

```swift
struct FLACStreamDecoder {
    init(source: consuming some ByteSource) throws
    var streamInfo: StreamInfo { get }
    var metadata: [MetadataBlock] { get }
    mutating func nextBlock() throws -> PCMBlock?
    var isAtEnd: Bool { get }
    var md5Verified: Bool? { get }
}

struct FLACSeekableDecoder {
    init(source: consuming some SeekableByteSource) throws
    var streamInfo: StreamInfo { get }
    var metadata: [MetadataBlock] { get }
    mutating func seek(toSample: Int64) throws
    mutating func nextBlock() throws -> PCMBlock?
    mutating func resync() throws -> Bool                    // skip to next valid frame after corruption
}
```

### G.5 `FLACIO` (public, Foundation-backed)

```swift
struct FileByteSource: SeekableByteSource { init(path: String) throws; init(url: URL) throws }
struct FileByteSink: ByteSink { init(path: String) throws; init(url: URL) throws; func close() throws }

extension FLACStreamDecoder { init(contentsOf url: URL) throws }
extension FLACStreamEncoder { static func encode(_ pcm: PCMBlock, options: FLACEncodeOptions, toFile url: URL) throws }
```

## Appendix H. Streamable-Subset Enforcement (Encoder)

When subset mode is active (FR-24; default for ≤ 48 kHz), the encoder enforces §18 at two points: parameter resolution (fail fast on impossible settings) and per-frame emission (guarantee each frame is subset-legal).

```swift
func enforceSubset(_ opts: inout ResolvedOptions, format: FLACStreamFormat) throws {
    // 1. Depth/rate must have frame-header codes (never defer to STREAMINFO).
    guard subsetDepthCode(format.bitDepth) != nil else {
        throw FLACError.unsupported("subset: bit depth \(format.bitDepth) has no frame-header code")
    }
    guard subsetRateCode(format.sampleRate) != nil else {
        throw FLACError.unsupported("subset: sample rate \(format.sampleRate) has no frame-header code")
    }
    // 2. Block-size caps.
    let blockCap = format.sampleRate <= 48000 ? 4608 : 16384
    if opts.blockSize > blockCap { throw FLACError.unsupported("subset: block size > \(blockCap)") }
    // 3. LPC order cap for ≤ 48 kHz.
    if format.sampleRate <= 48000 { opts.maxLPCOrder = min(opts.maxLPCOrder, 12) }
    // 4. Rice partition order cap.
    opts.maxRicePartitionOrder = min(opts.maxRicePartitionOrder, 8)
    // 5. Channel layout must be a defined one (it always is for 1–8 channels without a custom mask).
    //    Writing WAVEFORMATEXTENSIBLE_CHANNEL_MASK is refused in subset mode.
    if opts.vorbisComment?.get("WAVEFORMATEXTENSIBLE_CHANNEL_MASK") != nil {
        throw FLACError.unsupported("subset: channel mask tag breaks streamability")
    }
}
```

Per-frame, the emitter simply cannot violate the subset because the resolved options already cap order and partition order and the header writer always uses coded depth/rate. A debug assertion re-checks each emitted frame against the seven subset conditions as defense in depth; in release it is elided (the caps make violation unreachable).

## Appendix I. Error Recovery & Resynchronization

A conformant stream needs no recovery, but real files are sometimes truncated or corrupted, and a player should degrade gracefully rather than abort. `FLACSeekableDecoder.resync()` finds the next valid frame after a fault.

**Algorithm.** From the current byte position, scan forward for a candidate frame sync: a byte `0xFF` followed by `0xF8` or `0xF9` (the first two bytes of a fixed/variable frame, §13). For each candidate, attempt to parse a full frame header and verify its CRC-8. A CRC-8 pass is strong evidence of a true frame boundary (the 8-bit CRC over the whole header makes false positives rare); additionally require the decoded coded number to be consistent (monotonically after the last good frame) for extra confidence. On success, position so the next `nextBlock()` returns that frame and return `true`; on reaching EOF without a valid candidate, return `false`.

```swift
mutating func resync() throws -> Bool {
    while let pos = try scanForSyncCandidate() {          // finds 0xFF, then 0xF8/0xF9
        source.seek(toByteOffset: pos)
        if let header = try? peekValidFrameHeader() {     // parses + CRC-8 checks
            if header.codedNumber >= lastGoodCodedNumber { // plausibility
                pendingFrameStart = pos
                return true
            }
        }
        source.seek(toByteOffset: pos + 2)                // advance past this candidate
    }
    return false
}
```

**Usage.** A player catches `.crcMismatch(.footer16)` on a damaged frame, calls `resync()`, and continues — losing one frame of audio (tens of milliseconds) instead of the rest of the file. This recovery is explicitly a *player* policy layered on the strict decoder; `FLACStreamDecoder` itself treats a CRC mismatch as terminal (§26), so callers who want strictness get it and callers who want resilience opt in.

## Appendix J. Test Vector & Fixture Catalog

The fixtures the suite needs, and how each is obtained. Committed fixtures live under `Tests/Fixtures/`; large corpora are referenced by environment variable and gated (§40).

| Fixture | Source | Used by |
|---|---|---|
| RFC Appendix D example 1/2/3 bytes + expected PCM/STREAMINFO | Transcribed from RFC 9639 §D | §45 (CR-2), Part X smoke test |
| CRC-16/BUYPASS check value `0xFEE8` for `"123456789"` | Published CRC catalog | §41.2 (CR-6) |
| MD5 RFC 1321 vectors (empty, `abc`, fox) | RFC 1321 | §41.3 (CR-6) |
| Coded-number 51-billion 7-byte sequence | RFC 9639 §9.1.5 | §41.4 (R6) |
| Rice folded-38 → `0b00001110` | RFC 9639 §9.2.7.2 | §41.4 |
| Generated PCM archetypes (silence, DC, full-scale, impulse, noise, sinMix, ramp, realClip) | `generate()` deterministic generator | §43, §44 (CR-3) |
| Crafted malformed streams (huge length, out-of-range residual, flipped bit) | `CraftedStreams` builders | §48 (NFR-8, CR-7) |
| Reference-encoded files across `-0…-8`, `-e`, `-p`, `-A …`, `--lax` | Produced at test time via `FLAC_BIN` | §46 (CR-4/CR-5) |
| xiph decoder conformance corpus | External, via `FLAC_CORPUS` | §45 (CR-1) |
| Benchmark corpora (CD music, audiobook, hi-res) | Curated, via env | §47 (CR-8) |

The deterministic `generate(_:format:frames:)` produces reproducible signals from a seeded RNG so property-test failures are replayable; the `realClip` archetype is a short committed public-domain audio excerpt (fitting the portfolio's open-culture posture) exercising real speech/music statistics rather than synthetic signals.

## Appendix K. In-Place Metadata Editing

Because the encoder writes a PADDING block (FR-23, `paddingBytes`), common metadata edits — updating tags, adding a cover, refreshing the seek table — can often be done **without re-encoding audio**, by rewriting only the metadata region into the reserved padding. The rules:

1. The metadata region is a prefix of the file ending at the first frame header; audio frames and their byte offsets are unaffected by edits that stay within the region's current size.
2. Growing metadata consumes PADDING; shrinking metadata grows PADDING. As long as the net metadata size fits the original `metadata + padding` span, no frame moves and the seek table's frame offsets (relative to the first frame header) stay valid.
3. If an edit would exceed the reserved span, the file must be rewritten (frames shift), which does invalidate absolute file positions but not the seek table's *relative* offsets — so even a rewrite only requires recomputing the metadata region, not re-encoding audio.

`SwiftFlac` exposes this via a metadata-only rewrite path (a `MetadataEditor` over a `SeekableByteSource`+`ByteSink`) that reads the existing blocks, applies edits, and writes the new metadata region sized to the original span when possible. This is why Studio reserves generous `paddingBytes`: it makes later tag/cover edits cheap and non-destructive, matching the portfolio's no-lock-in, user-owns-their-files stance.


---

## Appendix L. Package Manifest & Project Scaffolding

The concrete `Package.swift` and the conventions that make the layout XcodeGen-friendly and CI-checkable.

### L.1 `Package.swift`

```swift
// swift-tools-version: 6.0
// SPDX-License-Identifier: LGPL-3.0-or-later
import PackageDescription

let package = Package(
    name: "SwiftFlac",
    platforms: [.iOS(.v17), .macOS(.v14), .watchOS(.v10), .tvOS(.v17), .visionOS(.v1)],
    products: [
        .library(name: "FLAC", targets: ["FLACDecoder", "FLACEncoder", "FLACModel", "FLACPrimitives"]),
        .library(name: "FLACIO", targets: ["FLACIO"]),
    ],
    targets: [
        .target(name: "FLACPrimitives", swiftSettings: strict),
        .target(name: "FLACModel", dependencies: ["FLACPrimitives"], swiftSettings: strict),
        .target(name: "FLACDecoder", dependencies: ["FLACPrimitives", "FLACModel"], swiftSettings: strict),
        .target(name: "FLACEncoder", dependencies: ["FLACPrimitives", "FLACModel"], swiftSettings: strict),
        .target(name: "FLACIO", dependencies: ["FLACDecoder", "FLACEncoder"], swiftSettings: strict),

        .testTarget(name: "FLACPrimitivesTests", dependencies: ["FLACPrimitives"], swiftSettings: strict),
        .testTarget(name: "FLACModelTests", dependencies: ["FLACModel"], swiftSettings: strict),
        .testTarget(name: "FLACDecoderTests", dependencies: ["FLACDecoder"], swiftSettings: strict),
        .testTarget(name: "FLACEncoderTests", dependencies: ["FLACEncoder"], swiftSettings: strict),
        .testTarget(name: "FLACRoundTripTests", dependencies: ["FLACDecoder", "FLACEncoder"], swiftSettings: strict),
        .testTarget(name: "FLACConformanceTests",
                    dependencies: ["FLACDecoder"], resources: [.copy("Fixtures")], swiftSettings: strict),
        .testTarget(name: "FLACInteropTests", dependencies: ["FLACDecoder", "FLACEncoder"], swiftSettings: strict),
    ]
)

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("StrictConcurrency"),
    .unsafeFlags(["-warnings-as-errors"], .when(configuration: .debug)),
]
```

Swift 6 language mode is implied by `swift-tools-version: 6.0`, giving complete concurrency checking package-wide (NFR-2). The `FLAC` product deliberately re-exports the four core targets so consumers write a single `import FLAC`. `FLACIO` is a separate product so consumers who supply their own byte plumbing never link it (and thus never link Foundation through this package).

### L.2 Directory & naming conventions

- One primary type per file; file name equals the type name (e.g., `BitReader.swift` → `struct BitReader`). This keeps the layout mechanically checkable and XcodeGen-project-generation friendly.
- Test files mirror source files: `BitReader.swift` ↔ `BitReaderTests.swift`, so coverage gaps are visible by directory diff.
- Every file's first line is the SPDX header (LR-1), enforced by `ci-gates.sh` (§49.1).
- No file imports Foundation outside `Sources/FLACIO/` (enforced).

### L.3 Local development commands

```bash
swift build                                            # build all targets
swift test                                             # core suite (no external deps)
FLAC_BIN=$(which flac) swift test                      # + interop & ratio benchmark
FLAC_CORPUS=./corpus FLAC_BIN=$(which flac) swift test # + conformance corpus
scripts/ci-gates.sh                                    # architecture invariants
swift build -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors   # concurrency gate
```

## Appendix M. Prediction Theory: Why Fixed and LPC Predictors Work

An implementer reasons better about the encoder with the DSP intuition behind the two predictor families. This is background, not normative, but it explains the design choices in §33–§34.

### M.1 Lossless prediction as entropy reduction

FLAC is lossless: it stores audio *exactly*, just in fewer bits. The lever is prediction. If a predictor `p[n]`, computed from already-known samples, is usually close to `x[n]`, then the residual `r[n] = x[n] − p[n]` has much smaller magnitude and much lower entropy than `x[n]` itself. Rice coding then spends few bits on small residuals. The predictor need not be *good* in an audio-quality sense — losslessness is guaranteed regardless — it only needs to make residuals small on average. A perfectly reconstructing decoder recomputes the same `p[n]` from the same past samples and adds back `r[n]`.

### M.2 Fixed predictors are discrete derivatives

The five fixed predictors (§14.5) are successive finite differences. Order 1 predicts `x[n] ≈ x[n−1]`; its residual is the first difference `Δx`. Order 2 predicts by linear extrapolation from the last two samples; its residual is the second difference `Δ²x`. Order 3 and 4 are cubic-ish extrapolations. For a signal that is locally a polynomial of degree `d`, the `(d+1)`-th difference is zero — which is exactly why the linear ramp in Part X reduces to all-zero residuals under the order-2 predictor. Real audio is locally smooth over short spans, so one of these low-order differences usually shrinks the residual substantially at essentially zero cost (no coefficients to store, just a 3-bit order). Fixed predictors are the cheap, robust baseline the encoder always evaluates (§33.2).

### M.3 LPC fits the signal's own short-term spectrum

Linear prediction generalizes fixed prediction: instead of fixed difference coefficients, it *learns* the coefficients that best predict each sample from the previous `order` samples, by modeling the block as the output of an all-pole (autoregressive) filter. The autocorrelation captures the block's short-term spectral shape; Levinson-Durbin solves for the coefficients that whiten it (flatten its spectrum), minimizing residual energy. Where a signal has strong spectral structure — a held musical note, a vowel formant in speech — LPC's learned predictor beats any fixed difference, often dramatically. The cost is storing the quantized coefficients and the shift, which is why LPC wins only when the residual savings exceed that overhead (the order-selection cost model in §34.5 weighs exactly this trade).

### M.4 Why quantization needs noise shaping

The learned coefficients are real numbers; the format stores integers with a shared shift. Naïve rounding injects error that, at high orders, can noticeably worsen prediction. Error-feedback quantization (§34.4) carries each coefficient's rounding error into the next coefficient, so the quantization noise is spectrally shaped away from where it hurts — recovering most of the ratio that naïve rounding would lose. This is the one place where "just round the coefficients" is a real bug, and it is why §34.4 is specified precisely.

### M.5 Why partitioned Rice, and why the escape

A single Rice parameter for a whole subframe is suboptimal when residual magnitude varies across the block (loud transient followed by quiet decay). Partitioning lets each region pick its own parameter, adapting to local statistics — the partition-order search (§35) finds the best granularity. The escape mechanism handles the pathological partition where even the best Rice parameter is wasteful (e.g., a run of identical or zero residuals): storing raw fixed-width (or nothing, for all-zero) is smaller. Together they make the residual coder robust across the full range of signal behavior, from silence to noise.

## Appendix N. Canonical Encoder Output Layout

The exact byte structure `SwiftFlac` emits, so output is predictable and diff-able and so the in-place metadata rules (Appendix K) are well-defined.

```
"fLaC"                                         (4 bytes)
STREAMINFO block            [last=0]           (4 + 34 bytes)   — always first (§11)
VORBIS_COMMENT block        [last=0]           (if tags present)
PICTURE block(s)            [last=0]           (if pictures present)
SEEKTABLE block             [last=0]           (if a plan is set; sized to point count)
PADDING block               [last=1]           (paddingBytes; carries the last-block flag)
FRAME 0                                        (byte-aligned)
FRAME 1
...
FRAME N-1                                       (last frame; may be a short block)
```

Ordering rationale: STREAMINFO is first by mandate. VORBIS_COMMENT and PICTURE precede the seek table and padding so that the most-frequently-edited blocks (tags, cover) sit early and, with padding last in the metadata region, edits grow into or shrink out of padding without moving frames (Appendix K). The PADDING block carries the last-block flag, so adding a new metadata block before it (within the reserved span) is a matter of shrinking padding and clearing/setting the flag appropriately. Frame offsets in the seek table are relative to the first frame header (IR-5), so they survive any metadata-region edit that keeps the region's total size within the original span. This layout is stable across encodes for identical inputs and options (NFR-3), making output files byte-diffable — a useful property for the interop and determinism tests and for anyone auditing what changed between two encodes.

---

# Document Control

**Purpose.** This specification is the single source of truth for implementing `SwiftFlac`. It is written to be executed: each part hands the next implementer (human or coding agent) exactly what they need, and Part V's tests are the definition of done for each requirement (Appendix C ties them together).

**How to use it.** Implement in the phase order of Part VII; treat each phase's exit gate as mandatory before proceeding. Consult Part II for any bitstream question, Part IV for any component algorithm, and Appendix A before choosing any integer width. When a decision seems arbitrary, Appendix XI.1 records why it was made and when to reopen it.

**Scope boundary.** v1 covers the native FLAC container, decode of all standard features, encode with fixed block size and full LPC ratio parity, and the six commonly authored metadata blocks. Ogg/Matroska encapsulation, CUESHEET authoring, and variable-block-size encoding are explicit non-goals (§2.3) with reserved seams.

**Normative anchor.** Every bitstream claim traces to RFC 9639 (Appendix F). Where this document and RFC 9639 ever disagree, RFC 9639 governs and this document is in error and should be corrected.

**License.** The package is LGPL-3.0-or-later (Part I §8, Appendix F.1). This specification document may be distributed with the package under the same license.

**Status.** Approved for implementation. Begin at Phase 0.

*End of specification.*

---

# Part XIV — Extended Worked Examples

Part X traced a fixed-predictor frame by hand. This part traces the two harder mechanisms — the LPC pipeline and mid-side decorrelation — with **real, computed** numbers, so they serve as exact test vectors for Phase 4 and Phase 3. Every value below is reproducible from the stated inputs.

## XIV.1 LPC encode trace

**Input.** A 16-sample, 16-bit period-6 tone (the kind of tonal signal where LPC beats fixed prediction):

```
x = [0, 2598, 2598, 0, -2598, -2598, 0, 2598, 2598, 0, -2598, -2598, 0, 2598, 2598, 0]
```

**Step 1 — Tukey(0.5) window (§34.1).** With `taper = floor(0.5·15/2) = 3`, the first and last 3 samples are cosine-tapered; the middle is unity. The windowed signal `wx` is `x` scaled by that envelope (fractional; kept in `Double`).

**Step 2 — Autocorrelation, lags 0–2 (§34.2).** Over `wx`:

```
autoc[0] = 48934629.0     (signal energy)
autoc[1] = 22779913.5
autoc[2] = -23623614.0
```

**Step 3 — Levinson-Durbin, order 2 (§34.3).** Solving for the order-2 predictor and negating to FLAC's convention (`lpc[0]` multiplies `x[n−1]`):

```
real lpc coeffs = [0.88121, -0.89298]
```

so the ideal prediction is `x[n] ≈ 0.88121·x[n−1] − 0.89298·x[n−2]`.

**Step 4 — Noise-shaped quantization, precision 12 (§34.4).** `cmax = 0.89298`; `frexp(cmax) → e = 0` (since `0.5 ≤ 0.89298 < 1`), so `shift = 12 − 1 − (0−1) − 1 = 11`, clamped into `[0,15]` → **shift = 11**. Error-feedback rounding of `lpc·2¹¹`:

```
quantized coeffs = [1805, -1829]   shift = 11   precision = 12
```

(Check: `1805/2048 = 0.8814`, `−1829/2048 = −0.8931` — close to the reals, with the small differences shaped by the error feedback.)

**Step 5 — Residual formation (§34.6).** Warm-ups `[0, 2598]`; for `n = 2…15`, `r[n] = x[n] − ((1805·x[n−1] − 1829·x[n−2]) >> 11)`:

```
warm-ups   = [0, 2598]
residuals  = [309, 31, -277, -308, -30, 278, 309, 31, -277, -308, -30, 278, 309, 31]
max |residual| = 309   (well within 2³¹, §15.3 satisfied)
```

**Why LPC wins here.** The order-2 *fixed* predictor (second difference) on the same tone gives residuals `[-2598, -2598, 0, 2598, 2598, 0, …]` with `Σ|r| = 25980`. The order-2 *LPC* residuals sum to `Σ|r| = 2806` — roughly **9× smaller**. Rice coding turns that magnitude reduction directly into bits saved, which is exactly why the encoder pays LPC's coefficient overhead for tonal material (the §34.5 cost model captures this trade). The zigzag-folded residuals `[618, 62, 553, 615, 59, 556, …]` then feed the Rice optimizer (XIV.3).

This 16-sample trace is small enough to hand-verify yet exercises the whole LPC path; Phase 4 uses it as a known-answer vector (given this `x`, precision 12, and Tukey(0.5), the encoder must produce exactly these quantized coefficients, shift, and residuals).

## XIV.2 Mid-side decorrelation trace

**The parity trick (§36).** Mid is stored as `(L+R) >> 1`, which discards the sum's least-significant bit when `L+R` is odd. That bit is recoverable because `side = L−R` has the *same* parity as `L+R` (their difference is `2R`, even), so `side & 1` restores it. Decode: `m = (mid << 1) | (side & 1)`, then `L = (m+side) >> 1`, `R = (m−side) >> 1`.

**Verified cases** (all reconstruct exactly, including odd sums and full-scale extremes):

| L | R | mid = (L+R)>>1 | side = L−R | recovered L | recovered R |
|---:|---:|---:|---:|---:|---:|
| 100 | 100 | 100 | 0 | 100 | 100 |
| 100 | 101 | 100 | −1 | 100 | 101 |
| 101 | 100 | 100 | 1 | 101 | 100 |
| −5 | 4 | −1 | −9 | −5 | 4 |
| 32767 | −32768 | −1 | 65535 | 32767 | −32768 |
| 0 | −1 | −1 | 1 | 0 | −1 |
| 7 | −7 | 0 | 14 | 7 | −7 |

The `L = 32767, R = −32768` row shows why the **side channel needs one extra bit**: `side = 65535` does not fit signed 16-bit; the side subframe is coded at `bitDepth + 1 = 17` bits. This is the "+1 for side channels" rule from §14 and §36, and the reason the interchange path forms and consumes side values in `Int64` (Appendix A.1). The encoder evaluates independent/left-side/side-right/mid-side and keeps the smallest sum of the pair's two subframe costs (§36.2); for a tone panned toward center, `side` is small and mid-side wins handily.

## XIV.3 Rice partition search trace

Take the LPC residuals from XIV.1 (14 values, order 2, so they belong to a block whose residual region is 14 samples). Folded (zigzag) values are `[618, 62, 553, 615, 59, 556, 618, 62, 553, 615, 59, 556, 618, 62]`.

**Partition order 0 (one partition, 14 samples).** Find the best Rice parameter `m` by the convex search (§35.2). The folded values cluster around ~500 with some ~60s; `m` near `floor(log2(mean))` is the neighborhood. Costing a few:

- `m = 9`: each code ≈ `unary(fold >> 9) + 9` tail bits; folds ~500–600 give quotient 0–1, so ~10–11 bits each → ~145 bits.
- `m = 8`: quotients 0–2 → unary 1–3 bits + 8 tail → ~150 bits.
- The optimizer evaluates `m` upward while cost decreases and stops at the minimum; here the minimum sits around `m = 9` for this particular spread.

**Partition order 1 (two partitions of 7, but the first is short by the predictor order).** With `blockSize` divisible by 2 and `(blockSize>>1) > order`, the block could split into two partitions, each getting its own `m`. Because the folded values here are fairly uniform across the block (the tone is stationary), splitting yields little gain and the extra 4-bit-per-partition parameter overhead makes order 0 competitive; the search keeps whichever total is smaller. For a *non-stationary* block (loud onset then quiet tail), the split would let the quiet partition use a much smaller `m` and win — which is the entire point of the partition-order search.

**Escape check (§35.2).** No partition here is all-zero or near-constant, so the raw/escape alternative (`paramBits + 5 + count·b`) is larger than Rice for every partition and is not chosen. Escape would win only for a partition of identical or zero residuals.

The winning `(partitionOrder, per-partition params)` plus the predictor and warm-ups gives the exact subframe bit cost that flows back to the stereo decision (§24.1) — and because that cost is *exact*, not estimated, the stereo and subframe choices are jointly optimal for the evaluated candidate set.

---

## Appendix O. Test Support Code

The helpers Part V's tests rely on, specified as real Swift so the suite is runnable, not sketched. These live in the test targets, not the shipping package.

### O.1 Deterministic signal generator

```swift
enum Signal: CaseIterable { case silence, dc, fullScaleSquare, impulse, whiteNoise, sinMix, ramp, realClip }

/// Reproducible PCM for a given signal, format, and length. Seeded so failures replay.
func generate(_ signal: Signal, format: FLACStreamFormat, frames: Int, seed: UInt64 = 0x9E3779B9) -> PCMBlock {
    let hi = Int32((1 << (format.bitDepth - 1)) - 1)
    let lo = Int32(-(1 << (format.bitDepth - 1)))
    var rng = SeededRNG(seed: seed)
    func chan(_ ch: Int) -> [Int32] {
        (0..<frames).map { i in
            switch signal {
            case .silence:        return 0
            case .dc:             return hi / 3
            case .fullScaleSquare:return i % 2 == 0 ? hi : lo
            case .impulse:        return i == frames/2 ? hi : 0
            case .whiteNoise:     return Int32.random(in: lo...hi, using: &rng.system)
            case .sinMix:
                let a = sin(Double(i) * 0.02 + Double(ch)) * Double(hi) * 0.6
                let b = sin(Double(i) * 0.11) * Double(hi) * 0.3
                return Int32((a + b).rounded())
            case .ramp:           return Int32(truncatingIfNeeded: Int64(i) % Int64(hi))   // value encodes index (seek oracle)
            case .realClip:       return RealClip.sample(channel: ch, index: i, format: format)
            }
        }
    }
    return PCMBlock(format: format, channels: (0..<format.channelCount).map(chan))
}
```

The `ramp` archetype deliberately makes each sample value equal its index (mod range) so seek tests can assert the landed sample *is* the requested index (Part XIV of §44). `realClip` returns bytes from a short committed public-domain excerpt, giving the suite real speech/music statistics.

### O.2 Seeded RNG

```swift
struct SeededRNG {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x2545F4914F6CDD1D | 1 }
    mutating func next() -> UInt64 {   // splitmix64
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    // A wrapper conforming to RandomNumberGenerator for the `using:` APIs.
    var system: SystemAdapter { SystemAdapter(owner: self) }
    struct SystemAdapter: RandomNumberGenerator { var owner: SeededRNG; mutating func next() -> UInt64 { owner.next() } }
    mutating func nextGaussian() -> Double {  // Box-Muller, for noise-shaped test signals
        let u1 = Double(next() >> 11) * (1.0 / 9007199254740992.0)
        let u2 = Double(next() >> 11) * (1.0 / 9007199254740992.0)
        return (-2 * Foundation.log(max(u1, 1e-12))).squareRoot() * cos(2 * .pi * u2)
    }
}
```

(splitmix64 gives reproducible, well-distributed values independent of platform, preserving test determinism.)

### O.3 Interop helpers (gated on `FLAC_BIN`)

```swift
/// Encode PCM to a temp WAV, invoke `flac <flags>`, return the resulting .flac bytes.
func runFlacEncode(_ wav: [UInt8], flags: String) throws -> [UInt8] {
    let dir = try tempDir()
    let inURL = dir.appendingPathComponent("in.wav"); try Data(wav).write(to: inURL)
    let outURL = dir.appendingPathComponent("out.flac")
    try shell(Env.flacBinary!, flags.split(separator: " ").map(String.init) + ["-f", "-o", outURL.path, inURL.path])
    return try [UInt8](Data(contentsOf: outURL))
}
/// Invoke `flac -d` on .flac bytes, return decoded WAV bytes.
func runFlacDecode(_ flac: [UInt8]) throws -> [UInt8] {
    let dir = try tempDir()
    let inURL = dir.appendingPathComponent("in.flac"); try Data(flac).write(to: inURL)
    let outURL = dir.appendingPathComponent("out.wav")
    try shell(Env.flacBinary!, ["-d", "-f", "-o", outURL.path, inURL.path])
    return try [UInt8](Data(contentsOf: outURL))
}
func wavFromPCM(_ pcm: PCMBlock) -> [UInt8]    // canonical PCM WAV writer (test-only)
func pcmFromWAV(_ wav: [UInt8]) -> [[Int32]]   // canonical PCM WAV reader (test-only)
func encodeToBytes(_ pcm: PCMBlock, options: FLACEncodeOptions) throws -> [UInt8] {
    var sink = InMemorySink(); try FLACStreamEncoder.encode(pcm, options: options, to: &sink); return sink.bytes
}
```

These helpers keep the interop tests (§46) and the ratio benchmark (§47) small and readable: each test is one `runFlacEncode`/`runFlacDecode` plus a PCM comparison. They import Foundation freely because they are test code, not package code (the NFR-1 Foundation gate scopes to `Sources/`, not `Tests/`).

### O.4 Crafted malformed streams

```swift
enum CraftedStreams {
    /// A structurally valid header followed by a subframe whose reconstruction exceeds the declared depth.
    static let residualExceedsBitDepth: [UInt8] = { /* hand-built per §32.2, for §48 */ }()
    /// A valid file with exactly one bit flipped inside a frame body (footer CRC must catch it).
    static let oneFlippedBitInFrameBody: [UInt8] = { /* encode then flip one payload bit */ }()
    /// A metadata header declaring a 16 MiB body with no bytes behind it (must throw, not allocate).
    static let hugeDeclaredMetadataLength: [UInt8] = { /* per §48 */ }()
}
```

Each crafted stream targets one robustness assertion (§48), so a failure points directly at the defect class (range checking, CRC coverage, or allocation guarding) rather than requiring triage. Together with the mutation and arbitrary-byte fuzzers, they make NFR-8 a concrete, enforced property rather than an aspiration.


---

## Appendix P. Reference `flac` Flag Reference & Parity Mapping

For Phase 4 (ratio parity) and the interop matrix (§46), the mapping between reference `flac` flags and the `SwiftFlac` levers they exercise. Flag→technique mappings have shifted across reference versions (notably the default apodization for high presets), so the pinned reference build must be recorded (Appendix F) and the mapping re-confirmed against it; the table below is the working model.

| `flac` flag | Meaning | `SwiftFlac` analogue |
|---|---|---|
| `-0` … `-8` | Compression presets, fast→best | `.fastest`…`.maximum` (Appendix D); `.maximum` targets `-8` |
| `-l N` | Max LPC order N | `maxLPCOrder = N` |
| `-b N` | Block size N | `blockSize = N` |
| `-m` | Try mid-side (adaptive) | part of `evaluateStereoDecorrelation` |
| `-M` | Loose mid-side | (not modeled; we always evaluate exactly) |
| `-e` | Exhaustive model (all orders) | `exhaustiveModelSearch = true` |
| `-p` | Exhaustive coefficient precision | `exhaustivePrecisionSearch = true` |
| `-q N` / `-P N` | Fixed precision / min partition | `qlpCoeffPrecision = N` / partition-order bounds |
| `-r M,N` | Rice partition order range | `maxRicePartitionOrder = N` |
| `-A "fn"` | Apodization function(s) | `apodization = [...]` (`tukey`, `subdivide_tukey`, `hann`, `welch`, …) |
| `--lax` | Allow non-subset streams | `forceSubset = false` (opens order to 32, larger blocks) |
| `--variable-block-size` | Variable block size encode | (decode-only in v1; NG4) |
| `-V` | Verify while encoding (decode-check) | our round-trip tests are the standing equivalent |
| `-d` | Decode | `FLACStreamDecoder` |
| `-f` / `-o` | Force overwrite / output path | test harness plumbing (Appendix O.3) |
| `-s` / `--totally-silent` | Suppress progress | n/a (library, not CLI) |
| `-T "name=val"` | Add a Vorbis tag | `VorbisComment.set` |
| `--picture=…` | Embed a picture | `FLACEncodeOptions.pictures` |
| `--no-seektable` / `-S …` | Seek-table control | `seekTable = .none` / `SeekTablePlan` |
| `--no-padding` / `-P N` | Padding control | `paddingBytes` |

**Parity command.** The CR-8 oracle for a clip is `flac -8 -f -o ref.flac clip.wav` versus `SwiftFlac` `.maximum`; the ablations in IX.2 layer `-e`, `-p`, and `-A` onto the reference and matching levers onto ours to attribute any gap. The interop matrix (§46) additionally decodes reference output from `-0`, `-5`, `-8`, `-8 -e`, `-8 -p`, `-8 -A tukey(0.5)`, `-8 -A "subdivide_tukey(2)"`, and `--lax --variable-block-size -8` on our decoder, covering the feature surface a real-world FLAC file might use.

## Appendix Q. Common Implementation Pitfalls

The defect classes most likely to bite a FLAC implementation, several of which are known cross-project hazards in the Parso portfolio. Each is paired with the guard that catches it. Treat this as a review checklist.

**Q.1 — Nondeterministic hashing feeding output.** Using `Hasher` (which reseeds per process) or any unordered-collection iteration to influence encoded bytes makes output non-reproducible across runs — a known cross-project defect. FLAC's own hashing is MD5, which is fully specified and deterministic; `SwiftFlac` uses only that in the format path. *Guard:* the `ci-gates.sh` nondeterminism grep (§49.1) and `determinismByteIdentical` (§44).

**Q.2 — Endianness slip in VORBIS_COMMENT.** Every FLAC integer is big-endian *except* VORBIS_COMMENT lengths, which are little-endian. Forgetting the exception corrupts tag parsing/writing. *Guard:* `vorbisCommentUsesLittleEndianLengths` (§42) asserts the on-wire byte order explicitly.

**Q.3 — Dropping the side channel's extra bit.** `side = L − R` can need `bitDepth + 1` bits (verified in XIV.2 with full-scale input). Coding the side subframe at `bitDepth` truncates and destroys losslessness for extreme samples. *Guard:* full-scale extremes round-trip test at every depth (§43) and the mid-side trace vector.

**Q.4 — Mid-side parity trick omitted.** Reconstructing `L,R` from `mid,side` requires restoring the sum's LSB from `side & 1`; skipping it corrupts every odd-sum sample. *Guard:* the XIV.2 case table (rows with odd `L+R`) as a known-answer vector.

**Q.5 — Off-by-one in the first Rice partition.** The first partition holds `(blockSize>>p) − predictorOrder` samples, not `(blockSize>>p)`. Getting this wrong misaligns the entire residual stream. *Guard:* subframe round-trip across predictor orders and partition orders (§43); conformance corpus (§45).

**Q.6 — Forgetting the Rice escape.** A partition parameter of all-ones is an escape (raw samples), not a Rice parameter of 15/31. A decoder that treats it as a parameter reads garbage; an encoder that never uses it leaves bits on the table for constant/zero partitions. *Guard:* escape is exercised by the all-zero-residual case (Part X) and constant/silence signals (§43).

**Q.7 — Negative LPC shift or forbidden precision.** The shift is `s(5)` but MUST be non-negative (0–15); the precision field `0b1111` is forbidden (max precision 15). An encoder that emits either produces a non-conformant stream. *Guard:* `lpcShiftNeverNegative_andPrecisionNeverForbidden` (§43) inspects emitted LPC subframes.

**Q.8 — `Int32.min` residual.** §15.3 excludes the most-negative value so decoders can use `Int32` and `abs()` safely. An encoder that produces `Int32.min` as a residual (or a naive `abs` on it) is a latent overflow. *Guard:* the residual-range check in encode (§34.6) and the debug overflow traps (NFR-7).

**Q.9 — Frame-sync false positives.** The 15-bit sync can appear coincidentally in a byte stream. Trusting a sync without parsing the header and checking CRC-8 causes spurious frame boundaries, especially during resync. *Guard:* resync validates via CRC-8 and coded-number plausibility (Appendix I); the mutation fuzzer (§48) stresses this.

**Q.10 — Prediction accumulator too narrow.** Accumulating predictions in `Int32` overflows for high orders/depths; Appendix A proves `Int64` is required and sufficient. *Guard:* full-depth (up to 32-bit) round-trip matrix (§44) and debug overflow traps.

**Q.11 — Floating-point reassociation breaking determinism.** Enabling FMA contraction or reordering the autocorrelation/Levinson math yields different coefficients on different CPUs, so encode output diverges across architectures. *Guard:* FMA contraction disabled in the analysis path (A.4); `determinismByteIdentical` on the CI matrix.

**Q.12 — Allocating on declared-but-absent lengths.** A malformed metadata or frame length can claim megabytes with no bytes behind it; allocating first invites a memory-exhaustion DoS. Validate declared-vs-available before allocating. *Guard:* `declaredHugeLengthsAreRefusedNotAllocated` (§48).

**Q.13 — Uncommon block size 65536.** Stored value 65535 (block size 65536) is forbidden because STREAMINFO's block-size field is `u(16)` (max 65535). Emitting it, or accepting it on decode, is a conformance error. *Guard:* forbidden-pattern rejection (§18.1, CR-7).

**Q.14 — Seek offsets relative to the wrong origin.** Seek-table byte offsets are relative to the first frame header, not the file start. Writing file-relative offsets breaks seeking in this and other tools. *Guard:* `seekLandsOnExactSample` on a ramp (§44) fails loudly on any origin error; IR-5.

Reviewers should walk this list against any new encode or decode path; every item has a test, so a green suite is evidence the pitfall is avoided, not merely that the happy path works.


---

## Appendix R. Parallel Encode Implementation

The frame-parallel encode path (§25.2, D12) shown concretely, because "parallel but byte-identical to serial" is subtle enough to warrant real code. The invariant: **output bytes depend only on block index, never on task completion order.**

```swift
// Inside FLACStreamEncoder, when options.frameParallelism > 1.
// Blocks are already carved to fixed `blockSize` (last may be short).
func encodeBlocksParallel(_ blocks: [PCMBlock], to sink: inout some ByteSink) async throws {
    let width = options.frameParallelism
    var nextToWrite = 0
    var ready: [Int: EncodedFrame] = [:]          // completed-but-not-yet-written, keyed by index

    try await withThrowingTaskGroup(of: EncodedFrame.self) { group in
        var dispatched = 0
        func fill() {                              // keep at most `width` tasks in flight
            while dispatched < blocks.count && (dispatched - nextToWrite) < width {
                let index = dispatched
                let block = blocks[index]
                let opts = options                 // value copy; each task is independent
                group.addTask { try Self.encodeOneFrame(block, index: index, options: opts) }
                dispatched += 1
            }
        }
        fill()
        for try await frame in group {
            ready[frame.index] = frame
            // Flush in strict index order so bytes are deterministic.
            while let f = ready[nextToWrite] {
                try sink.write(f.bytes)            // append this frame's bytes
                updateStreamInfoExtents(f)         // min/max frame size, total samples
                recordSeekPointsIfCrossed(f)       // seek bookkeeping in order
                ready[nextToWrite] = nil
                nextToWrite += 1
            }
            fill()                                 // top up the group
        }
    }
    // MD5 is computed separately, in block order, on the main sequence (below).
}
```

**Why this is byte-identical to serial.** Each `encodeOneFrame` is a pure function of `(block, index, options)` — no shared mutable state, so which task finishes first is irrelevant. The collector writes strictly in `nextToWrite` order, so the byte stream is the concatenation of frames in block order regardless of scheduling. STREAMINFO extents and seek points are updated in that same order. The `parallelEqualsSerial` test (§44) makes this a hard gate: any accidental order-dependence (e.g., updating a shared counter inside a task) changes the bytes and fails immediately.

**MD5 under parallelism.** MD5 is inherently sequential (each block depends on the previous state), so it is *not* computed inside the tasks. It is computed on the main sequence by feeding blocks in order (either before dispatch or in a parallel reduction that concatenates per-block message bytes in index order, then hashes). This keeps the digest identical to serial and race-free.

**Bounded memory under parallelism.** At most `width` blocks are in flight plus a small `ready` map bounded by `width` (the collector drains eagerly), so peak memory is `O(width · blockSize · channels)` — a bounded multiple of one block, preserving NFR-4 even at high parallelism.

## Appendix S. Metadata Details: Picture Types, Cuesheet, Application

Completeness for the metadata blocks whose finer details Part II summarized.

### S.1 PICTURE types (Table 13)

The 32-bit picture type takes these values (from the ID3v2 APIC lineage):

| Type | Meaning | Type | Meaning |
|---|---|---|---|
| 0 | Other | 11 | Band/orchestra |
| 1 | 32×32 PNG file icon | 12 | Composer |
| 2 | Other file icon | 13 | Lyricist/text writer |
| 3 | Front cover | 14 | Recording location |
| 4 | Back cover | 15 | During recording |
| 5 | Leaflet page | 16 | During performance |
| 6 | Media (e.g., disc label) | 17 | Movie/video screen capture |
| 7 | Lead artist/soloist | 18 | A bright colored fish |
| 8 | Artist/performer | 19 | Illustration |
| 9 | Conductor | 20 | Band/artist logotype |
| 10 | Band/orchestra | — | (21+ reserved) |

Constraints (§12.8): at most one each of types 1 and 2; type 3 (front cover) is what Studio writes for audiobooks. When the media type is the literal `-->`, the data field is a URI rather than image bytes. Width/height/color-depth/colors-used are informational and MUST NOT influence decoding. Studio populates them from the actual image for player convenience but the player treats them as hints.

### S.2 CUESHEET structure (read-only, v1)

Parsed but not authored (NG3). The block holds a media catalog number (128-byte ASCII, zero-padded), lead-in sample count (CD-DA), a CD-DA flag, then a track array. Each track carries a sample offset, a 1-byte number, a 12-byte ISRC, an audio/non-audio flag, a pre-emphasis flag, and an index-point array (each with a sample offset and an index number). The lead-out track (number 170 for CD-DA) terminates the list. `SwiftFlac` exposes the parsed structure so a consumer can present track boundaries, but writing is deferred; audiobook chapterization uses VORBIS_COMMENT and the seek table instead, which are simpler and player-friendly.

### S.3 APPLICATION block

A 32-bit IANA-registered application ID followed by opaque data. `SwiftFlac` reads it into `.application(id:data:)` and preserves it on metadata-only rewrites (Appendix K) but does not interpret the payload — that is the registering application's concern. The portfolio does not currently register an application ID; if a Parso-specific sidecar (e.g., chapter metadata beyond Vorbis tags) is ever needed, an APPLICATION block with a registered ID is the conformant vehicle, and the reserved model support is already present.

### S.4 Metadata size ceiling

Every block body is length-prefixed with `u(24)`, so no single block body exceeds 16 MiB − 1. A PICTURE embedding a large cover must stay under that ceiling; Studio downsizes covers to a reasonable resolution well within it. The decoder validates each declared length against available bytes before allocating (Q.12), so an oversized or malformed length is refused rather than trusted.


---

# Part XV — Edge Cases & Unusual-but-Valid Streams

Conformance means handling the legal-but-rare, not just the common case. This part enumerates the edge cases a robust decoder must accept and an encoder must either handle or explicitly decline, with the required behavior for each.

## XV.1 Non-audio streams (sample rate 0)

RFC 9639 permits a sample rate of 0 in STREAMINFO to denote a non-audio FLAC stream (FLAC used as a generic lossless integer-sequence container). The decoder MUST parse and decode such streams to their integer samples without treating rate 0 as an error; time-based operations (seek-by-seconds, duration) are simply undefined and the API surfaces that (seeking is by sample only). `SwiftFlac` decodes non-audio streams; it does not *author* them (NG5) — the encoder requires a non-zero rate for authored audio (`.inputOutOfRange` otherwise), since the portfolio's use cases are all audio.

## XV.2 Unknown counts (zero total samples, all-zero MD5)

STREAMINFO's total-samples field may be 0 (unknown), and the MD5 may be all-zero (unknown), both legal for streams written without knowing the length in advance (live capture, piped encode). The decoder MUST NOT treat either as an error: `totalSamples == 0` means "decode until frames run out," and an all-zero MD5 means "no integrity check available" (`md5Verified` returns nil, not false). `SwiftFlac`'s streaming encoder backfills both when it can (seekable sink, strategy A) and leaves them zero only when it genuinely cannot know them — a conformant, honest choice.

## XV.3 Tiny blocks and the last-frame exception

Block sizes 1–15 are illegal *except* in the final frame (§13.6), where a short tail is expected. The decoder MUST accept a sub-16 final block; the encoder's last frame may legitimately be short (the streaming path in §38 handles this, and STREAMINFO's min-block rule excludes the last block, §38.2). Odd block sizes force partition order 0 (block size must be divisible by `2^p`, §15); the decoder and the encoder's partition search both respect this automatically.

## XV.4 Maximum parameters

The decoder MUST handle the format's maxima: block size up to 65535 (STREAMINFO) / 32768 (common code) / 65535 (uncommon), 8 channels, 32-bit depth, LPC order 32, Rice partition order 15 (general) / 8 (subset), coefficient precision 15. Appendix A's width proofs cover the maxima; the round-trip matrix (§44) samples them. The encoder respects subset caps by default (order ≤ 12, partition ≤ 8 for ≤ 48 kHz) and opens to the maxima only in `--lax`/`.maximum`-outside-subset.

## XV.5 Multiple padding and reserved blocks

A stream may carry several PADDING blocks and reserved-type (7–126) metadata blocks. The decoder MUST accept multiples and MUST surface reserved types as opaque `.reserved(type:data:)` rather than erroring (they are legal, just unassigned). Only type 127 is forbidden (§18.1). This tolerance is what lets other tools' extensions pass through `SwiftFlac` losslessly on a metadata rewrite (Appendix K).

## XV.6 Wasted bits equal to the bit depth

If every sample in a subblock shares `k` trailing zeros and `k` equals the subframe bit depth, the subframe would have zero effective bits — which the format forbids (subframe bit depth MUST remain > 0, §14.2). In practice this only arises for an all-zero subblock, which the encoder emits as CONSTANT 0 with `k = 0` (Part X §33.1 special-case), sidestepping the degenerate wasted-bits encoding. The decoder MUST reject a subframe claiming wasted bits ≥ bit depth as malformed (§48).

## XV.7 Placeholder-only or empty seek tables

A SEEKTABLE may contain only placeholder points, or an encoder may reserve a table it never fully populates. The decoder MUST accept placeholder points (sample number `0xFFFF…F`) and MUST NOT use them as real seek targets; the binary search skips them. `SwiftFlac` writes trailing placeholders when the plan reserved more points than the stream produced (§38.3), keeping the reserved size stable for later in-place population (Appendix K).

## XV.8 Streams that legally defer rate/depth to STREAMINFO

Outside the subset, a frame header may set the rate code (`0b0000`) or depth code (`0b000`) to "get from STREAMINFO." The decoder MUST honor this by substituting the STREAMINFO value. `SwiftFlac` decodes such streams; its *encoder* never emits them in subset mode (they break streamability, §18) and uses coded rate/depth by default. This is the one place decode capability legitimately exceeds encode capability, and it is intentional.

---

## Appendix T. Forbidden-Pattern Verification Matrix

Each RFC 9639 Table 1 forbidden pattern, the exact point it is detected, the error raised, and the test that proves rejection (CR-7).

| Forbidden pattern | Detected at | Error | Test |
|---|---|---|---|
| Metadata block type 127 | metadata header parse (§30.2) | `.forbiddenPattern("metadata type 127")` | `forbiddenMetadataType127Rejected` (§42) |
| STREAMINFO min/max block size < 16 | STREAMINFO validation (§23.1, §30.2) | `.forbiddenPattern("block size < 16")` / `.invalidStreamInfo` | crafted-stream test (§48) |
| Sample rate code `0b1111` | frame header parse (§31.1) | `.forbiddenPattern("sample rate 0b1111")` | crafted frame-header test |
| Uncommon block size 65536 (stored 65535) | frame header uncommon-block parse (§31.1) | `.forbiddenPattern("block size 65536")` | crafted frame-header test |
| Coefficient precision code `0b1111` | LPC subframe parse (§32.2) | `.forbiddenPattern("qlp precision 0b1111")` | crafted LPC subframe test |
| Negative predictor shift | LPC subframe parse (§32.2) | `.forbiddenPattern("negative shift")` | crafted LPC subframe test |

The encoder side is the complement: it structurally *cannot* emit any of these (block-size and precision caps, non-negative shift by construction in §34.4, coded rate/depth in subset), and a debug assertion re-checks emitted frames as defense in depth. Thus forbidden patterns are rejected on decode and unreachable on encode — verified from both directions.

## Appendix U. Canonical Frame Byte Map (CD Audio)

A byte-by-byte map of the frame header for the most common case — 44.1 kHz, 16-bit, stereo, fixed block size 4096, mid-side decorrelation, frame number 5 — so an implementer can check their bit-packing against a concrete target.

```
Byte 0-1:  1111 1111 1111 1000    0xFFF8   sync(15)=all-ones-then-00, blocking=0 (fixed)
Byte 2:    1100 1001              0xC9     block code 1100 (=4096, i.e. 2^12), rate code 1001 (=44.1kHz)
Byte 3:    1010 100 0             0xA8     channel code 1010 (mid-side), depth 100 (=16), reserved 0
Byte 4:    0000 0101              0x05     coded number: frame 5 (single byte, value < 0x80)
Byte 5:    <crc8>                          CRC-8 over bytes 0-4
```

Notes: block size 4096 uses the common code `0b1100` (2¹²), so no uncommon-block bytes follow. Sample rate 44.1 kHz uses `0b1001`, no uncommon-rate bytes. The channel code `0b1010` selects mid-side, so subframe 0 is mid and subframe 1 is side (carried at 17-bit precision). Frame number 5 fits one byte. The header is exactly 6 bytes (bytes 0–5), all byte-aligned, so CRC-8 covers a clean 5-byte span (bytes 0–4). After byte 5 come the two subframes (mid, then side), then zero-padding to a byte boundary, then the 2-byte CRC-16 footer. An encoder emitting this exact case should produce bytes 0–4 as `FF F8 C9 A8 05`; a decoder reading `FF F8` recognizes a fixed-block-size frame immediately. This map is a useful first target for the Phase 3 encoder and Phase 1 decoder — get these five bytes right and the header machinery is sound.

## Appendix W. Future Work (Post-v1)

The v1 non-goals (§2.3), with the seam each reserves and the rough shape of a later implementation, so v1's architecture does not foreclose them.

- **Ogg-FLAC encapsulation (NG1).** RFC 9639 §10.1 maps FLAC into Ogg for streaming/muxing. A later `FLACOgg` target would wrap the existing frame encoder/decoder in Ogg page framing without touching the codec core — the byte-source/sink abstraction (§21.1) is already the right seam. Seek offsets would move to Ogg granule positions, layered above the native seek table.
- **CUESHEET authoring (NG3).** v1 reads CUESHEET; a later encoder option would author it from track boundaries. The model type already exists (§30.1); only the writer is missing. Low priority given VORBIS_COMMENT + seek table cover audiobook chapterization.
- **Variable-block-size encoding (NG4).** v1 decodes variable block size; a later encoder mode would choose block boundaries adaptively (e.g., shorter blocks at transients). This is a search-cost and ratio question to be settled by measurement on the portfolio's corpora; the frame encoder already handles arbitrary block sizes, so the change is in the block-carving policy, not the codec.
- **Explicit SIMD/accelerated kernels.** Phase 5 introduces SIMD where profitable; a later pass could add platform-tuned kernels (still pure Swift `SIMD`, no C) for autocorrelation and residual formation if profiling on target devices demands more headroom.
- **32-bit-float and DSD.** Out of scope entirely (NG5-adjacent); FLAC is an integer codec. Any float/DSD support would be a separate codec, not an extension of this one.
- **Metadata authoring UI helpers.** A higher-level `FLACMetadataDocument` type over Appendix K's editor could make tag/cover/seek-table editing ergonomic for Studio, layered above the package without changing it.

None of these require rearchitecting v1: each is either a new target above the byte abstraction (Ogg, metadata helpers), a new writer for an existing model (CUESHEET), a policy change in an existing path (variable block size), or an optimization behind the determinism gates (SIMD). The v1 boundaries were drawn so the high-value core ships first and the rest slots in without disruption.

*This concludes the `SwiftFlac` specification and its appendices.*

---

## Appendix X. Capability Comparison: `SwiftFlac` vs `libFLAC` vs Core Audio

The build-vs-wrap decision (§1.1) rests on capability differences. This table makes them concrete. "✓" = supported/good; "~" = partial/awkward; "✗" = absent/poor.

| Capability | `SwiftFlac` | `libFLAC` (C, wrapped) | Apple Core Audio |
|---|---|---|---|
| Native FLAC decode | ✓ | ✓ | ✓ |
| Native FLAC encode | ✓ | ✓ | ✓ (black box) |
| Pure Swift, no C | ✓ | ✗ | ✗ (system framework) |
| Zero non-stdlib deps | ✓ | ✗ | ✗ |
| Compression-level control | ✓ (presets + per-lever) | ✓ | ✗ |
| Block-size control | ✓ | ✓ | ✗ |
| Seek-table authoring control | ✓ (density, explicit points) | ✓ | ✗ |
| **Constant-time mid-file seek** | ✓ (honors seek table) | ✓ | ✗ (linear re-decode) |
| Streaming encode/decode, bounded memory | ✓ | ✓ | ~ |
| Deterministic byte-identical output | ✓ (NFR-3) | ~ (version-dependent) | ✗ |
| Swift 6 concurrency-clean | ✓ | n/a (C) | n/a |
| watchOS-friendly footprint | ✓ (<300 KB target) | ~ (binary size) | ✓ (system) |
| Frame-parallel encode | ✓ (opt-in, deterministic) | ~ (external) | ✗ |
| In-place metadata edit | ✓ (Appendix K) | ✓ (metaflac) | ✗ |
| Full source ownership / clean license | ✓ (LGPL, clean-room) | ~ (BSD, but C artifact) | ✗ (closed) |
| Ratio parity with `flac -8` | ✓ (target, CR-8) | ✓ (is the reference) | ~ (uncontrolled) |
| Robustness contract (typed errors, no traps) | ✓ (NFR-8) | ~ (C, caller-dependent) | ✗ (opaque failures) |
| Ogg-FLAC | ✗ (v1; seam reserved) | ✓ | ✗ |
| Variable-block-size encode | ✗ (v1; decode ✓) | ✓ | ✗ |

**Reading the table.** `SwiftFlac` matches the reference on the capabilities the portfolio needs, wins decisively on the two that motivated it (constant-time seek and full control), and wins structurally on purity, determinism, and ownership. It concedes only Ogg-FLAC and variable-block-size *encoding* in v1 — both explicit non-goals with reserved seams (Appendix W). Core Audio, the "free" option, is the weakest across the board precisely where audiobooks hurt: uncontrolled encode and linear mid-file seek. The comparison is the quantified form of §1.1's argument: the value is control, seek performance, purity, and ownership — not raw capability, where all three can technically decode a FLAC file.

## Appendix Y. Canonical STREAMINFO Byte Map

Complementing Appendix U's frame-header map, the 38-byte STREAMINFO block (4-byte metadata header + 34-byte body) for the CD-audio example (44.1 kHz, stereo, 16-bit, fixed block size 4096, total samples 441000, last metadata block), field by field. Bit widths that cross byte boundaries are noted.

```
Metadata header (4 bytes):
  Byte 0:      1 0000000        last-block flag = 1, block type = 0 (STREAMINFO)
  Byte 1-3:    00 00 22         body length = 34 (0x000022)

STREAMINFO body (34 bytes):
  Byte 4-5:    10 00            min block size = 4096  (0x1000)
  Byte 6-7:    10 00            max block size = 4096  (0x1000)
  Byte 8-10:   00 00 00         min frame size = 0 (unknown at this point) [u(24)]
  Byte 11-13:  00 20 00         max frame size = 8192 (example) [u(24)]
  Byte 14-17:  the next 20 bits are sample rate, then 3 bits channels-1, then 5 bits depth-1:
               sample rate 44100 = 0x0AC44 (20 bits)
               channels-1 = 1 (stereo), depth-1 = 15 (16-bit)
               packed: 0000 1010 1100 0100 0100 | 001 | 01111  → spans bytes 14-17
  Byte 18-22:  total samples = 441000 [u(36), spans with the preceding byte's low bits]
  Byte 23-38:  MD5 [u(128)] = 16 bytes of the audio digest
```

The sample-rate/channels/depth packing (bytes 14–17) is the fiddly part: 20 + 3 + 5 = 28 bits = 3.5 bytes, so it does not land on a byte boundary, and total-samples `u(36)` continues from mid-byte. This is exactly where a hand-rolled bit-packer goes wrong; the `BitWriter` (§27.2) handles it by construction (it packs bits, not bytes), and the `streamInfoRoundTrips` test (§42) proves the round-trip. An implementer verifying their STREAMINFO writer against this map should confirm the 28-bit rate/channels/depth group and the `u(36)` total-samples field pack correctly across their boundaries — if those two are right, the rest of STREAMINFO is trivially byte-aligned.

## Appendix Z. RFC 9639 Cross-Reference Index

A provenance index: where each RFC 9639 section is realized in this specification, for auditing that the implementation covers the normative source completely.

| RFC 9639 section | Topic | This spec |
|---|---|---|
| §1 | Introduction, scope | Part I §1 |
| §2 | Conventions, arithmetic | §4.1, §10 |
| §4 | Interchannel decorrelation | §14, §36, XIV.2 |
| §5 | Bitstream principles, forbidden patterns, unary, zigzag | §10, §15.2, §18.1, §29, Appendix T |
| §6 | Stream structure, frame sync | §11, §13 |
| §7 | Streamable subset | §18, Appendix H |
| §8.1 | Metadata header | §12.1, §30 |
| §8.2 | STREAMINFO, MD5 | §12.2, §17.3, §30, Appendix Y |
| §8.3 | PADDING | §12.3 |
| §8.4 | APPLICATION | §12.4, §S.3 |
| §8.5 | SEEKTABLE | §12.5, §38.3, IR-5 |
| §8.6 | VORBIS_COMMENT | §12.6, IR-3, Q.2 |
| §8.7 | CUESHEET | §12.7, §S.2 |
| §8.8 | PICTURE | §12.8, §S.1 |
| §9.1 | Frame header, codes, coded number, header CRC | §13, §31, Appendix U |
| §9.2 | Subframes (all types), wasted bits | §14, §32, §33 |
| §9.2.5 | Fixed predictors | §14.5, §33.2, M.2 |
| §9.2.6 | LPC subframe | §14.6, §32.2, §34 |
| §9.2.7 | Coded residual, Rice, escape, range | §15, §32.3, §35 |
| §9.3 | Frame footer CRC-16 | §16, §17.2 |
| §10.1 | Ogg mapping | NG1, Appendix W (deferred) |
| Appendix A | Numerical considerations | Appendix A |
| Appendix B | Past format changes | §14.6 (non-negative shift), §15.1 (5-bit Rice) |
| Appendix D | Worked decoding examples | §45 (CR-2), Part X |

Every normative RFC section that applies to the native container and the v1 feature set maps to a realized part of this specification. The only RFC sections without a corresponding implementation section are those covering explicit non-goals (Ogg mapping, §10.1), which are deferred with a reserved seam rather than unaddressed. This index is the auditor's tool for confirming completeness: walk the left column, and every row lands somewhere concrete.

*End of the `SwiftFlac` specification.*

---

# Part XVI — Definition of Done: Consolidated Acceptance Checklist

This is the single sign-off document. When every box is checkable with evidence (a green test, a measured number, a passing gate), v1 is done. It consolidates the phase exit gates (Part VII), the traceability matrix (Appendix C), and the correctness requirements (Part I §7) into one reviewer-facing list. Each item names its evidence.

## XVI.1 Correctness (losslessness)

- [ ] `decode(encode(x)) == x` exactly for the full generated matrix — all archetypes × {1,2,3,6,8} channels × {4,8,12,16,20,24,32} bits × representative rates and block sizes. *Evidence:* `RoundTripTests.roundTripsExactlyWithMD5` green across `matrix()`.
- [ ] Decoded MD5 equals the encoder-written STREAMINFO MD5 for every round-trip case. *Evidence:* `md5Verified == true` in the same test.
- [ ] Every subframe type round-trips: CONSTANT (silence, DC), FIXED (ramp), LPC (sinusoid), VERBATIM (noise). *Evidence:* `SubframeTests`.
- [ ] Wasted bits, full-scale extremes, and all bit depths round-trip. *Evidence:* `SubframeTests.wastedBitsRecovered`, `fullScaleExtremesAtEachDepth`.

## XVI.2 Conformance (RFC 9639)

- [ ] RFC Appendix D examples 1–3 decode to the exact STREAMINFO and PCM the RFC lists; example 2 MD5 verifies. *Evidence:* `ConformanceTests.rfcAppendixD_*` (unconditional).
- [ ] The full xiph decoder conformance corpus decodes with MD5 verification succeeding on every file in the supported feature set. *Evidence:* `ConformanceTests.decoderConformanceCorpus` green with `FLAC_CORPUS` set.
- [ ] Every RFC Table 1 forbidden pattern is rejected with a typed error where illegal. *Evidence:* Appendix T matrix; `forbiddenMetadataType127Rejected` and crafted-stream tests.
- [ ] Every RFC 9639 normative section for the native container maps to a realized implementation section. *Evidence:* Appendix Z cross-reference index, walked.

## XVI.3 Interoperability

- [ ] `SwiftFlac` output (`.fast`…`.maximum`) decodes on the reference `flac` tool to PCM identical to the input. *Evidence:* `InteropTests.ourEncodeDecodesOnReference`.
- [ ] Reference output across `-0`, `-5`, `-8`, `-8 -e`, `-8 -p`, `-8 -A tukey(0.5)`, `-8 -A subdivide_tukey(2)`, and `--lax --variable-block-size -8` decodes on `SwiftFlac` to identical PCM with MD5 verification. *Evidence:* `InteropTests.referenceEncodeDecodesOnOurs`, `referenceVariableBlockSizeDecodes`.
- [ ] Output plays on foobar2000, VLC, and Apple Music for the supported feature set. *Evidence:* manual interop pass (IR-1), recorded once per release.

## XVI.4 Compression-ratio parity (the hard target)

- [ ] `.maximum` total size is within the hard ceiling (≤ 2%) of pinned `flac -8` on **every** benchmark clip. *Evidence:* `RatioBenchmark.maximumPresetMatchesReferenceMinus8` per-clip assertion.
- [ ] `.maximum` aggregate size is within the target (≤ 0.5%) of `flac -8` averaged across all three corpora (CD music, audiobook, hi-res). *Evidence:* the aggregate assertion in the same test; recorded average printed.
- [ ] The pinned reference `flac` build and the final `.maximum` preset parameters are recorded in the benchmark report. *Evidence:* benchmark report artifact (Appendix F, IX.2).

## XVI.5 Robustness (safety)

- [ ] 10,000 arbitrary-byte inputs terminate safely — a value or a typed `FLACError`, never a trap, hang, or over-read. *Evidence:* `RobustnessTests.arbitraryBytesNeverTrap`.
- [ ] 5,000 single-to-few-bit mutations of valid files never crash. *Evidence:* `mutatedValidFilesDoNotCrash`.
- [ ] A metadata/frame length claiming far more bytes than exist throws rather than allocating. *Evidence:* `declaredHugeLengthsAreRefusedNotAllocated`.
- [ ] CRC mismatches and out-of-range residuals surface as typed errors. *Evidence:* `crcMismatchIsTyped`, `residualOutOfRangeRejectedOnDecode`.
- [ ] The OSS-Fuzz-style entry point runs clean for a sustained fuzzing session. *Evidence:* fuzz run log (Phase 6).

## XVI.6 Determinism

- [ ] Encoding the same input twice yields byte-identical output. *Evidence:* `determinismByteIdentical`.
- [ ] Parallel encode (`frameParallelism = 8`) is byte-identical to serial. *Evidence:* `parallelEqualsSerial`.
- [ ] No nondeterministic API (`Hasher`, `Date`, `UUID`, `arc4random`, unordered iteration) feeds output. *Evidence:* `ci-gates.sh` grep gate.
- [ ] Output is byte-identical across architectures (FMA contraction disabled in analysis). *Evidence:* CI matrix determinism check across arches.

## XVI.7 Performance

- [ ] Single-threaded decode > 30× real time for 16-bit/44.1 kHz stereo on the reference machine. *Evidence:* `RatioBenchmark` throughput record.
- [ ] `.default` encode faster than real time single-threaded (16-bit/44.1 kHz stereo). *Evidence:* same.
- [ ] `.maximum` encode better than 5× real time; multi-hour on-device encode validated. *Evidence:* same + a device smoke test.
- [ ] Seek with a seek table completes within one seek-point interval's decode time. *Evidence:* `seekLandsOnExactSample` timing.
- [ ] Peak memory is a bounded multiple of one block regardless of stream length. *Evidence:* memory-instrumented long-file test (NFR-4).

## XVI.8 Platform, footprint, API, docs, license

- [ ] Builds and passes the core suite on iOS 17+, macOS 14+, watchOS 10+, tvOS 17+, visionOS 1+, Linux. *Evidence:* CI `platforms` tier.
- [ ] Compiles under `-strict-concurrency=complete -warnings-as-errors`. *Evidence:* CI `concurrency` tier.
- [ ] Codec footprint (excluding tests and `FLACIO`) under 300 KB. *Evidence:* binary-size CI check.
- [ ] Public API matches the snapshot; no unplanned source-breaking change. *Evidence:* public-API snapshot test.
- [ ] Every public symbol has DocC; README encode+decode quick starts compile as tests. *Evidence:* DocC build + README lint.
- [ ] `LICENSE` (LGPL-3.0 + referenced GPL-3.0) present; every source file carries the SPDX header; provenance statement (F.1) accurate. *Evidence:* `ci-gates.sh` SPDX gate + manual license review.

## XVI.9 Sign-off

When XVI.1–XVI.8 are fully checked with the cited evidence, `SwiftFlac` v1.0.0 meets this specification and is tagged for portfolio consumption. Partial completion maps cleanly to the phases: XVI.1–XVI.2 (decode) satisfy Phases 1–2; XVI.1 (encode) and losslessness satisfy Phase 3; XVI.4 satisfies Phase 4; XVI.6–XVI.7 satisfy Phase 5; XVI.8 satisfies Phase 6. A reviewer can therefore sign off incrementally, phase by phase, with each phase's gate being the corresponding subset of this checklist.

*This concludes the normative specification. Annex A below preserves the feasibility and build-vs-wrap research that preceded and motivated it, retained for provenance; where it overlaps the specification body, the specification is authoritative.*

---

# Annex A — Feasibility & Build-vs-Wrap Research (Precursor)

*This annex is the feasibility and architecture study that preceded this specification. It was written pre-decision, to answer whether a pure-Swift FLAC codec was worth building at all versus wrapping `libFLAC` or relying on Core Audio. Its conclusions — build in phases, ship decoder + MVP encoder first, treat LPC ratio-parity as a later gated phase — are what this specification then formalized and expanded. It is retained here in full for provenance and to show the reasoning behind the decisions recorded in Part XI. Where any detail here differs from the specification body above, the specification body governs; this annex is historical context, not normative.*

> Status: research / pre-decision. Owner: J. Scope: a from-scratch, dependency-free Swift package for encoding and decoding native FLAC, as an alternative to linking `libFLAC` (C).

---

### 0. Bottom line up front

Building a pure-Swift FLAC codec is **feasible and, as of Dec 2024, meaningfully easier than it has ever been** — but the honest framing is not "reimplement libFLAC." It's three separate decisions:

1. **Decoder** — worth building. Well-specified, deterministic, bounded effort (~2–3 weeks part-time for a subset-capable decoder). The payoff is concrete: you get a decoder with a *real seektable* that fixes Apple's documented linear-time FLAC seek bug, which directly hurts long single-file audiobooks (your exact use case).
2. **Valid encoder (MVP)** — worth building. Constant/verbatim/fixed predictors + Rice coding produce spec-valid FLAC any decoder can read, ~1–2 weeks. This is enough to replace `libFLAC` for "export a FLAC on iPhone."
3. **Ratio-competitive encoder** — the long pole. Matching `flac -8` requires LPC (autocorrelation → Levinson-Durbin → quantization → order search → apodization) plus partitioned-Rice order search. That's weeks of *tuning*, not just coding. Budget 1–2 months if you want parity.

**Key reframe:** on Apple platforms, Core Audio *already* encodes and decodes FLAC. So this project is not "Apple can't do FLAC." It's "Apple's FLAC is a black box with no control over compression level, seektable generation, streaming, or metadata, and has a severe, still-open seek-performance bug." That's the real value proposition — plus a codebase you solely own, in pure Swift, with no C dependency, which lines up exactly with your GPL/sole-copyright-holder posture and no-lock-in stance.

**Recommendation:** build `SwiftFlac` in phases (below). Ship the **decoder + MVP encoder** first; treat LPC ratio-parity as a later, optional phase gated on whether audiobook file sizes actually justify it (for speech, the gap is smaller than for music).

---

### 1. The landscape today

No mature **pure-Swift** FLAC codec surfaced. Everything usable from Swift today is a wrapper around the C reference library:

| Project | Language | What it is | Fit for you |
|---|---|---|---|
| `sbooth/SFBAudioEngine` | ObjC/C++ over libFLAC | Full audio engine, own FLAC en/decoder | Heavy, C-based, not your stack |
| `sbooth/flac-binary-xcframework` | C (binary XCFramework) | libFLAC packaged as SPM binary target | Just a repackage of C; opaque binary |
| `de4me/flac-xcode` | C | Xcode build of xiph/flac | Same C dependency you're avoiding |
| `xiph/flac` (libFLAC) | C | The reference implementation | BSD-licensed, the source of truth |
| `astoeckel/libfoxenflac` | C99 | Tiny **decoder-only**, zero deps, ~9 KiB WASM | Excellent *decoder* porting reference |
| `tuffy/flac-codec` | Rust | Clean **RFC 9639** en/decoder, "achieves similar compression … with identical parameters" | Best structural reference for a from-scratch build |

Takeaways:
- If you want pure Swift, **you are building it**; there is no package to adopt.
- Two strong references exist for a clean-room approach: `libfoxenflac` (small, readable decoder) and `tuffy/flac-codec` (modern, RFC-based, ratio-competitive, shows the encoder structure). Neither is Swift, but both are readable and, crucially, permissively conceived around the *spec* rather than the reference C.

---

### 2. Why RFC 9639 changes the calculus

FLAC was formally standardized as **RFC 9639 (Standards Track, December 2024)**. Before this, implementers had to reverse-engineer details from libFLAC source and mailing-list archives. Now:

- The format is fully specified in one 75-page document, including **worked examples that walk through every decoding step**, plus the Ogg and Matroska container mappings.
- The RFC's stated primary benefit is literally **to make writing a new decoder from scratch much easier**.
- **Code Components in the RFC are under the Revised BSD License** — permissive, and safe to derive from into a GPL project you own.
- There is an official set of **FLAC format conformance test files** for validating a decoder against every feature. This is your acceptance-test corpus, for free.
- Both encode and decode are specified to work **without floating-point** — relevant if you want bit-reproducibility across devices/architectures.

Practical consequence: a **clean-room implementation derived purely from RFC 9639** (not from reading libFLAC's C) gives you a codebase with clean provenance that you solely own — which is the strategically correct move given your GPL strategy notes ("sound given sole copyright holder status"). Don't line-port the C; implement from the RFC and validate against the conformance files.

---

### 3. Reality check — do you even need this?

Core Audio has supported FLAC (`kAudioFormatFLAC`) for both encode and decode since ~iOS 11 / macOS 10.13. So before building anything, be clear about what the OS *doesn't* give you:

**What Apple's FLAC actually costs you:**
- **Severe seek performance bug, still open.** Developers report `AVAudioFile.read(into:)` after a mid-file seek blocks for a time that scales *linearly with seek position* for FLAC — the decoder re-decodes from the start rather than using a seek index. A recent benchmark (macOS 26 / Xcode 26.3, Apple Silicon): seeking to the midpoint of a 75-minute 16/44.1 file took **~0.75s locally and ~30s over SMB** for FLAC, versus ~1ms for ALAC. This is *exactly* the "long single-file audiobook" and "CD ripped as one file" scenario. A custom decoder that honors the SEEKTABLE fixes this outright.
- **Encoder is a black box.** No control over compression level, block size, apodization, streaming/chunked encode, or (reliably) SEEKTABLE and metadata generation.
- **Encoder has a history of breaking.** `AVAudioRecorder` with FLAC settings has produced corrupted output on specific iOS point releases; settings that worked on one version silently broke on the next.
- **No determinism guarantee.** Output can change across OS versions.

**So the value proposition is control + correctness + ownership, not raw capability.** If your only need were "write *some* FLAC file on device," Core Audio suffices and this project is over-engineering. Given Voxglass's long audiobook files and your no-lock-in/own-the-stack philosophy, the seektable + control arguments are real. Just size the work honestly.

---

### 4. Scope split — decoder and encoder are different projects

This is the single most important planning point. They share primitives (bitstream, CRC, metadata, frame structure) but have wildly different difficulty:

**Decoder — deterministic, bounded.** There is exactly one correct output for a given file. You parse, undo prediction, undo Rice coding, undo interchannel decorrelation, verify MD5. Difficulty is *implementation care*, not algorithmic search. This is the "safe" half.

**Encoder — an optimization problem.** Producing *valid* FLAC is easy. Producing *small* FLAC is where libFLAC's decades of tuning live: choosing predictor type/order, apodization window, LPC coefficient precision, and Rice partition order to minimize bits per block. A naive encoder using only fixed predictors is valid and fast but produces larger files (roughly `flac -0`..`-2` territory). Approaching `flac -8` requires the full LPC pipeline and a partition-order search.

> For **speech/audiobooks specifically**, the fixed-vs-LPC gap is smaller than for dense music, and a good SEEKTABLE arguably matters more than the last few percent of ratio. This is a legitimate reason to ship the MVP encoder and defer LPC parity.

---

### 5. Format primer (what the package must implement)

Native FLAC bitstream, big-endian bit packing throughout:

```
"fLaC"                          (4-byte magic)
METADATA_BLOCK  STREAMINFO      (mandatory, first block)
METADATA_BLOCK* {PADDING, APPLICATION, SEEKTABLE,
                 VORBIS_COMMENT, CUESHEET, PICTURE}   (optional)
FRAME+                          (the audio)
```

**METADATA_BLOCK_HEADER (4 bytes):** 1 bit last-block flag · 7 bits type (0=STREAMINFO, 1=PADDING, 2=APPLICATION, 3=SEEKTABLE, 4=VORBIS_COMMENT, 5=CUESHEET, 6=PICTURE) · 24 bits body length.

**STREAMINFO (34 bytes):** min/max block size (16b each) · min/max frame size (24b each) · sample rate (20b) · channels−1 (3b) · bits-per-sample−1 (5b) · total samples (36b) · **MD5 of the unencoded interleaved PCM (128b)**.

**FRAME_HEADER:** 14-bit sync `0b11111111111110` · reserved bit · blocking-strategy bit · 4-bit block-size code · 4-bit sample-rate code · 4-bit channel assignment · 3-bit sample-size code · reserved bit · UTF-8-style coded frame/sample number · optional explicit block size / sample rate bytes · **CRC-8** (poly `0x07`) over the header.

**SUBFRAME** (one per channel): 1 pad bit · 6-bit type · optional wasted-bits (unary). Types:
- `CONSTANT` — single value.
- `VERBATIM` — raw samples (incompressible fallback).
- `FIXED`, order 0–4 — polynomial predictors (no stored coefficients).
- `LPC`, order 1–32 — stored quantized coefficients + shift; the workhorse.

**RESIDUAL:** 2-bit method (4- or 5-bit Rice params) · 4-bit partition order · partitions of Rice/Golomb-coded residuals, with an escape code for raw residuals.

**FRAME_FOOTER:** **CRC-16** (poly `0x8005`) over the whole frame.

**Fixed predictors (restore side):**
```
order 0:  x[n]
order 1:  r + x[n-1]
order 2:  r + 2x[n-1] − x[n-2]
order 3:  r + 3x[n-1] − 3x[n-2] + x[n-3]
order 4:  r + 4x[n-1] − 6x[n-2] + 4x[n-3] − x[n-4]
```

**Interchannel decorrelation (stereo):** independent / left-side / right-side / mid-side. Restore:
- left-side:  `right = left − side`
- right-side: `left = right + side`
- mid-side:   `side = left − right`; stored `mid = (left+right)>>1` drops a bit, but `side` has the same parity as `left+right`, so reconstruct via `mid = (mid<<1) | (side & 1); left = (mid+side)>>1; right = (mid−side)>>1`. **This parity trick is a classic source of off-by-one bugs — pin it with a test.**

**Ranges (RFC 9639):** 1–8 channels · sample rates 1–1,048,575 Hz · bit depths 4–32 bits (32-bit is new in the RFC and needs wider accumulators). Default block size 4096 samples.

**Streamable subset** (your v1 target): constrains block size, LPC order, LPC coefficient precision, and Rice partition order, and forbids frame headers that defer sample rate / bit depth to STREAMINFO — so a mid-stream decoder can start without seeing the header. `flac` produces subset streams by default for CD audio. *Confirm the exact numeric bounds against RFC §7 before locking encoder defaults; don't hard-code from memory.*

---

### 6. Proposed package: `SwiftFlac`

Pure Swift, zero non-stdlib dependencies, Swift 6 strict concurrency, XcodeGen-friendly, matches your house stack.

```
SwiftFlac/
  Sources/
    FLACCore/            # shared primitives, no I/O policy
      BitReader.swift        # MSB-first bit reader over a byte source
      BitWriter.swift        # MSB-first bit writer, byte-aligned flush
      CRC8.swift  CRC16.swift
      MD5.swift              # spec-mandated integrity hash (see §7 note)
      UnaryRice.swift        # Rice/Golomb read+write, escape handling
      Metadata.swift         # block model: STREAMINFO, SEEKTABLE, VORBIS_COMMENT, PICTURE …
      FrameHeader.swift      # parse/emit + UTF-8-style number coding
    FLACDecoder/
      StreamDecoder.swift    # magic → metadata → frame loop
      SubframeDecoder.swift  # constant/verbatim/fixed/lpc
      Decorrelation.swift    # inverse interchannel (incl. mid/side parity)
      SeekIndex.swift        # honor SEEKTABLE; O(1)-ish seeks
    FLACEncoder/
      StreamEncoder.swift    # streaming, block-by-block, emits SEEKTABLE
      Predictor.swift        # fixed + LPC selection
      LPC.swift              # autocorr, Levinson-Durbin, quantize, order search
      RicePartition.swift    # partition-order search + param estimation
      Apodization.swift      # Tukey/Hann windows (LPC only)
  Tests/
    ConformanceTests/    # RFC 9639 official conformance corpus (decoder)
    RoundTripTests/      # encode→decode→MD5 identity, property-based
    VectorTests/         # cross-check vs reference `flac` CLI output
```

**API sketch** (protocol-oriented, streaming-first so it works for on-device long files without loading everything into memory):

```swift
public protocol PCMSource {                    // pull interleaved Int32 samples
    var format: FLACStreamFormat { get }        // rate, channels, bitDepth
    mutating func next(into buffer: inout [Int32]) -> Int   // frames written
}

public struct FLACEncoder: Sendable {
    public init(format: FLACStreamFormat, options: FLACEncodeOptions)
    public mutating func encode(_ source: inout some PCMSource,
                                to sink: inout some ByteSink) throws
}

public struct FLACDecoder: Sendable {
    public init(_ source: some SeekableByteSource) throws
    public var streamInfo: FLACStreamInfo { get }
    public mutating func readFrame(into: inout [Int32]) throws -> Int
    public mutating func seek(toSample: Int64) throws     // uses SEEKTABLE
}

public struct FLACEncodeOptions: Sendable {
    public var blockSize = 4096
    public var compression: Compression = .balanced   // .fast=fixed-only … .max=full LPC search
    public var writeSeekTable = true
    public var seekPointIntervalSeconds = 10
    public var vorbisComments: [String: String] = [:]
    public var picture: FLACPicture? = nil            // cover art
}
```

**Notes on stack fit:**
- FLAC mandates its **own** CRC-8, CRC-16, and MD5. These are format-defined and non-negotiable — they are *not* interchangeable with your SHA-256 content-addressing convention, which stays at the app layer. (Your MD5 here is the spec's audio-integrity check, not a security choice.)
- No `Foundation` requirement in `FLACCore` if you implement MD5 yourself — keeps it usable in constrained targets (watchOS) and avoids linking weight.
- Everything is value types + explicit buffers; no `Hasher`, no hidden nondeterminism. Concurrency: the codec is a pure function of its input, so `Sendable` structs + no shared mutable state satisfy Swift 6 cleanly.

---

### 7. The hard parts (risk register)

1. **Bit-exact vs. valid-but-different.** Decide up front: do you need output *bit-identical to libFLAC* (almost never required — only matters if some downstream hashes the encoded bytes), or merely *spec-valid* output any decoder reads (what you actually need)? Assume the latter. It removes a huge class of "why is my byte different" rabbit-holing. Your correctness bar is: `decode(encode(x)) == x` and reference decoders accept your files.

2. **Compression ratio is the encoder's whole difficulty.** Fixed-predictor-only MVP is easy and fast but larger. Parity with `flac -8` needs: autocorrelation, Levinson-Durbin to derive LPC coefficients per candidate order, coefficient quantization (precision + shift), an order-selection heuristic (estimated bits, not brute force), an apodization window (Tukey is libFLAC's default), and a Rice **partition-order search**. Budget most of the schedule here, and most of it is *tuning*, not first-draft code.

3. **Integer overflow / 32-bit audio.** LPC residual accumulation and the new 32-bit depth need 64-bit accumulators; side channels need bit-depth+1. Get the widths wrong and you get rare, content-dependent corruption. Pin with property tests over random and adversarial signals (full-scale, DC, alternating, silence).

4. **Performance on device.** Pure Swift is fine if you (a) work over `UnsafeBufferPointer` in hot loops, (b) avoid per-sample bounds checks in release hot paths, (c) SIMD the autocorrelation and residual computation, (d) reuse buffers. The MVP (fixed predictors) is cheap; the LPC order search is the CPU cost — expose it as the compression knob so iPhone encoding of a multi-hour book doesn't peg a core. Mono audiobooks skip decorrelation entirely, which helps.

5. **The fiddly bitstream details.** UTF-8-style frame/sample number coding, the wasted-bits unary count, Rice escape codes, and mid/side parity are the four spots people get subtly wrong. Each gets a targeted unit test before integration.

6. **Streaming + seektable coherence.** To write a correct SEEKTABLE while streaming (not knowing total length up front), either two-pass, or reserve seekpoints and backfill, or write placeholders and patch on close. Decide the strategy in Phase 1 so the encoder's file-handle contract is right.

---

### 8. Licensing & strategic fit

- **Clean-room from RFC 9639** (Revised BSD code components) → a codebase with clean provenance you solely own. This is the right path given your GPL notes; do **not** line-port libFLAC's C even though it's BSD, because a spec-derived implementation is cleaner to reason about and to relicense/dual-license later if you ever wanted to.
- Fits Parso perfectly: pure-Swift, no accounts/telemetry, no C blob, no lock-in. It's a natural standalone open-source package (`SwiftFlac`) under the same GPL umbrella as the apps — and a decent portfolio/credibility artifact in its own right.
- If you *do* reference `libfoxenflac` or `tuffy/flac-codec` for structure, check each project's license before copying anything verbatim; safest is to read for understanding and implement from the RFC.

---

### 9. Phased build plan

Sized for solo part-time work, in your plan-first / agentic-handoff style. Each phase is independently shippable and testable.

**Phase 0 — Primitives & harness (foundation).**
`BitReader`/`BitWriter`, `CRC8`/`CRC16`, `MD5`, `UnaryRice`. Wire up the RFC 9639 conformance corpus and a round-trip harness. Deliverable: primitives with 100% unit coverage; no codec yet. *~3–5 days.*

**Phase 1 — Decoder (the high-value half).**
STREAMINFO + metadata parse, frame/subframe decode (all four subframe types), inverse decorrelation, MD5 verification, SEEKTABLE-honoring seek. Target the streamable subset first, then full. Deliverable: a decoder that passes the conformance files and **seeks in O(1)-ish time on long files** — fixes the Apple bug. *~2–3 weeks.*

**Phase 2 — MVP encoder (replaces libFLAC for export).**
Constant/verbatim/fixed predictors + partitioned Rice with a simple parameter estimate + SEEKTABLE + VORBIS_COMMENT + PICTURE. Produces valid FLAC any decoder reads; ratio ≈ `flac -2`. Gate: `decode(encode(x)) == x` on the round-trip corpus and reference `flac -d` accepts every output. Deliverable: **on-device FLAC export without any C dependency.** *~1–2 weeks.*

**Phase 3 — LPC encoder (ratio parity, optional).**
Autocorrelation, Levinson-Durbin, quantization, order search, Tukey apodization, Rice partition-order search. Tune toward `flac -8`. Deliverable: competitive compression; the compression knob spans fixed-only → full search. *~1–2 months, mostly tuning.* **Defer this until audiobook file sizes prove it's worth it.**

**Phase 4 — Hardening & extras.**
Fuzzing on malformed inputs, performance/SIMD pass, optional Ogg-FLAC container, CUESHEET, broader metadata. *As needed.*

**Fast path to value:** Phases 0→1→2 (~4–6 weeks) already give you a fast seeking decoder *and* a C-free encoder — the two things Core Audio does poorly or opaquely. Phase 3 is a quality upgrade, not a prerequisite.

---

### 10. Verification strategy

Three independent nets so you trust the output:

1. **Conformance corpus (decoder).** The official RFC 9639 FLAC format conformance test files exercise every feature; passing them is your decoder acceptance bar.
2. **Round-trip identity (encoder).** Property-based: generate random + adversarial PCM (silence, DC, full-scale, alternating, impulses, real audiobook clips), assert `decode(encode(x)) == x` and that the decoded MD5 matches STREAMINFO. This catches the overflow/width bugs.
3. **Cross-decoder acceptance.** Feed your encoder's output to the reference `flac -d` (and Apple's decoder) and to your own decoder; all must agree bit-for-bit on PCM. Feed reference-encoded files (`flac -0`..`-8`) to your decoder. This proves interoperability, not just self-consistency.

Add a CI grep/AST gate in your usual style: fail the build if the hot decode/encode loops introduce `Foundation` imports into `FLACCore`, or if `Hasher`/nondeterministic APIs appear anywhere in the codec.

---

### 11. Open decisions for you

1. **Do you actually need the encoder, or just the decoder?** If Core Audio's *encode* is acceptable and only *seeking* hurts, Phase 1 alone (decoder + seektable) may be the whole project. Cheapest high-value outcome.
2. **Ratio target.** "Valid and reasonable" (Phase 2) vs "parity with `flac -8`" (Phase 3). For speech, Phase 2 may be genuinely good enough.
3. **Bit depth / sample rates to support in v1.** Locking to 16-bit + {44.1, 48 kHz} mono/stereo simplifies everything; 24- and 32-bit and exotic rates can come later.
4. **watchOS constraint.** If the decoder must run on watch, keep `FLACCore` Foundation-free (self-implemented MD5) — worth deciding before you write the hash.
5. **Package boundary.** Standalone open-source `SwiftFlac`, or an internal target? Standalone fits the brand and forces a clean API, at the cost of maintaining a public repo.

---

### 12. References

- **RFC 9639** — *Free Lossless Audio Codec (FLAC)*, IETF Standards Track, Dec 2024. `https://www.rfc-editor.org/info/rfc9639/` (worked decoding examples; Ogg/Matroska mappings; Revised BSD code components).
- **xiph.org FLAC format page** — `https://xiph.org/flac/format.html` (links to RFC + conformance test files).
- **xiph/flac** (libFLAC reference, BSD) — `https://github.com/xiph/flac`.
- **astoeckel/libfoxenflac** — tiny zero-dependency C99 decoder; readable decoder reference.
- **tuffy/flac-codec** — Rust, RFC 9639, ratio-competitive; best structural reference for a from-scratch encoder+decoder.
- **Apple `kAudioFormatFLAC`** — `https://developer.apple.com/documentation/coreaudiotypes/kaudioformatflac` (native FLAC exists but is opaque; see developer-forum reports of linear-time FLAC seeking for the bug this project fixes).

---

*This is a scoping document, not an implementation. Recommended next artifact: a Phase 0/1 plan under `docs/plans/` specifying the `BitReader`/`BitWriter` contract, the conformance-test wiring, and the subset numeric bounds pulled from RFC §7.*
