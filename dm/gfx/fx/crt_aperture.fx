// NX 18 ReShade FX Preset: CRT Aperture Grille + Scanlines + Subtle Horizontal Halation
// Clean-room MIT-licensed preset compiled via dm/gfx/tools/reshadefx_bin/reshadefx -> SPIR-V -> MSL 4.1.
#include "NX18ReShade.fxh"

float2 clamp_crop(float2 uv)
{
    return clamp(uv, u_crop_edge.xy, u_crop_edge.zw);
}

float4 PS_CrtAperture(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    float2 uv = texcoord * u_crop_rect.zw + u_crop_rect.xy;
    float2 dx = float2(u_metrics.x, 0.0);
    float4 center = tex2D(BackBuffer, clamp_crop(uv));
    float3 left_s = tex2D(BackBuffer, clamp_crop(uv - dx)).rgb;
    float3 right_s = tex2D(BackBuffer, clamp_crop(uv + dx)).rgb;

    // Subtle horizontal phosphor halation preserves bright highlights without smearing text.
    float3 col = center.rgb * 0.84 + (left_s + right_s) * 0.08;

    // Scanline intensity modulated by pixel luminance so bright areas bloom slightly into gaps.
    float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
    float scan_y = texcoord.y * max(u_metrics.w * 0.5, 240.0) * 3.14159265;
    float scan_wave = 0.5 + 0.5 * cos(scan_y * 2.0);
    float scan_depth = lerp(0.28, 0.10, saturate(luma));
    float scan = 1.0 - scan_depth * (1.0 - scan_wave);

    // Fine RGB aperture grille triad along horizontal output pixels.
    float px = floor(texcoord.x * max(u_metrics.z, 320.0));
    float triad = frac(px / 3.0);
    float3 mask = float3(1.0, 1.0, 1.0);
    if (triad < 0.333)
        mask = float3(1.06, 0.96, 0.96);
    else if (triad < 0.666)
        mask = float3(0.96, 1.06, 0.96);
    else
        mask = float3(0.96, 0.96, 1.06);

    float3 filtered = saturate(col * scan * mask * 1.08);
    float strength = saturate(u_params.x > 0.0 ? u_params.x : 1.0);
    return float4(lerp(center.rgb, filtered, strength), center.a);
}

technique NX18_CRT_Aperture
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_CrtAperture;
    }
}
