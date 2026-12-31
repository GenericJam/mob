# Native event handles cross the UI/NIF boundary as integers, so host tests pin
# each platform's source contract while the pure Zig codec covers values.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.NativeEventHandleTest do
  use ExUnit.Case, async: true

  @android_source File.read!(Path.expand("../../android/jni/mob_nif.zig", __DIR__))
  @ios_source File.read!(Path.expand("../../ios/mob_nif.m", __DIR__))

  @codec_source File.read!(Path.expand("../../android/jni/tap_handle_codec.zig", __DIR__))

  test "the two handle codecs agree on the bit split" do
    # iOS reimplements the encoding by hand while Android derives it from
    # tap_handle_codec. They are independent implementations of one wire format,
    # and drift between them routes a native event to the wrong process — or to
    # a live slot that belongs to something else. Nothing else pins them
    # together, so this does.
    assert @codec_source =~ "pub const slot_bits: u5 = 12"
    assert @codec_source =~ "pub const slot_count: usize = 1 << slot_bits"

    assert @codec_source =~
             "pub const max_generation: u32 = (1 << (31 - @as(u32, slot_bits))) - 1"

    # 12 slot bits and a 19-bit generation, spelled out literally on the iOS side.
    assert @ios_source =~ "#define MOB_TAP_SLOT_LIMIT 4096"
    assert @ios_source =~ "#define MAX_EVENT_GENERATION 0x7ffffU"
    assert @ios_source =~ "(generation << 12) | (uint32_t)slot"
    assert @ios_source =~ "raw >> 12"
    assert @ios_source =~ "raw & 0xfffU"

    # And Android's ceiling is the codec's, not a second literal.
    assert @android_source =~ "const MAX_TAP_HANDLES: usize = tap_handle_codec.slot_count"
  end

  test "register_tap grows the table before caching a pointer into it" do
    # The tables are realloc-grown, so a pointer taken before the grow is a
    # use-after-realloc. This is the one ordering the growth design depends on
    # and it is invisible at a glance, since both statements read the same
    # global.
    [_, ios_register] =
      String.split(@ios_source, "static ERL_NIF_TERM nif_register_tap", parts: 2)

    [ios_register, _] = String.split(ios_register, "// ── NIF: clear_taps/0", parts: 2)

    {ios_grow, _} = :binary.match(ios_register, "mob_tap_grow_locked(")
    {ios_cache, _} = :binary.match(ios_register, "TapHandle *build = ts->tables[")
    assert ios_grow < ios_cache

    [_, android_register] = String.split(@android_source, "export fn nif_register_tap", parts: 2)
    [android_register, _] = String.split(android_register, "// nif_clear_taps/0", parts: 2)

    {android_grow, _} = :binary.match(android_register, "tapGrowLocked(")
    {android_deref, _} = :binary.match(android_register, "tap_tables[1 - tap_active].?")
    assert android_grow < android_deref
  end

  test "set_root commits no more slots than the tables can hold" do
    # Only clear_taps resets tap_build_count, so a set_root without an
    # intervening clear_taps carries a stale count. When the tables were a fixed
    # 256 that was merely wrong; with two heap allocations of possibly different
    # sizes an unbounded loop reads and then writes past the end of the smaller.
    assert @ios_source =~
             "int committed = ts->build_count < build_cap ? ts->build_count : build_cap"

    assert @ios_source =~ "ts->handle_next = committed;"
    assert @android_source =~ "const committed = if (wanted < build_cap) wanted else build_cap"
    assert @android_source =~ "tap_active_count = @intCast(committed);"

    # And a second set_root commits an empty table rather than re-committing.
    [_, ios_set_root] = String.split(@ios_source, "static ERL_NIF_TERM nif_set_root", parts: 2)
    assert String.contains?(ios_set_root, "ts->build_count = 0;")
  end

  test "Android event handles carry the render generation" do
    assert @android_source =~ ~s|const tap_handle_codec = @import("tap_handle_codec.zig")|
    assert @android_source =~ "var tap_table_generations: [2]u32"
    assert @android_source =~ "var tap_build_generation: u32 = 0"

    assert @android_source =~
             "tap_build_generation = tap_handle_codec.nextGeneration(tap_build_generation)"

    assert @android_source =~ "tap_handle_codec.encode(tap_build_generation, slot_index)"
  end

  test "iOS event handles carry the render generation" do
    assert @ios_source =~ "uint32_t generations[2];"
    assert @ios_source =~ "uint32_t build_generation;"
    assert @ios_source =~ "ts->build_generation = mob_next_handle_generation"
    assert @ios_source =~ "mob_encode_event_handle(ts->build_generation, slot)"
  end

  test "iOS event blocks resolve against the window scene's own tap set" do
    # Each window scene has its own tap set (MOB-245), and a handle only means
    # something in the set it was registered in. Event blocks therefore hold a
    # MobEventRef that captures the set the tree was deserialised for. A block
    # built from a bare `int handle` still compiles — the int widens silently
    # to MobEventRef with set 0 — and routes every event of a second window to
    # whatever occupies that slot in the first.
    [_, deserialise] = String.split(@ios_source, "static MobNode *mob_node_from_dict(", parts: 2)
    [deserialise, _] = String.split(deserialise, "\n}\n", parts: 2)

    refute deserialise =~ ~r/\bint handle = \[/
    assert deserialise =~ "MobEventRef handle = mob_event_ref([onTap intValue]);"

    [_, set_root] = String.split(@ios_source, "static ERL_NIF_TERM nif_set_root", parts: 2)
    {pick, _} = :binary.match(set_root, "g_node_tap_set = set;")
    {build, _} = :binary.match(set_root, "mob_node_from_dict(")
    assert pick < build, "the set must be chosen before the tree's blocks capture it"
  end

  test "a released window's tap set resets every slot the way clear_taps does" do
    # A window that closes hands its tap set to the next window that opens.
    # clear_taps only resets the `used` slots, and releasing a set zeroes
    # `used`, so whatever release leaves in a slot is what the next window's
    # handler there starts with: a closed window's `throttle: 500` or
    # `leading: false` on a drag handler that configured nothing.
    [_, helper] = String.split(@ios_source, "static void mob_tap_slot_free_locked(", parts: 2)
    [helper, _] = String.split(helper, "\n}\n", parts: 2)

    for field <-
          ~w(tag_env throttle_configured throttle_ms debounce_ms delta_threshold leading trailing
             last_emit_ns last_x last_y seq) do
      assert helper =~ "slot->#{field} =", "mob_tap_slot_free_locked must reset #{field}"
    end

    for fun <- ["static void mob_release_tap_set(", "static ERL_NIF_TERM nif_clear_taps("] do
      [_, body] = String.split(@ios_source, fun, parts: 2)
      [body, _] = String.split(body, "\n}\n", parts: 2)
      assert body =~ "mob_tap_slot_free_locked(&", "#{fun} must free slots with the shared reset"
    end
  end

  test "only application window scenes enter the iOS scene registry" do
    # An AirPlay or cable display connects an
    # ExternalDisplayNonInteractive window scene to every scene-based app.
    # Registered, it becomes a second scene with its own tap set, and a
    # single-window app starts routing window events through Mob.Scenes.
    assert @ios_source =~ "isEqualToString:UIWindowSceneSessionRoleApplication]"

    [_, section] = String.split(@ios_source, "// ── Window scenes (MOB-245)", parts: 2)
    [section, _] = String.split(section, "// ── Back gesture sender", parts: 2)
    [_, after_helper] = String.split(section, "static BOOL mob_scene_is_application(", parts: 2)
    [_, after_helper] = String.split(after_helper, "\n}\n", parts: 2)

    refute after_helper =~ "isKindOfClass:[UIWindowScene class]",
           "test window scenes with mob_scene_is_application, which also checks the role"

    for fun <- ["NSObject *mob_scene_attach(", "static void mob_scene_detach("] do
      [_, body] = String.split(section, fun, parts: 2)
      [body, _] = String.split(body, "\n}\n", parts: 2)

      assert body =~ "mob_scene_is_application(scene)",
             "#{fun} must ignore non-application scenes"
    end
  end

  test "a connecting iOS scene never takes a set its own attach just pruned" do
    # mob_scene_attach prunes kept entries whose session is gone, but their
    # sets are released, and the BEAM told {mob_scene, discarded, Id}, only
    # after the lock. A scene handed such a set in between would show the gone
    # window's router's frames (set 0: the still-live unbound primary) and its
    # taps would go to screens about to stop.
    [_, attach] = String.split(@ios_source, "NSObject *mob_scene_attach(", parts: 2)
    [attach, _] = String.split(attach, "\n}\n", parts: 2)

    {prune, _} = :binary.match(attach, "mob_scene_prune_gone_locked(")
    {search, _} = :binary.match(attach, "mob_scene_free_set_locked(released)")
    assert prune < search
    assert attach =~ "mob_scene_assign_set_locked(entry, released)"
    refute attach =~ "mob_scene_free_set_locked(nil)"
  end

  test "active table, count, and generation commit under one lock" do
    [_, commit] =
      String.split(@android_source, "// Commit the freshly-built tap table:", parts: 2)

    [commit, _] = String.split(commit, "erts.enif_mutex_unlock(tap_mutex);", parts: 2)

    assert commit =~ "tap_active = 1 - tap_active"
    # The count comes from `committed`, not `tap_build_count`: the tables are
    # grown on demand and can differ in size, so the commit is clamped to what
    # the table being published actually holds (MOB-133). The property this test
    # exists for is unchanged — all three land under one lock.
    assert commit =~ "tap_active_count = @intCast(committed)"
    assert commit =~ "tap_table_generations[tap_active] = tap_build_generation"
  end

  test "all active event-table lookups share generation validation" do
    assert @android_source =~ "fn resolveActiveTapLocked(handle: c_int) ?*TapHandle"

    refute @android_source =~ "handle >= tap_active_count"
    refute @android_source =~ "tap_tables[tap_active][@intCast(handle)]"
  end

  # Names of the functions in `source` whose body calls `callee`. Function
  # bodies end at a closing brace in column 0 on both platforms.
  defp callers(source, callee, header_regex) do
    source
    |> String.split(~r/\n}\n/)
    |> Enum.filter(&String.contains?(&1, callee <> "("))
    |> Enum.flat_map(fn chunk ->
      case Regex.scan(header_regex, chunk) |> List.last() do
        [_, name] -> [name]
        nil -> []
      end
    end)
    |> Enum.reject(&(&1 == callee))
    |> Enum.sort()
  end

  # MOB-509: senders used to pick between a generation-strict lookup and an
  # identity-tolerant one. The strict one dropped 10 of 14 real taps on a screen
  # re-rendering ~30x/s. Every event now resolves through the identity lookup;
  # a sender that calls the strict one directly brings MOB-509 back for its
  # event. The strict lookup is left to set_throttle_config (which runs against
  # the tree just committed, so its handles are current by definition).
  test "events resolve only through the identity lookup" do
    zig_fn = ~r/^(?:pub )?(?:export )?(?:inline )?fn (\w+)\(/m

    assert callers(@android_source, "resolveActiveTapLocked", zig_fn) == [
             "mob_set_throttle_config"
           ]

    assert callers(@android_source, "resolveTapLocked", zig_fn) == [
             "snapTap",
             "throttleCheck"
           ]

    [_, resolve] = String.split(@android_source, "fn resolveTapLocked(", parts: 2)
    [resolve, _] = String.split(resolve, "\n}\n", parts: 2)
    assert resolve =~ "tap_handle_codec.resolve("

    refute @android_source =~ "snapChangeTap"
    refute @android_source =~ "sendIdentityEvent"

    objc_fn = ~r/^static [^\n(]*?\*?\b(\w+)\(/m

    # mob_handle_meta reads seq for an envelope; it routes nothing.
    assert callers(@ios_source, "mob_resolve_active_tap_locked", objc_fn) == [
             "mob_handle_meta",
             "mob_resolve_tap_locked",
             "mob_set_throttle_config"
           ]

    assert callers(@ios_source, "mob_resolve_tap_locked", objc_fn) == [
             "mob_snap_tap_locked",
             "mob_throttle_check"
           ]

    [_, ios_resolve] =
      String.split(@ios_source, "static TapHandle *mob_resolve_tap_locked(", parts: 2)

    [ios_resolve, _] = String.split(ios_resolve, "\n}\n", parts: 2)
    assert ios_resolve =~ "mob_generation_within_identity("

    refute @ios_source =~ "mob_snap_change_tap"
    refute @ios_source =~ "mob_send_identity_event"
    refute @ios_source =~ "mob_send_press_tap"
  end

  test "sender tags are copied before the tap-table lock is released" do
    [_, snap] = String.split(@android_source, "fn snapTap(", parts: 2)
    [snap, _] = String.split(snap, "\n}\n", parts: 2)

    {lock, _} = :binary.match(snap, "erts.enif_mutex_lock(tap_mutex)")
    {copy, _} = :binary.match(snap, "copyTap(h, env)")
    {unlock, _} = :binary.matches(snap, "erts.enif_mutex_unlock(tap_mutex)") |> List.last()

    assert lock < copy and copy < unlock
    assert @android_source =~ "erts.enif_make_copy(env, tap.tag)"
    assert snap =~ "resolveTapLocked(handle) orelse {"
    assert Enum.count(:binary.matches(snap, "erts.enif_mutex_unlock(tap_mutex)")) == 2

    # The drop is counted and logged after the unlock: the log writes
    # synchronously, and holding tap_mutex across it stalls every sender.
    [_, miss] = String.split(snap, "resolveTapLocked(handle) orelse {", parts: 2)
    {miss_unlock, _} = :binary.match(miss, "erts.enif_mutex_unlock(tap_mutex)")
    {note, _} = :binary.match(miss, "noteDrop(")
    assert miss_unlock < note
  end

  test "every tag snapshot owns and frees its delivery environment" do
    snapshots = Regex.scan(~r/snapTap\(handle, env, (?:\.\w+|kind)\)/, @android_source)

    allocated_snapshots =
      Regex.scan(
        ~r/const env = erts\.enif_alloc_env\(\) orelse return;\s+defer erts\.enif_free_env\(env\);\s+const snap = snapTap\(handle, env, (?:\.\w+|kind)\) orelse return;/,
        @android_source
      )

    assert Enum.count(snapshots) == 9
    assert length(allocated_snapshots) == length(snapshots)
  end

  test "identity events tolerate stale handles across unchanged renders" do
    assert @android_source =~ "fn resolveTapLocked(handle: c_int) ?*TapHandle"
    assert @android_source =~ "identity_start_generation: u32"
    assert @android_source =~ "tap_handle_codec.resolve("
    assert @android_source =~ "prior.pid.pid == current.pid.pid"
    assert @android_source =~ "erts.enif_compare(prior.tag, current.tag) == 0"
    assert @ios_source =~ "mob_resolve_tap_locked"
    assert @ios_source =~ "identity_start_generation"
    assert @ios_source =~ "mob_generation_within_identity"
    assert @ios_source =~ "previous[slot].pid.pid == build[slot].pid.pid"
    assert @ios_source =~ "enif_compare(previous[slot].tag, build[slot].tag) == 0"
  end

  test "building tables are unmatchable until their generation is committed" do
    [_, android_clear] = String.split(@android_source, "export fn nif_clear_taps", parts: 2)
    [android_clear, _] = String.split(android_clear, "return erts.ok(env);", parts: 2)

    assert android_clear =~ "tap_table_generations[1 - tap_active] = 0"

    [_, ios_clear] = String.split(@ios_source, "static ERL_NIF_TERM nif_clear_taps", parts: 2)
    [ios_clear, _] = String.split(ios_clear, "return enif_make_atom(env, \"ok\");", parts: 2)

    assert ios_clear =~ "ts->generations[1 - ts->active] = 0"
  end

  test "tap registrations allocate their tag environment before publishing the slot" do
    [_, android_register] = String.split(@android_source, "export fn nif_register_tap", parts: 2)
    [android_register, _] = String.split(android_register, "// nif_clear_taps/0", parts: 2)

    {android_alloc, _} = :binary.match(android_register, "erts.enif_alloc_env()")
    {android_publish, _} = :binary.match(android_register, "tap_build_count += 1")
    assert android_alloc < android_publish

    [_, ios_register] =
      String.split(@ios_source, "static ERL_NIF_TERM nif_register_tap", parts: 2)

    [ios_register, _] = String.split(ios_register, "// ── NIF: clear_taps/0", parts: 2)

    {ios_alloc, _} = :binary.match(ios_register, "enif_alloc_env()")
    {ios_publish, _} = :binary.match(ios_register, "ts->build_count++")
    assert ios_alloc < ios_publish
  end

  # MOB-509: a plain tap used to be generation-strict, so on a screen that
  # re-renders ~30x/s most real taps carried the previous render's handle and
  # were dropped. MOB-380 had already moved press-node taps, dismissals and
  # blurs (mob#173) to identity resolution one by one; every one of them, and
  # the plain tap, now goes through the same sender.
  test "taps, dismissals and blurs share the one identity-resolving sender" do
    for {fun, call} <- [
          {"mob_send_tap(", ~s|sendEvent(handle, "tap", .tap)|},
          {"mob_send_press_tap(", ~s|sendEvent(handle, "tap", .tap)|},
          {"mob_send_dismiss(", ~s|sendEvent(handle, "dismiss", .dismiss)|},
          {"mob_send_blur(", ~s|sendEvent(handle, "blur", .blur)|}
        ] do
      [_, body] = String.split(@android_source, "pub export fn " <> fun, parts: 2)
      [body, _] = String.split(body, "}", parts: 2)
      assert body =~ call, "#{fun} must #{call}"
    end

    [_, ios_tap] = String.split(@ios_source, "static void mob_send_tap(", parts: 2)
    [ios_tap, _] = String.split(ios_tap, "\n}\n", parts: 2)
    assert ios_tap =~ "mob_snap_tap(handle, msg_env, &snap, MOB_DROP_TAP)"

    [_, ios_dismiss] = String.split(@ios_source, "static void mob_send_dismiss(", parts: 2)
    [ios_dismiss, _] = String.split(ios_dismiss, "}", parts: 2)
    assert ios_dismiss =~ ~s|mob_send_event(handle, "dismiss", MOB_DROP_DISMISS)|

    # iOS no longer picks a sender by whether the node observes press in/out.
    [_, ios_on_tap] = String.split(@ios_source, "id onTap = pv[MOB_PROP_on_tap];", parts: 2)

    [ios_on_tap, _] =
      String.split(ios_on_tap, "id placeholder = pv[MOB_PROP_placeholder];", parts: 2)

    assert ios_on_tap =~ "mob_send_tap(handle)"
    refute ios_on_tap =~ "MOB_PROP_on_press_in"

    # press_out's routing is copied at touch-down and sent from that copy.
    [_, begin] = String.split(@android_source, "pub export fn mob_press_begin(", parts: 2)
    [begin, _] = String.split(begin, "pub export fn mob_press_end(", parts: 2)
    {snap_out, _} = :binary.match(begin, "snapTap(out_handle, keep, .press)")
    assert begin =~ "snapTap(in_handle, env, .press)"
    {send_in, _} = :binary.match(begin, "erts.enif_send(null, &pid, env, msg)")
    assert snap_out < send_in
  end

  test "iOS copies every routed tag while holding the registry lock" do
    [_, locked] = String.split(@ios_source, "static int mob_snap_tap_locked(", parts: 2)
    [locked, _] = String.split(locked, "\n}\n", parts: 2)
    assert locked =~ "enif_make_copy(msg_env, tap->tag)"

    [_, snap] = String.split(@ios_source, "static int mob_snap_tap(", parts: 2)
    [snap, _] = String.split(snap, "\n}\n", parts: 2)

    {lock, _} = :binary.match(snap, "enif_mutex_lock(tap_mutex)")
    {copy, _} = :binary.match(snap, "mob_snap_tap_locked(ref, msg_env, snap)")
    {unlock, _} = :binary.match(snap, "enif_mutex_unlock(tap_mutex)")
    {note, _} = :binary.match(snap, "mob_note_drop(")

    assert lock < copy and copy < unlock
    assert unlock < note, "count and log a drop after unlocking: NSLog is a synchronous write"
  end

  test "component handles reject callbacks from reused slots on both platforms" do
    assert @android_source =~ "component_generations"
    assert @android_source =~ "decodeComponentHandle"
    assert @ios_source =~ "component_handles[slot].generation"
    assert @ios_source =~ "mob_decode_event_handle(handle, &generation, &slot)"
  end

  test "throttle config lands in the table being BUILT, not the active one" do
    # mob_set_throttle_config is only reached from the set_root prop
    # deserialiser, which runs while the frame is still being built — the swap
    # is ~50 lines later. Resolving against the active table compares the
    # handle's tap_build_generation against the PREVIOUS frame's generation, so
    # every lookup returned NULL and every config was dropped, silently, on
    # every frame (MOB-134).
    assert @ios_source =~
             "static TapHandle *mob_resolve_build_tap_locked(MobTapSet *ts, int handle)"

    assert @ios_source =~ "generation != ts->build_generation || slot >= ts->build_count"
    assert @ios_source =~ "TapHandle *tap = mob_resolve_build_tap_locked(ts, handle);"
  end

  test "a configured throttle of 0 is distinguishable from an unconfigured slot" do
    # `throttle: 0` is a documented escape hatch meaning "raw firing rate", with
    # a doctest in Mob.Event.Throttle. A zeroed slot also means "never
    # configured". Keying the check on the value itself cannot tell them apart,
    # so the one value a user reaches for was the one that could not be
    # expressed — on both platforms.
    for src <- [@ios_source, @android_source] do
      assert src =~ "throttle_configured"
    end

    assert @ios_source =~ "h->throttle_configured ? h->throttle_ms : default_throttle_ms"
    assert @ios_source =~ "h->throttle_configured ? h->delta_threshold : default_delta"
    # Android's rule is android/jni/event_throttle.zig, with its own `zig test`s.
    assert @android_source =~ "event_throttle.due(h, "
  end

  test "nothing between register_tap and the swap clobbers the throttle fields" do
    # The build-table lookup above is only safe because of an ordering that is
    # invisible at a glance: clear_taps zeroes the building table at the TOP of
    # the frame, register_tap writes only routing fields, and the swap loop
    # leaves the config alone. A reasonable-looking "zero the slot
    # before writing it" tidy-up in register_tap silently reverts MOB-134.
    register_body =
      @ios_source
      |> String.split("static ERL_NIF_TERM nif_register_tap(")
      |> Enum.at(1)
      |> String.split("\n}\n")
      |> Enum.at(0)

    refute register_body =~ "throttle_ms"
    refute register_body =~ "delta_threshold"
    refute register_body =~ "last_emit_ns"

    # …and the swap doesn't replace the new config with the last render's.
    # Bounded by the for-loop's own closing brace pair. A looser boundary runs
    # off the end of nif_set_root and swallows the rest of the file, which then
    # trivially contains "throttle".
    swap_body =
      @ios_source
      |> String.split("for (int slot = 0; slot < committed; slot++) {")
      |> Enum.at(1)
      |> String.split("\n        }\n    }")
      |> Enum.at(0)

    assert swap_body =~ "identity_start_generation"
    refute swap_body =~ "throttle"
    refute swap_body =~ "delta_threshold"
  end

  test "a render doesn't restart an unchanged handler's throttle" do
    # Each render builds a new table. When the slot there forgot its last event,
    # a screen that renders in response to one was never throttled.
    for field <- ~w(last_emit_ns last_x last_y seq) do
      assert @ios_source =~ "build[slot].#{field} = previous[slot].#{field};"
    end

    [_, set_root] = String.split(@android_source, "export fn nif_set_root(", parts: 2)

    assert set_root =~
             ~r/current\.identity_start_generation = prior\.identity_start_generation;\s+event_throttle\.inherit\(current, prior\);/
  end

  test "grown slots and reused slots agree on the leading/trailing default" do
    # clear_taps resets both to 1; a realloc'd tail is memset to 0. Without
    # matching them, a slot's default depends on whether it arrived by growth or
    # by reuse — dead while nothing reads them, and a bug nobody re-derives on
    # the day something does.
    assert @ios_source =~ "grown[i].leading = 1;"
    assert @ios_source =~ "grown[i].trailing = 1;"
    assert @android_source =~ "table[i].leading = 1;"
    assert @android_source =~ "table[i].trailing = 1;"
  end
end
