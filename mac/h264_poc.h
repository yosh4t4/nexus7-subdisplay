// Rewrites H.264 from pic_order_cnt_type 0 to 2 ("output order == decode order").
// VideoToolbox always writes type 0, for which some decoders (the Nexus 7's for one) hold back 3 frames.
// Only valid for streams without reordering, one slice header layout (frame_mbs_only) and CABAC.
#pragma once
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef struct { const uint8_t *p; size_t n, i; int bad; } BitR;   // i, n in bits
typedef struct { uint8_t *p; size_t i; } BitW;
typedef struct { int fn, poc, ok; int cabac, bottom, wp, deblock, redundant, qpbits; } H264Ctx;
static uint32_t br(BitR *r, int n) { uint32_t v = 0; while (n--) { if (r->i >= r->n) { r->bad = 1; return 0; } v = v << 1 | (r->p[r->i >> 3] >> (7 - (r->i & 7)) & 1); r->i++; } return v; }
static uint32_t bue(BitR *r) { int z = 0; while (!br(r, 1)) if (r->bad || ++z > 31) { r->bad = 1; return 0; } return (1u << z) - 1 + (z ? br(r, z) : 0); }
static void bw(BitW *w, uint32_t v, int n) { while (n--) { uint8_t m = 0x80 >> (w->i & 7); if (v >> n & 1) w->p[w->i >> 3] |= m; else w->p[w->i >> 3] &= ~m; w->i++; } }
static void bcopy_bits(BitW *w, const uint8_t *p, size_t from, size_t to) { BitR r = {p, to, from, 0}; while (r.i < to) bw(w, br(&r, 1), 1); }
static size_t unescape(const uint8_t *s, size_t n, uint8_t *d) { size_t o = 0; int z = 0; for (size_t i = 0; i < n; i++) { if (z >= 2 && s[i] == 3) { z = 0; continue; } d[o++] = s[i]; z = s[i] ? 0 : z + 1; } return o; }
static size_t escape(const uint8_t *s, size_t n, uint8_t *d) { size_t o = 0; int z = 0; for (size_t i = 0; i < n; i++) { if (z >= 2 && s[i] <= 3) { d[o++] = 3; z = 0; } d[o++] = s[i]; z = s[i] ? 0 : z + 1; } return o; }

static int pps_parse(H264Ctx *c, const uint8_t *nal, size_t n) {
  uint8_t *b = malloc(n); size_t m = unescape(nal, n, b); BitR r = {b, m * 8, 8, 0};
  bue(&r); bue(&r); c->cabac = br(&r, 1); c->bottom = br(&r, 1); uint32_t groups = bue(&r); bue(&r); bue(&r);
  c->wp = br(&r, 1); br(&r, 2); bue(&r); bue(&r); bue(&r); c->deblock = br(&r, 1); br(&r, 1); c->redundant = br(&r, 1);
  free(b); return !r.bad && !groups && c->cabac;
}
// out must hold 2 * n + 16 bytes. Returns the new length, or 0 if the SPS is not of the expected shape.
static size_t sps_rewrite(H264Ctx *c, const uint8_t *nal, size_t n, uint8_t *out) {
  uint8_t *b = malloc(n), *q = calloc(1, n + 16); size_t m = unescape(nal, n, b), res = 0; BitR r = {b, m * 8, 8, 0}; BitW w = {q, 0};
  uint32_t prof = br(&r, 8); br(&r, 16); bue(&r);
  if (prof == 100) { if (bue(&r) != 1) goto end; bue(&r); bue(&r); br(&r, 1); if (br(&r, 1)) goto end; } else if (prof != 77) goto end;
  c->fn = bue(&r) + 4; size_t cut = r.i; if (bue(&r) != 0) goto end; c->poc = bue(&r) + 4; size_t rest = r.i;
  bue(&r); br(&r, 1); bue(&r); bue(&r); if (!br(&r, 1) || r.bad) goto end;
  size_t stop = m * 8; while (stop && !(b[(stop - 1) >> 3] >> (7 - ((stop - 1) & 7)) & 1)) stop--;
  bcopy_bits(&w, b, 0, cut); bw(&w, 3, 3); bcopy_bits(&w, b, rest, stop); while (w.i & 7) bw(&w, 0, 1);
  res = escape(q, w.i / 8, out);
end: free(b); free(q); return res;
}
static size_t slice_rewrite(const H264Ctx *c, const uint8_t *nal, size_t n, uint8_t *out) {
  uint8_t *b = malloc(n), *q = malloc(n + 16); size_t m = unescape(nal, n, b), res = 0; BitR r = {b, m * 8, 8, 0}; BitW w = {q, 0};
  int type = b[0] & 31, ref = b[0] >> 5 & 3; if (!ref || c->bottom || c->redundant || c->wp) goto end;
  bue(&r); uint32_t st = bue(&r) % 5; if (st != 0 && st != 2) goto end; bue(&r); br(&r, c->fn); if (type == 5) bue(&r);
  size_t cut = r.i; br(&r, c->poc); size_t rest = r.i;
  if (st == 0) { if (br(&r, 1)) bue(&r); if (br(&r, 1)) for (;;) { uint32_t k = bue(&r); if (k == 3 || r.bad) break; bue(&r); } }
  if (type == 5) br(&r, 2); else if (br(&r, 1)) for (;;) { uint32_t k = bue(&r); if (!k || r.bad) break; if (k != 5) bue(&r); if (k == 3) bue(&r); }
  if (st == 0) bue(&r);
  bue(&r); if (c->deblock && bue(&r) != 1) { bue(&r); bue(&r); }
  if (r.bad) goto end;
  bcopy_bits(&w, b, 0, cut); bcopy_bits(&w, b, rest, r.i); while (w.i & 7) bw(&w, 1, 1);
  while (r.i & 7) if (!br(&r, 1)) goto end;                       // cabac_alignment_one_bit: proves the header was parsed correctly
  size_t hb = w.i / 8, db = r.i / 8; memcpy(q + hb, b + db, m - db); res = escape(q, hb + m - db, out);
end: free(b); free(q); return res;
}
