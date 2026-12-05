import Foundation

// Tests for Google Drive sync: the merge cases shared with the tablet app,
// then two pretend devices syncing through a pretend Drive.

nonisolated(unsafe) var failures = 0
func check(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
    if !condition {
        failures += 1
        print("  FAIL (line \(line)): \(message())")
    }
}

func sameJSON(_ a: Data, _ b: Any) -> Bool {
    guard let left = try? JSONSerialization.jsonObject(with: a) else { return false }
    return (left as AnyObject).isEqual(b)
}

// MARK: Merge cases

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: here.appending(path: "merge-cases.json"))) as! [[String: Any]]
print("Merge cases")
for item in cases {
    let name = item["name"] as! String
    // Written the way the apps write meta.json (JSONSerialization would
    // write 0.07 as 0.070000000000000007).
    let base = try (item["base"] as? [String: Any]).map(MetaMerge.encode)
    let local = try MetaMerge.encode(item["local"] as! [String: Any])
    let remote = try MetaMerge.encode(item["remote"] as! [String: Any])
    let merged = try MetaMerge.merge(base: base, local: local, remote: remote)
    let expectedRenames = (item["renames"] as! [[String: String]]).map { MetaMerge.Rename(from: $0["from"]!, to: $0["to"]!) }
    let ok = sameJSON(merged.data, item["expected"]!) && merged.renames == expectedRenames
    print("  \(ok ? "ok  " : "FAIL") \(name)")
    if !ok {
        failures += 1
        print(String(decoding: merged.data, as: UTF8.self))
        print(merged.renames)
    }
}

// MARK: Two devices

let work = FileManager.default.temporaryDirectory.appending(path: "pearlforge-sync-\(UUID().uuidString)")
let token: @Sendable (Bool) async throws -> String = { _ in "good-token" }
let drive = DriveClient(baseURL: URL(string: "https://drive.test")!, session: FakeDrive.session, token: token)

struct Device {
    let name: String
    let root: URL
    let state: URL

    init(_ name: String) {
        self.name = name
        root = work.appending(path: name).appending(path: "Recordings")
        state = work.appending(path: name).appending(path: "DriveSync")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func sync() async throws -> SyncReport {
        try await LibrarySync(root: root, stateFolder: state, drive: drive).run()
    }

    func write(_ text: String, _ path: String) {
        let url = root.appending(path: path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
    }

    func read(_ path: String) -> String? {
        (try? Data(contentsOf: root.appending(path: path))).map { String(decoding: $0, as: UTF8.self) }
    }

    func remove(_ path: String) { try? FileManager.default.removeItem(at: root.appending(path: path)) }

    func meta(_ recording: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: recording).appending(path: "meta.json"))) as! [String: Any]
    }

    func setMeta(_ recording: String, _ meta: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try! data.write(to: root.appending(path: recording).appending(path: "meta.json"))
    }

    /// "recording/file" → contents.
    func snapshot() -> [String: Data] {
        var files: [String: Data] = [:]
        for folder in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where !folder.hasPrefix(".") {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: folder).path)) ?? [] {
                files[folder + "/" + file] = try? Data(contentsOf: root.appending(path: folder).appending(path: file))
            }
        }
        return files
    }
}

func pearl(_ number: Int, _ id: String, mode: String = "clean", extra: [String: Any] = [:]) -> [String: Any] {
    var pearl: [String: Any] = ["id": id, "number": number, "mode": mode, "created": "2026-11-1\(number)T10:00:00Z",
                                "text_file": String(format: "pearl-%02d-%@.txt", number, mode),
                                "audio_file": String(format: "pearl-%02d-%@.mp3", number, mode)]
    pearl.merge(extra) { _, new in new }
    return pearl
}

func makeRecording(_ device: Device, _ name: String, pearls: [[String: Any]]) {
    device.write("What I said in \(name).", "\(name)/original_transcript.txt")
    device.write("AUDIO \(name)", "\(name)/original.m4a")
    for pearl in pearls {
        device.write("Text of pearl \(pearl["number"]!) in \(name)", "\(name)/\(pearl["text_file"]!)")
        device.write("MP3 of pearl \(pearl["number"]!) in \(name)", "\(name)/\(pearl["audio_file"]!)")
    }
    device.setMeta(name, ["title": name, "created": "2026-11-10T10:00:00Z", "favorite": false,
                          "original_file": "original.m4a", "pearls": pearls, "references": []])
}

func step(_ title: String) { print("  · \(title)") }

print("Two devices")
FakeDrive.reset()
let a = Device("iPhone"), b = Device("tablet")
let rec1 = "2026-11-10_100000_First_thought", rec2 = "2026-11-10_110000_Second_thought"

step("The iPhone's library goes up, the empty tablet gets it all")
makeRecording(a, rec1, pearls: [pearl(1, "P1"), pearl(2, "P2", mode: "tighten")])
makeRecording(a, rec2, pearls: [pearl(1, "Q1")])
var report = try await a.sync()
check(report.uploaded == 12, "uploaded \(report.uploaded)")
check(FakeDrive.snapshot() == a.snapshot(), "Drive matches the iPhone")
report = try await b.sync()
check(report.downloaded == 12, "downloaded \(report.downloaded)")
check(b.snapshot() == a.snapshot(), "tablet matches the iPhone")

step("Nothing changed: nothing moves")
report = try await a.sync()
check(report.uploaded + report.downloaded == 0, "A moved \(report)")
report = try await b.sync()
check(report.uploaded + report.downloaded == 0, "B moved \(report)")

step("A new pearl on the tablet reaches the iPhone")
var meta = b.meta(rec1)
meta["pearls"] = (meta["pearls"] as! [[String: Any]]) + [pearl(3, "P3")]
b.write("Text of pearl 3", "\(rec1)/pearl-03-clean.txt")
b.write("MP3 of pearl 3", "\(rec1)/pearl-03-clean.mp3")
b.setMeta(rec1, meta)
report = try await b.sync()
check(report.uploaded == 3, "uploaded \(report.uploaded)")
report = try await a.sync()
check(report.downloaded == 3 && report.changedHere == [rec1], "downloaded \(report)")
check(a.snapshot() == b.snapshot(), "same on both")

step("A recording deleted on the iPhone goes from the tablet")
a.remove(rec2)
report = try await a.sync()
check(report.removedThere == 1, "removed there \(report)")
report = try await b.sync()
check(report.removedHere == 1 && b.read("\(rec2)/meta.json") == nil, "removed here \(report)")
check(a.snapshot() == b.snapshot() && FakeDrive.snapshot() == a.snapshot(), "same everywhere")

step("Each device forges pearl 4 offline: both kept")
for (device, id, words) in [(a, "PA", "iPhone's pearl"), (b, "PB", "tablet's pearl")] {
    var meta = device.meta(rec1)
    meta["pearls"] = (meta["pearls"] as! [[String: Any]]) + [pearl(4, id)]
    device.write(words, "\(rec1)/pearl-04-clean.txt")
    device.write("MP3 " + words, "\(rec1)/pearl-04-clean.mp3")
    device.setMeta(rec1, meta)
}
_ = try await a.sync()
report = try await b.sync()
check(report.changedHere == [rec1], "tablet merged \(report)")
_ = try await a.sync()
check(a.snapshot() == b.snapshot() && FakeDrive.snapshot() == a.snapshot(), "same everywhere")
let numbers = (a.meta(rec1)["pearls"] as! [[String: Any]]).map { "\($0["id"]!)=\($0["number"]!)" }
check(numbers == ["P1=1", "P2=2", "P3=3", "PA=4", "PB=5"], "pearls \(numbers)")
check(a.read("\(rec1)/pearl-04-clean.txt") == "iPhone's pearl" && a.read("\(rec1)/pearl-05-clean.txt") == "tablet's pearl",
      "each pearl's own text")

step("Pearl 1 deleted on the iPhone while the tablet adds its English: kept")
meta = a.meta(rec1)
meta["pearls"] = (meta["pearls"] as! [[String: Any]]).filter { $0["id"] as? String != "P1" }
a.setMeta(rec1, meta)
a.remove("\(rec1)/pearl-01-clean.txt")
a.remove("\(rec1)/pearl-01-clean.mp3")
meta = b.meta(rec1)
var pearls = meta["pearls"] as! [[String: Any]]
pearls[0]["english"] = "In English."
meta["pearls"] = pearls
b.setMeta(rec1, meta)
_ = try await a.sync()
_ = try await b.sync()
_ = try await a.sync()
check(a.snapshot() == b.snapshot() && FakeDrive.snapshot() == a.snapshot(), "same everywhere")
check(a.read("\(rec1)/pearl-01-clean.txt") != nil, "pearl 1's text is back")
check((a.meta(rec1)["pearls"] as! [[String: Any]]).first?["english"] as? String == "In English.", "with its English")

step("A plain deletion of a pearl reaches the other device")
meta = b.meta(rec1)
meta["pearls"] = (meta["pearls"] as! [[String: Any]]).filter { $0["id"] as? String != "P2" }
b.setMeta(rec1, meta)
b.remove("\(rec1)/pearl-02-tighten.txt")
b.remove("\(rec1)/pearl-02-tighten.mp3")
_ = try await b.sync()
_ = try await a.sync()
check(a.read("\(rec1)/pearl-02-tighten.txt") == nil, "gone from the iPhone")
check(a.snapshot() == b.snapshot() && FakeDrive.snapshot() == a.snapshot(), "same everywhere")

step("An emptied recordings folder never empties Drive")
makeRecording(a, rec2, pearls: [pearl(1, "R1")])
_ = try await a.sync()
_ = try await b.sync()
let everything = a.snapshot()
for folder in try FileManager.default.contentsOfDirectory(atPath: b.root.path) { b.remove(folder) }
report = try await b.sync()
check(report.removedThere == 0, "removed there \(report.removedThere)")
check(b.snapshot() == everything && FakeDrive.snapshot() == everything, "everything came back")

step("Pearl Forge's folder deleted in Drive: filled again, nothing deleted here")
FakeDrive.trashFolder(named: "Pearl Forge")
report = try await a.sync()
check(report.removedHere == 0 && report.uploaded == everything.count, "uploaded \(report)")
report = try await b.sync()
check(report.removedHere == 0 && report.uploaded + report.downloaded == 0, "tablet \(report)")
check(a.snapshot() == everything && b.snapshot() == everything && FakeDrive.snapshot() == everything, "same everywhere")

step("A video added on the tablet, a favorite set on the iPhone")
meta = b.meta(rec2)
pearls = meta["pearls"] as! [[String: Any]]
pearls[0]["video_file"] = "pearl-01-clean.mp4"
meta["pearls"] = pearls
b.write(String(repeating: "VIDEO", count: 200_000), "\(rec2)/pearl-01-clean.mp4")
b.setMeta(rec2, meta)
meta = a.meta(rec2)
meta["favorite"] = true
a.setMeta(rec2, meta)
_ = try await b.sync()
_ = try await a.sync()
_ = try await b.sync()
check(a.snapshot() == b.snapshot() && FakeDrive.snapshot() == a.snapshot(), "same everywhere")
check(a.meta(rec2)["favorite"] as? Bool == true && (a.meta(rec2)["pearls"] as! [[String: Any]])[0]["video_file"] != nil,
      "favorite and video both there")

step("A recording deleted on both devices before either syncs stays gone")
let rec3 = "2026-11-10_120000_Short_lived"
makeRecording(a, rec3, pearls: [pearl(1, "S1")])
_ = try await a.sync()
_ = try await b.sync()
a.remove(rec3)
b.remove(rec3)
_ = try await a.sync()
_ = try await b.sync()
_ = try await a.sync()
check(a.read("\(rec3)/meta.json") == nil && !FileManager.default.fileExists(atPath: a.root.appending(path: rec3).path), "no empty folder on the iPhone")
check(!FileManager.default.fileExists(atPath: b.root.appending(path: rec3).path), "no empty folder on the tablet")
check(FakeDrive.snapshot().keys.allSatisfy { !$0.hasPrefix(rec3) }, "nothing in Drive")

step("Each device's only recording deleted: the safety rule brings it back whole, never as an empty folder")
let solo = Device("solo-a"), soloB = Device("solo-b")
FakeDrive.reset()
makeRecording(solo, rec1, pearls: [pearl(1, "T1")])
_ = try await solo.sync()
_ = try await soloB.sync()
let whole = solo.snapshot()
solo.remove(rec1)
soloB.remove(rec1)
_ = try await solo.sync()
_ = try await soloB.sync()
check(solo.snapshot() == whole && soloB.snapshot() == whole && FakeDrive.snapshot() == whole,
      "restored whole: \(solo.snapshot().count) \(soloB.snapshot().count) \(FakeDrive.snapshot().count) of \(whole.count)")

step("One recording deleted on the tablet, then everything deleted on the iPhone: the rest comes back, the deleted one stays gone")
let pinA = Device("pin-a"), pinB = Device("pin-b")
FakeDrive.reset()
makeRecording(pinA, rec1, pearls: [pearl(1, "U1")])
makeRecording(pinA, rec2, pearls: [pearl(1, "V1")])
_ = try await pinA.sync()
_ = try await pinB.sync()
let keep = pinA.snapshot().filter { $0.key.hasPrefix(rec2) }
pinB.remove(rec1)
_ = try await pinB.sync()
pinA.remove(rec1)
pinA.remove(rec2)
_ = try await pinA.sync()
_ = try await pinB.sync()
check(pinA.snapshot() == keep && pinB.snapshot() == keep && FakeDrive.snapshot() == keep, "only the second recording, whole")
check(!FileManager.default.fileExists(atPath: pinA.root.appending(path: rec1).path)
      && !FileManager.default.fileExists(atPath: pinB.root.appending(path: rec1).path), "no empty folder on either device")
check(FakeDrive.lock.withLock { FakeDrive.items.values.contains { $0.name == rec1 && !FakeDrive.isTrashed($0) } } == false,
      "no empty folder in Drive")

step("An expired token is renewed once")
nonisolated(unsafe) var calls: [Bool] = []
let flaky = DriveClient(baseURL: URL(string: "https://drive.test")!, session: FakeDrive.session) { refresh in
    calls.append(refresh)
    return refresh ? "good-token" : "stale-token"
}
_ = try await flaky.listAll()
check(calls == [false, true], "token calls \(calls)")

try? FileManager.default.removeItem(at: work)
print(failures == 0 ? "All passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
