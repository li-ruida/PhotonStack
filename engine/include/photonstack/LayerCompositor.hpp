#pragma once

#include "photonstack/ImageBuffer.hpp"

namespace photonstack {

enum class LayerBlend { Normal, Screen, Lighten, Multiply, Overlay };

struct LayerStyle {
    LayerBlend blend = LayerBlend::Normal;
    double opacity = 1;
    bool invert = false;
    double density = 1;
    double feather = 0; // Gaussian sigma as a fraction of the shorter layer edge.
};

// Display-domain layers only. Supply straight RGBA in bottom-to-top order.
// The first layer owns the canvas. Later images share its lower-left origin.
// Moving the first image into the accumulator avoids another full-frame copy.
class LayerCompositor {
  public:
    void add(ImageBuffer layer, const LayerStyle& style, const ImageBuffer* mask = nullptr);
    ImageBuffer finish() &&;

  private:
    ImageBuffer canvas_;
    bool passthrough_ = false;
};

} // namespace photonstack
