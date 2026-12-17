import Foundation
import PhotonStackAppCore
import SwiftUI

/// Launch options belong only to the separately bundled QA program.
struct QAConfiguration {
    let scenario: String?
    let master: URL?
    let sheet: String?
    let language: AppLanguage
    let appearance: ColorScheme?
    let size: CGSize
    let output: URL?
    let compactToolbar: Bool
    let accessibility: String?
    let verifyDismissal: Bool
    let workspaceInteractions: Bool
    let verifyFITSCurve: Bool
    let mosaicWorkflow: Bool
    var caseName: String? {
        guard let scenario else { return nil }
        let base = "\(language == .simplifiedChinese ? "zh" : "en")-\(appearance == .dark ? "dark" : "light")-\(Int(size.width))x\(Int(size.height))-\(scenario)"
        return base + (accessibility.map { "-" + $0 } ?? "") + (verifyFITSCurve ? "-fits-curve" : "") + (mosaicWorkflow ? "-mosaic" : "")
    }

    init(arguments: [String]) {
        func value(_ key: String) -> String? {
            guard let index = arguments.firstIndex(of: key), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        sheet = value("--qa-sheet")
        master = value("--qa-master").map { URL(fileURLWithPath: $0) }
        scenario = value("--qa-sheet").map { "sheet-" + $0 } ?? value("--qa-scene")
        language = value("--qa-language") == "en" ? .english : .simplifiedChinese
        appearance = value("--qa-appearance").map { $0 == "light" ? .light : .dark }
        size = CGSize(width: Double(value("--qa-width") ?? "1440") ?? 1440,
                      height: Double(value("--qa-height") ?? "900") ?? 900)
        output = value("--qa-output").map { URL(fileURLWithPath: $0, isDirectory: true) }
        compactToolbar = arguments.contains("--qa-compact-toolbar")
        accessibility = value("--qa-accessibility")
        verifyDismissal = arguments.contains("--qa-verify-dismissal")
        workspaceInteractions = arguments.contains("--qa-workspace-interactions")
        verifyFITSCurve = arguments.contains("--qa-verify-fits-curve")
        mosaicWorkflow = value("--qa-workflow") == "mosaic"
    }
}

/// Never reads or writes the user's settings. Every scenario starts identically.
actor QASettingsStore: AppSettingsStoring {
    private var settings: AppSettings
    init(language: AppLanguage, appearance: ColorScheme?) {
        let base = AppSettings(autosaveEnabled: false, language: language)
        // Unknown JSON keys are ignored by the preserved baseline AppSettings.
        // The new UI consumes the same appearance preference as production.
        let encoded = try! JSONEncoder().encode(base)
        var object = try! JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        object["appearance"] = appearance == .light ? "light" : "darkroom"
        object["canvasBackground"] = "nearBlack"
        settings = try! JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
    }
    func load() -> AppSettings { settings }
    func save(_ settings: AppSettings) { self.settings = settings }
}
