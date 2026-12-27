import OSLog

// COURA's own log lines (Android Log.d/Log.w with a [TAG]), read back by Help → Debug log through
// OSLogStore. Ids and keys never go in on purpose; the debug log masks them anyway.
private let couraLogger = Logger(subsystem: "org.courachat.coura", category: "coura")

func clog(_ tag: String, _ message: String) {
    couraLogger.notice("[\(tag, privacy: .public)] \(message, privacy: .public)")
}
