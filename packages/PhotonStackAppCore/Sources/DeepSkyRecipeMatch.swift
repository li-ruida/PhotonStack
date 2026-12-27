/// Compare logical settings for presentation and task selection. An action
/// rebuilds the recipe and independently validates the referenced products.
package struct DeepSkyRecipeMatch: Sendable {
    package let analysis: Bool
    package let result: Bool
    package let stack: Bool

    package init(current: String?, previous: String) {
        guard let current else {
            analysis = false
            stack = false
            result = false
            return
        }
        let next = DeepSkyGraph(recipe: current)
        let prior = DeepSkyGraph(recipe: previous)
        analysis = next.matches(.analysis, in: prior)
        stack = next.matches(.stack, in: prior)
        result = next.matches(.develop, in: prior)
    }
}
