# PDFium-GDE runtime sources

- Wrapper: https://github.com/aliarcanakgun/pdfium-gde v1.1.1
  (`fd69e86c06110b4360ad168f68c889ac3468bf00`), zlib license.
- Desktop PDFium binaries: the PDFium-GDE v1.1.1 release.
- Android PDFium: https://github.com/bblanchon/pdfium-binaries `chromium/8218`,
  non-V8 arm64 package, SHA-256
  `a6c7d074a41e049d61b6ca748fa87baed9da92db2e70f66e84cfd371db425aa3`.
- Android wrapper: built with the v1.1.1-pinned godot-cpp commit
  `60b5a4196de8442b43b32ba68ebe1e79cfcb762f`, Android NDK
  `28.1.13356709`, API 24, using the headers from that same PDFium archive.

Android build command:

```sh
scons platform=android arch=arm64 target=template_release \
  android_api_level=24 ndk_version=28.1.13356709
```

Use `target=template_debug` for the debug library. Only Windows x86_64,
Linux x86_64, and Android arm64-v8a runtimes are vendored. Runtime license
notices are in `LICENSE.txt`, `THIRDPARTY.md`, and `android/licenses/`.
