#version 450
// TerrainKernel v33 纯函数内核的 GPU 烘焙版。
// 与 scripts/TerrainKernel.gd / TerrainParams.gd 逐式对应；全环都可用。
// 水系 D8 / 找圈水位仍留在 CPU 叠加层。
// 每个 invocation 输出一个 (顶点, 采样点) 的 vec4：
//   sample 0 -> (h, ocean, temp, moist)
//   sample 1..4 -> 基础高度 h(wx±GRAD_STEP), h(wz±GRAD_STEP)，放在 .x
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(std430, binding = 0) buffer OutBuf { vec4 OutData[]; };
layout(std430, binding = 1) readonly buffer ParamBuf { float U[]; };

// U 索引表（GDScript 侧 TerrainGPUBaker.PARAM_ORDER 必须一致）
// 0 n, 1 cx, 2 cz, 3 step, 4 seed
// 5 warp_amp, 6 warp_l, 7 fbm_rot
// 8 mega_l, 9 mega_oct, 10 mega_contrast, 11 mega_cont, 12 mega_ridge, 13 mega_trench
// 14 meso_l, 15 meso_oct, 16 meso_contrast, 17 meso_cont
// 18 cont_l, 19 cont_oct, 20 cont_amp, 21 land_edge
// 22 temp_l, 23 temp_oct, 24 temp_off0, 25 temp_off1
// 26 moist_l, 27 moist_oct, 28 moist_off0, 29 moist_off1
// 30 climate_grad_scale
// 31 hill_l, 32 hill_oct, 33 hill_amp
// 34 mtn_l, 35 mtn_amp, 36 mtn_comp, 37 mtn_mask_l, 38 mtn_mask_oct
// 39 mtn_hot, 40 mtn_dry, 41 mtn_soft
// 42 orogeny_amp, 43 orogeny_ridge
// 44 trench_l, 45 trench_amp, 46 trench_comp
// 47 erode_l, 48 erode_oct, 49 erode_lac, 50 erode_gain, 51 erode_damp, 52 erode_rot
// 53 erode_amp, 54 erode_hot, 55 erode_dry, 56 erode_soft
// 57 plat_l, 58 plat_oct, 59 plat_thr, 60 plat_width, 61 plat_amp
// 62 plat_cool, 63 plat_wet, 64 plat_soft
// 65 detail_l, 66 detail_oct, 67 detail_amp
// 68 river_on, 69 river_l, 70 river_oct, 71 river_lo, 72 river_w, 73 river_amp
// 74 river_warp_l, 75 river_warp_amp, 76 river_dry, 77 river_soft
// 78 river_ceil, 79 river_soft_h, 80 river_floor
// 81 grad_step, 82 sea_level, 83 mega_amp, 84 meso_amp
// 85 island_on, 86 tag_l, 87 tag_oct, 88 tag_seed, 89 thr, 90 soft, 91 plateau
// 92 amp_l, 93 amp_oct, 94 amp_seed, 95 amp_thr, 96 amp_soft, 97 sea_soft

const float CELL_M = 4.0;

uint hash_i(int ix, int iz, int seed) {
    uint h = uint(ix) * 374761393u + uint(iz) * 668265263u + uint(seed) * 1442695041u;
    h = (h ^ (h >> 13)) * 1274126177u;
    return h ^ (h >> 16);
}
float hash2(int ix, int iz, int seed) {
    return float(hash_i(ix, iz, seed) & 0xFFFFFFFFu) / 4294967295.0;
}
float ss(float t) { t = clamp(t, 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }
float fade(float t) { return t * t * t * (t * (t * 6.0 - 15.0) + 10.0); }
float dfade(float t) { return 30.0 * t * t * (t * (t - 2.0) + 1.0); }

vec3 noised(float x, float z, int seed) {
    int ix = int(floor(x));
    int iz = int(floor(z));
    float fx = x - float(ix);
    float fz = z - float(iz);
    float a = hash2(ix, iz, seed);
    float b = hash2(ix + 1, iz, seed);
    float c = hash2(ix, iz + 1, seed);
    float d = hash2(ix + 1, iz + 1, seed);
    float u = fade(fx);
    float v = fade(fz);
    float du = dfade(fx);
    float dv = dfade(fz);
    float n = (a + (b - a) * u) * (1.0 - v) + (c + (d - c) * u) * v;
    float nx = du * ((b - a) * (1.0 - v) + (d - c) * v);
    float nz = dv * ((c - a) * (1.0 - u) + (d - b) * u);
    return vec3(n, nx, nz);
}
float value_noise(float x, float z, int seed) { return noised(x, z, seed).x; }

float fbm(float x, float z, int seed, int oct, float gain, float lac, float rot) {
    float amp = 1.0;
    float total = 0.0;
    float norm = 0.0;
    float qx = x;
    float qz = z;
    float ca = cos(rot);
    float sa = sin(rot);
    for (int i = 0; i < oct; i++) {
        total += value_noise(qx, qz, seed + i * 1013) * amp;
        norm += amp;
        amp *= gain;
        float nx = (ca * qx - sa * qz) * lac;
        float nz = (sa * qx + ca * qz) * lac;
        qx = nx;
        qz = nz;
    }
    return total / norm;
}
vec3 fbm_d(float x, float z, int seed, int oct) {
    float amp = 1.0;
    float freq = 1.0;
    float total = 0.0;
    float norm = 0.0;
    float dx = 0.0;
    float dz = 0.0;
    for (int i = 0; i < oct; i++) {
        vec3 r = noised(x * freq, z * freq, seed + i * 1013);
        total += r.x * amp;
        dx += r.y * amp * freq;
        dz += r.z * amp * freq;
        norm += amp;
        amp *= 0.5;
        freq *= 2.0;
    }
    return vec3(total / norm, dx / norm, dz / norm);
}
float ridged_fbm(float x, float z, int seed, int oct) {
    float amp = 1.0;
    float total = 0.0;
    float norm = 0.0;
    float qx = x;
    float qz = z;
    float ca = cos(U[7]);
    float sa = sin(U[7]);
    for (int i = 0; i < oct; i++) {
        float n = value_noise(qx, qz, seed + i * 3571);
        float rv = 1.0 - abs(n * 2.0 - 1.0);
        total += rv * rv * amp;
        norm += amp;
        amp *= 0.55;
        float nx = (ca * qx - sa * qz) * 2.1;
        float nz = (sa * qx + ca * qz) * 2.1;
        qx = nx;
        qz = nz;
    }
    return total / norm;
}
float signed_field(int seed, float x, float z, float l, int oct, float contrast, int off, float rot) {
    float n = fbm(x / l, z / l, seed + off, oct, 0.5, 2.0, rot);
    return clamp((n - 0.5) * 2.0 * contrast, -1.0, 1.0);
}
float incremental_fbm(float x, float z, int seed, float comp) {
    float total = 0.0;
    float wsum = 0.0;
    total += 0.55 * fbm(x * 1.0, z * 1.0, seed, 4, 0.5, 2.0, U[7]); wsum += 0.55;
    total += 0.30 * fbm(x * 2.2, z * 2.2, seed + 17, 3, 0.5, 2.0, U[7]); wsum += 0.30;
    total += 0.15 * fbm(x * 4.8, z * 4.8, seed + 34, 2, 0.5, 2.0, U[7]); wsum += 0.15;
    return (total / wsum) * comp;
}
vec2 warp(int seed, float x, float z) {
    float a = U[5];
    float l = U[6];
    float qx = x + a * 2.0 * (fbm(x / l, z / l, seed + 101, 2, 0.5, 2.0, U[7]) - 0.5);
    float qz = z + a * 2.0 * (fbm(x / l + 7.3, z / l - 3.1, seed + 102, 2, 0.5, 2.0, U[7]) - 0.5);
    return vec2(qx, qz);
}
float continent(int seed, float x, float z) {
    return fbm(x / U[18], z / U[18], seed + 201, int(U[19]), 0.5, 2.0, U[7]) * 2.0 - 1.0;
}
vec4 climate(int seed, float x, float z) {
    vec3 rT = fbm_d(x / U[22] + U[24], z / U[22] + U[25], seed + 301, int(U[23]));
    vec3 rM = fbm_d(x / U[26] + U[28], z / U[26] + U[29], seed + 302, int(U[27]));
    return vec4(rT.x, rM.x, rT.y / U[22], rT.z / U[22]);
}
float erosion_shape(int seed, float x, float z) {
    float a = 0.0;
    float b = 1.0;
    float norm = 0.0;
    float gx = 0.0;
    float gz = 0.0;
    float inv_l = 1.0 / U[47];
    float qx = x * inv_l;
    float qz = z * inv_l;
    float ca = cos(U[52]);
    float sa = sin(U[52]);
    for (int i = 0; i < int(U[48]); i++) {
        vec3 r = noised(qx, qz, seed + 1301 * i);
        gx += r.y;
        gz += r.z;
        a += b * (2.0 * r.x - 1.0) / (1.0 + U[51] * (gx * gx + gz * gz));
        norm += b;
        b *= U[50];
        float nx = (ca * qx - sa * qz) * U[49];
        float nz = (sa * qx + ca * qz) * U[49];
        qx = nx;
        qz = nz;
    }
    return a / norm;
}
float plateau_shape(int seed, float x, float z) {
    float n = fbm(x / U[57], z / U[57], seed + 501, int(U[58]), 0.5, 2.0, U[7]);
    return ss((n - U[59]) / U[60]);
}
// TerrainParams.island_fields / mask_at 的 GPU 版。
// 注意 x,z 是【未 warp 的世界格坐标】，与 GDScript 调用 mask_at(s, wx/CELL_M, wz/CELL_M) 一致。
float island_mask(int seed, float x, float z) {
    if (U[85] < 0.5) return 1.0;
    float n = fbm(x / U[86], z / U[86], seed + int(U[88]), int(U[87]), 0.5, 2.0, U[7]);
    float a = fbm(x / U[92], z / U[92], seed + int(U[94]), int(U[93]), 0.5, 2.0, U[7]);
    float u = ss((n - U[89]) / U[90]);
    float amp = 0.55 + 0.45 * ss((a - U[95]) / U[96]);
    float fall = max(1e-6, 1.0 - U[91]);
    return ss((u - fall) / fall) * amp;
}
float river_band(int seed, float x, float z) {
    float l = U[74];
    float wa = U[75];
    float wx = x + wa * 2.0 * (fbm(x / l, z / l, seed + 811, 3, 0.5, 2.0, 0.75) - 0.5);
    float wz = z + wa * 2.0 * (fbm(x / l + 31.0, z / l - 17.0, seed + 812, 3, 0.5, 2.0, 0.75) - 0.5);
    float l2 = l * 0.35;
    wx += wa * 0.6 * 2.0 * (fbm(x / l2, z / l2, seed + 813, 3, 0.5, 2.0, 0.75) - 0.5);
    wz += wa * 0.6 * 2.0 * (fbm(x / l2 + 7.0, z / l2 + 11.0, seed + 814, 3, 0.5, 2.0, 0.75) - 0.5);
    float n = fbm(wx / U[69], wz / U[69], seed + 701, int(U[70]), 0.5, 2.0, 0.75);
    return 1.0 - ss((n - U[71]) / U[72]);
}

vec4 evaluate(int seed, float world_x, float world_z) {
    float x = world_x / CELL_M;
    float z = world_z / CELL_M;
    vec2 q = warp(seed, x, z);
    float qx = q.x;
    float qz = q.y;
    float mg = signed_field(seed, qx, qz, U[8], int(U[9]), U[10], 901, 0.83);
    float ms = signed_field(seed, qx, qz, U[14], int(U[15]), U[16], 902, 0.61);
    float c_raw = continent(seed, qx, qz);
    float coast = 1.0 - min(1.0, abs(c_raw) / 0.45);
    float c = c_raw + mg * U[11] + ms * U[17] * coast;
    bool ocean = c < 0.0;
    vec4 cl = climate(seed, qx, qz);
    float temp = cl.x;
    float moist = cl.y;
    float land = ss(c / U[21]);
    float sea_w = 1.0 - land;
    float h = c * U[20] + mg * U[83] + ms * U[84] * (0.3 + 0.7 * coast);

    float hill = (fbm(qx / U[31], qz / U[31], seed + 403, int(U[32]), 0.5, 2.0, U[7]) - 0.5) * 2.0;
    h += hill * U[33] * land;

    float ridge = incremental_fbm(qx / U[34], qz / U[34], seed + 401, U[36]);
    float mask = clamp(fbm(qx / U[37], qz / U[37], seed + 402, int(U[38]), 0.5, 2.0, U[7])
                       + max(0.0, mg) * U[12], 0.0, 1.0);
    float cold = ss((U[39] - temp) / U[41]);
    float wet = ss((moist - U[40]) / U[41]);
    h += ridge * mask * cold * wet * land * U[35];

    float orogeny = max(0.0, mg);
    h += orogeny * land * U[42] + ridge * orogeny * land * U[43];

    float trench = incremental_fbm(qx / U[44], qz / U[44], seed + 404, U[46]);
    h -= trench * sea_w * U[45] * (1.0 + max(0.0, -mg) * U[13]);

    float ew = ss((U[54] - temp) / U[56]) * ss((moist - U[55]) / U[56]) * land;
    float pw = ss((temp - U[62]) / U[64]) * ss((U[63] - moist) / U[64]) * land;
    float sw = ew + pw;
    if (sw > 0.02) {
        float we = ew / sw;
        float shape = we * erosion_shape(seed, qx, qz);
        if (we < 1.0) shape += (1.0 - we) * plateau_shape(seed, qx, qz);
        h += max(U[53], U[61]) * shape * sw;
    }
    float detail = (fbm(qx / U[65], qz / U[65], seed + 601, int(U[66]), 0.5, 2.0, U[7]) - 0.5) * 2.0;
    h += detail * U[67] * land;

    if (U[68] > 0.5 && !ocean && h >= U[80] && land >= 0.02) {
        float band = river_band(seed, qx, qz);
        if (band >= 0.02) {
            float rwet = ss((moist - U[76]) / U[77]);
            float low = ss((U[78] - h) / U[79]);
            float sel = rwet * low * land;
            if (sel >= 0.01) h -= U[73] * band * sel;
        }
    }
    // TerrainParams.shape_base：岛屿预设把陆地高度朝海平面压缩。
    // ocean 标记仍来自大陆场 c<0，与 GDScript 一致。
    float imask = island_mask(seed, x, z);
    if (imask < 1.0 && h > U[82]) h = U[82] + imask * (h - U[82]);
    return vec4(h, ocean ? 1.0 : 0.0, temp, moist);
}

void main() {
    int n = int(U[0]);
    uint vi = gl_GlobalInvocationID.x;
    uint sy = gl_GlobalInvocationID.y;
    if (vi >= uint(n)) return;
    int sample_id = int(sy % 5u);
    uint row = sy / 5u;
    if (row >= uint(n)) return;

    int ix = int(vi);
    int iz = int(row);
    float step = U[3];
    float x0 = U[1] - float(n - 1) * 0.5 * step;
    float z0 = U[2] - float(n - 1) * 0.5 * step;
    float wx = x0 + float(ix) * step;
    float wz = z0 + float(iz) * step;
    if (sample_id == 1) wx -= U[81];
    if (sample_id == 2) wx += U[81];
    if (sample_id == 3) wz -= U[81];
    if (sample_id == 4) wz += U[81];

    vec4 e = evaluate(int(U[4]), wx, wz);
    if (sample_id == 0) {
        OutData[row * uint(n) * 5u + vi * 5u] = e;
    } else {
        OutData[row * uint(n) * 5u + vi * 5u + uint(sample_id)] = vec4(e.x, 0.0, 0.0, 0.0);
    }
}
