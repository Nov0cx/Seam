#version 450
struct Shape {
    vec4 rect;
    vec4 radius;
    vec4 width;
    uint kind, gradient, firstStop, stopCount;
    float angle, blur, unused0, unused1;
};
struct Stop { vec4 color; float at, unused0, unused1, unused2; };

layout(location = 0) in vec2 inPos;
layout(location = 1) in vec2 inUV;
layout(location = 2) in vec4 inColor;
layout(location = 3) flat in uint inShape;
layout(location = 0) out vec4 outColor;
layout(std430, set = 0, binding = 0) readonly buffer Shapes { Shape shapes[]; };
layout(std430, set = 0, binding = 1) readonly buffer Stops { Stop stops[]; };
layout(set = 1, binding = 0) uniform sampler2D image;
layout(push_constant) uniform Constants { vec4 clipRect; vec4 clipRadius; vec2 view; } pc;

float roundedBox(vec2 p, vec4 rect, vec4 radius) {
    vec2 h = rect.zw * 0.5;
    vec2 q = p - rect.xy - h;
    float r = q.x < 0.0 ? (q.y < 0.0 ? radius.x : radius.w) : (q.y < 0.0 ? radius.y : radius.z);
    r = min(r, min(h.x, h.y));
    vec2 d = abs(q) - h + r;
    return min(max(d.x, d.y), 0.0) + length(max(d, 0.0)) - r;
}

vec4 gradientColor(Shape s, vec2 p) {
    vec2 k = (p - s.rect.xy) / max(s.rect.zw, vec2(0.001));
    if (s.gradient == 3u) {
        vec4 top = mix(stops[s.firstStop].color, stops[s.firstStop + 1u].color, k.x);
        vec4 bottom = mix(stops[s.firstStop + 3u].color, stops[s.firstStop + 2u].color, k.x);
        return mix(top, bottom, k.y);
    }
    vec2 h = s.rect.zw * 0.5;
    vec2 q = p - s.rect.xy - h;
    vec2 dir = vec2(cos(s.angle), sin(s.angle));
    float t = s.gradient == 1u ? dot(q, dir) / max(2.0 * dot(h, abs(dir)), 0.001) + 0.5 : length(q / max(h, vec2(0.001)));
    vec4 c = stops[s.firstStop].color;
    for (uint i = 1u; i < s.stopCount; i++) {
        Stop a = stops[s.firstStop + i - 1u];
        Stop b = stops[s.firstStop + i];
        if (t >= a.at) c = mix(a.color, b.color, clamp((t - a.at) / max(b.at - a.at, 0.0001), 0.0, 1.0));
    }
    return c;
}

void main() {
    Shape s = shapes[inShape];
    vec4 color = inColor;
    if (s.gradient != 0u) color *= gradientColor(s, inPos);
    if (s.kind >= 1u && s.kind <= 5u) {
        float d = roundedBox(inPos, s.rect, s.radius);
        float cover = clamp(0.5 - d, 0.0, 1.0);
        if (s.kind == 2u) {
            vec4 inner = vec4(s.rect.xy + s.width.xy, max(s.rect.zw - s.width.xy - s.width.zw, vec2(0.0)));
            vec4 r = max(s.radius - vec4(max(s.width.x, s.width.y), max(s.width.z, s.width.y), max(s.width.z, s.width.w), max(s.width.x, s.width.w)), vec4(0.0));
            float hole = inner.z > 0.0 && inner.w > 0.0 ? clamp(0.5 - roundedBox(inPos, inner, r), 0.0, 1.0) : 0.0;
            cover = max(cover - hole, 0.0);
        } else if (s.kind == 3u) {
            cover = 1.0 - smoothstep(-s.blur, s.blur + 0.001, d);
        } else if (s.kind == 4u) {
            cover *= smoothstep(-s.blur - 0.001, 0.0, d);
        } else if (s.kind == 5u) {
            color *= texture(image, inUV);
        }
        color.a *= cover;
    } else if (s.kind == 6u) {
        color.a *= texture(image, inUV).r;
    } else if (s.kind == 7u) {
        float v = texture(image, inUV).r;
        float w = max(fwidth(v), 0.0001);
        color.a *= clamp((v - 0.5) / w + 0.5, 0.0, 1.0);
    } else if (s.kind == 8u) {
        color = texture(image, inUV) * vec4(1.0, 1.0, 1.0, color.a);
    }
    if (pc.clipRadius != vec4(0.0)) color.a *= clamp(0.5 - roundedBox(inPos, pc.clipRect, pc.clipRadius), 0.0, 1.0);
    outColor = color;
}