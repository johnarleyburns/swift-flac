// SPDX-License-Identifier: LGPL-3.0-or-later

/// A VORBIS_COMMENT metadata block (RFC 9639 §8.6): a vendor string and
/// `NAME=value` fields. The only FLAC structure whose length fields are
/// little-endian.
public struct VorbisComment: Sendable, Equatable {
    /// The vendor string (e.g. the encoder name and version).
    public var vendor: String
    /// The fields, in insertion order. Names are compared case-insensitively.
    public var fields: [(name: String, value: String)] {
        storage.map { (name: $0.name, value: $0.value) }
    }

    private struct Field: Sendable, Equatable {
        var name: String
        var value: String
    }

    private var storage: [Field] = []

    public init(vendor: String) {
        self.vendor = vendor
    }

    /// Sets a field, replacing any existing field with the same name
    /// (case-insensitively) in place.
    ///
    /// Field names MUST be printable ASCII (U+0020–U+007E) excluding `=`;
    /// violations are programmer errors.
    public mutating func set(_ name: String, _ value: String) {
        precondition(isValidFieldName(name), "invalid VORBIS_COMMENT field name: \(name)")
        let lower = name.lowercased()
        if let index = storage.firstIndex(where: { $0.name.lowercased() == lower }) {
            storage[index].value = value
        } else {
            storage.append(Field(name: name, value: value))
        }
    }

    /// Returns the value of the named field, comparing case-insensitively.
    public func get(_ name: String) -> String? {
        let lower = name.lowercased()
        return storage.first(where: { $0.name.lowercased() == lower })?.value
    }

    private func isValidFieldName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { byte in
            byte >= 0x20 && byte <= 0x7E && byte != 0x3D
        }
    }
}
