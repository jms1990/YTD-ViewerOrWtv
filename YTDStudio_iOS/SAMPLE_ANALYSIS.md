# Milestone 4 optimizer design

The optimizer processes every previewable DXT1/BC1 texture in the currently open YTD. The resolution scale applies proportionally to both dimensions. For each texture it decodes the existing base-level preview, resizes it, regenerates a mip chain, and updates width, height, row pitch, and mip-count metadata.

The writer preserves existing graphics pointers and RSC7 page allocations. It verifies known texture byte ranges are non-overlapping before patching. Unsupported formats remain untouched and are counted as skipped. The compressed resource is decompressed again and compared byte-for-byte to the patched resource before export.

Displayed texture payload savings are the sum of old and new DXT1 mip-chain byte counts for the textures actually optimized. This estimates texture payload reduction, not guaranteed total game RAM reduction. The app does not compact the graphics segment, so file-size reduction can be smaller.
