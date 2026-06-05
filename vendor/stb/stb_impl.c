// Single translation unit that compiles the stb single-header implementations.
// The Zig side @cImports the headers for declarations only; this .c file is
// added to the build (build.zig addCSourceFile) so the implementations link in.
// stb_image is public domain (see the headers' footer).
//
// PNG-only keeps the decoder small — Playwright/chrome-headless-shell emit PNG.
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_PNG
#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image.h"
#include "stb_image_write.h"
