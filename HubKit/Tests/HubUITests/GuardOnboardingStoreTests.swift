import XCTest
import HubCore
import HubProjects
@testable import HubUI

/// 接入：预览不写盘；点「写入」后项目进入已接入，用 Hub 自带检查器时自动信任并跑出 0 违规。
final class GuardOnboardingStoreTests: XCTestCase {

    private var root: URL!
    private var project: URL!

    override func setUpWithError() throws {
        try XCTSkipIf(GuardStore.hubagentsCommand == nil, "本机没有 hubagents 检查器")
        root = FileManager.default.temporaryDirectory.appendingPathComponent("guard-onboard-\(UUID().uuidString)")
        project = root.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at: project.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "module demo\n".write(to: project.appendingPathComponent("go.mod"), atomically: true, encoding: .utf8)
        try "package main\n".write(to: project.appendingPathComponent("src/main.go"), atomically: true, encoding: .utf8)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q"]
        git.currentDirectoryURL = project
        try git.run(); git.waitUntilExit()
        try "projects:\n  - name: demo\n    path: \(project.path)\n"
            .write(to: root.appendingPathComponent("projects.yaml"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @MainActor
    private func wait(_ what: String, _ ok: () -> Bool) async throws {
        for _ in 0..<300 {
            if ok() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("等不到：\(what)")
    }

    @MainActor
    func testPreviewThenWriteIntegratesAndTrusts() async throws {
        let projects = ProjectStore(yamlURL: root.appendingPathComponent("projects.yaml"), pinURL: nil)
        projects.load()
        let trust = GuardTrustStore(url: nil)
        let store = GuardStore(projects: projects, notifications: nil, trust: trust)
        store.discover()
        XCTAssertEqual(store.entry(project.path)?.isIntegrated, false)

        store.loadDraft(path: project.path)
        try await wait("初稿") { if case .ready = store.drafts[project.path] { return true }; return false }
        guard case .ready(let draft) = store.drafts[project.path] else { return }
        XCTAssertEqual(draft.framework, "go")
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent(".hubagents").path), "预览不写盘")

        store.writeDraft(path: project.path)
        try await wait("检查完成") { store.entry(project.path)?.report != nil }
        let entry = try XCTUnwrap(store.entry(project.path))
        XCTAssertTrue(entry.isIntegrated)
        XCTAssertNil(entry.pendingTrust, "Hub 自己写的初稿、用 Hub 自带检查器：不再要人确认")
        XCTAssertEqual(entry.report?.summary.errors, 0)
        XCTAssertNil(store.drafts[project.path])
    }
}
