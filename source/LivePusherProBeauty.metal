#include <metal_stdlib>
using namespace metal;

// Conservative, face-region-only real-time treatment. Coordinates and all controls are supplied by Vue.
kernel void lppBeauty(texture2d<half, access::read> src [[texture(0)]],
                      texture2d<half, access::write> dst [[texture(1)]],
                      constant float4 &beauty [[buffer(0)]],
                      constant float4 &color [[buffer(1)]],
                      constant float4 *faces [[buffer(2)]],
                      constant uint &faceCount [[buffer(3)]],
                      constant float2 &geom [[buffer(4)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= src.get_width() || gid.y >= src.get_height()) return;
    uint2 sourceGid = gid;
    if (color.w > 0.5) sourceGid.x = src.get_width() - 1 - gid.x;
    float4 c = float4(src.read(sourceGid));
    float2 uv = float2(sourceGid) / float2(src.get_width(), src.get_height());
    float faceMask = 0.0;
    // geom.x = 纹理宽/高。归一化 uv 在 9:16 画面上 x 方向被压缩，
    // 直接用 uv 算椭圆会得到一个在屏幕上被拉长的面具，眼睛/嘴保护位置也会偏。
    // 先把 x 乘回宽高比，所有距离计算就在"等比例空间"里进行。
    float aspect = max(geom.x, 0.0001);
    float2 uvc = float2(uv.x * aspect, uv.y);
    for (uint i = 0; i < faceCount; ++i) {
        float4 f = faces[i];
        float2 fc = float2(f.x * aspect, f.y);
        float2 fs = max(float2(f.z * aspect, f.w), float2(0.0001));
        float2 p = (uvc - fc) / fs;
        // Exclude hairline and face outline; feather the oval to avoid a visible boundary.
        float d = length((p - float2(0.5, 0.53)) * float2(1.0, 1.18));
        float m = (1.0 - smoothstep(0.42, 0.56, d)) * step(0.02, p.y) * step(p.y, 0.92);
        float eyes = max(smoothstep(0.105, 0.16, length((p - float2(0.32,0.37)) * float2(1.0,1.5))),
                         smoothstep(0.105, 0.16, length((p - float2(0.68,0.37)) * float2(1.0,1.5))));
        float mouth = smoothstep(0.11, 0.17, length((p - float2(0.5,0.73)) * float2(1.15,1.0)));
        faceMask = max(faceMask, m * eyes * mouth);
    }
    float r = c.r, g = c.g, b = c.b;
    float skin = smoothstep(0.015, 0.075, r - b) * smoothstep(0.02, 0.12, r - g + 0.035) * step(b, r * 0.96);
    float lum = dot(c.rgb, float3(0.2126, 0.7152, 0.0722));
    float skinMask = faceMask * skin * (1.0 - smoothstep(0.72, 0.98, lum));

    float4 sum = c; float weight = 1.0;
    for (int k = -1; k <= 1; k += 2) {
        float4 n1 = float4(src.read(uint2(clamp(int2(sourceGid) + int2(k, 0), int2(0), int2(src.get_width()-1, src.get_height()-1)))));
        float4 n2 = float4(src.read(uint2(clamp(int2(sourceGid) + int2(0, k), int2(0), int2(src.get_width()-1, src.get_height()-1)))));
        float l1 = dot(n1.rgb, float3(0.2126,0.7152,0.0722));
        float l2 = dot(n2.rgb, float3(0.2126,0.7152,0.0722));
        float w1 = exp(-abs(l1-lum)*18.0), w2 = exp(-abs(l2-lum)*18.0);
        sum += n1*w1 + n2*w2; weight += w1+w2;
    }
    float4 soft = sum / weight;
    c.rgb = mix(c.rgb, soft.rgb, clamp(beauty.x,0.0,1.0) * skinMask * 0.72);
    // Highlight roll-off limits skin lift and protects specular jewelry/bright backgrounds.
    float lift = clamp(beauty.y,0.0,1.0) * skinMask * (1.0-smoothstep(0.58,0.94,lum)) * 0.12;
    c.rgb += (1.0-c.rgb) * lift;
    c.r += beauty.z * skinMask * 0.018;
    c.rgb += (c.rgb - soft.rgb) * clamp(beauty.w,0.0,1.0) * skinMask * 0.16;

    float warmth = clamp(color.x,-1.0,1.0);
    c.r += warmth * 0.025; c.b -= warmth * 0.025;
    float sat = clamp(color.y,-1.0,1.0);
    float y = dot(c.rgb,float3(0.2126,0.7152,0.0722));
    c.rgb = mix(float3(y), c.rgb, 1.0 + sat * 0.22);
    // Vue business presets: subtle grade, never a full-frame exposure lift.
    if (color.z == 1.0) { c.r += 0.012; c.g += 0.004; }
    else if (color.z == 2.0) { c.b += 0.012; c.r -= 0.004; }
    else if (color.z == 3.0) { c.rgb = mix(float3(y),c.rgb,1.08); }
    else if (color.z == 4.0) { c.g += 0.008; c.b += 0.004; }
    else if (color.z == 5.0) { c.r += 0.008; c.g += 0.004; }
    else if (color.z == 6.0) { c.rgb = mix(float3(y), c.rgb, 0.97); }
    // 7 = clothing 服饰：旧版 Swift 侧允许传 "clothing"，kernel 却没有分支，
    // 用户选服饰滤镜会静默落到自然色，等于没选。这里补回：轻提对比与饱和，突出面料质感。
    else if (color.z == 7.0) {
        c.rgb = (c.rgb - 0.5) * 1.04 + 0.5;
        c.rgb = mix(float3(y), c.rgb, 1.04);
    }
    else if (color.z == 8.0) { c.r += 0.006; c.g += 0.002; }
    dst.write(half4(clamp(c,0.0,1.0)), gid);
}
