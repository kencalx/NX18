// Shared NX 18 ReShade FX header: standard fullscreen triangle VertexShader + BackBuffer + uniforms.
#pragma once

texture2D BackBufferTex : COLOR;
sampler2D BackBuffer
{
    Texture = BackBufferTex;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
    AddressU = CLAMP;
    AddressV = CLAMP;
};

uniform float4 u_crop_rect;   // xy = offset, zw = size in UV
uniform float4 u_crop_edge;   // xy = min texel center UV, zw = max texel center UV
uniform float4 u_metrics;     // xy = 1/src_size, zw = output_size_px
uniform float4 u_params;      // x = strength (default 1.0), y = frame_count, zw = reserved

void PostProcessVS(in uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD)
{
    texcoord.x = (id == 2) ? 2.0 : 0.0;
    texcoord.y = (id == 1) ? 2.0 : 0.0;
    position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}
