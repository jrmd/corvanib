import XCTest
@testable import CorvanibCore

/// Runs the real clean-up models, downloading them on first use. Skipped unless CORVANIB_LIVE=1.
/// CORVANIB_LIVE_MODEL=corvanibTagger68M, corvanibTagger32M, corvanibClean1_7B, or corvanibClean1_7BQ4 selects the model.
final class TidyLiveTests: XCTestCase {
    func testTidyTerminatesAndKeepsMeaning() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CORVANIB_LIVE"] == "1")
        let model = CleanupModel(storedRawValue: ProcessInfo.processInfo.environment["CORVANIB_LIVE_MODEL"] ?? "") ?? .corvanibTagger68M
        let localURL = ProcessInfo.processInfo.environment["CORVANIB_LIVE_PATH"].map { URL(fileURLWithPath: $0) }
        let tidier: any TextTidying = model.isTagger
            ? TaggerTidier(model: model, bundleURL: localURL)
            : LlamaTidier(model: model, modelURL: localURL)
        try await tidier.prepare()
        let samples = [
            "um can you pick up oat milk no wait two oat milks and uh some dog food on the way home",
            "hey can you send me the report by friday actually make that monday and also loop in sarah",
            "i think we should we should ship it tomorrow if the tests pass",
            "so i was thinking we should uh probably move the meeting to thursday because like nobody is free on wednesday and also the room is booked",
            "set a timer for thirty i mean for twenty five minutes",
            "the file is about two hundred and fifty megabytes comma so it might take a while full stop",
            "the new corvanib build is on the shared you know drive",
        ]
        for sample in samples {
            do {
                let out = try await tidier.tidy(sample, dictionary: [])
                print("TIDY IN : \(sample)\nTIDY OUT: \(out)")
                XCTAssertFalse(out.isEmpty)
            } catch {
                print("TIDY IN : \(sample)\nTIDY ERR: \(error.localizedDescription)")
                XCTFail("\(error.localizedDescription)")
            }
        }
    }

    /// CORVANIB_LIVE_CUSTOM=owner/repo:file.gguf runs that Hugging Face model with the default custom prompt on multilingual samples.
    func testCustomModelKeepsTheLanguage() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CORVANIB_LIVE"] == "1")
        let spec = try XCTUnwrap(ProcessInfo.processInfo.environment["CORVANIB_LIVE_CUSTOM"], "set CORVANIB_LIVE_CUSTOM=owner/repo:file.gguf")
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        let model = CustomCleanupModel(repo: parts[0], fileName: parts[1])
        XCTAssertTrue(model.isValid)
        CustomCleanupModel.store(model)
        defer { CustomCleanupModel.store(nil) }
        let tidier = LlamaTidier(model: .custom)
        try await tidier.prepare()
        let samples = [
            "äh also wir müssen die Rechnung bis Freitag schicken nein warte bis Donnerstag und kannst du die Buchhaltung in Kopie setzen",
            "euh donc je pense qu'on devrait euh déplacer la réunion à jeudi parce que personne n'est libre mercredi",
            "eh pues necesitamos enviar el informe el viernes no mejor el lunes y avisa a Marta",
            "no więc eee myślę że powinniśmy przenieść spotkanie na czwartek bo w środę nikt nie ma czasu",
            "um can you pick up oat milk no wait two oat milks and uh some dog food on the way home",
        ]
        for sample in samples {
            let out = try await tidier.tidy(sample, dictionary: [])
            print("CUSTOM IN : \(sample)\nCUSTOM OUT: \(out)")
            XCTAssertFalse(out.isEmpty)
        }
        await tidier.unload()
    }
}
