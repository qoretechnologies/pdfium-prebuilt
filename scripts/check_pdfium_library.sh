#!/usr/bin/env bash
#
# Copyright 2026 Qore Technologies, s.r.o.
#
# Checks that a shared PDFium library is self-contained (issue #1):
# - it exports exactly the API that the public headers declare (FPDF_EXPORT functions, preprocessed as the library's
#   own code sees them, so that functions of disabled features such as XFA, V8 or Skia are not expected): no Abseil,
#   ICU, partition_alloc, base:: or C++ library symbols, and no allocator functions (malloc, free, operator new, ...),
#   which would interpose the copies of other libraries in the process (libnode, libc) when it is loaded with
#   RTLD_GLOBAL
# - it needs system libraries only (C and C++ runtime of glibc or musl)
# - it imports no symbol of a library that PDFium bundles (Abseil, ICU, HarfBuzz, FreeType, partition_alloc, base),
#   which would bind to whatever copy of it the process has
#
# Usage: check_pdfium_library.sh --headers <public-include-dir> <libpdfium.so>
# The headers are preprocessed with ${CC:-cc}.

set -euo pipefail

usage() {
    echo "Usage: $0 --headers <public-include-dir> <libpdfium.so>" >&2
    exit 2
}

HEADERS=""
LIB=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --headers)
            [[ $# -ge 2 ]] || usage
            HEADERS="$2"
            shift 2
            ;;
        -*)
            usage
            ;;
        *)
            [[ -z "${LIB}" ]] || usage
            LIB="$1"
            shift
            ;;
    esac
done
[[ -n "${HEADERS}" && -n "${LIB}" ]] || usage
if [[ ! -f "${LIB}" ]]; then
    echo "error: ${LIB} not found" >&2
    exit 2
fi
if ! compgen -G "${HEADERS}/fpdf*.h" > /dev/null; then
    echo "error: no public PDFium headers (fpdf*.h) in ${HEADERS}" >&2
    exit 2
fi

# the system libraries that the library may need: glibc and musl C/C++ runtimes and dynamic loaders
SYSTEM_LIBS='^(libc\.so\.6|libm\.so\.6|libdl\.so\.2|libpthread\.so\.0|librt\.so\.1|libstdc\+\+\.so\.6|libgcc_s\.so\.1|libc\+\+\.so\.1|libc\+\+abi\.so\.1|libunwind\.so\.1|ld-linux-x86-64\.so\.2|ld-linux-aarch64\.so\.1|libc\.musl-(x86_64|aarch64)\.so\.1|ld-musl-(x86_64|aarch64)\.so\.1)$'
# symbols of the libraries that PDFium bundles (Itanium-mangled C++ namespaces, ICU's versioned C API, the C APIs of
# HarfBuzz and FreeType)
BUNDLED_SYMS='^(_ZN?K?4absl|_ZN?K?6icu_[0-9]+|_ZN?K?15partition_alloc|_ZN?K?4base|u[a-z0-9]*_[A-Za-z0-9]+_[0-9]+|hb_|FT_)'

status=0

# the API that the headers declare: in a component build's implementation FPDF_EXPORT expands to the visibility
# attribute, which marks each declaration in the preprocessed headers
DECLARED=$(for h in "${HEADERS}"/fpdf*.h; do echo "#include \"$(basename "${h}")\""; done \
    | ${CC:-cc} -E -P -DCOMPONENT_BUILD -DFPDF_IMPLEMENTATION -I"${HEADERS}" -x c - \
    | python3 -I -c '
import re, sys
text = sys.stdin.read()
names = re.findall(r"__attribute__\(\(visibility\(\"default\"\)\)\)\s+[^;{}]*?\b(\w+)\s*\(", text)
print("\n".join(sorted(set(names))))
')
if [[ -z "${DECLARED}" ]]; then
    echo "error: no API function declared in ${HEADERS}" >&2
    exit 2
fi

EXPORTS=$(nm -D --defined-only "${LIB}" | awk '{print $NF}' | sed 's/@.*//' | sort -u)
API_COUNT=$(comm -12 <(echo "${EXPORTS}") <(echo "${DECLARED}") | grep -c . || true)
NOT_DECLARED=$(comm -23 <(echo "${EXPORTS}") <(echo "${DECLARED}") | grep . || true)
NOT_EXPORTED=$(comm -13 <(echo "${EXPORTS}") <(echo "${DECLARED}") | grep . || true)
if [[ "${API_COUNT}" -eq 0 ]]; then
    echo "error: ${LIB} exports no PDFium API symbol" >&2
    status=1
fi
if [[ -n "${NOT_DECLARED}" ]]; then
    echo "error: ${LIB} exports $(grep -c . <<< "${NOT_DECLARED}") symbols that the public headers do not declare, e.g.:" >&2
    head -20 <<< "${NOT_DECLARED}" | sed 's/^/  /' >&2
    status=1
fi
if [[ -n "${NOT_EXPORTED}" ]]; then
    echo "error: ${LIB} does not export $(grep -c . <<< "${NOT_EXPORTED}") functions that the public headers declare, e.g.:" >&2
    head -20 <<< "${NOT_EXPORTED}" | sed 's/^/  /' >&2
    status=1
fi

NEEDED=$(readelf -d "${LIB}" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
BAD_NEEDED=$(grep -vE "${SYSTEM_LIBS}" <<< "${NEEDED}" | grep . || true)
if [[ -n "${BAD_NEEDED}" ]]; then
    echo "error: ${LIB} needs libraries that are not system libraries:" >&2
    sed 's/^/  /' <<< "${BAD_NEEDED}" >&2
    status=1
fi

IMPORTS=$(nm -D --undefined-only "${LIB}" | awk '{print $NF}' | sed 's/@.*//' | sort -u)
BAD_IMPORTS=$(grep -E "${BUNDLED_SYMS}" <<< "${IMPORTS}" || true)
if [[ -n "${BAD_IMPORTS}" ]]; then
    echo "error: ${LIB} imports $(grep -c . <<< "${BAD_IMPORTS}") symbols of libraries that PDFium bundles, e.g.:" >&2
    head -20 <<< "${BAD_IMPORTS}" | sed 's/^/  /' >&2
    status=1
fi

if [[ ${status} -eq 0 ]]; then
    echo "-- ${LIB}: self-contained, exports the ${API_COUNT} API functions that the headers declare and nothing else;" \
        "needs: $(echo ${NEEDED})"
fi
exit ${status}
