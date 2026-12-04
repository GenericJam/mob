# This source-contract test guards UIKit behavior that Elixir cannot execute.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.NativeAlertActionTest do
  use ExUnit.Case, async: true

  alias Mob.Test.NativeSource

  @source Path.expand("../../ios/mob_nif.m", __DIR__) |> File.read!()

  @alerts NativeSource.region(@source, "// ── Open alerts (MOB-610)", "// ── NIF: toast_show/2")
          |> NativeSource.code_only(:objc)
          |> String.replace(~r/\s+/, " ")

  @complete NativeSource.region(
              @alerts,
              "static void mob_alert_complete(",
              "@implementation MobOpenAlert"
            )

  # MOB-610: a tap, Mob.Test.answer_alert/2 (alert_answer), a closing screen
  # (alert_dismiss) and an iPad popover tapped outside must all race through
  # one claim, or an alert can be answered twice.
  test "every way an iOS alert closes goes through the one completion" do
    assert @alerts =~ "handler:^(UIAlertAction *_) { mob_alert_complete(alertId, action); }"
    assert @alerts =~ "mob_alert_complete(alertId, open.actions[(NSUInteger)index]);"
    assert @alerts =~ "mob_alert_complete(alertId, nil);"

    assert @alerts =~
             "- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController " <>
               "{ mob_alert_complete(self.alertId, @\"dismiss\"); }"

    assert @alerts =~ "ac.popoverPresentationController.delegate = open;"
  end

  test "the completion claims the alert, takes it down, then answers its screen" do
    claim = NativeSource.index_of(@complete, "[g_mob_open_alerts removeObjectForKey:key];")
    missing = NativeSource.index_of(@complete, "if (!open) return;")
    take_down = NativeSource.index_of(@complete, "mob_alert_take_down(open.controller, ^{")

    send =
      NativeSource.index_of(@complete, ~s|enif_send(NULL, &owner, env, message("mob_alert"))|)

    assert missing < claim and claim < take_down and take_down < send

    # An owner that has stopped since: the window's router gets the fallback
    # envelope, which it holds for a screen that is still restarting.
    assert @complete =~
             ~s|if (!open.hasOwner \|\| !enif_send(NULL, &owner, env, message("mob_alert"))) { | <>
               ~s|enif_clear_env(env); mob_send_window_message(open.sceneId, env, message("mob_alert_fallback")); }|
  end

  test "Android falls back to :mob_screen's fallback envelope when the owning screen has stopped" do
    deliver =
      NativeSource.region(
        File.read!(Path.expand("../../android/jni/mob_nif.zig", __DIR__)),
        "pub export fn mob_deliver_alert_answer(",
        "fn sendAlertAnswer("
      )
      |> String.replace(~r/\s+/, " ")

    owner_first =
      NativeSource.index_of(
        deliver,
        ~s|if (sendAlertAnswer(&owner, "mob_alert", id, action)) return;|
      )

    fallback = NativeSource.index_of(deliver, ~s|erts.atom(env, "mob_screen")|)
    assert owner_first < fallback
    assert deliver =~ ~s|sendAlertAnswer(&pid, "mob_alert_fallback", id, action);|
  end

  # An alert still animating in drops a dismiss request, and its completion
  # with it. The coordinator's completion can run even when
  # animateAlongsideTransition returns NO, so the retry and the completion
  # can both arrive: taking it down must happen once.
  test "taking an alert down waits out its presentation, once" do
    wait =
      NativeSource.region(
        @alerts,
        "static void mob_alert_after_presented(",
        "static void mob_alert_take_down("
      )

    take_down =
      NativeSource.region(
        @alerts,
        "static void mob_alert_take_down(",
        "static void mob_alert_complete("
      )

    assert wait =~
             "completion:^(id<UIViewControllerTransitionCoordinatorContext> _) { mob_alert_after_presented(ac, next); }];"

    # On NO: retry on the next run loop turn, never dismiss in the same turn.
    assert wait =~
             "if (!waits) dispatch_async(dispatch_get_main_queue(), ^{ mob_alert_after_presented(ac, next); });"

    refute wait =~ "dismissViewControllerAnimated"

    assert take_down =~ "__block BOOL taken = NO;"
    gate = NativeSource.index_of(take_down, "if (taken) return; taken = YES;")

    dismiss =
      NativeSource.index_of(take_down, "[ac dismissViewControllerAnimated:YES completion:then];")

    assert gate < dismiss
  end

  test "an alert that can't be shown closes at once, unanswered" do
    assert @alerts =~
             "if (![buttons isKindOfClass:[NSArray class]] || !vc) { mob_alert_complete(alertId, nil); return; }"
  end
end
