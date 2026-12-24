#ifndef __PTPD_H__
#define __PTPD_H__

#include <stdbool.h>
#include <stdint.h>

uint64_t
ptpd_clock_id_get(void);

// DALI patch: with DALI_APPLE_CLOCK=1 the engine uses macOS's own PTP clock
// instead of binding 319/320, so Apple's AirPlay can run at the same time.
// Gives the offset from CLOCK_MONOTONIC to PTP time and the current grandmaster.
// Returns false when the engine runs its own clock (PTP time == CLOCK_MONOTONIC).
bool
ptpd_apple_time(int64_t *offset_ns, uint64_t *grandmaster);

int
ptpd_slave_add(uint32_t *slave_id, const char *addr);

void
ptpd_slave_remove(uint32_t slave_id);

// Looks for a shared airptpd daemon. If not found, binds priviliged ports 319
// and 320, so must be called before the server drops priviliges.
int
ptpd_find_or_bind(void);

int
ptpd_init(uint64_t clock_id_seed);

void
ptpd_deinit(void);

#endif /* !__PTPD_H__ */
