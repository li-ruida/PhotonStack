#include "SerCommand.hpp"
#include "XisfCommand.hpp"
#include "ImagePluginCommand.hpp"
#include "TimeSeriesCommand.hpp"
#include "FrequencyStackCommand.hpp"
#include "NarrowbandCommand.hpp"
#include "ChannelCommand.hpp"
#include "MasterRegistrationCommand.hpp"
#include "LinearMatchCommand.hpp"
#include "PsfMeasurementCommand.hpp"
#include "PsfRestorationCommand.hpp"
#include "GeneralizedStretchCommand.hpp"
#include "PlateSolveCommand.hpp"
#include "SkyAnnotationCommand.hpp"
#include "SpectralCalibrationCommand.hpp"
#include "SpectralProfileCommand.hpp"
#include "CalibrationMetadataCommand.hpp"
#include "SensorMasterCommand.hpp"
#include "CalibrationJobCommand.hpp"
#include "SpectralCatalogCommand.hpp"
#include "StarLayersCommand.hpp"
#include "BackgroundReviewCommand.hpp"
#include "DeepSkyCommand.hpp"
#include "Capabilities.hpp"
#include "ImageCommands.hpp"
#include "CommandOutput.hpp"
#include "photonstack/Version.hpp"

#include <array>
#include <cctype>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <new>
#include <string_view>

namespace {

using namespace photonstack::cli;

int runCommand(const Arguments& args);

void printUsage() {
    std::cout << "PhotonStack CLI\n\n"
              << "Usage:\n"
              << "  photonstack --version\n"
              << "  photonstack capabilities --json\n"
              << "  photonstack deep-sky --help\n"
              << "  photonstack develop --help\n"
              << "  photonstack review-preview --input <image> --output <new.tiff> [--fits-preview auto|neutral|linear|structure|spectral|spectral-structure] [--preview-depth 8|16] [--render-version 2|3|4] [--trim-coverage full] [--fits-debayer on|off] [--fits-demosaic malvar|bilinear|menon|ratio|malvar-guarded] [--fits-cfa-gains r,g,b] [RAW decode options as for convert]\n"
              << "    structure targets diffuse objects in linear RGB FITS. spectral and spectral-structure require calibrated.fits in a verified SPCC result.\n"
              << "  photonstack deep-sky schema\n"
              << "  photonstack deep-sky --recipe <recipe.txt> --output-dir <new-directory> [--analyze-only] [--analysis-workers 0..8] [--stack-workers 0..16] [--compute-backend auto|cpu|metal] [--gpu-acceleration on|off]\n"
              << "  photonstack deep-sky --write-default-recipe <new-recipe.txt> [--input <directory>]\n"
              << "  photonstack deep-sky --inspect-recipe <recipe.txt>\n"
              << "  photonstack deep-sky --recipe <recipe.txt> --from-master <linear RGB FITS> --output-dir <new-directory>\n"
              << "  photonstack color-calibrate --input <linear.fits> --reference <linear.fits> [--reference-flip-y on|off] [--input-saturation <value>] [--reference-saturation <value>]\n"
              << "  photonstack develop --input <linear> --output <image> [--stellar-balance on|off] "
                 "[--brightness 1] [--tone-scale 0] [--tone-curve rational|asinh] [--color-transfer linear-light|legacy-code] [--white-point 0] [--background 0.025] [--sky-percentile 0.5] [--saturation 1] [--shadow-neutralization 0] [--star-exposure 1] [--star-peak-threshold 0] [--star-color-cleanup 0] "
                 "[--red-gain 1] [--green-gain 1] [--blue-gain 1] [--statistics-reference <matching-linear.fits>]\n"
              << "  photonstack inspect <image>\n"
              << "  photonstack convert --input <image> --output <image> "
                 "[--bit-depth auto|8|16] [--color-space srgb|linear-srgb] [--quality 0.92] "
                 "[--fits-values display|scientific] [--fits-debayer on|off] [--fits-demosaic bilinear|malvar|menon|ratio|malvar-guarded] [--fits-cfa-gains r,g,b] "
                 "[--raw-white-balance camera|auto|daylight|manual] [--raw-exposure-bias stops] "
                 "[--raw-temperature kelvin] [--raw-tint value] [--raw-black-value value] "
                 "[--raw-black-level camera|auto|manual] [--raw-demosaic fast|high] "
                 "[--raw-linear on|off]\n"
              << "  photonstack convert --input <image.fits> --output <new.fits> --fits-original\n"
              << "  photonstack convert --input <image.fits> --fits-values scientific --preflight tiff|png|jpeg|heif [--bit-depth auto|8|16] [--color-space srgb|linear-srgb]\n"
              << "  photonstack convert --input <image.fits> --fits-values scientific --preflight-or-export --output <new.tiff|new.png|new.jpg|new.heic>\n"
              << "    Scientific integer conversion requires --allow-clipping <sourceSHA> when preflight reports clipping or a nearly blank image.\n"
              << "    Scientific FITS re-encoding retains supported same-grid celestial WCS and BUNIT only. Use --fits-original to keep all HDUs and headers.\n"
              << "  photonstack run <workflow-file>\n"
              << "  photonstack fits inspect <image>\n"
              << "  photonstack fits convert --input <fits> --output <image> "
                 "[--fits-values display|scientific] [--fits-debayer on|off] [--fits-demosaic bilinear|malvar|menon|ratio|malvar-guarded] [--fits-cfa-gains r,g,b]\n"
              << "  photonstack raw inspect <raw>\n"
              << "  photonstack raw convert --input <raw> --output <image> "
                 "[--bit-depth auto|8|16] [--color-space srgb|linear-srgb] [--quality 0.92] "
                 "[--raw-white-balance camera|auto|daylight|manual] [--raw-exposure-bias stops] "
                 "[--raw-temperature kelvin] [--raw-tint value] [--raw-black-value value] "
                 "[--raw-black-level camera|auto|manual] [--raw-demosaic fast|high] "
                 "[--raw-linear on|off]\n"
              << "  photonstack raw adjust --input <image> --output <image> "
                 "[--raw-white-balance camera|auto|daylight|manual] [--raw-exposure-bias stops] "
                 "[--raw-temperature kelvin] [--raw-tint value] [--raw-black-value value] "
                 "[--raw-black-level camera|auto|manual] [--raw-linear on|off]\n"
              << "  photonstack preview --input <image> --output <image> [--width 1600] [--fit-height pixels] "
                 "[--curve-points 0:0,0.5:0.6,1:1] [--curve-channel rgb|red|green|blue|luminance] "
                 "[--raw-white-balance camera|auto|daylight|manual] [--raw-exposure-bias stops] "
                 "[--raw-temperature kelvin] [--raw-tint value] [--raw-black-value value] "
                 "[--raw-black-level camera|auto|manual] [--raw-demosaic fast|high] "
                 "[--raw-linear on|off]\n"
              << "  photonstack crop --input <image> --output <image> [--x 0 --y 0 --width w --height h] "
                 "[--aspect 16:9 --margin 0.08]\n"
              << "  photonstack calibrate --light <image> --output <image> [--dark <image>] [--bias <image>] "
                 "[--flat <image>] [--dark-bias included|removed] [--flat-bias included|removed] "
                 "[--raw-white-balance camera|auto|daylight|manual] "
                 "[--raw-temperature kelvin] [--raw-tint value] [--raw-black-value value] "
                 "[--raw-exposure-bias stops] [--raw-black-level camera|auto|manual] "
                 "[--raw-demosaic fast|high]\n"
              << "  photonstack background --input <image> --output <image> [--model global|grid|polynomial] [--polynomial-degree 2] [--exclude-ellipse x,y,major,minor,angle] "
                 "[--mode subtract|divide] [--strength 1] [--preserve-brightness on|off] "
                 "[--protect-bright-targets on|off]\n"
              << "  photonstack clouds detect --input <image> [--grid-x 32] [--grid-y 20]\n"
              << "  photonstack clouds temporal-detect --input <image> --reference <image> --reference <image> [...]\n"
              << "  photonstack clouds temporal-remove --input <image> --reference <image> --reference <image> [...] --output <image> "
                 "[--selected-indices 0,2] [--strength 0.65] [--feather-radius 24]\n"
              << "  photonstack clouds remove --input <image> --output <image> "
                 "[--selected-indices 0,2] [--strength 0.65] [--feather-radius 24]\n"
              << "  photonstack histogram --input <image> [--bins 256]\n"
              << "  photonstack quality --input <image> [--sigma-threshold 3.0]\n"
              << "  photonstack normalize --input <image> --output <image> [--model global|local] "
                 "[--reference <image>] [--target-background 0.25] [--target-scale 1] [--grid-x 16] [--grid-y 12]\n"
              << "  photonstack stretch --input <image> --output <image> [--auto] [--black 0] [--mid 0.5] "
                 "[--white 1] [--arcsinh 0] [--target-background 0.25] [--shadows-sigma 2.8]\n"
              << "  photonstack curves --input <image> --output <image> [--points 0:0,0.5:0.6,1:1] "
                 "[--channel rgb|red|green|blue|luminance] [--preserve-gamut on|off] [RAW decode options as for convert; default --raw-linear off]\n"
              << "  photonstack local-contrast --input <image> --output <image> [--amount 0.25] [--radius 8] [--protect-structure on|off] [--fine-radius 6] [--star-chroma 1] [--continuum-curve 0:0,0.5:0.6,1:1]\n"
              << "  photonstack protect-reconstruction --input <linear.fits> --reference <direct.fits> --mask <weights.fits> --output <protected.fits> [--background-sigma 8] [--amount 1]\n"
              << "  photonstack channel-match --aligned --reference Ha=<mono.fits> --input OIII=<mono.fits> [--low 0.02 --high 0.98] --output-dir <new-directory>\n"
              << "  photonstack channel-match-inspect --recipe <recipe.txt>\n"
              << "  photonstack channel-match-replay --recipe <recipe.txt> --output-dir <new-directory>\n"
              << "  photonstack channel-register --mode stars|wcs --reference Ha --input Ha=<mono.fits> --input OIII=<mono.fits> --output-dir <new-directory>\n"
              << "  photonstack channel-registration-inspect --recipe recipe.txt\n"
              << "  photonstack channel-registration-replay --recipe recipe.txt --output-dir <new-directory>\n"
              << "  photonstack channel-compose --aligned --input Ha=<mono.fits> --input OIII=<mono.fits> --red Ha --green OIII --blue OIII --output-dir <new-directory> [--workers 1..64]\n"
              << "  photonstack channel-replay --recipe recipe.txt --output-dir <new-directory> [--red <expression>] [--green <expression>] [--blue <expression>]\n"
              << "  photonstack channel-inspect --recipe recipe.txt\n"
              << "  photonstack narrowband-extract --input <Ha-OIII-CFA.fits> --output-dir <new-directory>\n"
              << "  photonstack narrowband-replay --recipe recipe.txt --output-dir <new-directory> [--green-ha <0..1>] [--sampling red-grid|cell-average]\n"
              << "  photonstack narrowband-inspect --recipe recipe.txt\n"
              << "  photonstack narrowband-stack --output-dir <new-directory> <CFA.fits>...\n"
              << "    extract/stack sampling: [--sampling red-grid|cell-average] (default: red-grid; legacy recipes retain cell-average)\n"
              << "    extract/stack calibration: [--bias <CFA.fits>] [--dark <CFA.fits> --dark-bias included|removed] [--flat <CFA.fits> --flat-bias included|removed]\n"
              << "  photonstack narrowband-compose --ha <Ha.fits> --oiii <OIII.fits> --green-ha <0..1> --output-dir <new-directory>\n"
              << "  photonstack frequency-stack --plan <prepared.psfreq> --output <linear.fits> [--threads 1]\n"
              << "  photonstack denoise --input <image> --output <image> [--amount 0.5] [--chroma-amount 0.5] "
                 "[--radius 1]\n"
              << "  photonstack sharpen --input <image> --output <image> [--amount 0.35] [--radius 1]\n"
              << "  photonstack suppress-grid --input <display.tiff|png> --output <new.tiff|png> [--amount 1]\n"
              << "  photonstack denoise-nonlocal --input <linear RGB FITS> --blend-map <FITS> --output <new FITS> --h <distance units> [--mode luminance|conservative-rgb] [--red-weight 0.2126] [--green-weight 0.7152] [--blue-weight 0.0722]\n"
              << "  photonstack psf-match --input <linear.fits> --output <linear.fits> --cov-xx <px2> --cov-yy <px2> --cov-xy <px2> [--strength 0.7]\n"
              << "  photonstack psf-measure --input <linear.fits> --output-dir <new-directory> [--channel luminance|red|green|blue --sigma 5 --saturation 0 --exclude 1,7,9]\n"
              << "  photonstack plate-solve --input <master.fits> --solver </path/solve-field> --index </path/index.fits> [--index <more.fits>] --index-frame ICRS --output-dir <new-directory> [--timeout 120 --scale-low 1 --scale-high 4]\n"
              << "  photonstack plate-solve-inspect --recipe <recipe.txt>\n"
              << "  photonstack plate-solve-replay|plate-solve-export --recipe <recipe.txt> --output-dir <new-directory>\n"
              << "  photonstack sky-annotate --input <solved.fits> --output-dir <new-directory> [--category all|galaxies|nebulae|clusters|other --query name --limiting-magnitude 18 --max-objects 200 --include-unknown 1 --outlines 1 --labels 1 --preview-width 1600 --catalog-dir directory]\n"
              << "  photonstack sky-annotation-inspect|sky-annotation-replay|sky-annotation-export --recipe <recipe.txt> [--output-dir <new-directory>]\n"
              << "  photonstack spcc --input <solved-linear-rgb.fits> --profile <profile.txt> --catalog <catalog.txt> --output-dir <new-directory> [--radius 8 --sky-inner 11 --sky-outer 15 --saturation 0 --min-snr 20 --exclude source-id,... --expected-sha sha256]\n"
              << "    Quality limits: --max-center-offset 2 --max-spectral-error 0.1 --max-aperture-color-change 0.03 --max-validation-log-error 0.2\n"
              << "  photonstack spcc-inspect|spcc-replay|spcc-export --recipe <recipe.txt> [--output-dir <new-directory> | --output <new.fits>] [--expected-sha sha256]\n"
              << "  photonstack spcc-preview --recipe <recipe.txt> --output <new.tiff> [--full-resolution 0|1 --expected-sha sha256]\n"
              << "  photonstack spcc-profile-inspect --profile <profile.txt> [--expected-sha sha256]\n"
              << "  photonstack calibration-inspect <frame1.fits> [frame2.fits ...]\n"
              << "  photonstack sensor-master-build --manifest <inputs.txt> --output-dir <new-directory> [--memory-mib 512 --threads 4 --tile-pixels 65536]\n"
              << "  photonstack sensor-master-inspect|sensor-master-replay --recipe <recipe.txt> [--output-dir <new-directory>]\n"
              << "  photonstack calibration-plan --manifest <acquisition-list.txt>\n"
              << "  photonstack calibration-declare --manifest <declarations.txt> --output-dir <new-folder>\n"
              << "  photonstack time-series --recipe <sequence.txt> --output-dir <new-directory>\n"
              << "  photonstack plugin-inspect --definition <tool.psplugin>\n"
              << "  photonstack plugin-run --definition <tool.psplugin> --input <linear.fits> --output-dir <new-directory>\n"
              << "  photonstack xisf-import --input <image.xisf> --output-dir <new-directory> [--image 0]\n"
              << "  photonstack xisf-export --input <image.fits> --output-dir <new-directory> [--compression zlib|none]\n"
              << "  photonstack ser-inspect --input <capture.ser> [--byte-order compatibility|specification|little|big]\n"
              << "  photonstack ser-extract --input <capture.ser> --output-dir <new-folder> [--first 0 --count 100 --step 1 --byte-order compatibility]\n"
              << "  photonstack star-layers linear-split --input <linear.fits> --starless <linear-starless.fits> --output-dir <new-folder>\n"
              << "  photonstack star-layers linear-render --layers <folder> --output-dir <new-folder> [--stars-ev -1 --nebula-ev 0]\n"
              << "  photonstack sensor-quality --input <master.fits> --output-dir <new-folder> [--sigma 8 --absolute-tolerance 10 --flat-min 0.5 --flat-max 1.5]\n"
              << "  photonstack calibration-run --manifest <job.txt> --output-dir <new-job> [--max-frames <n>]\n"
              << "  photonstack calibration-resume --job <saved-job> [--max-frames <n>]\n"
              << "  photonstack calibration-job-inspect --job <saved-job>\n"
              << "  photonstack calibration-match --input <frame.fits> --master <master.fits> --role bias|dark|flat|dark-flat [--temperature-tolerance 1 --expected-input-sha sha256 --expected-master-sha sha256]\n"
              << "  photonstack spcc-narrowband-profile --profile <base.txt> --layout mono|osc-dual|extracted-hoo --centers r,g,b --widths r,g,b --name <name> --output-dir <new-directory> [--expected-sha sha256]\n"
              << "  photonstack spcc-field --input <solved-linear-rgb.fits> [--expected-sha sha256]\n"
              << "  photonstack spcc-catalog-inspect --catalog <catalog.txt> [--expected-sha sha256]\n"
              << "  photonstack ghs-stretch --input <master.fits|developed.tiff> --output-dir <new-directory> [--log-stretch 3 --local-intensity 1 --symmetry 0 --shadow-protection 0 --highlight-protection 1 --mode luminance|independent|saturation --inverse on|off --chain-recipe <previous/recipe.txt> --black value --white value --preview-width 1200]\n"
              << "  photonstack ghs-inspect|ghs-replay --recipe <recipe.txt> [--output-dir <new-directory>]\n"
              << "  photonstack psf-restore --measurement <recipe.txt> --output-dir <new-directory> [--iterations 8 --amount 1 --pedestal 0 --noise-sigma 0 --protect-above 0 --threads 4 --spatial-mode global|quadrants --noise-model constant|poisson|poisson-gaussian --electrons-per-unit 1 --read-noise-electrons 0]\n"
              << "  photonstack psf-restoration-inspect --recipe <recipe.txt>\n"
              << "  photonstack psf-restoration-replay --recipe <recipe.txt> --output-dir <new-directory>\n"
              << "  photonstack psf-inspect --recipe <recipe.txt>\n"
              << "  photonstack deconvolve --input <image> --output <image> [--iterations 8] [--radius 2] [--sigma 1.2]\n"
              << "  photonstack color neutralize --input <image> --output <image> [--strength 1]\n"
              << "  photonstack color saturate --input <image> --output <image> [--amount 0.2]\n"
              << "  photonstack color cool-continuum --input <display> --output <display> [--amount 0.06] [--radius 32] [--estimator source-excluded|opening]\n"
              << "  photonstack color remove-green --input <image> --output <image> [--amount 0.65] "
                 "[--background-limit 0.32] [--green-method background|average-neutral] [--preserve-lightness on|off]\n"
              << "  photonstack master --output <image> [--method median|average] "
                 "[--raw-white-balance camera|auto|daylight|manual] [--raw-exposure-bias stops] "
                 "[--raw-temperature kelvin] [--raw-tint value] [--raw-black-value value] "
                 "[--raw-black-level camera|auto|manual] [--raw-demosaic fast|high] <image>...\n"
              << "  photonstack background-review --input <master> --output-dir <new-directory> [--samples points.txt] [--model polynomial|rbf] [--degree 2] [--rbf-smoothing 0.001] [--rbf-reject on|off] [--strength 0.35] [--preserve-brightness on|off] [--inspect-only on|off] [--expected-sha sha256]\n"
              << "  photonstack star-layers split --input developed.tiff --starless starless.tiff --output-dir <new-directory>\n"
              << "  photonstack star-layers render --layers <directory> --output-dir <new-directory> "
                 "[--stars-ev 0] [--nebula-ev 0] [--nebula-gamma 1] [--stars-saturation 1] [--nebula-saturation 1]\n"
              << "  photonstack mask-brush (--input <mask> --strokes <file> | --base black|white --width <n> --height <n> [--strokes <file>]) --output <new.png>\n"
              << "  photonstack layer-compose --output <new.png|new.fits> --layer <image> [--blend normal|screen|lighten|multiply|overlay] "
                 "[--opacity 0..1] [--mask <image> [--mask-digest] [--invert on|off] [--density 0..1] [--feather 0..0.1]] [--layer ...] (display only)\n"
              << "  photonstack mosaic --output <image> [--overlap-pixels 0] [--projection planar|cylindrical|cylindrical-precise] "
                 "[--layout horizontal|grid] [--columns 2] [--alignment manual|auto|wcs] "
                 "[--blend average|feather|multiband] [--exposure-match on|off] [--background-match adaptive|constant] [--seam-diagnostics on|off] [--preview-width 1200] "
                 "[--alignment-width 2304] <image>...\n"
              << "  photonstack register --reference <image> --moving <image> --output <image> "
                 "[--mode translation|similarity|affine|distortion] [--minimum-matches 3]\n"
              << "  photonstack register-batch --reference <image> --output-dir <directory> [--input <directory>] "
                 "[--mode translation|similarity|affine|distortion] [--output-format tiff|png|fits] "
                 "[--include-reference on|off] <image>...\n"
              << "  photonstack stack --input <directory> --output <image> "
                 "[--method average|weighted|median|sigma|winsorized|percentile|maximum|minimum] "
                 "[--align translation|similarity|affine|distortion] [--minimum-matches 3] "
                 "[--fits-debayer on|off] [--fits-demosaic bilinear|malvar|menon|ratio|malvar-guarded] [--fits-cfa-gains r,g,b] [--normalize-background on|off] [--interpolation bilinear|bicubic] [--frame-weights w1,w2,...] [--alignment-reference image] [--refine-centroids on|off]\n"
              << "  photonstack stack --output <image> [--method average|weighted|median|sigma|winsorized|percentile|maximum|minimum] "
                 "[--align translation|similarity|affine|distortion] [--minimum-matches 3] "
                 "<image>...\n"
              << "  photonstack drizzle --output <image> [--scale 2] [--pixfrac 1] "
                 "[--align none|translation|similarity|affine|distortion] "
                 "[--match-tolerance 12] <image>...\n"
              << "  photonstack artifacts detect --input <image> [--preserve-meteors on|off] "
                 "[--include-meteors on|off]\n"
              << "  photonstack artifacts remove --input <image> --output <image> "
                 "[--remove-kinds airplane,drone,satellite] [--selected-indices 0,2] "
                 "[--detected-trails-v1 <encoded>] [--preserve-meteors on|off]\n"
              << "  photonstack artifacts clean-sequence --input <directory> --output-dir <directory> "
                 "[--output-format tiff|png] [--min-weight 0.3] [--sequence-min-length 36] "
                 "[--sequence-min-brightness 0.02] [--recurrence-threshold 2] "
                 "[--remove-kinds airplane,drone,satellite] [--preserve-meteors on|off]\n"
              << "  photonstack meteors extract --input <image> --output <png> "
                 "[--min-confidence 0.35] [--mask-radius 3] [--feather-radius 6]\n"
              << "  photonstack meteors restore --base <stacked> --source <image> --output <image> "
                 "[--opacity 1] [--min-confidence 0.35]\n"
              << "  photonstack meteors compose --base <stacked> --layer <png> --output <image> [--opacity 1]\n"
              << "  photonstack stars detect --input <image> [--sigma-threshold 3.0] [--min-peak 0.05] [--max-stars 50000] [--summary-only]\n"
              << "  photonstack stars mask --input <image> --output <image> [--fits-display-input] [--radius 2] [--large-radius 6] [--layered] [--sigma-threshold 3.0] [--min-peak 0.05] [--max-stars 50000]\n"
              << "  photonstack stars reduce --input <image> --output <image> [--amount 0.35] [--profile-aware] "
                 "[--edge-aware on|off]\n"
              << "  photonstack stars coma --input <image> --output <image> [--amount 0.80] [--radius 10] "
                 "[--eccentricity 0.22] [--edge-aware on|off]\n"
              << "  photonstack help\n\n"
              << "Current formats: PNG, JPEG, HEIF/HEIC, TIFF, FITS, and Apple ImageIO RAW formats on macOS\n";
}

void printVersion() {
    std::cout << "PhotonStack " << photonstack::kPhotonStackVersion << '\n'
              << "Engine " << photonstack::kPhotonStackEngineVersion << '\n'
              << "Commit " << photonstack::kPhotonStackGitCommit << '\n'
              << "Build " << photonstack::kPhotonStackBuildDate << '\n';
}

std::string commandLabel(const Arguments& args) {
    if (args.empty()) {
        return "unknown";
    }
    if ((args.front() == "color" || args.front() == "stars" || args.front() == "fits" || args.front() == "raw") &&
        args.size() > 1) {
        return args.front() + " " + args[1];
    }
    return args.front();
}

std::vector<std::string> splitWorkflowLine(const std::string& line) {
    std::vector<std::string> args;
    std::string current;
    bool inQuote = false;
    char quote = '\0';

    for (std::size_t i = 0; i < line.size(); ++i) {
        const char c = line[i];
        if (!inQuote && c == '#') {
            break;
        }
        if (inQuote) {
            if (c == quote) {
                inQuote = false;
            } else {
                current.push_back(c);
            }
            continue;
        }
        if (c == '"' || c == '\'') {
            inQuote = true;
            quote = c;
            continue;
        }
        if (std::isspace(static_cast<unsigned char>(c))) {
            if (!current.empty()) {
                args.push_back(current);
                current.clear();
            }
            continue;
        }
        current.push_back(c);
    }
    if (inQuote) throw std::invalid_argument("Unterminated quote in workflow line");
    if (!current.empty()) {
        args.push_back(current);
    }
    return args;
}

int runWorkflow(const std::filesystem::path& path) {
    std::ifstream file(path);
    if (!file) {
        printError("InputFileNotFound", "Workflow file could not be opened");
        return 1;
    }

    std::vector<std::vector<std::string>> workflowSteps;
    std::string line;
    while (std::getline(file, line)) {
        std::vector<std::string> args;
        try { args = splitWorkflowLine(line); }
        catch (const std::invalid_argument& error) {
            printError("ArgumentInvalid", error.what());
            return 1;
        }
        if (args.empty()) {
            continue;
        }
        if (args.front() == "photonstack") {
            args.erase(args.begin());
        }
        workflowSteps.push_back(args);
    }

    std::size_t step = 0;
    const auto total = workflowSteps.size();
    for (const auto& args : workflowSteps) {
        ++step;
        const auto command = commandLabel(args);
        printProgressEvent(
            "workflow",
            command,
            "step",
            total == 0 ? 1.0 : static_cast<double>(step - 1) / static_cast<double>(total),
            step,
            total
        );
        const int status = runCommand(args);
        if (status != 0) {
            printError("WorkflowStepFailed", "Workflow failed at step " + std::to_string(step));
            return status;
        }
        printProgressEvent(
            "workflow",
            command,
            "step-complete",
            total == 0 ? 1.0 : static_cast<double>(step) / static_cast<double>(total),
            step,
            total
        );
    }

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"run\",\n"
              << "  \"steps\": " << step << "\n"
              << "}\n";
    return 0;
}

int runCommandImpl(const Arguments& args) {
    if (args.empty() || args[0] == "help" || args[0] == "--help" || args[0] == "-h") {
        printUsage();
        return args.empty() ? 1 : 0;
    }
    const auto& command = args.front();
    if (command == "--version" || command == "version") {
        printVersion();
        return 0;
    }
    if (command == "capabilities") {
        if (args.size() != 2 || args[1] != "--json")
            throw CommandError{"ArgumentInvalid", "Usage: photonstack capabilities --json"};
        photonstack::cli::writeCapabilities(std::cout);
        return 0;
    }
    if (command == "run") {
        if (args.size() != 2) throw CommandError{"ArgumentInvalid", "Usage: photonstack run <workflow-file>"};
        return runWorkflow(args[1]);
    }
    const auto tail = [&](std::size_t n) { return Arguments(args.begin() + n, args.end()); };
    const std::string_view mode = args.size() > 1 ? std::string_view(args[1]) : std::string_view{};
    const bool codec = command == "raw" || command == "fits";
    if (command == "inspect" || (codec && mode == "inspect")) {
        if (args.size() != (codec ? 3 : 2)) {
            std::cerr << "Usage: photonstack " << commandLabel(args) << " <image>\n";
            return 1;
        }
        return inspectImage(args.back());
    }
    if (command == "convert") return convertImage(tail(1));
    if (codec) {
        if (mode == "convert") return convertImage(tail(2), command + " convert");
        if (command == "raw" && mode == "adjust") return adjustRawPreviewImage(tail(2));
        const auto choices = command == "raw" && args.size() > 1 ? "inspect|convert|adjust" : "inspect|convert";
        throw CommandError{"ArgumentInvalid", "Usage: photonstack " + command + " " + choices + " ..."};
    }

    // Single commands receive only the arguments after their name.
    using Handler = int (*)(const Arguments&);
    struct Command { std::string_view name; Handler run; };
    static constexpr Command commands[] = {
        {"review-preview", reviewPreviewImage},
        {"deep-sky", runDeepSkyCommand},
        {"calibrate", calibrateImage},
        {"background", extractBackground},
        {"histogram", printHistogram},
        {"quality", analyzeQuality},
        {"normalize", normalizeImage},
        {"color-calibrate", calibrateStarColors},
        {"develop", developImage},
        {"stretch", stretchImage},
        {"curves", applyCurves},
        {"local-contrast", applyLocalContrast},
        {"protect-reconstruction", protectReconstruction},
        {"denoise", denoiseImage},
        {"denoise-nonlocal", denoiseNonlocal},
        {"suppress-grid", suppressDisplayGrid},
        {"sharpen", sharpenImage},
        {"psf-match", psfMatchImage},
        {"deconvolve", deconvolveImage},
        {"master", buildMasterFrame},
        {"layer-compose", composeLayers},
        {"mask-brush", paintMask},
        {"mosaic", buildMosaic},
        {"register", registerImage},
        {"register-batch", registerBatch},
        {"stack", stackImages},
        {"drizzle", drizzleImages},
        {"preview", previewImage},
        {"crop", cropImage},
    };
    for (const auto& entry : commands)
        if (command == entry.name) return entry.run(tail(1));

    // Families use argv[0] to select their operation and report a stable
    // machine-readable error code even when a library throws.
    struct Family {
        std::array<std::string_view, 5> names;
        Handler run;
        const char* errorCode;
    };
    static constexpr Family families[] = {
        {{"background-review"}, runBackgroundReview, "BackgroundReviewFailed"},
        {{"time-series"}, runTimeSeries, "TimeSeriesFailed"},
        {{"plugin-inspect", "plugin-run"}, runImagePlugin, "ImagePluginFailed"},
        {{"xisf-import", "xisf-export"}, runXisf, "XisfExchangeFailed"},
        {{"ser-inspect", "ser-extract"}, runSer, "SerSequenceFailed"},
        {{"star-layers"}, runStarLayers, "StarLayersFailed"},
        {{"sky-annotate", "sky-annotation-inspect", "sky-annotation-replay", "sky-annotation-export"},
         runSkyAnnotation, "SkyAnnotationFailed"},
        {{"spcc-profile-inspect"}, runSpectralProfileInspection, "SpectralProfileFailed"},
        {{"sensor-master-build", "sensor-master-inspect", "sensor-master-replay"},
         runSensorMaster, "SensorMasterFailed"},
        {{"calibration-run", "calibration-resume", "calibration-job-inspect"},
         runCalibrationJob, "CalibrationJobFailed"},
        {{"calibration-declare"}, runAcquisitionDeclaration, "CalibrationDeclarationFailed"},
        {{"sensor-quality"}, runSensorQuality, "SensorQualityFailed"},
        {{"calibration-inspect", "calibration-match", "calibration-plan"},
         runCalibrationMetadata, "CalibrationMetadataFailed"},
        {{"spcc-narrowband-profile"}, runNarrowbandProfile, "SpectralProfileFailed"},
        {{"spcc-field", "spcc-catalog-inspect"}, runSpectralCatalog, "SpectralCatalogFailed"},
        {{"spcc", "spcc-inspect", "spcc-replay", "spcc-export", "spcc-preview"},
         runSpectralCalibration, "SpectralCalibrationFailed"},
        {{"plate-solve", "plate-solve-inspect", "plate-solve-replay", "plate-solve-export"},
         runPlateSolve, "PlateSolveFailed"},
        {{"ghs-stretch", "ghs-inspect", "ghs-replay"}, runGeneralizedStretch, "GeneralizedStretchFailed"},
        {{"psf-restore", "psf-restoration-inspect", "psf-restoration-replay"},
         runPsfRestoration, "PsfRestorationFailed"},
        {{"psf-measure", "psf-inspect"}, runPsfMeasurement, "PsfMeasurementFailed"},
        {{"channel-match", "channel-match-inspect", "channel-match-replay"}, runLinearMatch, "LinearMatchFailed"},
        {{"channel-register", "channel-registration-inspect", "channel-registration-replay"},
         runMasterRegistration, "MasterRegistrationFailed"},
        {{"channel-compose", "channel-inspect", "channel-replay"}, runChannels, "ChannelCompositionFailed"},
        {{"narrowband-extract", "narrowband-compose", "narrowband-stack", "narrowband-replay", "narrowband-inspect"},
         runNarrowband, "NarrowbandFailed"},
    };
    for (const auto& family : families) {
        for (const auto name : family.names) {
            if (name.empty()) break;
            if (name != command) continue;
            try {
                return family.run(args);
            } catch (const std::exception& error) {
                throw CommandError{family.errorCode, error.what()};
            }
        }
    }
    if (command == "frequency-stack") {
        try {
            return runFrequencyStack(tail(1));
        } catch (const std::exception& error) {
            throw CommandError{"FrequencyStackFailed", error.what()};
        }
    }
    if (command == "color") {
        if (mode == "cool-continuum") return coolContinuum(tail(2));
        if (mode == "neutralize" || mode == "saturate" || mode == "remove-green")
            return adjustColor(args[1], tail(2));
        throw CommandError{"ArgumentInvalid", "Usage: photonstack color neutralize|saturate|remove-green|cool-continuum ..."};
    }
    if (command == "artifacts") {
        if (mode == "clean-sequence") return cleanArtifactSequence(tail(2));
        if (mode == "detect" || mode == "remove") return processArtifacts(args[1], tail(2));
        throw CommandError{"ArgumentInvalid", "Usage: photonstack artifacts detect|remove|clean-sequence ..."};
    }
    if (command == "meteors") {
        if (mode == "extract" || mode == "restore" || mode == "compose") return processMeteors(args[1], tail(2));
        throw CommandError{"ArgumentInvalid", "Usage: photonstack meteors extract|restore|compose ..."};
    }
    if (command == "clouds") {
        if (mode == "detect" || mode == "temporal-detect" || mode == "remove" || mode == "temporal-remove")
            return processClouds(args[1], tail(2));
        throw CommandError{"ArgumentInvalid", "Usage: photonstack clouds detect|temporal-detect|remove|temporal-remove ..."};
    }
    if (command == "stars") {
        if (mode == "detect") return detectStars(tail(2));
        if (mode == "mask") return createStarMask(tail(2));
        if (mode == "reduce") return reduceStars(tail(2));
        if (mode == "coma") return reduceComa(tail(2));
        throw CommandError{"ArgumentInvalid", "Usage: photonstack stars detect|mask|reduce|coma ..."};
    }

    std::cerr << "Unknown command: " << command << "\n\n";
    printUsage();
    return 1;
}

int runCommand(const Arguments& args) {
    if (args.empty()) {
        return runCommandImpl(args);
    }

    const auto command = commandLabel(args);
    printProgressEvent(command, command, "start", 0.0);
    int status = 1;
    try {
        auto normalized = args;
        // A terminal slash (or /.) can make symlink_status follow a directory
        // link on macOS. Normalize before any command can create or clean up it.
        for (std::size_t i = 1; i + 1 < normalized.size(); ++i) {
            if (normalized[i] != "--output-dir" &&
                !(normalized[i] == "--job" && normalized.front().starts_with("calibration-"))) continue;
            std::filesystem::path directory(normalized[++i]);
            while (!directory.empty() && directory != "." && directory != directory.root_path() &&
                   (directory.filename().empty() || directory.filename() == ".")) {
                directory = directory.parent_path();
            }
            std::error_code error;
            const auto state = std::filesystem::symlink_status(directory, error);
            if (std::filesystem::is_symlink(state)) {
                printError("PathInvalid", "Directory arguments must not name a symbolic link: " + directory.string());
                return 1;
            }
            normalized[i] = directory.string();
        }
        status = runCommandImpl(normalized);
    } catch (const CommandError& error) {
        printError(error.code, error.message);
    } catch (const std::bad_alloc&) {
        printError("MemoryAllocationFailed", "The command could not allocate enough memory");
    } catch (const std::exception& error) {
        printError("InternalError", error.what());
    } catch (...) {
        printError("InternalError", "The command failed with an unknown internal error");
    }
    printProgressEvent(command, command, status == 0 ? "complete" : "failed", status == 0 ? 1.0 : 0.0);
    return status;
}

} // namespace

int main(int argc, char** argv) {
    const std::vector<std::string> args(argv + 1, argv + argc);
    return runCommand(args);
}
