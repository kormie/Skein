defmodule Skein.Runtime.JsonSchemaTest do
  @moduledoc """
  `validate/2` enforces every feature that the derived schemas use: nested objects and
  arrays, `required`, `enum`, `minimum`/`maximum`, `uniqueItems`, `format`, `oneOf` and
  `additionalProperties`. `decode/2` checks JSON and turns it into a program value, and
  `encode/2` is the way back. `req.json[T]`, `llm.json[T]`, tools and request bodies all
  go through them.
  """
  # Not async: a variant of unknown type is looked up in every loaded program.
  use ExUnit.Case, async: false

  alias Skein.Runtime.JsonSchema
  alias Skein.Runtime.Tool

  @user_schema %{
    "type" => "object",
    "properties" => %{
      "name" => %{"type" => "string"},
      "age" => %{"type" => "integer", "minimum" => 0, "maximum" => 150},
      "email" => %{"type" => "string", "format" => "email"},
      "id" => %{"type" => "string", "format" => "uuid"},
      "tags" => %{"type" => "array", "items" => %{"type" => "string"}},
      "scores" => %{"type" => "array", "uniqueItems" => true, "items" => %{"type" => "integer"}},
      "address" => %{
        "type" => "object",
        "properties" => %{
          "city" => %{"type" => "string"},
          "zip" => %{"type" => "string"}
        },
        "required" => ["city"]
      },
      "nickname" => %{"type" => "string", "x-skein-optional" => true},
      "role" => %{"type" => "string", "enum" => ["admin", "user"]}
    },
    "required" => ["name", "age"]
  }

  defp valid_user do
    %{
      "name" => "Ada",
      "age" => 36,
      "email" => "ada@example.com",
      "id" => "00000000-0000-4000-8000-000000000001",
      "tags" => ["math", "computing"],
      "scores" => [1, 2, 3],
      "address" => %{"city" => "London", "zip" => "N1"},
      "role" => "admin"
    }
  end

  describe "validate/2" do
    test "a fully valid nested value passes" do
      assert :ok = JsonSchema.validate(valid_user(), @user_schema)
    end

    test "an empty schema is permissive (Json)" do
      assert :ok = JsonSchema.validate(%{"anything" => [1, "two"]}, %{})
    end

    test "missing required fields are reported by name" do
      assert {:error, violations} = JsonSchema.validate(%{"age" => 1}, @user_schema)
      assert Enum.any?(violations, &(&1 =~ "name"))
    end

    test "top-level type mismatches are reported" do
      assert {:error, [violation]} =
               JsonSchema.validate(valid_user() |> Map.put("age", "old"), @user_schema)

      assert violation =~ "age"
      assert violation =~ "integer"
    end

    test "NESTED object violations are reported with their path" do
      value = put_in(valid_user(), ["address", "city"], 42)
      assert {:error, [violation]} = JsonSchema.validate(value, @user_schema)
      assert violation =~ "address.city"
    end

    test "a nested object missing ITS required field is caught" do
      value = Map.put(valid_user(), "address", %{"zip" => "N1"})
      assert {:error, [violation]} = JsonSchema.validate(value, @user_schema)
      assert violation =~ "address"
      assert violation =~ "city"
    end

    test "array element types are enforced" do
      value = Map.put(valid_user(), "tags", ["ok", 42])
      assert {:error, [violation]} = JsonSchema.validate(value, @user_schema)
      assert violation =~ "tags[1]"
    end

    test "uniqueItems is enforced" do
      value = Map.put(valid_user(), "scores", [1, 2, 1])
      assert {:error, [violation]} = JsonSchema.validate(value, @user_schema)
      assert violation =~ "scores"
      assert violation =~ "unique"
    end

    test "uuid format is enforced" do
      value = Map.put(valid_user(), "id", "not-a-uuid")
      assert {:error, [violation]} = JsonSchema.validate(value, @user_schema)
      assert violation =~ "id"
      assert violation =~ "uuid"
    end

    test "email format is enforced" do
      value = Map.put(valid_user(), "email", "not-an-email")
      assert {:error, [violation]} = JsonSchema.validate(value, @user_schema)
      assert violation =~ "email"
    end

    test "date-time format is enforced" do
      schema = %{
        "type" => "object",
        "properties" => %{"at" => %{"type" => "string", "format" => "date-time"}}
      }

      assert :ok = JsonSchema.validate(%{"at" => "2026-07-02T12:00:00Z"}, schema)
      assert {:error, [violation]} = JsonSchema.validate(%{"at" => "yesterday"}, schema)
      assert violation =~ "date-time"
    end

    test "enum constraints are enforced" do
      value = Map.put(valid_user(), "role", "root")
      assert {:error, [violation]} = JsonSchema.validate(value, @user_schema)
      assert violation =~ "role"
    end

    test "minimum/maximum are enforced" do
      assert {:error, [v1]} = JsonSchema.validate(Map.put(valid_user(), "age", -1), @user_schema)
      assert v1 =~ ">="
      assert {:error, [v2]} = JsonSchema.validate(Map.put(valid_user(), "age", 200), @user_schema)
      assert v2 =~ "<="
    end

    test "absent optional fields pass; present ones validate their inner schema" do
      assert :ok = JsonSchema.validate(valid_user(), @user_schema)
      assert :ok = JsonSchema.validate(Map.put(valid_user(), "nickname", "A"), @user_schema)

      assert {:error, [violation]} =
               JsonSchema.validate(Map.put(valid_user(), "nickname", 42), @user_schema)

      assert violation =~ "nickname"
    end

    test "already-tagged Option values validate their inner value" do
      assert :ok =
               JsonSchema.validate(Map.put(valid_user(), "nickname", {:some, "A"}), @user_schema)

      assert :ok = JsonSchema.validate(Map.put(valid_user(), "nickname", :none), @user_schema)

      assert {:error, [violation]} =
               JsonSchema.validate(Map.put(valid_user(), "nickname", {:some, 42}), @user_schema)

      assert violation =~ "nickname"
    end

    test "atom-keyed maps validate like string-keyed ones (internal round trips)" do
      assert :ok = JsonSchema.validate(%{name: "Ada", age: 36}, @user_schema)
      assert {:error, _} = JsonSchema.validate(%{name: "Ada"}, @user_schema)
    end

    test "additionalProperties (Map[K, V]) validates every value recursively" do
      schema = %{
        "type" => "object",
        "additionalProperties" => %{"type" => "integer"}
      }

      assert :ok = JsonSchema.validate(%{"a" => 1, "b" => 2}, schema)
      assert {:error, [violation]} = JsonSchema.validate(%{"a" => 1, "b" => "x"}, schema)
      assert violation =~ "b"
    end

    test "a key is read as its type, in JSON form and in program form" do
      integer = %{"type" => "string", "x-skein-key" => "integer"}
      boolean = %{"type" => "string", "x-skein-key" => "boolean"}
      duration = %{"type" => "string", "format" => "duration"}
      uuid = %{"type" => "string", "format" => "uuid"}
      instant = %{"type" => "string", "format" => "date-time"}

      for {names, json, value} <- [
            {uuid, %{"550E8400-E29B-41D4-A716-446655440000" => "a"},
             %{"550e8400-e29b-41d4-a716-446655440000" => "a"}},
            {instant, %{"2026-07-02T14:00:00+02:00" => "a"}, %{"2026-07-02T12:00:00Z" => "a"}},
            {integer, %{"1" => "a", "-20" => "b"}, %{1 => "a", -20 => "b"}},
            {boolean, %{"true" => "a", "false" => "b"}, %{true => "a", false => "b"}},
            {duration, %{"PT1M" => "a", "PT5S" => "b"}, %{60 => "a", 5 => "b"}}
          ] do
        schema = %{
          "type" => "object",
          "additionalProperties" => %{"type" => "string"},
          "propertyNames" => names
        }

        assert JsonSchema.decode(json, schema) == {:ok, value}
        assert JsonSchema.conform(value, schema) == {:ok, value}
        assert JsonSchema.conform(json, schema) == {:ok, value}

        assert {:error, ["key \"x\": expected " <> _]} =
                 JsonSchema.decode(%{"x" => "a"}, schema)
      end
    end

    test "a Uuid and an Instant have the text that their parse function gives" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string", "format" => "uuid"},
          "at" => %{"type" => "string", "format" => "date-time"},
          "text" => %{"type" => "string"}
        }
      }

      for {id, at} <- [
            {"550E8400-E29B-41D4-A716-446655440000", "2026-07-02T14:00:00.5+02:00"},
            {"550e8400-e29b-41d4-a716-446655440000", "2026-07-02T12:00:00.5Z"}
          ],
          read <- [&JsonSchema.decode/2, &JsonSchema.conform/2] do
        assert read.(%{"id" => id, "at" => at, "text" => id}, schema) ==
                 {:ok,
                  %{
                    id: "550e8400-e29b-41d4-a716-446655440000",
                    at: "2026-07-02T12:00:00.5Z",
                    text: id
                  }}
      end
    end

    test "oneOf accepts a matching branch and rejects a value matching none" do
      schema = %{
        "oneOf" => [
          %{
            "type" => "object",
            "properties" => %{"type" => %{"const" => "a"}, "n" => %{"type" => "integer"}},
            "required" => ["n"]
          },
          %{
            "type" => "object",
            "properties" => %{"type" => %{"const" => "b"}, "s" => %{"type" => "string"}},
            "required" => ["s"]
          }
        ]
      }

      assert :ok = JsonSchema.validate(%{"type" => "a", "n" => 1}, schema)
      assert :ok = JsonSchema.validate(%{"type" => "b", "s" => "x"}, schema)
      assert {:error, [violation]} = JsonSchema.validate(%{"type" => "a", "s" => "x"}, schema)
      assert violation =~ "oneOf" or violation =~ "n"
    end

    test "multiple violations are all reported" do
      value =
        valid_user()
        |> Map.put("age", "old")
        |> Map.put("role", "root")
        |> Map.put("tags", [1])

      assert {:error, violations} = JsonSchema.validate(value, @user_schema)
      assert length(violations) == 3
    end
  end

  # The largest number that a Float can hold, as an integer
  @largest_float trunc(1.7976931348623157e308)

  describe "a Float" do
    @price %{"type" => "number"}

    test "is a float if JSON has a whole number" do
      for {read, from} <- [decode: 5, conform: 5, conform: 5.0] do
        assert {:ok, price} = apply(JsonSchema, read, [from, @price])
        assert price === 5.0
      end

      assert {:ok, prices} =
               JsonSchema.decode([1, 2.5, nil], %{
                 "type" => "array",
                 "items" => %{
                   "anyOf" => [@price, %{"type" => "null"}],
                   "x-skein-optional" => true
                 }
               })

      assert prices === [{:some, 1.0}, {:some, 2.5}, :none]
    end

    test "has a largest value, and a number beyond it is a violation" do
      for number <- [@largest_float, -@largest_float] do
        assert {:ok, price} = JsonSchema.decode(number, @price)
        assert is_float(price)
        assert trunc(price) == number
      end

      schema = %{"type" => "object", "properties" => %{"price" => @price}}

      for number <- [@largest_float + 1, -@largest_float - 1, Integer.pow(10, 400)],
          read <- [:decode, :conform, :validate] do
        assert apply(JsonSchema, read, [%{"price" => number}, schema]) ==
                 {:error, ["price: out of range for a Float"]}
      end
    end

    test "is the only type that turns an integer into a float" do
      for schema <- [%{}, %{"type" => "integer"}] do
        assert {:ok, number} = JsonSchema.decode(5, schema)
        assert number === 5
      end
    end
  end

  describe "a field that the type does not have" do
    @item %{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string"},
        "data" => %{},
        "counts" => %{"type" => "object", "additionalProperties" => %{"type" => "integer"}}
      },
      "required" => ["name"]
    }

    test "is left out, and is not an error" do
      json = %{"name" => "Ada", "is_admin" => true, "__struct__" => "File"}

      assert JsonSchema.decode(json, @item) == {:ok, %{name: "Ada"}}
      assert JsonSchema.conform(json, @item) == {:ok, %{name: "Ada"}}
      assert JsonSchema.conform(%{name: "Ada", is_admin: true}, @item) == {:ok, %{name: "Ada"}}
    end

    test "stays in a Json and in a Map, which have no declared fields" do
      data = %{"is_admin" => true, "nested" => %{"name" => 1}}
      json = %{"name" => "Ada", "data" => data, "counts" => %{"is_admin" => 1}}

      assert JsonSchema.decode(json, @item) ==
               {:ok, %{name: "Ada", data: data, counts: %{"is_admin" => 1}}}
    end
  end

  describe "decode/2" do
    test "validates then atomizes in one step" do
      assert {:ok, decoded} = JsonSchema.decode(valid_user(), @user_schema)
      assert decoded.name == "Ada"
      assert decoded.address.city == "London"
      # absent optional field is injected as :none
      assert decoded.nickname == :none
    end

    test "returns the violations instead of decoding an invalid value" do
      assert {:error, violations} = JsonSchema.decode(%{"age" => "old"}, @user_schema)
      assert is_list(violations) and violations != []
    end
  end

  # What another test left loaded must not be found here. Agents may stay. Their
  # phases are not used below, and one test needs its agents until the end.
  setup do
    for {module, _file} <- :code.all_loaded(),
        String.starts_with?(Atom.to_string(module), "Elixir.Skein.User."),
        do: unload(module)

    Process.register(self(), __MODULE__)
    :ok
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
  end

  # Stands in for a compiled program, which lists its enums like this. Tells the
  # test each time it is asked for them.
  defp load_program(name, enums) do
    module = Module.concat([Skein, User, name])

    body =
      quote do
        def __enums__ do
          send(unquote(__MODULE__), :asked)
          unquote(Macro.escape(enums))
        end
      end

    Module.create(module, body, Macro.Env.location(__ENV__))
    on_exit(fn -> unload(module) end)
  end

  describe "encode/2" do
    @status %{
      "oneOf" => [
        %{
          "type" => "object",
          "properties" => %{"type" => %{"const" => "InReview"}},
          "required" => ["type"]
        },
        %{
          "type" => "object",
          "properties" => %{
            "type" => %{"const" => "Closed"},
            "reason" => %{"type" => "string"},
            "wait" => %{"type" => "string", "format" => "duration"}
          },
          "required" => ["type", "reason", "wait"]
        }
      ],
      "x-skein-variants" => %{
        "InReview" => ["in_review"],
        "Closed" => ["closed", "reason", "wait"]
      }
    }

    @plain %{
      "type" => "string",
      "enum" => ["InReview", "Open"],
      "x-skein-variants" => %{"InReview" => ["in_review"], "Open" => ["open"]}
    }

    test "writes a variant under its own name" do
      assert JsonSchema.encode(:in_review, @plain) == "InReview"
      assert JsonSchema.encode(:in_review, @status) == %{"type" => "InReview"}

      assert JsonSchema.encode({:closed, "late", 90}, @status) ==
               %{"type" => "Closed", "reason" => "late", "wait" => "PT90S"}
    end

    test "None is left out of an object, and null in a list" do
      optional = Map.put(@plain, "x-skein-optional", true)
      record = %{"type" => "object", "properties" => %{"status" => optional}}

      assert JsonSchema.encode(%{status: :none}, record) == %{}
      assert JsonSchema.encode(%{status: {:some, :open}}, record) == %{status: "Open"}

      items = %{"anyOf" => [@plain, %{"type" => "null"}], "x-skein-optional" => true}

      assert JsonSchema.encode([:none, {:some, :open}], %{"type" => "array", "items" => items}) ==
               [nil, "Open"]
    end

    test "a variant called None is written, even where its enum refers to itself" do
      chain = %{
        "oneOf" => [
          %{
            "type" => "object",
            "properties" => %{"type" => %{"const" => "None"}},
            "required" => ["type"]
          },
          %{
            "type" => "object",
            "properties" => %{
              "type" => %{"const" => "Link"},
              "next" => %{"$ref" => "#/$defs/Chain"}
            },
            "required" => ["type", "next"]
          }
        ],
        "x-skein-variants" => %{"None" => ["none"], "Link" => ["link", "next"]}
      }

      assert JsonSchema.encode({:link, :none}, Map.put(chain, "$defs", %{"Chain" => chain})) ==
               %{"type" => "Link", "next" => %{"type" => "None"}}
    end

    test "Options of unknown type are unwrapped at any depth" do
      value = %{
        users: [%{name: "ada", nickname: {:some, "Bob"}}, %{name: "gus", nickname: :none}],
        meta: %{tag: {:some, %{inner: :none}}}
      }

      assert JsonSchema.encode(value) == %{
               users: [%{name: "ada", nickname: "Bob"}, %{name: "gus"}],
               meta: %{tag: %{}}
             }

      assert JsonSchema.encode({:some, "Bob"}) == "Bob"
      assert JsonSchema.encode(:none) == nil
    end

    test "a Result has the same form everywhere" do
      assert JsonSchema.encode({:ok, 1}) == %{"type" => "Ok", "value" => 1}
      assert JsonSchema.encode({:error, "no"}) == %{"type" => "Err", "error" => "no"}
    end

    test "data that is JSON already is left alone" do
      for value <- ["s", 42, 1.5, true, nil, [1, 2], %{"a" => [%{"b" => nil}]}] do
        assert JsonSchema.encode(value) == value
      end
    end

    test "a variant of unknown type is looked up in the loaded programs" do
      load_program(Shop, %{"Plain" => @plain})

      assert JsonSchema.encode(%{s: :open, d: {:some, :in_review}}) == %{s: "Open", d: "InReview"}
    end

    test "the loaded programs are asked once, and only when it is needed" do
      load_program(Shop, %{"Plain" => @plain})

      assert JsonSchema.encode(List.duplicate(%{s: :open}, 100)) ==
               List.duplicate(%{s: "Open"}, 100)

      assert_received :asked
      refute_received :asked

      assert JsonSchema.encode([:open, 1], %{"type" => "array", "items" => @plain}) == ["Open", 1]
      refute_received :asked
    end

    test "a definition that the enums share is found" do
      chain = %{
        "oneOf" => [
          %{
            "type" => "object",
            "properties" => %{"type" => %{"const" => "End"}},
            "required" => ["type"]
          },
          %{
            "type" => "object",
            "properties" => %{
              "type" => %{"const" => "Link"},
              "next" => %{"$ref" => "#/$defs/Chain"}
            },
            "required" => ["type", "next"]
          }
        ],
        "x-skein-variants" => %{"End" => ["end"], "Link" => ["link", "next"]}
      }

      load_program(Shop, %{"Chain" => chain, "$defs" => %{"Chain" => chain}})

      assert JsonSchema.encode({:link, {:link, :end}}) ==
               %{"type" => "Link", "next" => %{"type" => "Link", "next" => %{"type" => "End"}}}
    end

    test "raises when two enums write the same variant differently, and names them all" do
      load_program(Shop, %{"Plain" => @plain, "Status" => @status})
      load_program(Desk, %{"Plain" => @plain})

      error = assert_raise JsonSchema.EncodeError, fn -> JsonSchema.encode(:in_review) end

      assert error.message ==
               "Cannot write :in_review as JSON: it could be Desk.Plain.InReview, " <>
                 "Shop.Plain.InReview or Shop.Status.InReview, which are written differently, " <>
                 "and its type was not known when the program was compiled. Put it in a record " <>
                 "field, or return it from a function, that declares the type."

      assert JsonSchema.encode_for_log(:in_review) == ":in_review"

      # The type settles it.
      assert JsonSchema.encode(:in_review, @plain) == "InReview"
    end

    test "two programs that write a variant alike are no problem" do
      load_program(Shop, %{"Plain" => @plain})
      load_program(Desk, %{"Plain" => @plain})
      assert JsonSchema.encode(:in_review) == "InReview"
    end

    test "an enum of the program goes before an error of Skein's own" do
      assert JsonSchema.encode(:timeout) == %{"type" => "Timeout"}
      assert JsonSchema.encode({:not_found, "x"}) == %{"type" => "NotFound", "name" => "x"}

      stage = %{
        "type" => "string",
        "enum" => ["Timeout"],
        "x-skein-variants" => %{"Timeout" => ["timeout"]}
      }

      load_program(Shop, %{"Stage" => stage})
      assert JsonSchema.encode(:timeout) == "Timeout"
    end

    test "a variant called None is not taken for an absent Option" do
      level = %{
        "type" => "string",
        "enum" => ["None"],
        "x-skein-variants" => %{"None" => ["none"]}
      }

      load_program(Shop, %{"Level" => level})

      for value <- [:none, [:none], %{level: :none}] do
        error = assert_raise JsonSchema.EncodeError, fn -> JsonSchema.encode(value) end
        assert error.message =~ "it could be Shop.Level.None or an Option, which"
      end
    end

    test "the output of a tool is written by the schema in the registry" do
      load_program(Shop, %{"Plain" => @plain, "Status" => @status})

      order = %{"type" => "object", "properties" => %{"state" => %{"$ref" => "#/$defs/Plain"}}}

      output = %{
        "type" => "object",
        "properties" => %{
          "order" => order,
          "wait" => %{"type" => "string", "format" => "duration"}
        },
        "$defs" => %{"Plain" => @plain}
      }

      Tool.register("Shop.Get", %{name: "Shop.Get", output_schema: output}, fn _ -> {:ok, %{}} end)

      on_exit(fn -> Tool.clear_registry() end)

      # The path to a value in the output of the tool.
      at = &%{"x-skein-tool-output" => ["Shop.Get" | &1]}

      assert JsonSchema.encode(%{order: %{state: :in_review}, wait: 5}, at.([])) ==
               %{order: %{state: "InReview"}, wait: "PT5S"}

      assert JsonSchema.encode(:in_review, at.(["order", "state"])) == "InReview"

      # Nothing is known about a field that the tool does not declare.
      assert JsonSchema.encode(5, at.(["order", "no_such_field"])) == 5

      assert_raise JsonSchema.EncodeError, fn ->
        JsonSchema.encode(:in_review, at.(["x", "y"]))
      end
    end

    test "raises for a value that is not data" do
      for value <- [self(), make_ref(), &self/0, {:no_such_variant_here, 1}, {1, 2}] do
        assert_raise JsonSchema.EncodeError, ~r/^Cannot write .* as JSON: /, fn ->
          JsonSchema.encode(%{it: value})
        end

        assert %{it: text} = JsonSchema.encode_for_log(%{it: value})
        assert is_binary(text)
      end
    end
  end

  describe "encode_body/2" do
    test "text is sent as it is, and anything else as JSON" do
      assert JsonSchema.encode_body("plain text") == "plain text"
      assert JsonSchema.encode_body(:in_review, @plain) == ~s("InReview")

      assert JsonSchema.encode_body(%{s: :in_review}, %{"properties" => %{}}) ==
               ~s({"s":"in_review"})

      assert JsonSchema.encode_body(5) == "5"
      assert JsonSchema.encode_body(:none) == "null"
    end

    test "a body with no JSON form is an error to report" do
      assert %JsonSchema.EncodeError{message: "Cannot write " <> _} =
               JsonSchema.encode_body(%{it: self()})

      assert %JsonSchema.EncodeError{message: "Cannot write the body as JSON: " <> _} =
               JsonSchema.encode_body(%{it: <<255>>})
    end
  end

  describe "decode/2 of enums" do
    test "a variant becomes its atom, or a tuple with its data" do
      assert JsonSchema.decode("InReview", @plain) == {:ok, :in_review}
      assert JsonSchema.decode(%{"type" => "InReview"}, @status) == {:ok, :in_review}

      assert JsonSchema.decode(
               %{"type" => "Closed", "reason" => "late", "wait" => "PT1M30S"},
               @status
             ) == {:ok, {:closed, "late", 90}}
    end

    test "an unknown name is refused, with the names there are" do
      assert JsonSchema.decode("Opne", @plain) ==
               {:error, [~s(must be one of "InReview", "Open", got "Opne")]}

      assert JsonSchema.decode(%{"type" => "Opne"}, @status) ==
               {:error, [~s("type" must be one of "Closed", "InReview", got "Opne")]}

      assert JsonSchema.decode("InReview", @status) ==
               {:error, [~s(expected an object whose "type" is one of "Closed", "InReview")]}
    end

    test "the data of the variant is checked against that variant only" do
      assert JsonSchema.decode(%{"type" => "Closed", "reason" => 1, "wait" => "soon"}, @status) ==
               {:error,
                [
                  "reason: expected string",
                  ~s(wait: expected a duration in whole seconds, such as "PT30S" or "P1DT2H")
                ]}
    end
  end

  describe "conform/2" do
    test "takes a value from inside the program, or parts of one in JSON form" do
      record = %{
        "type" => "object",
        "properties" => %{
          "status" => @status,
          "wait" => %{"type" => "string", "format" => "duration"}
        },
        "required" => ["status", "wait"]
      }

      value = %{status: {:closed, "late", 90}, wait: 5}

      assert JsonSchema.conform(value, record) == {:ok, value}
      assert JsonSchema.conform(JsonSchema.encode(value, record), record) == {:ok, value}

      # From outside, a Duration is text.
      assert {:error, ["wait: expected string"]} =
               JsonSchema.decode(%{"status" => %{"type" => "InReview"}, "wait" => 5}, record)
    end
  end
end
