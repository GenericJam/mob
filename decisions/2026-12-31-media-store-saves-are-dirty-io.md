# Saves to the Android media store run on a dirty IO scheduler
- Date: 2026-12-31
- Status: accepted

## Context

`Mob.Storage.Android.save_to_media_store/3` calls the NIF
`storage_save_to_media_store`, which was registered with `.flags = 0`. The NIF
calls `MobBridge.storage_save_to_media_store` over JNI, and that function
inserted the MediaStore row, copied the whole file and sent the reply before it
returned. With Android's default argv (`-S 1:1`) every process in the app stood
still for the length of the copy.

mob_new's template now queues the copy on a thread of its own, so the call only
opens the file. But `MobBridge.kt` belongs to the app: it is generated once, and
updating mob does not change it.

## Decision

Two halves:

- mob_new: a single-thread executor in `MobBridge.kt` runs the saves. One
  thread, because replies must keep the order of the calls. The file is opened
  before the call returns, so an app that deletes it straight after the call,
  which worked while the copy was synchronous, still saves it. One that
  rewrites the file before the result arrives does not get that protection.
  Each waiting save holds a descriptor, so at most 64 wait with their file
  open; a call beyond that waits until the oldest save is done, as every call
  did before. Rejecting it instead would fail a loop that saves a few hundred
  photos; opening later would break the delete-after-call promise. Android 9
  is answered before the file is opened.
- mob: the Android NIF is `ERL_NIF_DIRTY_JOB_IO_BOUND`, for apps whose bridge
  still copies inside the call. iOS's is a stub that returns
  `{:error, :not_supported}` and stays on a normal scheduler.

The rule of `2026-09-05-input-nifs-are-dirty-io.md`, that a NIF which returns
promptly is not dirty, is not broken by this: whether this one does depends on
the app's bridge, which mob can't see.

## Consequences

- With an older bridge the calling process still waits for the copy, and so
  does everything else that needs the one dirty IO scheduler (`-SDio 1`): file
  IO, mounting a screen (it reads `safe_area`) and system back (the router asks
  `webview_can_go_back`). Screens already open keep handling events and
  rendering, unless they do one of those things.
- With a newer bridge each save pays for one hop to the dirty scheduler, and
  can wait there behind another dirty IO job. It waits for a copy only when
  64 saves are already waiting.
- The results are unchanged: `{:storage, :saved_to_library, path}` or
  `{:storage, :error, reason}`. The docs promised Apple's four-element error;
  they were corrected rather than the message, which apps already match.
