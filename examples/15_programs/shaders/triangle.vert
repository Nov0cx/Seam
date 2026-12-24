#version 450
layout(location = 0) in vec2 inPos;
layout(location = 1) in vec3 inColor;
layout(location = 0) out vec3 outColor;
layout(push_constant) uniform Constants { float angle; float aspect; } pc;

void main() {
    float s = sin(pc.angle), c = cos(pc.angle);
    vec2 p = vec2(inPos.x * c - inPos.y * s, inPos.x * s + inPos.y * c);
    outColor = inColor;
    gl_Position = vec4(p.x / pc.aspect, p.y, 0.0, 1.0);
}
