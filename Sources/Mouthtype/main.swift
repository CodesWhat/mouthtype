import AppKit
import MouthtypeMac

if CommandLine.arguments.dropFirst().first == "mcp" {
    exit(await MCPServer.run())
}

if CommandLine.arguments.dropFirst().first == "transcribe" {
    exit(await FileTranscriptionCommand.run(Array(CommandLine.arguments.dropFirst(2))))
}

if CommandLine.arguments.dropFirst().first == "serve" {
    exit(await LocalAPICommand.run(Array(CommandLine.arguments.dropFirst(2))))
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
