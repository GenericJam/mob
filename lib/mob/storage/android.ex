defmodule Mob.Storage.Android do
  @moduledoc """
  Android-specific storage locations and MediaStore integration.

  ## External files directory

  `external_files_dir/1` returns the app's scoped directory on external
  storage (`getExternalFilesDir`). This is visible to the user via a file
  manager or USB, but scoped to the app — no `WRITE_EXTERNAL_STORAGE`
  permission required. Returns `nil` if external storage is unavailable.

  Common type atoms: `:documents`, `:pictures`, `:movies`, `:music`,
  `:downloads`, `:dcim`. Maps to `Environment.DIRECTORY_*` constants.

  ## MediaStore

  `save_to_media_store/3` inserts a file into the Android media library
  so it appears in the Gallery, Music, or Files app. It is asynchronous —
  the result arrives in the calling screen's `handle_info`:

      handle_info({:storage, :saved_to_library, path}, socket)
      handle_info({:storage, :error, reason}, socket)

  `reason` is `:save_failed` (the file can't be read, or the media library
  refused it) or `:no_context` (Android had no app context to save with).
  Note that the error has three elements, where
  `Mob.Storage.Apple.save_to_photo_library/2` sends four:
  `{:storage, :error, :save_to_library, reason}`. An app that saves on both
  platforms matches both.

  Saves run one at a time and their results arrive in the order of the calls. A
  long video takes a while to copy: don't write to the file until its result
  has arrived.

  Saving needs Android 10 (API 29) or later, and no permission there. On
  Android 9 the result is `{:storage, :error, :save_failed}`.
  """

  @doc """
  Return the app's scoped external storage directory for `type`.

  Returns `nil` if external storage is not available on this device.
  """
  @spec external_files_dir(atom()) :: String.t() | nil
  def external_files_dir(type \\ :documents) do
    case :mob_nif.storage_external_files_dir(type) do
      nil -> nil
      path -> IO.iodata_to_binary(path)
    end
  end

  @doc """
  Save a file to the MediaStore so it appears in the system Gallery,
  Music, or Files app.

  `type` is `:image`, `:video`, or `:audio`. Defaults to `:auto`, which
  infers the type from the file extension.

  The result arrives as a message (see "MediaStore" above). The call returns
  before the file is copied, unless 64 saves are already waiting (each holds its
  file open): then it waits until the oldest is done. In an app whose
  `MobBridge.kt` comes from a mob_new template older than 0.7.2 and has no
  `mediaStoreSaves`, the calling process always waits for the copy, and so do
  file IO, opening a screen and system back.

  Android only: on iOS nothing is saved and no message is sent.
  """
  @spec save_to_media_store(Mob.Socket.t(), String.t(), atom()) :: Mob.Socket.t()
  def save_to_media_store(socket, path, type \\ :auto) do
    :mob_nif.storage_save_to_media_store(path, type)
    socket
  end
end
