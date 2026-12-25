// Sample C library header for examples/11_c_interop/c_bindings.sm and c_bindings_build.sm.
#ifndef AUDIO_API_H
#define AUDIO_API_H

#include <stdint.h>

#define AUDIO_API_VERSION 2
#define AUDIO_MAX_CHANNELS 8
#define AUDIO_BIT(n) (1 << (n))

#ifdef _WIN32
#define AUDIO_PLATFORM_TAG 1
#else
#define AUDIO_PLATFORM_TAG 2
#endif

typedef struct audio_device audio_device;

typedef enum audio_flags {
    AUDIO_FLAG_NONE   = 0,
    AUDIO_FLAG_LOOP   = AUDIO_BIT(0),
    AUDIO_FLAG_STREAM = AUDIO_BIT(1),
} audio_flags;

typedef struct audio_packet {
    uint16_t tag;
    uint32_t flags   : 4;
    uint32_t channel : 4;
    uint64_t timestamp;
    int32_t  sample_count;
} audio_packet;

typedef void (*audio_callback)(void* user, uint32_t frames);

audio_device* audio_open(uint32_t sample_rate, audio_flags flags, audio_callback cb);
void          audio_close(audio_device* dev);
int           audio_log(audio_device* dev, const char* fmt, ...);
int           audio_internal_debug(void);

#endif
