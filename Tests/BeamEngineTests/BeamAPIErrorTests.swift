import Foundation
import XCTest
@testable import BeamEngine

final class BeamAPIErrorTests: XCTestCase {
    func testStreamErrorKeepsItsReasonThroughFoundationBridge() {
        let reason = "Speaker silence was not accepted by the engine"
        let error: any Error = BeamAPIError(what: reason)
        XCTAssertEqual(error.localizedDescription, reason)
        XCTAssertEqual((error as NSError).localizedDescription, reason)
    }

    func testOnlyAnEngine400CountsAsTheSpeakerRefusing() {
        XCTAssertTrue(BeamAPIError(what: "PUT /api/outputs/1 -> 400", status: 400).isSpeakerRefusal)
        XCTAssertFalse(BeamAPIError(what: "PUT /api/outputs/1 -> 500", status: 500).isSpeakerRefusal)
        XCTAssertFalse(BeamAPIError(what: "Speaker silence was not accepted by the engine").isSpeakerRefusal)
    }
}
