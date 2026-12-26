import Foundation

enum AgentPatchPath {
    enum Token: Hashable { case key(String), member(String) }
    /// `scenes` (scene plan package 5) holds each clip's graphics by id: a new or removed scene is one patch with the whole
    /// entry, an edit of one value a patch on that value's path.
    static let roots: Set<String> = ["edits", "captions", "clipStyle", "styleKit", "clipControls", "clipEffects", "music", "motionCues", "captionTranslations", "voiceLab", "export", "scenes"]
    static let optionalCollections: Set<String> = ["clipControls", "clipEffects", "music", "motionCues", "captionTranslations", "scenes"]
    static let voiceUses: Set<String> = ["segments", "cleanAudio", "wholeClipRevoices"]

    static func escape(_ string: String) -> String {
        string.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
            .replacingOccurrences(of: "[", with: "~2").replacingOccurrences(of: "]", with: "~3")
    }

    static func unescape(_ string: String) -> String? {
        let decoded = string.replacingOccurrences(of: "~3", with: "]").replacingOccurrences(of: "~2", with: "[")
            .replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        return escape(decoded) == string ? decoded : nil
    }

    static func tokens(_ path: String) -> [Token]? {
        guard path.hasPrefix("/") else { return nil }
        var result: [Token] = []
        for component in path.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            let components = component.components(separatedBy: "[id=")
            guard let key = unescape(components[0]), !key.isEmpty else { return nil }
            result.append(.key(key))
            if components.count > 1 {
                guard components.count == 2, components[1].hasSuffix("]"),
                      let id = unescape(String(components[1].dropLast())), !id.isEmpty else { return nil }
                result.append(.member(id))
            }
        }
        guard result.count <= 40, case .key(let root) = result.first, roots.contains(root) else { return nil }
        if root == "voiceLab" {
            guard result.count > 1, case .key(let name) = result[1], voiceUses.contains(name) else { return nil }
        }
        return result
    }

    private static func identityKey(_ collection: ArraySlice<Token>) -> String {
        collection.count == 1 && collection.first == .key("clipControls") ? "clipId" : "id"
    }

    private static func id(_ item: JSONValue, key: String) -> String? {
        guard case .object(let object) = item, case .string(let id) = object[key], !id.isEmpty else { return nil }
        return id
    }

    static func isValid(_ patch: AgentPatch) -> Bool {
        guard let tokens = tokens(patch.path), patch.beforeMissing != false, patch.afterMissing != false,
              patch.beforeMissing != true || patch.before == .null, patch.afterMissing != true || patch.after == .null,
              patch.before != patch.after || patch.beforeMissing != patch.afterMissing else { return false }
        if case .member(let member) = tokens.last {
            let key = identityKey(tokens.dropLast())
            let addition = patch.beforeMissing == true && patch.afterMissing != true && id(patch.after, key: key) == member &&
                patch.beforeIndex == nil && (patch.afterIndex ?? -1) >= 0
            let removal = patch.afterMissing == true && patch.beforeMissing != true && id(patch.before, key: key) == member &&
                patch.afterIndex == nil && (patch.beforeIndex ?? -1) >= 0
            return (addition || removal) && patch.previousId != member && patch.nextId != member
        }
        let noPosition = patch.beforeIndex == nil && patch.afterIndex == nil && patch.previousId == nil && patch.nextId == nil
        if tokens.last == .key("@order") {
            guard case .array(let before) = patch.before, case .array(let after) = patch.after else { return false }
            return noPosition && before.allSatisfy { if case .string(let value) = $0 { return !value.isEmpty }; return false } &&
                Set(before).count == before.count && after.count == before.count && Set(before) == Set(after)
        }
        if case .member = tokens.dropLast().last, tokens.last == .key(identityKey(tokens.dropLast(2))) { return false }
        return noPosition
    }

    static func overlaps(_ first: AgentPatch, _ second: AgentPatch) -> Bool {
        if first.path == second.path, let firstIDs = cutDelta(first), let secondIDs = cutDelta(second) {
            return !firstIDs.isDisjoint(with: secondIDs)
        }
        guard let left = tokens(first.path), let right = tokens(second.path) else { return false }
        if left.starts(with: right) || right.starts(with: left) || samePage(left, right) { return true }
        func orderTouchesMembership(_ order: [Token], _ member: [Token]) -> Bool {
            if order.last == .key("@order"), case .member = member.last { return order.dropLast() == member.dropLast() }
            return false
        }
        return orderTouchesMembership(left, right) || orderTouchesMembership(right, left)
    }

    /// A page's files and layers and the data drawn with them go together (review 5, cause 4): a change of one scene's
    /// `asset` (its files, the script among them) or `layers`, and any other change inside the same scene, depend on each
    /// other as two changes of one value do.
    static func samePage(_ first: AgentPatch, _ second: AgentPatch) -> Bool {
        guard let left = tokens(first.path), let right = tokens(second.path) else { return false }
        return samePage(left, right)
    }

    private static func samePage(_ left: [Token], _ right: [Token]) -> Bool {
        guard left.count > 2, right.count > 2, left[0] == .key("scenes"), case .member = left[1], left[..<2] == right[..<2] else { return false }
        return [left[2], right[2]].contains { $0 == .key("asset") || $0 == .key("layers") }
    }

    static func cutDelta(_ patch: AgentPatch) -> Set<JSONValue>? {
        guard patch.path == "/edits/cutWordIds" || patch.path == "/edits/cutPauseIds",
              case .array(let before) = patch.before, case .array(let after) = patch.after else { return nil }
        return Set(before).symmetricDifference(after)
    }

    static func handFields(_ patch: AgentPatch, watched: [AgentPatch], remainder: Bool = false) -> AgentPatch? {
        let matches = watched.filter { overlaps(patch, $0) }
        guard !matches.isEmpty else { return remainder ? patch : nil }
        guard let changed = cutDelta(patch), matches.allSatisfy({ $0.path == patch.path && cutDelta($0) != nil }) else {
            return remainder ? nil : patch
        }
        let watchedIDs = matches.reduce(into: Set<JSONValue>()) { $0.formUnion(cutDelta($1) ?? []) }
        let selected = remainder ? changed.subtracting(watchedIDs) : changed.intersection(watchedIDs)
        guard !selected.isEmpty else { return nil }
        return AgentPatch(path: patch.path, before: .array(patch.before.aiArray.filter(selected.contains)),
                          after: .array(patch.after.aiArray.filter(selected.contains)))
    }

    static func diff(_ before: JSONValue?, _ after: JSONValue?, path: String, into patches: inout [AgentPatch]) {
        guard before != after else { return }
        if case .object(let old) = before, case .object(let new) = after {
            for key in Set(old.keys).union(new.keys).sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                diff(old[key], new[key], path: "\(path)/\(escape(key))", into: &patches)
            }
        } else if case .array(let old) = before, case .array(let new) = after,
                  let oldIDs = identities(old, key: path == "/clipControls" ? "clipId" : "id"),
                  let newIDs = identities(new, key: path == "/clipControls" ? "clipId" : "id") {
            let removed = Set(oldIDs).subtracting(newIDs), added = Set(newIDs).subtracting(oldIDs)
            let oldPositions = Dictionary(uniqueKeysWithValues: oldIDs.enumerated().map { ($0.element, $0.offset) })
            var order = oldIDs
            for index in old.indices.reversed() where removed.contains(oldIDs[index]) {
                let id = oldIDs[index]
                patches.append(AgentPatch(path: "\(path)[id=\(escape(id))]", before: old[index], after: .null, afterMissing: true,
                                          beforeIndex: index, previousId: index > 0 ? order[index - 1] : nil,
                                          nextId: index + 1 < order.count ? order[index + 1] : nil))
                order.remove(at: index)
            }
            for index in new.indices {
                let id = newIDs[index], member = "\(path)[id=\(escape(id))]"
                if added.contains(id) {
                    if path == "/clipControls", let defaults = defaultControls(id) {
                        var fields: [AgentPatch] = []
                        diff(defaults, new[index], path: member, into: &fields)
                        if fields.contains(where: { AgentEffectCard.catalogueLookClip($0) != nil }),
                           fields.contains(where: { AgentEffectCard.catalogueLookClip($0) == nil }) {
                            patches += fields
                            order.append(id)
                            continue
                        }
                    }
                    let position = min(index, order.count)
                    patches.append(AgentPatch(path: member, before: .null, after: new[index], beforeMissing: true,
                                              afterIndex: position, previousId: position > 0 ? order[position - 1] : nil,
                                              nextId: position < order.count ? order[position] : nil))
                    order.insert(id, at: position)
                } else if let oldIndex = oldPositions[id] {
                    diff(old[oldIndex], new[index], path: member, into: &patches)
                }
            }
            if order != newIDs {
                patches.append(AgentPatch(path: "\(path)/@order", before: .array(order.map(JSONValue.string)), after: .array(newIDs.map(JSONValue.string))))
            }
        } else {
            patches.append(AgentPatch(path: path, before: before ?? .null, after: after ?? .null,
                                      beforeMissing: before == nil ? true : nil, afterMissing: after == nil ? true : nil))
        }
    }

    private static func identities(_ values: [JSONValue], key: String) -> [String]? {
        let ids = values.compactMap { id($0, key: key) }
        return ids.count == values.count && Set(ids).count == ids.count ? ids : nil
    }

    static func value(at path: String, in document: JSONValue) -> JSONValue? {
        guard let tokens = tokens(path) else { return nil }
        var value = document
        for (index, token) in tokens.enumerated() {
            let key = identityKey(tokens[..<index])
            switch (token, value) {
            case (.key(let name), .object(let fields)):
                guard let field = fields[name] else { return nil }
                value = field
            case (.key("@order"), .array(let items)):
                guard let ids = identities(items, key: key) else { return nil }
                value = .array(ids.map(JSONValue.string))
            case (.member(let member), .array(let items)):
                guard let item = items.first(where: { id($0, key: key) == member }) else { return nil }
                value = item
            default: return nil
            }
        }
        return value
    }

    private static func defaultControls(_ clipID: String) -> JSONValue? {
        guard let data = try? ProjectJSON.encoder().encode(ProjectClipControls(clipId: clipID)) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func apply(_ patch: AgentPatch, to document: inout JSONValue, reverse: Bool, force: Bool = false) throws {
        guard isValid(patch), let tokens = tokens(patch.path) else { throw AgentTurns.Refusal.invalidPatch(patch.path) }
        let before = patch.beforeMissing == true ? nil : patch.before
        let after = patch.afterMissing == true ? nil : patch.after
        let expected = reverse ? after : before, desired = reverse ? before : after
        func check(_ actual: JSONValue?) throws {
            if !force && actual != expected { throw AgentTurns.Refusal.conflict(patch.path) }
        }
        func replace(_ value: JSONValue?, _ remaining: ArraySlice<Token>) throws -> JSONValue? {
            guard let token = remaining.first else {
                if value != expected, case .array(let live) = value, let changed = cutDelta(patch) {
                    let existing = Set(live), was = Set(expected?.aiArray ?? [])
                    let wanted = desired?.aiArray ?? [], wantedSet = Set(wanted)
                    if !force && !existing.symmetricDifference(was).isDisjoint(with: changed) {
                        throw AgentTurns.Refusal.conflict(patch.path)
                    }
                    return .array(live.filter { !changed.contains($0) || wantedSet.contains($0) }
                                  + wanted.filter { changed.contains($0) && !existing.contains($0) })
                }
                try check(value)
                return desired
            }
            let tail = remaining.dropFirst()
            let key = identityKey(tokens[..<remaining.startIndex])
            switch (token, value) {
            case (.key("@order"), .array(let items)) where tail.isEmpty:
                guard let ids = identities(items, key: key), case .array(let wanted) = desired else { break }
                try check(.array(ids.map(JSONValue.string)))
                let lookup = Dictionary(uniqueKeysWithValues: zip(ids.map(JSONValue.string), items))
                let reordered = wanted.compactMap { lookup[$0] }
                if reordered.count == items.count && wanted.count == items.count { return .array(reordered) }
            case (.key(let key), .object(var object)):
                if tail.isEmpty || object[key] != nil {
                    object[key] = try replace(object[key], tail)
                    return .object(object)
                }
            case (.member(let member), .array(var items)):
                guard let ids = identities(items, key: key) else { break }
                if key == "clipId", !tail.isEmpty, let defaults = defaultControls(member) {
                    let index = ids.firstIndex(of: member)
                    let current = index.map { items[$0] } ?? defaults
                    if let result = try replace(current, tail), result != defaults {
                        if let index { items[index] = result } else { items.append(result) }
                    } else if let index {
                        items.remove(at: index)
                    }
                    return .array(items)
                }
                if let index = ids.firstIndex(of: member) {
                    if let result = try replace(items[index], tail) { items[index] = result } else { items.remove(at: index) }
                    return .array(items)
                }
                if tail.isEmpty, let inserted = try replace(nil, tail), let index = reverse ? patch.beforeIndex : patch.afterIndex {
                    let next = patch.nextId.flatMap { ids.firstIndex(of: $0) }
                    let previous = patch.previousId.flatMap { ids.firstIndex(of: $0) }.map { $0 + 1 }
                    items.insert(inserted, at: next ?? previous ?? min(index, items.count))
                    return .array(items)
                }
            default: break
            }
            throw AgentTurns.Refusal.conflict(patch.path)
        }
        guard let result = try replace(document, tokens[...]) else { throw AgentTurns.Refusal.invalidPatch(patch.path) }
        document = result
    }
}
