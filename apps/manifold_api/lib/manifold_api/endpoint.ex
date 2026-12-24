defmodule ManifoldAPI.Endpoint do
  use Phoenix.Endpoint, otp_app: :manifold_api

  plug(Plug.RequestId)
  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])

  plug(Plug.Parsers,
    parsers: [:urlencoded, :multipart, {:json, length: 8_000_000}],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()
  )

  plug(Plug.MethodOverride)
  plug(Plug.Head)
  plug(ManifoldAPI.Router)
end
