import ServiceManagement
import SwiftUI

/// Claude(Gemini는 Antigravity)를 쓰는 중이면 1분, 아니면 30분마다 갱신한다.
func refreshInterval(inUse: Bool) -> Duration { inUse ? .seconds(60) : .seconds(30 * 60) }
let claudeBundleID = "com.anthropic.claudefordesktop"
let claudePath = NSHomeDirectory() + "/.local/bin/claude"
var isClaudeInstalled: Bool { FileManager.default.isExecutableFile(atPath: claudePath) }
let callTimeout: TimeInterval = 60

struct Window: Equatable {
    let percent: Int
    let resetsAt: Date? // 아직 쓰지 않은 구간이면 없을 수 있다.
}

struct Usage: Equatable {
    let fiveHour: Window?
    let sevenDay: Window?
}

struct UsageError: LocalizedError, Equatable {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }

    static let throttled = UsageError("요청 제한됨. 5분 뒤 재시도")
}

/// 너무 자주 물어 서버가 막으면(429) usage_report는 오지만 limits가 비어 있다. 로그아웃이면 usage_report 자체가 없다.
func isThrottled(_ output: String) -> Bool {
    output.split(separator: "\n").contains { line in
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let report = json["usage_report"] as? [String: Any],
              let rateLimits = report["rate_limits"] as? [String: Any] else { return false }
        return !(rateLimits["limits"] is [Any])
    }
}

/// `/usage` 출력의 usage_report에서 한도 정보를 꺼낸다.
func parseUsageReport(_ output: String) -> Usage? {
    for line in output.split(separator: "\n") {
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let report = json["usage_report"] as? [String: Any],
              let rateLimits = report["rate_limits"] as? [String: Any],
              let limits = rateLimits["limits"] as? [[String: Any]] else { continue }
        func window(_ kind: String) -> Window? {
            guard let limit = limits.first(where: { $0["kind"] as? String == kind }),
                  let percent = limit["percent"] as? Double, percent.isFinite, abs(percent) < 100_000 else { return nil }
            let reset = (limit["resets_at"] as? String).flatMap { text in
                (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            }
            return Window(percent: Int(percent), resetsAt: reset)
        }
        let usage = Usage(fiveHour: window("session"), sevenDay: window("weekly_all"))
        if usage.fiveHour != nil || usage.sevenDay != nil { return usage }
    }
    return nil
}

/// `claude -p --output-format stream-json --verbose` 출력에서 한도 정보를 꺼낸다.
/// 한도에 걸리면 호출은 실패해도 값은 올 수 있으므로 오류보다 값을 먼저 찾는다.
func parseUsage(_ output: String) throws -> Usage {
    var usage: Usage?
    var message: String?
    for line in output.split(separator: "\n") {
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
        if json["type"] as? String == "result" { message = json["result"] as? String }
        guard json["type"] as? String == "rate_limit_event",
              let info = json["rate_limit_info"] as? [String: Any],
              let windows = info["unifiedWindows"] as? [String: Any] else { continue }
        func window(_ key: String) -> Window? {
            guard let w = windows[key] as? [String: Any],
                  let used = w["utilization"] as? Double, used.isFinite, abs(used) < 1000,
                  let reset = w["resetsAt"] as? Double else { return nil }
            return Window(percent: Int((used * 100).rounded()), resetsAt: Date(timeIntervalSince1970: reset))
        }
        let found = Usage(fiveHour: window("five_hour"), sevenDay: window("seven_day"))
        if found.fiveHour != nil || found.sevenDay != nil { usage = found }
    }
    if let usage { return usage }
    if let message, message.localizedCaseInsensitiveContains("authenticate") || message.contains("/login") {
        throw UsageError("로그인 필요함 (설정 > 계정)")
    }
    throw UsageError("값 못 받음: \(message ?? "응답 없음")")
}

/// /usage는 토큰을 쓰지 않는다. 값이 없고 `mayUseTokens`일 때만 짧은 메시지(약 600토큰)를 보내 받는다.
func fetchUsage(mayUseTokens: Bool) throws -> Usage {
    let output = try runPrompt(["-p", "/usage"])
    if let usage = parseUsageReport(output) { return usage }
    if isThrottled(output) { throw UsageError.throttled }
    guard mayUseTokens else {
        throw UsageError("값 못 받음. 로그인 확인 필요함 (설정 > 계정)")
    }
    return try sendMessage()
}

/// Haiku에 짧은 메시지(약 600토큰)를 보낸다. 5시간 구간이 끝났으면 이때 새 구간이 시작된다.
func sendMessage() throws -> Usage {
    try parseUsage(try runPrompt(["-p", "Reply with: ok", "--model", "haiku", "--tools", "", "--system-prompt", "ok",
                                  // 아래 셋은 Claude Code가 덧붙이는 내용을 빼서 2,200토큰을 600으로 줄인다.
                                  "--restricted", "--strict-mcp-config", "--disable-slash-commands"]))
}

/// 5시간 구간이 끝나 새로 시작할 때인지. `startedUntil`은 이 앱이 시작한 구간의 끝, `lastTry`는 마지막 시도 시각이다.
/// 값이 잘못 와도 토큰을 계속 쓰지 않도록, 시작한 구간이 끝나기 전이나 30분 안에는 다시 보내지 않는다.
func shouldStartWindow(_ usage: Usage, now: Date, startedUntil: Date?, lastTry: Date?) -> Bool {
    if let end = usage.fiveHour?.resetsAt, end > now { return false }
    if let week = usage.sevenDay, week.percent >= 100 { return false } // 주간 한도가 차면 보내도 거절된다.
    if let startedUntil, startedUntil > now { return false }
    if let lastTry, now.timeIntervalSince(lastTry) < 30 * 60 { return false }
    return true
}

/// 구간이 막 시작된 뒤 한동안 /usage는 초기화 시각을 비워 준다. 이 앱이 시작한 구간이면 그 끝 시각으로 채운다.
func fillReset(_ usage: Usage, startedUntil: Date?, now: Date) -> Usage {
    guard let five = usage.fiveHour, five.resetsAt == nil, let startedUntil, startedUntil > now else { return usage }
    return Usage(fiveHour: Window(percent: five.percent, resetsAt: startedUntil), sevenDay: usage.sevenDay)
}

let keepWindowKey = "keepWindowRunning"
let keepGeminiWindowKey = "keepGeminiWindowRunning"
let showClaudeKey = "showClaude"
let showGeminiKey = "showGemini"
let guideDoneKey = "guideDone" // 시작 가이드에서 고르기 전에는 아무것도 부르지 않는다.

func setting(_ key: String, default value: Bool) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? value }

/// 데스크톱 앱이 켜져 있거나 터미널에서 CLI를 쓰는 중인지.
func isInUse(app bundleID: String, command: String) -> Bool {
    if !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty { return true }
    let ps = Process()
    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
    ps.arguments = ["-xo", "tty=,args="]
    let stdout = Pipe()
    ps.standardOutput = stdout
    guard (try? ps.run()) != nil else { return false }
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    ps.waitUntilExit()
    return isInTerminal(command, psOutput: String(decoding: data, as: UTF8.self))
}

/// 터미널에 붙은 것만 센다. 이 앱이 부르는 명령은 터미널이 없어(??) 빠진다.
func isInTerminal(_ command: String, psOutput: String) -> Bool {
    psOutput.split(separator: "\n").contains { line in
        let fields = line.split(separator: " ")
        return fields.count >= 2 && fields[0] != "??" && fields[1].split(separator: "/").last == command[...]
    }
}

func runPrompt(_ arguments: [String]) throws -> String {
    try runClaude(arguments + ["--safe-mode", "--no-session-persistence", "--output-format", "stream-json", "--verbose"])
}

func runClaude(_ arguments: [String]) throws -> String {
    try run(claudePath, arguments)
}

func run(_ path: String, _ arguments: [String]) throws -> String {
    let home = NSHomeDirectory()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    // 앱을 띄운 쪽의 CLAUDE_*/ANTHROPIC_* 변수가 섞이지 않게 필요한 것만 넘긴다.
    process.environment = ["HOME": home, "USER": NSUserName(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    process.currentDirectoryURL = FileManager.default.temporaryDirectory
    let stdout = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch {
        throw UsageError("실행 못 함: \(path)")
    }
    let kill = DispatchWorkItem { process.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + callTimeout, execute: kill)
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    kill.cancel()
    return String(decoding: data, as: UTF8.self)
}

@MainActor
final class Model: ObservableObject {
    @Published var usage: Usage?
    @Published var updatedAt: Date?
    @Published var error: String?
    @Published var notice: String? // 곧 저절로 풀리는 상태. 느낌표는 띄우지 않는다.
    private var pausedUntil = Date.distantPast
    @Published var loading = false
    @Published var now = Date() // 시계 바늘용. 1분마다 바뀐다.
    private var startedUntil: Date? { // 앱을 다시 켜도 메시지를 또 보내지 않도록 저장한다.
        get { UserDefaults.standard.object(forKey: "startedUntil") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "startedUntil") }
    }
    private var lastStartTry: Date?
    private var keepsWindow: Bool { setting(keepWindowKey, default: true) }
    private var isShown: Bool { setting(guideDoneKey, default: false) && setting(showClaudeKey, default: true) }

    init() {
        Task {
            var last: ContinuousClock.Instant?
            while true {
                if isShown {
                    let claudeInUse = await Task.detached { isInUse(app: claudeBundleID, command: "claude") }.value
                    let now = ContinuousClock.now
                    // 구간이 끝났으면 30분을 기다리지 않고 확인해 새 구간을 시작한다.
                    let windowEnded = keepsWindow && (usage?.fiveHour?.resetsAt).map { $0 <= Date() } ?? false
                    if Date() >= pausedUntil, last.map({ now - $0 >= refreshInterval(inUse: claudeInUse || windowEnded) }) ?? true {
                        last = now
                        await refresh(mayUseTokens: !claudeInUse && !windowEnded) // 1분 간격일 때는 토큰을 쓰지 않는다.
                    }
                }
                if Date().timeIntervalSince(self.now) >= 60 { self.now = Date() }
                try? await Task.sleep(for: .seconds(5)) // Claude를 켜면 곧 1분 간격으로 바뀌도록 자주 확인한다.
            }
        }
    }

    func refresh(mayUseTokens: Bool) async {
        guard isShown, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let latest = try await Task.detached { try fetchUsage(mayUseTokens: mayUseTokens) }.value
            usage = fillReset(latest, startedUntil: startedUntil, now: Date())
            updatedAt = Date()
            error = nil
            notice = nil
            if keepsWindow, shouldStartWindow(latest, now: Date(), startedUntil: startedUntil, lastTry: lastStartTry) {
                lastStartTry = Date()
                let started = try await Task.detached { try sendMessage() }.value
                usage = started
                updatedAt = Date()
                startedUntil = started.fiveHour?.resetsAt
            }
        } catch let error as UsageError where error == .throttled {
            pausedUntil = Date().addingTimeInterval(5 * 60)
            let message = error.localizedDescription
            let stale = updatedAt.map { Date().timeIntervalSince($0) > 15 * 60 } ?? true
            (self.error, notice) = stale ? (message, nil) : (nil, message)
        } catch {
            self.error = error.localizedDescription
            notice = nil
        }
    }

}

func describe(_ name: String, _ usage: Usage?, warning: Bool) -> String {
    func text(_ w: Window?) -> String { w.map { "\($0.percent)%" } ?? "–" }
    return "\(name) \(warning ? "⚠︎ " : "")5시간 \(text(usage?.fiveHour)) · 주간 \(text(usage?.sevenDay))"
}

// MARK: - Gemini (Antigravity CLI)

let antigravityBundleID = "com.google.antigravity"
let agyPath = ["/opt/homebrew/bin/agy", "/usr/local/bin/agy", NSHomeDirectory() + "/.local/bin/agy"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

/// `agy usage --json`에서 Gemini 모델 한도를 꺼낸다. 남은 비율로 오므로 쓴 비율로 바꾼다.
func parseGemini(_ output: String) -> Usage? {
    guard let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
          let command = json["command"] as? [String: Any],
          let data = command["data"] as? [String: Any],
          let groups = data["groups"] as? [[String: Any]] else { return nil }
    let buckets = groups.flatMap { $0["buckets"] as? [[String: Any]] ?? [] }
    func window(_ id: String) -> Window? {
        guard let bucket = buckets.first(where: { $0["id"] as? String == id }),
              let left = bucket["remaining_fraction"] as? Double, (0...1).contains(left) else { return nil }
        // 하나도 안 썼으면 구간이 시작되지 않아 초기화 시각이 계속 밀린다. 그때는 비워 둔다.
        let reset = left == 1 ? nil : (bucket["reset_time"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
        return Window(percent: Int(((1 - left) * 100).rounded()), resetsAt: reset)
    }
    let usage = Usage(fiveHour: window("gemini-5h"), sevenDay: window("gemini-weekly"))
    return usage.fiveHour == nil && usage.sevenDay == nil ? nil : usage
}

/// Gemini에 짧은 메시지(약 13,000토큰, 주간 한도의 약 1%)를 보내 새 5시간 구간을 시작하고, 남은 대화 기록을 지운다.
func sendGeminiMessage(_ agyPath: String) throws {
    let output = try run(agyPath, ["-p", "Reply with only: ok", "--model", "gemini-4-hydrogen-low", "--output-format", "json"])
    let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
    // ID 없이 clean을 부르면 다른 대화가 지워질 수 있어 UUID일 때만 부른다.
    if let id = json?["conversation_id"] as? String, UUID(uuidString: id) != nil {
        _ = try? run(agyPath, ["conversations", "clean", "--yes", id])
    }
    guard json?["status"] as? String == "SUCCESS" else { throw UsageError("새 5시간 시작 못 함") }
}

/// `agy login --status`의 "Signed in as 이메일 (방식)."에서 이메일을 꺼낸다. 로그아웃이면 nil.
func parseGeminiAccount(_ output: String) -> String? {
    guard let start = output.range(of: "Signed in as ") else { return nil }
    return output[start.upperBound...].split(separator: " ").first.map(String.init)
}

@MainActor
final class GeminiModel: ObservableObject {
    @Published var usage: Usage?
    @Published var updatedAt: Date?
    @Published var error: String?
    @Published var loading = false
    private var pausedUntil = Date.distantPast
    private var isShown: Bool { setting(guideDoneKey, default: false) && setting(showGeminiKey, default: agyPath != nil) }
    private var keepsWindow: Bool { setting(keepGeminiWindowKey, default: false) } // 한도를 많이 써서 기본은 끔.
    private var lastStartTry: Date?
    private var startedUntil: Date? {
        get { UserDefaults.standard.object(forKey: "geminiStartedUntil") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "geminiStartedUntil") }
    }

    init() {
        Task {
            var last: ContinuousClock.Instant?
            while true {
                if isShown, Date() >= pausedUntil {
                    let inUse = await Task.detached { isInUse(app: antigravityBundleID, command: "agy") }.value
                    let now = ContinuousClock.now
                    let windowEnded = keepsWindow && (usage?.fiveHour?.resetsAt).map { $0 <= Date() } ?? false
                    if last.map({ now - $0 >= refreshInterval(inUse: inUse || windowEnded) }) ?? true {
                        last = now
                        await refresh()
                    }
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func refresh() async {
        guard isShown, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            guard let agyPath else { throw UsageError("Antigravity CLI(agy) 설치 필요함") }
            let output = try await Task.detached { try run(agyPath, ["usage", "--json"]) }.value
            guard let latest = parseGemini(output) else { throw UsageError("값 못 받음. 로그인 확인 필요함 (설정 > 계정)") }
            usage = latest
            updatedAt = Date()
            error = nil
            if keepsWindow, shouldStartWindow(latest, now: Date(), startedUntil: startedUntil, lastTry: lastStartTry) {
                lastStartTry = Date()
                try await Task.detached { try sendGeminiMessage(agyPath) }.value
                startedUntil = Date().addingTimeInterval(5 * 3600)
                if let started = parseGemini(try await Task.detached { try run(agyPath, ["usage", "--json"]) }.value) { usage = started }
            }
        } catch {
            self.error = error.localizedDescription
            pausedUntil = Date().addingTimeInterval(30 * 60) // 실패를 1분마다 되풀이하지 않는다.
        }
    }
}

// MARK: - 메뉴 막대 그림

enum MenuBarContent: String, CaseIterable {
    case claude = "Claude", gemini = "Gemini", both = "둘 다"
}

/// 여러 그림을 옆으로 잇는다. 막대 색으로 구분한다.
func joined(_ images: [NSImage]) -> NSImage {
    let gap = 14.0
    let width = images.reduce(-gap) { $0 + $1.size.width + gap }
    let image = NSImage(size: NSSize(width: width, height: 18), flipped: false) { _ in
        var x = 0.0
        for part in images {
            part.draw(in: NSRect(origin: NSPoint(x: x, y: 0), size: part.size))
            x += part.size.width + gap
        }
        return true
    }
    image.accessibilityDescription = images.compactMap(\.accessibilityDescription).joined(separator: ", ")
    return image
}

let warningYellow = NSColor(srgbRed: 0xFF / 255, green: 0xC1 / 255, blue: 0x07 / 255, alpha: 1) // Claude Code의 경고색

let claudeColor = NSColor(srgbRed: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255, alpha: 1)
let geminiColor = NSColor.systemBlue

/// 평소에는 서비스 색, 70%를 넘으면 노랑, 90%를 넘으면 빨강.
func usageColor(_ percent: Int, _ normal: NSColor) -> NSColor {
    percent > 90 ? .systemRed : percent > 70 ? warningYellow : normal
}

/// 5시간 구간이 지난 비율(0...1). 초기화 시각을 모르면 0.
func elapsedFraction(_ window: Window?, now: Date) -> Double {
    guard let end = window?.resetsAt else { return 0 }
    return min(max(1 - end.timeIntervalSince(now) / (5 * 3600), 0), 1)
}

/// 시계 모양: 구간이 시작되면 12시에서 출발해 5시간 동안 한 바퀴 돈다.
func drawClock(center: NSPoint, fraction: Double, ink: NSColor) {
    // 테두리는 지난 시간을 연하게, 남은 시간을 진하게 그린다.
    for (from, to, alpha) in [(0, fraction, 0.3), (fraction, 1, 1.0)] where to > from {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: 6.3, startAngle: 90 - 360 * from, endAngle: 90 - 360 * to, clockwise: true)
        arc.lineWidth = 1.6
        ink.withAlphaComponent(alpha).setStroke()
        arc.stroke()
    }
    ink.setFill()

    let hand = NSBezierPath()
    hand.move(to: NSPoint(x: -1.4, y: 0))
    hand.line(to: NSPoint(x: -0.45, y: 4.4))
    hand.line(to: NSPoint(x: 0.45, y: 4.4))
    hand.line(to: NSPoint(x: 1.4, y: 0))
    hand.close()
    hand.append(NSBezierPath(ovalIn: NSRect(x: -1.4, y: -1.4, width: 2.8, height: 2.8)).reversed)
    let turn = NSAffineTransform()
    turn.translateX(by: center.x, yBy: center.y)
    turn.rotate(byDegrees: -360 * fraction)
    hand.transform(using: turn as AffineTransform)
    hand.fill()
}

/// 메뉴 막대용 그림: 5시간 시계, 가로 막대 두 개(위 5시간, 아래 주간), 퍼센트.
/// 막대는 Stats(github.com/exelban/stats)의 가로 막대(BarChartView)와 같은 모양이다.
func barsImage(_ usage: Usage?, color: NSColor, now: Date, warning: Bool, description: String) -> NSImage {
    let rows = [(11.0, usage?.fiveHour), (1.0, usage?.sevenDay)].map { y, window in
        (y: y, used: Double(min(max(window?.percent ?? 0, 0), 100)) / 100,
         color: usageColor(window?.percent ?? 0, color), text: window.map { "\($0.percent)%" } ?? "–")
    }
    let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold)
    let textWidth = rows.map { ($0.text as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
    let width = (62 + textWidth).rounded(.up)

    let image = NSImage(size: NSSize(width: width, height: 18), flipped: false) { _ in
        // 메뉴 막대 밝기에 따라 다시 그려지므로 색은 그릴 때 정한다.
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let ink = dark ? NSColor.white : NSColor.black

        drawClock(center: NSPoint(x: 9, y: 9), fraction: elapsedFraction(usage?.fiveHour, now: now), ink: ink)

        for row in rows {
            let track = NSRect(x: 22, y: row.y, width: 36, height: 6)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).addClip()
            ink.withAlphaComponent(warning ? 0.15 : 0.25).setFill()
            NSBezierPath(rect: track).fill()
            row.color.withAlphaComponent(warning ? 0.4 : 1).setFill() // 느낌표가 잘 보이게 흐린다.
            NSBezierPath(rect: NSRect(x: track.minX, y: track.minY, width: track.width * row.used, height: track.height)).fill()
            NSGraphicsContext.restoreGraphicsState()

            let text = NSAttributedString(string: row.text, attributes: [.font: font, .foregroundColor: ink])
            text.draw(at: NSPoint(x: width - text.size().width, y: track.midY - text.size().height / 2))
        }

        if warning {
            let mark = NSAttributedString(string: "⚠︎", attributes: [.font: NSFont.systemFont(ofSize: 17), .foregroundColor: ink])
            let size = mark.size()
            mark.draw(at: NSPoint(x: 40 - size.width / 2, y: 9 - size.height / 2))
        }
        return true
    }
    image.accessibilityDescription = description
    return image
}

struct WindowRow: View {
    let name: String
    let window: Window?
    let color: NSColor

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name)
                Spacer()
                Text(window.map { "\($0.percent)%" } ?? "–").monospacedDigit()
            }
            .font(.headline)
            // 기본 ProgressView는 0%에도 끝이 조금 채워져 보여 직접 그린다.
            GeometryReader { bar in
                Rectangle().fill(Color(nsColor: usageColor(window?.percent ?? 0, color)))
                    .frame(width: bar.size.width * Double(min(max(window?.percent ?? 0, 0), 100)) / 100)
            }
            .frame(height: 8)
            .background(.quaternary)
            .clipShape(Capsule())
            .accessibilityHidden(true) // 같은 값을 위의 글자로 읽는다.
            if let resetsAt = window?.resetsAt {
                Text("초기화 \(resetsAt.formatted(korean))").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

let korean = Date.FormatStyle(locale: Locale(identifier: "ko_KR")).month().day().weekday().hour().minute()

struct IconButton<Icon: View>: View {
    let name: String
    let action: () -> Void
    let icon: Icon

    init(_ name: String, action: @escaping () -> Void, @ViewBuilder icon: () -> Icon) {
        self.name = name
        self.action = action
        self.icon = icon()
    }

    var body: some View {
        Button(action: action) { icon.frame(width: 16, height: 16) }
            .help(name)
            .accessibilityLabel(name)
    }
}

let claudeLogo: NSImage = {
    let image = Bundle.main.image(forResource: "ClaudeLogo")
        ?? NSImage(systemSymbolName: "bubble.left", accessibilityDescription: nil)!
    image.isTemplate = true
    return image
}()

func openClaudeApp() {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID) else {
        NSSound.beep()
        return
    }
    NSWorkspace.shared.openApplication(at: url, configuration: .init())
}

/// 앱에 든 .command 스크립트를 터미널에서 연다.
func openInTerminal(_ script: String) {
    guard let url = Bundle.main.url(forResource: script, withExtension: "command"), NSWorkspace.shared.open(url) else {
        NSSound.beep()
        return
    }
}

struct Panel: View {
    @ObservedObject var model: Model
    @ObservedObject var gemini: GeminiModel
    @AppStorage(showClaudeKey) private var showsClaude = true
    @AppStorage(showGeminiKey) private var showsGemini = agyPath != nil
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showsClaude {
                Text("Claude").font(.title3.bold())
                WindowRow(name: "5시간 한도", window: model.usage?.fiveHour, color: claudeColor)
                WindowRow(name: "주간 한도", window: model.usage?.sevenDay, color: claudeColor)
                if let error = model.error {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let notice = model.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                Text("마지막 갱신 \(model.updatedAt?.formatted(korean) ?? "–")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if showsGemini {
                if showsClaude { Divider() }
                HStack(alignment: .firstTextBaseline) {
                    Text("Gemini").font(.title3.bold())
                    Text("Antigravity 한도").font(.caption).foregroundStyle(.secondary)
                }
                WindowRow(name: "5시간 한도", window: gemini.usage?.fiveHour, color: geminiColor)
                WindowRow(name: "주간 한도", window: gemini.usage?.sevenDay, color: geminiColor)
                if let error = gemini.error {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("마지막 갱신 \(gemini.updatedAt?.formatted(korean) ?? "–")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                if showsClaude {
                    IconButton("Claude 앱 열기") { dismiss(); openClaudeApp() } icon: {
                        // 원본 그림에 여백이 있어 다른 아이콘과 크기가 맞도록 키운다.
                        Image(nsImage: claudeLogo).resizable().frame(width: 24, height: 24)
                    }
                    IconButton("터미널에서 Claude Code 열기") { dismiss(); openInTerminal("claude-code") } icon: {
                        Image(systemName: "terminal")
                    }
                }
                Spacer()
                IconButton(model.loading || gemini.loading ? "갱신 중" : "새로고침") {
                    Task { await model.refresh(mayUseTokens: true) }
                    Task { await gemini.refresh() }
                } icon: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.loading || gemini.loading)
                IconButton("설정") {
                    dismiss()
                    NSApp.setActivationPolicy(.regular) // 설정 창이 열려 있는 동안만 Dock에 나타난다.
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                } icon: {
                    Image(systemName: "gearshape")
                }
                IconButton("종료") { NSApp.terminate(nil) } icon: {
                    Image(systemName: "power").foregroundStyle(.red)
                }
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}

/// 구성은 RunCat Neo의 설정 창(아이콘 탭 + 그룹형 목록)을 따른다.
struct SettingsView: View {
    let gemini: GeminiModel
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab.animation()) { // 탭마다 다른 높이로 창이 부드럽게 바뀐다.
            GeneralSettingsView().tabItem { Label("일반", systemImage: "gear") }.tag(0)
            DisplaySettingsView().tabItem { Label("표시", systemImage: "menubar.rectangle") }.tag(3)
            AccountSettingsView(gemini: gemini).tabItem { Label("계정", systemImage: "person.crop.circle") }.tag(1)
            InfoSettingsView().tabItem { Label("정보", systemImage: "info.circle") }.tag(2)
        }
        .frame(width: 440)
        .fixedSize()
        .resizesFromTop()
        .onDisappear { NSApp.setActivationPolicy(.accessory) }
    }
}

extension View {
    @ViewBuilder func resizesFromTop() -> some View {
        if #available(macOS 26.0, *) { windowResizeAnchor(.topLeading) } else { self }
    }
}

struct GeneralSettingsView: View {
    var body: some View {
        Form {
            LaunchSection()
            StartWindowSection()
        }
        .formStyle(.grouped)
    }
}

struct DisplaySettingsView: View {
    var body: some View {
        Form { ServicesSection() }.formStyle(.grouped)
    }
}

struct ServicesSection: View {
    @AppStorage(showClaudeKey) private var showsClaude = true
    @AppStorage(showGeminiKey) private var showsGemini = agyPath != nil
    @AppStorage("menuBarContent") private var menuBarContent = MenuBarContent.both

    var body: some View {
        Section("표시할 서비스") {
            // 하나는 켜져 있어야 메뉴 막대에 보일 것이 있다.
            Toggle(isOn: $showsClaude.animation()) {
                Text("Claude")
                Text(isClaudeInstalled ? "Claude Code로 확인함" : "Claude Code 설치 필요함")
            }
            .disabled(showsClaude && !showsGemini)
            Toggle(isOn: $showsGemini.animation()) {
                Text("Gemini")
                Text(agyPath != nil ? "Antigravity CLI로 확인함" : "Antigravity CLI 설치 필요함")
            }
            .disabled(showsGemini && !showsClaude)
            if showsClaude && showsGemini {
                Picker("메뉴 막대", selection: $menuBarContent) {
                    ForEach(MenuBarContent.allCases, id: \.self) { Text($0.rawValue) }
                }
            }
        }
    }
}

struct StartWindowSection: View {
    @AppStorage(keepWindowKey) private var keepsClaude = true
    @AppStorage(keepGeminiWindowKey) private var keepsGemini = false

    var body: some View {
        Section("초기화되면 새 5시간 바로 시작") {
            Toggle(isOn: $keepsClaude) {
                Text("Claude")
                Text("Haiku를 사용하여 메시지 전송, 약 600토큰 소모")
            }
            Toggle(isOn: $keepsGemini) {
                Text("Gemini")
                Text("Hydrogen을 사용하여 메시지 전송, 약 13,000토큰(주간 한도의 약 1%) 소모")
            }
        }
    }
}

struct LaunchSection: View {
    @State private var status = SMAppService.mainApp.status
    @State private var error: String?

    var body: some View {
        Section("실행") {
            Toggle("로그인 시 Usage Dock 자동 실행", isOn: Binding(
                get: { status == .enabled || status == .requiresApproval }, set: setLaunchAtLogin))
            if status == .requiresApproval {
                LabeledContent("시스템 설정에서 허용 필요함") {
                    Button("로그인 항목 열기") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .onAppear { status = SMAppService.mainApp.status }
        // 시스템 설정에서 바꾸고 돌아온 경우를 반영한다.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            error = nil
        } catch {
            self.error = "변경 못 함: \(error.localizedDescription)"
        }
        status = SMAppService.mainApp.status
    }
}

// MARK: - 시작 가이드

func hex(_ value: Int) -> Color {
    Color(.sRGB, red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
}

/// 앱 아이콘(make-icon.swift)과 같은 배경. 고른 서비스에 따라 주황, 파랑, 둘을 잇는 색으로 겹쳐 바뀐다.
struct IconBackground: View {
    let claude: Bool
    let gemini: Bool

    var body: some View {
        ZStack {
            mesh([0xF39A70, 0xE58672, 0xA98BC4, 0xE27A5C, 0xB67E9E, 0x5C93EC, 0xA075B0, 0x4C86EA, 0x0A7BFF])
            mesh([0xF8AE86, 0xF09A74, 0xE88A68, 0xEE9169, 0xE27A5C, 0xDA7050, 0xE07C58, 0xD56C4B, 0xC95F40]).opacity(gemini ? 0 : 1)
            mesh([0x8FB8F8, 0x6FA5F5, 0x5C93EC, 0x6A9FF2, 0x4C8CF0, 0x2F83F7, 0x4C86EA, 0x2480FA, 0x0A7BFF]).opacity(claude ? 0 : 1)
            LinearGradient(colors: [.white.opacity(0.16), .clear], startPoint: .top, endPoint: .center)
        }
    }

    @ViewBuilder private func mesh(_ values: [Int]) -> some View {
        let colors = values.map(hex)
        if #available(macOS 15.0, *) {
            MeshGradient(width: 3, height: 3,
                         points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.5, 0.5], [1, 0.5], [0, 1], [0.5, 1], [1, 1]], colors: colors)
        } else {
            LinearGradient(colors: [colors[0], colors[4], colors[8]], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

/// 가이드 위쪽에 크게 보여주는 메뉴 막대 표시. 움직이는 동안의 값으로 매번 다시 그려 막대, 숫자, 색이 함께 변한다.
struct DemoMeter: View, Animatable {
    let color: NSColor
    private let ink = hex(0x1B1838)
    var five: Double
    var week: Double
    var elapsed: Double

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { .init(five, .init(week, elapsed)) }
        set { (five, week, elapsed) = (newValue.first, newValue.second.first, newValue.second.second) }
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().stroke(ink.opacity(0.2), lineWidth: 3.5)
                Circle().trim(from: elapsed, to: 1).stroke(ink, lineWidth: 3.5).rotationEffect(.degrees(-90))
                ClockHand().fill(ink).rotationEffect(.degrees(360 * elapsed))
            }
            .frame(width: 30, height: 30)
            VStack(spacing: 7) { bar(five); bar(week) }.frame(width: 72)
            VStack(alignment: .trailing, spacing: 1) { percent(five); percent(week) }.frame(width: 40, alignment: .trailing)
        }
    }

    private func bar(_ value: Double) -> some View {
        Capsule().fill(ink.opacity(0.12)).frame(height: 10)
            .overlay(alignment: .leading) { Rectangle().fill(barColor(value)).frame(width: 72 * value) }
            .clipShape(Capsule())
    }

    private func percent(_ value: Double) -> some View {
        Text("\(Int((value * 100).rounded()))%").font(.system(size: 13, weight: .semibold)).monospacedDigit()
            .foregroundStyle(ink).lineLimit(1).fixedSize()
    }

    /// 실제 앱과 같은 70%, 90% 기준. 툭 바뀌지 않게 기준 근처 4%에서 섞는다.
    private func barColor(_ value: Double) -> Color {
        func mix(_ from: NSColor, _ to: NSColor, at limit: Double) -> NSColor {
            from.blended(withFraction: min(max((value - limit) / 0.04, 0), 1), of: to) ?? to
        }
        return Color(nsColor: value < 0.8 ? mix(color, warningYellow, at: 0.7) : mix(warningYellow, .systemRed, at: 0.9))
    }
}

struct ClockHand: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY), r = rect.width * 0.1, tip = rect.height * 0.33
        var path = Path()
        path.move(to: CGPoint(x: c.x - r, y: c.y))
        path.addLine(to: CGPoint(x: c.x - r * 0.35, y: c.y - tip))
        path.addLine(to: CGPoint(x: c.x + r * 0.35, y: c.y - tip))
        path.addLine(to: CGPoint(x: c.x + r, y: c.y))
        path.addArc(center: c, radius: r, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
        path.closeSubpath()
        return path
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 1), value: configuration.isPressed)
    }
}

/// 가이드에서 쓰는 한 줄. 오른쪽에 체크나 버튼이 온다.
struct GuideRow<Trailing: View>: View {
    let title: String
    let detail: String?
    var dot: Color?
    var highlight: Color?
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            if let dot { Circle().fill(dot).frame(width: 10, height: 10) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold))
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
        .background(highlight.map { AnyShapeStyle($0.opacity(0.14)) } ?? AnyShapeStyle(.quaternary.opacity(0.5)), in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(highlight?.opacity(0.7) ?? .primary.opacity(0.08), lineWidth: 1) }
        .contentShape(.rect(cornerRadius: 14))
    }
}

/// 처음 설치했을 때 한 번 뜨는 창. 끝내야 갱신과 자동 시작이 돌기 시작한다.
struct GuideView: View {
    static let size = NSSize(width: 420, height: 560)
    let done: () -> Void
    @State private var step = 0
    @State private var goesBack = false
    @State private var demo = (five: 0.0, week: 0.0, elapsed: 0.0)
    @StateObject private var accounts = Accounts()
    @AppStorage(showClaudeKey) private var showsClaude = true
    @AppStorage(showGeminiKey) private var showsGemini = agyPath != nil
    @AppStorage(keepWindowKey) private var keepsClaude = true
    @AppStorage(keepGeminiWindowKey) private var keepsGemini = false
    @State private var launches = SMAppService.mainApp.status == .enabled
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private let lastStep = 4
    private var isCover: Bool { step == 0 || step == lastStep } // 그림이 주인공인 처음과 끝 화면
    private let clay = Color(nsColor: claudeColor), blue = Color(nsColor: geminiColor)
    private let spring = Animation.spring(response: 0.4, dampingFraction: 1)

    private var isConnected: Bool {
        (!showsClaude || accounts.claude?.loggedIn == true) && (!showsGemini || accounts.gemini?.loggedIn == true)
    }
    private var text: (title: String, body: String, button: String) {
        switch step {
        case 0: return ("AI 사용량을 메뉴 막대에", "5시간·주간 한도를 한눈에", "다음")
        case 1: return ("표시할 서비스", "사용 중인 서비스 선택", "다음")
        case 2: return isConnected ? ("계정 연결 완료", "바로 사용 가능", "다음") : ("계정 연결", "터미널과 브라우저에서 로그인", "나중에")
        case 3: return ("자동 실행", "설정에서 언제든 변경 가능", "다음")
        default: return ("준비 완료", "메뉴 막대에서 사용량 확인", "")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            hero
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: step == lastStep ? .center : .leading, spacing: 0) {
                    Text(text.title).font(.system(size: 26, weight: .bold)).tracking(-0.5)
                    Text(text.body).font(.system(size: 14)).foregroundStyle(.secondary).padding(.top, 6)
                    VStack(spacing: 8) { rows }.padding(.top, 20)
                }
                .frame(maxWidth: .infinity, alignment: step == lastStep ? .center : .leading)
                .id(step)
                .transition(slide)
                Spacer(minLength: 0)
                footer
            }
            .padding(24)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            try? await Task.sleep(for: .milliseconds(350))
            withAnimation(reducesMotion ? nil : .spring(response: 0.9, dampingFraction: 1)) { demo = (0.62, 0.27, 0.45) }
        }
        .task(id: step) { await stepAppeared() }
    }

    // MARK: 위쪽 그림

    /// 고른 서비스만 보여준다. 뷰를 넣고 빼지 않고 폭을 0까지 줄여 유리판이 이어진 채로 변한다.
    private var hero: some View {
        let both = showsClaude && showsGemini
        return ZStack {
            IconBackground(claude: showsClaude, gemini: showsGemini)
            HStack(spacing: both ? 14 : 0) {
                meter(claudeColor, on: showsClaude, five: demo.five, week: demo.week, elapsed: demo.elapsed)
                meter(geminiColor, on: showsGemini, five: demo.five * 0.56, week: demo.week * 0.44, elapsed: demo.elapsed * 0.5)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            // 아이콘의 시계처럼 위에서 빛을 받아 떠 있는 흰 층.
            .background(LinearGradient(colors: [.white, hex(0xE9EEFA)], startPoint: .top, endPoint: .bottom), in: .rect(cornerRadius: 18))
            .shadow(color: hex(0x1B1838).opacity(0.28), radius: 14, y: 9)
            .scaleEffect(both ? 1 : 1.45)
        }
        .frame(height: isCover ? 340 : 200)
        .clipped()
        .environment(\.colorScheme, .light)
        .animation(reducesMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.5, dampingFraction: 1), value: [showsClaude, showsGemini])
        .accessibilityHidden(true)
    }

    private func meter(_ color: NSColor, on: Bool, five: Double, week: Double, elapsed: Double) -> some View {
        DemoMeter(color: color, five: five, week: week, elapsed: elapsed)
            .padding(2) // 시계 테두리가 잘리지 않을 만큼
            .fixedSize()
            .scaleEffect(on ? 1 : 0.7)
            .opacity(on ? 1 : 0)
            // 폭이 줄며 잘리는 모습이 보이지 않게, 빠질 때는 먼저 흐려지고 들어올 때는 자리가 난 뒤 나타난다.
            .animation(on ? .easeOut(duration: 0.3).delay(0.15) : .easeOut(duration: 0.1), value: on)
            .frame(width: on ? 166 : 0)
            .clipped()
    }

    // MARK: 단계별 내용

    @ViewBuilder private var rows: some View {
        switch step {
        case 1:
            choice("Claude", isClaudeInstalled ? "Claude Code" : "Claude Code 설치 필요", clay, $showsClaude).disabled(showsClaude && !showsGemini)
            choice("Gemini", agyPath != nil ? "Antigravity CLI" : "Antigravity CLI 설치 필요", blue, $showsGemini).disabled(showsGemini && !showsClaude)
        case 2:
            if showsClaude { login("Claude", clay, isClaudeInstalled, accounts.claude, "claude-login", "https://code.claude.com/docs") }
            if showsGemini { login("Gemini", blue, agyPath != nil, accounts.gemini, "agy-login", "https://antigravity.google/docs/cli") }
        case 3:
            if showsClaude { choice("Claude 5시간 자동 시작", "초기화 직후 메시지 전송 · 약 600토큰", clay, $keepsClaude) }
            if showsGemini { choice("Gemini 5시간 자동 시작", "초기화 직후 메시지 전송 · 주간 한도 약 1%", blue, $keepsGemini) }
            choice("로그인 시 실행", nil, .accentColor, Binding(get: { launches }, set: setLaunch))
        case lastStep:
            Button(action: done) { Text("시작하기").font(.system(size: 15, weight: .semibold)).frame(width: 180, height: 30) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .focusEffectDisabled()
        default:
            EmptyView()
        }
    }

    private func choice(_ title: String, _ detail: String?, _ color: Color, _ isOn: Binding<Bool>) -> some View {
        Button { withAnimation(spring) { isOn.wrappedValue.toggle() } } label: {
            GuideRow(title: title, detail: detail, highlight: isOn.wrappedValue ? color : nil) {
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle").font(.system(size: 20))
                    .foregroundStyle(isOn.wrappedValue ? AnyShapeStyle(color) : AnyShapeStyle(.tertiary))
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(isOn.wrappedValue ? [.isToggle, .isSelected] : .isToggle)
    }

    private func login(_ title: String, _ color: Color, _ installed: Bool, _ account: Account?, _ script: String, _ docs: String) -> some View {
        let connected = account?.loggedIn == true
        let detail = !installed ? "설치 필요" : connected ? account?.email : account == nil ? "확인 중" : "로그인 필요"
        return GuideRow(title: title, detail: detail, dot: color, highlight: connected ? color : nil) {
            if connected {
                Label("연결됨", systemImage: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(color)
            } else if !installed {
                Link("설치 방법", destination: URL(string: docs)!)
            } else {
                Button("로그인") { openInTerminal(script) }.disabled(account == nil)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                ForEach(0...lastStep, id: \.self) { i in
                    Capsule().fill(i == step ? AnyShapeStyle(.primary) : AnyShapeStyle(.quaternary)).frame(width: i == step ? 20 : 6, height: 6)
                }
            }
            .accessibilityElement()
            .accessibilityLabel("\(lastStep + 1)단계 중 \(step + 1)단계")
            Spacer()
            if step > 0 {
                Button("이전") { move(-1) }.controlSize(.large)
            }
            if step < lastStep {
                Button { move(1) } label: { Text(text.button).fontWeight(.semibold).frame(minWidth: 64) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .focusEffectDisabled()
            }
        }
    }

    // MARK: 동작

    private var slide: AnyTransition {
        if reducesMotion { return .opacity }
        return .asymmetric(insertion: .move(edge: goesBack ? .leading : .trailing).combined(with: .opacity),
                           removal: .move(edge: goesBack ? .trailing : .leading).combined(with: .opacity))
    }

    private func move(_ by: Int) {
        goesBack = by < 0
        withAnimation(spring) { step += by }
    }

    private func stepAppeared() async {
        if step == 2 {
            // 로그인을 마치면 저절로 체크되도록 이 단계에 있는 동안만 확인한다.
            while !Task.isCancelled {
                await accounts.check()
                if isConnected { return }
                try? await Task.sleep(for: .seconds(3))
            }
        } else if step == 3, !reducesMotion {
            // 한도가 다 차고 초기화되어 새로 시작하는 모습을 한 번 보여준다.
            withAnimation(.easeInOut(duration: 2)) { demo = (1, 0.3, 1) }
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            demo.elapsed = 0
            withAnimation(spring) { demo.five = 0 }
        } else if step > 0 {
            withAnimation(spring) { demo = (0.62, 0.27, 0.45) }
        }
    }

    private func setLaunch(_ on: Bool) {
        if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
        let status = SMAppService.mainApp.status
        launches = status == .enabled || status == .requiresApproval
    }
}

@MainActor
enum Guide {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let content = NSHostingController(rootView: GuideView(done: finish))
            content.safeAreaRegions = [] // 투명한 제목 막대 자리까지 내용으로 채운다.
            let new = NSWindow(contentViewController: content)
            new.styleMask = [.titled, .fullSizeContentView] // 닫기 버튼 없이 "시작하기"로 끝낸다.
            new.title = "Usage Dock"
            new.titleVisibility = .hidden
            new.titlebarAppearsTransparent = true
            new.isMovableByWindowBackground = true
            new.isReleasedWhenClosed = false
            window = new
        }
        NSApp.setActivationPolicy(.regular)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func finish() {
        UserDefaults.standard.set(true, forKey: guideDoneKey)
        window?.close()
        window = nil
        NSApp.setActivationPolicy(.accessory)
    }
}

struct InfoSettingsView: View {
    var body: some View {
        Form {
            LabeledContent("버전", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–")
            LabeledContent("라이선스") {
                Link(destination: URL(string: "https://github.com/baekjy737/usage-dock/blob/main/LICENSE")!) {
                    HStack(spacing: 4) {
                        Text("MIT")
                        Image(systemName: "arrow.up.right.square").accessibilityHidden(true)
                    }
                }
                .help("GitHub에서 열기")
            }
            LabeledContent("시작 가이드") { Button("다시 보기") { Guide.show() } }
        }
        .formStyle(.grouped)
    }
}

struct Account: Decodable {
    let loggedIn: Bool
    let email: String?
}

/// 두 서비스를 같은 항목으로 보여준다.
struct AccountSection: View {
    let name: String
    let cli: String
    let installed: Bool
    let checking: Bool
    let loggedIn: Bool?
    let email: String?
    let loginScript: String

    var body: some View {
        Section(name) {
            LabeledContent("상태") {
                if !installed {
                    Label("설치 안 됨", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                } else if let loggedIn {
                    Label(loggedIn ? "로그인됨" : "로그아웃됨", systemImage: loggedIn ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(loggedIn ? .green : .red)
                } else if checking {
                    Text("확인 중")
                } else {
                    Text("확인 못 함").foregroundStyle(.red)
                }
            }
            if loggedIn == true {
                LabeledContent("계정", value: email ?? "–")
            }
            LabeledContent(cli) {
                Button(loggedIn == true ? "다시 로그인…" : "로그인…") { openInTerminal(loginScript) }.disabled(!installed)
            }
        }
    }
}

/// 두 CLI의 로그인 상태. 계정 탭과 시작 가이드가 함께 쓴다.
@MainActor
final class Accounts: ObservableObject {
    @Published var claude: Account?
    @Published var gemini: Account?
    @Published var checking = false

    func check() async {
        guard !checking else { return }
        checking = true
        async let claudeOutput = Task.detached { try? runClaude(["auth", "status"]) }.value
        async let geminiOutput = Task.detached { agyPath.flatMap { try? run($0, ["login", "--status"]) } }.value
        let (first, second) = await (claudeOutput, geminiOutput)
        withAnimation {
            claude = first.flatMap { try? JSONDecoder().decode(Account.self, from: Data($0.utf8)) }
            gemini = second.map { let email = parseGeminiAccount($0); return Account(loggedIn: email != nil, email: email) }
            checking = false
        }
    }
}

struct AccountSettingsView: View {
    let gemini: GeminiModel
    @StateObject private var accounts = Accounts()

    var body: some View {
        Form {
            AccountSection(name: "Claude", cli: "Claude Code", installed: isClaudeInstalled, checking: accounts.checking,
                           loggedIn: accounts.claude?.loggedIn, email: accounts.claude?.email, loginScript: "claude-login")
            AccountSection(name: "Gemini", cli: "Antigravity CLI", installed: agyPath != nil, checking: accounts.checking,
                           loggedIn: accounts.gemini?.loggedIn, email: accounts.gemini?.email, loginScript: "agy-login")
        }
        .formStyle(.grouped)
        .task { await accounts.check() }
        // 브라우저에서 로그인하고 돌아온 경우를 반영한다.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await accounts.check() }
            if gemini.error != nil { Task { await gemini.refresh() } }
        }
    }
}

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--self-check") { return selfCheck() }
        // 이미 쓰던 사람에게는 가이드를 띄우지 않는다.
        let defaults = UserDefaults.standard
        let saved = Bundle.main.bundleIdentifier.flatMap(defaults.persistentDomain(forName:)) ?? [:]
        if !saved.isEmpty, saved[guideDoneKey] == nil, saved.keys.contains(where: { !$0.hasPrefix("NSStatusItem") }) {
            defaults.set(true, forKey: guideDoneKey)
        }
        UsageDockApp.main()
    }
}

struct UsageDockApp: App {
    @StateObject private var model = Model()
    @StateObject private var gemini = GeminiModel()
    @AppStorage(showClaudeKey) private var showsClaude = true
    @AppStorage(showGeminiKey) private var showsGemini = agyPath != nil
    @AppStorage("menuBarContent") private var menuBarContent = MenuBarContent.both

    var body: some Scene {
        MenuBarExtra { Panel(model: model, gemini: gemini) } label: {
            Image(nsImage: menuBarImage).task { if !setting(guideDoneKey, default: false) { Guide.show() } }
        }
            .menuBarExtraStyle(.window)
        Settings { SettingsView(gemini: gemini) }
    }

    private var menuBarImage: NSImage {
        func image(_ name: String, _ usage: Usage?, _ color: NSColor, _ warning: Bool) -> NSImage {
            barsImage(usage, color: color, now: model.now, warning: warning, description: describe(name, usage, warning: warning))
        }
        let claude = image("Claude", model.usage, claudeColor, model.error != nil)
        let other = image("Gemini", gemini.usage, geminiColor, gemini.error != nil)
        if !showsGemini { return claude }
        if !showsClaude { return other }
        switch menuBarContent {
        case .claude: return claude
        case .gemini: return other
        case .both: return joined([claude, other])
        }
    }
}

func selfCheck() {
    let event = #"{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.41,"resetsAt":1798380000},"seven_day":{"utilization":0.19,"resetsAt":1798642800}}}}"#
    let five = Window(percent: 41, resetsAt: Date(timeIntervalSince1970: 1798380000))
    let both = Usage(fiveHour: five, sevenDay: Window(percent: 19, resetsAt: Date(timeIntervalSince1970: 1798642800)))
    let failed = #"{"type":"result","is_error":true,"result":"Limit reached"}"#
    let auth = #"{"type":"result","is_error":true,"result":"Failed to authenticate: OAuth session expired"}"#
    let onlyFive = #"{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.41,"resetsAt":1798380000}}}}"#
    func errorText(_ s: String) -> String {
        do { _ = try parseUsage(s); return "" } catch { return error.localizedDescription }
    }
    precondition((try? parseUsage("not json\n" + event)) == both)
    precondition((try? parseUsage(event + "\n" + failed)) == both)
    precondition((try? parseUsage(onlyFive)) == Usage(fiveHour: five, sevenDay: nil))
    precondition(errorText(auth).contains("로그인 필요함"))
    precondition(errorText(failed).contains("Limit reached"))
    precondition(!errorText("").isEmpty)

    let report = #"{"type":"assistant","usage_report":{"rate_limits":{"limits":[{"kind":"session","percent":41,"resets_at":"2026-12-27T14:00:00+00:00"},{"kind":"weekly_all","percent":19,"resets_at":"2026-12-30T15:00:00.123+00:00"}]}}}"#
    let parsed = parseUsageReport("not json\n" + report)
    precondition(parsed?.fiveHour == five)
    precondition(parsed?.sevenDay?.percent == 19 && parsed?.sevenDay?.resetsAt != nil)
    let unused = #"{"usage_report":{"rate_limits":{"limits":[{"kind":"session","percent":0,"resets_at":null}]}}}"#
    precondition(parseUsageReport(unused) == Usage(fiveHour: Window(percent: 0, resetsAt: nil), sevenDay: nil))
    precondition(parseUsageReport(#"{"usage_report":{"rate_limits":null}}"#) == nil)
    precondition(parseUsageReport(event) == nil)
    precondition(refreshInterval(inUse: true) == .seconds(60))
    precondition(refreshInterval(inUse: false) == .seconds(1800))
    precondition(isInTerminal("claude", psOutput: "??  /sbin/launchd\nttys000  /Users/me/.local/bin/claude --resume"))
    precondition(isInTerminal("claude", psOutput: "ttys001 claude"))
    precondition(!isInTerminal("claude", psOutput: "??  /Users/me/.local/bin/claude -p /usage\nttys000 vim claude\nttys000 -zsh"))
    let now = Date()
    func ended(_ reset: Date?, week: Int = 20) -> Usage {
        Usage(fiveHour: Window(percent: 0, resetsAt: reset), sevenDay: Window(percent: week, resetsAt: nil))
    }
    let past = now.addingTimeInterval(-1), soon = now.addingTimeInterval(3600)
    precondition(shouldStartWindow(ended(past), now: now, startedUntil: nil, lastTry: nil))
    precondition(shouldStartWindow(ended(nil), now: now, startedUntil: past, lastTry: nil))
    precondition(!shouldStartWindow(ended(soon), now: now, startedUntil: nil, lastTry: nil))
    precondition(!shouldStartWindow(ended(nil), now: now, startedUntil: soon, lastTry: nil))
    precondition(!shouldStartWindow(ended(nil), now: now, startedUntil: nil, lastTry: past))
    precondition(!shouldStartWindow(ended(past, week: 100), now: now, startedUntil: nil, lastTry: nil))
    precondition(fillReset(ended(nil), startedUntil: soon, now: now) == ended(soon))
    precondition(fillReset(ended(nil), startedUntil: past, now: now) == ended(nil))
    precondition(fillReset(ended(past), startedUntil: soon, now: now) == ended(past))
    precondition(usageColor(70, claudeColor) == claudeColor && usageColor(71, claudeColor) == warningYellow)
    precondition(usageColor(90, geminiColor) == warningYellow && usageColor(91, geminiColor) == .systemRed)
    func elapsed(_ hoursLeft: Double) -> Double {
        elapsedFraction(Window(percent: 0, resetsAt: now.addingTimeInterval(hoursLeft * 3600)), now: now)
    }
    precondition(elapsed(5) == 0 && abs(elapsed(2.5) - 0.5) < 1e-9 && elapsed(-1) == 1)
    let throttled = #"{"usage_report":{"rate_limits":{"limits":null}}}"#
    precondition(isThrottled(throttled) && !isThrottled(report) && !isThrottled(auth))
    let account = try? JSONDecoder().decode(Account.self, from: Data(#"{"loggedIn":true}"#.utf8))
    precondition(account?.loggedIn == true && account?.email == nil)
    let agy = #"{"command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":1,"reset_time":"2027-01-03T15:05:27Z"},{"id":"gemini-5h","remaining_fraction":0.59,"reset_time":"2026-12-27T14:00:00Z"}]},{"buckets":[{"id":"3p-5h","remaining_fraction":0.1}]}]}}}"#
    precondition(parseGemini(agy) == Usage(fiveHour: five, sevenDay: Window(percent: 0, resetsAt: nil)))
    precondition(parseGemini("Please sign in") == nil && parseGemini("{}") == nil)
    precondition(parseGeminiAccount("Signed in as me@example.com (Google OAuth).\n") == "me@example.com")
    precondition(parseGeminiAccount("Not signed in.") == nil)
    print("self-check OK")
}
