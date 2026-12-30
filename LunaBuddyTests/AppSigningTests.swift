import Foundation
import Security
import Testing

struct AppSigningTests {
    @Test func signedHostIncludesThePhotosEntitlement() throws {
        let task = try #require(SecTaskCreateFromSelf(nil))
        let entitlement = SecTaskCopyValueForEntitlement(task, "com.apple.security.personal-information.photos-library" as CFString, nil)
        #expect(entitlement as? Bool == true)
    }
}
