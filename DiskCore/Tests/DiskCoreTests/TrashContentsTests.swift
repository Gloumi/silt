import Foundation
import Testing

@testable import DiskCore

@Suite("Trash contents")
struct TrashContentsTests {

    @Test("A folder is one item, whatever it holds")
    func countsTopLevelOnly() throws {
        let fixture = try Fixture()
        try fixture.file("a.bin", bytes: 10)
        try fixture.file("folder/one.bin", bytes: 10)
        try fixture.file("folder/deep/two.bin", bytes: 10)
        // A dotfile is something the user threw away like any other.
        try fixture.file(".hidden/x", bytes: 10)

        #expect(TrashContents.items(in: [fixture.path]) == [
            fixture.path + "/a.bin",
            fixture.path + "/folder",
            fixture.path + "/.hidden",
        ])
    }

    @Test("Neither the Finder's bookkeeping nor our own probe is an item")
    func ignoresBookkeeping() throws {
        let fixture = try Fixture()
        try fixture.file(".DS_Store", bytes: 10)
        try fixture.file(VolumeTrashProbe.probePrefix + "ABCD", bytes: 0)
        #expect(TrashContents.items(in: [fixture.path]).isEmpty)
    }

    @Test("Several trashes add up, and an unreadable one does not hide the rest")
    func mergesFolders() throws {
        let one = try Fixture()
        let two = try Fixture()
        try one.file("a.bin", bytes: 10)
        try two.file("a.bin", bytes: 10)
        let items = TrashContents.items(
            in: [one.path, one.path + "/missing", two.path])
        #expect(items.count == 2)
    }

    @Test("A refused folder is told apart from an empty or missing one")
    func knowsWhatItCannotRead() throws {
        let fixture = try Fixture()
        try fixture.file("closed/x", bytes: 1)
        let closed = fixture.path + "/closed"
        #expect(TrashContents.isReadable(closed))
        #expect(TrashContents.isReadable(fixture.path + "/missing"))
        chmod(closed, 0)
        defer { chmod(closed, 0o700) }
        #expect(!TrashContents.isReadable(closed))
    }

    @Test("A batch sent to the trash is recorded item by item")
    func batchIsRecordedWhole() throws {
        let fixture = try Fixture()
        let requests = try (0..<3).map { index in
            let name = "silt-batch-\(UUID().uuidString)-\(index).bin"
            try fixture.file(name, bytes: 10)
            return SafeDeleter.Request(
                node: nil, path: fixture.path + "/" + name, bytes: 10)
        }
        let report = SafeDeleter.delete(requests)
        defer {
            for path in report.trashed.compactMap(\.trashPath) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        let ledger = TrashLedger.record(report.trashed, at: Date(), into: [])
        #expect(Set(ledger.map(\.trashPath)).count == 3)
    }
}
