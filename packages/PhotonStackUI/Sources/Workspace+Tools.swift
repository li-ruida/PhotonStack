import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI

extension PhotonStackWorkspaceModel {
    func chooseTimeSeriesFrames(_ session:TimeSeriesSession,frames:[URL]) async {
        await session.choose(frames,using:processingService)
    }

    func openTimeSeries(_ session:TimeSeriesSession,output:URL) async throws {
        try await session.open(output,using:processingService)
    }

    func startTimeSeries(_ session:TimeSeriesSession,output:URL) {
        launch {
            await self.runJob(title:self.language == .simplifiedChinese ? "时间序列测光":"Time-series photometry",kind:.export) {
                do {try await session.run(output:output,using:self.processingService)}
                catch {session.error=error.localizedDescription;throw error}
                return output.path
            }
        }
    }

    func inspectImagePlugin(_ session:ImagePluginSession,definition:URL) async {
        await session.inspect(definition,using:processingService)
    }

    func startImagePlugin(_ session:ImagePluginSession,output:URL) {
        launch {
            await self.runJob(title:self.language == .simplifiedChinese ? "本地插件":"Processing extension",kind:.export) {
                let result=try await session.run(output:output,using:self.processingService)
                try Task.checkCancellation()
                self.project.addAssets(from:[result],role:.other)
                if let asset=self.project.assets.first(where:{$0.originalURL==result}) {self.selectSource(result,owner:asset)}
                return result.path
            }
        }
    }

    func startXisfExchange(_ options:XisfExchangeOptions,output:URL) {
        guard options.isValid else {
            errorMessage = language == .simplifiedChinese ? "请选择文件并检查转换参数。" : "Choose a file and check the conversion settings."
            return
        }
        launch {
            await self.runJob(title:self.language == .simplifiedChinese ? "XISF 文件交换":"XISF exchange",kind:.export) {
                _ = try await self.processingService.runCLI(arguments:options.arguments+["--output-dir",output.path])
                let product=try await XisfExchangeProducts.verify(at:output,options:options)
                try Task.checkCancellation()
                if options.importing { _ = self.importAssets(from:[product]) }
                return product.path
            }
        }
    }

    func inspectSER(_ input: URL, byteOrder: String) async throws -> SerSequenceInfo {
        try await processingService.inspectSER(input, byteOrder: byteOrder)
    }

    func startSERImport(_ options: SerImportOptions, output: URL) {
        launch {
            let title = self.language == .simplifiedChinese ? "导入 SER 序列" : "Import SER sequence"
            await self.runJob(title: title, kind: .export) {
                let count = try await self.processingService.extractSER(options, into: output)
                try Task.checkCancellation()
                // Queue through the normal importer: in mosaic mode this folder is
                // one panel; in the single-target workflow these are light frames.
                _ = self.importAssets(from:[output])
                return "\(count) FITS · \(output.path)"
            }
        }
    }

    func startStarLayerJob(_ operation: @escaping @MainActor (any ProcessingService) async throws -> URL) {
        launch {
            await self.runJob(title: self.language == .simplifiedChinese ? "星云与星点分层" : "Star layers", kind: .export) {
                let output = try await operation(self.processingService)
                try Task.checkCancellation()
                self.project.addAssets(from: [output], role: .other)
                if let asset = self.project.assets.first(where: { Self.urlsReferenceSameFile($0.originalURL, output) }) {
                    self.selectSource(output, owner: asset)
                }
                try await self.commitPreviewAfterHistogramRefresh(output, trackHistory: false)
                return output.path
            }
        }
    }

    func showDerivedImage(_ url: URL) {
        guard !hasActiveProcessing else { return }
        let projectID = project.id
        launch {
            await self.runJob(title: "Open result", kind: .inspect) {
                try Task.checkCancellation()
                guard self.project.id == projectID else { throw CancellationError() }
                self.project.addAssets(from: [url], role: .other)
                if let asset = self.project.assets.first(where: { Self.urlsReferenceSameFile($0.originalURL, url) }) {
                    self.selectSource(url, owner: asset)
                }
                try await self.commitPreviewAfterHistogramRefresh(url, trackHistory: false)
                return url.path
            }
        }
    }

    func startNarrowbandJob(_ operation: @escaping @MainActor (any ProcessingService) async throws -> URL) {
        startLinearCompositionJob(title: language == .simplifiedChinese ? "双窄带处理" : "Narrowband processing", operation)
    }

    func startChannelCompositionJob(_ operation: @escaping @MainActor (any ProcessingService) async throws -> URL) {
        startLinearCompositionJob(title: language == .simplifiedChinese ? "多滤镜合色" : "Channel composition", operation)
    }

    private func startLinearCompositionJob(title: String, _ operation: @escaping @MainActor (any ProcessingService) async throws -> URL) {
        launch {
            await self.runJob(title: title, kind: .export) {
                let output = try await operation(self.processingService)
                try Task.checkCancellation()
                self.project.addAssets(from: [output], role: .other)
                if let asset = self.project.assets.first(where: { Self.urlsReferenceSameFile($0.originalURL, output) }) {
                    self.selectSource(output, owner: asset)
                }
                try await self.commitPreviewAfterHistogramRefresh(output, trackHistory: false)
                return output.path
            }
        }
    }

    public func runConsoleCommand(_ text: String) async {
        do {
            let arguments = try parseConsoleCommand(text)
            guard arguments.isEmpty == false else {
                errorMessage = localized(.consoleInputEmpty)
                return
            }

            await runProcessingJob(title: "Console", kind: .inspect) {
                try await self.processingService.runCLI(arguments: arguments)
            }
        } catch ConsoleCommandError.empty {
            errorMessage = localized(.consoleInputEmpty)
        } catch ConsoleCommandError.unclosedQuote {
            errorMessage = localized(.consoleInputUnclosedQuote)
        } catch {
            errorMessage = processingErrorMessage(error)
        }
    }
}
