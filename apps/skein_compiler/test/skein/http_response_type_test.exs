defmodule Skein.HttpResponseTypeTest do
  @moduledoc """
  What `http.*` gives is an `HttpResponse`: its status is an `Int` and its headers are texts.
  Only what is in the body has no type.
  """
  use ExUnit.Case, async: true

  alias Skein.Compiler
  alias Skein.Runtime.CapabilityStack

  @calls [
    ~s|http.get(url)|,
    ~s|http.post(url, { a: 1 })|,
    ~s|http.put(url, { a: 1 })|,
    ~s|http.patch(url, { a: 1 })|,
    ~s|http.delete(url)|
  ]

  defp source(type, body) do
    """
    module Health {
      capability http.out("api.example.com")
      type Page { status: Int, title: String }
      fn status(response: HttpResponse) -> Int { response.status }
      fn f(url: String) -> #{type} { #{body} }
    }
    """
  end

  defp errors(type, body) do
    {:ok, %{errors: errors}} = Compiler.check_string(source(type, body))
    errors
  end

  # What the function gives if the server answers with this status and body
  defp run(type, body, status, answer) do
    assert {:module, module} = Compiler.compile_string(source(type, body))
    headers = %{"X-Page" => "2"}
    provider = fn _request -> {:ok, %{status: status, body: answer, headers: headers}} end
    envelope = %{tool: "T", providers: %{"http.out" => provider}, nested: %{}}
    CapabilityStack.with_envelope(envelope, fn -> module.f("https://api.example.com/") end)
  end

  test "a field that a response does not have is an error, with the one that was meant" do
    for call <- @calls do
      assert [error] = errors("Bool", "let r = #{call}!  r.status_code == 200")
      assert error.code == "E0020"
      assert error.message == "Type 'HttpResponse' has no field 'status_code'"
      assert error.fix_hint == "Available fields: status, body, headers"
      assert error.fix_code == "status"
    end
  end

  test "the status is an Int, and the headers are a Map of texts" do
    for call <- @calls do
      assert [%{code: "E0020", message: message}] = errors("String", "#{call}!.status")
      assert message =~ "expected String, got Int"

      assert [%{code: "E0020"}] = errors("Bool", ~s|#{call}!.status == "200"|)

      assert [%{message: message}] = errors("Option[Int]", ~s|Map.get(#{call}!.headers, "x")|)
      assert message =~ "expected Option[Int], got Option[String]"
    end
  end

  test "a response is no text, no list and no other record" do
    for type <- ["String", "Int", "List[Int]", "Page", "Option[HttpResponse]"], call <- @calls do
      assert [%{code: "E0020", message: message}] = errors(type, "#{call}!")
      assert message =~ "expected #{type}, got HttpResponse"

      assert [%{code: "E0020"}] = errors("Result[#{type}, HttpError]", call)
    end
  end

  test "what is in the body has no type, at any depth" do
    page = %{"status" => 7, "title" => "t", "tags" => ["a"]}

    for {type, body, answer, expected} <- [
          {"String", "http.get(url)!.body", "fine", "fine"},
          {"String", "http.get(url)!.body.title", page, "t"},
          {"Int", "http.get(url)!.body.status + 1", page, 8},
          {"List[String]", "http.get(url)!.body.tags", page, ["a"]},
          {"Option[String]", ~s|Map.get(http.get(url)!.body, "title")|, page, {:some, "t"}},
          {"Page", "let b = http.get(url)!.body  Page { status: b.status, title: b.title }", page,
           %{status: 7, title: "t"}}
        ],
        do: assert(run(type, body, 200, answer) === expected)
  end

  test "a program can name the response, and use the parts that have a type" do
    for {type, body, expected} <- [
          {"Int", "http.get(url)!.status", 201},
          {"String", ~s|let s = http.get(url)!.status  "got ${s}"|, "got 201"},
          {"Bool", "match http.get(url) { Ok(r) -> r.status == 201 Err(_) -> false }", true},
          {"Bool", "match http.get(url) { Ok(r) if r.status > 200 -> true _ -> false }", true},
          {"Option[String]", ~s|Map.get(http.get(url)!.headers, "x-page")|, {:some, "2"}},
          {"Result[HttpResponse, HttpError]", "http.get(url)",
           {:ok, %{status: 201, body: "b", headers: %{"x-page" => "2"}}}},
          {"HttpResponse", "http.get(url)!",
           %{status: 201, body: "b", headers: %{"x-page" => "2"}}},
          {"Json", "http.get(url)!", %{status: 201, body: "b", headers: %{"x-page" => "2"}}},
          {"List[Int]", "[http.get(url)!, http.get(url)!] |> List.map(&status)", [201, 201]}
        ] do
      assert run(type, body, 201, "b") === expected
    end
  end
end
