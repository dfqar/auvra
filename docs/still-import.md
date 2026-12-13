# Liquid Glass and Frost in Auvra

Auvra's artwork lighting uses part of Still 2.2.0, imported on 22 October 2026, with the Liquid Glass scene added on 12 December 2026. The four Rust crates below and two adapted native host files retain their origin and the Still MIT notice. Everything required to build both scenes lives in the player repository. [Still copyright and permission notice](../LICENSES/Still-MIT.txt)

| Included part | Use in the player |
| --- | --- |
| [still-core](../crates/still-core) | Frame timing, render scheduling and quality, ambient colours, modulation and input signals. |
| [still-scenes](../crates/still-scenes) | Liquid Glass and Frost scenes, shaders, parameter layouts and render targets. |
| [still-renderer](../crates/still-renderer) | Metal-backed wgpu surface and compositor for drawing the scenes in a Mac window. |
| [still-ffi](../crates/still-ffi) | Static C bridge for renderer lifetime, surfaces, input, ambient state and diagnostics used by the Swift host and its checks. |
| [EngineController and MetalHostView](../platforms/macos/Auvra/Still) | Serial native calls, AppKit lifecycle, frame scheduling and macOS appearance integration. |

Auvra uses Liquid Glass for Now Playing and the compact player bar. Artist banners keep Frost. Each Liquid Glass surface has five moving drops and six lights. The bar uses a wider light pattern and lets the frame crop the drops. The Swift host leaves the Metal output unobstructed behind the controls. Its host sets three artwork colours before the first frame, smooths palette changes and can supply short-lived music controls from the player. Each surface has an independent generation. Hiding the host, replacing the surface or losing fresh input clears or suspends the relevant work. The visual engine has no dependency on the Spotify catalogue, player queue or credentials.

The renderer starts with Frost. Swift selects the scene and sends the lighting parameters before attaching the surface. The serial render queue prepares the scene and compositor pipelines on first use. Detaching releases frame textures and clears the transient music input while retaining scene motion for the next presentation. Each display tick renders one sample. The public C ABI is unchanged.

This source edition exposes only these two scenes. The standalone application, other scene implementations, their shaders, the gallery example and Windows host are outside this repository. Auvra carries its own generated renderer header. The standalone Still SDK and its applications should use their corresponding upstream headers.

[The import record](still-import.json) gives SHA-256 values recorded for the original imported files that have counterparts here. The values describe upstream input on the import date. The host, crate manifests, shader and bridge have since been adapted for Auvra. Files written specifically for Auvra after import have no upstream checksum in that record.
