defmodule Skein.Integration.JsonErrorTest do
  @moduledoc """
  `req.json[T]()` and `msg.json[T]()` give an `Err(JsonError)` if the JSON does not fit `T`.

  That is a record of the language, with `message` and `violations`: a handler can answer
  with it, and a wrong field of it does not compile. The runtime knows it too, and answers
  400 if a handler passes it on.
  """
  use ExUnit.Case, async: false

  alias Skein.Compiler
  alias Skein.Runtime.{EventStore, Handler, Memory, Store, Tool}

  @program """
  module Signup {
    capability http.in
    capability queue.consume("users")
    capability memory.kv("signup")
    capability store.table("refusals", Refusal)
    capability event.log
    capability tool.use(Signup.Explain)

    type User { name: String, age: Int }
    type Refusal { id: String @primary, why: JsonError, before: Option[JsonError] }

    tool Signup.Explain {
      input { why: JsonError }
      output { text: String, why: JsonError }
      implement { Ok({ text: first(why), why: why }) }
    }

    fn first(why: JsonError) -> String {
      match List.first(why.violations) { Some(text) -> text  None -> why.message }
    }

    fn grown_up(user: User) -> Result[User, JsonError] {
      match user.age >= 18 {
        true -> Ok(user)
        false -> Err(JsonError { message: "age: too young", violations: ["age: too young"] })
      }
    }

    handler http POST "/match" (req) -> {
      match req.json[User]() {
        Ok(user) -> respond.json(201, user)
        Err(why) -> respond.json(422, { error: why })
      }
    }
    handler http POST "/parts" (req) -> {
      match req.json[User]() {
        Ok(user) -> respond.json(201, user)
        Err(why) -> respond.json(422, [why.message, first(why)])
      }
    }
    handler http POST "/propagate" (req) -> { respond.json(201, req.json[User]()?) }
    handler http POST "/unwrap" (req) -> { respond.json(201, req.json[User]()!) }
    handler http POST "/own" (req) -> { respond.json(201, grown_up(req.json[User]()?)?) }
    handler http POST "/own-unwrap" (req) -> { respond.json(201, grown_up(req.json[User]()!)!) }
    handler http POST "/round" (req) -> {
      match req.json[User]() {
        Ok(user) -> respond.json(201, user)
        Err(why) -> {
          let _key = store.refusals.put(Refusal { id: "1", why: why, before: why })!
          let kept = store.refusals.get("1")!
          let told = tool.call(Signup.Explain, { why: kept.why })!
          event.log("refused", { why: why })
          respond.json(422, { same: kept.why == why, told: told, kept: kept })
        }
      }
    }
    handler queue "users" (msg) -> {
      match msg.json[User]() {
        Ok(user) -> memory.put("last", user.name)!
        Err(why) -> memory.put("last", why.message)!
      }
    }
  }
  """

  setup do
    Skein.TestPrograms.unload()
    Memory.clear_all()
    Store.clear_all()
    EventStore.clear()
    assert {:module, module} = Compiler.compile_string(@program)
    Tool.register_module(module)

    on_exit(fn ->
      Tool.clear_registry()
      Skein.TestPrograms.unload()
    end)

    %{module: module}
  end

  defp post(module, path, body) do
    {:ok, status, text, :json} = Handler.dispatch(module, :post, path, [], body)
    {status, Jason.decode!(text)}
  end

  @wrong ~s({"name": 1, "age": "36"})
  @violations ["age: expected integer", "name: expected string"]
  @error %{"message" => Enum.join(@violations, "; "), "violations" => @violations}

  test "a handler can answer with it, or with a part of it", %{module: module} do
    assert post(module, "/match", ~s({"name": "Ada", "age": 36})) ==
             {201, %{"name" => "Ada", "age" => 36}}

    assert post(module, "/match", @wrong) == {422, %{"error" => @error}}
    assert post(module, "/parts", @wrong) == {422, [@error["message"], hd(@violations)]}

    for {body, message} <- [
          {"no json", "request body is not valid JSON"},
          {"[1]", "request body must be a JSON object"}
        ] do
      assert post(module, "/match", body) ==
               {422, %{"error" => %{"message" => message, "violations" => [message]}}}
    end
  end

  test "passed on with '?' or '!' it is a 400, also one that the program made",
       %{module: module} do
    refused = fn violations ->
      {400, %{"error" => "validation_failed", "violations" => violations}}
    end

    for path <- ["/propagate", "/unwrap", "/own"] do
      assert post(module, path, @wrong) == refused.(@violations)
    end

    child = ~s({"name": "Ada", "age": 6})
    assert post(module, "/propagate", child) == {201, %{"name" => "Ada", "age" => 6}}
    assert post(module, "/own", child) == refused.(["age: too young"])
    assert post(module, "/own-unwrap", child) == refused.(["age: too young"])
  end

  test "it is a value like any other for a store, a tool and the event log", %{module: module} do
    assert post(module, "/round", @wrong) ==
             {422,
              %{
                "same" => true,
                "told" => %{"text" => hd(@violations), "why" => @error},
                "kept" => %{"id" => "1", "why" => @error, "before" => @error}
              }}

    assert [%{data: logged}] = EventStore.query(kind: :user_event, event: "refused")
    assert logged |> Jason.encode!() |> Jason.decode!() == %{"why" => @error}
  end

  test "a message has the same error", %{module: module} do
    module.__handler_7__(%{body: @wrong})
    caps = [%{kind: "memory.kv", params: ["signup"]}]
    assert Memory.get("signup", "last", caps) == {:ok, @error["message"]}
  end

  # The same error can come from the program, from a request, a model, a store or a tool
  describe "one that was read from JSON" do
    @reads """
    module Refusals {
      capability http.in
      capability model("example", "m")
      capability memory.kv("refusals")
      capability store.table("refusals", Refusal)
      capability tool.use(Refusals.Echo)

      type Refusal { id: String @primary, why: JsonError, before: Option[JsonError] }

      tool Refusals.Echo {
        input { why: JsonError }
        output { why: JsonError }
        implement { Ok({ why: why }) }
      }

      fn late() -> JsonError { JsonError { message: "late", violations: ["a: late"] } }
      fn reason(refusal: Refusal) -> JsonError { refusal.why }
      fn refuse(why: JsonError) -> Result[Int, JsonError] { Err(why) }
      fn ask() -> Refusal { llm.json[Refusal]("m", "Why?", "x")! }

      handler http POST "/same" (req) -> {
        let read = req.json[Refusal]()?
        let _key = store.refusals.put(read)!
        let kept = store.refusals.query({ why: late() })!
        respond.json(200, [
          read.why == late()
          List.contains([late()], read.why)
          List.map(kept, &reason) == [late()]
          Option.unwrap(read.before, read.why) == late()
          Option.is_some(read.before)
        ])
      }

      handler http POST "/whole" (req) -> { respond.json(200, req.json[JsonError]()? == late()) }
      handler http POST "/propagate" (req) -> {
        respond.json(200, refuse(req.json[Refusal]()?.why)?)
      }
      handler http POST "/unwrap" (req) -> {
        respond.json(200, refuse(req.json[Refusal]()?.why)!)
      }
      handler http POST "/tool" (req) -> {
        let echo = tool.call(Refusals.Echo, { why: memory.get("why")! })!
        respond.json(200, refuse(echo.why)?)
      }

      scenario "a model that refuses" {
        capability model("example", "m") {
          implement(req: LlmRequest) -> Result[LlmResponse, LlmError] {
            Ok(LlmResponse { text: "BODY" })
          }
        }
        expect { assert ask().why == late() }
      }

      test "fails" { assert [late()] == [] }
    }
    """

    @late %{"message" => "late", "violations" => ["a: late"]}
    @body Jason.encode!(%{"id" => "1", "why" => @late, "before" => @late})

    setup do
      source = String.replace(@reads, "BODY", String.replace(@body, "\"", "\\\""))
      assert {:module, module} = Compiler.compile_string(source)
      Tool.register_module(module)
      %{module: module}
    end

    test "is the same as one that the program made", %{module: module} do
      assert post(module, "/same", @body) == {200, [true, true, true, true, true]}
      assert post(module, "/whole", Jason.encode!(@late)) == {200, true}
      assert module.__test_0__() == :ok
    end

    test "is a 400 if a handler passes it on", %{module: module} do
      refused = {400, %{"error" => "validation_failed", "violations" => ["a: late"]}}
      assert post(module, "/propagate", @body) == refused
      assert post(module, "/unwrap", @body) == refused

      caps = [%{kind: "memory.kv", params: ["refusals"]}]
      {:ok, _} = Memory.put("refusals", "why", @late, @late, caps)
      assert post(module, "/tool", @body) == refused
    end

    test "has the two fields that the program knows in a failed assert", %{module: module} do
      error = assert_raise Skein.Runtime.AssertionError, fn -> module.__test_1__() end
      assert Exception.message(error) =~ ~s(left:  [%{message: "late", violations: ["a: late"]}])
    end
  end

  describe "the compiler" do
    defp errors(body, declarations \\ "") do
      source = """
      module M {
        capability http.in
        type User { name: String }
        #{declarations}
        handler http POST "/users" (req) -> {
          match req.json[User]() {
            Ok(user) -> respond.json(201, user)
            Err(why) -> #{body}
          }
        }
      }
      """

      {:ok, %{errors: errors}} = Compiler.check_string(source)
      errors
    end

    test "knows its fields" do
      assert errors("respond.json(400, why)") == []
      assert errors("respond.text(400, why.message)") == []
      assert errors(~s|respond.text(400, "${why.message}")|) == []

      assert [%{code: "E0020"} = error] = errors("respond.json(400, { error: why.nope })")
      assert error.message == "Type 'JsonError' has no field 'nope'"
      assert error.fix_hint == "Available fields: message, violations"

      # A status is what the handler chooses
      assert [%{code: "E0020"}] = errors("respond.json(why.status, why)")
      assert [%{code: "E0020"}] = errors("respond.json(400, why.message + 1)")
    end

    test "stops it where only a text will do" do
      assert [%{code: "E0020"} = error] = errors(~s|respond.text(400, "${why}")|)
      assert error.message =~ "Cannot interpolate a JsonError value"
    end

    test "keeps its name for it" do
      assert [%{code: "E0011"} = error] =
               errors("respond.json(400, why)", "type JsonError { text: String }")

      assert error.message =~ "'JsonError' has the name of a type of the language"
    end
  end
end
