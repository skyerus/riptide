#include <metal_stdlib>
using namespace metal;

// Layout is shared with MoonpoolUniforms. y increases towards the viewer's feet.
struct Uniforms {
    float4 weights, floor, geometry, animation, touch, color, viewport, shape, accent;
};

vertex float4 moonpoolVertex(uint id [[vertex_id]]) {
    const float2 vertices[] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
    return float4(vertices[id], 0, 1);
}

constexpr sampler repeatSampler(coord::normalized, address::repeat, filter::linear);
constexpr sampler skySampler(coord::normalized, address::clamp_to_edge, filter::linear);
constant float TAU = 6.28318530718;

float2x2 turn(float a) { return float2x2(float2(cos(a), sin(a)), float2(-sin(a), cos(a))); }
float gauss(float d) { return exp(-d * d); }

// A cross section of the emissive volume, also used by SwiftUI's tiny avatars.
// shape = (pattern, resting tilt, variation, phase). Branches are uniform per draw.
float3 filaments(float3 p, float4 shape, float flow, float3 tint, float3 accent, bool fine = false) {
    float a = shape.z;
    float t = flow + p.z * (.36 + .51 * a);
    float u = p.x * (3.8 + 2.6 * a);
    float primary, secondary;
    switch (int(shape.x)) {
        case 0: { // Curtain of rippling silk
            float wave = .22 * sin(u - t) + .08 * cos(1.63 * u + t);
            primary = p.y - wave;
            secondary = primary - .09 - .10 * sin(u * 1.4 + t);
            break;
        }
        case 1: { // Two curved arms winding towards the centre
            float r = length(p.xy);
            float2 arm = turn((4.4 + 2.8 * a) * r - t) * p.xy;
            primary = arm.y + .045 * sin(t * 2. + r * 6.);
            secondary = arm.y - .11 - .08 * sin(r * 9. - t);
            float side = smoothstep(-.25, .25, arm.x);
            float3 base = tint;
            tint = mix(base, accent, side);
            accent = mix(accent, base, side);
            break;
        }
        case 2: { // Two strands passing in front of one another
            float wave = (.18 + .12 * a) * sin(u - t);
            primary = p.y - wave;
            secondary = p.y + wave - .055 * cos(t + p.z);
            break;
        }
        case 3: { // Nested, independently precessing rings
            float2 inner = turn(.56 * sin(t) + .75) * p.xy;
            float2 outer = turn(-.38 * cos(t * .78)) * p.xy;
            primary = length(outer * float2(.88, 1.3 + .36 * a)) - .49 - .042 * sin(t);
            secondary = length(inner * float2(1., 1.63)) - .36 + .052 * cos(t);
            break;
        }
        default: { // Breathing petals
            float angle = atan2(p.y, p.x + 1e-6);
            float petals = 3. + floor(a * 4.);
            float r = length(p.xy);
            float wave = petals * angle - t * 1.62;
            primary = r - .36 - (.11 + .04 * sin(t)) * cos(wave);
            secondary = r - .31 - .12 * cos(wave + 1.35 + .52 * cos(t));
            break;
        }
    }
    if (fine) {
        // Filaments come into focus at the midpoint of the refracted ray.
        float fringe = .5 + .5 * cos(169. * primary + 2. * sin(5. * p.x + t) + shape.w);
        float3 one = mix(tint, float3(1.), .58) * gauss(primary * 57.);
        float3 two = mix(accent, float3(1.), .46) * gauss(secondary * 65.);
        return .65 * one + .58 * two + tint * .23 * fringe * gauss(primary * 11.);
    }
    // A narrow highlight on each strand sits inside a wider coloured glow.
    float3 first = mix(tint, float3(1.), .33) * gauss(primary * 27.) + tint * .61 * gauss(primary * 9.);
    float3 second = mix(accent, float3(1.), .24) * gauss(secondary * 31.) + accent * .68 * gauss(secondary * 11.);
    return first + second;
}

// Both renderers use the orb's local coordinates. Keep the centre clear and
// feather the portrait into the moving light before reaching the glass rim.
float3 portraitGlass(float3 orb, float3 photo, float2 q, float3 tint, float activity) {
    float r = length(q);
    float edge = smoothstep(.48, .97, r);
    float clarity = (1. - edge) * mix(.98, .47, activity);
    float3 glass = mix(orb, photo, clarity);
    float glint = gauss(length((q - float2(-.47, .67)) * float2(5., 8.)));
    glass += mix(tint, float3(1.), .78) * (.42 * glint + .31 * gauss((r - .98) * 57.));
    return saturate(glass + .18 * activity * orb * (1. - glass));
}

[[ stitchable ]] half4 moonpoolPearl(float2 position, half4 source, float diameter,
                                    float4 tint, float4 accent, float4 shape, float flow,
                                    float hasPortrait, float activity) {
    float2 q = (2. * position / max(1., diameter) - 1.) * float2(1., -1.);
    float r = length(q);
    float z = sqrt(saturate(1. - r * r));
    float3 pigment = mix(tint.rgb, accent.rgb, .34 - .32 * q.y);
    float3 body = pigment * (.36 + .43 * z - .20 * q.y) + .055;
    float2 p = turn(shape.y + .14 * sin(flow * .52)) * q * .72;
    body += .58 * filaments(float3(p, 0.), shape, flow, tint.rgb, accent.rgb) * smoothstep(0., .58, z);
    body += .36 * gauss(r * 2.4) + .35 * gauss((r - .94) * 25.);
    body += .58 * gauss(length(q - float2(-.38, .61)) * 4.7);
    if (hasPortrait > 0.) {
        body = portraitGlass(saturate(body), float3(source.rgb), q, tint.rgb, activity);
    }
    return half4(half3(saturate(body)), 1.h) * source.a;
}

struct Scene {
    texture2d<float> sky, sunrise, noon, sunset, field, portrait;
    bool hasPortrait;
    float4 weights, hit;
    float3 floorColor, tint;
    float2 drag, origin;
    float solarHeight, horizon, radius, time, flow, thought, voice;
    float litDay, heat, nightWeight, width;
    float4 shape;
    float3 accent;

    float3 clouds(float2 uv) {
        float3 total = float3(0.);
        if (weights.r > 0.001) total += sky.sample(skySampler, uv).rgb * weights.r;
        if (weights.g > 0.001) total += sunrise.sample(skySampler, uv).rgb * weights.g;
        if (weights.b > 0.001) total += noon.sample(skySampler, uv).rgb * weights.b;
        if (weights.a > 0.001) total += sunset.sample(skySampler, uv).rgb * weights.a;
        return total;
    }
    float sq(float x) { return x * x; }
    float noise(float2 uv) { return field.sample(repeatSampler, (uv + .5) / 256.).r; }
    float sparkle(float2 uv, float rad) {
        float2 a = floor(uv);
        float3 v = field.sample(repeatSampler, (a + .5) / 256.).rgb;
        float d = length(fract(uv) - (.78 * v.xy + .11));
        return max(0., 1. - d / rad) * smoothstep(.85, 1., v.z) *
               (.58 + .42 * sin(v.y * 67. + time * (1.2 + v.x * 1.8)));
    }
    float3 sea(float2 px) {
        float y = max(.001, px.y - horizon), x = px.x - origin.x;
        float depth = y / 148., zoom = .5 + 1.6 * sqrt(depth), a = 3.3 * log(y + 3.);
        float2 coord = float2(x / (11. * zoom), a * 12.);
        float w = noise(coord + float2(time * .2, -time * .64));
        float v = noise(coord * float2(2.3, 2.55) + float2(-time * .5, time * .83));
        float u = noise(coord * float2(4.8, 3.85) + float2(time * .64, -time * .31));
        float slope = w * .52 + v * .32 + u * .16 - .5;
        float originDist = length(float2(px.x - hit.x, 4.5 * (y - clamp(hit.y - horizon, 6., 103.))));
        float rip =
            gauss((originDist - 125. * hit.z) / 27.) * cos(.38 * originDist - 38. * hit.z) * exp(-hit.z * 1.18);
        slope += .13 * rip;
        float echo = gauss((fmod(time, 2.7) * 53. - y) / 9.) * gauss(x / 68.);
        float span = radius * (.7 + depth * .6);
        float xn = (x + slope * (32. + depth * 229.) + 13. * (u - .5)) / (span + 5.);
        float fire = .15 * echo * (.3 + voice) + pow(smoothstep(.0, .33, slope + .035), 2.);
        float luma = gauss(xn * 1.62) * (.15 + 1.7 * fire) + gauss(xn * .7) * (.4 * fire + .02);
        float3 glass = clouds(float2(clamp(px.x / width + .075 * depth * slope, 0., 1.),
                                     .999 - clamp(depth * .65 + .48 * abs(slope), 0., .95)));
        float3 water = mix(floorColor, glass * float3(.43, .59, .7), exp(-depth * 4.8) * (.69 + .96 * slope));
        water += (tint * float3(.66, .92, .95) + float3(.14, .08, .02)) * (1.04 + .52 * voice) * luma *
                 exp(-depth * 3.25);
        water += tint * (max(0., rip) * .3 +
                         (.32 + .42 * voice) * gauss(x / (radius * 1.5)) * exp(-y * .044) * (.38 + slope));
        water += float3(.16, .22, .29) * gauss(y / .95) * gauss(x / 154.);
        float3 lakeDay = float3(.38, .70, .78) * weights.b + float3(.84, .63, .56) * weights.g +
                         float3(.39, .20, .37) * weights.a + float3(.04, .11, .15) * weights.r;
        float3 farLake = mix(lakeDay, glass, .22 + gauss(x / 119.) * .25);
        float3 lake = mix(farLake, floorColor, smoothstep(.0, 1.06, depth));
        float3 sunLight = float3(1., .79, .64) * heat + float3(.83, .98, 1.) * (1. - heat);
        lake += sunLight * (.9 * luma * exp(-depth * 2.6) + .32 * fire * exp(-depth * 1.65) + .18 * rip);
        lake += (.32 - .28 * litDay) * sunLight * gauss(xn * .83) * exp(-depth * 3.);
        lake += slope * (.21 + .19 * litDay) * exp(-depth * 1.65);
        float3 shimmer = mix(water, lake, 1. - nightWeight);
        return mix(mix(glass * (.96 - .18 * nightWeight), shimmer, smoothstep(0., 6., y)), floorColor,
                   smoothstep(.8, 1.65, depth));
    }
    float3 orb(float2 xy, float3 behind) {
        bool personal = shape.x >= 0.;
        float r = length(xy);
        float wave = .012 + .027 * voice + .009 * thought;
        float warp = 1. + wave * (sin(xy.x * 3.2 + flow) * cos(xy.y * 4.4 + flow * .74) +
                                  .53 * sin(5. * xy.y - 2. * xy.x - flow));
        float2 q = xy / warp;
        float d = length(q);
        float3 col = behind;
        float halo = gauss(max(0., d - .71) * 1.63);
        float3 lightCast = mix(tint, float3(1., .68, .29), heat * .7);
        col += lightCast * (.17 * halo + .049 * gauss(r * .61) + .12 * gauss((d - 1.) * 10.)) * (1. + .3 * voice) *
               (1. - litDay * .48);
        col = mix(col, float3(1., .974, .9), halo * litDay * .33);
        if (d > 1.035)
            return col;
        // Orthographic rays intersect the surface, then refract through a moving volume.
        float3 n = normalize(float3(q, sqrt(max(.0002, 1. - dot(q, q)))));
        float3 view = float3(0., 0., -1.);
        float3 ray = refract(view, n, .784);
        float chord = -2. * dot(n, ray);
        float3 back = n + chord * ray;
        float3 internal = normalize(reflect(ray, back));
        float3 skyCol = clouds(float2(.5 + back.x * .44, .69 - .27 * back.y + .05 * sin(flow + back.x * 3.)));
        float3 body = mix(float3(.015, .095, .17), skyCol, .48 + .24 * n.y);
        body += float3(.05, .104, .16) * (.6 - .6 * n.y);
        float3 upper = float3(.04, .25, .45) * weights.b + float3(.55, .20, .19) * weights.g +
                       float3(.26, .042, .12) * weights.a + float3(.026, .073, .12) * weights.r;
        float3 lower = float3(.12, .46, .58) * weights.b + float3(.53, .24, .22) * weights.g +
                       float3(.45, .08, .05) * weights.a + float3(.01, .09, .17) * weights.r;
        float3 shell = mix(lower, upper, .5 + .5 * n.y);
        float3 albedo = mix(shell * .81, skyCol, .3 + .18 * n.y);
        float3 daylightTint = float3(.5, .84, 1.);
        albedo += weights.b * (tint - daylightTint) * .68;
        albedo += float3(.12, .14, .22) * gauss((n.y - .6) * 2.) * .46;
        albedo *= 1. - .37 * gauss((d - .91) * 12.);
        body = mix(body, albedo, 1. - nightWeight);
        if (personal) {
            float3 glass = mix(tint, accent, .46 - .43 * n.y);
            body = mix(body, glass * (.18 + .34 * n.z - .14 * n.y) + .014, .82);
        }
        float caustic = pow(max(0., dot(internal, normalize(float3(.22, .53, 1.)))), 7.);
        body += tint * caustic * (.46 - .23 * litDay);
        float roll = .16 * sin(.54 * flow) + .27 * drag.x;
        float2x2 tilt = turn(.25 + roll), yaw = turn(.41 * flow + drag.x),
                 pitch = turn(.22 * sin(.63 * flow) + drag.y);
        if (personal) {
            tilt = turn(shape.y + .14 * sin(flow * .52) + .27 * drag.x);
            yaw = turn(.13 * sin(.57 * flow) + drag.x);
            pitch = turn(.13 * cos(.38 * flow) + drag.y);
        }
        float3 p = n;
        p.xy = tilt * p.xy;
        p.yz = pitch * p.yz;
        p.xz = yaw * p.xz;
        float3 dp = ray;
        dp.xy = tilt * dp.xy;
        dp.yz = pitch * dp.yz;
        dp.xz = yaw * dp.xz;
        float3 light = float3(0.);
        float3 dusk = mix(float3(.51, .57, .92), float3(1., .6, .84), .35 + .34 * thought);
        dusk = mix(dusk, float3(.99, .62, .45), heat * .94);
        float core = 0., veil = 0.;
        for (int k = 0; k < 15; k++) {
            float f = (float(k) + .35) / 15.;
            float3 a = p + (dp * chord) * f;
            float lens = max(0., 1. - dot(a, a));
            float rho = length(a - float3(.05 * sin(flow), .045 * cos(flow), .0));
            core += exp(-rho * rho * (11. + 9. * thought)) * lens;
            if (personal) {
                float3 threads = filaments(a, shape, flow, tint, accent);
                light += threads * (.023 + .046 * lens);
                continue;
            }
            float u = 2.8 * a.x + 2.6 * a.z - flow * .74;
            float b = 3.5 * a.z - 2.9 * a.x + flow * .61;
            float h = a.y + (.175 + .07 * voice) * sin(u) + .115 * sin(b) + .075 * sin(b * .68 + u * 1.2) +
                      .062 * cos(flow);
            float fine = h + .027 * sin(6. * a.x + 1.4 * flow + sin(7. * a.z)) + .042 * sin(u * 2.34);
            float w = .043 + .048 * f;
            float ribbon = gauss(h / w) * .8 + .5 * gauss(fine / .026) + .23 * gauss(h / .22);
            float band = sq(.5 + .5 * cos(225. * fine + 3. * cos(4. * a.x))) * gauss(fine / .1);
            float3 milky = mix(dusk, tint, smoothstep(-.38, .31, a.z));
            light += milky * (ribbon + .88 * band) * (.066 + .047 * lens);
            veil += lens * gauss((h - .15) / .4);
        }
        if (personal) {
            float3 focus = p + dp * (.5 * chord);
            light += filaments(focus, shape, flow, tint, accent, true) * smoothstep(0., .5, n.z);
        }
        body += light * (.84 - .15 * litDay + .25 * voice) + tint * veil * .018;
        body += mix(tint, float3(.94, 1., 1.), .57) * core *
                ((personal ? .096 : .235) + .10 * voice + .02 * thought);
        float3 reflectDir = reflect(view, n);
        float fres = pow(1. - n.z, 2.15);
        // Softboxes, moving caustic arcs and a narrow prismatic edge.
        body += float3(.49, .64, .82) * pow(max(0., dot(reflectDir, normalize(float3(-.68, .92, -.5)))), 3.3) * .58;
        float3 rim = mix(float3(.5, .51, .95), tint, .5 + .48 * sin(5.4 * xy.x + xy.y * 3. + flow * .48));
        rim = mix(rim, float3(1., .74, .45), .81 * heat);
        float angle = .43 * solarHeight * (1. - nightWeight);
        float3 lit = normalize(float3(turn(angle) * float2(-.58, .79), .24));
        float3 alt = normalize(float3(turn(angle) * float2(.67, -.67), .24));
        float spec = max(0., dot(n, lit)), bounced = max(0., dot(n, alt));
        float ring = gauss((d - .926 + .039 * sin(2.8 * q.x + flow * .45)) / .015);
        float highlight = pow(spec, 11.) * .97 + pow(bounced, 13.) * .86;
        body += rim * (.56 * fres + .1 * gauss((d - .85) * 7.) + .15 * gauss((d - .962) * 38.));
        body +=
            float3(.88, 1., 1.) * (ring * (.05 + .35 * highlight) + .48 * pow(spec, 36.) + .58 * pow(bounced, 35.));
        body += mix(rim, float3(1.), .72) * (.50 + highlight) * gauss((d - .994) / .011);
        body += tint * gauss((d - .79 + .24 * q.x - .06 * sin(flow)) / .016) * max(0., q.y) * .58;
        body += float3(.87, .97, 1.) * sparkle(q * 32. + float2(.3 * flow, 0.), .18) * .53;
        body += float3(1., .93, .96) * gauss(length(q - turn(angle) * float2(-.57, .75)) / .09);
        float3 tonal = mix(float3(.08, .32, .5), float3(.47, .14, .18), heat);
        body = mix(body, tonal, litDay * .35 * gauss((d - .94) * 25.));
        float3 shoulder = max(float3(0.), body - .67);
        body = min(float3(.67), body) + .36 * (1. - exp(-shoulder * 3.1));
        if (hasPortrait) {
            float3 photo = portrait.sample(skySampler, .5 + q * float2(.5, -.5)).rgb;
            body = portraitGlass(body, photo, q, tint, max(thought, voice * .72));
        }
        return mix(col, body, 1. - smoothstep(.99, 1.012, d));
    }
    float4 shade(float2 px) {

        float2 centered = float2(px.x - origin.x, origin.y - px.y);
        float2 obj = centered / radius;
        float3 col;
        if (px.y > horizon)
            col = sea(px);
        else {
            float2 skyUV = float2(px.x / width, 1. - (horizon - px.y) / 446.);
            float3 s = clouds(skyUV);
            float haze = smoothstep(.32, 1., skyUV.y);
            float mist = noise(float2(px.x * .005 + time * .026, px.y * .012)) - .42;
            s += float3(.024, .042, .05) * mist * haze;
            s += float3(.7, .95, 1.) * sparkle(px / 22. + float2(0., .033 * time), .068) * .74 * nightWeight;
            col = origin.y < 0. ? s : orb(obj, s);
            float r = length(obj);
            float a = atan2(obj.y, obj.x);
            float e = fract((a - .61 * flow + 3. * r) / TAU) * TAU;
            float wave = .76 * gauss((r - 1.14 - .064 * sin(3. * a + flow)) * 93.) * exp(-e * 1.67);
            col += tint * thought * wave;
            col = mix(col, float3(.13, .37, .57), wave * thought * litDay * .54);
            float ping = gauss((length(px - hit.xy) - hit.z * 128.) / 2.4) * exp(-hit.z * 2.);
            col += tint * ping * .4;
        }
        col += .013 * (noise(px * 1.7) - .5);
        return float4(col, 1.);
    }
};

fragment float4 moonpoolFragment(float4 pixel [[position]], constant Uniforms &u [[buffer(0)]],
                                 texture2d<float> sky [[texture(0)]], texture2d<float> sunrise [[texture(1)]],
                                 texture2d<float> noon [[texture(2)]], texture2d<float> sunset [[texture(3)]],
                                 texture2d<float> field [[texture(4)]], texture2d<float> portrait [[texture(5)]]) {
    Scene scene = {sky,
                   sunrise,
                   noon,
                   sunset,
                   field,
                   portrait,
                   u.accent.w > 0.,
                   u.weights,
                   u.touch,
                   u.floor.xyz,
                   u.color.xyz,
                   u.viewport.zw,
                   u.geometry.zw,
                   u.color.w,
                   u.geometry.x,
                   u.geometry.y,
                   u.animation.x,
                   u.animation.y,
                   u.animation.z,
                   u.animation.w,
                   u.weights.g + u.weights.b,
                   u.weights.g + u.weights.a,
                   u.weights.r, u.floor.w, u.shape, u.accent.rgb};
    return scene.shade(pixel.xy * u.viewport.xy);
}
