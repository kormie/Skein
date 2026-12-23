defmodule Skein.ASTTest do
  @moduledoc """
  `Skein.AST.children/1` is the one place that knows where a node keeps its
  sub-nodes. The permission checks trust it to see all of a program, so these
  tests hold it to that: every struct has a clause, and no field is left out.
  """
  use ExUnit.Case, async: true

  alias Skein.AST
  alias Skein.Lexer
  alias Skein.Parser

  @root Path.expand("../../../..", __DIR__)

  # One program that uses every construct the parser can build.
  @every_construct """
  module Everything {
    capability http.in
    capability tool.use(Shop.Price)
    capability uuid

    type Item {
      id: Uuid @primary
      tags: List[String]
      count: Int @min(1)
    }

    enum Size {
      Small
      Custom(width: Int)
    }

    fn total(count: Int, price: Float) -> Int {
      let doubled = count * 2
      match doubled {
        0 -> 0
        n if n > 10 -> -n
        _ -> total(count: 1, price: 1.5)
      }
    }

    fn describe(item: Item) -> List[Int] {
      let entry = { name: "x ${item.id}", ok: true }
      let made = Item { id: item.id, tags: ["a"], count: 1 }
      [1, 2] |> List.map(&twice)
    }

    fn twice(n: Int) -> Int { n * 2 }

    handler http GET "/items/:id" (req) -> {
      idempotent(req.params.id)
      respond.json(200, req.json[Item]!)
    }

    tool Shop.Price {
      description: "Look up a price"
      input { sku: String }
      output { price: Int }
      errors { NoPrice }
      implement { Ok({ price: 1 }) }
    }

    supervisor Main {
      child Clerk { restart: permanent }
      child Pool(Clerk) { max: 2 }
      strategy: one_for_one
      max_restarts: 3 per 60s
    }

    agent Clerk {
      state { order: String }

      enum Phase {
        Open -> [Closed]
        Closed -> []
      }

      on start(order: String) -> {
        emit Opened { order: order }
        transition(Phase.Open)
      }

      on phase(Phase.Open) -> {
        suspend("waiting for ${state.order}")
      }

      on phase(Phase.Closed) -> { stop() }
    }

    test "adds" { assert total(1, 1.0) == 0 }

    scenario "prices" {
      capability tool.use(Shop.Price) {
        capability uuid {
          implement() -> Uuid { Uuid.parse("00000000-0000-4000-8000-000000000001")! }
        }
      }
      given { sku: "a" }
      expect { assert tool.call(Shop.Price, { sku: sku })!.price == 1 }
    }

    golden "replays" from trace "a.json" { assert true }
  }
  """

  defp node_modules do
    {:ok, modules} = :application.get_key(:skein_compiler, :modules)

    for module <- modules,
        List.starts_with?(Module.split(module), ["Skein", "AST"]),
        Code.ensure_loaded?(module),
        function_exported?(module, :__struct__, 0),
        do: module
  end

  defp parse!(source) do
    {:ok, tokens} = Lexer.tokenize(source)
    {:ok, ast} = Parser.parse(tokens)
    ast
  end

  # Every node reachable from a value by looking inside every field, whatever
  # the field is called. This is what `children/1` is measured against.
  defp all_nodes(%module{} = node) do
    [{module, node.meta} | node |> Map.from_struct() |> Map.delete(:meta) |> all_nodes()]
  end

  defp all_nodes(%{} = map), do: map |> Map.values() |> all_nodes()
  defp all_nodes(list) when is_list(list), do: Enum.flat_map(list, &all_nodes/1)
  defp all_nodes(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> all_nodes()
  defp all_nodes(_scalar), do: []

  defp walked(ast),
    do: ast |> AST.walk() |> Enum.map(fn %module{meta: meta} -> {module, meta} end)

  test "every node struct has a clause" do
    modules = node_modules()
    assert length(modules) > 40

    for module <- modules do
      assert AST.children(struct(module)) == [],
             "#{inspect(module)} has no node in it, so it has no children"
    end
  end

  test "a struct that is not a Skein node raises, it is not treated as empty" do
    for not_a_node <- [%URI{}, :not_a_node, nil] do
      assert_raise FunctionClauseError, fn -> apply(AST, :children, [not_a_node]) end
    end
  end

  test "a field that holds something unexpected raises, it is not treated as empty" do
    block = %AST.Block{expressions: [%{}]}
    assert_raise FunctionClauseError, fn -> AST.children(block) end
  end

  test "the walk finds every node of a program that uses every construct" do
    ast = parse!(@every_construct)

    used = ast |> all_nodes() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    assert Enum.sort(node_modules() -- used) == [],
           "add the new construct to @every_construct, so this test covers its fields"

    assert Enum.sort(walked(ast)) == Enum.sort(all_nodes(ast))
  end

  test "the walk finds every node of every program in the repository" do
    programs =
      Path.wildcard(Path.join(@root, "{examples,conformance}/**/*.skein")) ++
        Path.wildcard(Path.join(__DIR__, "conformance/**/*.skein"))

    assert length(programs) > 60

    for program <- programs,
        {:ok, tokens} <- [Lexer.tokenize(File.read!(program))],
        {:ok, ast} <- [Parser.parse(tokens)] do
      assert Enum.sort(walked(ast)) == Enum.sort(all_nodes(ast)), "missed a node in #{program}"
    end
  end

  test "the walk lists a parent before its children, in source order" do
    ast = parse!("module M { fn f(a: Int, b: Int) -> Int { a + b } }")

    assert [
             %AST.Module{},
             %AST.Fn{},
             %AST.Field{name: "a"},
             %AST.TypeRef{},
             %AST.Field{name: "b"},
             %AST.TypeRef{},
             %AST.TypeRef{},
             %AST.Block{},
             %AST.BinaryOp{},
             %AST.Identifier{name: "a"},
             %AST.Identifier{name: "b"}
           ] = AST.walk(ast)
  end
end
