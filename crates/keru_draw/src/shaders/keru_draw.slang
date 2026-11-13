import quad;

struct ResourceSlot {
    float4 a;
    float4 b;
    float4 c;
    float4 d;
}

struct PrimitiveSlot {
    float4 data[8];
}

struct ShapesGpu {
    StructuredBuffer<ResourceSlot> resources;
    StructuredBuffer<PrimitiveSlot> primitives;
    Texture2DArray<float4> atlas_texture;
    SamplerState atlas_sampler;
    StructuredBuffer<float2> polygon_vertices;
}

struct PolygonGpu {
    float2 bbox_min;
    float2 bbox_max;
    uint gradient_index;
    uint vert_offset;
    uint vert_count;
    float stroke_thickness;
    float blur_radius;
    uint texture_index;       // resource index of a TextureGpu, 0xFFFFFFFF = no texture
}

struct TextureGpu {
    float2 uv_origin;   // atlas pixel coords
    float2 uv_size;     // atlas pixel size
    uint page;          // atlas layer
    uint flags;         // bit 0=nine-slice/tiling enabled; bits 1-2=tile_x; bits 3-4=tile_y; bit 5=absolute space
    float4 nine_slice;  // l, r, t, b
    float2 abs_origin;  // absolute-space anchor rect
    float2 abs_size;
    float2 _pad;
}

static const uint TEXTURE_ABSOLUTE_BIT = 1u << 5;

ParameterBlock<ShapesGpu> shapes;

struct GradientGpu {
    float4 color_start;
    float4 color_end;
    float2 p0; // gradient start (absolute screen coords); for radial: center
    float2 p1; // gradient end; for radial: p1.x = outer_radius, p1.y = inner_radius (flat region)
    uint gradient_type; // 0=solid, 1=linear, 2=radial
    uint _pad0;
    float2 _pad1;
}

struct RectangleGpu {
    float2 top_left;
    float2 size;
    float corner_radius;
    float border_thickness;
    float2 gradient_direction; // unused (kept for layout compatibility)
    float4 color_start;        // unused
    float4 color_end;          // unused
    uint gradient_index; // index into gradients buffer
    uint rounded_corners; // bitflags: 1=top-left, 2=top-right, 4=bottom-left, 8=bottom-right
    float blur_radius;
    uint texture_index;
}

struct OkhsvSaturationValueGradientGpu {
    float2 top_left;
    float2 size;
    float hue;
    float _pad0;
    float _pad1;
    float _pad2;
}

struct OkhsvHueGradientGpu {
    float2 top_left;
    float2 size;
    float saturation;
    float value;
    float horizontal; // != 0.0: hue runs left-to-right. 0.0: hue runs top-to-bottom.
    float _pad0;
}

struct CircleGpu {
    float4 color_start;
    float4 color_end;
    float2 center;
    float2 radii;
    float2 angles;
    float2 gradient_direction; // unused (kept for layout compatibility)
    uint gradient_index; // index into gradients buffer
    float dash_length;        // 0 = no dashing, >0 = dash length in pixels
    float dash_offset;        // offset for dash pattern alignment
    float blur_radius;
    uint texture_index;
    float pie_stroke_thickness; // pie only: 0=filled, >0=hollow outline
    float pie_corner_radius;    // pie only: rounds center point and arc-edge corners
    float2 stretch;             // per-axis scale of the radius, [1, 1] = round
}

struct SegmentGpu {
    float2 start;
    float2 end;
    float4 color_start;  // unused
    float4 color_end;    // unused
    float4 thickness_dash; // [thickness, dash_length, dash_offset, stroke_thickness]
    uint gradient_index; // index into gradients buffer
    float blur_radius;
    uint texture_index;
}

struct GridGpu {
    float4 color_start;  // unused
    float4 color_end;    // unused
    float2 top_left;
    float2 size;
    float2 offset;
    float2 lattice_size;
    float2 gradient_direction; // unused (kept for layout compatibility)
    float line_thickness;
    uint gradient_index; // index into gradients buffer
    uint grid_type; // 0=square, 1=hex
    float blur_radius;
    uint texture_index;
}

struct TriangleGpu {
    float2 p0;
    float2 p1;
    float2 p2;
    float2 gradient_direction; // unused (kept for layout compatibility)
    float4 color_start;        // unused
    float4 color_end;          // unused
    uint gradient_index; // index into gradients buffer
    float blur_radius;
    float stroke_thickness;    // 0 = filled, >0 = stroke only
    uint texture_index;
    float corner_radius;
}

struct HexagonGpu {
    float2 center;
    float size;                // distance from center to vertex
    float rotation;            // rotation in radians
    float2 gradient_direction; // unused (kept for layout compatibility)
    float stroke_thickness;    // 0 = filled, >0 = stroke only
    float4 color_start;        // unused
    float4 color_end;          // unused
    uint gradient_index;       // index into gradients buffer
    float blur_radius;
    uint texture_index;
    float corner_radius;
}

struct QuadraticBezierGpu {
    float2 p0;
    float2 p1;
    float2 p2;
    float thickness;
    float blur_radius;
    uint gradient_index; // index into gradients buffer (replaces color: float4, same 16 bytes)
    float stroke_thickness; // 0 = filled, >0 = stroke only
    uint texture_index;        // resource index of a TextureGpu, 0xFFFFFFFF = no texture
    float _cu3;
    // two half-plane cuts [angle, offset, angle, offset] in local (pre-transform) space
    float4 _qb_pad[4];         // padding to 128 bytes
}

struct Transform {
    float2 offset;
    float2 scale;
}

struct ClipRect {
    float2 x_clip;
    float2 y_clip;
}

// Remap local_uv (0-1 over shape bounding box) to atlas-normalized UV using nine-slice rules.
// tiling_flags: bit 0=enabled; bits 1-2=x mode; bits 3-4=y mode
//   mode 0=stretch, 1=tile, 2=tile_fit (scale so a whole number of copies fit)
// Returns the atlas-space UV in [0,1].
float2 nine_slice_uv(
    float2 local_uv,
    float2 shape_size,
    float2 src_origin,
    float2 src_size,
    float inset_left, float inset_right, float inset_top, float inset_bottom,
    uint tiling_flags,
    float2 atlas_size
) {
    float pos_x = local_uv.x * shape_size.x;
    float pos_y = local_uv.y * shape_size.y;

    // Atlas-space boundaries of the stretchable middle region
    float src_mid_left   = src_origin.x + inset_left;
    float src_mid_right  = src_origin.x + src_size.x - inset_right;
    float src_mid_top    = src_origin.y + inset_top;
    float src_mid_bottom = src_origin.y + src_size.y - inset_bottom;

    // Screen-space start of the far-corner regions
    float dst_right  = shape_size.x - inset_right;
    float dst_bottom = shape_size.y - inset_bottom;

    uint tile_mode_x = (tiling_flags >> 1u) & 3u; // 0=stretch, 1=tile, 2=tile_fit
    uint tile_mode_y = (tiling_flags >> 3u) & 3u;

    // Region: 0=near corner, 1=middle, 2=far corner
    uint region_x = pos_x < inset_left ? 0u : (pos_x >= dst_right  ? 2u : 1u);
    uint region_y = pos_y < inset_top  ? 0u : (pos_y >= dst_bottom ? 2u : 1u);

    float tex_x;
    if (region_x == 0u) {
        tex_x = src_origin.x + pos_x;
    } else if (region_x == 2u) {
        tex_x = src_mid_right + (pos_x - dst_right);
    } else {
        float src_mid_width = src_mid_right - src_mid_left;
        float dst_mid_width = dst_right - inset_left;
        float t = (pos_x - inset_left) / max(dst_mid_width, 0.001);
        if (tile_mode_x == 1u && src_mid_width > 0.001) {
            tex_x = src_mid_left + fmod(t * dst_mid_width, src_mid_width);
            tex_x = clamp(tex_x, src_mid_left + 0.5, src_mid_right - 0.5);
        } else if (tile_mode_x == 2u && src_mid_width > 0.001) {
            float n = max(1.0, round(dst_mid_width / src_mid_width));
            tex_x = src_mid_left + fmod(t * n, 1.0) * src_mid_width;
            tex_x = clamp(tex_x, src_mid_left + 0.5, src_mid_right - 0.5);
        } else {
            tex_x = src_mid_left + t * src_mid_width;
        }
    }

    float tex_y;
    if (region_y == 0u) {
        tex_y = src_origin.y + pos_y;
    } else if (region_y == 2u) {
        tex_y = src_mid_bottom + (pos_y - dst_bottom);
    } else {
        float src_mid_height = src_mid_bottom - src_mid_top;
        float dst_mid_height = dst_bottom - inset_top;
        float t = (pos_y - inset_top) / max(dst_mid_height, 0.001);
        if (tile_mode_y == 1u && src_mid_height > 0.001) {
            tex_y = src_mid_top + fmod(t * dst_mid_height, src_mid_height);
            tex_y = clamp(tex_y, src_mid_top + 0.5, src_mid_bottom - 0.5);
        } else if (tile_mode_y == 2u && src_mid_height > 0.001) {
            float n = max(1.0, round(dst_mid_height / src_mid_height));
            tex_y = src_mid_top + fmod(t * n, 1.0) * src_mid_height;
            tex_y = clamp(tex_y, src_mid_top + 0.5, src_mid_bottom - 0.5);
        } else {
            tex_y = src_mid_top + t * src_mid_height;
        }
    }

    return float2(tex_x, tex_y) / atlas_size;
}

void box_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var box: RectangleGpu = reinterpret<RectangleGpu>(shapes.primitives[instanceIndex]);
    float blur_margin = box.blur_radius * 3.0;
    float2 expanded_top_left = box.top_left - float2(blur_margin, blur_margin);
    float2 expanded_size = box.size + float2(blur_margin * 2.0, blur_margin * 2.0);
    quad_vertex(expanded_top_left, expanded_size, vertexIndex, resolution, position, uv);
    screen_pos = expanded_top_left + uv * expanded_size;
}

float linear(float a, float b, float x) { return (x-a)/(b-a); }
float linearstep(float a, float b, float x) { return clamp(linear(a,b,x), 0.0, 1.0); }
float annular(float dist, float thickness) { return abs(dist + thickness * 0.5) - thickness * 0.5; }

float sdf_pixel_width(float dist, float2 scale) {
    if (scale.x == scale.y) {
        return 1.0 / max(scale.x, 0.001);
    }
    return max(fwidth(dist), 1e-6);
}

float sdf_alpha_px(float dist, float pixel_width) {
    return 1.0 - linearstep(-0.5 * pixel_width, 0.5 * pixel_width, dist);
}

// LOD for texture blur matching the shape's blur_radius (in screen pixels).
// tex_uv_size is in atlas pixels; shape_size is in screen pixels.
float tex_blur_lod(float blur_radius, float2 tex_uv_size, float2 shape_size) {
    float scale = max(tex_uv_size.x / max(shape_size.x, 0.001), tex_uv_size.y / max(shape_size.y, 0.001));
    return max(0.0, log2(blur_radius * scale));
}

float4 sample_texture(TextureGpu tex, float2 local_uv, float2 shape_size, float2 abs_pixel_pos, float blur_radius, bool srgb) {
    uint atlas_width, atlas_height, atlas_elements;
    shapes.atlas_texture.GetDimensions(atlas_width, atlas_height, atlas_elements);
    float2 atlas_size = float2(float(atlas_width), float(atlas_height));

    float2 uv = local_uv;
    float2 box_size = shape_size;
    if ((tex.flags & TEXTURE_ABSOLUTE_BIT) != 0u) {
        uv = frac((abs_pixel_pos - tex.abs_origin) / max(tex.abs_size, float2(1e-6, 1e-6)));
        box_size = tex.abs_size;
    }

    float2 tex_uv;
    if ((tex.flags & 1u) != 0u) {
        tex_uv = nine_slice_uv(uv, box_size, tex.uv_origin, tex.uv_size,
            tex.nine_slice.x, tex.nine_slice.y, tex.nine_slice.z, tex.nine_slice.w, tex.flags, atlas_size);
    } else {
        tex_uv = (tex.uv_origin + tex.uv_size * uv) / atlas_size;
    }

    float lod = tex_blur_lod(blur_radius, tex.uv_size, box_size);
    float4 c = shapes.atlas_texture.SampleLevel(shapes.atlas_sampler, float3(tex_uv, float(tex.page)), lod);
    // Un-premultiply the atlas pixels
    c.rgb = c.a > 0.0 ? c.rgb / c.a : float3(0.0, 0.0, 0.0);
    if (srgb) {
        c = srgb_to_linear4(c);
    }
    return c;
}

float srgb_to_linear(float x) {
    return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4);
}
float3 srgb_to_linear3(float3 srgb) {
    return float3(
        srgb_to_linear(srgb.r),
        srgb_to_linear(srgb.g),
        srgb_to_linear(srgb.b)
    );
}
float4 srgb_to_linear4(float4 srgba) {
    return float4(srgb_to_linear3(srgba.rgb), srgba.a);
}

// Oklab color space functions for perceptually uniform gradients
float3 linear_srgb_to_oklab(float3 c) {
    float l = 0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b;
    float m = 0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b;
    float s = 0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b;

    float l_ = pow(l, 1.0/3.0);
    float m_ = pow(m, 1.0/3.0);
    float s_ = pow(s, 1.0/3.0);

    return float3(
        0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
        1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
        0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
    );
}

float3 oklab_to_linear_srgb(float3 c) {
    float l_ = c.x + 0.3963377774 * c.y + 0.2158037573 * c.z;
    float m_ = c.x - 0.1055613458 * c.y - 0.0638541728 * c.z;
    float s_ = c.x - 0.0894841775 * c.y - 1.2914855480 * c.z;

    float l = l_ * l_ * l_;
    float m = m_ * m_ * m_;
    float s = s_ * s_ * s_;

    return float3(
        +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
    );
}

float linear_to_srgb(float x) {
    return x <= 0.0031308 ? x * 12.92 : 1.055 * pow(x, 1.0 / 2.4) - 0.055;
}
float3 linear_to_srgb3(float3 c) {
    return float3(linear_to_srgb(c.r), linear_to_srgb(c.g), linear_to_srgb(c.b));
}

float okhsv_toe(float x) {
    const float k_1 = 0.206;
    const float k_2 = 0.03;
    const float k_3 = (1.0 + k_1) / (1.0 + k_2);
    return 0.5 * (k_3 * x - k_1 + sqrt((k_3 * x - k_1) * (k_3 * x - k_1) + 4.0 * k_2 * k_3 * x));
}

float okhsv_toe_inv(float x) {
    const float k_1 = 0.206;
    const float k_2 = 0.03;
    const float k_3 = (1.0 + k_1) / (1.0 + k_2);
    return (x * x + k_1 * x) / (k_3 * (x + k_2));
}

float okhsv_compute_max_saturation(float a, float b) {
    float k0, k1, k2, k3, k4, wl, wm, ws;
    if (-1.88170328 * a - 0.80936493 * b > 1.0) {
        k0 = 1.19086277; k1 = 1.76576728; k2 = 0.59662641; k3 = 0.75515197; k4 = 0.56771245;
        wl = 4.0767416621; wm = -3.3077115913; ws = 0.2309699292;
    } else if (1.81444104 * a - 1.19445276 * b > 1.0) {
        k0 = 0.73956515; k1 = -0.45954404; k2 = 0.08285427; k3 = 0.12541070; k4 = 0.14503204;
        wl = -1.2684380046; wm = 2.6097574011; ws = -0.3413193965;
    } else {
        k0 = 1.35733652; k1 = -0.00915799; k2 = -1.15130210; k3 = -0.50559606; k4 = 0.00692167;
        wl = -0.0041960863; wm = -0.7034186147; ws = 1.7076147010;
    }

    float S = k0 + k1 * a + k2 * b + k3 * a * a + k4 * a * b;

    float k_l = 0.3963377774 * a + 0.2158037573 * b;
    float k_m = -0.1055613458 * a - 0.0638541728 * b;
    float k_s = -0.0894841775 * a - 1.2914855480 * b;

    float l_ = 1.0 + S * k_l;
    float m_ = 1.0 + S * k_m;
    float s_ = 1.0 + S * k_s;

    float l = l_ * l_ * l_;
    float m = m_ * m_ * m_;
    float s = s_ * s_ * s_;

    float l_dS = 3.0 * k_l * l_ * l_;
    float m_dS = 3.0 * k_m * m_ * m_;
    float s_dS = 3.0 * k_s * s_ * s_;

    float l_dS2 = 6.0 * k_l * k_l * l_;
    float m_dS2 = 6.0 * k_m * k_m * m_;
    float s_dS2 = 6.0 * k_s * k_s * s_;

    float f = wl * l + wm * m + ws * s;
    float f1 = wl * l_dS + wm * m_dS + ws * s_dS;
    float f2 = wl * l_dS2 + wm * m_dS2 + ws * s_dS2;

    S = S - f * f1 / (f1 * f1 - 0.5 * f * f2);

    return S;
}

// The cusp of the sRGB gamut's triangle-like shape in Oklab, for a given (normalized) hue: (L, C).
// `a`/`b` must be cos/sin of the hue angle, so a*a + b*b == 1.
float2 okhsv_find_cusp(float a, float b) {
    float s_cusp = okhsv_compute_max_saturation(a, b);
    float3 rgb_at_max = oklab_to_linear_srgb(float3(1.0, s_cusp * a, s_cusp * b));
    float l_cusp = pow(1.0 / max(max(rgb_at_max.r, rgb_at_max.g), rgb_at_max.b), 1.0 / 3.0);
    float c_cusp = l_cusp * s_cusp;
    return float2(l_cusp, c_cusp);
}

// The gamut triangle's (S, T) bounds at the cusp.
float2 okhsv_to_ST(float2 cusp) {
    return float2(cusp.y / cusp.x, cusp.y / (1.0 - cusp.x));
}

// Fixed-hue OKHSV (saturation, value in [0, 1]) to linear sRGB. `a`/`b` are cos/sin of the hue angle.
float3 okhsv_to_linear_srgb(float s, float v, float a_, float b_) {
    float2 cusp = okhsv_find_cusp(a_, b_);
    float2 st_max = okhsv_to_ST(cusp);
    float s_max = st_max.x;
    float t_max = st_max.y;
    float s_0 = 0.5;
    float k = 1.0 - s_0 / s_max;

    // L, C as if the gamut were a perfect triangle (i.e. at v == 1):
    float l_v = 1.0 - s * s_0 / (s_0 + t_max - t_max * k * s);
    float c_v = s * t_max * s_0 / (s_0 + t_max - t_max * k * s);

    float L = v * l_v;
    float C = v * c_v;

    // Compensate for both the toe and the curved top part of the triangle:
    float l_vt = okhsv_toe_inv(l_v);
    float c_vt = c_v * l_vt / l_v;
    float l_new = okhsv_toe_inv(L);
    C = C * l_new / max(L, 1e-6); // guards the v == 0 (black) edge, where L and l_new are both exactly 0
    L = l_new;

    float3 rgb_scale = oklab_to_linear_srgb(float3(l_vt, a_ * c_vt, b_ * c_vt));
    float scale_l = pow(1.0 / max(max(rgb_scale.r, rgb_scale.g), max(rgb_scale.b, 0.0)), 1.0 / 3.0);
    L = L * scale_l;
    C = C * scale_l;

    return oklab_to_linear_srgb(float3(L, C * a_, C * b_));
}

// Interpolate between two colors in Oklab space
float4 gradient_oklab(float4 color_start, float4 color_end, float t) {
    float3 lab_start = linear_srgb_to_oklab(color_start.rgb);
    float3 lab_end = linear_srgb_to_oklab(color_end.rgb);
    float3 lab_mixed = lerp(lab_start, lab_end, t);
    float3 rgb = oklab_to_linear_srgb(lab_mixed);
    float alpha = lerp(color_start.a, color_end.a, t);
    return float4(rgb, alpha);
}

// Per-corner rounded box SDF
// r.x = top-right, r.y = bottom-right, r.z = bottom-left, r.w = top-left
float sd_rounded_box(float2 p, float2 size, float4 r) {
    r.xy = (p.x > 0.0) ? r.xy : r.wz;
    r.x = (p.y > 0.0) ? r.x : r.y;
    float2 q = abs(p) - size + r.x;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r.x;
}

float4 box_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool surface_is_srgb, float2 transform_scale): SV_Target {
    var box: RectangleGpu = reinterpret<RectangleGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    float blur_margin = box.blur_radius * 3.0;
    float2 expanded_top_left = box.top_left - float2(blur_margin, blur_margin);
    float2 expanded_size = box.size + float2(blur_margin * 2.0, blur_margin * 2.0);
    float2 p = expanded_top_left + uv * expanded_size - (box.top_left + box.size * 0.5);

    // Compute per-corner radii based on bitflags
    // Bits: 1=top-left, 2=top-right, 4=bottom-left, 8=bottom-right (screen space, Y down)
    // SDF expects: x=top-right, y=bottom-right, z=bottom-left, w=top-left (math space, Y up)
    // Screen Y is flipped relative to SDF Y, so we swap top<->bottom
    float r = box.corner_radius;
    float4 corner_radii = float4(
        (box.rounded_corners & 8u) != 0u ? r : 0.0,
        (box.rounded_corners & 2u) != 0u ? r : 0.0,
        (box.rounded_corners & 1u) != 0u ? r : 0.0,
        (box.rounded_corners & 4u) != 0u ? r : 0.0
    );

    float2 half_size = box.size * 0.5;
    float dist = sd_rounded_box(p, half_size, corner_radii);
    float pixel_width = sdf_pixel_width(dist, transform_scale);

    if (box.border_thickness > 0.001) {
        dist = annular(dist, box.border_thickness);
    }

    float alpha;
    if (box.blur_radius > 0.5) {
        alpha = 1.0 / (1.0 + exp(1.7 * dist / box.blur_radius));
    } else {
        alpha = sdf_alpha_px(dist, pixel_width);
    }

    if (alpha < 0.001) {
        discard;
    }

    // Calculate gradient/solid color
    var grad: GradientGpu = reinterpret<GradientGpu>(shapes.resources[box.gradient_index]);
    float2 pixel_pos_box = p + box.top_left + box.size * 0.5;
    float4 color;
    if (grad.gradient_type == 1) {
        float2 dir = grad.p1 - grad.p0;
        float t = dot(pixel_pos_box - grad.p0, dir) / max(dot(dir, dir), 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else if (grad.gradient_type == 2) {
        float t = (length(pixel_pos_box - grad.p0) - grad.p1.y) / max(grad.p1.x - grad.p1.y, 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else {
        color = grad.color_start;
    }

    if (surface_is_srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    if (box.texture_index != 0xFFFFFFFFu) {
        TextureGpu tex = reinterpret<TextureGpu>(shapes.resources[box.texture_index]);
        float2 local_uv = (p + box.size * 0.5) / box.size;
        color *= sample_texture(tex, local_uv, box.size, pixel_pos_box, box.blur_radius, surface_is_srgb);
    }

    return float4(color.rgb, color.a * alpha);
}

static const float OKHSV_PI = 3.14159265358979323846;

void okhsv_square_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var sq: OkhsvSaturationValueGradientGpu = reinterpret<OkhsvSaturationValueGradientGpu>(shapes.primitives[instanceIndex]);
    quad_vertex(sq.top_left, sq.size, vertexIndex, resolution, position, uv);
    screen_pos = sq.top_left + uv * sq.size;
}

float4 okhsv_square_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool surface_is_srgb, float2 transform_scale): SV_Target {
    var sq: OkhsvSaturationValueGradientGpu = reinterpret<OkhsvSaturationValueGradientGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    // x: saturation (0 at the left, 1 at the right). y: value (1 at the top, 0 at the bottom).
    float saturation = clamp(uv.x, 0.0, 1.0);
    float value = clamp(1.0 - uv.y, 0.0, 1.0);

    float a_ = cos(2.0 * OKHSV_PI * sq.hue);
    float b_ = sin(2.0 * OKHSV_PI * sq.hue);
    float3 rgb = clamp(okhsv_to_linear_srgb(saturation, value, a_, b_), float3(0.0, 0.0, 0.0), float3(1.0, 1.0, 1.0));

    float4 color = float4(linear_to_srgb3(rgb), 1.0);
    if (surface_is_srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    return color;
}

void okhsv_hue_rect_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var hr: OkhsvHueGradientGpu = reinterpret<OkhsvHueGradientGpu>(shapes.primitives[instanceIndex]);
    quad_vertex(hr.top_left, hr.size, vertexIndex, resolution, position, uv);
    screen_pos = hr.top_left + uv * hr.size;
}

float4 okhsv_hue_rect_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool surface_is_srgb, float2 transform_scale): SV_Target {
    var hr: OkhsvHueGradientGpu = reinterpret<OkhsvHueGradientGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    float hue = (hr.horizontal != 0.0) ? clamp(uv.x, 0.0, 1.0) : clamp(uv.y, 0.0, 1.0);

    float a_ = cos(2.0 * OKHSV_PI * hue);
    float b_ = sin(2.0 * OKHSV_PI * hue);
    float3 rgb = clamp(okhsv_to_linear_srgb(hr.saturation, hr.value, a_, b_), float3(0.0, 0.0, 0.0), float3(1.0, 1.0, 1.0));

    float4 color = float4(linear_to_srgb3(rgb), 1.0);
    if (surface_is_srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    return color;
}

void circle_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var circle: CircleGpu = reinterpret<CircleGpu>(shapes.primitives[instanceIndex]);

    float outer_radius = circle.radii.y;
    float blur_margin = circle.blur_radius * 3.0;
    float expand = blur_margin + circle.pie_corner_radius;
    float2 half_extent = float2(outer_radius) * circle.stretch + float2(expand);
    float2 top_left = circle.center - half_extent;
    float2 size = half_extent * 2.0;

    quad_vertex(top_left, size, vertexIndex, resolution, position, uv);
    screen_pos = top_left + uv * size;
}

float normalize_angle(float angle) {
    const float TAU = 6.28318530718;
    float result = fmod(angle, TAU);
    if (result < 0.0) result += TAU;
    return result;
}


float sd_circle_variant(float2 p, CircleGpu circle) {
    const float TAU = 6.28318530718;

    float inner_radius = circle.radii.x;
    float outer_radius = circle.radii.y;
    float start_angle = circle.angles.x;
    float end_angle = circle.angles.y;

    float dist_from_center = length(p);

    // Check if this is a full circle (angles span full range)
    float angle_span = abs(end_angle - start_angle);
    bool is_full_circle = abs(angle_span - TAU) < 0.01;

    if (is_full_circle) {
        return dist_from_center - outer_radius;
    }

    // Normalize the pixel's angle relative to start_angle, into [0, span]
    float angle = atan2(p.y, p.x);
    float angle_rel = normalize_angle(angle - start_angle);
    float span = normalize_angle(end_angle - start_angle);

    if (inner_radius < 0.001) {
        // Pie slice - proper IQ sdPie, rotated to handle arbitrary start/end angles.
        // Normalize span into (0, TAU].
        float span = normalize_angle(end_angle - start_angle);
        if (span < 0.001) span = TAU;

        if (abs(span - TAU) < 0.01) {
            // Full circle
            return dist_from_center - outer_radius;
        }

        // Rotate p so the arc midpoint aligns with +Y.
        float mid_angle = start_angle + span * 0.5;
        float rot = 1.5707963268 - mid_angle; // PI/2 - mid_angle
        float cr = cos(rot);
        float sr = sin(rot);
        float2 rp = float2(p.x * cr - p.y * sr, p.x * sr + p.y * cr);

        // IQ sdPie: c = (sin, cos) of half-aperture.
        float half_span = span * 0.5;
        float2 c = float2(sin(half_span), cos(half_span));
        rp.x = abs(rp.x);
        float l = length(rp) - outer_radius;
        float m = length(rp - c * clamp(dot(rp, c), 0.0, outer_radius));
        return max(l, m * sign(c.y * rp.x - c.x * rp.y));
    } else {
        // Arc: nearest point on arc centerline (proper SDF).
        // clamp() alone is wrong for the start cap: angle_rel just before start wraps to ~2π,
        // which clamps to span (the end cap) instead of 0 (the start cap). Pick the nearer cap.
        float mid_radius = (inner_radius + outer_radius) * 0.5;
        float half_thickness = (outer_radius - inner_radius) * 0.5;
        float nearest_rel;
        if (angle_rel <= span) {
            nearest_rel = angle_rel;
        } else {
            float dist_to_start = 6.28318530718 - angle_rel; // gap going back to start
            float dist_to_end   = angle_rel - span;           // gap going forward to end
            nearest_rel = (dist_to_start < dist_to_end) ? 0.0 : span;
        }
        float2 nearest_on_arc = mid_radius * float2(cos(start_angle + nearest_rel), sin(start_angle + nearest_rel));
        return length(p - nearest_on_arc) - half_thickness;
    }
}

float4 circle_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool srgb, float2 transform_scale): SV_Target {
    var circle: CircleGpu = reinterpret<CircleGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    // Convert UV to position relative to circle center, accounting for blur-expanded bounding quad
    float outer_radius = circle.radii.y;
    float inner_radius = circle.radii.x;
    float blur_margin = circle.blur_radius * 3.0;
    float expand = blur_margin + circle.pie_corner_radius;
    float2 half_extent = float2(outer_radius) * circle.stretch + float2(expand);
    float2 p = (uv - 0.5) * (half_extent * 2.0) / circle.stretch;

    float dist = sd_circle_variant(p, circle);
    float pixel_width = sdf_pixel_width(dist, transform_scale);

    // Apply ring transform for full circles with an inner radius; arcs already encode thickness in their SDF.
    float angle_span = abs(circle.angles.y - circle.angles.x);
    bool is_full_circle = abs(angle_span - 6.28318530718) < 0.01;
    if (is_full_circle && inner_radius > 0.001) {
        dist = annular(dist, outer_radius - inner_radius);
    }

    // Pie-specific rounding and stroke.
    if (inner_radius < 0.001) {
        if (circle.pie_corner_radius > 0.001) {
            dist -= circle.pie_corner_radius;
        }
        if (circle.pie_stroke_thickness > 0.001) {
            dist = annular(dist, circle.pie_stroke_thickness);
        }
    }

    float alpha;
    if (circle.blur_radius > 0.5) {
        alpha = 1.0 / (1.0 + exp(1.7 * dist / circle.blur_radius));
    } else {
        alpha = sdf_alpha_px(dist, pixel_width);
    }

    // dashed circle
    if (circle.dash_length > 0.0001) {
        // Use the middle radius for arc length calculation
        float mid_radius = (circle.radii.x + circle.radii.y) * 0.5;
        if (mid_radius < 0.001) mid_radius = circle.radii.y; // for filled circles, use outer radius

        // Get angle in [0, 2π], then offset by start angle so dashes begin at arc start
        float angle = atan2(p.y, p.x);
        if (angle < 0.0) angle += 6.28318530718;
        angle = angle - circle.angles.x;

        // Convert angle to arc length position, apply dash offset
        float arc_pos = angle * mid_radius + circle.dash_offset;

        // Apply dashing pattern (similar to segment)
        float dash_period = circle.dash_length * 2.0;
        float pos_in_period = fmod(arc_pos, dash_period);
        if (pos_in_period < 0.0) pos_in_period += dash_period;

        // Signed distance to nearest dash boundary: positive inside a dash, negative in a gap.
        // min(pos_in_period, ...) alone is wrong near the start of the next dash: it only
        // measures distance to the end of the previous dash, giving a large negative in the gap
        // near the next start. Compute distance to both neighboring boundaries explicitly.
        float dist_to_nearest_edge;
        if (pos_in_period <= circle.dash_length) {
            dist_to_nearest_edge = min(pos_in_period, circle.dash_length - pos_in_period);
        } else {
            float dist_to_prev = pos_in_period - circle.dash_length;
            float dist_to_next = dash_period - pos_in_period;
            dist_to_nearest_edge = -min(dist_to_prev, dist_to_next);
        }

        float dash_alpha;
        if (circle.blur_radius > 0.5) {
            dash_alpha = 1.0 / (1.0 + exp(1.7 * (-dist_to_nearest_edge) / circle.blur_radius));
        } else {
            dash_alpha = 1.0 - sdf_alpha_px(dist_to_nearest_edge, pixel_width);
        }
        alpha *= dash_alpha;
    }

    if (alpha < 0.001) {
        discard;
    }

    // Calculate gradient color
    var grad: GradientGpu = reinterpret<GradientGpu>(shapes.resources[circle.gradient_index]);
    float2 pixel_pos_circle = p + circle.center;
    float4 color;
    if (grad.gradient_type == 1) {
        float2 dir = grad.p1 - grad.p0;
        float t = dot(pixel_pos_circle - grad.p0, dir) / max(dot(dir, dir), 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else if (grad.gradient_type == 2) {
        float t = (length(pixel_pos_circle - grad.p0) - grad.p1.y) / max(grad.p1.x - grad.p1.y, 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else {
        color = grad.color_start;
    }

    if (srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    if (circle.texture_index != 0xFFFFFFFFu) {
        TextureGpu tex = reinterpret<TextureGpu>(shapes.resources[circle.texture_index]);
        float2 shape_sz = float2(outer_radius * 2.0);
        float2 local_uv = (p + float2(outer_radius)) / shape_sz;
        color *= sample_texture(tex, local_uv, shape_sz, pixel_pos_circle, circle.blur_radius, srgb);
    }

    return float4(color.rgb, alpha * color.a);
}

void segment_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var seg: SegmentGpu = reinterpret<SegmentGpu>(shapes.primitives[instanceIndex]);

    // Create bounding box for the segment, expanded for blur falloff
    float half_thickness = seg.thickness_dash[0] * 0.5;
    float blur_margin = seg.blur_radius * 3.0;
    float2 min_point = min(seg.start, seg.end) - float2(half_thickness + blur_margin, half_thickness + blur_margin);
    float2 max_point = max(seg.start, seg.end) + float2(half_thickness + blur_margin, half_thickness + blur_margin);

    float2 top_left = min_point;
    float2 size = max_point - min_point;

    quad_vertex(top_left, size, vertexIndex, resolution, position, uv);
    screen_pos = top_left + uv * size;
}

// SDF for line segment from Inigo Quilez
float sd_segment(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0);
    return length(pa - ba * h);
}

float4 segment_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool srgb, float2 transform_scale): SV_Target {
    var seg: SegmentGpu = reinterpret<SegmentGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    // Convert UV to world position, accounting for blur-expanded bounding quad
    float half_thickness = seg.thickness_dash[0] * 0.5;
    float blur_margin = seg.blur_radius * 3.0;
    float2 min_point = min(seg.start, seg.end) - float2(half_thickness + blur_margin, half_thickness + blur_margin);
    float2 max_point = max(seg.start, seg.end) + float2(half_thickness + blur_margin, half_thickness + blur_margin);

    float2 top_left = min_point;
    float2 size = max_point - min_point;

    float2 p = top_left + uv * size;

    float2 seg_vec = seg.end - seg.start;
    float seg_len = length(seg_vec);
    float along = 0.0;
    float perp = length(p - seg.start);
    if (seg_len > 0.001) {
        float2 seg_dir = seg_vec / seg_len;
        along = dot(p - seg.start, seg_dir);
        perp = length((p - seg.start) - seg_dir * along);
    }

    float axial = max(-along, along - seg_len);

    float dash_length = seg.thickness_dash[1];
    if (dash_length > 0.0001) {
        float t = along + seg.thickness_dash[2];
        float dash_period = dash_length * 2.0;
        float pos_in_period = fmod(t, dash_period);
        if (pos_in_period < 0.0) pos_in_period += dash_period;

        float dash_axial;
        if (pos_in_period <= dash_length) {
            dash_axial = 0.0;
        } else {
            dash_axial = min(pos_in_period - dash_length, dash_period - pos_in_period);
        }
        axial = max(axial, dash_axial);
    }

    float dist = length(float2(max(axial, 0.0), perp)) - half_thickness;
    float pixel_width = sdf_pixel_width(dist, transform_scale);

    if (seg.thickness_dash[3] > 0.001) {
        dist = annular(dist, seg.thickness_dash[3]);
    }

    float alpha;
    if (seg.blur_radius > 0.5) {
        alpha = 1.0 / (1.0 + exp(1.7 * dist / seg.blur_radius));
    } else {
        alpha = sdf_alpha_px(dist, pixel_width);
    }

    if (alpha < 0.001) {
        discard;
    }

    // Calculate gradient color
    var grad: GradientGpu = reinterpret<GradientGpu>(shapes.resources[seg.gradient_index]);
    float4 color;
    if (grad.gradient_type == 1) {
        float2 dir = grad.p1 - grad.p0;
        float t = dot(p - grad.p0, dir) / max(dot(dir, dir), 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else if (grad.gradient_type == 2) {
        float t = (length(p - grad.p0) - grad.p1.y) / max(grad.p1.x - grad.p1.y, 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else {
        color = grad.color_start;
    }

    if (srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    if (seg.texture_index != 0xFFFFFFFFu) {
        TextureGpu tex = reinterpret<TextureGpu>(shapes.resources[seg.texture_index]);
        float2 orig_min = min(seg.start, seg.end) - float2(half_thickness, half_thickness);
        float2 orig_size = max(seg.start, seg.end) + float2(half_thickness, half_thickness) - orig_min;
        float2 local_uv = (p - orig_min) / orig_size;
        color *= sample_texture(tex, local_uv, orig_size, p, seg.blur_radius, srgb);
    }

    return float4(color.rgb, alpha * color.a);
}

void grid_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var grid: GridGpu = reinterpret<GridGpu>(shapes.primitives[instanceIndex]);
    quad_vertex(grid.top_left, grid.size, vertexIndex, resolution, position, uv);
    screen_pos = grid.top_left + uv * grid.size;
}

// Thanks leftofzen. https://www.shadertoy.com/view/wtdSzX
float4 grid_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool surface_is_srgb, float2 transform_scale): SV_Target {
    var grid: GridGpu = reinterpret<GridGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    float2 local_pos = uv * grid.size;
    float2 p_pixels = local_pos + grid.offset;

    float2 pixel_size = 1.0 / max(transform_scale, float2(0.001, 0.001));

    // Apply clipping
    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    float dist;
    if (grid.grid_type == 0) {
        // Rectangular grid
        float2 p = p_pixels / grid.lattice_size;
        float2 grid_pos = frac(p);
        float2 dist_to_line = min(grid_pos, 1.0 - grid_pos);
        float2 dist_pixels = dist_to_line * grid.lattice_size / pixel_size;
        dist = min(dist_pixels.x, dist_pixels.y);
    } else {
        const float COS30 = 0.8660254;
        float lattice_size = grid.lattice_size.x * COS30;

        // Scale by lattice_size to work in normalized hex space
        float2 p = p_pixels / lattice_size;
        float2 s = float2(1.0, 1.7320508); // vec2(1, sqrt(3))

        // Two candidate hexagon centers
        float2 hC1 = floor(p / s) + 0.5;
        float2 hC2 = floor((p - float2(0.5, 1.0)) / s) + 0.5;

        // Positions relative to each center
        float2 h1 = p - hC1 * s;
        float2 h2 = p - (hC2 + 0.5) * s;

        // Pick nearest center
        float2 h = dot(h1, h1) < dot(h2, h2) ? h1 : h2;

        // Hexagon SDF
        float2 q = abs(h);
        float hexDist = max(dot(q, s * 0.5), q.x);

        float pixel_size_hex = (pixel_size.x + pixel_size.y) * 0.5;
        dist = abs(hexDist - 0.5) * lattice_size / pixel_size_hex;
    }

    float d = dist - grid.line_thickness * 0.5; // effective SDF: 0 at line edge, positive outside
    float alpha;
    if (grid.blur_radius > 0.5) {
        alpha = 1.0 / (1.0 + exp(1.7 * d / grid.blur_radius));
    } else {
        alpha = 1.0 - linearstep(-0.5, 0.5, d);
    }

    if (alpha < 0.001) {
        discard;
    }

    // Calculate gradient/solid color
    var grad: GradientGpu = reinterpret<GradientGpu>(shapes.resources[grid.gradient_index]);
    float4 color;
    float2 p = uv * grid.size - grid.size * 0.5;
    float2 pixel_pos_grid = p + grid.top_left + grid.size * 0.5;
    if (grad.gradient_type == 1) {
        float2 dir = grad.p1 - grad.p0;
        float t = dot(pixel_pos_grid - grad.p0, dir) / max(dot(dir, dir), 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else if (grad.gradient_type == 2) {
        float t = (length(pixel_pos_grid - grad.p0) - grad.p1.y) / max(grad.p1.x - grad.p1.y, 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else {
        color = grad.color_start;
    }

    if (surface_is_srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    // Sample texture if enabled (texture_page != 0xFFFFFFFF)
    if (grid.texture_index != 0xFFFFFFFFu) {
        TextureGpu tex = reinterpret<TextureGpu>(shapes.resources[grid.texture_index]);
        color *= sample_texture(tex, uv, grid.size, pixel_pos_grid, grid.blur_radius, surface_is_srgb);
    }

    return float4(color.rgb, color.a * alpha);
}

void triangle_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var tri: TriangleGpu = reinterpret<TriangleGpu>(shapes.primitives[instanceIndex]);

    // Create bounding box for the triangle, expanded for blur falloff and corner rounding
    float blur_margin = tri.blur_radius * 3.0;
    float tri_expand = blur_margin + tri.corner_radius;
    float2 min_point = min(tri.p0, min(tri.p1, tri.p2)) - float2(tri_expand, tri_expand);
    float2 max_point = max(tri.p0, max(tri.p1, tri.p2)) + float2(tri_expand, tri_expand);

    float2 top_left = min_point;
    float2 size = max_point - min_point;

    quad_vertex(top_left, size, vertexIndex, resolution, position, uv);
    screen_pos = top_left + uv * size;
}

// SDF for triangle - returns signed distance
float sd_triangle(float2 p, float2 p0, float2 p1, float2 p2) {
    float2 e0 = p1 - p0;
    float2 e1 = p2 - p1;
    float2 e2 = p0 - p2;

    float2 v0 = p - p0;
    float2 v1 = p - p1;
    float2 v2 = p - p2;

    float2 pq0 = v0 - e0 * clamp(dot(v0, e0) / dot(e0, e0), 0.0, 1.0);
    float2 pq1 = v1 - e1 * clamp(dot(v1, e1) / dot(e1, e1), 0.0, 1.0);
    float2 pq2 = v2 - e2 * clamp(dot(v2, e2) / dot(e2, e2), 0.0, 1.0);

    float s = sign(e0.x * e2.y - e0.y * e2.x);
    float2 d = min(min(float2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x)),
                       float2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x))),
                       float2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x)));

    return -sqrt(d.x) * sign(d.y);
}

float4 triangle_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool surface_is_srgb, float2 transform_scale): SV_Target {
    var tri: TriangleGpu = reinterpret<TriangleGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    // Convert UV to world position, accounting for blur-expanded and corner-rounded bounding quad
    float blur_margin = tri.blur_radius * 3.0;
    float tri_expand = blur_margin + tri.corner_radius;
    float2 orig_min = min(tri.p0, min(tri.p1, tri.p2));
    float2 orig_max = max(tri.p0, max(tri.p1, tri.p2));
    float2 min_point = orig_min - float2(tri_expand, tri_expand);
    float2 max_point = orig_max + float2(tri_expand, tri_expand);
    float2 top_left = min_point;
    float2 size = max_point - min_point;
    float2 p = top_left + uv * size;

    float dist = sd_triangle(p, tri.p0, tri.p1, tri.p2);
    float pixel_width = sdf_pixel_width(dist, transform_scale);

    if (tri.corner_radius > 0.001) {
        dist -= tri.corner_radius;
    }
    if (tri.stroke_thickness > 0.001) {
        dist = annular(dist, tri.stroke_thickness);
    }

    float alpha;
    if (tri.blur_radius > 0.5) {
        alpha = 1.0 / (1.0 + exp(1.7 * dist / tri.blur_radius));
    } else {
        alpha = sdf_alpha_px(dist, pixel_width);
    }

    if (alpha < 0.001) {
        discard;
    }

    // Calculate gradient color
    var grad: GradientGpu = reinterpret<GradientGpu>(shapes.resources[tri.gradient_index]);
    float4 color;
    if (grad.gradient_type == 1) {
        float2 dir = grad.p1 - grad.p0;
        float t = dot(p - grad.p0, dir) / max(dot(dir, dir), 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else if (grad.gradient_type == 2) {
        float t = (length(p - grad.p0) - grad.p1.y) / max(grad.p1.x - grad.p1.y, 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else {
        color = grad.color_start;
    }

    if (surface_is_srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    // Sample texture if enabled (texture_page != 0xFFFFFFFF)
    if (tri.texture_index != 0xFFFFFFFFu) {
        TextureGpu tex = reinterpret<TextureGpu>(shapes.resources[tri.texture_index]);
        float2 shape_sz = orig_max - orig_min;
        float2 local_uv = (p - orig_min) / shape_sz;
        color *= sample_texture(tex, local_uv, shape_sz, p, tri.blur_radius, surface_is_srgb);
    }

    return float4(color.rgb, color.a * alpha);
}

void polygon_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var poly: PolygonGpu = reinterpret<PolygonGpu>(shapes.primitives[instanceIndex]);

    // Bounding box, expanded for blur falloff plus a pixel of AA margin.
    float expand = poly.blur_radius * 3.0 + 1.0;
    float2 min_point = poly.bbox_min - float2(expand, expand);
    float2 max_point = poly.bbox_max + float2(expand, expand);
    float2 top_left = min_point;
    float2 size = max_point - min_point;

    quad_vertex(top_left, size, vertexIndex, resolution, position, uv);
    screen_pos = top_left + uv * size;
}

// Signed distance to an arbitrary (possibly concave) polygon. Negative inside. From Inigo Quilez: distance to the nearest edge, sign from a crossing-number winding test.
float sd_polygon(float2 p, uint offset, uint count) {
    float2 v0 = shapes.polygon_vertices[offset];
    float d = dot(p - v0, p - v0);
    float s = 1.0;
    float2 vj = shapes.polygon_vertices[offset + count - 1];
    for (uint i = 0; i < count; i++) {
        float2 vi = shapes.polygon_vertices[offset + i];
        float2 e = vj - vi;
        float2 w = p - vi;
        float2 b = w - e * clamp(dot(w, e) / dot(e, e), 0.0, 1.0);
        d = min(d, dot(b, b));
        bool3 c = bool3(p.y >= vi.y, p.y < vj.y, e.x * w.y > e.y * w.x);
        if (all(c) || all(!c)) {
            s = -s;
        }
        vj = vi;
    }
    return s * sqrt(d);
}

float4 polygon_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool surface_is_srgb, float2 transform_scale): SV_Target {
    var poly: PolygonGpu = reinterpret<PolygonGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    float expand = poly.blur_radius * 3.0 + 1.0;
    float2 min_point = poly.bbox_min - float2(expand, expand);
    float2 max_point = poly.bbox_max + float2(expand, expand);
    float2 p = min_point + uv * (max_point - min_point);

    float dist = sd_polygon(p, poly.vert_offset, poly.vert_count);
    float pixel_width = sdf_pixel_width(dist, transform_scale);

    if (poly.stroke_thickness > 0.001) {
        dist = annular(dist, poly.stroke_thickness);
    }

    float alpha;
    if (poly.blur_radius > 0.5) {
        alpha = 1.0 / (1.0 + exp(1.7 * dist / poly.blur_radius));
    } else {
        alpha = sdf_alpha_px(dist, pixel_width);
    }

    if (alpha < 0.001) {
        discard;
    }

    var grad: GradientGpu = reinterpret<GradientGpu>(shapes.resources[poly.gradient_index]);
    float4 color;
    if (grad.gradient_type == 1) {
        float2 dir = grad.p1 - grad.p0;
        float t = dot(p - grad.p0, dir) / max(dot(dir, dir), 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else if (grad.gradient_type == 2) {
        float t = (length(p - grad.p0) - grad.p1.y) / max(grad.p1.x - grad.p1.y, 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else {
        color = grad.color_start;
    }

    if (surface_is_srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    if (poly.texture_index != 0xFFFFFFFFu) {
        TextureGpu tex = reinterpret<TextureGpu>(shapes.resources[poly.texture_index]);
        float2 shape_sz = poly.bbox_max - poly.bbox_min;
        float2 local_uv = (p - poly.bbox_min) / max(shape_sz, float2(1e-6, 1e-6));
        color *= sample_texture(tex, local_uv, shape_sz, p, poly.blur_radius, surface_is_srgb);
    }

    return float4(color.rgb, color.a * alpha);
}

void hexagon_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var hex: HexagonGpu = reinterpret<HexagonGpu>(shapes.primitives[instanceIndex]);

    // Create bounding box for the hexagon, expanded for blur falloff and corner rounding
    float blur_margin = hex.blur_radius * 3.0;
    float extent = hex.size + blur_margin + hex.corner_radius;
    float2 top_left = hex.center - float2(extent, extent);
    float2 size = float2(extent * 2.0, extent * 2.0);

    quad_vertex(top_left, size, vertexIndex, resolution, position, uv);
    screen_pos = top_left + uv * size;
}

// SDF for regular hexagon (flat-top orientation by default)
// r = distance from center to edge
float sd_hexagon(float2 p, float r) {
    const float3 k = float3(-0.866025404, 0.5, 0.577350269);
    p = abs(p);
    p -= 2.0 * min(dot(k.xy, p), 0.0) * k.xy;
    p -= float2(clamp(p.x, -k.z * r, k.z * r), r);
    return length(p) * sign(p.y);
}

float4 hexagon_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool surface_is_srgb, float2 transform_scale): SV_Target {
    var hex: HexagonGpu = reinterpret<HexagonGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    // Convert UV to position relative to hexagon center, accounting for blur-expanded bounding quad
    float blur_margin = hex.blur_radius * 3.0;
    float extent = (hex.size + blur_margin + hex.corner_radius) * 1.1547;
    float2 p = (uv - 0.5) * 2.0 * extent;

    // Apply rotation
    float cos_r = cos(hex.rotation);
    float sin_r = sin(hex.rotation);
    float2 rotated_p = float2(
        p.x * cos_r - p.y * sin_r,
        p.x * sin_r + p.y * cos_r
    );

    // Calculate distance to hexagon
    float dist = sd_hexagon(rotated_p, hex.size);
    float pixel_width = sdf_pixel_width(dist, transform_scale);

    if (hex.corner_radius > 0.001) {
        dist -= hex.corner_radius;
    }
    if (hex.stroke_thickness > 0.001) {
        dist = annular(dist, hex.stroke_thickness);
    }

    float alpha;
    if (hex.blur_radius > 0.5) {
        alpha = 1.0 / (1.0 + exp(1.7 * dist / hex.blur_radius));
    } else {
        alpha = sdf_alpha_px(dist, pixel_width);
    }

    if (alpha < 0.001) {
        discard;
    }

    // Calculate gradient color
    var grad: GradientGpu = reinterpret<GradientGpu>(shapes.resources[hex.gradient_index]);
    float2 pixel_pos_hex = p + hex.center;
    float4 color;
    if (grad.gradient_type == 1) {
        float2 dir = grad.p1 - grad.p0;
        float t = dot(pixel_pos_hex - grad.p0, dir) / max(dot(dir, dir), 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else if (grad.gradient_type == 2) {
        float t = (length(pixel_pos_hex - grad.p0) - grad.p1.y) / max(grad.p1.x - grad.p1.y, 0.001);
        color = gradient_oklab(grad.color_start, grad.color_end, clamp(t, 0.0, 1.0));
    } else {
        color = grad.color_start;
    }

    if (surface_is_srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    // Sample texture if enabled (texture_page != 0xFFFFFFFF)
    if (hex.texture_index != 0xFFFFFFFFu) {
        TextureGpu tex = reinterpret<TextureGpu>(shapes.resources[hex.texture_index]);
        // Map p (in the 1.1547-scaled space) back to 0-1 over the original bounding box
        float2 shape_sz = float2(hex.size * 2.0);
        float2 local_uv = (p * 0.866025 + float2(hex.size)) / shape_sz;
        color *= sample_texture(tex, local_uv, shape_sz, pixel_pos_hex, hex.blur_radius, surface_is_srgb);
    }

    return float4(color.rgb, color.a * alpha);
}

void quadratic_bezier_vertex(
    uint instanceIndex,
    uint vertexIndex,
    float2 resolution,
    out float4 position,
    out float2 uv,
    out float2 screen_pos,
) {
    var seg: QuadraticBezierGpu = reinterpret<QuadraticBezierGpu>(shapes.primitives[instanceIndex]);

    // Create bounding box for the quadratic bezier, expanded for blur falloff
    float half_thickness = seg.thickness * 0.5;
    float blur_margin = seg.blur_radius * 3.0;
    float2 min_point = min(seg.p0, min(seg.p1, seg.p2)) - float2(half_thickness + blur_margin, half_thickness + blur_margin);
    float2 max_point = max(seg.p0, max(seg.p1, seg.p2)) + float2(half_thickness + blur_margin, half_thickness + blur_margin);

    float2 top_left = min_point;
    float2 size = max_point - min_point;

    quad_vertex(top_left, size, vertexIndex, resolution, position, uv);
    screen_pos = top_left + uv * size;
}

// True quadratic Bezier SDF using analytic cubic solution
// B(t) = (1-t)²·p0 + 2(1-t)t·p1 + t²·p2
float sd_quadratic_bezier(float2 pos, float2 p0, float2 p1, float2 p2) {
    float2 a = p1 - p0;
    float2 b = p0 - 2.0 * p1 + p2;
    float2 c = a * 2.0;
    float2 d = p0 - pos;

    // Cubic coefficients for closest point: dot(B'(t), B(t) - pos) = 0
    float bb = dot(b, b);

    // Handle degenerate case (collinear points -> line segment)
    if (bb < 0.0001) {
        // Fallback to line segment p0 -> p2
        float2 e = p2 - p0;
        float t = clamp(dot(pos - p0, e) / (dot(e, e) + 0.0001), 0.0, 1.0);
        return length(pos - (p0 + e * t));
    }

    float kk = 1.0 / bb;
    float kx = kk * dot(a, b);
    float ky = kk * (2.0 * dot(a, a) + dot(d, b)) / 3.0;
    float kz = kk * dot(d, a);

    float p = ky - kx * kx;
    float q = kx * (2.0 * kx * kx - 3.0 * ky) + kz;
    float p3 = p * p * p;
    float h = q * q + 4.0 * p3;

    float res;

    if (h >= 0.0) {
        // One real root
        h = sqrt(h);
        float2 x = (float2(h, -h) - q) * 0.5;
        float2 uv = sign(x) * pow(abs(x), float2(1.0/3.0, 1.0/3.0));
        float t = clamp(uv.x + uv.y - kx, 0.0, 1.0);
        float2 qv = d + (c + b * t) * t;
        res = dot(qv, qv);
    } else {
        // Three real roots - need to check all
        float z = sqrt(-p);
        float v = acos(q / (p * z * 2.0)) / 3.0;
        float m = cos(v);
        float n = sin(v) * 1.732050808; // sqrt(3)

        float3 t = clamp(float3(m + m, -n - m, n - m) * z - kx, float3(0.0), float3(1.0));

        float2 qx = d + (c + b * t.x) * t.x;
        float2 qy = d + (c + b * t.y) * t.y;
        float2 qz = d + (c + b * t.z) * t.z;

        float dx = dot(qx, qx);
        float dy = dot(qy, qy);
        float dz = dot(qz, qz);

        res = min(dx, min(dy, dz));
    }

    return sqrt(res);
}

float4 quadratic_bezier_fragment(uint primitiveIndex, uint clipRectIndex, float2 uv, float2 screen_pos, bool srgb, float2 transform_scale): SV_Target {
    var seg: QuadraticBezierGpu = reinterpret<QuadraticBezierGpu>(shapes.primitives[primitiveIndex]);
    var clip: ClipRect = reinterpret<ClipRect>(shapes.resources[clipRectIndex].a);

    if (screen_pos.x < clip.x_clip.x || screen_pos.x > clip.x_clip.y ||
        screen_pos.y < clip.y_clip.x || screen_pos.y > clip.y_clip.y) {
        discard;
    }

    // Convert UV to world position, accounting for blur-expanded bounding quad
    float half_thickness = seg.thickness * 0.5;
    float blur_margin = seg.blur_radius * 3.0;
    float2 min_point = min(seg.p0, min(seg.p1, seg.p2)) - float2(half_thickness + blur_margin, half_thickness + blur_margin);
    float2 max_point = max(seg.p0, max(seg.p1, seg.p2)) + float2(half_thickness + blur_margin, half_thickness + blur_margin);

    float2 top_left = min_point;
    float2 size = max_point - min_point;

    float2 p = top_left + uv * size;

    if (dot(p, float2(cos(seg.cuts.x), sin(seg.cuts.x))) > seg.cuts.y ||
        dot(p, float2(cos(seg.cuts.z), sin(seg.cuts.z))) > seg.cuts.w) {
        discard;
    }

    float dist = sd_quadratic_bezier(p, seg.p0, seg.p1, seg.p2) - half_thickness;
    float pixel_width = sdf_pixel_width(dist, transform_scale);

    if (seg.stroke_thickness > 0.001) {
        dist = annular(dist, seg.stroke_thickness);
    }

    float alpha;
    if (seg.blur_radius > 0.5) {
        alpha = 1.0 / (1.0 + exp(1.7 * dist / seg.blur_radius));
    } else {
        alpha = sdf_alpha_px(dist, pixel_width);
    }

    if (alpha < 0.001) {
        discard;
    }

    var grad: GradientGpu = reinterpret<GradientGpu>(shapes.resources[seg.gradient_index]);
    float4 color = grad.color_start;

    if (srgb) {
        color.rgb = srgb_to_linear3(color.rgb);
    }

    if (seg.texture_index != 0xFFFFFFFFu) {
        TextureGpu tex = reinterpret<TextureGpu>(shapes.resources[seg.texture_index]);
        float2 shape_sz = max_point - min_point;
        float2 local_uv = (p - min_point) / max(shape_sz, float2(1e-6, 1e-6));
        color *= sample_texture(tex, local_uv, shape_sz, p, seg.blur_radius, srgb);
    }

    return float4(color.rgb, alpha * color.a);
}
