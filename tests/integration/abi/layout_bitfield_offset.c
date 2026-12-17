#include <stddef.h>
#include <stdint.h>
/* Kyn: struct M { a: u3, b: u5, struct { y: i8 } } */
struct M { uint8_t a:3, b:5; struct { int8_t y; }; };
/* Kyn: packed struct PO { a: u3, b: u5, struct { y: i8 } } */
struct __attribute__((packed)) PO { uint8_t a:3, b:5; struct { int8_t y; }; };
/* Kyn: struct E { a: u3, b: u5, struct { c: u8, struct { w: i8 } } } */
struct E { uint8_t a:3, b:5; struct { uint8_t c; struct { int8_t w; }; }; };
/* One digit per shape so a single wrong offset cannot cancel another. */
int64_t c_checksum(void) {
  return (int64_t)offsetof(struct M, y) * 100
       + (int64_t)offsetof(struct PO, y) * 10
       + (int64_t)offsetof(struct E, w);
}
