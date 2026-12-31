// NX 18 ReShade FX Preset: Edge-Preserving 4-Tap IGN Skybox & Gradient Deband
// Clean-room MIT-licensed preset compiled via dm/gfx/tools/reshadefx_bin/reshadefx -> SPIR-V -> MSL 4.1.
#include "NX18ReShade.fxh"

float ign(float2 p)
{
    return frac(52.9829189 * frac(dot(p, float2(0.06711056, 0.00583715))));
}

float4 PS_Deband(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    float2 uv = clamp(texcoord * u_crop_rect.zw + u_crop_rect.xy, u_crop_edge.xy, u_crop_edge.zw);
    float4 src = tex2D(BackBuffer, uv);
    float3 orig = src.rgb;

    float2 px = texcoord * max(u_metrics.zw, float2(1280.0, 720.0));
    float phase = frac(u_params.y * 0.61803398875);
    float h = ign(px + phase * 17.0);
    float ang = h * 6.2831853;
    float radius = (2.0 + 10.0 * ign(px.yx + 31.7 + phase * 13.0));
    float2 dir = float2(cos(ang), sin(ang)) * radius * u_metrics.xy;
    float2 orth = float2(-dir.y, dir.x);

    float3 s0 = tex2D(BackBuffer, clamp(uv + dir, u_crop_edge.xy, u_crop_edge.zw)).rgb;
    float3 s1 = tex2D(BackBuffer, clamp(uv - dir, u_crop_edge.xy, u_crop_edge.zw)).rgb;
    float3 s2 = tex2D(BackBuffer, clamp(uv + orth, u_crop_edge.xy, u_crop_edge.zw)).rgb;
    float3 s3 = tex2D(BackBuffer, clamp(uv - orth, u_crop_edge.xy, u_crop_edge.zw)).rgb;

    float3 avg = (s0 + s1 + s2 + s3) * 0.25;
    float3 max_d = max(max(abs(s0 - orig), abs(s1 - orig)), max(abs(s2 - orig), abs(s3 - orig)));
    float edge_d = max(max_d.r, max(max_d.g, max_d.b));

    // Only smooth shallow 8-bit banding steps (< 5.5/255); leave textures and HUD untouched.
    float w = 1.0 - smoothstep(0.012, 0.024, edge_d);
    float3 smoothed = lerp(orig, avg, w * 0.85);

    // Subtle triangular 8-bit dither prevents re-quantization bands.
    float dither = (ign(px + 5.5) - ign(px + 19.3)) * (0.75 / 255.0);
    float3 filtered = saturate(smoothed + dither);

    float strength = saturate(u_params.x > 0.0 ? u_params.x : 1.0);
    return float4(lerp(orig, filtered, strength), src.a);
}

technique NX18_Deband
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Deband;
    }
}
