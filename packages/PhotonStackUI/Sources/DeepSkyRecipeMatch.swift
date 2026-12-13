import PhotonStackAppCore

/// Display-only comparisons. Processing still builds and validates a fresh recipe.
struct DeepSkyRecipeMatch {
    let analysis: Bool
    let result: Bool
    let stack: Bool

    init(current: String?, previous: String) {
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
