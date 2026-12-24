defmodule Skein.Runtime.RequestTest do
  use ExUnit.Case, async: true

  alias Skein.Runtime.Request
  alias Skein.Runtime.ValidationError

  @user_schema %{
    "type" => "object",
    "properties" => %{
      "email" => %{"type" => "string"},
      "name" => %{"type" => "string"}
    },
    "required" => ["email", "name"]
  }

  # ------------------------------------------------------------------
  # json/2 — parse and validate request body
  # ------------------------------------------------------------------

  describe "json/2" do
    test "parses valid JSON body matching schema" do
      req = %{body: ~s({"email":"test@example.com","name":"Alice"})}

      assert {:ok, parsed} = Request.json(req, @user_schema)
      # The fields of the type have atom keys, as a record has.
      assert parsed.email == "test@example.com"
      assert parsed.name == "Alice"
    end

    test "returns a ValidationError for invalid JSON" do
      req = %{body: "not json at all"}

      assert {:error, %ValidationError{} = error} = Request.json(req, @user_schema)
      assert error.message =~ "JSON"
    end

    test "returns a ValidationError for empty body" do
      req = %{body: ""}

      assert {:error, %ValidationError{} = error} = Request.json(req, @user_schema)
      assert error.message =~ "JSON"
    end

    test "says what a message without a body needs, and not that its JSON is wrong" do
      order = %{email: "test@example.com", name: "Alice"}

      for message <- [order, %{"email" => "a"}, Jason.encode!(order), nil, 1] do
        assert {:error, %ValidationError{message: text}} = Request.json(message, @user_schema)
        assert text =~ "has no field 'body', which msg.json reads", inspect(message)
        refute text =~ "JSON"
      end

      # What the message says works, as a value and as a text
      for body <- [order, Jason.encode!(order)], key <- [:body, "body"] do
        assert {:ok, ^order} = Request.json(%{key => body}, @user_schema)
      end
    end

    test "returns a ValidationError naming the missing required field" do
      req = %{body: ~s({"email":"test@example.com"})}

      assert {:error, %ValidationError{violations: violations}} = Request.json(req, @user_schema)
      assert Enum.any?(violations, &(&1 =~ "name"))
    end

    test "returns a ValidationError when a field has the wrong type" do
      req = %{body: ~s({"email":"test@example.com","name":123})}

      assert {:error, %ValidationError{violations: violations}} = Request.json(req, @user_schema)
      assert Enum.any?(violations, &(&1 =~ "name"))
    end

    test "enforces @one_of / @min / @max constraints" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "status" => %{"type" => "string", "enum" => ["new", "paid", "shipped"]},
          "qty" => %{"type" => "integer", "minimum" => 1, "maximum" => 100}
        },
        "required" => ["status", "qty"]
      }

      assert {:ok, _} = Request.json(%{body: ~s({"status":"new","qty":5})}, schema)

      assert {:error, %ValidationError{violations: v1}} =
               Request.json(%{body: ~s({"status":"BOGUS","qty":5})}, schema)

      assert Enum.any?(v1, &(&1 =~ "status"))

      assert {:error, %ValidationError{violations: v2}} =
               Request.json(%{body: ~s({"status":"new","qty":9999})}, schema)

      assert Enum.any?(v2, &(&1 =~ "qty"))

      assert {:error, %ValidationError{violations: v3}} =
               Request.json(%{body: ~s({"status":"new","qty":0})}, schema)

      assert Enum.any?(v3, &(&1 =~ "qty"))
    end

    test "coerces Option fields to Some/None" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "note" => %{"type" => "string", "x-skein-optional" => true}
        },
        "required" => ["name"]
      }

      # Present optional value -> Some(v)
      assert {:ok, present} = Request.json(%{body: ~s({"name":"n1","note":"hello"})}, schema)
      assert present.note == {:some, "hello"}

      # Absent optional field -> None
      assert {:ok, absent} = Request.json(%{body: ~s({"name":"n2"})}, schema)
      assert absent.note == :none
    end

    test "accepts object without required list (all fields optional)" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "note" => %{"type" => "string"}
        }
      }

      req = %{body: ~s({})}
      assert {:ok, parsed} = Request.json(req, schema)
      assert parsed == %{}
    end

    test "accepts empty schema (no validation)" do
      req = %{body: ~s({"anything":"goes"})}

      assert {:ok, parsed} = Request.json(req, %{})
      assert parsed["anything"] == "goes"
    end

    test "validates integer type" do
      schema = %{
        "type" => "object",
        "properties" => %{"count" => %{"type" => "integer"}},
        "required" => ["count"]
      }

      req_ok = %{body: ~s({"count":42})}
      assert {:ok, _} = Request.json(req_ok, schema)

      req_bad = %{body: ~s({"count":"not a number"})}
      assert {:error, _} = Request.json(req_bad, schema)
    end

    test "validates boolean type" do
      schema = %{
        "type" => "object",
        "properties" => %{"active" => %{"type" => "boolean"}},
        "required" => ["active"]
      }

      req_ok = %{body: ~s({"active":true})}
      assert {:ok, _} = Request.json(req_ok, schema)

      req_bad = %{body: ~s({"active":"yes"})}
      assert {:error, _} = Request.json(req_bad, schema)
    end

    test "validates number type" do
      schema = %{
        "type" => "object",
        "properties" => %{"price" => %{"type" => "number"}},
        "required" => ["price"]
      }

      req_ok = %{body: ~s({"price":9.99})}
      assert {:ok, _} = Request.json(req_ok, schema)

      req_int_ok = %{body: ~s({"price":10})}
      assert {:ok, %{price: price}} = Request.json(req_int_ok, schema)
      assert price === 10.0

      req_bad = %{body: ~s({"price":"free"})}
      assert {:error, _} = Request.json(req_bad, schema)
    end

    test "validates array type" do
      schema = %{
        "type" => "object",
        "properties" => %{"tags" => %{"type" => "array", "items" => %{"type" => "string"}}},
        "required" => ["tags"]
      }

      req_ok = %{body: ~s({"tags":["a","b","c"]})}
      assert {:ok, _} = Request.json(req_ok, schema)

      req_bad = %{body: ~s({"tags":"not-array"})}
      assert {:error, _} = Request.json(req_bad, schema)
    end

    test "accepts a field that is not in the schema, and leaves it out" do
      req = %{body: ~s({"email":"test@example.com","name":"Alice","extra":"field"})}

      assert Request.json(req, @user_schema) ==
               {:ok, %{email: "test@example.com", name: "Alice"}}
    end

    test "atomizes nested declared fields like the llm.json path" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "user" => %{
            "type" => "object",
            "properties" => %{"name" => %{"type" => "string"}}
          }
        },
        "required" => ["user"]
      }

      req = %{body: ~s({"user":{"name":"Ada"}})}
      assert {:ok, parsed} = Request.json(req, schema)
      assert parsed.user.name == "Ada"
    end
  end
end
