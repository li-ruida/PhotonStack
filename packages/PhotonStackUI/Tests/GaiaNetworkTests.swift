import Foundation
import Testing
@testable import PhotonStackUI

@Test func gaiaLongTransfersApplyOnlyToTheAllowedSpectrumService() throws {
    let query = try #require(URL(string: "https://gea.esac.esa.int/tap-server/tap/sync"))
    let spectra = GaiaSpectralData.spectrumURL(["1001", "1002"])
    let tap = try GaiaResponseCache.configuration(for: query)
    let xp = try GaiaResponseCache.configuration(for: spectra)
    #expect(tap.timeoutIntervalForRequest == 60)
    #expect(tap.timeoutIntervalForResource == 300)
    #expect(xp.timeoutIntervalForRequest == 180)
    #expect(xp.timeoutIntervalForResource == 900)
    #expect(!tap.httpShouldSetCookies && !xp.httpShouldSetCookies)
    let foreign = try #require(URL(string: "https://example.org/data-server/data"))
    #expect(throws: GaiaDataError.self) { try GaiaResponseCache.configuration(for: foreign) }
}
