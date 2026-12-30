#import bevy_pbr::{
    forward_io::Vertex,
    mesh_functions,
    mesh_view_bindings::{globals, view},
    view_transformations::position_world_to_clip,
}

struct WaterUniforms {
    // xyz = unit vector towards sun, w = shader mode:
    //   0 = main river surface
    //   1 = boulder foam collar & V-wake
    //   2 = boost gate chevron banner
    //   3 = spinning whirlpool vortex
    //   4 = river element flow/eddy/mist/geyser/waterfall overlay (subtype in wdata.g)
    sun_dir_mode: vec4<f32>,
    // rgb = linear atmospheric fog color, a = exponential-squared fog density
    fog_color_density: vec4<f32>,
    // x = specular strength, y = foam brightness, z = wave amplitude scale, w = foam saturation/tint
    params: vec4<f32>,
    // Biome water & sky reflection palette (linear RGB)
    shallow_col: vec4<f32>,
    mid_col: vec4<f32>,
    deep_col: vec4<f32>,
    sky_horizon_col: vec4<f32>,
    sky_zenith_col: vec4<f32>,
};

@group(2) @binding(0)
var<uniform> water: WaterUniforms;
@group(2) @binding(1)
var water_normal_tex: texture_2d<f32>;
@group(2) @binding(2)
var water_normal_sampler: sampler;
@group(2) @binding(3)
var water_foam_tex: texture_2d<f32>;
@group(2) @binding(4)
var water_foam_sampler: sampler;

struct WaterVertexOutput {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) world_position: vec3<f32>,
    @location(1) uv: vec2<f32>,
    // Mode 0: r = bank_factor, g = encoded dist_from_shore, b = rapid/waterfall intensity, a = wave_crest
    // Mode 1/2/3/4: r = phase, g = subtype/spin_sign, b = intensity/waterfall_flag, a = unused
    @location(2) wdata: vec4<f32>,
};

fn rot2(p: vec2<f32>) -> vec2<f32> {
    return vec2<f32>(0.80 * p.x - 0.60 * p.y, 0.60 * p.x + 0.80 * p.y);
}

fn rot2_t(v: vec2<f32>) -> vec2<f32> {
    return vec2<f32>(0.80 * v.x + 0.60 * v.y, -0.60 * v.x + 0.80 * v.y);
}

// Pure C-infinity analytical multi-directional flowing wave slope (ZERO hash / ZERO lattice cells!)
fn analytical_wave_slope(rv: vec2<f32>, v_flow: f32, rapid: f32, t: f32) -> vec2<f32> {
    let x = rv.x;
    let s = rv.y;
    let spd = v_flow * 0.55;

    let p1 = s * 0.42 + x * 0.18 - t * (3.2 + spd * 0.42);
    let p2 = s * 0.68 - x * 0.34 - t * (4.4 + spd * 0.52);
    let p3 = s * 1.15 + x * 0.62 - t * (6.1 + spd * 0.65);
    let p4 = s * 1.62 - x * 0.94 - t * (7.8 + spd * 0.72);
    let p5 = s * 2.35 + x * 1.48 - t * (9.5 + spd * 0.85);
    let p6 = s * 3.10 - x * 2.10 - t * (11.2 + spd * 0.95);

    let a1 = 0.085;
    let a2 = 0.068;
    let a3 = 0.052 * (0.75 + rapid * 0.75);
    let a4 = 0.042 * (0.70 + rapid * 0.85);
    let a5 = 0.028 * (0.65 + rapid * 0.95);
    let a6 = 0.020 * (0.60 + rapid * 1.00);

    let c1 = cos(p1) * a1;
    let c2 = cos(p2) * a2;
    let c3 = cos(p3) * a3;
    let c4 = cos(p4) * a4;
    let c5 = cos(p5) * a5;
    let c6 = cos(p6) * a6;

    let d_lat = c1 * 0.18 - c2 * 0.34 + c3 * 0.62 - c4 * 0.94 + c5 * 1.48 - c6 * 2.10;
    let d_arc = c1 * 0.42 + c2 * 0.68 + c3 * 1.15 + c4 * 1.62 + c5 * 2.35 + c6 * 3.10;
    return vec2<f32>(d_lat, d_arc);
}

// Hardware-filtered seamless periodic FFT normal map sampled with dual-phase flow advection
fn sample_water_normal_phase(rv: vec2<f32>, v_flow: f32, phase: f32, seed_off: vec2<f32>) -> vec2<f32> {
    let adv_s = rv.y - phase * v_flow * 3.2;
    let p = vec2<f32>(rv.x, adv_s) + seed_off;

    let uv_a = vec2<f32>(p.x * 0.062, p.y * 0.036);
    let na = textureSample(water_normal_tex, water_normal_sampler, uv_a).xy * 2.0 - vec2<f32>(1.0);

    let uv_b = rot2(p) * 0.108 + vec2<f32>(0.37, 0.71);
    let nb_raw = textureSample(water_normal_tex, water_normal_sampler, uv_b).xy * 2.0 - vec2<f32>(1.0);
    let nb = rot2_t(nb_raw);

    return na * 0.62 + nb * 0.56;
}

// Hardware-filtered seamless periodic FFT foam/streaks/caustics sampled with dual-phase flow advection
fn sample_water_foam_phase(rv: vec2<f32>, v_flow: f32, phase: f32, seed_off: vec2<f32>) -> vec4<f32> {
    let adv_s = rv.y - phase * v_flow * 3.4;
    let p = vec2<f32>(rv.x, adv_s) + seed_off;

    let uv_main = vec2<f32>(p.x * 0.052, p.y * 0.032);
    let uv_fine = rot2(p) * 0.115 + vec2<f32>(0.29, 0.63);
    let f_main = textureSample(water_foam_tex, water_foam_sampler, uv_main);
    let f_fine = textureSample(water_foam_tex, water_foam_sampler, uv_fine);

    return vec4<f32>(
        f_main.r * 0.65 + f_fine.r * 0.35,
        f_main.g * 0.45 + f_fine.g * 0.55,
        f_main.b * 0.60 + f_fine.b * 0.40,
        f_main.a * 0.72 + f_fine.a * 0.28,
    );
}

fn apply_alpine_fog(color: vec3<f32>, world_pos: vec3<f32>) -> vec3<f32> {
    let dist = length(view.world_position - world_pos);
    let fd = dist * water.fog_color_density.w;
    let fog_factor = clamp(1.0 - exp(-(fd * fd)), 0.0, 0.96);
    return mix(color, water.fog_color_density.xyz, fog_factor);
}

// ---------------------------------------------------------------------------
// Vertex Shader
// ---------------------------------------------------------------------------

@vertex
fn vertex(vertex: Vertex) -> WaterVertexOutput {
    var vout: WaterVertexOutput;
    let world_from_local = mesh_functions::get_world_from_local(vertex.instance_index);
    var local_pos = vertex.position;
    let mode = water.sun_dir_mode.w;
    let t = globals.time;

#ifdef VERTEX_UVS_A
    vout.uv = vertex.uv;
#else
    vout.uv = vec2<f32>(0.0, 0.0);
#endif

#ifdef VERTEX_COLORS
    var wdata = vertex.color;
#else
    var wdata = vec4<f32>(0.0, 0.5, 0.3, 0.5);
#endif

    // Mode 1: Sculpted 3D hydraulic pillow surge on boulder foam collars
    if (mode >= 0.5 && mode < 1.5) {
        let px = vout.uv.x * 2.0 - 1.0;
        let py = vout.uv.y;
        let pillow_d = length(vec2<f32>(px * 1.45, (py - 0.24) * 2.8));
        let pillow_lift = (1.0 - smoothstep(0.18, 0.72, pillow_d)) * 0.16;
        let surge = sin(t * 7.5 + wdata.r * 6.28318 + py * 5.0) * 0.04;
        local_pos.y += pillow_lift + surge;
    }

    // Mode 3: True 3D sunken funnel depression for Whirlpool vortices
    if (mode >= 2.5 && mode < 3.5) {
        let d = length(vout.uv - vec2<f32>(0.5, 0.5)) * 2.0;
        let funnel = (1.0 - smoothstep(0.0, 0.85, d));
        local_pos.y -= funnel * funnel * 0.65;
    }

    var world_pos4 = mesh_functions::mesh_position_local_to_world(world_from_local, vec4<f32>(local_pos, 1.0));

    // Mode 0: Synced flowing river wave displacement + rapid haystacks
    if (mode < 0.5) {
        let dist_from_shore = wdata.g * 32.0 - 2.0;
        let rapid = wdata.b;
        let bank_factor = wdata.r;
        let dampen = smoothstep(-0.3, 4.2, dist_from_shore) * water.params.z;
        let wx = world_pos4.x;
        let wz = world_pos4.z;
        let lat_m = vout.uv.x;
        let arc_s = vout.uv.y;

        let w1 = sin(wz * 0.28 - t * 4.4 + wx * 0.45) * 0.11;
        let w2 = cos(wz * 0.55 - t * 6.2 - wx * 0.72) * 0.06;
        let w3 = sin(wz * 1.15 - t * 9.5 + wx * 1.20) * 0.11 * rapid;
        let w4 = cos(wz * 1.85 - t * 11.2 - wx * 1.40) * 0.045 * rapid;

        let chute = 1.0 - smoothstep(0.25, 0.92, bank_factor);
        let haystack = sin(arc_s * 0.82 - t * 8.2 + cos(lat_m * 0.44) * 1.6) * 0.12 * rapid * chute;
        let disp = (w1 + w2 + w3 + w4 + haystack) * dampen;

        world_pos4.y += disp;
        // Preserve high crest signal on waterfall drop faces (wdata.a > 0.75 passed from CPU!)
        let wave_c = clamp((disp + 0.16) * 2.85, 0.0, 1.0);
        wdata.a = max(wave_c, wdata.a);
    }

    vout.world_position = world_pos4.xyz;
    vout.wdata = wdata;
    vout.clip_position = position_world_to_clip(world_pos4.xyz);
    return vout;
}

// ---------------------------------------------------------------------------
// Fragment Shader
// ---------------------------------------------------------------------------

@fragment
fn fragment(vin: WaterVertexOutput) -> @location(0) vec4<f32> {
    let mode = water.sun_dir_mode.w;
    let t = globals.time;
    let sun_dir = normalize(water.sun_dir_mode.xyz + vec3<f32>(0.0001));

    // =========================================================================
    // MODE 1: Frothy Animated Boulder Hydraulic Pillow & Downstream V-Wake
    // =========================================================================
    if (mode >= 0.5 && mode < 1.5) {
        let uv = vin.uv;
        let phase = vin.wdata.r;
        let ex = smoothstep(0.0, 0.15, uv.x) * (1.0 - smoothstep(0.85, 1.0, uv.x));
        let ey = smoothstep(0.0, 0.11, uv.y) * (1.0 - smoothstep(0.82, 1.0, uv.y));
        let border_mask = (ex * ey) * (ex * ey);

        let px = uv.x * 2.0 - 1.0;
        let py = uv.y;

        let d_wrap = length(vec2<f32>(px * 1.05, (py - 0.30) * 1.85));
        let wrap_ring = (1.0 - smoothstep(0.24, 0.62, d_wrap)) * smoothstep(0.10, 0.28, d_wrap);
        let upstream_pillow = 1.0 - smoothstep(0.14, 0.52, length(vec2<f32>(px * 1.15, (py - 0.18) * 2.25)));

        let wake_t = clamp((py - 0.24) / 0.76, 0.0, 1.0);
        let arm_spread = 0.26 + wake_t * 0.54;
        let arm_dist = abs(abs(px) - arm_spread);
        let v_arms = (1.0 - smoothstep(0.03, 0.26 + wake_t * 0.16, arm_dist))
                   * smoothstep(0.14, 0.32, py)
                   * (1.0 - wake_t * 0.76);

        let eddy = (1.0 - smoothstep(0.06, 0.44, abs(px)))
                 * smoothstep(0.22, 0.42, py)
                 * (1.0 - smoothstep(0.50, 0.94, py));

        let f_uv1 = vec2<f32>(px * 0.85, py * 1.65 - t * 1.35 + phase);
        let f_uv2 = rot2(vec2<f32>(px * 1.35, py * 2.10 - t * 1.85)) + vec2<f32>(phase, 0.41);
        let s1 = textureSample(water_foam_tex, water_foam_sampler, f_uv1);
        let s2 = textureSample(water_foam_tex, water_foam_sampler, f_uv2);
        let lace = smoothstep(0.22, 0.72, s1.r * 0.55 + s2.g * 0.65);

        let shape = clamp(upstream_pillow * 1.25 + wrap_ring * 1.15 + v_arms * 1.05 + eddy * 0.72, 0.0, 1.0);
        let alpha = clamp(shape * (0.56 + 0.68 * lace) * border_mask, 0.0, 0.94);

        let aer_tint = mix(water.shallow_col.rgb * 1.85, vec3<f32>(0.92, 0.96, 0.99), clamp(upstream_pillow * 0.95 + lace * 0.65, 0.0, 1.0));
        return vec4<f32>(apply_alpine_fog(aer_tint * water.params.y, vin.world_position), alpha);
    }

    // =========================================================================
    // MODE 2: Crisp Natural Daylight Boost Gate Slalom Banner
    // =========================================================================
    if (mode >= 1.5 && mode < 2.5) {
        let uv = vin.uv;
        let phase = vin.wdata.r * 6.28318;
        let ex = smoothstep(0.0, 0.08, uv.x) * (1.0 - smoothstep(0.92, 1.0, uv.x));
        let ey = smoothstep(0.0, 0.16, uv.y) * (1.0 - smoothstep(0.84, 1.0, uv.y));

        let cx = abs(uv.x - 0.5) * 6.0;
        let chevron = fract(cx - uv.y * 1.8 - t * 2.0 + phase);
        let stripe = smoothstep(0.14, 0.30, chevron) * (1.0 - smoothstep(0.46, 0.66, chevron));
        let pulse = 0.86 + 0.14 * sin(t * 3.8 + phase);

        let base_teal = vec3<f32>(0.06, 0.56, 0.62);
        let crisp_aqua = vec3<f32>(0.42, 0.92, 0.90);
        let col = mix(base_teal, crisp_aqua, stripe * 0.85) * pulse;
        let alpha = clamp((0.16 + stripe * 0.48) * ex * ey, 0.0, 0.72);

        return vec4<f32>(apply_alpine_fog(col, vin.world_position), alpha);
    }

    // =========================================================================
    // MODE 3: Spinning Animated Whirlpool Vortex
    // =========================================================================
    if (mode >= 2.5 && mode < 3.5) {
        let p = vin.uv * 2.0 - vec2<f32>(1.0, 1.0);
        let r = length(p);
        let radial_mask = (1.0 - smoothstep(0.55, 0.98, r));
        let spin_dir = select(1.0, -1.0, vin.wdata.g < 0.5);
        let phase = vin.wdata.r * 6.28318;

        let ang = atan2(p.y, p.x + 0.00001);
        // Tight logarithmic spiral arms rotating around the sunken vortex eye
        let spiral_ang = ang + spin_dir * (t * 2.8 + phase) + (1.0 - r) * 6.5;
        let s_uv = vec2<f32>(cos(spiral_ang) * r * 0.85, sin(spiral_ang) * r * 0.85) + vec2<f32>(0.5, 0.5);
        let tex_s = textureSample(water_foam_tex, water_foam_sampler, s_uv * 1.45);

        let arms = pow(max(0.0001, 0.5 + 0.5 * sin(ang * 3.0 + spin_dir * t * 3.4 - r * 11.0 + phase)), 2.2);
        let ring = smoothstep(0.14, 0.34, r) * (1.0 - smoothstep(0.62, 0.96, r));
        let foam = clamp((arms * 0.72 + tex_s.g * 0.55) * ring * smoothstep(0.20, 0.72, tex_s.r + 0.25), 0.0, 1.0);

        let eye_dark = 1.0 - smoothstep(0.05, 0.42, r);
        let deep_eye = water.deep_col.rgb * 0.25;
        let swirl_mid = mix(water.mid_col.rgb * 0.75, vec3<f32>(0.88, 0.95, 0.99), foam);
        let col = mix(swirl_mid, deep_eye, eye_dark * 0.88);
        let alpha = clamp((eye_dark * 0.88 + foam * 0.92 + ring * 0.35) * radial_mask * radial_mask, 0.0, 0.95);

        return vec4<f32>(apply_alpine_fog(col, vin.world_position), alpha);
    }

    // =========================================================================
    // MODE 4: Interactive River Element Overlays (Waterfall Curtain, Chute/Jet, CalmEddy, Mist/Geyser)
    // =========================================================================
    if (mode >= 3.5) {
        let uv = vin.uv;
        let phase = vin.wdata.r;
        let subtype = vin.wdata.g;
        let intensity = vin.wdata.b;

        let ex = smoothstep(0.0, 0.14, uv.x) * (1.0 - smoothstep(0.86, 1.0, uv.x));
        let ey = smoothstep(0.0, 0.14, uv.y) * (1.0 - smoothstep(0.86, 1.0, uv.y));
        let edge = (ex * ey) * (ex * ey);

        let flow_uv1 = vec2<f32>(uv.x * 1.45, uv.y * 2.2 - t * 2.6 + phase);
        let flow_uv2 = vec2<f32>(uv.x * 2.4 + 0.31, uv.y * 3.1 - t * 3.8 + phase * 1.7);
        let f1 = textureSample(water_foam_tex, water_foam_sampler, flow_uv1);
        let f2 = textureSample(water_foam_tex, water_foam_sampler, flow_uv2);

        // Subtype ~0.0: Roaring Waterfall Cascade / SpeedChute / CrossCurrent / StandingWave froth
        var col = mix(water.shallow_col.rgb * 1.7, vec3<f32>(0.92, 0.96, 0.99), smoothstep(0.22, 0.72, f1.a * 0.65 + f2.g * 0.55));
        var alpha = clamp(smoothstep(0.20, 0.75, f1.r * 0.45 + f1.a * 0.55 + f2.g * 0.35) * edge * intensity, 0.0, 0.92);

        // Subtype ~0.5: Sheltered CalmEddy serene turquoise swirl pool
        if (subtype >= 0.30 && subtype < 0.75) {
            let p = uv * 2.0 - vec2<f32>(1.0, 1.0);
            let r = length(p);
            let r_mask = 1.0 - smoothstep(0.45, 0.98, r);
            let ang = atan2(p.y, p.x + 0.00001);
            let swirl = 0.5 + 0.5 * sin(ang * 2.0 + t * 1.4 - r * 5.0 + phase * 6.28);
            let rim = smoothstep(0.35, 0.65, r) * (1.0 - smoothstep(0.72, 0.96, r));
            col = mix(vec3<f32>(0.04, 0.48, 0.46), vec3<f32>(0.55, 0.94, 0.88), swirl * 0.55 + rim * 0.65);
            alpha = clamp((0.36 + swirl * 0.25 + rim * 0.32) * r_mask * r_mask * intensity, 0.0, 0.78);
        }

        // Subtype ~1.0: Soft billowy MistBank / Waterfall Plunge Mist / Geyser Boil / Arch Drip Curtain
        if (subtype >= 0.75) {
            let p = uv * 2.0 - vec2<f32>(1.0, 1.0);
            let r = length(p);
            let cloud_mask = (1.0 - smoothstep(0.22, 0.96, r));
            let puff = smoothstep(0.18, 0.76, f1.r * 0.6 + f2.g * 0.5);
            col = mix(water.fog_color_density.xyz * 1.08, vec3<f32>(0.92, 0.96, 1.0), 0.55);
            alpha = clamp(cloud_mask * cloud_mask * (0.35 + 0.55 * puff) * intensity, 0.0, 0.72);
        }

        return vec4<f32>(apply_alpine_fog(col, vin.world_position), alpha);
    }

    // =========================================================================
    // MODE 0: Pure C-Infinity Wave + Hardware-Filtered FFT Biome Whitewater
    // =========================================================================
    let bank_factor = vin.wdata.r;
    let dist_from_shore = vin.wdata.g * 32.0 - 2.0;
    let rapid = vin.wdata.b;
    let wave_crest = vin.wdata.a;

    let rv = vin.uv;

    // Differential river velocity (fast center chute -> slower bank eddies; surging over waterfalls!)
    let center_profile = 1.0 - clamp(bank_factor * bank_factor, 0.0, 1.0) * 0.50;
    let v_flow = (5.8 + rapid * 7.2) * center_profile;

    let cycle = t * 0.32;
    let ph0 = fract(cycle);
    let ph1 = fract(cycle + 0.5);
    let w_blend = abs(2.0 * ph0 - 1.0);

    let tex_n0 = sample_water_normal_phase(rv, v_flow, ph0, vec2<f32>(0.0, 0.0));
    let tex_n1 = sample_water_normal_phase(rv, v_flow, ph1, vec2<f32>(11.7, 23.3));
    let tex_slope = mix(tex_n0, tex_n1, w_blend);

    let wave_slope = analytical_wave_slope(rv, v_flow, rapid, t);
    let chop = 0.62 + rapid * 0.56 + (1.0 - bank_factor) * 0.14;
    let combined_slope = (tex_slope * 0.72 + wave_slope * 1.15) * chop;
    let normal = normalize(vec3<f32>(-combined_slope.x, 1.0, -combined_slope.y));

    let view_dir = normalize(view.world_position - vin.world_position + vec3<f32>(0.0001));
    let n_dot_v = clamp(dot(normal, view_dir), 0.0, 1.0);
    let fresnel = 0.02 + 0.98 * pow(max(0.0001, 1.0 - n_dot_v), 4.6);

    let fm0 = sample_water_foam_phase(rv, v_flow, ph0, vec2<f32>(0.0, 0.0));
    let fm1 = sample_water_foam_phase(rv, v_flow, ph1, vec2<f32>(19.3, 37.1));
    let fm = mix(fm0, fm1, w_blend);
    let foam_body = fm.r;
    let foam_lace = fm.g;
    let caustics = fm.b;
    let foam_streak = fm.a;

    // Biome-driven Beer-Lambert depth absorption
    let depth = clamp(dist_from_shore / 9.5, 0.0, 1.0);
    var water_col = mix(water.shallow_col.rgb, water.mid_col.rgb, smoothstep(0.05, 0.44, depth));
    water_col = mix(water_col, water.deep_col.rgb, smoothstep(0.38, 0.92, depth));

    let wave_sun = 0.72 + 0.46 * clamp(dot(normal, sun_dir), 0.0, 1.0);
    water_col *= wave_sun;

    // Refracted sunlit riverbed caustics shimmering in clear shallows
    let shallow_vis = exp(-depth * 3.0);
    water_col += (water.shallow_col.rgb * 1.45 + vec3<f32>(0.08, 0.14, 0.12)) * caustics * shallow_vis * 0.76;

    // Translucent subsurface scattering on sunlit wave crests
    let back_sun = clamp(dot(view_dir, -sun_dir + normal * 0.45), 0.0, 1.0);
    let sss = pow(max(0.0001, back_sun), 2.8) * (0.20 + wave_crest * 0.56 + rapid * 0.40);
    water_col += water.shallow_col.rgb * 0.95 * sss * (0.38 + (1.0 - depth) * 0.42);

    // Biome-matched alpine/desert/jungle/fjord sky + canyon reflections via Fresnel
    let refl_dir = reflect(-view_dir, normal);
    let sky_sun_glow = pow(max(0.0001, dot(refl_dir, sun_dir)), 16.0) * vec3<f32>(0.48, 0.36, 0.18);
    let sky_refl = mix(
        water.sky_horizon_col.rgb,
        water.sky_zenith_col.rgb,
        smoothstep(0.0, 0.55, clamp(refl_dir.y, 0.0, 1.0)),
    ) + sky_sun_glow;
    let canyon_refl = water.mid_col.rgb * 0.55;
    let env_refl = mix(sky_refl, canyon_refl, smoothstep(0.28, 0.92, bank_factor) * 0.62);
    water_col = mix(water_col, env_refl, clamp(fresnel * 0.44 + 0.03, 0.0, 0.46));

    // Crisp sunlight sparkles across smooth rolling wavelets
    let half_vec = normalize(sun_dir + view_dir + vec3<f32>(0.0001));
    let n_dot_h = clamp(dot(normal, half_vec), 0.0, 1.0);
    let tight_glint = pow(max(0.0001, n_dot_h), 180.0) * 1.10;
    let micro_sparkle = pow(max(0.0001, n_dot_h), 520.0) * 2.25;
    water_col += vec3<f32>(1.0, 0.92, 0.74) * (tight_glint + micro_sparkle) * water.params.x;

    // Downstream current filaments & shear lines
    let chute_mask = 1.0 - smoothstep(0.18, 0.88, bank_factor);
    let shear_zone = smoothstep(0.30, 0.68, bank_factor) * (1.0 - smoothstep(0.72, 0.96, bank_factor));
    let current_filaments = smoothstep(0.56, 0.82, foam_streak)
                          * smoothstep(0.32, 0.72, foam_lace)
                          * (0.26 + rapid * 0.48) * (chute_mask * 0.88 + shear_zone * 0.72);

    // Wavy shoreline lapping foam
    let shore_perturb = (foam_body - 0.5) * 1.25 + sin(rv.y * 0.42 - t * 3.4) * 0.24 + combined_slope.x * 0.35;
    let shore_dist = dist_from_shore + shore_perturb;
    let shore_band = (1.0 - smoothstep(0.05, 1.85, shore_dist)) * smoothstep(-0.75, 0.15, shore_dist);
    let shore_foam = shore_band * smoothstep(0.28, 0.70, foam_body * 0.55 + foam_lace * 0.58);
    let surf_rim = (1.0 - smoothstep(0.0, 0.48, abs(shore_dist - 0.16))) * (0.55 + 0.45 * foam_lace);

    // Turbulent rapid churn, standing wave crests & roaring waterfall face whitewater!
    let rapid_churn = smoothstep(0.50, 0.76, foam_body * 0.68 + foam_streak * 0.38 + rapid * 0.28 + wave_crest * 0.22)
                    * smoothstep(0.26, 0.68, foam_lace * 0.65 + foam_streak * 0.45)
                    * (0.12 + rapid * 0.90);
    let crest_froth = smoothstep(0.64, 0.90, wave_crest) * (0.24 + rapid * 0.92) * smoothstep(0.26, 0.66, foam_lace) * 0.78;
    // Extra churning whitewater sheet whenever wave_crest >= 0.85 (waterfall plunge face!)
    let waterfall_sheet = smoothstep(0.80, 0.96, wave_crest) * (0.65 + 0.35 * foam_lace);

    let aerate_mask = clamp(rapid_churn * 0.65 + crest_froth * 0.65 + waterfall_sheet * 0.8, 0.0, 1.0);
    water_col = mix(water_col, water.shallow_col.rgb * 1.9 + vec3<f32>(0.10, 0.18, 0.20), aerate_mask * 0.32);

    let foam_mask = clamp(
        shore_foam * 0.84 + surf_rim * 0.72 + rapid_churn * 0.84 + crest_froth + current_filaments * 0.68 + waterfall_sheet * 0.90,
        0.0,
        1.0,
    );
    let foam_sun = 0.78 + 0.26 * clamp(dot(normal, sun_dir), 0.0, 1.0);
    let foam_color = vec3<f32>(0.88, 0.93, 0.98) * foam_sun * water.params.y;
    water_col = mix(water_col, foam_color, foam_mask);

    water_col = apply_alpine_fog(water_col, vin.world_position);

    let shallow_alpha = mix(0.14, 0.92, smoothstep(-0.20, 3.4, shore_dist));
    let final_alpha = clamp(shallow_alpha + foam_mask * 0.55 + fresnel * 0.14, 0.0, 0.96);
    return vec4<f32>(water_col, final_alpha);
}
