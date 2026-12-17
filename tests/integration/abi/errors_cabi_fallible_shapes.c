#include <stdint.h>

enum Err : uint8_t { Failed = 0 };

/* `void` success: `{ u8; union { Err } }` is 2 bytes and travels as `i16`. */
struct OutcomeVoid {
  uint8_t tag;
  union {
    enum Err err;
  } payload;
};

/* `i64` success: 16 bytes in `{ i8, i64 }`. */
struct OutcomeI64 {
  uint8_t tag;
  union {
    int64_t ok;
    enum Err err;
  } payload;
};

/* A 16-byte struct success makes the outcome 24 bytes: by hidden `sret`. */
struct Pair { int64_t a; int64_t b; };
struct OutcomePair {
  uint8_t tag;
  union {
    struct Pair ok;
    enum Err err;
  } payload;
};

struct OutcomeVoid kyn_void(int32_t flag);
struct OutcomeI64 kyn_i64(int32_t flag);
struct OutcomePair kyn_pair(int32_t flag);
struct OutcomeVoid kyn_through_void(int32_t flag);
struct OutcomeI64 kyn_through_i64(int32_t flag);
struct OutcomePair kyn_through_pair(int32_t flag);

struct OutcomeVoid c_void(int32_t flag) {
  struct OutcomeVoid r;
  if (flag == 0) {
    r.tag = 1;
    r.payload.err = Failed;
    return r;
  }
  r.tag = 0;
  return r;
}

struct OutcomeI64 c_i64(int32_t flag) {
  struct OutcomeI64 r;
  if (flag == 0) {
    r.tag = 1;
    r.payload.err = Failed;
    return r;
  }
  r.tag = 0;
  r.payload.ok = 42;
  return r;
}

struct OutcomePair c_pair(int32_t flag) {
  struct OutcomePair r;
  if (flag == 0) {
    r.tag = 1;
    r.payload.err = Failed;
    return r;
  }
  r.tag = 0;
  r.payload.ok.a = 1;
  r.payload.ok.b = 2;
  return r;
}

int32_t c_verify_shapes(void) {
  struct OutcomeVoid v0 = kyn_void(0);
  if (v0.tag != 1 || v0.payload.err != Failed) return 1;
  struct OutcomeVoid v1 = kyn_void(1);
  if (v1.tag != 0) return 2;

  struct OutcomeI64 l0 = kyn_i64(0);
  if (l0.tag != 1 || l0.payload.err != Failed) return 3;
  struct OutcomeI64 l1 = kyn_i64(1);
  if (l1.tag != 0 || l1.payload.ok != 4294967296LL) return 4;

  struct OutcomePair p0 = kyn_pair(0);
  if (p0.tag != 1 || p0.payload.err != Failed) return 5;
  struct OutcomePair p1 = kyn_pair(1);
  if (p1.tag != 0 || p1.payload.ok.a != 7 || p1.payload.ok.b != 9) return 6;

  struct OutcomeVoid tv = kyn_through_void(0);
  if (tv.tag != 1 || tv.payload.err != Failed) return 7;
  struct OutcomeI64 tl = kyn_through_i64(1);
  if (tl.tag != 0 || tl.payload.ok != 42) return 8;
  struct OutcomePair tp = kyn_through_pair(1);
  if (tp.tag != 0 || tp.payload.ok.a != 1 || tp.payload.ok.b != 2) return 9;
  return 0;
}
