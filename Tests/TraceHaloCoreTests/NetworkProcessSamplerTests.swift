import Foundation
import XCTest
@testable import TraceHaloCore

final class NetworkProcessSamplerTests: XCTestCase {
    private let start = ContinuousClock.now

    func testFirstReadingIsABaselineAndRatesUseActualFractionalInterval() throws {
        var sampler = NetworkProcessSampler()
        XCTAssertNil(try read(&sampler, "Browser Helper.123,1000000,2000000,\nGone.42,10,20,", at: 0))
        let rates = try XCTUnwrap(read(&sampler, "Browser Helper.123,1005000,2001250,\nNew.67,90000,45000,", at: 2.5))
        XCTAssertEqual(rates.sorted { $0.id < $1.id }, [
            .init(id: 67, name: "New", applicationPath: nil, download: nil, upload: nil),
            .init(id: 123, name: "Browser Helper", applicationPath: nil, download: 2000, upload: 500),
        ])
        let next = try XCTUnwrap(read(&sampler, "New.67,90000,45000,\nGone.42,9000,9000,", at: 4))
        XCTAssertEqual(next.first { $0.id == 67 }?.total, 0)
        XCTAssertEqual(next.first { $0.id == 42 }?.name, "Gone")
        XCTAssertNil(next.first { $0.id == 42 }?.total)
    }

    func testTimestampReorderedColumnsAndPunctuationInName() throws {
        var sampler = NetworkProcessSampler()
        func csv(_ sent: UInt64, _ received: UInt64) -> Data {
            Data("time,,bytes_out,bytes_in,\n09:30:00,\"org.example,Helper.997\",\(sent),\(received),\ninvalid".utf8)
        }
        let identity = NetworkProcessSampler.Identity(startedAt: 3, applicationPath: "/Apps/Example.app")
        XCTAssertNil(try sampler.consume(csv(100, 250), at: start) { _ in identity })
        let rows = try sampler.consume(csv(130, 450), at: start + .seconds(2)) { _ in identity }
        XCTAssertEqual(rows, [
            .init(id: 997, name: "org.example,Helper", applicationPath: "/Apps/Example.app", download: 100, upload: 15)
        ])
    }

    func testPIDReuseRenamesAndDecreasingCountersCannotCauseSpikes() throws {
        var sampler = NetworkProcessSampler()
        XCTAssertNil(try read(&sampler, "A.7,50,30", at: 0))
        XCTAssertNil(try read(&sampler, "A.7,49,120", at: 2)?.first?.total)
        XCTAssertNil(try read(&sampler, "A.7,500,100", at: 4)?.first?.total)
        XCTAssertNil(try read(&sampler, "B.7,9999,9999", at: 6)?.first?.total)
        XCTAssertNil(try read(&sampler, "B.7,99999,99999", at: 8, startedAt: 4)?.first?.total)
        XCTAssertEqual(try read(&sampler, "B.7,100001,100001", at: 10, startedAt: 4)?.first?.total, 2)
    }

    func testZeroIntervalAndWakeRequireAFreshBaseline() throws {
        var sampler = NetworkProcessSampler()
        XCTAssertNil(try read(&sampler, "X.1,1,2", at: 0))
        XCTAssertNil(try read(&sampler, "X.1,101,202", at: 0))
        XCTAssertNil(try read(&sampler, "X.1,1010,2020", at: 11))
        XCTAssertEqual(try read(&sampler, "X.1,1012,2022", at: 13)?.first?.total, 2)
    }

    func testInvalidDataIsDistinctFromNoNetworkProcesses() throws {
        var sampler = NetworkProcessSampler()
        for invalid in ["", ",bytes_in,unknown,\nX.1,1,1,", ",bytes_in,bytes_out,\nX.1,not-a-number,2,",
                        ",bytes_in,bytes_out,\nX.-2,100,2,", ",bytes_in,bytes_out,\nmissing,100,2,"] {
            XCTAssertThrowsError(try sampler.consume(Data(invalid.utf8), at: start) { _ in
                XCTFail("Malformed records should not trigger a lookup")
                return .init(startedAt: nil, applicationPath: nil)
            })
        }
        XCTAssertNil(try read(&sampler, "", at: 0))
        XCTAssertEqual(try read(&sampler, "", at: 2), [])
    }

    func testOnlyTheOutermostApplicationBundleOwnsEmbeddedHelpers() {
        XCTAssertEqual(NetworkProcessSampler.enclosingApplication(
            of: "/Applications/Example.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"
        ), "/Applications/Example.app")
        XCTAssertEqual(NetworkProcessSampler.enclosingApplication(
            of: "/Users/me/Apps/工具.APP/Contents/MacOS/tool"
        ), "/Users/me/Apps/工具.APP")
        XCTAssertNil(NetworkProcessSampler.enclosingApplication(of: "/usr/libexec/client"))
        XCTAssertNil(NetworkProcessSampler.enclosingApplication(of: "/tmp/example.app.other/Contents/tool"))
    }

    private func read(_ sampler: inout NetworkProcessSampler, _ rows: String, at seconds: Double, startedAt: UInt64 = 1) throws -> [NetworkProcessRate]? {
        try sampler.consume(Data(",bytes_in,bytes_out,\n\(rows)".utf8), at: start + .seconds(seconds)) { _ in
            .init(startedAt: startedAt, applicationPath: nil)
        }
    }
}
