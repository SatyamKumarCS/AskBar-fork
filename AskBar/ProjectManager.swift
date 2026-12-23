//
//  ProjectManager.swift
//  AskBar
//
//  "Explain your project" support. The candidate adds projects in Settings:
//   • a GitHub repo (public, or private with a token) — source files are
//     downloaded once and cached in Application Support;
//   • a local folder — e.g. the project they're asked to build during the
//     interview — re-read on every question so answers match the live code.
//
//  For each project the AI writes a one-time "project brief" (pitch, stack,
//  architecture, key files, challenges). For every question, the active
//  project's brief plus the files most relevant to that question are added
//  to the prompt, within a per-provider size budget (Groq's free tier allows
//  only ~8K tokens/minute, so its budget is much smaller). Questions that are
//  not about a project add nothing.
//
//  Project files live under Application Support/AskBar/Projects; the optional
//  GitHub token is kept in the Keychain next to the provider API keys.
//

import Foundation
import AppKit
import Combine

// MARK: - Models

nonisolated struct ProjectRecord: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case github, local }

    var id: UUID
    var kind: Kind
    var name: String
    /// GitHub URL or local folder path.
    var location: String
    var branch: String?
    var fileCount: Int
    var totalChars: Int
    var importedAt: Date?
    var brief: String
}

nonisolated struct ProjectFile: Codable, Sendable {
    let path: String
    let content: String
}

/// How much project text each request may carry, per provider.
nonisolated struct ProjectBudget: Sendable {
    /// Input for the one-time brief generation.
    let briefInputChars: Int
    /// Project context added to every question (brief + relevant files).
    let perQuestionChars: Int
    /// Cap per included file snippet.
    let perFileChars: Int

    static func forProvider(_ provider: AIProvider) -> ProjectBudget {
        switch provider {
        case .groq:
            // Free tier: 8,000 tokens per minute across all requests.
            return ProjectBudget(briefInputChars: 18_000, perQuestionChars: 7_000, perFileChars: 2_500)
        case .nvidia:
            return ProjectBudget(briefInputChars: 40_000, perQuestionChars: 14_000, perFileChars: 4_000)
        default:
            return ProjectBudget(briefInputChars: 120_000, perQuestionChars: 30_000, perFileChars: 8_000)
        }
    }
}

enum ProjectError: LocalizedError {
    case invalidGitHubURL
    case github(String)
    case emptyProject
    case folderMissing

    var errorDescription: String? {
        switch self {
        case .invalidGitHubURL: return "That doesn't look like a GitHub repo link (expected github.com/owner/repo)."
        case .github(let message): return message
        case .emptyProject: return "No readable source files found in this project."
        case .folderMissing: return "The project folder no longer exists."
        }
    }
}

// MARK: - Manager

@MainActor
final class ProjectManager: ObservableObject {
    static let shared = ProjectManager()
    static let githubTokenAccount = "githubToken"

    @Published private(set) var projects: [ProjectRecord] = []
    /// Projects turned on in Settings. Each question only gets the one(s) it's
    /// about (see `context(for:)`), so many can be active without bloating requests.
    @Published private(set) var activeProjectIDs: Set<UUID> = [] {
        didSet { UserDefaults.standard.set(activeProjectIDs.map(\.uuidString), forKey: activeKey) }
    }
    /// Progress / error text per project, shown in Settings.
    @Published private(set) var status: [UUID: String] = [:]
    @Published private(set) var busy: Set<UUID> = []
    @Published var lastAddError: String?

    private let activeKey = "activeProjectIDs"
    private var fileCache: [UUID: [ProjectFile]] = [:]

    private init() {
        projects = Self.loadIndex()
        let known = Set(projects.map(\.id))
        let active = Set((UserDefaults.standard.stringArray(forKey: activeKey) ?? []).compactMap(UUID.init))
        activeProjectIDs = active.intersection(known)
    }

    // MARK: GitHub token (Keychain)

    /// Read-only token for private repos; empty when none is saved.
    var githubToken: String {
        APIKeyStore.shared.keychain.read(account: Self.githubTokenAccount) ?? ""
    }

    func setGitHubToken(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains(where: { $0.isNewline }) {
            APIKeyStore.shared.keychain.delete(account: Self.githubTokenAccount)
        } else {
            APIKeyStore.shared.keychain.write(trimmed, account: Self.githubTokenAccount)
        }
    }

    var activeProjects: [ProjectRecord] {
        projects.filter { activeProjectIDs.contains($0.id) }
    }

    var isActive: Bool { !activeProjects.isEmpty }

    func isActive(_ id: UUID) -> Bool { activeProjectIDs.contains(id) }

    func toggleActive(_ id: UUID) {
        if activeProjectIDs.contains(id) { activeProjectIDs.remove(id) } else { activeProjectIDs.insert(id) }
    }

    // MARK: Add / refresh / remove

    func addGitHub(_ urlString: String) async {
        guard let repo = GitHubRepo(urlString) else {
            lastAddError = ProjectError.invalidGitHubURL.localizedDescription
            return
        }
        lastAddError = nil
        let record = ProjectRecord(id: UUID(), kind: .github, name: "\(repo.owner)/\(repo.name)",
                                   location: "https://github.com/\(repo.owner)/\(repo.name)",
                                   branch: repo.branch, fileCount: 0, totalChars: 0,
                                   importedAt: nil, brief: "")
        projects.append(record)
        activeProjectIDs.insert(record.id)
        saveIndex()
        await importGitHub(record)
    }

    func addLocalFolder(_ url: URL) async {
        lastAddError = nil
        let record = ProjectRecord(id: UUID(), kind: .local, name: url.lastPathComponent,
                                   location: url.path, branch: nil, fileCount: 0, totalChars: 0,
                                   importedAt: nil, brief: "")
        projects.append(record)
        activeProjectIDs.insert(record.id)
        saveIndex()
        await rescanLocal(record.id)
    }

    func refresh(_ id: UUID) async {
        guard let record = projects.first(where: { $0.id == id }) else { return }
        switch record.kind {
        case .github: await importGitHub(record)
        case .local: await rescanLocal(id)
        }
    }

    func remove(_ id: UUID) {
        projects.removeAll { $0.id == id }
        fileCache[id] = nil
        status[id] = nil
        try? FileManager.default.removeItem(at: Self.filesURL(for: id))
        activeProjectIDs.remove(id)
        saveIndex()
    }

    func openFolderPicker() {
        let panel = NSOpenPanel()
        panel.title = "Choose Project Folder"
        panel.prompt = "Add Project"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await self?.addLocalFolder(url) }
        }
    }

    // MARK: Brief

    /// One AI call that summarises the project for interview use. Stored with
    /// the project so "explain your project" answers stay fast and small.
    func generateBrief(_ id: UUID, provider: AIProvider) async {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        busy.insert(id)
        status[id] = "Writing project brief…"
        defer { busy.remove(id) }

        let record = projects[index]
        let files = await currentFiles(for: record)
        guard !files.isEmpty else {
            status[id] = ProjectError.emptyProject.localizedDescription
            return
        }
        let budget = ProjectBudget.forProvider(provider)
        let digest = Self.briefDigest(name: record.name, files: files, budget: budget.briefInputChars)

        let system = """
        You analyse a software project for the candidate who built it, so they can \
        explain it confidently in an interview. Be concrete and accurate: only state \
        what the code shows; mark guesses as "(likely)".
        """
        let prompt = """
        Write a project brief from the code below. Use these **bold** labels, plain text, \
        under 450 words total:
        **Pitch:** 2–3 sentences in first person ("I built …").
        **Problem & users:**
        **Tech stack:** each item with a few words on why it's used.
        **Architecture & data flow:** short numbered steps.
        **Key files:** up to 10 lines of `path` — responsibility.
        **Notable details:** algorithms, APIs, data model, auth, state management.
        **Challenges & trade-offs:** (likely) ones an interviewer would probe.
        **Next improvements:**

        \(digest)
        """
        do {
            let stream = try await AIServiceFactory.make(for: provider).send(prompt: prompt, systemPrompt: system)
            var brief = ""
            for try await chunk in stream { brief += chunk }
            guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
            projects[i].brief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
            saveIndex()
            status[id] = nil
        } catch {
            status[id] = "Brief failed: \(error.localizedDescription)"
        }
    }

    // MARK: Prompt context

    /// Context for one question: the active project's brief plus the files
    /// most relevant to `query`, within the provider's budget. Local folders
    /// are re-read so the answer reflects the code as it is right now.
    func context(for query: String, provider: AIProvider) async -> String {
        let actives = activeProjects
        guard !actives.isEmpty else { return "" }
        var loaded: [(ProjectRecord, [ProjectFile])] = []
        for record in actives {
            loaded.append((record, await currentFiles(for: record)))
        }
        let budget = ProjectBudget.forProvider(provider)
        let snapshot = loaded
        return await Task.detached(priority: .userInitiated) {
            Self.routedContext(projects: snapshot, query: query, budget: budget)
        }.value
    }

    /// Picks which active project(s) a question is about and builds context for
    /// just those:
    ///  • the question names a project ("…credit card default…") → that one;
    ///  • otherwise the project whose files/code best match the question (two if
    ///    it's a close call, sharing the budget);
    ///  • a generic question ("tell me about your projects") with several active →
    ///    a short overview of each (brief or file list);
    ///  • not about any project → nothing (no tokens spent).
    nonisolated static func routedContext(projects: [(ProjectRecord, [ProjectFile])],
                                          query: String, budget: ProjectBudget) -> String {
        let relevant = projects.filter { isProjectQuestion(query, record: $0.0, files: $0.1) }
        guard !relevant.isEmpty else { return "" }
        if relevant.count == 1 && projects.count == 1 {
            return questionContext(record: relevant[0].0, files: relevant[0].1, query: query, budget: budget)
        }

        var chosen = relevant.filter { mentionsName(query, record: $0.0) }
        if chosen.isEmpty {
            // Which project contains the question's words at all (as whole words
            // or code identifiers)? Words only one project has (e.g. a library
            // name) decide; words every project has barely count. Presence,
            // not frequency, so big codebases don't win on sheer size.
            let terms = queryTerms(query)
            let vocabularies = relevant.map { identifierTokens($0.1) }
            let allVocabularies = projects.count == relevant.count
                ? vocabularies : projects.map { identifierTokens($0.1) }
            let count = Double(allVocabularies.count)
            var weights: [String: Double] = [:]
            for term in terms {
                let df = allVocabularies.filter { $0.contains(term) }.count
                guard df > 0 else { continue }
                weights[term] = df == 1 ? 2.0 : log((count + 1) / (Double(df) + 0.5))
            }
            let scored = zip(relevant, vocabularies).map { project, vocabulary -> ((ProjectRecord, [ProjectFile]), Double) in
                (project, terms.reduce(0) { $0 + (vocabulary.contains($1) ? weights[$1] ?? 0 : 0) })
            }.sorted { $0.1 > $1.1 }
            if let top = scored.first, top.1 > 0 {
                // Close second (≥ half the top score) is included too: sending two
                // projects beats sending only the wrong one.
                chosen = scored.filter { $0.1 >= top.1 * 0.5 }.prefix(2).map(\.0)
            }
        }

        if chosen.isEmpty {
            // Generic project question: overview of every active project.
            let share = max(800, budget.perQuestionChars / max(1, projects.count))
            var out = "The candidate has \(projects.count) projects. If the question doesn't say which, " +
                      "answer about the most relevant one(s) or briefly cover each.\n"
            for (record, files) in projects {
                let summary = record.brief.isEmpty
                    ? "FILES: " + files.map(\.path).joined(separator: ", ")
                    : record.brief
                out += "\n=== PROJECT: \(record.name) ===\n\(summary.prefix(share))\n"
            }
            return out
        }

        let share = ProjectBudget(briefInputChars: budget.briefInputChars,
                                  perQuestionChars: budget.perQuestionChars / chosen.count,
                                  perFileChars: budget.perFileChars)
        return chosen.map { questionContext(record: $0.0, files: $0.1, query: query, budget: share) }
            .joined(separator: "\n\n")
    }

    /// Lower-cased words and identifier parts in a project's paths and code:
    /// "user_id" → user; "loadUserProfile" → load, user, profile.
    nonisolated static func identifierTokens(_ files: [ProjectFile]) -> Set<String> {
        var tokens = Set<String>()
        func add(_ text: String) {
            var current = ""
            var previousIsLower = false
            for scalar in text.unicodeScalars {
                let isLetterOrDigit = CharacterSet.alphanumerics.contains(scalar)
                let isUpper = CharacterSet.uppercaseLetters.contains(scalar)
                if !isLetterOrDigit || (isUpper && previousIsLower) {
                    if current.count >= 3 { tokens.insert(current.lowercased()) }
                    current = ""
                }
                if isLetterOrDigit { current.unicodeScalars.append(scalar) }
                previousIsLower = CharacterSet.lowercaseLetters.contains(scalar)
            }
            if current.count >= 3 { tokens.insert(current.lowercased()) }
        }
        for file in files {
            add(file.path)
            add(file.content)
        }
        return tokens
    }

    private nonisolated static let genericNameWords: Set<String> = [
        "project", "app", "the", "main", "master", "repo", "api", "web", "website", "frontend",
        "backend", "server", "client", "demo", "test", "code", "src", "final", "new", "my"
    ]

    /// True when the question names the project, tolerating speech-to-text
    /// slips: one distinctive word for one-word names, otherwise two words (or
    /// the name with spaces removed). For "owner/repo" only the repo part counts.
    nonisolated static func mentionsName(_ query: String, record: ProjectRecord) -> Bool {
        let repoPart = record.name.split(separator: "/").last.map(String.init) ?? record.name
        let words = repoPart.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !genericNameWords.contains($0) }
        guard !words.isEmpty else { return false }
        let lower = query.lowercased()
        let compactQuery = lower.filter { $0.isLetter || $0.isNumber }
        if words.count > 1, compactQuery.contains(words.joined()) { return true }
        let queryWords = Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted))
        let hits = words.filter { queryWords.contains($0) }.count
        return words.count == 1 ? hits == 1 : hits >= 2
    }

    private nonisolated static let projectTriggers: Set<String> = [
        "project", "projects", "built", "build", "building", "app", "application", "repo", "repository",
        "codebase", "code", "architecture", "stack", "feature", "features", "implement", "implemented",
        "implementation", "design", "designed", "database", "schema", "api", "apis", "backend", "frontend",
        "deploy", "deployed", "deployment", "challenge", "challenges", "module", "component", "function",
        "class", "endpoint", "bug", "refactor", "improve", "scale", "scaling", "test", "tests", "framework",
        "library", "github", "file", "files", "assignment", "task"
    ]

    /// True when the question mentions the project / building software, the
    /// project's name, or strongly matches its file names or identifiers.
    nonisolated static func isProjectQuestion(_ query: String, record: ProjectRecord, files: [ProjectFile]) -> Bool {
        let lower = query.lowercased()
        let words = Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted))
        if !words.isDisjoint(with: projectTriggers) { return true }
        if mentionsName(query, record: record) { return true }
        let terms = queryTerms(query)
        guard !terms.isEmpty else { return false }
        // A query term that names a file (e.g. "auth", "cart", "websocket") counts.
        return files.contains { file in
            let path = file.path.lowercased()
            return terms.contains { $0.count >= 4 && path.contains($0) }
        }
    }

    // MARK: - Import internals

    private func importGitHub(_ record: ProjectRecord) async {
        guard let repo = GitHubRepo(record.location + (record.branch.map { "/tree/\($0)" } ?? "")) else { return }
        let id = record.id
        busy.insert(id)
        status[id] = "Reading repository…"
        defer { busy.remove(id) }
        do {
            let token = githubToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let files = try await GitHubFetcher.fetch(repo: repo, token: token.isEmpty ? nil : token) { [weak self] done, total in
                Task { @MainActor [weak self] in self?.status[id] = "Downloading files \(done)/\(total)…" }
            }
            guard !files.files.isEmpty else { throw ProjectError.emptyProject }
            try Self.saveFiles(files.files, for: id)
            fileCache[id] = files.files
            guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
            projects[i].branch = files.branch
            projects[i].fileCount = files.files.count
            projects[i].totalChars = files.files.reduce(0) { $0 + $1.content.count }
            projects[i].importedAt = Date()
            projects[i].brief = ""
            saveIndex()
            status[id] = nil
        } catch {
            status[id] = error.localizedDescription
        }
    }

    private func rescanLocal(_ id: UUID) async {
        guard let record = projects.first(where: { $0.id == id }) else { return }
        busy.insert(id)
        status[id] = "Reading folder…"
        defer { busy.remove(id) }
        let files = await currentFiles(for: record)
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        if files.isEmpty {
            status[id] = FileManager.default.fileExists(atPath: record.location)
                ? ProjectError.emptyProject.localizedDescription
                : ProjectError.folderMissing.localizedDescription
            return
        }
        projects[i].fileCount = files.count
        projects[i].totalChars = files.reduce(0) { $0 + $1.content.count }
        projects[i].importedAt = Date()
        saveIndex()
        status[id] = nil
    }

    private func currentFiles(for record: ProjectRecord) async -> [ProjectFile] {
        switch record.kind {
        case .local:
            let root = URL(fileURLWithPath: record.location)
            return await Task.detached(priority: .userInitiated) { LocalScanner.scan(root: root) }.value
        case .github:
            if let cached = fileCache[record.id] { return cached }
            let files = Self.loadFiles(for: record.id)
            fileCache[record.id] = files
            return files
        }
    }

    // MARK: - Persistence (Application Support/AskBar/Projects)

    nonisolated private static var storeURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AskBar/Projects", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated private static func filesURL(for id: UUID) -> URL {
        storeURL.appendingPathComponent("\(id.uuidString).files.json")
    }

    private static func loadIndex() -> [ProjectRecord] {
        guard let data = try? Data(contentsOf: storeURL.appendingPathComponent("projects.json")) else { return [] }
        return (try? JSONDecoder().decode([ProjectRecord].self, from: data)) ?? []
    }

    private func saveIndex() {
        guard let data = try? JSONEncoder().encode(projects) else { return }
        try? data.write(to: Self.storeURL.appendingPathComponent("projects.json"), options: .atomic)
    }

    nonisolated private static func saveFiles(_ files: [ProjectFile], for id: UUID) throws {
        try JSONEncoder().encode(files).write(to: filesURL(for: id), options: .atomic)
    }

    private static func loadFiles(for id: UUID) -> [ProjectFile] {
        guard let data = try? Data(contentsOf: filesURL(for: id)) else { return [] }
        return (try? JSONDecoder().decode([ProjectFile].self, from: data)) ?? []
    }

    // MARK: - Context assembly (pure, off-main)

    nonisolated static func briefDigest(name: String, files: [ProjectFile], budget: Int) -> String {
        var out = "PROJECT: \(name)\n\nFILE TREE:\n"
        out += String(files.map(\.path).joined(separator: "\n").prefix(budget / 6)) + "\n"
        var remaining = budget - out.count
        let ordered = files.sorted { importance($0.path) > importance($1.path) }
        for file in ordered where remaining > 400 {
            let cap = min(remaining - 100, importance(file.path) >= 50 ? 6_000 : 3_000)
            let body = String(file.content.prefix(cap))
            out += "\n--- \(file.path) ---\n\(body)\n"
            remaining = budget - out.count
        }
        return out
    }

    nonisolated static func questionContext(record: ProjectRecord, files: [ProjectFile],
                                            query: String, budget: ProjectBudget) -> String {
        var out = "PROJECT: \(record.name)"
        out += record.kind == .local ? " (local folder, read live)\n" : " (\(record.location))\n"
        if !record.brief.isEmpty {
            out += "\nPROJECT BRIEF:\n\(record.brief)\n"
        } else {
            let tree = files.map(\.path).joined(separator: "\n")
            out += "\nFILE TREE:\n\(tree.prefix(min(2_000, budget.perQuestionChars / 4)))\n"
        }
        guard !files.isEmpty else { return out }

        let terms = queryTerms(query)
        let scored = files.map { ($0, score($0, terms: terms)) }
        // Files matching the question first, then the rest by importance, so
        // spare budget shows the rest of the project. Small projects are sent
        // whole, and the AI can see what doesn't exist (e.g. "no delete
        // endpoint yet") instead of guessing.
        let matched = scored.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }.map(\.0)
        let matchedPaths = Set(matched.map(\.path))
        let others = files.filter { !matchedPaths.contains($0.path) }
            .sorted { importance($0.path) > importance($1.path) }
        let ranked = matched + others

        out += "\nRELEVANT FILES:\n"
        for file in ranked {
            let remaining = budget.perQuestionChars - out.count
            if remaining < 300 { break }
            let snippet = excerpt(file.content, terms: terms, cap: min(budget.perFileChars, remaining - 80))
            out += "--- \(file.path) ---\n\(snippet)\n"
        }
        return out
    }

    private nonisolated static let stopwords: Set<String> = [
        "the", "and", "for", "you", "your", "are", "was", "what", "how", "why", "with", "this",
        "that", "from", "have", "has", "did", "does", "can", "could", "would", "should", "tell",
        "about", "explain", "project", "used", "use", "using", "which", "when", "where", "there",
        "they", "them", "then", "than", "into", "also", "just", "like", "will", "been", "were",
        "me", "my", "our", "its", "it's", "please", "walk", "through", "give", "some", "any",
        // generic "project talk" words: they say *that* it's about a project, not *which*
        "projects", "app", "apps", "application", "built", "build", "building", "repo",
        "repository", "codebase", "code", "work", "works", "working", "made", "make", "created",
        "handle", "handled", "instead", "feature", "features", "part", "thing", "things", "way"
    ]

    nonisolated static func queryTerms(_ query: String) -> [String] {
        let words = query.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !stopwords.contains($0) }
        return Array(Set(words))
    }

    nonisolated static func score(_ file: ProjectFile, terms: [String], weights: [String: Double]? = nil) -> Double {
        guard !terms.isEmpty else { return 0 }
        let path = file.path.lowercased()
        let body = file.content.lowercased()
        var total = 0.0
        for term in terms {
            let weight = weights?[term] ?? 1
            var termScore = 0.0
            if path.contains(term) { termScore += 6 }
            let hits = body.components(separatedBy: term).count - 1
            if hits > 0 { termScore += 1 + log(Double(hits)) }
            total += termScore * weight
        }
        return total
    }

    /// Importance of a path for "explain the project" (README, manifests, entry points…).
    nonisolated static func importance(_ path: String) -> Int {
        let lower = path.lowercased()
        let name = (lower as NSString).lastPathComponent
        let depth = lower.split(separator: "/").count
        if name.hasPrefix("readme") { return 100 }
        let manifests = ["package.json", "requirements.txt", "pyproject.toml", "cargo.toml", "go.mod",
                         "pom.xml", "build.gradle", "build.gradle.kts", "gemfile", "composer.json",
                         "dockerfile", "docker-compose.yml", "docker-compose.yaml", "pubspec.yaml",
                         "package.swift", "schema.prisma", "manage.py", "settings.py"]
        if manifests.contains(name) { return 80 }
        let stem = (name as NSString).deletingPathExtension
        if ["main", "index", "app", "server", "api", "routes", "router", "models", "schema",
            "urls", "views", "store", "config"].contains(stem) { return 60 - depth }
        return max(1, 30 - depth * 3)
    }

    /// Whole file if it fits; otherwise the region around the best match.
    /// Lines are prefixed with their real line numbers ("42| …") so answers can
    /// point to exactly where the code is ("Where: src/pdf.py — extract() (line 42)").
    nonisolated static func excerpt(_ content: String, terms: [String], cap: Int) -> String {
        guard cap > 0 else { return "" }
        let lines = content.components(separatedBy: "\n")
        var start = 0
        if content.count > cap {
            var bestLine = 0
            var bestScore = 0
            for (i, line) in lines.enumerated() {
                let lower = line.lowercased()
                let s = terms.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) }
                if s > bestScore { bestScore = s; bestLine = i }
            }
            if bestScore > 0 { start = max(0, bestLine - 15) }
        }
        var out = start > 0 ? "…\n" : ""
        var truncated = false
        for index in start..<lines.count {
            let numbered = "\(index + 1)| \(lines[index])\n"
            if out.count + numbered.count > cap { truncated = true; break }
            out += numbered
        }
        return truncated ? out + "…" : out
    }
}

// MARK: - GitHub

nonisolated struct GitHubRepo: Sendable {
    let owner: String
    let name: String
    let branch: String?

    /// Accepts github.com/owner/repo, https://github.com/owner/repo(.git),
    /// …/tree/<branch>/…, and git@github.com:owner/repo.git.
    init?(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "git@github.com:", with: "github.com/")
        if let range = s.range(of: "github.com/") { s = String(s[range.upperBound...]) } else { return nil }
        let parts = s.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        owner = parts[0]
        var repo = parts[1]
        if repo.hasSuffix(".git") { repo.removeLast(4) }
        if let q = repo.firstIndex(where: { $0 == "?" || $0 == "#" }) { repo = String(repo[..<q]) }
        name = repo
        branch = (parts.count >= 4 && parts[2] == "tree") ? parts[3] : nil
        guard !owner.isEmpty, !name.isEmpty else { return nil }
    }
}

nonisolated enum GitHubFetcher {
    struct Result: Sendable {
        let branch: String
        let files: [ProjectFile]
    }

    static let maxFiles = 600
    static let maxFileBytes = 200_000
    static let maxTotalChars = 4_000_000

    static func fetch(repo: GitHubRepo, token: String?,
                      progress: @escaping @Sendable (Int, Int) -> Void) async throws -> Result {
        // 1) Repo info (default branch)
        let info = try await json("https://api.github.com/repos/\(repo.owner)/\(repo.name)", token: token)
        let branch = repo.branch ?? (info["default_branch"] as? String) ?? "main"

        // 2) Full file tree
        let encodedBranch = branch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? branch
        let tree = try await json("https://api.github.com/repos/\(repo.owner)/\(repo.name)/git/trees/\(encodedBranch)?recursive=1",
                                  token: token)
        let entries = (tree["tree"] as? [[String: Any]]) ?? []
        let candidates = entries.compactMap { entry -> (String, Int)? in
            guard entry["type"] as? String == "blob", let path = entry["path"] as? String else { return nil }
            let size = entry["size"] as? Int ?? 0
            guard size <= maxFileBytes, SourceFilter.isLikelySource(path) else { return nil }
            return (path, size)
        }
        .sorted { ProjectManager.importance($0.0) > ProjectManager.importance($1.0) }
        .prefix(maxFiles)

        // 3) File contents from raw.githubusercontent.com (not API-rate-limited like api.github.com)
        let total = candidates.count
        var files: [ProjectFile] = []
        var done = 0
        try await withThrowingTaskGroup(of: ProjectFile?.self) { group in
            var iterator = candidates.makeIterator()
            func addNext() {
                guard let (path, _) = iterator.next() else { return }
                group.addTask {
                    let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
                    guard let url = URL(string: "https://raw.githubusercontent.com/\(repo.owner)/\(repo.name)/\(encodedBranch)/\(encodedPath)") else { return nil }
                    var request = URLRequest(url: url, timeoutInterval: 20)
                    if let token { request.setValue("token \(token)", forHTTPHeaderField: "Authorization") }
                    guard let (data, response) = try? await URLSession.shared.data(for: request),
                          (response as? HTTPURLResponse)?.statusCode == 200,
                          let text = SourceFilter.decodeText(data) else { return nil }
                    return ProjectFile(path: path, content: text)
                }
            }
            for _ in 0..<8 { addNext() }
            var totalChars = 0
            while let result = try await group.next() {
                done += 1
                progress(done, total)
                if let file = result, totalChars + file.content.count <= maxTotalChars {
                    files.append(file)
                    totalChars += file.content.count
                }
                addNext()
            }
        }
        return Result(branch: branch, files: files.sorted { $0.path < $1.path })
    }

    private static func json(_ urlString: String, token: String?) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw ProjectError.invalidGitHubURL }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AskBar", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200: break
        case 404: throw ProjectError.github("Repository not found. If it's private, add a GitHub token in Settings → Projects.")
        case 401: throw ProjectError.github("GitHub rejected the token. Check it in Settings → Projects.")
        case 403, 429: throw ProjectError.github("GitHub rate limit reached. Try again later, or add a GitHub token.")
        default: throw ProjectError.github("GitHub error \(status).")
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

// MARK: - Local folders

nonisolated enum LocalScanner {
    static func scan(root: URL) -> [ProjectFile] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        var files: [ProjectFile] = []
        var totalChars = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let name = url.lastPathComponent
            if values?.isDirectory == true {
                if SourceFilter.ignoredDirectories.contains(name) || (name.hasPrefix(".") && name != ".github") {
                    enumerator.skipDescendants()
                }
                continue
            }
            let relative = String(url.path.dropFirst(root.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard (values?.fileSize ?? 0) <= GitHubFetcher.maxFileBytes,
                  SourceFilter.isLikelySource(relative),
                  let data = try? Data(contentsOf: url),
                  let text = SourceFilter.decodeText(data) else { continue }
            files.append(ProjectFile(path: relative, content: text))
            totalChars += text.count
            if files.count >= GitHubFetcher.maxFiles || totalChars >= GitHubFetcher.maxTotalChars { break }
        }
        return files.sorted { $0.path < $1.path }
    }
}

// MARK: - What counts as source

nonisolated enum SourceFilter {
    static let ignoredDirectories: Set<String> = [
        ".git", "node_modules", "dist", "build", "out", ".next", ".nuxt", ".svelte-kit", ".venv", "venv",
        "env", "__pycache__", "target", ".idea", ".vscode", "Pods", "DerivedData", "coverage", "vendor",
        ".gradle", ".dart_tool", ".expo", ".turbo", ".cache", "bin", "obj", "xcuserdata"
    ]

    static let ignoredFiles: Set<String> = [
        "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "cargo.lock", "poetry.lock", "gemfile.lock",
        "composer.lock", "podfile.lock", "pubspec.lock", "go.sum", ".ds_store", "uv.lock", "bun.lockb"
    ]

    static let binaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "ico", "icns", "svg", "bmp", "tiff", "psd", "pdf", "zip",
        "gz", "tar", "rar", "7z", "jar", "war", "class", "o", "a", "so", "dylib", "dll", "exe", "bin",
        "woff", "woff2", "ttf", "otf", "eot", "mp3", "mp4", "mov", "wav", "ogg", "webm", "avi", "mkv",
        "pyc", "pkl", "pt", "h5", "onnx", "npy", "npz", "parquet", "db", "sqlite", "sqlite3", "lock",
        "map", "dmg", "app", "ipa", "apk", "aab", "car", "nib", "xcassets", "mlmodel", "csv", "tsv", "ipynb",
        // IDE / generated project metadata: large and useless for explaining code
        "pbxproj", "xcworkspacedata", "xcscheme", "xcsettings", "storyboard", "xib", "entitlements",
        "iml", "suo", "sln", "csproj"
    ]

    static func isLikelySource(_ path: String) -> Bool {
        let lower = path.lowercased()
        let components = lower.split(separator: "/").map(String.init)
        if components.dropLast().contains(where: {
            ignoredDirectories.contains($0) || $0.hasSuffix(".xcassets") || $0.hasSuffix(".xcodeproj")
                || $0.hasSuffix(".xcworkspace") || $0.hasSuffix(".lproj")
        }) { return false }
        let name = components.last ?? lower
        if ignoredFiles.contains(name) { return false }
        if name.hasSuffix(".min.js") || name.hasSuffix(".min.css") { return false }
        let ext = (name as NSString).pathExtension
        if binaryExtensions.contains(ext) { return false }
        return true
    }

    static func decodeText(_ data: Data) -> String? {
        guard !data.isEmpty, !data.prefix(4096).contains(0),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }
}

