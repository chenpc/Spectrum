import ImageIO
import XCTest
import SwiftUI
import SwiftData
import AppKit
import AVFoundation
import CoreGraphics
@testable import Spectrum

final class SpectrumSessionTests: XCTestCase {
    func testDocumentIsolationAndClose() throws {
        var s = SpectrumSession()
        XCTAssertThrowsError(try s.document())
        let a = s.open("a")
        let b = s.open("b")
        try s.execute(.rotateLeft, doc: a)
        XCTAssertEqual(s.active, b)
        XCTAssertTrue(try s.document().edits.isEmpty)
        XCTAssertThrowsError(try s.close(a))
        XCTAssertEqual(s.open("a"), a)
        XCTAssertEqual(try s.document().edits, [.rotate(-90)])
        try s.close(force: true)
        XCTAssertEqual(s.active, b)
        XCTAssertThrowsError(try s.select(a))
        try s.close()
        XCTAssertNil(s.active)
    }

    func testFailedCommandPreservesHistory() throws {
        var s = SpectrumSession()
        let id = s.open("a")
        try s.execute(.flip)
        s.markSaved(id)
        try s.execute(.restore)
        XCTAssertThrowsError(try s.execute(.crop, crop: CropRect(x: 0.1, y: 0, width: 1, height: 1)))
        XCTAssertEqual(try s.execute(.undo), [.flipH])
        XCTAssertFalse(try s.document().dirty)
        XCTAssertEqual(try s.execute(.redo), [])
        try s.execute(.undo)
        try s.execute(.rotateRight)
        XCTAssertThrowsError(try s.execute(.redo))
        XCTAssertEqual(try s.document().edits, [.flipH, .rotate(90)])
    }

    func testReplaceCropAndTransform() throws {
        var s = SpectrumSession()
        _ = s.open("a")
        let c = CropRect(x: 0, y: 0, width: 0.25, height: 0.5)
        try s.execute(.crop, crop: c)
        try s.execute(.rotateLeft)
        XCTAssertEqual(try CompositeEdit.from(s.document().edits).crop, c.rotated(by: -90))
        XCTAssertEqual(try s.execute(.crop, crop: c), [.rotate(-90), .crop(c)])
    }
}

extension SpectrumSessionTests {
    func testJobsUseSnapshotsAndAreConsumedOnlyOnce() throws {
        var session = SpectrumSession()
        let a = session.open("a")
        try session.execute(.rotateLeft)
        let job = try session.beginJob("render_preview")
        try session.execute(.flip)
        XCTAssertFalse(job.edit.flipH)
        XCTAssertEqual(job.edit.rotation, 270)
        XCTAssertThrowsError(try session.close(a))
        XCTAssertFalse(job.progress.isCancelled)
        try session.finishJob(job)
        XCTAssertThrowsError(try session.finishJob(job))
        XCTAssertTrue(session.jobs.isEmpty)
    }

    func testCloseCancelsOnlyAttachedJobsAndRejectsLateResults() throws {
        var session = SpectrumSession()
        let a = session.open("a")
        let first = try session.beginJob("doc_export")
        let second = try session.beginJob("render_preview")
        let b = session.open("b")
        let other = try session.beginJob("render_preview")
        try session.close(a)
        XCTAssertTrue(first.progress.isCancelled)
        XCTAssertTrue(second.progress.isCancelled)
        XCTAssertEqual(session.active, b)
        XCTAssertFalse(other.progress.isCancelled)
        XCTAssertNotEqual(session.open("a"), a)
        XCTAssertThrowsError(try session.finishJob(first))
        try session.finishJob(other)
        XCTAssertTrue(session.jobs.isEmpty)
    }
}

final class SpectrumLiveControlTests: XCTestCase {
    @MainActor
    func testAuthenticatedWindowControlAndRevocation() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:tmp) }
        let directory = tmp.appendingPathComponent("control")
        let root = tmp.appendingPathComponent("media")
        try fm.createDirectory(at: root, withIntermediateDirectories:true)
        let fixture = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures/richexif.jpg")
        let image = root.appendingPathComponent("photo.jpg")
        try fm.copyItem(at:fixture,to:image)
        let window = WindowSession()
        let control = DesktopControl(directory:directory,read:root.path)
        control.attach(window)
        defer { control.detach(window) }
        let hidden = window.host.session.open(fixture.path)
        let visible = window.host.session.open(image.path)
        XCTAssertThrowsError(try SessionEndpoint.discover(in:directory))
        control.configure(true)
        XCTAssertTrue(control.enabled,control.status)
        let endpoint = try SessionEndpoint.discover(in:directory)
        let token = URL(fileURLWithPath:endpoint.tokenPath)
        let attributes = try fm.attributesOfItem(atPath:token.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int,0o600)
        let roots = window.host.rootDescription
        let verified = try await Task.detached {
            func invoke(_ tool:String, _ args:JSONObject = [:]) throws -> JSONObject {
                try endpoint.call(["roots":roots,"tool":tool,"arguments":args])
            }
            let list = try invoke("list_documents")["documents"] as? [JSONObject]
            XCTAssertEqual(list?.count,1)
            XCTAssertEqual(list?.first?["id"] as? String,visible)
            XCTAssertThrowsError(try invoke("doc_inspect",["doc":hidden]))
            XCTAssertThrowsError(try endpoint.call(["roots":JSONObject(),"tool":"command_run","arguments":["id":"image.flipH"]]))
            XCTAssertThrowsError(try invoke("doc_save",["path":"no.xmp"]))
            _ = try invoke("command_run",["id":"image.rotateLeft"])
            let preview = try invoke("render_preview",["max_side":64])
            return preview["mimeType"] as? String
        }.value
        XCTAssertEqual(verified,"image/png")
        XCTAssertEqual(try window.host.session.document().edits,[.rotate(-90)])
        XCTAssertEqual(try window.host.session.document().undo.count, 1)
        let secret = try Data(contentsOf:token)
        try Data(repeating:0,count:secret.count).write(to:token)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:token.path)
        let rejected = await Task.detached {
            (try? endpoint.call(["roots":roots,"tool":"command_run","arguments":["id":"image.flipH"]])) == nil
        }.value
        XCTAssertTrue(rejected)
        XCTAssertEqual(try window.host.session.document().undo.count, 1)
        control.configure(false)
        XCTAssertFalse(fm.fileExists(atPath:token.path))
        XCTAssertThrowsError(try SessionEndpoint.discover(in:directory))
        XCTAssertTrue(window.host.reads.isEmpty)
        XCTAssertTrue(window.host.media.isEmpty)
    }
}

extension SpectrumSessionTests {
    func testTransportSnapshotsAreIndependentOfHistory() throws {
        var session = SpectrumSession()
        let movie = session.open("clip.mp4", video: .init(duration: 10, fps: 25))
        let photo = session.open("a.jpg")
        XCTAssertThrowsError(try session.execute(.play))
        XCTAssertThrowsError(try session.execute(.gyroSet, gyro: GyroConfig()))
        XCTAssertThrowsError(try session.execute(.rotateLeft, doc: movie))
        try session.execute(.seek, doc: movie, seconds: 3)
        let preview = try session.beginJob("render_preview", doc: movie)
        for invalid in [-1.0, 11, .nan, .infinity] {
            XCTAssertThrowsError(try session.execute(.seek, doc: movie, seconds: invalid))
        }
        XCTAssertEqual(try session.document(movie).video?.seconds, 3)
        try session.execute(.play, doc: movie)
        XCTAssertTrue(try session.document(movie).video?.playing == true)
        try session.execute(.pause, doc: movie)
        try session.execute(.seek, doc: movie, seconds: 10)
        XCTAssertEqual(preview.time, 3)
        XCTAssertTrue(try session.document(movie).undo.isEmpty)
        XCTAssertFalse(try session.document(movie).dirty)
        XCTAssertEqual(session.active, photo)
        try session.execute(.play, doc: movie)
        XCTAssertEqual(try session.document(movie).video?.position, 0)
        session.observePlayback(movie, seconds: 8, playing: false, duration: 10)
        XCTAssertEqual(try session.document(movie).video?.seconds, 8)
    }

    func testGyroHistoryAndParameterValidation() throws {
        var session = SpectrumSession()
        let id = session.open("a.mov", video: .init(duration: 12))
        let config = try GyroConfig.applying(["smooth": 0.25, "horizon_lock_enabled": true], to: nil)
        try session.execute(.gyroSet, gyro: config)
        let json = try XCTUnwrap(session.document().current.gyro)
        session.markSaved(id)
        let patch = try GyroConfig.applying(["fov": 1.2], to: json)
        XCTAssertEqual(patch.smooth, 0.25)
        XCTAssertTrue(patch.horizonLockEnabled)
        XCTAssertThrowsError(try GyroConfig.applying(["lens_db_dir": "/tmp"], to: json))
        XCTAssertThrowsError(try session.execute(.gyroSet, gyro: GyroConfig(smooth: 2)))
        XCTAssertEqual(try session.document().undo.count, 1)
        try session.execute(.gyroReset)
        XCTAssertNil(try session.document().current.gyro)
        try session.execute(.undo)
        XCTAssertEqual(try session.document().current.gyro, json)
        XCTAssertFalse(try session.document().dirty)
        try session.execute(.redo)
        XCTAssertTrue(try session.document().dirty)
    }

    func testMovieFramesAndGyroSidecarRoundTrip() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures/video_01.mp4")
        let copy = tmp.appendingPathComponent("clip.mp4")
        try fm.copyItem(at: fixture, to: copy)
        let root = try AutomationRoot(tmp.path)
        var host = SessionHost(reads: [root], write: root)
        _ = try host.call("doc_open", ["path":"clip.mp4"])
        let state = try XCTUnwrap(host.session.document().video)
        XCTAssertEqual(state.fps, 25)
        XCTAssertEqual(state.duration, 10, accuracy: 0.1)
        let first = try host.call("render_preview", ["max_side": 96])
        XCTAssertThrowsError(try host.call("command_run", ["id":"video.seek","params":["seconds":true]]))
        _ = try host.call("command_run", ["id":"video.seek","params":["seconds":6.0]])
        let second = try host.call("render_preview", ["max_side": 96])
        XCTAssertNotEqual(try XCTUnwrap(first["data"] as? String), try XCTUnwrap(second["data"] as? String))
        _ = try host.call("command_run", ["id":"gyro.set","params":["smooth":0.4]])
        _ = try host.call("doc_save", ["path":"clip.mp4.xmp"])
        _ = try host.call("doc_close", [:])
        _ = try host.call("doc_open", ["path":"clip.mp4"])
        let json = try XCTUnwrap(host.session.document().current.gyro)
        let gyro = try JSONDecoder().decode(GyroConfig.self, from: Data(json.utf8))
        XCTAssertEqual(gyro.smooth, 0.4)
        XCTAssertEqual(try Data(contentsOf:copy), try Data(contentsOf:fixture))
    }
}

extension SpectrumSessionTests {
    func testSelectionAnchorAndExtension() {
        var s = SpectrumSession.Selection()
        s.replace(["c"])
        s.extend(to: "a", in: ["a","b","c","d"])
        XCTAssertEqual(s.paths, ["a","b","c"])
        XCTAssertEqual(s.anchor, "a")
        s.toggle("a")
        XCTAssertEqual(s.anchor, "b")
        s.toggle("d")
        XCTAssertEqual(s.anchor, "d")
        s.replace([])
        XCTAssertNil(s.anchor)
    }

    func testLibraryPagingPairingAndRestrictedSelection() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures/richexif.jpg")
        try fm.copyItem(at: fixture, to: tmp.appendingPathComponent("A.jpg"))
        try Data().write(to: tmp.appendingPathComponent("A.MOV"))
        try Data().write(to: tmp.appendingPathComponent("B.mp4"))
        try Data().write(to: tmp.appendingPathComponent("notes.txt"))
        try fm.createSymbolicLink(at: tmp.appendingPathComponent("outside.jpg"), withDestinationURL: fixture)
        try fm.createSymbolicLink(at: tmp.appendingPathComponent("outside"), withDestinationURL: fixture.deletingLastPathComponent())
        var host = SessionHost(reads:[try AutomationRoot(tmp.path)])
        let page = try host.call("library_list", ["limit":1])
        XCTAssertEqual(page["total"] as? Int, 2)
        XCTAssertEqual((page["items"] as? [JSONObject])?.count, 1)
        let query = try host.call("library_list", ["query":"a.JpG"])
        let entry = try XCTUnwrap((query["items"] as? [JSONObject])?.first)
        XCTAssertEqual(entry["livePhotoMovie"] as? String, tmp.appendingPathComponent("A.MOV").path)
        XCTAssertThrowsError(try host.call("library_list", ["folder":"outside"]))
        XCTAssertThrowsError(try host.call("library_list", ["folder":"../"]))
        _ = try host.call("library_select", ["paths":["A.jpg"]])
        XCTAssertThrowsError(try host.call("library_select", ["paths":["B.mp4","outside.jpg"]]))
        _ = try host.call("library_open", [:])
        XCTAssertEqual(try host.session.document().path, tmp.appendingPathComponent("A.jpg").path)
    }
}

extension SpectrumSessionTests {
    func testSharedCapabilitySaveAndChangedSidecarProtection() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories:true)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures/richexif.jpg")
        let image = tmp.appendingPathComponent("photo.jpg")
        try fm.copyItem(at: source, to: image)
        let xmp = image.appendingPathExtension("xmp")
        var host = SessionHost()
        try host.grantWrite(tmp.path)
        try host.grantRead(tmp.path)
        _ = try host.call("doc_open", ["path":"photo.jpg"])
        _ = try host.call("command_run", ["id":"image.flipH"])
        _ = try host.call("doc_save", [:])
        XCTAssertTrue(fm.fileExists(atPath:xmp.path))
        _ = try host.call("command_run", ["id":"image.rotateRight"])
        _ = try host.call("doc_save", [:])
        _ = try host.call("doc_close", [:])
        XCTAssertTrue(host.sidecars.isEmpty)
        _ = try host.call("doc_open", ["path":"photo.jpg"])
        XCTAssertEqual(try CompositeEdit.from(host.session.document().edits).rotation, 90)
        _ = try host.call("doc_save", [:])
        let foreign = Data("independent edit".utf8)
        try foreign.write(to:xmp, options:.atomic)
        _ = try host.call("command_run", ["id":"image.restore"])
        XCTAssertThrowsError(try host.call("doc_save", [:]))
        XCTAssertEqual(try Data(contentsOf:xmp), foreign)
        XCTAssertTrue(try host.session.document().dirty)
        _ = try host.call("doc_save", ["path":"other.xmp"])
        _ = try host.call("doc_save", [:])
        XCTAssertEqual(try Data(contentsOf:xmp), foreign)
    }

    func testAliasDoesNotGrantImplicitSaveTarget() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:tmp) }
        try fm.createDirectory(at:tmp, withIntermediateDirectories:true)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures/richexif.jpg")
        try fm.copyItem(at:source,to:tmp.appendingPathComponent("photo.jpg"))
        var host = SessionHost()
        try host.grantRead(tmp.path)
        try host.grantWrite(tmp.path + "/.")
        _ = try host.call("doc_open", ["path":"photo.jpg"])
        XCTAssertThrowsError(try host.call("doc_save", [:]))
        _ = try host.call("doc_export", ["path":"export.png"])
        XCTAssertThrowsError(try host.call("doc_save", [:]))
        _ = try host.call("doc_save", ["path":"export.xmp"])
        _ = try host.call("doc_save", [:])
        XCTAssertFalse(fm.fileExists(atPath:tmp.appendingPathComponent("photo.jpg.xmp").path))
    }
}

extension SpectrumSessionTests {
    func testCopiesKeepSourceAndSaveTargetsIsolated() throws {
        var host = SessionHost()
        let source = host.session.open("source.jpg")
        host.sidecars[source] = SidecarTarget(path:"source.jpg.xmp",stamp:nil)
        try host.session.execute(.rotateLeft)
        let result = try host.call("command_run", ["id":"image.duplicate"])
        let copy = try XCTUnwrap(result["document"] as? JSONObject)
        let id = try XCTUnwrap(copy["id"] as? String)
        XCTAssertEqual(host.session.active, id)
        XCTAssertNil(host.sidecars[id])
        XCTAssertTrue(try host.session.document(id).dirty)
        XCTAssertThrowsError(try host.session.close(id))
        try host.session.execute(.flip)
        XCTAssertEqual(try host.session.document(source).edits, [.rotate(-90)])
        XCTAssertEqual(host.session.open("source.jpg"), source)
        _ = try host.call("command_run", ["id":"image.duplicate","doc":id])
        XCTAssertEqual(host.session.active, source)
    }

    func testPasteUsesSnapshotAndRespectsHistory() throws {
        var session = SpectrumSession()
        let a = session.open("a")
        XCTAssertThrowsError(try session.execute(.pasteEdits))
        try session.execute(.flip)
        try session.execute(.copyEdits)
        try session.execute(.rotateRight)
        let b = session.open("b")
        try session.execute(.pasteEdits)
        XCTAssertEqual(try session.document(b).edits, [.flipH])
        XCTAssertEqual(try session.document(a).edits, [.flipH,.rotate(90)])
        XCTAssertEqual(try session.execute(.undo), [])
        session.clearClipboard()
        XCTAssertThrowsError(try session.execute(.pasteEdits))
        XCTAssertEqual(try session.execute(.redo), [.flipH])
    }

    func testBudgetStopsBatchAfterCompletedStep() throws {
        var host = SessionHost()
        host.batchReplyBudget = 10
        _ = host.session.open("a")
        let result = try host.call("command_batch", ["commands":[["id":"image.flipH"],["id":"image.rotateLeft"]]])
        XCTAssertEqual(result["completed"] as? Int, 1)
        XCTAssertEqual(result["failed"] as? Int, 0)
        XCTAssertNotNil(result["error"])
        XCTAssertEqual(try host.session.document().edits, [.flipH])
    }
}

extension SpectrumLiveControlTests {
    @MainActor
    func testQueuedTimeoutWithdrawsCommand() {
        var dispatched = false
        let ticket = ControlTicket { dispatched = true; return [:] }
        XCTAssertThrowsError(try ticket.wait(seconds: 0)) {
            XCTAssertEqual(String(describing: $0), "timeout: not run")
        }
        ticket.dispatch()
        XCTAssertFalse(dispatched)
    }

    @MainActor
    func testRunningTimeoutDoesNotCancelOrReplayMutation() throws {
        let entered = DispatchSemaphore(value:0)
        let resume = DispatchSemaphore(value:0)
        var mutations = 0
        let ticket = ControlTicket {
            entered.signal()
            guard resume.wait(timeout:.now()+5) == .success else { throw SessionError("test deadline") }
            mutations += 1
            return ["count":mutations]
        }
        DispatchQueue.global().async {
            defer { resume.signal() }
            guard entered.wait(timeout:.now()+5) == .success else { return XCTFail("did not start") }
            do {
                _ = try ticket.wait(seconds:0)
                XCTFail("Expected timeout")
            } catch {
                XCTAssertEqual(String(describing:error),"timeout: no reply in 0s")
            }
        }
        ticket.dispatch()
        ticket.dispatch()
        XCTAssertEqual(try ticket.wait(seconds:0)["count"] as? Int,1)
        XCTAssertEqual(mutations,1)
    }
}

extension SpectrumSessionTests {
    func testBatchWaitsForPollAndCancellationStopsRemainingSteps() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        let fixtures = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures")
        var host = SessionHost()
        try host.grantRead(fixtures.path)
        try host.grantWrite(folder.path)
        _ = try host.call("doc_open",["path":"richexif.jpg"])
        let commands: [JSONObject] = [
            ["id":"image.rotateLeft"],
            ["id":"file.export","params":["path":"preview.png"]],
            ["id":"image.restore"],
        ]
        var program = try SessionProgram("command_batch",args:["commands":commands],host:host)
        guard case .render(let request) = try program.advance(&host) else {
            return XCTFail("Export should yield")
        }
        let rendered = try request.run { _ in }
        let output = folder.appendingPathComponent("preview.png")
        XCTAssertFalse(FileManager.default.fileExists(atPath:output.path))
        XCTAssertEqual(try host.session.document().edits,[.rotate(-90)])
        host.session.cancelJob(request.job.id)
        let completed = Result { try host.poll(request,.success(rendered)) }
        guard case .finished(let report) = try program.advance(&host,completed:completed) else {
            return XCTFail("Cancelled program resumed")
        }
        XCTAssertEqual(report["completed"] as? Int,1)
        XCTAssertEqual(report["failed"] as? Int,1)
        XCTAssertEqual(try host.session.document().edits,[.rotate(-90)])
        XCTAssertFalse(FileManager.default.fileExists(atPath:output.path))
    }
}

#if !SPECTRUM_HEADLESS_TESTS
@MainActor
final class SessionPlayerViewTests: XCTestCase {
    func send(_ command: String, params: JSONObject = [:],
              owner: WindowSession, folder: URL, client: String?) async throws {
        let arguments: JSONObject = ["id": command, "params": params]
        let discovery = folder.appendingPathComponent("connection")
        guard let client else {
            _ = try owner.invoke("command_run", args: arguments)
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: client)
        process.environment = ["SPECTRUM_TEST_DIR": discovery.path]
        let read = ["--automation-read-root", folder.path]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.arguments = ["mcp"] + read
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let request: JSONObject = ["jsonrpc":"2.0", "id":1, "method":"tools/call",
            "params":["name":"command_run", "arguments":arguments]]
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: request) + Data([10]))
        try input.fileHandleForWriting.close()
        for _ in 0..<500 where process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        guard !process.isRunning else { throw SessionError("Live client timed out") }
        XCTAssertEqual(process.terminationStatus, 0)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? JSONObject)
        XCTAssertNil(reply["error"])
        XCTAssertEqual(reply["id"] as? Int, 1)
        let result = try XCTUnwrap(reply["result"] as? JSONObject)
        XCTAssertNotEqual(result["isError"] as? Bool, true, "\(result)")
    }

    func testLiveSeekReachesThePausedPlayerWithoutWritingXMP() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures/video_01.mp4")
        let copy = folder.appendingPathComponent("clip.mp4")
        try FileManager.default.copyItem(at: source, to: copy)
        let control = WindowSession()
        control.host.reads = [try AutomationRoot(folder.path)]
        let photo = PhotoItem(filePath: copy.path, fileName: "clip.mp4", dateTaken: Date(),
                              isVideo: true, duration: 10)
        let container = try ModelContainer(for: ScannedFolder.self, Photo.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        control.present(photo, bookmark: nil)
        let root = PhotoDetailView(windowSession: control, photo: photo)
            .modelContainer(container)
            .frame(width: 640, height: 400)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x:0,y:0,width:640,height:400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        for _ in 0..<40 where control.host.session.active == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(try control.host.session.document().path, copy.path)
        let client = ProcessInfo.processInfo.environment["SPECTRUM_SMOKE_CLIENT"]
        let endpoint = DesktopControl(directory: folder.appendingPathComponent("connection"), read: folder.path)
        if client != nil {
            endpoint.attach(control)
            endpoint.configure(true)
            XCTAssertTrue(endpoint.enabled, endpoint.status)
        }
        defer { endpoint.detach(control) }
        try await send("gyro.set", params: ["smooth":0.5], owner: control, folder: folder, client: client)
        try await send("video.seek", params: ["seconds":3], owner: control, folder: folder, client: client)
        func findPlayer(_ view: NSView) -> VideoPlayerNSView? {
            if let player = view as? VideoPlayerNSView { return player }
            for child in view.subviews {
                if let player = findPlayer(child) { return player }
            }
            return nil
        }
        for _ in 0..<100 {
            if let player = findPlayer(host), abs(player.currentTime - 3) < 0.25 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let player = try XCTUnwrap(findPlayer(host))
        XCTAssertEqual(player.currentTime, 3, accuracy: 0.25)
        XCTAssertTrue(player.isPaused)
        try await send("video.seek", params: ["seconds":5], owner: control, folder: folder, client: client)
        for _ in 0..<100 where abs(player.currentTime - 5) > 0.25 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.currentTime, 5, accuracy: 0.25)
        XCTAssertTrue(player.isPaused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.appendingPathExtension("xmp").path))
        player.stop()
    }
}
#endif

extension SpectrumSessionTests {
    func testHLGSessionJPEG() throws {
        let input = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var host = SessionHost(reads: [try AutomationRoot(input.path)], write: try AutomationRoot(folder.path))
        let name = "hlg_synthetic_patches.heic"
        _ = try host.call("doc_open", ["path": name])
        let metadata = try host.call("media_metadata", [:])["metadata"] as? JSONObject
        XCTAssertEqual(metadata?["hdr"] as? String, "HLG")
        _ = try host.call("command_run", ["id":"image.rotateLeft"])
        let result = try host.call("doc_export", ["path":"patches.jpg"])
        XCTAssertEqual(result["mimeType"] as? String, "image/jpeg")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(input.appendingPathComponent(name) as CFURL, nil))
        let raw = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let data = try Data(contentsOf: folder.appendingPathComponent("patches.jpg"))
        let jpeg = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(jpeg) as String?, "public.jpeg")
        let output = try XCTUnwrap(CGImageSourceCreateImageAtIndex(jpeg, 0, nil))
        XCTAssertEqual(output.width, raw.height)
        XCTAssertEqual(output.height, raw.width)
        XCTAssertNil(HDRFormat.detect(source: jpeg))
    }
}

extension SpectrumSessionTests {
    func testAutosaveOnlyAcknowledgesWrittenRevision() throws {
        var session = SpectrumSession()
        let id = session.open("photo.jpg")
        _ = try session.execute(.rotateLeft)
        let snapshot = try session.document().current
        _ = try session.execute(.flip)
        session.markSaved(id, snapshot: snapshot)
        XCTAssertTrue(try session.document().dirty)
        _ = try session.execute(.undo)
        XCTAssertFalse(try session.document().dirty)
    }
}

extension SpectrumSessionTests {
    func testViewSettingsAreLocalAndDoNotEditMedia() throws {
        var host = SessionHost()
        let first = host.session.open("first.jpg")
        let second = host.session.open("second.jpg")
        _ = try host.call("command_run", ["doc": first, "id": "view.zoom", "params": ["factor": 2]])
        _ = try host.call("command_run", ["doc": first, "id": "view.edr", "params": ["enabled": false]])
        XCTAssertThrowsError(try host.call("command_run", ["id": "view.edr", "params": ["enabled": 1]]))
        XCTAssertThrowsError(try host.session.execute(.zoom, zoom: .infinity))
        let doc = try host.session.document(first)
        XCTAssertFalse(doc.edr)
        XCTAssertEqual(doc.zoom, 2)
        XCTAssertFalse(doc.dirty)
        XCTAssertTrue(doc.undo.isEmpty)
        XCTAssertEqual(host.session.active, second)
        XCTAssertEqual(try host.session.document().zoom, 1)
    }
}

extension SpectrumSessionTests {
    func testCropDraftIsolatedUntilCommitAndInvalidatedByEdit() throws {
        var host = SessionHost()
        let first = host.session.open("photo.jpg")
        let second = host.session.open("other.jpg")
        func run(_ command: String, _ params: JSONObject = [:]) throws {
            _ = try host.call("command_run", ["id": command, "params": params, "doc": first])
        }
        try run("crop.begin")
        try run("crop.update", ["x": 0, "y": 0, "width": 0.5, "height": 1])
        XCTAssertThrowsError(try run("crop.update", ["x": 1, "y": 0, "width": 0.5, "height": 1]))
        XCTAssertEqual(try host.session.document(first).draft?.width, 0.5)
        XCTAssertFalse(try host.session.document(first).dirty)
        XCTAssertNil(try host.session.document(second).draft)
        try run("crop.commit")
        XCTAssertEqual(try host.session.document(first).undo.count, 1)
        try run("crop.begin")
        XCTAssertEqual(try host.session.document(first).draft?.width, 0.5)
        try run("crop.cancel")
        XCTAssertEqual(try host.session.document(first).undo.count, 1)
        try run("crop.begin")
        try run("image.rotateLeft")
        XCTAssertThrowsError(try run("crop.commit"))
        XCTAssertEqual(host.session.active, second)
    }

    func testRescanAndBackgroundCommandsKeepVisibleDocumentAndHistory() throws {
        var session = SpectrumSession()
        let photo = PhotoItem(filePath: "a.jpg", fileName: "a.jpg", dateTaken: Date(), livePhotoMovPath: "a.mov")
        session.present(photo)
        let id = try session.document().id
        try session.execute(.livePlay)
        XCTAssertTrue(try session.document().livePlaying)
        try session.execute(.cropBegin)
        XCTAssertFalse(try session.document().livePlaying)
        let background = session.open("b.jpg")
        try session.execute(.flip, doc: background)
        XCTAssertEqual(session.detail?.filePath, photo.filePath)
        try session.execute(.rotateLeft, doc: id)
        session.markSaved(id)
        session.present(nil)
        session.present(photo)
        XCTAssertEqual(session.detail?.editOps, [.rotate(-90)])
        XCTAssertEqual(session.project(photo).editOps, [.rotate(-90)])
        XCTAssertEqual(try session.document().id, id)
        try session.execute(.undo)
        XCTAssertTrue(try session.document().dirty)
        XCTAssertTrue(session.detail?.editOps.isEmpty == true)
        try session.execute(.livePlay)
        session.present(nil)
        XCTAssertFalse(try session.document(id).livePlaying)
    }

    func testVideoControlsDoNotSeekOrWriteHistory() throws {
        var host = SessionHost()
        _ = host.session.open("movie.mp4", video: .init(duration: 10))
        _ = try host.call("command_run", ["id":"video.mute", "params":["enabled":true]])
        XCTAssertTrue(try XCTUnwrap(host.session.document().video).muted)
        _ = try host.call("command_run", ["id":"video.volume", "params":["level":0.25]])
        _ = try host.call("command_run", ["id":"gyro.enable", "params":["enabled":false]])
        XCTAssertThrowsError(try host.call("command_run", ["id":"video.volume", "params":["level":true]]))
        XCTAssertThrowsError(try host.session.execute(.volume, volume: 2))
        let doc = try host.session.document()
        let state = try XCTUnwrap(doc.video)
        XCTAssertEqual(state.volume, 0.25)
        XCTAssertFalse(state.muted)
        XCTAssertFalse(state.stabilization)
        XCTAssertEqual(state.revision, 0)
        XCTAssertFalse(doc.dirty)
        XCTAssertTrue(doc.undo.isEmpty)
    }

    @MainActor
    func testDesktopAutosaveAndLiveEditUseSameDocument() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sdr_photo.jpg")
        let file = folder.appendingPathComponent("a.jpg")
        try FileManager.default.copyItem(at: source, to: file)
        let owner = WindowSession()
        try owner.host.grantRead(folder.path)
        try owner.host.grantWrite(folder.path)
        let photo = PhotoItem(filePath: file.path, fileName: "a.jpg", dateTaken: Date())
        owner.host.session.present(photo)
        let id = try owner.host.session.document().id
        _ = try owner.invoke("doc_open", args: ["path": "a.jpg"])
        try owner.edit(.rotateRight, document: id, orientation: 1, bookmark: nil)
        _ = try owner.invoke("command_run", args: ["id": "image.flipH"])
        XCTAssertThrowsError(try owner.invoke("doc_save", args: [:]))
        for _ in 0..<100 where !owner.host.pendingWrites.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(owner.host.pendingWrites.isEmpty)
        XCTAssertNil(owner.saveError)
        XCTAssertTrue(try owner.host.session.document().dirty)
        XCTAssertEqual(owner.host.session.detail?.editOps, [.rotate(90), .flipH])
        XCTAssertEqual(XMPSidecarService.read(for: file, originalOrientation: 1)?.flipH, false)
        _ = try owner.invoke("doc_save", args: [:])
        XCTAssertEqual(XMPSidecarService.read(for: file, originalOrientation: 1)?.flipH, true)
        XCTAssertFalse(try owner.host.session.document().dirty)
        owner.host.session.present(nil)
        XCTAssertThrowsError(try owner.edit(.undo, document: id, orientation: 1, bookmark: nil))
    }
}

extension SpectrumSessionTests {
    func testGyroDraftFollowsDocumentAndCommitsOnce() throws {
        var host = SessionHost()
        let video = PhotoItem(filePath: "/a.mov", fileName: "a.mov", dateTaken: Date(), isVideo: true)
        host.session.present(video)
        let id = try host.session.document().id
        _ = try host.call("command_run", ["id":"gyro.draft", "params":["smooth":0.4]])
        _ = try host.call("command_run", ["id":"gyro.draft", "params":["horizon_lock_enabled":true]])
        XCTAssertFalse(try host.session.document().dirty)
        XCTAssertThrowsError(try host.call("command_run", ["id":"gyro.draft", "params":["smooth":4]]))
        host.session.present(PhotoItem(filePath: "/b.mov", fileName: "b.mov", dateTaken: Date(), isVideo: true))
        XCTAssertNil(try host.session.document().gyroDraft)
        host.session.present(video)
        XCTAssertEqual(try host.session.document().id, id)
        XCTAssertEqual(try host.session.document().gyroDraft?.smooth, 0.4)
        XCTAssertTrue(try XCTUnwrap(host.session.document().gyroDraft).horizonLockEnabled)
        _ = try host.call("command_run", ["id":"gyro.apply"])
        XCTAssertNil(try host.session.document().gyroDraft)
        XCTAssertEqual(try host.session.document().undo.count, 1)
        try host.session.execute(.undo)
        XCTAssertNil(try host.session.document().current.gyro)
    }
}

extension SpectrumSessionTests {
    func testLivePhotoPreviewUsesAuthorizedMovieOnlyWhilePlaying() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures")
        let mov = temp.appendingPathComponent("a.MOV")
        try fm.copyItem(at: source.appendingPathComponent("photo_01.jpg"), to: temp.appendingPathComponent("a.jpg"))
        try fm.copyItem(at: source.appendingPathComponent("video_01.mp4"), to: mov)
        var host = SessionHost(reads: [try AutomationRoot(temp.path)])
        _ = try host.call("doc_open", ["path":"a.jpg"])
        let photo = try host.call("render_preview", ["max_side":64])["data"] as? String
        _ = try host.call("command_run", ["id":"livePhoto.play"])
        let frame = try host.call("render_preview", ["max_side":64])["data"] as? String
        XCTAssertNotEqual(try XCTUnwrap(photo), try XCTUnwrap(frame))
        _ = try host.call("command_run", ["id":"livePhoto.stop"])
        XCTAssertEqual(try host.call("render_preview", ["max_side":64])["data"] as? String, photo)
        try fm.removeItem(at: mov)
        XCTAssertThrowsError(try host.call("command_run", ["id":"livePhoto.play"]))
        XCTAssertFalse(try host.session.document().livePlaying)
    }
}

#if !SPECTRUM_HEADLESS_TESTS
extension SessionPlayerViewTests {
    func testRemotePlayAndCropChangeHostedPhotoOverlay() async throws {
        try await verifyHostedOverlay(client: nil)
    }

    func testMCPChangesHostedPhotoOverlay() async throws {
        guard let client = ProcessInfo.processInfo.environment["SPECTRUM_SMOKE_CLIENT"] else {
            throw XCTSkip("Set SPECTRUM_SMOKE_CLIENT to the SESSION_SMOKE client")
        }
        try await verifyHostedOverlay(client: client)
    }

    private func verifyHostedOverlay(client: String?) async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures")
        let image = folder.appendingPathComponent("photo.jpg")
        let movie = folder.appendingPathComponent("photo.MOV")
        try fm.copyItem(at: fixtures.appendingPathComponent("photo_01.jpg"), to: image)
        try fm.copyItem(at: fixtures.appendingPathComponent("video_01.mp4"), to: movie)
        let photo = PhotoItem(filePath: image.path, fileName: "photo.jpg", dateTaken: Date(),
                              livePhotoMovPath: movie.path)
        let owner = WindowSession()
        try owner.host.grantRead(folder.path)
        owner.present(photo, bookmark: nil)
        let id = try owner.host.session.document().id
        let container = try ModelContainer(for: ScannedFolder.self, Photo.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let view = PhotoDetailView(windowSession: owner, photo: photo)
            .modelContainer(container).frame(width: 640, height: 400)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        func hasOverlay(_ view: NSView) -> Bool {
            if view is LivePhotoNSView { return true }
            return view.subviews.contains { hasOverlay($0) }
        }
        let discovery = folder.appendingPathComponent("connection")
        let control = DesktopControl(directory: discovery, read: folder.path)
        if client != nil {
            control.attach(owner)
            control.configure(true)
            XCTAssertTrue(control.enabled, control.status)
        }
        defer { control.detach(owner) }
        XCTAssertFalse(hasOverlay(host))
        XCTAssertEqual(try owner.invoke("ui_inspect", args: [:])["visible"] as? String, id)
        try await send("livePhoto.play", owner: owner, folder: folder, client: client)
        for _ in 0..<100 where !hasOverlay(host) {
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(hasOverlay(host))
        try await send("crop.begin", owner: owner, folder: folder, client: client)
        for _ in 0..<100 where hasOverlay(host) {
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertFalse(hasOverlay(host))
        XCTAssertNotNil(try owner.host.session.document().draft)
        XCTAssertFalse(fm.fileExists(atPath: image.appendingPathExtension("xmp").path))
    }
}
#endif

extension SpectrumSessionTests {
    @MainActor
    func testWindowNavigationAndImportIsolation() throws {
        let first = WindowSession()
        let second = WindowSession()
        XCTAssertFalse(first.files === second.files)
        let job = first.imports.beginImportTask(label: "Photos", total: 10)
        XCTAssertTrue(second.imports.importTasks.isEmpty)
        first.imports.finishImportTask(job)
        let photo = PhotoItem(filePath: "/album/one.jpg", fileName: "one.jpg", dateTaken: Date())
        first.host.session.browse(root: "/album", folder: "/album")
        first.host.session.flatPhotos = [photo]
        first.host.session.selection.replace([photo.filePath])
        first.present(photo, bookmark: nil)
        try first.host.session.execute(.flip)
        XCTAssertEqual(first.host.session.filmstrip.first?.editOps, [.flipH])
        first.host.session.browse(root: "/album", folder: "/album/sub")
        XCTAssertNil(first.host.session.detail)
        XCTAssertTrue(first.host.session.selection.paths.isEmpty)
        XCTAssertTrue(first.host.session.flatPhotos.isEmpty)
        XCTAssertTrue(try first.host.session.document().dirty)
        XCTAssertNil(second.host.session.sidebarRoot)
        XCTAssertEqual(try first.invoke("ui_inspect", args: [:])["selection"] as? [String], [])
    }
}

extension SpectrumSessionTests {
    func testExplicitPresentationAndGridMovementRespectVisibleWindow() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures")
        let root = try AutomationRoot(folder.path)
        var host = SessionHost(isWindow: true, reads: [root])
        XCTAssertThrowsError(try host.call("library_show", ["path":"photo_01.jpg"]))
        XCTAssertNil(host.session.active)
        host.session.mountedRoots = [folder.path]
        _ = try host.call("library_browse", ["folder":"."])
        _ = try host.call("library_select", ["paths":["photo_01.jpg"]])
        _ = try host.call("library_select", ["mode":"toggle", "paths":["photo_02.jpg"]])
        XCTAssertEqual(host.session.selection.paths.count, 2)
        _ = try host.call("library_show", [:])
        let visible = try host.session.document().id
        _ = try host.call("doc_open", ["path":"photo_03.jpg"])
        XCTAssertNotEqual(host.session.active, visible)
        XCTAssertEqual(try host.call("ui_inspect", [:])["visible"] as? String, visible)
        _ = try host.call("library_back", [:])
        XCTAssertNil(host.session.detail)
        XCTAssertEqual(host.session.selection.anchor, folder.appendingPathComponent("photo_02.jpg").path)
        _ = try host.call("library_navigate", ["action":"all"])
        XCTAssertGreaterThan(host.session.selection.paths.count, 2)
        _ = try host.call("library_navigate", ["action":"clear"])
        XCTAssertTrue(host.session.selection.paths.isEmpty)
        _ = try host.call("library_navigate", ["action":"next"])
        XCTAssertEqual(host.session.selection.paths.count, 1)
        _ = try host.call("ui_set", ["theme":"dark","diagnostics":false,"imports":true])
        XCTAssertThrowsError(try host.call("ui_set", ["theme":"light","readRoot":"/"]))
        XCTAssertEqual(host.session.theme, "dark")
        XCTAssertFalse(try XCTUnwrap(host.session.diagnostics))
        XCTAssertTrue(host.session.importPanelVisible)
    }

    func testFolderOperationsAndByteExactCopy() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sdr_photo.jpg")
        let root = try AutomationRoot(folder.path)
        var host = SessionHost(reads:[root], write:root)
        _ = try host.call("library_mkdir", ["path":"in"])
        _ = try host.call("library_mkdir", ["path":"export"])
        XCTAssertThrowsError(try host.call("library_mkdir", ["path":"../escape"]))
        XCTAssertThrowsError(try host.call("library_rename", ["path":"in", "name":"export"]))
        XCTAssertThrowsError(try host.call("library_rename", ["path":"in", "name":"../escape"]))
        _ = try host.call("library_rename", ["path":"in", "name":"src"])
        try fm.copyItem(at: fixture, to: folder.appendingPathComponent("src/photo.jpg"))
        _ = try host.call("doc_open", ["path":"src/photo.jpg"])
        XCTAssertThrowsError(try host.call("library_rename", ["path":"src", "name":"other"]))
        _ = try host.call("command_run", ["id":"image.flipH"])
        _ = try host.call("command_run", ["id":"file.copyOriginal","params":["path":"export/copy.jpg"]])
        XCTAssertEqual(try Data(contentsOf: fixture), try Data(contentsOf: folder.appendingPathComponent("export/copy.jpg")))
        XCTAssertTrue(try host.session.document().dirty)
        XCTAssertThrowsError(try host.call("doc_copy", ["path":"export/copy.jpg"]))
        XCTAssertThrowsError(try host.call("doc_copy", ["path":"export/copy.swift"]))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: folder)
        XCTAssertThrowsError(try host.call("library_mkdir", ["path":"link/escape"]))
        XCTAssertThrowsError(try host.call("library_rename", ["path":"link", "name":"escape"]))
        let request = try host.prepare("doc_copy", ["path":"export/cancel.jpg"])
        host.session.cancelJob(request.job.id)
        XCTAssertThrowsError(try request.run { _ in })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.appendingPathComponent("export").path), ["copy.jpg"])
        host.reads = []
        XCTAssertThrowsError(try host.call("library_rename", ["path":"export", "name":"elsewhere"]))
    }
}

extension SpectrumSessionTests {
    func testRecursiveSearchAndDesktopXMPMatchHeadless() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sub = dir.appendingPathComponent("album")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sdr_photo.jpg")
        let file = sub.appendingPathComponent("Target.jpg")
        try fm.copyItem(at: fixture, to: file)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("external"), withDestinationURL: fixture.deletingLastPathComponent())
        try XMPSidecarService.write(edit: .init(rotation: 90, flipH: true, crop: nil),
                                    originalOrientation: EXIFService.readEXIF(from:file).orientation ?? 1, for:file)
        let desktop = try XCTUnwrap(FolderReader.listLevel(folderPath:sub.path, bookmarkData:nil).first)
        var host = SessionHost(reads: [try AutomationRoot(dir.path)])
        let results = try host.call("library_search", ["query":"jpg"])["items"] as? [JSONObject]
        XCTAssertEqual(results?.count, 1)
        XCTAssertEqual(results?.first?["path"] as? String, file.path)
        XCTAssertThrowsError(try host.call("library_search", ["folder":"../", "query":"jpg"]))
        _ = try host.call("doc_open", ["path":file.path])
        XCTAssertEqual(try host.session.document().edits, desktop.editOps)
        XCTAssertEqual(desktop.compositeEdit.rotation, 90)
        XCTAssertTrue(desktop.compositeEdit.flipH)
    }
}

#if !SPECTRUM_HEADLESS_TESTS
extension SessionPlayerViewTests {
    func testWindowImportAndDesktopRequestPermissions() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SpectrumUITests/E2EFixtures")
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        let owner = WindowSession()
        owner.anchor = window.contentView
        defer { withExtendedLifetime(window) {} }
        try owner.host.grantRead(folder.path)
        owner.host.session.mountedRoots = [folder.path]
        _ = try owner.invoke("import_scan", args: ["folder":".", "limit":1])
        XCTAssertEqual(owner.imports.items.count, 1)
        _ = try owner.invoke("desktop_action", args: ["action":"closeImports"])
        XCTAssertTrue(owner.imports.items.isEmpty)
        _ = try owner.invoke("library_browse", args: ["folder":"."])
        _ = try owner.invoke("library_select", args: ["paths":["photo_01.jpg"]])
        XCTAssertThrowsError(try owner.invoke("desktop_action", args: ["action":"cut"]))
        XCTAssertThrowsError(try owner.invoke("desktop_action", args: ["action":"click"]))
        try owner.host.grantWrite(folder.path)
        let result = try owner.invoke("desktop_action", args: ["action":"trash"])
        XCTAssertEqual(result["awaitingUser"] as? Bool, true)
        XCTAssertEqual(owner.gridRequest?.action, "trash")
        owner.revoke()
        XCTAssertNil(owner.gridRequest)
    }
}
#endif

extension SpectrumSessionTests {
    func testLaunchServicesAndDirectExecutionDefaults() {
        let id = "com.spectrum.Spectrum"
        let job = "application." + id + ".123.456"
        XCTAssertTrue(AppLaunchArgs.isDesktopLaunch(parent: 1, service: job, bundleID: id))
        XCTAssertFalse(AppLaunchArgs.isDesktopLaunch(parent: 42, service: job, bundleID: id))
        XCTAssertFalse(AppLaunchArgs.isDesktopLaunch(parent: 1, service: nil, bundleID: id))
        XCTAssertFalse(AppLaunchArgs.isDesktopLaunch(parent: 1, service: "application.other.123", bundleID: id))
        for desktop in [true, false] {
            func parse(_ flags: String...) -> AppLaunchArgs {
                AppLaunchArgs(args: ["Spectrum"] + flags, desktopLaunch: desktop)
            }
            XCTAssertEqual(parse().headless, !desktop)
            XCTAssertTrue(parse().enableMCP)
            XCTAssertEqual(parse("--disable-mcp").headless, !desktop)
            XCTAssertFalse(parse("--disable-mcp").enableMCP)
            XCTAssertTrue(parse("--headless").headless)
            XCTAssertFalse(parse("--disable-headless").headless)
            XCTAssertTrue(parse("--disable-headless", "--headless").headless)
            XCTAssertFalse(parse("--headless", "--disable-headless").headless)
        }
    }

    @MainActor
    func testDesktopAutomationDefaultsAndRememberedAccess() throws {
        let fm = FileManager.default
        let suite = "Spectrum.AutomationTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let endpoint = tmp.appendingPathComponent("connection")
        let folder = tmp.appendingPathComponent("Agents")
        let custom = tmp.appendingPathComponent("Custom")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: tmp)
        }
        func control(_ flag: Bool = false) -> DesktopControl {
            DesktopControl(directory: endpoint, preferences: defaults, defaultFolder: folder, enableMCP: flag)
        }
        for mcp in [true, false] {
            for headless in [true, false] {
                var args = ["Spectrum"]
                if !mcp { args.append("--disable-mcp") }
                if !headless { args.append("--disable-headless") }
                let launch = AppLaunchArgs(args: args)
                XCTAssertEqual(launch.enableMCP, mcp)
                XCTAssertEqual(launch.headless, headless)
            }
        }
        XCTAssertTrue(AppLaunchArgs(args: ["Spectrum", "--add-folder", "--disable-mcp"]).enableMCP)
        XCTAssertFalse(AppLaunchArgs(args: ["Spectrum", "--disable-mcp", "--enable-mcp"]).enableMCP)
        defaults.set(true, forKey: "enabled") // Stale preferences must not silently opt in.
        let window = WindowSession()
        let ordinary = control()
        ordinary.attach(window)
        XCTAssertFalse(ordinary.enabled)
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        XCTAssertThrowsError(try SessionEndpoint.discover(in: endpoint))
        ordinary.detach(window)
        let first = control(true)
        first.attach(window)
        XCTAssertTrue(first.enabled, first.status)
        XCTAssertEqual(window.host.reads.first?.path, folder.standardizedFileURL.path)
        XCTAssertTrue(window.host.reads.first === window.host.write)
        let token = try SessionEndpoint.discover(in: endpoint).tokenPath
        let initialKey = try Data(contentsOf: URL(fileURLWithPath: token))
        let other = WindowSession()
        first.attach(other)
        XCTAssertTrue(other.host.reads.isEmpty)
        first.detach(other)
        XCTAssertTrue(first.enabled)
        first.detach(window)
        XCTAssertFalse(fm.fileExists(atPath: token))
        XCTAssertTrue(first.controlRequested)

        let next = control(true)
        next.attach(other)
        XCTAssertTrue(next.enabled, next.status)
        XCTAssertNotEqual(try Data(contentsOf: URL(fileURLWithPath: token)), initialKey)
        try fm.createDirectory(at: custom, withIntermediateDirectories: true)
        next.setFolder(custom.path, read: true)
        next.setFolder("", read: false)
        XCTAssertNil(other.host.write)
        next.configure(false)
        next.detach(other)

        let disabled = control()
        disabled.attach(window)
        XCTAssertFalse(disabled.enabled)
        XCTAssertFalse(fm.fileExists(atPath: token))
        XCTAssertEqual(disabled.readFolder, custom.path)
        XCTAssertTrue(disabled.writeFolder.isEmpty)
        disabled.configure(true)
        XCTAssertEqual(window.host.reads.first?.path, custom.standardizedFileURL.path)
        XCTAssertNil(window.host.write)
        disabled.detach(window)
        try fm.removeItem(at: custom)

        XCTAssertFalse(control().controlRequested)
        let missing = control(true)
        missing.attach(window)
        XCTAssertFalse(missing.enabled)
        XCTAssertTrue(window.host.reads.isEmpty)
        XCTAssertNil(window.host.write)
        missing.setFolder("", read: true)
        missing.detach(window)
        let cleared = control(true)
        cleared.attach(window)
        XCTAssertFalse(cleared.enabled)
        XCTAssertFalse(fm.fileExists(atPath: token))
        cleared.detach(window)
    }
}
