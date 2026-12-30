//  The picture behind a connecting stream: three layers of a spotted coat, out
//  of focus, turning slowly over each other while the whole picture ripples.
//
//  Two passes. The first paints the layers into a 256-pixel square, in Oklab,
//  where a red over a yellow gives orange instead of beige. Every spot is wider
//  than 20 of those pixels, so nothing is lost. The second reads that square
//  through long moving waves & writes the window at full resolution.
//
//  All motion comes from the CPU: `StreamStartingBackdropRenderer` places the
//  spots & moves the waves once per frame.

#include <metal_stdlib>
using namespace metal;

// MARK: - Layouts shared with StreamStartingBackdropRenderer.swift
//
// Vectors come before scalars & every size is a multiple of 8 bytes, so both
// languages lay these out the same way.

struct ServalCoatSpot {
    float2 center;
    /// Unit vector along the spot's length.
    float2 axis;
    /// One over half the length & half the width.
    float2 inverseSize;
    float2 ab;
    float labL;
    float strength;
};

struct ServalCoatUniforms {
    float2 groundAB;
    float groundL;
    /// Half the width of the field the square covers.
    float extent;
    /// Spots in the back, middle & front layers.
    uint back;
    uint middle;
    uint front;
    float pad;
};

/// One long wave that shifts the picture as it passes.
struct ServalBendWave {
    float2 wave;
    float2 shift;
    float phase;
    float pad;
};

struct ServalBendUniforms {
    float2 viewportSize;
    /// The window's width & height in field units. They multiply to 1.
    float2 frame;
    float extent;
    /// How far the picture dims behind the status text.
    float shade;
    uint waveCount;
    float pad;
};

struct ServalBackdropVaryings {
    float4 position [[position]];
    float2 unit;
};

/// One oversized triangle, so there's no diagonal seam.
vertex ServalBackdropVaryings servalBackdropVertex(uint vertexID [[vertex_id]]) {
    const float2 corners[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    ServalBackdropVaryings out;
    out.position = float4(corners[vertexID], 0.0, 1.0);
    out.unit = float2(corners[vertexID].x, -corners[vertexID].y);
    return out;
}

// MARK: - Coat

/// A soft almond: widest in the middle, drawn in toward both ends.
static float servalSpotWeight(float2 point, constant ServalCoatSpot &spot) {
    float2 offset = point - spot.center;
    float2 local = float2(dot(offset, spot.axis), dot(offset, float2(-spot.axis.y, spot.axis.x)));
    local *= spot.inverseSize;
    float along = local.x * local.x;
    float taper = 1.0 - 0.55 * along / (1.0 + along);
    float across = local.y / taper;
    return spot.strength * exp(-1.15 * (along + across * across));
}

/// Lays one layer over the picture so far. Spots in a layer share its surface,
/// so they average with each other before they cover what's below.
static float3 servalCoatLayer(float3 below, float2 point, constant ServalCoatSpot *spots,
                              uint first, uint count) {
    float3 color = 0.0;
    float total = 0.0;
    for (uint index = first; index < first + count; ++index) {
        float weight = servalSpotWeight(point, spots[index]);
        color += weight * float3(spots[index].labL, spots[index].ab);
        total += weight;
    }
    return mix(below, color / max(total, 1e-5), 1.0 - exp(-1.7 * total));
}

fragment float4 servalCoatFragment(ServalBackdropVaryings in [[stage_in]],
                                   constant ServalCoatUniforms &uniforms [[buffer(0)]],
                                   constant ServalCoatSpot *spots [[buffer(1)]]) {
    float2 point = in.unit * uniforms.extent;
    float3 color = float3(uniforms.groundL, uniforms.groundAB);
    color = servalCoatLayer(color, point, spots, 0, uniforms.back);
    color = servalCoatLayer(color, point, spots, uniforms.back, uniforms.middle);
    color = servalCoatLayer(color, point, spots, uniforms.back + uniforms.middle, uniforms.front);
    return float4(color, 1.0);
}

// MARK: - Bend

/// Bjorn Ottosson's Oklab to linear sRGB.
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

/// Cubic B-spline filtering from four bilinear reads. One pixel of the square
/// covers about 30 on a 5K display, & plain bilinear shows its grid at that size.
static float3 servalSmoothSample(texture2d<float> source, float2 uv) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    float2 size = float2(source.get_width(), source.get_height());
    float2 texel = uv * size - 0.5;
    float2 base = floor(texel);
    float2 f = texel - base;
    float2 g = 1.0 - f;
    float2 w0 = g * g * g / 6.0;
    float2 w1 = (4.0 - 3.0 * f * f * (2.0 - f)) / 6.0;
    float2 w3 = f * f * f / 6.0;
    float2 w2 = 1.0 - w0 - w1 - w3;
    float2 low = w0 + w1;
    float2 high = w2 + w3;
    float2 a = (base - 0.5 + w1 / low) / size;
    float2 b = (base + 1.5 + w3 / high) / size;
    return low.y * (low.x * source.sample(linear, a).rgb
                    + high.x * source.sample(linear, float2(b.x, a.y)).rgb)
        + high.y * (low.x * source.sample(linear, float2(a.x, b.y)).rgb
                    + high.x * source.sample(linear, b).rgb);
}

/// Interleaved gradient noise, [-0.5, 0.5]. Jimenez's constants.
static float servalBackdropDither(float2 pixel) {
    return fract(52.9829189 * fract(dot(pixel, float2(0.06711056, 0.00583715)))) - 0.5;
}

fragment float4 servalBackdropFragment(ServalBackdropVaryings in [[stage_in]],
                                       constant ServalBendUniforms &uniforms [[buffer(0)]],
                                       constant ServalBendWave *waves [[buffer(1)]],
                                       texture2d<float> coat [[texture(0)]]) {
    float2 point = (in.position.xy / max(uniforms.viewportSize, 1.0) - 0.5) * uniforms.frame;

    float2 bent = point;
    for (uint index = 0; index < uniforms.waveCount; ++index) {
        bent += waves[index].shift * sin(dot(waves[index].wave, point) + waves[index].phase);
    }
    float3 lab = servalSmoothSample(coat, 0.5 + 0.5 * bent / uniforms.extent);

    // The status text sits in the middle 44% by 26% of the window.
    float2 card = point / (uniforms.frame * float2(0.30, 0.24));
    lab *= 1.0 - uniforms.shade * exp(-0.5 * dot(card, card));

    float3 color = max(servalBackdropOklabToLinear(lab), 0.0);

    // Slow gradients band in 8 bits. One code step of the sRGB curve is about
    // luminance^0.5833 / 112.1 in linear light.
    float luminance = max(dot(color, float3(0.2126, 0.7152, 0.0722)), 0.0031308);
    color += servalBackdropDither(in.position.xy) * pow(luminance, 0.58333) / 112.1;
    return float4(saturate(color), 1.0);
}
