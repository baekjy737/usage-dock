import ServiceManagement
import SwiftUI

/// Claude 앱이나 터미널의 Claude Code가 켜져 있으면 1분, 아니면 30분마다 갱신한다.
func refreshInterval(claudeInUse: Bool) -> Duration { claudeInUse ? .seconds(60) : .seconds(30 * 60) }
let claudeBundleID = "com.anthropic.claudefordesktop"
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

    static let throttled = UsageError("요청 제한됨. 5분 뒤 재시도함")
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

func isClaudeInUse() -> Bool {
    if !NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).isEmpty { return true }
    let ps = Process()
    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
    ps.arguments = ["-xo", "tty=,args="]
    let stdout = Pipe()
    ps.standardOutput = stdout
    guard (try? ps.run()) != nil else { return false }
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    ps.waitUntilExit()
    return hasClaudeInTerminal(String(decoding: data, as: UTF8.self))
}

/// 터미널에 붙은 claude만 센다. 이 앱이 부르는 claude는 터미널이 없어(??) 빠진다.
func hasClaudeInTerminal(_ psOutput: String) -> Bool {
    psOutput.split(separator: "\n").contains { line in
        let fields = line.split(separator: " ")
        return fields.count >= 2 && fields[0] != "??" && fields[1].split(separator: "/").last == "claude"
    }
}

func runPrompt(_ arguments: [String]) throws -> String {
    try runClaude(arguments + ["--safe-mode", "--no-session-persistence", "--output-format", "stream-json", "--verbose"])
}

func runClaude(_ arguments: [String]) throws -> String {
    let home = NSHomeDirectory()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: home + "/.local/bin/claude")
    process.arguments = arguments
    // 앱을 띄운 쪽의 CLAUDE_*/ANTHROPIC_* 변수가 섞이지 않게 필요한 것만 넘긴다.
    process.environment = ["HOME": home, "USER": NSUserName(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    process.currentDirectoryURL = FileManager.default.temporaryDirectory
    let stdout = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch {
        throw UsageError("Claude Code 실행 못 함 (~/.local/bin/claude)")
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
    private var keepsWindow: Bool { UserDefaults.standard.object(forKey: keepWindowKey) as? Bool ?? true }

    init() {
        Task {
            var last: ContinuousClock.Instant?
            while true {
                let claudeInUse = await Task.detached { isClaudeInUse() }.value
                let now = ContinuousClock.now
                // 구간이 끝났으면 30분을 기다리지 않고 확인해 새 구간을 시작한다.
                let windowEnded = keepsWindow && (usage?.fiveHour?.resetsAt).map { $0 <= Date() } ?? false
                if Date() >= pausedUntil, last.map({ now - $0 >= refreshInterval(claudeInUse: claudeInUse || windowEnded) }) ?? true {
                    last = now
                    await refresh(mayUseTokens: !claudeInUse && !windowEnded) // 1분 간격일 때는 토큰을 쓰지 않는다.
                }
                if Date().timeIntervalSince(self.now) >= 60 { self.now = Date() }
                try? await Task.sleep(for: .seconds(10)) // Claude를 켜면 곧 1분 간격으로 바뀌도록 자주 확인한다.
            }
        }
    }

    func refresh(mayUseTokens: Bool) async {
        guard !loading else { return }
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

    var title: String {
        func text(_ w: Window?) -> String { w.map { "\($0.percent)%" } ?? "–" }
        return (error == nil ? "" : "⚠︎ ") + "5시간 \(text(usage?.fiveHour)) · 주간 \(text(usage?.sevenDay))"
    }
}

let warningYellow = NSColor(srgbRed: 0xFF / 255, green: 0xC1 / 255, blue: 0x07 / 255, alpha: 1) // Claude Code의 경고색

/// 70%를 넘으면 노랑, 90%를 넘으면 빨강.
func usageColor(_ percent: Int) -> NSColor {
    percent > 90 ? .systemRed : percent > 70 ? warningYellow : .controlAccentColor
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
func barsImage(_ usage: Usage?, now: Date, warning: Bool, description: String) -> NSImage {
    let rows = [(11.0, usage?.fiveHour), (1.0, usage?.sevenDay)].map { y, window in
        (y: y, used: Double(min(max(window?.percent ?? 0, 0), 100)) / 100,
         color: usageColor(window?.percent ?? 0), text: window.map { "\($0.percent)%" } ?? "–")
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

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name)
                Spacer()
                Text(window.map { "\($0.percent)%" } ?? "–").monospacedDigit()
            }
            .font(.headline)
            ProgressView(value: Double(min(max(window?.percent ?? 0, 0), 100)), total: 100)
                .tint(Color(nsColor: usageColor(window?.percent ?? 0)))
                .accessibilityLabel(name)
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
    let image = Bundle.main.image(forResource: "ClaudeLogo") ?? NSImage()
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
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            WindowRow(name: "5시간 한도", window: model.usage?.fiveHour)
            WindowRow(name: "주간 한도", window: model.usage?.sevenDay)
            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = model.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            Divider()
            Text("마지막 갱신 \(model.updatedAt?.formatted(korean) ?? "–")")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                IconButton("Claude 앱 열기") { dismiss(); openClaudeApp() } icon: {
                    // 원본 그림에 여백이 있어 다른 아이콘과 크기가 맞도록 키운다.
                    Image(nsImage: claudeLogo).resizable().frame(width: 24, height: 24)
                }
                IconButton("터미널에서 Claude Code 열기") { dismiss(); openInTerminal("claude-code") } icon: {
                    Image(systemName: "terminal")
                }
                Spacer()
                IconButton(model.loading ? "갱신 중" : "새로고침") { Task { await model.refresh(mayUseTokens: true) } } icon: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.loading)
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
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab.animation()) { // 탭마다 다른 높이로 창이 부드럽게 바뀐다.
            GeneralSettingsView().tabItem { Label("일반", systemImage: "gear") }.tag(0)
            AccountSettingsView().tabItem { Label("계정", systemImage: "person.crop.circle") }.tag(1)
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
    @State private var status = SMAppService.mainApp.status
    @State private var error: String?
    @AppStorage(keepWindowKey) private var keepsWindow = true

    var body: some View {
        Form {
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
            Section {
                Toggle("초기화되면 새 5시간 바로 시작", isOn: $keepsWindow)
            } header: {
                Text("5시간 한도")
            } footer: {
                Text("Haiku를 사용하여 메시지 전송, 약 600토큰 소모")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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
        }
        .formStyle(.grouped)
    }
}

struct Account: Decodable {
    let loggedIn: Bool
    let email: String?
    let subscriptionType: String?
    let loginExpiresAt: String?

    var expiry: Date? {
        loginExpiresAt.flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
    }
}

struct AccountSettingsView: View {
    @State private var account: Account?
    @State private var checking = true

    var body: some View {
        Form {
            Section {
                LabeledContent("상태") {
                    if checking && account == nil {
                        Text("확인 중")
                    } else if let account {
                        Label(account.loggedIn ? "로그인됨" : "로그아웃됨",
                              systemImage: account.loggedIn ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(account.loggedIn ? .green : .red)
                    } else {
                        Text("확인 못 함").foregroundStyle(.red)
                    }
                }
                if let account, account.loggedIn {
                    if let email = account.email { LabeledContent("계정", value: email) }
                    if let plan = account.subscriptionType { LabeledContent("요금제", value: plan.capitalized) }
                    if let expiry = account.expiry { LabeledContent("로그인 만료", value: expiry.formatted(korean)) }
                }
                LabeledContent("Claude Code") {
                    Button(account?.loggedIn == true ? "다시 로그인…" : "로그인…") { openInTerminal("claude-login") }
                }
            } footer: {
                Text("터미널과 브라우저 열림").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await check() }
        // 브라우저에서 로그인하고 돌아온 경우를 반영한다.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await check() }
        }
    }

    private func check() async {
        checking = true
        let latest = await Task.detached {
            try? JSONDecoder().decode(Account.self, from: Data(runClaude(["auth", "status"]).utf8))
        }.value
        withAnimation {
            account = latest
            checking = false
        }
    }
}

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--self-check") { selfCheck() } else { UsageDockApp.main() }
    }
}

struct UsageDockApp: App {
    @StateObject private var model = Model()

    var body: some Scene {
        MenuBarExtra { Panel(model: model) } label: {
            Image(nsImage: barsImage(model.usage, now: model.now, warning: model.error != nil, description: model.title))
        }
            .menuBarExtraStyle(.window)
        Settings { SettingsView() }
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
    precondition(refreshInterval(claudeInUse: true) == .seconds(60))
    precondition(refreshInterval(claudeInUse: false) == .seconds(1800))
    precondition(hasClaudeInTerminal("??  /sbin/launchd\nttys000  /Users/me/.local/bin/claude --resume"))
    precondition(hasClaudeInTerminal("ttys001 claude"))
    precondition(!hasClaudeInTerminal("??  /Users/me/.local/bin/claude -p /usage\nttys000 vim claude\nttys000 -zsh"))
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
    precondition(usageColor(70) == .controlAccentColor && usageColor(71) == warningYellow)
    precondition(usageColor(90) == warningYellow && usageColor(91) == .systemRed)
    func elapsed(_ hoursLeft: Double) -> Double {
        elapsedFraction(Window(percent: 0, resetsAt: now.addingTimeInterval(hoursLeft * 3600)), now: now)
    }
    precondition(elapsed(5) == 0 && abs(elapsed(2.5) - 0.5) < 1e-9 && elapsed(-1) == 1)
    let throttled = #"{"usage_report":{"rate_limits":{"limits":null}}}"#
    precondition(isThrottled(throttled) && !isThrottled(report) && !isThrottled(auth))
    let account = try? JSONDecoder().decode(Account.self, from: Data(#"{"loggedIn":true,"loginExpiresAt":"2027-01-23T19:42:55.643Z"}"#.utf8))
    precondition(account?.loggedIn == true && account?.expiry != nil && account?.email == nil)
    print("self-check OK")
}
