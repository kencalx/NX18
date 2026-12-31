// NX 18 ReShade FX Preset: Cinema Warm (filmic S-curve + split-tone + subtle vignette)
// Clean-room MIT-licensed preset compiled via dm/gfx/tools/reshadefx_bin/reshadefx -> SPIR-V -> MSL 4.1.
#include "NX18ReShade.fxh"

float4 PS_CinemaWarm(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    float2 uv = clamp(texcoord * u_crop_rect.zw + u_crop_rect.xy, u_crop_edge.xy, u_crop_edge.zw);
    float4 src = tex2D(BackBuffer, uv);
    float3 c = src.rgb;

    // Gentle filmic S-curve contrast without crushing dark detail.
    float3 scurve = c * c * (3.0 - 2.0 * c);
    float3 graded = lerp(c, scurve, 0.22);

    // Split-tone: cool slate shadows, warm golden highlights.
    float luma = dot(graded, float3(0.2126, 0.7152, 0.0722));
    float3 shadow_tint = float3(0.96, 0.99, 1.04);
    float3 hi_tint = float3(1.04, 1.01, 0.95);
    graded *= lerp(shadow_tint, hi_tint, smoothstep(0.18, 0.82, luma));

    // Soft cinema lens vignette.
    float2 p = texcoord * 2.0 - 1.0;
    float vig = 1.0 - dot(p, p) * 0.09;
    float3 filtered = saturate(graded * vig);

    float strength = saturate(u_params.x > 0.0 ? u_params.x : 1.0);
    return float4(lerp(c, filtered, strength), src.a);
}

technique NX18_CinemaWarm
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_CinemaWarm;
    }
}
