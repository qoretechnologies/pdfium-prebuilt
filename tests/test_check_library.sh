#!/usr/bin/env bash
#
# Copyright 2026 Qore Technologies, s.r.o.
#
# check_pdfium_library.sh accepts a library that exports exactly the API that the public headers declare, needs only
# system libraries and imports no symbol of a library that PDFium bundles; it refuses a library that exports other
# symbols (Abseil, an allocator), an undeclared or a missing API function, needs a Chromium component or another
# non-system library, imports Abseil/ICU/HarfBuzz/FreeType symbols or exports no API; package_pdfium.sh packages a
# self-contained libpdfium.so and refuses a component build (issue #1)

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

# public headers in PDFium's form: FPDF_EXPORT has default visibility in a component build's implementation; a
# function in a disabled feature block or in a comment is not part of the API
mkdir -p include
cat > include/fpdfview.h <<'EOF_H'
#ifndef FPDFVIEW_H_
#define FPDFVIEW_H_
#if defined(COMPONENT_BUILD)
#if defined(FPDF_IMPLEMENTATION)
#define FPDF_EXPORT __attribute__((visibility("default")))
#else
#define FPDF_EXPORT
#endif
#else
#define FPDF_EXPORT
#endif
#define FPDF_CALLCONV
FPDF_EXPORT void FPDF_CALLCONV FPDF_InitLibrary(void);
FPDF_EXPORT int FPDF_CALLCONV
FPDFText_CountChars(void* text_page);
#if defined(PDF_ENABLE_XFA)
FPDF_EXPORT void FPDF_CALLCONV FPDF_BStr_Init(void* bstr);
#endif
#endif
EOF_H
cat > include/fpdf_formfill.h <<'EOF_H'
#include "fpdfview.h"
// FPDF_EXPORT void FPDF_CALLCONV FPDF_InComment(void);
FPDF_EXPORT void FPDF_CALLCONV FORM_OnAfterLoadPage(void);
EOF_H

API_BASE='void FPDF_InitLibrary(void) {}
int FPDFText_CountChars(void* p) { return p ? 1 : 0; }'
echo "${API_BASE}
void FORM_OnAfterLoadPage(void) {}
int internal_helper(void) { return 1; }" > api.c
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

check() {
    "${CHECK}" --headers include "$@"
}

# good: exactly the declared API, needs only system libraries
mkdir -p good && ${CC} -shared -fPIC -o good/libpdfium.so api.c -Wl,--version-script=exports.map
check good/libpdfium.so

expect_refused() {
    local what="$1" lib="$2" pattern="$3"
    local out
    if out=$(check "${lib}" 2>&1); then
        echo "FAIL: ${what}: accepted" >&2
        exit 1
    fi
    if ! grep -q -- "${pattern}" <<< "${out}"; then
        echo "FAIL: ${what}: refused without '${pattern}':" >&2
        echo "${out}" >&2
        exit 1
    fi
    echo "-- ${what}: refused"
}

# bad: exports everything (an Abseil-like symbol and an allocator), as a component build does
mkdir -p leak && ${CC} -shared -fPIC -o leak/libpdfium.so api.c -x c - <<< '
void _ZN4absl18container_internal20IterateOverFullSlotsEv(void) {}
void* malloc(unsigned long n) { (void)n; return 0; }'
expect_refused "Abseil and allocator exports" leak/libpdfium.so "_ZN4absl18container_internal20IterateOverFullSlotsEv"
expect_refused "allocator export" leak/libpdfium.so "malloc"

# bad: exports an API-like function that no header declares
mkdir -p extra && ${CC} -shared -fPIC -o extra/libpdfium.so api.c -x c - -Wl,--version-script=exports.map \
    <<< 'void FPDF_Undeclared(void) {}'
expect_refused "undeclared API-like export" extra/libpdfium.so "FPDF_Undeclared"

# bad: a declared function is missing
mkdir -p missing && ${CC} -shared -fPIC -o missing/libpdfium.so -Wl,--version-script=exports.map -x c - \
    <<< "${API_BASE}"
expect_refused "declared function not exported" missing/libpdfium.so "FORM_OnAfterLoadPage"

# bad: needs a Chromium component library
mkdir -p dep && ${CC} -shared -fPIC -o dep/libthird_party_abseil-cpp_absl.so -x c - <<< 'void absl_stub(void) {}'
${CC} -shared -fPIC -o dep/libpdfium.so api.c -Wl,--version-script=exports.map -Ldep -Wl,--no-as-needed \
    -lthird_party_abseil-cpp_absl
expect_refused "component library dependency" dep/libpdfium.so "libthird_party_abseil-cpp_absl.so"

# bad: needs a library that is not a system library (whatever its name)
mkdir -p other && ${CC} -shared -fPIC -o other/libfoo.so -x c - <<< 'void foo_stub(void) {}'
${CC} -shared -fPIC -o other/libpdfium.so api.c -Wl,--version-script=exports.map -Lother -Wl,--no-as-needed -lfoo
expect_refused "non-system library dependency" other/libpdfium.so "libfoo.so"

# bad: imports a symbol of a library that PDFium bundles (it would bind to whatever copy the process has); the API
# is exactly the declared one, so the import is the only fault
for sym in _ZN4absl12log_internal10LogMessageC1Ev u_strlen_77 hb_buffer_create FT_Init_FreeType; do
    mkdir -p "imp-${sym}"
    ${CC} -shared -fPIC -o "imp-${sym}/libpdfium.so" -Wl,--version-script=exports.map \
        -Wl,--unresolved-symbols=ignore-all -x c - <<< "${API_BASE}
extern void ${sym}(void);
void FORM_OnAfterLoadPage(void) { ${sym}(); }"
    expect_refused "import of ${sym}" "imp-${sym}/libpdfium.so" "${sym}"
done

# bad: no API at all
mkdir -p none && ${CC} -shared -fPIC -o none/libpdfium.so -x c - <<< 'static int x; int* get_x(void) { return &x; }' \
    -Wl,--version-script=exports.map
expect_refused "no API" none/libpdfium.so "exports no PDFium API symbol"

# packaging: the self-contained library is packaged; a component build is refused
PDFIUM_SRC="${WORK_DIR}/pdfium"
mkdir -p "${PDFIUM_SRC}/public" pkg-good pkg-component
cp include/*.h "${PDFIUM_SRC}/public/"
echo "PDFium License" > "${PDFIUM_SRC}/LICENSE"
cp good/libpdfium.so pkg-good/
# packaged with a umask that leaves the staged files writable by everyone, as a build container's can
(umask 000 && "${ROOT_DIR}/scripts/package_pdfium.sh" --pdfium-src "${PDFIUM_SRC}" --pdfium-out pkg-good \
    --target-os ubuntu --arch amd64 --pdfium-ref c0ffee --chromium-milestone M148 --dist-dir "${WORK_DIR}/dist-good")
# the listing is read whole: grep -q on a pipe can end tar with SIGPIPE (exit 141 under pipefail)
CONTENTS=$(tar -tf "${WORK_DIR}/dist-good/pdfium-c0ffee-ubuntu-amd64.tar.xz")
grep -q "lib/libpdfium.so" <<< "${CONTENTS}"
# no entry is writable by its group or others, and every entry is root's
LISTING=$(tar --numeric-owner -tvf "${WORK_DIR}/dist-good/pdfium-c0ffee-ubuntu-amd64.tar.xz")
WRITABLE=$(awk 'substr($1, 6, 1) == "w" || substr($1, 9, 1) == "w"' <<< "${LISTING}")
if [[ -n "${WRITABLE}" ]]; then
    echo "FAIL: entries writable by their group or others:" >&2
    echo "${WRITABLE}" >&2
    exit 1
fi
NOT_ROOT=$(awk '$2 != "0/0"' <<< "${LISTING}")
if [[ -n "${NOT_ROOT}" ]]; then
    echo "FAIL: entries not owned by root:" >&2
    echo "${NOT_ROOT}" >&2
    exit 1
fi
grep -q '^-rwxr-xr-x .* \./lib/libpdfium.so$' <<< "${LISTING}" || { echo "FAIL: library mode: ${LISTING}" >&2; exit 1; }
echo "-- packaged modes: ok"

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
echo "-- check library: ok"
