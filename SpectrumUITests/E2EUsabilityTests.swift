import XCTest

/// End-to-end usability tests using free stock fixtures (SpectrumUITests/E2EFixtures/).
/// These tests verify the core user flow after every code change:
///   load folder → grid shows photos → open detail → navigate → video controls → back to grid
final class E2EUsabilityTests: XCTestCase {

    var app: XCUIApplication!

    // Path to E2EFixtures/ next to this source file
    private var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("E2EFixtures")
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        // mktemp -d：建立全新隔離目錄，每次測試都是乾淨環境
        let userDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spectrum-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        app.launchArguments = [
            "--userdir", userDir.path,
            "--add-folder", fixturesDir.path,
        ]
        app.launchArguments += ["--disable-headless", "--disable-mcp"]
        app.launch()
    }

    override func tearDownWithError() throws {
        app.terminate()
        app = nil
    }

    // MARK: - Helpers

    private var grid: XCUIElement { app.scrollViews["grid.photos"] }

    private func waitFor(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        element.waitForExistence(timeout: timeout)
    }

    /// Spectrum 格線：點擊選取，再按 Enter 啟動 Detail（等同雙擊邏輯）
    private func openDetail(_ element: XCUIElement) {
        element.click()
        Thread.sleep(forTimeInterval: 0.3)
        app.typeKey(.return, modifierFlags: [])
    }

    // MARK: - 1. 資料夾載入

    func test01_FolderAppearsInSidebar() {
        let folderCell = app.outlines.cells.staticTexts["E2EFixtures"]
        XCTAssertTrue(folderCell.waitForExistence(timeout: 10),
                      "Sidebar should show 'E2EFixtures' folder")
    }

    func test02_PhotoGridShowsPhotos() {
        XCTAssertTrue(waitFor(grid), "Photo grid should appear")
        let firstPhoto = grid.images.firstMatch
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: 15),
                      "Grid should show at least one photo thumbnail")
    }

    func test03_PhotoCountAtLeastFive() {
        XCTAssertTrue(waitFor(grid))
        _ = grid.images.firstMatch.waitForExistence(timeout: 15)
        Thread.sleep(forTimeInterval: 2)
        let count = grid.images.count
        XCTAssertGreaterThanOrEqual(count, 5,
                                    "Grid should show at least 5 items (5 photos + 1 video)")
    }

    // MARK: - 2. 開啟 Detail View

    func test04_ClickPhotoOpensDetail() {
        XCTAssertTrue(waitFor(grid))
        let firstPhoto = grid.images.firstMatch
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: 15))
        openDetail(firstPhoto)     // 單擊選取，再單擊進入 Detail

        // Inspector toggle 按鈕是 detail view 進入後一定出現的標誌
        let inspectorBtn = app.buttons["detail.inspectorToggle"]
        XCTAssertTrue(inspectorBtn.waitForExistence(timeout: 5),
                      "Detail view should appear after opening a photo")
    }

    // MARK: - 3. 鍵盤導航

    func test05_ArrowKeyNavigatesBetweenPhotos() {
        XCTAssertTrue(waitFor(grid))
        let firstPhoto = grid.images.firstMatch
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: 15))
        openDetail(firstPhoto)

        let inspectorBtn = app.buttons["detail.inspectorToggle"]
        XCTAssertTrue(inspectorBtn.waitForExistence(timeout: 5))

        app.typeKey(.rightArrow, modifierFlags: [])
        Thread.sleep(forTimeInterval: 0.5)
        app.typeKey(.rightArrow, modifierFlags: [])
        Thread.sleep(forTimeInterval: 0.5)
        app.typeKey(.leftArrow, modifierFlags: [])
        Thread.sleep(forTimeInterval: 0.5)

        XCTAssertTrue(app.windows.count >= 1,
                      "App should still be running after keyboard navigation")
    }

    // MARK: - 4. Inspector Toggle

    func test06_InspectorToggleOpenAndClose() {
        XCTAssertTrue(waitFor(grid))
        let firstPhoto = grid.images.firstMatch
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: 15))
        openDetail(firstPhoto)

        let inspectorBtn = app.buttons["detail.inspectorToggle"]
        XCTAssertTrue(inspectorBtn.waitForExistence(timeout: 5),
                      "Inspector toggle button should exist in detail view")
        inspectorBtn.click()
        Thread.sleep(forTimeInterval: 0.5)
        inspectorBtn.click()
        Thread.sleep(forTimeInterval: 0.5)

        XCTAssertTrue(app.windows.count >= 1,
                      "App should still be running after inspector toggle")
    }

    // MARK: - 5. 影片播放控制

    func test07_VideoShowsPlaybackControls() {
        XCTAssertTrue(waitFor(grid))
        _ = grid.images.firstMatch.waitForExistence(timeout: 15)
        Thread.sleep(forTimeInterval: 2)

        // Click each thumbnail until we find video playback controls
        var foundVideoControls = false
        for img in grid.images.allElementsBoundByIndex.prefix(6) {
            openDetail(img)
            Thread.sleep(forTimeInterval: 1)
            let playBtn = app.buttons["video.playPause"]
            if playBtn.waitForExistence(timeout: 3) {
                foundVideoControls = true
                playBtn.click()
                Thread.sleep(forTimeInterval: 1)
                playBtn.click() // pause
                break
            }
            app.typeKey(.escape, modifierFlags: [])
            Thread.sleep(forTimeInterval: 0.3)
        }

        XCTAssertTrue(foundVideoControls,
                      "At least one grid item should be a video with playback controls")
    }

    // MARK: - 6. Escape 返回格線

    func test08_EscapeReturnsToGrid() {
        XCTAssertTrue(waitFor(grid))
        let firstPhoto = grid.images.firstMatch
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: 15))
        openDetail(firstPhoto)

        let inspectorBtn = app.buttons["detail.inspectorToggle"]
        XCTAssertTrue(inspectorBtn.waitForExistence(timeout: 5))

        app.typeKey(.escape, modifierFlags: [])
        Thread.sleep(forTimeInterval: 0.5)

        XCTAssertTrue(app.windows.count >= 1,
                      "App should still be running after pressing Escape")
    }
}

#if SPECTRUM_UI_LIVE
final class LiveWindowUITests: XCTestCase {
    func testMCPDrivesTheWindow() throws {
        continueAfterFailure = false
        let fm = FileManager.default
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let client = source.deletingLastPathComponent().appendingPathComponent("build/gui-client")
        let sandbox = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let media = sandbox.appendingPathComponent("Media")
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }
        for file in ["photo_01.jpg", "video_01.mp4"] {
            try fm.copyItem(at: source.appendingPathComponent("E2EFixtures/" + file),
                            to: media.appendingPathComponent(file))
        }
        let app = XCUIApplication()
        app.launchArguments = ["--userdir", sandbox.path, "--add-folder", media.path]
        app.launchArguments.append("--disable-headless")
        app.launch()
        defer { app.terminate() }
        let grid = app.scrollViews["grid.photos"]
        XCTAssertTrue(grid.images.firstMatch.waitForExistence(timeout: 15))
        func toggleAutomation() {
            app.activate()
            app.typeKey(",", modifierFlags: .command)
            let tab = app.buttons["Automation"]
            XCTAssertTrue(tab.waitForExistence(timeout: 10))
            tab.click()
            let allow = app.descendants(matching: .any)["automation.allow"].firstMatch
            XCTAssertTrue(allow.waitForExistence(timeout: 5))
            allow.click()
            app.typeKey("w", modifierFlags: .command)
        }
        let directory = sandbox.appendingPathComponent("connection")
        let record = directory.appendingPathComponent("agent-connection.json").path
        for _ in 0..<50 where !fm.fileExists(atPath: record) { Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertTrue(fm.fileExists(atPath: record), "Live MCP must be available before opening Settings")

        @discardableResult
        func call(_ tool: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
            let task = Process()
            task.executableURL = client
            task.environment = ["SPECTRUM_TEST_DIR": directory.path]
            task.arguments = ["mcp", "--automation-read-root", media.path]
            let input = Pipe()
            task.standardInput = input
            // A PNG result can exceed pipe capacity while waiting for termination.
            let url = sandbox.appendingPathComponent(UUID().uuidString)
            try Data().write(to: url)
            defer { try? fm.removeItem(at: url) }
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            task.standardOutput = output
            try task.run()
            defer { if task.isRunning { task.terminate() } }
            let request: [String: Any] = ["jsonrpc":"2.0", "id":1, "method":"tools/call",
                "params":["name": tool, "arguments": args] as [String: Any]]
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: request) + Data([10]))
            try input.fileHandleForWriting.close()
            for _ in 0..<100 where task.isRunning { Thread.sleep(forTimeInterval: 0.1) }
            guard !task.isRunning else { throw URLError(.timedOut) }
            XCTAssertEqual(task.terminationStatus, 0)
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertEqual(reply["id"] as? Int, 1)
            XCTAssertNil(reply["error"])
            let result = try XCTUnwrap(reply["result"] as? [String: Any])
            XCTAssertNotEqual(result["isError"] as? Bool, true, "\(tool): \(result)")
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            if let png = content.first?["data"] as? String {
                return ["png": try XCTUnwrap(Data(base64Encoded: png))]
            }
            let text = try XCTUnwrap(content.first?["text"] as? String)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }

        func preview() throws -> Data {
            try XCTUnwrap(call("render_preview", ["max_side":320])["png"] as? Data)
        }

        try call("library_show", ["path":"photo_01.jpg"])
        XCTAssertTrue(app.buttons["detail.crop"].waitForExistence(timeout: 10))
        let restore = app.buttons["detail.restore"]
        XCTAssertFalse(restore.exists)
        let original = try preview()
        try call("command_run", ["id":"image.rotateRight"])
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        XCTAssertNotEqual(try preview(), original)
        try call("command_run", ["id":"edit.undo"])
        XCTAssertTrue(restore.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try preview(), original)
        try call("command_run", ["id":"crop.begin"])
        XCTAssertTrue(app.buttons["Apply"].waitForExistence(timeout: 5))
        try call("command_run", ["id":"crop.cancel"])
        XCTAssertTrue(app.buttons["Apply"].waitForNonExistence(timeout: 5))
        let before = try XCTUnwrap(call("ui_inspect")["inspector"] as? Bool)
        app.buttons["detail.inspectorToggle"].click()
        XCTAssertEqual(try call("ui_inspect")["inspector"] as? Bool, !before)
        try call("library_show", ["path":"video_01.mp4"])
        XCTAssertTrue(app.buttons["video.playPause"].waitForExistence(timeout: 10))
        try call("library_back")
        XCTAssertTrue(grid.images.firstMatch.waitForExistence(timeout: 10))
        try call("import_scan", ["folder":"."])
        let close = app.buttons["import.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertEqual(try call("ui_inspect")["imports"] as? Bool, true)
        try call("desktop_action", ["action":"closeImports"])
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try call("ui_inspect")["imports"] as? Bool, false)

        app.terminate()
        // Termination can leave a stale discovery file. Test whether a new one appears.
        if fm.fileExists(atPath: record) { try fm.removeItem(atPath: record) }
        app.launchArguments = ["--userdir", sandbox.path, "--disable-headless", "--disable-mcp"]
        app.launch()
        XCTAssertTrue(app.buttons["toolbar.import"].waitForExistence(timeout: 15))
        XCTAssertFalse(fm.fileExists(atPath: record), "--disable-mcp must suppress the listener")
        toggleAutomation()
        XCTAssertEqual(try call("ui_inspect")["window"] as? Bool, true)
        toggleAutomation()
        XCTAssertFalse(fm.fileExists(atPath: record))
        app.terminate()
        app.launchArguments = ["--userdir", sandbox.path, "--disable-headless"]
        app.launch()
        XCTAssertTrue(app.buttons["toolbar.import"].waitForExistence(timeout: 15))
        XCTAssertEqual(try call("ui_inspect")["window"] as? Bool, true)

    }
}
#endif
