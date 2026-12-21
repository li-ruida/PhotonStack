import PhotonStackAppCore
import SwiftUI

/// Entry choices carry no workflow state. The window owns mode changes,
/// import panels and the existing project-opening transactions.
struct WorkspaceWelcomeView: View {
    let chinese: Bool
    let recentProjects: [RecentProject]
    let busy: Bool
    let onImport: () -> Void
    let onImportFolder: () -> Void
    let onImportMosaicFolders: () -> Void
    let onImportMosaicMasters: () -> Void
    let onEditMaster: () -> Void
    let onOpenProject: () -> Void
    let onOpenRecentProject: (RecentProject) -> Void
    var onForget: (RecentProject) -> Void = { _ in }
    var onDelete: (RecentProject) -> Void = { _ in }

    private func text(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private func help(_ zh: String, _ en: String) -> String {
        busy ? text("任务进行中，请等待完成或先取消任务", "A task is running. Wait for it to finish or cancel it first.") : text(zh, en)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(text("选择工作流", "Choose a workflow"))
                    .font(PhotonStackTheme.Typography.welcomeTitle)
                    .accessibilityAddTraits(.isHeader)

                HStack(alignment: .top, spacing: 16) {
                    sequenceCard
                    mosaicCard
                    masterCard
                }
                // Each card accepts the tallest sibling's natural height.
                // No fixed text height is used, so larger text can still grow.
                .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 12) {
                    Divider()
                    HStack {
                        if !recentProjects.isEmpty {
                            Text(text("最近项目", "Recent projects"))
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(PhotonStackTheme.textSecondary)
                                .accessibilityAddTraits(.isHeader)
                        }
                        Spacer(minLength: 12)
                        Button(action: onOpenProject) {
                            Label(text("打开项目…", "Open project…"), systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .disabled(busy)
                        .help(help("打开已有 PhotonStack 项目（⌘O）", "Open an existing PhotonStack project (⌘O)"))
                        .accessibilityIdentifier("journey.open-project")
                    }
                    if !recentProjects.isEmpty { recentProjectList }
                }
            }
            .frame(maxWidth: 1040, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .background(PhotonStackTheme.chrome)
    }

    private var sequenceCard: some View {
        WelcomeEntryCard(
            title: text("深空序列", "Deep-sky sequence"),
            detail: text("同一天体或广角银河 · 至少 3 张", "One target or Milky Way · 3+ frames"),
            symbol: "square.3.layers.3d"
        ) {
            Button(action: onImport) {
                Text(text("导入照片…", "Import photos…")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .help(help("导入同一天体的照片，分析后筛选与堆栈", "Import frames of one target for assessment and stacking"))
            .accessibilityIdentifier("journey.import-files")
            Button(action: onImportFolder) {
                Text(text("导入文件夹…", "Import folder…")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .help(help("从文件夹导入同一天体的照片", "Import frames of one target from a folder"))
            .accessibilityIdentifier("journey.import-folder")
        }
        .disabled(busy)
        .accessibilityIdentifier("welcome.deep-sky")
    }

    private var mosaicCard: some View {
        WelcomeEntryCard(
            title: text("天区拼接", "Sky mosaic"),
            detail: text("至少 2 个相互重叠的天区", "At least 2 overlapping sky panels"),
            symbol: "rectangle.3.group"
        ) {
            Button(action: onImportMosaicFolders) {
                Text(text("导入天区文件夹…", "Import panel folders…")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .help(help("每个子文件夹一个天区，分别堆栈后拼接", "Use one subfolder per panel; stack each panel before stitching"))
            .accessibilityIdentifier("journey.mosaic-folders")
            Button(action: onImportMosaicMasters) {
                Text(text("导入天区母片…", "Import panel masters…")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .help(help("导入已经堆栈的相邻天区母片", "Import stacked masters of adjacent sky panels"))
            .accessibilityIdentifier("journey.mosaic-masters")
        }
        .disabled(busy)
        .accessibilityIdentifier("welcome.mosaic")
    }

    private var masterCard: some View {
        WelcomeEntryCard(
            title: text("单张母片精修", "Finish one image"),
            detail: text("单张照片或已有堆栈母片", "Single image or stacked master"),
            symbol: "slider.horizontal.3"
        ) {
            Button(action: onEditMaster) {
                Text(text("选择图像…", "Choose image…")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .help(help("直接调整单张照片或已有母片", "Open a single photo or an existing master for finishing"))
            .accessibilityIdentifier("journey.import-master")
        }
        .disabled(busy)
        .accessibilityIdentifier("welcome.single-image")
    }

    private var recentProjectList: some View {
        VStack(spacing: 4) {
            ForEach(recentProjects) { recent in
                HStack(spacing: 6) {
                    Button { onOpenRecentProject(recent) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc").foregroundStyle(PhotonStackTheme.textSecondary)
                                .accessibilityHidden(true)
                            Text(recent.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 12)
                            Text(recent.directory.deletingLastPathComponent().path)
                                .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                                .lineLimit(1).truncationMode(.middle).layoutPriority(-1)
                        }
                        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .disabled(busy)
                    .help(busy ? help("", "") : recent.directory.path)
                    .accessibilityLabel(text("打开项目：", "Open project: ") + recent.name)
                    .accessibilityIdentifier("journey.recent-project.\(recent.id.uuidString)")
                    Menu {
                        Button(text("从最近项目移除", "Remove from Recent Projects")) { onForget(recent) }
                        Divider()
                        Button(role: .destructive) { onDelete(recent) } label: {
                            Label(text("删除项目…", "Delete Project…"), systemImage: "trash")
                        }
                    } label: {
                        Label(text("项目操作", "Project Actions"), systemImage: "ellipsis.circle")
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .fixedSize().disabled(busy)
                    .help(text("项目操作", "Project Actions"))
                }
            }
        }
    }
}

private struct WelcomeEntryCard<Actions: View>: View {
    let title: String
    let detail: String
    let symbol: String
    @ViewBuilder let actions: () -> Actions
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(PhotonStackTheme.textSecondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(.callout).foregroundStyle(PhotonStackTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 16)
            VStack(alignment: .leading, spacing: 8, content: actions)
                .controlSize(.large)
                .frame(minHeight: 64, alignment: .top)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 232, maxHeight: .infinity, alignment: .topLeading)
        .background(PhotonStackTheme.card, in: RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.card)
                .strokeBorder(PhotonStackTheme.hairline, lineWidth: displayScale >= 2 ? 0.5 : 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct WorkspaceWelcomePreview: View {
    let chinese: Bool
    let light: Bool
    var body: some View {
        WorkspaceWelcomeView(chinese: chinese, recentProjects: [
            RecentProject(name: "M31", directory: URL(fileURLWithPath: "/Pictures/PhotonStack/M31")),
            RecentProject(name: "NGC 7000", directory: URL(fileURLWithPath: "/Pictures/PhotonStack/NGC 7000"))
        ], busy: false, onImport: {}, onImportFolder: {}, onImportMosaicFolders: {}, onImportMosaicMasters: {},
           onEditMaster: {}, onOpenProject: {}, onOpenRecentProject: { _ in })
        .frame(width: 1120, height: 668)
        .photonStackTheme(appearance: light ? .light : .darkroom, canvasBackground: .nearBlack)
    }
}

#Preview("Welcome · English · Dark") { WorkspaceWelcomePreview(chinese: false, light: false) }
#Preview("Welcome · English · Light") { WorkspaceWelcomePreview(chinese: false, light: true) }
#Preview("欢迎 · 中文 · 暗房") { WorkspaceWelcomePreview(chinese: true, light: false) }
#Preview("欢迎 · 中文 · 浅色") { WorkspaceWelcomePreview(chinese: true, light: true) }
