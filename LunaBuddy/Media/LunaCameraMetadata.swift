import AVFoundation

/// Retain only camera fields actually exposed by the asset. Camera model, firmware,
/// and lens must never be inferred from the directory, camera family, or resolution.
struct LunaCameraMetadata: Equatable {
    let movie: [String: String]
    let video: [String: String]

    init(movie: [AVMetadataItem], video: [AVMetadataItem]) async throws {
        let aliases: [AVMetadataIdentifier: String] = [
            .quickTimeMetadataMake: "com.apple.quicktime.make",
            .quickTimeUserDataMake: "com.apple.quicktime.make",
            .commonIdentifierMake: "com.apple.quicktime.make",
            .quickTimeMetadataModel: "com.apple.quicktime.model",
            .quickTimeUserDataModel: "com.apple.quicktime.model",
            .commonIdentifierModel: "com.apple.quicktime.model",
            .quickTimeMetadataSoftware: "com.apple.quicktime.software",
            .quickTimeUserDataSoftware: "com.apple.quicktime.software",
            .commonIdentifierSoftware: "com.apple.quicktime.software"
        ]
        let lensKeys = ["com.apple.quicktime.camera.lens_model", "com.apple.quicktime.camera.focal_length.35mm_equivalent"]
        self.movie = try await Self.cameraFields(movie, aliases: aliases)
        self.video = try await Self.cameraFields(video, aliases: Dictionary(uniqueKeysWithValues: lensKeys.map {
            (AVMetadataIdentifier(rawValue: "mdta/\($0)"), $0)
        }))
    }

    var isEmpty: Bool { movie.isEmpty && video.isEmpty }

    private static func cameraFields(_ items: [AVMetadataItem], aliases: [AVMetadataIdentifier: String]) async throws -> [String: String] {
        var result: [String: String] = [:]
        for item in items {
            guard let id = item.identifier, let key = aliases[id] else { continue }
            guard let value = try await item.load(.stringValue), !value.isEmpty, value.utf8.count <= 4096 else {
                throw MediaPreparationError.unsupported("A camera or lens field does not contain a usable value.")
            }
            if let previous = result[key], previous != value {
                throw MediaPreparationError.unsupported("The source contains conflicting values for \(key).")
            }
            result[key] = value
        }
        return result
    }

    // QuickTime key/value metadata kept at its native scope (movie vs. video track).
    static func atom(_ fields: [String: String]) -> Data {
        guard !fields.isEmpty else { return Data() }
        var keys = be32(0) + be32(UInt32(fields.count))
        var items = Data()
        for (index, key) in fields.keys.sorted().enumerated() {
            guard let value = fields[key] else { continue }
            keys += box(Data("mdta".utf8), Data(key.utf8))
            let typedValue: Data
            if key == "com.apple.quicktime.camera.focal_length.35mm_equivalent", let focal = Int32(value) {
                typedValue = be32(21) + be32(0) + be32(UInt32(bitPattern: focal))
            } else {
                typedValue = be32(1) + be32(0) + Data(value.utf8) // UTF-8, default locale
            }
            let data = box(Data("data".utf8), typedValue)
            items += box(be32(UInt32(index + 1)), data)
        }
        let handler = box(Data("hdlr".utf8), be32(0) + be32(0) + Data("mdta".utf8) + Data(repeating: 0, count: 13))
        return box(Data("meta".utf8), handler + box(Data("keys".utf8), keys) + box(Data("ilst".utf8), items))
    }

    private static func box(_ type: Data, _ payload: Data) -> Data {
        be32(UInt32(payload.count + 8)) + type + payload
    }

    private static func be32(_ value: UInt32) -> Data {
        var number = value.bigEndian
        return withUnsafeBytes(of: &number) { Data($0) }
    }
}
