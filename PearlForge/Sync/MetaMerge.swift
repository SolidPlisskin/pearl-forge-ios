import Foundation

/// Combines two versions of a recording's meta.json that were both changed
/// (on this device and on another one) since the devices last agreed on it,
/// the `base`. Nothing is lost:
///
/// - Something changed on only one side takes that side's change.
/// - Pearls and references are matched by id, so ones added on either
///   device are both kept, and a pearl deleted on one device stays deleted
///   unless the other device changed it meanwhile (a change beats a delete).
/// - Topics are combined the same way: added on either side, kept; removed
///   on either side, gone.
/// - When both devices changed the same detail, this device's version wins.
/// - Two new pearls with the same number (one forged on each device) can't
///   both be pearl 3: the one the other device doesn't have yet becomes the
///   next free number, and its files are renamed to match (`renames`).
///
/// The tablet app has the same rules; `SyncTests/merge-cases` holds the cases
/// both are checked against.
enum MetaMerge {
    struct Rename: Equatable {
        var from: String
        var to: String
    }

    struct Merged {
        var data: Data
        var renames: [Rename]
    }

    static func merge(base: Data?, local: Data, remote: Data) throws -> Merged {
        let remote = try object(remote)
        var merged = mergeObject(try base.map(object), try object(local), remote)
        let renames = renumberPearls(&merged, remote: remote)
        return Merged(data: try encode(merged), renames: renames)
    }

    /// Pretty-printed with sorted keys, like the app's own meta.json, and
    /// with numbers written the short way (0.07, not 0.070000000000000007).
    static func encode(_ json: [String: Any]) throws -> Data {
        var text = ""
        try write(json, into: &text, indent: "")
        return Data(text.utf8)
    }

    private static func write(_ value: Any, into text: inout String, indent: String) throws {
        let inner = indent + "  "
        switch value {
        case let object as [String: Any]:
            guard !object.isEmpty else { text += "{}"; return }
            text += "{\n"
            for (index, key) in object.keys.sorted().enumerated() {
                text += inner
                write(string: key, into: &text)
                text += " : "
                try write(object[key]!, into: &text, indent: inner)
                text += index < object.count - 1 ? ",\n" : "\n"
            }
            text += indent + "}"
        case let array as [Any]:
            guard !array.isEmpty else { text += "[]"; return }
            text += "[\n"
            for (index, item) in array.enumerated() {
                text += inner
                try write(item, into: &text, indent: inner)
                text += index < array.count - 1 ? ",\n" : "\n"
            }
            text += indent + "]"
        case let string as String:
            write(string: string, into: &text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                text += number.boolValue ? "true" : "false"
            } else if let decimal = number as? NSDecimalNumber {
                // How JSONSerialization reads 0.07: kept exact.
                text += decimal.stringValue
            } else if ["d", "f"].contains(String(cString: number.objCType)) {
                let double = number.doubleValue
                guard double.isFinite else { throw CocoaError(.coderInvalidValue) }
                text += double == double.rounded() && abs(double) < 1e15 ? String(Int64(double)) : "\(double)"
            } else {
                text += number.stringValue
            }
        case is NSNull:
            text += "null"
        default:
            throw CocoaError(.coderInvalidValue)
        }
    }

    private static func write(string: String, into text: inout String) {
        text += "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": text += "\\\""
            case "\\": text += "\\\\"
            case "\n": text += "\\n"
            case "\r": text += "\\r"
            case "\t": text += "\\t"
            case _ where scalar.value < 0x20: text += String(format: "\\u%04x", scalar.value)
            default: text.unicodeScalars.append(scalar)
            }
        }
        text += "\""
    }

    static func object(_ data: Data) throws -> [String: Any] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return json
    }

    // MARK: Merging values

    /// nil means the value isn't there at all (as opposed to JSON null).
    static func mergeValue(_ base: Any?, _ local: Any?, _ remote: Any?) -> Any? {
        if same(local, remote) { return local }
        if same(local, base) { return remote }
        if same(remote, base) { return local }
        // Changed on both devices. If one deleted it and the other changed
        // it, keep the change.
        guard let local else { return remote }
        guard let remote else { return local }
        if let localObject = local as? [String: Any], let remoteObject = remote as? [String: Any] {
            return mergeObject(base as? [String: Any], localObject, remoteObject)
        }
        if let localArray = local as? [Any], let remoteArray = remote as? [Any] {
            if isKeyedByID(localArray) && isKeyedByID(remoteArray) {
                return mergeByID(base as? [Any] ?? [], localArray, remoteArray)
            }
            if let localStrings = localArray as? [String], let remoteStrings = remoteArray as? [String] {
                return mergeStrings(base as? [String] ?? [], localStrings, remoteStrings)
            }
        }
        return local
    }

    private static func mergeObject(_ base: [String: Any]?, _ local: [String: Any], _ remote: [String: Any]) -> [String: Any] {
        var merged: [String: Any] = [:]
        for key in Set(local.keys).union(remote.keys) {
            if let value = mergeValue(base?[key], local[key], remote[key]) {
                merged[key] = value
            }
        }
        return merged
    }

    /// Pearls or references: matched by id, in this device's order with the
    /// other device's new ones after.
    private static func mergeByID(_ base: [Any], _ local: [Any], _ remote: [Any]) -> [Any] {
        let baseByID = byID(base), localByID = byID(local), remoteByID = byID(remote)
        var order = local.compactMap(id)
        for itemID in remote.compactMap(id) where localByID[itemID] == nil {
            order.append(itemID)
        }
        return order.compactMap { mergeValue(baseByID[$0], localByID[$0], remoteByID[$0]) }
    }

    /// Topics: kept if added on either side, gone if removed on either side.
    private static func mergeStrings(_ base: [String], _ local: [String], _ remote: [String]) -> [String] {
        let removed = Set(base).subtracting(local).union(Set(base).subtracting(remote))
        var merged = local.filter { !removed.contains($0) }
        for item in remote where !removed.contains(item) && !merged.contains(item) {
            merged.append(item)
        }
        return merged
    }

    // MARK: Pearl numbers

    /// Gives a new pearl the next free number when its number is already
    /// taken by a pearl the other device has, renaming its files to match.
    private static func renumberPearls(_ json: inout [String: Any], remote: [String: Any]) -> [Rename] {
        guard var pearls = json["pearls"] as? [[String: Any]] else { return [] }
        let remoteIDs = Set((remote["pearls"] as? [Any] ?? []).compactMap(id))
        var taken = Set(pearls.filter { remoteIDs.contains(id($0) ?? "") }.compactMap(number))
        var next = (pearls.compactMap(number).max() ?? 0) + 1
        var renames: [Rename] = []
        for index in pearls.indices where !remoteIDs.contains(id(pearls[index]) ?? "") {
            guard let old = number(pearls[index]) else { continue }
            guard taken.contains(old) else {
                taken.insert(old)
                continue
            }
            let new = next
            next += 1
            taken.insert(new)
            pearls[index]["number"] = new
            for field in ["text_file", "audio_file", "video_file"] {
                guard let name = pearls[index][field] as? String,
                      let renamed = renamedFile(name, from: old, to: new) else { continue }
                pearls[index][field] = renamed
                renames.append(Rename(from: name, to: renamed))
            }
        }
        json["pearls"] = pearls.sorted { (number($0) ?? 0) < (number($1) ?? 0) }
        return renames
    }

    /// "pearl-03-clean.mp3" → "pearl-05-clean.mp3".
    static func renamedFile(_ name: String, from old: Int, to new: Int) -> String? {
        let prefix = "pearl-\(String(format: "%02d", old))-"
        guard name.hasPrefix(prefix) else { return nil }
        return "pearl-\(String(format: "%02d", new))-" + name.dropFirst(prefix.count)
    }

    // MARK: Helpers

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return (a as AnyObject).isEqual(b)
        default: return false
        }
    }

    private static func isKeyedByID(_ array: [Any]) -> Bool {
        array.allSatisfy { id($0) != nil }
    }

    private static func id(_ item: Any) -> String? {
        (item as? [String: Any])?["id"] as? String
    }

    private static func number(_ pearl: [String: Any]) -> Int? {
        pearl["number"] as? Int
    }

    private static func byID(_ array: [Any]) -> [String: Any] {
        var items: [String: Any] = [:]
        for item in array {
            if let itemID = id(item) { items[itemID] = item }
        }
        return items
    }
}
