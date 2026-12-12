import PhotonStackAppCore

/// Display-only comparisons. Processing still builds and validates a fresh recipe.
struct DeepSkyRecipeMatch {
    let analysis: Bool
    let result: Bool
    let stack: Bool

    init(current: String?, previous: String) {
        analysis = DeepSkyReview.sameAnalysisRecipe(current, previous)
        result = DeepSkyReview.sameResultRecipe(current, previous)
        stack = DeepSkyReview.sameStackRecipe(current, previous)
    }
}
