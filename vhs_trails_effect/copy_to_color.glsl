#[vertex]
#version 450

void main() {
    // fullscreen triangle generated from the vertex index, no vertex buffer needed
    vec2 position = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    gl_Position = vec4(position * 2.0 - 1.0, 0.0, 1.0);
}

#[fragment]
#version 450

layout(location = 0) out vec4 frag_color;

layout(set = 0, binding = 0) uniform sampler2D trails_result;

void main() {
    // same size as the color buffer, so every fragment maps to exactly one texel
    frag_color = texelFetch(trails_result, ivec2(gl_FragCoord.xy), 0);
}
