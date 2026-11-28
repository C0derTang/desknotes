import Testing

@testable import DeskNotesCapture

@Suite struct CaptureSmokeTests {
    @Test func moduleLoads() {
        #expect(!DeskNotesCapture.version.isEmpty)
    }
}
