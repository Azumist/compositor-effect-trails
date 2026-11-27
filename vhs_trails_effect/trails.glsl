#[compute]
#version 450

#define FLAG_FIRST_FRAME uint(1 << 0)
#define FLAG_LIGHTEN uint(1 << 1)
#define FLAG_ADDITIVE uint(1 << 2)
#define FLAG_SCREEN uint(1 << 3)

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0, rgba16f) restrict writeonly uniform image2D color_image;
layout(set = 1, binding = 0, rgba16f) restrict readonly uniform image2D current_frame_image;
layout(set = 2, binding = 0, rgba16f) restrict readonly uniform image2D trails_pre_buffer;
layout(set = 3, binding = 0, rgba16f) restrict writeonly uniform image2D trails_post_buffer;

layout(push_constant, std430) uniform Params {
    vec2 render_size;
    float flags;
    float decay_factor;
    float trail_intensity;
    float luminance_threshold;
    float _pad0;
    float _pad1;
} params;

void main() {
    ivec2 render_size = ivec2(params.render_size.xy);
    ivec2 texel_coords = ivec2(gl_GlobalInvocationID.xy);

    if ((texel_coords.x >= render_size.x) || (texel_coords.y >= render_size.y)) {
        return;
    }

    vec4 current_color = imageLoad(current_frame_image, texel_coords);
    uint flags = uint(params.flags);

    if (bool(flags & FLAG_FIRST_FRAME)) {
        // display current frame without trails, clear post buffer and fill it black
        imageStore(color_image, texel_coords, current_color); 
        imageStore(trails_post_buffer, texel_coords, vec4(vec3(0), 1.0));
        return;
    }

    vec4 trail_color = imageLoad(trails_pre_buffer, texel_coords);

    // luminance threshold
    float trail_luminance = dot(trail_color.rgb, vec3(0.299, 0.587, 0.114));
    float t = params.luminance_threshold;
    trail_color.rgb *= smoothstep(t, max(t * 2.0, t + 1e-4), trail_luminance);

    // decay
    trail_color *= params.decay_factor;

    // blending
    vec3 current = current_color.rgb;
    vec3 trail = trail_color.rgb * params.trail_intensity;
    vec3 blended;

    // branching here is non issue because all screen fragments are undergoind the same trasnformation depending on the flag
    // script ensures only one of these flags is active at a time
    if (bool(flags & FLAG_ADDITIVE)) {
        blended = current + trail;
    } else if (bool(flags & FLAG_SCREEN)) {
        // screen formula: a + b - a * b == a + b(1 - a)
        // clamped to keeps the HDR values above 1
        blended = current + trail * clamp(1.0 - current, 0.0, 1.0);
    } else {
        // lighten
        blended = max(current, trail);
    }

    // compose, keeping the scene's alpha
    imageStore(color_image, texel_coords, vec4(blended, current_color.a));

    // feed post buffer to pre buffer
    imageStore(trails_post_buffer, texel_coords, vec4(max(trail_color.rgb, current), 1.0));
}