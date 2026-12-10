import Foundation
import STS2LauncherCore
import Testing

struct SnapshotDeletionTests {
    @Test("仅删除选中快照，拒绝越界、跨配置和符号链接")
    func deleteSnapshotSafely() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sts2-delete-test-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let paths = LauncherPaths(baseDirectory: root.appendingPathComponent("launcher"),
            gameUserDataDirectory: root.appendingPathComponent("game"), bundledBridgeRuntimeDirectory: nil)
        let live = paths.gameUserDataDirectory.appendingPathComponent("default/1/profile2/saves/progress.save")
        try fm.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
        let input = Data("original progress".utf8)
        try input.write(to: live)
        let manager = SaveManager(paths: paths)
        let slot = try #require(manager.discoverAccountSlots().first)
        let first = try manager.createSnapshot(for: slot, bucket: .vanilla, note: "first")
        let second = try manager.createSnapshot(for: slot, bucket: .vanilla, note: "second")
        let other = LauncherPaths(baseDirectory: root.appendingPathComponent("other"),
            gameUserDataDirectory: paths.gameUserDataDirectory, bundledBridgeRuntimeDirectory: nil)
        #expect(throws: (any Error).self) { try SaveManager(paths: other).deleteSnapshot(first) }
        let fake = SaveSnapshot(id: "../game", accountSlotID: slot.id, bucket: .vanilla, note: "invalid",
            createdAt: Date(), archiveDirectoryPath: paths.gameUserDataDirectory.path, fileCount: 1)
        #expect(throws: (any Error).self) { try manager.deleteSnapshot(fake) }
        let link = paths.snapshotsDirectory.appendingPathComponent("redirect")
        try fm.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: first.archiveDirectoryPath))
        let redirected = SaveSnapshot(id: "redirect", accountSlotID: slot.id, bucket: .vanilla, note: "invalid",
            createdAt: Date(), archiveDirectoryPath: link.path, fileCount: 1)
        #expect(throws: (any Error).self) { try manager.deleteSnapshot(redirected) }
        #expect(manager.listSnapshots().count == 2)
        try manager.deleteSnapshot(first)
        #expect(!fm.fileExists(atPath: first.archiveDirectoryPath))
        #expect(fm.fileExists(atPath: second.archiveDirectoryPath))
        #expect(manager.listSnapshots().map(\.id) == [second.id])
        #expect(try Data(contentsOf: live) == input)
        #expect(throws: (any Error).self) { try manager.deleteSnapshot(first) }
    }
}
