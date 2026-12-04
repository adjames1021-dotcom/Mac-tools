import SwiftUI
#if canImport(FoundationModels) && !LITE
import FoundationModels
#endif

// MARK: - Apple Intelligence

/// Apple Intelligence's on-device model (the Foundation Models framework, macOS 26 or later).
///
/// It's free, private and needs no API key, but it's small: it can read about 4,000 tokens (input and answer
/// together). That's far too little for a sync, which reads whole school pages, so syncing still uses Claude or
/// ChatGPT. School To-Do uses Apple Intelligence for short jobs on the list you already have.
///
/// MacTools still opens on older macOS: the framework is weak-linked (see build.sh) and only touched after an
/// `#available` check. Built with an SDK older than macOS 26, the feature is left out and `status` is `.notBuilt`.
enum AppleIntelligence {
    enum Status: Equatable {
        case ready
        case unavailable(String)
        case notBuilt

        var isReady: Bool { self == .ready }

        /// Why it can't be used, for help text.
        var reason: String {
            switch self {
            case .ready: return ""
            case .unavailable(let why): return why
            case .notBuilt: return "This copy of MacTools was built without Apple Intelligence. Update the Command Line Tools to the macOS 26 version or later, then rebuild."
            }
        }
    }

    static var status: Status {
        #if canImport(FoundationModels) && !LITE
        if #available(macOS 26.0, *) { return OnDeviceModel.status }
        return .unavailable("Apple Intelligence needs macOS 26 (Tahoe) or later.")
        #else
        return .notBuilt
        #endif
    }

    /// Asks the on-device model once and returns its answer.
    static func respond(instructions: String, prompt: String) async throws -> String {
        #if canImport(FoundationModels) && !LITE
        if #available(macOS 26.0, *) {
            return try await OnDeviceModel.respond(instructions: instructions, prompt: prompt)
        }
        #endif
        throw AppleIntelligenceError(message: status.reason)
    }

    /// A friendly message for an error from the model. Matched by name so it works with every macOS 26+ SDK
    /// (newer SDKs renamed some of these errors).
    static func message(for error: Error) -> String {
        if let error = error as? AppleIntelligenceError { return error.message }
        let name = String(describing: error)
        if name.contains("ContextWindow") || name.contains("contextSize") {
            return "That was too much for Apple Intelligence to read at once. Hide some items or search to narrow the list, then try again."
        }
        if name.contains("guardrail") || name.contains("refusal") {
            return "Apple Intelligence declined to answer this one. Try again, or rephrase the assignment's title or notes."
        }
        if name.contains("assetsUnavailable") {
            return "Apple Intelligence is still getting ready on this Mac. Try again in a few minutes."
        }
        if name.contains("unsupportedLanguageOrLocale") {
            return "Apple Intelligence doesn't support your Mac's language for this yet."
        }
        if name.contains("rateLimited") || name.contains("concurrentRequests") {
            return "Apple Intelligence is busy right now. Try again in a moment."
        }
        return "Apple Intelligence couldn't answer: \(error.localizedDescription)"
    }
}

struct AppleIntelligenceError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

#if canImport(FoundationModels) && !LITE
@available(macOS 26.0, *)
private enum OnDeviceModel {
    static var status: AppleIntelligence.Status {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .ready
        case .unavailable(.deviceNotEligible):
            return .unavailable("This Mac can't run Apple Intelligence. It needs a Mac with Apple silicon.")
        case .unavailable(.appleIntelligenceNotEnabled):
            return .unavailable("Turn on Apple Intelligence in System Settings ▸ Apple Intelligence & Siri.")
        case .unavailable(.modelNotReady):
            return .unavailable("Apple Intelligence is still downloading. Try again in a few minutes.")
        case .unavailable:
            return .unavailable("Apple Intelligence isn't available right now.")
        @unknown default:
            return .unavailable("Apple Intelligence isn't available right now.")
        }
    }

    static func respond(instructions: String, prompt: String) async throws -> String {
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(to: prompt)
        return response.content
    }
}
#endif

// MARK: - School To-Do helpers

/// "Plan My Day" and "Help Me Start" in School To-Do, answered by Apple Intelligence on this Mac.
final class SchoolAssistant: ObservableObject {
    static let shared = SchoolAssistant()

    @Published private(set) var plan = ""
    @Published private(set) var planError = ""
    @Published private(set) var planning = false
    @Published var showPlan = false
    /// The item "Help Me Start" is open for.
    @Published var helpItem: SchoolItem?

    private var planTask: Task<Void, Never>?

    /// The on-device model reads about 4,000 tokens; this many items (one short line each) leaves room for the answer.
    private static let maxPlanItems = 40

    var status: AppleIntelligence.Status { AppleIntelligence.status }

    // MARK: Plan My Day

    func planMyDay() {
        let planner = SchoolPlanner.shared
        let missing = planner.items(.missing)
        let todo = planner.items(.todo).sorted { a, b in
            switch (a.dueDate, b.dueDate) {
            case let (x?, y?): return x != y ? x < y : a.impact.rank > b.impact.rank
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.impact.rank > b.impact.rank
            }
        }
        showPlan = true
        plan = ""
        planError = ""
        guard !missing.isEmpty || !todo.isEmpty else {
            planError = "Nothing to plan – your To-Do and Missing lists are empty."
            return
        }
        let chosenMissing = Array(missing.prefix(Self.maxPlanItems))
        let chosenTodo = Array(todo.prefix(max(0, Self.maxPlanItems - chosenMissing.count)))
        let left = missing.count + todo.count - chosenMissing.count - chosenTodo.count

        var prompt = "Right now it's \(Self.now()).\n"
        if !chosenMissing.isEmpty {
            prompt += "\nMISSING (past due, not turned in):\n" + chosenMissing.map(Self.line).joined(separator: "\n") + "\n"
        }
        if !chosenTodo.isEmpty {
            prompt += "\nTO DO:\n" + chosenTodo.map(Self.line).joined(separator: "\n") + "\n"
        }
        if left > 0 { prompt += "\n(\(left) more items due later are not listed.)\n" }

        planning = true
        planTask?.cancel()
        planTask = Task { @MainActor [weak self] in
            do {
                let answer = try await AppleIntelligence.respond(instructions: Self.planInstructions, prompt: prompt)
                guard !Task.isCancelled else { return }
                self?.plan = answer.trimmed
            } catch {
                guard !Task.isCancelled else { return }
                self?.planError = AppleIntelligence.message(for: error)
            }
            self?.planning = false
        }
    }

    func closePlan() {
        planTask?.cancel()
        planTask = nil
        planning = false
        showPlan = false
    }

    private static let planInstructions = """
    You are a friendly, practical study coach for a student. You get the student's unfinished schoolwork, \
    one item per line: class, title, when it's due, how much it counts toward the grade, and sometimes points or notes.

    Write a plan for what to work on today:
    - Put missing work first when it is worth doing, then work due soonest, then work that counts the most.
    - At most 5 numbered steps. Each step is one line: the class and assignment, what to do, and a rough time like "(30 min)".
    - Keep the whole day realistic, about 2 to 3 hours of work in total.
    - If something big is due in the next few days, add a step to start on it early.
    - End with one short, encouraging sentence.
    Only mention assignments from the list. Never invent assignments, dates or details. \
    Plain text only: no headings and no tables. You may use **bold** for assignment names.
    """

    // MARK: Help Me Start

    func helpMeStart(_ item: SchoolItem) async throws -> String {
        var prompt = "Class: \(item.course.isEmpty ? "Unknown" : item.course)\n"
        prompt += "Assignment: \(item.title)\n"
        if !item.kind.isEmpty { prompt += "Kind of work: \(item.kind)\n" }
        prompt += "When: \(SchoolDates.describe(item)). Right now it's \(Self.now()).\n"
        prompt += "How much it counts: \(item.impact.title)" + (item.weight.isEmpty ? "" : " (\(item.weight))") + "\n"
        if !item.points.isEmpty { prompt += "Points: \(item.points)\n" }
        if !item.notes.isEmpty { prompt += "Notes: \(String(item.notes.prefix(400)))\n" }
        if item.status == .missing { prompt += "It's missing: past due and not turned in yet.\n" }
        let answer = try await AppleIntelligence.respond(instructions: Self.helpInstructions, prompt: prompt)
        return answer.trimmed
    }

    private static let helpInstructions = """
    You help a student get started on one piece of schoolwork.
    Give 3 to 6 short, concrete numbered steps to get it done, each with a rough time like "(20 min)". \
    Fit the steps to the kind of work: studying for a test or quiz, writing an essay, a lab report, a project, reading, homework.
    If it's due very soon or already missing, keep the plan short and say to turn in what they can and to ask the teacher about late work.
    Then give one tip for doing well on this kind of work.
    You can't see the assignment itself, so don't invent questions, page numbers, rubrics or requirements; \
    tell the student to check the instructions where that matters.
    Plain text only: no headings and no tables. You may use **bold** for key words.
    """

    // MARK: Formatting

    private static func line(_ item: SchoolItem) -> String {
        var parts = ["- \(item.course.isEmpty ? "Other" : item.course): \(item.title)", SchoolDates.describe(item)]
        parts.append(item.impact.title + (item.weight.isEmpty ? "" : " (\(item.weight))"))
        if !item.points.isEmpty { parts.append(item.points) }
        if !item.notes.isEmpty { parts.append(String(item.notes.prefix(80))) }
        return parts.joined(separator: " | ")
    }

    private static func now() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEEE, MMMM d 'at' h:mm a"
        return f.string(from: Date())
    }
}

/// Model text with **bold** shown as bold; falls back to the plain text.
struct AssistantText: View {
    let text: String

    var body: some View {
        let styled = (try? AttributedString(markdown: text,
                                            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        Text(styled)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The "Plan My Day" card shown above the list.
struct SchoolPlanCard: View {
    @ObservedObject private var assistant = SchoolAssistant.shared

    var body: some View {
        Card(title: "Plan My Day · Apple Intelligence", icon: "sparkles") {
            if assistant.planning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Apple Intelligence is planning your day…").foregroundStyle(.secondary)
                }
            } else if !assistant.planError.isEmpty {
                Label(assistant.planError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                AssistantText(text: assistant.plan)
            }
            HStack {
                Button("Plan Again") { assistant.planMyDay() }
                    .disabled(assistant.planning)
                if !assistant.plan.isEmpty && !assistant.planning {
                    CopyButton(text: assistant.plan)
                }
                Spacer()
                Text("Made on this Mac – nothing is sent anywhere.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Close") { assistant.closePlan() }
            }
        }
    }
}

/// "Help Me Start": steps for one assignment.
struct SchoolHelpSheet: View {
    let item: SchoolItem
    @Environment(\.dismiss) private var dismiss
    @State private var answer = ""
    @State private var error = ""
    @State private var working = true
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
                Text("Help Me Start").font(.title3.bold())
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.headline)
                Text([item.course, SchoolDates.describe(item)].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                Group {
                    if working {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Apple Intelligence is thinking…").foregroundStyle(.secondary)
                        }
                    } else if !error.isEmpty {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    } else {
                        AssistantText(text: answer)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .frame(minHeight: 220, maxHeight: 420)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
            HStack {
                Text("Made on this Mac by Apple Intelligence. It can't see the assignment itself, so check the instructions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Try Again") { attempt += 1 }
                    .disabled(working)
                if !answer.isEmpty && !working { CopyButton(text: answer) }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task(id: attempt) {
            working = true
            error = ""
            answer = ""
            do {
                answer = try await SchoolAssistant.shared.helpMeStart(item)
            } catch {
                if Task.isCancelled { return }
                self.error = AppleIntelligence.message(for: error)
            }
            working = false
        }
    }
}

/// Apple Intelligence status in School To-Do's Setup tab.
struct SchoolAppleIntelligenceCard: View {
    var body: some View {
        let status = AppleIntelligence.status
        Card(title: "Apple Intelligence", icon: "sparkles") {
            HStack(spacing: 6) {
                Image(systemName: status.isReady ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundColor(status.isReady ? .green : .orange)
                Text(status.isReady ? "Ready on this Mac." : status.reason)
            }
            .font(.callout)
            Text("Free and private – it runs on your Mac, with no API key. Use **Plan My Day** above your list for what to do first, or right-click an assignment ▸ **Help Me Start** for steps to get it done.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Syncing still needs Claude or ChatGPT: Apple's on-device model can only read a few pages of text at a time, and a sync reads your whole school sites.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
