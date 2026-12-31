#version 300 es

struct _11
{
    vec4 _m0;
    vec4 _m1;
};

out vec2 v_uv;

void main()
{
    float _1365 = float((gl_VertexID << 1) & 2);
    float _1367 = float(gl_VertexID & 2);
    v_uv.x = _1365;
    v_uv.y = _1367;
    gl_Position = vec4((_1365 * 2.0) - 1.0, 1.0 - (_1367 * 2.0), 0.0, 1.0);
}

