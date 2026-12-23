import Testing
import Foundation
@testable import AskBar

@MainActor
struct ProjectContextTests {
    private func record(_ name: String, brief: String = "") -> ProjectRecord {
        ProjectRecord(id: UUID(), kind: .github, name: name,
                      location: "https://github.com/\(name)", branch: "main",
                      fileCount: 1, totalChars: 1, importedAt: nil, brief: brief)
    }

    @Test func parsesCommonGitHubURLForms() throws {
        let plain = try #require(GitHubRepo("github.com/octo/hello-world"))
        #expect(plain.owner == "octo")
        #expect(plain.name == "hello-world")
        #expect(plain.branch == nil)

        let git = try #require(GitHubRepo("https://github.com/octo/hello-world.git"))
        #expect(git.name == "hello-world")

        let ssh = try #require(GitHubRepo("git@github.com:octo/hello-world.git"))
        #expect(ssh.owner == "octo")

        let tree = try #require(GitHubRepo("https://github.com/octo/hello-world/tree/dev/src"))
        #expect(tree.branch == "dev")

        #expect(GitHubRepo("https://gitlab.com/octo/hello-world") == nil)
        #expect(GitHubRepo("github.com/octo") == nil)
    }

    @Test func sourceFilterSkipsDependenciesLockfilesAndBinaries() {
        #expect(SourceFilter.isLikelySource("src/app/main.py"))
        #expect(SourceFilter.isLikelySource("README.md"))
        #expect(!SourceFilter.isLikelySource("node_modules/react/index.js"))
        #expect(!SourceFilter.isLikelySource("package-lock.json"))
        #expect(!SourceFilter.isLikelySource("assets/logo.png"))
        #expect(!SourceFilter.isLikelySource("dist/bundle.min.js"))
    }

    @Test func unrelatedQuestionsGetNoProjectContext() {
        let files = [ProjectFile(path: "src/cart.py", content: "def add_item(cart, item):\n    cart.append(item)")]
        let context = ProjectManager.routedContext(projects: [(record("me/shop"), files)],
                                                   query: "What is the capital of France?",
                                                   budget: ProjectBudget.forProvider(.claude))
        #expect(context.isEmpty)
    }

    @Test func projectQuestionIncludesNumberedRelevantFiles() {
        let files = [ProjectFile(path: "src/cart.py", content: "def add_item(cart, item):\n    cart.append(item)")]
        let context = ProjectManager.routedContext(projects: [(record("me/shop"), files)],
                                                   query: "How does the cart work in your project?",
                                                   budget: ProjectBudget.forProvider(.claude))
        #expect(context.contains("PROJECT: me/shop"))
        #expect(context.contains("--- src/cart.py ---"))
        #expect(context.contains("1| def add_item(cart, item):"))
    }

    @Test func namedProjectIsChosenAmongSeveral() {
        let shop = (record("me/shop-backend"), [ProjectFile(path: "api/orders.go", content: "package api")])
        let chat = (record("me/chat-app"), [ProjectFile(path: "server/socket.ts", content: "export {}")])
        let context = ProjectManager.routedContext(projects: [shop, chat],
                                                   query: "Walk me through the chat app you built",
                                                   budget: ProjectBudget.forProvider(.claude))
        #expect(context.contains("me/chat-app"))
        #expect(!context.contains("me/shop-backend"))
    }

    @Test func whereLineIsParsedAsALocation() {
        let segments = FormattedMessageText.segments(of: "I used a hash map.\n**Where:** `src/cart.py` — `add_item()` (line 1)")
        #expect(segments.count == 2)
        if case .location(let text) = segments.last {
            #expect(text.contains("src/cart.py"))
        } else {
            Issue.record("Expected a location segment")
        }
    }
}
