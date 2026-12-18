// Adapted from Distortion Waves 0.1.0 by Jakub Antalik (libraries.dev/waves), MIT License.
// Full notice: ThirdPartyNotices/DistortionWaves-LICENSE.md.

#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

constant float DW_PI = 3.14159265f;
constant int DW_LUMPS = 7;

constant float3 dwSpectrum[5] = {
    float3(0.571f, 0.0f, 0.0f),
    float3(0.343f, 0.206f, 0.0f),
    float3(0.086f, 0.588f, 0.086f),
    float3(0.0f, 0.206f, 0.343f),
    float3(0.0f, 0.0f, 0.571f)
};

// 4-point golden-angle disk offsets for fast progressive blur around the center tap.
constant float2 dwBlurDisk[4] = {
    float2( 0.72f,  0.00f),
    float2(-0.53f,  0.49f),
    float2( 0.06f, -0.72f),
    float2(-0.52f, -0.50f)
};

struct DWField {
    float d;
    float2 n;
    float2 raw;
    float l;
};

static inline float dwHeldAt(float2 p, float2 origin, float hold) {
    if (hold <= 0.0f) return 1.0f;
    return smoothstep(hold * 0.9f, hold * 1.8f, length(p - origin));
}

static inline DWField dwFieldAt(float2 p, float2 origin, float radius, float time, float swell) {
    float2 raw = p - origin;
    float l = max(length(raw), 1e-3f);
    float2 n = raw / l;
    float a = atan2(raw.y, raw.x);
    float bend = 0.62f * sin(2.0f * a + time * 1.1f) + 0.38f * sin(3.0f * a - time * 1.5f + 1.7f);
    DWField o;
    o.d = (l - radius) + swell * bend;
    o.n = n;
    o.raw = raw;
    o.l = l;
    return o;
}

static inline float3 dwSampleBlur(
    SwiftUI::Layer layer,
    float2 pt,
    float blurRadius,
    float2 minPt,
    float2 maxPt
) {
    float2 cPt = clamp(pt, minPt, maxPt);
    float3 center = float3(layer.sample(cPt).rgb);
    if (blurRadius <= 0.25f) {
        return center;
    }
    float3 acc = center * 0.32f;
    float r = blurRadius * 0.85f;
    for (int k = 0; k < 4; k++) {
        float2 sp = clamp(pt + dwBlurDisk[k] * r, minPt, maxPt);
        acc += float3(layer.sample(sp).rgb) * 0.17f;
    }
    return acc;
}

static inline float dwContinuousRectSDF(float2 p, float2 halfSize, float radius) {
    float a = min(radius * 1.528665f, min(halfSize.x, halfSize.y));
    float2 q = abs(p) - (halfSize - a);
    if (q.x <= 0.0f || q.y <= 0.0f) {
        return max(fabs(p.x) - halfSize.x, fabs(p.y) - halfSize.y);
    }
    const float n = 3.26f;
    float2 u = q / max(a, 1e-3f);
    float norm = pow(pow(max(u.x, 0.0f), n) + pow(max(u.y, 0.0f), n), 1.0f / n);
    float2 gg = pow(max(u / max(norm, 1e-4f), float2(0.0f)), float2(n - 1.0f));
    return (norm - 1.0f) * a / max(length(gg), 1e-3f);
}

static inline float2 dwPerimeterAt(float2 p, float2 halfSize, float r) {
    float ex = max(halfSize.x - r, 0.0f);
    float ey = max(halfSize.y - r, 0.0f);
    float arc = 0.5f * DW_PI * r;
    float P = 4.0f * (ex + ey + arc);
    float ax = fabs(p.x);
    float ay = fabs(p.y);
    if (ax > ex && ay > ey) {
        float2 v = p - float2(copysign(ex, p.x), copysign(ey, p.y));
        float a;
        float base;
        if (p.x >= 0.0f && p.y < 0.0f) {
            a = atan2(v.x, -v.y);
            base = ex;
        } else if (p.x >= 0.0f) {
            a = atan2(v.y, v.x);
            base = ex + arc + 2.0f * ey;
        } else if (p.y >= 0.0f) {
            a = atan2(-v.x, v.y);
            base = 3.0f * ex + 2.0f * arc + 2.0f * ey;
        } else {
            a = atan2(-v.y, -v.x);
            base = 3.0f * ex + 3.0f * arc + 4.0f * ey;
        }
        return float2(base + r * clamp(a, 0.0f, 0.5f * DW_PI), P);
    }
    bool sideHit = ax > ex ? true : (ay > ey ? false : (halfSize.x - ax) < (halfSize.y - ay));
    if (sideHit) {
        return float2(
            p.x >= 0.0f ? ex + arc + (p.y + ey) : 3.0f * ex + 3.0f * arc + 2.0f * ey + (ey - p.y),
            P
        );
    }
    return float2(
        p.y < 0.0f ? (p.x >= 0.0f ? p.x : P + p.x) : ex + 2.0f * arc + 2.0f * ey + (ex - p.x),
        P
    );
}

static inline float dwLumpHash(int i, float a, float b) {
    float v = sin(float(i) * a + b) * 43758.5453f;
    return v - floor(v);
}

static inline float dwRimThickness(float s, float P, float time, float pulse) {
    float t = 0.08f;
    float pSafe = max(P, 1.0f);
    for (int i = 0; i < DW_LUMPS; i++) {
        float a = dwLumpHash(i, 12.9898f, 1.3f);
        float b = dwLumpHash(i, 78.233f, 4.1f);
        float c = dwLumpHash(i, 39.425f, 2.7f);
        float centre = (pSafe * (float(i) + 0.35f * a)) / float(DW_LUMPS)
            + time * (-22.0f + 44.0f * b) * (1.0f + 2.0f * pulse);
        float len = max((pSafe / float(DW_LUMPS)) * (0.2f + 0.25f * c), 1.0f);
        float breath = (0.25f + 0.3f * pulse) * sin(time * (1.1f + 1.2f * a) * (1.0f + pulse) + float(i) * 2.4f);
        float depth = (0.2f + 2.6f * b) * (1.0f + breath);

        float ds = s - centre;
        ds -= pSafe * floor(ds / pSafe + 0.5f);
        float k = ds / len;
        t += depth * exp(-k * k);
    }
    return t / 1.0498f;
}

static inline float dwDither(float2 p) {
    return fract(52.9829189f * fract(dot(p, float2(0.06711056f, 0.00583715f)))) - 0.5f;
}

static inline float3 dwSrgbToOklab(float3 rgb) {
    float3 x = clamp(rgb, 0.0f, 1.0f);
    float3 lin = select(
        x / 12.92f,
        pow(max((x + 0.055f) / 1.055f, float3(0.0f)), float3(2.4f)),
        x > float3(0.04045f)
    );
    float l = pow(max(0.4122214708f * lin.r + 0.5363325363f * lin.g + 0.0514459929f * lin.b, 0.0f), 1.0f / 3.0f);
    float m = pow(max(0.2119034982f * lin.r + 0.6806995451f * lin.g + 0.1073969566f * lin.b, 0.0f), 1.0f / 3.0f);
    float s = pow(max(0.0883024619f * lin.r + 0.2817188376f * lin.g + 0.6299787005f * lin.b, 0.0f), 1.0f / 3.0f);
    return float3(
        0.2104542553f * l + 0.793617785f * m - 0.0040720468f * s,
        1.9779984951f * l - 2.428592205f * m + 0.4505937099f * s,
        0.0259040371f * l + 0.7827717662f * m - 0.808675766f * s
    );
}

static inline float3 dwOklabToSRGB(float3 c) {
    float l = c.x + 0.3963377774f * c.y + 0.2158037573f * c.z;
    float m = c.x - 0.1055613458f * c.y - 0.0638541728f * c.z;
    float s = c.x - 0.0894841775f * c.y - 1.2914855480f * c.z;
    l = l * l * l;
    m = m * m * m;
    s = s * s * s;
    float3 lin = clamp(float3(
        4.0767416621f * l - 3.3077115913f * m + 0.2309699292f * s,
        -1.2684380046f * l + 2.6097574011f * m - 0.3413193965f * s,
        -0.0041960863f * l - 0.7034186147f * m + 1.7076147010f * s
    ), 0.0f, 1.0f);
    return select(
        12.92f * lin,
        1.055f * pow(max(lin, float3(0.0f)), float3(1.0f / 2.4f)) - 0.055f,
        lin >= float3(0.0031308f)
    );
}

static inline float3 dwUnpremul(half4 c) {
    float a = max(float(c.a), 1e-4f);
    return clamp(float3(c.rgb) / a, 0.0f, 1.0f);
}

static inline float3 dwPaletteAt(float u, float3 p0, float3 p1, float3 p2, float3 p3) {
    float x = fract(u) * 4.0f;
    int i = min(int(x), 3);
    float m = fract(x);
    m = m * m * (3.0f - 2.0f * m);
    if (i == 0) return mix(p0, p1, m);
    if (i == 1) return mix(p1, p2, m);
    if (i == 2) return mix(p2, p3, m);
    return mix(p3, p0, m);
}

/// Live-screen Liquid Glass lens: anticipation pull, crest swell, 5-tap spectral chromatic
/// aberration, and progressive blur along the expanding distortion wave front.
[[ stitchable ]] half4 distortionWaveLens(
    float2 position,
    SwiftUI::Layer layer,
    float4 bounds,
    float4 originAndRadii,   // (ox, oy, radius, hold)
    float4 timingAndEnergy,  // (time, energy, swell, gravity)
    float4 lensParams,       // (amplitude, lensWidth, aberration, blurMax)
    float2 blurSpan          // (blurAhead, blurBehind)
) {
    float energy = timingAndEnergy.y;
    float gravity = timingAndEnergy.w;
    if (energy <= 0.0005f && gravity <= 0.0005f) {
        return layer.sample(position);
    }

    float2 origin = originAndRadii.xy;
    float2 p = position - bounds.xy;
    DWField w = dwFieldAt(p, origin, originAndRadii.z, timingAndEnergy.x, timingAndEnergy.z);
    float held = dwHeldAt(p, origin, originAndRadii.w);

    float u = w.d / max(1.0f, lensParams.y * (w.d > 0.0f ? 0.85f : 1.5f));
    float lift = exp(-u * u);
    float r = max(w.l, 1.0f);
    float2 swollen = w.n * (energy * lensParams.x * lift * held);
    float2 inward = w.raw / r;
    float2 s = p - swollen + inward * (gravity * exp(-r / 900.0f) * held);
    float2 split = (swollen - inward * (gravity * exp(-r / 240.0f) * held)) * lensParams.z;

    float bu = w.d / max(1.0f, w.d > 0.0f ? blurSpan.x : blurSpan.y);
    float blurRadius = energy * lensParams.w * exp(-bu * bu) * held;

    if (length(s - p) < 0.08f && length(split) < 0.08f && blurRadius < 0.25f) {
        return layer.sample(position);
    }

    float2 minPt = bounds.xy + 0.5f;
    float2 maxPt = bounds.xy + max(bounds.zw - 0.5f, float2(1.0f));
    float2 baseSample = s + bounds.xy;
    float baseAlpha = float(layer.sample(clamp(baseSample, minPt, maxPt)).a);

    float3 rgb;
    if (dot(split, split) < 0.0625f) {
        rgb = dwSampleBlur(layer, baseSample, blurRadius, minPt, maxPt);
    } else {
        rgb = float3(0.0f);
        for (int i = 0; i < 5; i++) {
            float along = (float(i) / 4.0f) * 2.0f - 1.0f;
            float3 tap = dwSampleBlur(layer, baseSample + split * along, blurRadius, minPt, maxPt);
            rgb += tap * dwSpectrum[i];
        }
    }
    return half4(half3(clamp(rgb, 0.0f, 1.0f)), half(baseAlpha));
}

/// Foreground Liquid Glass colour wave front, OKLab flowing spectrum, continuous-corner
/// iOS bezel rim lumps, and shimmering hairline. Returns premultiplied alpha.
[[ stitchable ]] half4 distortionWaveBand(
    float2 position,
    half4 currentColor,
    float4 bounds,
    float4 originAndRadii,   // (ox, oy, radius, hold)
    float4 clearAndTime,     // (clearRadius, hairClearRadius, time, swell)
    float4 glowAndRim,       // (glow, rim, strength, isLight)
    float4 bandAndRimGeom,   // (lead, tail, rimWidth, rimSoftness)
    float4 cornerAndHair,    // (cornerRadius, hairlineWidth, hairlineOpacity, hairlineWhite)
    half4 pal0,
    half4 pal1,
    half4 pal2,
    half4 pal3,
    half4 aheadColor,
    half4 behindColor
) {
    float2 size = max(bounds.zw, float2(1.0f));
    float2 p = position - bounds.xy;
    float2 origin = originAndRadii.xy;
    float radius = originAndRadii.z;
    float hold = originAndRadii.w;

    float clearRadius = clearAndTime.x;
    float hairClearRadius = clearAndTime.y;
    float time = clearAndTime.z;
    float swell = clearAndTime.w;

    float glow = glowAndRim.x;
    float rim = glowAndRim.y;
    float strength = glowAndRim.z;
    float isLight = glowAndRim.w;

    float lead = max(bandAndRimGeom.x, 1.0f);
    float tail = max(bandAndRimGeom.y, 1.0f);
    float rimWidth = max(bandAndRimGeom.z, 1.0f);
    float rimSoftness = max(bandAndRimGeom.w, 1.0f);

    float corner = cornerAndHair.x;
    float hairW = cornerAndHair.y;
    float hairO = cornerAndHair.z;
    float hairWhite = cornerAndHair.w;
    const float rimPulse = 0.60f;
    const float rimUneven = 1.0f;

    float2 c = p - size * 0.5f;
    float inset = max(-dwContinuousRectSDF(c, size * 0.5f, corner), 0.0f);
    bool nearEdge = rim > 0.0f && inset < max(rimWidth * 2.2f * (1.0f + 1.9f * rimUneven), hairW * 0.5f + 0.75f);
    if (glow <= 0.0005f && !nearEdge) {
        return half4(0.0h);
    }

    DWField w = dwFieldAt(p, origin, radius, time, swell);
    float d = w.d;
    float held = dwHeldAt(p, origin, hold);
    float turn = atan2(w.raw.y, w.raw.x);
    float lobes = 0.5f + 0.5f * sin(2.0f * turn + time * 1.4f) * cos(turn - time * 0.7f + 1.2f);

    float bandA = 0.0f;
    if (glow > 0.0f && d < lead) {
        if (d >= 0.0f) {
            float k = 1.0f - d / lead;
            bandA = k * k * k * (k * (k * 6.0f - 15.0f) + 10.0f);
        } else {
            float back = clamp(-d / (tail * mix(0.6f, 1.3f, lobes)), 0.0f, 1.0f);
            bandA = pow(max(1.0f - back, 0.0f), 2.3f);
        }
        bandA *= glow * strength * mix(0.6f, 1.0f, exp(-inset / 140.0f)) * held;
    }

    float rimA = 0.0f;
    float hairA = 0.0f;
    float shimmer = 0.5f;
    if (nearEdge) {
        float2 edge = dwPerimeterAt(c, size * 0.5f, corner);
        float thickness = max(1.0f + (dwRimThickness(edge.x, edge.y, time, rimPulse) - 1.0f) * rimUneven, 0.04f);
        float hk = inset / (rimWidth * thickness);
        float hug = exp(-hk * hk);
        float reached = 1.0f - smoothstep(-lead * 0.7f, lead * 0.5f, d);
        float kept = smoothstep(-rimSoftness, rimSoftness, d + (radius - clearRadius));
        shimmer = 0.5f + 0.5f * sin(time * 3.4f - (edge.x / max(edge.y, 1.0f)) * 4.0f * DW_PI);
        rimA = hug * reached * kept * rim * mix(1.0f, 0.7f + 0.3f * shimmer, rimPulse);

        if (hairW > 0.0f) {
            float line = 1.0f - smoothstep(hairW * 0.5f, hairW * 0.5f + 0.75f, inset);
            float hairKept = smoothstep(-rimSoftness, rimSoftness, d + (radius - hairClearRadius));
            hairA = line * reached * hairKept * rim * hairO
                * mix(0.5f, 1.0f, smoothstep(0.1f, 1.5f, thickness))
                * mix(1.0f, 0.55f + 0.45f * shimmer, rimPulse);
        }
    }

    float a = 1.0f - (1.0f - bandA) * (1.0f - rimA);
    float total = 1.0f - (1.0f - a) * (1.0f - hairA);
    if (total <= 0.0005f) {
        return half4(0.0h);
    }

    float3 lp0 = dwSrgbToOklab(dwUnpremul(pal0));
    float3 lp1 = dwSrgbToOklab(dwUnpremul(pal1));
    float3 lp2 = dwSrgbToOklab(dwUnpremul(pal2));
    float3 lp3 = dwSrgbToOklab(dwUnpremul(pal3));
    float3 lAhead = dwSrgbToOklab(dwUnpremul(aheadColor));
    float3 lBehind = dwSrgbToOklab(dwUnpremul(behindColor));

    float flow = 0.62f + turn / (2.0f * DW_PI) + time * 0.13f + d * 0.0015f;
    float3 lab = dwPaletteAt(flow, lp0, lp1, lp2, lp3);
    float aheadK = (d - 30.0f) / 50.0f;
    float behindK = (d + 84.0f) / 72.0f;
    float coreK = (d + 8.0f) / 26.0f;
    lab = mix(lab, lAhead, 0.5f * exp(-aheadK * aheadK));
    lab = mix(lab, lBehind, 0.5f * exp(-behindK * behindK));
    lab.yz *= 1.22f;
    lab = mix(lab, float3(0.99f, 0.0f, 0.0f), 0.7f * (1.0f - isLight) * exp(-coreK * coreK));

    float aroundA = atan2(c.y / size.y, c.x / size.x);
    float3 rimLab = dwPaletteAt(aroundA / (2.0f * DW_PI) + time * (0.12f + 0.25f * rimPulse) + inset * 0.0012f, lp0, lp1, lp2, lp3);
    rimLab.yz *= 1.1f;
    lab = mix(lab, rimLab, rimA / (rimA + bandA + 1e-4f));

    float3 rgb = dwOklabToSRGB(lab);
    if (hairA > 0.0f) {
        float3 hairTarget = mix(float3(1.0f), float3(0.05f), isLight);
        float3 hair = mix(dwOklabToSRGB(rimLab), hairTarget, hairWhite * (0.5f + 0.5f * shimmer));
        rgb = (rgb * a * (1.0f - hairA) + hair * hairA) / total;
    }

    float noise = dwDither(p) * 2.0f / 255.0f;
    float over = clamp(total + noise, 0.0f, 1.0f);
    float3 finalRgb = clamp(rgb + noise, 0.0f, 1.0f);
    return half4(half3(finalRgb * over), half(over));
}
