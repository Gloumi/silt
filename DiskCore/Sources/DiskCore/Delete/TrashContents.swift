import Darwin
import Foundation

/// What is actually in the trash, whoever put it there.
///
/// `TrashLedger` knows only what this app threw away; this is the Finder's
/// view of the same place. It gives paths and nothing more: where an item came
/// from is recorded in a form only the Finder reads, so these can be counted
/// but not put back.
public enum TrashContents {

    /// The user's trash folders: the home one, and one per other volume.
    ///
    /// Local volumes only: a share has no trash of its own, and one that has
    /// stopped answering would hang the listing.
    public static func folders() -> [String] {
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]
        ) ?? []
        let others = volumes.map(\.path)
            .filter { VolumeTrashProbe.mount(of: $0)?.isLocal == true }
            .map { ($0 as NSString).appendingPathComponent(".Trashes/\(getuid())") }
        return [NSHomeDirectory() + "/.Trash"] + others
    }

    /// Whether this folder can be listed. One that does not exist holds
    /// nothing, which is an answer; one that is refused holds who knows what.
    public static func isReadable(
        _ folder: String = NSHomeDirectory() + "/.Trash"
    ) -> Bool {
        guard let handle = opendir(folder) else { return errno == ENOENT }
        closedir(handle)
        return true
    }

    /// Full paths of the items at the top of these folders: a folder is one
    /// item, as it is in the Finder.
    ///
    /// A folder that cannot be read contributes nothing. Reading `~/.Trash`
    /// takes Full Disk Access, so an empty answer is not proof of an empty
    /// trash — callers add what the ledger knows to be there.
    public static func items(in folders: [String] = folders()) -> Set<String> {
        var items: Set<String> = []
        for folder in folders {
            let names = (try? FileManager.default
                .contentsOfDirectory(atPath: folder)) ?? []
            for name in names where name != ".DS_Store"
                && !name.hasPrefix(VolumeTrashProbe.probePrefix) {
                items.insert((folder as NSString).appendingPathComponent(name))
            }
        }
        return items
    }
}
