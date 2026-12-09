/* SPDX-License-Identifier: LGPL-3.0-or-later */
/* Copyright (C) 2026 AstraLibernis */
/* fit.dll: place a data structure in the right memory layer (provenance studies/cache-fitting.md C6).
 * The first call works out the machine (zstrata CSV via FIT_STRATA, else the saved quick
 * check, else a new ~2 s quick check, else the OS sizes); later calls reuse it. */
#ifndef FIT_H
#define FIT_H
#include <stdint.h>

typedef struct {
    uint64_t l1d, l2, l3;                 /* usable bytes: L1d and L2 per core, L3 shared */
    double l1_ns, l2_ns, l3_ns, ram_ns;   /* latency per dependent load (0 if not measured) */
    uint32_t line;                        /* cache line bytes */
    uint32_t measured;                    /* 1 measured, 0 the reported sizes */
} FitCaches;

typedef struct {
    uint64_t bytes;       /* the structure per thread (x4/3 for random access) */
    uint64_t part_bytes;  /* one partition's table */
    uint64_t partitions;  /* 1 = leave as is; else a power of 2 */
    uint32_t layer;       /* 1 L1, 2 L2, 3 L3, 4 RAM */
    uint32_t misfit;      /* 1: random access that lands in RAM */
    uint32_t passes;      /* partitioning passes */
    uint32_t _pad;
} FitPlan;

enum { FIT_RANDOM = 0, FIT_ORDER = 1 };

int fit_caches(FitCaches *out);                                    /* 0 */
int fit_plan(uint64_t entries, uint64_t entry_bytes, uint32_t access,
             uint32_t threads, FitPlan *out);                      /* 0, or -1: bad access */
uint32_t fit_version(void);                                        /* 1 */

#endif
