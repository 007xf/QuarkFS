import Darwin

/// Call only for the owned WebDAV engine, after its first authenticated listing:
/// a starting engine can be killed by SIGHUP. Never send it to a mount engine.
/// "Sent" does not mean "refreshed": while a file is open and has been read,
/// its directory and all ancestors (including root) keep their cached listings.
/// That signal is not remembered; a caller must signal again after close and
/// this sender cannot detect which listings were retained.
public enum SaveShareDirectoryRefresh {
    public static func send(to record: EngineProcessRecord) -> Bool {
        guard record.pid > 1, record.isAlive else { return false }
        return kill(record.pid, SIGHUP) == 0
    }
}
