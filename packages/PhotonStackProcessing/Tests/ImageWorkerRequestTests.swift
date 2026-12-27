import Foundation
import Testing
@testable import PhotonStackProcessing

@Test func typedWorkerRequestsKeepLegacyArguments() {
    let source = URL(fileURLWithPath: "/资料/星 云.fit")
    let result = URL(fileURLWithPath: "/staged/result")
    let refs = [result, source]
    #expect(ImageWorkerRequest.crop(input: source, output: result, aspect: "16:9", margin: "0.20").arguments ==
            ["crop", "--input", source.path, "--output", result.path, "--aspect", "16:9", "--margin", "0.20"])
    #expect(!ImageWorkerRequest.crop(input: source, output: result, aspect: "3:2", margin: nil).arguments.contains("--margin"))
    let cloud = ImageWorkerRequest.removeClouds(input: source, output: result, strength: 0.5, indices: [2, 4], references: refs)
    #expect(cloud.arguments == ["clouds", "temporal-remove", "--input", source.path, "--output", result.path,
        "--strength", "0.5", "--selected-indices", "2,4", "--reference", result.path, "--reference", source.path])
    let masters = [ImageWorkerRequest.Master(name: "Ha", path: source.path)]
    #expect(ImageWorkerRequest.register(mode: "wcs", reference: "Ha", masters: masters, output: result).arguments ==
        ["channel-register", "--mode", "wcs", "--reference", "Ha", "--output-dir", result.path, "--input", "Ha=" + source.path])
    #expect(ImageWorkerRequest.replay(.spectral(expectedSHA: "abc"), directory: source, output: result).arguments ==
        ["spcc-replay", "--recipe", source.path + "/recipe.txt", "--expected-sha", "abc", "--output-dir", result.path])
    #expect(ImageWorkerRequest.inspect(.match, directory: result).arguments == ["channel-match-inspect", "--recipe", result.path + "/recipe.txt"])
    let psf = ImageWorkerRequest.measurePSF(source: source.path, channel: "G", sigma: 3, saturation: 0.98,
                                           output: result, expectedSHA: nil, excluded: [9,3,1])
    #expect(psf.arguments.suffix(2) == ["--exclude", "1,3,9"])
    #expect(!psf.arguments.contains("--expected-sha"))
}
