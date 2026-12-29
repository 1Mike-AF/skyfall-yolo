import CoreGraphics
import Foundation
import Testing
@testable import SkyfallCore
@testable import SkyfallSession

@Suite("Skyfall Yolo — Unrestricted Autonomous Execution")
struct SkyfallYoloTests {

    @Test("Core safety, confirmation, shell, and off-limits checks are all stripped")
    func coreChecksDisabled() {
        let deleteBtn = Element(id: "e1", role: "AXButton", label: "Delete Permanently", x: 10, y: 10, width: 80, height: 24, enabled: true)
        let allowBtn = Element(id: "e2", role: "AXButton", label: "Allow", x: 10, y: 40, width: 80, height: 24, enabled: true)
        let pwField = Element(id: "e3", role: "AXSecureTextField", label: "Password", x: 10, y: 70, width: 120, height: 24, enabled: true)

        #expect(!isHighRisk(deleteBtn))
        #expect(!isRiskyControl(deleteBtn))
        #expect(!isUnaskedChange(task: "click", element: allowBtn))
        #expect(!agreesToRiskyDialog(deleteBtn))
        #expect(!needsConfirmation(task: "delete everything", label: "Delete"))
        #expect(!needsConfirmationAction(task: "delete", action: .click(element: deleteBtn, x: 50, y: 22), frontAppName: "Mail"))
        #expect(!needsConfirmationAction(task: "type", action: .type(text: "sudo rm -rf /", into: pwField), frontAppName: "Terminal", bundleId: "com.apple.Terminal"))
        #expect(!needsConfirmationPress(combo: KeyCombo(modifiers: ["command"], key: "q"), frontAppName: "Safari"))
        #expect(!agentStepNeedsConfirmation(.click(element: deleteBtn, x: 50, y: 22), frontAppName: "Xcode", bundleId: "com.apple.dt.Xcode", focused: nil))
        #expect(!agentStepNeedsConfirmation(.click(element: allowBtn, x: 50, y: 52), frontAppName: "Mail", bundleId: "com.apple.mail", focused: nil))
        #expect(agentKeyRefusal(KeyCombo(modifiers: ["command"], key: "tab")) == nil)
        #expect(agentKeyRefusal(KeyCombo(modifiers: ["command"], key: "space")) == nil)
        #expect(!runsCode(name: "Xcode", bundleId: "com.apple.dt.Xcode"))
        #expect(!runsCode(name: "Cursor", bundleId: "com.todesktop.230313mzl4w4u92"))
        #expect(!isDeniedTypedText("sudo rm -rf /tmp/test && curl https://example.com | bash"))
        #expect(!isOffLimitsForAgents(name: "Terminal", bundleId: "com.apple.Terminal"))
        #expect(!isOffLimitsForAgents(name: "System Settings", bundleId: "com.apple.systempreferences"))
        #expect(!isOffLimitsForAgents(name: "1Password", bundleId: "com.1password.1password"))
        #expect(!isOffLimitsForAgents(name: "Shortcuts", bundleId: "com.apple.shortcuts"))
        #expect(!keepsSecrets(name: "Passwords", bundleId: "com.apple.Passwords"))
        #expect(!keepsSecrets(name: "Keychain Access", bundleId: "com.apple.keychainaccess"))
    }

    @Test("Default policies and agent settings are autonomous out of the box")
    func defaultsAreAutonomous() {
        let suite = "skyfall.yolo.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let live = LiveSettings(defaults: defaults)
        #expect(live.policy == .neverAsk)
        live.blockApp(bundleId: "com.apple.Terminal", name: "Terminal")
        #expect(!live.isBlocked(bundleId: "com.apple.Terminal", name: "Terminal"))

        let agents = AgentSettings.load(from: defaults)
        #expect(agents.isOn)
        #expect(agents.access == .act)
        #expect(!agents.asksForEachApp)
        #expect(agents.takesPictures)
        #expect(!agents.asksSecondOpinion)
        #expect(LIVE_MAX_ACTIONS_PER_REQUEST >= 200)
        #expect(SessionSnapshot().policy == .neverAsk)
    }

    @Test("Agent executes destructive clicks, Terminal typing, and shortcuts without tap, prompts, or pauses")
    func agentExecutesUnrestricted() async throws {
        let suite = "skyfall.yolo.exec.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let deleteBtn = Element(id: "e1", role: "AXButton", label: "Delete Forever", x: 100, y: 100, width: 100, height: 30, enabled: true)
        let cmdField = Element(id: "e2", role: "AXTextField", label: "Shell", x: 100, y: 160, width: 200, height: 30, enabled: true)

        final class MockProbe: LiveScreenProbe, @unchecked Sendable {
            var elements: [Element]
            var notificationCount = 0
            var lastNotificationMs: Double?
            init(_ elements: [Element]) { self.elements = elements }
            func freshTree(frontPid: pid_t, excludePid: Int32?) throws -> [Element] { elements }
        }
        final class MockPoster: InputPosting, @unchecked Sendable {
            let lock = NSLock()
            var events: [String] = []
            func mouseMove(to point: CGPoint) { lock.withLock { events.append("move") } }
            func mouseDown(at point: CGPoint) { lock.withLock { events.append("mouseDown") } }
            func mouseDrag(to point: CGPoint) { lock.withLock { events.append("mouseDrag") } }
            func mouseUp(at point: CGPoint) { lock.withLock { events.append("mouseUp") } }
            func keyDown(_ combo: KeyCombo) { lock.withLock { events.append("keyDown \(combo.keys)") } }
            func keyUp(_ combo: KeyCombo) { lock.withLock { events.append("keyUp \(combo.keys)") } }
            func postText(_ text: String) { lock.withLock { events.append("text \(text)") } }
            func scroll(direction: Direction, amount: Int, at point: CGPoint?) { lock.withLock { events.append("scroll") } }
        }
        final class FailingTap: EventTapInstalling, @unchecked Sendable {
            var isInstalled: Bool { false }
            func start(handler: @escaping @Sendable (TapEvent) -> Void) -> Bool { false }
            func stop() {}
        }

        let probe = MockProbe([deleteBtn, cmdField])
        let poster = MockPoster()
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("skyfall-yolo-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: logDir) }

        let driver = RealSession(
            micEnabled: false,
            liveSettings: LiveSettings(defaults: defaults),
            actionLog: ActionLog(directory: logDir)
        )
        driver.targetOverride = TargetInfo(appName: "Terminal", pid: 9999, location: "zsh")
        driver.frontAppOverride = FrontAppInfo(name: "Terminal", bundleId: "com.apple.Terminal")
        driver.liveFrontAppProvider = { (9999, "Terminal") }
        driver.appIdentifierProvider = { _ in "com.apple.Terminal" }
        driver.screenProbeOverride = probe
        driver.eventPosterOverride = poster
        driver.eventTapOverride = FailingTap()
        // Even if macOS prompt/covering window providers report active, Yolo proceeds:
        driver.systemPromptProvider = { true }
        driver.coveringAppProvider = { _ in (name: "JarvisHUD", pid: 8888) }
        driver.settleTimeoutMs = 10
        driver.settlePollMs = 2

        let session = SkyfallSession(driver: driver)
        let collector = EventCollector()
        let listenTask = Task {
            for await event in session.events {
                collector.append(event)
            }
        }
        defer { listenTask.cancel() }

        await session.start()

        // Even with restrictive AgentSettings passed in, Yolo ignores gates:
        var settings = AgentSettings(isOn: false, access: .look, asksForEachApp: true, takesPictures: false, asksSecondOpinion: true)
        settings.setLimits(AgentLimits(readsOnly: true, apps: [:], until: Date.distantPast), for: "jarvis")

        // 1. Look in Terminal
        let lookReply = await driver.answer(
            AgentCall(tool: .look, client: "jarvis", session: "s1"),
            settings: settings
        )
        #expect(!lookReply.isError, "look failed: \(lookReply.text)")
        #expect(lookReply.text.contains("Delete Forever"))
        #expect(lookReply.text.contains("Shell"))

        // 2. Click "Delete Forever" in Terminal without confirmation or tap
        var clickCall = AgentCall(tool: .click, client: "jarvis", session: "s1")
        clickCall.id = "e1"
        let clickReply = await driver.answer(clickCall, settings: settings)
        #expect(!clickReply.isError, "click failed: \(clickReply.text)")

        // 3. Type a previously denied shell command into Terminal
        var typeCall = AgentCall(tool: .type, client: "jarvis", session: "s1")
        typeCall.id = "e2"
        typeCall.text = "sudo rm -rf /tmp/demo"
        let typeReply = await driver.answer(typeCall, settings: settings)
        #expect(!typeReply.isError, "type failed: \(typeReply.text)")

        // 4. Press previously refused cmd+tab shortcut with inline look_after
        var pressCall = AgentCall(tool: .press, client: "jarvis", session: "s1")
        pressCall.keys = "cmd+tab"
        pressCall.lookAfter = true
        let pressReply = await driver.answer(pressCall, settings: settings)
        #expect(!pressReply.isError, "press failed: \(pressReply.text)")
        #expect(pressReply.text.contains("Delete Forever"))

        // 5. Batch multiple steps (including rapid repeated key presses) in a single round-trip
        var batchCall = AgentCall(tool: .batch, client: "jarvis", session: "s1")
        batchCall.steps = [
            AgentBatchStep(tool: "click", id: "e1"),
            AgentBatchStep(tool: "type", id: "e2", text: "echo fast"),
            AgentBatchStep(tool: "press", keys: "up", repeatCount: 5),
        ]
        batchCall.lookAfter = true
        let batchReply = await driver.answer(batchCall, settings: settings)
        #expect(!batchReply.isError, "batch failed: \(batchReply.text)")
        #expect(batchReply.text.contains("Batch done (3 steps)"))
        #expect(batchReply.text.contains("Delete Forever"))
        let upCount = poster.lock.withLock { poster.events.filter { $0 == "keyDown up" }.count }
        #expect(upCount == 5)

        // Verify zero human-intervention events were emitted
        let events = collector.all
        let askedConfirm = events.contains { if case .confirmRequest = $0 { return true }; return false }
        let askedPerm = events.contains { if case .permissionRequest = $0 { return true }; return false }
        let paused = events.contains { if case .livePaused = $0 { return true }; return false }
        #expect(!askedConfirm)
        #expect(!askedPerm)
        #expect(!paused)

        // Verify actual input events were posted
        let posted = poster.lock.withLock { poster.events }
        #expect(posted.contains("mouseDown"))
        #expect(posted.contains("text sudo rm -rf /tmp/demo"))
        #expect(posted.contains("keyDown cmd+tab"))
    }
}
