// NX 18 ReShade FX Preset: Perceptual Vibrance (skin-tone and highlight-safe color pop)
// Clean-room MIT-licensed preset compiled via dm/gfx/tools/reshadefx_bin/reshadefx -> SPIR-V -> MSL 4.1.
#include "NX18ReShade.fxh"

float4 PS_Vibrance(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    float2 uv = clamp(texcoord * u_crop_rect.zw + u_crop_rect.xy, u_crop_edge.xy, u_crop_edge.zw);
    float4 src = tex2D(BackBuffer, uv);
    float3 c = src.rgb;

    float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
    float max_c = max(c.r, max(c.g, c.b));
    float min_c = min(c.r, min(c.g, c.b));
    float sat = max_c - min_c;

    // Protect warm skin tones (R > G > B) and already highly saturated pixels from clipping.
    float skin_guard = saturate((c.r - c.g) * 2.5) * saturate((c.g - c.b) * 2.5);
    float boost = 0.28 * (1.0 - sat) * (1.0 - 0.55 * skin_guard);
    float3 vibrant = saturate(lerp(float3(luma, luma, luma), c, 1.0 + boost));

    float strength = saturate(u_params.x > 0.0 ? u_params.x : 1.0);
    return float4(lerp(c, vibrant, strength), src.a);
}

technique NX18_Vibrance
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Vibrance;
    }
}
