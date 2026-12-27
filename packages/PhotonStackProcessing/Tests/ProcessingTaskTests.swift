import Foundation
import Testing
@testable import PhotonStackProcessing

@Test func sharedTaskPreservesAdmissionAndOutputOwnership() {
    let schema = ProcessingTask(["deep-sky", "schema"])
    #expect(schema.work == .interactive && schema.ownsOutput && !schema.pauseAtCheckpoints)
    let run = ProcessingTask(["deep-sky", "--recipe", "r", "--output-dir", "d"])
    #expect(run.work == .sequence && run.ownsOutput && run.pauseAtCheckpoints)
    #expect(ProcessingTask(["artifacts", "clean-sequence"]).work == .sequence)
    #expect(ProcessingTask(["artifacts", "detect"]).work == .image)
    #expect(ProcessingTask(["spcc-preview"]).work == .review)
    #expect(ProcessingTask(["calibration-run"]).ownsOutput)
    #expect(!ProcessingTask(["calibration-resume"]).ownsOutput)
    for command in ["convert", "develop"] {
        #expect(!ProcessingTask([command]).requiresNewDestination)
    }
    for args in [["convert", "--fits-original"], ["develop", "--statistics-reference", "r"],
                 ["spcc-export"], ["xisf-import"], ["review-preview"], ["plugin-run"], ["ser-extract"]] {
        #expect(ProcessingTask(args).requiresNewDestination)
    }
    let root = FileManager.default.temporaryDirectory
    let args = ["deep-sky", "--output-dir", "job"]
    #expect(AtomicOutputTransaction(arguments: args, workingDirectory: root) == nil)
    let external = AtomicOutputTransaction(arguments: args, workingDirectory: root, externalOutputIndex: 2)
    #expect(external?.requiresNewDestination == true && external?.isDirectory == false)
}
