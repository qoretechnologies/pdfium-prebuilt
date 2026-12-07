#!/usr/bin/env python3
#
# Copyright 2026 Qore Technologies, s.r.o.
#
# Patches a PDFium checkout so that a non-component build (is_component_build=false) links the "pdfium" target as
# one self-contained shared library, libpdfium.so, that exports only the PDFium API (issue #1).
#
# A component build ships Abseil, ICU, partition_alloc etc. as shared libraries of their own that export every
# symbol; in a process that also loads another copy of them (libnode, for example), the copies interpose each other.
# Here they are linked into libpdfium.so with hidden visibility, and a version script keeps every symbol but the API
# local:
# - BUILD.gn: component("pdfium") becomes shared_library("pdfium") with the version script pdfium_exports.map
# - BUILD.gn: the code of the library is compiled with FPDF_SHARED_LIBRARY
# - public/fpdfview.h: FPDF_EXPORT has default visibility in the library's own code with FPDF_SHARED_LIBRARY, as in a
#   component build; the header is unchanged for its users (FPDF_SHARED_LIBRARY is not defined for them)
#
# The patch can be applied again to a patched checkout (it is then left as is); a checkout that matches neither form
# fails the build, so that a PDFium update that changes these lines is noticed.

import sys
from pathlib import Path

EXPORTS_MAP = """{
  global:
    FPDF*;
    FORM_*;
    FSDK_*;
  local:
    *;
};
"""

# (file, original text, patched text)
EDITS = (
    ("BUILD.gn",
     'component("pdfium") {\n',
     'shared_library("pdfium") {\n'
     '  # one self-contained library that exports only the PDFium API (pdfium-prebuilt#1)\n'
     '  inputs = [ "//pdfium_exports.map" ]\n'
     '  ldflags = [ "-Wl,--version-script=" +\n'
     '              rebase_path("//pdfium_exports.map", root_build_dir) ]\n'),
    ("BUILD.gn",
     '  defines = [ "FPDF_IMPLEMENTATION" ]\n',
     '  defines = [\n'
     '    "FPDF_IMPLEMENTATION",\n'
     '    "FPDF_SHARED_LIBRARY",\n'
     '  ]\n'),
    ("public/fpdfview.h",
     '#if defined(COMPONENT_BUILD)\n// FPDF_EXPORT should',
     '#if defined(COMPONENT_BUILD) || defined(FPDF_SHARED_LIBRARY)\n// FPDF_EXPORT should'),
)


def patch(src: Path) -> None:
    for name, old, new in EDITS:
        path = src / name
        text = path.read_text()
        if text.count(new) == 1:
            print(f"   {name}: already patched")
            continue
        if text.count(old) != 1:
            raise SystemExit(f"error: {path}: expected exactly one occurrence of {old!r}; found {text.count(old)}")
        path.write_text(text.replace(old, new))
        print(f"   {name}: patched")
    (src / "pdfium_exports.map").write_text(EXPORTS_MAP)
    print("   pdfium_exports.map: written")


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit(f"usage: {sys.argv[0]} <pdfium-src-dir>")
    patch(Path(sys.argv[1]))


if __name__ == "__main__":
    main()
