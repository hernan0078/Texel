// Texel: turns Switch games compressed with the nsz tool back into the files the Switch engine opens.
// .nsz (a PFS0 holding .ncz parts) becomes an .nsp, and .xcz (an XCI whose partitions hold .ncz parts) becomes an
// .xci. Each .ncz becomes the original .nca: its zstd data is decompressed and re-encrypted with the section keys
// stored in the .ncz itself, so no console keys are needed. Everything streams through small buffers.
//
// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef TEXEL_NSZ_CONVERT_H
#define TEXEL_NSZ_CONVERT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    NSZ_OK = 0,
    /// Reading or writing failed (the message has the reason).
    NSZ_ERROR_IO = -1,
    /// Not an .nsz/.xcz/.ncz, or damaged: bad header, truncated data, invalid zstd data.
    NSZ_ERROR_FORMAT = -2,
    /// The disk filled up while writing.
    NSZ_ERROR_NO_SPACE = -3,
    /// The progress callback asked to stop.
    NSZ_ERROR_CANCELLED = -4,
    /// A part decompressed, but its SHA-256 doesn't match the content ID in its name.
    NSZ_ERROR_VERIFY = -5,
    /// Valid, but uses something this converter doesn't handle (for example an unknown section encryption).
    NSZ_ERROR_UNSUPPORTED = -6,
};

/// Called as data is written. Return nonzero to cancel.
typedef int (*nsz_progress_fn)(void *context, uint64_t done, uint64_t total);

/// The size the converted file will have, from the headers alone (nothing is decompressed). Returns the size,
/// or a negative NSZ_ERROR_* code with a message in `error`.
int64_t nsz_converted_size(const char *input, char *error, size_t error_size);

/// Converts an .nsz to an .nsp or an .xcz to an .xci, chosen by the input's contents (PFS0 or XCI header).
/// `output` is created or replaced and removed again on failure. Returns NSZ_OK or an NSZ_ERROR_* code.
int nsz_convert(const char *input, const char *output, nsz_progress_fn progress, void *context,
                char *error, size_t error_size);

/// Converts one bare .ncz to its .nca.
int nsz_convert_ncz(const char *input, const char *output, char *error, size_t error_size);

#ifdef __cplusplus
}
#endif

#endif
