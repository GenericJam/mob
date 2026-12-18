// mob_event_drops.h — native events the bridge dropped instead of delivering
// (MOB-512), counted by kind and reason.
//
// Header-only and free of Foundation/UIKit so the native harness
// (test/native/event_drops_test.c) compiles and runs this exact code on the
// host. Included by mob_nif.m only. android/jni/event_drops.zig is the same
// table for Android: the names and their order must agree, since
// :mob_nif.dropped_events/0 reports them as atoms on both platforms.
//
// The counters are process-wide and only grow (until reset), so a test reads
// them before and after driving the UI and compares.
#ifndef MOB_EVENT_DROPS_H
#define MOB_EVENT_DROPS_H

#include <stdatomic.h>
#include <stdint.h>

// What was dropped. Several senders share one kind: every scroll_* /
// top_reached / scrolled_past semantic event is SCROLL, every swipe direction
// is SWIPE, press_in and press_out are PRESS. HINGE is a hinge reading held for
// a subscribed screen's throttle and replaced by a newer one (MOB-243).
typedef enum {
    MOB_DROP_TAP,
    MOB_DROP_PRESS,
    MOB_DROP_LONG_PRESS,
    MOB_DROP_DOUBLE_TAP,
    MOB_DROP_SWIPE,
    MOB_DROP_CHANGE,
    MOB_DROP_FOCUS,
    MOB_DROP_BLUR,
    MOB_DROP_SUBMIT,
    MOB_DROP_SELECT,
    MOB_DROP_DISMISS,
    MOB_DROP_COMPOSE,
    MOB_DROP_SCROLL,
    MOB_DROP_DRAG,
    MOB_DROP_PINCH,
    MOB_DROP_ROTATE,
    MOB_DROP_POINTER_MOVE,
    MOB_DROP_TOUCH,
    MOB_DROP_COMPONENT,
    MOB_DROP_HINGE,
    MOB_DROP_KIND_COUNT
} MobDropKind;

// Why it was dropped.
//   STALE_HANDLE  the handle no longer resolves: minted by an earlier render
//                 and its slot now holds another pid or tag, or the node has
//                 left the tree.
//   NO_HANDLER    the handle is the "no handler" sentinel (<= 0), which
//                 register_tap hands out when its table is full.
//   THROTTLED     a high-frequency sample the node's throttle/delta gate
//                 discarded by design.
//   NO_SLOT       every press/touch slot was in use.
typedef enum {
    MOB_DROP_STALE_HANDLE,
    MOB_DROP_NO_HANDLER,
    MOB_DROP_THROTTLED,
    MOB_DROP_NO_SLOT,
    MOB_DROP_REASON_COUNT
} MobDropReason;

static const char *const mob_drop_kind_names[MOB_DROP_KIND_COUNT] = {
    "tap",   "press",  "long_press",   "double_tap", "swipe",     "change", "focus",
    "blur",  "submit", "select",       "dismiss",    "compose",   "scroll", "drag",
    "pinch", "rotate", "pointer_move", "touch",      "component", "hinge",
};

static const char *const mob_drop_reason_names[MOB_DROP_REASON_COUNT] = {
    "stale_handle",
    "no_handler",
    "throttled",
    "no_slot",
};

static _Atomic uint64_t mob_drop_counts[MOB_DROP_KIND_COUNT][MOB_DROP_REASON_COUNT];

// The reason a handle that did not resolve was dropped for.
static inline MobDropReason mob_drop_unresolved(int handle) {
    return handle <= 0 ? MOB_DROP_NO_HANDLER : MOB_DROP_STALE_HANDLE;
}

// Count one drop. Lock-free: senders call it from the main thread and gesture
// callbacks, sometimes while holding the tap mutex.
static inline void mob_drop_record(MobDropKind kind, MobDropReason reason) {
    atomic_fetch_add_explicit(&mob_drop_counts[kind][reason], 1, memory_order_relaxed);
}

static inline uint64_t mob_drop_count(MobDropKind kind, MobDropReason reason) {
    return atomic_load_explicit(&mob_drop_counts[kind][reason], memory_order_relaxed);
}

static inline void mob_drop_reset(void) {
    for (int k = 0; k < MOB_DROP_KIND_COUNT; k++)
        for (int r = 0; r < MOB_DROP_REASON_COUNT; r++)
            atomic_store_explicit(&mob_drop_counts[k][r], 0, memory_order_relaxed);
}

#endif
