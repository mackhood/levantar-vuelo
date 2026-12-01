defmodule LevantarVuelo.MetricsTest do
  use ExUnit.Case, async: false
  import Plug.Test

  alias LevantarVuelo.{Metrics, Router}

  @opts Router.init([])

  @vuelo %{
    id: "fl_metrics",
    airline: "Aerolineas Test",
    aircraft_type: "Airbus A320",
    origin: "EZE",
    destination: "MAD",
    departs_at: "2026-12-20T22:00:00Z",
    offer_ends_at: "2099-01-01T00:00:00Z",
    capacity: %{window: 1, aisle: 1, middle: 1}
  }

  setup do
    Metrics.reset()
    :ok
  end

  defp scrape do
    conn = conn(:get, "/metrics") |> Router.call(@opts)
    assert conn.status == 200
    assert ["text/plain" <> _] = Plug.Conn.get_resp_header(conn, "content-type")
    conn.resp_body
  end

  test "cuenta los pedidos por ruta normalizada, no por id" do
    for id <- ["a", "b", "c"], do: conn(:get, "/flights/no-existe-#{id}") |> Router.call(@opts)

    body = scrape()
    assert body =~ ~s(levantar_http_requests_total{method="GET",route="/flights/:id",status="404"} 3)
    refute body =~ "no-existe"
  end

  test "la latencia es un histograma acumulado con +Inf igual a la cantidad" do
    Metrics.observe(:http_request_duration, 0.02, route: "/x")
    Metrics.observe(:http_request_duration, 3.0, route: "/x")

    body = scrape()
    assert body =~ "# TYPE levantar_http_request_duration_seconds histogram"
    assert body =~ ~s(levantar_http_request_duration_seconds_bucket{route="/x",le="0.01"} 0)
    assert body =~ ~s(levantar_http_request_duration_seconds_bucket{route="/x",le="0.025"} 1)
    assert body =~ ~s(levantar_http_request_duration_seconds_bucket{route="/x",le="5"} 2)
    assert body =~ ~s(levantar_http_request_duration_seconds_bucket{route="/x",le="+Inf"} 2)
    assert body =~ ~s(levantar_http_request_duration_seconds_count{route="/x"} 2)
    assert body =~ ~s(levantar_http_request_duration_seconds_sum{route="/x"} 3.02)
  end

  test "no cuenta el scrape, los chequeos ni el laboratorio" do
    for path <- ["/metrics", "/health", "/ready", "/debug/cluster"], do: conn(:get, path) |> Router.call(@opts)

    refute scrape() =~ "levantar_http_requests_total"
  end

  test "el líder exporta su vuelo: ventas, término y operaciones" do
    assert (conn(:post, "/flights", @vuelo) |> Router.call(@opts)).status == 201

    reserva = %{reservation_id: "r1", user_id: "u1"}
    assert (conn(:post, "/flights/fl_metrics/reservations", reserva) |> Router.call(@opts)).status == 201

    asientos = %{seats: ["window", "aisle"]}
    assert (conn(:post, "/flights/fl_metrics/reservations/r1/seats", asientos) |> Router.call(@opts)).status == 200

    body = scrape()
    assert body =~ ~s(levantar_flight_seats_sold{flight_id="fl_metrics"} 2)
    assert body =~ ~s(levantar_flight_seats_capacity{flight_id="fl_metrics"} 3)
    assert body =~ ~r/levantar_raft_term\{flight_id="fl_metrics"\} \d+/
    assert body =~ ~r/levantar_flight_queue\{flight_id="fl_metrics"\} \d+/
    assert body =~ ~r/levantar_raft_members\{state="leader",membership="voter"\} \d+/
    assert body =~ ~s(levantar_flight_operations_total{op="reserve",result="ok"} 1)
    assert body =~ ~s(levantar_flight_operations_total{op="assign_seats",result="ok"} 1)
    assert body =~ ~s(levantar_node_info{site="principal"} 1)

    # Cada línea que no es comentario es "nombre{labels} número"
    for line <- String.split(body, "\n", trim: true), not String.starts_with?(line, "#") do
      assert line =~ ~r/^[a-z_]+(\{[^}]*\})? -?[0-9.e+-]+$/, "línea inválida: #{line}"
    end
  end

  test "si no están las tablas, contar no falla" do
    pid = Process.whereis(Metrics)
    ref = Process.monitor(pid)
    # Se cae y el supervisor lo vuelve a arrancar: mientras tanto, nada explota
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}

    assert Metrics.inc(:http_requests, route: "/x") == :ok
    assert Metrics.observe(:http_request_duration, 0.1, route: "/x") == :ok
  end
end
