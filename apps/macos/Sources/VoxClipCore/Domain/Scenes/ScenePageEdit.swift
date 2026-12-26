import Foundation

/// What `edit_scene` changes in a page, applied to the project's present scene (scene plan package 5, decision 3): never to
/// a copy the run kept, so a word or a place the creator changed by hand since stays. The scene then goes into the project as
/// a `SceneEdit`, like any change to a clip's graphics.
public enum ScenePageEdit {
    /// `text` with `find` replaced by `with`; `find` must occur exactly once, byte for byte (overlapping places count).
    public static func replace(_ text: String, find: String, with: String, at path: String, file: String) throws -> String {
        let bytes = Array(text.utf8), needle = Array(find.utf8)
        var places: [Int] = [], start = 0
        while places.count < 2, start < bytes.count, let hit = bytes[start...].firstRange(of: needle) {
            places.append(hit.lowerBound)
            start = hit.lowerBound + 1
        }
        guard places.count == 1, let place = places.first else {
            throw HarnessError.invalid(places.isEmpty ? "\(path)/find: not in \(file); read_scene gives the file as it is now."
                                                      : "\(path)/find: found more than once in \(file); give more of the text so it is found once.")
        }
        // UTF-8 can't match a valid text in the middle of a character, so both sides stay valid.
        return String(decoding: bytes[..<place] + Array(with.utf8) + bytes[(place + needle.count)...], as: UTF8.self)
    }

    /// `data` with `value` at `pointer` (RFC 6901): an existing member or item is replaced, a new member added to an
    /// object, and `-` or the next index appends to an array. The parent must exist.
    public static func set(_ value: JSONValue, at pointer: String, in data: JSONValue, path: String, shape: String) throws -> JSONValue {
        guard let parts = SceneToolArguments.pointer(pointer), !parts.isEmpty else {
            throw HarnessError.invalid("\(path)/pointer: a JSON pointer into the data, such as /beats/0/text.")
        }
        func missing() -> HarnessError { .invalid("\(path)/pointer: \(pointer) is not in the \(shape) data; read_scene gives the data as it is now.") }
        func place(_ node: JSONValue, _ rest: ArraySlice<String>) throws -> JSONValue {
            guard let key = rest.first else { return value }
            let last = rest.count == 1
            switch node {
            case .object(var fields):
                if let child = fields[key] { fields[key] = try place(child, rest.dropFirst()) }
                else if last { fields[key] = value }
                else { throw missing() }
                return .object(fields)
            case .array(var items):
                if key == "-" || Int(key) == items.count, last { items.append(value); return .array(items) }
                guard let index = Int(key), String(index) == key, items.indices.contains(index) else { throw missing() }
                items[index] = try place(items[index], rest.dropFirst())
                return .array(items)
            default:
                throw missing()
            }
        }
        return try place(data, parts[...])
    }

    /// The ids of the beats whose data differs between `old` and `new` in any shape, or that are new or gone.
    public static func changedBeats(_ old: ProjectScene, _ new: ProjectScene) -> Set<String> {
        func entries(_ scene: ProjectScene) -> [String: [String: JSONValue]] {
            var all: [String: [String: JSONValue]] = [:]
            for (shape, variant) in scene.variants {
                for case .object(let beat) in variant[ai: "beats"].aiArray {
                    if case .string(let id)? = beat["id"] { all[id, default: [:]][shape] = .object(beat) }
                }
            }
            return all
        }
        let before = entries(old), after = entries(new)
        let oldBeats = Dictionary(old.beats.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = Set<String>()
        for beat in new.beats where oldBeats[beat.id] != beat || before[beat.id] != after[beat.id] { changed.insert(beat.id) }
        return changed
    }

    /// Whether a beat of `old` is gone from `new`, or the beats or any shape's beat data come in another order (review 5,
    /// cause 3): the groups the page is drawn in, or the order it reads its beats in, changed, so every beat is a change.
    public static func beatsRemovedOrReordered(_ old: ProjectScene, _ new: ProjectScene) -> Bool {
        func changed(_ before: [String], _ after: [String]) -> Bool {
            before.contains { !after.contains($0) } || after.filter(before.contains) != before
        }
        func ids(_ variant: JSONValue?) -> [String] { (variant?[ai: "beats"].aiArray ?? []).compactMap { $0[ai: "id"].aiString } }
        return changed(old.beats.map(\.id), new.beats.map(\.id))
            || Set(old.variants.keys).union(new.variants.keys).contains { changed(ids(old.variants[$0]), ids(new.variants[$0])) }
    }

    /// Whether `old` and `new` differ outside their beats in any shape's data: such a value can show in every beat.
    public static func dataOutsideBeatsChanged(_ old: ProjectScene, _ new: ProjectScene) -> Bool {
        func outside(_ scene: ProjectScene) -> [String: JSONValue] {
            scene.variants.mapValues { variant in
                guard case .object(var fields) = variant else { return variant }
                fields["beats"] = nil
                return .object(fields)
            }
        }
        return outside(old) != outside(new)
    }
}
