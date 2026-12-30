import Foundation
import Testing
@testable import Utter

struct BloodCoreBridgeTests {
    @Test func bloodStaticLibraryLinksAndReportsVersion() {
        #expect(UtterCoreBridge.version == 1)
    }

    @Test func bloodCoreStringAndBufferOverflowRoundTrip() throws {
        let longText = String(repeating: "hello world ", count: 200)
        let sanitized = try UtterCoreBridge.withUTF8(longText) { ptr, len in
            try UtterCoreBridge.callString(initialCapacity: 16) { outPtr, outLen, outHandle, outStatus in
                utter_cleanup_sanitize_output(ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
        #expect(sanitized == longText)
    }
}
