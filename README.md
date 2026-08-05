# SwiftFlac

A pure-Swift, zero-dependency implementation of the Free Lossless Audio Codec
(FLAC), derived from the normative RFC 9639 specification. No C code, no
Foundation in the codec path, Swift 6 strict concurrency, deterministic output.

## Status

Under active development per the implementation spec in
[`docs/plans/SWIFTFLAC_IMPLEMENTATION_SPEC.md`](docs/plans/SWIFTFLAC_IMPLEMENTATION_SPEC.md).
Phases land on `main` in order; each phase's CI gates must be green.

## License

LGPL-3.0-or-later. See [LICENSE](LICENSE).
