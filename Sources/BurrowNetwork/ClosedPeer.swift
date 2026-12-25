#if canImport(Glibc)
import Glibc
#endif

enum ClosedPeer {
    static func isAnError() { _ = guarded }

    private static let guarded: Void = {
        #if canImport(Glibc)
        var current = sigaction()
        guard sigaction(SIGPIPE, nil, &current) == 0, current.__sigaction_handler.sa_handler == nil else { return }
        var ignoring = sigaction()
        ignoring.__sigaction_handler.sa_handler = { _ in }
        ignoring.sa_flags = SA_RESTART
        sigaction(SIGPIPE, &ignoring, nil)
        #endif
    }()
}
