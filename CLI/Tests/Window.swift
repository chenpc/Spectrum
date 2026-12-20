import Foundation

/// Real desktop session and socket lifecycle, isolated from user settings and discovery.
@main struct WindowFixture {
    @MainActor static func main() {
        let window = WindowSession()
        window.host.session.mountedRoots = [CommandLine.arguments[1]]
        let control = DesktopControl(read: CommandLine.arguments[1], write: CommandLine.arguments[2])
        control.attach(window)
        control.configure(true)
        guard control.enabled else { fatalError(control.status) }
        FileHandle.standardOutput.write(Data("ready\n".utf8))
        withExtendedLifetime((control,window)) {
            DispatchQueue.global().async {
                _ = readLine()
                DispatchQueue.main.async {
                    control.detach(window)
                    exit(0)
                }
            }
            RunLoop.main.run()
        }
    }
}
