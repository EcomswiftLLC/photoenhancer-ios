import XCTest
import UIKit
@testable import Clarivo

/// Screen state that must never show an old picture as the result: Export in the workspace, Continue in the batch queue.
final class WorkflowStateTests: XCTestCase {
    private let noModels = Enhancer(models: NoModels())

    private func asset(width: Int = 640, height: Int = 480) throws -> PhotoAsset {
        let data = TestImages.jpegData(TestImages.cgPattern(width: width, height: height))
        return try XCTUnwrap(PhotoAsset.from(data: data, title: "Test"))
    }

    @MainActor
    private func wait(timeout: TimeInterval = 30, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), "timed out")
    }

    /// Export stays off while the workspace is making a result, and after Stop (the comparison then shows an older
    /// result), so the export screen never labels a stale or unenhanced picture "This is your result".
    @MainActor
    func testWorkspaceExportWaitsForTheCurrentResult() async throws {
        let model = EnhanceModel(asset: try asset(), enhancer: noModels)
        XCTAssertFalse(model.canExport, "nothing is loaded yet")
        await model.load()
        XCTAssertTrue(model.canExport, "with no tool on, the photo itself can be exported")

        model.setEnabled(.autoFix, true)
        XCTAssertTrue(model.isProcessing)
        XCTAssertFalse(model.canExport, "Export must be off while the result is being made")
        try await wait { !model.isProcessing }
        XCTAssertNil(model.errorMessage)
        XCTAssertNotNil(model.afterImage)
        XCTAssertTrue(model.canExport)

        model.setEnabled(.sharpen, true)
        XCTAssertFalse(model.canExport)
        model.cancel()
        XCTAssertFalse(model.isProcessing)
        XCTAssertFalse(model.canExport, "after Stop the comparison shows the auto fix result, not auto fix + sharpen")

        model.setEnabled(.sharpen, false)
        try await wait { !model.isProcessing }
        XCTAssertTrue(model.canExport, "auto fix alone matches the finished result again")
    }

    /// Switching presets quickly: the replaced preview (here one that fails, as this enhancer has no AI model) must not
    /// end the current preview, set its error or enable Continue with the old preset's picture.
    @MainActor
    func testBatchPreviewBelongsToTheChosenPreset() async throws {
        let model = BatchModel(assets: [try asset(), try asset(width: 480, height: 640)], enhancer: noModels)
        model.choose(.upscale4x)
        model.choose(.autoEnhance)
        XCTAssertTrue(model.previewing)
        XCTAssertFalse(model.canContinue)
        try await wait { !model.previewing }
        XCTAssertNil(model.previewError, "the replaced preset's failure leaked into the current preview")
        XCTAssertEqual(model.previewPreset, .autoEnhance)
        XCTAssertNotNil(model.after)
        XCTAssertTrue(model.canContinue)

        model.choose(.sharpenUp)
        model.choose(.cleanLowLight)
        XCTAssertNil(model.previewPreset, "the auto enhance preview no longer matches the chosen preset")
        XCTAssertFalse(model.canContinue)
        try await wait { !model.previewing }
        XCTAssertEqual(model.preset, .cleanLowLight)
        XCTAssertNotNil(model.previewError, "AI noise removal needs the model, so this preview fails")
        XCTAssertFalse(model.canContinue, "Continue must not open the export with an earlier preset's preview")

        model.choose(.autoEnhance)
        try await wait { !model.previewing }
        XCTAssertTrue(model.canContinue)
    }

    /// Files and drag and drop open at most 30 photos; the rest are counted, so Home can say they were left out.
    func testFilesImportCountsPhotosPastTheLimit() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ImportLimit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = TestImages.jpegData(TestImages.cgPattern(width: 48, height: 32))
        let urls = try (0..<(MediaImport.maxBatch + 2)).map { index -> URL in
            let url = folder.appendingPathComponent("photo-\(index).jpg")
            try data.write(to: url)
            return url
        }
        let loaded = await MediaImport.assets(fromFiles: urls)
        XCTAssertEqual(loaded.assets.count, MediaImport.maxBatch)
        XCTAssertEqual(loaded.failed, 0)
        XCTAssertEqual(loaded.skipped, 2)

        let notice = try XCTUnwrap(MediaImport.importNotice(failed: 0, skipped: 2))
        XCTAssertEqual(notice.title, "Up to 30 photos at a time")
        XCTAssertTrue(notice.message.contains("2 photos were left out"), notice.message)
        XCTAssertTrue(MediaImport.importNotice(failed: 1, skipped: 0)?.message.contains("One file is not a photo") == true)
        XCTAssertNil(MediaImport.importNotice(failed: 0, skipped: 0))
    }
}
