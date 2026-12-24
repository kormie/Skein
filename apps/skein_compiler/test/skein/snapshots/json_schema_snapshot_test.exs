defmodule Skein.Snapshots.JsonSchemaSnapshotTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Compares the JSON Schemas made from a set of declarations with the snapshot
  `conformance/snapshots/json_schema_vectors.json`, so that a change to them is made on
  purpose. The declarations use every kind of type that a schema can be made from.

  To write a new snapshot, run this with SNAPSHOT_REGEN=1 and read the diff.
  """

  alias Skein.CodeGen.SchemaGen

  @snapshot Path.expand("../../../../../conformance/snapshots/json_schema_vectors.json", __DIR__)

  @canonical_source """
  module SnapshotSchemas {
    type Basic {
      id: Uuid @primary
      name: String
      age: Int @min(0) @max(150)
      score: Float
      active: Bool
      email: Email @unique
      homepage: Url
      joined: Instant
    }

    type WithOption {
      id: String @primary
      nickname: Option[String]
      tags: List[String]
      counts: Map[String, Int]
    }

    type Constrained {
      id: String @primary
      kind: String @one_of(["basic", "pro"])
      plan: String @default("basic")
      note: String @description("free text")
    }

    enum Color { Red Green Blue }

    enum Shape {
      Circle(radius: Int)
      Square(side: Int)
    }

    type Nested {
      id: String @primary
      owner: Basic
      color: Color
      friends: List[Basic]
    }

    type Parcel {
      id: String @primary
      wait: Duration
      stock: Map[Color, Int]
      slots: List[Option[Shape]]
      quote: Result[Int, String]
      contents: List[Parcel]
    }
  }
  """

  defp derived_schemas do
    {:ok, tokens} = Skein.Lexer.tokenize(@canonical_source)
    {:ok, ast} = Skein.Parser.parse(tokens)

    declarations = ast.declarations

    env =
      Map.new(declarations, fn
        %Skein.AST.TypeDecl{name: name} = decl -> {name, {:type, decl}}
        %Skein.AST.EnumDecl{name: name} = decl -> {name, {:enum, decl}}
      end)

    Map.new(declarations, fn
      %Skein.AST.TypeDecl{name: name} = decl -> {name, SchemaGen.to_json_schema(decl, env)}
      %Skein.AST.EnumDecl{name: name} = decl -> {name, SchemaGen.enum_to_schema(decl, env)}
    end)
  end

  test "the schemas made from the declarations match the snapshot" do
    # Through JSON, because the snapshot has strings where the schema has atoms
    current = derived_schemas() |> Jason.encode!() |> Jason.decode!()

    if System.get_env("SNAPSHOT_REGEN") == "1" do
      File.write!(
        @snapshot,
        Jason.encode!(%{"comment" => snapshot_comment(), "schemas" => current}, pretty: true) <>
          "\n"
      )

      flunk("wrote #{@snapshot}. Read the diff before you commit it")
    else
      %{"schemas" => saved} = @snapshot |> File.read!() |> Jason.decode!()

      assert current == saved,
             "the JSON Schemas differ from conformance/snapshots/json_schema_vectors.json. " <>
               "If you meant the change, run this test with SNAPSHOT_REGEN=1, read the " <>
               "diff and commit the snapshot with the change"
    end
  end

  defp snapshot_comment do
    "Snapshot of the JSON Schemas made from the declarations in " <>
      "json_schema_snapshot_test.exs."
  end
end
