Application.put_env(:lookback, TestApp.Endpoint,
  url: [host: "localhost"],
  secret_key_base: String.duplicate("a", 64),
  live_view: [signing_salt: "lookback-test"],
  render_errors: [formats: [html: TestApp.ErrorHTML]],
  server: false
)

Application.put_env(:phoenix, :json_library, Jason)

{:ok, _} = TestApp.Endpoint.start_link()

Logger.configure(level: :warning)
# Started only by the tests that need it.
Application.stop(:os_mon)
# A page load builds several payloads; on a busy CI runner that can take
# longer than the default 100 ms wait for a push.
ExUnit.start(exclude: [:perf, :browser, :slow], assert_receive_timeout: 1_000)
