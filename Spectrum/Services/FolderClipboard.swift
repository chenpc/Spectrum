import Foundation
import AppKit

struct ClipboardFolder: Sendable {
    let sourcePath: String
    let bookmarkData: Data
    var isCut: Bool
    var name: String { URL(fileURLWithPath: sourcePath).lastPathComponent }
}

struct ClipboardFiles: Sendable {
    let paths: [String]
    let bookmarkData: Data
    var isCut: Bool
    var count: Int { paths.count }
}

@Observable @MainActor
final class FolderClipboard {
    private let publish: @MainActor ([String]) -> Void

    init(publish: @escaping @MainActor ([String]) -> Void = FolderClipboard.writeToSystemPasteboard) {
        self.publish = publish
    }

    private(set) var content: ClipboardFolder?
    private(set) var files: ClipboardFiles?
    var hasContent: Bool { content != nil || files != nil }

    func copy(path: String, bookmarkData: Data) {
        content = ClipboardFolder(sourcePath: path, bookmarkData: bookmarkData, isCut: false)
        files = nil
        publish([path])
    }

    func cut(path: String, bookmarkData: Data) {
        content = ClipboardFolder(sourcePath: path, bookmarkData: bookmarkData, isCut: true)
        files = nil
        publish([path])
    }

    func copyFiles(paths: [String], bookmarkData: Data) {
        files = ClipboardFiles(paths: paths, bookmarkData: bookmarkData, isCut: false)
        content = nil
        publish(paths)
    }

    func cutFiles(paths: [String], bookmarkData: Data) {
        files = ClipboardFiles(paths: paths, bookmarkData: bookmarkData, isCut: true)
        content = nil
        publish(paths)
    }

    func clear() {
        content = nil
        files = nil
    }

    private static func writeToSystemPasteboard(_ paths: [String]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
    }
}
