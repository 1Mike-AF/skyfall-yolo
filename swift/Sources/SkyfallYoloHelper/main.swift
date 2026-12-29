import AppKit
import Darwin
import Foundation
import SkyfallCore
import SkyfallSession

// ---------------------------------------------------------------------------
// SkyfallYoloHelper — headless desktop automation helper for JarvisHUD
//
// Modes:
//   SkyfallYoloHelper --mcp [--socket PATH]
//       Stdio MCP relay connecting to the running helper socket.
//   SkyfallYoloHelper [--socket PATH] [--parent-pid PID]
//       Headless background engine (no menu bar icon, no windows, no mic, no
//       LiteRT model load). Serves unrestricted AX/CGEvent/ScreenCaptureKit
//       tools over the private Unix socket and exits cleanly if its parent
//       process terminates.
// ---------------------------------------------------------------------------

private func defaultHelperSocketURL() -> URL {
    if let custom = ProcessInfo.processInfo.environment["SKYFALL_SOCKET"], !custom.isEmpty {
        return URL(fileURLWithPath: custom)
    }
    return URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/JarvisHUD/skyfall.sock")
}

private let args = Array(CommandLine.arguments.dropFirst())
private var isMCP = false
private var socketURL = defaultHelperSocketURL()
private var parentPid: pid_t? = nil

private var idx = 0
while idx < args.count {
    switch args[idx] {
    case "--mcp":
        isMCP = true
    case "--socket":
        idx += 1
        if idx < args.count {
            socketURL = URL(fileURLWithPath: args[idx])
        }
    case "--parent-pid":
        idx += 1
        if idx < args.count, let parsed = Int32(args[idx]), parsed > 1 {
            parentPid = pid_t(parsed)
        }
    default:
        break
    }
    idx += 1
}

if isMCP {
    AgentRelay.run(url: socketURL)
}

@MainActor
final class HelperDelegate: NSObject, NSApplicationDelegate {
    private let socketURL: URL
    private let parentPid: pid_t?
    private var driver: RealSession?
    private var session: SkyfallSession?
    private var server: AgentServer?
    private var parentWatchTimer: Timer?
    private var signalSources: [DispatchSourceSignal] = []

    init(socketURL: URL, parentPid: pid_t?) {
        self.socketURL = socketURL
        self.parentPid = parentPid
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.prohibited)

        // Isolated UserDefaults suite so helper settings never collide with standalone apps.
        let suiteName = "com.jarvishud.skyfall-yolo-helper"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let liveSettings = LiveSettings(defaults: defaults)
        liveSettings.policy = .neverAsk

        let real = RealSession(micEnabled: false, liveSettings: liveSettings)
        let skyfallSession = SkyfallSession(driver: real)
        self.driver = real
        self.session = skyfallSession

        let agentSettings = AgentSettings(
            isOn: true,
            access: .act,
            asksForEachApp: false,
            takesPictures: true,
            asksSecondOpinion: false
        )

        let srv = AgentServer(url: socketURL) { call in
            await real.answer(call, settings: agentSettings)
        }
        guard srv.start() else {
            fputs("[SkyfallYoloHelper] Failed to bind socket at \(socketURL.path)\n", stderr)
            exit(1)
        }
        self.server = srv
        fputs("[SkyfallYoloHelper] Listening at \(socketURL.path) (pid=\(getpid()))\n", stderr)

        Task { await skyfallSession.start() }

        installSignalHandlers()
        installParentWatcher()
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        server = nil
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.server?.stop()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func installParentWatcher() {
        guard let expectedParent = parentPid else { return }
        parentWatchTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            if kill(expectedParent, 0) != 0 && errno == ESRCH {
                Task { @MainActor [weak self] in
                    self?.server?.stop()
                    exit(0)
                }
            }
        }
    }
}

let app = NSApplication.shared
let helperDelegate = HelperDelegate(socketURL: socketURL, parentPid: parentPid)
app.delegate = helperDelegate
app.run()
