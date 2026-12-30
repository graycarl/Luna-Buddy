import CryptoKit
import Foundation
import Photos

/// `isDefinitive` describes whether an import is known not to have created an asset.
/// A nondefinitive error must leave the attempt pending for reconciliation, not re-import.
nonisolated enum PhotosImportError: LocalizedError {
    case authorizationDenied
    case authorizationRestricted
    case fullAccessRequired
    case libraryUnavailable(underlying: any Error)
    case invalidPreparedFile(URL)
    case cancelledBeforeChange
    case changeRejected(underlying: any Error)

    case missingPlaceholder
    case identifierRecordingFailed(identifier: String, underlying: any Error)
    case changeOutcomeUnknown(identifier: String?, underlying: (any Error)?)
    case verificationFailed(identifier: String, underlying: (any Error)?)

    var isDefinitive: Bool {
        switch self {
        case .authorizationDenied, .authorizationRestricted, .fullAccessRequired,
             .libraryUnavailable, .invalidPreparedFile, .cancelledBeforeChange, .changeRejected:
            true
        case .missingPlaceholder, .identifierRecordingFailed, .changeOutcomeUnknown, .verificationFailed:
            false
        }
    }

    var possibleIdentifier: String? {
        switch self {
        case .identifierRecordingFailed(let identifier, _), .verificationFailed(let identifier, _): identifier
        case .changeOutcomeUnknown(let identifier, _): identifier
        default: nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .authorizationDenied:
            "Luna Buddy 未获照片图库权限。请在「系统设置 → 隐私与安全性 → 照片」中允许完全访问，再重试导入。"
        case .authorizationRestricted:
            "macOS 的系统限制阻止了 Luna Buddy 访问照片图库。"
        case .fullAccessRequired:
            "导入并核验素材需要完全访问系统照片图库，不能使用「仅添加」或「有限访问」权限。"
        case .libraryUnavailable(let underlying):
            "The System Photo Library is unavailable: \(underlying.localizedDescription)"
        case .invalidPreparedFile(let file):
            "The prepared file “\(file.lastPathComponent)” is not a readable local file."
        case .cancelledBeforeChange:
            "The import was canceled before sending any changes to Photos."
        case .changeRejected(let underlying):
            "Photos rejected the import: \(underlying.localizedDescription)"
        case .missingPlaceholder:
            "Photos did not provide an asset identifier. The import outcome is unknown; do not re-import automatically."
        case .identifierRecordingFailed(_, let underlying):
            "Photos may have imported the file, but its identifier could not be saved: \(underlying.localizedDescription)"
        case .changeOutcomeUnknown(_, let underlying):
            "The Photos import outcome is unknown. Do not re-import automatically."
                + (underlying.map { " \($0.localizedDescription)" } ?? "")
        case .verificationFailed(_, let underlying):
            "Photos reported success, but the new asset could not be verified. Do not re-import automatically."
                + (underlying.map { " \($0.localizedDescription)" } ?? "")
        }
    }
}

nonisolated struct PhotosService: Sendable {
    func authorize() async throws {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let status = current == .notDetermined
            ? await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            : current
        try Self.requireFullAccess(status)
    }

    /// Call only after persisting the pending import. `recordIdentifier` must save the
    /// identifier before returning. PhotoKit calls it on its private queue, not on the caller's actor.
    func importFile(
        _ file: URL,
        kind: MediaKind,
        recordIdentifier: @escaping @Sendable (String) throws -> Void
    ) async throws -> String {
        guard file.isFileURL,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: file.path) else {
            throw PhotosImportError.invalidPreparedFile(file)
        }
        try await authorize()
        let library = PHPhotoLibrary.shared()
        try Self.requireAvailable(library)
        guard !Task.isCancelled else { throw PhotosImportError.cancelledBeforeChange }

        let resourceType: PHAssetResourceType
        switch kind {
        case .photo: resourceType = .photo
        case .video: resourceType = .video
        }

        let captureDate = await CaptureDate.read(from: file, kind: kind)
        guard !Task.isCancelled else { throw PhotosImportError.cancelledBeforeChange }
        let receipt = PhotoChangeReceipt()
        let changeError: (any Error)?
        do {
            try await library.performChanges { @Sendable in
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                let request = PHAssetCreationRequest.forAsset()
                if let captureDate { request.creationDate = captureDate }
                request.addResource(with: resourceType, fileURL: file, options: options)
                guard let identifier = request.placeholderForCreatedAsset?.localIdentifier,
                      !identifier.isEmpty else {
                    receipt.store(.failure(.missingPlaceholder))
                    return
                }
                do {
                    // Do not dispatch or await here: PhotoKit can commit once this block returns.
                    try recordIdentifier(identifier)
                    receipt.store(.success(identifier))
                } catch {
                    // Returning from the block is not a rollback, even if our own save failed.
                    receipt.store(.failure(.identifierRecordingFailed(identifier: identifier, underlying: error)))
                }
            }
            changeError = nil
        } catch {
            changeError = error
        }

        let identifier: String?
        switch receipt.load() {
        case .success(let recorded): identifier = recorded
        case .failure(let receiptError): throw receiptError
        case nil: identifier = nil
        }
        if let changeError {
            if Self.isExplicitRejection(changeError) {
                throw PhotosImportError.changeRejected(underlying: changeError)
            }
            throw PhotosImportError.changeOutcomeUnknown(identifier: identifier, underlying: changeError)
        }
        guard let identifier else {
            throw PhotosImportError.changeOutcomeUnknown(identifier: nil, underlying: nil)
        }
        return identifier
    }

    /// Read the original managed resource, not a preview or an edited rendition. Never silently
    /// download media from iCloud. A miss or read failure does not prove an import failed.
    func matches(_ identifier: String, kind: MediaKind, fingerprint: String) async throws -> Bool {
        let library = PHPhotoLibrary.shared()
        try Self.requireReadable(library)
        let type: PHAssetResourceType = kind == .photo ? .photo : .video
        guard let resource = Self.originalResource(identifier, type: type) else { return false }
        try Task.checkCancellation()
        let read = ResourceRead()
        let result: Result<String, any Error> = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return await withCheckedContinuation { continuation in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = false
                // PhotoKit delivers all chunks and completion on a serial queue.
                let request = PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                    read.append(data)
                } completionHandler: { error in
                    continuation.resume(returning: read.finish(error))
                }
                read.register(request)
            }
        } onCancel: {
            read.cancel()
        }
        try Task.checkCancellation()
        let hash = try result.get()
        try Self.requireReadable(library)
        // An asset can disappear while PhotoKit is still delivering its bytes.
        return hash == fingerprint && Self.originalResource(identifier, type: type) != nil
    }

    private static func requireFullAccess(_ status: PHAuthorizationStatus) throws {
        switch status {
        case .authorized: return
        case .denied: throw PhotosImportError.authorizationDenied
        case .restricted: throw PhotosImportError.authorizationRestricted
        case .limited, .notDetermined: throw PhotosImportError.fullAccessRequired
        @unknown default: throw PhotosImportError.fullAccessRequired
        }
    }

    private static func requireAvailable(_ library: PHPhotoLibrary) throws {
        if let reason = library.unavailabilityReason {
            throw PhotosImportError.libraryUnavailable(underlying: reason)
        }
    }

    private static func requireReadable(_ library: PHPhotoLibrary) throws {
        try requireFullAccess(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        try requireAvailable(library)
    }

    private static func originalResource(_ identifier: String, type: PHAssetResourceType) -> PHAssetResource? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
              asset.localIdentifier == identifier else { return nil }
        let originals = PHAssetResource.assetResources(for: asset).filter { $0.type == type }
        return originals.count == 1 ? originals.first : nil
    }

    private static func isExplicitRejection(_ error: any Error) -> Bool {
        // Only accept documented request rejections, not interruption, internal, or unknown errors.
        let error = error as NSError
        guard error.domain == PHPhotosErrorDomain else { return false }
        switch PHPhotosError.Code(rawValue: error.code) {
        case .changeNotSupported, .invalidResource, .missingResource, .notEnoughSpace,
             .requestNotSupportedForAsset, .accessRestricted, .accessUserDenied:
            return true
        default:
            return false
        }
    }
}

private nonisolated final class ResourceRead: @unchecked Sendable {
    private let lock = NSLock()
    private var digest = SHA256()
    private var request: PHAssetResourceDataRequestID?
    private var cancelled = false
    private var completed = false

    func append(_ data: Data) { lock.withLock { digest.update(data: data) } }

    func finish(_ error: (any Error)?) -> Result<String, any Error> {
        lock.withLock {
            completed = true
            request = nil
            if let error { return .failure(error) }
            return .success(digest.finalize().map { String(format: "%02x", $0) }.joined())
        }
    }

    func register(_ id: PHAssetResourceDataRequestID) {
        let shouldCancel = lock.withLock {
            if completed { return false }
            if cancelled { return true }
            request = id
            return false
        }
        if shouldCancel { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func cancel() {
        let id = lock.withLock {
            cancelled = true
            let id = request
            request = nil
            return id
        }
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
    }
}

/// Hands the result of the synchronous change block to the async caller after PhotoKit completes.
private nonisolated final class PhotoChangeReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<String, PhotosImportError>?

    func store(_ result: Result<String, PhotosImportError>) {
        lock.withLock { self.result = result }
    }

    func load() -> Result<String, PhotosImportError>? {
        lock.withLock { result }
    }
}
