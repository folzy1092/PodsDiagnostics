import Foundation
import XCTest
@testable import PodsDiagnostics

final class ObservationTests: XCTestCase {
    private final class Clock { var t = 0.0 }
    private func engine(_ clock: Clock, seconds: Int = 60) -> ObservationEngine {
        ObservationEngine(run: ObservationRun(mode: .anc, plannedSeconds: seconds), now: { clock.t })
    }
    private func measured(_ spans: [(Double,Double)], _ seconds: Double, mode: ListeningMode = .anc) -> ObservationRun {
        var r = ObservationRun(mode: mode); r.observedSeconds = seconds; r.phase = .saved; r.stopReason = .user; r.confirmation = spans.isEmpty ? .silent : .marked
        r.marks = spans.map { ObservationMark(symptom:.crackle,kind:.series,startSec:$0.0,endSec:$0.1) }; return r
    }
    private func session(_ runs: [ObservationRun]) -> DiagnosticSession { var s = DiagnosticSession(appBuild:"test",osVersion:"test"); s.runs = runs; return s }
    func testTouchDownTimestampsBeforeLatestRefreshAndNoStaleInput() {
        let c = Clock(), e = engine(c,seconds:30); c.t = 10; e.start(); c.t = 20; e.tick(); e.toggle(.crackle,atUptime: 16.25)
        XCTAssertEqual(e.run.marks[0].startSec,1.25); XCTAssertEqual(e.run.observedSeconds,5); e.click(.hum,atUptime: 16.2); e.click(.hum,atUptime: 14.5); e.toggle(.crackle,atUptime: 17.45); XCTAssertEqual(e.run.marks.count,1); XCTAssertEqual(e.run.marks[0].endSec!,2.45,accuracy:1e-10)
        c.t = 46; e.click(.hum,atUptime: 44.75); XCTAssertEqual(e.phase,.review); XCTAssertEqual(e.run.marks.last?.startSec,29.75); e.click(.hum,atUptime:44.95); XCTAssertEqual(e.run.marks.count,2)
    }
    func testSwitchSoundDoesNotFabricateCoverageAfterStabilization() throws {
        let c = Clock(), e = engine(c,seconds:30); e.start(alreadyHearing:.hum); c.t = 35; e.tick(); XCTAssertEqual(e.run.marks.count,1); XCTAssertEqual(e.run.marks[0].kind,.transition); try e.confirm(.silent)
        var a = ObservationStats(); a.add(e.run,symptom:.hum); XCTAssertEqual(a.starts,0); XCTAssertEqual(a.coveredSeconds,0)
    }
    func testCombinedClickNeverBecomesOther() {
        var r = measured([],30)
        r.confirmation = .marked
        r.marks = [.init(symptom: .both, kind: .click, startSec: 4)]
        for symptom in [Symptom.crackle, .hum, .other] {
            var stats = ObservationStats()
            stats.add(r, symptom: symptom)
            XCTAssertEqual(stats.clicks, symptom == .other ? 0 : 1)
        }
        XCTAssertFalse(ReportBuilder.serviceText(session([r])).contains("Другое"))
    }

    func testGroupRequiresMatchingConditions() {
        var a = measured([(1, 5)], 60)
        a.conditions.room = "Кухня"
        var b = measured([], 60)
        b.conditions.room = " кухня "
        XCTAssertEqual(ReportGroup(a), ReportGroup(b))
        b.conditions.room = "Зал"
        XCTAssertNotEqual(ReportGroup(a), ReportGroup(b))
        let text = ReportBuilder.summary(session([a,b]))
        XCTAssertFalse(text.contains("120,0 с"))
        XCTAssertTrue(text.contains("Помещение: кухня"))
        XCTAssertTrue(text.contains("Помещение: зал"))
        b.conditions = a.conditions
        b.conditions.bothWorn = false
        XCTAssertNotEqual(ReportGroup(a), ReportGroup(b))
        b.conditions = a.conditions
        b.conditions.rightTip = "L"
        XCTAssertNotEqual(ReportGroup(a), ReportGroup(b))
    }

    func testCSVPreservesSilentAndUnknownRunsWithoutInventingEvents() throws {
        let silent = measured([], 60)
        var unknown = measured([], 13)
        unknown.confirmation = nil
        unknown.phase = .review
        let csv = try ReportBuilder.export(session([silent, unknown]), format: .csv)
        let rows = String(decoding: csv, as: UTF8.self).components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows[1].contains("\"60.0\",\"silent\""))
        XCTAssertTrue(rows[2].contains("\"13.0\",\"\""))
        XCTAssertTrue(rows.allSatisfy { $0.components(separatedBy: "\",\"").count == 18 })
    }

    func testControlT01() {
        let r = measured([(2,7),(12,17),(22,27),(32,37)],40); var a = ObservationStats(); a.add(r,symptom:.crackle)
        XCTAssertEqual(a.durations,[5,5,5,5]); XCTAssertEqual(a.pauses,[5,5,5]); XCTAssertEqual(a.periods,[10,10,10]); XCTAssertEqual(a.medianPeriod,10); XCTAssertEqual(a.medianDuration,5); XCTAssertEqual(a.medianPause,5); XCTAssertEqual(a.mad,0); XCTAssertEqual(a.rate,6); XCTAssertEqual(a.fraction,0.5)
    }
    func testT02NoMarkIsNotAutomaticallySilence() throws {
        for c in [Optional<Confirmation>.none,.silent,.missed,.unsure] {
            let clock = Clock(), e = engine(clock); e.start(); clock.t = 10; e.stop(.user)
            if let c { try e.confirm(c) }; let report = ReportBuilder.summary(session([e.run])); var a = ObservationStats(); a.add(e.run,symptom:.crackle)
            XCTAssertEqual(a.rate,c == .silent ? 0 : nil); XCTAssertEqual(e.run.confirmation,c); XCTAssertTrue(report.contains(c?.label ?? "нет подтверждения")); XCTAssertEqual(report.contains("симптом воспроизвести не удалось"),c == .silent)
        }
        let clock = Clock(), e = engine(clock); e.start(); clock.t = 10; e.stop(.user); XCTAssertThrowsError(try e.confirm(.marked)); XCTAssertEqual(e.phase,.review)
    }
    func testT03IncompleteOnlyExcludesDependentMetrics() throws {
        let clock = Clock(), e = engine(clock,seconds:30); e.start(alreadyHearing:.crackle); clock.t = 5; e.alreadyAtObservationStart(.crackle); clock.t = 7; e.toggle(.crackle); clock.t = 10; e.toggle(.crackle); clock.t = 12; e.toggle(.crackle); clock.t = 16; e.toggle(.crackle); clock.t = 100; e.tick(); try e.confirm(.marked)
        XCTAssertEqual(e.run.observedSeconds,30); XCTAssertEqual(e.run.stopReason,.elapsed); XCTAssertEqual(e.run.marks[0].kind,.transition); XCTAssertTrue(e.run.marks[1].incompleteStart); XCTAssertTrue(e.run.marks.last!.incompleteEnd)
        var a = ObservationStats(); a.add(e.run,symptom:.crackle); XCTAssertEqual(a.durations,[2]); XCTAssertEqual(a.pauses,[3,4]); XCTAssertEqual(a.periods,[6]); XCTAssertNil(a.medianPeriod); XCTAssertEqual(a.starts,2); XCTAssertEqual(a.coveredSeconds,23)
    }
    func testT04UndoDuplicateTouchAndSymptomLanes() throws {
        let c = Clock(), e = engine(c); e.start(); c.t = 6; e.toggle(.both); e.toggle(.both); XCTAssertTrue(e.isOpen(.both)); XCTAssertEqual(e.run.marks.count,2)
        c.t = 7; e.toggle(.crackle); XCTAssertFalse(e.isOpen(.crackle)); XCTAssertTrue(e.isOpen(.hum)); e.undo(); XCTAssertTrue(e.isOpen(.both)); e.undo(); XCTAssertTrue(e.run.marks.isEmpty)
        c.t = 8; e.click(.crackle); c.t = 10; e.stop(.user); XCTAssertThrowsError(try e.confirm(.silent)); e.clearMarksForReview(); try e.confirm(.silent); XCTAssertEqual(e.run.confirmation,.silent)
    }
    func testT05NoPeriodsAcrossRunsAndNoPhantomTime() throws {
        let c = Clock(), e = engine(c); e.start(); c.t = 3; e.toggle(.crackle); XCTAssertTrue(e.run.marks.isEmpty); c.t = 6.5; e.toggle(.crackle); c.t = 7; e.stop(.background); try e.confirm(.marked)
        c.t = 187; e.tick(); XCTAssertEqual(e.run.observedSeconds,2); let another = engine(c); another.start(); c.t = 194; another.toggle(.crackle); c.t = 197; another.stop(.user); try another.confirm(.marked)
        var a = ObservationStats(); a.add(e.run,symptom:.crackle); a.add(another.run,symptom:.crackle); XCTAssertTrue(a.periods.isEmpty); XCTAssertTrue(a.pauses.isEmpty); XCTAssertEqual(a.validSeconds,7)
    }
    func testT06WeightsAndModeConnectionAndCaptureGroups() {
        let short = measured([(1,2)],30), long = measured([(1,2)],120); var a = ObservationStats(); a.add(short,symptom:.crackle); a.add(long,symptom:.crackle); XCTAssertEqual(a.rate!,0.8,accuracy:1e-10)
        var off = short; off.mode = .off; var rec = short; rec.type = .capture; var bt = short; bt.connection = .disconnected
        XCTAssertEqual(Set([short,off,rec,bt].map(ReportGroup.init)).count,4)
        let s = ReportBuilder.summary(session([short,long,off,rec,bt])); XCTAssertTrue(s.contains("150,0")); XCTAssertTrue(s.contains("С записью")); XCTAssertTrue(s.contains("Выкл."))
    }
    func testSplitIntervalsAndCoverageWithoutInventedClickDurations() {
        var r = measured([(2,10),(5,12)],20); r.marks.append(ObservationMark(symptom:.hum,kind:.series,startSec:1,endSec:18)); r.marks.append(ObservationMark(symptom:.crackle,kind:.click,startSec:15))
        var a = ObservationStats(); a.add(r,symptom:.crackle); XCTAssertEqual(a.fraction,0.5); XCTAssertEqual(ObservationStats.unionSeconds(r),17); XCTAssertEqual(a.clicks,1); XCTAssertEqual(a.periods,[3]); XCTAssertNil(a.mad)
        r.marks.append(ObservationMark(symptom:.crackle,kind:.series,startSec:15,endSec:18,source:"algorithm")); a = ObservationStats(); a.add(r,symptom:.crackle); XCTAssertEqual(a.starts,2)
    }
    func testT14SerializationPrivacyAndCSV() throws {
        var r = measured([(2.125,7.625)],40); r.actualRoute = "sensitive-route-placeholder"; r.conditions.note = " =1+1,\"тест\"\nновая строка"; let s = session([r]); XCTAssertEqual(try LocalStore.decode(JSONEncoder().encode(s)),s)
        let data = try ReportBuilder.export(s,format:.json); let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with:data) as? [String:Any]); let runs = try XCTUnwrap(obj["runs"] as? [[String:Any]]); let marks = try XCTUnwrap(runs[0]["marks"] as? [[String:Any]]); XCTAssertEqual(marks[0]["startSec"] as? Double,2.125); XCTAssertNil(obj["id"]); XCTAssertNil(runs[0]["actualRoute"])
        let csv = String(decoding:try ReportBuilder.export(s,format:.csv),as:UTF8.self); XCTAssertTrue(csv.contains("\"' =1+1,\"\"тест\"\"\nновая строка\"")); XCTAssertTrue(csv.contains("\"2.125\"")); XCTAssertTrue(csv.contains("\"start_s\"")); XCTAssertFalse(csv.contains("sensitive-route")); XCTAssertFalse(csv.contains(s.id.uuidString)); XCTAssertFalse(ReportBuilder.summary(s).contains(".wav")); XCTAssertEqual(String(decoding:try ReportBuilder.export(s,format:.text,editedText:"Исправленный текст"),as:UTF8.self),"Исправленный текст")
    }
    func testT15RecoveryAndDeletionIncludesOwnedAssets() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); defer { try? FileManager.default.removeItem(at:tmp) }; let store = try LocalStore(root:tmp)
        let c = Clock(), e = engine(c); e.start(); c.t = 12; e.toggle(.hum); c.t = 13; e.tick(); let s = session([e.run]); try store.save(s); let dir = try store.sessionDirectory(s.id); try Data([0]).write(to:dir.appendingPathComponent("asset.fixture"))
        let result = try XCTUnwrap(store.loadAll().first?.runs.first); XCTAssertEqual(result.phase,.review); XCTAssertEqual(result.stopReason,.crash); XCTAssertEqual(result.observedSeconds,8); XCTAssertTrue(result.marks[0].incompleteEnd); XCTAssertNil(result.confirmation); XCTAssertEqual(try store.loadAll()[0].runs[0],result); try store.delete(s.id); XCTAssertTrue(try store.loadAll().isEmpty); XCTAssertFalse(FileManager.default.fileExists(atPath:dir.path))
    }
    func testUnrecognizedVersionRemainsUntouchedAndOtherJournalsStillLoad() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); defer { try? FileManager.default.removeItem(at:tmp) }; let store = try LocalStore(root:tmp); let future = Data("{\"schemaVersion\":123}".utf8); let f = try store.sessionDirectory(UUID()).appendingPathComponent("journal.json"); try future.write(to:f); try store.save(session([measured([],30)])); XCTAssertEqual(try store.loadAll().count,1); XCTAssertFalse(store.readWarnings.isEmpty); XCTAssertEqual(try Data(contentsOf:f),future)
    }
    func testRepeatedNoiseRequiresLikeForLikeControlAndMatchingSymptom() {
        let a = measured([(2,3)],30); var quiet = measured([],30,mode:.off); quiet.side = .left
        XCTAssertFalse(ReportBuilder.summary(session([a,a,quiet])).contains("треск отмечен при работе")); quiet.side = .right; XCTAssertTrue(ReportBuilder.summary(session([a,a,quiet])).contains("треск отмечен при работе")); var different = quiet; different.conditions.room = "Другая комната"; XCTAssertFalse(ReportBuilder.summary(session([a,a,different])).contains("треск отмечен при работе")); different = quiet; different.conditions.modeRetained = false; XCTAssertFalse(ReportBuilder.summary(session([a,a,different])).contains("треск отмечен при работе")); var hum = a; hum.marks[0].symptom = .hum; XCTAssertFalse(ReportBuilder.summary(session([hum,hum,quiet])).contains("треск отмечен при работе"))
    }
}
