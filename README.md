# compositor-effect-trails
Compute shader generating VHS light trails for the brightest points on screen for Godot 4.4. Single-pass effect with one history buffer, doesn't use velocity vectors. Trail fade is frame-rate independent and set as a half-life in seconds; intensity, luminance threshold and blending mode (lighten, additive, screen) are also adjustable. Works with multiple viewports and XR multiview. Works in both the Forward+ and Mobile renderers.

![Trails](preview.webp)

## How it works
Every frame the effect keeps a history texture holding the brightest recent value of each pixel. The history is decayed, filtered by the luminance threshold, blended over the current frame, and then updated with the current frame for the next one. Each pixel only reads and writes its own texel, so the history is updated in place and no copy passes are needed.

The effect runs after transparent objects are drawn (`EFFECT_CALLBACK_TYPE_POST_TRANSPARENT`), on the linear HDR image before tonemapping. Screen blending is clamped so values above 1.0 aren't darkened.

`trails.glsl` is compiled in two versions, `forward_plus` and `mobile`. They share all of the trail logic and differ only in how they read and write the scene's color buffer. The script picks one at render time by checking whether the color buffer can be used as a storage image.

### Forward+
The color buffer is an RGBA16F texture that compute shaders can write to. A single compute dispatch reads it, writes the composited result back into it, and updates the history, all in place.

### Mobile
The Mobile renderer doesn't let compute shaders write into the color buffer; it can only be sampled or rendered into. The effect therefore runs in two steps:

1. A compute dispatch reads the color buffer through a sampler, updates the history, and writes the composited result into its own RGBA16F texture.
2. A raster pass copies that result back into the color buffer (`copy_to_color.glsl`). It draws a single fullscreen triangle generated from the vertex index, so no vertex buffer is needed, and each fragment copies exactly one texel.

Mobile also stores color at half brightness in a 10-bit format, so it can hold HDR values up to about 2.0. The shader multiplies the color by 2 when reading it and divides by 2 when writing it back, so the luminance threshold and blending behave the same on both renderers. Apart from the extra copy pass, the only difference is the lower precision of the Mobile color buffer.

## Limitations
- **MSAA is not supported.** Keep MSAA disabled on viewports that use this effect.
- **The Compatibility renderer is not supported**, because compositor effects require a RenderingDevice.
