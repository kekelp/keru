use std::f32::consts::PI;

use keru_draw::*;
use winit::{
    dpi::PhysicalSize, event::WindowEvent, event_loop::EventLoop, window::Window,
};

const TEXTURE: &[u8] = include_bytes!("texture.jpg");

struct App {
    window: Option<std::sync::Arc<Window>>,
    state: Option<State>,
}

struct State {
    device: wgpu::Device,
    surface: wgpu::Surface<'static>,
    config: wgpu::SurfaceConfiguration,
    size: PhysicalSize<u32>,
    renderer: Renderer,
    texture: LoadedImage,
    start_time: std::time::Instant,
}

/// Build a smooth path through the midpoints of `points`, using the points themselves as control points. If `closed` is true, the path wraps around.
fn smooth_path(points: &[[f32; 2]], closed: bool) -> ([f32; 2], Vec<[[f32; 2]; 2]>) {
    let mid = |a: [f32; 2], b: [f32; 2]| [(a[0] + b[0]) * 0.5, (a[1] + b[1]) * 0.5];
    let n = points.len();
    if closed {
        let start = mid(points[n - 1], points[0]);
        let segments = (0..n).map(|i| [points[i], mid(points[i], points[(i + 1) % n])]).collect();
        (start, segments)
    } else {
        let mut segments: Vec<[[f32; 2]; 2]> = (1..n - 1).map(|i| [points[i], mid(points[i], points[i + 1])]).collect();
        // Make the last segment end on the last point.
        let last = segments.len() - 1;
        segments[last][1] = points[n - 1];
        (points[0], segments)
    }
}

impl State {
    async fn new(window: std::sync::Arc<Window>) -> Self {
        let size = window.inner_size();

        let instance = wgpu::Instance::new(wgpu::InstanceDescriptor {
            backends: wgpu::Backends::all(),
            ..wgpu::InstanceDescriptor::new_without_display_handle()
        });

        let surface = instance.create_surface(window).unwrap();

        let adapter = instance
            .request_adapter(&wgpu::RequestAdapterOptions {
                power_preference: wgpu::PowerPreference::default(),
                compatible_surface: Some(&surface),
                force_fallback_adapter: false,
                apply_limit_buckets: false,
            })
            .await
            .unwrap();

        let (device, queue) = adapter
            .request_device(&wgpu::DeviceDescriptor {
                label: None,
                required_features: wgpu::Features::empty(),
                required_limits: wgpu::Limits::default(),
                memory_hints: wgpu::MemoryHints::default(),
                experimental_features: wgpu::ExperimentalFeatures::disabled(),
                trace: wgpu::Trace::Off,
            })
            .await
            .unwrap();

        let surface_caps = surface.get_capabilities(&adapter);
        let surface_format = surface_caps
            .formats
            .iter()
            .find(|f| !f.is_srgb())
            .copied()
            .unwrap_or(surface_caps.formats[0]);

        let config = wgpu::SurfaceConfiguration {
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            format: surface_format,
            width: size.width,
            height: size.height,
            present_mode: surface_caps.present_modes[0],
            alpha_mode: surface_caps.alpha_modes[0],
            view_formats: vec![],
            desired_maximum_frame_latency: 2,
            color_space: wgpu::SurfaceColorSpace::Auto,
        };
        surface.configure(&device, &config);

        let mut renderer = Renderer::new(&device, &queue, surface_format);
        let texture = renderer.image_renderer.load_encoded_image(TEXTURE).unwrap();

        Self { device, surface, config, size, renderer, texture, start_time: std::time::Instant::now() }
    }

    fn resize(&mut self, new_size: PhysicalSize<u32>) {
        if new_size.width > 0 && new_size.height > 0 {
            self.size = new_size;
            self.config.width = new_size.width;
            self.config.height = new_size.height;
            self.surface.configure(&self.device, &self.config);
        }
    }

    fn render(&mut self) {
        self.renderer.begin_frame();
        self.renderer.prepare_text();
        let time = self.start_time.elapsed().as_secs_f32();

        // Background stripes, to make the transparency visible.
        for i in 0..16 {
            self.renderer.draw_box(Rectangle {
                top_left: [i as f32 * 100.0, 0.0],
                size: [50.0, 900.0],
                corner_radius: 0.0,
                rounded_corners: RoundedCorners::ALL,
                border_thickness: 0.0,
                fill: ColorFill::Color(Color::new(0.2, 0.2, 0.23, 1.0)),
                blur: 0.0,
            });
        }

        // --- Top row: the same wave, drawn with separate curves (left) and as a path (right) ---

        let wave: Vec<[f32; 2]> = (0..9).map(|i| {
            let x = 60.0 + i as f32 * 80.0;
            let y = 160.0 + (i as f32 * 1.3 + time).sin() * 90.0;
            [x, y]
        }).collect();
        let (start, segments) = smooth_path(&wave, false);
        let color = Color::new(0.3, 0.8, 1.0, 0.4);

        let mut prev = start;
        for &[control, end] in &segments {
            self.renderer.draw_quadratic_bezier(QuadraticBezier {
                p0: prev,
                p1: control,
                p2: end,
                thickness: 30.0,
                stroke_thickness: 0.0,
                color,
                blur: 0.0,
            });
            prev = end;
        }

        let shifted: Vec<[[f32; 2]; 2]> = segments.iter().map(|[c, e]| [[c[0] + 760.0, c[1]], [e[0] + 760.0, e[1]]]).collect();
        self.renderer.draw_quadratic_bezier_path(QuadraticBezierPath {
            start: [start[0] + 760.0, start[1]],
            segments: &shifted,
            thickness: 30.0,
            stroke_thickness: 0.0,
            color,
            blur: 0.0,
        });

        // --- Bottom row: closed blob, hollow tube, blur, sharp corners ---

        let blob: Vec<[f32; 2]> = (0..7).map(|i| {
            let a = i as f32 / 7.0 * 2.0 * PI + time * 0.3;
            let r = 130.0 + (i as f32 * 2.1 + time).sin() * 40.0;
            [250.0 + a.cos() * r, 560.0 + a.sin() * r]
        }).collect();
        let (start, segments) = smooth_path(&blob, true);
        self.renderer.draw_quadratic_bezier_path(QuadraticBezierPath {
            start,
            segments: &segments,
            thickness: 24.0,
            stroke_thickness: 0.0,
            color: Color::new(1.0, 0.5, 0.3, 0.45),
            blur: 0.0,
        });

        let spiral: Vec<[f32; 2]> = (0..14).map(|i| {
            let a = i as f32 * 0.9 + time * 0.5;
            let r = 20.0 + i as f32 * 11.0;
            [650.0 + a.cos() * r, 560.0 + a.sin() * r]
        }).collect();
        let (start, segments) = smooth_path(&spiral, false);
        self.renderer.draw_quadratic_bezier_path(QuadraticBezierPath {
            start,
            segments: &segments,
            thickness: 26.0,
            stroke_thickness: 4.0,
            color: Color::new(0.5, 1.0, 0.4, 0.6),
            blur: 0.0,
        });

        let (start, segments) = smooth_path(&blob.iter().map(|p| [p[0] + 800.0, p[1]]).collect::<Vec<_>>(), true);
        self.renderer.draw_quadratic_bezier_path(QuadraticBezierPath {
            start,
            segments: &segments,
            thickness: 20.0,
            stroke_thickness: 0.0,
            color: Color::new(0.8, 0.4, 1.0, 0.5),
            blur: 6.0,
        });

        // Sharp corners: each curve ends exactly where the next one starts, with a different tangent.
        let corners = [
            [[1350.0, 380.0], [1450.0, 480.0]],
            [[1520.0, 560.0], [1420.0, 640.0]],
            [[1300.0, 720.0], [1520.0, 760.0]],
        ];
        self.renderer.draw_quadratic_bezier_path(QuadraticBezierPath {
            start: [1250.0, 420.0],
            segments: &corners,
            thickness: 22.0,
            stroke_thickness: 0.0,
            color: Color::new(1.0, 0.9, 0.3, 0.45),
            blur: 0.0,
        });

        // --- Textured path: one texture over the bounding box of the whole path ---

        let textured: Vec<[f32; 2]> = (0..12).map(|i| {
            let x = 60.0 + i as f32 * 130.0;
            let y = 830.0 + (i as f32 * 1.7).sin() * 35.0;
            [x, y]
        }).collect();
        let (start, segments) = smooth_path(&textured, false);
        self.renderer.set_texture(self.texture, None);
        self.renderer.draw_quadratic_bezier_path(QuadraticBezierPath {
            start,
            segments: &segments,
            thickness: 50.0,
            stroke_thickness: 0.0,
            color: Color::new(1.0, 1.0, 1.0, 0.7),
            blur: 0.0,
        });
        self.renderer.clear_texture();

        self.renderer.autorender(&self.surface, wgpu::Color { r: 0.12, g: 0.12, b: 0.14, a: 1.0 });
    }
}

impl winit::application::ApplicationHandler for App {
    fn resumed(&mut self, event_loop: &winit::event_loop::ActiveEventLoop) {
        if self.window.is_none() {
            let window = std::sync::Arc::new(
                event_loop
                    .create_window(
                        Window::default_attributes()
                            .with_inner_size(PhysicalSize::new(1600, 900))
                            .with_title("bezier path"),
                    )
                    .unwrap(),
            );
            let state = pollster::block_on(State::new(window.clone()));
            self.window = Some(window);
            self.state = Some(state);
        }
    }

    fn window_event(
        &mut self,
        event_loop: &winit::event_loop::ActiveEventLoop,
        _window_id: winit::window::WindowId,
        event: WindowEvent,
    ) {
        if let (Some(window), Some(state)) = (&self.window, &mut self.state) {
            state.renderer.text.handle_event(&event, window);

            match event {
                WindowEvent::CloseRequested => event_loop.exit(),
                WindowEvent::Resized(physical_size) => {
                    state.resize(physical_size);
                    window.request_redraw();
                }
                WindowEvent::RedrawRequested => {
                    state.render();
                    window.request_redraw();
                }
                _ => {}
            }
        }
    }
}

fn main() {
    let event_loop = EventLoop::new().unwrap();

    let mut app = App {
        window: None,
        state: None,
    };

    event_loop.run_app(&mut app).unwrap();
}
