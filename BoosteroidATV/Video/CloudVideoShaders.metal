#include <metal_stdlib>
using namespace metal;

struct VideoVertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct VideoUniforms {
    float4 uvRect;      // left, top, right, bottom
    float4 conversion; // yScale, rCr, gCb, gCr
    float4 offsets;    // bCb, yOffset, chromaOffset, unused
};

vertex VideoVertexOut cloudVideoVertex(
    uint vertexID [[vertex_id]],
    constant VideoUniforms &uniforms [[buffer(0)]]) {
    constexpr float2 positions[] = {
        float2(-1.0, -1.0), float2(1.0, -1.0),
        float2(-1.0,  1.0), float2(1.0,  1.0)
    };
    constexpr float2 corners[] = {
        float2(0.0, 1.0), float2(1.0, 1.0),
        float2(0.0, 0.0), float2(1.0, 0.0)
    };

    VideoVertexOut out;
    out.position = float4(positions[vertexID], 0.0, 1.0);
    out.texCoord = mix(uniforms.uvRect.xy, uniforms.uvRect.zw, corners[vertexID]);
    return out;
}

fragment half4 cloudVideoFragment(
    VideoVertexOut in [[stage_in]],
    texture2d<float> lumaTexture [[texture(0)]],
    texture2d<float> chromaTexture [[texture(1)]],
    sampler videoSampler [[sampler(0)]],
    constant VideoUniforms &uniforms [[buffer(0)]]) {
    const float ySample = lumaTexture.sample(videoSampler, in.texCoord).r;
    const float2 chroma = chromaTexture.sample(videoSampler, in.texCoord).rg
        - uniforms.offsets.zz;
    const float y = max(0.0, ySample - uniforms.offsets.y) * uniforms.conversion.x;
    const float3 rgb = float3(
        y + uniforms.conversion.y * chroma.y,
        y + uniforms.conversion.z * chroma.x + uniforms.conversion.w * chroma.y,
        y + uniforms.offsets.x * chroma.x
    );
    return half4(half3(saturate(rgb)), 1.0h);
}
