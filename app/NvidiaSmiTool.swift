// The nvidia-smi compatible command ships inside the app bundle
// (Contents/Resources/nvidia-smi), so there is no second download: the menu can
// copy it to /usr/local/bin, and `SMCNvidiaGPUStatus --nvidia-smi …` runs it in place.
import Foundation

enum NvidiaSmiTool {
    static var bundledPath: String? {
        Bundle.main.path(forResource: "nvidia-smi", ofType: nil)
    }

    static let installedPath = "/usr/local/bin/nvidia-smi"

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: installedPath)
    }

    /// Runs the bundled script with the given arguments and returns its exit status.
    static func run(_ arguments: [String]) -> Int32 {
        guard let tool = bundledPath else {
            FileHandle.standardError.write(Data("nvidia-smi: script missing from the app bundle\n".utf8))
            return 127
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
        do {
            try process.run()
        } catch {
            FileHandle.standardError.write(Data("nvidia-smi: \(error.localizedDescription)\n".utf8))
            return 127
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    static func install() -> Bool {
        guard let tool = bundledPath else { return false }
        return runAsAdministrator("install -m 755 '\(tool)' '\(installedPath)'")
    }

    static func uninstall() -> Bool {
        runAsAdministrator("rm -f '\(installedPath)'")
    }

    private static func runAsAdministrator(_ command: String) -> Bool {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        guard let script = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges") else {
            return false
        }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        return error == nil
    }
}
