import Foundation
import SQLite3
import XCTest

/// `PeopleDB` 的迁移与稳定性单元测试。每个用例在独立临时目录里跑，不碰正式人物库。
final class PeopleDBTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("beanpod-people-test-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func openDB() throws -> PeopleDB {
        try PeopleDB(folder: tempDir.appendingPathComponent("People", isDirectory: true))
    }

    /// 同一显示名的两个人可以共存，改名沿用 UUID。
    func testSameNameCoexistsAndRenameKeepsUUID() throws {
        let db = try openDB()
        let a = try db.createPerson(displayName: "王总", status: .confirmed)
        let b = try db.createPerson(displayName: "王总", status: .confirmed)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(try db.listPersons().filter { $0.displayName == "王总" }.count, 2)

        try db.renamePerson(id: a.id, to: "老王")
        let renamed = try XCTUnwrap(try db.person(id: a.id))
        XCTAssertEqual(renamed.displayName, "老王")
        XCTAssertEqual(renamed.id, a.id, "改名应沿用 UUID")
        XCTAssertEqual(try db.person(id: b.id)?.displayName, "王总")
    }

    /// 陌生人编号单调递增且不回收（删除最高编号后新建仍取下一个）。
    func testStrangerIndexNeverRecycled() throws {
        let db = try openDB()
        let a = try db.createPerson(displayName: "", status: .pending)
        let b = try db.createPerson(displayName: "", status: .pending)
        XCTAssertEqual(a.strangerIndex, 0)
        XCTAssertEqual(b.strangerIndex, 1)
        XCTAssertEqual(a.strangerLabel, "A")
        XCTAssertEqual(b.strangerLabel, "B")

        try db.deletePerson(id: b.id)
        let c = try db.createPerson(displayName: "", status: .pending)
        XCTAssertEqual(c.strangerIndex, 2, "编号不得回收")
        XCTAssertEqual(c.strangerLabel, "C")
    }

    /// 重启（关库再开库）后数据与编号保持稳定。
    func testReopenKeepsPersonsSamplesAndIndices() throws {
        let folder = tempDir.appendingPathComponent("People", isDirectory: true)
        var db = try PeopleDB(folder: folder)
        let p = try db.createPerson(displayName: "陈工", status: .confirmed)
        let sample = VoiceSample(
            id: UUID(), personID: p.id, sourceKind: .recordingSpan, recordingID: 1,
            startMs: 1000, endMs: 4000, managedFile: nil, channel: .nearField,
            confirmed: true, modelVersion: "cam++", contentHash: "abc")
        try db.addSample(sample, embedding: [0.1, 0.2, 0.3])
        // 让 deinit 关闭连接
        db = try PeopleDB(folder: folder)

        let persons = try db.listPersons()
        XCTAssertEqual(persons.count, 1)
        XCTAssertEqual(persons[0].displayName, "陈工")
        XCTAssertEqual(persons[0].strangerIndex, p.strangerIndex)
        let samples = try db.listSamples(personID: p.id)
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples[0].contentHash, "abc")
        let embs = try db.embeddings(personID: p.id)
        XCTAssertEqual(embs.count, 1)
        XCTAssertEqual(embs[0], [0.1, 0.2, 0.3])
    }

    /// 「我」全局至多一人。
    func testIsMeUnique() throws {
        let db = try openDB()
        let a = try db.createPerson(displayName: "甲")
        let b = try db.createPerson(displayName: "乙")
        try db.setMe(id: a.id)
        XCTAssertEqual(try db.person(id: a.id)?.isMe, true)
        try db.setMe(id: b.id)
        XCTAssertEqual(try db.person(id: a.id)?.isMe, false)
        XCTAssertEqual(try db.person(id: b.id)?.isMe, true)
    }

    /// 旧版本（user_version=0）空库会建表；高版本直接报可恢复错误，不清空。
    func testSchemaMigrationAndTooNew() throws {
        let folder = tempDir.appendingPathComponent("People", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dbURL = folder.appendingPathComponent("people.sqlite")
        // 手工造一个 user_version=0 的空库
        var raw: OpaquePointer?
        sqlite3_open_v2(dbURL.path, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        sqlite3_close(raw)
        let db = try PeopleDB(folder: folder)
        _ = try db.createPerson(displayName: "甲")
        XCTAssertEqual(try db.listPersons().count, 1)

        // 抬到 999 后重开应抛 tooNew
        var raw2: OpaquePointer?
        sqlite3_open_v2(dbURL.path, &raw2, SQLITE_OPEN_READWRITE, nil)
        sqlite3_exec(raw2, "PRAGMA user_version=999;", nil, nil, nil)
        sqlite3_close(raw2)
        XCTAssertThrowsError(try PeopleDB(folder: folder)) { error in
            guard case PeopleDB.Error.tooNew(let v) = error else {
                return XCTFail("应抛 tooNew，实际 \(error)")
            }
            XCTAssertEqual(v, 999)
        }

        // 数据仍在，未被清空（用原生 SQLite 直接查）
        var raw3: OpaquePointer?
        sqlite3_open_v2(dbURL.path, &raw3, SQLITE_OPEN_READWRITE, nil)
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(raw3, "SELECT COUNT(*) FROM persons;", -1, &stmt, nil)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 1, "人物数据不得被静默清空")
        sqlite3_finalize(stmt)
        sqlite3_close(raw3)
    }

    /// 损坏的数据库文件要报错而不是静默重建。
    func testCorruptDBThrows() throws {
        let folder = tempDir.appendingPathComponent("People", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dbURL = folder.appendingPathComponent("people.sqlite")
        try Data("这不是一个 SQLite 文件".utf8).write(to: dbURL)
        XCTAssertThrowsError(try PeopleDB(folder: folder))
    }

    /// 重复整批写发言不残留脏数据（事务替换）。
    func testReplaceUtterancesIsAtomic() throws {
        let db = try openDB()
        let u1 = Utterance(id: UUID(), recordingID: 7, audioFingerprint: "f", startMs: 0, endMs: 1000, localSpeaker: 0, overlap: false, personID: nil, source: "auto", score: 0.9, modelVersion: "v1")
        let u2 = Utterance(id: UUID(), recordingID: 7, audioFingerprint: "f", startMs: 1000, endMs: 2000, localSpeaker: 1, overlap: false, personID: nil, source: "auto", score: 0.8, modelVersion: "v1")
        try db.replaceUtterances(recordingID: 7, [u1, u2])
        XCTAssertEqual(try db.listUtterances(recordingID: 7).count, 2)
        try db.replaceUtterances(recordingID: 7, [u1])
        XCTAssertEqual(try db.listUtterances(recordingID: 7).count, 1)
        XCTAssertEqual(try db.listUtterances(recordingID: 7)[0].id, u1.id)
    }

    /// 彻底删除一条录音时，级联清掉它的发言、资料与源自它的声音样本；独立导入的样本不受影响。
    func testDeleteRecordingDataCascades() throws {
        let db = try openDB()
        let p = try db.createPerson(displayName: "李四", status: .confirmed)
        let recSample = VoiceSample(
            id: UUID(), personID: p.id, sourceKind: .recordingSpan, recordingID: 42,
            startMs: 0, endMs: 3000, managedFile: nil, channel: .nearField,
            confirmed: false, modelVersion: "cam++", contentHash: "r")
        let imported = VoiceSample(
            id: UUID(), personID: p.id, sourceKind: .importedFile, recordingID: nil,
            startMs: 0, endMs: 5000, managedFile: nil, channel: .nearField,
            confirmed: true, modelVersion: "cam++", contentHash: "i")
        try db.addSample(recSample, embedding: nil)
        try db.addSample(imported, embedding: nil)
        try db.upsertInsight(PersonInsight(
            id: UUID(), personID: p.id, kind: .commitment, text: "下周交报告",
            recordingID: 42, startMs: 1000, endMs: 2000, occurredAt: .now,
            editedByUser: false, modelVersion: "v1", stale: false))
        let u = Utterance(id: UUID(), recordingID: 42, audioFingerprint: "f", startMs: 0, endMs: 3000, localSpeaker: 0, overlap: false, personID: p.id, source: "auto", score: 0.9, modelVersion: "v1")
        try db.replaceUtterances(recordingID: 42, [u])

        try db.deleteRecordingData(recordingID: 42)

        XCTAssertTrue(try db.listUtterances(recordingID: 42).isEmpty, "该录音的发言应清空")
        XCTAssertTrue(try db.listInsights(personID: p.id).isEmpty, "该录音的资料应清空")
        let samples = try db.listSamples(personID: p.id)
        XCTAssertEqual(samples.count, 1, "只应留下独立导入的样本")
        XCTAssertEqual(samples[0].id, imported.id)
    }

    /// 两卡合并把样本/发言/资料归主卡、删次卡；撤销后次卡连同原有派生数据原样还原。
    func testMergeAndUndoMerge() throws {
        let db = try openDB()
        let a = try db.createPerson(displayName: "陈工", status: .confirmed)
        let b = try db.createPerson(displayName: "陈总", status: .confirmed)
        let sample = VoiceSample(
            id: UUID(), personID: b.id, sourceKind: .recordingSpan, recordingID: 8,
            startMs: 0, endMs: 3000, managedFile: nil, channel: .nearField,
            confirmed: true, modelVersion: "cam++", contentHash: "b")
        try db.addSample(sample, embedding: [0.5])
        try db.upsertInsight(PersonInsight(
            id: UUID(), personID: b.id, kind: .topic, text: "聊了报价",
            recordingID: 8, startMs: 0, endMs: 3000, occurredAt: .now,
            editedByUser: false, modelVersion: "v1", stale: false))
        let u = Utterance(id: UUID(), recordingID: 8, audioFingerprint: "f", startMs: 0, endMs: 3000, localSpeaker: 1, overlap: false, personID: b.id, source: "auto", score: 0.9, modelVersion: "v1")
        try db.replaceUtterances(recordingID: 8, [u])

        let logID = try db.mergePersons(primary: a.id, secondary: b.id)
        XCTAssertNil(try db.person(id: b.id), "次卡应删除")
        XCTAssertEqual(try db.listSamples(personID: a.id).count, 1)
        XCTAssertEqual(try db.listInsights(personID: a.id).count, 1)
        XCTAssertEqual(try db.listUtterancesForPerson(personID: a.id).count, 1)

        try db.undoMerge(logID: logID)
        guard let restored = try db.person(id: b.id) else { return XCTFail("撤销后次卡应还原") }
        XCTAssertEqual(restored.displayName, "陈总")
        XCTAssertEqual(restored.strangerIndex, b.strangerIndex, "撤销应沿用原编号，不占用新编号")
        XCTAssertEqual(try db.listSamples(personID: b.id).count, 1)
        XCTAssertEqual(try db.listInsights(personID: b.id).count, 1)
        XCTAssertEqual(try db.listUtterancesForPerson(personID: b.id).count, 1)
        XCTAssertEqual(try db.listSamples(personID: a.id).count, 0)
    }

    /// 重转写只替换自动归属，人工 `manual` 归属原样保留。
    func testReplaceAutoUtterancesPreservesManual() throws {
        let db = try openDB()
        let p = try db.createPerson(displayName: "老王", status: .confirmed)
        let manual = Utterance(id: UUID(), recordingID: 9, audioFingerprint: "f", startMs: 0, endMs: 2000, localSpeaker: 0, overlap: false, personID: p.id, source: "manual", score: 1, modelVersion: "")
        try db.replaceUtterances(recordingID: 9, [manual])

        let auto = Utterance(id: UUID(), recordingID: 9, audioFingerprint: "f", startMs: 2000, endMs: 4000, localSpeaker: 1, overlap: false, personID: nil, source: "auto", score: 0, modelVersion: "cam++")
        try db.replaceAutoUtterances(recordingID: 9, [auto])

        let utts = try db.listUtterances(recordingID: 9)
        XCTAssertEqual(utts.filter { $0.source == "manual" }.count, 1, "manual 归属应保留")
        XCTAssertEqual(utts.filter { $0.source == "auto" }.count, 1)
        XCTAssertEqual(utts.first(where: { $0.source == "manual" })?.personID, p.id)
    }

    /// 批量把某本地说话人尚未归属的发言整批归属到某人，不影响已有人工归属。
    func testAssignUtterancesByLocalSpeaker() throws {
        let db = try openDB()
        let p = try db.createPerson(displayName: "", status: .pending)
        let u1 = Utterance(id: UUID(), recordingID: 10, audioFingerprint: "f", startMs: 0, endMs: 1000, localSpeaker: 0, overlap: false, personID: nil, source: "auto", score: 0.5, modelVersion: "cam++")
        let u2 = Utterance(id: UUID(), recordingID: 10, audioFingerprint: "f", startMs: 1000, endMs: 2000, localSpeaker: 0, overlap: false, personID: nil, source: "auto", score: 0.5, modelVersion: "cam++")
        try db.replaceUtterances(recordingID: 10, [u1, u2])
        try db.assignUtterancesByLocalSpeaker(recordingID: 10, localSpeaker: 0, personID: p.id)
        let utts = try db.listUtterances(recordingID: 10)
        XCTAssertTrue(utts.allSatisfy { $0.personID == p.id })
    }

    /// 人物资料软删除后，重跑模型不会把它恢复；重跑只清自动条目、不动人工条目。
    func testInsightsHideAndReplaceAuto() throws {
        let db = try openDB()
        let p = try db.createPerson(displayName: "李总", status: .confirmed)
        let auto = PersonInsight(id: UUID(), personID: p.id, kind: .bio, text: "自动背景", recordingID: 11, startMs: 0, endMs: 1000, occurredAt: .now, editedByUser: false, modelVersion: "v1", stale: false)
        let manual = PersonInsight(id: UUID(), personID: p.id, kind: .commitment, text: "人工改过的待办", recordingID: 11, startMs: 0, endMs: 1000, occurredAt: .now, editedByUser: true, modelVersion: "v1", stale: false)
        try db.upsertInsight(auto)
        try db.upsertInsight(manual)

        try db.hideInsight(id: manual.id)
        XCTAssertTrue(try db.listInsights(personID: p.id).first(where: { $0.id == manual.id })?.stale == true)

        // 重跑：清自动、插新的自动条目，人工（已软删）不受影响
        let fresh = PersonInsight(id: UUID(), personID: p.id, kind: .topic, text: "新的自动条目", recordingID: 11, startMs: 0, endMs: 1000, occurredAt: .now, editedByUser: false, modelVersion: "v1", stale: false)
        try db.replaceAutoInsights(recordingID: 11, [fresh])
        let after = try db.listInsights(personID: p.id)
        XCTAssertFalse(after.contains { $0.id == auto.id }, "旧自动条目应被替换")
        XCTAssertTrue(after.contains { $0.id == manual.id && $0.stale }, "软删的人工条目不得被恢复")
        XCTAssertTrue(after.contains { $0.id == fresh.id })
    }

    /// 造一个真正的 v1 库：persons 没有 avatar_key，user_version=1，带一条旧格式 merge_log。
    private func makeV1Library() throws -> URL {
        let folder = tempDir.appendingPathComponent("PeopleV1", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("people.sqlite")
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else { throw NSError(domain: "v1", code: 1) }
        defer { sqlite3_close(handle) }
        let primary = UUID(), secondary = UUID()
        let schema = """
        CREATE TABLE persons (id TEXT PRIMARY KEY, display_name TEXT NOT NULL DEFAULT '', stranger_index INTEGER NOT NULL,
          color_index INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT 'pending', is_me INTEGER NOT NULL DEFAULT 0,
          note TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL, last_met_at REAL);
        CREATE TABLE voice_samples (id TEXT PRIMARY KEY, person_id TEXT NOT NULL, source_kind TEXT NOT NULL, recording_id INTEGER,
          start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, managed_file TEXT, channel TEXT NOT NULL DEFAULT 'unknown',
          confirmed INTEGER NOT NULL DEFAULT 0, model_version TEXT NOT NULL DEFAULT '', embedding BLOB, content_hash TEXT NOT NULL DEFAULT '');
        CREATE TABLE utterances (id TEXT PRIMARY KEY, recording_id INTEGER NOT NULL, audio_fingerprint TEXT NOT NULL,
          start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, local_speaker INTEGER NOT NULL, overlap INTEGER NOT NULL DEFAULT 0,
          person_id TEXT, source TEXT NOT NULL DEFAULT 'auto', score REAL NOT NULL DEFAULT 0, model_version TEXT NOT NULL DEFAULT '');
        CREATE TABLE person_insights (id TEXT PRIMARY KEY, person_id TEXT NOT NULL, kind TEXT NOT NULL, text TEXT NOT NULL,
          recording_id INTEGER, start_ms INTEGER, end_ms INTEGER, occurred_at REAL, edited_by_user INTEGER NOT NULL DEFAULT 0,
          model_version TEXT NOT NULL DEFAULT '', stale INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE jobs_and_audits (id TEXT PRIMARY KEY, kind TEXT NOT NULL, input_fingerprint TEXT, model_version TEXT,
          rule_version TEXT, progress REAL, failure TEXT, rejected_pairs TEXT, payload TEXT, created_at REAL NOT NULL);
        INSERT INTO persons(id,display_name,stranger_index,color_index,status,is_me,note,created_at,last_met_at)
          VALUES('\(primary.uuidString)','老王',0,0,'confirmed',0,'',1000,2000);
        INSERT INTO jobs_and_audits(id,kind,payload,created_at) VALUES('old-log','merge_log',
          '{"primary":"\(primary.uuidString)","secondary":"\(secondary.uuidString)","secondaryFields":{"displayName":"旧人","strangerIndex":1,"colorIndex":1,"status":"pending","isMe":false,"note":"","createdAt":1000,"lastMetAt":null},"samples":[],"utterances":[],"insights":[]}', 1001);
        PRAGMA user_version = 1;
        """
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else { throw NSError(domain: "v1", code: 2) }
        return folder
    }

    func testV1MigrationAddsAvatarKeyAndKeepsLegacyMergeLog() throws {
        let folder = try makeV1Library()
        let db = try PeopleDB(folder: folder)
        XCTAssertEqual(PeopleDB.schemaVersion, 2)
        let persons = try db.listPersons()
        XCTAssertEqual(persons.count, 1)
        XCTAssertEqual(persons[0].displayName, "老王")
        XCTAssertEqual(persons[0].avatarKey, "")
        // 用新的连接读 user_version，确认迁移真的落盘。
        var handle: OpaquePointer?
        sqlite3_open(folder.appendingPathComponent("people.sqlite").path, &handle)
        defer { if let handle { sqlite3_close(handle) } }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &stmt, nil)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 2)
        sqlite3_finalize(stmt)
        // 旧格式 merge_log 缺新字段也能解码。
        XCTAssertEqual(try db.pendingMergeLogs().count, 1)
    }

    func testV1UpgradeSnapshotsManagedFilesAndCommittedWAL() throws {
        let fixture = try makeV1Library()
        let fm = FileManager.default
        let people = tempDir.appendingPathComponent("People")
        try fm.moveItem(at: fixture, to: people)
        let recordings = tempDir.appendingPathComponent("Recordings")
        try fm.createDirectory(at: recordings, withIntermediateDirectories: false)
        let recording = Recording(id: 42, size: 4, date: nil, duration: 1)
        let index = try JSONEncoder().encode([recording])
        try index.write(to: recordings.appendingPathComponent("library.json"))
        let audio = Data([1, 2, 3, 4])
        try audio.write(to: recordings.appendingPathComponent("42.wav"))

        var writer: OpaquePointer?
        let file = people.appendingPathComponent("people.sqlite")
        XCTAssertEqual(sqlite3_open(file.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; UPDATE persons SET note='WAL data';", nil, nil, nil), SQLITE_OK)
        let appDatabase = try PeopleDB(folder: people, migrationRoot: tempDir)
        XCTAssertEqual(try appDatabase.listPersons().first?.note, "WAL data")
        let backups = tempDir.appendingPathComponent("UpgradeBackups")
        let snapshot = try XCTUnwrap(fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).first)
        XCTAssertTrue(snapshot.lastPathComponent.hasPrefix("schema-1-"))
        XCTAssertEqual(try Data(contentsOf: snapshot.appendingPathComponent("Recordings/library.json")), index)
        XCTAssertEqual(try Data(contentsOf: snapshot.appendingPathComponent("Recordings/42.wav")), audio)
        let manifest = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: snapshot.appendingPathComponent("SHA256.json")))
        XCTAssertEqual(Set(manifest.keys), ["People/people.sqlite", "Recordings/library.json", "Recordings/42.wav"])
        let dbCopy = snapshot.appendingPathComponent("People/people.sqlite")
        var readOnly: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbCopy.path, &readOnly, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(readOnly, "PRAGMA quick_check;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(readOnly)
        XCTAssertFalse(fm.fileExists(atPath: dbCopy.path + "-wal"))
        XCTAssertFalse(fm.fileExists(atPath: dbCopy.path + "-shm"))
        let restoreDir = tempDir.appendingPathComponent("RestoredPeople")
        try fm.copyItem(at: snapshot.appendingPathComponent("People"), to: restoreDir)
        let restored = try PeopleDB(folder: restoreDir)
        XCTAssertEqual(try restored.listPersons().first?.note, "WAL data")
        XCTAssertEqual(try restored.pendingMergeLogs().count, 1)
    }

    func testV1UpgradeFailureLeavesOriginalSchemaAndIndexUnmodified() throws {
        let folder = try makeV1Library()
        let index = tempDir.appendingPathComponent("Recordings/library.json")
        try FileManager.default.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: false)
        let brokenIndex = Data("not-json".utf8)
        try brokenIndex.write(to: index)
        let dbFile = folder.appendingPathComponent("people.sqlite")
        let old = try Data(contentsOf: dbFile)
        XCTAssertThrowsError(try PeopleDB(folder: folder, migrationRoot: tempDir)) { error in
            guard case PeopleDB.Error.upgrade = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: dbFile), old)
        XCTAssertEqual(try Data(contentsOf: index), brokenIndex)
        let backups = tempDir.appendingPathComponent("UpgradeBackups")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: backups.path).isEmpty)
    }

    func testMergePromotesSamplesAndUndoRestoresEverything() throws {
        let db = try openDB()
        let older = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        let primary = try db.createPerson(displayName: "主卡", status: .confirmed)
        let secondary = try db.createPerson(displayName: "", status: .pending)
        try db.setLastMet(id: primary.id, older)
        try db.setLastMet(id: secondary.id, newer)
        let sample = VoiceSample(id: UUID(), personID: secondary.id, sourceKind: .recordingSpan, recordingID: 7,
                                 startMs: 0, endMs: 4000, managedFile: nil, channel: .nearField,
                                 confirmed: false, modelVersion: "cam++", contentHash: "merge-sample")
        try db.addSample(sample, embedding: [1, 0, 0])

        let log = try db.mergePersons(primary: primary.id, secondary: secondary.id)
        XCTAssertNil(try db.person(id: secondary.id))
        XCTAssertEqual(try db.listSamples(personID: primary.id).first?.confirmed, true)
        XCTAssertEqual(try db.person(id: primary.id)?.lastMetAt, newer)

        try db.undoMerge(logID: log)
        XCTAssertNotNil(try db.person(id: secondary.id))
        XCTAssertEqual(try db.listSamples(personID: secondary.id).first?.confirmed, false)
        XCTAssertEqual(try db.person(id: primary.id)?.lastMetAt, older)
        XCTAssertTrue(try db.pendingMergeLogs().isEmpty)
    }

    func testUndoMergeRestoresNilLastMetAt() throws {
        let db = try openDB()
        let primary = try db.createPerson(displayName: "主卡", status: .confirmed)
        let secondary = try db.createPerson(displayName: "", status: .pending)
        // 主卡从未见过面；合并取次卡时间，撤销后必须精确还原成 NULL。
        XCTAssertNil(try db.person(id: primary.id)?.lastMetAt)
        try db.setLastMet(id: secondary.id, Date(timeIntervalSince1970: 3_000))
        let log = try db.mergePersons(primary: primary.id, secondary: secondary.id)
        XCTAssertNotNil(try db.person(id: primary.id)?.lastMetAt)
        try db.undoMerge(logID: log)
        XCTAssertNil(try db.person(id: primary.id)?.lastMetAt)
        XCTAssertNotNil(try db.person(id: secondary.id))
    }

    /// 用应用自己的 PeopleDB 建两张测试卡：一张已确认、一张待认识，供 UI 点验前确认可读。
    func testTwoCardsCreatedByPeopleDBAreReadable() throws {
        let db = try openDB()
        let confirmed = try db.createPerson(displayName: "老王", status: .confirmed)
        let pending = try db.createPerson(displayName: "", status: .pending)
        let all = try db.listPersons()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.first(where: { $0.id == confirmed.id })?.status, .confirmed)
        XCTAssertEqual(all.first(where: { $0.id == pending.id })?.status, .pending)
        XCTAssertEqual(try db.personID(recordingID: 77, localSpeaker: 2), nil)
    }

    func testPersonIDPrefersManualAttribution() throws {
        let db = try openDB()
        let auto = try db.createPerson(displayName: "", status: .pending)
        let manual = try db.createPerson(displayName: "老朋友", status: .confirmed)
        let u1 = Utterance(id: UUID(), recordingID: 42, audioFingerprint: "f", startMs: 0, endMs: 1000,
                           localSpeaker: 3, overlap: false, personID: auto.id, source: "auto", score: 0.6, modelVersion: "v1")
        let u2 = Utterance(id: UUID(), recordingID: 42, audioFingerprint: "f", startMs: 1000, endMs: 2000,
                           localSpeaker: 3, overlap: false, personID: manual.id, source: "manual", score: 1, modelVersion: "v1")
        try db.replaceUtterances(recordingID: 42, [u1, u2])
        XCTAssertEqual(try db.personID(recordingID: 42, localSpeaker: 3), manual.id)
        XCTAssertNil(try db.personID(recordingID: 42, localSpeaker: 9))
    }
}
