# compositor-effect-trails
Compute shader generating VHS light trails for the brightest points on screen for Godot 4.4. Single-pass effect with one history buffer, doesn't use velocity vectors. Trail fade is frame-rate independent and set as a half-life in seconds; intensity, luminance threshold and blending mode (lighten, additive, screen) are also adjustable. Works with multiple viewports and XR multiview. Works only in Forward+ renderer.

![Trails](preview.webp)
