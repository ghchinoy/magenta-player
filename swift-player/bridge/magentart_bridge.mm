// magentart_bridge.mm
// ===================
// Objective-C++ implementation of the C bridge declared in magentart_bridge.h.
//
// Must be compiled as Objective-C++ (.mm) because the MLX inference thread
// in RealtimeRunner needs an Objective-C autorelease pool per iteration
// (handled internally in realtime_runner.cpp via magentart::detail::AutoreleasePool).
// Compiling as plain .cpp would link without the ObjC runtime and crash.
//
// The MRT2_BUILD_DIR cmake/SPM variable must be set so the compiler can find:
//   <MRT2_BUILD_DIR>/include/magentart/realtime_runner.h
// and the linker can find:
//   <MRT2_BUILD_DIR>/libmagentart_all.a

#import "magentart_bridge.h"

#include <magentart/realtime_runner.h>

#include <algorithm>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>

using magentart::core::RealtimeRunner;

namespace {

constexpr std::size_t kMaxRingBufferSamples = 8192;

struct MagentaBridgeContext {
    std::unique_ptr<RealtimeRunner> runner;
    std::mutex lifecycle_mutex;

    MagentaBridgeContext() : runner(std::make_unique<RealtimeRunner>()) {}
};

static inline MagentaBridgeContext* cast(MagentaEngineRef ref) {
    return static_cast<MagentaBridgeContext*>(ref);
}

}  // namespace

// ---------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------

MagentaEngineRef magentart_create(void) {
    try {
        return new MagentaBridgeContext();
    } catch (...) {
        return nullptr;
    }
}

bool magentart_init_assets(MagentaEngineRef engine, const char* resource_dir) {
    if (!engine || !resource_dir) return false;
    try {
        @autoreleasepool {
            auto* ctx = cast(engine);
            std::lock_guard<std::mutex> lock(ctx->lifecycle_mutex);
            return ctx->runner->init_assets(resource_dir);
        }
    } catch (...) {
        return false;
    }
}

void magentart_destroy(MagentaEngineRef engine) {
    if (!engine) return;
    try {
        auto* ctx = cast(engine);
        {
            std::lock_guard<std::mutex> lock(ctx->lifecycle_mutex);
            ctx->runner->stop();
        }
        delete ctx;
    } catch (...) {
        // Never allow C++ exceptions to cross extern "C"
    }
}

bool magentart_load_model(MagentaEngineRef engine, const char* mlxfn_path) {
    if (!engine || !mlxfn_path) return false;
    try {
        @autoreleasepool {
            auto* ctx = cast(engine);
            std::lock_guard<std::mutex> lock(ctx->lifecycle_mutex);
            return ctx->runner->load_model(mlxfn_path);
        }
    } catch (...) {
        return false;
    }
}

bool magentart_is_loaded(MagentaEngineRef engine) {
    if (!engine) return false;
    try {
        return cast(engine)->runner->is_loaded();
    } catch (...) {
        return false;
    }
}

void magentart_start(MagentaEngineRef engine) {
    if (!engine) return;
    try {
        auto* ctx = cast(engine);
        std::lock_guard<std::mutex> lock(ctx->lifecycle_mutex);
        ctx->runner->start();
    } catch (...) {
    }
}

void magentart_stop(MagentaEngineRef engine) {
    if (!engine) return;
    try {
        auto* ctx = cast(engine);
        std::lock_guard<std::mutex> lock(ctx->lifecycle_mutex);
        ctx->runner->stop();
    } catch (...) {
    }
}

void magentart_set_bypass(MagentaEngineRef engine, bool bypass) {
    if (!engine) return;
    try {
        cast(engine)->runner->set_bypass(bypass);
    } catch (...) {
    }
}

void magentart_trigger_reset(MagentaEngineRef engine) {
    if (!engine) return;
    try {
        cast(engine)->runner->trigger_reset();
    } catch (...) {
    }
}

// ---------------------------------------------------------------------------
// Audio output (lock-free, real-time audio thread)
// ---------------------------------------------------------------------------

bool magentart_read_audio_stereo(MagentaEngineRef engine,
                                  float* destL,
                                  float* destR,
                                  uint32_t count) {
    if (!engine || !destL || !destR || count == 0) {
        // Zero-fill on bad args so the audio thread never reads garbage
        if (destL) std::memset(destL, 0, count * sizeof(float));
        if (destR) std::memset(destR, 0, count * sizeof(float));
        return false;
    }
    return cast(engine)->runner->read_audio_stereo(destL, destR,
                                                   static_cast<std::size_t>(count));
}

// ---------------------------------------------------------------------------
// Sampling parameters (atomic)
// ---------------------------------------------------------------------------

void magentart_set_temperature(MagentaEngineRef engine, float t) {
    if (!engine) return;
    try {
        cast(engine)->runner->set_temperature(t);
    } catch (...) {
    }
}

void magentart_set_top_k(MagentaEngineRef engine, int k) {
    if (!engine) return;
    try {
        cast(engine)->runner->set_top_k(std::max(1, k));
    } catch (...) {
    }
}

void magentart_set_cfg_musiccoca(MagentaEngineRef engine, float v) {
    if (!engine) return;
    try {
        cast(engine)->runner->set_cfg_musiccoca(v);
    } catch (...) {
    }
}

void magentart_set_cfg_notes(MagentaEngineRef engine, float v) {
    if (!engine) return;
    try {
        cast(engine)->runner->set_cfg_notes(v);
    } catch (...) {
    }
}

void magentart_set_cfg_drums(MagentaEngineRef engine, float v) {
    if (!engine) return;
    try {
        cast(engine)->runner->set_cfg_drums(v);
    } catch (...) {
    }
}

// ---------------------------------------------------------------------------
// Output control (atomic)
// ---------------------------------------------------------------------------

void magentart_set_volume_db(MagentaEngineRef engine, float db) {
    if (!engine) return;
    try {
        cast(engine)->runner->set_volume_db(db);
    } catch (...) {
    }
}

void magentart_set_mute(MagentaEngineRef engine, bool mute) {
    if (!engine) return;
    try {
        cast(engine)->runner->set_mute(mute);
    } catch (...) {
    }
}

// ---------------------------------------------------------------------------
// MIDI (atomic)
// ---------------------------------------------------------------------------

void magentart_set_midi_gate_enabled(MagentaEngineRef engine, bool enabled) {
    if (!engine) return;
    try {
        cast(engine)->runner->set_midi_gate_enabled(enabled);
    } catch (...) {
    }
}

void magentart_set_note_on(MagentaEngineRef engine, int note) {
    if (!engine || note < 0 || note >= 128) return;
    try {
        cast(engine)->runner->set_note_on(note);
    } catch (...) {
    }
}

void magentart_set_note_off(MagentaEngineRef engine, int note) {
    if (!engine || note < 0 || note >= 128) return;
    try {
        cast(engine)->runner->set_note_off(note);
    } catch (...) {
    }
}

// ---------------------------------------------------------------------------
// Prompts (serialized with lifecycle_mutex)
// ---------------------------------------------------------------------------

void magentart_set_text_prompt(MagentaEngineRef engine, const char* text) {
    if (!engine) return;
    try {
        auto* ctx = cast(engine);
        std::lock_guard<std::mutex> lock(ctx->lifecycle_mutex);
        ctx->runner->set_text_prompt(std::string(text ? text : ""));
    } catch (...) {
    }
}

// ---------------------------------------------------------------------------
// Buffer size (serialized with lifecycle_mutex, clamped to [1, 8192])
// ---------------------------------------------------------------------------

void magentart_set_buffer_size(MagentaEngineRef engine, uint32_t samples) {
    if (!engine) return;
    try {
        const std::size_t clamped = std::clamp<std::size_t>(
            static_cast<std::size_t>(samples), 1, kMaxRingBufferSamples);
        auto* ctx = cast(engine);
        std::lock_guard<std::mutex> lock(ctx->lifecycle_mutex);
        ctx->runner->set_buffer_size(clamped);
    } catch (...) {
    }
}

// ---------------------------------------------------------------------------
// Metrics
// ---------------------------------------------------------------------------

void magentart_reset_dropped_frames(MagentaEngineRef engine) {
    if (!engine) return;
    try {
        cast(engine)->runner->reset_dropped_frames();
    } catch (...) {
    }
}

MagentaMetrics magentart_get_metrics(MagentaEngineRef engine) {
    MagentaMetrics out{};
    if (!engine) return out;
    try {
        auto m = cast(engine)->runner->get_metrics();
        out.transformer_ms   = m.transformer_ms;
        out.total_ms         = m.total_ms;
        out.buffer_available = m.buffer_available;
        out.buffer_capacity  = m.buffer_capacity;
        out.transport_flags  = m.transport_flags;
        out.dropped_frames   = m.dropped_frames;
    } catch (...) {
    }
    return out;
}

// ---------------------------------------------------------------------------
// Lock-free atomic helpers
// ---------------------------------------------------------------------------

void magentart_atomic_store_u32(uint32_t* ptr, uint32_t value) {
    if (!ptr) return;
    __atomic_store_n(ptr, value, __ATOMIC_RELEASE);
}

uint32_t magentart_atomic_load_u32(const uint32_t* ptr) {
    if (!ptr) return 0;
    return __atomic_load_n(ptr, __ATOMIC_ACQUIRE);
}
