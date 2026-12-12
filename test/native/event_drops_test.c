// Dropped native event counters on iOS (MOB-512).
//
//     make -C test/native run
//
// Compiles ios/mob_event_drops.h itself, the table mob_nif.m counts drops in
// and :mob_nif.dropped_events/0 reports. The same cases run against
// android/jni/event_drops.zig under `zig test`; the kind and reason names of
// the two are compared by test/mob/native_event_handle_test.exs. It does not
// cover which senders count what; that needs a device.
#include "../../ios/mob_event_drops.h"

#include <stdio.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, ...)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                   \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fprintf(stderr, "\n");                                                                 \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

int main(void) {
    mob_drop_reset();
    mob_drop_record(MOB_DROP_TAP, MOB_DROP_STALE_HANDLE);
    mob_drop_record(MOB_DROP_TAP, MOB_DROP_STALE_HANDLE);
    mob_drop_record(MOB_DROP_DRAG, MOB_DROP_THROTTLED);
    mob_drop_record(MOB_DROP_TAP, MOB_DROP_NO_HANDLER);

    CHECK(mob_drop_count(MOB_DROP_TAP, MOB_DROP_STALE_HANDLE) == 2, "tap/stale counted twice");
    CHECK(mob_drop_count(MOB_DROP_TAP, MOB_DROP_NO_HANDLER) == 1, "tap/no_handler counted apart");
    CHECK(mob_drop_count(MOB_DROP_DRAG, MOB_DROP_THROTTLED) == 1, "drag/throttled counted");
    CHECK(mob_drop_count(MOB_DROP_DRAG, MOB_DROP_STALE_HANDLE) == 0,
          "other drag reasons untouched");
    CHECK(mob_drop_count(MOB_DROP_COMPONENT, MOB_DROP_NO_SLOT) == 0, "last cell untouched");

    mob_drop_record(MOB_DROP_COMPONENT, MOB_DROP_NO_SLOT);
    mob_drop_reset();
    for (int k = 0; k < MOB_DROP_KIND_COUNT; k++)
        for (int r = 0; r < MOB_DROP_REASON_COUNT; r++)
            CHECK(mob_drop_count(k, r) == 0, "reset zeroes %s/%s", mob_drop_kind_names[k],
                  mob_drop_reason_names[r]);

    CHECK(mob_drop_unresolved(-1) == MOB_DROP_NO_HANDLER, "-1 is the no-handler sentinel");
    CHECK(mob_drop_unresolved(0) == MOB_DROP_NO_HANDLER, "0 is never a live handle");
    CHECK(mob_drop_unresolved(1) == MOB_DROP_STALE_HANDLE, "a real handle that missed is stale");

    // Every kind and reason has a name; a missing initialiser would be NULL.
    for (int k = 0; k < MOB_DROP_KIND_COUNT; k++)
        CHECK(mob_drop_kind_names[k] && strlen(mob_drop_kind_names[k]) > 0, "kind %d named", k);
    for (int r = 0; r < MOB_DROP_REASON_COUNT; r++)
        CHECK(mob_drop_reason_names[r] && strlen(mob_drop_reason_names[r]) > 0, "reason %d named",
              r);

    if (failures) {
        fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    printf("event_drops: ok\n");
    return 0;
}
