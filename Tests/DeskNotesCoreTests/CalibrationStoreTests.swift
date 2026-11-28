import Testing

@testable import DeskNotesCore

@Suite struct CalibrationStoreTests {
    private func close(_ a: Vec2, _ b: Vec2) -> Bool { a.distance(to: b) < 1e-9 }

    @Test func roundTrip() throws {
        let c = Calibration(
            corners: [Vec2(0.1, 0.1), Vec2(0.9, 0.15), Vec2(0.85, 0.9), Vec2(0.12, 0.8)], cameraID: "cam",
            rotationQuarterTurns: 3, mirrored: true)
        let decoded = try Calibration.decoded(from: c.encoded())
        #expect(decoded == c)
    }

    @Test func defaultIsIdentity() {
        let m = Calibration().makeMapping()
        let p = Vec2(0.3, 0.7)
        #expect(close(m.deskPoint(fromImage: p), p))
    }

    @Test func quadMapsCornersToUnitSquare() {
        let corners = [Vec2(0.2, 0.1), Vec2(0.8, 0.1), Vec2(0.8, 0.9), Vec2(0.2, 0.9)]
        let m = Calibration(corners: corners).makeMapping()
        #expect(close(m.deskPoint(fromImage: corners[0]), Vec2(0, 0)))
        #expect(close(m.deskPoint(fromImage: corners[2]), Vec2(1, 1)))
    }

    @Test func unorderedCornersAreOrdered() {
        let corners = [Vec2(0.8, 0.9), Vec2(0.2, 0.1), Vec2(0.2, 0.9), Vec2(0.8, 0.1)]
        let m = Calibration(corners: corners).makeMapping()
        #expect(close(m.deskPoint(fromImage: Vec2(0.2, 0.1)), Vec2(0, 0)))
    }

    @Test func rotationMovesCorners() {
        let expectations: [(Int, Vec2)] = [
            (0, Vec2(0, 0)), (1, Vec2(1, 0)), (2, Vec2(1, 1)), (3, Vec2(0, 1)),
        ]
        for (turns, expected) in expectations {
            let m = Calibration(rotationQuarterTurns: turns).makeMapping()
            #expect(close(m.deskPoint(fromImage: Vec2(0, 0)), expected))
        }
    }

    @Test func mirrorFlipsX() {
        let m = Calibration(mirrored: true).makeMapping()
        #expect(close(m.deskPoint(fromImage: Vec2(0, 0)), Vec2(1, 0)))
        #expect(close(m.deskPoint(fromImage: Vec2(1, 1)), Vec2(0, 1)))
    }

    @Test func mirrorThenRotate() {
        let m = Calibration(rotationQuarterTurns: 1, mirrored: true).makeMapping()
        // (0,0) -> mirror (1,0) -> rotate CW (1 - 0, 1) = (1,1)
        #expect(close(m.deskPoint(fromImage: Vec2(0, 0)), Vec2(1, 1)))
    }

    @Test func inverseRoundTrips() {
        let corners = [Vec2(0.1, 0.1), Vec2(0.9, 0.15), Vec2(0.85, 0.9), Vec2(0.12, 0.8)]
        for turns in 0..<4 {
            for mirrored in [false, true] {
                let m = Calibration(corners: corners, rotationQuarterTurns: turns, mirrored: mirrored).makeMapping()
                let p = Vec2(0.4, 0.55)
                #expect(close(m.imagePoint(fromDesk: m.deskPoint(fromImage: p)), p))
            }
        }
    }

    @Test func rotationNormalized() {
        #expect(Calibration(rotationQuarterTurns: 5).rotationQuarterTurns == 1)
        #expect(Calibration(rotationQuarterTurns: -1).rotationQuarterTurns == 3)
    }
}
