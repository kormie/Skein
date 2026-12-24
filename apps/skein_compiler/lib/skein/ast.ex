defmodule Skein.AST do
  @moduledoc """
  AST node definitions for Skein.

  Every node carries a `meta` field with source location:
  %{line: integer, col: integer, file: string}
  """

  @typedoc "Source location metadata attached to every AST node."
  @type meta :: %{line: pos_integer(), col: pos_integer(), file: String.t()}

  @typedoc "Any AST expression node."
  @type expr :: term()

  # Top-level declarations

  defmodule Module do
    @moduledoc "A Skein module declaration."

    @type t :: %__MODULE__{
            name: String.t(),
            capabilities: [Skein.AST.Capability.t()],
            declarations: [term()],
            meta: Skein.AST.meta()
          }

    defstruct [:name, :capabilities, :declarations, :meta]
  end

  defmodule Capability do
    @moduledoc """
    A capability declaration.

    In a module or agent body a capability is a flat declaration (`kind` +
    `params`). Inside a `scenario` it may also open a nested envelope: `nested`
    holds the capabilities scoped under it, and `implement` holds an optional
    test-only provider block (see `CapabilityImplement`). For production
    declarations `nested` is `[]` and `implement` is `nil`.
    """

    @type t :: %__MODULE__{
            kind: String.t(),
            params: [map()],
            nested: [Skein.AST.Capability.t()],
            implement: Skein.AST.CapabilityImplement.t() | nil,
            meta: Skein.AST.meta(),
            kind_span: Skein.Error.span() | nil,
            span: Skein.Error.span() | nil
          }

    # kind_span covers the kind itself (meta points at `capability`), so a
    # misspelled kind can be replaced exactly. span covers the declaration, from
    # `capability` to the closing bracket, without the envelope of a scenario.
    defstruct [:kind, :params, :nested, :implement, :meta, :kind_span, :span]
  end

  defmodule CapabilityImplement do
    @moduledoc """
    A test-only effect provider block inside a scenario capability envelope:
    `implement(params) -> return_type { body }`. The body is local, typed, and
    pure (no effect calls) — enforced by the analyzer. Reuses the `implement`
    keyword that tool bodies already use.
    """

    @type t :: %__MODULE__{
            params: [Skein.AST.Field.t()],
            return_type: Skein.AST.TypeRef.t(),
            body: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:params, :return_type, :body, :meta]
  end

  defmodule Fn do
    @moduledoc "A function declaration."

    @type t :: %__MODULE__{
            name: String.t(),
            params: [Skein.AST.Field.t()],
            return_type: Skein.AST.TypeRef.t() | nil,
            body: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:name, :params, :return_type, :body, :meta]
  end

  defmodule TypeDecl do
    @moduledoc "A named type declaration with fields and optional constraints."

    @type t :: %__MODULE__{
            name: String.t(),
            fields: [Skein.AST.Field.t()],
            constraints: [term()],
            meta: Skein.AST.meta()
          }

    defstruct [:name, :fields, :constraints, :meta]
  end

  defmodule EnumDecl do
    @moduledoc "An enum declaration with variants and optional transitions."

    @type t :: %__MODULE__{
            name: String.t(),
            variants: [Skein.AST.Variant.t()],
            transitions: [term()],
            meta: Skein.AST.meta()
          }

    defstruct [:name, :variants, :transitions, :meta]
  end

  defmodule Handler do
    @moduledoc "An HTTP, queue, schedule, or topic handler."

    @type t :: %__MODULE__{
            source: String.t(),
            method: String.t() | nil,
            route: String.t() | nil,
            param: Skein.AST.Field.t() | nil,
            body: Skein.AST.expr(),
            body_type: term(),
            meta: Skein.AST.meta()
          }

    # `body_type` is the inferred type of the value that the body ends in, filled
    # in by the analyzer. An HTTP handler may answer with that value, as JSON.
    defstruct [:source, :method, :route, :param, :body, :body_type, :meta]
  end

  defmodule Agent do
    @moduledoc "An agent declaration with state, phases, handlers, and functions."

    @type t :: %__MODULE__{
            name: String.t(),
            capabilities: [Skein.AST.Capability.t()],
            state: [Skein.AST.Field.t()],
            phases: Skein.AST.EnumDecl.t() | nil,
            handlers: [Skein.AST.AgentHandler.t()],
            fns: [Skein.AST.Fn.t()],
            meta: Skein.AST.meta()
          }

    defstruct [:name, :capabilities, :state, :phases, :handlers, :fns, :meta]
  end

  defmodule AgentHandler do
    @moduledoc "A handler within an agent (on start, on phase, on message)."

    @type t :: %__MODULE__{
            kind: atom(),
            phase: String.t() | nil,
            params: [Skein.AST.Field.t()],
            body: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:kind, :phase, :params, :body, :meta]
  end

  defmodule ToolDecl do
    @moduledoc "A tool declaration with input/output schemas and errors."

    @type t :: %__MODULE__{
            name: String.t(),
            description: String.t() | nil,
            input: [Skein.AST.Field.t()],
            output: [Skein.AST.Field.t()],
            errors: [term()],
            implement: Skein.AST.expr() | nil,
            meta: Skein.AST.meta()
          }

    defstruct [:name, :description, :input, :output, :errors, :implement, :meta]
  end

  defmodule Supervisor do
    @moduledoc "A supervisor declaration with children and restart strategy."

    @type t :: %__MODULE__{
            name: String.t(),
            children: [Skein.AST.Child.t()],
            strategy: atom() | nil,
            max_restarts: {pos_integer(), pos_integer()} | nil,
            meta: Skein.AST.meta()
          }

    defstruct [:name, :children, :strategy, :max_restarts, :meta]
  end

  defmodule Child do
    @moduledoc """
    An agent that a supervisor starts. The options are the arguments of its
    `on start`. `restart` is `nil` if the program does not say.
    """

    @type t :: %__MODULE__{
            target: String.t(),
            options: [Skein.AST.NamedArg.t()] | nil,
            restart: :permanent | :transient | :temporary | nil,
            meta: Skein.AST.meta()
          }

    defstruct [:target, :options, :restart, :meta]
  end

  defmodule Test do
    @moduledoc "A test declaration with a description and body."

    @type t :: %__MODULE__{
            description: String.t(),
            body: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:description, :body, :meta]
  end

  defmodule Scenario do
    @moduledoc """
    A scenario test. Carries an optional nested capability environment
    (`capabilities` — the tool-scoped envelopes with `implement` providers),
    `given` seed bindings, and an `expect` block of assertions.
    """

    @type t :: %__MODULE__{
            description: String.t(),
            capabilities: [Skein.AST.Capability.t()],
            given_vars: [term()],
            expect_body: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:description, :capabilities, :given_vars, :expect_body, :meta]
  end

  defmodule Golden do
    @moduledoc "A golden test with optional trace file."

    @type t :: %__MODULE__{
            description: String.t(),
            trace_file: String.t() | nil,
            body: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:description, :trace_file, :body, :meta]
  end

  # Type nodes

  defmodule TypeRef do
    @moduledoc "A reference to a type, with optional type parameters."

    @type t :: %__MODULE__{
            name: String.t(),
            params: [t()],
            meta: Skein.AST.meta()
          }

    defstruct [:name, :params, :meta]
  end

  defmodule Field do
    @moduledoc "A named field with a type and optional annotations."

    @type t :: %__MODULE__{
            name: String.t(),
            type: Skein.AST.TypeRef.t(),
            annotations: [Skein.AST.Annotation.t()],
            meta: Skein.AST.meta()
          }

    defstruct [:name, :type, :annotations, :meta]
  end

  defmodule Variant do
    @moduledoc "A variant within an enum declaration."

    @type t :: %__MODULE__{
            name: String.t(),
            fields: [Skein.AST.Field.t()],
            transitions: [term()],
            meta: Skein.AST.meta()
          }

    defstruct [:name, :fields, :transitions, :meta]
  end

  defmodule Annotation do
    @moduledoc "A constraint annotation on a field (e.g., `@min`, `@max`, `@format`)."

    @type t :: %__MODULE__{
            name: String.t(),
            value: term(),
            meta: Skein.AST.meta()
          }

    defstruct [:name, :value, :meta]
  end

  # Expression nodes

  defmodule Let do
    @moduledoc "A let binding expression."

    @type t :: %__MODULE__{
            name: String.t(),
            type: Skein.AST.TypeRef.t() | nil,
            value: Skein.AST.expr(),
            meta: Skein.AST.meta(),
            name_meta: Skein.AST.meta() | nil
          }

    # name_meta locates the binding name itself (meta points at `let`),
    # so diagnostics can span the exact identifier.
    defstruct [:name, :type, :value, :meta, :name_meta]
  end

  defmodule Match do
    @moduledoc "A match expression with a subject and match arms."

    @type t :: %__MODULE__{
            subject: Skein.AST.expr(),
            arms: [Skein.AST.MatchArm.t()],
            meta: Skein.AST.meta()
          }

    defstruct [:subject, :arms, :meta]
  end

  defmodule MatchArm do
    @moduledoc "A single arm of a match expression."

    @type t :: %__MODULE__{
            pattern: Skein.AST.expr(),
            guard: Skein.AST.expr() | nil,
            body: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:pattern, :guard, :body, :meta]
  end

  defmodule Call do
    @moduledoc "A function or method call expression."

    @type t :: %__MODULE__{
            target: Skein.AST.expr(),
            args: [Skein.AST.expr()],
            type_param: Skein.AST.TypeRef.t() | nil,
            arg_types: [term()] | nil,
            agent: agent_action() | nil,
            meta: Skein.AST.meta()
          }

    @typedoc """
    What `RefundAgent.start(...)` or `RefundAgent.resume(...)` does, and to which
    agent. `namespace` is the module that declares the agent, or nil for an agent
    outside a module. `params` is nil for an agent that has no `on start`.
    """
    @type agent_action :: %{
            action: :start | :resume,
            name: String.t(),
            namespace: String.t() | nil,
            params: [String.t()] | nil
          }

    # `arg_types` is the inferred type of each argument, in order. The analyzer
    # fills it in. Codegen needs it where an argument is written as JSON. The
    # analyzer also fills in `agent`, when the target is an agent it knows.
    defstruct [:target, :args, :type_param, :arg_types, :agent, :meta]
  end

  defmodule NamedArg do
    @moduledoc """
    A named argument in a call: `name: value`.

    Only valid inside call argument lists, after any positional
    arguments. The analyzer validates names against the callee's
    parameter names and rewrites named arguments into positional
    order, so codegen only ever sees positional arguments.
    """

    @type t :: %__MODULE__{
            name: String.t(),
            value: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:name, :value, :meta]
  end

  defmodule Pipe do
    @moduledoc "A pipe expression (`|>`)."

    @type t :: %__MODULE__{
            left: Skein.AST.expr(),
            right: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:left, :right, :meta]
  end

  defmodule FieldAccess do
    @moduledoc "A field access expression (`subject.field`)."

    @type t :: %__MODULE__{
            subject: Skein.AST.expr(),
            field: String.t(),
            subject_type: term(),
            meta: Skein.AST.meta()
          }

    # `subject_type` is the inferred type of the subject, filled in by the
    # analyzer. A declared record is known to have the field. For anything else
    # codegen looks the field up by name when the program runs.
    defstruct [:subject, :field, :subject_type, :meta]
  end

  defmodule BinaryOp do
    @moduledoc "A binary operator expression."

    @type t :: %__MODULE__{
            op: atom(),
            left: Skein.AST.expr(),
            right: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:op, :left, :right, :meta]
  end

  defmodule UnaryOp do
    @moduledoc "A unary operator expression."

    @type t :: %__MODULE__{
            op: atom(),
            operand: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:op, :operand, :meta]
  end

  defmodule StringLit do
    @moduledoc "A string literal, possibly with interpolation segments."

    @type t :: %__MODULE__{
            segments: [term()],
            meta: Skein.AST.meta()
          }

    defstruct [:segments, :meta]
  end

  defmodule IntLit do
    @moduledoc "An integer literal."

    @type t :: %__MODULE__{
            value: integer(),
            meta: Skein.AST.meta()
          }

    defstruct [:value, :meta]
  end

  defmodule FloatLit do
    @moduledoc "A floating-point literal."

    @type t :: %__MODULE__{
            value: float(),
            meta: Skein.AST.meta()
          }

    defstruct [:value, :meta]
  end

  defmodule BoolLit do
    @moduledoc "A boolean literal."

    @type t :: %__MODULE__{
            value: boolean(),
            meta: Skein.AST.meta()
          }

    defstruct [:value, :meta]
  end

  defmodule ListLit do
    @moduledoc "A list literal."

    @type t :: %__MODULE__{
            elements: [Skein.AST.expr()],
            meta: Skein.AST.meta()
          }

    defstruct [:elements, :meta]
  end

  defmodule MapLit do
    @moduledoc "A map literal."

    @type t :: %__MODULE__{
            entries: [{String.t(), Skein.AST.expr()}],
            meta: Skein.AST.meta()
          }

    defstruct [:entries, :meta]
  end

  defmodule RecordLit do
    @moduledoc """
    A nominal record literal: `TypeName { field: expr, ... }`. Constructs a
    value of a named `type`. Lowers to an atom-keyed map (the runtime
    representation all user-type values share); the type name is checked by the
    analyzer against the type's declared fields.
    """

    @type t :: %__MODULE__{
            type_name: String.t(),
            fields: [{String.t(), Skein.AST.expr()}],
            some_fields: [String.t()] | nil,
            none_fields: [String.t()] | nil,
            field_types: [term()] | nil,
            meta: Skein.AST.meta()
          }

    # `some_fields`/`none_fields` are the analyzer's Option-field plan (#294):
    # present Option-declared fields (codegen wraps their value in Some) and
    # absent ones (codegen injects None so constructed records are total).
    # The parser leaves them nil; the analyzer's annotation pass fills them.
    # `field_types` is the inferred type of each value in `fields`, in order. The
    # body of an `HttpResponse` is written as JSON.
    defstruct [:type_name, :fields, :some_fields, :none_fields, :field_types, :meta]
  end

  defmodule Block do
    @moduledoc "A block of expressions."

    @type t :: %__MODULE__{
            expressions: [Skein.AST.expr()],
            meta: Skein.AST.meta()
          }

    defstruct [:expressions, :meta]
  end

  defmodule Identifier do
    @moduledoc "An identifier reference."

    @type t :: %__MODULE__{
            name: String.t(),
            meta: Skein.AST.meta()
          }

    defstruct [:name, :meta]
  end

  defmodule ToolRef do
    @moduledoc "A reference to a declared tool."

    @type t :: %__MODULE__{
            name: String.t(),
            meta: Skein.AST.meta()
          }

    defstruct [:name, :meta]
  end

  defmodule FnRef do
    @moduledoc "A reference to a function (`&fn_name`)."

    @type t :: %__MODULE__{
            name: String.t(),
            meta: Skein.AST.meta()
          }

    defstruct [:name, :meta]
  end

  defmodule Transition do
    @moduledoc "A phase transition expression within an agent."

    @type t :: %__MODULE__{
            phase: String.t(),
            meta: Skein.AST.meta()
          }

    defstruct [:phase, :meta]
  end

  defmodule Stop do
    @moduledoc "A stop expression that terminates an agent."

    @type t :: %__MODULE__{
            meta: Skein.AST.meta()
          }

    defstruct [:meta]
  end

  defmodule Suspend do
    @moduledoc "A suspend expression that pauses an agent with a reason."

    @type t :: %__MODULE__{
            reason: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:reason, :meta]
  end

  defmodule Idempotent do
    @moduledoc "An idempotent guard that prevents duplicate handler execution."

    @type t :: %__MODULE__{
            key: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:key, :meta]
  end

  defmodule Emit do
    @moduledoc "An emit expression for publishing events."

    @type t :: %__MODULE__{
            event_name: String.t(),
            fields: [term()],
            field_types: [term()] | nil,
            meta: Skein.AST.meta()
          }

    # `field_types` is the inferred type of each field value, in order, filled
    # in by the analyzer. Event payloads are written as JSON.
    defstruct [:event_name, :fields, :field_types, :meta]
  end

  defmodule Assert do
    @moduledoc """
    A test assertion: `assert expr`.

    Raises a structured `Skein.Runtime.AssertionError` at runtime when the
    expression is falsy (issue #105). A first-class node (not a parser
    desugaring to a synthetic call) per the no-desugaring-in-the-parser
    convention (#315).
    """

    @type t :: %__MODULE__{
            expr: Skein.AST.expr(),
            meta: Skein.AST.meta()
          }

    defstruct [:expr, :meta]
  end

  defmodule Wildcard do
    @moduledoc "A wildcard pattern (`_`) in match expressions."

    @type t :: %__MODULE__{
            meta: Skein.AST.meta()
          }

    defstruct [:meta]
  end

  @doc """
  The text a capability parameter stands for when the program runs.

  This is what `__capabilities__/0` lists and what the runtime compares a
  target with, so the compile-time check reads parameters through it too. A
  parameter that has no fixed text (a number, a string with `${...}`) becomes
  `""`.
  """
  @spec capability_param_to_string(expr()) :: String.t()
  def capability_param_to_string(%StringLit{segments: [{:literal, text}]}), do: text
  def capability_param_to_string(%ToolRef{name: name}), do: name
  def capability_param_to_string(%Identifier{name: name}), do: name
  def capability_param_to_string(_no_fixed_text), do: ""

  @doc """
  What a capability names, as text: hosts, a model, tools, a table and so on.
  Empty if it names nothing, which allows anything. For a model that is not the
  provider, because a call names only the model.
  """
  @spec capability_targets(Capability.t()) :: [String.t()]
  def capability_targets(%Capability{} = capability),
    do: capability |> capability_target_params() |> Enum.map(&capability_param_to_string/1)

  @doc "The parameters of a capability that `capability_targets/1` reads."
  @spec capability_target_params(Capability.t()) :: [expr()]
  def capability_target_params(%Capability{kind: kind}) when kind in ["uuid", "instant"], do: []

  def capability_target_params(%Capability{kind: "model", params: [_provider, model | _]}),
    do: [model]

  def capability_target_params(%Capability{kind: "store.table", params: [table | _]}), do: [table]
  def capability_target_params(%Capability{params: params}), do: params

  @doc """
  Reads an expression as the name of a tool: `Price` or `Shop.Price` becomes a
  `ToolRef`. Anything that is not such a name is returned as it is.
  """
  @spec to_tool_ref(expr()) :: expr()
  def to_tool_ref(expression) do
    case dotted_name(expression) do
      nil -> expression
      name -> %ToolRef{name: name, meta: expression.meta}
    end
  end

  defp dotted_name(%Identifier{name: <<first, _::binary>> = name}) when first in ?A..?Z, do: name

  defp dotted_name(%FieldAccess{subject: subject, field: field}) do
    if prefix = dotted_name(subject), do: prefix <> "." <> field
  end

  defp dotted_name(_expression), do: nil

  # ------------------------------------------------------------------
  # Traversal
  # ------------------------------------------------------------------

  @doc """
  The nodes directly inside a node, in source order.

  This is the one place that knows where each node keeps its sub-nodes, so a
  check that must see the whole program is written on top of it (or of
  `walk/1`) and never lists node types itself. There is a clause for every
  struct in this file and no fallback: a node type nobody taught it about
  raises, because "I do not know this node" must not pass for "there is nothing
  in here".
  """
  @spec children(struct()) :: [struct()]
  def children(%Module{capabilities: capabilities, declarations: declarations}),
    do: nodes([capabilities, declarations])

  def children(%Capability{params: params, nested: nested, implement: implement}),
    do: nodes([params, nested, implement])

  def children(%CapabilityImplement{params: params, return_type: type, body: body}),
    do: nodes([params, type, body])

  def children(%Fn{params: params, return_type: type, body: body}),
    do: nodes([params, type, body])

  def children(%TypeDecl{fields: fields, constraints: constraints}),
    do: nodes([fields, constraints])

  def children(%EnumDecl{variants: variants}), do: nodes(variants)
  def children(%Handler{param: param, body: body}), do: nodes([param, body])

  def children(%Agent{} = agent),
    do: nodes([agent.capabilities, agent.state, agent.phases, agent.handlers, agent.fns])

  def children(%AgentHandler{params: params, body: body}), do: nodes([params, body])

  def children(%ToolDecl{input: input, output: output, implement: implement}),
    do: nodes([input, output, implement])

  def children(%Supervisor{children: children}), do: nodes(children)
  def children(%Child{options: options}), do: nodes(options)
  def children(%Test{body: body}), do: nodes(body)

  def children(%Scenario{capabilities: capabilities, given_vars: given, expect_body: expect}),
    do: nodes([capabilities, given, expect])

  def children(%Golden{body: body}), do: nodes(body)
  def children(%TypeRef{params: params}), do: nodes(params)
  def children(%Field{type: type, annotations: annotations}), do: nodes([type, annotations])
  def children(%Variant{fields: fields}), do: nodes(fields)
  def children(%Annotation{value: value}), do: nodes(value)
  def children(%Let{type: type, value: value}), do: nodes([type, value])
  def children(%Match{subject: subject, arms: arms}), do: nodes([subject, arms])

  def children(%MatchArm{pattern: pattern, guard: guard, body: body}),
    do: nodes([pattern, guard, body])

  def children(%Call{target: target, type_param: type_param, args: args}),
    do: nodes([target, type_param, args])

  def children(%NamedArg{value: value}), do: nodes(value)
  def children(%Pipe{left: left, right: right}), do: nodes([left, right])
  def children(%FieldAccess{subject: subject}), do: nodes(subject)
  def children(%BinaryOp{left: left, right: right}), do: nodes([left, right])
  def children(%UnaryOp{operand: operand}), do: nodes(operand)
  def children(%StringLit{segments: segments}), do: nodes(segments)
  def children(%IntLit{}), do: []
  def children(%FloatLit{}), do: []
  def children(%BoolLit{}), do: []
  def children(%ListLit{elements: elements}), do: nodes(elements)
  def children(%MapLit{entries: entries}), do: nodes(entries)
  def children(%RecordLit{fields: fields}), do: nodes(fields)
  def children(%Block{expressions: expressions}), do: nodes(expressions)
  def children(%Identifier{}), do: []
  def children(%ToolRef{}), do: []
  def children(%FnRef{}), do: []
  def children(%Transition{}), do: []
  def children(%Stop{}), do: []
  def children(%Suspend{reason: reason}), do: nodes(reason)
  def children(%Idempotent{key: key}), do: nodes(key)
  def children(%Emit{fields: fields}), do: nodes(fields)
  def children(%Assert{expr: expr}), do: nodes(expr)
  def children(%Wildcard{}), do: []

  # The nodes in a field: a node, an absent one, a list, or a `{name, node}`
  # pair (map entries, emit fields, `given` bindings, parts of a string).
  # Anything else raises, for the reason given in `children/1`.
  defp nodes(%_{} = node), do: [node]
  defp nodes(nil), do: []
  defp nodes(text) when is_binary(text), do: []
  defp nodes({_name, value}), do: nodes(value)
  defp nodes(values) when is_list(values), do: Enum.flat_map(values, &nodes/1)

  @doc """
  A node and everything below it: each parent before its children, in source
  order.
  """
  @spec walk(struct()) :: [struct()]
  def walk(node), do: [node | node |> children() |> Enum.flat_map(&walk/1)]
end
