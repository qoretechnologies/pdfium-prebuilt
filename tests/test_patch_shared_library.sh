#!/usr/bin/env bash
#
# Copyright 2026 Qore Technologies, s.r.o.
#
# patch_pdfium_shared_library.py makes the "pdfium" target a shared library with the version script and
# FPDF_SHARED_LIBRARY, gives FPDF_EXPORT default visibility with it, can be applied again, and fails on a checkout
# whose lines it does not know (issue #1)

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PATCH="${ROOT_DIR}/scripts/patch_pdfium_shared_library.py"
WORK_DIR=$(mktemp -d)

cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

SRC="${WORK_DIR}/pdfium"
mkdir -p "${SRC}/public"
# the lines of PDFium chromium/7778 that the patch changes
cat > "${SRC}/BUILD.gn" <<'EOF_GN'
config("pdfium_implementation_config") {
  defines = [ "FPDF_IMPLEMENTATION" ]
  visibility = [ ":pdfium_public_headers" ]
}

component("pdfium") {
  output_name = "pdfium"
  libs = []
}
EOF_GN
cat > "${SRC}/public/fpdfview.h" <<'EOF_H'
#if defined(COMPONENT_BUILD)
// FPDF_EXPORT should be consistent with |export| in the pdfium_fuzzer
#if defined(FPDF_IMPLEMENTATION)
#define FPDF_EXPORT __attribute__((visibility("default")))
#else
#define FPDF_EXPORT
#endif
#else
#define FPDF_EXPORT
#endif
EOF_H

python3 "${PATCH}" "${SRC}"
grep -q '^shared_library("pdfium") {' "${SRC}/BUILD.gn"
! grep -q 'component("pdfium")' "${SRC}/BUILD.gn"
grep -q -- '-Wl,--version-script=' "${SRC}/BUILD.gn"
grep -q '"FPDF_SHARED_LIBRARY",' "${SRC}/BUILD.gn"
grep -q '^#if defined(COMPONENT_BUILD) || defined(FPDF_SHARED_LIBRARY)$' "${SRC}/public/fpdfview.h"
grep -q 'local:' "${SRC}/pdfium_exports.map"
cp "${SRC}/BUILD.gn" "${WORK_DIR}/BUILD.gn.1"
cp "${SRC}/public/fpdfview.h" "${WORK_DIR}/fpdfview.h.1"

# FPDF_EXPORT has default visibility in the library's code only
for defs in "-DFPDF_IMPLEMENTATION -DFPDF_SHARED_LIBRARY" ""; do
    out=$(echo 'FPDF_EXPORT' | cat "${SRC}/public/fpdfview.h" - | cc -E -P ${defs} -x c - | tail -1)
    if [[ -n "${defs}" ]]; then
        [[ "${out}" == *'visibility("default")'* ]] || { echo "FAIL: FPDF_EXPORT in the library: ${out}" >&2; exit 1; }
    else
        [[ -z "${out// /}" ]] || { echo "FAIL: FPDF_EXPORT for users: ${out}" >&2; exit 1; }
    fi
done

# again: unchanged
python3 "${PATCH}" "${SRC}"
cmp -s "${SRC}/BUILD.gn" "${WORK_DIR}/BUILD.gn.1"
cmp -s "${SRC}/public/fpdfview.h" "${WORK_DIR}/fpdfview.h.1"

# an unknown checkout fails
sed -i 's/^shared_library("pdfium") {/static_library("pdfium") {/' "${SRC}/BUILD.gn"
if python3 "${PATCH}" "${SRC}" 2>/dev/null; then
    echo "FAIL: an unknown BUILD.gn was accepted" >&2
    exit 1
fi
echo "-- patch: ok"
