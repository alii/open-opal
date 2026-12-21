import Foundation

/// Release CI only. Check the final signed image without installing or launching it.
@main
struct VerifyRelease {
    static func main() {
        do { try verify() }
        catch {
            print("Update verification failed: \(error)")
            exit(1)
        }
    }

    static func verify() throws {
        let fs = FileManager.default
        let root = URL(fileURLWithPath: fs.currentDirectoryPath)
        let manifest = try Data(contentsOf: root.appending(path: "latest.json"))
        guard let release = try AppUpdate.newer(manifest, than: 0) else { throw AppUpdate.Failure.changed }
        let work = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try fs.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: work) }
        let copy = work.appending(path: release.name)
        try fs.copyItem(at: root.appending(path: release.name), to: copy)
        let app = try release.stage(copy, beside: work)
        defer { try? fs.removeItem(at: app); _ = rmdir(app.deletingLastPathComponent().path) }
        let data = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard info?["OpenOpalRelease"] as? Bool == true else { throw AppUpdate.Failure.changed }
    }
}
