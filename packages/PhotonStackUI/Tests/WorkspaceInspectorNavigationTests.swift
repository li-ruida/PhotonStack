import Testing
@testable import PhotonStackUI

@Test(arguments: [("assets", "information"), ("project", "information"), ("tools", "processing"),
                  ("processing", "processing"), ("information", "information"), ("history", "history")])
func persistedInspectorPagesRemainReadable(mapping: (String, String)) throws {
    let oldPage = try #require(WorkspaceInspectorPage(rawValue: mapping.0))
    let currentPage = oldPage.canonical
    #expect(currentPage.rawValue == mapping.1)
    #expect(WorkspaceInspectorPage.visiblePages.contains(currentPage))
    #expect(currentPage.canonical == currentPage)
    #expect(oldPage.title(chinese: false) == currentPage.title(chinese: false))
    #expect(oldPage.title(chinese: true) == currentPage.title(chinese: true))
}

@Test func visibleInspectorPagesAreUniqueCanonicalDestinations() {
    let visible = WorkspaceInspectorPage.visiblePages
    #expect(visible.count == 3)
    #expect(Set(visible).count == visible.count)
    #expect(Set(WorkspaceInspectorPage.allCases.map(\.canonical)) == Set(visible))
    #expect(visible.allSatisfy { $0 == $0.canonical })
}
