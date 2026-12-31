#version 460 core

#include <flutter/runtime_effect.glsl>

// Impeller automatically populates u_size (float slots 0..1) with the physical
// pixel size of u_texture_input and binds sampler slot 0 to the backdrop image.
uniform vec2 u_size;
uniform vec2 u_dir;          // (1, 0) horizontal pass, (0, 1) vertical pass
uniform float u_band_height; // Progressive blur band height in physical pixels
uniform float u_max_radius;  // Peak Gaussian kernel radius at y = 0 in physical pixels

uniform sampler2D u_texture_input;

out vec4 frag_color;

void main() {
  vec2 frag = FlutterFragCoord().xy;
  vec2 safe_size = max(u_size, vec2(1.0));
  vec2 uv = frag / safe_size;
#ifdef IMPELLER_TARGET_OPENGLES
  uv.y = 1.0 - uv.y;
#endif

  // Continuous pixel-smooth vertical falloff: 1.0 at top edge -> 0.0 at 90% of band,
  // leaving a 10% zero-blur passthrough buffer so the bottom ClipRect edge can never seam.
  float eff_band = max(min(u_band_height, safe_size.y), 1.0);
  float t = clamp(frag.y / max(eff_band * 0.90, 1.0), 0.0, 1.0);
  float u = 1.0 - t;
  // Plush over the status bar and header, tapering smoothly with zero derivative at bottom edge.
  float strength = u * u * (0.40 + 0.60 * u);
  float radius = strength * u_max_radius;

  // Sub-pixel tail returns the exact sharp backdrop pixel so there is zero bottom seam.
  if (radius < 0.30 || t >= 0.99) {
    frag_color = texture(u_texture_input, uv);
    return;
  }

  vec2 min_uv = vec2(0.5) / safe_size;
  vec2 max_uv = vec2(1.0) - min_uv;
  vec2 step_uv = (u_dir * (radius / 9.0)) / safe_size;

  // 19-tap true Gaussian kernel (sigma = 3.6 steps => +/- 2.5 sigma, weights sum = 1.000000).
  vec4 acc = texture(u_texture_input, uv) * 0.111722;

  acc += (texture(u_texture_input, clamp(uv + step_uv * 1.0, min_uv, max_uv)) +
          texture(u_texture_input, clamp(uv - step_uv * 1.0, min_uv, max_uv))) * 0.107496;
  acc += (texture(u_texture_input, clamp(uv + step_uv * 2.0, min_uv, max_uv)) +
          texture(u_texture_input, clamp(uv - step_uv * 2.0, min_uv, max_uv))) * 0.095747;
  acc += (texture(u_texture_input, clamp(uv + step_uv * 3.0, min_uv, max_uv)) +
          texture(u_texture_input, clamp(uv - step_uv * 3.0, min_uv, max_uv))) * 0.078949;
  acc += (texture(u_texture_input, clamp(uv + step_uv * 4.0, min_uv, max_uv)) +
          texture(u_texture_input, clamp(uv - step_uv * 4.0, min_uv, max_uv))) * 0.060264;
  acc += (texture(u_texture_input, clamp(uv + step_uv * 5.0, min_uv, max_uv)) +
          texture(u_texture_input, clamp(uv - step_uv * 5.0, min_uv, max_uv))) * 0.042586;
  acc += (texture(u_texture_input, clamp(uv + step_uv * 6.0, min_uv, max_uv)) +
          texture(u_texture_input, clamp(uv - step_uv * 6.0, min_uv, max_uv))) * 0.027859;
  acc += (texture(u_texture_input, clamp(uv + step_uv * 7.0, min_uv, max_uv)) +
          texture(u_texture_input, clamp(uv - step_uv * 7.0, min_uv, max_uv))) * 0.016871;
  acc += (texture(u_texture_input, clamp(uv + step_uv * 8.0, min_uv, max_uv)) +
          texture(u_texture_input, clamp(uv - step_uv * 8.0, min_uv, max_uv))) * 0.009458;
  acc += (texture(u_texture_input, clamp(uv + step_uv * 9.0, min_uv, max_uv)) +
          texture(u_texture_input, clamp(uv - step_uv * 9.0, min_uv, max_uv))) * 0.004909;

  frag_color = acc;
}
