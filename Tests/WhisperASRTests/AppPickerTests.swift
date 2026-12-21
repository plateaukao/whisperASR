import XCTest
@testable import WhisperASR

final class AppPickerTests: XCTestCase {
    @MainActor
    func testRecordAfterFinishReloadsWithoutAnotherAppearance() async throws {
        let recorder = AudioRecorder()
        for _ in 0..<2 {
            let load = try XCTUnwrap(recorder.prepareAppPicker { [] })
            XCTAssertEqual(recorder.state, .loading)
            XCTAssertNil(recorder.prepareAppPicker { XCTFail("Duplicate request"); return [] })
            await load.value
            XCTAssertEqual(recorder.state, .ready)
            recorder.state = .recording
            recorder.state = .saving
            recorder.state = .idle
        }
    }

    @MainActor
    func testRetryIgnoresLateFailureAndCancelIgnoresLateSuccess() async throws {
        let recorder = AudioRecorder()
        let old = try XCTUnwrap(recorder.prepareAppPicker { throw CancellationError() })
        let retry = try XCTUnwrap(recorder.prepareAppPicker(retry: true) { [] })
        await old.value
        await retry.value
        XCTAssertEqual(recorder.state, .ready)

        recorder.cancelAppPicker()
        let pending = try XCTUnwrap(recorder.prepareAppPicker { [] })
        recorder.cancelAppPicker()
        await pending.value
        XCTAssertEqual(recorder.state, .idle)
    }
}
