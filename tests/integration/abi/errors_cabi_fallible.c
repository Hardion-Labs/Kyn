#include <stdint.h>

/* The outcome transport, written out the way clang lays it down for T = i32:
   `{ u8 tag; union { int32_t ok; FileError err; } }` is 8 bytes and travels in
   one `i64` register, so a hand-written C caller and Kyn's emitter agree. */
enum FileError : uint8_t { Missing = 0, Denied = 1 };
struct OutcomeI32 {
  uint8_t tag;
  union {
    int32_t ok;
    enum FileError err;
  } payload;
};

struct OutcomeI32 kyn_checked(int32_t flag);
struct OutcomeI32 kyn_through_c(int32_t flag);
int32_t kyn_catch_c(int32_t flag);

/* C returns a Kyn-compatible outcome. On success it reports flag * 3, so a
   value that crossed intact is distinguishable from a default. */
struct OutcomeI32 c_checked(int32_t flag) {
  struct OutcomeI32 r;
  if (flag == 0) {
    r.tag = 1;
    r.payload.err = Missing;
    return r;
  }
  if (flag < 0) {
    r.tag = 1;
    r.payload.err = Denied;
    return r;
  }
  r.tag = 0;
  r.payload.ok = flag * 3;
  return r;
}

/* Calls Kyn's fallible functions from C and checks every outcome field. */
int32_t c_verify_kyn(void) {
  struct OutcomeI32 a = kyn_checked(0);
  if (a.tag != 1 || a.payload.err != Missing) return 1;
  struct OutcomeI32 b = kyn_checked(-4);
  if (b.tag != 1 || b.payload.err != Denied) return 2;
  struct OutcomeI32 c = kyn_checked(7);
  if (c.tag != 0 || c.payload.ok != 14) return 3;
  struct OutcomeI32 d = kyn_through_c(2);
  if (d.tag != 0 || d.payload.ok != 7) return 4;
  struct OutcomeI32 e = kyn_through_c(0);
  if (e.tag != 1 || e.payload.err != Missing) return 5;
  if (kyn_catch_c(9) != 27) return 6;
  return 0;
}
