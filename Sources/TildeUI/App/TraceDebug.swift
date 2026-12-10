import AppKit

/// Temporary: traces activation calls to a file.
@MainActor func traceFront(_ what: String) {
    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"
    let key = NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "none"
    let line = "\(Date().timeIntervalSince1970) \(what) | front \(front), key \(key)\n"
    let url = URL(fileURLWithPath: "/tmp/tilde-front.log")
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
}
