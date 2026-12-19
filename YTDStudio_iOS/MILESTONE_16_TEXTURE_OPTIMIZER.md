# Milestone 16 — Texture image optimization

The asset inspector now exposes a working ImageIO-based optimizer for standalone raster images (PNG, JPEG, TIFF, BMP, GIF, HEIC/HEIF). Users can choose maximum output dimension, PNG/JPEG/HEIC output, lossy quality, and whether source metadata is copied. It creates a new `_optimized` file in the app temporary directory, reports byte savings, and shares the optimized copy. It never overwrites the source.

This is a real pixel decode/resize/re-encode pipeline, not generic file compression. It is not yet a GTA YTD/RSC7 texture dictionary writer. YTD and DDS optimization still require BC block encoders, mip generation, format mapping, resource pointer relocation, and serialization that preserves GTA's resource layout. Model, map, collision, shader, audio, and script-hook binary recompilation remain format-specific future modules; this milestone does not claim otherwise.

Validation: Swift frontend syntax parse; 35 Python contract/fixture tests; RPF7 runtime test; Info.plist and Xcode project plist validation. Full iOS build requires Xcode on macOS.
