use crate::{
    Scene, SceneOutput,
    liquid_rig::{self, DESCRIPTOR, DROP_FIELDS, GLOBALS, LIGHT_FIELDS, SLOTS},
    targets::{ColorTarget, capped_size, output_format},
};
use bytemuck::{Pod, Zeroable};
use still_core::{
    AmbientFrame, AmbientSmoothing, FramePlan, PointerInput, Quality, SceneDescriptor,
    SceneModulation, SceneParameters, SmoothedSceneParameters, srgb_to_linear,
};
use still_renderer::wgpu::{self, util::DeviceExt};

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
struct Drop {
    geometry: [f32; 4],
    material: [f32; 4],
    optics: [f32; 4],
    waves: [f32; 4],
    film: [f32; 4],
    spray: [f32; 4],
    flight: [f32; 4],
}
#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
struct Light {
    geometry: [f32; 4],
    material: [f32; 4],
    optics: [f32; 4],
    pattern: [f32; 4],
    aperture: [f32; 4],
    grid: [f32; 4],
}
#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
struct Rig {
    viewport: [f32; 4],
    counts: [u32; 4],
    film: [f32; 4],
    excitation: [f32; 4],
    spectrum: [f32; 4],
    wave_history: [[f32; 4]; 8],
    pulse_phases: [[f32; 4]; SLOTS / 4],
    drops: [Drop; SLOTS],
    lights: [Light; SLOTS],
}

// A transient three-colour input can drive any number of lamps. Interpolate
// emitted light in linear space, keeping aperture, power and manual RGB intact.
#[derive(Default)]
struct LiquidPalette {
    input: Option<AmbientFrame>,
    current: Option<[[f32; 3]; SLOTS]>,
    smoothing: AmbientSmoothing,
}

impl LiquidPalette {
    fn apply(&mut self, lights: &mut [Light; SLOTS], frame: FramePlan) {
        if self.input.is_none() && self.current.is_none() {
            return;
        }
        let colors = self
            .input
            .map(|input| input.colors.map(|rgb| rgb.map(srgb_to_linear)));
        let target = std::array::from_fn(|i| {
            let [r, g, b, _] = lights[i].material;
            colors.map_or([r, g, b], |palette| palette[i % palette.len()])
        });
        // The first paint has no previous light to blend from.
        let current = self.current.get_or_insert(target);
        let mut settled = true;
        for ((light, rgb), desired) in lights.iter_mut().zip(current).zip(target) {
            for (value, goal) in rgb.iter_mut().zip(desired) {
                *value = AmbientSmoothing::approach_frame(
                    *value,
                    goal,
                    frame.display_dt.clamp(0.0, 0.1),
                    self.smoothing.color_seconds,
                    frame.animated,
                );
                settled &= (*value - goal).abs() < 0.00001;
            }
            light.material[..3].copy_from_slice(rgb);
        }
        if self.input.is_none() && settled {
            self.current = None;
        }
    }
}

// A crest reaches points farther from the contact line later. Keep the last
// second of excitation on a fixed clock, independent of presentation cadence.
#[derive(Default)]
struct WaveHistory {
    samples: [f32; 32],
    fraction: f32,
    last: f32,
}
impl WaveHistory {
    fn advance(&mut self, dt: f32, drive: f32) {
        let span = dt * 30.0;
        let mut next = 1.0 - self.fraction;
        while next <= span {
            self.samples.rotate_right(1);
            self.samples[0] = self.last + (drive - self.last) * (next / span);
            next += 1.0;
        }
        self.fraction = (self.fraction + span).fract();
        self.last = drive;
    }
}

// Keep independent phase integrals so editing a speed never repositions a crest.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct LiquidClocks {
    drops: [f64; SLOTS],
    lights: [f64; SLOTS],
    crests: [f64; SLOTS],
    groups: [f64; SLOTS],
}

fn rig(
    values: &SceneParameters,
    size: [u32; 2],
    clocks: &mut LiquidClocks,
    dt: f32,
    seed: u64,
    input: SceneModulation,
    waves: &WaveHistory,
) -> Rig {
    let p = values.as_slice();
    let [width, height] = size.map(|v| v as f32);
    let unit = width.min(height);
    let phase = f64::from(crate::seed::seed_phase(seed)) * std::f64::consts::TAU;
    let (drops, lights) = p[GLOBALS..].split_at(SLOTS * DROP_FIELDS);
    let (drop_slots, _) = drops.as_chunks::<DROP_FIELDS>();
    let (light_slots, _) = lights.as_chunks::<LIGHT_FIELDS>();
    let mut pulse_phases = [0.; SLOTS];
    let drops = std::array::from_fn(|i| {
        let [
            x,
            y,
            radius,
            stretch,
            tilt,
            shape,
            drift,
            response,
            speed,
            contour,
            wake,
            spacing,
            propagation,
            diagonal,
            pulse,
            immersion,
            reach,
            group_speed,
            pulse_phase,
            spray,
            direction,
            fan,
            range,
            bead,
            delay,
        ] = drop_slots[i];
        pulse_phases[i] = pulse_phase.to_radians();
        let phase_step = f64::from(dt * p[2] * speed) * (0.34 + 0.031 * i as f64);
        let crest_step = phase_step * f64::from(propagation);
        clocks.drops[i] += phase_step;
        clocks.crests[i] += crest_step;
        clocks.groups[i] += crest_step * f64::from(group_speed);
        let offset = phase + i as f64 * 2.4;
        let t = clocks.drops[i] + offset;
        let crest = (clocks.crests[i] + offset).rem_euclid(std::f64::consts::TAU);
        let group = (clocks.groups[i] + offset).rem_euclid(std::f64::consts::TAU) as f32;
        let travel = drift * (0.062 + input.motion * response * 0.095);
        let flow = (shape + input.turbulence * response * 0.65).min(1.5);
        let angle = tilt.to_radians() + (t * 0.63).sin() as f32 * flow * 0.20;
        Drop {
            geometry: [
                x * width / unit + t.sin() as f32 * travel,
                y * height / unit + (t * 0.81).cos() as f32 * travel,
                radius * (1.0 + input.turbulence * response * 0.13),
                stretch,
            ],
            film: [immersion, reach, group, group_speed],
            spray: [spray, direction.to_radians(), fan.to_radians(), range],
            flight: [
                bead,
                delay / 360.0,
                (phase_step * 3.0 / std::f64::consts::TAU) as f32,
                input.turbulence * response,
            ],
            optics: [contour, response, diagonal, pulse],
            waves: [wake, spacing, crest_step as f32, crest as f32],
            material: [
                angle.cos(),
                angle.sin(),
                flow * 0.62,
                (t % std::f64::consts::TAU) as f32,
            ],
        }
    });
    let lights = std::array::from_fn(|i| {
        let [
            x,
            y,
            spread,
            power,
            red,
            green,
            blue,
            drift,
            response,
            speed,
            aperture_width,
            tilt,
            diffusion,
            opening,
            pinholes,
            split,
            oval,
            sweep,
            lamp_height,
            flag,
            sections,
            gap,
        ] = light_slots[i];
        let step = f64::from(dt * p[2] * speed) * (0.23 + i as f64 * 0.026);
        clocks.lights[i] += step;
        let t = clocks.lights[i] + phase + i as f64 * 2.1;
        let travel = drift * (0.095 + input.motion * response * 0.16);
        let (sin, cos) = tilt.to_radians().sin_cos();
        // Sweep across the narrow axis. Integrate the same phase as drift so
        // changes of tempo or rate preserve the position of the moving beam.
        let amplitude = sweep * (1.0 + input.motion * response);
        let offset = -amplitude * (8.0 * t).sin() as f32;
        let displacement = offset + amplitude * (8.0 * (t - step)).sin() as f32;
        Light {
            grid: [sections.round(), gap, 0., 0.],
            aperture: [oval, displacement.abs(), lamp_height, flag],
            pattern: [
                pinholes,
                -(4.0 * t).sin() as f32,
                (drift * 2.0).min(1.0),
                split,
            ],
            geometry: [
                x * width / unit + t.cos() as f32 * travel - sin * offset,
                y * height / unit + (t * 1.17).sin() as f32 * travel + cos * offset,
                spread,
                power * (1.0 + input.light * response * 1.4),
            ],
            optics: [cos, sin, aperture_width, diffusion],
            material: [
                srgb_to_linear(red),
                srgb_to_linear(green),
                srgb_to_linear(blue),
                opening,
            ],
        }
    });
    Rig {
        viewport: [width, height, p[3], p[4]],
        wave_history: bytemuck::cast(waves.samples),
        pulse_phases: bytemuck::cast(pulse_phases),
        film: [p[5], p[6], p[7], p[9]],
        excitation: [waves.fraction, input.turbulence, p[8], p[10]],
        spectrum: [p[11], 0., 0., 0.],
        counts: [p[0].round() as u32, p[1].round() as u32, 0, 0],
        drops,
        lights,
    }
}

// Integrate linear light between display updates. The first sample after
// presentation always clears the attachment to avoid trails.
fn exposure_history(pending: &mut bool, frame: FramePlan) -> f32 {
    let accumulate = *pending && frame.animated && frame.display_dt > 0.0;
    *pending = frame.intermediate && frame.animated;
    if accumulate {
        (-frame.display_dt / 0.006).exp().min(0.75)
    } else {
        0.0
    }
}

// Keep the instance stride in sync with SPRAY_COUNT in liquid.wgsl.
const SPRAY_COUNT: u32 = 32;

#[derive(Clone, Copy, PartialEq)]
enum FilmPass {
    Field,
    Optics,
    Diffusion,
}

struct FilmTargets {
    field: ColorTarget,
    optics: wgpu::BindGroup,
    surface: ColorTarget,
    sampling: wgpu::BindGroup,
    image: ColorTarget,
}

pub(crate) struct LiquidScene {
    uniform_buffer: wgpu::Buffer,
    bind_group: wgpu::BindGroup,
    geometry: wgpu::RenderPipeline,
    pipeline: wgpu::RenderPipeline,
    spray: wgpu::RenderPipeline,
    diffusion: wgpu::RenderPipeline,
    sampler: wgpu::Sampler,
    target: Option<FilmTargets>,
    output_generation: u64,
    output_format: wgpu::TextureFormat,
    quality: Quality,
    seed: u64,
    clocks: LiquidClocks,
    parameters: SmoothedSceneParameters,
    modulation: Option<SceneModulation>,
    palette: LiquidPalette,
    reaction: [f32; 3],
    waves: WaveHistory,
    has_intermediate: bool,
}
impl LiquidScene {
    pub fn new(
        device: &wgpu::Device,
        adapter: &wgpu::Adapter,
        quality: Quality,
        seed: u64,
    ) -> Self {
        let uniform_buffer = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("Liquid uniforms"),
            contents: bytemuck::bytes_of(&Rig::zeroed()),
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        });
        let uniforms = wgpu::BindGroupLayoutEntry {
            binding: 0,
            visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
            ty: wgpu::BindingType::Buffer {
                ty: wgpu::BufferBindingType::Uniform,
                has_dynamic_offset: false,
                min_binding_size: None,
            },
            count: None,
        };
        let bind_group_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("Liquid bind group layout"),
            entries: &[uniforms],
        });
        let optics_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("Liquid field sampling"),
            entries: &[
                uniforms,
                wgpu::BindGroupLayoutEntry {
                    binding: 3,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: false },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
            ],
        });
        let optics_pipeline_layout =
            device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some("Liquid optics pipeline layout"),
                bind_group_layouts: &[&optics_layout],
                push_constant_ranges: &[],
            });
        let bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("Liquid bind group"),
            layout: &bind_group_layout,
            entries: &[wgpu::BindGroupEntry {
                binding: 0,
                resource: uniform_buffer.as_entire_binding(),
            }],
        });
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("Liquid shader"),
            source: wgpu::ShaderSource::Wgsl(include_str!("liquid.wgsl").into()),
        });
        let output_format = output_format(adapter);
        let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("Liquid pipeline layout"),
            bind_group_layouts: &[&bind_group_layout],
            push_constant_ranges: &[],
        });
        let make_pipeline = |label, layout, vertex, fragment, format, blend| {
            device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some(label),
                layout,
                vertex: wgpu::VertexState {
                    module: &module,
                    entry_point: vertex,
                    compilation_options: Default::default(),
                    buffers: &[],
                },
                fragment: Some(wgpu::FragmentState {
                    module: &module,
                    entry_point: fragment,
                    compilation_options: Default::default(),
                    targets: &[Some(wgpu::ColorTargetState {
                        format,
                        blend,
                        write_mask: wgpu::ColorWrites::ALL,
                    })],
                }),
                primitive: wgpu::PrimitiveState::default(),
                depth_stencil: None,
                multisample: wgpu::MultisampleState::default(),
                multiview: None,
            })
        };
        let geometry = make_pipeline(
            "Liquid height field",
            Some(&pipeline_layout),
            "fullscreen_vertex",
            "field_fragment",
            wgpu::TextureFormat::Rgba32Float,
            None,
        );
        let pipeline = make_pipeline(
            "Liquid pipeline",
            Some(&optics_pipeline_layout),
            "fullscreen_vertex",
            "liquid_fragment",
            output_format,
            None,
        );
        let spray = make_pipeline(
            "Liquid spray",
            Some(&pipeline_layout),
            "spray_vertex",
            "spray_fragment",
            output_format,
            Some(wgpu::BlendState {
                color: wgpu::BlendComponent {
                    src_factor: wgpu::BlendFactor::One,
                    dst_factor: wgpu::BlendFactor::One,
                    operation: wgpu::BlendOperation::Add,
                },
                // Preserve the film's local diffusion setting.
                alpha: wgpu::BlendComponent {
                    src_factor: wgpu::BlendFactor::Zero,
                    dst_factor: wgpu::BlendFactor::One,
                    operation: wgpu::BlendOperation::Add,
                },
            }),
        );
        let accumulation = wgpu::BlendState {
            color: wgpu::BlendComponent {
                src_factor: wgpu::BlendFactor::OneMinusConstant,
                dst_factor: wgpu::BlendFactor::Constant,
                operation: wgpu::BlendOperation::Add,
            },
            alpha: wgpu::BlendComponent::REPLACE,
        };
        let diffusion = make_pipeline(
            "Liquid optical diffusion",
            None,
            "fullscreen_vertex",
            "diffuse_fragment",
            output_format,
            Some(accumulation),
        );
        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("Liquid optical sampler"),
            min_filter: wgpu::FilterMode::Linear,
            mag_filter: wgpu::FilterMode::Linear,
            ..Default::default()
        });
        Self {
            uniform_buffer,
            bind_group,
            geometry,
            pipeline,
            spray,
            diffusion,
            sampler,
            target: None,
            output_generation: 0,
            output_format,
            quality,
            seed,
            clocks: LiquidClocks::default(),
            parameters: SmoothedSceneParameters::new(
                liquid_rig::content("builtin.afterglow")
                    .expect("registered liquid preset")
                    .1,
            ),
            modulation: None,
            palette: LiquidPalette::default(),
            reaction: [0.; 3],
            waves: WaveHistory::default(),
            has_intermediate: false,
        }
    }
}
impl Scene for LiquidScene {
    fn descriptor(&self) -> &'static SceneDescriptor {
        &DESCRIPTOR
    }
    fn set_parameter(&mut self, id: &str, value: f32) -> Option<f32> {
        self.parameters.set_target(&DESCRIPTOR, id, value)
    }
    fn set_parameters(&mut self, values: SceneParameters) {
        self.parameters.snap(values);
    }
    fn set_ambient_input(&mut self, input: Option<AmbientFrame>) {
        self.palette.input = input;
    }
    fn set_ambient_smoothing(&mut self, settings: AmbientSmoothing) {
        self.palette.smoothing = settings;
    }
    fn set_modulation(&mut self, input: Option<SceneModulation>) {
        self.modulation = input.and_then(SceneModulation::validated);
        if self.modulation.is_none() {
            self.waves = WaveHistory::default();
            self.has_intermediate = false;
        }
    }
    fn set_quality(&mut self, quality: Quality) {
        if self.quality != quality {
            self.quality = quality;
            self.release_gpu();
        }
    }
    fn prepare(&mut self, device: &wgpu::Device, viewport: [u32; 2]) {
        let budget = match self.quality {
            Quality::Eco => 0.55,
            Quality::High => 2.0,
            _ => 1.05,
        };
        let Some(size) = capped_size(viewport, budget) else {
            self.release_gpu();
            return;
        };
        if self.target.as_ref().is_some_and(|t| t.surface.size == size) {
            return;
        }
        self.has_intermediate = false;
        // Keep the derivative stencil valid even when a drop crosses the viewport.
        let limit = device.limits().max_texture_dimension_2d;
        let field_size = size.map(|n| n + 2 * ((limit - n) / 2).min(3));
        let field = ColorTarget::new(
            device,
            field_size,
            wgpu::TextureFormat::Rgba32Float,
            "Liquid field",
        );
        let optics = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("Liquid field sampling"),
            layout: &self.pipeline.get_bind_group_layout(0),
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: self.uniform_buffer.as_entire_binding(),
                },
                wgpu::BindGroupEntry {
                    binding: 3,
                    resource: wgpu::BindingResource::TextureView(&field.view),
                },
            ],
        });
        let surface = ColorTarget::new(device, size, self.output_format, "Liquid surface");
        let sampling = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("Liquid optical sampling"),
            layout: &self.diffusion.get_bind_group_layout(0),
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::TextureView(&surface.view),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: wgpu::BindingResource::Sampler(&self.sampler),
                },
            ],
        });
        self.target = Some(FilmTargets {
            field,
            optics,
            surface,
            sampling,
            image: ColorTarget::new(device, size, self.output_format, "Liquid image"),
        });
        self.output_generation = self.output_generation.wrapping_add(1);
    }
    fn encode<'a>(
        &'a mut self,
        queue: &wgpu::Queue,
        encoder: &mut wgpu::CommandEncoder,
        frame: FramePlan,
        _pointer: PointerInput,
    ) -> Option<SceneOutput<'a>> {
        let target = self.target.as_ref()?;
        let dt = frame.display_dt.clamp(0.0, 0.1);
        self.parameters.advance(&DESCRIPTOR, dt);
        let values = self.parameters.current();
        self.reaction = crate::scene::presented_reaction(
            self.modulation,
            self.reaction,
            frame,
            self.palette.smoothing.release_seconds,
        );
        let [motion, turbulence, light] = self.reaction;
        let input = SceneModulation {
            motion,
            turbulence,
            light,
            ..Default::default()
        };
        // Only active controls excite new waves. A visual fade after pause
        // must never repopulate the cleared wave history.
        if self.modulation.is_some() {
            self.waves.advance(dt, turbulence);
        }
        let mut uniforms = rig(
            values,
            target.surface.size,
            &mut self.clocks,
            dt,
            self.seed,
            input,
            &self.waves,
        );
        self.palette.apply(&mut uniforms.lights, frame);
        uniforms.counts[2] = (target.field.size[0] - target.surface.size[0]) / 2;
        uniforms.counts[3] = (target.field.size[1] - target.surface.size[1]) / 2;
        queue.write_buffer(&self.uniform_buffer, 0, bytemuck::bytes_of(&uniforms));
        let history = exposure_history(&mut self.has_intermediate, frame);
        for (label, output, pipeline, bindings, stage) in [
            (
                "Liquid field",
                &target.field.view,
                &self.geometry,
                &self.bind_group,
                FilmPass::Field,
            ),
            (
                "Liquid optics",
                &target.surface.view,
                &self.pipeline,
                &target.optics,
                FilmPass::Optics,
            ),
            (
                "Liquid diffusion",
                &target.image.view,
                &self.diffusion,
                &target.sampling,
                FilmPass::Diffusion,
            ),
        ] {
            let diffuse = stage == FilmPass::Diffusion;
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some(label),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: output,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: if diffuse && history > 0.0 {
                            wgpu::LoadOp::Load
                        } else {
                            wgpu::LoadOp::Clear(wgpu::Color::BLACK)
                        },
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            pass.set_pipeline(pipeline);
            if diffuse {
                let w = f64::from(history);
                pass.set_blend_constant(wgpu::Color {
                    r: w,
                    g: w,
                    b: w,
                    a: 1.0,
                });
            }
            pass.set_bind_group(0, bindings, &[]);
            pass.draw(0..3, 0..1);
            // The beads share the film's exposure and diffusion. No extra
            // render pass or full-screen sampling is needed for spray.
            if stage == FilmPass::Optics && uniforms.counts[1] > 0 {
                let mut bound = false;
                for i in 0..uniforms.counts[0] {
                    if uniforms.drops[i as usize].spray[0] < 0.0001 {
                        continue;
                    }
                    if !bound {
                        pass.set_pipeline(&self.spray);
                        pass.set_bind_group(0, &self.bind_group, &[]);
                        bound = true;
                    }
                    pass.draw(0..6, i * SPRAY_COUNT..(i + 1) * SPRAY_COUNT);
                }
            }
        }
        Some(SceneOutput {
            source_key: 0x11A0_0000_0000_0000 | self.output_generation,
            view: &target.image.view,
        })
    }

    fn suspend(&mut self) {
        self.has_intermediate = false;
    }

    fn release_gpu(&mut self) {
        if self.target.take().is_some() {
            self.output_generation = self.output_generation.wrapping_add(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn transient_light_seeds_all_slots_blends_and_releases_without_editing_the_rig() {
        let colors = [[0.7, 0.1, 0.2], [0.2, 0.9, 0.3], [0.1, 0.2, 1.0]];
        let mut palette = LiquidPalette {
            input: AmbientFrame::validated(colors, 0.),
            ..Default::default()
        };
        let mut manual = [Light::zeroed(); SLOTS];
        for lamp in &mut manual {
            lamp.material = [0.1, 0.2, 0.3, 0.4];
        }
        let mut lights = manual;
        let frame = FramePlan {
            animated: true,
            display_dt: 1. / 60.,
            ..Default::default()
        };
        palette.apply(&mut lights, frame);
        for (i, lamp) in lights.iter().enumerate() {
            assert_eq!(lamp.material[..3], colors[i % 3].map(srgb_to_linear));
            assert_eq!(lamp.material[3], 0.4);
        }
        let first = lights[0].material[0];
        palette.input = AmbientFrame::validated([[0.; 3]; 3], 0.);
        palette.apply(&mut lights, frame);
        assert!(lights[0].material[0] > 0. && lights[0].material[0] < first);
        palette.apply(&mut lights, FramePlan::default());
        assert_eq!(lights[0].material, [0., 0., 0., 0.4]);
        palette.input = None;
        lights = manual;
        palette.apply(&mut lights, FramePlan::default());
        assert!(palette.current.is_none());
        assert_eq!(lights[0].material, manual[0].material);
    }

    #[test]
    fn liquid_shader_matches_the_uniform_layout() {
        let module = naga::front::wgsl::parse_str(include_str!("liquid.wgsl")).unwrap();
        naga::valid::Validator::new(
            naga::valid::ValidationFlags::all(),
            naga::valid::Capabilities::all(),
        )
        .validate(&module)
        .unwrap();
        for (name, size) in [
            ("Drop", size_of::<Drop>()),
            ("Light", size_of::<Light>()),
            ("Rig", size_of::<Rig>()),
        ] {
            let (_, ty) = module
                .types
                .iter()
                .find(|(_, ty)| ty.name.as_deref() == Some(name))
                .unwrap();
            let naga::TypeInner::Struct { span, .. } = ty.inner else {
                panic!("{name} must be a struct")
            };
            assert_eq!(span as usize, size, "{name}");
        }
    }

    #[test]
    fn wave_speed_can_stop_and_reverse_without_resetting_the_drop() {
        let (_, mut values) = liquid_rig::content("builtin.afterglow").unwrap();
        let mut clocks = LiquidClocks::default();
        let mut sample = |speed, dt| {
            values
                .set(&DESCRIPTOR, "liquid.drop1.propagation", speed)
                .unwrap();
            rig(
                &values,
                [1280, 720],
                &mut clocks,
                dt,
                17,
                SceneModulation::default(),
                &WaveHistory::default(),
            )
            .drops[0]
        };
        let initial = sample(1.25, 0.0);
        let forward = sample(1.25, 0.02);
        let held = sample(0.0, 0.02);
        let reverse = sample(-1.25, 0.02);
        assert!(forward.waves[2] > 0.0);
        assert_eq!(held.waves[2], 0.0);
        assert_eq!(forward.waves[3], held.waves[3]);
        assert_ne!(forward.material[3], held.material[3]);
        assert_eq!(reverse.waves[2], -forward.waves[2]);
        assert_eq!(initial.waves[3], reverse.waves[3]);
        assert_ne!(initial.geometry, reverse.geometry);
    }

    #[test]
    fn group_speed_moves_the_envelope_independently_of_the_crests() {
        let mut values = SceneParameters::defaults(&DESCRIPTOR);
        let mut clocks = LiquidClocks::default();
        let mut sample = |group, speed, dt| {
            values
                .set(&DESCRIPTOR, "liquid.drop1.group", group)
                .unwrap();
            values
                .set(&DESCRIPTOR, "liquid.drop1.propagation", speed)
                .unwrap();
            rig(
                &values,
                [1280, 720],
                &mut clocks,
                dt,
                17,
                SceneModulation::default(),
                &WaveHistory::default(),
            )
            .drops[0]
        };
        let start = sample(1.0, 1.0, 0.02);
        assert_eq!(start.film[2], start.waves[3]);
        let stationary = sample(0.0, 1.0, 0.02);
        assert_eq!(stationary.film[2], start.film[2]);
        assert_ne!(stationary.waves[3], start.waves[3]);
        let slower = sample(0.5, 1.0, 0.02);
        assert!(
            ((slower.film[2] - stationary.film[2]) * 2.0 - (slower.waves[3] - stationary.waves[3]))
                .abs()
                < 1e-6
        );
        let held = sample(2.0, 0.0, 0.02);
        assert_eq!(held.film[2], slower.film[2]);
        assert_eq!(
            held.waves,
            [slower.waves[0], slower.waves[1], 0.0, slower.waves[3]]
        );
        let reverse = sample(0.5, -1.0, 0.02);
        assert_eq!(reverse.film[2], stationary.film[2]);
        assert_eq!(reverse.waves[3], stationary.waves[3]);
    }

    #[test]
    fn pulse_offsets_round_trip_across_all_slots_and_default_to_zero() {
        let mut values = SceneParameters::defaults(&DESCRIPTOR);
        for i in 1..=SLOTS {
            values
                .set(
                    &DESCRIPTOR,
                    &format!("liquid.drop{i}.phase"),
                    i as f32 * 40.0 - 180.0,
                )
                .unwrap();
            values
                .set(
                    &DESCRIPTOR,
                    &format!("liquid.drop{i}.group"),
                    i as f32 * 0.25,
                )
                .unwrap();
        }
        let mut saved = values.to_persisted(&DESCRIPTOR);
        saved.remove("liquid.drop2.phase");
        saved.remove("liquid.drop2.group");
        let frame = rig(
            &SceneParameters::from_persisted(&DESCRIPTOR, &saved),
            [768, 432],
            &mut LiquidClocks::default(),
            1.0 / 60.0,
            1,
            SceneModulation::default(),
            &WaveHistory::default(),
        );
        for (i, phase) in frame.pulse_phases.as_flattened().iter().enumerate() {
            let slot = (i + 1) as f32;
            if i == 1 {
                assert_eq!(*phase, 0.0);
                assert_eq!(frame.drops[i].film[3], 1.0);
                assert_eq!(frame.drops[i].film[2], frame.drops[i].waves[3]);
            } else {
                assert_eq!(*phase, (slot * 40.0 - 180.0).to_radians());
                assert_eq!(frame.drops[i].film[3], slot * 0.25);
            }
        }
    }

    #[test]
    fn spray_follows_each_drop_and_defaults_off_for_older_presets() {
        let (_, mut values) = liquid_rig::content("builtin.tidepool").unwrap();
        for (field, value) in [
            ("spray", 0.83),
            ("direction", -90.0),
            ("fan", 360.0),
            ("range", 0.75),
            ("bead", 0.011),
            ("delay", 90.0),
            ("response", 0.0),
        ] {
            values
                .set(&DESCRIPTOR, &format!("liquid.drop8.{field}"), value)
                .unwrap();
        }
        let mut saved = values.to_persisted(&DESCRIPTOR);
        let sample = |params: &SceneParameters| {
            rig(
                params,
                [800, 600],
                &mut LiquidClocks::default(),
                1.0 / 60.0,
                11,
                SceneModulation {
                    turbulence: 1.0,
                    ..Default::default()
                },
                &WaveHistory::default(),
            )
        };
        let mut restored = SceneParameters::from_persisted(&DESCRIPTOR, &saved);
        assert_eq!(sample(&restored).counts[0], 1);
        restored.set(&DESCRIPTOR, "liquid.drops", 8.0).unwrap();
        let frame = sample(&restored);
        let eighth = frame.drops[7];
        assert_eq!(
            eighth.spray,
            [
                0.83,
                -std::f32::consts::FRAC_PI_2,
                std::f32::consts::TAU,
                0.75
            ]
        );
        assert_eq!(eighth.flight[..2], [0.011, 0.25]);
        assert_eq!(eighth.flight[3], 0.0);
        assert!(frame.drops[0].flight[3] > 0.0);
        assert!(eighth.flight[2] > 0.0);
        restored.set(&DESCRIPTOR, "liquid.drop8.rate", 0.0).unwrap();
        assert_eq!(sample(&restored).drops[7].flight[2], 0.0);
        saved.remove("liquid.drop8.spray");
        saved.remove("liquid.drop1.spray");
        let older = SceneParameters::from_persisted(&DESCRIPTOR, &saved);
        assert!(sample(&older).drops.iter().all(|d| d.spray[0] == 0.0));
    }

    #[test]
    fn edge_wave_settings_survive_hidden_slots_and_old_profiles_are_quiet() {
        let (_, mut values) = liquid_rig::content("builtin.tidepool").unwrap();
        values.set(&DESCRIPTOR, "liquid.grain", 0.74).unwrap();
        values.set(&DESCRIPTOR, "liquid.drop6.wake", 0.86).unwrap();
        values
            .set(&DESCRIPTOR, "liquid.drop6.spacing", 0.14)
            .unwrap();
        values
            .set(&DESCRIPTOR, "liquid.drop6.propagation", -1.5)
            .unwrap();
        let mut saved = values.to_persisted(&DESCRIPTOR);
        let sample = |values: &SceneParameters| {
            rig(
                values,
                [768, 432],
                &mut LiquidClocks::default(),
                1.0 / 60.0,
                17,
                SceneModulation::default(),
                &WaveHistory::default(),
            )
        };
        let frame = sample(&SceneParameters::from_persisted(&DESCRIPTOR, &saved));
        assert_eq!(frame.counts[0], 1);
        assert_eq!(frame.film[3], 0.74);
        assert_eq!(frame.drops[5].waves[..2], [0.86, 0.14]);
        assert!(frame.drops[5].waves[2] < 0.0);
        for id in [
            "liquid.grain",
            "liquid.drop6.wake",
            "liquid.drop6.spacing",
            "liquid.drop6.propagation",
        ] {
            saved.remove(id);
        }
        let legacy = sample(&SceneParameters::from_persisted(&DESCRIPTOR, &saved));
        assert_eq!(legacy.film[3], 0.0);
        assert_eq!(legacy.drops[5].waves[0], 0.0);
        assert!(legacy.drops[5].waves[1] > 0.0);
        assert!(legacy.drops[5].waves[2] > 0.0);
        assert_eq!(legacy.lights[0].geometry, frame.lights[0].geometry);
    }

    #[test]
    fn plate_and_object_controls_round_trip_without_changing_legacy_geometry() {
        let (_, mut values) = liquid_rig::content("builtin.tidepool").unwrap();
        let edits = [
            ("liquid.mirror", 0.78),
            ("liquid.dispersion", 0.56),
            ("liquid.drop8.diagonal", 1.3),
            ("liquid.drop8.pulse", 0.82),
            ("liquid.light8.height", 1.6),
            ("liquid.light8.flag", 0.5),
        ];
        for (key, value) in edits {
            values.set(&DESCRIPTOR, key, value).unwrap();
        }
        let mut saved = values.to_persisted(&DESCRIPTOR);
        let read = |profile: &_| {
            rig(
                &SceneParameters::from_persisted(&DESCRIPTOR, profile),
                [1280, 720],
                &mut LiquidClocks::default(),
                0.016,
                23,
                SceneModulation::default(),
                &WaveHistory::default(),
            )
        };
        let edited = read(&saved);
        assert_eq!(edited.excitation[3], 0.78);
        assert_eq!(edited.spectrum[0], 0.56);
        assert_eq!(edited.drops[7].optics[2..], [1.3, 0.82]);
        assert_eq!(edited.lights[7].aperture[2..], [1.6, 0.5]);
        for (key, _) in edits {
            saved.remove(key);
        }
        let original = read(&saved);
        assert_eq!(original.excitation[3], 0.0);
        assert_eq!(original.spectrum[0], 0.0);
        assert_eq!(original.drops[7].optics[2..], [1.0, 0.0]);
        assert_eq!(original.lights[7].aperture[2..], [1.0, 0.0]);
        assert_eq!(original.drops[7].geometry, edited.drops[7].geometry);
        assert_eq!(original.lights[7].geometry, edited.lights[7].geometry);
        assert_eq!(original.drops[0].optics, edited.drops[0].optics);
        assert_eq!(original.lights[0].aperture, edited.lights[0].aperture);
    }

    #[test]
    fn immersed_sources_and_panel_masks_persist_per_slot() {
        let mut values = SceneParameters::defaults(&DESCRIPTOR);
        for (key, value) in [
            ("liquid.drop8.immersion", 0.84),
            ("liquid.drop8.reach", 1.33),
            ("liquid.light8.sections", 9.75),
            ("liquid.light8.gap", 0.47),
        ] {
            values.set(&DESCRIPTOR, key, value).unwrap();
        }
        let mut saved = values.to_persisted(&DESCRIPTOR);
        for key in [
            "drop1.immersion",
            "drop1.reach",
            "light1.sections",
            "light1.gap",
        ] {
            saved.remove(&format!("liquid.{key}"));
        }
        let frame = rig(
            &SceneParameters::from_persisted(&DESCRIPTOR, &saved),
            [720, 1280],
            &mut LiquidClocks::default(),
            0.0,
            1,
            SceneModulation::default(),
            &WaveHistory::default(),
        );
        assert_eq!(frame.drops[0].film[..2], [0.0, 0.7]);
        assert_eq!(frame.lights[0].grid[..2], [1.0, 0.23]);
        assert_eq!(frame.drops[7].film[..2], [0.84, 1.33]);
        assert_eq!(frame.lights[7].grid[..2], [10.0, 0.47]);
    }

    #[test]
    fn lamp_profiles_round_trip_independently_and_default_to_a_single_beam() {
        let mut values = SceneParameters::defaults(&DESCRIPTOR);
        for i in 1..=SLOTS {
            let prefix = format!("liquid.light{i}");
            values
                .set(
                    &DESCRIPTOR,
                    &format!("{prefix}.split"),
                    i as f32 / SLOTS as f32,
                )
                .unwrap();
            values
                .set(&DESCRIPTOR, &format!("{prefix}.pinholes"), i as f32 / 12.0)
                .unwrap();
            values
                .set(&DESCRIPTOR, &format!("{prefix}.oval"), i as f32 / 8.0)
                .unwrap();
        }
        let mut saved = values.to_persisted(&DESCRIPTOR);
        saved.remove("liquid.light3.split");
        saved.remove("liquid.light3.oval");
        let restored = SceneParameters::from_persisted(&DESCRIPTOR, &saved);
        let frame = rig(
            &restored,
            [1024, 576],
            &mut LiquidClocks::default(),
            0.0,
            0,
            SceneModulation::default(),
            &WaveHistory::default(),
        );
        for (slot, light) in frame.lights.iter().enumerate() {
            let i = slot + 1;
            assert_eq!(light.pattern[0], i as f32 / 12.0);
            assert_eq!(
                light.pattern[3],
                if i == 3 { 0.0 } else { i as f32 / SLOTS as f32 }
            );
            assert_eq!(light.aperture[0], if i == 3 { 0.0 } else { i as f32 / 8.0 });
        }
    }

    #[test]
    fn lamp_sweep_follows_the_short_axis_and_is_independent_of_cadence() {
        let mut values = SceneParameters::defaults(&DESCRIPTOR);
        for (key, value) in [
            ("x", 0.5),
            ("y", 0.5),
            ("drift", 0.0),
            ("angle", 90.0),
            ("response", 1.0),
            ("sweep", -0.12),
        ] {
            values
                .set(&DESCRIPTOR, &format!("liquid.light1.{key}"), value)
                .unwrap();
        }
        let saved = values.to_persisted(&DESCRIPTOR);
        let run = |hz: usize, motion: f32, values: &SceneParameters| {
            let mut clocks = LiquidClocks::default();
            let mut sample = Light::zeroed();
            for _ in 0..hz {
                sample = rig(
                    values,
                    [1200, 600],
                    &mut clocks,
                    1.0 / hz as f32,
                    4,
                    SceneModulation {
                        motion,
                        ..Default::default()
                    },
                    &WaveHistory::default(),
                )
                .lights[0];
            }
            sample
        };
        let restored = SceneParameters::from_persisted(&DESCRIPTOR, &saved);
        let manual = run(30, 0.0, &restored);
        let fast = run(240, 0.0, &restored);
        let driven = run(60, 1.0, &restored);
        assert!(manual.aperture[1] > fast.aperture[1]);
        assert!((manual.geometry[0] - fast.geometry[0]).abs() < 1e-5);
        assert!((manual.geometry[1] - 0.5).abs() < 1e-6);
        assert!((manual.geometry[0] - 1.0).abs() > 0.001);
        assert!((driven.geometry[0] - 1.0 - 2.0 * (manual.geometry[0] - 1.0)).abs() < 1e-5);
        values.set(&DESCRIPTOR, "liquid.light1.rate", 0.0);
        assert_eq!(run(60, 0.0, &values).aperture[1], 0.0);
        let mut legacy = saved;
        legacy.remove("liquid.light1.sweep");
        let fixed = SceneParameters::from_persisted(&DESCRIPTOR, &legacy);
        assert_eq!(run(60, 1.0, &fixed).geometry[0], 1.0);
    }

    #[test]
    fn exposure_ends_at_presentation_and_static_paints_skip_history() {
        let mut pending = false;
        let sample = FramePlan {
            animated: true,
            intermediate: true,
            display_dt: 0.001,
            ..Default::default()
        };
        let output = FramePlan {
            intermediate: false,
            display_dt: 0.006,
            ..sample
        };
        assert_eq!(exposure_history(&mut pending, sample), 0.0);
        assert_eq!(exposure_history(&mut pending, sample), 0.75);
        assert!((exposure_history(&mut pending, output) - (-1_f32).exp()).abs() < 1e-6);
        assert_eq!(exposure_history(&mut pending, output), 0.0);
        assert_eq!(exposure_history(&mut pending, sample), 0.0);
        assert_eq!(exposure_history(&mut pending, FramePlan::default()), 0.0);
        assert!(!pending);
    }

    #[test]
    fn excitation_propagates_on_a_fixed_clock() {
        let run = |hz: usize| {
            let mut history = WaveHistory::default();
            for frame in 1..=hz {
                history.advance(1.0 / hz as f32, frame as f32 / hz as f32);
            }
            history.samples
        };
        let sixty = run(60);
        let one_twenty = run(120);
        for i in 0..30 {
            assert!((sixty[i] - (1.0 - i as f32 / 30.0)).abs() < 0.0001);
            assert!((sixty[i] - one_twenty[i]).abs() < 0.0001);
        }
    }

    #[test]
    fn old_camera_settings_restore_to_a_square_pixel_plane() {
        let (_, values) = liquid_rig::content("builtin.afterglow").unwrap();
        let mut saved = values.to_persisted(&DESCRIPTOR);
        saved.insert("liquid.view".into(), 44.0);
        saved.remove("liquid.light1.sweep");
        for id in ["liquid.drop1", "liquid.light1"] {
            saved.insert(format!("{id}.x"), 0.25);
            saved.insert(format!("{id}.y"), 0.75);
            saved.insert(format!("{id}.drift"), 0.0);
        }
        let restored = SceneParameters::from_persisted(&DESCRIPTOR, &saved);
        for size in [[1024, 576], [576, 1024]] {
            let frame = rig(
                &restored,
                size,
                &mut LiquidClocks::default(),
                0.0,
                1,
                SceneModulation::default(),
                &WaveHistory::default(),
            );
            let unit = size[0].min(size[1]) as f32;
            for center in [frame.drops[0].geometry, frame.lights[0].geometry] {
                assert!((center[0] * unit - 0.25 * size[0] as f32).abs() < 0.001);
                assert!((center[1] * unit - 0.75 * size[1] as f32).abs() < 0.001);
            }
        }
        assert!(
            !restored
                .to_persisted(&DESCRIPTOR)
                .contains_key("liquid.view")
        );
    }

    #[test]
    fn hidden_slots_and_frozen_phases_survive_rig_edits() {
        let (_, mut values) = liquid_rig::content("builtin.afterglow").unwrap();
        values.set(&DESCRIPTOR, "liquid.light6.x", 0.28);
        values.set(&DESCRIPTOR, "liquid.light6.drift", 0.0);
        values.set(&DESCRIPTOR, "liquid.lights", 0.0);
        values.set(&DESCRIPTOR, "liquid.motion", 0.0);
        let mut clocks = LiquidClocks {
            drops: [1.0; SLOTS],
            lights: [2.0; SLOTS],
            crests: [3.0; SLOTS],
            groups: [4.0; SLOTS],
        };
        let initial = clocks;
        let before = rig(
            &values,
            [400, 800],
            &mut clocks,
            0.1,
            1,
            SceneModulation::default(),
            &WaveHistory::default(),
        );
        assert_eq!(clocks, initial);
        assert_eq!(before.counts[1], 0);
        assert!((before.lights[5].geometry[0] - 0.28).abs() < 0.00001);
        let mut restored =
            SceneParameters::from_persisted(&DESCRIPTOR, &values.to_persisted(&DESCRIPTOR));
        restored.set(&DESCRIPTOR, "liquid.lights", 6.0);
        let after = rig(
            &restored,
            [400, 800],
            &mut clocks,
            0.1,
            1,
            SceneModulation::default(),
            &WaveHistory::default(),
        );
        assert_eq!(after.counts[1], 6);
        assert_eq!(before.lights[5].geometry, after.lights[5].geometry);
    }

    #[test]
    fn modulation_is_per_object_and_clears_to_the_manual_rig() {
        let (_, mut values) = liquid_rig::content("builtin.afterglow").unwrap();
        values.set(&DESCRIPTOR, "liquid.light8.response", 0.0);
        values.set(&DESCRIPTOR, "liquid.drop8.response", 0.0);
        values.set(&DESCRIPTOR, "liquid.lights", SLOTS as f32);
        values.set(&DESCRIPTOR, "liquid.drops", SLOTS as f32);
        let sample = |input| {
            rig(
                &values,
                [1200, 800],
                &mut LiquidClocks::default(),
                0.0,
                47,
                input,
                &WaveHistory::default(),
            )
        };
        let manual = sample(SceneModulation::default());
        let driven = sample(SceneModulation {
            time_seconds: 1.0,
            motion: 1.0,
            turbulence: 1.0,
            light: 1.0,
        });
        assert_eq!(driven.counts[..2], [SLOTS as u32; 2]);
        for i in 0..SLOTS - 1 {
            assert_ne!(driven.drops[i].geometry, manual.drops[i].geometry);
            assert_ne!(driven.drops[i].material, manual.drops[i].material);
            assert_ne!(driven.lights[i].geometry, manual.lights[i].geometry);
        }
        assert_eq!(
            driven.lights[SLOTS - 1].geometry,
            manual.lights[SLOTS - 1].geometry
        );
        assert_eq!(
            driven.drops[SLOTS - 1].geometry,
            manual.drops[SLOTS - 1].geometry
        );
        assert_eq!(
            driven.drops[SLOTS - 1].material,
            manual.drops[SLOTS - 1].material
        );
        assert_eq!(
            bytemuck::bytes_of(&sample(SceneModulation::default())),
            bytemuck::bytes_of(&manual)
        );
    }
}
