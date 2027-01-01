/* Not part of the Argon2 reference implementation: written for VaultKeep, under its MIT License. */

#include <dispatch/dispatch.h>

#include "argon2_cancellable.h"
#include "core.h"

typedef struct {
    const argon2_instance_t *instance;
    uint32_t pass;
    uint8_t slice;
} slice_work;

static void fill_lane(void *context, size_t lane) {
    const slice_work *work = context;
    argon2_position_t position = {work->pass, (uint32_t)lane, work->slice, 0};
    fill_segment(work->instance, position);
}

int argon2_ctx_cancellable(argon2_context *context, argon2_type type, bool (*is_cancelled)(void *), void *info) {
    int result = validate_inputs(context);
    if (result != ARGON2_OK) {
        return result;
    }
    /* As `argon2_ctx` does it: at least 8 blocks for each lane, and segments of the same length. */
    uint32_t segments = context->lanes * ARGON2_SYNC_POINTS;
    uint32_t segment_length = context->m_cost / segments;
    if (segment_length < 2) {
        segment_length = 2;
    }
    argon2_instance_t instance = {
        .version = context->version,
        .passes = context->t_cost,
        .memory_blocks = segment_length * segments,
        .segment_length = segment_length,
        .lane_length = segment_length * ARGON2_SYNC_POINTS,
        .lanes = context->lanes,
        .threads = context->threads,
        .type = type,
    };
    result = initialize(&instance, context);
    if (result != ARGON2_OK) {
        return result;
    }
    bool cancelled = false;
    for (uint32_t pass = 0; pass < instance.passes && !cancelled; ++pass) {
        for (uint8_t slice = 0; slice < ARGON2_SYNC_POINTS && !cancelled; ++slice) {
            slice_work work = {&instance, pass, slice};
            dispatch_apply_f(instance.lanes, DISPATCH_APPLY_AUTO, &work, fill_lane);
            cancelled = is_cancelled(info);
        }
    }
    /* Also wipes and frees the memory. */
    finalize(context, &instance);
    if (cancelled) {
        clear_internal_memory(context->out, context->outlen);
        return ARGON2_CANCELLED;
    }
    return ARGON2_OK;
}
