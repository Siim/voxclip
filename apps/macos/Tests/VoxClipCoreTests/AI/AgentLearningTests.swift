import Foundation
import os
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Learnings (#113): the shared vectors in shared/fixtures/learnings and the agent-chat learnings replays.
@Suite(.offlineFixtures) @MainActor struct AgentLearningTests {
    private struct Cases: Decodable {
        struct Case: Decodable { let name: String; let learn: JSONValue; let expected: JSONValue }
        struct Kind: Decodable { let paths: [String]; let kind: String }
        let project: String
        let currentTurn: String
        let skills: [String]
        let maxRuleCharacters: Int
        let maxEvidence: Int
        let maxDecisions: Int
        struct Sentence: Decodable { let terminators: String; let fullWidth: String; let closing: String; let abbreviations: [String] }
        let sentence: Sentence
        let cases: [Case]
        let kinds: [Kind]
        struct Recent: Decodable { let project: String; let expected: JSONValue }
        let decisions: JSONValue
        let recentDecisions: Recent
        let block: JSONValue
    }

    private struct ApplyCases: Decodable {
        struct Case: Decodable {
            let name: String; let recipe: String?; let edit: JSONValue; let expected: String?; let error: String?; let passage: String?; let offset: Int?
        }
        let recipe: String
        let maxPassages: Int
        let reasons: [String: String]
        let notSavedPrefix: String
        let cases: [Case]
    }

    private struct Replay: Decodable {
        struct Words: Decodable { let message: String; let reply: String; let rule: String }
        struct Undos: Decodable { let message: String; let reply: String; let rule: String; let evidence: JSONValue }
        struct Invalid: Decodable { let message: String; let reply: String; let rule: String; let skill: String }
        struct Approve: Decodable { let edit: JSONValue; let expectedContains: String }
        struct Reword: Decodable { let rule: String; let edit: JSONValue }
        struct NotSaved: Decodable { let edit: JSONValue; let reason: String }
        let thread: String
        let skill: String
        let words: Words
        let undos: Undos
        let invalid: Invalid
        let approve: Approve
        let reword: Reword
        let notSaved: NotSaved
    }

    private func cases() throws -> Cases { try FixtureLoader.decode(Cases.self, at: "fixtures/learnings/cases.json") }
    private func project(_ path: String) throws -> Project { try ProjectJSON.decode(FixtureLoader.data(path)) }

    /// What Settings shows of an edit that couldn't be saved: the new text, and passages taken out with nothing in their place.
    @Test func anEditsPreviewShowsWhatItAddsAndRemoves() {
        func edit(_ pairs: [(String, String)], append: String? = nil) -> JSONValue {
            .object(["replace": .array(pairs.map { .object(["old": .string($0.0), "new": .string($0.1)]) }), "append": append.map(JSONValue.string) ?? .null])
        }
        #expect(SkillPassages.preview(edit([("Loud beds.", "Quiet beds.")], append: "No drums.")) == .init(added: "Quiet beds.\nNo drums.", removed: ""))
        #expect(SkillPassages.preview(edit([("Loud beds.", ""), ("Fast cuts.", " \n")])) == .init(added: "", removed: "Loud beds.\nFast cuts."))
        #expect(SkillPassages.preview(edit([("Loud beds.", ""), ("Fast cuts.", "Slow cuts.")])) == .init(added: "Slow cuts.", removed: "Loud beds."))
    }

    @Test func validatesLearnOffersFromTheSharedVectors() throws {
        let vectors = try cases()
        #expect(AgentLearning.maxRuleCharacters == vectors.maxRuleCharacters)
        #expect(AgentLearning.maxEvidence == vectors.maxEvidence)
        #expect(String(String.UnicodeScalarView(AgentLearning.terminators)) == vectors.sentence.terminators)
        #expect(String(String.UnicodeScalarView(AgentLearning.fullWidthTerminators)) == vectors.sentence.fullWidth)
        #expect(String(String.UnicodeScalarView(AgentLearning.closingMarks)) == vectors.sentence.closing)
        #expect(AgentLearning.abbreviations == vectors.sentence.abbreviations)
        let thread = try project(vectors.project).agentThread
        for vector in vectors.cases {
            let offer = AgentLearning.offer(vector.learn, skills: Set(vectors.skills), thread: thread)
            let actual = try offer.map { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode($0)) } ?? .null
            #expect(actual == vector.expected, "\(vector.name)")
        }
    }

    @Test func namesChangeKindsAndRecentDecisions() throws {
        let vectors = try cases()
        for vector in vectors.kinds {
            let patch = vector.paths.map { AgentPatch(path: $0, before: .null, after: .null) }
            #expect(AgentLearning.kind(patch) == vector.kind, "\(vector.paths)")
        }
        let thread = try project(vectors.project).agentThread
        #expect(AgentLearning.maxDecisions == vectors.maxDecisions)
        #expect(JSONValue.array(AgentLearning.recentDecisions(thread)) == vectors.decisions)
        #expect(AgentLearning.requestBlock(turnId: vectors.currentTurn, skills: vectors.skills, thread: thread) == vectors.block)

        // An old edit undone after 20 newer keeps is listed first; Claude mode's automatic keep is no decision.
        let decided = try project(vectors.recentDecisions.project).agentThread
        #expect(JSONValue.array(AgentLearning.recentDecisions(decided)) == vectors.recentDecisions.expected)
        #expect(AgentLearning.recentDecisions(nil).isEmpty)
    }

    @Test func marksApprovedPassagesInTheSkillFromTheSharedVector() throws {
        struct Vector: Decodable {
            struct Item: Decodable { let id: String; let skill: String; let state: Learning.State; let passage: String; let offset: Int?; let approvedAt: Date }
            struct Expected: Decodable { let id: String; let line: Int; let passage: String }
            struct Day: Decodable { let approvedAt: String; let now: String; let day: String }
            let skill: String
            let markdown: String
            let learnings: [Item]
            let expected: [Expected]
            let note: String
            let days: [Day]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let vector = try decoder.decode(Vector.self, from: FixtureLoader.data("fixtures/learnings/notes-cases.json"))
        let learnings = vector.learnings.map { item in
            var learning = Learning(id: item.id, rule: item.passage, skill: item.skill, evidence: [], projectId: "p", turnId: "t1",
                                    connector: "claude-code", model: "default", createdAt: item.approvedAt, state: item.state)
            learning.passage = item.passage
            learning.offset = item.offset
            learning.approvedAt = item.approvedAt
            return learning
        }
        let notes = AgentLearning.learnedNotes(vector.markdown, skill: vector.skill, learnings: learnings)
        #expect(notes.map(\.id) == vector.expected.map(\.id))
        #expect(notes.map(\.line) == vector.expected.map(\.line))
        #expect(notes.map(\.passage) == vector.expected.map(\.passage))
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        for day in vector.days {
            let label = AgentLearning.learnedLabel(approvedAt: try #require(local.date(from: day.approvedAt)), now: try #require(local.date(from: day.now)))
            #expect(label == vector.note.replacingOccurrences(of: "{day}", with: day.day))
        }
    }

    @Test func onlyTheCreatorsKeepAndUndoAreDecisions() throws {
        let vectors = try cases()
        let project = try project(vectors.project)
        let automatic = try AgentTurns.keep(project, turnId: "t4", at: nil)
        #expect(!AgentLearning.recentDecisions(automatic.agentThread).contains { $0[ai: "changeId"] == .string("t4-c1") })
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let kept = try AgentTurns.keep(project, turnId: "t4", at: at)
        #expect(kept.agentThread?.turns.last?.changes.first?.decidedAt == at)
        #expect(AgentLearning.recentDecisions(kept.agentThread).first?[ai: "changeId"] == .string("t4-c1"))
        let undone = try AgentTurns.undo(project, plan: AgentTurns.planUndo(project, turnId: "t4", changeId: "t4-c1"), confirmed: true, at: at)
        let first = AgentLearning.recentDecisions(undone.agentThread).first
        #expect(first?[ai: "changeId"] == .string("t4-c1") && first?[ai: "decision"] == .string("undo"))
    }

    @Test func appliesQuotedPassagesFromTheSharedVectors() throws {
        let vectors = try FixtureLoader.decode(ApplyCases.self, at: "fixtures/learnings/apply-cases.json")
        #expect(SkillPassages.maxPassages == vectors.maxPassages)
        #expect(SkillPassages.notSavedPrefix == vectors.notSavedPrefix)
        for failure in SkillPassages.Failure.allCases { #expect(vectors.reasons[failure.rawValue] == failure.reason) }
        for vector in vectors.cases {
            let recipe = vector.recipe ?? vectors.recipe
            do {
                let applied = try SkillPassages.applied(vector.edit, to: recipe)
                #expect(applied.text == vector.expected, "\(vector.name)")
                if let offset = vector.offset { #expect(applied.offset == offset && applied.passage == vector.passage, "\(vector.name)") }
                #expect(vector.error == nil, "\(vector.name)")
            } catch {
                #expect(error.rawValue == vector.error, "\(vector.name)")
            }
        }
    }

    @Test func readsAndWritesTheLearningsFile() throws {
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: data) }
        let store = LearningsStore(data: data)
        #expect(try store.load().isEmpty)
        let sample = try FixtureLoader.data("fixtures/learnings/learnings.json")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try sample.write(to: store.file)
        let learnings = try store.load()
        #expect(learnings.map(\.state) == [.offered, .approved, .declined, .notSaved])
        #expect(learnings[1].evidence.map(\.changeId) == ["t2-c1", "t3-c1"])
        #expect(learnings[3].reason == "Claude quoted a passage that isn’t in the skill.")
        #expect(learnings.filter { $0.state == .offered }.count == LearningsStore.offeredCount(learnings))
        // An unchanged row rewrites the whole file through the store's writer; there is no bulk save (P6).
        _ = try store.update(learnings[0].id) { _ in }
        let written = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: store.file))
        #expect(written == (try JSONDecoder().decode(JSONValue.self, from: sample)))

        try Data("{\"schema\":\"voxclip-learnings/2\",\"learnings\":[]}".utf8).write(to: store.file)
        #expect(throws: LearningsStore.ReadError.self) { _ = try store.load() }
        let offer = try #require(AgentLearning.Offer(rule: "Keep it short.", skill: "hook",
                                                     evidence: [.init(kind: .said, turnId: "t1", summary: "Keep it short.")]))
        #expect(throws: LearningsStore.ReadError.self) {
            _ = try store.add(offer, projectId: "p", turnId: "t1", connector: "claude-code", model: "default", at: Date())
        }
        #expect(try String(contentsOf: store.file, encoding: .utf8).contains("voxclip-learnings/2"))
    }

    @Test func rewordsRetargetsDeclinesAndRestoresAnOffer() throws {
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: data) }
        let shared = try SharedResources.locate()
        let store = LearningsStore(data: data)
        let skills = SkillEditorStore(shared: shared.root, data: data)
        let offer = try #require(AgentLearning.Offer(rule: "Keep it short.", skill: "hook",
                                                     evidence: [.init(kind: .said, turnId: "t1", summary: "Keep it short.")]))
        let added = try store.add(offer, projectId: "p", turnId: "t1", connector: "claude-code", model: "default", at: Date())
        #expect(added.state == .offered)
        #expect(try store.reword(added.id, rule: "  Keep it under a minute.  ").rule == "Keep it under a minute.")
        #expect(throws: SkillEditorStore.EditError.self) { _ = try store.reword(added.id, rule: String(repeating: "x", count: 201)) }
        #expect(throws: SkillEditorStore.EditError.self) { _ = try store.retarget(added.id, skill: "missing", skills: skills) }
        #expect(try store.retarget(added.id, skill: "captions", skills: skills).skill == "captions")
        #expect(try store.decline(added.id).state == .declined)
        #expect(try store.restore(added.id).state == .offered)
        #expect(try store.load().map(\.rule) == ["Keep it under a minute."])
    }

    private struct Transitions: Decodable {
        struct From: Decodable { let state: Learning.State; let request: String?; let reason: String?; let reply: JSONValue?; let recipe: String?; let pending: Bool?; let manual: Manual?; let saved: Bool? }
        struct Manual: Decodable { let old: String; let new: String }
        struct Expect: Decodable {
            let state: Learning.State
            let request: String?
            let error: String?
            let discarded: Bool?
            let reply: Bool?
            let versions: Int?
            let passage: String?
            let version: Int?
            let reason: String?
            let pending: Bool?
            let offset: Int?
            let interrupted: Bool?
        }
        struct Case: Decodable {
            let name: String
            let from: From
            let op: String
            let rule: String?
            let skill: String?
            let request: String?
            let recipe: String?
            let skills: String?
            let expect: Expect
        }
        struct Hash: Decodable { let text: String; let sha256: String }
        let learning: JSONValue
        let edit: JSONValue
        let errors: [String: String]
        let reasons: [String: String]
        let cases: [Case]
        let recipeHash: Hash
    }

    @Test func approvalWritesAreCompareAndSetFromTheSharedVector() throws {
        let vector = try FixtureLoader.decode(Transitions.self, at: "fixtures/learnings/transitions.json")
        let shared = try SharedResources.locate()
        guard case .object(var base) = vector.learning, let id = base["id"]?.aiString else { Issue.record("No learning"); return }
        #expect(SkillPassages.hash(vector.recipeHash.text) == vector.recipeHash.sha256)
        let other = SkillPassages.hash("Another recipe.\n")
        for item in vector.cases {
            let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: data) }
            let store = LearningsStore(data: data)
            let skills = SkillEditorStore(shared: shared.root, data: data)
            base["state"] = .string(item.from.state.rawValue)
            base["request"] = item.from.request.map(JSONValue.string)
            base["reason"] = item.from.reason.map(JSONValue.string)
            base["reply"] = item.from.reply.map { $0 == .bool(true) ? vector.edit : $0 }
            let skill = try #require(base["skill"]?.aiString)
            if let manual = item.from.manual {
                let shipped = try #require(skills.library().entries.first { $0.name == skill }?.markdown)
                _ = try skills.save(shipped.replacingOccurrences(of: manual.old, with: manual.new), editing: skill)
            }
            let quoted = try #require(skills.library().entries.first { $0.name == skill }?.markdown)
            base["recipe"] = item.from.recipe.map { .string($0 == "other" ? other : SkillPassages.hash(quoted)) }
            if item.from.pending == true {
                // The mark Approve writes just before it saves the skill, with the passage and where it lands.
                let applied = try SkillPassages.applied(vector.edit, to: quoted)
                base["pending"] = .object(["skill": .string(skill), "sha256": .string(SkillPassages.hash(applied.text))])
                base["passage"] = applied.passage.map(JSONValue.string)
                base["offset"] = applied.offset.map { .number(Double($0)) }
            } else {
                base["pending"] = nil
                base["passage"] = nil
                base["offset"] = nil
            }
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            let file = JSONValue.object(["schema": .string(LearningsStore.schema), "learnings": .array([.object(base)])])
            try JSONEncoder().encode(file).write(to: store.file)
            let before = try #require(try store.load().first)
            if item.from.saved == true {
                let recipe = try #require(skills.library().entries.first { $0.name == before.skill }?.markdown)
                _ = try skills.save(try SkillPassages.apply(vector.edit, to: recipe), editing: before.skill)
            }
            // "none": no skill store; "empty": a store whose shipped skills are missing, so only the creator's own copies read.
            let opSkills: SkillEditorStore? = switch item.skills {
            case "none": nil
            case "empty": SkillEditorStore(shared: data.appending(path: "missing-shared"), data: data)
            default: skills
            }
            var thrown: String?
            var discarded = false
            do {
                switch item.op {
                case "begin":
                    _ = try store.begin(id, rule: item.rule ?? before.rule, skill: item.skill ?? before.skill,
                                        recipe: item.recipe == "other" ? other : SkillPassages.hash(quoted), skills: try #require(opSkills))
                case "record": _ = try store.record(id, request: item.request ?? "", reply: vector.edit)
                case "approve": _ = try store.approve(id, request: item.request ?? "", skills: try #require(opSkills))
                case "notSaved": _ = try store.notSaved(id, request: item.request ?? "", reason: "VoxClip couldn’t reach the connector.")
                case "reword": _ = try store.reword(id, rule: item.rule ?? "", skills: opSkills)
                case "retarget": _ = try store.retarget(id, skill: item.skill ?? "", skills: try #require(opSkills))
                case "decline": _ = try store.decline(id, skills: opSkills)
                case "recover": _ = try store.recover(skills: try #require(opSkills))
                case "load": break
                case "restore": _ = try store.restore(id, skills: opSkills)
                default: Issue.record("Unknown op \(item.op)")
                }
            } catch is LearningsStore.Superseded {
                discarded = true
            } catch let error as SkillEditorStore.EditError {
                thrown = error.message
            }
            let after = try #require(try store.load().first)
            #expect(after.state == item.expect.state, "\(item.name)")
            switch item.expect.request {
            case "new": #expect(after.request != nil && after.request != before.request, "\(item.name)")
            case "kept": #expect(after.request != nil && after.request == before.request, "\(item.name)")
            default: #expect(after.request == nil, "\(item.name)")
            }
            #expect(thrown == item.expect.error.flatMap { vector.errors[$0] }, "\(item.name)")
            #expect(discarded == (item.expect.discarded ?? false), "\(item.name)")
            if let reply = item.expect.reply { #expect((after.reply != nil) == reply, "\(item.name)") }
            if let interrupted = item.expect.interrupted { #expect(after.isInterrupted == interrupted, "\(item.name)") }
            if let pending = item.expect.pending { #expect((after.pending != nil) == pending, "\(item.name)") }
            if let reason = item.expect.reason { #expect(after.reason == vector.reasons[reason], "\(item.name)") }
            if let versions = item.expect.versions { #expect(try skills.history(before.skill).count == versions, "\(item.name)") }
            if let passage = item.expect.passage {
                #expect(after.passage == passage && after.version == item.expect.version && after.approvedAt != nil, "\(item.name)")
                if let offset = item.expect.offset { #expect(after.offset == offset, "\(item.name)") }
            }
        }
    }

    /// N4: two stores on one library take turns, so a Decline can't land between an approval's skill save and its final write.
    @Test func sameLibraryStoresTakeTurns() throws {
        let vector = try FixtureLoader.decode(Transitions.self, at: "fixtures/learnings/transitions.json")
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: data) }
        let first = LearningsStore(data: data), second = LearningsStore(data: data)
        let skills = SkillEditorStore(shared: try SharedResources.locate().root, data: data)
        let offer = try #require(AgentLearning.Offer(rule: "Keep music at least 12 dB under my voice.", skill: "music-bed",
                                                     evidence: [.init(kind: .said, turnId: "t1", summary: "Keep the music low.")]))
        let id = try first.add(offer, projectId: "p", turnId: "t1", connector: "claude-code", model: "default", at: Date()).id
        let recipe = SkillPassages.hash(try #require(skills.library().entries.first { $0.name == offer.skill }?.markdown))
        let request = try #require(try first.begin(id, rule: offer.rule, skill: offer.skill, recipe: recipe, skills: skills).request)
        _ = try first.record(id, request: request, reply: vector.edit)
        let done = DispatchSemaphore(value: 0)
        let outcome = OSAllocatedUnfairLock<String?>(initialState: nil)
        try first.serialized {
            DispatchQueue.global().async {
                let message: String
                do { message = "declined \(try second.decline(id).state)" } catch { message = (error as? SkillEditorStore.EditError)?.message ?? "\(error)" }
                outcome.withLock { $0 = message }
                done.signal()
            }
            #expect(done.wait(timeout: .now() + 0.3) == .timedOut, "The second store waits for the first")
            _ = try first.approve(id, request: request, skills: skills)
        }
        done.wait()
        #expect(outcome.withLock { $0 } == LearningsStore.alreadyApproved)
        #expect(try first.load().first?.state == .approved)
        #expect(try skills.history("music-bed").count == 1)
    }

    @Test func offersALearningFromTheCreatorsWords() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/learnings.json")
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: data) }
        let connector = ScriptedConnector(script: [{ request, model in
            let block = try #require(Self.learningsBlock(request.instruction))
            let turnID = try #require(block[ai: "turnId"].aiString)
            #expect(block[ai: "skills"].aiArray.contains(.string(replay.skill)))
            return Self.done(replay.words.reply, model: model, learn: [
                "rule": .string(replay.words.rule), "skill": .string(replay.skill),
                "evidence": .array([.object(["kind": .string("said"), "turnId": .string(turnID), "changeId": .null])]),
            ])
        }])
        let session = try learningSession(connector, data: data, thread: nil)
        await session.send(.init(text: replay.words.message))
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.state != .failed)
        let learnings = try LearningsStore(data: data).load()
        #expect(learnings.count == 1)
        let learning = try #require(learnings.first)
        #expect(learning.rule == replay.words.rule && learning.skill == replay.skill && learning.state == .offered)
        #expect(learning.turnId == turn.id && learning.projectId == session.project.id)
        #expect(learning.connector == "claude-code" && learning.model == "fixture")
        #expect(learning.evidence == [.init(kind: .said, turnId: turn.id, summary: replay.words.message)])
        let saved = try JSONEncoder().encode(session.project)
        #expect(!String(decoding: saved, as: UTF8.self).contains(replay.words.rule))
    }

    @Test func offersALearningFromTwoUndosAndDropsAnInvalidOffer() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/learnings.json")
        let vectors = try cases()
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: data) }
        let connector = ScriptedConnector(script: [
            { request, model in
                let block = try #require(Self.learningsBlock(request.instruction))
                #expect(block[ai: "decisions"] == vectors.decisions)
                return Self.done(replay.undos.reply, model: model, learn: [
                    "rule": .string(replay.undos.rule), "skill": .string(replay.skill), "evidence": replay.undos.evidence,
                ])
            },
            { _, model in
                Self.done(replay.invalid.reply, model: model, learn: [
                    "rule": .string(replay.invalid.rule), "skill": .string(replay.invalid.skill),
                    "evidence": .array([.object(["kind": .string("said"), "turnId": .string("t1"), "changeId": .null])]),
                ])
            },
        ])
        let session = try learningSession(connector, data: data, thread: try project(replay.thread).agentThread)
        await session.send(.init(text: replay.undos.message))
        await session.send(.init(text: replay.invalid.message), startsNewTurn: true)
        #expect(session.project.agentThread?.turns.last?.summary == replay.invalid.reply)
        #expect(session.project.agentThread?.turns.last?.state != .failed)
        let learnings = try LearningsStore(data: data).load()
        #expect(learnings.map(\.rule) == [replay.undos.rule])
        #expect(learnings.first?.evidence.map(\.summary) == ["Music · louder bed", "Music · louder bed"])
    }

    @Test func approvingWorksTheRuleIntoTheSkillAsANewVersion() async throws {
        let replay = try FixtureLoader.decode(Replay.self, at: "fixtures/agent-chat/replays/learnings.json")
        let shared = try SharedResources.locate()
        let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: data) }
        let store = LearningsStore(data: data)
        let skills = SkillEditorStore(shared: shared.root, data: data)
        let shipped = try #require(skills.library().entries.first { $0.name == replay.skill }?.markdown)

        func offer(_ rule: String) throws -> Learning {
            let offer = try #require(AgentLearning.Offer(rule: rule, skill: replay.skill,
                                                         evidence: [.init(kind: .said, turnId: "t1", summary: rule)]))
            return try store.add(offer, projectId: "p", turnId: "t1", connector: "claude-code", model: "fixture", at: Date())
        }
        func begin(_ learning: Learning) throws -> String {
            let recipe = try #require(skills.library().entries.first { $0.name == learning.skill }?.markdown)
            return try #require(try store.begin(learning.id, rule: learning.rule, skill: learning.skill, recipe: SkillPassages.hash(recipe),
                                                skills: skills).request)
        }
        func settle(_ learning: Learning, _ edit: JSONValue) throws -> Learning {
            let request = try begin(learning)
            #expect(try store.record(learning.id, request: request, reply: edit).reply == edit)
            return try store.approve(learning.id, request: request, skills: skills)
        }
        let connector = ScriptedConnector(script: [
            { request, model in
                #expect(request.tag == "learn-into-skill-v1" && request.exactSingleSend)
                #expect(request.instruction.contains(replay.words.rule))
                #expect(request.instruction.contains("Keep music well\\nunder the voice"))
                #expect(!request.system.contains(replay.words.rule))
                return RawCompletion(object: replay.notSaved.edit, model: model, stop: .complete)
            },
            { _, model in RawCompletion(object: replay.approve.edit, model: model, stop: .complete) },
            { request, model in
                #expect(request.instruction.contains(replay.reword.rule))
                return RawCompletion(object: replay.reword.edit, model: model, stop: .complete)
            },
        ])

        let first = try offer(replay.words.rule)
        let notSaved = try await AgentSkillDraft.prepareLearning(first, skills: skills, shared: shared, connector: connector)
        #expect(notSaved.maximumUSD == nil)
        let failed = try await settle(first, notSaved.sendEdit(approved: false))
        #expect(failed.state == .notSaved && failed.reason == replay.notSaved.reason)
        #expect(try skills.history(replay.skill).isEmpty)
        #expect(skills.library().entries.first { $0.name == replay.skill }?.markdown == shipped)

        let prepared = try await AgentSkillDraft.prepareLearning(failed, skills: skills, shared: shared, connector: connector)
        let approved = try await settle(first, prepared.sendEdit(approved: false))
        #expect(approved.state == .approved && approved.reason == nil)
        let recipe = try #require(skills.library().entries.first { $0.name == replay.skill })
        #expect(recipe.markdown.contains(replay.approve.expectedContains) && recipe.isOverride)
        #expect(try skills.history(replay.skill).map(\.markdown) == [shipped])

        let second = try store.reword(try offer(replay.words.rule).id, rule: replay.reword.rule)
        let reworded = try await AgentSkillDraft.prepareLearning(second, skills: skills, shared: shared, connector: connector)
        #expect(try await settle(second, reworded.sendEdit(approved: false)).state == .approved)
        let latest = try #require(skills.library().entries.first { $0.name == replay.skill }?.markdown)
        #expect(latest.hasSuffix(replay.reword.rule + "\n") && latest.contains(replay.approve.expectedContains))
        #expect(try skills.history(replay.skill).count == 2)

        let billed = ScriptedConnector(authMethod: "api_key", script: [{ request, model in
            #expect(request.agentChatKeyApproved && (request.claudeBudgetUSD ?? 0) > 0)
            return RawCompletion(object: replay.reword.edit, model: model, stop: .complete)
        }])
        let quote = try await AgentSkillDraft.prepareLearning(second, skills: skills, shared: shared, connector: billed)
        #expect((quote.maximumUSD ?? 0) > 0)
        await #expect(throws: SkillEditorStore.EditError.self) { _ = try await quote.sendEdit(approved: false) }
        #expect(await billed.requests.isEmpty)
        #expect(try await quote.sendEdit(approved: true, keyApproved: true) == replay.reword.edit)

        let declined = try store.decline(try offer("Keep music out of quiet lines.").id)
        #expect(declined.state == .declined)
        #expect(try store.load().map(\.state) == [.approved, .approved, .declined])
    }

    private func learningSession(_ connector: ScriptedConnector, data: URL, thread: AgentThread?) throws -> AgentChatSession {
        var project = try project("fixtures/projects/clip-from-long-take.voxclip")
        if let thread { project.agentThread = thread }
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        session.learnings = LearningsStore(data: data)
        return session
    }

    private nonisolated static func done(_ say: String, model: String, learn: [String: JSONValue]) -> RawCompletion {
        RawCompletion(object: .object(["say": .string(say), "calls": .array([]), "done": .bool(true), "learn": .object(learn)]),
                      model: model, stop: .complete)
    }

    private nonisolated static func learningsBlock(_ instruction: String) -> JSONValue? {
        guard let heading = instruction.range(of: "SKILLS AND RECENT KEEP AND UNDO DECISIONS (data)\n") else { return nil }
        let line = instruction[heading.upperBound...].prefix { $0 != "\n" }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
    }
}
