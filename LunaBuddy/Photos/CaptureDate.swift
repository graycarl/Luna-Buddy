import AVFoundation
import Foundation
import ImageIO

/// Keep an authoritative instant when it is available. Unzoned JPEG metadata stays
/// untouched in the original JPEG for Photos to interpret as a local capture time.
enum CaptureDate {
    static func read(from file: URL, kind: MediaKind) async -> Date? {
        switch kind {
        case .video:
            let asset = AVURLAsset(url: file)
            guard let item = try? await asset.load(.creationDate) else { return nil }
            return try? await item.load(.dateValue)
        case .photo:
            guard let image = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any],
                  let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any],
                  let time = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String,
                  let offset = exif[kCGImagePropertyExifOffsetTimeOriginal as String] as? String else { return nil }
            return parseEXIF(time, offset: offset, fractions: exif[kCGImagePropertyExifSubsecTimeOriginal as String] as? String)
        }
    }

    static func parseEXIF(_ time: String, offset: String, fractions: String?) -> Date? {
        guard time.wholeMatch(of: #/[0-9]{4}:[0-9]{2}:[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}/#) != nil,
              offset.wholeMatch(of: #/[+-][0-9]{2}:[0-9]{2}/#) != nil else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.dateFormat = "yyyy:MM:dd HH:mm:ssZZZZZ"
        guard let base = format.date(from: time + offset) else { return nil }
        guard let fractions, fractions.wholeMatch(of: #/[0-9]{1,9}/#) != nil,
              let seconds = Double("0." + fractions) else { return base }
        return base.addingTimeInterval(seconds)
    }
}
