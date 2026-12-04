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

  test "the completion claims the alert before closing it, and answers once it is closed" do
    claim = NativeSource.index_of(@complete, "[g_mob_open_alerts removeObjectForKey:key];")
    missing = NativeSource.index_of(@complete, "if (!open) return;")
    assert missing < claim

    assert @complete =~ "[ac dismissViewControllerAnimated:YES completion:deliver];"
    assert @complete =~ ~s|enif_make_atom(env, "mob_alert"), enif_make_int64(env, alertId)|
    assert @complete =~ "mob_send_window_message(sceneId, env, msg);"
  end
end
