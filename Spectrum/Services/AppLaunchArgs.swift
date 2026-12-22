import Foundation

/// Parsed command-line launch arguments for automated testing / headless debugging.
///
/// Usage:
///   ./Spectrum.app/Contents/MacOS/Spectrum \
///       --disable-headless --userdir /tmp/spectrum-test-XXXX \
///       --add-folder /Volumes/home/Photos/2014
///
/// `--userdir` 指向一個由 `mktemp -d` 建立的乾淨目錄，
/// app 把所有 library、thumbnails、UserDefaults 都放到這裡，
/// 確保每次測試都是完全隔離的新環境。
final class AppLaunchArgs: Sendable {
    // LaunchServices starts Finder, Dock and open launches as launchd app jobs.
    // A shell or pipe may have no TTY, so stdin is not a launch-mode signal.
    static let shared = AppLaunchArgs(desktopLaunch: isDesktopLaunch(
        parent: getppid(), service: ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"],
        bundleID: Bundle.main.bundleIdentifier
    ))

    static func isDesktopLaunch(parent: pid_t, service: String?, bundleID: String?) -> Bool {
        guard parent == 1, let service, let bundleID, !bundleID.isEmpty else { return false }
        let name = "application." + bundleID
        return service == name || service.hasPrefix(name + ".")
    }

    /// 測試隔離目錄：由外部（測試或 shell）用 mktemp 建立，app 直接使用不清除。
    /// 設定後 SpectrumLibrary 和 UserDefaults 都會重導向到此目錄下。
    let userDir: URL?

    /// Folder to add automatically after the app finishes initialising.
    let addFolder: URL?

    /// Import source folder to open in the import panel automatically
    /// (e2e 測試用，繞過 NSOpenPanel)。
    let importSource: URL?

    /// 每複製一個檔案的人工延遲（毫秒）— e2e 測試用，讓進度條可觀測。
    let importThrottleMs: Int?

    /// When true, `Log.info/debug` also writes to stdout for easy shell capture.
    let logToStdout: Bool

    /// The two switches are independent and apply only to this process.
    let enableMCP: Bool
    let headless: Bool

    init(args: [String] = CommandLine.arguments, desktopLaunch: Bool = false) {
        var userDir: URL? = nil
        var folder: URL? = nil
        var importSource: URL? = nil
        var importThrottleMs: Int? = nil
        var stdout = false
        var mcp = true
        var headless = !desktopLaunch

        var i = 1
        while i < args.count {
            let arg = args[i]
            // 支援 --userdir PATH 和 --userdir=PATH 兩種格式
            if arg.hasPrefix("--userdir=") {
                let path = String(arg.dropFirst("--userdir=".count))
                userDir = URL(fileURLWithPath: (path as NSString).expandingTildeInPath,
                              isDirectory: true)
            } else if arg == "--userdir" {
                i += 1
                if i < args.count {
                    userDir = URL(fileURLWithPath: (args[i] as NSString).expandingTildeInPath,
                                  isDirectory: true)
                }
            } else if arg == "--add-folder" {
                i += 1
                if i < args.count {
                    folder = URL(fileURLWithPath: (args[i] as NSString).expandingTildeInPath,
                                 isDirectory: true)
                }
            } else if arg == "--import-source" {
                i += 1
                if i < args.count {
                    importSource = URL(fileURLWithPath: (args[i] as NSString).expandingTildeInPath,
                                       isDirectory: true)
                }
            } else if arg == "--import-throttle-ms" {
                i += 1
                if i < args.count { importThrottleMs = Int(args[i]) }
            } else if arg == "--disable-mcp" {
                mcp = false
            } else if arg == "--headless" {
                headless = true
            } else if arg == "--disable-headless" {
                headless = false
            } else if arg == "--log-stdout" {
                stdout = true
            }
            i += 1
        }

        self.userDir = userDir
        self.addFolder = folder
        self.importSource = importSource
        self.importThrottleMs = importThrottleMs
        self.logToStdout = stdout
        self.enableMCP = mcp
        self.headless = headless
    }
}
