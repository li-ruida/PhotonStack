import Foundation
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

@Test @MainActor func spectralCatalogResetsForEveryMasterSelectionAndLocksAtLaunch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let first = root.appendingPathComponent("one/solved.fits")
    let second = root.appendingPathComponent("two/solved.fits")
    let profile = root.appendingPathComponent("profile.txt")
    let catalog = root.appendingPathComponent("catalog.txt")
    let session = SpectralCalibrationSession(source: first)
    defer { session.close() }
    session.chooseProfile(profile, name: "IRCUT")
    for master in [first, second] {
        let revision = session.sourceRevision
        session.chooseCatalog(catalog)
        session.settings.excluded = ["101"]
        #expect(session.canReview)
        session.chooseSource(master)
        #expect(session.sourceRevision != revision)
        #expect(!session.canReview && !session.isCurrent && !session.canExclude)
        #expect(session.catalog == nil && session.settings.excluded.isEmpty)
        #expect(session.profile == profile.resolvingSymlinksInPath() && session.profileName == "IRCUT")
    }

    // There is no suspension between starting the job and these selections.
    session.chooseCatalog(catalog)
    session.begin()
    #expect(session.busy)
    session.chooseSource(first)
    session.chooseProfile(root.appendingPathComponent("LP.txt"))
    session.chooseCatalog(root.appendingPathComponent("other.txt"))
    #expect(session.source == second.resolvingSymlinksInPath())
    #expect(session.profile == profile.resolvingSymlinksInPath() && session.catalog == catalog.resolvingSymlinksInPath())
    session.cancel()
    let deadline = ContinuousClock.now + .seconds(3)
    while session.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    #expect(!session.busy && session.error == nil)
}

@Test @MainActor func spectralCatalogDamagedSPCCOutputCannotBecomeFreshCalibrationInput() async throws {
    let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let product = root.appendingPathComponent("calibrated.fits")
    let recipe = root.appendingPathComponent("recipe.txt")
    try Data().write(to: product)
    try Data("PhotonStack-SPCC-1\nincomplete".utf8).write(to: recipe)
    let missingCLI = CLIProcessingService(executableURL: root.appendingPathComponent("missing-cli"))
    let session = SpectralCalibrationSession(source: product, service: missingCLI)
    defer { session.close() }
    #expect(session.sourceIsSPCCProduct)
    do { try await session.open(root); Issue.record("Opened broken recipe") } catch { }
    session.chooseProfile(root.appendingPathComponent("profile.txt"))
    session.chooseCatalog(root.appendingPathComponent("catalog.txt"))
    #expect(!session.canReview && !session.isCurrent)
    do { try await session.review(); Issue.record("Allowed duplicate SPCC") }
    catch { #expect(error.localizedDescription.contains("original linear master")) }

    // Sensor calibration and third-party products can use this same name.
    try Data("unrelated recipe\n".utf8).write(to: recipe)
    session.chooseSource(product)
    session.chooseCatalog(root.appendingPathComponent("catalog.txt"))
    #expect(!session.sourceIsSPCCProduct && session.canReview)
    try Data("PhotonStack-SPCC-1\nincomplete".utf8).write(to: recipe)
    do { try await session.review(); Issue.record("Missed a newly attached recipe") }
    catch { #expect(error.localizedDescription.contains("original linear master")) }
    #expect(!session.canReview)
}

@Test @MainActor func spectralCatalogMissingGaiaManifestDoesNotFallBackToManualInput() async throws {
    let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let catalog = root.appendingPathComponent("catalog.txt")
    let query = root.appendingPathComponent("query.json")
    let alias = root.appendingPathComponent("alias.txt")
    try Data().write(to: catalog)
    try fm.createSymbolicLink(at: alias, withDestinationURL: catalog)
    let session = SpectralCalibrationSession(source: root.appendingPathComponent("solved.fits"))
    defer { session.close() }
    session.chooseProfile(root.appendingPathComponent("profile.txt"))
    for file in [catalog, alias] {
        try Data().write(to: query)
        session.chooseCatalog(file)
        try fm.removeItem(at: query)
        await expectGaiaFailure(session)
    }
    // The Gaia picker identifies the snapshot even if its manifest has
    // disappeared by the time its callback reaches the review session.
    session.chooseCatalog(catalog, fromGaia: true)
    session.begin()
    let deadline = ContinuousClock.now + .seconds(3)
    while session.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    #expect(session.error?.hasPrefix("Gaia snapshot verification failed") == true)
    #expect(!session.isCurrent && session.report == nil)
}

@MainActor private func expectGaiaFailure(_ session: SpectralCalibrationSession) async {
    do {
        try await session.review()
        Issue.record("Unverified Gaia catalog accepted")
    } catch {
        #expect(error.localizedDescription.hasPrefix("Gaia snapshot verification failed"))
    }
    #expect(!session.isCurrent && !session.canExclude)
}

// One synthetic spectrum is enough to test file provenance. A failed color
// fit still has a valid review report. No network or persistent cache is used.
private func spectralFixtureData(_ field: GaiaSpectralField, table: Bool) -> Data {
    if table {
        let names = ["source_id", "ra", "dec", "pmra", "pmdec", "ref_epoch", "phot_g_mean_mag"]
        let units = ["", "deg", "deg", "mas.yr**-1", "mas.yr**-1", "yr", "mag"]
        let schema = names.indices.map { i in
            "<FIELD name=\"\(names[i])\" datatype=\"\(i == 0 ? "long" : "double")\" unit=\"\(units[i])\"/>"
        }.joined()
        let values = ["101", String(field.ra), String(field.dec), "0", "0", "2016", "11"]
        let row = values.map { "<TD>\($0)</TD>" }.joined()
        return Data(("<VOTABLE><RESOURCE><INFO name=\"QUERY_STATUS\" value=\"OK\"/><TABLE>" + schema +
            "<DATA><TABLEDATA><TR>" + row + "</TR></TABLEDATA></DATA></TABLE></RESOURCE></VOTABLE>").utf8)
    }
    let flux = Array(repeating: "2e-15", count: 343).joined(separator: ",")
    let error = Array(repeating: "1e-17", count: 343).joined(separator: ",")
    return Data("source_id,solution_id,ra,dec,flux,flux_error\r\n101,1,\(field.ra),\(field.dec),\"(\(flux))\",\"(\(error))\"\r\n".utf8)
}

@Test(.enabled(if: ["PHOTONSTACK_TEST_CLI", "PHOTONSTACK_TEST_SPCC_SOURCE", "PHOTONSTACK_TEST_SPCC_INPUT"].allSatisfy { ProcessInfo.processInfo.environment[$0] != nil }))
@MainActor func spectralCatalogGaiaFieldAndDigestSurviveProfileChangesAndRejectOtherMasters() async throws {
    let env = ProcessInfo.processInfo.environment, fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let source = root.appendingPathComponent("solved.fits")
    try fm.copyItem(at: URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_SPCC_SOURCE"])), to: source)
    let service = CLIProcessingService(executableURL: URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_CLI"])))
    let input = URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_SPCC_INPUT"]))
    let profile = input.appendingPathComponent("profile.txt")
    let field = try await GaiaSpectralField.read(source, service: service)
    let cache = GaiaResponseCache(root: root.appendingPathComponent("cache")) { url, _ in
        spectralFixtureData(field, table: url.path.contains("tap-server"))
    }
    let result = try await GaiaSpectralDownload(cache: cache, service: service).download(
        source: source, field: field, query: GaiaSpectralQuery(observationUTC: "2026-08-18"),
        to: root.appendingPathComponent("Gaia"), refresh: false) { _ in }
    let catalog = result.directory.appendingPathComponent("catalog.txt")
    let session = SpectralCalibrationSession(source: source, service: service)
    defer { session.close() }
    session.chooseProfile(profile)
    session.chooseCatalog(catalog)
    try await session.review()
    #expect(session.isCurrent && session.report?.catalog.sha == result.manifest.catalogSHA)
    #expect(session.report?.sourceSHA == field.sha)
    session.chooseProfile(profile)
    #expect(!session.isCurrent && session.canReview)
    let original = try Data(contentsOf: catalog)
    try (original + Data([10])).write(to: catalog)
    await expectGaiaFailure(session)
    try original.write(to: catalog)
    try await session.review()
    #expect(session.isCurrent)
    let query = result.directory.appendingPathComponent("query.json")
    let metadata = try Data(contentsOf: query)
    try (metadata + Data([10])).write(to: query)
    await expectGaiaFailure(session)
    try metadata.write(to: query)

    // Same path and WCS, different bytes. Only the field digest can tell.
    let handle = try FileHandle(forUpdating: source)
    let end = try handle.seekToEnd()
    try handle.seek(toOffset: end - 1)
    let byte = try #require(try handle.read(upToCount: 1)?.first)
    try handle.seek(toOffset: end - 1)
    try handle.write(contentsOf: Data([byte ^ 1]))
    try handle.close()
    let changed = try await GaiaSpectralField.read(source, service: service)
    #expect(changed.sha != field.sha && changed.ra == field.ra && changed.dec == field.dec)
    session.chooseSource(source)
    #expect(session.report == nil && session.output == nil && session.beforeImage == nil && session.afterImage == nil)
    session.chooseCatalog(catalog)
    await expectGaiaFailure(session)
    // Independent external catalogs remain usable outside the Gaia snapshot.
    let external = root.appendingPathComponent("catalog.txt")
    try original.write(to: external)
    session.chooseCatalog(external)
    try await session.review()
    #expect(session.isCurrent && session.report?.sourceSHA == changed.sha)
}
