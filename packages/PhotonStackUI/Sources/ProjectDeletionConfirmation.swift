import PhotonStackAppCore
import SwiftUI

struct ProjectDeletionConfirmation: ViewModifier {
    @ObservedObject var model: PhotonStackWorkspaceModel
    private var chinese: Bool { model.language == .simplifiedChinese }

    func body(content: Content) -> some View {
        content.alert(chinese ? "删除项目？" : "Delete project?", isPresented: Binding(
            get: { model.pendingProjectDeletion != nil },
            set: { if !$0 { model.pendingProjectDeletion = nil } }
        ), presenting: model.pendingProjectDeletion) { item in
            Button(chinese ? "移到废纸篓" : "Move to Trash", role: .destructive) {
                model.trashProject(item)
            }
            Button(model.localized(.cancelAction), role: .cancel) {}
        } message: { item in
            Text(message(for: item))
        }
    }

    private func message(for item: RecentProject) -> String {
        let package = item.directory.pathExtension.lowercased() == ProjectRepository.packageExtension
        let explanation = package
            ? (chinese ? "项目包、历史版本和包内处理结果将移到废纸篓。外部原片会保留。"
                       : "The package, its revisions and bundled results will move to Trash. External originals are kept.")
            : (chinese ? "只将 project.json 移到废纸篓，保留原片和目录中的其他文件。"
                       : "Only project.json will move to Trash. Originals and other files in this folder are kept.")
        var lines = [item.name, item.directory.path, explanation]
        if let current = model.currentProjectDirectory,
           PhotonStackWorkspaceModel.urlsReferenceSameFile(current, item.directory),
           model.hasUnsavedChanges || model.hasWorkspaceDrafts {
            lines.append(chinese ? "当前未保存的修改会丢失。" : "Unsaved edits will be lost.")
        }
        return lines.joined(separator: "\n\n")
    }
}
