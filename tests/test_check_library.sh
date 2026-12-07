#!/usr/bin/env bash
#
# Copyright 2026 Qore Technologies, s.r.o.
#
# check_pdfium_library.sh accepts a library that exports only the PDFium API and needs no Chromium component library,
# and refuses one that exports other symbols (Abseil, an allocator), needs a component library or exports no API;
# package_pdfium.sh packages a self-contained libpdfium.so and refuses a component build (issue #1)

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CHECK="${ROOT_DIR}/scripts/check_pdfium_library.sh"
WORK_DIR=$(mktemp -d)

cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

cd "${WORK_DIR}"
CC=${CC:-cc}

cat > api.c <<'EOF_C'
void FPDF_InitLibrary(void) {}
int FPDFText_CountChars(void* p) { return p ? 1 : 0; }
void FORM_OnAfterLoadPage(void) {}
int internal_helper(void) { return 1; }
EOF_C
cat > exports.map <<'EOF_MAP'
{
  global:
    FPDF*;
    FORM_*;
    FSDK_*;
  local:
    *;
};
EOF_MAP

# good: the API only
mkdir -p good && ${CC} -shared -fPIC -o good/libpdfium.so api.c -Wl,--version-script=exports.map
"${CHECK}" good/libpdfium.so

expect_refused() {
    local what="$1" lib="$2" pattern="$3"
    local out
    if out=$("${CHECK}" "${lib}" 2>&1); then
        echo "FAIL: ${what}: accepted" >&2
        exit 1
    fi
    if ! echo "${out}" | grep -q -- "${pattern}"; then
        echo "FAIL: ${what}: refused without '${pattern}':" >&2
        echo "${out}" >&2
        exit 1
    fi
    echo "-- ${what}: refused"
}

# bad: exports everything (an Abseil-like symbol and an allocator), as a component build does
cat > leak.c <<'EOF_C'
void FPDF_InitLibrary(void) {}
void _ZN4absl18container_internal20IterateOverFullSlotsEv(void) {}
void* malloc(unsigned long n) { (void)n; return 0; }
EOF_C
mkdir -p leak && ${CC} -shared -fPIC -o leak/libpdfium.so leak.c
expect_refused "Abseil and allocator exports" leak/libpdfium.so "_ZN4absl18container_internal20IterateOverFullSlotsEv"
expect_refused "allocator export" leak/libpdfium.so "malloc"

# bad: needs a Chromium component library
mkdir -p dep && ${CC} -shared -fPIC -o dep/libthird_party_abseil-cpp_absl.so -x c - <<< 'void absl_stub(void) {}'
${CC} -shared -fPIC -o dep/libpdfium.so api.c -Wl,--version-script=exports.map -Ldep -Wl,--no-as-needed \
    -lthird_party_abseil-cpp_absl
expect_refused "component library dependency" dep/libpdfium.so "libthird_party_abseil-cpp_absl.so"

# bad: no API at all
mkdir -p none && ${CC} -shared -fPIC -o none/libpdfium.so -x c - <<< 'static int x; int* get_x(void) { return &x; }' \
    -Wl,--version-script=exports.map
expect_refused "no API" none/libpdfium.so "exports no PDFium API symbol"

# packaging: the self-contained library is packaged; a component build is refused
PDFIUM_SRC="${WORK_DIR}/pdfium"
mkdir -p "${PDFIUM_SRC}/public" pkg-good pkg-component
echo "#define FPDF_TEST 1" > "${PDFIUM_SRC}/public/fpdfview.h"
echo "PDFium License" > "${PDFIUM_SRC}/LICENSE"
cp good/libpdfium.so pkg-good/
"${ROOT_DIR}/scripts/package_pdfium.sh" --pdfium-src "${PDFIUM_SRC}" --pdfium-out pkg-good --target-os ubuntu \
    --arch amd64 --pdfium-ref c0ffee --chromium-milestone M148 --dist-dir "${WORK_DIR}/dist-good"
tar -tf "${WORK_DIR}/dist-good/pdfium-c0ffee-ubuntu-amd64.tar.xz" | grep -q "lib/libpdfium.so"

cp dep/libpdfium.so dep/libthird_party_abseil-cpp_absl.so pkg-component/
if "${ROOT_DIR}/scripts/package_pdfium.sh" --pdfium-src "${PDFIUM_SRC}" --pdfium-out pkg-component --target-os ubuntu \
    --arch amd64 --pdfium-ref c0ffee --chromium-milestone M148 --dist-dir "${WORK_DIR}/dist-component" 2>/dev/null; then
    echo "FAIL: a component build was packaged" >&2
    exit 1
fi
echo "-- component build: not packaged"

cp leak/libpdfium.so pkg-component/libpdfium.so && rm pkg-component/libthird_party_abseil-cpp_absl.so
if "${ROOT_DIR}/scripts/package_pdfium.sh" --pdfium-src "${PDFIUM_SRC}" --pdfium-out pkg-component --target-os ubuntu \
    --arch amd64 --pdfium-ref c0ffee --chromium-milestone M148 --dist-dir "${WORK_DIR}/dist-leak" 2>/dev/null; then
    echo "FAIL: a library that exports Abseil and malloc was packaged" >&2
    exit 1
fi
echo "-- library with foreign exports: not packaged"
