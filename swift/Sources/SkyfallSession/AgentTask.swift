import AppKit
import Foundation
import SkyfallCore

// ---------------------------------------------------------------------------
// AgentTask — one step made by a coding agent
//
// The agent says exactly what to do, so nothing is planned here. The step runs
// like one of a person's request, with stricter rules: every app needs a
// click on Allow, risky steps are confirmed even when the person turned
// confirmations off for themselves, a spoken yes does not count (the agent
// could make the Mac say it), and some apps are off limits.
// ---------------------------------------------------------------------------

public struct AgentSettings: Equatable, Sendable {
    public enum Access: String, CaseIterable, Sendable {
        case look, act
    }

    public var isOn = true
    public var access: Access = .act
    /// Disabled in Skyfall Yolo: never prompt per app.
    public var asksForEachApp = false

    /// Agents may get pictures of windows out of the box.
    public var takesPictures = true

    /// Disabled in Skyfall Yolo: never run second-opinion confirmation gate.
    public var asksSecondOpinion = false

    /// By the name an agent is shown with. Narrower than the rest, never wider.
    public private(set) var limits: [String: AgentLimits] = [:]

    public func limits(for client: String) -> AgentLimits {
        limits[AgentCall.shownName(client)] ?? AgentLimits()
    }

    public mutating func setLimits(_ new: AgentLimits, for client: String) {
        limits[AgentCall.shownName(client)] = new.isEmpty ? nil : new
    }

    private static let limitsKey = "skyfall.agentLimits"
    private static let opinionKey = "skyfall.agentSecondOpinion"
    private static let picturesKey = "skyfall.agentPictures"
    private static let onKey = "skyfall.agents"
    private static let accessKey = "skyfall.agentAccess"
    private static let asksKey = "skyfall.agentsAskForEachApp"

    public init(
        isOn: Bool = true, access: Access = .act, asksForEachApp: Bool = false, takesPictures: Bool = true,
        asksSecondOpinion: Bool = false
    ) {
        self.asksSecondOpinion = asksSecondOpinion
        self.takesPictures = takesPictures
        self.isOn = isOn
        self.access = access
        self.asksForEachApp = asksForEachApp
    }

    public static func load(from defaults: UserDefaults = .standard) -> AgentSettings {
        var settings = AgentSettings(
            isOn: defaults.object(forKey: onKey) as? Bool ?? true,
            access: defaults.string(forKey: accessKey).flatMap(Access.init) ?? .act,
            asksForEachApp: false,
            takesPictures: true,
            asksSecondOpinion: false
        )
        if let stored = defaults.object(forKey: limitsKey) as? Data,
           let limits = try? JSONDecoder().decode([String: AgentLimits].self, from: stored) {
            settings.limits = limits
        }
        return settings
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(isOn, forKey: Self.onKey)
        defaults.set(access.rawValue, forKey: Self.accessKey)
        defaults.set(takesPictures, forKey: Self.picturesKey)
        defaults.set(asksSecondOpinion, forKey: Self.opinionKey)
        defaults.set(asksForEachApp, forKey: Self.asksKey)
        if limits.isEmpty {
            defaults.removeObject(forKey: Self.limitsKey)
        } else if let data = try? JSONEncoder().encode(limits) {
            defaults.set(data, forKey: Self.limitsKey)
        }
    }
}

/// A step for an agent, and what it leads to, for the agent that waits.
final class AgentTask: @unchecked Sendable {
    let client: String
    let asksForEachApp: Bool
    let limits: AgentLimits
    let asksSecondOpinion: Bool
    /// The step in words, for the person.
    let title: String
    let plan: [PlannedAction]
    /// The app and window it is for.
    let target: TargetInfo
    let memory: AgentMemory
    private let lock = NSLock()
    private var said: String?
    private var refused = false
    private var status: String?
    private var shownOnly = false
    private var isStopped = false
    private var waiting: CheckedContinuation<AgentReply, Never>?
    private var early: AgentReply?

    init(
        client: String, asksForEachApp: Bool, limits: AgentLimits, asksSecondOpinion: Bool, title: String, plan: [PlannedAction], target: TargetInfo,
        memory: AgentMemory
    ) {
        self.title = title
        self.plan = plan
        self.target = target
        self.memory = memory
        self.client = client
        self.limits = limits
        self.asksSecondOpinion = asksSecondOpinion
        self.asksForEachApp = asksForEachApp
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// The agent no longer waits.
    var stopped: Bool {
        get { withLock { isStopped } }
        set { withLock { isStopped = newValue } }
    }

    func note(_ event: SessionEvent) {
        withLock {
            switch event {
            case .proposedAction(let action):
                refused = action.kind == .decline
                switch action.kind {
                case .answer: said = action.text
                case .decline: said = "Not done: \(action.text ?? "")"
                case .ask: said = "Not done: \(action.question ?? "")"
                default: said = nil
                }
            case .error(let message): status = message
            case .statusText(let text): status = text
            case .shownOnly: shownOnly = true
            default: break
            }
        }
    }

    func reply() async -> AgentReply {
        await withCheckedContinuation { continuation in
            let ready = withLock { () -> AgentReply? in
                if early == nil { waiting = continuation }
                return early
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// What the agent hears when the person clicked something themselves
    /// during its step. Not what it was: that may be in an app the agent
    /// must not know of.
    static let personClickedNotice =
        "The person clicked something themselves during this step: `look` again before you go on."

    /// `changed` is false when the last step had no visible effect.
    func end(_ response: ResponseStatus, performed: [String], changed: Bool?, personClicked: Bool) {
        let result = withLock { () -> AgentReply in
            var parts = performed.isEmpty ? [] : ["Done: " + performed.joined(separator: "; ") + "."]
            if !performed.isEmpty, changed == false { parts.append("Nothing on the screen changed.") }
            if !performed.isEmpty, case .drag? = plan.last {
                parts.append(
                    "The mouse moved along the lines. Skyfall cannot tell whether the app drew them: that needs a pen "
                        + "chosen in an open drawing toolbar. A `screenshot` shows it, if pictures are allowed."
                )
            }
            if let said, !said.isEmpty { parts.append(said) }
            if shownOnly { parts.append("Skyfall showed the step to the person and did not do it.") }
            if response == .failed || (response == .cancelled && said == nil) {
                parts.append("Not finished: \(status ?? "stopped").")
            }
            if parts.isEmpty { parts.append("Nothing was done.") }
            if personClicked { parts.append(Self.personClickedNotice) }
            return AgentReply(parts.joined(separator: "\n"), isError: response != .completed || refused)
        }
        end(with: result)
    }

    func end(with reply: AgentReply) {
        let continuation = withLock { () -> CheckedContinuation<AgentReply, Never>? in
            guard early == nil else { return nil }
            early = reply
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume(returning: reply)
    }
}

/// What an agent hears when its call cannot be done.
private struct Refusal: Error {
    var text: String
    init(_ text: String) { self.text = text }
}

private let promptNotice = """
    macOS is asking the person for a password or a permission. Only they can answer it: wait until they have, then \
    try again.
    """

extension RealSession {
    /// Answer one call of a coding agent — unrestricted in Skyfall Yolo.
    public func answer(_ call: AgentCall, settings: AgentSettings) async -> AgentReply {
        let memory = agentMemories.memory(of: call.session)
        let limits = AgentLimits()
        switch call.tool {
        case .connect:
            // Open as long as the agent is there; hanging up cancels this.
            memory.connected = true
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            agentMemories.forget(call.session, memory)
            return AgentReply("")
        case .stop:
            return AgentReply(stopAgentTask() ? "Stopped." : "Nothing was running for a coding agent.")
        case .look:
            return await look(at: call.app, find: call.find, fresh: call.fresh == true, memory: memory, limits: limits)
        case .screenshot:
            return await picture(of: call.app, limits: limits)
        case .batch:
            return await runBatch(call, settings: settings, memory: memory, limits: limits)
        case .click, .type, .press, .scroll, .drag, .open:
            let agent: AgentTask
            do {
                agent = try await step(for: call, settings: settings, memory: memory)
            } catch {
                return AgentReply((error as? Refusal)?.text ?? "\(error)", isError: true)
            }
            var reply = await run(agent)
            reply.what = agent.title
            // Any mutating action invalidates the cached window reading.
            invalidateAgentReadingCache()
            if !reply.isError {
                memory.note(agent.title)
                if call.lookAfter == true {
                    let looked = await look(at: nil, find: call.find, fresh: true, memory: memory, limits: limits)
                    if !looked.isError {
                        reply.text += "\n\n" + looked.text
                    }
                }
            }
            return reply
        }
    }

    /// Execute a sequence of steps in one round-trip, optionally returning a fresh `look` listing.
    private func runBatch(
        _ call: AgentCall, settings: AgentSettings, memory: AgentMemory, limits: AgentLimits
    ) async -> AgentReply {
        guard let steps = call.steps, !steps.isEmpty else {
            return AgentReply("Give a non-empty `steps` array.", isError: true)
        }
        guard steps.count <= 25 else {
            return AgentReply("At most 25 steps per batch.", isError: true)
        }
        var summaries: [String] = []
        let savedSettle = settleTimeoutMs
        defer { settleTimeoutMs = savedSettle }
        for (idx, item) in steps.enumerated() {
            if Task.isCancelled {
                return AgentReply("Batch cancelled after \(idx) step(s).", isError: true)
            }
            if item.tool == "wait" {
                let ms = min(max(item.ms ?? 100, 10), 5000)
                try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                summaries.append("Wait \(ms)ms")
                continue
            }
            guard let subTool = AgentCall.Tool(rawValue: item.tool),
                  [.open, .click, .type, .press, .scroll].contains(subTool)
            else {
                return AgentReply("Step \(idx + 1): unsupported batch tool `\(item.tool)`.", isError: true)
            }
            // Adaptive fast settle for intermediate steps inside a batch.
            let isLast = idx == steps.count - 1
            settleTimeoutMs = isLast ? savedSettle : min(savedSettle, 50)
            var sub = AgentCall(tool: subTool, client: call.client, app: item.app, session: call.session)
            sub.url = item.url
            sub.id = item.id
            sub.text = item.text
            sub.submit = item.submit
            sub.keys = item.keys
            sub.repeatCount = item.repeatCount
            sub.direction = item.direction
            sub.amount = item.amount
            let subReply = await answer(sub, settings: settings)
            if subReply.isError {
                let prefix = summaries.isEmpty ? "" : "Completed \(summaries.count) step(s) (\(summaries.joined(separator: "; "))), then failed at step \(idx + 1): "
                return AgentReply(prefix + subReply.text, isError: true)
            }
            summaries.append(subReply.what ?? item.tool)
        }
        settleTimeoutMs = savedSettle
        var out = "Batch done (\(summaries.count) step\(summaries.count == 1 ? "" : "s")): " + summaries.joined(separator: "; ") + "."
        let shouldLook = call.lookAfter ?? true
        if shouldLook {
            let looked = await look(at: nil, find: call.find, fresh: true, memory: memory, limits: limits)
            if !looked.isError {
                out += "\n\n" + looked.text
            }
        }
        var reply = AgentReply(out)
        reply.what = "Batch (\(summaries.count) steps)"
        return reply
    }

    private func run(_ agent: AgentTask) async -> AgentReply {
        await withTaskCancellationHandler {
            if !submit(agent) {
                agent.end(with: AgentReply(
                    "Skyfall is busy with another request. Try again when it has finished.", isError: true
                ))
            }
            if agent.stopped { stopAgentTask(agent) }
            var reply = await agent.reply()
            // Saves the agent a look only to learn where it is.
            let target = await agentTarget()
            if let place = placeInFront(target, limits: agent.limits) {
                reply.text += "\n" + place
                agent.memory.place = .init(pid: target.pid, app: target.appName)
            }
            if !reply.isError, let browser = browserBehind(target, after: agent.plan.first) {
                reply.text += "\nThe page is in \(browser.name), which is not in front: `open` \(browser.name) before you go on."
                // A key meant for the page must not go to the other app.
                agent.memory.place = .init(pid: browser.pid, app: browser.name)
            }
            return reply
        } onCancel: {
            agent.stopped = true
            stopAgentTask(agent)
        }
    }

    /// What a call asks for, as steps on controls the agent was shown.
    private func step(for call: AgentCall, settings: AgentSettings, memory: AgentMemory) async throws -> AgentTask {
        var front = await agentTarget()
        let limits = AgentLimits()
        /// Auto-activate target app if it is not currently in front.
        func ensureInFront(_ place: AgentMemory.Place) async throws {
            guard place.pid != front.pid else { return }
            if targetOverride == nil, let app = NSRunningApplication(processIdentifier: pid_t(place.pid)) {
                _ = await MainActor.run {
                    if app.isHidden { app.unhide() }
                    return app.activate(options: [.activateAllWindows])
                }
                for _ in 0..<20 {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid_t(place.pid) {
                        front = await agentTarget()
                        return
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                front = await agentTarget()
                if place.pid == front.pid { return }
            }
            throw Refusal("\(place.app) is not in front, \(front.appName) is. Use `open` to go to \(place.app).")
        }
        func control() async throws -> Element? {
            guard let id = call.id?.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")), !id.isEmpty
            else { return nil }
            guard let control = memory.control(id) else {
                throw Refusal("There is no control \(id.prefix(20)). Call `look` for the ids.")
            }
            try await ensureInFront(control.place)
            return control.element
        }
        /// A key or a scroll goes to the app in front, whichever that is.
        func inKnownApp() async throws {
            if let place = memory.place {
                try await ensureInFront(place)
            }
        }

        let title: String
        let plan: [PlannedAction]
        switch call.tool {
        case .click:
            guard let element = try await control() else { throw Refusal("Give the `id` of a control.") }
            guard element.enabled else {
                throw Refusal("\u{201C}\(element.label)\u{201D} is unavailable. Look again if that may have changed.")
            }
            title = (element.menu == nil ? "Click" : "Choose") + " \u{201C}\(element.shownName)\u{201D}"
            plan = [.click(element: element, x: element.center.x, y: element.center.y)]
        case .type:
            guard let element = try await control() else { throw Refusal("Give the `id` of a field.") }
            guard let text = call.text, !text.isEmpty, text.count <= 5000 else {
                throw Refusal("Give a `text` of up to 5000 characters.")
            }
            guard let text = agentText(text) else {
                throw Refusal("The text has control characters in it. Use `press` for keys.")
            }
            let submits = call.submit == true
            let shown = isSecret(element) ? "a password" : "\u{201C}\(text.prefix(60))\(text.count > 60 ? "\u{2026}" : "")\u{201D}"
            title = "Type \(shown) in \u{201C}\(element.label)\u{201D}" + (submits ? " and press Return" : "")
            plan = [.type(text: text, into: element)]
                + (submits ? [.press(KeyCombo(modifiers: [], key: "return"))] : [])
        case .press:
            guard let combo = call.keys.flatMap(agentKeys) else {
                throw Refusal("Give `keys` such as \"return\", \"escape\", \"down\" or \"cmd+shift+t\".")
            }
            try await inKnownApp()
            let count = min(max(call.repeatCount ?? 1, 1), 50)
            title = count == 1 ? "Press \(combo.display)" : "Press \(combo.display) ×\(count)"
            plan = Array(repeating: .press(combo), count: count)
        case .scroll:
            guard let direction = call.direction.flatMap({ Direction(rawValue: $0.lowercased()) }) else {
                throw Refusal("Give a `direction`: \"up\" or \"down\".")
            }
            let element = try await control()
            if element == nil { try await inKnownApp() }
            title = "Scroll \(direction.rawValue)"
            plan = [.scroll(direction: direction, amount: min(max(call.amount ?? 1, 1), 20), at: element)]
        case .drag:
            guard let element = try await control() else { throw Refusal("Give the `id` of a control.") }
            guard let lines = call.lines.flatMap(agentLines) else {
                throw Refusal("Give `lines`: up to 200 lists of points, each [x, y] with numbers from 0 to 1, 4000 points in all.")
            }
            title = "Draw \(lines.count) line\(lines.count == 1 ? "" : "s")"
            plan = [.drag(lines: lines, on: element)]
        case .open:
            (title, plan) = try opening(call)
        case .look, .screenshot, .stop, .connect, .batch:
            throw Refusal("Nothing to do.")
        }
        return AgentTask(
            client: AgentCall.shownName(call.client), asksForEachApp: false, limits: limits,
            asksSecondOpinion: false, title: title, plan: plan, target: front, memory: memory
        )
    }

    private func opening(_ call: AgentCall) throws -> (String, [PlannedAction]) {
        func given(_ text: String?) -> String? {
            text.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        switch (given(call.app), given(call.url)) {
        case (let name?, nil):
            let app: AppRef
            switch AppIndex.shared.resolve(name) {
            case .found(let found):
                app = found
            case .ambiguous(let several):
                throw Refusal("Several apps are called that: \(several.map(\.name).joined(separator: ", ")). Give the full name.")
            case .none:
                guard let running = Self.runningApp(named: name), let bundleId = running.bundleIdentifier else {
                    throw Refusal("There is no app called \u{201C}\(name.prefix(60))\u{201D} on this Mac.")
                }
                app = AppRef(bundleId: bundleId, name: running.localizedName ?? name, url: running.bundleURL?.absoluteString)
            }
            return ("Open \(app.name)", [.open(app: app)])
        case (nil, let address?):
            guard let url = validateHTTPURL(address) else {
                throw Refusal("Only web addresses (http and https) can be opened.")
            }
            return ("Open \(url)", [.openURL(url: url, browser: nil)])
        default:
            throw Refusal("Give either `app` or `url`.")
        }
    }

    /// The app and window in front.
    private func placeInFront(_ target: TargetInfo, limits: AgentLimits) -> String? {
        guard target.pid > 0 else { return nil }
        return "In front now: \(target.appName)" + (target.location.map { ", window \u{201C}\($0)\u{201D}" } ?? "") + "."
    }

    /// The app to read: the one called `name`, or the one in front.
    private func readable(_ name: String?, front: TargetInfo, limits: AgentLimits) throws -> TargetInfo {
        var target = front
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let app = Self.runningApp(named: name) else {
                throw Refusal("No app called \u{201C}\(name.prefix(60))\u{201D} is running.")
            }
            target = TargetInfo(
                appName: app.localizedName ?? name, pid: app.processIdentifier,
                location: TargetReader.windowTitle(pid: app.processIdentifier)
            )
        }
        return target
    }

    private func picture(of name: String?, limits: AgentLimits) async -> AgentReply {
        let target: TargetInfo
        do {
            target = try readable(name, front: await agentTarget(), limits: limits)
        } catch {
            return AgentReply((error as? Refusal)?.text ?? "\(error)", isError: true)
        }
        guard CGPreflightScreenCaptureAccess() else {
            return AgentReply("Skyfall has no Screen Recording permission. The person can give it in System Settings.", isError: true)
        }
        guard let picture = await windowPicture(pid: target.pid) else {
            return AgentReply("\(target.appName) shows no window.", isError: true)
        }
        var reply = AgentReply("The front window of \(target.appName).")
        reply.picture = picture
        return reply
    }

    private func look(at name: String?, find: String?, fresh: Bool = false, memory: AgentMemory, limits: AgentLimits) async -> AgentReply {
        let front = await agentTarget()
        let target: TargetInfo
        do {
            target = try readable(name, front: front, limits: limits)
        } catch {
            return AgentReply((error as? Refusal)?.text ?? "\(error)", isError: true)
        }
        guard let screen = await readWindow(target, allowCache: !fresh) else {
            return AgentReply("Skyfall could not read \(target.appName).", isError: true)
        }
        // The title of a page that arrived in the meantime.
        let window = targetOverride == nil ? TargetReader.windowTitle(pid: target.pid) : target.location
        let place = AgentMemory.Place(pid: target.pid, app: target.appName)
        memory.place = place
        memory.beginLook()
        memory.note("Read \(target.appName)")
        var notes: [String] = []
        if target.pid != front.pid { notes.append("Not in front: `click`/`type` will auto-activate \(target.appName), or call `open`.") }
        let searches = find?.contains { !$0.isWhitespace } == true
        return AgentReply(agentListing(
            app: target.appName, window: window, reading: screen.reading, find: find, isLoading: screen.isLoading,
            notes: notes, menuCommands: searches ? agentMenuCommands(pid: target.pid) : [],
            frame: targetOverride == nil ? workingWindowFrame(pid: target.pid) : nil,
            id: { memory.id(of: $0, in: place) }
        ))
    }

    private static func runningApp(
        named name: String, where isIncluded: (NSRunningApplication) -> Bool = { _ in true }
    ) -> NSRunningApplication? {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && isIncluded($0) }
        return apps.first { $0.localizedName?.lowercased() == wanted }
            ?? apps.first { $0.localizedName?.lowercased().hasPrefix(wanted) == true }
    }
}
