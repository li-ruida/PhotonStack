#pragma once

#include "CommandArguments.hpp"

namespace photonstack::cli {

// CalibrationCommands.cpp
int calibrateImage(const Arguments& args);
int extractBackground(const Arguments& args);
int printHistogram(const Arguments& args);
int analyzeQuality(const Arguments& args);
int normalizeImage(const Arguments& args);
int calibrateStarColors(const Arguments& args);
int buildMasterFrame(const Arguments& args);

// StarCommands.cpp
int detectStars(const Arguments& args);
int createStarMask(const Arguments& args);
int reduceStars(const Arguments& args);
int reduceComa(const Arguments& args);

// ImageIOCommands.cpp
int inspectImage(const std::string& path);
int convertImage(const Arguments& args, const std::string& commandName = "convert");
int adjustRawPreviewImage(const Arguments& args);
int reviewPreviewImage(const Arguments& args);
int previewImage(const Arguments& args);
int cropImage(const Arguments& args);

// DevelopmentCommands.cpp
int developImage(const Arguments& args);
int stretchImage(const Arguments& args);
int applyCurves(const Arguments& args);
int protectReconstruction(const Arguments& args);
int applyLocalContrast(const Arguments& args);
int suppressDisplayGrid(const Arguments& args);
int denoiseNonlocal(const Arguments& args);
int denoiseImage(const Arguments& args);
int psfMatchImage(const Arguments& args);
int sharpenImage(const Arguments& args);
int deconvolveImage(const Arguments& args);
int coolContinuum(const Arguments& args);
int adjustColor(const std::string& mode, const Arguments& args);

// LayerCommands.cpp
int composeLayers(const Arguments& args);

// MaskBrushCommand.cpp
int paintMask(const Arguments& args);

// StackCommands.cpp
int registerImage(const Arguments& args);
int buildMosaic(const Arguments& args);
int registerBatch(const Arguments& args);
int stackImages(const Arguments& args);
int drizzleImages(const Arguments& args);

// ArtifactCommands.cpp
int processArtifacts(const std::string& mode, const Arguments& args);
int cleanArtifactSequence(const Arguments& args);
int processMeteors(const std::string& mode, const Arguments& args);
int processClouds(const std::string& mode, const Arguments& args);

} // namespace photonstack::cli
