// Unit test for the lock-free ring (runs on any platform): cc -std=c11 -I App/Sources/CAudioIO/include Tests/ring_test.c App/Sources/CAudioIO/CAudioIO.c -lm -lpthread (on macOS add: -framework AudioToolbox)
#include "CAudioIO.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#define N 2000000
static vi_ring *R;
static void *producer(void *a) { float buf[97]; size_t v = 0; while (v < N) { size_t k = 0; for (; k < 97 && v + k < N; k++) buf[k] = (float)((v + k) % 100000); size_t w = 0; while (w < k) w += vi_ring_write(R, buf + w, k - w); v += k; } return a; }
int main(void) {
  vi_ring *r = vi_ring_create(5); assert(vi_ring_capacity(r) == 8);
  float a[10] = {1,2,3,4,5,6,7,8,9,10}, b[10];
  assert(vi_ring_write(r, a, 10) == 8); assert(vi_ring_available(r) == 8);
  assert(vi_ring_read(r, b, 3) == 3 && b[0] == 1 && b[2] == 3);
  assert(vi_ring_write(r, a, 3) == 3); assert(vi_ring_discard(r, 2) == 2);
  assert(vi_ring_read(r, b, 10) == 6 && b[0] == 6 && b[2] == 8 && b[3] == 1 && b[5] == 3);
  vi_ring_destroy(r);
  R = vi_ring_create(1024); pthread_t t; pthread_create(&t, 0, producer, 0);
  size_t v = 0; float buf[61];
  while (v < N) { size_t k = vi_ring_read(R, buf, 61); for (size_t i = 0; i < k; i++) assert(buf[i] == (float)((v + i) % 100000)); v += k; }
  pthread_join(t, 0); printf("ring ok\n"); return 0; }
