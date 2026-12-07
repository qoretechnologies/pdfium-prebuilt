#!/usr/bin/env bash
#
# Copyright 2026 Qore Technologies, s.r.o.
#
# Checks that a shared PDFium library is self-contained (issue #1):
# - it exports only the PDFium API (FPDF*, FORM_*, FSDK_*): no Abseil, ICU, partition_alloc, base:: or C++ library
#   symbols, and no allocator functions (malloc, free, operator new, ...), which would interpose the copies of other
#   libraries in the process (libnode, libc) when it is loaded with RTLD_GLOBAL
# - it needs no Chromium component library (libthird_party_*, libchrome_*, libbase_*, libicu*)

set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 <libpdfium.so>" >&2
    exit 2
fi

LIB="$1"
if [[ ! -f "${LIB}" ]]; then
    echo "error: ${LIB} not found" >&2
    exit 2
fi

status=0

EXPORTS=$(nm -D --defined-only "${LIB}" | awk '{print $NF}' | sed 's/@.*//' | sort -u)
API_COUNT=$(echo "${EXPORTS}" | grep -cE '^(FPDF|FORM_|FSDK_)' || true)
OTHER=$(echo "${EXPORTS}" | grep -vE '^(FPDF|FORM_|FSDK_)' | grep -v '^$' || true)
if [[ "${API_COUNT}" -eq 0 ]]; then
    echo "error: ${LIB} exports no PDFium API symbol" >&2
    status=1
fi
if [[ -n "${OTHER}" ]]; then
    echo "error: ${LIB} exports $(echo "${OTHER}" | wc -l) symbols that are not PDFium API, e.g.:" >&2
    echo "${OTHER}" | head -20 | sed 's/^/  /' >&2
    status=1
fi

NEEDED=$(readelf -d "${LIB}" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
BAD_NEEDED=$(echo "${NEEDED}" | grep -E '^lib(third_party_|chrome_|base_|icu)' || true)
if [[ -n "${BAD_NEEDED}" ]]; then
    echo "error: ${LIB} needs Chromium component libraries:" >&2
    echo "${BAD_NEEDED}" | sed 's/^/  /' >&2
    status=1
fi

if [[ ${status} -eq 0 ]]; then
    echo "-- ${LIB}: self-contained, exports ${API_COUNT} PDFium API symbols only; needs: $(echo ${NEEDED})"
fi
exit ${status}
