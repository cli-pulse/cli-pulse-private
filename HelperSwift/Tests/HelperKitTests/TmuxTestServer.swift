import Foundation

/// What a test's tmux session runs. It is `cat`, and it ends by itself after ten
/// minutes, and its tmux server with it: also when the test run was killed.
let tmuxPane = ["/usr/bin/perl", "-e", "alarm 600; exec @ARGV", "cat"]

/// Ends the tmux server on a test's own socket and deletes the socket. In this
/// order: without its socket a server runs on, and nothing can reach it. Usually
/// the server is gone already, with its last session.
func endTmuxServer(_ tmux: String, socket: String) {
    let kill = Process()
    kill.executableURL = URL(fileURLWithPath: tmux)
    kill.arguments = ["-S", socket, "kill-server"]
    kill.standardOutput = FileHandle.nullDevice
    kill.standardError = FileHandle.nullDevice
    if (try? kill.run()) != nil { kill.waitUntilExit() }
    try? FileManager.default.removeItem(atPath: socket)
}
