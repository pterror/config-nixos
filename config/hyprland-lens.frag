#version 300 es
// Screen shader for hyprland-lens.lua, which sets the uniforms, with the values
// worth tuning. Hyprland runs it once per monitor, each seeing only its
// own picture. Lengths are in pixels.
precision highp float;

uniform sampler2D tex;
// Seconds since hyprland-lens.lua last set uniforms.
uniform float uniforms_age;
// In fractions of this monitor, so outside 0 to 1 on the others.
uniform vec2 pointer_position;

in vec2 v_texcoord;
layout(location = 0) out vec4 fragColor;

// The springs of `motion` in hyprland-lens.lua. x: from, y: velocity, z: target,
// w: rate.
uniform vec4 depth_spring;
uniform vec4 ring_spring;
uniform vec4 horizon_spring;
uniform vec4 glow_spring;
uniform vec4 face_spring;
uniform vec4 size_spring;
// Seconds something had been on screen when the uniforms were set.
uniform float shown_before;
// From `tuning` there.
uniform float shimmer_speed;
uniform float well_radius;
uniform float well_shimmer;
uniform float hole_reach;
uniform float hole_shimmer;

// Radius of the hole's soft center, in ring radii. A point mass bends light
// without limit there, which shows as noise until the disc covers it.
const float CORE = 0.16;

const vec3 WARM = vec3(1.0, 0.74, 0.44);
const vec3 COOL = vec3(0.60, 0.78, 1.0);

float reached(vec4 spring) {
    float offset = spring.x - spring.z;
    return spring.z + (offset + (spring.y + spring.w * offset) * uniforms_age) * exp(-spring.w * uniforms_age);
}

// Past the monitor's edge the picture continues as its own reflection, dimmed
// with depth, since the neighboring monitor's can't be sampled. Only the hole
// reaches there.
vec3 picture(vec2 at, vec2 size, float ring) {
    vec2 uv = at / size;
    vec2 beyond = max(max(-at, at - size), 0.0);
    vec3 color = texture(tex, 1.0 - abs(1.0 - mod(uv, 2.0))).rgb;
    return color * mix(0.45, 1.0, exp(-length(beyond) / max(ring, 1.0)));
}

struct Ellipse {
    vec2 center;
    vec2 radii;
    // Of the first radius from the x axis, in radians.
    float tilt;
};

// One feature of the face, enlarged and moved. Lengths are in radii of the face,
// from its center.
struct Feature {
    // Where it is on 😳.
    vec2 from;
    vec2 size;
    // Where that point is on 🫪, the outline there, and how far around it the
    // face gives way.
    vec2 to;
    Ellipse outline;
    Ellipse reach;
    // How much of what is around it on 😳 disappears behind it: 0 none, 1 all
    // within reach.
    float hidden;
    // How closely the middle keeps the outline's proportions, though `to` isn't
    // the outline's center, and how late that gives way to meeting the outline.
    float core;
    float bend;
    // How soon the surroundings are back in place; 1 is evenly.
    float recovery;
};

// Fitted to Noto Color Emoji 2.051: these make its 😳 come closest to its 🫪.
// The right eye mirrors the left one.
const Feature EYE = Feature(
    vec2(-0.43, -0.06), vec2(0.30), vec2(-0.73, -0.25),
    Ellipse(vec2(-0.62, -0.21), vec2(0.37, 0.47), 0.36),
    Ellipse(vec2(-0.60, -0.17), vec2(0.60, 0.80), 0.11),
    0.68, 0.97, 2.5, 2.9);
const Feature MOUTH = Feature(
    vec2(0.0, 0.573), vec2(0.25, 0.09), vec2(0.0, 0.67),
    Ellipse(vec2(0.0, 0.67), vec2(0.40, 0.11), 0.0),
    Ellipse(vec2(0.0, 0.55), vec2(0.55, 0.31), 0.0),
    0.0, 1.0, 1.0, 2.2);
// Beyond all of the features' reach.
const float FACE_REACH = 1.25;

vec2 in_radii(vec2 v, Ellipse e) {
    float c = cos(e.tilt), s = sin(e.tilt);
    return vec2(c * v.x + s * v.y, c * v.y - s * v.x) / e.radii;
}

// Distance from `p`, inside the ellipse, to its edge along the unit vector `u`.
float edge_along(vec2 p, vec2 u, Ellipse e) {
    vec2 q = in_radii(p - e.center, e), v = in_radii(u, e);
    float a = dot(v, v), b = dot(q, v);
    return (sqrt(max(b * b - a * (dot(q, q) - 1.0), 0.0)) - b) / a;
}

// The feature `strength` of the way from 😳, where it changes nothing, to 🫪.
Feature partly(Feature f, float strength) {
    f.to = mix(f.from, f.to, strength);
    f.outline.center = mix(f.from, f.outline.center, strength);
    f.outline.radii = mix(f.size, f.outline.radii, strength);
    f.hidden *= strength;
    f.core = mix(1.0, f.core, strength);
    f.bend = mix(1.0, f.bend, strength);
    return f;
}

// What the face shows at `p` once the feature has changed. Every ray from
// `feature.to` keeps the order of its points, so nothing is shown twice.
vec2 changed(vec2 p, Feature feature) {
    vec2 d = p - feature.to;
    float r = length(d);
    vec2 u = r > 1e-5 ? d / r : vec2(1.0, 0.0);
    float reach = edge_along(feature.to, u, feature.reach);
    if (r >= reach) {
        return p;
    }
    float outline = edge_along(feature.to, u, feature.outline);
    float size = 1.0 / length(u / feature.size);
    if (r < outline) {
        float core = feature.core * size * length(in_radii(u, feature.outline));
        return feature.from + u * (core * r + (size - core * outline) * pow(r / outline, feature.bend));
    }
    vec2 near = feature.from + u * size;
    vec2 far = feature.to + u * reach;
    float t = (r - outline) / (reach - outline);
    // The slope that meets the unchanged picture without a crease.
    float slope = min((reach - outline) / (distance(near, far) * (1.0 - feature.hidden)), 1.0);
    float along = mix(1.0 - pow(1.0 - t, feature.recovery), t, slope);
    return mix(near, far, mix(feature.hidden, 1.0, along));
}

vec2 face(vec2 p, float strength) {
    p = changed(p, partly(MOUTH, strength));
    float side = p.x > 0.0 ? -1.0 : 1.0;
    p = changed(vec2(p.x * side, p.y), partly(EYE, strength));
    return vec2(p.x * side, p.y);
}

// Limits a pull on what shows at `at` so that the monitor's edges hold still, as
// if the picture were pinned to them: nothing from beyond is needed, and it
// meets the neighboring monitor's. The 2.0 is the most it stretches at an edge.
// The higher `grip`, the closer to the edge the limit starts to matter.
vec2 pinned(vec2 pull, vec2 at, vec2 size, float grip) {
    vec2 edge = max(min(at, size - at), 0.0);
    vec2 limit = pow(pow(edge, vec2(grip)) + pow(2.0 * abs(pull), vec2(grip)), vec2(1.0 / grip));
    return pull * edge / max(limit, 1e-4);
}

// How far from a point, `d` from the cursor, the well takes what it shows
// there. One-to-one: along the radius, (1 - x^2)^3 keeps the slope of the whole
// mapping positive for any depth between -1 and 1.5.
vec2 well(vec2 d, vec2 center, vec2 size, float depth) {
    float x2 = dot(d, d) / (well_radius * well_radius);
    if (x2 >= 1.0) {
        return vec2(0.0);
    }
    return pinned(d * depth * (1.0 - x2) * (1.0 - x2) * (1.0 - x2), center + d, size, 1.0);
}

// The same for the hole: the point-mass lens equation, softened in the core and
// faded out toward hole_reach.
vec2 hole(vec2 d, float ring) {
    if (ring <= 0.0) {
        return vec2(0.0);
    }
    float r2 = dot(d, d);
    float fade = 1.0 - smoothstep(1.5, hole_reach, sqrt(r2) / ring);
    float mass = ring * ring * (1.0 + CORE * CORE);
    return -d * fade * mass / (r2 + CORE * CORE * ring * ring);
}

// Where what shows at `d` from the cursor comes from, relative to the cursor.
vec2 source(vec2 d, vec2 center, vec2 size, float depth, float ring, float strength, float radius) {
    vec2 from = d + well(d, center, size, depth);
    if (strength > 0.0 && length(from) < radius * FACE_REACH) {
        from += pinned(face(from / radius, strength) * radius - from, center + from, size, 4.0);
    }
    return from + hole(d, ring);
}

void main() {
    vec2 size = vec2(textureSize(tex, 0));
    vec2 center = pointer_position * size;
    vec2 d = v_texcoord * size - center;
    float r = length(d);

    // A change of target in full swing can carry these slightly past zero.
    float still_ring = max(reached(ring_spring), 0.0);
    float strength = clamp(reached(face_spring), 0.0, 1.0);
    float radius = max(reached(size_spring), 1.0);
    float face_reach = strength > 0.0 ? radius * FACE_REACH : 0.0;
    // The hole's wavering, below, stays well within 1.1.
    if (r > max(max(well_radius, face_reach), still_ring * hole_reach * 1.1)) {
        fragColor = texture(tex, v_texcoord);
        return;
    }

    float t = (shown_before + uniforms_age) * shimmer_speed;
    float swell = 0.55 * sin(t * 1.9) + 0.25 * sin(t * 3.1 + 1.0);
    float depth = reached(depth_spring) * (1.0 + well_shimmer * swell);
    float angle = r > 0.0 ? atan(d.y, d.x) : 0.0;
    float ripple = 0.30 * sin(angle * 3.0 + t * 1.3) * smoothstep(0.0, 0.5, r / max(still_ring, 1.0));
    float ring = still_ring * (1.0 + hole_shimmer * (swell + ripple));

    // The picture is squeezed most inside the ring, and the face's eyes have hard
    // edges, so sample it more there. Where nothing moves, spreading the samples
    // would only blur it.
    int samples = r < max(ring * 1.2, face_reach) ? 4 : 2;
    float spread = smoothstep(0.0, 2.0, distance(source(d, center, size, depth, ring, strength, radius), d));
    vec3 color = vec3(0.0);
    for (int y = 0; y < samples; y++) {
        for (int x = 0; x < samples; x++) {
            vec2 e = d + spread * ((vec2(x, y) + 0.5) / float(samples) - 0.5);
            color += picture(center + source(e, center, size, depth, ring, strength, radius), size, ring);
        }
    }
    color /= float(samples * samples);

    // Light piling up at the ring, brighter on the side turning toward us. It
    // comes up with the ring's size, too small at first to be seen as one.
    float side = 0.5 + 0.5 * cos(angle - t * 0.7);
    float q = (r - ring) / max(ring, 1.0);
    float halo = exp(-q * q / 0.012);
    float line = exp(-q * q / 0.0009);
    float glow = max(reached(glow_spring), 0.0) * smoothstep(0.0, 40.0, ring);
    vec3 tint = mix(COOL, WARM, side);
    color += glow * (color * halo * 0.9 + tint * (0.10 * halo + 0.30 * line * (0.4 + 0.6 * side)));

    // The horizon, and the thin ring of light grazing it.
    float horizon = max(reached(horizon_spring), 0.0) * ring;
    float present = smoothstep(0.5, 4.0, horizon);
    color *= mix(1.0, smoothstep(0.85, 1.5, r / max(horizon, 1.0)), 0.65 * present);
    float graze = (r - horizon * 1.05) / max(horizon * 0.045, 1.0);
    color += present * glow * mix(WARM, vec3(1.0), 0.5) * exp(-graze * graze) * (0.25 + 0.75 * side);
    color *= mix(1.0, smoothstep(horizon - 1.0, horizon + 1.0, r), present);

    fragColor = vec4(color, 1.0);
}
