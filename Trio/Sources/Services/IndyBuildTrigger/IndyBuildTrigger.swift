import Combine
import Foundation
import SwiftUI
import Swinject
import UserNotifications

// dev-Indy addition: starts the fork's "4. Build Trio" GitHub workflow once a day from the app.
//
// GitHub disables build workflows in forks that have a schedule, so the workflow has none. Trio runs
// all day and wakes for every CGM reading. Once a day, inside a chosen window, this uses Trio's own
// dev version check (AppVersionChecker, cached 24 h): if upstream dev is newer than this build it
// sends a workflow_dispatch with run_type "weekly" (sync, then build). If not, but this TestFlight
// build expires within 14 days, it sends "manual" (always build). Otherwise it sends nothing.
//
// It never touches dosing: it only reads the time, sends one small HTTPS request and records the
// result. It holds no background task, so iOS suspending the app mid-request just fails that attempt;
// the next CGM reading retries. Settings live in UserDefaults and the token in the Keychain.
// Started from IndyOverrideAutomation.start; its settings screen hangs off Settings via one line.

enum IndyBuildRunType: String {
    /// Sync upstream, build only if there are new commits, the head is unbuilt, or a monthly build is due.
    case weekly
    /// Always build.
    case manual
}

final class IndyBuildTrigger {
    static let shared = IndyBuildTrigger()

    enum Outcome {
        case sent
        case busy
        case failed(String)
    }

    static let defaultRepository = "jattinc/Trio"
    static let defaultBranch = "dev-Indy"
    /// 1 pm local: in Australia that is 9–10 pm US Eastern, when GitHub's macOS runners are free.
    static let defaultWindowStartHour = 13
    /// The daily trigger may go out from the window start until this long after it.
    static let windowLength: TimeInterval = 4 * 60 * 60
    private static let workflowFile = "build_trio.yml"
    /// Waits before each retry after a failed try (version check or request): 15, then 30, then 60 minutes.
    /// After the last retry fails it stops until the next day's window.
    private static let retryDelays: [TimeInterval] = [15 * 60, 30 * 60, 60 * 60]
    static var maxAttemptsPerDay: Int { retryDelays.count + 1 }
    /// Rebuild without upstream changes once the TestFlight build is this close to expiring.
    static let expiryMargin: TimeInterval = 14 * 24 * 60 * 60
    private static let tokenKey = "indy.buildTrigger.token"

    private enum Key {
        static let enabled = "indy.buildTrigger.enabled"
        static let repository = "indy.buildTrigger.repository"
        static let branch = "indy.buildTrigger.branch"
        static let windowStartHour = "indy.buildTrigger.windowStartHour"
        static let lastAttempt = "indy.buildTrigger.lastAttempt"
        static let lastSuccess = "indy.buildTrigger.lastSuccess"
        static let lastHandled = "indy.buildTrigger.lastHandled"
        static let lastResult = "indy.buildTrigger.lastResult"
        static let attemptWindow = "indy.buildTrigger.attemptWindow"
        static let attemptCount = "indy.buildTrigger.attemptCount"
    }

    private let defaults = UserDefaults.standard
    private let lock = NSLock()
    private var isStarted = false
    private var isSending = false
    private var subscriptions = Set<AnyCancellable>()

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    private init() {}

    // MARK: Settings

    var isEnabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    var repository: String {
        get { defaults.string(forKey: Key.repository) ?? Self.defaultRepository }
        set {
            let value = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(value.isEmpty ? nil : value, forKey: Key.repository)
        }
    }

    var branch: String {
        get { defaults.string(forKey: Key.branch) ?? Self.defaultBranch }
        set {
            let value = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(value.isEmpty ? nil : value, forKey: Key.branch)
        }
    }

    var windowStartHour: Int {
        get { defaults.object(forKey: Key.windowStartHour) as? Int ?? Self.defaultWindowStartHour }
        set { defaults.set(min(max(newValue, 0), 23), forKey: Key.windowStartHour) }
    }

    var lastAttempt: Date? { defaults.object(forKey: Key.lastAttempt) as? Date }
    var lastSuccess: Date? { defaults.object(forKey: Key.lastSuccess) as? Date }
    var lastResult: String? { defaults.string(forKey: Key.lastResult) }

    // MARK: Token

    private var keychain: Keychain? { TrioApp.resolver.resolve(Keychain.self) }

    private var token: String? {
        guard case let .success(data?)? = keychain?.getData(forKey: Self.tokenKey),
              let value = String(data: data, encoding: .utf8), !value.isEmpty
        else { return nil }
        return value
    }

    var hasToken: Bool { token != nil }

    func setToken(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            keychain?.removeObject(forKey: Self.tokenKey)
        } else {
            keychain?.setData(Data(trimmed.utf8), forKey: Self.tokenKey)
        }
    }

    // MARK: Schedule

    func start(resolver: Resolver) {
        lock.lock()
        defer { lock.unlock() }
        guard !isStarted else { return }
        isStarted = true

        resolver.resolve(GlucoseStorage.self)?.updatePublisher
            .throttle(for: .seconds(60), scheduler: DispatchQueue.global(qos: .utility), latest: false)
            .sink { [weak self] _ in
                Task { await self?.checkSchedule() }
            }
            .store(in: &subscriptions)
    }

    /// Start of today's trigger window if `now` falls inside it.
    func currentWindowStart(now: Date = Date()) -> Date? {
        guard let start = Calendar.current.date(bySettingHour: windowStartHour, minute: 0, second: 0, of: now),
              now >= start, now < start.addingTimeInterval(Self.windowLength)
        else { return nil }
        return start
    }

    private func checkSchedule(now: Date = Date()) async {
        guard isEnabled, hasToken, let windowStart = currentWindowStart(now: now) else { return }
        if let lastHandled = defaults.object(forKey: Key.lastHandled) as? Date, lastHandled >= windowStart { return }

        // At most `maxAttemptsPerDay` tries per window, with growing gaps; the count resets each window.
        if (defaults.object(forKey: Key.attemptWindow) as? Date) != windowStart {
            defaults.set(windowStart, forKey: Key.attemptWindow)
            defaults.set(0, forKey: Key.attemptCount)
        }
        let attempt = defaults.integer(forKey: Key.attemptCount) + 1
        guard attempt <= Self.maxAttemptsPerDay else { return }
        if attempt > 1, let lastAttempt, now.timeIntervalSince(lastAttempt) < Self.retryDelays[attempt - 2] {
            return
        }
        defaults.set(attempt, forKey: Key.attemptCount)
        defaults.set(now, forKey: Key.lastAttempt)

        let (latestDevVersion, isNewer) = await AppVersionChecker.shared.checkForNewDevVersion()
        let runType: IndyBuildRunType
        if isNewer {
            runType = .weekly
        } else if let expiry = BuildDetails.shared.calculateExpirationDate(),
                  expiry.timeIntervalSince(now) < Self.expiryMargin
        {
            runType = .manual
        } else if let latestDevVersion {
            defaults.set(now, forKey: Key.lastHandled)
            defaults.set("Up to date with upstream dev \(latestDevVersion); nothing to build.", forKey: Key.lastResult)
            debug(.lifecycle, "Indy build trigger: up to date with upstream dev \(latestDevVersion)")
            return
        } else {
            recordFailure("Could not check the upstream version (no network?).", attempt: attempt)
            return
        }

        switch await send(runType) {
        case .sent:
            defaults.set(now, forKey: Key.lastHandled)
        case .busy:
            // Someone tapped a button at the same moment; this try does not count.
            defaults.set(attempt - 1, forKey: Key.attemptCount)
        case let .failed(reason):
            recordFailure(reason, attempt: attempt)
        }
    }

    /// Notes a failed try; after the last one of the day, stops and notifies once.
    private func recordFailure(_ reason: String, attempt: Int) {
        if attempt < Self.maxAttemptsPerDay {
            let minutes = Int(Self.retryDelays[attempt - 1] / 60)
            defaults.set(
                "\(reason) Try \(attempt) of \(Self.maxAttemptsPerDay); retrying in \(minutes) minutes.",
                forKey: Key.lastResult
            )
        } else {
            defaults.set(
                "\(reason) Gave up after \(Self.maxAttemptsPerDay) tries; will try again tomorrow.",
                forKey: Key.lastResult
            )
            notifyFailure("\(reason) Gave up after \(Self.maxAttemptsPerDay) tries; Trio will try again tomorrow.")
        }
    }

    // MARK: Request

    /// Sends one workflow_dispatch to GitHub and records the result.
    @discardableResult func send(_ runType: IndyBuildRunType) async -> Outcome {
        let alreadySending = lock.withLock { () -> Bool in
            if isSending { return true }
            isSending = true
            return false
        }
        if alreadySending { return .busy }
        defer { lock.withLock { isSending = false } }

        let now = Date()
        defaults.set(now, forKey: Key.lastAttempt)
        let outcome = await performRequest(runType)

        switch outcome {
        case .sent:
            defaults.set(now, forKey: Key.lastSuccess)
            let what = runType == .weekly ? "check for updates" : "build"
            defaults.set("GitHub accepted the request (\(what)).", forKey: Key.lastResult)
            debug(.lifecycle, "Indy build trigger: started the \(runType.rawValue) build workflow")
        case .busy:
            break
        case let .failed(reason):
            defaults.set(reason, forKey: Key.lastResult)
            debug(.lifecycle, "Indy build trigger failed: \(reason)")
        }
        return outcome
    }

    private func performRequest(_ runType: IndyBuildRunType) async -> Outcome {
        guard let token else { return .failed("No GitHub token saved.") }
        guard let url = URL(
            string: "https://api.github.com/repos/\(repository)/actions/workflows/\(Self.workflowFile)/dispatches"
        ) else { return .failed("The repository name is not valid.") }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["ref": branch, "inputs": ["run_type": runType.rawValue]]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed("No response from GitHub.") }
            if (200 ..< 300).contains(http.statusCode) { return .sent }

            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
            switch http.statusCode {
            case 401:
                return .failed("GitHub rejected the token (expired or wrong). Create a new one and save it.")
            case 404:
                return .failed("Repository or workflow not found, or the token has no access to it.")
            default:
                return .failed("GitHub error \(http.statusCode): \(message ?? "no details")")
            }
        } catch {
            return .failed("Could not reach GitHub: \(error.localizedDescription)")
        }
    }

    private func notifyFailure(_ reason: String) {
        let content = UNMutableNotificationContent()
        content.title = "Daily Trio build was not started"
        content.body = reason
        let request = UNNotificationRequest(identifier: "indy.buildTrigger.failure", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                debug(.lifecycle, "Indy build trigger notification failed: \(error)")
            }
        }
    }
}

// MARK: - Settings UI

/// Added to the Settings root with one line.
struct IndyBuildTriggerSettingsSection: View {
    var body: some View {
        Section(header: Text("dev-Indy")) {
            NavigationLink(destination: IndyBuildTriggerView()) {
                Text("Daily Build Trigger")
            }
        }
        .listRowBackground(Color.chart)
    }
}

struct IndyBuildTriggerView: View {
    private let trigger = IndyBuildTrigger.shared

    @State private var isEnabled = IndyBuildTrigger.shared.isEnabled
    @State private var windowStartHour = IndyBuildTrigger.shared.windowStartHour
    @State private var repository = IndyBuildTrigger.shared.repository
    @State private var branch = IndyBuildTrigger.shared.branch
    @State private var hasToken = IndyBuildTrigger.shared.hasToken
    @State private var tokenInput = ""
    @State private var lastAttempt = IndyBuildTrigger.shared.lastAttempt
    @State private var lastResult = IndyBuildTrigger.shared.lastResult
    @State private var isSending = false

    var body: some View {
        List {
            Section(
                footer: Text(
                    "Once a day in this window, Trio checks whether upstream dev has a newer version than this build. If it does, Trio asks GitHub to sync and build. If not, it builds anyway when this TestFlight build expires within 14 days. Times between 1 pm and 8 pm in Australia fall in the US evening, when GitHub's build computers are free."
                )
            ) {
                Toggle("Trigger Daily Build", isOn: $isEnabled)
                    .onChange(of: isEnabled) { _, newValue in trigger.isEnabled = newValue }

                Picker("Window", selection: $windowStartHour) {
                    ForEach(0 ..< 24, id: \.self) { hour in
                        Text(windowLabel(startHour: hour)).tag(hour)
                    }
                }
                .onChange(of: windowStartHour) { _, newValue in trigger.windowStartHour = newValue }
            }
            .listRowBackground(Color.chart)

            Section(
                header: Text("GitHub"),
                footer: Text(
                    "Use a fine-grained token limited to this repository, with Actions: Read and write. It is kept in the iPhone's Keychain and only sent to api.github.com."
                )
            ) {
                if hasToken {
                    HStack {
                        Text("Token")
                        Spacer()
                        Text("Saved").foregroundColor(.secondary)
                    }
                    Button("Remove Token", role: .destructive) {
                        trigger.setToken("")
                        hasToken = trigger.hasToken
                    }
                } else {
                    SecureField("Paste token", text: $tokenInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save Token") {
                        trigger.setToken(tokenInput)
                        tokenInput = ""
                        hasToken = trigger.hasToken
                    }
                    .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HStack {
                    Text("Repository")
                    TextField(IndyBuildTrigger.defaultRepository, text: $repository)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { trigger.repository = repository }
                }
                HStack {
                    Text("Branch")
                    TextField(IndyBuildTrigger.defaultBranch, text: $branch)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { trigger.branch = branch }
                }
            }
            .listRowBackground(Color.chart)

            Section(header: Text("Status")) {
                HStack {
                    Text("Last Request")
                    Spacer()
                    Text(lastAttempt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never")
                        .foregroundColor(.secondary)
                }
                if let lastResult {
                    Text(lastResult)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Button("Check for Updates Now") { sendNow(.weekly) }
                    .disabled(!hasToken || isSending)
                Button("Build Now") { sendNow(.manual) }
                    .disabled(!hasToken || isSending)
            }
            .listRowBackground(Color.chart)
        }
        .navigationTitle("Daily Build Trigger")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            trigger.repository = repository
            trigger.branch = branch
        }
    }

    private func sendNow(_ runType: IndyBuildRunType) {
        trigger.repository = repository
        trigger.branch = branch
        isSending = true
        Task { @MainActor in
            await trigger.send(runType)
            lastAttempt = trigger.lastAttempt
            lastResult = trigger.lastResult
            isSending = false
        }
    }

    private func windowLabel(startHour: Int) -> String {
        let calendar = Calendar.current
        guard let start = calendar.date(bySettingHour: startHour, minute: 0, second: 0, of: Date()) else {
            return "\(startHour):00"
        }
        let end = start.addingTimeInterval(IndyBuildTrigger.windowLength)
        return "\(start.formatted(date: .omitted, time: .shortened)) – \(end.formatted(date: .omitted, time: .shortened))"
    }
}
