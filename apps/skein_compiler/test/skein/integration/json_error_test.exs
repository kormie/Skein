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
