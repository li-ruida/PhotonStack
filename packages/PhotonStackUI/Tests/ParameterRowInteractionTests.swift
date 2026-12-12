import Testing
@testable import PhotonStackUI

@Test func parameterRowPrecisionEntryRetainsPrecisionAndRejectsNonfiniteValues() {
    // Display precision must never round a valid scientific parameter on input.
    let value = 0.123456789012345
    #expect(ParameterRowValue.validated(value, in: -1...1) == value)
    #expect(ParameterRowValue.validated(-100, in: -1...1) == -1)
    #expect(ParameterRowValue.validated(100, in: -1...1) == 1)
    #expect(ParameterRowValue.validated(.nan, in: -1...1) == nil)
    #expect(ParameterRowValue.validated(.infinity, in: -1...1) == nil)
    #expect(ParameterRowValue.validated(-.infinity, in: -1...1) == nil)
}

@Test func parameterRowNormalDragTracksPointerAndReturnsFromAnEdgeWithoutHysteresis() {
    var drag = ParameterRowDrag(value: 0, startFraction: 0.25, range: -5...5, fine: false)
    #expect(drag.value == -2.5)
    drag.update(fraction: 0.65, fine: false)
    #expect(abs(drag.value - 1.5) < 1e-12)
    drag.update(fraction: 1.2, fine: false)
    #expect(drag.value == 5)
    drag.update(fraction: 0.9, fine: false)
    #expect(abs(drag.value - 4) < 1e-12)
    drag.update(fraction: -.infinity, fine: false)
    #expect(abs(drag.value - 4) < 1e-12)
}

@Test func parameterRowOptionDragIsRelativeAndModifierChangesDoNotJump() {
    // Option-down begins at the existing value, even away from the thumb.
    var drag = ParameterRowDrag(value: 4, startFraction: 0.1, range: -10...10, fine: true)
    #expect(drag.value == 4)
    drag.update(fraction: 0.6, fine: true)
    #expect(abs(drag.value - 5) < 1e-12)
    drag.update(fraction: 0.6, fine: false)
    #expect(abs(drag.value - 5) < 1e-12)
    drag.update(fraction: 0.65, fine: false)
    #expect(abs(drag.value - 6) < 1e-12)
    drag.update(fraction: 0.65, fine: true)
    #expect(abs(drag.value - 6) < 1e-12)
    drag.update(fraction: 0.55, fine: true)
    #expect(abs(drag.value - 5.8) < 1e-12)
}

@Test func parameterRowKeyboardStepsRespectRangeShiftAndFixedParameters() {
    #expect(abs(ParameterRowValue.stepped(0, in: -1...1, increasing: true, large: false) - 0.02) < 1e-12)
    #expect(abs(ParameterRowValue.stepped(0, in: -1...1, increasing: false, large: true) + 0.2) < 1e-12)
    #expect(ParameterRowValue.stepped(0.99, in: -1...1, increasing: true, large: true) == 1)
    #expect(ParameterRowValue.stepped(-0.99, in: -1...1, increasing: false, large: true) == -1)
    #expect(ParameterRowValue.stepped(2, in: 2...2, increasing: true, large: true) == 2)
}
