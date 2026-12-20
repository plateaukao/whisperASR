import XCTest
@testable import WhisperASR

final class MinutesAutoSaveTests: XCTestCase {

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WhisperASR-MinutesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testSyncExportedMinutesHTMLWritesUpdatesAndRenames() throws {
        let exportDir = try makeTempDirectory()
        let item = TranscriptionItem(fileURL: URL(fileURLWithPath: "/tmp/Team Sync.m4a"))
        item.status = .completed
        item.minutesHTMLFragment = "<h1>Team Sync</h1><p>Initial summary</p>"
        item.minutesPromptName = "Default Meeting Minutes"

        XCTAssertTrue(item.hasSavedMinutes)
        XCTAssertTrue(TranscriptionStore.syncExportedMinutesHTML(for: item, in: exportDir))
        XCTAssertEqual(item.exportedMinutesFileName, "Team Sync.html")

        let firstURL = exportDir.appendingPathComponent("Team Sync.html")
        let firstContents = try String(contentsOf: firstURL, encoding: .utf8)
        XCTAssertTrue(firstContents.contains("<!DOCTYPE html>"))
        XCTAssertTrue(firstContents.contains("Initial summary"))

        // Regenerating minutes overwrites in place without creating duplicates.
        item.minutesHTMLFragment = "<h1>Team Sync</h1><p>Updated summary</p>"
        XCTAssertTrue(TranscriptionStore.syncExportedMinutesHTML(for: item, in: exportDir))
        XCTAssertEqual(item.exportedMinutesFileName, "Team Sync.html")
        let updatedContents = try String(contentsOf: firstURL, encoding: .utf8)
        XCTAssertTrue(updatedContents.contains("Updated summary"))
        XCTAssertFalse(updatedContents.contains("Initial summary"))

        // Renaming the recording moves the exported HTML to match the new name.
        item.fileName = "Weekly Standup.m4a"
        XCTAssertTrue(TranscriptionStore.syncExportedMinutesHTML(for: item, in: exportDir))
        XCTAssertEqual(item.exportedMinutesFileName, "Weekly Standup.html")
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))
        let renamedURL = exportDir.appendingPathComponent("Weekly Standup.html")
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamedURL.path))
    }

    func testSyncExportedMinutesHTMLHandlesNameCollision() throws {
        let exportDir = try makeTempDirectory()
        let existingURL = exportDir.appendingPathComponent("Meeting.html")
        try "<html>existing</html>".write(to: existingURL, atomically: true, encoding: .utf8)

        let item = TranscriptionItem(fileURL: URL(fileURLWithPath: "/tmp/Meeting.m4a"))
        item.status = .completed
        item.minutesHTMLFragment = "<h1>Meeting</h1><p>Notes</p>"

        XCTAssertTrue(TranscriptionStore.syncExportedMinutesHTML(for: item, in: exportDir))
        XCTAssertEqual(item.exportedMinutesFileName, "Meeting (2).html")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: exportDir.appendingPathComponent("Meeting (2).html").path
        ))
    }

    @MainActor
    func testShowSavedMinutesLoadsPersistedMinutesIntoGenerator() {
        let item = TranscriptionItem(fileURL: URL(fileURLWithPath: "/tmp/Roadmap.m4a"))
        item.status = .completed
        item.minutesHTMLFragment = "<h1>Roadmap</h1><p>Q3 priorities</p>"
        item.minutesPromptName = "Executive Summary"

        let generator = MinutesGenerator.shared
        generator.showSavedMinutes(for: item)

        XCTAssertEqual(generator.phase, .completed)
        XCTAssertEqual(generator.sourceItemID, item.id)
        XCTAssertEqual(generator.itemName, "Roadmap.m4a")
        XCTAssertEqual(generator.promptName, "Executive Summary")
        XCTAssertEqual(generator.htmlFragment, "<h1>Roadmap</h1><p>Q3 priorities</p>")
        XCTAssertTrue(generator.fullHTMLDocument.contains("Q3 priorities"))
    }
}
