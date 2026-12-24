#version 450
layout(location = 0) in vec2 inPos;
layout(location = 1) in vec2 inUV;
layout(location = 2) in vec4 inColor;
layout(location = 3) in uint inShape;
layout(location = 0) out vec2 outPos;
layout(location = 1) out vec2 outUV;
layout(location = 2) out vec4 outColor;
layout(location = 3) flat out uint outShape;
layout(push_constant) uniform Constants { vec4 clipRect; vec4 clipRadius; vec2 view; } pc;

void main() {
    outPos = inPos;
    outUV = inUV;
    outColor = inColor;
    outShape = inShape;
    gl_Position = vec4(inPos / pc.view * 2.0 - 1.0, 0.0, 1.0);
}