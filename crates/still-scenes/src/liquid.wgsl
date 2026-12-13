struct Drop {
    center_radius: vec4<f32>, shape: vec4<f32>, optics: vec4<f32>,
    waves: vec4<f32>, film: vec4<f32>,
    spray: vec4<f32>,  // amount, direction, angular spread, distance
    flight: vec4<f32>, // radius, delay, exposure in cycles, turbulence
};
const SPRAY_COUNT = 32u;
const PACKET_START = 0.198;
struct Light { center_spread: vec4<f32>, color: vec4<f32>, optics: vec4<f32>, pattern: vec4<f32>, aperture: vec4<f32>, grid: vec4<f32> };
struct Rig {
    viewport: vec4<f32>, // width, height, surface tension, refraction
    counts: vec4<u32>, // active drops and lights, height-field padding in pixels
    film: vec4<f32>, // depth, capillary waves, crown, plate texture
    excitation: vec4<f32>,
    spectrum: vec4<f32>,
    wave_history: array<vec4<f32>, 8>,
    pulse_phases: array<vec4<f32>, 2>,
    drops: array<Drop, 8>,
    lights: array<Light, 8>,
};
@group(0) @binding(0) var<uniform> rig: Rig;
struct Vertex { @builtin(position) position: vec4<f32> };
@vertex fn fullscreen_vertex(@builtin(vertex_index) i: u32) -> Vertex {
    let p = vec2<f32>(select(-1.0, 3.0, i == 1u), select(-1.0, 3.0, i == 2u));
    return Vertex(vec4<f32>(p, 0.0, 1.0));
}

fn wave_drive(distance: f32) -> f32 {
    // At 30 samples/sec and a propagation speed of 0.42 viewport units/sec.
    let age = distance * (30.0/0.42) - rig.excitation.x;
    if age >= 31.0 { return rig.wave_history[7].w * (1.0-smoothstep(31.0,32.0,age)); }
    if age < 0.0 { return mix(rig.wave_history[0].x, rig.excitation.y, -age/max(rig.excitation.x,0.0001)); }
    let i = u32(age);
    let j = min(i+1u,31u);
    return mix(rig.wave_history[i/4u][i%4u], rig.wave_history[j/4u][j%4u],fract(age));
}

// Quadratic continuation of max(d, 0) across the meniscus. The continuous
// slope prevents subpixel jumps in the reflected ray at the contact line.
fn wet_distance(d: f32, width: f32) -> f32 {
    let overlap = max(width-abs(d),0.0);
    return max(d,0.0) + overlap*overlap/(4.0*width);
}

// Orthographic macro view of a shallow film on an illuminated plate.
// Distance, liquid height and capillary waves all use the same contact footprint.
fn surface(p: vec2<f32>) -> vec4<f32> {
    var shutter_delta = 0.0;
    var edge = 8.0;
    var cap_radius = 0.2;
    var interior_wave = 0.0;
    var agitation = 0.0;
    var wakes = 0.0;
    var water_level = 0.0;
    for (var i = 0u; i < rig.counts.x; i++) {
        let drop = rig.drops[i];
        let radius = drop.center_radius.z;
        let q = (p - drop.center_radius.xy) / radius;
        let axis = drop.shape.xy;
        // Stretch the two diagonals of this drop by reciprocal amounts.
        // Its area and the world-space coordinates of the light plate stay fixed.
        let uv = vec2<f32>(dot(q,axis),dot(q,vec2<f32>(-axis.y,axis.x)));
        let diagonal = drop.optics.z;
        let skew = 0.5*(diagonal + 1.0/diagonal)*uv + 0.5*(diagonal - 1.0/diagonal)*uv.yx;
        let local = vec2<f32>(skew.x/drop.center_radius.w,skew.y*drop.center_radius.w);
        let phase = drop.shape.w;
        // Let the undulations relax away from the contact. Otherwise a
        // small drop projects its full bend across the entire plate.
        let distortion = drop.shape.z / (1.0 + 1.8*pow(max(length(local)-1.4,0.0),2.0));
        let bend = distortion * sin(2.35*local.x + phase);
        let v = vec2<f32>(local.x, (local.y - bend) * (1.0 + 0.24 * distortion * sin(3.1*local.x - phase)));
        let extent = max(max(abs(v.x),abs(v.y)),0.0001);
        let unit_v = v/extent;
        let squared = unit_v*unit_v;
        let fourth = squared*squared;
        let radius2 = extent*extent*mix(dot(unit_v,unit_v),sqrt(sqrt(dot(fourth,fourth))),drop.optics.x);
        let d = (sqrt(radius2) - 1.0) * radius;
        let k = 0.002 + 0.15 * rig.viewport.z;
        let immersion = drop.film.x;
        // A train of crests can move through a slower envelope, or pass
        // through a fixed patch when the group speed is zero.
        let group_time = drop.film.z;
        let group_speed = drop.film.w;
        let pulse_phase = rig.pulse_phases[i/4u][i%4u];
        let strength = smoothstep(0.013,0.057,radius);
        // As a drop settles into the film its raised cap contracts. The
        // submerged part launches waves without a permanent contact line.
        water_level = max(water_level,immersion);
        if immersion > 0.0 {
            let time = drop.waves.w;
            let frequency = 6.2831853/drop.waves.y;
            let radial2 = mix(dot(local,local),radius2,drop.optics.x*0.32);
            let r = radius * sqrt(radial2 + 0.09);
            let distance = r - 0.3*radius;
            let k = frequency*distance;
            let phase_shift = drop.shape.z*(sin(4.0*v.x + phase) + sin(3.0*v.y-phase));
            let angle = k - 24.0*time + phase_shift;
            let packet = 0.25*k - (6.0*group_time + pulse_phase);
            // The front steepens while a longer tail trails behind it.
            // Keep the map monotone and differentiate it for shutter blur.
            let power = drop.optics.w;
            let steepness = 0.57*power;
            let front = packet + steepness*(1.0-cos(packet));
            let beat = 0.5 + 0.5*cos(front);
            let beat_rate = 3.0*group_speed*(1.0+steepness*sin(packet))*sin(front);
            let harmonic = 0.014+0.125*rig.film.y;
            let train = sin(angle) + harmonic*sin(2.0*angle-0.8);
            let gain = mix(1.0,1.37*beat*beat*beat*beat,power);
            let reach = distance/drop.film.y;
            let drive = drop.optics.y*wave_drive(distance);
            let decay = immersion*exp(-reach*reach)/frequency;
            let envelope = decay*drop.waves.x*(1.0+drive);
            wakes += envelope*gain*train;
            let velocity = -24.0*(cos(angle)+2.0*harmonic*cos(2.0*angle-0.8));
            let rate = 5.48*power*beat*beat*beat*beat_rate;
            // Short capillary ripples follow the crest into the film.
            let modulation_phase = 4.0*v.x+3.0*v.y + time;
            let ripple = 2.71*k - 51.0*time + 0.65*sin(modulation_phase);
            let small = decay*rig.film.y*(0.024+0.11*rig.excitation.z+0.14*drive);
            let tail = mix(1.0,beat*beat,power);
            wakes += small*tail*sin(ripple);
            let dt = clamp(drop.waves.z,-0.042,0.042);
            let small_rate = 2.0*power*beat*beat_rate*sin(ripple)
                           + (0.65*cos(modulation_phase)-51.0)*tail*cos(ripple);
            shutter_delta += (envelope*(velocity*gain + rate*train) + small*small_rate)*dt;
        }
        if immersion >= 0.99999 { continue; }
        let cap = d + radius*immersion + 0.24*smoothstep(0.78,1.0,immersion);
        let weight = clamp(0.5 + 0.5 * (edge-cap)/k, 0.0, 1.0);
        edge = mix(edge,cap,weight) - k*weight*(1.0-weight);
        cap_radius = mix(cap_radius,radius,weight);
        let standing = sin(v.x*6.4 + 0.8*sin(3.0*v.y + phase) - phase)
                     * cos(v.y*4.4 + phase);
        // The fluid keeps ringing as the broad swell passes the contact.
        // Overlapping modes break up the reflection near the driving point.
        let ringing = pow(0.5+0.5*cos(3.0*phase+1.60),3.0);
        let vibration = sin(8.0*v.x + phase + 1.6*sin(7.0*v.y+4.0*phase))
                      * cos(10.0*v.y - 3.0*phase)
                      + sin(11.0*v.y - 7.0*v.x + 5.0*phase)
                      + 0.55*sin(6.7*v.x + 14.0*v.y - 13.0*phase);
        let packets = rig.excitation.z * rig.excitation.z;
        let resonance_gain = packets * rig.film.y * (1.0-immersion);
        let displacement = drop.shape.z * standing + (0.091+0.075*ringing)*resonance_gain*vibration;
        interior_wave = mix(interior_wave, radius * displacement, weight);

        // A damped travelling wave in the film just outside each contact line.
        let wave = wet_distance(d,min(0.005,radius*0.18));
        let wave_phase = wave/(0.0065 + 0.021*radius) - 24.0*phase + 0.43*sin(phase + 2.3*v.x - 1.8*v.y);
        let soft_train = 0.09 + 0.91*pow(0.5 + 0.5*cos(wave*27.0 - 4.0*phase),2.0);
        // A short impulse disperses into a narrow leading crest and progressively
        // wider ripples. Use a larger spatial period than the continuous waves.
        // Taper both ends of each packet before the phase wraps.
        let clock = phase * (3.0/6.2831853);
        let wavelength = 0.655 + 0.64*radius;
        let damping = exp(-wave*1.07);
        let age = fract(clock - PACKET_START - wave/(0.929*wavelength));
        let front = smoothstep(0.0,0.036,age)*(1.0-smoothstep(0.22,0.46,age));
        let chirp = age*(87.9 - 88.0*age);
        let breakup = sin(2.0*phase + 0.78*v.x - 0.51*v.y) * cos(0.55*v.x+0.97*v.y-4.0*phase);
        let residual = sin(2.6*v.x+phase)*cos(3.2*v.y-4.0*phase);
        let fine = sin(chirp + 0.65*breakup + 0.137*residual*exp(-5.3*wave) + 0.24*sin(phase + 1.1*v.x - 0.82*v.y));
        // A broad crest accelerates past the shorter ripples, then slows.
        // Use the rounded ramp for a sustained slope on its leading face.
        let swell_age = fract(clock - 0.484);
        let drag = smoothstep(0.125,0.195,swell_age)*(1.0-smoothstep(0.35,0.51,swell_age));
        let travel = swell_age + 0.036*drag*sin(12.56637*swell_age);
        let lag = fract(travel - 0.342*wave/wavelength + 0.0004*breakup);
        let swell = smoothstep(0.0,0.041,lag)*(1.0-smoothstep(0.041,0.156,lag));
        let ramp = wet_distance(lag-0.038,0.009) - wet_distance(lag-0.104,0.018);
        let broad = ramp*(1.0-smoothstep(0.116,0.133,lag));
        let resonance = sin(6.0*phase + 1.45*v.x)*cos(9.0*phase - 2.0*v.y);
        let rebound = sin(wave*91.0 - 20.0*phase + 0.52*resonance + 0.15*vibration);
        let release = smoothstep(0.162,0.27,travel)*(1.0-smoothstep(0.39,0.76,travel));
        let wash = smoothstep(0.083,0.144,lag)*(1.0-smoothstep(0.32,0.48,lag));
        // A broad crest leaves a disturbed reflecting surface in its wake.
        // The extra scattering follows the same travel time as the crest.
        let rebound_age = fract(clock - 0.097);
        let rebound_peak = smoothstep(0.027,0.078,rebound_age)*(1.0-smoothstep(0.095,0.131,rebound_age));
        let spray = smoothstep(0.018,0.054,travel)*(1.0-smoothstep(0.094,0.123,travel));
        // The rim scatters before the core fills with the reflected wash.
        let tail_scatter = smoothstep(0.078,0.107,lag)*(1.0-smoothstep(0.149,0.186,lag))*release;
        let settle = smoothstep(0.205,0.32,lag + 0.195*smoothstep(-0.012,0.013,d));
        agitation += resonance_gain*(wash*exp(-wave*4.0)*settle + tail_scatter
                  + rebound_peak*exp(-wave*61.0) + spray*exp(-wave*50.0));
        let impact_age = fract(clock - 0.048);
        let impact_envelope = smoothstep(0.235,0.295,impact_age)*(1.0-smoothstep(0.305,0.385,impact_age));
        let short_waves = (1.09+0.45*impact_envelope)*front*fine*damping*(1.0-0.84*release);
        // A sharp back face forms only at high excitation. On a quiet film
        // a steep trailing slope would send a thin flash across the plate.
        // A narrow capillary ridge runs just ahead of the long wave.
        let ridge = (lag-0.060)/0.0040;
        let lip_height = 0.72*release*exp(-ridge*ridge);
        // Short ripples travelling down the back of the swell.
        let tail = smoothstep(0.055,0.089,lag)*(1.0-smoothstep(0.133,0.16,lag));
        let wrinkle = sin(225.0*lag + 0.79*breakup + 0.36*residual);
        let long_wave = (1.34-0.1*release)*swell
                      - (lip_height + (35.3+88.0*release)*broad - tail*wrinkle*0.086)*packets;
        // Secondary ripples ride on the broad swell and decay toward the edge.
        let ripples = sin(wave*213.0 - 27.0*phase + 1.14*breakup + 0.61*residual
                         + 0.148*vibration);
        let returning = wash*exp(-4.3*wave)*ripples*packets;
        let pulse = short_waves + long_wave + 0.091*returning
                  + wash*(1.24*breakup + 0.41*resonance + 0.59*sin(wave*84.0+1.45*breakup-6.0*phase)*exp(-6.0*wave))
                  + (0.52+0.22*ringing)*resonance*exp(-6.0*wave)
                  + rig.excitation.z*ringing*(0.18*rebound + 0.092*vibration*exp(-27.0*wave) + 1.40*breakup)*exp(-10.0*wave);
        // The impact pushes a broad swell out ahead of the fine ripples.
        // Round both limits so its slope merges into the undisturbed film.
        let impact = smoothstep(0.0,0.085,impact_age)*(1.0-smoothstep(0.193,0.309,impact_age));
        let uplift = wet_distance(0.726*impact_age-wave,0.009);
        let crest = (wave-0.726*impact_age)/0.014;
        let lip = smoothstep(0.06,0.13,impact_age)*(1.0-smoothstep(0.25,0.334,impact_age));
        let impact_height = 0.585*impact*uplift-0.00686*lip*exp(-crest*crest);
        wakes += (1.0-immersion)*strength*rig.film.y*packets*packets*impact_height;
        // The entire film flexes slowly between crests. This broad slope
        // curves reflections beyond the short capillary wave train.
        let flex = sin(wave*13.0-6.0*phase+0.64*sin(phase + dot(q,vec2<f32>(0.85,-0.39))))
                 + 0.37*cos(19.0*wave+3.0*phase-1.6*v.x+1.5*sin(2.6*v.y+phase));
        let quiet = (1.0-immersion)*(1.0-rig.excitation.z)*rig.film.y;
        wakes += 0.046*smoothstep(0.018,0.2,radius)*quiet*flex*exp(-wave*3.4)*smoothstep(-0.012,0.18,d);
        let envelope = exp(-wave/(0.032 + rig.film.y*0.15));
        let ripple = mix(envelope*soft_train*sin(wave_phase),pulse,rig.excitation.z);
        let drive = drop.optics.y*wave_drive(wave);
        let amplitude = (1.0-immersion)*rig.film.y * (0.0040 + 0.0045 * rig.excitation.z + 0.021*drive);
        wakes += smoothstep(-0.018,0.012,d) * strength * amplitude * ripple;

        // A displacement of the contact line launches a train of long waves.
        // Set the slope independently of spacing so that widening the crests
        // does not change the angle through which they sweep a reflection.
        if drop.waves.x > 0.0 {
            let spacing = drop.waves.y;
            let k_wave = 6.2831853/spacing;
            let spread = smoothstep(-0.070,0.131,d);
            let round_d = radius*(length(local)-1.0-0.134*drop.optics.x);
            let distance = mix(d,round_d,0.965*spread);
            let time = drop.waves.w;
            let speed = 27.0;
            let harmonic = 0.063;
            let modulation = 0.322;
            let crest_phase = k_wave*distance - speed*time + 0.086*sin(0.78*v.x-0.51*v.y);
            let envelope_phase = 9.0*group_time + pulse_phase - 0.27*k_wave*d;
            let train = sin(crest_phase) + harmonic*sin(2.0*crest_phase-0.7);
            // The crest train travels inside a slower packet. At maximum
            // pulse depth the film settles between successive excitations.
            let beat = 0.5 + 0.5*cos(envelope_phase);
            let drive_phase = mix(1.0 - modulation + modulation*cos(envelope_phase),
                                  1.48*beat*beat,drop.optics.w);
            let reach = wave/(0.068+0.235*radius);
            let decay = exp(-0.228*reach-0.804*reach*reach) * smoothstep(-min(0.102,0.63*radius),0.023,d);
            // Curved corners radiate into a wider angle than flat faces.
            let diagonal = 2.0*abs(v.x*v.y)/max(0.001,dot(v,v));
            let radiation = 1.0 - 0.84*drop.optics.x*diagonal*diagonal;
            let amplitude_scale = (1.0-immersion)*strength*drop.waves.x*(1.025+0.26*drive)*radiation*decay/k_wave;
            wakes += amplitude_scale * drive_phase * train;
            // Phase derivative of the wave train over this render interval.
            // Reuse the fourth field channel for the change in surface height.
            let velocity = -speed*(cos(crest_phase) + 2.0*harmonic*cos(2.0*crest_phase-0.7));
            let envelope_rate = -9.0*group_speed*mix(modulation,1.48*beat,drop.optics.w)*sin(envelope_phase);
            shutter_delta += amplitude_scale * (velocity*drive_phase+envelope_rate*train)
                           * clamp(drop.waves.z,-0.042,0.042);
        }
    }
    let radial = max(1.0 - wet_distance(-edge,min(0.013,cap_radius*0.24))/cap_radius,0.0);
    let cross_section = 1.0 - radial*radial;
    // Round the contact over a small, resolution-independent wetting length.
    let round_cap = sqrt(cross_section + 0.04) - 0.2;
    let wetting = clamp(1.0-radial,0.0,1.0);
    let shoulder = 1.0-exp(-8.8*wetting*wetting/(0.085+wetting));
    let dome = cap_radius * mix(round_cap,0.59*shoulder,rig.film.z);
    let layer = water_level * (0.008 + 0.102*rig.film.x);
    return vec4<f32>(edge, layer + dome * (0.23 + 0.85*rig.film.x) + 0.205*interior_wave*smoothstep(0.0,0.65,cross_section) + wakes, min(agitation,1.0), shutter_delta);
}

// The same finite emitter is seen through the film and in reflection. Its
// shaped aperture supplies an identifiable boundary to follow across the drop.
fn strip_distance(v: vec2<f32>) -> f32 {
    let edge = abs(v) - vec2<f32>(0.95, 0.31);
    return length(max(edge,vec2<f32>(0.0))) + min(max(edge.x,edge.y),0.0) - 0.13;
}

// Taper the divider toward the short ends of the strip. Use the same
// aperture for the image on the plate and for the reflected beam.
fn beam_aperture(card: vec2<f32>, softness: f32, split: f32, oval: f32, flag: f32, grid: vec4<f32>) -> f32 {
    let taper = mix(0.18,0.055,flag);
    let gap = max(0.0,0.138-taper*card.x*card.x)*split;
    let mask = 1.0-smoothstep(gap-softness,gap+softness,abs(card.y-0.035));
    var ellipse = length(card*vec2<f32>(0.44,1.0))-0.46;
    if grid.x > 1.0 && grid.y > 0.0 {
        let local_x = fract((card.x/2.16+0.5)*grid.x)-0.5;
        let round_end = length(vec2<f32>(0.92*local_x, card.y))-0.46;
        let weight = smoothstep(0.0,0.18,grid.y)*(1.0-smoothstep(0.2,0.94,softness*grid.x));
        ellipse = mix(ellipse,max(round_end,abs(card.x)-1.08),weight);
    }
    let profile = 1.0-smoothstep(-softness,softness,mix(strip_distance(card),ellipse,oval));
    var transmission = profile*(1.0-mask*split);
    if grid.x > 1.0 && grid.y > 0.0 {
        // Integrate the periodic openings over the pixel to keep compressed
        // images of a row of panels stable at the edge of a travelling crest.
        let scale = grid.x/2.16;
        let half_width = 0.5*(1.0-grid.y);
        let x = card.x*scale + 0.5*grid.x;
        let radius = max(softness*scale,0.001);
        let ends = x + vec2<f32>(-radius,radius);
        let area = floor(ends)*(1.0-grid.y) + clamp(fract(ends)-0.5,vec2<f32>(-half_width),vec2<f32>(half_width));
        transmission *= clamp((area.y-area.x)/(2.0*radius),0.0,1.0);
    }
    return transmission;
}

// Pinhole pattern in lamp coordinates. Integrate small specular points
// over the projected pixel when a crest stretches or compresses their image.
fn pinholes(card: vec2<f32>, blur: f32) -> f32 {
    let uv = card*vec2<f32>(3.65,3.1);
    let cell = floor(uv);
    let h = fract(vec3<f32>(cell.xyx)*vec3<f32>(0.1031,0.1030,0.0973));
    let f = h + dot(h, h.yxz + vec3<f32>(33.33));
    let random = fract((f.xxy + f.yzz)*f.zyx);
    let offset = fract(uv) - vec2<f32>(0.5) + 0.47*(random.xy - vec2<f32>(0.5));
    let radius2 = 0.027 + 0.031*random.z;
    let area = radius2 + 1.8*blur*blur;
    let spot = exp(-dot(offset,offset)/area) * (radius2/area);
    let falloff = exp(-1.35*card.x*card.x - 3.4*card.y*card.y);
    return 3.1*spot*falloff*smoothstep(0.53,0.87,random.z)*(1.0-smoothstep(0.035,0.22,blur));
}

// Evaluate the waves once per pixel. The border covers the largest stencil
// in the high quality mode. Keep 32-bit heights for second derivatives.
@fragment fn field_fragment(in: Vertex) -> @location(0) vec4<f32> {
    let pixel = 1.0 / min(rig.viewport.x, rig.viewport.y);
    let p = (in.position.xy - vec2<f32>(rig.counts.zw)) * pixel;
    return surface(p);
}

@group(0) @binding(3) var water: texture_2d<f32>;
fn field_at(coord: vec2<i32>) -> vec4<f32> {
    let last = vec2<i32>(textureDimensions(water)) - vec2<i32>(1);
    return textureLoad(water,clamp(coord,vec2<i32>(0),last),0);
}

struct Stencil { outline: vec2<f32>, gradient: vec2<f32>, curvature: vec2<f32>, motion: vec2<f32> };
fn stencil(coord: vec2<i32>, height: f32, step: i32, pixel: f32) -> Stencil {
    let dx = vec2<i32>(step,0);
    let dy = vec2<i32>(0,step);
    let east = field_at(coord+dx);
    let north = field_at(coord-dy);
    let west = field_at(coord-dx);
    let south = field_at(coord+dy);
    let positive = vec2<f32>(east.y, south.y);
    let negative = vec2<f32>(west.y, north.y);
    let s = f32(step);
    let outline = vec2<f32>(east.x-west.x,south.x-north.x)/(2.0*s);
    let gradient = (positive-negative)/(2.0*s*pixel);
    let curvature = (positive+negative-vec2<f32>(2.0*height))/(s*s*pixel);
    let motion = vec2<f32>(east.w-west.w,south.w-north.w)/(2.0*s*pixel);
    return Stencil(outline,gradient,curvature,motion);
}

// A ray entering the film, reflecting in the backing and exiting again.
// Resolve the critical angle separately for each wavelength.
struct PlateRay { point: vec2<f32>, offset: vec2<f32>, transmission: f32 };
fn plate_ray(p: vec2<f32>, thickness: f32, incoming: vec3<f32>, normal: vec3<f32>, ior: f32) -> PlateRay {
    let path = thickness/max(-incoming.z,0.35);
    let emerge = refract(vec3<f32>(incoming.xy,-incoming.z),-normal,ior);
    let point = p + incoming.xy*path + incoming.xy*path;
    let offset = 0.18*emerge.xy/max(0.15,emerge.z);
    return PlateRay(point,offset,emerge.z);
}
fn plate_light(path: PlateRay, center: vec2<f32>, basis: mat2x2<f32>, unit: vec2<f32>, light: Light, softness: f32) -> f32 {
    let hit = path.point + light.aperture.z * path.offset;
    let card = ((hit-center)*basis)*unit;
    let profile = beam_aperture(card,softness,light.pattern.w,light.aperture.x,light.aperture.w,light.grid);
    return smoothstep(0.12,0.5,path.transmission)*profile*exp(-0.74*dot(card,card));
}

@fragment fn liquid_fragment(in: Vertex) -> @location(0) vec4<f32> {
    let pixel = 1.0 / min(rig.viewport.x, rig.viewport.y);
    // A perpendicular orthographic camera keeps one film unit square in screen space.
    let p = in.position.xy * pixel;
    let coord = vec2<i32>(in.position.xy) + vec2<i32>(rig.counts.zw);
    let field = field_at(coord);
    let edge = field.x;
    let height = field.y;
    // The leading error in a symmetric difference is quadratic in the step.
    // Interpolate in squared distance to preserve the fractional optical radius.
    let radius = clamp(0.0020/pixel,1.55,3.0);
    let lo = min(floor(radius),2.0);
    let a = stencil(coord,height,i32(lo),pixel);
    let b = stencil(coord,height,i32(lo)+1,pixel);
    let t = (radius*radius-lo*lo)/(2.0*lo+1.0);
    let gradient = mix(a.gradient,b.gradient,t);
    let curvature = mix(a.curvature,b.curvature,t);
    let outline = mix(a.outline,b.outline,t);
    let normal = normalize(vec3<f32>(-gradient,1.0));
    let eye = vec3<f32>(0.0,0.0,-1.0);
    let ior = mix(1.12,1.54,rig.viewport.w);
    let transmitted = refract(eye,normal,1.0/ior);
    let thickness = 0.009 + max(height,0.0);
    let path = thickness / max(-transmitted.z,0.35);
    let footprint = p + transmitted.xy * path;
    let ray = reflect(eye,normal);
    // Footprint of one pixel in reflection space. At a steep contact
    // a subpixel strip of the lamp would otherwise sparkle on and off.
    let lamp_hit = p + (0.14 + 0.24*max(height,0.0)*(1.0-rig.excitation.z)) * ray.xy / max(ray.z,0.06);
    // Sweep the reflected footprint along the travelling crest during exposure.
    // Orthographic reflection projects to -2*g/(1-|g|²) for surface slope g.
    let g_delta = mix(a.motion,b.motion,t);
    let inverse_z = 1.0 / max(0.14,1.0-dot(gradient,gradient));
    let sweep = 0.217 * inverse_z * (g_delta + 2.0*gradient*dot(gradient,g_delta)*inverse_z);
    let bend = length(curvature)/(1.0+dot(gradient,gradient));
    let defocus = smoothstep(0.035,0.28,bend);
    let angular_width = 0.28*bend/max(ray.z*ray.z,0.04);
    let lamp_dx = mix(dpdx(lamp_hit),vec2<f32>(angular_width,0.0),defocus);
    let lamp_dy = mix(dpdy(lamp_hit),vec2<f32>(0.0,angular_width),defocus);
    let fresnel = 0.032 + 0.968 * pow(1.0-clamp(dot(-eye,normal),0.0,1.0),5.0);
    let facing = outline / max(length(outline),pixel*0.25);

    // Inverse area change of the transmitted footprint approximates local
    // focusing of the backlight. Clamp folds to the footprint of an area light.
    let jx = dpdx(footprint) / pixel;
    let jy = dpdy(footprint) / pixel;
    let compression = 1.0 / max(abs(jx.x*jy.y - jx.y*jy.x),0.33);
    let focus = mix(1.0,clamp(compression,0.42,2.4),0.38*(1.0-defocus));
    // A ray reflected back by the plate meets the inside wall near the
    // contact line. Its angle to the light picks out thin, separated arcs.
    let wet_width = clamp(length(outline),0.4*pixel,2.4*pixel);
    let tangent = vec2<f32>(-facing.y,facing.x);
    let tangent_ray = dot(normal.xy,tangent);
    let inside = smoothstep(-0.104,-0.032,edge)*(1.0-smoothstep(-0.006,0.0,edge));
    let depth = smoothstep(0.0,0.065,-height);
    let attenuation = mix(vec3<f32>(1.0),vec3<f32>(0.63,0.96,1.0),max(depth,field.z));
    let width1 = 0.0014 + 0.48*wet_width;
    let width2 = 0.0009 + 0.39*wet_width;
    let return_point = footprint + transmitted.xy*path*1.8;
    let slope = smoothstep(0.02,0.35,length(normal.xy)) * (1.0-defocus);
    // A mirrored backing sends a transmitted ray through the lens a second
    // time. Approximate the exit by the local tangent plane. The emerging
    // ray bends inward, opposite to the front-surface reflection.
    let mirror = rig.excitation.w;
    let green_path = plate_ray(p,thickness,transmitted,normal,ior);
    // Smoothed controls approach zero asymptotically. Skip the two
    // extra paths once their index difference is below optical precision.
    let dispersion = rig.spectrum.x;
    let spectral = dispersion > 0.0001 && mirror > 0.00001;
    var red_path = green_path;
    var blue_path = green_path;
    if spectral {
        let red_index = ior - 0.024*dispersion;
        let blue_index = ior + 0.042*dispersion;
        red_path = plate_ray(p,thickness,refract(eye,normal,1.0/red_index),normal,red_index);
        blue_path = plate_ray(p,thickness,refract(eye,normal,1.0/blue_index),normal,blue_index);
    }
    let mirror_gain = mirror*smoothstep(0.0,0.022,height)*(1.0-fresnel)*slope;
    let exit_blur = fwidth(green_path.point);
    var mirror_blur = fwidth(green_path.point+green_path.offset);
    if spectral {
        // Use the broadest footprint for all channels so undersampled
        // folds do not flicker between red and blue at the critical angle.
        let red_blur = fwidth(red_path.point+red_path.offset);
        let blue_blur = fwidth(blue_path.point+blue_path.offset);
        mirror_blur = max(mirror_blur, max(red_blur,blue_blur));
    }
    // When the emerging ray reaches the critical angle it can only see
    // other parts of the wet plate. Approximate the diffuse return there.
    let trapped = mirror*(1.0-smoothstep(0.06,0.65,green_path.transmission));
    let diffuse_return = 0.095*trapped+mirror*0.038*defocus;
    var filtered_peak = 0.0;
    var color = vec3<f32>(0.00014,0.00012,0.00018);
    for (var i = 0u; i < rig.counts.y; i++) {
        let light = rig.lights[i];
        let center = light.center_spread.xy;
        let spread = light.center_spread.z;
        let axis = light.optics.xy;
        let cross_axis = vec2<f32>(-axis.y,axis.x);
        let basis = mat2x2<f32>(axis,cross_axis);
        let local = (footprint-center) * basis / spread;
        let width = light.optics.z;
        let projected = local * vec2<f32>(0.62, 1.0/width);
        let pool = exp(-dot(projected,projected)*0.92);
        let spill = exp(-dot(local,local)*0.68);
        let oval = light.aperture.x;
        // Black flags shield the plate from the sides of the lamp.
        // Leave the sharp specular core visible in the liquid.
        let flag = light.aperture.w;
        let fill = 1.0 - 0.96*flag;
        let dye = light.color.rgb * attenuation;
        let power = light.center_spread.w;

        let delta = center - p;
        let incident = delta / sqrt(dot(delta,delta) + 0.006);
        let incidence = dot(incident,facing);
        let far_side = max(-incidence,0.0);
        let contact = exp(-abs(edge-0.0025)/(0.0035 + 0.006*far_side));
        let shadow = 1.0 - (0.30 + 0.46*far_side)*contact;
        // An open diffuser blocks the direct path from the plate. Most
        // of its light reaches the camera via the moving surface.
        let clear_center = mix(1.0,0.12*smoothstep(0.018,0.19,dot(local,local)),light.color.w*light.optics.w);
        color += dye * power * (pool*0.012 + spill*0.0031) * (1.0-0.68*oval) * fill * clear_center * shadow * focus * (1.0-fresnel);

        // Reflection off the curling surface can see the bright lamp aperture
        // even where its projected footprint on the plate has fallen into black.
        // Intersect the reflected ray with each lamp plane. Scale only
        // the angular part of the footprint, keeping the pixel area on
        // the plate constant when the source approaches the surface.
        let elevation = light.aperture.z;
        let reflected = lamp_hit+(elevation-1.0)*(lamp_hit-p);
        let dx = mix(vec2<f32>(pixel,0.0),lamp_dx,elevation);
        let dy = mix(vec2<f32>(0.0,pixel),lamp_dy,elevation);
        let rv = ((reflected-center)*basis) / spread;
        let card = rv * vec2<f32>(0.72,1.0/width);
        let diffusion = light.optics.w;
        let footprint_uv = (abs(dx*basis) + abs(dy*basis) + elevation*abs(sweep*basis) + vec2<f32>(0.0,0.5*light.aperture.y))/spread;
        // A moving crest can compress several complete lamp images into one pixel.
        // Keep filtering beyond three widths to avoid a dotted specular arc.
        let blur = min(32.0, max(footprint_uv.x*0.72,footprint_uv.y/width));
        let softness = 0.018 + 0.30*diffusion*diffusion + (0.34 - 0.07*max(oval,flag))*blur;
        let split = light.pattern.w;
        let glint = beam_aperture(card,softness,split,oval,flag,light.grid);
        let rail_uv = (card-vec2<f32>(0.0,0.62)) * vec2<f32>(1.35,8.0);
        let rail_softness = 0.06 + diffusion*diffusion*0.97 + 1.55*blur;
        let rail = 1.0-smoothstep(-rail_softness,rail_softness,strip_distance(rail_uv));
        let wrap = exp(-1.6*card.x*card.x-3.0*card.y*card.y);
        let flank = exp(-2.2*card.x*card.x-12.0*(card.y+0.38)*(card.y+0.38));
        // Diffuser fabric rolls off toward the ends. A soft, circular source
        // reveals a whole wave train. A flagged strip isolates narrow arcs.
        let feather = exp(-1.52*card.x*card.x-1.11*card.y*card.y);
        let strip = mix((0.67*glint + 0.30*flank + 0.32*rail*split*split)*feather + 0.036*wrap,0.97*glint,max(oval,flag));
        let diffuser = rv * vec2<f32>(1.0, mix(1.0, 1.0/width, light.color.w));
        let radial2 = dot(diffuser,diffuser);
        // Looking through the opening, tilted facets hide part of the far
        // diffuser. A crest on the outer face still catches the full lamp.
        let opening = smoothstep(0.079,0.300,radial2)*(1.0-smoothstep(0.65,1.42,radial2));
        let occlusion = mix(0.36,1.0,smoothstep(0.0,0.24,dot(local,local)));
        let scatter = field.z * exp(-dot(local,local)*4.0)*mix(0.285,1.0,smoothstep(0.0,0.049,dot(local,local)));
        let side = dot(normal.xy,incident);
        let facet = max(side,0.0);
        let gather = 1.0 + 0.41*smoothstep(0.26,0.46,facet);
        let disc = exp(-2.31*radial2) * mix(1.0,opening*(occlusion*gather+2.13*scatter),light.color.w);
        var aperture_light = mix(strip,disc*0.79,pow(diffusion,3.0));
        if light.pattern.x > 0.0 {
            // A travelling lamp sweeps the pinholes through the slit.
            let gate = mix(1.0,smoothstep(-0.25,0.24,light.pattern.y+card.x*0.18),light.pattern.z);
            aperture_light = mix(aperture_light,gate*pinholes(card,blur),light.pattern.x);
        }
        let coverage = mix(blur * (0.70-0.18*max(oval,flag)), length(footprint_uv), pow(diffusion,3.0));
        // Light scattered back off a breaking wave fills the trough even
        // when its steep slope reflects the direct source out of view.
        let return_glow = 0.034*field.z*light.color.w*smoothstep(0.54,1.12,dot(local,local));
        let bounced = spill*diffusion*diffusion*diffusion*(diffuse_return+return_glow);
        color += dye * power * bounced * fill;
        let light_energy = power*smoothstep(-0.25,0.17,ray.z)*fresnel*6.8/(1.0 + 1.4*coverage*coverage);
        let specular = dye * aperture_light * light_energy;
        filtered_peak += oval * max(specular.r,max(specular.g,specular.b));
        color += specular;
        // A grazing stripe catches the wall of the meniscus on its way around.
        let spread_z = 1.0 + 16.0*bend*bend;
        let grazing = exp(-18.0*(ray.z-0.035)*(ray.z-0.035)/spread_z) * pow(max(side,0.0),4.0)/sqrt(spread_z);
        color += dye * power * grazing * fill * 0.047 * exp(-dot(delta,delta)/(0.02+spread*spread));

        // The wet base transmits the shaped pool of light too. Keep this
        // close to the glass so the strip crosses the rim without a gap.
        let base = local * vec2<f32>(0.72,1.0/width);
        let source = beam_aperture(base,0.018 + 0.24*diffusion*diffusion + 0.54*pixel/(spread*width),split,oval,flag,light.grid) * exp(-1.4*dot(base,base)*(1.0-oval));
        let base_gain = (1.0-diffusion*diffusion)*(1.0-light.pattern.x);
        let lens = 0.46 + 0.54*smoothstep(-0.007,0.025,height);
        let rim = exp(-abs(edge+0.009)/0.006);
        color += dye * power * source * base_gain * (fill*(0.009*lens*focus*shadow + 0.29*rim));
        let distance_to_lamp = exp(-dot(delta,delta)/(0.055 + spread*spread));
        let arc = exp(-abs(edge - (0.004 + 0.009*far_side))/width1);
        // Light returned from the plate refracts a second time on the way
        // out. Its image is displaced most on the slope just inside the rim.
        let return_card = ((return_point-center)*basis) * vec2<f32>(0.72,1.0/width) / spread;
        let returning = beam_aperture(return_card,0.022+0.34*diffusion*diffusion+0.19*blur,split,oval,flag,light.grid);
        let return_weight = slope * exp(-1.85*dot(return_card,return_card));
        color += dye * power * base_gain * returning * return_weight * fill * 0.062 * focus;
        if mirror_gain > 0.0 && red_path.transmission > 0.12 {
            let unit = vec2<f32>(0.72,1.0/width)/spread;
            let extent = max(mix(exit_blur,mirror_blur,elevation),vec2<f32>(0.0));
            let bounds = vec2<f32>(dot(extent,abs(axis)),dot(extent,abs(cross_axis)));
            let smoothing = min(12.0,length(bounds*unit));
            let softness_plate = 0.024+0.12*diffusion+0.36*smoothing;
            let green = plate_light(green_path,center,basis,unit,light,softness_plate);
            var image_light = vec3<f32>(green);
            if spectral {
                image_light.r = plate_light(red_path,center,basis,unit,light,softness_plate);
                image_light.b = plate_light(blue_path,center,basis,unit,light,softness_plate);
            }
            color += dye*power*base_gain*mirror_gain*image_light*0.243/(1.0+1.38*smoothing*smoothing);
        }
        let facing_light = smoothstep(0.26,0.93,abs(incidence));
        let line = (edge + 0.014 + 0.009*incidence + 0.010*tangent_ray)/width2;
        let ghost = (edge + 0.028 + 0.021*incidence + 0.026*tangent_ray)/width1;
        let fold = exp(-line*line) + 0.48*exp(-ghost*ghost);
        let strip_gain = fill * base_gain * (1.0-0.78*oval) * distance_to_lamp * inside * facing_light;
        color += dye * power * strip_gain * fold * (0.13+0.45*source);
        color += dye * power * distance_to_lamp * fill * far_side*far_side * arc * (0.058+0.21*source);
    }
    // Fine texture on the plate is sampled through the same optical footprint.
    // In a moving crest the texture and illumination bend together.
    let texel = floor(footprint*516.0);
    let hash = fract(sin(dot(texel,vec2<f32>(12.9898,78.233)))*4375.8);
    let visibility = 1.0 - smoothstep(0.7,1.8,pixel*516.0*max(length(jx),length(jy)));
    color *= 1.0 + (hash-0.5)*0.15*visibility;
    let surface_uv = footprint*163.0;
    let cell = floor(surface_uv);
    let mote_seed = fract(sin(dot(cell,vec2<f32>(71.7,23.5)))*7613.3);
    let mote_uv = fract(surface_uv) - vec2<f32>(0.31 + 0.32*mote_seed,0.51);
    let mote = smoothstep(0.968,0.998,mote_seed) * exp(-55.0*dot(mote_uv,mote_uv));
    color += sqrt(color) * (0.068*mote*visibility);
    // A rough illuminated plate stays fixed under the water. Filter the grain
    // using the refracted pixel footprint so it fades inside steep folds.
    if rig.film.w > 0.0 {
        let grain_uv = footprint*263.0;
        let grain_pos = floor(grain_uv);
        let seed = fract(vec3<f32>(grain_pos.xyx)*vec3<f32>(0.1031,0.1030,0.0973));
        let h = seed + dot(seed,seed.yzx+vec3<f32>(33.33));
        let rng = fract((h.xxy+h.yzz)*h.zyx);
        let grain_delta = fract(grain_uv) - (0.25+0.5*rng.xy);
        let kernel = exp(-14.0*dot(grain_delta,grain_delta));
        let sparkle = smoothstep(0.969,0.999,rng.z);
        let rough = kernel * (rng.z-0.5 + 1.15*sparkle);
        let filter_width = max(length(jx),length(jy))*pixel*263.0;
        let weight = rig.film.w * (1.0-smoothstep(0.48,1.28,filter_width));
        let plate = smoothstep(0.001,0.035,max(color.r,max(color.g,color.b)));
        color *= 1.0 + weight*rough*(0.31+0.78*plate);
        color += weight*sqrt(color)*kernel*sparkle*0.024*plate;
    }
    // Exposure is calibrated for the compositor: deep transmission shadows,
    // a long highlight shoulder, and local desaturation in the hottest caustic.
    let peak = max(color.r,max(color.g,color.b));
    color = mix(color, vec3<f32>(peak), (0.18-0.13*smoothstep(0.1,0.32,filtered_peak))*smoothstep(0.14,0.48,peak));
    color *= 1.82 * pow(max(color,vec3<f32>(0.00001))/0.072,vec3<f32>(0.46));
    return vec4<f32>(color,rig.excitation.z);
}

// Integrate the bright folds in linear light before the display tone curve.
// A narrow core resolves subpixel glints while a wider halo scatters a small
// part of their energy into the nearby glass.
@group(0) @binding(1) var film_image: texture_2d<f32>;
@group(0) @binding(2) var film_sampler: sampler;
fn diagonal_samples(uv: vec2<f32>, offset: vec2<f32>) -> vec3<f32> {
    let cross = vec2<f32>(offset.x,-offset.y);
    return 0.25 * (textureSample(film_image,film_sampler,uv+offset).rgb
                 + textureSample(film_image,film_sampler,uv-offset).rgb
                 + textureSample(film_image,film_sampler,uv+cross).rgb
                 + textureSample(film_image,film_sampler,uv-cross).rgb);
}
@fragment fn diffuse_fragment(in: Vertex) -> @location(0) vec4<f32> {
    let size = vec2<f32>(textureDimensions(film_image));
    let uv = in.position.xy/size;
    let center = textureSample(film_image,film_sampler,uv);
    let core = diagonal_samples(uv,vec2<f32>(0.72)/size);
    let halo = diagonal_samples(uv,vec2<f32>(1.85)/size);
    let soft = smoothstep(0.5,1.0,center.a);
    return vec4<f32>(mix(0.76*center.rgb+0.20*core+0.04*halo,0.18*center.rgb+0.46*core+0.36*halo,soft),1.0);
}

// A crest ejects a short fan of droplets. The launch parameters are stable
// for a given drop and instance, including when a hidden slot is restored.
fn spray_random(id: u32) -> f32 {
    var n = id * 747796405u + 2891336453u;
    n = ((n >> ((n >> 28u) + 4u)) ^ n) * 277803737u;
    return f32((n >> 22u) ^ n) * (1.0 / 4294967296.0);
}
struct SprayVertex {
    @builtin(position) position: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) radiance: vec3<f32>,
    @location(2) softness: f32,
};
@vertex fn spray_vertex(@builtin(vertex_index) vertex: u32, @builtin(instance_index) index: u32) -> SprayVertex {
    let source = rig.drops[index/SPRAY_COUNT];
    let id = index*8u + 14592u;
    let mass = spray_random(id);
    let speed = spray_random(id+1u);
    let stagger = spray_random(id+2u);
    let intensity = source.spray.x*(1.0+0.65*source.flight.w);
    let fraction = clamp(f32(SPRAY_COUNT)*intensity - f32(index%SPRAY_COUNT),0.0,1.0);
    let clock = source.shape.w * (3.0/6.2831853);
    let age = fract(clock - PACKET_START - source.flight.y - 0.0958*stagger);
    let lifetime = 0.327 + 0.128*spray_random(id+3u) + 0.114*speed;
    if age >= lifetime || fraction <= 0.0 {
        return SprayVertex(vec4<f32>(2.0,2.0,0.0,1.0),vec2<f32>(0.0),vec3<f32>(0.0),0.0);
    }
    // Orthographic projection. Gravity acts along the optical axis and
    // affects the light, with linear drag in the plane of the film.
    let t = age/lifetime;
    let height = 4.0*t*(1.0-t);
    let lift = 0.12*height*lifetime*lifetime;
    let angle = source.spray.y + source.spray.z*(spray_random(id+4u)-0.5);
    let axis = vec2<f32>(cos(angle),sin(angle));
    let launch = source.spray.w*(0.405+0.91*speed)*(1.0+0.20*source.flight.w);
    let drag = 0.36+0.52*(1.0-mass);
    let decay = exp(-age*drag/0.45);
    let distance = launch*(1.0-decay)/(1.0-exp(-drag));
    let center = source.center_radius.xy + axis*distance;
    let exposure = source.flight.z/0.45;
    let smear = min(0.035,0.31*exposure*launch*drag*decay/(1.0-exp(-drag)));
    let pixel = 1.0/min(rig.viewport.x,rig.viewport.y);
    let radius = source.flight.x*(0.49+0.55*mass);
    let focus = smoothstep(0.2,0.68,t);
    let blur = 0.58*pixel+radius*(1.12*(1.0-focus)+0.0083*focus);
    let half_size = vec2<f32>(radius+smear,radius) + blur;
    let energy = radius*radius/(half_size.x*half_size.y);
    let corner = vec2<f32>(select(-1.0,1.0,vertex==1u || vertex==4u || vertex==5u),
                           select(-1.0,1.0,vertex==2u || vertex==3u || vertex==5u));
    let local = corner*half_size*1.6;
    let pos = center + axis*local.x + vec2<f32>(-axis.y,axis.x)*local.y;
    let ndc = pos/(rig.viewport.xy*pixel)*vec2<f32>(2.0,-2.0)+vec2<f32>(-1.0,1.0);
    // Each airborne bead samples the solid angle and color of the same
    // lamps as the water below. Highlights fade as the bead returns.
    var light = vec3<f32>(0.0);
    for (var j=0u; j<rig.counts.y; j++) {
        let lamp = rig.lights[j];
        let offset = lamp.center_spread.xy-center;
        let z = 0.14*lamp.aperture.z-lift;
        let area = lamp.center_spread.z*lamp.center_spread.z*lamp.optics.z;
        let solid_angle = area/(dot(offset,offset)+z*z+area);
        light += lamp.color.rgb*lamp.center_spread.w*solid_angle;
    }
    let flash = smoothstep(0.35,0.766,t)*(1.0-smoothstep(0.83,1.0,t));
    let glimmer = 0.073 + pow(spray_random(id+5u),3.0) + 1.75*speed*speed*speed*speed;
    let gain = 5.65*glimmer*flash*fraction*energy;
    let color = gain*light;
    let peak = max(color.r,max(color.g,color.b));
    let glint = mix(color,vec3<f32>(peak),0.80*smoothstep(0.32,0.96,peak));
    return SprayVertex(vec4<f32>(ndc,0.0,1.0),corner*1.6,glint,blur/half_size.y);
}
@fragment fn spray_fragment(in: SprayVertex) -> @location(0) vec4<f32> {
    let r = length(in.uv);
    let width = min(0.60,0.085+in.softness);
    let disc = 1.0-smoothstep(0.86-width,0.86+width,r);
    let halo = exp(-2.2*r*r);
    return vec4<f32>(in.radiance*(disc+0.12*halo),0.0);
}
