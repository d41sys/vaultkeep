/* Not part of the Argon2 reference implementation: written for VaultKeep, under its MIT License. */

#ifndef ARGON2_CANCELLABLE_H
#define ARGON2_CANCELLABLE_H

#include <stdbool.h>

#include "argon2.h"

/* What `argon2_ctx_cancellable` returns once it was cancelled. The library's own errors are negative. */
#define ARGON2_CANCELLED 1

/*
 * `argon2_ctx`, which asks `is_cancelled` four times in each pass and then gives its memory back without a result. The
 * lanes share the system's threads: a file can ask for more lanes than threads can be made.
 */
int argon2_ctx_cancellable(argon2_context *context, argon2_type type, bool (*is_cancelled)(void *), void *info);

#endif
