//  The picture behind a connecting stream: a lensed light field.
//
//  One vertex function and one fragment function. One pass, no offscreen
//  textures, no bloom chain, and nothing sampled from a texture. Everything
//  between the light lobes and the 8-bit write happens in registers, so the
//  highlights keep fp32 headroom without an rgba16Float round trip.
//
//  The picture is a handful of light lobes, each one larger than half the
//  frame, so every pixel sits inside several of them at once. Colour is a
//  weighted mean in Oklab, not a sum in RGB: adding a red and a yellow in RGB
//  gives pale beige, while the Oklab mean of the same two gives a saturated
//  orange. The overlaps are therefore the best colour in the frame instead of
//  the worst, which is the whole reason for the perceptual space.
//
//  All structure comes from one mechanism: before the lobes are sampled, the
//  sample point is pushed along the perpendicular of the field's own gradient,
//  twice. A rotated gradient is divergence free by construction, so it shears
//  the lobes around each other into vortices without pinching or tearing them.
//  The gradient is closed form, so there is no noise texture anywhere and
//  nothing that can alias or crawl.
//
//  Every parameter that varies between streams arrives in a uniform. The shader
//  picks nothing at random; `StreamStartingBackdropRenderer` does, once per
//  stream, so a frame is a pure function of its uniforms and the elapsed time.

#include <metal_stdlib>
using namespace metal;

// MARK: - Layouts shared with StreamStartingBackdropRenderer.swift
//
// These mirror the Swift structs field for field. Every member is a float or a
// float2, so both languages align to 8 bytes with nothing to disagree about.
// Keep the float2s ahead of the floats and keep the float count even, and the
// two layouts stay in step.

/// One light. Sizes and offsets are in field units, never in pixels, so the
/// same numbers describe the same picture at 640x400 and at 5120x2880.
struct ServalBackdropLobe {
    /// Rest position as a fraction of the window, so a lobe stays in the same
    /// part of the frame when the window changes shape.
    float2 centerUV;
    float2 driftUV;
    float2 driftRate;
    float2 driftPhase;
    /// Major and minor radii in field units.
    float2 radius;
    /// This lobe's hue as Oklab a and b.
    float2 ab;
    float labL;
    /// length(ab), kept so the shader can restore chroma that a mix loses.
    float chroma;
    float angle;
    float spin;
    /// Bows the lobe into a crescent. Straight ellipses stack into a plaid.
    float bend;
    float bendRate;
    float intensity;
    /// Falloff exponent. 1 is a wide veil, 3 is a defined body.
    float sharp;
    /// Weight of the second, much wider lobe that reaches the far corners.
    float halo;
    /// How hard this lobe pulls on the lensing flow.
    float mass;
    /// Depth of this lobe's brightness breath, as a fraction of `intensity`.
    /// Drift moves a lobe a few percent of the frame in the seconds a connect
    /// lasts, which is not enough to see on a gradient this soft. A swell in
    /// brightness over the same seconds is.
    float pulse;
    float pulseRate;
};

struct ServalBackdropUniforms {
    float2 viewportSize;
    /// The window's shape, not the drawable's. Its two components multiply to
    /// 1, so the field covers a constant area however the window is shaped, and
    /// the drawable can stay one size while the window animates.
    float2 frame;
    /// Oklab a and b of the colour the field falls to where no lobe reaches.
    float2 ambientAB;
    float time;
    float lens;
    float lensRate;
    /// Exponent on each lobe's weight in the hue mix. Above 1 the nearest lobe
    /// keeps its own hue and only real overlaps blend, which is what stops the
    /// whole frame averaging to one orange.
    float hueSharp;
    float chromaGain;
    float chromaRestore;
    float exposure;
    float contrast;
    float ambientWeight;
    float ambientL;
    uint lobeCount;
    float pad;
};

struct ServalBackdropVaryings {
    float4 position [[position]];
};

// MARK: - Full-screen triangle

/// One oversized triangle rather than two. No diagonal seam, and no half
/// covered quads along it.
vertex ServalBackdropVaryings servalBackdropVertex(uint vertexID [[vertex_id]]) {
    const float2 corners[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    ServalBackdropVaryings out;
    out.position = float4(corners[vertexID], 0.0, 1.0);
    return out;
}

// MARK: - Oklab

/// Bjorn Ottosson's Oklab to linear sRGB. Lightness above 1 is allowed and is
/// where the HDR headroom comes from: the transform cubes L, so L = 1.6 lands
/// near 4.1 in linear light without any separate exposure term.
static float3 servalBackdropOklabToLinear(float3 lab) {
    float l = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z;
    float m = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z;
    float s = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z;

    l = l * l * l;
    m = m * m * m;
    s = s * s * s;

    return float3(
         4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
}

// MARK: - Field

static float2 servalBackdropLobeCenter(constant ServalBackdropLobe &lobe,
                                       float2 frame, float time) {
    float2 uv = lobe.centerUV + lobe.driftUV * sin(lobe.driftRate * time + lobe.driftPhase);
    return (uv - 0.5) * frame;
}

/// Perpendicular of the gradient of a simplified version of the field.
///
/// Each lobe contributes mass / (1 + r^2), whose gradient is closed form, so
/// this needs no finite differences and no epsilon that would have to scale
/// with resolution. Rotating the gradient a quarter turn gives a flow that
/// circles each lobe instead of running into it, and because a rotated gradient
/// is divergence free the flow cannot compress the picture into a crease.
static float2 servalBackdropLensFlow(float2 point,
                                     constant ServalBackdropLobe *lobes,
                                     uint count,
                                     float2 frame,
                                     float time) {
    float2 gradient = 0.0;
    for (uint index = 0; index < count; ++index) {
        constant ServalBackdropLobe &lobe = lobes[index];
        float scale = 1.0 / max(lobe.radius.x, 1e-3);
        float2 offset = (point - servalBackdropLobeCenter(lobe, frame, time)) * scale;
        float falloff = 1.0 / (1.0 + dot(offset, offset));
        gradient += (-2.0 * lobe.mass * falloff * falloff * scale) * offset;
    }
    // Rotate a quarter turn, then bound the length to 1 without flattening the
    // direction. An unbounded flow near a lobe centre would fold the space over
    // itself and show as a hard kink.
    float2 flow = float2(-gradient.y, gradient.x);
    return flow * rsqrt(1.0 + dot(flow, flow));
}

/// One lobe's weight at a point. Two terms: a body with a chosen falloff, and a
/// much wider veil. The veil is what puts every lobe's colour into every corner
/// of the frame, which is the difference between a field and a few blobs.
static float servalBackdropLobeWeight(float2 point,
                                      constant ServalBackdropLobe &lobe,
                                      float2 frame,
                                      float time) {
    float2 offset = point - servalBackdropLobeCenter(lobe, frame, time);

    float angle = lobe.angle + lobe.spin * time;
    float c = cos(angle);
    float s = sin(angle);
    float2 local = float2(c * offset.x + s * offset.y, -s * offset.x + c * offset.y);

    // Bow the lobe into a crescent. The bend is measured in field units so it
    // survives every window size, and it breathes so the crescents never settle
    // into a fixed arrangement.
    float bend = lobe.bend * (0.72 + 0.28 * sin(lobe.bendRate * time + lobe.angle));
    local.y += bend * local.x * local.x;

    local /= lobe.radius;
    float distance = dot(local, local);

    float body = pow(1.0 / (1.0 + distance), lobe.sharp);
    float veil = lobe.halo / (1.0 + distance * 0.13);

    // Each lobe breathes at its own rate and phase, so the frame's total light
    // stays about level while parts of it swell and settle against each other.
    // The phase is the vertical drift's, which is already a uniform random
    // angle. The breath runs at its own rate, so sharing that one number does
    // not tie a lobe's brightness to where it has drifted to.
    float pulse = 1.0 + lobe.pulse * sin(lobe.pulseRate * time + lobe.driftPhase.y);
    return lobe.intensity * pulse * (body + veil);
}

// MARK: - Output

/// Narkowicz's ACES fit. Rolls the brightest cores to white on its own, which
/// is the other half of the white-hot core: chroma is already collapsing by
/// then, and this finishes the job without a separate highlight term.
static float3 servalBackdropToneMap(float3 color) {
    return saturate((color * (2.51 * color + 0.03)) / (color * (2.43 * color + 0.59) + 0.14));
}

/// Interleaved gradient noise, [-0.5, 0.5]. Jimenez's constants: the cheapest
/// screen-space dither that leaves no visible structure of its own.
static float servalBackdropDither(float2 pixel) {
    return fract(52.9829189 * fract(dot(pixel, float2(0.06711056, 0.00583715)))) - 0.5;
}

fragment float4 servalBackdropFragment(
    ServalBackdropVaryings in [[stage_in]],
    constant ServalBackdropUniforms &uniforms [[buffer(0)]],
    constant ServalBackdropLobe *lobes [[buffer(1)]]) {

    float2 viewport = max(uniforms.viewportSize, float2(1.0));
    // Feature sizes are fixed in field units, so the picture is identical at any
    // resolution with the same shape. When the window changes shape the features
    // split the difference between following its width and following its height
    // instead of snapping to one of them.
    float2 frame = uniforms.frame;
    float2 point = (in.position.xy / viewport - 0.5) * frame;

    float time = uniforms.time;
    uint count = uniforms.lobeCount;

    // Two advection steps curl the lobes around each other. Each step
    // samples the field once per lobe.
    float strength = uniforms.lens * (0.78 + 0.22 * sin(uniforms.lensRate * time));
    float2 sample = point + strength * servalBackdropLensFlow(point, lobes, count, frame, time);
    sample += strength * servalBackdropLensFlow(sample, lobes, count, frame, time);

    // The ambient is the colour the frame falls to where no lobe reaches. It
    // carries the purple, so the shadows are plum rather than dead black and the
    // purple never has to compete with the warm lobes for space.
    float energy = uniforms.ambientWeight;
    float hueWeight = pow(uniforms.ambientWeight, uniforms.hueSharp);
    float2 chroma = hueWeight * uniforms.ambientAB;
    float lightness = hueWeight * uniforms.ambientL;
    float saturation = hueWeight * length(uniforms.ambientAB);

    for (uint index = 0; index < count; ++index) {
        float weight = servalBackdropLobeWeight(sample, lobes[index], frame, time);
        energy += weight;

        float hw = pow(weight, uniforms.hueSharp);
        hueWeight += hw;
        chroma += hw * lobes[index].ab;
        lightness += hw * lobes[index].labL;
        saturation += hw * lobes[index].chroma;
    }

    float inverse = 1.0 / max(hueWeight, 1e-6);
    chroma *= inverse;
    lightness *= inverse;
    saturation *= inverse;

    // A weighted mean of two hues sits inside the chroma circle, not on it, so
    // an even red and yellow mix lands a little short of a real orange. Pushing
    // the mean back out toward the mean of the two chromas recovers most of
    // that. Capped, because a red and a purple can nearly cancel and an
    // uncapped restore would slam whatever is left to full saturation.
    float mixedChroma = length(chroma);
    float restore = clamp(saturation / max(mixedChroma, 1e-4), 1.0, 1.75);
    chroma *= mix(1.0, restore, uniforms.chromaRestore);

    // Energy drives lightness on its own, biased by the mixed hue's own
    // lightness so a yellow region reads brighter than a red one at the same
    // energy. Oklab cubes L on the way out, so this curve is already HDR.
    float L = pow(max(energy, 0.0), uniforms.contrast)
        * uniforms.exposure * (0.55 + 0.60 * lightness);

    // Chroma fades in out of the deepest shadow, where a saturated Oklab colour
    // would fall outside sRGB and clamp to a false hue, and fades out again as
    // lightness passes 0.86, which is what turns the very cores white.
    float amount = uniforms.chromaGain
        * smoothstep(0.0, 0.16, L)
        * (1.0 - smoothstep(0.86, 1.30, L));

    float3 color = max(servalBackdropOklabToLinear(float3(L, chroma * amount)), 0.0);
    color = servalBackdropToneMap(color);

    // The drawable is 8-bit sRGB and this picture is almost all slow gradient,
    // which is the worst case for banding. The dither has to be one code step
    // wide measured in the values the hardware will encode, not in the linear
    // values written here, and near black those differ by more than ten times.
    // Differentiating the sRGB curve gives one code step as luminance^0.5833 /
    // 112.1. One scalar for all three channels keeps the noise neutral instead
    // of speckling the shadows with colour.
    float luminance = max(dot(color, float3(0.2126, 0.7152, 0.0722)), 0.0031308);
    float encodedStep = pow(luminance, 0.58333) * (1.0 / 112.1);
    color += servalBackdropDither(in.position.xy) * encodedStep;

    return float4(clamp(color, 0.0, 1.0), 1.0);
}
