#include <metal_stdlib>
using namespace metal;

// 珠宝直播美颜 v2（单 pass：读 → 算 → 写）
// 与 v1 的差别：
//  1) 磨皮从 1px 十字采样升级为「双尺度 + 边缘保持」双边滤波，1080p 下才看得出效果
//  2) 无脸时不再直接归零，退化为肤色区域 + 半强度，避免"拉了滑块完全没反应"
//  3) 美白改成保色相的亮度曲线（按比例放缩 RGB），不再靠加白，暗部不发灰、高光不糊
//  4) 锐化改为亮度域非锐化掩模，皮肤降权、珠宝满权重，翡翠与金饰的细节能留住
// 坐标与强度全部由 Vue 传入，kernel 只负责像素运算。

static inline float lumaOf(float4 c) {
    return dot(c.rgb, float3(0.2126, 0.7152, 0.0722));
}

// 8 方向双边采样（手写展开，避免局部数组动态下标带来的编译/性能风险）
// 亮度差越大权重越小，等价于保边模糊：眼睛、金饰边缘不会被抹平。
#define LPP_TAP(dx, dy)                                                        \
    {                                                                          \
        int2 q = clamp(p + int2((dx), (dy)) * r, int2(0, 0), hi);               \
        float4 s = float4(src.read(uint2(q)));                                  \
        float w = exp(-fabs(lumaOf(s) - lum) * k);                              \
        sum += s * w;                                                           \
        wsum += w;                                                              \
    }

static inline float4 bilateral8(texture2d<half, access::read> src,
                                int2 p, float lum, int r, float k) {
    const int2 hi = int2(int(src.get_width()) - 1, int(src.get_height()) - 1);
    float4 sum = float4(0.0);
    float wsum = 0.0;
    LPP_TAP(1, 0)
    LPP_TAP(-1, 0)
    LPP_TAP(0, 1)
    LPP_TAP(0, -1)
    LPP_TAP(1, 1)
    LPP_TAP(-1, -1)
    LPP_TAP(1, -1)
    LPP_TAP(-1, 1)
    return sum / max(wsum, 0.0001);
}

kernel void lppBeauty(texture2d<half, access::read> src [[texture(0)]],
                      texture2d<half, access::write> dst [[texture(1)]],
                      constant float4 &beauty [[buffer(0)]],
                      constant float4 &color [[buffer(1)]],
                      constant float4 *faces [[buffer(2)]],
                      constant uint &faceCount [[buffer(3)]],
                      constant float2 &geom [[buffer(4)]],
                      uint2 gid [[thread_position_in_grid]]) {
    const int W = int(src.get_width());
    const int H = int(src.get_height());
    if (int(gid.x) >= W || int(gid.y) >= H) return;

    uint2 sourceGid = gid;
    if (color.w > 0.5) sourceGid.x = src.get_width() - 1 - gid.x;   // 镜像只影响取源位置
    float4 c = float4(src.read(sourceGid));
    float2 uv = float2(sourceGid) / float2(W, H);

    // ── 人脸遮罩 ────────────────────────────────────────────────
    // geom.x = 纹理宽/高。竖屏画面上直接拿 uv 算椭圆会被横向压扁，
    // 先把 x 乘回宽高比，让距离在"等比例空间"里计算。
    float aspect = max(geom.x, 0.0001);
    float2 uvc = float2(uv.x * aspect, uv.y);
    float faceMask = 0.0;
    for (uint i = 0; i < faceCount; ++i) {
        float4 f = faces[i];
        float2 fc = float2(f.x * aspect, f.y);
        float2 fs = max(float2(f.z * aspect, f.w), float2(0.0001));
        float2 p = (uvc - fc) / fs;
        // 关键修复：旧版把 (p-0.5) 直接当距离用，p 在框内是 0~1，
        // 所以 d 最大只有 0.54，而 smoothstep 的归零上界写的是 0.95 ——
        // 等于遮罩在脸框边缘还剩 0.78 的强度，一直往外延伸到 0.45 个脸宽才归零。
        // 那一片正好落在背景和头发上，和框内的脸形成一条完整的椭圆轮廓，
        // 就是线上反馈的"框很明显"。
        // 现在乘 2 把 (p-0.5) 归一化到 [-1,1]，让 d=1 精确等于椭圆边界。
        // 磨皮遮罩走 0.42~1.05：内侧满强度，到框边刚好归零，磨皮本身有纹理变化掩盖边界；
        // 美白另用一套更宽的遮罩（见下面的 maskBeauty）。
        float2 q = (p - float2(0.5, 0.50)) * 2.0;
        float d = length(q * float2(1.0, 1.08));
        // 超宽过渡：从脸心缓慢衰减，到 1.55 倍框才归零。
        // 它现在只负责"脸内多给一点"，不再圈定处理区域，
        // 所以即便边缘仍有变化，也不会勾出椭圆。
        float m = 1.0 - smoothstep(0.10, 1.55, d);
        // 眼嘴降权整段删掉。磨皮下线后它唯一的后果是：
        // 眼睛和嘴唇周围留一圈"没被提亮"的暗斑，远看像一个环。
        faceMask = max(faceMask, m);
    }

    // ── 肤色判定（与遮罩相乘，珠宝与背景不会被涂） ─────────────
    float r = c.r, g = c.g, b = c.b;
    // 判定区间放宽一倍：阈值越陡，脸颊/下颌/脖颈的边界越像贴了一张面具
    float skin = smoothstep(0.005, 0.11, r - b)
               * smoothstep(0.005, 0.16, r - g + 0.035)
               * smoothstep(-0.02, 0.04, r * 0.96 - b);
    // 饱和度上限：K 金 / 玫瑰金在 RGB 上和暖调皮肤几乎同号（r>g>b），
    // 只看色差会被判成皮肤 —— 遮罩铺满全画面后，金手镯、金链子会跟着被磨、
    // 被降锐化，珠宝直播这是硬伤。皮肤饱和度一般 0.2~0.45，纯金 0.5~0.7，
    // 用 0.45~0.60 的软过渡切掉，翡翠（绿主导）、钻石（近中性）本来就判不进皮肤。
    float mx = max(max(r, g), b);
    float mn = min(min(r, g), b);
    // 注意变量名不能叫 sat：181 行以后已经用 sat 表示 color.y 的饱和度档位，
    // 同一函数重复声明会直接编译失败（2026-12-18 云端构建踩过）。
    float skinSat = (mx - mn) / max(mx, 0.001);
    skin *= 1.0 - smoothstep(0.45, 0.60, skinSat);
    float lum = lumaOf(c);
    // 高光压制放宽：直播间打光强，额头和鼻梁的 lum 经常超过 0.72，
    // 旧阈值会把脸上最亮的几块直接踢出遮罩，留下"中间不亮、四周亮"的花脸，
    // 那也是一圈边界感。现在只在接近纯白时才收，过渡也拉长。
    float band = smoothstep(0.0, 0.10, lum) * (1.0 - smoothstep(0.92, 1.0, lum));

    // 人脸只作为连续加成项（faceMask），不再当"勾轮廓"的开关用。
    // 没检出人脸时 faceMask=0，mask 退化为纯肤色权重，全画面口径一致。
    // 关键改动：遮罩不再是"框内 1 / 框外 0"。
    // 基底 0.78 全画面按肤色生效，人脸加成收到 0.14 ——
    // 检测抖动最多改变 15% 的强度，再叠加平滑与 0.6s 保持，运动中也看不出来。
    float skinS = clamp(skin, 0.0, 1.0);
    float mask = (0.78 + 0.14 * faceMask) * skinS * band;

    // ── 美白专用遮罩 ─────────────────────────────────────────────
    // 必须乘满 skinS，不留底噪：留底会把非皮肤的珠宝、背景一起提亮，
    // 翡翠会发白、发淡 —— 上一版这里用 mix(0.82,1.0,skinS)，非皮肤仍有
    // 0.51 的强度，等于整画面美白，已经改掉。
    // 只按肤色走还有个好处：皮肤内部（脸→下巴→脖子→手）权重连续，
    // 不会出现"脸白脖子不白"的色差分界；皮肤与头发/背景的边界是真实轮廓，
    // 不会形成一个椭圆。
    float maskBeauty = (0.88 + 0.10 * faceMask) * skinS * band;

    // ── 双尺度双边模糊（只在需要时才算） ───────────────────────
    // 磨皮默认 2 档（beauty.x≈0.22），此时才算这块；拉到 0 整段采样跳过。
    // 1080p 每帧多十几次纹理读取，A13 以上无压力，A11 以下要看帧率。
    int r1 = max(2, int(round(min(W, H) / 360.0)));   // 1080p ≈ 3px：毛孔、细纹
    int r2 = r1 * 3;                                  // 1080p ≈ 9px：色块、灯斑
    float smoothAmt = clamp(beauty.x, 0.0, 1.0);
    float sharp = clamp(beauty.w, 0.0, 1.0);
    float4 fine = c;
    float4 soft = c;
    if (smoothAmt > 0.001 || sharp > 0.001) {
        fine = bilateral8(src, int2(sourceGid), lum, r1, 24.0);
    }
    if (smoothAmt > 0.001) {
        float4 coarse = bilateral8(src, int2(sourceGid), lum, r2, 12.0);
        soft = mix(fine, coarse, 0.55);
        // 纹理越多（睫毛、发丝、金饰接口）越少磨，保住"看起来还在"的细节
        float detail = clamp(fabs(lum - lumaOf(soft)) * 10.0, 0.0, 1.0);
        // 上限 0.70：超过这个值，即使羽化再宽，脸颊和脖子之间也会被看出"换了一层皮"
        // 力度上限从 0.70 收到 0.62：珠宝直播宁可少磨一点，也不能把货磨糊
        float smoothMix = clamp(smoothAmt * mask * 0.52 * (1.0 - 0.50 * detail), 0.0, 0.62);
        c.rgb = mix(c.rgb, soft.rgb, smoothMix);
    }

    // ── 美白：保色相的亮度提升 ─────────────────────────────────
    // 直接加白会把肤色冲成灰白；这里先提亮度 y，再按比例缩回 RGB（色相、饱和度不变），
    // 最后补一点向亮度的混合，避免高饱和肤色被拉得更艳。
    float wAmt = clamp(beauty.y, 0.0, 1.0);
    if (wAmt > 0.0001 && maskBeauty > 0.0001) {
        float rolloff = 1.0 - smoothstep(0.58, 0.96, lum);
        // 增益同步下调：宽遮罩把作用面积放大了，幅度不变会整体发白
        float gain = wAmt * maskBeauty * (0.045 + 0.105 * rolloff);
        float y2 = lum + gain * (1.0 - lum * 0.85);
        float ratio = clamp(y2 / max(lum, 0.0008), 0.90, 1.60);
        c.rgb = c.rgb * ratio;
        c.rgb = mix(c.rgb, float3(y2), clamp(wAmt * maskBeauty * 0.10, 0.0, 0.20));
    }

    // ── 亮度档位：gamma 曲线提亮，保色相、不冲高光 ─────────────
    // 用 pow 而不是加常数：整体加 0.05 会把黑位抬成灰、把金饰高光直接推爆；
    // gamma 提亮时暗部抬得多、高光抬得少，观感是"画面透起来"而不是"蒙一层白"。
    float bright = clamp(beauty.z, 0.0, 1.0);
    if (bright > 0.0001) {
        float gProtect = 1.0 - 0.30 * smoothstep(0.62, 0.97, lum);   // 越亮越少提
        c.rgb = pow(c.rgb, float3(1.0 - 0.26 * bright * gProtect));
    }

    // ── 锐化：亮度域非锐化掩模，皮肤降权、珠宝满权重 ───────────
    if (sharp > 0.0001) {
        float detailY = lum - lumaOf(fine);
        float skinDamp = mix(1.0, 0.32, clamp(mask, 0.0, 1.0));
        c.rgb += float3(detailY * sharp * skinDamp * 0.85);
    }

    // ── 暖度 / 饱和（Vue 侧业务参数，幅度保持克制） ────────────
    float warmth = clamp(color.x, -1.0, 1.0);
    if (fabs(warmth) > 0.0001) {
        c.r += warmth * 0.030;
        c.b -= warmth * 0.030;
    }
    float sat = clamp(color.y, -1.0, 1.0);
    float yNow = lumaOf(c);
    if (fabs(sat) > 0.0001) {
        c.rgb = mix(float3(yNow), c.rgb, clamp(1.0 + sat * 0.30, 0.0, 2.0));
    }

    // ── 滤镜档位：0 自然 1 暖 2 冷 3 鲜艳 4 翡翠 5 美食 6 珠宝 7 服饰 8 人像
    // 设计原则：不靠"整体加一点 RGB"（那点量在 8bit 下只有 1~2 阶，肉眼几乎看不出），
    // 而是分色调偏移 + 选择性饱和 + 局部对比，每个档位至少 10 阶以上的可辨差异。
    float y0 = lumaOf(c);
    if (color.z == 1.0) {                       // 暖：直播间暖光，肤色更讨喜
        c.r += 0.034 * (1.0 - y0 * 0.55);
        c.g += 0.010 * (1.0 - y0 * 0.55);
        c.b -= 0.020;
        c.rgb = (c.rgb - float3(0.5)) * 1.03 + float3(0.5);
    } else if (color.z == 2.0) {                // 冷：银饰、白底更干净
        c.b += 0.030 * (1.0 - y0 * 0.5);
        c.r -= 0.014;
        c.g += 0.004;
        c.rgb = (c.rgb - float3(0.5)) * 1.04 + float3(0.5);
    } else if (color.z == 3.0) {                // 鲜艳：卖点色差要"跳"
        c.rgb = (c.rgb - float3(0.46)) * 1.10 + float3(0.46);
        c.rgb = mix(float3(lumaOf(c)), c.rgb, 1.18);
    } else if (color.z == 4.0) {                // 翡翠：绿透、压黄
        c.g += 0.024 * (1.0 - y0 * 0.5);
        c.b += 0.012 * (1.0 - y0 * 0.5);
        c.r -= 0.012;
        c.rgb = mix(float3(lumaOf(c)), c.rgb, 1.10);
        c.rgb = pow(clamp(c.rgb, 0.0, 1.0), float3(0.97));   // 中间调微提，显"通透"
    } else if (color.z == 5.0) {                // 美食：暖黄 + 油亮
        c.r += 0.026 * (1.0 - y0 * 0.5);
        c.g += 0.012 * (1.0 - y0 * 0.5);
        c.rgb = (c.rgb - float3(0.48)) * 1.06 + float3(0.48);
        c.rgb = mix(float3(lumaOf(c)), c.rgb, 1.14);
    } else if (color.z == 6.0) {                // 珠宝：硬朗对比，金属锐、石头亮
        c.rgb = (c.rgb - float3(0.48)) * 1.11 + float3(0.48);
        c.rgb = mix(float3(lumaOf(c)), c.rgb, 1.06);
        c.b += 0.006;                           // 一点点冷，钻更白
    } else if (color.z == 7.0) {                // 服饰：面料纹理与颜色都要正
        c.rgb = (c.rgb - float3(0.48)) * 1.06 + float3(0.48);
        c.rgb = mix(float3(lumaOf(c)), c.rgb, 1.12);
    } else if (color.z == 8.0) {                // 人像：轻暖、柔高光、肤色匀
        c.r += 0.014 * (1.0 - y0 * 0.5);
        c.b -= 0.006;
        c.rgb = mix(c.rgb, float3(lumaOf(c)), 0.05);
        c.rgb = pow(clamp(c.rgb, 0.0, 1.0), float3(0.975));
    }

    // ── 高光肩部：任何档位都不让金饰反光死白 ─────────────────
    float yTop = lumaOf(c);
    if (yTop > 0.80) {
        c.rgb /= (1.0 + 0.55 * (yTop - 0.80));
    }

    dst.write(half4(clamp(c, 0.0, 1.0)), gid);
}