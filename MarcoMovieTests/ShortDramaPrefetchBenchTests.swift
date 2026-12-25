import XCTest
@testable import MarcoMovie

final class ShortDramaPrefetchBenchTests: XCTestCase {
    func testMedian() {
        XCTAssertNil(ShortDramaPrefetchBench.median([]))
        XCTAssertEqual(ShortDramaPrefetchBench.median([30, 10, 20]), 20)
        XCTAssertEqual(ShortDramaPrefetchBench.median([40, 10, 30, 20]), 25)
    }

    func testEmbeddedSegmentIsRealTS() {
        let data = ShortDramaPrefetchBench.MockUpstream.segmentData
        XCTAssertGreaterThan(data.count, 10_000)
        XCTAssertEqual(data.first, 0x47)  // MPEG-TS sync byte
    }
}
