# Native-side checks that can run on the host (no simulator, no XCTest target).
#
#   make run      build + run everything here
#   make ios-nif  compile ios/mob_nif.m and ios/mob_beam.m in their debug and release variants
#                 (needs Xcode and Erlang; see ios_nif_compile.sh)
#   make clean
#
# Each test file's header says what it does and does not cover.

CC      ?= clang
CFLAGS  ?= -fobjc-arc -Wall -Wextra -Wno-unused-parameter
LDFLAGS ?= -framework Foundation

BINS := frame_registry_test dist_port_test dist_cookie_test stored_queue_test init_args_test node_host_test code_versions_test code_versions_release_test erts_dir_test touch_throttle_test hinge_gate_test event_drops_test log_cap_test weighted_stack_test fold_layout_test webview_lifecycle_test corner_clip_test arrangement_layout_test text_edit_rule_test

.PHONY: run ios-nif clean
run: $(BINS)
	@for b in $(BINS); do echo "== $$b"; ./$$b || exit 1; done

ios-nif:
	./ios_nif_compile.sh

frame_registry_test: frame_registry_test.m
	$(CC) $(CFLAGS) $(LDFLAGS) $< -o $@

dist_port_test: dist_port_test.c ../../ios/mob_dist_port.h
	$(CC) -Wall -Wextra -Werror $< -o $@

dist_cookie_test: dist_cookie_test.c ../../ios/mob_dist_cookie.h
	$(CC) -Wall -Wextra -Werror $< -o $@

stored_queue_test: stored_queue_test.c ../../ios/mob_stored_queue.h
	$(CC) -Wall -Wextra -Werror -pthread $< -o $@

init_args_test: init_args_test.c ../../ios/mob_init_args.h
	$(CC) -Wall -Wextra -Werror $< -o $@

node_host_test: node_host_test.c ../../ios/mob_node_host.h
	$(CC) -Wall -Wextra -Werror $< -o $@

code_versions_test: code_versions_test.c ../../ios/mob_code_versions.h
	$(CC) -Wall -Wextra -Werror $< -o $@

# The header as mob_beam.m compiles it in `mix mob.release` (MOB-581).
code_versions_release_test: code_versions_test.c ../../ios/mob_code_versions.h
	$(CC) -Wall -Wextra -Werror -DMOB_RELEASE $< -o $@

erts_dir_test: erts_dir_test.c ../../ios/mob_erts_dir.h
	$(CC) -Wall -Wextra -Werror $< -o $@

touch_throttle_test: touch_throttle_test.c ../../ios/mob_touch_throttle.h
	$(CC) -Wall -Wextra -Werror $< -o $@

hinge_gate_test: hinge_gate_test.c ../../ios/mob_hinge_gate.h
	$(CC) -Wall -Wextra -Werror $< -o $@

event_drops_test: event_drops_test.c ../../ios/mob_event_drops.h
	$(CC) -Wall -Wextra -Werror $< -o $@

log_cap_test: log_cap_test.c ../../ios/mob_log_cap.h
	$(CC) -Wall -Wextra -Werror $< -o $@

# Lays real SwiftUI views out with the shipped ios/MobWeightedStack.swift on
# macOS (MOB-569); the test file stubs the renderer types it reads. The
# Column's stack wraps the screen root in ios/MobFoldLayout.swift's layout.
weighted_stack_test: weighted_stack_test.swift ../../ios/MobWeightedStack.swift ../../ios/MobFoldLayout.swift
	xcrun swiftc -parse-as-library -O ../../ios/MobWeightedStack.swift ../../ios/MobFoldLayout.swift $< -o $@

# Lays a screen root Column, Row and Box out on macOS with the shipped
# ios/MobFoldLayout.swift (MOB-202): children kept off an active fold.
fold_layout_test: fold_layout_test.swift ../../ios/MobFoldLayout.swift
	xcrun swiftc -parse-as-library -O ../../ios/MobFoldLayout.swift $< -o $@

# Lays out the `<Arrangement>` fallback (ios/MobArrangementLayout.swift,
# MOB-203) on macOS: each size-class combination, axes, overlay order.
arrangement_layout_test: arrangement_layout_test.swift ../../ios/MobArrangementLayout.swift
	xcrun swiftc -parse-as-library -O ../../ios/MobArrangementLayout.swift $< -o $@

webview_lifecycle_test: webview_lifecycle_test.swift ../../ios/MobWebViewLifecycle.swift
	xcrun swiftc -parse-as-library -O ../../ios/MobWebViewLifecycle.swift $< -o $@

# Renders SwiftUI views through the shipped ios/MobCornerClip.swift on macOS
# (MOB-602): the rounded clip, radius 0 clipping nothing, and view state kept
# across a radius change.
corner_clip_test: corner_clip_test.swift ../../ios/MobCornerClip.swift
	xcrun swiftc -parse-as-library -O ../../ios/MobCornerClip.swift $< -o $@

# The `uppercase` + `max_length` rule both iOS text fields apply to a user's
# edit, from the shipped ios/MobTextEditRule.swift.
text_edit_rule_test: text_edit_rule_test.swift ../../ios/MobTextEditRule.swift
	xcrun swiftc -parse-as-library -O ../../ios/MobTextEditRule.swift $< -o $@

clean:
	rm -f $(BINS)
