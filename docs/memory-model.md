# Kyn memory model (v0.1)

Kyn has manual memory management. The language does not insert allocation,
garbage collection, reference counting, ownership transfer or hidden copies.
Memory is obtained and released explicitly, and the programmer is responsible
for lifetime and aliasing discipline.

## 1. Storage classes

### 1.1 Locals

Every local variable and parameter is stored in a stack slot. The LLVM backend
emits an `alloca` for each local and lowers reads/writes to explicit `load` and
`store` instructions. There is no register-allocation requirement at the
source level; LLVM's optimizer may promote stack slots to registers when it can
prove that doing so preserves semantics.

A local declared without an initializer is **uninitialized**. Its stack slot
contains whatever the program left there. The static analyzer reports reads
that it can prove may happen before assignment (`E0501`), but this analysis is
conservative and not a complete definite-assignment checker. Programs must not
read uninitialized storage.

```kyn
fn main() i32 {
    var value: i32;   // uninitialized
    value = 10;       // definite assignment
    return value;
}
```

### 1.2 Globals

Globals have static storage duration and are emitted as LLVM globals with a
constant initializer. Scalar and aggregate globals are emitted directly as
constant LLVM globals. They are initialized before `main` by the platform's
loader; Kyn does not emit constructors. A global without an initializer is a
compile error (`E0413`).

`const` and `let` globals are immutable. `var` globals are mutable and may be
read and written from any code in the compilation unit.

### 1.3 String literals

A string literal is emitted as a private, null-terminated constant byte array
and has type `*const u8`. The storage is static, immutable and shared by
references to the same literal within a module. It is suitable for C APIs that
expect `const char *`:

```kyn
extern fn puts(s: *const u8) i32;

fn main() i32 {
    puts("static string data");
    return 0;
}
```

### 1.4 Heap memory

There is no Kyn allocation runtime in v0.1. Heap memory is obtained through
external functions, normally the C allocator. Declare the exact signatures you
need:

```kyn
extern fn malloc(size: usize) *u8;
extern fn free(ptr: *u8);

fn main() i32 {
    let buffer: *u8 = malloc(64);
    if (buffer == null) {
        return 1;
    }
    buffer[0] = 0;
    free(buffer);
    return 0;
}
```

The compiler does not track ownership, does not insert `free`, and does not
diagnose leaks, double frees or use-after-free. Those are programmer
responsibilities. A future optional runtime may provide allocator abstractions,
but it must not make allocation implicit.

## 2. Pointers

- `*T` points to a mutable `T`; `*const T` points to an immutable `T`.
- Pointers are raw addresses. They have no hidden metadata, no bounds, no
  lifetime tag and no nullability state at runtime.
- `null` is a separate type assignable to pointers; dereferencing `null` traps
  in v0.1. Dereferencing a dangling or invalid non-null pointer remains
  undefined behavior.
- Pointer arithmetic (`p + n`, `p - n`) is scaled by `sizeof(T)`. It is only
  valid within the same allocated object or one past its end.
- `p - q` requires pointers to the same element type and computes element
  distance as `isize`.
- Pointers can be cast to and from integer types with `as`. Such casts do not
  establish provenance or alignment.

Aliasing is not restricted by the type system. The compiler passes
`-fno-strict-aliasing` to Clang so that the generated code does not assume
that pointers of different types never alias. This is a conservative
correctness choice for v0.1, not a promise about future optimization levels.

## 3. Aggregate layout

### 3.1 Structs

Fields are laid out in declaration order using the target ABI's natural
alignment. LLVM may insert padding between fields and at the end of the
struct. v0.1 has no `packed`, `align`, `repr` or explicit-offset syntax, so the
layout is whatever the target data layout specifies for the emitted LLVM
struct type.

Struct values are constructed directly in their destination:

- a local initializer writes each field through a GEP;
- a struct initializer assigned to an existing struct writes each field;
- an aggregate initializer stored into a destination is written field by field;
- an existing aggregate value passed as an argument or returned from an
  internal Kyn function is passed by value according to the internal ABI.

### 3.2 Arrays

Arrays are contiguous sequences of `N` elements with no header and no length
stored at runtime. The length is a compile-time property of the type. Array
literals are written element by element into their destination.

Indexing an array computes `base + index * sizeof(element)` and is
bounds-checked at runtime; out-of-bounds access traps. Indexing a pointer has
no bounds information and is not checked. Constant out-of-bounds indexes are
diagnosed (`E0502`).

### 3.3 Slices

A slice is represented at runtime as `{ ptr T, usize }`:

- a raw pointer to the first element;
- the number of `T` elements the pointer refers to.

A subslice constructed with `base[..]`, `base[start..]`, `base[..end]` or
`base[start..end]` shares storage with its source and remains valid only as
long as that storage is alive. `[]const T` slices do not permit assignment to
their elements. Slices have no ownership and do not copy their backing array.
They may refer to stack, global or externally allocated storage as long as
that storage is alive during the slice's use. Slice copies copy the
pointer/length pair, not the backing elements.

Indexing a slice bounds-checks against its runtime length and traps on an
out-of-range access. `slice.len` reads the length field (`usize`) and
`slice.ptr` reads the data pointer (`*T` or `*const T`). Slices are not
nullable at the type level. On `x86_64` Linux, slices cross `extern`/`export`
boundaries in two 64-bit integer registers matching a C
`struct { T *ptr; size_t len; }`.

### 3.4 Enums and characters

Enums use their declared integer backing type as their representation.
`char` is represented as an unsigned 32-bit integer. `bool` is represented as
`i1` in LLVM IR.

## 4. Initialization and cleanup

- Locals with initializers are fully initialized before the declaration
  completes.
- Locals without initializers are not zeroed.
- Struct and array initializers must specify all fields/elements; there are no
  implicit zero values.
- `defer { ... }` runs its body when the owning lexical block exits, in reverse
  registration order. It applies to normal fallthrough, `return`, `break` and
  `continue`; it is explicit cleanup, not a destructor or ownership system.
- `errdefer { ... }` shares that registration order with `defer` but runs only
  when an error leaves the owning block (`raise`, or a `try` that propagates out
  of the function). Falling through, a success `return`, `break`, `continue` and
  an error consumed by a local `catch` all disarm it without running it.
- A fallible function's declared error (`fn f() T throws E`, `raise`, `try`,
  `catch`) is ordinary typed data: the compiler synthesizes an `Ok(T)`/`Err(E)`
  aggregate transported by the normal return path. There is no unwinder, no
  hidden global error slot, and no allocation. See
  [`design-errors.md`](design-errors.md) for the semantics.
- Runtime traps — overflow, division by zero, bounds and null dereference — stay
  traps. They are not errors and cannot be caught.

## 5. Concurrency and atomics

v0.1 has no threads. The atomic operations with a memory order exist through
`atomic_load`, `atomic_store`, `atomic_exchange`,
`atomic_compare_exchange`, the `atomic_fetch_*` operations and
`atomic_fence` (§5.12 of the language reference); every operation carries the
ordering it was given, and the compare-exchange failure rules are checked at
compile time. Volatile access exists through
`*volatile T` pointers (§5.11), which is not a synchronization primitive. An
`asm` statement (`language-reference.md` §4.6) is opaque to this model the way
a volatile access is opaque, plus whatever its clobbers declare: the
`"memory"` clobber is a **compiler** barrier — no load or store may move
across the statement — and not a hardware fence; ordering the machine's
accesses is the template's job. Programs that call into platform threading APIs do so through
`extern` declarations and are responsible for synchronization. The compiler
does not reorder source-level loads and stores beyond what LLVM's optimizer is
allowed to do for the generated IR.

## 6. Undefined behavior

The following are not checked at runtime in v0.1 and must be avoided:

- reading uninitialized storage;
- dereferencing a dangling pointer, an invalid pointer, or a pointer whose
  allocation has ended; null pointers are checked and trap;
- out-of-bounds pointer arithmetic;
- pointer arithmetic whose provenance or allocation ownership is invalid;
- freeing memory twice or using it after `free`;
- data races in code that uses external threading;
- violating the alignment requirements of a pointer cast.

Compile-time-provable instances of several of these are diagnosed by the
static analyzer. The [safety model](safety-model.md) describes exactly what is
checked and what is planned.

## 7. Cost model

| Construct | Runtime cost in generated code |
| --------- | ------------------------------ |
| local read/write | `load`/`store` on a stack slot (optimizable) |
| field access | GEP plus load/store |
| array/pointer index | address arithmetic plus load/store |
| pointer arithmetic | integer add/sub scaled by element size |
| function call | native call; no hidden allocation |
| string literal | static read-only data, no runtime construction |
| struct/array literal | field/element stores into destination |
| aggregate copy | load/store of the aggregate representation |
| aggregate by-value call | native call; no hidden heap copy |
| `free`/`malloc` | cost of the external allocator, fully explicit |

There is no hidden heap allocation, no hidden copy of aggregates, no exception
unwinding table generated by Kyn, and no runtime type information.
