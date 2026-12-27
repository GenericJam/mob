// mob_hinge_gate.h — when a hinge reading is sent to one subscribed screen
// (MOB-243).
//
// Header-only and free of Foundation/UIKit so the native harness
// (test/native/hinge_gate_test.c) compiles and runs this exact code on the
// host. Included by mob_nif.m only. The rule is decision 5 of
// decisions/2026-10-01-fold-aware-layouts.md, as amended for MOB-243:
//
// - A status change is sent at once. It is never held back or merged.
// - Readings with the status unchanged (the angle moving) are sent at most
//   once per throttle interval: the first at once, the rest held, and the
//   newest held reading sent when the interval is up (the trailing edge), so
//   the screen always ends on the angle the hinge stopped at. A held reading
//   replaced by a newer one is a throttled drop.
// - A reading equal to the last one sent is not sent again.
//
// android/jni/hinge_gate.zig is the same rule for Android (MOB-635), with the
// same cases in its `zig test` blocks; change the two together.
#ifndef MOB_HINGE_GATE_H
#define MOB_HINGE_GATE_H

#include <stdint.h>

// The fastest a screen can ask for, and the default: 16 ms, 60 Hz in mob's
// throttle terms (Mob.Event.Throttle's :drag).
#define MOB_HINGE_MIN_THROTTLE_MS 16

typedef struct {
    int64_t throttle_ns;
    int sent; // anything sent yet
    int64_t last_ns;
    int last_status;
    double last_angle;
    int pending; // a reading held for the trailing edge
    int pending_status;
    double pending_angle;
} MobHingeGate;

typedef enum {
    MOB_HINGE_SEND, // send this reading now
    MOB_HINGE_HOLD, // held; call mob_hinge_gate_due after *wait_ns
    MOB_HINGE_SAME, // the screen already has it
} MobHingeVerdict;

static inline MobHingeGate mob_hinge_gate_init(int throttle_ms) {
    MobHingeGate gate = {0};
    gate.throttle_ns = (int64_t)throttle_ms * 1000000;
    return gate;
}

static inline int mob_hinge_gate_is_last(const MobHingeGate *gate, int status, double angle) {
    return gate->sent && gate->last_status == status && gate->last_angle == angle;
}

static inline void mob_hinge_gate_mark_sent(MobHingeGate *gate, int64_t now_ns, int status,
                                            double angle) {
    gate->sent = 1;
    gate->last_ns = now_ns;
    gate->last_status = status;
    gate->last_angle = angle;
    gate->pending = 0;
}

// Offer the reading (status, angle) taken at now_ns. *superseded is 1 when a
// held reading was thrown away for this one (count it as a throttled drop).
static inline MobHingeVerdict mob_hinge_gate_offer(MobHingeGate *gate, int64_t now_ns, int status,
                                                   double angle, int64_t *wait_ns,
                                                   int *superseded) {
    *wait_ns = 0;
    *superseded = 0;
    if (!gate->pending && mob_hinge_gate_is_last(gate, status, angle))
        return MOB_HINGE_SAME;
    if (!gate->sent || status != gate->last_status || now_ns - gate->last_ns >= gate->throttle_ns) {
        *superseded = gate->pending;
        // Back where it was while a reading was held: the held one is stale
        // and the screen already has this one.
        if (mob_hinge_gate_is_last(gate, status, angle)) {
            gate->pending = 0;
            return MOB_HINGE_SAME;
        }
        mob_hinge_gate_mark_sent(gate, now_ns, status, angle);
        return MOB_HINGE_SEND;
    }
    *superseded = gate->pending;
    gate->pending = 1;
    gate->pending_status = status;
    gate->pending_angle = angle;
    *wait_ns = gate->throttle_ns - (now_ns - gate->last_ns);
    return MOB_HINGE_HOLD;
}

// The trailing edge. 1 when the held reading is due at now_ns: it is written
// to *status and *angle and counts as sent. 0 otherwise, with *wait_ns > 0
// when a reading is still held and not yet due, and 0 when none is (or the
// held one turned out equal to the last one sent).
static inline int mob_hinge_gate_due(MobHingeGate *gate, int64_t now_ns, int *status, double *angle,
                                     int64_t *wait_ns) {
    *wait_ns = 0;
    if (!gate->pending)
        return 0;
    int64_t elapsed = now_ns - gate->last_ns;
    if (elapsed < gate->throttle_ns) {
        *wait_ns = gate->throttle_ns - elapsed;
        return 0;
    }
    if (mob_hinge_gate_is_last(gate, gate->pending_status, gate->pending_angle)) {
        gate->pending = 0;
        return 0;
    }
    *status = gate->pending_status;
    *angle = gate->pending_angle;
    mob_hinge_gate_mark_sent(gate, now_ns, *status, *angle);
    return 1;
}

#endif
