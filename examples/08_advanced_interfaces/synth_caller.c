/*
 * A C program that uses the Synth library from export_instance.sm.
 *
 * Build the library first:
 *     seam build examples/08_advanced_interfaces/export_instance.sm
 *
 * Windows:
 *     clang examples/08_advanced_interfaces/synth_caller.c -Ibuild/examples build/examples/synth.lib -o build/examples/synth_caller.exe
 *     build/examples/synth_caller.exe
 * Linux:
 *     clang examples/08_advanced_interfaces/synth_caller.c -Ibuild/examples -Lbuild/examples -lsynth -Wl,-rpath,build/examples -o build/examples/synth_caller
 *     build/examples/synth_caller
 */
#include <stdio.h>
#include "synth.h"

int main(void) {
    synth_Settings settings = { .Period = 4, .Volume = 10 };
    synth_Voice *voice = synth_create(settings);   /* the Seam impl allocates it */

    /* Required constants are read-only globals. A Seam string is { Data, Count }. */
    printf("%.*s synth, version %u\n", (int)synth_NAME.Count, (const char *)synth_NAME.Data, synth_VERSION);
    printf("samples:");
    for (int i = 0; i < 8; i++) printf(" %d", synth_sample(voice, i));
    printf("\nenergy: %d, duty cycle: %d%%\n", synth_energy(voice, 8), synth_dutyCycle(voice));

    synth_destroy(voice);
    return 0;
}
