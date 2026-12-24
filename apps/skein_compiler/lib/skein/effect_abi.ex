defmodule Skein.EffectABI do
  @moduledoc """
  The list of all effects: what each one is called, what it needs, what it takes and
  gives, and which runtime function does it.

  Nothing else in the compiler repeats this. The analyzer, the code generator and the
  tests of the runtime all read it, so a new effect starts with an entry here. A test
  (`effect_abi_test.exs`) compares it with section 6 of the specification in both
  directions, and another (`effect_abi_matrix_test.exs` in the runtime) calls every
  effect and looks at the shape of what it returns.

  ## Fields of an entry

  - `:ns` and `:method`: how a program writes it, `ns.method(...)`.
  - `:capability`: the capability that it needs, or nil if it needs none.
  - `:scoped`: what the parameter of the capability is for. `:label`: the compiler puts
    it into every call (process, timer, event, spec §3.2). `:namespace`: it goes in
    front of the keys of memory. `:host`: the hosts that a call may go to.
  - `:params`: the parameters (`%{name, type, optional}`). Only the last ones can be
    optional.
  - `:named_args`: if a call can give the parameters by name.
  - `:return`: the type that it returns, or `:from_type_param` if the call says it
    (`llm.json[T]`). A part that the spec leaves open is `:dynamic`.
  - `:runtime`: `{module, function}` in the runtime. How many arguments that function
    has is not here: a label or the list of capabilities can be added to them.
  - `:dispatch`: `:generic` if one clause of the code generator serves it, and
    `:special` for memory, llm and tool, which have clauses of their own.
  - `:spec_lines`: its signature, letter for letter as in section 6 of the spec.

  ## Effects without a Result

  `-> ()` in the spec is `:ok` when the program runs, and `:dynamic` for the analyzer,
  because Skein has no type for "nothing". Only `trace.annotate` is like that. It cannot
  fail. `uuid.new()` and `instant.now()` cannot fail either, and return their value
  without a `Result`.

  Not in this list: `emit` (§6.7), `transition`, `stop` and `suspend` (§6.8),
  `idempotent(key)` (§6.9), `req.json[T]` and `respond.*`.
  """

  @type param :: %{name: String.t(), type: term(), optional: boolean()}
  @type entry :: %{
          ns: String.t(),
          method: String.t(),
          capability: String.t() | nil,
          scoped: :label | :namespace | :host | nil,
          params: [param()],
          named_args: boolean(),
          return: term(),
          runtime: {module(), atom()},
          dispatch: :generic | :special,
          spec_lines: [String.t()]
        }

  @entries [
    # ── 6.1 HTTP ─────────────────────────────────────────────────────────
    %{
      ns: "http",
      method: "get",
      capability: "http.out",
      scoped: :host,
      params: [%{name: "url", type: :string, optional: false}],
      named_args: true,
      return: {:result, {:user_type, "HttpResponse"}, {:user_type, "HttpError"}},
      runtime: {:"Elixir.Skein.Runtime.Http", :get},
      dispatch: :generic,
      spec_lines: ["http.get(url: String) -> Result[HttpResponse, HttpError]"]
    },
    %{
      ns: "http",
      method: "post",
      capability: "http.out",
      scoped: :host,
      params: [
        %{name: "url", type: :string, optional: false},
        %{name: "json", type: :json, optional: false}
      ],
      named_args: true,
      return: {:result, {:user_type, "HttpResponse"}, {:user_type, "HttpError"}},
      runtime: {:"Elixir.Skein.Runtime.Http", :post},
      dispatch: :generic,
      spec_lines: ["http.post(url: String, json: Map) -> Result[HttpResponse, HttpError]"]
    },
    %{
      ns: "http",
      method: "put",
      capability: "http.out",
      scoped: :host,
      params: [
        %{name: "url", type: :string, optional: false},
        %{name: "json", type: :json, optional: false}
      ],
      named_args: true,
      return: {:result, {:user_type, "HttpResponse"}, {:user_type, "HttpError"}},
      runtime: {:"Elixir.Skein.Runtime.Http", :put},
      dispatch: :generic,
      spec_lines: ["http.put(url: String, json: Map) -> Result[HttpResponse, HttpError]"]
    },
    %{
      ns: "http",
      method: "patch",
      capability: "http.out",
      scoped: :host,
      params: [
        %{name: "url", type: :string, optional: false},
        %{name: "json", type: :json, optional: false}
      ],
      named_args: true,
      return: {:result, {:user_type, "HttpResponse"}, {:user_type, "HttpError"}},
      runtime: {:"Elixir.Skein.Runtime.Http", :patch},
      dispatch: :generic,
      spec_lines: ["http.patch(url: String, json: Map) -> Result[HttpResponse, HttpError]"]
    },
    %{
      ns: "http",
      method: "delete",
      capability: "http.out",
      scoped: :host,
      params: [%{name: "url", type: :string, optional: false}],
      named_args: true,
      return: {:result, {:user_type, "HttpResponse"}, {:user_type, "HttpError"}},
      runtime: {:"Elixir.Skein.Runtime.Http", :delete},
      dispatch: :generic,
      spec_lines: ["http.delete(url: String) -> Result[HttpResponse, HttpError]"]
    },

    # ── 6.3 Memory ───────────────────────────────────────────────────────
    %{
      ns: "memory",
      method: "put",
      capability: "memory.kv",
      scoped: :namespace,
      params: [
        %{name: "key", type: :string, optional: false},
        %{name: "value", type: :dynamic, optional: false}
      ],
      named_args: true,
      return: {:result, :dynamic, {:user_type, "MemoryError"}},
      runtime: {:"Elixir.Skein.Runtime.Memory", :put},
      dispatch: :special,
      spec_lines: ["memory.put(key: String, value: T) -> Result[T, MemoryError]"]
    },
    %{
      ns: "memory",
      method: "get",
      capability: "memory.kv",
      scoped: :namespace,
      params: [%{name: "key", type: :string, optional: false}],
      named_args: true,
      return: {:result, :dynamic, {:user_type, "MemoryError"}},
      runtime: {:"Elixir.Skein.Runtime.Memory", :get},
      dispatch: :special,
      spec_lines: ["memory.get(key: String) -> Result[T, MemoryError]"]
    },
    %{
      ns: "memory",
      method: "delete",
      capability: "memory.kv",
      scoped: :namespace,
      params: [%{name: "key", type: :string, optional: false}],
      named_args: true,
      return: {:result, :string, {:user_type, "MemoryError"}},
      runtime: {:"Elixir.Skein.Runtime.Memory", :delete},
      dispatch: :special,
      spec_lines: ["memory.delete(key: String) -> Result[String, MemoryError]"]
    },
    %{
      ns: "memory",
      method: "list",
      capability: "memory.kv",
      scoped: :namespace,
      params: [%{name: "prefix", type: :string, optional: false}],
      named_args: true,
      return: {:list, :string},
      runtime: {:"Elixir.Skein.Runtime.Memory", :list},
      dispatch: :special,
      spec_lines: ["memory.list(prefix: String) -> List[String]"]
    },

    # ── 6.4 LLM ──────────────────────────────────────────────────────────
    %{
      ns: "llm",
      method: "chat",
      capability: "model",
      scoped: nil,
      params: [
        %{name: "model", type: :string, optional: false},
        %{name: "system", type: :string, optional: false},
        %{name: "input", type: :json, optional: false}
      ],
      named_args: true,
      return: {:result, :string, {:user_type, "LlmError"}},
      runtime: {:"Elixir.Skein.Runtime.Llm", :chat},
      dispatch: :special,
      spec_lines: [
        "llm.chat(model: String, system: String, input: T) -> Result[String, LlmError]"
      ]
    },
    %{
      ns: "llm",
      method: "json",
      capability: "model",
      scoped: nil,
      params: [
        %{name: "model", type: :string, optional: false},
        %{name: "system", type: :string, optional: false},
        %{name: "input", type: :json, optional: false}
      ],
      named_args: true,
      return: :from_type_param,
      runtime: {:"Elixir.Skein.Runtime.Llm", :json},
      dispatch: :special,
      spec_lines: ["llm.json[T](model: String, system: String, input: U) -> Result[T, LlmError]"]
    },
    %{
      ns: "llm",
      method: "stream",
      capability: "model",
      scoped: nil,
      params: [
        %{name: "model", type: :string, optional: false},
        %{name: "system", type: :string, optional: false},
        %{name: "input", type: :json, optional: false},
        %{name: "on_chunk", type: {:fn, [:string], :dynamic}, optional: true}
      ],
      named_args: true,
      return: {:result, :string, {:user_type, "LlmError"}},
      runtime: {:"Elixir.Skein.Runtime.Llm", :stream},
      dispatch: :special,
      spec_lines: [
        "llm.stream(model: String, system: String, input: T) -> Result[String, LlmError]",
        "llm.stream(model: String, system: String, input: T, on_chunk) -> Result[String, LlmError]"
      ]
    },
    %{
      ns: "llm",
      method: "embed",
      capability: "model",
      scoped: nil,
      params: [
        %{name: "model", type: :string, optional: false},
        %{name: "input", type: :string, optional: false}
      ],
      named_args: true,
      return: {:result, {:list, :float}, {:user_type, "LlmError"}},
      runtime: {:"Elixir.Skein.Runtime.Llm", :embed},
      dispatch: :special,
      spec_lines: ["llm.embed(model: String, input: String) -> Result[List[Float], LlmError]"]
    },

    # ── 6.5 Tools ────────────────────────────────────────────────────────
    # The first argument is the name of a tool and not a value, so it cannot be given
    # by name.
    %{
      ns: "tool",
      method: "call",
      capability: "tool.use",
      scoped: nil,
      params: [
        %{name: "name", type: {:user_type, "ToolName"}, optional: false},
        %{name: "args", type: :dynamic, optional: false}
      ],
      named_args: false,
      return: {:result, :dynamic, {:user_type, "ToolError"}},
      runtime: {:"Elixir.Skein.Runtime.Tool", :call},
      dispatch: :special,
      spec_lines: ["tool.call(name: ToolName, args: Map) -> Result[Map, ToolError]"]
    },
    %{
      ns: "tool",
      method: "list",
      capability: "tool.use",
      scoped: nil,
      params: [],
      named_args: false,
      return: {:result, {:list, :dynamic}, {:user_type, "ToolError"}},
      runtime: {:"Elixir.Skein.Runtime.Tool", :list},
      dispatch: :special,
      spec_lines: ["tool.list() -> Result[List[ToolInfo], ToolError]"]
    },
    %{
      ns: "tool",
      method: "schema",
      capability: "tool.use",
      scoped: nil,
      params: [%{name: "name", type: {:user_type, "ToolName"}, optional: false}],
      named_args: false,
      return: {:result, :dynamic, {:user_type, "ToolError"}},
      runtime: {:"Elixir.Skein.Runtime.Tool", :schema},
      dispatch: :special,
      spec_lines: ["tool.schema(name: ToolName) -> Result[Map, ToolError]"]
    },

    # ── 6.6 Topics and Queues ────────────────────────────────────────────
    %{
      ns: "topic",
      method: "publish",
      capability: "topic.publish",
      scoped: nil,
      params: [
        %{name: "name", type: :string, optional: false},
        %{name: "data", type: :dynamic, optional: false}
      ],
      named_args: true,
      return: {:result, :string, {:user_type, "PublishError"}},
      runtime: {:"Elixir.Skein.Runtime.Topic", :publish},
      dispatch: :generic,
      spec_lines: ["topic.publish(name: String, data: T) -> Result[String, PublishError]"]
    },
    %{
      ns: "queue",
      method: "publish",
      capability: "queue.publish",
      scoped: nil,
      params: [
        %{name: "name", type: :string, optional: false},
        %{name: "data", type: :dynamic, optional: false}
      ],
      named_args: true,
      return: {:result, :string, {:user_type, "PublishError"}},
      runtime: {:"Elixir.Skein.Runtime.Queue", :publish},
      dispatch: :generic,
      spec_lines: ["queue.publish(name: String, data: T) -> Result[String, PublishError]"]
    },

    # ── 6.10 Trace and Event Store ───────────────────────────────────────
    %{
      ns: "trace",
      method: "annotate",
      capability: nil,
      scoped: nil,
      params: [
        %{name: "key", type: :string, optional: false},
        %{name: "value", type: :dynamic, optional: false}
      ],
      named_args: true,
      return: :dynamic,
      runtime: {:"Elixir.Skein.Runtime.Trace", :annotate},
      dispatch: :generic,
      spec_lines: ["trace.annotate(key: String, value: T) -> ()"]
    },
    %{
      ns: "event",
      method: "log",
      capability: "event.log",
      scoped: :label,
      params: [
        %{name: "name", type: :string, optional: false},
        %{name: "data", type: :dynamic, optional: false}
      ],
      named_args: true,
      return: {:result, :string, :dynamic},
      runtime: {:"Elixir.Skein.Runtime.EventStore", :log},
      dispatch: :generic,
      spec_lines: ["event.log(name: String, data: T) -> Result[String, String]"]
    },

    # ── 6.11 Background Work ─────────────────────────────────────────────
    %{
      ns: "process",
      method: "spawn",
      capability: "process.spawn",
      scoped: :label,
      params: [
        %{name: "task", type: :string, optional: false},
        %{name: "work", type: {:fn, [], :dynamic}, optional: true}
      ],
      named_args: true,
      return: {:result, :dynamic, :string},
      runtime: {:"Elixir.Skein.Runtime.Process", :spawn},
      dispatch: :generic,
      spec_lines: [
        "process.spawn(task: String) -> Result[_, String]",
        "process.spawn(task: String, work) -> Result[_, String]"
      ]
    },
    %{
      ns: "timer",
      method: "after",
      capability: "timer",
      scoped: :label,
      params: [
        %{name: "delay_ms", type: :int, optional: false},
        %{name: "task", type: :string, optional: false},
        %{name: "work", type: {:fn, [], :dynamic}, optional: true}
      ],
      named_args: true,
      return: {:result, :string, :string},
      runtime: {:"Elixir.Skein.Runtime.Timer", :after},
      dispatch: :generic,
      spec_lines: [
        "timer.after(delay_ms: Int, task: String) -> Result[String, String]",
        "timer.after(delay_ms: Int, task: String, work) -> Result[String, String]"
      ]
    },
    %{
      ns: "timer",
      method: "interval",
      capability: "timer",
      scoped: :label,
      params: [
        %{name: "every_ms", type: :int, optional: false},
        %{name: "task", type: :string, optional: false},
        %{name: "work", type: {:fn, [], :dynamic}, optional: true}
      ],
      named_args: true,
      return: {:result, :string, :string},
      runtime: {:"Elixir.Skein.Runtime.Timer", :interval},
      dispatch: :generic,
      spec_lines: [
        "timer.interval(every_ms: Int, task: String) -> Result[String, String]",
        "timer.interval(every_ms: Int, task: String, work) -> Result[String, String]"
      ]
    },
    %{
      ns: "timer",
      method: "cancel",
      capability: "timer",
      scoped: :label,
      params: [%{name: "ref", type: :string, optional: false}],
      named_args: true,
      return: {:result, :string, :string},
      runtime: {:"Elixir.Skein.Runtime.Timer", :cancel},
      dispatch: :generic,
      spec_lines: ["timer.cancel(ref: String) -> Result[String, String]"]
    },

    # ── 6.12 Nondeterminism ──────────────────────────────────────────────
    %{
      ns: "uuid",
      method: "new",
      capability: "uuid",
      scoped: nil,
      params: [],
      named_args: true,
      return: :uuid,
      runtime: {:"Elixir.Skein.Runtime.Uuid", :new},
      dispatch: :generic,
      spec_lines: ["uuid.new() -> Uuid"]
    },
    %{
      ns: "instant",
      method: "now",
      capability: "instant",
      scoped: nil,
      params: [],
      named_args: true,
      return: :instant,
      runtime: {:"Elixir.Skein.Runtime.Instant", :now},
      dispatch: :generic,
      spec_lines: ["instant.now() -> Instant"]
    }
  ]

  # ── 6.2 Store (per-table dispatch: store.<table>.<method>) ─────────────
  @store_methods_registry [
    %{
      method: "get",
      return: {:result, :dynamic, {:user_type, "StoreError"}},
      runtime: {:"Elixir.Skein.Runtime.Store", :get},
      spec_lines: ["store.<table>.get(id: Uuid) -> Result[T, StoreError]"]
    },
    %{
      method: "put",
      return: {:result, :dynamic, {:user_type, "StoreError"}},
      runtime: {:"Elixir.Skein.Runtime.Store", :put},
      spec_lines: ["store.<table>.put(record: T) -> Result[T, StoreError]"]
    },
    %{
      method: "delete",
      return: {:result, :dynamic, {:user_type, "StoreError"}},
      runtime: {:"Elixir.Skein.Runtime.Store", :delete},
      spec_lines: ["store.<table>.delete(id: Uuid) -> Result[Uuid, StoreError]"]
    },
    %{
      method: "query",
      return: {:result, {:list, :dynamic}, {:user_type, "StoreError"}},
      runtime: {:"Elixir.Skein.Runtime.Store", :query},
      spec_lines: ["store.<table>.query(filters: Map) -> Result[List[T], StoreError]"]
    }
  ]

  # Handlers are not effect calls, but each source needs a capability too.
  @handler_capabilities %{
    "http" => "http.in",
    "queue" => "queue.consume",
    "schedule" => "schedule.trigger",
    "topic" => "topic.consume"
  }

  # What the `implement` block of a capability in a scenario takes and gives (spec
  # §3.10, §4.3 rule 13). The runtime asks for a stand-in only for these four
  # (`Skein.Runtime.Nondeterminism`, `Http.dispatch/3`, `Llm.ProviderBackend`).
  @provider_contracts %{
    "uuid" => %{
      params: [],
      return: :uuid,
      signature: "implement() -> Uuid"
    },
    "instant" => %{
      params: [],
      return: :instant,
      signature: "implement() -> Instant"
    },
    "http.out" => %{
      params: [{:user_type, "HttpRequest"}],
      return: {:result, {:user_type, "HttpResponse"}, {:user_type, "HttpError"}},
      signature: "implement(req: HttpRequest) -> Result[HttpResponse, HttpError]"
    },
    "model" => %{
      params: [{:user_type, "LlmRequest"}],
      return: {:result, {:user_type, "LlmResponse"}, {:user_type, "LlmError"}},
      signature: "implement(req: LlmRequest) -> Result[LlmResponse, LlmError]"
    }
  }

  # ── The errors of the effects ──────────────────────────────────────────
  #
  # They compile like the variants of any enum: `Timeout` is the atom :timeout, and
  # `Status(code, body)` is {:status, code, body}. The runtime turns its own errors into
  # these before a program sees them, so `Err(LlmError.RateLimit(ms))` matches.
  #
  # `Denied(reason)` is always the answer to a call that no capability allows, and
  # `Failed` holds the reason why a write to the store or to memory failed.
  # The error of a real effect that `skein test` blocks (`LiveEffectError`) is not here:
  # it is raised on purpose, so that no program can handle it (spec §3.10).
  @error_enums %{
    "HttpError" => [
      %{name: "Timeout", fields: []},
      %{name: "ConnectionFailed", fields: []},
      %{name: "Status", fields: [{"code", "Int"}, {"body", "String"}]},
      %{name: "InvalidRequest", fields: [{"reason", "String"}]},
      %{name: "Denied", fields: [{"reason", "String"}]}
    ],
    "LlmError" => [
      %{
        name: "ParseFailed",
        fields: [{"raw", "String"}, {"expected_type", "String"}, {"parse_error", "String"}]
      },
      %{name: "Refused", fields: [{"reason", "String"}]},
      %{name: "RateLimit", fields: [{"retry_after_ms", "Int"}]},
      %{name: "Timeout", fields: [{"elapsed_ms", "Int"}]},
      %{name: "ContentFiltered", fields: [{"filter", "String"}]},
      %{name: "InvalidSchema", fields: [{"violations", {"List", "String"}}]},
      %{name: "ProviderError", fields: [{"code", "String"}, {"message", "String"}]},
      %{name: "Denied", fields: [{"reason", "String"}]}
    ],
    "ToolError" => [
      %{name: "NotFound", fields: [{"name", "String"}]},
      %{
        name: "ValidationError",
        fields: [{"tool", "String"}, {"violations", {"List", "String"}}]
      },
      %{name: "ExecutionError", fields: [{"tool", "String"}, {"error", "String"}]},
      %{name: "Denied", fields: [{"reason", "String"}]}
    ],
    "StoreError" => [
      %{name: "NotFound", fields: []},
      %{name: "Failed", fields: [{"reason", "String"}]},
      %{name: "Denied", fields: [{"reason", "String"}]}
    ],
    "MemoryError" => [
      %{name: "NotFound", fields: []},
      %{name: "Failed", fields: [{"reason", "String"}]},
      %{name: "Denied", fields: [{"reason", "String"}]}
    ],
    "PublishError" => [
      %{name: "Denied", fields: [{"reason", "String"}]},
      %{name: "Failed", fields: [{"reason", "String"}]}
    ],
    # For the functions of a program, as in `Result[T, NotFound]`. No effect returns it:
    # the store has StoreError.NotFound and memory has MemoryError.NotFound. All three
    # are the atom :not_found.
    "NotFound" => [%{name: "NotFound", fields: []}]
  }

  @doc """
  The errors of the effects: the name of the enum => its variants, `%{name, fields}`.
  A field is `{field_name, type_name}`, and the type of a list is `{"List", inner}`.
  """
  @spec error_enums() :: %{String.t() => [map()]}
  def error_enums, do: @error_enums

  @doc "Every effect, except those of the store."
  @spec entries() :: [entry()]
  def entries, do: @entries

  @doc "The effects of the store (`store.<table>.<method>`)."
  @spec store_entries() :: [map()]
  def store_entries, do: @store_methods_registry

  @doc "capability kind => what its `implement` block in a scenario takes and gives."
  @spec provider_contracts() :: map()
  def provider_contracts, do: @provider_contracts

  @doc "handler source (`handler http ...`) => the capability kind it needs."
  @spec handler_capabilities() :: %{String.t() => String.t()}
  def handler_capabilities, do: @handler_capabilities

  @doc "Every capability kind there is (spec §3.2), sorted."
  @spec capability_kinds() :: [String.t()]
  def capability_kinds do
    effect_kinds = for e <- @entries, e.capability, do: e.capability

    Enum.sort(["store.table" | Map.values(@handler_capabilities)] ++ Enum.uniq(effect_kinds))
  end

  # ── The same entries, by what a reader asks for ─────────────────────────

  @doc "namespace => required capability kind (nil = always available)."
  @spec effect_namespaces() :: %{String.t() => String.t() | nil}
  def effect_namespaces do
    Map.new(@entries, fn e -> {e.ns, e.capability} end)
  end

  @doc "namespace => [method names] (source order)."
  @spec effect_methods() :: %{String.t() => [String.t()]}
  def effect_methods do
    @entries
    |> Enum.group_by(& &1.ns, & &1.method)
  end

  @doc """
  {namespace, method} => return type. `llm.json[T]` is not in it, because the call says
  its type.
  """
  @spec effect_return_types() :: map()
  def effect_return_types do
    for e <- @entries, e.return != :from_type_param, into: %{} do
      {{e.ns, e.method}, e.return}
    end
  end

  @doc "{namespace, method} => parameter names, for calls with named arguments."
  @spec effect_param_names() :: map()
  def effect_param_names do
    for e <- @entries, e.named_args, into: %{} do
      {{e.ns, e.method}, Enum.map(e.params, & &1.name)}
    end
  end

  @doc "{namespace, method} => its parameters, for every effect."
  @spec effect_params() :: %{{String.t(), String.t()} => [param()]}
  def effect_params, do: Map.new(@entries, &{{&1.ns, &1.method}, &1.params})

  @doc "{namespace, method} => names of the parameters that can be left out."
  @spec effect_optional_params() :: map()
  def effect_optional_params do
    for e <- @entries,
        optional = for(p <- e.params, p.optional, do: p.name),
        optional != [],
        into: %{} do
      {{e.ns, e.method}, optional}
    end
  end

  @doc "Store method names."
  @spec store_methods() :: [String.t()]
  def store_methods, do: Enum.map(@store_methods_registry, & &1.method)

  @doc "store method => return type."
  @spec store_return_types() :: map()
  def store_return_types do
    Map.new(@store_methods_registry, fn e -> {e.method, e.return} end)
  end

  @doc """
  namespace => runtime module, for the effects that one clause of the code generator
  serves. Memory, llm and tool are not in it.
  """
  @spec generic_runtime_modules() :: %{String.t() => module()}
  def generic_runtime_modules do
    for e <- @entries, e.dispatch == :generic, into: %{} do
      {e.ns, elem(e.runtime, 0)}
    end
  end

  @doc """
  namespace => capability kind, for the effects whose capability names a label that the
  compiler puts into every call (spec §3.2). Memory is not in it: its namespace has a
  clause of its own in the code generator.
  """
  @spec scoped_label_capability_kinds() :: %{String.t() => String.t()}
  def scoped_label_capability_kinds do
    for e <- @entries, e.scoped == :label, into: %{} do
      {e.ns, e.capability}
    end
  end

  @doc "Every signature in section 6 of the spec, those of the store included."
  @spec spec_lines() :: [String.t()]
  def spec_lines do
    effect_lines = Enum.flat_map(@entries, & &1.spec_lines)
    store_lines = Enum.flat_map(@store_methods_registry, & &1.spec_lines)
    effect_lines ++ store_lines
  end
end
