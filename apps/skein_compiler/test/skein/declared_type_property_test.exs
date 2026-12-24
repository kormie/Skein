defmodule Skein.DeclaredTypePropertyTest do
  @moduledoc """
  What a function returns has the type that the function declares, also if the value went
  through a tool, an HTTP call and the library on its way.

  The property writes random programs from such calls. If every part has the type that its place
  needs, the compiler has to accept the program. If a part has another type, it may refuse it.
  Every program that it accepts runs, and has to give a value of the declared type.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Skein.Compiler
  alias Skein.Runtime.CapabilityStack
  alias Skein.Runtime.Tool

  @types ~w(Int String Bool Order List[Int] List[String] Option[Int] Option[String]) ++
           ["Result[Int, String]", "Map[String, Int]", "Map[String, Json]"]

  @buy ~s|tool.call(DeclaredType.Buy, { sku: "a", count: 2 })|
  @get ~s|http.get("https://api.example.com/")|

  # What a part can be that has a wrong type: a value of another type, or one of these
  @values @types ++
            [
              {"#{@buy}!", "the output of a tool"},
              {"#{@buy}!.totl", "no field"},
              {"#{@get}!", "HttpResponse"},
              {"&double", "a function"},
              {@buy, "Result"},
              {@get, "Result"}
            ]

  defp program(type, body) do
    """
    module DeclaredType {
      capability tool.use(DeclaredType.Buy)
      capability http.out("api.example.com")
      type Order { id: String quantity: Int }
      tool DeclaredType.Buy {
        description: "Buy"
        input { sku: String count: Int }
        output { total: Int name: String paid: Bool order: Order tags: List[String]
          best: Option[Int] note: Option[String] counts: Map[String, Int] }
        implement {
          let order = Order { id: sku, quantity: count }
          let out = { total: count, name: sku, paid: count > 1, order: order, tags: [sku, "new"],
            best: List.first([count]), counts: Map.put({}, sku, count) }
          Ok(out)
        }
      }
      fn double(n: Int) -> Int { n * 2 }
      fn add(a: Int, b: Int) -> Int { a + b }
      fn big(n: Int) -> Bool { n > 2 }
      fn text(n: Int) -> String { "${n}" }
      fn size(s: String) -> Int { String.length(s) }
      fn shout(s: String) -> String { String.upcase(s) }
      fn order(id: String, quantity: Int) -> Order { Order { id: id, quantity: quantity } }
      fn quantity(o: Order) -> Int { o.quantity }
      fn status(r: HttpResponse) -> Int { r.status }
      fn run() -> #{type} {
        #{body}
      }
    }
    """
  end

  # ------------------------------------------------------------------
  # Random expressions, as {source, whether every part has the type that its place needs}
  # ------------------------------------------------------------------

  # `vars` are the names in scope, with their types. `wrong` is how often, out of 100, a part
  # has another type.
  defp expression(type, depth, vars, wrong) do
    names = for {name, ^type} <- vars, do: name

    right =
      leaves(type) ++ names ++ if(depth > 0, do: calls(type) ++ matches(type, vars), else: [])

    right = right |> member_of() |> bind(&fill(&1, depth, vars, wrong))

    # The compiler does not compare the output of a tool with the fields of a record, so an Order
    # is right. And if one arm of a match gives a List[Int] and the other a List[String], that is
    # an error only where a function returns it. The same goes for the keys of two maps. So inside
    # a program no part is of the right kind with a wrong inside.
    if type == "Order",
      do: right,
      else: right |> or_wrong(Enum.reject(@values, &(kind(&1) == kind(type))), depth, vars, wrong)
  end

  defp or_wrong(right, values, depth, vars, wrong) do
    other =
      values
      |> member_of()
      |> bind(fn
        {source, _type} -> constant({source, false})
        type -> type |> expression(depth, vars, wrong) |> map(&put_elem(&1, 1, false))
      end)

    frequency([{100 - wrong, right}, {wrong, other}])
  end

  defp kind({_source, type}), do: kind(type)
  defp kind(type), do: type |> String.split("[") |> hd()

  # `<Int>` in a template is a place for an expression of that type, and `<x: String; Int>` one
  # in which `x` is a String. What is in `<!Int>` is right: two types in one map or list make it
  # Json, and what comes out of that is not checked (spec section 5).
  defp fill(template, depth, vars, wrong) do
    ~r/<[^<>]*>/
    |> Regex.split(template, include_captures: true)
    |> Enum.map(fn part ->
      case Regex.run(~r/^<(?:(\w+): ([^;]+); )?(.+)>$/, part) do
        nil -> constant({part, true})
        [_, "", "", "!" <> type] -> expression(type, depth - 1, [], 0)
        [_, "", "", type] -> expression(type, depth - 1, vars, wrong)
        [_, name, bound, type] -> expression(type, depth - 1, [{name, bound} | vars], wrong)
      end
    end)
    |> fixed_list()
    |> map(fn parts ->
      {Enum.map_join(parts, &elem(&1, 0)), Enum.all?(parts, &elem(&1, 1))}
    end)
  end

  defp leaves("Int"),
    do: ["0", "7", "#{@buy}!.total", "#{@get}!.status", "#{@buy}!.order.quantity"]

  defp leaves("String"), do: [~s|""|, ~s|"a"|, "#{@buy}!.name", "#{@buy}!.order.id"]
  defp leaves("Bool"), do: ["true", "false", "#{@buy}!.paid"]
  defp leaves("Order"), do: ["#{@buy}!.order", ~s|order("x", 1)|]
  defp leaves("List[Int]"), do: ["[]", "[1, 2, 3]", "Map.values(#{@buy}!.counts)"]
  defp leaves("List[String]"), do: ["[]", ~s|["a", "b"]|, "#{@buy}!.tags"]
  defp leaves("Option[Int]"), do: ["#{@buy}!.best", "List.first([])"]

  defp leaves("Option[String]"),
    do: ["#{@buy}!.note", ~s|Map.get(#{@get}!.headers, "x-page")|, "List.first([])"]

  defp leaves("Result[Int, String]"), do: ["Ok(1)", ~s|Err("no")|, ~s|Int.parse("7")|]
  defp leaves("Map[String, Int]"), do: ["{}", "{ a: 1, b: 2 }", "#{@buy}!.counts"]
  defp leaves("Map[String, Json]"), do: ["{}", ~s|{ a: 1, b: "x" }|, "{ out: #{@buy}! }"]

  defp calls("Int") do
    [
      "(<Int> + <Int>)",
      "(-<Int>)",
      "double(<Int>)",
      "order(<String>, <Int>).quantity",
      "tool.call(DeclaredType.Buy, { sku: <String>, count: <Int> })!.total",
      "http.post(\"https://api.example.com/\", { a: <Int>, b: <List[String]> })!.status",
      "status(#{@get}!)",
      "quantity(<Order>)",
      "String.length(<String>)",
      "List.length(<List[String]>)",
      "List.reduce(<List[Int]>, <Int>, &add)",
      "Map.size(<Map[String, Int]>)",
      "Option.unwrap(<Option[Int]>, <Int>)",
      "Result.unwrap(<Result[Int, String]>, <Int>)",
      "Result.unwrap(#{@buy}, { total: <!Int> }).total",
      "Option.unwrap(List.first([#{@buy}!, { total: <!Int> }]), { total: <!Int> }).total"
    ]
  end

  defp calls("String") do
    [
      "text(<Int>)",
      "String.upcase(<String>)",
      "Int.to_string(<Int>)",
      "Option.unwrap(<Option[String]>, <String>)",
      "tool.call(DeclaredType.Buy, { sku: <String>, count: <Int> })!.order.id"
    ]
  end

  defp calls("Bool") do
    [
      "(<Int> > <Int>)",
      "(<String> == <String>)",
      "(<Bool> && <Bool>)",
      "(!<Bool>)",
      "List.contains(<List[Int]>, <Int>)",
      "List.any(<List[Int]>, &big)",
      "Option.is_some(<Option[String]>)",
      "Map.has(<Map[String, Int]>, <String>)",
      "Map.has(<Map[String, Json]>, <String>)"
    ]
  end

  defp calls("Order"), do: ["order(<String>, <Int>)", "Order { id: <String>, quantity: <Int> }"]

  defp calls("List[Int]") do
    [
      "[<Int>, <!Int>]",
      "List.map(<List[Int]>, &double)",
      "List.filter(<List[Int]>, &big)",
      "List.concat(<List[Int]>, <List[Int]>)",
      "List.map(<List[String]>, &size)",
      "Map.values(<Map[String, Int]>)"
    ]
  end

  defp calls("List[String]") do
    [
      "[<String>, <!String>]",
      "List.map(<List[Int]>, &text)",
      "List.map(<List[String]>, &shout)",
      "List.reverse(<List[String]>)",
      "String.split(<String>, \",\")",
      "Map.keys(<Map[String, Int]>)",
      "Map.keys(<Map[String, Json]>)"
    ]
  end

  defp calls("Option[Int]") do
    [
      "List.first(<List[Int]>)",
      "Option.map(<Option[Int]>, &double)",
      "Map.get(<Map[String, Int]>, <String>)"
    ]
  end

  defp calls("Option[String]") do
    [
      "List.last(<List[String]>)",
      "Option.map(<Option[Int]>, &text)",
      "Map.get(#{@get}!.headers, <String>)"
    ]
  end

  defp calls("Result[Int, String]") do
    [
      "Ok(<!Int>)",
      "Err(<!String>)",
      "Int.parse(<String>)",
      "Result.map(<Result[Int, String]>, &double)"
    ]
  end

  defp calls("Map[String, Int]") do
    [
      "{ a: <!Int>, b: <!Int> }",
      "Map.put(<!Map[String, Int]>, <!String>, <!Int>)",
      "Map.merge(<Map[String, Int]>, <Map[String, Int]>)",
      "Map.map_values(<Map[String, Int]>, &double)"
    ]
  end

  defp calls("Map[String, Json]") do
    [
      "{ a: <Int>, b: <List[String]> }",
      "Map.put(<!Map[String, Json]>, <!String>, <!Bool>)",
      "Map.delete(<Map[String, Json]>, <String>)"
    ]
  end

  # In parentheses, because a match cannot be the left side of an operator
  defp matches(type, vars) do
    x = "x#{length(vars)}"

    none = if type =~ "Option", do: "None", else: "<#{type}>"

    [
      "(match <Bool> { true -> <#{type}> _ -> <#{type}> })",
      "(match <Option[Int]> { Some(#{x}) -> <#{x}: Int; #{type}> None -> #{none} })",
      "(match <Option[String]> { Some(#{x}) -> <#{x}: String; #{type}> None -> #{none} })",
      "(match <Result[Int, String]> { Ok(#{x}) -> <#{x}: Int; #{type}> " <>
        "Err(#{x}) -> <#{x}: String; #{type}> })",
      "(match #{@buy} { Ok(_) -> <#{type}> Err(_) -> <#{type}> })",
      "(match #{@get} { Ok(_) -> <#{type}> Err(_) -> <#{type}> })"
    ]
  end

  # Some lets, and an expression of the declared type that can use them
  defp body(type, wrong) do
    [member_of(@types), member_of(@types)]
    |> fixed_list()
    |> bind(fn [a, b] ->
      gen all(
            first <- expression(a, 2, [], wrong),
            second <- expression(b, 2, [{"v", a}], wrong),
            last <- returned(type, [{"v", a}, {"w", b}], wrong)
          ) do
        parts = [first, second, last]
        [first, second, last] = Enum.map(parts, &elem(&1, 0))
        {"let v = #{first}\n    let w = #{second}\n    #{last}", Enum.all?(parts, &elem(&1, 1))}
      end
    end)
  end

  defp returned(type, vars, wrong) do
    not_wrong = if type == "Order", do: [type, "the output of a tool"], else: [type]

    values =
      Enum.reject(@values, &(&1 in not_wrong or (is_tuple(&1) and elem(&1, 1) in not_wrong)))

    type |> expression(3, vars, wrong) |> or_wrong(values, 3, vars, wrong)
  end

  # ------------------------------------------------------------------
  # The programs, run
  # ------------------------------------------------------------------

  defp run(source) do
    {:module, module} = Compiler.compile_string(source)
    Tool.register_module(module)
    headers = %{"x-page" => "2"}
    answer = fn _request -> {:ok, %{status: 200, body: %{"a" => 1}, headers: headers}} end
    buy = %{tool: "DeclaredType.Buy", providers: %{}, nested: %{}}
    envelope = %{tool: nil, providers: %{"http.out" => answer}, nested: %{buy.tool => buy}}
    CapabilityStack.with_envelope(envelope, fn -> module.run() end)
  end

  defp type?(value, "Int"), do: is_integer(value)
  defp type?(value, "String"), do: is_binary(value)
  defp type?(value, "Bool"), do: is_boolean(value)

  defp type?(value, "Order"),
    do:
      match?(%{id: _, quantity: _}, value) and type?(value.id, "String") and
        type?(value.quantity, "Int")

  defp type?(value, "List[" <> of), do: is_list(value) and Enum.all?(value, &type?(&1, inner(of)))
  defp type?(:none, "Option[" <> _), do: true
  defp type?({:some, value}, "Option[" <> of), do: type?(value, inner(of))
  defp type?({:ok, value}, "Result[Int, String]"), do: type?(value, "Int")
  defp type?({:error, value}, "Result[Int, String]"), do: type?(value, "String")

  defp type?(%{} = value, "Map[String, Int]"),
    do: Enum.all?(value, fn {k, v} -> type?(k, "String") and type?(v, "Int") end)

  defp type?(%{} = value, "Map[String, Json]"),
    do: Enum.all?(value, fn {key, _value} -> type?(key, "String") end)

  defp type?(_value, _type), do: false

  defp inner(of), do: String.trim_trailing(of, "]")

  property "a program that the compiler accepts returns a value of its declared type" do
    check all(
            type <- member_of(@types),
            wrong <- member_of([0, 8]),
            {body, right?} <- body(type, wrong),
            max_runs: 120
          ) do
      source = program(type, body)
      {:ok, %{errors: errors}} = Compiler.check_string(source)

      assert not right? or errors == [], "refused:\n#{source}\n#{inspect(errors)}"

      if errors == [] do
        value = run(source)
        assert type?(value, type), "#{source}\ngave #{inspect(value)}"
      end
    end
  end
end
