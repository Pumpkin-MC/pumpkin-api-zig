#include <stdio.h>
#include <string.h>
#include <time.h>

int check_libc(void) {
    struct timespec start;
    if (clock_gettime(CLOCK_MONOTONIC, &start)) return 1;
    FILE *file = fopen("data/probe.bin", "rb");
    if (!file) return 2;
    char bytes[4];
    int ok = fread(bytes, 1, sizeof bytes, file) == sizeof bytes &&
             !memcmp(bytes, "wasm", sizeof bytes);
    return fclose(file) || !ok ? 3 : 0;
}
