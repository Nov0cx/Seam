/*
 * A C program that calls the Seam library of export_library.sm.
 * The build commands are at the top of export_library.sm.
 */
#include <stdint.h>
#include <stdio.h>

typedef struct {
    double Min, Max, Mean;
    int64_t Count;
} Stats;

/* The declarations match the #export procedures of the Seam file. */
extern Stats statsCompute(const double *values, int64_t count);
extern int64_t stats_describe(Stats *s, char *buffer, int64_t size);

int main(void) {
    double temperatures[] = { 12.5, 18.0, 9.25, 21.0, 15.75 };
    Stats s = statsCompute(temperatures, 5);
    printf("min %.2f, max %.2f, mean %.2f\n", s.Min, s.Max, s.Mean);

    char text[128];
    stats_describe(&s, text, sizeof text);
    printf("Seam says: %s\n", text);
    return 0;
}
