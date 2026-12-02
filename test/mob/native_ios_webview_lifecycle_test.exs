# This source-contract test guards SwiftUI/WKWebView wiring that Elixir cannot
# execute; the lifecycle logic itself runs in test/native/webview_lifecycle_test.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.NativeIOSWebViewLifecycleTest do
  use ExUnit.Case, async: true

  alias Mob.Test.NativeSource

  @root Path.expand("../..", __DIR__)
  @source @root |> Path.join("ios/MobRootView.swift") |> File.read!() |> NativeSource.code_only()

  test "request identity owns the representable and initial policy is applied before loading" do
    assert @source =~ "MobWKWebView(request: request)"
    assert @source =~ ".id(request)"
    assert @source =~ "context.coordinator.lifecycle.apply"
    assert @source =~ "case let .load(url):"
    assert @source =~ "wv.load(URLRequest(url: url))"
  end

  test "dismantling detaches the bridge, load, delegates, scripts, and view" do
    assert @source =~ "static func dismantleUIView(_ wv: WKWebView, coordinator: Coordinator)"
    assert @source =~ "mob_webview_attach(wv, false)"
    assert @source =~ "wv.stopLoading()"
    assert @source =~ "wv.navigationDelegate = nil"
    assert @source =~ ~s|content.removeScriptMessageHandler(forName: "mob")|
    assert @source =~ "content.removeAllUserScripts()"
    assert @source =~ "wv.removeFromSuperview()"
  end
end
