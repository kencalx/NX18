#version 300 es

struct _12
{
    vec4 _m0;
    vec4 _m1;
};

vec3 _40;
bool _124;
float _128;

out vec2 v_uv;

void main()
{
    float _6046 = float((gl_VertexID << 1) & 2);
    float _6048 = float(gl_VertexID & 2);
    v_uv.x = _6046;
    v_uv.y = _6048;
    gl_Position = vec4((_6046 * 2.0) - 1.0, 1.0 - (_6048 * 2.0), 0.0, 1.0);
}

