#!/usr/bin/env bash
#
# Kyn integration test suite.
#
# Positive cases compile, link and execute real programs and compare their
# exit status (and stdout, when a .out file exists).
# Negative cases must fail with a specific diagnostic code.
# The interop check builds a Kyn + C + Zig project through kyn-build.

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
KYNC=${KYNC:-"$ROOT/zig-out/bin/kync"}
KYNBUILD=${KYNBUILD:-"$ROOT/zig-out/bin/kyn-build"}
KYNELF=${KYNELF:-"$ROOT/zig-out/bin/kyn-elf"}
KYN=${KYN:-"$ROOT/zig-out/bin/kyn"}
PROFILE=${PROFILE:-safe}
BUILD=1

usage() {
    cat <<'EOF'
Usage: tests/integration/run.sh [options]

Options:
  --kync <path>      Compiler under test (default: zig-out/bin/kync)
  --kyn-build <path> Build tool under test (default: zig-out/bin/kyn-build)
  --kyn-elf <path>   ELF inspection tool under test (default: zig-out/bin/kyn-elf)
  --kyn <path>       Friendly entry point under test (default: zig-out/bin/kyn)
  --profile <name>   Profile used for positive cases (default: safe)
  --no-build         Do not build the toolchain when binaries are missing
  -h, --help         Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --kync)
            KYNC=$2
            shift 2
            ;;
        --kyn-build)
            KYNBUILD=$2
            shift 2
            ;;
        --kyn-elf)
            KYNELF=$2
            shift 2
            ;;
        --kyn)
            KYN=$2
            shift 2
            ;;
        --profile)
            PROFILE=$2
            shift 2
            ;;
        --no-build)
            BUILD=0
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [ ! -x "$KYNC" ] || [ ! -x "$KYNBUILD" ]; then
    if [ "$BUILD" -eq 0 ]; then
        echo "error: toolchain binaries are missing; build with 'zig build' first" >&2
        exit 2
    fi
    echo "building toolchain..."
    (cd "$ROOT" && zig build) || exit 2
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/kyn-integration.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/work"

pass=0
fail=0

ok() {
    pass=$((pass + 1))
    printf '  ok   %s\n' "$1"
}

bad() {
    fail=$((fail + 1))
    printf '  FAIL %s\n' "$1"
    if [ -n "${2:-}" ]; then
        printf '%s\n' "$2" | sed 's/^/       /'
    fi
}

echo "positive cases (profile: $PROFILE)"

for case_file in "$ROOT"/tests/integration/cases/*.kyn; do
    name=$(basename "$case_file" .kyn)
    expected_exit=0
    if [ -f "${case_file%.kyn}.exit" ]; then
        expected_exit=$(tr -d '[:space:]' <"${case_file%.kyn}.exit")
    fi

    # A `.args` file holds the program arguments, one per line, so a case can
    # exercise the `argc`/`argv` entry point. Empty lines are meaningful (an
    # empty argument) and a missing file means no arguments at all.
    case_args=()
    if [ -f "${case_file%.kyn}.args" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            case_args+=("$line")
        done <"${case_file%.kyn}.args"
    fi

    stdout_file="$TMP/$name.stdout"
    stderr_file="$TMP/$name.stderr"
    status=0
    run_args=()
    if [ ${#case_args[@]} -gt 0 ]; then
        run_args=(-- "${case_args[@]}")
    fi
    (cd "$TMP/work" && "$KYNC" run "$case_file" --profile "$PROFILE" "${run_args[@]}" >"$stdout_file" 2>"$stderr_file") || status=$?

    if [ "$status" -ne "$expected_exit" ]; then
        bad "$name: expected exit $expected_exit, got $status" "$(cat "$stderr_file")"
        continue
    fi

    if [ -f "${case_file%.kyn}.out" ]; then
        if ! diff -u "${case_file%.kyn}.out" "$stdout_file" >"$TMP/$name.diff"; then
            bad "$name: stdout mismatch" "$(cat "$TMP/$name.diff")"
            continue
        fi
    fi

    ok "$name"
done

echo "profile matrix"

for profile in debug safe release fast; do
    case_file="$ROOT/tests/integration/cases/structs.kyn"
    status=0
    (cd "$TMP/work" && "$KYNC" run "$case_file" --profile "$profile" >/dev/null 2>"$TMP/profile-$profile.stderr") || status=$?
    if [ "$status" -eq 30 ]; then
        ok "structs ($profile)"
    else
        bad "structs ($profile): expected exit 30, got $status" "$(cat "$TMP/profile-$profile.stderr")"
    fi

    for check_case in overflow_add_i32 runtime_bounds runtime_slice_bounds runtime_division overflow_shift runtime_null_deref runtime_null_slice; do
        check_file="$ROOT/tests/integration/cases/$check_case.kyn"
        expected=$(tr -d '[:space:]' <"$ROOT/tests/integration/cases/$check_case.exit")
        status=0
        (cd "$TMP/work" && "$KYNC" run "$check_file" --profile "$profile" >/dev/null 2>"$TMP/profile-$profile-$check_case.stderr") || status=$?
        if [ "$status" -eq "$expected" ]; then
            ok "runtime check $check_case ($profile)"
        else
            bad "runtime check $check_case ($profile): expected exit $expected, got $status" "$(cat "$TMP/profile-$profile-$check_case.stderr")"
        fi
    done
done

echo "negative cases"

for case_file in "$ROOT"/tests/integration/errors/*.kyn; do
    name=$(basename "$case_file" .kyn)
    code_file="${case_file%.kyn}.code"
    if [ ! -f "$code_file" ]; then
        bad "$name: missing $code_file"
        continue
    fi
    code=$(tr -d '[:space:]' <"$code_file")

    stderr_file="$TMP/error-$name.stderr"
    status=0
    "$KYNC" check "$case_file" >/dev/null 2>"$stderr_file" || status=$?

    if [ "$status" -eq 0 ]; then
        bad "$name: expected failure, compiler succeeded"
        continue
    fi
    if ! grep -qF "error[$code]" "$stderr_file"; then
        bad "$name: expected diagnostic $code" "$(cat "$stderr_file")"
        continue
    fi
    ok "$name ($code)"
done

imported_diag="$TMP/imported-diagnostic.stderr"
status=0
"$KYNC" check "$ROOT/tests/integration/errors/imported_unknown.kyn" >/dev/null 2>"$imported_diag" || status=$?
if [ "$status" -ne 0 ] && grep -qF "modules/unknown.kyn:" "$imported_diag" && grep -qF "error[E0427]" "$imported_diag"; then
    ok "diagnostics retain imported source locations"
else
    bad "diagnostics retain imported source locations" "$(cat "$imported_diag")"
fi

echo "diagnostic documentation"

if "${PYTHON:-python3}" "$ROOT/tests/integration/check_diagnostic_docs.py" >"$TMP/diagnostic-docs.log" 2>&1; then
    ok "diagnostic codes documented"
else
    bad "diagnostic codes documented" "$(cat "$TMP/diagnostic-docs.log")"
fi

if "${PYTHON:-python3}" "$ROOT/tests/integration/check_docs_links.py" >"$TMP/docs-links.log" 2>&1; then
    ok "documentation links resolve"
else
    bad "documentation links resolve" "$(cat "$TMP/docs-links.log")"
fi

echo "tool metadata"

if "${PYTHON:-python3}" "$ROOT/tests/integration/check_versions.py" --kync "$KYNC" --kyn-build "$KYNBUILD" --kyn "$KYN" >"$TMP/tool-metadata.log" 2>&1; then
    ok "version metadata consistent"
else
    bad "version metadata consistent" "$(cat "$TMP/tool-metadata.log")"
fi

echo "elf inspection"

# `kyn-elf` reads what `emit-obj` produced, so these checks run against a real
# object file rather than a fixture: the numbers must agree with the file.
elf_obj="$TMP/inspect.o"
if "$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" -o "$elf_obj" >/dev/null 2>&1; then
    elf_out=$("$KYNELF" "$elf_obj" 2>"$TMP/elf.err") || true
    # Identify rows by name and type, never by index or column position. This
    # check first asserted `.text` at index 1 and failed in CI: there the system
    # clang emits 8 sections with `.strtab` first and `.text` second, while the
    # local toolchain emits 9. Section order and count are properties of the
    # assembler, not of this tool, so asserting them tests the wrong thing.
    has_text=$(printf '%s\n' "$elf_out" | awk '$2 == ".text" && $3 == "PROGBITS"' | wc -l)
    has_symtab=$(printf '%s\n' "$elf_out" | awk '$2 == ".symtab" && $3 == "SYMTAB"' | wc -l)
    if printf '%s' "$elf_out" | grep -q "Type: REL" \
        && printf '%s' "$elf_out" | grep -q "Machine: x86_64 (62)" \
        && [ "$has_text" -eq 1 ] && [ "$has_symtab" -eq 1 ]; then
        ok "elf header and sections"
    else
        bad "elf header and sections" "$elf_out$(cat "$TMP/elf.err")"
    fi

    # The entry point symbol the linker will look for must be reported as a
    # GLOBAL FUNC in .text with a non-zero size -- that is the fact a size
    # report is built on.
    if "$KYNELF" symbols "$elf_obj" | grep -qE "main +FUNC +GLOBAL +\.text +0 +[1-9][0-9]*"; then
        ok "elf symbols"
    else
        bad "elf symbols" "$("$KYNELF" symbols "$elf_obj")"
    fi

    # The summary must balance: section contents plus the section header table
    # plus the 64-byte ELF header is exactly the file. If this fails, either a
    # section was double counted or NOBITS was counted as file bytes.
    elf_summary=$("$KYNELF" "$elf_obj" 2>/dev/null | sed -n '/\[Summary\]/,$p')
    contents=$(printf '%s\n' "$elf_summary" | awk '/section contents/ {print $NF}')
    headers=$(printf '%s\n' "$elf_summary" | awk '/section headers/ {print $NF}')
    elfhdr=$(printf '%s\n' "$elf_summary" | awk '/elf header/ {print $NF}')
    gaps=$(printf '%s\n' "$elf_summary" | awk '/alignment and gaps/ {print $NF}')
    filebytes=$(printf '%s\n' "$elf_summary" | awk '/file bytes/ {print $NF}')
    if [ -n "$contents" ] && [ -n "$headers" ] && [ -n "$elfhdr" ] && [ -n "$gaps" ] && [ -n "$filebytes" ] \
        && [ $((contents + headers + elfhdr + gaps)) -eq "$filebytes" ]; then
        ok "elf summary accounts for every byte"
    else
        bad "elf summary accounts for every byte" "contents=$contents headers=$headers elf=$elfhdr gaps=$gaps file=$filebytes"
    fi

    # The classified symbol sizes must be plausible against the section they
    # live in: code cannot exceed .text, or the size model is broken.
    code=$(printf '%s\n' "$elf_summary" | awk '/code .symbols typed FUNC/ {print $NF}')
    text_size=$(printf '%s\n' "$elf_out" | awk '$2 == ".text" {print $NF}')
    if [ -n "$code" ] && [ -n "$text_size" ] && [ "$code" -le "$text_size" ]; then
        ok "elf code total fits its section"
    else
        bad "elf code total fits its section" "code=$code text=$text_size"
    fi

    # The header says how many sections there are; the table must print exactly
    # that many rows. This holds for any assembler, so it checks the tool rather
    # than the environment.
    declared=$(printf '%s\n' "$elf_out" | awk '/^Sections:/ {print $2}')
    printed=$(printf '%s\n' "$elf_out" | awk '/^\[Sections\]/{f=1;next} /^\[/{f=0} f && NF>=3 && $1 ~ /^[0-9]+$/ {n++} END{print n+0}')
    if [ -n "$declared" ] && [ "$declared" -eq "$printed" ]; then
        ok "elf prints every declared section"
    else
        bad "elf prints every declared section" "declared=$declared printed=$printed"
    fi

    # The command word is position-independent: this was a real defect on the
    # first cut, where `-w symbols obj` failed as "one file is expected".
    if diff -q <("$KYNELF" -w symbols "$elf_obj") <("$KYNELF" symbols -w "$elf_obj") >/dev/null 2>&1 \
        && "$KYNELF" "$elf_obj" symbols | grep -q "^\[Symbols\]"; then
        ok "elf command word is position-independent"
    else
        bad "elf command word is position-independent" "$("$KYNELF" -w symbols "$elf_obj" 2>&1 | head -3)"
    fi

    elf_status=0
    "$KYNELF" header sections "$elf_obj" >/dev/null 2>"$TMP/elf-twocmd.err" || elf_status=$?
    if [ "$elf_status" -eq 2 ] && grep -q "more than one command" "$TMP/elf-twocmd.err"; then
        ok "elf rejects two command words"
    else
        bad "elf rejects two command words: expected exit 2" "$(cat "$TMP/elf-twocmd.err")"
    fi

    # --- size attribution -------------------------------------------------
    # The attribution must balance against the section it describes. `.text` in
    # an emitted object holds the functions plus inter-function alignment, so
    # symbols alone are not expected to fill it; what must hold is that they
    # never exceed it, and that the reported split adds up.
    size_out=$("$KYNELF" size "$elf_obj" 2>"$TMP/size.err") || true
    size_text=$("$KYNELF" size "$elf_obj" 2>/dev/null | awk '$1 == ".text" && $4 ~ /^[0-9]+$/ {print $2, $3, $4}')
    size_file=$(printf '%s\n' "$size_text" | awk '{print $1}')
    size_syms=$(printf '%s\n' "$size_text" | awk '{print $2}')
    size_unnamed=$(printf '%s\n' "$size_text" | awk '{print $3}')
    if [ -n "$size_file" ] && [ -n "$size_syms" ] && [ -n "$size_unnamed" ] \
        && [ $((size_syms + size_unnamed)) -eq "$size_file" ]; then
        ok "elf size splits .text into symbols and padding"
    else
        bad "elf size splits .text into symbols and padding" "row=[$size_text]$("$KYNELF" size "$elf_obj" 2>&1 | head -20)"
    fi

    # `main` is the one symbol the linker needs, and its size must appear as a
    # row under `.text` -- not only inside the section total.
    if "$KYNELF" size "$elf_obj" | awk '$1 == "main" && $2 == ".text" && $4 > 0' | grep -q .; then
        ok "elf size attributes main to .text"
    else
        bad "elf size attributes main to .text" "$("$KYNELF" size "$elf_obj" 2>&1 | head -20)"
    fi

    # The totals must be readable by a script; a hand-written JSON emitter that
    # produces something a parser rejects is worse than no JSON at all.
    if "$KYNELF" size-json "$elf_obj" 2>"$TMP/sizejson.err" \
        | "${PYTHON:-python3}" -c 'import json,sys; d=json.load(sys.stdin); assert d["totals"]["code"] > 0; assert [s for s in d["symbols"] if s["name"] == "main"]' 2>>"$TMP/sizejson.err"; then
        ok "elf size-json is valid JSON with the expected shape"
    else
        bad "elf size-json is valid JSON with the expected shape" "$(cat "$TMP/sizejson.err")"
    fi

    # Comparing a file with itself must show no change at all: this is the
    # property that makes a comparison trustworthy, and an unstable sort or a
    # keyed-on-the-wrong-field comparison would break it.
    if "$KYNELF" compare "$elf_obj" "$elf_obj" | grep -q "0 unchanged\|unchanged" \
        && "$KYNELF" compare "$elf_obj" "$elf_obj" | grep -qE "code +0 " \
        && ! "$KYNELF" compare "$elf_obj" "$elf_obj" | grep -q "\[Added\]\|\[Removed\]"; then
        ok "elf compare of a file with itself shows no change"
    else
        bad "elf compare of a file with itself shows no change" "$("$KYNELF" compare "$elf_obj" "$elf_obj" 2>&1 | head -10)"
    fi

    # Two different objects genuinely differ, and the report must say so rather
    # than reporting everything as unchanged.
    if "$KYNC" emit-obj "$ROOT/tests/integration/cases/size/other.kyn" -o "$TMP/size-other.o" >/dev/null 2>&1; then
        if "$KYNELF" compare "$elf_obj" "$TMP/size-other.o" | grep -qE "\[Added\]|\[Removed\]|\[Grew or shrank\]"; then
            ok "elf compare reports differences between two objects"
        else
            bad "elf compare reports differences between two objects" "$("$KYNELF" compare "$elf_obj" "$TMP/size-other.o" 2>&1)"
        fi
    else
        bad "elf compare reports differences between two objects" "could not build the second object"
    fi

    # `compare` needs two files and must say so, with the usage exit code.
    elf_status=0
    "$KYNELF" compare "$elf_obj" >/dev/null 2>"$TMP/elf-compare-one.err" || elf_status=$?
    if [ "$elf_status" -eq 2 ] && grep -q "compare needs two files" "$TMP/elf-compare-one.err"; then
        ok "elf compare rejects a single file"
    else
        bad "elf compare rejects a single file: expected exit 2" "$(cat "$TMP/elf-compare-one.err")"
    fi

    # Every other command keeps rejecting a second file.
    elf_status=0
    "$KYNELF" size "$elf_obj" "$TMP/size-other.o" >/dev/null 2>"$TMP/elf-two.err" || elf_status=$?
    if [ "$elf_status" -eq 2 ] && grep -q "one file is expected" "$TMP/elf-two.err"; then
        ok "elf size rejects a second file"
    else
        bad "elf size rejects a second file: expected exit 2" "$(cat "$TMP/elf-two.err")"
    fi

    # A symbol in `.bss` has a size and no file bytes. Reporting it as an
    # overlap was a real defect, found on a linked executable; this keeps it
    # from coming back when a `.bss` symbol is present.
    if ! "$KYNELF" size "$elf_obj" | grep -q "OVERLAP"; then
        ok "elf size reports no spurious overlap"
    else
        bad "elf size reports no spurious overlap" "$("$KYNELF" size "$elf_obj" | grep OVERLAP)"
    fi

    # A header-only view must not print a section table.
    if "$KYNELF" header "$elf_obj" | grep -q "^Type: REL" \
        && ! "$KYNELF" header "$elf_obj" | grep -q "\[Sections\]"; then
        ok "elf header command is scoped"
    else
        bad "elf header command is scoped" "$("$KYNELF" header "$elf_obj")"
    fi
else
    bad "elf inspection" "could not produce an object file to inspect"
fi

# A usage failure and an unreadable file are different failures with different
# exit codes, and both must say which file was meant.
elf_status=0
"$KYNELF" --nope "$elf_obj" >/dev/null 2>"$TMP/elf-usage.err" || elf_status=$?
if [ "$elf_status" -eq 2 ] && grep -q "unknown option '--nope'" "$TMP/elf-usage.err"; then
    ok "elf usage failure"
else
    bad "elf usage failure: expected exit 2" "$(cat "$TMP/elf-usage.err")"
fi

printf 'not an elf file' >"$TMP/notelf.bin"
elf_status=0
"$KYNELF" "$TMP/notelf.bin" >/dev/null 2>"$TMP/elf-bad.err" || elf_status=$?
if [ "$elf_status" -eq 1 ] && grep -q "does not start with the ELF magic" "$TMP/elf-bad.err"; then
    ok "elf rejects a non-ELF file"
else
    bad "elf rejects a non-ELF file: expected exit 1" "$(cat "$TMP/elf-bad.err")"
fi

elf_status=0
"$KYNELF" "$TMP/does-not-exist.o" >/dev/null 2>"$TMP/elf-missing.err" || elf_status=$?
if [ "$elf_status" -eq 1 ] && grep -q "FileNotFound" "$TMP/elf-missing.err"; then
    ok "elf reports an unreadable file"
else
    bad "elf reports an unreadable file: expected exit 1" "$(cat "$TMP/elf-missing.err")"
fi

echo "kyn entry point"

# `kyn` is the documented way in, so the suite drives it the way a user does:
# create a project, build it, run it, check it, inspect it, clean it. Every step
# asserts on real output from the real tools, and the project lives in $TMP so
# nothing is written into the repository.
kyn_project="$TMP/entry"
kyn_status=0
(
    cd "$TMP" && "$KYN" new entry >"$TMP/kyn-new.out" 2>"$TMP/kyn-new.err"
) || kyn_status=$?
if [ "$kyn_status" -eq 0 ] \
    && [ -f "$kyn_project/kyn.build" ] \
    && [ -f "$kyn_project/src/main.kyn" ] \
    && grep -q 'project "entry"' "$kyn_project/kyn.build"; then
    ok "kyn new creates a buildable project"
else
    bad "kyn new creates a buildable project" "status=$kyn_status $(cat "$TMP/kyn-new.err")"
fi

# The generated build file must be accepted by kyn-build itself: a template that
# only its own reader understands would be worthless.
kyn_status=0
(cd "$kyn_project" && "$KYN" build >"$TMP/kyn-build.out" 2>"$TMP/kyn-build.err") || kyn_status=$?
# `kyn-build` writes its per-target progress on stderr and `kyn` writes its own
# guidance on stdout, so both streams are checked -- asserting the artifact and
# one line from each is what proves the delegation actually ran.
if [ "$kyn_status" -eq 0 ] && [ -x "$kyn_project/build/entry/entry" ] \
    && cat "$TMP/kyn-build.out" "$TMP/kyn-build.err" | grep -q "entry: building" \
    && grep -q "kyn run" "$TMP/kyn-build.out"; then
    ok "kyn build builds the generated project"
else
    bad "kyn build builds the generated project" "status=$kyn_status out=$(cat "$TMP/kyn-build.out") err=$(cat "$TMP/kyn-build.err")"
fi

kyn_status=0
kyn_run_out=$(cd "$kyn_project" && "$KYN" run 2>"$TMP/kyn-run.err") || kyn_status=$?
if [ "$kyn_status" -eq 0 ] && printf '%s' "$kyn_run_out" | grep -q "Hello from Kyn!"; then
    ok "kyn run runs the project"
else
    bad "kyn run runs the project" "status=$kyn_status $kyn_run_out $(cat "$TMP/kyn-run.err")"
fi

# The exit status must be the program's, not the wrapper's: a project that
# returns 7 must make `kyn run` exit 7.
printf 'extern fn puts(s: *const u8) i32;\n\nfn main() i32 {\n    puts("seven");\n    return 7;\n}\n' \
    >"$kyn_project/src/main.kyn"
kyn_status=0
(cd "$kyn_project" && "$KYN" run >/dev/null 2>&1) || kyn_status=$?
if [ "$kyn_status" -eq 7 ]; then
    ok "kyn run propagates the program exit status"
else
    bad "kyn run propagates the program exit status: expected 7" "got $kyn_status"
fi

# Arguments after `--` belong to the program and must arrive unmangled.
printf 'extern fn printf(fmt: *const u8, ...) i32;\n\nfn main(argc: i32, argv: **u8) i32 {\n    printf("argc=%%d\\n", argc);\n    return 0;\n}\n' \
    >"$kyn_project/src/main.kyn"
kyn_status=0
kyn_args_out=$(cd "$kyn_project" && "$KYN" run -- one two 2>"$TMP/kyn-args.err") || kyn_status=$?
# `one` and `two` follow the program name, so the program sees argc == 3. The
# expected value is derived from the invocation above, not from an assumption.
if [ "$kyn_status" -eq 0 ] && printf '%s' "$kyn_args_out" | grep -q "argc=3"; then
    ok "kyn run forwards program arguments"
else
    bad "kyn run forwards program arguments" "status=$kyn_status $kyn_args_out $(cat "$TMP/kyn-args.err")"
fi

kyn_status=0
kyn_verify_out=$(cd "$kyn_project" && "$KYN" verify 2>"$TMP/kyn-verify.err") || kyn_status=$?
if [ "$kyn_status" -eq 0 ] && printf '%s' "$kyn_verify_out" | grep -q "ok src/main.kyn"; then
    ok "kyn verify checks every listed source"
else
    bad "kyn verify checks every listed source" "status=$kyn_status $kyn_verify_out"
fi

kyn_status=0
kyn_inspect_out=$(cd "$kyn_project" && "$KYN" inspect 2>"$TMP/kyn-inspect.err") || kyn_status=$?
# The report must describe *the built artifact*, so the assertions are about
# structure (a file line naming the artifact, a section table, a machine) and
# not about the ELF `e_type`: a system clang linked the artifact as PIE on CI
# and reported `DYN` where the local toolchain reported `EXEC`. Which of the two
# the linker produces is the linker's decision, not this tool's.
if [ "$kyn_status" -eq 0 ] \
    && printf '%s' "$kyn_inspect_out" | grep -q "^File: .*build/entry/entry" \
    && printf '%s' "$kyn_inspect_out" | grep -qE "^Type: (EXEC|DYN)" \
    && printf '%s' "$kyn_inspect_out" | grep -q "^Machine: " \
    && printf '%s' "$kyn_inspect_out" | grep -q "^\[Sections\]"; then
    ok "kyn inspect reports the built binary"
else
    bad "kyn inspect reports the built binary" "status=$kyn_status out=$(printf '%s' "$kyn_inspect_out" | head -4) err=$(cat "$TMP/kyn-inspect.err")"
fi

# The generator can scaffold a project with C and Zig helpers. The claim that
# matters is not that the files exist -- it is that the project builds and runs
# as written, and returns the value the helpers compute. A template whose
# declarations or exports are wrong would fail here and nowhere else.
kyn_hybrid="$TMP/hybrid"
kyn_status=0
(cd "$TMP" && "$KYN" new hybrid --c --zig >"$TMP/kyn-hybrid-new.out" 2>"$TMP/kyn-hybrid-new.err") || kyn_status=$?
if [ "$kyn_status" -eq 0 ] \
    && [ -f "$kyn_hybrid/src/math.c" ] \
    && [ -f "$kyn_hybrid/zig/math.zig" ] \
    && grep -q 'c_sources: \["src/math.c"\]' "$kyn_hybrid/kyn.build" \
    && grep -q 'zig_sources: \["zig/math.zig"\]' "$kyn_hybrid/kyn.build"; then
    ok "kyn new --c --zig scaffolds and wires both helpers"
else
    bad "kyn new --c --zig scaffolds and wires both helpers" "status=$kyn_status $(cat "$TMP/kyn-hybrid-new.err")"
fi

# The generated C and Zig helpers compute c_add(2, 3) + zig_mul(4, 5) = 25.
# The program's exit status is the assertion: it proves the declarations, the
# exports, the link and the call all match.
kyn_status=0
(cd "$kyn_hybrid" && "$KYN" build >"$TMP/kyn-hybrid-build.out" 2>"$TMP/kyn-hybrid-build.err") || kyn_status=$?
if [ "$kyn_status" -eq 0 ] && [ -x "$kyn_hybrid/build/hybrid/hybrid" ]; then
    kyn_run_status=0
    "$kyn_hybrid/build/hybrid/hybrid" >/dev/null 2>&1 || kyn_run_status=$?
    if [ "$kyn_run_status" -eq 25 ]; then
        ok "kyn new --c --zig builds and runs a project whose helpers return 25"
    else
        bad "kyn new --c --zig builds and runs a project whose helpers return 25" "exit=$kyn_run_status"
    fi
else
    bad "kyn new --c --zig builds and runs a project whose helpers return 25" "build=$kyn_status $(cat "$TMP/kyn-hybrid-build.err")"
fi

# A language given twice must produce one helper, not two copies of the same
# file, and a plain `kyn new` must stay single-language.
kyn_status=0
(cd "$TMP" && "$KYN" new dedup --c --lang c >/dev/null 2>"$TMP/kyn-dedup.err") || kyn_status=$?
if [ "$kyn_status" -eq 0 ] && [ -f "$TMP/dedup/src/math.c" ] && [ ! -d "$TMP/dedup/zig" ] \
    && [ "$(grep -c 'c_sources' "$TMP/dedup/kyn.build")" -eq 1 ]; then
    ok "kyn new collapses a repeated language"
else
    bad "kyn new collapses a repeated language" "status=$kyn_status $(cat "$TMP/kyn-dedup.err")"
fi

# The plain generator is unchanged: no helper files, no helper lines.
kyn_status=0
(cd "$TMP" && "$KYN" new plain2 >/dev/null 2>"$TMP/kyn-plain2.err") || kyn_status=$?
if [ "$kyn_status" -eq 0 ] && [ ! -f "$TMP/plain2/src/math.c" ] && [ ! -d "$TMP/plain2/zig" ] \
    && ! grep -q "c_sources\|zig_sources" "$TMP/plain2/kyn.build" \
    && grep -q "return 0;" "$TMP/plain2/src/main.kyn"; then
    ok "kyn new without a language stays single-language"
else
    bad "kyn new without a language stays single-language" "status=$kyn_status $(cat "$TMP/kyn-plain2.err")"
fi

# An unknown language is a usage error, not a silently ignored flag.
kyn_status=0
(cd "$TMP" && "$KYN" new badlang --lang rust >/dev/null 2>"$TMP/kyn-badlang.err") || kyn_status=$?
if [ "$kyn_status" -eq 2 ] && grep -q "unknown language 'rust'" "$TMP/kyn-badlang.err"; then
    ok "kyn new rejects an unknown language"
else
    bad "kyn new rejects an unknown language: expected exit 2" "status=$kyn_status $(cat "$TMP/kyn-badlang.err")"
fi

# `kyn size` must work on the linked artifact, not just on an object file, and
# must resolve the artifact the same way `inspect` does. It runs before `clean`
# below, which removes the build directory.
kyn_status=0
kyn_size_out=$(cd "$kyn_project" && "$KYN" size 2>"$TMP/kyn-size.err") || kyn_status=$?
if [ "$kyn_status" -eq 0 ] \
    && printf '%s' "$kyn_size_out" | grep -q "^File: .*build/entry/entry" \
    && printf '%s' "$kyn_size_out" | grep -q "^\[Sections\]" \
    && printf '%s' "$kyn_size_out" | grep -q "^\[Symbols\]" \
    && printf '%s' "$kyn_size_out" | grep -qE "^  code \(FUNC\) +[0-9]+"; then
    ok "kyn size attributes the built binary"
else
    bad "kyn size attributes the built binary" "status=$kyn_status out=$(printf '%s' "$kyn_size_out" | head -4) err=$(cat "$TMP/kyn-size.err")"
fi

# Comparing the artifact with itself, through the friendly command, must come
# back clean: this exercises the argument plumbing from `kyn` into `kyn-elf`.
kyn_status=0
kyn_compare_out=$(cd "$kyn_project" && "$KYN" size --compare build/entry/entry 2>"$TMP/kyn-compare.err") || kyn_status=$?
if [ "$kyn_status" -eq 0 ] \
    && printf '%s' "$kyn_compare_out" | grep -q "^Comparing " \
    && printf '%s' "$kyn_compare_out" | grep -qE "code +0 " \
    && ! printf '%s' "$kyn_compare_out" | grep -q "\[Added\]"; then
    ok "kyn size --compare compares two artifacts"
else
    bad "kyn size --compare compares two artifacts" "status=$kyn_status out=$(printf '%s' "$kyn_compare_out" | head -4) err=$(cat "$TMP/kyn-compare.err")"
fi

# `--compare` belongs to `size`. Silently ignoring it on another command would
# let a user believe the build had been compared.
kyn_status=0
(cd "$kyn_project" && "$KYN" build --compare build/entry/entry >/dev/null 2>"$TMP/kyn-compare-misuse.err") || kyn_status=$?
if [ "$kyn_status" -eq 2 ] && grep -q "only meaningful for" "$TMP/kyn-compare-misuse.err"; then
    ok "kyn rejects --compare outside size"
else
    bad "kyn rejects --compare outside size: expected exit 2" "status=$kyn_status $(cat "$TMP/kyn-compare-misuse.err")"
fi

# `kyn bench` times the artifact. The assertions are about the report's shape
# and about the plumbing, not about the numbers: wall times depend on the
# machine, and a test that pins them would fail on every slower runner.
kyn_status=0
kyn_bench_out=$(cd "$kyn_project" && "$KYN" bench --runs 3 2>"$TMP/kyn-bench.err") || kyn_status=$?
if [ "$kyn_status" -eq 0 ] \
    && printf '%s' "$kyn_bench_out" | grep -qE "^Bench: .* \(3 runs\)$" \
    && printf '%s' "$kyn_bench_out" | grep -qE "^  wall +min .* median .* mean .* max" \
    && printf '%s' "$kyn_bench_out" | grep -qE "^  spread .*\([0-9]+% of median\)$"; then
    ok "kyn bench reports a distribution over the requested runs"
else
    bad "kyn bench reports a distribution over the requested runs" "status=$kyn_status out=$(printf '%s' "$kyn_bench_out" | head -4) err=$(cat "$TMP/kyn-bench.err")"
fi

# `--runs` must actually change the run count. Asserting only that the report
# exists would pass even if the flag were parsed and dropped, which is exactly
# the defect `--compare` had in the previous cycle.
kyn_status=0
kyn_bench_one=$(cd "$kyn_project" && "$KYN" bench --runs 1 2>/dev/null) || kyn_status=$?
if [ "$kyn_status" -eq 0 ] && printf '%s' "$kyn_bench_one" | grep -qE "^Bench: .* \(1 run\)$"; then
    ok "kyn bench honours --runs"
else
    bad "kyn bench honours --runs" "status=$kyn_status out=$(printf '%s' "$kyn_bench_one" | head -2)"
fi

# A rejected iteration count is a usage error, and the message names the value.
kyn_status=0
(cd "$kyn_project" && "$KYN" bench --runs 0 >/dev/null 2>"$TMP/kyn-runs0.err") || kyn_status=$?
if [ "$kyn_status" -eq 2 ] && grep -q "must be at least 1" "$TMP/kyn-runs0.err"; then
    ok "kyn bench rejects zero runs"
else
    bad "kyn bench rejects zero runs: expected exit 2" "status=$kyn_status $(cat "$TMP/kyn-runs0.err")"
fi

kyn_status=0
(cd "$kyn_project" && "$KYN" bench --runs nope >/dev/null 2>"$TMP/kyn-runsbad.err") || kyn_status=$?
if [ "$kyn_status" -eq 2 ] && grep -q "positive whole number" "$TMP/kyn-runsbad.err"; then
    ok "kyn bench rejects a non-numeric run count"
else
    bad "kyn bench rejects a non-numeric run count: expected exit 2" "status=$kyn_status $(cat "$TMP/kyn-runsbad.err")"
fi

# `--runs` belongs to `bench`, for the same reason `--compare` belongs to `size`.
kyn_status=0
(cd "$kyn_project" && "$KYN" build --runs 5 >/dev/null 2>"$TMP/kyn-runs-misuse.err") || kyn_status=$?
if [ "$kyn_status" -eq 2 ] && grep -q "only meaningful for" "$TMP/kyn-runs-misuse.err"; then
    ok "kyn rejects --runs outside bench"
else
    bad "kyn rejects --runs outside bench: expected exit 2" "status=$kyn_status $(cat "$TMP/kyn-runs-misuse.err")"
fi

# Timing a program that fails would report the cost of dying, so it is refused
# rather than measured.
# `kyn new` takes a project *name*, not a path, so the fixture is created from
# its parent directory under a plain name.
kyn_fail="$TMP/kyn-bench-fail"
if (cd "$TMP" && "$KYN" new kyn-bench-fail >/dev/null 2>&1); then
    printf 'fn main() i32 {\n    return 5;\n}\n' >"$kyn_fail/src/main.kyn"
fi
if [ -f "$kyn_fail/src/main.kyn" ] && (cd "$kyn_fail" && "$KYN" build >/dev/null 2>&1); then
    kyn_status=0
    (cd "$kyn_fail" && "$KYN" bench --runs 2 >/dev/null 2>"$TMP/kyn-bench-fail.err") || kyn_status=$?
    if [ "$kyn_status" -eq 1 ] && grep -q "exited with 5" "$TMP/kyn-bench-fail.err"; then
        ok "kyn bench refuses to time a failing program"
    else
        bad "kyn bench refuses to time a failing program: expected exit 1" "status=$kyn_status $(cat "$TMP/kyn-bench-fail.err")"
    fi
else
    bad "kyn bench refuses to time a failing program" "could not build the failing project"
fi

# The project is found from a subdirectory, which is what makes the tool usable
# inside an editor or a nested shell.
kyn_status=0
(cd "$kyn_project/src" && "$KYN" verify >/dev/null 2>&1) || kyn_status=$?
if [ "$kyn_status" -eq 0 ]; then
    ok "kyn finds the project from a subdirectory"
else
    bad "kyn finds the project from a subdirectory" "status=$kyn_status"
fi

kyn_status=0
(cd "$kyn_project" && "$KYN" clean >/dev/null 2>&1) || kyn_status=$?
if [ "$kyn_status" -eq 0 ] && [ ! -d "$kyn_project/build" ] && [ -f "$kyn_project/kyn.build" ]; then
    ok "kyn clean removes only the build directory"
else
    bad "kyn clean removes only the build directory" "status=$kyn_status"
fi

# Usage errors are their own class: exit 2, and the message names the problem.
kyn_status=0
"$KYN" frobnicate >/dev/null 2>"$TMP/kyn-cmd.err" || kyn_status=$?
if [ "$kyn_status" -eq 2 ] && grep -q "unknown command 'frobnicate'" "$TMP/kyn-cmd.err"; then
    ok "kyn rejects an unknown command"
else
    bad "kyn rejects an unknown command: expected exit 2" "status=$kyn_status $(cat "$TMP/kyn-cmd.err")"
fi

kyn_status=0
"$KYN" new "bad name" >/dev/null 2>"$TMP/kyn-name.err" || kyn_status=$?
if [ "$kyn_status" -eq 2 ] && grep -q "invalid project name" "$TMP/kyn-name.err"; then
    ok "kyn rejects an invalid project name"
else
    bad "kyn rejects an invalid project name: expected exit 2" "status=$kyn_status $(cat "$TMP/kyn-name.err")"
fi

# Outside a project there is nothing to build, and the message says how to
# create one rather than failing with a filesystem error.
kyn_status=0
(cd "$TMP" && "$KYN" build >/dev/null 2>"$TMP/kyn-noproj.err") || kyn_status=$?
if [ "$kyn_status" -eq 2 ] && grep -q "kyn new" "$TMP/kyn-noproj.err"; then
    ok "kyn explains how to start outside a project"
else
    bad "kyn explains how to start outside a project" "status=$kyn_status $(cat "$TMP/kyn-noproj.err")"
fi

# A broken source must fail `verify` with the compiler's own diagnostic, not a
# generic message: the whole point of the command is the type check.
printf 'fn main() i32 {\n    return nope;\n}\n' >"$kyn_project/src/main.kyn"
kyn_status=0
(cd "$kyn_project" && "$KYN" verify >"$TMP/kyn-bad.out" 2>&1) || kyn_status=$?
if [ "$kyn_status" -eq 1 ] && grep -q "E0427" "$TMP/kyn-bad.out"; then
    ok "kyn verify reports the compiler diagnostic"
else
    bad "kyn verify reports the compiler diagnostic" "status=$kyn_status $(cat "$TMP/kyn-bad.out")"
fi

# `kyn` must not have quietly become a second compiler: the low-level commands
# are still the same commands, with the same exit codes.
kyn_status=0
"$KYN" check "$ROOT/tests/integration/cases/hello.kyn" >"$TMP/kyn-check.out" 2>&1 || kyn_status=$?
if [ "$kyn_status" -eq 0 ] && grep -q "^ok:" "$TMP/kyn-check.out" && "$KYN" --version | grep -q "^kyn 0"; then
    ok "kyn passes check through to the compiler"
else
    bad "kyn passes check through to the compiler" "status=$kyn_status $(cat "$TMP/kyn-check.out")"
fi

echo "command line"

# A usage failure must name the argument that caused it. Before the shared
# `compiler/cli.zig`, `kync` printed a raw Zig error name (`kyn:
# MissingOutputPath`) and `kyn-build` printed the usage text without saying what
# was wrong. Both tool shapes are pinned here, exit status included, because the
# message is the only thing the user has to go on.
cli_case() {
    local label=$1 expected_status=$2 needle=$3
    shift 3
    local status=0
    "$@" >"$TMP/cli.out" 2>"$TMP/cli.err" || status=$?
    if [ "$status" -ne "$expected_status" ]; then
        bad "cli $label: expected exit $expected_status, got $status" "$(cat "$TMP/cli.err")"
        return
    fi
    if ! grep -qF "$needle" "$TMP/cli.out" "$TMP/cli.err"; then
        bad "cli $label: output does not mention '$needle'" "$(cat "$TMP/cli.out")$(cat "$TMP/cli.err")"
        return
    fi
    ok "cli $label"
}

cli_case "kync unknown option" 2 "unknown option '--nope'" \
    "$KYNC" --nope "$ROOT/tests/integration/cases/hello.kyn"
cli_case "kync option without a value" 2 "option '--profile' needs a value" \
    "$KYNC" build "$ROOT/tests/integration/cases/hello.kyn" --profile
cli_case "kync --lib without a value" 2 "option '--lib' needs a value" \
    "$KYNC" build "$ROOT/tests/integration/cases/hello.kyn" --lib
cli_case "kync --linker without a value" 2 "option '--linker' needs a value" \
    "$KYNC" build "$ROOT/tests/integration/cases/hello.kyn" --linker
cli_case "kync --lib outside build and run" 2 "apply to build and run only" \
    "$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" --lib extra.o
cli_case "kync --linker outside build and run" 2 "apply to build and run only" \
    "$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" --linker gcc
cli_case "kync unknown profile" 2 "unknown profile 'turbo'" \
    "$KYNC" check "$ROOT/tests/integration/cases/hello.kyn" --profile turbo
cli_case "kync second source file" 2 "unexpected argument" \
    "$KYNC" check "$ROOT/tests/integration/cases/hello.kyn" "$ROOT/tests/integration/cases/arrays.kyn"
cli_case "kync no source file" 2 "no source file given" "$KYNC" build
cli_case "kyn-build unknown option" 2 "unknown option '--nope'" "$KYNBUILD" --nope
cli_case "kyn-build option without a value" 2 "option '--file' needs a value" "$KYNBUILD" --file
cli_case "kyn-build stray positional" 2 "unexpected argument 'stray'" "$KYNBUILD" stray

# The tail after `--` belongs to the program being run, so it must reach it
# verbatim and must not be re-read as an option of `kync` itself.
# `argv.kyn` requires exactly three arguments of lengths 3, 0 and 5 and exits
# with `argc + strlen(argv[1]) + strlen(argv[3])` = 4 + 3 + 5 = 12. The three
# below are spelled like options, so a tail that were re-parsed by `kync` would
# fail as "unknown option" instead of reaching the program.
cli_tail=("-hx" "" "--irr")
if (cd "$TMP/work" && "$KYNC" run "$ROOT/tests/integration/cases/argv.kyn" -- "${cli_tail[@]}" >"$TMP/cli-tail.out" 2>"$TMP/cli-tail.err"); then
    bad "cli run passes '--' tail verbatim: expected exit 12, got 0" "$(cat "$TMP/cli-tail.err")"
else
    status=$?
    if [ "$status" -eq 12 ]; then
        ok "cli run passes '--' tail verbatim"
    else
        bad "cli run passes '--' tail verbatim: expected exit 12, got $status" "$(cat "$TMP/cli-tail.err")"
    fi
fi

echo "robustness corpus"

if "${PYTHON:-python3}" "$ROOT/tests/integration/robustness.py" --kync "$KYNC" >"$TMP/robustness.log" 2>&1; then
    ok "$(cat "$TMP/robustness.log")"
else
    bad "deterministic robustness corpus" "$(cat "$TMP/robustness.log")"
fi

echo "code generation"

ll_file="$TMP/hello.ll"
if "$KYNC" emit-llvm "$ROOT/tests/integration/cases/hello.kyn" -o "$ll_file" >/dev/null 2>"$TMP/emit-llvm.stderr" \
    && grep -q "define.*@main" "$ll_file"; then
    ok "emit-llvm"
else
    bad "emit-llvm" "$(cat "$TMP/emit-llvm.stderr")"
fi

# `*volatile T` must reach LLVM as volatile accesses, or the optimizer may remove them.
volatile_ll="$TMP/volatile_pointer.ll"
if "$KYNC" emit-llvm "$ROOT/tests/integration/cases/volatile_pointer.kyn" -o "$volatile_ll" >/dev/null 2>"$TMP/volatile-llvm.stderr" \
    && grep -q "load volatile i32" "$volatile_ll" && grep -q "store volatile i32" "$volatile_ll"; then
    ok "volatile pointer lowers to volatile load and store"
else
    bad "volatile pointer lowers to volatile load and store" "$(cat "$TMP/volatile-llvm.stderr")"
fi
# Member, element and bitfield access through a volatile pointer are volatile too.
volatile_members_ll="$TMP/volatile_members.ll"
if "$KYNC" emit-llvm "$ROOT/tests/integration/cases/volatile_members.kyn" -o "$volatile_members_ll" >/dev/null 2>"$TMP/volatile-members-llvm.stderr" \
    && grep -q "store volatile i32 3" "$volatile_members_ll" && grep -q "store volatile i32 9" "$volatile_members_ll" \
    && grep -q "load volatile i8" "$volatile_members_ll"; then
    ok "volatile member, element and bitfield access lower to volatile accesses"
else
    bad "volatile member, element and bitfield access lower to volatile accesses" "$(cat "$TMP/volatile-members-llvm.stderr")"
fi

# An aggregate store through a volatile pointer is one volatile store of the
# complete value; the target is never read back, so the module must contain no
# volatile load at all (the assignment's value comes from the stored value).
volatile_agg_ll="$TMP/volatile_aggregate_assign.ll"
if "$KYNC" emit-llvm "$ROOT/tests/integration/cases/volatile_aggregate_assign.kyn" -o "$volatile_agg_ll" >/dev/null 2>"$TMP/volatile-aggregate-llvm.stderr" \
    && grep -q "store volatile %struct" "$volatile_agg_ll" \
    && ! grep -q "load volatile" "$volatile_agg_ll"; then
    ok "volatile aggregate store lowers to a volatile store with no read-back"
else
    bad "volatile aggregate store lowers to a volatile store with no read-back" "$(cat "$TMP/volatile-aggregate-llvm.stderr")"
fi

# Atomic accesses: the memory order must reach LLVM, a volatile atomic must keep
# both properties, and on x86_64 a seq_cst store must be a full barrier (xchg).
# The instruction check needs objdump; a missing tool is a failure, not a skip.
atomic_ll="$TMP/atomic_access.ll"
if "$KYNC" emit-llvm "$ROOT/tests/integration/cases/atomic_access.kyn" -o "$atomic_ll" >/dev/null 2>"$TMP/atomic-llvm.stderr" \
    && grep -q "store atomic i32 5, ptr .* release, align 4" "$atomic_ll" \
    && grep -q "load atomic i32, ptr .* acquire, align 4" "$atomic_ll" \
    && grep -q "store atomic i32 .*, ptr .* seq_cst, align 4" "$atomic_ll" \
    && grep -q "load atomic i32, ptr .* monotonic, align 4" "$atomic_ll"; then
    ok "atomic orders lower to LLVM orderings"
else
    bad "atomic orders lower to LLVM orderings" "$(cat "$TMP/atomic-llvm.stderr" 2>/dev/null)"
fi

atomic_vol_ll="$TMP/atomic_volatile.ll"
if "$KYNC" emit-llvm "$ROOT/tests/integration/cases/atomic_volatile.kyn" -o "$atomic_vol_ll" >/dev/null 2>"$TMP/atomic-vol-llvm.stderr" \
    && grep -q "store atomic volatile i32 9, ptr .* release, align 4" "$atomic_vol_ll" \
    && grep -q "load atomic volatile i32, ptr .* acquire, align 4" "$atomic_vol_ll" \
    && grep -q "store atomic i64 100, ptr .* seq_cst, align 8" "$atomic_vol_ll"; then
    ok "volatile atomic access keeps both properties"
else
    bad "volatile atomic access keeps both properties" "$(cat "$TMP/atomic-vol-llvm.stderr" 2>/dev/null)"
fi

# Read-modify-write, compare-exchange and fences must reach LLVM as atomic
# instructions carrying the requested orderings, and a relaxed fence must
# emit no instruction — a stronger one would invent an ordering.
atomic_rmw_ll="$TMP/atomic_rmw.ll"
if "$KYNC" emit-llvm "$ROOT/tests/integration/cases/atomic_rmw.kyn" -o "$atomic_rmw_ll" >/dev/null 2>"$TMP/atomic-rmw-llvm.stderr" \
    && grep -q "atomicrmw xchg ptr .* seq_cst" "$atomic_rmw_ll" \
    && grep -q "atomicrmw add ptr .* monotonic" "$atomic_rmw_ll" \
    && grep -q "atomicrmw and ptr .* release" "$atomic_rmw_ll" \
    && grep -q "cmpxchg ptr .* acq_rel acquire" "$atomic_rmw_ll" \
    && grep -q "fence seq_cst" "$atomic_rmw_ll" \
    && [ "$(grep -c 'fence ' "$atomic_rmw_ll")" -eq 1 ]; then
    ok "atomic read-modify-write, compare-exchange and fences lower to LLVM atomics"
else
    bad "atomic read-modify-write, compare-exchange and fences lower to LLVM atomics" "$(cat "$TMP/atomic-rmw-llvm.stderr")"
fi

# `noreturn` reaches the IR on both the definition and the extern declaration:
# without the attribute LLVM would let a caller assume control comes back.
noreturn_ll="$TMP/noreturn.ll"
if "$KYNC" emit-llvm "$ROOT/tests/integration/cases/noreturn.kyn" -o "$noreturn_ll" >/dev/null 2>"$TMP/noreturn-llvm.stderr" \
    && grep -q "define .*spin() noreturn" "$noreturn_ll" \
    && grep -q "declare void @exit(i32 .*noreturn" "$noreturn_ll"; then
    ok "noreturn reaches the IR on definitions and declarations"
else
    bad "noreturn reaches the IR on definitions and declarations" "$(cat "$TMP/noreturn-llvm.stderr")"
fi

# `asm` keeps the memory clobber on the call, and the surrounding store
# and load stay on their own sides of it: `"memory"` is the compiler
# barrier of design §4, and the IR the frontend emits must place the
# statement between the write it may not be reordered past and the read
# that observes the template's write.
asm_mem_ll="$TMP/asm_memory.ll"
if "$KYNC" emit-llvm "$ROOT/tests/integration/cases/asm_memory.kyn" -o "$asm_mem_ll" >/dev/null 2>"$TMP/asm-memory-llvm.stderr" \
    && grep -q 'asm sideeffect "movl $$99, ($0)", "r,~{memory}"' "$asm_mem_ll"; then
    asm_store_line=$(grep -n 'store i32 1' "$asm_mem_ll" | head -1 | cut -d: -f1)
    asm_call_line=$(grep -n 'asm sideeffect' "$asm_mem_ll" | head -1 | cut -d: -f1)
    asm_load_line=$(grep -n 'load i32' "$asm_mem_ll" | head -1 | cut -d: -f1)
    if [ -n "$asm_store_line" ] && [ -n "$asm_call_line" ] && [ -n "$asm_load_line" ] \
        && [ "$asm_store_line" -lt "$asm_call_line" ] && [ "$asm_call_line" -lt "$asm_load_line" ]; then
        ok "asm memory clobber sits between the surrounding store and load"
    else
        bad "asm memory clobber sits between the surrounding store and load" \
            "store=$asm_store_line call=$asm_call_line load=$asm_load_line in $asm_mem_ll"
    fi
else
    bad "asm memory clobber sits between the surrounding store and load" "$(cat "$TMP/asm-memory-llvm.stderr")"
fi

# The assembled object contains the distinctive instruction: cpuid, in the
# style of the machine-code checks below (design §10 step 4).
if ! command -v objdump >/dev/null 2>&1; then
    bad "asm cpuid reaches the object" "objdump not found; it is required to check instruction selection"
elif [ "$(uname -m)" != "x86_64" ]; then
    bad "asm cpuid reaches the object" "this check runs on an x86_64 host, found $(uname -m)"
else
    asm_cpuid_obj="$TMP/asm_cpuid.o"
    if "$KYNC" emit-obj "$ROOT/tests/integration/cases/asm_cpuid.kyn" -o "$asm_cpuid_obj" --profile release >/dev/null 2>"$TMP/asm-cpuid-obj.stderr" \
        && objdump -d --no-show-raw-insn "$asm_cpuid_obj" | grep -q "cpuid"; then
        ok "asm cpuid reaches the object"
    else
        bad "asm cpuid reaches the object" "$(cat "$TMP/asm-cpuid-obj.stderr" 2>/dev/null)"
    fi
fi

atomic_src="$TMP/atomic_seq_cst.kyn"
atomic_obj="$TMP/atomic_seq_cst.o"
printf '%s\n' 'var shared: u32 = 0;' 'fn main() i32 {' '    let p: *u32 = &shared;' '    atomic_store(p, 5, seq_cst);' '    return 0;' '}' >"$atomic_src"
if ! command -v objdump >/dev/null 2>&1; then
    bad "seq_cst store is a barrier on x86_64" "objdump not found; it is required to check instruction selection"
elif [ "$(uname -m)" != "x86_64" ]; then
    bad "seq_cst store is a barrier on x86_64" "this check runs on an x86_64 host, found $(uname -m)"
elif "$KYNC" emit-obj "$atomic_src" -o "$atomic_obj" --profile release >/dev/null 2>"$TMP/atomic-obj.stderr" \
    && objdump -d --no-show-raw-insn "$atomic_obj" | grep -q "xchg"; then
    ok "seq_cst store is a barrier on x86_64"
else
    bad "seq_cst store is a barrier on x86_64" "$(cat "$TMP/atomic-obj.stderr" 2>/dev/null)"
fi

# A lock-free claim is made only where it is measured: on x86-64 the exchange
# compiles to `xchg` and the fetch operations to locked instructions, which is
# the machine code that makes them lock-free at this width.
atomic_rmw_obj="$TMP/atomic_rmw.o"
if ! command -v objdump >/dev/null 2>&1; then
    bad "atomic read-modify-write lowers to locked instructions on x86_64" "objdump not found; it is required to check instruction selection"
elif [ "$(uname -m)" != "x86_64" ]; then
    bad "atomic read-modify-write lowers to locked instructions on x86_64" "this check runs on an x86_64 host, found $(uname -m)"
elif "$KYNC" emit-obj "$ROOT/tests/integration/cases/atomic_rmw.kyn" -o "$atomic_rmw_obj" --profile release >/dev/null 2>"$TMP/atomic-rmw-obj.stderr" \
    && objdump -d --no-show-raw-insn "$atomic_rmw_obj" | grep -q "xchg" \
    && objdump -d --no-show-raw-insn "$atomic_rmw_obj" | grep -q "lock"; then
    ok "atomic read-modify-write lowers to locked instructions on x86_64"
else
    bad "atomic read-modify-write lowers to locked instructions on x86_64" "$(cat "$TMP/atomic-rmw-obj.stderr" 2>/dev/null)"
fi

obj_file="$TMP/hello.o"
if "$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" -o "$obj_file" >/dev/null 2>"$TMP/emit-obj.stderr" \
    && [ -s "$obj_file" ]; then
    ok "emit-obj"
else
    bad "emit-obj" "$(cat "$TMP/emit-obj.stderr")"
fi

echo "compilation targets"

# The module carries no triple or datalayout, so the external assembler decides
# the machine code from `-target`. These checks pin the observable consequences.
target_obj="$TMP/target-aarch64.o"
target_machine=""
if "$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" --target aarch64-linux-gnu \
    -o "$target_obj" >/dev/null 2>"$TMP/target-aarch64.stderr" && [ -s "$target_obj" ]; then
    # e_machine lives at offset 18 of an ELF64 header: 0x00b7 is AArch64.
    target_machine=$(od -An -tx1 -j18 -N2 "$target_obj" | tr -d ' \n')
fi
if [ "$target_machine" = "b700" ]; then
    ok "cross-compiles to aarch64"
else
    bad "cross-compiles to aarch64" "$(cat "$TMP/target-aarch64.stderr")"
fi

# A target that is not x86_64 Linux has no System V aggregate ABI here, so an
# aggregate across the C boundary must be diagnosed instead of lowered wrongly.
# The probe uses one shape the x86_64 classifier accepts, so the only variable
# is the target: rejected here, accepted there.
target_probe="$TMP/target-probe.kyn"
cat >"$target_probe" <<'EOF'
struct Pair { a: i32, b: i32 }
extern fn take(v: Pair) Pair;
fn main() i32 { return 0; }
EOF

target_reject="$TMP/target-reject.stderr"
status=0
"$KYNC" check "$target_probe" --target aarch64-linux-gnu >/dev/null 2>"$target_reject" || status=$?
if [ "$status" -ne 0 ] && grep -qF "error[E0473]" "$target_reject"; then
    ok "non-SystemV target rejects aggregate C boundaries"
else
    bad "non-SystemV target rejects aggregate C boundaries" "$(cat "$target_reject")"
fi

status=0
"$KYNC" check "$target_probe" --target x86_64-linux-gnu \
    >/dev/null 2>"$TMP/target-accept.stderr" || status=$?
if [ "$status" -eq 0 ]; then
    ok "System V target accepts the same boundary"
else
    bad "System V target accepts the same boundary" "$(cat "$TMP/target-accept.stderr")"
fi

# The `byval` alignment annotation is a target constant, not the layout's: clang
# writes at least 8 even for a packed aggregate whose alignment is 1, and caps it
# at 16. Measured across `packed aligned(1|2|4|16|32)`; asserted on the emitted IR
# because a too-small annotation does not change values on this target and so no
# value-checking fixture can catch it.
byval_probe="$TMP/byval-probe.kyn"
cat >"$byval_probe" <<'EOF'
packed struct Tight { c: u8, i: i32 }
align(32) struct Wide { c: u8 }
extern fn take_tight(v: Tight) void;
extern fn take_wide(v: Wide) void;
fn main() i32 { return 0; }
EOF
byval_ll="$TMP/byval-probe.ll"
if "$KYNC" emit-llvm "$byval_probe" -o "$byval_ll" >/dev/null 2>"$TMP/byval.stderr" \
    && grep -qF "byval(%struct.__kyn_s_m0_Tight) align 8" "$byval_ll" \
    && grep -qF "byval(%struct.__kyn_s_m0_Wide) align 16" "$byval_ll"; then
    ok "byval carries the target's alignment floor and cap"
else
    bad "byval carries the target's alignment floor and cap" "$(cat "$TMP/byval.stderr"; grep -o 'byval([^)]*) align [0-9]*' "$byval_ll" 2>/dev/null)"
fi

scalar_obj="$TMP/target-scalar-aarch64.o"
if "$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" --target x86_64-unknown-linux-gnu \
    -o "$scalar_obj" >/dev/null 2>"$TMP/target-vendor.stderr" && [ -s "$scalar_obj" ]; then
    ok "accepts the vendor-qualified spelling"
else
    bad "accepts the vendor-qualified spelling" "$(cat "$TMP/target-vendor.stderr")"
fi

status=0
"$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" --target bogus-linux-gnu \
    -o "$TMP/target-bogus.o" >"$TMP/target-bogus.stdout" 2>"$TMP/target-bogus.stderr" || status=$?
if [ "$status" -eq 2 ] && grep -qF "unknown target" "$TMP/target-bogus.stderr"; then
    ok "rejects an unknown target"
else
    bad "rejects an unknown target" "$(cat "$TMP/target-bogus.stderr")"
fi

# The target matrix: a triple the compiler's layout model cannot represent is
# refused at option resolution with exit 2 and the reason named, rather than
# emitting an object whose pointer width or byte order silently disagrees with
# the target.
status=0
"$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" --target arm-linux-gnueabi \
    -o "$TMP/target-arm32.o" >"$TMP/target-arm32.stdout" 2>"$TMP/target-arm32.stderr" || status=$?
if [ "$status" -eq 2 ] && grep -qF "unsupported target 'arm-linux-gnueabi'" "$TMP/target-arm32.stderr" \
    && grep -qF "32-bit" "$TMP/target-arm32.stderr"; then
    ok "rejects an ILP32 target with the pointer-width reason"
else
    bad "rejects an ILP32 target with the pointer-width reason" "$(cat "$TMP/target-arm32.stderr")"
fi

status=0
"$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" --target s390x-linux-gnu \
    -o "$TMP/target-s390x.o" >"$TMP/target-s390x.stdout" 2>"$TMP/target-s390x.stderr" || status=$?
if [ "$status" -eq 2 ] && grep -qF "unsupported target 's390x-linux-gnu'" "$TMP/target-s390x.stderr" \
    && grep -qF "big-endian" "$TMP/target-s390x.stderr"; then
    ok "rejects a big-endian target with the byte-order reason"
else
    bad "rejects a big-endian target with the byte-order reason" "$(cat "$TMP/target-s390x.stderr")"
fi

status=0
"$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" --target loongarch64-linux-gnu \
    -o "$TMP/target-unlisted.o" >"$TMP/target-unlisted.stdout" 2>"$TMP/target-unlisted.stderr" || status=$?
if [ "$status" -eq 2 ] && grep -qF "unsupported target 'loongarch64-linux-gnu'" "$TMP/target-unlisted.stderr" \
    && grep -qF "not in the target matrix" "$TMP/target-unlisted.stderr"; then
    ok "rejects a triple outside the target matrix"
else
    bad "rejects a triple outside the target matrix" "$(cat "$TMP/target-unlisted.stderr")"
fi

# A supported freestanding target emits ELF64 for its architecture: e_machine
# 0x00f3 (RISC-V) of a 64-bit little-endian ELF header.
freestanding_obj="$TMP/target-riscv64-freestanding.o"
freestanding_machine=""
if "$KYNC" emit-obj "$ROOT/tests/integration/cases/hello.kyn" --target riscv64-freestanding \
    -o "$freestanding_obj" >/dev/null 2>"$TMP/target-freestanding.stderr" && [ -s "$freestanding_obj" ]; then
    freestanding_machine=$(od -An -tx1 -j18 -N2 "$freestanding_obj" | tr -d ' \n')
fi
if [ "$freestanding_machine" = "f300" ]; then
    ok "cross-compiles to riscv64-freestanding"
else
    bad "cross-compiles to riscv64-freestanding" "$(cat "$TMP/target-freestanding.stderr")"
fi

echo "freestanding std/core"

# std/core must build for freestanding targets and export its entry points. The
# only undefined globals allowed are the four memory functions a freestanding
# environment must provide (C freestanding rules). LLVM may turn the byte loop in
# `fill` into a `memset` call, as seen on riscv64; nothing else (libc, runtime
# helpers, OS calls) may be referenced.
core_exports="$ROOT/tests/integration/freestanding/core_exports.kyn"
for fs_target in x86_64-freestanding aarch64-freestanding riscv64-freestanding; do
    fs_obj="$TMP/core-$fs_target.o"
    if ! "$KYNC" emit-obj "$core_exports" --target "$fs_target" -o "$fs_obj" >/dev/null 2>"$TMP/core-$fs_target.stderr" || [ ! -s "$fs_obj" ]; then
        bad "emits std/core for $fs_target" "$(cat "$TMP/core-$fs_target.stderr")"
        continue
    fi
    fs_symbols=$("$KYNELF" symbols "$fs_obj")
    unexpected=$(printf '%s\n' "$fs_symbols" | awk '$3 == "GLOBAL" && $4 == "UND" { print $1 }' | grep -vxE 'memset|memcpy|memmove|memcmp' || true)
    if [ -z "$unexpected" ]; then
        ok "std/core links no undefined symbol beyond the freestanding memory set ($fs_target)"
    else
        bad "std/core links no undefined symbol beyond the freestanding memory set ($fs_target)" "$unexpected"
    fi
    exported=0
    for fn_name in kyn_core_copy16 kyn_core_fill16 kyn_core_equal16 kyn_core_align_up kyn_core_find_byte16 kyn_core_format_u64; do
        if printf '%s\n' "$fs_symbols" | awk -v n="$fn_name" '$1 == n && $2 == "FUNC" && $3 == "GLOBAL"' | grep -q .; then
            exported=$((exported + 1))
        fi
    done
    if [ "$exported" -eq 6 ]; then
        ok "std/core exports its six entry points ($fs_target)"
    else
        bad "std/core exports its six entry points ($fs_target)" "exported: $exported of 6"
    fi
done

echo "freestanding executables"

# A freestanding executable has no libc, no CRT and no `main`: the program's own
# `_start` is the entry. `x86_64-unknown-none` is the LLVM spelling of the same
# target that `x86_64-freestanding` names, so both must build.
fs_dir="$ROOT/tests/integration/freestanding"
alias_obj="$TMP/start-alias.o"
if "$KYNC" emit-obj "$fs_dir/start_trap.kyn" --target x86_64-unknown-none -o "$alias_obj" >/dev/null 2>"$TMP/start-alias.stderr" \
    && [ "$(od -An -tx1 -j18 -N2 "$alias_obj" | tr -d ' \n')" = "3e00" ]; then
    ok "accepts the LLVM bare-metal spelling x86_64-unknown-none"
else
    bad "accepts the LLVM bare-metal spelling x86_64-unknown-none" "$(cat "$TMP/start-alias.stderr")"
fi

trap_exe="$TMP/start-trap"
if "$KYNC" build "$fs_dir/start_trap.kyn" --target x86_64-unknown-none -o "$trap_exe" >/dev/null 2>"$TMP/start-trap.stderr" \
    && [ -x "$trap_exe" ]; then
    undefined=$("$KYNELF" symbols "$trap_exe" | awk '$3 == "GLOBAL" && $4 == "UND" { print $1 }')
    if [ -z "$undefined" ]; then
        ok "a freestanding executable links with no undefined symbol"
    else
        bad "a freestanding executable links with no undefined symbol" "$undefined"
    fi
    if [ "$(uname -s)-$(uname -m)" = "Linux-x86_64" ]; then
        # Only a Linux x86_64 host can run the binary. The bounds check traps in
        # `_start`, so the process dies of SIGILL (128 + 4 = 132): that is the
        # proof the program's own start code executed.
        status=$(timeout 10 "$trap_exe" >/dev/null 2>&1; echo $?)
        if [ "$status" -eq 132 ]; then
            ok "_start runs with no CRT: the bounds trap inside it fires (exit 132)"
        else
            bad "_start runs with no CRT: the bounds trap inside it fires (exit 132)" "exit status $status"
        fi
        # Control: the same start code without the out-of-range index must not
        # stop. timeout returns 124 for a process still running.
        spin_exe="$TMP/start-spin"
        "$KYNC" build "$fs_dir/start_spin.kyn" --target x86_64-unknown-none -o "$spin_exe" >/dev/null 2>&1
        status=$(timeout 2 "$spin_exe" >/dev/null 2>&1; echo $?)
        if [ "$status" -eq 124 ]; then
            ok "the control spins forever, so the trap above is its only cause"
        else
            bad "the control spins forever, so the trap above is its only cause" "exit status $status"
        fi
    fi
else
    bad "a freestanding executable builds" "$(cat "$TMP/start-trap.stderr")"
fi

# A named entry and a linker script: the script places `.text` at 0x400000 and
# the ELF header's e_entry must follow the named symbol to that address.
named_exe="$TMP/boot-named"
if "$KYNC" build "$fs_dir/boot_named.kyn" --target x86_64-freestanding --entry boot_named \
    --link-script "$fs_dir/layout.ld" -o "$named_exe" >/dev/null 2>"$TMP/boot-named.stderr" \
    && [ "$(od -An -tx1 -j24 -N8 "$named_exe" | tr -d ' \n')" = "0000400000000000" ]; then
    ok "--entry and --link-script place the entry at the scripted address (0x400000)"
else
    bad "--entry and --link-script place the entry at the scripted address (0x400000)" "$(cat "$TMP/boot-named.stderr")"
fi

# Refusals: each one exits 2 with the reason named; a linker failure exits 3.
refused() {
    local label=$1 expected=$2
    shift 2
    local status=0 stderr_file="$TMP/refused.stderr"
    "$KYNC" "$@" >/dev/null 2>"$stderr_file" || status=$?
    if [ "$status" -eq 2 ] && grep -qF "$expected" "$stderr_file"; then
        ok "$label"
    else
        bad "$label" "exit $status: $(cat "$stderr_file")"
    fi
}
refused "rejects --entry for a hosted target" "freestanding target" \
    build "$fs_dir/boot_named.kyn" --entry boot_named -o "$TMP/refused-hosted"
refused "rejects an entry name that is not a symbol" "is not a symbol name" \
    build "$fs_dir/boot_named.kyn" --target x86_64-freestanding --entry "boot;rm" -o "$TMP/refused-name"
refused "rejects an entry the program does not define" "is not a function defined by" \
    build "$fs_dir/boot_named.kyn" --target x86_64-freestanding --entry nosuch -o "$TMP/refused-undefined"
refused "rejects a freestanding executable with no _start" "entry symbol '_start' is not a function defined by" \
    build "$fs_dir/missing_entry.kyn" --target x86_64-freestanding -o "$TMP/refused-missing"
refused "rejects --entry when only an object is emitted" "apply to build and run only" \
    emit-obj "$fs_dir/boot_named.kyn" --target x86_64-freestanding --entry boot_named -o "$TMP/refused-obj.o"

status=0
"$KYNC" build "$fs_dir/start_trap.kyn" --target x86_64-freestanding --link-script "$TMP/no-such-script.ld" \
    -o "$TMP/refused-script" >/dev/null 2>&1 || status=$?
if [ "$status" -eq 3 ]; then
    ok "a missing linker script is a link failure (exit 3)"
else
    bad "a missing linker script is a link failure (exit 3)" "exit $status"
fi

echo "link inputs and linker selection"

# `--lib` is repeatable and its values are link inputs, not source files. Build
# two real C objects and call both from Kyn: a parser that keeps only the last
# occurrence would leave one of these references undefined.
CC=${CC:-clang}
link_dir="$TMP/link-inputs"
mkdir -p "$link_dir"
link_status=0
"$CC" -c "$ROOT/tests/integration/link/extra.c" -o "$link_dir/extra.o" \
    >"$TMP/link-extra.out" 2>"$TMP/link-extra.err" || link_status=$?
if [ "$link_status" -eq 0 ]; then
    "$CC" -c "$ROOT/tests/integration/link/extra_more.c" -o "$link_dir/extra_more.o" \
        >"$TMP/link-extra-more.out" 2>"$TMP/link-extra-more.err" || link_status=$?
fi
if [ "$link_status" -eq 0 ]; then
    link_build_status=0
    "$KYNC" build "$ROOT/tests/integration/link/use_extra.kyn" \
        --lib "$link_dir/extra.o" --lib "$link_dir/extra_more.o" \
        -o "$link_dir/use_extra" >"$TMP/link-build.out" 2>"$TMP/link-build.err" || link_build_status=$?
    link_run_status=125
    if [ "$link_build_status" -eq 0 ] && [ -x "$link_dir/use_extra" ]; then
        link_run_status=0
        "$link_dir/use_extra" >/dev/null 2>&1 || link_run_status=$?
    fi
    if [ "$link_build_status" -eq 0 ] && [ "$link_run_status" -eq 0 ]; then
        ok "repeatable --lib links multiple C inputs"
    else
        bad "repeatable --lib links multiple C inputs" \
            "build=$link_build_status run=$link_run_status $(cat "$TMP/link-build.err")"
    fi
else
    bad "repeatable --lib links multiple C inputs" \
        "could not compile C inputs: $(cat "$TMP/link-extra.err" "$TMP/link-extra-more.err")"
fi

# Values are passed verbatim, so the usual linker search flags work too. The
# archive contains both helpers; `-L` and `-l` must survive the shared parser,
# including their leading dashes, and be scanned after the Kyn object.
if [ "$link_status" -eq 0 ]; then
    ar rcs "$link_dir/libextra.a" "$link_dir/extra.o" "$link_dir/extra_more.o"
    archive_status=0
    "$KYNC" build "$ROOT/tests/integration/link/use_extra.kyn" \
        --lib "-L$link_dir" --lib -lextra \
        -o "$link_dir/use_archive" >"$TMP/link-archive.out" 2>"$TMP/link-archive.err" || archive_status=$?
    archive_run_status=125
    if [ "$archive_status" -eq 0 ] && [ -x "$link_dir/use_archive" ]; then
        archive_run_status=0
        "$link_dir/use_archive" >/dev/null 2>&1 || archive_run_status=$?
    fi
    if [ "$archive_status" -eq 0 ] && [ "$archive_run_status" -eq 0 ]; then
        ok "--lib forwards -L and -l link inputs"
    else
        bad "--lib forwards -L and -l link inputs" \
            "build=$archive_status run=$archive_run_status $(cat "$TMP/link-archive.err")"
    fi
else
    bad "--lib forwards -L and -l link inputs" "C inputs were not compiled"
fi

# An explicit linker is a driver with its own target configuration. In
# particular GCC does not accept Clang's `-target`; the assembler still gets
# that flag, but the link step must not. This wrapper fails if it receives the
# flag, records its argv to prove it was selected, and delegates to the real
# C driver so the test also performs a real freestanding link.
cat >"$link_dir/linker" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >"$LINKER_LOG"
for arg do
    if [ "$arg" = "-target" ]; then
        echo "explicit linker received assembler-only -target" >&2
        exit 64
    fi
done
exec "$LINKER_REAL_CC" "$@"
EOF
chmod +x "$link_dir/linker"
linker_status=0
LINKER_REAL_CC="$CC" LINKER_LOG="$link_dir/linker.args" \
    "$KYNC" build "$ROOT/tests/integration/freestanding/start_trap.kyn" \
    --target x86_64-freestanding --linker "$link_dir/linker" \
    -o "$link_dir/start-trap" >"$TMP/linker-build.out" 2>"$TMP/linker-build.err" || linker_status=$?
if [ "$linker_status" -eq 0 ] && [ -x "$link_dir/start-trap" ] \
    && [ -s "$link_dir/linker.args" ] && ! grep -qx -- '-target' "$link_dir/linker.args"; then
    ok "--linker selects a driver without forwarding -target"
else
    bad "--linker selects a driver without forwarding -target" \
        "status=$linker_status args=$(cat "$link_dir/linker.args" 2>/dev/null) $(cat "$TMP/linker-build.err")"
fi

echo "interop (Kyn + C + Zig)"

fixture_dir="$ROOT/tests/integration/abi"

interop_dir="$TMP/hybrid"
mkdir -p "$interop_dir"
cp -R "$ROOT/examples/hybrid/src" "$ROOT/examples/hybrid/zig" "$interop_dir/"
cp "$ROOT/examples/hybrid/kyn.build" "$interop_dir/kyn.build"
for case_file in "$fixture_dir"/*.kyn; do
    name=$(basename "$case_file" .kyn)
    expected_exit=0
    if [ -f "${case_file%.kyn}.exit" ]; then
        expected_exit=$(tr -d '[:space:]' <"${case_file%.kyn}.exit")
    fi

    c_file="${case_file%.kyn}.c"

    kyn_obj="$TMP/$name-kyn.o"
    c_obj="$TMP/$name-c.o"
    executable="$TMP/$name-fixture"
    fixture_status=0

    "$KYNC" emit-obj "$case_file" -o "$kyn_obj" >/dev/null 2>"$TMP/$name-kyn.stderr" || fixture_status=$?
    if [ "$fixture_status" -eq 0 ]; then
        "$CC" -c "$c_file" -o "$c_obj" 2>"$TMP/$name-c.stderr" || fixture_status=$?
    fi
    if [ "$fixture_status" -eq 0 ]; then
        "$CC" "$kyn_obj" "$c_obj" -o "$executable" 2>"$TMP/$name-link.stderr" || fixture_status=$?
    fi

    if [ "$fixture_status" -eq 0 ]; then
        run_status=0
        "$executable" >/dev/null 2>&1 || run_status=$?
        if [ "$run_status" -eq "$expected_exit" ]; then
            ok "$name (exit $expected_exit)"
        else
            bad "$name: expected exit $expected_exit, got $run_status" "$(cat "$TMP/$name-kyn.stderr" "$TMP/$name-c.stderr" "$TMP/$name-link.stderr")"
        fi
    else
        bad "$name: compile or link failed" "$(cat "$TMP/$name-kyn.stderr" "$TMP/$name-c.stderr" "$TMP/$name-link.stderr")"
    fi
done

# The C<->Kyn round trips of a fallible signature (the outcome transport,
# docs/design-errors.md §9) run under both checked profiles, because the
# boundary transport has to be the same code path with and without the runtime
# checks enabled. The enum fixtures join them: their C side declares the same
# fixed backing width as the Kyn side (uint8_t / uint64_t), so an unoptimised
# build can no longer mask a width disagreement the way an untyped C enum did.
# The rest of the interop fixtures are built unprofiled, which is the tool's
# default.
for profile in debug safe; do
    for name in errors_cabi_fallible errors_cabi_fallible_shapes cabi_enum_e8_f64 cabi_enum_e64_f64 cabi_enum_e8_f32f32; do
        case_file="$fixture_dir/$name.kyn"
        c_file="$fixture_dir/$name.c"
        expected_exit=$(tr -d '[:space:]' <"$fixture_dir/$name.exit")
        kyn_obj="$TMP/$name-$profile-kyn.o"
        c_obj="$TMP/$name-c.o"
        executable="$TMP/$name-$profile-fixture"
        fixture_status=0
        "$KYNC" emit-obj "$case_file" --profile "$profile" -o "$kyn_obj" >/dev/null 2>"$TMP/$name-$profile-kyn.stderr" || fixture_status=$?
        if [ "$fixture_status" -eq 0 ]; then
            "$CC" -c "$c_file" -o "$c_obj" 2>"$TMP/$name-c.stderr" || fixture_status=$?
        fi
        if [ "$fixture_status" -eq 0 ]; then
            "$CC" "$kyn_obj" "$c_obj" -o "$executable" 2>"$TMP/$name-$profile-link.stderr" || fixture_status=$?
        fi
        if [ "$fixture_status" -eq 0 ]; then
            run_status=0
            "$executable" >/dev/null 2>&1 || run_status=$?
            if [ "$run_status" -eq "$expected_exit" ]; then
                ok "$name ($profile, exit $expected_exit)"
            else
                bad "$name ($profile): expected exit $expected_exit, got $run_status" "$(cat "$TMP/$name-$profile-kyn.stderr" "$TMP/$name-c.stderr" "$TMP/$name-$profile-link.stderr")"
            fi
        else
            bad "$name ($profile): compile or link failed" "$(cat "$TMP/$name-$profile-kyn.stderr" "$TMP/$name-c.stderr" "$TMP/$name-$profile-link.stderr")"
        fi
    done
done

build_log="$TMP/interop-build.log"
status=0
"$KYNBUILD" --file "$interop_dir/kyn.build" --kync "$KYNC" --force >"$build_log" 2>&1 || status=$?
if [ "$status" -eq 0 ]; then
    interop_status=0
    "$interop_dir/build/hybrid/hybrid" >/dev/null 2>&1 || interop_status=$?
    if [ "$interop_status" -eq 25 ]; then
        ok "kyn+c+zig executable"
    else
        bad "kyn+c+zig executable: expected exit 25, got $interop_status" "$(cat "$build_log")"
    fi

    status=0
    second_log=$("$KYNBUILD" --file "$interop_dir/kyn.build" --kync "$KYNC" 2>&1) || status=$?
    if [ "$status" -eq 0 ] && printf '%s' "$second_log" | grep -q "up to date"; then
        ok "incremental rebuild"
    else
        bad "incremental rebuild" "$second_log"
    fi

    import_project="$TMP/import-build"
    mkdir -p "$import_project/src/modules"
    cat >"$import_project/kyn.build" <<'EOF'
project "import-cache"
target "import-cache" {
    kind: "exe"
    sources: ["src/main.kyn"]
}
EOF
    cat >"$import_project/src/main.kyn" <<'EOF'
import "modules/api.kyn";
fn main() i32 { return imported_value(); }
EOF
    cat >"$import_project/src/modules/api.kyn" <<'EOF'
import "value.kyn";
fn imported_value() i32 { return imported_constant; }
EOF
    echo 'const imported_constant: i32 = 11;' >"$import_project/src/modules/value.kyn"
    status=0
    "$KYNBUILD" --file "$import_project/kyn.build" --kync "$KYNC" >"$TMP/import-build-first.log" 2>&1 || status=$?
    import_status=0
    "$import_project/build/import-cache/import-cache" >/dev/null 2>&1 || import_status=$?
    echo 'const imported_constant: i32 = 12;' >"$import_project/src/modules/value.kyn"
    status_after_edit=0
    "$KYNBUILD" --file "$import_project/kyn.build" --kync "$KYNC" >"$TMP/import-build-second.log" 2>&1 || status_after_edit=$?
    import_status_after_edit=0
    "$import_project/build/import-cache/import-cache" >/dev/null 2>&1 || import_status_after_edit=$?
    if [ "$status" -eq 0 ] && [ "$import_status" -eq 11 ] \
        && [ "$status_after_edit" -eq 0 ] && [ "$import_status_after_edit" -eq 12 ] \
        && grep -q "building" "$TMP/import-build-second.log"; then
        ok "transitive Kyn import invalidates build cache"
    else
        bad "transitive Kyn import invalidates build cache" "$(cat "$TMP/import-build-first.log" "$TMP/import-build-second.log")"
    fi

    # A C header is an input like any other: editing one has to rebuild, or the
    # build reports success while running the previous object.
    header_project="$TMP/header-build"
    mkdir -p "$header_project/src" "$header_project/inc"
    cat >"$header_project/kyn.build" <<'EOF'
project "header-cache"
target "header-cache" {
    kind: "exe"
    sources: ["src/main.kyn"]
    c_sources: ["src/value.c"]
    include_dirs: ["inc"]
}
EOF
    cat >"$header_project/src/main.kyn" <<'EOF'
extern fn c_value() i32;
fn main() i32 { return c_value(); }
EOF
    printf '#include "inner.h"\n#define OUTER INNER\n' >"$header_project/inc/outer.h"
    printf '#define INNER 21\n' >"$header_project/inc/inner.h"
    # Two levels of quoting: the source includes outer.h, which includes inner.h.
    printf '#include "outer.h"\nint c_value(void) { return OUTER; }\n' >"$header_project/src/value.c"
    status=0
    "$KYNBUILD" --file "$header_project/kyn.build" --kync "$KYNC" >"$TMP/header-build-first.log" 2>&1 || status=$?
    header_status=0
    "$header_project/build/header-cache/header-cache" >/dev/null 2>&1 || header_status=$?
    # Editing the transitively included header must invalidate the target.
    printf '#define INNER 22\n' >"$header_project/inc/inner.h"
    status_after_header=0
    "$KYNBUILD" --file "$header_project/kyn.build" --kync "$KYNC" >"$TMP/header-build-second.log" 2>&1 || status_after_header=$?
    header_status_after=0
    "$header_project/build/header-cache/header-cache" >/dev/null 2>&1 || header_status_after=$?
    # And a build with nothing changed must still be skipped.
    status_idle=0
    "$KYNBUILD" --file "$header_project/kyn.build" --kync "$KYNC" >"$TMP/header-build-third.log" 2>&1 || status_idle=$?
    if [ "$status" -eq 0 ] && [ "$header_status" -eq 21 ] \
        && [ "$status_after_header" -eq 0 ] && [ "$header_status_after" -eq 22 ] \
        && grep -q "building" "$TMP/header-build-second.log" \
        && [ "$status_idle" -eq 0 ] && grep -q "up to date" "$TMP/header-build-third.log"; then
        ok "transitive C header invalidates build cache"
    else
        bad "transitive C header invalidates build cache" "$(cat "$TMP/header-build-first.log" "$TMP/header-build-second.log" "$TMP/header-build-third.log")"
    fi
else
    bad "kyn+c+zig build" "$(cat "$build_log")"
fi

echo
printf 'passed: %d, failed: %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
